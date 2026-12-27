# stores/ 导航

本仓库把可运行代码集中在 `APP/Mineside/Cells/Memory/`，`stores/` 只保留各库的入口说明、基准资产与占位状态，不再使用指向仓库外的符号链接。

| 目录 | 状态 | 入口 |
|---|---|---|
| [memory/](memory/README.md) | 已实现 | 核心记忆 + 验收台 |
| [role_profile/](role_profile/README.md) | 存储/目录/Agent 已实现；聊天双写未接入 | `APP/Mineside/Cells/Memory/Profile*.swift`、`benchmark/` |
| [user_profile/](user_profile/README.md) | 同上；含画像 MCP | `stores/ProfileAgent.swift`、`benchmark/` |
| [knowledge/](knowledge/README.md) | 仅保留共享先验知识包 `kb-pack/` | 独立文档 KB 服务不在本仓库范围 |
| [work_experience/](work_experience/README.md) | 仅入口说明，无独立实现 | 原 App 的 MemoryHub / SkillLibrary 不在本仓库 |
| [role_mind/](role_mind/README.md) | **未实现** | 占位 `.gitkeep` |
| [user_mind/](user_mind/README.md) | **未实现** | 占位 `.gitkeep` |
