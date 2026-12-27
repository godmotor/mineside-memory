"""槽位消解：自然语句 → 闭集内的 sid（拿不到就**弃权**，不编造）。

两条路径，按置信度递减：
  1. `exact`  —— 闭集标签原样出现在文本里（最长匹配）。置信度 1.0。
  2. `compose`—— 文本里同时出现「客体词」与「属性词」，组装 (aid, oid) 后**回闭集查表**
                 （`ClosedSet.lookup`）。查不到 = 该组合在闭集里非法 → 弃权。
  两路都拿不到 → `None`，调用方把原句丢进「待归类」队列。

客体词表（`OBJECT_SYNONYMS`）是从 `taxonomy.OBJECTS` 的客体标签**泛化**出来的常用中文
说法（菜→蔬菜、下馆子→餐馆…）。这是一份「抽取器自己的词表」，不是按被测语料逐条抄的
映射表——E3 的 gold 映射（`gold_slots.json`）与本文件**完全独立**，抽取器也不读它。
"""
from __future__ import annotations

import csv
import hashlib
import json
import re
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path

from .closed_set import closed_set
from factlib.taxonomy import QUALIFIERS

# --------------------------------------------------------------------------
# 归一化
# --------------------------------------------------------------------------
_PUNCT = {"，": ",", "。": ".", "？": "?", "！": "!", "：": ":", "；": ";",
          "（": "(", "）": ")", "、": ",", "“": '"', "”": '"', "‘": "'", "’": "'"}
_WS = re.compile(r"\s+")
# 小句切分：与 Swift `FactExtractor.clauses` 同口径（按标点切，挡跨句成分拼接）
_CLAUSE_SPLIT = re.compile(r"[，。！？；：,.!?;:~()（）\[\]\"'—]+")


def normalize(text: str) -> str:
    t = _WS.sub("", str(text).lower())
    return "".join(_PUNCT.get(c, c) for c in t)


# --------------------------------------------------------------------------
# 属性词表：aid → 触发词（按长度降序匹配，避免「喜欢」压过「最喜欢」）
# 由 taxonomy.ATTRS 的标签模板泛化而来；只收能唯一定位的说法。
# --------------------------------------------------------------------------
ATTR_KEYWORDS: dict[str, tuple[str, ...]] = {
    "like_most": ("最喜欢", "最爱吃", "最爱喝", "最爱", "最中意", "首选",
                  "本命", "最馋", "最想吃"),
    "like": ("喜欢", "喜爱", "钟爱", "爱吃", "爱喝", "偏好", "爱", "like", "好き"),
    "hate_most": ("最讨厌", "最烦", "最恨", "最受不了", "最不喜欢", "最厌恶", "最反感"),
    "dislike": ("不太喜欢", "不太爱吃", "不太爱喝", "不喜欢", "不爱吃", "不爱喝", "不爱",
                "讨厌", "嫌弃", "受不了", "下不了嘴", "厌恶", "反感"),
    "often_keep": ("常备", "常驻", "常年囤", "常年", "总囤", "囤", "冰箱里", "冰箱最下层"),
    "often_go": ("常去", "常逛", "一般去", "都去"),
    "often_listen": ("常听",),
    "often_play": ("常玩",),
    "often_eat": ("常吃",),
    "recent": ("最近喜欢", "最近迷上"),
    "childhood": ("小时候", "童年"),
    "want": ("一直想要", "想要"),
    "recommend": ("最想推荐", "推荐给"),
    "regret_buy": ("后悔买",),
    "using_now": ("最近在用", "在用"),
    "gift_received": ("收到过", "收到的", "收到"),
    "gift_give": ("送出去", "送过的", "送过"),
    "good_at": ("最擅长", "擅长", "在行", "拿手"),
    "bad_at": ("不擅长",),
    "ideal": ("理想",),
    "new_change": ("最近换",),
    "weekend": ("周末",),
    "weekday": ("工作日",),
    "friend_like": ("朋友喜欢", "朋友爱"),
    "family_like": ("家里人喜欢", "爸妈喜欢", "家人喜欢", "家里人", "爸妈", "家人"),
    "first_time": ("第一次",),
    "memorable": ("最难忘", "难忘", "印象最深", "印象最深刻"),
    "pricey": ("最贵",),
    "cheap": ("最便宜",),
    "secret": ("不想让人知道",),
    "proud": ("最拿得出手",),
    "daily": ("每天都用", "每天用"),
    "rare": ("很少碰", "很少吃"),
    "plain": (),
}

