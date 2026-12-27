#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""生成端侧记忆层要用的三份词典资源。**全部从既有事实源导出，不手写、不按语料挑词。**

| 产物 | 来源（唯一事实源） | 干什么用 |
|---|---|---|
| `slots_closed_set.tsv` | `DevelopTools/rag/ingest/closed_set.py`（taxonomy 确定性纯展开） | 槽位键空间：写入时「这段话是哪个槽位」只能落在这里面 |
| `objects_taxonomy.tsv` | `DevelopTools/rag/factlib/taxonomy.py:OBJECTS` | 客体表：oid ↔ 客体词，用于「属性词 × 客体词」组合式消解 |
| `value_align.tsv` | `DevelopTools/rag/data/value_pools.json` + `ingest.resolve.VALUE_OBJECT_OVERRIDES` | 值 → 客体（苦瓜→蔬菜）：用户不点客体名时，靠值反查客体 |
| `memory_slot_extensions.tsv` + `memory_slot_extensions.manifest.json` | `profile_fields_v1.tsv` 中的普通 like/dislike 槽投影 | 355 个普通偏好槽位，不改基础闭集 |

**为什么必须生成**：手抄一份子集会让 App 的键空间与 Python 侧（检索/评测/训练语料）
悄悄分叉，也会给「按验收语料挑词」留后门——那正是反作弊条款要挡的事。

`value_align.tsv` 包含两类条目：从 `value_pools.json` 导出的单一归属值，以及单独声明的
`VALUE_OBJECT_OVERRIDES` 主归属例外。其余多义值仍弃权；例外必须在 Python 源词表中显式登记，
不得从 benchmark gold 自动生成。

用法：
    python3 -I gen_memory_lexicon.py <out_dir>
