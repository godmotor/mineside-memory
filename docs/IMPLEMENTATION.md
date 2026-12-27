# 分模块实现说明

本文件逐块记录**当前实际实现**：文件位置、关键类型/函数、关键行为、测试覆盖和已知缺口。文件路径相对仓库根目录；`APP/Mineside/Cells/Memory/` 简写为 `Memory/`。

## 1. 词典与闭集资源

| 文件 | 关键实现 | 说明 |
|---|---|---|
| `Memory/slots_closed_set.tsv` | 34,854 行：`sid<TAB>label<TAB>domain` | `sid = aid.oid@qualifier`；闭集标签唯一（0 歧义） |
| `Memory/memory_slot_extensions.tsv` + `.manifest.json` | 355 行 `like/dislike @base` 扩展 | manifest 校验 format、count、attributes、源/输出 SHA-256 |
| `Memory/objects_taxonomy.tsv` | 222 个对象：`oid/label/kind/domain` | 组合式消解与类别查询 |
| `Memory/value_align.tsv` | 值→客体反查 | 例如 苦瓜→vegetable；当前六个存储副本为 5,112 行版本，`stores/knowledge/kb-pack` 为较新 32,094 行版本 |
| `Memory/causal_lexicon.tsv` | 1,005 条边 | `verb_object` 265、`object_verb` 20、`verb_object_compound` 22、`semantic_related` 698 |
| `Memory/profile_fields_v1.tsv` + `.manifest.json` | 928 个画像字段 | manifest format=2，绑定源槽位与输出 SHA-256 |
| `Memory/MemoryContext.swift: MemoryTaxonomy` | 单例加载、首字分桶、最长标签匹配、对象/值反查 | 资源缺失或校验失败 → `shared = nil`，`loadFailure` 记录原因；`resourceDirectory` 供验收台覆盖 |

生成与一致性来源：

- `APP/Tests/MemorySession/gen_memory_lexicon.py` 从 `DevelopTools/rag` 生成基础词典和 `memory_slot_extensions`；`run.sh` 用 `cmp` 逐字节校验。
- `DevelopTools/causal_lexicon.py` 生成 `causal_lexicon.tsv` 并校验。
- `DevelopTools/profile_catalog.py` 生成 `profile_fields_v1.tsv` 与 manifest；`DevelopTools/test_profile_catalog.py` 3 项测试。
- `DevelopTools/rag/` 保存闭集槽位/对象/值对齐的 Python 事实源（`factlib/taxonomy.py`、`factlib/schema.py`、`factlib/cardinality.py`、`ingest/resolve.py`、`data/value_pools.json`）。本仓库不包含该工具链的旧评测数据和虚拟环境。

## 2. 槽位消解与事实抽取

**文件**：`Memory/FactExtractor.swift`

### 2.1 `SlotResolver`

| 函数 | 行为 |
|---|---|
| `normalize(_:)` | 小写、去首尾空白、全角标点转半角 |
| `clauses(_:)` | 按标点切小句 |
| `isNegated(_:)` | 识别“不/没/别/并不…”；`不喜欢/不爱吃` 归为 dislike；`不是不喜欢` 弃权 |
| `attrKeywords` | 33 个 aid → 触发词（含 like_most/hate_most/like/dislike、习惯、时间阶段、能力等） |
| `objectSynonyms` | 客体词→oid；歧义词不收，避免塌键 |
| `attrHits` / `longestAttr` | 属性触发词匹配，带上下文护栏（如「爱」单字、「周末」「家人」等） |
| `objectHits` | 闭集对象标签 +1 分；前后字护栏；拒绝「无/没有/不含/非」前缀 |
| `resolve(_:tax:)` | 否定/英文偏好 → `exact`（最长标签）与 `compose`（属性×客体）取高分；组合必须回 `MemoryTaxonomy.lookup` 命中，否则弃权 |
| `bestCompose` / `qualifiedLookup` | 同小句内属性×客体生成槽位；先查 `aid.oid@qualifier` 再回退 `@base` |

### 2.2 `FactExtractor`

