import Foundation

/// 长程三件（事件层 / 分类路由 / 摘要压缩）+ N4 的验收段。
///
/// 单独一个文件，是因为这一段的核心不是「跑一遍看看」，而是**上界从哪来**：
/// 每一条上界都先跑一个**对照组**，再从对照量 + 策略常量推出来。
/// 判据、对照、推导三者放在一起才看得出「这个数是推的还是抄的」。
///
/// 对照组的定义（`MemoryPolicy.controlNoCompression`）：
/// **把压缩整件事关掉**——旧轮次既不压成摘要、也不退出 prompt 窗口。
/// 这是「没有这个功能」时系统的自然形态，不是为了让判据变红而捏的形态。
extension Harness {

    // MARK: - 11 事件层

    static func section11Events() async {
        c.section("11 事件层：写入 + 时间路/关键词路召回（含改写问法）")
        MemoryRegistry.policyOverride = nil
        let env = makeEnvironment(label: "ev")
        guard let vm = env.viewModel, let ctx = env.context else { c.check(false, "VM/记忆库可用"); return }

        let stub = StubSlowLLM(interval: .milliseconds(1), maxChunks: 3)
        ServiceFactory.llmFactoryOverride = { _ in stub }

        // 第 1 轮：一件带时间锚的经历
        let experience = "昨天我去城西那家旧书店，淘到一本 1998 年的画册。"
        vm.inputText = experience
        vm.send()
        await Wait.until { !vm.isStreaming }

        let events = (try? ctx.store.events()) ?? []
        let target = events.first { $0.text.contains("旧书店") }
        c.check(target != nil, "经历被写进事件层", "events=\(events.count)")
        c.eq(target?.kind ?? "-", "昨天", "事件带时间锚（kind=命中的锚）")
        c.eq(target?.sourceTurn ?? -1, 1, "事件记了 source_turn")
        c.check(!(target?.text.contains("用户：") == false), "事件行带 actor 前缀", target?.text ?? "-")
        // 事实层不该被这句污染（这句里没有闭集槽位）
        let factsAfter1 = (try? ctx.factCount()) ?? -1
        c.eq(factsAfter1, 0, "同一句没往事实层写（经历 ≠ 事实）")

        // 隔 20 轮无关对话（不带时间锚 → 不产生新事件，目标仍是最近的那条）
        for text in eventFiller {
            vm.inputText = text
            vm.send()
            await Wait.until { !vm.isStreaming }
        }
        c.eq(eventFiller.count, 20, "填充轮数")

        // 改写问法 1（语义改写，题面里一个事件词都没有的关键词路走不通 → 走时间路）
        let q1 = "我们上次聊过什么？"
        let h1 = (try? ctx.retriever.retrieveEvents(q1, limit: 5)) ?? []
        let r1 = h1.firstIndex { $0.text.contains("旧书店") }
        c.check(r1 != nil, "改写问法「我们上次聊过什么」能召回那段经历",
                "rank=\(r1.map { "\($0 + 1)" } ?? "miss")/\(h1.count)")

        // 改写问法 2（关键词路：题面里有「旧书店」，但与事件行不是字面等值）
        let q2 = "我什么时候去的旧书店来着"
        let h2 = (try? ctx.retriever.retrieveEvents(q2, limit: 5)) ?? []
        c.check(h2.contains { $0.text.contains("旧书店") }, "关键词路的改写问法也能召回",
                "hits=\(h2.count)")

        // 真正发给模型的 prompt 里带着这段经历
        vm.inputText = q1
        vm.send()
        await Wait.until { !vm.isStreaming }
        let prompt = stub.receivedPrompt ?? ""
        c.check(prompt.contains("旧书店"), "prompt 的 [检索结果] 里带着这段经历", "prompt 长度 \(prompt.count)")
        c.check(prompt.contains("（经历）"), "经历在检索段里有独立的标记（不和事实混成一行）")

        // 两角色隔离同样适用于事件层
        MemoryRegistry.resetCache()
        let other = makeEnvironment(label: "ev-iso")
        _ = try? other.context?.remember(userText: "前天我去湖边走了走。", replyText: "好。")
        let otherEvents = (try? other.context?.store.events()) ?? []
        c.check(otherEvents.allSatisfy { !$0.text.contains("旧书店") }, "事件层按角色隔离（不串库）")
        c.check((try? ctx.store.events())?.allSatisfy { !$0.text.contains("湖边") } ?? false,
                "反向也不串")

        ServiceFactory.llmFactoryOverride = nil
    }

