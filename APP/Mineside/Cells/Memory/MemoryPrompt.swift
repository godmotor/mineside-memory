import Foundation

/// 部署格式组装：`<记忆>` + `[检索结果]` + `[问题]`。
///
/// **唯一事实源**是 `DevelopTools/mineside-data-pipeline/selen_format.py:render_input`
/// （训练-部署-评测同构铁律）。本文件是该函数的 Swift 镜像，改动必须同步；
/// 仓库内有对拍测试（`DevelopTools/rag/swift_verify/`）逐字节比较两边输出。
enum MemoryPrompt {

    /// 与 selen_format.SYSTEM_PROMPT 逐字一致（含 `\n` 与标点）。
    static let systemPrompt: String = [
        "你是 Selen（塞伦），用户端侧设备里的陪伴助手。你亲切、话不多、记性好。",
        "用户跟你分享过很多关于他自己的信息，聊天时你要自然地记住并回应。",
        "当用户询问关于他自己的信息时，必须从对话中找出具体细节并明确回答，不要用陪伴话术回避。",
        "回答问题时简短直接，不要编造用户没说过的话。",
        "输出格式（必须遵守）：如果需要调用工具，先输出一行 <tool_call>{\"name\":\"工具名\",\"args\":{...}}</tool_call>，",
        "然后另起一行输出 <reply>对用户说的话</reply>；不需要工具时，只输出 <reply>对用户说的话</reply>。",
        "工具调用只能写在 <tool_call> 里，不能混进 <reply>。",
    ].joined()

    /// 无命中时的诚实负分支（一字不改，见 README §三）。
    static let emptyRetrieval = "（本轮无相关检索结果）"

    /// 时间版本冲突提示行（仅在检索段含 superseded 时追加）。
    static let temporalNote = "（记忆为历史记录，与用户当前说法冲突时以用户当前说法为准）"

    struct Round {
        var user: String
        var assistant: String
    }

    /// 渲染 `[检索结果]` 段的**内容**（不含表头）——与 `selen_format.render_input` 的 `retrieval` 参数同义。
    static func renderRetrievalContent(_ hits: [MemoryRetriever.Hit], tokenBudget: Int = 200) -> String {
        guard !hits.isEmpty else { return emptyRetrieval }
        var lines: [String] = []
        var used = 0
        var sawSuperseded = false
        for h in hits {
            let f = h.fact
            let line = "\(speaker(f))：\(f.slotLabel)——\(f.value)"
            if used + line.count + 1 > tokenBudget && !lines.isEmpty { break }
            used += line.count + 1
            lines.append(line)
            if f.status == "superseded" { sawSuperseded = true }
        }
        var body = lines.joined(separator: "\n")
        if sawSuperseded { body += "\n" + temporalNote }
        return body
    }

    /// 完整 `[检索结果]` 段（含表头，README §三 契约的对外形态）。
    static func renderRetrieval(_ hits: [MemoryRetriever.Hit], tokenBudget: Int = 200) -> String {
        "[检索结果]\n" + renderRetrievalContent(hits, tokenBudget: tokenBudget)
    }

    static func speaker(_ f: MemoryStore.Fact) -> String {
        switch f.entityType {
        case "selen": return "Selen"
        case "person", "pet": return String(f.entity.split(separator: ":").last ?? "")
        default: return "用户"
        }
    }

    /// 完整部署 prompt，与 `selen_format.render_input(..., system_style="im_start")` 逐字一致。
    static func renderInput(rounds: [Round], retrieval: String?,
                            question: String, systemStyle: String = "im_start") -> String {
        let roundsTxt = rounds.map { "用户：\($0.user)\n助手：\($0.assistant)\n" }.joined()
        let sysPart = systemStyle == "tags"
            ? "<system>\(systemPrompt)</system>"
            : "<|im_start|>system\n\(systemPrompt)<|im_end|>"
        let rag = retrieval ?? emptyRetrieval
        return sysPart + "\n<|im_start|>user\n<记忆>\n" + roundsTxt + "</记忆>\n\n"
            + "[检索结果]\n" + rag + "\n\n[问题]\n" + question + "<|im_end|>\n"
            + "<|im_start|>assistant\n"
    }

    /// 一步到位：检索 → 渲染段 → 组装 prompt。
    static func buildPrompt(rounds: [Round], question: String,
                            hits: [MemoryRetriever.Hit], tokenBudget: Int = 200) -> String {
        renderInput(rounds: rounds,
                    retrieval: renderRetrievalContent(hits, tokenBudget: tokenBudget),
                    question: question)
    }

