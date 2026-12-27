//
//  KBService.swift
//  Mineside/Services
//
//  知识库的客户端。
//
//  服务是本地跑的一个 HTTP 服务（DevelopTools/kb-service/kb.py），
//  形状跟 SaaS 一样但只有一层隔离：应用（qq / wechat / claude / manual）
//  和会话（应用内的一段对话）。没有计费，也没有多租户那套东西。
//
//  key 从 ~/Library/Application Support/Mineside/kb/key.txt 读，
//  和 MCP 那边用的是同一把 —— 换一把就要两边一起改，所以只有一处真相。
//

import Foundation

// MARK: - 数据形状

struct KBApp: Decodable, Identifiable {
    let app: String
    let docs: Int
    let sessions: Int
    let available: Bool
    var id: String { app }

    var label: String {
        switch app {
        case "qq": return "QQ"
        case "wechat": return "微信"
        case "claude": return "Claude"
        case "manual": return "手记"
        default: return app
        }
    }
}

struct KBSession: Decodable, Identifiable {
    let app: String
    let session: String
    let docs: Int
    let last_at: Int?
    var id: String { "\(app)/\(session)" }

    var lastSeen: Date? {
        guard let t = last_at else { return nil }
        // 导入时有的写秒、有的写毫秒（QQ 的 created_at 是毫秒）
        return Date(timeIntervalSince1970: t > 1_000_000_000_000 ? Double(t) / 1000 : Double(t))
    }
}

struct KBHit: Decodable, Identifiable {
    let score: Double
    let source: String
    let author: String
    let session: String
    let occurred_at: Int?
    let external_id: String
    let library: String
    let title: String
    let tags: [String]
    let text: String

    var id: String { external_id.isEmpty ? "\(title)-\(score)" : external_id }

    enum CodingKeys: String, CodingKey {
        case score, source, author, session, occurred_at, external_id, library, title, tags, text
    }
}

struct KBMissing: Decodable, Identifiable {
    let source: String?
    let workspace: String?
    let reason: String
    var id: String { (source ?? workspace ?? "?") + reason }
}

struct KBQueryResult: Decodable {
    let hits: [KBHit]
    let missing: [KBMissing]?
}

struct KBEvidence: Decodable, Identifiable {
    let n: Int
    let app: String
    let author: String
    let session: String
    let at: Int?
    let text: String
    var id: Int { n }
}

struct KBCoverage: Decodable {
    let window: String
    let rows: Int
    let apps: [String]
    let sessions: [String]?
}

struct KBAnswer: Decodable {
    let q: String
    let answer: String
    let evidence: [KBEvidence]
    let coverage: KBCoverage?
    let missing: [KBMissing]?
}

// MARK: - 客户端

actor KBClient {
    static let shared = KBClient()

    /// 服务端口。8799 常被别的进程占着，所以固定 8801。
    private let base: URL

    /// 验收台用别的端口起一份库副本时才传；生产只用 `shared`。
    init(base: URL = URL(string: "http://127.0.0.1:8801")!) {
        self.base = base
    }

    private var cachedKey: String?

    private var apiKey: String? {
        if let k = cachedKey { return k }
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Mineside/kb/key.txt")
        guard let s = try? String(contentsOf: path, encoding: .utf8) else { return nil }
        let k = s.trimmingCharacters(in: .whitespacesAndNewlines)
        cachedKey = k.isEmpty ? nil : k
        return cachedKey
    }

    private func request(_ path: String, method: String = "GET", body: [String: Any]? = nil,
                         timeout: TimeInterval = 60) async throws -> Data {
        guard let key = apiKey else { throw KBError.noKey }
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue(key, forHTTPHeaderField: "X-API-Key")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw KBError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    func apps() async throws -> [KBApp] {
        struct Wrap: Decodable { let apps: [KBApp] }
        return try JSONDecoder().decode(Wrap.self, from: try await request("/v1/apps")).apps
    }

    func sessions() async throws -> [KBSession] {
        struct Wrap: Decodable { let sessions: [KBSession] }
        return try JSONDecoder().decode(Wrap.self, from: try await request("/v1/sessions")).sessions
    }

    func query(_ q: String, apps: [String], sessions: [String], k: Int = 8) async throws -> KBQueryResult {
        var scope: [String: Any] = [:]
        if !apps.isEmpty { scope["apps"] = apps }
        if !sessions.isEmpty { scope["sessions"] = sessions }
        let body: [String: Any] = ["q": q, "scope": scope, "k": k]
        let data = try await request("/v1/query", method: "POST", body: body)
        return try JSONDecoder().decode(KBQueryResult.self, from: data)
    }

    /// 问答：输入问题，出答案。
    ///
    /// 和 query() 的区别不是「多调一个模型」，而是**取数方式不同**：
    /// 问「今天过得怎么样」时服务端按时间窗取全量，不按字面相似度取前 k。
    func ask(_ q: String, apps: [String], sessions: [String],
             timeout: TimeInterval = 60) async throws -> KBAnswer {
        var scope: [String: Any] = [:]
        if !apps.isEmpty { scope["apps"] = apps }
        if !sessions.isEmpty { scope["sessions"] = sessions }
        let data = try await request("/v1/ask", method: "POST",
                                     body: ["q": q, "scope": scope], timeout: timeout)
        return try JSONDecoder().decode(KBAnswer.self, from: data)
    }

    /// 加一条。app/session 决定这条记录归谁 —— 不传就是「手记」。
    func add(library: String, title: String, text: String, tags: [String],
             app: String, session: String) async throws -> Int {
        var body: [String: Any] = [
            "library": library, "title": title, "text": text, "tags": tags,
            "source": app,
        ]
        if !session.isEmpty { body["session"] = session }
        let data = try await request("/v1/docs", method: "POST", body: body)
        struct R: Decodable { let id: Int }
        return try JSONDecoder().decode(R.self, from: data).id
    }

    func health() async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:8801/health") else { return false }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            return String(data: data, encoding: .utf8)?.contains("mineside-kb") == true
        } catch {
            return false
        }
    }
}

enum KBError: LocalizedError {
    case noKey
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .noKey:
            return "没有找到知识库 key（~/Library/Application Support/Mineside/kb/key.txt）"
        case .http(let code, let body):
            return "HTTP \(code)：\(body.prefix(160))"
        }
    }
}
