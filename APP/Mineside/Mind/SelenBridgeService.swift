import Foundation

/// 「跟 Selen 聊会」的模型后端 —— 接到 qq-bot 的心智上。
///
/// **为什么不是又一个 LLM 客户端**：Selen 的本事长在 qq-bot 的十环里
/// （听→注意→回忆→感受→冲动→竞争→行动→反馈→记录→调整），记忆、关系、
/// 情绪、TTS 参数都在那边。Mineside 自带一套模型 = 同一个角色有两个脑子，
/// 说的话会互相矛盾。这里只做一件事：把这一句递过去，把她的话接回来。
///
/// 协议：
///   `POST {base}/chat`  `{"text": "...", "userId": "...", "nickname": "..."}`
///   → `{"ok": true, "messages": [{"text": "...", "voices": ["/path.mp3"]}],
///       "reply": "...", "silent": false, "ms": 8421}`
///
/// 接口本身**不是流式的**：她那边要先过竞争、召回、思考几道工序，
/// 中途没有分片可吐。所以这里一次性 yield 全文 —— 界面上的
/// `isStreaming` 仍然生效，用户看到的是「正在想」，不是卡住。
final class SelenBridgeService: LLMService, @unchecked Sendable {

    private let baseURL: URL
    private let session: URLSession
    /// 当前在飞的请求（`cancel()` 要能在 URLSession 层真的断掉）
    private var inflight: URLSessionDataTask?
    private let lock = NSLock()

    /// 没发出去的 /note 先落在这里（`runtime/outbox.jsonl`），后台退避重发。
    /// 起因：`/note` 失败原来是 `try?` 静默吞掉的 —— 网络一抖，
    /// 任务白跑，她永远不知道发生过什么，票上还写着完成。
    private var outbox: Outbox!
    private var outboxURL: URL?
    /// 重发时按**当前**配置取 token —— token 轮换过也用新的，不用旧的重发
    private var currentToken: @Sendable () -> String? = { nil }

    init(baseURL: URL,
         tokenProvider: @escaping @Sendable () -> String? = { nil }) {
        self.baseURL = baseURL
        self.currentToken = tokenProvider
        let store = baseURL.absoluteString.hasPrefix("http://127.0.0.1")
            ? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Mineside/runtime/outbox.jsonl")
            : nil
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 180      // 十环整套跑一遍实测 8–48 秒
        cfg.timeoutIntervalForResource = 240
        self.session = URLSession(configuration: cfg)
        self.outboxURL = store

        // 所有属性就位后才能建 outbox（executor 闭包要引用 self）
        let box = Outbox(fileURL: store, executor: { [weak self] entry in
            guard let self else { return }
            try await self.deliverNote(entry.target, body: entry.payload)
        })
        self.outbox = box
        Task { await box.load(); await box.start(interval: 5) }
    }