- 入口 `extract(_:speaker:)` 返回 `[Extracted]`，`Speaker` 为 `.user/.assistant`。`shouldSkip` 过滤问句、否定、假设/不确定句。
- `extractByLabel`：识别最长槽位标签，要求值紧跟判断词（是/就是/——/：等），通过 `isPlausibleValue` 校验。
- `extractByCompose`：第一人称主语约束 + 同小句属性/客体组合；支持「X 是我最喜欢的 Y」主语前置值与 `tax.object(ofValue:)` 值反查客体；区分 `bareAllowed` 与必须带谓语的高频偏好。
- 实体归属 `entityFor`：人名紧邻槽位 > 说话人（user→`user`，assistant→`selen`）。
- 置信度：exact 0.8（`——` 0.6）/ compose 0.6 / bare 0.55 / 兜底 0.5。
- **测试**：`ExtractorGrammarHarness.swift`（54 checks）、`SlotRulesHarness.swift`、`FamilyEventRecallHarness.swift`（83 checks）；`run.sh` 对拍 8 条。

## 3. 路由与事件抽取

**文件**：`Memory/MemoryRouter.swift`

### 3.1 `MemoryRouter`

- `Layer { fact, event, asset }`；`route(_:classifier:)` 为纯函数，无 IO/时钟/随机。
- 优先级：注入 classifier（仅反例自检）> attachment → asset > 闭集槽位对齐 → fact > 时间锚/事件帧 → event > 不入库。
- `Decision.reason` 可断言；生产恒 `classifier = nil`。

### 3.2 `EventExtractor`

- 时间锚：`anchors` 强锚（昨天/上周/小时候/…）；`weakAnchors` 弱锚（今天/最近/…）需与 `narrationVerbs + extraActions` 同现；英文按词界，中文按归一化子串。
- 四槽帧 `Frame{subject, action, object, condition}`：
  - `grammarFrame` → `chineseFrame` / `englishFrame`；
  - 中文动作按长降序匹配 `extraActions` / 动词表，排除名词化词（如「演唱会」「图书馆」）和「看到/遇到」类复合；
  - 宾语清洗 `chineseObjectNoise` / `chinesePrefixNoise` / `residual`；无宾语查 `chineseObjectlessPhrases` / `englishObjectlessVerbs`；
  - 条件 `conditionEvidence` 汇总时间锚、`timelessCues`、`permanentCues`、完成态（了/过/完/起来/下来 或 -ed/不规则过去式）；
  - `chineseResidualStop: Set<Swift.Character>` 避免 App 内 `Character` 模型类型遮蔽。
- 例外：`unanchoredAllowed = timeless || permanent || (aspect && objectless)`。
- `extractWithStatus(_:speaker:at:sourceTurn:)`：
  - `declarativeClauses` 按句末标点/换行切句，丢弃问句，不按逗号切；句长 4–240；
  - 首句成帧且（有锚或允许无锚）→ `.event(Event)`；否则有锚句 → `.pending(Pending{body, anchor, actor, sourceTurn, missing})`；
  - `eid` 由 actor/body/sourceTurn 哈希，`kind = anchor`，文本前缀「用户：/Selen：」。
- pending 窗口：`pendingWindowTurns = 3`；`MemoryContext` 最多保留 8 条；同 actor 新具体锚事件清旧 pending；`completePending` 拒绝带新锚句，缺 action/subject 允许下一轮任一成帧句补全，缺 object 要求单小句 ≤28 字、澄清开头、排除空泛词；合并文本截 240 字保留原锚。
- **测试**：`EventExtractionHarness.swift`（27 checks）、`SummaryRankingHarness.swift` 中 pending/分项用例、`ExtractorGrammarHarness.swift`（54 checks）。

## 4. 记忆上下文编排

**文件**：`Memory/MemoryContext.swift`

