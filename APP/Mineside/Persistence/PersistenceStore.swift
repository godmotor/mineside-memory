import Foundation
import CryptoKit
import CommonCrypto
import Security

/// 持久化路径管理 + **单一存储根**（需求 §8.1）+ **聊天记录加密容器**（需求 §8.4）。
///
/// ## 磁盘布局（v2 · 单一存储根，需求 §8.1）
/// ```
/// <存储根>                       ← 用户授权的 `~/.mineside`（方案 C：沙箱 + 安全作用域书签）
///   settings.json
///   characters/
///     index.json                 ← ① 角色列表（[Character]）
///     <characterId>/
///       assets/                  ← ② 角色资产（立绘 / 3D / 头像 / 音色）
///       messages.enc             ← ③ 聊天记录（**AES-GCM 密文**，§8.4）
///   Memory/<characterId>.db      ← ④ 记忆库（SQLite）
///   history.vault.enc            ← 口令校验块（AES-GCM；明文不落盘）
/// ```
/// ⑤ 模型权重**不在根里**：由 ollama 放在 `~/.ollama/models`，App 只经 `127.0.0.1:11434` 调用。
/// 这是需求 §8.1-d 明确允许的**例外**，`modelWeightsState()` 会如实报出三态，绝不假装它在根里。
///
/// ## 旧布局（v1 / v0，仍可读）
/// ```
/// v1: <根>/characters/<id>/messages.json    ← 明文（设口令时原地加密成 messages.enc 并删明文）
/// v0: <根>/characters/<id>.json             ← 更早的扁平布局
/// 旧根：~/Library/Application Support/com.motor.mineside/（沙箱容器内）→ migrateRoot() 搬到新根
/// ```
///
/// ## ⚠️ 为什么这一坨全挤在这一个文件里（别急着拆）
/// App 的验收台是 `swiftc` **硬编码文件清单**直编的（`APP/Tests/*/run.sh` 各有一份）。
/// `PersistenceStore.swift` 是**唯一**被四个台子（CharacterModel / UISmoke / ModelLifecycle /
/// MemorySession / CharacterPackE2E）全都编进去的文件。把存储根或加密拆到新文件里，
/// 那些台子会**静默编译不过**（此前踩过：`APP/Tests/*/run.sh` 的清单漏补）。
/// 所以：本文件的新增类型一律自包含、不依赖仓内其它新文件；`MessageStore.swift` 只调这里的口子。
enum PersistenceStore {
    static let bundleIdentifier = "com.motor.mineside"

    // MARK: - 存储根（需求 §8.1）

    /// 统一存储根的目录名（需求原话：`~/.mineside`）
    static let unifiedRootName = ".mineside"

    /// 验收台钩子：非 nil 时所有路径根指向该目录。生产代码恒为 nil。
    static var rootOverride: URL?

    /// 验收台钩子：非 nil 时**沙箱容器**（旧根 / 书签的存放处）指向该目录。生产恒为 nil。
    static var containerOverride: URL?

    /// 生产钩子：返回**已授权**的存储根。由 `RootBookmark` 解析出 `~/.mineside` 后装入
    /// （见 `Views/Settings/StorageRootSettings.swift`）。返回 nil = 尚未授权。
    static var rootProvider: (() -> URL?)?

    /// 当前根是从哪来的 —— 验收台逐条打印，绝不"看起来像根就在这里"。
    enum RootSource: String {
        case override        // 验收台注入
        case authorizedRoot  // 用户授权的 `~/.mineside`（方案 C 的目标态）
        case legacyContainer // 还没授权 → 退回旧容器根（不改数据，也不崩）
        case temporary       // 连容器目录都拿不到（极端兜底）
    }

    private(set) static var rootSource: RootSource = .legacyContainer

    /// 最近一次「想要授权根但没用上」的原因。**不吞**：UI 与验收台都读它。
    private(set) static var lastRootFailure: String?
    static func clearRootFailure() { lastRootFailure = nil }
    static func recordRootFailure(_ reason: String) { lastRootFailure = reason }

    /// 旧根（沙箱容器内）：`~/Library/Application Support/com.motor.mineside/`
    /// 沙箱内 `Application Support` 本来就被重定向进容器，所以这就是「卸载会一起没掉」的那个。
    static var containerRootURL: URL {
        let fm = FileManager.default
        let base: URL
        if let override = containerOverride {
            base = override
        } else {
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            base = appSupport.appendingPathComponent(bundleIdentifier, isDirectory: true)
        }
        if !fm.fileExists(atPath: base.path) {
            try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        }
        return base
    }

    /// 存储根。解析顺序：验收台注入 → 用户授权根 → 旧容器根 → 临时目录。
    ///
    /// **失败不崩、不静默搬数据**：拿不到授权根时退回旧根并记 `lastRootFailure`，
    /// 由 UI 如实提示（`StorageRootStatus`），绝不把数据悄悄写到另一个地方。
    static var rootURL: URL {
        let fm = FileManager.default
        let base: URL
        let source: RootSource
        if let override = rootOverride {
            base = override
            source = .override
        } else if let provider = rootProvider, let authorized = provider() {
            base = authorized
            source = .authorizedRoot
        } else {
            let container = containerRootURL
            base = container
            source = .legacyContainer
        }
        rootSource = source
        if !fm.fileExists(atPath: base.path) {
            do {
                try fm.createDirectory(at: base, withIntermediateDirectories: true)
            } catch {
                // 连根都建不出来：记下来，退回临时目录，**不崩**
                let fallback = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent(bundleIdentifier, isDirectory: true)
                try? fm.createDirectory(at: fallback, withIntermediateDirectories: true)
                lastRootFailure = "存储根不可用（\(base.path)）：\(error.localizedDescription)"
                rootSource = .temporary
                return fallback
            }
        }
        return base
    }

    /// 根是否已就位（供 UI 显示「尚未选择存储目录」）
    static var isRootAuthorized: Bool { rootSource == .authorizedRoot || rootSource == .override }

    // MARK: 路径（全部可按根参数化，迁移时要用「另一个根」）

