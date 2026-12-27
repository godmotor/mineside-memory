import Foundation

// MARK: - 前缀 hash 口径（spec §9 第 2 条 / 本节点核心验收）

/// `system 骨架 + 会话历史` 的**稳定字符串 hash**。
///
/// ## 口径（写死在这里，别处不许另立一份）
///
/// ```
/// FNV-1a 64 位，逐 **UTF-8 字节**：
///   hash = 0xcbf29ce484222325
///   for b in utf8(text): hash = (hash XOR b) &* 0x100000001b3
/// 输出：16 位小写十六进制（%016llx）
/// ```
///
/// 为什么不用 `String.hashValue` / `Hasher`：Swift 的 `Hasher` **每个进程一个随机种子**，
/// 同一个串在两个进程里 hash 不同（本仓踩过：`makeFid` 的 fid 跨进程不稳定）。
/// 「前缀 hash 不变」这条判据必须能跨进程、跨机器复现，所以自己写一个确定的。
///
/// 不用 `CryptoKit.SHA256`：本文件要能和渲染层/状态层一样**只依赖 Foundation**
/// （验收台裸 `swiftc` 直编、不链任何 iOS-only 库），而 CryptoKit 在 macOS 上可用、
/// 引入它为了一条「只是要看变没变」的判据不值当。FNV-1a 对「同输入同输出、不同输入几乎必不同」
/// 这个用途足够，口径可复现且零依赖。
///
/// ⚠️ 这是**变量不是密码学**用途：它判的是「前缀有没有被动过」，不是防篡改。
enum StateBlockPrefixHash {

    /// FNV-1a 64 位偏移基准。
    static let offsetBasis: UInt64 = 0xcbf2_9ce4_8422_2325
    /// FNV-1a 64 位素数。
    static let prime: UInt64 = 0x0000_0100_0000_01B3

    /// 求 hash 的十六进制串（16 位小写）。
    static func of(_ text: String) -> String {
        var h = offsetBasis
        for b in text.utf8 {
            h ^= UInt64(b)
            h = h &* prime
        }
        return String(format: "%016llx", h)
    }

    /// 前缀是否与给定 hash 一致（判据里读起来更直白）。
    static func matches(_ text: String, _ hex: String) -> Bool { of(text) == hex }
}

// MARK: - 本轮事件（**接入层判定，本层只收结果**）

/// 一轮里**已经判定过**的事件字段。
///
/// ## 为什么要有这个类型（§9-4 的断点就在它不存在）
///
/// `TurnEvent` 有 15 个字段，但 `StateBlockSession.renderTurn` 曾经只写四个
/// （`now` / `userText` / `assistantChars` / `retrieval`），于是 App 路径上
/// `disclosure` / `address_change` / `explicit_act` 三条信号**没有任何写入者** ——
/// 亲密度只能靠状态机自己按 `now` 推的 `activeDay` 每天 +1 慢慢涨。
///
/// 修法不是让 session 自己从文本猜意图（那会把语义判定塞进一层声明「我不做判定」的实现里），
/// 而是把**判定结果**做成一个显式的入参：谁判的（接入层 / 记忆层）就在这里交进来，
/// 状态块栈只管把它写进 `TurnEvent`。判定与接线因此各有各的落点。
struct StateBlockTurnSignals: Equatable {

    /// 本轮判定出来的亲密度信号（`IntimacySignal`，**已判定**，见其头注）。
    var intimacySignals: [IntimacySignal] = []
    /// 用户这一轮对 Selen 的称呼（**不是**昵称）。用于判「称呼变化」。
    var address: String? = nil
    /// 显式行为「让我叫你xx」抽出来的称呼。非空 = 一次显式行为 → 同时写 `nickname`。
    var nickname: String? = nil

    /// 「本轮什么都没发生」。**这是默认值**：不显式传事件时，行为与接入前逐字节一致。
    static let none = StateBlockTurnSignals()
}

// MARK: - 事件抽取（确定性文本规则；不调模型、不随轮次漂）

