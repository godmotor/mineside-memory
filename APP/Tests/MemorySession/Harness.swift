import Foundation

/// M1 会话主干验收台（app-core 线）。
///
/// 验的是**端到端可观察的行为**，不是「模块已实现」：
///   0 词典与闭集闸门      —— 写入的键空间来自生成物，不是手抄
///   1 发送路径            —— 记忆开 → 分层 prompt；关 → 原路径（体验不许变差）
///   2 写入 → 隔 20 轮 → 召回 —— 真实 MemoryStore / MemoryContext / FactExtractor
///   3 两角色记忆互不串    —— S2 的一半
///   4 删角色 A，B 完好
///   5 停止真停（VM + stub 慢流）
///   6 停止真停（真实 HTTP 上游断连）
///   7 埋点文件真的被写、字段齐全
///   8 图片不被静默丢（两种后端）
///   9 反例自检：抽取器空转时，召回判据必须**失败**（证明判据不是恒真）
///
/// 用法：MemorySession <repo_root> <work_dir>
@main
@MainActor
struct Harness {

    static var repoRoot = URL(fileURLWithPath: ".")
    static var workDir = URL(fileURLWithPath: NSTemporaryDirectory())
    static var artifactsDir: URL { workDir.appendingPathComponent("artifacts") }

    static let c = Checks()
    /// 反例注入：让整个二进制必失败（证明 run.sh 的门控真会红）。
    static let injectedFailure = ProcessInfo.processInfo.environment["MINESIDE_SELFTEST_INJECT_FAILURE"] == "1"

    /// 上一次发给 LLM stub 的 stub（读 receivedPrompt 用）。
    static var lastStub: StubSlowLLM?

    static func installStub(interval: Duration = .milliseconds(1), maxChunks: Int = 3) {
        let stub = StubSlowLLM(interval: interval, maxChunks: maxChunks)
        lastStub = stub
        ServiceFactory.llmFactoryOverride = { _ in stub }
    }

    static func main() async {
        let argv = CommandLine.arguments
        guard argv.count >= 3 else {
            print("usage: MemorySession <repo_root> <work_dir>")
            exit(2)
        }
        repoRoot = URL(fileURLWithPath: argv[1])
        workDir = URL(fileURLWithPath: argv[2])
        try? FileManager.default.createDirectory(at: artifactsDir, withIntermediateDirectories: true)

        // 隔离根：所有落盘都进 work_dir，不碰真实 Application Support
        PersistenceStore.rootOverride = workDir
        MemoryRegistry.rootOverride = workDir.appendingPathComponent("Memory", isDirectory: true)
        MetricsRecorder.rootOverride = workDir
        // 词典资源：本验收台是 swiftc 直编没有 bundle → 显式指到仓内（App 内走 Bundle.main）
        MemoryTaxonomy.resourceDirectory = repoRoot
            .appendingPathComponent("APP/Mineside/Cells/Memory", isDirectory: true)

        print("M1 会话主干验收台")
        print("  repo=\(repoRoot.path)")
        print("  work=\(workDir.path)")

        await section0Lexicon()
        await section1PromptPath()
        await section2RecallAfter20Turns()
        await section3CharacterIsolation()
        await section4DeleteCharacter()
        await section5CancelStub()
        await section6CancelRealHTTP()
        await section7Metrics()
        await section8Images()
        await section10PersistenceThrottle()
        await section9Falsifiability()
        await section11Events()
        await section12Routing()
        await section15EventCounterExample()
        await section13Compression()
        await section16Inspector()
        await section17HonestNegative()
        writeSlotResolutionArtifact()

        ServiceFactory.llmFactoryOverride = nil

        // 反例注入：往最后加一条必失败断言，用来证明「失败会红」。
        if injectedFailure {
            c.check(false, "注入的必失败断言（反例自检用，正常跑不会出现）")
        }

        print("\n=== 结果 ===")
        print("  通过 \(c.passed.count) 项，失败 \(c.failed.count) 项")
        if !c.failed.isEmpty {
            print("  失败清单：")
            for f in c.failed { print("    - \(f)") }
        }
        exit(c.failed.isEmpty ? 0 : 1)
    }

    // MARK: - 0 词典与闭集闸门

