import Foundation

/// 交互层只有一个 agent（Selen），渠道只是「挂不同的 function 集」。
///
/// 之前 QQ 是独立 agent（qq-bot/bridge.mjs），结果是同一句话在 App 里和 QQ 里
/// 由两套逻辑回答，记忆和口吻都会分叉。现在统一：人格、记忆、拒绝规则只有一份，
/// 差异只剩「这个渠道能用哪些工具」。
enum InteractionChannel: String, CaseIterable, Sendable {
    case inApp      // Mineside 里的对话（含语音/视频通话）
    case qq
    case wechat

    /// 这个渠道允许调用的工具白名单。
    /// 不在名单里的工具即使注册了也不进提示词 —— 渠道之间不会互相越权。
    var tools: [String] {
        switch self {
        case .inApp:
            return ["memory.recall", "memory.write", "kb.ask", "files.search", "music.play",
                    "vision.look", "phone.control", "web.search", "code.run"]
        case .qq:
            // QQ 里只有「读这个会话」和「在这个会话回话」，没有文件、没有终端。
            return ["memory.recall", "memory.write", "kb.ask", "qq.read", "qq.send", "music.play"]
        case .wechat:
            return ["memory.recall", "memory.write", "kb.ask", "wechat.read", "wechat.send"]
        }
    }

    /// 渠道的语气约束。人格不变，只是长度和格式要适配。
    var styleNote: String {
        switch self {
        case .inApp:   return "界面里可以直接说完整的话。"
        case .qq:      return "QQ 是聊天窗，短句、不要 Markdown、不要代码块。"
        case .wechat:  return "微信是聊天窗，短句、不要 Markdown。"
        }
    }
}

/// 把渠道约束套到工具注册表上：返回这个渠道真正可见的那批工具。
struct ChannelToolset {
    let channel: InteractionChannel

    func visible(from registry: ToolRegistry) -> [ToolSpec] {
        let allowed = Set(channel.tools)
        return registry.promptSpecs(alwaysLoadedOnly: false).filter { allowed.contains($0.name) }
    }

    /// 渠道里不该出现的工具，调用时直接拒绝（防止模型凭空写出工具名）
    func isAllowed(_ toolName: String) -> Bool {
        channel.tools.contains(toolName)
    }
}
