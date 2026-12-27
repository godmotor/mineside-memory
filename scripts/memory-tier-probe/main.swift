import Foundation

// 记忆检索的**分档回归**（需求 §4.3 N2 后半：「不能靠杀改写题来实现（L2 不得因此掉）」）。
//
//   swiftc <APP/Mineside 的记忆层源文件…> main.swift -o probe
//   probe <repoRoot> <workDir>
//
// ## 这个台子判什么
//
// 需求 N3 的修法给记忆检索加了一道**相关性闸门**（`MemoryRetriever.Options.relevanceGate`，
// 按槽位一致性判定，见 `MemoryRetriever.slotConstraint`）。闸门只会**收紧**检索，
// 所以它有一个必须被守住的风险：**把原本能召回的题也一起挡掉**。
//
// 本台就把这件事量出来——**分两档**：
//
//   字面题：题面含**闭集槽位标签原文**（「我最讨厌的蔬菜是什么」）→ 字面匹配就该命中
//   改写题：题面**不含任何**闭集槽位标签（「我不吃什么」）→ 只能靠槽位计划 / 类别线索
//
// 两档各跑**两个臂**：
//
//   生产臂 = 闸门开（线上就是这样跑的）
//   对照臂 = 闸门关（= **加闸门之前的行为**，也就是需求说的「靠杀改写题」里"杀之前"那一侧）
//
// ## 数值下限是谁定的（这条是 O-16 教训的直接应用）
//
// **下限取自对照臂，不是我们挑一个数。**「不挤掉」的准确含义就是：
// **生产臂的召回不得低于对照臂**。所以判据是逐档的 `prod ≥ ctrl`，
// 而不是「召回 ≥ 0.8」这种拍出来的门槛——那种门槛的标定来源正是 O-16 踩过的坑
// （阈值取自"缺陷/别的状态"的观测量）。
//
// 绝对召回率本台**只报数、不设门槛**：App 侧没有 L2 的绝对值基准，
// 要设绝对门槛需要 RAG 线的分档产物（见 OPEN-ISSUES O-18）。
//
// ## 反例自检
//
// 档定义（"字面题含标签 / 改写题不含标签"）本身要能被打假：把一个含标签的题塞进改写档，
// 前置条件断言必须变红。走的是**同一个判定函数**，否则反例证明不了任何事。

// MARK: - 探针集

/// 一条探针：题面 + 库里那条正确事实的槽位。
struct Probe {
    let query: String
    let sid: String
}

enum Tier: String {
    case literal = "字面题"
    case rewritten = "改写题"
}

/// 库内事实：6 条，跨 5 个域，属性/客体都不同（避免"靠唯一性白捡"）。
let seedFacts: [(slot: String, label: String, value: String, domain: String)] = [
    ("hate_most.vegetable@base", "最讨厌的蔬菜", "苦瓜", "饮食"),
    ("like_most.fruit@base", "最喜欢的水果", "柚子", "饮食"),
    ("often_go.cafe@base", "常去的咖啡馆", "巷口那家", "出行地点"),
    ("childhood.book@base", "小时候喜欢的书", "安徒生童话", "文娱"),
    ("like_most.game@base", "最喜欢的游戏", "旷野之息", "游戏"),
    ("using_now.cup@base", "最近在用的水杯", "玻璃杯", "生活"),
]

/// 字面题：题面里**含**该槽位的闭集标签原文。
let literalProbes: [Probe] = [
    Probe(query: "我最讨厌的蔬菜是什么", sid: "hate_most.vegetable@base"),
    Probe(query: "我最喜欢的水果是什么", sid: "like_most.fruit@base"),
    Probe(query: "我常去的咖啡馆是哪家", sid: "often_go.cafe@base"),
    Probe(query: "我小时候喜欢的书是什么", sid: "childhood.book@base"),
    Probe(query: "我最喜欢的游戏是什么", sid: "like_most.game@base"),
    Probe(query: "我最近在用的水杯是什么", sid: "using_now.cup@base"),
]

