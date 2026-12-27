import Foundation

// MARK: - 合成目标（打到哪、带什么形状的请求）

/// 一次合成到底发给谁。
///
/// 为什么要有这个类型：`settings.ttsModel` 取值 `"api:<uuid>"` 表示"用户在设置里选了
/// 某个云端语音 API"，但**合成路径此前一个字段都不看**，请求永远打到本机
/// `settings.ttsEndpoint`——「选而不生效」。把"选谁"变成一个显式的、可断言的值，
/// 是这条缺陷的落点。
enum TTSTarget: Equatable {
    /// 本机 TTS 服务：`POST <endpoint>/synthesize`，请求体 `{text, voice, speed}`
    case local(base: String)
    /// OpenAI 兼容云端 TTS：`POST <endpoint>`（用户填的就是完整 URL，
    /// 如 `https://api.openai.com/v1/audio/speech`），请求体 `{model, input, voice, speed}`
    case api(TtsApiConfig)
}

/// 「选中的 TTS 后端」的解析结果——**带上为什么**。
///
/// 三种结局必须能分开，否则「选了 API 但没解析出来」会伪装成「用户本来就没选」，
/// 出了事没法诊断（这正是本缺陷藏了这么久的原因）。
struct TTSEndpointResolution: Equatable {

    enum Outcome: Equatable {
        /// `ttsModel` 没选 API → 走本机端点（今天的行为，一个字都不变）
        case local
        /// `ttsModel` 选了某个 API 且**查得到** → 走它
        case api
        /// `ttsModel` 选了 API 但**解析不出来**（uuid 不合法 / 配置已被删）
        /// → 回落本机端点，**但留下诊断**
        case unresolvedSelection(reason: String)
    }

    var target: TTSTarget
    var outcome: Outcome

    /// 是不是「选了 API 却回落到了本机」——这种情况必须留下可诊断的一句
    var isFallback: Bool {
        if case .unresolvedSelection = outcome { return true }
        return false
    }

    /// 给日志/诊断看的一句话（正常情况下为 nil）
    var diagnostic: String? {
        if case let .unresolvedSelection(reason) = outcome { return reason }
        return nil
    }
}

/// 真实 TTS 服务：HTTP POST 文本到 TTS 服务，取回音频二进制
///
/// ## 两条后端路径（`settings.ttsModel` 决定走哪条）
///
/// - **本机**：`ttsModel` 不以 `api:` 开头 → `POST <settings.ttsEndpoint>/synthesize`，
///   请求体 `{text, voice, speed}`。这是历史路径，**行为逐字保持不变**。
/// - **云端 API**：`ttsModel == "api:<uuid>"` 且能在 `settings.ttsApiModels` 里查到
///   → `POST <该配置的 endpoint>`（用户填的是完整 URL），
///   请求体 `{model, input, voice, speed}` + `Authorization: Bearer <apiKey>`。
///   形状按 OpenAI `audio/speech` 约定（设置页的占位符写的就是
///   `https://api.openai.com/v1/audio/speech` / `tts-1` / `alloy`）。
///
/// 解析失败（uuid 不合法、配置被删）**不静默打到本机装没事**：留一句诊断
/// （`diagnostic` + `NSLog` + `diagnosticObserver`），然后回落本机，不崩。
///
/// ## 取消必须是真取消
///
/// 这个类以前长这样：`func cancel() { task?.cancel() }`，而 `task` **从来没有被赋过值**——
/// 于是 `cancel()` 是个空操作，请求照样跑到超时。这和 app-core 修掉的那个
/// 「`cancelSend` 只是表面停」是同一个毛病。
///
/// 现在：一次合成 = 一个**可被外部取消的 Task**，`cancel()` 直接 cancel 它；
/// 同时用 `withTaskCancellationHandler` 让**调用方取消**（比如朗读任务整体被 cancel）
/// 也能穿透到同一个 Task。两条路都落到 `URLSession.data(for:)` 上——
/// 该方法对 Task 取消是响应的，会 cancel 底层 `URLSessionTask`（验收台用
/// `URLProtocol.stopLoading()` 观察到的就是这件事）。
final class HTTPTTSService: TTSService, @unchecked Sendable {

