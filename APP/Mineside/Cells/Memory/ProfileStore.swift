import Foundation
import SQLite3
import CryptoKit

/// One entry in an explicitly supplied closed profile catalog.
struct ProfileField: Equatable {
    let id: String
    let label: String
    let domain: String
    let aid: String
    let oid: String
    let qualifier: String

    /// Cardinality is shared by both profile kinds. Superlatives and settings
    /// like response length retain the existing one-current-value semantics.
    var isList: Bool {
        switch aid {
        case "like", "dislike", "good_at", "bad_at", "avoid": return true
        case "plain":
            return ["allergy_season", "color", "cuisine", "diet_habit", "education",
                    "family_tradition", "friend", "hobby", "pet_name", "skill", "sleep_issue",
                    "social_pressure", "sport", "symptom", "wanted_skill"].contains(oid)
        case "pref":
            return ["content_format", "content_genre", "content_language", "content_theme",
                    "delivery_format", "language", "purchase_channel", "tool_preference"].contains(oid)
        default: return false
        }
    }

    init(id: String, label: String, domain: String = "", aid: String = "",
         oid: String = "", qualifier: String = "") {
        self.id = id
        self.label = label
        self.domain = domain
        self.aid = aid
        self.oid = oid
        self.qualifier = qualifier
    }
}

enum ProfileKind: String {
    case role
    case user
}

/// An entity must already be resolved to an opaque, namespaced identity by the caller.
enum ProfileValue: Hashable {
    case literal(String)
    case entity(String)

    var text: String {
        switch self { case .literal(let s), .entity(let s): return s }
    }

    var kind: String {
        if case .entity = self { return "entity" }
        return "literal"
    }

    func normalized() throws -> ProfileValue {
        switch self {
        case .literal(let text):
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !value.contains("\0"), !ProfileSubject.containsPronoun(value) else {
                throw ProfileStoreError.invalidInput("literal contains unresolved pronoun or is empty")
            }
            return .literal(value)
        case .entity(let reference):
            guard let resolved = ProfileSubject.normalize(reference) else {
                throw ProfileStoreError.invalidInput("unresolved value entity")
            }
            return .entity(resolved)
        }
    }
}

enum ProfileOperation: String {
    case set, add, replace, remove
}

/// Supplied by the host for the authorized subject. Each message is
/// [messageID, speaker, original text], as in the episode benchmark.
struct ProfileEpisode: Codable {
    let id: String
    let messages: [[String]]

    func source(messageID: String, quote: String) throws -> String {
        guard [id, messageID, quote].allSatisfy(ProfileStore.nonBlank),
              !id.contains("#"), !messageID.contains("#"), (1...10).contains(messages.count),
              messages.allSatisfy({ $0.count == 3 }), Set(messages.map { $0[0] }).count == messages.count,
              let message = messages.first(where: { $0[0] == messageID }),
              message[2].range(of: quote, options: .literal) != nil else {
            throw ProfileStoreError.invalidInput("episode, message or quotation mismatch")
        }
        return id + "#" + messageID
    }
}

struct ProfileRecord: Equatable {
    let id: Int64
    let subject: String
    let fieldID: String
    let value: ProfileValue
    let sourceID: String
    let sourceQuote: String
    let observedAt: String
    let previousID: Int64?
    let operation: ProfileOperation
    let targetID: Int64?
    let agentID: String?
    let reason: String?
}

enum ProfileStoreError: Error, Equatable {
    case invalidInput(String)
    case invalidCatalog(String)
    case wrongDatabase
    case catalogMismatch
    case sqlite(String)
}

