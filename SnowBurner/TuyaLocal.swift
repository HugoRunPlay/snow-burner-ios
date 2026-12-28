import CryptoKit
import Foundation
import Network

/// Controls one Tuya (涂鸦) plug over the LAN with Tuya's local protocol 3.5: no cloud, no account,
/// only the plug's 16-character local key. The plug is found by scanning this Wi-Fi subnet for port
/// 6668 and is accepted only if it answers the session handshake with an HMAC made from that key, so
/// a changed DHCP address is picked up and another Tuya device on the network is never mistaken for it.
/// (iOS hides MAC addresses from apps, so the key is the identity check.) Ported from tinytuya.
struct TuyaLocal: Sendable {
    let localKey: String
    let dp: String // switch data point, "1" on single plugs

    struct State: Sendable { let on: Bool; let watts: Double? }

    enum Failure: LocalizedError {
        case badKey, noWiFi, notFound, timeout, noHandshake, wrongKey, closed, unconfirmed, bad(String)
        var errorDescription: String? {
            switch self {
            case .badKey: "Local Key 要正好 16 个字符"
            case .noWiFi: "手机没连 Wi-Fi"
            case .notFound: "这个 Wi-Fi 里没找到这个插座（Local Key 对不上，或插座离线、被别的设备占着连接）"
            case .timeout: "插座没回应"
            case .noHandshake: "插座不理握手：Local Key 不对，或插座正被别的设备连着"
            case .wrongKey: "Local Key 不对"
            case .closed: "插座断开了连接"
            case .unconfirmed: "插座没确认开关结果"
            case .bad(let m): m
            }
        }
    }

    static let port: UInt16 = 6668

    /// Cached address first, then every host on the subnet. Returns the address that proved the key.
    func locate(cached: String?) async throws -> String {
        guard localKey.utf8.count == 16 else { throw Failure.badKey }
        if let cached, !cached.isEmpty, (try? await handshake(cached, connectTimeout: 2)) != nil { return cached }
        let hosts = Self.subnetHosts().filter { $0 != cached }
        guard !hosts.isEmpty else { throw Failure.noWiFi }
        return try await withThrowingTaskGroup(of: String?.self) { group in
            var next = hosts.makeIterator()
            for _ in 0..<48 { if let h = next.next() { group.addTask { try? await self.handshake(h, connectTimeout: 1) } } }
            while let found = try await group.next() {
                if let found { group.cancelAll(); return found }
                if let h = next.next() { group.addTask { try? await self.handshake(h, connectTimeout: 1) } }
            }
            throw Failure.notFound
        }
    }

    func status(at ip: String) async throws -> State {
        try await session(ip) { try await $0.query(dp) }
    }

    /// Switches and reads the state back; throws unless the plug reports the requested state.
    func set(_ on: Bool, at ip: String) async throws -> State {
        try await session(ip) { ch in
            let body: [String: Any] = ["protocol": 5, "t": Int(Date().timeIntervalSince1970), "data": ["dps": [dp: on]]]
            var payload = Data("3.5".utf8) + Data(count: 12) // control frames carry the version header
            payload += try JSONSerialization.data(withJSONObject: body)
            try await ch.send(cmd: 0x0D, payload)
            if let s = try? await ch.readState(dp, seconds: 3), s.on == on { return s }
            let s = try await ch.query(dp)
            guard s.on == on else { throw Failure.unconfirmed }
            return s
        }
    }

    private func handshake(_ ip: String, connectTimeout: Double) async throws -> String {
        try await session(ip, connectTimeout: connectTimeout) { _ in }
        return ip
    }

    private func session<T>(_ ip: String, connectTimeout: Double = 3, _ body: (Channel) async throws -> T) async throws -> T {
        let link = TCPLink(host: ip, port: Self.port)
        defer { link.close() }
        try await link.open(timeout: connectTimeout)
        let ch = Channel(link: link, realKey: SymmetricKey(data: Data(localKey.utf8)))
        try await ch.negotiate()
        return try await body(ch)
    }

    /// IPv4 hosts of the Wi-Fi subnet (en0 preferred), capped to the phone's own /24 on big networks.
    static func subnetHosts() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var best: (name: String, addr: UInt32, mask: UInt32)?
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            let flags = Int32(ifa.ifa_flags)
            guard let sa = ifa.ifa_addr, let nm = ifa.ifa_netmask, sa.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") else { continue }
            let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask = nm.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            if best == nil || name == "en0" { best = (name, addr, mask) }
        }
        guard let found = best else { return [] }
        let addr = found.addr
        var mask = found.mask
        if ~mask > 1023 || mask == 0 { mask = 0xFFFF_FF00 }
        let net = addr & mask, count = ~mask
        guard count >= 2 else { return [] }
        return (1..<count).map { net | $0 }.filter { $0 != addr }
            .map { "\($0 >> 24).\($0 >> 16 & 255).\($0 >> 8 & 255).\($0 & 255)" }
    }
}

/// One negotiated 3.5 session: AES-GCM frames 0x6699 … 0x9966 under a per-session key.
private final class Channel {
    let link: TCPLink
    let realKey: SymmetricKey
    var key: SymmetricKey
    var seq: UInt32 = 1

    init(link: TCPLink, realKey: SymmetricKey) { self.link = link; self.realKey = realKey; key = realKey }

