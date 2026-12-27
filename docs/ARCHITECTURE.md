# Mineside Memory 架构设计

## 1. 定位与设计原则

Mineside Memory 面向角色对话场景的**端侧长期记忆**。核心假设：

1. **确定性可复现**：写入、摘要、检索、重排全部由规则和词表完成，不调用 LLM、不做 embedding；同样输入得到同样结果。没有模型调用 token 成本。
2. **每角色隔离**：每个角色一个记忆 SQLite 文件和一个资产 SQLite 文件；`characterId` 不写入行，由文件边界保证隔离。
3. **可回查、可解释**：画像记录保留原句、来源 ID、版本链；记忆写入保留有效时间、规范文本和来源轮次；检索结果可追溯到 FTS/槽位/分项得分。
4. **宁可少记，不编造**：闭集槽位找不到就弃权；事件信息不足进 pending 等待窗口；负分支返回“本轮无相关检索结果”。
5. **长程有界**：旧轮次确定性压缩为摘要并删除原文 `rounds`；提示词只带近窗口原文和固定条数摘要，块大小不随总轮数增长。

## 2. 总体架构（当前实现）

```mermaid
flowchart TB
    U["对话输入<br/>user / assistant"] --> R["MemoryRouter<br/>分层路由"]
    R -->|附件| A["AssetBinder → AssetStore<br/>图片绑定/检索"]
    R -->|事实句| F["FactExtractor / SlotResolver<br/>闭集槽位抽取"]
    R -->|事件句| E["EventExtractor<br/>四槽语法 + 例外 + pending"]
    F --> MS["MemoryStore (SQLite)<br/>facts / events / summaries / rounds"]
    E --> MS
    MS --> SM["MemorySummarizer<br/>每 8 轮确定性摘录"]
    SM --> MS
    Q["问题"] --> MR["MemoryRetriever<br/>查询计划 / 槽位闸门 / CJK 分项重排 / 紧凑档"]
    MS --> MR
    CL["CausalLexicon + Taxonomy<br/>因果词表 / 对象分类 / 闭集"] -.扩展与重排.-> MR
    MR --> MP["MemoryPrompt<br/>记忆块 + [检索结果] + [问题]"]
    MP --> LLM["下游模型（不在本仓库）"]
    PS["ProfileStore<br/>角色/用户画像独立 SQLite"] --> PA["ProfileAgent MCP<br/>lookup / edit"]
    PA --> PS
    MT["MemoryTrace / MetricsRecorder<br/>六段埋点与逐轮指标"] -.观测.-> MS
```

当前实现由**单元格（Cells/Memory 下的 Swift 文件）+ 独立画像子系统**组成。目标中的四模块运行时（TextDecoder / SlotEncoder / StructuredEncoder / MemoryEngine）只是未来重构方向，见 §10。

## 3. 记忆写入链路

### 3.1 一轮写入的生命周期

入口：`MemoryContext.remember(userText:replyText:turn:classifier:recordedAt:)`（`APP/Mineside/Cells/Memory/MemoryContext.swift`）。

1. 轮号取 `store.nextTurn()`（持久化在 `meta.turn_count`，重启不归零）；清理超过 3 轮的 pending 事件。
2. 原文先写入 `rounds(turn, user_text, assistant_text)`，作为摘要层的输入。
3. 用户文本与助手回复分别进入 `FactExtractor.extract` 和 `EventExtractor.extractWithStatus`。
4. 抽取结果经 `MemoryRouter.route` 三层互斥判定：`asset > fact > event > 不入库`。事实句只落 `facts`，经历句只落 `events`；如果一句无锚事件包含已经抽取的事实值，放弃事件写入，防止同句串层。
5. 事实写入 `MemoryStore.upsertOutcome`：同 `slot+entity` 的旧 `current` 改为 `superseded` 并写 `superseded_by` 指向新 `fid`；同日同值幂等重写不产生新行；FTS 同步重写。
6. 事件写入 `MemoryStore.upsertEvent`：`eid` 由 actor/body/sourceTurn 哈希；没有时间锚的低信息量事件不落库，进入内存 `pendingEvents`。
7. 写完后执行 `sealOldRounds`：把离开近窗口的整块 8 轮压成摘要，随后从 `rounds` 删除这些轮次原文。只新增摘要，不重写已落库摘要。

