import Foundation

/// 逐层摘要压缩：把「旧轮次」压成摘要行，使**长程 prompt 有界**。
///
/// 需求 §4.3「逐层摘要压缩」+ 验收 N4（≥100 轮后内存不无限增长）的落点。
///
/// ## 为什么是压缩而不是截断
///
/// 截断（只留最近 N 轮）能把 prompt 压小，但**第 1 轮说过的事就永远找不回来了**。
/// 压缩保的是「旧内容还在库里、问得回来」，代价是每轮只剩一行要点。
/// 所以本层与检索层是**配套**的：`preparePrompt` 的窗口只带最近几条摘要，
/// 更旧的摘要走 `MemoryRetriever` 的摘要召回通道——这就是「长程也有界且仍可问」。
///
/// ## 策略常量与它们撑起来的上界（验收台的上界就按这三个数推）
///
/// | 常量 | 值 | 撑起来的上界 |
/// |---|---|---|
/// | `windowRounds` | 8 | prompt 的「近窗口原文」部分：≤ 8 轮原文 |
/// | `chunkRounds` | 8 | 摘要行数 ≈ 轮数 / 8 —— 「行数与轮数同向但**不等于**轮数」 |
/// | `maxLineChars` | 96 | **摘要层每轮 ≤ 96 字符**；用户侧与助手侧都保留，单侧空时另一侧使用全部预算 |
///
/// 每轮 96 是含轮号和来源标记的**硬上限**，不是「平均」——否则上界就成了一句空话。
///
/// ## 纯函数
///
/// `compress` 不碰库、不读时钟（时间由调用方传 `at`）、不看别的状态：
/// 输入 = (到目前为止的全部轮次, 已有摘要)，输出 = 需要新增的摘要行。
/// 这样「关掉压缩」只是一个参数（`enabled = false`），对照组才可能真的同源。
struct MemorySummarizer {

    /// 最近这么多轮**保持原文**，不进摘要。
    static let windowRounds = 8
    /// 每这么多轮压成一条摘要。
    static let chunkRounds = 8
    /// 摘要里每一轮的**硬**字符上限，含轮号和两侧标记。
    static let maxLineChars = 96
    /// 一条摘要的字符上限：每轮上限加上轮间空格。
    static var maxCharsPerSummary: Int {
        chunkRounds * maxLineChars + max(0, chunkRounds - 1)
    }

    /// 一轮的原始文本（摘要的输入单位）。
    struct Draft {
        var round: Int
        var user: String
        var assistant: String
    }

    /// 「不压缩」这条对照**不在本类型里开关**：它在 `MemoryPolicy.summarize` 那一层关，
    /// 关掉就根本不调这个函数（旧轮次原样留在 `rounds` 表里）。
    /// 同一个函数里留一个 `if !enabled { 原样返回 }` 的分支，会让人以为不压缩也走这条路——
    /// 这条路上根本不存在「压了但不压」这种状态。
    var windowRounds: Int = MemorySummarizer.windowRounds
    var chunkRounds: Int = MemorySummarizer.chunkRounds
    var maxLineChars: Int = MemorySummarizer.maxLineChars

    /// 压出「还没被覆盖的、且已经退出近窗口的」那些轮次对应的摘要。
    /// 返回的是**新增**的行（调用方直接落库），已有区间不重算——避免摘要文本每轮漂移。
    func compress(_ rounds: [Draft], existing: [MemoryStore.Summary], at: String) -> [MemoryStore.Summary] {
        let last = rounds.map(\.round).max() ?? 0
        let cutoff = last - windowRounds                      // ≤ cutoff 的轮次才允许进摘要
        let coveredTo = existing.map(\.toTurn).max() ?? 0
        let pending = rounds.filter { $0.round > coveredTo && $0.round <= cutoff }
            .sorted { $0.round < $1.round }
        guard !pending.isEmpty else { return [] }

        // 只切**整块**：不足一块的余下轮次留给下一轮。否则每来一轮就重切一次，
        // 已落库那条摘要的文本会一直变，实测数字和「压缩比」都跟着抖。
        var out: [MemoryStore.Summary] = []
        var i = 0
        while i + chunkRounds <= pending.count {
            let chunk = Array(pending[i..<(i + chunkRounds)])
            guard let first = chunk.first, let lastInChunk = chunk.last else { break }
            out.append(MemoryStore.Summary(
                sid: Self.sid(from: first.round, to: lastInChunk.round), at: at,
                fromTurn: first.round, toTurn: lastInChunk.round,
                coversTurns: "\(first.round)-\(lastInChunk.round)",
                text: Self.digest(chunk, maxLineChars: maxLineChars)))
            i += chunkRounds
        }
        return out
    }

    // MARK: - 文本压缩

    /// 摘要正文：一块 = `chunkRounds` 个轮次片段，每片以轮号开头，实际存在的 U/A 两侧原文
    /// 各带自己的来源标记；同一轮两侧都在时助手段也带轮号（`21 U:… 21 A:…`），标记可无歧义解析。
    ///
    /// 两侧分别分配预算；某侧为空时，另一侧使用完整预算。以前只存用户侧且每轮硬截 24 字，
    /// 会让助手侧证据完全消失，并把长轮只留成前缀。这里仍是确定性摘录，不改写、不补写原文。
    static func digest(_ chunk: [Draft], maxLineChars: Int) -> String {
        chunk.map { digestLine($0, maxLineChars: maxLineChars) }.joined(separator: " ")
    }

