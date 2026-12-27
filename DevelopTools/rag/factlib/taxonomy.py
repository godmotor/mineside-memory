"""槽位分类学：域 → 子域 → 客体(OBJECTS) × 属性(ATTRS) × 限定词(QUALIFIERS) → 槽位实例。

设计要点：
- 客体 = 可提问的「类别」（蔬菜/饮料/城市…），属性 = 关系模式（最喜欢的/常备的…）；
- 兼容性由 kind 过滤（「小时候常喝的酒」合法、「猫最讨厌的蔬菜」在 eligibility 层排除）；
- 槽位数 × 合法实体数 × 时间版本 = 事实条数（README §4.1 供给恒等式）。
"""
from __future__ import annotations

from dataclasses import dataclass
from itertools import product
from typing import Iterable

from .schema import Entity, Slot


@dataclass(frozen=True)
class Obj:
    oid: str
    label: str
    domain: str
    subdomain: str
    vtype: str
    kind: str          # food|drink|thing|media|place|activity|person|time|quantity|trait|animal|plant
    aliases: tuple = ()


@dataclass(frozen=True)
class Attr:
    aid: str
    label: str         # 模板，{o} = 客体标签
    q: str             # 提问模板，{o} = 客体标签
    archetype: str     # pref|habit|possession|event|relation|fact
    kinds: tuple       # 允许的客体 kind
    qualifiable: bool = True


K = dict(
    food="food", drink="drink", thing="thing", media="media", place="place",
    activity="activity", person="person", time="time", quantity="quantity",
    trait="trait", animal="animal", plant="plant",
)
ALL = tuple(K.values())

