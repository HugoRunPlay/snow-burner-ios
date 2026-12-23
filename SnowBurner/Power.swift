import Foundation

/// Average power of the whole phone, worked out from how fast the battery percentage falls.
/// iOS gives apps no current or voltage. The percentage moves in steps, so time is measured from one
/// drop to a later drop: at those moments the true level is known, whatever the step size.
struct PowerEstimate {
    static let minimumDrop = 5, minimumSeconds = 60

    let capacityWh: Double
    private(set) var charged = false
    private var lowest: Int?
    private var first: (t: Int, level: Int)?, last: (t: Int, level: Int)?

    init(capacityWh: Double) { self.capacityWh = capacityWh }

    /// Accepts "15.4" or "15,4". Anything outside a phone or tablet's range (such as mAh) is rejected.
    static func capacity(from text: String) -> Double {
        let v = Double(text.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)) ?? 0
        return (3...100).contains(v) ? v : 0
    }

    mutating func add(t: Int, level: Int, pluggedIn: Bool) {
        if pluggedIn { charged = true }
        guard level >= 0 else { return }
        guard let low = lowest else { lowest = level; return }
        guard level < low else { return } // cold batteries can also jump back up; only new lows count
        lowest = level
        if first == nil { first = (t, level) }
        last = (t, level)
    }

    var watts: Double? {
        guard capacityWh > 0, !charged, let first, let last,
              first.level - last.level >= Self.minimumDrop, last.t - first.t >= Self.minimumSeconds else { return nil }
        return capacityWh * Double(first.level - last.level) / 100 / (Double(last.t - first.t) / 3600)
    }

    var label: String {
        if capacityWh <= 0 { return "未填容量" }
        if charged { return "充过电，不估算" }
        return watts.map { String(format: "约 %.1f W", $0) } ?? "数据不足"
    }
}
