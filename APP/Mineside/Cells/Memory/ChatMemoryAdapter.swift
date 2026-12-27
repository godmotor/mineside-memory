import Foundation

/// 记忆层接入：把 `MemoryContext` 挂到角色上，并给出「检索 → 组装部署 prompt」的适配。
///
/// 为什么单独一层：
/// - `ChatViewModel` 现有发送路径是「system + messages」，而部署格式要求
///   `<记忆> + [检索结果] + [问题]` 的单条分层 prompt（训练/部署/评测同构铁律）；
///   两者切换由 `settings.memoryRAGEnabled` 决定，这里只提供适配与开关。
/// - 记忆库是同步 SQLite（毫秒级），统一在主线程调用，避免引入并发边界；
///   后续要挪到后台只需把方法标 `nonisolated` + actor 化 `MemoryStore`。
///
/// **每角色独立（memoryNamespace）**：一个角色一个 db 文件（`<characterId>.db`），
/// 检索、写入、删除都不跨角色。删除角色时连库一起删（`purge(characterId:)`）。
@MainActor
enum MemoryRegistry {

    private static var contexts: [UUID: MemoryContext] = [:]

    /// 验收台/迁移钩子：非 nil 时记忆库根目录指向该目录。生产恒为 nil。
    static var rootOverride: URL?

    /// 验收台钩子：非 nil 时记忆层用这套策略（对照组 / 反例自检）。生产恒为 nil = `.default`。
    static var policyOverride: MemoryPolicy?

    static var policy: MemoryPolicy { policyOverride ?? .default }

    static var memoryDirectory: URL {
        if let override = rootOverride { return override }
        return PersistenceStore.rootURL.appendingPathComponent("Memory", isDirectory: true)
    }

    static func dbPath(for characterId: UUID) -> String {
        memoryDirectory.appendingPathComponent("\(characterId.uuidString).db").path
    }

    /// 角色 → 记忆上下文（懒建、失败不抛给调用方：记忆层故障不能拖垮聊天）。
    static func context(for characterId: UUID) -> MemoryContext? {
        if let c = contexts[characterId] { return c }
        do {
            let dir = memoryDirectory
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let c = try MemoryContext(dbPath: dbPath(for: characterId), policy: policy)
            contexts[characterId] = c
            return c
        } catch {
            NSLog("[MemoryRegistry] 记忆库不可用：\(error.localizedDescription)")
            return nil
        }
    }

    /// **只读**取上下文：库文件不存在 → nil，不会顺手建一个空库。
    /// 给 `MemoryInspector` 用——看一眼记忆不该有副作用。
    static func existingContext(for characterId: UUID) -> MemoryContext? {
        if let c = contexts[characterId] { return c }
        guard FileManager.default.fileExists(atPath: dbPath(for: characterId)) else { return nil }
        return context(for: characterId)
    }

    static func factCount(for characterId: UUID) -> Int {
        (try? context(for: characterId)?.factCount()) ?? 0
    }

