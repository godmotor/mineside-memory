import Foundation

// MARK: - 反馈信号

/// 下游反馈（spec §7「加分/减分到对应记忆条目或规则」）。
///
/// `trace == memory_refs ∪ rules` 这条恒等式让「本轮模型看到了哪些组件」是可量的；
/// 本类型把「这轮结果好不好」落成**每个被 trace 到的组件的分数变化**。
enum FeedbackSignal: String, Equatable, CaseIterable {

    /// 👍。
    case thumbsUp = "thumbs_up"
    /// 👎。
    case thumbsDown = "thumbs_down"

    /// 本信号的分数增量。**全表就这两个数**，改这里就改全部。
    var delta: Double {
        switch self {
        case .thumbsUp: return +1.0
        case .thumbsDown: return -1.0
        }
    }
}

/// 一个组件被落下的分。
struct ComponentScoreChange: Equatable {

    /// 组件 ID（`mem` / `rule` 前缀或裸 fid 都可能 —— 契约 §6.6 **不锁前缀**）。
    var id: String
    /// 组件类型：`memory` / `rule`。从**它当初被 trace 进来时的来源**判定，不猜前缀。
    var kind: RetrievedItem.Source
    /// 本次变化量。
    var delta: Double
    /// 变化后的累计分。
    var scoreAfter: Double
    /// 累计被喂进 prompt 的次数。
    var injections: Int
    /// 累计 👍 / 👎 次数。
    var ups: Int
    var downs: Int
}

// MARK: - 账本

/// `trace` 记账与归因。
///
/// ## 命中的判据是「在不在 trace 里」，不是「像不像」
///
/// `attributeFeedback(traceIds:signal:)` **只**给 `traceIds` 里的 ID 落分。
/// 不在里面的 ID 会被单独收进 `unattributed`，并且（`strict` 时）抛错。
///
/// 为什么不「宽松地按前缀猜」：本仓量过，**词面/语义相似度都分不开「同主题」与「就是这条」**
/// —— 正例最小重叠 0、负例最大重叠 6；三个余弦信号漏网 300/291/更差。
/// 「库外」是**成员资格**问题，不是相似度问题。所以归因必须按**本轮真的喂进去的那张名单**
/// 做集合判定，任何「看起来相关就给它落分」的写法都会把分撒到无关组件上。
///
/// ## 为什么要记 `injections`
///
/// 一个组件被喂了 50 次、每次都被 👍，与被喂了 1 次就被 👍，含义完全不同。
/// 只落总分的话这两种情况在盘上长得一样。所以次数与分数一起记。
final class TraceLedger {

    private let lock = NSLock()
    private var table: [String: ComponentScoreChange] = [:]

    /// 反馈指向的 ID 不在本轮 trace 里时，是抛错还是只记账。
    /// 默认 `true`（抛）——静默丢一条反馈等于「反馈机制看着在工作、其实没落分」。
    var strict: Bool

    init(strict: Bool = true) { self.strict = strict }

    /// 一轮注入：把本轮 `trace` 里的每个 ID 记一次「被喂过」。
    ///
    /// 它**不改分**。🎯 注入与反馈是两件事，混在一起就分不出「这分是模型答得好挣的」
    /// 还是「喂得勤攒的」。
    func noteInjection(traceIds: [String], kinds: [String: RetrievedItem.Source] = [:]) {
        lock.lock(); defer { lock.unlock() }
        for id in traceIds {
            var e = table[id] ?? ComponentScoreChange(
                id: id, kind: kinds[id] ?? Self.guessKind(id), delta: 0,
                scoreAfter: 0, injections: 0, ups: 0, downs: 0)
            e.injections += 1
            table[id] = e
        }
    }

