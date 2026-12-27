#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""生成/更新 kb-pack：从 rag 唯一事实源派生 tree.json，并写 manifest.json。

用法（在仓库根或 kb-pack 目录均可）：
    python3 gen_pack.py [mineside_repo_root]

产物全部落在本目录（扁平一层）：
    tree.json      —— 两棵森林 + 限定词 + 极性黑名单（派生结构，可删可再生成）
    manifest.json  —— 版本号、每个文件的 sha256、来源文件的 sha256、已知问题

本脚本不改 rag 源、不改 App 词典；只读。
"""
from __future__ import annotations

import hashlib
import json
import sys
from collections import Counter, defaultdict
from datetime import datetime, timezone
from pathlib import Path

PACK = Path(__file__).resolve().parent
ROOT = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else PACK.parent.parent
RAG = ROOT / "DevelopTools/rag"
sys.path.insert(0, str(RAG))

from factlib.taxonomy import ATTRS, OBJECTS, QUALIFIERS, TEMPORAL_ATTRS  # noqa: E402
from ingest.closed_set import closed_set  # noqa: E402


def sha(p: Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


# ---------- 1. 派生 tree.json ----------
cs = closed_set()
oid_index = {}
for o in OBJECTS:
    oid_index[o.oid] = {
        "label": o.label, "kind": o.kind,
        "subdomain": o.subdomain, "domain": o.domain, "vtype": o.vtype,
    }
subdomain_of = defaultdict(list)   # domain → [subdomain]
for o in OBJECTS:
    if o.subdomain not in subdomain_of[o.domain]:
        subdomain_of[o.domain].append(o.subdomain)

aid_index = {}
for a in ATTRS:
    aid_index[a.aid] = {
        "label_template": a.label, "question_template": a.q,
        "archetype": a.archetype, "kinds": list(a.kinds),
        "qualifiable": a.qualifiable, "temporal": a.aid in TEMPORAL_ATTRS,
    }

kind_sets = {a.aid: set(a.kinds) for a in ATTRS}
sib = [(x.aid, y.aid) for x in ATTRS for y in ATTRS
       if x.aid < y.aid and kind_sets[x.aid] & kind_sets[y.aid]]
POLARITY_PAIRS = [("like_most", "hate_most"), ("good_at", "bad_at"),
                  ("pricey", "cheap"), ("gift_received", "gift_give"),
                  ("daily", "rare")]
for p in POLARITY_PAIRS:
    assert tuple(sorted(p)) in [tuple(sorted(s)) for s in sib], p

qual = cs.by_sid
base_combos = sum(1 for s in qual.values() if s.qualifier == "")
qual_dist = Counter(s.qualifier for s in qual.values())
aid_by_arch = defaultdict(list)
for a in ATTRS:
    aid_by_arch[a.archetype].append(a.aid)

pool = json.loads((RAG / "data/value_pools.json").read_text())["pools"]
owner: dict[str, set] = defaultdict(set)
for oid, vals in pool.items():
    for v in vals:
        owner[v].add(oid)
n_unamb = sum(1 for s in owner.values() if len(s) == 1)

tree = {
    "counts": {
        "slots": len(qual), "labels": len(cs.label_of), "ambiguous_labels": len(cs.ambiguous_labels),
        "objects": len(OBJECTS), "attrs": len(ATTRS), "qualifiers": len(QUALIFIERS),
        "domains": len({o.domain for o in OBJECTS}),
        "subdomains": len({o.subdomain for o in OBJECTS}),
        "archetypes": len(aid_by_arch), "base_combos": base_combos,
        "value_pools_distinct": len(owner), "value_pools_unambiguous": n_unamb,
        "value_pools_ambiguous": len(owner) - n_unamb,
        "value_align_rows": sum(1 for _ in (PACK / "value_align.tsv").open(encoding="utf-8")),
        "attr_kind_sibling_pairs": len(sib), "attr_kind_total_pairs": len(ATTRS) * (len(ATTRS) - 1) // 2,
    },
    "oid": oid_index,
    "domain_to_subdomains": dict(subdomain_of),
    "aid": aid_index,
    "archetype_to_aids": dict(aid_by_arch),
    "qualifiers": [["base", ""]] + [[qid, qlabel] for qid, qlabel in QUALIFIERS[1:]],
    "qualifier_distribution": dict(qual_dist),
    "polarity_pairs": [list(p) for p in POLARITY_PAIRS],
    "polarity_rule": "同 oid 异 aid 是危险兄弟（先查 polarity_pairs）；同 aid 异 oid 才是安全兄弟",
    "similarity_levels": [
        ["L0", "同 sid，100%"], ["L1", "同 aid.oid 异 qualifier（当前读取闸门只生成 @base，L1 需改 allows）"],
        ["L2", "同 oid 异 aid（危险：先过极性黑名单）"], ["L3", "同 aid 异 oid（安全：同一问法换客体）"],
        ["L4", "同 subdomain / domain / kind（只兜底，不顶替精确答案）"],
    ],
}
(PACK / "tree.json").write_text(json.dumps(tree, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")

# ---------- 2. manifest ----------
import subprocess  # noqa: E402
head = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--short=12", "HEAD"],
                      capture_output=True, text=True).stdout.strip()
slots_sha = sha(PACK / "slots_closed_set.tsv")
files = {}
for f in sorted(PACK.glob("*")):
    if f.name in ("manifest.json",) or f.name.startswith("."):
        continue
    files[f.name] = {"sha256": sha(f), "bytes": f.stat().st_size}

sources = {}
for rel in ["DevelopTools/rag/factlib/taxonomy.py", "DevelopTools/rag/ingest/closed_set.py",
            "DevelopTools/rag/ingest/resolve.py", "DevelopTools/rag/data/value_pools.json",
            "APP/Mineside/Cells/Memory/slots_closed_set.tsv",
            "APP/Mineside/Cells/Memory/value_align.tsv",
            "APP/Tests/MemorySession/gen_memory_lexicon.py"]:
    sources[rel] = sha(ROOT / rel)

manifest = {
    "pack": "mineside-slot-kb",
    "version": f"34854-{slots_sha[:8]}",
    "generated_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
    "git_head": head,
    "files": files,
    "sources_sha256": sources,
    "known_issues": [
        "读取闸门 slotConstraint 已带限定词（L1 修复 2026-11-20）：@childhood_q 的事实不再被 @base 约束杀掉",
        "value_align 已改为多义全量导出 + aid 消歧（2026-11-26）：32,094 对；跨 kind 多义能钉死，同 kind 多义（苦瓜属 7 个 food 客体）aid 钉不死 → 仍诚实弃权",
        "extract 已改为 exact/compose 双路比拼（compose 标签严格更长才胜）：「在行的运动」不再被 2 字裸标签「运动」(plain.sport) 盖掉 good_at.sport",
        "ATTR_KEYWORDS 新增：爱吃/一般去/都去/在行/拿手/下不了嘴（Swift+Python 同步，2026-11-26）",
        "compose 消解仍恒查 @base 的问题已修（qualifier 识别）；18 题三臂：S 6→9、P 13→14，B/E 对照组零扰动",
        "槽位只认事实形句子：Selen 台词落槽 1.0%、真实用户输入 1.7%（2026-11 实测）",
        "MemoryRetriever.swift:247 注释已过期：often_go.bookstore 现在在闭集内，其 illegal 示例不成立；illegal 只在 kind 越界时可达（闭集=kind 白名单的纯展开）",
    ],
    "notes": "加槽位=只增不改：sid 是兼容契约，facts 表无外键；改名/删除会使旧事实被闸门整批杀掉。",
}
(PACK / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
print("version:", manifest["version"])
print("files:", ", ".join(f"{k}({v['bytes']}B)" for k, v in files.items()))
print("counts:", json.dumps(tree["counts"], ensure_ascii=False))
