import SwiftUI

/// 卡通风格下的几套配色
enum CartoonTheme: String, Codable, CaseIterable, Sendable {
    case warmBrown   // 参考图：深暖棕
    case sakura      // 樱花粉
    case ocean       // 深海蓝
    case mint        // 薄荷绿

    var label: String {
        switch self {
        case .warmBrown: return "暖棕"
        case .sakura:    return "樱粉"
        case .ocean:     return "深海蓝"
        case .mint:      return "薄荷"
        }
    }

    /// 主区背景渐变（上→下）
    var backgroundGradient: [Color] {
        switch self {
        case .warmBrown:
            return [Color(red: 0.23, green: 0.16, blue: 0.18),
                    Color(red: 0.15, green: 0.10, blue: 0.12)]
        case .sakura:
            return [Color(red: 0.32, green: 0.20, blue: 0.26),
                    Color(red: 0.20, green: 0.12, blue: 0.18)]
        case .ocean:
            return [Color(red: 0.12, green: 0.20, blue: 0.30),
                    Color(red: 0.06, green: 0.10, blue: 0.18)]
        case .mint:
            return [Color(red: 0.14, green: 0.24, blue: 0.22),
                    Color(red: 0.08, green: 0.14, blue: 0.14)]
        }
    }

    /// AI 气泡色（卡通风格）
    var assistantBubble: Color {
        switch self {
        case .warmBrown: return Color(red: 0.55, green: 0.38, blue: 0.30)
        case .sakura:    return Color(red: 0.62, green: 0.38, blue: 0.46)
        case .ocean:     return Color(red: 0.28, green: 0.46, blue: 0.62)
        case .mint:      return Color(red: 0.30, green: 0.52, blue: 0.46)
        }
    }

    /// 强调色（麦克风 / 在线点 / 按钮）
    var accent: Color {
        switch self {
        case .warmBrown: return Color(red: 0.95, green: 0.55, blue: 0.30)
        case .sakura:    return Color(red: 0.98, green: 0.55, blue: 0.65)
        case .ocean:     return Color(red: 0.45, green: 0.75, blue: 0.95)
        case .mint:      return Color(red: 0.45, green: 0.90, blue: 0.75)
        }
    }

    /// 立绘发光描边色
    var characterGlow: Color {
        accent.opacity(0.55)
    }

    /// 侧边栏底色
    var sidebarBackground: Color {
        backgroundGradient.first ?? Color(red: 0.2, green: 0.15, blue: 0.16)
    }
}
