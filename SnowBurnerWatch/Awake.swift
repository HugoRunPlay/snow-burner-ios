import HealthKit
import SwiftUI
import WatchKit

/// Keeps the app running with the wrist down. A watch app is normally suspended once the screen
/// dims, so a run holds one of two background sessions, chosen in settings so they can be compared:
/// - workout (default): a HealthKit workout session, the mode fitness apps use. It asks for Health
///   access once, shows the workout indicator and measures heart rate, but the workout is discarded. Measured on an Ultra 2
///   (watchOS 27.3.1): dimmed for 13.5 min, steady at ~1/3 CPU and ~85 % Neural Engine, never ended.
/// - therapy: an extended runtime session ("physical therapy", no permission needed). Same run: ~1 min
///   after dimming the load fell to ~0 and the app was killed after ~7 min, with no callback.
/// watchOS can still end either one for heavy CPU use; that is shown, not hidden.
@MainActor
final class Awake: NSObject, ObservableObject {
    enum Mode: String, CaseIterable { case therapy, workout }

    @AppStorage("awakeMode") var mode = Mode.workout.rawValue
    @Published private(set) var note = ""
    @Published private(set) var running = "" // the mode in use, or empty when none
    @Published private(set) var heartRate: Double? // beats per minute, workout mode only

    private var runtime: WKExtendedRuntimeSession?
    private var workout: HKWorkoutSession?, builder: HKLiveWorkoutBuilder?
    private let health = HKHealthStore()

    static func label(_ mode: String) -> String { mode == Mode.workout.rawValue ? "体能训练" : "理疗会话" }

    func begin() {
        guard runtime == nil, workout == nil else { return }
        note = ""
        if mode == Mode.workout.rawValue { Task { await beginWorkout() } } else { beginTherapy() }
    }

    func end() {
        runtime?.invalidate(); runtime = nil
        workout?.end(); workout = nil
        builder?.discardWorkout(); builder = nil // nothing is saved to Health
        running = ""; heartRate = nil
    }

    private func beginTherapy() {
        let s = WKExtendedRuntimeSession()
        s.delegate = self
        runtime = s
        s.start()
    }

    private func beginWorkout() async {
        guard HKHealthStore.isHealthDataAvailable() else { note = "这台设备没有健康数据，改用理疗会话"; beginTherapy(); return }
        do {
            // Sharing workouts is what a workout session needs; heart rate is read to show it.
            try await health.requestAuthorization(toShare: [HKObjectType.workoutType()], read: [HKQuantityType(.heartRate)])
            let config = HKWorkoutConfiguration()
            config.activityType = .other
            config.locationType = .indoor
            let s = try HKWorkoutSession(healthStore: health, configuration: config)
            s.delegate = self
            workout = s
            // The live builder keeps the optical heart sensor measuring the whole time: one more load.
            let b = s.associatedWorkoutBuilder()
            b.dataSource = HKLiveWorkoutDataSource(healthStore: health, workoutConfiguration: config)
            b.delegate = self
            builder = b
            s.startActivity(with: Date())
            try await b.beginCollection(at: Date())
        } catch {
            note = "体能训练会话开不了：\(error.localizedDescription)"
        }
    }

    private func ended(_ text: String?) {
        running = ""
        if let text { note = text }
    }
}

extension Awake: WKExtendedRuntimeSessionDelegate {
    nonisolated func extendedRuntimeSessionDidStart(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        Task { @MainActor in if runtime === extendedRuntimeSession { running = Mode.therapy.rawValue } }
    }

    nonisolated func extendedRuntimeSessionWillExpire(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        Task { @MainActor in note = "后台运行快到 1 小时上限，之后放下手腕会暂停" }
    }

    nonisolated func extendedRuntimeSession(_ extendedRuntimeSession: WKExtendedRuntimeSession,
                                            didInvalidateWith reason: WKExtendedRuntimeSessionInvalidationReason, error: (any Error)?) {
        let text: String? = switch reason {
        case .none: nil // ended by us
        case .expired: "后台运行已到 1 小时上限，放下手腕会暂停"
        case .resignedFrontmost: "离开了 App，后台运行已结束"
        case .suppressedBySystem: "系统现在不允许后台运行，放下手腕会暂停"
        case .error: "后台运行被系统结束：" + ((error as? NSError)?.code == WKExtendedRuntimeSessionErrorCode.exceededResourceLimits.rawValue
                                       ? "CPU 用得太多" : error?.localizedDescription ?? "未知原因")
        default: "后台运行已结束"
        }
        Task { @MainActor in
            guard runtime === extendedRuntimeSession else { return }
            runtime = nil
            ended(text)
        }
    }
}

extension Awake: HKWorkoutSessionDelegate {
    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState,
                                    from fromState: HKWorkoutSessionState, date: Date) {
        Task { @MainActor in
            guard workout === workoutSession else { return }
            switch toState {
            case .running: running = Mode.workout.rawValue
            case .ended, .stopped: workout = nil; ended("体能训练会话被系统结束")
            default: break
            }
        }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: any Error) {
        let text = "体能训练会话出错：\(error.localizedDescription)"
        Task { @MainActor in
            guard workout === workoutSession else { return }
            workout = nil
            ended(text)
        }
    }
}

extension Awake: HKLiveWorkoutBuilderDelegate {
    nonisolated func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}

    nonisolated func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder, didCollectDataOf collectedTypes: Set<HKSampleType>) {
        let type = HKQuantityType(.heartRate)
        guard collectedTypes.contains(type), let q = workoutBuilder.statistics(for: type)?.mostRecentQuantity() else { return }
        let bpm = q.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
        Task { @MainActor in if builder === workoutBuilder { heartRate = bpm } }
    }
}
