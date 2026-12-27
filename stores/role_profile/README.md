# 角色画像库（`role_profile`）

- 实现：`APP/Mineside/Cells/Memory/ProfileStore.swift`、`ProfileCatalog.swift`、`ProfileRegistry.swift`
- 字段目录：`APP/Mineside/Cells/Memory/profile_fields_v1.tsv`（928 字段）+ manifest；`slots_closed_set.tsv`
- 验收：`APP/Tests/ProfileStoreHarness.swift`（58 checks + 10,000 行压力）
- 基准：`benchmark/locomo.html`、`benchmark/role_bench.py`、`benchmark/RoleReplay.swift`

状态：存储、目录、版本链、回放基准已实现；聊天主链路中的画像自动双写、证据抽取、语义判定与身份解析**未接入**，见 `docs/TODO.md`。

`role_bench.py` 需要本地准备 LoCoMo 中文数据（默认读取 `data/locomo10_zh.json`，可用环境变量 `LOCOMO_ZH_DATA` 覆盖；数据不随仓库分发）。