- `MemoryTaxonomy`（见 §1）。
- `MemoryPolicy`：`windowRounds = 8`、`summariesInBlock = 3`、`compactRetrieval = true`、`summarize = true`、`writeEvents = true`；`controlNoCompression`（关摘要与摘要块、窗口无限）用于长程上界对照。
- `MemoryContext`：
  - `init(characterId:options:policy:)`：先建目录；新角色先 `materializeFromTemplate` 从 `_dict_template_34854.db` 复制（checkpoint 后整文件复制），失败回退 `seedSlots`；之后才创建 `MemoryRetriever` / `FactExtractor`，避免空槽位。
  - `remember(...)`：见 ARCHITECTURE §3.1；返回写入事实条数；未写事实按 `UnmatchedReason` 记录（eventLayer/skipped/routedAway/noSlot）。
  - `sealOldRounds`：只处理整块窗口；新增摘要后 `deleteRounds(upTo:)`。
  - `summariesForBlock()`：取最新 `summariesInBlock` 条。
  - `preparePrompt(rounds:question:trace:)`：先 `retrieveContext(compact:)` → 立即读 `lastStats` → 再 `buildLayeredPrompt`；顺序不可穿插其他检索调用。
  - `retrievalBlock(for:)`、`imageEvidence(for:limit:)`、带 attachments 的 `remember` 重载（绑定附件、返回 facts/assets/clarify）。
- **测试**：`Harness.swift`、`LongRange.swift`、`NegativeProbes.swift`、`SummaryPromptBudgetHarness.swift`（11 checks）。

## 5. 存储与索引

**文件**：`Memory/MemoryStore.swift`

- SQLite schema 与版本链见 ARCHITECTURE §3.4。
- `upsertOutcome(...) -> WriteOutcome{fid, inserted, deduped, superseded, conflict, layer}`：先查同 `slot+entity` 的 `current`，旧值改 `superseded` 并写 `superseded_by`；INSERT 前判断 inserted/deduped；`ON CONFLICT(fid) DO UPDATE` 恢复 current；重写 FTS 文本。
- `canonical` 形如「用户：我…槽位是值」；`fid = "m" + hash(slot, entity, value, date)`，同日同值幂等，新日期新版本。
- `trigrams(_:)`：去标点 3-gram 去重（≤24）；超限用英文内容词（剥离停用词）+ CJK 段首/等距抽样补足。
- `search` / `searchEvents` / `searchSummaries`：`"g" OR "g"` 查 FTS5 `bm25()`，SQL 绑定参数；`expandedTerms` 用 `instr(lower(...))` 补充；失败路径有 LIKE 兜底；无稠密向量检索。
- `rounds`、`summaries`、`events`、`upsertSlots`、`importFacts`、`checkpoint` 等接口。
- `isoDate`/`isoStamp` 固定 Asia/Shanghai；WAL + NORMAL + busy timeout；所有访问在串行队列。
- **测试**：`QueryTrigramHarness.swift`（13 checks）、`Harness.swift` 中写入/版本链/负分支用例。

## 6. 摘要压缩

**文件**：`Memory/MemorySummarizer.swift`

- `windowRounds = 8`、`chunkRounds = 8`、`maxLineChars = 96`、`maxCharsPerSummary = 775`。
- `compress(_:existing:at:)` 仅新增整块摘要，`sid = s<from>_<to>`。
- `digest(_:maxLineChars:)`：轮次前缀 `turn U:` / `turn A:`；双侧预算各半、余量优先补用户；每行硬上限 96 字。
- `compact(_:budget:)`：确定性截断/摘录，优先保留内容词最多句或含 `digitRun` 的片段，恒定不超过预算。
- 纯函数不读时钟/不碰库。
- **测试**：`SummaryExtractionHarness.swift`（9 checks）、`SummaryPromptBudgetHarness.swift`（11 checks）、`LongRange.swift`（120 轮上界对照）。

## 7. 提示词与分层格式

**文件**：`Memory/MemoryPrompt.swift`

- `systemPrompt` 镜像 `selen_format.SYSTEM_PROMPT`；`emptyRetrieval = "（本轮无相关检索结果）"`；`temporalNote` 仅 superseded 命中时追加。
- `renderInput` / `renderRetrievalContent` 保持 Python 输入字节口径。
- `renderMemoryBlock(summaries:rounds:)`：`<摘要>` 行（`[第a-b轮] text`）+ 近窗原文；摘要为空退化旧口径。
- `layeredPromptParts` / `renderLayeredInput(stateBlock:)`：prefix/tail 切分在 `</记忆>\n` 后，允许状态块插入中间且前缀 hash 不变。
- `renderContextContentWithStats`：事实 200、事件 800、摘要 9,492 字符预算；摘要按密度选子集后按原排名输出；`summaryRenderText` 剥离连续轮次标记，非时间问句省略时间戳，无 CJK 问句压缩英文摘要；输出 trace 统计。
- **测试**：`SummaryPromptBudgetHarness.swift`（11 checks）、`Harness.swift` prompt 断言。

