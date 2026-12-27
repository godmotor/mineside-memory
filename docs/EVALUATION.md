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

**最新结果：197 checks，0 failures，ALL PASS。**（在清理后的独立暂存仓库中重新运行确认，`EXIT=0`）

| 子套件 | checks | 说明 |
|---|---:|---|
| `EventExtractionHarness.swift` | 27 | 四槽事件语法、时间锚、例外、pending 窗口、recap |
| `SummaryExtractionHarness.swift` | 9 | 摘要双侧表示、有界性 |
| `SummaryPromptBudgetHarness.swift` | 11 | 剥离标记后的摘要候选完整 + 有界 |
| `QueryTrigramHarness.swift` | 13 | 长问句/中英混合 trigram |
| `SummaryRankingHarness.swift` | 39 | FTS 池整词、组件打分、摘要/事件排序、recap 回归 |
| `FamilyEventRecallHarness.swift` | 83 | 家人参与 ≠ 偏好槽位、事件召回边界 |
| `CausalLexiconHarness.swift` | 43 | 读↔书等动作—对象关系、跨词召回 |
| `ExtractorGrammarHarness.swift` | 54 | 抽取器词法/语法、限定词对齐 |
| 完整会话主干 + 反例自检 | 其余 | 发送路径、写入→20 轮→召回、角色隔离、删除、停止真停、埋点、图片不丢、三层路由、摘要压缩、长程上界、负分支、词典逐字节校验、Swift/Python 槽位对拍 8/8、反例自检 4 组 |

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

## 3. LoCoMo 中文长对话回放（核心评测）

- 数据集：LoCoMo 中文版（`locomo10_zh.json`），10 组对话，共 **1,986** 个问题。
- 配置：中等档紧凑检索（`compactRetrieval = true`，摘要片段 ≤3，事件分项过滤），使用最终 Swift 二进制顺序回放全部 10 段。
- 口径：**仅检索证据**，不调用答题 LLM 与 LLM judge。`base_pass` 为评测脚本给出的全量上下文证据轮命中基线（可评分上限）；`strict PASS` 为当前检索块包含证据轮的严格通过；`useful` 为内容 bigram 与证据轮重叠（排除问句词）≥3 的宽松有用信息判定。

### 3.1 总览

| 指标 | 结果 |
|---|---:|
| 问题数 | 1,986 |
| 严格证据轮 PASS | **1,375 / 1,973 = 69.69%**（13 题 UNSCORABLE 不计入分母） |
| 非对抗类（cat1–4）严格 PASS | **1,006 / 1,527 = 65.88%** |
| 全量上下文基线（cat1–4） | 1,409 / 1,527 = 92.27% |
| 全量上下文基线（全部可评分） | 1,850 / 1,973 = 93.77% |
| 最终召回块平均行数 | 3.20 行/题 |
| 宽松有用精度 | **80.13%** |
| 任一有用信息覆盖 | **97.13%** |
| 最终召回块 tokens（cl100k_base 近似） | **354.4 / 题**（中位 340，最大 1,485） |
| 优化前召回块 tokens（早期记录，未在最终批次复算） | 12,273.0 / 题 |
| token 降幅（相对上述记录） | **−97.1%** |
| 完整 prompt tokens / 字符 | 2,725.0 / 2,883.6 |
| 召回块字符 | 298.1 |
| `<记忆>` 块 tokens | 2,042.0（摘要段 1,301.1 + 近窗原文 730.9） |
| 本机模型调用 tokens | **0**（无 LLM / embedding） |

### 3.2 按检索层拆分

| 检索层 | 行/题 | 宽松有用精度 | tokens/题 |
|---|---:|---:|---:|
| 摘要 `summary` | 3.00 | 80.94% | 345.34 |
| 事件 `event` | 0.18 | 73.74% | 7.72 |
| 事实 `fact` | 0.02 | 19.05% | 0.39 |
| 合计（含格式） | 3.20 | 80.13% | 354.4 |

事实层在最终紧凑档只保留槽位约束/短偏好查询，因此占比极低（0.02 行/题），精度受小分母影响；LoCoMo 的主要信息载体是摘要片段与事件。

