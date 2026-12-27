//
//  Identity.swift
//  Mineside/Core
//
//  系统里的「人」。
//
//  在这之前，心只有一份好感、记忆只写「用户说」——因为根本不存在「谁」这个对象。
//  于是所有关系都糊成一团：对 A 的耐心算到了 B 头上，记忆里也分不清是谁说的。
//
//  这里定的三件事：
//    1. PersonID 是**不可变**的账号标识（qq:3822426837 / wechat:wxid_x / mineside:me）
//    2. 一个人可以有多个账号，用一个主身份把它们绑在一起（aliases → primary）
//    3. 关系、记忆、情绪都挂在**主身份**上，不挂在账号上
//
//  为什么主身份是必须的：同一个人在 QQ 和微信说话时，
//  如果分成两个人，就变成「两个陌生人都很熟」——那不是关系，那是两份缓存。
//

import Foundation

// MARK: - 身份

public struct PersonID: Hashable, Codable, Sendable, CustomStringConvertible, Comparable {
    public let rawValue: String

    /// 账号**只能是字符串**，而且不允许出现小数点。
    ///
    /// 这条是硬约束：QQ 那边同一个号有时是 int 有时是 float，
    /// 传过来会变成 "1345392252.0"，跟 "1345392252" 被当成两个人，
    /// 记忆和关系就各自裂成两半（真实发生过：1467 条记忆、84 个关系人对不上）。
    /// 归一化只在入口做一次，后面所有地方都吃到干净的串。
    public init(_ rawValue: String) {
        var v = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if v.hasSuffix(".0") { v = String(v.dropLast(2)) }
        // 数字段里的其他小数形式（例如 "123.45"）不是合法账号，直接截断到整数段
        if let colon = v.firstIndex(of: ":") {
            let head = String(v[v.startIndex..<colon])
            var tail = String(v[v.index(after: colon)...])
            if let dot = tail.firstIndex(of: ".") { tail = String(tail[tail.startIndex..<dot]) }
            v = "\(head):\(tail)"
        }
        self.rawValue = v
    }

    /// 渠道段：qq / wechat / mineside / cli …
    public var channel: String {
        let parts = rawValue.split(separator: ":", maxSplits: 1)
        return parts.count > 1 ? String(parts[0]) : "unknown"
    }

    /// 账号段（渠道内唯一）
    public var account: String {
        let parts = rawValue.split(separator: ":", maxSplits: 1)
        return parts.count > 1 ? String(parts[1]) : rawValue
    }

    public var isUnknown: Bool { rawValue.isEmpty || rawValue == "unknown" }

    public var description: String { rawValue }

    public static func < (a: PersonID, b: PersonID) -> Bool { a.rawValue < b.rawValue }

    // 用裸字符串编解码。
    // 默认的合成实现会写成 {"rawValue": "qq:123"}，跟外部工具（重建脚本、
    // MCP 调用方）交换数据时对不上，调试起来又很难看出是这里的问题。
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        self.init(try c.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }

    public static func qq(_ id: String) -> PersonID { PersonID("qq:\(id)") }
    public static func wechat(_ id: String) -> PersonID { PersonID("wechat:\(id)") }
    /// 这台机器的主人
    public static let owner = PersonID("mineside:me")
    /// 不知道是谁时用它。所有历史数据都会落到这里，直到被明确绑定。
    public static let unknown = PersonID("unknown")
}

// MARK: - 一个人

public struct PersonIdentity: Codable, Sendable, Identifiable, Hashable {
    /// 主身份。所有关系、记忆都挂在它上面。
    public var id: PersonID
    public var displayName: String
    /// 其余账号。任一账号说话都算这个人。
    public var aliases: [PersonID]
    public var note: String?
    public var boundAt: Date
    public var lastSeenAt: Date?

    public init(
        id: PersonID,
        displayName: String,
        aliases: [PersonID] = [],
        note: String? = nil,
        boundAt: Date = Date(),
        lastSeenAt: Date? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.aliases = aliases
        self.note = note
        self.boundAt = boundAt
        self.lastSeenAt = lastSeenAt
    }

    public var allAccounts: [PersonID] { [id] + aliases }
}

// MARK: - 注册表

public enum IdentityError: Error, LocalizedError {
    case emptyPrimary
    case conflict(String)

    public var errorDescription: String? {
        switch self {
        case .emptyPrimary: return "主身份不能为空"
        case .conflict(let s): return s
        }
    }
}

