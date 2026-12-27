import Foundation

/// 端侧埋点：每轮对话一行 JSON（JSONL），落在 `<Application Support>/metrics.jsonl`。
///
/// 为什么是 append-only JSONL：
/// - 一边写一边能读，`summary()` 不需要把写者停下来；
/// - 单行损坏只丢一行，不会让整个文件失效；
/// - 写失败**绝不能拖垮聊天**——录制走串行队列 + try?，异常只 NSLog。
///
/// 需求 §2.3 把「首字延迟」列为当前零测量的项；这里补上 TTFT / 本轮耗时 / 字符数，
/// 并提供只读汇总 `summary()` 给后续 UI 接（本文件不引用任何视图类型，不阻塞别人编译）。
final class MetricsRecorder {

    /// 一轮的埋点记录。字段名即 UI/分析侧的契约，改动要同步。
    struct Turn: Codable {
        var ts: String                 // ISO8601（本地时区）
        var characterId: String
        var turn: Int                  // 本进程内第几轮（从 1 起）
        var backend: String            // mock | api:<name> | ollama:<model>
        var ttftMs: Double?            // 首字延迟；取消/失败且未出字时为 nil
        var totalMs: Double            // 本轮耗时（从点击发送到流结束）
        var chars: Int                 // 回复字符数
        var chunks: Int                // 收到的流式分片数
        var memoryEnabled: Bool
        var memoryFacts: Int           // 本轮写入记忆库的事实数
        var retrievalHits: Int         // 本轮 [检索结果] 命中条数
        var cancelled: Bool
        var error: String?
    }

    /// 只读汇总（后续 UI 可直接展示；也可被验收台断言）。
    struct Summary: Codable {
        var turns: Int = 0
        var ttftSamples: Int = 0
        var ttftP50Ms: Double? = nil
        var ttftP90Ms: Double? = nil
        var avgTotalMs: Double = 0
        var avgChars: Double = 0
        var cancellations: Int = 0
        var errors: Int = 0
        var lastTs: String? = nil
    }

    /// 模型装载/卸载事件（需求 §4.4「动态加载/卸载」）。字段名即契约。
    ///
    /// ## 为什么另起一种记录，而不是塞进 `Turn`
    ///
    /// 写的是**同一个文件**（同 append-only JSONL 约定），但不是同一种记录。
    /// `Turn` 的字段全是必填 `Codable`，往里塞「Turn + 附加字段」会被 `loadAll()`
    /// 正常解出来并计进 `summary()`，把 `avgTotalMs` / `cancellations` 一起污染掉。
    /// 所以这里每行都带 `kind: "model_lifecycle"` 且**不带** Turn 的必填字段 →
    /// `loadAll()` 解码失败 → 静默丢弃（读法对称：`modelEvents()` 只挑本类型的行）。
    /// 与语音线的 `SpeechMetrics` 同一套写法（见那边文件头注）。
    struct ModelEvent: Codable {
        static let kind = "model_lifecycle"
        static let loadKind = "load"
        static let unloadKind = "unload"
        static let skipKind = "skip"

        var kind: String = ModelEvent.kind
        var ts: String
        /// load | unload | skip
        var event: String
        var model: String
        /// 宿主机标识（`ollama:<endpoint>` / `none` / 验收台自己的 host）
        var host: String
        /// 为什么发生：cold_start / idle / in_flight / min_residency / not_idle_enough /
        /// not_managed / load_failed / still_resident_after_unload / manual
        var reason: String
        /// 触发时的空闲时长（ms）。冷启动那条是「距上次卸载多久」。
        var idleMs: Double?
        /// 动作前后的驻留内存（字节）。**拿不到真值就是 nil，绝不拿 0 冒充**。
        var residentBytesBefore: Int?
        var residentBytesAfter: Int?
        /// 这条事件里「内存降下来了」这个说法**有没有被后端复核过**。
        /// `false` = 后端没给我们读数，别把它当成"降了"的证据。stub 环境下恒为 false。
        var verified: Bool = false
        var ok: Bool
        var error: String?
    }

    static let shared = MetricsRecorder()

    /// 验收台钩子：非 nil 时埋点文件落在该目录。生产恒为 nil。
    static var rootOverride: URL?
    static let fileName = "metrics.jsonl"