    /// 验收台观察点：一次请求的「被取消」是否真的发生了。生产恒为 nil。
    /// 之所以让服务自己报，是因为 URLProtocol stub 只能看到「连接被停」，
    /// 看不到「是 cancel() 让它停的还是它自己超时」。
    static var cancellationObserver: (@Sendable (String) -> Void)?

    /// 诊断出口：解析失败时把那一句话交出去。生产恒为 nil（但仍会 `NSLog`）。
    static var diagnosticObserver: (@Sendable (String) -> Void)?

    /// **验收台钩子**：为 true 时把 `api:` 分支短路（当作"解析器对 API 选择视而不见"）。
    /// 生产恒为 false。
    ///
    /// 它存在的唯一目的：证明「选中 api 时请求真的打到该 API 端点」这条判据**能失败**。
    /// 一个不会失败的判据等于没判（项目里已经有过两次这种教训：空指标集"通过"、
    /// 恒真判据从未判定过任何东西）。
    static var apiBranchDisabledForTesting = false

    private let lock = NSLock()
    /// 当前在飞的合成请求。cancel() 取消的就是它。
    private var inFlight: Task<Data, Error>?
    /// 代际号：`Task` 是 struct、不能 `===`，用它判断"完成时我还算不算最新的那次"
    private var generation: UInt64 = 0

    // MARK: - 端点解析（纯函数，验收台可直接断言）

    /// `settings.ttsModel` → 这次合成打到哪。
    ///
    /// 规则（就三条，按顺序）：
    /// 1. `ttsModel` 不以 `"api:"` 开头 → `.local(settings.ttsEndpoint)`，`outcome = .local`；
    /// 2. 以 `"api:"` 开头且 `settings.currentTtsApi` 查得到 → `.api(config)`，`outcome = .api`；
    /// 3. 以 `"api:"` 开头但查不到（uuid 非法 / 配置被删）→ `.local(...)` 回落，
    ///    `outcome = .unresolvedSelection(…)`——**留着为什么**。
    static func resolveEndpoint(settings: AppSettings) -> TTSEndpointResolution {
        let selected = settings.ttsModel.trimmingCharacters(in: .whitespacesAndNewlines)

        guard selected.hasPrefix(Self.apiPrefix) else {
            return TTSEndpointResolution(target: .local(base: settings.ttsEndpoint), outcome: .local)
        }

        if Self.apiBranchDisabledForTesting {
            // 只在验收台里为 true：模拟"api: 分支被短路"
            return TTSEndpointResolution(
                target: .local(base: settings.ttsEndpoint),
                outcome: .unresolvedSelection(reason: "（验收台注入）api: 分支已被短路"))
        }

        let rawId = String(selected.dropFirst(Self.apiPrefix.count))
        guard let config = settings.currentTtsApi else {
            let why = UUID(uuidString: rawId) == nil
                ? "id 不是合法 UUID"
                : "已配置的 \(settings.ttsApiModels.count) 个语音 API 里没有这个 id（可能已被删除）"
            return TTSEndpointResolution(
                target: .local(base: settings.ttsEndpoint),
                outcome: .unresolvedSelection(
                    reason: "选了语音 API \(selected) 但解析不出来：\(why)；已回落到本机端点 \(settings.ttsEndpoint)"),
            )
        }
        return TTSEndpointResolution(target: .api(config), outcome: .api)
    }

    /// `ttsModel` 里 API 选择的固定前缀。与 `AppSettings.isUsingTtsApi` / 设置页 Picker 的
    /// tag 构造共用同一个字面量（改这里就是改协议，三处要一起改）。
    static let apiPrefix = "api:"

    // MARK: - 音色优先级（纯函数）

