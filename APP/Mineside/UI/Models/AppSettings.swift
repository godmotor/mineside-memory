import Foundation
import SwiftUI

enum BubbleDisplayMode: Int, Codable, CaseIterable, Sendable {
    case voiceOnly = 0
    case voiceAndText = 1
    case textOnly = 2
    var label: String {
        switch self {
        case .voiceOnly: return "仅语音"
        case .voiceAndText: return "语音+文字"
        case .textOnly: return "仅文字"
        }
    }
}

/// 视频通话场景：角色由哪个渲染后端绘制
enum CallScene: String, Codable, CaseIterable, Sendable {
    /// Live2D 立绘（pixi + Cubism Core，跑在 WKWebView 里）
    case live2d
    /// Blender 3D 人像（3Dsider 管线渲染出的帧 / 视频，**预渲染**）
    case blender3d
    /// 3D 实时（RealityKit 直接渲染烘焙好的 USDZ 资产，可换角度/接交互）
    case realtime3d

    var label: String {
        switch self {
        case .live2d:     return "Live2D 立绘"
        case .blender3d:  return "Blender 3D 预渲染"
        case .realtime3d: return "3D 实时"
        }
    }

    var detail: String {
        switch self {
        case .live2d:
            return "2D 立绘，自动眨眼/呼吸/物理，说话时口型开合、可跟视线"
        case .blender3d:
            return "3D 人像渲染帧（Blender 离线渲出），画面最精致但只能播放固定动作"
        case .realtime3d:
            return "RealityKit 实时渲染的 3D 模型（USDZ），可自由换角度、接交互与状态驱动"
        }
    }

    var systemImage: String {
        switch self {
        case .live2d:     return "person.crop.rectangle"
        case .blender3d:  return "cube.transparent"
        case .realtime3d: return "cube"
        }
    }
}

struct ApiModelConfig: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var endpoint: String
    var apiKey: String
    var modelName: String
    var isVLM: Bool
}

struct TtsApiConfig: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var endpoint: String
    var apiKey: String
    var voice: String
    var model: String
}

struct AppSettings: Codable, Hashable, Sendable {
    var llmEndpoint: String = "http://127.0.0.1:11434/v1"
    var llmModel: String = ""
    var llmApiKey: String = ""
    var llmTemperature: Double = 0.8
    var llmMaxTokens: Int = 2048

    var ttsEndpoint: String = "http://127.0.0.1:9880"
    var ttsModel: String = ""
    var ttsVoiceId: String = "default"
    var ttsSpeed: Double = 1.0
    var ttsApiModels: [TtsApiConfig] = []

    var apiModels: [ApiModelConfig] = []

    var fontSizeLevel: Int = 2
    var bubbleDisplayMode: BubbleDisplayMode = .voiceAndText

    /// 视频通话场景：Live2D 立绘 / Blender 3D 人像
    var callScene: CallScene = .live2d

    // 翻译
    var translationEnabled: Bool = false
    var translationTargetLang: String = "中文"

    // 主题颜色
    var themeColor: String = "blue"

    // MARK: v1 新增（缺字段一律走默认值，不破坏旧 settings.json 解码）

    /// 助手回复到达后自动朗读（消费方：app-speech 的朗读链路）。
    /// 默认开——对齐需求 §2.3「助手回复后自动朗读」。用户可在设置里关掉。
    var autoSpeakReplies: Bool = true
    /// 语音输入总开关（消费方：app-speech / app-ui 决定是否露出麦克风入口）。
    /// 默认开；关掉 = 不申请麦克风权限、不显示录音入口。
    var voiceInputEnabled: Bool = true

    // 界面风格：写实毛玻璃 / Q版二次元；卡通风格下再选配色
    /// RAG 记忆层开关（M5.2）：开启后走 `<记忆>+[检索结果]+[问题]` 分层部署格式。
    ///
    /// **默认开（2026-10-11 Lead 集成修复）**：原设计默认关（理由是端侧分层格式要等微调模型），
    /// 但当时**全 App 没有任何 UI 能打开它**，结果是记忆系统在线上完全不可达——
    /// 既不写入也不召回，而验收台因为直接设标志位而一路绿灯（「代码在但没接上」）。
    /// 现在默认开 + 设置页「语言模型 → 长期记忆」可关；模型格式不匹配时可自行关掉。
    var memoryRAGEnabled: Bool = true