### 3.2 事实抽取（`FactExtractor.swift`）

- `SlotResolver` 是闭集槽位的唯一入口：`normalize` → 否定判断 → 英文偏好快捷路径 → exact（最长闭集标签）与 compose（同小句“属性词 × 客体词”回闭集查表）取高分，未命中即弃权。
- 属性词表 `attrKeywords`（33 个 aid）与客体同义词 `objectSynonyms` 必须与 `DevelopTools/rag/ingest/resolve.py` 同源；`run.sh` 通过 8 条 `resolve_slot` 对拍校验 Swift/Python 一致。
- `FactExtractor` 仅处理陈述句：过滤问句、否定/不确定/假设句、超长句（>120 字）；逐句提取 `extractByLabel`（标签后紧跟判断词 + 合理值）或 `extractByCompose`（第一人称主语约束 + 值清洗）。值长度默认 2–12 字（引号内 1–24 字），拒绝代词、量词开头、叠字等。
- 值扩展：`MemoryTaxonomy` 加载 `slots_closed_set.tsv`（34,854 基础槽位）、`memory_slot_extensions.tsv`（355 个普通 `like/dislike` 槽位，SHA 校验）、`objects_taxonomy.tsv`（222 客体）、`value_align.tsv`（值→客体反查）。任一资源缺失或 manifest 校验失败，`MemoryTaxonomy.shared` 为 `nil`，记忆层整体降级为弃权，不影响聊天主链路。

### 3.3 事件语法与 pending 窗口（`MemoryRouter.swift`）

`EventExtractor` 将经历句解析为四个槽位 `Frame{subject, action, object, condition}`：

| 槽位 | 来源 | 关键规则 |
|---|---|---|
| subject 主体 | 主语标记/默认 speaker | 寒暄语气词、纯连接词视为缺主语 |
| action 动作 | 动词词表与长降序匹配 | 屏蔽“演唱会/图书馆”等名词与“看到/遇到”类复合 |
| object 客体 | 动作后的名词短语 | 清洗虚词/限定语；无宾语查无宾语短语/动词表 |
| condition 条件 | 时间锚、永恒/永久线索、完成态 | 时间锚可为空；了/过/完/起来/下来/-ed/不规则过去式算完成态 |

**时间锚**：强锚（昨天/上周/小时候/…）直接成立；弱锚（今天/最近/today/…）必须和叙述动词同时出现。**成立条件**：

```text
有锚 || 永恒/永久陈述 || (完成态 && 允许无宾语)
```

自足不及物动作（如“我洗完澡了”）和永恒/永久陈述（如“我喜欢读书”“我家在上海”）可无时间锚或无宾语；不满足条件但有时间锚的句子进入 pending。

**pending 窗口**：`pendingWindowTurns = 3`（`MemoryContext` 清理超期项，最多 8 条）。

- 同 actor 出现新的具体锚事件时，清掉旧的 pending 候选。
- 缺 action/subject：下一轮（最多 1 轮后）任一可成帧句可补全。
- 缺 object：要求澄清对象是单小句 ≤28 字、以澄清提示开头、排除应答/空泛词；取 ≥2 字的澄清宾语。
- 合并后文本截到 240 字并保留原时间锚。

### 3.4 存储与版本链（`MemoryStore.swift`）

单文件 SQLite，WAL + `synchronous=NORMAL` + `busy_timeout=3000`，串行队列保护。

