#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 Swift 的槽位消解结果与 Python 唯一事实源逐条对拍。

`APP/Mineside/Services/Memory/FactExtractor.swift:SlotResolver` 是
`DevelopTools/rag/ingest/resolve.py:resolve_slot` 的移植。移植会漂移，漂移了
「App 侧理解的槽位」就和检索/评测/语料用的键空间不是一回事——而那种分叉不会有任何报错。

用法：python3 -I check_slot_resolution.py <rag_root> <slot_resolution.json>
"""
from __future__ import annotations

import json
import sys
from pathlib import Path


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    rag_root, artifact = Path(sys.argv[1]), Path(sys.argv[2])
    sys.path.insert(0, str(rag_root))
    from ingest.resolve import resolve_slot  # noqa: E402

    rows = json.loads(artifact.read_text(encoding="utf-8"))
    if not rows:
        print("❌ 对拍清单为空")
        return 1

    bad = 0
    for row in rows:
        text = row["text"]
        r = resolve_slot(text)
        py_sid, py_method = r.sid or "", r.method
        ok = (py_sid == row["sid"]) and (py_method == row["method"])
        mark = "✅" if ok else "❌"
        print(f"  {mark} «{text}»  swift=({row['sid'] or '-'} , {row['method']})  "
              f"python=({py_sid or '-'} , {py_method})")
        if not ok:
            bad += 1

    print(f"\n  对拍 {len(rows)} 条，不一致 {bad} 条")
    if bad:
        print("❌ Swift 的槽位消解与 Python 唯一事实源已漂移")
        return 1
    print("✅ Swift SlotResolver 与 Python resolve_slot 逐条一致")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
