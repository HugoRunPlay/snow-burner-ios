import Foundation

/// Rated battery capacity by model. iOS reports neither the capacity nor the battery health to apps.
/// Figures: Apple spec pages and EU energy labels, teardown labels where Apple gives none.
enum Battery {
    static let model: String = {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }()

    static var specWh: Double? { wh[model] }

    static var note: String {
        guard specWh != nil else { return "没有这个机型（\(model)）的容量，请手动填。" }
        let sim = twoSizes.contains(model) ? "这里是实体 SIM 版的容量，纯 eSIM 版大 3%–7%。" : ""
        return "已按机型 \(model) 自动取标称容量，填了就用你填的。\(sim)电池老化的话，乘以电池健康度再填。"
    }

    /// eSIM-only versions of these have a larger battery under the same identifier.
    private static let twoSizes: Set = ["iPhone18,1", "iPhone18,2", "iPhone19,2", "iPhone19,3", "iPhone19,7"]

    private static let wh: [String: Double] = [
        "iPhone11,2": 10.13, "iPhone11,4": 12.08, "iPhone11,6": 12.08, "iPhone11,8": 11.24, // XS, XS Max, XR
        "iPhone12,1": 11.91, "iPhone12,3": 11.67, "iPhone12,5": 15.04, "iPhone12,8": 6.96, // 11 family, SE 2
        "iPhone13,1": 8.57, "iPhone13,2": 10.78, "iPhone13,3": 10.78, "iPhone13,4": 14.13, // 12 family
        "iPhone14,2": 11.97, "iPhone14,3": 16.75, "iPhone14,4": 9.34, "iPhone14,5": 12.41, // 13 family
        "iPhone14,6": 7.82, "iPhone14,7": 12.68, "iPhone14,8": 16.68, // SE 3, 14, 14 Plus
        "iPhone15,2": 12.38, "iPhone15,3": 16.68, "iPhone15,4": 12.98, "iPhone15,5": 16.95, // 14 Pro, 15
        "iPhone16,1": 12.70, "iPhone16,2": 17.11, // 15 Pro
        "iPhone17,1": 13.94, "iPhone17,2": 18.17, "iPhone17,3": 13.84, "iPhone17,4": 18.11, "iPhone17,5": 15.55, // 16 family, 16e
        "iPhone18,1": 15.53, "iPhone18,2": 18.75, "iPhone18,3": 14.35, "iPhone18,4": 12.26, "iPhone18,5": 15.55, // 17 family, Air, 17e
        "iPhone19,2": 15.86, "iPhone19,3": 21.06, "iPhone19,7": 21.06, "iPhone19,4": 19.07, // 18 Pro, Duo

        "iPad7,5": 32.4, "iPad7,6": 32.4, "iPad7,11": 32.4, "iPad7,12": 32.4, // iPad 6, 7
        "iPad11,6": 32.4, "iPad11,7": 32.4, "iPad12,1": 32.4, "iPad12,2": 32.4, // iPad 8, 9
        "iPad13,18": 28.6, "iPad13,19": 28.6, "iPad15,7": 28.93, "iPad15,8": 28.93, // iPad 10, A16
        "iPad11,1": 19.1, "iPad11,2": 19.1, "iPad14,1": 19.3, "iPad14,2": 19.3, // mini 5, 6
        "iPad16,1": 19.3, "iPad16,2": 19.3, "iPad19,1": 18.89, "iPad19,2": 18.89, // mini A17 Pro, A20 Pro
        "iPad11,3": 30.2, "iPad11,4": 30.2, "iPad13,1": 28.6, "iPad13,2": 28.6, "iPad13,16": 28.6, "iPad13,17": 28.6, // Air 3, 4, 5
        "iPad14,8": 28.93, "iPad14,9": 28.93, "iPad15,3": 28.93, "iPad15,4": 28.93, "iPad16,8": 28.93, "iPad16,9": 28.93, // Air 11
        "iPad14,10": 36.59, "iPad14,11": 36.59, "iPad15,5": 36.59, "iPad15,6": 36.59, "iPad16,10": 36.59, "iPad16,11": 36.59, // Air 13
        "iPad7,3": 30.4, "iPad7,4": 30.4, "iPad7,1": 41.0, "iPad7,2": 41.0, // Pro 10.5, 12.9 (2)
        "iPad8,1": 29.37, "iPad8,2": 29.37, "iPad8,3": 29.37, "iPad8,4": 29.37, "iPad8,9": 28.65, "iPad8,10": 28.65, // Pro 11 (1, 2)
        "iPad13,4": 28.65, "iPad13,5": 28.65, "iPad13,6": 28.65, "iPad13,7": 28.65, "iPad14,3": 28.65, "iPad14,4": 28.65, // Pro 11 (3, 4)
        "iPad8,5": 36.71, "iPad8,6": 36.71, "iPad8,7": 36.71, "iPad8,8": 36.71, "iPad8,11": 36.71, "iPad8,12": 36.71, // Pro 12.9 (3, 4)
        "iPad13,8": 40.88, "iPad13,9": 40.88, "iPad13,10": 40.88, "iPad13,11": 40.88, "iPad14,5": 40.88, "iPad14,6": 40.88, // Pro 12.9 (5, 6)
        "iPad16,3": 31.29, "iPad16,4": 31.29, "iPad17,1": 31.29, "iPad17,2": 31.29, // Pro 11 M4, M5
        "iPad16,5": 38.99, "iPad16,6": 38.99, "iPad17,3": 38.99, "iPad17,4": 38.99, // Pro 13 M4, M5
    ]
}
