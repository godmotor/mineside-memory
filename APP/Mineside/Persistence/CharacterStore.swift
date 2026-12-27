import Foundation

/// 角色列表 CRUD（持久化到 characters/index.json）
enum CharacterStore {
    /// 读取全部角色。
    ///
    /// 两件事在这里发生：
    /// 1. **幂等的旧布局迁移**（`characters/<id>.json` → `characters/<id>/messages.json`）——
    ///    放在这里是因为 `AppState.init` 第一句就是它，早于任何 `MessageStore` 读取；
    /// 2. **逐条容错解码**：坏数据只丢那一条，并把可读原因打到日志，不整表报废、不崩。
    static func loadAll() -> [Character] {
        let report = PersistenceStore.migrateLegacyLayout()
        if report.movedAnything {
            print("[CharacterStore] 已迁移 \(report.migrated.count) 条旧布局消息历史到 characters/<id>/messages.json")
        }
        for (id, reason) in report.failures {
            print("[CharacterStore] 迁移失败 \(id): \(reason)")
        }

        let url = PersistenceStore.charactersIndexURL
        guard let data = try? Data(contentsOf: url) else { return [] }
        let result = decodeAll(from: data)
        for message in result.errors {
            print("[CharacterStore] \(message)")
        }
        return result.characters
    }

    static func saveAll(_ characters: [Character]) {
        do {
            let data = try PersistenceStore.encode(characters)
            try PersistenceStore.writeAtomic(data, to: PersistenceStore.charactersIndexURL)
        } catch {
            print("[CharacterStore] 保存失败: \(error)")
        }
    }

    /// 逐条容错解码 `characters/index.json`：返回（可用角色, 可读错误列表）。
    /// 纯函数，便于验收台直接喂坏数据。
    static func decodeAll(from data: Data) -> (characters: [Character], errors: [String]) {
        // 快路径：整表可解 → 没有坏数据
        if let all = try? PersistenceStore.decode([Character].self, from: data) {
            return (all, [])
        }

        // 慢路径：逐元素解，坏的那条只记错误
        struct Failable: Decodable {
            let value: Character?
            let message: String?
            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                do {
                    value = try container.decode(Character.self)
                    message = nil
                } catch let decodingError {
                    value = nil
                    message = (decodingError as? CharacterDecodingError)?.description ?? "\(decodingError)"
                }
            }
        }

        guard let items = try? PersistenceStore.decode([Failable].self, from: data) else {
            return ([], ["characters/index.json 不是合法 JSON 数组，整表未加载"])
        }

        var characters: [Character] = []
        var errors: [String] = []
        for (index, item) in items.enumerated() {
            if let character = item.value {
                characters.append(character)
            } else {
                errors.append("第 \(index) 条角色解码失败：\(item.message ?? "未知错误")")
            }
        }
        return (characters, errors)
    }

    /// 删除角色。**四类东西一起删**（与 §3 S2 / 需求 §8.3-c 一致）：
    /// 1. 旧布局的遗留文件（`characters/<id>.json`）；
    /// 2. 整个角色目录：消息历史 + `assets/` + `asset-versions/` 资产存档；
    /// 3. **记忆库文件家族**（`Memory/<id>.db` 及 `-wal` / `-shm` / `.assets.db`）——
    ///    删角色就是把这个人删掉，记忆留着既是隐私泄漏，也会在下次同名角色上「诈尸」。
    ///
    /// 「删除」与「替换」在这里被**刻意分开**：只有这条路会碰记忆。
    /// 资产替换走 `CharacterAssetReplacement`，它带记忆护栏（§8.3-a），碰一下就报错。
    static func delete(characterId: UUID) {
        let fm = FileManager.default
        try? fm.removeItem(at: PersistenceStore.legacyMessagesURL(for: characterId))
        try? fm.removeItem(at: PersistenceStore.characterDirectory(for: characterId))
        let removedMemory = PersistenceStore.removeMemory(for: characterId)
        if !removedMemory.isEmpty {
            print("[CharacterStore] 已随角色删除记忆库 \(removedMemory.count) 个文件")
        }
    }
}
