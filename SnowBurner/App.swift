import Combine
import QuartzCore
import SwiftUI
import UIKit.UIGestureRecognizerSubclass

@main
struct SnowBurnerApp: App {
    var body: some Scene { WindowGroup { ContentView().preferredColorScheme(.light) } }
}

// Read in snow glare with gloves on: white ground, near-black text, oversized targets.
private extension Color {
    static let ink = Color(red: 0.06, green: 0.09, blue: 0.12)
    static let soft = Color(red: 0.29, green: 0.35, blue: 0.40)
    static let ice = Color(red: 0.93, green: 0.95, blue: 0.96)
    static let hot = Color(red: 0.77, green: 0.23, blue: 0.02)
    static let ember = Color(red: 1.0, green: 0.66, blue: 0.2)
    static let blue2 = Color(red: 0.08, green: 0.35, blue: 0.54)
    static let moss = Color(red: 0.16, green: 0.42, blue: 0.22)
}

struct ContentView: View {
    @StateObject private var s = Session()
    @StateObject private var bench = Benchmark()
    @State private var showScene = false
    @State private var rateLock = FrameRateLock()
    @State private var lastTouch = Date()
    private let clockTick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    @Environment(\.scenePhase) private var phase
    private enum Field { case capacity, outdoor, plugOff, plugOn, tuyaId, tuyaSecret, tuyaDevice, tuyaSwitch, tuyaKey, tuyaDp }
    @FocusState private var typing: Field?

    private var busy: Bool { s.running || bench.running }

    var body: some View {
        ZStack {
            controls
            if showScene && busy { scene.transition(.opacity) }
        }
        .statusBarHidden(showScene && busy)
        .persistentSystemOverlays(showScene && busy ? .hidden : .automatic)
        .onChange(of: busy) { _, now in
            UIApplication.shared.isIdleTimerDisabled = now
            now ? rateLock.start() : rateLock.stop()
            lastTouch = Date()
            withAnimation { showScene = now }
        }
        // Back to the moving picture after 30 s, so the still control page never stays up for long.
        .onReceive(clockTick) { now in
            if busy, !showScene, now.timeIntervalSince(lastTouch) > 30 { withAnimation { showScene = true } }
        }
        .onChange(of: phase) { _, new in
            if new == .background { // iOS forbids GPU work in the background
                s.stop("锁屏或切到后台，已停止")
                bench.cancel("锁屏或切到后台，跑分已停止")
            }
        }
    }

    private var scene: some View {
        Group {
            if bench.running {
                SnowScene(title: "跑分第 \(bench.round) 轮 · \(bench.phase)", time: clock(bench.shownSeconds),
                          rows: [("当前", "\(Int(bench.live)) GFLOPS"), ("发热", s.thermal.label)], footer: "轻点屏幕返回，跑分不会中断")
            } else {
                SnowScene(title: s.aging && !s.stage.isEmpty ? s.stage : s.modeName, time: clock(s.shownSeconds),
                          rows: [s.useCPU ? ("CPU", "\(Int(s.cpu))") : nil, s.useGPU ? ("GPU", "\(Int(s.gpu))") : nil,
                                 s.useANE ? ("神经引擎", "\(Int(s.ane))") : nil, s.useExtra ? ("外设", s.extraNote) : nil,
                                 s.useSensors ? ("传感器", "\(s.sensorRate) 次/秒") : nil,
                                 s.useMotor ? ("马达", s.motorNote) : nil,
                                 ("发热", s.thermal.label), ("电量", s.battery < 0 ? "未知" : "\(s.battery)%"),
                                 ("平均功耗", s.power.label), s.plugType == 3 ? ("插座功率", s.plugWattsLabel) : nil].compactMap { $0 },
                          footer: s.warning.isEmpty ? "轻点屏幕返回控制页，负载不会中断" : s.warning)
            }
        }
        .onTapGesture { lastTouch = Date(); withAnimation { showScene = false } }
    }