    /// 最终用哪个音色。优先级：**角色显式指定 > API 模型自带 voice > settings 默认**。
    ///
    /// - `explicitVoiceId`：角色自己设的 `ttsVoiceId`（nil / 空白 = 角色没指定）。
    ///   这一档必须最高：用户在角色编辑页写进去的是一个**明确决定**，不该被
    ///   "这个 API 默认用 alloy" 覆盖掉。
    /// - `apiVoice`：走云端 API 时该配置自带的 `voice`（本机路径为 nil）。
    ///   比 settings 默认高一档——用户是因为这个 API 的音色才配它的。
    /// - `settingsVoiceId`：兜底。
    static func resolveVoice(explicitVoiceId: String?,
                             apiVoice: String?,
                             settingsVoiceId: String) -> String {
        func clean(_ s: String?) -> String? {
            guard let s else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        if let v = clean(explicitVoiceId) { return v }
        if let v = clean(apiVoice) { return v }
        if let v = clean(settingsVoiceId) { return v }
        return "default"
    }

    // MARK: - 请求构造（纯函数，验收台可直接断言契约）

    /// 按解析结果造请求。两种后端两种形状，**互不影响**。
    static func makeRequest(text: String,
                            resolution: TTSEndpointResolution,
                            voiceId: String,
                            speed: Double) throws -> URLRequest {
        switch resolution.target {
        case let .local(base):
            let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
            guard let url = URL(string: trimmed + "/synthesize") else { throw URLError(.badURL) }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 30
            struct LocalTTSRequest: Encodable {
                let text: String
                let voice: String
                let speed: Double
            }
            request.httpBody = try JSONEncoder().encode(
                LocalTTSRequest(text: text, voice: voiceId, speed: speed))
            return request

        case let .api(config):
            // endpoint 是用户填的**完整 URL**（设置页占位符：
            // https://api.openai.com/v1/audio/speech），不再拼 /synthesize
            let trimmed = config.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: trimmed), !trimmed.isEmpty else { throw URLError(.badURL) }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            request.timeoutInterval = 30
            // OpenAI audio/speech 的字段名是 model / input / voice / speed
            struct ApiTTSRequest: Encodable {
                let model: String
                let input: String
                let voice: String
                let speed: Double
            }
            request.httpBody = try JSONEncoder().encode(
                ApiTTSRequest(model: config.model, input: text, voice: voiceId, speed: speed))
            return request
        }
    }

    // MARK: - TTSService

    /// 老签名（协议要求）。没有"角色是否显式指定音色"这一信息，
    /// 就按「传进来的 voiceId 若不等于 settings 默认值 ⇒ 角色指定的」来推断。
    func synthesize(
        text: String,
        settings: AppSettings,
        voiceId: String
    ) async throws -> Data {
        let inferredExplicit: String? = (voiceId == settings.ttsVoiceId) ? nil : voiceId
        return try await synthesize(text: text, settings: settings,
                                    voiceId: voiceId, explicitVoiceId: inferredExplicit)
    }

    /// 带显式音色来源的版本（`ChatViewModel` 走这条，能把"角色指定"与"settings 默认"分开）。
    /// 见 `TTSService` 扩展里的默认实现——其它实现不实现它也能编过。
    func synthesize(
        text: String,
        settings: AppSettings,
        voiceId: String,
        explicitVoiceId: String?
    ) async throws -> Data {
        let resolution = Self.resolveEndpoint(settings: settings)
        if let diagnostic = resolution.diagnostic {
            // 不静默：日志留一句可诊断的（生产走 NSLog；验收台另有 observer）
            NSLog("[HTTPTTSService] \(diagnostic)")
            Self.diagnosticObserver?(diagnostic)
        }

        let apiVoice: String?
        if case let .api(config) = resolution.target { apiVoice = config.voice } else { apiVoice = nil }
        let voice = Self.resolveVoice(explicitVoiceId: explicitVoiceId,
                                      apiVoice: apiVoice,
                                      settingsVoiceId: voiceId)

        // 本机不是「POST /synthesize」。
        //
        // 本机跑的是 GPT-SoVITS 的 `api_v2.py`，它只暴露
        // `/tts`、`/control`、`/set_refer_audio`、`/set_*_weights`——
        // 没有 `/synthesize`。所以聊天页的语音一直在 404，
        // 而嘴域走的是 `/tts`，同一个人两个声音状态（一个不响）。
        // 这里把本机分支改成走真正的协议。
        if case let .local(base) = resolution.target {
            return try await synthesizeSovits(text: text, base: base, speed: settings.ttsSpeed)
        }

        let request = try Self.makeRequest(text: text, resolution: resolution,
                                           voiceId: voice, speed: settings.ttsSpeed)

        return try await perform(request)
    }

