import Foundation

// MARK: - 情绪口径（需求 §2.2 交互 2「情绪与表情」）
//
// 需求原文的提醒：「这条要落到模型输出上（分类或显式标注），不能靠关键词硬匹配蒙。**口径需要设计**。」
//
// 所以这里定义的是**两层来源 + 明确优先级**，而不是一堆关键词：
//
//   ① **模型显式标注（高优先）**：助手回复里带 `[[mood:happy]]` 形态的标注。
//      客户端从**流里**剥离它——标注绝不进用户可见文本、不进历史、不进字幕、不进 TTS。
//      标注是「模型自己说它什么情绪」，比任何客户端猜测都可信。
//   ② **确定性兜底分类器（低优先）**：标注缺失 / 非法 / 模型根本不会标注时，
//      用 `DeterministicMoodClassifier`（词表 + 标点 + 长度）判一个 mood。
//      **禁随机、禁时间依赖**：同一输入必须同 output —— 这是需求「同一输入重放可复现」的落点。
//
// 两层都不成立时（空回复 / 无信号）→ `neutral`。
//
// 五值闭集与舞台的 `AvatarRuntimeState.Mood`（Views/Stage/Live2DStageView.swift）**逐字对应**；
// 两边是否漂移由 `APP/Tests/EmotionPipeline/run.sh` 的源码级不变量守着（不靠人记）。

/// 情绪取值闭集。**唯一事实源**；舞台侧的 `AvatarRuntimeState.Mood` 是它的镜像。
///
/// `thinking` 语义上是「客户端正在等模型吐字」，不是模型能标注出来的情绪；
/// 但它属于舞台五值闭集，所以照样留在枚举里（分类器永不产出它，见
/// `DeterministicMoodClassifier.tieBreakOrder`）。
enum EmotionMood: String, CaseIterable, Sendable, Equatable {
    case neutral
    case thinking
    case happy
    case sleepy
    case sad
}

/// 标注格式的契约常量。**改这里等于改协议**，验收台有对应断言（`APP/Tests/EmotionPipeline`）。
enum MoodContract {

    /// 标注形态：`[[mood:<value>]]`。ASCII 方括号 + 小写键名，避免与中文标点/全角符号混淆。
    static let tokenPrefix = "[[mood:"
    static let tokenSuffix = "]]"

    /// 标注只认**回复开头**的那一个（首行）；正文中间再出现同形文本一律只剥不采信。
    ///
    /// 为什么必须是开头：模型完全可能在解释这个功能时把 `[[mood:...]]` 写进正文
    /// （"你可以说 [[mood:happy]] 让我笑"），那种一律不算数——否则用户一句话就能遥控表情。
    static let headOnly = true

    /// 开头若带记忆路径的输出包装标签，标注允许跟在其后（部署格式见 `MemoryPrompt.renderInput`）。
    /// **只影响"哪里算开头"，不剥这个标签本身**——那是另一条线的事，本线不越界。
    static let leadingIgnorableTags = ["<reply>"]

    /// 解析宽容量（**写进测试**，不是文档话）：键名与 `:` 之间允许空格/制表符，
    /// 值大小写不敏感，值只取 `[A-Za-z_]`。
    static let allowsSpaceAroundColon = true

    static let validValues: Set<String> = Set(EmotionMood.allCases.map(\.rawValue))

    /// 给定 mood 的标注写法（发 prompt 的说明、验收台造流、用户文档都从这里取，避免手写漂移）
    static func token(for mood: EmotionMood) -> String { tokenPrefix + mood.rawValue + tokenSuffix }

    /// 标注值 → mood。大小写不敏感；不在闭集里（`angry`、拼错、空）→ nil（= 非法）。
    static func mood(fromValue value: String) -> EmotionMood? {
        EmotionMood(rawValue: value.lowercased())
    }

    /// 给模型的输出约定（一行，供 prompt 组装方拼接）。
    ///
    /// ⚠️ 当前**没有任何调用点**：记忆路径的 system prompt 与训练侧
    /// `selen_format.SYSTEM_PROMPT` **逐字节绑定**（训练-部署-评测同构铁律，`MemoryPrompt.systemPrompt`
    /// 的注释写明了对拍测试），往里塞一行会破坏那个不变量；非记忆路径的 system prompt 在
    /// `HTTPLLMService` 里拼。两处都不属于本线，故**以常量形式交付 + 在 REPORT 里给出接线补丁**，
    /// 不擅自改别人的文件。没有这一句，①标注层在真模型上永远不会触发（只剩②兜底）。
    static let systemInstruction = "回复首行先输出情绪标注，格式：\(tokenPrefix)<值>\(tokenSuffix)，"
        + "值只能取 \(EmotionMood.allCases.map(\.rawValue).joined(separator: "/")) 之一；"
        + "标注只是给客户端看的，正文从第二行开始。"
}
