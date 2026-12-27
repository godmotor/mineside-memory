import Foundation

/// 角色 Prompt 状态块 v1.0——**只有类型与校验，没有渲染、没有事件更新**。
///
/// 契约真源：`docs/engineering/state-block-contract.md`（逐字段表 / 白名单 / 默认值 /
/// token 口径 / 版本处理）。本文件是它在 Swift 侧的镜像。**两者必须一致**，
/// `scripts/state-block/check-contract.mjs` 会从文档解析白名单与默认值来核对本文件的枚举。
///
/// 本文件**不实现**：
/// - 渲染（单行 JSON、`[STATE_BLOCK]` 包裹、≤400 token 裁剪）→ 渲染层节点
/// - 事件驱动更新与亲密度状态机 → 状态维护层节点
/// - 与 `MemoryPrompt` 组装链路的接线 → 接入节点
///
/// 唯一职责：说清「一个合法的状态块对象长什么样」以及「不合法的怎么拒绝」。
///
/// ## 为什么手写 `encode(to:)`
///
/// 契约 §1 要求 `null` **显式输出**、键**不得省**。`Codable` 自动合成恰好相反——
/// 它把 `nil` 的可选字段整个键省掉，于是盘上「量到空」与「没接上」长得一样
/// （本仓踩过：`Codable 省掉 nil 键`）。所以这里的 `encode(to:)` / `init(from:)`
/// 逐键手写，`encodeIfPresent` 一个都不用。
enum StateBlockContract {

    /// 契约版本。**逐字相等**才通过，不做宽松匹配（契约 §8）。
    static let version = "1.0"

    /// spec §5：状态块体积预算上限（token）。
    static let tokenBudget = 400

    /// `active.topics` / `active.promises` 条数上限（契约 §2.5）。
    static let topicLimit = 5

    /// 渲染包裹标记（契约 §1）。
    static let openTag = "[STATE_BLOCK]"
    static let closeTag = "[/STATE_BLOCK]"

    // MARK: - 白名单（契约 §3）

    /// 顶层键，**顺序即 schema 键序**（渲染层照此输出）。
    static let topKeys = ["v", "ts", "scene", "relationship", "emotion",
                          "active", "memory_refs", "rules", "trace"]

    static let sceneKeys = ["location", "daypart", "activity"]
    static let relationshipKeys = ["intimacy_stage", "stage_label", "nickname"]
    static let emotionKeys = ["mood", "mood_trigger", "energy"]
    static let activeKeys = ["topics", "promises", "ongoing_task"]

    /// 全部白名单键（含嵌套），给「白名单键总数 = 21」这条断言用。
    static var allKeys: [String] {
        topKeys + sceneKeys + relationshipKeys + emotionKeys + activeKeys
    }

    // MARK: - 枚举取值（契约 §6.4）

    enum Daypart: String, CaseIterable, Codable {
        case morning, afternoon, evening, night
    }

    enum Activity: String, CaseIterable, Codable {
        case chatting, working, resting, commuting, sleeping
    }

    /// ⚠️ 与渲染器的 `AvatarRuntimeState.Mood`（`Views/Stage/Live2DStageView.swift`）
    /// **同名但域不同**：本枚举是「影响角色行为的情绪状态」，那边是从回复文本分类出的
    /// **渲染态**。契约取两者并集以免任一来源的合法值被拒。
    /// **不可直接互赋**——映射未定义（契约 §10 UNRESOLVED-1）。
    enum Mood: String, CaseIterable, Codable {
        // 仓库既有 AvatarRuntimeState.Mood 的取值
        case neutral, thinking, happy, sleepy, sad
        // spec §3 示例块给出的取值
        case warm
    }

    // MARK: - stage_label ↔ intimacy_stage（契约 §5，四组文案是契约的一部分）

    static let stageMap: [Int: String] = [0: "陌生人", 1: "认识", 2: "熟稔", 3: "亲密"]

    static func label(forStage stage: Int) -> String? { stageMap[stage] }
}

