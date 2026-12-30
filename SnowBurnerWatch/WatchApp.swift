import SwiftUI

@main
struct SnowBurnerWatchApp: App {
    var body: some Scene {
        WindowGroup { WatchView() }
    }
}

struct WatchView: View {
    @StateObject private var heat = Heater()
    @StateObject private var bench = Benchmark()
    @StateObject private var awake = Awake()
    @StateObject private var sensors = SensorLoad()
    @StateObject private var motor = MotorLoad()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var dimmed

    private var busy: Bool { heat.running || bench.running }
    private var screenState: String { scenePhase == .background ? "background" : dimmed ? "dimmed" : scenePhase == .inactive ? "inactive" : "active" }
    private static let durations = [5, 10, 20, 30, 60, 0]

    var body: some View {
        Group {
            if heat.running {
                RunView(title: heat.modeName, time: clock(heat.shownSeconds),
                        rows: [heat.useCPU ? ("CPU", "\(Int(heat.cpu)) GFLOPS") : nil,
                               heat.useANE ? ("神经引擎", "\(Int(heat.ane)) GFLOPS") : nil]
                            .compactMap { $0 } + (heat.useSensors ? sensors.readings : [])
                            + (heat.useMotor ? [("马达", motor.status)] : [])
                            + [awake.heartRate.map { ("心率", "\(Int($0)) 次/分") },
                               ("电量", heat.startBattery >= 0 && heat.startBattery != heat.battery
                                   ? "\(heat.startBattery)% → \(percent(heat.battery))" : percent(heat.battery)),
                               ("发热", heat.thermal.label)].compactMap { $0 },
                        note: [heat.note, heat.useSensors ? sensors.problems : "", awake.note].filter { !$0.isEmpty }.joined(separator: "\n")) {
                    heat.stop("已手动停止")
                }
            } else if bench.running {
                RunView(title: "跑分第 \(bench.round) 轮 · \(bench.phase)", time: clock(bench.shownSeconds),
                        rows: [("当前", "\(Int(bench.live)) GFLOPS"), ("发热", heat.thermal.label)], note: awake.note) {
                    bench.cancel("跑分已取消，只保留跑完的轮次")
                }
            } else {
                NavigationStack { home }
            }
        }
        .onChange(of: busy) { _, now in now ? awake.begin() : awake.end() }
        // What the CSV log needs to tell foreground from dimmed or background running.
        .onChange(of: screenState, initial: true) { _, now in heat.screen = now }
        .onChange(of: awake.running, initial: true) { _, now in heat.session = now; sensors.workout(now == Awake.Mode.workout.rawValue) }
        .onChange(of: heat.running) { _, now in
            if now, heat.useSensors { sensors.start(); sensors.workout(awake.running == Awake.Mode.workout.rawValue) } else { sensors.stop() }
            if now, heat.useMotor { motor.start() } else { motor.stop() }
        }
        .onChange(of: sensors.rate) { _, now in heat.sensorRate = now }
        .onChange(of: awake.heartRate) { _, now in heat.heartRate = now }
        .onChange(of: awake.note) { _, now in if !now.isEmpty { heat.event(now) } }
        #if DEBUG
        // Simulator checks without tapping: simctl launch ... -autostart heat|bench
        .onAppear {
            switch UserDefaults.standard.string(forKey: "autostart") {
            case "heat": heat.start()
            case "bench": bench.start(seconds: 60)
            default: break
            }
        }
        #endif
        .onChange(of: scenePhase) { _, phase in
            // Without the runtime session the app is suspended in the background, and a paused
            // benchmark would score the pause. Heat mode just resumes when the app comes back.
            if phase == .background, bench.running, awake.running.isEmpty { bench.cancel("App 被系统挂起，跑分已停止") }
        }
    }

