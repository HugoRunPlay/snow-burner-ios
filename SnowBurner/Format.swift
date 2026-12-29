import Foundation

func clock(_ seconds: Int) -> String {
    seconds < 3600 ? String(format: "%d:%02d", seconds / 60, seconds % 60)
        : String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
}

extension ProcessInfo.ThermalState {
    var label: String {
        switch self {
        case .nominal: "正常"
        case .fair: "偏热"
        case .serious: "严重"
        case .critical: "临界"
        @unknown default: "未知"
        }
    }
}
