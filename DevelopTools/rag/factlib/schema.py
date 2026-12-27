"""事实库 v3 数据结构（与 v2 条目逐字兼容）+ JSONL IO + 文本归一化/判定口径。"""
from __future__ import annotations

import json
import re
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Iterable, Iterator

# --------------------------------------------------------------------------
# 归一化与判定（与 llm-profiler/run_4b_probe.py 的 loose/strict 同思路）
# --------------------------------------------------------------------------
_WS = re.compile(r"\s+")
_PUNCT = {"，": ",", "。": ".", "？": "?", "！": "!", "：": ":", "；": ";",
          "（": "(", "）": ")", "、": ",", "“": '"', "”": '"', "‘": "'", "’": "'"}


def norm(s: str) -> str:
    s = _WS.sub("", str(s).lower())
    return "".join(_PUNCT.get(c, c) for c in s)


def strict_hit(value: str, text: str) -> bool:
    """严格口径：归一化后整串出现。"""
    return norm(value) in norm(text)


def loose_hit(value: str, text: str) -> bool:
    """宽松口径：值的全部字符按序出现（允许中间插入修饰）。"""
    t, v = norm(text), norm(value)
    if not v:
        return False
    it = iter(t)
    return all(c in it for c in v)


# --------------------------------------------------------------------------
# 数据结构
# --------------------------------------------------------------------------
@dataclass
class Entity:
    eid: str                 # user | selen | person:小林 | pet:咪咪
    label: str               # 用户 | Selen | 小林 | 咪咪
    etype: str               # user | selen | person | pet
    group: str = ""          # family | friend | colleague | ""
    meta: dict = field(default_factory=dict)


@dataclass
class Slot:
    sid: str                 # food.vegetable.dislike@base
    label: str               # 最讨厌的蔬菜
    domain: str              # 饮食
    subdomain: str = ""
    value_type: str = "misc"  # vegetable / drink / place ...
    archetype: str = "pref"   # pref / habit / possession / event / relation / fact
    oid: str = ""             # 客体 id（诊断用）
    aid: str = ""             # 属性 id
    qualifier: str = ""       # 小时候 / 最近 / 出差时 ...


@dataclass
class Fact:
    fid: str
    entity: str
    entity_type: str
    domain: str
    subdomain: str
    slot: str
    slot_label: str
    value: str
    value_type: str
    archetype: str
    value_prior: int = 3
    valid_from: str = ""
    status: str = "current"          # current | superseded
    superseded_by: str | None = None
    statements: dict = field(default_factory=dict)     # {"user": [...], "selen": [...]}
    questions: dict = field(default_factory=dict)      # {"user": "...", "selen": "..."}
    template_ids: dict = field(default_factory=dict)
    gate: dict = field(default_factory=dict)
    source: str = "det"
    canonical_text: str = ""

    # ---- v2 兼容视图（gen_pipeline.py 只认 d/g/u/s/ut/sr/q/fid）----
    def to_v2(self) -> dict:
        st = self.statements
        qs = self.questions
        if self.entity_type == "selen":
            return {"fid": self.fid, "d": self.slot_label, "g": self.domain,
                    "u": "", "s": self.value,
                    "ut": [], "sr": st.get("selen", []),
                    "q": {"u": "", "s": qs.get("selen", "")},
                    "entity": self.entity, "slot": self.slot, "status": self.status}
        return {"fid": self.fid, "d": self.slot_label, "g": self.domain,
                "u": self.value, "s": "",
                "ut": st.get("user", []), "sr": [],
                "q": {"u": qs.get("user", ""), "s": ""},
                "entity": self.entity, "slot": self.slot, "status": self.status}

    def canonical(self) -> str:
        """检索索引用规范文本：实体 + 槽位 + 值。"""
        return self.canonical_text or f"{self.entity_label()}的{self.slot_label}是{self.value}"

    def entity_label(self) -> str:
        return {"user": "用户", "selen": "Selen"}.get(self.entity, self.entity.split(":", 1)[-1])

    def to_json(self) -> str:
        return json.dumps(asdict(self), ensure_ascii=False)


# --------------------------------------------------------------------------
# JSONL IO
# --------------------------------------------------------------------------
def write_jsonl(path: Path, rows: Iterable[dict]) -> int:
    path.parent.mkdir(parents=True, exist_ok=True)
    n = 0
    with open(path, "w", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
            n += 1
    return n


def read_jsonl(path: Path) -> Iterator[dict]:
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line:
                yield json.loads(line)


def write_json(path: Path, obj) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False, indent=2)
