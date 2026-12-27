#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""kb-pack 加载器（纯 stdlib，不依赖 rag 仓库，拿到 kb-pack 目录就能跑）。

暴露的查询全部对着 tree.json + 三份 tsv：
    kb = KB.load()                       # 在 kb-pack 目录里
    kb.lookup(aid, oid, qualifier)       # 闭集判定（非法组合 → None）
    kb.slot(sid) -> dict                 # 单条槽位
    kb.ancestors(oid)                    # ['口味偏好', '饮食']  客体血统
    kb.siblings_by_oid(sid)              # 同 oid 异 aid（危险档：先过 polarity）
    kb.siblings_by_aid(sid)              # 同 aid 异 oid（安全档）
    kb.polarity_opposite(a, b)           # 极性黑名单判定
    kb.object_of_value("西红柿")          # 值 → 客体（多义值不在表内 → None）

自检：python3 kb.py   —— 全部断言过 → exit 0。
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

PACK = Path(__file__).resolve().parent


class KB:
    def __init__(self, pack: Path):
        self.tree = json.loads((pack / "tree.json").read_text(encoding="utf-8"))
        self.manifest = json.loads((pack / "manifest.json").read_text(encoding="utf-8"))
        self.by_sid: dict[str, dict] = {}
        self.label_of: dict[str, str] = {}
        for line in (pack / "slots_closed_set.tsv").read_text(encoding="utf-8").splitlines():
            c = line.split("\t")
            if len(c) < 3:
                continue
            sid = c[0]
            dot, at = sid.index("."), sid.index("@")
            self.by_sid[sid] = {"sid": sid, "label": c[1], "domain": c[2],
                                "aid": sid[:dot], "oid": sid[dot + 1:at],
                                "qualifier": sid[at + 1:]}
            self.label_of[c[1]] = sid
        self.oid = self.tree["oid"]
        self.aid = self.tree["aid"]
        self.valueOwners: dict[str, list[str]] = {}
        for line in (pack / "value_align.tsv").read_text(encoding="utf-8").splitlines():
            c = line.split("\t")
            if len(c) >= 2:
                self.valueOwners.setdefault(c[0], []).append(c[1])
        self._polarity = {frozenset(p) for p in self.tree["polarity_pairs"]}

    @classmethod
    def load(cls, pack: Path = PACK) -> "KB":
        return cls(pack)

    # ---- 闭集判定 ----
    def lookup(self, aid: str, oid: str, qualifier: str = "base") -> str | None:
        sid = f"{aid}.{oid}@{qualifier or 'base'}"
        return sid if sid in self.by_sid else None

    def slot(self, sid: str) -> dict | None:
        return self.by_sid.get(sid)

    # ---- 两棵森林 ----
    def ancestors(self, oid: str) -> list[str]:
        o = self.oid[oid]
        return [o["subdomain"], o["domain"]]

    def siblings_by_oid(self, sid: str) -> list[str]:
        """同 oid 异 aid —— 危险档：调用方必须先过 polarity_opposite。"""
        s = self.slot(sid)
        assert s is not None, f"闭集外 sid: {sid}"
        return [k for k, v in self.by_sid.items()
                if v["oid"] == s["oid"] and v["aid"] != s["aid"] and v["qualifier"] == s["qualifier"]]

    def siblings_by_aid(self, sid: str) -> list[str]:
        """同 aid 异 oid —— 安全档：同一问法换客体。"""
        s = self.slot(sid)
        assert s is not None, f"闭集外 sid: {sid}"
        return [k for k, v in self.by_sid.items()
                if v["aid"] == s["aid"] and v["oid"] != s["oid"] and v["qualifier"] == s["qualifier"]]

    def polarity_opposite(self, a: str, b: str) -> bool:
        return frozenset((a, b)) in self._polarity

    # ---- 值反查（多义全保留，消费端 aid 消歧） ----
    def objects_of_value(self, value: str) -> list[str]:
        """值 → 客体候选集。苦瓜 → 7 个客体；西红柿 → [vegetable]。"""
        return self.valueOwners.get(value, [])

    def object_of_value(self, value: str) -> str | None:
        """旧口径：仅单义值返回 oid，多义返回 None（调用方走 objects_of_value 消歧）。"""
        owners = self.valueOwners.get(value, [])
        return owners[0] if len(owners) == 1 else None


def _selftest() -> int:
    kb = KB.load()
    c = kb.tree["counts"]
    assert c["slots"] == 34854 and len(kb.by_sid) == 34854, "槽位数漂移"
    assert len(kb.label_of) == c["labels"] and c["ambiguous_labels"] == 0, "标签唯一性破坏"

    # 闭集判定：合法 / 非法（kind 越界）/ qualifier
    assert kb.lookup("like_most", "fruit") == "like_most.fruit@base"
    assert kb.lookup("like_most", "fruit", "childhood_q") == "like_most.fruit@childhood_q"
    assert kb.lookup("often_go", "vegetable") is None, "kind 越界必须 None（often_go 只许 place）"
    assert kb.lookup("hate_most", "bookstore") == "hate_most.bookstore@base", \
        "闭集=kind 白名单的纯展开：白名单内组合全部在集内"

    # 客体血统
    assert kb.ancestors("fruit") == ["口味偏好", "饮食"], kb.ancestors("fruit")

    # 兄弟分轴 + 极性
    so = kb.siblings_by_oid("like_most.fruit@base")
    assert "hate_most.fruit@base" in so, "同 oid 兄弟应含 hate_most.fruit"
    assert kb.polarity_opposite("like_most", "hate_most"), "极性黑名单必须拦 like/hate"
    assert not kb.polarity_opposite("like_most", "recent"), "同 oid 兄弟不全危险，黑名单只拦那 5 对"
    sa = kb.siblings_by_aid("like_most.fruit@base")
    assert "like_most.vegetable@base" in sa and "hate_most.vegetable@base" not in sa

    # 值反查：单义直接采信；多义全保留候选（消费端 aid 消歧，同 kind 多义仍弃权）
    assert kb.object_of_value("西红柿") == "vegetable"
    assert len(kb.objects_of_value("苦瓜")) == 7, "苦瓜应保留 7 个客体候选"
    assert kb.object_of_value("苦瓜") is None, "同 kind 多义按旧口径返回 None（诚实弃权）"

    print(f"✅ kb self-test 通过  version={kb.manifest['version']}  git={kb.manifest['git_head']}")
    print(f"   {c['slots']} slots / {c['objects']} oid / {c['attrs']} aid / "
          f"{c['qualifiers']} qualifiers / base {c['base_combos']}")
    return 0


if __name__ == "__main__":
    sys.exit(_selftest())