    // MARK: - 分层记忆（摘要（旧）+ 近窗口原文）

    /// `<记忆>` 块的**正文**：较旧轮次的完整原文 episode 在前，近窗口原文在后。
    /// 结构化摘要只进检索索引，永不渲染。
    static func renderMemoryBlock(summaries: [MemoryStore.Summary], rounds: [Round]) -> String {
        let roundsTxt = rounds.map { "用户：\($0.user)\n助手：\($0.assistant)\n" }.joined()
        guard !summaries.isEmpty else { return roundsTxt }
        let lines = summaries.map { summary -> String in
            let body = episodeRenderText(summary.rawEpisodeText,
                                         userName: summary.userName,
                                         assistantName: summary.assistantName)
            return "[第\(summary.coversTurns)轮]\n" + body
        }.joined(separator: "\n")
        return "<原文>\n" + lines + "\n</原文>\n" + roundsTxt
    }

    /// 原文 episode 渲染：只把内部 `turn U:/turn A:` 标记换成真实说话人名字，
    /// 保留每一轮完整原文；绝不截断、不压缩、不换成结构化摘要。
    static func episodeRenderText(_ text: String, userName: String, assistantName: String) -> String {
        let pattern = #"(?:(?<=\s)|^)(\d+)\s+([UA]):"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        // Only accept a monotonically valid turn sequence; lookalikes in message bodies
        // (e.g. "3 U: turns") stay untouched as part of the original text.
        var accepted: [(match: NSTextCheckingResult, turn: Int, side: String)] = []
        var lastTurn: Int?
        var lastSide = ""
        let leading = ns.substring(to: matches[0].range.location)
        let firstAtBoundary = leading.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        for (idx, match) in matches.enumerated() {
            guard match.numberOfRanges >= 3 else { continue }
            let turnText = ns.substring(with: match.range(at: 1))
            let side = ns.substring(with: match.range(at: 2))
            guard let turn = Int(turnText) else { continue }
            if accepted.isEmpty {
                guard idx == 0, firstAtBoundary else { continue }
                accepted.append((match, turn, side))
                lastTurn = turn
                lastSide = side
                continue
            }
            let next = turn == lastTurn! + 1
            let sameTurnAssistant = side == "A" && lastSide == "U" && turn == lastTurn!
            if next || sameTurnAssistant {
                accepted.append((match, turn, side))
                lastTurn = turn
                lastSide = side
            }
        }
        guard let first = accepted.first else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        var lines: [String] = []
        let uName = userName.isEmpty ? "用户" : userName
        let aName = assistantName.isEmpty ? "助手" : assistantName
        for (i, item) in accepted.enumerated() {
            let match = item.match
            let start = match.range.location + match.range.length
            let end = i + 1 < accepted.count ? accepted[i + 1].match.range.location : ns.length
            let rawBody = ns.substring(with: NSRange(location: start, length: max(0, end - start)))
            let body = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = item.side == "U" ? uName : aName
            lines.append("\(item.turn) \(name)：\(body)")
        }
        // Preserve any leading text before the first marker (normally empty).
        _ = first
        return lines.joined(separator: "\n")
    }

    /// 分层 prompt 的**两段切分**：`prefix` = `system 骨架 + 会话历史`，`tail` = 尾部动态区。
    ///
    /// 为什么要把它单独拎出来（而不是在 `renderLayeredInput` 里现拼）：
    /// spec §2 的硬约束是「状态块插在历史之后、尾部指令区之前」，而验收要断的
    /// **前缀 hash 不变**——那条判据的分子就是这里的 `prefix`。把边界写成两个具名量，
    /// 「前缀到哪为止」就只有一个定义；在两个函数里各拼一次，迟早会漂成两个边界
    /// （本仓已有形态：两个口径给出两个答案）。
    ///
    /// 切点在 `</记忆>\n` **之后**、`\n[检索结果]` **之前**——即 KV cache 能看到的那一段。
    static func layeredPromptParts(summaries: [MemoryStore.Summary], rounds: [Round],
                                   retrieval: String?, question: String,
                                   systemStyle: String = "im_start") -> (prefix: String, tail: String) {
        let sysPart = systemStyle == "tags"
            ? "<system>\(systemPrompt)</system>"
            : "<|im_start|>system\n\(systemPrompt)<|im_end|>"
        let rag = retrieval ?? emptyRetrieval
        let prefix = sysPart + "\n<|im_start|>user\n<记忆>\n"
            + renderMemoryBlock(summaries: summaries, rounds: rounds) + "</记忆>\n"
        let tail = "\n[检索结果]\n" + rag + "\n\n[问题]\n" + question + "<|im_end|>\n"
            + "<|im_start|>assistant\n"
        return (prefix, tail)
    }

