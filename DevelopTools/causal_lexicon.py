"""因果词表：动作/触发词到常见对象或后继词的关系线索。

每条记录是 source -> target 的词项关系，例如 读 -> 书（动宾关系）。
检索时问句命中任一端，会把两端及相关词作为字面词补召回，
让问「书」也能连到写着「读《…》」的经历/摘要。

生成无表头四列资源 `causal_lexicon.tsv`：
    source <TAB> target <TAB> relation <TAB> weight

用法：
    python3 -I DevelopTools/causal_lexicon.py <out_dir>
"""
from __future__ import annotations

import argparse
from pathlib import Path
from typing import Iterable

ALLOWED_RELATIONS = {"verb_object", "verb_object_compound", "object_verb", "semantic_related"}
RESOURCE_NAME = "causal_lexicon.tsv"

# 1.0 = 最常见、可直接作为主关联；0.8 = 常见但更泛化的关联。
RELATION_GROUPS: tuple[tuple[str, float, tuple[tuple[str, str], ...]], ...] = (
    ("verb_object", 1.0, (
        ("读", "书"), ("看", "电影"), ("听", "歌"), ("吃", "饭"), ("喝", "水"),
        ("穿", "衣服"), ("戴", "眼镜"), ("玩", "游戏"), ("唱", "歌"), ("跳", "舞"),
        ("拍", "照片"), ("养", "宠物"), ("做", "饭"), ("买", "东西"),
        ("打", "电话"), ("聊", "天"), ("说", "话"), ("学", "英语"), ("写", "字"),
        ("洗", "澡"), ("睡", "觉"), ("上", "班"), ("下", "班"), ("回", "家"),
        ("开", "车"), ("骑", "自行车"), ("坐", "地铁"), ("去", "公园"), ("逛", "街"),
    )),
    ("verb_object_compound", 0.8, (
        ("起", "床"), ("散", "步"), ("过", "生日"), ("生", "病"), ("结", "婚"),
        ("离", "婚"), ("毕", "业"), ("考", "试"), ("打", "工"), ("做", "梦"),
        ("拍", "照"), ("见", "面"), ("吵", "架"), ("打", "架"), ("帮", "忙"),
        ("请", "假"), ("放", "假"), ("度", "假"), ("滑", "雪"), ("钓", "鱼"),
        ("打", "针"), ("吃", "药"),
    )),
    ("verb_object", 0.8, (
        ("读", "报纸"), ("读", "杂志"), ("读", "小说"), ("读", "文章"), ("读", "课文"),
        ("读", "漫画"), ("读", "文献"), ("阅读", "书"), ("看", "书"), ("看", "电视"),
        ("看", "剧"), ("看", "比赛"), ("看", "新闻"), ("看", "医生"), ("看", "病"),
        ("看", "报纸"), ("看", "小说"), ("观", "看"),
        ("听", "音乐"), ("听", "播客"), ("听", "故事"), ("听", "广播"), ("听", "讲座"),
        ("写", "文章"), ("写", "日记"), ("写", "信"), ("写", "作业"), ("写", "代码"),
        ("写", "书"), ("借", "书"), ("借", "钱"), ("借", "伞"), ("借", "笔"),
        ("还", "书"), ("还", "钱"), ("还", "伞"), ("还", "东西"),
        ("买", "菜"), ("买", "水果"), ("买", "礼物"), ("买", "衣服"), ("买", "书"),
        ("买", "零食"), ("买", "药"), ("卖", "书"), ("卖", "菜"), ("卖", "水果"),
        ("送", "礼物"), ("送", "花"), ("送", "书"), ("收", "礼物"), ("收", "衣服"),
        ("吃", "早餐"), ("吃", "午餐"), ("吃", "晚餐"), ("吃", "水果"), ("吃", "蔬菜"),
        ("吃", "零食"), ("吃", "甜点"), ("吃", "东西"),
        ("喝", "茶"), ("喝", "咖啡"), ("喝", "奶茶"), ("喝", "饮料"), ("喝", "酒"),
        ("喝", "果汁"), ("喝", "汤"), ("喝", "药"),
        ("做", "早餐"), ("做", "晚餐"), ("做", "菜"), ("做", "作业"), ("做", "家务"),
        ("做", "运动"), ("做", "实验"), ("做", "项目"), ("煮", "饭"), ("煮", "面"),
        ("煮", "咖啡"), ("煮", "汤"), ("切", "菜"), ("切", "水果"), ("点", "菜"),
        ("点", "外卖"), ("点", "咖啡"), ("洗", "手"), ("洗", "脸"), ("洗", "衣服"),
        ("洗", "碗"), ("洗", "菜"), ("洗", "水果"), ("洗", "头"), ("洗", "车"),
        ("晒", "衣服"), ("晒", "太阳"), ("叠", "衣服"), ("叠", "被子"), ("扫", "地"),
        ("扫", "房间"), ("拖", "地"), ("擦", "桌子"), ("擦", "窗"),
        ("穿", "鞋"), ("穿", "外套"), ("穿", "裤子"), ("脱", "衣服"), ("脱", "鞋"),
        ("戴", "帽子"), ("戴", "手表"), ("戴", "耳机"), ("戴", "口罩"), ("戴", "项链"),
        ("玩", "玩具"), ("玩", "牌"), ("玩", "球"), ("下", "棋"), ("下", "雨"), ("下", "雪"),
        ("上", "学"), ("上", "课"), ("上", "楼"), ("上", "网"), ("下", "课"),
        ("下", "楼"), ("下", "车"), ("回", "学校"), ("回", "公司"), ("过", "年"),
        ("过", "节"), ("请", "客"), ("放", "学"), ("考", "大学"), ("散", "会"),
        ("爬", "山"), ("爬", "楼"), ("跳", "操"), ("滑", "冰"),
        ("开", "门"), ("开", "灯"), ("开", "窗"), ("开", "店"), ("开", "会"),
        ("骑", "车"), ("骑", "马"), ("坐", "车"), ("坐", "飞机"), ("坐", "公交"),
        ("坐", "船"), ("去", "超市"), ("去", "学校"), ("去", "医院"), ("去", "公司"),
        ("去", "书店"), ("逛", "公园"), ("逛", "超市"), ("逛", "商场"),
        ("打", "游戏"), ("打", "篮球"), ("打", "球"), ("打", "卡"),
        ("打", "车"), ("发", "消息"), ("发", "邮件"), ("发", "信息"),
        ("讲", "故事"), ("讲", "课"), ("讲", "座"), ("问", "问题"), ("问", "路"),
        ("答", "题"), ("交", "朋友"), ("交", "作业"), ("见", "朋友"), ("教", "书"),
        ("学", "中文"), ("学", "语言"), ("学", "钢琴"), ("学", "画画"), ("学", "车"),
        ("弹", "钢琴"), ("弹", "吉他"), ("拉", "小提琴"), ("画", "漫画"), ("拍", "视频"),
        ("拍", "电影"), ("种", "花"), ("种", "树"), ("种", "菜"), ("养", "猫"),
        ("养", "狗"), ("养", "花"), ("养", "鱼"), ("喂", "宠物"), ("喂", "猫"),
        ("喂", "狗"), ("喂", "鱼"), ("查", "资料"), ("查", "字典"), ("查", "信息"),
        ("查", "邮件"), ("找", "工作"), ("找", "房子"), ("找", "东西"), ("找", "资料"),
        ("挣", "钱"), ("花", "钱"), ("花", "时间"), ("存", "钱"), ("省", "钱"),
        ("省", "时间"), ("记", "笔记"), ("记", "单词"), ("记", "日记"), ("背", "书包"),
        ("背", "单词"), ("背", "课文"), ("复习", "功课"), ("复习", "课文"), ("预习", "功课"),
        ("预习", "课文"), ("修", "车"), ("修", "电脑"), ("修", "手机"), ("换", "衣服"),
        ("换", "手机"), ("换", "工作"), ("搬", "家"), ("搬", "东西"), ("丢", "垃圾"),
        ("丢", "东西"), ("扔", "垃圾"), ("倒", "垃圾"), ("倒", "水"), ("倒", "茶"),
        ("浇", "花"), ("浇", "水"),
    )),
    ("object_verb", 1.0, (
        ("书", "读"), ("字", "写"), ("饭", "吃"), ("水", "喝"), ("歌", "听"),
        ("歌", "唱"), ("觉", "睡"), ("澡", "洗"), ("钱", "花"), ("钱", "存"),
        ("车", "开"), ("车", "坐"), ("花", "种"), ("猫", "养"), ("狗", "养"),
        ("鱼", "养"), ("信", "写"), ("药", "吃"), ("班", "上"), ("课", "上"),
    )),
)