# 客体词表：常用说法 → oid。歧义说法（如「皮肤」= 输入法皮肤 / 游戏皮肤）**不收**，
# 收进来会让两条不同的槽位塌成一条，键空间被悄悄合并。
OBJECT_SYNONYMS: dict[str, str] = {
    # 饮食
    "蔬菜": "vegetable", "菜": "vegetable", "水果": "fruit", "饮料": "drink",
    "咖啡": "coffee", "奶茶": "milk_tea", "茶": "tea", "酒": "liquor", "果汁": "juice",
    "啤酒": "liquor", "红酒": "liquor", "白酒": "liquor", "鸡尾酒": "liquor",
    "汽水": "soda", "酸奶": "yogurt", "小吃": "snack", "主食": "staple", "汤": "soup",
    "甜点": "dessert", "零食": "snack_food", "泡面": "instant_noodle", "蘸料": "condiment",
    "炖汤料": "soup_ingredient", "早餐": "breakfast", "早饭": "breakfast",
    "夜宵": "late_night", "烧烤": "bbq", "外卖": "takeout", "家常菜": "home_dish",
    "海鲜": "seafood", "乳制品": "dairy", "面包": "bakery",
    "街边小吃": "street_food", "餐馆": "restaurant", "饭店": "restaurant",
    "下馆子": "restaurant", "菜系": "cuisine", "干果": "nut", "冰淇淋": "ice_cream",
    "冰品": "ice_cream", "便当": "bento", "下酒菜": "drinking_snack", "粥": "porridge",
    "饺子": "dumpling", "面食": "noodle", "面条": "noodle", "调味料": "spice",
    "蜜饯": "fruit_dry", "火锅底料": "hotpot_base",
    # 生活
    "颜色": "color", "图案": "pattern", "手机壳": "phone_case", "铃声": "ringtone",
    "壁纸": "wallpaper", "输入法皮肤": "app_skin", "枕头": "pillow", "床品": "bedding",
    "台灯": "lamp", "椅子": "chair", "沙发": "sofa", "书桌": "desk", "收纳": "storage",
    "水杯": "cup", "杯子": "cup", "餐具": "tableware", "锅具": "cookware",
    "洗衣液": "laundry_scent", "沐浴露": "body_wash", "洗发水": "shampoo",
    "牙膏": "toothpaste", "毛巾": "towel", "香水": "perfume", "护肤品": "skincare",
    "化妆品": "makeup", "衣服": "clothing", "鞋子": "shoes", "帽子": "hat",
    "袜子": "socks", "眼镜": "glasses", "背包": "backpack", "钱包": "wallet",
    "手表": "watch", "配饰": "accessory", "钥匙挂件": "keychain", "玩偶": "plush",
    "桌面摆件": "desk_decor", "挂画": "wall_art", "雨伞": "umbrella", "文具": "stationery",
    "笔记本": "notebook", "绿植": "plant", "宠物用品": "pet_supply",
    "猫": "pet", "狗": "pet", "猫咪": "pet", "狗狗": "pet",
    "睡前仪式": "ritual", "爱好": "hobby", "收藏品": "collectible", "季节": "season",
    "篮球": "sport", "足球": "sport", "羽毛球": "sport", "乒乓球": "sport", "网球": "sport",
    "排球": "sport", "游泳": "sport", "跑步": "sport", "瑜伽": "sport", "徒步": "sport",
    "爬山": "sport", "骑行": "sport",
    "陶艺": "hobby", "绘画": "hobby", "画画": "hobby", "书法": "hobby", "摄影": "hobby",
    "烘焙": "hobby", "园艺": "hobby", "手工": "hobby", "跳舞": "hobby", "舞蹈": "hobby",
    "健身": "exercise", "钢琴": "instrument", "吉他": "instrument", "小提琴": "instrument",
    "架子鼓": "instrument", "尤克里里": "instrument", "音乐": "genre",
    "电视剧": "tv", "小说": "book", "动画片": "anime",
    "天气": "weather",
    # 习惯
    "起床时间": "wake_time", "入睡时间": "sleep_time", "睡觉时间": "sleep_time",
    "午睡": "nap", "通勤方式": "commute", "通勤时长": "commute_duration",
    "锻炼": "exercise", "喝水": "water", "打扫": "cleaning_habit", "清洁": "cleaning_habit",
    "购物": "shopping_habit", "笔记": "note_habit", "记笔记": "note_habit",
    "周末安排": "weekend_plan", "熬夜": "stay_up_reason", "早起": "morning_hack",
    "专注": "focus_way", "手机使用习惯": "phone_habit", "饮食习惯": "diet_habit",
    "随身必带": "pocket_item", "放松": "break_item",
    # 家庭
    "家庭成员": "family_member", "家人": "family_member", "亲戚": "relative",
    "老家": "hometown", "家乡": "hometown", "宠物": "pet", "宠物名字": "pet_name",
    "宠物零食": "pet_snack", "童年玩具": "childhood_toy", "家庭传统": "family_tradition",
    "家庭活动": "family_activity",
    # 游戏
    "游戏": "game", "游戏模式": "game_mode", "本命角色": "game_char",
    "游戏道具": "game_item", "道具": "game_item", "游戏平台": "game_platform",
    "联机伙伴": "game_buddy", "桌游": "board_game", "游戏配乐": "game_bgm",
    # 事件
    "旅行": "trip", "生日": "birthday", "礼物": "gift", "初次见面": "first_meet",
    "糗事": "embarrassing", "成就": "achievement", "想做的事": "wish",
    "遗憾": "regret", "小确幸": "small_joy", "纪念日": "anniversary",
    # 文娱
    "电影": "movie", "剧": "tv", "番剧": "anime", "动漫": "anime", "书": "book", "播客": "podcast",
    "综艺": "variety", "纪录片": "documentary", "歌手": "artist", "歌": "song",
    "音乐类型": "genre", "曲风": "genre", "乐器": "instrument", "漫画": "comic",
    "偶像": "idol", "作家": "writer",
    # 出行地点
    "城市": "city", "咖啡馆": "cafe", "景点": "scenic", "商场": "mall", "公园": "park",
    "书店": "bookstore", "菜市场": "market", "健身房": "gym", "家附近": "landmark",
    # 财物数码
    "手机型号": "phone_model", "电脑型号": "laptop_model", "耳机": "headphone",
    "键盘": "keyboard", "鼠标": "mouse", "显示器": "monitor", "品牌": "brand",
    "输入法": "input_method", "常用网站": "website",
}

