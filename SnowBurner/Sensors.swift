import AVFAudio
import CoreBluetooth
import CoreLocation
import CoreMotion
import SwiftUI

/// Counts sensor readings from any thread and keeps the latest value of each.
final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:], values: [String: String] = [:], seen: [String: Set<UUID>] = [:]

    func add(_ name: String, _ n: Int = 1) { lock.withLock { counts[name, default: 0] += n } }
    func set(_ name: String, _ value: String) { lock.withLock { values[name] = value } }
    /// Remembers an id under a name and returns how many different ids that name has seen.
    func mark(_ name: String, _ id: UUID) -> Int { lock.withLock { seen[name, default: []].insert(id); return seen[name]!.count } }
    /// Readings since the previous call, and the latest values.
    func take() -> (counts: [String: Int], values: [String: String]) {
        lock.withLock { defer { counts = [:] }; return (counts, values) }
    }
    func reset() { lock.withLock { counts = [:]; values = [:]; seen = [:] } }
}

/// Extra heat from the device's own sensors, shared by the iPhone/iPad and watch apps. Every sensor an
/// app can switch on runs at its top rate: GPS and compass, motion (accelerometer, gyroscope,
/// magnetometer, device motion; on the watch also 800 Hz batched while a workout session runs), the
/// barometric altimeter, a continuous Bluetooth scan and the microphone. Sensors a model lacks (GPS on
/// a Wi-Fi iPad, the barometer on some iPads) are skipped. On the watch, heart rate comes from the
/// workout session (see Awake). Readings are only counted and shown; nothing is stored. Out of reach
/// for an app: water depth, wrist temperature, blood oxygen, ECG and the ambient light sensor.
@MainActor
final class SensorLoad: NSObject, ObservableObject {
    @Published private(set) var rate = 0 // readings per second, all sensors together
    @Published private(set) var readings: [(String, String)] = []
    @Published private(set) var problems = ""

    private let tally = Tally()
    private let motion = CMMotionManager(), altimeter = CMAltimeter()
    #if os(watchOS)
    private let batched = CMBatchedSensorManager()
    #endif
    private let location = CLLocationManager()
    private let queue = OperationQueue()
    private var bluetooth: CBCentralManager?, engine: AVAudioEngine?, timer: Timer?
    private var running = false, batchedOn = false

    override init() {
        super.init()
        queue.name = "burn.sensors"
        queue.maxConcurrentOperationCount = 1
        location.delegate = self
    }

