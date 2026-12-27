"""B5 基数维度（cardinality）：一个 (实体, 槽位) 能同时持有几个 current 值。

只有两档，没有第三档：

  - `single`（**默认**）：一个 (实体, 槽位) 只能有一个 current 值。写入新值 = **更新**，
    旧值被置为 superseded。这是 v3 之前**唯一**存在的语义 —— G1「槽位-实体唯一(current)」
    就是它的判据，而库里 0 个「同 (实体,槽位) 多 current」组合正是它的产物。
  - `many`：一个 (实体, 槽位) 可以**并存多个**不同 current 值。写入新值 = **追加**，
    不 supersede 任何旧值。「常玩的游戏」「常听的音乐」「常去的地方」「收到过的礼物」
    本来是集合 —— 旧模型把它们当 single，一个实体只能留一个 current，是建模错误，
    而不是数据错误（数据被忠实执行了错误的模型）。

为什么是这个形状 —— 判据必须是 `cardinality_of(sid)` 这个纯函数，而不是只给 Slot 加字段：

  分片事实行（`facts-*.jsonl`）只带 `slot`(sid) 与 `status`，**不带槽位对象**；
  而写入路径、G1、新门控三处都要判基数。若基数只挂在 Slot 对象上，从事实行出发就查不到
  —— 于是必然出现「某个入口写死 single」的缝（本仓已经栽过同类跟头：G6 的 `endswith("h")`、
  build_pools 的 `0.52 if exemplars`）。所以判据统一收在 `cardinality_of(sid)`：
  纯函数、无 IO、确定性，事实层与槽位层同一把尺子。
  `Slot.cardinality` 只是它的**物化视图**（落盘/供人看），不是第二处真相。

sid 形如 `aid.oid@qualifier`（例：`often_play.game_platform@childhood_q`）。
登记按 **aid（属性）**：属性才决定「这个槽位问的是什么」，同一属性下所有客体同基数；
`aid.oid` 级覆盖留给「同属性但某客体不同基数」的例外。
"""
from __future__ import annotations

import collections
import copy
import json
from pathlib import Path
from typing import Callable, Iterable, Iterator

from .schema import Fact, norm

SINGLE = "single"
MANY = "many"

# --------------------------------------------------------------------------
# 登记表：属性(aid) 级默认
# --------------------------------------------------------------------------
# 判据是语义的：这些属性问的是「一个集合」而不是「一个答案」。
#   「你常玩的游戏是什么」→ 人能同时常玩好几个，答一个不是"更新了前一个"。
# 反面（保持 single）：like_most（最喜欢的，最高级=唯一）、using_now 之外的 possession、
#   plain（手机号/生日这类唯一规格）、first_time（第一次，唯一）。
MANY_AIDS = frozenset({
    "often_play",      # 常玩的{游戏/活动/物件}
    "often_listen",    # 常听的音乐
    "often_go",        # 常去的地方
    "often_eat",       # 常吃的
    "often_keep",      # 常备的
    "daily",           # 每天都用的
    "rare",            # 很少碰的
    "gift_received",   # 收到过的礼物
    "gift_give",       # 送出去的礼物
    "using_now",       # 最近在用的
})

# aid.oid 级覆盖（双向：既能开 many，也能把某个客体拉回 single）
# 为什么需要：often_keep 整体是 many（常备好几样），但「常备的手机型号」是**唯一规格**
# —— 型号不是"常备一批型号"。这类例外必须能逐客体声明，否则只能二选一地牺牲一头。
_SLOT_OVERRIDES: dict[str, str] = {
    "often_keep.phone_model": SINGLE,
    # 「最喜欢的爱好」：最高级形式但客体本身是集合，人确实会并列说好几个。
    "like_most.hobby": MANY,
}


def split_sid(sid: str) -> tuple[str, str]:
    """`often_play.game_platform@childhood_q` → ("often_play", "game_platform")。"""
    head = str(sid).partition("@")[0]
    aid, _, oid = head.partition(".")
    return aid, oid


def cardinality_of(sid: str) -> str:
    """槽位基数判据（唯一入口）：返回 SINGLE 或 MANY。未登记一律 SINGLE（保守默认）。"""
    aid, oid = split_sid(sid)
    ov = _SLOT_OVERRIDES.get(f"{aid}.{oid}")
    if ov is not None:
        return ov
    return MANY if aid in MANY_AIDS else SINGLE


def is_many(sid: str) -> bool:
    return cardinality_of(sid) == MANY


