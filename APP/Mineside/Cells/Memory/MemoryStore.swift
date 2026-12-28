import Foundation
import SQLite3

/// 端侧长期记忆库（RAG 事实库）。
///
/// 与 `DevelopTools/rag`（Python 参考实现）**同一套 schema 与判定口径**：
/// - `facts` 事实表（fid/entity/slot/value/status/valid_from/superseded_by）
/// - `facts_fts` FTS5 虚表（trigram 分词，中文子串可直接命中，无需分词依赖）
/// - `slots` 槽位词典（槽位识别 + 查询加成）
///
/// 写入不变量（README §二 D-1）：
/// 1. 同一 `slot+entity` 同时刻只有 1 个 `current` 值；
/// 2. 新值写入时旧值转 `superseded`（保留历史，支持「记忆更新」类提问）；
/// 3. 记 `superseded_by` 形成版本链。
final class MemoryStore {

    struct Fact {
        var fid: String
        var entity: String          // user | selen | person:小林 | pet:咪咪
        var entityType: String      // user | selen | person | pet
        var domain: String
        var slot: String
        var slotLabel: String
        var value: String
        var status: String          // current | superseded
        var validFrom: String
        var supersededBy: String?
        var canonical: String
        var statements: String
    }

    struct Slot {
        var sid: String
        var label: String
        var domain: String
    }

    /// 事件层的一行（时间锚定的「经历」）。
    /// `characterId` **不进列**：一个角色一个库文件，角色身份由文件名隐含（与需求 §4.3 一致）。
    struct Event {
        var eid: String
        var at: String            // ISO 时间戳（事件层的第一性属性）
        var actor: String         // user | selen
        var text: String
        var sourceTurn: Int
        var kind: String          // 命中的时间锚，如「昨天」；空 = 无锚
        var embedding: Data?      // 留位：端侧向量检索接上后写这里；本层检索当前走 BM25
    }

    /// 摘要/episode 层的一行：同一段旧轮次的两种表示。
    /// - `text` 是结构化检索摘要（只进 FTS/BM25，不进渲染）；
    /// - `episodeText` 是完整原文 episode（重排与渲染的唯一来源）；
    /// - `slotsJSON` 是逐句抽出的主体/动作/客体/条件槽位。
    /// `coversTurns` 是给人看/给 UI 显示的形如 `1-8` 的区间。
    struct Summary {
        var sid: String
        var at: String
        var fromTurn: Int
        var toTurn: Int
        var coversTurns: String
        var text: String
        var episodeText: String = ""
        var userName: String = ""
        var assistantName: String = ""
        var slotsJSON: String = "[]"