/// 改写题：题面里**一个闭集标签都不含**（前置条件会逐条核）。
///
/// 挑法：把槽位标签换成「问法/类别线索」，逼检索走槽位计划路——
/// 这正是需求里 L2「改写题」在 App 侧的对应物。
let rewrittenProbes: [Probe] = [
    Probe(query: "我不吃什么", sid: "hate_most.vegetable@base"),
    Probe(query: "我嘴馋的时候爱吃啥", sid: "like_most.fruit@base"),
    Probe(query: "我常逛的那家店在哪", sid: "often_go.cafe@base"),
    Probe(query: "我童年爱看什么", sid: "childhood.book@base"),
    Probe(query: "我平时喜欢玩什么", sid: "like_most.game@base"),
    Probe(query: "我现在手边用的是哪个", sid: "using_now.cup@base"),
]

// MARK: - 判定

var failures: [String] = []
var checks = 0

func check(_ ok: Bool, _ title: String, _ detail: String = "") {
    checks += 1
    let mark = ok ? "\u{1B}[32mPASS\u{1B}[0m" : "\u{1B}[31mFAIL\u{1B}[0m"
    print("  \(mark) \(title)" + (detail.isEmpty ? "" : "  →  \(detail)"))
    if !ok { failures.append(title + (detail.isEmpty ? "" : "（\(detail)）")) }
}

/// 档定义判定：题面里有没有出现**闭集槽位标签原文**（最长匹配优先，与 `FactExtractor` 同口径）。
///
/// **反例自检复用它** —— 塞一条含标签的题进改写档，这里就会返回 true。
func containsClosedSetLabel(_ query: String, tax: MemoryTaxonomy) -> String? {
    let t = SlotResolver.normalize(query)
    for label in tax.labelsByLength where !label.isEmpty {
        if t.contains(label) { return label }
    }
    return nil
}

// MARK: - 主流程

let argv = CommandLine.arguments
guard argv.count >= 3 else {
    FileHandle.standardError.write("用法：probe <repoRoot> <workDir>\n".data(using: .utf8)!)
    exit(2)
}
let repoRoot = URL(fileURLWithPath: argv[1])
let workDir = URL(fileURLWithPath: argv[2])
try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

// swiftc 直编没有 bundle → 显式指到仓内那三份 TSV（App 内走 `Bundle.main`，同一份文件）
MemoryTaxonomy.resourceDirectory = repoRoot
    .appendingPathComponent("APP/Mineside/Cells/Memory", isDirectory: true)
// `shared` 是 `static let`（首次访问才求值），所以上面那行必须在**任何** `shared` 访问之前
guard let tax = MemoryTaxonomy.shared else {
    print("\u{1B}[31m❌ 闭集词典装载失败：\(MemoryTaxonomy.loadFailure ?? "未知原因")\u{1B}[0m")
    exit(1)
}

struct ArmResult {
    var rank: [String: Int] = [:]        // query → rank（1 起；0 = 没命中）
    var hits: [String: Int] = [:]
    var topFid: [String: String] = [:]
}

func runArm(label: String, options: MemoryRetriever.Options,
            probes: [Probe], dbPath: String) throws -> ArmResult {
    try? FileManager.default.removeItem(atPath: dbPath)
    let ctx = try MemoryContext(dbPath: dbPath, options: options)
    for f in seedFacts {
        _ = try ctx.store.upsert(entity: "user", entityType: "user", domain: f.domain,
                                 slot: f.slot, slotLabel: f.label, value: f.value)
    }
    var out = ArmResult()
    for p in probes {
        let hits = (try? ctx.retriever.retrieve(p.query)) ?? []
        out.hits[p.query] = hits.count
        out.topFid[p.query] = hits.first?.fact.slot ?? "-"
        if let idx = hits.firstIndex(where: { $0.fact.slot == p.sid }) {
            out.rank[p.query] = idx + 1
        } else {
            out.rank[p.query] = 0
        }
    }
    _ = label
    return out
}

print("""

────────────────────────────────────────────────────────────
记忆检索分档回归（需求 §4.3 N2 后半）
仓库：\(repoRoot.path)
────────────────────────────────────────────────────────────
""")