# --------------------------------------------------------------------------
# 写入路径：基数决定「更新」还是「追加」
# --------------------------------------------------------------------------
class FactStore:
    """事实写入端 —— **唯一**入口，新值走这里才知道该 supersede 还是该并存。

    旧模型的这条逻辑散在 `build.py`：`select_values` 逐实体只取一个值（single 的默认），
    `cur_index = {(slot, entity): f}` 用字典**假定**每对只有一条 current（多出来的被静默
    丢弃）。字典键就是「基数=1」这个假设的物理形态。这里把它显式化。
    """

    def __init__(self, card_of: Callable[[str], str] = cardinality_of):
        self.card_of = card_of
        self.facts: list[Fact] = []
        self._by_group: dict[tuple[str, str], list[Fact]] = collections.defaultdict(list)

    def write(self, f: Fact) -> list[Fact]:
        """写入一条 current 事实，返回被它 supersede 掉的旧值（many 时必为空表）。

        - single：同 (slot, entity) 的旧 current 全部置 superseded 并回填 superseded_by；
        - many  ：一条都不动 —— 新值与原 current 值**并存**。
        重复值不阻止写入（那是数据质量问题，由 G9 的 distinct 判据抓），但并存计数
        一律按 norm 去重，绝不让「同一个值写两遍」冒充「基数 >= 2」。
        """
        card = self.card_of(f.slot)
        f.status = "current"
        f.superseded_by = None
        grp = self._by_group[(f.slot, f.entity)]
        superseded: list[Fact] = []
        if card == SINGLE:
            for old in grp:
                if old.status == "current":
                    old.status = "superseded"
                    old.superseded_by = f.fid
                    superseded.append(old)
        grp.append(f)
        self.facts.append(f)
        return superseded

    def current(self, slot: str, entity: str) -> list[Fact]:
        return [f for f in self._by_group.get((slot, entity), ()) if f.status == "current"]

    def current_groups(self) -> dict[tuple[str, str], list[str]]:
        """(slot, entity) → 并存的 current 值（norm 去重、排序，确定性）。"""
        out: dict[tuple[str, str], list[str]] = {}
        for key, grp in self._by_group.items():
            vals = sorted({norm(f.value) for f in grp if f.status == "current"})
            if vals:
                out[key] = vals
        return out


def rebuild_status(rows: Iterable[Fact], card_of: Callable[[str], str] = cardinality_of) -> list[Fact]:
    """把一批事实按**写入历史**重放一遍（旧 → 新），得出基数语义下的 status。

    这是批量形态的写入路径（与 `FactStore.write` 同一段代码，不是另一套逻辑）：
      - single 组：只有最新一条是 current，其余 superseded（= 库里现存的样子）；
      - many 组  ：整组都是 current —— 因为 many 槽位的写入从不 supersede。

    用途：真库（`data/factlib_v3_b1b2` 等）是**旧模型**产的，行上的 status 只编码了
    「single 语义下的更新链」。把它按当前基数登记重放，才能看到「若这个槽位一直是 many，
    库里这些行本来该是什么状态」。不改任何 data/ 文件，也不改行里的值。

    **只写副本**（`copy.copy`）：`FactStore.write` 会就地改 status/superseded_by，
    若直接写在入参上，两次重放（如「many 开」与「many 关」的对照）会互相污染 ——
    第二遍会把第一遍的结果改掉，而调用方以为拿的是两份独立结果。这个坑本脚本踩过。
    """
    store = FactStore(card_of)
    for f in sorted(rows, key=lambda x: (x.valid_from, x.fid)):
        store.write(copy.copy(f))
    return store.facts


# --------------------------------------------------------------------------
# 装载（供真库实测）
# --------------------------------------------------------------------------
def load_facts(corpus_dir: str | Path) -> list[Fact]:
    """读一个分片语料目录（`facts-*.jsonl`）→ Fact 列表。与生产同构（只读）。"""
    d = Path(corpus_dir)
    out: list[Fact] = []
    for p in sorted(d.glob("facts-*.jsonl")):
        for line in p.open(encoding="utf-8"):
            r = json.loads(line)
            out.append(Fact(fid=r["fid"], entity=r["entity"], entity_type=r["entity_type"],
                            domain=r["domain"], subdomain=r["subdomain"], slot=r["slot"],
                            slot_label=r["slot_label"], value=r["value"], value_type=r["value_type"],
                            archetype=r["archetype"], value_prior=r.get("value_prior", 3),
                            valid_from=r["valid_from"], status=r["status"],
                            superseded_by=r.get("superseded_by"),
                            statements=r["statements"], questions=r["questions"],
                            template_ids=r["template_ids"], gate=r.get("gate", {}),
                            source=r.get("source", "det"),
                            canonical_text=r.get("canonical_text", "")))
    return out


def coexistence_stats(rows: Iterable[Fact], card_of: Callable[[str], str] = cardinality_of,
                      min_coexist: int = 2) -> dict:
    """many 槽位里「并存 >= min_coexist 个不同 current 值」的组统计（V1 的度量）。

    只统计 many 槽位；single 槽位不参与（它们的唯一性由 G1 判）。
    """
    cur = [f for f in rows if f.status == "current" and card_of(f.slot) == MANY]
    groups: dict[tuple[str, str], set[str]] = collections.defaultdict(set)
    raw: dict[tuple[str, str], list[Fact]] = collections.defaultdict(list)
    for f in cur:
        groups[(f.slot, f.entity)].add(norm(f.value))
        raw[(f.slot, f.entity)].append(f)
    multi = sorted((k for k, vs in groups.items() if len(vs) >= min_coexist),
                   key=lambda k: (-len(groups[k]), k))
    return {"n_many_facts": len(cur), "n_groups": len(groups),
            "n_groups_ge": len(multi), "min_coexist": min_coexist,
            "groups": multi, "sample": [{"slot": k[0], "entity": k[1],
                                         "values": sorted(groups[k])} for k in multi[:5]]}