OBJECTS: list[Obj] = [
    # ---------------- 饮食 ----------------
    Obj("vegetable", "蔬菜", "饮食", "口味偏好", "vegetable", K["food"]),
    Obj("fruit", "水果", "饮食", "口味偏好", "fruit", K["food"]),
    Obj("drink", "饮料", "饮食", "饮品", "drink", K["drink"]),
    Obj("coffee", "咖啡", "饮食", "饮品", "coffee", K["drink"]),
    Obj("milk_tea", "奶茶", "饮食", "饮品", "milk_tea", K["drink"]),
    Obj("tea", "茶", "饮食", "饮品", "tea", K["drink"]),
    Obj("liquor", "酒", "饮食", "饮品", "liquor", K["drink"]),
    Obj("juice", "果汁", "饮食", "饮品", "juice", K["drink"]),
    Obj("soda", "汽水", "饮食", "饮品", "soda", K["drink"]),
    Obj("yogurt", "酸奶", "饮食", "饮品", "yogurt", K["drink"]),
    Obj("snack", "小吃", "饮食", "零食", "snack", K["food"]),
    Obj("staple", "主食", "饮食", "三餐", "staple", K["food"]),
    Obj("soup", "汤", "饮食", "三餐", "soup", K["food"]),
    Obj("dessert", "甜点", "饮食", "零食", "dessert", K["food"]),
    Obj("snack_food", "零食", "饮食", "零食", "snack_food", K["food"]),
    Obj("instant_noodle", "泡面", "饮食", "三餐", "instant_noodle", K["food"]),
    Obj("condiment", "蘸料", "饮食", "佐料", "condiment", K["food"]),
    Obj("soup_ingredient", "炖汤料", "饮食", "佐料", "soup_ingredient", K["food"]),
    Obj("breakfast", "早餐", "饮食", "三餐", "breakfast", K["food"]),
    Obj("late_night", "夜宵", "饮食", "三餐", "late_night", K["food"]),
    Obj("hotpot_base", "火锅底料", "饮食", "佐料", "hotpot_base", K["food"]),
    Obj("bbq", "烧烤", "饮食", "外食", "bbq", K["food"]),
    Obj("takeout", "外卖", "饮食", "外食", "takeout", K["food"]),
    Obj("home_dish", "家常菜", "饮食", "三餐", "home_dish", K["food"]),
    Obj("seafood", "海鲜", "饮食", "口感", "seafood", K["food"]),
    Obj("meat", "肉类", "饮食", "口感", "meat", K["food"]),
    Obj("dairy", "乳制品", "饮食", "口感", "dairy", K["food"]),
    Obj("bakery", "面包", "饮食", "零食", "bakery", K["food"]),
    Obj("street_food", "街边小吃", "饮食", "外食", "street_food", K["food"]),
    Obj("restaurant", "餐馆", "饮食", "外食", "restaurant", K["place"]),
    Obj("cuisine", "菜系", "饮食", "外食", "cuisine", K["trait"]),
    Obj("nut", "干果", "饮食", "零食", "nut", K["food"]),
    Obj("ice_cream", "冰品", "饮食", "零食", "ice_cream", K["food"]),
    Obj("bento", "便当", "饮食", "三餐", "bento", K["food"]),
    Obj("drinking_snack", "下酒菜", "饮食", "外食", "drinking_snack", K["food"]),
    Obj("porridge", "粥", "饮食", "三餐", "porridge", K["food"]),
    Obj("dumpling", "饺子", "饮食", "三餐", "dumpling", K["food"]),
    Obj("noodle", "面食", "饮食", "三餐", "noodle", K["food"]),
    Obj("spice", "调味料", "饮食", "佐料", "spice", K["food"]),
    Obj("fruit_dry", "蜜饯", "饮食", "零食", "fruit_dry", K["food"]),
    # ---------------- 生活 ----------------
    Obj("color", "颜色", "生活", "审美", "color", K["trait"]),
    Obj("pattern", "图案", "生活", "审美", "pattern", K["trait"]),
    Obj("phone_case", "手机壳", "生活", "数码配件", "phone_case", K["thing"]),
    Obj("ringtone", "手机铃声", "生活", "数码配件", "ringtone", K["media"]),
    Obj("wallpaper", "手机壁纸", "生活", "数码配件", "wallpaper", K["media"]),
    Obj("app_skin", "输入法皮肤", "生活", "数码配件", "app_skin", K["thing"]),
    Obj("pillow", "枕头", "生活", "卧室", "pillow", K["thing"]),
    Obj("bedding", "床品", "生活", "卧室", "bedding", K["thing"]),
    Obj("lamp", "台灯", "生活", "家具", "lamp", K["thing"]),
    Obj("chair", "椅子", "生活", "家具", "chair", K["thing"]),
    Obj("sofa", "沙发", "生活", "家具", "sofa", K["thing"]),
    Obj("desk", "书桌", "生活", "家具", "desk", K["thing"]),
    Obj("storage", "收纳用品", "生活", "家居", "storage", K["thing"]),
    Obj("cup", "水杯", "生活", "家居", "cup", K["thing"]),
    Obj("tableware", "餐具", "生活", "家居", "tableware", K["thing"]),
    Obj("cookware", "锅具", "生活", "家居", "cookware", K["thing"]),
    Obj("cleaning_tool", "清洁工具", "生活", "家居", "cleaning_tool", K["thing"]),
    Obj("laundry_scent", "洗衣液味道", "生活", "清洁", "laundry_scent", K["trait"]),
    Obj("body_wash", "沐浴露", "生活", "清洁", "body_wash", K["thing"]),
    Obj("shampoo", "洗发水", "生活", "清洁", "shampoo", K["thing"]),
    Obj("toothpaste", "牙膏", "生活", "清洁", "toothpaste", K["thing"]),
    Obj("towel", "毛巾", "生活", "清洁", "towel", K["thing"]),
    Obj("perfume", "香水", "生活", "个护", "perfume", K["thing"]),
    Obj("skincare", "护肤品", "生活", "个护", "skincare", K["thing"]),
    Obj("makeup", "化妆品", "生活", "个护", "makeup", K["thing"]),
    Obj("clothing", "衣服", "生活", "穿搭", "clothing", K["thing"]),
    Obj("shoes", "鞋子", "生活", "穿搭", "shoes", K["thing"]),
    Obj("hat", "帽子", "生活", "穿搭", "hat", K["thing"]),
    Obj("socks", "袜子", "生活", "穿搭", "socks", K["thing"]),
    Obj("glasses", "眼镜", "生活", "穿搭", "glasses", K["thing"]),
    Obj("backpack", "背包", "生活", "穿搭", "backpack", K["thing"]),
    Obj("wallet", "钱包", "生活", "穿搭", "wallet", K["thing"]),
    Obj("watch", "手表", "生活", "穿搭", "watch", K["thing"]),
    Obj("accessory", "配饰", "生活", "穿搭", "accessory", K["thing"]),
    Obj("keychain", "钥匙挂件", "生活", "物件", "keychain", K["thing"]),
    Obj("plush", "玩偶", "生活", "物件", "plush", K["thing"]),
    Obj("desk_decor", "桌面摆件", "生活", "物件", "desk_decor", K["thing"]),
    Obj("wall_art", "挂画", "生活", "物件", "wall_art", K["thing"]),
    Obj("umbrella", "雨伞", "生活", "物件", "umbrella", K["thing"]),
    Obj("stationery", "文具", "生活", "学习", "stationery", K["thing"]),
    Obj("notebook", "笔记本", "生活", "学习", "notebook", K["thing"]),
    Obj("pen", "笔", "生活", "学习", "pen", K["thing"]),
    Obj("plant", "绿植", "生活", "兴趣", "plant", K["plant"]),
    Obj("flower", "花", "生活", "兴趣", "flower", K["plant"]),
    Obj("pet_supply", "宠物用品", "生活", "宠物", "pet_supply", K["thing"]),
    Obj("ritual", "睡前仪式", "生活", "作息", "ritual", K["activity"]),
    Obj("hobby", "爱好", "生活", "兴趣", "hobby", K["activity"]),
    Obj("collectible", "收藏品", "生活", "兴趣", "collectible", K["thing"]),
    Obj("smell", "喜欢的味道", "生活", "感官", "smell", K["trait"]),
    Obj("season", "季节", "生活", "感官", "season", K["trait"]),
    Obj("weather", "天气", "生活", "感官", "weather", K["trait"]),
    # ---------------- 习惯 ----------------
    Obj("wake_time", "起床时间", "习惯", "作息", "wake_time", K["time"]),
    Obj("sleep_time", "入睡时间", "习惯", "作息", "sleep_time", K["time"]),
    Obj("nap", "午睡习惯", "习惯", "作息", "nap", K["activity"]),
    Obj("commute", "通勤方式", "习惯", "出行", "commute", K["activity"]),
    Obj("commute_duration", "通勤时长", "习惯", "出行", "commute_duration", K["quantity"]),
    Obj("exercise", "锻炼习惯", "习惯", "健康", "exercise", K["activity"]),
    Obj("water", "喝水习惯", "习惯", "健康", "water", K["quantity"]),
    Obj("cleaning_habit", "打扫习惯", "习惯", "家务", "cleaning_habit", K["activity"]),
    Obj("shopping_habit", "购物习惯", "习惯", "消费", "shopping_habit", K["activity"]),
    Obj("note_habit", "记笔记方式", "习惯", "效率", "note_habit", K["activity"]),
    Obj("weekend_plan", "周末安排", "习惯", "休闲", "weekend_plan", K["activity"]),
    Obj("stay_up_reason", "熬夜原因", "习惯", "作息", "stay_up_reason", K["trait"]),
    Obj("morning_hack", "早起对策", "习惯", "效率", "morning_hack", K["activity"]),
    Obj("focus_way", "专注方式", "习惯", "效率", "focus_way", K["activity"]),
    Obj("phone_habit", "手机使用习惯", "习惯", "数码", "phone_habit", K["activity"]),
    Obj("diet_habit", "饮食习惯", "习惯", "健康", "diet_habit", K["activity"]),
    Obj("pocket_item", "随身必带", "习惯", "出行", "pocket_item", K["thing"]),
    Obj("break_item", "放松方式", "习惯", "休闲", "break_item", K["activity"]),
    # ---------------- 家庭 ----------------
    Obj("family_member", "家庭成员", "家庭", "关系", "family_member", K["person"]),
    Obj("relative", "亲戚", "家庭", "关系", "relative", K["person"]),
    Obj("hometown", "老家", "家庭", "地点", "hometown", K["place"]),
    Obj("family_dish", "家里常做的菜", "家庭", "饮食", "family_dish", K["food"]),
    Obj("family_tradition", "家庭传统", "家庭", "活动", "family_tradition", K["activity"]),
    Obj("family_activity", "家庭活动", "家庭", "活动", "family_activity", K["activity"]),
    Obj("pet", "宠物", "家庭", "宠物", "pet", K["animal"]),
    Obj("pet_name", "宠物名字", "家庭", "宠物", "pet_name", K["trait"]),
    Obj("pet_snack", "宠物零食", "家庭", "宠物", "pet_snack", K["food"]),
    Obj("home_place", "家里最喜欢待的地方", "家庭", "地点", "home_place", K["place"]),
    Obj("childhood_toy", "童年玩具", "家庭", "回忆", "childhood_toy", K["thing"]),
    Obj("family_call", "和家人联系的方式", "家庭", "关系", "family_call", K["activity"]),
    # ---------------- 游戏 ----------------
    Obj("game", "游戏", "游戏", "偏好", "game", K["media"]),
    Obj("game_mode", "游戏模式", "游戏", "玩法", "game_mode", K["trait"]),
    Obj("game_char", "本命角色", "游戏", "玩法", "game_char", K["trait"]),
    Obj("game_item", "常用道具", "游戏", "玩法", "game_item", K["thing"]),
    Obj("game_skin", "游戏皮肤", "游戏", "玩法", "game_skin", K["thing"]),
    Obj("game_platform", "游戏平台", "游戏", "设备", "game_platform", K["thing"]),
    Obj("game_buddy", "联机伙伴", "游戏", "社交", "game_buddy", K["person"]),
    Obj("game_mechanic", "讨厌的游戏机制", "游戏", "偏好", "game_mechanic", K["trait"]),
    Obj("game_level", "卡关的关卡", "游戏", "经历", "game_level", K["trait"]),
    Obj("game_bgm", "游戏配乐", "游戏", "偏好", "game_bgm", K["media"]),
    Obj("board_game", "桌游", "游戏", "偏好", "board_game", K["media"]),
    Obj("game_id", "游戏 ID", "游戏", "社交", "game_id", K["trait"]),
    # ---------------- 事件 ----------------
    Obj("big_event", "最近的大事", "事件", "近况", "big_event", K["trait"]),
    Obj("trip", "旅行", "事件", "旅行", "trip", K["place"]),
    Obj("birthday", "生日安排", "事件", "纪念日", "birthday", K["activity"]),
    Obj("gift", "收到的礼物", "事件", "纪念日", "gift", K["thing"]),
    Obj("first_meet", "初次见面", "事件", "回忆", "first_meet", K["trait"]),
    Obj("embarrassing", "糗事", "事件", "回忆", "embarrassing", K["trait"]),
    Obj("achievement", "成就", "事件", "近况", "achievement", K["trait"]),
    Obj("wish", "想做的事", "事件", "心愿", "wish", K["trait"]),
    Obj("regret", "遗憾", "事件", "回忆", "regret", K["trait"]),
    Obj("memorable_meal", "难忘的一顿饭", "事件", "回忆", "memorable_meal", K["food"]),
    Obj("small_joy", "小确幸", "事件", "近况", "small_joy", K["trait"]),
    Obj("milestone", "人生节点", "事件", "回忆", "milestone", K["trait"]),
    Obj("anniversary", "纪念日", "事件", "纪念日", "anniversary", K["time"]),
    # ---------------- 工作学业 ----------------
    Obj("industry", "行业", "工作学业", "职业", "industry", K["trait"]),
    Obj("job", "岗位", "工作学业", "职业", "job", K["trait"]),
    Obj("work_tool", "工作工具", "工作学业", "工具", "work_tool", K["thing"]),
    Obj("subject", "科目", "工作学业", "学习", "subject", K["trait"]),
    Obj("study_plan", "学习计划", "工作学业", "学习", "study_plan", K["activity"]),
    Obj("office_place", "上班地点", "工作学业", "地点", "office_place", K["place"]),
    Obj("overtime_reason", "加班原因", "工作学业", "工作", "overtime_reason", K["trait"]),
    Obj("commute_route", "通勤路线", "工作学业", "出行", "commute_route", K["place"]),
    Obj("skill", "擅长的技能", "工作学业", "能力", "skill", K["trait"]),
    Obj("wanted_skill", "想学的技能", "工作学业", "能力", "wanted_skill", K["trait"]),
    Obj("meeting_habit", "开会习惯", "工作学业", "工作", "meeting_habit", K["activity"]),
    Obj("desk_item", "工位上的东西", "工作学业", "工作", "desk_item", K["thing"]),
    # ---------------- 健康 ----------------
    Obj("sport", "运动", "健康", "运动", "sport", K["activity"]),
    Obj("sport_gear", "运动装备", "健康", "运动", "sport_gear", K["thing"]),
    Obj("symptom", "小毛病", "健康", "身体", "symptom", K["trait"]),
    Obj("sleep_issue", "睡眠问题", "健康", "作息", "sleep_issue", K["trait"]),
    Obj("wellness", "养生方式", "健康", "保养", "wellness", K["activity"]),
    Obj("guilty_food", "戒不掉的食物", "健康", "饮食", "guilty_food", K["food"]),
    Obj("supplement", "保健品", "健康", "保养", "supplement", K["thing"]),
    Obj("relax_way", "解压方式", "健康", "情绪", "relax_way", K["activity"]),
    Obj("checkup", "体检项目", "健康", "身体", "checkup", K["trait"]),
    Obj("allergy_season", "过敏季", "健康", "身体", "allergy_season", K["time"]),
    # ---------------- 情感社交 ----------------
    Obj("best_friend", "最好的朋友", "情感社交", "关系", "best_friend", K["person"]),
    Obj("nickname", "对朋友的称呼", "情感社交", "关系", "nickname", K["trait"]),
    Obj("chat_topic", "聊天话题", "情感社交", "交流", "chat_topic", K["trait"]),
    Obj("comfort_way", "安慰方式", "情感社交", "交流", "comfort_way", K["activity"]),
    Obj("social_activity", "和朋友一起做的事", "情感社交", "活动", "social_activity", K["activity"]),
    Obj("friend_trait", "欣赏朋友的地方", "情感社交", "关系", "friend_trait", K["trait"]),
    Obj("social_pressure", "社交压力", "情感社交", "情绪", "social_pressure", K["trait"]),
    Obj("apology_target", "想道歉的人", "情感社交", "关系", "apology_target", K["person"]),
    Obj("contact_way", "联系朋友的方式", "情感社交", "交流", "contact_way", K["activity"]),
    Obj("gift_idea", "送朋友的礼物", "情感社交", "交流", "gift_idea", K["thing"]),
    # ---------------- 财物数码 ----------------
    Obj("app", "App", "财物数码", "软件", "app", K["thing"]),
    Obj("phone_model", "手机型号", "财物数码", "设备", "phone_model", K["thing"]),
    Obj("laptop_model", "电脑型号", "财物数码", "设备", "laptop_model", K["thing"]),
    Obj("headphone", "耳机", "财物数码", "设备", "headphone", K["thing"]),
    Obj("keyboard", "键盘", "财物数码", "设备", "keyboard", K["thing"]),
    Obj("mouse", "鼠标", "财物数码", "设备", "mouse", K["thing"]),
    Obj("monitor", "显示器", "财物数码", "设备", "monitor", K["thing"]),
    Obj("keyboard_switch", "键盘轴体", "财物数码", "设备", "keyboard_switch", K["thing"]),
    Obj("brand", "品牌", "财物数码", "消费", "brand", K["trait"]),
    Obj("cloud_service", "云服务", "财物数码", "软件", "cloud_service", K["thing"]),
    Obj("subscription", "订阅服务", "财物数码", "消费", "subscription", K["thing"]),
    Obj("input_method", "输入法", "财物数码", "软件", "input_method", K["thing"]),
    Obj("website", "常用网站", "财物数码", "软件", "website", K["thing"]),
    Obj("password_habit", "密码习惯", "财物数码", "安全", "password_habit", K["trait"]),
    Obj("gadget", "数码小物", "财物数码", "设备", "gadget", K["thing"]),
    Obj("cable", "数据线", "财物数码", "设备", "cable", K["thing"]),
    # ---------------- 出行地点 ----------------
    Obj("city", "城市", "出行地点", "地点", "city", K["place"]),
    Obj("cafe", "咖啡馆", "出行地点", "地点", "cafe", K["place"]),
    Obj("scenic", "景点", "出行地点", "旅行", "scenic", K["place"]),
    Obj("transport", "出行方式", "出行地点", "出行", "transport", K["activity"]),
    Obj("travel_item", "旅行必带", "出行地点", "旅行", "travel_item", K["thing"]),
    Obj("business_city", "出差城市", "出行地点", "出差", "business_city", K["place"]),
    Obj("landmark", "家附近的地标", "出行地点", "地点", "landmark", K["place"]),
    Obj("mall", "商场", "出行地点", "地点", "mall", K["place"]),
    Obj("park", "公园", "出行地点", "地点", "park", K["place"]),
    Obj("bookstore", "书店", "出行地点", "地点", "bookstore", K["place"]),
    Obj("market", "菜市场", "出行地点", "地点", "market", K["place"]),
    Obj("gym", "健身房", "出行地点", "地点", "gym", K["place"]),
    # ---------------- 文娱 ----------------
    Obj("song", "歌", "文娱", "音乐", "song", K["media"]),
    Obj("on_repeat_song", "单曲循环的歌", "文娱", "音乐", "song", K["media"]),
    Obj("artist", "歌手", "文娱", "音乐", "artist", K["person"]),
    Obj("genre", "音乐类型", "文娱", "音乐", "genre", K["trait"]),
    Obj("instrument", "乐器", "文娱", "音乐", "instrument", K["thing"]),
    Obj("movie", "电影", "文娱", "影视", "movie", K["media"]),
    Obj("tv", "剧", "文娱", "影视", "tv", K["media"]),
    Obj("anime", "番剧", "文娱", "影视", "anime", K["media"]),
    Obj("childhood_anime", "童年动画", "文娱", "影视", "anime", K["media"]),
    Obj("book", "书", "文娱", "阅读", "book", K["media"]),
    Obj("podcast", "播客", "文娱", "音频", "podcast", K["media"]),
    Obj("variety", "综艺", "文娱", "影视", "variety", K["media"]),
    Obj("documentary", "纪录片", "文娱", "影视", "documentary", K["media"]),
    Obj("writer", "作家", "文娱", "阅读", "writer", K["person"]),
    Obj("comic", "漫画", "文娱", "阅读", "comic", K["media"]),
    Obj("idol", "偶像", "文娱", "追星", "idol", K["person"]),
]
# 去重（同名 oid 只保留第一个）
_seen, _objects = set(), []
for o in OBJECTS:
    if o.oid not in _seen:
        _seen.add(o.oid)
        _objects.append(o)