# Explicit value→object overrides are separate from category synonyms. These aliases are
# curated lexical equivalents used by the multilingual preference resolver; they are not
# derived from benchmark gold. Bitter melon/durian retain the existing primary-object policy.
VALUE_OBJECT_OVERRIDES: dict[str, str] = {
    "苹果": "fruit",
    "apple": "fruit",
    "apples": "fruit",
    "りんご": "fruit",
    "リンゴ": "fruit",
    "林檎": "fruit",
    "苦瓜": "vegetable",
    "榴莲": "fruit",
}
OBJECT_SYNONYMS.update(VALUE_OBJECT_OVERRIDES)


@dataclass(frozen=True)
class Resolution:
    sid: str | None
    method: str          # exact | compose | compose_invalid | none
    phrase: str          # 命中的原文片段（`none` 时是给「待归类」队列看的候选）
    confidence: float
    matched_attr: str = ""
    matched_object: str = ""
    proposed: str = ""   # 组合出来的**未经闭集校验**的 sid（aid.oid@base）
    # ↑ 为什么留着：闭集闸门必须**可失败**（V5-①）。若抽取器在生产路径上永远拼不出
    #   闭集外的 sid，那把闸门关掉也就没有任何可观察的差别，「闭集内」这条判据就是空话。
    #   正常路径下 proposed 一律被闸门拦下、进「待归类」；只有 `enforce_closed_set=False`
    #   的消融才让它漏出来——那时 V2 必须报失败。


