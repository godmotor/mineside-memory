import Foundation

// MARK: - 错误

/// 渲染 / 校验失败的原因。**每条都带路径与实情**——回退链要靠它说清「坏的是谁」。
enum StateBlockRenderError: Error, Equatable, CustomStringConvertible {

    /// 某一层不是 JSON object（契约 §9 第 1 步 / §6.1）。
    case notAnObject(path: String, actual: String)
    /// 白名单外的键 —— **整块拒绝**，不是丢掉这个键继续（契约 §1 / §3）。
    case illegalKey(path: String, key: String)
    /// `v` 不等于 `"1.0"`（契约 §8）。
    case unsupportedVersion(String)
    /// 类型 / 取值不符（契约 §9 第 4 步）。
    case invalidValue(path: String, detail: String)
    /// 跨字段一致性不符（契约 §9 第 6 步）。
    case inconsistent(path: String, detail: String)
    /// 裁到极限仍超预算（spec §5）。**必须带实际 token 数**，不许静默放行。
    case overBudget(tokens: Int, budget: Int)
    /// 待回读的串不是「一个完整的包裹形态」（契约 §1）。
    case notRendered(detail: String)
    /// 渲染串里出现了包裹标记本身 —— 只可能是某个字段值被喂进了未清洗的用户原文（spec §8.2）。
    case forgedMarker(path: String, detail: String)

    var description: String {
        switch self {
        case let .notAnObject(path, actual):
            return "[step 1] \(path) 必须是 JSON object，实际 \(actual)"
        case let .illegalKey(path, key):
            return "[step 2] \(path) 出现白名单外的键：\(key)"
        case let .unsupportedVersion(v):
            return "[step 3] v = \(v)，本契约只接受 \"\(StateBlockContract.version)\"（逐字相等；数字 1.0 / \"1\" / \"1.0.0\" 均非法）"
        case let .invalidValue(path, detail):
            return "[step 4] \(path) \(detail)"
        case let .inconsistent(path, detail):
            return "[step 6] \(path) \(detail)"
        case let .overBudget(tokens, budget):
            return "[budget] 裁到极限仍超预算：实际 \(tokens) token > 上限 \(budget)（裁剪优先级 trace > promises > topics 已用尽）"
        case let .notRendered(detail):
            return "[parse] \(detail)"
        case let .forgedMarker(path, detail):
            return "[inject] \(path) 含包裹标记：\(detail)（字段值必须来自记忆库/状态机/白名单枚举，用户原文须先过 sanitizeUserText）"
        }
    }

    /// 契约 §8：`v` 不认识是一条**独立的回退链**（→ 默认块），不是普通的渲染失败。
    ///
    /// 区别在于落点：普通失败回退**上一版有效块**，版本不符直接回退**默认块**（§4.2）。
    /// 「版本不认识就不该按本版语义解读任何字段」——所以拿旧块接着用也是错的。
    var isVersionRejection: Bool {
        if case .unsupportedVersion = self { return true }
        return false
    }
}

// MARK: - token 计数（契约 §7，**仓库既有口径**）

/// 状态块的 token 估算。契约 §7 明令「口径来源：复用仓库既有工具 `MemoryTrace.estimateTokens`，不新造口径」。
///
/// 本文件必须**只依赖 Foundation**（验收台用 `swiftc` 单编它跑），没法 import 记忆层，
/// 所以这里放的是**逐字同算法的 Swift 副本**：
///
/// ```
/// cjk   = #{ scalar ∈ [U+3000,U+9FFF] ∪ [U+FF00,U+FFEF] }   → 每个算 1
/// other = #{ 其余 scalar }                                   → 每 4 个算 1（向上取整）
/// tokens = cjk + ceil(other / 4)                             // 写作 (other + 3) / 4
/// ```
///
/// ⚠️ **两份必须恒定同值**。这句话不是注释，是断言：`scripts/state-block/check-render.sh`
/// 会从 `MemoryTrace.swift` **现抠**出 `estimateTokens` 编进第二支探针，与本实现逐样本对拍。
/// 谁把口径改了，对拍当场变红（改 `MemoryTrace` 那边也一样）。
enum StateBlockBudget {

    /// 契约 §7 的**唯一计价对象**：包裹标记 + 单行 JSON。
    ///
    /// 之所以含标记：进 prompt 的就是整个串，预算要看 prompt 增量。
    /// **不得另立「只看 JSON 本体」的第二口径**——两个口径会给出两个答案。
    static func tokensOfRendered(_ rendered: String) -> Int {
        estimateTokens(rendered)
    }

    /// 逐 unicode scalar。与 `MemoryTrace.estimateTokens` 同算法（见上文对拍说明）。
    static func estimateTokens(_ text: String) -> Int {
        var cjk = 0
        var other = 0
        for u in text.unicodeScalars {
            if (0x3000...0x9FFF).contains(u.value) || (0xFF00...0xFFEF).contains(u.value) { cjk += 1 }
            else { other += 1 }
        }
        return cjk + (other + 3) / 4
    }

    /// 上限（spec §5 / 契约 §7）。
    static var defaultBudget: Int { StateBlockContract.tokenBudget }
}

// MARK: - 裁剪阶段

/// 裁剪优先级 `trace > promises > topics`（spec §5）的三档，**按先后顺序声明**。
///
/// 暴露出来是为了让判据能直接看「这一档动没动」，而不是靠反推——反推的判据容易
/// 把「恰好没超」误读成「这一档不需要裁」。
enum StateBlockTrimStage: String, Equatable {
    /// 先裁：`trace`。⚠️ 见 `StateBlockRenderer.fit` 里关于「trace 是派生字段」的说明。
    case trace
    /// 再裁：`active.promises`，FIFO 去尾。
    case promises
    /// 最后裁：`active.topics`，FIFO 去尾。
    case topics
}

// MARK: - 渲染层

/// 状态块 v1.0 的**渲染层**：对象 → 单行 JSON → `[STATE_BLOCK]` 包裹串。
///
/// 三个真源：
/// - 需求：`docs/requirements/state-block-spec-v1.md`（§5 预算与裁剪优先级、§8 防注入与回退）
/// - 契约：`docs/engineering/state-block-contract.md`（键序 / 白名单 / 默认值 / token 口径）
/// - 类型：`APP/Mineside/AppModels/StateBlock.swift`（**只消费，不改**）
///
/// 本文件**不实现**：状态机与事件更新（app-core-2）、prompt 组装接线（app-core-3）、UI。
/// 只做四件事：**序列化 / 预算裁剪 / 防注入 / 失败回退**。
///
/// ## 为什么手写序列化，不用 JSONEncoder
///
/// 契约 §1 实测钉死：Swift 的 `JSONEncoder`（无 `.sortedKeys`）输出的是 `active` 打头的乱序键，
/// 加了 `.sortedKeys` 又是**字母序 ≠ 契约 §3 序**。键序是契约的一部分（要能 hash、能 diff、
/// 同输入同输出），所以这里按 §3 顺序**手工拼串**，一个 `JSONEncoder` 都不用。
///
/// ## 三条不许破的性质
///
/// 1. **单行**：串里不含任何换行（`\n` `\r` `U+2028` `U+2029` 全被转义），否则会撕裂 prompt 结构；
/// 2. **同输入同输出**：无时间依赖、无字典遍历、无 hash 序；
/// 3. **`null` 显式保留**：键一个不省（`Codable` 自动合成会省 nil 键，本仓踩过
///    「盘上『量到空』与『没接上』长得一样」，所以这里逐键写）。
///
/// ## 只用 Foundation
///
/// 验收台 `bash scripts/state-block/check-render.sh` 用 `swiftc` 把本文件与 `StateBlock.swift`
/// 单独编成可执行文件直接跑，不经 Xcode、不依赖 UIKit/SwiftUI，也不碰 `PersistenceStore`
/// （所以默认告警通道是 stderr，落盘通道由接入方注入，见 `StateBlockAlerter`）。
enum StateBlockRenderer {