OBJECTS = _objects

ALL_KINDS = ("food", "drink", "thing", "media", "place", "activity", "person", "time", "quantity", "trait", "animal", "plant")
MOST = ("food", "drink", "thing", "media", "place", "activity", "animal", "plant")
THINGISH = ("food", "drink", "thing", "media", "animal", "plant")

ATTRS: list[Attr] = [
    Attr("like_most", "最喜欢的{o}", "最让你喜欢的{o}是什么", "pref", ("food", "drink", "thing", "media", "place", "activity", "animal", "plant", "trait")),
    Attr("hate_most", "最讨厌的{o}", "最让你受不了的{o}是什么", "pref", ("food", "drink", "thing", "media", "place", "activity", "trait")),
    Attr("often_keep", "常备的{o}", "你常备的{o}是什么", "habit", ("food", "drink", "thing")),
    Attr("often_go", "常去的{o}", "你常去的{o}是哪里", "habit", ("place",)),
    Attr("often_listen", "常听的{o}", "你常听的{o}是什么", "habit", ("media",)),
    Attr("often_play", "常玩的{o}", "你常玩的{o}是什么", "habit", ("media", "activity", "thing")),
    Attr("often_eat", "常吃的{o}", "你常吃的{o}是什么", "habit", ("food",)),
    Attr("recent", "最近喜欢的{o}", "你最近喜欢的{o}是什么", "pref", ("food", "drink", "thing", "media", "place", "activity", "trait")),
    Attr("childhood", "小时候喜欢的{o}", "你小时候喜欢的{o}是什么", "pref", ("food", "drink", "thing", "media", "place", "activity", "trait", "animal")),
    Attr("want", "一直想要的{o}", "你一直想要的{o}是什么", "pref", ("food", "drink", "thing", "media", "place", "activity")),
    Attr("recommend", "最想推荐的{o}", "你最想推荐给别人的{o}是什么", "pref", ("food", "drink", "media", "place", "thing")),
    Attr("regret_buy", "后悔买的{o}", "你后悔买的{o}是什么", "possession", ("thing", "food", "drink")),
    Attr("using_now", "最近在用的{o}", "你最近在用的{o}是什么", "possession", ("thing", "media")),
    Attr("gift_received", "收到过的{o}", "你收到过的{o}是什么", "possession", ("thing", "food", "place")),
    Attr("gift_give", "送出去的{o}", "你送出去的{o}是什么", "possession", ("thing",)),
    Attr("good_at", "擅长的{o}", "你擅长的{o}是什么", "fact", ("activity", "food", "trait")),
    Attr("bad_at", "不擅长的{o}", "你不擅长的{o}是什么", "fact", ("activity", "trait")),
    Attr("plain", "{o}", "你的{o}是什么", "fact", ("time", "quantity", "activity", "trait")),
    Attr("ideal", "理想的{o}", "你理想的{o}是什么", "pref", ("time", "place", "thing", "quantity", "trait")),
    Attr("new_change", "最近换的{o}", "你最近换的{o}是什么", "possession", ("thing", "food", "drink")),
    Attr("weekend", "周末的{o}", "你周末的{o}是什么", "habit", ("place", "activity", "food", "trait")),
    Attr("weekday", "工作日的{o}", "你工作日的{o}是什么", "habit", ("place", "activity", "food", "time", "quantity")),
    Attr("friend_like", "朋友喜欢的{o}", "你朋友喜欢的{o}是什么", "relation", ("food", "drink", "thing", "media", "place", "activity")),
    Attr("family_like", "家里人喜欢的{o}", "你家里人喜欢的{o}是什么", "relation", ("food", "drink", "thing", "media", "place", "activity")),
    Attr("first_time", "第一次接触的{o}", "你第一次接触的{o}是什么", "event", ALL),
    Attr("memorable", "最难忘的{o}", "你最难忘的{o}是什么", "event", ("food", "place", "activity", "media", "thing", "person")),
    Attr("pricey", "最贵的{o}", "你买过最贵的{o}是什么", "possession", ("thing", "food", "drink", "activity")),
    Attr("cheap", "最便宜的{o}", "你买过最便宜的{o}是什么", "possession", ("thing", "food", "drink")),
    Attr("secret", "不想让人知道的{o}", "你不想让人知道的{o}是什么", "fact", MOST),
    Attr("proud", "最拿得出手的{o}", "你最拿得出手的{o}是什么", "fact", ("thing", "activity", "food", "trait")),
    Attr("daily", "每天都用的{o}", "你每天都用的{o}是什么", "habit", ("thing", "media")),
    Attr("rare", "很少碰的{o}", "你很少碰的{o}是什么", "habit", ("thing", "food", "activity", "media")),
]

