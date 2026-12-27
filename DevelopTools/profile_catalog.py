from __future__ import annotations

import csv
import hashlib
import json
import re
from pathlib import Path
from typing import Iterable

# Profile is a low-frequency, durable identity layer. Every successful
# conversational extraction also has a source/event-memory record; a statement
# that directly asserts a profile relation creates a linked profile record as
# well. The two records are not mutually exclusive. This script makes the
# profile side's pinned, reproducible field projection.
PROFILE_ATTRIBUTES = {"like_most", "hate_most", "good_at", "bad_at", "plain"}
# A profile has no contextual condition axis: a field is a durable property.
PROFILE_QUALIFIERS = ("base",)
EXCLUDED_DOMAINS = {"事件"}
EXCLUDED_TEMPORAL_ATTRIBUTES = {"recent", "new_change", "often_go", "weekday", "weekend"}
# Source slots that are stable properties rather than single events or one-off
# places. The source taxonomy does not label this distinction itself.
DURABLE_PLAIN_OBJECTS = {
    "allergy_season", "color", "cuisine", "diet_habit", "family_tradition",
    "hobby", "industry", "job", "pet_name", "skill", "sleep_issue",
    "social_pressure", "sport", "symptom", "wanted_skill",
}
# Place objects name destinations/venues/routes, not a subject's residence.
EXCLUDED_PLACE_OBJECTS = {"bookstore", "business_city", "cafe", "city", "commute_route", "gym", "home_place", "hometown", "landmark", "mall", "market", "office_place", "park", "restaurant", "scenic", "transport", "travel_item"}