    // MARK: - 12 分类路由

    static func section12Routing() async {
        c.section("12 分类路由：纯函数 + 三层各落各的（不串层）")
        MemoryRegistry.policyOverride = nil

        // ---- 12a 纯函数单测（无库、无 IO）----
        let factIn = MemoryRouter.Input(text: "我最讨厌的蔬菜是苦瓜", slotAligned: true)
        let evIn = MemoryRouter.Input(text: "昨天我去旧书店", timeAnchor: "昨天")
        let assetIn = MemoryRouter.Input(text: "看看这张图", attachment: true)
        let chatIn = MemoryRouter.Input(text: "今天天气挺好")

        c.eq(MemoryRouter.route(factIn).layer?.rawValue ?? "nil", "fact", "闭集槽位 → 事实层")
        c.eq(MemoryRouter.route(evIn).layer?.rawValue ?? "nil", "event", "时间锚 → 事件层")
        c.eq(MemoryRouter.route(assetIn).layer?.rawValue ?? "nil", "asset", "绑附件 → 资产层")
        c.eq(MemoryRouter.route(chatIn).layer?.rawValue ?? "nil", "nil", "三不沾 → 不入库（宁可少记不许编）")
        // 优先级：同一批条件下资产 > 事实 > 事件
        let both = MemoryRouter.Input(text: "看图", attachment: true, slotAligned: true, timeAnchor: "昨天")
        c.eq(MemoryRouter.route(both).layer?.rawValue ?? "nil", "asset", "同时满足多条 → 资产优先")
        let factAndEvent = MemoryRouter.Input(text: "上周我最讨厌的蔬菜换成了苦瓜",
                                              slotAligned: true, timeAnchor: "上周")
        c.eq(MemoryRouter.route(factAndEvent).layer?.rawValue ?? "nil", "fact", "事实优先于事件")
        // 分类器可注入：注入即覆盖
        let injected = MemoryRouter.route(evIn, classifier: EverythingIsFact())
        c.eq(injected.layer?.rawValue ?? "nil", "fact", "注入的分类器覆盖确定性规则")
        c.check(injected.injected, "决策里标了「这条来自注入」")

        // ---- 12b 端到端：一轮里三样东西，各落各的层 ----
        let png = workDir.appendingPathComponent("routing.png")
        let pngData = Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")
        try? pngData?.write(to: png)

        let env = makeEnvironment(label: "route")
        guard let ctx = env.context else { c.check(false, "记忆库可用"); return }
        let mixed = "我最讨厌的蔬菜是苦瓜。昨天我去城西那家旧书店，淘到一本 1998 年的画册。"
        _ = try? ctx.remember(userText: mixed, replyText: "好，我记住了。", attachments: [png.path])

        let disjoint = layersDisjoint(ctx)
        c.check(disjoint.ok, "三层各落各的、不串层", disjoint.detail)
        c.check((try? ctx.store.events())?.contains { $0.text.contains("旧书店") } ?? false,
                "经历落在事件层")
        c.eq((try? ctx.assets.count()) ?? -1, 1, "附件落在资产层")
        c.eq((try? ctx.store.facts(slot: "hate_most.vegetable@base"))?.first?.value ?? "nil",
             "苦瓜", "事实落在事实层")

        // ---- 12c 反例：路由写错 → 「不串层」判据必须变红 ----
        let badEnv = makeEnvironment(label: "route-bad")
        guard let badCtx = badEnv.context else { c.check(false, "记忆库可用"); return }
        _ = try? badCtx.remember(userText: mixed, replyText: "好。", turn: 1,
                                 classifier: EverythingIsFact())
        let badDisjoint = layersDisjoint(badCtx)
        c.check(!badDisjoint.ok, "反例：路由接错 → 同一判据失败（判据不是恒真）", badDisjoint.detail)

        writeRoutingArtifact(good: disjoint, bad: badDisjoint)
    }

    /// 「三层不串层」判据本体：事实表里不该出现经历句，事件表里不该出现事实句。
    /// 正例/反例走的是**同一个**函数——所以反例证明的是判据本身，不是「另写了一条会失败的断言」。
    static func layersDisjoint(_ ctx: MemoryContext) -> (ok: Bool, detail: String) {
        let factBlob = ((try? ctx.store.factsCurrent(limit: 200)) ?? [])
            .map { $0.canonical + " " + $0.value + " " + $0.slotLabel }.joined(separator: "｜")
        let eventBlob = ((try? ctx.store.events(limit: 200)) ?? [])
            .map(\.text).joined(separator: "｜")
        let factClean = !factBlob.contains("旧书店")
        let eventClean = !eventBlob.contains("苦瓜")
        let detail = "事实表里出现经历=\(!factClean) 事件表里出现事实=\(!eventClean)"
        return (factClean && eventClean, detail)
    }