/// 身份与绑定关系。Cordis 式：register 即生效，unlink 即还原。
public actor IdentityRegistry {

    private var people: [PersonID: PersonIdentity] = [:]
    private var aliasToPrimary: [PersonID: PersonID] = [:]
    private var bus: EventBus?
    private var factory: EventFactory?

    public init() {}

    func attach(bus: EventBus, factory: EventFactory) {
        self.bus = bus
        self.factory = factory
    }

    // MARK: 解析

    /// 任何账号 → 主身份。没登记过的返回它自己（第一次见面的陌生人）。
    public func resolve(_ id: PersonID) -> PersonID {
        if let primary = aliasToPrimary[id] { return primary }
        if people[id] != nil { return id }
        return id
    }

    public func identity(of id: PersonID) -> PersonIdentity? {
        people[resolve(id)]
    }

    /// 显示名：有登记用登记的，否则退回账号本身
    public func displayName(of id: PersonID) -> String {
        if let p = identity(of: id) { return p.displayName }
        switch id.channel {
        case "qq": return "QQ \(id.account)"
        case "wechat": return "微信 \(id.account.prefix(8))"
        case "mineside": return id.account == "me" ? "主人" : id.account
        default: return id.account.isEmpty ? "未知" : id.account
        }
    }

    public func all() -> [PersonIdentity] {
        people.values.sorted { $0.lastSeenAt ?? $0.boundAt > $1.lastSeenAt ?? $1.boundAt }
    }

    // MARK: 登记与绑定

    /// 登记一个账号。已存在就只更新名字与最后出现时间。
    @discardableResult
    public func touch(_ id: PersonID, displayName: String? = nil) -> PersonIdentity {
        guard !id.isUnknown else {
            return PersonIdentity(id: .unknown, displayName: "未知")
        }
        let primary = resolve(id)
        var p = people[primary] ?? PersonIdentity(id: primary, displayName: displayName ?? primary.account)
        if let name = displayName, !name.isEmpty { p.displayName = name }
        p.lastSeenAt = Date()
        people[primary] = p
        aliasToPrimary[id] = primary
        return p
    }

    /// 把 `account` 绑到 `primary` 上。
    ///
    /// 冲突处理：如果 account 原来是一个独立的人（自己就是主身份），
    /// 就把它整个并过去——包括它已有的别名。合并不可逆，但比
    /// 「同一个人有两份关系」要可接受。
    @discardableResult
    public func link(
        _ account: PersonID,
        to primary: PersonID,
        displayName: String? = nil
    ) async throws -> PersonIdentity {
        guard !primary.isUnknown, !account.isUnknown else {
            throw IdentityError.emptyPrimary
        }
        let target = resolve(primary)
        var host = people[target] ?? PersonIdentity(id: target, displayName: displayName ?? target.account)

        if let name = displayName, !name.isEmpty { host.displayName = name }

        // account 原先若是别人的主身份，把那一整团并过来
        if let oldPrimary = aliasToPrimary[account], oldPrimary != target,
           let absorbed = people[oldPrimary] {
            for a in absorbed.allAccounts where a != target {
                host.aliases.append(a)
                aliasToPrimary[a] = target
            }
            people[oldPrimary] = nil
        }

        if account != target, !host.aliases.contains(account) {
            host.aliases.append(account)
        }
        aliasToPrimary[account] = target
        aliasToPrimary[target] = target
        people[target] = host

        if let bus, let factory {
            await bus.publish(factory.make(
                type: "identity.linked",
                payload: .object([
                    "primary": .string(target.rawValue),
                    "account": .string(account.rawValue),
                    "displayName": .string(host.displayName),
                    "aliases": .array(host.aliases.map { .string($0.rawValue) }),
                ])
            ))
        }
        return host
    }

    /// 解开一个账号的绑定，让它重新成为独立的人。
    @discardableResult
    public func unlink(_ account: PersonID) -> PersonIdentity? {
        guard let primary = aliasToPrimary[account], primary != account,
              var host = people[primary] else { return nil }
        host.aliases.removeAll { $0 == account }
        people[primary] = host
        aliasToPrimary[account] = nil
        return PersonIdentity(id: account, displayName: account.account)
    }

    // MARK: 持久化

    /// 身份与绑定关系落盘。
    ///
    /// 必须落盘：手域的 MCP 服务器是独立进程，它读不到这里的 actor 状态，
    /// 「QQ 号绑定微信」这种关系一旦只存在内存里，MCP 那边就是瞎的。
    public func save(to path: String) {
        let enc = JSONEncoder()
        // Unix 秒：绑定文件 MCP 那边（node）也会读写，
        // 用 Swift 默认的 2001 基准会让两边算出来的时间差 31 年。
        enc.dateEncodingStrategy = .secondsSince1970
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(all()) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    public func load(from path: String) {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let list = try? dec.decode([PersonIdentity].self, from: data) else { return }
        for p in list {
            people[p.id] = p
            aliasToPrimary[p.id] = p.id
            for a in p.aliases { aliasToPrimary[a] = p.id }
        }
    }

    /// 绑定关系导出：给 MCP / 前端用
    public func snapshot() -> [JSONValue] {
        all().map { p in
            .object([
                "primary": .string(p.id.rawValue),
                "displayName": .string(p.displayName),
                "aliases": .array(p.aliases.map { .string($0.rawValue) }),
                "note": .string(p.note ?? ""),
                "boundAt": .double(p.boundAt.timeIntervalSince1970),
                "lastSeenAt": p.lastSeenAt.map { .double($0.timeIntervalSince1970) } ?? .null,
            ])
        }
    }
}
