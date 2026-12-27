//
//  KBRecall.swift
//  Mineside/Services
//
//  B1 · 知识库接进聊天：脑侧的一个工具。
//
//  问「今天过得怎么样」「这周聊了什么」这类**按时间段回顾**的话时，先打一次
//  kb-service 的 `/v1/ask`（服务端按时间窗取全量、规则出答案，不调模型），
//  再把它返回的答案和证据交给模型组织语言。
//
//  为什么不放进「手」（MCP.swift）：手只做外部工具，查询记忆不在手的范围里。
//
//  三条约束：
//  - **一轮最多一次** `/v1/ask`。调用点在 `ChatViewModel.send` 里，每轮只走一遍。
//  - **KB 没有记录 → 直接说没有，不调模型**。模型拿到「没有记录」也可能顺嘴编一天出来，
//    这里不给它这个机会。回复文本由 `emptyReply` 给出，时间段原样取 KB 的 `coverage.window`。
//  - **KB 不可用（没起服务 / 没 key / 超时）→ 本轮当没有这个工具**，照常聊天。
//    不可用 ≠ 没有记录：不许把「连不上」说成「今天什么都没发生」。
//
//  Selen 桥（qq-bot `/chat`）这条路不走本工具：桥只收一句 `text`，没有旁路上下文的入口，
//  把证据拼进 `text` 会被那边当成用户说的话记进 chat.db。见 docs/OPUS-LOG.md B1 卡点。
//

import Foundation

enum KBRecall {

    /// 一次查询的结果。`answer` / `evidence` 原样来自 `/v1/ask`。
    struct Grounding: Sendable {
        let window: String
        let rows: Int
        let answer: String
        let evidence: [Line]

        struct Line: Sendable {
            let n: Int
            let app: String
            let author: String
            let at: Int?
            let text: String
        }

        var isEmpty: Bool { rows == 0 }
    }

    /// 验收台钩子：非 nil 时用这个客户端（指向库副本）。生产恒为 nil → `KBClient.shared`。
    static var clientOverride: KBClient?

    /// 聊天里等 KB 的上限。服务是本机规则计算，实测几十毫秒；超过这个数就当它不在。
    static let timeout: TimeInterval = 3

    // MARK: - 触发

    /// 时间词：与 kb.py `resolve_window` 认的同一组。认不出时间窗的问题，服务端取不到全量。
    private static let windowWords = ["今天", "今日", "昨天", "昨日", "前天", "这周", "本周", "上周",
                                      "本月", "这个月"]
    /// 回顾类动词：与 kb.py `classify` 判 recap 的同一组，外加「怎么样」。
    private static let recapWords = ["过得", "干了什么", "做了什么", "聊了什么", "说了什么", "发生",
                                     "忙什么", "总结", "回顾", "怎么样"]

    /// 这句话要不要先查 KB：时间窗 + 回顾，两样都有才查。
    /// 「今天天气怎么样」也会命中——服务端会如实返回那段时间的记录，模型据此回答，
    /// 代价是一次本机请求，不会编出东西。
    static func shouldConsult(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 40 else { return false }
        let hasWindow = windowWords.contains { t.contains($0) }
            || t.range(of: #"最近\s*[0-9一二两三四五六七八九十]+\s*天"#, options: .regularExpression) != nil
        return hasWindow && recapWords.contains { t.contains($0) }
    }

    // MARK: - 调用

    /// 打一次 `/v1/ask`。失败返回 nil（= 本轮不用这个工具），并记一条日志。
    static func consult(_ question: String) async -> Grounding? {
        let client = clientOverride ?? KBClient.shared
        let started = Date()
        do {
            let a = try await client.ask(question, apps: [], sessions: [], timeout: timeout)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            let g = Grounding(window: a.coverage?.window ?? "这段时间",
                              rows: a.coverage?.rows ?? a.evidence.count,
                              answer: a.answer,
                              evidence: a.evidence.map {
                                  .init(n: $0.n, app: $0.app, author: $0.author, at: $0.at, text: $0.text)
                              })
            // 只记窗口、条数、耗时；不记问题原文和记录正文。
            NSLog("[kb-recall] /v1/ask window=\(g.window) rows=\(g.rows) evidence=\(g.evidence.count) ms=\(ms)")
            return g
        } catch {
            NSLog("[kb-recall] /v1/ask 不可用，本轮不查 KB：\(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - 交给模型

    /// 时间一律按北京时间显示，与 kb.py 的 CST 同口径（服务端答案里的 `03:35` 就是这么算的）。
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)!
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    static func timeLabel(_ at: Int?) -> String {
        guard let at else { return "--" }
        let secs = at > 1_000_000_000_000 ? Double(at) / 1000 : Double(at)
        return clock.string(from: Date(timeIntervalSince1970: secs))
    }

    private static func appLabel(_ app: String) -> String {
        switch app {
        case "qq": return "QQ"
        case "wechat": return "微信"
        case "claude": return "Claude"
        case "manual": return "手记"
        default: return app
        }
    }

    /// 给模型看的证据块。`我` = 助手自己、`你` = 对方，与 KB 答案里的称呼一致。
    static func render(_ g: Grounding) -> String {
        var lines = ["[知识库记录]",
                     "时间段：\(g.window)，共 \(g.rows) 条。",
                     "概要：\(g.answer)"]
        if !g.evidence.isEmpty {
            lines.append("原始记录：")
            for e in g.evidence {
                let who = e.author == "assistant" ? "我" : (e.author == "user" ? "你" : e.author)
                let body = e.text.replacingOccurrences(of: "\n", with: " ")
                lines.append("[\(e.n)] \(timeLabel(e.at)) \(appLabel(e.app)) \(who)：\(body)")
            }
        }
        lines.append("回答时提到的时间和事件只用上面列出的；上面没有的就说记录里没有。")
        return lines.joined(separator: "\n")
    }

    /// KB 在这段时间没有记录时的回复。不调模型。
    static func emptyReply(_ g: Grounding) -> String {
        "知识库里\(g.window)没有记录，我不知道\(g.window)发生了什么。你愿意的话，跟我说说？"
    }

    // MARK: - 注入

    /// 分层 prompt：证据块插在 `[问题]` 之前（记忆层的 `[检索结果]` 之后），问题仍是最后一段。
    /// 找不到 `[问题]` 时接在末尾。
    static func inject(_ block: String, intoLayered prompt: String) -> String {
        guard let r = prompt.range(of: "[问题]\n", options: .backwards) else {
            return prompt + "\n\n" + block
        }
        return prompt.replacingCharacters(in: r, with: block + "\n\n[问题]\n")
    }

    /// 普通消息列表：证据块接在最后一条用户消息后面。只改本轮发给模型的副本，
    /// `messages`（历史 / 记忆写入读的那份）不动。
    static func inject(_ block: String, into snapshot: [Message]) -> [Message] {
        guard let idx = snapshot.lastIndex(where: { $0.role == .user }) else { return snapshot }
        var copy = snapshot
        copy[idx].content += "\n\n" + block
        return copy
    }
}