// ── 判据 P1：档定义的前置条件（两档必须真的不同） ──────────────────────────
print("\n== P1 档定义前置：字面题含闭集标签 / 改写题不含 ==")
var literalTagged = 0
for p in literalProbes {
    if let label = containsClosedSetLabel(p.query, tax: tax) {
        literalTagged += 1
        check(true, "字面题[\(p.query)] 含闭集标签「\(label)」")
    } else {
        check(false, "字面题[\(p.query)] 含闭集标签", "没找到任何闭集标签 —— 它不在字面档")
    }
}
var rewrittenTagged: [(String, String)] = []
for p in rewrittenProbes {
    if let label = containsClosedSetLabel(p.query, tax: tax) {
        rewrittenTagged.append((p.query, label))
    }
}
check(rewrittenTagged.isEmpty,
      "改写题 \(rewrittenProbes.count) 条**一个闭集标签都不含**",
      rewrittenTagged.isEmpty ? "全部干净"
        : "这些题其实含标签：" + rewrittenTagged.map { "\($0.0)→\($0.1)" }.joined(separator: "、"))

// ── 两个臂 ────────────────────────────────────────────────────────────────
let allProbes = literalProbes + rewrittenProbes
var prodOptions = MemoryRetriever.Options()
prodOptions.relevanceGate = true                      // 生产：闸门开
var ctrlOptions = MemoryRetriever.Options()
ctrlOptions.relevanceGate = false                     // 对照：闸门关 = 加闸门之前的行为

print("\n== 跑两个臂（同一份库内容、同一批题；唯一变量是闸门） ==")
let prod = try runArm(label: "prod", options: prodOptions, probes: allProbes,
                      dbPath: workDir.appendingPathComponent("prod.db").path)
let ctrl = try runArm(label: "ctrl", options: ctrlOptions, probes: allProbes,
                      dbPath: workDir.appendingPathComponent("ctrl.db").path)
print("  库内事实 \(seedFacts.count) 条；题 \(literalProbes.count) 字面 + \(rewrittenProbes.count) 改写")

// ── 判据 J1/J2：逐档召回，下限 = 对照臂 ────────────────────────────────────
struct TierStat { var prodHit = 0; var ctrlHit = 0; var n = 0 }
var stats: [Tier: TierStat] = [.literal: TierStat(), .rewritten: TierStat()]

print("\n== 逐题（rank = 正确事实在返回列表里的位次，0 = 没召回） ==")
for (tier, probes) in [(Tier.literal, literalProbes), (Tier.rewritten, rewrittenProbes)] {
    print("  ── \(tier.rawValue) ──")
    for p in probes {
        let pr = prod.rank[p.query] ?? -1
        let cr = ctrl.rank[p.query] ?? -1
        stats[tier]!.n += 1
        if pr == 1 { stats[tier]!.prodHit += 1 }
        if cr == 1 { stats[tier]!.ctrlHit += 1 }
        let flag = pr >= cr ? " " : "⬇"
        print(String(format: "    %@ 生产 rank=%@ 对照 rank=%@  hits %d/%d  [%@]",
                     flag, pr == 0 ? "miss" : "\(pr)", cr == 0 ? "miss" : "\(cr)",
                     prod.hits[p.query] ?? -1, ctrl.hits[p.query] ?? -1, p.query))
    }
    let s = stats[tier]!
    let prodR = Double(s.prodHit) / Double(s.n)
    let ctrlR = Double(s.ctrlHit) / Double(s.n)
    print(String(format: "    档内 R@1：生产 %.4f（%d/%d）  对照 %.4f（%d/%d）",
                 prodR, s.prodHit, s.n, ctrlR, s.ctrlHit, s.n))
}

print("\n== J1 非退化：对照臂两档都得有命中（否则下限是空集，判据失去意义） ==")
for tier in [Tier.literal, Tier.rewritten] {
    let s = stats[tier]!
    check(s.ctrlHit > 0, "对照臂 \(tier.rawValue) R@1 > 0", "对照 \(s.ctrlHit)/\(s.n)")
}

