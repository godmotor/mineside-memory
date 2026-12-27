# 记忆库

实现位于 `APP/Mineside/Cells/Memory/`：

- 核心写入/检索/摘要/提示词：`MemoryContext.swift`、`MemoryRouter.swift`、`FactExtractor.swift`、`MemoryStore.swift`、`MemorySummarizer.swift`、`MemoryRetriever.swift`、`MemoryPrompt.swift`、`CausalLexicon.swift`
- 资产/追踪/指标：`AssetBinder.swift`、`AssetStore.swift`、`MemoryTrace.swift`、`MetricsRecorder.swift`、`MemoryInspector.swift`
- 画像：`ProfileStore.swift`、`ProfileCatalog.swift`、`ProfileRegistry.swift`

验收台位于 `APP/Tests/MemorySession/`，运行 `bash APP/Tests/MemorySession/run.sh`。架构与实现说明见仓库 `docs/ARCHITECTURE.md` 与 `docs/IMPLEMENTATION.md`。