    static func section0Lexicon() async {
        c.section("0 词典与闭集闸门")
        guard let tax = MemoryTaxonomy.shared else {
            c.check(false, "词典可装载", MemoryTaxonomy.loadFailure ?? "未知原因")
            return
        }
        c.check(true, "词典可装载")
        c.eq(tax.bySid.count, 35209, "词典槽位总数（基础闭集 34854 + 普通偏好扩展 355）")
        c.eq(tax.labelOf.count, 35209, "词典标签总数（标签唯一）")
        c.eq(tax.objectsByOid.count, 222, "客体数（= taxonomy.OBJECTS 去重后）")
        c.eq(tax.lookup(aid: "hate_most", oid: "vegetable") ?? "nil",
             "hate_most.vegetable@base", "组合式消解回闭集查表")
        c.check(tax.lookup(aid: "hate_most", oid: "pet") == nil,
                "闭集闸门：非法组合（最讨厌的宠物）查不到")
        c.eq(tax.object(ofValue: "苦瓜") ?? "nil", "vegetable", "值→客体（苦瓜→蔬菜）")
        c.eq(tax.longestLabel(in: "我最讨厌的蔬菜是苦瓜") ?? "nil", "最讨厌的蔬菜", "最长标签命中")

        let gate = Extraction0.gate()
        c.check(gate.passed, "闭集闸门：能对齐到闭集外的句子一律弃权", gate.detail)
    }

    // MARK: - 1 发送路径

    static func section1PromptPath() async {
        c.section("1 发送路径（记忆开 → 分层 prompt；关 → 原路径）")
        let env = makeEnvironment(label: "p1")
        guard let vm = env.viewModel else { c.check(false, "VM 可用"); return }

        // ---- 记忆关：必须回落原路径（promptOverride == nil），体验不许变差 ----
        env.appState.settings.memoryRAGEnabled = false
        installStub(maxChunks: 3)
        vm.inputText = "关记忆时说一句"
        vm.send()
        await Wait.until { !vm.isStreaming && (lastStub?.chunkCount ?? 0) >= 3 }
        c.check(lastStub?.receivedPrompt == nil, "记忆关：走原 system+messages 路径（无 promptOverride）")
        c.check((lastStub?.receivedMessages.count ?? 0) >= 2, "记忆关：用户/助手消息原样传入")

        // ---- 记忆开：分层 prompt ----
        env.appState.settings.memoryRAGEnabled = true
        installStub(maxChunks: 3)
        vm.inputText = "开记忆时说一句"
        vm.send()
        await Wait.until { !vm.isStreaming && (lastStub?.chunkCount ?? 0) >= 3 }
        let prompt = lastStub?.receivedPrompt ?? ""
        c.check(!prompt.isEmpty, "记忆开：走分层 prompt")
        c.check(prompt.contains("<记忆>") && prompt.contains("</记忆>"), "分层 prompt 含 <记忆> 段")
        c.check(prompt.contains("[检索结果]"), "分层 prompt 含 [检索结果] 段")
        c.check(prompt.contains("[问题]\n开记忆时说一句"), "分层 prompt 含 [问题] 段，且是本轮原话")
        c.check(prompt.contains("<|im_start|>assistant"), "与 selen_format 同构（im_start 风格）")
        // 适配层对外的组装入口（调试面板 / 后续 UI 直接调它）
        let direct = vm.layeredPrompt(for: "再看一眼组装结果")
        c.check(direct?.contains("<记忆>") == true && direct?.contains("[检索结果]") == true,
                "layeredPrompt API 可直接组装（调试面板/验收用）")
        ServiceFactory.llmFactoryOverride = nil
    }

    // MARK: - 2 写入 → 隔 20 轮 → 召回

