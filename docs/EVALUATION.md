# 评测结果

> **范围声明**：本文件只记录 **Mineside Memory 自身** 的测试与评测结果。
> 不包含其他知识库、第三方记忆系统或公开产品的评测/对比数字，也不把不同口径的公开分数与本仓库混排。
> 本仓库不包含评测数据集原文；LoCoMo / LongMemEval 等数据需按各自许可在本地提供后复现。

## 1. 评测口径说明

本仓库使用三类不同层次的口径，请勿混读：

1. **验收台断言**（单元/端到端/反例自检）：验证行为不变量，例如写入、隔离、删除、负分支、长程块上界。必须包含“注入失败必定变红”的反例自检，防止判据恒真。
2. **证据检索指标**（LoCoMo / LongMemEval 回放）：没有 LLM 答题、没有 LLM judge；只判断检索块 `[检索结果]` 是否包含支撑答案的证据轮或有用信息。“有用精度”是词面启发式，不是人工语义标注。
3. **生成/画像质检 pilot**：角色/用户画像回放与记录质检使用外部 LLM 裁判，规模很小，只作为方向性探针，不当作强 benchmark。

硬件/环境：Apple M6（12 核 / 32 GB / macOS 27.2.1 / Swift 6.4.4）；所有记忆写入、摘要、检索、prompt 拼装均在本地 CPU 完成，无 LLM、无 embedding、无向量库。

## 2. 验收台与单元测试

### 2.1 会话记忆验收台 `APP/Tests/MemorySession/run.sh`

**最新结果：199 checks，0 failures，ALL PASS。**（2026-12-28 最终配置重跑确认，`EXIT=0`）

| 子套件 | checks | 说明 |
|---|---:|---|
| `EventExtractionHarness.swift` | 27 | 四槽事件语法、时间锚、例外、pending 窗口、recap |
| `SummaryExtractionHarness.swift` | 28 | 摘要双侧表示、结构化陈述、完整原文 episode、槽位 JSON、有界性 |
| `SummaryPromptBudgetHarness.swift` | 17 | 剥离标记后的摘要候选完整 + 有界 |
| `QueryTrigramHarness.swift` | 13 | 长问句/中英混合 trigram |
| `SummaryRankingHarness.swift` | 45 | FTS 池整词、组件打分、摘要/事件排序、recap 回归、紧凑档摘要先于事件与片段相关度顺序、句式注意力（空客体压低/客体信息优先/换词泛化）、上文补全（同块/跨块问句上下文且作答保持首位） |
| `FamilyEventRecallHarness.swift` | 83 | 家人参与 ≠ 偏好槽位、事件召回边界 |
| `CausalLexiconHarness.swift` | 43 | 读↔书等动作—对象关系、跨词召回（词表当前 3,543 条边） |
| `ExtractorGrammarHarness.swift` | 54 | 抽取器词法/语法、限定词对齐 |
| 完整会话主干 + 反例自检 | 其余 | 发送路径、写入→20 轮→召回、角色隔离、删除、停止真停、埋点、图片不丢、三层路由、摘要封存、长程上界、负分支、词典逐字节校验、Swift/Python 槽位对拍 8/8、反例自检 4 组 |

验收台包含 4 组反例：注入必失败断言（退出码 1）、抽取器空转前后召回判据反转、长程压缩关/开对照、N3 负分支闸门关闭后泄漏对照。

分档回归 `scripts/verify-memory-tiers.sh`（槽位闸门不得挤掉改写题召回）：`literal_prod=6/6`、`literal_ctrl=6/6`、`rewritten_prod=4/6`、`rewritten_ctrl=4/6`、`plan_only=6/6`，15 条断言 0 失败，`ALL PASS`（独立仓库实测）。

### 2.2 画像与词表测试