    // MARK: 序列化

    /// 渲染（**含预算裁剪**）：超预算时按 `trace > promises > topics` 裁到 ≤ 预算。
    ///
    /// - Throws: `StateBlockRenderError`（白名单 / 取值 / 版本 / 裁到极限仍超）
    static func render(_ block: StateBlock,
                       budget: Int = StateBlockBudget.defaultBudget) throws -> String {
        try text(of: fit(block, budget: budget).block)
    }

    /// 渲染（**不裁剪**）。给判据用：「裁之前是多大、裁之后是多少」要能分别量。
    ///
    /// 生产链路不许用它——绕过预算就等于绕过 spec §5。
    static func renderUntrimmed(_ block: StateBlock) throws -> String {
        try text(of: block)
    }

    /// 裁剪 + 渲染，并把**动过哪几档**报出来。
    ///
    /// ## `trace` 这一档为什么连带动 `memory_refs` / `rules`
    ///
    /// spec §5 的优先级把 `trace` 排在最先裁，但契约 §2.1 又要求
    /// `trace` **必须恒等于** `dedupe(memory_refs ++ rules)`（保序去重），§9 第 6 步把不等当整块拒绝。
    /// 于是「只把 trace 截短」会当场造出一个**自己的校验器不认的块**：下一轮拿它当输入时
    /// 渲染失败 → 进回退链 → 连续三次就重置。那不是裁剪，是把预算问题换成稳定性问题。
    ///
    /// 所以本实现的读法是：**裁 `trace` = 连同它的来源一起丢尾部**——丢掉 `trace` 的最后一则，
    /// 同时从 `memory_refs` / `rules` 里删掉同一则。两条性质因此同时成立：
    /// - `trace` 仍是 `dedupe(memory_refs ++ rules)`（删同一个元素，其余相对次序不变）；
    /// - 「先裁 trace」的语义没变（trace 及其来源是最先被舍弃的那部分引用）。
    ///
    /// 这是 **spec §5 与契约 §2.1 的一处口径张力**，本实现选了「保不变量」那一侧；
    /// 若用户拍板改成「trace 可以单独截短」，改这里并升 `v`。
    static func fit(_ block: StateBlock,
                    budget: Int = StateBlockBudget.defaultBudget)
        throws -> (block: StateBlock, stages: [StateBlockTrimStage], tokens: Int) {

        var b = try validated(block)
        var stages: [StateBlockTrimStage] = []

        // 首轮与**收尾**都走全量 `tokens(of:)`（= `text(of:)`：白名单校验 · 伪造标记检查 ·
        // JSON 回读自检）。非法块 / 含伪造标记的块在这一步抛，与优化前的实现逐字等价 ——
        // 不会因为「先裁一刀」就把一个该被拒的块裁成「看起来合规」再放行。
        if try fits(b, budget) { return (b, stages, try tokens(of: b)) }

        // ── 裁剪循环：维护整串的标量计数，不再每步重渲染 ──────────────────────────
        //
        // 优化前循环里每步调一次 `tokens(of:)` → `text(of:)`：整串重新序列化 + 白名单校验
        // + 伪造标记扫描 + JSON 回读。那三段都**与体积无关**，而整串里含 `ts`（契约 §6.3 的
        // `\.\d+` 不限位宽，合法输入可以很长）。构造块上裁次可达 ~170，单次 `fit` 因此要 ~0.68s
        // ——§4 那种「连续 200 次调用」直接跑到分钟级，把验收台拖过时限。
        //
        // 现在循环里只维护 `(CJK, 其它)` 两个计数（与 `estimateTokens` 同式），每步只重算
        // **被改动的那一个数组**的串。语义不变，理由：
        //   · 循环里丢的只是三个数组的元素，白名单 / 字段长度 / 一致性 / `trace` 不变式
        //     都不会因此失效（丢元素只可能让块更小、更「合规」）；
        //   · 裁剪只**减少**字符，不可能凭空造出一个伪造标记；
        //   · 收尾那次仍是全量 `tokens(of:)`，报出的 `actual` 走权威口径。
        //
        // ⚠️ 循环判定与收尾报数必须同值，否则会出现「循环说 ≤ budget、收尾报 > budget」的裂缝。
        // 由 `check-render.sh` 的逐块对拍钉住「两个口径同值」（不是靠注释自证）。
        var counts = ScalarCounts(
            StateBlockContract.openTag + b.renderedText + StateBlockContract.closeTag)

        /// 改一个可裁数组，并把它的串长增减记进 `counts`。**逐个数组重算**（而不是整串），
        /// 正是因为整串里那个长 `ts` 与裁剪无关、不该每步重拼一遍。
        @inline(__always)
        func edit(_ arr: inout [String], _ mutate: (inout [String]) -> Void) {
            let before = array(arr)
            mutate(&arr)
            counts.resync(from: before, to: array(arr))
        }

        // ① trace（含其来源 memory_refs / rules）—— 从尾部丢
        while !b.trace.isEmpty {
            if stages.last != .trace { stages.append(.trace) }
            let dropped = b.trace[b.trace.count - 1]
            edit(&b.trace) { $0.removeLast() }
            edit(&b.memoryRefs) { $0.removeAll { $0 == dropped } }
            edit(&b.rules) { $0.removeAll { $0 == dropped } }
            if counts.tokens <= budget { return (b, stages, try tokens(of: b)) }
        }
        // ② promises —— FIFO 去尾（spec §4：超了从尾部丢）
        while !b.active.promises.isEmpty {
            if stages.last != .promises { stages.append(.promises) }
            edit(&b.active.promises) { $0.removeLast() }
            if counts.tokens <= budget { return (b, stages, try tokens(of: b)) }
        }
        // ③ topics —— FIFO 去尾
        while !b.active.topics.isEmpty {
            if stages.last != .topics { stages.append(.topics) }
            edit(&b.active.topics) { $0.removeLast() }
            if counts.tokens <= budget { return (b, stages, try tokens(of: b)) }
        }

        // 三档用尽还超：**报错，不静默放行**（spec §5「裁到极限仍超必须报明确错误并带实际 token 数」）
        let actual = try tokens(of: b)
        throw StateBlockRenderError.overBudget(tokens: actual, budget: budget)
    }

    // MARK: 回读

