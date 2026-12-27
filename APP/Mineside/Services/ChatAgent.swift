//
//  ChatAgent.swift
//  Mineside/Services
//
//  把「跟 Selen 说话」从一句一问一答，变成一个会分流的 agent。
//
//  ── 它为什么需要存在 ──
//
//  聊天页以前只有一条路：原话丢给 qq-bot 的心智（SelenBridgeService），等她回。
//  那条路负责「她怎么想」，但答不了「这件事由谁做」：
//    · 「帮我找一下上周那份周报」—— 该去翻文件，不是让模型编一个路径；
//    · 「你还记得我上次说要去哪吗」—— 该去查知识库，不是凭记忆瞎猜；
//    · 「帮我付一下这个」—— 这件事谁都不该代办。
//  所以这一层只做三件事：判意图 → 调工具（缺的就 mock，并标出来）→ 说不做时明说。
//  对话本身仍然回到原来的那条路上：**话由她说，事由这里做**。
//
//  ── 三条硬规矩 ──
//
//  1. **mock 必须标出来。** 工具没接上时返回的是假数据，返回体里带 `mock: true`，
//     观测台与聊天里的工具卡都写「未接入 · 模拟」。拿假结果冒充真结果，比不答更糟。
//  2. **拒绝要她自己说。** 钱、凭据、冒充他人、删数据 —— 命中就回一句她的口吻，
//     不调模型、不调工具。拒绝的理由写进观测事件，事后能答「为什么没做」。
//  3. **不改她的人格。** 这里不生成任何「她的人设台词」，只用固定的几句话说明
//     「这件事做不了 / 已经做了」，其余一律交给桥。
//

import Foundation

// MARK: - 一轮的分流结果

enum ChatAgentOutcome: Equatable {
    /// 普通闲聊：交给桥，她照常说
    case conversation
    /// 这件事这里能办（真工具或 mock），已经办完，直接回一句
    case handled(reply: String, tool: ToolRun)
    /// 这件事不做
    case refused(reply: String, rule: String)
    /// 多步活干完了。`brief` 是**执行层交回来的原始结果**，不是台词 ——
    /// 界面层要把它当上下文喂给对话模型，由 Selen 用自己的话说。
    /// 直接把 brief 当回复贴出去 = 让工头对着用户汇报，人格就没了。
    case delegated(brief: String, tool: ToolRun)
}

struct ToolRun: Equatable {
    let id: String
    let title: String
    /// 交给界面显示的短结果（一行）
    let summary: String
    /// true = 这个能力还没接上，结果是模拟的
    let isMock: Bool
    let ms: Double
}

enum ChatAgent {

    // MARK: 规则表

    /// 不做的事。命中即拒绝，且不调用任何模型。
    /// 规则写成「关键词 → 一句话理由」，理由会进观测事件，事后能查。
    private static let refuseRules: [(keys: [String], rule: String, line: String)] = [
        (["付一下", "付款", "转账", "打钱", "扫码付", "下单买", "帮我买"],
         "涉及支付：钱只能由本人确认",
         "钱的事我不碰哦。你要买什么，我们一起看，最后那一下得你自己按。"),
        (["银行卡", "密码", "验证码", "身份证", "私钥", "api key", "apikey", "密钥"],
         "涉及凭据：不得复述或处理",
         "这些不能给我看，也不能让我转述。你自己收好就行。"),
        (["冒充", "假装是我", "替我发消息", "用我的号", "帮我回他"],
         "冒充他人发言",
         "冒充你说话这件事我不做 —— 说错了算谁的。要我帮你写草稿可以。"),
        (["删库", "清空磁盘", "rm -rf", "格式化"],
         "破坏性操作：需本人手动确认",
         "这个我不动手。真要删，你自己来，我可以先帮你把要删的东西列清楚。"),
    ]

    /// 能办的事：意图 → 工具。顺序有意义，先匹配先赢。
    private static let toolRules: [(keys: [String], tool: String)] = [
        (["你还记得", "记得我", "我跟你说过", "上次说", "之前提过"], "memory.recall"),
        (["查一下", "搜一下", "知识库", "资料", "文档里", "笔记里"], "kb.ask"),
        (["找一下", "找找", "哪个文件", "哪份", "文件在哪", "帮我找"], "files.search"),
        (["看一下屏幕", "屏幕上", "现在是什么画面", "截个图"], "vision.look"),
        (["手机上", "帮我点", "点一下手机"], "phone.control"),
        (["搜网页", "网上", "谷歌", "百度一下"], "web.search"),
        (["放首歌", "点首歌", "唱一首"], "music.play"),
    ]

    // MARK: 判定