    func start() {
        guard !running else { return }
        running = true
        tally.reset(); rate = 0; readings = []; problems = ""
        startMotion(); startAltimeter(); startLocation(); startMicrophone()
        bluetooth = CBCentralManager(delegate: self, queue: DispatchQueue(label: "burn.bluetooth"))
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func stop() {
        guard running else { return }
        running = false
        timer?.invalidate(); timer = nil
        motion.stopDeviceMotionUpdates(); motion.stopAccelerometerUpdates()
        motion.stopGyroUpdates(); motion.stopMagnetometerUpdates()
        workout(false)
        altimeter.stopRelativeAltitudeUpdates(); altimeter.stopAbsoluteAltitudeUpdates()
        location.stopUpdatingLocation(); location.stopUpdatingHeading()
        bluetooth?.stopScan(); bluetooth = nil
        engine?.inputNode.removeTap(onBus: 0); engine?.stop(); engine = nil
        try? AVAudioSession.sharedInstance().setActive(false)
        rate = 0
    }

    /// The 800 Hz batched motion feed only runs while a workout session does (watch only).
    func workout(_ on: Bool) {
        #if os(watchOS)
        guard on != batchedOn else { return }
        if on {
            guard running, CMBatchedSensorManager.isAccelerometerSupported else { return }
            batchedOn = true
            let t = tally
            batched.startAccelerometerUpdates { data, error in
                if let data { t.add("motion", data.count) }
                if let error { t.set("problem.batched", "高频运动数据：\(error.localizedDescription)") }
            }
            if CMBatchedSensorManager.isDeviceMotionSupported {
                batched.startDeviceMotionUpdates { data, _ in if let data { t.add("motion", data.count) } }
            }
        } else {
            batchedOn = false
            batched.stopAccelerometerUpdates(); batched.stopDeviceMotionUpdates()
        }
        #endif
    }

    private func startMotion() {
        let t = tally, hz = 1.0 / 100 // CMMotionManager's top rate
        if motion.isDeviceMotionAvailable {
            motion.deviceMotionUpdateInterval = hz
            motion.startDeviceMotionUpdates(to: queue) { m, _ in if m != nil { t.add("motion") } }
        }
        if motion.isAccelerometerAvailable {
            motion.accelerometerUpdateInterval = hz
            motion.startAccelerometerUpdates(to: queue) { d, _ in if d != nil { t.add("motion") } }
        }
        if motion.isGyroAvailable {
            motion.gyroUpdateInterval = hz
            motion.startGyroUpdates(to: queue) { d, _ in if d != nil { t.add("motion") } }
        }
        if motion.isMagnetometerAvailable {
            motion.magnetometerUpdateInterval = hz
            motion.startMagnetometerUpdates(to: queue) { d, _ in if d != nil { t.add("motion") } }
        }
    }

    private func startAltimeter() {
        let t = tally
        if CMAltimeter.isRelativeAltitudeAvailable() {
            altimeter.startRelativeAltitudeUpdates(to: queue) { d, error in
                if let d { t.add("altimeter"); t.set("pressure", String(format: "%.1f kPa", d.pressure.doubleValue)) }
                if error != nil { t.set("problem.altimeter", "气压计没给权限（设置 → 隐私 → 运动与健身）") }
            }
        }
        if CMAltimeter.isAbsoluteAltitudeAvailable() {
            altimeter.startAbsoluteAltitudeUpdates(to: queue) { d, _ in if d != nil { t.add("altimeter") } }
        }
    }

    private func startLocation() {
        location.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        location.distanceFilter = kCLDistanceFilterNone
        location.requestWhenInUseAuthorization()
        location.startUpdatingLocation()
        if CLLocationManager.headingAvailable() {
            location.headingFilter = kCLHeadingFilterNone
            location.startUpdatingHeading()
        }
    }

    private func startMicrophone() {
        #if targetEnvironment(simulator)
        // The simulator's audio server times out opening the input and aborts the app; skip it there.
        tally.set("problem.mic", "模拟器里不开麦克风"); return
        #endif
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor in
                guard let self, self.running else { return }
                if granted { self.record() } else { self.tally.set("problem.mic", "麦克风没给权限") }
            }
        }
    }

    private func record() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            // Otherwise iOS mutes the vibration motor while the microphone is on.
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try session.setActive(true)
            let engine = AVAudioEngine(), input = engine.inputNode, t = tally
            input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
                guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
                var sum: Float = 0
                for i in 0..<Int(buffer.frameLength) { sum += samples[i] * samples[i] }
                let db = 10 * log10(max(1e-10, sum / Float(buffer.frameLength)))
                t.add("microphone"); t.set("mic", String(format: "%.0f dB", db))
            }
            try engine.start()
            self.engine = engine
        } catch {
            tally.set("problem.mic", "麦克风开不了：\(error.localizedDescription)")
        }
    }

    private func tick() {
        let (counts, values) = tally.take()
        rate = counts.values.reduce(0, +)
        var rows = [("传感器", "\(rate) 次/秒")]
        for (key, name) in [("gps", "GPS"), ("bt", "蓝牙"), ("mic", "麦克风"), ("pressure", "气压")] {
            if let v = values[key] { rows.append((name, v)) }
        }
        readings = rows
        problems = values.filter { $0.key.hasPrefix("problem.") }.sorted { $0.key < $1.key }.map(\.value).joined(separator: "\n")
    }
}

extension SensorLoad: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        tally.add("gps", locations.count)
        if let l = locations.last { tally.set("gps", String(format: "±%.0f m", l.horizontalAccuracy)) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        tally.add("compass")
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        if (error as? CLError)?.code == .denied { tally.set("problem.gps", "定位没给权限") }
    }
}

extension SensorLoad: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            // Duplicates on: every advertisement counts, so the radio stays busy instead of idling.
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        case .unauthorized: tally.set("problem.bt", "蓝牙没给权限")
        case .poweredOff: tally.set("problem.bt", "蓝牙关着")
        default: break
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        tally.add("bluetooth")
        tally.set("bt", "\(tally.mark("bt", peripheral.identifier)) 台")
    }
}
