//
//  HardwareState.swift
//  Awake
//

import Foundation

public nonisolated enum FanMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "Auto"
    case percent40 = "40"
    case moderate = "Moderate"
    case percent60 = "60"
    case aggressive = "Aggressive"
    case percent80 = "80"
    case maximum = "Maximum"

    public var id: String { rawValue }

    var percent: Int {
        switch self {
        case .auto: return 0
        case .percent40: return 40
        case .moderate: return 50
        case .percent60: return 60
        case .aggressive: return 75
        case .percent80: return 80
        case .maximum: return 100
        }
    }

    public var displayName: String {
        self == .auto ? L10n.string("Auto (System Control)") : "\(percent)%"
    }

    // Preserve the exact setting when a previous release or CLI selected 50/75%.
    static func sliderStops(current: FanMode) -> [FanMode] {
        allCases.filter { $0 == current || ($0 != .moderate && $0 != .aggressive) }
    }
}
