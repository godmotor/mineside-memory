import Foundation

/// 一轮回复的情绪判定结果。
struct EmotionVerdict: Equatable {
    /// 这个 mood 是哪来的——「标注」和「兜底」必须能分开看，否则没法判断模型到底有没有在标注。
    enum Source: String, Equatable {
        /// 模型首行显式标注
        case annotation
        /// 确定性分类器兜底
        case classifier
        /// 两层都没有（关闭了兜底，或回复为空）
        case none
    }

    var mood: EmotionMood
    var source: Source
    /// 收尾时才交得出的可见文本尾巴（剥离器里压着的那点；正常情况是空串）
    var tail: String
}

/// 一轮 = 一条助手回复的情绪管线：**流进流出都是可见文本 + 一个 mood**。
///
/// 装线形状（关键）：`ingest(chunk)` 返回的**只有可见增量**，调用方把它写进 messages；
/// 标注从这一刻起就不在任何用户可见的地方（历史 / 字幕 / TTS / 记忆写入读到的都是它）。
/// mood 走另一条线：`annotatedMood` 在标注到齐的那一刻就能用（流式期间就能上舞台），
/// `finish()` 给出这一轮的落定结果。
///
/// 这个形状是 leader 定的唯一接线形状：**不是**"把原文交给下游、下游自己剥"——
/// 那样剥完的文本里已经没有标注，舞台只能吃兜底，标注层等于没接。
final class EmotionPipeline {

    struct Configuration: Equatable {
        /// 是否剥离标注（关闭 = 标注原样进可见文本）
        var stripAnnotations: Bool = true
        /// 无标注时是否跑确定性兜底分类器
        var classifierFallback: Bool = true

        static let standard = Configuration()

        /// **只给反例自检用**：关掉剥离，让"可见文本不含标注"这条断言必须变红。
        static let annotationsDisabled = Configuration(stripAnnotations: false, classifierFallback: true)
    }

    /// 生产线恒为 `.standard`；验收台在跑反例前把它改成 `.annotationsDisabled`
    /// （与 `ServiceFactory.llmFactoryOverride` 同一种钩子风格：生产默认值即正确值，钩子只用来注入反例）。
    static var testingConfiguration: Configuration = .standard

    private let config: Configuration
    private var stripper = MoodAnnotationStripper()
    private var lastVerdict: EmotionVerdict?

    /// 这一轮到目前为止的**可见文本**（不含标注）
    private(set) var visibleText = ""
    /// 首行标注采信到的 mood（标注一到就有；流式期间就能上舞台）
    private(set) var annotatedMood: EmotionMood?
    private(set) var finished = false

    init(configuration: Configuration = EmotionPipeline.testingConfiguration) {
        self.config = configuration
    }

    /// 喂一个流式分片，返回**可见增量**（可能为空——分片可能整片都是标注，或者半截 token 被挂起）。
    func ingest(_ chunk: String) -> String {
        guard !finished else { return "" }      // 收尾之后再喂一律丢弃，不静默拼进旧文本
        let delta: String
        if config.stripAnnotations {
            delta = stripper.ingest(chunk)
            annotatedMood = stripper.annotatedMood
        } else {
            delta = chunk
        }
        visibleText += delta
        return delta
    }

    /// 流结束，落定这一轮：**标注优先，否则规则兜底，再否则 neutral**。
    func finish() -> EmotionVerdict {
        if let lastVerdict { return lastVerdict }

        let tail = config.stripAnnotations ? stripper.finish() : ""
        visibleText += tail

        let mood: EmotionMood
        let source: EmotionVerdict.Source
        if let annotatedMood {
            mood = annotatedMood
            source = .annotation
        } else if config.classifierFallback {
            mood = DeterministicMoodClassifier.classify(visibleText)
            source = .classifier
        } else {
            mood = .neutral
            source = .none
        }

        finished = true
        let verdict = EmotionVerdict(mood: mood, source: source, tail: tail)
        lastVerdict = verdict
        return verdict
    }

    // MARK: - 舞台合成规则（与 SwiftUI 无关，所以放在这里、由验收台直接断言）

    /// 把「这一轮落定的情绪」和「客户端自己的思考态」合成成舞台该显示的 mood。
    ///
    /// 优先级：**思考中优先 `thinking`，除非已经有更晚的明确情绪**。
    /// `decided` 只在两种时刻非 nil：模型标注到了（流式中途，比"开始思考"更晚）、
    /// 或本轮已经落定。所以这条规则的含义是"没话说的时候显示在思考，一旦有明确情绪就照它演"。
    ///
    /// 注意：**上一轮的情绪不许延续到这一轮**——调用方必须在新一轮开始时把 `decided` 清成 nil
    /// （`ChatViewModel.send` 里做了），否则发新消息时会先闪一下上一轮的表情。
    static func stageMood(decided: EmotionMood?, isThinking: Bool) -> EmotionMood {
        if let decided { return decided }
        return isThinking ? .thinking : .neutral
    }
}
