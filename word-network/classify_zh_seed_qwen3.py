#!/usr/bin/env python3
"""Pilot: embed the 65 curated Chinese sense rows against the current taxonomy."""
import csv
import json
import time
from collections import Counter, defaultdict
from pathlib import Path

import mlx.core as mx
import numpy as np
from mlx_embeddings import __version__ as MLX_EMBEDDINGS_VERSION
from mlx_embeddings import generate, load
from huggingface_hub import snapshot_download

ROOT = Path(__file__).resolve().parent
SEED = ROOT / "zh_tree_seed.tsv"
REVIEW_NOTES = ROOT / "taxonomy_class_review_notes.tsv"
OUT_TSV = ROOT / "zh_seed_qwen3_embedding_assignments.tsv"
OUT_MD = ROOT / "zh_seed_qwen3_embedding_audit.md"
MODEL_ID = "mlx-community/Qwen3-Embedding-8B-mxfp8"
MODEL_REVISION = "51c773b7464b630a6c67b4f75dbd796b658d6236"
BATCH_SIZE = 8
MAX_LENGTH = 160
REVIEW_STATUS_TITLES = {
    "structural_parent": "结构节点（看子树）",
    "priority_restructure": "优先重审结构",
    "boundary_review": "边界/命名待复核",
    "low_sample": "样本不足",
    "provisional_keep": "暂可保留",
}
REVIEW_STATUS_ORDER = [
    "priority_restructure",
    "boundary_review",
    "low_sample",
    "provisional_keep",
    "structural_parent",
]
TASK = (
    "Given a Chinese lexical sense and its definition, retrieve the best matching "
    "Chinese taxonomy category. Respect the specified part of speech. Prefer the "
    "most specific category whose meaning fits; do not choose a category merely "
    "because it is topically related."
)


def read_tsv(path):
    with path.open(encoding="utf-8", newline="") as f:
        return list(csv.DictReader(f, delimiter="\t", strict=True))


def category_kind(row):
    return "domain" if row["node_kind"].endswith("域") else "category"


