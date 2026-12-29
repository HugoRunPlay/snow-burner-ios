import Accelerate
import CoreML
import Foundation
#if canImport(Metal)
import Metal
#endif

/// Counts finished work. Every figure on screen comes from here, so it is measured, never assumed.
final class Meter: @unchecked Sendable {
    private let lock = NSLock()
    private var flops = 0.0, since = DispatchTime.now().uptimeNanoseconds
    private var note = ""

    func add(_ n: Double) { lock.withLock { flops += n } }
    var message: String {
        get { lock.withLock { note } }
        set { lock.withLock { note = newValue } }
    }
    func reset() { lock.withLock { flops = 0; note = ""; since = DispatchTime.now().uptimeNanoseconds } }
    /// GFLOPS since the previous call.
    func take() -> Double {
        lock.withLock {
            let now = DispatchTime.now().uptimeNanoseconds
            defer { flops = 0; since = now }
            return now > since ? flops / Double(now - since) : 0
        }
    }
}

/// Shared stop flag for one run; a new run gets a new one, so stale threads can never restart.
final class RunFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = true
    var isOn: Bool { lock.withLock { on } }
    func stop() { lock.withLock { on = false } }
    /// Sleeps in short steps. Returns false if the run was stopped meanwhile.
    func wait(_ seconds: Double) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while isOn, Date() < end { Thread.sleep(forTimeInterval: 0.05) }
        return isOn
    }
}

private func spawn(_ name: String, _ body: @escaping () -> Void) {
    let t = Thread(block: body)
    t.name = name
    // userInteractive is the top QoS a process can ask for: it biases the scheduler to keep these
    // threads on the performance cores at their highest clock, so the load is not voluntarily downclocked.
    t.qualityOfService = .userInteractive
    t.start()
}

// MARK: - CPU

enum CPULoad {
    /// Sixteen independent NEON multiply-add chains: enough to fill every vector pipe of one core.
    @inline(never)
    static func burn(_ iterations: Int, _ seed: Float) -> Float {
        typealias V = SIMD4<Float>
        let m = V(repeating: 1e-3 + seed * 1e-6), c = V(repeating: 1e-3 + seed * 1e-6)
        var a0 = V(repeating: seed), a1 = a0 + 1, a2 = a0 + 2, a3 = a0 + 3
        var a4 = a0 + 4, a5 = a0 + 5, a6 = a0 + 6, a7 = a0 + 7
        var b0 = a0 + 8, b1 = a0 + 9, b2 = a0 + 10, b3 = a0 + 11
        var b4 = a0 + 12, b5 = a0 + 13, b6 = a0 + 14, b7 = a0 + 15
        for _ in 0..<iterations {
            a0.addProduct(m, c); a1.addProduct(m, c); a2.addProduct(m, c); a3.addProduct(m, c)
            a4.addProduct(m, c); a5.addProduct(m, c); a6.addProduct(m, c); a7.addProduct(m, c)
            b0.addProduct(m, c); b1.addProduct(m, c); b2.addProduct(m, c); b3.addProduct(m, c)
            b4.addProduct(m, c); b5.addProduct(m, c); b6.addProduct(m, c); b7.addProduct(m, c)
        }
        let s = a0 + a1 + a2 + a3 + a4 + a5 + a6 + a7 + b0 + b1 + b2 + b3 + b4 + b5 + b6 + b7
        return s.sum()
    }

    static func start(threads: Int, ramp: Double = 0.5, flag: RunFlag, meter: Meter) {
        for i in 0..<threads {
            spawn("burn.cpu.\(i)") {
                // Threads join one by one: a sudden current spike is what trips a cold battery.
                // The benchmark passes ramp 0 to measure all cores at once.
                guard flag.wait(Double(i) * ramp) else { return }
                var seed = Float(i + 1)
                while flag.isOn {
                    let n = 2_000_000
                    seed = burn(n, seed.truncatingRemainder(dividingBy: 7))
                    meter.add(Double(n) * 128) // 16 chains x 4 lanes x 2
                }
            }
        }
        // With every core in use, also load the matrix coprocessor. It is a separate unit shared by
        // each core cluster (iPhone and iPad have two, Apple Watch one), and Accelerate is the only way to reach it.
        guard threads >= ProcessInfo.processInfo.activeProcessorCount else { return }
        setenv("VECLIB_MAXIMUM_THREADS", "1", 1)
        #if os(watchOS)
        let clusters = 1
        #else
        let clusters = 2
        #endif
        for i in 0..<clusters {
            spawn("burn.matrix.\(i)") {
                guard flag.wait(Double(threads + i) * ramp) else { return }
                let n = 512
                let a = (0..<n * n).map { _ in Float.random(in: 0...1) }, b = a
                var c = [Float](repeating: 0, count: n * n)
                while flag.isOn {
                    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(n), Int32(n), Int32(n),
                                1, a, Int32(n), b, Int32(n), 0, &c, Int32(n))
                    meter.add(2 * Double(n * n * n))
                }
            }
        }
    }
}

// MARK: - GPU

#if canImport(Metal) // watchOS has no Metal