# The old slot taxonomy does not contain these durable identity concepts.
# Add them explicitly rather than pretending an event/place slot is an
# address or birth date.
ADDED_CORE_FIELDS = (
    ("plain.birth_date@base", "出生日期", "身份", "plain", "birth_date", "base"),
    ("plain.residence@base", "长期居住地", "身份", "plain", "residence", "base"),
    ("plain.hometown@base", "籍贯", "身份", "plain", "hometown", "base"),
    ("plain.education@base", "教育经历", "身份", "plain", "education", "base"),
)
# These rows are profile *projection* slots rather than copies of a chat turn.
# A direct profile assertion writes two linked records in the same extraction:
# source/event memory records that the subject said it, while this catalog
# supplies the profile predicate/value. Do not add timestamps, one-off actions,
# current campaign settings, or update-history fields as profile predicates.
PROFILE_PROJECTION_GROUPS = (
    ("交互偏好", "pref", (
        ("response_length", "偏好的回复长度"),
        ("response_structure", "偏好的回复结构"),
        ("first_conclusion", "偏好先给结论"),
        ("response_directness", "偏好的表达直接程度"),
        ("explanation_depth", "偏好的解释深度"),
        ("example_density", "偏好的示例密度"),
        ("question_frequency", "偏好的追问频率"),
        ("followup_style", "偏好的追问方式"),
        ("feedback_style", "偏好的反馈方式"),
        ("disagreement_style", "偏好的不同意见表达方式"),
        ("error_correction_style", "偏好的纠错方式"),
        ("summary_style", "偏好的总结方式"),
        ("citation_style", "偏好的引用方式"),
        ("table_usage", "偏好的表格使用方式"),
        ("list_usage", "偏好的列表使用方式"),
        ("code_format", "偏好的代码展示方式"),
        ("image_usage", "偏好的图片使用方式"),
        ("audio_usage", "偏好的语音使用方式"),
        ("language", "偏好的回复语言"),
        ("tone", "偏好的回复语气"),
        ("formality", "偏好的正式程度"),
        ("address_style", "偏好的称呼方式"),
        ("emoji_usage", "偏好的表情符号使用方式"),
        ("notification_frequency", "偏好的提醒频率"),
        ("reminder_timing", "偏好的提醒时段"),
        ("interruption_tolerance", "可接受的打扰程度"),
        ("proactivity", "偏好的助手主动程度"),
        ("chat_pace", "偏好的对话节奏"),
        ("topic_transition", "偏好的话题切换方式"),
        ("response_medium", "偏好的回复媒介"),
    )),
    ("内容偏好", "pref", (
        ("content_length", "偏好的内容长度"),
        ("content_complexity", "偏好的内容复杂度"),
        ("content_pace", "偏好的内容节奏"),
        ("content_format", "偏好的内容形式"),
        ("content_language", "偏好的内容语言"),
        ("content_source_style", "偏好的内容来源类型"),
        ("content_interactivity", "偏好的内容互动程度"),
        ("content_spoiler_policy", "偏好的剧透处理方式"),
        ("content_novelty", "偏好的内容新鲜度"),
        ("content_depth", "偏好的内容深度"),
        ("content_refresh_frequency", "偏好的内容刷新频率"),
        ("content_theme", "偏好的内容主题"),
        ("content_genre", "偏好的内容题材"),
        ("content_context", "偏好的内容使用场景"),
        ("content_learning_style", "偏好的学习内容方式"),
    )),
    ("决策偏好", "pref", (
        ("price_sensitivity", "偏好的价格敏感度"),
        ("quality_priority", "偏好的质量优先级"),
        ("brand_loyalty", "偏好的品牌忠诚度"),
        ("convenience_priority", "偏好的便利性优先级"),
        ("sustainability_priority", "偏好的可持续性优先级"),
        ("risk_tolerance", "可接受的决策风险程度"),
        ("research_depth", "偏好的决策前研究深度"),
        ("social_proof", "偏好的社会认同参考程度"),
        ("decision_speed", "偏好的决策速度"),
        ("decision_control", "偏好的决策控制程度"),
        ("exploration_preference", "偏好的探索新选择程度"),
        ("plan_spontaneity", "偏好的计划与即兴程度"),
        ("ownership_preference", "偏好的持有与订阅方式"),
        ("purchase_channel", "偏好的购买渠道"),
        ("return_policy", "偏好的退换保障程度"),
    )),
    ("工作偏好", "pref", (
        ("learning_style", "偏好的学习方式"),
        ("practice_style", "偏好的练习方式"),
        ("goal_setting_style", "偏好的目标设定方式"),
        ("planning_style", "偏好的计划方式"),
        ("focus_environment", "偏好的专注环境"),
        ("break_style", "偏好的休息方式"),
        ("meeting_style", "偏好的会议方式"),
        ("collaboration_style", "偏好的协作方式"),
        ("team_role", "偏好的团队角色"),
        ("feedback_timing", "偏好的反馈时机"),
        ("schedule_flexibility", "偏好的日程弹性"),
        ("task_granularity", "偏好的任务颗粒度"),
        ("project_visibility", "偏好的项目透明度"),
        ("documentation_style", "偏好的文档方式"),
        ("tool_preference", "偏好的工具选择方式"),
        ("automation_tolerance", "可接受的自动化程度"),
        ("data_visualization", "偏好的数据展示方式"),
        ("experimentation_style", "偏好的试验方式"),
        ("delivery_format", "偏好的交付形式"),
        ("deadline_style", "偏好的截止期限处理方式"),
    )),
    ("心理支持偏好（仅明确表达）", "pref", (
        ("autonomy_support", "偏好的自主支持方式"),
        ("competence_support", "偏好的胜任支持方式"),
        ("relatedness_support", "偏好的联结支持方式"),
        ("emotional_validation", "偏好的情绪确认方式"),
        ("problem_solving_support", "偏好的问题解决支持方式"),
        ("stress_support_style", "偏好的压力支持方式"),
        ("motivation_style", "偏好的激励方式"),
        ("conflict_support_style", "偏好的冲突支持方式"),
        ("social_energy_support", "偏好的社交能量支持方式"),
    )),
    ("推荐偏好", "pref", (
        ("recommendation_goal", "偏好的推荐目标"),
        ("recommendation_novelty", "偏好的推荐新颖度"),
        ("recommendation_diversity", "偏好的推荐多样性"),
        ("recommendation_familiarity", "偏好的熟悉内容比例"),
        ("recommendation_explanation", "偏好的推荐解释方式"),
        ("recommendation_repeat_tolerance", "可接受的推荐重复程度"),
        ("recommendation_result_count", "偏好的推荐结果数量"),
        ("recommendation_risk", "可接受的推荐风险程度"),
        ("recommendation_locality", "偏好的本地化推荐程度"),
        ("recommendation_timeliness", "偏好的推荐时效性"),
        ("recommendation_constraint_priority", "偏好的推荐约束优先级"),
        ("recommendation_personalization_strength", "偏好的个性化推荐强度"),
        ("recommendation_comparison_style", "偏好的推荐比较方式"),
        ("recommendation_discovery_style", "偏好的发现新内容方式"),
    )),
    ("推荐排除", "avoid", (
        ("recommendation_topic", "不希望推荐的主题"),
        ("recommendation_source", "不希望推荐的来源类型"),
        ("sponsored_content", "不希望出现的赞助内容"),
        ("content_spoiler", "不希望出现的剧透内容"),
    )),
)
PROFESSIONAL_SKILLS = (
    ("ecommerce_product_management", "电商商品管理"),
    ("ecommerce_website_ui", "电商网站与界面运营"),
    ("ecommerce_customer_acquisition", "电商客户获取"),
    ("ecommerce_payment_operations", "电商支付运营"),
    ("ecommerce_inventory_management", "电商库存管理"),
    ("ecommerce_order_fulfillment", "电商履约管理"),
    ("ecommerce_customer_support", "电商客户服务"),
    ("ecommerce_data_analytics", "电商数据分析"),
    ("content_strategy", "内容策略"),
    ("community_management", "社区运营"),
    ("video_content_operations", "视频内容运营"),
    ("video_production", "视频制作"),
    ("ad_audience_targeting", "广告受众定向"),
    ("ad_creative_optimization", "广告创意优化"),
    ("ad_budgeting", "广告预算管理"),
    ("ad_bidding", "广告出价"),
    ("ad_placement_selection", "广告版位选择"),
    ("ad_conversion_attribution", "广告转化归因"),
    ("ad_experiment_design", "广告实验设计"),
    ("account_operations", "账号运营"),
    ("recommendation_candidate_generation", "推荐候选生成"),
    ("recommendation_scoring", "推荐打分"),
    ("recommendation_reranking", "推荐重排"),
    ("recommendation_cold_start", "推荐冷启动"),
    ("recommendation_user_segmentation", "用户分群"),
    ("recommendation_personalization", "个性化设计"),
    ("recommendation_data_engineering", "推荐数据工程"),
    ("recommendation_analytics", "推荐效果分析"),
)


