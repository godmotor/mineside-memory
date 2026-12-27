# 知识库（`knowledge`）

本仓库只保留共享先验知识包 `kb-pack/`（闭集槽位、对象分类、值对齐及派生结构），供词表来源核对与未来重构参考。

独立的文档知识服务（`kb-service` / `kb-mcp`）与原 `rag/` 离线知识库不在本仓库范围内，其评测结果、外部数据和对比报告也不包含在本仓库中。记忆核心评测口径见 `docs/EVALUATION.md`。

`kb-pack` 自检：

```bash
cd stores/knowledge/kb-pack && python3 kb.py
```

再生成（依赖仓库内 `DevelopTools/rag` 与 `APP/Mineside/Cells/Memory` 资源）：

```bash
python3 stores/knowledge/kb-pack/gen_pack.py .
```
