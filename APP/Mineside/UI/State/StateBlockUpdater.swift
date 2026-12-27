import Foundation

// MARK: - 事件驱动更新器：输入契约

/// 一条检索结果（**窄接口**）。
///
/// 「窄」在哪：本层只认「这则东西的 ID 是什么、它是记忆还是规则」这一句话，
/// 不 import `MemoryRetriever` / `MemoryStore`（那两家拖进 SQLite3 与一整条链，
/// 验收台就编不动本文件了）。接入节点负责把 `MemoryRetriever.ContextHit` /
/// `MemoryStore.Fact` 翻译成这个形状 —— 翻译是**映射**，不是重写：
/// `ContextHit.fid` 直接就是这里的 `id`（事实层），事件/摘要层没有 fid，
/// 要接的话得先决定它们拿什么当 ID（见交付报告的仓库现状问题一节）。
struct RetrievedItem: Equatable {

    enum Source: String, Codable, Equatable {
        /// 正式记忆 → 进 `memory_refs`。
        case memory
        /// 规则库注入 → 进 `rules`。⚠️ 仓库**没有**规则库（契约 §6.7），
        /// 当前生产路径恒为空数组；形状留着，规则线落地后直接可用。
        case rule
    }

    /// 组件 ID。必须过 `StateBlockRenderer.isIdentifier`（契约 §6.6，**不锁前缀**）——
    /// 仓库实际 fid 是 `m` + 16 位十六进制，spec 示例是 `mem-031`，两种都得收。
    var id: String
    var source: Source
    /// 这则记忆是历史版本（触发时间冲突提示行）。本层只用它做**排序降温**，不进状态块。
    var superseded: Bool = false

    init(id: String, source: Source, superseded: Bool = false) {
        self.id = id
        self.source = source
        self.superseded = superseded
    }
}

/// 本轮的情绪事件。**没有它就不许动 `mood`**（spec §5「触发事件时，不做每轮随机」）。
struct MoodSignal: Equatable {
    /// 契约 §6.4 的情绪枚举。
    var mood: StateBlockContract.Mood
    /// 触发本次 mood 的事件名。形状 `^[a-z][a-z0-9_]{0,63}$`；
    /// 不合法时**不丢情绪**，只把 trigger 置 `null`（契约 §2.4 允许 `mood != null` 而 trigger 为 null）。
    var trigger: String?

    init(mood: StateBlockContract.Mood, trigger: String? = nil) {
        self.mood = mood
        self.trigger = trigger
    }
}

/// 本轮事件。
///
/// ## 三类字段的更新语义在这里被区分（这是本层唯一的判断）
///
/// | 字段 | 无事件时的行为 |
/// |---|---|
/// | `ts` / `topics` / `energy` / `memoryRefs` / `trace` | **每轮必更** |
/// | `scene` / `mood` / `promises` / `rules` / `nickname` | **原样带着**（逐字节不变） |
///
/// 「原样带着」= 更新器从上一轮块**拷贝**该字段，不做任何加工。
/// 于是「无事件 → 逐字节不变」不是一条要小心维护的纪律，而是拷贝的**定义**。
struct TurnEvent {

    // MARK: 每轮必更

    /// 本轮时刻。`ts` 与「第几天」都从它推。
    var now: Date = Date()
    /// 本轮 `ts`（RFC3339 带时区）。留空则从 `now` 按本地时区格式化。
    var ts: String = ""
    /// 本轮用户输入。**只用来抽话题**（清洗后），绝不整句进块。
    var userText: String = ""
    /// 本轮助手回复的字符数。只喂 `energy`（活跃度衰减）。
    var assistantChars: Int = 0
    /// 话题候选。留空则从 `userText` 抽（`detectTopics`）。
    var topics: [String]? = nil
    /// 本轮检索结果（每轮必更）。
    var retrieval: [RetrievedItem] = []

    // MARK: 仅事件触发

