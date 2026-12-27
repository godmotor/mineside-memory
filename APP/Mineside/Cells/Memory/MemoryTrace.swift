import Foundation

// MARK: - 每轮一行的记忆链路埋点（六段）

/// `memory_trace.jsonl`：**一轮对话一行、六段可归因**的记忆链路埋点。
///
/// 为什么需要它（`docs/engineering/TRACE-memory.md` §0）：
/// 现在每轮只记两个跟记忆有关的数（`memoryFacts` / `retrievalHits`），于是
/// 「它为什么没记住」「它为什么没答出来」**无法定位**——是没抽到、还是抽到没入库？
/// 是检索不到、还是被闸门拦了？本文件把中间量补齐，**不改任何判定逻辑**，只让它们吐数字。
///
/// 三条纪律：
/// 1. **隐私**：只记数字与**限长样本片段**（≤40 字），不记整段对话——与「音频不落盘」同一条线；
/// 2. **埋点绝不拖垮聊天**：写盘走串行队列 + `try?`，异常只 NSLog（与 `MetricsRecorder` 同）；
/// 3. **六段是一份记录不是六条记录**：`in` 在发送那一刻就有，其余五段在轮末补齐，
///    所以是「同一个对象被多处依次填」，不是六个各自落盘的东西。
///
/// 与 `MetricsRecorder` 的分工：`metrics.jsonl` 管**延迟/错误**口径（不动），
/// 本文件管**记忆链路**口径；两者共用一轮的 `turn` 与 `traceId`。
enum MemoryTrace {

    static let fileName = "memory_trace.jsonl"

    /// 样本片段上限（字）。超了截断，末尾加省略号——**只截样本，不截数字**。
    static let sampleLimit = 40

    // MARK: 一行 schema（六段）

    /// ① `in`：发送那一刻的题面统计。**不存原文**，只存四个数/标志。
    struct In: Codable {
        /// 题面字符数（trim 后）。
        var chars = 0
        /// 「内容词」个数（见 `contentTokens`：切词 − 停用词 − 问句脚手架）。
        var qTokens = 0
        /// 题面里有没有时间词（过去指向 / 事件锚 / 弱锚）。
        var hasTimeWord = false
        /// 这一轮像不像「用户在陈述一件关于自己的新事」。**启发式**，定义见 `looksLikeNewFact`。
        var looksLikeNewFact = false
    }

    /// `extract.items[]` 的一项：抽到的一条事实候选。
    struct ExtractItem: Codable {
        var slot: String
        var value: String
        /// 这一条最终落的层（本端侧恒 `fact`——`MemoryContext.remember` 只对事实层调本记录）。
        var layer: String
    }

    /// ② `extract`：抽取段。**「没抽到」比「抽到」更重要**——那才是闭集缺口的样本池。
    struct Extract: Codable {
        var n = 0
        var items: [ExtractItem] = []
        /// 弃权的句子数（抽不到 + 有时间锚但没事实 + 被路由判走）。
        var nUnmatched = 0
        /// 弃权样本（**截断到 40 字**，只留样本不留原文）。
        var unmatched: [String] = []
        /// 拒因直方图：`skip` / `no_slot` / `event_layer` / `routed_away`（含义见 `UnmatchedReason`）。
        var reasons: [String: Int] = [:]

        enum CodingKeys: String, CodingKey {
            case n, items, unmatched, reasons
            case nUnmatched = "n_unmatched"
        }
    }

    /// ③ `store`：写入段。
    struct Store: Codable {
        /// 本轮真落进库的条数（事实层 + 事件层）。
        var written = 0
        /// 幂等写入：同 `fid` 已存在，值没变（不产生新行）。
        var deduped = 0
        /// 版本冲突：同 `slot+entity` 的旧 current 被转 superseded。
        var conflict = 0
        /// 各层条数（`fact` / `event`）。
        var layers: [String: Int] = [:]
        /// 落到事实层的 fid（去重、保序）。事件层的 id 是 eid，不混进来。
        var factIds: [String] = []
    }

