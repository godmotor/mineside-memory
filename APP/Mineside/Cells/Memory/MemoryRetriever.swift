import Foundation

/// 端侧记忆检索器：查询解析（实体/槽位/时间指向/类别线索）+ FTS5 BM25 + 加成排序。
///
/// 与 Python 参考实现（`DevelopTools/rag/index/retrieve.py`）同口径：
///   score = bm25_rank_score + entity_boost + slot_boost + temporal/status 修正
/// 三点关键语义（都来自实测）：
///   1. **实体解析看「离槽位标签最近的主体标记」**——否则「帮我回忆一下，你…」里的「我」
///      会把 Selen 的事实误判成用户的事实（实体混淆率从 18% 降到 4%）；
///   2. **时间指向**（以前/小时候/曾经）应命中 superseded 版本，否则「以前」永远答成当前值；
///   3. **段长 5 条**：实测同题 16 条 47.5% vs 5 条 75.0%，干扰条数是答案率主因。
///
/// 本端侧实现相对 Python 参考实现多一路**槽位计划（QueryPlan）**：
/// 「我不吃什么」既不含槽位标签、也不含客体名，BM25 的 3-gram 字面召回必然为空
/// （canonical 里写的是「最讨厌的蔬菜——苦瓜」）。这一路用「属性词 × 类别线索」在闭集里
/// 反查出候选槽位再按槽位取事实。它只**追加**候选，得分恒定低于任何 BM25 命中，
/// 因此不会挤掉原有的字面召回结果（这条是回归红线：`DevelopTools/rag/eval/swift_verify.py`
/// 断言 recall@5 ≥ 0.9）。
final class MemoryRetriever {

    struct Hit {
        let fact: MemoryStore.Fact
        let score: Double
    }

    /// 跨层召回的条目：事实层的 `Hit` 只管事实，长程要问的三层由它承载。
    ///
    /// **为什么不改 `Hit`**：`Hit.fact` 是事实层检索对外的既有契约（Python 侧对拍、
    /// 既有验收项都按它断言）。加层就新开一个类型，旧契约一个字不动。
    struct ContextHit {
        enum Kind: String {
            case fact
            case event
            case episode
        }
        let kind: Kind
        let label: String        // 给人看的一级标签（槽位名 / 时间锚 / 轮次区间）
        let text: String         // 检索展开内容：episode 层是完整原文，fact/event 层是行内容
        let at: String?          // 事件层/episode 层有；事实层是 valid_from
        let score: Double
        /// 事实层这条的 `fid`（事件/episode 层为空串）。
        /// 埋点要它把「喂进 prompt 的哪几条」与 `store.factIds` / `gen.citedFactIds` 对上。
        var fid: String = ""
        /// 只对事实层有意义：这条是历史版本（触发时间冲突提示行）。
        var superseded: Bool = false
        /// 事件层来源轮次；episode 锚点用它对齐轮次区间。
        var sourceTurn: Int? = nil
        /// 紧凑模式：episode 只保留与问题最相关的原句，渲染端优先用它替代整块原文。
        var selectedText: String? = nil
        /// episode 的说话人/轮次元数据（用于渲染真实说话人和事件锚点）。
        var userName: String = ""
        var assistantName: String = ""
        var fromTurn: Int = 0
        var toTurn: Int = 0
        var slotsJSON: String = "[]"
    }

    struct Options {
        var topK: Int = 5
        var overFetch: Int = 200
        var entityBoost: Double = 0.25
        var slotBoost: Double = 0.15
        var tokenBudget: Int = 200
        /// **相关性闸门**（O-17）。默认开。关掉它 = 退回「BM25 命中什么就给什么、
        /// 按最新取不设条件」的旧行为——验收台拿这个开关做反例自检。
        var relevanceGate: Bool = true
    }

    /// 问题的「类别线索」：字面 → 客体 kind。用户问「我不吃什么」时唯一能指路的成分。
    /// 只收不会在别处大量误触发的说法（「吃」会出现在「小吃」，但那只出现在**查询**里，
    /// 查询侧多召回几条由 5 条截断和排序兜底，比漏召回便宜）。
    static let kindCues: [(cue: String, kinds: [String])] = [
        ("吃", ["food"]), ("喝", ["drink"]), ("玩", ["media", "activity"]),
        ("听", ["media"]), ("看", ["media"]), ("读", ["media"]),
        ("去", ["place"]), ("逛", ["place"]), ("住", ["place"]),
        ("穿", ["thing"]), ("戴", ["thing"]), ("用", ["thing"]),
        ("运动", ["activity"]), ("旅游", ["place"]), ("养", ["animal", "plant"]),
    ]

    /// 槽位计划：把「没有字面交集」的问题映射回闭集槽位。
    struct QueryPlan {
        var sids: [String] = []
        var entity: String?
        var past: Bool = false
        var attrs: [String] = []
        var kinds: Set<String> = []
        var familyMentionWithoutPreference: Bool = false
    }

    private let store: MemoryStore
    private let options: Options
    private let taxonomy: MemoryTaxonomy?
    private let causalLexicon: CausalLexicon
    private let nameEntities: [(name: String, entity: String)]

    /// 槽位表：从库里读全部标签（3.5 万条）不便宜，所以**懒加载**。
    /// 词典可用时根本不会走到这里（`parseSlot` 直接查词典的首字索引）。
    /// 只有「拿着 fixture 槽位表、没有词典」的离线对拍台才会真正物化它。
    private lazy var slotLabels: [(sid: String, label: String)] = {
        guard let slots = try? store.allSlots() else { return [] }
        return slots.filter { !$0.label.isEmpty }
            .map { ($0.sid, $0.label) }
            .sorted { $0.1.count > $1.1.count }
    }()

    init(store: MemoryStore, options: Options = Options(),
         taxonomy: MemoryTaxonomy? = MemoryTaxonomy.shared) throws {
        self.store = store
        self.options = options
        self.taxonomy = taxonomy
        self.causalLexicon = CausalLexicon.load(directory: MemoryTaxonomy.resourceDirectory)
        self.nameEntities = try store.entityNames()
    }

    // MARK: - 查询解析（对齐 Python 实现）

    /// 槽位：查询里包含的最长槽位标签。
    func parseSlot(_ q: String) -> (sid: String, label: String)? {
        // 词典可用 → 走首字索引（毫秒级）；否则退回全表扫描（离线台的行为）
        if let tax = taxonomy, let label = tax.longestLabel(in: SlotResolver.normalize(q)),
           let sid = tax.labelOf[label] {
            return (sid, label)
        }
        if taxonomy != nil { return nil }
        for s in slotLabels where q.contains(s.label) { return (s.sid, s.label) }
        return nil
    }

    /// 实体：取「离槽位标签最近的」主体标记（人名 / 我 / 你），避免被「帮我回忆」「你还记得」带偏。
    func parseEntity(_ q: String) -> String? {
        if let slot = parseSlot(q), let range = q.range(of: slot.label) {
            let lower = range.lowerBound
            let start = q.index(lower, offsetBy: -16, limitedBy: q.startIndex) ?? q.startIndex
            let prefix = String(q[start..<lower])
            var bestPos = -1
            var best: String?
            for (name, entity) in nameEntities {
                if let r = prefix.range(of: name, options: .backwards) {
                    let pos = prefix.distance(from: prefix.startIndex, to: r.lowerBound)
                    if pos > bestPos { bestPos = pos; best = entity }
                }
            }
            for (marker, entity) in [("我", "user"), ("咱", "user"), ("你", "selen")] {
                if let r = prefix.range(of: marker, options: .backwards) {
                    let pos = prefix.distance(from: prefix.startIndex, to: r.lowerBound)
                    if pos > bestPos { bestPos = pos; best = entity }
                }
            }
            if let best { return best }
        }
        for (name, entity) in nameEntities where q.contains(name) { return entity }
        if q.contains("我") || q.contains("咱") { return "user" }
        if q.contains("你") { return "selen" }
        return nil
    }

    /// 过去指向 → 应命中 superseded 版本。
    func parseTemporal(_ q: String) -> Bool {
        ["以前", "之前", "原来", "曾经", "当时", "过去", "小时候", "童年", "上学时"].contains { q.contains($0) }
    }

    private static let familyMentions: Set<String> = ["家人", "家里人", "爸妈"]
    private static let familyPreferenceSuffixes = ["", "都", "通常"].flatMap { modifier in
        ["喜欢", "偏好", "爱吃", "爱喝", "爱"].map { modifier + $0 }
    }.sorted { $0.count > $1.count }

    /// 写入侧拆分极性后，`不吃` / `不碰` 不再是断言线索（「我不吃苦瓜」不能推出喜好）；
    /// 但查询侧「我不吃什么」仍是在问回避偏好，缺属性词时 plan 会直接召回为空。
    /// 这里只补查询线索，不改写入词表，也不改 `resolve_slot("我不吃什么") == none` 的对拍口径。
    private static let queryAvoidanceCues: [(cue: String, aid: String)] = [
        ("不吃", "hate_most"), ("不碰", "hate_most"),
    ]

    /// 只收紧/补全查询意图，不改写入词表。「和家人参加训练营」不是在问家人的偏好；
    /// 称谓带明确偏好谓词时，按完整短语的长度计分，避免被通用「爱吃」抢成问本人。
    private static func queryAttrHits(_ normalized: String) -> [(score: Double, surface: String, aid: String)] {
        var hits = SlotResolver.attrHits(normalized).compactMap { hit -> (score: Double, surface: String, aid: String)? in
            guard hit.aid == "family_like", familyMentions.contains(hit.surface) else { return hit }
            for suffix in familyPreferenceSuffixes {
                let phrase = hit.surface + suffix
                if normalized.contains(phrase) { return (Double(phrase.count), phrase, hit.aid) }
            }
            return nil
        }
        for item in Self.queryAvoidanceCues where normalized.contains(item.cue) {
            hits.append((Double(item.cue.count), item.cue, item.aid))
        }
        return hits
    }

    /// 槽位计划：「问题问的是哪一类槽位」。没有它，改写后的提问一律召回为空。
    func plan(_ q: String) -> QueryPlan {
        var p = QueryPlan()
        let t = SlotResolver.normalize(q)
        p.entity = parseEntity(q)
        p.past = parseTemporal(q)
        guard let tax = taxonomy else { return p }

        var attrSeen = Set<String>()
        p.attrs = Self.queryAttrHits(t)
            .sorted { $0.score > $1.score }
            .map(\.aid)
            .filter { attrSeen.insert($0).inserted }
        p.familyMentionWithoutPreference = !p.attrs.contains("family_like") && Self.familyMentions.contains(where: t.contains)

        for c in Self.kindCues where t.contains(c.cue) { p.kinds.formUnion(c.kinds) }

        let objs = SlotResolver.objectHits(t, tax: tax).sorted { $0.score > $1.score }
        var sids: [String] = []
        for aid in p.attrs {
            // (a) 问题里点了客体名 → 该客体的槽位（最具体）
            for o in objs {
                if let sid = SlotResolver.qualifiedLookup(tax, aid: aid, oid: o.oid, text: t) {
                    sids.append(sid)
                }
            }
            // (b) 只给了类别 → 该类别的全部槽位
            if !p.kinds.isEmpty {
                sids.append(contentsOf: tax.slots(aid: aid, kinds: p.kinds).map(\.sid))
            }
            // (c) 问题里没客体词也没类别词，但裸标签命中失败 → 全客体（召回优先，靠 topK 截断）
            if objs.isEmpty && p.kinds.isEmpty {
                sids.append(contentsOf: tax.slots(aid: aid, kinds: Set(tax.objectsByOid.values.map(\.kind)))
                    .map(\.sid))
            }
        }
        var seen = Set<String>()
        p.sids = sids.filter { seen.insert($0).inserted }
        // 候选太多会让 (c) 一路的「全客体」压过精确槽位，取前 64 条足够覆盖 5 条截断
        if p.sids.count > 64 { p.sids = Array(p.sids.prefix(64)) }
        return p
    }

    // MARK: - 检索

    // MARK: - 跨层召回（事实 / 事件 / 摘要）

    /// 「这次问的是哪一段经历」的线索。命中就走**时间路的兜底**（按最新取），
    /// 否则「我们上次聊过什么」这种题面里一个事件关键词都没有，纯 BM25 必然空手。
    static let eventIntentCues: [String] = [
        "聊过", "聊了什么", "说过", "讲过", "提过", "提到", "记得", "上次", "之前",
        "那天", "什么时候", "发生", "经历", "回忆", "那次", "第一次",
    ]

    /// 「题面问的是**对话本身**」的线索：把它（以及虚词、时间词）剥掉之后题面不剩别的话题词，
    /// 才允许走时间路按最新取。**这是 O-17 修的那条**——
    /// 「我们上次聊过什么」剥完为空 → 允许；「我的生日是什么时候」「我们那次去滑雪是什么时候」
    /// 剥完还剩「生日」「滑雪」→ 不许：它问的是一件**库里没有的具体事**，
    /// 拿最近的经历顶上就是编造。原实现只看 `eventIntentCues`，
    /// 「什么时候」在表里 → 任何时间问题都会拿到 3 条最近经历。
    static let tellingCues: [String] = [
        "聊过", "聊了什么", "聊的什么", "说过", "讲了什么", "讲过", "提过", "提到过",
        "记得什么", "记得啥", "回忆", "告诉过我", "我们聊", "我们说过", "都聊",
    ]

    /// 剥掉的虚词/时间词/疑问词（剥完还剩东西 = 题面有自己的话题）。
    static let strippedWords: [String] = [
        "我们", "你们", "咱们", "我", "你", "咱", "的", "是", "了", "吗", "呢", "吧", "啊",
        "什么", "啥", "哪些", "哪个", "还有", "都", "又", "也", "就", "在", "有", "和", "跟",
        "给", "要", "想", "知道", "告诉", "记", "得", "起", "来", "去", "一下", "一点",
        "上次", "上回", "之前", "以前", "那天", "那次", "最近", "平时", "都聊", "聊",
        "说", "讲", "提", "哪", "些", "个", "这", "那", "会", "过", "了", "还",
    ]

    /// 题面**就是在问「我们聊过什么」**（裸的对话回顾）→ 才允许时间路按最新取。
    static func isBareMemoryQuestion(_ query: String) -> Bool {
        let t = SlotResolver.normalize(query)
        guard tellingCues.contains(where: { t.contains($0) }) else { return false }
        var rest = t
        for w in strippedWords.sorted(by: { $0.count > $1.count }) {
            rest = rest.replacingOccurrences(of: w, with: "")
        }
        return rest.count <= 1
    }

    /// 题面的**槽位约束**（闸门的判定结果）。
    enum SlotConstraint: Equatable {
        /// 题面不是槽位级（「我不吃什么」「我们上次聊过什么」）→ 不施加约束。
        case none
        /// 题面点名了一个槽位 → 只有它的事实能回答。
        case slot(String)
        /// 题面点名了「属性 + 客体」，但这个组合**不在闭集里**（「常去的书店」）→
        /// 库里必然没有这条，任何层都不许顶上来。
        case illegal(String)
    }

    /// 题面**具体到槽位**时给出约束。
    ///
    /// 闸门的核心：**用户点名问一件具体的事时，只有那件事能回答**。
    /// 「我最讨厌的水果是什么」→ `hate_most.fruit@base`：库里只有「最喜欢的水果=柚子」
    /// 和「最讨厌的蔬菜=苦瓜」，两条都**不是**它问的那条 → 诚实负分支（0 条）。
    /// 「我常去的书店是哪家」→ `often_go.bookstore@base` 在闭集里，但库里没有这条；
    /// 同属性同领域已有「常去的咖啡馆=巷口那家」邻居 → 保留闸门：
    /// **不能**把「常去的咖啡馆」递上去，那正是"拿库里的东西凑答案"。
    ///
    /// 客体两条实现细节（都是踩出来的）：
    /// - 按 **oid 去重**：「水果」会同时命中闭集标签表与同义词表，是同一个 oid 不是两个客体；
    /// - 取**得分最高**的那个，但**同分的第二个客体在场就不施加约束**——
    ///   「书店」里同时含标签「书」（book）与标签「书店」（bookstore），
    ///   `contains` 判定两者都命中；分数按标签长度给，长的更具体，所以取书店。
    ///   两个候选取分相同时（题面真的在说两件事）就不猜，退回不约束。
    func slotConstraint(_ query: String) -> SlotConstraint {
        guard let tax = taxonomy else { return .none }
        let t = SlotResolver.normalize(query)
        let attrs = Self.queryAttrHits(t).sorted { $0.score > $1.score }
        var seen = Set<String>()
        let objs = SlotResolver.objectHits(t, tax: tax)
            .sorted { $0.score > $1.score }
            .filter { !Self.slotObjectIsDetached($0.surface, oid: $0.oid, attrs: attrs, in: t) }
            .filter { seen.insert($0.oid).inserted }
        guard let aid = attrs.first?.aid, let best = objs.first else { return .none }
        if objs.count > 1, objs[1].score == best.score { return .none }
        if let sid = SlotResolver.qualifiedLookup(tax, aid: aid, oid: best.oid, text: t) {
            return .slot(sid)
        }
        return .illegal("\(aid).\(best.oid)")
    }

    /// 客体不是偏好的宾语时不能触发槽位约束：「家人喜欢」里的「家人」是属性短语自身，
    /// 「喜欢在生日…」「喜欢在狗狗公园…」里的客体属于介词「在」引导的状语；
    /// 「在…的」定语修饰的客体仍是宾语（「最喜欢在巴黎的那家咖啡馆」）。
    /// 只按选中的属性词定位，避免「周末」等其他属性词遮住前面的「在」。
    private static func slotObjectIsDetached(_ surface: String, oid: String,
                                             attrs: [(score: Double, surface: String, aid: String)],
                                             in text: String) -> Bool {
        guard let primaryAid = attrs.first?.aid else { return false }
        let attrSurfaces = attrs.filter { $0.aid == primaryAid }.map(\.surface).filter { !$0.isEmpty }
        guard !attrSurfaces.isEmpty else { return false }
        if attrSurfaces.contains(where: { $0.contains(surface) }) { return true }
        var searchStart = text.startIndex
        while let objRange = text.range(of: surface, range: searchStart..<text.endIndex) {
            searchStart = objRange.upperBound
            guard SlotResolver.objectOccurrenceAllowed(text: text, range: objRange, surface: surface, oid: oid) else {
                continue
            }
            let prefix = text.startIndex..<objRange.lowerBound
            let attrRange = attrSurfaces
                .compactMap { text.range(of: $0, options: .backwards, range: prefix) }
                .max { $0.lowerBound < $1.lowerBound }
            if let attrRange {
                let between = text[attrRange.upperBound..<objRange.lowerBound]
                if between.contains("在"), !between.contains("的") { continue }
            }
            return false
        }
        return true
    }

    /// 请求槽位在事实层里没有精确记录时，库里是否已有相邻槽位的事实：
    /// 同属性同领域，或同客体反极性。相邻事实在场才保留闸门，防止拿近邻槽位顶包；
    /// 完全没有邻居事实时，事实表空缺只代表抽取稀疏，应允许回到事件/摘要层找原话。
    private struct SlotKey {
        let aid: String
        let oid: String
        let domain: String
    }

    private func slotKey(_ sid: String) -> SlotKey? {
        if let slot = taxonomy?.slot(sid) {
            return SlotKey(aid: slot.aid, oid: slot.oid, domain: slot.domain)
        }
        guard let dot = sid.firstIndex(of: "."), let at = sid.firstIndex(of: "@"), dot < at else {
            return nil
        }
        return SlotKey(aid: String(sid[..<dot]),
                       oid: String(sid[sid.index(after: dot)..<at]), domain: "")
    }

    private static let positivePreferenceAids: Set<String> = ["like", "like_most"]
    private static let negativePreferenceAids: Set<String> = ["hate", "hate_most", "dislike"]
    private static let preferenceStrengths: [String: (family: String, rank: Int)] = [
        "like": ("like", 0), "like_most": ("like", 1),
        "dislike": ("hate", 0), "hate_most": ("hate", 1),
    ]

    private static func oppositePreference(_ lhs: String, _ rhs: String) -> Bool {
        (positivePreferenceAids.contains(lhs) && negativePreferenceAids.contains(rhs))
            || (negativePreferenceAids.contains(lhs) && positivePreferenceAids.contains(rhs))
    }

    /// 同一客体上相邻槽位是否与请求槽位冲突：
    /// 正反极性互斥；更强的偏好事实（最喜欢/最讨厌）在场时也能盖住弱请求；
    /// 最值请求遇到「常去/常听…」也不能拿习惯事实顶包。
    private static func conflictingPreference(requested: String, other: String, sameObject: Bool) -> Bool {
        guard sameObject else { return false }
        if oppositePreference(requested, other) { return true }
        if let req = preferenceStrengths[requested], let oth = preferenceStrengths[other],
           req.family == oth.family, oth.rank > req.rank { return true }
        if ["like_most", "hate_most"].contains(requested), other.hasPrefix("often_") { return true }
        return false
    }

    private enum NeighborConflict {
        case none
        /// Same attribute domain but another object: the slot value is sparse on this object.
        case category
        /// Opposite or stronger preference on the same object, or a habit fact under a most-request.
        case preference
    }

    private func neighborConflict(for sid: String) throws -> NeighborConflict {
        guard let requested = slotKey(sid) else { return .none }
        var category = false
        for fact in try store.factsAll() where fact.slot != sid {
            guard let other = slotKey(fact.slot) else { continue }
            if Self.conflictingPreference(requested: requested.aid, other: other.aid,
                                          sameObject: other.oid == requested.oid) { return .preference }
            if other.aid == requested.aid, !requested.domain.isEmpty,
               other.domain == requested.domain { category = true }
        }
        return category ? .category : .none
    }

    func hasConflictingNeighborFact(for sid: String) throws -> Bool {
        try neighborConflict(for: sid) != .none
    }

    private static func requestsPositivePreference(_ sid: String) -> Bool {
        guard let dot = sid.firstIndex(of: ".") else { return false }
        return positivePreferenceAids.contains(String(sid[..<dot]))
    }

    /// 明确的公历日期（`2022年10月6日`、`2023-02-04`），只接受有效月/日，数字边界外不匹配。
    private static let explicitDateQuery = try! NSRegularExpression(
        pattern: #"(?<![0-9０-９])(?:(\d{4})\s*年\s*([0-9一二三四五六七八九十]{1,2})\s*月\s*([0-9一二三四五六七八九十]{1,3})\s*[日号]|(\d{4})\s*[-/.]\s*(\d{1,2})\s*[-/.]\s*(\d{1,2}))(?![0-9０-９])"#)
    private static let quotedSpan = try! NSRegularExpression(
        pattern: #"《[^》]*》|《[^》]*$|“[^”]*”|“[^”]*$|"[^"]*"|"[^"]*$|「[^」]*」|「[^」]*$|『[^』]*』|『[^』]*$|‘[^’]*’|‘[^’]*$|'[^']*'|'[^']*$|【[^】]*】|【[^】]*$|〈[^〉]*〉|〈[^〉]*$|〔[^〕]*〕|〔[^〕]*$|`[^`]*`|`[^`]*$"#)
    /// 过去叙述线索：问的是某日「提到/观看/在玩」的内容，而不是无时间限定的当前偏好。
    private static let datedReportCues = ["提到", "提及", "所提", "所说", "观看", "看了", "看过", "在玩", "玩过", "玩了"]
    private static func spacingMatches(_ regex: NSRegularExpression, in text: String) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            out += " "
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length { out += ns.substring(with: NSRange(location: cursor, length: ns.length - cursor)) }
        return out
    }

    private static func unquotedText(_ text: String) -> String {
        spacingMatches(quotedSpan, in: text)
    }

    private static func chineseDateNumber(_ token: String) -> Int? {
        if let value = Int(token) { return value }
        let chars = Array(token)
        func digit(_ ch: Swift.Character) -> Int? {
            switch ch {
            case "一": return 1
            case "二": return 2
            case "三": return 3
            case "四": return 4
            case "五": return 5
            case "六": return 6
            case "七": return 7
            case "八": return 8
            case "九": return 9
            case "〇", "零", "○": return 0
            default: return nil
            }
        }
        if chars.isEmpty { return nil }
        if chars.count == 1 {
            if chars[0] == "十" { return 10 }
            return digit(chars[0])
        }
        if chars.allSatisfy({ digit($0) != nil }) {
            return Int(String(chars.compactMap { digit($0).map(String.init) }.joined()))
        }
        var total = 0
        var index = 0
        if chars[index] == "十" {
            total = 10
            index += 1
        } else if let d = digit(chars[index]) {
            if index + 1 < chars.count, chars[index + 1] == "十" {
                total = d * 10
                index += 2
            } else {
                return nil
            }
        } else {
            return nil
        }
        if index < chars.count {
            guard index == chars.count - 1, let d = digit(chars[index]) else { return nil }
            total += d
        }
        return total
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
            return leap ? 29 : 28
        default: return 0
        }
    }

    /// 返回文本里第一个合法明确日期的 `年-月` 前缀；只认引号外的日期。
    private static func explicitDate(_ text: String) -> String? {
        let ns = text as NSString
        for match in explicitDateQuery.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            func group(_ i: Int) -> String {
                let r = match.range(at: i)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
            let yearStr = match.range(at: 1).location != NSNotFound ? group(1) : group(4)
            let monthStr = match.range(at: 1).location != NSNotFound ? group(2) : group(5)
            let dayStr = match.range(at: 1).location != NSNotFound ? group(3) : group(6)
            guard let year = Int(yearStr), year > 0,
                  let month = chineseDateNumber(monthStr),
                  let day = chineseDateNumber(dayStr),
                  (1...12).contains(month), (1...daysInMonth(year: year, month: month)).contains(day)
            else { continue }
            return String(format: "%04d-%02d", year, month)
        }
        return nil
    }

    /// 请求槽位在词表里的客体说法（客体标签 + 同义说法）。用它们判定「同月同主题」，
    /// 而不是从题面拆任意二词组：题面里的「回忆/那天/今日」或「欢吃/六月」等包装词、
    /// 时间词、日期残片就不会误开闸门，单字客体（歌/书/剧）也能正常匹配。
    private func datedSlotTopicTerms(_ sid: String) -> [String] {
        guard let tax = taxonomy else { return [] }
        var oid = ""
        if let slot = tax.slot(sid) {
            oid = slot.oid
        } else if let dot = sid.firstIndex(of: "."), let at = sid.firstIndex(of: "@"), dot < at {
            oid = String(sid[sid.index(after: dot)..<at])
        }
        guard !oid.isEmpty else { return [] }
        var terms: [String] = []
        var seen = Set<String>()
        func add(_ text: String) {
            let low = text.lowercased()
            guard !low.isEmpty, seen.insert(low).inserted else { return }
            terms.append(low)
        }
        if let obj = tax.objectsByOid[oid] { add(obj.label) }
        for (surface, owner) in SlotResolver.objectSynonyms where owner == oid { add(surface) }
        if terms.isEmpty, let slot = tax.slot(sid) {
            for term in Self.summaryRerankTerms(slot.label) { add(term) }
        }
        return terms
    }

    /// 过去叙述回退需要同月同主题的库内摘要/经历：日期/线索校验后，用请求槽位的
    /// 客体说法当主题词，命中同月摘要或经历才允许回退并渲染该月叙事。
    private func datedReportMonth(_ query: String, slot sid: String) throws -> String? {
        let cleaned = Self.unquotedText(query)
        guard Self.datedReportCues.contains(where: { cleaned.contains($0) }),
              let yearMonth = Self.explicitDate(cleaned) else { return nil }
        let terms = datedSlotTopicTerms(sid)
        guard !terms.isEmpty else { return nil }
        for summary in try store.summaries(limit: 100_000) where summary.at.hasPrefix(yearMonth) {
            let low = summary.text.lowercased()
            if terms.contains(where: { low.contains($0) }) { return yearMonth }
        }
        for event in try store.events(limit: 100_000) where event.at.hasPrefix(yearMonth) {
            let low = event.text.lowercased()
            if terms.contains(where: { low.contains($0) }) { return yearMonth }
        }
        return nil
    }

    /// 槽位约束下，这个槽位的事实能不能出现。
    static func allows(_ c: SlotConstraint, _ slot: String) -> Bool {
        switch c {
        case .none: return true
        case let .slot(s): return s == slot
        case .illegal: return false
        }
    }