    /// 回读自检：`render` 的产物必须能被稳定解析回来。
    ///
    /// **严格**：整串必须恰好是「开标记 + JSON + 闭标记」，前后不许有多余内容；
    /// 标记内不许有换行。这样「用户输入里混进一个 `[STATE_BLOCK]`」就不可能被当成真块——
    /// 它要么不在首尾（被拒），要么在首尾但里面不是合法 JSON（被拒）。
    static func parse(_ rendered: String) throws -> StateBlock {
        let open = StateBlockContract.openTag
        let close = StateBlockContract.closeTag

        guard rendered.hasPrefix(open) else {
            throw StateBlockRenderError.notRendered(detail: "串不是以 \(open) 开头（前 40 字：\(head(rendered))）")
        }
        guard rendered.hasSuffix(close) else {
            throw StateBlockRenderError.notRendered(detail: "串不是以 \(close) 结尾（后 40 字：\(tail(rendered))）")
        }
        let body = String(rendered.dropFirst(open.count).dropLast(close.count))
        guard !body.contains("\n"), !body.contains("\r") else {
            throw StateBlockRenderError.notRendered(detail: "标记内的 JSON 含换行（契约 §1 要求单行）")
        }
        // 标记内不许再出现标记：`[STATE_BLOCK]...[/STATE_BLOCK]` 套娃必然是伪造的
        guard !body.contains(open), !body.contains(close) else {
            throw StateBlockRenderError.notRendered(detail: "标记内又出现了包裹标记——套娃形态只可能是伪造")
        }
        guard let data = body.data(using: .utf8) else {
            throw StateBlockRenderError.notRendered(detail: "JSON 本体不是合法 UTF-8")
        }
        let any: Any
        do {
            any = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw StateBlockRenderError.notRendered(detail: "JSONSerialization 解析失败：\(error.localizedDescription)")
        }
        return try block(fromJSONObject: any, path: "$")
    }

    // MARK: 防注入

    /// 把用户输入里的**伪造标记**转义成普通对话内容（spec §8.2）。
    ///
    /// ## 转义规则原文（本文件是唯一真源，改规则改这里）
    ///
    /// ```
    /// sanitizeUserText(s)：
    ///   ① 方括号**全形化**：[ (U+005B) → ［ (U+FF3B)，] (U+005D) → ］ (U+FF5D)
    ///   ② 控制字符与行分隔符 → 半角空格 (U+0020)：
    ///      U+0000–U+001F、U+007F、U+2028、U+2029 每个各替换成一个空格
    ///   ③ 其余字符**一律不动**（含全角标点、emoji、非 ASCII 空白）
    /// ```
    ///
    /// 为什么选「全形化」而不是「加反斜杠」或「删除」：
    /// - 加反斜杠（`\[STATE_BLOCK\]`）在 **JSON 里**要再转义一层，读盘时容易与转义层混淆；
    /// - 删除会让用户的字面内容消失（用户真写了方括号，那是他的内容）；
    /// - 全形化**视觉上仍在**（［ ］ 一眼看得出是括号）、**结构上惰性**（`[`/`]` 是解析器唯一认的定界符，
    ///   全形版本不可能与之匹配），而且与契约 §6.6 对 `nickname`/`ongoing_task`「禁 `[` `]`」同向——
    ///   清洗过的文本天然满足字段约束。
    ///
    /// ⚠️ 代价：全形括号落在 `U+FF00–U+FFEF`，按 §7 口径每个算 1 token（半角版本 4 个才算 1），
    /// 于是清洗会让该字段略微变大。字段本身都有长度上限，可忽略。
    static func sanitizeUserText(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        for u in text.unicodeScalars {
            switch u.value {
            case 0x5B: out.append(Unicode.Scalar(0xFF3B)!)      // [ → ［ U+FF3B
            // ⚠️ 是 U+FF3D 不是 U+FF5D：全角区里 FF3B/FF3C/FF3D 才是 ［ ＼ ］，
            // FF5B/FF5C/FF5D 是花括号 ｛ ｜ ｝ —— 差 0x20 就会把 `]` 洗成 `｝`，
            // 看着「转义了」，其实是转义成了另一个字符（本台实测抓到过这一脚）。
            case 0x5D: out.append(Unicode.Scalar(0xFF3D)!)      // ] → ］ U+FF3D
            case 0x0000...0x001F, 0x007F, 0x2028, 0x2029:
                out.append(" ")
            default: out.append(u)
            }
        }
        return String(out)
    }

