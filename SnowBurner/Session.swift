import AVFoundation
import SwiftUI
import UIKit

struct Sample: Identifiable {
    let t: Int, cpu: Double, gpu: Double, ane: Double
    var id: Int { t }
}

/// One finished (or cut off) run, read back from its CSV file.
struct Record: Identifiable {
    let url: URL, title: String, detail: String, cutOff: Bool
    var id: URL { url }
}

@MainActor
final class Session: ObservableObject {
    @AppStorage("cpu") var useCPU = true
    @AppStorage("gpu") var useGPU = true
    @AppStorage("ane") var useANE = true
    @AppStorage("extra") var useExtra = true // full screen, flash LED, camera and video encoder
    @AppStorage("torch") var useTorch = true
    @AppStorage("sensors") var useSensors = true // GPS, motion, barometer, Bluetooth scan, microphone
    @AppStorage("motor") var useMotor = false // off by default: a vibrating phone can walk off the desk
    @AppStorage("aging") var aging = false // burn-in: charge to 90 %, burn down below 10 %, repeat
    @AppStorage("agingHours") var agingHours = 0 // 0 = until stopped
    @AppStorage("agingHeatPause") var agingHeatPause = false // off = sustained max stress; on = pause at 临界 and resume cooled (safer for unattended)
    @AppStorage("plugType") var plugType = 0 // 0 none, 1 generic HTTP, 2 Tuya cloud, 3 Tuya LAN
    @AppStorage("plugOff") var plugOff = "" // generic smart-plug URLs that cut and restore the charger
    @AppStorage("plugOn") var plugOn = ""
    @AppStorage("tuyaId") var tuyaId = ""
    @AppStorage("tuyaSecret") var tuyaSecret = ""
    @AppStorage("tuyaDevice") var tuyaDevice = ""
    @AppStorage("tuyaRegion") var tuyaRegion = TuyaCloud.Region.cn.rawValue
    @AppStorage("tuyaSwitch") var tuyaSwitch = "switch_1"
    /// Local key of the lab's 「老化充电插座」 (BSD29), preset so it never has to be typed. Changes only if
    /// the plug is reset or re-paired.
    static let presetTuyaKey = "(4[/dv[K6A6T'l-o"
    @AppStorage("tuyaKey") var tuyaKey = Session.presetTuyaKey // Tuya LAN: the plug's 16-character local key
    @AppStorage("tuyaDp") var tuyaDp = "1"
    @AppStorage("tuyaIP") var tuyaIP = "192.168.1.208" // last address the plug answered on; rescanned when it moves
    @AppStorage("threads") var threads = ProcessInfo.processInfo.activeProcessorCount
    @AppStorage("minutes") var minutes = 10 // 0 = never stop automatically
    @AppStorage("capacityWh") var capacityText = ""
    @Published var outdoor = ""

    @Published private(set) var running = false
    @Published private(set) var shownSeconds = 0 // time left, or time elapsed when there is no limit
    @Published private(set) var saved = 0
    @Published private(set) var cpu = 0.0
    @Published private(set) var gpu = 0.0
    @Published private(set) var ane = 0.0
    @Published private(set) var cpuNote = ""
    @Published private(set) var gpuNote = ""
    @Published private(set) var aneNote = ""
    @Published private(set) var extraNote = ""
    @Published private(set) var sensorRate = 0 // sensor readings per second
    @Published private(set) var sensorText = "" // latest readings, e.g. "GPS ±5 m · 蓝牙 12 台"
    @Published private(set) var sensorNote = "" // sensors that could not start
    @Published private(set) var motorNote = "" // vibration motor state, see MotorLoad
    @Published private(set) var battery = -1
    @Published private(set) var thermal = ProcessInfo.ThermalState.nominal
    @Published private(set) var lowPower = false
    @Published private(set) var power = PowerEstimate(capacityWh: 0)
    @Published private(set) var message = ""
    @Published private(set) var samples: [Sample] = []
    @Published private(set) var records: [Record] = []
    @Published private(set) var stage = "" // burn-in phase, shown on screen
    @Published private(set) var warning = "" // burn-in problem that does not stop the run
    @Published private(set) var cycles = 0
    @Published private(set) var plugTest = "" // result of the settings-page plug check
    @Published private(set) var plugTesting = false
    @Published private(set) var plugWatts: Double? // Tuya LAN: wall-side power the plug measures, nil if unread
    @Published private(set) var health = BatteryHealth.Reading() // real wear, empty if the sandbox blocks it
    private var startHealth = BatteryHealth.Reading()

