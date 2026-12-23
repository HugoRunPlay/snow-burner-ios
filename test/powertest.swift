// swiftc -parse-as-library SnowBurner/Power.swift test/powertest.swift -o build/powertest && build/powertest
import Foundation
@main struct T {
    /// True load `w` watts on `wh`; the reported level is rounded up to a multiple of `step`.
    static func run(_ w: Double, _ wh: Double, _ step: Double, _ seconds: Int, start: Double = 83.4, plug: Int = -1) -> PowerEstimate {
        var p = PowerEstimate(capacityWh: wh)
        for t in 0..<seconds {
            let level = start - w * Double(t) / 3600 / max(wh, 1) * 100
            p.add(t: t, level: Int((level / step).rounded(.up) * step), pluggedIn: t == plug)
        }
        return p
    }
    static func main() {
        for step in [1.0, 5.0] { for w in [3.0, 9.0, 15.0] {
            let got = run(w, 15, step, 3600).watts!
            print("step \(Int(step))% true \(w) W ->", String(format: "%.2f", got))
            precondition(abs(got - w) / w < 0.02)
        } }
        precondition(run(9, 15, 1, 120).watts == nil, "too little data")
        precondition(run(9, 15, 1, 3600, plug: 100).label.contains("充过电"))
        precondition(run(9, 0, 1, 3600).label == "未填容量")
        precondition(PowerEstimate.capacity(from: "15,4") == 15.4 && PowerEstimate.capacity(from: "4000") == 0 && PowerEstimate.capacity(from: "") == 0)
        print("all passed")
    }
}
