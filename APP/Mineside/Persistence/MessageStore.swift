import Foundation

/// 单角色消息历史 CRUD（持久化到 `characters/<id>/messages.json`，配了口令则是 `messages.enc`）
///
/// ## 加密口径（需求 §8.4）
///
/// 只要本机配过历史口令（根下有 `history.vault.enc`）：
/// - 写：明文先编码成字节 → **AES-GCM 封** → 落 `messages.enc`；**绝不落明文**；
/// - 读：**未解锁一律读不到**（`loadMessages` 返回空、`loadHistoryStrict` 抛 `.locked`），
///   不存在「UI 藏起来但文件能直接读」那条路（§8.4-c）；
/// - 密文被改 1 字节 → `AES.GCM.open` tag 校验失败 → 抛错，**绝不返回半截文本**（§8.4-b）；
/// - 解锁后读回的字节与加密前**逐字节一致**（§8.4-g，`loadHistoryStrict` 给的就是解密后的原始字节）。
///
/// 没配过口令时保持旧口径（明文），这是 headless 台子与「引导尚未完成」的兼容路径；
/// App 侧引导没完成就不进聊天页（`ChatHistoryGate`），用户可达路径下不存在明文历史。
///
/// ## 为什么有节流这一层
///
/// 流式回复时 `ChatViewModel.messages` 的 `didSet` 每收到一个分片就触发一次，
/// 而写的是**整个** messages 数组（长对话下是几百 KB 的 JSON 编码 + 原子替换）。
/// 500 个分片 = 500 次全量重写，正是需求 §2.3 记的「长对话下会卡」。
///
/// 改成：流式期间走 `scheduleSave`（同一角色最多每 `throttleInterval` 秒落一次盘，
/// 且总是写**最新**快照），一轮结束时调 `flush` 强制落盘。
/// `saveMessages` 语义不变（立即写），仍是唯一的真实写入实现。
enum MessageStore {

    /// 节流窗口：流式期间最多每 0.75 秒落一次盘。取值的依据是「比人眼感知的一帧长，
    /// 又远短于一轮回复」，让崩溃丢失窗口 <= 一次回复的 3/4 秒。
    static let throttleInterval: TimeInterval = 0.75

    /// 读历史时的失败口径（§8.4-b/c）。与 `HistoryGate.Failure` 分开：这里说的是**读文件**，
    /// 那里说的是**开门**。
    enum AccessError: Error, Equatable, LocalizedError {
        /// 有口令但没解锁 —— 历史在代码路径上不可读
        case locked
        /// 还没设口令（引导未完成）
        case notConfigured
        /// 该角色还没有历史文件
        case missing(String)
        /// 密文坏了 / 被改过（tag 不过）
        case corrupted(HistoryCipher.Failure)

        var errorDescription: String? {
            switch self {
            case .locked: return "本地历史处于锁定状态：请先输入口令"
            case .notConfigured: return "本机还没设置历史口令"
            case let .missing(path): return "没有历史文件：\(path)"
            case let .corrupted(failure): return failure.errorDescription
            }
        }
    }

    /// 锁定期间被拒的写入次数（验收台用：证明「没解锁就没落盘」，而不是「落了但没人看」）
    private(set) static var refusedWritesWhileLocked = 0
    static func resetRefusedWriteCounter() { refusedWritesWhileLocked = 0 }

    // MARK: - 读

    /// 读回历史消息。**锁定 / 未配口令 / 文件坏 → 返回空数组**（不抛给调用方，聊天页不崩）。
    /// 需要区分失败原因用 `loadHistoryStrict`。
    static func loadMessages(characterId: UUID) -> [Message] {
        guard let data = try? loadHistoryStrict(characterId: characterId) else { return [] }
        return (try? PersistenceStore.decode([Message].self, from: data)) ?? []
    }

    /// 读回**解密后的原始字节**（就是加密之前写下去的那串 JSON 字节）。
    /// §8.4-g 的「逐字节一致」判据量的是它；§8.4-b/c 的失败路径也走它。
    static func loadHistoryStrict(characterId: UUID) throws -> Data {
        if HistoryGate.isVaultConfigured {
            guard HistoryGate.shared.isUnlocked else { throw AccessError.locked }
            let url = PersistenceStore.encryptedMessagesURL(for: characterId)
            guard let blob = try? Data(contentsOf: url) else { throw AccessError.missing(url.path) }
            let key: Data
            do { key = try HistoryGate.shared.currentKey() }
            catch { throw AccessError.locked }
            do { return try HistoryCipher.open(blob, key: key) }
            catch let failure as HistoryCipher.Failure { throw AccessError.corrupted(failure) }
            catch { throw AccessError.corrupted(.authenticationFailed) }
        }

        // 兼容路径：没配口令 → 旧明文布局（v1 的 messages.json / v0 的 <id>.json）
        let url = PersistenceStore.messagesURL(for: characterId)
        guard let data = try? Data(contentsOf: url) else { throw AccessError.missing(url.path) }
        return data
    }