    func streamChat(messages: [Message], settings: AppSettings, character: Character,
                    promptOverride: String?) -> AsyncThrowingStream<String, Error> {
        // 只发最新一条用户消息：上下文在 chat.db 里，由那边维护。
        // 把整段历史再塞一遍会让同一句话被记两次。
        let text = messages.last(where: { $0.role == .user })?.content ?? ""

        return AsyncThrowingStream { continuation in
            let task = Task { [weak self] in
                guard let self else { continuation.finish(); return }
                do {
                    let reply = try await self.send(text: text, settings: settings)
                    if Task.isCancelled { continuation.finish(); return }
                    if !reply.isEmpty { continuation.yield(reply) }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 一次性把这一轮要回来。语音文件路径也在这里带出来 —— 调用方若已朗读
    /// （`autoSpeakReplies`），可以直接播它，不必再走一遍 TTS。
    ///
    /// 地址用构造时注入的 `baseURL`，**不读 settings**：`ServiceFactory` 建实例时
    /// 已经按 settings 选过一次了，这里再看一眼会让「换个地址测一下」永远连到
    /// 默认端口上（本仓踩过：连 59999 反而成功了）。
    /// 把一条「已经发生的事」写回她自己的上下文（`/note`），不出声、不触发十环。
    ///
    /// 用途：Mineside 派细胞干完活，结果要落在**她那边**的上下文里 ——
    /// 她下一句就会说「这个我刚弄好了」，而不是把工单原文照念一遍。
    /// 注意这不是「用户说的话」：默认用 assistant 视角记。
    func note(_ text: String, settings: AppSettings, role: String = "assistant") async throws {
        guard let url = URL(string: baseURL.absoluteString + "/note") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = settings.selenBridgeToken, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(
            withJSONObject: ["text": text, "role": role, "userId": settings.selenUserId])
        do {
            _ = try await session.data(for: req)
        } catch {
            // 发不出去 ≠ 这件事没发生。先落盘，后台退避重发 ——
            // 否则任务白跑：票上写着完成，她那边永远收不到。
            let body = (try? JSONSerialization.data(
                withJSONObject: ["text": text, "role": role, "userId": settings.selenUserId]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            await outbox.enqueue(OutboxEntry(
                kind: .http, target: url.absoluteString, payload: body))
        }
    }

    /// outbox 重发用的真投递（token 执行时按当前配置取，token 轮换了也用新的）
    private func deliverNote(_ target: String, body: String) async throws {
        guard let url = URL(string: target) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = currentToken(), !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = Data(body.utf8)
        let (_, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw SelenBridgeError.http(http.statusCode, "note 重发被拒")
        }
    }

    func send(text: String, settings: AppSettings) async throws -> String {
        guard let url = URL(string: baseURL.absoluteString + "/chat") else {
            throw SelenBridgeError.badURL(baseURL.absoluteString)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = settings.selenBridgeToken, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let body: [String: Any] = [
            "text": text,
            "userId": settings.selenUserId,
            "nickname": settings.selenNickname,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // 连不上时给一句能照着做的提示，而不是「The operation couldn't be completed」
            throw SelenBridgeError.unreachable(baseURL.absoluteString, error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            let snippet = String(data: data.prefix(200), encoding: .utf8) ?? ""
            throw SelenBridgeError.http(http.statusCode, snippet)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SelenBridgeError.badResponse("不是 JSON 对象")
        }
        if let ok = json["ok"] as? Bool, !ok {
            throw SelenBridgeError.badResponse(json["error"] as? String ?? "ok=false")
        }
        lastVoices = Self.voices(from: json)
        // 本轮她是不是选择了「开口」。本地模式下她不再自己合成音频，
        // 但「说还是打字」是她决定的 —— 界面照这个决定去念，而不是每条都念。
        let msgs = json["messages"] as? [[String: Any]] ?? []
        lastVoiceTurn = msgs.contains { ($0["voice"] as? Bool) == true }
        lastAudioPaths = msgs.flatMap { ($0["voices"] as? [String]) ?? [] }
        // 当轮情绪：嘴按它挑参考音。她那边读的是 selen_emotion 表，
        // 比界面自己猜的「心情」准 —— 那是她真实的状态。
        if let emo = json["emotion"] as? [String: Any] {
            lastEmotion = emo["primary"] as? String
        } else {
            lastEmotion = nil
        }
        // 这一轮用了多少 token。她那边一轮可能有多次 LLM 调用
        // （路由 / 检索改写 / 主回复），所以这里的数是**合计**，不是一次对话的。
        if let u = json["usage"] as? [String: Any] {
            let p = (u["promptTokens"] as? NSNumber)?.intValue
            let c = (u["completionTokens"] as? NSNumber)?.intValue
            let cached = (u["cachedTokens"] as? NSNumber)?.intValue
            let calls = (u["llmCalls"] as? NSNumber)?.intValue
            if let p, let c {
                lastUsage = TokenUsage(prompt: p, completion: c,
                                       cached: cached ?? 0, llmCalls: calls ?? 1)
            } else {
                lastUsage = nil
            }
        } else {
            lastUsage = nil
        }
        return (json["reply"] as? String) ?? ""
    }

    /// 本轮她是否选择了语音（true 时界面应该念，而不是无条件朗读每条回复）。
    private(set) var lastVoiceTurn = false

    /// 这一轮她直接给出的音频文件（唱歌就是这种）。有的话界面直接播，
    /// 不要再走一遍 TTS —— 那是把她的歌再"念"一遍。
    private(set) var lastAudioPaths: [String] = []

    /// 上一轮她生成的语音文件（本地路径）。空 = 这一轮是纯文字。
    ///
    /// 注意：本地模式下她**不合成语音**（合成归嘴），所以这里通常是空的。
    private(set) var lastVoices: [String] = []

    /// 上一轮的情绪标签（兴奋 / 愉悦 / 好奇 / 平静 / 厌恶…）。嘴用它选参考音。
    private(set) var lastEmotion: String?

    struct TokenUsage: Sendable {
        var prompt: Int
        var completion: Int
        var cached: Int
        var llmCalls: Int
        var total: Int { prompt + completion }
    }

    /// 上一轮的 token 用量。nil = 服务端没给（不显示，也不编一个数）。
    private(set) var lastUsage: TokenUsage?

    private static func voices(from json: [String: Any]) -> [String] {
        guard let msgs = json["messages"] as? [[String: Any]] else { return [] }
        return msgs.compactMap { $0["voices"] as? [String] }.flatMap { $0 }
    }

    // MARK: - 晚到的消息（唱歌这类长任务）

    /// 她那边一轮 /chat 可能先回一句「在唱了」，歌在几分钟后才出来。
    /// 这些晚到的消息不能丢，界面按游标轮询取回来。
    struct OutMessage: Decodable {
        let text: String?
        let voices: [String]?
        let voice: Bool?
        let at: Int?
    }

    struct OutboxPage: Decodable {
        let messages: [OutMessage]
        let cursor: Int?
    }

    func outbox(since: Int) async throws -> OutboxPage {
        guard var comps = URLComponents(url: baseURL.appendingPathComponent("outbox"),
                                        resolvingAgainstBaseURL: false) else {
            throw SelenBridgeError.badURL(baseURL.absoluteString)
        }
        comps.queryItems = [URLQueryItem(name: "since", value: String(since))]
        guard let url = comps.url else { throw SelenBridgeError.badURL(baseURL.absoluteString) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        let (data, _) = try await session.data(for: req)
        return try JSONDecoder().decode(OutboxPage.self, from: data)
    }

    /// 可选曲库接口，只匹配同名歌曲；缺封面由 UI 显示渐变。
    func songCover(title: String) async throws -> URL? {
        var request = URLRequest(url: baseURL.appendingPathComponent("library"))
        request.timeoutInterval = 5
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        let json = try JSONSerialization.jsonObject(with: data)
        let object = json as? [String: Any]
        let rows = (json as? [[String: Any]]) ?? (object?["songs"] as? [[String: Any]])
            ?? (object?["library"] as? [[String: Any]]) ?? []
        guard let row = rows.first(where: { ($0["title"] as? String) == title }),
              let cover = row["cover"] as? String, !cover.isEmpty else { return nil }
        return URL(string: cover, relativeTo: baseURL)?.absoluteURL
    }

    func translate(text: String, targetLang: String, settings: AppSettings) async throws -> String {
        // 聊天走心智，翻译不走 —— 翻译要的是准确，不是人格
        throw SelenBridgeError.notSupported
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        inflight?.cancel()
        inflight = nil
    }
}

enum SelenBridgeError: LocalizedError {
    case badURL(String)
    case unreachable(String, String)
    case http(Int, String)
    case badResponse(String)
    case notSupported

    var errorDescription: String? {
        switch self {
        case .badURL(let s):
            return "心智服务地址不合法：\(s)"
        case .unreachable(let base, let detail):
            return "连不上 Selen 的心智服务（\(base)）。终端里跑：cd ~/project/qq-bot && node bridge.mjs --local\n原始错误：\(detail)"
        case .http(let code, let body):
            return "心智服务返回 \(code)：\(body)"
        case .badResponse(let why):
            return "心智服务返回的内容看不懂：\(why)"
        case .notSupported:
            return "翻译不走心智服务"
        }
    }
}