    func negotiate() async throws {
        let local = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        try await send(cmd: 3, local)
        let cmd: UInt32, p: Data
        do { (cmd, p) = try await read(timeout: 3) }
        catch TuyaLocal.Failure.timeout { throw TuyaLocal.Failure.noHandshake } // a wrong key is silently ignored
        guard cmd == 4, p.count >= 48 else { throw TuyaLocal.Failure.bad("握手回应不对（cmd \(cmd)）") }
        let remote = p.prefix(16)
        guard Data(HMAC<SHA256>.authenticationCode(for: local, using: realKey)) == p.subdata(in: 16..<48) else {
            throw TuyaLocal.Failure.wrongKey
        }
        try await send(cmd: 5, Data(HMAC<SHA256>.authenticationCode(for: remote, using: realKey)))
        let xored = Data(zip(local, remote).map { $0 ^ $1 })
        let sealed = try AES.GCM.seal(xored, using: realKey, nonce: AES.GCM.Nonce(data: local.prefix(12)))
        key = SymmetricKey(data: sealed.ciphertext)
    }

    func query(_ dp: String) async throws -> TuyaLocal.State {
        try await send(cmd: 0x10, Data("{}".utf8))
        return try await readState(dp, seconds: 5)
    }

    /// Reads frames until one carries the switch data point.
    func readState(_ dp: String, seconds: Double) async throws -> TuyaLocal.State {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { throw TuyaLocal.Failure.timeout }
            let (_, p) = try await read(timeout: left)
            var body = p
            if body.starts(with: Data("3.5".utf8)) { body = body.dropFirst(15) }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any] else { continue }
            let dps = obj["dps"] as? [String: Any] ?? (obj["data"] as? [String: Any])?["dps"] as? [String: Any]
            guard let on = dps?[dp] as? Bool else { continue }
            return TuyaLocal.State(on: on, watts: (dps?["19"] as? NSNumber).map { $0.doubleValue / 10 })
        }
    }

    func send(cmd: UInt32, _ payload: Data) async throws {
        var header = Data()
        header.be32(0x6699); header.append(contentsOf: [0, 0]); header.be32(seq); header.be32(cmd)
        header.be32(UInt32(payload.count + 28)) // iv + ciphertext + tag
        seq += 1
        let sealed = try AES.GCM.seal(payload, using: key, nonce: AES.GCM.Nonce(), authenticating: header.subdata(in: 4..<18))
        var frame = header
        frame += Data(sealed.nonce) + sealed.ciphertext + sealed.tag
        frame.be32(0x9966)
        try await link.send(frame)
    }

    /// One frame, decrypted, with the 4-byte return code stripped.
    func read(timeout: Double) async throws -> (UInt32, Data) {
        let header = try await link.receive(18, timeout: timeout)
        guard header.u32(0) == 0x6699 else { throw TuyaLocal.Failure.bad("不是涂鸦 3.5 协议") }
        let length = Int(header.u32(14))
        guard (28...65536).contains(length) else { throw TuyaLocal.Failure.bad("帧长度不对") }
        let body = try await link.receive(length + 4, timeout: max(timeout, 2))
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: body.prefix(12)),
                                        ciphertext: body.subdata(in: 12..<(length - 16)),
                                        tag: body.subdata(in: (length - 16)..<length))
        guard let plain = try? AES.GCM.open(box, using: key, authenticating: header.subdata(in: 4..<18)) else {
            throw TuyaLocal.Failure.wrongKey
        }
        return (header.u32(10), plain.count >= 4 ? plain.subdata(in: 4..<plain.count) : Data())
    }
}

/// A TCP connection with async send/receive and hard timeouts (a timeout closes the connection).
private final class TCPLink: @unchecked Sendable {
    private let conn: NWConnection
    private let queue = DispatchQueue(label: "tuya.link")

    init(host: String, port: UInt16) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!,
                            using: NWParameters(tls: nil, tcp: tcp))
    }

    func open(timeout: Double) async throws {
        let conn = conn
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let once = Once()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { c.resume() }
                case .failed(let e), .waiting(let e): once.run { c.resume(throwing: e); conn.cancel() }
                case .cancelled: once.run { c.resume(throwing: TuyaLocal.Failure.closed) }
                default: break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { once.run { c.resume(throwing: TuyaLocal.Failure.timeout); conn.cancel() } }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { e in e.map { c.resume(throwing: $0) } ?? c.resume() })
        }
    }

    func receive(_ count: Int, timeout: Double) async throws -> Data {
        let conn = conn
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
            let once = Once()
            conn.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                once.run {
                    if let error { c.resume(throwing: error) }
                    else if let data, data.count == count { c.resume(returning: data) }
                    else { c.resume(throwing: TuyaLocal.Failure.closed) }
                }
            }
            queue.asyncAfter(deadline: .now() + timeout) { once.run { c.resume(throwing: TuyaLocal.Failure.timeout); conn.cancel() } }
        }
    }

    func close() { conn.cancel() }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func run(_ body: () -> Void) {
        lock.lock()
        guard !used else { lock.unlock(); return }
        used = true
        lock.unlock()
        body()
    }
}

private extension Data {
    mutating func be32(_ v: UInt32) { append(contentsOf: [UInt8(v >> 24), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]) }
    func u32(_ at: Int) -> UInt32 { self[(startIndex + at)..<(startIndex + at + 4)].reduce(0) { $0 << 8 | UInt32($1) } }
}
