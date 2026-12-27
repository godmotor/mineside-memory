"""闭集槽位空间（E2 的唯一真相源）。

闭集 = `factlib/taxonomy.py` 的 客体(OBJECTS) × 属性(ATTRS) × 限定词(QUALIFIERS) 全展开，
按 kind 相容性过滤、按 QUALIFIER_ALLOW 过滤。**本模块不改 taxonomy，只读**。

为什么要单独一个模块而不是直接调 `taxonomy.build_slots(cfg)`：
`build_slots` 带 `random.Random(seed)` 且受 `qualifier_rate` / `max_slots` 裁剪，
产出的是「这一轮生成用到的槽位」；闭集要的是「**语法上合法**的全部槽位」——
判据必须是确定性的纯展开，否则「闭集」随配置漂移，E2 的判据就不可复现。

sid 形如 `aid.oid@qualifier`，与 `factlib.cardinality.split_sid` 同一口径。
"""
from __future__ import annotations

from dataclasses import dataclass
from functools import lru_cache

from factlib.cardinality import cardinality_of
from factlib.taxonomy import ATTRS, OBJECTS, QUALIFIERS, QUALIFIER_ALLOW, TEMPORAL_ATTRS


def _iter_slots():
    """确定性展开（无 RNG、无裁剪）。顺序 = OBJECTS × ATTRS × QUALIFIERS，稳定可复现。"""
    for o in OBJECTS:
        for a in ATTRS:
            if o.kind not in a.kinds:
                continue
            head = f"{a.aid}.{o.oid}"
            base_label = a.label.format(o=o.label)
            yield (f"{head}@base", base_label, o.domain, o.subdomain, o.vtype,
                   a.archetype, o.oid, a.aid, "")
            if not a.qualifiable or a.aid in TEMPORAL_ATTRS:
                continue
            allowed = QUALIFIER_ALLOW.get(a.archetype, set())
            for qid, qlabel in QUALIFIERS[1:]:
                if qid not in allowed:
                    continue
                yield (f"{head}@{qid}", f"{qlabel}{base_label}", o.domain, o.subdomain,
                       o.vtype, a.archetype, o.oid, a.aid, qlabel)


@dataclass(frozen=True)
class CSlot:
    sid: str
    label: str
    domain: str
    subdomain: str
    value_type: str
    archetype: str
    oid: str
    aid: str
    qualifier: str

    @property
    def cardinality(self) -> str:
        # 判据的唯一真相在 factlib/cardinality.py；这里只是转发，不复制逻辑。
        return cardinality_of(self.sid)


@lru_cache(maxsize=1)
def slots() -> tuple[CSlot, ...]:
    return tuple(CSlot(*row) for row in _iter_slots())


class ClosedSet:
    """闭集索引：sid ↔ label，且**只认闭集内的 sid**。"""

    def __init__(self):
        self._slots = slots()
        self.by_sid = {s.sid: s for s in self._slots}
        self._label_to_sids: dict[str, list[str]] = {}
        for s in self._slots:
            self._label_to_sids.setdefault(s.label, []).append(s.sid)
        # 标签 → sid。标签在闭集内**可能不唯一**（同一标签由不同 (aid,oid) 产出时），
        # 此时不做静默选择：标记为歧义，抽取器必须拒绝（否则键空间被悄悄合并）。
        self.label_of: dict[str, str] = {}
        self.ambiguous_labels: dict[str, list[str]] = {}
        for lab, sids in self._label_to_sids.items():
            if len(sids) == 1:
                self.label_of[lab] = sids[0]
            else:
                self.ambiguous_labels[lab] = sorted(sids)
        self.labels_by_len = sorted(self.label_of, key=len, reverse=True)
        # 客体 / 属性维度索引（供组合式消解用）
        self.objects_by_label: dict[str, list[str]] = {}
        for o in OBJECTS:
            self.objects_by_label.setdefault(o.label, []).append(o.oid)
        self.slots_by_oid: dict[str, list[CSlot]] = {}
        self.slots_by_aid: dict[str, list[CSlot]] = {}
        for s in self._slots:
            self.slots_by_oid.setdefault(s.oid, []).append(s)
            self.slots_by_aid.setdefault(s.aid, []).append(s)

    def __len__(self) -> int:
        return len(self._slots)

    def contains(self, sid: str) -> bool:
        """闭集成员判定 —— E2 的唯一闸门。"""
        return sid in self.by_sid

    def get(self, sid: str) -> CSlot | None:
        return self.by_sid.get(sid)

    def sid_for_label(self, label: str) -> str | None:
        return self.label_of.get(label)

    def lookup(self, aid: str, oid: str, qualifier: str = "") -> str | None:
        """按 (属性, 客体, 限定词) 组装 sid 并做闭集判定；非法组合返回 None。"""
        q = qualifier or "base"
        sid = f"{aid}.{oid}@{q}"
        return sid if sid in self.by_sid else None

    def stats(self) -> dict:
        return {
            "n_slots": len(self._slots),
            "n_labels": len(self.label_of),
            "n_ambiguous_labels": len(self.ambiguous_labels),
            "n_objects": len(self.objects_by_label),
            "n_attrs": len({a.aid for a in ATTRS}),
        }


_CS: ClosedSet | None = None


def closed_set() -> ClosedSet:
    global _CS
    if _CS is None:
        _CS = ClosedSet()
    return _CS