| 测试 | 结果 | 备注 |
|---|---|---|
| `ProfileStoreHarness.swift` | **73 checks + catalog_stress=10000**，`PROFILE_STORE_PASS`（独立仓库实测） | 角色/用户分库、字段元数据、主体边界、QQ 归一、代词门控、迟到事实、更新链、source 重放、容量压力；旧报告 58 为早期版本 |
| `DevelopTools/test_profile_catalog.py` | 3/3 Python tests OK | 928 字段、列宽/唯一性/SHA-256、`like.fruit` 与 `like_most.fruit` 分离 |
| `ProfileAgent.swift` | **编译通过 + stdio 冒烟通过**（initialize / tools/list / add / lookup） | 原 App 的 `ProfileAgentHarness.swift` 依赖未随仓库分发的 `StdioMCPClient`，不能在此直接编译 |
| `DevelopTools/test_causal_lexicon.py` | 单元测试（Python） | 因果词表生成/校验 |
| `word-network` C 索引 | `make test` → PASS | C11 前缀索引实现；无生产词网关系 |
| `Store/ProfileCatalog` 目录 | 928 行；410 原始 + 163 投影 + 355 普通 like/dislike | `source_sha256` / `output_sha256` 绑定 manifest |

> `MemorySession` 生成词表时发现并使用 35,209 个槽位标签（34,854 基础 + 355 扩展）；闭集基础标签冲突为 0。

## 3. LoCoMo 中文长对话回放（当前核心评测）

- 数据集：LoCoMo 中文版（`locomo10_zh.json`），10 组对话，共 **1,986** 个问题，其中 **1,973** 题可评分（13 题 UNSCORABLE 不计入分母）。
- 配置：结构化检索摘要（`summaries.text`、`episode_text`、`slots_json`）+ 完整原文 episode 重排/渲染；FTS5/BM25 取 top 200 候选后 NLP 重排；紧凑档默认保留前 8 个摘要块，第 8 块得分 ≥ 0.4×首块得分时自适应扩至最多 16 块且额外块（第 9–16 块）每块最多 3 个片段；首块最多 8 片段 / 第 1–7 块最多 6 片段、相对阈值 0.10 / 0.14；句式注意力、中英文日期归一化、轮次时间戳持久化、回放尾部 flush、因果词表 3,543 条边、`localBlend = 0.6`、`rerankExpansionFactor = 0.12`、带注意力对照的 BM25 先验（默认 0.25 / 极端反差 0.15 / 非紧凑 0.2）。
- 口径（fair 原始证据回放）：参考证据 `diaId` 映射到中文语料完整原始轮次，按行比对检索结果中的完整原文（精确或去标点归一化子串）。`raw_any` 为任一金标原文轮可见，`raw_R1` 为首行命中，`raw_R3` 为前三行命中，`MRR` 为首个命中行倒数均值；`block_any` / `block_R1` 为 gold 所属摘要块可见 / 首块命中；`gold_ok_norm` 为旧 `summary_piece` 片段口径；`ret_chars` 为平均召回字符，`est_tokens` 为 cl100k_base 近似 token。仅检索证据，无答题 LLM 与 LLM judge。

### 3.1 当前结果

| 指标 | 基线（exp1） | 最终（2026-12-28 exp59） |
|---|---:|---:|
| 任一金标行可见 `raw_any` | 1,647 / 1,973 = 83.48% | **1,866 / 1,973 = 94.58%** |
| 首行金标 `raw_R1` | 1,139 = 57.73% | **1,270 = 64.37%** |
| 前三行金标 `raw_R3` | 1,457 = 73.85% | **1,630 = 82.62%** |
| MRR（行） | 0.66795 | **0.74515** |
| 金标摘要块可见 `block_any` | 1,804 = 91.43% | **1,874 = 94.98%** |
| 首块金标 `block_R1` | 1,240 = 62.85% | **1,276 = 64.67%** |
| 旧摘要片段口径 `gold_ok_norm` | 1,641 = 83.17% | **1,732 = 87.79%** |
| 平均召回字符 `ret_chars` | 1,637.8 | 3,515.8 |
| 估算召回 tokens `est_tokens` | — | 2,637.8 |
| 完整 prompt 字符 | — | 5,974.8 |
| 本机模型调用 tokens | 0 | **0**（无 LLM / embedding / 向量库） |