    /// ④ `retrieve`：检索段。字段**同名照搬** Python 参考实现（`DevelopTools/rag/index/retrieve.py`
    /// 的 `last_stats`），避免两边口径漂移。
    ///
    /// ⚠️ **这一段的可选字段必须用 `encodeIfPresent` 之外的写法显式写 null**（见下面 `encode`）：
    /// Swift 的 `Codable` 对 `nil` 可选字段**默认整键省略**，于是盘上
    /// 「字段不存在」与「字段是 null」长得一模一样——而这在埋点里是**两种不同的坏法**：
    /// 「我们量到了、值为空」（如 `maxCos`：端侧没有稠密臂）vs「压根没接上这个字段」。
    /// 分不开就没法拿 trace 判"哪一段没接"。
    struct Retrieve: Codable {
        /// 候选数（字面 BM25 ∪ 槽位计划）。
        var candidates = 0
        /// 被 C1 剔掉的过时候选数。
        var droppedStale = 0
        /// 被 C2 相关性闸门 + 库外成员资格否决剔掉的候选数。
        var droppedGate = 0
        /// 候选里的最大覆盖率（判「为何 0 条」用）。
        var maxCov = 0.0
        /// 候选里的最大语义余弦。**本端侧没有稠密臂 → 恒 nil**，不拿 0 或 −1 冒充。
        var maxCos: Double? = nil
        /// 闸门阈值（生效的那个）。
        var gateCovMin = 0.0
        var gateMode = "literal"
        /// 查询内容词数（0 → 必然全剔，fail-closed）。
        var nQueryTokens = 0
        /// 库外否决理由：`compose_invalid` / `qualifier_not_instantiated` /
        /// `composed_not_instantiated` / `exact_not_instantiated`；**nil = 没否决**。
        /// 注意「弃权」不等于「库外」——拿不到证据就不否决。
        var veto: String? = nil
        /// 过闸**并真的进了 `[检索结果]`** 的条数（裁剪到 topK **之后**）= 既有 `retrievalHits` 口径。
        ///
        /// ⚠️ 与 Python `n_kept` **口径不同**：那边是 `len(out)`，**裁剪到 top_k 之前**。
        /// 这里刻意取裁剪之后——因为它要能跟 `metrics.jsonl` 的 `retrievalHits`（也是裁剪后）
        /// 对上，而 `TRACE-memory.md` §3 那两条判据问的正是"喂进 prompt 的有几条没答出来"。
        var kept = 0
        /// 组装进 prompt 的事实层 fid。
        var factIds: [String] = []

        enum CodingKeys: String, CodingKey {
            case candidates, veto, kept, factIds
            case droppedStale, droppedGate, maxCov, maxCos, gateCovMin, gateMode, nQueryTokens
        }