    // MARK: - 本机 GPT-SoVITS

    /// 情绪参考音目录（与嘴域共用同一份，避免两套参数）
    private static var refsRoot: URL {
        URL(fileURLWithPath: NSString(string: "~/project/mineside/GPT-SoVITS/refs/emotion")
            .expandingTildeInPath)
    }

    /// 取一条「平静」参考音：文件名 + 它对应的原文。
    ///
    /// `prompt_text` 必须与参考音**逐字一致**，否则合成出来是别的语调；
    /// 所以这里从 manifest 里连文本一起取，不手写。
    private static func neutralReference() -> (path: String, prompt: String)? {
        let manifest = refsRoot.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifest),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        let neutral = rows.filter { ($0["bucket"] as? String) == "neutral" }
        guard let row = neutral.first,
              let path = row["file"] as? String,
              let prompt = row["prompt_text"] as? String,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return (path, prompt)
    }

    /// GPT-SoVITS `GET /tts`。参数名与 `SovitsTTSProvider` 完全一致。
    private func synthesizeSovits(text: String, base: String, speed: Double) async throws -> Data {
        let ref = Self.neutralReference()
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        guard var comps = URLComponents(string: trimmed + "/tts") else { throw URLError(.badURL) }

        var items: [URLQueryItem] = [
            .init(name: "text", value: text),
            .init(name: "text_lang", value: "zh"),
            .init(name: "prompt_lang", value: "zh"),
            .init(name: "text_split_method", value: "cut5"),
            .init(name: "media_type", value: "wav"),
            .init(name: "streaming_mode", value: "false"),
        ] + GSVProductionParams.queryItems
        if let ref {
            items.append(.init(name: "ref_audio_path", value: ref.path))
            items.append(.init(name: "prompt_text", value: ref.prompt))
        }
        if speed > 0, speed != 1.0 {
            items.append(.init(name: "speed_factor", value: String(format: "%.2f", speed)))
        }
        comps.queryItems = items
        guard let url = comps.url else { throw URLError(.badURL) }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        // 冷启动 + 内存换页时一次合成要 30 秒，超时不能卡在 30 —— 那正好是它最慢的时候
        request.timeoutInterval = 90

        let data = try await perform(request)
        guard data.count > 44, data.prefix(4) == Data([0x52, 0x49, 0x46, 0x46]) else {
            let snippet = String(data: data.prefix(200), encoding: .utf8) ?? "（非 UTF-8）"
            throw NSError(domain: "HTTPTTSService", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "TTS 返回的不是 WAV：\(snippet)"])
        }
        return data
    }

    /// 真正发出去 + 可取消。抽出来是为了两种后端共用同一条取消路径。
    private func perform(_ request: URLRequest) async throws -> Data {
        // 包一层 Task：这是 cancel() 唯一能抓得住的把手。
        let work = Task<Data, Error> {
            let (data, response) = try await URLSession.shared.data(for: request)
            try Task.checkCancellation()
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                throw URLError(.badServerResponse)
            }
            return data
        }

        lock.lock()
        generation &+= 1
        let myGeneration = generation
        let previous = inFlight
        inFlight = work
        lock.unlock()
        previous?.cancel()      // 同一服务实例上叠了第二次合成 → 前一次作废

        defer {
            lock.lock()
            if generation == myGeneration { inFlight = nil }
            lock.unlock()
        }

        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    /// 中止在飞的合成请求（打断朗读 / 退出页面）。幂等。
    func cancel() {
        lock.lock()
        let work = inFlight
        inFlight = nil
        lock.unlock()
        guard let work else { return }
        Self.cancellationObserver?("HTTPTTSService.cancel()")
        work.cancel()
    }
}
