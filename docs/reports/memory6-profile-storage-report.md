# 角色/用户画像：字段目录与 SQL 存储验证记录

## 这次修正的边界

画像不是“所有关于某人的事实”，而是主体**低频更新、长期稳定、可以描述主体本身**的信息。

**目标范围（非接入现状）**：这里的「用户画像」不限于产品使用者。它覆盖本地或社交平台的每位对话参与者，也覆盖他们提到的亲朋好友，包括没有可绑定平台账号的关系人。术语见 [《画像与记忆库术语》](../GLOSSARY.md)。

例如，小林说「我妈喜欢喝茶」：原话由小林说出，亲属关系以小林为参照，偏好描述的是小林的妈妈。能区分该人物且证据符合字段要求时，写到母亲的画像并保留转述来源。未消解的称谓只保留为来源或候选，不写进使用者画像，也不跟别人提到的「我妈」合并。

适合画像的例子：

- 出生日期、长期居住地、籍贯、教育经历。
- 长期职业/行业、长期健康限制、家庭构成。
- 明确表达的长期喜好、长期厌恶、稳定技能和稳定特征。

不适合画像的例子：

- 某次去过的城市、景点、餐馆或路线。
- 某次购买、收到礼物、第一次见面、最近发生的大事。
- 当前短期在用的东西、最近换的东西、周末安排、某个场合下的状态。
- “小时候喜欢过什么”这类带明确时间阶段的经历，当前先作为事件/历史信息。

例如：`小林去过上海` 是事件；不能据此写入 `小林长期居住地=上海`。只有明确陈述“上海是小林长期居住地”，或有独立可靠来源确认，才允许进入长期居住地画像字段。

## 用户画像的可信证据（目标写入规则）

- 对话证据写入完全由确定性规则完成。证据只取**原句 + 该句所在的 `episode`**：规则从原始消息逐字摘取支撑画像的原句，并关联其所在的对话片段。原句及其归属必须可回查；`episode` 用来核对发言人、指代和语境。
- 不调用模型选取或补写证据，不改写或拼接原句，不用摘要替代原句或 `episode`。规则找不到支持断言的原句、无法核对其所在的 `episode`，或无法确认画像主体时，不写正式画像。
- 例如小林发来「昨晚我去逛街。我妈喜欢喝茶。」：证据原句是「我妈喜欢喝茶。」，不是整条消息，也不是改写后的「小林的妈妈喜欢喝茶」。若规则能确认画像主体且符合字段要求，偏好归母亲，来源仍标小林转述。

## 范围

本轮建立角色画像与用户画像的**固定字段目录、SQLite 存储和直接写入边界**。没有接入聊天、角色包种子、`MemoryHub`、QQ/微信桥或模型抽取；没有读取或写入真实画像数据库。

正式画像记录必须使用稳定、已消解的主体和实体引用。目录外字段、未消解主体、带人称代词的正式字面量、无命名空间实体均拒绝写入。`source_quote` 是溯源原话，按字节原样保存，不是正式画像内容，因此允许保留原话中的人称代词。

## 目录来源与规模

来源是既有闭集 `slots_closed_set.tsv`：**34,854** 行。

```text
source_sha256 = 01cc3332af7aaa7265adc41c8401dc5cc540c63eefccf9b9265f3b47e40be84d
```

重新按“长期稳定画像”筛选后，原始闭集画像字段为 **410** 行；本轮加入 **163** 个交互/推荐/职业等画像投影槽位，以及从既有 `like_most` / `hate_most` 对象导出的 **355** 个普通 `like` / `dislike` 关系，总目录为 **928** 行。字段是否来自一条带时间的来源事件，不是排除画像关系的理由：同一句明确偏好陈述可以同时写记忆和画像。

这批新增槽位不复制聊天原话。聊天抽取的目标行为是对证据齐全的明确画像断言双写：记忆库记录“发言人在何时说了什么”，画像库记录被描述者的 `like` / `dislike` / `pref` / `avoid` / 能力关系，并关联规则摘取的原句及该句所在的 `episode`。普通“喜欢苹果”写 `like.fruit=苹果`，明确“最喜欢苹果”才写 `like_most.fruit=苹果`。单次动作或没有画像谓词的事件仍只写记忆。新增类别包括交互偏好、内容偏好、决策偏好、工作偏好、心理支持偏好（仅明确表达）、推荐偏好、推荐排除和职业能力。

output_sha256 = ba7c1557f243dc78d51f754adcd78e5cbfc5789ac48e7b2d4b436e3552f6d657

字段结构为 6 列：`id / label / domain / aid / oid / qualifier`；ID、标签均唯一；所有 qualifier 都是 `base`，画像库不使用 `recent_q`、`childhood_q`、`busy_q` 等上下文条件轴。

目录包含：

- `like_most`：长期明确喜好候选。
- `hate_most`：长期明确厌恶候选。
- `like` / `dislike`：普通的明确喜欢/不喜欢；与 `like_most` / `hate_most` 分开，避免夸大语义。
- `good_at` / `bad_at`：技能、职业、运动、菜系等稳定能力候选；仅保留技能型客体。
- `plain`：稳定属性，以及新增的身份字段：出生日期、长期居住地、籍贯、教育经历。

目录明确排除：