def _clauses(text: str) -> list[str]:
    """按标点切小句；小句内「客体词」与「属性词」共现才算一次组合式证据。

    整段搜索会把「奶茶我只喝桂花乌龙」里的「茶」和另一小句的「常备」拼到一起，
    小句切分把这种跨句拼接挡掉。
    """
    return [c for c in re.split(r"[,.;:!?~()\[\]\"'—]+", text) if c]


# 单字泛词（菜/汤/茶/酒/书/笔…）会嵌在**值**里（「柚子茶」「排骨汤」）造成假客体命中，
# 所以：闭集标签命中 > 多字同义词 > 单字同义词；单字命中只在同一小句里还有属性词时才采信。
_SINGLE = {s for s in OBJECT_SYNONYMS if len(s) == 1}


_FAMILY_MENTIONS = {"家人", "家里人", "爸妈"}
_FAMILY_PREFERENCE_SUFFIXES = ("喜欢", "偏好", "爱吃", "爱喝", "爱")
_SINGLE_NEXT_ALLOWED = set("是和与跟也都还不最很太比或及了的吧呢啊吗呀哦并但就才之集")
_SINGLE_PREV_ALLOWED = set(
    "吃喝看读听玩买穿养去在到学做逛打写画拍唱弹练囤选送收找用带借租煮烤炒尝试想爱喜"
    "本首部张个只份杯碗盘些点件套支条颗袋瓶盒罐双副台辆架把顿道场次门节堂口串群种款位名支鲜视戏话喜唱首的了着过"
)
_SINGLE_NEXT_BLOCKED = {
    "书": set("签房架籍包桌法记信皮店院馆局画本"),
    "剧": set("情烈场院本透"),
    "歌": set("手舞剧词迷声曲"),
    "茶": set("馆店楼具叶"),
    "酒": set("店吧馆席精"),
    "菜": set("单谱园市场系品肴"),
    "汤": set("圆匙勺"),
    "花": set("瓶园丛灯卷盆生米甲椒茶钱朵"),
    "笔": set("记电试袋筒"),
}
_SINGLE_PREV_BLOCKED = {
    "书": set("新老旧好坏本该书些一几多秘证天图板评遗著"),
    "酒": set("啤红白葡萄鸡尾"),
    "菜": set("饭"),
}
_OBJECT_NEXT_BLOCKED = {
    "舞蹈": set("课班团队室风回练工"),
    "音乐": set("课厅人会节家类"),
    "电影": set("院节"),
    "咖啡": set("店馆"),
    "游戏": set("迷"),
    "瑜伽": set("课馆室垫空练"),
}
_OBJECT_PREV_BLOCKED = {
    "音乐": set("的"),
}


def _is_cjk(ch: str) -> bool:
    return bool(ch) and ("\u3400" <= ch <= "\u9fff" or "\uf900" <= ch <= "\ufaff")


def _attr_occurrence_allowed(text: str, start: int, kw: str, aid: str) -> bool:
    if aid == "family_like" and kw in _FAMILY_MENTIONS:
        tail = text[start + len(kw):]
        for modifier in ("都", "通常"):
            if tail.startswith(modifier):
                tail = tail[len(modifier):]
                break
        if any(tail.startswith(s) for s in _FAMILY_PREFERENCE_SUFFIXES):
            return True
        if tail.startswith("的"):
            rest = tail[1:]
            return any(rest.startswith(s) for s in OBJECT_SYNONYMS)
        return False
    if aid == "friend_like" and start > 0 and text[start - 1] in "女男":
        return False
    if aid == "weekend" and kw == "周末":
        prefix = text[:start]
        if any(prefix.endswith(x) for x in ("上", "下", "上上", "下下", "这个", "那个")):
            return False
    if kw == "爱":
        if start > 0 and text[start - 1] in "可热关亲恩相恋疼钟慈喜友母父兄姐弟妹情仁博偏宠真深厚":
            return False
        if start + 1 >= len(text):
            return False
        if text[start + 1] in "心护惜好人情意恋慕戴美丽尔家国民犬猫车钱和与及跟的了呢吧啊吗呀哦是，。,.!?？":
            return False
    return True


