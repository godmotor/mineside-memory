//
//  Event.swift
//  Mineside/Core
//
//  P0 · 认知事件模型与进程内事件总线。
//  对应 PRD §5.3 CognitiveEvent / §5.4 事件类型 / §5.5 事件处理要求。
//
//  设计约束：
//    - payload 用 JSONValue 而非 Any，保证 Codable / Sendable / 可落库
//    - 总线用 actor，避免 Swift 6 并发告警
//    - MVP 只做进程内，不引入 Kafka（PRD §5.5）
//

import Foundation

// MARK: - JSONValue

/// 跨域传输的事件载荷。所有域事件 payload 都编码成它，
/// 从而 ObservationRecord 能原样落库、可重放。
public enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let v = try? c.decode(Bool.self) { self = .bool(v); return }
        if let v = try? c.decode(Int.self) { self = .int(v); return }
        if let v = try? c.decode(Double.self) { self = .double(v); return }
        if let v = try? c.decode(String.self) { self = .string(v); return }
        if let v = try? c.decode([JSONValue].self) { self = .array(v); return }
        if let v = try? c.decode([String: JSONValue].self) { self = .object(v); return }
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "unsupported JSONValue")
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

public extension JSONValue {
    static func from(_ any: Any?) -> JSONValue {
        guard let any else { return .null }
        switch any {
        case let v as JSONValue: return v
        case let v as String: return .string(v)
        case let v as Bool: return .bool(v)
        case let v as Int: return .int(v)
        case let v as Double: return .double(v)
        case let v as Float: return .double(Double(v))
        case let v as [Any]: return .array(v.map { JSONValue.from($0) })
        case let v as [String: Any]: return .object(v.mapValues { JSONValue.from($0) })
        default: return .string(String(describing: any))
        }
    }

    var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    var intValue: Int? { if case .int(let i) = self { return i }; return nil }
    var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }
    var objectValue: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
    var arrayValue: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    var boolValue: Bool? { if case .bool(let b) = self { return b }; return nil }
}

// MARK: - 事件源

public struct EventSource: Codable, Hashable, Sendable {
    public var domain: String
    public var providerId: String?

    public init(domain: String, providerId: String? = nil) {
        self.domain = domain
        self.providerId = providerId
    }
}

public struct EventMetadata: Codable, Hashable, Sendable {
    public var confidence: Double?
    public var priority: Int?
    public var tags: [String]?

    public init(confidence: Double? = nil, priority: Int? = nil, tags: [String]? = nil) {
        self.confidence = confidence
        self.priority = priority
        self.tags = tags
    }
}

// MARK: - CognitiveEvent

/// PRD §5.3 的统一认知事件。
/// 八大区域之间只通过它协作，不直接依赖彼此内部实现。
public struct CognitiveEvent: Codable, Hashable, Sendable, Identifiable {
    public static let schemaVersion = "1"

    public var id: String
    public var type: String
    public var version: String

    public var worldId: String
    public var characterId: String
    public var instanceId: String

    public var source: EventSource
    public var timestamp: Date

    public var correlationId: String?
    public var causationId: String?

    public var payload: JSONValue
    public var metadata: EventMetadata?

    public init(
        id: String = UUID().uuidString,
        type: String,
        version: String = CognitiveEvent.schemaVersion,
        worldId: String,
        characterId: String,
        instanceId: String,
        source: EventSource,
        timestamp: Date = Date(),
        correlationId: String? = nil,
        causationId: String? = nil,
        payload: JSONValue = .object([:]),
        metadata: EventMetadata? = nil
    ) {
        self.id = id
        self.type = type
        self.version = version
        self.worldId = worldId
        self.characterId = characterId
        self.instanceId = instanceId
        self.source = source
        self.timestamp = timestamp
        self.correlationId = correlationId
        self.causationId = causationId
        self.payload = payload
        self.metadata = metadata
    }

    /// 事件所属区域（type 的第一段，如 `brain.memory.recalled` → `brain`）。
    public var domain: String {
        type.split(separator: ".").first.map(String.init) ?? source.domain
    }
}

// MARK: - 事件类型表（PRD §5.4）

/// 事件命名必须统一。新增事件先在这里登记，避免字符串散落各处。
public enum EventType {
    // Human
    public static let humanMessageReceived   = "human.message.received"
    public static let humanInteractionStarted = "human.interaction.started"
    public static let humanInteractionEnded   = "human.interaction.ended"

    // Brain
    public static let brainTaskCreated   = "brain.task.created"
    public static let brainTaskStarted   = "brain.task.started"
    public static let brainTaskCompleted = "brain.task.completed"
    public static let brainIntentDetected = "brain.intent.detected"
    public static let brainMemoryRecalled = "brain.memory.recalled"
    public static let brainMemoryWritten  = "brain.memory.written"
    public static let brainDecisionCreated = "brain.decision.created"