    static func section2RecallAfter20Turns() async {
        c.section("2 写入 → 隔 20 轮 → 召回")
        let env = makeEnvironment(label: "p2")
        guard let vm = env.viewModel, let ctx = env.context else { c.check(false, "VM/记忆库可用"); return }

        installStub(maxChunks: 3)

        // 第 1 轮：用户陈述一件事
        vm.inputText = "跟你说个事，我最讨厌苦瓜，从小就受不了那股味。"
        vm.send()
        await Wait.until { !vm.isStreaming }
        let wrote = await Wait.until(timeout: 5) { (try? ctx.factCount()) ?? 0 > 0 }
        c.check(wrote, "发送后记忆真的写进去了（send() 真调到了 rememberExchange）")

        let targetSlot = "hate_most.vegetable@base"
        let stored = (try? ctx.store.facts(slot: targetSlot)) ?? []
        c.check(stored.contains { $0.value == "苦瓜" && $0.status == "current" },
                "抽取对齐到闭集槽位",
                "slot=\(targetSlot) value=\(stored.first?.value ?? "-")")

        // 隔 20 轮无关对话（同一写入入口，只换话题；另掺两条同类竞品事实让排序非平凡）
        let filler: [String] = [
            "今天天气挺好的。", "我上午开了两个会。", "中午随便吃了点。", "你说话真温柔。",
            "下午想出去走走。", "最近有点累。", "我养的那盆绿萝长新叶子了。", "周末打算在家躺着。",
            "昨天看到一只很胖的猫。", "我最喜欢的水果是柚子。", "我常吃的早餐是包子。",
            "晚上准备看部老电影。", "你平时喜欢听什么歌？", "今天心情不错。", "刚泡了杯茶。",
            "楼下新开了家店。", "我在想换张桌子。", "最近睡得有点晚。", "明天要早起。",
            "好啦，先这样。",
        ]
        c.eq(filler.count, 20, "填充轮数")
        for text in filler {
            vm.inputText = text
            vm.send()
            await Wait.until { !vm.isStreaming }
        }

        // 第 22 轮：问「我不吃什么」——题面里既没槽位标签、也没客体名
        let query = "我不吃什么"
        let hits = (try? ctx.retriever.retrieve(query)) ?? []
        let rank = hits.firstIndex { $0.fact.value == "苦瓜" && $0.fact.slot == targetSlot }
        c.check(hits.contains { $0.fact.value == "苦瓜" && $0.fact.slot == targetSlot },
                "改写问法「我不吃什么」能召回",
                "rank=\(rank.map { "\($0 + 1)" } ?? "miss")/\(hits.count)")

        vm.inputText = query
        vm.send()
        await Wait.until { !vm.isStreaming }
        let prompt = lastStub?.receivedPrompt ?? ""
        c.check(prompt.contains("苦瓜"),
                "真正发给模型的 prompt 里带着 20 轮前那条记忆",
                "prompt 长度 \(prompt.count)")

        // 指名槽位的问法
        let l1 = (try? ctx.retriever.retrieve("我最讨厌的蔬菜是什么")) ?? []
        c.check(l1.first?.fact.value == "苦瓜", "指名槽位的问法 R@1 命中",
                l1.first.map { "\($0.fact.slotLabel)=\($0.fact.value)" } ?? "miss")

        // 诚实负分支。**这条不是 N3 的证据**（O-17 复核过：只打事实层、还是易负例）。
        // 留着是因为它仍然守着「事实层不该凭空命中」这一件事；
        // N3 的判据（生产全路径 + 库外探针集 + 反向对照）在 §17。
        let outside = (try? ctx.retriever.retrieve("我的生日是哪天")) ?? []
        c.check(outside.isEmpty, "事实层：库外话题命中数 = 0（N3 的全路径判据见 §17）",
                "hits=\(outside.count)")

        ServiceFactory.llmFactoryOverride = nil
    }

    // MARK: - 3 两角色隔离

    static func section3CharacterIsolation() async {
        c.section("3 两角色记忆互不串（S2 的一半）")
        let envA = makeEnvironment(label: "isoA")
        let envB = makeEnvironment(label: "isoB")
        guard let ctxA = envA.context, let ctxB = envB.context else { c.check(false, "记忆库可用"); return }

        _ = try? ctxA.remember(userText: "我最讨厌的蔬菜是苦瓜。", replyText: "记住啦。")
        _ = try? ctxB.remember(userText: "我最讨厌的蔬菜是香菜。", replyText: "记下了。")

        let a = (try? ctxA.retriever.retrieve("我最讨厌的蔬菜是什么")) ?? []
        let b = (try? ctxB.retriever.retrieve("我最讨厌的蔬菜是什么")) ?? []
        c.eq(a.first?.fact.value ?? "nil", "苦瓜", "角色 A 只召回自己的记忆")
        c.eq(b.first?.fact.value ?? "nil", "香菜", "角色 B 只召回自己的记忆")

        let aFids = Set(((try? ctxA.store.facts(slot: "hate_most.vegetable@base")) ?? []).map(\.fid))
        let bFids = Set(((try? ctxB.store.facts(slot: "hate_most.vegetable@base")) ?? []).map(\.fid))
        c.check(aFids.isDisjoint(with: bFids), "两角色 fact id 集合不相交")
        c.check(MemoryRegistry.dbPath(for: envA.characterId)
                != MemoryRegistry.dbPath(for: envB.characterId),
                "两角色各自一个库文件（memoryNamespace）")
    }