/// Keeps the GPU busy with a queue of short compute jobs. Short jobs let iOS draw in between.
final class GPULoad: @unchecked Sendable {
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void burn(device float *out [[buffer(0)]], constant uint &n [[buffer(1)]], constant float4 &k [[buffer(2)]],
                     uint id [[thread_position_in_grid]]) {
        float4 a = float4(id & 1023) * 0.001f + k, b = a + 1;
        for (uint i = 0; i < n; i++) {
            a = fma(a, k.xxxx, k.yyyy); b = fma(b, k.xxxx, k.yyyy);
            a = fma(a, k.xxxx, k.yyyy); b = fma(b, k.xxxx, k.yyyy);
            a = fma(a, k.xxxx, k.yyyy); b = fma(b, k.xxxx, k.yyyy);
            a = fma(a, k.xxxx, k.yyyy); b = fma(b, k.xxxx, k.yyyy);
            a = fma(a, k.xxxx, k.yyyy); b = fma(b, k.xxxx, k.yyyy);
            a = fma(a, k.xxxx, k.yyyy); b = fma(b, k.xxxx, k.yyyy);
            a = fma(a, k.xxxx, k.yyyy); b = fma(b, k.xxxx, k.yyyy);
            a = fma(a, k.xxxx, k.yyyy); b = fma(b, k.xxxx, k.yyyy);
        }
        out[id] = dot(a + b, float4(1));
    }
    """
    private static let side = 1 << 18, flopsPerStep = 128.0 // 16 fma x 4 lanes x 2
    // 10 000 steps is about three times what an M4 Max needs for jobMs. The cap keeps jobs short even
    // where GPU timestamps are wrong (the simulator), because iOS kills jobs that run too long.
    private static let jobMs = 8.0, inFlight = 3

    private let queue: MTLCommandQueue, pipeline: MTLComputePipelineState, buffer: MTLBuffer
    private let flag: RunFlag, meter: Meter
    private let lock = NSLock()
    private var steps = 40.0, failures = 0

    init(flag: RunFlag, meter: Meter) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let buffer = device.makeBuffer(length: Self.side * 4, options: .storageModePrivate)
        else { throw NSError(domain: "GPU", code: 1, userInfo: [NSLocalizedDescriptionKey: "没有可用的 GPU"]) }
        let library = try device.makeLibrary(source: Self.source, options: nil)
        pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "burn")!)
        self.queue = queue; self.buffer = buffer; self.flag = flag; self.meter = meter
    }

    func start() { for _ in 0..<Self.inFlight { submit() } }

    private func submit() {
        guard flag.isOn, let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else { return }
        var n = UInt32(lock.withLock { steps }), k = SIMD4<Float>(0.998, 0.001, 0.2, 0.3)
        let work = Double(n) * Double(Self.side) * Self.flopsPerStep
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.setBytes(&n, length: 4, index: 1)
        encoder.setBytes(&k, length: 16, index: 2)
        encoder.dispatchThreads(MTLSize(width: Self.side, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: min(256, pipeline.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        encoder.endEncoding()
        command.addCompletedHandler { [self] done in finished(done, work) }
        command.commit()
    }

    private func finished(_ command: MTLCommandBuffer, _ work: Double) {
        guard flag.isOn else { return }
        if let error = command.error {
            let count = lock.withLock { failures += 1; steps = max(5, steps / 2); return failures }
            meter.message = "被系统中断 \(count) 次，已自动恢复（\((error as NSError).code)）"
            DispatchQueue.global().asyncAfter(deadline: .now() + min(10, Double(count))) { [self] in submit() }
            return
        }
        meter.add(work)
        let ms = (command.gpuEndTime - command.gpuStartTime) * 1000
        if ms > 0 { lock.withLock { steps = min(10_000, max(5, steps * min(1.1, max(0.5, Self.jobMs / ms)))) } }
        submit()
    }
}

#endif

// MARK: - Neural Engine

enum ANELoad {
    // Must match make_model.py. The watch model has a quarter of the work, so the 1 s meter readings
    // stay smooth on a much smaller chip.
    #if os(watchOS)
    static let name = "BurnWatch", side = 64.0
    #else
    static let name = "Burn", side = 128.0
    #endif
    static let flopsPerRun = 2.0 * 128 * 128 * 9 * side * side * 12
    static var modelURL: URL? { Bundle.main.url(forResource: name, withExtension: "mlmodelc") }

    static let loading = "正在加载模型"

    static func start(model url: URL, flag: RunFlag, meter: Meter) {
        meter.message = loading
        // Two workers, so the engine never waits for the next input.
        for i in 0..<2 { spawn("burn.ane.\(i)") {
            do {
                let config = MLModelConfiguration()
                config.computeUnits = .cpuAndNeuralEngine
                let model = try MLModel(contentsOf: url, configuration: config)
                let x = try MLMultiArray(shape: [1, 128, NSNumber(value: side), NSNumber(value: side)], dataType: .float32)
                let values = x.dataPointer.bindMemory(to: Float.self, capacity: x.count)
                for i in 0..<x.count { values[i] = Float.random(in: -1...1) }
                let input = try MLDictionaryFeatureProvider(dictionary: [model.modelDescription.inputDescriptionsByName.keys.first!: x])
                meter.message = ""
                while flag.isOn {
                    try autoreleasepool { _ = try model.prediction(from: input) }
                    meter.add(flopsPerRun)
                }
            } catch { meter.message = "启动失败：\(error.localizedDescription)" }
        } }
    }
}