    static func writeRoutingArtifact(good: (ok: Bool, detail: String),
                                     bad: (ok: Bool, detail: String)) {
        let report: [String: Any] = ["layered_ok": good.ok, "layered_detail": good.detail,
                                     "wrong_router_ok": bad.ok, "wrong_router_detail": bad.detail]
        if let d = try? JSONSerialization.data(withJSONObject: report,
                                               options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: artifactsDir.appendingPathComponent("routing.json"))
        }
    }

    // MARK: - 13/14 长程：对照组 → 推导上界 → 120 轮实测

    /// 长程跑一次的结果。**探针轮**上取数（不是每轮都取——取数本身要 checkpoint，会干扰）。
    struct LongRun {
        var blockChars: [Int: Int] = [:]      // 轮 → prompt 里 <记忆> 块的字符数
        var payloadBytes: [Int: Int] = [:]    // 轮 → 记忆库「行数×字节」估算
        var indexPayloadBytes: [Int: Int] = [:] // 轮 → 结构化索引字节（不含原文归档）
        var episodeBytes: [Int: Int] = [:]    // 轮 → 完整原文 episode 字节
        var slotsBytes: [Int: Int] = [:]      // 轮 → 逐句槽位 JSON 字节
        var roundTextBytes: [Int: Int] = [:]  // 轮 → rounds 表文本字节（原文有没有被压掉，就看它）
        var summaryRows: [Int: Int] = [:]
        var roundRows: [Int: Int] = [:]
        var eventRows: [Int: Int] = [:]
        var factRows: [Int: Int] = [:]
        var dbFileBytes: [Int: Int] = [:]
        var lastPrompt: String = ""
    }

    /// 同一份语料、同一个抽取器、同一个库，**唯一变量是策略**。
    ///
    /// 返回值里带上 `env`：`ChatViewModel.appState` 是 **weak**，这个结构一放手 AppState 就没了，
    /// 后续 `vm.send()` 会静默早退（prompt 根本没组装）。caller 必须把它拿住。
    static func runLongSession(label: String, policy: MemoryPolicy, rounds: Int, probes: Set<Int>)
        async -> (run: LongRun, env: Env, ctx: MemoryContext, vm: ChatViewModel, stub: StubSlowLLM)? {
        MemoryRegistry.policyOverride = policy
        let env = makeEnvironment(label: label)
        guard let vm = env.viewModel, let ctx = env.context else { return nil }
        // 回复要**接近真实轮长**：旧探针 3 片 ≈54 字，一关压缩每轮原文也只有 ~66 字，
        // 低于当前摘要硬上限（`maxLineChars = 96` 字/轮），N4 的「关压缩必须超上界」反例
        // 就失去意义；7 片 ≈126 字 + 用户话术 ≈138 字/轮，对照组才有资格把上界打红。
        let stub = StubSlowLLM(interval: .milliseconds(1), maxChunks: 7,
                               chunkTemplate: { _ in "好的，我记住啦，这件事我放在心上了。" })
        ServiceFactory.llmFactoryOverride = { _ in stub }

        var run = LongRun()
        for (i, text) in longCorpus(rounds).enumerated() {
            let turn = i + 1
            vm.inputText = text
            vm.send()
            await Wait.until { !vm.isStreaming }
            guard probes.contains(turn) else { continue }
            run.blockChars[turn] = memoryBlockChars(stub.receivedPrompt ?? "")
            run.lastPrompt = stub.receivedPrompt ?? ""
            try? ctx.store.checkpoint()
            run.payloadBytes[turn] = payloadBytes(ctx)
            run.indexPayloadBytes[turn] = (try? ctx.store.indexPayloadBytes()) ?? -1
            run.episodeBytes[turn] = (try? ctx.store.episodeTextBytes()) ?? -1
            run.slotsBytes[turn] = (try? ctx.store.slotsTextBytes()) ?? -1
            run.roundTextBytes[turn] = (try? ctx.store.roundsTextBytes()) ?? -1
            run.summaryRows[turn] = (try? ctx.store.summaryCount()) ?? -1
            run.roundRows[turn] = (try? ctx.store.roundCount()) ?? -1
            run.eventRows[turn] = (try? ctx.store.eventCount()) ?? -1
            run.factRows[turn] = (try? ctx.store.count()) ?? -1
            run.dbFileBytes[turn] = dbBytes(env.characterId)
        }
        ServiceFactory.llmFactoryOverride = nil
        return (run, env, ctx, vm, stub)
    }

    static func section13Compression() async {
        c.section("13 逐层摘要压缩：对照组 → 推导上界 → 120 轮实测")
        let turns = 120
        let probes: Set<Int> = [20, 60, turns]

        // ================= 对照组：把压缩关掉 =================
        guard let (ctrl, _, _, _, _) = await runLongSession(label: "long-ctrl",
                                                            policy: .controlNoCompression,
                                                            rounds: turns, probes: probes) else {
            c.check(false, "对照组可跑"); return
        }
        let bC20 = ctrl.blockChars[20] ?? 0
        let bC120 = ctrl.blockChars[turns] ?? 0
        c.check(bC20 > 0 && bC120 > 0, "对照组量到记忆块大小", "20轮=\(bC20) 120轮=\(bC120)")
        c.eq(ctrl.summaryRows[turns] ?? -1, 0, "对照组：摘要层为空（压缩确实关掉了）")

        // 对照量①：每轮原文长度 `lBar`（= 对照组 20 轮的块大小 / 20）
        let lBar = Double(bC20) / 20.0
        // 对照量②：对照组每轮库增长（原文一路留着 → 线性）
        let ctrlPerRound = Double((ctrl.payloadBytes[turns] ?? 0) - (ctrl.payloadBytes[20] ?? 0)) / 100.0
        let ctrlRoundPerRound = Double((ctrl.roundTextBytes[turns] ?? 0) - (ctrl.roundTextBytes[20] ?? 0)) / 100.0
        c.check(ctrlPerRound > 0 && ctrlRoundPerRound > 0, "对照组量到每轮增长",
                String(format: "整库 %.1f B/轮（其中原文 %.1f B/轮）", ctrlPerRound, ctrlRoundPerRound))

        // ================= 上界怎么来的 =================
        // prompt 记忆块 = 近窗口原文(W 轮) + 最近 K 条完整原文 episode(K×chunkRounds 轮)。
        // 原文体积按语料每轮长度 lBar 推导；不再使用结构化摘要字数作为渲染上界
        // （结构化摘要永不渲染）。
        let K = MemoryPolicy.default.summariesInBlock
        let chunkRounds = MemorySummarizer.chunkRounds
        let w = Double(MemoryPolicy.default.windowRounds)
        let steadyRounds = w + Double(K * chunkRounds)
        let theoreticalRatio = steadyRounds / (w + Double(chunkRounds))
        let blockRatioBound = theoreticalRatio * 1.4
        let absoluteBlockBound = steadyRounds * lBar * 1.35
        let summaryBudget = steadyRounds * lBar

        print(String(format: "  推导：lBar=%.1f 字/轮（对照组 20 轮实测） 原文 episode 预算=%.0f 字（近窗 %.0f 轮 + %d×%d 轮）",
                     lBar, summaryBudget, w, K, chunkRounds))
        print(String(format: "        理论上界：块 ≤ %.0f 字；比值上界 %.2f（=%.2f×1.4 余量）",
                     absoluteBlockBound, blockRatioBound, theoreticalRatio))

        // ================= 实验组：压缩开 =================
        guard let (treat, tEnv, tCtx, treatVM, treatStub) = await runLongSession(label: "long-treat",
                                                                                 policy: .default,
                                                                                 rounds: turns,
                                                                                 probes: probes) else {
            c.check(false, "实验组可跑"); return
        }
        _ = tEnv   // 拿住 AppState：ChatViewModel.appState 是 weak，放了它 send() 会静默早退
        let bT20 = treat.blockChars[20] ?? 0
        let bT120 = treat.blockChars[turns] ?? 0

        // (a) 记忆块有上界（绝对上界 + 不随轮数增长两条）
        c.check(Double(bT120) <= absoluteBlockBound,
                "长程记忆块 ≤ 上界（上界由对照 lBar + 策略常量推出）",
                String(format: "%d ≤ %.0f 字", bT120, absoluteBlockBound))
        let treatRatio = Double(bT120) / Double(max(bT20, 1))
        c.check(treatRatio <= blockRatioBound,
                "记忆块不随轮数增长（120 轮 / 20 轮的倍数 ≤ 推导出的比值上界）",
                String(format: "%.2f ≤ %.2f", treatRatio, blockRatioBound))
        // 反例：对照组在同一判据上必须超界
        let ctrlRatio = Double(bC120) / Double(max(bC20, 1))
        c.check(ctrlRatio > blockRatioBound,
                "反例：关掉压缩 → 同一比值判据变红（对照组确实在涨）",
                String(format: "%.2f > %.2f", ctrlRatio, blockRatioBound))
        c.check(Double(bC120) > absoluteBlockBound,
                "反例：关掉压缩 → 同一绝对上界也变红",
                String(format: "%d > %.0f 字", bC120, absoluteBlockBound))

        // (b) 旧轮次的内容仍可通过摘要召回
        let q = "我的储物柜编号是多少？"
        let sumHits = (try? tCtx.retriever.retrieveSummaries(q, limit: 3)) ?? []
        // 第 1 轮在近窗口之外（120 轮 ≫ 8 轮窗口），且 rounds 表里已经没有它的原文——
        // 这两条成立，召回才**只能**靠摘要。
        // 容量扩大后，别的探针查询也可能从摘要召回第 1 轮摘要；这里只约束 <记忆> 块
        // （近窗口原文 + 固定条数块摘要）不带 4721，最终提问仍必须靠检索把它带回来。
        let memoryBlock = treat.lastPrompt.components(separatedBy: "</记忆>").first ?? ""
        c.check(!memoryBlock.contains("4721"),
                "第 1 轮的原文既不在近窗口、也没进 <记忆> 块（背景条件）")
        c.check((treat.roundRows[turns] ?? 999) <= MemorySummarizer.windowRounds + MemorySummarizer.chunkRounds,
                "未封存轮次只剩窗口那点（原文已转入 episodeText）",
                "rounds 行数=\(treat.roundRows[turns] ?? -1)")
        c.check(sumHits.contains { $0.text.contains("4721") },
                "第 1 轮的内容仍能通过摘要召回（旧轮次没丢）",
                "hits=\(sumHits.count) 首个=\(sumHits.first?.text.prefix(20) ?? "-")")
        // 真发给模型的 prompt 里也带着它（走完检索 → 组装整条链）
        // 注意：`runLongSession` 退出时把 stub 摘了，这一发必须自己再装回去——
        // 否则 send() 拿不到服务、prompt 根本没被组装（第一次跑就是这么假红的）。
        ServiceFactory.llmFactoryOverride = { _ in treatStub }
        treatVM.inputText = q
        treatVM.send()
        await Wait.until { !treatVM.isStreaming }
        ServiceFactory.llmFactoryOverride = nil
        let finalPrompt = treatStub.receivedPrompt ?? ""
        c.check(finalPrompt.contains("4721"), "问第 1 轮的事，prompt 里真的带回了它",
                "prompt 长度 \(finalPrompt.count)")

        // (c) 摘要行数与轮数同向，但不等于轮数（证明是压缩不是堆积）
        let s20 = treat.summaryRows[20] ?? -1, s60 = treat.summaryRows[60] ?? -1
        let s120 = treat.summaryRows[turns] ?? -1
        let expected = (turns - MemorySummarizer.windowRounds) / MemorySummarizer.chunkRounds
        c.check(s60 > s20 && s120 > s60, "摘要行数与轮数同向", "20轮=\(s20) 60轮=\(s60) 120轮=\(s120)")
        c.eq(s120, expected, "摘要行数 = (轮数 − 窗口) / 块大小（压缩比是算得出来的，不是拟合的）")
        c.check(s120 < turns, "摘要行数 ≠ 轮数（是压缩，不是堆积）", "\(s120) < \(turns)")

        // 文档化的公开入口 `MemoryContext.preparePrompt` 本身也要按新形态出块
        let doorPrompt = (try? tCtx.preparePrompt(
            rounds: [MemoryPrompt.Round(user: "再看一眼", assistant: "好")],
            question: "我的储物柜编号是多少？")) ?? ""
        c.check(doorPrompt.contains("<原文>") && doorPrompt.contains("</原文>")
                && !doorPrompt.contains("<摘要>")
                && doorPrompt.contains("<记忆>") && doorPrompt.contains("[检索结果]"),
                "preparePrompt 的 <记忆> 块是「近期原文 episode + 近窗口原文」，不含结构化摘要",
                "块内 \(memoryBlockChars(doorPrompt)) 字")

        writeLongRangeArtifact(ctrl: ctrl, treat: treat, lBar: lBar,
                               absoluteBlockBound: absoluteBlockBound,
                               blockRatioBound: blockRatioBound, summaryBudget: summaryBudget,
                               finalPrompt: finalPrompt)

        // ================= 14 N4：结构化检索索引有界 + 原文归档显式保留 =================
        c.section("14 N4 · 120 轮后结构化索引有界（原文 episode/槽位按设计线性归档）")
        // 索引层上界 = 对照组里**两臂共有**的事实/事件增长（实测） + 结构化摘要层每轮上限 × 1.25。
        let sharedPerRound = ctrlPerRound - ctrlRoundPerRound
        let summaryPerRound = Double(MemorySummarizer.maxCharsPerSummary) / Double(MemorySummarizer.chunkRounds)
        let indexBound = (sharedPerRound + summaryPerRound) * 1.25
        let treatIndexPerRound = Double((treat.indexPayloadBytes[turns] ?? 0) - (treat.indexPayloadBytes[20] ?? 0)) / 100.0
        let treatPerRound = Double((treat.payloadBytes[turns] ?? 0) - (treat.payloadBytes[20] ?? 0)) / 100.0
        print(String(format: "  推导：索引上界 = 共有 %.1f B/轮（对照组实测 − 其原文 %.1f B/轮）"
                     + " + 结构化摘要 %.2f 字/轮（%d/%d）× 1.25 = %.1f B/轮",
                     sharedPerRound, ctrlRoundPerRound, summaryPerRound,
                     MemorySummarizer.maxCharsPerSummary, MemorySummarizer.chunkRounds, indexBound))
        c.check(treatIndexPerRound <= indexBound,
                "实验组结构化索引每轮增长 ≤ 上界",
                String(format: "%.1f ≤ %.1f B/轮", treatIndexPerRound, indexBound))
        c.check(ctrlPerRound > indexBound,
                "反例：对照组把全文塞进增长里 → 同一索引上界判据变红",
                String(format: "%.1f > %.1f B/轮", ctrlPerRound, indexBound))
        let ep20 = treat.episodeBytes[20] ?? 0, ep60 = treat.episodeBytes[60] ?? 0, ep120 = treat.episodeBytes[turns] ?? 0
        c.check(ep20 >= 0 && ep120 > ep60 && ep60 > ep20,
                "完整原文 episode 按轮数线性归档（用于重排与渲染，不再假装库有界）",
                "episode 字节 20轮=\(ep20) 60轮=\(ep60) 120轮=\(ep120)")
        c.check((treat.slotsBytes[turns] ?? 0) > 0, "逐句结构化槽位随原文归档",
                "slot JSON 字节=\(treat.slotsBytes[turns] ?? 0)")
        c.check((treat.payloadBytes[turns] ?? 1) > 0, "实验组库确实在长（判据不是在空库上通过）",
                "文本字节 \(treat.payloadBytes[turns] ?? 0) B")
        print(String(format: "  实测：索引 %.1f B/轮（≤ %.1f） vs 全库 %.1f B/轮（含原文/槽位归档）；整库文件 %d B vs %d B",
                     treatIndexPerRound, indexBound, treatPerRound,
                     treat.dbFileBytes[turns] ?? 0, ctrl.dbFileBytes[turns] ?? 0))
        _ = treatPerRound

        MemoryRegistry.policyOverride = nil
    }

    // MARK: - 15 反例：关掉事件层写入

    static func section15EventCounterExample() async {
        c.section("15 反例自检：关掉事件层写入 → 事件召回必须变红")
        let statement = "昨天我去城西那家旧书店，淘到一本 1998 年的画册。"
        let q = "我们上次聊过什么？"

        MemoryRegistry.policyOverride = nil
        let onEnv = makeEnvironment(label: "ev-on")
        _ = try? onEnv.context?.remember(userText: statement, replyText: "好。")
        let onHits = (try? onEnv.context?.retriever.retrieveEvents(q, limit: 5)) ?? []
        let onOk = onHits.contains { $0.text.contains("旧书店") }

        var off = MemoryPolicy.default
        off.writeEvents = false
        MemoryRegistry.policyOverride = off
        let offEnv = makeEnvironment(label: "ev-off")
        _ = try? offEnv.context?.remember(userText: statement, replyText: "好。")
        let offCount = (try? offEnv.context?.store.eventCount()) ?? -1
        let offHits = (try? offEnv.context?.retriever.retrieveEvents(q, limit: 5)) ?? []
        let offOk = offHits.contains { $0.text.contains("旧书店") }
        MemoryRegistry.policyOverride = nil

        c.eq(offCount, 0, "关掉后事件层写入 0 条")
        c.check(onOk, "正例：开着写 → 同一判据成立")
        c.check(!offOk, "反例：关掉写 → 同一判据失败（判据不是恒真）", "hits=\(offHits.count)")
    }

    // MARK: - 16 只读外观（给 app-ui 的冻结契约）

    static func section16Inspector() async {
        c.section("16 MemoryInspector 只读外观（app-ui 冻结契约）")
        MemoryRegistry.policyOverride = nil
        let env = makeEnvironment(label: "inspect")
        guard let ctx = env.context else { c.check(false, "记忆库可用"); return }
        _ = try? ctx.remember(userText: "我最讨厌的蔬菜是苦瓜。昨天我去旧书店淘了本画册。",
                              replyText: "好。")
        for i in 1...20 {
            _ = try? ctx.remember(userText: "第 \(i) 句闲聊，随便说说。", replyText: "嗯。", turn: i + 1)
        }

        guard let snap = MemoryInspector.snapshot(characterId: env.characterId) else {
            c.check(false, "snapshot 非 nil"); return
        }
        c.check(!snap.facts.isEmpty, "事实层有行", "\(snap.facts.count) 行")
        c.check(!snap.events.isEmpty, "事件层有行", "\(snap.events.count) 行")
        c.check(!snap.summaries.isEmpty, "摘要层有行", "\(snap.summaries.count) 行")
        c.check(snap.facts.allSatisfy { !$0.label.isEmpty && !$0.value.isEmpty }, "事实行 label/value 非空")
        c.check(snap.events.first?.at != nil, "事件行有时间", snap.events.first?.at ?? "-")
        c.check(snap.summaries.allSatisfy { $0.label.hasPrefix("第") }, "摘要行 label 是轮次区间",
                snap.summaries.last?.label ?? "-")

        // 库不存在 → nil，且**不建库**（看一眼记忆不该有副作用）
        let ghost = UUID()
        let dir = MemoryRegistry.memoryDirectory
        let before = (try? FileManager.default.contentsOfDirectory(atPath: dir.path).count) ?? -2
        let ghostSnap = MemoryInspector.snapshot(characterId: ghost)
        let after = (try? FileManager.default.contentsOfDirectory(atPath: dir.path).count) ?? -2
        c.check(ghostSnap == nil, "没有记忆库的角色 → nil（不抛错）")
        c.eq(after, before, "取快照不会顺手建库（无副作用）")
    }

    // MARK: - 语料与取数

    /// 长程语料：**同一份**给实验组和对照组。
    /// 第 1 轮刻意选了一句既不是事实（无闭集槽位）也不是经历（无时间锚）的话——
    /// 它只能靠摘要留下来，所以「问第 1 轮的事还能答」才真正验的是摘要压缩。
    static func longCorpus(_ n: Int) -> [String] {
        var out: [String] = ["记住我的储物柜编号是4721，别忘了。"]
        let cycle = [
            "我最喜欢的水果是柚子。",
            "昨天我去城西那家旧书店，淘到一本画册。",
            "今天天气挺好的。",
            "我上午开了两个会，有点累。",
            "我常去的咖啡馆是巷口那家。",
            "上周我和朋友去爬了趟山。",
            "晚上准备看部老电影。",
            "我最讨厌的蔬菜是苦瓜。",
            "刚泡了杯热茶。",
            "前几天我把阳台上那盆绿萝换了个花盆。",
            "楼下新开了家小店。",
            "我在想换张桌子。",
            "偶尔会去公园里坐一会儿。",
            "我最喜欢的季节是秋天。",
            "睡前习惯听一会儿播客。",
            "昨天路过了一家开了很多年的面包店。",
            "我最近在用的杯子是玻璃的。",
            "周末打算在家躺着。",
            "我养的那盆绿萝长新叶子了。",
            "随便聊聊，今天过得还行。",
            "我最受不了香菜的味道。",
            "上个月我第一次自己做了顿饭。",
            "书架上有几本一直没读完的书。",
            "晚安，明天再聊。",
        ]
        var i = 0
        while out.count < n {
            out.append(cycle[i % cycle.count])
            i += 1
        }
        return Array(out.prefix(n))
    }

    /// 填充轮：**刻意不带时间锚**。若填充也会产生事件，「最近的那条经历」就换了人，
    /// 召回判据就从「能不能召回经历」退化成「能不能召回到最新那条」。
    static let eventFiller: [String] = [
        "今天天气挺好的。", "我上午开了两个会。", "随便吃了点东西。", "你说话真温柔。",
        "下午想出去走走。", "有点累。", "我养的那盆绿萝长新叶子了。", "打算在家躺着。",
        "刚泡了杯茶。", "楼下新开了家店。", "我在想换张桌子。", "睡得有点晚。",
        "明天要早起。", "你平时喜欢听什么歌？", "心情不错。", "书架上书有点多。",
        "我在想买个新杯子。", "看了一半就困了。", "随便聊聊吧。", "好啦，先这样。",
    ]

    /// prompt 里 `<记忆>` 块的字符数（含标签）。
    static func memoryBlockChars(_ prompt: String) -> Int {
        guard let a = prompt.range(of: "<记忆>"), let b = prompt.range(of: "</记忆>") else { return -1 }
        return prompt.distance(from: a.lowerBound, to: b.upperBound)
    }

    /// 记忆库「行数 × 字节」估算（需求 N4 允许的口径之一；文件字节另有实测并一并报出）。
    static func payloadBytes(_ ctx: MemoryContext) -> Int {
        (try? ctx.store.payloadBytes()) ?? 0
    }

    /// 库文件字节（含 WAL；调用前已 checkpoint）。
    static func dbBytes(_ characterId: UUID) -> Int {
        let base = MemoryRegistry.dbPath(for: characterId)
        return ["", "-wal"].reduce(0) { acc, suffix in
            let attrs = try? FileManager.default.attributesOfItem(atPath: base + suffix)
            return acc + ((attrs?[.size] as? Int) ?? 0)
        }
    }

    static func writeLongRangeArtifact(ctrl: LongRun, treat: LongRun, lBar: Double,
                                       absoluteBlockBound: Double, blockRatioBound: Double,
                                       summaryBudget: Double, finalPrompt: String) {
        var report: [String: Any] = [
            "lBar_from_control20": lBar,
            "summary_budget_chars": summaryBudget,
            "absolute_block_bound": absoluteBlockBound,
            "block_ratio_bound": blockRatioBound,
            "ctrl_block_20": ctrl.blockChars[20] ?? -1,
            "ctrl_block_60": ctrl.blockChars[60] ?? -1,
            "ctrl_block_120": ctrl.blockChars[120] ?? -1,
            "treat_block_20": treat.blockChars[20] ?? -1,
            "treat_block_60": treat.blockChars[60] ?? -1,
            "treat_block_120": treat.blockChars[120] ?? -1,
            "ctrl_payload_120": ctrl.payloadBytes[120] ?? -1,
            "treat_payload_120": treat.payloadBytes[120] ?? -1,
            "ctrl_db_bytes_120": ctrl.dbFileBytes[120] ?? -1,
            "treat_db_bytes_120": treat.dbFileBytes[120] ?? -1,
            "treat_summaries_120": treat.summaryRows[120] ?? -1,
            "treat_rounds_120": treat.roundRows[120] ?? -1,
            "treat_events_120": treat.eventRows[120] ?? -1,
            "treat_index_payload_120": treat.indexPayloadBytes[120] ?? -1,
            "treat_episode_bytes_120": treat.episodeBytes[120] ?? -1,
            "treat_slots_bytes_120": treat.slotsBytes[120] ?? -1,
        ]
        // 注意是**问第 1 轮那件事时**真正发出去的那条 prompt，不是第 120 轮闲聊那条。
        report["treat_prompt_has_turn1"] = finalPrompt.contains("4721")
        if let d = try? JSONSerialization.data(withJSONObject: report,
                                               options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: artifactsDir.appendingPathComponent("long_range.json"))
        }
    }
}

/// 反例用：一个「什么都归事实层」的分类器。
/// 存在的唯一理由是**把路由故意接错**，看「不串层」判据会不会红。
struct EverythingIsFact: MemoryRouter.Classifier {
    func classify(_ input: MemoryRouter.Input) -> MemoryRouter.Layer? { .fact }
}