    // MARK: - 4 删角色 A，B 完好

    static func section4DeleteCharacter() async {
        c.section("4 删除角色 A 后角色 B 记忆完好")
        let envA = makeEnvironment(label: "delA")
        let envB = makeEnvironment(label: "delB")
        guard let ctxA = envA.context, let ctxB = envB.context else { c.check(false, "记忆库可用"); return }

        _ = try? ctxA.remember(userText: "我最讨厌的蔬菜是苦瓜。", replyText: "好。")
        _ = try? ctxB.remember(userText: "我最讨厌的蔬菜是香菜。", replyText: "好。")
        let bCountBefore = (try? ctxB.factCount()) ?? 0
        let bHitBefore = (try? ctxB.retriever.retrieve("我最讨厌的蔬菜是什么"))?.first?.fact.value

        envA.appState.deleteCharacter(id: envA.characterId)      // 走真实删除入口

        let aDb = MemoryRegistry.dbPath(for: envA.characterId)
        c.check(!FileManager.default.fileExists(atPath: aDb), "角色 A 的记忆库文件已删除")
        // 再拿一次上下文：库是懒建的，会新建空库——断言它**没有诈尸**（读回来 0 条）
        let aAfter = (try? MemoryRegistry.context(for: envA.characterId)?.factCount()) ?? -1
        c.eq(aAfter, 0, "角色 A 的记忆已清零（新建的库读不到旧事实）")

        let bCountAfter = (try? ctxB.factCount()) ?? 0
        let bHitAfter = (try? ctxB.retriever.retrieve("我最讨厌的蔬菜是什么"))?.first?.fact.value
        c.eq(bCountAfter, bCountBefore, "角色 B 记忆条数不变")
        c.eq(bHitAfter ?? "nil", bHitBefore ?? "nil", "角色 B 仍召回得到自己的记忆")
        c.check(FileManager.default.fileExists(atPath: MemoryRegistry.dbPath(for: envB.characterId)),
                "角色 B 的库文件还在")
    }

    // MARK: - 5 停止真停（VM + stub 慢流）

    static func section5CancelStub() async {
        c.section("5 停止真停（VM + stub 慢流）")
        let env = makeEnvironment(label: "cancel")
        guard let vm = env.viewModel else { c.check(false, "VM 可用"); return }

        let stub = StubSlowLLM(interval: .milliseconds(20), maxChunks: 5000)
        ServiceFactory.llmFactoryOverride = { _ in stub }
        vm.inputText = "讲个很长的故事"
        vm.send()
        let gotSome = await Wait.until(timeout: 5) { stub.chunkCount >= 5 }
        c.check(gotSome, "取消前先收到若干 chunk", "chunks=\(stub.chunkCount)")

        vm.cancelSend()                                    // 取消发生在流中间
        let snapshot = vm.messages.last?.content ?? ""
        let chunksAtCancel = stub.chunkCount
        try? await Task.sleep(for: .milliseconds(700))     // 留足「假如没停会继续产出」的时间
        let after = vm.messages.last?.content ?? ""

        c.eq(after, snapshot, "取消后 UI 不再追加任何 chunk")
        c.check(stub.cancelCallCount >= 1, "cancel 传到了 LLMService（上游 Task 被取消）")
        c.check(!vm.isStreaming, "取消后 isStreaming = false")
        c.check(stub.chunkCount <= chunksAtCancel + 1, "stub 不再继续产出",
                "取消时 \(chunksAtCancel) → 之后 \(stub.chunkCount)")

        ServiceFactory.llmFactoryOverride = nil
    }

    // MARK: - 6 停止真停（真实 HTTP 上游断连）

