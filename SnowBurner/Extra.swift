import AVFoundation
import UIKit
import VideoToolbox

/// Heat from parts outside the compute units: the screen at full brightness, the flash LED, and every
/// camera the device can run at once, each feeding the hardware video encoder. Nothing is recorded:
/// frames are encoded and thrown away. Devices with multi-camera support (A12 and later) open the
/// largest set of cameras they allow together; others open the rear wide camera alone.
final class ExtraLoad: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    /// One camera: its frames, its encoder and the queue its frames arrive on.
    private final class Stream {
        let device: AVCaptureDevice, queue: DispatchQueue, name: String
        var encoder: VTCompressionSession?, noEncoder = false // touched only on `queue`
        var frames = 0, height = 0 // guarded by ExtraLoad.lock
        init(_ device: AVCaptureDevice) {
            self.device = device
            name = Self.name(device)
            queue = DispatchQueue(label: "burn.camera.\(device.uniqueID)")
        }
        static func name(_ d: AVCaptureDevice) -> String {
            if d.position == .front { return "前置" }
            switch d.deviceType {
            case .builtInUltraWideCamera: return "超广角"
            case .builtInTelephotoCamera: return "长焦"
            default: return "广角"
            }
        }
    }

    private let queue = DispatchQueue(label: "burn.camera")
    private var session: AVCaptureSession?, streams: [Stream] = [], byOutput: [ObjectIdentifier: Stream] = [:]
    private var torchDevice: AVCaptureDevice?, observers: [NSObjectProtocol] = []
    private let lock = NSLock()
    private var started = false, stopped = false, torchOn = false, problem = ""
    @MainActor private var oldBrightness: CGFloat?
    private let torch: Bool

    init(torch: Bool = true) { self.torch = torch }

    @MainActor private var screen: UIScreen? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen
    }

    @MainActor func start() {
        if let screen { oldBrightness = screen.brightness; screen.brightness = 1 }
        lock.withLock { started = true }
        AVCaptureDevice.requestAccess(for: .video) { [self] granted in
            queue.async { [self] in
                if granted { configure() } else { setProblem("没有摄像头权限（设置 → 隐私与安全性 → 相机）") }
            }
        }
    }

    @MainActor func stop() {
        if let old = oldBrightness { screen?.brightness = old; oldBrightness = nil }
        lock.withLock { stopped = true }
        queue.async { [self] in
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            if let device = torchDevice, device.isTorchActive, (try? device.lockForConfiguration()) != nil {
                device.torchMode = .off
                device.unlockForConfiguration()
            }
            session?.stopRunning()
            for stream in streams {
                stream.queue.async { if let e = stream.encoder { VTCompressionSessionInvalidate(e) }; stream.encoder = nil }
            }
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }
    private func setProblem(_ text: String) { lock.withLock { problem = text } }

    /// What is running, with frames since the previous call (called once a second). Nil before start.
    func take() -> String? {
        let (on, counts, heights, problem) = lock.withLock {
            defer { streams.forEach { $0.frames = 0 } }
            return (started, streams.map(\.frames), streams.map(\.height), problem)
        }
        guard on else { return nil }
        // iOS switches the flash off when the phone gets hot; turn it back on once it is allowed again.
        queue.async { [self] in
            guard torch, let device = torchDevice, !isStopped else { return }
            if device.hasTorch, device.isTorchAvailable, !device.isTorchActive { lightTorch(device) }
            lock.withLock { torchOn = device.isTorchActive }
        }
        let live = heights.filter { $0 > 0 }
        let camera: String
        if !problem.isEmpty { camera = problem }
        else if live.isEmpty { camera = "摄像头启动中" }
        else if heights.count == 1 { camera = "\(live[0])p \(counts[0]) 帧/秒" }
        else { camera = "\(live.count) 个摄像头 \(live.map { "\($0)p" }.joined(separator: "/")) 共 \(counts.reduce(0, +)) 帧/秒" }
        return (["亮屏"] + (torch ? ["闪光灯"] : []) + [camera]).joined(separator: " · ")
    }

    // MARK: Setup (on `queue`)

    private func configure() {
        guard !isStopped else { return }
        if AVCaptureMultiCamSession.isMultiCamSupported, let set = Self.largestMultiCamSet(), set.count > 1, configureMulti(set) {
            return
        }
        configureSingle()
    }

    /// The biggest group of physical cameras this device can stream at the same time; front camera wins ties.
    private static func largestMultiCamSet() -> [AVCaptureDevice]? {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .unspecified)
        let best = discovery.supportedMultiCamDeviceSets.max { a, b in
            a.count != b.count ? a.count < b.count : !a.contains { $0.position == .front } && b.contains { $0.position == .front }
        }
        // Rear wide first, so it gets the best format and the flash.
        return best?.sorted { rank($0) < rank($1) }
    }

    private static func rank(_ d: AVCaptureDevice) -> Int {
        if d.position == .front { return 3 }
        switch d.deviceType { case .builtInWideAngleCamera: return 0; case .builtInUltraWideCamera: return 1; default: return 2 }
    }

    private func configureMulti(_ devices: [AVCaptureDevice]) -> Bool {
        let s = AVCaptureMultiCamSession()
        allowMultitasking(s)
        s.beginConfiguration()
        var formats: [ObjectIdentifier: [AVCaptureDevice.Format]] = [:], index: [ObjectIdentifier: Int] = [:]
        var built: [(stream: Stream, input: AVCaptureDeviceInput, output: AVCaptureVideoDataOutput)] = []
        for device in devices {
            let usable = device.formats.filter { $0.isMultiCamSupported && Self.width($0) <= 4096 }
                .sorted { Self.pixelRate($0) > Self.pixelRate($1) }
            guard !usable.isEmpty, let input = try? AVCaptureDeviceInput(device: device), s.canAddInput(input) else { continue }
            s.addInputWithNoConnections(input)
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            guard let port = input.ports(for: .video, sourceDeviceType: device.deviceType, sourceDevicePosition: device.position).first,
                  s.canAddOutput(output) else { s.removeInput(input); continue }
            s.addOutputWithNoConnections(output)
            let connection = AVCaptureConnection(inputPorts: [port], output: output)
            guard s.canAddConnection(connection) else { s.removeOutput(output); s.removeInput(input); continue }
            s.addConnection(connection)
            let stream = Stream(device)
            output.setSampleBufferDelegate(self, queue: stream.queue)
            built.append((stream, input, output))
            formats[ObjectIdentifier(device)] = usable
            index[ObjectIdentifier(device)] = 0
            apply(usable[0], to: device)
        }
        // The cameras share one image pipeline. Above a hardware cost of 1 the session will not run, so
        // step the camera with the most pixels per second down one format at a time until it fits.
        while s.hardwareCost > 1, !built.isEmpty {
            let i = built.indices.max { Self.pixelRate(built[$0].stream.device.activeFormat) < Self.pixelRate(built[$1].stream.device.activeFormat) }!
            let device = built[i].stream.device, key = ObjectIdentifier(device), next = index[key]! + 1
            if next < formats[key]!.count {
                index[key] = next
                apply(formats[key]![next], to: device)
            } else {
                // Lowest format still too much: give this camera up.
                s.removeOutput(built[i].output); s.removeInput(built[i].input)
                built.remove(at: i)
            }
        }
        s.commitConfiguration()
        guard !built.isEmpty else { return false }
        byOutput = Dictionary(uniqueKeysWithValues: built.map { (ObjectIdentifier($0.output), $0.stream) })
        lock.withLock { streams = built.map(\.stream) }
        run(s)
        return true
    }

    private func configureSingle() {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device)
        else { setProblem("没有可用的摄像头"); return }
        let s = AVCaptureSession()
        allowMultitasking(s)
        s.beginConfiguration()
        s.sessionPreset = .inputPriority
        guard s.canAddInput(input) else { setProblem("摄像头打不开"); return }
        s.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        let stream = Stream(device)
        output.setSampleBufferDelegate(self, queue: stream.queue)
        if s.canAddOutput(output) { s.addOutput(output) }
        byOutput[ObjectIdentifier(output)] = stream
        lock.withLock { streams = [stream] }
        // The most pixels per second the camera offers (up to 4K, what the encoder takes in real time).
        if let best = device.formats.filter({ Self.width($0) <= 4096 }).max(by: { Self.pixelRate($0) < Self.pixelRate($1) }) {
            apply(best, to: device)
        }
        s.commitConfiguration()
        run(s)
    }

    private func run(_ s: AVCaptureSession) {
        session = s
        watch(s)
        s.startRunning()
        if let back = streams.first(where: { $0.device.position == .back && $0.device.hasTorch })?.device {
            torchDevice = back
            if torch { lightTorch(back) }
        }
    }

    /// iPad in Split View, Slide Over or Stage Manager blocks the camera unless the session opts in.
    private func allowMultitasking(_ s: AVCaptureSession) {
        if s.isMultitaskingCameraAccessSupported { s.isMultitaskingCameraAccessEnabled = true }
    }

    /// Says on screen why the cameras stopped, instead of leaving "摄像头启动中" forever.
    private func watch(_ s: AVCaptureSession) {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: s, queue: nil) { [weak self] note in
            let raw = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue ?? -1
            let text: String? = switch AVCaptureSession.InterruptionReason(rawValue: raw) {
            case .videoDeviceNotAvailableInBackground: "切到后台，摄像头暂停"
            case .videoDeviceInUseByAnotherClient: "摄像头被别的 App 占用"
            case .videoDeviceNotAvailableWithMultipleForegroundApps: "分屏 / 台前调度时系统不让开摄像头，请全屏"
            case .videoDeviceNotAvailableDueToSystemPressure: "太热，系统关了摄像头"
            case .audioDeviceInUseByAnotherClient: nil
            default: "摄像头被系统中断"
            }
            if let text { self?.setProblem(text) }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: s, queue: nil) { [weak self] _ in
            self?.setProblem("")
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: s, queue: nil) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            self?.setProblem("摄像头出错：\(error?.localizedDescription ?? "未知原因")")
        })
    }

    private func apply(_ format: AVCaptureDevice.Format, to device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        device.activeFormat = format
        if let fastest = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
            device.activeVideoMinFrameDuration = fastest.minFrameDuration
            device.activeVideoMaxFrameDuration = fastest.minFrameDuration
        }
        device.unlockForConfiguration()
    }

    private static func width(_ f: AVCaptureDevice.Format) -> Int32 { CMVideoFormatDescriptionGetDimensions(f.formatDescription).width }

    private static func pixelRate(_ f: AVCaptureDevice.Format) -> Double {
        let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        return Double(d.width) * Double(d.height) * (f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0)
    }

    private func lightTorch(_ device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        try? device.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
        device.unlockForConfiguration()
    }

    // MARK: Frames (on each stream's queue)

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !isStopped, let stream = byOutput[ObjectIdentifier(output)], let image = CMSampleBufferGetImageBuffer(sample) else { return }
        if stream.encoder == nil, !stream.noEncoder { makeEncoder(stream, CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image)) }
        if let encoder = stream.encoder {
            VTCompressionSessionEncodeFrame(encoder, imageBuffer: image, presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample),
                                            duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, _ in }
        }
        lock.withLock { stream.frames += 1 }
    }

    /// One hardware encoder per camera. If the device runs out of encoder sessions, that camera keeps
    /// streaming (sensor and image processor still work), just without encoding.
    private func makeEncoder(_ stream: Stream, _ width: Int, _ height: Int) {
        lock.withLock { stream.height = min(width, height) }
        var made: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
                                         encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                         outputCallback: nil, refcon: nil, compressionSessionOut: &made) == noErr, let made
        else { stream.noEncoder = true; return }
        VTSessionSetProperty(made, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(made, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: 100_000_000))
        VTCompressionSessionPrepareToEncodeFrames(made)
        stream.encoder = made
    }
}