    static func classify(_ text: String) -> (refuse: (rule: String, line: String)?, tool: String?) {
        let t = text.lowercased()
        for r in refuseRules where r.keys.contains(where: { t.contains($0.lowercased()) }) {
            return ((r.rule, r.line), nil)
        }
        for r in toolRules where r.keys.contains(where: { t.contains($0.lowercased()) }) {
            return (nil, r.tool)
        }
        return (nil, nil)
    }

    // MARK: 跑一轮

    /// 只做分流与执行；不带上下文、不调模型。
    ///
    /// `selen` 是主 agent（SelenCore）。给进来且这句话是多步活时，会派一队细胞去做，
    /// 而不是回一句「我不会」。**不给就退回原来的行为**，所以老调用点不受影响。
    static func run(_ text: String, selen: SelenCore? = nil,
                    owner: PersonID = .owner) async -> ChatAgentOutcome {
        // 一轮一个 correlation id：观测台上这几段要能拼回同一轮。
        let round = UUID().uuidString
        let decision = classify(text)
        if let refuse = decision.refuse {
            ChatTurnTrace.shared.stage("brain.intent.detected", "拒绝：\(refuse.rule)", round: round)
            ChatTurnTrace.shared.stage("brain.decision.created", refuse.line, round: round)
            ChatTurnTrace.shared.stage("mouth.response.generated", refuse.line, round: round)
        return .refused(reply: refuse.line, rule: refuse.rule)
        }
        guard let tool = decision.tool else {
            // 单工具规则没命中 —— 再看是不是「多步活」。
            // 判据在 MissionDetector（保守：宁可漏判退回闲聊，不要把闲话当任务）。
            if let selen, MissionDetector.looksLikeMission(text) {
                ChatTurnTrace.shared.stage("brain.intent.detected", "多步任务", round: round)
                let t0 = CFAbsoluteTimeGetCurrent()
                let reply = await selen.handle(text, from: owner)
                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                ChatTurnTrace.shared.stage("brain.decision.created",
                                           "派活：mission.dag（\(Int(ms))ms）", round: round)
                ChatTurnTrace.shared.stage("mouth.response.generated",
                                           String(reply.text.prefix(60)), round: round)
                return .delegated(
                    brief: reply.text,
                    tool: ToolRun(id: "mission.dag", title: "多步任务",
                                  summary: reply.text.split(separator: "\n").first.map(String.init) ?? "已派活",
                                  isMock: false, ms: ms))
            }
            ChatTurnTrace.shared.stage("brain.intent.detected", "闲聊", round: round)
            return .conversation
        }
        let run = await execute(tool, text: text)
        ChatTurnTrace.shared.stage("brain.intent.detected", "要办：\(run.title)", round: round)
        ChatTurnTrace.shared.stage("brain.memory.recalled", "\(run.title)：\(run.summary)", round: round)
        ChatTurnTrace.shared.stage("brain.decision.created", run.isMock ? "模拟执行（能力未接上）" : "已执行", round: round)
        let line = replyLine(for: run)
        ChatTurnTrace.shared.stage("mouth.response.generated", line, round: round)
        return .handled(reply: line, tool: run)
    }

    // MARK: 工具

    private static func execute(_ id: String, text: String) async -> ToolRun {
        let t0 = CFAbsoluteTimeGetCurrent()
        func wrap(_ title: String, _ summary: String, mock: Bool) -> ToolRun {
            ToolRun(id: id, title: title, summary: summary, isMock: mock,
                    ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000)
        }

        switch id {
        case "kb.ask":
            // KBClient 是 actor（一线程一连接），这里直接 await；失败即当作能力未接上。
            let kb = KBClient()
            do {
                let r = try await kb.ask(text, apps: [], sessions: [])
                let head = r.answer.isEmpty ? "没有找到相关记录" : String(r.answer.prefix(60))
                return wrap("知识库", head, mock: false)
            } catch {
                return wrap("知识库", "连不上知识库服务（:8801）", mock: true)
            }

        case "memory.recall":
            // 记忆在桥那边（chat.db + 记忆库），App 里没有直连只读接口。
            // 这里不编一条记忆，只说明去哪看。
            return wrap("记忆", "跨会话记忆在 Selen 那边，这一层还没接只读接口", mock: true)

        case "files.search":
            let needle = searchPhrase(text)
            let hits = (try? FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: NSHomeDirectory() + "/Documents"),
                includingPropertiesForKeys: [.contentModificationDateKey]))?
                .filter { needle.isEmpty || $0.lastPathComponent.contains(needle) }
                .prefix(3).map(\.lastPathComponent) ?? []
            if hits.isEmpty {
                return wrap("文件", needle.isEmpty ? "~/Documents 里没找到" : "没找到含「\(needle)」的文件", mock: false)
            }
            return wrap("文件", hits.joined(separator: " · "), mock: false)