def _profile_projection_fields() -> tuple[tuple[str, str, str, str, str, str], ...]:
    rows = []
    for domain, aid, entries in PROFILE_PROJECTION_GROUPS:
        rows.extend((f"{aid}.{oid}@base", label, domain, aid, oid, "base") for oid, label in entries)
    for aid, prefix in (("good_at", "擅长的"), ("bad_at", "不擅长的")):
        rows.extend((f"{aid}.{oid}@base", f"{prefix}{label}", "职业能力", aid, oid, "base")
                    for oid, label in PROFESSIONAL_SKILLS)
    return tuple(rows)


ADDED_PROFILE_PROJECTION_FIELDS = _profile_projection_fields()


DIRECT_PREFERENCE_RELATIONS = {
    "like_most": ("like", "最喜欢的", "喜欢："),
    "hate_most": ("dislike", "最讨厌的", "不喜欢："),
}


def _direct_preference_projection_fields(
    source_profile_rows: Iterable[dict[str, str]],
) -> list[tuple[str, str, str, str, str, str]]:
    """Derive ordinary like/dislike predicates from the old superlative slots.

    `like_most.fruit` cannot faithfully store “主体喜欢苹果”: ordinary liking
    is weaker than “most likes”.  Each accepted old preference object therefore
    gets a separate direct relation (`like.fruit` / `dislike.fruit`).  At
    runtime an explicit statement writes source/event memory plus this direct
    profile field; it does not overwrite the superlative field.
    """
    fields = []
    for row in source_profile_rows:
        relation = DIRECT_PREFERENCE_RELATIONS.get(row["aid"])
        if relation is None:
            continue
        aid, source_prefix, display_prefix = relation
        object_label = row["label"].removeprefix(source_prefix)
        if aid == "like":
            object_label = object_label.removeprefix("喜欢的")
        else:
            object_label = object_label.removeprefix("讨厌的")
        if not object_label:
            raise ValueError(f"cannot derive direct preference label for {row['id']}")
        fields.append((
            f"{aid}.{row['oid']}@base",
            f"{display_prefix}{object_label}",
            row["domain"], aid, row["oid"], "base",
        ))
    return fields