    /// 分层记忆版的完整 prompt。除 `<记忆>` 块正文外，其余逐字同 `renderInput`。
    ///
    /// `stateBlock` 非 nil 时插在 `prefix` 与 `tail` **之间**（历史之后、`[检索结果]` 之前）：
    /// 它不落在 `prefix` 里，于是状态块每轮变而前缀 hash 恒定（spec §2 约束 2）。
    /// **默认 nil ⇒ 输出与接入状态块之前逐字节一致**——这不是"我保证"，是
    /// `scripts/state-block/check-integration.sh` 拿改动前的 golden 文本对拍的那条判据。
    ///
    /// `stateBlock` 传的是**已渲染好的串**（`[STATE_BLOCK]…[/STATE_BLOCK]`），不是状态块对象：
    /// 渲染（键序 / null / 预算裁剪 / 回退）是 `StateBlockRenderer` 的唯一职责，
    /// 这一层不碰，也就不会长出第二份序列化实现。
    static func renderLayeredInput(summaries: [MemoryStore.Summary], rounds: [Round],
                                   retrieval: String?, question: String,
                                   systemStyle: String = "im_start",
                                   stateBlock: String? = nil) -> String {
        let (prefix, tail) = layeredPromptParts(summaries: summaries, rounds: rounds,
                                                retrieval: retrieval, question: question,
                                                systemStyle: systemStyle)
        guard let stateBlock, !stateBlock.isEmpty else { return prefix + tail }
        return prefix + "\n" + stateBlock + "\n" + tail
    }

    /// 跨层 `[检索结果]` 正文：事实（原有口径）→ 经历 → 原文 episode，各段**各自**有预算。
    /// 原文 episode 只按整条候选/整句原文打包，不截断任何消息；预算常量沿用每段最宽的打包上限。
    static let defaultEpisodeBudget = 12 * MemorySummarizer.maxCharsPerSummary + 192
    static let defaultSummaryBudget = defaultEpisodeBudget

    private static let temporalQueryCues = ["什么时候", "何时", "几号", "哪天", "哪一天", "几月", "哪年",
                                            "哪一年", "多久", "几时", "日期", "周几", "星期几", "哪一天"]
    private static let explicitDateQuery = try! NSRegularExpression(
        pattern: #"(?<!\d)(?:\d{4}\s*年\s*\d{1,2}\s*月\s*\d{1,2}\s*[日号]|\d{4}\s*[-/.]\s*\d{1,2}\s*[-/.]\s*\d{1,2})"#)
    private static func isTemporalQuery(_ query: String) -> Bool {
        if temporalQueryCues.contains(where: { query.contains($0) }) { return true }
        let ns = query as NSString
        return explicitDateQuery.firstMatch(in: query, options: [],
                                            range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static func promptContainsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x2E80...0x2FFF).contains(v) || (0x3040...0x30FF).contains(v)
                || (0x3100...0x312F).contains(v) || (0x3130...0x318F).contains(v)
                || (0x3400...0x9FFF).contains(v) || (0xAC00...0xD7AF).contains(v)
                || (0xF900...0xFAFF).contains(v) || (0x20000...0x3134F).contains(v)
        }
    }

