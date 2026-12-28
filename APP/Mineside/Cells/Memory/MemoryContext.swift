import Foundation
import CryptoKit

// MARK: - 端侧词典（闭集槽位 / 客体表 / 值→客体 / 普通偏好扩展）

/// 端侧记忆层的词典资源。基础三份由 `APP/Tests/MemorySession/gen_memory_lexicon.py`
/// 从 `DevelopTools/rag` 的既有事实源导出；普通 `like` / `dislike` 槽位则从带哈希清单的
/// `profile_fields_v1.tsv` 投影，且必须与基础 34,854 槽闭集分开保存。
/// App 侧不手写、不按验收语料挑词，避免与 Python 侧键空间分叉。
///
/// - `slots_closed_set.tsv`：基础闭集槽位键空间。
/// - `memory_slot_extensions.tsv`：355 个普通喜欢／不喜欢槽位；不改变基础闭集。
/// - `objects_taxonomy.tsv`：客体词表，支撑「属性词 × 客体词」组合式消解。
/// - `value_align.tsv`：无歧义值 → 客体（苦瓜 → 蔬菜）。
final class MemoryTaxonomy {

    struct Slot {
        let sid: String
        let label: String
        let domain: String
        let aid: String        // 属性：like_most / hate_most / …
        let oid: String        // 客体：vegetable / game / …
        let qualifier: String  // 限定词：base / childhood_q / tired_q …
    }

    struct Obj {
        let oid: String
        let label: String
        let kind: String       // food / drink / place / activity / thing / media / …
        let domain: String
    }

    /// 资源目录覆盖（验收台 / 资源不在 bundle 时）。生产恒为 nil → 走 `Bundle.main`。
    static var resourceDirectory: URL?

    /// 单例；五份词典资源缺任一 → nil（记忆层整体降级为「不可用」，不影响聊天）。
    static let shared: MemoryTaxonomy? = MemoryTaxonomy()

    /// 加载失败的原因（诊断用；null 表示成功）。
    static private(set) var loadFailure: String?

    let bySid: [String: Slot]
    let labelOf: [String: String]
    /// 标签按长度降序（最长匹配优先，避免「蔬菜」抢走「最讨厌的蔬菜」）。
    let labelsByLength: [String]
    private let labelsByFirstChar: [String: [String]]
    let objectsByOid: [String: Obj]
    /// 客体词 → oid（同一标签对应多个 oid 时保留全部，调用方自行判歧义）。
    let objectsByLabel: [String: [String]]
    private let valueOwner: [String: String]
    private let valueOwnerByFirstChar: [String: [(value: String, oid: String)]]

    // MARK: 加载

