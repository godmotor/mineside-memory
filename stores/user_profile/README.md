# 用户画像库（`user_profile`）

- 实现：`APP/Mineside/Cells/Memory/ProfileStore.swift`、`ProfileCatalog.swift`、`ProfileRegistry.swift`（与角色画像共用代码、按主体分库）
- 画像 MCP：`stores/ProfileAgent.swift`（`profile_lookup` / `profile_edit`）
- 字段目录：`APP/Mineside/Cells/Memory/profile_fields_v1.tsv`（928 字段）+ manifest
- 验收：`APP/Tests/ProfileStoreHarness.swift`；`benchmark/` 的说明、probe 与 round-trip 数据（见 `benchmark/README.md`）

状态：存储、目录、MCP、小规模 round-trip 已实现；聊天主链路自动双写/证据抽取/身份解析**未接入**。`benchmark/` 里的 probe 结果是小规模诊断探针，不代表完整评测，见 `docs/EVALUATION.md` 与 `docs/TODO.md`。
