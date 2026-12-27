import Foundation

/// 服务工厂：根据 settings.useMock* 切换 Mock/真实实现
/// 切换 Mock/真实仅改一个 Bool，UI 代码零改动
enum ServiceFactory {

    /// 验收台钩子：非 nil 时 `makeLLM` 交给它（用于注入 stub 慢流，验证「取消后不再产出 chunk」）。
    /// 生产恒为 nil。**只覆盖 LLM**——记忆层的 `MemoryStore/FactExtractor` 一律不许替换，
    /// 那条线要验的就是真抽取器。
    static var llmFactoryOverride: ((AppSettings) -> LLMService)?

    static func makeLLM(settings: AppSettings) -> LLMService {
        if let override = llmFactoryOverride { return override(settings) }
        // 聊天走 Selen 的心智（qq-bot 的十环）。只有手动关掉或地址非法才回落
        // 到普通 LLM —— 回落等于换了个脑子，所以界面上要能看出当前用的是哪个。
        if settings.useSelenBridge, let url = URL(string: settings.selenBridgeURL) {
            return SelenBridgeService(baseURL: url)
        }
        return settings.useMockLLM ? MockLLMService() : HTTPLLMService()
    }

    static func makeTTS(settings: AppSettings) -> TTSService {
        settings.useMockTTS ? MockTTSService() : HTTPTTSService()
    }

    // MARK: - 模型生命周期（需求 §4.4「动态加载/卸载」）

    /// 策略注入点。生产恒为 nil → 用 `policy(for:)` 从设置推导。
    static var modelLifecyclePolicyOverride: ModelLifecyclePolicy?
    /// 宿主注入点。生产恒为 nil → 按 endpoint 造 `OllamaModelHost`。
    /// 验收台塞自己的 host（真模型 / 假 ollama）走这条路。
    static var modelHostOverride: ModelHost?

    /// 每次真实请求前调一次：把当前设置推给生命周期状态机。
    /// 幂等——host 与策略都没变时是两把锁的事，不发任何网络请求。
    ///
    /// **为什么默认开**：§4.4 的验收线是「空闲时内存真的降下来」，
    /// 出厂关着就等于没做。开的条件收得很紧（见 `policy(for:)`），且三条 fail-safe
    /// 保证它在"不是 ollama"的后端上完全惰性：状态未知 → 不装载；卸载失败 → 只记一条
    /// skip、绝不打断聊天；卸载后复核不到 → 如实记 `verified:false`。
    static func applyModelLifecycle(settings: AppSettings) {
        let policy = modelLifecyclePolicyOverride ?? policy(for: settings)
        let host = modelHostOverride ?? host(for: settings)
        ModelLifecycleManager.shared.reconfigure(host: host, policy: policy)
    }

    /// 从设置推导策略。**只对本机 ollama 开**：
    /// 远端 API 的模型不在本机内存里，"卸载"是假动作，做了反而骗人。
    static func policy(for settings: AppSettings) -> ModelLifecyclePolicy {
        guard isLocalOllama(settings) else { return .disabled }
        var p = ModelLifecyclePolicy()
        p.enabled = true
        p.idleUnloadSeconds = 300
        p.minResidencySeconds = 60
        p.coversAllModels = true
        return p
    }

    /// 宿主：本机 ollama → 真宿主；其余 → `NullModelHost`（no-op，且**自报身份为 none**）。
    static func host(for settings: AppSettings) -> ModelHost {
        guard isLocalOllama(settings) else {
            return NullModelHost(identifier: settings.useMockLLM ? "mock" : "remote-api")
        }
        return OllamaModelHost(endpoint: HTTPLLMService.target(settings: settings).endpoint)
    }

    /// 本机 ollama 的判据：**没走 API 模型** + **模型名非空** + **端点是回环地址**。
    /// 三条缺一不可——端点不是回环就说明模型不在本机。
    static func isLocalOllama(_ settings: AppSettings) -> Bool {
        guard !settings.useMockLLM, !settings.isUsingApiModel, !settings.llmModel.isEmpty else {
            return false
        }
        return isLoopback(HTTPLLMService.target(settings: settings).endpoint)
    }

    /// 回环判定交给 `URL` 而不是字符串前缀——`http://127.0.0.1.evil.com` 前缀看着像回环。
    static func isLoopback(_ endpoint: String) -> Bool {
        guard let host = URL(string: endpoint)?.host?.lowercased() else { return false }
        if host == "localhost" || host == "::1" { return true }
        // 127.0.0.0/8
        let parts = host.split(separator: ".")
        guard parts.count == 4, parts[0] == "127" else { return false }
        return parts.allSatisfy { Int($0).map { (0...255).contains($0) } ?? false }
    }
}