    private init?() {
        guard let slotsURL = Self.find("slots_closed_set", "tsv"),
              let objectsURL = Self.find("objects_taxonomy", "tsv"),
              let valuesURL = Self.find("value_align", "tsv"),
              let extensionsURL = Self.find("memory_slot_extensions", "tsv"),
              let extensionsManifestURL = Self.find("memory_slot_extensions.manifest", "json") else {
            Self.loadFailure = "词典资源缺失（查 Bundle.main 里是否打包了 *.tsv / 扩展 manifest）"
            return nil
        }
        guard let slotsText = Self.read(slotsURL),
              let objectsText = Self.read(objectsURL),
              let valuesText = Self.read(valuesURL),
              let extensionsText = Self.read(extensionsURL),
              let slotsData = try? Data(contentsOf: slotsURL),
              let extensionsData = try? Data(contentsOf: extensionsURL),
              let extensionsManifestData = try? Data(contentsOf: extensionsManifestURL),
              let manifest = (try? JSONSerialization.jsonObject(with: extensionsManifestData)) as? [String: Any] else {
            Self.loadFailure = "词典资源读取失败"
            return nil
        }
        guard manifest["format"] as? Int == 1,
              manifest["kind"] as? String == "memory_slot_extensions",
              manifest["columns"] as? [String] == ["sid", "label", "domain"],
              manifest["count"] as? Int == 355,
              manifest["source_slot_count"] as? Int == 34854,
              manifest["attributes"] as? [String] == ["dislike", "like"],
              manifest["source_slot_sha256"] as? String == Self.sha256(slotsData),
              manifest["output_sha256"] as? String == Self.sha256(extensionsData) else {
            Self.loadFailure = "普通偏好槽位扩展 manifest / SHA-256 校验失败"
            return nil
        }

        var bySid: [String: Slot] = [:]
        var labelOf: [String: String] = [:]
        for line in slotsText.split(separator: "\n") {
            let c = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard c.count >= 3 else { continue }
            let sid = c[0], label = c[1]
            guard !label.isEmpty else { continue }
            // sid = aid.oid@qualifier。aid 与 oid 都不含 '.' / '@'，故按首个 '.' 和 '@' 切。
            guard let dot = sid.firstIndex(of: "."), let at = sid.firstIndex(of: "@") else { continue }
            let aid = String(sid[sid.startIndex..<dot])
            let oid = String(sid[sid.index(after: dot)..<at])
            let qual = String(sid[sid.index(after: at)...])
            bySid[sid] = Slot(sid: sid, label: label, domain: c[2],
                              aid: aid, oid: oid, qualifier: qual)
            labelOf[label] = sid       // 闭集内标签唯一（生成脚本的 stats 断言 n_ambiguous_labels=0）
        }
        guard bySid.count == 34854 else {
            Self.loadFailure = "基础闭集槽位数与冻结口径不符：\(bySid.count)"
            return nil
        }
        let extensionLines = extensionsText.split(separator: "\n")
        guard extensionLines.count == 355 else {
            Self.loadFailure = "普通偏好槽位扩展行数不符：\(extensionLines.count)"
            return nil
        }
        for line in extensionLines {
            let c = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard c.count == 3, !c[0].isEmpty, !c[1].isEmpty, c[2] != "事件",
                  let dot = c[0].firstIndex(of: "."),
                  let at = c[0].firstIndex(of: "@"), dot < at else {
                Self.loadFailure = "普通偏好槽位扩展含有非法行"
                return nil
            }
            let sid = c[0]
            let aid = String(sid[sid.startIndex..<dot])
            let oid = String(sid[sid.index(after: dot)..<at])
            let qualifier = String(sid[sid.index(after: at)...])
            guard ["like", "dislike"].contains(aid), qualifier == "base",
                  sid == "\(aid).\(oid)@\(qualifier)",
                  bySid[sid] == nil, labelOf[c[1]] == nil else {
                Self.loadFailure = "普通偏好槽位扩展有错误 SID 或重复键/标签：\(sid)"
                return nil
            }
            bySid[sid] = Slot(sid: sid, label: c[1], domain: c[2],
                              aid: aid, oid: oid, qualifier: qualifier)
            labelOf[c[1]] = sid
        }

        var objectsByOid: [String: Obj] = [:]
        var objectsByLabel: [String: [String]] = [:]
        for line in objectsText.split(separator: "\n") {
            let c = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard c.count >= 4 else { continue }
            let o = Obj(oid: c[0], label: c[1], kind: c[2], domain: c[3])
            objectsByOid[o.oid] = o
            objectsByLabel[o.label, default: []].append(o.oid)
        }

        var valueOwner: [String: String] = [:]
        for line in valuesText.split(separator: "\n") {
            let c = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard c.count >= 2 else { continue }
            valueOwner[c[0]] = c[1]
        }

        var valueBuckets: [String: [(value: String, oid: String)]] = [:]
        for (value, oid) in valueOwner {
            guard let first = value.first else { continue }
            valueBuckets[String(first), default: []].append((value, oid))
        }
        for key in valueBuckets.keys {
            valueBuckets[key]?.sort { $0.value.count > $1.value.count }
        }

        guard !bySid.isEmpty, !objectsByOid.isEmpty else {
            Self.loadFailure = "词典资源解析后为空"
            return nil
        }

        self.bySid = bySid
        self.labelOf = labelOf
        let byLen = labelOf.keys.sorted { $0.count > $1.count }
        self.labelsByLength = byLen
        // 首字索引：34,854 条标签逐个 `contains` 太慢，按标签首字分桶后只测相关桶。
        var buckets: [String: [String]] = [:]
        for label in byLen { buckets[String(label.prefix(1)), default: []].append(label) }
        self.labelsByFirstChar = buckets
        self.objectsByOid = objectsByOid
        self.objectsByLabel = objectsByLabel
        self.valueOwner = valueOwner
        self.valueOwnerByFirstChar = valueBuckets
        Self.loadFailure = nil
        NSLog("[MemoryTaxonomy] 装载 slots=\(bySid.count) objects=\(objectsByOid.count) values=\(valueOwner.count)")
    }