        /// 旧库（或测试 fixture）只有 `text` 时，把 `text` 当作原文兼容；
        /// 新写入的原文统一走 `episodeText`，检索重排/渲染都只用这个字段。
        var rawEpisodeText: String { episodeText.isEmpty ? text : episodeText }
    }

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "mineside.memory.store")
    let path: String

    init(path: String) throws {
        self.path = path
        try open()
        try migrate()
    }

    deinit { sqlite3_close(db) }

    // MARK: - 打开与建表

    private func open() throws {
        if sqlite3_open(path, &db) != SQLITE_OK {
            throw MemoryError.open(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_busy_timeout(db, 3000)
        try exec("PRAGMA journal_mode=WAL;")
        try exec("PRAGMA synchronous=NORMAL;")
    }

    private func migrate() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS facts(
          fid TEXT PRIMARY KEY, entity TEXT NOT NULL, entity_type TEXT NOT NULL,
          domain TEXT, slot TEXT NOT NULL, slot_label TEXT NOT NULL, value TEXT NOT NULL,
          status TEXT NOT NULL DEFAULT 'current', valid_from TEXT, superseded_by TEXT,
          canonical TEXT, statements TEXT);
        CREATE INDEX IF NOT EXISTS idx_facts_slot ON facts(slot);
        CREATE INDEX IF NOT EXISTS idx_facts_entity ON facts(entity);
        CREATE INDEX IF NOT EXISTS idx_facts_status ON facts(status);
        CREATE TABLE IF NOT EXISTS slots(sid TEXT PRIMARY KEY, label TEXT NOT NULL, domain TEXT);
        """)
        if try !tableExists("facts_fts") {
            try exec("CREATE VIRTUAL TABLE facts_fts USING fts5(fid UNINDEXED, text, tokenize='trigram');")
        }
        // 事件层 / 摘要层。`embedding` 允许为 NULL——端侧向量检索还没接上，
        // 列先占位，免得接上时要迁移存量库。
        try exec("""
        CREATE TABLE IF NOT EXISTS events(
          eid TEXT PRIMARY KEY, at TEXT NOT NULL, actor TEXT NOT NULL, text TEXT NOT NULL,
          source_turn INTEGER NOT NULL DEFAULT 0, kind TEXT, embedding BLOB);
        CREATE INDEX IF NOT EXISTS idx_events_at ON events(at);
        CREATE TABLE IF NOT EXISTS summaries(
          sid TEXT PRIMARY KEY, at TEXT NOT NULL, from_turn INTEGER NOT NULL,
          to_turn INTEGER NOT NULL, covers_turns TEXT NOT NULL, text TEXT NOT NULL,
          episode_text TEXT NOT NULL DEFAULT '', user_name TEXT NOT NULL DEFAULT '',
          assistant_name TEXT NOT NULL DEFAULT '', slots_json TEXT NOT NULL DEFAULT '[]');
        CREATE INDEX IF NOT EXISTS idx_summaries_to ON summaries(to_turn);
        -- `rounds` 是**封存前的临时原文缓冲**：封存后原文转入 episode_text，不再占 rounds。
        CREATE TABLE IF NOT EXISTS rounds(
          turn INTEGER PRIMARY KEY, user_text TEXT NOT NULL, assistant_text TEXT NOT NULL,
          at TEXT NOT NULL DEFAULT '');
        CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        """)
        if try !tableExists("events_fts") {
            try exec("CREATE VIRTUAL TABLE events_fts USING fts5(eid UNINDEXED, text, tokenize='trigram');")
        }
        if try !tableExists("summaries_fts") {
            try exec("CREATE VIRTUAL TABLE summaries_fts USING fts5(sid UNINDEXED, text, tokenize='trigram');")
        }
        // Append-only migration for existing databases: old rows keep legacy text fallback.
        try ensureColumn(table: "summaries", name: "episode_text", definition: "TEXT NOT NULL DEFAULT ''")
        try ensureColumn(table: "summaries", name: "user_name", definition: "TEXT NOT NULL DEFAULT ''")
        try ensureColumn(table: "summaries", name: "assistant_name", definition: "TEXT NOT NULL DEFAULT ''")
        try ensureColumn(table: "summaries", name: "slots_json", definition: "TEXT NOT NULL DEFAULT '[]'")
        try ensureColumn(table: "rounds", name: "at", definition: "TEXT NOT NULL DEFAULT ''")
    }

    private func ensureColumn(table: String, name: String, definition: String) throws {
        let cols = try query("PRAGMA table_info(\(table))") { Self.text($0, 1) }
        guard !cols.contains(name) else { return }
        try exec("ALTER TABLE \(table) ADD COLUMN \(name) \(definition)")
    }

    private func tableExists(_ name: String) throws -> Bool {
        let sql = "SELECT 1 FROM sqlite_master WHERE name=? LIMIT 1"
        return try query(sql, bind: [name]) { _ in true }.isEmpty == false
    }

    // MARK: - 低层执行

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw MemoryError.sql(msg)
        }
    }

    private func prepare(_ sql: String, _ bind: [String?]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw MemoryError.sql(String(cString: sqlite3_errmsg(db)))
        }
        for (i, v) in bind.enumerated() {
            let idx = Int32(i + 1)
            if let v { sqlite3_bind_text(stmt, idx, v, -1, SQLITE_TRANSIENT) }
            else { sqlite3_bind_null(stmt, idx) }
        }
        return stmt
    }

    @discardableResult
    private func run(_ sql: String, _ bind: [String?] = []) throws -> Int {
        let stmt = try prepare(sql, bind)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw MemoryError.sql(String(cString: sqlite3_errmsg(db)))
        }
        return Int(sqlite3_changes(db))
    }

    private func query<T>(_ sql: String, bind: [String?] = [],
                          row: (OpaquePointer) -> T) throws -> [T] {
        let stmt = try prepare(sql, bind)
        defer { sqlite3_finalize(stmt) }
        var out: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(row(stmt)) }
        return out
    }

    private static func text(_ stmt: OpaquePointer, _ col: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, col) else { return "" }
        return String(cString: c)
    }

    // MARK: - 写入

    /// 一次事实写入**对库做了什么**。埋点（`store` 段）要的三个数全在这里——
    /// 「写了 2 条」和「写了 2 条、其中 1 条是幂等重写、1 条顶掉了旧值」是两回事。
    struct WriteOutcome {
        var fid: String
        /// 这次真的产生了新行（不是同 fid 幂等重写）。
        var inserted: Bool
        /// 同 fid 已存在且值没变 → 这次只是幂等重写，库没有变化。
        var deduped: Bool
        /// 同 `slot+entity` 的旧 current 被转 superseded 的条数（版本链）。
        var superseded: Int
        var conflict: Bool { superseded > 0 }
        var layer: String { "fact" }
    }

    /// 幂等写入一条事实：同 `slot+entity` 的旧 current 自动转 superseded。
    ///
    /// 返回值是 `WriteOutcome` 而不是裸 fid —— 调用方（`MemoryContext.remember`）
    /// 要把「真写了 / 幂等重写 / 顶掉旧值」分开记进 `memory_trace.jsonl` 的 `store` 段。
    /// 判定逻辑一个字没改，只是把**已经算过的东西**带出来。
    @discardableResult
    func upsertOutcome(fid: String? = nil, entity: String, entityType: String, domain: String,
                       slot: String, slotLabel: String, value: String,
                       validFrom: String? = nil, statements: String = "",
                       source: String = "extract") throws -> WriteOutcome {
        try queue.sync {
            let now = validFrom ?? Self.isoDate(Date())
            let id = fid ?? Self.makeFid(slot: slot, entity: entity, value: value, date: now)
            let speaker = entityType == "selen" ? "助手Selen" : "用户"
            let sep = slotLabel.contains("的") ? "" : "的"
            let subject: String
            switch entityType {
            case "user", "selen": subject = "我"
            default: subject = String(entity.split(separator: ":").last ?? "")
            }
            let canonical = "\(speaker)：\(subject)\(sep)\(slotLabel)是\(value)"

            // 1) 旧值转历史（版本链）
            let olds = try query(
                "SELECT fid FROM facts WHERE slot=? AND entity=? AND status='current'",
                bind: [slot, entity]) { Self.text($0, 0) }
            var superseded = 0
            for old in olds where old != id {
                try run("UPDATE facts SET status='superseded', superseded_by=? WHERE fid=?", [id, old])
                superseded += 1
            }
            // 「这次是幂等重写吗」：写之前同 fid 的行在不在、值一不一样。
            // 必须在 INSERT 之前问——之后它必然在，就分不出「本来就有一条」和「刚插进去的」。
            let priorValue = try query("SELECT value FROM facts WHERE fid=?", bind: [id]) {
                Self.text($0, 0)
            }.first
            let inserted = priorValue == nil
            // 「幂等重写」= 这一行的值**一个字都没变**。`// 1) 旧值转历史` 那圈已经把
            // value 改掉的行先转成了 superseded（`UPDATE` 只动 status，不改 value），
            // 所以这里"值相同"就等价于"这次写入没有改变库里任何东西"。
            //
            // ⚠️ 它**不是**「值没变但状态翻回来了」那种重活：fid 的种子是
            // `(slot, entity, value, date)`，date 不同就是另一个 fid → 那时 `inserted == true`，
            // 走的是正常"新版本"路径。所以只有调用方**显式传 fid** 才可能撞上"值同、状态变"，
            // 而全仓没有这样的调用方（`upsert(fid:)` 零调用点）。
            let deduped = priorValue == value
            // 2) 写入新 current（幂等）
            try run("""
            INSERT INTO facts(fid, entity, entity_type, domain, slot, slot_label, value,
                              status, valid_from, superseded_by, canonical, statements)
            VALUES(?,?,?,?,?,?,?,'current',?,NULL,?,?)
            ON CONFLICT(fid) DO UPDATE SET value=excluded.value, status='current',
              valid_from=excluded.valid_from, superseded_by=NULL,
              canonical=excluded.canonical, statements=excluded.statements
            """, [id, entity, entityType, domain, slot, slotLabel, value, now, canonical, statements])
            // 3) FTS（trigram 索引整句，含槽位标签与值）
            try run("DELETE FROM facts_fts WHERE fid=?", [id])
            try run("INSERT INTO facts_fts(fid, text) VALUES(?,?)",
                    [id, "\(canonical) \(slotLabel) \(value) \(statements)"])
            return WriteOutcome(fid: id, inserted: inserted, deduped: deduped, superseded: superseded)
        }
    }

    /// 向后兼容入口：只要 fid 的调用方（既有验收台、注入路径）一个字都不用改。
    @discardableResult
    func upsert(fid: String? = nil, entity: String, entityType: String, domain: String,
                slot: String, slotLabel: String, value: String,
                validFrom: String? = nil, statements: String = "", source: String = "extract") throws -> String {
        try upsertOutcome(fid: fid, entity: entity, entityType: entityType, domain: domain,
                          slot: slot, slotLabel: slotLabel, value: value, validFrom: validFrom,
                          statements: statements, source: source).fid
    }

    /// 批量灌槽位词典（3.5 万行）。复用一条 prepared statement + 单事务：
    /// 首次使用时每角色一次，走 `run()` 逐行 prepare/finalize 会慢一个数量级。
    func upsertSlots(_ slots: [Slot]) throws {
        guard !slots.isEmpty else { return }
        try queue.sync {
            let stmt = try prepare("INSERT INTO slots(sid,label,domain) VALUES(?,?,?) "
                                   + "ON CONFLICT(sid) DO UPDATE SET label=excluded.label, "
                                   + "domain=excluded.domain", ["", "", ""])
            defer { sqlite3_finalize(stmt) }
            try exec("BEGIN")
            for s in slots {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, s.sid, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, s.label, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, s.domain, -1, SQLITE_TRANSIENT)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw MemoryError.sql(String(cString: sqlite3_errmsg(db)))
                }
            }
            try exec("COMMIT")
        }
    }

    /// 把 WAL 并回主文件（`wal_checkpoint(TRUNCATE)`）。
    /// 用途：词典模板库要被**整文件复制**给新角色，复制前必须确保数据不在 WAL 侧。
    func checkpoint() throws {
        try queue.sync { try exec("PRAGMA wal_checkpoint(TRUNCATE);") }
    }

    // MARK: - 读取

    func allSlots() throws -> [Slot] {
        try query("SELECT sid,label,domain FROM slots") {
            Slot(sid: Self.text($0, 0), label: Self.text($0, 1), domain: Self.text($0, 2))
        }
    }

    func entityNames() throws -> [(name: String, entity: String)] {
        try query("SELECT DISTINCT entity FROM facts WHERE entity_type IN ('person','pet')") {
            let e = Self.text($0, 0)
            return (String(e.split(separator: ":").last ?? ""), e)
        }
    }

    func fact(fid: String) throws -> Fact? {
        try query("SELECT * FROM facts WHERE fid=?", bind: [fid]) { Self.fact(from: $0) }.first
    }

    /// FTS5 trigram BM25 检索（返回 fid + 原始 bm25 分数，越小越相关）。
    ///
    /// 中文没有词边界，且 trigram 分词器把查询当**子串**搜——直接拿整句问句去 MATCH 基本不命中。
    /// 所以把问句切成滑窗 3-gram 后 OR 起来，等价于「中文词面召回」，无需分词依赖。
    func search(_ text: String, expandedTerms: [String] = [], limit: Int) throws -> [(fid: String, bm25: Double)] {
        let terms = Self.trigrams(text)
        var out: [(fid: String, bm25: Double)]
        if terms.isEmpty {
            out = try searchLike(text, limit: limit)
        } else {
            let expr = terms.map { "\"\($0)\"" }.joined(separator: " OR ")
            do {
                out = try query(
                    "SELECT fid, bm25(facts_fts) AS s FROM facts_fts WHERE facts_fts MATCH ? "
                    + "ORDER BY s LIMIT ?", bind: [expr, String(limit)]) {
                    (Self.text($0, 0), sqlite3_column_double($0, 1))
                }
            } catch {
                out = try searchLike(text, limit: limit)
            }
        }
        if !expandedTerms.isEmpty, out.count < limit {
            var seen = Set(out.map(\.fid))
            let sql = "SELECT fid FROM facts WHERE instr(lower(slot_label || ' ' || value || ' ' || canonical || ' ' || statements), lower(?)) > 0 ORDER BY rowid DESC LIMIT ?"
            for term in expandedTerms where out.count < limit {
                for id in try expandedIDs(sql, term: term, limit: limit - out.count)
                where seen.insert(id).inserted {
                    out.append((fid: id, bm25: 1000.0 + Double(out.count)))
                    if out.count >= limit { break }
                }
            }
        }
        return out
    }

    /// 因果词表等扩展词的短词面补召回：单字词过不了 trigram FTS，只能做 substr 查找。
    private func expandedIDs(_ sql: String, term: String, limit: Int) throws -> [String] {
        guard limit > 0, !term.isEmpty else { return [] }
        return try query(sql, bind: [term, String(limit)]) { Self.text($0, 0) }
    }

    /// 查询 trigram 与摘要整词排序共用的英文停用词。
    static let englishQueryStopWords = Set("a an and are as at be been being by can could did do does for from had has have he her hers him his how i if in into is it its just me might more most my of on or our ours she should so that the their them then there these they this those through to too up us very was we were what when where which who will with would you your yours".split(separator: " ").map(String.init))

    /// 问句 → 去重 3-gram（最多 24 个）；拉丁语句优先取内容词，长问句不只取前缀。
    static func trigrams(_ q: String) -> [String] {
        let drop = Set("？?！!，,。.、；;：:（）()「」\"' \n\r\t")
        let chars = Array(q).filter { !drop.contains($0) }
        guard chars.count >= 3 else { return [] }

        func grams(_ input: [Swift.Character]) -> [String] {
            guard input.count >= 3 else { return [] }
            var seen = Set<String>()
            var out: [String] = []
            for i in 0...(input.count - 3) {
                let term = String(input[i..<(i + 3)])
                if seen.insert(term).inserted { out.append(term) }
            }
            return out
        }

        func spread(_ values: [String], limit: Int) -> [String] {
            guard limit > 0, values.count > limit else { return Array(values.prefix(max(0, limit))) }
            return (0..<limit).map { index in
                let position = Double(index) * Double(values.count - 1) / Double(limit - 1)
                return values[Int(position.rounded())]
            }
        }

        let rawTerms = grams(chars)
        // Preserve legacy retrieval when the 24-term cap would not truncate the query.
        guard rawTerms.count > 24 else { return rawTerms }

        func isASCIIWordCharacter(_ character: Swift.Character) -> Bool {
            guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else { return false }
            let value = scalar.value
            return (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value)
        }

        var tokenTerms: [String] = []
        var tokenSeen = Set<String>()
        var word: [Swift.Character] = []
        func flushWord() {
            if word.count >= 3 {
                let value = String(word)
                if !englishQueryStopWords.contains(value) {
                    for term in grams(word) where tokenSeen.insert(term).inserted {
                        tokenTerms.append(term)
                    }
                }
            }
            word.removeAll(keepingCapacity: true)
        }
        for character in q.lowercased() {
            if isASCIIWordCharacter(character) {
                word.append(character)
            } else {
                flushWord()
            }
        }
        flushWord()

        func isCJK(_ character: Swift.Character) -> Bool {
            character.unicodeScalars.contains { scalar in
                let value = scalar.value
                return (0x2E80...0x2FFF).contains(value)
                    || (0x3040...0x30FF).contains(value)
                    || (0x3100...0x312F).contains(value)
                    || (0x3130...0x318F).contains(value)
                    || (0x3400...0x9FFF).contains(value)
                    || (0xAC00...0xD7AF).contains(value)
                    || (0xF900...0xFAFF).contains(value)
                    || (0x20000...0x3134F).contains(value)
            }
        }
        var cjkRuns: [[Swift.Character]] = []
        var cjkRun: [Swift.Character] = []
        for character in chars {
            if isCJK(character) {
                cjkRun.append(character)
            } else if !cjkRun.isEmpty {
                cjkRuns.append(cjkRun)
                cjkRun.removeAll(keepingCapacity: true)
            }
        }
        if !cjkRun.isEmpty { cjkRuns.append(cjkRun) }

        guard !tokenTerms.isEmpty else { return spread(rawTerms, limit: 24) }
        // 内容词本身也可能溢出。此时覆盖整句的内容词，不再截掉后半句。
        guard !cjkRuns.isEmpty else { return spread(tokenTerms, limit: 24) }

        // 中英混合问句给两种文字各留一半名额；每段 CJK 先保留一个锚点。
        var out = Array(tokenTerms.prefix(12))
        var seen = Set(out)
        var cjkSeen = Set<String>()
        let cjkTerms = cjkRuns.flatMap(grams).reduce(into: [String]()) { terms, term in
            if cjkSeen.insert(term).inserted { terms.append(term) }
        }
        let runAnchors = cjkRuns.compactMap { grams($0).first }
        var selectedCJK: [String] = []
        var selectedCJKSet = Set<String>()
        for term in runAnchors + spread(cjkTerms, limit: 24) {
            if selectedCJK.count == 12 { break }
            if selectedCJKSet.insert(term).inserted { selectedCJK.append(term) }
        }
        for term in selectedCJK where seen.insert(term).inserted { out.append(term) }
        for term in tokenTerms.dropFirst(min(12, tokenTerms.count)) where out.count < 24 {
            if seen.insert(term).inserted { out.append(term) }
        }
        for term in spread(rawTerms, limit: 24) where out.count < 24 {
            if seen.insert(term).inserted { out.append(term) }
        }
        return out
    }

    /// 精确导入（保留 status/superseded_by，不做版本翻转）——用于初始库导入与对拍 fixture。
    func importFacts(_ facts: [Fact]) throws {
        try queue.sync {
            try exec("BEGIN")
            for f in facts {
                try run("""
                INSERT OR REPLACE INTO facts(fid, entity, entity_type, domain, slot, slot_label,
                  value, status, valid_from, superseded_by, canonical, statements)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                """, [f.fid, f.entity, f.entityType, f.domain, f.slot, f.slotLabel, f.value,
                      f.status, f.validFrom, f.supersededBy, f.canonical, f.statements])
                try run("DELETE FROM facts_fts WHERE fid=?", [f.fid])
                try run("INSERT INTO facts_fts(fid, text) VALUES(?,?)",
                        [f.fid, "\(f.canonical) \(f.slotLabel) \(f.value) \(f.statements)"])
            }
            try exec("COMMIT")
        }
    }

    private func searchLike(_ q: String, limit: Int) throws -> [(fid: String, bm25: Double)] {
        guard !q.isEmpty else { return [] }
        return try query("SELECT fid, 0.0 FROM facts WHERE canonical LIKE ? LIMIT ?",
                         bind: ["%\(q)%", String(limit)]) { (Self.text($0, 0), 1.0) }
    }

    func facts(fids: [String]) throws -> [Fact] {
        guard !fids.isEmpty else { return [] }
        let marks = Array(repeating: "?", count: fids.count).joined(separator: ",")
        return try query("SELECT * FROM facts WHERE fid IN (\(marks))", bind: fids) {
            Self.fact(from: $0)
        }
    }

    /// 最新的若干条 `current` 事实（只读面板用）。
    func factsCurrent(limit: Int = 50) throws -> [Fact] {
        try query("SELECT * FROM facts WHERE status='current' ORDER BY rowid DESC LIMIT ?",
                  bind: [String(limit)]) { Self.fact(from: $0) }
    }

    /// 全部事实，含已被覆盖的历史条目（闸门邻居判定用）。
    func factsAll(limit: Int = 100_000) throws -> [Fact] {
        try query("SELECT * FROM facts ORDER BY rowid DESC LIMIT ?",
                  bind: [String(limit)]) { Self.fact(from: $0) }
    }

    /// 按槽位取事实（检索器的「槽位计划」路径用）。`status` 为 nil 表示不限状态。
    func facts(slot: String, status: String? = nil) throws -> [Fact] {
        let sql = status == nil
            ? "SELECT * FROM facts WHERE slot=?"
            : "SELECT * FROM facts WHERE slot=? AND status=?"
        let bind: [String?] = status == nil ? [slot] : [slot, status]
        return try query(sql, bind: bind) { Self.fact(from: $0) }
    }

    private static func fact(from stmt: OpaquePointer) -> Fact {
        Fact(fid: text(stmt, 0), entity: text(stmt, 1), entityType: text(stmt, 2),
             domain: text(stmt, 3), slot: text(stmt, 4), slotLabel: text(stmt, 5),
             value: text(stmt, 6), status: text(stmt, 7), validFrom: text(stmt, 8),
             supersededBy: text(stmt, 9).isEmpty ? nil : text(stmt, 9),
             canonical: text(stmt, 10), statements: text(stmt, 11))
    }

    func count(status: String? = nil) throws -> Int {
        let sql = status == nil ? "SELECT COUNT(*) FROM facts" : "SELECT COUNT(*) FROM facts WHERE status=?"
        return try query(sql, bind: status.map { [$0] } ?? []) { Int(sqlite3_column_int($0, 0)) }.first ?? 0
    }

    /// 单值统计（验收/埋点用）。
    func queryCount(_ sql: String, _ bind: [String?] = []) throws -> Int {
        try query(sql, bind: bind) { Int(sqlite3_column_int($0, 0)) }.first ?? 0
    }

    /// 这个槽位**在这个库里**有没有被实例化（= 库外成员资格判定的那一环）。
    ///
    /// 注意与闭集查表的区别：闭集回答「语法上合法吗」，它回答「这个库里真有吗」。
    /// 两者不是一回事——闭集里有、库里没写过的槽位是**库外**。
    func slotIsInstantiated(_ sid: String) throws -> Bool {
        try queryCount("SELECT EXISTS(SELECT 1 FROM facts WHERE slot=?)", [sid]) > 0
    }

    // MARK: - 事件层

    /// 幂等写入一条经历。`eid` 相同则覆盖（同一轮重复写入不会翻倍）。
    @discardableResult
    func upsertEvent(_ e: Event) throws -> String {
        try queue.sync {
            try run("""
            INSERT INTO events(eid, at, actor, text, source_turn, kind, embedding)
            VALUES(?,?,?,?,?,?,?)
            ON CONFLICT(eid) DO UPDATE SET at=excluded.at, actor=excluded.actor,
              text=excluded.text, source_turn=excluded.source_turn, kind=excluded.kind
            """, [e.eid, e.at, e.actor, e.text, String(e.sourceTurn), e.kind, nil])
            try run("DELETE FROM events_fts WHERE eid=?", [e.eid])
            try run("INSERT INTO events_fts(eid, text) VALUES(?,?)", [e.eid, e.text])
            return e.eid
        }
    }

    func events(limit: Int = 50) throws -> [Event] {
        try query("SELECT eid,at,actor,text,source_turn,kind,embedding FROM events "
                  + "ORDER BY at DESC, rowid DESC LIMIT ?", bind: [String(limit)]) { Self.event(from: $0) }
    }

    func events(eids: [String]) throws -> [Event] {
        guard !eids.isEmpty else { return [] }
        let marks = Array(repeating: "?", count: eids.count).joined(separator: ",")
        return try query("SELECT eid,at,actor,text,source_turn,kind,embedding FROM events "
                         + "WHERE eid IN (\(marks))", bind: eids) { Self.event(from: $0) }
    }

    func eventCount() throws -> Int { try queryCount("SELECT COUNT(*) FROM events") }

    /// 事件层的 3-gram BM25 召回（与事实层同一个查不到就退化成 LIKE 的口径）。
    func searchEvents(_ text: String, expandedTerms: [String] = [], limit: Int) throws -> [(eid: String, bm25: Double)] {
        let terms = Self.trigrams(text)
        var out: [(eid: String, bm25: Double)]
        if terms.isEmpty {
            out = try query("SELECT eid, 0.0 FROM events WHERE text LIKE ? LIMIT ?",
                            bind: ["%\(text)%", String(limit)]) { (Self.text($0, 0), 1.0) }
        } else {
            let expr = terms.map { "\"\($0)\"" }.joined(separator: " OR ")
            do {
                out = try query(
                    "SELECT eid, bm25(events_fts) AS s FROM events_fts WHERE events_fts MATCH ? "
                    + "ORDER BY s LIMIT ?", bind: [expr, String(limit)]) {
                    (Self.text($0, 0), sqlite3_column_double($0, 1))
                }
            } catch {
                out = try query("SELECT eid, 0.0 FROM events WHERE text LIKE ? LIMIT ?",
                                bind: ["%\(text)%", String(limit)]) { (Self.text($0, 0), 1.0) }
            }
        }
        if !expandedTerms.isEmpty, out.count < limit {
            var seen = Set(out.map(\.eid))
            let sql = "SELECT eid FROM events WHERE instr(lower(text), lower(?)) > 0 ORDER BY at DESC, rowid DESC LIMIT ?"
            for term in expandedTerms where out.count < limit {
                for id in try expandedIDs(sql, term: term, limit: limit - out.count)
                where seen.insert(id).inserted {
                    out.append((eid: id, bm25: 1000.0 + Double(out.count)))
                    if out.count >= limit { break }
                }
            }
        }
        return out
    }

    private static func event(from stmt: OpaquePointer) -> Event {
        Event(eid: text(stmt, 0), at: text(stmt, 1), actor: text(stmt, 2), text: text(stmt, 3),
              sourceTurn: Int(sqlite3_column_int(stmt, 4)), kind: text(stmt, 5), embedding: nil)
    }

    // MARK: - 摘要层

    /// 记一轮原文（摘要层的输入）。逐字存——**压缩是在封存那一步做的，不是在这里**。
    func upsertRound(turn: Int, user: String, assistant: String, at: String = "") throws {
        try queue.sync {
            _ = try run("INSERT INTO rounds(turn, user_text, assistant_text, at) VALUES(?,?,?,?) "
                        + "ON CONFLICT(turn) DO UPDATE SET user_text=excluded.user_text, "
                        + "assistant_text=excluded.assistant_text, at=excluded.at",
                        [String(turn), user, assistant, at])
        }
    }

    func rounds(limit: Int = 1_000_000) throws -> [(turn: Int, user: String, assistant: String, at: String)] {
        try query("SELECT turn,user_text,assistant_text,at FROM rounds ORDER BY turn LIMIT ?",
                  bind: [String(limit)]) {
            (Int(sqlite3_column_int($0, 0)), Self.text($0, 1), Self.text($0, 2), Self.text($0, 3))
        }
    }

    func roundCount() throws -> Int { try queryCount("SELECT COUNT(*) FROM rounds") }

    /// 封存：已被摘要/episode 覆盖的缓冲原文删掉。完整原文在 `summaries.episode_text` 里。
    func deleteRounds(upTo turn: Int) throws {
        try queue.sync { _ = try run("DELETE FROM rounds WHERE turn <= ?", [String(turn)]) }
    }

    @discardableResult
    func upsertSummary(_ s: Summary) throws -> String {
        try queue.sync {
            try run("""
            INSERT INTO summaries(sid, at, from_turn, to_turn, covers_turns, text,
                                  episode_text, user_name, assistant_name, slots_json)
            VALUES(?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(sid) DO UPDATE SET at=excluded.at, from_turn=excluded.from_turn,
              to_turn=excluded.to_turn, covers_turns=excluded.covers_turns, text=excluded.text,
              episode_text=excluded.episode_text, user_name=excluded.user_name,
              assistant_name=excluded.assistant_name, slots_json=excluded.slots_json
            """, [s.sid, s.at, String(s.fromTurn), String(s.toTurn), s.coversTurns, s.text,
                  s.episodeText, s.userName, s.assistantName, s.slotsJSON])
            try run("DELETE FROM summaries_fts WHERE sid=?", [s.sid])
            // FTS/BM25 只索引结构化摘要（含说话人/轮次），不索引原文字段。
            try run("INSERT INTO summaries_fts(sid, text) VALUES(?,?)",
                    [s.sid, "\(s.coversTurns) \(s.userName) \(s.assistantName) \(s.text)"])
            return s.sid
        }
    }

    /// `limit` 给最**新**的几条（prompt 的近期原文 episode 块用；有界靠的就是这个裁断）。
    func summaries(limit: Int = 8) throws -> [Summary] {
        let rows = try query("SELECT sid,at,from_turn,to_turn,covers_turns,text,"
                             + "episode_text,user_name,assistant_name,slots_json FROM summaries "
                             + "ORDER BY to_turn DESC LIMIT ?", bind: [String(limit)]) { Self.summary(from: $0) }
        return rows.reversed()
    }

    func summaryCount() throws -> Int { try queryCount("SELECT COUNT(*) FROM summaries") }

    /// 摘要层的 3-gram BM25 召回（旧轮次内容仍能被问到的通道）。
    func searchSummaries(_ text: String, expandedTerms: [String] = [], limit: Int) throws -> [(sid: String, bm25: Double)] {
        let terms = Self.trigrams(text)
        var out: [(sid: String, bm25: Double)] = []
        if !terms.isEmpty {
            let expr = terms.map { "\"\($0)\"" }.joined(separator: " OR ")
            do {
                out = try query(
                    "SELECT sid, bm25(summaries_fts) AS s FROM summaries_fts WHERE summaries_fts MATCH ? "
                    + "ORDER BY s LIMIT ?", bind: [expr, String(limit)]) {
                    (Self.text($0, 0), sqlite3_column_double($0, 1))
                }
            } catch {
                out = []
            }
        }
        if !expandedTerms.isEmpty, out.count < limit {
            var seen = Set(out.map(\.sid))
            let sql = "SELECT sid FROM summaries WHERE instr(lower(text), lower(?)) > 0 ORDER BY to_turn DESC, rowid DESC LIMIT ?"
            for term in expandedTerms where out.count < limit {
                for id in try expandedIDs(sql, term: term, limit: limit - out.count)
                where seen.insert(id).inserted {
                    out.append((sid: id, bm25: 1000.0 + Double(out.count)))
                    if out.count >= limit { break }
                }
            }
        }
        return out
    }

    func summary(sid: String) throws -> Summary? {
        try query("SELECT sid,at,from_turn,to_turn,covers_turns,text,"
                  + "episode_text,user_name,assistant_name,slots_json FROM summaries WHERE sid=?",
                  bind: [sid]) { Self.summary(from: $0) }.first
    }

    private static func summary(from stmt: OpaquePointer) -> Summary {
        Summary(sid: text(stmt, 0), at: text(stmt, 1), fromTurn: Int(sqlite3_column_int(stmt, 2)),
                toTurn: Int(sqlite3_column_int(stmt, 3)), coversTurns: text(stmt, 4), text: text(stmt, 5),
                episodeText: text(stmt, 6), userName: text(stmt, 7),
                assistantName: text(stmt, 8), slotsJSON: text(stmt, 9))
    }

    /// 结构化检索摘要的文本字节（N4 索引口径）。
    func summaryTextBytes() throws -> Int {
        try queryCount("SELECT COALESCE(SUM(LENGTH(text)),0) FROM summaries")
    }

    /// 完整原文 episode 的字节数（原文单独计账，不混入检索索引）。
    func episodeTextBytes() throws -> Int {
        try queryCount("SELECT COALESCE(SUM(LENGTH(episode_text)),0) FROM summaries")
    }

    /// 逐句槽位 JSON 的字节数。
    func slotsTextBytes() throws -> Int {
        try queryCount("SELECT COALESCE(SUM(LENGTH(slots_json)),0) FROM summaries")
    }

    /// `rounds` 表的文本字节。**单独一个方法**：这张表的列叫 `user_text/assistant_text`
    /// 而不是 `text`，用「按表名拼 SUM(LENGTH(text))」的通用写法会静默报错→返回 0，
    /// 于是「对照组原文有没有在涨」这件事看起来像没涨（本验收台踩过一次）。
    func roundsTextBytes() throws -> Int {
        try queryCount("SELECT COALESCE(SUM(LENGTH(user_text)+LENGTH(assistant_text)),0) FROM rounds")
    }

    /// 「总行数 × 字节」估算（需求 N4 允许的口径）：各层可见文本之和。
    /// **不含** FTS 索引与页开销——那两项与行数同阶增长，报告里另有整文件字节对照。
    func payloadBytes() throws -> Int {
        let facts = try queryCount(
            "SELECT COALESCE(SUM(LENGTH(canonical)+LENGTH(value)+LENGTH(slot_label)),0) FROM facts")
        let events = try queryCount("SELECT COALESCE(SUM(LENGTH(text)),0) FROM events")
        return facts + events + (try summaryTextBytes()) + (try episodeTextBytes())
            + (try slotsTextBytes()) + (try roundsTextBytes())
    }

    /// 推理索引（事实 + 事件 + 结构化摘要 + 未封存窗口）的字节数；
    /// 不含按设计线性保留的原文 episode 与逐句槽位归档。
    func indexPayloadBytes() throws -> Int {
        let facts = try queryCount(
            "SELECT COALESCE(SUM(LENGTH(canonical)+LENGTH(value)+LENGTH(slot_label)),0) FROM facts")
        let events = try queryCount("SELECT COALESCE(SUM(LENGTH(text)),0) FROM events")
        return facts + events + (try summaryTextBytes()) + (try roundsTextBytes())
    }

    // MARK: - 轮次计数

    /// 取下一个轮次号（1 起）。存在库里而不是内存里——进程重启后摘要的 `covers_turns`
    /// 不会从 1 重新开始，否则新旧摘要会撞区间。
    func nextTurn() throws -> Int {
        try queue.sync {
            let cur = try query("SELECT value FROM meta WHERE key='turn_count'") {
                Int(Self.text($0, 0)) ?? 0
            }.first ?? 0
            let next = cur + 1
            try run("INSERT INTO meta(key,value) VALUES('turn_count',?) "
                    + "ON CONFLICT(key) DO UPDATE SET value=excluded.value", [String(next)])
            return next
        }
    }

    // MARK: - 工具

    static func isoDate(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return f.string(from: d)
    }

    /// 事件/摘要层的时间戳口径：`yyyy-MM-dd HH:mm`（精确到分够用，且比秒短——层里每行都要存）。
    static func isoStamp(_ d: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return f.string(from: d)
    }

    static func makeFid(slot: String, entity: String, value: String, date: String) -> String {
        var hasher = Hasher()
        hasher.combine(slot); hasher.combine(entity); hasher.combine(value); hasher.combine(date)
        return "m" + String(format: "%016llx", UInt64(bitPattern: Int64(hasher.finalize())))
    }
}

enum MemoryError: LocalizedError {
    case open(String)
    case sql(String)

    var errorDescription: String? {
        switch self {
        case .open(let m): return "记忆库打开失败：\(m)"
        case .sql(let m): return "记忆库 SQL 错误：\(m)"
        }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