    static func section6CancelRealHTTP() async {
        c.section("6 停止真停（真实 HTTP：取消后上游断连）")
        guard let port = ssePort(), let statusPath = sseStatusPath() else {
            c.check(false, "缺少 SSE 端口/状态文件（run.sh 负责起服务端）")
            return
        }

        var settings = AppSettings()
        settings.llmModel = "sse-test-model"
        settings.llmEndpoint = "http://127.0.0.1:\(port)/v1/vision"
        let character = Character(name: "T", avatarSystemImage: "sparkle",
                                  systemPrompt: "你是测试角色。", temperature: 0.5)
        let service = HTTPLLMService()

        let counter = Counter()
        let stream = service.streamChat(messages: [Message(role: .user, content: "长文")],
                                        settings: settings, character: character, promptOverride: nil)
        let consumer = Task { @MainActor in
            do { for try await _ in stream { counter.value += 1 } } catch { /* 取消结束 */ }
        }
        let gotSome = await Wait.until(timeout: 6) { counter.value >= 3 }
        c.check(gotSome, "真实 HTTP 流已开始", "chunks=\(counter.value)")

        service.cancel()
        let atCancel = counter.value
        try? await Task.sleep(for: .milliseconds(1500))    // 静置：若没真断，chunk 会继续涨
        let after = counter.value
        consumer.cancel()

        c.check(after <= atCancel + 1, "取消后不再收到任何 chunk",
                "取消时 \(atCancel) → 静置 1.5 秒后 \(after)")

        // 服务端侧证据：写 socket 时拿到 EPIPE/ECONNRESET
        let aborted = await Wait.until(timeout: 4) { readStatus(statusPath)["client_aborted"] as? Bool == true }
        c.check(aborted, "服务端观测到客户端断连（URLSession 层真取消）", "status=\(statusPath)")
    }

    // MARK: - 7 埋点

    static func section7Metrics() async {
        c.section("7 埋点文件真被写入且字段齐全")
        let env = makeEnvironment(label: "metrics")
        guard let vm = env.viewModel else { c.check(false, "VM 可用"); return }

        let before = MetricsRecorder.shared.loadAll().count
        installStub(interval: .milliseconds(5), maxChunks: 4)
        vm.inputText = "埋点这一轮说点东西"
        vm.send()
        await Wait.until { !vm.isStreaming }
        let arrived = await Wait.until(timeout: 5) { MetricsRecorder.shared.loadAll().count > before }
        c.check(arrived, "本轮埋点已落盘")

        c.check(FileManager.default.fileExists(atPath: MetricsRecorder.shared.fileURL.path),
                "metrics.jsonl 存在于 Application Support 根",
                MetricsRecorder.shared.fileURL.lastPathComponent)

        let turns = MetricsRecorder.shared.loadAll()
        guard let last = turns.last else { c.check(false, "能解出埋点记录"); return }
        c.check(!last.ts.isEmpty, "字段 ts 非空", last.ts)
        c.check(last.characterId == env.characterId.uuidString, "字段 characterId 正确")
        c.check(last.turn > 0, "字段 turn 递增", "\(last.turn)")
        c.check(!last.backend.isEmpty, "字段 backend", last.backend)
        c.check((last.ttftMs ?? -1) >= 0, "字段 ttftMs（首字延迟）",
                String(format: "%.1f ms", last.ttftMs ?? -1))
        c.check(last.totalMs > 0, "字段 totalMs（本轮耗时）", String(format: "%.1f ms", last.totalMs))
        c.check(last.chars > 0, "字段 chars（字符数）", "\(last.chars)")
        c.check(last.chunks > 0, "字段 chunks（分片数）", "\(last.chunks)")
        c.check(last.memoryFacts >= 0 && last.retrievalHits >= 0, "字段 memoryFacts / retrievalHits",
                "facts=\(last.memoryFacts) hits=\(last.retrievalHits)")
        c.check((last.ttftMs ?? 0) <= last.totalMs, "ttft ≤ total（自洽）")

        let s = MetricsRecorder.shared.summary()
        c.check(s.turns > 0 && s.ttftSamples > 0, "只读汇总 API 可用",
                "turns=\(s.turns) p50=\(s.ttftP50Ms.map { String(format: "%.1f", $0) } ?? "-")ms")

        // 取消也要留痕
        let stub = StubSlowLLM(interval: .milliseconds(20), maxChunks: 5000)
        ServiceFactory.llmFactoryOverride = { _ in stub }
        vm.inputText = "这一轮会被取消"
        vm.send()
        await Wait.until(timeout: 3) { stub.chunkCount >= 2 }
        vm.cancelSend()
        let recorded = await Wait.until(timeout: 5) { MetricsRecorder.shared.loadAll().last?.cancelled == true }
        c.check(recorded, "取消也被埋点记下（cancelled=true）")
        ServiceFactory.llmFactoryOverride = nil
    }

