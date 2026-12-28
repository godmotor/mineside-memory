# Mineside Memory

Mineside Memory 是一个**端侧、确定性、可回查**的长期记忆系统：不调用 LLM 做写入/摘要/检索，不依赖外部 embedding 或向量数据库，全部状态落在本机 SQLite（FTS5 trigram BM25 + 规则/词表重排）。当前实现用 Swift 编写，辅以 Python 词表生成/对拍工具与评测脚本。

> **状态**：核心记忆读写链路、画像存储/目录/Agent、词表与验收台已实现并有可复现结果。
> **尚未实现**：角色心智库、用户心智库、memory-forge（见 [docs/TODO.md](docs/TODO.md)）。
> **目标设计而非现状**：[docs/design/memory-architecture-target.md](docs/design/memory-architecture-target.md) 描述的是规划中的四模块运行时（TextDecoder / SlotEncoder / StructuredEncoder / MemoryEngine），当前代码尚未按该设计重构。

## 文档导航

| 文档 | 内容 |
|---|---|
| [架构设计](docs/ARCHITECTURE.md) | 分层、数据流、写入/检索/提示词装配、当前实现与目标设计边界 |
| [分模块实现](docs/IMPLEMENTATION.md) | 每个模块的文件、关键类型/函数、不变量与取舍 |
| [评测结果](docs/EVALUATION.md) | 本仓库自身测试与 LoCoMo / LongMemEval / 画像评测结果（不含其他知识库或第三方系统对比） |
| [待办与未实现](docs/TODO.md) | 角色心智、用户心智、memory-forge、设计未落地项及集成缺口 |
| [术语表](docs/GLOSSARY.md) | 画像、来源记忆、事件记忆等术语口径 |
| [研究报告](docs/reports/) | 画像存储、词网 pilot 的原始验证记录 |
| [目标架构设计](docs/design/memory-architecture-target.md) | 规划中的四模块架构；标注为未来设计，不是当前实现说明 |

## 快速开始

环境：macOS、Xcode Command Line Tools（`xcrun swiftc`、`-lsqlite3`）、Python 3（仅标准库即可运行词表/对拍脚本）。

### 1. 会话记忆验收台（199 项检查）

```bash
bash APP/Tests/MemorySession/run.sh
```

该验收台会：定向编译并运行事件抽取/摘要/查询 trigram/排序等回归；重新生成闭集槽位、对象表、值表和因果词表并与仓库资源逐字节比对；启动本地假 SSE 后端；编译并运行完整会话主干；将 Swift `SlotResolver` 与 Python `resolve_slot` 对拍；最后执行反例自检（注入必失败断言必须失败）。

### 2. 画像存储验收台（73 项检查）

```bash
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
```

### 3. Python 词表/规则单元测试

```bash
PYTHONPATH=DevelopTools python3 -m unittest -v \
  test_causal_lexicon test_profile_catalog test_word_network_pilot \
  test_memory_slot_rules
```

> 以上 15 项测试已在独立仓库实测通过；`test_word_network_pilot` 使用假教师，不访问网络。`test_locomo_swift_eval` 为可选集成测试，额外需要 `regex` 包与本机 `xcrun swiftc`。

### 4. 最小使用示例（Swift）

```swift
import Foundation

// 端侧路径：Application Support/Mineside/Memory/<characterId>.db
// 测试可用 MemoryContext.rootOverride 指向临时目录。
let context = try MemoryContext(characterId: UUID())

// 写入一轮对话：规则抽取事实/事件，低信息量内容进入 pending 窗口等待补全。
try context.remember(userText: "我最讨厌苦瓜",
                     replyText: "知道了，你讨厌苦瓜。")

// 检索并组装分层 prompt（<记忆> 摘要 + 近窗原文 + [检索结果]）。
let block = try context.retrievalBlock(for: "我不吃什么？")
print(block)
```

独立画面对话库与记忆库分离存储；所有写入与检索均可在离线环境运行。

## 仓库结构

