import Foundation

enum BenchItem: String, CaseIterable, Codable {
    case cpuSingle = "CPU 单核", cpuAll = "CPU 多核", gpu = "GPU", ane = "神经引擎"

    /// The units this device can load. Apple Watch has no Metal, so no GPU item there.
    static var available: [BenchItem] {
        #if canImport(Metal)
        allCases
        #else
        [.cpuSingle, .cpuAll, .ane]
        #endif
    }
}

struct BenchValue: Codable { let peak: Double, average: Double }

struct BenchResult: Codable, Identifiable {
    let date: Date, device: String, values: [String: BenchValue], thermal: String, lowPower: Bool
    let rounds: [Int]? // score of each full round; nil in results saved by older versions
    var id: Date { date }
    func value(_ item: BenchItem) -> BenchValue? { values[item.rawValue] }

    var score: Int? { Self.score(values) }

    /// Geometric mean of the averages, so no single unit dominates. Only when every available unit worked.
    /// The watch has three units instead of four, so its score is not comparable with a phone's.
    static func score(_ values: [String: BenchValue]) -> Int? {
        let v = BenchItem.available.compactMap { values[$0.rawValue]?.average }
        guard v.count == BenchItem.available.count, v.allSatisfy({ $0 > 0 }) else { return nil }
        return Int(exp(v.map(log).reduce(0, +) / Double(v.count)).rounded())
    }

    /// "2172 → 1980，保持 91%": how much speed is left in the last round.
    var stability: String? {
        guard let rounds, rounds.count > 1, let first = rounds.first, let last = rounds.last, first > 0 else { return nil }
        return "\(rounds.count) 轮，首轮 \(first) → 末轮 \(last)，保持 \(last * 100 / first)%"
    }

    var text: String {
        var lines = ["雪地负载跑分 · \(device)", date.formatted(date: .numeric, time: .shortened)]
        if let score { lines.append("综合分 \(score)") }
        if let stability { lines.append(stability) }
        for item in BenchItem.available {
            if let v = value(item) { lines.append("\(item.rawValue)：平均 \(Int(v.average))，峰值 \(Int(v.peak)) GFLOPS") }
        }
        lines.append("测试中最高发热：\(thermal)\(lowPower ? "，低电量模式" : "")")
        return lines.joined(separator: "\n")
    }
}