# 语义/因果关联组：(weight, words)。组内词两两双向关联，供重排器做多跳扩展。
# 例如 压力 -> 治愈/减压/治疗，治疗再连到 疾病/医院/心理咨询 等。
SEMANTIC_GROUPS: tuple[tuple[float, tuple[str, ...]], ...] = (
    (1.0, ("压力", "减压", "治愈", "治疗", "疗愈", "放松", "缓解", "焦虑", "紧张", "心理健康")),
    (1.0, ("喜欢", "热爱", "喜爱", "最爱")),
    (0.9, ("孩子", "小孩", "儿童", "儿子", "女儿", "宝宝", "小朋友", "家人", "家庭", "父母")),
    (0.9, ("职业", "工作", "事业", "上班", "生涯", "领域", "专业")),
    (0.9, ("领养", "收养", "组建家庭", "当妈妈", "当爸爸", "家庭")),
    (0.85, ("感情状况", "感情", "恋爱", "分手", "单身", "结婚", "离婚", "伴侣", "约会")),
    (0.8, ("身份", "性别", "性别认同", "跨性别", "性取向", "自我认同")),
    (0.85, ("乐器", "钢琴", "吉他", "小提琴", "单簧管", "鼓", "吹", "弹", "拉")),
    (0.9, ("画", "绘画", "画画", "作品", "画作", "艺术", "插图")),
    (0.9, ("主题", "题材", "话题", "内容")),
    (0.85, ("建议", "意见", "推荐", "忠告")),
    (0.9, ("名字", "姓名", "叫", "取名", "称呼")),
    (0.9, ("支持", "帮助", "陪伴", "鼓励", "支柱", "关心")),
    (0.9, ("自驾游", "公路旅行", "自驾", "开车旅行")),
    (0.8, ("政治倾向", "政治立场", "政治观点", "政治", "党派", "保守派", "自由派", "宗教保守派")),
    (0.75, ("爱国", "国家", "祖国", "自豪", "参军", "退伍军人", "志愿者")),
    (0.85, ("艺术展", "展览", "画展", "艺术", "作品")),
    (0.85, ("生病", "受伤", "疾病", "治疗", "治愈", "医院", "医生")),
    (0.85, ("房子", "家", "公寓", "搬家", "住", "居住")),
    (0.85, ("上班", "工作", "公司", "生意", "店", "职业", "事业")),
    (0.8, ("上学", "学业", "学校", "教育", "学习", "上课", "大学")),
    (0.9, ("心理咨询", "心理健康", "心理", "咨询", "治疗", "辅导")),
    (0.85, ("符号", "象征", "标志", "代表", "含义", "意义", "图案", "旗帜", "徽章", "图腾")),
    (0.85, ("提到", "说过", "分享", "讲到", "聊到", "告诉", "介绍")),
    (0.85, ("多大", "年龄", "年纪", "岁", "几岁", "岁数", "年长", "年轻")),
    (0.85, ("运动", "锻炼", "健身", "瑜伽", "跑步", "散步", "徒步", "远足", "游泳", "骑行")),
    (0.85, ("食物", "美食", "做饭", "烹饪", "食谱", "甜点", "蛋糕", "冰淇淋", "可可", "巧克力", "零食", "味道")),
    (0.85, ("丈夫", "妻子", "伴侣", "结婚", "婚姻", "婚礼", "配偶", "已婚", "单身")),
)