// MARK: - 类型定义（契约 §2）

/// 状态块 v1.0。字段名与 JSON 键名逐字对应（`CodingKeys` 显式给出 snake_case）。
struct StateBlock: Equatable {

    // MARK: 顶层

    /// 契约版本，恒 `"1.0"`。
    var v: String = StateBlockContract.version
    /// 渲染时刻 RFC3339（带时区）。**每轮必更**。
    var ts: String
    var scene: Scene
    var relationship: Relationship
    var emotion: Emotion
    var active: Active
    /// RAG 检索命中的正式记忆。**每轮必更**。
    var memoryRefs: [String] = []
    /// 规则库注入。**事件触发**（规则增删）。仓库暂无规则库 → 恒 `[]`（契约 §6.7）。
    var rules: [String] = []
    /// 本块引用的全部组件 ID；**必须恒等于** `memoryRefs ∪ rules`（保序、去重）。
    var trace: [String] = []

    // MARK: 嵌套

    /// `scene`：**事件触发**（会话开始 / 用户明示切换）。
    ///
    /// 三个字段全部默认 `null`——spec §7「不可含用户没说过的事实」是原则，
    /// 不止 `location`：给缺省值就是在编造。
    struct Scene: Equatable {
        /// 缺省 `null`（**禁止编造**，spec §7）。
        var location: String? = nil
        var daypart: StateBlockContract.Daypart? = nil
        var activity: StateBlockContract.Activity? = nil

        /// 全空即等于「什么都没推断出来」。
        static let empty = Scene()
    }

    /// `relationship`：**事件触发**（状态机跳变 / TTL 降级）。
    struct Relationship: Equatable {
        /// 亲密度阶段 0~3。默认 `0`。
        var intimacyStage: Int = 0
        /// **派生字段**：必须恒等于 `stageMap[intimacyStage]`，不等则整块拒绝（契约 §5）。
        var stageLabel: String = "陌生人"
        /// 用户显式给的称呼（如「让我叫你xx」）。默认 `""`。
        var nickname: String = ""

        /// 按 stage 重建，保证 `stageLabel` 不漂（状态机节点应当用这个而不是手写 label）。
        static func make(stage: Int) -> Relationship? {
            guard let label = StateBlockContract.label(forStage: stage) else { return nil }
            return Relationship(intimacyStage: stage, stageLabel: label, nickname: "")
        }
    }

    /// `emotion`：`mood` **事件触发**（禁止每轮随机）；`energy` **每轮必更**。
    struct Emotion: Equatable {
        /// 无事件时为 `null`。默认 `null`。
        var mood: StateBlockContract.Mood? = nil
        /// 无事件时为 `null`。与 `mood` 同生共死：`mood == nil` 时本字段必须也是 `nil`。
        var moodTrigger: String? = nil
        /// 0.0~1.0 闭区间，默认 `0.7`（spec §4）。
        var energy: Double = 0.7
    }

    /// `active`：`topics` **每轮必更**；`promises` 事件触发。
    struct Active: Equatable {
        /// 会话内高频主题，**最多 5 项**，超出 FIFO 去尾。
        var topics: [String] = []
        /// 承诺过未兑现的事；承诺时加入、兑现时移除。
        var promises: [String] = []
        /// 进行中的任务。默认 `null`。
        var ongoingTask: String? = nil
    }
}

// MARK: - 默认块（契约 §4.2）

extension StateBlock {

    /// 默认块：`v` 不符 / 连续 3 次失败时的**重置目标**。
    ///
    /// `ts` 必须传当前时刻——默认值里没有「固定 ts」这种东西，它是每轮必更字段。
    static func makeDefault(ts: String) -> StateBlock {
        StateBlock(ts: ts,
                   scene: .empty,
                   relationship: Relationship(),
                   emotion: Emotion(),
                   active: Active())
    }
}

// MARK: - Codable（**全部手写**，保证 null 显式输出、键不省）

extension StateBlock: Codable {

