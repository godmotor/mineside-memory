import Foundation

/// OpenAI 兼容后端（ollama `/v1`、各类 api 网关）。
///
/// ## 取消到底停在哪儿（需求 §2.3「停止生成」）
///
/// 三层都要断，少一层就是「表面停」：
///   1. `cancelSend()` → `cancel()`（本类）：取消持有流的 `Task`；
///   2. 同时取消**URLSessionTask**（`bytes.task`）——这是上游真正收到断连的那一层；
///   3. `for try await` 循环里再查一次 `Task.isCancelled` 兜底。
/// 判据是「取消后不再收到任何 chunk」（验收台用本地慢速 SSE 服务端实测）。
final class HTTPLLMService: LLMService, @unchecked Sendable {
    private let lock = NSLock()
    private var streamTask: Task<Void, Never>?
    private var dataTask: URLSessionTask?
    private let session: URLSession = .shared
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    func streamChat(messages: [Message], settings: AppSettings, character: Character,
                    promptOverride: String?) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            // **强捕获 self**：弱捕获会让「一次性的服务实例」（`ServiceFactory.makeLLM` 的
            // 返回值、验收台里的 `HTTPLLMService().streamChat(...)`）在 Task 体跑起来之前
            // 就被 ARC 释放，于是整轮请求静默不发生——看着像网络问题，其实是生命周期问题。
            // 任务结束时把句柄清掉，不留下 self↔task 的环。
            let t = Task { [self] in
                defer { setStreamTask(nil) }
                do {
                    try await runStream(messages: messages, settings: settings,
                                        character: character, promptOverride: promptOverride,
                                        continuation: continuation)
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            setStreamTask(t)
            continuation.onTermination = { [weak self] _ in self?.cancel() }
        }
    }

    private func runStream(messages: [Message], settings: AppSettings, character: Character,
                           promptOverride: String?,
                           continuation: AsyncThrowingStream<String, Error>.Continuation) async throws {
        let (endpoint, apiKey, modelName) = Self.target(settings: settings)
        let base = endpoint.hasSuffix("/") ? String(endpoint.dropLast()) : endpoint
        guard let url = URL(string: base + "/chat/completions") else { throw LLMError.badURL }

        // 需求 §4.4「动态加载/卸载」：这一轮把模型**钉住**（上一轮空闲卸载过的话，
        // 这里就是那次重载），流结束/失败/取消时撤钉并起空闲计时。
        // 装载失败不抛错、不打断请求——见 `ModelLifecycleManager.beginRequest` 的 fail-safe。
        ServiceFactory.applyModelLifecycle(settings: settings)
        let lease = await ModelLifecycleManager.shared.beginRequest(model: modelName)
        // `served` 只在**上游真的接下了这一轮**之后才置位：本机 ollama 是收到请求才
        // 按需装载的，header 回来就说明模型已经在内存里了。失败/取消 → 保持 false，
        // 状态机把「模型在不在」退回「不知道」，下一轮由它主动重装。
        var served = false
        defer { ModelLifecycleManager.shared.endRequest(lease, ok: served) }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        var attachedImages = 0
        var unreadableImages: [String] = []

        var chatMessages: [ChatCompletionRequest.Message]
        if let promptOverride {
            // 记忆层分层 prompt：system 块已嵌在字符串里，这里只发单条。
            // **图片照样要附**——分层格式与「支持图片」互不冲突，在这里少附一次
            // 就是又一个「静默丢图」。
            var parts: [ChatCompletionRequest.ContentPart] = [.init(type: "text", text: promptOverride)]
            for msg in messages where msg.role == .user {
                for path in msg.imagePaths ?? [] {
                    guard let b64 = Self.encodeImageBase64(path) else {
                        unreadableImages.append(path)
                        continue
                    }
                    parts.append(.init(type: "image_url",
                                       image_url: .init(url: "data:image/png;base64,\(b64)")))
                    attachedImages += 1
                }
            }
            if attachedImages > 0 {
                chatMessages = [.init(role: "user", content: parts)]
            } else {
                chatMessages = [.init(role: "user", content: promptOverride)]
            }
        } else {
            chatMessages = [.init(role: "system", content: character.systemPrompt)]
            for msg in messages.filter({ $0.role != .system }) {
                let paths = msg.imagePaths ?? []
                if paths.isEmpty {
                    chatMessages.append(.init(role: msg.role.openAIString, content: msg.content))
                    continue
                }
                // 两种后端都附 image parts：ollama 的 OpenAI 兼容端点同样吃 data: URL。
                // 之所以不再按后端分支——那正是「走 Ollama 时图片被静默丢掉」的成因。
                var parts: [ChatCompletionRequest.ContentPart] = [.init(type: "text", text: msg.content)]
                for path in paths {
                    guard let b64 = Self.encodeImageBase64(path) else {
                        unreadableImages.append(path)
                        continue
                    }
                    parts.append(.init(type: "image_url",
                                       image_url: .init(url: "data:image/png;base64,\(b64)")))
                    attachedImages += 1
                }
                chatMessages.append(.init(role: msg.role.openAIString, content: parts))
            }
        }
        // 读不出来的图片一律中止，不静默跳过（原先 `continue` 就是静默丢弃）
        if !unreadableImages.isEmpty {
            throw LLMError.imageUnreadable(count: unreadableImages.count)
        }

        let payload = ChatCompletionRequest(
            model: modelName,
            messages: chatMessages,
            temperature: character.temperature,
            max_tokens: settings.llmMaxTokens,
            stream: true
        )
        request.httpBody = try encoder.encode(payload)

        let (bytes, response) = try await session.bytes(for: request)
        // 拿到 URLSessionTask 的句柄：cancel() 时直接断上游，而不是只停消费端。
        setDataTask(bytes.task)
        defer { setDataTask(nil) }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            if (400...499).contains(http.statusCode) && attachedImages > 0 {
                throw LLMError.imageRejected(count: attachedImages, status: http.statusCode)
            }
            throw LLMError.badStatus(http.statusCode, hint: "")
        }
        served = true   // 上游接下了这一轮（流式响应：header 回来时模型已装载）

