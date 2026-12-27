import SwiftUI

/// 整体界面风格：写实毛玻璃 / Q版二次元
enum UIStyle: String, Codable, CaseIterable, Sendable {
    case realistic   // macOS 毛玻璃，全屏 AI 人像做背景
    case cartoon      // Q 版二次元，小区域立绘

    var label: String {
        switch self {
        case .realistic: return "写实 · 毛玻璃"
        case .cartoon:   return "Q版二次元"
        }
    }

    var systemImage: String {
        switch self {
        case .realistic: return "person.text.rectangle"
        case .cartoon:   return "face.smiling"
        }
    }
}
