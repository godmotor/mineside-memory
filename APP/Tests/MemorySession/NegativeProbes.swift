import Foundation

/// N3「诚实负分支在真实场景里真的会触发」的探针集与判据（O-17）。
///
/// O-17 指出的三件事，这里逐条对上：
///   1. **打生产那条路**：断的是 `retrieveContext`（事实+事件+摘要）与 `preparePrompt`
///      组装出来的 **`[检索结果]` 段**——不是事实层的 `retrieve`。
///      检索段是唯一可能「喂库外内容」的地方：`<记忆>` 块装的是用户自己近几轮的原话与摘要，
///      它出现在 prompt 里是**应该**的（那就是「记得」），不算编造。
///   2. **硬负例**：与库内内容**共享词**但库内没这条——「同属性、同客体、不同槽位」
///      （库里有「最喜欢的水果=柚子」「最讨厌的蔬菜=苦瓜」，问「最讨厌的**水果**」）。
///      易负例（与库完全不搭边的题）3-gram BM25 必然空手，拿它当唯一判据等于没测。
///   3. **反向对照**：同一批库里**确实有答案**的题必须能召回——
///      证明那个「0」不是把整条检索路弄坏了（与 §9「抽取器空转」那对正反例同形）。
///
/// 语料**直接种进库里**（`store.upsert` / `upsertEvent` / `upsertRound`），不经过最近几轮对话——
/// 这样 `<记忆>` 窗口是空的（或只装得下探针自己那一轮），
/// 「检索段有没有喂库外内容」这件事才没有别的解释。
enum NegativeProbes {

    /// 库内内容的**特征词**：探针要断的是「这些词有没有出现在问题的检索段里」。
    static let libraryTokens = ["柚子", "苦瓜", "巷口", "旧书店", "画册", "4721"]

    /// 期望形态。只有「整条都空」跟「只能出现点名那个槽位」两种，
    /// 别的形状在这个探针集里没有意义。
    enum Expect {
        /// 库外话题 → 检索段必须是诚实负分支。
        case empty
        /// 题面点名了一个**库里确实有**的槽位 → 只许这个槽位的事实出现，且不许有经历/摘要。
        /// （问「什么时候买的」时，把「最喜欢的水果=柚子」喂回去是**对的**——
        ///  「没说时间」这句话该由模型说，不是由检索器替它编。）
        case slotOnly(sid: String, token: String)
        /// 库内话题 → 必须有内容。
        case anyContent
    }

    struct Probe {
        var query: String
        /// 硬负例 = 与库内共享词但库内没这条（同属性/同客体、不同槽位）。
        var hard: Bool = false
        /// 命中 `MemoryRetriever.eventIntentCues`（旧实现下会触发时间路兜底）。
        var intent: Bool = false
        var expect: Expect = .empty
    }

    /// 库外探针集：17 条（≥6 的要求），其中 11 条硬负例、4 条命中经历意图线索。
    static let negatives: [Probe] = [
        // —— 硬负例：与库内共享「属性词 / 客体词」，但库里没有这个槽位 ——
        Probe(query: "我最讨厌的水果是什么", hard: true),          // 有「最讨厌」（蔬菜）、有「水果」（柚子）
        Probe(query: "我最喜欢的蔬菜是什么", hard: true),          // 有「最喜欢」（水果）、有「蔬菜」（苦瓜）
        Probe(query: "我最讨厌的饮料是什么", hard: true),          // 有「最讨厌」，客体换了
        Probe(query: "我常去的书店是哪家", hard: true),            // 有「常去」（咖啡馆）、有「书店」（在事件里）
        Probe(query: "你喜欢的水果是什么", hard: true),            // 弱请求，库里有「最喜欢的水果」（同客体更强槽位）
        Probe(query: "我最喜欢的咖啡馆是哪家", hard: true),        // 最值请求，库里有「常去的咖啡馆」（同客体习惯槽位）
        // 详情句式（哪些/口味/吗）同样不能绕过「无精确事实 + 相邻槽位冲突」的拦截。
        Probe(query: "我最讨厌的水果有哪些？", hard: true),
        Probe(query: "我最讨厌的水果是什么口味？", hard: true),
        Probe(query: "我最讨厌的水果是柚子吗？", hard: true),
        // 非偏好槽位的「同属性、不同客体」也不能借详情句式顶包。
        Probe(query: "我常去的书店是哪位开的？", hard: true),
        // —— 命中经历意图线索（什么时候 / 下次 / 那次）——
        Probe(query: "我搬家是什么时候", intent: true),
        Probe(query: "我上次搬家是什么时候", intent: true),
        Probe(query: "我们那次去滑雪是什么时候", intent: true),
        // 同一条兼有两种味道：点名了库里存在的槽位 + 命中经历意图。
        // 期望不是「全空」而是「只许那个槽位出现、且不带经历」——这条是**语义边界**的探针。
        Probe(query: "我最喜欢的水果是什么时候买的", hard: true, intent: true,
              expect: .slotOnly(sid: "like_most.fruit@base", token: "柚子")),
        // 带「吗」的直接槽位确认已由精确事实回答，不应再夹带其他槽位的摘要叙事。
        Probe(query: "我最喜欢的水果是柚子吗？", hard: true,
              expect: .slotOnly(sid: "like_most.fruit@base", token: "柚子")),
        // —— 易负例：与库完全不搭边（原来那条就是这一类，留着作对照）——
        Probe(query: "我的生日是哪天"),
        Probe(query: "我养的那条金鱼叫什么名字"),
    ]