| 表 | 关键列/索引 | 说明 |
|---|---|---|
| `facts` | `fid, entity, entity_type, domain, slot, slot_label, value, status, valid_from, superseded_by, canonical, statements`；slot/entity/status 索引 | 同 `slot+entity` 只有一个 `current`；历史值保留 |
| `facts_fts` | FTS5 `fid UNINDEXED, text, tokenize='trigram'` | 中英文子串检索无需分词依赖 |
| `slots` | `sid, label, domain` | 新角色库由 `_dict_template_34854.db` 模板复制，失败回退 `seedSlots` |
| `events` | `eid, at, actor, text, source_turn, kind, embedding BLOB NULL` | `embedding` 仅为预留列，当前检索走 BM25 |
| `events_fts` | FTS5 trigram | 事件检索 |
| `summaries` | `sid, at, from_turn, to_turn, covers_turns, text` | `sid = s<from>_<to>` |
| `summaries_fts` | FTS5 trigram | 摘要检索 |
| `rounds` | `turn PRIMARY KEY, user_text, assistant_text` | 摘要输入；封存后删除 |
| `meta` | `key, value` | 持久化轮号等 |

查询扩展：`MemoryStore.trigrams` 去重滑窗 3-gram（≤24），超限时用英文内容词与 CJK 段抽样补足；`expandedTerms`（因果词表）用 `instr(lower(...))` 字面补召回，置于 BM25 名次之后，不改变 FTS 主排序。

### 3.5 摘要压缩（`MemorySummarizer.swift`）

纯函数，不读时钟、不碰数据库。

- 常量：`windowRounds = 8`、`chunkRounds = 8`、`maxLineChars = 96`、`maxCharsPerSummary = 8*96+7 = 775`。
- `compress(rounds, existing, at)` 只处理 `coveredTo < round <= last - windowRounds` 的整块 8 轮，避免对已落库文本二次改写；返回新 `Summary`。
- `digest` 按轮拼 `turn U:...` / `A:...` / `U:... A:...`；双侧预算各半，余额优先补用户；`compact` 优先保留含数字的片段或内容词最多的非 CJK 句子。
- 结果：摘要行数从 0 随轮数线性增长，但 `<记忆>` 块只取最近 3 条摘要 + 最近 8 轮原文，长程块大小有界（验收台以 120 轮对照验证，见 EVALUATION）。

## 4. 检索、重排与提示词

### 4.1 分层检索（`MemoryRetriever.swift`）

入口 `retrieveContext(query, eventLimit:summaryLimit:compact:)`。顺序：

1. **事实检索 `retrieve`**：`store.search` 取 BM25 候选，RRF 名次分；`plan(query)` 解析主体、时间、属性/客体/类别线索，生成槽位候选；按实体、槽位、时间状态加权；`allows(slotConstraint, slot)` 过滤；输出 topK 与 `lastStats`。
2. **槽位约束与相关性闸门**：
   - `slotConstraint` 由最高分属性 × 客体生成；闭集有 → `.slot(sid)`，非法组合 → `.illegal`（只返事实，通常为空）。
   - 存在精确槽位事实时默认只答该事实；仅 `asksDetail` 且无时间询问等条件才放行叙事，或 `datedReportMonth` 同月报告回退。
   - 无精确事实时 `neighborConflict` 阻止跨槽位凑答案：偏好类（同客体反极性/更强偏好/最值遇习惯）拦截；类别类只对正面偏好、非时间问句且满足细化条件放行；`.none` 作为稀疏允许叙事回退。
3. **事件检索 `retrieveEvents`**：非 CJK 走英文词干+FTS 先验；CJK 走 `retrieveCJKEvents`（FTS 池 + 最近池、摘要重排词、语义扩展、`eventRerankScores`、摘要锚点）。裸时间回顾问题（`isBareMemoryQuestion`）才开时间路，防止“我的生日是什么时候”类问题随便带出无关经历。
4. **摘要检索 `retrieveSummaries`**：FTS + 最近摘要补足；CJK 路径依赖槽位闸门区分同主题不同槽位，以 `summaryRerankTerms`、`rerankScores`、分项匹配和片段级 `compactSummaryHits` 重排。
5. **跨层回流**：摘要锚点回传事件检索，事件锚点回传摘要检索，再做叙事月过滤；输出排序事实 → 事件 → 摘要。