## 8. 检索、分项重排与紧凑档

**文件**：`Memory/MemoryRetriever.swift`（约 3,300 行）

关键入口与组件：

| 函数/类型 | 职责 |
|---|---|
| `Options` | `topK=5`, `overFetch=200`, `entityBoost=0.25`, `slotBoost=0.15`, `tokenBudget=200`, `relevanceGate=true` |
| `plan(_:)` | 解析实体、时间、属性、类别线索、客体，生成槽位候选（≤64） |
| `slotConstraint(_:)` | 最高分属性×客体 → `.none` / `.slot(sid)` / `.illegal` |
| `retrieve(_:topK:)` | 事实检索：BM25→RRF、主体/槽位/状态加权、topK；写 `lastStats` |
| `retrieveContext(...)` | 事实→闸门→事件→摘要→锚点回流；CJK 紧凑裁剪；写 `lastStats` |
| `retrieveEvents(...)` / `retrieveCJKEvents` | 事件检索、时间路准入、词干/摘要锚点/分项打分 |
| `retrieveSummaries(...)` | 摘要候选、说话人姓名/别名剔除、角色查询构造、重排与片段裁剪 |
| `rerankComponents(...)` | 词典分项最长匹配、标准形/变体、相邻邻接；用于事件/摘要 |
| `rerankScores(...)` | IDF 加权词面、行级覆盖、角色/时间/原因加分、分项与邻接融合 |
| `compactSummaryHits(...)` | 按 `turn U/A:` 片段打分取 ≤3 片段，拼 `selectedText` |
| `isBareMemoryQuestion(_:)` | 裸回顾问题（“我们上次聊过什么”）准入时间路；排除有自身话题的问题 |
| `membershipVeto(...)` | 仅计算并记录 trace，未作为硬拦截（避免误杀逐字标签题） |
| `neighborConflict(...)` | 阻止跨槽位/跨极性凑答案；`.category` 正面偏好例外 |
| `datedReportMonth(...)` | 允许“某月做过某事”的报告类叙事回退 |
| `buildRoleQuery(...)` | 从摘要行反推角色、主体、动作、客体、条件与变体 |

紧凑检索档（`compactRetrieval = true` 默认）：

- CJK 查询下事实只保留槽位约束或 ≤8 字短偏好，最多 2 条；
- 事件走 `rerankComponents` 过滤；`asksRecap` 时跳过硬过滤；无分项只留时间/回顾 1 条；有分项要求覆盖 ≥ `min(3, n)`；稀疏槽位回退 1 条；
- 摘要使用 `compactSummaryHits(...).prefix(3)`，`asksRecap` 时取摘要前缀 3 条（避免回顾问题被错误片段挤掉）；
- 英文/非 CJK 路径不启用该中文片段压缩。

负分支：事实/事件/摘要全空时返回空检索块 `MemoryPrompt.emptyRetrieval`，不借邻槽或无关经历凑答案。

**测试**：`SummaryRankingHarness.swift`（39 checks，含组件打分、pending、recap 回归）、`CausalLexiconHarness.swift`（43 checks）、`FamilyEventRecallHarness.swift`（83 checks）、`NegativeProbes.swift`、`Harness.swift` 17 节端到端。

## 9. 因果词表

**文件**：`Memory/CausalLexicon.swift`、`DevelopTools/causal_lexicon.py`

- `parse` 跳过注释/非法行，权重需 `(0,1]`；缺文件返回空表（降级）。
- `expandedTerms(for:limit:minimumWeight:)`：排除 `semantic_related`，命中任一端返两端按权重降序；单字源要求权重 1.0 + 安全边界（防「家」命中「家人」）；用于 FTS 字面补召回。
- `semanticExpandedTerms(for:limit:minimumWeight:hops:decay:minimumScore:)`：仅 `semantic_related`，无向邻接 BFS ≤2 跳，`score = base × weight × (hop ? 0.6 : 1)`，最小 0.35，最多 24 项；只用于重排/查询变体，不直接进 FTS。
- **测试**：`CausalLexiconHarness.swift`（43 checks）、`DevelopTools/test_causal_lexicon.py`。