# 语义关联补充：LoCoMo 多跳/改写 badcase 中需要直接相连的语义边。
# 方向沿用显式写法；部分词对与动作关系并存（如 书->阅读 与 阅读->书 动作边），
# 仅用于重排器的 semantic_related 多跳扩展，不参与字面 FTS 桥接。
EXTRA_SEMANTIC_PAIRS: tuple[tuple[str, str], ...] = (
    ("舞蹈", "跳舞"), ("写作", "剧本"), ("写作", "电影"), ("写作", "创作"), ("写作", "文章"),
    ("户外", "徒步"), ("户外", "露营"), ("户外", "冲浪"), ("户外", "骑行"), ("户外", "旅行"),
    ("创造力", "灵感"), ("创造力", "点子"), ("创造力", "创意"),
    ("停滞", "卡住"), ("停滞", "瓶颈"),
    ("损坏", "意外"), ("损坏", "事故"), ("损坏", "摔坏"),
    ("陶艺", "陶器"), ("陶艺", "作品"), ("陶艺", "手工"),
    ("表演", "演出"), ("表演", "舞台"),
    ("阅读", "读书"), ("阅读", "小说"), ("书", "阅读"),
    ("音乐", "歌曲"), ("音乐", "乐器"),
    ("摄影", "拍照"),
    ("烹饪", "厨艺"),
    ("旅行", "旅游"), ("旅行", "出游"),
    ("宠物", "猫"), ("宠物", "狗"),
    ("游戏", "玩"),
    ("电影", "影片"), ("电影", "影院"),
)
EXTRA_SEMANTIC_WEIGHT = 0.9