### 4.2 CJK 分项重排（`rerankComponents` / `rerankScores`）

为让“慈善 篮球 比赛”这类多项查询真正按分项覆盖排序：

- `rerankComponents(query:lexicon:excluding:)` 从查询中取词典分项（`rerankFacetWords` + 因果图节点 + 客体表），剔除说话人姓名/别名和日期词，最长匹配切分（≤8 项）；每项给出标准形与变体。
- 摘要/事件得分由基础词面项与分项组成：分项覆盖按 `componentCovered` / `componentAdjacency` 计分（相邻分项额外邻接分）；基础词按 IDF 加权、词频饱和 `c/(c+1)`、长度因子与角色/行级覆盖融合。
- 紧凑档 `compactRetrieval`（默认开启）在 CJK 查询下压缩输出：
  - 事实：只保留槽位约束或 ≤8 字短偏好问句，最多 2 条；
  - 摘要：`compactSummaryHits` 最多 3 个片段；
  - 事件：`asksRecap`（裸回顾问题）时不用分项硬过滤；否则 `rerankComponents` 为空时只保留时间/回顾前缀 1 条；有分项时要求匹配数 ≥ `min(3, 分项数)`；槽位稀疏时回退保留 1 条。
- 效果：LoCoMo 中文召回块 12,273 → 354.4 tokens/题（−97.1%），同时维持 80.13% 有用精度与 97.13% 任一有用覆盖。详细评测见 EVALUATION。

### 4.3 提示词装配（`MemoryPrompt.swift`）

`MemoryPrompt` 镜像 Python 侧 `render_input` 的输入格式，分为：

```text
<系统提示与记忆>
  <记忆>
    <摘要>[第a-b轮] ...</摘要>   // 最多 summariesInBlock = 3 条
    ...最近 8 轮原文...          // windowRounds = 8
  </记忆>
[检索结果]                        // 事实/事件/摘要命中，空时为“（本轮无相关检索结果）”
[问题]
```

- `layeredPromptParts` 把 `prefix`（系统+记忆块）和 `tail`（检索+问题）切开，支持在中间插入状态块而不改变前缀 hash；`renderMemoryBlock` 渲染摘要和近窗原文，摘要为空时退化为旧格式。
- `renderContextContentWithStats` 对事实/事件/摘要分别有字符预算（200 / 800 / 9,492），摘要还按密度 `1/(rank+1)^1.1/成本` 选取后按原排名输出；`summaryRenderText` 只剥离连续轮次标记，保留正文。
- 当历史中存在 `superseded` 命中时追加时间提示（历史记录与当前说法冲突以用户当前说法为准）。

## 5. 画像子系统（`Profile*` + `ProfileAgent`）

画像与记忆库物理分离，遵循“长期稳定、低频更新、描述主体本身”的口径（见 GLOSSARY）。