## 10. 资产绑定与存储

**文件**：`Memory/AssetBinder.swift`、`Memory/AssetStore.swift`

- `AssetBinder.bind`：实体优先级（selfYou → selen 0.85；助手 0.9；多图 0.85；关系人宠物 0.85；显式宠物 0.95/人物 0.75；家养宠物 0.8+追问；代词继承 0.7；默认 user 0.5）；假设/否定/网图 0.35 + `needsClarify`。主题固定顺序 `topicOrder`；`identity/fact/behavior` 分线；`key="entityLabel【modality】"`，`indexLine` 入 FTS。
- `AssetStore`：独立 SQLite；`assets` / `asset_vec`（占位）/ `asset_feedback` / `asset_fts`；sha256 幂等；`add` 返回去重/新视角；`search` 剔除 `verdict='no'`；core 分 = entity 0.55（宠物同前缀 +0.15）+ topic 0.30，core≤0 直接排除；modality +0.10；FTS 名次分 `max(0, 0.20−0.004·rank)`；`retrievalBlock` 输出 `[图片证据]` 或空提示。
- **测试**：`Harness.swift` 图片不丢/视觉不支/路径错误等断言。

## 11. 画像体系

**文件**：`Memory/ProfileCatalog.swift`、`Memory/ProfileRegistry.swift`、`Memory/ProfileStore.swift`、`stores/ProfileAgent.swift`

- `ProfileCatalog.load(directory:)` / `loadFromBundle()`：校验 manifest（format=2、kind=profile_catalog、columns、count=928、source/output SHA-256）；逐行 6 列非空、id/label 唯一、`id==aid.oid@qualifier`。
- `ProfileRegistry.roleStore(for:)` / `userStore(for:)`：角色 `role_profile/<lowercase uuid>.sqlite3`，owner `role:<uuid>`；用户按 `sha256(normalized subject).prefix(32)`；拒绝 `role:` 作为用户主体；不解析跨渠道身份别名。
- `ProfileStore`：
  - schema format 4（支持从 v3 升级），`FULLMUTEX` + `NSRecursiveLock` + `BEGIN IMMEDIATE`；
  - 打开时校验 kind、owner、字段目录摘要；字段表与 `profile_fields_v1` 一致；
  - `ProfileSubject.normalize`（namespace:local，拒绝空白/冒号/unknown/unresolved/?/代词；`qq:` 仅数字去 `.0`，`qq:123.4` 拒绝）；
  - `ProfileValue.normalized()` 拒绝 literal 值中的人称代词（保守字符串闸门）；
  - `profile_records` 字段：subject/field_id/value_kind/value_text/source_id/source_quote/observed_at/observed_unix/previous_id/operation(set|add|replace|remove)/ordinal/target_id/agent_id/reason；CHECK 约束 remove/replace 必须带 target_id；唯一索引保证重放幂等/冲突拒绝；
  - `ProfileField.isList`：`like/dislike/good_at/bad_at/avoid` 及若干 plain/pref 为列表，其余单值；`write(values:)` 批量写，`lookupAll` 回放返回去重现行值，`lookup` 返回最近值；
  - `edit(...)`：`AgentEdit`（add 无 target、replace 单值带 target、remove 无值带 target）；`episode.source(messageID:quote:)` 要求 ≤10 条消息、引文逐字子串；
  - 时间按 `observed_unix, id` 重放；迟到旧事实只进历史并重连 `previous_id`；同 source 重放同一批次幂等，内容不同拒绝。
- `ProfileAgent.swift`：stdio JSON-RPC MCP（protocol 2024-11-05；initialize/tools/list/ping/tools/call），工具 `profile_lookup` / `profile_edit`；scope 只从 argv JSON 读取，`evidenceIDs` 可显式授权消息；edit 校验 agent/reason/quote/evidence；否则只读。编译命令见 README。
- **测试**：`APP/Tests/ProfileStoreHarness.swift`（73 checks + 10,000 行 catalog 压力）；`DevelopTools/test_profile_catalog.py`；`ProfileAgent.swift` 独立编译及 stdio 冒烟通过（`ProfileAgentHarness.swift` 需完整 App 的 `StdioMCPClient`，仅作参考保留）。
- **未接入**（务必区分）：聊天双写抽取、原始消息原句抽取/校验、语义分类器、IdentityRegistry 主身份解析、多人/关系人归属、角色包画像导入。