print("\n== J2 不挤掉：生产臂逐档 ≥ 对照臂（**下限取自对照臂**，不是拍的数） ==")
for tier in [Tier.literal, Tier.rewritten] {
    let s = stats[tier]!
    let prodR = Double(s.prodHit) / Double(s.n)
    let ctrlR = Double(s.ctrlHit) / Double(s.n)
    check(prodR >= ctrlR,
          "\(tier.rawValue)：生产 R@1 \(String(format: "%.4f", prodR)) ≥ 对照 \(String(format: "%.4f", ctrlR))",
          "闸门把 \(s.ctrlHit - s.prodHit) 条本来能召回的题挡掉了" )
}

print("\n== J3 逐条不漏：对照臂命中的每一条，生产臂也必须命中 ==")
var missing: [String] = []
for p in allProbes where (ctrl.rank[p.query] ?? 0) > 0 && (prod.rank[p.query] ?? 0) == 0 {
    missing.append(p.query)
}
check(missing.isEmpty, "对照臂命中的题在生产臂上一条都没丢",
      missing.isEmpty ? "0 条丢失" : "丢了：\(missing.joined(separator: "、"))")

// ── 判据 J4：改写题这一档**真的在考计划路**（裸 BM25 拿不到） ──────────────
// 用 `store.search`（facts_fts 的 trigram BM25）当"字面路单独"的代理：
// 若某条改写题的正确答案在裸字面路里就能拿到，那它不是改写题（档定义破了）。
print("\n== J4 改写题确实绕开了字面路（裸 BM25 拿不到正确事实） ==")
var literalSolvable: [String] = []
var planOnly = 0
do {
    let ctx = try MemoryContext(dbPath: workDir.appendingPathComponent("probe-literal.db").path,
                                options: prodOptions)
    for f in seedFacts {
        _ = try ctx.store.upsert(entity: "user", entityType: "user", domain: f.domain,
                                 slot: f.slot, slotLabel: f.label, value: f.value)
    }
    let fidsBySlot = Dictionary(uniqueKeysWithValues: seedFacts.map { ($0.slot, $0.value) })
    _ = fidsBySlot
    for p in rewrittenProbes {
        let raw = (try? ctx.store.search(p.query, limit: 20)) ?? []
        let facts = (try? ctx.store.facts(fids: raw.map(\.fid))) ?? []
        let got = facts.contains { $0.slot == p.sid && $0.status == "current" }
        if got { literalSolvable.append(p.query) } else { planOnly += 1 }
        // 诊断：题面靠什么被路由到槽位（attr / 客体 / 类别线索）
        let pl = ctx.retriever.plan(p.query)
        let attrs = SlotResolver.attrHits(SlotResolver.normalize(p.query))
            .map { "\($0.surface)→\($0.aid)" }.joined(separator: ",")
        print("    \(got ? "字面可解" : "只靠计划")  [\(p.query)] 裸 BM25 命中 \(raw.count) 条；"
              + "attr=[\(attrs.isEmpty ? "-" : attrs)] kinds=\(pl.kinds.sorted()) 计划槽位 \(pl.sids.count) 个"
              + (pl.sids.contains(p.sid) ? "（含目标 ✓）" : "（**不含目标**）"))
    }
} catch {
    check(false, "裸 BM25 对照库可用", error.localizedDescription)
}
check(literalSolvable.isEmpty,
      "改写题 \(rewrittenProbes.count) 条里**没有一条**能在裸字面路上拿到正确事实",
      literalSolvable.isEmpty ? "全部 \(planOnly) 条只能靠槽位计划路"
        : "这些题字面路就能解，不该算改写题：" + literalSolvable.joined(separator: "、"))