- **目录**：`profile_fields_v1.tsv` 共 928 个字段（410 个原始闭集画像字段 + 163 个交互/推荐/职业投影 + 355 个普通 `like/dislike` 关系），全部 `@base` 限定；`profile_fields_v1.manifest.json` 固定源槽位与输出 SHA-256；`ProfileCatalog` 严格校验格式、唯一性与 `id=aid.oid@qualifier`。
- **分库与隔离**：角色库 `Profiles/role_profile/<uuid>.sqlite3`（owner `role:<uuid>`），用户库 `Profiles/user_profile/<sha256(normalized).prefix(32)>.sqlite3`；`ProfileStore` 用 `kind` 品牌与目录摘要拒绝互开；`ProfileSubject.normalize` 处理 `qq:123.0 → qq:123`，拒绝代词和非法命名空间。
- **存储契约**：`profile_metadata` / `profile_fields` / `profile_records`；`value_kind` 区分 literal/entity；列表字段（`like/dislike/good_at/bad_at/avoid` 与若干 plain/pref）支持多条，其余单值；`previous_id` 构成版本链；按 `(observed_unix, id)` 回放当前状态，迟到事实只进历史并重连链；同一 `(subject, field, source_id, target_id, ordinal)` 重放幂等，不同内容重放拒绝。
- **证据闸门**：`ProfileAgent.swift` 是 stdio MCP，每个进程绑定一个授权 scope（agentID/subject/fields/episode/observedAt/evidenceIDs）。`profile_edit` 只在 episode ≤10 条消息、原句为指定消息逐字子串、作者为本人或显式 evidenceIDs、agent/reason 非空时接受，并保留原句与 `episodeID#messageID`。`profile_lookup` 只读；过期 `targetID` 拒绝。
- **当前边界**：存储/目录/Agent 已实现并通过 73 项 harness；聊天主链路中的画像双写抽取、原句定位、语义判定、人物主身份解析、亲友归属、角色包导入**尚未接入**，详见 TODO。

## 6. 资产层（`AssetBinder` / `AssetStore`）

- `AssetBinder.bind(text:nImages:context:speakers:pets:persons:)` 解析附件实体（助手、用户、宠物、人物及关系人）、主题和模态；否定/假设/网图降低置信并标记 `needsClarify`；解析结果 key 为 `entityLabel【modality】`。
- `AssetStore` 独立 `<characterId>.assets.db`：`assets`、`asset_vec`（占位）、`asset_feedback`、`asset_fts`（trigram）。sha256 幂等，同实体同主题多图记 `new_view`；检索按实体分 0.55 + 主题分 0.30 为 gate（core≤0 直接排除，保证角色隔离），模态 +0.10，FTS 名次分上限 0.20；排除 `verdict='no'` 的反馈项。当前未启用图像哈希/向量。

## 7. 词表与词网

| 资源 | 实现/状态 | 作用 |
|---|---|---|
| `slots_closed_set.tsv`（34,854） | 由 `DevelopTools/rag` 生成，`run.sh` 逐字节校验 | 闭集槽位键空间 |
| `memory_slot_extensions.tsv`（355） | manifest SHA 绑定源闭集 | 普通 `like/dislike` 扩展，不改变基础闭集 |
| `objects_taxonomy.tsv`（222） | 与 Python 同源 | 属性 × 客体组合消解与类别检索 |
| `value_align.tsv` | 基础资源（注意 `stores/knowledge/kb-pack` 为较新 32,094 条版本） | 值→客体反查 |
| `causal_lexicon.tsv`（1,005 边） | `DevelopTools/causal_lexicon.py` 生成 | 字面补召回 + 语义多跳重排 |
| `word-network/`（C11 索引 + 种子词表） | 索引单测通过；词网关系为 pilot，未接入生产 | 词义/近义/上位关系研究与未来扩展 |
| 欧拉图自纠错 | 仅设计稿与离线 fixture 生成脚本，无运行时实现 | 未来一致性校验 |

因果词表：`CausalLexicon.expandedTerms` 排除 `semantic_related`，按权重返两端（单字源需权重 1.0 且左右边界安全）；`semanticExpandedTerms` 只在重排/角色变体中使用，BFS ≤2 跳、逐跳衰减 0.6、最小分 0.35，不直接扩大 FTS。

## 8. 可信、溯源与可观测