关键迭代轨迹（均为同一 fair 原始证据口径，1,973 题）：

| 阶段 | raw_any | raw_R1 | raw_R3 | MRR | 平均召回字符 |
|---|---:|---:|---:|---:|---:|
| 基线 exp1 | 1,647 | 1,139 | 1,457 | 0.66795 | 1,637.8 |
| exp17 时间戳持久化 + 中文日期归一化 | 1,761 | 1,233 | 1,571 | 0.72014 | 2,304.3 |
| exp18 纯问句惩罚修复 | 1,779 | 1,241 | 1,589 | 0.72615 | 2,531.8 |
| exp45 回放尾部 flush | 1,816 | 1,269 | 1,621 | 0.74156 | 2,821.0 |
| exp48 日期条件加分 0.6 | 1,818 | 1,267 | 1,625 | 0.74187 | 2,817.2 |
| exp50 语义词表扩展 | 1,821 | 1,268 | 1,630 | 0.74268 | 2,823.8 |
| exp57 单块证据最终配置 | 1,821 | 1,270 | 1,630 | 0.74312 | 2,824.7 |
| exp58 低增档（8→12 块，阈值 0.5） | 1,846 | 1,270 | 1,630 | 0.74435 | 3,039.2 |
| **exp59 最终配置（中等扩容 8→16 块，阈值 0.4）** | **1,866** | **1,270** | **1,630** | **0.74515** | **3,515.8** |

主要改动归因：

1. **轮次时间戳与日期归一化**：`rounds.at` / `summaries.at` 持久化轮次时间；中文数字与英文月份日期在查询、条件和摘要元数据间统一规范，支持年/年月/完整日期匹配，并给具体日期条件命中加 `0.6×maxWeight`。
2. **结构化摘要 + 完整原文 episode + 槽位**：摘要 `text` 只做 FTS/BM25 检索且永不渲染；检索重排读取完整 `episode_text` 与 `slots_json`；说话人/动作/客体/条件槽位参与分项、注意力与行/块对齐；完整原文避免旧摘要截断丢证据。
3. **紧凑片段与回补选择**：首块相对阈值 0.10、其余 0.14，首块最多 8 片段、其余 6 片段；仅纯问句片段施加 0.8 惩罚，陈述+问句混合片段不罚；前 5 块补上文。
4. **语义词表扩展**：`causal_lexicon.tsv` 从 1,005 条边扩展到 3,543 条（多类学科/运动/爱好/生活/情绪/地点/影视/音乐/宠物/食物等语义组 + 动作—对象边），仅 `semantic_related` 多跳重排，不扩大 FTS 主排序。
5. **回放尾部 flush**：`LoCoMoSwiftReplay` 在所有轮次输入后调用 `flushTrailingSummaryForReplay(at:)`，把末尾未离开近窗口的轮次封成尾部摘要/episode，修复尾部信息完全不可检索的问题。
6. **注意力对照的 BM25 先验**：紧凑先验默认 `0.25×maxScore`；当最高角色注意力与 BM25 首名候选注意力差超过 0.9 时降至 `0.15×maxScore`，避免 BM25 名次压过带强槽位对齐的答案块（同时保持其他问题原有先验权重）。
7. **多证据摘要块自适应扩容（低增档）**：350 道多证据题中严格全覆盖原为 146/350；失败主要不是片段排序，而是跨块证据排在第 8 块之后。exp58 先当第 8 块得分 ≥ 0.5×首块得分时，将摘要块上限从 8 扩至最多 12，并对第 9–12 块每块只渲染最多 3 个片段；否则仍保留 8 块。结果 `raw_any +25`、`block_any +30`、多证据全覆盖 `multi_strict +9`（146→155）、`multi_any +11`（315→326）、`multi_all_blocks +12`（155→167），`raw_R1` / `raw_R3` 不变；平均召回字符由 2,824.7 增至 3,039.2（+7.6%），`est_tokens` 2,121.4→2,281.8。
8. **中等扩容**：在 exp58 基础上把触发阈值降到 0.4×首块得分、块数上限从 12 扩至 16（额外块第 9–16 块仍每块最多 3 片段）。结果 `raw_any +20`（1,846→1,866，94.58%）、`block_any +22`（1,852→1,874）、`strict_all +33`（1,668→1,701，86.21%）、`multi_strict +17`（155→172）、`multi_any +4`（326→330）、`multi_all_blocks +23`（167→190）；`raw_R1` / `raw_R3` 不变，MRR 0.74435→0.74515；平均召回字符 3,039.2→3,515.8（+15.7%），`est_tokens` 2,281.8→2,637.8（+15.6%），cl100k 召回 tokens/题 3,660.3→4,231.0（+15.6%），有用精度 94.57%→93.71%。