/// Normalization is local to the profile write boundary. Conversational
/// reference resolution must happen before a candidate reaches this module.
enum ProfileSubject {
    static func normalize(_ id: String) -> String? {
        guard id == id.trimmingCharacters(in: .whitespacesAndNewlines), !id.contains("\0"),
              let colon = id.firstIndex(of: ":") else { return nil }
        let namespace = String(id[..<colon]); var local = String(id[id.index(after: colon)...])
        guard !namespace.isEmpty, !local.isEmpty,
              namespace.range(of: "^[a-z][a-z0-9_-]*$", options: .regularExpression) != nil,
              local.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !local.contains(":"), !["unknown", "unresolved", "?"].contains(local.lowercased()) else { return nil }
        if namespace == "qq" {
            if local.hasSuffix(".0") { local = String(local.dropLast(2)) }
            guard local.range(of: "^[0-9]+$", options: .regularExpression) != nil else { return nil }
        } else if local != "me" && containsPronoun(local) {
            return nil
        }
        return "\(namespace):\(local)"
    }

    static func containsPronoun(_ value: String) -> Bool {
        let eastAsian = ["我", "你", "他", "她", "它", "咱", "您", "俺", "妳", "私", "僕", "彼", "あなた", "あたし"]
        if eastAsian.contains(where: value.contains) { return true }
        let english = #"(?i)(?<![A-Za-z])(?:i|me|my|mine|myself|you|your|yours|yourself|yourselves|he|him|his|himself|she|her|hers|herself|it|its|itself|we|us|our|ours|ourselves|they|them|their|theirs|themselves)(?![A-Za-z])"#
        return value.range(of: english, options: .regularExpression) != nil
    }
}


/// Fixed-schema, closed-catalog SQLite store. A role and user store must use
/// different files; a database is branded on creation and checked on reopen.
/// This unit does not resolve conversational references or claim host wiring.
final class ProfileStore {
    private var db: OpaquePointer?
    private let kind: ProfileKind
    private let owner: String?
    private let lock = NSRecursiveLock()
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    let databasePath: String

    init(path: String, kind: ProfileKind, fields: [ProfileField], owner: String? = nil) throws {
        self.databasePath = path
        self.kind = kind
        self.owner = owner
        guard !path.isEmpty, !path.contains("\0") else {
            throw ProfileStoreError.invalidInput("invalid database path")
        }
        let expectedDigest = try Self.catalogDigest(fields)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw ProfileStoreError.sqlite("cannot open database")
        }
        db = handle
        do {
            sqlite3_busy_timeout(handle, 3000)
            try execute("PRAGMA foreign_keys=ON")
            try execute("BEGIN IMMEDIATE")
            do {
                let hasMeta = try scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='profile_metadata'") == 1
                if hasMeta {
                    try verifyExisting(kind: kind, expectedDigest: expectedDigest)
                } else {
                    let n = try scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'")
                    guard n == 0 else { throw ProfileStoreError.wrongDatabase }
                    try initialize(kind: kind, fields: fields, digest: expectedDigest)
                }
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        } catch {
            sqlite3_close(handle)
            db = nil
            throw error
        }
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    func fieldCount() throws -> Int {
        lock.lock(); defer { lock.unlock() }
        return try scalarInt("SELECT COUNT(*) FROM profile_fields")
    }

    func field(id: String) throws -> ProfileField? {
        lock.lock(); defer { lock.unlock() }
        return try withStatement("SELECT id,label,domain,aid,oid,qualifier FROM profile_fields WHERE id=?") { stmt in
            try bind(id, to: stmt, index: 1)
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return nil }
            guard rc == SQLITE_ROW else { throw sqliteError() }
            return Self.fieldFromStatement(stmt)
        }
    }

    nonisolated static func nonBlank(_ s: String) -> Bool {
        !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !s.contains("\0")
    }

    func write(subject: String, fieldID: String, value: ProfileValue,
               sourceID: String, sourceQuote: String, observedAt: String) throws {
        try write(subject: subject, fieldID: fieldID, values: [value], sourceID: sourceID,
                  sourceQuote: sourceQuote, observedAt: observedAt)
    }