    // MARK: - 8 图片不被静默丢

    static func section8Images() async {
        c.section("8 图片不被静默丢掉（两种后端）")
        guard let port = ssePort(), let statusPath = sseStatusPath() else {
            c.check(false, "缺少 SSE 端口/状态文件")
            return
        }
        let png = workDir.appendingPathComponent("one.png")
        let pngData = Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")
        c.check(pngData != nil, "测试用 1x1 PNG 可解码")
        try? pngData?.write(to: png)

        var settings = AppSettings()
        settings.llmModel = "sse-test-model"
        let character = Character(name: "T", avatarSystemImage: "sparkle",
                                  systemPrompt: "s", temperature: 0.5)
        let msg = Message(role: .user, content: "看看这张图", imagePaths: [png.path])

        // ---- 8a：非 api: 分支（= ollama 那条）图片必须真的发出去 ----
        settings.llmEndpoint = "http://127.0.0.1:\(port)/v1/vision"
        c.check(!settings.isUsingApiModel, "本轮走的是非 api:（ollama）后端分支")
        let mark = requestCount(statusPath)
        try? await drain(HTTPLLMService().streamChat(messages: [msg], settings: settings,
                                                     character: character, promptOverride: nil))
        let sentWithImage = await Wait.until(timeout: 4) {
            requestLog(statusPath).dropFirst(mark).contains { $0["has_image"] == true }
        }
        c.check(sentWithImage, "ollama 分支：图片真的随请求发出（不再静默丢）")

        // ---- 8b：后端不支持视觉 → 用户拿到明确错误，而不是静默 ----
        settings.llmEndpoint = "http://127.0.0.1:\(port)/v1/nonvision"
        var thrown: Error?
        do {
            try await drain(HTTPLLMService().streamChat(messages: [msg], settings: settings,
                                                        character: character, promptOverride: nil))
        } catch {
            thrown = error
        }
        let desc = thrown?.localizedDescription ?? ""
        c.check(thrown != nil, "不支持图片的后端确实报错（不再静默）")
        c.check(desc.contains("图片"), "错误信息直白说出「图片」", desc)

        // ---- 8c：不带图时不附 image parts ----
        let plainMsg = Message(role: .user, content: "纯文本")
        let mark2 = requestCount(statusPath)
        try? await drain(HTTPLLMService().streamChat(messages: [plainMsg], settings: settings,
                                                     character: character, promptOverride: nil))
        let plainSent = await Wait.until(timeout: 4) {
            requestLog(statusPath).dropFirst(mark2).contains { $0["has_image"] == false }
        }
        c.check(plainSent, "不带图时不附 image parts")

        // ---- 8d：分层 prompt（记忆开）时图片同样要发出去 ----
        settings.llmEndpoint = "http://127.0.0.1:\(port)/v1/vision"
        let mark3 = requestCount(statusPath)
        let layered = "<|im_start|>user\n<记忆>\n</记忆>\n\n[检索结果]\n（本轮无相关检索结果）\n\n[问题]\n看看这张图<|im_end|>\n<|im_start|>assistant\n"
        try? await drain(HTTPLLMService().streamChat(messages: [msg], settings: settings,
                                                     character: character, promptOverride: layered))
        let sentLayered = await Wait.until(timeout: 4) {
            requestLog(statusPath).dropFirst(mark3).contains { $0["has_image"] == true }
        }
        c.check(sentLayered, "分层 prompt 路径下图片也随请求发出（这条以前是静默丢）")

        // ---- 8e：读不出来的图片必须报错，不许静默跳过 ----
        let ghost = Message(role: .user, content: "这张图不存在",
                            imagePaths: ["/nonexistent/definitely-missing.png"])
        var unreadable: Error?
        do {
            try await drain(HTTPLLMService().streamChat(messages: [ghost], settings: settings,
                                                        character: character, promptOverride: nil))
        } catch {
            unreadable = error
        }
        let udesc = unreadable?.localizedDescription ?? ""
        c.check(unreadable != nil && udesc.contains("图片"),
                "读不出来的图片 → 明确报错（不静默跳过）", udesc)
    }

    // MARK: - 10 持久化节流