### 3.2 历史评估存档（两表示重构前，仅记录演进，不作当前成绩）

以下数字来自两表示重构前的旧摘要片段/块级口径（`summary_piece` 截断文本、事件原文、`<记忆>` 放宽等），与 §3.1 的 fair 原始证据口径不可直接横比，仅保留作历史记录：

| 指标 | 旧历史结果 |
|---|---:|
| 严格证据轮 PASS（块级口径） | 1,637 / 1,973 = 82.97% |
| 片段可见 PASS（gold 摘要片段/事件原文） | 1,422 / 1,973 = 72.07% |
| 严格证据轮 PASS（含 `<记忆>` 块） | 1,647 / 1,973 = 83.48% |
| 任一 gold 片段/事件可见 | 1,641 / 1,973 = 83.17% |
| 宽松有用精度 / 任一有用覆盖 | 88.43% / 99.40% |
| 旧紧凑档召回块 tokens/题 | 1,717.8 |
| 旧全量检索召回块 tokens/题 | 12,273.0 |

### 3.3 非金标片段有用性审计（历史阶段，未随两表示重构重跑）

样本取自旧回补档回放：16,158 条召回条目中只有 1,875 条（11.6%）逐字命中 gold，其余 14,283 条（88.4%）是非金标片段；按出现次数分层：`other_summary` 13,714（96.02%）、`same_block_non_gold` 323（2.26%）、`event` 217（1.52%）、`fact` 29（0.20%）。为判断这些片段是背景记忆还是噪声，按四层分层抽取 100 条非金标条目（覆盖 91 个问题，种子 42，过采样稀有层），由两名独立审计员盲标，再对 21 条分歧逐条裁决；rubric 四类为 `answer_support`（直接支持/复述/部分答案/必要中间事实）、`related_context`（同主题人物背景）、`weak_related`（浅层重叠、低信息量）、`noise_or_misleading`（无关或可能误导），`useful = answer_support + related_context`。

| 标签 | 原始样本（n=100） | 按总体出现份额重加权（14,283 条） |
|---|---:|---:|
| `answer_support` | 14（14.0%） | 8.47%（约 1,209 条） |
| `related_context` | 64（64.0%） | 66.02%（约 9,430 条） |
| `weak_related` | 20（20.0%） | 21.67%（约 3,095 条） |
| `noise_or_misleading` | 2（2.0%） | 3.84%（约 549 条） |
| **`useful`（answer + related）** | **78（78.0%）** | **74.49%（约 10,639 条；近似 95% CI 62.8%–86.2%）** |
| non-noise | 98（98.0%） | 96.16% |

分层有用率：`same_block_non_gold` 90.0%、`other_summary` 74.0%、`event` 83.3%、`fact` 66.7%；两审计员精确一致 79/100、Cohen's κ=0.620（二次加权 κ=0.781），分歧集中在 related/weak 与 weak/noise 的边界。由于 `other_summary` 占总体 96%，重加权结果几乎等于该层（useful 74.0%）。按去重文本份额做敏感性加权 useful=74.79%，结论稳定。