        /// 手写：**可选字段显式写 null 而不是省键**（理由见类型注释）。
        /// 只有这两个字段是可选的（`maxCos` / `veto`），其余走合成的 `encode`。
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(candidates, forKey: .candidates)
            try c.encode(droppedStale, forKey: .droppedStale)
            try c.encode(droppedGate, forKey: .droppedGate)
            try c.encode(maxCov, forKey: .maxCov)
            try c.encode(gateCovMin, forKey: .gateCovMin)
            try c.encode(gateMode, forKey: .gateMode)
            try c.encode(nQueryTokens, forKey: .nQueryTokens)
            try c.encode(kept, forKey: .kept)
            try c.encode(factIds, forKey: .factIds)
            // 显式编码（`encode(_:forKey:)` 对 `Double?` 会写 null 而不是省键）
            try c.encode(maxCos, forKey: .maxCos)
            try c.encode(veto, forKey: .veto)
        }
    }

    /// ⑤ `prompt`：组装段。
    struct Prompt: Codable {
        /// 整条 prompt 字符数。
        var chars = 0
        /// `<记忆>` 块正文字符数（与 F2 的「prompt 有界」判据同口径）。
        var memoryChars = 0
        /// `[检索结果]` 段里的**事实**条数。
        var facts = 0
        /// `<记忆>` 块里的摘要行数。
        var summaryLines = 0
        /// token 估算（中英混排的粗估，见 `estimateTokens`）。
        var estTokens = 0
    }

    /// ⑥ `gen`：生成段。前三个复用既有埋点位置，`citedFactIds` 是补的。
    struct Gen: Codable {
        var ttftMs: Double? = nil
        var totalMs = 0.0
        var chars = 0
        /// 回复里**引用了**哪些事实（与 `prompt.facts` 的那批 fid 求交）。
        /// 判定见 `citationHit`——词面求交，**保守**：宁可判"没引用"，不虚报"用了记忆"。
        var citedFactIds: [String] = []
    }

    struct Trace: Codable {
        var ts = ""
        var characterId = ""
        var turn = 0
        var traceId = ""
        var `in`: In = In()
        var extract: Extract = Extract()
        var store: Store = Store()
        var retrieve: Retrieve = Retrieve()
        var prompt: Prompt = Prompt()
        var gen: Gen = Gen()
    }

    /// 六段的键名（顺序即 schema 顺序）。验收台按它逐段断言——
    /// 「只断言文件存在」是没用的，缺哪一段必须能指名。
    static let sections = ["in", "extract", "store", "retrieve", "prompt", "gen"]

    // MARK: - 未命中的拒因

    /// 「一句话为什么没进事实层」——归因 1（`extract.n == 0 && n_unmatched > 0`）的细分。
    enum UnmatchedReason: String, CaseIterable {
        /// 抽取器整体弃权（疑问句 / 过长 / 含假设词）。
        case skipped = "skip"
        /// 两条路径都走完，没对上闭集槽位——**闭集缺口的正身**。
        case noSlot = "no_slot"
        /// 没抽到事实，但命中时间锚 → 进事件层（**不是漏**，是走对了另一层）。
        case eventLayer = "event_layer"
        /// 抽到了但路由判它不进事实层（生产路径不会发生，注入故障时才出现）。
        case routedAway = "routed_away"
    }

    // MARK: - 题面统计（`in` 段）

    /// 问句脚手架 / 停用词：**判定用**，与 `DevelopTools/rag/index/retrieve.py`
    /// 的 `STOP` + `GATE_SCAFFOLD` 同源（宁可少算，不虚高内容词数）。
    static let stopWords: Set<String> = [
        "的", "了", "是", "我", "你", "他", "她", "它", "啊", "吗", "呢", "吧", "呀", "嘛",
        "和", "与", "在", "有", "什么", "怎么", "哪些", "哪个", "一下", "帮", "回忆", "记得",
        "还", "就", "都", "很", "挺", "会", "能", "要", "想", "说", "过", "个", "之", "于",
        "把", "被", "给", "对", "从", "到", "而", "并", "或",
        "我想", "问下", "请问", "告诉", "看看", "的话",
        "以前", "之前", "原来", "曾经", "当时", "过去",
    ]

    /// 标点（整条都是标点的"词"不算内容词）。
    private static let punct = Set("？?！!，,。.、；;：:（）()「」\"' \n\r\t—-…~～")

    /// 内容词：**按 2-gram 滑窗**切（本端侧没有 jieba，用字符 bigram 是与
    /// `MemoryStore.trigrams` 同族的口径）。停用词/纯标点/超长片段丢掉。
    ///
    /// 它只用来**计数与算覆盖率**，不参与任何判定——口径选粗一点不改变系统行为。
    static func contentTokens(_ q: String) -> [String] {
        let chars = Array(q.trimmingCharacters(in: .whitespacesAndNewlines)).filter { !punct.contains($0) }
        guard chars.count >= 2 else { return [] }
        var out: [String] = []
        var seen = Set<String>()
        for i in 0...(chars.count - 2) {
            let t = String(chars[i..<(i + 2)])
            if stopWords.contains(t) { continue }
            if seen.insert(t).inserted { out.append(t) }
        }
        return out
    }

    /// 题面里的时间词：过去指向（`parseTemporal` 那一组）+ 事件锚 + 弱锚。
    static func hasTimeWord(_ q: String) -> Bool {
        let t = SlotResolver.normalize(q)
        let past = ["以前", "之前", "原来", "曾经", "当时", "过去", "小时候", "上学时"]
        if past.contains(where: { t.contains($0) }) { return true }
        if EventExtractor.anchors.contains(where: { t.contains($0) }) { return true }
        return EventExtractor.weakAnchors.contains(where: { t.contains($0) })
    }

    /// 疑问句（与 `FactExtractor.shouldSkip` 的问句那一半同口径）。
    static func isQuestion(_ q: String) -> Bool {
        let t = q.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.contains("？") || t.contains("?") { return true }
        if t.contains("吗") && !t.contains("是") { return true }
        let tail = t.trimmingCharacters(in: CharacterSet(charactersIn: "。！!～~"))
        let tails = ["什么", "啥", "哪", "哪个", "哪些", "多少", "几", "吗", "呢",
                     "是谁", "在哪", "咋样", "怎样", "怎么样"]
        if tails.contains(where: { tail.hasSuffix($0) }) { return true }
        let phrases = ["是什么", "是哪", "叫什么", "是多少", "什么时候", "在哪里", "有没有", "还记得"]
        return phrases.contains(where: { t.contains($0) })
    }

    /// 「这一轮像不像用户在陈述一件关于自己的新事」。
    ///
    /// **这是启发式，不是判定**，用途只有一个：`jq 'select(.in.looksLikeNewFact and .extract.n == 0)'`
    /// 能把「说了新事却一条没抽到」的轮次捞出来当闭集缺口的样本池。
    ///
    /// 判据（陈述句 + 第一人称 + 任意一条"关于自己"的证据）：
    /// 属性词命中 / 闭集槽位标签命中 / 值→客体命中 / 时间锚命中 / 出现「…是<≥2字值>」句式。
    ///
    /// ⚠️ **它的已知盲区正是归因 1 本身**：一句完全落在闭集外、又没有属性词的陈述
    /// （「我常喝的奶茶口味是桂花酒酿」——「常喝」不在属性词表里）只能靠最后那条
    /// 「是+值」句式捞到。没有那条句式时会漏判 —— 漏判只让**样本池少一条**，
    /// 不影响归因（归因看的是 `extract.n == 0 && n_unmatched > 0`）。
    static func looksLikeNewFact(_ q: String) -> Bool {
        let raw = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !isQuestion(raw) else { return false }
        guard raw.contains("我") || raw.contains("咱") else { return false }
        let t = SlotResolver.normalize(raw)
        let tax = MemoryTaxonomy.shared
        if !SlotResolver.attrHits(t).isEmpty { return true }
        if !SlotResolver.objectHits(t, tax: tax).isEmpty { return true }
        if EventExtractor.timeAnchor(in: raw) != nil { return true }
        if let tax, tax.longestLabel(in: t) != nil { return true }
        // 「…是<≥2 字的值>」句式：兜住「属性词表里没有的说法」
        if let r = t.range(of: "是") {
            let v = t[r.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "。！!～~"))
            if v.count >= 2 { return true }
        }
        return false
    }

    // MARK: - token 估算

    /// prompt 的 token 粗估：CJK 1 字 ≈ 1 token，其余按 4 字符 ≈ 1 token。
    /// **是估算**，用于「prompt 有没有顶到窗口」的粗看，不用于任何判定。
    static func estimateTokens(_ text: String) -> Int {
        var cjk = 0
        var other = 0
        for u in text.unicodeScalars {
            if (0x3000...0x9FFF).contains(u.value) || (0xFF00...0xFFEF).contains(u.value) { cjk += 1 }
            else { other += 1 }
        }
        return cjk + (other + 3) / 4
    }

    // MARK: - 引用判定（`gen.citedFactIds`）

    /// 回复有没有**引用**这条事实。
    ///
    /// 判据（保守，宁可判"没引用"）：回复里出现了
    /// ①事实的**值**（≥2 字，整段包含），或 ②槽位标签（≥3 字，避开「水果」这种会误撞的短标签）。
    /// 值'苦瓜'出现在回复里 = 模型把这条记忆说出来了。
    ///
    /// ⚠️ **词面命中 ≠ 因果**：模型完全可能自己说"苦瓜"而与 prompt 无关。
    /// 这条只能说明「回复里出现了这条记忆的内容」，**不能**单独证明"模型用了记忆"；
    /// 要证因果得做 prompt 消融。`TRACE-memory.md` §3 那条判据（`prompt.facts > 0 && 重合为 0`）
    /// 的方向是**反的**——它判的是"没引用"，那一侧不会被词面误报。
    static func citationHit(reply: String, value: String, slotLabel: String) -> Bool {
        if value.count >= 2, reply.contains(value) { return true }
        if slotLabel.count >= 3, reply.contains(slotLabel) { return true }
        return false
    }

    // MARK: - 截断

    /// 样本片段：截到 `sampleLimit` 字，超长加省略号。
    static func sample(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        return t.count <= sampleLimit ? t : String(t.prefix(sampleLimit)) + "…"
    }

    // MARK: - 当前轮的累积器（跨模块取数的落点）

    private static let currentLock = NSLock()
    private static var _current: MemoryTraceReporter?

    /// 本轮正在攒的那条 trace。
    ///
    /// **为什么是全局**：抽取器/检索器/库都不该知道「现在在第几轮、台子叫什么」——
    /// 把 reporter 顺着 6 个签名传下去会把埋点变成它们的参数。所以做成
    /// 「发送那一刻设、轮末清」的**同步作用域变量**（与 `MemoryRegistry.rootOverride` 同族写法）。
    /// 不在轮内时恒为 nil，各处埋点自然退化成 no-op。
    static var current: MemoryTraceReporter? {
        get { currentLock.lock(); defer { currentLock.unlock() }; return _current }
        set { currentLock.lock(); _current = newValue; currentLock.unlock() }
    }
}

