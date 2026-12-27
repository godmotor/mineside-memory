import Combine
import Foundation

struct InstalledModel: Codable, Identifiable {
    var id: String { name }
    let name: String
    let model: String
    let size: Int64
    let details: ModelDetails?

    struct ModelDetails: Codable {
        let parameterSize: String?
        let quantizationLevel: String?
        let family: String?

        enum CodingKeys: String, CodingKey {
            case parameterSize = "parameter_size"
            case quantizationLevel = "quantization_level"
            case family
        }
    }

    enum CodingKeys: String, CodingKey {
        case name, model, size, details
    }
}

struct TagsResponse: Codable {
    let models: [InstalledModel]
}

struct PullProgress: Codable {
    let status: String
    let digest: String?
    let total: Int64?
    let completed: Int64?

    var percent: Double {
        guard let total, let completed, total > 0 else { return 0 }
        return Double(completed) / Double(total)
    }
    var isDone: Bool { status == "success" }
    var isError: Bool { status.hasPrefix("error") }
}

enum ModelType: String, Codable {
    case llm
    case vlm
}

struct CatalogModel: Identifiable {
    let id: String
    let name: String
    let displayName: String
    let description: String
    let sizeLabel: String
    let paramSize: String
    let chineseFriendly: Bool
    let type: ModelType
}

@MainActor
final class ModelManager: ObservableObject {
    static let catalog: [CatalogModel] = [
        // VLM
        .init(id: "llama3.2-vision:11b", name: "llama3.2-vision:11b", displayName: "Llama 3.2 Vision 11B",
              description: "Meta 视觉模型，支持图片理解、表情包识别", sizeLabel: "7.9GB", paramSize: "11B", chineseFriendly: false, type: .vlm),
        .init(id: "qwen2.5vl:7b", name: "qwen2.5vl:7b", displayName: "Qwen2.5-VL 7B",
              description: "通义千问视觉模型，中文图片理解优秀，支持表情包", sizeLabel: "6.5GB", paramSize: "7B", chineseFriendly: true, type: .vlm),
        .init(id: "minicpm-v:8b", name: "minicpm-v:8b", displayName: "MiniCPM-V 8B",
              description: "面壁智能视觉模型，端侧友好，OCR 强", sizeLabel: "5.0GB", paramSize: "8B", chineseFriendly: true, type: .vlm),
        .init(id: "moondream:1.8b", name: "moondream:1.8b", displayName: "Moondream 1.8B",
              description: "超轻量视觉模型，适合快速图片识别", sizeLabel: "1.4GB", paramSize: "1.8B", chineseFriendly: false, type: .vlm),
        // LLM
        .init(id: "qwen2.5:7b", name: "qwen2.5:7b", displayName: "Qwen 2.5 7B",
              description: "通义千问，中文对话优秀，适合日常聊天", sizeLabel: "4.7GB", paramSize: "7B", chineseFriendly: true, type: .llm),
        .init(id: "qwen2.5:3b", name: "qwen2.5:3b", displayName: "Qwen 2.5 3B",
              description: "通义千问小参数版，速度快，轻量设备首选", sizeLabel: "2.0GB", paramSize: "3B", chineseFriendly: true, type: .llm),
        .init(id: "qwen2.5:14b", name: "qwen2.5:14b", displayName: "Qwen 2.5 14B",
              description: "通义千问大参数，推理能力强，需 16GB 内存", sizeLabel: "8.9GB", paramSize: "14B", chineseFriendly: true, type: .llm),
        .init(id: "deepseek-r1:7b", name: "deepseek-r1:7b", displayName: "DeepSeek R1 7B",
              description: "DeepSeek 推理模型，擅长逻辑和数学", sizeLabel: "4.7GB", paramSize: "7B", chineseFriendly: true, type: .llm),
        .init(id: "llama3.2:3b", name: "llama3.2:3b", displayName: "Llama 3.2 3B",
              description: "Meta 轻量模型，响应快速", sizeLabel: "2.0GB", paramSize: "3B", chineseFriendly: false, type: .llm),
        .init(id: "llama3.1:8b", name: "llama3.1:8b", displayName: "Llama 3.1 8B",
              description: "Meta 标准模型，综合能力强", sizeLabel: "4.9GB", paramSize: "8B", chineseFriendly: false, type: .llm),
        .init(id: "phi3:mini", name: "phi3:mini", displayName: "Phi-3 Mini",
              description: "微软端侧模型，体积小巧", sizeLabel: "2.3GB", paramSize: "3.8B", chineseFriendly: false, type: .llm),
        .init(id: "gemma2:2b", name: "gemma2:2b", displayName: "Gemma 2 2B",
              description: "Google 轻量模型，极低资源占用", sizeLabel: "1.6GB", paramSize: "2B", chineseFriendly: false, type: .llm),
    ]