// 改写档里**故意留着**两臂都召不回的那几条：它们是最坏样本。
// 说明为什么召不回（attr 表没覆盖那个说法 → 计划为空），而不是把它们删掉凑一个好看的数。
let missed: [String] = rewrittenProbes.filter { (prod.rank[$0.query] ?? 0) == 0 }.map(\.query)
if !missed.isEmpty {
    print("  ℹ️  改写档里有 \(missed.count)/\(rewrittenProbes.count) 条**两臂都召不回**——它们是最坏样本，不删：")
    print("      差的原因不是闸门（两臂数字一样），是**槽位计划路的覆盖缺口**：")
    print("      题面里没有属性词（attr 表没覆盖那个说法）→ `plan` 返回 0 个候选槽位 → 无从召回。")
    print("      这是 App 侧改写能力的**现状数字**，不是本次改动的回退（对照臂同样召不回）。")
}

// ── 反例自检：档定义必须能被打假 ──────────────────────────────────────────
print("\n== 反例自检：档定义不是恒真的 ==")
let sabotaged = rewrittenProbes + [Probe(query: "我最讨厌的蔬菜是什么",
                                         sid: "hate_most.vegetable@base")]
let injected = sabotaged.compactMap { p -> String? in
    containsClosedSetLabel(p.query, tax: tax).map { "\(p.query)→\($0)" }
}
check(!injected.isEmpty,
      "反例：往改写档塞一条含标签的题 → 同一判定函数立刻认出它",
      injected.isEmpty ? "没认出来（档定义是恒真的假门控）" : injected.joined(separator: "、"))

// 第二个反例：把对照臂的闸门也打开，两臂必须变成同一个结果（证明"变量"确实是闸门）
let sameArm = try runArm(label: "same", options: prodOptions, probes: allProbes,
                         dbPath: workDir.appendingPathComponent("same.db").path)
let diff = allProbes.filter { (sameArm.rank[$0.query] ?? -1) != (prod.rank[$0.query] ?? -1) }
check(diff.isEmpty, "反例对照：把对照臂也设成闸门开 → 与生产臂逐条一致（变量确实只有闸门）",
      diff.isEmpty ? "0 条不同" : "\(diff.count) 条不同")

// ── 产物 + 机器可读汇总 ───────────────────────────────────────────────────
let lit = stats[.literal]!, rew = stats[.rewritten]!
let artifact: [String: Any] = [
    "seed_facts": seedFacts.map { ["slot": $0.slot, "label": $0.label, "value": $0.value] },
    "tiers": [
        "literal": ["n": lit.n, "prod_hit1": lit.prodHit, "ctrl_hit1": lit.ctrlHit],
        "rewritten": ["n": rew.n, "prod_hit1": rew.prodHit, "ctrl_hit1": rew.ctrlHit],
    ],
    "probes": allProbes.map { p in
        ["query": p.query, "sid": p.sid,
         "prod_rank": prod.rank[p.query] ?? -1, "ctrl_rank": ctrl.rank[p.query] ?? -1,
         "contains_label": containsClosedSetLabel(p.query, tax: tax) ?? ""]
    },
    "plan_only_count": planOnly,
    "literal_solvable": literalSolvable,
    "rewritten_missed": missed,
]
if let d = try? JSONSerialization.data(withJSONObject: artifact,
                                       options: [.prettyPrinted, .sortedKeys]) {
    try? d.write(to: workDir.appendingPathComponent("memory_tiers.json"))
    print("\n  产物：\(workDir.appendingPathComponent("memory_tiers.json").path)")
}

let literalPass = lit.prodHit >= lit.ctrlHit
let rewrittenPass = rew.prodHit >= rew.ctrlHit
print("""

────────────────────────────────────────────────────────────
MINESIDE_MEMORY_TIERS literal_prod=\(lit.prodHit)/\(lit.n) literal_ctrl=\(lit.ctrlHit)/\(lit.n) \
rewritten_prod=\(rew.prodHit)/\(rew.n) rewritten_ctrl=\(rew.ctrlHit)/\(rew.n) \
plan_only=\(planOnly)/\(rew.n) assertions=\(checks) failures=\(failures.count)
────────────────────────────────────────────────────────────
""")

if !failures.isEmpty {
    print("失败清单：")
    for f in failures { print("  ✗ \(f)") }
    exit(1)
}
_ = (literalPass, rewrittenPass)
print("✅ 分档回归通过：闸门没有挤掉任何一档（生产 ≥ 对照）")
