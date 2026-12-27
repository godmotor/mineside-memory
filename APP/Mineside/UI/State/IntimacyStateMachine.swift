import Foundation

// MARK: - 信号（spec §6 的四条判定信号）

/// 亲密度状态机的**输入信号**。四条全部来自 spec §6「判定信号」原文，
/// 多一条都不加 —— 加信号就是加一条能单独把关系推上去的路径，必须有出处。
///
/// 「谁把一句话判成这四条之一」**不在这里**：那需要语义理解，属抽取层（或真 LLM）。
/// 本层收的是**已经判定过的信号**，因此给定 (状态, 信号, 时刻) 输出恒定——
/// 「同输入同输出」是可判定的，不是「跑起来看着对」。
///
/// 与 `StateEvent` 的分工见 `StateBlockUpdater` 的文件头。
enum IntimacySignal: String, Equatable, CaseIterable {

    /// 用户**主动披露**个人信息一次（spec §6「用户主动披露个人信息的次数」）。
    /// 注意是「次数」不是「条数」：一句话里说了三件事，由抽取层决定算几次。
    case disclosure = "disclosure"

    /// 用户对 Selen 的**称呼发生变化**（spec §6「称呼变化」）。
    /// 「变化」= 与上一次记录在案的称呼**不同**；首次记录只是基线，不算变化
    /// （否则任何一次正常的开口都能刷分）。
    case addressChange = "address_change"

    /// 用户**显式行为**（spec §6「用户显式行为（如『让我叫你xx』）」）。
    /// 最强信号：它是用户对关系的一次**明说**，不是从行为里推的。
    case explicitAct = "explicit_act"

    /// 进入**新的一天**且有互动（spec §6「持续对话天数」）。
    /// 由状态机自己按 `now` 与已见日集合判定，**不由调用方传**
    /// ——「持续天数」是可从时间推出来的事实，让调用方传就是把可推导的东西变成两个口径。
    case activeDay = "active_day"

    /// 给 history / 报表用的一行说明。
    var label: String {
        switch self {
        case .disclosure: return "主动披露个人信息"
        case .addressChange: return "称呼变化"
        case .explicitAct: return "显式行为（让我叫你xx）"
        case .activeDay: return "新的互动日"
        }
    }
}

// MARK: - 阈值表（本层唯一的「拍数」处，全部集中在这里）

/// 状态机的全部阈值。**拍出来的数只有这七个**，散在别处就没法一次看完、也没法整表替换。
///
/// ## 信号权重
///
/// | 信号 | 权重 | 凭什么 |
/// |---|---|---|
/// | `disclosure` 主动披露 | +1 / 次 | spec §6 第一条；「次数」本身就是累计量，单位取 1 |
/// | `addressChange` 称呼变化 | +2 / 次 | 称呼是对关系的**显式命名**，比一次信息披露重；但没有「让我叫你xx」重 |
/// | `explicitAct` 显式行为 | +5 / 次 | 用户**明说**关系，最强、且不可从别的信号推出 |
/// | `activeDay` 新的互动日 | +1 / 天 | spec §6「持续对话天数」；第一天不算（见 `registerActiveDay`） |
///
/// ## 升档阈值（累计分下限）
///
/// `stage1 = 4` / `stage2 = 12` / `stage3 = 26`。
/// 读法：4 次披露 → 认识；再 8 次（累计 12）→ 熟稔；再 14 次（累计 26）→ 亲密。
/// 也可以一次「让我叫你xx」（+5）直接进 1 档 —— 显式行为本来就该立刻生效。
/// 档间增量递增（4 → 8 → 14）是刻意的：越往上越难，符合「关系不是线性攒出来的」直觉。
///
/// ## TTL
///
/// `ttlDays = 30`（契约 §10 UNRESOLVED-4 把这个数留给状态机节点定，**这里定、这里说**）。
/// 静默满 30 天降 1 档，每再满 30 天再降 1 档（不连降的相反面：**该连降就连降**，
/// 沉默 90 天的关系不该还停在 2 档）。
/// 降级时累计分回落到**新档的阈值**（`cut(forStage:)`），于是
/// `stage == stage(forScore: score)` 这条不变式在每次 `apply` 之后都成立，
/// 且重新升档要重新攒分（不是「降完当天就弹回去」）。
struct IntimacyThresholds: Equatable {