```text
APP/
  Mineside/Cells/Memory/        记忆核心：路由、抽取、存储、摘要、检索、提示词、画像、资产、追踪
  Mineside/                     会话主干所需的最小 Swift 宿主支撑源码（UI/状态/Persistence 等）
  Tests/MemorySession/          主验收台：Harness、定向回归、Python 词表生成与对拍
  Tests/ProfileStoreHarness.swift
  Tests/sources.env             各验收台共享编译清单
DevelopTools/
  rag/                          闭集槽位/对象分类/值对齐的 Python 事实源
  causal_lexicon.py             因果词表生成与校验
  profile_catalog.py            画像字段目录生成
  word_network_pilot.py        词网关系提议 pilot（未接入生产）
  memory6_pipeline.py          pilot 词网 CLI 的可选教师协议依赖
  locomo_swift_eval.py / LoCoMoSwiftReplay.swift  LoCoMo 回放与评测工具
stores/
  memory/                       记忆库入口（符号链接到 APP/Mineside/Cells/Memory）
  role_profile/                 角色画像存储/目录/基准
  user_profile/                 用户画像存储/目录/画像 Agent/基准
  knowledge/                    共享先验知识包 kb-pack（独立文档 KB 不含）
  work_experience/              仅说明；无独立实现
  role_mind/                    仅占位 .gitkeep —— 未实现
  user_mind/                    仅占位 .gitkeep —— 未实现
word-network/                   词网索引 C 实现、种子词表与欧拉分类学实验脚本
scripts/                        记忆分档回归探针
docs/                           架构、实现、评测、TODO 与设计资料
```

> 仓库不包含：`.venv`、大型数据集、运行期 SQLite 数据库、App 图片/字体等资源、私有日志、以及其他知识库/第三方系统的评测结果或对比数据。

## 当前能力一览

- **记忆库**：`facts` / `events` / `summaries` / `rounds` 四类数据；每角色独立 SQLite；FTS5 trigram BM25；事实按 `slot+entity` 保持唯一 `current` 并通过 `superseded_by` 形成版本链；`summaries` 同时保存检索用结构化陈述 `text`、完整原文 `episode_text` 与逐句槽位 `slots_json`，`rounds` 持久化轮次时间戳 `at`。
- **抽取与路由**：闭集槽位解析（exact / compose / 弃权）、规则事实抽取、四槽事件语法（主体/动作/客体/条件）、例外规则（永恒/永久/无宾语）、3 轮 pending 补全窗口；纯函数路由 `asset > fact > event > 不入库`。
- **摘要与长程有界**：每 8 轮封存一条摘要；`text` 是逐句结构化陈述（主体/动作/客体/条件/说话人/语气），只做 FTS/BM25 快速检索，永不渲染；`episode_text` 为完整不截断原文，用于 NLP 重排与最终渲染；`slots_json` 保存每句槽位参与重排；`<记忆>` 只保留最近窗口 + 最多 3 条摘要（渲染原文 episode），保证长对话块大小有界。
- **检索**：FTS/BM25 取 top 200 候选后进行 NLP 重排；事实/事件/摘要三层检索；槽位约束、相关性闸门与负分支；CJK 分项词面重排（`rerankComponents`）、句式注意力重排（`buildQueryAttention`：按主体/动作/客体/条件确定焦点与衰减权重，客体缺失/空项惩罚，片段/行/块三级加权平衡分）、摘要上文补全（前 5 个摘要块内作答片段后附紧邻问句 `（上文：…）`）与回补档紧凑检索（`compactRetrieval`：默认前 8 个摘要块，第 8 块得分 ≥ 0.4×首块得分时自适应扩至最多 16 块且额外块每块最多 3 个片段；首块片段相对阈值 0.10 / 其余 0.14、首块最多 8 个片段 / 第 1–7 块最多 6 个；片段按相关度输出、紧凑 CJK 下摘要先于事件）；带注意力的 BM25 先验自动退让（默认 0.25，极端注意力反差时降至 0.15），支持中英文日期归一化与日期条件加分。当前 LoCoMo 中文长对话 fair 原始证据回放：**任一金标行可见 1,866 / 1,973 = 94.58%**、首行 **64.37%**、前三行 **82.62%**、MRR **0.74515**、首块金标块 **64.67%**、平均召回 3,515.8 字符 / 约 2,638 tokens。
- **非金标召回审计（历史摘要片段口径，未随两表示重构重跑）**：100 条分层样本双盲标注一致 79%（κ=0.620），判有用 78%；按总体出现份额重加权 useful **74.5%**（answer_support 8.5% + related_context 66.0%，weak_related 21.7%，噪声 3.8%）。
- **画像**：928 字段固定目录、角色/用户分库隔离、来源原句与 `episode` 回查、版本链、列表/单值语义；`ProfileAgent` 提供 `profile_lookup` / `profile_edit` 两个 stdio MCP 工具。
- **资产**：附件绑定/检索（`AssetBinder` / `AssetStore`），预留向量字段但当前仅词面/标签检索。
- **可观测**：`MemoryTrace` 六段埋点、`MetricsRecorder` 逐轮指标、`MemoryInspector` 只读快照。