# 已自带时间/场合语义的属性不再叠加限定词（否则产生「小时候最近喜欢的…」这类冲突标签）
TEMPORAL_ATTRS = {"recent", "childhood", "weekend", "weekday", "daily", "new_change", "using_now"}

# 各 archetype 允许叠加的限定词
QUALIFIER_ALLOW: dict[str, set[str]] = {
    "pref": {"childhood_q", "recent_q", "trip_q", "weekend_q", "holiday_q", "broke_q",
             "busy_q", "student_q", "rain_q", "sick_q", "move_q", "job_q", "alone_q",
             "happy_q", "tired_q"},
    "habit": {"childhood_q", "recent_q", "trip_q", "weekend_q", "holiday_q", "busy_q",
              "student_q", "rain_q", "sick_q", "move_q", "job_q", "alone_q", "happy_q",
              "tired_q"},
    "possession": {"childhood_q", "recent_q", "trip_q", "weekend_q", "holiday_q",
                   "student_q", "move_q", "job_q", "happy_q"},
    "event": {"childhood_q", "student_q", "recent_q", "happy_q", "tired_q", "alone_q"},
    "relation": {"childhood_q", "student_q", "recent_q", "happy_q", "alone_q"},
    "fact": {"childhood_q", "student_q", "recent_q", "busy_q", "tired_q", "sick_q"},
}