    enum CodingKeys: String, CodingKey {
        case v, ts, scene, relationship, emotion, active
        case memoryRefs = "memory_refs"
        case rules, trace
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(String.self, forKey: .v) ?? StateBlockContract.version
        ts = try c.decodeIfPresent(String.self, forKey: .ts) ?? ""
        scene = try c.decodeIfPresent(Scene.self, forKey: .scene) ?? .empty
        relationship = try c.decodeIfPresent(Relationship.self, forKey: .relationship) ?? Relationship()
        emotion = try c.decodeIfPresent(Emotion.self, forKey: .emotion) ?? Emotion()
        active = try c.decodeIfPresent(Active.self, forKey: .active) ?? Active()
        memoryRefs = try c.decodeIfPresent([String].self, forKey: .memoryRefs) ?? []
        rules = try c.decodeIfPresent([String].self, forKey: .rules) ?? []
        trace = try c.decodeIfPresent([String].self, forKey: .trace) ?? []
    }

    /// 缺字段补默认值；**`null` 显式写出**（`encodeIfPresent` 一个都不用）。
    ///
    /// 需要「键全在、值可为 null」的形态：下游要能区分「这是 null」与「渲染层漏了这个键」。
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(v, forKey: .v)
        try c.encode(ts, forKey: .ts)
        try c.encode(scene, forKey: .scene)
        try c.encode(relationship, forKey: .relationship)
        try c.encode(emotion, forKey: .emotion)
        try c.encode(active, forKey: .active)
        try c.encode(memoryRefs, forKey: .memoryRefs)
        try c.encode(rules, forKey: .rules)
        try c.encode(trace, forKey: .trace)
    }
}

extension StateBlock.Scene: Codable {
    enum CodingKeys: String, CodingKey { case location, daypart, activity }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        location = try c.decodeIfPresent(String.self, forKey: .location)
        daypart = try c.decodeIfPresent(StateBlockContract.Daypart.self, forKey: .daypart)
        activity = try c.decodeIfPresent(StateBlockContract.Activity.self, forKey: .activity)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(location, forKey: .location)
        try c.encode(daypart, forKey: .daypart)
        try c.encode(activity, forKey: .activity)
    }
}

extension StateBlock.Relationship: Codable {
    enum CodingKeys: String, CodingKey {
        case intimacyStage = "intimacy_stage"
        case stageLabel = "stage_label"
        case nickname
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        intimacyStage = try c.decodeIfPresent(Int.self, forKey: .intimacyStage) ?? 0
        stageLabel = try c.decodeIfPresent(String.self, forKey: .stageLabel) ?? "陌生人"
        nickname = try c.decodeIfPresent(String.self, forKey: .nickname) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(intimacyStage, forKey: .intimacyStage)
        try c.encode(stageLabel, forKey: .stageLabel)
        try c.encode(nickname, forKey: .nickname)
    }
}

extension StateBlock.Emotion: Codable {
    enum CodingKeys: String, CodingKey {
        case mood
        case moodTrigger = "mood_trigger"
        case energy
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mood = try c.decodeIfPresent(StateBlockContract.Mood.self, forKey: .mood)
        moodTrigger = try c.decodeIfPresent(String.self, forKey: .moodTrigger)
        energy = try c.decodeIfPresent(Double.self, forKey: .energy) ?? 0.7
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(mood, forKey: .mood)
        try c.encode(moodTrigger, forKey: .moodTrigger)
        try c.encode(energy, forKey: .energy)
    }
}

extension StateBlock.Active: Codable {
    enum CodingKeys: String, CodingKey {
        case topics, promises
        case ongoingTask = "ongoing_task"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        topics = try c.decodeIfPresent([String].self, forKey: .topics) ?? []
        promises = try c.decodeIfPresent([String].self, forKey: .promises) ?? []
        ongoingTask = try c.decodeIfPresent(String.self, forKey: .ongoingTask)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(topics, forKey: .topics)
        try c.encode(promises, forKey: .promises)
        try c.encode(ongoingTask, forKey: .ongoingTask)
    }
}