// MARK: - 一轮 trace 的累积器

/// 一轮问答的六段累积器。六处（in / extract / store / retrieve / prompt / gen）各填自己那段，
/// **只有一处** `emit()` 落盘——这样一行 JSON 天然是完整的。
final class MemoryTraceReporter {

    private let lock = NSLock()
    private var _trace: MemoryTrace.Trace
    private var emitted = false

    init(characterId: UUID, ts: String = MemoryTrace_now()) {
        _trace = MemoryTrace.Trace()
        _trace.characterId = characterId.uuidString
        _trace.ts = ts
    }

    var trace: MemoryTrace.Trace {
        lock.lock(); defer { lock.unlock() }
        return _trace
    }

    /// 改一段（按段的粒度改，不整体替换——两处同时写不会互相盖掉）。
    func update(_ body: (inout MemoryTrace.Trace) -> Void) {
        lock.lock()
        body(&_trace)
        lock.unlock()
    }

    // MARK: 六个填充入口（调用方按自己的段挑一个）

    /// ① 发送那一刻。
    func recordIn(question: String) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        update {
            $0.`in`.chars = q.count
            $0.`in`.qTokens = MemoryTrace.contentTokens(q).count
            $0.`in`.hasTimeWord = MemoryTrace.hasTimeWord(q)
            $0.`in`.looksLikeNewFact = MemoryTrace.looksLikeNewFact(q)
        }
    }

    /// ② 抽到一条事实候选。`layer` 由调用方给（路由判完才知道）。
    func recordExtracted(slot: String, value: String, layer: String) {
        update {
            $0.extract.n += 1
            $0.extract.items.append(MemoryTrace.ExtractItem(slot: slot, value: value, layer: layer))
        }
    }

    /// ② 一句话一条事实都没抽到（或抽到却没进事实层）。**样本截断 40 字**。
    func recordUnmatched(text: String, reason: MemoryTrace.UnmatchedReason) {
        update {
            $0.extract.nUnmatched += 1
            let s = MemoryTrace.sample(text)
            if $0.extract.unmatched.count < 20 { $0.extract.unmatched.append(s) }
            $0.extract.reasons[reason.rawValue, default: 0] += 1
        }
    }

    /// ③ 一条事实写进库。`deduped` / `conflict` 由写路径给出。
    func recordStoredFact(fid: String, layer: String, deduped: Bool, conflict: Bool) {
        update {
            $0.store.written += 1
            if deduped { $0.store.deduped += 1 }
            if conflict { $0.store.conflict += 1 }
            $0.store.layers[layer, default: 0] += 1
            if layer == "fact", !$0.store.factIds.contains(fid) { $0.store.factIds.append(fid) }
        }
    }

    /// ③ 一条事件写进库。
    func recordStoredEvent(layer: String) {
        update {
            $0.store.written += 1
            $0.store.layers[layer, default: 0] += 1
        }
    }

    /// ④ 检索段的中间量（`MemoryRetriever.retrieve` 直接填整段）。
    func recordRetrieve(_ stats: MemoryTrace.Retrieve) {
        update { $0.retrieve = stats }
    }

    /// ⑤ prompt 组装段的数字。
    ///
    /// `text` 是**整条 prompt 原文**（只用来估 token，**不落盘**——落盘的只有
    /// `chars`/`memoryChars` 两个长度）。传原文而不是传长度，是因为 `estimateTokens`
    /// 对 CJK 与非 CJK 的算法不同：拿长度造一个等长串再估，等于当成全 ASCII，中文会差 3 倍。
    func recordPrompt(chars: Int, text: String, memoryChars: Int, facts: Int, summaryLines: Int) {
        let est = MemoryTrace.estimateTokens(text)
        update {
            $0.prompt.chars = chars
            $0.prompt.memoryChars = memoryChars
            $0.prompt.facts = facts
            $0.prompt.summaryLines = summaryLines
            $0.prompt.estTokens = est
        }
    }

    /// ⑥ 生成段。`citedFactIds` 由调用方算好（它要回复文本，只有发送路径有）。
    func recordGen(ttftMs: Double?, totalMs: Double, chars: Int, citedFactIds: [String]) {
        update {
            $0.gen.ttftMs = ttftMs
            $0.gen.totalMs = totalMs
            $0.gen.chars = chars
            $0.gen.citedFactIds = citedFactIds
        }
    }

    /// 轮号（与 `metrics.jsonl` 同一轮同一个号——两边的 turn 必须能对上）。
    func assignTurn(_ turn: Int) { update { $0.turn = turn; $0.traceId = "t-\(turn)" } }

    /// 落盘。**幂等**：同一个 reporter 只写一行，重复调不会写重。
    @discardableResult
    func emit() -> Bool {
        lock.lock()
        guard !emitted else { lock.unlock(); return false }
        emitted = true
        let t = _trace
        lock.unlock()
        MemoryTraceLedger.shared.append(t)
        return true
    }
}

