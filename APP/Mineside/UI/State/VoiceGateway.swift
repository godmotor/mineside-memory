//
//  VoiceGateway.swift
//  Mineside/State
//
//  「谁帮我合成语音」的出口。
//
//  为什么需要它：ChatViewModel 属于 State 层，却直接写了
//  `ObservatoryStore.shared?.runtime` —— 那是 Views 层的单例。
//  后果有两个：
//    ① 分层破了：只编 State 的验收台被迫把整个观测台（连同它依赖的
//       Runtime/Assembly/一堆 SwiftUI 视图）都编进来，编不过就整台红；
//    ② 谁想换一个语音出口（比如以后走远程 TTS）都得改聊天逻辑。
//
//  这里只留一个函数指针：Views 层启动时把「嘴」接进来，
//  State 层调用时不需要知道它是谁、在哪一层。
//
//  语音的参数（音色、情绪参考音、RVC）全在嘴那边，这里不碰 ——
//  界面/状态层只负责「说这句话」，不负责「怎么发声」。
//

import Foundation

@MainActor
public final class VoiceGateway {

    public static let shared = VoiceGateway()

    /// 合成出来的一段语音。
    ///
    /// 这里刻意**不复用 Core 的 `MouthSpeech`**：只编 State 的验收台不编 Core，
    /// 引用它会让那些台子直接编不过。字段只留播放真正需要的。
    public struct Clip: Sendable {
        public var audioPath: String
        public var latencyMs: Int
        public var voice: String
        public var emotion: String
        /// 带情绪标签的整段：每段在音频里的起播时刻（秒）。空 = 整条一段，没有分段高亮。
        public var starts: [Double]

        public init(audioPath: String, latencyMs: Int = 0, voice: String = "", emotion: String = "",
                    starts: [Double] = []) {
            self.audioPath = audioPath
            self.latencyMs = latencyMs
            self.voice = voice
            self.emotion = emotion
            self.starts = starts
        }
    }

    /// 合成一段语音。nil = 没有接嘴，或者这次没合成出来。
    public typealias Speaker = @Sendable (String, String?) async -> Clip?

    private var speaker: Speaker?

    public init() {}

    /// Views 层启动时接上（重复接会覆盖，便于热替换）。
    public func attach(_ speaker: @escaping Speaker) {
        self.speaker = speaker
    }

    public func detach() {
        speaker = nil
    }

    public var isAttached: Bool { speaker != nil }

    public func speak(_ text: String, emotion: String? = nil) async -> Clip? {
        guard let speaker else { return nil }
        return await speaker(text, emotion)
    }
}