- **更新链（已实现）**：`MemoryStore.facts` 的 `current/superseded` + `superseded_by`；`ProfileStore.profile_records` 的 `previous_id` + 操作回放。迟到事实不覆盖新值，只进入历史链。
- **可信来源（存储层已实现，抽取接入未完成）**：画像 `source_quote` 逐字保存 + `episodeID#messageID` + speaker/evidenceIDs 校验；记忆写入保存 `valid_from`、`source_turn`、`canonical`。聊天中从原始消息自动摘取证据尚未接入。
- **欧拉图自纠错（未实现）**：`word-network/euler_taxonomy_l2_draft.tsv`、审查笔记和 `verify_euler_taxonomy_l2.py` 只是分类学设计与离线夹具生成；没有运行时自纠错模块。
- **可观测**：`MemoryTrace` 写六段（in/extract/store/retrieve/prompt/gen）JSONL；`MetricsRecorder` 记录逐轮 TTFT/耗时/字符/检索命中/取消等；`MemoryInspector` 提供只读快照。`MemoryContext` 的写路径只读 trace 数据，不改变判定。

## 9. 七库现状

| 库 | 当前实现 | 评价/备注 |
|---|---|---|
| 记忆库 | `APP/Mineside/Cells/Memory` + `MemorySession` 验证 | 核心，已实现并评测 |
| 角色画像库 | `ProfileStore`/`Catalog`/`Registry` + 回放基准 | 存储/Agent 已实现；聊天双写未接入 |
| 用户画像库 | 同上，按 subject 分库 | 同上 |
| 知识库 | `stores/knowledge/kb-pack` | 仅保留共享先验知识包；独立文档 KB 服务与外部评测不在本仓库范围 |
| 经验库 | `stores/work_experience/README.md` 仅入口说明 | 未包含 MemoryHub/SkillLibrary 实现，无独立存储与评测 |
| 角色心智库 | `stores/role_mind/.gitkeep` | **未实现** |
| 用户心智库 | `stores/user_mind/.gitkeep` | **未实现** |

## 10. 目标设计：四模块运行时（未实现）

`docs/design/memory-architecture-target.md` 描述了未来统一运行时：

- `TextDecoder`：文本 → 带原文范围的解码结构（陈述/提问/更正/假设/引述、指代、否定、时间、条件）。
- `SlotEncoder`：解码结果 + 版本化词典 → 槽位绑定（含条件轴，不偷偷降级到 `@base`）。
- `StructuredEncoder`：生成 `WriteBatch` / `QueryPlan`，决定主体、证据、更新条件和查询范围。
- `MemoryEngine`：事务、幂等、版本、索引、隔离、迁移；只有它做持久化 I/O。

**当前状态**：目录与部分设计已写出，但上述类型尚不存在于代码中；当前实现是规则版 `FactExtractor`/`EventExtractor`/`MemoryRetriever`/`MemoryStore`。在完成重构前，以 `APP/Mineside/Cells/Memory` 的实际接口为准。

## 11. 关键不变量与已知取舍

- 每角色一个记忆库文件；`characterId` 不进列；不同角色 ID 集合不相交、删库互不影响。
- `facts` 同 `slot+entity` 同时刻仅一个 `current`；历史通过 `superseded_by` 可回溯。
- 闭集外槽位、疑问句、假设句、否定句不写事实；非法组合返回 `.illegal` 而非降级。
- 事件写入满足四槽语法与例外条件，否则进 pending；pending 最多等待 3 轮。
- 摘要只整块生成，不重写已存在摘要；`rounds` 中已封存原文被删除。
- `<记忆>` 块大小与总轮数无关；检索为空时明确输出“（本轮无相关检索结果）”。
- 画像库角色/用户不可互开；未授权字段/主体/代词/无来源 base 拒绝写入。
- 检索不依赖任何在线服务；预留 embedding 列当前为 NULL，不是隐藏成本。
- **已知局限**：规则词法对改写和隐式表达漏抽；`value_align` 覆盖率有限；画像双写/心智库/欧拉图/四模块重构未实现；词网关系不可直接生产使用；目标架构文档中的旧路径（如 `DevelopTools/kb-pack`）需以本仓库实际路径 `stores/knowledge/kb-pack` 为准。
