import Foundation

/// 端侧模型未接入时的占位回复。
/// 用 Selen 的语气回用户最后一句，避免出现"还没安装模型"这种调试话术。
final class MockLLMService: LLMService, @unchecked Sendable {
    private var task: Task<Void, Never>?

    func streamChat(messages: [Message], settings: AppSettings, character: Character,
                    promptOverride: String?) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            task = Task {
                // 分层 prompt 下最后一条 user 消息就是整条 prompt，取 [问题] 段才像在回应。
                let userText: String
                if let promptOverride {
                    userText = Self.question(in: promptOverride)
                } else {
                    userText = messages.last(where: { $0.role == .user })?
                        .content.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                }
                let nImages = messages.compactMap(\.imagePaths).map(\.count).reduce(0, +)
                let reply: String
                if userText.isEmpty {
                    reply = "嗯？怎么不说话啦。我在这儿呢。"
                } else {
                    let pool: [String] = [
                        "「\(userText)」……嗯，我听懂啦。\n（小声）不过我现在还没接上脑子，你先陪我聊会儿好不好。",
                        "你说的我都听到啦～\n等下我们再接上真正的小脑袋，现在先让我用耳朵听你讲。",
                        "嗯——这个有意思。\n我现在还只是个影子，不过你说的每一句我都有在记。"
                    ]
                    reply = pool.randomElement() ?? pool[0]
                }
                // 演示模式下图片一样要**明说**丢掉，不能静默
                let full = nImages > 0
                    ? reply + "\n（对了，我现在还看不懂图，你发的 \(nImages) 张图我暂时看不到。）"
                    : reply
                for char in full {
                    if Task.isCancelled { break }
                    continuation.yield(String(char))
                    try? await Task.sleep(for: .milliseconds(45))
                }
                continuation.finish()
            }
        }
    }

    /// 从 `selen_format` 分层 prompt 里取 `[问题]` 段。
    static func question(in prompt: String) -> String {
        guard let r = prompt.range(of: "[问题]\n") else { return prompt }
        let rest = prompt[r.upperBound...]
        let end = rest.range(of: "<|im_end|>")?.lowerBound ?? rest.endIndex
        return String(rest[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func translate(text: String, targetLang: String, settings: AppSettings) async throws -> String {
        try await Task.sleep(for: .milliseconds(200))
        return ""
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}