    /// `disclosure` 每次的权重。
    var disclosure = 1
    /// `addressChange` 每次的权重。
    var addressChange = 2
    /// `explicitAct` 每次的权重。
    var explicitAct = 5
    /// `activeDay` 每天的权重。
    var activeDay = 1

    /// 升到 1 档（认识）的累计分下限。
    var stage1 = 4
    /// 升到 2 档（熟稔）的累计分下限。
    var stage2 = 12
    /// 升到 3 档（亲密）的累计分下限。
    var stage3 = 26

    /// TTL：静默满这么多天降 1 档。**按 86400 秒为一日的整数日数**算，
    /// 不走日历日 —— 时区/夏令时都不该让「静默了几天」这个数漂。
    var ttlDays = 30

    static let `default` = IntimacyThresholds()

    /// 某个信号一次的权重。
    func weight(_ s: IntimacySignal) -> Int {
        switch s {
        case .disclosure: return disclosure
        case .addressChange: return addressChange
        case .explicitAct: return explicitAct
        case .activeDay: return activeDay
        }
    }

    /// 升到 `stage` 所需的累计分下限（0 档恒 0）。
    func cut(forStage stage: Int) -> Int {
        switch stage {
        case 1: return stage1
        case 2: return stage2
        case 3: return stage3
        default: return 0
        }
    }

    /// 累计分对应的档位（**纯查表**，不含 TTL、不含历史）。
    func stage(forScore score: Int) -> Int {
        if score >= stage3 { return 3 }
        if score >= stage2 { return 2 }
        if score >= stage1 { return 1 }
        return 0
    }

    /// 该档分数区间的**上界**（含）。3 档无上界（`Int.max`）。
    ///
    /// 用途只有一个：`reconcile` 把分数夹回档位所在的区间，
    /// 这样「块里说是 2 档、机器算出来是 3 档」时不会在下一轮**立刻**弹到 3 档。
    /// 没有这一夹，`reconcile` 就只是把分歧推迟一轮爆发。
    func upperCut(forStage stage: Int) -> Int {
        stage >= 3 ? Int.max : cut(forStage: stage + 1) - 1
    }
}

// MARK: - 跳变记录

/// 跳变的**原因**。三类分开命名，因为「为什么变」在回放时是三种完全不同的故事：
/// 用户做了什么（upgrade）、时间做了什么（ttl）、还是上一轮块与机器状态对不上（reconcile）。
enum IntimacyTransitionCause: String, Equatable, Codable {
    /// 累计分越过阈值 → 升档。
    case upgrade = "upgrade"
    /// 静默超 TTL → 降档。
    case ttl = "ttl"
    /// 与上一轮状态块对账后修正（落盘恢复 / 换实例 / 外部写入）。
    case reconcile = "reconcile"
}

/// 一次**档位跳变**。spec §6 要求「降级……保留历史记录」——
/// 保留的就是这个：（跳变时刻，从哪档到哪档，为什么）。
///
/// ⚠️ `from`/`to` **恒相邻**（每次只动一档）。跨多档时按次数展开成多条，
/// 于是 `history` 读起来是一条链：每条的 `from` = 上一条的 `to`。
/// 这条不变式写进了验收台（`check-updater.swift` §3），不是注释里的君子协定。
struct IntimacyTransition: Equatable {

    /// 跳变时刻，RFC3339（与状态块 `ts` 同口径）。
    var at: String
    /// 跳变前档位。
    var from: Int
    /// 跳变后档位。
    var to: Int
    /// 为什么变。
    var cause: IntimacyTransitionCause
    /// 机器可读信号名（`disclosure` / `ttl` / `score` / `reconcile`……）。
    var signal: String
    /// 人类可读原因（含当时的计数快照，回放时不用再去猜）。
    var reason: String
    /// 跳变后的累计分。
    var scoreAfter: Int
}

extension IntimacyTransition: Codable {
    enum CodingKeys: String, CodingKey {
        case at, from, to, cause, signal, reason
        case scoreAfter = "score_after"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = try c.decodeIfPresent(String.self, forKey: .at) ?? ""
        from = try c.decodeIfPresent(Int.self, forKey: .from) ?? 0
        to = try c.decodeIfPresent(Int.self, forKey: .to) ?? 0
        cause = try c.decodeIfPresent(IntimacyTransitionCause.self, forKey: .cause) ?? .upgrade
        signal = try c.decodeIfPresent(String.self, forKey: .signal) ?? ""
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        scoreAfter = try c.decodeIfPresent(Int.self, forKey: .scoreAfter) ?? 0
    }