QUALIFIERS: list[tuple[str, str]] = [
    ("", ""),
    ("childhood_q", "小时候"),
    ("recent_q", "最近"),
    ("trip_q", "出差时"),
    ("weekend_q", "周末"),
    ("holiday_q", "过节时"),
    ("broke_q", "手头紧的时候"),
    ("busy_q", "特别忙的时候"),
    ("student_q", "上学时"),
    ("rain_q", "下雨天"),
    ("sick_q", "生病的时候"),
    ("move_q", "刚搬家那阵"),
    ("job_q", "换工作以后"),
    ("alone_q", "一个人待着的时候"),
    ("happy_q", "心情好的时候"),
    ("tired_q", "累的时候"),
]

# 实体类型 × 域 的 eligibility（事实生成时的入选概率）
# 配比目标（README §4.1）：user ~45% / selen ~25% / person ~27% / pet ~3%
ELIGIBILITY: dict[tuple[str, str], float] = {
    ("user", "*"): 1.00,
    ("selen", "*"): 0.55,
    ("person", "饮食"): 0.070, ("person", "生活"): 0.060, ("person", "习惯"): 0.055,
    ("person", "家庭"): 0.060, ("person", "游戏"): 0.055, ("person", "事件"): 0.045,
    ("person", "工作学业"): 0.070, ("person", "健康"): 0.040, ("person", "情感社交"): 0.060,
    ("person", "财物数码"): 0.045, ("person", "出行地点"): 0.045, ("person", "文娱"): 0.060,
    ("pet", "饮食"): 0.040, ("pet", "生活"): 0.020, ("pet", "习惯"): 0.020,
    ("pet", "家庭"): 0.020, ("pet", "游戏"): 0.010, ("pet", "事件"): 0.015,
    ("pet", "工作学业"): 0.000, ("pet", "健康"): 0.015, ("pet", "情感社交"): 0.010,
    ("pet", "财物数码"): 0.005, ("pet", "出行地点"): 0.010, ("pet", "文娱"): 0.005,
}