## 评测摘要（仅 Mineside Memory 自身）

| 评测 | 规模 | 结果 |
|---|---|---|
| 会话记忆验收台 `MemorySession` | 完整套件 | **199 checks，0 failures**（含 8 个定向 harness、15 条分档断言、反例自检） |
| LoCoMo 中文长对话（结构化摘要 + 完整原文 episode，fair 原始证据口径） | 1,973 可评分题 | 任一金标行可见 **1,866 / 1,973 = 94.58%**；首行金标 **1,270 = 64.37%**；前三行 **1,630 = 82.62%**；MRR **0.74515**；金标块可见 **1,874 = 94.98%**、首块 **1,276 = 64.67%**；旧摘要片段口径 1,732 = 87.79%；平均召回块 **3,515.8 字符 / 约 2,638 tokens**（基线 1,647 / 首行 1,139 / MRR 0.66795） |
| LongMemEval（500 题） | 479 可评分 | **473 PASS = 98.75%**（21 题 NO_ANSWER_TURN 不计分）；召回块 2,304.4 tokens/题；平均写入 39.4 events / 61.2 summaries（本轮仅改 CJK 紧凑路径，未重跑） |
| 角色画像回放（LoCoMo 中文版抽取） | 128 题 / 100 条记录质检 | 完整覆盖 1/128；仅靠正确条目完整覆盖 0/128；记录完全正确 9/100；来源可回查 100/100 |
| 画像存储验收台 | 73 checks + 10,000 行压力 | `PROFILE_STORE_PASS checks=73 catalog_stress=10000`（当前独立仓库实测） |
| 记忆分档回归 `verify-memory-tiers.sh` | 15 条断言 | 字面档/改写档/计划档均不退化，`ALL PASS`（本机最终配置实测） |
| 词网 pilot | 65 词义节点 / 110 总节点 | 权重合规 0 违规，但存在明显语义误判，**仅 pilot，未接入生产** |

完整口径、分类别数字与基线对照见 [docs/EVALUATION.md](docs/EVALUATION.md)。

## 尚未实现 / 待办

| 项 | 状态 | 说明 |
|---|---|---|
| 角色心智库 `role_mind` | **未实现** | 仅有 `stores/role_mind/.gitkeep`；无表结构、抽取、存储与检索实现 |
| 用户心智库 `user_mind` | **未实现** | 仅有 `stores/user_mind/.gitkeep`；无表结构、抽取、存储与检索实现 |
| memory-forge（角色记忆生成 agent） | **未实现** | 当前仓库无运行代码；旧方案/骨架不在本仓库中，不宣称已实现 |
| 四模块运行时重构 | 设计阶段 | TextDecoder / SlotEncoder / StructuredEncoder / MemoryEngine 仅见目标设计文档 |
| 聊天中的画像/记忆双写抽取、证据校验、人物主身份解析 | 未接入 | ProfileStore 已具备写入接口与溯源约束，上游规则抽取尚未接入完整聊天链路 |
| 事件/资产向量检索 | 仅预留列 | `events.embedding`、`asset_vec` 占位；当前全部检索为确定性词面/规则路径 |
| 欧拉图自纠错 | 研究原型 | `word-network/` 有分类学草稿与校验脚本，未接入运行时 |

详细拆解与验收建议见 [docs/TODO.md](docs/TODO.md)。

## 设计边界与已知取舍

- **确定性优先**：不调用模型，因此没有 LLM/embedding token 成本；但词法/句式规则对改写、隐式表达和长距离指代仍有漏抽，画像和事件抽取都偏保守（“宁可少记，不编造”）。
- **检索不引入语义向量**：召回依赖闭集槽位、词表、词面分项匹配与 FTS；结果可解释、可复现，但跨表述召回依赖人工扩展词表。
- **摘要不是生成式改写**：`MemorySummarizer` 把每句转成结构化陈述供检索，同时保留完整原文 `episode_text` 供重排与渲染；摘要结构化文本有界但可能漏掉口语细节，原文 episode 不截断，检索层用原文与槽位补足。
- **画像与心智分开**：画像记录长期稳定属性；心智库规划记录场景化主观状态，但当前未实现。不要把两者混为同一张表。

## License / 数据说明

本仓库为代码与评测方法仓库；不附带第三方数据集原文、私人对话或外部知识库评测结果。`docs/reports/` 中引用的外部公开数据集（如 LoCoMo）仅用于本地复现实验，相关数据不随仓库分发。