    /// 逐键写，**`null` 不省**（本仓踩过「Codable 省掉 nil 键 → 盘上『量到空』与『没接上』长得一样」）。
    /// 本类型的字段全是非可选，所以这里没有 null 场景；纪律仍照写，免得日后加可选字段时忘掉。
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(at, forKey: .at)
        try c.encode(from, forKey: .from)
        try c.encode(to, forKey: .to)
        try c.encode(cause, forKey: .cause)
        try c.encode(signal, forKey: .signal)
        try c.encode(reason, forKey: .reason)
        try c.encode(scoreAfter, forKey: .scoreAfter)
    }
}

// MARK: - 机器状态（**状态块的字段装不下的那部分**）

/// 状态机的完整内部状态。
///
/// ## 为什么不塞进状态块
///
/// 契约 §3 的白名单是**闭合的 21 键**，`relationship` 里只有
/// `intimacy_stage` / `stage_label` / `nickname`。计数、已见日、TTL 锚点、跳变历史
/// **在白名单里没有位置**，硬塞 = 整块被拒（契约 §1：白名单外的键 → 整块拒绝）。
///
/// 这个分层本身是对的：状态块是**进 prompt 的载荷**（模型要看的东西），
/// 机器状态是**内部账本**（模型不该看）。所以状态机把「块里那几个字段」交给
/// `StateBlockUpdater` 写进块，其余留在自己这儿。
///
/// ## 可序列化
///
/// 手写 `Codable`（不用自动合成：合成会把 nil 键省掉）。落盘通道由接入节点注入
/// ——本文件只依赖 Foundation，不 import `PersistenceStore`，验收台才编得动它。
struct IntimacyMachineState: Equatable {

    /// 当前档位 0~3。
    var stage: Int = 0
    /// 累计分。**唯一**决定"应该"是哪档的量（`IntimacyThresholds.stage(forScore:)`）。
    var score: Int = 0

    /// 累计主动披露次数。
    var disclosures: Int = 0
    /// 累计称呼变化次数。
    var addressChanges: Int = 0
    /// 累计显式行为次数。
    var explicitActs: Int = 0
    /// 累计互动天数（首日算 1，但不给分）。
    var activeDays: Int = 0

    /// 见过的互动日（`yyyy-MM-dd`，固定时区）。**去重集合**，不是计数——
    /// 「同一天聊十轮」只能算一天。
    var seenDays: [String] = []
    /// 用户上一次对 Selen 的称呼（`addressChange` 的基线）。
    var lastAddress: String?

    /// 上一次互动的时刻（epoch 秒）。**TTL 的锚点**：静默多少天全靠它。
    /// 可空：首轮没有「上一次」。
    var lastInteractionAt: Double?

    /// 档位跳变历史（spec §6「保留历史记录」）。
    var history: [IntimacyTransition] = []

    /// `seenDays` 的上限（FIFO 去头）。一天一条，1024 天 ≈ 两年半的每日对话；
    /// 到了这个量级「某天算不算重复」的误差可以忽略，而无限增长是确定会出事的。
    static let seenDaysLimit = 1024
}

extension IntimacyMachineState: Codable {
    enum CodingKeys: String, CodingKey {
        case stage, score, disclosures, history
        case addressChanges = "address_changes"
        case explicitActs = "explicit_acts"
        case activeDays = "active_days"
        case seenDays = "seen_days"
        case lastAddress = "last_address"
        case lastInteractionAt = "last_interaction_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stage = try c.decodeIfPresent(Int.self, forKey: .stage) ?? 0
        score = try c.decodeIfPresent(Int.self, forKey: .score) ?? 0
        disclosures = try c.decodeIfPresent(Int.self, forKey: .disclosures) ?? 0
        addressChanges = try c.decodeIfPresent(Int.self, forKey: .addressChanges) ?? 0
        explicitActs = try c.decodeIfPresent(Int.self, forKey: .explicitActs) ?? 0
        activeDays = try c.decodeIfPresent(Int.self, forKey: .activeDays) ?? 0
        seenDays = try c.decodeIfPresent([String].self, forKey: .seenDays) ?? []
        lastAddress = try c.decodeIfPresent(String.self, forKey: .lastAddress)
        lastInteractionAt = try c.decodeIfPresent(Double.self, forKey: .lastInteractionAt)
        history = try c.decodeIfPresent([IntimacyTransition].self, forKey: .history) ?? []
    }