def validate_profile_projection_fields(rows: Iterable[tuple[str, str, str, str, str, str]]) -> None:
    """Reject projection rows that accidentally describe events or updates.

    This is a catalog-generation guard, not the runtime profile decision.
    Runtime extraction writes source/event memory first; when a resolved,
    explicit statement directly asserts a profile relation, it also writes the
    corresponding profile row with that source record as provenance.
    """
    forbidden = re.compile(
        r"(?:^|[._-])(event|episode|update|updated|recent|current|latest|last|"
        r"today|yesterday|weekend|weekday|campaign|trip|visit)(?:$|[._-])",
        re.IGNORECASE,
    )
    for row in rows:
        if len(row) != 6:
            raise ValueError("profile projection row is malformed")
        sid, label, domain, aid, oid, qualifier = row
        if qualifier != "base" or domain == "事件" or aid not in {"pref", "avoid", "good_at", "bad_at"}:
            raise ValueError("profile projection contains temporal or event field")
        if forbidden.search(oid):
            raise ValueError("profile projection contains temporal or event field")
        if not sid or not label:
            raise ValueError("profile projection row is malformed")


validate_profile_projection_fields(ADDED_PROFILE_PROJECTION_FIELDS)
# Only these object ids make good_at/bad_at a stable capability field rather
# than nonsense such as “不擅长的品牌” or “擅长的水果”.
SKILL_OBJECTS = {
    "skill", "sport", "cuisine", "instrument", "job", "industry", "hobby",
    "study_plan", "exercise", "focus_way", "note_habit", "meeting_habit",
    "comfort_way", "relax_way", "wellness", "social_activity", "family_activity",
    "family_call", "family_tradition",
}
CATALOG_COLUMNS = ("id", "label", "domain", "aid", "oid", "qualifier")


def _split_id(sid: str, line_number: int) -> tuple[str, str, str]:
    try:
        aid_oid, qualifier = sid.rsplit("@", 1)
        aid, oid = aid_oid.split(".", 1)
    except ValueError as exc:
        raise ValueError(f"malformed sid at line {line_number}") from exc
    if not aid or not oid or not qualifier:
        raise ValueError(f"malformed sid at line {line_number}")
    return aid, oid, qualifier


def _parse_source(path: Path) -> Iterable[dict[str, str]]:
    with path.open(encoding="utf-8", newline="") as handle:
        for line_number, row in enumerate(csv.reader(handle, delimiter="\t"), 1):
            if len(row) != 3 or not all(row):
                raise ValueError(f"malformed row at line {line_number}")
            sid, label, domain = row
            aid, oid, qualifier = _split_id(sid, line_number)
            yield {"id": sid, "label": label, "domain": domain,
                   "aid": aid, "oid": oid, "qualifier": qualifier}


def load_catalog(path: Path) -> list[dict[str, str]]:
    rows: list[dict[str, str]] = []
    with Path(path).open(encoding="utf-8", newline="") as handle:
        for line_number, raw in enumerate(csv.reader(handle, delimiter="\t"), 1):
            if len(raw) != len(CATALOG_COLUMNS) or not all(raw):
                raise ValueError(f"malformed row at line {line_number}")
            row = dict(zip(CATALOG_COLUMNS, raw))
            aid, oid, qualifier = _split_id(row["id"], line_number)
            if (row["aid"], row["oid"], row["qualifier"]) != (aid, oid, qualifier):
                raise ValueError(f"malformed metadata at line {line_number}")
            rows.append(row)
    ids = [row["id"] for row in rows]
    labels = [row["label"] for row in rows]
    if len(ids) != len(set(ids)) or len(labels) != len(set(labels)):
        raise ValueError("duplicate id or label")
    return rows


