// Runs the app's real load code on this Mac: swiftc -O SnowBurner/Load.swift test/main.swift
import CoreML
import Foundation

func run(_ name: String, _ seconds: Int, _ start: (RunFlag, Meter) throws -> Void) rethrows {
    let flag = RunFlag(), meter = Meter()
    try start(flag, meter)
    for _ in 0..<seconds {
        Thread.sleep(forTimeInterval: 1)
        print(name, String(format: "%.0f GFLOPS", meter.take()), meter.message)
        fflush(stdout)
    }
    flag.stop()
    Thread.sleep(forTimeInterval: 1)
    _ = meter.take()
    Thread.sleep(forTimeInterval: 1)
    print(name, "after stop:", meter.take())
}

let model = URL(fileURLWithPath: CommandLine.arguments[1])
if #available(macOS 14.4, *) {
    let config = MLModelConfiguration()
    config.computeUnits = .cpuAndNeuralEngine
    let plan = try await MLComputePlan.load(contentsOf: model, configuration: config)
    if case let .program(p) = plan.modelStructure, let ops = p.functions["main"]?.block.operations {
        for op in ops where op.operatorName.contains("conv") {
            print(op.operatorName, plan.deviceUsage(for: op).map { "\($0.preferred)" } ?? "-")
        }
    }
}
run("cpu", 6) { CPULoad.start(threads: 6, flag: $0, meter: $1) }
try run("gpu", 8) { try GPULoad(flag: $0, meter: $1).start() }
run("ane", 8) { ANELoad.start(model: model, flag: $0, meter: $1) }
