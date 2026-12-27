import Foundation

// MARK: - 多步任务的抽象（放在 Core 层）
//
// 为什么放在这里而不是 Agent/：SelenCore 只该依赖抽象，不该依赖「谁去拆图」。
// 实现（CoreMissionRunner）在 Agent/ 层，由 Assembly 注入。
// 这样只编 Core 的台子（P8）不用把整套工具执行体拖进来。

/// 一个细胞（DAG 节点）的实测记录。
///
/// 三个时间要分开：`blockedMs` 是等上游（DAG 的真实成本），`waitedMs` 是在池里
/// 排队（资源审查），`seconds` 是它自己干的。合成一个「总耗时」什么都看不出来 ——
/// 卡在等上游和卡在排队是两种完全不同的病。
public struct MissionNode: Sendable, Codable, Identifiable {
    public var id: String
    public var role: String
    public var ok: Bool
    public var seconds: Double
    public var waitedMs: Double
    public var blockedMs: Double
    public var receipts: Int
    public var error: String?
    /// 它依赖谁（画出并行结构用）
    public var deps: [String]

    public init(id: String, role: String = "", ok: Bool, seconds: Double = 0,
                waitedMs: Double = 0, blockedMs: Double = 0, receipts: Int = 0,
                error: String? = nil, deps: [String] = []) {
        self.id = id; self.role = role; self.ok = ok; self.seconds = seconds
        self.waitedMs = waitedMs; self.blockedMs = blockedMs
        self.receipts = receipts; self.error = error; self.deps = deps
    }
}

public struct MissionResult: Sendable {
    public var answer: String
    public var ok: Bool
    public var receipts: [String]
    public var peakParallel: Int
    public var seconds: Double
    public var nodes: Int
    public var failedNodes: [String]
    /// 细胞级明细：观测台画并行时间线和角色统计要用它
    public var nodeDetails: [MissionNode]

    public init(answer: String, ok: Bool, receipts: [String] = [],
                peakParallel: Int = 0, seconds: Double = 0,
                nodes: Int = 0, failedNodes: [String] = [],
                nodeDetails: [MissionNode] = []) {
        self.answer = answer; self.ok = ok; self.receipts = receipts
        self.peakParallel = peakParallel; self.seconds = seconds
        self.nodes = nodes; self.failedNodes = failedNodes
        self.nodeDetails = nodeDetails
    }
}

/// 执行档位。**默认最轻的那一档** —— 简单活派细胞是负优化，实测过：
/// 12 个日志分片，单 agent 49s，蜂巢 349s（planner 拆成两个串行节点，
/// 自己还花掉 185s）。所以升级要「够格才升」，不能默认就上蜂窝。
public enum ExecutionMode: String, Sendable, Codable {
    /// 单 agent 一口气做完。大多数活都在这一档。
    case single
    /// 先出一份 plan（结构化步骤），再顺序执行。任务有多个阶段但不需要并发时用。
    case planned
    /// defer DAG：拆成带依赖的节点，独立的并发派细胞。重任务才有资格。
    case hive
}

/// 任务重量：决定进哪一档。
public struct MissionWeight: Sendable, Codable {
    /// 独立对象个数（文件 / 条目 / 目录），-1 = 未知
    public var objects: Int
    /// 可拆出的独立子任务数（从并列词、动作动词估）
    public var subtasks: Int
    /// 粗估耗时秒（没有历史就按对象数乘）
    public var estimatedSeconds: Double
    /// 判据说明：为什么定这一档（进票、进观测台）
    public var reason: String

    public init(objects: Int = -1, subtasks: Int = 1,
                estimatedSeconds: Double = 0, reason: String = "") {
        self.objects = objects; self.subtasks = subtasks
        self.estimatedSeconds = estimatedSeconds; self.reason = reason
    }

    /// 档位判定。顺序：先看能不能并发（对象够多），再看要不要 plan（阶段多），否则单跑。
    public var mode: ExecutionMode {
        // 蜂窝的门槛要提高：它只在「真的能并行、且量足够大」时才划算。
        // 实测 12 个分片走蜂窝 349s、走单 agent 49s —— 那种规模不该升。
        if objects >= 20 || estimatedSeconds >= 300 { return .hive }
        // 有多个阶段/多对象，但还不够格并发：先出 plan 再顺序做
        if subtasks >= 3 || estimatedSeconds >= 60 || objects >= 3 { return .planned }
        return .single
    }
}

public protocol MissionRunning: Sendable {
    func run(goal: String, ticketID: String) async -> MissionResult
    /// 带档位的执行：实现方按 mode 选单 agent / plan / DAG。
    func run(goal: String, ticketID: String, mode: ExecutionMode,
             weight: MissionWeight) async -> MissionResult
}

public extension MissionRunning {
    /// 只实现两参版本的 runner 自动获得这一层（默认走 hive，保持旧行为）
    func run(goal: String, ticketID: String, mode: ExecutionMode,
             weight: MissionWeight) async -> MissionResult {
        await run(goal: goal, ticketID: ticketID)
    }
}

/// 收工写入器。同样下沉到 Core：SelenCore 只该知道「有地方记收工」，不该知道怎么记。
public protocol PostWorkWriting: Sendable {
    func record(ticketID: String, goal: String, agentID: String, ok: Bool,
                answer: String, receipts: [String], seconds: Double, now: Date) async
}

