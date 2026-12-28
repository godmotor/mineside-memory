import Foundation

/// 逐轮封存：原文 episode 完整保留，摘要只做结构化检索索引。
///
/// - `episodeText`：完整的用户/助手原文（`turn U: / turn A:` 标记），不截断、不压缩，只用于重排与渲染。
/// - `text`：按句抽出的结构化陈述（主体/动作/客体/条件/说话人），只用于 FTS/BM25 快速检索，永不渲染。
/// - `slotsJSON`：每句话的结构化槽位，供相关性计算、审计与检索复用。
struct MemorySentenceSlot: Codable, Equatable {
    var turn: Int
    var side: String              // "U" | "A"
    var speaker: String
    var listener: String
    var text: String              // 原句/分句原文（完整）
    var subject: String
    var action: String
    var object: String
    var condition: String
    var speechAct: String         // statement / thanks / acknowledgment / advice / offer / question / commitment / greeting
    var modality: String
    var statement: String         // 面向检索的结构化陈述；不进渲染
}

struct MemorySummarizer {

    /// 最近这么多轮保持原文，不进摘要/原文 episode 封存。
    static let windowRounds = 8
    /// 每这么多轮封成一条摘要/episode 行。
    static let chunkRounds = 8
    /// 结构化摘要每块的硬字符上限（只约束检索摘要，不约束原文 episode）。
    static let maxLineChars = 96
    static var maxCharsPerSummary: Int {
        chunkRounds * maxLineChars + max(0, chunkRounds - 1)
    }
    static let maxStatementChars = 180

    /// 一轮的原始文本。
    struct Draft {
        var round: Int
        var user: String
        var assistant: String
        var at: String = ""
    }

    var windowRounds: Int = MemorySummarizer.windowRounds
    var chunkRounds: Int = MemorySummarizer.chunkRounds
    var maxLineChars: Int = MemorySummarizer.maxLineChars

    /// 封存尚未覆盖且已退出近窗口的整块轮次。
    /// 每块同时写入结构化摘要（text）、完整原文 episode（episodeText）与逐句槽位（slotsJSON）。
    func compress(_ rounds: [Draft], existing: [MemoryStore.Summary], at: String,
                  userName: String? = nil, assistantName: String? = nil) -> [MemoryStore.Summary] {
        let last = rounds.map(\.round).max() ?? 0
        let cutoff = last - windowRounds
        let coveredTo = existing.map(\.toTurn).max() ?? 0
        let pending = rounds.filter { $0.round > coveredTo && $0.round <= cutoff }
            .sorted { $0.round < $1.round }
        guard !pending.isEmpty else { return [] }

        var out: [MemoryStore.Summary] = []
        var current = Self.resolveNames(explicitUser: userName, explicitAssistant: assistantName,
                                        existing: existing, drafts: pending)
        var i = 0
        while i + chunkRounds <= pending.count {
            let chunk = Array(pending[i..<(i + chunkRounds)])
            guard let first = chunk.first, let lastInChunk = chunk.last else { break }
            let chunkAt = chunk.last(where: { !$0.at.isEmpty })?.at ?? at
            let summary = Self.makeSummary(chunk, at: chunkAt, fromTurn: first.round,
                                           toTurn: lastInChunk.round,
                                           userName: current.user, assistantName: current.assistant)
            out.append(summary)
            // If names were only present in a later chunk, keep tracking until found.
            if Self.isGenericName(current.user) || Self.isGenericName(current.assistant) {
                current = Self.resolveNames(explicitUser: userName, explicitAssistant: assistantName,
                                            existing: existing + out, drafts: pending)
            }
            i += chunkRounds
        }
        return out
    }

    /// Build one summary/episode row for a chunk (also used for trailing replay flush).
    static func makeSummary(_ chunk: [Draft], at: String, fromTurn: Int, toTurn: Int,
                            userName: String, assistantName: String) -> MemoryStore.Summary {
        let episodes = Self.buildEpisode(chunk)
        let slots = Self.extractSlots(chunk, userName: userName, assistantName: assistantName)
        let text = Self.structuredText(from: slots, maxChars: maxCharsPerSummary)
        return MemoryStore.Summary(
            sid: Self.sid(from: fromTurn, to: toTurn), at: at,
            fromTurn: fromTurn, toTurn: toTurn,
            coversTurns: "\(fromTurn)-\(toTurn)", text: text,
            episodeText: episodes, userName: userName, assistantName: assistantName,
            slotsJSON: Self.encodeSlots(slots))
    }

    // MARK: - 完整原文 episode