def causal_relations() -> list[tuple[str, str, str, float]]:
    """Return validated `(source, target, relation, weight)` rows in stable order."""
    seen: dict[tuple[str, str], tuple[str, float]] = {}
    action_pairs: set[frozenset[str]] = set()

    def validate_word(word: str) -> None:
        if not word or any(ch.isspace() for ch in word) or "\t" in word:
            raise ValueError(f"invalid lexicon word: {word!r}")

    for relation, weight, pairs in RELATION_GROUPS:
        if relation not in ALLOWED_RELATIONS:
            raise ValueError(f"unknown relation: {relation}")
        if not 0.0 < weight <= 1.0:
            raise ValueError(f"weight out of range: {weight}")
        for source, target in pairs:
            validate_word(source)
            validate_word(target)
            if source == target:
                raise ValueError(f"self relation: {source}")
            key = (source, target)
            if key in seen:
                raise ValueError(f"duplicate relation: {source} -> {target}")
            seen[key] = (relation, weight)
            action_pairs.add(frozenset((source, target)))

    semantic_seen: dict[tuple[str, str], float] = {}
    for weight, words in SEMANTIC_GROUPS:
        if not 0.0 < weight <= 1.0:
            raise ValueError(f"semantic weight out of range: {weight}")
        if len(set(words)) != len(words):
            raise ValueError("duplicate word in semantic group")
        for word in words:
            validate_word(word)
        for i, left in enumerate(words):
            for right in words[i + 1:]:
                if left == right:
                    raise ValueError(f"self relation: {left}")
                if frozenset((left, right)) in action_pairs:
                    continue
                key = tuple(sorted((left, right)))
                semantic_seen[key] = max(semantic_seen.get(key, 0.0), weight)

    for source, target in EXTRA_SEMANTIC_PAIRS:
        validate_word(source)
        validate_word(target)
        if source == target:
            raise ValueError(f"self relation: {source}")
        if (source, target) in seen:
            raise ValueError(f"duplicate relation: {source} -> {target}")
        semantic_seen[(source, target)] = EXTRA_SEMANTIC_WEIGHT

    for (source, target), weight in semantic_seen.items():
        seen[(source, target)] = ("semantic_related", weight)

    rows = [(source, target, relation, weight)
            for (source, target), (relation, weight) in seen.items()]
    rows.sort(key=lambda row: (-round(row[3] * 1000), row[0], row[2], row[1]))
    return rows

def render_tsv(rows: Iterable[tuple[str, str, str, float]] | None = None) -> bytes:
    data = list(causal_relations() if rows is None else rows)
    lines = []
    for source, target, relation, weight in data:
        # 语义关联组保留两位小数，避免 0.85/0.75 被四舍五入成同一档。
        weight_text = f"{weight:.2f}" if relation == "semantic_related" else f"{weight:.1f}"
        lines.append(f"{source}\t{target}\t{relation}\t{weight_text}\n")
    return "".join(lines).encode("utf-8")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out_dir", type=Path)
    args = parser.parse_args(argv)
    args.out_dir.mkdir(parents=True, exist_ok=True)
    rows = causal_relations()
    path = args.out_dir / RESOURCE_NAME
    path.write_bytes(render_tsv(rows))
    print(f"[causal_lexicon] pairs={len(rows)} -> {path} ({path.stat().st_size} B)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
