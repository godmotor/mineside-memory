import AVFoundation
import Combine
import Foundation

/// TTS 音频播放层：把 `TTSService.synthesize` 返回的音频真正放出来，
/// 并把播放中的电平（0..1）暴露出去，供 Live2D 口型驱动。
///
/// 为什么是单例 + `@Published`：
/// 口型电平需要 ~30 Hz 更新。如果先写进 `ChatViewModel` 的 `@Published`、
/// 再经 `NSViewRepresentable.updateNSView` 下发，整个聊天页会被每秒重绘 30 次。
/// 这里让 `Live2DStageView.Coordinator` 直接订阅本服务，电平绕开视图树直达 WKWebView。
@MainActor
final class AudioPlaybackService: NSObject, ObservableObject {

    static let shared = AudioPlaybackService()

    /// 是否正在出声（UI 的"播放中"指示 + 舞台的说话状态）
    @Published private(set) var isPlaying = false
    @Published private(set) var isPaused = false
    /// 当前这段音频的总时长（秒）。0 = 还没加载过。
    @Published private(set) var duration: TimeInterval = 0
    /// 播放位置（秒）。拖动进度条时直接改它。
    @Published private(set) var currentTime: TimeInterval = 0

    /// 播放进度 0…1。界面上的进度条读这个。
    var progress: Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, currentTime / duration))
    }
    /// 口型开合 0..1，由**输出电平**换算（不是双正弦假动画）
    @Published private(set) var mouthOpen: Double = 0
    /// 最近一次失败原因，供 UI 提示
    @Published private(set) var lastError: String?

    // MARK: 首音频延迟的两个时间戳（需求 §2.3「首音频延迟要有埋点」）

    /// 本段音频**开始播放**的时刻（`play()` 成功返回前设置）
    private(set) var playbackStartedAt: Date?
    /// 本段音频**第一次采到非零电平**的时刻——即"人耳第一次听到声音"。
    /// 用它而不是"拿到字节"，是因为字节到手 ≠ 出声（还要解码、起播、过静音门限）。
    private(set) var firstAudibleSampleAt: Date?

    /// 一段音频里第一个非零电平之后就不再改；`play()` 重置。
    private func markAudibleIfNeeded(_ level: Double) {
        if firstAudibleSampleAt == nil, level > 0 { firstAudibleSampleAt = Date() }
    }

    private var player: AVAudioPlayer?
    private var meterTimer: DispatchSourceTimer?

    /// 电平采样频率。30 Hz 对 60 fps 的口型足够，也不会打满 JS 桥。
    private static let meterHz: Double = 30
    /// 静音门限（线性幅度）：低于此值视为不说话，避免底噪让嘴一直微张。
    private static let silenceFloor: Double = 0.012
    /// 线性幅度 → 口型开合的放大系数（语音 RMS 通常在 -30..-10 dBFS）
    private static let gain: Double = 2.6

    // MARK: - 纯函数（可离线验证，不依赖声卡）

    /// dBFS → 口型开合 0..1。
    /// `AVAudioPlayer.averagePower` 返回 -160（静音）..0（满幅）。
    /// 只拦 NaN：±inf 由 `pow` 自然落到 0 / 1，不需要额外分支。
    static func mouthOpen(fromAveragePowerDB db: Float) -> Double {
        guard !db.isNaN else { return 0 }
        let linear = pow(10.0, Double(db) / 20.0)     // -160dB → 1e-8，0dB → 1，+inf → inf
        let gated = linear < silenceFloor ? 0 : linear
        return min(1.0, gated * gain)
    }

    // MARK: - 播放

    /// 播放一段音频（WAV/MP3/AIFF…，格式由 AVAudioPlayer 自行识别）。
    /// - Returns: 音频时长（秒）。空数据或解码失败会 throw。
    @discardableResult
    func play(_ data: Data) throws -> TimeInterval {
        stop()
        guard !data.isEmpty else { throw AudioPlaybackError.emptyData }

        let p: AVAudioPlayer
        do {
            p = try AVAudioPlayer(data: data)
        } catch {
            lastError = "音频解码失败：\(error.localizedDescription)"
            throw AudioPlaybackError.decodeFailed(error.localizedDescription)
        }

        p.delegate = self
        p.isMeteringEnabled = true          // 打开电平表 —— 口型驱动的数据源
        p.prepareToPlay()
        guard p.play() else {
            lastError = "AVAudioPlayer 启动失败"
            throw AudioPlaybackError.startFailed
        }

        player = p
        lastError = nil
        firstAudibleSampleAt = nil       // 新一段音频，重新计时
        playbackStartedAt = Date()
        duration = p.duration
        currentTime = 0
        isPlaying = true
        startMetering()
        return p.duration
    }

    /// 停止播放并把口型归零（打断、切消息、退出页面都走这里）
    func stop() {
        isPaused = false
        meterTimer?.cancel()
        meterTimer = nil
        player?.stop()
        player = nil
        if isPlaying { isPlaying = false }
        if mouthOpen != 0 { mouthOpen = 0 }
        if currentTime != 0 { currentTime = 0 }
        // duration 留着：进度条要按真实长度画，不能一停就缩回去
    }

    /// 跳到某个位置（0…1）。暂停中也生效 —— 拖完再按播放从新位置继续。
    func seek(toFraction fraction: Double) {
        guard let p = player, p.duration > 0 else { return }
        let clamped = min(1, max(0, fraction))
        p.currentTime = p.duration * clamped
        currentTime = p.currentTime
    }

    /// 暂停（保留位置）；再按播放从当前位置继续。
    func pause() {
        guard let p = player, p.isPlaying else { return }
        p.pause()
        isPaused = true
        isPlaying = false
        currentTime = p.currentTime
        mouthOpen = 0
    }

    /// 从当前位置继续；已经播完则从头开始。
    func resume() {
        guard let p = player else { return }
        if p.currentTime >= p.duration - 0.05 {
            p.currentTime = 0
            currentTime = 0
        }
        guard p.play() else { return }
        isPaused = false
        isPlaying = true
        startMetering()
    }

    /// 首音频延迟（毫秒）：从 `since` 到本段音频第一次出声。
    /// 还没出声 / 从没播过 → nil（**不拿 0 冒充**，0 会被当成"瞬时"混进分位数）。
    func firstAudioLatencyMs(since: Date) -> Double? {
        guard let audible = firstAudibleSampleAt else { return nil }
        return max(0, audible.timeIntervalSince(since) * 1000)
    }

    // MARK: - 电平 → 口型

    private func startMetering() {
        meterTimer?.cancel()
        // 用 DispatchSourceTimer 而非 Timer：它在 app 与命令行（异步 main）里都靠
        // "主队列被排空"驱动，不依赖 RunLoop 具体以哪个 mode 在跑。
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 1.0 / Self.meterHz, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            // 队列就是 main ⇒ 此刻已在主 actor 上，无需再 hop
            MainActor.assumeIsolated { self?.sampleMeter() }
        }
        timer.resume()
        meterTimer = timer
    }

    private func sampleMeter() {
        guard let p = player, p.isPlaying else { return }
        // 进度跟着电平采样一起走（同一把 30Hz 定时器，不多开一个）
        currentTime = p.currentTime
        p.updateMeters()

        // 取各声道平均功率的最大值：单声道与立体声都适用
        var db = Float(-160)
        for ch in 0..<max(1, p.numberOfChannels) {
            db = max(db, p.averagePower(forChannel: ch))
        }
        let level = Self.mouthOpen(fromAveragePowerDB: db)
        // 起音快、收音慢：避免嘴抖，也不会让字与字之间闭得太干净
        mouthOpen = level > mouthOpen ? level : mouthOpen * 0.6 + level * 0.4
        markAudibleIfNeeded(level)
    }
}

// MARK: - AVAudioPlayerDelegate

extension AudioPlaybackService: AVAudioPlayerDelegate {

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            self.lastError = "播放中解码错误：\(error?.localizedDescription ?? "未知")"
            self.stop()
        }
    }
}

// MARK: - 错误

enum AudioPlaybackError: LocalizedError {
    case emptyData
    case decodeFailed(String)
    case startFailed

    var errorDescription: String? {
        switch self {
        case .emptyData:            return "TTS 返回了空音频"
        case .decodeFailed(let m):  return "音频解码失败：\(m)"
        case .startFailed:          return "音频无法开始播放"
        }
    }
}