    /// 把一次反馈落到 `traceIds` 里的每个组件上。
    ///
    /// - Parameters:
    ///   - traceIds: **本轮状态块 `trace` 字段的原样内容**。顺序稳定、已去重。
    ///   - signal: 👍 / 👎。
    ///   - kinds: 每个 ID 的来源（`memory` / `rule`）。缺的按形状猜（见 `guessKind`）。
    /// - Returns: 每个**被落分**组件的变化，顺序 = `traceIds` 的顺序（可对拍）。
    /// - Throws: `strict` 且存在不在 trace 里的 ID 时抛 `unknownFeedbackTarget`。
    ///
    /// ⚠️ `traceIds` 里的重复项只算一次（trace 本身应已去重，但归因不该因为调用方
    /// 手滑传了重复就给人落两次分）；空的 `traceIds` 是**合法**输入 ——
    /// 「本轮没有注入任何组件」时反馈无处可落，返回空数组而不是抛。
    @discardableResult
    func attributeFeedback(traceIds: [String],
                           signal: FeedbackSignal,
                           kinds: [String: RetrievedItem.Source] = [:]) throws -> [ComponentScoreChange] {
        let targets = StateBlockRenderer.dedupe(traceIds)

        lock.lock(); defer { lock.unlock() }

        // 先把「有没有未知组件」判完，再落任何分。
        // 判一条落一条的话，中途抛错会留下**落了一半**的局面——
        // 「反馈要么全落、要么一条不落」比「尽量多落」更好断言，也更好回放。
        let unknown = targets.filter { table[$0] == nil }
        if !unknown.isEmpty, strict {
            throw StateBlockUpdaterError.unknownFeedbackTarget(unknown.joined(separator: ","))
        }

        var out: [ComponentScoreChange] = []
        for id in targets {
            guard var e = table[id] else { continue }        // 非 strict：只跳过，不落分
            e.delta = signal.delta
            e.scoreAfter += signal.delta
            if signal == .thumbsUp { e.ups += 1 } else { e.downs += 1 }
            table[id] = e
            out.append(e)
        }
        return out
    }

    /// 某个组件当前的账（没记过 → `nil`）。
    func entry(_ id: String) -> ComponentScoreChange? {
        lock.lock(); defer { lock.unlock() }
        return table[id]
    }

    /// 全部账目，**按 ID 排序**（字典遍历序不稳定，落盘/对拍都得先定序）。
    func allEntries() -> [ComponentScoreChange] {
        lock.lock(); defer { lock.unlock() }
        return table.values.sorted { $0.id < $1.id }
    }

    /// 从**形状**猜来源。只用于「调用方没告诉我们这 ID 是哪来的」这一种情况。
    ///
    /// 猜的依据是**仓库既有的两种形状**：`m` + 16 位十六进制（`MemoryStore.makeFid`）、
    /// `rule-` 前缀（spec §3 示例）。猜不出来归 `memory` —— 默认值必须是「最保守的那个」，
    /// 而这里 memory 是主路径。
    static func guessKind(_ id: String) -> RetrievedItem.Source {
        if id.hasPrefix("rule-") || id.hasPrefix("r-") { return .rule }
        return .memory
    }

    /// 清空。
    func reset() {
        lock.lock(); table.removeAll(); lock.unlock()
    }
}

// MARK: - 快照

/// 会话历史里的**唯一**状态块快照位（spec §5：「旧块不保留在历史里
/// ——历史里只有一次状态块快照，用于 continuity 可回溯」）。
///
/// ## 为什么是「一个槽」而不是「一串」
///
/// spec §2 的硬约束是「状态块永远在历史之后、紧跟其后，是 prompt 的最后一块结构」，
/// 且 §5 明说历史里只有**一次**快照。于是历史里出现两个块 = 结构约束被破坏。
/// 本类型把这条约束做成**类型层面的事实**：`snapshot` 是单值，不是数组，
/// 想往里塞第二个只能覆盖第一个。
///
/// ## 为什么 `saveSnapshot` 还要 throw
///
/// 因为「覆盖」也得是覆盖一个**合法**的块。写进历史的块如果通不过渲染层的校验，
/// 那条历史就是坏的 —— 存进去等于把「结构约束破坏」推迟到读的时候才发现。
/// 校验用渲染层自己的解析器（`renderUntrimmed` → `parse`），不另写一份。
final class StateBlockSnapshotStore {

    /// 一次快照。
    struct Snapshot: Equatable {
        /// 快照时刻（RFC3339），取自块的 `ts`。
        var ts: String
        /// 快照对应的**渲染后**文本（可直接比对、可落盘、可回读）。
        var blockText: String?
        /// 机器状态（亲密度账本等）。本层落盘用。
        var machineState: IntimacyMachineState?
    }

    private let lock = NSLock()
    /// 单值槽 —— 这就是「同一会话历史里只含一个状态块快照」这条性质本身。
    private var slot: Snapshot?

    init() {}

