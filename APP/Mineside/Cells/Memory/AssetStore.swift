import CryptoKit
import Foundation
import SQLite3

/// 资产记忆：图片/附件落库、去重、检索、用户反馈（`memory/asset_store.py` 的 Swift 镜像）。
///
/// 与事实层同库/同 `entity` 命名空间，靠四张表扩展：
/// `assets`（元数据）/ `asset_vec`（留给实例校验的多向量）/ `asset_fts`（trigram 全文）/
/// `asset_feedback`（用户确认 → 在线调阈）。
///
/// 检索口径：**结构化键优先 + FTS 兜底**——解析问句得到 (entity, topic, modality, temporal)，
/// 精确命中主体/主题的排前，被判过「不是」的资产默认不返回。
final class AssetStore {

    struct Hit {
        var assetId: String
        var entity: String
        var entityLabel: String
        var topic: String
        var modality: String
        var path: String
        var takenAt: String
        var sourceCase: String
        var score: Double
        var why: [String] = []
    }

    enum AddState: String { case new, newView = "new_view", dupSameSha = "dup_same_sha" }

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "mineside.asset.store")
    let path: String

    init(path: String) throws {
        self.path = path
        try open()
        try migrate()
    }

    deinit { sqlite3_close(db) }

    private func open() throws {
        if sqlite3_open(path, &db) != SQLITE_OK { throw MemoryError.open("资产库打开失败") }
        sqlite3_busy_timeout(db, 3000)
        try exec("PRAGMA journal_mode=WAL;")
    }

    private func migrate() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS assets(
          asset_id TEXT PRIMARY KEY, entity TEXT NOT NULL, entity_label TEXT,
          topic TEXT, modality TEXT NOT NULL, path TEXT, sha256 TEXT, phash TEXT,
          taken_at TEXT, msg_id TEXT, caption TEXT, index_line TEXT, confidence REAL,
          source_case TEXT, created_at TEXT);
        CREATE INDEX IF NOT EXISTS idx_assets_entity ON assets(entity);
        CREATE INDEX IF NOT EXISTS idx_assets_sha ON assets(sha256);
        CREATE TABLE IF NOT EXISTS asset_vec(
          asset_id TEXT, model TEXT, region TEXT, dim INT, vec BLOB,
          PRIMARY KEY(asset_id, model, region));
        CREATE TABLE IF NOT EXISTS asset_feedback(asset_id TEXT, verdict TEXT, at TEXT);
        CREATE VIRTUAL TABLE IF NOT EXISTS asset_fts USING fts5(
          asset_id UNINDEXED, text, tokenize='trigram');
        """)
    }

    // MARK: - 低层

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let m = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw MemoryError.sql(m)
        }
    }

    private func prepare(_ sql: String, _ bind: [String?]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw MemoryError.sql(String(cString: sqlite3_errmsg(db)))
        }
        for (i, v) in bind.enumerated() {
            if let v { sqlite3_bind_text(stmt, Int32(i + 1), v, -1, SQLITE_TRANSIENT) }
            else { sqlite3_bind_null(stmt, Int32(i + 1)) }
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

    private func query<T>(_ sql: String, _ bind: [String?] = [], row: (OpaquePointer) -> T) throws -> [T] {
        let stmt = try prepare(sql, bind)
        defer { sqlite3_finalize(stmt) }
        var out: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(row(stmt)) }
        return out
    }

    private static func text(_ s: OpaquePointer, _ c: Int32) -> String {
        guard let p = sqlite3_column_text(s, c) else { return "" }
        return String(cString: p)
    }

    private static func sha256(_ path: String) -> String {
        guard let data = FileManager.default.contents(atPath: path) else { return "" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 写入

    /// 落库一条资产；同 sha256 幂等返回已存在 id。
    func add(_ b: AssetBinder.Binding, path: String, takenAt: String? = nil, msgId: String = "",
             caption: String = "", sourceCase: String = "") throws -> (String, AddState) {
        try queue.sync {
            let sha = Self.sha256(path)
            let date = takenAt ?? Self.today()
            if let exist = try query("SELECT asset_id FROM assets WHERE sha256=?", [sha],
                                     row: { Self.text($0, 0) }).first {
                return (exist, .dupSameSha)
            }
            let sameView = try query("SELECT COUNT(*) FROM assets WHERE entity=? AND topic=?",
                                     [b.entity, b.topic], row: { Int(sqlite3_column_int($0, 0)) })
                .first ?? 0
            let aid = "a" + String(Self.sha256Hex(Data("\(b.entity)|\(sha)|\(date)".utf8)).prefix(12))
            try run("""
            INSERT OR REPLACE INTO assets(asset_id, entity, entity_label, topic, modality, path,
              sha256, phash, taken_at, msg_id, caption, index_line, confidence, source_case, created_at)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """, [String(aid), b.entity, b.entityLabel, b.topic, b.modality, path, sha, "",
                  date, msgId, caption.isEmpty ? b.indexLine : caption, b.indexLine,
                  String(b.confidence), sourceCase, Self.now()])
            try run("DELETE FROM asset_fts WHERE asset_id=?", [String(aid)])
            try run("INSERT INTO asset_fts(asset_id, text) VALUES(?,?)",
                    [String(aid), b.indexLine + " " + (caption.isEmpty ? b.indexLine : caption)])
            return (aid, sameView > 0 ? .newView : .new)
        }
    }

    func feedback(_ assetId: String, verdict: String) throws {
        _ = try queue.sync {
            try run("INSERT INTO asset_feedback VALUES(?,?,?)", [assetId, verdict, Self.now()])
        }
    }

    func rejected() throws -> Set<String> {
        Set(try query("SELECT asset_id FROM asset_feedback WHERE verdict='no'",
                      row: { Self.text($0, 0) }))
    }

    func count() throws -> Int {
        try query("SELECT COUNT(*) FROM assets", row: { Int(sqlite3_column_int($0, 0)) }).first ?? 0
    }

    // MARK: - 检索

    func search(_ query: String, limit: Int = 5) throws -> [Hit] {
        let q = AssetBinder.resolveQuery(query)
        let rejectedIds = try rejected()
        let rows = try self.query("SELECT * FROM assets", row: { r -> (String, [String: String]) in
            (Self.text(r, 0), ["entity": Self.text(r, 1), "label": Self.text(r, 2),
                               "topic": Self.text(r, 3), "modality": Self.text(r, 4),
                               "path": Self.text(r, 5), "taken": Self.text(r, 8),
                               "case": Self.text(r, 13)])
        })

        var ftsRank: [String: Int] = [:]
        let terms = Self.trigramTokens(query).filter { $0.count >= 3 }.prefix(8)
        if !terms.isEmpty {
            let expr = terms.map { "\"\($0)\"" }.joined(separator: " OR ")
            if let list = try? self.query("SELECT asset_id FROM asset_fts WHERE asset_fts MATCH ? LIMIT 50",
                                          [expr], row: { Self.text($0, 0) }) {
                for (i, aid) in list.enumerated() { ftsRank[aid] = i }
            }
        }

        var hits: [Hit] = []
        for (aid, r) in rows {
            if rejectedIds.contains(aid) { continue }
            var why: [String] = []
            // 核心分 = 主体或主题命中；模态只是筛选条件，单独命中不算匹配
            var core = 0.0
            if let e = q.entity, r["entity"] == e { core += 0.55; why.append("entity") }
            else if let e = q.entity, r["entity"]!.hasPrefix("pet:"), e.hasPrefix("pet:") {
                core += 0.15; why.append("entity_type")
            }
            if !q.topic.isEmpty, r["topic"] == q.topic { core += 0.30; why.append("topic") }
            // 角色隔离硬保证：核心分 0 → 排除（同 Python 口径）
            if core <= 0 { continue }
            var score = core
            if let m = q.modality, r["modality"] == m { score += 0.10; why.append("modality") }
            if let rank = ftsRank[aid] { score += max(0, 0.20 - 0.004 * Double(rank)); why.append("fts") }
            hits.append(Hit(assetId: aid, entity: r["entity"]!, entityLabel: r["label"]!,
                            topic: r["topic"]!, modality: r["modality"]!, path: r["path"]!,
                            takenAt: r["taken"]!, sourceCase: r["case"]!,
                            score: (score * 1000).rounded() / 1000, why: why))
        }
        return Array(hits.sorted { $0.score > $1.score }.prefix(limit))
    }

    /// `[图片证据]` 段：与 `[检索结果]` 并列，避免污染事实口径。
    func retrievalBlock(_ query: String, limit: Int = 3) throws -> String {
        let hits = try search(query, limit: limit)
        guard !hits.isEmpty else { return "[图片证据]\n（没有找到相关图片）" }
        let lines = hits.map { "\($0.entityLabel)【\($0.modality)】·\($0.takenAt)·匹配\(String(format: "%.2f", $0.score))" }
        return "[图片证据]\n" + lines.joined(separator: "\n")
    }

    /// 中文 3-gram + 英文/数字词（对齐 FTS5 trigram 口径）。
    static func trigramTokens(_ text: String) -> [String] {
        var out: [String] = []
        var buf = ""
        for ch in text {
            if let s = ch.unicodeScalars.first, s.value >= 0x4E00, s.value <= 0x9FFF {
                buf.append(ch)
                if buf.count >= 3 { out.append(String(buf.suffix(3))) }
            } else {
                buf = ""
                if ch.isLetter || ch.isNumber { out.append(String(ch)) }
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }

    private static func today() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai"); return f.string(from: Date())
    }

    private static func now() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai"); return f.string(from: Date())
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