// MARK: - 任务意图判定

/// 任务重量估算。只用文字特征，不打 IO —— 它在「要不要派活」之前就要给答案。
public enum MissionWeigher {

    /// 从话里数「独立对象」：明确的文件扩展名个数、`N 个文件/份/条`、目录里的列举。
    public static func weigh(_ text: String, objectsHint: Int = -1) -> MissionWeight {
        var objects = objectsHint

        // 「12 个日志文件」「三个包」「5 份文档」
        if let m = text.range(of: #"(\d{1,4})\s*(个|份|条|篇|张|份)"#, options: .regularExpression) {
            let digits = text[m].prefix(while: { $0.isNumber })
            if let n = Int(digits), n > 0, objects < 0 { objects = n }
        }
        // 中文数字
        let cn: [String: Int] = ["两": 2, "二": 2, "三": 3, "四": 4, "五": 5,
                                 "六": 6, "七": 7, "八": 8, "九": 9, "十": 10]
        if objects < 0 {
            for ch in text {
                if let n = cn[String(ch)],
                   text.contains("\(ch)个") || text.contains("\(ch)份") || text.contains("\(ch)条") {
                    objects = n
                    break
                }
            }
        }
        // 列了多个文件名：a.md b.md c.md
        if objects < 0 {
            let hits = text.components(separatedBy: CharacterSet.alphanumerics
                .union(CharacterSet(charactersIn: "._-")).inverted)
                .filter { $0.range(of: #"\.(md|txt|json|csv|log|py|swift|ts|js|html|yaml|yml|pdf|docx|xlsx)$"#,
                                  options: .regularExpression) != nil }
            if hits.count > 1 { objects = Set(hits).count }
        }

        // 子任务数：并列/聚合动词数
        let verbs = ["整理", "汇总", "总结", "提炼", "合并", "归纳", "拆解", "对比",
                     "生成", "梳理", "统计", "校验", "修复", "重构", "迁移", "补全"]
        var subtasks = max(1, verbs.filter { text.contains($0) }.count)
        if text.contains("每个") || text.contains("逐") || text.contains("所有") { subtasks += 2 }
        if text.contains("然后") || text.contains("再") || text.contains("接着") { subtasks += 1 }

        let obj = max(objects, 0)
        // 粗估：一个对象按 6s，规划本身按 15s 起
        let est = Double(obj) * 6.0 + Double(subtasks) * 8.0 + 15.0
        let w = MissionWeight(objects: objects, subtasks: subtasks,
                              estimatedSeconds: est, reason: "")
        var r: [String] = []
        r.append(objects >= 0 ? "对象 \(objects) 个" : "对象数未知")
        r.append("子任务约 \(subtasks) 个")
        if est > 0 { r.append(String(format: "粗估 %.0fs", est)) }
        r.append("→ \(w.mode.rawValue)")
        var out = w
        out.reason = r.joined(separator: " · ")
        return out
    }
}

public enum MissionDetector {

    /// 并列 / 多目标词
    static let parallelWords = [
        "同时", "一起", "分别", "都要", "并且", "然后", "顺便", "各",
        "这三", "那三", "几份", "几件", "多个", "逐个", "挨个",
        // 「先…再…」这种才是任务信号；单字「再」「先」太宽（"再想想""先这样"会被误判）
        "然后再", "接着",
    ]

    /// 聚合类动作：出现即多步（"整理成摘要""合并写进…"）
    static let aggregateVerbs = [
        "整理", "汇总", "总结", "提炼", "合并", "归纳", "拆解", "对比", "生成", "梳理",
    ]

    /// 单动作词：只用来数「有几个动作」，单个不算
    static let actionWords = [
        "读", "写", "改", "删", "查", "找", "分析", "记录", "排", "发", "存", "提取",
        "挑", "选", "摘", "筛", "看", "听", "比较", "标注", "分类",
    ]

    /// 文件引用：带扩展名基本能确定是「要产出/要读文件」的活
    static let fileRefPattern = #"\.(md|txt|json|csv|tsv|py|swift|ts|js|html|yaml|yml|pdf|docx|xlsx|png|wav)\b"#

    /// 保守判据：宁可漏判（退回单动作路径），不要误判（把闲聊当任务）。
    public static func looksLikeMission(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 6 else { return false }

        // ① 显式并列
        if parallelWords.contains(where: { t.contains($0) }) { return true }

        // ② 聚合动作（整理 / 合并 / 提炼…）
        if aggregateVerbs.contains(where: { t.contains($0) }) { return true }

        // ③ 带文件引用 + 至少一个动作 —— "读 a.md 和 b.md，合并写进 merged.md"
        let hasFile = t.range(of: fileRefPattern, options: .regularExpression) != nil
        let actionCount = actionWords.filter { t.contains($0) }.count
        if hasFile && actionCount >= 1 { return true }

        // ④ 三个以上动作词（即使没提文件）—— "读一遍、挑重点、写成摘要"
        if actionCount >= 3 && t.count >= 15 { return true }

        // ⑤ 整体任务句式
        if t.contains("帮我把") || t.contains("帮我做") || t.contains("给我做") {
            return t.count >= 12
        }

        return false
    }
}
