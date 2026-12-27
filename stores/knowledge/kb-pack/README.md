# kb-pack — 槽位知识库打包

把记忆系统的**先验知识库**（闭集槽位 + 客体/属性两棵森林 + 值表）打成一个扁平目录，
自校验、可再生成、可版本化。本目录就是交付物，无损不压缩。

## 里面有什么

| 文件 | 内容 | 大小 |
|---|---|---|
| `slots_closed_set.tsv` | 34,854 条闭集槽位（sid\t标签\tdomain），写入的唯一键空间 | 2.3 MB |
| `objects_taxonomy.tsv` | 222 个客体（oid\t标签\tkind\tdomain） | 7.5 KB |
| `value_align.tsv` | 5,104 条单义 值→客体 映射 | 88 KB |
| `tree.json` | 派生结构：客体血统（domain 12 → subdomain → oid）、属性血统（archetype 6 → aid 32）、16 限定词、极性黑名单 5 对、L0–L4 相似档位定义 | 44 KB |
| `kb.py` | 纯 stdlib 加载器 + 自检（不依赖 rag 仓库） | 5 KB |
| `gen_pack.py` | 从 rag 唯一事实源再生成 tree.json / manifest.json | 6 KB |
| `manifest.json` | 版本号（槽位数+内容哈希前 8 位）、每个文件 sha256、来源文件 sha256、已知问题 | — |

## 验证（30 秒）

```bash
cd stores/knowledge/kb-pack
python3 kb.py          # 自检：闭集判定/血统/兄弟分轴/极性/值反查 全过 → exit 0
python3 - <<'EOF'
import json, hashlib, pathlib
m = json.loads(pathlib.Path("manifest.json").read_text())
for name, meta in m["files"].items():
    d = hashlib.sha256(pathlib.Path(name).read_bytes()).hexdigest()
    assert d == meta["sha256"], name
print("✅ 全部文件 sha256 与 manifest 一致，version =", m["version"])
EOF
```

## 再生成（词典变了之后）

```bash
python3 stores/knowledge/kb-pack/gen_pack.py .    # 在仓库根目录从 rag 源重派生 tree.json + manifest
```

版本号跟着内容走：`34854-01cc3332` = 槽数 + slots tsv 的 sha256 前 8 位。
加槽位 → 数和哈希都变 → 新版本自动成立；只增不改，旧事实零迁移。

## 结构口径（tree.json 里都带着数）

- **槽位 = aid.oid@qualifier**（乘积空间，不是单树）：32 属性 × 222 客体 × 16 限定词，
  kind 白名单过滤后 3,979 个 base 组合，均值 8.76 个限定词 → 34,854。
- **两条血统**：客体（domain→subdomain→oid，59 个不同 subdomain 名）；属性（archetype→aid）。
- **兄弟分轴**：同 oid 异 aid = 危险档（431/496 对共享 kind，其中极性相反 5 对：
  like/hate、good_at/bad_at、pricey/cheap、received/give、daily/rare）；
  同 aid 异 oid = 安全档。
- **值表覆盖**：语料 10,795 个值，单义 5,104 进表、多义 5,691 被丢（苦瓜属 7 客体，查不到）。

## 已知问题（manifest.known_issues 同步记录）

1. 读取闸门 `slotConstraint` 只生成 `@base`：写进 `@childhood_q` 的事实会被
   `allows` 精确相等整批过滤（L1 断裂，待修——修法见 tree.json 的 similarity_levels）。
2. compose 消解恒查 `@base`：限定词轴只有 exact 整标签命中可达。
3. 值反查只覆盖 47%（5,104/10,795）。
4. 槽位只认「事实形」句子：台词库落槽 1.0%、真实用户输入 1.7%（2026-11 实测口径）。

## 扩展纪律

**只增不改**：加槽位 = 改 `rag/factlib/taxonomy.py` → 跑 `gen_pack.py` → 三份 tsv 重生成
→ 新版本号。改名/删除 = 换度量衡，旧事实会被闸门杀掉（`facts` 表无外键救不了语义）。