    private static func ensureDir(_ url: URL) -> URL {
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    static func charactersDirectory(inRoot root: URL) -> URL {
        ensureDir(root.appendingPathComponent("characters", isDirectory: true))
    }

    static func characterDirectory(inRoot root: URL, characterId: UUID) -> URL {
        charactersDirectory(inRoot: root).appendingPathComponent(characterId.uuidString, isDirectory: true)
    }

    static func characterAssetsDirectory(inRoot root: URL, characterId: UUID) -> URL {
        characterDirectory(inRoot: root, characterId: characterId).appendingPathComponent("assets", isDirectory: true)
    }

    static func characterMessagesURL(inRoot root: URL, characterId: UUID) -> URL {
        characterDirectory(inRoot: root, characterId: characterId).appendingPathComponent("messages.json")
    }

    /// 密文历史：`characters/<id>/messages.enc`
    static func encryptedMessagesURL(inRoot root: URL, characterId: UUID) -> URL {
        characterDirectory(inRoot: root, characterId: characterId).appendingPathComponent("messages.enc")
    }

    static func legacyMessagesURL(inRoot root: URL, characterId: UUID) -> URL {
        charactersDirectory(inRoot: root).appendingPathComponent("\(characterId.uuidString).json")
    }

    /// 角色目录
    static var charactersDirectory: URL { charactersDirectory(inRoot: rootURL) }

    /// settings.json
    static var settingsURL: URL {
        rootURL.appendingPathComponent("settings.json")
    }

    /// characters/index.json
    static var charactersIndexURL: URL {
        charactersDirectory.appendingPathComponent("index.json")
    }

    // MARK: v1 角色资产布局（当前根）

    /// 单个角色的资产根目录：`characters/<id>/`（**纯路径，不落盘**）
    static func characterDirectory(for characterId: UUID) -> URL {
        characterDirectory(inRoot: rootURL, characterId: characterId)
    }

    /// 该角色的资产子目录：`characters/<id>/assets/`（**纯路径，不落盘**）
    static func characterAssetsDirectory(for characterId: UUID) -> URL {
        characterAssetsDirectory(inRoot: rootURL, characterId: characterId)
    }

    /// 该角色的消息历史（v1 明文布局）：`characters/<id>/messages.json`（**纯路径，不落盘**）
    static func characterMessagesURL(for characterId: UUID) -> URL {
        characterMessagesURL(inRoot: rootURL, characterId: characterId)
    }

    /// 该角色的密文历史（§8.4）：`characters/<id>/messages.enc`（**纯路径，不落盘**）
    static func encryptedMessagesURL(for characterId: UUID) -> URL {
        encryptedMessagesURL(inRoot: rootURL, characterId: characterId)
    }

    /// 旧布局的消息历史：`characters/<id>.json`（只读兜底，不再写新内容到这里）
    static func legacyMessagesURL(for characterId: UUID) -> URL {
        legacyMessagesURL(inRoot: rootURL, characterId: characterId)
    }

    /// 写入前确保资产目录存在（`characters/<id>/assets/`）
    @discardableResult
    static func ensureAssetsDirectory(for characterId: UUID) -> URL {
        ensureDir(characterAssetsDirectory(for: characterId))
    }

    /// **消息历史的读 / 写路径**（`MessageStore` 调它，签名与语义不变）。
    ///
    /// **加密口径（§8.4）**：只要本机配过口令（根下有 `history.vault.enc`），历史一律走
    /// `characters/<id>/messages.enc` —— 明文路径**不再**被读写，也不会被新建。
    /// 未配口令时保持旧口径（双读兜底：新布局 → v0 布局 → 新建），这是给 headless 台子的
    /// 兼容路径；App 侧在引导完成前不会进聊天页（见 `ChatHistoryGate`）。
    static func messagesURL(for characterId: UUID) -> URL {
        if HistoryGate.isVaultConfigured {
            return encryptedMessagesURL(for: characterId)
        }
        let fm = FileManager.default
        let current = characterMessagesURL(for: characterId)
        if fm.fileExists(atPath: current.path) { return current }
        let legacy = legacyMessagesURL(for: characterId)
        if fm.fileExists(atPath: legacy.path) { return legacy }
        try? fm.createDirectory(at: current.deletingLastPathComponent(), withIntermediateDirectories: true)
        return current
    }

    // MARK: - 五类文件清单（需求 §8.1-a）

    /// §8.1-a 要求逐类打印路径并核对前缀的五类文件。
    enum StorageCategory: String, CaseIterable {
        case characterIndex     // ① 角色列表
        case characterAssets    // ② 角色资产
        case chatHistory        // ③ 聊天记录
        case memory             // ④ 记忆库
        case modelWeights       // ⑤ 模型权重（**委托 ollama，例外**）

        var label: String {
            switch self {
            case .characterIndex: return "角色列表"
            case .characterAssets: return "角色资产"
            case .chatHistory: return "聊天记录"
            case .memory: return "记忆库"
            case .modelWeights: return "模型权重"
            }
        }

        /// 是否由 App 管理（也就是：是否**必须**落在存储根下）
        var managedByApp: Bool { self != .modelWeights }
    }

    struct StorageEntry {
        var category: StorageCategory
        var url: URL
        var exists: Bool
        /// 是否落在存储根前缀下 —— 8.1-a 的核对项
        var underRoot: Bool
        var note: String
    }

    /// 逐类给出路径 + 前缀核对结果。`characterIds` 传空时用 index.json 里的角色列表。
    static func inventory(root: URL? = nil, characterIds: [UUID]? = nil) -> [StorageEntry] {
        let fm = FileManager.default
        let rootURL = root ?? rootURL
        let rootPath = rootURL.standardizedFileURL.path
        let ids = characterIds ?? loadCharacterIds(root: rootURL)

        func under(_ url: URL) -> Bool {
            let p = url.standardizedFileURL.path
            return p == rootPath || p.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
        }

        var entries: [StorageEntry] = []
        let index = rootURL.appendingPathComponent("characters/index.json")
        entries.append(.init(category: .characterIndex, url: index,
                             exists: fm.fileExists(atPath: index.path),
                             underRoot: under(index),
                             note: "characters/index.json"))

        // 资产：逐角色给出 assets/ 目录；没有角色时给纯路径
        if ids.isEmpty {
            let assets = rootURL.appendingPathComponent("characters/<id>/assets", isDirectory: true)
            entries.append(.init(category: .characterAssets, url: assets,
                                 exists: fm.fileExists(atPath: assets.path), underRoot: under(assets),
                                 note: "暂无角色"))
        } else {
            for id in ids {
                let assets = characterAssetsDirectory(inRoot: rootURL, characterId: id)
                entries.append(.init(category: .characterAssets, url: assets,
                                     exists: fm.fileExists(atPath: assets.path), underRoot: under(assets),
                                     note: "角色 \(id.uuidString.prefix(8))"))
            }
        }

        // 聊天记录：配了口令 → 密文文件；否则明文
        let encrypted = HistoryGate.isVaultConfigured
        let historyName = encrypted ? "messages.enc" : "messages.json"
        if ids.isEmpty {
            let u = rootURL.appendingPathComponent("characters/<id>/\(historyName)")
            entries.append(.init(category: .chatHistory, url: u, exists: fm.fileExists(atPath: u.path),
                                 underRoot: under(u), note: "暂无角色"))
        } else {
            for id in ids {
                let u = encrypted ? encryptedMessagesURL(inRoot: rootURL, characterId: id)
                                  : characterMessagesURL(inRoot: rootURL, characterId: id)
                entries.append(.init(category: .chatHistory, url: u,
                                     exists: fm.fileExists(atPath: u.path), underRoot: under(u),
                                     note: encrypted ? "角色 \(id.uuidString.prefix(8)) · AES-GCM 密文"
                                                     : "角色 \(id.uuidString.prefix(8)) · **未配口令**"))
            }
        }

        // 记忆库
        let memoryDir = rootURL.appendingPathComponent("Memory", isDirectory: true)
        if ids.isEmpty {
            entries.append(.init(category: .memory, url: memoryDir.appendingPathComponent("<id>.db"),
                                 exists: fm.fileExists(atPath: memoryDir.appendingPathComponent("<id>.db").path),
                                 underRoot: under(memoryDir), note: "暂无角色"))
        } else {
            for id in ids {
                let u = memoryDir.appendingPathComponent("\(id.uuidString).db")
                entries.append(.init(category: .memory, url: u, exists: fm.fileExists(atPath: u.path),
                                     underRoot: under(u), note: "角色 \(id.uuidString.prefix(8))"))
            }
        }

        // 模型权重：**例外**，明确不在根里
        let ollama = ollamaModelsURL
        entries.append(.init(category: .modelWeights, url: ollama,
                             exists: fm.fileExists(atPath: ollama.path),
                             underRoot: under(ollama),
                             note: "**例外**：由 ollama 自管（真实家目录 \(realHomeDirectory.path)），"
                                 + "App 只经 127.0.0.1:11434 调用；见 §8.1-d"))
        return entries
    }

    /// 读 `characters/index.json` 里的角色 id（只解析 id，坏数据不崩）。
    static func loadCharacterIds(root: URL) -> [UUID] {
        let url = root.appendingPathComponent("characters/index.json")
        guard let data = try? Data(contentsOf: url) else { return [] }
        struct Probe: Decodable { let id: UUID }
        return ((try? JSONDecoder().decode([Probe].self, from: data)) ?? []).map(\.id)
    }

    /// **真实**家目录（沙箱内 `NSHomeDirectory()` 会返回容器路径，不能用它讲 ollama 的事）
    static var realHomeDirectory: URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// ollama 的模型目录（**App 不管它**，这里只用来如实报告 + 存在性探测）
    static var ollamaModelsURL: URL {
        if let override = ollamaModelsOverride { return override }
        return realHomeDirectory.appendingPathComponent(".ollama/models", isDirectory: true)
    }

    /// 验收台钩子：把「ollama 模型目录」指向临时目录，好在无 ollama 的机器上验三态。
    static var ollamaModelsOverride: URL?

    /// §8.1-d 的「已装 / 未装 / 校验和」三态。App 不管理权重，所以这里报的是
    /// **委托存储的真实三态**（本地文件系统只读探测，不出网、不读多 GB 文件内容）。
    enum ModelWeightsState: Equatable {
        /// 已装：blobs 文件数 + 总字节 + 清单指纹（对 sha256 文件名列表做哈希，不是逐文件校验和）
        case installed(blobs: Int, bytes: Int64, manifestFingerprint: String)
        case notInstalled(path: String)
        /// 目录在但读不了（沙箱拒绝 / 权限）——**不当成"未装"**
        case unverifiable(path: String, reason: String)

        var label: String {
            switch self {
            case let .installed(blobs, bytes, fp):
                return "已装 · \(blobs) 个 blob / \(bytes) B / 清单指纹 \(fp.prefix(16))"
            case let .notInstalled(path): return "未装（\(path) 不存在）"
            case let .unverifiable(path, reason): return "不可验证（\(path)：\(reason)）"
            }
        }
    }

    static func modelWeightsState(root: URL? = nil) -> ModelWeightsState {
        let fm = FileManager.default
        let blobs = ollamaModelsURL.appendingPathComponent("blobs", isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: blobs.path, isDirectory: &isDir), isDir.boolValue else {
            return .notInstalled(path: ollamaModelsURL.path)
        }
        guard let names = try? fm.contentsOfDirectory(atPath: blobs.path) else {
            return .unverifiable(path: blobs.path, reason: "目录列举被拒（沙箱无该路径权限）")
        }
        let real = names.filter { $0.hasPrefix("sha256-") }.sorted()
        var total: Int64 = 0
        for name in real {
            let attrs = try? fm.attributesOfItem(atPath: blobs.appendingPathComponent(name).path)
            total += (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        let fingerprint = SHA256.hash(data: Data(real.joined(separator: "\n").utf8))
            .map { String(format: "%02x", $0) }.joined()
        return .installed(blobs: real.count, bytes: total, manifestFingerprint: fingerprint)
    }

    // MARK: - 旧根 → 新根迁移（需求 §8.1-b）

    struct RootMigrationReport: Equatable {
        var copied: [String] = []
        var skippedExisting: [String] = []
        /// 同名但内容不同 → **不覆盖**，记下来让人处理（只增不删、不猜）
        var conflicts: [String] = []
        var failures: [String: String] = [:]
        var nestedLegacy = MigrationReport()

        var movedAnything: Bool { !copied.isEmpty }
    }

    /// 把 `source` 根下的数据**逐字节复制**到 `destination` 根。幂等、只增不删：
    /// 1. **保数据**：纯字节复制（不经解码/编码，不加时间戳）；
    /// 2. **只增不删**：`source` 里一个文件也不动（回滚 / 人肉核对都留着）；
    /// 3. **幂等**：目标已存在且 sha256 相同 → 跳过；不同 → 记 conflict 且**不覆盖**；
    /// 4. 搬完在新根里再跑一次 v0→v1 的嵌套迁移（`migrateLegacyLayout`）。
    @discardableResult
    static func migrateRoot(from source: URL, to destination: URL) -> RootMigrationReport {
        let fm = FileManager.default
        var report = RootMigrationReport()
        let srcPath = source.standardizedFileURL.path
        if srcPath == destination.standardizedFileURL.path { return report }

        guard let walker = fm.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey],
                                         options: [.skipsHiddenFiles]) else {
            report.failures[srcPath] = "无法遍历源根"
            return report
        }
        _ = ensureDir(destination)
        for case let item as URL in walker {
            // 书签（引导数据）不跟着数据走：它本身就是"数据在哪"的指针
            if item.lastPathComponent == RootBookmark.fileName { continue }
            let isFile = (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
            guard isFile else { continue }
            let relative = relativePath(of: item, under: source)
            let target = destination.appendingPathComponent(relative)
            do {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: target.path) {
                    let a = try Data(contentsOf: item)
                    let b = try Data(contentsOf: target)
                    if a == b { report.skippedExisting.append(relative) }
                    else { report.conflicts.append(relative) }
                    continue
                }
                let bytes = try Data(contentsOf: item)
                try bytes.write(to: target, options: .atomic)
                report.copied.append(relative)
            } catch {
                report.failures[relative] = "\(error)"
            }
        }
        report.nestedLegacy = migrateLegacyLayout(inRoot: destination)
        return report
    }

    /// `item` 相对 `root` 的路径（用于报告与对拍）
    static func relativePath(of item: URL, under root: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let itemPath = item.standardizedFileURL.path
        guard itemPath.hasPrefix(rootPath) else { return itemPath }
        return String(itemPath.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// 目录树的「逐文件内容指纹」：`相对路径 sha256` 排序后拼接的 sha256。
    /// 幂等判据（连跑两次逐字节一致）与「卸载重装后数据还在」都量它。
    static func treeFingerprint(root: URL, skipNames: Set<String> = []) -> (fingerprint: String, files: Int) {
        let fm = FileManager.default
        var lines: [String] = []
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                         options: [.skipsHiddenFiles]) else { return (sha256Hex(Data()), 0) }
        for case let item as URL in walker {
            if skipNames.contains(item.lastPathComponent) { continue }
            let isFile = (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
            guard isFile, let data = try? Data(contentsOf: item) else { continue }
            lines.append("\(relativePath(of: item, under: root)) \(sha256Hex(data))")
        }
        lines.sort()
        return (sha256Hex(Data(lines.joined(separator: "\n").utf8)), lines.count)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 旧布局 → v1 迁移（§5 判据，保留原语义）

    struct MigrationReport: Equatable, Sendable {
        /// 本轮真正搬过去的角色
        var migrated: [UUID] = []
        /// 新布局已存在、无需搬的角色
        var alreadyCurrent: [UUID] = []
        /// 读/写失败的角色（id 字符串 → 原因）
        var failures: [String: String] = [:]

        var movedAnything: Bool { !migrated.isEmpty }
    }

    /// 幂等的「v0 扁平布局 → v1 角色目录布局」迁移（**在当前根里**）。
    ///
    /// 逐条规则（写死的语义，验收台逐条断言）：
    /// 1. **保数据**：搬完的新文件与旧文件**逐字节等价**（纯复制，不重编码、不加时间戳）。
    /// 2. **只增不删**：旧文件保留在原地，只是不再被读（便于回滚 / 人肉核对）。
    /// 3. **幂等**：连跑两次，目录内容逐字节一致（第二次发现新文件已存在，直接跳过）。
    /// 4. **不碰 index.json**：只处理文件名形如 `<UUID>.json` 的条目。
    @discardableResult
    static func migrateLegacyLayout() -> MigrationReport {
        migrateLegacyLayout(inRoot: rootURL)
    }

    /// 同上，根可指定（`migrateRoot` 搬完新根后要在新根里再跑一次）。
    @discardableResult
    static func migrateLegacyLayout(inRoot root: URL) -> MigrationReport {
        let fm = FileManager.default
        var report = MigrationReport()
        let dir = charactersDirectory(inRoot: root)
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles]) else {
            return report
        }
        for entry in entries {
            guard entry.pathExtension == "json", entry.lastPathComponent != "index.json" else { continue }
            let stem = entry.deletingPathExtension().lastPathComponent
            guard let id = UUID(uuidString: stem) else { continue }
            let target = characterMessagesURL(inRoot: root, characterId: id)
            if fm.fileExists(atPath: target.path) {
                report.alreadyCurrent.append(id)
                continue
            }
            do {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                // 逐字节复制：先读原始字节，再原样写出（不经过任何解码/编码）
                let bytes = try Data(contentsOf: entry)
                try bytes.write(to: target, options: .atomic)
                report.migrated.append(id)
            } catch {
                report.failures[id.uuidString] = "\(error)"
            }
        }
        return report
    }

    // MARK: - 通用 JSON

    /// 通用 JSON 编码
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(value)
    }

    /// 通用 JSON 解码
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }

    /// 原子写入（先写临时文件再替换，避免写一半崩溃）
    static func writeAtomic(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp")
        try data.write(to: tmp, options: .atomic)
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        try fm.moveItem(at: tmp, to: url)
    }
}

// MARK: - 安全作用域书签（需求 §8.1 方案 C）

/// `~/.mineside` 的长期访问权：首次由 `NSOpenPanel` 让用户选一次目录，
/// 把 **app-scoped security-scoped bookmark** 落盘；此后每次启动解析它拿到根。
///
/// 失败三态（都不许崩、不许静默丢数据）：
/// 1. **用户拒绝授权**（点了取消）→ `.denied`，退回旧容器根，UI 提示「尚未选择目录」；
/// 2. **书签失效（stale）** → 就地把书签重写一份；重写失败才当未授权；
/// 3. **根被删** → 能重建就重建（数据在旧根里，随后 `migrateRoot` 搬回来）；建不了就如实报错。
///
/// **书签存在沙箱容器里**（`<容器>/root-bookmark.data`）：它是「数据在哪」的指针，
/// 不能放进被它指向的根里（先有鸡还是先有蛋）。代价：真·卸载（容器一起删）后要重新授权一次，
/// 但**数据本身在 `~/.mineside` 里原样还在**（§8.1-c，见验收台第 3 段）。
enum RootBookmark {
    static let fileName = "root-bookmark.data"

    static var bookmarkURL: URL {
        PersistenceStore.containerRootURL.appendingPathComponent(fileName)
    }

    enum Failure: Error, LocalizedError, Equatable {
        case denied
        case notADirectory(String)
        case creationFailed(String)
        case resolveFailed(String)
        case staleUnrepairable(String)
        case rootUnreachable(String)
        case noBookmark

        var errorDescription: String? {
            switch self {
            case .denied: return "尚未选择存储目录（用户取消了选择）"
            case let .notADirectory(p): return "选的不是目录：\(p)"
            case let .creationFailed(r): return "无法为所选目录创建书签：\(r)"
            case let .resolveFailed(r): return "存储目录书签无法解析：\(r)"
            case let .staleUnrepairable(r): return "存储目录书签已失效且无法修复：\(r)"
            case let .rootUnreachable(p): return "存储目录不可达且无法重建：\(p)"
            case .noBookmark: return "尚未授权存储目录"
            }
        }
    }

    /// 验收台注入点：真实现走 Foundation，假实现用来构造 stale / denied / 根被删三种情形。
    struct Seams {
        var makeBookmark: (URL) throws -> Data
        var resolveBookmark: (Data) throws -> (url: URL, isStale: Bool)
        var createDirectory: (URL) throws -> Void

        static let system = Seams(
            makeBookmark: { url in
                try url.bookmarkData(options: [.withSecurityScope],
                                     includingResourceValuesForKeys: nil, relativeTo: nil)
            },
            resolveBookmark: { data in
                var stale = false
                let url = try URL(resolvingBookmarkData: data,
                                  options: [.withSecurityScope, .withoutUI],
                                  relativeTo: nil, bookmarkDataIsStale: &stale)
                return (url, stale)
            },
            createDirectory: { url in
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            })
    }

    static var seams: Seams = .system

    /// 授权：把用户选的目录写成 app-scoped 书签并落盘。`directory == nil` = 用户点了取消。
    @discardableResult
    static func authorize(directory: URL?) throws -> URL {
        guard let directory else {
            PersistenceStore.recordRootFailure(Failure.denied.errorDescription!)
            throw Failure.denied
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
            PersistenceStore.recordRootFailure("选的不是目录：\(directory.path)")
            throw Failure.notADirectory(directory.path)
        }
        do {
            let data = try seams.makeBookmark(directory)
            try PersistenceStore.writeAtomic(data, to: bookmarkURL)
            PersistenceStore.clearRootFailure()
            return directory
        } catch {
            PersistenceStore.recordRootFailure("书签创建失败：\(error.localizedDescription)")
            throw failureAsRootBookmarkFailure(error) ?? .creationFailed(error.localizedDescription)
        }
    }

    private static func failureAsRootBookmarkFailure(_ error: Error) -> Failure? {
        error as? Failure
    }

    /// 解析书签 → 授权根。stale 就地重写；根不在就重建。
    static func resolve() throws -> URL {
        guard FileManager.default.fileExists(atPath: bookmarkURL.path) else { throw Failure.noBookmark }
        let data: Data
        do { data = try Data(contentsOf: bookmarkURL) }
        catch {
            PersistenceStore.recordRootFailure("书签读不出来：\(error.localizedDescription)")
            throw Failure.resolveFailed(error.localizedDescription)
        }
        let resolved: (url: URL, isStale: Bool)
        do { resolved = try seams.resolveBookmark(data) }
        catch {
            PersistenceStore.recordRootFailure("书签解析失败：\(error.localizedDescription)")
            throw Failure.resolveFailed(error.localizedDescription)
        }
        let root = resolved.url

        // ① stale → 就地重写（此时通常还能访问，重写后下次启动就正常了）
        if resolved.isStale {
            if let refreshed = try? seams.makeBookmark(root) {
                try? PersistenceStore.writeAtomic(refreshed, to: bookmarkURL)
            } else {
                let reason = "书签已失效且重写失败：\(root.path)"
                PersistenceStore.recordRootFailure(reason)
                throw Failure.staleUnrepairable(root.path)
            }
        }

        // ② 根被删 → 重建（旧根数据不丢，随后 migrateRoot 搬回来）
        if !FileManager.default.fileExists(atPath: root.path) {
            do { try seams.createDirectory(root) }
            catch {
                let reason = "存储目录被删且重建失败：\(root.path)"
                PersistenceStore.recordRootFailure(reason)
                throw Failure.rootUnreachable(root.path)
            }
        }
        PersistenceStore.clearRootFailure()
        // 沙箱里必须显式开一次作用域，否则后续读写会被拒（返回 false 只说明"本来就有权"）
        _ = root.startAccessingSecurityScopedResource()
        return root
    }

    /// 启动时把授权根装进 `PersistenceStore.rootProvider`；失败只记原因，不崩。
    static func installProvider() {
        PersistenceStore.rootProvider = {
            do { return try RootBookmark.resolve() }
            catch {
                // 未授权是**正常状态**（首次运行），不刷错误日志；其它失败已由 recordRootFailure 记下
                return nil
            }
        }
    }

    static var isAuthorized: Bool { FileManager.default.fileExists(atPath: bookmarkURL.path) }

    static func clear() {
        try? FileManager.default.removeItem(at: bookmarkURL)
        PersistenceStore.rootProvider = nil
    }
}

// MARK: - 聊天记录加密容器（需求 §8.4）

/// AES-GCM 密文容器 + PBKDF2 密钥派生。
///
/// **文件格式 v1**（全字段大端；改格式必须同时改 magic 的版本号，旧文件解不开要报错而不是当空）：
/// ```
/// 偏移  长度   含义
/// 0     8     magic "MSENCV1\0"（第 8 字节是格式版本）
/// 8     4     PBKDF2 迭代数 UInt32   ← 随密文存，将来抬迭代数时旧文件照样能开
/// 12    2     salt 长度 UInt16（= 16）
/// 14    n     salt
/// ..    2     nonce 长度 UInt16（= 12）
/// ..    m     nonce
/// ..    rest  AES-GCM 密文 ‖ 16 B tag（CryptoKit combined）
/// ```
///
/// **迭代数 600_000 的理由**：OWASP《Password Storage Cheat Sheet》对 PBKDF2-HMAC-SHA256
/// 的现行建议是 600_000 次。本机实测一次派生 ~88 ms（Apple Silicon，见验收台第 4 段的实测值），
/// 对"解锁一次历史"这个交互是可接受的代价；而暴力枚举的成本被抬高 600k 倍。
enum HistoryCipher {
    static let magic: [UInt8] = [0x4D, 0x53, 0x45, 0x4E, 0x43, 0x56, 0x31, 0x00]   // "MSENCV1\0"
    static let pbkdf2Iterations = 600_000
    static let saltBytes = 16
    static let nonceBytes = 12
    static let keyBytes = 32