解读：**约四分之三的非金标召回片段有背景价值**（大部分是人物/话题语境，8–14% 能实质支持回答），约 1/5 是弱相关，明确噪声/误导仅约 2–4%；但 `answer_support` 包含近义复述、部分答案和画像事实，不等同于逐字 gold 行，不能替代 recall@1。局限性：分层过采样使原始 78% 偏高；样本仅 100 条且跨问题复用摘要块造成聚类，有效样本量更小，重加权区间应视为粗略；标签边界主观，related/weak 换口径可波动约 ±10pp。

## 4. LongMemEval 回放（英文长会话）

- 规模：**500** 题；其中 **479** 题可评分（21 题 `NO_ANSWER_TURN` 不计入分母）。
- 最终中等档紧凑检索：**473 / 479 PASS = 98.75%**；与优化前净通过数持平（2 升 2 降）。
- 分段严格指标：`session_partial_strict = 433`，`piece_aware_session_strict = 497`（497/500，口径为片段感知的会话证据命中）。
- 证据：896 个证据 turn；事件存储 276 / 命中 227；摘要存储 892 / 命中 885 / 渲染 890。
- 平均库存：每库 **39.414 events、61.184 summaries、0 facts**。
- 召回块：**2,304.4 tokens/题**（英文路径未启用中文片段压缩）；完整 prompt 字符 21,114.3、召回块字符 10,135.5、prompt tokens 5,099.4。

> **说明**：2026-12-28 的结构化摘要、日期归一化、紧凑片段阈值、语义词表扩展、注意力先验退让与多证据摘要块自适应扩容都集中在 CJK 紧凑检索分支（`compact && containsCJK(query)`）与回放写入侧；英文路径未变，因此未重跑 LongMemEval 批次，本节保留上一轮中等档紧凑检索结果。

按题目类型：

| 类型 | 题数 | PASS | 无答案轮 | PASS 率 | piece_aware_session_strict |
|---|---:|---:|---:|---:|---:|
| knowledge-update | 78 | 71 | 6 | 98.61% | 77 |
| multi-session | 133 | 124 | 8 | 99.20% | 133 |
| single-session-assistant | 56 | 56 | 0 | 100.00% | 56 |
| single-session-preference | 30 | 30 | 0 | 100.00% | 30 |
| single-session-user | 70 | 62 | 6 | 96.88% | 70 |
| temporal-reasoning | 133 | 130 | 1 | 98.48% | 131 |

失败桶：`PASS 473`、`NO_ANSWER_TURN 21`、`write_absent 3`、`summary_cut 2`、`mixed 1`。

速度与内存（早期性能记录，与 LoCoMo 同批，待最终构建复测）：

> 性能测量说明：下表来自早期独立计时探针；LongMemEval 证据批次日志的每样本 real 均值约 19.3 s，明显高于早期记录的 5.05–5.21 s。正式发布前需用同一最终二进制重测，表中仅作量级参考。

| 项 | 早期记录 |
|---|---|
| 500 题 12 并发端到端墙钟 | 约 401 s（6 分 41 秒，1.25 题/s） |
| 单题全流程（3 个代表样本） | 5.05–5.21 s |
| 端到端写入（3 个代表样本） | 4.74–4.91 s / 约 102–104k tokens = **0.0457–0.0482 s/k tokens** |
| 热召回（已写入库，3 样本 ×31 次） | 均值 26.2 / 29.7 / 46.0 ms；P95 26.8 / 31.8 / 49.6 ms |
| 独立进程冷查询 | 0.20–0.22 s（含启动与词典装载） |
| 峰值 RSS | 单题 42.7–45.5 MiB（纯写入 41.0–42.2 MiB） |
| SQLite 库大小（最终批次实测） | 500 个隔离库合计 2,202.6 MiB，平均 4.41 MiB/库（4.32–4.59） |
| embedding / 模型调用预算 | 0 / 0 |

## 5. 画像评测

### 5.1 角色画像回放（LoCoMo 中文版，小规模端到端探针）