def eligibility(etype: str, domain: str) -> float:
    return ELIGIBILITY.get((etype, domain), ELIGIBILITY.get((etype, "*"), 0.0))


def build_entities(cfg: dict) -> list[Entity]:
    out = [Entity("user", "用户", "user"), Entity("selen", "Selen", "selen")]
    for e in cfg["build"]["entities"]["persons"]:
        out.append(Entity(f"person:{e['name']}", e["name"], "person", e.get("group", "")))
    for p in cfg["build"]["entities"]["pets"]:
        out.append(Entity(f"pet:{p['name']}", p["name"], "pet", "pet", {"species": p.get("species", "")}))
    return out


def build_slots(cfg: dict, qualifier_rate: float | None = None) -> list[Slot]:
    """客体 × 属性 → 基础槽位；对可限定属性按比例展开「小时候/最近/出差时…」变体。"""
    import random

    qrate = cfg["taxonomy"]["qualifier_rate"] if qualifier_rate is None else qualifier_rate
    max_slots = cfg["taxonomy"].get("max_slots", 10**9)
    rng = random.Random(cfg["build"]["seed"])
    slots: list[Slot] = []
    for o in OBJECTS:
        for a in ATTRS:
            if o.kind not in a.kinds:
                continue
            base_id = f"{a.aid}.{o.oid}"
            slots.append(Slot(sid=f"{base_id}@base", label=a.label.format(o=o.label),
                              domain=o.domain, subdomain=o.subdomain, value_type=o.vtype,
                              archetype=a.archetype, oid=o.oid, aid=a.aid, qualifier=""))
            if not a.qualifiable or a.aid in TEMPORAL_ATTRS:
                continue
            allowed = QUALIFIER_ALLOW.get(a.archetype, set())
            for qid, qlabel in QUALIFIERS[1:]:
                if qid not in allowed or rng.random() > qrate:
                    continue
                slots.append(Slot(sid=f"{base_id}@{qid}", label=f"{qlabel}{a.label.format(o=o.label)}",
                                  domain=o.domain, subdomain=o.subdomain, value_type=o.vtype,
                                  archetype=a.archetype, oid=o.oid, aid=a.aid, qualifier=qlabel))
    rng.shuffle(slots)
    return slots[:max_slots]


def entity_fact_target(slots: Iterable[Slot], entities: list[Entity], cfg: dict) -> list[tuple[Slot, Entity, float]]:
    """枚举 (槽位, 实体, 概率)；概率 < 1 时由 build.py 用 seeded RNG 采样。"""
    out = []
    for s in slots:
        for e in entities:
            p = eligibility(e.etype, s.domain)
            if p > 0:
                out.append((s, e, p))
    return out