    /// 逐键写，**两个可选字段显式写 `null`**（不用 `encodeIfPresent`）。
    /// 读盘的人要能分清「这轮真的没有上一次互动」与「这个键没写进来」。
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(stage, forKey: .stage)
        try c.encode(score, forKey: .score)
        try c.encode(disclosures, forKey: .disclosures)
        try c.encode(addressChanges, forKey: .addressChanges)
        try c.encode(explicitActs, forKey: .explicitActs)
        try c.encode(activeDays, forKey: .activeDays)
        try c.encode(seenDays, forKey: .seenDays)
        try c.encode(lastAddress, forKey: .lastAddress)
        try c.encode(lastInteractionAt, forKey: .lastInteractionAt)
        try c.encode(history, forKey: .history)
    }
}

// MARK: - 状态机

/// 亲密度状态机 0~3（陌生人 / 认识 / 熟稔 / 亲密）。
///
/// **只产出状态块字段**（`relationship.intimacy_stage` + `stage_label` + `nickname`）。
/// 它不碰 prompt 骨架、不碰任何文本——spec §6 的要求是「同一骨架可切换档位」，
/// 骨架里掺进亲密度文案就做不到这件事了。本层的验收台有一条**读骨架源码**的断言钉住它
/// （`check-updater.swift` §7，反向自检里用一份含亲密度文案的假骨架证明它能红）。
///
/// ## 不变式（每次 `apply` / `reconcile` 之后都成立，验收台逐轮断言）
///
/// 1. `stage == thresholds.stage(forScore: score)`；
/// 2. `score >= thresholds.cut(forStage: stage)`；
/// 3. `history` 相邻跳变链：`history[i].to == history[i+1].from` 且 `abs(from-to) == 1`；
/// 4. `stage ∈ 0...3`。
struct IntimacyStateMachine {

    /// 阈值表（整表可替换，供标定）。
    var thresholds: IntimacyThresholds
    /// 内部账本。`private(set)`：外部只能通过 `apply` / `reconcile` / `restore` 改。
    private(set) var state: IntimacyMachineState

    /// 「一天」按哪个时区切。默认与 `MemoryStore.isoDate` 同口径（`Asia/Shanghai`），
    /// 而不是 `TimeZone.current` —— 验收结果不该随跑台的机器时区变。
    let timeZone: TimeZone
    private let calendar: Calendar