    /// One source may assert several values at once. Replaying the same
    /// source must reproduce the complete batch, including its quotation.
    func write(subject: String, fieldID: String, values: [ProfileValue],
               sourceID: String, sourceQuote: String, observedAt: String) throws {
        try commit(subject: subject, fieldID: fieldID, values: values, sourceID: sourceID,
                   quote: sourceQuote, observedAt: observedAt, edit: nil)
    }

    struct AgentEdit {
        let operation: ProfileOperation
        let targetID: Int64?
        let agentID: String
        let reason: String
    }

    /// Callers bind the subject, author and original episode outside model arguments.
    func edit(subject: String, fieldID: String, values: [ProfileValue], change: AgentEdit,
              episode: ProfileEpisode, messageID: String, quote: String, observedAt: String) throws {
        guard Self.nonBlank(change.agentID), Self.nonBlank(change.reason) else {
            throw ProfileStoreError.invalidInput("agent and reason required")
        }
        switch change.operation {
        case .add where change.targetID == nil && !values.isEmpty,
             .replace where change.targetID != nil && values.count == 1,
             .remove where change.targetID != nil && values.isEmpty:
            break
        default: throw ProfileStoreError.invalidInput("invalid operation, target or value count")
        }
        let source = try episode.source(messageID: messageID, quote: quote)
        try commit(subject: subject, fieldID: fieldID, values: values, sourceID: source,
                   quote: quote, observedAt: observedAt, edit: change)
    }

