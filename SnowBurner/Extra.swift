import AVFoundation
import UIKit
import VideoToolbox

/// Heat from parts outside the compute units: the screen at full brightness, the flash LED, and the
/// camera feeding the hardware video encoder. Nothing is recorded: encoded frames are thrown away.
final class ExtraLoad: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "burn.camera")
    private let session = AVCaptureSession()
    private var device: AVCaptureDevice?, encoder: VTCompressionSession?
    private let lock = NSLock()
    private var started = false, stopped = false, frames = 0, height = 0, torchOn = false, problem = ""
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
                if granted { configure() } else { lock.withLock { problem = "没有摄像头权限" } }
            }
        }
    }

    @MainActor func stop() {
        if let old = oldBrightness { screen?.brightness = old; oldBrightness = nil }
        lock.withLock { stopped = true }
        queue.async { [self] in
            if let device, device.isTorchActive, (try? device.lockForConfiguration()) != nil {
                device.torchMode = .off
                device.unlockForConfiguration()
            }
            session.stopRunning()
            if let encoder { VTCompressionSessionInvalidate(encoder) }
            encoder = nil
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    /// What is running, with frames encoded since the previous call (called once a second). Nil before start.
    func take() -> String? {
        let (on, n, h, torch, problem) = lock.withLock {
            defer { frames = 0 }
            return (started, frames, height, torchOn, problem)
        }
        guard on else { return nil }
        // iOS switches the flash off when the phone gets hot; turn it back on once it is allowed again.
        queue.async { [self] in
            guard torch, let device, !isStopped else { return }
            if device.hasTorch, device.isTorchAvailable, !device.isTorchActive { lightTorch() }
            lock.withLock { torchOn = device.isTorchActive }
        }
        let camera = !problem.isEmpty ? problem : h > 0 ? "\(h)p \(n) 帧/秒" : "摄像头启动中"
        return (["亮屏"] + (torch ? ["闪光灯"] : []) + [camera]).joined(separator: " · ")
    }

    private func configure() {
        guard !isStopped else { return }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input)
        else { lock.withLock { problem = "没有可用的后置摄像头" }; return }
        self.device = device
        session.beginConfiguration()
        session.sessionPreset = .inputPriority
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()

        // The most pixels per second the camera offers (up to 4K, what the encoder takes in real time):
        // the most work for the sensor, the image processor and the encoder.
        let best = device.formats.filter { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width <= 4096 }
            .max { pixelRate($0) < pixelRate($1) }
        if let best, let fastest = best.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }),
           (try? device.lockForConfiguration()) != nil {
            device.activeFormat = best
            device.activeVideoMinFrameDuration = fastest.minFrameDuration
            device.activeVideoMaxFrameDuration = fastest.minFrameDuration
            device.unlockForConfiguration()
        }
        session.startRunning()
        if torch, device.hasTorch { lightTorch() }
    }

    private func pixelRate(_ f: AVCaptureDevice.Format) -> Double {
        let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        return Double(d.width) * Double(d.height) * (f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0)
    }

    private func lightTorch() {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        try? device.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
        device.unlockForConfiguration()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !isStopped, let image = CMSampleBufferGetImageBuffer(sample) else { return }
        if encoder == nil { makeEncoder(CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image)) }
        guard let encoder else { return }
        let status = VTCompressionSessionEncodeFrame(encoder, imageBuffer: image,
                                                     presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample),
                                                     duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, _ in }
        if status == noErr { lock.withLock { frames += 1 } }
    }

    private func makeEncoder(_ width: Int, _ height: Int) {
        var made: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
                                         encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                         outputCallback: nil, refcon: nil, compressionSessionOut: &made) == noErr, let made
        else { lock.withLock { problem = "视频编码器启动失败" }; return }
        VTSessionSetProperty(made, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(made, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: 100_000_000))
        VTCompressionSessionPrepareToEncodeFrames(made)
        encoder = made
        lock.withLock { self.height = min(width, height) }
    }
}