/// Runs each unit alone at full load, with a rest in between, so they do not share power or heat.
/// Rounds repeat until the auto-stop time is up, or for ever when there is none; the unfinished last round is thrown away.
@MainActor
final class Benchmark: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var phase = ""
    @Published private(set) var live = 0.0
    @Published private(set) var shownSeconds = 0 // time left, or time elapsed when there is no limit
    @Published private(set) var endless = false
    @Published private(set) var round = 1
    @Published private(set) var message = ""
    @Published private(set) var results: [BenchResult] = []

    static let warmUp = 2.0, measure = 10, rest = 8.0
    private static let key = "benchmarks"

    private var task: Task<Void, Never>?, flag: RunFlag?, began = Date(), deadline = Date()
    private var over: Bool { Task.isCancelled || Date() >= deadline }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.key) {
            results = (try? JSONDecoder().decode([BenchResult].self, from: data)) ?? []
        }
    }

    /// 0 seconds means no time limit.
    func start(seconds: Int) {
        guard !running else { return }
        running = true; message = ""; round = 1; shownSeconds = seconds
        endless = seconds == 0
        began = Date()
        deadline = endless ? .distantFuture : began.addingTimeInterval(Double(seconds))
        task = Task { await run() }
    }

    func cancel(_ reason: String) {
        guard running else { return }
        message = reason
        flag?.stop(); task?.cancel()
    }

    func clear() { results = []; save() }

    private func run() async {
        var done: [[String: BenchValue]] = [], problems: [String] = []
        var hottest = ProcessInfo.processInfo.thermalState
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

        while !over {
            round = done.count + 1
            var values: [String: BenchValue] = [:]
            for item in BenchItem.available {
                if !(done.isEmpty && item == .cpuSingle) { phase = "冷却中"; live = 0; await pause(Self.rest) }
                if over { break }
                phase = item.rawValue
                let flag = RunFlag(), meter = Meter()
                self.flag = flag
                begin(item, flag, meter)
                while item == .ane, meter.message == ANELoad.loading, !over { await pause(0.2) }
                await pause(Self.warmUp)
                _ = meter.take()
                var samples: [Double] = []
                while samples.count < Self.measure, !over {
                    await pause(1)
                    live = meter.take()
                    samples.append(live)
                    let now = ProcessInfo.processInfo.thermalState
                    if now.rawValue > hottest.rawValue { hottest = now }
                    if now == .critical { cancel("过热，跑分已停止") }
                }
                flag.stop()
                if !meter.message.isEmpty {
                    let problem = "\(item.rawValue)：\(meter.message)"
                    if !problems.contains(problem) { problems.append(problem) }
                }
                guard samples.count == Self.measure, !Task.isCancelled else { break }
                let average = samples.reduce(0, +) / Double(samples.count)
                if average > 0 { values[item.rawValue] = BenchValue(peak: samples.max() ?? 0, average: average) }
                if item == BenchItem.available.last {
                    done.append(values)
                    record(done, hottest.label, lowPower)
                }
            }
        }

        if !Task.isCancelled { message = problems.joined(separator: "\n") }
        flag = nil; task = nil; live = 0; phase = ""; running = false
    }

    /// Saved after every full round, so a run ended by heat, the user or an empty battery still counts.
    private func record(_ done: [[String: BenchValue]], _ thermal: String, _ lowPower: Bool) {
        var total: [String: BenchValue] = [:]
        for item in BenchItem.available {
            let v = done.compactMap { $0[item.rawValue] }
            if !v.isEmpty { total[item.rawValue] = BenchValue(peak: v.map(\.peak).max()!, average: v.map(\.average).reduce(0, +) / Double(v.count)) }
        }
        let result = BenchResult(date: began, device: Self.device, values: total, thermal: thermal, lowPower: lowPower,
                                 rounds: done.compactMap(BenchResult.score))
        if results.first?.date == began { results[0] = result } else { results.insert(result, at: 0) }
        results = Array(results.prefix(20))
        save()
    }

    private func begin(_ item: BenchItem, _ flag: RunFlag, _ meter: Meter) {
        switch item {
        case .cpuSingle: CPULoad.start(threads: 1, flag: flag, meter: meter)
        case .cpuAll: CPULoad.start(threads: ProcessInfo.processInfo.activeProcessorCount, ramp: 0, flag: flag, meter: meter)
        case .gpu:
            #if canImport(Metal)
            do { try GPULoad(flag: flag, meter: meter).start() }
            catch { meter.message = "启动失败：\(error.localizedDescription)" }
            #else
            meter.message = "这台设备没有可用的 GPU"
            #endif
        case .ane:
            if let url = ANELoad.modelURL { ANELoad.start(model: url, flag: flag, meter: meter) }
            else { meter.message = "安装包里缺少模型" }
        }
    }

    /// Waits, keeps the countdown current, and returns early when the time is up or the run is cancelled.
    private func pause(_ seconds: Double) async {
        let end = min(deadline, Date().addingTimeInterval(seconds))
        while !Task.isCancelled, Date() < end {
            try? await Task.sleep(for: .seconds(min(1, max(0.01, end.timeIntervalSinceNow))))
            shownSeconds = endless ? Int(Date().timeIntervalSince(began)) : max(0, Int(deadline.timeIntervalSinceNow.rounded(.up)))
        }
    }

    private func save() { UserDefaults.standard.set(try? JSONEncoder().encode(results), forKey: Self.key) }

    private static let device: String = {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }()
}