    static func section10PersistenceThrottle() async {
        c.section("10 持久化：流式期间不再每个分片重写整个 JSON")
        let env = makeEnvironment(label: "persist")
        guard let vm = env.viewModel else { c.check(false, "VM 可用"); return }

        let chunks = 40
        let stub = StubSlowLLM(interval: .milliseconds(8), maxChunks: chunks)
        ServiceFactory.llmFactoryOverride = { _ in stub }
        vm.inputText = "随便说点什么，让这一轮流长一点。"
        vm.send()

        let url = PersistenceStore.messagesURL(for: env.characterId)
        var stamps = Set<String>()
        var sawDeferred = false
        while vm.isStreaming, stub.chunkCount < chunks {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let d = attrs[.modificationDate] as? Date {
                stamps.insert(String(format: "%.3f", d.timeIntervalSince1970))
            }
            if MessageStore.hasPendingSave(characterId: env.characterId) { sawDeferred = true }
            try? await Task.sleep(for: .milliseconds(8))
        }
        let writesDuringStream = stamps.count
        c.check(stub.chunkCount >= chunks, "流式分片数够多", "\(stub.chunkCount) 个分片")
        c.check(sawDeferred, "流式期间确实有「待写快照」被合并（写被推迟了）")
        c.check(writesDuringStream <= chunks / 4,
                "流式期间 messages.json 的改写次数远小于分片数",
                "\(writesDuringStream) 次 / \(stub.chunkCount) 个分片")

        // 一轮结束必须落盘
        await Wait.until { !vm.isStreaming }
        let flushed = await Wait.until(timeout: 4) { !MessageStore.hasPendingSave(characterId: env.characterId) }
        c.check(flushed, "一轮结束强制落盘（无残留待写）")
        let saved = MessageStore.loadMessages(characterId: env.characterId)
        c.check(saved.last?.content.contains("t\(chunks)") == true,
                "磁盘上的最终内容是完整回复（末尾分片 t\(chunks) 在）",
                "content=\(saved.last?.content.prefix(24) ?? "-")…")
        ServiceFactory.llmFactoryOverride = nil
    }

    // MARK: - 9 反例自检（判据必须能失败）

