import SwiftUI
import WatchKit

/// Heat mode on the watch: CPU and Neural Engine at full load until the time is up, the user stops
/// it, or the watch gets critically hot. No camera, flash or GPU here. Each run writes a CSV to the
/// app's Documents folder every 5 s (copy it off with `devicectl device copy from --domain-type
/// appDataContainer`), so foreground and dimmed-screen throughput can be compared.
@MainActor
final class Heater: ObservableObject {
    @AppStorage("cpu") var useCPU = true
    @AppStorage("ane") var useANE = true
    @AppStorage("sensors") var useSensors = true // started by the view, see SensorLoad
    @AppStorage("motor") var useMotor = true // started by the view, see MotorLoad
    @AppStorage("minutes") var minutes = 10 // 0 = never stop automatically

    @Published private(set) var running = false
    @Published private(set) var shownSeconds = 0 // time left, or time elapsed when there is no limit
    @Published private(set) var cpu = 0.0
    @Published private(set) var ane = 0.0
    @Published private(set) var note = "" // a load that failed to start
    @Published private(set) var battery = -1
    @Published private(set) var startBattery = -1
    @Published private(set) var thermal = ProcessInfo.ThermalState.nominal
    @Published private(set) var message = ""
    /// Set by the view: how the screen is shown (active, dimmed or background) and which background
    /// session is running ("therapy", "workout", or empty). Logged with each row.
    var screen = "active", session = ""
    /// Also set by the view, for the log: sensor readings per second, heart rate from the workout session.
    var sensorRate = 0, heartRate: Double?

    private let cpuMeter = Meter(), aneMeter = Meter()
    private var flag: RunFlag?, began = Date(), limit = 0, timer: Timer?
    private var lowest: Int?, firstLow: (t: Int, level: Int)?, lastLow: (t: Int, level: Int)?
    private var file: FileHandle?, lastRow = 0, cpuSum = 0.0, aneSum = 0.0, sums = 0
    private static let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    init() {
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        read()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    var modeName: String {
        [useCPU ? "CPU" : nil, useANE ? "神经引擎" : nil, useSensors ? "传感器" : nil, useMotor ? "马达" : nil].compactMap { $0 }.joined(separator: " + ")
    }

    func start() {
        guard !running, useCPU || useANE || useSensors || useMotor else { return }
        read()
        began = Date(); limit = minutes * 60; shownSeconds = limit
        startBattery = battery; lowest = nil; firstLow = nil; lastLow = nil
        message = ""; note = ""; cpu = 0; ane = 0
        lastRow = 0; cpuSum = 0; aneSum = 0; sums = 0
        openFile()
        let flag = RunFlag()
        self.flag = flag
        [cpuMeter, aneMeter].forEach { $0.reset() }
        if useCPU { CPULoad.start(threads: ProcessInfo.processInfo.activeProcessorCount, flag: flag, meter: cpuMeter) }
        if useANE {
            if let url = ANELoad.modelURL { ANELoad.start(model: url, flag: flag, meter: aneMeter) }
            else { aneMeter.message = "安装包里缺少模型" }
        }
        running = true
    }

    func stop(_ reason: String) {
        guard running else { return }
        flag?.stop(); flag = nil
        running = false
        cpu = 0; ane = 0
        message = [reason, drainLabel.map { "耗电 \($0)" }].compactMap { $0 }.joined(separator: "，")
        write("# end,\(Int(Date().timeIntervalSince(began))),\(battery),\(clean(message))")
        try? file?.close(); file = nil
    }

    /// Battery percent lost per hour, timed from one new low to a later one: at those moments the true
    /// level is known whatever the step size. Needs a 3-point drop over at least a minute.
    var drainLabel: String? {
        guard let a = firstLow, let b = lastLow, a.level - b.level >= 3, b.t - a.t >= 60 else { return nil }
        return String(format: "约 %.0f%%/小时", Double(a.level - b.level) / (Double(b.t - a.t) / 3600))
    }

    private var pluggedIn: Bool { [.charging, .full].contains(WKInterfaceDevice.current().batteryState) }

    private func read() {
        let level = WKInterfaceDevice.current().batteryLevel
        battery = level < 0 ? -1 : Int((level * 100).rounded())
        thermal = ProcessInfo.processInfo.thermalState
    }

    private func tick() {
        read()
        guard running else { return }
        let t = Int(Date().timeIntervalSince(began))
        shownSeconds = limit > 0 ? max(0, limit - t) : t
        cpu = cpuMeter.take(); ane = aneMeter.take()
        cpuSum += cpu; aneSum += ane; sums += 1
        if t - lastRow >= 5 {
            // Averages of the 1 s readings since the last row. Ticks can arrive late while the app is in
            // the background, but each reading covers the time since the previous one, so none is lost.
            write(String(format: "%d,%.1f,%.1f,%d,%@,%@,%@,%d,", t, cpuSum / Double(sums), aneSum / Double(sums),
                         battery, thermal.label, screen, session, sensorRate) + (heartRate.map { String(format: "%.0f", $0) } ?? ""))
            lastRow = t; cpuSum = 0; aneSum = 0; sums = 0
        }
        note = [cpuMeter.message, aneMeter.message].filter { !$0.isEmpty }.joined(separator: "\n")
        if pluggedIn { lowest = nil; firstLow = nil; lastLow = nil } // charging hides the drain; start over
        else if battery >= 0 {
            if let low = lowest, battery < low {
                if firstLow == nil { firstLow = (t, battery) }
                lastLow = (t, battery)
            }
            lowest = min(lowest ?? battery, battery)
        }
        if limit > 0, t >= limit { stop("到时自动停止") }
        else if thermal == .critical { stop("过热，已自动停止") }
    }

    /// Something worth seeing next to the numbers, such as the runtime session ending.
    func event(_ text: String) {
        guard running else { return }
        write("# event,\(Int(Date().timeIntervalSince(began))),\(clean(text))")
    }

    private func clean(_ text: String) -> String {
        text.replacingOccurrences(of: ",", with: "，").replacingOccurrences(of: "\n", with: " ")
    }

    private func openFile() {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = Self.folder.appendingPathComponent("heat \(f.string(from: began)).csv")
        FileManager.default.createFile(atPath: url.path, contents: Data([0xEF, 0xBB, 0xBF]))
        file = try? FileHandle(forWritingTo: url)
        _ = try? file?.seekToEnd()
        write("# start,\(modeName),\(battery),\(minutes)")
        write("seconds,cpu_gflops,ane_gflops,battery_percent,thermal_state,screen,background_session,sensor_readings_per_s,heart_rate")
    }

    /// Forced to disk line by line, so a killed app still leaves everything up to its last row.
    private func write(_ line: String) {
        guard let file else { return }
        try? file.write(contentsOf: Data((line + "\n").utf8))
        try? file.synchronize()
    }
}
