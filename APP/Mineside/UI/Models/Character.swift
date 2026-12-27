import Foundation

// MARK: - 舞台绑定

/// 角色舞台的渲染后端。直接复用 `CallScene`（live2d / blender3d / realtime3d），
/// 不另立第二套同义枚举——「同一个事实只写一处」。
typealias StageKind = CallScene

/// 角色包 / 角色记录的「舞台绑定」：用哪个渲染器 + 入口资产在哪。
/// 契约见 `contracts/character-pack.v1.schema.json`（manifest.stage）。
struct StageBinding: Codable, Hashable, Sendable {
    var kind: StageKind
    /// 相对**角色资产根目录**（`characters/<id>/`）的入口路径，如 `assets/model/model3.json`。
    /// 不允许前导 `/`，不允许 `..` 越出资产根。
    var entry: String

    init(kind: StageKind, entry: String) {
        self.kind = kind
        self.entry = entry
    }

    private enum CodingKeys: String, CodingKey { case kind, entry }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawKind = try c.decodeIfPresent(String.self, forKey: .kind)
        guard let rawKind, let parsedKind = StageKind(rawValue: rawKind) else {
            throw CharacterDecodingError.invalidValue(
                field: "stage.kind",
                reason: "取值必须是 live2d | blender3d | realtime3d（实际：\(rawKind ?? "缺失")）",
                context: "角色舞台绑定")
        }
        kind = parsedKind
        let rawEntry = try c.decodeIfPresent(String.self, forKey: .entry) ?? ""
        entry = try CharacterPath.validate(rawEntry, field: "stage.entry", context: "角色舞台绑定")
    }
}

// MARK: - 资产相对路径规则

/// 角色资产路径的统一校验（角色记录与角色包共用同一口径）。
enum CharacterPath {
    /// 校验并规范化一个「相对角色资产根」的路径。
    /// 规则：非空、非绝对路径、不含 `..` 段。
    static func validate(_ raw: String, field: String, context: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CharacterDecodingError.invalidValue(field: field, reason: "不能为空", context: context)
        }
        guard !trimmed.hasPrefix("/") else {
            throw CharacterDecodingError.invalidValue(
                field: field, reason: "必须是相对路径（不能以 / 开头）：\(trimmed)", context: context)
        }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.contains("..") else {
            throw CharacterDecodingError.invalidValue(
                field: field, reason: "不能包含 ..（禁止越出角色资产根目录）：\(trimmed)", context: context)
        }
        return trimmed
    }
}

// MARK: - 可读的解码错误

/// 角色数据的解码错误。要求：`description` 可读、能指出是哪个字段、什么原因。
/// 稳定性要求（见 docs/角色资产格式-v1.md）：坏数据只丢该条，不崩、不静默吞。
enum CharacterDecodingError: Error, Equatable, LocalizedError, CustomStringConvertible {
    case missingField(_ field: String, context: String)
    case invalidValue(field: String, reason: String, context: String)

    var description: String {
        switch self {
        case let .missingField(field, context):
            return "\(context)：缺少必填字段 \(field)"
        case let .invalidValue(field, reason, context):
            return "\(context)：字段 \(field) 非法 —— \(reason)"
        }
    }

    var errorDescription: String? { description }
}

// MARK: - 角色