    private static let summaryCompressStopWords: Set<String> = Set("a an and are as at be been being by can could did do does for from had has have he her hers him his how i if in into is it its just me might more most my of on or our ours she should so that the their them then there these they this those through to too up us very was we were what when where which who will with would you your yours about any also really actually just basically definitely pretty quite simply maybe perhaps probably possibly well okay ok yeah yes sure oh wow hey thanks thank please great awesome nice cool good lot lots way bit kind sort thing things stuff get got getting go going went come came make made take took see seen look looking think thinking know guess feel feeling want wanted need needed let lets say said tell told ask asked talk talked chat help helping try trying use used using find found start started keep kept give gave put don does didn isn aren wasn weren won couldn wouldn shouldn haven hasn ve ll re above after again against all am because before below between both but doing down during each few further having here herself himself itself myself now off once only other out over own same some such than themselves under until while yourself yourselves many much total number amount different type types kind kinds previous previously currently initially mentioned remind wondering conversation conversations exactly actually really simply please thanks thank sorry curious wonder think thinking thought know guess okay ok yeah ask asked say said talk talked discuss discussed mention mentions explain explained reminded describe described share shared why whom whose consider provide create organize identify mak tak giv com writ sinc includ offer check recommend recommendation onlin focus tip add featur exampl explor still however follow inform always back best area websit suggest track especial able around stay heard lately recently free overall small design personal often change media important even mean already better allow known right next specif idea set doe ther thes thos wher quit mayb perhap pleas awesom doe abov becaus befor dur hav themselv whil yourselv pleas describ describ shar shar whos provid creat organiz alway chang".split(separator: " ").map(String.init))

    private static func summaryCompressStem(_ word: String) -> String {
        var s = word
        if s.count <= 3 { return s }
        func collapse(_ value: String) -> String {
            let a = Array(value)
            guard a.count >= 2, a[a.count - 1] == a[a.count - 2] else { return value }
            let last = a[a.count - 1]
            if last == "l" || last == "s" || last == "z" { return value }
            return String(value.dropLast())
        }
        if s.hasSuffix("ies") && s.count > 4 {
            s = String(s.dropLast(3)) + "y"
        } else if s.hasSuffix("ing") && s.count > 5 {
            s = collapse(String(s.dropLast(3)))
        } else if s.hasSuffix("ed") && s.count > 4 {
            s = collapse(String(s.dropLast(2)))
        } else if s.count > 4 && (s.hasSuffix("ches") || s.hasSuffix("shes") || s.hasSuffix("sses") || s.hasSuffix("xes") || s.hasSuffix("zes")) {
            s = String(s.dropLast(2))
        } else if s.hasSuffix("s") && !s.hasSuffix("ss") && !s.hasSuffix("us") && !s.hasSuffix("is") && s.count > 3 {
            s = String(s.dropLast())
        }
        if s.hasSuffix("e") && s.count > 4 && !s.hasSuffix("ee") { s = String(s.dropLast()) }
        return s
    }

    private static func summaryCompressEnglish(_ text: String) -> String {
        guard !text.isEmpty, !promptContainsCJK(text) else { return text }
        var out: [String] = []
        var seen = Set<String>()
        var token = ""
        func flush() {
            guard !token.isEmpty else { return }
            let lower = token.lowercased()
            if true {
                let key = true ? summaryCompressStem(lower) : lower
                if !summaryCompressStopWords.contains(lower) && !summaryCompressStopWords.contains(key) {
                    let hasDigit = token.unicodeScalars.contains { $0.value >= 48 && $0.value <= 57 }
                    if (token.count > 1 || hasDigit) && !(true && seen.contains(key)) {
                        out.append(true ? key : token)
                        if true { seen.insert(key) }
                    }
                }
            } else if !summaryCompressStopWords.contains(lower) {
                var accepted = true
                if true && seen.contains(lower) { accepted = false }
                if accepted {
                    let hasDigit = token.unicodeScalars.contains { $0.value >= 48 && $0.value <= 57 }
                    if token.count > 1 || hasDigit {
                        out.append(true ? summaryCompressStem(lower) : token)
                        if true { seen.insert(lower) }
                    }
                }
            }
            token.removeAll(keepingCapacity: true)
        }
        for ch in text {
            if ch.isLetter || ch.isNumber {
                token.append(ch)
            } else {
                flush()
            }
        }
        flush()
        return out.joined(separator: " ")
    }

    static func renderContextContent(_ hits: [MemoryRetriever.ContextHit], tokenBudget: Int = 200,
                                     eventBudget: Int = 800,
                                     summaryBudget: Int = MemoryPrompt.defaultEpisodeBudget,
                                     question: String? = nil,
                                     compressEnglish: Bool = false) -> String {
        renderContextContentWithStats(hits, tokenBudget: tokenBudget, eventBudget: eventBudget,
                                      summaryBudget: summaryBudget, question: question,
                                      compressEnglish: compressEnglish).text
    }

