# TODO：未实现与待办

> 本文件是仓库的未实现清单。**不要把以下设计/占位当作已实现功能**；当前可运行能力以 `README.md`、`docs/ARCHITECTURE.md` 与 `APP/Mineside/Cells/Memory/` 为准。

## 1. 明确未实现的模块

### 1.1 角色心智库（`role_mind`）

- **状态**：未实现。仓库仅有占位文件 `stores/role_mind/.gitkeep`，没有 schema、存储类、抽取器、检索逻辑或测试。
- **目标**：描述角色在不同场景下的状态、感受、情绪、想法、认知与反应（与角色画像的长期稳定属性区分）。
- **建议验收**：
  - 设计独立的场景/状态记录模型与 SQLite schema，明确与 `facts/events/summaries` 的边界；
  - 记录来源 episode 与原句，支持时间/场景条件；
  - 提供至少一组读写/隔离/负例测试；
  - 在未完成前保持 `.gitkeep` 占位，不提供假接口。

### 1.2 用户心智库（`user_mind`）

- **状态**：未实现。仓库仅有占位文件 `stores/user_mind/.gitkeep`，没有运行代码。
- **目标**：记录用户表达的主观状态、感受、情绪、想法、认知及其在具体场景下的反应；与用户画像（长期稳定属性）分开，且不能把一次性场景状态写成稳定偏好。
- **建议验收**：
  - 与 `role_mind` 共享或复用一套明确的心智记录契约，但按角色/用户主体隔离；
  - 明确场景条件、来源原句、时效和冲突更新规则；
  - 用“平时喜欢热闹 vs 今天人多紧张”这类例证测试画像/心智不互相覆盖。

### 1.3 memory-forge（角色记忆生成 agent）

- **状态**：未实现。本仓库**没有** `memory-forge` 的运行代码、骨架或训练数据；历史方案资料未随仓库发布，不应被引用为已实现能力。
- **目标（待重新立项）**：从角色背景/设定生成自洽的长期记忆包，包含：
  - 角色背景与时间线约束；
  - 记忆生成/门控/一致性校验流程；
  - 训练数据格式与可执行质量闸门；
  - 与 `MemoryStore` / `ProfileStore` 的导入协议和去重/来源标记；
  - 可复现的离线验收（自洽性、重复退化、泛化、召回）。
- **明确不做**：把旧设计文档中“已搭骨架”的表述当现状；在未实现前不在 README 中宣称任何 memory-forge 功能。

## 2. 设计阶段 / 未落地项

| 项 | 当前状态 | 待办 |
|---|---|---|
| 四模块运行时重构 | 仅目标设计 `docs/design/memory-architecture-target.md`；代码仍为规则版 `FactExtractor`/`EventExtractor`/`MemoryStore`/`MemoryRetriever` | 落地 `TextDecoder` / `SlotEncoder` / `StructuredEncoder` / `MemoryEngine` 契约；迁移旧库并保持只读影子比对 |
| 条件槽位支持 | 闭集有 qualifier 轴（`@base/@childhood_q/...`），但 `slotConstraint` 只生成 `@base`；`compose` 消解也主要查 `@base` | 实现跨 qualifier 的检索与写入门控，修复 `@childhood_q` 等事实被 `allows` 过滤的问题 |
| 值→客体反查覆盖 | 基础 `value_align.tsv` 为 5,112 行版本；`stores/knowledge/kb-pack/value_align.tsv` 为较新 32,094 行 | 统一资源版本并由生成脚本校验；评估未覆盖值与多义词策略 |
| 向量检索 | `events.embedding`、`asset_vec` 仅占位列；当前全走 BM25/词面/规则 | 如需语义召回，补充本地 embedding 方案并保持检索可解释与离线降级 |
| 欧拉图自纠错 | 只有 `word-network/euler_taxonomy_l2_draft.tsv`、审查笔记与 fixture 生成脚本；无运行时模块 | 若采用：实现关系一致性校验并接入离线审核/重排，不影响当前检索主路径 |
| 同义/近义词网 | 词网 pilot 未生产化；当前主要依赖闭集/对象词表、`CausalLexicon.semantic_related` 与代码内表 | 对 pilot 误判建立人工审核集，补反义/上下位/多义词约束后再评估是否接入 |
| `membershipVeto` | 仅计算并写入 trace，未作为硬拦截 | 补充标签覆盖护栏后再决定是否启用为 gate，避免误杀逐字标签题 |
| 检索文件死分支 | `MemoryRetriever.swift` 残留 `if true` / `if false` / 字符串恒等判断等死分支 | 清理并补回归，减少维护债务 |

## 3. 画像子系统集成缺口

以下能力已由 `docs/reports/memory6-profile-storage-report.md` 明确列为未接入：

- 聊天中的画像/记忆**双写抽取**：同一句明确画像断言应同时写来源记忆和画像，目前尚未接入聊天主链路。
- 对话画像的**证据抽取与校验**：`ProfileStore` 接收 `sourceID`/`sourceQuote`，但尚未从原始消息自动规则抽取原句，也未核验原句所属 episode。
- **语义判定**：区分“直接画像断言 / 仅事件 / 含混候选”的分类器未实现。
- **人物主身份解析**：`ProfileRegistry` 只做输入规范化，未解析 `IdentityRegistry` 的 QQ/微信别名到主身份。
- **多人及关系人归属**：尚未验收“同场两位联系人各说‘我妈’不串人”“亲友稳定属性归亲友并保留发言人”。
- **角色画像主体真源**：使用角色 UUID 还是 `memoryNamespace` 待裁决。
- **角色包画像导入**：未接入。
- **字段逐项语义、人审、类型/基数、敏感字段策略**：未完成；完整 App 构建/GUI 未验证。

## 4. 测试与环境待办

- `scripts/verify-memory-tiers.sh` 需要完整会话编译清单；改动共享源码后应重跑并更新基线。
- `DevelopTools/word_network_pilot.py --qwen4` 的可选教师路径依赖 `memory6_pipeline.py`，应明确外部模型/依赖说明或拆成独立实验目录。
- `stores/knowledge/kb-pack/value_align.tsv`（32,094 行）与 `APP/Mineside/Cells/Memory/value_align.tsv`（5,112 行）版本不一致，需统一来源并加逐字节校验。
- 清理旧文档与脚本中指向已不存在路径的引用（例如旧 README 指向仓库外的架构文档、旧 `DevelopTools/kb-pack` 路径、`word-network/README.md` 引用的不存在报告）。
- 为 `MemorySession`、画像 harness 增加可选的顶层脚本，减少手动复制编译命令。

## 5. 优先级建议

1. **P0**：保持 `MemorySession` 197 项与画像 73 项稳定；统一 `value_align` 资源版本并补回归；明确文档/仓库边界（不再混入其他知识库评测）。
2. **P0**：如产品需要画像落地，先打通“聊天消息 → 原句证据定位 → 语义判定 → 画像双写”的最小闭环，再扩多人与关系人。
3. **P1**：角色心智库、用户心智库的表结构与最小读写闭环（先有 schema/存储/测试，再接抽取与检索）。
4. **P1**：memory-forge 重新立项，先定义输入背景格式、训练数据契约、质量闸门与导入协议；在此之前不发布半成品实现声明。
5. **P2**：四模块运行时重构、条件槽位、向量预留启用、欧拉图自纠错、词网生产化。