    /// 自检钩子（**只给验收台用**，与 ModelLifecycle 的 `MINESIDE_LC_DISABLE_UNLOAD` 同一套路）：
    /// 打开后 `seal` 退化成恒等变换，用来证明「磁盘无明文」那条判据**能变红**。
    /// 生产环境这个环境变量没人设。
    static var encryptionDisabledForSelfTest: Bool =
        ProcessInfo.processInfo.environment["MINESIDE_VAULT_DISABLE_ENCRYPTION"] == "1"

    enum Failure: Error, Equatable, LocalizedError {
        /// 结构坏了（magic 不对 / 头被截断 / 长度字段越界）
        case malformed(String)
        /// AEAD tag 校验没过 —— **口令错或密文被改**，刻意不区分
        case authenticationFailed
        case keyDerivationFailed(Int32)

        var errorDescription: String? {
            switch self {
            case let .malformed(why): return "密文文件结构损坏：\(why)"
            case .authenticationFailed: return "AES-GCM 认证标签校验未通过（口令不正确，或密文被改动/损坏）"
            case let .keyDerivationFailed(status): return "密钥派生失败（CCKeyDerivationPBKDF status=\(status)）"
            }
        }
    }

    struct Header: Equatable {
        var iterations: Int
        var salt: Data
        var nonce: Data
        var sealed: Data
    }

    // MARK: 密钥派生