- `often_go`、`recent`、`new_change`、`weekday`、`weekend` 等时态/场景属性。
- `childhood`、`want`、`recommend`、`ideal`、`proud`、`daily`、`rare` 等不直接等于长期画像的属性。
- 事件域、事件/购买/礼物/关系字段、隐私字段和价格字段。
- 城市、景点、餐馆、路线等 place 客体，避免把“去过/喜欢的地方”误当住址。
- 既有闭集没有的身份概念不伪装成旧槽位，而是以显式核心字段加入：`birth_date`、`residence`、`hometown`、`education`。

这是一份**确定性字段目录**，不是聊天原话副本。上游须分别确认发言人、画像主体、语义和证据；“喜欢苹果”这类明确画像断言在归属清楚且符合证据要求时，可与来源记忆在同一次抽取中写入。指代未消解、语义含混、只有一次动作或短期状态时，只保留记忆或画像候选。

## 存储契约

`ProfileStore` 的每个 SQLite 文件有三张表：

| 表 | 内容 |
| --- | --- |
| `profile_metadata` | schema format、角色/用户 kind、字段目录 digest |
| `profile_fields` | 固定字段：`id`、`label`、`domain`、`aid`、`oid`、`qualifier` |
| `profile_records` | 主体、字段、literal/entity 值、source ID、原话、RFC3339 时间、Unix 时间、`previous_id` 版本链 |

路径由 `ProfileRegistry` 选择：

- 角色：`Application Support/Mineside/Profiles/role_profile/<character UUID>.sqlite3`
- 用户：`Application Support/Mineside/Profiles/user_profile/<SHA-256(normalized subject) 前 32 位>.sqlite3`

约束：

- 角色/用户数据库带 kind 品牌，不能互开；字段目录的完整元数据及 digest 漂移都会拒绝打开。
- 所有字段元数据必须完整且与 `aid.oid@qualifier` 一致；空元数据不能建库。
- 同一 `(subject, field, source_id)`：完全相同的重放不新增记录；内容不同的重放拒绝。
- 最新值按 `observed_at`，不是写入顺序。迟到的旧事实只插入历史，并重连新旧版本链；同秒以记录 ID 定序。
- `qq:123.0` 在写入、查询和路径选择中归一为 `qq:123`；`qq:123.4` 拒绝，绝不静默截断。
- 非 `role:` 主体不能进入角色库；`role:` 主体不能进入用户库，读与写均受此限制。
- 值中的“我/你/他/她/它”等中英日人称形式拒绝；这是保守字符串闸门，尚非上下文指代消解器，可能误杀名称或标题。

## 已跑验证

### 目录生成/哈希

```sh
PYTHONPATH=DevelopTools python3 -m unittest -v test_profile_catalog
PYTHONPATH=DevelopTools python3 DevelopTools/profile_catalog.py \
  APP/Mineside/Cells/Memory/slots_closed_set.tsv \
  APP/Mineside/Cells/Memory/profile_fields_v1.tsv \
  APP/Mineside/Cells/Memory/profile_fields_v1.manifest.json
```

实际：**3/3 Python tests OK**；当前目录 **928** 行、列宽均为 6、ID/label 唯一、source/output SHA-256 与 manifest 一致；其中外部画像投影槽位 **163** 行、从既有偏好对象导出的普通喜欢/不喜欢关系 **355** 行，事件域 **0** 行，限定轴仍只有 `base`。

### 独立 Swift/SQLite 端到端台

以临时目录、独立 module cache 编译 `ProfileStore.swift`、`ProfileCatalog.swift`、`ProfileRegistry.swift` 和 `ProfileStoreHarness.swift`，再执行。最新结果（独立仓库复核）：`COMPILE_EXIT=0`、`RUN_EXIT=0`、`PROFILE_STORE_PASS checks=73 catalog_stress=10000`（本报告早期版本记录为 58 checks）。存储行为测试覆盖角色/用户分库、字段元数据、主体边界、QQ 归一、代词门控、迟到事实、更新链、source 重放和 10,000 行容量压力；目录断言已同步到当前 **928** 个字段，并额外验证普通 `like.fruit` 与 `like_most.fruit` 语义分离。

### App target

完整 `xcodebuild` 仍未通过：既有 `CellRecorder` / `CellRecord` 和 `speechError` / `speechGeneration` 错误仍在。画像源文件使用独立 harness 验证；完整 App 集成尚未完成。

## 明确未接入 / 待裁决

| 项目 | 状态 |
| --- | --- |
| 聊天中的画像/记忆双写抽取 | 未接入；目标行为是明确画像断言同时写来源记忆与画像，不是二选一路由 |
| 对话画像的证据抽取与校验 | 未接入；当前 `ProfileStore` 接收 `sourceID` 和 `sourceQuote`，未从原始消息抽取原句，也未核验原句属于所关联的 `episode` |
| 语义判定 | 未接入；目录只定义字段，尚无“直接画像断言 / 仅事件 / 含混候选”判定器 |
| 人物主身份解析 | 未接入；`ProfileRegistry` 仅规范化输入，不解析 `IdentityRegistry` 的 QQ/微信别名到主身份 |
| 多人及关系人归属 | 未接入；现有本地聊天记忆按角色打开库，轮次写入仍以 `user` / `assistant` 区分。待验收：同场两位联系人各说「我妈」不串人；提及亲友的稳定属性归到亲友并保留发言人；只说共同经历时，不生成任何人的偏好 |
| 角色画像主体真源 | 待裁决：角色 UUID 还是 `memoryNamespace` |
| 角色包画像导入 | 未接入 |
| 字段逐项语义、人审、类型/基数、敏感字段策略 | 未完成 |
| 完整 App 构建/安装/GUI | 未通过/未验 |
