import Foundation

/// 聊天消息角色枚举，对应 OpenAI Chat Completions 的 role 字段
enum ChatRole: String, Codable, Hashable, Sendable {
    case system
    case user
    case assistant

    /// 直接喂给 /v1/chat/completions 的字符串
    var openAIString: String { rawValue }
}