def _first_allowed_attr(text: str, kw: str, aid: str) -> bool:
    start = text.find(kw)
    while start >= 0:
        if _attr_occurrence_allowed(text, start, kw, aid):
            return True
        start = text.find(kw, start + 1)
    return False


def _object_occurrence_allowed(text: str, start: int, surface: str, oid: str) -> bool:
    end = start + len(surface)
    prev = text[start - 1] if start > 0 else ""
    nxt = text[end] if end < len(text) else ""
    prefix = text[:start]
    if prefix.endswith(("无", "没有", "不含", "非")):
        return False
    if nxt in ("者", "感"):
        return False
    if len(surface) > 1 and surface in _OBJECT_PREV_BLOCKED and prev in _OBJECT_PREV_BLOCKED[surface]:
        return False
    if len(surface) > 1 and surface in _OBJECT_NEXT_BLOCKED and nxt in _OBJECT_NEXT_BLOCKED[surface]:
        return False
    if prev in "和跟与同陪" and oid in {"family_member", "best_friend", "relative", "friend_trait"}:
        return False
    if len(surface) != 1:
        return True
    if prev and prev in _SINGLE_PREV_BLOCKED.get(surface, set()):
        return False
    if nxt and nxt in _SINGLE_NEXT_BLOCKED.get(surface, set()):
        return False
    if nxt and _is_cjk(nxt) and nxt not in _SINGLE_NEXT_ALLOWED:
        return False
    if prev and _is_cjk(prev) and prev not in _SINGLE_PREV_ALLOWED:
        if not any(prefix.endswith(kw) for kws in ATTR_KEYWORDS.values() for kw in kws):
            return False
    return True


def _first_allowed_object(text: str, surface: str, oid: str) -> int:
    start = text.find(surface)
    while start >= 0:
        if _object_occurrence_allowed(text, start, surface, oid):
            return start
        start = text.find(surface, start + 1)
    return -1


def _object_hits(text: str) -> list[tuple[float, str, str]]:
    """→ [(score, surface, oid)]。闭集客体标签 +1.0 分（比同义词可信）。"""
    hits: list[tuple[float, str, str]] = []
    for label, oids in closed_set().objects_by_label.items():
        if len(oids) == 1 and _first_allowed_object(text, label, oids[0]) >= 0:
            hits.append((float(len(label)) + 1.0, label, oids[0]))
    for surf, oid in OBJECT_SYNONYMS.items():
        if _first_allowed_object(text, surf, oid) >= 0:
            hits.append((float(len(surf)), surf, oid))
    return hits


def _attr_hits(text: str) -> list[tuple[float, str, str]]:
    hits: list[tuple[float, str, str]] = []
    for aid, kws in ATTR_KEYWORDS.items():
        for kw in kws:
            if _first_allowed_attr(text, kw, aid):
                hits.append((float(len(kw)), kw, aid))
    # 最高级偏好已经在场时，「小时候/童年」是时间限定词，不占属性词名额。
    if any(aid in {"like_most", "hate_most"} for _, _, aid in hits):
        hits = [hit for hit in hits if hit[2] != "childhood"]
    return hits


