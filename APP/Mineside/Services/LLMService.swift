import Foundation

/// LLM 后端抽象。
///
/// `promptOverride`：非 nil 时**整条 prompt 原样发出**（不再拼 system + messages）——
/// 记忆层开启时用的是 `<记忆>+[检索结果]+[问题]` 单条分层格式（与 `selen_format.render_input`
/// 同构，system 块已经嵌在里面），再叠一层 system 就会破坏「训练-部署-评测同构」。
protocol LLMService: AnyObject, Sendable {
    func streamChat(messages: [Message], settings: AppSettings, character: Character,
                    promptOverride: String?) -> AsyncThrowingStream<String, Error>
    func translate(text: String, targetLang: String, settings: AppSettings) async throws -> String
    /// 中止上游流。**必须在 URLSession 层真的生效**：返回后不得再产出任何 chunk。
    func cancel()
}

extension LLMService {
    /// 兼容旧调用点（无 promptOverride）。
    func streamChat(messages: [Message], settings: AppSettings, character: Character)
        -> AsyncThrowingStream<String, Error> {
        streamChat(messages: messages, settings: settings, character: character, promptOverride: nil)
    }
}

/// 传给用户看的错误：说清「哪里不行」，不留静默失败。
enum LLMError: LocalizedError {
    case badURL
    case badStatus(Int, hint: String)
    case imageRejected(count: Int, status: Int)
    case imageUnreadable(count: Int)

    var errorDescription: String? {
        switch self {
        case .badURL:
            return "模型服务地址不合法"
        case let .badStatus(code, hint):
            return "模型服务返回 HTTP \(code)\(hint.isEmpty ? "" : "：\(hint)")"
        case let .imageRejected(count, status):
            return "当前后端不支持图片输入（HTTP \(status)）：本轮附带的 \(count) 张图片没有被使用。"
                + "请改用支持视觉的模型，或不附图再试。"
        case let .imageUnreadable(count):
            return "有 \(count) 张图片读取失败（文件不存在或不可读），已中止发送——"
                + "免得你以为图发出去了。"
        }
    }
}

// MARK: - Request/Response Models

struct ChatCompletionRequest: Codable {
    struct Message: Codable {
        enum Content {
            case text(String)
            case parts([ContentPart])
        }
        let role: String
        let content: AnyCodable
        init(role: String, content: String) {
            self.role = role
            self.content = AnyCodable(string: content)
        }
        init(role: String, content: [ContentPart]) {
            self.role = role
            self.content = AnyCodable(parts: content)
        }
    }
    struct ContentPart: Codable {
        let type: String
        let text: String?
        let image_url: ImageUrl?
        init(type: String, text: String? = nil, image_url: ImageUrl? = nil) {
            self.type = type
            self.text = text
            self.image_url = image_url
        }
        struct ImageUrl: Codable {
            let url: String
            init(url: String) { self.url = url }
        }
    }
    let model: String
    let messages: [Message]
    let temperature: Double
    let max_tokens: Int
    let stream: Bool
}

struct ChatStreamChunk: Decodable {
    struct Choice: Decodable {
        struct Delta: Decodable { let content: String? }
        let delta: Delta
    }
    let choices: [Choice]
}

// MARK: - AnyCodable wrapper

struct AnyCodable: Codable {
    let value: Any
    init(string: String) { value = string }
    init(parts: [ChatCompletionRequest.ContentPart]) { value = parts }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let s = try? container.decode(String.self) { value = s }
        else if let a = try? container.decode([ChatCompletionRequest.ContentPart].self) { value = a }
        else { value = "" }
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let s = value as? String { try container.encode(s) }
        else if let a = value as? [ChatCompletionRequest.ContentPart] { try container.encode(a) }
        else { try container.encodeNil() }
    }
}