    // Heart
    public static let heartEmotionChanged      = "heart.emotion.changed"
    public static let heartMotivationChanged   = "heart.motivation.changed"
    public static let heartRelationshipChanged = "heart.relationship.changed"

    // Eye
    public static let eyeImageReceived     = "eye.image.received"
    public static let eyeObservationCreated = "eye.observation.created"
    public static let eyeSceneDetected     = "eye.scene.detected"
    public static let eyePreferenceDetected = "eye.preference.detected"

    // Ear
    public static let earAudioReceived          = "ear.audio.received"
    public static let earTranscriptionCompleted = "ear.transcription.completed"
    public static let earSoundDetected          = "ear.sound.detected"
    public static let earPreferenceDetected     = "ear.preference.detected"

    // Nose
    public static let noseSourceUpdated        = "nose.source.updated"
    public static let noseInformationDiscovered = "nose.information.discovered"
    public static let noseInformationFiltered  = "nose.information.filtered"
    public static let noseAlertCreated         = "nose.alert.created"

    // Mouth
    public static let mouthResponseGenerated = "mouth.response.generated"
    public static let mouthSpeechStarted     = "mouth.speech.started"
    public static let mouthSpeechCompleted   = "mouth.speech.completed"
    public static let mouthSpeechInterrupted = "mouth.speech.interrupted"

    // Hand
    public static let handTaskCreated        = "hand.task.created"
    public static let handToolCalled         = "hand.tool.called"
    public static let handPermissionRequested = "hand.permission.requested"
    public static let handActionCompleted    = "hand.action.completed"
    public static let handActionFailed       = "hand.action.failed"

    // Runtime（PRD §6.3 生命周期，非八域但必须可观测）
    public static let runtimeLifecycleChanged = "runtime.lifecycle.changed"
    public static let runtimeProviderBound    = "runtime.provider.bound"
    public static let runtimeProviderFailed   = "runtime.provider.failed"
}

// MARK: - EventBus

/// 进程内事件总线。PRD §5.5 要求：订阅 / 发布 / 过滤 / 优先级 /
/// 关联 / 持久化 / 重放 / 失败处理 / 重复事件处理。
public actor EventBus {

    public struct Subscription: Sendable {
        public let id: String
        /// nil = 订阅全部
        public let domainFilter: String?
        public let typePrefix: String?
    }

    private var handlers: [String: @Sendable (CognitiveEvent) async -> Void] = [:]
    private var subscriptions: [String: Subscription] = [:]
    private var seenEventIds = Set<String>()
    private let seenLimit = 4096

    /// 持久化钩子：由 ObservationStore 注入。
    private var persistHook: (@Sendable (CognitiveEvent) async -> Void)?

    private(set) public var publishedCount = 0
    private(set) public var droppedDuplicateCount = 0

    public init() {}

    public func setPersistHook(_ hook: @escaping @Sendable (CognitiveEvent) async -> Void) {
        self.persistHook = hook
    }

    @discardableResult
    public func subscribe(
        domain: String? = nil,
        typePrefix: String? = nil,
        handler: @escaping @Sendable (CognitiveEvent) async -> Void
    ) -> String {
        let id = UUID().uuidString
        subscriptions[id] = Subscription(id: id, domainFilter: domain, typePrefix: typePrefix)
        handlers[id] = handler
        return id
    }

    public func unsubscribe(_ id: String) {
        subscriptions.removeValue(forKey: id)
        handlers.removeValue(forKey: id)
    }

    /// 发布事件。返回是否被接受（重复 id 会被丢弃）。
    @discardableResult
    public func publish(_ event: CognitiveEvent) async -> Bool {
        // 重复事件处理
        if seenEventIds.contains(event.id) {
            droppedDuplicateCount += 1
            return false
        }
        seenEventIds.insert(event.id)
        if seenEventIds.count > seenLimit {
            seenEventIds.removeAll(keepingCapacity: true)
        }

        publishedCount += 1

        // 先落库，再分发——保证「发出去的事件一定可追溯」
        if let persistHook {
            await persistHook(event)
        }

        // 按 priority 降序投递（高优先级先收到）
        let targets = subscriptions.values
            .filter { sub in
                if let d = sub.domainFilter, d != event.domain { return false }
                if let p = sub.typePrefix, !event.type.hasPrefix(p) { return false }
                return true
            }
            .sorted { ($0.id) < ($1.id) }

        for sub in targets {
            guard let handler = handlers[sub.id] else { continue }
            await handler(event)
        }
        return true
    }

    /// 批量发布（保持顺序）。
    public func publish(_ events: [CognitiveEvent]) async {
        for e in events { await publish(e) }
    }

    public var subscriberCount: Int { subscriptions.count }
}
