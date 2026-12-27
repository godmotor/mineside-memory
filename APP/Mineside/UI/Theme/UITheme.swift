import SwiftUI

/// 根据 AppSettings 推导出一组视图需要的颜色/材质 token。
/// 所有视图从这里取色，不要直接写死颜色。
struct UITheme: Equatable {
    var style: UIStyle
    var cartoon: CartoonTheme

    // MARK: 窗口与主区背景

    /// 主聊天区底层填充色（写实风格下会被毛玻璃覆盖，仅作兜底）
    var chatBackground: Color {
        switch style {
        case .realistic: return Color(red: 0.92, green: 0.92, blue: 0.94)
        case .cartoon:   return cartoon.backgroundGradient.first ?? Color(white: 0.2)
        }
    }

    /// 侧边栏底色
    var sidebarBackground: Color {
        switch style {
        case .realistic: return Color.clear
        case .cartoon:   return cartoon.sidebarBackground
        }
    }

    /// 侧边栏主文字色
    var sidebarTitleColor: Color {
        switch style {
        case .realistic: return .primary
        case .cartoon:   return .white
        }
    }

    /// 顶部标题栏（角色名那一行）背景
    var headerBarMaterial: Material {
        switch style {
        case .realistic: return .regular
        case .cartoon:   return .ultraThin
        }
    }

    var headerBarTint: Color {
        switch style {
        case .realistic: return .primary
        case .cartoon:   return .white
        }
    }

    // MARK: 气泡

    var userBubble: Color {
        switch style {
        case .realistic: return Color.white.opacity(0.92)
        case .cartoon:   return Color.white
        }
    }

    var userBubbleText: Color {
        switch style {
        case .realistic: return Color(red: 0.15, green: 0.15, blue: 0.18)
        case .cartoon:   return Color(red: 0.15, green: 0.12, blue: 0.12)
        }
    }

    var assistantBubble: Color {
        switch style {
        case .realistic: return Color.white.opacity(0.72)
        case .cartoon:   return cartoon.assistantBubble
        }
    }

    var assistantBubbleText: Color {
        switch style {
        case .realistic: return Color(red: 0.15, green: 0.15, blue: 0.18)
        case .cartoon:   return Color.white
        }
    }

    // MARK: 输入栏

    var inputBarMaterial: Material {
        switch style {
        case .realistic: return .regular
        case .cartoon:   return .ultraThin
        }
    }

    var inputBarStroke: Color {
        switch style {
        case .realistic: return Color.white.opacity(0.4)
        case .cartoon:   return cartoon.accent.opacity(0.25)
        }
    }

    var inputTextColor: Color {
        switch style {
        case .realistic: return .primary
        case .cartoon:   return Color.white.opacity(0.92)
        }
    }

    var inputPlaceholderColor: Color {
        switch style {
        case .realistic: return Color.secondary
        case .cartoon:   return Color.white.opacity(0.45)
        }
    }

    var micButtonColor: Color {
        switch style {
        case .realistic: return Color(red: 0.18, green: 0.18, blue: 0.22)
        case .cartoon:   return cartoon.accent
        }
    }

    var micButtonGlow: Color {
        switch style {
        case .realistic: return .clear
        case .cartoon:   return cartoon.accent.opacity(0.6)
        }
    }

    // MARK: 通用强调

    var accent: Color {
        switch style {
        case .realistic: return Color(red: 0.20, green: 0.45, blue: 0.95)
        case .cartoon:   return cartoon.accent
        }
    }

    var primaryTextOnStage: Color {
        switch style {
        case .realistic: return Color(red: 0.15, green: 0.15, blue: 0.18)
        case .cartoon:   return .white
        }
    }
}

extension AppSettings {
    var theme: UITheme {
        UITheme(style: uiStyle, cartoon: cartoonTheme)
    }
}