    /// 事实层 + 事件层 + 摘要层一起召回。
    ///
    /// 排序是**分层的**：事实 > 事件 > 摘要。理由：事实是「确定的键值」，
    /// 事件/摘要是「叙述」，答「我讨厌什么」时不该被一段叙述挤掉。
    /// 各层内部再按自己的分数排。
    /// 条数上限只限制候选数；事件 800 / 摘要 9492 的字符预算不变，渲染端仍按预算硬截断。
    func retrieveContext(_ query: String, eventLimit: Int = 24,
                         summaryLimit: Int = 40, compact: Bool = false) throws -> [ContextHit] {
        var out: [ContextHit] = []
        let constraint = slotConstraint(query)
        for h in try retrieve(query) {
            out.append(ContextHit(kind: .fact, label: h.fact.slotLabel,
                                  text: "\(MemoryPrompt.speaker(h.fact))：\(h.fact.slotLabel)——\(h.fact.value)",
                                  at: h.fact.validFrom.isEmpty ? nil : h.fact.validFrom,
                                  score: 1.0 + h.score, fid: h.fact.fid,
                                  superseded: h.fact.status == "superseded"))
        }
        // 闸门：题面点名了一件具体的事 → 只有那件事能回答，事件/摘要一律退让。
        // 「我最讨厌的水果是什么」这种题，摘要里那句「最喜欢的水果是柚子」**同主题不同槽位**，
        // 喂给它就是把"库外的问题"配上一句"库里的话"——正是 N3 要挡的。
        // 槽位在事实层既无精确记录、也无相邻槽位事实时，只是抽取稀疏；此时允许回退
        // 事件/摘要路找用户原话，不再把整层叙述一并拒绝。精确槽位事实存在时，仅当
        // 题面是带合法明确日期与过去叙述线索、且库中有同月同主题叙事证据的「某日提到/
        // 观看/玩过什么」才回退，并且叙事层只保留同月条目；非法槽位与无精确事实
        // 但存在相邻槽位冲突的题仍无条件拦截。
        var narrativeMonth: String?
        if options.relevanceGate {
            switch constraint {
            case .none:
                break
            case .illegal:
                return out
            case let .slot(sid):
                let exactFact = try !store.facts(slot: sid).isEmpty
                // Direct slot questions and date/time-scoped requests keep the facts-only gate.
                // Detail questions (why/type/which instance) may draw on narration, even when
                // phrased as a past report; a competing preference or non-preference sibling
                // slot still blocks, while a positive-preference sibling object may narrate.
                let qns = query as NSString
                let hasDateLike = Self.explicitDateQuery.firstMatch(
                    in: query, options: [], range: NSRange(location: 0, length: qns.length)) != nil
                let asksTime = ["什么时候", "何时", "几号", "哪天", "哪一天", "几月", "哪年", "哪一年", "多久"]
                    .contains { query.contains($0) }
                let asksDetail = ["为什么", "为何", "类型", "种类", "风格", "还是", "会喜欢", "可能会", "除了",
                                  "哪一部", "哪部", "哪本", "哪两部", "哪些类型", "哪些", "口味", "谁", "哪位",
                                  "之一", "童年", "小时候"]
                    .contains { query.contains($0) }
                    || (query.contains("和") && query.contains("最喜欢")
                        && !query.contains("我和") && !query.contains("和我"))
                if exactFact {
                    if hasDateLike || asksTime || !asksDetail {
                        guard let month = try datedReportMonth(query, slot: sid) else { return out }
                        narrativeMonth = month
                    }
                } else {
                    switch try neighborConflict(for: sid) {
                    case .none:
                        break
                    case .category:
                        // A sibling preference object (likes song vs likes genre) is extraction
                        // sparsity, not a contradiction; detail questions may use narration there.
                        let datedCue = Self.datedReportCues.contains { query.contains($0) }
                        let siblingDetail = Self.requestsPositivePreference(sid) && !asksTime
                            && (asksDetail || !hasDateLike || datedCue)
                        if !siblingDetail { return out }
                    case .preference:
                        return out
                    }
                }
            }
        }
        var events = try retrieveEvents(query, limit: eventLimit, compact: compact)
        var summaries = try retrieveSummaries(query, limit: summaryLimit,
                                              eventAnchors: events, compact: compact)
        events = try retrieveEvents(query, limit: eventLimit, summaryAnchors: summaries,
                                    compact: compact)
        if let month = narrativeMonth {
            events = events.filter { $0.at?.hasPrefix(month) == true }
            summaries = summaries.filter { $0.at?.hasPrefix(month) == true }
        }
        if compact && Self.containsCJK(query) {
            // 紧凑模式只保留槽位级事实和短偏好问句的少量事实；普通词面命中的事实在长对话里噪声很大。
            // 英文路径沿用现有整词/词干重排，避免中文片段打分误伤英文摘要。
            let preferenceCue = ["喜欢", "偏好", "爱吃", "爱喝", "最爱", "讨厌", "不吃", "不喝", "不爱"].contains { query.contains($0) }
            // 短偏好问句（如「我不吃什么」）没有点名具体客体，槽位约束为空，
            // 但事实层仍是最准确的答案来源，保留最多两条；长句里的事实命中噪声大，只留槽位级。
            let shortPreference = preferenceCue && query.count <= 8
            if case .slot = constraint {
                out = Array(out.prefix(2))
            } else if shortPreference {
                out = Array(out.prefix(2))
            } else {
                out.removeAll()
            }
            // 回补档：默认保留前 8 个摘要块（每块内只渲染相关片段）+ 至多 3 条通过分项词面校验的事件。
            // 第 8 块得分接近首块（≥0.4×首块）时，补充至多 8 个多证据块；额外块每块最多 3 个片段控制 token。
            // 长会话里同一主题常跨多个 8 轮块；3 块槽位会把多跳/汇总题需要的相邻块挤出检索段。
            // 摘要块锚点会把同区间事件带进来，这里再按查询分项（排除说话人姓名）做一次硬过滤，
            // 只留下与问题词面真实相关的事件，避免日期/寒暄类经历凑数。
            let summaryModels = summaries.map { hit in
                MemoryStore.Summary(sid: hit.label, at: hit.at ?? "", fromTurn: hit.fromTurn,
                                    toTurn: hit.toTurn, coversTurns: hit.label, text: hit.text,
                                    episodeText: hit.text, userName: hit.userName,
                                    assistantName: hit.assistantName)
            }
            let compactSpeakerNames = Set(Self.summarySpeakerNames(from: summaryModels))
            let asksTime = ["什么时候", "何时", "几号", "哪天", "哪一天", "几月", "哪年", "哪一年", "多久"]
                .contains { query.contains($0) }
            let asksRecap = Self.isBareMemoryQuestion(query)
            // 裸回顾问句没有主题词，残余「聊」等字样会被误当分项；保留完整摘要块与最近事件。
            let compactComponents = asksRecap ? [] : Self.rerankComponents(
                query: query, lexicon: causalLexicon, excluding: compactSpeakerNames)
            let sparseSlotFallback: Bool
            if case .slot = constraint, out.isEmpty { sparseSlotFallback = true }
            else { sparseSlotFallback = false }
            let rawEvents = events
            if compactComponents.isEmpty {
                events = (asksTime || asksRecap) ? Array(rawEvents.prefix(1)) : []
            } else {
                let requiredMatches = min(3, compactComponents.count)
                events = Array(rawEvents.filter { hit in
                    let low = hit.text.lowercased()
                    let matched = compactComponents.filter { comp in
                        Self.componentMatch(comp, in: low, wholeWordMatch: false).count > 0
                    }.count
                    return matched >= requiredMatches
                }.prefix(3))
            }
            // 槽位稀疏回退：题面对应的事实槽位无值时，允许保留一条带词面诱饵的经历，
            // 避免事件层在严格分项门槛下被清空（与摘要层一起兜底）。
            if events.isEmpty, sparseSlotFallback {
                events = Array(rawEvents.prefix(1))
            }
            let adaptiveSummaryLimit = Self.adaptiveSummaryBlockLimit(for: summaries)
            if asksRecap {
                summaries = Array(summaries.prefix(adaptiveSummaryLimit))
            } else {
                summaries = Array(Self.compactSummaryHits(query: query, hits: summaries,
                                                          lexicon: causalLexicon,
                                                          store: store).prefix(adaptiveSummaryLimit))
            }
        }
        if compact && Self.containsCJK(query) {
            // CJK 紧凑档事实保持最前，但摘要块通常比单条经历更完整、更可作答，排在事件前让答案优先进入 recall@1。
            out.append(contentsOf: summaries)
            out.append(contentsOf: events)
        } else {
            out.append(contentsOf: events)
            out.append(contentsOf: summaries)
        }
        return out
    }