/// 角色 = 独立对话历史 + 独立资产绑定。每个角色有独立 system prompt、消息历史、
/// 舞台资产与记忆分区（memoryNamespace）。
///
/// **向后兼容**：`characters/index.json` 里缺 v1 新字段时按默认值补；
/// 缺 `memoryNamespace` 时补 `id.uuidString`。坏数据抛 `CharacterDecodingError`
/// （可读），由 `CharacterStore.decodeAll` 逐条容错，不整表报废。
struct Character: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    /// SF Symbol 名（无本地图片时兜底显示）
    var avatarSystemImage: String
    /// 该角色专属人设 system prompt
    var systemPrompt: String
    /// 该角色专属采样温度（覆盖全局 settings.llmTemperature）
    var temperature: Double
    /// 该角色专属 TTS 音色（nil 时回退到 settings.ttsVoiceId）
    var ttsVoiceId: String?
    let createdAt: Date
    var lastMessageAt: Date?
    /// 侧边栏显示的最后一句预览
    var lastMessagePreview: String?

    // MARK: v1 新增

    /// 本地头像图片路径，相对**角色目录**（`characters/<id>/`），如 `assets/avatar.png`。
    /// nil = 用 `avatarSystemImage`。
    var avatarImagePath: String?
    /// 该角色的舞台绑定。nil = 用全局 `settings.callScene` + 内置资产（内置角色即如此）。
    var stage: StageBinding?
    /// 来源角色包 ID（`manifest.packId`）。内置角色 / 手建角色为 nil。
    var packId: String?
    /// 来源角色包的格式版本，= `manifest.schemaVersion` 的字符串形式（如 `"1"`）。内置角色为 nil。
    var packVersion: String?
    /// 记忆分区键。默认 = `id.uuidString`；旧数据解码时补此默认值。
    /// 换角色即换分区——这是 S2「角色记忆互不串」的落点。空白值非法（会撞分区）。
    var memoryNamespace: String

    init(
        id: UUID = UUID(),
        name: String,
        avatarSystemImage: String = "person.crop.circle.fill",
        systemPrompt: String,
        temperature: Double = 0.8,
        ttsVoiceId: String? = nil,
        createdAt: Date = Date(),
        lastMessageAt: Date? = nil,
        lastMessagePreview: String? = nil,
        avatarImagePath: String? = nil,
        stage: StageBinding? = nil,
        packId: String? = nil,
        packVersion: String? = nil,
        memoryNamespace: String? = nil
    ) {
        self.id = id
        self.name = name
        self.avatarSystemImage = avatarSystemImage
        self.systemPrompt = systemPrompt
        self.temperature = temperature
        self.ttsVoiceId = ttsVoiceId
        self.createdAt = createdAt
        self.lastMessageAt = lastMessageAt
        self.lastMessagePreview = lastMessagePreview
        self.avatarImagePath = avatarImagePath
        self.stage = stage
        self.packId = packId
        self.packVersion = packVersion
        self.memoryNamespace = memoryNamespace ?? id.uuidString
    }

    // MARK: Codable（手写，为了「缺字段走默认值 + 坏数据给可读错误」）

    private enum CodingKeys: String, CodingKey {
        case id, name, avatarSystemImage, systemPrompt, temperature, ttsVoiceId
        case createdAt, lastMessageAt, lastMessagePreview
        case avatarImagePath, stage, packId, packVersion, memoryNamespace
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let context = "角色记录"

        // id：必填，且必须是合法 UUID
        guard let idRaw = try c.decodeIfPresent(String.self, forKey: .id) else {
            throw CharacterDecodingError.missingField("id", context: context)
        }
        guard let parsedId = UUID(uuidString: idRaw) else {
            throw CharacterDecodingError.invalidValue(
                field: "id", reason: "不是合法 UUID：\(idRaw)", context: context)
        }
        id = parsedId

        // name：必填，且不能是空白
        guard let rawName = try c.decodeIfPresent(String.self, forKey: .name) else {
            throw CharacterDecodingError.missingField("name", context: context)
        }
        guard !rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CharacterDecodingError.invalidValue(field: "name", reason: "不能为空白", context: context)
        }
        name = rawName

        avatarSystemImage = try c.decodeIfPresent(String.self, forKey: .avatarSystemImage)
            ?? "person.crop.circle.fill"
        systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt) ?? ""

        let rawTemperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? 0.8
        guard (0.0...2.0).contains(rawTemperature) else {
            throw CharacterDecodingError.invalidValue(
                field: "temperature", reason: "必须在 0...2 之间（实际：\(rawTemperature)）", context: context)
        }
        temperature = rawTemperature

        ttsVoiceId = Self.normalizeOptional(try c.decodeIfPresent(String.self, forKey: .ttsVoiceId))
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        lastMessageAt = try c.decodeIfPresent(Date.self, forKey: .lastMessageAt)
        lastMessagePreview = try c.decodeIfPresent(String.self, forKey: .lastMessagePreview)

        if let rawAvatar = Self.normalizeOptional(try c.decodeIfPresent(String.self, forKey: .avatarImagePath)) {
            avatarImagePath = try CharacterPath.validate(rawAvatar, field: "avatarImagePath", context: context)
        } else {
            avatarImagePath = nil
        }

        stage = try c.decodeIfPresent(StageBinding.self, forKey: .stage)
        packId = Self.normalizeOptional(try c.decodeIfPresent(String.self, forKey: .packId))
        packVersion = Self.normalizeOptional(try c.decodeIfPresent(String.self, forKey: .packVersion))

        // memoryNamespace：缺 → 默认 id.uuidString；空白 → 非法（空白会撞分区）
        if let rawNS = try c.decodeIfPresent(String.self, forKey: .memoryNamespace) {
            guard !rawNS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CharacterDecodingError.invalidValue(
                    field: "memoryNamespace", reason: "不能为空白（空白会导致记忆分区互串）", context: context)
            }
            memoryNamespace = rawNS
        } else {
            memoryNamespace = id.uuidString
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(avatarSystemImage, forKey: .avatarSystemImage)
        try c.encode(systemPrompt, forKey: .systemPrompt)
        try c.encode(temperature, forKey: .temperature)
        try c.encodeIfPresent(ttsVoiceId, forKey: .ttsVoiceId)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(lastMessageAt, forKey: .lastMessageAt)
        try c.encodeIfPresent(lastMessagePreview, forKey: .lastMessagePreview)
        try c.encodeIfPresent(avatarImagePath, forKey: .avatarImagePath)
        try c.encodeIfPresent(stage, forKey: .stage)
        try c.encodeIfPresent(packId, forKey: .packId)
        try c.encodeIfPresent(packVersion, forKey: .packVersion)
        try c.encode(memoryNamespace, forKey: .memoryNamespace)
    }

    /// 空串 / 纯空白 → nil（只针对**可选溯源字段**：空的等于没有，不该被当成一个值存下来）
    private static func normalizeOptional(_ value: String?) -> String? {
        guard let value else { return nil }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
    }
}