    /// 这段文本里有没有**伪造的包裹标记**。
    ///
    /// 判据（先归一化再找）：去空白、转小写后，出现 `[state_block`、`state_block]`、
    /// `[/state_block` 三者之一即算。
    ///
    /// 之所以去掉空白：用户会把 `[ STATE_BLOCK ]` 当成绕过手段，而换行/空格正是最容易漏的一层。
    /// 之所以只认「标记词 + 至少一侧方括号」：光写 `state_block` 是普通英文词，不该误报；
    /// 光写 `[` 也不该误报（标点而已）。
    static func containsForgedMarker(_ text: String) -> Bool {
        let flattened = text.lowercased().unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0)
        }
        let s = String(String.UnicodeScalarView(flattened))
        return s.contains("[state_block") || s.contains("state_block]") || s.contains("[/state_block")
    }

    // MARK: 白名单（契约 §3）—— **渲染前执行**

    /// 逐层白名单：顶层与每个嵌套对象的每一层都关 `additionalProperties`。
    ///
    /// 不在白名单里的键 → **整块拒绝**（不是丢掉该键继续，契约 §1）。这条跑在渲染之前：
    /// 脏数据不该有机会先变成串。
    static func validateWhitelist(_ json: Any, path: String = "$") throws {
        guard let obj = json as? [String: Any] else {
            throw StateBlockRenderError.notAnObject(path: path, actual: jsonShape(json))
        }
        try assertKeys(obj, allowed: StateBlockContract.topKeys, path: path)

        for (name, allowed) in StateBlockContract.nestedWhitelists {
            guard let child = obj[name] else { continue }
            guard let childObj = child as? [String: Any] else {
                throw StateBlockRenderError.notAnObject(path: "\(path).\(name)", actual: jsonShape(child))
            }
            try assertKeys(childObj, allowed: allowed, path: "\(path).\(name)")
        }
    }

    /// 从**不受信的 JSON object** 渲染：先白名单、再取值校验、再裁剪渲染。
    ///
    /// 这是给「外部/旧版/落盘读回来的块」走的入口；App 内部由状态机产出的块直接走
    /// `render(_:)`（类型系统已经保证了键与形状）。
    static func renderJSONObject(_ json: Any,
                                 budget: Int = StateBlockBudget.defaultBudget,
                                 now: String? = nil) throws -> String {
        try validateWhitelist(json)
        var block = try block(fromJSONObject: json, path: "$")
        if block.ts.isEmpty { block.ts = now ?? nowRfc3339() }
        return try render(block, budget: budget)
    }

    // MARK: 时刻

    /// 契约 `@now`：**渲染（或重置）那一刻**的 RFC3339 本地时间（带时区偏移）。
    ///
    /// 形态对齐契约 §6.3 的 pattern（`+08:00` 或 `Z`）。默认块里没有「固定 ts」这种东西——
    /// 它是每轮必更字段，这里只是把「必须有值」兜住。
    static func nowRfc3339(_ date: Date = Date(), timeZone: TimeZone = .current) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let offset = timeZone.secondsFromGMT(for: date)
        let sign = offset < 0 ? "-" : "+"
        let absOffset = abs(offset)
        let oh = absOffset / 3600
        let om = (absOffset % 3600) / 60
        func p(_ n: Int, _ w: Int = 2) -> String { String(format: "%0\(w)d", n) }
        return "\(p(c.year ?? 0, 4))-\(p(c.month ?? 0))-\(p(c.day ?? 0))"
            + "T\(p(c.hour ?? 0)):\(p(c.minute ?? 0)):\(p(c.second ?? 0))"
            + "\(sign)\(p(oh)):\(p(om))"
    }

    // MARK: - 内部：渲染

    /// 渲染的**唯一落点**。所有入口都必须过 `validated(_:)`。
    private static func validated(_ block: StateBlock) throws -> StateBlock {
        guard block.v == StateBlockContract.version else {
            throw StateBlockRenderError.unsupportedVersion(block.v)
        }
        guard StateBlockContract.label(forStage: block.relationship.intimacyStage)
                == block.relationship.stageLabel else {
            throw StateBlockRenderError.inconsistent(
                path: "$.relationship.stage_label",
                detail: "与 intimacy_stage=\(block.relationship.intimacyStage) 不匹配"
                    + "（应为「\(StateBlockContract.label(forStage: block.relationship.intimacyStage) ?? "?")」，"
                    + "实际「\(block.relationship.stageLabel)」）")
        }
        let expectedTrace = dedupe(block.memoryRefs + block.rules)
        guard block.trace == expectedTrace else {
            throw StateBlockRenderError.inconsistent(
                path: "$.trace",
                detail: "必须恒等于 memory_refs ∪ rules（保序去重）。期望 \(expectedTrace)，实际 \(block.trace)")
        }
        return block
    }

    /// **渲染的唯一出口**：取值校验 → 单行 JSON → 回读自检 → 防注入终检。
    ///
    /// ## 为什么这里要**回读一遍**（而不是只做几次 `guard`）
    ///
    /// 渲染层的两条入口——传 `StateBlock` 对象（App 内部）与传不受信 JSON——如果各自
    /// 校验一半，就会出现**本实现自己产出的串、自己读不回来**：本台实测抓到过
    /// （`ongoing_task` 塞了超长文本照样渲染成功，而 `parse` 拿它当场拒绝）。
    /// 那种块进了 prompt 就是「模型看到一个本层认为非法的块」，而回退链还不知道该回退。
    ///
    /// 所以出口固定做这件事：拼好的 JSON 本体**再过一遍 `block(fromJSONObject:)`** ——
    /// 那是本层**唯一**的取值校验实现，两条入口共用它。「同输入同输出」与
    /// 「`parse(render(x))` 恒成功」因此是同一个事实的两面，不是两条要各自维护的纪律。
    ///
    /// 终检（最后一道防线，spec §8.2）：串里不许再出现包裹标记。正常路径永远过不了这一步
    /// （标记字符在 JSON 里要么被 `quote` 转义、要么根本不在白名单枚举里），
    /// 能走到这里说明某个字段值被直接喂了**未清洗的用户原文**——那正是伪造块要的形态。
    /// 与其把它交出去当 prompt，不如当场报错、走回退链。
    private static func text(of source: StateBlock) throws -> String {
        let checked = try validated(source)
        let body = checked.renderedText

        if body.contains(StateBlockContract.openTag) || body.contains(StateBlockContract.closeTag)
            || containsForgedMarker(body) {
            throw StateBlockRenderError.forgedMarker(
                path: "$", detail: "渲染串内含 \(StateBlockContract.openTag) / \(StateBlockContract.closeTag) 形态")
        }

        // 回读自检：产出的 JSON 本体必须由本层自己的校验器认。不认就是本层的 bug（或脏输入），
        // 两条都得当场拦下 —— 交出去等于把一个非法块当合法块注入 prompt。
        if let data = body.data(using: .utf8),
           let any = try? JSONSerialization.jsonObject(with: data) {
            try validateWhitelist(any)
            _ = try block(fromJSONObject: any, path: "$")
        } else {
            throw StateBlockRenderError.notRendered(detail: "渲染出的 JSON 本体解析不回来（本层内部错误）")
        }

        return StateBlockContract.openTag + body + StateBlockContract.closeTag
    }

    /// **权威口径**：这块现在多少 token？（走 `text(of:)` —— 含白名单校验、伪造标记检查、
    /// JSON 回读自检。）非法块 / 含伪造标记的块在这里抛。
    ///
    /// `fit` 的首轮与收尾都用它；裁剪循环里用 `ScalarCounts` 的增量计数（同值，但省掉
    /// 与体积无关的三段）。两者同值由 `check-budget-edge.sh` §5 逐块对拍钉住。
    private static func tokens(of block: StateBlock) throws -> Int {
        StateBlockBudget.tokensOfRendered(try text(of: block))
    }

    private static func fits(_ block: StateBlock, _ budget: Int) throws -> Bool {
        try tokens(of: block) <= budget
    }

    /// 裁剪循环里的**增量 token 计数**：维护整串的 `(CJK, 其它)` 两个标量数，
    /// 每步只按被改动的**那一个数组**的前后串长做增减，不整串重渲染。
    ///
    /// ## 为什么需要它
    ///
    /// 裁剪循环里问的只是「现在多大」。若每步调 `tokens(of:)` → `text(of:)`，就会把
    /// 整串重新序列化 + 白名单校验 + 伪造标记扫描 + JSON 回读三遍全跑一遍 ——
    /// 而后三段都与体积无关。整串还含 `ts`（契约 §6.3 的 `\.\d+` 不限位宽，合法输入可以很长），
    /// 于是循环是 O(裁次 × 整串)：构造块上裁次可达 ~170，单次 `fit` ~0.68s。
    ///
    /// ## 口径与 `tokens(of:)` **逐字相同**
    ///
    /// `tokens(of:)` = `estimateTokens(text(of:))`，而 `text(of:)` 返回的恒是
    /// `openTag + body + closeTag`（校验/回读**不改变字节**）。`tokens` 用的正是
    /// `estimateTokens` 那条公式（`cjk + (other + 3) / 4`），只是攒着增量算。
    /// `resync` 只加减被改数组的串长，其余部分的字符数不动 —— 所以两个口径同值。
    ///
    /// 由 `check-budget-edge.sh` §5 直接**构造它**并与权威口径逐块对拍（不是靠这段注释自证）。
    /// 之所以不是 `private`：判据要能实例化它 —— 只测「`fit` 的返回是否超预算」是不够的，
    /// 那只能抓住与裁剪粒度同量级的漂移，抓不住「少算 1 个 token」这种边界错。
    struct ScalarCounts {
        private var cjk = 0
        private var other = 0

        init(_ s: String) {
            for u in s.unicodeScalars {
                if (0x3000...0x9FFF).contains(u.value) || (0xFF00...0xFFEF).contains(u.value) {
                    cjk += 1
                } else {
                    other += 1
                }
            }
        }

        /// 与 `StateBlockBudget.estimateTokens` 同式。
        var tokens: Int { cjk + (other + 3) / 4 }

        /// 某一段串从 `before` 变成 `after` —— 把差额记进计数。
        mutating func resync(from before: String, to after: String) {
            for u in before.unicodeScalars {
                if (0x3000...0x9FFF).contains(u.value) || (0xFF00...0xFFEF).contains(u.value) {
                    cjk -= 1
                } else {
                    other -= 1
                }
            }
            for u in after.unicodeScalars {
                if (0x3000...0x9FFF).contains(u.value) || (0xFF00...0xFFEF).contains(u.value) {
                    cjk += 1
                } else {
                    other += 1
                }
            }
        }
    }

    // MARK: - 内部：有序序列化

    private static func assertKeys(_ obj: [String: Any], allowed: [String], path: String) throws {
        for key in obj.keys where !allowed.contains(key) {
            throw StateBlockRenderError.illegalKey(path: path, key: key)
        }
    }

    private static func jsonShape(_ v: Any) -> String {
        switch v {
        case is [String: Any]: return "object"
        case is [Any]: return "array"
        case is String: return "string"
        case is Bool: return "bool"
        case is NSNumber: return "number"
        case is NSNull: return "null"
        default: return String(describing: type(of: v))
        }
    }

    private static func head(_ s: String) -> String { String(s.prefix(40)) }
    private static func tail(_ s: String) -> String { String(s.suffix(40)) }

    static func dedupe(_ arr: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for x in arr where !seen.contains(x) {
            seen.insert(x)
            out.append(x)
        }
        return out
    }
}