    @Published var installed: [InstalledModel] = []
    @Published var downloading: [String: PullProgress] = [:]
    @Published var errorMessage: String?

    private let baseURL: String
    /// 下载任务的 cancel token，用于取消
    private var pullTasks: [String: Task<Void, Never>] = [:]

    init(endpoint: String = "http://127.0.0.1:11434") {
        self.baseURL = endpoint
    }

    // MARK: - 列出已安装模型

    func refreshInstalled() async {
        guard let url = URL(string: baseURL + "/api/tags") else { return }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                errorMessage = "Ollama 未运行"
                return
            }
            let tags = try JSONDecoder().decode(TagsResponse.self, from: data)
            installed = tags.models
            errorMessage = nil
        } catch {
            errorMessage = "无法连接 Ollama：\(error.localizedDescription)"
        }
    }

    // MARK: - 下载模型（含防护）

    func pull(_ modelName: String) async {
        // 防护1：正在下载中，不重复拉取
        if isDownloading(modelName) {
            errorMessage = "\(modelName) 正在下载中"
            return
        }
        // 防护2：已安装，不重复拉取
        if isInstalled(modelName) {
            errorMessage = "\(modelName) 已安装"
            return
        }

        guard let url = URL(string: baseURL + "/api/pull") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["name": modelName, "stream": true])

        downloading[modelName] = PullProgress(status: "starting", digest: nil, total: nil, completed: nil)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (bytes, response) = try await URLSession.shared.bytes(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    self.errorMessage = "下载失败"
                    self.downloading.removeValue(forKey: modelName)
                    self.pullTasks.removeValue(forKey: modelName)
                    return
                }
                for try await line in bytes.lines {
                    if Task.isCancelled { break }
                    guard let data = line.data(using: .utf8),
                          let progress = try? JSONDecoder().decode(PullProgress.self, from: data) else { continue }
                    self.downloading[modelName] = progress
                    if progress.isDone {
                        self.downloading.removeValue(forKey: modelName)
                        self.pullTasks.removeValue(forKey: modelName)
                        await self.refreshInstalled()
                        return
                    }
                    if progress.isError {
                        self.errorMessage = progress.status
                        self.downloading.removeValue(forKey: modelName)
                        self.pullTasks.removeValue(forKey: modelName)
                        return
                    }
                }
                self.downloading.removeValue(forKey: modelName)
                self.pullTasks.removeValue(forKey: modelName)
                await self.refreshInstalled()
            } catch {
                if !Task.isCancelled {
                    self.errorMessage = "下载出错：\(error.localizedDescription)"
                }
                self.downloading.removeValue(forKey: modelName)
                self.pullTasks.removeValue(forKey: modelName)
            }
        }
        pullTasks[modelName] = task
    }

    // MARK: - 取消下载

    func cancelPull(_ modelName: String) {
        pullTasks[modelName]?.cancel()
        pullTasks.removeValue(forKey: modelName)
        downloading.removeValue(forKey: modelName)
    }

    // MARK: - 删除模型

    func delete(_ modelName: String) async {
        guard let encoded = modelName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "\(baseURL)/api/delete?name=\(encoded)") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        do { let (_, _) = try await URLSession.shared.data(for: request); await refreshInstalled() }
        catch { errorMessage = "删除失败：\(error.localizedDescription)" }
    }

    /// 用当前 endpoint 造一个生命周期宿主（需求 §4.4「动态加载/卸载」）。
    /// 造出来的是**能力**，装不装由 `ModelLifecycleManager` 的策略决定。
    func lifecycleHost() -> ModelHost { OllamaModelHost(endpoint: baseURL) }

    func isInstalled(_ name: String) -> Bool {
        installed.contains { $0.name == name || $0.model == name }
    }
    func isDownloading(_ name: String) -> Bool { downloading[name] != nil }
    func formatSize(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_000_000_000
        if gb >= 1 { return String(format: "%.1fGB", gb) }
        return String(format: "%.0fMB", Double(bytes) / 1_000_000)
    }
}

