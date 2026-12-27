import Foundation

@main
struct ProfileStoreTests {
    static var checks = 0

    static func check(_ value: Bool, _ label: String) {
        checks += 1
        guard value else {
            fputs("FAIL \(label)\n", stderr)
            exit(1)
        }
        print("PASS \(label)")
    }

    static func throwsError(_ label: String, _ f: () throws -> Void) {
        do { try f(); check(false, label) } catch { check(true, label) }
    }

    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 3 else { fatalError("usage: ProfileStoreTests <scratch-dir> <slots.tsv>") }
        let dir = URL(fileURLWithPath: args[1], isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let catalogDirectory = URL(fileURLWithPath: args[2]).deletingLastPathComponent()
        let catalog = try ProfileCatalog.load(directory: catalogDirectory)
        check(catalog.fields.count == 928, "profile catalog loads 928 durable fields")
        check(catalog.fields.contains(ProfileField(id: "like.fruit@base", label: "喜欢：水果",
                                                   domain: "饮食", aid: "like", oid: "fruit", qualifier: "base")),
              "profile catalog keeps ordinary liking separate from favorite")
        check(catalog.fields.contains(ProfileField(id: "pref.response_length@base", label: "偏好的回复长度",
                                                   domain: "交互偏好", aid: "pref", oid: "response_length", qualifier: "base")),
              "profile catalog contains an explicit interaction preference field")
        check(catalog.fields.contains(ProfileField(id: "like_most.fruit@base", label: "最喜欢的水果",
                                                   domain: "饮食", aid: "like_most", oid: "fruit", qualifier: "base")),
              "profile catalog contains an explicit preference field")
        for kind in ["output", "source"] {
            let corruptDirectory = dir.appendingPathComponent("corrupt-\(kind)-catalog", isDirectory: true)
            try FileManager.default.createDirectory(at: corruptDirectory, withIntermediateDirectories: true)
            for name in ["profile_fields_v1.tsv", "profile_fields_v1.manifest.json", "slots_closed_set.tsv"] {
                try FileManager.default.copyItem(at: catalogDirectory.appendingPathComponent(name).resolvingSymlinksInPath(),
                                                 to: corruptDirectory.appendingPathComponent(name))
            }
            let target = corruptDirectory.appendingPathComponent(kind == "output" ? "profile_fields_v1.tsv" : "slots_closed_set.tsv")
            let data = try Data(contentsOf: target)
            try (data + Data("#".utf8)).write(to: target)
            throwsError("catalog \(kind) hash mismatch rejected") {
                _ = try ProfileCatalog.load(directory: corruptDirectory)
            }
        }
        ProfileRegistry.rootOverride = dir.appendingPathComponent("registry", isDirectory: true)
        ProfileRegistry.catalogDirectory = catalogDirectory
        defer { ProfileRegistry.resetOverrides() }
        let registeredRole = try ProfileRegistry.roleStore(for: UUID(uuidString: "D02866A3-DBB3-43DD-90E7-41F2D21DBA2A")!)
        let registeredUser = try ProfileRegistry.userStore(for: "qq:123.0")
        check(registeredRole.databasePath.contains("role_profile"), "registry names the role store")
        check(registeredUser.databasePath.contains("user_profile"), "registry names the user store")
        check(!registeredUser.databasePath.contains("123"), "user database path does not expose account id")
        try registeredUser.write(subject: "qq:123", fieldID: catalog.fields[0].id, value: ProfileValue.literal("值"), sourceID: "fixture:registry", sourceQuote: "值", observedAt: "2026-12-09T00:00:00Z")
        let reopenedRegisteredUser = try ProfileRegistry.userStore(for: "qq:123")
        check(try reopenedRegisteredUser.lookup(subject: "qq:123.0", fieldID: catalog.fields[0].id)?.value == ProfileValue.literal("值"), "registry reopens the normalized user database")
        let fruit = "like.fruit@base"
        let account = "qq:123"
        let time = "2026-12-12T01:02:03Z"
        let first = "我喜欢苹果和梨。"
        let correction = "刚才说错了，是桃子。"
        let source = ProfileEpisode(id: "ep-1", messages: [
            ["1",account,first], ["2",account,correction], ["3",account,"苹果也不对。"]
        ])
        func addFruit(_ names: [String]) throws {
            try registeredUser.write(subject: account, fieldID: fruit, values: names.map(ProfileValue.literal),
                                     sourceID: "ep-1#1", sourceQuote: first, observedAt: time)
        }
        func fruits(_ store: ProfileStore) throws -> [String] {
            try store.lookupAll(subject: account, fieldID: fruit).map { $0.value.text }
        }
        check(try registeredUser.field(id: fruit)?.isList == true, "ordinary fruit preference is a list")
        check(try registeredUser.field(id: "plain.birth_date@base")?.isList == false, "birthday remains scalar")
        throwsError("registry rejects another owner of same kind") {
            _ = try registeredUser.lookupAll(subject:"qq:234", fieldID:fruit)
        }
        throwsError("invalid second item rejects entire batch") { try addFruit(["苹果", "它"]) }
        check(try fruits(registeredUser).isEmpty, "failed batch leaves no rows")
        try addFruit(["苹果", "梨", "苹果"])
        try addFruit(["苹果", "梨"])
        check(try fruits(reopenedRegisteredUser) == ["苹果","梨"], "same source batch stored once and deduplicated")
        throwsError("partial replay conflicts") { try addFruit(["苹果"]) }
        let start = try registeredUser.lookupAll(subject: account, fieldID: fruit)
        let change = ProfileStore.AgentEdit(operation:.replace, targetID:start[1].id, agentID:"selen", reason:"用户纠正")
        func correct(_ store: ProfileStore, messageID: String = "2", quote: String = correction) throws {
            try store.edit(subject: account, fieldID: fruit, values: [.literal("桃子")], change: change,
                           episode: source, messageID: messageID, quote: quote, observedAt: time)
        }
        throwsError("unknown message rejected") { try correct(registeredUser, messageID:"missing") }
        throwsError("fabricated evidence rejected") { try correct(registeredUser, quote:"不是原话") }
        try correct(registeredUser)
        try correct(reopenedRegisteredUser)
        check(try fruits(registeredUser) == ["苹果","桃子"], "correcting one item keeps siblings")
        let audit = try registeredUser.history(subject: account, fieldID: fruit)
        check(audit.count == 3 && audit.last?.targetID == start[1].id && audit.last?.agentID == "selen"
              && audit.last?.reason == "用户纠正" && audit.last?.sourceID == "ep-1#2"
              && audit.last?.sourceQuote == correction && audit[1].sourceQuote == first,
              "replay-safe agent audit preserves both sources")
        throwsError("another writer cannot retarget stale item") {
            try correct(reopenedRegisteredUser, messageID:"3", quote:"苹果也不对。")
        }
        try registeredUser.edit(subject: account, fieldID: fruit, values: [],
            change:.init(operation:.remove, targetID:start[0].id, agentID:"core", reason:"记录有误"),
            episode:source, messageID:"3", quote:"苹果也不对。", observedAt:time)
        try addFruit(["苹果","梨"])
        try registeredUser.write(subject:account, fieldID:fruit, value:.literal("苹果"),
                                 sourceID:"ep-0#1", sourceQuote:"苹果", observedAt:"2026-11-09T01:00:00Z")
        let after = try ProfileRegistry.userStore(for: account)
        check(try fruits(after) == ["桃子"], "old and replayed assertions cannot revive removed values")
        let birth = "plain.birth_date@base"
        throwsError("no multi-value scalar write") {
            try after.write(subject:account, fieldID:birth, values:[.literal("1990"),.literal("1991")],
                            sourceID:"ep-2#1", sourceQuote:"年份", observedAt:time)
        }
        let roleOwner = "role:d02866a3-dbb3-43dd-90e7-41f2d21dbA2a".lowercased()
        try registeredRole.write(subject:roleOwner, fieldID:fruit, values:[.literal("柚子"),.literal("梨")],
                                 sourceID:"pack:2", sourceQuote:"柚子、梨", observedAt:time)
        check(try registeredRole.lookupAll(subject:roleOwner, fieldID:fruit).count == 2,
              "role profile supports isolated lists")
        print("PROFILE_LIST_FIELDS \(catalog.fields.filter(\.isList).count)")
        let roles = dir.appendingPathComponent("role-profile.sqlite3").path
        let users = dir.appendingPathComponent("user-profile.sqlite3").path
        let fields = [
            ProfileField(id: "like_most.fruit@base", label: "最喜欢的水果", domain: "饮食",
                         aid: "like_most", oid: "fruit", qualifier: "base"),
            ProfileField(id: "plain.pet_name@base", label: "宠物名字", domain: "生活",
                         aid: "plain", oid: "pet_name", qualifier: "base"),
            ProfileField(id: "plain.friend@base", label: "朋友", domain: "情感社交",
                         aid: "plain", oid: "friend", qualifier: "base"),
        ]
        throwsError("catalog with incomplete field metadata rejected") {
            _ = try ProfileStore(path: dir.appendingPathComponent("incomplete.sqlite3").path, kind: .user,
                                 fields: [ProfileField(id: "like_most.fruit@base", label: "最喜欢的水果")])
        }
        let role = try ProfileStore(path: roles, kind: .role, fields: fields)
        let user = try ProfileStore(path: users, kind: .user, fields: fields)
        check(roles != users, "role and user use separate DB paths")
        check(try role.fieldCount() == 3 && user.fieldCount() == 3, "catalog installed for both stores")
        check(try user.lookup(subject: "qq:123", fieldID: fields[0].id) == nil, "new subject is empty")
        try user.write(subject: "qq:123", fieldID: fields[0].id, value: .literal("芒果"), sourceID: "message:1", sourceQuote: "我最喜欢的水果是芒果。", observedAt: "2026-12-08T01:00:00Z")
        try role.write(subject: "role:selen", fieldID: fields[0].id, value: .literal("苹果"), sourceID: "pack:1", sourceQuote: "Selen最喜欢苹果", observedAt: "2026-12-08T01:00:00Z")
        check(try user.lookup(subject: "qq:123", fieldID: fields[0].id)?.value == .literal("芒果"), "user write/read")
        check(try role.lookup(subject: "role:selen", fieldID: fields[0].id)?.value == .literal("苹果"), "role write/read")
        throwsError("user store rejects role-subject write") {
            try user.write(subject: "role:selen", fieldID: fields[0].id, value: .literal("苹果"),
                           sourceID: "kind:1", sourceQuote: "Selen最喜欢苹果", observedAt: "2026-12-08T01:00:00Z")
        }
        throwsError("role store rejects user-subject write") {
            try role.write(subject: "qq:123", fieldID: fields[0].id, value: .literal("芒果"),
                           sourceID: "kind:2", sourceQuote: "最喜欢芒果", observedAt: "2026-12-08T01:00:00Z")
        }
        throwsError("user store rejects role-subject lookup") { _ = try user.lookup(subject: "role:selen", fieldID: fields[0].id) }
        throwsError("role store rejects user-subject lookup") { _ = try role.lookup(subject: "qq:123", fieldID: fields[0].id) }
        check(try user.lookup(subject: "qq:456", fieldID: fields[0].id) == nil, "two user subjects are separated")
        check(try role.lookup(subject: "role:other", fieldID: fields[0].id) == nil, "two role subjects are separated")
        check(try user.lookup(subject: "qq:123", fieldID: fields[0].id)?.sourceQuote == "我最喜欢的水果是芒果。", "source quote remains verbatim")
        try user.write(subject: "qq:123", fieldID: fields[0].id, value: .literal("草莓"), sourceID: "message:2", sourceQuote: "我改成草莓了。", observedAt: "2026-12-09T01:00:00Z")
        let history = try user.history(subject: "qq:123", fieldID: fields[0].id)
        check(history.map(\.value) == [.literal("芒果"), .literal("草莓")], "update preserves old version")
        check(history.last?.previousID == history.first?.id, "updated value links previous version")
        check(try user.lookup(subject: "qq:123", fieldID: fields[0].id)?.value == .literal("草莓"), "read latest value")
        try user.write(subject: "qq:123", fieldID: fields[0].id, value: .literal("西瓜"), sourceID: "message:old", sourceQuote: "以前是西瓜", observedAt: "2026-12-01T01:00:00Z")
        check(try user.lookup(subject: "qq:123", fieldID: fields[0].id)?.value == .literal("草莓"), "late historical observation does not replace current value")
        try user.write(subject: "qq:123", fieldID: fields[0].id, value: .literal("草莓"), sourceID: "message:2", sourceQuote: "我改成草莓了。", observedAt: "2026-12-09T01:00:00Z")
        check(try user.history(subject: "qq:123", fieldID: fields[0].id).count == 3, "identical source replay is idempotent")
        throwsError("changed replay of the same source is rejected") {
            try user.write(subject: "qq:123", fieldID: fields[0].id, value: .literal("李子"), sourceID: "message:2", sourceQuote: "我改成李子了。", observedAt: "2026-12-09T01:00:00Z")
        }
        check(try user.history(subject: "qq:123", fieldID: fields[0].id).count == 3, "source conflict does not add history")
        let lateHistory = try user.history(subject: "qq:123", fieldID: fields[0].id)
        let orderedValues = lateHistory.sorted { $0.observedAt < $1.observedAt }
        check(orderedValues[0].previousID == nil, "historical first observation has no predecessor")
        check(orderedValues[1].previousID == orderedValues[0].id && orderedValues[2].previousID == orderedValues[1].id,
              "late arrival is linked into the chronological version chain")
        try user.write(subject: "qq:123", fieldID: fields[0].id, value: .literal("香蕉"), sourceID: "message:fraction", sourceQuote: "香蕉", observedAt: "2026-12-09T01:00:00.500Z")
        check(try user.lookup(subject: "qq:123", fieldID: fields[0].id)?.value == .literal("香蕉"),
              "fractional-second observation is sorted after whole-second timestamp")
        try user.write(subject: "qq:123", fieldID: fields[2].id, value: .entity("qq:456"), sourceID: "message:3", sourceQuote: "他是我朋友。", observedAt: "2026-12-09T02:00:00Z")
        check(try user.lookup(subject: "qq:123", fieldID: fields[2].id)?.value == .entity("qq:456"), "entity value is a stable reference")
        try user.write(subject: "qq:123.0", fieldID: fields[1].id, value: .entity("qq:456.0"), sourceID: "message:3b", sourceQuote: "他", observedAt: "2026-12-09T02:00:00Z")
        check(try user.lookup(subject: "qq:123", fieldID: fields[1].id)?.value == .entity("qq:456"), "QQ float-form subject and reference normalize at entry")
        check(try user.lookup(subject: "qq:123.0", fieldID: fields[1].id)?.value == .entity("qq:456"), "QQ float-form lookup uses the same identity")
        throwsError("non-integer QQ identity rejected") { try user.write(subject: "qq:123.4", fieldID: fields[1].id, value: .literal("咪咪"), sourceID: "message:3c", sourceQuote: "咪咪", observedAt: "2026-12-09T02:00:00Z") }
        throwsError("unknown slot rejected") { try user.write(subject: "qq:123", fieldID: "not-in-catalog", value: .literal("x"), sourceID: "message:4", sourceQuote: "x", observedAt: "2026-12-09T02:00:00Z") }
        throwsError("unknown subject rejected") { try user.write(subject: "unknown", fieldID: fields[1].id, value: .literal("咪咪"), sourceID: "message:5", sourceQuote: "咪咪", observedAt: "2026-12-09T02:00:00Z") }
        throwsError("unnamespaced subject rejected") { try user.write(subject: "小林", fieldID: fields[1].id, value: .literal("咪咪"), sourceID: "message:5", sourceQuote: "咪咪", observedAt: "2026-12-09T02:00:00Z") }
        throwsError("ambiguous entity reference rejected") { try user.write(subject: "qq:123", fieldID: fields[2].id, value: .entity("他"), sourceID: "message:6", sourceQuote: "他是朋友", observedAt: "2026-12-09T02:00:00Z") }
        throwsError("namespaced pronoun is not a valid identity") { try user.write(subject: "qq:123", fieldID: fields[2].id, value: .entity("person:他"), sourceID: "message:6a", sourceQuote: "他是朋友", observedAt: "2026-12-09T02:00:00Z") }
        for value in ["他", "我喜欢它", "your cat", "彼女"] {
            throwsError("literal pronoun rejected: \(value)") { try user.write(subject: "qq:123", fieldID: fields[1].id, value: .literal(value), sourceID: "message:7", sourceQuote: value, observedAt: "2026-12-09T02:00:00Z") }
        }
        check(try user.lookup(subject: "qq:123", fieldID: fields[1].id)?.value == .entity("qq:456"), "rejected writes do not change an existing value")
        check(try user.lookup(subject: "qq:123", fieldID: fields[2].id)?.sourceQuote == "他是我朋友。", "source quote is not rewritten by formal-memory pronoun gate")
        throwsError("empty value rejected") { try user.write(subject: "qq:123", fieldID: fields[1].id, value: .literal(""), sourceID: "message:8", sourceQuote: "", observedAt: "2026-12-09T02:00:00Z") }
        throwsError("empty source rejected") { try user.write(subject: "qq:123", fieldID: fields[1].id, value: .literal("咪咪"), sourceID: "", sourceQuote: "", observedAt: "2026-12-09T02:00:00Z") }
        throwsError("existing role DB cannot open as user") { _ = try ProfileStore(path: roles, kind: .user, fields: fields) }
        throwsError("catalog drift is rejected") { _ = try ProfileStore(path: users, kind: .user, fields: fields.dropLast().map { $0 }) }
        let reopened = try ProfileStore(path: users, kind: .user, fields: fields.reversed().map { $0 })
        check(try reopened.lookup(subject: "qq:123", fieldID: fields[0].id)?.value == .literal("香蕉"), "reopen reads latest; catalog order does not matter")

        let metadataFields = [ProfileField(id: "like_most.fruit@base", label: "最喜欢的水果",
                                           domain: "饮食", aid: "like_most", oid: "fruit", qualifier: "base")]
        let metadataPath = dir.appendingPathComponent("metadata.sqlite3").path
        let metadataStore = try ProfileStore(path: metadataPath, kind: .user, fields: metadataFields)
        check(try metadataStore.field(id: metadataFields[0].id) == metadataFields[0], "catalog metadata persists in SQLite")
        let changedMetadata = [ProfileField(id: metadataFields[0].id, label: metadataFields[0].label,
                                            domain: "生活", aid: "like_most", oid: "fruit", qualifier: "base")]
        throwsError("catalog metadata drift rejected") { _ = try ProfileStore(path: metadataPath, kind: .user, fields: changedMetadata) }

        // Real existing slot records are used only as a volume stress fixture; this
        // does NOT approve them as the new profile catalog.
        let text = try String(contentsOfFile: args[2], encoding: .utf8)
        let stressFields = text.split(separator: "\n").prefix(10_000).map { line -> ProfileField in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            let sid = String(parts[0])
            let at = sid.lastIndex(of: "@")!
            let dot = sid[..<at].firstIndex(of: ".")!
            return ProfileField(id: sid, label: String(parts[1]), domain: String(parts[2]),
                                aid: String(sid[..<dot]),
                                oid: String(sid[sid.index(after: dot)..<at]),
                                qualifier: String(sid[sid.index(after: at)...]))
        }
        check(stressFields.count == 10_000, "read 10,000 real slots for volume stress")
        let stressPath = dir.appendingPathComponent("stress-only.sqlite3").path
        let stress = try ProfileStore(path: stressPath, kind: .user, fields: stressFields)
        check(try stress.fieldCount() == 10_000, "SQLite stores 10,000 catalog rows")
        try stress.write(subject: "qq:321", fieldID: stressFields.last!.id, value: .literal("测试值"), sourceID: "fixture:1", sourceQuote: "测试", observedAt: "2026-12-09T02:00:00Z")
        let stressAgain = try ProfileStore(path: stressPath, kind: .user, fields: stressFields)
        check(try stressAgain.lookup(subject: "qq:321", fieldID: stressFields.last!.id)?.value == .literal("测试值"), "last of 10,000 slots survives reopen")
        print("PROFILE_STORE_PASS checks=\(checks) catalog_stress=\(stressFields.count)")
    }
}