// MARK: - 单行 JSON 拼接

extension StateBlock {

    /// **渲染层唯一的序列化实现**。键序写死在 §3 顺序上，不遍历字典、不排序、不看 hash。
    var renderedText: String {
        var top: [String] = []
        top.append(StateBlockRenderer.pair("v", StateBlockRenderer.quote(v)))
        top.append(StateBlockRenderer.pair("ts", StateBlockRenderer.quote(ts)))
        top.append(StateBlockRenderer.pair("scene", StateBlockRenderer.object([
            StateBlockRenderer.pair("location", StateBlockRenderer.quote(scene.location)),
            StateBlockRenderer.pair("daypart", StateBlockRenderer.quote(scene.daypart?.rawValue)),
            StateBlockRenderer.pair("activity", StateBlockRenderer.quote(scene.activity?.rawValue)),
        ])))
        top.append(StateBlockRenderer.pair("relationship", StateBlockRenderer.object([
            StateBlockRenderer.pair("intimacy_stage", String(relationship.intimacyStage)),
            StateBlockRenderer.pair("stage_label", StateBlockRenderer.quote(relationship.stageLabel)),
            StateBlockRenderer.pair("nickname", StateBlockRenderer.quote(relationship.nickname)),
        ])))
        top.append(StateBlockRenderer.pair("emotion", StateBlockRenderer.object([
            StateBlockRenderer.pair("mood", StateBlockRenderer.quote(emotion.mood?.rawValue)),
            StateBlockRenderer.pair("mood_trigger", StateBlockRenderer.quote(emotion.moodTrigger)),
            StateBlockRenderer.pair("energy", StateBlockRenderer.number(emotion.energy)),
        ])))
        top.append(StateBlockRenderer.pair("active", StateBlockRenderer.object([
            StateBlockRenderer.pair("topics", StateBlockRenderer.array(active.topics)),
            StateBlockRenderer.pair("promises", StateBlockRenderer.array(active.promises)),
            StateBlockRenderer.pair("ongoing_task", StateBlockRenderer.quote(active.ongoingTask)),
        ])))
        top.append(StateBlockRenderer.pair("memory_refs", StateBlockRenderer.array(memoryRefs)))
        top.append(StateBlockRenderer.pair("rules", StateBlockRenderer.array(rules)))
        top.append(StateBlockRenderer.pair("trace", StateBlockRenderer.array(trace)))
        return StateBlockRenderer.object(top)
    }
}

// MARK: - JSON 原语（全部在渲染层内部，不对外）

extension StateBlockRenderer {

    /// `{k:v,k:v}`——分隔符无空格，与契约 §4.2 示例逐字同形。
    static func object(_ pairs: [String]) -> String { "{" + pairs.joined(separator: ",") + "}" }

    /// `[a,b]`。
    static func array(_ items: [String]) -> String {
        "[" + items.map { quote($0) }.joined(separator: ",") + "]"
    }

    static func pair(_ key: String, _ value: String) -> String { quote(key) + ":" + value }

    /// `nil` → `null`。**这是「null 显式保留」的落点**：可选值一律走这里，
    /// 绝不 `if let` 跳过——跳过一次就等于让下游分不清「空」与「没接上」。
    static func quote(_ s: String?) -> String {
        guard let s else { return "null" }
        return quote(s)
    }

    /// JSON 字符串转义。**保证输出里不含任何换行**（`\n` `\r` `U+2028` `U+2029` 全部转义），
    /// 这是「单行」这条硬性质的最后一道防线。
    static func quote(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u.value {
            case 0x22: out += "\\\""                       // "
            case 0x5C: out += "\\\\"                       // \
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0000...0x001F, 0x007F, 0x2028, 0x2029:
                out += String(format: "\\u%04x", u.value)
            default:
                out.unicodeScalars.append(u)
            }
        }
        return out + "\""
    }

    /// 数字字面量。用 Swift 的 `Double` 描述（最短可往返），保证 `0.7` 就写成 `0.7`
    /// （契约 §4.2 的默认块逐字是 `"energy":0.7`）。整数值补 `.0`，避免出现 `1` 与 `1.0` 两种写法。
    static func number(_ d: Double) -> String {
        if d.isFinite, d == d.rounded(), abs(d) < 1e15 {
            return String(Int(d)) + ".0"
        }
        return String(d)
    }
}

// MARK: - 取值校验（契约 §9 第 4/6 步）

extension StateBlockRenderer {