    /// 写入/覆盖快照。
    ///
    /// - Throws: `snapshotRejected` —— 块通不过渲染层的取值/一致性校验时**拒绝写入**，
    ///   并保留上一版快照（回退链的语义与渲染层一致：坏的那一版不该顶掉好的那一版）。
    @discardableResult
    func saveSnapshot(_ block: StateBlock, machineState: IntimacyMachineState? = nil) throws -> Snapshot {
        // 先过渲染层的唯一校验器（renderUntrimmed 内含校验 + 回读自检）
        let text: String
        do {
            text = try StateBlockRenderer.renderUntrimmed(block)
            _ = try StateBlockRenderer.parse(text)
        } catch {
            throw StateBlockUpdaterError.snapshotRejected(
                (error as? StateBlockRenderError)?.description ?? "\(error)")
        }
        let snap = Snapshot(ts: block.ts, blockText: text, machineState: machineState)
        lock.lock(); slot = snap; lock.unlock()
        return snap
    }

    /// 读当前快照（无 → `nil`）。
    func loadSnapshot() -> Snapshot? {
        lock.lock(); defer { lock.unlock() }
        return slot
    }

    /// 快照对应的块（回读）。用渲染层的解析器，不另写一份。
    func loadSnapshotBlock() -> StateBlock? {
        guard let text = loadSnapshot()?.blockText else { return nil }
        return try? StateBlockRenderer.parse(text)
    }

    /// 历史里**有几个**状态块快照。
    ///
    /// 恒为 `0` 或 `1` —— 这是类型本身保证的（单值槽）。留成方法是为了让判据
    /// 「同一会话历史里只含一个状态块快照」**能直接读这个数**，而不是靠扫文本找标记。
    /// 两种写法看着等价，但扫文本那条会把「块内容里恰好含标记」（本该被渲染层拒掉）
    /// 也算成一个块，于是判据的分子被污染。
    var snapshotCountInHistory: Int { loadSnapshot() == nil ? 0 : 1 }

    /// 清空（新会话）。
    func clear() {
        lock.lock(); slot = nil; lock.unlock()
    }
}

extension StateBlockSnapshotStore.Snapshot: Codable {
    enum CodingKeys: String, CodingKey {
        case ts
        case blockText = "block_text"
        case machineState = "machine_state"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ts = try c.decodeIfPresent(String.self, forKey: .ts) ?? ""
        blockText = try c.decodeIfPresent(String.self, forKey: .blockText)
        machineState = try c.decodeIfPresent(IntimacyMachineState.self, forKey: .machineState)
    }

    /// 手写逐键写，**两个可空字段显式写 `null`**（不用 `encodeIfPresent`）。
    ///
    /// 与契约 §1 同一条纪律：读盘的人要能分清
    /// 「这一版真的没有机器状态」与「写的时候这个键根本没接上」。
    /// 本仓踩过（`Codable 省掉 nil 键`）：两者在盘上长得一模一样。
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ts, forKey: .ts)
        try c.encode(blockText, forKey: .blockText)
        try c.encode(machineState, forKey: .machineState)
    }
}

// MARK: - 会话历史（把「只有一个快照」验证到历史串上）

/// 一个最小的「只追加」会话历史，**状态块不在其中**。
///
/// spec §2 的结构是：
///
/// ```
/// [system 骨架] [会话历史] [STATE_BLOCK] [尾部指令区]
/// ```
///
/// 状态块**不在历史里**，它在历史之后。历史里那「一次状态块快照」指的是
/// **用于 continuity 可回溯**的那一份（`StateBlockSnapshotStore` 持有），
/// 不是被 append 进轮次流的块。
///
/// 本类型存在的唯一理由：让「历史里**不含**状态块」这条判据有一个**真的历史**去断言。
/// 它的 append 会把用户输入里的伪造 `[STATE_BLOCK]` 清洗掉（spec §8.2），
/// 于是「用户伪造一个块骗进历史」也在这一层被挡住。
struct SessionHistory {

    /// 只追加的轮次。
    private(set) var turns: [String] = []
    /// 上限（spec §2「最多 N 轮」）。默认 8。
    var limit: Int = 8

    init(limit: Int = 8) { self.limit = limit }

    /// 追加一轮（用户输入会被清洗）。
    mutating func append(userTurn: String) {
        let clean = StateBlockRenderer.sanitizeUserText(userTurn)
        turns.append(clean)
        if turns.count > limit { turns.removeFirst(turns.count - limit) }
    }

    /// 历史串（实际会进 prompt 的那部分）。
    var text: String { turns.joined(separator: "\n") }

    /// 历史里出现了几次**真正的**包裹标记（恒 `0`：状态块不在历史里，
    /// 而用户输入里伪造的标记已被清洗）。
    var stateBlockMarkersInHistory: Int {
        var n = 0
        var i = text.startIndex
        while let r = text.range(of: StateBlockContract.openTag, range: i..<text.endIndex) {
            n += 1
            i = r.upperBound
        }
        return n
    }
}