    private func commit(subject: String, fieldID: String, values: [ProfileValue],
                        sourceID: String, quote: String, observedAt: String, edit: AgentEdit?) throws {
        let subject = try canonicalSubject(subject)
        guard Self.nonBlank(sourceID), Self.nonBlank(fieldID), !quote.contains("\0"),
              let date = Self.parseTimestamp(observedAt) else {
            throw ProfileStoreError.invalidInput("invalid source, field or time")
        }
        var seen = Set<ProfileValue>()
        var batch = try values.map { try $0.normalized() }.filter { seen.insert($0).inserted }
        lock.lock(); defer { lock.unlock() }
        try execute("BEGIN IMMEDIATE")
        do {
            guard let field = try field(id: fieldID) else {
                throw ProfileStoreError.invalidInput("field is outside closed catalog")
            }
            let op = edit?.operation ?? (field.isList ? .add : .set)
            guard (op == .remove || !batch.isEmpty), field.isList || batch.count <= 1 else {
                throw ProfileStoreError.invalidInput("invalid cardinality")
            }
            let replay = try records(subject: subject, fieldID: fieldID, chronological: false,
                                     sourceID: sourceID).filter { $0.targetID == edit?.targetID }
            if !replay.isEmpty {
                guard (op == .remove || replay.map(\.value) == batch),
                      replay.allSatisfy({ row in
                          (row.operation == op || (edit == nil && row.operation == .set)) &&
                          row.agentID == edit?.agentID && row.reason == edit?.reason &&
                          row.sourceQuote.utf8.elementsEqual(quote.utf8) && row.observedAt == observedAt
                      }) else {
                    throw ProfileStoreError.invalidInput("source replay conflicts with existing record")
                }
            } else {
                if let edit {
                    let rows = try records(subject: subject, fieldID: fieldID, chronological: true)
                    let active = Self.current(rows, isList: field.isList)
                    if let last = rows.last, let timestamp = Self.parseTimestamp(last.observedAt), date < timestamp {
                        throw ProfileStoreError.invalidInput("edit predates current field history")
                    }
                    if let target = edit.targetID {
                        guard let old = active.first(where: { $0.id == target }) else {
                            throw ProfileStoreError.invalidInput("stale or foreign target; look up the field again")
                        }
                        if op == .remove {
                            batch = [old.value]
                        } else if active.contains(where: { $0.id != target && $0.value == batch[0] }) {
                            throw ProfileStoreError.invalidInput("replacement already present; remove the incorrect item")
                        }
                    } else if !field.isList && !active.isEmpty {
                        throw ProfileStoreError.invalidInput("use replace with the current targetID")
                    }
                }
                for (index, value) in batch.enumerated() {
                    try insert(subject: subject, fieldID: fieldID, value: value, sourceID: sourceID,
                               quote: quote, observedAt: observedAt, unix: date.timeIntervalSince1970,
                               operation: op, ordinal: index, edit: edit)
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func insert(subject: String, fieldID: String, value: ProfileValue, sourceID: String,
                        quote: String, observedAt: String, unix: Double, operation: ProfileOperation,
                        ordinal: Int, edit: AgentEdit?) throws {
        let previous = try predecessorID(subject: subject, fieldID: fieldID, observedUnix: unix)
        try withStatement("""
            INSERT INTO profile_records(subject,field_id,value_kind,value_text,source_id,source_quote,
                observed_at,observed_unix,previous_id,operation,ordinal,target_id,agent_id,reason)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """) { stmt in
            for (offset, text) in [subject, fieldID, value.kind, value.text, sourceID, quote, observedAt].enumerated() {
                try bind(text, to: stmt, index: Int32(offset + 1))
            }
            try bind(operation.rawValue, to: stmt, index: 10)
            if let edit {
                try bind(edit.agentID, to: stmt, index: 13)
                try bind(edit.reason, to: stmt, index: 14)
            }
            guard sqlite3_bind_double(stmt, 8, unix) == SQLITE_OK,
                  (previous.map { sqlite3_bind_int64(stmt, 9, $0) } ?? SQLITE_OK) == SQLITE_OK,
                  sqlite3_bind_int64(stmt, 11, Int64(ordinal)) == SQLITE_OK,
                  (edit?.targetID.map { sqlite3_bind_int64(stmt, 12, $0) } ?? SQLITE_OK) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_DONE else { throw sqliteError() }
        }
        let insertedID = sqlite3_last_insert_rowid(db)
        if let successor = try successorID(subject: subject, fieldID: fieldID,
                                           observedUnix: unix, insertedID: insertedID) {
            try withStatement("UPDATE profile_records SET previous_id=? WHERE id=?") { stmt in
                guard sqlite3_bind_int64(stmt, 1, insertedID) == SQLITE_OK,
                      sqlite3_bind_int64(stmt, 2, successor) == SQLITE_OK,
                      sqlite3_step(stmt) == SQLITE_DONE else { throw sqliteError() }
            }
        }
    }

    // Replay by observation time, then row ID. A v3 row is a snapshot, never
    // an addition. Retractions invalidate the value, including older duplicates.
    private static func current(_ rows: [ProfileRecord], isList: Bool) -> [ProfileRecord] {
        var live = [ProfileValue: ProfileRecord]()
        var values = [Int64: ProfileValue]()
        for row in rows {
            if !isList || row.operation == .set { live.removeAll() }
            if let id = row.targetID, let old = values[id] { live[old] = nil }
            values[row.id] = row.value
            if row.operation != .remove { live[row.value] = row }
        }
        return rows.filter { live[$0.value]?.id == $0.id }
    }

    /// Compatibility accessor for consumers expecting one latest record.
    func lookup(subject: String, fieldID: String) throws -> ProfileRecord? {
        try lookupAll(subject: subject, fieldID: fieldID).last
    }

    func lookupAll(subject: String, fieldID: String) throws -> [ProfileRecord] {
        try Self.current(records(subject: subject, fieldID: fieldID, chronological: true),
                         isList: field(id: fieldID)?.isList ?? false)
    }

    func history(subject: String, fieldID: String) throws -> [ProfileRecord] {
        try records(subject: subject, fieldID: fieldID, chronological: false)
    }

    private func records(subject: String, fieldID: String, chronological: Bool,
                         sourceID: String? = nil) throws -> [ProfileRecord] {
        let resolvedSubject = try canonicalSubject(subject)
        guard Self.nonBlank(fieldID) else { throw ProfileStoreError.invalidInput("invalid field") }
        lock.lock(); defer { lock.unlock() }
        let order = chronological ? "observed_unix,id" : "id"
        let filter = sourceID == nil ? "" : " AND source_id=?"
        return try withStatement("""
            SELECT id, subject, field_id, value_kind, value_text, source_id,
                   source_quote, observed_at, previous_id, operation, target_id, agent_id, reason
            FROM profile_records WHERE subject=? AND field_id=?\(filter) ORDER BY \(order)
            """) { stmt in
            try bind(resolvedSubject, to: stmt, index: 1)
            try bind(fieldID, to: stmt, index: 2)
            if let sourceID { try bind(sourceID, to: stmt, index: 3) }
            var result: [ProfileRecord] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw sqliteError() }
                let raw = Self.text(stmt, 4)
                let value: ProfileValue
                switch Self.text(stmt, 3) {
                case "literal": value = .literal(raw)
                case "entity": value = .entity(raw)
                default: throw ProfileStoreError.sqlite("invalid value kind")
                }
                guard let op = ProfileOperation(rawValue: Self.text(stmt, 9)) else {
                    throw ProfileStoreError.sqlite("invalid profile operation")
                }
                result.append(ProfileRecord(
                    id: sqlite3_column_int64(stmt, 0), subject: Self.text(stmt, 1),
                    fieldID: Self.text(stmt, 2), value: value,
                    sourceID: Self.text(stmt, 5), sourceQuote: Self.text(stmt, 6),
                    observedAt: Self.text(stmt, 7),
                    previousID: sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 8),
                    operation: op,
                    targetID: sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 10),
                    agentID: sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : Self.text(stmt, 11),
                    reason: sqlite3_column_type(stmt, 12) == SQLITE_NULL ? nil : Self.text(stmt, 12)
                ))
            }
            return result
        }
    }