    /// 删除某角色的全部记忆（库 + 资产库 + WAL）。**只碰该角色的文件**。
    /// 用于角色删除：角色没了，它的记忆必须一起没（隐私线）。
    @discardableResult
    static func purge(characterId: UUID) -> Bool {
        contexts.removeValue(forKey: characterId)
        let base = dbPath(for: characterId)
        var ok = true
        for suffix in ["", "-wal", "-shm"] {
            let path = base + suffix
            if FileManager.default.fileExists(atPath: path) {
                do { try FileManager.default.removeItem(atPath: path) }
                catch { ok = false; NSLog("[MemoryRegistry] 删除记忆库失败 \(path)：\(error)") }
            }
        }
        let assetsBase = base.replacingOccurrences(of: ".db", with: ".assets.db")
        for suffix in ["", "-wal", "-shm"] {
            let path = assetsBase + suffix
            if FileManager.default.fileExists(atPath: path) {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        return ok
    }

    /// 清空内存里的上下文缓存（验收台换目录后用）。
    static func resetCache() { contexts.removeAll() }
}

@MainActor
extension ChatViewModel {

    /// 记忆层是否对该角色生效。
    ///
    /// 三个条件缺一不可：设置开关打开、库可用、**槽位词典装载成功**。
    /// 词典缺失时写入路径会全程弃权（抽不到槽位），此时再走分层格式不但没有记忆可带，
    /// 还会把 prompt 换成模型没训过的形态 → 反而比原路径差。所以宁可整体回落。
    var memoryEnabled: Bool {
        guard let settings = appState?.settings, settings.memoryRAGEnabled else { return false }
        guard MemoryTaxonomy.shared != nil else { return false }
        return MemoryRegistry.context(for: characterId) != nil
    }

    /// 最近 N 轮对话 → `<记忆>` 窗口（与部署格式的 `用户：…\n助手：…\n` 同构）。
    /// 默认 N 取策略里的 `windowRounds`（对照组会把它设成全量，那时窗口就是全部历史）。
    func memoryWindow(turns: Int? = nil) -> [MemoryPrompt.Round] {
        let turns = turns ?? MemoryRegistry.policy.windowRounds
        let convo = messages.filter { $0.role != .system && !$0.content.isEmpty }
        var rounds: [MemoryPrompt.Round] = []
        var pendingUser: String?
        for m in convo.suffix(turns * 2) {
            switch m.role {
            case .user:
                pendingUser = m.content
            case .assistant:
                if let u = pendingUser {
                    rounds.append(MemoryPrompt.Round(user: u, assistant: m.content))
                    pendingUser = nil
                }
            case .system:
                break
            }
        }
        return rounds
    }

    /// 取本轮的 `[检索结果]` 段（用于埋点/调试面板；命中为空走诚实负分支）。
    func retrievalBlock(for question: String) -> String? {
        guard memoryEnabled, let ctx = MemoryRegistry.context(for: characterId) else { return nil }
        return try? ctx.retrievalBlock(for: question)
    }

    /// 组装本轮完整部署 prompt（`<记忆>` + `[检索结果]` + `[问题]`）。
    /// 返回 nil 表示当前不应走分层格式（开关关 / 记忆库不可用）→ 调用方回落到原发送路径。
    func layeredPrompt(for question: String) -> String? {
        prepareTurn(question: question)?.prompt
    }

    /// 一次算好本轮要用的四样东西：分层 prompt、检索命中数、这一轮喂进去的事实 fid、
    /// 以及**已填好 `prompt`/`retrieve` 两段的 trace**（埋点用）。
    /// 合成一次是刻意的——分开调会把 `retriever.retrieve` 跑两遍（每遍都要打一次 FTS）。
    ///
    /// `promptedFactIds` **由调用方持有**（不写进实例属性）：同一 VM 上可能有两轮并行
    /// （用户在上一条还在流时又发了一条），存一份就会互相盖掉。
    ///
    /// ## 状态块（spec §2）在这里插进真实链路
    ///
    /// 位置：`MemoryPrompt.renderLayeredInput` 里 `system 骨架 + 会话历史`（= `<记忆>` 块）
    /// **之后**、`[检索结果]`（尾部指令区）**之前**。本轮渲染一次；渲染失败走渲染层/更新器
    /// 自己的回退链，**永不抛**，最坏情况是这一轮不注入（对话照走）。
    ///
    /// 开关：`settings.stateBlockEnabled`。**关闭时 `stateBlock` 恒 nil** ——
    /// `renderLayeredInput` 收到 nil 走的是接入前那条分支，输出逐字节一致
    /// （`scripts/state-block/check-integration.sh` 拿改动前的 golden 对拍）。
    func prepareTurn(question: String, trace: MemoryTraceReporter? = nil)
        -> (prompt: String, hits: Int, promptedFactIds: [String])? {
        guard memoryEnabled, let ctx = MemoryRegistry.context(for: characterId) else { return nil }
        do {
            let hitList = try ctx.retriever.retrieveContext(question)
            // ③ 立刻取快照：`lastStats` 管的是「上一次 retrieve」，
            // 这里不隔任何别的检索调用，量到的就是本轮这一问。
            if let trace, let stats = ctx.retriever.lastStats { trace.recordRetrieve(stats) }
            // 这一轮喂了哪几条事实（`gen.citedFactIds` 的求交基）。
            // 直接取 `ContextHit.fid`——**不要**拿 label/text 反查库：同槽位有多条事实时
            // 反查会挑错，而"喂进去的是哪一条 fid"是已经算好的事实。
            let fed = hitList.filter { $0.kind == .fact }.map(\.fid).filter { !$0.isEmpty }
            // ④ 状态块：开关关 → nil（等价于接入前）；开 → 每轮渲染一次并插进「历史之后」。
            let stateBlock = injectStateBlock(question: question, memoryRefs: fed, context: ctx)
            let prompt = MemoryPrompt.buildLayeredPrompt(summaries: try ctx.summariesForBlock(),
                                                         rounds: memoryWindow(),
                                                         question: question, hits: hitList,
                                                         tokenBudget: MemoryRetriever.Options().tokenBudget,
                                                         trace: trace,
                                                         stateBlock: stateBlock)
            return (prompt, hitList.count, fed)
        } catch {
            NSLog("[ChatViewModel] 检索失败，本轮回落原路径：\(error.localizedDescription)")
            return nil
        }
    }

    /// 本轮的状态块串（`[STATE_BLOCK]…[/STATE_BLOCK]`）。**开关关 → nil，不注入。**
    ///
    /// `assistantChars` 取**上一条**助手回复的字符数：本轮的回复还没生成，而 `energy`
    /// 是「对话活跃度衰减」，喂的是刚过去那一轮的长度。首轮没有上一条 → 0（更新器把它当
    /// 默认 0.7，见 `StateBlockUpdater.energy`）。
    ///
    /// ## 事件字段（§9-4 的接线点）
    ///
    /// 这里不再只传四个字段：`signals` 带上**已判定**的本轮事件 ——
    /// 主动披露次数由记忆层的抽取器判（`ctx.userDisclosureCount`，本层看不到闭集词典），
    /// 显式句式与称呼由 `StateBlockEventExtractor` 从文本确定性判（在 `renderTurn` 里）。
    /// 于是 `disclosure` / `explicit_act` / `address_change` 在 **App 真实路径上可达** ——
    /// 接入前它们在这条路径上没有任何写入者，亲密度只能靠天数慢慢涨（D-1）。
    private func injectStateBlock(question: String, memoryRefs: [String],
                                  context: MemoryContext?) -> String? {
        let enabled = appState?.settings.stateBlockEnabled ?? false
        guard StateBlockGate.shouldInject(enabled: enabled), let settings = appState?.settings else {
            return nil
        }
        let session = stateBlock(for: settings)
        let lastAssistant = messages.last { $0.role == .assistant && !$0.content.isEmpty }
        var signals = StateBlockTurnSignals()
        if let n = context?.userDisclosureCount(for: question), n > 0 {
            signals.intimacySignals = Array(repeating: .disclosure, count: n)
        }
        let injection = session.renderTurn(userText: question,
                                           assistantChars: lastAssistant?.content.count ?? 0,
                                           memoryRefs: memoryRefs,
                                           signals: signals)
        return injection.text
    }

    /// 「回复引用了哪几条喂进去的事实」——`gen.citedFactIds` 的落点。
    ///
    /// `promptedIds` **必须由调用方传这一轮自己的那批**，不许从 `lastPromptedFactIds` 读：
    /// 用户在上一条还在流的时候又发了一条，两条流会并行——共享一个实例属性就会
    /// 让上一条的引用判定拿这一条的 fid 去比。
    func citedFactIds(reply: String, promptedIds: [String]) -> [String] {
        guard memoryEnabled, let ctx = MemoryRegistry.context(for: characterId) else { return [] }
        guard !promptedIds.isEmpty else { return [] }
        // 拿 fid 回库取值/槽位标签来比，**不重跑检索**：重跑会因为库在这一轮里变过
        // （本轮刚写完记忆）而给出另一批，那就不是"这一轮喂给它的"那批了。
        let facts = (try? ctx.store.facts(fids: promptedIds)) ?? []
        let byId = Dictionary(facts.map { ($0.fid, $0) }, uniquingKeysWith: { a, _ in a })
        return promptedIds.filter { fid in
            guard let f = byId[fid] else { return false }
            return MemoryTrace.citationHit(reply: reply, value: f.value, slotLabel: f.slotLabel)
        }
    }

    /// 一轮结束后写入记忆（用户侧 + 助手侧各抽一次，冲突走版本链）。
    /// 失败只记录，绝不冒泡——记忆层故障不能拖垮聊天。
    @discardableResult
    func rememberExchange(userText: String, replyText: String) -> Int {
        guard memoryEnabled, let ctx = MemoryRegistry.context(for: characterId) else { return 0 }
        do {
            return try ctx.remember(userText: userText, replyText: replyText)
        } catch {
            NSLog("[ChatViewModel] 记忆写入失败（不影响聊天）：\(error.localizedDescription)")
            return 0
        }
    }
}