/// 把一句用户输入判成 spec §6 的四条信号里**能从文本确定性判定**的那几条。
///
/// ## 为什么这一层必须只依赖 Foundation
///
/// 它跟着 `StateBlockIntegration.swift` 一起被三个验收台用裸 `swiftc` 直编
/// （`check-integration` / `check-feedback` / `acceptance`）。引一个 iOS-only 依赖，
/// 三台当场以 `cannot find 'X' in scope` 变红。
///
/// ## 它判哪几条，不判哪一条
///
/// | 信号 | 谁判 | 凭什么 |
/// |---|---|---|
/// | `explicitAct` | **本层**：`让我叫你xx` 一类的显式句式 | 是**字面**句式，规则可写死、可复现 |
/// | `addressChange` | **本层**：本轮文本里对 Selen 的称呼 | 同上；「变没变」由状态机的 `noteAddress` 判 |
/// | `disclosure` | **调用方**（记忆层），本层只收 `userDisclosures` 计数 | 「主动披露个人信息」= 抽出了一条**关于用户本人**的事实，那要闭集抽取器，属记忆层 |
/// | `activeDay` | **状态机自己**（按 `now` 推） | 可从时间推出的事实，让调用方传就是两套口径 |
///
/// `disclosure` 那行是刻意的分工：闭集抽取器在 `Services/Memory`（拖进 SQLite 一整条链），
/// 本层编不动它，也不该编 —— 所以本层收**计数**，调用方收**判定**。
enum StateBlockEventExtractor {

    /// 显式行为（spec §6「用户显式行为（如『让我叫你xx』）」）的句式标记。
    ///
    /// ## 为什么全是「改称呼的**意图**」形态，没有光秃秃的「叫你」/「喊你」
    ///
    /// 光凭「叫你」「喊你」这两个词判显式行为会**大量误报**，而每误报一次就是白送 +5 分
    /// （一档阈值才 4）—— 关系会被几句家常话推上去。实测反例（本台 §6 钉着）：
    ///
    /// | 句子 | 光秃秃的标记会抽出 | 真相 |
    /// |---|---|---|
    /// | 我喊你半天你都不应 | 「半天你都不应」 | 抱怨，不是命名关系 |
    /// | 我叫你一声你敢答应吗 | 「一声你敢答应吗」 | 反问句 |
    /// | 我叫你过来一下 | 「过来一下」 | 使唤，不是称呼 |
    ///
    /// spec §6 举的例子是「**让我**叫你xx」—— 关键在那两个字：用户是在**表达改称呼的意图**，
    /// 不是恰好在句子里用了「叫你」这个词。所以标记只收**意图形态**（让我… / 以后… / 我想…），
    /// 加上后面 `looksLikeName` 那道候选质量闸。
    ///
    /// **按长度降序试**：先长的先匹配，免得「以后叫你」把「以后让我叫你」的尾巴截错。
    private static let explicitActMarkers = [
        "以后让我叫你", "以后让我喊你", "以后就叫你", "以后就喊你",
        "以后叫你", "以后喊你",
        "让我叫你", "让我喊你",
        "我想叫你", "我想喊你",
    ]

    /// 称呼候选里**不可能出现在名字里**的字（代词 / 虚词 / 助动词）。
    ///
    /// 这是第二道闸：标记命中之后，抽出来的那一截还得像个名字。上面三个误报反例
    /// 全都栽在这里（「半天你**都**不**应**」含「你」「都」「不」）。
    /// 宁可漏（用户真起了个含「你」的名字 —— 那种情况用户会用显式句式再说明一次）
    /// 也不可误报：误报是**白送分**，会静默把关系推高，而漏一次只是这一轮不涨。
    private static let nonNameChars = Set("你我他她它们吗呢吧啊呀哦喔嘛的了着过都也不没是很太真还就又再")

    /// 用户对 Selen 的**本名**写法。命中即认为本轮称呼是「Selen」。
    /// 三种写法**归一成同一个串**，否则「Selen」与「塞伦」会被 `noteAddress` 判成一次「变化」，
    /// 同一件事产出一条假跳变。
    private static let selenNames = ["Selen", "selen", "SELEN", "塞伦"]

    /// 称呼候选的终止符（出现即截断）。
    private static let nicknameStops = Set("。！？!?，,、；;：:…~～ \n\r\t（）()「」『』“”\"'*#@/|\\<>[]{}")

    /// 称呼候选尾部的语气词 / 征询语（剥掉之后才是名字）。
    private static let nicknameSuffixes = [
        "好不好", "可以吗", "行不行", "好吗", "行吗", "可以么",
        "吧", "啊", "呀", "哦", "喔", "嘛", "哈", "了",
    ]

    /// 从一轮用户输入抽出事件字段。
    ///
    /// - Parameters:
    ///   - userText: 本轮用户输入原文（内部先过 `sanitizeUserText`）。
    ///   - userDisclosures: 记忆层判出的「本轮主动披露个人信息次数」（生产路径由
    ///     `MemoryContext.userDisclosureCount` 给，见那里的说明）。
    static func extract(from userText: String, userDisclosures: Int = 0) -> StateBlockTurnSignals {
        var out = StateBlockTurnSignals()
        let text = StateBlockRenderer.sanitizeUserText(userText)

        for _ in 0..<max(0, userDisclosures) { out.intimacySignals.append(.disclosure) }

        // 显式行为最强，命中即定型：它同时是一次称呼变化（用户给 Selen 起了新名字）。
        if let nick = nickname(in: text) {
            out.nickname = nick
            out.address = nick
            out.intimacySignals.append(.explicitAct)
            return out
        }
        if let addr = address(in: text) { out.address = addr }
        return out
    }