    /// 从**不受信的 JSON object** 建块。逐层白名单 → `v` → 类型/取值 → 一致性（契约 §9 顺序）。
    ///
    /// 这里**不复用** `StateBlock.init(from:)`：那个 `Codable` 实现是「缺字段补默认值」的语义
    /// （给的是值语义与 null 不丢），**不做任何合法性判定**——拿它当校验器会把
    /// `{"v":"2.0"}` 静默补成合法块。渲染前校验必须自己走一遍。
    static func block(fromJSONObject json: Any, path: String = "$") throws -> StateBlock {
        guard let obj = json as? [String: Any] else {
            throw StateBlockRenderError.notAnObject(path: path, actual: jsonShape(json))
        }
        try assertKeys(obj, allowed: StateBlockContract.topKeys, path: path)

        // 步 3：`v` 优先于其余字段校验——版本不认识就不按本版语义解读任何字段
        guard let rawV = obj["v"] else {
            throw StateBlockRenderError.unsupportedVersion("<缺失>")
        }
        guard let v = rawV as? String, v == StateBlockContract.version else {
            throw StateBlockRenderError.unsupportedVersion(jsonScalar(rawV))
        }

        // ts：缺省补当前时刻，但**给了就必须合法**
        let ts: String
        if let rawTs = obj["ts"] {
            guard let s = rawTs as? String, isRFC3339(s) else {
                throw StateBlockRenderError.invalidValue(path: "$.ts", detail: "必须是 RFC3339 带时区，实际 \(jsonScalar(rawTs))")
            }
            ts = s
        } else {
            ts = nowRfc3339()
        }

        // ── scene ────────────────────────────────────────────────────────────
        let sceneObj = try childObject(obj, "scene", path: path)
        try assertKeys(sceneObj, allowed: StateBlockContract.sceneKeys, path: "$.scene")
        let location: String?
        if let raw = sceneObj["location"], !(raw is NSNull) {
            guard let s = raw as? String, isIdentifier(s) else {
                throw StateBlockRenderError.invalidValue(path: "$.scene.location",
                    detail: "必须是 null 或受限标识符（1~64 字符，无空白/方括号/控制字符），实际 \(jsonScalar(raw))")
            }
            location = s
        } else { location = nil }
        let daypart = try enumValue(sceneObj, "daypart", StateBlockContract.Daypart.self,
                                    path: "$.scene.daypart", allowed: StateBlockContract.Daypart.allCases.map(\.rawValue))
        let activity = try enumValue(sceneObj, "activity", StateBlockContract.Activity.self,
                                     path: "$.scene.activity", allowed: StateBlockContract.Activity.allCases.map(\.rawValue))

        // ── relationship ─────────────────────────────────────────────────────
        let relObj = try childObject(obj, "relationship", path: path)
        try assertKeys(relObj, allowed: StateBlockContract.relationshipKeys, path: "$.relationship")
        let stage: Int
        if let raw = relObj["intimacy_stage"] {
            guard let n = intValue(raw), StateBlockContract.label(forStage: n) != nil else {
                throw StateBlockRenderError.invalidValue(path: "$.relationship.intimacy_stage",
                    detail: "必须是 0~3 的整数，实际 \(jsonScalar(raw))")
            }
            stage = n
        } else { stage = 0 }
        let stageLabel: String
        if let raw = relObj["stage_label"] {
            guard let s = raw as? String else {
                throw StateBlockRenderError.invalidValue(path: "$.relationship.stage_label", detail: "必须是 string，实际 \(jsonScalar(raw))")
            }
            stageLabel = s
        } else { stageLabel = StateBlockContract.label(forStage: stage) ?? "" }
        let nickname: String
        if let raw = relObj["nickname"] {
            guard let s = raw as? String, s.count <= 16, !containsForbiddenBracketOrControl(s, whitespaceToo: true) else {
                throw StateBlockRenderError.invalidValue(path: "$.relationship.nickname",
                    detail: "必须是 ≤16 字符、且不含方括号/控制字符/空白的 string，实际 \(jsonScalar(raw))")
            }
            nickname = s
        } else { nickname = "" }

        // ── emotion ──────────────────────────────────────────────────────────
        let emoObj = try childObject(obj, "emotion", path: path)
        try assertKeys(emoObj, allowed: StateBlockContract.emotionKeys, path: "$.emotion")
        let mood = try enumValue(emoObj, "mood", StateBlockContract.Mood.self,
                                 path: "$.emotion.mood", allowed: StateBlockContract.Mood.allCases.map(\.rawValue))
        let moodTrigger: String?
        if let raw = emoObj["mood_trigger"], !(raw is NSNull) {
            guard let s = raw as? String, isMoodTrigger(s) else {
                throw StateBlockRenderError.invalidValue(path: "$.emotion.mood_trigger",
                    detail: "必须是 null 或 ^[a-z][a-z0-9_]{0,63}$，实际 \(jsonScalar(raw))")
            }
            moodTrigger = s
        } else { moodTrigger = nil }
        if mood == nil, moodTrigger != nil {
            throw StateBlockRenderError.inconsistent(path: "$.emotion.mood_trigger",
                detail: "mood 为 null 时必须也是 null，实际 \(jsonScalar(moodTrigger as Any))")
        }
        let energy: Double
        if let raw = emoObj["energy"] {
            guard let d = doubleValue(raw), d >= 0, d <= 1 else {
                throw StateBlockRenderError.invalidValue(path: "$.emotion.energy",
                    detail: "必须是 0.0~1.0（闭区间）的 number，实际 \(jsonScalar(raw))")
            }
            energy = d
        } else { energy = 0.7 }

        // ── active ───────────────────────────────────────────────────────────
        let actObj = try childObject(obj, "active", path: path)
        try assertKeys(actObj, allowed: StateBlockContract.activeKeys, path: "$.active")
        let topics = try stringArray(actObj, "topics", path: "$.active.topics", min: 1, max: 32,
                                     limit: StateBlockContract.topicLimit)
        let promises = try stringArray(actObj, "promises", path: "$.active.promises", min: 1, max: 40,
                                       limit: StateBlockContract.topicLimit)
        let ongoing: String?
        if let raw = actObj["ongoing_task"], !(raw is NSNull) {
            guard let s = raw as? String, (1...64).contains(s.count),
                  !containsForbiddenBracketOrControl(s, whitespaceToo: false) else {
                throw StateBlockRenderError.invalidValue(path: "$.active.ongoing_task",
                    detail: "必须是 null 或 1~64 字符、不含方括号/控制字符的 string，实际 \(jsonScalar(raw))")
            }
            ongoing = s
        } else { ongoing = nil }

        // ── 数组键 ───────────────────────────────────────────────────────────
        let memoryRefs = try identifierArray(obj, "memory_refs", path: "$.memory_refs")
        let rules = try identifierArray(obj, "rules", path: "$.rules")
        let trace = try identifierArray(obj, "trace", path: "$.trace")

        // 步 6：trace ≡ dedupe(memory_refs ++ rules)
        let expectedTrace = dedupe(memoryRefs + rules)
        guard trace == expectedTrace else {
            throw StateBlockRenderError.inconsistent(path: "$.trace",
                detail: "必须恒等于 memory_refs ∪ rules（保序去重）。期望 \(expectedTrace)，实际 \(trace)")
        }

        return StateBlock(v: v, ts: ts,
                          scene: StateBlock.Scene(location: location, daypart: daypart, activity: activity),
                          relationship: StateBlock.Relationship(intimacyStage: stage, stageLabel: stageLabel, nickname: nickname),
                          emotion: StateBlock.Emotion(mood: mood, moodTrigger: moodTrigger, energy: energy),
                          active: StateBlock.Active(topics: topics, promises: promises, ongoingTask: ongoing),
                          memoryRefs: memoryRefs, rules: rules, trace: trace)
    }

    // MARK: 校验小件

    private static func childObject(_ obj: [String: Any], _ key: String, path: String) throws -> [String: Any] {
        guard let raw = obj[key] else { return [:] }        // 缺 → 空对象，后面逐字段补默认值
        guard let child = raw as? [String: Any] else {
            throw StateBlockRenderError.notAnObject(path: "\(path).\(key)", actual: jsonShape(raw))
        }
        return child
    }

    /// `null` / 缺失 → nil；否则查枚举，非法即拒。
    private static func enumValue<T: RawRepresentable>(_ obj: [String: Any], _ key: String,
                                                       _ type: T.Type, path: String,
                                                       allowed: [String]) throws -> T? where T.RawValue == String {
        guard let raw = obj[key], !(raw is NSNull) else { return nil }
        guard let s = raw as? String, let v = T(rawValue: s) else {
            throw StateBlockRenderError.invalidValue(path: path,
                detail: "合法取值 \(allowed.joined(separator: "/")) 或 null，实际 \(jsonScalar(raw))")
        }
        return v
    }

    private static func stringArray(_ obj: [String: Any], _ key: String, path: String,
                                    min: Int, max: Int, limit: Int) throws -> [String] {
        guard let raw = obj[key] else { return [] }
        guard let arr = raw as? [Any] else {
            throw StateBlockRenderError.invalidValue(path: path, detail: "必须是 array，实际 \(jsonShape(raw))")
        }
        guard arr.count <= limit else {
            throw StateBlockRenderError.invalidValue(path: path,
                detail: "有 \(arr.count) 项，超过上限 \(limit)（超出应由更新层 FIFO 去尾后再传入）")
        }
        var out: [String] = []
        for (i, item) in arr.enumerated() {
            guard let s = item as? String else {
                throw StateBlockRenderError.invalidValue(path: "\(path)[\(i)]", detail: "必须是 string，实际 \(jsonShape(item))")
            }
            guard s.count >= min, s.count <= max else {
                throw StateBlockRenderError.invalidValue(path: "\(path)[\(i)]", detail: "长度 \(s.count)，必须 \(min)~\(max) 字")
            }
            out.append(s)
        }
        return out
    }

