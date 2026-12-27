import Foundation

struct Message: Identifiable, Codable, Sendable {
    var id: UUID = UUID()
    var characterId: UUID?
    var role: ChatRole
    var content: String
    var timestamp: Date = Date()
    var isStreaming: Bool = false
    var ttsAudioPath: String? = nil
    /// 带 `[情绪]` 标签的回复：每段在 `ttsAudioPath` 里的起播时刻（秒），气泡按它逐段高亮。
    /// nil = 没有分段（普通朗读 / 旧消息）。
    var ttsSpanStarts: [Double]? = nil
    /// 这条音频是她唱的歌，不是朗读。nil / false = 普通语音。
    var voiceNoteIsSong: Bool? = nil
    /// 服务端为这一轮选择了语音；与用户的全局显示偏好分开保存。
    var voiceNote: Bool? = nil
    var bridgeUnreachable: Bool? = nil
    var retryUserMessageId: UUID? = nil
    var imagePaths: [String]? = nil
    var translation: String? = nil
    /// 语音气泡展开出来的文字。
    /// 她说话时 `content` 本来就有字，这里只是「展开/收起」；
    /// 纯音频（别人发的语音）才走本地 whisper 识别。nil = 没展开。
    var transcript: String? = nil
    /// 这一条回复花掉的 token（输入含上下文与检索，所以通常远大于输出）。
    /// nil = 这条路没有返回用量（比如本地 mock），界面就不显示，不拿 0 冒充。
    var promptTokens: Int? = nil
    var completionTokens: Int? = nil

    init(characterId: UUID? = nil, role: ChatRole, content: String, isStreaming: Bool = false, imagePaths: [String]? = nil) {
        self.characterId = characterId
        self.role = role
        self.content = content
        self.isStreaming = isStreaming
        self.imagePaths = imagePaths
    }
}