    /// 抽出「让我叫你xx」里的 `xx`。抽不到返回 `nil`（= 本轮没有显式行为）。
    ///
    /// 找不到名字就**不算一次显式行为**：`让我叫你` 后面没跟东西只是半句话，
    /// 给它记一次 +5 就是把「用户还没说完」当成「用户命名了关系」。
    static func nickname(in text: String) -> String? {
        for marker in explicitActMarkers.sorted(by: { $0.count > $1.count }) {
            // 取**最后一次**出现：一句话里可能先提别的称呼再提对 Selen 的
            // （「他叫我小王，你让我叫你阿晚」）——取第一次会抽错人。
            guard let r = text.range(of: marker, options: .backwards) else { continue }
            if let n = head(String(text[r.upperBound...])) { return n }
        }
        return nil
    }

    /// 本轮文本里对 Selen 的称呼（归一后的串）。没有明确称呼 → `nil`（不声称变化）。
    static func address(in text: String) -> String? {
        for n in selenNames where text.contains(n) { return "Selen" }
        return nil
    }

    /// `让我叫你` 之后那一截 → 称呼候选（截到终止符 / 剥掉尾部语气词 / 过「像个名字」闸）。
    private static func head(_ tail: String) -> String? {
        var out = ""
        for ch in tail {
            if nicknameStops.contains(ch) { break }
            out.append(ch)
            // 积累上限取契约的 `nickname` 上界（16）：再长也不可能是名字，早停省得扫全句。
            if out.count > Self.nicknameMaxLength { break }
        }
        for suf in nicknameSuffixes where out.count > suf.count && out.hasSuffix(suf) {
            out.removeLast(suf.count)
            break
        }
        let name = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard looksLikeName(name) else { return nil }
        // 交给更新器的 `sanitizeNickname` 再清洗一道（≤16 字符、禁方括号/空白）：
        // 两条入口各自校验一半就会长出「看着有效、回读不认」的串（本仓踩过）。
        return StateBlockUpdater.sanitizeNickname(name)
    }

    /// 契约 §2.3 的 `nickname` 上界。**与 `sanitizeNickname` 同口径**（那边写死 16）。
    static let nicknameMaxLength = 16

    /// 「像个名字」的长度上界。比契约的 16 更严，是刻意的：抽取层只认**看着像名字**的候选，
    /// 契约的上界只管「能不能进块」。中文昵称通常 1~4 字，外文名 + 后缀也很少过 8。
    /// 这一条只为**拒绝**服务（拒绝 = 本轮不算显式行为），方向是「宁可漏不可误报」。
    static let plausibleNameMaxLength = 8

    /// 候选「像个名字」吗？—— 第二道闸，挡住「让你」「喊你」那些**非命名**用法。
    ///
    /// 判法：① 非空；② 不含代词/虚词（`nonNameChars`）；③ 不长于 `plausibleNameMaxLength`。
    /// 三条都**只用来拒绝**（拒绝 = 这一轮不算显式行为），所以是「宁可漏不可误报」的方向：
    /// 误报是**白送 +5 分**（一档阈值才 4），会静默把关系推高；漏一次只是这一轮不涨分。
    static func looksLikeName(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= plausibleNameMaxLength else { return false }
        return !s.contains { nonNameChars.contains($0) }
    }
}

// MARK: - 每会话一次的状态块注入

/// 一次注入的产物。
struct StateBlockInjection: Equatable {
    /// 可直接拼进 prompt 的串（`[STATE_BLOCK]…[/STATE_BLOCK]`）。
    /// **nil = 本轮不注入**（开关关、或渲染到连默认块都放不下）。调用方据此把 prompt 交回
    /// 「没状态块」的形态，而不是塞一个空串进去 —— 空串会在 prompt 里留下一个孤立的换行。
    var text: String?
    /// 本轮对应的块（回读用；不注入时仍是上一版有效块或默认块）。
    var block: StateBlock?
    /// 是否走了回退链（渲染失败 → 上一版 / 默认）。
    var degraded: Bool = false
    /// 本轮告警（同一条也已推给 alerter）。
    var alerts: [String] = []
    /// 本轮 token 数（契约 §7 口径，含包裹标记）。
    var tokens: Int = 0
}