### 3.3 按类别

| LoCoMo 类别 | 题数 | 宽松有用精度 | 任一有用覆盖 | 严格证据 PASS | 基线 PASS |
|---|---:|---:|---:|---:|---:|
| cat1 多跳/单跳事实 | 282 | 91.55% | 99.65% | 49 | 201 |
| cat2 时间推理 | 321 | 82.25% | 95.95% | 229 | 312 |
| cat3 常识/推断 | 96 | 72.70% | 89.58% | 34 | 68 |
| cat4 单跳/开放域 | 841 | 77.33% | 97.15% | 694 | 828 |
| cat5 对抗性问题 | 446 | 77.62% | 97.98% | 369 | 441 |

失败桶（全部 1,986）：`PASS 1,375`、`summary_prefix_only 353`、`event_stored_not_rendered 230`、`UNSCORABLE 13`、`write_absent 15`。库状态：LoCoMo 10 会话合计写入 **672 events / 722 summaries**。

### 3.4 严格片段口径（辅助）

- 严格片段精度（召回行逐字包含 gold summary piece 或事件原文）：**21.54%**
- 至少包含一个 gold 片段/事件的问题比例：**59.57%**
- 平均 gold 行数：0.69/题

该口径比“证据轮命中”更苛刻（摘要片段通常不是原句逐字），只用于分析检索行与黄金片段的字面对齐，不作为主指标。

### 3.5 速度与内存（早期性能记录，待最终构建复测）

> **注意**：下表来自工作区 HTML 报告记录的早期性能跑（独立计时探针），不是 12 月 27 日最终证据批次的同批计时。最终跑日志显示 LoCoMo 按会话串行 real 合计约 532 s，且 11/500 个 LongMemEval 隔离库出现过词典模板复制的 `disk I/O error` 回退；因此延迟/RSS 应视为早期记录，发布前需用同一最终二进制重测。可复算的库大小见备注。

| 项 | 早期记录 |
|---|---|
| LoCoMo 10 会话顺序回放总耗时 | 151.74 s（4 并发墙钟约 51.0 s）；摊薄 76.4 ms/题（含写入+摘要+检索+prompt） |
| 纯写入（10 会话） | 19.84 s / 约 302.3k tokens = 0.066 s/k tokens |
| 检索部分 | 131.9 s，摊薄 66.4 ms/题（按会话 39.8–80.0 ms/题） |
| 单会话进程峰值 RSS（10 会话顺序） | 平均 120.4 MiB；最高 145.5 MiB；最低 73.8 MiB |
| SQLite 用户库大小（最终批次实测） | LoCoMo 10 会话平均 4.57 MiB（4.20–4.71）；静态词典模板 3.90 MiB |
| LoCoMo 单题回放（conv-43，680 turns 全量写入 + 1 题） | 早期记录 2.41–2.47 s，峰值 RSS 43.2 MiB |

## 4. LongMemEval 回放（英文长会话）

- 规模：**500** 题；其中 **479** 题可评分（21 题 `NO_ANSWER_TURN` 不计入分母）。
- 最终中等档紧凑检索：**473 / 479 PASS = 98.75%**；与优化前净通过数持平（2 升 2 降）。
- 分段严格指标：`session_partial_strict = 433`，`piece_aware_session_strict = 497`（497/500，口径为片段感知的会话证据命中）。
- 证据：896 个证据 turn；事件存储 276 / 命中 227；摘要存储 892 / 命中 885 / 渲染 890。
- 平均库存：每库 **39.414 events、61.184 summaries、0 facts**。
- 召回块：**2,304.4 tokens/题**（英文路径未启用中文片段压缩）；完整 prompt 字符 21,114.3、召回块字符 10,135.5、prompt tokens 5,099.4。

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

> 同 §3.5 的说明：下表来自早期独立计时探针；最终 LongMemEval 证据批次日志的每样本 real 均值约 19.3 s，明显高于早期记录的 5.05–5.21 s。正式发布前需用同一最终二进制重测，表中仅作量级参考。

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
