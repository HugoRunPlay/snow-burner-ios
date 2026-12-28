// Runs the app's real Tuya LAN code against a plug on this Mac's network:
// swiftc -O -wmo -parse-as-library SnowBurner/TuyaLocal.swift test/tuyalocal.swift -o build/tuyalocal
// build/tuyalocal <local_key> [wrong_cached_ip] [cycle] [power]   (cycle: off then on; power: watch wall power follow the relay)
import Foundation

@main struct T {
    static func main() async {
        let args = CommandLine.arguments
        let plug = TuyaLocal(localKey: args[1], dp: "1")
        func step(_ name: String, _ body: () async throws -> String) async {
            let t = Date()
            do { print(name, "OK", try await body(), String(format: "%.1fs", Date().timeIntervalSince(t))) }
            catch { print(name, "FAIL", error.localizedDescription, String(format: "%.1fs", Date().timeIntervalSince(t))); exit(1) }
        }
        print("subnet hosts:", TuyaLocal.subnetHosts().count)
        var ip = ""
        await step("locate(cached: \(args.count > 2 ? args[2] : "nil"))") { ip = try await plug.locate(cached: args.count > 2 ? args[2] : nil); return ip }
        await step("locate(cached: \(ip))") { try await plug.locate(cached: ip) }
        await step("status") { let s = try await plug.status(at: ip); return "on=\(s.on) \(s.watts ?? -1) W" }
        do { // a wrong key must be rejected by the handshake, not mistaken for the plug
            _ = try await TuyaLocal(localKey: "0123456789abcdef", dp: "1").status(at: ip)
            print("wrong key ACCEPTED"); exit(1)
        } catch { print("wrong key rejected:", error.localizedDescription) }
        if args.contains("cycle") {
            await step("off") { let s = try await plug.set(false, at: ip); return "on=\(s.on)" }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await step("status") { let s = try await plug.status(at: ip); return "on=\(s.on)" }
            await step("on") { let s = try await plug.set(true, at: ip); return "on=\(s.on)" }
        }
        if args.contains("power") { // what the app's 10 s poll sees: wall power follows the relay
            func watch(_ want: (Double) -> Bool, _ label: String) async {
                let t0 = Date()
                for _ in 0..<12 {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    if let w = try? await plug.status(at: ip).watts {
                        print(String(format: "  %4.0fs %.1f W", Date().timeIntervalSince(t0), w))
                        if want(w) { print(label, "OK"); return }
                    } else { print("  read failed") }
                }
                print(label, "FAIL"); exit(1)
            }
            await step("power now") { "\(try await plug.status(at: ip).watts ?? -1) W" }
            _ = try? await plug.set(false, at: ip)
            await watch({ $0 < 1 }, "power drops after off")
            _ = try? await plug.set(true, at: ip)
            await watch({ $0 > 1 }, "power returns after on")
        }
        print("all passed")
    }
}
