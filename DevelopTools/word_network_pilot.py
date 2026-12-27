"""Pilot semantic word network for Mineside.

This pilot consumes the existing curated lexical seed and separates:
- one-class POS assignment for every lexical word;
- curated lexical -> parent taxonomy edges (weight 0.8);
- teacher-reviewed synonym edges (weight 1.0);
- teacher-reviewed near-synonym edges (weight 0.8).

It does not treat embedding proximity as a semantic edge and does not attach to
Mineside App or Heart. The full network needs licensed dictionaries and review.
"""
from __future__ import annotations

import argparse
import csv
import hashlib
import itertools
import json
import os
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Sequence, Union


RELATION_WEIGHTS = {"synonym": 1.0, "near_synonym": 0.8, "hypernym": 0.8}


def classify_pos(pos: str) -> str:
    """Collapse seed POS tags into the three memory-routing classes."""
    value = (pos or "").strip().lower()
    if value in {"名词", "noun", "n"}:
        return "noun"
    if value in {"动词", "verb", "v"}:
        return "verb"
    # The memory layer treats modifiers, adverbs and auxiliaries as condition
    # material. This is the explicit pilot rule, not a universal POS claim.
    if value in {
        "形容词", "副词", "助动词", "adjective", "adverb", "auxiliary", "condition"
    }:
        return "condition"
    # Keep every lexical item classifiable rather than silently dropping it.
    return "condition"


def _read_lines(source: Union[str, Path, Iterable[str]]) -> Iterable[str]:
    if isinstance(source, (str, Path)):
        with open(source, "r", encoding="utf-8", newline="") as handle:
            for line in handle:
                yield line
    else:
        yield from source


def parse_seed_tsv(source: Union[str, Path, Iterable[str]]) -> List[Dict[str, str]]:
    rows = list(csv.DictReader(_read_lines(source), delimiter="\t"))
    return [row for row in rows if row.get("node_id")]


def _pair_id(left: str, right: str) -> str:
    ordered = sorted((left, right))
    return "pair-" + hashlib.sha256("\0".join(ordered).encode("utf-8")).hexdigest()[:20]


def _node_from_row(row: Dict[str, str]) -> Dict[str, Any]:
    lexical = row.get("node_kind") == "词项" or row.get("node_id", "").startswith("zh:lex:")
    word = row.get("wordform") or row.get("lemma") or ""
    return {
        "node_id": row["node_id"],
        "node_kind": "word" if lexical else "taxonomy",
        "language": row.get("language", ""),
        "word": word,
        "lemma": row.get("lemma", ""),
        "pos": row.get("pos", ""),
        "class": classify_pos(row.get("pos", "")) if lexical else None,
        "sense_id": row.get("sense_id", ""),
        "gloss": row.get("sense_gloss", "") or row.get("source_gloss_en", ""),
        "parent_id": row.get("parent_id", ""),
        "source_url": row.get("source_url", ""),
        "source_license": row.get("source_license", ""),
        "curation_note": row.get("curation_note", ""),
    }


def _candidate_pairs(rows: Sequence[Dict[str, str]]) -> List[Dict[str, Any]]:
    lexical = [r for r in rows if r.get("node_kind") == "词项" or r.get("node_id", "").startswith("zh:lex:")]
    groups: Dict[tuple, List[Dict[str, str]]] = {}
    for row in lexical:
        key = (row.get("language", ""), classify_pos(row.get("pos", "")), row.get("parent_id", ""))
        groups.setdefault(key, []).append(row)
    pairs: List[Dict[str, Any]] = []
    for group in groups.values():
        for left, right in itertools.combinations(group, 2):
            left_word = left.get("wordform") or left.get("lemma") or ""
            right_word = right.get("wordform") or right.get("lemma") or ""
            if not left_word or not right_word or left_word == right_word:
                continue
            pairs.append(
                {
                    "pair_id": _pair_id(left["node_id"], right["node_id"]),
                    "language": left.get("language", ""),
                    "class": classify_pos(left.get("pos", "")),
                    "words": [left_word, right_word],
                    "node_ids": [left["node_id"], right["node_id"]],
                    "glosses": [left.get("sense_gloss", ""), right.get("sense_gloss", "")],
                    "sense_ids": [left.get("sense_id", ""), right.get("sense_id", "")],
                }
            )
    return pairs