def _best_compose(text: str) -> tuple[float, tuple[str, str] | None, tuple[str, str] | None]:
    """在**单个小句**内找最佳 (属性词, 客体词) 组合。返回 (score, attr, obj)。"""
    best_score, best_attr, best_obj = 0.0, None, None
    for cl in _clauses(text):
        objs = _object_hits(cl)
        attrs = _attr_hits(cl)
        if not objs or not attrs:
            continue
        for os_, osurf, ooid in objs:
            if osurf in _SINGLE and not attrs:
                continue
            for as_, asurf, aaid in attrs:
                score = os_ + as_
                if score > best_score:
                    best_score, best_attr, best_obj = score, (asurf, aaid), (osurf, ooid)
    return best_score, best_attr, best_obj


# 否定框架（与 Swift `FactExtractor.isNegated` 同口径，改一边必须改另一边）：
# resolve 只看"最长属性词命中"，于是「我不喜欢蔬菜」会命中「喜欢」→ 极性翻转成
# like_most.vegetable@base。端侧库出现一条"最喜欢蔬菜"的假事实，比少记一条贵得多。
_NEG_MARKERS = ("不", "没", "别", "并不", "从来没", "不太")
_POLARITY_WORDS = ("喜欢", "讨厌", "爱")


def is_negated(text: str) -> bool:
    """同一小句里，否定词出现在极性词之前 → 视为否定框架。

    「不爱吃 / 不爱喝」不挡：它们在 hate_most 的关键词表里原本就正确。
    """
    for clause in _CLAUSE_SPLIT.split(normalize(text)):
        for pw in _POLARITY_WORDS:
            i = clause.find(pw)
            if i < 0:
                continue
            head, tail = clause[:i], clause[i + len(pw):]
            # A direct "不喜欢" is a dislike assertion, not a negated assertion. Keep
            # double-negation forms ("不是不喜欢") on the abstain path.
            if pw in {"喜欢", "爱"} and (head.endswith("不") or head.endswith("不太")) and not head.endswith("不是不"):
                continue
            if head.endswith("不") and (tail.startswith("吃") or tail.startswith("喝")):
                continue
            if any(m in head for m in _NEG_MARKERS):
                return True
    return False


def _qualifier_hit(text: str) -> str | None:
    """文本里出现的最长限定词 → qid；没有 → None（走 @base，与修复前行为一致）。

    与 Swift `SlotResolver.longestQualifier` 同口径，改一边必须改另一边。
    「童年」是「小时候」的同义限定，不改变生成槽位的 QUALIFIERS 标签表。
    """
    best: tuple[str, str] | None = None
    labels = list(QUALIFIERS[1:]) + [("childhood_q", "童年")]
    for qid, word in labels:
        if word in text and (best is None or len(word) > len(best[1])):
            best = (qid, word)
    return best[0] if best else None


def _ordinary_preference_extensions() -> tuple[dict[str, str], frozenset[str]]:
    """Read the checksum-pinned ordinary like/dislike projection from the app slot catalog."""
    root = Path(__file__).resolve().parents[3]
    memory_dir = root / "APP" / "Mineside" / "Cells" / "Memory"
    fields_path = memory_dir / "profile_fields_v1.tsv"
    manifest_path = memory_dir / "profile_fields_v1.manifest.json"
    base_path = memory_dir / "slots_closed_set.tsv"
    if not fields_path.is_file() or not manifest_path.is_file() or not base_path.is_file():
        return {}, frozenset()

    fields_bytes = fields_path.read_bytes()
    manifest = json.loads(manifest_path.read_bytes())
    if (manifest.get("count") != 928
            or manifest.get("direct_preference_projection_field_count") != 355
            or manifest.get("source_slot_count") != 34854
            or manifest.get("source_sha256") != hashlib.sha256(base_path.read_bytes()).hexdigest()
            or manifest.get("output_sha256") != hashlib.sha256(fields_bytes).hexdigest()):
        raise RuntimeError("profile slot catalog does not match its pinned manifest")

    labels: dict[str, str] = {}
    sids: set[str] = set()
    for line_no, row in enumerate(csv.reader(fields_bytes.decode("utf-8").splitlines(), delimiter="\t"), 1):
        if len(row) != 6:
            raise RuntimeError(f"profile slot row {line_no} has {len(row)} columns")
        sid, label, domain, aid, oid, qualifier = row
        if aid not in {"like", "dislike"} or qualifier != "base":
            continue
        if domain == "事件" or sid != f"{aid}.{oid}@{qualifier}":
            raise RuntimeError(f"invalid ordinary preference slot row {line_no}: {sid}")
        if sid in sids or label in labels:
            raise RuntimeError(f"duplicate ordinary preference slot row {line_no}: {sid}")
        sids.add(sid)
        labels[label] = sid
    if len(sids) != 355:
        raise RuntimeError(f"expected 355 ordinary preference slots, found {len(sids)}")
    return labels, frozenset(sids)