def build_catalog(source: Path) -> tuple[list[dict[str, str]], dict]:
    source = Path(source)
    source_rows = list(_parse_source(source))
    selected = []
    for row in source_rows:
        if row["aid"] not in PROFILE_ATTRIBUTES:
            continue
        if row["qualifier"] not in PROFILE_QUALIFIERS:
            continue
        if row["domain"] in EXCLUDED_DOMAINS:
            continue
        if row["aid"] in EXCLUDED_TEMPORAL_ATTRIBUTES:
            continue
        if row["oid"] in EXCLUDED_PLACE_OBJECTS:
            continue
        if row["aid"] in {"good_at", "bad_at"} and row["oid"] not in SKILL_OBJECTS:
            continue
        if row["aid"] == "plain" and row["oid"] not in DURABLE_PLAIN_OBJECTS:
            continue
        selected.append(dict(row))
    direct_preference_fields = _direct_preference_projection_fields(selected)
    selected.sort(key=lambda row: row["id"])
    selected.extend(dict(zip(CATALOG_COLUMNS, row)) for row in ADDED_CORE_FIELDS)
    selected.extend(dict(zip(CATALOG_COLUMNS, row)) for row in ADDED_PROFILE_PROJECTION_FIELDS)
    selected.extend(dict(zip(CATALOG_COLUMNS, row)) for row in direct_preference_fields)
    selected.sort(key=lambda row: row["id"])
    ids = [row["id"] for row in selected]
    labels = [row["label"] for row in selected]
    if len(ids) != len(set(ids)) or len(labels) != len(set(labels)):
        raise ValueError("filtered catalog is not unique")
    manifest = {
        "format": 2,
        "kind": "profile_catalog",
        "columns": list(CATALOG_COLUMNS),
        "count": len(selected),
        "source_slot_count": len(source_rows),
        "attributes": sorted(PROFILE_ATTRIBUTES),
        "qualifiers": list(PROFILE_QUALIFIERS),
        "excluded_domains": sorted(EXCLUDED_DOMAINS),
        "excluded_temporal_attributes": sorted(EXCLUDED_TEMPORAL_ATTRIBUTES),
        "durable_plain_objects": sorted(DURABLE_PLAIN_OBJECTS),
        "excluded_place_objects": sorted(EXCLUDED_PLACE_OBJECTS),

        "added_core_fields": [row[0].split(".", 1)[1].split("@", 1)[0] for row in ADDED_CORE_FIELDS],
        "added_profile_projection_field_count": len(ADDED_PROFILE_PROJECTION_FIELDS),
        "direct_preference_projection_field_count": len(direct_preference_fields),
        "direct_preference_projection_attributes": sorted({row[3] for row in direct_preference_fields}),
        "projection_attributes": ["avoid", "pref"],
        "added_profile_projection_categories": [group[0] for group in PROFILE_PROJECTION_GROUPS] + ["职业能力"],
        "excluded_good_bad_object_policy": "skill_objects_only",
    }
    return selected, manifest


def write_catalog(source: Path, output: Path, manifest_path: Path) -> None:
    rows, manifest = build_catalog(Path(source))
    output = Path(output)
    manifest_path = Path(manifest_path)
    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("w", encoding="utf-8", newline="") as handle:
        for row in rows:
            handle.write("\t".join(row[key] for key in CATALOG_COLUMNS) + "\n")
    manifest["source_sha256"] = hashlib.sha256(Path(source).read_bytes()).hexdigest()
    manifest["output_sha256"] = hashlib.sha256(output.read_bytes()).hexdigest()
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("manifest", type=Path)
    args = parser.parse_args()
    write_catalog(args.source, args.output, args.manifest)
    print(json.dumps(build_catalog(args.source)[1], ensure_ascii=False, sort_keys=True))