/// `ISO8601DateFormatter` 每次新建不便宜，trace 的 ts 走这个。
func MemoryTrace_now(_ d: Date = Date()) -> String { MetricsRecorder.iso(d) }

// MARK: - 落盘

/// `memory_trace.jsonl` 的写入器：append-only、串行队列、失败只 NSLog。
/// 与 `MetricsRecorder` 的落盘约定一致（同一目录、同一行一条），只是**另一个文件**——
/// 因为它是 `metrics.jsonl` 的**超集口径**且每行结构不同，混在一个文件里会让
/// 「按 Turn 解析」的老读法把 trace 行误读成坏行（本仓在 `metrics.jsonl` 上已经踩过
/// 「多记录混写」这一次，见 `speech first_audio` 那条）。
final class MemoryTraceLedger {

    static let shared = MemoryTraceLedger()

    /// 验收台钩子：非 nil 时埋点文件落在该目录。生产恒为 nil。
    static var rootOverride: URL?

    static var fileName: String { MemoryTrace.fileName }

    private let queue = DispatchQueue(label: "mineside.memorytrace")

    var fileURL: URL {
        let dir = Self.rootOverride ?? PersistenceStore.rootURL
        return dir.appendingPathComponent(Self.fileName)
    }

    private init() {}

    func append(_ trace: MemoryTrace.Trace) {
        let url = fileURL
        queue.async {
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(trace)
                data.append(0x0A)
                let fm = FileManager.default
                let dir = url.deletingLastPathComponent()
                if !fm.fileExists(atPath: dir.path) {
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                NSLog("[MemoryTrace] 埋点写入失败（不影响聊天）：\(error.localizedDescription)")
            }
        }
    }