// MARK: - 生命周期宿主（ollama 原生 API）
//
// `ModelManager` 原先只做「下载 / 删除」——那是**磁盘**上的装载，不是**内存**里的。
// 需求 §4.4 要的是后者：空闲时把模型从内存里真的放掉（RSS 降下来），下次请求再装上。
//
// ollama 的原生 API 支持这件事：`/api/generate` 带 `keep_alive` 控制驻留时长，
// `keep_alive: 0` = **立刻卸载**；`GET /api/ps` 能读到当前驻留的模型和它的字节数。
// 注意：App 聊天走的是 OpenAI 兼容端点 `/v1/chat/completions`，**那个端点不认
// `keep_alive`**（会被忽略）——所以卸载必须走原生端点，见 `nativeBase(from:)`。
//
// **本机没有 ollama 模型**（`~/.ollama/models` 是空的），所以这条实现是用假 ollama
// 服务端验的**请求形状**，没有对真 ollama 做端到端——验收台里如实标了。
final class OllamaModelHost: ModelHost, @unchecked Sendable {
    let identifier: String
    private let base: String
    private let session: URLSession
    /// 装载时写进 `keep_alive` 的秒数。状态机自己的空闲 T 管卸载，
    /// 这个值只是「别让 ollama 在我决定之前先自己放掉」的下限。
    private let loadKeepAlive: Int

    init(endpoint: String, loadKeepAlive: Int = 3600, session: URLSession = .shared) {
        self.base = Self.nativeBase(from: endpoint)
        self.identifier = "ollama:\(self.base)"
        self.loadKeepAlive = loadKeepAlive
        self.session = session
    }

    /// `http://127.0.0.1:11434/v1` → `http://127.0.0.1:11434`
    /// （App 设置里存的是 OpenAI 兼容地址，原生端点在它上一层）。
    static func nativeBase(from endpoint: String) -> String {
        var s = endpoint
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix("/v1") { s.removeLast(3) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    // MARK: ModelHost

    func load(_ model: String) async throws {
        // 空 prompt：llama.cpp 收到 0 个 token 会立刻返回，所以这只是一次「把权重读进内存」
        // 的往返，不产出任何 token。**超时兜底**——这一句绝不能把聊天挂死。
        var req = try generateRequest(model: model, keepAlive: loadKeepAlive)
        req.timeoutInterval = 120
        let (_, response) = try await session.data(for: req)
        try Self.checkOK(response, what: "装载 \(model)")
    }

    func unload(_ model: String) async throws {
        var req = try generateRequest(model: model, keepAlive: 0)
        req.timeoutInterval = 60
        let (_, response) = try await session.data(for: req)
        try Self.checkOK(response, what: "卸载 \(model)")
    }

    func probe(_ model: String) async -> HostProbe? {
        guard let url = URL(string: base + "/api/ps") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let tags = try? JSONDecoder().decode(PSResponse.self, from: data)
        else { return nil }   // 问不到就是 nil —— **不猜**
        let hit = tags.models.first { Self.sameModel($0.name, model) || Self.sameModel($0.model, model) }
        guard let hit else { return HostProbe(resident: false, bytes: nil) }
        return HostProbe(resident: true, bytes: hit.size)
    }

    // MARK: 内部

    private func generateRequest(model: String, keepAlive: Int) throws -> URLRequest {
        guard let url = URL(string: base + "/api/generate") else { throw LLMError.badURL }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "prompt": "", "stream": false, "keep_alive": keepAlive,
        ])
        return req
    }

    private static func checkOK(_ response: URLResponse, what: String) throws {
        guard let http = response as? HTTPURLResponse else { throw LLMError.badStatus(-1, hint: what) }
        guard (200...299).contains(http.statusCode) else {
            throw LLMError.badStatus(http.statusCode, hint: what)
        }
    }

    /// `/api/ps` 里报的名字可能带 `:latest`，与设置里的写法不一定逐字相同。
    static func sameModel(_ a: String, _ b: String) -> Bool {
        func norm(_ s: String) -> String {
            var t = s.hasSuffix(":latest") ? String(s.dropLast(7)) : s
            if t.hasSuffix("/") { t.removeLast() }
            return t
        }
        return !a.isEmpty && !b.isEmpty && norm(a) == norm(b)
    }

    /// `GET /api/ps`。名字里带 `:latest` 与否都不一定，`model` 字段有时还整个缺席——
    /// 所以两个字段都解成可选、缺了当空串，**不因为一个字段缺失把整条读数丢掉**。
    struct PSResponse: Codable {
        struct Entry: Codable {
            let name: String
            let model: String
            let size: Int?

            enum CodingKeys: String, CodingKey { case name, model, size }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
                model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
                size = try c.decodeIfPresent(Int.self, forKey: .size)
            }
        }
        let models: [Entry]

        enum CodingKeys: String, CodingKey { case models }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            models = try c.decodeIfPresent([Entry].self, forKey: .models) ?? []
        }
    }
}