    static func section9Falsifiability() async {
        c.section("9 反例自检：抽取器空转时，召回判据必须失败")
        let statement = "跟你说个事，我最讨厌苦瓜，从小就受不了那股味。"
        let query = "我不吃什么"

        // 正例：走真实管线（真实 MemoryContext + 真实 FactExtractor）
        let posEnv = makeEnvironment(label: "neg-pos")
        guard let posCtx = posEnv.context else { c.check(false, "记忆库可用"); return }
        _ = try? posCtx.remember(userText: statement, replyText: "记住了。")
        let posHits = (try? posCtx.retriever.retrieve(query)) ?? []
        let posOk = posHits.contains { $0.fact.value == "苦瓜" }

        // 反例：同一套库/检索器，只把抽取器换成「永远返回空」——等价于 FactExtractor 坏掉
        let negEnv = makeEnvironment(label: "neg-neg")
        guard let negCtx = negEnv.context else { c.check(false, "记忆库可用"); return }
        let emptyExtractorWritten = rememberUsingEmptyExtractor(negCtx, statement: statement)
        let negHits = (try? negCtx.retriever.retrieve(query)) ?? []
        let negOk = negHits.contains { $0.fact.value == "苦瓜" }

        c.eq(emptyExtractorWritten, 0, "空抽取器写入 0 条")
        c.check(posOk, "正例：正常抽取 → 同一判据成立")
        c.check(!negOk, "反例：抽取器空转 → 同一判据失败（判据不是恒真）", "hits=\(negHits.count)")

        // 写进产物，供报告引用
        let report: [String: Any] = ["positive_recall": posOk, "negative_recall": negOk,
                                     "negative_hits": negHits.count]
        if let d = try? JSONSerialization.data(withJSONObject: report,
                                               options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: artifactsDir.appendingPathComponent("falsifiability.json"))
        }
    }

    /// 「抽取器永远返回空」时 `MemoryContext.remember` 的真实效果：
    /// 用空槽位表建一个 FactExtractor（它必然抽不出任何东西），再走同一条 upsert 路径。
    @discardableResult
    static func rememberUsingEmptyExtractor(_ ctx: MemoryContext, statement: String) -> Int {
        let blind = FactExtractor(slots: [], names: [], taxonomy: nil)
        var n = 0
        for e in blind.extract(statement, speaker: .user) {
            _ = try? ctx.store.upsert(entity: e.entity, entityType: e.entityType, domain: e.domain,
                                      slot: e.slot, slotLabel: e.slotLabel, value: e.value)
            n += 1
        }
        return n
    }

    // MARK: - 槽位消解对拍产物

    static func writeSlotResolutionArtifact() {
        let sentences = SlotResolverProbe.sentences
        var rows: [[String: String]] = []
        for s in sentences {
            let r = SlotResolver.resolve(s, tax: MemoryTaxonomy.shared)
            rows.append(["text": s, "sid": r.sid ?? "", "method": r.method])
        }
        if let data = try? JSONSerialization.data(withJSONObject: rows,
                                                  options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: artifactsDir.appendingPathComponent("slot_resolution.json"))
        }
        print("\n  → artifacts/slot_resolution.json 已写出（run.sh 拿去与 Python resolve_slot 对拍）")
    }

    // MARK: - 环境搭建 / 小工具

    @MainActor
    struct Env {
        let appState: AppState
        let characterId: UUID
        var viewModel: ChatViewModel? { appState.chatViewModels[characterId] }
        var context: MemoryContext? { MemoryRegistry.context(for: characterId) }
    }

    /// 造一个隔离的「角色 + VM + 记忆库」。
    /// 落盘根固定为 work_dir（main 里设好），**按 characterId 隔离**，不动全局 override——
    /// 免得后面再造一个环境就把前面那个的落盘路径换掉。
    static func makeEnvironment(label: String) -> Env {
        MemoryRegistry.resetCache()
        let state = AppState()
        let character = Character(name: "角色-\(label)", avatarSystemImage: "person.fill",
                                  systemPrompt: "你是测试角色。", temperature: 0.7)
        state.saveCharacter(character)
        state.settings.memoryRAGEnabled = true
        return Env(appState: state, characterId: character.id)
    }

    static func ssePort() -> Int? {
        ProcessInfo.processInfo.environment["MINESIDE_SSE_PORT"].flatMap(Int.init)
    }
    static func sseStatusPath() -> String? {
        ProcessInfo.processInfo.environment["MINESIDE_SSE_STATUS"]
    }

    static func readStatus(_ path: String) -> [String: Any] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    /// 假后端记录到的请求列表（只取 has_image 一个字段）。
    static func requestLog(_ path: String) -> [[String: Bool]] {
        guard let reqs = readStatus(path)["requests"] as? [[String: Any]] else { return [] }
        return reqs.map { ["has_image": ($0["has_image"] as? Bool) ?? false] }
    }
    static func requestCount(_ path: String) -> Int { requestLog(path).count }

    static func drain(_ stream: AsyncThrowingStream<String, Error>) async throws {
        for try await _ in stream { break }
    }
}

/// 可变计数盒（跨 Task 读取）。
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

/// 闭集闸门自检用。
enum Extraction0 {
    static func gate() -> (passed: Bool, detail: String) {
        guard let tax = MemoryTaxonomy.shared else { return (false, "词典不可用") }
        let ex = FactExtractor(slots: tax.bySid.values.map { (sid: $0.sid, label: $0.label, domain: $0.domain) },
                               names: [])
        let gated = ex.extract("我最讨厌宠物", speaker: .user)          // hate_most 不接受 animal
        let legal = ex.extract("我最讨厌苦瓜", speaker: .user)          // 值→客体 → 闭集内
        let question = ex.extract("你最喜欢什么？", speaker: .user)      // 疑问句 → 弃权
        return (gated.isEmpty && !legal.isEmpty && question.isEmpty,
                "闭集外 \(gated.count) 条 / 闭集内 \(legal.count) 条 / 疑问句 \(question.count) 条")
    }
}

enum SlotResolverProbe {
    /// 与 Python `ingest.resolve.resolve_slot` 对拍的固定题面（run.sh 调 check_slot_resolution.py）。
    static let sentences = [
        "我最讨厌的蔬菜是苦瓜",
        "我最讨厌苦瓜",
        "我平时喜欢打游戏",
        "我不吃什么",
        "我小时候喜欢看书",
        "我最近在用的杯子是玻璃的",
        "你还记得我最讨厌什么吗",
        "我常去的咖啡馆是那家",
    ]
}