    private static func identifierArray(_ obj: [String: Any], _ key: String, path: String) throws -> [String] {
        guard let raw = obj[key] else { return [] }
        guard let arr = raw as? [Any] else {
            throw StateBlockRenderError.invalidValue(path: path, detail: "必须是 array，实际 \(jsonShape(raw))")
        }
        var out: [String] = []
        for (i, item) in arr.enumerated() {
            guard let s = item as? String, isIdentifier(s) else {
                throw StateBlockRenderError.invalidValue(path: "\(path)[\(i)]",
                    detail: "不是受限标识符（1~64 字符，无空白/方括号/控制字符；**不锁前缀**），实际 \(jsonScalar(item))")
            }
            out.append(s)
        }
        return out
    }

    /// 受限标识符（契约 §6.6）。
    static func isIdentifier(_ s: String) -> Bool {
        let scalars = Array(s.unicodeScalars)
        guard !scalars.isEmpty, scalars.count <= 64 else { return false }
        for u in scalars where isForbiddenInIdentifier(u) { return false }
        return true
    }

    /// `mood_trigger`：`^[a-z][a-z0-9_]{0,63}$`。
    static func isMoodTrigger(_ s: String) -> Bool {
        let scalars = Array(s.unicodeScalars)
        guard (1...64).contains(scalars.count) else { return false }
        for (i, u) in scalars.enumerated() {
            let ok: Bool
            if i == 0 { ok = (u.value >= 0x61 && u.value <= 0x7A) }
            else { ok = (u.value >= 0x61 && u.value <= 0x7A) || (u.value >= 0x30 && u.value <= 0x39) || u.value == 0x5F }
            if !ok { return false }
        }
        return true
    }

    /// 契约 §6.3 的 pattern，逐字照抄（真源在契约里；这里用 `NSRegularExpression` 是为了
    /// 让「契约怎么写、代码怎么读」一一对上，不用手写状态机再解释一遍）。
    private static let tsRegex = try? NSRegularExpression(
        pattern: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$"#)

    static func isRFC3339(_ s: String) -> Bool {
        guard let re = tsRegex else { return false }
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        return re.firstMatch(in: s, options: [], range: range)?.range == range
    }

    /// 契约 §6.6：`[` `]`、控制字符（U+0000–U+001F、U+007F）、以及 `\s` 那一档。
    /// 为与 JS 侧 `\s` 对齐，额外把 U+FEFF 算进来（`CharacterSet.whitespacesAndNewlines` 不含它）。
    private static func isForbiddenInIdentifier(_ u: Unicode.Scalar) -> Bool {
        if u.value == 0x5B || u.value == 0x5D { return true }
        if u.value < 0x20 || u.value == 0x7F { return true }
        if u.value == 0xFEFF { return true }
        return CharacterSet.whitespacesAndNewlines.contains(u)
    }

    /// `nickname` / `ongoing_task` 的「禁方括号与控制字符」。`whitespaceToo` 是 `nickname` 的额外一档。
    private static func containsForbiddenBracketOrControl(_ s: String, whitespaceToo: Bool) -> Bool {
        for u in s.unicodeScalars {
            if u.value == 0x5B || u.value == 0x5D { return true }
            if u.value < 0x20 || u.value == 0x7F { return true }
            if whitespaceToo, CharacterSet.whitespacesAndNewlines.contains(u) { return true }
            if whitespaceToo, u.value == 0xFEFF { return true }
        }
        return false
    }

    /// `true`/`false` 与数字要走不同的门。
    ///
    /// ⚠️ **不能用 `v is Bool` 来判**：Darwin 上 `NSNumber` 会桥接到任意数值类型，
    /// `NSNumber(0) is Bool` 是 **true**（`JSONSerialization` 给的就是 NSNumber）。
    /// 用它当闸门会把合法的 `intimacy_stage: 0` 判成 bool 从而拒绝整块——
    /// 本仓踩过同族的一脚（`Codable 省掉 nil 键`：类型对不对不能靠「看着像」）。
    /// 唯一可靠的判法是看 `NSNumber.objCType`：bool 是 `c`，且还得 `CFGetTypeID == CFBooleanGetTypeID`。
    private static func numeric(_ v: Any) -> NSNumber? {
        if let n = v as? NSNumber {
            return CFGetTypeID(n) == CFBooleanGetTypeID() ? nil : n
        }
        return nil
    }

    private static func intValue(_ v: Any) -> Int? {
        guard let n = numeric(v) else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d == d.rounded(), abs(d) < 9.007199254740992e15 else { return nil }
        return Int(d)
    }

    private static func doubleValue(_ v: Any) -> Double? {
        guard let n = numeric(v) else { return nil }
        return n.doubleValue
    }

    private static func jsonScalar(_ v: Any) -> String {
        switch v {
        case let s as String: return "\"\(s)\""
        // ⚠️ `Bool` 必须排在 `NSNumber` 前面：`JSONSerialization` 给的是 NSNumber，
        // 而 `NSNumber(0) is Bool` 在 Darwin 上为真——反过来的话 `0` 会被印成 `false`。
        case let b as Bool: return b ? "true" : "false"
        case let n as NSNumber: return n.stringValue
        case is NSNull: return "null"
        default: return jsonShape(v)
        }
    }
}

// MARK: - 白名单表

extension StateBlockContract {

    /// 容器键 → 其嵌套白名单。顺序即契约 §3 的声明顺序。
    static var nestedWhitelists: [(String, [String])] {
        [("scene", sceneKeys), ("relationship", relationshipKeys),
         ("emotion", emotionKeys), ("active", activeKeys)]
    }
}

// MARK: - 告警通道

/// 渲染层的告警出口。
///
/// 需求（spec §8.3）只要求「重置默认状态并告警」，没说走哪条通道。本文件必须**只依赖 Foundation**，
/// 所以默认实现是 stderr；App 侧要接仓库既有的落盘通道（`PersistenceStore.rootURL` 下的
/// `state-block.log`，形如 `StageDiagnostics`）时，在接入节点注入一个实现即可——
/// **不在这里 import `PersistenceStore`**，那会把渲染层绑死在存储层上，验收台就编不动了。
protocol StateBlockAlerter: AnyObject {
    func alert(_ message: String)
}

/// 默认告警通道：stderr。**不落盘、不依赖 PersistenceStore**。
final class StateBlockStderrAlerter: StateBlockAlerter {
    static let shared = StateBlockStderrAlerter()
    private init() {}

