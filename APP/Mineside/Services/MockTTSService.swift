import Foundation
import AVFoundation

/// Mock TTS 服务：验证链路用，不实际合成语音。
///
/// 语义（被 `ChatViewModel.stopTTS` / 自动朗读依赖，别改）：**返回空 Data 表示"没有语音模型"**。
/// 空数据会被 `AudioPlaybackService.play` 以 `emptyData` 拒绝——上层据此提示
/// 「没有安装语音模型，我还不会说话唉」，而不是静默不出声。
///
/// 取消：以前 `cancel()` 取消的是一个**从未被赋值**的 `task`（空操作）。现在把
/// 合成延迟也包成可取消的 Task——否则「按住说话打断朗读」在 mock 模式下会
/// 看着像没生效（要等满 300ms 才返回）。
final class MockTTSService: TTSService, @unchecked Sendable {

    /// 合成延迟。验收台可以调成 0 免得白等。
    static var artificialDelay: Duration = .milliseconds(300)

    private let lock = NSLock()
    private var inFlight: Task<Void, Error>?
    /// 代际号（`Task` 不能 `===` 比较，用它判断完成时还算不算最新一次）
    private var generation: UInt64 = 0

    func synthesize(
        text: String,
        settings: AppSettings,
        voiceId: String
    ) async throws -> Data {
        let work = Task<Void, Error> {
            try await Task.sleep(for: Self.artificialDelay)
        }
        lock.lock()
        generation &+= 1
        let myGeneration = generation
        let previous = inFlight
        inFlight = work
        lock.unlock()
        previous?.cancel()

        defer {
            lock.lock()
            if generation == myGeneration { inFlight = nil }
            lock.unlock()
        }

        try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
        // 返回空 Data，UI 层据此提示「没有语音模型」
        return Data()
    }

    func cancel() {
        lock.lock()
        let work = inFlight
        inFlight = nil
        lock.unlock()
        work?.cancel()
    }
}
