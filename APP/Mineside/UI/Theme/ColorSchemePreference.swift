import SwiftUI

/// 浅色 / 深色 / 跟随系统
enum ColorSchemePreference: String, Codable, CaseIterable, Sendable {
    case automatic
    case light
    case dark

    var label: String {
        switch self {
        case .automatic: return "跟随系统"
        case .light:      return "浅色"
        case .dark:       return "深色"
        }
    }

    var icon: String {
        switch self {
        case .automatic: return "circle.lefthalf.filled"
        case .light:      return "sun.max.fill"
        case .dark:       return "moon.fill"
        }
    }

    var next: ColorSchemePreference {
        switch self {
        case .automatic: return .light
        case .light:     return .dark
        case .dark:      return .automatic
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .automatic: return nil
        case .light:      return .light
        case .dark:       return .dark
        }
    }
}