    /// 事件层召回：**关键词路**（BM25 3-gram）+ **时间路**（题面在问"我们聊过什么"时按最新取）。
    func retrieveEvents(_ query: String, limit: Int = 3,
                        summaryAnchors: [ContextHit] = [],
                        compact: Bool = false) throws -> [ContextHit] {
        // 时间路：**只在题面就是在问「我们聊过什么」时**才按最新取（O-17）。
        // 旧实现只看 `hasEventIntent`，而「什么时候」在那张表里 ——
        // 于是「我的生日是什么时候」也会拿到 3 条最近经历（"拿最近经历凑答案"的真实入口）。
        let recencyAllowed = options.relevanceGate
            ? Self.isBareMemoryQuestion(query)
            : Self.hasEventIntent(query)
        if Self.containsCJK(query), !recencyAllowed,
           let reranked = try retrieveCJKEvents(query, limit: limit,
                                                summaryAnchors: summaryAnchors,
                                                compact: compact) {
            return reranked
        }
        var score: [String: Double] = [:]
        let bm = try store.searchEvents(query, expandedTerms: causalLexicon.expandedTerms(for: query),
                                         limit: options.overFetch)
        for (rank, item) in bm.enumerated() {
            score[item.eid] = max(score[item.eid] ?? 0, 1.0 / Double(60 + rank + 1))
        }
        var out: [ContextHit] = []
        if true && !Self.containsCJK(query) {
            var candidateIDs: [String] = []
            var seenEvent = Set<String>()
            var oldRank: [String: Int] = [:]
            for item in bm where seenEvent.insert(item.eid).inserted {
                oldRank[item.eid] = candidateIDs.count
                candidateIDs.append(item.eid)
            }
            if candidateIDs.count < options.overFetch {
                for event in try store.events(limit: options.overFetch) where seenEvent.insert(event.eid).inserted {
                    candidateIDs.append(event.eid)
                }
            }
            let fetched = try store.events(eids: candidateIDs)
            let byID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.eid, $0) })
            let candidates = candidateIDs.compactMap { byID[$0] }
            let rawTerms = Self.englishSummaryQueryTerms(query)
            let terms = true ? rawTerms.map { Self.englishStem($0) } : rawTerms
            let scoringEvents = true ? candidates.map { ev -> MemoryStore.Event in
                var copy = ev
                copy.text = Self.englishStemText(ev.text)
                return copy
            } : candidates
            if !terms.isEmpty && !candidates.isEmpty {
                let scored = Self.englishEventRerankScores(query: query, terms: terms,
                                                           events: scoringEvents, wholeWordMatch: true)
                let scores = scored.map(\.score)
                if let maxScore = scores.max(), maxScore > 0 {
                    var ranked: [(event: MemoryStore.Event, score: Double, rank: Int)] = []
                    for (i, event) in candidates.enumerated() {
                        var sc = scores[i]
                        if let r = oldRank[event.eid] {
                            sc += 0.2 * maxScore * pow(1.0 / Double(r + 1), 0.7)
                        }
                        ranked.append((event, sc, oldRank[event.eid] ?? Int.max))
                    }
                    ranked.sort { lhs, rhs in
                        if lhs.score != rhs.score { return lhs.score > rhs.score }
                        if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                        if lhs.event.sourceTurn != rhs.event.sourceTurn { return lhs.event.sourceTurn < rhs.event.sourceTurn }
                        return lhs.event.eid < rhs.event.eid
                    }
                    out = ranked.prefix(limit).map { item in
                        ContextHit(kind: .event, label: item.event.kind.isEmpty ? "经历" : item.event.kind,
                                   text: item.event.text, at: item.event.at, score: item.score,
                                   sourceTurn: item.event.sourceTurn)
                    }
                }
            }
            if out.isEmpty {
                let events = try store.events(eids: Array(score.keys))
                out = events.map { ContextHit(kind: .event, label: $0.kind.isEmpty ? "经历" : $0.kind,
                                              text: $0.text, at: $0.at, score: score[$0.eid] ?? 0,
                                              sourceTurn: $0.sourceTurn) }
            }
        } else {
            let events = try store.events(eids: Array(score.keys))
            out = events.map { ContextHit(kind: .event, label: $0.kind.isEmpty ? "经历" : $0.kind,
                                          text: $0.text, at: $0.at, score: score[$0.eid] ?? 0,
                                          sourceTurn: $0.sourceTurn) }
        }

        if recencyAllowed, try store.eventCount() > 0 {
            for (i, e) in try store.events(limit: limit).enumerated() {
                guard !out.contains(where: { $0.text == e.text }) else { continue }
                out.append(ContextHit(kind: .event, label: e.kind.isEmpty ? "经历" : e.kind,
                                      text: e.text, at: e.at, score: 0.30 - 0.01 * Double(i),
                                      sourceTurn: e.sourceTurn))
            }
        }
        return out.sorted { $0.score > $1.score }.prefix(limit).map { $0 }
    }

    /// 事件层 CJK 重排：与摘要层共用停用词过滤后的字符 n-gram 打分。
    /// 返回 nil 表示没有可用字面分，调用方退回旧 BM25 顺序（保留因果词表桥接）。
    private func retrieveCJKEvents(_ query: String, limit: Int,
                                   summaryAnchors: [ContextHit] = [],
                                   compact: Bool = false) throws -> [ContextHit]? {
        let bm = try store.searchEvents(query, expandedTerms: causalLexicon.expandedTerms(for: query),
                                         limit: options.overFetch)
        var candidates: [MemoryStore.Event] = []
        var seen = Set<String>()
        var oldRank: [String: Int] = [:]
        var bmIDs: [String] = []
        for item in bm where seen.insert(item.eid).inserted {
            bmIDs.append(item.eid)
        }
        if !bmIDs.isEmpty {
            let fetched = try store.events(eids: bmIDs)
            let byID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.eid, $0) })
            for eid in bmIDs {
                guard let event = byID[eid] else { continue }
                oldRank[eid] = candidates.count
                candidates.append(event)
            }
        }
        if candidates.count < options.overFetch {
            for event in try store.events(limit: options.overFetch) where seen.insert(event.eid).inserted {
                candidates.append(event)
            }
        }
        guard !candidates.isEmpty else { return nil }
        let terms = Self.summaryRerankTerms(query)
        let expansion = causalLexicon.semanticExpandedTerms(for: query)
        let scored = Self.eventRerankScores(query: query, terms: terms, expansion: expansion,
                                            events: candidates, lexicon: causalLexicon,
                                            compact: compact)
        let scores = scored.map(\.score)
        guard let maxScore = scores.max(), maxScore > 0 else { return nil }
        let priorWeights = [1.0, 0.5, 0.25]
        let priorScale = 0.08 * maxScore
        // Fallback-only events need real lexical evidence; a lone shared family word
        // (e.g. 家人 in a fruit-shopping question) must not pull in an unrelated recent event.
        let fallbackMinScore = 0.5
        var summaryRankByTurn: [Int: Int] = [:]
        for (rank, hit) in summaryAnchors.enumerated() where hit.kind == .episode {
            let f: Int
            let t: Int
            if hit.fromTurn > 0 && hit.toTurn >= hit.fromTurn {
                f = hit.fromTurn
                t = hit.toTurn
            } else {
                let trimmed = hit.label.replacingOccurrences(of: "第", with: "")
                    .replacingOccurrences(of: "轮", with: "")
                let parts = trimmed.split(separator: "-")
                guard parts.count == 2, let pf = Int(parts[0]), let pt = Int(parts[1]) else { continue }
                f = pf
                t = pt
            }
            for turn in f...t where summaryRankByTurn[turn] == nil || rank < summaryRankByTurn[turn]! {
                summaryRankByTurn[turn] = rank
            }
        }
        var ranked: [(event: MemoryStore.Event, score: Double)] = []
        for (i, event) in candidates.enumerated() {
            let old = oldRank[event.eid]
            let anchorRank: Int? = summaryRankByTurn[event.sourceTurn]
            let admittedBySummary = anchorRank.map { $0 < 40 } ?? false
            if old == nil && (!(scored[i].hasBaseHit || scored[i].hasTimeBonus)
                              || scores[i] < fallbackMinScore) && !admittedBySummary { continue }
            var score = scores[i]
            if old == nil, admittedBySummary, let ar = anchorRank {
                score += 0.1 * maxScore / Double(ar + 1)
            }
            if let rank = old, rank < priorWeights.count {
                score += priorScale * priorWeights[rank]
            }
            ranked.append((event, score))
        }
        guard !ranked.isEmpty else { return nil }
        ranked.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.event.sourceTurn != rhs.event.sourceTurn {
                return lhs.event.sourceTurn < rhs.event.sourceTurn
            }
            if lhs.event.at != rhs.event.at { return lhs.event.at < rhs.event.at }
            if lhs.event.text != rhs.event.text { return lhs.event.text < rhs.event.text }
            return lhs.event.eid < rhs.event.eid
        }
        return ranked.prefix(limit).enumerated().map { rank, item in
            let event = item.event
            return ContextHit(kind: .event, label: event.kind.isEmpty ? "经历" : event.kind,
                              text: event.text, at: event.at,
                              score: 1.0 / Double(61 + rank), sourceTurn: event.sourceTurn)
        }
    }

    /// 用完整原文 episode 作为重排/角色/条件判断的唯一文本；结构化摘要只留在 FTS 索引。
    private static func scoringSummary(_ summary: MemoryStore.Summary) -> MemoryStore.Summary {
        var copy = summary
        copy.text = summary.rawEpisodeText
        return copy
    }

    private static func episodeHit(from summary: MemoryStore.Summary, score: Double) -> ContextHit {
        var hit = ContextHit(kind: .episode, label: "第\(summary.coversTurns)轮",
                             text: summary.rawEpisodeText, at: summary.at, score: score)
        hit.userName = summary.userName
        hit.assistantName = summary.assistantName
        hit.fromTurn = summary.fromTurn
        hit.toTurn = summary.toTurn
        hit.slotsJSON = summary.slotsJSON
        return hit
    }

    /// 摘要层召回：旧轮次内容**仍然问得回来**的通道（长程有界不代表长程失忆）。
    ///
    /// **这里没有词面阈值**，而这是实测的结果不是偷懒：摘要是一整块文本，
    /// 一条与题面同主题、不同槽位的摘要（问「最讨厌的水果」、摘要有「最喜欢的水果是柚子」）
    /// 与题面共享 **6** 个 3-gram，而一条**真正相关**的事件命中只共享 **1** 个
    /// （「我什么时候去的旧书店」× 「…那家旧书店…」）。两个区间是重叠的，
    /// 词面重叠**分不开**「同主题」与「就是这条」。分得开的是**槽位一致性**
    /// （见 `specificSlot` 与 `retrieveContext` 里的退让）。实测数字见
    /// `APP/Tests/MemorySession` §17 的打印。
    func retrieveSummaries(_ query: String, limit: Int = 2,
                           eventAnchors: [ContextHit] = [],
                           compact: Bool = false) throws -> [ContextHit] {
        let bm = try store.searchSummaries(query, expandedTerms: causalLexicon.expandedTerms(for: query),
                                            limit: options.overFetch)
        // Preserve the established raw-BM25 plus English-word bonus path for non-CJK queries.
        if !Self.containsCJK(query) {
            var seen = Set<String>()
            var candidates: [(sid: String, summary: MemoryStore.Summary, rank: Int?)] = []
            var oldRank: [String: Int] = [:]
            for (rank, item) in bm.enumerated() {
                guard seen.insert(item.sid).inserted,
                      let summary = try store.summary(sid: item.sid) else { continue }
                oldRank[item.sid] = rank
                candidates.append((item.sid, summary, rank))
            }
            if candidates.count < options.overFetch {
                for summary in try store.summaries(limit: options.overFetch) where seen.insert(summary.sid).inserted {
                    candidates.append((summary.sid, summary, nil))
                }
            }
            guard !candidates.isEmpty else { return [] }
            let rawTerms = Self.englishSummaryQueryTerms(query)
            let terms = true ? rawTerms.map { Self.englishStem($0) } : rawTerms
            if terms.isEmpty {
                return candidates.sorted { lhs, rhs in
                    let lr = lhs.rank ?? Int.max, rr = rhs.rank ?? Int.max
                    if lr != rr { return lr < rr }
                    return lhs.sid < rhs.sid
                }.prefix(limit).map { item in
                    Self.episodeHit(from: item.summary, score: 1.0 / Double(61 + (item.rank ?? 999)))
                }
            }
            let scoringSummaries: [MemoryStore.Summary]
            if true {
                scoringSummaries = candidates.map { item in
                    var copy = item.summary
                    copy.text = Self.englishStemText(item.summary.rawEpisodeText)
                    return copy
                }
            } else {
                scoringSummaries = candidates.map(\.summary)
            }
            let scored = Self.summaryRerankScores(query: query, terms: terms, expansion: [],
                                                  summaries: scoringSummaries, roleQuery: nil,
                                                  wholeWordMatch: true)
            let scores = scored.map(\.score)
            let priorWeights = [1.0, 0.5, 0.25, 0.125, 0.0625]
            let maxScore = scores.max() ?? 0
            var neighborBoost = [Double](repeating: 0, count: candidates.count)
            if maxScore > 0 && (0.25 != 0 || 0.2 != 0 || 0 != 0) {
                var propagated = [Double](repeating: 0, count: candidates.count)
                let matchedIndices = candidates.indices.filter { scores[$0] > 0 }
                let sourceIndices: [Int]
                if 0 > 0 && matchedIndices.count > 0 {
                    sourceIndices = matchedIndices.sorted { lhs, rhs in
                        if scores[lhs] != scores[rhs] { return scores[lhs] > scores[rhs] }
                        return lhs < rhs
                    }.prefix(0).map { $0 }
                } else {
                    sourceIndices = matchedIndices
                }
                for i in sourceIndices { propagated[i] = scores[i] / maxScore }
                let sortedIndices = candidates.indices.sorted { lhs, rhs in
                    let lf = candidates[lhs].summary.fromTurn, rf = candidates[rhs].summary.fromTurn
                    if lf != rf { return lf < rf }
                    return candidates[lhs].sid < candidates[rhs].sid
                }
                var ring1 = [Double](repeating: 0, count: candidates.count)
                if sortedIndices.count > 1 {
                    for k in 0..<(sortedIndices.count - 1) {
                        let a = sortedIndices[k], b = sortedIndices[k + 1]
                        guard candidates[b].summary.fromTurn == candidates[a].summary.toTurn + 1 else { continue }
                        ring1[a] = max(ring1[a], propagated[b])
                        ring1[b] = max(ring1[b], propagated[a])
                    }
                }
                var ring2 = [Double](repeating: 0, count: candidates.count)
                if sortedIndices.count > 2 {
                    for k in 0..<(sortedIndices.count - 2) {
                        let a = sortedIndices[k], mid = sortedIndices[k + 1], b = sortedIndices[k + 2]
                        guard candidates[mid].summary.fromTurn == candidates[a].summary.toTurn + 1,
                              candidates[b].summary.fromTurn == candidates[mid].summary.toTurn + 1 else { continue }
                        ring2[a] = max(ring2[a], propagated[b])
                        ring2[b] = max(ring2[b], propagated[a])
                    }
                }
                var ring3 = [Double](repeating: 0, count: candidates.count)
                if sortedIndices.count > 3 {
                    for k in 0..<(sortedIndices.count - 3) {
                        let a = sortedIndices[k], m1 = sortedIndices[k + 1], m2 = sortedIndices[k + 2], b = sortedIndices[k + 3]
                        guard candidates[m1].summary.fromTurn == candidates[a].summary.toTurn + 1,
                              candidates[m2].summary.fromTurn == candidates[m1].summary.toTurn + 1,
                              candidates[b].summary.fromTurn == candidates[m2].summary.toTurn + 1 else { continue }
                        ring3[a] = max(ring3[a], propagated[b])
                        ring3[b] = max(ring3[b], propagated[a])
                    }
                }
                for i in candidates.indices {
                    var gate = 1.0
                    if "off" == "zero" {
                        gate = scores[i] == 0 ? 1.0 : 0.0
                    } else if "off" == "soft" {
                        gate = max(0.0, 1.0 - min(1.0, scores[i] / maxScore))
                    }
                    neighborBoost[i] = maxScore * (0.25 * ring1[i] + 0.2 * ring2[i] + 0 * ring3[i]) * gate
                }
            }
            var ranked: [(sid: String, summary: MemoryStore.Summary, score: Double, rank: Int?, order: Int)] = []
            var coverageBoost = [Double](repeating: 0, count: candidates.count)
            if maxScore > 0, 0.0 > 0 {
                var textCache: [String] = []
                textCache.reserveCapacity(candidates.count)
                for candidate in candidates {
                    textCache.append(Self.englishStemTextIfNeeded(candidate.summary.rawEpisodeText, stem: true))
                }
                var termWeight = [Double](repeating: 0, count: terms.count)
                var totalWeight = 0.0
                for (ti, t) in terms.enumerated() {
                    var df = 0
                    for txt in textCache where Self.summaryCountWholeWordOccurrences(of: t, in: txt) > 0 { df += 1 }
                    let w = max(0.05, log((Double(candidates.count) + 0.5) / (Double(df) + 0.5)))
                    termWeight[ti] = w
                    totalWeight += w
                }
                if totalWeight > 0 {
                    for i in candidates.indices {
                        var covered = 0.0
                        for (ti, t) in terms.enumerated() where Self.summaryCountWholeWordOccurrences(of: t, in: textCache[i]) > 0 {
                            covered += termWeight[ti]
                        }
                        coverageBoost[i] = 0.0 * maxScore * (covered / totalWeight)
                    }
                }
            }
            if maxScore > 0, 0.15 > 0, 4 > 0 {
                let prfTexts = candidates.map { true ? Self.englishStemText($0.summary.rawEpisodeText) : $0.summary.rawEpisodeText }
                let prfCounts = prfTexts.map { Self.englishContentTermCounts($0, stem: true) }
                let querySet = Set(terms)
                var prfDf: [String: Int] = [:]
                if false {
                    for counts in prfCounts {
                        for term in counts.keys { prfDf[term, default: 0] += 1 }
                    }
                }
                var prfRankScore = scores
                var prfAccum = [Double](repeating: 0, count: candidates.count)
                for _ in 0..<1 {
                    let prfOrder = candidates.indices.sorted { lhs, rhs in
                        if prfRankScore[lhs] != prfRankScore[rhs] { return prfRankScore[lhs] > prfRankScore[rhs] }
                        return (oldRank[candidates[lhs].sid] ?? Int.max) < (oldRank[candidates[rhs].sid] ?? Int.max)
                    }
                    var prfWeights: [String: Double] = [:]
                    for idx in prfOrder.prefix(4) {
                        for (term, count) in prfCounts[idx] where !querySet.contains(term) {
                            var w = Double(count) / (Double(count) + 1.0)
                            if false {
                                let df = prfDf[term] ?? 1
                                if Double(df) / Double(max(1, candidates.count)) > 0.8 { continue }
                                w *= log((Double(candidates.count) + 0.5) / (Double(df) + 0.5))
                            }
                            prfWeights[term, default: 0] += w
                        }
                    }
                    let prfTerms = prfWeights.sorted { lhs, rhs in
                        if lhs.value != rhs.value { return lhs.value > rhs.value }
                        return lhs.key < rhs.key
                    }.prefix(12)
                    if prfTerms.isEmpty { break }
                    var prfRaw = [Double](repeating: 0, count: candidates.count)
                    var prfMax = 0.0
                    for i in candidates.indices {
                        let counts = prfCounts[i]
                        var value = 0.0
                        for (term, weight) in prfTerms {
                            if let c = counts[term], c > 0 {
                                value += weight * Double(c) / (Double(c) + 1.0)
                            }
                        }
                        prfRaw[i] = value
                        if value > prfMax { prfMax = value }
                    }
                    if prfMax <= 0 { break }
                    for i in candidates.indices {
                        let boost = 0.15 * maxScore * prfRaw[i] / prfMax
                        prfAccum[i] += boost
                        prfRankScore[i] = scores[i] + prfAccum[i]
                    }
                }
                for i in candidates.indices { coverageBoost[i] += prfAccum[i] }
            }
            var eventBoost = [Double](repeating: 0, count: candidates.count)
            if maxScore > 0, 0 > 0 {
                let eventHits = try store.searchEvents(query, expandedTerms: causalLexicon.expandedTerms(for: query),
                                                       limit: 200)
                var seenEvent = Set<String>()
                var eventIDs: [String] = []
                for item in eventHits where seenEvent.insert(item.eid).inserted { eventIDs.append(item.eid) }
                let fetchedEvents = try store.events(eids: eventIDs)
                let eventsByID = Dictionary(uniqueKeysWithValues: fetchedEvents.map { ($0.eid, $0) })
                for (rank, eid) in eventIDs.prefix(16).enumerated() {
                    guard let event = eventsByID[eid] else { continue }
                    let boost = 0 * maxScore / Double(rank + 1)
                    for i in candidates.indices
                        where candidates[i].summary.fromTurn <= event.sourceTurn
                            && event.sourceTurn <= candidates[i].summary.toTurn {
                        if boost > eventBoost[i] { eventBoost[i] = boost }
                    }
                }
            }
            for (i, candidate) in candidates.enumerated() {
                var score = scores[i] + neighborBoost[i] + coverageBoost[i] + eventBoost[i]
                if maxScore > 0, let rank = oldRank[candidate.sid] {
                    if "pow" == "weights", rank < priorWeights.count {
                        score += 0.25 * maxScore * priorWeights[rank]
                    } else if "pow" == "inv" {
                        score += 0.25 * maxScore / Double(rank + 1)
                    } else if "pow" == "bm" {
                        score += 0.25 * maxScore * (61.0 / Double(61 + rank))
                    } else if "pow" == "pow" {
                        score += 0.25 * maxScore * pow(1.0 / Double(rank + 1), 0.7)
                    }
                }
                ranked.append((candidate.sid, candidate.summary, score, candidate.rank, i))
            }
            ranked.sort { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                let lr = lhs.rank ?? Int.max, rr = rhs.rank ?? Int.max
                if lr != rr { return lr < rr }
                if lhs.summary.fromTurn != rhs.summary.fromTurn {
                    return lhs.summary.fromTurn > rhs.summary.fromTurn
                }
                if lhs.sid != rhs.sid { return lhs.sid < rhs.sid }
                return lhs.order < rhs.order
            }
            return ranked.prefix(limit).map { item in
                Self.episodeHit(from: item.summary, score: item.score)
            }
        }

        // CJK queries: keep the surviving FTS hits, add recent summaries when the pool is
        // under-filled, then rerank by stopword-filtered character n-gram coverage.
        var candidates: [(sid: String, summary: MemoryStore.Summary)] = []
        var seen = Set<String>()
        var oldRank: [String: Int] = [:]
        for item in bm {
            guard seen.insert(item.sid).inserted, let summary = try store.summary(sid: item.sid) else { continue }
            oldRank[item.sid] = candidates.count
            candidates.append((item.sid, summary))
        }
        if candidates.count < options.overFetch {
            for summary in try store.summaries(limit: options.overFetch) where seen.insert(summary.sid).inserted {
                candidates.append((summary.sid, summary))
            }
        }
        guard !candidates.isEmpty else { return [] }
        let rawSummaries = candidates.map(\.summary)
        let summaries = rawSummaries.map(Self.scoringSummary)
        let speakerNames = Self.summarySpeakerNames(from: rawSummaries)
        let speakerTerms = Self.summarySpeakerTerms(from: rawSummaries)
        let roleQuery = Self.buildRoleQuery(query: query, speakerNames: speakerNames,
                                            summaries: summaries, lexicon: causalLexicon,
                                            compact: compact)
        let terms = Self.compactRerankTerms(
            Self.summaryRerankTerms(query).filter { !speakerTerms.contains($0) },
            role: roleQuery, compact: compact)
        let expansion = causalLexicon.semanticExpandedTerms(for: query)
        let scored = Self.summaryRerankScores(query: query, terms: terms, expansion: expansion,
                                              summaries: summaries, roleQuery: roleQuery,
                                              lexicon: causalLexicon, compact: compact)
        let scores = scored.map(\.score)
        guard let maxScore = scores.max(), maxScore > 0 else {
            var seen = Set<String>()
            var fallback: [ContextHit] = []
            for (rank, item) in bm.enumerated() {
                guard seen.insert(item.sid).inserted,
                      let summary = try store.summary(sid: item.sid) else { continue }
                fallback.append(Self.episodeHit(from: summary, score: 1.0 / Double(61 + rank)))
                if fallback.count >= limit { break }
            }
            return fallback
        }
        let priorWeights = [1.0, 0.5, 0.25, 0.125, 0.0625]
        // BM25 先验只做接近重排分的决胜项；如果非 BM25 首名候选在角色槽位注意力上
        // 明显更强，先验必须退让，避免 BM25 名次把带主体/客体/动作对齐的答案压后。
        let maxRoleAttention = scored.map(\.roleAttention).max() ?? 0
        var topPriorAttention = 0.0
        if let topIndex = candidates.indices.first(where: { oldRank[candidates[$0].sid] == 0 }) {
            topPriorAttention = scored[topIndex].roleAttention
        }
        let attentionOverridesPrior = compact && maxRoleAttention - topPriorAttention > 0.9
        let priorScale = (compact ? (attentionOverridesPrior ? 0.15 : 0.25) : 0.2) * maxScore
        let expansionThreshold = 0.1 * maxScore
        var eventBoost = [Double](repeating: 0, count: candidates.count)
        var hasEventAnchor = [Bool](repeating: false, count: candidates.count)
        for (rank, anchor) in eventAnchors.enumerated() where anchor.kind == .event {
            guard let turn = anchor.sourceTurn else { continue }
            for i in candidates.indices where candidates[i].summary.fromTurn <= turn && turn <= candidates[i].summary.toTurn {
                if rank < 16 { hasEventAnchor[i] = true }
                let b = 0.05 * maxScore / Double(rank + 1)
                if b > eventBoost[i] { eventBoost[i] = b }
            }
        }
        var eligible = [Bool](repeating: true, count: candidates.count)
        for (i, candidate) in candidates.enumerated() where oldRank[candidate.sid] == nil {
            let baseAnchor = scores[i] > 0 && scored[i].hasBaseHit
            let expansionAnchor = scored[i].expansionMatchCount >= 2
                && scores[i] >= expansionThreshold
            eligible[i] = baseAnchor || expansionAnchor || hasEventAnchor[i]
        }
        var propagated = [Double](repeating: 0, count: candidates.count)
        for i in candidates.indices where eligible[i] { propagated[i] = scores[i] }
        // Adjacent summary blocks share one conversation context; propagate match strength
        // across contiguous one- and two-block neighborhoods so a topic split across a block
        // boundary survives. Rejected fallback candidates never propagate their raw score.
        let sortedIndices = candidates.indices.sorted { lhs, rhs in
            let lf = candidates[lhs].summary.fromTurn, rf = candidates[rhs].summary.fromTurn
            if lf != rf { return lf < rf }
            return candidates[lhs].sid < candidates[rhs].sid
        }
        var neighborScores = [Double](repeating: 0, count: candidates.count)
        if sortedIndices.count > 1 {
            for k in 0..<(sortedIndices.count - 1) {
                let a = sortedIndices[k], b = sortedIndices[k + 1]
                guard candidates[b].summary.fromTurn == candidates[a].summary.toTurn + 1 else { continue }
                neighborScores[a] = max(neighborScores[a], propagated[b])
                neighborScores[b] = max(neighborScores[b], propagated[a])
            }
        }
        var secondHop = [Double](repeating: 0, count: candidates.count)
        if sortedIndices.count > 2 {
            for k in 0..<(sortedIndices.count - 2) {
                let a = sortedIndices[k], mid = sortedIndices[k + 1], b = sortedIndices[k + 2]
                guard candidates[mid].summary.fromTurn == candidates[a].summary.toTurn + 1,
                      candidates[b].summary.fromTurn == candidates[mid].summary.toTurn + 1 else { continue }
                secondHop[a] = max(secondHop[a], propagated[b])
                secondHop[b] = max(secondHop[b], propagated[a])
            }
        }
        var ranked: [(sid: String, summary: MemoryStore.Summary, score: Double, order: Int)] = []
        for (i, candidate) in candidates.enumerated() {
            let old = oldRank[candidate.sid]
            // Fallback-only candidates need a base lexical anchor, or at least two
            // semantic-expansion matches scoring above 10% of the rerank maximum.
            // One weak expansion match (e.g. 搬家 -> 住 inside 记住) still stays excluded.
            let hopBoost = 0.2 * neighborScores[i] + 0.2 * secondHop[i]
            if old == nil && !eligible[i] {
                var admit = false
                if case .none = self.slotConstraint(query) {
                    admit = hopBoost >= 0.20 * maxScore
                }
                if !admit { continue }
            }
            var score = scores[i] + eventBoost[i] + hopBoost
            if let rank = old, rank < priorWeights.count {
                score += priorScale * priorWeights[rank]
            }
            ranked.append((candidate.sid, candidate.summary, score, i))
        }
        ranked.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let lr = oldRank[lhs.sid] ?? Int.max
            let rr = oldRank[rhs.sid] ?? Int.max
            if lr != rr { return lr < rr }
            if lhs.sid != rhs.sid {
                if lhs.summary.fromTurn != rhs.summary.fromTurn {
                    return lhs.summary.fromTurn > rhs.summary.fromTurn
                }
                return lhs.sid < rhs.sid
            }
            return lhs.order < rhs.order
        }
        return ranked.prefix(limit).map { item in
            Self.episodeHit(from: item.summary, score: item.score)
        }
    }

    // MARK: - 紧凑检索：摘要只渲染与问题最相关的片段

    private struct CompactPiece {
        let turn: Int
        let side: Swift.Character
        let text: String
    }

    private static let compactPieceMarker = try! NSRegularExpression(
        pattern: #"(?:(?<=\s)|^)(\d+)\s+([UA]):"#)
    private static let compactQuestionEnd = try! NSRegularExpression(pattern: #"[？?]\s*$"#)

    private static func summaryLineIsQuestion(_ line: String) -> Bool {
        let ns = line as NSString
        return compactQuestionEnd.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) != nil
    }
    private static let compactNumberPattern = try! NSRegularExpression(
        pattern: #"\d+|[一二三四五六七八九十百千万两半]+(?:个|次|年|个月|月|周|天|日|号|小时|分钟|岁|人|位|只|条|本|张|件|场|杯|份|项|段|群|家|辆|首|部|幅)"#)
    private static let compactYesNoPattern = try! NSRegularExpression(
        pattern: #"是的|当然|确实|真的|没错|不是|没有|不|没|会|能|可以|愿意|喜欢|爱"#)

    private static func summaryPieces(_ text: String) -> [CompactPiece] {
        let ns = text as NSString
        let matches = compactPieceMarker.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [] }
        var out: [CompactPiece] = []
        for (index, match) in matches.enumerated() {
            guard match.numberOfRanges >= 3 else { continue }
            let turnText = ns.substring(with: match.range(at: 1))
            let sideText = ns.substring(with: match.range(at: 2))
            guard let turn = Int(turnText), let side = sideText.first else { continue }
            let start = match.range.location + match.range.length
            let end = index + 1 < matches.count ? matches[index + 1].range.location : ns.length
            let body = ns.substring(with: NSRange(location: start, length: max(0, end - start)))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { out.append(CompactPiece(turn: turn, side: side, text: body)) }
        }
        return out
    }

    private static func compactPieceIsQuestion(_ text: String) -> Bool {
        let ns = text as NSString
        return compactQuestionEnd.firstMatch(in: text,
                                             range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static let compactDeclarativeStop = try! NSRegularExpression(pattern: #"[。！!]"#)

    private static func compactPieceIsPureQuestion(_ text: String) -> Bool {
        guard compactPieceIsQuestion(text) else { return false }
        let ns = text as NSString
        return compactDeclarativeStop.firstMatch(in: text,
                                                 range: NSRange(location: 0, length: ns.length)) == nil
    }

    private static let defaultSummaryBlockLimit = 8
    private static let expandedSummaryBlockLimit = 16
    private static let extraSummaryBlockPieceLimit = 3
    private static let adaptiveSummaryBlockScoreRatio = 0.4

    private static func adaptiveSummaryBlockLimit(for summaries: [ContextHit]) -> Int {
        guard summaries.count >= defaultSummaryBlockLimit,
              let topScore = summaries.first?.score, topScore > 0,
              summaries[defaultSummaryBlockLimit - 1].score
                  >= adaptiveSummaryBlockScoreRatio * topScore else {
            return defaultSummaryBlockLimit
        }
        return min(expandedSummaryBlockLimit, summaries.count)
    }

    private static func compactSummaryHits(query: String, hits: [ContextHit],
                                           lexicon: CausalLexicon,
                                           store: MemoryStore) -> [ContextHit] {
        guard !hits.isEmpty else { return hits }
        var previousQuestionByBlockStart: [Int: String] = [:]
        if let allSummaries = try? store.summaries(limit: 100_000) {
            var lastQuestionByEndTurn: [Int: String] = [:]
            for summary in allSummaries {
                if let last = summaryPieces(summary.rawEpisodeText).last,
                   compactPieceIsQuestion(last.text) {
                    lastQuestionByEndTurn[summary.toTurn] = last.text
                }
            }
            for hit in hits {
                if let first = summaryPieces(hit.text).first,
                   let question = lastQuestionByEndTurn[first.turn - 1] {
                    previousQuestionByBlockStart[first.turn] = question
                }
            }
        }
        let summaries = hits.map { hit in
            MemoryStore.Summary(sid: hit.label, at: hit.at ?? "", fromTurn: hit.fromTurn,
                                toTurn: hit.toTurn, coversTurns: hit.label, text: hit.text,
                                episodeText: hit.text, userName: hit.userName,
                                assistantName: hit.assistantName, slotsJSON: hit.slotsJSON)
        }
        let speakerNames = summarySpeakerNames(from: summaries)
        let speakerTerms = summarySpeakerTerms(from: summaries)
        let expansion = lexicon.semanticExpandedTerms(for: query)
        let roleQuery = buildRoleQuery(query: query, speakerNames: speakerNames,
                                       summaries: summaries, lexicon: lexicon, compact: true)
        let baseTerms = compactRerankTerms(
            summaryRerankTerms(query).filter { !speakerTerms.contains($0) },
            role: roleQuery, compact: true)
        let components = rerankComponents(query: query, lexicon: lexicon,
                                          excluding: Set(speakerNames).union(roleQuery.aliases))
        let compTexts = hits.map { $0.text.lowercased() }
        let hitN = Double(max(1, hits.count))
        var compDF = [Int](repeating: 0, count: components.count)
        for (ci, comp) in components.enumerated() {
            compDF[ci] = compTexts.reduce(0) { $0 + ($1.contains(comp.text) ? 1 : 0) }
        }
        var compWeights = [Double](repeating: 0.0, count: components.count)
        for ci in components.indices {
            let df = compDF[ci]
            guard df > 0 else { continue }
            if hits.count >= 8, Double(df) / hitN > 0.8 { continue }
            let idf = max(0.05, log((hitN + 0.5) / (Double(df) + 0.5)))
            compWeights[ci] = idf * pow(Double(components[ci].text.count), 0.6) * components[ci].factor
        }
        var termList: [(text: String, factor: Double)] = baseTerms.map { ($0, 1.0) }
        var seen = Set(baseTerms)
        for item in expansion {
            let term = item.term.lowercased()
            if seen.insert(term).inserted {
                termList.append((term, item.weight * semanticExpansionFactor))
            }
        }
        let n = Double(hits.count)
        let texts = hits.map { $0.text.lowercased() }
        var weights = [Double](repeating: 0, count: termList.count)
        for (index, term) in termList.enumerated() {
            let df = texts.reduce(0) { $0 + ($1.contains(term.text) ? 1 : 0) }
            guard df > 0 else { continue }
            if hits.count >= 8, Double(df) / n > 0.8 { continue }
            let idf = max(0.05, log((n + 0.5) / (Double(df) + 0.5)))
            weights[index] = idf * pow(Double(term.text.count), 0.6) * term.factor
        }
        if !components.isEmpty {
            let componentTexts = Set(components.map { $0.text })
            let baseSet = Set(baseTerms)
            for index in termList.indices where baseSet.contains(termList[index].text) {
                let t = termList[index].text
                if componentTexts.contains(t) { weights[index] = 0.0; continue }
                guard !summaryIsDateToken(t), containsCJK(t), t.count <= 2 else { continue }
                weights[index] *= 0.2
            }
        }
        guard let maxWeight = weights.max(), maxWeight > 0 else { return hits }
        let asksTime = ["什么时候", "何时", "几号", "哪天", "哪一天", "几月", "哪年", "哪一年", "多久"]
            .contains { query.contains($0) }
        let asksPlace = ["哪里", "哪儿", "在哪", "什么地方", "去哪", "哪座", "哪个城市", "哪个国家", "哪家", "哪个地方"]
            .contains { query.contains($0) }
        let asksWhy = ["为什么", "为何", "原因", "怎么会", "凭什么"].contains { query.contains($0) }
        let asksNum = ["多少", "几个", "几次", "几位", "几岁", "多大", "多长", "多久"].contains { query.contains($0) }
        let asksYesNo = query.hasSuffix("吗")
            || ["是否", "有没有", "能不能", "可不可以", "会不会", "愿意"].contains { query.contains($0) }
        let subjectRoles = roleQuery.subjectRoles
        let aliases = roleQuery.aliases
        let hasSubject = roleQuery.hasSubject
        let questionPenalty = 0.8
        let speakerBonus = 0.2
        let typeBonus = 0.2
        let pieceAttentionScale = 0.35
        let ratioThreshold = 0.14
        // 首块是落在 recall@1 的摘要块，放宽片段阈值让更多答案片段有机会进入首行；其余块维持 0.4 控制 token。
        let firstBlockRatioThreshold = 0.1
        let maxPieces = 6
        let firstBlockMaxPieces = 8
        return hits.enumerated().map { index, hit in
            let pieces = summaryPieces(hit.text)
            guard !pieces.isEmpty else { return hit }
            let hitDateTokens = summaryDateTokens(hit.at ?? "")
            let hitSlots = MemorySummarizer.decodeSlots(hit.slotsJSON)
            var slotsByTurnSide: [String: [MemorySentenceSlot]] = [:]
            for slot in hitSlots {
                slotsByTurnSide["\(slot.turn)-\(slot.side)", default: []].append(slot)
            }
            var scored: [(piece: CompactPiece, score: Double)] = []
            for piece in pieces {
                let low = piece.text.lowercased()
                let ns = piece.text as NSString
                let range = NSRange(location: 0, length: ns.length)
                var score = 0.0
                for (index, term) in termList.enumerated() where weights[index] > 0 {
                    let count = summaryCountOccurrences(of: term.text, in: low)
                    if count > 0 { score += weights[index] * Double(count) / (Double(count) + 1.0) }
                }
                if !components.isEmpty {
                    var compCovered = 0.0
                    var matched = [Bool](repeating: false, count: components.count)
                    for (index, comp) in components.enumerated() where compWeights[index] > 0 {
                        let match = componentMatch(comp, in: low, wholeWordMatch: false)
                        if match.count > 0 {
                            matched[index] = true
                            let saturation = 0.6 + 0.4 * Double(match.count) / (Double(match.count) + 1.0)
                            compCovered += compWeights[index] * saturation * match.factor
                        }
                    }
                    var adjacency = 0.0
                    if components.count >= 2 {
                        for index in 0..<(components.count - 1) where matched[index] && matched[index + 1] {
                            let match = componentAdjacencyFactor(components[index], components[index + 1],
                                                           in: low, wholeWordMatch: false)
                            if match > 0 {
                                adjacency += max(compWeights[index], compWeights[index + 1]) * match
                            }
                        }
                    }
                    score += 0.2 * compCovered + 0.1 * adjacency
                }
                if hasSubject {
                    let roleMatch = subjectRoles.contains(String(describing: piece.side).lowercased())
                    let aliasHit = aliases.contains { low.contains($0) }
                    if roleMatch || aliasHit { score += speakerBonus * maxWeight }
                }
                let pieceRoleMatch = subjectRoles.contains(String(describing: piece.side).lowercased())
                let pieceAliasHit = aliases.contains { low.contains($0) }
                let pieceSHit: Bool = (hasSubject && !subjectRoles.isEmpty) ? (pieceRoleMatch || pieceAliasHit) : true
                let pieceLineAct = roleQuery.genericActivity ? roleLineHasAction(piece.text) : false
                var pieceAHit = !roleQuery.actions.isEmpty
                    && (roleWordsIn(low, variants: roleQuery.actionVariants) || pieceLineAct)
                let pieceImplicit = roleQuery.attention.objectUnknown
                    ? roleImplicitObjectInfo(in: piece.text, role: roleQuery) : nil
                if let pieceImplicit, pieceImplicit.action {
                    pieceAHit = true
                }
                let pieceObjectActive = !roleQuery.objects.isEmpty || roleQuery.attention.objectUnknown
                let pieceOHit: Bool
                if roleQuery.attention.objectUnknown {
                    pieceOHit = pieceImplicit?.object ?? false
                } else {
                    pieceOHit = !roleQuery.objects.isEmpty
                        && (roleWordsIn(low, variants: roleQuery.objectVariants)
                            || (roleQuery.genericActivity && pieceLineAct
                                && roleQuery.objects.contains { roleGenericObjects.contains($0) }))
                }
                let pieceConditionActive = !roleQuery.condKinds.isEmpty || !roleQuery.conditions.isEmpty
                let pieceCHit = pieceConditionActive && roleConditionMatch(piece.text, role: roleQuery,
                                                                           docDateTokens: hitDateTokens,
                                                                           compact: true)
                let pieceAtt = roleQuery.attention
                let pieceFocusPenalty = 0.85
                let pieceSPen = pieceAtt.focus == "subject" ? pieceFocusPenalty : 0.0
                let pieceAPen = pieceAtt.focus == "action" ? pieceFocusPenalty : 0.0
                let pieceOPen = (pieceAtt.focus == "object" && pieceAtt.objectUnknown) ? pieceFocusPenalty : 0.0
                var pieceSum = 0.0
                var pieceTotal = 0.0
                if hasSubject {
                    pieceTotal += pieceAtt.subjectWeight
                    pieceSum += pieceSHit ? pieceAtt.subjectWeight : -pieceSPen * pieceAtt.subjectWeight
                }
                if !roleQuery.actions.isEmpty {
                    pieceTotal += pieceAtt.actionWeight
                    pieceSum += pieceAHit ? pieceAtt.actionWeight : -pieceAPen * pieceAtt.actionWeight
                }
                if pieceObjectActive {
                    pieceTotal += pieceAtt.objectWeight
                    pieceSum += pieceOHit ? pieceAtt.objectWeight : -pieceOPen * pieceAtt.objectWeight
                }
                if pieceConditionActive {
                    pieceTotal += pieceAtt.conditionWeight
                    pieceSum += pieceCHit ? pieceAtt.conditionWeight : 0.0
                }
                let pieceHasContentSlots = !roleQuery.actions.isEmpty || pieceObjectActive || pieceConditionActive
                let pieceContentMatched = (!roleQuery.actions.isEmpty && pieceAHit)
                    || (pieceObjectActive && pieceOHit)
                    || (pieceConditionActive && pieceCHit)
                let pieceAttentionOn = pieceAtt.subjectWeight + pieceAtt.actionWeight
                    + pieceAtt.objectWeight + pieceAtt.conditionWeight > 0
                var pieceBalance = 0.0
                if pieceAttentionOn && pieceTotal > 0 && pieceHasContentSlots && pieceContentMatched {
                    pieceBalance = max(0.0, min(1.0, pieceSum / pieceTotal))
                }
                var slotBalance = 0.0
                if let turnSlots = slotsByTurnSide["\(piece.turn)-\(String(piece.side))"],
                   !turnSlots.isEmpty {
                    for slot in turnSlots {
                        let info = roleSlotAlignment(slot, role: roleQuery,
                                                     docDateTokens: hitDateTokens, compact: true)
                        if info.subjectAligned && info.contentHits > 0 && info.totalWeight > 0 {
                            slotBalance = max(slotBalance, info.attention)
                        }
                    }
                }
                score += pieceAttentionScale * maxWeight * max(pieceBalance, slotBalance)
                if asksTime, summaryTimeExpression.firstMatch(in: piece.text, range: range) != nil {
                    score += typeBonus * maxWeight
                } else if asksPlace, rolePlaceQuestionRegexCompact.firstMatch(in: piece.text, range: range) != nil {
                    score += typeBonus * maxWeight
                } else if asksWhy, rerankWhyPattern.firstMatch(in: piece.text, range: range) != nil {
                    score += typeBonus * maxWeight
                } else if asksNum, compactNumberPattern.firstMatch(in: piece.text, range: range) != nil {
                    score += typeBonus * maxWeight
                } else if asksYesNo, compactYesNoPattern.firstMatch(in: piece.text, range: range) != nil {
                    score += typeBonus * maxWeight
                }
                if compactPieceIsPureQuestion(piece.text) {
                    score -= questionPenalty * maxWeight
                }
                scored.append((piece, score))
            }
            scored.sort { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.piece.turn < rhs.piece.turn
            }
            guard let top = scored.first else { return hit }
            var selected: [(piece: CompactPiece, score: Double)] = [(top.piece, top.score)]
            let ratio = index == 0 ? firstBlockRatioThreshold : ratioThreshold
            let pieceLimit: Int
            if index == 0 {
                pieceLimit = firstBlockMaxPieces
            } else if index >= Self.defaultSummaryBlockLimit {
                pieceLimit = Self.extraSummaryBlockPieceLimit
            } else {
                pieceLimit = maxPieces
            }
            for item in scored.dropFirst() where selected.count < pieceLimit {
                if item.score > 0, item.score >= ratio * top.score {
                    selected.append((item.piece, item.score))
                }
            }
            selected.sort { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.piece.turn < rhs.piece.turn
            }
            func speakerLabel(_ side: Swift.Character) -> String {
                let name = side == "U" ? hit.userName : hit.assistantName
                if !name.isEmpty { return name }
                return side == "U" ? "用户" : "助手"
            }
            func renderedPiece(_ piece: CompactPiece) -> String {
                return "\(piece.turn) \(speakerLabel(piece.side))：\(piece.text)"
            }
            var renderedTexts: [String] = []
            var selectedTurns = Set(selected.map(\.piece.turn))
            // 前五个摘要块已覆盖主要召回；只给它们补上文，将 8 块全补的 token 增幅从约 25% 压到约 15%。
            let contextBlockLimit = 5
            let maxContextsPerBlock = 2
            let maxAnswersPerBlock = 2
            var addedContext = 0
            var addedAnswers = 0
            let firstTurnInBlock = pieces.first?.turn
            for item in selected {
                renderedTexts.append(renderedPiece(item.piece))
                selectedTurns.insert(item.piece.turn)
                if index < contextBlockLimit, compactPieceIsQuestion(item.piece.text),
                   let next = pieces.first(where: { $0.turn == item.piece.turn + 1 }),
                   next.side != item.piece.side,
                   !selectedTurns.contains(next.turn), addedAnswers < maxAnswersPerBlock {
                    renderedTexts.append(renderedPiece(next))
                    selectedTurns.insert(next.turn)
                    addedAnswers += 1
                }
                guard index < contextBlockLimit, addedContext < maxContextsPerBlock,
                      !compactPieceIsQuestion(item.piece.text) else { continue }
                let context: CompactPiece?
                if let prev = pieces.first(where: { $0.turn == item.piece.turn - 1 }),
                   prev.side != item.piece.side,
                   compactPieceIsQuestion(prev.text) {
                    context = prev
                } else if item.piece.turn == firstTurnInBlock,
                          let question = previousQuestionByBlockStart[item.piece.turn] {
                    context = CompactPiece(turn: item.piece.turn - 1,
                                           side: item.piece.side == "U" ? "A" : "U",
                                           text: question)
                } else {
                    context = nil
                }
                if let context, context.text != item.piece.text,
                   !selectedTurns.contains(context.turn) {
                    renderedTexts.append("（上文：\(renderedPiece(context))）")
                    selectedTurns.insert(context.turn)
                    addedContext += 1
                }
            }
            var copy = hit
            copy.selectedText = renderedTexts.joined(separator: " ")
            return copy
        }
    }

    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x2E80...0x2FFF).contains(v) || (0x3040...0x30FF).contains(v)
                || (0x3100...0x312F).contains(v) || (0x3130...0x318F).contains(v)
                || (0x3400...0x9FFF).contains(v) || (0xAC00...0xD7AF).contains(v)
                || (0xF900...0xFAFF).contains(v) || (0x20000...0x3134F).contains(v)
        }
    }

    private static let summaryRerankStopWords: [String] = [
        "什么时候", "可不可以", "什么样", "为什么", "怎么样", "是不是", "有没有", "能不能", "这样的", "那样的", "过程中",
        "多少", "哪些", "哪个", "哪里", "哪儿", "哪支", "哪位", "哪部", "哪首", "哪本", "哪只", "哪条", "哪件", "哪张",
        "哪场", "哪次", "哪种", "哪样", "什么", "怎么", "如何", "是否", "能否", "可以", "可能", "请问", "告诉", "记得",
        "知道", "提到", "关于", "对于", "以及", "还是", "或者", "因为", "所以", "但是", "不过", "而且", "如果", "的话",
        "这个", "那个", "这些", "那些", "这种", "那种", "这次", "那次", "这里", "那里", "一个", "一种", "一幅", "一部",
        "一首", "一本", "一只", "一条", "一次", "一场", "一件", "一张", "一些", "一下", "一位", "一名", "一家", "一杯",
        "一份", "一项", "一段", "一群", "我们", "你们", "他们", "她们", "它们", "咱们", "自己", "大家", "人们", "非常",
        "比较", "应该", "需要", "经常", "通常", "一般", "平时", "现在", "最近", "以前", "过去", "将来", "曾经", "已经",
        "正在", "仍然", "只是", "就是", "不是", "没有", "因此", "然后", "接着", "最后", "首先", "其次", "另外", "此外",
        "同时", "比如", "例如", "等等", "之类", "方面", "领域", "情况", "时候", "时间", "地方", "东西", "事情", "方式",
        "方法", "原因", "结果", "问题", "答案", "内容", "部分", "类型", "种类", "风格", "程度", "样子", "感觉", "想法",
        "说法", "哪", "谁", "请", "一", "我", "你", "他", "她", "它", "的", "了", "吗", "呢", "吧", "啊", "呀", "哦",
        "嘛", "啦", "着", "过", "地", "得", "是", "有", "在", "和", "与", "及", "跟", "同", "或", "把", "被", "给", "对",
        "向", "从", "到", "由", "为", "于", "中", "里", "上", "下", "内", "外", "也", "都", "还", "就", "才", "又", "再",
        "很", "太", "更", "最", "会", "要", "想", "能", "不", "没", "别", "并", "而", "但", "却", "像", "等",
    ]
    private static let summaryRerankSingleStopWords: Set<Swift.Character> =
        Set(summaryRerankStopWords.filter { $0.count == 1 }.compactMap { $0.first })
    private static let summaryRerankPunct = Set("？?！!，,。.、；;：:（）()「」\"'“”‘’ \n\r\t—…-~+*/\\|<>[]{}")

    private static let summaryDateFullCN = try! NSRegularExpression(pattern: #"(\d{4})\s*年\s*(\d{1,2})\s*月\s*(\d{1,2})\s*[日号]"#)
    private static let summaryDateISO = try! NSRegularExpression(pattern: #"(\d{4})-(\d{1,2})-(\d{1,2})"#)
    private static let summaryDateYearMonth = try! NSRegularExpression(pattern: #"(\d{4})\s*年\s*(\d{1,2})\s*月"#)
    private static let summaryDateMonthDay = try! NSRegularExpression(pattern: #"(\d{1,2})\s*月\s*(\d{1,2})\s*[日号]"#)
    private static let summaryDateYear = try! NSRegularExpression(pattern: #"(\d{4})\s*年"#)
    private static let summaryDateMonth = try! NSRegularExpression(pattern: #"(\d{1,2})\s*月"#)
    private static let summaryDateDay = try! NSRegularExpression(pattern: #"(\d{1,2})\s*[日号]"#)
    private static let summaryASCIIWord = try! NSRegularExpression(pattern: #"[a-z0-9]{2,}"#)
    private static let summaryLineMarker = try! NSRegularExpression(pattern: #"\d+\s*[UA][:：]"#)
    private static let summaryTimeExpression = try! NSRegularExpression(
        pattern: #"上周|上周末|下周|上个月|这个月|去年|今年|明年|昨天|前天|明天|昨晚|上周[一二三四五六日天]|周一|周二|周三|周四|周五|周六|周日|今天|\d+月|\d+年|\d+日|最近"#)
    private static let summaryAtPattern = try! NSRegularExpression(pattern: #"^(\d{4})-(\d{2})-(\d{2})"#)
    private static let summaryDateTokenPattern = try! NSRegularExpression(pattern: #"^\d+(?:年\d+月\d+日|年|月|日)$"#)

    private static func summaryIntString(_ value: String) -> String {
        String(Int(value) ?? 0)
    }

    private static func summaryReplaceMatches(_ regex: NSRegularExpression, in text: String,
                                              transform: ([String]) -> [String],
                                              add: (String) -> Void) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var output = ""
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                output += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            var groups: [String] = []
            for i in 1..<match.numberOfRanges {
                let range = match.range(at: i)
                groups.append(range.location == NSNotFound ? "" : ns.substring(with: range))
            }
            for token in transform(groups) { add(token) }
            output += " "
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            output += ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
        }
        return output
    }

    private static func summaryIsCJKIdeograph(_ ch: Swift.Character) -> Bool {
        ch.unicodeScalars.contains { scalar in
            (0x3400...0x9FFF).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value)
        }
    }

    private static let chineseDateUnitRegex = try! NSRegularExpression(
        pattern: #"(?<![0-9〇零○一二三四五六七八九十第])([〇零○一二三四五六七八九十]{2,4})年|([〇零○一二三四五六七八九十]{1,2})月|([〇零○一二三四五六七八九十]{1,3})[日号]"#)

    private static let englishMonthNumbers: [String: Int] = [
        "january": 1, "jan": 1, "february": 2, "feb": 2, "march": 3, "mar": 3,
        "april": 4, "apr": 4, "may": 5, "june": 6, "jun": 6, "july": 7, "jul": 7,
        "august": 8, "aug": 8, "september": 9, "sept": 9, "sep": 9,
        "october": 10, "oct": 10, "november": 11, "nov": 11, "december": 12, "dec": 12,
    ]
    private static let englishMonthNames =
        #"(?:january|february|march|april|may|june|july|august|september|october|november|december|jan|feb|mar|apr|jun|jul|aug|sept|sep|oct|nov|dec)"#
    private static let englishMonthDayRegex = try! NSRegularExpression(
        pattern: #"\b("# + englishMonthNames + #")\.?\s+(\d{1,2})(?:st|nd|rd|th)?(?:\s*,?\s*(\d{4}))?\b"#,
        options: .caseInsensitive)
    private static let englishDayMonthRegex = try! NSRegularExpression(
        pattern: #"\b(\d{1,2})(?:st|nd|rd|th)?\s+("# + englishMonthNames + #")\s*,?\s*(\d{4})?\b"#,
        options: .caseInsensitive)
    private static let englishMonthYearRegex = try! NSRegularExpression(
        pattern: #"\b("# + englishMonthNames + #")\.?\s*,?\s*(\d{4})\b"#,
        options: .caseInsensitive)
    private static let englishYearOnlyRegex = try! NSRegularExpression(
        pattern: #"\b(?:in|during|since|from|of|by)\s+((?:19|20)\d{2})\b"#,
        options: .caseInsensitive)

    private static func englishDateCanonical(month: String, monthRaw: String,
                                             day: String?, year: String?) -> String {
        guard let m = englishMonthNumbers[month.lowercased()] else { return "" }
        // 小写 "may" 多为情态动词；只有首字母大写时才当月份。
        if month.lowercased() == "may", monthRaw.first?.isUppercase != true { return "" }
        var out = ""
        if let year, !year.isEmpty, Int(year) != nil { out += "\(year)年" }
        out += "\(m)月"
        if let day, let d = Int(day), (1...31).contains(d) { out += "\(d)日" }
        return out
    }

    private static func replaceDateMatches(_ text: String, regex: NSRegularExpression,
                                           transform: ([String], String) -> String) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            var groups = [String]()
            for i in 0..<match.numberOfRanges {
                let r = match.range(at: i)
                groups.append(r.location == NSNotFound ? "" : ns.substring(with: r))
            }
            let canonical = transform(groups, groups.first ?? "")
            out += canonical.isEmpty ? (groups.first ?? "") : canonical
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            out += ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
        }
        return out
    }

    private static func normalizeEnglishDateExpressions(_ text: String) -> String {
        var out = replaceDateMatches(text, regex: englishMonthDayRegex) { g, raw in
            guard g.count >= 4 else { return raw }
            return englishDateCanonical(month: g[1], monthRaw: raw, day: g[2], year: g[3])
        }
        out = replaceDateMatches(out, regex: englishDayMonthRegex) { g, raw in
            guard g.count >= 3 else { return raw }
            return englishDateCanonical(month: g[2], monthRaw: g[2], day: g[1], year: g[3])
        }
        out = replaceDateMatches(out, regex: englishMonthYearRegex) { g, raw in
            guard g.count >= 3 else { return raw }
            return englishDateCanonical(month: g[1], monthRaw: g[1], day: nil, year: g[2])
        }
        out = replaceDateMatches(out, regex: englishYearOnlyRegex) { g, raw in
            guard g.count >= 2, !g[1].isEmpty else { return raw }
            return "\(g[1])年"
        }
        return out
    }

    private static func normalizeChineseDateTokens(_ text: String) -> String {
        let ns = text as NSString
        let matches = chineseDateUnitRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            if match.range(at: 1).location != NSNotFound {
                let raw = ns.substring(with: match.range(at: 1))
                if let v = chineseDateNumber(raw) { out += "\(v)年" } else { out += raw + "年" }
            } else if match.range(at: 2).location != NSNotFound {
                let raw = ns.substring(with: match.range(at: 2))
                if let v = chineseDateNumber(raw) { out += "\(v)月" } else { out += raw + "月" }
            } else if match.range(at: 3).location != NSNotFound {
                let raw = ns.substring(with: match.range(at: 3))
                if let v = chineseDateNumber(raw) { out += "\(v)日" } else { out += raw + "日" }
            } else {
                out += ns.substring(with: match.range)
            }
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            out += ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
        }
        return out
    }

    private static func summaryRerankTerms(_ query: String) -> [String] {
        var terms: [String] = []
        var seen = Set<String>()
        func add(_ token: String) {
            guard !token.isEmpty, seen.insert(token).inserted else { return }
            terms.append(token)
        }
        var replaced = normalizeChineseDateTokens(normalizeEnglishDateExpressions(query).lowercased())
        for word in summaryRerankStopWords where word.count > 1 && replaced.contains(word) {
            replaced = replaced.replacingOccurrences(of: word, with: " ")
        }
        let cleaned = String(replaced.map { summaryRerankPunct.contains($0) ? " " : $0 })
        let segments = cleaned.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        for segment in segments {
            var rest = segment
            rest = summaryReplaceMatches(summaryDateFullCN, in: rest, transform: { g in
                guard g.count >= 3 else { return [] }
                let y = summaryIntString(g[0]), m = summaryIntString(g[1]), d = summaryIntString(g[2])
                return ["\(y)年\(m)月\(d)日", "\(y)年", "\(m)月", "\(d)日"]
            }, add: add)
            rest = summaryReplaceMatches(summaryDateISO, in: rest, transform: { g in
                guard g.count >= 3 else { return [] }
                let y = summaryIntString(g[0]), m = summaryIntString(g[1]), d = summaryIntString(g[2])
                return ["\(y)年\(m)月\(d)日", "\(y)年", "\(m)月", "\(d)日"]
            }, add: add)
            rest = summaryReplaceMatches(summaryDateYearMonth, in: rest, transform: { g in
                guard g.count >= 2 else { return [] }
                return ["\(summaryIntString(g[0]))年", "\(summaryIntString(g[1]))月"]
            }, add: add)
            rest = summaryReplaceMatches(summaryDateMonthDay, in: rest, transform: { g in
                guard g.count >= 2 else { return [] }
                return ["\(summaryIntString(g[0]))月", "\(summaryIntString(g[1]))日"]
            }, add: add)
            rest = summaryReplaceMatches(summaryDateYear, in: rest, transform: { g in
                guard let y = g.first else { return [] }
                return ["\(summaryIntString(y))年"]
            }, add: add)
            rest = summaryReplaceMatches(summaryDateMonth, in: rest, transform: { g in
                guard let m = g.first else { return [] }
                return ["\(summaryIntString(m))月"]
            }, add: add)
            rest = summaryReplaceMatches(summaryDateDay, in: rest, transform: { g in
                guard let d = g.first else { return [] }
                return ["\(summaryIntString(d))日"]
            }, add: add)

            let ns = rest as NSString
            for match in summaryASCIIWord.matches(in: rest, range: NSRange(location: 0, length: ns.length)) {
                add(ns.substring(with: match.range))
            }
            var run: [Swift.Character] = []
            func flushRun() {
                guard !run.isEmpty else { return }
                for ch in run where !summaryRerankSingleStopWords.contains(ch) { add(String(ch)) }
                if run.count >= 2 {
                    for i in 0..<(run.count - 1) {
                        let pair = String(run[i...i + 1])
                        if pair.allSatisfy({ summaryRerankSingleStopWords.contains($0) }) { continue }
                        add(pair)
                    }
                }
                run.removeAll(keepingCapacity: true)
            }
            for ch in rest {
                if summaryIsCJKIdeograph(ch) { run.append(ch) } else { flushRun() }
            }
            flushRun()
        }
        return terms
    }

    private static func compactRerankTerms(_ terms: [String], role: RoleQuery?, compact: Bool) -> [String] {
        guard compact, let role else { return terms }
        let actionEnds = Set(role.actions.compactMap { $0.last })
        let aliasEnds = Set(role.aliases.compactMap { $0.last })
        let aliasStarts = Set(role.aliases.compactMap { $0.first })
        let aspect: Set<Swift.Character> = ["了", "着", "过", "的", "地", "得", "吗", "呢", "吧", "啊", "呀"]
        return terms.filter { term in
            guard term.count == 2, let first = term.first, let last = term.last else { return true }
            if aspect.contains(last) && actionEnds.contains(first) { return false }
            if role.aliases.contains(term) || role.actions.contains(term) || role.objects.contains(term) {
                return true
            }
            if aliasEnds.contains(first) || aliasStarts.contains(last) { return false }
            return true
        }
    }

    private static func summaryDateTokens(_ at: String) -> Set<String> {
        let ns = at as NSString
        guard let match = summaryAtPattern.firstMatch(in: at, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 4 else { return [] }
        let y = summaryIntString(ns.substring(with: match.range(at: 1)))
        let m = summaryIntString(ns.substring(with: match.range(at: 2)))
        let d = summaryIntString(ns.substring(with: match.range(at: 3)))
        return ["\(y)年", "\(m)月", "\(d)日", "\(y)年\(m)月", "\(y)年\(m)月\(d)日"]
    }

    private static func summaryIsDateToken(_ token: String) -> Bool {
        let ns = token as NSString
        return summaryDateTokenPattern.firstMatch(in: token,
                                                  range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static func summaryLines(_ text: String) -> [String] {
        let ns = text as NSString
        let matches = summaryLineMarker.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var starts: [Int] = []
        for match in matches { starts.append(match.range.location) }
        guard !starts.isEmpty else { return [text.lowercased()] }
        var lines: [String] = []
        var previous = 0
        for start in starts {
            if start > previous {
                lines.append(ns.substring(with: NSRange(location: previous, length: start - previous)))
            }
            previous = start
        }
        if previous < ns.length {
            lines.append(ns.substring(with: NSRange(location: previous, length: ns.length - previous)))
        }
        return lines.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { $0.lowercased() }
    }

    private static func summaryCountWholeWordOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        func isWordChar(_ ch: Swift.Character) -> Bool {
            for scalar in ch.unicodeScalars {
                switch scalar.properties.generalCategory {
                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                     .nonspacingMark, .spacingMark, .enclosingMark,
                     .decimalNumber, .letterNumber, .otherNumber:
                    return true
                default:
                    continue
                }
            }
            return false
        }
        var count = 0
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let range = haystack.range(of: needle, options: [], range: searchStart..<haystack.endIndex) {
            let beforeOK = range.lowerBound == haystack.startIndex
                || !isWordChar(haystack[haystack.index(before: range.lowerBound)])
            let afterOK = range.upperBound == haystack.endIndex
                || !isWordChar(haystack[range.upperBound])
            if beforeOK && afterOK { count += 1 }
            searchStart = haystack.index(after: range.lowerBound)
        }
        return count
    }

    private static func summaryCountOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var start = haystack.startIndex
        while start < haystack.endIndex,
              let range = haystack.range(of: needle, options: [], range: start..<haystack.endIndex) {
            count += 1
            start = range.upperBound
        }
        return count
    }

    private struct RerankDoc {
        let text: String
        let rawText: String
        let lines: [String]
        let dateTokens: Set<String>
        let slots: [MemorySentenceSlot]
    }

    private struct RerankTerm {
        let text: String
        let factor: Double
        let isBase: Bool
    }

    private struct RerankHit {
        let score: Double
        let hasBaseHit: Bool
        let hasTimeBonus: Bool
        let expansionMatchCount: Int
        let roleAttention: Double

        init(score: Double, hasBaseHit: Bool, hasTimeBonus: Bool,
             expansionMatchCount: Int, roleAttention: Double = 0.0) {
            self.score = score
            self.hasBaseHit = hasBaseHit
            self.hasTimeBonus = hasTimeBonus
            self.expansionMatchCount = expansionMatchCount
            self.roleAttention = roleAttention
        }
    }

    /// 紧凑片段选择里的语义扩展权重（保留原有 0.6）。
    private static let semanticExpansionFactor = 0.6
    /// 摘要/事件块级重排里的语义扩展权重。块级语料里常见扩展词会在多个摘要重复命中，
    /// 0.6 会压过查询中的稀有原词；压低到 0.2 让原词主导，扩展只保留桥接作用。
    private static let rerankExpansionFactor = 0.12

    struct RerankComponent: Equatable {
        let text: String
        let factor: Double
    }

    /// 常见查询分项（活动类型/动作/对象）。它们和因果词表里的动作—客体词一起作为
    /// 分词词典：查询「慈善篮球比赛」按 慈善 / 篮球 / 比赛 三个分项独立计分，
    /// 而不是让单字和跨词二元组（善篮/球比）糊在一起。
    static let rerankFacetWords: [String] = [
        "慈善", "公益", "志愿", "志愿服务", "志愿者", "捐款", "募捐", "捐赠", "捐献", "爱心",
        "篮球", "足球", "网球", "棒球", "排球", "羽毛球", "乒乓球", "台球", "冰球",
        "比赛", "锦标赛", "球赛", "联赛", "训练营", "运动会", "马拉松",
        "活动", "项目", "演出", "表演", "演奏", "音乐会", "演唱会", "音乐节", "展览",
        "课程", "工作坊", "讲座", "聚会", "派对", "旅行", "旅游", "度假", "徒步", "露营",
        "钓鱼", "跑步", "舞蹈", "跳舞", "绘画", "摄影", "阅读", "写作", "编程", "游戏",
        "电影", "书籍", "宠物", "生日", "节日", "婚礼", "毕业", "礼物", "餐厅", "咖啡馆",
        "大学", "学校", "专业", "工作", "职业", "运动", "训练", "练习", "音乐", "艺术",
        "学习", "家庭", "朋友", "医生", "孩子", "父母", "组织", "举办", "主办", "主持",
        "参加", "参与", "参观", "拜访", "完成", "帮助", "招募", "庆祝", "约会", "见面",
        "聊天", "爱好", "兴趣", "计划", "安排", "生活",
    ]

    /// 分项的精确词形变体（只收同义/可截短词形，不做模糊字匹配）。
    static let rerankComponentVariants: [String: [String]] = [
        "比赛": ["赛", "球赛", "赛事", "锦标赛", "联赛"],
        "锦标赛": ["比赛", "赛"],
        "球赛": ["比赛", "赛"],
        "组织": ["举办", "主办", "主持"],
        "举办": ["组织", "主办", "主持"],
        "参加": ["参与", "出席"],
        "参与": ["参加", "出席"],
        "工作": ["职业"],
    ]

    private static func componentMatch(_ comp: RerankComponent, in text: String,
                                       wholeWordMatch: Bool) -> (count: Int, factor: Double) {
        let exact = wholeWordMatch
            ? summaryCountWholeWordOccurrences(of: comp.text, in: text)
            : summaryCountOccurrences(of: comp.text, in: text)
        if exact > 0 { return (exact, 1.0) }
        for variant in rerankComponentVariants[comp.text] ?? [] {
            let c = wholeWordMatch
                ? summaryCountWholeWordOccurrences(of: variant, in: text)
                : summaryCountOccurrences(of: variant, in: text)
            if c > 0 { return (c, 0.75) }
        }
        return (0, 0)
    }

    private static func componentAdjacencyFactor(_ left: RerankComponent, _ right: RerankComponent,
                                           in text: String, wholeWordMatch: Bool) -> Double {
        let lefts = [(left.text, 1.0)] + (rerankComponentVariants[left.text] ?? []).map { ($0, 0.75) }
        let rights = [(right.text, 1.0)] + (rerankComponentVariants[right.text] ?? []).map { ($0, 0.75) }
        var best = 0.0
        for (l, lf) in lefts {
            for (r, rf) in rights {
                let joined = l + r
                let spaced = l + " " + r
                if text.contains(joined) || (wholeWordMatch && text.contains(spaced)) {
                    best = max(best, lf * rf)
                }
            }
        }
        return best
    }

    static func rerankComponents(query: String, lexicon: CausalLexicon,
                                 excluding: Set<String> = []) -> [RerankComponent] {
        guard containsCJK(query) else { return [] }
        var masked = query.lowercased()
        let exclusions = excluding.map { $0.lowercased() }.filter { $0.count >= 2 }
            .sorted { $0.count > $1.count }
        for w in exclusions { masked = masked.replacingOccurrences(of: w, with: " ") }
        for w in summaryRerankStopWords where w.count >= 2 && containsCJK(w) {
            if masked.contains(w) { masked = masked.replacingOccurrences(of: w, with: " ") }
        }
        var words = Set<String>()
        func addWord(_ w: String) {
            let s = w.lowercased()
            if s.count >= 2 && containsCJK(s) { words.insert(s) }
        }
        for w in rerankFacetWords { addWord(w) }
        for w in roleExtraObjects { addWord(w) }
        for w in roleGenericObjects { addWord(w) }
        for edge in lexicon.edges {
            addWord(edge.source)
            addWord(edge.target)
        }
        let byFirst: [Swift.Character: [String]] = Dictionary(
            grouping: words.sorted { $0.count > $1.count }, by: { $0.first! })
        let chars = Array(masked)
        let singleStops = summaryRerankSingleStopWords
        var out: [RerankComponent] = []
        var seen = Set<String>()
        func append(_ text: String) {
            guard !text.isEmpty, !summaryIsDateToken(text),
                  !text.allSatisfy({ $0.isNumber }),
                  !singleStops.contains(text.first ?? " "),
                  seen.insert(text).inserted else { return }
            let factor = roleGenericObjects.contains(text) ? 0.85 : 1.0
            out.append(RerankComponent(text: text, factor: factor))
        }
        func matchWord(at index: Int) -> String? {
            guard let candidates = byFirst[chars[index]] else { return nil }
            for w in candidates {
                let wc = Array(w)
                if index + wc.count > chars.count { continue }
                if Array(chars[index..<(index + wc.count)]) == wc { return w }
            }
            return nil
        }
        var i = 0
        while i < chars.count && out.count < 8 {
            let ch = chars[i]
            if ch.isWhitespace || summaryRerankPunct.contains(ch) { i += 1; continue }
            if ch.isASCII {
                if ch.isLetter || ch.isNumber {
                    var j = i
                    var run = ""
                    while j < chars.count {
                        let c = chars[j]
                        if c.isASCII && (c.isLetter || c.isNumber) { run.append(c); j += 1 } else { break }
                    }
                    let low = run.lowercased()
                    if low.count >= 3, !englishExtraStopWords.contains(low),
                       !summaryRerankStopWords.contains(low), !summaryIsDateToken(low) {
                        append(low)
                    }
                    i = j
                    continue
                }
                i += 1
                continue
            }
            if singleStops.contains(ch) { i += 1; continue }
            if let w = matchWord(at: i) {
                append(w)
                i += Array(w).count
                continue
            }
            var j = i
            var run = ""
            while j < chars.count {
                let c = chars[j]
                if c.isWhitespace || summaryRerankPunct.contains(c) || singleStops.contains(c) { break }
                if j > i && matchWord(at: j) != nil { break }
                run.append(c)
                j += 1
            }
            let arr = Array(run)
            if arr.count == 1 {
                if roleSafeObjectChars.contains(run) { append(run) }
            } else if arr.count >= 2 {
                var k = 0
                while k < arr.count && out.count < 8 {
                    let remain = arr.count - k
                    if remain == 1 {
                        if roleSafeObjectChars.contains(String(arr[k])) { append(String(arr[k])) }
                        k += 1
                    } else {
                        append(String(arr[k...k + 1]))
                        k += 2
                    }
                }
            }
            if j == i { i += 1 } else { i = j }
        }
        return out
    }

    private static func rerankTerms(_ baseTerms: [String],
                                    expansion: [CausalLexicon.Expansion]) -> [RerankTerm] {
        var seen = Set(baseTerms)
        var terms = baseTerms.map { RerankTerm(text: $0, factor: 1.0, isBase: true) }
        for item in expansion {
            let term = item.term.lowercased()
            guard seen.insert(term).inserted else { continue }
            terms.append(RerankTerm(text: term, factor: item.weight * rerankExpansionFactor,
                                    isBase: false))
        }
        return terms
    }

    private static let rerankWhyPattern = try! NSRegularExpression(
        pattern: "因为|由于|所以|因此|为了|导致|于是|原因是|这样|才能|之所以")
    private static let rerankQuotePattern = try! NSRegularExpression(
        pattern: "《[^》]{1,40}》|「[^」]{1,40}」")

    private static func rerankScores(query: String, terms: [RerankTerm],
                                     docs: [RerankDoc], timeBonus: Double = 0.2,
                                     maxDocumentRatio: Double = 1.01,
                                     queryBaseLimit: Int = 0,
                                     whyBonus: Double = 0.0,
                                     lengthExponent: Double = 0.5,
                                     roleQuery: RoleQuery? = nil,
                                     wholeWordMatch: Bool = false,
                                     idfExponent: Double = 1.0,
                                     components: [RerankComponent] = [],
                                     componentBonus: Double = 0.0,
                                     compact: Bool = false) -> [RerankHit] {
        guard !terms.isEmpty, !docs.isEmpty else {
            return Array(repeating: RerankHit(score: 0.0, hasBaseHit: false, hasTimeBonus: false,
                                              expansionMatchCount: 0), count: docs.count)
        }
        let n = Double(docs.count)
        var counts = [[Int]](repeating: [Int](repeating: 0, count: terms.count), count: docs.count)
        var documentFrequency = [Int](repeating: 0, count: terms.count)
        var hasBaseMatch = [Bool](repeating: false, count: docs.count)
        var expansionMatches = [Int](repeating: 0, count: docs.count)
        for (docIndex, doc) in docs.enumerated() {
            for (termIndex, term) in terms.enumerated() {
                var c = wholeWordMatch ? summaryCountWholeWordOccurrences(of: term.text, in: doc.text)
                    : summaryCountOccurrences(of: term.text, in: doc.text)
                if summaryIsDateToken(term.text), doc.dateTokens.contains(term.text) { c += 1 }
                if c > 0 {
                    counts[docIndex][termIndex] = c
                    documentFrequency[termIndex] += 1
                    if term.isBase { hasBaseMatch[docIndex] = true }
                    else { expansionMatches[docIndex] += 1 }
                }
            }
        }
        var weights = [Double](repeating: 0.0, count: terms.count)
        for (termIndex, term) in terms.enumerated() {
            let df = documentFrequency[termIndex]
            guard df > 0 else { continue }
            if docs.count >= 8, Double(df) / n > maxDocumentRatio { continue }
            let rawIdf = max(0.05, log((n + 0.5) / (Double(df) + 0.5)))
            let idf = idfExponent == 1.0 ? rawIdf : pow(rawIdf, idfExponent)
            weights[termIndex] = idf * pow(Double(term.text.count), lengthExponent) * term.factor
        }
        if queryBaseLimit > 0 {
            let baseIndices = terms.indices.filter { terms[$0].isBase && weights[$0] > 0 }
            if baseIndices.count > queryBaseLimit {
                let ranked = baseIndices.sorted { lhs, rhs in
                    if weights[lhs] != weights[rhs] { return weights[lhs] > weights[rhs] }
                    return lhs < rhs
                }
                for index in ranked.dropFirst(queryBaseLimit) { weights[index] = 0.0 }
            }
        }
        if !components.isEmpty {
            let componentTexts = Set(components.map { $0.text })
            for termIndex in terms.indices where terms[termIndex].isBase {
                let t = terms[termIndex].text
                if componentTexts.contains(t) { weights[termIndex] = 0.0; continue }
                guard !summaryIsDateToken(t), !t.contains(where: { $0.isASCII }),
                      containsCJK(t), t.count <= 2 else { continue }
                weights[termIndex] *= 0.2
            }
        }
        guard let maxWeight = weights.max(), maxWeight > 0 else {
            return Array(repeating: RerankHit(score: 0.0, hasBaseHit: false, hasTimeBonus: false,
                                              expansionMatchCount: 0), count: docs.count)
        }
        // 分项计分：慈善 / 篮球 / 比赛 各自按词面命中、IDF 与覆盖计分，
        // 相邻分项同时原样相邻出现（如「慈善篮球」）再给邻接加成。
        var componentCovered = [Double](repeating: 0.0, count: docs.count)
        var componentAdjacency = [Double](repeating: 0.0, count: docs.count)
        if componentBonus > 0, !components.isEmpty {
            var compCounts = [[Int]](repeating: [Int](repeating: 0, count: components.count),
                                     count: docs.count)
            var compFactors = [[Double]](repeating: [Double](repeating: 0.0, count: components.count),
                                         count: docs.count)
            var compDF = [Int](repeating: 0, count: components.count)
            for (di, doc) in docs.enumerated() {
                for (ci, comp) in components.enumerated() {
                    var match = componentMatch(comp, in: doc.text, wholeWordMatch: wholeWordMatch)
                    if match.count == 0, summaryIsDateToken(comp.text),
                       doc.dateTokens.contains(comp.text) {
                        match = (1, 1.0)
                    }
                    if match.count > 0 {
                        compCounts[di][ci] = match.count
                        compFactors[di][ci] = match.factor
                        compDF[ci] += 1
                    }
                }
            }
            var compWeights = [Double](repeating: 0.0, count: components.count)
            for ci in components.indices {
                let df = compDF[ci]
                if df == 0 { continue }
                if docs.count >= 8, Double(df) / n > maxDocumentRatio { continue }
                let rawIdf = max(0.05, log((n + 0.5) / (Double(df) + 0.5)))
                let idf = idfExponent == 1.0 ? rawIdf : pow(rawIdf, idfExponent)
                compWeights[ci] = idf * pow(Double(components[ci].text.count), lengthExponent)
                    * components[ci].factor
            }
            if compWeights.contains(where: { $0 > 0 }) {
                for di in docs.indices {
                    var covered = 0.0
                    for ci in components.indices where compCounts[di][ci] > 0 && compWeights[ci] > 0 {
                        let c = compCounts[di][ci]
                        let saturation = 0.6 + 0.4 * Double(c) / (Double(c) + 1.0)
                        covered += compWeights[ci] * saturation * compFactors[di][ci]
                    }
                    componentCovered[di] = covered
                    if components.count >= 2 {
                        var adj = 0.0
                        for ci in 0..<(components.count - 1)
                            where compCounts[di][ci] > 0 && compCounts[di][ci + 1] > 0 {
                            let match = componentAdjacencyFactor(components[ci], components[ci + 1],
                                                           in: docs[di].text,
                                                           wholeWordMatch: wholeWordMatch)
                            if match > 0 {
                                adj += max(compWeights[ci], compWeights[ci + 1]) * match
                            }
                        }
                        componentAdjacency[di] = adj
                    }
                }
            }
        }
        let asksTime = ["什么时候", "何时", "几号", "哪天", "哪一天", "几月", "哪年", "哪一年", "多久"]
            .contains { query.contains($0) }
        let asksWhy = ["为什么", "为何", "原因", "怎么会", "凭什么"].contains { query.contains($0) }
        let compactRanking = compact && containsCJK(query)
        let asksPlace = ["哪里", "哪儿", "在哪", "什么地方", "去哪", "哪座", "哪个城市", "哪个国家", "哪家", "哪个地方"]
            .contains { query.contains($0) }
        let asksNum = ["多少", "几个", "几次", "几位", "几岁", "多大", "多长", "多久"].contains { query.contains($0) }
        let asksYesNo = query.hasSuffix("吗")
            || ["是否", "有没有", "能不能", "可不可以", "会不会", "愿意"].contains { query.contains($0) }
        let asksWhich = ["哪些", "哪个", "哪种", "哪类", "哪部", "哪本", "哪首", "哪支", "哪张", "哪件", "哪条", "哪只", "哪场", "哪次"]
            .contains { query.contains($0) }
        let totalQueryWeight = max(1e-9, weights.reduce(0, +))
        let localBlend = 0.6
        // 紧凑档 CJK 排序：问句/复述行降权，并按问题类型奖励直接含答案形态的块或行。
        let lineQuestionPenalty = 0.3
        let lineEchoPenalty = 0.3
        let answerTypeBonus = 0.2
        var hits = [RerankHit](repeating: RerankHit(score: 0.0, hasBaseHit: false, hasTimeBonus: false,
                                                     expansionMatchCount: 0),
                               count: docs.count)
        for docIndex in 0..<docs.count {
            var global = 0.0
            for termIndex in 0..<terms.count {
                let c = counts[docIndex][termIndex]
                if c > 0 { global += weights[termIndex] * Double(c) / (Double(c) + 1.0) }
            }
            var localBest = 0.0
            var bestLineRawScore = 0.0
            var bestLineRawText = ""
            var roleBestCoverage = 0.0
            var roleBestAttention = -Double.greatestFiniteMagnitude
            let roleLineMultiplier = 0.2
            let roleLineAttentionScale = 0.5
            let roleSummaryBonus = 0.05
            let roleMinContent = 0
            let roleMisalignedLineFactor = 0.6
            let roleSummaryFactorBase = 0.85
            if global > 0 {
                var roleInfos: [RoleLineInfo] = []
                for line in docs[docIndex].lines {
                    var lineScore = 0.0
                    var lineMatchedWeight = 0.0
                    for termIndex in 0..<terms.count where weights[termIndex] > 0 {
                        let c = wholeWordMatch ? summaryCountWholeWordOccurrences(of: terms[termIndex].text, in: line)
                            : summaryCountOccurrences(of: terms[termIndex].text, in: line)
                        if c > 0 {
                            lineScore += weights[termIndex] * Double(c) / (Double(c) + 1.0)
                            lineMatchedWeight += weights[termIndex]
                        }
                    }
                    if lineScore > bestLineRawScore {
                        bestLineRawScore = lineScore
                        bestLineRawText = line
                    }
                    if compactRanking {
                        if line.contains("？") || line.contains("?") {
                            lineScore *= (1.0 - lineQuestionPenalty)
                        }
                        if lineMatchedWeight > 0 {
                            let cov = lineMatchedWeight / totalQueryWeight
                            if cov > 0.35 { lineScore *= (1.0 - lineEchoPenalty * cov) }
                        }
                    }
                    var roleContentLine = false
                    if compactRanking, lineScore <= 0, let role = roleQuery,
                       role.attention.subjectWeight + role.attention.actionWeight
                        + role.attention.objectWeight + role.attention.conditionWeight > 0 {
                        roleContentLine = (!role.actions.isEmpty
                            && roleWordsIn(line, variants: role.actionVariants))
                            || (!role.objects.isEmpty
                                && roleWordsIn(line, variants: role.objectVariants))
                            || (!role.conditions.isEmpty
                                && roleWordsIn(line, variants: role.conditionVariants))
                    }
                    let evaluateRole = compactRanking ? (lineScore > 0 || roleContentLine) : (lineScore > 0)
                    if let role = roleQuery, evaluateRole {
                        let baseScore = lineScore
                        let lineNS = line as NSString
                        let mr = roleLinePrefixRegex.firstMatch(in: line, range: NSRange(location: 0, length: lineNS.length))
                        let lineRole: String? = mr.flatMap { m in
                            m.numberOfRanges > 1 ? lineNS.substring(with: m.range(at: 1)).lowercased() : nil
                        }
                        let sHit: Bool
                        if role.hasSubject && !role.subjectRoles.isEmpty {
                            let roleMatch = lineRole.map { role.subjectRoles.contains($0) } ?? true
                            // 有显式说话人标记时，正文提到别名不能覆盖发言人不一致；紧凑档收紧这一点。
                            let aliasHit = !compactRanking && role.aliases.contains { line.contains($0) }
                            // 紧凑档问句已点名主体时，另一方说「你…」不能算主体对齐；
                            // 双方对话里「你」几乎出现在每一行，会造成大量假阳性角色匹配。
                            let attentionOn = role.attention.subjectWeight + role.attention.actionWeight
                                + role.attention.objectWeight + role.attention.conditionWeight > 0
                            let youHit = (!compactRanking || !attentionOn)
                                && (lineRole.map { !role.subjectRoles.contains($0) && line.contains("你") } ?? false)
                            sHit = roleMatch || aliasHit || youHit
                        } else {
                            sHit = true
                        }
                        var lineAct = role.genericActivity ? roleLineHasAction(line) : false
                        var aHit = !role.actions.isEmpty
                            && (roleWordsIn(line, variants: role.actionVariants) || lineAct)
                        let implicitInfo = (compactRanking && role.attention.objectUnknown)
                            ? roleImplicitObjectInfo(in: line, role: role) : nil
                        if let implicitInfo, implicitInfo.action {
                            aHit = true
                            lineAct = true
                        }
                        let objectActive = !role.objects.isEmpty || role.attention.objectUnknown
                        let oHit: Bool
                        if role.attention.objectUnknown {
                            oHit = implicitInfo?.object ?? false
                        } else {
                            oHit = !role.objects.isEmpty
                                && (roleWordsIn(line, variants: role.objectVariants)
                                    || (role.genericActivity && lineAct
                                        && role.objects.contains { roleGenericObjects.contains($0) }))
                        }
                        let conditionActive = !role.condKinds.isEmpty || !role.conditions.isEmpty
                        let cHit = conditionActive && roleConditionMatch(
                            line, role: role, docDateTokens: docs[docIndex].dateTokens,
                            compact: compactRanking)
                        var totalWeight = 0.0
                        var matchedWeight = 0.0
                        var contentHits = 0
                        if role.hasSubject {
                            totalWeight += 1.0
                            if sHit { matchedWeight += 1.0 }
                        }
                        if !role.actions.isEmpty {
                            totalWeight += 1.0
                            if aHit { matchedWeight += 1.0; contentHits += 1 }
                        }
                        if objectActive {
                            totalWeight += 1.0
                            if oHit { matchedWeight += 1.0; contentHits += 1 }
                        }
                        if conditionActive {
                            totalWeight += 1.0
                            if cHit { matchedWeight += 1.0; contentHits += 1 }
                        }
                        let coverage = totalWeight > 0 ? matchedWeight / totalWeight : 0.0
                        var attBalance = 0.0
                        if compactRanking {
                            let att = role.attention
                            let focusPenalty = 0.85
                            let sPen = att.focus == "subject" ? focusPenalty : 0.0
                            let aPen = att.focus == "action" ? focusPenalty : 0.0
                            let oPen = (att.focus == "object" && att.objectUnknown) ? focusPenalty : 0.0
                            var attSum = 0.0
                            var attTotal = 0.0
                            if role.hasSubject {
                                attTotal += att.subjectWeight
                                attSum += sHit ? att.subjectWeight : -sPen * att.subjectWeight
                            }
                            if !role.actions.isEmpty {
                                attTotal += att.actionWeight
                                attSum += aHit ? att.actionWeight : -aPen * att.actionWeight
                            }
                            if objectActive {
                                attTotal += att.objectWeight
                                attSum += oHit ? att.objectWeight : -oPen * att.objectWeight
                            }
                            if conditionActive {
                                attTotal += att.conditionWeight
                                attSum += cHit ? att.conditionWeight : 0.0
                            }
                            let hasContentSlots = !role.actions.isEmpty || objectActive || conditionActive
                            let contentMatched = (!role.actions.isEmpty && aHit)
                                || (objectActive && oHit)
                                || (conditionActive && cHit)
                            if hasContentSlots && contentMatched && attTotal > 0 {
                                attBalance = max(0.0, min(1.0, attSum / attTotal))
                            }
                        }
                        roleInfos.append(RoleLineInfo(baseScore: baseScore, coverage: coverage,
                                                      attention: attBalance,
                                                      subjectAligned: sHit, contentHits: contentHits,
                                                      totalWeight: totalWeight))
                        if compactRanking {
                            let alignedBoost = sHit && contentHits >= roleMinContent && totalWeight > 0
                            let attActive = role.attention.subjectWeight + role.attention.actionWeight
                                + role.attention.objectWeight + role.attention.conditionWeight > 0
                            if !attActive {
                                if alignedBoost {
                                    lineScore = baseScore * (1.0 + roleLineMultiplier * coverage)
                                } else if !sHit {
                                    lineScore = baseScore * roleMisalignedLineFactor
                                }
                            } else {
                                let attDelta = roleLineAttentionScale * maxWeight * attBalance
                                if alignedBoost {
                                    lineScore = baseScore * (1.0 + roleLineMultiplier * max(0.0, attBalance)) + attDelta
                                } else if !sHit {
                                    lineScore = baseScore * roleMisalignedLineFactor + attDelta
                                } else {
                                    lineScore = baseScore + attDelta
                                }
                                if lineScore < 0 { lineScore = 0 }
                            }
                        } else if sHit && contentHits >= roleMinContent && totalWeight > 0 {
                            lineScore = baseScore * (1.0 + roleLineMultiplier * coverage)
                        } else if !sHit {
                            lineScore = baseScore * roleMisalignedLineFactor
                        }
                    }
                    if lineScore > localBest { localBest = lineScore }
                }
                if let role = roleQuery, !roleInfos.isEmpty {
                    _ = role
                    for info in roleInfos where info.subjectAligned
                        && info.contentHits >= roleMinContent && info.totalWeight > 0 {
                        if info.coverage > roleBestCoverage { roleBestCoverage = info.coverage }
                        if info.attention > roleBestAttention { roleBestAttention = info.attention }
                    }
                }
                if compactRanking, let role = roleQuery, !docs[docIndex].slots.isEmpty {
                    for slot in docs[docIndex].slots {
                        let info = roleSlotAlignment(slot, role: role,
                                                     docDateTokens: docs[docIndex].dateTokens,
                                                     compact: true)
                        if info.subjectAligned && info.contentHits >= roleMinContent && info.totalWeight > 0 {
                            if info.coverage > roleBestCoverage { roleBestCoverage = info.coverage }
                            if info.attention > roleBestAttention { roleBestAttention = info.attention }
                        }
                    }
                }
            }
            var score = (1.0 - localBlend) * global + localBlend * localBest
            var docRoleAttention = 0.0
            if let role = roleQuery {
                _ = role
                if compactRanking {
                    let attActive = role.attention.subjectWeight + role.attention.actionWeight
                        + role.attention.objectWeight + role.attention.conditionWeight > 0
                    if !attActive {
                        docRoleAttention = roleBestCoverage
                        if roleBestCoverage > 0 {
                            score += roleSummaryBonus * maxWeight * roleBestCoverage
                        }
                        score *= roleSummaryFactorBase + (1.0 - roleSummaryFactorBase) * roleBestCoverage
                    } else {
                        let bestAtt = max(0.0, roleBestAttention == -Double.greatestFiniteMagnitude ? 0.0 : roleBestAttention)
                        docRoleAttention = bestAtt
                        if bestAtt > 0 {
                            score += roleSummaryBonus * maxWeight * bestAtt
                        }
                        score *= roleSummaryFactorBase + (1.0 - roleSummaryFactorBase) * bestAtt
                    }
                } else {
                    docRoleAttention = roleBestCoverage
                    if roleBestCoverage > 0 {
                        score += roleSummaryBonus * maxWeight * roleBestCoverage
                    }
                    score *= roleSummaryFactorBase + (1.0 - roleSummaryFactorBase) * roleBestCoverage
                }
            }
            var hasTimeBonus = false
            if asksTime {
                let ns = docs[docIndex].rawText as NSString
                if summaryTimeExpression.firstMatch(in: docs[docIndex].rawText,
                                                    range: NSRange(location: 0, length: ns.length)) != nil {
                    score += timeBonus * maxWeight
                    hasTimeBonus = true
                }
            }
            if asksWhy && whyBonus > 0 {
                let ns = docs[docIndex].rawText as NSString
                if rerankWhyPattern.firstMatch(in: docs[docIndex].rawText,
                                               range: NSRange(location: 0, length: ns.length)) != nil {
                    score += whyBonus * maxWeight
                }
            }
            if compactRanking {
                let raw = docs[docIndex].rawText
                let rawNS = raw as NSString
                let rawRange = NSRange(location: 0, length: rawNS.length)
                if let role = roleQuery, roleHasSpecificDateCondition(role),
                   roleDateConditionMatches(role, dateTokens: docs[docIndex].dateTokens) {
                    score += 0.6 * maxWeight
                }
                if asksPlace, rolePlaceQuestionRegexCompact.firstMatch(in: raw, range: rawRange) != nil {
                    score += answerTypeBonus * maxWeight
                }
                if asksNum, compactNumberPattern.firstMatch(in: raw, range: rawRange) != nil {
                    score += answerTypeBonus * maxWeight
                }
                if asksYesNo, compactYesNoPattern.firstMatch(in: raw, range: rawRange) != nil {
                    score += answerTypeBonus * maxWeight
                }
                if asksWhich, rerankQuotePattern.firstMatch(in: raw, range: rawRange) != nil {
                    score += answerTypeBonus * maxWeight
                }
            }
            if componentBonus > 0 {
                score += componentBonus * componentCovered[docIndex]
                    + 0.5 * componentBonus * componentAdjacency[docIndex]
            }
            if compactRanking, !bestLineRawText.isEmpty {
                let bestLineNS = bestLineRawText as NSString
                let lr = NSRange(location: 0, length: bestLineNS.length)
                var lineTypeHit = false
                if asksTime, summaryTimeExpression.firstMatch(in: bestLineRawText, range: lr) != nil { lineTypeHit = true }
                if asksPlace, rolePlaceQuestionRegexCompact.firstMatch(in: bestLineRawText, range: lr) != nil { lineTypeHit = true }
                if asksNum, compactNumberPattern.firstMatch(in: bestLineRawText, range: lr) != nil { lineTypeHit = true }
                if asksYesNo, compactYesNoPattern.firstMatch(in: bestLineRawText, range: lr) != nil { lineTypeHit = true }
                if asksWhy, rerankWhyPattern.firstMatch(in: bestLineRawText, range: lr) != nil { lineTypeHit = true }
                if asksWhich, rerankQuotePattern.firstMatch(in: bestLineRawText, range: lr) != nil { lineTypeHit = true }
                if lineTypeHit { score += answerTypeBonus * maxWeight }
            }
            hits[docIndex] = RerankHit(score: score, hasBaseHit: hasBaseMatch[docIndex],
                                       hasTimeBonus: hasTimeBonus,
                                       expansionMatchCount: expansionMatches[docIndex],
                                       roleAttention: docRoleAttention)
        }
        return hits
    }

    private static let addresseePatterns: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"(?:嘿|嗨|谢谢|恭喜|你好)[，,]?\s*([\u4e00-\u9fff]{2,4})(?=[！!，,。])"#),
        try! NSRegularExpression(pattern: #"([\u4e00-\u9fff]{2,4})[，,]\s*(?:你好|最近怎么样|好久不见)"#),
    ]
    private static let addresseeBadPrefixes = [
        "你", "我", "他", "她", "它", "太", "真", "好", "没", "别", "不", "这", "那",
        "推荐", "关心", "分享", "保重", "加油", "谢谢", "恭喜", "嘿", "嗨", "你的",
    ]

    /// 候选 episode 的说话人姓名：新行直接读已持久化的 `userName/assistantName`；
    /// 旧 fixture / 旧库没有名字字段时再从称呼语推断（仍要求至少 3 块，避免误认）。
    static func summarySpeakerNames(from summaries: [MemoryStore.Summary]) -> [String] {
        let explicit = summaries.flatMap { summary -> [String] in
            var out: [String] = []
            for name in [summary.userName, summary.assistantName] where !name.isEmpty && !MemorySummarizer.isGenericName(name) {
                if !out.contains(name) { out.append(name) }
            }
            return out
        }
        if !explicit.isEmpty { return Array(Set(explicit)).sorted() }
        guard summaries.count >= 3 else { return [] }
        var counts: [String: Int] = [:]
        for summary in summaries {
            let source = summary.rawEpisodeText
            let ns = source as NSString
            let range = NSRange(location: 0, length: ns.length)
            var found = Set<String>()
            for pattern in addresseePatterns {
                pattern.enumerateMatches(in: source, range: range) { match, _, _ in
                    guard let match, match.numberOfRanges > 1 else { return }
                    let token = ns.substring(with: match.range(at: 1))
                    guard !token.isEmpty,
                          !addresseeBadPrefixes.contains(where: { token.hasPrefix($0) }) else { return }
                    found.insert(token)
                }
            }
            for token in Array(found) {
                if found.contains(where: { $0 != token && $0.contains(token) }) {
                    found.remove(token)
                }
            }
            for token in found { counts[token, default: 0] += 1 }
        }
        let kept = counts.filter { $0.value >= 3 }
        var names = Set<String>()
        for (token, count) in kept {
            let coveredByLonger = kept.contains { other, otherCount in
                other != token && other.contains(token) && otherCount >= count
            }
            if !coveredByLonger { names.insert(token) }
        }
        return names.sorted()
    }

    /// 从候选摘要的称呼语里识别说话人姓名，返回这些姓名及其字/二元片段，
    /// 用于在摘要重排里降噪——姓名会在几乎每条摘要里重复出现。
    static func summarySpeakerTerms(from summaries: [MemoryStore.Summary]) -> Set<String> {
        let names = summarySpeakerNames(from: summaries)
        var terms = Set<String>()
        for name in names {
            let lower = name.lowercased()
            terms.insert(lower)
            let chars = Array(lower)
            for ch in chars { terms.insert(String(ch)) }
            if chars.count >= 2 {
                for i in 0..<(chars.count - 1) { terms.insert(String(chars[i...i + 1])) }
            }
        }
        return terms
    }


    // MARK: - Sentence role alignment (subject / action / object / condition)

    private struct RoleLexicon {
        let actions: Set<String>
        let objects: Set<String>
        let pairs: [(String, String)]
    }

    private struct RoleQuery {
        let actions: [String]
        let objects: [String]
        let conditions: [String]
        let actionVariants: [String]
        let objectVariants: [String]
        let conditionVariants: [String]
        let condKinds: Set<String>
        let subjectRoles: Set<String>
        let aliases: Set<String>
        let hasSubject: Bool
        let genericActivity: Bool
        let negQ: Bool
        let attention: QueryAttention
    }

    private struct QueryAttention {
        let focus: String
        let subjectWeight: Double
        let actionWeight: Double
        let objectWeight: Double
        let conditionWeight: Double
        let objectUnknown: Bool
    }

    private struct RoleLineInfo {
        let baseScore: Double
        let coverage: Double
        let attention: Double
        let subjectAligned: Bool
        let contentHits: Int
        let totalWeight: Double
    }

    private static let roleCuratedVerbsRaw = "搬进 搬到 搬回 搬到 离开 旅行 旅游 度假 露营 徒步 远足 爬山 参观 访问 游览 探索 体验 参加 参与 加入 报名 开始 继续 停止 尝试 考虑 决定 计划 打算 准备 愿意 喜欢 热爱 讨厌 害怕 担心 希望 期待 享受 度过 共度 花费 购买 出售 收集 收藏 拥有 持有 获得 得到 赢得 失去 丢失 捐赠 归还 收到 发送 撰写 阅读 观看 倾听 讨论 介绍 分享 提到 宣布 承认 否认 表达 表示 解释 描述 报告 学习 研究 调查 分析 发现 发明 创造 设计 建造 修理 装修 清洁 打扫 做饭 烹饪 烘焙 品尝 订购 练习 训练 锻炼 健身 跑步 散步 骑行 游泳 跳舞 唱歌 弹奏 演奏 绘画 拍照 拍摄 摄影 表演 演出 扮演 参赛 获胜 击败 打破 完成 实现 达成 成功 失败 通过 考试 毕业 入学 上学 工作 任职 从事 担任 辞职 退休 创业 创办 建立 成立 组织 举办 主持 领导 管理 负责 帮助 支持 赞助 捐款 照顾 抚养 养育 收养 领养 怀孕 出生 长大 结婚 嫁给 离婚 分手 约会 恋爱 认识 遇见 遇到 交到 交朋友 联系 合作 吵架 争吵 和好 居住 生活 定居 移民 移居 回到 返回 到达 抵达 出发 前往 开车 驾驶 乘坐 换乘 等待 寻找 找到 打开 放置 携带 使用 利用 借助 依靠 选择 比较 对比 比作 区分 判断 认为 觉得 感觉 感到 感受 相信 信任 怀疑 记得 记住 忘记 想起 回忆 梦到 梦见 面对 经历 遭遇 遭受 克服 解决 处理 应对 缓解 减轻 改善 改进 提高 提升 增强 增进 促进 推动 改变 成为 变成 保持 维持 保护 保存 关注 注意 在意 关心 感激 感谢 欣赏 佩服 鼓励 激励 启发 影响 打动 感动 震撼 安慰 庆祝 祝贺 恭喜 祝福 邀请 接待 拜访 招待 陪伴 协助 带领 指导 建议 推荐 答应 拒绝 接受 同意 反对 要求 请求 允许 禁止 要求 询问 打听 回复 回答 告诉 聊天 谈话 对话 争论 抱怨 道歉 原谅 承诺 保证 决定 安排 负责 承担 享受 忍受 坚持 放弃 努力 争取 追求 探索 冒险 挑战 突破 发展 成长 进步 变化 搬家 装修 布置 装饰 整理 收拾 准备 计划 考虑 思考 想象 猜 猜测 估计 预测 担心 紧张 放松 休息 睡觉 醒来 起床 洗澡 刷牙 吃饭 喝 吃 尝 点 订 买 卖 送 借 还 借给 送给 写给 读给 讲给 展示 炫耀 展示 收藏 拥有 缺少 需要 使用 浪费 节省 赚 挣 花 存 支付 付款 付 收费 免费 提供 给予 带来 带走 拿走 拿来 带来 跑去 赶来 送去 寄去  过敏 象征 写作 寄给"
    private static let roleSingleVerbs: Set<Swift.Character> =
        Set(Array("丢买交住修倒借做关养写切卖去叠吃听唱喂喝回坐存学带帮开弹忘怕想戴打扔扫找拉拍拖拿挣搬擦收放教散晒来查比洗浇游滑烤烧煮爬爱玩画省看睡种穿等答给背脱花见记讲试说读赢走跑跳踢输送选逛钓问阅陪骑"))
    private static let roleTimeWords: [String] =
        "昨天 前天 明天 今天 昨晚 今晚 上周 上周末 下周 上个月 这个月 去年 今年 明年 最近 现在 以前 之前 之后 以后 小时候 童年 年轻时 周末 假期 暑假 寒假 生日 节日 婚礼 毕业后 离婚后 当时 那时 那时候 每天 每周 每晚 每周末 平时 经常 总是 总是 曾经 过去 将来 未来 不久 那天 有一次 第一次 最后一次".split(whereSeparator: { $0.isWhitespace }).map(String.init)
    private static let roleCompanionStrip: [String] = ["她的", "他的", "我的", "他们的", "她们的", "我们的", "自己的", "她的", "他", "她", "我", "你"]
    private static let roleQuestionWords: [String] = {
        let words = "什么时候 什么 哪些 哪个 哪里 哪儿 哪种 哪座 哪家 哪年 几号 哪天 哪一天 几月 多久 多长 多大 几个 几种 几次 几位 怎么样 怎么 如何 怎样 为什么 为何 是否 有没有 吗 呢 吧 的 了 是 在 和 跟 与 同 对 为 于 把 被 从 到 去 来 有 会 想 要 能 可以 可能 更 最 都 也 还 就 才 很 太 吗 呢 请 谁 哪 个 只 些 种 位 张 本 件 条 首 双 次 天 年 月 日 时 时候 期间 过程中".split(whereSeparator: { $0.isWhitespace }).map(String.init)
        return words.enumerated().sorted { lhs, rhs in
            if lhs.element.count != rhs.element.count { return lhs.element.count > rhs.element.count }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }()
    private static let roleFuncChars: Set<Swift.Character> = Set(Array("的了是在有和与及或就也还又都才很太最更不没别无会能可要想着过吗呢吧啊呀嘛么什哪谁咋怎这那此每个些种位张本部件条只首双对我你他她它咱们已曾刚正快慢好喜欢时候前后里外中间上下内早晚今昨明年月日天几半全整多大小看听说读写买吃喝玩穿戴洗做来去回开坐站走跑学教问答想给用拿放找送收借还花存挣睡起并把被让使掉完成为所以之其又再只"))
    private static let roleSafeObjectChars: Set<String> =
        Set("书 画 狗 猫 车 钱 花 歌 茶 饭 水 球 路 门 药 菜 鱼 船 山 树 灯 笔 伞 信 字 课 舞 梦 病 婚 礼 票 杯 鞋 帽 衣 床 桌 椅 窗 房".split(whereSeparator: { $0.isWhitespace }).map(String.init))
    private static let roleBadObjects: Set<String> =
        Set("什么 哪些 压力并 会 家 方式 假 时间 种 度 哪个 哪里 哪儿 哪个 时候 多久 多长 多大 几岁 多少 怎么 如何 怎样 为什么 为何 是否 有没有 可以 可能 应该 需要 自己 他们 她们 它们 我们 你们 他的 她的 它的 我的 你的 以及 或者 还是 但是 因为 所以 如果 虽然 而且 然后 之后 之前 以前 以后 下来 起来 出来 过来 回来 进来 上去 下去 出去 进去 一些 这些 那些 这样 那样 这么 那么 一个 一种 几个 几种".split(whereSeparator: { $0.isWhitespace }).map(String.init))
    private static let roleNounExceptions = ["爱好", "爱情", "可爱", "爱国", "爱人"]
    private static let roleExtraObjects = ["爱好", "写作", "感情", "身份", "状况", "情况"]
    private static let roleGenericObjects: Set<String> = Set(
        "活动 爱好 兴趣 事情 事 计划 经历 体验 工作 职业 生活 日常 安排 内容".split(separator: " ").map(String.init))
    private static let roleGenericQuestionPatterns = [
        "做什么", "做了什么", "做过什么", "干什么", "干了什么", "哪些活动", "什么活动",
        "哪些爱好", "什么爱好", "兴趣爱好", "哪些兴趣", "怎么过", "如何度过", "怎么度过",
        "哪些事情", "什么事", "发生了什么", "有什么计划", "哪些计划", "做什么工作",
        "什么工作", "哪些经历", "什么经历", "哪些项目", "什么项目", "哪些作品", "什么作品",
    ]
    private static let rolePlaceCues = [
        "哪里", "哪儿", "在哪", "什么地方", "去哪", "去的哪", "哪座", "哪个城市",
        "哪个国家", "哪家", "哪个地方",
    ]
    private static let roleDurationCues = ["多长", "多久", "多长时间", "几年", "几个月", "几天", "几小时", "几分钟"]
    private static let roleMannerCues = [
        "怎么", "如何", "怎样", "用什么", "用哪些", "靠什么", "通过什么", "哪种方式",
        "哪些方式", "什么方式", "什么方法", "哪些方法",
    ]
    private static let rolePurposeCues = ["为了", "以便", "用来", "来缓解", "来改善", "来增进", "来帮助"]
    private static let roleTimeQuestionCues = ["什么时候", "何时", "几号", "哪天", "哪一天", "几月", "哪年", "几点", "几周", "几个月"]
    private static let roleWhyQuestionCues = ["为什么", "为何", "原因"]
    private static let rolePlaceStopWords = [
        "之前", "之后", "以前", "以后", "的时候", "时", "去过", "去做", "玩了", "工作", "生活",
        "住", "学习", "旅行", "旅游", "参观", "访问", "参加", "做", "玩", "见", "买", "吃",
        "喝", "看", "聊", "说", "吗", "呢", "的", "了", "哪些", "什么", "哪个", "哪里", "哪儿",
        "城市", "国家", "地方", "活动", "过程中", "对话", "和", "与", "跟",
    ]
    private static let rolePlaceContinuations = [
        "之前", "之后", "以前", "以后", "去过", "工作", "生活", "住", "学习", "旅行", "旅游",
        "参观", "访问", "玩", "做", "吃", "看", "见", "买",
    ]
    private static let rolePlaceSkipSegments: Set<String> = Set([
        "这", "那", "这里", "那里", "哪", "哪里", "哪儿", "什么", "哪些", "哪个", "外面",
        "国外", "附近", "家", "里面", "赢得",
    ])
    private static let rolePlaceSkipStarts = ["赢得", "练习", "参加", "购买", "收集"]

    private static let roleEventTimeRegex = try! NSRegularExpression(
        pattern: #"([\u4e00-\u9fff]{1,8}?)(?:的时候|时)(?!候)"#)
    private static let roleTimeRelRegex = try! NSRegularExpression(
        pattern: #"([\u4e00-\u9fffA-Za-z0-9]{1,10}?)(之前|之后|以前|以后)"#)
    private static let roleDateRegexes: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"\d{4}年\d{1,2}月\d{1,2}[日号]"#),
        try! NSRegularExpression(pattern: #"\d{4}年\d{1,2}月"#),
        try! NSRegularExpression(pattern: #"\d{1,2}月\d{1,2}[日号]"#),
        try! NSRegularExpression(pattern: #"\d{4}年"#),
        try! NSRegularExpression(pattern: #"\d{1,2}月"#),
        try! NSRegularExpression(pattern: #"\d{1,2}[日号]"#),
        try! NSRegularExpression(pattern: #"[〇零○一二三四五六七八九十]{2,4}年[一二三四五六七八九十]{1,2}月[一二三四五六七八九十]{1,3}[日号]"#),
        try! NSRegularExpression(pattern: #"[〇零○一二三四五六七八九十]{2,4}年[一二三四五六七八九十]{1,2}月"#),
        try! NSRegularExpression(pattern: #"[一二三四五六七八九十]{1,2}月[一二三四五六七八九十]{1,3}[日号]"#),
        try! NSRegularExpression(pattern: #"[〇零○一二三四五六七八九十]{2,4}年"#),
        try! NSRegularExpression(pattern: #"[一二三四五六七八九十]{1,2}月"#),
        try! NSRegularExpression(pattern: #"[一二三四五六七八九十]{1,3}[日号]"#),
    ]
    private static let rolePlaceRegex = try! NSRegularExpression(
        pattern: #"(?:在|去|到|从|往|于|搬到|搬进|搬回|搬到|来到|回到)([\u4e00-\u9fffA-Za-z0-9·\.]{1,12}?)"#)
    private static let roleCompanionRegex = try! NSRegularExpression(
        pattern: #"(?:和|跟|与|同|陪)([\u4e00-\u9fff]{1,8}?)(?=一起|一同|一块|共度|度过|去|做|玩|住|生活|聊|谈|吃|看|旅行|旅游|露营|徒步|游泳|参加|的)"#)
    private static let roleCompanionNameRegex = try! NSRegularExpression(
        pattern: #"(?:和|跟|与|同)([\u4e00-\u9fff]{1,6}?)(?:一起|一同|一块|共度|度过|的对话|对话|去|做|玩|吃|看|聊|谈|生活|旅行|旅游|露营|徒步|游泳|参加)"#)
    private static let roleNegQueryRegex = try! NSRegularExpression(pattern: #"不|没|没有|未|从未|从没"#)
    private static let roleDurationNumberRegex = try! NSRegularExpression(
        pattern: #"^\d+(年|月|日|号)?$"#)
    private static let roleCleanSuffixRegex = try! NSRegularExpression(
        pattern: #"(?:会|想|要|能|可以|愿意|打算|准备|喜欢|都|也|还|就|才|很|太|最|更|可能|应该|需要|做|去|来|一起|一同|一块)+$"#)
    private static let roleCleanPrefixRegex = try! NSRegularExpression(
        pattern: #"^(?:在|去|到|从|往|于|和|跟|与|同|陪)+"#)
    private static let roleNonWordRegex = try! NSRegularExpression(
        pattern: #"[^\u3400-\u9fffA-Za-z0-9]+"#)

    private static let roleLineTimeRegex = try! NSRegularExpression(
        pattern: #"昨天|前天|今天|明天|昨晚|今晚|上周|上周末|下周|上个月|这个月|去年|今年|明年|最近|当时|那时|那天|有一次|第一次|最后一次|周末|几周前|几天前|两周前|一个月前|\d+\s*(?:年|个月|月|周|天|日|号|小时|分钟)|[一二三四五六七八九十两半]+(?:年|个月|月|周|天|日|号|小时|分钟)"#)
    private static let roleLineTimeRegexCompact = try! NSRegularExpression(
        pattern: #"昨天|前天|今天|明天|后天|昨晚|今晚|明晚|上周|上周末|下周|下下周|上个月|这个月|下个月|下下个月|下个星期|上周星期|去年|前年|今年|明年|后年|最近|当时|那时|那天|有一次|第一次|最后一次|周末|几周前|几天前|两周前|一个月前|\d+\s*(?:年|个月|月|周|天|日|号|小时|分钟)|[一二三四五六七八九十两半]+(?:年|个月|月|周|天|日|号|小时|分钟)"#)
    private static let rolePlaceQuestionRegex = try! NSRegularExpression(
        pattern: #"公园|城市|国家|店|馆|学校|公司|医院|餐厅|海滩|山|湖|海|街|州|镇|村|市|岛|瀑布|沙漠|寺|园|楼|机场|车站|酒店|咖啡|超市|广场|中心|教堂|农场|动物园|博物馆|酒吧|俱乐部|健身房|收容所|社区|办公室|公寓|房子|家乡|祖国|国外|那里|这里|哪儿|哪里"#)
    private static let rolePlaceQuestionRegexCompact = try! NSRegularExpression(
        pattern: #"公园|城市|国家|店|馆|学校|公司|医院|餐厅|海滩|山|湖|海|街|州|镇|村|市|岛|瀑布|沙漠|寺|园|楼|机场|车站|酒店|咖啡|超市|广场|中心|教堂|农场|动物园|博物馆|酒吧|俱乐部|健身房|收容所|社区|办公室|公寓|房子|家乡|祖国|国外|森林|树林|河边|湖边|营地|野外|山里|那里|这里|哪儿|哪里"#)
    private static let rolePlaceSentenceRegex = try! NSRegularExpression(
        pattern: #"(?:在|去|到|住在|来自|位于|搬到|搬去|访问|游览|参观|旅行|旅游)[^。！？\n]{0,12}(?:公园|城市|国家|店|馆|学校|公司|医院|餐厅|海滩|山|湖|海|街|州|镇|村|市|岛|瀑布|沙漠|寺|园|楼|机场|车站|酒店|咖啡|超市|广场|中心|教堂|农场|动物园|博物馆|酒吧|俱乐部|健身房|收容所|社区)|(?:在|去|到|住在|来自|位于|搬到|搬去)(?:那里|这里|哪儿|哪里|外面|国外|乡下|城里|市中心|附近)"#)
    private static let rolePlaceSentenceRegexCompact = try! NSRegularExpression(
        pattern: #"(?:在|去|到|住在|来自|位于|搬到|搬去|访问|游览|参观|旅行|旅游)[^。！？\n]{0,12}(?:公园|城市|国家|店|馆|学校|公司|医院|餐厅|海滩|山|湖|海|街|州|镇|村|市|岛|瀑布|沙漠|寺|园|楼|机场|车站|酒店|咖啡|超市|广场|中心|教堂|农场|动物园|博物馆|酒吧|俱乐部|健身房|收容所|社区|森林|树林|河边|湖边|营地|野外)|(?:在|去|到|住在|来自|位于|搬到|搬去)(?:那里|这里|哪儿|哪里|外面|国外|乡下|城里|市中心|附近)"#)
    private static let roleHowRegex = try! NSRegularExpression(
        pattern: #"通过|靠|用|尝试|坚持|练习|方法|方式|每天|每周|一步一步|慢慢|组织|使用|借助"#)
    private static let roleWhyRegex = try! NSRegularExpression(
        pattern: #"因为|由于|所以|因此|为了|导致|于是|原因是|这样|才能|之所以"#)
    private static let roleCompanionMatchRegex = try! NSRegularExpression(
        pattern: #"一起|一同|一块|和|跟|与|陪"#)
    private static let roleNegLineRegex = try! NSRegularExpression(pattern: #"不|没|未|别"#)
    private static let roleLinePrefixRegex = try! NSRegularExpression(pattern: #"^\s*\d+\s*([ua]):"#)

    private static let roleCuratedVerbs: [String] =
        roleCuratedVerbsRaw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    private static let roleMultiVerbs: Set<String> = {
        var set = Set(roleCuratedVerbs.filter { $0.count >= 2 })
        return set
    }()

    private static let roleConcreteMultiRaw = "上学 上课 主持 举办 义卖 义工 乘坐 书法 争取 争吵 争论 交到 交朋友 享受 介绍 从事 付款 付费 任职 体验 使用 依靠 促进 保存 保护 保持 保证 修剪 修理 借出 借助 借给 倾听 做功课 做饭 健身 允许 入学 关心 关注 养育 养花 养鱼 冒险 写下 写作 写作业 写给 冥想 冲浪 减轻 出发 出售 出生 击败 分享 分手 分析 划船 创业 创作 创办 创造 判断 利用 到达 刷牙 前往 剪发 加入 加薪 努力 募捐 化妆 区分 升职 协助 原谅 参与 参加 参观 参赛 反对 发展 发明 发现 发送 变化 变成 吃素 吃饭 合作 同意 否认 听歌 听音乐 启发 吵架 告诉 和好 品尝 唱歌 喂养 喝咖啡 喝茶 回到 回复 回忆 回答 园艺 在意 坚持 增强 增进 复习 嫁给 存钱 学习 安慰 安排 完成 定居 实现 宣布 家教 对比 对话 寻找 居住 展示 工作 布置 带来 带走 带领 帮助 庆祝 度假 建立 建议 建造 开车 弹奏 弹琴 归还 录像 录用 录音 影响 徒步 忍受 志愿 怀孕 怀念 恋爱 恭喜 感动 慈善 慰问 成为 成立 成长 手工 手工艺 打动 打听 打开 打扫 打扮 打游戏 打破 打篮球 打网球 扮演 找到 承担 承认 承诺 投资 抚养 报名 报告 抱怨 抵达 担任 拉伸 拍摄 拍照 拒绝 招待 拜访 拿来 拿走 指导 按摩 挑战 捐款 捐赠 换乘 排演 排练 探望 探索 探访 接受 接待 推动 推荐 描述 提供 提到 提升 提高 插花 搬到 搬回 搬家 搬运 搬进 搭帐篷 携带 摄影 播客 撰写 攀岩 支付 支持 收养 收到 收拾 收礼 收藏 收费 收集 改变 改善 改进 放弃 放置 救助 救援 教课 散步 整理 旅游 旅行 日记 服务 木工 木雕 构思 染发 比作 比赛 比较 毕业 泡澡 注意 洗澡 浇水 浪费 涂鸦 清洁 游泳 游览 滑冰 滑雪 漂流 演出 演奏 演讲 潜水 激励 点餐 烘烤 烘焙 烤制 烤棉花糖 烧烤 烹饪 照顾 照顾宠物 爬山 玩游戏 理发 理财 瑜伽 生活 生火 申报 申请 画画 直播 省钱 看书 看电影 睡觉 研究 社区服务 祝福 祝贺 禁止 离婚 离开 种植 移居 移民 穿衣 突破 等待 答应 答题 筹款 管理 约会 纪念 练习 组织 结婚 绘画 给予 维持 缓解 编织 缝纫 考试 聊天 联系 节省 花钱 获胜 表演 表示 表达 装修 装饰 要求 观星 观看 观鸟 解释 解雇 订购 认识 讨论 训练 记下 记录 记账 讲座 讲给 讲课 设计 访问 询问 请求 读书 读给 调动 调查 谈话 负责 购买 购物 赚钱 赞助 起床 跑步 跳舞 踢足球 转账 辅导 辞职 达成 运动 返回 进步 远足 追求 退休 送礼 送给 选择 通过 逛街 遇到 遇见 道歉 遛狗 邀请 野餐 钓鱼 锻炼 长大 阅读 陪伴 陶器 陶艺 雇佣 震撼 露营 面试 预习 领养 领导 驾驶 骑行 骑车 骑马 鼓励"
    private static let roleConcreteMulti: Set<String> =
        Set(roleConcreteMultiRaw.split(whereSeparator: { $0.isWhitespace }).map(String.init))
    private static let roleConcreteSingle: Set<Swift.Character> =
        Set(Array("丢举买交住修倒借做养写切刻剪割卖去叠叫吃听哭唱喂喊喝回坐塑存学带帮开弹忘念怕想戴打扔扫找抄抱拉拍拖拾拿挣捡推提搬擦收放教数来染查洗浇涂游滑烤烧煮爬爱玩画省看睡种穿立站笑等答算织给缝背脱花见记讲试说读赢走趴跑跳踢踩蹲躺输还送选逛钓问陪骑"))
    private static let roleSingleCtxBefore: Set<Swift.Character> =
        Set(Array("不没别想会能要正在开始继续喜欢爱常经常每天昨天上周周末曾经一起再去又来还刚"))
    private static let roleSingleCtxAfter: Set<Swift.Character> =
        Set(Array("了过着完到起给在去来出下上开个些一两次遍这那自己朋友孩子书饭水歌画球车花狗猫家钱课事"))

    private static func roleRegexMatches(_ regex: NSRegularExpression, in text: String) -> [NSTextCheckingResult] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
    }

    private static func roleSlice(_ chars: [Swift.Character], _ start: Int, _ end: Int) -> String {
        let s = max(0, min(chars.count, start))
        let e = max(s, min(chars.count, end))
        return String(chars[s..<e])
    }

    private static func roleFindPositions(_ text: String, _ word: String) -> [Int] {
        guard !word.isEmpty else { return [] }
        let chars = Array(text)
        let needle = Array(word)
        guard needle.count <= chars.count else { return [] }
        var out: [Int] = []
        var i = 0
        while i + needle.count <= chars.count {
            if Array(chars[i..<(i + needle.count)]) == needle {
                out.append(i)
            }
            i += 1
        }
        return out
    }

    private static func roleLexicon(from lexicon: CausalLexicon) -> RoleLexicon {
        var actions = Set<String>()
        var objects = Set<String>()
        var pairs: [(String, String)] = []
        for edge in lexicon.edges {
            let a = edge.source.lowercased()
            let b = edge.target.lowercased()
            if edge.relation == "verb_object" || edge.relation == "verb_object_compound" {
                actions.insert(a)
                objects.insert(b)
                pairs.append((a, b))
            } else if edge.relation == "object_verb" {
                objects.insert(a)
                actions.insert(b)
                pairs.append((b, a))
            }
        }
        return RoleLexicon(actions: actions, objects: objects, pairs: pairs)
    }

    private static func roleVariants(for word: String, lexicon: CausalLexicon) -> [String] {
        let w = word.lowercased()
        var out = [w]
        if w.count >= 3 {
            let chars = Array(w)
            for i in 0..<(chars.count - 1) {
                let sub = String(chars[i...i + 1])
                if !out.contains(sub) { out.append(sub) }
            }
        }
        if w.count >= 4 {
            let chars = Array(w)
            for i in 0..<(chars.count - 2) {
                let sub = String(chars[i...i + 2])
                if !out.contains(sub) { out.append(sub) }
            }
        }
        let expanded = lexicon.semanticExpandedTerms(for: w, limit: 8, minimumWeight: 0.75,
                                                    hops: 2, decay: 0.6, minimumScore: 0.35)
        for item in expanded where !out.contains(item.term) { out.append(item.term) }
        return out
    }

    private static func roleVariantUnion(_ words: [String], lexicon: CausalLexicon) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for word in words {
            for variant in roleVariants(for: word, lexicon: lexicon) where seen.insert(variant).inserted {
                out.append(variant)
            }
        }
        return out
    }

    private static func roleWordsIn(_ text: String, variants: [String]) -> Bool {
        for variant in variants where !variant.isEmpty && text.contains(variant) { return true }
        return false
    }

    private static func roleLineHasAction(_ line: String) -> Bool {
        let low = line.lowercased()
        let chars = Array(low)
        if chars.count >= 2 {
            for n in 2...min(4, chars.count) {
                for i in 0...(chars.count - n) {
                    if roleConcreteMulti.contains(String(chars[i..<(i + n)])) { return true }
                }
            }
        }
        for i in 0..<chars.count {
            let ch = chars[i]
            if !roleConcreteSingle.contains(ch) { continue }
            if i > 0 && chars[i - 1] == ch { continue }
            var afterOK = false
            if i + 1 < chars.count {
                let after = chars[i + 1]
                afterOK = roleSingleCtxAfter.contains(after) || "得了过着".contains(after)
            }
            if afterOK { return true }
            if i > 0 && roleSingleCtxBefore.contains(chars[i - 1]) { return true }
            if i >= 1 && "想会能要不没别".contains(chars[i - 1]) { return true }
        }
        return false
    }

    private static let roleSpecificDateRegex = try! NSRegularExpression(
        pattern: #"(?:\d{1,4}\s*年|\d{1,2}\s*月|\d{1,2}\s*[日号]|[一二三四五六七八九十]{1,3}(?:年|月|[日号]))"#)

    private static func roleHasSpecificDateCondition(_ role: RoleQuery) -> Bool {
        for c in role.conditions {
            if c.contains("前") || c.contains("后") || c.contains("最近") || c.contains("现在") { continue }
            let ns = c as NSString
            if roleSpecificDateRegex.firstMatch(in: c, range: NSRange(location: 0, length: ns.length)) != nil {
                return true
            }
        }
        return false
    }

    private static func roleDateConditionMatches(_ role: RoleQuery, dateTokens: Set<String>) -> Bool {
        guard !dateTokens.isEmpty else { return false }
        let ns = roleSpecificDateRegex
        for raw in role.conditions {
            if raw.contains("前") || raw.contains("后") || raw.contains("最近") || raw.contains("现在") { continue }
            let c = raw.replacingOccurrences(of: " ", with: "")
            guard !c.isEmpty else { continue }
            let cns = c as NSString
            guard ns.firstMatch(in: c, range: NSRange(location: 0, length: cns.length)) != nil else { continue }
            for t in dateTokens {
                if t == c || t.hasPrefix(c) { return true }
            }
            let parts = roleRegexMatches(ns, in: c).map { cns.substring(with: $0.range) }
            if !parts.isEmpty && parts.allSatisfy({ part in
                dateTokens.contains { $0.hasPrefix(part) || $0 == part }
            }) { return true }
        }
        return false
    }

    private static func roleConditionMatch(_ line: String, role: RoleQuery,
                                           docDateTokens: Set<String> = [],
                                           compact: Bool = false) -> Bool {
        if compact && roleHasSpecificDateCondition(role) {
            if roleDateConditionMatches(role, dateTokens: docDateTokens) { return true }
            let ns = roleSpecificDateRegex
            for raw in role.conditions {
                if raw.contains("前") || raw.contains("后") || raw.contains("最近") || raw.contains("现在") { continue }
                let c = raw.replacingOccurrences(of: " ", with: "")
                guard !c.isEmpty else { continue }
                let cns = c as NSString
                guard ns.firstMatch(in: c, range: NSRange(location: 0, length: cns.length)) != nil else { continue }
                if line.contains(c) { return true }
            }
            return false
        }
        if !role.conditions.isEmpty && roleWordsIn(line, variants: role.conditionVariants) { return true }
        let kinds = role.condKinds
        let timeKinds: Set<String> = compact
            ? ["time_q", "time", "time_event", "time_rel", "duration"]
            : ["time_q", "time", "time_event", "time_rel"]
        let timeRegex = compact ? roleLineTimeRegexCompact : roleLineTimeRegex
        if !kinds.isDisjoint(with: timeKinds),
           !roleRegexMatches(timeRegex, in: line).isEmpty { return true }
        let placeQuestionRegex = compact ? rolePlaceQuestionRegexCompact : rolePlaceQuestionRegex
        let placeSentenceRegex = compact ? rolePlaceSentenceRegexCompact : rolePlaceSentenceRegex
        if !kinds.isDisjoint(with: ["place_q", "place"]),
           (!roleRegexMatches(placeQuestionRegex, in: line).isEmpty
            || !roleRegexMatches(placeSentenceRegex, in: line).isEmpty) { return true }
        if kinds.contains("manner"), !roleRegexMatches(roleHowRegex, in: line).isEmpty { return true }
        if kinds.contains("why_q"),
           (!roleRegexMatches(roleWhyRegex, in: line).isEmpty
            || !roleRegexMatches(roleHowRegex, in: line).isEmpty) { return true }
        if kinds.contains("duration"), !roleRegexMatches(roleDurationNumberRegex, in: line).isEmpty { return true }
        if kinds.contains("companion"), !roleRegexMatches(roleCompanionMatchRegex, in: line).isEmpty { return true }
        if kinds.contains("purpose"),
           (!roleRegexMatches(roleWhyRegex, in: line).isEmpty
            || !roleRegexMatches(roleHowRegex, in: line).isEmpty) { return true }
        if role.negQ, !roleRegexMatches(roleNegLineRegex, in: line).isEmpty { return true }
        return false
    }

    private static func roleSlotAlignment(_ slot: MemorySentenceSlot, role: RoleQuery,
                                          docDateTokens: Set<String>,
                                          compact: Bool) -> RoleLineInfo {
        let low = slot.text.lowercased()
        let actionLow = slot.action.lowercased()
        let objectLow = slot.object.lowercased()
        let speakerLow = slot.speaker.lowercased()
        let subjectLow = slot.subject.lowercased()
        let sHit: Bool
        if role.hasSubject && !role.subjectRoles.isEmpty {
            let sideRole = slot.side.lowercased()
            let roleMatch = role.subjectRoles.contains(sideRole)
            let aliasHit = role.aliases.contains { alias in
                !alias.isEmpty && (alias == speakerLow || alias == subjectLow
                    || speakerLow.contains(alias) || subjectLow.contains(alias))
            }
            sHit = roleMatch || aliasHit
        } else {
            sHit = true
        }
        let lineAct = role.genericActivity ? roleLineHasAction(slot.text) : false
        var aHit = !role.actions.isEmpty
            && (roleWordsIn(actionLow, variants: role.actionVariants)
                || roleWordsIn(low, variants: role.actionVariants) || lineAct)
        let implicitInfo = (compact && role.attention.objectUnknown)
            ? roleImplicitObjectInfo(in: low, role: role) : nil
        if let implicitInfo, implicitInfo.action { aHit = true }
        let objectActive = !role.objects.isEmpty || role.attention.objectUnknown
        let oHit: Bool
        if role.attention.objectUnknown {
            oHit = implicitInfo?.object ?? false
        } else {
            oHit = !role.objects.isEmpty
                && (roleWordsIn(objectLow, variants: role.objectVariants)
                    || roleWordsIn(low, variants: role.objectVariants)
                    || (role.genericActivity && lineAct
                        && role.objects.contains { roleGenericObjects.contains($0) }))
        }
        let conditionActive = !role.condKinds.isEmpty || !role.conditions.isEmpty
        let conditionText = slot.condition.isEmpty ? low : slot.condition.lowercased() + " " + low
        let cHit = conditionActive && roleConditionMatch(conditionText, role: role,
                                                          docDateTokens: docDateTokens,
                                                          compact: compact)
        var totalWeight = 0.0
        var matchedWeight = 0.0
        var contentHits = 0
        if role.hasSubject {
            totalWeight += 1.0
            if sHit { matchedWeight += 1.0 }
        }
        if !role.actions.isEmpty {
            totalWeight += 1.0
            if aHit { matchedWeight += 1.0; contentHits += 1 }
        }
        if objectActive {
            totalWeight += 1.0
            if oHit { matchedWeight += 1.0; contentHits += 1 }
        }
        if conditionActive {
            totalWeight += 1.0
            if cHit { matchedWeight += 1.0; contentHits += 1 }
        }
        let coverage = totalWeight > 0 ? matchedWeight / totalWeight : 0.0
        var attBalance = 0.0
        let att = role.attention
        let focusPenalty = 0.85
        let sPen = att.focus == "subject" ? focusPenalty : 0.0
        let aPen = att.focus == "action" ? focusPenalty : 0.0
        let oPen = (att.focus == "object" && att.objectUnknown) ? focusPenalty : 0.0
        var attSum = 0.0
        var attTotal = 0.0
        if role.hasSubject {
            attTotal += att.subjectWeight
            attSum += sHit ? att.subjectWeight : -sPen * att.subjectWeight
        }
        if !role.actions.isEmpty {
            attTotal += att.actionWeight
            attSum += aHit ? att.actionWeight : -aPen * att.actionWeight
        }
        if objectActive {
            attTotal += att.objectWeight
            attSum += oHit ? att.objectWeight : -oPen * att.objectWeight
        }
        if conditionActive {
            attTotal += att.conditionWeight
            attSum += cHit ? att.conditionWeight : 0.0
        }
        let hasContentSlots = !role.actions.isEmpty || objectActive || conditionActive
        let contentMatched = (!role.actions.isEmpty && aHit)
            || (objectActive && oHit)
            || (conditionActive && cHit)
        if hasContentSlots && contentMatched && attTotal > 0 {
            attBalance = max(0.0, min(1.0, attSum / attTotal))
        }
        return RoleLineInfo(baseScore: 0, coverage: coverage, attention: attBalance,
                            subjectAligned: sHit, contentHits: contentHits, totalWeight: totalWeight)
    }

    private static func buildQueryAttention(query: String, objects: [String], actions: [String],
                                            condKinds: Set<String>, hasSubject: Bool,
                                            genericActivity: Bool) -> QueryAttention {
        let q = query.lowercased()
        let decay = 0.55
        let conditionKinds: Set<String> = [
            "time_q", "time", "time_event", "time_rel", "duration",
            "place_q", "place", "companion", "manner", "why_q", "purpose",
        ]
        let companionWh = ["和谁", "跟谁", "与谁", "同谁"].contains { q.contains($0) }
        let conditionFocus = !condKinds.isDisjoint(with: conditionKinds) || companionWh
        let objectWhCues = [
            "什么", "哪些", "哪个", "哪种", "哪类", "哪部", "哪本", "哪首", "哪支",
            "哪张", "哪件", "哪条", "哪只", "哪场", "哪次", "谁",
        ]
        var whScan = q
        let stripCues = [
            "什么时候", "什么地方", "为什么", "怎么样", "怎样", "怎么", "如何",
            "哪里", "哪儿", "在哪", "多久", "多长时间", "多少", "几个", "几次",
            "几位", "几岁", "多大", "多长", "几年", "几个月", "哪座", "哪家",
            "哪年", "哪一天", "哪天", "几号", "几月", "什么方式", "什么方法",
            "哪些方式", "哪些方法", "哪种方式", "什么样子", "什么样",
        ]
        for cue in stripCues { whScan = whScan.replacingOccurrences(of: cue, with: " ") }
        let objectWh = objectWhCues.contains { whScan.contains($0) }
        let focus: String
        if conditionFocus { focus = "condition" }
        else if objectWh { focus = "object" }
        else if !objects.isEmpty { focus = "object" }
        else if !actions.isEmpty { focus = "action" }
        else if hasSubject { focus = "subject" }
        else { focus = "general" }
        if genericActivity && objects.isEmpty {
            return QueryAttention(focus: "general", subjectWeight: 0.0, actionWeight: 0.0,
                                  objectWeight: 0.0, conditionWeight: 0.0, objectUnknown: false)
        }
        let order: [String]
        switch focus {
        case "condition": order = ["condition", "action", "subject", "object"]
        case "object": order = ["object", "action", "subject", "condition"]
        case "action": order = ["action", "object", "subject", "condition"]
        case "subject": order = ["subject", "action", "object", "condition"]
        default: order = ["action", "object", "subject", "condition"]
        }
        var weights: [String: Double] = [:]
        for (rank, slot) in order.enumerated() { weights[slot] = pow(decay, Double(rank)) }
        let objectUnknown = focus == "object" && objectWh && objects.isEmpty && !actions.isEmpty
            && !genericActivity
        return QueryAttention(focus: focus,
                              subjectWeight: weights["subject"] ?? 0.0,
                              actionWeight: weights["action"] ?? 0.0,
                              objectWeight: weights["object"] ?? 0.0,
                              conditionWeight: weights["condition"] ?? 0.0,
                              objectUnknown: objectUnknown)
    }

    private static let roleObjectFillerPrefixes: [String] = [
        "出去了", "下去", "出来", "进去", "起来", "一下", "一些", "一点", "点儿",
        "关于", "有关", "相关", "这个", "那个", "一个", "一种", "些",
        "了", "着", "过", "到", "出", "完", "好", "得", "地", "的",
    ]
    private static let roleObjectGenericExact: Set<String> = Set([
        "一下", "一些", "一点", "起来", "下去", "出来", "进去", "很多", "不少", "更多",
        "事情", "东西", "方面", "领域", "内容", "问题", "工作", "生活", "计划", "经历",
        "体验", "活动", "爱好", "兴趣", "这个", "那个", "什么", "哪些",
    ])
    private static let roleObjectStopChars: Set<Swift.Character> = Set(Array(
        "的了是在有和与及或就也还又都才很太最更不没别无会能可要着想为把被从到向给对将让使关以而但却并且或者以及这那此每各些种个位件条只首双次天年月日时时候里外中上下前后左右"))

    private static func roleStripLeadingObjectFillers(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = true
        while changed {
            changed = false
            for f in roleObjectFillerPrefixes where !f.isEmpty && t.hasPrefix(f) {
                t.removeFirst(f.count)
                changed = true
                break
            }
        }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "，,。.？?！!、：:—… "))
    }

    private static func roleHasInformativeObject(_ raw: String, actions: [String]) -> Bool {
        let t = roleStripLeadingObjectFillers(raw)
        guard t.count >= 2 else { return false }
        if roleObjectGenericExact.contains(t) { return false }
        for a in actions where t == a || t == a + a { return false }
        var informative = 0
        for ch in t {
            if ch.isWhitespace || roleObjectStopChars.contains(ch) { continue }
            if ch.isLetter || ch.isNumber { informative += 1 }
        }
        return informative >= 2
    }

    private static func roleImplicitObjectInfo(in text: String, role: RoleQuery) -> (action: Bool, object: Bool) {
        let chars = Array(text.lowercased())
        var actionHit = false
        var objectHit = false
        var candidates: [String] = []
        for a in role.actions + role.actionVariants where !a.isEmpty && !candidates.contains(a) {
            candidates.append(a)
        }
        for action in candidates.sorted(by: { $0.count > $1.count }) {
            let needle = Array(action)
            guard !needle.isEmpty, needle.count <= chars.count else { continue }
            var i = 0
            while i + needle.count <= chars.count {
                if Array(chars[i..<(i + needle.count)]) == needle {
                    actionHit = true
                    let end = i + needle.count
                    var p = end
                    while p < chars.count {
                        let ch = chars[p]
                        if "，,。.！!？?；;：:—…\n\r\t\"“”‘’".contains(ch) { break }
                        p += 1
                    }
                    let raw = String(chars[end..<p]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if roleHasInformativeObject(raw, actions: role.actions) { objectHit = true }
                    // 汉语介词把宾语放在动词前：「对爬行动物过敏」「把书包放下」。
                    // 只看动作后的文本会漏掉这类宾语，误判成空客体。
                    var clauseStart = i
                    while clauseStart > 0 {
                        let ch = chars[clauseStart - 1]
                        if "，,。.！!？?；;：:—…\n\r\t".contains(ch) { break }
                        clauseStart -= 1
                    }
                    if clauseStart < i {
                        let preChars = Array(chars[clauseStart..<i])
                        var bestStart = -1
                        var bestLen = 0
                        for prep in ["对于", "关于", "针对", "对", "把", "将"] {
                            let needlePrep = Array(prep)
                            guard !needlePrep.isEmpty, needlePrep.count <= preChars.count else { continue }
                            var pos = preChars.count - needlePrep.count
                            while pos >= 0 {
                                if Array(preChars[pos..<(pos + needlePrep.count)]) == needlePrep {
                                    if pos > bestStart { bestStart = pos; bestLen = needlePrep.count }
                                    break
                                }
                                pos -= 1
                            }
                        }
                        if bestStart >= 0, bestStart + bestLen <= preChars.count {
                            let objRaw = String(preChars[(bestStart + bestLen)...])
                            if roleHasInformativeObject(objRaw, actions: role.actions) { objectHit = true }
                        }
                    }
                    i += max(1, needle.count)
                } else {
                    i += 1
                }
            }
        }
        return (actionHit, objectHit)
    }

    private static func roleCleanCondition(_ raw: String) -> String {
        let trimSet = CharacterSet(charactersIn: "，,。.？?！!、 的在和与跟同把被从到为于")
        var t = normalizeChineseDateTokens(raw.trimmingCharacters(in: trimSet))
        for _ in 0..<3 {
            t = t.replacingOccurrences(of: #"(?:会|想|要|能|可以|愿意|打算|准备|喜欢|都|也|还|就|才|很|太|最|更|可能|应该|需要|做|去|来|一起|一同|一块)+$"#,
                                       with: "", options: .regularExpression)
            t = t.replacingOccurrences(of: #"^(?:在|去|到|从|往|于|和|跟|与|同|陪)+"#,
                                       with: "", options: .regularExpression)
        }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "的"))
    }

    private static func buildRoleQuery(query: String, speakerNames: [String],
                                       summaries: [MemoryStore.Summary],
                                       lexicon: CausalLexicon,
                                       compact: Bool = false) -> RoleQuery {
        let roleLex = roleLexicon(from: lexicon)
        let qn = normalizeChineseDateTokens(normalizeEnglishDateExpressions(query))
            .lowercased().filter { !$0.isWhitespace }
        let qChars = Array(qn)
        let namesL = speakerNames.map { $0.lowercased() }.filter { !$0.isEmpty }
        // name -> prefix role the person owns (appears more often in the other speaker's lines)
        var counts: [String: (u: Int, a: Int)] = [:]
        for name in namesL { counts[name] = (0, 0) }
        for summary in summaries {
            for line in summaryLines(summary.text) {
                let lineChars = Array(line)
                guard lineChars.count >= 2,
                      let m = roleLinePrefixRegex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)),
                      m.numberOfRanges > 1 else { continue }
                let ns = line as NSString
                let role = ns.substring(with: m.range(at: 1)).lowercased()
                for name in namesL {
                    let c = summaryCountOccurrences(of: name, in: line)
                    if c > 0 {
                        var pair = counts[name] ?? (0, 0)
                        if role == "u" { pair.u += c } else if role == "a" { pair.a += c }
                        counts[name] = pair
                    }
                }
            }
        }
        var nameRoles: [String: String] = [:]
        for name in namesL {
            let pair = counts[name] ?? (0, 0)
            if pair.a > pair.u { nameRoles[name] = "u" }
            else if pair.u > pair.a { nameRoles[name] = "a" }
        }
        var occ: [(Int, String)] = []
        for name in namesL {
            for pos in roleFindPositions(qn, name) { occ.append((pos, name)) }
        }
        occ.sort { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            return lhs.1 < rhs.1
        }
        var compNames = Set<String>()
        for match in roleRegexMatches(roleCompanionNameRegex, in: qn) {
            guard match.numberOfRanges > 1 else { continue }
            let seg = (qn as NSString).substring(with: match.range(at: 1))
            for name in namesL where seg.contains(name) { compNames.insert(name) }
        }
        for name in namesL {
            for pos in roleFindPositions(qn, name) {
                let pre = roleSlice(qChars, pos - 2, pos)
                let post = roleSlice(qChars, pos + name.count, pos + name.count + 4)
                let hasPre = ["与", "和", "跟", "同"].contains { pre.contains($0) }
                if hasPre && (post.contains("一起") || post.contains("对话") || post.contains("的对话") || post.contains("共度")) {
                    compNames.insert(name)
                }
            }
        }
        var subjectNames: [String] = []
        var otherNames: [String] = []
        for (pos, name) in occ {
            if subjectNames.contains(name) || otherNames.contains(name) { continue }
            let post = roleSlice(qChars, pos + name.count, pos + name.count + 10)
            let pre = roleSlice(qChars, pos - 3, pos)
            let rest = roleSlice(qChars, pos + name.count, qChars.count)
            let coJoinWords = ["都", "一起", "共同", "均"]
            let co = ["都", "一起", "共同", "均", "互相", "一块", "一同"].contains { post.contains($0) }
                || (pre.contains("和") && coJoinWords.contains { rest.contains($0) })
                || (post.contains("和") && coJoinWords.contains { rest.contains($0) })
            if compNames.contains(name) && !co {
                otherNames.append(name)
                continue
            }
            if subjectNames.isEmpty || co { subjectNames.append(name) }
            else { otherNames.append(name) }
        }
        var subjectRoles = Set<String>()
        for name in subjectNames {
            if let role = nameRoles[name] { subjectRoles.insert(role) }
        }
        var aliases = Set<String>(subjectNames)
        if !subjectRoles.isEmpty {
            for name in namesL where nameRoles[name].map({ subjectRoles.contains($0) }) == true {
                aliases.insert(name)
            }
        }
        let hasSubject = !subjectRoles.isEmpty || !subjectNames.isEmpty

        // ---- conditions ----
        var condTerms: [String] = []
        var condKinds = Set<String>()
        for term in roleTimeWords where qn.contains(term) {
            condTerms.append(term)
            condKinds.insert("time")
        }
        for regex in roleDateRegexes {
            for match in roleRegexMatches(regex, in: qn) {
                condTerms.append((qn as NSString).substring(with: match.range))
                condKinds.insert("time")
            }
        }
        let qnNS = qn as NSString
        for match in roleRegexMatches(roleEventTimeRegex, in: qn) {
            guard match.numberOfRanges > 1 else { continue }
            let seg = qnNS.substring(with: match.range(at: 1))
            let endLoc = match.range.location + match.range.length
            if endLoc < qnNS.length && qnNS.substring(with: NSRange(location: endLoc, length: 1)) == "间" { continue }
            if ["什么", "哪", "几", "这", "那", "小"].contains(seg) { continue }
            if seg.contains("多长") || seg.contains("多久") || seg.contains("多长时间") { continue }
            if seg.hasSuffix("什么") || seg.hasSuffix("哪") { continue }
            condTerms.append(seg)
            condKinds.insert("time_event")
        }
        for match in roleRegexMatches(roleTimeRelRegex, in: qn) {
            condTerms.append(qnNS.substring(with: match.range))
            condKinds.insert("time_rel")
        }
        if roleDurationCues.contains(where: { qn.contains($0) }) { condKinds.insert("duration") }
        let placeQ = rolePlaceCues.contains { qn.contains($0) }
        if placeQ { condKinds.insert("place_q") }
        for match in roleRegexMatches(rolePlaceRegex, in: qn) {
            guard match.numberOfRanges > 1 else { continue }
            var seg = qnNS.substring(with: match.range(at: 1))
            let end = match.range.location + match.range.length
            let nxtLen = min(2, qnNS.length - end)
            let nxt = nxtLen > 0 ? qnNS.substring(with: NSRange(location: end, length: nxtLen)) : ""
            var stop: Int? = nil
            for w in rolePlaceStopWords {
                if let r = seg.range(of: w) {
                    let idx = seg.distance(from: seg.startIndex, to: r.lowerBound)
                    if stop == nil || idx < stop! { stop = idx }
                }
            }
            if let stop {
                seg = String(Array(seg)[0..<stop])
            }
            seg = seg.trimmingCharacters(in: CharacterSet(charactersIn: "，,。.？?！!、 "))
            if stop == nil {
                let nxtFirst = nxt.first
                let boundaryOK = nxt.isEmpty
                    || (nxtFirst.map { "的了吗呢，,。.？?！!、是在".contains($0) } ?? false)
                    || rolePlaceContinuations.contains { nxt.hasPrefix($0) }
                if !boundaryOK { continue }
            }
            let isNumberOnly = !roleRegexMatches(roleDurationNumberRegex, in: seg).isEmpty
            let skipStart = rolePlaceSkipStarts.contains { seg.hasPrefix($0) }
            if !seg.isEmpty, !rolePlaceSkipSegments.contains(seg), !isNumberOnly, !skipStart {
                condTerms.append(seg)
                condKinds.insert("place")
            }
        }
        for match in roleRegexMatches(roleCompanionRegex, in: qn) {
            guard match.numberOfRanges > 1 else { continue }
            var seg = qnNS.substring(with: match.range(at: 1))
            for strip in roleCompanionStrip.sorted(by: { $0.count > $1.count }) where seg.hasPrefix(strip) {
                seg = String(seg.dropFirst(strip.count))
            }
            if let di = seg.firstIndex(of: "的") { seg = String(seg[..<di]) }
            if !seg.isEmpty && seg != "什么" && seg != "哪" && seg != "谁"
                && !seg.hasPrefix("什么") && !seg.hasPrefix("哪") {
                condTerms.append(seg)
                condKinds.insert("companion")
            }
        }
        if roleTimeQuestionCues.contains(where: { qn.contains($0) }) { condKinds.insert("time_q") }
        if roleWhyQuestionCues.contains(where: { qn.contains($0) }) { condKinds.insert("why_q") }
        if roleMannerCues.contains(where: { qn.contains($0) }) { condKinds.insert("manner") }
        if ["多久", "多长", "多长时间"].contains(where: { qn.contains($0) }) { condKinds.insert("duration") }
        if rolePurposeCues.contains(where: { qn.contains($0) }) { condKinds.insert("purpose") }
        let negQ = !roleRegexMatches(roleNegQueryRegex, in: qn).isEmpty
        var cleanedConds = condTerms.map { roleCleanCondition($0) }
        let questionSet = Set(roleQuestionWords)
        var condUnique = Array(Set(cleanedConds.filter { t in
            !t.isEmpty && !questionSet.contains(t)
                && !t.contains("多长") && !t.contains("多久") && !t.contains("几分钟") && !t.contains("几小时")
        }))
        condUnique.sort { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }
        let condFinal = condUnique.filter { t in
            !condUnique.contains { other in other != t && other.contains(t) }
        }

        // ---- actions ----
        var masked = qn
        for name in namesL { masked = masked.replacingOccurrences(of: name, with: " ") }
        var filteredMulti = roleMultiVerbs.union(roleLex.actions.filter { $0.count >= 2 })
        if compact { filteredMulti.formUnion(roleConcreteMulti) }
        var actions: [String] = []
        for w in filteredMulti.sorted(by: { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }) where masked.contains(w) {
            actions.append(w)
            masked = masked.replacingOccurrences(of: w, with: " ")
        }
        var objsFound: [String] = []
        for w in roleLex.objects.sorted(by: { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }) where w.count >= 2 && qn.contains(w) {
            objsFound.append(w)
        }
        for noun in roleNounExceptions { masked = masked.replacingOccurrences(of: noun, with: " ") }
        var singleVerbsArr = Array(roleSingleVerbs)
        for ch in singleVerbsArr {
            let s = String(ch)
            if masked.contains(s) {
                if actions.contains(where: { $0.contains(s) }) { continue }
                if objsFound.contains(where: { $0.count > 1 && $0.contains(s) }) { continue }
                if condFinal.contains(where: { $0.count > 1 && $0.contains(s) }) { continue }
                actions.append(s)
            }
        }
        actions = Array(Set(actions)).sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }
        actions = actions.filter { a in !actions.contains { b in b != a && b.contains(a) } }

        // ---- objects ----
        var objects: [String] = []
        for w in roleLex.objects.sorted(by: { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }) where w.count >= 2 && qn.contains(w) {
            objects.append(w)
        }
        for w in roleExtraObjects where qn.contains(w) && !objects.contains(w) { objects.append(w) }
        for (a, o) in roleLex.pairs {
            let actionPresent = qn.contains(a) || (a.count == 1 && masked.contains(a))
            if actionPresent && qn.contains(o) {
                if !objects.contains(o) { objects.append(o) }
                if !actions.contains(a) && !a.isEmpty { actions.append(a) }
            }
        }
        var rest = qn
        let allNames = Set(namesL).union(otherNames)
        for nm in allNames.sorted(by: { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }) {
            rest = rest.replacingOccurrences(of: nm, with: " ")
        }
        for w in Set(actions).sorted(by: { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }) { rest = rest.replacingOccurrences(of: w, with: " ") }
        for w in condFinal.sorted(by: { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }) { rest = rest.replacingOccurrences(of: w, with: " ") }
        for w in roleQuestionWords { rest = rest.replacingOccurrences(of: w, with: " ") }
        rest = rest.replacingOccurrences(of: #"[^\u3400-\u9fffA-Za-z0-9]+"#, with: " ", options: .regularExpression)
        var chunks: [String] = []
        for tok in rest.split(whereSeparator: { $0.isWhitespace }) {
            var cur = ""
            for ch in tok {
                if roleFuncChars.contains(ch) {
                    if !cur.isEmpty { chunks.append(cur); cur = "" }
                } else {
                    cur.append(ch)
                }
            }
            if !cur.isEmpty { chunks.append(cur) }
        }
        for c in chunks where c.count >= 2 && !objects.contains(c) { objects.append(c) }
        for w in roleLex.objects {
            if w.count == 1 && roleSafeObjectChars.contains(w) && qn.contains(w) && !objects.contains(w) {
                let inName = namesL.contains { $0.contains(w) }
                let inCond = condFinal.contains { $0.contains(w) }
                let inAction = actions.contains { $0.count > 1 && $0.contains(w) }
                if !inName && !inCond && !inAction { objects.append(w) }
            }
        }
        objects = objects.filter { o in
            if o.count == 1 && namesL.contains(where: { $0.contains(o) }) { return false }
            if condFinal.contains(where: { $0.count > 1 && $0 != o && $0.contains(o) }) { return false }
            return true
        }
        objects = Array(Set(objects)).sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }
        objects = objects.filter { o in !objects.contains { v in v != o && v.contains(o) } }
        objects = objects.filter { o in o.count >= 2 || roleLex.objects.contains(o) }
        objects = objects.filter { o in
            !roleBadObjects.contains(o)
                && !["什么", "哪些", "哪个", "哪里", "哪儿", "怎么", "如何", "怎样", "为什么"].contains { o.hasPrefix($0) }
        }
        let genericActivity = roleGenericQuestionPatterns.contains { qn.contains($0) }
            || objects.contains { roleGenericObjects.contains($0) }

        let actionVariants = roleVariantUnion(actions, lexicon: lexicon)
        let objectVariants = roleVariantUnion(objects, lexicon: lexicon)
        let conditionVariants = roleVariantUnion(condFinal, lexicon: lexicon)
        let attention = buildQueryAttention(query: qn, objects: objects, actions: actions,
                                            condKinds: condKinds, hasSubject: hasSubject,
                                            genericActivity: genericActivity)
        return RoleQuery(actions: actions, objects: objects, conditions: condFinal,
                         actionVariants: actionVariants, objectVariants: objectVariants,
                         conditionVariants: conditionVariants, condKinds: condKinds,
                         subjectRoles: subjectRoles, aliases: aliases, hasSubject: hasSubject,
                         genericActivity: genericActivity, negQ: negQ, attention: attention)
    }


    private static func summaryRerankScores(query: String, terms: [String],
                                            expansion: [CausalLexicon.Expansion],
                                            summaries: [MemoryStore.Summary],
                                            roleQuery: RoleQuery? = nil,
                                            wholeWordMatch: Bool = false,
                                            lexicon: CausalLexicon? = nil,
                                            compact: Bool = false) -> [RerankHit] {
        let docs = summaries.map { summary in
            RerankDoc(text: summary.text.lowercased(), rawText: summary.text,
                      lines: summaryLines(summary.text), dateTokens: summaryDateTokens(summary.at),
                      slots: MemorySummarizer.decodeSlots(summary.slotsJSON))
        }
        var components: [RerankComponent] = []
        if containsCJK(query), let lexicon {
            let exclusions = Set(summarySpeakerNames(from: summaries))
                .union(roleQuery?.aliases ?? [])
            components = rerankComponents(query: query, lexicon: lexicon, excluding: exclusions)
        }
        return rerankScores(query: query, terms: rerankTerms(terms, expansion: expansion), docs: docs,
                            timeBonus: 0.1, maxDocumentRatio: 0.8,
                            queryBaseLimit: Self.containsCJK(query) ? 40 : 20,
                            whyBonus: 0.1, lengthExponent: 0.6,
                            roleQuery: roleQuery, wholeWordMatch: wholeWordMatch,
                            idfExponent: 1.0, components: components,
                            componentBonus: containsCJK(query) ? 0.2 : 0.0,
                            compact: compact)
    }

    private static func eventRerankScores(query: String, terms: [String],
                                          expansion: [CausalLexicon.Expansion],
                                          events: [MemoryStore.Event],
                                          lexicon: CausalLexicon? = nil,
                                          compact: Bool = false) -> [RerankHit] {
        let docs = events.map { event in
            let low = event.text.lowercased()
            return RerankDoc(text: low, rawText: event.text, lines: [low],
                             dateTokens: summaryDateTokens(event.at), slots: [])
        }
        let components: [RerankComponent]
        if containsCJK(query), let lexicon {
            components = rerankComponents(query: query, lexicon: lexicon)
        } else {
            components = []
        }
        return rerankScores(query: query, terms: rerankTerms(terms, expansion: expansion), docs: docs,
                            components: components,
                            componentBonus: containsCJK(query) ? 0.2 : 0.0,
                            compact: compact)
    }

    // Unicode letters, marks and numbers are not boundaries: e.g. catalogé ≠ catalog.
    private static let summaryWordPattern = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{M}\p{N}])[A-Za-z0-9]{3,}(?![\p{L}\p{M}\p{N}])"#)

    private static func summaryWords(_ text: String) -> Set<String> {
        let source = text as NSString
        var words = Set<String>()
        summaryWordPattern.enumerateMatches(in: text, range: NSRange(location: 0, length: source.length)) { match, _, _ in
            if let match { words.insert(source.substring(with: match.range).lowercased()) }
        }
        return words
    }

    private static let englishExtraStopWords: Set<String> = Set(["many", "much", "total", "number", "amount", "different", "type", "types", "kind", "kinds", "previous", "previously", "currently", "initially", "mentioned", "remind", "wondering", "conversation", "conversations", "exactly", "actually", "really", "simply", "please", "thanks", "thank", "sorry", "curious", "wonder", "think", "thinking", "thought", "know", "guess", "okay", "ok", "yeah", "ask", "asked", "say", "said", "talk", "talked", "discuss", "discussed", "mention", "mentions", "explain", "explained", "reminded", "describe", "described", "share", "shared", "why", "whom", "whose", "don", "doesn", "didn", "isn", "aren", "wasn", "weren", "won", "can", "couldn", "wouldn", "shouldn", "haven", "hasn", "ve", "ll", "re", "s", "t", "ago", "later", "earlier", "recently", "lately", "ones", "one", "some", "any", "anything", "something", "stuff", "way", "ways", "let", "look", "looking", "help", "need", "want", "wanted", "like", "likes", "liked", "get", "got", "getting", "go", "going", "went", "make", "made", "take", "took", "see", "seen", "find", "found", "start", "started", "keep", "kept", "give", "gave", "put", "feel", "feeling", "felt", "come", "came", "still", "even", "also", "past", "month", "months", "week", "weeks", "day", "days", "year", "years", "time", "times", "today", "yesterday", "tomorrow", "recent", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"])
    private static let englishAsciiLetterRuns = try! NSRegularExpression(pattern: "[A-Za-z]{2,}")
    private static func englishStem(_ word: String) -> String {
        var s = word.lowercased()
        if s.count <= 3 { return s }
        func collapseDoubled(_ value: String) -> String {
            let a = Array(value)
            guard a.count >= 2, a[a.count - 1] == a[a.count - 2] else { return value }
            let last = a[a.count - 1]
            if last == "l" || last == "s" || last == "z" { return value }
            return String(value.dropLast())
        }
        if s.hasSuffix("ies") && s.count > 4 {
            s = String(s.dropLast(3)) + "y"
        } else if s.hasSuffix("ing") && s.count > 5 {
            s = collapseDoubled(String(s.dropLast(3)))
        } else if s.hasSuffix("ed") && s.count > 4 {
            s = collapseDoubled(String(s.dropLast(2)))
        } else if s.count > 4 && (s.hasSuffix("ches") || s.hasSuffix("shes") || s.hasSuffix("sses") || s.hasSuffix("xes") || s.hasSuffix("zes")) {
            s = String(s.dropLast(2))
        } else if s.hasSuffix("s") && !s.hasSuffix("ss") && !s.hasSuffix("us") && !s.hasSuffix("is") && s.count > 3 {
            s = String(s.dropLast())
        }
        if s.hasSuffix("e") && s.count > 4 && !s.hasSuffix("ee") {
            s = String(s.dropLast())
        }
        return s
    }
    private static func englishStemText(_ text: String) -> String {
        let ns = text as NSString
        var out = ""
        var cursor = 0
        for match in englishAsciiLetterRuns.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            if match.range.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            out += englishStem(ns.substring(with: match.range))
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            out += ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
        }
        return out
    }
    private static func englishStemTextIfNeeded(_ text: String, stem: Bool) -> String {
        stem ? englishStemText(text) : text
    }
    private static let englishQuerySynonymMap: [String: [String]] = [
        "instrument": ["guitar", "guitars", "piano", "pianos", "keyboard", "keyboards", "violin", "ukulele", "drums", "flute", "cello", "saxophone", "trumpet", "clarinet", "harmonica", "banjo", "bass", "mandolin"],
        "instruments": ["guitar", "guitars", "piano", "pianos", "keyboard", "keyboards", "violin", "ukulele", "drums", "flute", "cello", "saxophone", "trumpet", "clarinet", "harmonica", "banjo", "bass", "mandolin"],
        "furniture": ["table", "tables", "chair", "chairs", "sofa", "couch", "desk", "desks", "shelf", "shelves", "lamp", "lamps", "bed", "beds", "dresser", "cabinet", "cabinets", "stool", "bench", "pillow", "pillows", "rug", "bookcase", "bookshelf", "mirror"],
        "appliance": ["air fryer", "fryer", "instant pot", "smoker", "blender", "microwave", "oven", "toaster", "refrigerator", "fridge", "dishwasher", "kettle", "coffee maker", "grill", "mixer", "juicer"],
        "appliances": ["air fryer", "fryer", "instant pot", "smoker", "blender", "microwave", "oven", "toaster", "refrigerator", "fridge", "dishwasher", "kettle", "coffee maker", "grill", "mixer", "juicer"],
        "gadget": ["air fryer", "fryer", "instant pot", "smoker", "blender", "microwave", "oven", "toaster", "refrigerator", "fridge", "dishwasher", "kettle", "coffee maker", "grill", "mixer", "juicer"],
        "gadgets": ["air fryer", "fryer", "instant pot", "smoker", "blender", "microwave", "oven", "toaster", "refrigerator", "fridge", "dishwasher", "kettle", "coffee maker", "grill", "mixer", "juicer"],
        "doctor": ["doctors", "physician", "specialist", "dermatologist", "ent", "primary", "clinic", "medical", "dentist", "therapist", "practitioner", "pediatrician", "cardiologist"],
        "doctors": ["doctor", "physician", "specialist", "dermatologist", "ent", "primary", "clinic", "medical", "dentist", "therapist", "practitioner", "pediatrician", "cardiologist"],
        "physician": ["doctor", "doctors", "specialist", "dermatologist", "ent", "primary", "clinic", "medical", "dentist", "therapist", "practitioner", "pediatrician", "cardiologist"],
        "physicians": ["doctor", "doctors", "physician", "specialist", "dermatologist", "ent", "primary", "clinic", "medical", "dentist", "therapist", "practitioner", "pediatrician", "cardiologist"],
        "movie": ["movies", "film", "films", "cinema", "screening", "festival"],
        "movies": ["movie", "film", "films", "cinema", "screening", "festival"],
        "film": ["movie", "movies", "films", "cinema", "screening", "festival"],
        "films": ["movie", "movies", "film", "cinema", "screening", "festival"],
        "concert": ["concerts", "music", "musical", "festival", "live", "band", "jazz", "show", "performance", "gig", "singer", "venue", "playlist", "playlists", "streaming", "stream", "radio", "station", "stations", "listening", "album", "albums", "song", "songs", "artist", "artists", "tracks"],
        "concerts": ["concert", "music", "musical", "festival", "live", "band", "jazz", "show", "performance", "gig", "singer", "venue", "playlist", "playlists", "streaming", "stream", "radio", "station", "stations", "listening", "album", "albums", "song", "songs", "artist", "artists", "tracks"],
        "sport": ["run", "running", "race", "triathlon", "marathon", "5k", "10k", "tournament", "game", "match", "workout", "cycling", "swim", "soccer", "basketball", "baseball", "tennis", "golf", "fitness", "exercise"],
        "sports": ["run", "running", "race", "triathlon", "marathon", "5k", "10k", "tournament", "game", "match", "workout", "cycling", "swim", "soccer", "basketball", "baseball", "tennis", "golf", "fitness", "exercise"],
        "museum": ["museums", "gallery", "exhibit", "exhibition", "art", "collection", "science", "history", "modern", "artifact", "artifacts", "ancient", "egyptian", "antiquity", "antiquities", "heritage", "civilization", "civilizations", "historic", "historical", "artist", "artists", "artwork", "artworks", "feminist", "lecture", "lectures", "panel", "discussion"],
        "museums": ["museum", "gallery", "exhibit", "exhibition", "art", "collection", "science", "history", "modern", "artifact", "artifacts", "ancient", "egyptian", "antiquity", "antiquities", "heritage", "civilization", "civilizations", "historic", "historical", "artist", "artists", "artwork", "artworks", "feminist", "lecture", "lectures", "panel", "discussion"],
        "charity": ["volunteer", "volunteered", "fundraiser", "fundraising", "donation", "donations", "donate", "gala", "drive", "shelter", "community"],
        "charities": ["volunteer", "volunteered", "charity", "fundraiser", "fundraising", "donation", "donations", "donate", "gala", "drive", "shelter", "community"],
        "volunteer": ["volunteered", "charity", "fundraiser", "fundraising", "donation", "donations", "donate", "gala", "drive", "shelter", "community"],
        "volunteering": ["volunteer", "volunteered", "charity", "fundraiser", "fundraising", "donation", "donations", "donate", "gala", "drive", "shelter", "community"],
        "fundraiser": ["volunteer", "volunteered", "charity", "fundraising", "donation", "donations", "donate", "gala", "drive", "shelter", "community"],
        "fundraising": ["volunteer", "volunteered", "charity", "fundraiser", "donation", "donations", "donate", "gala", "drive", "shelter", "community"],
        "bake": ["baking", "baked", "bread", "cake", "cakes", "cookies", "dessert", "desserts", "recipe", "oven", "sourdough", "muffin", "pastry", "pastries", "brownie", "pie", "loaf"],
        "baking": ["bake", "baked", "bread", "cake", "cakes", "cookies", "dessert", "desserts", "recipe", "oven", "sourdough", "muffin", "pastry", "pastries", "brownie", "pie", "loaf"],
        "baked": ["bake", "baking", "bread", "cake", "cakes", "cookies", "dessert", "desserts", "recipe", "oven", "sourdough", "muffin", "pastry", "pastries", "brownie", "pie", "loaf"],
        "social": ["media", "challenge", "hashtag", "post", "posted", "shared", "instagram", "tiktok", "facebook", "twitter", "youtube", "story", "reel", "video", "photo"],
        "media": ["social", "challenge", "hashtag", "post", "posted", "shared", "instagram", "tiktok", "facebook", "twitter", "youtube", "story", "reel", "video", "photo"],
        "magazine": ["magazines", "subscription", "subscriptions", "digest", "vogue", "newsweek", "reader"],
        "magazines": ["magazine", "subscription", "subscriptions", "digest", "vogue", "newsweek", "reader"],
        "subscription": ["magazine", "magazines", "subscriptions", "digest", "vogue", "newsweek", "reader"],
        "subscriptions": ["magazine", "magazines", "subscription", "digest", "vogue", "newsweek", "reader"],
        "delivery": ["doordash", "door dash", "grubhub", "uber", "instacart", "postmates", "seamless", "takeout", "restaurant", "order"],
        "doordash": ["door dash", "grubhub", "uber", "instacart", "postmates", "seamless", "delivery", "takeout", "restaurant", "order"],
        "grubhub": ["doordash", "door dash", "uber", "instacart", "postmates", "seamless", "delivery", "takeout", "restaurant", "order"],
        "postmates": ["doordash", "door dash", "grubhub", "uber", "instacart", "seamless", "delivery", "takeout", "restaurant", "order"],
        "instacart": ["doordash", "door dash", "grubhub", "uber", "postmates", "seamless", "delivery", "takeout", "restaurant", "order"],
        "accessory": ["accessories", "case", "cases", "charger", "chargers", "cable", "cables", "stand", "mount", "cover", "wallet", "sleeve", "tripod", "bag", "strap", "headphones", "earbuds", "smartphone", "mobile", "iphone", "android", "cellphone", "device"],
        "accessories": ["accessory", "case", "cases", "charger", "chargers", "cable", "cables", "stand", "mount", "cover", "wallet", "sleeve", "tripod", "bag", "strap", "headphones", "earbuds", "smartphone", "mobile", "iphone", "android", "cellphone", "device"],
        "phone": ["accessory", "accessories", "case", "cases", "charger", "chargers", "cable", "cables", "stand", "mount", "cover", "wallet", "sleeve", "tripod", "bag", "strap", "headphones", "earbuds", "smartphone", "mobile", "iphone", "android", "cellphone", "device"],
        "battery": ["charger", "charging", "portable", "power bank", "power", "cord", "cable"],
        "cookie": ["cookies", "sugar", "turbinado", "baking", "bake", "dough", "chocolate", "chip", "butter", "flour", "dessert", "oat"],
        "cookies": ["cookie", "sugar", "turbinado", "baking", "bake", "dough", "chocolate", "chip", "butter", "flour", "dessert", "oat"],
        "college": ["university", "degree", "degrees", "graduate", "graduated", "graduation", "bachelor", "bachelors", "master", "masters", "school", "campus", "major", "diploma", "education", "course", "courses"],
        "university": ["college", "degree", "degrees", "graduate", "graduated", "graduation", "bachelor", "bachelors", "master", "masters", "school", "campus", "major", "diploma", "education", "course", "courses"],
        "degree": ["college", "university", "degrees", "graduate", "graduated", "graduation", "bachelor", "bachelors", "master", "masters", "school", "campus", "major", "diploma", "education", "course", "courses"],
        "graduate": ["college", "university", "degree", "degrees", "graduated", "graduation", "bachelor", "bachelors", "master", "masters", "school", "campus", "major", "diploma", "education", "course", "courses"],
        "graduated": ["college", "university", "degree", "degrees", "graduate", "graduation", "bachelor", "bachelors", "master", "masters", "school", "campus", "major", "diploma", "education", "course", "courses"],
        "graduation": ["college", "university", "degree", "degrees", "graduate", "graduated", "bachelor", "bachelors", "master", "masters", "school", "campus", "major", "diploma", "education", "course", "courses"],
        "education": ["college", "university", "degree", "degrees", "graduate", "graduated", "graduation", "bachelor", "bachelors", "master", "masters", "school", "campus", "major", "diploma", "course", "courses"],
        "project": ["projects", "lead", "leading", "led", "manager", "managed", "manage", "directed", "coordinated", "team", "research"],
        "projects": ["project", "lead", "leading", "led", "manager", "managed", "manage", "directed", "coordinated", "team", "research"],
        "led": ["project", "projects", "lead", "leading", "manager", "managed", "manage", "directed", "coordinated", "team", "research"],
        "leading": ["project", "projects", "lead", "led", "manager", "managed", "manage", "directed", "coordinated", "team", "research"],
        "lead": ["project", "projects", "leading", "led", "manager", "managed", "manage", "directed", "coordinated", "team", "research"],
        "model": ["models", "kit", "kits", "revell", "tamiya", "scale", "miniature", "figurine", "build", "built", "assembled"],
        "models": ["model", "kit", "kits", "revell", "tamiya", "scale", "miniature", "figurine", "build", "built", "assembled"],
        "kit": ["model", "models", "kits", "revell", "tamiya", "scale", "miniature", "figurine", "build", "built", "assembled"],
        "kits": ["model", "models", "kit", "revell", "tamiya", "scale", "miniature", "figurine", "build", "built", "assembled"],
        "money": ["sold", "sell", "selling", "sale", "sales", "dollar", "dollars", "earned", "profit", "revenue", "market", "markets", "bunch", "jar", "produce", "stall"],
        "earned": ["money", "sold", "sell", "selling", "sale", "sales", "dollar", "dollars", "profit", "revenue", "market", "markets", "bunch", "jar", "produce", "stall"],
        "selling": ["money", "sold", "sell", "sale", "sales", "dollar", "dollars", "earned", "profit", "revenue", "market", "markets", "bunch", "jar", "produce", "stall"],
        "sell": ["money", "sold", "selling", "sale", "sales", "dollar", "dollars", "earned", "profit", "revenue", "market", "markets", "bunch", "jar", "produce", "stall"],
        "sold": ["money", "sell", "selling", "sale", "sales", "dollar", "dollars", "earned", "profit", "revenue", "market", "markets", "bunch", "jar", "produce", "stall"],
        "sale": ["money", "sold", "sell", "selling", "sales", "dollar", "dollars", "earned", "profit", "revenue", "market", "markets", "bunch", "jar", "produce", "stall"],
        "market": ["money", "sold", "sell", "selling", "sale", "sales", "dollar", "dollars", "earned", "profit", "revenue", "markets", "bunch", "jar", "produce", "stall"],
        "markets": ["money", "sold", "sell", "selling", "sale", "sales", "dollar", "dollars", "earned", "profit", "revenue", "market", "bunch", "jar", "produce", "stall"],
        "product": ["money", "sold", "sell", "selling", "sale", "sales", "dollar", "dollars", "earned", "profit", "revenue", "market", "markets", "bunch", "jar", "produce", "stall"],
        "products": ["money", "sold", "sell", "selling", "sale", "sales", "dollar", "dollars", "earned", "profit", "revenue", "market", "markets", "bunch", "jar", "produce", "stall"],
        "weight": ["pounds", "lbs", "lost", "lose", "gym", "fitness", "workout", "work out", "works out", "worked out", "working out", "exercise", "exercises", "consistent", "consistently", "routine", "training", "scale"],
        "gym": ["weight", "pounds", "lbs", "lost", "lose", "fitness", "workout", "work out", "works out", "worked out", "working out", "exercise", "exercises", "consistent", "consistently", "routine", "training", "scale"],
        "lost": ["weight", "pounds", "lbs", "lose", "gym", "fitness", "workout", "work out", "works out", "worked out", "working out", "exercise", "exercises", "consistent", "consistently", "routine", "training", "scale"],
        "lose": ["weight", "pounds", "lbs", "lost", "gym", "fitness", "workout", "work out", "works out", "worked out", "working out", "exercise", "exercises", "consistent", "consistently", "routine", "training", "scale"],
        "laptop": ["notebook", "macbook", "computer"],
        "backpack": ["bag", "rucksack", "knapsack"],
        "older": ["age", "ages", "years", "year", "old", "born", "birthday"],
        "old": ["older", "age", "ages", "years", "year", "born", "birthday"],
        "age": ["older", "ages", "years", "year", "old", "born", "birthday"],
        "faster": ["fast", "speed", "minutes", "seconds", "pace", "personal best", "improved", "quicker"],
        "fast": ["faster", "speed", "minutes", "seconds", "pace", "personal best", "improved", "quicker"],
        "speed": ["faster", "fast", "minutes", "seconds", "pace", "personal best", "improved", "quicker"],
        "run": ["running", "5k", "10k", "marathon", "race", "triathlon", "jog", "pace", "finish", "time"],
        "running": ["run", "5k", "10k", "marathon", "race", "triathlon", "jog", "pace", "finish", "time"],
        "ran": ["run", "running", "5k", "10k", "marathon", "race", "triathlon", "jog", "pace", "finish", "time"],
        "buy": ["bought", "purchase", "purchased", "got", "getting", "order", "ordered"],
        "bought": ["buy", "purchase", "purchased", "got", "getting", "order", "ordered"],
        "purchase": ["buy", "bought", "purchased", "got", "getting", "order", "ordered"],
        "purchased": ["buy", "bought", "purchase", "got", "getting", "order", "ordered"],
        "arrive": ["arrived", "arrival", "delivered", "delivery", "received", "came", "shipped", "package"],
        "arrived": ["arrive", "arrival", "delivered", "delivery", "received", "came", "shipped", "package"],
        "arrival": ["arrive", "arrived", "delivered", "delivery", "received", "came", "shipped", "package"],
        "employee": ["employees", "department", "coworker", "coworkers", "colleague", "colleagues", "team", "staff", "workplace", "company", "office"],
        "employees": ["employee", "department", "coworker", "coworkers", "colleague", "colleagues", "team", "staff", "workplace", "company", "office"],
        "department": ["employee", "employees", "coworker", "coworkers", "colleague", "colleagues", "team", "staff", "workplace", "company", "office"],
        "email": ["emails", "inbox", "notification", "notifications", "messages", "work"],
        "emails": ["email", "inbox", "notification", "notifications", "messages", "work"],
        "message": ["email", "emails", "inbox", "notification", "notifications", "messages", "work"],
        "messages": ["email", "emails", "inbox", "notification", "notifications", "work"],
        "ticket": ["tickets", "game", "board", "seat", "score", "points", "ride", "event"],
        "tickets": ["ticket", "game", "board", "seat", "score", "points", "ride", "event"],
        "rollercoaster": ["rollercoasters", "coaster", "coasters", "ride", "rides", "rode", "disneyland", "disney", "theme park", "amusement park", "six flags", "universal", "space mountain", "attraction", "event", "events"],
        "rollercoasters": ["rollercoaster", "coaster", "coasters", "ride", "rides", "rode", "disneyland", "disney", "theme park", "amusement park", "six flags", "universal", "space mountain", "attraction", "event", "events"],
        "coaster": ["rollercoaster", "rollercoasters", "coasters", "ride", "rides", "rode", "disneyland", "disney", "theme park", "amusement park", "six flags", "universal", "space mountain", "attraction", "event", "events"],
        "handbag": ["handbags", "purse", "bag", "tote", "coach", "designer", "luxury", "accessory"],
        "handbags": ["handbag", "purse", "bag", "tote", "coach", "designer", "luxury", "accessory"],
        "skincare": ["skin", "cream", "serum", "moisturizer", "lotion", "beauty", "cosmetic", "cosmetics", "product", "products"],
        "skin": ["skincare", "cream", "serum", "moisturizer", "lotion", "beauty", "cosmetic", "cosmetics", "product", "products"],
        "stop": ["stopping", "quit", "unwind", "unwinding", "routine", "evening", "relax", "break", "pause", "halt", "finish"],
        "stopping": ["stop", "quit", "unwind", "unwinding", "routine", "evening", "relax", "break", "pause", "halt", "finish"],
        "stopped": ["stop", "stopping", "quit", "unwind", "unwinding", "routine", "evening", "relax", "break", "pause", "halt", "finish"],
        "quit": ["stop", "stopping", "unwind", "unwinding", "routine", "evening", "relax", "break", "pause", "halt", "finish"],
        "quitting": ["stop", "stopping", "quit", "unwind", "unwinding", "routine", "evening", "relax", "break", "pause", "halt", "finish"],
        "life": ["wedding", "marriage", "birth", "birthday", "funeral", "graduation", "anniversary", "celebration", "ceremony", "bride", "bridesmaid"],
        "relatives": ["cousin", "family", "aunt", "uncle", "brother", "sister", "mother", "father", "parents", "grandmother", "grandfather"],
        "relative": ["cousin", "family", "aunt", "uncle", "brother", "sister", "mother", "father", "parents", "grandmother", "grandfather"]
    ]

    private static func englishSummaryQueryTerms(_ query: String) -> [String] {
        let lower = query.lowercased()
        let ns = lower as NSString
        var out: [String] = []
        var seen = Set<String>()
        for match in summaryASCIIWord.matches(in: lower, range: NSRange(location: 0, length: ns.length)) {
            let word = ns.substring(with: match.range)
            if MemoryStore.englishQueryStopWords.contains(word) { continue }
            if englishExtraStopWords.contains(word) { continue }
            if seen.insert(word).inserted { out.append(word) }
        }
        var expanded: [String] = []
        for word in out {
            for syn in Self.englishQuerySynonymMap[word] ?? [] where seen.insert(syn).inserted {
                expanded.append(syn)
            }
        }
        out.append(contentsOf: expanded)
        return out
    }

    private static func englishEventRerankScores(query: String, terms: [String],
                                                 events: [MemoryStore.Event],
                                                 wholeWordMatch: Bool) -> [RerankHit] {
        let docs = events.map { event -> RerankDoc in
            let low = event.text.lowercased()
            return RerankDoc(text: low, rawText: event.text, lines: [low],
                             dateTokens: summaryDateTokens(event.at), slots: [])
        }
        return rerankScores(query: query, terms: rerankTerms(terms, expansion: []), docs: docs,
                            timeBonus: 0.1, maxDocumentRatio: 0.8,
                            queryBaseLimit: 20, whyBonus: 0.1, lengthExponent: 0.6,
                            roleQuery: nil, wholeWordMatch: wholeWordMatch)
    }

    private static func englishContentTermCounts(_ text: String, stem: Bool) -> [String: Int] {
        let lower = text.lowercased()
        let ns = lower as NSString
        var counts: [String: Int] = [:]
        for match in summaryASCIIWord.matches(in: lower, range: NSRange(location: 0, length: ns.length)) {
            var word = ns.substring(with: match.range)
            if MemoryStore.englishQueryStopWords.contains(word) { continue }
            if englishExtraStopWords.contains(word) { continue }
            if stem { word = englishStem(word) }
            counts[word, default: 0] += 1
        }
        return counts
    }

    /// 不动 FTS 池或 Top-K。仅对无非 ASCII 文字/数字的问句，用池内稀有整词打破 3-gram 噪声。
    private static func summaryWordBonuses(_ query: String, texts: [String]) -> [Double] {
        let zero = Array(repeating: 0.0, count: texts.count)
        guard texts.count > 1, !query.unicodeScalars.contains(where: {
            !$0.isASCII && CharacterSet.alphanumerics.contains($0)
        }) else { return zero }
        let words = summaryWords(query).subtracting(MemoryStore.englishQueryStopWords)
        guard !words.isEmpty else { return zero }

        let matches = texts.map { summaryWords($0).intersection(words) }
        var documentFrequency: [String: Int] = [:]
        for match in matches {
            for word in match { documentFrequency[word, default: 0] += 1 }
        }
        // 固定累加次序；只归一化池中确实可命中的词，整词加分上限为 0.005。
        let weights = documentFrequency.keys.sorted().map { word in
            let df = Double(documentFrequency[word, default: 0])
            return (word, log1p((Double(texts.count) - df + 0.5) / (df + 0.5)))
        }
        let total = weights.reduce(0.0) { $0 + $1.1 }
        guard total > 0 else { return zero }
        return matches.map { match in
            let covered = weights.reduce(0.0) { $0 + (match.contains($1.0) ? $1.1 : 0) }
            return 0.005 * covered / total
        }
    }

    static func hasEventIntent(_ query: String) -> Bool {
        let t = SlotResolver.normalize(query)
        return eventIntentCues.contains { t.contains($0) }
    }

    /// 上一次 `retrieve` 的中间量（字段名照搬 `DevelopTools/rag/index/retrieve.py:last_stats`）。
    ///
    /// **为什么要有它**：没有它，「它记住了但没答出来」只能看到 `kept == 0`，
    /// 看不出是候选池本来就是空的、还是候选有 37 条全被闸门剔了、还是被库外否决一刀切了。
    /// 这些数**本来就都算过**，只是以前算完就扔了。
    ///
    /// 与 Python 侧逐字段对照（口径必须一致，见 `TRACE-memory.md` §5）：
    /// | 本端侧 | Python | 语义 |
    /// |---|---|---|
    /// | `candidates` | `n_candidates` | BM25 ∪ 槽位计划的候选数 |
    /// | `droppedStale` | `n_dropped_stale` | C1 剔掉的过时候选 |
    /// | `droppedGate` | `n_dropped_gate` | C2 闸门 + 库外否决剔掉的候选 |
    /// | `maxCov` | `gate_max_cov` | 候选里的最大覆盖率 |
    /// | `maxCos` | `gate_max_cos` | **本端侧恒 nil**（没有稠密臂，不拿 0/−1 冒充） |
    /// | `veto` | `membership_veto` | 库外否决理由，nil = 没否决 |
    /// | `kept` | `n_kept` | 见下：**口径与 Python 不同**（裁剪到 topK **之后**，= `retrievalHits`） |
    ///
    /// `kept` 与 Python 的差别是**刻意**的：那边 `n_kept = len(out)` 是**裁剪前**的过闸数，
    /// 这边取**裁剪后**——因为它要跟 `metrics.jsonl` 的 `retrievalHits`（也是裁剪后）对得上，
    /// 而「记住了却没答出来」问的正是"喂进 prompt 的有几条"。`droppedGate` 仍是裁剪前的口径，
    /// 所以 `candidates - droppedGate` 一般**大于** `kept`（差的就是被 topK 截掉的）。
    private(set) var lastStats: MemoryTrace.Retrieve?

    func retrieve(_ query: String, topK: Int? = nil) throws -> [Hit] {
        let k = topK ?? options.topK
        let qtoks = MemoryTrace.contentTokens(query)
        // 库外否决（成员资格）**只量不判**——这是本轮刻意的边界。
        //
        // Python 那边 `veto()` 跑在 `bm25()` **之前**且直接 `return []`；本端侧**不照搬那条**：
        // 那是一个会改检索结果的硬否决（上面这段注释原来写的就是"判成库外就 0 条"），
        // 而 M2 量过 App 侧逐字命中闭集标签时 `exact_not_instantiated` 会**误杀**
        // （`NSString` 会命中闭集里的 `我最近在换笔记本` → 查表得 `new_change.computer@base`
        //  → 库里没这条 → 否决；pos/L1 那种逐字标签题被误杀的机制同此）。
        // 本轮的边界是「不改判定」，所以这里只**算出来给埋点看**，让线上数据回答
        // 「真否决下去会杀掉多少正常召回」；要不要真的接上，是**另一件事**（见报告缺口 G4）。
        let veto = try membershipVeto(query)
        let bm = try store.search(query, expandedTerms: causalLexicon.expandedTerms(for: query),
                                  limit: options.overFetch)
        let entity = parseEntity(query)
        let slot = parseSlot(query)
        let past = parseTemporal(query)
        let plan = plan(query)

        // bm25 越小越相关 → 转成 RRF 形式的名次分（与 Python 参考实现同口径）
        var raw: [String: Double] = [:]
        for (rank, item) in bm.enumerated() {
            raw[item.fid] = 1.0 / Double(60 + rank + 1)
        }
        // 槽位计划的候选：得分恒定低于任何 BM25 命中（最小的 BM25 名次分 ≈ 1/61），
        // 只负责「字面召回为空时兜住」，绝不挤掉字面召回的结果。
        var planned: Set<String> = []
        for sid in plan.sids {
            for f in try store.facts(slot: sid) where f.status == "current" {
                planned.insert(f.fid)
                if raw[f.fid] == nil { raw[f.fid] = 0 }
            }
        }
        guard !raw.isEmpty else {
            lastStats = MemoryTrace.Retrieve(candidates: 0, droppedStale: 0, droppedGate: 0,
                                             maxCov: 0, maxCos: nil,
                                             gateCovMin: Self.gateCovMin, gateMode: "literal",
                                             nQueryTokens: qtoks.count, veto: veto, kept: 0,
                                             factIds: [])
            return []
        }

        let facts = try store.facts(fids: Array(raw.keys))
        // 闸门（O-17）：题面点名了一件具体的事 → 只有那件事能回答。
        // 没有它，「我最讨厌的水果是什么」会把「最喜欢的水果=柚子」当命中送出去，
        // 「我常去的书店是哪家」会把「常去的咖啡馆」送出去——库里都没有它问的那条，
        // 答出来的那一刻就是编造。
        let constraint = options.relevanceGate ? slotConstraint(query) : .none
        var hits: [Hit] = []
        // ---- 埋点：闸门口径的三个可观测量（**只读数，不改判定**）----
        var maxCov = 0.0
        var nDroppedGate = 0
        // 有问题解析结果时，覆盖率的「分母词」是题面的内容词；
        // 解析不出内容词的题面（纯脚手架，如「我不吃什么」）分母为空 → cov 恒 0（fail-closed，
        // 与 Python `_coverage` 的 `if not qtoks: return 0.0` 同一句）。
        let bmRank = Dictionary(uniqueKeysWithValues: bm.enumerated().map { ($0.element.fid, $0.offset) })
        for f in facts {
            let cov = Self.coverage(qtoks, bmRank: bmRank[f.fid], fact: f)
            if cov > maxCov { maxCov = cov }
            // 「家里人」自身能命中事实 FTS；仅改槽位计划挡不住这种偏好误召回。
            if !Self.allows(constraint, f.slot)
                || (options.relevanceGate && plan.familyMentionWithoutPreference && f.slot.hasPrefix("family_like.")) {
                nDroppedGate += 1
                continue
            }
            var s = raw[f.fid] ?? 0
            if planned.contains(f.fid) { s += 0.008 }         // 计划候选的小加成（低于最低 BM25 名次分）
            if let entity, f.entity == entity { s += options.entityBoost }
            else if entity != nil && (f.entityType == "person" || f.entityType == "pet") {
                s -= options.entityBoost * 0.5
            }
            if let slot, f.slot == slot.sid { s += options.slotBoost }
            else if plan.sids.contains(f.slot) { s += options.slotBoost * 0.5 }
            if past { s += f.status == "superseded" ? 0.05 : -0.04 }
            else if f.status == "current" { s += 0.02 }
            hits.append(Hit(fact: f, score: s))
        }
        hits.sort { $0.score > $1.score }
        let kept = hits.prefix(k)
        lastStats = MemoryTrace.Retrieve(candidates: raw.count, droppedStale: 0,
                                         droppedGate: nDroppedGate, maxCov: maxCov, maxCos: nil,
                                         gateCovMin: Self.gateCovMin, gateMode: "literal",
                                         nQueryTokens: qtoks.count, veto: veto, kept: kept.count,
                                         factIds: kept.map(\.fact.fid))
        return Array(kept)
    }

    // MARK: - 埋点：闸门的口径常量与可观测量

    /// 相关性闸门阈值。本端侧**没有** Python 那套 IDF 加权覆盖率（那是离线索引里
    /// 全库文档频率算出来的，端侧不维护 IDF 表），所以**不能**拿一个不同的公式
    /// 去冒充同一个数。本端侧的闸门就是上面那条 `slotConstraint`（槽位一致性判定，
    /// 见 O-17）；`maxCov` 是为「为什么是 0 条」提供的**参考量**，口径在 `coverage` 里写清了。
    ///
    /// 恒 0 是**如实标注「本端侧没有这个阈值」**，不是"阈值设成了 0"：
    /// 端侧闸门是布尔判定（`allows`），没有可比的连续阈值，拿 0 会让读的人
    /// 以为"cov ≥ 0 就过闸"。所以取 0 只为让字段有数、且与 `maxCov`（真实覆盖率的
    /// 下界，恒非负）**不构成任何判定**。真要接阈值，得先有端侧 IDF（见报告缺口 G4）。
    static let gateCovMin = 0.0

    /// 候选对题面的**字面覆盖率**：题面内容词里有多少比例**逐字**出现在这条事实的文本里。
    ///
    /// 与 Python `_coverage` 的差别（**必须写在明处，不能让它看起来像同一个数**）：
    /// - Python 是 IDF **加权**（分子分母都按 IDF 加），这里是**不加权**的等权计数；
    /// - Python 的内容词来自 jieba，这里来自 2-gram 滑窗（端侧无分词依赖）；
    /// - **BM25 命中的候选直接记 1.0**：FTS 的 trigram 命中本身就是「题面的原文片段逐字
    ///   出现在这条事实的 `facts_fts` 文本里」的证据，比逐词重算更强，也不必再把
    ///   整段 `seg` 捞出来比。非 BM25 候选（只由槽位计划进来的）才走逐词数。
    ///
    /// 两个口径的来源不同（一个来自 FTS、一个来自我们对 `slotLabel+value` 的重算），
    /// **同一个 `maxCov` 里可能混着这两路**——所以要读出「1.0 意味着至少有一条字面命中」，
    /// 而不能读成「覆盖率恰好等于 1」。它是参考量，**不参与任何判定**（判定仍是
    /// `slotConstraint`，见 O-17）。
    static func coverage(_ qtoks: [String], bmRank: Int?, fact: MemoryStore.Fact) -> Double {
        guard !qtoks.isEmpty else { return 0.0 }
        if bmRank != nil { return 1.0 }
        let text = fact.slotLabel + " " + fact.value
        var hit = 0
        for t in qtoks where text.contains(t) { hit += 1 }
        return Double(hit) / Double(qtoks.count)
    }

    // MARK: - 埋点：库外判定（成员资格）

    /// 库外判定：**问「这个槽位在不在这套闭集/这个库里」，不是问「像不像」**。
    ///
    /// 理由（`DevelopTools/rag/index/membership.py` 头注，2026-10-13 实测）：
    /// 字面覆盖率漏 300/300、语义余弦漏 291/300——任何文本相似度都分不开
    /// 「真槽位」与「看起来像真的重组」，因为硬负例的定义就是"很像、但那个组合没被实例化"。
    ///
    /// 判定链**每一环都是否决不是放行**（缺证据就弃权，弃权 ≠ 库外）：
    /// 1. `exact_not_instantiated`：题面**逐字**命中闭集标签，但库里没有那个槽位；
    /// 2. `compose_invalid`：题面凑得出「属性词 × 客体词」，但那个组合不在闭集里
    ///    （「我常去的书店」——闭集有咖啡馆没有书店）；
    /// 3. `qualifier_not_instantiated`：组合合法但带上题面里的**限定词**后闭集/库里没有；
    /// 4. `composed_not_instantiated`：组合合法、库里却没实例化。
    ///
    /// ⚠️ **本函数目前只被埋点调用，不参与判定**（生产检索结果不因它改变，见上面 `retrieve`
    /// 里那段说明）。它是「先把可观测量做出来，再决定要不要上线」的那一半。
    ///
    /// 相对 Python 参考实现**少两环**（报告缺口 G4，这里如实列出来，不假装有）：
    /// - `_label_coverage >= 0.45` 的**正面证据护栏**：Python 靠它避免组合式误杀
    ///   「逐字含真槽位标签」的查询。**没有它，环 1 的误杀面就是全量的**——
    ///   实测：`我的储物柜编号是多少` 会因「我」命中闭集标签 `我最近在换笔记本`
    ///   而判 `exact_not_instantiated`（离线量到逐字标签题误杀 15/200 = 7.5%）。
    /// - `strict_short_query` 可选路径（Python 侧默认关）。
    func membershipVeto(_ query: String) throws -> String? {
        guard options.relevanceGate, let tax = taxonomy else { return nil }
        let t = SlotResolver.normalize(query)

        // 环 1：逐字命中闭集标签，但库里没这个槽位。
        if let label = tax.longestLabel(in: t), let sid = tax.labelOf[label] {
            if try !store.slotIsInstantiated(sid) { return "exact_not_instantiated" }
        }

        // 环 2/3/4：同小句里凑出的「属性词 × 客体词」。
        let attrs = Self.queryAttrHits(t).sorted { $0.score > $1.score }
        let objs = SlotResolver.objectHits(t, tax: tax).sorted { $0.score > $1.score }
        guard let aid = attrs.first?.aid, let oid = objs.first?.oid else { return nil }
        guard let sid = tax.lookup(aid: aid, oid: oid) else { return "compose_invalid" }
        // 限定词（字面出现在题面里的那个）。
        let qualifier = SlotResolver.longestQualifier(t)
        if let qualifier, let sidQ = tax.lookup(aid: aid, oid: oid, qualifier: qualifier) {
            if try !store.slotIsInstantiated(sidQ) { return "qualifier_not_instantiated" }
        }
        if try !store.slotIsInstantiated(sid) { return "composed_not_instantiated" }
        return nil
    }

    /// 限定词标签（字面 + qid），**长标签优先**——避免「周末」压过「上周末」。
    /// 与 `factlib/taxonomy.py:QUALIFIERS` 同源，App 侧只在别处用得到"是不是限定词"这一件事。
    static let qualifierLabels: [(qid: String, label: String)] = [
        ("childhood_q", "小时候"), ("childhood_q", "童年"), ("recent_q", "最近"), ("trip_q", "出差时"),
        ("weekend_q", "周末"), ("holiday_q", "过节时"), ("broke_q", "手头紧的时候"),
        ("busy_q", "特别忙的时候"), ("student_q", "上学时"), ("rain_q", "下雨天"),
        ("sick_q", "生病的时候"), ("move_q", "刚搬家那阵"), ("job_q", "换工作以后"),
        ("alone_q", "一个人待着的时候"), ("happy_q", "心情好的时候"), ("tired_q", "累的时候"),
    ].sorted { $0.1.count > $1.1.count }
}
