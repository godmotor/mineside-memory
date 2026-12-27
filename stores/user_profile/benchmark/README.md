# 用户画像基准与探针

- `profile_episode.py`：小规模画像检索探针。数据不随仓库分发，可用环境变量 `LOCOMO_ZH_DATA` 指向 LoCoMo 中文 JSON、`LONGMEM_DATA_DIR` 指向 LongMemEval 数据目录。
- `profile_episode_results.json`：上述 9 个探针的历史结果快照（含外部 LLM 裁判字段；小样本，仅作诊断）。
- `ProfileRoundTrip.swift`：3 条教育经历记录的写入/重启读取 round-trip 助手，编译时与 `ProfileStore.swift`、`ProfileCatalog.swift`、`ProfileRegistry.swift` 一起编译。
- `profile_roundtrip.json`：round-trip 使用的输入数据与预期记录。
- `ProfileAgentHarness.swift`：原 App 的 stdio MCP 客户端验收脚本；依赖完整 App 的 `StdioMCPClient.swift` / MCP 类型，**未随本独立仓库分发**。本仓库已验证 `ProfileAgent.swift` 可独立编译，并通过原始 JSON-RPC stdio 冒烟（initialize / tools/list / add / lookup）。