        for try await line in bytes.lines {
            if Task.isCancelled { throw CancellationError() }
            guard line.hasPrefix("data: ") else { continue }
            let payload = String(line.dropFirst(6))
            if payload == "[DONE]" { break }
            guard let chunkData = payload.data(using: .utf8),
                  let chunk = try? decoder.decode(ChatStreamChunk.self, from: chunkData),
                  let content = chunk.choices.first?.delta.content
            else { continue }
            continuation.yield(content)
        }
    }

    func translate(text: String, targetLang: String, settings: AppSettings) async throws -> String {
        let (endpoint, apiKey, modelName) = Self.target(settings: settings)
        let base = endpoint.hasSuffix("/") ? String(endpoint.dropLast()) : endpoint
        guard let url = URL(string: base + "/chat/completions") else { throw LLMError.badURL }

        // 翻译也是一次真实请求：同样钉住模型，否则空闲卸载会在翻译中途把模型抽走。
        ServiceFactory.applyModelLifecycle(settings: settings)
        let lease = await ModelLifecycleManager.shared.beginRequest(model: modelName)
        var served = false
        defer { ModelLifecycleManager.shared.endRequest(lease, ok: served) }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let systemMsg = ChatCompletionRequest.Message(
            role: "system",
            content: "You are a translator. Translate the following text to \(targetLang). Only output the translation, nothing else."
        )
        let userMsg = ChatCompletionRequest.Message(role: "user", content: text)
        let payload = ChatCompletionRequest(
            model: modelName,
            messages: [systemMsg, userMsg],
            temperature: 0.3,
            max_tokens: 1024,
            stream: false
        )
        request.httpBody = try encoder.encode(payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw LLMError.badStatus((response as? HTTPURLResponse)?.statusCode ?? -1, hint: "")
        }
        served = true

        struct TranslateResponse: Decodable {
            struct Choice: Decodable {
                struct Msg: Decodable { let content: String }
                let message: Msg
            }
            let choices: [Choice]
        }

        let decoded = try decoder.decode(TranslateResponse.self, from: data)
        return decoded.choices.first?.message.content ?? text
    }

    func cancel() {
        lock.lock()
        let st = streamTask
        let dt = dataTask
        streamTask = nil
        dataTask = nil
        lock.unlock()
        dt?.cancel()          // URLSession 层：上游真正断连
        st?.cancel()          // 消费端：for-await 立刻结束
    }

    private func setStreamTask(_ t: Task<Void, Never>?) {
        lock.lock(); streamTask = t; lock.unlock()
    }

    private func setDataTask(_ t: URLSessionTask?) {
        lock.lock(); dataTask = t; lock.unlock()
    }

    static func target(settings: AppSettings) -> (endpoint: String, apiKey: String, model: String) {
        if settings.isUsingApiModel, let config = settings.currentApiModel {
            return (config.endpoint, config.apiKey, config.modelName)
        }
        return (settings.llmEndpoint, settings.llmApiKey, settings.llmModel)
    }

    private static func encodeImageBase64(_ path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return data.base64EncodedString()
    }
}