    /// 写盘是异步的。**验收台读文件前必须调它**——否则会读到"还没写进去"然后误判。
    /// 与 `MetricsRecorder.flush()` 同一条纪律。生产不用。
    func flush() { queue.sync {} }

    // MARK: 读（验收台 / 调试面板）

    /// 解析出来的行。**解不动的行照样计入 `invalid`**，不会被静默丢掉——
    /// 「文件长出来了但每行都解不动」和「文件没长出来」是两种不同的坏法，要能分开看。
    func loadAll() -> (rows: [MemoryTrace.Trace], invalid: Int) {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return ([], 0) }
        let decoder = JSONDecoder()
        var rows: [MemoryTrace.Trace] = []
        var invalid = 0
        for line in text.split(separator: "\n") where !line.isEmpty {
            if let t = try? decoder.decode(MemoryTrace.Trace.self, from: Data(line.utf8)) {
                rows.append(t)
            } else {
                invalid += 1
            }
        }
        return (rows, invalid)
    }

    func last() -> MemoryTrace.Trace? { loadAll().rows.last }

    /// 从**原始文本**里抽一行一行的 JSON 对象（不做 Codable 解码）。
    /// 给「六段齐不齐」这类**存在性**断言用：`Codable` 会把缺失字段补成默认值，
    /// 于是「字段被写空」在解码后看不出来。台子的反向自检要靠它。
    func rawObjects() -> [[String: Any]] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return obj
        }
    }

    /// 清空（验收台每段从干净态起跑；生产**没有**任何调用点）。
    func reset() { try? FileManager.default.removeItem(at: fileURL) }
}