    /// 场景变化事件。`nil` = 本轮没有场景事件 → `scene` 不动。
    var scene: StateBlock.Scene? = nil
    /// 情绪事件。`nil` = 本轮没有情绪事件 → `mood` / `mood_trigger` 都不动。
    var mood: MoodSignal? = nil
    /// 新承诺（承诺时加入）。
    var promisesAdd: [String] = []
    /// 已兑现的承诺（兑现时移除，按条目文本匹配）。
    var promisesFulfilled: [String] = []
    /// 承诺事件本身有没有发生。`false` **且**本轮没有增删 → `promises` 原样不动。
    ///
    /// 为什么不是「数组非空就算有事件」：那样「本轮没有承诺，但要移除一条旧的」
    /// 与「本轮什么都没发生」就分不出来了。事件的有无必须是**独立的一位**。
    var promiseEvent: Bool = false
    /// 规则库注入结果。`nil` = 本轮没有规则事件 → `rules` 原样不动。
    var rules: [String]? = nil
    /// 显式行为「让我叫你xx」抽出来的称呼。非空 = 称呼事件 → 同时写 `nickname`。
    var nickname: String? = nil
    /// 亲密度信号（**已经判定过的**，见 `IntimacySignal`）。
    var intimacySignals: [IntimacySignal] = []

    /// 用户这一轮对 Selen 的称呼（**不是**昵称）。逐轮记录，用于判「称呼变化」信号。
    var address: String? = nil
    /// 进行中的任务。要用「清空」表达时传 `TurnEvent.clearOngoingTask`（见下）。
    var ongoingTask: String? = nil
    /// 任一事件字段被置上时，`ongoing_task` 才动。与 `promiseEvent` 同理。
    var ongoingTaskEvent: Bool = false

    /// `ongoingTask` 的「清空」哨兵。
    ///
    /// 为什么不用 `String??`：三层可选在调用处几乎必然写错。
    /// 一个不可能的字符串当哨兵更难看，但**写不错**，而「清空进行中任务」是必须能表达的动作
    /// （契约 §2.5 的取值就是 `null` 或字符串）。哨兵含方括号与控制字符，永远不可能是
    /// 合法 `ongoing_task` 值，所以撞车是不可能的。
    static let clearOngoingTask = "\u{0}<clear-ongoing-task>\u{0}"

    init() {}
}

// MARK: - 逐轮报告（诊断，不进状态块）

/// 一轮更新里「被丢掉/被修正」的东西。**不进状态块**（白名单是闭合的），
/// 只给调用方与验收台看。
///
/// 为什么要有它：契约 §2.5 的长度上限会让超长的 topic/promise 无法入块。
/// 「静默丢一条」与「根本没这条」在块上长得一样 —— 本仓反复栽在这个形态上，
/// 所以丢弃必须留下可读的痕迹。
struct StateUpdateReport: Equatable {

    /// 上一轮块没通过校验（被渲染层的校验器拒），本轮已回退到契约 §4.2 默认块。
    var previousBlockRejected: Bool = false
    /// 上一轮块被拒的原因（给人读）。
    var previousBlockRejection: String = ""
    /// 超长/非法而被丢弃的 topic。
    var droppedTopics: [String] = []
    /// 超长/非法而被丢弃的 promise。
    var droppedPromises: [String] = []
    /// ID 形状非法而被丢弃的检索结果。
    var droppedRefs: [String] = []
    /// 昵称事件给的称呼没通过形状校验（保留上一轮的 `nickname` 不动）。
    var nicknameRejected: String? = nil
    /// 本轮发生的**档位跳变**（含 TTL 降级与对账修正）。
    var transitions: [IntimacyTransition] = []
    /// 本轮实际用的 `ts`。
    var ts: String = ""
}

// MARK: - 更新器

/// 状态块的**状态维护层**：上一轮块 + 本轮事件 + 本轮检索 → 新块。
///
/// ## 三类分工（别把三件事混在一处）
///
/// | 谁 | 管什么 |
/// |---|---|
/// | `StateBlockRenderer`（app-core-1） | 对象 → 单行 JSON、预算裁剪、白名单校验、失败回退。**本层调它，不重写** |
/// | `IntimacyStateMachine` | 亲密度 0~3、TTL 降级、跳变历史 |
/// | **本类型** | 每轮必更字段、事件触发字段的「带过来 vs 重算」、trace 恒等、快照语义 |
///
/// ## 三条不许破的性质
///
/// 1. **无事件 → 逐字节不变**：事件字段是从上一轮块**拷贝**的，不是「重算一遍碰巧相等」；
/// 2. **`trace` 恒等于 `dedupe(memory_refs ∪ rules)`**：每轮都重算（`trace` 是派生字段，
///    不是输入），失败即抛 —— 悄悄产出一个不等的 trace 等于产出一个渲染层会拒的块；
/// 3. **无随机**：本层没有任何 `random` / `Date()` 之外的熵源，给定输入的输出恒定。
///
/// ## 状态挂在哪
///
/// 挂在实例上（`machine` / `ledger` / `snapshots`），**不用全局量** ——
/// 本仓踩过「全局『本轮』槽会被并行流串味」。内部一把锁：同一会话多线程推进时
/// 序列推进（`step` 不是可重入的：它读上一轮块又写回）。
final class StateBlockUpdater {

