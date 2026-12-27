import Foundation

/// 语音链路的埋点：首音频延迟。
///
/// ## 为什么单独一个文件，而不是塞进 `MetricsRecorder.Turn`
///
/// 写的是**同一个文件**（app-core 的 `metrics.jsonl`，同目录、同 append-only JSONL 约定），
/// 但**不是同一种记录**：`MetricsRecorder.Turn` 的字段全是必填的 `Codable`，
/// 往里塞一行「Turn + 附加字段」会被 app-core 的 `loadAll()` 正常解出来并计进
/// `summary()`，把 `avgTotalMs` / `cancellations` 一起污染掉。
///
/// 所以这里的每一行都带 `kind: "first_audio"`，且**不带** Turn 的必填字段。
/// app-core 那边 `text.split("\n").compactMap { try? decoder.decode(Turn.self, from:) }`
/// 对这类行解码失败 → 静默丢弃，统计不受影响；读法对称：我只挑 `kind == "first_audio"`。
///
/// ## 路径口径
///
/// `rootOverride ?? MetricsRecorder.rootOverride ?? PersistenceStore.rootURL` + `MetricsRecorder.fileName`。
/// 生产三个 override 全为 nil → 落的就是 app-core 那个文件，**不需要改 app-core 任何一行**。
final class SpeechMetrics {

    /// 一条首音频记录。字段名即契约，改动要同步验收台。
    struct FirstAudio: Codable {
        var kind: String = SpeechMetrics.kind
        var ts: String                 // ISO8601（本地时区），与 Turn.ts 同格式
        var characterId: String
        var messageId: String?
        /// 触发方式：auto（回复自动朗读）/ manual（点播放）/ 其它
        var trigger: String
        /// TTS 后端标识：mock / http:<endpoint>
        var ttsBackend: String
        var textChars: Int
        /// 合成往返耗时（发出请求 → 拿到音频字节）
        var synthMs: Double?
        /// **首音频延迟**：从"决定朗读"到第一次采到非零电平。
        /// 未出声 → nil（不拿 0 冒充，0 会被当成"瞬时"混进分位数）
        var firstAudioMs: Double?
        /// 从决定朗读到音频播完（或被打断）
        var totalMs: Double
        var cancelled: Bool
        var error: String?
    }

    /// 一条语音输入会话记录。字段名即契约，改动要同步验收台。
    ///
    /// 与 `FirstAudio` 同文件、同 append-only 约定，靠 `kind` 分开
    /// （同一条纪律：**不带** `Turn` 的必填字段，免得被 app-core 的统计误收）。
    struct SpeechInput: Codable {
        var kind: String = SpeechMetrics.speechInputKind
        var ts: String
        /// 本次走的后端：analyzer（macOS 26 端侧新 API）/ legacy（SFSpeechRecognizer 回退）/ none
        var route: String
        var locale: String
        /// 新 API 建链/加载耗时（`prepareToAnalyze`）——"首次按下更慢"的量化解释；旧 API 为 nil
        var prepareMs: Double?
        /// **首个 partial 的时间**：从开始采集到第一段（浮动）转写回来。
        /// 没收到 → nil（不拿 0 冒充，0 会被当成"瞬时"混进分位数）。
        var firstPartialMs: Double?
        var totalMs: Double
        var textChars: Int
        var events: Int
        var volatiles: Int
        var finals: Int
        var cancelled: Bool
        var failure: String?
    }

    static let shared = SpeechMetrics()
    /// 验收台钩子：非 nil 时埋点文件落在该目录。生产恒为 nil。
    static var rootOverride: URL?
    static let kind = "first_audio"
    static let speechInputKind = "speech_input"

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "mineside.speech.metrics")
    private var counter = 0

    private init() {}

    var directory: URL {
        Self.rootOverride ?? MetricsRecorder.rootOverride ?? PersistenceStore.rootURL
    }

    var fileURL: URL {
        directory.appendingPathComponent(MetricsRecorder.fileName)
    }

    // MARK: 写入

    /// 记一条。写失败只 NSLog——埋点绝不能拖垮朗读。
    @discardableResult
    func record(_ entry: FirstAudio) -> FirstAudio {
        lock.lock(); counter += 1; lock.unlock()
        append(entry)
        return entry
    }

    /// 记一条语音输入会话。写失败同样只 NSLog：埋点不许影响识别。
    @discardableResult
    func recordSpeechInput(_ entry: SpeechInput) -> SpeechInput {
        append(entry)
        return entry
    }

    /// 两类记录共用同一个文件、同一把队列、同一份写盘逻辑（只差 `kind`）。
    private func append<T: Encodable>(_ entry: T) {
        let fileURL = self.fileURL
        queue.async {
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(entry)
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
                NSLog("[SpeechMetrics] 埋点写入失败（不影响朗读）：\(error.localizedDescription)")
            }
        }
    }

    /// 便捷构造。`trigger` 见 `Trigger`。
    func make(characterId: UUID, messageId: UUID?, trigger: Trigger, settings: AppSettings,
              textChars: Int, synthMs: Double?, firstAudioMs: Double?, totalMs: Double,
              cancelled: Bool, error: String?) -> FirstAudio {
        FirstAudio(ts: Self.iso(),
                   characterId: characterId.uuidString,
                   messageId: messageId?.uuidString,
                   trigger: trigger.rawValue,
                   ttsBackend: Self.backendLabel(settings),
                   textChars: textChars,
                   synthMs: synthMs,
                   firstAudioMs: firstAudioMs,
                   totalMs: totalMs,
                   cancelled: cancelled,
                   error: error)
    }

    enum Trigger: String {
        /// 助手回复结束后自动朗读
        case auto
        /// 用户点了播放
        case manual
    }

    /// TTS 后端标识（mock / http:<endpoint>），与 `ChatViewModel.backendLabel` 同一口味。
    nonisolated static func backendLabel(_ settings: AppSettings) -> String {
        settings.useMockTTS ? "mock" : "http:\(settings.ttsEndpoint)"
    }

    // MARK: 读回

    /// 只挑本类型的行——同一个文件里 app-core 的 `Turn` 行会被这里跳过，
    /// 反过来我的行也会被它跳过（见文件头注）。
    func loadAll() -> [FirstAudio] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { line in
            guard let obj = try? decoder.decode(FirstAudio.self, from: Data(line.utf8)),
                  obj.kind == Self.kind else { return nil }
            return obj
        }
    }

    /// 只挑语音输入那类行（同上：两份记录互不误读）
    func loadSpeechInput() -> [SpeechInput] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { line in
            guard let obj = try? decoder.decode(SpeechInput.self, from: Data(line.utf8)),
                  obj.kind == Self.speechInputKind else { return nil }
            return obj
        }
    }

    /// 首个 partial 的分位数（只统计真的收到过浮动结果的那些）。
    func firstPartialPercentile(_ p: Double) -> Double? {
        let samples = loadSpeechInput().compactMap(\.firstPartialMs).sorted()
        guard !samples.isEmpty else { return nil }
        return MetricsRecorder.percentile(samples, p)
    }

    /// 首音频延迟的分位数（只统计真的出了声的那些）。
    func firstAudioPercentile(_ p: Double) -> Double? {
        let samples = loadAll().compactMap(\.firstAudioMs).sorted()
        guard !samples.isEmpty else { return nil }
        return MetricsRecorder.percentile(samples, p)
    }

    static func iso(_ d: Date = Date()) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone.current
        return f.string(from: d)
    }
}