## 12. 追踪与指标

**文件**：`Memory/MemoryTrace.swift`、`Memory/MetricsRecorder.swift`、`Memory/MemoryInspector.swift`

- `MemoryTrace`：`memory_trace.jsonl` 六段 `in/extract/store/retrieve/prompt/gen`；`MemoryTraceLedger` 串行追加与读取；`MemoryContext.preparePrompt(...,trace:)` 填检索统计。
- `MetricsRecorder`：`metrics.jsonl` 记录 `ts/characterId/turn/backend/ttftMs/totalMs/chars/chunks/memoryEnabled/memoryFacts/retrievalHits/cancelled/error`；`summary()` 汇总与 `percentile`。
- `MemoryInspector.snapshot(characterId:)`：只读快照（行数、最近事实/事件/摘要等）。

## 13. 共享知识包（`stores/knowledge/kb-pack`）

- `kb-pack`：闭集槽位/对象分类/值对齐的先验知识包，`kb.py` 纯 stdlib 自检；`gen_pack.py` 生成 `tree.json` / `manifest.json`。注意其 `value_align.tsv` 为 32,094 行较新版本，而 `APP/Mineside/Cells/Memory/value_align.tsv` 当前为 5,112 行；两边版本统一列入 TODO。
- 独立文档知识服务（原 `kb-service` / `kb-mcp`）与离线 `rag/` 知识库不在本仓库范围；本仓库不包含任何知识库外部评测结果或对比数据。

## 14. 离线实验与辅助工具

| 文件 | 作用 | 状态/结果 |
|---|---|---|
| `DevelopTools/word_network_pilot.py` | Qwen4 词网关系提议 pilot（CLI `--qwen4` 可选依赖 `memory6_pipeline.py` 的教师协议） | 65 词义节点/110 总节点/44 候选/4 同义/48 近义/65 上位；权重合规，但存在明显语义误判，未接入生产 |
| `DevelopTools/memory6_pipeline.py` | 离线语料/教师协议辅助模块 | 非生产记忆写入；仅作为 pilot CLI 依赖保留 |
| `word-network/word_index.c` + `test_word_index.c` | C11 位前缀 trie（中/日/英，wordform/lemma/reading/alias） | `make test` 通过；仅索引实现与测试 |
| `word-network/verify_euler_taxonomy_l2.py` | L2 分类学草稿校验与外部 Heart replay fixture 生成 | 仅研究工具；运行时无欧拉图自纠错 |
| `DevelopTools/locomo_swift_eval.py`、`run_locomo_swift_eval.py`、`LoCoMoSwiftReplay.swift` | LoCoMo 回放与证据命中评分 | 评测数据不随仓库分发；需要本地提供 LoCoMo 输入 |
| `scripts/verify-memory-tiers.sh` | 同槽位严格档 vs 改写档不退化回归 | 依赖 MemorySession 编译清单 |

## 15. 测试矩阵（本地命令）

| 套件 | 命令 | 最近结果 |
|---|---|---|
| 会话记忆完整验收 | `bash APP/Tests/MemorySession/run.sh` | 197 checks / 0 fail（本仓库暂存目录实测通过） |
| 画像存储 | 见 README §2 | 73 checks + catalog_stress=10000 |
| 画像 Agent | 编译 `APP/Mineside/Cells/Memory/Profile{Catalog,Registry,Store}.swift` + `stores/ProfileAgent.swift` | 编译通过；stdio 冒烟 add+lookup 通过；完整验收需 `StdioMCPClient` |
| Python 词表/规则 | `PYTHONPATH=DevelopTools python3 -m unittest test_causal_lexicon test_profile_catalog test_word_network_pilot test_memory_slot_rules` | 15 tests OK（独立仓库实测） |
| 共享知识包 | `cd stores/knowledge/kb-pack && python3 kb.py` | 调研时自检通过 |
| 词网 C 索引 | `cd word-network && make test` | PASS（调研时运行） |