/// 一个会话（= 一个 `ChatViewModel`）的状态块注入器。
///
/// ## 状态挂哪
///
/// 挂在**实例**上（`updater` / `renderState`），**不用全局量**——本仓踩过
/// 「全局『本轮』槽会被并行流串味」：流没结束时用户又发一条，两条并行，全局槽互相覆盖。
/// 由 `ChatViewModel` 按会话持有，生命周期与会话一致。
///
/// ## 每轮渲染一次，失败不中断对话（spec §5 / §8.3）
///
/// `renderTurn` **永不抛**：更新器抛（本层自检发现非法块）→ 回退**上一版有效块**；
/// 渲染层抛（预算/取值）→ 走它自己的回退链（上一版有效块 → 连续 3 次失败重置默认 + 告警）。
/// 两条路径都不把异常交给调用方，最坏情况是「这一轮不注入状态块」，对话照走。
final class StateBlockSession {

    private let updater: StateBlockUpdater
    private let renderState: StateBlockRenderState
    private let alerter: StateBlockAlerter
    private let lock = NSLock()

    init(thresholds: IntimacyThresholds = .default,
         timeZone: TimeZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)!,
         budget: Int = StateBlockBudget.defaultBudget,
         alerter: StateBlockAlerter = StateBlockStderrAlerter.shared) {
        self.updater = StateBlockUpdater(thresholds: thresholds, timeZone: timeZone)
        self.renderState = StateBlockRenderState(budget: budget, alerter: alerter)
        self.alerter = alerter
    }

    /// 上一版有效块（没有则 nil）。
    var lastBlock: StateBlock? { updater.currentBlock }

    /// 本会话状态机的**只读**账本视图（档位 / 计数 / 跳变历史 / TTL 锚点）。
    ///
    /// 只给埋点与验收台读 —— **不提供写入口**：写只有 `apply` / `reconcile` / `restore`
    /// 三条路（都在更新器里），从会话外面直接改状态就是给同一份数据长出第二个写者。
    /// 「TTL 降级后跳变历史保留」这条判据要能读到 `history`，否则只能退化成
    /// 「看块里的档位掉没掉」——而「历史有没有被清空」正是 spec §6 点名要求的那半句。
    var machineState: IntimacyMachineState { updater.machine.state }

    /// 推进一轮并渲染出可注入的串。
    ///
    /// - Parameters:
    ///   - userText: 本轮用户输入（只用来抽话题；清洗在更新器里做）。
    ///   - assistantChars: **上一轮**助手回复的字符数（喂 `energy`；本轮回复还没有）。
    ///   - memoryRefs: 本轮检索命中的**正式记忆** fid（`memory_refs` 每轮必更）。
    ///   - now: 本轮时刻。
    ///   - signals: 本轮**已判定**的事件字段（见 `StateBlockTurnSignals`）。默认 `.none`
    ///     —— 不传时行为与接入前逐字节一致。调用方传的 `signals.address` / `signals.nickname`
    ///     优先于本层从 `userText` 确定性抽出来的那份（判定归属在调用方时以调用方为准）。
    func renderTurn(userText: String, assistantChars: Int, memoryRefs: [String],
                    now: Date = Date(),
                    signals called: StateBlockTurnSignals = .none) -> StateBlockInjection {
        lock.lock(); defer { lock.unlock() }

        // 本层自抽的那几条（显式句式 / 称呼），与调用方判定**合并**：
        //   ① 调用方给的信号与称呼直接采信（它看得见记忆层，本层看不见）；
        //   ② 本层抽到的 `explicitAct` / `address` 顶上去 —— 调用方没判的，本层补上。
        // 合并而不是二选一：`nickname` 与 `address` 是**不同的事实**（前者是显式命名，
        // 后者是本节用户怎么叫的），只留一边会丢掉另一边。
        var auto = StateBlockEventExtractor.extract(
            from: userText,
            userDisclosures: called.intimacySignals.filter { $0 == .disclosure }.count)

        var event = TurnEvent()
        event.now = now
        event.userText = userText
        event.assistantChars = assistantChars
        event.retrieval = memoryRefs.map { RetrievedItem(id: $0, source: .memory) }

        // 显式行为：调用方给了昵称就直接用（它那条路上可能拿到本层抽不出的形态）。
        if let n = called.nickname {
            auto.nickname = n
            if !auto.intimacySignals.contains(.explicitAct) { auto.intimacySignals.append(.explicitAct) }
        }
        if let a = called.address { auto.address = a }

        event.nickname = auto.nickname
        event.address = auto.address
        event.intimacySignals = auto.intimacySignals

        do {
            let block = try updater.step(event)
            noteInjection(for: block)
            return finish(renderState.render(block))
        } catch {
            // 更新器自检认为产出的块非法（那只能是本层的 bug）。**不把异常交给调用方**：
            // 回退上一版有效块 —— 用户攒的关系不该因为一次内部自检失败而消失。
            let fallback = updater.currentBlock ?? StateBlock.makeDefault(ts: StateBlockRenderer.nowRfc3339(now))
            // 回退块也是真注入 prompt 的那一块，所以**同样记账**（spec §7「注入即记账」
            // 判的是「这一轮喂进去的 trace」，不是「这一轮更新成功了没有」）。
            noteInjection(for: fallback)
            var out = finish(renderState.render(fallback))
            out.degraded = true
            out.alerts.insert("状态块更新失败，已回退上一版：\(error)", at: 0)
            alerter.alert(out.alerts[0])
            return out
        }
    }

    /// 注入记账（spec §7「注入即记账」）：把这一轮真喂进去的组件 ID 记一次「被喂过」。
    ///
    /// ## 为什么记的是 `block.trace`，而不是渲染后串里的 trace
    ///
    /// 下游 `attributeFeedback(signal:)` 读的是 `updater.currentBlock.trace`，所以记账
    /// 必须用**同一个来源**才能对齐账 —— 两处各记一份迟早会漂（本仓踩过「两个口径给出两个答案」）。
    /// 渲染层的预算裁剪会动 trace，但那只影响**串里的文本**，不动 `updater.currentBlock`
    /// （裁剪是纯函数，`renderState.render` 不改更新器状态），所以「账记什么」与
    /// 「反馈对什么」在更新器这一层是同一份数据。
    ///
    /// ## 为什么先 `kinds` 再记
    ///
    /// `ComponentScoreChange.kind` 的口径是「从**它当初被 trace 进来时的来源**判定，不猜前缀」
    /// （`TraceLedger` 头注）。这里就是「当初」——块里 `memory_refs` 是 `.memory`、
    /// `rules` 是 `.rule`，把这份来源表交下去，账本才不必退化成按 `rule-` 前缀猜。
    private func noteInjection(for block: StateBlock) {
        var kinds: [String: RetrievedItem.Source] = [:]
        for id in block.memoryRefs { kinds[id] = .memory }
        for id in block.rules { kinds[id] = .rule }
        updater.ledger.noteInjection(traceIds: block.trace, kinds: kinds)
    }

    private func finish(_ result: StateBlockRenderResult) -> StateBlockInjection {
        StateBlockInjection(
            // 空串 = 渲染层「连默认块都放不下」的兜底（它自己也不抛）。映射成 nil（不注入），
            // 否则会在 prompt 里留下一个孤立的换行。
            text: result.text.isEmpty ? nil : result.text,
            block: result.block,
            degraded: result.degraded,
            alerts: result.alerts,
            tokens: result.tokens)
    }

    /// 供埋点/调试：反馈归因（👍/👎 → 组件 ID 的加减分）。
    ///
    /// 归因对象是本轮 `currentBlock.trace`（合同 §2.1：`trace` = 本块引用的全部组件 ID）——
    /// 不用调用方另传一份 id 列表：「这一轮注入了什么」就是块里那个 `trace`，
    /// 两处各记一份迟早对不上（本仓踩过「两个口径给出两个答案」）。
    ///
    /// - Throws: `StateBlockUpdaterError.unknownFeedbackTarget` —— 账本里有没见过的组件 ID 时
    ///   整体拒绝（一条不落），语义在 `TraceLedger.attributeFeedback`。
    @discardableResult
    func attributeFeedback(signal: FeedbackSignal) throws -> [ComponentScoreChange] {
        lock.lock(); defer { lock.unlock() }
        let ids = updater.currentBlock?.trace ?? []
        return try updater.ledger.attributeFeedback(traceIds: ids, signal: signal)
    }
}

// MARK: - 开关（spec §2 的位置约束由调用方保证；这里只说「开不开」）

/// 状态块注入开关的唯一读法。
///
/// 为什么收成一个函数而不是在调用处直接读 `settings.stateBlockEnabled`：
/// 关闭时**必须逐字节等于接入前**，这条性质得有个能被单点断言的地方；
/// 散在调用处读，将来加第二个调用点时就会有人忘了判。
/// 而且这一层不认识 `AppSettings`（它是 Foundation-only），所以按 Bool 收。
enum StateBlockGate {
    /// `enabled == false` → 调用方**不许**给 prompt 传状态块（传 nil）。
    static func shouldInject(enabled: Bool) -> Bool { enabled }
}