    private var home: some View {
        List {
            Section {
                row("电量", percent(heat.battery))
                row("发热", heat.thermal.label)
            }
            Section("加热") {
                Toggle("CPU", isOn: $heat.useCPU)
                Toggle("神经引擎", isOn: $heat.useANE)
                Toggle("传感器", isOn: $heat.useSensors)
                Toggle("马达", isOn: $heat.useMotor)
                Picker("时长", selection: $heat.minutes) {
                    ForEach(Self.durations, id: \.self) { Text(duration($0)).tag($0) }
                }
                Picker("后台方式", selection: $awake.mode) {
                    ForEach(Awake.Mode.allCases, id: \.rawValue) { Text(Awake.label($0.rawValue)).tag($0.rawValue) }
                }
                .disabled(busy)
                Button("开始加热") { heat.start() }
                    .disabled(!heat.useCPU && !heat.useANE && !heat.useSensors && !heat.useMotor)
                if !heat.message.isEmpty { Text(heat.message).font(.footnote).foregroundStyle(.orange) }
            }
            Section("跑分") {
                Button("跑分（\(duration(heat.minutes))）") { bench.start(seconds: heat.minutes * 60) }
                if heat.thermal != .nominal { Text("表还热，凉到「正常」再跑分才准。").font(.footnote).foregroundStyle(.orange) }
                if !bench.message.isEmpty { Text(bench.message).font(.footnote).foregroundStyle(.orange) }
                if let r = bench.results.first { result(r) }
            }
            if bench.results.count > 1 {
                Section("以前的成绩") {
                    ForEach(bench.results.dropFirst()) { old in
                        VStack(alignment: .leading) {
                            Text(old.score.map { "综合分 \($0)" } ?? "未跑完一轮").font(.headline)
                            Text(old.date.formatted(date: .numeric, time: .shortened)).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Button("清空成绩", role: .destructive) { bench.clear() }
                }
            }
            Section {
                Text("屏幕变暗（约 1 分钟不碰）后，watchOS 会把 App 当后台程序，降到省电核心并限制 CPU，加热明显变弱；点一下屏幕就恢复满载。想一直满载，就隔一会儿点一下屏幕，或在 设置 → 显示与亮度 → 唤醒时长 里选最长。「后台方式」决定变暗后靠什么继续跑：默认用体能训练，实测变暗 13 分钟仍在跑，第一次会要健康权限，不往健康里存数据；理疗会话实测变暗后约 1 分钟负载就停了，几分钟后被系统关掉。「传感器」会把能开的都开到最高频率：GPS、指南针、运动传感器、气压计、蓝牙扫描、麦克风，体能训练时还有心率，第一次会依次要权限，读数只显示不保存。每次加热都会存一份记录（CSV）。手表没有 GPU 可用，综合分是 CPU 单核、多核和神经引擎三项，和手机的分数不能直接比。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("雪地负载")
    }

    private func result(_ r: BenchResult) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(r.score.map { "综合分 \($0)" } ?? "未跑完一轮").font(.title3.bold())
            if let s = r.stability { Text(s).font(.footnote) }
            ForEach(BenchItem.available, id: \.self) { item in
                if let v = r.value(item) { Text("\(item.rawValue) \(Int(v.average)) GFLOPS").font(.footnote).monospacedDigit() }
            }
            Text("最高发热 \(r.thermal)\(r.lowPower ? "，低电量模式" : "")").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func row(_ key: String, _ value: String) -> some View {
        HStack { Text(key); Spacer(); Text(value).monospacedDigit() }
    }

    private func percent(_ level: Int) -> String { level < 0 ? "读不到" : "\(level)%" }
    private func duration(_ minutes: Int) -> String { minutes == 0 ? "不限时" : "\(minutes) 分钟" }
}

/// Shown while a load runs: falling snow under a small readout and a stop button.
private struct RunView: View {
    let title: String, time: String, rows: [(String, String)], note: String, stop: () -> Void
    @State private var born = Date()

    var body: some View {
        ZStack {
            TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                Canvas { ctx, size in Snowfall.draw(ctx, size, context.date.timeIntervalSince(born)) }
            }
            .ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.footnote).lineLimit(2)
                    Text(time).font(.system(size: 40, weight: .bold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
                    ForEach(rows, id: \.0) { row in
                        HStack { Text(row.0); Spacer(); Text(row.1).bold().monospacedDigit() }.font(.footnote)
                    }
                    if !note.isEmpty { Text(note).font(.caption2).foregroundStyle(.orange).padding(.top, 2) }
                    Button("停止", role: .destructive, action: stop).padding(.top, 6)
                }
                .padding(.horizontal, 6)
                .foregroundStyle(Color(white: 0.9))
                .shadow(color: .black, radius: 4)
            }
        }
        .background(Color(red: 0.02, green: 0.035, blue: 0.06))
    }
}