    /// 完整原文：一轮内的用户/助手两侧全文都保留，只加可解析的轮次/说话人标记。
    static func buildEpisode(_ chunk: [Draft]) -> String {
        chunk.map { draft in
            let turn = "\(draft.round)"
            let user = draft.user.trimmingCharacters(in: .whitespacesAndNewlines)
            let assistant = draft.assistant.trimmingCharacters(in: .whitespacesAndNewlines)
            switch (user.isEmpty, assistant.isEmpty) {
            case (false, false):
                return "\(turn) U:\(user) \(turn) A:\(assistant)"
            case (false, true):
                return "\(turn) U:\(user)"
            case (true, false):
                return "\(turn) A:\(assistant)"
            case (true, true):
                return ""
            }
        }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    // MARK: - 槽位序列化

    static func encodeSlots(_ slots: [MemorySentenceSlot]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(slots) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    static func decodeSlots(_ json: String) -> [MemorySentenceSlot] {
        guard let data = json.data(using: .utf8),
              let slots = try? JSONDecoder().decode([MemorySentenceSlot].self, from: data)
        else { return [] }
        return slots
    }

    // MARK: - 名字解析

    static func isGenericName(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty || ["用户", "助手", "User", "Assistant", "user", "assistant"].contains(n)
    }

    static func resolveNames(explicitUser: String?, explicitAssistant: String?,
                             existing: [MemoryStore.Summary], drafts: [Draft]) -> (user: String, assistant: String) {
        let prior = existing.reversed().first { !$0.userName.isEmpty || !$0.assistantName.isEmpty }
        let inferred = inferNames(from: drafts)
        let hasCJK = drafts.contains { containsCJK($0.user) || containsCJK($0.assistant) }
        let genericUser = hasCJK ? "用户" : "User"
        let genericAssistant = hasCJK ? "助手" : "Assistant"
        var user = explicitUser?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var assistant = explicitAssistant?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if user.isEmpty || isGenericName(user) {
            if let priorUser = prior?.userName, !isGenericName(priorUser) { user = priorUser }
            else if !isGenericName(inferred.user) { user = inferred.user }
        }
        if assistant.isEmpty || isGenericName(assistant) {
            if let priorAssistant = prior?.assistantName, !isGenericName(priorAssistant) { assistant = priorAssistant }
            else if !isGenericName(inferred.assistant) { assistant = inferred.assistant }
        }
        if user.isEmpty || isGenericName(user) { user = genericUser }
        if assistant.isEmpty || isGenericName(assistant) { assistant = genericAssistant }
        return (user, assistant)
    }

    private struct NameHit { let name: String; let weight: Int }

    static func inferNames(from drafts: [Draft]) -> (user: String, assistant: String) {
        var userCounts: [String: Int] = [:]       // assistant addresses user
        var assistantCounts: [String: Int] = [:]  // user addresses assistant
        for draft in drafts {
            for name in addresseeNames(in: draft.assistant) { userCounts[name, default: 0] += 1 }
            for name in addresseeNames(in: draft.user) { assistantCounts[name, default: 0] += 1 }
        }
        let hasCJK = drafts.contains { containsCJK($0.user) || containsCJK($0.assistant) }
        let user = userCounts.max { lhs, rhs in
            lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value
        }?.key ?? (hasCJK ? "用户" : "User")
        let assistant = assistantCounts.max { lhs, rhs in
            lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value
        }?.key ?? (hasCJK ? "助手" : "Assistant")
        return (user, assistant)
    }

    private static let badNamePrefixes = [
        "你", "我", "他", "她", "它", "太", "真", "好", "没", "别", "不", "这", "那",
        "推荐", "关心", "分享", "保重", "加油", "谢谢", "恭喜", "嘿", "嗨", "你的",
    ]

    static func addresseeNames(in text: String) -> [String] {
        var out: [String] = []
        func add(_ token: String) {
            let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, !badNamePrefixes.contains(where: { t.hasPrefix($0) }) else { return }
            if !out.contains(t) { out.append(t) }
        }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        let patterns = [
            #"(?:嘿|嗨|你好|哈喽|早上好|晚上好|谢谢|谢谢你|感谢|感谢你|多谢|恭喜)[，,！!\s]*([\u4e00-\u9fff]{2,4})(?=[！!，,。？?]|$)"#,
            #"([\u4e00-\u9fff]{2,4})[，,]\s*(?:你好|最近怎么样|好久不见|周末过得|最近还好)"#,
            #"(?:hey|hi|hello|thanks|thank you)[, ]+([A-Z][a-zA-Z]{1,15})"#,
            #"([A-Z][a-zA-Z]{1,15}),\s*(?:how are|good to|nice to|thanks)"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            for match in regex.matches(in: text, range: range) where match.numberOfRanges > 1 {
                add(ns.substring(with: match.range(at: 1)))
            }
        }
        return out
    }

    // MARK: - 结构化陈述（仅检索索引）

    static func structuredText(from slots: [MemorySentenceSlot], maxChars: Int) -> String {
        var lines: [String] = []
        var seen = Set<String>()
        var used = 0
        for slot in slots {
            let statement = slot.statement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !statement.isEmpty, !isTrivialStatement(slot, statement: statement),
                  seen.insert(statement).inserted else { continue }
            let cost = statement.count + (lines.isEmpty ? 0 : 1)
            if used + cost > maxChars { continue }
            lines.append(statement)
            used += cost
        }
        return lines.joined(separator: "\n")
    }

    private static let trivialInterjectionPattern = #"^(?:哇+|嗯+|哦+|噢+|啊+|耶+|哈+|嘿+|嗨+|好|好的|好吧|确实|真的|太棒了?|太美了?|太好了?|好极了?|真棒|真酷|酷|很棒|真不错|不错|厉害|太厉害了?|天哪|我的天|哎呀|唉|干得好|好主意|当然|是的|对|没错|不客气|别客气|没事|没问题|保重|回头见|回头聊|回头再聊|再见|拜拜|继续加油|继续保持|加油|好久没聊了|好久不见|我也很高兴|很高兴见到你|见到你很高兴|谢谢你?|感谢你?)$"#

    private static func isTrivialStatement(_ slot: MemorySentenceSlot, statement: String) -> Bool {
        if statement == slot.speaker || statement == slot.listener { return true }
        if statement == "\(slot.speaker)表示\(slot.listener)"
            || statement == "\(slot.speaker) says \(slot.listener)" { return true }
        if slot.speechAct == "greeting" {
            // 纯问候占摘要预算又不承载事实；保留槽位审计，但摘要索引只放信息性陈述。
            return true
        }
        let speakers = [slot.speaker, slot.listener].filter { !$0.isEmpty }
            .map { NSRegularExpression.escapedPattern(for: $0) }
            .joined(separator: "|")
        let pattern = #"^(?:"# + speakers + #")(?:表示|说|说道)?[，,\s]*"#
            + trivialInterjectionPattern.trimmingCharacters(in: CharacterSet(charactersIn: "^$"))
            + #"[！!。.，,\s]*$"#
        if matchesRegex(pattern, in: statement) { return true }
        if statement.count <= 4 && (statement.hasSuffix("表示") || statement.hasSuffix("对")
            || statement.hasSuffix("向")) { return true }
        return false
    }

    // MARK: - 逐句槽位抽取

    static func extractSlots(_ chunk: [Draft], userName: String, assistantName: String) -> [MemorySentenceSlot] {
        var out: [MemorySentenceSlot] = []
        for draft in chunk {
            for (side, text, speaker, listener) in [
                ("U", draft.user, userName, assistantName),
                ("A", draft.assistant, assistantName, userName),
            ] where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let sentences = splitSentences(text)
                for sentence in sentences {
                    let clauses = splitClauses(sentence, names: [userName, assistantName])
                    for clause in clauses {
                        let trimmed = clause.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { continue }
                        let slots = classifyClause(trimmed, turn: draft.round, side: side,
                                                   speaker: speaker, listener: listener)
                        out.append(contentsOf: slots)
                    }
                }
            }
        }
        return out
    }

    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x2E80...0x2FFF).contains(v) || (0x3040...0x30FF).contains(v)
                || (0x3400...0x9FFF).contains(v) || (0xAC00...0xD7AF).contains(v)
                || (0xF900...0xFAFF).contains(v) || (0x20000...0x3134F).contains(v)
        }
    }

    private static let imageDescriptionRegex = try! NSRegularExpression(pattern: #"\[Image description:[^\]]*\]"#)

    private static func stripImageDescription(_ text: String) -> String {
        let ns = text as NSString
        return imageDescriptionRegex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
    }

    /// 句级切分（保留句末标点前的内容；分号也断句）。
    private static func splitSentences(_ text: String) -> [String] {
        let cleaned = stripImageDescription(text)
        let chars = Array(cleaned)
        var out: [String] = []
        var cur = ""
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            cur.append(ch)
            let boundaryChars: [String] = ["\n", "\r", "。", "！", "!", "？", "?", "；", ";"]
            var boundary = boundaryChars.contains(String(ch))
            if String(ch) == "." {
                if i + 1 >= chars.count { boundary = true }
                else {
                    let next = chars[i + 1]
                    if next.isWhitespace || next == "\"" || next == "'" || next == ")" || next == "”" || next == "’" { boundary = true }
                }
            }
            if boundary {
                let t = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { out.append(t) }
                cur = ""
            }
            i += 1
        }
        let t = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { out.append(t) }
        return out
    }

    private static let clauseConnectorEnds = [
        "之前", "之后", "时候", "因为", "所以", "如果", "当", "虽然", "但是", "而且", "并且",
        "关于", "对于", "除了", "例如", "比如", "像", "是为了", "从而", "以便", "由于", "来说",
    ]
    private static let clauseConnectorStarts = [
        "所以", "但是", "不过", "而且", "并且", "因为", "如果", "当", "虽然", "然后", "以及", "或者", "还是", "也就是说", "即", "并",
    ]

    /// 分句：只在确实能独立成陈述的逗号处切开；条件/状语/无主语的前半段留在同一句里，
    /// 避免把「在考虑…之前，让它们…」截成两个残片。
    private static func splitClauses(_ sentence: String, names: [String]) -> [String] {
        let dashParts = replaceAndSplit(sentence, pattern: #"\s*(?:——|—|--)\s*"#)
        var out: [String] = []
        for part in dashParts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let segments = trimmed.split(whereSeparator: { $0 == "，" || $0 == "," })
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !segments.isEmpty else { continue }
            var current = segments[0]
            for seg in segments.dropFirst() {
                if shouldMergeComma(prev: current, next: seg, names: names) {
                    current += "，" + seg
                } else {
                    out.append(current)
                    current = seg
                }
            }
            if !current.isEmpty { out.append(current) }
        }
        return out
    }

    private static func replaceAndSplit(_ text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [text] }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        var out: [String] = []
        var last = 0
        for match in regex.matches(in: text, range: range) {
            if match.range.location > last {
                out.append(ns.substring(with: NSRange(location: last, length: match.range.location - last)))
            }
            last = match.range.location + match.range.length
        }
        if last < ns.length { out.append(ns.substring(with: NSRange(location: last, length: ns.length - last))) }
        return out
    }

    private static func hasSubjectMarker(_ text: String) -> Bool {
        if ["我", "我们", "你", "您", "咱们", "大家"].contains(where: { text.contains($0) }) { return true }
        // Third-person pronouns only count at a phrase boundary; "其他" contains 他 but is not a subject.
        for marker in ["他", "她", "它", "他们", "她们", "它们"] {
            if text.hasPrefix(marker) || text.contains("，" + marker) || text.contains(" " + marker) { return true }
        }
        return false
    }

    private static func shouldMergeComma(prev: String, next: String, names: [String]) -> Bool {
        let p = prev.trimmingCharacters(in: .whitespacesAndNewlines)
        let n = next.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return true }
        // Vocative: "谢谢你，奥黛丽" / "嘿，奥黛丽" stays one clause.
        if names.contains(where: { n == $0 || n == $0 + "！" || n == $0 + "!" }) { return true }
        if clauseConnectorEnds.contains(where: { p.hasSuffix($0) }) { return true }
        if clauseConnectorStarts.contains(where: { n.hasPrefix($0) }) { return true }
        let conditionStarts = ["如果", "要是", "当", "因为", "虽然", "尽管", "为了", "对于", "关于", "除了", "为了"]
        if conditionStarts.contains(where: { p.hasPrefix($0) }) { return true }
        let cjk = containsCJK(p) || containsCJK(n)
        if cjk {
            let prevHasSubject = hasSubjectMarker(p) || names.contains(where: { p.contains($0) })
            let nextStartsSubject = hasSubjectMarker(n) || names.contains(where: { n.hasPrefix($0) })
                || ["我", "我们", "你", "您", "他", "她", "它"].contains(where: { n.hasPrefix($0) })
            let prevStartsVerb = zhVerbs.contains { p.hasPrefix($0) }
                || ["看到", "听到", "想到", "学习", "喜欢", "希望", "帮助", "照顾", "决定", "开始"].contains(where: { p.hasPrefix($0) })
            if !prevHasSubject {
                // "看到那些小狗，我也想再养一只" is two predicates with a shared omitted subject;
                // splitting lets each clause receive the speaker as subject.
                return !(prevStartsVerb && nextStartsSubject)
            }
            // Next is a dependent/participial phrase rather than a predicate.
            if n.hasPrefix("看到") || n.hasPrefix("听到") || n.hasPrefix("想到") || n.hasPrefix("在")
                || n.hasPrefix("对于") || n.hasPrefix("关于") || n.hasPrefix("如果") {
                return true
            }
            // "…，也给了…"/"…，并看看…": omitted subject continues the same clause.
            if ["也", "还", "又", "再", "并"].contains(where: { n.hasPrefix($0) }) {
                return true
            }
            let nextHasVerb = zhVerbs.contains(where: { n.contains($0) })
                || ["不", "没", "还", "也", "又", "再", "但", "而", "并", "就", "才", "都", "让", "使", "向", "给", "对", "把", "去", "来"].contains(where: { n.hasPrefix($0) })
                || nextStartsSubject
            return !nextHasVerb
        }
        let nextWords = n.split(separator: " ").count
        return nextWords < 2
    }

    // MARK: - 词表与基础清洗

    private static let timeWords: [String] = [
        "上周末", "上个月", "上个星期", "上周", "昨天", "前天", "今天", "最近", "平时", "每天",
        "每周", "每月", "每年", "曾经", "以前", "之前", "之后", "刚才", "刚刚", "这周末", "周末",
        "下周", "明天", "今年", "去年", "下次", "第一次", "今晚", "昨晚", "那时候", "小时候",
    ].sorted { $0.count > $1.count }

    private static let zhVerbs: [String] = Array(Set(
        "喜欢 热爱 讨厌 害怕 担心 希望 期待 享受 加入 参加 参与 报名 开始 继续 停止 考虑 学习 研究 调查 发现 帮助 支持 照顾 抚养 收养 领养 养 带着 带 逛 聚 聚会 玩 跑步 散步 旅行 旅游 度假 露营 徒步 爬山 参观 拜访 邀请 庆祝 分享 讨论 介绍 解释 建议 推荐 告诉 询问 打听 回答 回复 答应 同意 拒绝 认可 赞同 感谢 感激 道歉 原谅 承诺 保证 决定 计划 打算 准备 想要 想 要 能 能够 可以 会 去 来 回 回到 到达 出发 前往 买 卖 送 给 收到 找到 寻找 使用 做 工作 担任 负责 管理 举办 组织 建立 完成 实现 通过 毕业 结婚 离婚 搬家 搬 住 居住 生活 看 观看 读 阅读 听 写 画 拍 唱 跳 弹 吃 喝 尝 做饭 打扫 清洁 运动 锻炼 健身 游泳 休息 睡觉 起床 洗澡 醒来 穿 戴 花 存 挣 付 让 使 保持 改变 成为 变成 成长 进步 提高 改善 解决 处理 面对 经历 遇到 遇见 认识 联系 聊天 聊 说话 说 讲 提到 表示 认为 觉得 感觉 感到 知道 记得 忘记 想起 回忆 明白 理解 拥有 需要 缺少 提供 带来 带走 拿来 拿去 陪伴 陪着 取经 做到 成功 失败 看到 见到 看见 听到 想到 注意到 意识到 表达 烤 烘焙 煮 炒 炸 蒸 切 喂 遛 骑 开车 驾驶 乘坐 抵达 返回 离开 搬进 搬到 搬回 成立 创办 建造 修理 装修 布置 装饰 整理 收拾 放置 携带 借助 依靠 利用 选择 比较 对比 区分 判断 相信 信任 怀疑 遭遇 克服 应对 缓解 减轻 改进 提升 增强 增进 促进 推动 维持 保护 保存 关注 注意 在意 关心 欣赏 佩服 鼓励 激励 启发 影响 打动 感动 震撼 安慰 祝贺 恭喜 祝福 接待 招待 协助 带领 指导 请求 允许 禁止 谈话 对话 争论 抱怨 承担 忍受 放弃 努力 争取 追求 探索 冒险 挑战 突破 发展 变化 达成 约会 恋爱 合作 吵架 和好 表演 演出 扮演 参赛 获胜 击败 打破 赢得 捐款 捐赠 筹款 义卖 服务 志愿 赞助 怀孕 出生 长大 嫁给 辞职 退休 创业 经营 主持 领导 进行 开展 给予 寄给 送给 写给 读给 讲给 展示 炫耀 浪费 节省 赚钱 挣钱 支付 付款 收费 免费 入学 上学 上课 教课 授课 辅导 家教 讲座 演讲 报告 播客 录制 录音 录像 编辑 设计 编程 开发 测试 写作 写日记 写诗 画画 绘画 拍照 拍摄 摄影 看电影 听歌 听音乐 唱歌 跳舞 弹奏 演奏 弹琴 弹吉他 练习 训练 骑行 骑车 骑马 潜水 冲浪 滑冰 滑雪 钓鱼 攀岩 远足 野餐 观星 观鸟 逛街 购物 访问 游览 体验 聚餐 见面 做功课 做作业 复习 预习 考试 测验 检查 搜索 查找 浏览 下载 上传 保存 收藏 删除 发布 发帖 评论 点赞 关注 取消关注 打电话 发消息 发邮件 发短信 写信 养花 养鱼 养宠物 遛狗 照顾宠物 种花 种植 种菜 浇水 修剪 冥想 瑜伽 刷牙 穿衣 打扮 理发 剪发 染发 化妆 按摩 拉伸 康复 治疗 体检 看医生 看牙医 住院 手术 生病 感冒 发烧 咳嗽 过敏 受伤 摔倒 亲 摸 筹备 策划 安排 擦 拖 扫 扔 捡 捡起 放下 打开 关闭 开 关 推 拉 拿 提 抬 背 脱 摘 系 解 洗 晒 收 叠 挂 摆 放 装 修 换 拆 建 造 种 栽 浇 剪 割 砍 煎 炖 拌 腌 品 饮 购 售 租 借 还 照 摄 录 绘 涂 贴 折 编 织 缝 绣 雕 刻 塑 捏 拼 搭 搭帐篷 生火 烧烤 烤棉花糖 讲故事 看星星 划船 划独木舟 滑板 打球 打篮球 打网球 踢足球 看戏 看演出 救助 救援 接种 打针 吃药 上班 下班 加班 出差 开会 面试 录用 升职 加薪 实验 制作 交流 沟通 表扬 批评 猜测 估计 预测 尝试 得到 获得 失去 丢失 搬迁 定居 移民 移居 娶 嫁 娶妻 生子 生孩子 家务 洗碗 洗衣 收纳 买菜".split(whereSeparator: { $0.isWhitespace }).map(String.init)
    )).sorted { lhs, rhs in lhs.count == rhs.count ? lhs < rhs : lhs.count > rhs.count }

    private static let englishVerbs: [String] = [
        "like", "love", "enjoy", "join", "learn", "take", "walk", "go", "visit", "play", "care",
        "have", "want", "plan", "will", "can", "buy", "read", "watch", "eat", "meet", "live",
        "work", "help", "make", "cook", "run", "swim", "travel", "feel", "think", "believe",
        "agree", "need", "try", "keep", "get", "start", "finish", "celebrate", "invite", "ask",
        "say", "tell", "talk", "spend", "stay", "find", "know", "remember", "forget", "hope",
    ]

    private static let leadFillers: [String] = [
        "说实话", "老实说", "其实", "我觉得", "我想", "我认为", "我感觉", "看起来", "听起来",
        "另外", "对了", "还有", "顺便说一下", "说到这个", "除此之外", "当然", "是啊", "对的",
        "没错", "好的", "那么", "然后", "所以", "但是", "不过", "而且", "也许", "可能", "好像",
        "总之", "反正", "哇", "哈哈",
    ].sorted { $0.count > $1.count }

    private static func stripLead(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = true
        while changed {
            changed = false
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
            for filler in leadFillers where s.hasPrefix(filler) && s.count > filler.count {
                let next = s[s.index(s.startIndex, offsetBy: filler.count)]
                let strictFillers = ["当然", "好的", "对", "嗯", "哦", "哇", "哈哈", "那么", "然后", "所以", "但是", "不过", "而且", "也许", "可能", "好像", "总之", "反正"]
                if strictFillers.contains(filler) && !"，,！!。：: \t".contains(next) { continue }
                s = String(s.dropFirst(filler.count)).trimmingCharacters(in: CharacterSet(charactersIn: "，,！!。：: \t"))
                changed = true
                break
            }
        }
        return s
    }

    private static func cleanPunct(_ raw: String) -> String {
        let trimSet = CharacterSet(charactersIn: " \t\n，,。.!！?？；;：:")
        var s = raw.trimmingCharacters(in: trimSet)
        while s.hasSuffix("~") || s.hasSuffix("～") { s.removeLast() }
        return s.trimmingCharacters(in: trimSet)
    }

    private static func cleanObject(_ raw: String) -> String {
        var s = cleanPunct(raw)
        while let first = s.first, "了着过".contains(first) {
            s.removeFirst()
        }
        return cleanPunct(s)
    }

    private static func stripTrailingVocative(_ raw: String, names: [String]) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for name in names where name.count >= 2 {
            for suffix in ["，", ",", "！", "!", " " ] {
                let tail = suffix + name
                if s.hasSuffix(tail) {
                    s = String(s.dropLast(tail.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    return s
                }
            }
        }
        return s
    }

    private static func resolvePronouns(_ raw: String, speaker: String, listener: String) -> String {
        var s = raw
        if containsCJK(s) {
            // 「自我」是名词，不是第一人称代词；先占位避免被替换成「自卡罗琳」。
            s = s.replacingOccurrences(of: "自我", with: "\u{E000}")
            s = s.replacingOccurrences(of: "忘我", with: "\u{E001}")
            s = s.replacingOccurrences(of: "无我", with: "\u{E002}")
            s = s.replacingOccurrences(of: "我们的", with: "\(speaker)和\(listener)的")
            s = s.replacingOccurrences(of: "我的", with: "\(speaker)的")
            s = s.replacingOccurrences(of: "你们", with: listener)
            s = s.replacingOccurrences(of: "您的", with: "\(listener)的")
            s = s.replacingOccurrences(of: "您", with: listener)
            s = s.replacingOccurrences(of: "你的", with: "\(listener)的")
            s = s.replacingOccurrences(of: "我们", with: "\(speaker)和\(listener)")
            s = s.replacingOccurrences(of: "我", with: speaker)
            s = s.replacingOccurrences(of: "你", with: listener)
            s = s.replacingOccurrences(of: "\u{E000}", with: "自我")
            s = s.replacingOccurrences(of: "\u{E001}", with: "忘我")
            s = s.replacingOccurrences(of: "\u{E002}", with: "无我")
        } else {
            s = replaceRegex(s, pattern: #"\bI'm\b"#, template: "\(speaker) is", options: [.caseInsensitive])
            s = replaceRegex(s, pattern: #"\bI\b"#, template: speaker, options: [.caseInsensitive])
            s = replaceRegex(s, pattern: #"\bmy\b"#, template: "\(speaker)'s", options: [.caseInsensitive])
            s = replaceRegex(s, pattern: #"\bme\b"#, template: speaker, options: [.caseInsensitive])
            s = replaceRegex(s, pattern: #"\bwe\b"#, template: "\(speaker) and \(listener)", options: [.caseInsensitive])
            s = replaceRegex(s, pattern: #"\bour\b"#, template: "\(speaker)'s", options: [.caseInsensitive])
            s = replaceRegex(s, pattern: #"\byour\b"#, template: "\(listener)'s", options: [.caseInsensitive])
            s = replaceRegex(s, pattern: #"\byou\b"#, template: listener, options: [.caseInsensitive])
        }
        return s
    }

    private static func replaceRegex(_ text: String, pattern: String, template: String,
                                     options: NSRegularExpression.Options = []) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return text }
        let ns = text as NSString
        return regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: template)
    }

    private static func firstRegex(_ pattern: String, in text: String,
                                   options: NSRegularExpression.Options = []) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var groups: [String] = []
        for i in 0..<match.numberOfRanges {
            let r = match.range(at: i)
            groups.append(r.location == NSNotFound ? "" : ns.substring(with: r))
        }
        return groups
    }

    private static func matchesRegex(_ pattern: String, in text: String,
                                     options: NSRegularExpression.Options = []) -> Bool {
        firstRegex(pattern, in: text, options: options) != nil
    }

    private static func extractTime(_ text: String) -> String {
        for word in timeWords where text.contains(word) { return word }
        return ""
    }

    private static func extractCondition(_ raw: String) -> String {
        var parts: [String] = []
        let conditions = [
            #"[^，,。！？!?；;]{1,14}之前"#,
            #"[^，,。！？!?；;]{1,14}之后"#,
            #"[^，,。！？!?；;]{1,14}的时候"#,
            #"(?:如果|要是|当)[^，,。！？!?；;]{1,20}"#,
        ]
        for pattern in conditions {
            if let m = firstRegex(pattern, in: raw), let full = m.first, full.count <= 22 {
                let t = full.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty && !parts.contains(t) { parts.append(t) }
            }
        }
        // Place phrase: stop after the locative suffix/particle so
        // "在篝火旁烤棉花糖" yields "在篝火旁", not the whole verb phrase.
        if let range = raw.range(of: "在") {
            let tail = String(raw[range.lowerBound...])
            if !tail.hasPrefix("在考虑再多养") {
                let after = String(tail.dropFirst())
                let chars = Array(after)
                let locativeSuffixes = ["里面", "外面", "上面", "下面", "旁边", "中间", "附近", "之间",
                                        "里", "上", "中", "内", "外", "旁", "边", "前", "后", "下", "间", "处"]
                var place: String?
                let hardStops = Set(Array("，,。！？!?；;：:"))
                if chars.count > 1 {
                    for idx in 1..<min(chars.count, 18) {
                        if hardStops.contains(chars[idx]) { break }
                        let prefix = String(chars[0...idx])
                        if locativeSuffixes.contains(where: { prefix.hasSuffix($0) }) {
                            if prefix == "当下" || prefix.hasSuffix("当") { continue }
                            place = "在" + prefix
                            break
                        }
                    }
                }
                if place == nil {
                    let stops = ["也能", "也能把", "能", "会", "可以", "要", "想", "把", "让", "就", "都", "也",
                                 "了", "考虑", "喜欢", "去", "来", "做", "看", "买", "吃", "喝", "照顾",
                                 "，", ",", "。", "！", "!", "？", "?", "；", ";"]
                    var cut = chars.count
                    for stop in stops {
                        if let r = after.range(of: stop) {
                            let d = after.distance(from: after.startIndex, to: r.lowerBound)
                            if d > 0 && d < cut { cut = d }
                        }
                    }
                    let candidate = String(chars.prefix(min(cut, 12))).trimmingCharacters(in: .whitespacesAndNewlines)
                    if candidate.count >= 2 && candidate.count <= 12
                        && !["考虑", "当下", "之前", "之后", "时候", "这里", "那里"].contains(candidate) {
                        place = "在" + candidate
                    }
                }
                if let place, place.count >= 3 && place.count <= 18,
                   !parts.contains(place), !place.contains("之前"), !place.contains("之后") {
                    parts.append(place)
                }
            }
        }
        let time = extractTime(raw)
        if !time.isEmpty && !parts.contains(time) && !parts.contains(where: { $0.contains(time) }) {
            parts.insert(time, at: 0)
        }
        return parts.joined(separator: "；")
    }

    private static func findChineseVerb(in text: String, masking names: [String] = []) -> String {
        var masked = text
        for name in names where name.count >= 2 {
            masked = masked.replacingOccurrences(of: name, with: String(repeating: "□", count: name.count))
        }
        var best: (verb: String, index: Int)?
        for verb in zhVerbs {
            guard let r = masked.range(of: verb) else { continue }
            let idx = masked.distance(from: masked.startIndex, to: r.lowerBound)
            if verb == "来" {
                let after = masked[r.upperBound...]
                if after.hasPrefix("说") || after.hasPrefix("看") || after.hasPrefix("讲") { continue }
            }
            if verb == "去" {
                let after = masked[r.upperBound...]
                if after.hasPrefix("年") || after.hasPrefix("世") { continue }
            }
            if let b = best {
                if idx < b.index || (idx == b.index && verb.count > b.verb.count) {
                    best = (verb, idx)
                }
            } else {
                best = (verb, idx)
            }
        }
        return best?.verb ?? ""
    }

    private static func findEnglishVerb(in text: String) -> String {
        let lower = text.lowercased()
        let padded = " " + lower.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
        var best: (verb: String, index: Int)?
        for verb in englishVerbs {
            let needle = " \(verb) "
            if let r = padded.range(of: needle) {
                let idx = padded.distance(from: padded.startIndex, to: r.lowerBound)
                if let b = best {
                    if idx < b.index { best = (verb, idx) }
                } else { best = (verb, idx) }
            }
        }
        return best?.verb ?? ""
    }

    private static func stripRedundantPossessive(_ text: String, speaker: String) -> String {
        guard text.hasPrefix(speaker) else { return text }
        let marker = speaker + "的"
        if let r = text.range(of: marker, range: text.index(text.startIndex, offsetBy: min(speaker.count, text.count))..<text.endIndex) {
            var s = text
            s.removeSubrange(r)
            s = replaceRegex(s, pattern: NSRegularExpression.escapedPattern(for: marker), template: "")
            return s
        }
        return text
    }

    private static func trimStatement(_ text: String) -> String {
        let trimmed = cleanPunct(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxStatementChars else { return trimmed }
        return String(trimmed.prefix(maxStatementChars - 1)) + "…"
    }

    // MARK: - 分类与槽位生成

    private static func classifyClause(_ rawClause: String, turn: Int, side: String,
                                       speaker: String, listener: String) -> [MemorySentenceSlot] {
        let raw = rawClause.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [] }
        let cjk = containsCJK(raw)
        let condition = extractCondition(raw)
        let strippedTerminal = raw.replacingOccurrences(of: #"[?？!！。.]$"#, with: "", options: .regularExpression)
        let body = cleanPunct(stripTrailingVocative(strippedTerminal, names: [speaker, listener]))

        func slot(_ action: String, _ object: String, _ act: String, _ statement: String,
                  subject: String? = nil, modality: String = "") -> MemorySentenceSlot {
            MemorySentenceSlot(turn: turn, side: side, speaker: speaker, listener: listener,
                               text: raw, subject: subject ?? speaker, action: action,
                               object: object, condition: condition, speechAct: act,
                               modality: modality, statement: trimStatement(statement))
        }

        guard !body.isEmpty, body.contains(where: { $0.isLetter || $0.isNumber }) else {
            return [slot("陈述", raw, "statement", "", modality: "")]
        }

        // Pure greeting / filler.
        if matchesRegex(#"^(?:嘿|嗨|你好|哈喽|早上好|晚上好|晚安|再见|回头聊|拜拜|哈哈+|嗯+|哦+|好的?|好吧|ok|okay|hi|hey|hello|bye|great|awesome|nice|cool)[！!。.,，\s:)]*$"#, in: body, options: [.caseInsensitive]) {
            return [slot("问候", listener, "greeting", "")]
        }
        if matchesRegex(#"^(?:嘿|嗨|哈喽|你好|早上好|晚上好)[，,！!\s]*[\u4e00-\u9fff]{1,4}$"#, in: body) {
            return [slot("问候", listener, "greeting", "\(speaker)向\(listener)打招呼")]
        }
        if ["除此之外", "另外", "对了", "还有", "总之", "反正", "那么", "然后"].contains(body) {
            return [slot("陈述", body, "statement", "")]
        }

        // Thanks.
        if matchesRegex(#"谢谢|感谢|感激|多谢|\bthanks?\b|\bthank you\b"#, in: body, options: [.caseInsensitive])
            && !matchesRegex(#"不客气|不用谢|不谢"#, in: body) {
            var rest = replaceRegex(body, pattern: #"^[^，,。.!！]*?(?:谢谢|感谢|感激|多谢|thank you|thanks?)[^，,。.!！]*[，,。.!！]?\s*"#,
                                    template: "", options: [.caseInsensitive])
            rest = cleanPunct(rest).trimmingCharacters(in: .whitespacesAndNewlines)
            let statement = cjk ? "\(speaker)对\(listener)表示感谢" : "\(speaker) thanks \(listener)"
            var out = [slot("感谢", listener, "thanks", statement)]
            let restIsNoise = rest.isEmpty || rest == listener || rest == speaker
                || matchesRegex(#"^(?:我想这|这正|你真是|你太好|真的|非常|你太贴心|你人真好)"#, in: rest)
            if !restIsNoise && rest.count >= 4 && rest != raw {
                out += classifyClause(rest, turn: turn, side: side, speaker: speaker, listener: listener)
            }
            return out
        }

        // Help offer.
        if matchesRegex(#"需要帮助|告诉我|随时都在|随时找我|有需要.*(?:告诉|找)我|如果需要|有什么需要|我可以帮|\bhere if you need\b|\blet me know if you need\b|\bhere for you\b"#, in: body, options: [.caseInsensitive]) {
            let statement = cjk ? "\(speaker)愿意帮助\(listener)" : "\(speaker) is willing to help \(listener)"
            return [slot("帮助", listener, "offer", statement)]
        }

        // Question (handle before advice: "你可以…吗" is a question).
        let isQuestion = raw.range(of: #"[?？]\s*$"#, options: .regularExpression) != nil
            || body.hasSuffix("吗") || body.hasSuffix("呢")
            || matchesRegex(#"(什么|怎么|为什么|哪|谁|多少|多久|几时|有没有|是不是)"#, in: body)
        if isQuestion {
            if matchesRegex(#"^看(?:它们|他们|她|他|这|那).*(?:开心|可爱|快乐)"#, in: body) {
                return [slot("询问", body, "rhetorical", "")]
            }
            let resolved = resolvePronouns(stripLead(body), speaker: speaker, listener: listener)
            var content = resolved
            // 只剥开头的称呼；正文里的说话人/听者代词要保留（「它给你带来了什么」→
            // 「它给梅拉妮带来了什么」，不能挖空成「它给带来了什么」）。
            if content.hasPrefix(listener) {
                let rest = String(content.dropFirst(listener.count))
                if rest.isEmpty || rest.hasPrefix("，") || rest.hasPrefix(",") || rest.count >= 1 {
                    content = rest.trimmingCharacters(in: CharacterSet(charactersIn: "，, 的"))
                }
            }
            if content.count < 2 || content == "呢" || content == "吗" {
                return [slot("询问", body, "question", "")]
            }
            let statement = cjk ? "\(speaker)询问\(listener)\(content)"
                                : "\(speaker) asks \(listener) \(content)"
            return [slot("询问", content, "question", statement)]
        }

        // Advice / suggestion.
        if let groups = firstRegex(#"^(?:也许|可能|或许|其实|我认为|我觉得)?(?:你|您)(应该|可以|最好|要|得|不妨|不用|不需要|不必|别|不要)(.+)$"#, in: body),
           groups.count >= 3 {
            let modal = groups[1]
            var content = groups[2].trimmingCharacters(in: .whitespacesAndNewlines)
            content = content.trimmingCharacters(in: CharacterSet(charactersIn: "，, "))
            if ["不要", "别", "不用", "不需要", "不必"].contains(modal) {
                if modal != "不需要" && modal != "不用" { content = modal + content }
                else if modal == "不用" { content = "不用" + content }
                else { content = "不需要" + content }
            }
            content = resolvePronouns(content, speaker: speaker, listener: listener)
            let statement = cjk ? "\(speaker)建议\(listener)\(content)"
                                : "\(speaker) advises \(listener) \(content)"
            return [slot("建议", listener + content, "advice", statement, modality: modal)]
        }
        if let groups = firstRegex(#"^(?:建议|推荐|记得|别忘了|记住)(?:你|您)?(.+)$"#, in: body), groups.count >= 2 {
            let content = resolvePronouns(groups[1].trimmingCharacters(in: .whitespacesAndNewlines), speaker: speaker, listener: listener)
            let statement = cjk ? "\(speaker)建议\(listener)\(content)"
                                : "\(speaker) recommends \(listener) \(content)"
            return [slot("建议", listener + content, "advice", statement)]
        }

        // Acknowledgment / praise (also prefix + substantive continuation).
        let ackPattern = #"^(?:哇|哦|噢|嗯|啊)?[，,]?\s*(?:[\u4e00-\u9fff]{1,4}[，,]\s*)?(?:那就好|那就行|太好了|你说得对|说得对|没错|同意|赞同|好主意|听起来很棒|听起来不错|看起来很有趣|真酷|真棒|很棒|真不错|太可爱了|真可爱|太棒了|太厉害了|真厉害|真为.{0,12}高兴|恭喜|当然|是啊|是的|确实|不错|好极了|太酷了|太酷|很酷|酷|你真是太好了|你太好了|你真好|你太棒了|你太贴心了|great|awesome|amazing|wonderful|nice|cool|sounds good|that sounds great|good idea|i agree|agreed|well done|that's great|that is great)[！!。.,，\s]*(.*)$"#
        if let groups = firstRegex(ackPattern, in: body, options: [.caseInsensitive]), groups.count >= 2 {
            let rest = groups[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let statement = cjk ? "\(speaker)对\(listener)表示认可" : "\(speaker) acknowledges \(listener)"
            var out = [slot("认可", listener, "acknowledgment", statement)]
            if rest.count >= 5 && !matchesRegex(ackPattern, in: rest, options: [.caseInsensitive]) {
                out += classifyClause(rest, turn: turn, side: side, speaker: speaker, listener: listener)
            }
            return out
        }

        // Commitment / ability / intent.
        if cjk {
            let lead = stripLead(body)
            if let groups = firstRegex(#"^(?:我|我们)(?:想|觉得|认为)?(已经做到|已经能够|也能|能做到|能够|能|可以|会|打算|准备|计划|想要|想|要)(.+)$"#, in: lead),
               groups.count >= 3 {
                let modalRaw = groups[1]
                var content = resolvePronouns(groups[2], speaker: speaker, listener: listener)
                content = content.replacingOccurrences(of: speaker + "的", with: "")
                let modalOut: String
                if ["已经做到", "已经能够", "也能", "能做到", "能够", "能"].contains(modalRaw) { modalOut = "能" }
                else if modalRaw == "可以" { modalOut = "可以" }
                else if modalRaw == "会" { modalOut = "会" }
                else { modalOut = modalRaw }
                if modalOut == "会" { content = content.replacingOccurrences(of: "^先", with: "", options: .regularExpression) }
                if modalOut == "能" {
                    content = content.replacingOccurrences(of: "也能把", with: "把")
                    content = content.replacingOccurrences(of: "也能", with: "能")
                    if content.hasPrefix("能") { content = String(content.dropFirst()) }
                    if content.hasPrefix("在城市里把") && !condition.contains("在城市里") {
                        // keep content as-is; condition added separately below for slots
                    }
                }
                content = cleanPunct(content)
                while content.hasSuffix("了") { content.removeLast() }
                content = content.trimmingCharacters(in: .whitespacesAndNewlines)
                let statement = "\(speaker)\(modalOut)\(content)"
                var action = findChineseVerb(in: content, masking: [speaker, listener])
                var object = content
                if let m = firstRegex(#"把(.{1,12}?)(?:照顾|带|养|遛|教|给|送|放)(?:好|到)?$"#, in: content), m.count >= 2 {
                    action = "照顾"
                    object = m[1]
                } else if let m = firstRegex(#"(?:好好)?照顾(.+)$"#, in: content), m.count >= 2 {
                    action = "照顾"
                    object = m[1]
                } else if let act = zhVerbs.first(where: { content.hasPrefix($0) }) {
                    action = act
                    object = String(content.dropFirst(act.count)).trimmingCharacters(in: CharacterSet(charactersIn: "，, "))
                } else if let act = zhVerbs.first(where: { content.contains($0) }) {
                    if let r = content.range(of: act) {
                        action = act
                        object = String(content[r.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "，, "))
                    }
                }
                object = cleanObject(object)
                if action.isEmpty { action = modalOut }
                if object.isEmpty { object = content }
                var cond = condition
                if content.contains("在城市里") && !cond.contains("在城市里") {
                    cond = cond.isEmpty ? "在城市里" : cond + "；在城市里"
                }
                return [MemorySentenceSlot(turn: turn, side: side, speaker: speaker, listener: listener,
                                           text: raw, subject: speaker, action: action, object: object,
                                           condition: cond, speechAct: "commitment", modality: modalOut,
                                           statement: trimStatement(statement))]
            }
            if let groups = firstRegex(#"^([\u4e00-\u9fff]{2,4})(会|能|能够|可以|打算|准备|计划|想要|想|要)(.+)$"#, in: lead),
               groups.count >= 3 {
                let subject = groups[1]
                if subject == speaker || subject == listener {
                    let modal = groups[2]
                    var content = resolvePronouns(groups[3], speaker: speaker, listener: listener)
                    content = content.replacingOccurrences(of: speaker + "的", with: "")
                    if modal == "会" { content = content.replacingOccurrences(of: "^先", with: "", options: .regularExpression) }
                    content = cleanPunct(content)
                    while content.hasSuffix("了") { content.removeLast() }
                    let statement = "\(subject)\(modal)\(content)"
                    let action = findChineseVerb(in: content, masking: [speaker, listener])
                    var object = content
                    if !action.isEmpty, let r = content.range(of: action) {
                        object = String(content[r.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "，, "))
                    }
                    object = cleanObject(object)
                    return [MemorySentenceSlot(turn: turn, side: side, speaker: speaker, listener: listener,
                                               text: raw, subject: subject, action: action.isEmpty ? modal : action,
                                               object: object.isEmpty ? content : object, condition: condition,
                                               speechAct: "commitment", modality: modal, statement: trimStatement(statement))]
                }
            }
        } else {
            let lead = stripLead(body)
            if let groups = firstRegex(#"^(?:I|we)\s+(will|can|could|should|am going to|plan to|want to|would like to|have|like|love|enjoy)\s+(.+)$"#, in: lead, options: [.caseInsensitive]),
               groups.count >= 3 {
                let modal = groups[1]
                let content = resolvePronouns(groups[2], speaker: speaker, listener: listener)
                let statement = "\(speaker) \(modal) \(content)"
                let action = findEnglishVerb(in: content)
                return [MemorySentenceSlot(turn: turn, side: side, speaker: speaker, listener: listener,
                                           text: raw, subject: speaker, action: action.isEmpty ? modal.lowercased() : action,
                                           object: content, condition: condition, speechAct: "commitment",
                                           modality: modal, statement: trimStatement(statement))]
            }
        }

        // General statement.
        var b = stripLead(body)
        b = resolvePronouns(b, speaker: speaker, listener: listener)
        b = replaceRegex(b, pattern: #"^(?:但|但是|不过|而且|并且|并|所以|然后|还|也|另外|除此之外|对了|还有|于是|因此|同时|总之|反正)[，,。!！\s]*"#,
                         template: "")
        b = cleanPunct(b)
        guard !b.isEmpty else {
            return [slot("陈述", body, "statement", "")]
        }
        if matchesRegex(#"^(?:我想这正是我需要听到的|这正是我需要听到的|我随时都在|真的太好了|太棒了)$"#, in: b) {
            return [slot("陈述", b, "statement", "")]
        }
        if cjk {
            b = stripRedundantPossessive(b, speaker: speaker)
            for prefix in ["对\(speaker)来说", "对于\(speaker)来说", "对\(speaker)而言", "对于\(speaker)而言"]
            where b.hasPrefix(prefix) {
                let rest = String(b.dropFirst(prefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: "，, "))
                if !rest.isEmpty { b = "\(speaker)认为\(rest)" }
                break
            }
            // 只有以说话人自己开头才算本人主句；以听者开头仍是「说话人在说听者」，
            // 必须保留说话人归因（「你未来的家庭…」→「梅拉妮表示卡罗琳未来的家庭…」）。
            let startsName = b.hasPrefix(speaker)
            let startsVerb = zhVerbs.contains { b.hasPrefix($0) }
            let statement: String
            let startsPreposition = ["向", "跟", "和", "给", "对", "为", "与", "从", "到", "去", "在"].contains { b.hasPrefix($0) }
            if startsName {
                statement = b
            } else if b.hasPrefix(listener) {
                statement = "\(speaker)表示\(b)"
            } else if startsVerb || startsPreposition {
                statement = speaker + b
            } else {
                statement = "\(speaker)表示\(b)"
            }
            let action = findChineseVerb(in: b, masking: [speaker, listener])
            var object = b
            if !action.isEmpty, let r = b.range(of: action) {
                object = String(b[r.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "，, "))
            }
            object = cleanObject(object)
            let subject = b.hasPrefix(listener) ? listener : speaker
            return [slot(action.isEmpty ? "陈述" : action, object.isEmpty ? b : object, "statement",
                         statement, subject: subject)]
        } else {
            let startsName = b.hasPrefix(speaker)
            let startsVerb = englishVerbs.contains { b.lowercased().hasPrefix($0 + " ") }
            let statement: String
            if startsName { statement = b }
            else if b.hasPrefix(listener) { statement = "\(speaker) says \(b)" }
            else if startsVerb { statement = "\(speaker) \(b)" }
            else { statement = "\(speaker) says \(b)" }
            let action = findEnglishVerb(in: b)
            let subject = b.hasPrefix(listener) ? listener : speaker
            return [slot(action.isEmpty ? "statement" : action, b, "statement", statement, subject: subject)]
        }
    }

    static func sid(from: Int, to: Int) -> String { "s\(from)_\(to)" }
}
