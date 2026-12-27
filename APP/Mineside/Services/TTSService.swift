import Foundation

/// TTS 服务协议：定义文本转语音契约
/// 实现方：MockTTSService（系统提示音验证链路）/ HTTPTTSService（HTTP 调用本地或云端 TTS）
/// 未来：LocalTTSService（MLX/Metal 神经网络 TTS，支持 KV cache 持久 + MPS 预热）
protocol TTSService: AnyObject, Sendable {
    /// 文本合成语音
    /// - Parameters:
    ///   - text: 待合成文本
    ///   - settings: 应用设置（ttsEndpoint / ttsSpeed / **ttsModel + ttsApiModels** 等）
    ///   - voiceId: 已经解析好的音色（调用方按 `character.ttsVoiceId ?? settings.ttsVoiceId` 给）
    /// - Returns: 音频数据（PCM/WAV/MP3，由 AVAudioPlayer 自动识别）
    func synthesize(
        text: String,
        settings: AppSettings,
        voiceId: String
    ) async throws -> Data

    /// 取消当前合成
    func cancel()
}

extension TTSService {
    /// 带「角色有没有显式指定音色」的合成入口。
    ///
    /// 为什么需要它：音色优先级是 **角色显式 > API 模型自带 > settings 默认**，
    /// 而光看 `voiceId` 一个字符串分不出"角色指定的"和"settings 兜底的"——
    /// 万一角色指定的恰好等于 settings 默认值，两者完全同形。把来源显式传下来，
    /// 这条优先级才是**确定**的而不是靠启发式猜。
    ///
    /// 默认实现忽略该参数、转发给老方法：Mock 与任何外部实现都不用改。
    func synthesize(
        text: String,
        settings: AppSettings,
        voiceId: String,
        explicitVoiceId: String?
    ) async throws -> Data {
        try await synthesize(text: text, settings: settings, voiceId: voiceId)
    }
}