    private static func find(_ name: String, _ ext: String) -> URL? {
        if let dir = resourceDirectory {
            let url = dir.appendingPathComponent("\(name).\(ext)")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return Bundle.main.url(forResource: name, withExtension: ext)
    }

    private static func read(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 查询

    /// 按 (属性, 客体, 限定词) 组装 sid 并做**闭集判定**；非法组合返回 nil（= 弃权，不编造）。
    func lookup(aid: String, oid: String, qualifier: String = "base") -> String? {
        let q = qualifier.isEmpty ? "base" : qualifier
        let sid = "\(aid).\(oid)@\(q)"
        return bySid[sid] != nil ? sid : nil
    }

    func slot(_ sid: String) -> Slot? { bySid[sid] }

    /// 值 → 客体（无歧义值才有映射）。「苦瓜」→ "vegetable"。
    func object(ofValue value: String) -> String? { valueOwner[value] }

    /// 文本中出现的无歧义词典值，供多语句式用已知值反查客体。
    func valueHits(in text: String) -> [(value: String, oid: String)] {
        var seen = Set<String>()
        var hits: [(value: String, oid: String)] = []
        for character in text where seen.insert(String(character)).inserted {
            for candidate in valueOwnerByFirstChar[String(character)] ?? []
            where text.contains(candidate.value) {
                hits.append(candidate)
            }
        }
        return hits.sorted { $0.value.count > $1.value.count }
    }

    /// 属性 × 客体 kind × 限定词 → 该组合下闭集里的全部槽位。
    /// 用于「问题里没点客体名、只给了类别」的场景（"我不吃什么" → hate_most × food）。
    func slots(aid: String, kinds: Set<String>, qualifier: String = "base") -> [Slot] {
        guard !kinds.isEmpty else { return [] }
        var out: [Slot] = []
        for o in objectsByOid.values where kinds.contains(o.kind) {
            if let sid = lookup(aid: aid, oid: o.oid, qualifier: qualifier),
               let s = bySid[sid] {
                out.append(s)
            }
        }
        return out
    }

    /// 文本里出现的最长闭集标签（None = 没有原样命中）。
    func longestLabel(in text: String) -> String? {
        var seen = Set<String>()
        var best: String?
        var bestLen = 0
        for ch in text where seen.insert(String(ch)).inserted {
            for label in labelsByFirstChar[String(ch)] ?? [] where label.count > bestLen && text.contains(label) {
                best = label
                bestLen = label.count
            }
        }
        return best
    }
}

// MARK: - 记忆层策略（可注入：验收台的对照组与反例自检都从这里开关）

/// 记忆层的可调项。**生产恒用 `.default`**；验收台用别的值是刻意的对照/反例。
///
/// 每一项都对应一条判据，缺了它那条判据就没法证明「能红」：
/// - `summarize` 关 → 旧轮次不封存 → 「长程 prompt 有界」「库增长有界」必须红；
/// - `windowRounds` 撑起 prompt 里「近窗口原文」那部分的上界；
/// - `summariesInBlock` 撑起「摘要（旧）」那部分的上界（条数固定 = 与轮数无关）；
/// - `writeEvents` 关 → 事件层无写入 → 「经历能召回」必须红。
struct MemoryPolicy {
    /// 近窗口保留多少轮**原文**（其余进摘要）。
    var windowRounds: Int = 8
    /// prompt 的「摘要（旧）」块最多带几条（0 = 不带）。
    var summariesInBlock: Int = 3
    /// 检索段紧凑模式：摘要只渲染最相关的片段，事件只保留时间/稀疏槽位回退。
    var compactRetrieval: Bool = true
    /// 是否做逐层摘要压缩（关掉 = 旧轮次留在 `rounds` 表里不封存）。
    var summarize: Bool = true
    /// 是否写事件层。
    var writeEvents: Bool = true
    /// 压缩策略常量（窗口/块大小/每行上限）。
    var summarizer: MemorySummarizer = MemorySummarizer()

    static let `default` = MemoryPolicy()

    /// **对照组**：把压缩整件事关掉——旧轮次既不压成摘要、也不退出窗口，
    /// prompt 的 `<记忆>` 块因此**随轮数线性增长**。
    /// 这是「没有这个功能」时系统的自然形态，不是为凑判据捏出来的形态。
    static var controlNoCompression: MemoryPolicy {
        var p = MemoryPolicy()
        p.summarize = false
        p.summariesInBlock = 0
        p.windowRounds = 1_000_000        // 窗口 = 全量历史
        return p
    }
}

// MARK: - 记忆层门面

/// 端侧记忆层门面：写入（抽取+版本链）→ 检索 → 组装 `[检索结果]` → 部署 prompt。
///
/// 使用（端侧真实路径）：
/// ```swift
/// let ctx = try MemoryContext(characterId: character.id)
/// let prompt = try ctx.preparePrompt(rounds: window, question: userText)   // 读了就答
/// ... 拿到回答后 ...
/// try ctx.remember(userText: userText, reply: replyText)                   // 答了就记
/// ```
///
/// 设计约定（与 `DevelopTools/rag/README.md` 一致）：
/// - 检索段 5 条 / 200 tok（实测最优操作点 D-2）；
/// - 命中为空走诚实负分支「（本轮无相关检索结果）」，绝不编造；
/// - 写入走规则抽取（D-3），版本冲突由库层转 superseded（D-1）。
final class MemoryContext {

    let store: MemoryStore
    let retriever: MemoryRetriever
    let assets: AssetStore
    private let extractor: FactExtractor
    private let options: MemoryRetriever.Options
    let policy: MemoryPolicy
    /// 说话人名字（可显式传入；未传时从对话称呼语推断并随摘要/episode 行持久化）。
    private var userName: String?
    private var assistantName: String?
    /// 低信息量事件等待窗口：只在内存里等后续轮次补全，不入库、不参与检索。
    private var pendingEvents: [EventExtractor.Pending] = []

    /// 验收台钩子：非 nil 时角色库根目录指向该目录。生产恒为 nil。
    static var rootOverride: URL?

    /// 事实库 db 路径：Application Support/Mineside/Memory/<characterId>.db
    static func defaultPath(characterId: UUID) throws -> String {
        let base: URL
        if let override = rootOverride {
            base = override
        } else {
            base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
                .appendingPathComponent("Mineside/Memory", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("\(characterId.uuidString).db").path
    }

    convenience init(characterId: UUID, options: MemoryRetriever.Options = MemoryRetriever.Options(),
                     policy: MemoryPolicy = .default,
                     userName: String? = nil, assistantName: String? = nil) throws {
        try self.init(dbPath: Self.defaultPath(characterId: characterId), options: options, policy: policy,
                      userName: userName, assistantName: assistantName)
    }

    /// 记忆库目录（与 `defaultPath` 同一处）。
    private static func memoryDirectory() throws -> URL {
        if let override = rootOverride { return override }
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                           appropriateFor: nil, create: true)
            .appendingPathComponent("Mineside/Memory", isDirectory: true)
    }

    init(dbPath: String, options: MemoryRetriever.Options = MemoryRetriever.Options(),
         policy: MemoryPolicy = .default,
         userName: String? = nil, assistantName: String? = nil) throws {
        self.policy = policy
        self.userName = userName
        self.assistantName = assistantName
        // 新角色：能复制词典模板就复制（~10 ms），否则退回全量灌（~450 ms）。
        // 这一步必须在 MemoryStore 建库**之前**做——文件都建好了就没法整文件替换。
        do {
            try Self.materializeFromTemplate(dbPath: dbPath)
        } catch {
            // 复制失败不致命：下面的 seedSlots 会全量灌一遍（慢但正确）。留日志免得悄悄慢下去。
            NSLog("[MemoryContext] 词典模板复制失败，回落全量灌入：\(error.localizedDescription)")
        }
        self.store = try MemoryStore(path: dbPath)
        self.assets = try AssetStore(path: dbPath.replacingOccurrences(of: ".db", with: ".assets.db"))
        self.options = options
        // 先灌槽位词典，再建检索器/抽取器——两者都在 init 里读 `slots`，顺序反了会拿到空表，
        // 「库只有 CLI 灌过」正是此前 App 侧写入空转的根因之一。
        try Self.seedSlots(into: store)
        self.retriever = try MemoryRetriever(store: store, options: options)
        let names = try store.entityNames().map {
            (name: $0.name, entity: $0.entity, type: $0.entity.contains("pet") ? "pet" : "person")
        }
        // 词典可用时不再把 3.5 万条槽位读进内存（检索/抽取都改走词典的首字索引）；
        // 只有「词典不可用的离线台」才需要从库里物化。
        let slots: [(sid: String, label: String, domain: String)] = MemoryTaxonomy.shared == nil
            ? try store.allSlots().map { (sid: $0.sid, label: $0.label, domain: $0.domain) }
            : []
        self.extractor = FactExtractor(slots: slots, names: names)
    }

    /// 把闭集词典灌进该角色的 `slots` 表（幂等：表非空就跳过）。
    /// 全量 34,854 行单事务写入实测约 0.45 秒——这是**兜底路径**，正常走模板复制。
    static func seedSlots(into store: MemoryStore) throws {
        // 用 COUNT(*) 判空，别把 3.5 万行读出来只为了看它是不是空的
        guard try store.queryCount("SELECT COUNT(*) FROM slots") == 0 else { return }
        guard let tax = MemoryTaxonomy.shared else {
            NSLog("[MemoryContext] 词典不可用（\(MemoryTaxonomy.loadFailure ?? "未知")）→ 写入路径将全程弃权")
            return
        }
        try store.upsertSlots(tax.bySid.values.map {
            MemoryStore.Slot(sid: $0.sid, label: $0.label, domain: $0.domain)
        })
    }

    // MARK: - 词典模板库（首次使用记忆只等一次）

    /// 词典模板库路径。文件名里带槽位数：词典换了就是另一个文件，旧模板自然失效。
    private static func templateURL(slotCount: Int) throws -> URL {
        let dir = try memoryDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("_dict_template_\(slotCount).db")
    }

    /// 若角色库尚不存在 → 用词典模板复制一份（含已灌好的 slots 表）。
    /// 模板缺失/读不到就静默返回，由 `seedSlots` 全量灌兜底。
    private static func materializeFromTemplate(dbPath: String) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: dbPath), let tax = MemoryTaxonomy.shared else { return }
        let tmpl = try templateURL(slotCount: tax.bySid.count)
        if !fm.fileExists(atPath: tmpl.path) {
            try buildTemplate(at: tmpl, tax: tax, siblingsIn: tmpl.deletingLastPathComponent())
        }
        guard fm.fileExists(atPath: tmpl.path) else { return }
        try fm.copyItem(atPath: tmpl.path, toPath: dbPath)
    }

    /// 建模板：在一个临时库里灌完词典 → checkpoint 把 WAL 并回主文件 → 改名就位。
    /// **必须先 checkpoint**：整文件复制会丢掉还留在 WAL 里没并回的数据。
    private static func buildTemplate(at url: URL, tax: MemoryTaxonomy,
                                      siblingsIn dir: URL) throws {
        // 先清旧模板（含上一个半成品），**必须在建临时文件之前**——
        // 否则「清掉所有 _dict_template_* 」会把自己正在写的 .building 一起删掉。
        if let entries = try? FileManager.default.contentsOfDirectory(at: dir,
                                                                      includingPropertiesForKeys: nil) {
            for e in entries where e.lastPathComponent.hasPrefix("_dict_template_") {
                try? FileManager.default.removeItem(at: e)
            }
        }
        let building = url.path + ".building"
        let store = try MemoryStore(path: building)
        try store.upsertSlots(tax.bySid.values.map {
            MemoryStore.Slot(sid: $0.sid, label: $0.label, domain: $0.domain)
        })
        try store.checkpoint()
        try FileManager.default.moveItem(atPath: building, toPath: url.path)
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: building + suffix) }
        NSLog("[MemoryContext] 词典模板库已建：\(url.lastPathComponent)（\(tax.bySid.count) 槽位）")
    }

    /// 检索 → 组装完整部署 prompt（`<记忆>` + `[检索结果]` + `[问题]`）。
    ///
    /// `<记忆>` 块自本轮起是**「近期原文 episode + 近窗口原文」**：历史只渲染完整原文，
    /// 结构化摘要永不进入 prompt。近期 episode 条数由 `policy.summariesInBlock` 固定，
    /// 近 `policy.windowRounds` 轮保留原文。
    func preparePrompt(rounds: [MemoryPrompt.Round], question: String) throws -> String {
        let hits = try retriever.retrieveContext(question, compact: policy.compactRetrieval)
        return MemoryPrompt.buildLayeredPrompt(summaries: try summariesForBlock(), rounds: rounds,
                                               question: question, hits: hits,
                                               tokenBudget: options.tokenBudget)
    }

    /// 同 `preparePrompt`，但把 `retrieve` 段的中间量填进本轮 trace。
    ///
    /// **顺序必须是「先检索 → 立刻读 `lastStats` → 再组装」**：`lastStats` 是
    /// `retriever` 的**上一次调用**的快照，中间只要再插一次别的 `retrieve*` 调用
    /// （`retrieveContext` 内部还会调 `retrieveEvents` / `retrieveSummaries`——
    /// 那两个**不写** `lastStats`，但别在这里加新的检索调用）就会串味。
    func preparePrompt(rounds: [MemoryPrompt.Round], question: String,
                       trace: MemoryTraceReporter?) throws -> String {
        let hits = try retriever.retrieveContext(question, compact: policy.compactRetrieval)
        if let trace, let stats = retriever.lastStats { trace.recordRetrieve(stats) }
        return MemoryPrompt.buildLayeredPrompt(summaries: try summariesForBlock(), rounds: rounds,
                                               question: question, hits: hits,
                                               tokenBudget: options.tokenBudget, trace: trace)
    }

    /// prompt 的「近期原文 episode」块最多带几条（条数由策略固定，不随轮数涨）。
    func summariesForBlock() throws -> [MemoryStore.Summary] {
        guard policy.summariesInBlock > 0 else { return [] }
        return try store.summaries(limit: policy.summariesInBlock)
    }

    /// 只取检索段（用于日志/埋点/调试面板）。
    func retrievalBlock(for question: String) throws -> String {
        MemoryPrompt.renderContextContent(try retriever.retrieveContext(question))
    }


    /// 写入一轮对话。四件事，顺序有意义：
    /// 1. **记原文**（摘要层的输入，封存时才删）；
    /// 2. 抽取 → **分类路由** → 事实层 / 事件层各落各的；
    /// 3. 附件 → 资产层（由带 `attachments` 的重载做）；
    /// 4. **封存**：退出近窗口的旧轮次压成摘要，原文从 `rounds` 删掉。
    ///
    /// `classifier` 是**反例注入点**（生产恒 nil，走确定性规则）。
    @discardableResult
    func remember(userText: String, replyText: String, turn: Int? = nil,
                  classifier: MemoryRouter.Classifier? = nil) throws -> Int {
        try remember(userText: userText, replyText: replyText, turn: turn,
                     classifier: classifier, recordedAt: nil)
    }

    @discardableResult
    func remember(userText: String, replyText: String, turn: Int? = nil,
                  classifier: MemoryRouter.Classifier? = nil, recordedAt: Date?) throws -> Int {
        let t = try turn ?? store.nextTurn()
        pendingEvents.removeAll { t - $0.sourceTurn > EventExtractor.pendingWindowTurns }
        // 历史回放传入会话时间；实时写入维持原来的本机时钟。
        let at = MemoryStore.isoStamp(recordedAt ?? Date())
        let validFrom = recordedAt.map(MemoryStore.isoDate)
        // 原文先落 `rounds`：封存时写入完整 episodeText 后才删。
        try store.upsertRound(turn: t, user: userText, assistant: replyText, at: at)

        var n = 0
        // 埋点（`extract` / `store` 两段）：**只读数，不动判定**。
        // 轮内没有 reporter 时（生产外的直接调用、离线对拍台）`trace` 恒 nil，这里全是 no-op。
        let trace = MemoryTrace.current
        for (text, speaker) in [(userText, FactExtractor.Speaker.user),
                                (replyText, FactExtractor.Speaker.assistant)] {
            let facts = extractor.extract(text, speaker: speaker)
            let actor = speaker == .assistant ? "selen" : "user"
            var event: MemoryStore.Event?
            var pendingHeld = false
            if policy.writeEvents {
                switch EventExtractor.extractWithStatus(text, speaker: speaker, at: at, sourceTurn: t) {
                case .event(let ev):
                    if !ev.kind.isEmpty {
                        // 新的具体事件覆盖同一主体的旧等待候选，避免陈旧空泛事件被无关话语补全。
                        pendingEvents.removeAll { $0.actor == ev.actor }
                        event = ev
                    } else {
                        event = ev
                        for idx in pendingEvents.indices where pendingEvents[idx].actor == ev.actor {
                            if let merged = EventExtractor.completePending(
                                pendingEvents[idx], with: text, speaker: speaker, at: at, sourceTurn: t) {
                                pendingEvents.remove(at: idx)
                                event = merged
                                break
                            }
                        }
                    }
                case .pending(let p):
                    pendingHeld = true
                    pendingEvents.removeAll { $0.actor == p.actor && $0.body == p.body }
                    pendingEvents.append(p)
                    if pendingEvents.count > 8 {
                        pendingEvents.removeFirst(pendingEvents.count - 8)
                    }
                case .none:
                    for idx in pendingEvents.indices where pendingEvents[idx].actor == actor {
                        if let merged = EventExtractor.completePending(
                            pendingEvents[idx], with: text, speaker: speaker, at: at, sourceTurn: t) {
                            pendingEvents.remove(at: idx)
                            event = merged
                            break
                        }
                    }
                }
            }
            // 无时间锚的永恒/习惯句若只是在重复闭集事实，优先事实层，避免同一句串两层。
            if let ev = event, ev.kind.isEmpty,
               facts.contains(where: { ev.text.contains($0.value) }) {
                event = nil
            }

            // 「这一句为什么没进事实层」——归因 1 的样本池就是它攒出来的。
            // 四种原因互斥且各有各的修法：弃权 / 闭集缺槽 / 走对另一层 / 路由判走。
            var wroteFact = false
            var routedAway = false

            // —— 事实候选：路由说它进事实层才写 ——
            for e in facts {
                let input = MemoryRouter.Input(text: text, speaker: speaker, slotAligned: true)
                let decision = MemoryRouter.route(input, classifier: classifier)
                // `layer` 记的是**路由判下来的那一层**，不是"抽出来时以为的层"——
                // 抽到但被路由判走时它是别的层（`MemoryRouter.Layer`），
                // 生产路径恒 `fact`（`slotAligned: true` ⇒ 路由第一条就是它）。
                trace?.recordExtracted(slot: e.slot, value: e.value,
                                       layer: decision.layer?.rawValue ?? "none")
                guard decision.layer == .fact else { routedAway = true; continue }
                let outcome = try store.upsertOutcome(entity: e.entity, entityType: e.entityType,
                                                      domain: e.domain, slot: e.slot,
                                                      slotLabel: e.slotLabel, value: e.value,
                                                      validFrom: validFrom)
                trace?.recordStoredFact(fid: outcome.fid, layer: outcome.layer,
                                        deduped: outcome.deduped, conflict: outcome.conflict)
                wroteFact = true
                n += 1
            }
            // —— 事件候选 ——
            var wroteEvent = false
            if let ev = event {
                let input = MemoryRouter.Input(text: text, speaker: speaker,
                                               slotAligned: false, timeAnchor: ev.kind)
                let decision = MemoryRouter.route(input, classifier: classifier)
                if decision.layer == .event {
                    try store.upsertEvent(ev)
                    trace?.recordStoredEvent(layer: "event")
                    wroteEvent = true
                } else if classifier != nil, decision.layer == .fact {
                    // 只有注入错路由才走得到：把经历当事实写进事实表 —— 正是「串层」的形态，
                    // 「不串层」判据必须因此变红。生产路径永不进入（classifier == nil）。
                    let stray = try store.upsertOutcome(entity: ev.actor, entityType: ev.actor,
                                                        domain: "event", slot: "raw.experience@base",
                                                        slotLabel: "经历原文", value: ev.text,
                                                        validFrom: validFrom)
                    trace?.recordStoredFact(fid: stray.fid, layer: "fact",
                                            deduped: stray.deduped, conflict: stray.conflict)
                    // **不加 `n += 1`**：原实现这里不计数（`n` 是"事实层写入条数"，
                    // 这条是串层写进来的，不是事实层的正常产出）。埋点照样记它——
                    // 于是这条注入路径上 `store.written` 会比 `memoryFacts` 大 1，
                    // 那个差值本身就是"串层发生了"的信号。生产路径永不进入（classifier == nil）。
                    wroteEvent = true
                }
            }
            if !wroteFact, !wroteEvent {
                // 归因 1（`extract.n == 0 && n_unmatched > 0`）的样本池。四因互斥，各有各的修法：
                //   skipped      —— 抽取器整体弃权（疑问句 / 过长 / 假设句）：本来就该弃权，不是缺陷；
                //   event_layer  —— 没抽到事实但命中了时间锚：走对了另一层，**也不是漏**；
                //   routedAway   —— 抽到了却被路由判走（只有注入错路由才出现）；
                //   noSlot       —— 两条路都走完没对上闭集槽位：**闭集缺口的正身**。
                let reason: MemoryTrace.UnmatchedReason
                if event != nil || pendingHeld { reason = .eventLayer }
                else if routedAway { reason = .routedAway }
                else if extractor.shouldSkip(text) { reason = .skipped }
                else { reason = .noSlot }
                trace?.recordUnmatched(text: text, reason: reason)
            }
        }
        if policy.summarize { try sealOldRounds(at: at) }
        return n
    }

    /// 封存：把退出近窗口的旧轮次压成摘要，并把原文从 `rounds` 表删掉。
    /// **这一步才是「长程不涨内存」**——不删原文的话，压出来的摘要只是额外负担。
    func sealOldRounds(at: String) throws {
        let drafts = try store.rounds().map {
            MemorySummarizer.Draft(round: $0.turn, user: $0.user, assistant: $0.assistant,
                                   at: $0.at)
        }
        guard !drafts.isEmpty else { return }
        let existing = try store.summaries(limit: 100_000)
        // 封存窗口取「策略窗口」与「prompt 窗口」里小的那个：prompt 只带最近 W 轮原文，
        // 超过 W 的旧轮次必须进入 episode/结构化摘要，不能静默丢段。
        var summarizer = policy.summarizer
        summarizer.windowRounds = min(summarizer.windowRounds, policy.windowRounds)
        let fresh = summarizer.compress(drafts, existing: existing, at: at,
                                        userName: userName, assistantName: assistantName)
        guard !fresh.isEmpty else { return }
        for s in fresh { try store.upsertSummary(s) }
        // 记住从本块推断出的真实说话人，后续块与回放尾部沿用。
        if let latest = fresh.last {
            if userName == nil || MemorySummarizer.isGenericName(userName ?? "") {
                userName = latest.userName
            }
            if assistantName == nil || MemorySummarizer.isGenericName(assistantName ?? "") {
                assistantName = latest.assistantName
            }
        }
        let coveredTo = (existing + fresh).map(\.toTurn).max() ?? 0
        try store.deleteRounds(upTo: coveredTo)
    }

    /// 当前记忆条数（UI 展示用）。
    /// 把窗口外尚未成块的轮次立即落成摘要（测试/回放清理尾部用）。
    func flushTrailingSummaryForReplay(at: String) throws {
        let existing = try store.summaries(limit: 100_000)
        let coveredTo = existing.map(\.toTurn).max() ?? 0
        let drafts = try store.rounds().map {
            MemorySummarizer.Draft(round: $0.turn, user: $0.user, assistant: $0.assistant,
                                   at: $0.at)
        }
        let lastRound = drafts.map(\.round).max() ?? 0
        let cutoff = lastRound - min(policy.summarizer.windowRounds, policy.windowRounds)
        let pending = drafts.filter { $0.round > coveredTo && $0.round <= cutoff }
            .sorted { $0.round < $1.round }
        guard let first = pending.first, let last = pending.last else { return }
        let names = MemorySummarizer.resolveNames(explicitUser: userName,
                                                   explicitAssistant: assistantName,
                                                   existing: existing, drafts: pending)
        let summary = MemorySummarizer.makeSummary(
            pending, at: last.at.isEmpty ? at : last.at, fromTurn: first.round, toTurn: last.round,
            userName: names.user, assistantName: names.assistant)
        try store.upsertSummary(summary)
        try store.deleteRounds(upTo: last.round)
    }

    func factCount() throws -> Int { try store.count(status: "current") }

    // MARK: 亲密度信号：主动披露次数（spec §6 第一条）

    /// 本轮用户输入里判出来的**主动披露个人信息次数**（`IntimacySignal.disclosure` 的分母）。
    ///
    /// ## 为什么判定在这里、不在状态块栈
    ///
    /// spec §6 的信号之一是「用户**主动披露**个人信息的次数」——「披露」= 抽出了一条
    /// **关于用户本人**的事实（记到 `user` 实体上）。判这个要闭集抽取器（拖进 SQLite 一整条链），
    /// 而 `StateBlockIntegration.swift` 必须只依赖 Foundation（三个验收台裸 `swiftc` 直编它）。
    /// 所以分工是：**记忆层判，状态块栈收**（`StateBlockTurnSignals.intimacySignals`）。
    ///
    /// ## 与 `remember` 的 `facts` 返回值差在哪（两个数不是一回事）
    ///
    /// `remember` 抽**user 与 assistant 两侧**，且数的是**落库条数**（路由判走的不算）。
    /// 这里只数 user 侧、且数的是**抽出来的条数** —— 亲密度看的是「用户说了多少关于自己的事」，
    /// 不是「库里多了几条」。合成一个数就会让「助手那句被抽到」也算进用户的披露。
    ///
    /// ## 为什么每轮只抽一次（不为了它多跑一遍抽取器）
    ///
    /// 本函数与 `remember(userText:replyText:)` 的抽取是**同一份输入上的同一次调用**：
    /// 调用方按
    /// 「`prepareTurn` 之前调 `userDisclosureCount(for: question)` → 喂给状态块；
    /// 流末 `remember` 再抽一次（写库路径不变）」的顺序用，两处抽的是同一句话。
    /// 多抽的那一遍是为了让状态块与写库**不必共享一次调用的时序**（写库在流末，
    /// 状态块在发送那一刻 —— 合成一次就得把库写入提前，那是另一条线的语义）。
    /// 抽取器是纯函数（无随机、无 I/O），重复调用同输入同输出，所以这个重复是**确定的**，不是漂移。
    func userDisclosureCount(for userText: String) -> Int {
        extractor.extract(userText, speaker: .user).filter { $0.entityType == "user" }.count
    }

    /// 资产条数（图片/附件）。
    func assetCount() throws -> Int { try assets.count() }

    /// 一轮对话 + 附件一起写入：文本走「抽取 → 分类路由」，附件走资产层。
    /// 返回 (抽出的事实数, 落库的资产数, 需要追问的问题)。
    @discardableResult
    func remember(userText: String, replyText: String, attachments: [String] = [],
                  turn: Int? = nil, classifier: MemoryRouter.Classifier? = nil) throws
        -> (facts: Int, assets: Int, clarify: [String]) {
        let nFacts = try remember(userText: userText, replyText: replyText, turn: turn,
                                  classifier: classifier)
        guard !attachments.isEmpty else { return (nFacts, 0, []) }
        var stored = 0
        var clarify: [String] = []
        let bindings = AssetBinder.bind(text: userText, nImages: attachments.count)
        for (i, b) in bindings.enumerated() where i < attachments.count {
            if b.needsClarify { clarify.append(b.clarifyQuestion) }
            // 附件是资产层的**唯一入口**：路由在这里判一次，判不中资产层就不落。
            let input = MemoryRouter.Input(text: userText, attachment: true)
            guard MemoryRouter.route(input, classifier: classifier).layer == .asset else { continue }
            _ = try assets.add(b, path: attachments[i], caption: "\(b.entityLabel) \(b.topic)")
            stored += 1
        }
        return (nFacts, stored, clarify)
    }

    /// 取本轮 `[图片证据]` 段（与 `[检索结果]` 并列）。
    func imageEvidence(for query: String, limit: Int = 3) throws -> String? {
        let block = try assets.retrievalBlock(query, limit: limit)
        return block.contains("（没有找到相关图片）") ? nil : block
    }
}
