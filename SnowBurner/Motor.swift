import SwiftUI
#if os(watchOS)
import WatchKit
#else
import CoreHaptics
#endif

/// Heat from the vibration motor (Taptic Engine), shared by the iPhone/iPad and watch apps.
/// - iPhone: Core Haptics plays one continuous event at full intensity and sharpness, looped, so the
///   motor never rests. iOS mutes haptics while the app is in the background; the engine is restarted
///   when it is stopped or reset. iPads have no motor and say so.
/// - Watch: there is no Core Haptics, so the strongest WatchKit haptic is played back to back.
/// The motor itself draws little power next to the chip; it is here so every part that can heat does.
@MainActor
final class MotorLoad: ObservableObject {
    @Published private(set) var status = ""
    private var running = false, timer: Timer?

    #if os(watchOS)
    private var plays = 0
    #else
    private var engine: CHHapticEngine?, player: CHHapticAdvancedPatternPlayer?, needsRestart = false
    #endif

    func start() {
        guard !running else { return }
        running = true
        #if os(watchOS)
        plays = 0
        status = "启动中"
        // A notification haptic lasts about half a second; one started while another plays is dropped,
        // so 0.5 s keeps the motor busy without piling up.
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.buzz() }
        }
        #else
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { status = "这台设备没有马达"; return }
        play()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        #endif
    }

    func stop() {
        guard running else { return }
        running = false
        timer?.invalidate(); timer = nil
        #if !os(watchOS)
        try? player?.stop(atTime: CHHapticTimeImmediate)
        engine?.stop(); engine = nil; player = nil
        #endif
        status = ""
    }

    #if os(watchOS)
    private func buzz() {
        WKInterfaceDevice.current().play(.notification)
        plays += 1
        if plays % 2 == 0 { status = "连续震动 · 已震 \(plays) 次" }
    }
    #else
    private func play() {
        do {
            let engine = try engine ?? makeEngine()
            self.engine = engine
            try engine.start()
            let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: 1),
            ], relativeTime: 0, duration: 30) // 30 s is the longest continuous event
            let player = try engine.makeAdvancedPlayer(with: CHHapticPattern(events: [event], parameters: []))
            player.loopEnabled = true
            player.loopEnd = 30
            try player.start(atTime: CHHapticTimeImmediate)
            self.player = player
            needsRestart = false
            status = "满强度连续震动"
        } catch {
            needsRestart = true
            status = "马达启动失败：\(error.localizedDescription)"
        }
    }

    private func makeEngine() throws -> CHHapticEngine {
        let engine = try CHHapticEngine()
        engine.playsHapticsOnly = true
        engine.isAutoShutdownEnabled = false
        engine.stoppedHandler = { [weak self] reason in
            Task { @MainActor in
                guard let self, self.running else { return }
                self.needsRestart = true
                self.status = reason == .applicationSuspended ? "切到后台，系统暂停了马达" : "马达被系统停下，正在重启"
            }
        }
        engine.resetHandler = { [weak self] in
            Task { @MainActor in
                guard let self, self.running else { return }
                self.player = nil
                self.needsRestart = true
            }
        }
        return engine
    }

    /// Once a second: restart after the system stopped or reset the engine (back from background, an
    /// audio interruption, the media server restarting).
    private func check() {
        guard running, needsRestart, UIApplication.shared.applicationState == .active else { return }
        player = nil
        play()
    }
    #endif
}