    init(thresholds: IntimacyThresholds = .default,
         state: IntimacyMachineState = IntimacyMachineState(),
         timeZone: TimeZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)!) {
        self.thresholds = thresholds
        self.state = state
        self.timeZone = timeZone
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        cal.locale = Locale(identifier: "en_US_POSIX")
        self.calendar = cal
    }

    /// 当前档位对应的契约文案（`stageMap` 查表，**不在这里自造词**）。
    var stageLabel: String { StateBlockContract.label(forStage: state.stage) ?? "陌生人" }

    /// `yyyy-MM-dd`（固定时区）。手算 `DateComponents` 而不用 `DateFormatter`：
    /// 少一个随 locale 变的东西，且「一天」的切法一眼可见。
    static func dayKey(_ date: Date, _ calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    // MARK: 与上一轮状态块对账

    /// 用**上一轮状态块的档位**校准机器状态。
    ///
    /// 为什么需要这一步：机器状态与状态块是两份数据，可能不同步——
    /// 落盘恢复、换实例、外部（接入节点）写了块而机器没跟着跑，都会造成分歧。
    /// 分歧时不猜：**以块里的 `intimacy_stage` 为准**（它是模型真看到过的那个值），
    /// 机器把差的那几档补成 `reconcile` 跳变写进历史，于是「为什么历史里有一条不是用户造成的跳变」
    /// 在数据里有答案。
    ///
    /// ## 分数怎么动（这条比档位怎么动更容易写错）
    ///
    /// 对齐完成后，分数必须落回 `[cut(stage), upperCut(stage)]` **这个区间之内**：
    ///
    /// - 机器低于块 → 把分**抬**到该档阈值（块说到了 2 档，分就不该还停在 1 档线下）；
    /// - 机器高于块 → 把分**压**回该档上界（不压的话，下一轮一有信号就立刻弹回 3 档 ——
    ///   那 `reconcile` 就只是把分歧推迟一轮爆发，没解决）；
    /// - 抬完之后**恒不触发升档**：对齐后的分最多等于 `upperCut`，
    ///   而 `stage(forScore: upperCut)` 恰好就是 `blockStage`。
    ///   所以对齐期间不会冒出 `.upgrade` 跳变 —— 上面几个 `while` 里也不再需要 `cap` 参数。
    ///
    /// ⚠️ 分数被压**不等于**「用户攒的分被扣了」这条语义有问题：分是**机器账本里的量**，
    /// 而块是模型真看到过的事实。两份不一致时以块为准，分的差记进 `reason` 里给人看。
    @discardableResult
    mutating func reconcile(withStage blockStage: Int, at ts: String) -> [IntimacyTransition] {
        guard StateBlockContract.label(forStage: blockStage) != nil else { return [] }
        let wasScore = state.score
        var out: [IntimacyTransition] = []

        while state.stage < blockStage {
            let from = state.stage
            state.stage += 1
            out.append(IntimacyTransition(
                at: ts, from: from, to: state.stage, cause: .reconcile, signal: "reconcile",
                reason: "上一轮状态块写的是 \(blockStage) 档而机器记的是 \(from) 档 → 按块补齐",
                scoreAfter: state.score))
        }
        while state.stage > blockStage {
            let from = state.stage
            state.stage -= 1
            out.append(IntimacyTransition(
                at: ts, from: from, to: state.stage, cause: .reconcile, signal: "reconcile",
                reason: "上一轮状态块写的是 \(blockStage) 档而机器记的是 \(from) 档 → 按块降档",
                scoreAfter: state.score))
        }

        // 分数夹回该档区间（见上文）。夹完把新的分补进最后一条 history 的 scoreAfter，
        // 免得 history 里的 `score_after` 与 `state.score` 对不上（回放时会被当成两件事）。
        state.score = min(max(state.score, thresholds.cut(forStage: state.stage)),
                          thresholds.upperCut(forStage: state.stage))
        if var last = out.last {
            last.reason += "（分 \(wasScore) → \(state.score)，夹在 \(state.stage) 档区间内）"
            last.scoreAfter = state.score
            out[out.count - 1] = last
        }
        record(out)
        return out
    }

    // MARK: 一轮推进

    /// 推进一轮：TTL 降级 → 登记新互动日 → 信号加权 → 按分升档 → 记锚点。
    ///
    /// 顺序是**有意**的，不能换：
    /// 1. TTL 先算，用的是**上一轮**的锚点（此刻还没被本轮覆盖）；
    /// 2. 登记互动日排在 TTL 之后 —— 降完档当天就重新起算，不会把「今天这一轮」误当成沉默；
    /// 3. 升档排在加权之后，且**只升不降**（降档只有 TTL 与 reconcile 两条路，
    ///    否则「分掉下来了要不要降档」会变成第三条没人管的路径）。
    ///
    /// - Returns: 本轮产生的**档位跳变**（可能为空，也可能多条：跨档时按次展开）。
    ///   非档位的信号只改分数与计数，**不进 history** —— "跳变历史"里的每一条都是一次档位变化。
    @discardableResult
    mutating func apply(signals: [IntimacySignal], now: Date, ts: String) -> [IntimacyTransition] {
        var out: [IntimacyTransition] = []
        out += applyTTL(now: now, ts: ts)

        var all = signals
        if registerActiveDay(now) { all.append(.activeDay) }

        for s in all {
            state.score += thresholds.weight(s)
            switch s {
            case .disclosure: state.disclosures += 1
            case .addressChange: state.addressChanges += 1
            case .explicitAct: state.explicitActs += 1
            case .activeDay: break          // 计分已在上行完成；没有单独的计数器
            }
        }

        out += applyUpgrade(ts: ts)
        state.lastInteractionAt = now.timeIntervalSince1970
        record(out)
        return out
    }

    /// 把本轮的跳变**写进 `history`**（spec §6「保留历史记录」的落点）。
    ///
    /// 单独一个函数是刻意的：`apply` / `reconcile` / `restore` 三条路径都要记历史，
    /// 而「忘记记」是一个**不会报错**的错 —— 档位照跳、块照样渲染得出来，
    /// 只有回头查「关系是什么时候变的」时才发现历史是空的。
    /// 所以它只有一个落点，三条路径都必须经过它（验收台 §3 断言历史条数与内容）。
    private mutating func record(_ transitions: [IntimacyTransition]) {
        guard !transitions.isEmpty else { return }
        state.history.append(contentsOf: transitions)
    }

    /// 用落盘的机器状态覆盖（供 `StateBlockUpdater(restore:)` 用）。
    ///
    /// 会**守住不变式**：`stage` 与 `score` 不自洽时把分补到该档阈值
    /// （盘上的数据可能是旧版本写的，或被人手改过）。
    /// `stage == stage(forScore: score)` 这条**不在这里强加** —— 块里写的档可能比机器算的高，
    /// 而「块里写的」是模型真看到过的值，该由 `reconcile` 去对齐（它会把差异记进历史）。
    ///
    /// `mutating` 且必须定义在这里而不是别处的 extension 里：`state` 是 `private(set)`，
    /// extension 拿不到 setter（Swift 的 `private` 是**文件**作用域，跨文件 extension 写不了）。
    mutating func restore(_ state: IntimacyMachineState) {
        var s = state
        s.stage = max(0, min(3, s.stage))
        s.score = max(0, s.score)
        s.score = max(s.score, thresholds.cut(forStage: s.stage))
        self.state = s
    }

    /// 记下这一轮的称呼，并告诉调用方这是不是一次**变化**。
    ///
    /// 首次记录只是基线（返回 `false`）：否则「用户开口叫了声『你』」就能刷一次称呼变化分。
    mutating func noteAddress(_ address: String) -> Bool {
        let a = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty else { return false }
        defer { state.lastAddress = a }
        guard let prev = state.lastAddress else { return false }
        return prev != a
    }

    // MARK: 内部

    /// 静默满 TTL 窗口 → 降档。**该连降就连降**：`静默天数 / ttlDays` 是几个窗口就降几档。
    ///
    /// 降档时累计分回落到新档阈值，于是「重新升档要重新攒分」，
    /// 而 `stage == stage(forScore: score)` 仍然成立（不会出现「分还很高、下轮一有信号就弹回去」）。
    private mutating func applyTTL(now: Date, ts: String) -> [IntimacyTransition] {
        guard let last = state.lastInteractionAt, state.stage > 0 else { return [] }
        let silentDays = Int(floor((now.timeIntervalSince1970 - last) / 86400.0))
        guard silentDays >= thresholds.ttlDays else { return [] }

        let windows = silentDays / thresholds.ttlDays
        let steps = min(state.stage, windows)
        var out: [IntimacyTransition] = []
        for _ in 0..<steps {
            let from = state.stage
            state.stage -= 1
            state.score = thresholds.cut(forStage: state.stage)
            out.append(IntimacyTransition(
                at: ts, from: from, to: state.stage, cause: .ttl, signal: "ttl",
                reason: "静默 \(silentDays) 天 ≥ TTL \(thresholds.ttlDays) 天 ×\(windows) → 降一档（分回落到该档阈值 \(state.score)）",
                scoreAfter: state.score))
        }
        return out
    }

    /// 进入新的一天？是则登记并返回 `true`（首日返回 `false`，见下）。
    ///
    /// 首日**不给分**：`activeDay` 的语义是「持续对话天数」，「持续」从第二天才算。
    /// 于是分数里的日活贡献恒等于 `activeDays - 1`。
    private mutating func registerActiveDay(_ now: Date) -> Bool {
        let key = Self.dayKey(now, calendar)
        if state.seenDays.contains(key) { return false }
        let isFirstEverDay = state.lastInteractionAt == nil
        state.seenDays.append(key)
        if state.seenDays.count > IntimacyMachineState.seenDaysLimit {
            state.seenDays.removeFirst(state.seenDays.count - IntimacyMachineState.seenDaysLimit)
        }
        state.activeDays += 1
        return !isFirstEverDay
    }

    /// 累计分越过阈值 → 升档（可能一次跨多档，逐档展开成多条 history）。
    private mutating func applyUpgrade(ts: String) -> [IntimacyTransition] {
        var out: [IntimacyTransition] = []
        let target = thresholds.stage(forScore: state.score)
        while state.stage < target {
            let from = state.stage
            state.stage += 1
            out.append(IntimacyTransition(
                at: ts, from: from, to: state.stage, cause: .upgrade, signal: "score",
                reason: "累计分 \(state.score) ≥ \(state.stage) 档阈值 \(thresholds.cut(forStage: state.stage))"
                    + "（披露 \(state.disclosures) / 称呼 \(state.addressChanges) / 显式 \(state.explicitActs) / 互动日 \(state.activeDays)）",
                scoreAfter: state.score))
        }
        return out
    }
}