数据：从 LoCoMo 中文版 10 组对话选出 128 道单角色画像题（基本信息 27、明确偏好 55、爱好技能与习惯 46）。逐条回放 5,882 条原消息，每 10 条消息组成 episode，共 699 个 episode；以角色本人身份规则抽取，其他说话人单独建库；写入 111 条记录（留库 100 条），生成 20 个 SQLite 库（18 个非空），另起进程读取并评分。

| 指标 | 结果 |
|---|---:|
| 完整覆盖 | 1 / 128 |
| 仅靠正确条目完整覆盖 | 0 / 128 |
| 题命中标注消息（宽松口径，含抽错字段但值命中） | 13 / 128（完整覆盖 1、部分 2、无覆盖 125） |
| 完全正确的记录 | 9 / 100 |
| 部分正确记录 | 10 / 100 |
| 错误记录 | 81 / 100 |
| 来源可回查 | **100 / 100** |
| 评分模型 | deepseek-v4.1-flash（外部 LLM 裁判） |

结论：**画像读写与来源回查链路跑通，但规则抽取覆盖率很低**（128 题仅 1 题完整覆盖，记录正确率 9/100）；该结果是小规模诊断探针，不代表画像已可用。完整报告与原题见 `stores/role_profile/benchmark/locomo.html`。

### 5.2 用户画像探针

- `stores/user_profile/benchmark/profile_episode.py`：9 个探针中 8 个画像问句，6 个 `supported && sufficient`。
- `stores/user_profile/benchmark/profile_roundtrip.json`：3 条记录 round-trip；负例（未验证来源）不被接受。
- 结论：只验证存储/Agent 接口方向，不构成规模评测。

## 6. 研究 pilot（未接入生产）

### 6.1 词网小试验（Qwen4-35B-A3B-oQ3e-mtp，本地 oMLX）

| 项目 | 数值 |
|---|---:|
| 词义节点 | 65 |
| 总节点（含分类节点） | 110 |
| 候选词对 | 44 |
| 上位词边 | 65 |
| 同义词边 | 4 |
| 近义词边 | 48 |
| 权重违规 | **0** |

权重全部合规，但候选关系包含明显错误（`白↔黑`、`猫↔狗`、`老师↔学生`、`来↔去` 等被标为近义/同义）。**判定：仅 pilot，不接入生产召回**；详见 `docs/reports/memory6-word-network-pilot-report.md`。

## 7. 复现方式

```bash
# 主验收台（含词典逐字节校验、Swift/Python 槽位对拍、反例自检）
bash APP/Tests/MemorySession/run.sh

# 画像存储验收台
mkdir -p /tmp/mineside-profile-check
xcrun swiftc -disable-sandbox -module-cache-path /tmp/mineside-profile-check/mcache \
  -o /tmp/mineside-profile-check/profile-store \
  APP/Mineside/Cells/Memory/ProfileStore.swift \
  APP/Mineside/Cells/Memory/ProfileCatalog.swift \
  APP/Mineside/Cells/Memory/ProfileRegistry.swift \
  APP/Tests/ProfileStoreHarness.swift
/tmp/mineside-profile-check/profile-store \
  /tmp/mineside-profile-check/scratch \
  APP/Mineside/Cells/Memory/slots_closed_set.tsv

# 词表/规则 Python 单测
PYTHONPATH=DevelopTools python3 -m unittest -v \
  test_causal_lexicon test_profile_catalog test_word_network_pilot \
  test_memory_slot_rules

# 可选：test_locomo_swift_eval（需要 regex 包与本机 xcrun swiftc）

# 词网 C 索引
cd word-network && make test
```

LoCoMo/LongMemEval 评测脚本（`DevelopTools/LoCoMoSwiftReplay.swift`、`locomo_swift_eval.py`、`run_locomo_swift_eval.py`）依赖本地评测数据与临时输入目录，不在仓库中分发数据集。评测产物（逐题 JSONL、prompt 文件、SQLite 库）保存在调用者的临时/缓存目录，不提交到仓库。