"""
from __future__ import annotations

import csv
import hashlib
import json
import sys
from pathlib import Path

RAG = Path(__file__).resolve().parents[3] / "DevelopTools" / "rag"
MEMORY = Path(__file__).resolve().parents[2] / "Mineside" / "Cells" / "Memory"


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def emit_memory_slot_extensions(slots_path: Path, out_dir: Path) -> tuple[int, str]:
    """Project explicit ordinary like/dislike slots without changing the base closed set."""
    profile_path = MEMORY / "profile_fields_v1.tsv"
    profile_manifest_path = MEMORY / "profile_fields_v1.manifest.json"
    if not profile_path.is_file() or not profile_manifest_path.is_file():
        raise RuntimeError("profile slot catalog or manifest is missing")

    profile_bytes = profile_path.read_bytes()
    profile_manifest_bytes = profile_manifest_path.read_bytes()
    profile_manifest = json.loads(profile_manifest_bytes)
    slot_bytes = slots_path.read_bytes()
    source_slot_sha = sha256(slot_bytes)
    if profile_manifest.get("source_slot_count") != 34854:
        raise RuntimeError("profile catalog is not based on the pinned 34,854-slot closed set")
    if profile_manifest.get("source_sha256") != source_slot_sha:
        raise RuntimeError("profile catalog source hash does not match generated base slots")
    if profile_manifest.get("output_sha256") != sha256(profile_bytes):
        raise RuntimeError("profile catalog output hash does not match its manifest")

    rows: list[tuple[str, str, str]] = []
    with profile_path.open(encoding="utf-8", newline="") as stream:
        for line_no, row in enumerate(csv.reader(stream, delimiter="\t"), 1):
            if len(row) != 6:
                raise RuntimeError(f"profile catalog row {line_no} has {len(row)} columns")
            sid, label, domain, aid, oid, qualifier = row
            if aid not in {"dislike", "like"}:
                continue
            if qualifier != "base" or not sid.endswith("@base"):
                raise RuntimeError(f"ordinary preference slot is not base-qualified: {sid}")
            if domain == "事件":
                raise RuntimeError(f"event slot cannot enter the preference extension: {sid}")
            if sid != f"{aid}.{oid}@{qualifier}":
                raise RuntimeError(f"slot id does not match its catalog columns: {sid}")
            rows.append((sid, label, domain))

    rows.sort()
    expected_count = profile_manifest.get("direct_preference_projection_field_count")
    if len(rows) != expected_count or expected_count != 355:
        raise RuntimeError(f"expected 355 direct preference slots, found {len(rows)}")
    if len({row[0] for row in rows}) != len(rows):
        raise RuntimeError("duplicate slot IDs in ordinary preference extension")
    if len({row[1] for row in rows}) != len(rows):
        raise RuntimeError("duplicate slot labels in ordinary preference extension")

    extension_path = out_dir / "memory_slot_extensions.tsv"
    extension_bytes = "".join("\t".join(row) + "\n" for row in rows).encode("utf-8")
    extension_path.write_bytes(extension_bytes)
    manifest = {
        "format": 1,
        "kind": "memory_slot_extensions",
        "columns": ["sid", "label", "domain"],
        "count": len(rows),
        "attributes": ["dislike", "like"],
        "source_slot_count": 34854,
        "source_slot_sha256": source_slot_sha,
        "profile_catalog_sha256": sha256(profile_bytes),
        "profile_catalog_manifest_sha256": sha256(profile_manifest_bytes),
        "output_sha256": sha256(extension_bytes),
    }
    manifest_path = out_dir / "memory_slot_extensions.manifest.json"
    manifest_path.write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    return len(rows), sha256(extension_bytes)


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    out_dir = Path(sys.argv[1])
    out_dir.mkdir(parents=True, exist_ok=True)

    sys.path.insert(0, str(RAG))
    from factlib.taxonomy import OBJECTS  # noqa: E402
    from ingest.closed_set import closed_set  # noqa: E402
    from ingest.resolve import VALUE_OBJECT_OVERRIDES  # noqa: E402

    cs = closed_set()

    # ---- 1) 闭集槽位（sid / label / domain；aid·oid·qualifier 由 sid 解析） ----
    rows = sorted((s.sid, s.label, s.domain) for s in cs.by_sid.values())
    slots_path = out_dir / "slots_closed_set.tsv"
    with slots_path.open("w", encoding="utf-8", newline="\n") as f:
        for sid, label, domain in rows:
            f.write(f"{sid}\t{label}\t{domain}\n")

    # ---- 2) 客体表（去重，同名 oid 只留第一个，与 taxonomy 的 _objects 一致） ----
    seen, objs = set(), []
    for o in OBJECTS:
        if o.oid in seen:
            continue
        seen.add(o.oid)
        objs.append((o.oid, o.label, o.kind, o.domain))
    objs.sort()
    objects_path = out_dir / "objects_taxonomy.tsv"
    with objects_path.open("w", encoding="utf-8", newline="\n") as f:
        for oid, label, kind, domain in objs:
            f.write(f"{oid}\t{label}\t{kind}\t{domain}\n")

    # ---- 3) 值 → 客体（只收无歧义） ----
    pools = json.loads((RAG / "data" / "value_pools.json").read_text(encoding="utf-8"))["pools"]
    owners: dict[str, set] = {}
    for oid, vals in pools.items():
        for v in vals:
            owners.setdefault(v, set()).add(oid)
    unamb = {v: next(iter(o)) for v, o in owners.items() if len(o) == 1 and v.strip()}
    for value, oid in VALUE_OBJECT_OVERRIDES.items():
        if oid not in seen:
            raise RuntimeError(f"value override references unknown object: {value} -> {oid}")
        if value in unamb and unamb[value] != oid:
            raise RuntimeError(f"value override conflicts with unambiguous source: {value}")
        unamb[value] = oid
    value_path = out_dir / "value_align.tsv"
    with value_path.open("w", encoding="utf-8", newline="\n") as f:
        for v, oid in sorted(unamb.items()):
            f.write(f"{v}\t{oid}\n")

    extension_count, extension_sha = emit_memory_slot_extensions(slots_path, out_dir)

    stats = cs.stats()
    print(f"[lexicon] slots={len(rows)} -> {slots_path.name} ({slots_path.stat().st_size} B)")
    print(f"[lexicon] objects={len(objs)} -> {objects_path.name} ({objects_path.stat().st_size} B)")
    print(f"[lexicon] values={len(unamb)} (歧义弃权 {sum(1 for o in owners.values() if len(o) > 1)}) "
          f"-> {value_path.name} ({value_path.stat().st_size} B)")
    print(f"[lexicon] memory_extensions={extension_count} sha256={extension_sha}")
    print(f"[lexicon] closed_set stats={stats}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