    private static func digestLine(_ draft: Draft, maxLineChars: Int) -> String {
        let turn = "\(draft.round)"
        let user = draft.user.trimmingCharacters(in: .whitespacesAndNewlines)
        let assistant = draft.assistant.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasUser = !user.isEmpty
        let hasAssistant = !assistant.isEmpty
        let assistantLabel = hasAssistant ? (hasUser ? turn.count + 4 : 3) : 0
        let labels = (hasUser ? 3 : 0) + assistantLabel
        let available = max(0, maxLineChars - turn.count - labels)

        var userBudget = 0
        var assistantBudget = 0
        switch (hasUser, hasAssistant) {
        case (true, true):
            userBudget = available / 2
            assistantBudget = available - userBudget
            if user.count < userBudget {
                assistantBudget += userBudget - user.count
                userBudget = user.count
            }
            if assistant.count < assistantBudget {
                userBudget += assistantBudget - assistant.count
                assistantBudget = assistant.count
            }
        case (true, false): userBudget = available
        case (false, true): assistantBudget = available
        case (false, false): break
        }

        var line = turn
        if hasUser { line += " U:" + compact(user, budget: userBudget) }
        if hasAssistant {
            if hasUser {
                line += " \(turn) A:" + compact(assistant, budget: assistantBudget)
            } else {
                line += " A:" + compact(assistant, budget: assistantBudget)
            }
        }
        return line
    }

    /// 硬上限压缩：`≤ budget` 原样；超了就留头 + **数字串优先救回**
    /// （编号/日期/门牌是硬信息，被截掉就等于没记）。
    /// 无论如何返回值 `count ≤ budget` —— 上界判据就建立在这条不变量上。
    private static let compactStopWords: Set<String> = Set("a an and are as at be been being by can could did do does for from had has have he her hers him his how i if in into is it its just me might more most my of on or our ours she should so that the their them then there these they this those through to too up us very was we were what when where which who will with would you your yours about any".split(separator: " ").map(String.init))

    private static func compactContainsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x2E80...0x2FFF).contains(v) || (0x3040...0x30FF).contains(v)
                || (0x3400...0x9FFF).contains(v) || (0xAC00...0xD7AF).contains(v)
                || (0xF900...0xFAFF).contains(v) || (0x20000...0x3134F).contains(v)
        }
    }

    private static func compactSentences(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        let chars = Array(text)
        for (i, ch) in chars.enumerated() {
            current.append(ch)
            var boundary = ch == "\n" || ch == "\r"
            if ch == "." || ch == "!" || ch == "?" {
                if i + 1 >= chars.count {
                    boundary = true
                } else {
                    let next = chars[i + 1]
                    if next.isWhitespace || next == "\"" || next == "'" || next == ")" || next == "”" || next == "’" {
                        boundary = true
                    }
                }
            }
            if boundary {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
                current = ""
            }
        }
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { result.append(trimmed) }
        return result
    }

    private static func compactContentCount(_ sentence: String) -> Int {
        var count = 0
        var token = ""
        func flush() {
            defer { token.removeAll(keepingCapacity: true) }
            guard token.count >= 2 else { return }
            if !compactStopWords.contains(token.lowercased()) { count += 1 }
        }
        for ch in sentence {
            if let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1,
               (48...57).contains(scalar.value) || (65...90).contains(scalar.value) || (97...122).contains(scalar.value) {
                token.append(ch)
            } else {
                flush()
            }
        }
        flush()
        return count
    }

    private static func compactClip(_ t: String, budget: Int) -> String {
        let headCount = budget - 5
        let head = String(t.prefix(headCount))
        let tail = t.dropFirst(headCount)
        if let run = digitRun(in: tail) {
            let kept = String(run.prefix(budget - headCount - 1))
            return head + "…" + kept
        }
        return String(t.prefix(budget - 1)) + "…"
    }

    static func compact(_ s: String, budget: Int) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > budget, budget >= 6 else { return String(t.prefix(max(0, budget))) }
        if !compactContainsCJK(t) {
            let sentences = compactSentences(t)
            if sentences.count > 1 {
                var best = sentences[0]
                var bestScore = compactContentCount(best)
                for sentence in sentences.dropFirst() {
                    let score = compactContentCount(sentence)
                    if score >= bestScore {
                        best = sentence
                        bestScore = score
                    }
                }
                if bestScore > 0 {
                    if best.count <= budget { return best }
                    return compactClip(best, budget: budget)
                }
            }
        }
        return compactClip(t, budget: budget)
    }

    /// 第一段连续数字。
    static func digitRun<S: StringProtocol>(in s: S) -> String? {
        var run = ""
        for ch in s {
            if ch.isNumber {
                run.append(ch)
            } else if !run.isEmpty {
                return run
            }
        }
        return run.isEmpty ? nil : run
    }

    static func sid(from: Int, to: Int) -> String { "s\(from)_\(to)" }
}