    private func initialize(kind: ProfileKind, fields: [ProfileField], digest: String) throws {
        try execute("""
            CREATE TABLE profile_metadata(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE profile_fields(id TEXT PRIMARY KEY, label TEXT NOT NULL UNIQUE,
              domain TEXT NOT NULL, aid TEXT NOT NULL, oid TEXT NOT NULL, qualifier TEXT NOT NULL);
            """)
        try createRecords()
        try withStatement("INSERT INTO profile_metadata(key,value) VALUES(?,?)") { stmt in
            for (key, value) in [("format", "4"), ("kind", kind.rawValue), ("catalog_sha256", digest)] {
                sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                try bind(key, to: stmt, index: 1); try bind(value, to: stmt, index: 2)
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw sqliteError() }
            }
        }
        try withStatement("INSERT INTO profile_fields(id,label,domain,aid,oid,qualifier) VALUES(?,?,?,?,?,?)") { stmt in
            for field in fields {
                sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                try bind(field.id, to: stmt, index: 1); try bind(field.label, to: stmt, index: 2)
                try bind(field.domain, to: stmt, index: 3); try bind(field.aid, to: stmt, index: 4)
                try bind(field.oid, to: stmt, index: 5); try bind(field.qualifier, to: stmt, index: 6)
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw sqliteError() }
            }
        }
    }

    private func createRecords() throws {
        try execute("""
            CREATE TABLE profile_records(
              id INTEGER PRIMARY KEY, subject TEXT NOT NULL,
              field_id TEXT NOT NULL REFERENCES profile_fields(id),
              value_kind TEXT NOT NULL CHECK(value_kind IN ('literal','entity')),
              value_text TEXT NOT NULL, source_id TEXT NOT NULL, source_quote TEXT NOT NULL,
              observed_at TEXT NOT NULL, observed_unix REAL NOT NULL,
              previous_id INTEGER REFERENCES profile_records(id),
              operation TEXT NOT NULL CHECK(operation IN ('set','add','replace','remove')),
              ordinal INTEGER NOT NULL DEFAULT 0,
              target_id INTEGER REFERENCES profile_records(id),
              agent_id TEXT, reason TEXT,
              CHECK((operation IN ('remove','replace')) = (target_id IS NOT NULL))
            );
            CREATE UNIQUE INDEX profile_sources ON profile_records(
              subject,field_id,source_id,IFNULL(target_id,0),ordinal);
            CREATE INDEX profile_records_lookup ON profile_records(subject,field_id,observed_unix,id);
            """)
    }

    // Runs inside the open transaction, after verifying the kind and catalog.
    private func upgradeV3() throws {
        try execute("""
            DROP INDEX IF EXISTS profile_records_lookup;
            ALTER TABLE profile_records RENAME TO profile_records_v3;
            """)
        try createRecords()
        try execute("""
            INSERT INTO profile_records(id,subject,field_id,value_kind,value_text,source_id,
                source_quote,observed_at,observed_unix,previous_id,operation)
            SELECT id,subject,field_id,value_kind,value_text,source_id,
                source_quote,observed_at,observed_unix,previous_id,'set' FROM profile_records_v3;
            DROP TABLE profile_records_v3;
            UPDATE profile_metadata SET value='4' WHERE key='format';
            """)
        if kind == .role, let owner {
            // UUID.uuidString uses upper case while the registry uses lower case.
            try withStatement("UPDATE profile_records SET subject=? WHERE lower(subject)=?") { stmt in
                try bind(owner, to: stmt, index: 1)
                try bind(owner, to: stmt, index: 2)
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw sqliteError() }
            }
        }
    }

    private func verifyExisting(kind: ProfileKind, expectedDigest: String) throws {
        let info = try withStatement("SELECT key,value FROM profile_metadata") { stmt in
            var result: [String: String] = [:]
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw sqliteError() }
                result[Self.text(stmt, 0)] = Self.text(stmt, 1)
            }
            return result
        }
        guard ["3", "4"].contains(info["format"] ?? ""), info["kind"] == kind.rawValue else { throw ProfileStoreError.wrongDatabase }
        guard info["catalog_sha256"] == expectedDigest else { throw ProfileStoreError.catalogMismatch }
        let actual = try withStatement("SELECT id,label,domain,aid,oid,qualifier FROM profile_fields ORDER BY id") { stmt in
            var result: [ProfileField] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw sqliteError() }
                result.append(Self.fieldFromStatement(stmt))
            }
            return result
        }
        guard try Self.catalogDigest(actual) == expectedDigest else { throw ProfileStoreError.catalogMismatch }
        if info["format"] == "3" { try upgradeV3() }
    }

    private func predecessorID(subject: String, fieldID: String, observedUnix: Double) throws -> Int64? {
        try withStatement("""
            SELECT id FROM profile_records WHERE subject=? AND field_id=? AND observed_unix<=?
            ORDER BY observed_unix DESC,id DESC LIMIT 1
            """) { stmt in
            try bind(subject, to: stmt, index: 1); try bind(fieldID, to: stmt, index: 2)
            guard sqlite3_bind_double(stmt, 3, observedUnix) == SQLITE_OK else { throw sqliteError() }
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return nil }
            guard rc == SQLITE_ROW else { throw sqliteError() }
            return sqlite3_column_int64(stmt, 0)
        }
    }

    private func successorID(subject: String, fieldID: String, observedUnix: Double,
                             insertedID: Int64) throws -> Int64? {
        try withStatement("""
            SELECT id FROM profile_records
            WHERE subject=? AND field_id=? AND (observed_unix>? OR (observed_unix=? AND id>?))
            ORDER BY observed_unix ASC,id ASC LIMIT 1
            """) { stmt in
            try bind(subject, to: stmt, index: 1); try bind(fieldID, to: stmt, index: 2)
            guard sqlite3_bind_double(stmt, 3, observedUnix) == SQLITE_OK,
                  sqlite3_bind_double(stmt, 4, observedUnix) == SQLITE_OK,
                  sqlite3_bind_int64(stmt, 5, insertedID) == SQLITE_OK else { throw sqliteError() }
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return nil }
            guard rc == SQLITE_ROW else { throw sqliteError() }
            return sqlite3_column_int64(stmt, 0)
        }
    }

    private func canonicalSubject(_ subject: String) throws -> String {
        guard let resolved = ProfileSubject.normalize(subject) else {
            throw ProfileStoreError.invalidInput("unresolved subject")
        }
        guard (kind == .role) == resolved.hasPrefix("role:") else {
            throw ProfileStoreError.invalidInput("subject kind does not match database")
        }
        if let owner, owner != resolved {
            if kind == .role, resolved.lowercased() == owner { return owner }
            throw ProfileStoreError.invalidInput("subject does not own database")
        }
        return resolved
    }

    private static func catalogDigest(_ fields: [ProfileField]) throws -> String {
        guard !fields.isEmpty else { throw ProfileStoreError.invalidCatalog("empty catalog") }
        var ids = Set<String>(); var labels = Set<String>()
        for field in fields {
            guard !field.id.isEmpty, !field.label.isEmpty, !field.domain.isEmpty,
                  !field.aid.isEmpty, !field.oid.isEmpty, !field.qualifier.isEmpty,
                  [field.id, field.label, field.domain, field.aid, field.oid, field.qualifier]
                    .allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }),
                  let parsed = parseFieldID(field.id),
                  (parsed.aid, parsed.oid, parsed.qualifier) == (field.aid, field.oid, field.qualifier),
                  ids.insert(field.id).inserted, labels.insert(field.label).inserted else {
                throw ProfileStoreError.invalidCatalog("empty, duplicate, malformed, or control characters")
            }
        }
        let canonical = fields.sorted { $0.id < $1.id }.map {
            [$0.id, $0.label, $0.domain, $0.aid, $0.oid, $0.qualifier].joined(separator: "\t") + "\n"
        }.joined()
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func parseFieldID(_ id: String) -> (aid: String, oid: String, qualifier: String)? {
        guard let at = id.lastIndex(of: "@"), let dot = id[..<at].firstIndex(of: ".") else { return nil }
        let aid = String(id[..<dot])
        let oid = String(id[id.index(after: dot)..<at])
        let qualifier = String(id[id.index(after: at)...])
        guard !aid.isEmpty, !oid.isEmpty, !qualifier.isEmpty else { return nil }
        return (aid, oid, qualifier)
    }

    private static func parseTimestamp(_ value: String) -> Date? {
        guard value.hasSuffix("Z") else { return nil }
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: value) { return date }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.date(from: value)
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw sqliteError() }
    }

    private func scalarInt(_ sql: String) throws -> Int {
        try withStatement(sql) { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw sqliteError() }
            return Int(sqlite3_column_int64(stmt, 0))
        }
    }

    private func withStatement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw sqliteError() }
        defer { sqlite3_finalize(stmt) }
        return try body(stmt)
    }

    private func bind(_ text: String, to stmt: OpaquePointer, index: Int32) throws {
        let result = text.withCString { sqlite3_bind_text(stmt, index, $0, -1, Self.transient) }
        guard result == SQLITE_OK else { throw sqliteError() }
    }

    private func sqliteError() -> ProfileStoreError {
        ProfileStoreError.sqlite(db.map { String(cString: sqlite3_errmsg($0)) } ?? "database closed")
    }

    private static func text(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let raw = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: raw)
    }

    private static func fieldFromStatement(_ stmt: OpaquePointer) -> ProfileField {
        ProfileField(id: text(stmt, 0), label: text(stmt, 1), domain: text(stmt, 2),
                     aid: text(stmt, 3), oid: text(stmt, 4), qualifier: text(stmt, 5))
    }
}