def main():
    source = read_tsv(SEED)
    by_id = {r["node_id"]: r for r in source}
    roots = {r["node_id"]: r for r in source if r["node_kind"] == "根"}
    senses = [r for r in source if r["node_kind"] == "词项"]
    categories = [r for r in source if r["node_kind"] not in {"根", "词项"}]
    review_notes = read_tsv(REVIEW_NOTES)
    review_by_id = {r["category_id"]: r for r in review_notes}
    assert len(senses) == 65, f"Expected 65 seed senses, found {len(senses)}"
    assert len(categories) == 40, f"Expected 40 category nodes, found {len(categories)}"
    category_ids = {c["node_id"] for c in categories}
    if len(review_notes) != len(categories) or len(review_by_id) != len(review_notes):
        raise RuntimeError("Review notes must contain exactly one row per category")
    if set(review_by_id) != category_ids:
        raise RuntimeError("Review-note category IDs do not match the 40 seed categories")
    if any(r["review_status"] not in REVIEW_STATUS_TITLES or not r["review_assessment"] for r in review_notes):
        raise RuntimeError("Review notes contain an unknown status or empty assessment")

    children = defaultdict(list)
    for node in categories:
        children[node["parent_id"]].append(node["node_id"])

    def get_pos(node):
        cur = node
        while cur["node_kind"] != "根":
            cur = by_id[cur["parent_id"]]
        return cur["pos"]

    def category_path(node):
        chain = [node]
        cur = node
        while cur["parent_id"]:
            cur = by_id[cur["parent_id"]]
            chain.append(cur)
        chain.reverse()
        return " > ".join(x["lemma"] for x in chain)

    cat_pos = {c["node_id"]: get_pos(c) for c in categories}
    leaves = [c for c in categories if not children[c["node_id"]]]
    assert len(leaves) == 32, f"Expected 32 terminal categories, found {len(leaves)}"

    def is_descendant(node_id, ancestor_id):
        cur = by_id[node_id]
        while cur["parent_id"]:
            if cur["parent_id"] == ancestor_id:
                return True
            cur = by_id[cur["parent_id"]]
        return False

    def is_in_subtree(node_id, ancestor_id):
        return node_id == ancestor_id or is_descendant(node_id, ancestor_id)

    internal_ids = {c["node_id"] for c in categories if children[c["node_id"]]}
    internal_direct_senses = [s for s in senses if s["parent_id"] in internal_ids]

    query_texts = [
        f"Instruct: {TASK}\nQuery: 词形：{s['lemma']}；词性：{s['pos']}；义项释义：{s['sense_gloss']}"
        for s in senses
    ]
    document_texts = [
        "Chinese semantic taxonomy category. "
        f"Part of speech: {cat_pos[c['node_id']]}. "
        f"Category type: {category_kind(c)}. "
        f"Chinese category path: {category_path(c)}. "
        f"Most specific named scope: {c['lemma']}."
        for c in categories
    ]

    started = time.monotonic()
    print(f"Loading {MODEL_ID} at {MODEL_REVISION}", flush=True)
    model_path = snapshot_download(repo_id=MODEL_ID, revision=MODEL_REVISION)
    model, tokenizer = load(model_path)
    load_seconds = time.monotonic() - started

    def embed_all(texts, label):
        parts = []
        for start in range(0, len(texts), BATCH_SIZE):
            batch = texts[start : start + BATCH_SIZE]
            t0 = time.monotonic()
            result = generate(
                model,
                tokenizer,
                texts=batch,
                max_length=MAX_LENGTH,
                padding=True,
                truncation=True,
            )
            vectors = getattr(result, "text_embeds", None)
            if vectors is None:
                raise RuntimeError(
                    f"mlx-embeddings output lacks text_embeds; got {type(result).__name__}"
                )
            mx.eval(vectors)
            arr = np.asarray(vectors, dtype=np.float32)
            if arr.ndim != 2 or arr.shape[0] != len(batch):
                raise RuntimeError(f"Unexpected {label} embedding shape {arr.shape}")
            norms = np.linalg.norm(arr, axis=1, keepdims=True)
            if np.any(norms == 0):
                raise RuntimeError(f"Zero vector in {label} embeddings")
            parts.append(arr / norms)
            print(
                f"{label}: {min(start + len(batch), len(texts))}/{len(texts)} "
                f"batch_s={time.monotonic() - t0:.3f}",
                flush=True,
            )
        return np.concatenate(parts, axis=0)

    query_vectors = embed_all(query_texts, "sense")
    category_vectors = embed_all(document_texts, "category")
    if query_vectors.shape[1] != category_vectors.shape[1]:
        raise RuntimeError("Query and category embedding dimensions differ")
    embedding_dim = int(query_vectors.shape[1])
    if embedding_dim != 4096:
        raise RuntimeError(f"Expected 4096 embedding dimensions, got {embedding_dim}")
    infer_seconds = time.monotonic() - started - load_seconds
    cat_index = {c["node_id"]: i for i, c in enumerate(categories)}

    records = []
    predictions = {}
    shortlist_ranks = Counter()
    for i, sense in enumerate(senses):
        pos = sense["pos"]
        candidates = [c["node_id"] for c in categories if cat_pos[c["node_id"]] == pos]
        if not candidates:
            raise RuntimeError(f"No categories for POS={pos}")
        scores = query_vectors[i] @ category_vectors.T
        ranking = sorted(candidates, key=lambda cid: float(scores[cat_index[cid]]), reverse=True)
        chosen = ranking[0]
        shortlist = ranking[:3]
        predictions[sense["node_id"]] = chosen
        top3 = [
            {"node_id": cid, "label": by_id[cid]["lemma"], "node_kind": category_kind(by_id[cid]), "score": round(float(scores[cat_index[cid]]), 6)}
            for cid in shortlist
        ]
        existing = sense["parent_id"]
        if existing in shortlist:
            shortlist_ranks[shortlist.index(existing) + 1] += 1
        best_score = float(scores[cat_index[ranking[0]]])
        next_score = float(scores[cat_index[ranking[1]]]) if len(ranking) > 1 else None
        if chosen == existing:
            relation = "same_node"
        elif is_descendant(existing, chosen):
            relation = "predicted_ancestor_of_curated"
        elif is_descendant(chosen, existing):
            relation = "predicted_descendant_of_curated"
        else:
            relation = "different_branch"
        records.append({
            "sense_node_id": sense["node_id"],
            "lemma": sense["lemma"],
            "wordform": sense["wordform"],
            "pos": pos,
            "sense_gloss_zh": sense["sense_gloss"],
            "source_url": sense["source_url"],
            "source_license": sense["source_license"],
            "curated_parent_id": existing,
            "curated_parent_label": by_id[existing]["lemma"],
            "embedding_top1_category_id": chosen,
            "embedding_top1_category_label": by_id[chosen]["lemma"],
            "top1_relation_to_curated": relation,
            "top1_cosine": f"{best_score:.6f}",
            "top1_minus_top2": "" if next_score is None else f"{best_score - next_score:.6f}",
            "top1_exact_matches_curated": str(chosen == existing).lower(),
            "top1_same_branch_as_curated": str(relation != "different_branch").lower(),
            "top3_category_candidates": json.dumps(top3, ensure_ascii=False, separators=(",", ":")),
        })

    fields = list(records[0])
    with OUT_TSV.open("w", encoding="utf-8", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=fields, delimiter="\t", lineterminator="\n")
        writer.writeheader()
        writer.writerows(records)

    direct_counts = Counter(s["parent_id"] for s in senses)
    predicted_counts = Counter(predictions.values())
    exact_matches = sum(r["top1_exact_matches_curated"] == "true" for r in records)
    branch_matches = sum(r["top1_same_branch_as_curated"] == "true" for r in records)
    mismatch_rows = [r for r in records if r["top1_exact_matches_curated"] != "true"]
    shortlist_counts = {k: sum(shortlist_ranks[rank] for rank in range(1, k + 1)) for k in (2, 3)}
    shortlist_summary = "；".join(
        f"Top-{k} {covered}/{len(records)} ({covered / len(records):.1%})"
        for k, covered in shortlist_counts.items()
    )

    audit_rows = []
    for cat in categories:
        cid = cat["node_id"]
        descendants = [c["node_id"] for c in categories if is_descendant(c["node_id"], cid)]
        scope_ids = {cid, *descendants}
        descendant_senses = [s for s in senses if s["parent_id"] in scope_ids]
        predicted_in_scope = sum(is_in_subtree(predictions[s["node_id"]], cid) for s in senses)
        escaped = sum(not is_in_subtree(predictions[s["node_id"]], cid) for s in descendant_senses)
        inbound = sum(
            s["parent_id"] not in scope_ids and is_in_subtree(predictions[s["node_id"]], cid)
            for s in senses
        )
        direct_moved_out = sum(s["parent_id"] == cid and predictions[s["node_id"]] != cid for s in senses)
        direct_moved_in = sum(s["parent_id"] != cid and predictions[s["node_id"]] == cid for s in senses)
        same_parent_peers = [
            other for other in categories
            if other["node_id"] != cid
            and cat_pos[other["node_id"]] == cat_pos[cid]
            and other["parent_id"] == cat["parent_id"]
        ]
        nearest_peer = None
        if same_parent_peers:
            nearest_peer = max(
                same_parent_peers,
                key=lambda other: float(category_vectors[cat_index[cid]] @ category_vectors[cat_index[other["node_id"]]]),
            )
            peer_cos = float(category_vectors[cat_index[cid]] @ category_vectors[cat_index[nearest_peer["node_id"]]])
        else:
            peer_cos = None
        is_internal = bool(children[cid])
        if is_internal:
            note = "internal_node_review_direct_vs_subtree"
        elif direct_counts[cid] == 0:
            note = "no_seed_example"
        elif direct_moved_out or direct_moved_in:
            note = "embedding_disagreement_review"
        elif direct_counts[cid] == 1:
            note = "single_seed_example_only"
        else:
            note = "no_mismatch_on_seed_not_proof"
        audit_rows.append({
            "category_id": cid,
            "label_zh": cat["lemma"],
            "pos": cat_pos[cid],
            "node_kind": category_kind(cat),
            "depth": cat["depth"],
            "parent_id": cat["parent_id"],
            "is_terminal_leaf": str(not is_internal).lower(),
            "curated_direct_senses": direct_counts[cid],
            "curated_descendant_senses": len(descendant_senses),
            "embedding_predicted_direct_count": predicted_counts[cid],
            "embedding_predicted_into_subtree": predicted_in_scope,
            "curated_direct_members_moved_out": direct_moved_out,
            "outside_members_moved_in_directly": direct_moved_in,
            "curated_members_moved_out_by_embedding": escaped,
            "outside_members_moved_in_by_embedding": inbound,
            "nearest_same_parent_peer": "" if nearest_peer is None else nearest_peer["lemma"],
            "nearest_peer_id": "" if nearest_peer is None else nearest_peer["node_id"],
            "nearest_peer_cosine": "" if peer_cos is None else f"{peer_cos:.6f}",
            "audit_status": note,
            "review_status": review_by_id[cid]["review_status"],
            "review_assessment": review_by_id[cid]["review_assessment"],
        })

    # Category-to-category peer pairs are a cue for boundary review, not proof of overlap.
    pair_rows = []
    seen_pairs = set()
    for cat in categories:
        peers = [
            other for other in categories
            if other["node_id"] != cat["node_id"]
            and cat_pos[other["node_id"]] == cat_pos[cat["node_id"]]
            and other["parent_id"] == cat["parent_id"]
        ]
        for other in peers:
            pair = tuple(sorted((cat["node_id"], other["node_id"])))
            if pair in seen_pairs:
                continue
            seen_pairs.add(pair)
            score = float(category_vectors[cat_index[pair[0]]] @ category_vectors[cat_index[pair[1]]])
            pair_rows.append((score, pair[0], pair[1]))
    pair_rows.sort(reverse=True)
    internal_assignment_text = "；".join(
        f"{s['lemma']}→{by_id[s['parent_id']]['lemma']}"
        for s in internal_direct_senses
    ) or "无"
    single_example_leaves = [c["lemma"] for c in leaves if direct_counts[c["node_id"]] == 1]
    review_counts = Counter(review_by_id[c["node_id"]]["review_status"] for c in categories)
    review_summary = "；".join(
        f"{REVIEW_STATUS_TITLES[status]} {review_counts[status]} 类"
        for status in REVIEW_STATUS_ORDER
    )
    priority_names = "、".join(
        c["lemma"] for c in categories
        if review_by_id[c["node_id"]]["review_status"] == "priority_restructure"
    )
    boundary_names = "、".join(
        c["lemma"] for c in categories
        if review_by_id[c["node_id"]]["review_status"] == "boundary_review"
    )
    low_sample_names = "、".join(
        c["lemma"] for c in categories
        if review_by_id[c["node_id"]]["review_status"] == "low_sample"
    )

    load_s = load_seconds
    report = [
        "# Qwen3 Embedding 8B：中文 40 类试分与类别审查",
        "",
        "## 试验范围与方法",
        "",
        f"- 模型：`{MODEL_ID}`，revision `{MODEL_REVISION}`；8-bit mxfp8 MLX 转换版；`mlx-embeddings=={MLX_EMBEDDINGS_VERSION}`。",
        "- 输入：`zh_tree_seed.tsv` 中全部中文词义节点；每个 query 使用词形、POS 和中文人工义项释义，不使用英文源 gloss。",
        f"- 候选：按 POS 限制，在 40 个分类节点中直接取 cosine top-1；其中 {len(leaves)} 个终端叶类、{len(internal_ids)} 个内部节点，不把父类强制压到叶类。",
        "- 对65条义项全部强制取 top-1，未设拒绝/弃权阈值；cosine 仅用于候选排序，不是置信概率。",
        "- 类别原型：分类名 + POS + 从词性根到该类别的完整路径；未加入词条例子，避免用原有归类泄漏标签。",
        "- 方法：Qwen3 Embedding 指令式 query 向量与类别原型向量点积；模型使用 last-token pooling，输出单位向量，点积等于 cosine。",
        f"- 向量维度：{embedding_dim}；不是生成式分类，也不把 cosine 分数解释为概率。",
        "- 对照：现有 `parent_id` 是人工 curated 标签，只能作一致性参照，不是真值集；模型分歧表示待复核，不表示模型发现了错误。",
        "- 当前种子中直接挂到内部节点的义项：" + internal_assignment_text + "。因此分类候选保留内部节点，避免把父类义项硬塞进其子类。",
        "- 本次只覆盖中文种子；日英只有分类标签，没有对应词义样本，不能评估日英类别。",
        "",
        "## 总体结果",
        "",
        f"- 义项数：{len(senses)}；POS 分布：`{dict(Counter(s['pos'] for s in senses))}`。",
        f"- Top-1 节点与现有人工归属完全一致：{exact_matches}/{len(senses)} ({exact_matches / len(senses):.1%})。这是 seed agreement，不是准确率。",
        f"- 前 k 个候选包含现有归属节点：{shortlist_summary}。这是种子标签的候选覆盖，不代表候选都正确，也不授权自动挂边。",
        f"- Top-1 与人工类别处于同一上下位分支（含精确一致）：{branch_matches}/{len(senses)} ({branch_matches / len(senses):.1%})；仍不是准确率。",
        f"- 与人工归属节点不一致、需查看明细：{len(mismatch_rows)} 条。",
        f"- 叶类别中只有 1 个现有义项样本的有 {len(single_example_leaves)}/{len(leaves)} 个：" + "、".join(single_example_leaves) + "。",
        f"- 单独模型加载耗时：{load_s:.2f}s；本轮向量推理耗时：{infer_seconds:.2f}s。",
        f"- 逐类初审意见（非独立词典审定）覆盖 {len(review_notes)}/{len(categories)} 类：{review_summary}。",
        f"- 优先重审结构：{priority_names}；边界/命名待复核：{boundary_names}。",
        f"- 种子样本不足、暂不能判断边界：{low_sample_names}。",
        "- 本轮只新增审查意见，没有修改 `zh_tree_seed.tsv` 或 40 类 taxonomy；初审意见依据现有类名、父子结构、65 条义项和模型分歧线索。",
        "",
        "## 40 个分类节点逐项审查",
        "",
        "`nearest peer cosine` 只提示原型相似，不等于分类重叠。`direct moved out/in` 是直接归属变化；`subtree moved out/in` 是整棵子树范围变化。",
        "`初审意见`是本轮针对当前小种子和类目结构的语义审查，不是独立词典或母语专家认证；模型分歧仅是复核线索。",
        "",
        "| 类别 | POS | 类型/深度 | 叶节点 | 现有直挂/子树样本 | 模型直挂/入子树 | 直接移出/移入 | 最近同父类别 (cosine) | 自动状态 |",
        "|---|---|---:|:---:|---:|---:|---:|---|---|",
    ]
    for a in audit_rows:
        scope = str(a["curated_direct_senses"]) if a["is_terminal_leaf"] == "true" else f"{a['curated_direct_senses']}/{a['curated_descendant_senses']}"
        model_scope = f"{a['embedding_predicted_direct_count']}/{a['embedding_predicted_into_subtree']}"
        direct_moved = f"{a['curated_direct_members_moved_out']}/{a['outside_members_moved_in_directly']}"
        peer = "—" if not a["nearest_same_parent_peer"] else f"{a['nearest_same_parent_peer']} ({a['nearest_peer_cosine']})"
        report.append(
            f"| {a['label_zh']} (`{a['category_id']}`) | {a['pos']} | {a['node_kind']}/{a['depth']} | {a['is_terminal_leaf']} | {scope} | {model_scope} | {direct_moved} | {peer} | `{a['audit_status']}` |"
        )
    report.extend([
        "",
        "### 40 类逐项语义初审意见",
        "",
        "| 类别 | 初审状态 | 初审意见 |",
        "|---|---|---|",
    ])
    for a in audit_rows:
        review_title = REVIEW_STATUS_TITLES[a["review_status"]]
        report.append(
            f"| {a['label_zh']} (`{a['category_id']}`) | {review_title} | {a['review_assessment']} |"
        )
    report.extend(["", "## 原归属与模型 Top-1 不一致的义项", ""])
    if mismatch_rows:
        report.extend([
            "| 词义 | POS/释义 | 原人工类别 | 模型 Top-1 类别 | 关系 / cosine / margin | Top-3 类别 |",
            "|---|---|---|---|---|---|",
        ])
        for r in mismatch_rows:
            top3 = json.loads(r["top3_category_candidates"])
            top3_text = "<br>".join(f"{x['label']} ({x['score']:.4f})" for x in top3)
            margin = r["top1_minus_top2"] or "—"
            report.append(
                f"| {r['lemma']} (`{r['sense_node_id']}`) | {r['pos']}：{r['sense_gloss_zh']} | {r['curated_parent_label']} | {r['embedding_top1_category_label']} | {r['top1_relation_to_curated']} / {r['top1_cosine']} / {margin} | {top3_text} |"
            )
    else:
        report.append("没有分歧；这不代表类别边界已被验证，只代表本小样本上 embedding top-1 与现有归类一致。")
    report.extend(["", "## 同父类别原型的高相似候选", "", "仅用于找出值得检查边界的类别对；相似分数不是上下位关系证据。", "", "| 类别 A | 类别 B | POS | cosine |", "|---|---|---|---:|"])
    for score, a_id, b_id in pair_rows[:12]:
        report.append(f"| {by_id[a_id]['lemma']} (`{a_id}`) | {by_id[b_id]['lemma']} (`{b_id}`) | {cat_pos[a_id]} | {score:.6f} |")
    report.extend([
        "",
        "## 结论边界",
        "",
        "这个试验只检查了 65 个已有中文种子义项能否被向量原型粗分到现有 40 个同 POS 分类节点，并把不一致项与类间近邻列为复核线索。40 个节点中有内部节点与终端叶类，不是 40 个平级标签；叶类中若干只有一个种子义项。初审意见是针对当前种子结构的待审建议，不是独立词典判定。原型只有名称与路径，未训练或校准。该分数不能证明分类正确、不能生成新的 hypernym 边，也不能替代词义树覆盖率评测。日英分类暂未用词义数据测试。",
        "",
        "## 来源与许可",
        "",
        "输入来自 `zh_tree_seed.tsv`；其中 CC-CEDICT 词项及改编受该种子报告所载 CC BY-SA 4.0 署名/相同方式共享要求约束。本试验没有下载或再分发完整词典。",
    ])
    OUT_MD.write_text("\n".join(report) + "\n", encoding="utf-8")

    audit_fields = list(audit_rows[0])
    audit_tsv = ROOT / "zh_seed_qwen3_embedding_category_audit.tsv"
    with audit_tsv.open("w", encoding="utf-8", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=audit_fields, delimiter="\t", lineterminator="\n")
        writer.writeheader()
        writer.writerows(audit_rows)

    print(f"RESULT senses={len(records)} categories={len(categories)} terminal_leaves={len(leaves)} exact_matches={exact_matches}/{len(records)} branch_matches={branch_matches}/{len(records)} mismatches={len(mismatch_rows)} review_notes={len(review_notes)}")
    print(f"WROTE {OUT_TSV}")
    print(f"WROTE {audit_tsv}")
    print(f"WROTE {OUT_MD}")
    print("TOP_MISMATCHES")
    for r in mismatch_rows[:15]:
        print(r["sense_node_id"], r["sense_gloss_zh"], "curated=", r["curated_parent_label"], "pred=", r["embedding_top1_category_label"], "relation=", r["top1_relation_to_curated"], "cos=", r["top1_cosine"], "top3=", r["top3_category_candidates"])
    print("CATEGORY_SUMMARY")
    for a in audit_rows:
        print(a["category_id"], a["label_zh"], "direct=", a["curated_direct_senses"], "subtree=", a["curated_descendant_senses"], "pred_direct=", a["embedding_predicted_direct_count"], "pred_subtree=", a["embedding_predicted_into_subtree"], "out/in=", a["curated_direct_members_moved_out"], a["outside_members_moved_in_directly"], "model_status=", a["audit_status"], "review_status=", a["review_status"])


if __name__ == "__main__":
    main()
