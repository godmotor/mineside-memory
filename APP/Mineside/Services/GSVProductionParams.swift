import Foundation

// MARK: - GPT-SoVITS 生产推理参数（聊天页与嘴域共用）

/// 本机 GPT-SoVITS `/tts` 的生产参数：聊天页（`HTTPTTSService`）和嘴域（`SovitsTTSProvider`）
/// **共用这一份**，两条路不能各说各的。
///
/// 不传这两个参数时，api_v2 用它自己的默认值：v5dev 跑 **32 步**，并且 `parallel_infer=true`
/// （走批推理，绕开加速过的串行 AR 解码）。生产基线是 4 步、串行 AR。
/// 100 句同 seed 实测，4 步串行加上加速后 RTF p50 是 0.52，音色和 CER 都在换 seed 的噪声底以内
/// （证据：DevelopTools/tts-eval/results/opt/opt_report.xlsx）。
/// CFG 不在这里传：服务端默认 1.30，就是验收过的那一档。
///
/// 单独成文件、不依赖任何别的类型：聊天页的验收台只编 `HTTPTTSService.swift`，
/// 嘴域的验收台只编 `SovitsTTSProvider.swift`，两边都要能单独编过。
public enum GSVProductionParams {
    public static let sampleSteps = 4
    public static let queryItems: [URLQueryItem] = [
        .init(name: "sample_steps", value: String(sampleSteps)),
        .init(name: "parallel_infer", value: "false"),
    ]
}