    /// 从 `index` 起解析 `"<轮号> <U|A>:"` 标记；轮号只接受 ASCII 数字，冒号只接受半角。
    private static func summaryMarker(in text: String, at index: String.Index)
        -> (turn: Int, side: Swift.Character, end: String.Index)? {
        var cursor = index
        var digits = ""
        while cursor < text.endIndex {
            let ch = text[cursor]
            guard ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first,
                  scalar.value >= 48, scalar.value <= 57 else { break }
            digits.append(ch)
            cursor = text.index(after: cursor)
        }
        guard !digits.isEmpty, let turn = Int(digits),
              cursor < text.endIndex, text[cursor] == " " else { return nil }
        cursor = text.index(after: cursor)
        guard cursor < text.endIndex, text[cursor] == "U" || text[cursor] == "A" else { return nil }
        let side = text[cursor]
        cursor = text.index(after: cursor)
        guard cursor < text.endIndex, text[cursor] == ":" else { return nil }
        return (turn: turn, side: side, end: text.index(after: cursor))
    }

    /// 摘要正文在库里带结构标记（`73 U:… 74 A:…`、`21 U:… 21 A:…`）；写 prompt 时按
    /// 摘要生成格式剥掉标记，保留正文与标签。只删除符合轮次递进（下一轮，或同一轮
    /// U 后的 A）且位于空格边界的标记，避免误删正文里的 `3 U:`、`Chapter 12 A:` 等。
    /// 旧版未编号的 ` A:` 与不连续轮次后的标记保留原样，宁可少省字也不误删正文。
    /// 这里省略了轮号与 U/A 说话人标签，是为在固定摘要预算内多装证据；库内原文、
    /// `<记忆>` 块与角色对齐仍保留原始说话人标记。
    private static func summaryRenderText(_ text: String) -> String {
        guard let first = summaryMarker(in: text, at: text.startIndex) else { return text }
        var output = ""
        var contentStart = first.end
        var cursor = first.end
        var lastTurn = first.turn
        var lastSide = first.side
        while cursor < text.endIndex {
            let ch = text[cursor]
            if ch == " " {
                let markerStart = text.index(after: cursor)
                if let marker = summaryMarker(in: text, at: markerStart) {
                    let isAssistantOfSameTurn = lastSide == "U" && marker.side == "A"
                        && marker.turn == lastTurn
                    let isNextTurn = marker.turn == lastTurn + 1
                    if isAssistantOfSameTurn || isNextTurn {
                        output += text[contentStart..<markerStart]
                        contentStart = marker.end
                        lastTurn = marker.turn
                        lastSide = marker.side
                        cursor = marker.end
                        continue
                    }
                }
            }
            cursor = text.index(after: cursor)
        }
        output += text[contentStart..<text.endIndex]
        return output
    }