    /// 状态块开关（spec §2 的 `[STATE_BLOCK]` 尾部件）。
    ///
    /// **默认开**，与 `memoryRAGEnabled` 同理：默认关且没有 UI 入口 = 代码在但没接上
    /// （本仓为这个形态付过一次代价，见 `memoryRAGEnabled` 的注释）。
    /// 关掉 = 组装串与接入前**逐字节一致**（`scripts/state-block/check-integration.sh`
    /// 拿改动前抓的 golden 文本对拍，不是「我保证一样」）。
    var stateBlockEnabled: Bool = true

    /// 「跟 Selen 聊会」接到 qq-bot 的心智（十环 / 记忆 / 情绪 / TTS）。
    ///
    /// **默认开**：她的本事长在十环里，关掉就等于让 Mineside 自带一套人格
    /// —— 同一个角色两个脑子，说的话会互相矛盾。连不上时聊天页会明确报
    /// 「心智服务没起」，不会静默退回另一个模型。
    var useSelenBridge: Bool = true
    /// 心智服务的地址。`node bridge.mjs --local` 起的那个。
    var selenBridgeURL: String = "http://127.0.0.1:8141"
    /// 本地服务一般不需要；将来放到别的机器上时用。
    var selenBridgeToken: String? = nil
    /// 这一路会话在 chat.db 里记成谁。记忆和关系按它累积。
    var selenUserId: String = "mineside:me"
    /// 界面上显示的名字，也用于她称呼你。
    var selenNickname: String = "我"

    var uiStyle: UIStyle = .cartoon
    var cartoonTheme: CartoonTheme = .warmBrown
    // 浅色 / 深色 / 跟随系统
    var colorScheme: ColorSchemePreference = .automatic

    var fontSize: Double {
        let sizes: [Double] = [12, 13, 15, 17, 19, 22, 25]
        let idx = max(0, min(fontSizeLevel, sizes.count - 1))
        return sizes[idx]
    }

    var useMockLLM: Bool { llmModel.isEmpty }
    var useMockTTS: Bool { ttsModel.isEmpty }

    var isUsingApiModel: Bool { llmModel.hasPrefix("api:") }
    var currentApiModel: ApiModelConfig? {
        guard isUsingApiModel else { return nil }
        let id = String(llmModel.dropFirst(4))
        return apiModels.first { $0.id.uuidString == id }
    }

    var isUsingTtsApi: Bool { ttsModel.hasPrefix("api:") }
    var currentTtsApi: TtsApiConfig? {
        guard isUsingTtsApi else { return nil }
        let id = String(ttsModel.dropFirst(4))
        return ttsApiModels.first { $0.id.uuidString == id }
    }

    static let fontSizeLabels = ["特小", "小", "标准", "大", "特大", "超大", "巨大"]
    static let translationLangs = ["中文", "English", "日本語", "한국어", "Français", "Deutsch", "Español"]
    static let themeColorOptions = ["blue", "purple", "green", "orange", "pink", "red", "teal"]
    static let themeColorLabels = ["深蓝", "紫色", "绿色", "橙色", "粉色", "红色", "青色"]
    static let themeColorValues: [String: Color] = [
        "blue": Color(red: 0.2, green: 0.4, blue: 0.9),
        "purple": Color(red: 0.6, green: 0.3, blue: 0.9),
        "green": Color(red: 0.2, green: 0.7, blue: 0.4),
        "orange": Color(red: 0.9, green: 0.6, blue: 0.2),
        "pink": Color(red: 0.9, green: 0.3, blue: 0.5),
        "red": Color(red: 0.85, green: 0.25, blue: 0.25),
        "teal": Color(red: 0.2, green: 0.7, blue: 0.7),
    ]
    var themeColorValue: Color {
        AppSettings.themeColorValues[themeColor] ?? AppSettings.themeColorValues["blue"]!
    }

    init() {}