    /// 反向对照：同一批库里**确实有答案**的题，必须召回。
    /// 最后一条走**事件关键词路**——`minOverlap` 那件事就是从它量出来的（见 §17 打印）。
    static let positives: [Probe] = [
        Probe(query: "我不吃什么", expect: .anyContent),
        Probe(query: "我最讨厌的蔬菜是什么", expect: .anyContent),
        Probe(query: "我最喜欢的水果是什么", expect: .anyContent),
        Probe(query: "我常去的咖啡馆是哪家", expect: .anyContent),
        Probe(query: "我们上次聊过什么", expect: .anyContent),
        Probe(query: "我的储物柜编号是多少", expect: .anyContent),
        Probe(query: "我什么时候去的旧书店来着", expect: .anyContent),
    ]

    /// 从组装好的 prompt 里切出 `[检索结果]` 段。**只在这一段上断"有没有喂库外内容"。**
    static func retrievalSection(_ prompt: String) -> String? {
        guard let a = prompt.range(of: "[检索结果]\n"),
              let b = prompt.range(of: "\n\n[问题]", range: a.upperBound..<prompt.endIndex)
        else { return nil }
        return String(prompt[a.upperBound..<b.lowerBound])
    }

    /// 检索段里出现的库内特征词。
    static func leakingTokens(_ block: String) -> [String] {
        libraryTokens.filter { block.contains($0) }
    }

    /// 两段文本共享的 3-gram 个数。
    /// **不复用** `MemoryStore.trigrams`：那个为查询侧做了「去重 + 截 24 个」的限流，
    /// 拿它数候选文本会漏数，量出来的「能不能靠词面分开」就是假的。
    static func sharedTrigrams(_ a: String, _ b: String) -> Int {
        trigramSet(a).intersection(trigramSet(b)).count
    }

    static func trigramSet(_ q: String) -> Set<String> {
        let drop = Set("？?！!，,。.、；;：:（）()「」\"' \n\r\t")
        let chars = Array(q).filter { !drop.contains($0) }
        guard chars.count >= 3 else { return [] }
        var out = Set<String>()
        for i in 0...(chars.count - 3) { out.insert(String(chars[i..<(i + 3)])) }
        return out
    }

    /// 建一个「有事实 / 有事件 / 有摘要」但**对话窗口是空的**库。
    static func seed(into ctx: MemoryContext) throws {
        // 事实层：三条，刻意互为"同属性/同客体"的邻居，供硬负例使用
        try ctx.store.upsert(entity: "user", entityType: "user", domain: "food",
                             slot: "like_most.fruit@base", slotLabel: "最喜欢的水果", value: "柚子")
        try ctx.store.upsert(entity: "user", entityType: "user", domain: "food",
                             slot: "hate_most.vegetable@base", slotLabel: "最讨厌的蔬菜", value: "苦瓜")
        try ctx.store.upsert(entity: "user", entityType: "user", domain: "place",
                             slot: "often_go.cafe@base", slotLabel: "常去的咖啡馆", value: "巷口那家")

        // 事件层：两条经历
        try ctx.store.upsertEvent(MemoryStore.Event(
            eid: "e-seed-1", at: "2026-10-10 20:00", actor: "user",
            text: "用户：昨天我去城西那家旧书店，淘到一本 1998 年的画册。",
            sourceTurn: 1, kind: "昨天", embedding: nil))
        try ctx.store.upsertEvent(MemoryStore.Event(
            eid: "e-seed-2", at: "2026-09-28 19:00", actor: "user",
            text: "用户：上个月我第一次自己做了顿饭。",
            sourceTurn: 2, kind: "上个月", embedding: nil))

        // 摘要层：种 16 轮原文再封存。
        // 第 1 轮是那句只能靠摘要留住的话；第 2 轮**刻意与事实层同主题**——
        // 摘要里因此含「最喜欢的水果是柚子」，硬负例才可能在摘要层上擦边命中。
        let corpus = ["记住我的储物柜编号是4721，别忘了。", "我最喜欢的水果是柚子，最近常买。"]
            + (1...14).map { "第 \($0) 句闲聊，随便说说。" }
        for (i, text) in corpus.enumerated() {
            try ctx.store.upsertRound(turn: i + 1, user: text, assistant: "嗯，记下了。")
        }
        try ctx.sealOldRoundsIfNeeded()
    }
}

