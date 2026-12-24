import Foundation

/// Reads the real battery wear figures (maximum capacity %, cycle count, mAh) from the system's
/// `AppleSmartBattery` IORegistry node. iOS gives none of this through any public API, so IOKit is
/// loaded at runtime with dlopen: the symbols live in the shared cache, and if the sandbox refuses
/// the read (ordinary App Store sandbox usually does) every field simply comes back nil.
///
/// Whether the read succeeds depends on how the app is installed. A TrollStore / entitled sideload
/// can read it; a plain AltStore sandbox typically returns nothing. `read()` never crashes either way.
enum BatteryHealth {
    struct Reading {
        var maxCapacityPercent: Int?  // Settings' "Maximum Capacity": full charge ÷ design
        var cycleCount: Int?
        var designCapacitymAh: Int?
        var fullCapacitymAh: Int?     // current full-charge capacity

        var isEmpty: Bool { maxCapacityPercent == nil && cycleCount == nil && fullCapacitymAh == nil }

        /// A compact one-liner for the screen and the CSV, or nil when nothing could be read.
        var line: String? {
            var parts: [String] = []
            if let h = maxCapacityPercent { parts.append("健康度 \(h)%") }
            if let c = cycleCount { parts.append("循环 \(c) 次") }
            if let full = fullCapacitymAh, let design = designCapacitymAh {
                parts.append("\(full)/\(design) mAh")
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }

        /// CSV-safe: fixed columns, empty where unknown. health%,cycles,full_mAh,design_mAh
        var csvFields: String {
            [maxCapacityPercent, cycleCount, fullCapacitymAh, designCapacitymAh]
                .map { $0.map(String.init) ?? "" }.joined(separator: ",")
        }
    }

    // IOKit C functions, resolved from the shared cache. io_object_t / mach_port_t are UInt32,
    // kern_return_t is Int32; the matching dictionary from IOServiceMatching is consumed by
    // IOServiceGetMatchingService, so it is never released here.
    private typealias MatchingFn = @convention(c) (UnsafePointer<CChar>) -> Unmanaged<CFMutableDictionary>?
    private typealias GetServiceFn = @convention(c) (UInt32, Unmanaged<CFMutableDictionary>?) -> UInt32
    private typealias PropsFn = @convention(c)
        (UInt32, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>?, CFAllocator?, UInt32) -> Int32
    private typealias ReleaseFn = @convention(c) (UInt32) -> Int32

    static func read() -> Reading {
        var r = Reading()
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else { return r }
        defer { dlclose(handle) }
        guard let sMatch = dlsym(handle, "IOServiceMatching"),
              let sGet = dlsym(handle, "IOServiceGetMatchingService"),
              let sProps = dlsym(handle, "IORegistryEntryCreateCFProperties"),
              let sRel = dlsym(handle, "IOObjectRelease") else { return r }

        let matching = unsafeBitCast(sMatch, to: MatchingFn.self)
        let getService = unsafeBitCast(sGet, to: GetServiceFn.self)
        let createProps = unsafeBitCast(sProps, to: PropsFn.self)
        let release = unsafeBitCast(sRel, to: ReleaseFn.self)

        // iPhones expose "AppleSmartBattery"; a few also answer to the generic "IOPMPowerSource".
        for name in ["AppleSmartBattery", "IOPMPowerSource"] {
            guard let dict = matching(name) else { continue }
            let service = getService(0 /* kIOMainPortDefault */, dict) // consumes dict
            guard service != 0 else { continue }
            defer { _ = release(service) }

            var out: Unmanaged<CFMutableDictionary>?
            guard createProps(service, &out, nil, 0) == 0,
                  let props = out?.takeRetainedValue() as? [String: Any] else { continue }
            fill(&r, from: props)
            if !r.isEmpty { break }
        }
        return r
    }

    private static func fill(_ r: inout Reading, from props: [String: Any]) {
        // Some keys sit one level down in a "BatteryData" sub-dictionary; merge both.
        let sub = props["BatteryData"] as? [String: Any] ?? [:]
        func int(_ keys: String...) -> Int? {
            for k in keys {
                if let n = props[k] as? NSNumber { return n.intValue }
                if let n = sub[k] as? NSNumber { return n.intValue }
            }
            return nil
        }

        r.cycleCount = int("CycleCount")
        r.designCapacitymAh = int("DesignCapacity")
        // Current full-charge capacity. On recent iPhones AppleRawMaxCapacity is a 0–100 figure, not
        // mAh, so a value at or below 100 with a real design capacity is treated as the percentage.
        let full = int("NominalChargeCapacity", "AppleRawMaxCapacity", "MaxCapacity")
        if let full, let design = r.designCapacitymAh, design > 0 {
            if full > 100 {
                r.fullCapacitymAh = full
                r.maxCapacityPercent = Int((Double(full) / Double(design) * 100).rounded())
            } else {
                // full is already a percentage of design
                r.maxCapacityPercent = full
                r.fullCapacitymAh = Int((Double(full) / 100 * Double(design)).rounded())
            }
        } else if let full, full <= 100, full > 0 {
            r.maxCapacityPercent = full
        }
    }
}