def build_network(
    rows: Sequence[Dict[str, str]], relation_teacher: Optional[Any] = None
) -> Dict[str, Any]:
    nodes_by_id: Dict[str, Dict[str, Any]] = {}
    edges: Dict[tuple, Dict[str, Any]] = {}
    lexical_ids = set()

    for row in rows:
        node = _node_from_row(row)
        if node["node_kind"] == "word":
            lexical_ids.add(node["node_id"])
        nodes_by_id[node["node_id"]] = node

    for row in rows:
        if row.get("node_kind") != "词项" and not row.get("node_id", "").startswith("zh:lex:"):
            continue
        source = row["node_id"]
        parent = row.get("parent_id", "")
        if not parent:
            continue
        if parent not in nodes_by_id:
            nodes_by_id[parent] = {
                "node_id": parent,
                "node_kind": "taxonomy",
                "language": row.get("language", ""),
                "word": parent.rsplit(":", 1)[-1],
                "lemma": "",
                "pos": "",
                "class": None,
                "sense_id": "",
                "gloss": "",
                "parent_id": "",
                "source_url": "",
                "source_license": "",
                "curation_note": "parent referenced by lexical seed",
            }
        key = (source, parent, "hypernym")
        edges[key] = {
            "source": source,
            "target": parent,
            "relation": "hypernym",
            "weight": RELATION_WEIGHTS["hypernym"],
            "evidence": "curated_parent",
        }

    pairs = _candidate_pairs(rows)
    if relation_teacher is not None and pairs:
        decisions = relation_teacher.classify_pairs(pairs, rows[0].get("language", "") if rows else "")
        by_id = {p["pair_id"]: p for p in pairs}
        for decision in decisions:
            pair_id = decision.get("pair_id")
            relation = decision.get("relation")
            if pair_id not in by_id or relation not in {"synonym", "near_synonym"}:
                continue
            pair = by_id[pair_id]
            left, right = pair["node_ids"]
            for source, target in ((left, right), (right, left)):
                key = (source, target, relation)
                edges[key] = {
                    "source": source,
                    "target": target,
                    "relation": relation,
                    "weight": RELATION_WEIGHTS[relation],
                    "evidence": "teacher_candidate_review",
                    "pair_id": pair_id,
                }

    return {
        "version": "mineside-word-network-pilot/0.1",
        "weight_policy": dict(RELATION_WEIGHTS),
        "classification_policy": {
            "noun": ["名词", "noun"],
            "verb": ["动词", "verb"],
            "condition": ["形容词", "副词", "助动词", "adjective", "adverb", "auxiliary"],
            "fallback": "unknown POS is condition in this pilot; review before production",
        },
        "nodes": sorted(nodes_by_id.values(), key=lambda x: x["node_id"]),
        "edges": sorted(edges.values(), key=lambda x: (x["source"], x["relation"], x["target"])),
        "candidate_pair_count": len(pairs),
        "lexical_node_count": len(lexical_ids),
    }


class QwenRelationTeacher:
    """Batch Qwen4 relation proposer; only emits candidate edges."""

    def __init__(self, client: Any, batch_size: int = 24) -> None:
        self.client = client
        self.batch_size = batch_size

    def classify_pairs(self, pairs: Sequence[Dict[str, Any]], language: str) -> List[Dict[str, str]]:
        result: List[Dict[str, str]] = []
        for start in range(0, len(pairs), self.batch_size):
            batch = list(pairs[start : start + self.batch_size])
            prompt = (
                "You are a lexical relation proposer. For each pair, return exactly one relation: "
                "synonym, near_synonym, or none. Same meaning in the same POS is synonym. "
                "Close but not identical meaning, including sibling concepts, is near_synonym. "
                "Do not use world knowledge to invent hypernyms; parent edges come from the seed taxonomy. "
                "Return only JSON array objects: {pair_id, relation}. Language=%s\n%s"
                % (language, json.dumps(batch, ensure_ascii=False))
            )
            content = self.client._chat(prompt, max_tokens=max(1024, len(batch) * 32))
            fenced = content.strip()
            if fenced.startswith("```"):
                fenced = fenced.strip("`")
                if fenced.startswith("json"):
                    fenced = fenced[4:].lstrip()
            payload = json.loads(fenced)
            if not isinstance(payload, list):
                raise ValueError("Qwen relation response is not a list")
            result.extend(
                item for item in payload
                if isinstance(item, dict) and isinstance(item.get("pair_id"), str)
            )
        return result


def _main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--seed", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--qwen4", action="store_true")
    parser.add_argument("--base-url", default="http://127.0.0.1:8000/v1")
    parser.add_argument("--model", default="Qwen4-35B-A3B-oQ3e-mtp")
    parser.add_argument("--api-key-env", default="OMLX_API_KEY")
    args = parser.parse_args()
    rows = parse_seed_tsv(args.seed)
    teacher = None
    if args.qwen4:
        from memory6_pipeline import OpenAICompatibleTeacher

        teacher = QwenRelationTeacher(
            OpenAICompatibleTeacher(
                args.base_url,
                args.model,
                api_key=os.environ.get(args.api_key_env, ""),
                max_tokens=2048,
            )
        )
    network = build_network(rows, relation_teacher=teacher)
    with open(args.out, "w", encoding="utf-8") as handle:
        json.dump(network, handle, ensure_ascii=False, indent=2, sort_keys=True)
    print("NODES=%d EDGES=%d CANDIDATES=%d" % (len(network["nodes"]), len(network["edges"]), network["candidate_pair_count"]))
    return 0


if __name__ == "__main__":
    raise SystemExit(_main())