    /// PBKDF2-HMAC-SHA256。CryptoKit **没有** PBKDF2，所以走 CommonCrypto 的 `CCKeyDerivationPBKDF`。
    static func deriveKey(password: String, salt: Data, iterations: Int = pbkdf2Iterations) throws -> Data {
        guard !salt.isEmpty else { throw Failure.malformed("salt 为空") }
        guard iterations > 0 else { throw Failure.malformed("迭代数非法：\(iterations)") }
        var out = [UInt8](repeating: 0, count: keyBytes)
        let passwordBytes = Array(password.utf8)
        let status: Int32 = passwordBytes.withUnsafeBufferPointer { pw in
            salt.withUnsafeBytes { sb in
                guard let pwBase = pw.baseAddress, let saltBase = sb.baseAddress else {
                    return Int32(kCCParamError)
                }
                return CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    UnsafeRawPointer(pwBase).assumingMemoryBound(to: Int8.self), pw.count,
                    saltBase.assumingMemoryBound(to: UInt8.self), salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    UInt32(iterations), &out, out.count)
            }
        }
        guard status == kCCSuccess else { throw Failure.keyDerivationFailed(status) }
        return Data(out)
    }

    // MARK: 封 / 开

    static func seal(_ plaintext: Data, key: Data,
                     iterations: Int = pbkdf2Iterations, salt: Data? = nil) throws -> Data {
        if encryptionDisabledForSelfTest { return plaintext }   // 自检钩子，见上
        let salt = salt ?? randomBytes(saltBytes)
        let nonceData = randomBytes(nonceBytes)
        let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key),
                                      nonce: AES.GCM.Nonce(data: nonceData),
                                      authenticating: aad(iterations: iterations, salt: salt,
                                                          nonce: nonceData))
        guard let combined = sealed.combined else { throw Failure.malformed("AES-GCM 未产出 combined") }

        var out = Data(magic)
        out.append(uint32(UInt32(iterations)))
        out.append(uint16(UInt16(salt.count)))
        out.append(salt)
        out.append(uint16(UInt16(nonceBytes)))
        out.append(nonceData)
        out.append(combined)
        return out
    }

    /// 头部（迭代数 / salt / nonce）走 **AAD** 一起参与认证。
    /// 不这么做的话，改一个迭代数字节就不影响用**已解锁的内存密钥**解密（密文本身没动），
    /// 于是「篡改 1 字节必失败」这条判据在头部会留个洞 —— 现在堵上了：
    /// 头部任何一字节变了，tag 就过不去。
    static func aad(iterations: Int, salt: Data, nonce: Data) -> Data {
        var out = Data(magic)
        out.append(uint32(UInt32(iterations)))
        out.append(uint16(UInt16(salt.count)))
        out.append(salt)
        out.append(uint16(UInt16(nonce.count)))
        out.append(nonce)
        return out
    }

    static func parseHeader(_ blob: Data) throws -> Header {
        let bytes = [UInt8](blob)
        guard bytes.count >= magic.count else { throw Failure.malformed("文件太短（\(bytes.count) B）") }
        guard Array(bytes.prefix(magic.count)) == magic else {
            throw Failure.malformed("magic 不匹配（不是 mineside 加密历史文件）")
        }
        var cursor = magic.count
        func need(_ n: Int) throws {
            guard bytes.count >= cursor + n else { throw Failure.malformed("头被截断（需要 \(n) B）") }
        }
        try need(4)
        let iterations = Int(uint32At(bytes, cursor)); cursor += 4
        try need(2)
        let saltLen = Int(uint16At(bytes, cursor)); cursor += 2
        try need(saltLen)
        let salt = Data(bytes[cursor..<cursor + saltLen]); cursor += saltLen
        try need(2)
        let nonceLen = Int(uint16At(bytes, cursor)); cursor += 2
        try need(nonceLen)
        let nonce = Data(bytes[cursor..<cursor + nonceLen]); cursor += nonceLen
        guard bytes.count > cursor else { throw Failure.malformed("没有密文体") }
        let sealed = Data(bytes[cursor...])
        guard iterations > 0, saltLen > 0, nonceLen == nonceBytes else {
            throw Failure.malformed("头字段非法（iter=\(iterations) salt=\(saltLen) nonce=\(nonceLen)）")
        }
        return Header(iterations: iterations, salt: salt, nonce: nonce, sealed: sealed)
    }

    /// 解密。**任何一步失败都抛错，绝不返回半截明文**（AEAD tag 不过就没字节出去）。
    static func open(_ blob: Data, key: Data) throws -> Data {
        if encryptionDisabledForSelfTest { return blob }        // 自检钩子
        let header = try parseHeader(blob)
        do {
            let box = try AES.GCM.SealedBox(combined: header.sealed)
            return try AES.GCM.open(box, using: SymmetricKey(data: key),
                                    authenticating: aad(iterations: header.iterations, salt: header.salt,
                                                        nonce: header.nonce))
        } catch {
            // CryptoKit 的 tag 失败 / 结构失败一律归到同一句，避免区分"口令错"与"文件坏"
            throw Failure.authenticationFailed
        }
    }

    /// 从密文里取「派生这份密钥需要的」迭代数与 salt（解锁时先要它才能派生）
    static func derivationParameters(from blob: Data) throws -> (iterations: Int, salt: Data) {
        let header = try parseHeader(blob)
        return (header.iterations, header.salt)
    }

    // MARK: 小工具

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) != errSecSuccess {
            for i in 0..<count { bytes[i] = UInt8.random(in: 0...255) }   // 理论上到不了这里
        }
        return Data(bytes)
    }

    private static func uint32(_ value: UInt32) -> Data {
        Data([UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
              UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }

    private static func uint16(_ value: UInt16) -> Data {
        Data([UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }

    private static func uint32At(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
    }

    private static func uint16At(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
    }
}

/// Keychain 里**只放数据密钥**（需求 §8.4-d：绝不存口令本身）。
///
/// - `kSecClassGenericPassword`，service/account 固定；
/// - `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`：不随 iCloud 同步、不离开本机；
/// - 值 = AES 数据密钥（32 B），由口令经 PBKDF2 派生。
enum HistoryKeychain {
    static let service = "com.motor.mineside.history"
    static let account = "history-data-key"

    /// 可注入：验收台用「记账假实现」证明写进去的确实是密钥、且口令一个字节都没进去。
    protocol Storing: AnyObject {
        func load(account: String) throws -> Data?
        func store(_ key: Data, account: String) throws
        func delete(account: String) throws
    }

    enum Failure: Error, LocalizedError, Equatable {
        case status(String, OSStatus)
        var errorDescription: String? {
            switch self {
            case let .status(op, code): return "Keychain \(op) 失败（OSStatus \(code)）"
            }
        }
    }

    final class System: Storing {
        func load(account: String) throws -> Data? {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess else { throw Failure.status("读取", status) }
            return item as? Data
        }

        func store(_ key: Data, account: String) throws {
            let base: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            let attributes: [String: Any] = [
                kSecValueData as String: key,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]
            let status = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                var add = base
                add.merge(attributes) { _, new in new }
                let addStatus = SecItemAdd(add as CFDictionary, nil)
                guard addStatus == errSecSuccess else { throw Failure.status("写入", addStatus) }
                return
            }
            guard status == errSecSuccess else { throw Failure.status("更新", status) }
        }

        func delete(account: String) throws {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw Failure.status("删除", status)
            }
        }
    }
}

/// 密码门（需求 §8.4-c/d/e/f 的状态机）。
///
/// - `notConfigured`：还没设过口令（首次运行 / 引导未完成）→ UI 走「设一个口令」；
/// - `locked`：有口令未解锁 → **历史在代码路径上不可读**（`MessageStore` 返回空，不给明文）；
/// - `unlocked`：密钥驻留内存，读写历史。
///
/// 失败节流（§8.4-e）：连续错 5 次后开始延迟，1s / 2s / 4s … 封顶 60s；
/// **口令错与文件坏给同一句话**（`GateFailure.unlockFailed`），不泄露是哪一种。
final class HistoryGate {
    static let shared = HistoryGate()

    /// 免延迟的尝试次数
    static let freeAttempts = 5
    static let baseBackoff: TimeInterval = 1
    static let maxBackoff: TimeInterval = 60

    /// 自检钩子：关掉节流，用来证明「连续错误会被挡住」那条判据**能变红**。
    static var lockoutDisabledForSelfTest: Bool =
        ProcessInfo.processInfo.environment["MINESIDE_VAULT_DISABLE_LOCKOUT"] == "1"

    enum State: String, Equatable {
        case notConfigured
        case locked
        case unlocked
    }

    enum Failure: Error, LocalizedError, Equatable {
        case throttled(remaining: TimeInterval)
        /// **唯一**的解锁失败口径：口令错**或**密文坏，同一句话
        case unlockFailed
        case locked
        case notConfigured
        case alreadyConfigured
        case noRememberedKey
        case rememberFailed(String)

        var errorDescription: String? {
            switch self {
            case let .throttled(remaining):
                return String(format: "尝试次数过多，请等待 %.0f 秒后再试", max(1, remaining.rounded(.up)))
            case .unlockFailed: return "无法解锁本地历史：口令不正确，或历史文件已损坏。"
            case .locked: return "本地历史处于锁定状态"
            case .notConfigured: return "本机还没设置历史口令"
            case .alreadyConfigured: return "本机已经设置过历史口令"
            case .noRememberedKey: return "钥匙串里没有记住的密钥"
            case let .rememberFailed(reason): return "钥匙串不可用：\(reason)"
            }
        }
    }

    /// 验收台注入点
    var keyStore: HistoryKeychain.Storing = HistoryKeychain.System()
    var clock: () -> Date = { Date() }

    private(set) var state: State = .notConfigured
    private(set) var consecutiveFailures = 0
    private(set) var lockedUntil: Date?
    /// 解锁后驻留内存的数据密钥；`lock()` / `reset()` 清掉
    private var key: Data?

    // MARK: 配置态（只看盘，不看内存状态）

    /// 根下有没有口令校验块。**只看盘**，这样 `messagesURL` 的口径不会因内存状态飘。
    static var isVaultConfigured: Bool {
        FileManager.default.fileExists(atPath: PersistenceStore.vaultVerifierURL.path)
    }

    /// 启动 / 换根后调：有校验块 → `.locked`，没有 → `.notConfigured`。
    func refresh() {
        key = nil
        state = Self.isVaultConfigured ? .locked : .notConfigured
    }

    /// 只清内存态（不动磁盘）；验收台在每一段之间调用，避免段间串味。
    func reset() {
        key = nil
        state = Self.isVaultConfigured ? .locked : .notConfigured
        consecutiveFailures = 0
        lockedUntil = nil
    }

    var isUnlocked: Bool { state == .unlocked }
    var requiresOnboarding: Bool { state == .notConfigured }

    var lockoutRemaining: TimeInterval {
        guard let until = lockedUntil else { return 0 }
        return max(0, until.timeIntervalSince(clock()))
    }

    // MARK: 设口令（首次）

    struct SetupReport: Equatable {
        /// 被就地加密的明文历史文件数（§8.4 迁移：明文 → 密文，**明文删掉**）
        var encryptedPlaintextFiles: Int = 0
        var rememberedInKeychain = false
    }

    /// 首次设口令：建校验块、按需把数据密钥存进钥匙串、把已有明文历史就地加密。
    @discardableResult
    func setUpPassword(_ password: String, remember: Bool,
                       iterations: Int = HistoryCipher.pbkdf2Iterations) throws -> SetupReport {
        guard !Self.isVaultConfigured else { throw Failure.alreadyConfigured }
        let salt = HistoryCipher.randomBytes(HistoryCipher.saltBytes)
        let derived = try HistoryCipher.deriveKey(password: password, salt: salt, iterations: iterations)
        let verifier = try HistoryCipher.seal(Data(Self.verifierPlaintext.utf8), key: derived,
                                              iterations: iterations, salt: salt)
        try PersistenceStore.writeAtomic(verifier, to: PersistenceStore.vaultVerifierURL)

        var report = SetupReport()
        report.rememberedInKeychain = try storeKeyIfNeeded(derived, remember: remember)
        report.encryptedPlaintextFiles = try encryptExistingPlaintextHistory(key: derived, iterations: iterations)

        key = derived
        state = .unlocked
        consecutiveFailures = 0
        lockedUntil = nil
        return report
    }

    // MARK: 解锁

    func unlock(password: String) throws {
        if let until = lockedUntil, clock() < until {
            throw Failure.throttled(remaining: until.timeIntervalSince(clock()))
        }
        guard Self.isVaultConfigured else {
            state = .notConfigured
            throw Failure.notConfigured
        }
        let blob: Data
        do { blob = try Data(contentsOf: PersistenceStore.vaultVerifierURL) }
        catch { throw recordFailure() }
        do {
            // 迭代数/salt 从文件头读（将来抬迭代数，旧文件照样开）
            let params = try HistoryCipher.derivationParameters(from: blob)
            let derived = try HistoryCipher.deriveKey(password: password, salt: params.salt,
                                                      iterations: params.iterations)
            _ = try HistoryCipher.open(blob, key: derived)
            key = derived
            state = .unlocked
            consecutiveFailures = 0
            lockedUntil = nil
        } catch {
            // **所有**失败都归到同一句话：不区分口令错 / 文件坏（§8.4-e）
            throw recordFailure()
        }
    }

    /// 用钥匙串里记住的数据密钥免密解锁（§8.4「存 mac key」那一半）。
    func unlockWithRememberedKey() throws {
        if let until = lockedUntil, clock() < until {
            throw Failure.throttled(remaining: until.timeIntervalSince(clock()))
        }
        guard Self.isVaultConfigured else { throw Failure.notConfigured }
        // 注意：`try?` 会把 `Data?` 展平成 `Data?`——这里要的就是「取不到（或抛错）→ 没记住密钥」
        guard let stored = try? keyStore.load(account: HistoryKeychain.account) else {
            throw Failure.noRememberedKey
        }
        guard let blob = try? Data(contentsOf: PersistenceStore.vaultVerifierURL),
              (try? HistoryCipher.open(blob, key: stored)) != nil else {
            // 记住的密钥已经对不上了（换过口令等）→ 清掉，免得每次启动都白试
            try? keyStore.delete(account: HistoryKeychain.account)
            throw Failure.unlockFailed
        }
        key = stored
        state = .unlocked
        consecutiveFailures = 0
        lockedUntil = nil
    }

    func lock() {
        key = nil
        state = Self.isVaultConfigured ? .locked : .notConfigured
    }

    /// 忘掉一切：删校验块 + 删钥匙串密钥。**已加密的历史不会被删**（不可恢复，UI 必须明说）。
    func forgetPasswordRemovingVerifier() {
        try? keyStore.delete(account: HistoryKeychain.account)
        try? FileManager.default.removeItem(at: PersistenceStore.vaultVerifierURL)
        key = nil
        state = .notConfigured
        consecutiveFailures = 0
        lockedUntil = nil
    }

    /// 当前数据密钥。未解锁 → `.locked`（调用方不许退回明文）。
    func currentKey() throws -> Data {
        guard state == .unlocked, let key else { throw Failure.locked }
        return key
    }

    // MARK: 换口令（§8.4-f）

    /// 用旧口令解出数据密钥，再用新口令重新派生密钥、**用旧密钥把历史重加密一遍**。
    @discardableResult
    func changePassword(oldPassword: String, newPassword: String, remember: Bool,
                        iterations: Int = HistoryCipher.pbkdf2Iterations) throws -> Int {
        try unlock(password: oldPassword)                 // 失败口径与解锁一致
        let oldKey = try currentKey()
        let newSalt = HistoryCipher.randomBytes(HistoryCipher.saltBytes)
        let newKey = try HistoryCipher.deriveKey(password: newPassword, salt: newSalt, iterations: iterations)

        // ① 校验块：先用旧密钥读回来，再用新密钥封一遍（**先解后封**，不然就把自己锁在外面了）
        let verifierPlain: Data
        do {
            let blob = try Data(contentsOf: PersistenceStore.vaultVerifierURL)
            verifierPlain = try HistoryCipher.open(blob, key: oldKey)
        } catch { throw recordFailure() }
        let newVerifier = try HistoryCipher.seal(verifierPlain, key: newKey,
                                                 iterations: iterations, salt: newSalt)
        try PersistenceStore.writeAtomic(newVerifier, to: PersistenceStore.vaultVerifierURL)

        // ② 每个角色的密文历史：旧密钥开 → 新密钥封
        var reencrypted = 0
        for url in Self.encryptedHistoryFiles() {
            guard let blob = try? Data(contentsOf: url),
                  let plain = try? HistoryCipher.open(blob, key: oldKey) else { continue }
            let resealed = try HistoryCipher.seal(plain, key: newKey, iterations: iterations)
            try? PersistenceStore.writeAtomic(resealed, to: url)
            reencrypted += 1
        }

        // ③ 钥匙串
        _ = try storeKeyIfNeeded(newKey, remember: remember)
        key = newKey
        state = .unlocked
        consecutiveFailures = 0
        lockedUntil = nil
        return reencrypted
    }

    // MARK: 内部

    private static let verifierPlaintext = "mineside-history-vault-v1"

    private func storeKeyIfNeeded(_ derived: Data, remember: Bool) throws -> Bool {
        guard remember else {
            try? keyStore.delete(account: HistoryKeychain.account)   // 用户关了开关 → 钥匙串别留
            return false
        }
        do {
            try keyStore.store(derived, account: HistoryKeychain.account)
            return true
        } catch {
            throw Failure.rememberFailed(error.localizedDescription)
        }
    }

    /// 记一次失败。**语义**：连续错满 `freeAttempts` 次即开始延迟 —— 也就是第 N 次错完，
    /// 第 N+1 次就会被挡在门外（1s，之后每多错一次翻倍，封顶 `maxBackoff`）。
    private func recordFailure() -> Failure {
        consecutiveFailures += 1
        if !Self.lockoutDisabledForSelfTest, consecutiveFailures >= Self.freeAttempts {
            let extra = consecutiveFailures - Self.freeAttempts
            let backoff = min(Self.maxBackoff, Self.baseBackoff * pow(2, Double(extra)))
            lockedUntil = clock().addingTimeInterval(backoff)
        }
        return .unlockFailed
    }

    /// 所有角色的密文历史文件
    static func encryptedHistoryFiles(root: URL? = nil) -> [URL] {
        let fm = FileManager.default
        let dir = PersistenceStore.charactersDirectory(inRoot: root ?? PersistenceStore.rootURL)
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for entry in entries where entry.hasDirectoryPath {
            let enc = entry.appendingPathComponent("messages.enc")
            if fm.fileExists(atPath: enc.path) { out.append(enc) }
        }
        return out.sorted { $0.path < $1.path }
    }

    /// §8.4 的明文迁移：把 `<根>/characters/<id>/messages.json`（含 v0 的 `<id>.json`）
    /// 就地加密成 `messages.enc`，**然后把明文删掉**（留着明文，8.4-a 的哨兵 grep 就会命中）。
    /// 「只增不删」是 §5/§8.1-b 对**布局迁移**的要求；加密迁移相反——明文必须消失。
    @discardableResult
    private func encryptExistingPlaintextHistory(key: Data,
                                                 iterations: Int = HistoryCipher.pbkdf2Iterations) throws -> Int {
        let fm = FileManager.default
        var count = 0
        for url in Self.plaintextHistoryFiles() {
            guard let plain = try? Data(contentsOf: url), plain.first != nil else { continue }
            let sealed = try HistoryCipher.seal(plain, key: key, iterations: iterations)
            let target = url.deletingLastPathComponent().appendingPathComponent("messages.enc")
            try PersistenceStore.writeAtomic(sealed, to: target)
            try? fm.removeItem(at: url)
            count += 1
        }
        return count
    }

    /// 明文历史文件（v1 的 `messages.json` 与 v0 的 `<uuid>.json`）
    static func plaintextHistoryFiles(root: URL? = nil) -> [URL] {
        let fm = FileManager.default
        let dir = PersistenceStore.charactersDirectory(inRoot: root ?? PersistenceStore.rootURL)
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for entry in entries {
            if entry.hasDirectoryPath {
                let json = entry.appendingPathComponent("messages.json")
                if fm.fileExists(atPath: json.path) { out.append(json) }
            } else if entry.pathExtension == "json", entry.lastPathComponent != "index.json",
                      UUID(uuidString: entry.deletingPathExtension().lastPathComponent) != nil {
                out.append(entry)
            }
        }
        return out.sorted { $0.path < $1.path }
    }
}

/// UI 该给用户看哪一面（纯逻辑，UI 与验收台共用同一份口径）。
///
/// 这是 8.4-c「UI 路不可读」的**可判定**那一半：视图只许照 `face` 分支渲染，
/// 台子既验这个函数，也用静态接线断言视图真的照它分支（§8.4-c）。
enum ChatHistoryGate {
    enum Face: String {
        /// 还没设口令 → 引导设口令（**这一档在 UI 上不进聊天页**，因此不产生明文历史）
        case needsPasswordSetup
        /// 有口令未解锁 → 要口令才看历史
        case needsUnlock
        /// 已解锁
        case ready
    }

    static func face(vaultState: HistoryGate.State) -> Face {
        switch vaultState {
        case .notConfigured: return .needsPasswordSetup
        case .locked: return .needsUnlock
        case .unlocked: return .ready
        }
    }

    /// 历史可见性：**锁定或未设口令时，一条历史都不许给出去**。
    ///
    /// 泛型而不是 `[Message]`：本文件被四五个验收台**硬编码清单**直编，其中
    /// CharacterModel 那个台子只编 `PersistenceStore.swift` 而不编 `Message.swift`——
    /// 一旦这里点名 `Message`，那个台子就会编译不过（存储层也不该依赖消息模型）。
    static func visibleMessages<T>(_ messages: [T], vaultState: HistoryGate.State) -> [T] {
        face(vaultState: vaultState) == .ready ? messages : []
    }

    /// 锁定态下给用户看的那句话（忘了口令 = 不可恢复，必须明说，§8.4-f）
    static let forgottenPasswordNotice =
        "忘记口令将**无法恢复**已加密的历史（本地不留后门密钥，服务端也没有你的口令）。"
        + "若已勾选「在这台 Mac 上记住密钥」，可用钥匙串里的密钥免密解锁。"
}

extension PersistenceStore {
    /// 口令校验块：`<根>/history.vault.enc`
    static var vaultVerifierURL: URL {
        rootURL.appendingPathComponent("history.vault.enc")
    }
}

// MARK: - 记忆库：路径与删除（需求 §8.1 / §8.3-c）

extension PersistenceStore {
    /// 记忆库根：`<根>/Memory/`（**纯路径**，不落盘——建目录由调用方决定）
    static func memoryDirectory(inRoot root: URL) -> URL {
        root.appendingPathComponent("Memory", isDirectory: true)
    }

    static var memoryDirectory: URL { memoryDirectory(inRoot: rootURL) }

    /// 一个角色的记忆库文件：`<根>/Memory/<id>.db`。
    ///
    /// **这条公式与 `Services/Memory/ChatMemoryAdapter.swift` 的 `MemoryRegistry.memoryDirectory` /
    /// `dbPath(for:)` 必须逐字一致。** 本文件不依赖 Services 层（它被 9 个验收台的硬编码清单独编），
    /// 所以只能重复这条公式；验收台用**静态接线断言**（读那两份源码，核 `Memory` 段与 `<uuid>.db` 段）
    /// 把两者钉在一起——不然哪天一边改了、另一边还按老路径读，「记忆还在不在」就变成玄学。
    static func memoryDatabaseURL(inRoot root: URL, characterId: UUID) -> URL {
        memoryDirectory(inRoot: root).appendingPathComponent("\(characterId.uuidString).db")
    }

    static func memoryDatabaseURL(for characterId: UUID) -> URL {
        memoryDatabaseURL(inRoot: rootURL, characterId: characterId)
    }

    /// 记忆库的**文件家族**：主库 + SQLite 的 `-wal` / `-shm` + 资产绑定库 `<id>.assets.db` 家族。
    /// 只返回**磁盘上确实存在**的那些（§8.3 的身份哈希与 §8.3-c 的删除都按这份清单走，
    /// 「记忆身份」因此是「这份记忆在磁盘上的全部字节」，不是「主库那一个文件」）。
    static func memoryFiles(for characterId: UUID, root: URL? = nil) -> [URL] {
        let fm = FileManager.default
        let base = memoryDatabaseURL(inRoot: root ?? rootURL, characterId: characterId)
        let assetsBase = base.deletingLastPathComponent()
            .appendingPathComponent(base.deletingPathExtension().lastPathComponent + ".assets.db")
        var out: [URL] = []
        for stem in [base, assetsBase] {
            for suffix in ["", "-wal", "-shm"] {
                let url = URL(fileURLWithPath: stem.path + suffix)
                if fm.fileExists(atPath: url.path) { out.append(url) }
            }
        }
        return out
    }

    /// 该角色所属的**记忆分区**（从 `characters/index.json` 读 `memoryNamespace`；
    /// 字段缺省或整表读不出来 → 退回 `id.uuidString`，与 `Character` 解码的默认值同一条口径）。
    /// §8.3 用它说清「这份记忆属于谁」——换资产不该让人怀疑记忆换了主人。
    static func memoryNamespace(for characterId: UUID, root: URL? = nil) -> String {
        let url = (root ?? rootURL).appendingPathComponent("characters/index.json")
        guard let data = try? Data(contentsOf: url) else { return characterId.uuidString }
        struct Probe: Decodable { let id: UUID; let memoryNamespace: String? }
        guard let probes = try? JSONDecoder().decode([Probe].self, from: data) else {
            return characterId.uuidString
        }
        return probes.first { $0.id == characterId }?.memoryNamespace ?? characterId.uuidString
    }

    /// §8.3-c：删掉一个角色的记忆库文件家族，返回被删掉的**相对路径**清单。
    ///
    /// **只有「删除角色」这条路会调它**；资产替换的路（`CharacterAssetReplacement`）一个字都不许碰
    /// 记忆——那条路走的是 `memoryGuard`，见 §8.3-a。
    @discardableResult
    static func removeMemory(for characterId: UUID, root: URL? = nil) -> [String] {
        let fm = FileManager.default
        let theRoot = root ?? rootURL
        var removed: [String] = []
        for url in memoryFiles(for: characterId, root: theRoot) {
            do {
                try fm.removeItem(at: url)
                removed.append(relativePath(of: url, under: theRoot))
            } catch {
                print("[PersistenceStore] 删除记忆文件失败 \(url.path)：\(error.localizedDescription)")
            }
        }
        return removed
    }
}

// MARK: - 两种「角色身份」：资产身份 vs 记忆身份（需求 §8.3）

/// 一个文件的身份：相对路径 + 内容 sha256 + 字节数。
struct FileDigest: Equatable, Sendable, Codable {
    var path: String
    var sha256: String
    var bytes: Int
}

/// **资产身份** = `characters/<id>/assets/` 整棵树的逐文件内容哈希。
/// 用户**可以**换它（§8.2）；一旦换了，它必须变（否则「用上新资产」是句空话）。
struct AssetIdentity: Equatable, Sendable {
    var characterId: UUID
    /// 按 `path` 排序
    var files: [FileDigest]
    /// 逐文件内容指纹：`sha256("path sha256\n…")`。**逐文件**而不是只看目录 mtime ——
    /// 「同名同大小但内容不同」的自定义资产在有 mtime 精度问题的文件系统上会被漏掉。
    var fingerprint: String
    var bytes: Int

    var isEmpty: Bool { files.isEmpty }
}

/// **记忆身份** = `Memory/<id>.db` 家族（含 `-wal` / `-shm` / `.assets.db`）的逐文件内容哈希。
/// 用户**不可以**换它（§8.3）：任何「替换 / 导入 / 导出」之后它必须逐字节不变。
struct MemoryIdentity: Equatable, Sendable {
    var characterId: UUID
    /// 这份记忆挂在哪个分区（§3 S2：分区不同 = 互不相干的记忆）
    var namespace: String
    var files: [FileDigest]
    var fingerprint: String
    var bytes: Int

    /// 还没有任何记忆文件（新角色没聊过 = 正常态，不是错误）
    var isAbsent: Bool { files.isEmpty }
}

/// 两种身份的**唯一**计算入口。放在一起是为了让「分开」这件事可断言：
/// 它们用同一套哈希算法，但作用在**互不相交**的路径集合上（见 `pathSetsAreDisjoint`）。
enum CharacterIdentity {

    /// 列出 `root` 下的一棵子树的逐文件摘要（只算普通文件；`.DS_Store` 这类隐藏文件也**算**，
    /// 因为「逐字节不变」的判据不该自带豁免）
    static func digests(root: URL, skipNames: Set<String> = []) -> [FileDigest] {
        let fm = FileManager.default
        var out: [FileDigest] = []
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return out
        }
        for case let item as URL in walker {
            if skipNames.contains(item.lastPathComponent) { continue }
            let isFile = (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
            guard isFile, let data = try? Data(contentsOf: item) else { continue }
            out.append(FileDigest(path: PersistenceStore.relativePath(of: item, under: root),
                                  sha256: PersistenceStore.sha256Hex(data),
                                  bytes: data.count))
        }
        return out.sorted { $0.path < $1.path }
    }

    static func fingerprint(of files: [FileDigest]) -> String {
        PersistenceStore.sha256Hex(Data(files.map { "\($0.path) \($0.sha256)" }
            .joined(separator: "\n").utf8))
    }

    /// 资产身份（§8.2）。作用域**只有** `characters/<id>/assets/`：
    /// `asset-versions/` 存档、`messages.*` 历史、`Memory/` 记忆**都不在里面**——
    /// 所以「换个资产版本」不会顺手动到历史与记忆。
    static func assets(of characterId: UUID, root: URL? = nil) -> AssetIdentity {
        let dir = PersistenceStore.characterAssetsDirectory(inRoot: root ?? PersistenceStore.rootURL,
                                                           characterId: characterId)
        let files = digests(root: dir)
        return AssetIdentity(characterId: characterId, files: files,
                             fingerprint: fingerprint(of: files),
                             bytes: files.reduce(0) { $0 + $1.bytes })
    }

    /// 记忆身份（§8.3）。作用域**只有** `Memory/` 下这个角色的文件家族。
    static func memory(of characterId: UUID, root: URL? = nil) -> MemoryIdentity {
        let theRoot = root ?? PersistenceStore.rootURL
        let files = PersistenceStore.memoryFiles(for: characterId, root: theRoot).map { url -> FileDigest in
            let data = (try? Data(contentsOf: url)) ?? Data()
            return FileDigest(path: PersistenceStore.relativePath(of: url, under: theRoot),
                              sha256: PersistenceStore.sha256Hex(data),
                              bytes: data.count)
        }.sorted { $0.path < $1.path }
        return MemoryIdentity(characterId: characterId,
                              namespace: PersistenceStore.memoryNamespace(for: characterId, root: theRoot),
                              files: files,
                              fingerprint: fingerprint(of: files),
                              bytes: files.reduce(0) { $0 + $1.bytes })
    }

    /// §8.3 的结构判据：**资产路径集合与记忆路径集合互不相交**。
    ///
    /// 这一条比「替换后哈希没变」更根本：只要两个集合有交集，就会存在一条
    /// 「换资产顺带把记忆也换掉」的路径，而那正是需求点名禁止的。
    /// 有交集时 `overlap` 里是那些路径本身（报错要给路径，不能只说「有交集」）。
    static func pathSetsAreDisjoint(characterId: UUID, root: URL? = nil) -> (disjoint: Bool,
                                                                            assets: [String],
                                                                            memory: [String],
                                                                            overlap: [String]) {
        let theRoot = root ?? PersistenceStore.rootURL
        let assetPaths = Set(assets(of: characterId, root: theRoot).files.map(\.path))
        let memoryPaths = Set(memory(of: characterId, root: theRoot).files.map(\.path))
        let overlap = assetPaths.intersection(memoryPaths).sorted()
        return (overlap.isEmpty, assetPaths.sorted(), memoryPaths.sorted(), overlap)
    }
}

// MARK: - 角色资产替换 / 回退（需求 §8.2，护栏对接 §8.3）

/// 把某个角色的整棵 `assets/` 换成另一份，**并把换下来那份存成可回退的版本**。
///
/// ## 为什么要有「版本」这一层
///
/// 需求 §8.2 只要「换完生效」，但「生效」是**不可逆**的：用户换了一版立绘不满意，
/// 原来那份就没了。所以每次替换前先把当前那份**整棵复制**到
/// `characters/<id>/asset-versions/<vNNNN>/`（连同当时的 `stage.entry` / `avatarImagePath`
/// 一起记进 `manifest.json`），于是「旧资产可识别（有哪些版本、各是什么指纹）、可回退（回到哪一版）」。
///
/// ## 存档放在哪，为什么
///
/// 放在**角色目录下、`assets/` 之外**：
/// 1. 它不属于「资产身份」（资产身份只看 `assets/`），所以存档不会让替换判据自欺；
/// 2. 它跟着角色走——删角色时随 `characters/<id>/` 一起清掉；
/// 3. 角色包导出只走 `assets/`（`CharacterPackExporter`），存档**不会**被打进包里。
///
/// ## 与记忆的护栏（§8.3）
///
/// 每次替换前后各取一次 `CharacterIdentity.memory`。**变了就报错并把资产回滚**。
/// 记忆本身回滚不了——它没有备份，这**正是**「记忆不可替换」的意思：
/// 资产换错了可以再换回来，记忆动错了就没有「回来」这回事。
enum CharacterAssetReplacement {

    /// 版本存档目录名（在 `characters/<id>/` 下，与 `assets/` 平级）
    static let versionsDirectoryName = "asset-versions"
    static let versionManifestName = "manifest.json"
    /// 存档目录里放文件树的那一层
    static let versionFilesDirectoryName = "files"

    /// **「可替换」开关**（需求 §8.2）。生产恒为 true。
    /// 验收台用 `MINESIDE_ASSET_REPLACE_DISABLED=1` 关掉它，证明 §8.2 的判据**能变红**
    /// （与 `HistoryCipher.encryptionDisabledForSelfTest` 同一套路）。
    static var replacementEnabled: Bool =
        ProcessInfo.processInfo.environment["MINESIDE_ASSET_REPLACE_DISABLED"] != "1"

    /// **反例注入，只给验收台用**：让「替换」这一步故意去动记忆库。
    /// 生产环境没人设这个环境变量 → 恒 false。它存在的唯一目的，是证明 §8.3 的判据**不是恒真**：
    /// 一旦真有代码把记忆碰了，那条 `sha256 不变` 一定会红。
    static var memorySabotageForSelfTest: Bool =
        ProcessInfo.processInfo.environment["MINESIDE_ASSET_REPLACE_TOUCHES_MEMORY"] == "1"

    enum Failure: Error, Equatable, LocalizedError {
        /// 开关关掉了（§8.2 的反例自检走这条）
        case disabled
        case sourceNotFound(String)
        case sourceOverlapsTarget(String)
        case noSuchVersion(String)
        /// 回退后重新算出来的指纹与存档时记的不一致——**回退不是「大致还原」**
        case restoreMismatch(version: String, expected: String, actual: String)
        /// 护栏：替换/回退之后记忆身份变了。这是实现 bug，不是用户能造成的
        case memoryChanged(characterId: String, before: String, after: String)
        case io(String)

        var errorDescription: String? {
            switch self {
            case .disabled:
                return "资产替换已被关闭（本机策略）"
            case let .sourceNotFound(p):
                return "要换上的资产不在：\(p)"
            case let .sourceOverlapsTarget(p):
                return "源目录与目标资产目录相互包含，拒绝替换：\(p)"
            case let .noSuchVersion(id):
                return "没有这一版资产存档：\(id)"
            case let .restoreMismatch(version, expected, actual):
                return "回退到 \(version) 后指纹对不上（期望 \(expected.prefix(16))，实得 \(actual.prefix(16))）"
            case let .memoryChanged(id, before, after):
                return "资产替换动了记忆库（\(id)：\(before.prefix(16)) → \(after.prefix(16))），已拒绝并回滚资产"
            case let .io(reason):
                return "资产替换失败：\(reason)"
            }
        }
    }

    /// 一版资产存档。**每一栏都来自磁盘上的真实结果**（`files` 是逐文件 sha256）。
    struct Version: Codable, Equatable {
        var id: String
        var characterId: String
        var createdAt: Date
        /// 为什么存下这一版（"替换前存档" / "回退前自动存档" …）——「可识别」的一部分
        var reason: String
        var fingerprint: String
        var fileCount: Int
        var bytes: Int
        var files: [FileDigest]
        /// 存档时角色记录里的 `stage.entry`（回退时要把它一起还回去，否则树的入口对不上）
        var stageEntry: String?
        /// 存档时角色记录里的 `avatarImagePath`
        var avatarImagePath: String?

        /// 存档文件在磁盘上的位置
        var directory: URL? = nil
    }

    /// 一次替换 / 回退的结果。`before` / `after` 都是**实测**的，不是「应该变成」。
    struct Outcome {
        var characterId: UUID
        /// "替换" / "回退"
        var operation: String
        /// 本次把「动手之前的那一份」存成了哪个版本（回退时可再回到它）
        var archivedVersionId: String?
        var activeBefore: AssetIdentity
        var activeAfter: AssetIdentity
        var memoryBefore: MemoryIdentity
        var memoryAfter: MemoryIdentity

        var summary: String {
            "\(operation)：资产 \(activeBefore.fingerprint.prefix(12)) → \(activeAfter.fingerprint.prefix(12))"
                + " · 旧版本存档 \(archivedVersionId ?? "无（原本就没有资产）")"
                + " · 记忆 \(memoryBefore.fingerprint.prefix(12)) → \(memoryAfter.fingerprint.prefix(12))"
        }
    }

    // MARK: 路径

    static func versionsDirectory(characterId: UUID, root: URL? = nil) -> URL {
        PersistenceStore.characterDirectory(inRoot: root ?? PersistenceStore.rootURL, characterId: characterId)
            .appendingPathComponent(versionsDirectoryName, isDirectory: true)
    }

    static func versionDirectory(characterId: UUID, versionId: String, root: URL? = nil) -> URL {
        versionsDirectory(characterId: characterId, root: root)
            .appendingPathComponent(versionId, isDirectory: true)
    }

    // MARK: 版本清单

    /// 该角色的全部资产存档，**新的在前**（按 id 的序号倒序；id 形如 `v0001`）。
    static func versions(of characterId: UUID, root: URL? = nil) -> [Version] {
        let fm = FileManager.default
        let dir = versionsDirectory(characterId: characterId, root: root)
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles]) else { return [] }
        var out: [Version] = []
        for entry in entries where entry.hasDirectoryPath {
            let manifest = entry.appendingPathComponent(versionManifestName)
            guard let data = try? Data(contentsOf: manifest),
                  let version = try? PersistenceStore.decode(Version.self, from: data) else { continue }
            var v = version
            v.directory = entry
            out.append(v)
        }
        return out.sorted { $0.id > $1.id }
    }

    /// 下一版号（`v0001` 起，按已有存档的最大序号 +1 **且**避开已占用的目录名）。
    static func nextVersionId(characterId: UUID, root: URL? = nil) -> String {
        let used = Set(versions(of: characterId, root: root).map(\.id))
        var n = used.count + 1
        while used.contains(String(format: "v%04d", n)) { n += 1 }
        return String(format: "v%04d", n)
    }

    // MARK: 替换

    /// 把 `characterId` 的整棵 `assets/` 换成 `source` 目录的内容。
    ///
    /// 步骤（每一步都有可失败的判据，见验收台 §8.2/§8.3）：
    /// 1. 开关关着 → 直接抛 `.disabled`（**什么都不写**）；
    /// 2. 源不在 / 源与目标相互包含 → 抛错（不清空资产，半个状态都不留）；
    /// 3. 存档当前资产（`asset-versions/<新版本号>/`，逐字节复制 + 写 `manifest.json`）；
    /// 4. 清空 `assets/` 再整棵拷入源；
    /// 5. **记忆护栏**：前后各取一次记忆身份，变了就回滚资产并抛 `.memoryChanged`。
    @discardableResult
    static func replaceAssets(characterId: UUID,
                              withDirectory source: URL,
                              stageEntry: String? = nil,
                              avatarImagePath: String? = nil,
                              reason: String = "替换前存档",
                              root: URL? = nil) throws -> Outcome {
        let fm = FileManager.default
        let theRoot = root ?? PersistenceStore.rootURL
        guard replacementEnabled else { throw Failure.disabled }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isDir), isDir.boolValue else {
            throw Failure.sourceNotFound(source.path)
        }
        let assetsDir = PersistenceStore.characterAssetsDirectory(inRoot: theRoot, characterId: characterId)
        let srcPath = source.standardizedFileURL.path
        let dstPath = assetsDir.standardizedFileURL.path
        guard srcPath != dstPath,
              !srcPath.hasPrefix(dstPath + "/"),
              !dstPath.hasPrefix(srcPath + "/") else {
            throw Failure.sourceOverlapsTarget(source.path)
        }

        let memoryBefore = CharacterIdentity.memory(of: characterId, root: theRoot)
        let before = CharacterIdentity.assets(of: characterId, root: theRoot)

        // 3. 存档当前（没有资产就不存：一个空版本的存档只会在回退时把用户清空）
        var archived: String?
        if !before.isEmpty {
            archived = try archive(before, characterId: characterId, stageEntry: stageEntry,
                                   avatarImagePath: avatarImagePath, reason: reason, root: theRoot)
        }

        // 4. 换
        do {
            try replaceTree(at: assetsDir, with: source)
        } catch let failure as Failure {
            if let archived { try? restoreAssets(characterId: characterId, versionId: archived, root: theRoot) }
            throw failure
        } catch {
            if let archived { try? restoreAssets(characterId: characterId, versionId: archived, root: theRoot) }
            throw Failure.io(error.localizedDescription)
        }

        // 5. 反例注入（只在验收台开着）：故意动记忆 —— §8.3 的判据必须因此变红
        if memorySabotageForSelfTest { sabotageMemory(characterId: characterId, root: theRoot) }

        let memoryAfter = CharacterIdentity.memory(of: characterId, root: theRoot)
        guard memoryAfter == memoryBefore else {
            // 资产回滚得回来；记忆回滚不回来 —— 这正是「记忆不可替换」
            if let archived { try? restoreAssets(characterId: characterId, versionId: archived, root: theRoot) }
            else { try? fm.removeItem(at: assetsDir) }
            throw Failure.memoryChanged(characterId: characterId.uuidString,
                                        before: memoryBefore.fingerprint,
                                        after: memoryAfter.fingerprint)
        }

        let after = CharacterIdentity.assets(of: characterId, root: theRoot)
        return Outcome(characterId: characterId, operation: "替换", archivedVersionId: archived,
                       activeBefore: before, activeAfter: after,
                       memoryBefore: memoryBefore, memoryAfter: memoryAfter)
    }

    // MARK: 回退

    /// 回到某一版存档（§8.2「旧资产可回退」）。
    ///
    /// 回退**本身也可回退**：动手前先把「当前这一份」存成一个新版本，
    /// 所以「回退 → 后悔 → 再回退」是走得通的。回退完的声音判据是
    /// 「逐文件摘要与存档里记的**完全一致**」，不是「大致像原来那样」。
    @discardableResult
    static func revertAssets(characterId: UUID,
                             toVersionId: String,
                             reason: String = "回退前自动存档",
                             root: URL? = nil) throws -> Outcome {
        let theRoot = root ?? PersistenceStore.rootURL
        guard replacementEnabled else { throw Failure.disabled }

        let all = versions(of: characterId, root: theRoot)
        guard let target = all.first(where: { $0.id == toVersionId }) else {
            throw Failure.noSuchVersion(toVersionId)
        }

        let memoryBefore = CharacterIdentity.memory(of: characterId, root: theRoot)
        let before = CharacterIdentity.assets(of: characterId, root: theRoot)

        var archived: String?
        if !before.isEmpty {
            archived = try archive(before, characterId: characterId, reason: reason, root: theRoot)
        }

        do {
            try restoreAssets(characterId: characterId, versionId: toVersionId, root: theRoot)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.io(error.localizedDescription)
        }

        if memorySabotageForSelfTest { sabotageMemory(characterId: characterId, root: theRoot) }

        let after = CharacterIdentity.assets(of: characterId, root: theRoot)
        guard after.files == target.files, after.fingerprint == target.fingerprint else {
            throw Failure.restoreMismatch(version: toVersionId, expected: target.fingerprint,
                                          actual: after.fingerprint)
        }
        let memoryAfter = CharacterIdentity.memory(of: characterId, root: theRoot)
        guard memoryAfter == memoryBefore else {
            if let archived { try? restoreAssets(characterId: characterId, versionId: archived, root: theRoot) }
            throw Failure.memoryChanged(characterId: characterId.uuidString,
                                        before: memoryBefore.fingerprint,
                                        after: memoryAfter.fingerprint)
        }
        return Outcome(characterId: characterId, operation: "回退", archivedVersionId: archived,
                       activeBefore: before, activeAfter: after,
                       memoryBefore: memoryBefore, memoryAfter: memoryAfter)
    }

    // MARK: 内部

    /// 把一份资产整棵存进 `asset-versions/<新版本号>/`，并写 manifest。
    private static func archive(_ identity: AssetIdentity,
                                characterId: UUID,
                                stageEntry: String? = nil,
                                avatarImagePath: String? = nil,
                                reason: String,
                                root: URL) throws -> String {
        let fm = FileManager.default
        let versionId = nextVersionId(characterId: characterId, root: root)
        let dir = versionDirectory(characterId: characterId, versionId: versionId, root: root)
        let files = dir.appendingPathComponent(versionFilesDirectoryName, isDirectory: true)
        do {
            try fm.createDirectory(at: files, withIntermediateDirectories: true)
            let assetsDir = PersistenceStore.characterAssetsDirectory(inRoot: root, characterId: characterId)
            try copyTree(from: assetsDir, to: files)
        } catch {
            try? fm.removeItem(at: dir)
            throw Failure.io("存档失败：\(error.localizedDescription)")
        }

        // 存档必须与动手前**逐文件一致**，否则「可回退」是空话
        let archivedDigests = CharacterIdentity.digests(root: files)
        guard CharacterIdentity.fingerprint(of: archivedDigests) == identity.fingerprint else {
            try? fm.removeItem(at: dir)
            throw Failure.restoreMismatch(version: versionId, expected: identity.fingerprint,
                                          actual: CharacterIdentity.fingerprint(of: archivedDigests))
        }

        let version = Version(id: versionId, characterId: characterId.uuidString, createdAt: Date(),
                              reason: reason, fingerprint: identity.fingerprint,
                              fileCount: identity.files.count, bytes: identity.bytes,
                              files: identity.files,
                              stageEntry: stageEntry, avatarImagePath: avatarImagePath)
        do {
            let data = try PersistenceStore.encode(version)
            try PersistenceStore.writeAtomic(data, to: dir.appendingPathComponent(versionManifestName))
        } catch {
            try? fm.removeItem(at: dir)
            throw Failure.io("写版本清单失败：\(error.localizedDescription)")
        }
        return versionId
    }

    /// 把 `assets/` 换成源目录的内容（先整棵清掉，再整棵拷入）。
    private static func replaceTree(at target: URL, with source: URL) throws {
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            try copyTree(from: source, to: target)
        } catch {
            throw Failure.io(error.localizedDescription)
        }
    }

    /// 从某个版本的存档还原 `assets/`。
    private static func restoreAssets(characterId: UUID, versionId: String, root: URL) throws {
        let files = versionDirectory(characterId: characterId, versionId: versionId, root: root)
            .appendingPathComponent(versionFilesDirectoryName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: files.path) else {
            throw Failure.noSuchVersion(versionId)
        }
        let assetsDir = PersistenceStore.characterAssetsDirectory(inRoot: root, characterId: characterId)
        try replaceTree(at: assetsDir, with: files)
    }

    /// 逐字节整棵复制（文件属性不复制——本仓库的判据是**内容**，不是 inode 时间戳）
    private static func copyTree(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        guard let walker = fm.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey,
                                                                                 .isDirectoryKey]) else {
            throw Failure.sourceNotFound(source.path)
        }
        for case let item as URL in walker {
            let values = try item.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if values.isDirectory == true {
                try fm.createDirectory(at: destination.appendingPathComponent(
                    PersistenceStore.relativePath(of: item, under: source), isDirectory: true),
                                       withIntermediateDirectories: true)
            } else if values.isRegularFile == true {
                let target = destination.appendingPathComponent(
                    PersistenceStore.relativePath(of: item, under: source))
                try fm.createDirectory(at: target.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                try Data(contentsOf: item).write(to: target, options: .atomic)
            }
        }
    }

    /// **反例注入**（只在验收台开着）：往记忆库里追加一段字节。
    /// 这段代码存在的唯一目的，是让 §8.3 的 `sha256 不变` 判据**能变红**——
    /// 一个从来没有红过的判据不能算判据。生产环境 `memorySabotageForSelfTest` 恒为 false。
    private static func sabotageMemory(characterId: UUID, root: URL) {
        let fm = FileManager.default
        let target = PersistenceStore.memoryDatabaseURL(inRoot: root, characterId: characterId)
        if !fm.fileExists(atPath: target.path) {
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("SABOTAGE-反例注入-记忆被动了".utf8)
                .write(to: PersistenceStore.memoryDatabaseURL(inRoot: root, characterId: characterId))
            return
        }
        let existing = (try? Data(contentsOf:
            PersistenceStore.memoryDatabaseURL(inRoot: root, characterId: characterId))) ?? Data()
        try? (existing + Data("\nSABOTAGE-反例注入-记忆被动了\n".utf8))
            .write(to: PersistenceStore.memoryDatabaseURL(inRoot: root, characterId: characterId))
    }
}