    // 兼容旧版本 settings.json：新增字段缺失时走默认值，而不是整个解码失败
    private enum CodingKeys: String, CodingKey {
        case llmEndpoint, llmModel, llmApiKey, llmTemperature, llmMaxTokens
        case ttsEndpoint, ttsModel, ttsVoiceId, ttsSpeed, ttsApiModels
        case apiModels
        case fontSizeLevel, bubbleDisplayMode
        case callScene
        case translationEnabled, translationTargetLang
        case themeColor
        case uiStyle, cartoonTheme, colorScheme
        case memoryRAGEnabled
        case stateBlockEnabled
        case autoSpeakReplies, voiceInputEnabled
        case useSelenBridge, selenBridgeURL, selenBridgeToken, selenUserId, selenNickname
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        llmEndpoint        = try c.decodeIfPresent(String.self, forKey: .llmEndpoint) ?? "http://127.0.0.1:11434/v1"
        llmModel           = try c.decodeIfPresent(String.self, forKey: .llmModel) ?? ""
        llmApiKey          = try c.decodeIfPresent(String.self, forKey: .llmApiKey) ?? ""
        llmTemperature     = try c.decodeIfPresent(Double.self, forKey: .llmTemperature) ?? 0.8
        llmMaxTokens       = try c.decodeIfPresent(Int.self, forKey: .llmMaxTokens) ?? 2048
        ttsEndpoint        = try c.decodeIfPresent(String.self, forKey: .ttsEndpoint) ?? "http://127.0.0.1:9880"
        ttsModel           = try c.decodeIfPresent(String.self, forKey: .ttsModel) ?? ""
        ttsVoiceId         = try c.decodeIfPresent(String.self, forKey: .ttsVoiceId) ?? "default"
        ttsSpeed           = try c.decodeIfPresent(Double.self, forKey: .ttsSpeed) ?? 1.0
        ttsApiModels       = try c.decodeIfPresent([TtsApiConfig].self, forKey: .ttsApiModels) ?? []
        apiModels          = try c.decodeIfPresent([ApiModelConfig].self, forKey: .apiModels) ?? []
        fontSizeLevel      = try c.decodeIfPresent(Int.self, forKey: .fontSizeLevel) ?? 2
        bubbleDisplayMode  = try c.decodeIfPresent(BubbleDisplayMode.self, forKey: .bubbleDisplayMode) ?? .voiceAndText
        callScene          = try c.decodeIfPresent(CallScene.self, forKey: .callScene) ?? .live2d
        translationEnabled = try c.decodeIfPresent(Bool.self, forKey: .translationEnabled) ?? false
        translationTargetLang = try c.decodeIfPresent(String.self, forKey: .translationTargetLang) ?? "中文"
        themeColor         = try c.decodeIfPresent(String.self, forKey: .themeColor) ?? "blue"
        uiStyle            = try c.decodeIfPresent(UIStyle.self, forKey: .uiStyle) ?? .cartoon
        cartoonTheme       = try c.decodeIfPresent(CartoonTheme.self, forKey: .cartoonTheme) ?? .warmBrown
        colorScheme        = try c.decodeIfPresent(ColorSchemePreference.self, forKey: .colorScheme) ?? .automatic
        memoryRAGEnabled   = try c.decodeIfPresent(Bool.self, forKey: .memoryRAGEnabled) ?? true
        stateBlockEnabled  = try c.decodeIfPresent(Bool.self, forKey: .stateBlockEnabled) ?? true
        autoSpeakReplies   = try c.decodeIfPresent(Bool.self, forKey: .autoSpeakReplies) ?? true
        voiceInputEnabled  = try c.decodeIfPresent(Bool.self, forKey: .voiceInputEnabled) ?? true
        useSelenBridge     = try c.decodeIfPresent(Bool.self, forKey: .useSelenBridge) ?? true
        selenBridgeURL     = try c.decodeIfPresent(String.self, forKey: .selenBridgeURL) ?? "http://127.0.0.1:8141"
        selenBridgeToken   = try c.decodeIfPresent(String.self, forKey: .selenBridgeToken)
        selenUserId        = try c.decodeIfPresent(String.self, forKey: .selenUserId) ?? "mineside:me"
        selenNickname      = try c.decodeIfPresent(String.self, forKey: .selenNickname) ?? "我"
    }
}