    /// 该角色磁盘上有没有历史（含密文）
    static func historyFileExists(characterId: UUID) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: PersistenceStore.encryptedMessagesURL(for: characterId).path)
            || fm.fileExists(atPath: PersistenceStore.characterMessagesURL(for: characterId).path)
            || fm.fileExists(atPath: PersistenceStore.legacyMessagesURL(for: characterId).path)
    }

    // MARK: - 写

    /// 立即落盘（不做合并）。语义与历史版本一致；配了口令则**加密后**落盘。
    static func saveMessages(_ messages: [Message], characterId: UUID) {
        do {
            let data = try PersistenceStore.encode(messages)
            try writeHistory(data, characterId: characterId)
        } catch let error as HistoryGate.Failure {
            // 锁定中：**不写**（写明文就等于把门拆了）。计数 + 日志，由聊天页提示用户去解锁。
            if error == .locked {
                refusedWritesWhileLocked += 1
                print("[MessageStore] 本地历史已锁定，本轮不落盘（等解锁后重试）")
            } else {
                print("[MessageStore] 保存失败: \(error)")
            }
        } catch {
            print("[MessageStore] 保存失败: \(error)")
        }
    }

    /// 写历史字节。配了口令 → 只写密文；没配 → 旧明文口径。
    static func writeHistory(_ data: Data, characterId: UUID) throws {
        if HistoryGate.isVaultConfigured {
            let key = try HistoryGate.shared.currentKey()          // 未解锁 → .locked，这里就断了
            let sealed = try HistoryCipher.seal(data, key: key)
            try PersistenceStore.writeAtomic(sealed, to: PersistenceStore.encryptedMessagesURL(for: characterId))
        } else {
            try PersistenceStore.writeAtomic(data, to: PersistenceStore.messagesURL(for: characterId))
        }
    }

    /// 节流落盘：合并窗口内的多次调用，只写最后一次的快照。
    static func scheduleSave(_ messages: [Message], characterId: UUID) {
        MessageSaveCoalescer.shared.schedule(messages, characterId: characterId)
    }

    /// 强制把待写快照落盘（一轮结束 / 取消 / 离开页面时调用）。同步返回 = 返回后磁盘已是最新。
    static func flush(characterId: UUID) {
        MessageSaveCoalescer.shared.flush(characterId)
    }

    /// 是否有待写快照（验收台用）。
    static func hasPendingSave(characterId: UUID) -> Bool {
        MessageSaveCoalescer.shared.hasPending(characterId)
    }
}

/// 按角色合并消息落盘。
///
/// 每个角色维护一个「代数」（generation）：`schedule` 递增代数并排一个延时写，
/// 延时到点时若代数已变（期间又来了新快照，或已被 `flush` 掉）就跳过。
/// 于是无论流式分片多密，每个窗口最多写一次，且写的必是最新快照。
private final class MessageSaveCoalescer {

    static let shared = MessageSaveCoalescer()

    private struct Pending {
        var messages: [Message]
        var generation: Int
    }

    private let queue = DispatchQueue(label: "mineside.messages.save")
    private var pending: [UUID: Pending] = [:]

    func schedule(_ messages: [Message], characterId: UUID) {
        queue.async { [self] in
            let gen = (pending[characterId]?.generation ?? 0) + 1
            pending[characterId] = Pending(messages: messages, generation: gen)
            // 单例常驻，不需要 weak；用 [self] 显式捕获，免得和外层隐式强捕获不一致。
            queue.asyncAfter(deadline: .now() + MessageStore.throttleInterval) { [self] in
                guard let p = pending[characterId], p.generation == gen else { return }
                pending[characterId] = nil
                MessageStore.saveMessages(p.messages, characterId: characterId)
            }
        }
    }

    func flush(_ characterId: UUID) {
        queue.sync {
            guard let p = self.pending[characterId] else { return }
            self.pending[characterId] = nil
            MessageStore.saveMessages(p.messages, characterId: characterId)
        }
    }

    func hasPending(_ characterId: UUID) -> Bool {
        queue.sync { self.pending[characterId] != nil }
    }
}