    /// 与 `renderContextContent` **逐字节同一份实现**，只是顺手把「真渲染出来了几行」带出来。
    ///
    /// 为什么要分开这个入口：`prompt.facts` 要的是**段里真有的事实条数**，不是"传进来的
    /// fact hit 数"——预算裁剪会砍掉一部分（`if factUsed + … > tokenBudget && factUsed > 0 { continue }`）。
    /// 在别处重算一遍预算就是把同一段逻辑抄第二份，迟早漂移。
    static func renderContextContentWithStats(_ hits: [MemoryRetriever.ContextHit],
                                              tokenBudget: Int = 200,
                                              eventBudget: Int = 800,
                                              summaryBudget: Int = MemoryPrompt.defaultEpisodeBudget,
                                              question: String? = nil,
                                              compressEnglish: Bool = false)
        -> (text: String, factLines: Int, eventLines: Int, memorySummaryLines: Int) {
        guard !hits.isEmpty else { return (emptyRetrieval, 0, 0, 0) }
        let omitEventAt = question.map { !Self.isTemporalQuery($0) } ?? false
        var lines: [String] = []
        var factUsed = 0
        var eventUsed = 0
        var summaryUsed = 0
        var factLines = 0
        var eventLines = 0
        var summaryLines = 0
        var sawSuperseded = false
        // 先按「排名权重/字符成本」挑出预算内能装的摘要子集，再按原排名顺序输出；
        // 避免长摘要卡住剩余预算时整段低排名却更短的证据被一起挤掉。
        let summarySlots = hits.enumerated().compactMap { index, hit -> (index: Int, line: String, cost: Int)? in
            guard hit.kind == .episode else { return nil }
            let rawBody = hit.selectedText ?? Self.episodeRenderText(hit.text, userName: hit.userName,
                                                                     assistantName: hit.assistantName)
            let line = "（原文）\(hit.label) \(rawBody)"
            return (index, line, line.count + 1)
        }
        var selectedSummaryLines: [Int: String] = [:]
        if !summarySlots.isEmpty {
            let ranked = summarySlots.enumerated().map { rank, slot -> (index: Int, line: String, cost: Int, density: Double) in
                let weight = 1.0 / pow(Double(rank + 1), 1.1)
                return (slot.index, slot.line, slot.cost, weight / Double(max(slot.cost, 1)))
            }.sorted { lhs, rhs in
                if lhs.density != rhs.density { return lhs.density > rhs.density }
                return lhs.index < rhs.index
            }
            var packed = 0
            for item in ranked where packed + item.cost <= summaryBudget || packed == 0 {
                packed += item.cost
                selectedSummaryLines[item.index] = item.line
            }
        }
        for (hitIndex, h) in hits.enumerated() {
            if h.superseded { sawSuperseded = true }
            switch h.kind {
            case .fact:
                let line = h.text
                if factUsed + line.count + 1 > tokenBudget && factUsed > 0 { continue }
                factUsed += line.count + 1
                lines.append(line)
                factLines += 1
            case .event:
                let line = omitEventAt ? "（经历）\(h.text)" : "（经历）\(h.at ?? "") \(h.text)"
                if eventUsed + line.count + 1 > eventBudget && eventUsed > 0 { continue }
                eventUsed += line.count + 1
                lines.append(line)
                eventLines += 1
            case .episode:
                guard let line = selectedSummaryLines[hitIndex] else { continue }
                if summaryUsed + line.count + 1 > summaryBudget && summaryUsed > 0 { continue }
                summaryUsed += line.count + 1
                lines.append(line)
                summaryLines += 1
            }
        }
        var body = lines.joined(separator: "\n")
        if sawSuperseded { body += "\n" + temporalNote }
        return (body, factLines, eventLines, summaryLines)
    }

    /// 一步到位（跨层版）：检索 → 渲染 → 组装分层记忆 prompt。
    ///
    /// `trace` 非 nil 时把 `prompt` 段的五个数写进去（`chars` / `memoryChars` /
    /// `facts` / `summaryLines` / `estTokens`）。**组装逻辑一个字没改**——
    /// 两处额外的测量（`memoryChars` 用同一对参数再渲染一次 `<记忆>` 块）都只读不写，
    /// 拼出来的字符串与不传 trace 时逐字节相同。
    ///
    /// `stateBlock` 是**已渲染好**的状态块串（见 `renderLayeredInput` 的同名参数）。
    /// 默认 nil ⇒ 与接入前逐字节一致。
    static func buildLayeredPrompt(summaries: [MemoryStore.Summary], rounds: [Round], question: String,
                                   hits: [MemoryRetriever.ContextHit],
                                   tokenBudget: Int = 200,
                                   trace: MemoryTraceReporter? = nil,
                                   stateBlock: String? = nil) -> String {
        let rendered = renderContextContentWithStats(
            hits, tokenBudget: tokenBudget,
            question: question,
            compressEnglish: !question.isEmpty && !Self.promptContainsCJK(question))
        let prompt = renderLayeredInput(summaries: summaries, rounds: rounds,
                                        retrieval: rendered.text, question: question,
                                        stateBlock: stateBlock)
        if let trace {
            trace.recordPrompt(
                chars: prompt.count,
                // 把**真 prompt** 传下去估 token。不能只传长度让它自己造个等长串：
                // 估算器对 CJK 与非 CJK 的算法不同（见 `MemoryTrace.estimateTokens`），
                // 传送一个 `String(repeating:)` 就等于当成全 ASCII 算，中文 prompt 会差 3 倍。
                text: prompt,
                memoryChars: renderMemoryBlock(summaries: summaries, rounds: rounds).count,
                // 段里**真渲染出来**的事实行数（预算裁剪之后），不是传进来的 hit 数
                facts: rendered.factLines,
                // `[检索结果]` 里**真渲染出来**的摘要行数，不是传进来的条数——
                // 调用方传了 N 条、渲染出来 M 行会在这里分开；`<记忆>` 块的摘要行另算。
                summaryLines: rendered.memorySummaryLines)
        }
        return prompt
    }
}