    private let lock = NSLock()

    /// 亲密度状态机（含它的账本与跳变历史）。
    private(set) var machine: IntimacyStateMachine
    /// 反馈记账（`trace` 里那些组件 ID 的分数）。
    let ledger = TraceLedger()
    /// 会话历史里的**唯一**状态块快照位。
    let snapshots = StateBlockSnapshotStore()

    /// 每轮 `step` 的内部诊断（最近一次）。
    private(set) var lastReport = StateUpdateReport()

    /// 会话历史里的快照位（历史只含一个状态块）。
    private var current: StateBlock?

    init(thresholds: IntimacyThresholds = .default,
         timeZone: TimeZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)!,
         restore: StateBlockSnapshotStore.Snapshot? = nil) {
        self.machine = IntimacyStateMachine(thresholds: thresholds, timeZone: timeZone)
        if let restore {
            // 落盘恢复，**两步且顺序不能反**：
            //   ① 先把机器账本放回去（计数、跳变历史、TTL 锚点）；
            //   ② 再拿快照里那个块的档位去对账。
            // 反过来（先对账后恢复）的话，②的档位会被①里那个可能更旧的 `stage` 覆盖掉，
            // 于是「恢复出来的档位」与「块里写的档位」不一致 —— 而块里写的那个才是
            // 模型真看到过的值。块从快照文本回读，走**渲染层自己的解析器**，不另写一份。
            if let state = restore.machineState { machine.restore(state) }
            if let text = restore.blockText, let b = try? StateBlockRenderer.parse(text) {
                current = b
                _ = machine.reconcile(withStage: b.relationship.intimacyStage,
                                      at: b.ts.isEmpty ? restore.ts : b.ts)
            }
        }
    }

    /// 当前块（nil = 还没跑过第一轮）。
    var currentBlock: StateBlock? {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    // MARK: 主入口

    /// 推进一轮：上一轮块 + 本轮事件 + 本轮检索 → 新块。
    ///
    /// **不抛预算异常**：预算由 `StateBlockRenderer.render` 按 `trace > promises > topics` 裁，
    /// 本层只负责把块构造成「过得了校验」的样子。真出了校验问题（本层的 bug），
    /// 会以 `StateBlockUpdaterError.internalInconsistency` 抛出 —— 静默放行一个非法块
    /// 就是把它注入 prompt，比抛出来贵得多。
    @discardableResult
    func step(_ event: TurnEvent) throws -> StateBlock {
        lock.lock(); defer { lock.unlock() }

        var report = StateUpdateReport()
        let ts = event.ts.isEmpty ? StateBlockRenderer.nowRfc3339(event.now) : event.ts
        report.ts = ts

        // ── 0. 上一轮块：过一遍**渲染层唯一的校验器**，顺手规范化 ────────────────
        // 为什么不在这层写第二份校验：两条入口各自校验一半，就会出现「本层认为合法、
        // 渲染层当场拒绝」的块（本仓踩过：`ongoing_task` 超长照样渲染成功而 `parse` 拒收）。
        // 这里直接用「renderUntrimmed → parse」的往返，等价于拿渲染层当校验器。
        //
        // ⚠️ 顺序：**先取上一轮块、再对账状态机**。反过来的话，每一次对账都在跟一个
        // 还没校验过的档位比 —— 上一轮块若是坏的（档位越界），对账会先被它带偏，
        // 之后回退默认块也救不回来。所以「输入先消毒，再动内部状态」。
        var prev: StateBlock
        if let c = current {
            do {
                prev = try StateBlockRenderer.parse(StateBlockRenderer.renderUntrimmed(c))
            } catch {
                report.previousBlockRejected = true
                report.previousBlockRejection = "上一轮块通不过渲染层校验 → 回退契约 §4.2 默认块（"
                    + ((error as? StateBlockRenderError)?.description ?? "\(error)") + "）"
                prev = StateBlock.makeDefault(ts: ts)
            }
        } else {
            prev = StateBlock.makeDefault(ts: ts)
        }

        // ── 1. 亲密度：先与块对账，再吃本轮信号 ─────────────────────────────────
        // ⚠️ **上一轮块被拒时不对账**：那时的输入是契约 §4.2 默认块（0 档），
        // 拿它去对账会把机器账本硬拉回 0 —— 一个"读第 N 轮输入坏了"的错误
        // 就此变成"用户攒了两个月的关系被清零"。不着落的数据不该有话语权，
        // 所以这条路径只回退本轮的块，不动机器状态。
        // 注意：`reconcile` 与 `apply` 各自把跳变写进 `machine.state.history`，
        // 这里只把它们**报出来**给调用方看。写成 `report.transitions += ...` 的时候顺手
        // 也往 history 里 append 一遍，就是同一件事有两个写者。
        if !report.previousBlockRejected {
            report.transitions += machine.reconcile(withStage: prev.relationship.intimacyStage, at: ts)
        }

        var signals = event.intimacySignals
        // 称呼事件：先记称呼基线，再判「变化」（首次只是基线，不给分）
        if let a = event.address, machine.noteAddress(a) { signals.append(.addressChange) }
        // 显式行为给了一个称呼 = 一次显式行为（spec §6 举的例子就是它）
        var nickname = prev.relationship.nickname
        if let raw = event.nickname {
            if let clean = Self.sanitizeNickname(raw) {
                nickname = clean
                if !signals.contains(.explicitAct) { signals.append(.explicitAct) }
            } else {
                report.nicknameRejected = raw
            }
        }
        report.transitions += machine.apply(signals: signals, now: event.now, ts: ts)

        // ── 2. 组新块：先整块**拷**上一轮，再逐个字段按更新类别覆写 ─────────────
        // 「先拷贝」是关键：没被覆写的字段天然逐字节等于上一轮，不需要任何纪律去维护。
        var block = prev

        block.ts = ts                                                  // 每轮必更
        block.active.topics = Self.mergeTopics(prev.active.topics,
                                               event.topics ?? Self.detectTopics(from: event.userText),
                                               dropped: &report.droppedTopics)   // 每轮必更
        block.emotion.energy = Self.energy(assistantChars: event.assistantChars)  // 每轮必更
        block.memoryRefs = Self.refs(from: event.retrieval, source: .memory, dropped: &report.droppedRefs)

        // 事件触发：只在事件真发生时动
        if let s = event.scene { block.scene = s }
        if let m = event.mood {
            block.emotion.mood = m.mood
            block.emotion.moodTrigger = (m.trigger.flatMap { StateBlockRenderer.isMoodTrigger($0) ? $0 : nil })
        }
        if event.promiseEvent || !event.promisesAdd.isEmpty || !event.promisesFulfilled.isEmpty {
            let kept = prev.active.promises.filter { !event.promisesFulfilled.contains($0) }
            block.active.promises = Self.mergePromises(kept, event.promisesAdd,
                                                       dropped: &report.droppedPromises)
        }
        if let r = event.rules {
            block.rules = Self.refs(from: r.map { RetrievedItem(id: $0, source: .rule) },
                                    source: .rule, dropped: &report.droppedRefs)
        }
        if event.ongoingTaskEvent, event.ongoingTask != TurnEvent.clearOngoingTask {
            block.active.ongoingTask = event.ongoingTask
        } else if event.ongoingTaskEvent {
            block.active.ongoingTask = nil
        }
        block.relationship.intimacyStage = machine.state.stage
        block.relationship.stageLabel = machine.stageLabel       // 派生字段恒随 stage
        block.relationship.nickname = nickname

        // ── 3. trace：派生字段，每轮按 memory_refs ∪ rules 重算 ────────────────
        block.trace = StateBlockRenderer.dedupe(block.memoryRefs + block.rules)

        // ── 4. 自检：本层自己先把一致性断言做掉，别把非法块交出去 ───────────────
        try Self.assertConsistent(block)

        // ── 5. 落快照（同一会话只留一个） ──────────────────────────────────────
        // 快照带上机器状态：落盘恢复要的是「块 + 账本」两份，只存块的话恢复后
        // 亲密度计数全丢，下一轮就会重新从 0 攒分（用户看不出，但档位会莫名其妙回落）。
        _ = try? snapshots.saveSnapshot(block, machineState: machine.state)
        current = block
        lastReport = report
        return block
    }

    // MARK: 每轮必更字段的算法

    /// `topics`：新候选进**头部**，超出 5 条时 `removeLast()` 去尾（spec §4 / 契约 §2.5）。
    ///
    /// ## 数组方向为什么是「新在前」（这条必须说清，否则两层会用相反的意思读同一句话）
    ///
    /// 契约 §2.5 只写「最多 5 项，超出 FIFO 去尾」，没写数组方向。
    /// 而渲染层已经**落盘**了一条方向约束：`StateBlockRenderer.fit` 裁剪时用 `removeLast()`，
    /// 并有一条断言钉住「保留的必须是原数组的**前缀**」（`check-render.swift` §5，
    /// 注释原文「裁掉的是尾部（FIFO 去尾）：剩下的必须是原数组的前缀」）。
    ///
    /// 于是「头 = 更该留」是本仓既成事实。本层据此把**新的放头部**：
    ///
    /// - 数量超限时去尾 → 丢的是**最旧**的，正是 FIFO（先进的先出）；
    /// - 预算超限时渲染层也去尾 → 丢的同样是**最旧**的，两层去掉的是同一端。
    ///
    /// 如果反过来（旧的放头部），数量超限去尾就变成「丢掉刚说的话」，
    /// 而「会话内高频主题」显然不该这么裁。两个方向里只有一个能让两层的「去尾」同义，
    /// 所以这里不是风格选择，是被已有的断言逼出来的。
    ///
    /// 进块前先清洗（spec §8.2：用户输入里的伪造标记不进块）并卡长度上限，
    /// 超长的**丢弃并记账**（不截断：截断会造出一个用户没说过的半个词）。
    static func mergeTopics(_ previous: [String], _ candidates: [String],
                            dropped: inout [String]) -> [String] {
        merge(previous, candidates, dropped: &dropped, maxLength: 32,
              limit: StateBlockContract.topicLimit)
    }

    /// `promises`：同 `topics`，上限也是 5（契约 §2.5，UNRESOLVED-3 取 5）。
    ///
    /// 方向同理：刚承诺的事必须在头部（否则数量超限时「刚答应的」第一个被丢），
    /// 而最早那条未兑现的承诺在尾部、最先被顶掉 —— 这也正是 FIFO 该有的样子。
    static func mergePromises(_ previous: [String], _ candidates: [String],
                              dropped: inout [String]) -> [String] {
        merge(previous, candidates, dropped: &dropped, maxLength: 40,
              limit: StateBlockContract.topicLimit)
    }

    /// `topics` 与 `promises` 共用的合并规则（两处唯一的差别是两个长度上限）。
    ///
    /// 写成一份的原因：这两个数组的**纪律完全相同**（清洗 → 卡长度 → 保序去重 → 新的进头部
    /// → 超限去尾），抄两份迟早漂。差别用参数表达，比两段长得几乎一样的代码好。
    private static func merge(_ previous: [String], _ candidates: [String],
                              dropped: inout [String], maxLength: Int, limit: Int) -> [String] {
        var fresh: [String] = []
        for raw in candidates {
            let s = StateBlockRenderer.sanitizeUserText(raw)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !StateBlockRenderer.containsForgedMarker(s) else { dropped.append(raw); continue }
            guard (1...maxLength).contains(s.count) else { dropped.append(raw); continue }
            if fresh.contains(s) { continue }
            fresh.append(s)
        }
        // 已在本轮候选里的，从上一轮的位置上摘掉（避免同一个词在数组里出现两次：
        // 一次在头部、一次还在原位）。然后再拼，保序去重。
        let kept = previous.filter { !fresh.contains($0) }
        var out = fresh + kept
        if out.count > limit { out.removeLast(out.count - limit) }
        return out
    }

    /// 从用户输入抽话题候选（清洗后）。**纯函数，无随机**。
    ///
    /// 切分规则：按标点切段，留 2~32 字的段，去重保序。这么粗糙是有原因的——
    /// 「会话内高频主题」的**真**口径要语义理解，本层拿不到；
    /// 而一个粗糙、确定、可复现的规则，比一个「召回更好但每轮飘」的规则更适合进 prompt：
    /// 状态的**稳定性**比它的**准确度**重要（spec §2：前缀稳定才能命中 KV cache）。
    /// 需要更好的话题抽取时，换的是这个函数，`mergeTopics` 与 FIFO 纪律一个字不用改。
    static func detectTopics(from userText: String) -> [String] {
        let clean = StateBlockRenderer.sanitizeUserText(userText)
        let separators = CharacterSet(charactersIn: "，。！？；：、,.!?;:（）()「」『』“”\"'\n\r\t <>[]|/\\—-…~·　")
        var out: [String] = []
        for piece in clean.components(separatedBy: separators) {
            let t = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (2...32).contains(t.count) else { continue }
            if out.contains(t) { continue }
            out.append(t)
        }
        return out
    }

    /// `energy`：对话活跃度。**每轮必更**，且是**本轮输入的确定函数**（无随机、无历史依赖）。
    ///
    /// 契约给的只有「0.0~1.0 闭区间，默认 0.7」（spec §4），没有公式，所以这里定一条并说明：
    ///
    /// ```
    /// energy = 0.7 + 0.3 × (1 − exp(−本轮回复字符数 / 200))
    /// ```
    ///
    /// - 空回复 → **恰好 0.7**（契约 §4.1 的默认值必须能被真的取到）；
    /// - 单调递增、值域落在 `[0.7, 1.0)`，端点 1.0 只在极限上取到（不会撞墙）；
    /// - 不做跨轮累积：那会让「energy 只由本轮决定」这条可断言性质消失。
    ///
    /// ## 为什么不是 `ln`（第一版是 `0.7 + ln(1+n)/10`，被验收台当场逮住）
    ///
    /// 那条公式在 **19 个字符**处就顶到 1.0（`ln(20)/10 ≈ 0.3`），
    /// 于是「20 字的回复」与「3000 字的回复」得到同一个 energy。
    /// 判据是「1000 轮不同回复长度必须给出许多不同 energy」，实测只有 **7** 个不同值 ——
    /// 也就是这个字段在 99% 的轮次上是个常数。脚注里那句「`ln` 缓增所以不会撞墙」
    /// 是错的：`ln` 缓增，但除以 10 之后 0.3 的门槛只要 19 个字就够。
    /// 饱和点必须在**长度刻度**上（200 字 ≈ 一个中长回复），而不是在 19。
    static func energy(assistantChars: Int) -> Double {
        let n = max(0, assistantChars)
        let v = 0.7 + 0.3 * (1.0 - exp(-Double(n) / 200.0))
        return min(1.0, max(0.0, v))
    }

    /// 检索结果 → 受限标识符数组。**保序去重**（与 `dedupe` 同语义），
    /// 先按 `superseded` 降温（历史版本排后面：当前值更适合进 prompt），再截到 `limit`。
    ///
    /// 「保序」不是风格问题：`trace` 的下游是**反馈归因**，而 `trace` 必须一字不差地等于
    /// `dedupe(memory_refs ∪ rules)`。任何一处引入不稳定次序（走 `Set`、走字典），
    /// 同一轮喂同样的东西就会产出两个不同的 `trace`，对拍与复盘全部作废。
    ///
    /// ## `limit = 5` 是哪来的（契约没写，这里定）
    ///
    /// 契约**没有**给 `memory_refs` 的条数上限（只给了 `topics`/`promises` 各 5）。
    /// 这里取 5 是**对齐仓库既有的检索段长**：`MemoryRetriever.Options.topK` 默认 5，
    /// 且那个 5 有实测依据（段长 5 条 75.0% vs 16 条 47.5%，见 `MemoryRetriever` 头注）。
    /// 于是「进 prompt 的引用条数」与「检索段里真渲染出来的事实条数」不会是两个数。
    ///
    /// 另一个约束来自预算：400 token 下，5 条 17 字符的 fid 已经占掉约 25 token，
    /// 30 条就会把 `topics`/`promises` 全都挤没（渲染层裁剪的实测值见
    /// `check-render.swift` §5 的 `oversizedBlock`）。
    static func refs(from items: [RetrievedItem], source: RetrievedItem.Source,
                     dropped: inout [String], limit: Int = 5) -> [String] {
        var picked: [String] = []
        for it in items where it.source == source {
            guard StateBlockRenderer.isIdentifier(it.id) else { dropped.append(it.id); continue }
            guard !picked.contains(it.id) else { continue }
            picked.append(it.id)
        }
        // 降温只用 Set 做**成员判定**，顺序仍由两次 filter 保住（`Set` 只回答「有没有」，
        // 不参与定序 —— 让它参与定序就是上面说的那种不稳定）。
        let stale = Set(items.filter(\.superseded).map(\.id))
        let fresh = picked.filter { !stale.contains($0) }
        let historical = picked.filter { stale.contains($0) }
        return Array((fresh + historical).prefix(limit))
    }

    /// 昵称清洗（契约 §2.3：≤16 字符、禁 `[` `]` 与控制字符、**也禁空白**）。
    ///
    /// 只保留合法字符再截到 16 —— 不「拒绝整个昵称」是因为那是用户**明说**的称呼，
    /// 丢掉等于让「让我叫你xx」落空；而截断保留的是用户原话的前缀，不是编出来的词。
    /// 清洗完一个合法字符都不剩 → 返回 `nil`（调用方保留上一轮的 `nickname`）。
    static func sanitizeNickname(_ raw: String) -> String? {
        let cleaned = StateBlockRenderer.sanitizeUserText(raw)
        var out = ""
        for ch in cleaned {
            if ch == "[" || ch == "]" { continue }
            if let u = ch.unicodeScalars.first, ch.unicodeScalars.count == 1,
               u.value < 0x20 || u.value == 0x7F || CharacterSet.whitespacesAndNewlines.contains(u) {
                continue
            }
            out.append(ch)
            if out.count == 16 { break }
        }
        return out.isEmpty ? nil : out
    }

    // MARK: 一致性断言（trace 恒等）

    /// `trace == dedupe(memory_refs ∪ rules)` **必须恒成立**（契约 §2.1 / §9 第 6 步）。
    ///
    /// 本层把这条当作**断言**而不是当作「渲染层的事」：渲染层会在出口再拒一次，
    /// 但那时块已经构造成了，回退链会把这一轮降级成「上一版块」——
    /// 于是「一个本层能发现的 bug」变成「线上一次静默降级」。发现在早，代价小。
    static func assertConsistent(_ block: StateBlock) throws {
        let expected = StateBlockRenderer.dedupe(block.memoryRefs + block.rules)
        guard block.trace == expected else {
            throw StateBlockUpdaterError.internalInconsistency(
                "trace 必须恒等于 dedupe(memory_refs ∪ rules)：期望 \(expected)，实际 \(block.trace)")
        }
        guard StateBlockContract.label(forStage: block.relationship.intimacyStage)
                == block.relationship.stageLabel else {
            throw StateBlockUpdaterError.internalInconsistency(
                "stage_label 必须恒等于 stageMap[intimacy_stage]：stage=\(block.relationship.intimacyStage)"
                    + "，label=「\(block.relationship.stageLabel)」")
        }
        guard block.active.topics.count <= StateBlockContract.topicLimit else {
            throw StateBlockUpdaterError.internalInconsistency(
                "topics 有 \(block.active.topics.count) 条，超过上限 \(StateBlockContract.topicLimit)")
        }
    }
}

// MARK: - 错误

enum StateBlockUpdaterError: Error, Equatable, CustomStringConvertible {
    /// 本层自己发现的不一致（块构造错了）。**必须抛**，不许静默放行。
    case internalInconsistency(String)
    /// `saveSnapshot` 时块通不过渲染层校验 → 不写进历史。
    case snapshotRejected(String)
    /// 反馈信号指向的组件 ID 既不在本轮的 `trace` 里，也不在账本里（未知组件）。
    case unknownFeedbackTarget(String)

    var description: String {
        switch self {
        case let .internalInconsistency(d): return "[一致性] \(d)"
        case let .snapshotRejected(d): return "[快照] 拒绝写入：\(d)"
        case let .unknownFeedbackTarget(id):
            return "[反馈] 组件 ID 未知，拒绝落分：\(id)（既不在 trace 里，账本里也没有它）"
        }
    }
}