    func alert(_ message: String) {
        FileHandle.standardError.write(Data("[state-block] \(message)\n".utf8))
    }
}

/// 验收台用的收集器：把告警存下来，供判据断言「告警被调用」。
final class StateBlockRecordingAlerter: StateBlockAlerter {
    private(set) var messages: [String] = []
    func alert(_ message: String) { messages.append(message) }
}

// MARK: - 渲染结果与显式状态容器

/// 一次渲染的产物。**`degraded` 是给调用方的唯一信号**：正常渲染不置位，
/// 回退/重置置位，但**串永远是可用的**（渲染层不抛异常中断对话，spec §8.3）。
struct StateBlockRenderResult {
    /// 可以**直接拼进 prompt** 的串。degraded 时它是上一版有效块或默认块。
    let text: String
    /// `text` 对应的块（已解析回来）。
    let block: StateBlock
    /// 是否走了回退链。
    let degraded: Bool
    /// 本次产生的告警（同一条也已推给 alerter）。
    let alerts: [String]
    /// 本次的 token 数（契约 §7 口径，含包裹标记）。
    let tokens: Int
}

/// 渲染层的**显式状态容器**：持有「上一版有效块」与连续失败计数。
///
/// 为什么要单独有这个对象（而不是把状态塞进全局变量）：
/// 本仓踩过「全局『本轮』槽会被并行流串味」——流没结束时又来一条，两条并行，全局槽互相覆盖。
/// 所以状态挂在这个实例上，由调用方按会话持有；内部再加一把锁，防同会话多线程并发。
final class StateBlockRenderState {

    private let lock = NSLock()
    private let budget: Int
    private let alerter: StateBlockAlerter
    private let clock: () -> String

    /// 上一版**有效**块（渲染成功过、或重置出来的默认块）。
    private var lastValidBlock: StateBlock?
    private var lastValidText: String?
    /// 连续失败计数。成功即清零；**到 3 触发重置**，重置后清零（见 `degrade` 的说明）。
    private(set) var consecutiveFailures: Int = 0

    /// 连续失败到几次触发「重置默认状态 + 告警」（spec §8.3）。
    static let failureLimit = 3

    init(budget: Int = StateBlockBudget.defaultBudget,
         alerter: StateBlockAlerter = StateBlockStderrAlerter.shared,
         clock: @escaping () -> String = { StateBlockRenderer.nowRfc3339() }) {
        self.budget = budget
        self.alerter = alerter
        self.clock = clock
    }

    /// 上一版有效串（没有就是 nil）。给调用方自查「我手上是不是空容器」。
    var lastValid: String? {
        lock.lock(); defer { lock.unlock() }
        return lastValidText
    }

    /// **主入口，永不抛**：成功 → 正常串；失败 → 上一版有效块 / 默认块 + `degraded: true`。
    ///
    /// 传块（不是传串）是因为渲染层只负责「对象 → 串」这一段；事件更新是 app-core-2 的活。
    func render(_ block: StateBlock) -> StateBlockRenderResult {
        do {
            let text = try StateBlockRenderer.render(block, budget: budget)
            return commit(block: block, text: text)
        } catch let e as StateBlockRenderError where e.isVersionRejection {
            // 契约 §8：**v 不符 → 直接回退默认块**，不是「上一版有效块」——
            // 版本不认识就不该按本版语义解读任何字段，拿旧块接着用同样是错的。
            return resetToDefault(reason: e.description)
        } catch {
            return degrade(reason: (error as? StateBlockRenderError)?.description ?? "\(error)")
        }
    }

    /// 不受信 JSON 入口（外部块 / 落盘读回的块）。行为同 `render(_:)`，只是先过白名单与取值校验。
    func renderJSONObject(_ json: Any) -> StateBlockRenderResult {
        do {
            try StateBlockRenderer.validateWhitelist(json)
            var block = try StateBlockRenderer.block(fromJSONObject: json)
            if block.ts.isEmpty { block.ts = clock() }
            return try commitThrowing(block)
        } catch let e as StateBlockRenderError where e.isVersionRejection {
            return resetToDefault(reason: e.description)
        } catch {
            return degrade(reason: (error as? StateBlockRenderError)?.description ?? "\(error)")
        }
    }

    /// 回读（自检 / 落盘校验）。**不改状态**——读不该有副作用。
    func parse(_ rendered: String) -> StateBlock? {
        try? StateBlockRenderer.parse(rendered)
    }

    // MARK: 内部

    private func commitThrowing(_ block: StateBlock) throws -> StateBlockRenderResult {
        let text = try StateBlockRenderer.render(block, budget: budget)
        return commit(block: block, text: text)
    }

    private func commit(block: StateBlock, text: String) -> StateBlockRenderResult {
        lock.lock()
        lastValidBlock = block
        lastValidText = text
        consecutiveFailures = 0
        lock.unlock()
        return StateBlockRenderResult(text: text, block: block, degraded: false, alerts: [],
                                      tokens: StateBlockBudget.tokensOfRendered(text))
    }

    /// 一次失败：回退到**上一版有效块**；连续到 `failureLimit` 次则**重置默认 + 告警**。
    ///
    /// 重置后计数清零，于是破坏持续存在时的节律是「每 3 次失败告警一次」而不是「第 3 次之后每次都告警」。
    /// 这一点写进文档，因为两种读法都说得通，代码只能选一种。
    private func degrade(reason: String) -> StateBlockRenderResult {
        lock.lock()
        consecutiveFailures += 1
        let n = consecutiveFailures
        lock.unlock()

        var alerts = ["渲染失败（连续第 \(n) 次）：\(reason)"]

        if n >= Self.failureLimit {
            alerts.append("连续 \(n) 次失败 ≥ \(Self.failureLimit) → 重置为默认状态")
            return resetToDefault(reason: nil, extraAlerts: alerts)
        }

        // 回退到上一版有效块；**没有上一版**（首轮就坏）→ 契约 §4.2 的默认块兜底。
        if let text = lastValidText, let block = lastValidBlock {
            alerts.append("已回退上一版有效块（\(StateBlockBudget.tokensOfRendered(text)) token）")
            let result = StateBlockRenderResult(text: text, block: block, degraded: true, alerts: alerts,
                                                tokens: StateBlockBudget.tokensOfRendered(text))
            alerts.forEach { alerter.alert($0) }
            return result
        }
        alerts.append("容器内没有上一版有效块 → 用契约 §4.2 默认块兜底")
        return resetToDefault(reason: nil, extraAlerts: alerts)
    }

    /// 重置为默认块（契约 §4.2）+ 告警。`extraAlerts` 用于把「为什么重置」串起来。
    private func resetToDefault(reason: String?, extraAlerts: [String] = []) -> StateBlockRenderResult {
        var alerts = extraAlerts
        if let reason { alerts.append("重置原因：\(reason)") }

        let def = StateBlock.makeDefault(ts: clock())
        guard let text = try? StateBlockRenderer.render(def, budget: budget) else {
            // 连默认块都渲染不出来（只可能发生在把 budget 调到极小的时候）。
            // **仍然不抛**——返回空串 + 高音告警：宁可这一轮不注入状态块，也不能把对话打断。
            alerts.append("⚠️ 默认块也无法在预算 \(budget) 内渲染 → 本轮不注入状态块（返回空串）")
            alerts.forEach { alerter.alert($0) }
            return StateBlockRenderResult(text: "", block: def, degraded: true, alerts: alerts, tokens: 0)
        }

        lock.lock()
        lastValidBlock = def
        lastValidText = text
        consecutiveFailures = 0
        lock.unlock()

        alerts.forEach { alerter.alert($0) }
        return StateBlockRenderResult(text: text, block: def, degraded: true, alerts: alerts,
                                      tokens: StateBlockBudget.tokensOfRendered(text))
    }
}