def resolve_slot(text: str) -> Resolution:
    """把一句自然语言消解成闭集 sid；拿不到就返回 sid=None。

    两条路径**同时算分再取高**，不是「exact 优先」。原因（实测踩到）：
    「爸妈的爱好」里最短的闭集标签是「爱好」（= plain.hobby@base），但组合式证据
    「爸妈的」(family_like) + 「爱好」(hobby) 更具体——若 exact 一律优先，长的上下文
    会被短的裸客体标签盖掉。分数 = 命中的字符数，平手时 exact 胜（原样命中更可信）。
    """
    cs = closed_set()
    t = normalize(text)
    # --- 路径 0：否定框架 → 直接弃权（极性会翻，宁可不记） ---
    if is_negated(text):
        return Resolution(None, "negated", normalize(text)[:24], 0.0)
    # --- 路径 1：闭集标签原样命中（最长），普通 like/dislike 使用校验过的扩展槽位 ---
    ext_labels, ext_sids = _ordinary_preference_extensions()
    exact: Resolution | None = None
    label_candidates = [(label, cs.label_of[label]) for label in cs.labels_by_len]
    label_candidates.extend(ext_labels.items())
    for label, sid in sorted(label_candidates, key=lambda item: len(item[0]), reverse=True):
        if label in t:
            slot = cs.by_sid.get(sid)
            aid = slot.aid if slot else sid.split(".", 1)[0]
            oid = slot.oid if slot else sid.split(".", 1)[1].split("@", 1)[0]
            exact = Resolution(sid, "exact", label, 1.0,
                               matched_attr=aid, matched_object=oid)
            break
    # --- 路径 2：同一小句内「客体词 × 属性词」→ 基础闭集或校验过的普通偏好扩展 ---
    comp: Resolution | None = None
    cscore, attr, obj = _best_compose(t)
    if obj and attr:
        qid = _qualifier_hit(t)
        sid = (cs.lookup(attr[1], obj[1], qid) if qid else None) or cs.lookup(attr[1], obj[1])
        if sid is None and not qid:
            candidate = f"{attr[1]}.{obj[1]}@base"
            sid = candidate if candidate in ext_sids else None
        if sid:
            comp = Resolution(sid, "compose", f"{attr[0]}…{obj[0]}", 0.6,
                              matched_attr=attr[1], matched_object=obj[1])
    if exact and comp:
        return comp if cscore > len(exact.phrase) else exact
    if exact or comp:
        return exact or comp
    # --- 弃权：把最像槽位的片段留给「待归类」队列 ---
    if attr and obj:
        phrase = f"{attr[0]}{obj[0]}"
        # 组合成立但闭集里没这个槽位（如「游戏 × 挤牙膏」）→ 留下**未校验**的候选，
        # 供 V5-① 的消融证明闸门真的在拦东西。
        qid = _qualifier_hit(t)
        return Resolution(None, "compose_invalid", phrase, 0.0,
                          matched_attr=attr[1], matched_object=obj[1],
                          proposed=f"{attr[1]}.{obj[1]}@{qid or 'base'}")
    if obj:
        phrase = obj[0]
    elif attr:
        phrase = attr[0]
    else:
        phrase = t[:16]
    return Resolution(None, "none", phrase, 0.0,
                      matched_attr=attr[1] if attr else "", matched_object=obj[1] if obj else "")