    static let agingHigh = 90, agingLow = 10 // every round is a full 90 % → <10 % swing

    private enum Phase { case charging(to: Int), burning, cooling }
    private var phase = Phase.burning
    private var mark = (t: 0, level: -1) // charging: highest level and when; burning: lowest level and when
    private var lowestInBurn = 100, cutCheckAt: Int?, plugIsOff = false, coolStart = 0
    // The plug takes one LAN connection at a time, so every switch and reading runs on one serial chain.
    private var plugChain: Task<Void, Never>?, plugPolling = false, lastPlugPoll = -100, plugReadFailing = false

    private let cpuMeter = Meter(), gpuMeter = Meter(), aneMeter = Meter()
    private let sensors = SensorLoad(), motor = MotorLoad()
    private var flag: RunFlag?, gpuLoad: GPULoad?, extra: ExtraLoad?, file: FileHandle?
    private var began = Date(), limit = 0, lastSample = 0, timer: Timer?, healthTick = 0

    private static let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        readDevice()
        health = BatteryHealth.read()
        loadRecords()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    var modeName: String {
        let parts = [useCPU ? "CPU" : nil, useGPU ? "GPU" : nil, useANE ? "神经引擎" : nil, useExtra ? "外设" : nil, useSensors ? "传感器" : nil, useMotor ? "马达" : nil].compactMap { $0 }
        let name = parts.isEmpty ? "对照组" : parts.joined(separator: " + ")
        return aging ? "老化 " + name : name
    }

    var plugConfigured: Bool {
        switch plugType {
        case 1: Self.url(plugOff) != nil
        case 2: !tuyaId.isEmpty && !tuyaSecret.isEmpty && !tuyaDevice.isEmpty
        case 3: localPlug.localKey.utf8.count == 16
        default: false
        }
    }

    func start() {
        guard !running else { return }
        readDevice()
        health = BatteryHealth.read(); startHealth = health
        began = Date(); limit = aging ? agingHours * 3600 : minutes * 60; shownSeconds = limit; lastSample = 0; saved = 0
        samples = []; message = ""; warning = ""; stage = ""; cycles = 0; cutCheckAt = nil
        plugWatts = nil; lastPlugPoll = -100; plugReadFailing = false
        power = newEstimate()
        openFile()
        running = true
        if aging {
            if battery >= Self.agingHigh { enterBurning(0, "开始时电量 \(battery)%") }
            else { enterCharging(0, to: Self.agingHigh, "开始时电量 \(battery)%") }
        } else { startLoads() }
        loadRecords()
    }

    private func newEstimate() -> PowerEstimate {
        PowerEstimate(capacityWh: capacityText.isEmpty ? Battery.specWh ?? 0 : PowerEstimate.capacity(from: capacityText))
    }

