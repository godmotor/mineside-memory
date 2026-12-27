import Foundation

// MARK: - 通用 JSON 值
//
// 项目里已经有 `JSONValue`（Core/Event.swift，Hashable + Codable）。
// 这里不再定义第二份 —— 同名类型会让整个 target 编译不过（invalid redeclaration）。
// 只补三个这里需要、而那边没有的便利成员。

public extension JSONValue {
    static func parse(_ text: String) throws -> JSONValue {
        guard let data = text.data(using: .utf8) else {
            throw CoreToolError.badArguments("参数不是 UTF-8")
        }
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let dict) = self { return dict[key] }
        return nil
    }
}

// MARK: - 错误

public enum CoreToolError: LocalizedError {
    case unknownTool(String)
    case badArguments(String)
    case denied(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .unknownTool(let name): return "没有这个工具：\(name)"
        case .badArguments(let why): return "参数不成立：\(why)"
        case .denied(let why): return "被拦下：\(why)"
        case .failed(let why): return "执行失败：\(why)"
        }
    }
}

// MARK: - 风险等级
//
// 这张表决定「谁能不问就做」。参考 Hermes 的审批分层：
// 只读的随便跑，写文件要过闸，删数据/花钱/发消息必须问人。

public enum ToolRisk: Int, Comparable, Sendable {
    case readOnly = 0      // 只读：读文件、查记忆、看状态
    case reversible = 1    // 可回滚：写新文件、建目录、改草稿
    case destructive = 2   // 不可回滚：删、覆盖、git 重置
    case external = 3      // 对外：发消息、付款、调用第三方写接口

    public static func < (lhs: ToolRisk, rhs: ToolRisk) -> Bool { lhs.rawValue < rhs.rawValue }
}

// MARK: - 工具规格（直接映射到 OpenAI 兼容的 tools 字段）

public struct ToolSpec: Sendable {
    public var name: String
    public var summary: String            // 一句话，进提示词索引
    public var parameters: [String: JSONValue]
    public var risk: ToolRisk
    /// 是否默认加载进提示词。工具多了以后只把常用的放前面，
    /// 其余靠 `tool_search` 按需找 —— Hermes 的 deferral 机制。
    public var alwaysLoaded: Bool

    public init(name: String,
                summary: String,
                parameters: [String: JSONValue],
                risk: ToolRisk = .readOnly,
                alwaysLoaded: Bool = true) {
        self.name = name
        self.summary = summary
        self.parameters = parameters
        self.risk = risk
        self.alwaysLoaded = alwaysLoaded
    }

    /// 转成 API 的 tool schema
    public var schema: JSONValue {
        .object([
            "type": .string("function"),
            "function": .object([
                "name": .string(name),
                "description": .string(summary),
                "parameters": .object(parameters),
            ]),
        ])
    }
}

// MARK: - 工具结果

public struct ToolResult: Sendable {
    public var text: String
    public var isError: Bool
    public var isMock: Bool        // 没接上的能力必须标出来，不许冒充真结果
    public var artifacts: [String] // 产出文件的绝对路径

    public init(text: String, isError: Bool = false, isMock: Bool = false, artifacts: [String] = []) {
        self.text = text
        self.isError = isError
        self.isMock = isMock
        self.artifacts = artifacts
    }

    public static func ok(_ text: String, artifacts: [String] = []) -> ToolResult {
        ToolResult(text: text, artifacts: artifacts)
    }

    public static func error(_ why: String) -> ToolResult {
        ToolResult(text: why, isError: true)
    }

    public static func mock(_ why: String) -> ToolResult {
        ToolResult(text: why, isError: false, isMock: true)
    }
}

// MARK: - 工具

public protocol CoreTool: Sendable {
    var spec: ToolSpec { get }
    func call(_ arguments: JSONValue) async throws -> ToolResult
}

// MARK: - 注册表

public final class ToolRegistry: @unchecked Sendable {
    private var tools: [String: any CoreTool] = [:]
    private let lock = NSLock()

    public init() {}

    public func register(_ tool: any CoreTool) {
        lock.lock(); defer { lock.unlock() }
        tools[tool.spec.name] = tool
    }

    public func register(_ list: [any CoreTool]) {
        for tool in list { register(tool) }
    }

    public func tool(named name: String) -> (any CoreTool)? {
        lock.lock(); defer { lock.unlock() }
        return tools[name]
    }

    public var all: [any CoreTool] {
        lock.lock(); defer { lock.unlock() }
        return tools.values.sorted { $0.spec.name < $1.spec.name }
    }

    /// 进提示词的那批（常驻 + 按需搜索到的）
    public func promptSpecs(alwaysLoadedOnly: Bool = true) -> [ToolSpec] {
        all.map(\.spec).filter { alwaysLoadedOnly ? $0.alwaysLoaded : true }
    }

    /// 按关键词找工具：先精确匹配名字，再匹配摘要
    public func search(_ query: String, limit: Int = 10) -> [ToolSpec] {
        let q = query.lowercased()
        let scored: [(Int, ToolSpec)] = all.map(\.spec).compactMap { spec in
            let name = spec.name.lowercased()
            if name == q { return (0, spec) }
            if name.contains(q) { return (1, spec) }
            if spec.summary.lowercased().contains(q) { return (2, spec) }
            return nil
        }
        return scored.sorted { $0.0 < $1.0 }.prefix(limit).map(\.1)
    }
}