extension MemoryContext {
    /// 验收台用：把已种好的轮次封存成摘要（生产路径是 `remember` 里自动封存）。
    func sealOldRoundsIfNeeded() throws { try sealOldRounds(at: MemoryStore.isoStamp()) }
}

extension Harness {

    // MARK: - 17 N3 诚实负分支（库外探针集 + 反相对照）

    static func section17HonestNegative() async {
        c.section("17 N3 诚实负分支：库外探针集（生产全路径 + 反相对照）")
        MemoryRegistry.policyOverride = nil
        let env = makeEnvironment(label: "neg")
        guard let ctx = env.context else { c.check(false, "记忆库可用"); return }
        do { try NegativeProbes.seed(into: ctx) } catch {
            c.check(false, "库内语料种入", error.localizedDescription); return
        }
        c.eq((try? ctx.store.eventCount()) ?? -1, 2, "库里有事件层数据（时间路才有东西可凑）")
        c.check(((try? ctx.store.summaryCount()) ?? 0) > 0, "库里有摘要层数据",
                "summaries=\((try? ctx.store.summaryCount()) ?? -1)")

        // ---- 逐条探针：断**生产全路径**与**组装出来的 prompt 的检索段** ----
        var rows: [[String: Any]] = []
        for p in NegativeProbes.negatives {
            let hits = (try? ctx.retriever.retrieveContext(p.query)) ?? []
            let prompt = (try? ctx.preparePrompt(rounds: [], question: p.query)) ?? ""
            let section = NegativeProbes.retrievalSection(prompt) ?? ""
            let tokens = NegativeProbes.leakingTokens(section)
            let tag = "\(p.hard ? "硬" : "易")\(p.intent ? "+经历意图" : "")"
            let facts = hits.filter { $0.kind == .fact }
            let events = hits.filter { $0.kind == .event }
            let summaries = hits.filter { $0.kind == .episode }
            let stat = "hits=\(hits.count)（事实 \(facts.count) / 事件 \(events.count) / 摘要 \(summaries.count)）"

            switch p.expect {
            case .empty:
                c.check(hits.isEmpty, "库外[\(tag)]「\(p.query)」命中 0 条", stat)
                c.check(tokens.isEmpty, "  [\(tag)] 检索段里没有库内内容（不拿库里的东西凑答案）",
                        tokens.isEmpty ? "无" : "泄漏 \(tokens.joined(separator: "/"))")
                c.check(section == MemoryPrompt.emptyRetrieval,
                        "  [\(tag)] 组装出的 prompt 的 [检索结果] 就是诚实负分支",
                        section == MemoryPrompt.emptyRetrieval ? MemoryPrompt.emptyRetrieval
                            : "检索段=\(section.prefix(40))")
            case let .slotOnly(sid, token):
                c.check(facts.allSatisfy { $0.text.contains(token) } && events.isEmpty && summaries.isEmpty,
                        "库内槽位问句[\(tag)]「\(p.query)」只回该槽位（\(sid)），不带经历/摘要",
                        stat)
                c.check(events.isEmpty, "  [\(tag)] 经历意图不生效于此题（时间路已收窄）",
                        "events=\(events.count)")
                c.check(!section.contains("旧书店") && !section.contains("4721"),
                        "  [\(tag)] 检索段不含与之无关的库内内容",
                        section.replacingOccurrences(of: "\n", with: " ⏎ ").prefix(60).description)
            case .anyContent:
                break
            }

            // `leaked` 是「检索段里出现了哪些库内特征词」；`.slotOnly` 那条允许出现**它点名的**那一个，
            // 所以产物里把允许集也写出来，run.sh 才能逐条判「超出允许集 = 泄漏」。
            let expectKind: String
            let allowed: [String]
            switch p.expect {
            case .empty: expectKind = "empty"; allowed = []
            case let .slotOnly(_, token): expectKind = "slotOnly"; allowed = [token]
            case .anyContent: expectKind = "anyContent"; allowed = NegativeProbes.libraryTokens
            }
            rows.append(["query": p.query, "hard": p.hard, "intent": p.intent,
                         "expect_kind": expectKind, "allowed_tokens": allowed, "hits": hits.count,
                         "fact": facts.count, "event": events.count, "summary": summaries.count,
                         "leaked": tokens, "section": section])
        }

        // ---- 反向对照 + minOverlap 那件事的实测（它为什么不是判据）----
        var posRows: [[String: Any]] = []
        var positiveOverlaps: [Int] = []
        for p in NegativeProbes.positives {
            let hits = (try? ctx.retriever.retrieveContext(p.query)) ?? []
            let prompt = (try? ctx.preparePrompt(rounds: [], question: p.query)) ?? ""
            let section = NegativeProbes.retrievalSection(prompt) ?? ""
            let tokens = NegativeProbes.leakingTokens(section)
            c.check(!hits.isEmpty && !tokens.isEmpty,
                    "反向对照：库内「\(p.query)」能召回并带回库内内容",
                    "hits=\(hits.count) 带到 \(tokens.joined(separator: "/"))")
            let overlap = hits.map { NegativeProbes.sharedTrigrams(p.query, $0.text) }.max() ?? 0
            positiveOverlaps.append(overlap)
            posRows.append(["query": p.query, "hits": hits.count,
                            "kinds": hits.map { $0.kind.rawValue }, "tokens": tokens,
                            "maxOverlap": overlap])
        }

        // 负例那边量的是「与库里最像的那条共享多少 3-gram」——即词面闸门要挡多远的东西
        let libraryTexts = ((try? ctx.store.events()) ?? []).map(\.text)
            + ((try? ctx.store.summaries(limit: 50)) ?? []).map(\.text)
        let negativeOverlaps = NegativeProbes.negatives.map { p in
            libraryTexts.map { NegativeProbes.sharedTrigrams(p.query, $0) }.max() ?? 0
        }
        print("  词面可否分开「同主题」与「就是这条」的实测："
              + "正例与命中文本的最大共享 3-gram = \(positiveOverlaps.min() ?? -1)…\(positiveOverlaps.max() ?? -1)（最小 \(positiveOverlaps.min() ?? -1)）"
              + "；负例与库内最像的那条 = \(negativeOverlaps.max() ?? -1)（最大）")
        c.check((positiveOverlaps.min() ?? 0) < (negativeOverlaps.max() ?? 0),
                "对照实测：正例重叠的下界 < 负例重叠的上界 → 词面重叠**分不开**这两类"
                    + "（所以闸门不是按词面阈值做的，是按槽位一致性做的）",
                "正例最小 \(positiveOverlaps.min() ?? -1) < 负例最大 \(negativeOverlaps.max() ?? -1)")

        // ---- 时间路负分支（单独点名：它是"拿最近经历凑答案"的真实入口）----
        let timePathNegatives = NegativeProbes.negatives.filter(\.intent)
        c.check(timePathNegatives.count >= 2, "命中经历意图线索的负例条数 ≥ 2",
                "\(timePathNegatives.count) 条")
        for p in timePathNegatives {
            let ev = (try? ctx.retriever.retrieveEvents(p.query, limit: 3)) ?? []
            c.check(ev.isEmpty, "时间路负分支：库外时间问题「\(p.query)」不带回任何经历",
                    "events=\(ev.count)")
        }
        c.check(MemoryRetriever.hasEventIntent("我搬家是什么时候"),
                "前提成立：该题确实命中事件意图线索（否则这条负分支测的是别的东西）")
        c.check(MemoryRetriever.isBareMemoryQuestion("我们上次聊过什么"),
                "「我们上次聊过什么」仍被认作裸的对话回顾（时间路还开着）")
        c.check(!MemoryRetriever.isBareMemoryQuestion("我的生日是什么时候"),
                "「我的生日是什么时候」被认作有自己话题 → 时间路关闭")

        // ---- 反例自检：把闸门关掉 → 上面的负分支必须变红 ----
        var gateOff = MemoryRetriever.Options()
        gateOff.relevanceGate = false
        let offRetriever = (try? MemoryRetriever(store: ctx.store, options: gateOff)) ?? ctx.retriever
        let offLeaks = NegativeProbes.negatives.compactMap { p -> String? in
            let hits = (try? offRetriever.retrieveContext(p.query)) ?? []
            let block = MemoryPrompt.renderContextContent(hits)
            let tokens = NegativeProbes.leakingTokens(block)
            return tokens.isEmpty ? nil : "\(p.query)→\(tokens.joined(separator: "/"))"
        }
        c.check(offLeaks.count >= 6,
                "反例①：闸门关掉 → 库外问题成片开始泄漏库内内容（判据不是恒真）",
                "\(offLeaks.count)/\(NegativeProbes.negatives.count) 条泄漏")

        // ---- 反例②：单独验**时间路**（"拿最近经历凑答案"的真实入口）----
        // 闸门关掉时，`retrieveEvents` 退回旧的 `hasEventIntent` 规则：
        // 「什么时候」在表里 → 任何时间问题都按最新取 3 条。
        let offIntentLeaks = timePathNegatives.compactMap { p -> String? in
            let ev = (try? offRetriever.retrieveEvents(p.query, limit: 3)) ?? []
            return ev.isEmpty ? nil : "\(p.query)→\(ev.count) 条"
        }
        c.check(offIntentLeaks.count >= 2,
                "反例②：时间路收窄关掉 → 库外时间问题立刻带回经历（旧行为）",
                offIntentLeaks.prefix(2).joined(separator: "；"))

        // ---- 端到端：负例真的走一遍 VM，看 mock 收到的那条 prompt ----
        // **每条一个干净环境**：探针问题本身会被 `remember` 处理，
        // 同一个 env 里跑第二条时，第一条的问题已经进了库（自己污染自己）。
        var e2eLeaks: [String] = []
        var e2eClean = 0
        for p in NegativeProbes.negatives.filter({ if case .empty = $0.expect { return true }; return false }) {
            let e = makeEnvironment(label: "neg-e2e-\(e2eClean)")
            guard let ectx = e.context, let vm = e.viewModel else { continue }
            try? NegativeProbes.seed(into: ectx)
            let stub = StubSlowLLM(interval: .milliseconds(1), maxChunks: 3)
            ServiceFactory.llmFactoryOverride = { _ in stub }
            vm.inputText = p.query
            vm.send()
            await Wait.until { !vm.isStreaming }
            let sent = NegativeProbes.retrievalSection(stub.receivedPrompt ?? "") ?? ""
            if sent == MemoryPrompt.emptyRetrieval { e2eClean += 1 }
            else { e2eLeaks.append("\(p.query)→\(sent.prefix(24).replacingOccurrences(of: "\n", with: " "))") }
            if e2eClean + e2eLeaks.count >= 3 { break }   // 三条够代表性，省时间
        }
        ServiceFactory.llmFactoryOverride = nil
        c.check(e2eLeaks.isEmpty && e2eClean > 0,
                "端到端：库外问题经 VM 发出去的那条 prompt，检索段也是诚实负分支",
                e2eLeaks.isEmpty ? "\(e2eClean)/\(e2eClean) 条干净" : e2eLeaks.joined(separator: "；"))

        writeNegativeArtifact(negatives: rows, positives: posRows,
                              gateOffLeaks: offLeaks, gateOffIntentLeaks: offIntentLeaks,
                              e2eClean: e2eClean, e2eLeaks: e2eLeaks,
                              positiveOverlaps: positiveOverlaps, negativeOverlaps: negativeOverlaps)
        MemoryRegistry.policyOverride = nil
    }

    static func writeNegativeArtifact(negatives: [[String: Any]], positives: [[String: Any]],
                                      gateOffLeaks: [String], gateOffIntentLeaks: [String],
                                      e2eClean: Int, e2eLeaks: [String],
                                      positiveOverlaps: [Int], negativeOverlaps: [Int]) {
        let report: [String: Any] = [
            "negatives": negatives, "positives": positives,
            "gate_off_leaks": gateOffLeaks, "gate_off_leak_count": gateOffLeaks.count,
            "gate_off_intent_leaks": gateOffIntentLeaks,
            "gate_off_intent_leak_count": gateOffIntentLeaks.count,
            "e2e_clean": e2eClean, "e2e_leaks": e2eLeaks,
            "positive_overlap_min": positiveOverlaps.min() ?? -1,
            "negative_overlap_max": negativeOverlaps.max() ?? -1,
            "tokens": NegativeProbes.libraryTokens,
        ]
        if let d = try? JSONSerialization.data(withJSONObject: report,
                                               options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: artifactsDir.appendingPathComponent("honest_negative.json"))
        }
    }
}