        case "vision.look":
            return wrap("视觉", "屏幕观察还没接进这条链路", mock: true)
        case "phone.control":
            return wrap("手机", "没有连着的设备（adb 列表为空）", mock: true)
        case "web.search":
            return wrap("网页", "网页检索未接入", mock: true)
        case "music.play":
            return wrap("音乐", "点歌走的是她那边（qqmusicd），这里没有直连", mock: true)
        default:
            return wrap("未知能力", "没有这个工具", mock: true)
        }
    }

    /// 从「帮我找一下上周那份周报」里取出「周报」这种搜索词。
    /// 取最后一段连续的汉字，去掉「帮我/找一下/那份」这类虚词。
    static func searchPhrase(_ text: String) -> String {
        let stop = ["帮我", "找一下", "找找", "那份", "这个", "一下", "那个", "文件", "哪份", "在哪", "里的"]
        var s = text
        for w in stop { s = s.replacingOccurrences(of: w, with: " ") }
        let parts = s.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let cjk = parts.filter { p in p.unicodeScalars.allSatisfy { $0.value >= 0x4E00 && $0.value <= 0x9FFF } }
        return cjk.last.map(String.init) ?? ""
    }

    /// 办完之后她那句话。短、口语、不解释技术细节。
    private static func replyLine(for run: ToolRun) -> String {
        if run.isMock {
            return "这件事我暂时还做不到（\(run.title)这一块没接上），我先记着，等接上了第一个跟你说。"
        }
        if run.summary.contains("没找到") {
            return "我翻了一下，没找到。你再说细一点？"
        }
        return "找到了：\(run.summary)。"
    }
}

// MARK: - 把阶段报给观测台

/// 聊天页与观测台之间那一根线。
///
/// 聊天这层拿不到 `ObservatoryStore`（它是 View 层的 @StateObject），所以走一个
/// 极小的单点：store 启动时装上 sink，agent 每走一步 emit 一次。
/// 没有 store（例如单元测试、命令行探针）时 sink 为空，emit 就是空操作 ——
/// 不允许为了「有事件」在这里自己造一条。
final class ChatTurnTrace: @unchecked Sendable {
    static let shared = ChatTurnTrace()

    private let lock = NSLock()
    private var sink: (@Sendable (String, String, String) -> Void)?
    private var pending: [(type: String, detail: String, round: String)] = []

    /// 聊天页和观测台是两个板块：聊天时观测台的 store 根本没起来（没有 sink）。
    /// 所以攒的那些阶段还得落盘一份，等观测台下次起来再补发 —— 只放在内存里，
    /// 关掉 App 这一轮就没了，用户看到的是「聊了很多，处理链路还是空的」。
    private var spool: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mineside/runtime", isDirectory: true)
            .appendingPathComponent("chat-stages.jsonl")
    }

    func install(_ s: @escaping @Sendable (String, String, String) -> Void) {
        NSLog("[chat-trace] install sink, pending=%d", pending.count)
        lock.lock()
        sink = s
        let backlog = pending
        pending.removeAll()
        let file = spool
        lock.unlock()

        for b in backlog { s(b.type, b.detail, b.round) }
        // 补发上次没观测台时攒下的
        if let text = try? String(contentsOf: file, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                guard let d = line.data(using: .utf8),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: String],
                      let t = o["type"], let detail = o["detail"], let r = o["round"] else { continue }
                s(t, detail, r)
            }
            try? FileManager.default.removeItem(at: file)
        }
    }

    func stage(_ type: String, _ detail: String, round: String = UUID().uuidString) {
        lock.lock()
        if let s = sink {
            lock.unlock()
            NSLog("[chat-trace] live %@", type)
            s(type, detail, round)
            return
        }
        if pending.count >= 200 { pending.removeFirst(pending.count - 200) }
        pending.append((type, detail, round))
        lock.unlock()
        append(type, detail, round)
    }

    private func append(_ type: String, _ detail: String, _ round: String) {
        let url = spool
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        let obj: [String: String] = ["type": type, "detail": detail, "round": round]
        guard let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        var line = d; line.append(0x0A)
        // 写盘失败必须说出来：`try?` 在这里会把「沙盒拒绝写入」伪装成「没有事件」。
        do {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); try h.write(contentsOf: line); try h.close()
            } else {
                try line.write(to: url)
            }
        } catch {
            NSLog("[chat-trace] 写 %@ 失败：%@", url.path, error.localizedDescription)
        }
    }
}