    private var controls: some View {
        GeometryReader { geo in
            // Full height: the keyboard must not flip the layout while someone is typing.
            let height = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
            let folds = Fold.divisions(geo)
            if folds.contains(where: { $0.width > $0.height }) {
                laptop
            } else if !folds.isEmpty || (geo.size.width > height && geo.size.width >= 700) {
                columns(fold: folds.first, width: geo.size.width)
            } else {
                pane { readings; actions; details }
            }
        }
        .background(Color.white)
        .foregroundStyle(Color.ink)
        .scrollDismissesKeyboard(.interactively)
        .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("完成") { typing = nil } } }
        .background(TouchWatcher { lastTouch = Date() })
    }

    /// Both columns share one scroll view, so a drag works wherever the finger lands. With a column
    /// each, the short left one could not move and the page looked stuck on an open iPhone Duo.
    private func columns(fold: CGRect?, width: CGFloat) -> some View {
        ScrollView {
            HStack(alignment: .top, spacing: 0) {
                column { readings; actions }.frame(width: fold?.minX ?? width / 2)
                column { details }.padding(.leading, fold?.width ?? 0)
            }
        }
    }

    /// Half-folded like a laptop: readings on the upright half, every control on the flat half.
    @ViewBuilder private var laptop: some View {
        if #available(iOS 27.1, *) {
            ArrangementView { pane { readings } } secondary: { pane { actions; details } }
                .arrangementViewStyle(.split)
        }
    }

    private func pane<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        ScrollView { column(content) }
    }

    private func column<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 16, content: content)
            .padding(18)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var readings: some View {
        stage
        meters
        if s.running {
            HStack {
                Text("平均功耗（估算）").font(.headline)
                Spacer()
                Text(s.power.label).font(.title3.bold()).monospacedDigit()
            }
            if s.plugType == 3 {
                HStack {
                    Text("插座功率（墙插端）").font(.headline)
                    Spacer()
                    Text(s.plugWattsLabel).font(.title3.bold()).monospacedDigit()
                }
            }
        }
        if s.running || !s.samples.isEmpty { trend }
    }

    @ViewBuilder private var actions: some View {
        startButton.disabled(bench.running).opacity(bench.running ? 0.45 : 1)
        benchmark
        if !s.message.isEmpty { Text(s.message).foregroundStyle(Color.ink) }
    }

    @ViewBuilder private var details: some View {
        setup.disabled(busy).opacity(busy ? 0.45 : 1)
        history
        notes
    }

    private var stage: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("发热 \(s.thermal.label) · 电量 \(s.battery < 0 ? "未知" : "\(s.battery)%")").font(.headline)
            if let line = s.health.line {
                Text("电池 \(line)").font(.subheadline).foregroundStyle(Color.blue2)
            } else {
                Text("电池健康度读不到：当前安装方式被系统沙盒限制，需用 TrollStore 等带权限的方式安装。")
                    .font(.footnote).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            }
            Text(bench.running ? clock(bench.shownSeconds) : s.running ? clock(s.shownSeconds) : idleTime)
                .font(.system(size: 92, weight: .bold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.5)
            if s.lowPower { Text("低电量模式已开，负载会被系统限制").font(.subheadline) }
            if s.running && s.aging {
                Text("\(s.stage) · 已完成 \(max(0, s.cycles - 1)) 轮").font(.headline)
                if !s.warning.isEmpty { Text(s.warning).font(.subheadline).foregroundStyle(Color.hot) }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(busy ? Color.ember : Color.ice, in: RoundedRectangle(cornerRadius: 14))
    }

    private var idleTime: String {
        if s.aging { return s.agingHours == 0 ? "无限期" : clock(s.agingHours * 3600) }
        return s.minutes == 0 ? "无限期" : clock(s.minutes * 60)
    }

    private var meters: some View {
        VStack(spacing: 0) {
            meter("CPU", s.useCPU, s.cpu, s.cpuNote, .blue2)
            meter("GPU", s.useGPU, s.gpu, s.gpuNote, .hot)
            meter("神经引擎", s.useANE, s.ane, s.aneNote, .moss)
            if s.useSensors {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading) {
                        Text("传感器").font(.headline)
                        let note = [s.sensorText, s.sensorNote].filter { !$0.isEmpty }.joined(separator: "\n")
                        if s.running && !note.isEmpty { Text(note).font(.footnote).foregroundStyle(Color.soft) }
                    }
                    Spacer()
                    Text(s.running ? "\(s.sensorRate) 次/秒" : "GPS · 运动 · 气压 · 蓝牙 · 麦克风").font(.subheadline.bold()).monospacedDigit()
                        .multilineTextAlignment(.trailing)
                }
                .padding(.vertical, 6)
            }
            if s.useMotor {
                HStack(alignment: .firstTextBaseline) {
                    Text("马达").font(.headline)
                    Spacer()
                    Text(s.running ? s.motorNote : "满强度连续震动").font(.subheadline.bold())
                        .multilineTextAlignment(.trailing)
                }
                .padding(.vertical, 6)
            }
            if s.useExtra {
                HStack(alignment: .firstTextBaseline) {
                    Text("外设").font(.headline)
                    Spacer()
                    Text(s.running ? s.extraNote : s.useTorch ? "亮屏 · 闪光灯 · 全部摄像头" : "亮屏 · 全部摄像头").font(.subheadline.bold()).monospacedDigit()
                        .multilineTextAlignment(.trailing)
                }
                .padding(.vertical, 6)
            }
        }
    }

    private func meter(_ name: String, _ on: Bool, _ value: Double, _ note: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading) {
                Text(name).font(.headline).foregroundStyle(color)
                if on && !note.isEmpty { Text(note).font(.footnote).foregroundStyle(Color.soft) }
            }
            Spacer()
            Text(on ? value.formatted(.number.precision(.fractionLength(0))) : "关")
                .font(.system(size: 34, weight: .bold)).monospacedDigit()
            if on { Text("GFLOPS").font(.footnote).foregroundStyle(Color.soft) }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private var trend: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                line(\.cpu).stroke(Color.blue2, lineWidth: 2.5)
                line(\.gpu).stroke(Color.hot, lineWidth: 2.5)
                line(\.ane).stroke(Color.moss, lineWidth: 2.5)
            }
            .frame(height: 64)
            .accessibilityHidden(true)
            Divider()
            Text("已存 \(s.saved) 条，每 5 秒一条。曲线显示最近一小时，相对各自峰值，持续下降说明系统在降频。")
                .font(.footnote).foregroundStyle(Color.soft)
        }
    }

    private func line(_ key: KeyPath<Sample, Double>) -> TrendLine { TrendLine(values: s.samples.map { $0[keyPath: key] }) }

    private var startButton: some View {
        Button { typing = nil; s.running ? s.stop("手动停止") : s.start() } label: {
            Text(s.running ? "停止" : s.aging ? "开始老化" : "开始").font(.title.bold())
                .frame(maxWidth: .infinity, minHeight: 76)
                .background(s.running ? Color.ink : Color.hot, in: RoundedRectangle(cornerRadius: 14))
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }

    private var benchmark: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { typing = nil; bench.running ? bench.cancel("跑分已取消，只保留跑完的轮次") : bench.start(seconds: s.minutes * 60) } label: {
                Text(bench.running ? "停止跑分（第 \(bench.round) 轮，\(bench.endless ? "已跑" : "剩") \(clock(bench.shownSeconds))）" : "跑分（\(s.minutes == 0 ? "无限期" : "\(s.minutes) 分钟")）")
                    .font(.title3.bold()).frame(maxWidth: .infinity, minHeight: 60)
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.ink, lineWidth: 1.5))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(s.running).opacity(s.running ? 0.45 : 1)
            if !bench.running && s.thermal != .nominal { Text("机身还热，凉到「正常」再跑分才准。").foregroundStyle(Color.hot) }
            if !bench.message.isEmpty { Text(bench.message).foregroundStyle(Color.hot) }
            if let r = bench.results.first {
                HStack(alignment: .firstTextBaseline) {
                    Text(r.score.map { "综合分 \($0)" } ?? "成绩不完整").font(.title2.bold())
                    Spacer()
                    ShareLink(item: r.text) { Label("分享", systemImage: "square.and.arrow.up").frame(minHeight: 44) }
                }
                if let stability = r.stability { Text(stability).font(.subheadline) }
                ForEach(BenchItem.available, id: \.self) { item in
                    HStack {
                        Text(item.rawValue)
                        Spacer()
                        Text(r.value(item).map { "\(Int($0.average))" } ?? "失败").bold()
                        Text(r.value(item).map { "峰值 \(Int($0.peak))" } ?? "").foregroundStyle(Color.soft)
                            .frame(minWidth: 110, alignment: .trailing)
                    }.monospacedDigit()
                }
                Text("单位 GFLOPS，各项是所有完整轮次的平均，综合分是四项的几何平均。每轮约 80 秒，到自动停止时间就停。最高发热 \(r.thermal)\(r.lowPower ? "，低电量模式" : "")。不能和其他跑分软件比较。")
                    .font(.footnote).foregroundStyle(Color.soft)
                if bench.results.count > 1 {
                    DisclosureGroup("历史成绩") {
                        ForEach(bench.results.dropFirst()) { old in
                            HStack {
                                Text(old.date.formatted(date: .numeric, time: .shortened))
                                Spacer()
                                Text(old.score.map { "\($0)" } ?? "不完整").bold()
                                Text(old.thermal).foregroundStyle(Color.soft)
                            }.padding(.vertical, 4)
                        }
                        Button("清空成绩", role: .destructive) { bench.clear() }.frame(minHeight: 44)
                    }
                }
            }
        }
        .tint(Color.hot)
    }

    private var setup: some View {
        VStack(spacing: 14) {
            Toggle("老化测试（自动充放电循环）", isOn: $s.aging).font(.headline)
            if s.aging { agingSetup }
            Toggle("CPU 多线程", isOn: $s.useCPU)
            if s.useCPU {
                Stepper("线程数 \(s.threads)", value: $s.threads, in: 1...ProcessInfo.processInfo.activeProcessorCount)
            }
            if s.useCPU && s.threads == ProcessInfo.processInfo.activeProcessorCount {
                Text("线程已拉满，矩阵协处理器会一起跑。").font(.footnote).foregroundStyle(Color.soft)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Toggle("GPU 计算", isOn: $s.useGPU)
            Toggle("神经引擎推理", isOn: $s.useANE)
            Toggle("屏幕最亮 + 全部摄像头 + 视频编码", isOn: $s.useExtra)
            if s.useExtra { Toggle("同时开闪光灯", isOn: $s.useTorch) }
            if s.useExtra {
                Text("屏幕、闪光灯、摄像头和视频编码器都在 CPU 和 GPU 之外，加上它们发热更多。支持的机型会同时打开所有能一起开的摄像头（前置、广角、超广角、长焦），每路都送进编码器后丢掉，不录制、不保存。第一次会请求摄像头权限。")
                    .font(.footnote).foregroundStyle(Color.soft).frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle("传感器全开（GPS、运动、气压、蓝牙、麦克风）", isOn: $s.useSensors)
            if s.useSensors {
                Text("能开的传感器都开到最高频率：GPS 和指南针、运动传感器、气压计、蓝牙扫描、麦克风（只算音量，不录音）。没有的会自动跳过，比如只有 Wi-Fi 的 iPad 没有 GPS。读数只显示不保存，第一次会依次请求权限。")
                    .font(.footnote).foregroundStyle(Color.soft).frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle("马达连续震动", isOn: $s.useMotor)
            if s.useMotor {
                Text("震动马达满强度一直震，App 在前台时才会震（系统规定）。马达本身耗电不大，主要是凑齐所有能发热的部件。会让设备在桌上移动，无人值守时放稳。iPad 没有马达，会显示「没有马达」。")
                    .font(.footnote).foregroundStyle(Color.soft).frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !s.useCPU && !s.useGPU && !s.useANE && !s.useExtra && !s.useSensors && !s.useMotor {
                Text("负载全关就是对照组：只亮屏，不加负载。").font(.footnote).foregroundStyle(Color.soft)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !s.aging {
                HStack {
                    Text("自动停止")
                    Spacer()
                    Picker("自动停止", selection: $s.minutes) {
                        ForEach([5, 10, 20, 30, 60], id: \.self) { Text("\($0) 分钟").tag($0) }
                        Text("无限期").tag(0)
                    }
                }
            }
            if !s.aging && s.minutes == 0 {
                Text("会一直跑到你手动停止、锁屏或切到后台、过热到「临界」，或者没电关机。").font(.footnote).foregroundStyle(Color.hot)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Text("电池容量 Wh")
                Spacer()
                TextField(Battery.specWh.map { "自动 \($0.formatted())" } ?? "未填", text: $s.capacityText)
                    .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                    .focused($typing, equals: .capacity).frame(width: 110, height: 44)
            }
            Text(!s.capacityText.isEmpty && PowerEstimate.capacity(from: s.capacityText) == 0
                 ? "请填 3–100 之间的 Wh 数，不是 mAh。"
                 : "\(Battery.note)用来估算平均功耗。至少掉电 5% 以上才会显示，充电时不估算。")
                .font(.footnote).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Text("环境温度 °C")
                Spacer()
                TextField("-8", text: $s.outdoor)
                    .keyboardType(.numbersAndPunctuation).multilineTextAlignment(.trailing)
                    .focused($typing, equals: .outdoor).submitLabel(.done).frame(width: 110, height: 44)
            }
        }
        .tint(Color.hot)
        .padding(.top, 12)
    }

    @ViewBuilder private var agingSetup: some View {
        let low = Session.agingLow, high = Session.agingHigh
        Text("先充到 \(high)%，然后满载放电；低于 \(low)% 停负载充电，充回 \(high)% 再满载，一直循环，每轮都是接近完整的一次电池循环。全程插着充电器、别锁屏、别切走。")
            .font(.footnote).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        Text("iOS 不让 App 控制充电。要让手机插着线也能往下掉电，用功率小的充电头（如 5W），或者在下面配智能插座，到 \(high)% 时自动断电。电量一直涨的话屏幕上会提示。建议关掉「优化电池充电」和 80% 充电上限，否则充不到 \(high)%（半小时不涨就直接开跑）。")
            .font(.footnote).foregroundStyle(Color.soft).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        HStack {
            Text("老化时长")
            Spacer()
            Picker("老化时长", selection: $s.agingHours) {
                ForEach([12, 24, 48, 72, 168], id: \.self) { Text("\($0) 小时").tag($0) }
                Text("无限期").tag(0)
            }
        }
        Toggle("过热到临界时暂停降温", isOn: $s.agingHeatPause)
        Text(s.agingHeatPause
             ? "开：到「临界」停负载降温，降到临界以下约 1 分钟后继续。适合无人值守保命，但设备会一热就歇，测不出持续稳定性。"
             : "关（默认，持续压测）：不为发热停手，一直满载，由芯片自己热降频（记在 CSV 的 thermal_throttling 列）。GFLOPS 随时间的曲线就是稳定性数据。设备会长时间高温——放通风不可燃台面，极端时 iOS 可能弹降温提示把测试中断。")
            .font(.footnote).foregroundStyle(s.agingHeatPause ? Color.soft : Color.hot)
            .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        VStack(alignment: .leading, spacing: 8) {
            Text("充电控制（可选）").font(.subheadline.bold())
            Picker("插座类型", selection: $s.plugType) {
                Text("不用").tag(0)
                Text("通用 HTTP").tag(1)
                Text("涂鸦云").tag(2)
                Text("涂鸦局域网").tag(3)
            }
            .pickerStyle(.segmented)
            if s.plugType == 1 {
                TextField("断电网址，如 http://192.168.1.50/relay/0?turn=off", text: $s.plugOff)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($typing, equals: .plugOff).frame(minHeight: 44)
                TextField("通电网址，如 http://192.168.1.50/relay/0?turn=on", text: $s.plugOn)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($typing, equals: .plugOn).frame(minHeight: 44)
                Text("Shelly、Tasmota 这类局域网插座，手机要连同一个 Wi-Fi。")
                    .font(.footnote).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            } else if s.plugType == 2 {
                TextField("Access ID（client_id）", text: $s.tuyaId)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($typing, equals: .tuyaId).frame(minHeight: 44)
                SecureField("Access Secret", text: $s.tuyaSecret)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($typing, equals: .tuyaSecret).frame(minHeight: 44)
                TextField("设备 ID（device_id）", text: $s.tuyaDevice)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($typing, equals: .tuyaDevice).frame(minHeight: 44)
                HStack {
                    Text("数据中心")
                    Spacer()
                    Picker("数据中心", selection: $s.tuyaRegion) {
                        ForEach(TuyaCloud.Region.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                }
                TextField("开关 code（通常 switch_1）", text: $s.tuyaSwitch)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($typing, equals: .tuyaSwitch).frame(minHeight: 44)
                Text("在涂鸦 IoT 平台（iot.tuya.com）建「云开发」项目拿 Access ID / Secret，项目里关联 Smart Life 账号后能看到插座的设备 ID，数据中心选项目所在区。手机和插座不用在同一网络，但测试现场要能上外网。开关 code 多数插座是 switch_1，排插可能是 switch_1 / switch_2。")
                    .font(.footnote).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            } else if s.plugType == 3 {
                SecureField("Local Key（已预设，留空也用预设）", text: $s.tuyaKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($typing, equals: .tuyaKey).frame(minHeight: 44)
                HStack {
                    Text("开关 DP")
                    Spacer()
                    TextField("1", text: $s.tuyaDp)
                        .keyboardType(.numberPad).multilineTextAlignment(.trailing)
                        .focused($typing, equals: .tuyaDp).frame(width: 80, height: 44)
                }
                HStack(spacing: 8) {
                    Button("查找插座") { typing = nil; s.testLocalPlug(nil) }
                    Button("断电") { typing = nil; s.testLocalPlug(false) }
                    Button("通电") { typing = nil; s.testLocalPlug(true) }
                }
                .buttonStyle(.bordered).controlSize(.large)
                .disabled(s.running || s.plugTesting || !s.plugConfigured)
                if !s.plugTest.isEmpty {
                    Text(s.plugTest).font(.subheadline.bold()).fixedSize(horizontal: false, vertical: true)
                }
                Text("不走云、不用付费：手机和插座连同一个 Wi-Fi，直接用涂鸦本地协议（3.5）控制。插座 IP 变了会自动在本网段重新找，只认 Local Key 对得上的那台。Local Key 已预设为实验室那台老化充电插座的，不用填；换插座或插座重置、重新配网后才需要改。第一次点「查找插座」会弹本地网络权限，选允许。开关 DP 单孔插座一般是 1。测试中每 10 秒读一次插座的墙插端功率（含充电头损耗和手机负载，比实际进电池的多），记在 CSV 的 plug_watts 列。")
                    .font(.footnote).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            }
            if s.plugType != 0 {
                Text("到 \(high)% 自动断电、低于 \(low)% 自动通电。断电 90 秒后手机还在充电，就当断不了，自动继续边充边跑。停止测试时一定会通电。")
                    .font(.footnote).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            }
        }
        .textFieldStyle(.roundedBorder)
        Divider()
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("测试记录").font(.title3.bold()).padding(.top, 16)
            if s.records.isEmpty {
                Text("跑完一次就会出现在这里。突然关机也会保留。").foregroundStyle(Color.soft)
            }
            ForEach(s.records) { r in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.title).font(.headline)
                        Text(r.detail).font(.subheadline).foregroundStyle(r.cutOff ? Color.hot : Color.soft)
                    }
                    Spacer()
                    Menu {
                        ShareLink("导出 CSV", item: r.url)
                        Button("删除", systemImage: "trash", role: .destructive) { s.delete(r) }
                    } label: { Image(systemName: "ellipsis.circle").font(.title2).frame(width: 48, height: 48) }
                    .accessibilityLabel("记录操作")
                }
                Divider()
            }
        }
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("测试前").font(.title3.bold()).padding(.top, 8)
            Text("满载会增大电流，冷透的电池可能因此直接关机。另带一部能打电话的手机。")
            Text(s.aging ? "老化测试会长时间边充边跑：放在通风、不可燃的台面上，别盖东西，有人能看到。默认持续满载不停（靠芯片自己热降频）；要无人值守保命就在上面开「过热暂停」。"
                 : "发热到「临界」会自动停止。烫手就手动停，不要捂在衣服里跑，也不要边充电边跑。")
            Text("关闭低电量模式，否则系统会限制负载。")
        }
        .font(.subheadline)
    }
}

/// Values drawn relative to their own peak.
private struct TrendLine: Shape {
    let values: [Double]
    func path(in rect: CGRect) -> Path {
        var p = Path()
        guard values.count > 1, let peak = values.max(), peak > 0 else { return p }
        for (i, v) in values.enumerated() {
            let point = CGPoint(x: rect.width * Double(i) / Double(values.count - 1), y: 2 + (rect.height - 4) * (1 - v / peak))
            if i == 0 { p.move(to: point) } else { p.addLine(to: point) }
        }
        return p
    }
}

/// Pins the display to its highest refresh rate (120 Hz on ProMotion) while a run is on, as one more
/// steady power draw. An active CADisplayLink asking for the top rate is what the system acts on; the
/// per-frame callback does nothing, so the 30 fps scene redraw — and the benchmark FLOPS — are untouched.
@MainActor
final class FrameRateLock {
    private var link: CADisplayLink?
    private var maxFPS: Float {
        Float(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen.maximumFramesPerSecond }.max() ?? 60)
    }
    func start() {
        guard link == nil else { return }
        let fps = maxFPS
        let l = CADisplayLink(target: self, selector: #selector(step))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: fps, maximum: fps, preferred: fps)
        l.add(to: .main, forMode: .common)
        link = l
    }
    func stop() { link?.invalidate(); link = nil }
    @objc private func step(_ link: CADisplayLink) {} // its presence, not its work, holds the rate
}

/// Reports every touch in the window without ever claiming it, so it cannot get in the way of scrolling.
private struct TouchWatcher: UIViewRepresentable {
    let action: () -> Void

    func makeUIView(context: Context) -> Host { Host() }
    func updateUIView(_ view: Host, context: Context) { view.watcher.action = action }
    static func dismantleUIView(_ view: Host, coordinator: ()) { view.watcher.view?.removeGestureRecognizer(view.watcher) }

    final class Host: UIView {
        let watcher = Watcher()
        override func didMoveToWindow() {
            super.didMoveToWindow()
            watcher.view?.removeGestureRecognizer(watcher)
            window?.addGestureRecognizer(watcher)
        }
    }

    final class Watcher: UIGestureRecognizer {
        var action: () -> Void = {}
        init() { super.init(target: nil, action: nil); cancelsTouchesInView = false }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { action(); state = .failed }
    }
}