    /// 全局轮次计数（进程内）。
    private var turnCounter = 0
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "mineside.metrics")

    var fileURL: URL {
        let dir: URL
        if let override = Self.rootOverride {
            dir = override
        } else {
            dir = PersistenceStore.rootURL
        }
        return dir.appendingPathComponent(Self.fileName)
    }

    private init() {}

    // MARK: 写入

    /// 记一轮。返回落盘的那条记录（验收台/UI 可以直接用）。
    @discardableResult
    func record(_ turn: Turn) -> Turn {
        var t = turn
        lock.lock()
        turnCounter += 1
        t.turn = turnCounter
        lock.unlock()

        queue.async { [fileURL] in
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(t)
                data.append(0x0A)                       // 一行一条
                let fm = FileManager.default
                let dir = fileURL.deletingLastPathComponent()
                if !fm.fileExists(atPath: dir.path) {
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                if !fm.fileExists(atPath: fileURL.path) {
                    fm.createFile(atPath: fileURL.path, contents: nil)
                }
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                NSLog("[MetricsRecorder] 埋点写入失败（不影响聊天）：\(error.localizedDescription)")
            }
        }
        return t
    }

    /// 记一条模型装载/卸载事件。写失败同样只 NSLog——埋点绝不能拖垮聊天。
    @discardableResult
    func record(_ event: ModelEvent) -> ModelEvent {
        let fileURL = self.fileURL
        queue.async {
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(event)
                data.append(0x0A)
                let fm = FileManager.default
                let dir = fileURL.deletingLastPathComponent()
                if !fm.fileExists(atPath: dir.path) {
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                if !fm.fileExists(atPath: fileURL.path) {
                    fm.createFile(atPath: fileURL.path, contents: nil)
                }
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                NSLog("[MetricsRecorder] 模型生命周期埋点写入失败（不影响聊天）：\(error.localizedDescription)")
            }
        }
        return event
    }

    /// 只挑本类型的行——同一个文件里 `Turn` / `SpeechMetrics.FirstAudio` 的行会被跳过。
    func modelEvents() -> [ModelEvent] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { line in
            guard let obj = try? decoder.decode(ModelEvent.self, from: Data(line.utf8)),
                  obj.kind == ModelEvent.kind else { return nil }
            return obj
        }
    }

    /// 写盘是异步的（上面 `queue.async`）。验收台读文件前用它把队列排空——
    /// 否则会读到「还没写进去」然后误判成没记录。**生产不用**。
    func flush() { queue.sync {} }

    /// 便捷构造：补齐 ts / characterId / backend。
    func makeTurn(characterId: UUID, backend: String, ttftMs: Double?, totalMs: Double,
                  chars: Int, chunks: Int, memoryEnabled: Bool, memoryFacts: Int,
                  retrievalHits: Int, cancelled: Bool, error: String?) -> Turn {
        Turn(ts: Self.iso(), characterId: characterId.uuidString, turn: 0, backend: backend,
             ttftMs: ttftMs, totalMs: totalMs, chars: chars, chunks: chunks,
             memoryEnabled: memoryEnabled, memoryFacts: memoryFacts,
             retrievalHits: retrievalHits, cancelled: cancelled, error: error)
    }

    // MARK: 只读汇总

    func loadAll() -> [Turn] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap {
            try? decoder.decode(Turn.self, from: Data($0.utf8))
        }
    }

    func summary() -> Summary {
        let turns = loadAll()
        var s = Summary()
        s.turns = turns.count
        let ttfts = turns.compactMap(\.ttftMs).sorted()
        s.ttftSamples = ttfts.count
        if !ttfts.isEmpty {
            s.ttftP50Ms = Self.percentile(ttfts, 0.50)
            s.ttftP90Ms = Self.percentile(ttfts, 0.90)
        }
        if !turns.isEmpty {
            s.avgTotalMs = turns.map(\.totalMs).reduce(0, +) / Double(turns.count)
            s.avgChars = Double(turns.map(\.chars).reduce(0, +)) / Double(turns.count)
        }
        s.cancellations = turns.filter(\.cancelled).count
        s.errors = turns.filter { $0.error != nil }.count
        s.lastTs = turns.last?.ts
        return s
    }

    /// 最近 n 条（UI 展示用）。
    func recent(_ n: Int = 20) -> [Turn] { Array(loadAll().suffix(n)) }

    static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = Int((Double(sorted.count - 1) * p).rounded())
        return sorted[max(0, min(sorted.count - 1, idx))]
    }

    static func iso(_ d: Date = Date()) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone.current
        return f.string(from: d)
    }
}