    private func startLoads() {
        guard flag == nil else { return }
        let flag = RunFlag()
        self.flag = flag
        [cpuMeter, gpuMeter, aneMeter].forEach { $0.reset() }
        if useCPU { CPULoad.start(threads: threads, flag: flag, meter: cpuMeter) }
        if useGPU {
            do {
                let load = try GPULoad(flag: flag, meter: gpuMeter)
                gpuLoad = load
                load.start()
            } catch { gpuMeter.message = "启动失败：\(error.localizedDescription)" }
        }
        if useANE {
            if let url = ANELoad.modelURL {
                ANELoad.start(model: url, flag: flag, meter: aneMeter)
            } else { aneMeter.message = "安装包里缺少模型" }
        }
        if useSensors { sensors.start() }
        if useMotor { motor.start() }
        if useExtra {
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined { AVCaptureDevice.requestAccess(for: .video) { _ in } }
            let load = ExtraLoad(torch: useTorch)
            extra = load
            // After the CPU threads have joined: one more step up in current, not all at once.
            let delay = useCPU ? Double(threads) * 0.5 + 2 : 1
            extraNote = "\(Int(delay)) 秒后启动"
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
                guard let self, self.extra === load else { return }
                load.start()
            }
        }
    }

    private func stopLoads() {
        flag?.stop(); flag = nil; gpuLoad = nil
        extra?.stop(); extra = nil; extraNote = ""
        sensors.stop(); sensorRate = 0; sensorText = ""; sensorNote = ""
        motor.stop(); motorNote = ""
        cpu = 0; gpu = 0; ane = 0; cpuNote = ""; gpuNote = ""; aneNote = ""
    }

    func stop(_ reason: String) {
        guard running else { return }
        stopLoads()
        if plugIsOff { plug(on: true) } // never leave the phone cut off from its charger
        running = false
        health = BatteryHealth.read()
        let ending = aging ? "\(reason)（老化 \(cycles) 轮）" : reason
        write("# health_end,\(health.csvFields)")
        write("# end,\(Int(Date().timeIntervalSince(began))),\(battery),\(ending),\(wattsField)")
        try? file?.close(); file = nil
        stage = ""
        message = ending
        loadRecords()
    }

    // MARK: Burn-in cycle

    private func enterBurning(_ t: Int, _ why: String) {
        cycles += 1
        phase = .burning
        mark = (t, battery); lowestInBurn = battery
        power = newEstimate()
        stage = "第 \(cycles) 轮放电：满载跑到 \(Self.agingLow)% 以下"
        event(t, "第 \(cycles) 轮放电开始，\(why)")
        if plugConfigured { plug(on: false); cutCheckAt = t + 90 }
        startLoads()
    }

    private func enterCharging(_ t: Int, to target: Int, _ why: String) {
        stopLoads()
        phase = .charging(to: target)
        mark = (t, battery); cutCheckAt = nil
        stage = "充电到 \(target)%，负载已停"
        event(t, "停负载充电到 \(target)%，\(why)")
        if plugConfigured { plug(on: true) }
    }

    private func steer(_ t: Int) {
        let level = battery
        if let at = cutCheckAt, t >= at {
            cutCheckAt = nil
            if pluggedIn {
                if plugType == 3, let w = plugWatts, w < 1 {
                    warning = "插座已断电（\(String(format: "%.1f", w)) W），手机却还在充电：充电器可能没插在这个插座上。继续边充边跑。"
                    event(t, "插座已断电但手机仍在充电，充电器可能不在这个插座上")
                } else {
                    warning = "智能插座断电后手机仍在充电，暂停不了充电，继续边充边跑。"
                    event(t, "断电没生效，继续边充边跑")
                }
            }
        }
        guard level >= 0 else { return }
        switch phase {
        case .charging(let target):
            if level >= target { enterBurning(t, "电量到 \(level)%"); return }
            if level > mark.level { mark = (t, level) }
            stage = pluggedIn ? "充电到 \(target)%（现在 \(level)%），负载已停" : "请接上充电器：要充到 \(target)%（现在 \(level)%）"
            // An 80 % charge limit or Optimized Battery Charging holds the level below 90 % indefinitely.
            if target == Self.agingHigh, level >= 75, t - mark.t >= 1800 {
                warning = "电量停在 \(level)% 半小时不涨，可能开了充电上限或优化电池充电，已直接开跑。"
                enterBurning(t, "电量停在 \(level)% 不涨")
            }
        case .burning:
            if level < Self.agingLow { enterCharging(t, to: Self.agingHigh, "电量降到 \(level)%"); return }
            if level < mark.level { mark = (t, level) }
            lowestInBurn = min(lowestInBurn, level)
            if level >= lowestInBurn + 3 || t - mark.t >= 3600 {
                let text = "满载时电量不降反升或一小时没掉，充电比耗电快。换功率小的充电头（如 5W），或配智能插座自动断电。"
                if warning != text { warning = text; event(t, "充电比耗电快，电量 \(level)%") }
            }
            // Sustained stress by default: do not back off for heat, let the SoC throttle itself (logged
            // in the throttling column). Only the opt-in "pause" policy stops loads at 临界 to cool.
            if agingHeatPause, thermal == .critical {
                stopLoads()
                phase = .cooling
                coolStart = t
                stage = "过热到「临界」，负载暂停降温，降到临界以下并至少 1 分钟后继续"
                event(t, "过热暂停")
            }
        case .cooling:
            if level < Self.agingLow { enterCharging(t, to: Self.agingHigh, "电量降到 \(level)%"); return }
            // Resume as soon as it drops out of 临界 (after a short floor), not only when fully cool, so
            // the paused policy still spends most of its time under load rather than idling.
            if thermal.rawValue < ProcessInfo.ThermalState.critical.rawValue, t - coolStart >= 60 {
                phase = .burning
                stage = "第 \(cycles) 轮放电：满载跑到 \(Self.agingLow)% 以下"
                event(t, "降温完成，继续放电")
                startLoads()
            }
        }
    }

    private static func url(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return url
    }

    /// Switches the plug. Three tries; charging is checked separately, so a success here is not assumed.
    private func plug(on: Bool) {
        let what = on ? "通电" : "断电"
        switch plugType {
        case 1:
            guard let url = Self.url(on ? plugOn : plugOff) else {
                if on && plugIsOff { warning = "没填通电网址，插座可能还断着电，请手动恢复。" }
                return
            }
            plugIsOff = !on
            Task { [weak self] in
                for attempt in 1...3 {
                    if let (_, response) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 10)),
                       let code = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) { return }
                    if attempt < 3 { try? await Task.sleep(nanoseconds: 3_000_000_000) }
                }
                await self?.plugFailed(what)
            }
        case 2:
            guard let region = TuyaCloud.Region(rawValue: tuyaRegion) else { return }
            let tuya = TuyaCloud(clientId: tuyaId.trimmingCharacters(in: .whitespacesAndNewlines),
                                 secret: tuyaSecret.trimmingCharacters(in: .whitespacesAndNewlines),
                                 deviceId: tuyaDevice.trimmingCharacters(in: .whitespacesAndNewlines),
                                 host: region.host,
                                 switchCode: tuyaSwitch.isEmpty ? "switch_1" : tuyaSwitch.trimmingCharacters(in: .whitespaces))
            plugIsOff = !on
            Task { [weak self] in
                for attempt in 1...3 {
                    do { try await tuya.setSwitch(on); return }
                    catch {
                        if attempt == 3 { await self?.plugFailed(what, error.localizedDescription) }
                        else { try? await Task.sleep(nanoseconds: 3_000_000_000) }
                    }
                }
            }
        case 3:
            let plug = localPlug
            plugIsOff = !on
            enqueuePlug { [weak self] in
                for attempt in 1...3 {
                    do {
                        let ip = try await plug.locate(cached: self?.tuyaIP)
                        if self?.tuyaIP != ip { self?.tuyaIP = ip }
                        _ = try await plug.set(on, at: ip)
                        return
                    } catch {
                        if attempt == 3 { self?.plugFailed(what, error.localizedDescription) }
                        else { try? await Task.sleep(nanoseconds: 3_000_000_000) }
                    }
                }
            }
        default: return
        }
    }

    private var localPlug: TuyaLocal {
        // Local keys contain ' and " ; iOS smart punctuation may have typed them as curly quotes.
        let typed = tuyaKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = (typed.isEmpty ? Self.presetTuyaKey : typed)
            .replacingOccurrences(of: "\u{2018}", with: "'").replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"").replacingOccurrences(of: "\u{201D}", with: "\"")
        return TuyaLocal(localKey: key,
                  dp: tuyaDp.trimmingCharacters(in: .whitespaces).isEmpty ? "1" : tuyaDp.trimmingCharacters(in: .whitespaces))
    }

    private func enqueuePlug(_ op: @escaping @MainActor () async -> Void) {
        let previous = plugChain
        plugChain = Task { @MainActor in
            await previous?.value
            await op()
        }
    }

    /// Reads the plug's power meter every 10 s during a run (its reading lags the relay by ~10 s anyway).
    private func pollPlug(_ t: Int) {
        guard plugType == 3, plugConfigured, !plugPolling, t - lastPlugPoll >= 10 else { return }
        lastPlugPoll = t
        plugPolling = true
        let plug = localPlug
        enqueuePlug { [weak self] in
            guard let self else { return }
            defer { self.plugPolling = false }
            do {
                var state: TuyaLocal.State
                if let s = try? await plug.status(at: self.tuyaIP) { state = s } else {
                    let ip = try await plug.locate(cached: self.tuyaIP)
                    self.tuyaIP = ip
                    state = try await plug.status(at: ip)
                }
                guard self.running else { return }
                self.plugWatts = state.watts
                if self.plugReadFailing { self.plugReadFailing = false; self.event(self.elapsed, "插座读数恢复") }
            } catch {
                guard self.running else { return }
                self.plugWatts = nil
                if !self.plugReadFailing { self.plugReadFailing = true; self.event(self.elapsed, "读不到插座功率：\(error.localizedDescription)") }
            }
        }
    }

    var plugWattsLabel: String {
        plugWatts.map { String(format: "%.1f W", $0) } ?? (plugReadFailing ? "读不到" : "等待读数")
    }

    private var elapsed: Int { Int(Date().timeIntervalSince(began)) }
    private var plugField: String { plugType == 3 ? plugWatts.map { String(format: "%.1f", $0) } ?? "" : "" }

    /// Settings-page check for the Tuya LAN plug: find it and read it, or switch it (nil = read only).
    func testLocalPlug(_ on: Bool?) {
        guard !running, !plugTesting else { return }
        let plug = localPlug
        plugTesting = true
        plugTest = "正在找插座…"
        enqueuePlug { [weak self] in
            do {
                let ip = try await plug.locate(cached: self?.tuyaIP)
                self?.tuyaIP = ip
                let s: TuyaLocal.State
                if let on { s = try await plug.set(on, at: ip) } else { s = try await plug.status(at: ip) }
                self?.plugTest = "找到了：\(ip)，现在\(s.on ? "通电" : "断电")" + (s.watts.map { String(format: "，%.1f W", $0) } ?? "")
            } catch { self?.plugTest = error.localizedDescription }
            self?.plugTesting = false
        }
    }

    private func plugFailed(_ what: String, _ detail: String = "") {
        warning = "智能插座\(what)失败。" + (detail.isEmpty ? "检查网址和网络。" : detail)
        if running { event(Int(Date().timeIntervalSince(began)), "插座\(what)失败：\(detail)") }
    }

    /// A phase change in the CSV. Starts with "#", so older readers skip it.
    private func event(_ t: Int, _ text: String) {
        write("# phase,\(t),\(battery),\(text.replacingOccurrences(of: ",", with: "，"))")
    }

    private var wattsField: String { power.watts.map { String(format: "%.1f", $0) } ?? "" }
    private var pluggedIn: Bool { [.charging, .full].contains(UIDevice.current.batteryState) }

    private func readDevice() {
        let level = UIDevice.current.batteryLevel
        battery = level < 0 ? -1 : Int((level * 100).rounded())
        thermal = ProcessInfo.processInfo.thermalState
        lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    private func tick() {
        readDevice()
        healthTick += 1
        if healthTick % 30 == 0 { health = BatteryHealth.read() } // refresh every 30 s, idle or running
        guard running else { return }
        let t = Int(Date().timeIntervalSince(began))
        power.add(t: t, level: battery, pluggedIn: pluggedIn)
        shownSeconds = limit > 0 ? max(0, limit - t) : t
        if flag != nil { cpu = cpuMeter.take(); gpu = gpuMeter.take(); ane = aneMeter.take() }
        if let note = extra?.take() { extraNote = note }
        if flag != nil, useSensors {
            sensorRate = sensors.rate; sensorNote = sensors.problems
            sensorText = sensors.readings.dropFirst().map { "\($0.0) \($0.1)" }.joined(separator: " · ")
        }
        if flag != nil, useMotor { motorNote = motor.status }
        cpuNote = cpuMeter.message; gpuNote = gpuMeter.message; aneNote = aneMeter.message
        if t - lastSample >= 5 {
            lastSample = t
            saved += 1
            samples.append(Sample(t: t, cpu: cpu, gpu: gpu, ane: ane))
            if samples.count > 720 { samples.removeFirst() } // the chart shows the last hour; the file keeps all
            // throttling: the SoC starts clocking down to shed heat at .serious; 1 marks that it is.
            let throttling = thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue ? 1 : 0
            write(String(format: "%d,%d,%@,%.1f,%.1f,%.1f,", t, battery, thermal.label, cpu, gpu, ane) + wattsField + ",\(throttling),\(plugField),\(sensorRate)")
        }
        pollPlug(t)
        if limit > 0, t >= limit { stop("到时自动停止"); return }
        if aging { steer(t) }
        else if thermal == .critical { stop("过热，已自动停止") }
    }

    // MARK: Files. Each line is forced to disk, so a sudden shutdown costs at most five seconds.

    private func openFile() {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = Self.folder.appendingPathComponent("\(f.string(from: began)).csv")
        FileManager.default.createFile(atPath: url.path, contents: Data([0xEF, 0xBB, 0xBF]))
        file = try? FileHandle(forWritingTo: url)
        _ = try? file?.seekToEnd()
        if file == nil { message = "无法写入记录文件" }
        let degrees = outdoor.replacingOccurrences(of: ",", with: ".")
        write("# start,\(modeName),\(useCPU ? threads : 0),\(battery),\(degrees),\(power.capacityWh)")
        write("# health_start,\(startHealth.csvFields)") // health_percent,cycle_count,full_mah,design_mah
        write("seconds,battery_percent,thermal_state,cpu_gflops,gpu_gflops,ane_gflops,estimated_average_watts,thermal_throttling,plug_watts,sensor_readings_per_s")
    }

    private func write(_ line: String) {
        guard let file else { return }
        do {
            try file.write(contentsOf: Data((line + "\n").utf8))
            try file.synchronize()
        } catch { message = "记录写入失败：\(error.localizedDescription)" }
    }

    func loadRecords() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        records = files.filter { $0.pathExtension == "csv" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .compactMap(read)
        if running { records = Array(records.dropFirst()) } // the open file is the live run, shown above
    }

    private func read(_ url: URL) -> Record? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = text.replacingOccurrences(of: "\u{FEFF}", with: "").split(separator: "\n")
            .map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
        guard let head = lines.first, head.count >= 5, head[0] == "# start" else { return nil }
        let data = lines.filter { $0.count >= 6 && // files from before 1.6 have no watts column
            Int($0[0]) != nil }
        let end = lines.last.flatMap { $0[0] == "# end" && $0.count >= 4 ? $0 : nil }
        let cycles = lines.filter { $0[0] == "# phase" && $0.count >= 4 && $0[3].contains("放电开始") }.count
        func healthField(_ tag: String, _ col: Int) -> String? {
            lines.first { $0[0] == tag && $0.count > col && !$0[col].isEmpty }.map { $0[col] }
        }
        let healthText: String? = {
            let h0 = healthField("# health_start", 1), h1 = healthField("# health_end", 1)
            let c0 = healthField("# health_start", 2), c1 = healthField("# health_end", 2)
            var parts: [String] = []
            if let h0 { parts.append(h1 != nil && h1 != h0 ? "健康度 \(h0)%→\(h1!)%" : "健康度 \(h0)%") }
            if let c0 { parts.append(c1 != nil && c1 != c0 ? "循环 \(c0)→\(c1!) 次" : "循环 \(c0) 次") }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }()
        let seconds = Int(end?[1] ?? data.last?[0] ?? "0") ?? 0
        let last = end?[2] ?? data.last?[1] ?? head[3]
        let watts = end.map { $0.count > 4 ? $0[4] : "" } ?? data.last.map { $0.count > 6 ? $0[6] : "" } ?? ""
        let hottest = ["临界", "严重", "偏热", "正常"].first { state in data.contains { $0[2] == state } }
        let throttled = data.filter { $0.count > 7 && $0[7] == "1" }.count * 5 // seconds spent thermally throttled
        let plugPeak = data.compactMap { $0.count > 8 ? Double($0[8]) : nil }.max() // files before 2.6 have no plug column
        let detail = [url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: ".", with: ":"),
                      head[4].isEmpty ? nil : "\(head[4])°C", "电量 \(head[3])% → \(last)%",
                      watts.isEmpty ? nil : "平均功耗约 \(watts) W",
                      hottest.map { "最高发热 \($0)" }, throttled > 0 ? "热降频 \(clock(throttled))" : nil,
                      plugPeak.map { String(format: "插座最高 %.1f W", $0) },
                      cycles > 0 && end == nil ? "老化 \(cycles) 轮" : nil,
                      healthText, end?[3] ?? "意外中断（关机或 App 被关闭）"]
            .compactMap { $0 }.joined(separator: " · ")
        return Record(url: url, title: "\(head[1]) · \(clock(seconds))", detail: detail, cutOff: end == nil)
    }

    func delete(_ record: Record) {
        try? FileManager.default.removeItem(at: record.url)
        loadRecords()
    }
}
