#!/usr/bin/env python3
"""Run the Mineside Swift Memory path on official LoCoMo QA samples.

Gold answers and evidence are loaded only after inference, for scoring and audit.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import re
import statistics
import subprocess
import time
import urllib.error
import urllib.request
from collections import Counter, defaultdict
from datetime import datetime
from pathlib import Path
from typing import Any

from locomo_swift_eval import (
    build_answer_message,
    build_chat_payload,
    build_empty_answer_message,
    build_replay_input,
    decode_chat_completion,
    extract_user_content,
    parse_model_answer,
    score_answer,
)

FORBIDDEN_REPLAY_KEYS = {"answer", "evidence", "adversarial_answer"}
CATEGORY_NAMES = {
    1: "multi-hop",
    2: "temporal",
    3: "open-domain",
    4: "single-hop",
    5: "adversarial",
}


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def write_json(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix(path.suffix + ".tmp")
    temp.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    temp.replace(path)


def write_jsonl(path: Path, rows: list[dict[str, Any]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix(path.suffix + ".tmp")
    with temp.open("w", encoding="utf-8") as stream:
        for row in rows:
            stream.write(json.dumps(row, ensure_ascii=False, separators=(",", ":")) + "\n")
    temp.replace(path)


def load_jsonl(path: Path) -> list[dict[str, Any]]:
    if not path.exists():
        return []
    rows = []
    with path.open(encoding="utf-8") as stream:
        for line_no, line in enumerate(stream, 1):
            if not line.strip():
                continue
            try:
                rows.append(json.loads(line))
            except json.JSONDecodeError as exc:
                raise ValueError(f"invalid JSONL at {path}:{line_no}: {exc}") from exc
    return rows


def contains_forbidden_key(value: Any) -> bool:
    if isinstance(value, dict):
        return any(key in FORBIDDEN_REPLAY_KEYS or contains_forbidden_key(child)
                   for key, child in value.items())
    if isinstance(value, list):
        return any(contains_forbidden_key(child) for child in value)
    return False


def flatten_strings(value: Any) -> list[str]:
    if isinstance(value, str):
        return [value]
    if isinstance(value, list):
        return [item for child in value for item in flatten_strings(child)]
    if isinstance(value, dict):
        return [item for child in value.values() for item in flatten_strings(child)]
    return []


def safe_name(value: str) -> str:
    return re.sub(r"[^A-Za-z0-9_.-]+", "_", value)


def api_url(base_url: str) -> str:
    base = base_url.rstrip("/")
    return base + "/chat/completions" if base.endswith("/v1") else base + "/v1/chat/completions"


def load_api_key(path: Path) -> str:
    if not path.exists():
        return ""
    settings = json.loads(path.read_text(encoding="utf-8"))
    auth = settings.get("auth", {}) if isinstance(settings, dict) else {}
    value = auth.get("api_key", "") if isinstance(auth, dict) else ""
    return value if isinstance(value, str) else ""


def call_model(task: dict[str, Any], *, endpoint: str, model: str, api_key: str,
               timeout: int) -> dict[str, Any]:
    body = build_chat_payload(model, task["message"])
    request_bytes = json.dumps(body, ensure_ascii=False).encode("utf-8")
    errors: list[str] = []
    total_latency = 0.0
    for attempt in (1, 2):
        headers = {"Content-Type": "application/json"}
        if api_key:
            headers["Authorization"] = "Bearer " + api_key
        request = urllib.request.Request(endpoint, data=request_bytes, headers=headers, method="POST")
        started = time.monotonic()
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        try:
            with opener.open(request, timeout=timeout) as response:
                status_code = response.status
                response_bytes = response.read()
            total_latency += (time.monotonic() - started) * 1000
            if status_code != 200:
                errors.append(f"HTTP {status_code}")
                if status_code in (429, 500, 502, 503, 504) and attempt == 1:
                    time.sleep(1)
                    continue
                return result_row(task, model, "http_error", total_latency, errors)
            try:
                response_payload = json.loads(response_bytes)
                if not isinstance(response_payload, dict):
                    return result_row(task, model, "malformed_response", total_latency,
                                      ["top_level_not_object"])
                decoded = decode_chat_completion(response_payload)
            except (json.JSONDecodeError, TypeError, ValueError) as exc:
                return result_row(task, model, "malformed_response", total_latency,
                                  [type(exc).__name__])
            raw = decoded.get("content")
            prediction = parse_model_answer(raw if isinstance(raw, str) else None)
            prompt_tokens = decoded.get("prompt_tokens")
            completion_tokens = decoded.get("completion_tokens")
            finish_reason = decoded.get("finish_reason")
            actual_model = decoded.get("model")
            if actual_model != model:
                state = "model_mismatch"
            elif not isinstance(raw, str) or not prediction:
                state = "empty_content"
            elif finish_reason == "length":
                state = "incomplete"
            elif not isinstance(prompt_tokens, int) or prompt_tokens <= 0 or not isinstance(completion_tokens, int) or completion_tokens <= 0:
                state = "unverified_usage"
            else:
                state = "ok"
            return {
                "id": task["id"], "sample_id": task["sample_id"], "arm": task["arm"],
                "category": task["category"], "question": task["question"],
                "status": state, "model": actual_model, "requested_model": model,
                "prediction": prediction, "raw_content": raw if isinstance(raw, str) else None,
                "finish_reason": finish_reason, "prompt_tokens": prompt_tokens,
                "completion_tokens": completion_tokens, "latency_ms": round(total_latency, 1),
                "attempts": attempt, "prior_errors": errors,
                "prompt_sha256": task["prompt_sha256"],
            }
        except urllib.error.HTTPError as exc:
            total_latency += (time.monotonic() - started) * 1000
            errors.append(f"HTTP {exc.code}")
            if exc.code in (429, 500, 502, 503, 504) and attempt == 1:
                time.sleep(1)
                continue
            return result_row(task, model, "http_error", total_latency, errors)
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            total_latency += (time.monotonic() - started) * 1000
            errors.append(type(exc).__name__)
            if attempt == 1:
                time.sleep(1)
                continue
            return result_row(task, model, "transport_error", total_latency, errors)
    return result_row(task, model, "transport_error", total_latency, errors)


def result_row(task: dict[str, Any], model: str, status: str, latency: float,
               errors: list[str]) -> dict[str, Any]:
    return {
        "id": task["id"], "sample_id": task["sample_id"], "arm": task["arm"],
        "category": task["category"], "question": task["question"], "status": status,
        "model": None, "requested_model": model, "prediction": "", "raw_content": None,
        "finish_reason": None, "prompt_tokens": None, "completion_tokens": None,
        "latency_ms": round(latency, 1), "attempts": len(errors),
        "prior_errors": errors, "prompt_sha256": task["prompt_sha256"],
    }


def get_source_turns(sample: dict[str, Any]) -> dict[str, dict[str, str]]:
    conversation = sample["conversation"]
    turns: dict[str, dict[str, str]] = {}
    for key, session in conversation.items():
        if re.fullmatch(r"session_\d+", key) and isinstance(session, list):
            for turn in session:
                dia_id = turn.get("dia_id")
                if dia_id is not None:
                    turns[str(dia_id)] = {
                        "speaker": str(turn.get("speaker", "")),
                        "text": str(turn.get("text", "")),
                    }
    return turns


def normalized_contains(haystack: str, needle: str) -> bool:
    normalize = lambda text: "".join(char.casefold() for char in text if char.isalnum())
    target = normalize(needle)
    return bool(target) and target in normalize(haystack)


DATE_HINT = "Use DATE of CONVERSATION to answer with an approximate date."


def add_temporal_hint(message: str, category: int) -> str:
    if category != 2:
        return message
    for marker in ("\n[问题]\n", "\n[QUESTION]\n"):
        if marker in message:
            prefix, question = message.rsplit(marker, 1)
            return prefix + marker + question + " " + DATE_HINT
    return message + "\n\n" + DATE_HINT


def source_prompt_with_passages(prompt: str, passages: list[dict[str, Any]]) -> str:
    """Replace app retrieval text with raw-turn matches; never reads benchmark gold."""
    content = extract_user_content(prompt)
    rendered = [str(p.get("quote", "")) for p in passages
                if isinstance(p, dict) and isinstance(p.get("quote"), str) and p["quote"]]
    if not rendered:
        return prompt
    retrieval = "\n".join(rendered)
    marker = "[检索结果]\n"
    question_marker = "\n\n[问题]\n"
    if marker in content:
        prefix, tail = content.split(marker, 1)
        if question_marker in tail:
            _, question = tail.split(question_marker, 1)
            content = prefix + marker + retrieval + question_marker + question
        else:
            content = prefix + marker + retrieval + "\n" + tail
    else:
        content += "\n\n[原文召回]\n" + retrieval
    return "<|im_start|>user\n" + content + "<|im_end|>"


def audit_sections(source_prompt: str | None) -> tuple[str, str, str]:
    if not source_prompt:
        return "", "", ""
    content = extract_user_content(source_prompt)
    retrieval_marker = "[检索结果]"
    question_marker = "[问题]"
    if retrieval_marker in content:
        history, remainder = content.split(retrieval_marker, 1)
        if question_marker in remainder:
            retrieval, question = remainder.split(question_marker, 1)
        else:
            retrieval, question = remainder, ""
        return history, retrieval, question
    if question_marker in content:
        history, question = content.split(question_marker, 1)
        return history, "", question
    return content, "", ""


def load_dataset(path: Path) -> list[dict[str, Any]]:
    value = json.loads(path.read_text(encoding="utf-8"))
    if isinstance(value, list):
        samples = value
    elif isinstance(value, dict) and isinstance(value.get("samples"), list):
        samples = value["samples"]
    else:
        raise ValueError("dataset must be a sample list or contain a 'samples' list")
    if not samples:
        raise ValueError("empty LoCoMo dataset")
    return samples


def run_replay(samples: list[dict[str, Any]], *, executable: Path, resources: Path,
               run_dir: Path, limit: int, source_recall: bool = False) -> list[dict[str, Any]]:
    input_dir = run_dir / "replay-inputs"
    prompt_dir = run_dir / "replay-prompts"
    db_dir = run_dir / "replay-dbs"
    log_dir = run_dir / "replay-logs"
    for directory in (input_dir, prompt_dir, db_dir, log_dir):
        directory.mkdir(parents=True, exist_ok=True)
    question_rows: list[dict[str, Any]] = []
    remaining = limit if limit > 0 else None
    for sample in samples:
        complete = build_replay_input(sample)
        if remaining == 0:
            break
        selected_count = len(complete["questions"]) if remaining is None else min(
            len(complete["questions"]), remaining
        )
        if selected_count == 0:
            continue
        replay_input = dict(complete)
        replay_input["questions"] = complete["questions"][:selected_count]
        if contains_forbidden_key(replay_input):
            raise AssertionError("gold answer/evidence key leaked into replay input")
        stem = safe_name(str(replay_input["sampleId"]))
        input_path = input_dir / f"{stem}.json"
        prompt_path = prompt_dir / f"{stem}.jsonl"
        db_path = db_dir / f"{stem}.db"
        write_json(input_path, replay_input)
        command = [str(executable), str(resources), str(input_path), str(db_path), str(prompt_path)]
        if source_recall:
            command.append("--source-recall")
        completed = subprocess.run(
            command,
            capture_output=True, text=True, check=False,
        )
        (log_dir / f"{stem}.stdout.log").write_text(completed.stdout, encoding="utf-8")
        (log_dir / f"{stem}.stderr.log").write_text(completed.stderr, encoding="utf-8")
        if completed.returncode != 0:
            raise RuntimeError(f"Swift replay failed for {stem}: {completed.stderr[-2000:]}")
        prompts = load_jsonl(prompt_path)
        expected = replay_input["questions"]
        if len(prompts) != len(expected):
            raise ValueError(f"prompt count mismatch for {stem}: {len(prompts)} != {len(expected)}")
        for actual, wanted in zip(prompts, expected):
            for key in ("id", "question", "category"):
                if actual.get(key) != wanted[key]:
                    raise ValueError(f"replay {key} mismatch for {wanted['id']}")
            question_rows.append({
                "id": actual["id"], "sample_id": replay_input["sampleId"],
                "question": actual["question"], "category": int(actual["category"]),
                "source_prompt": actual["prompt"],
                "source_passages": actual.get("sourcePassages", []),
                "source_candidate_ids": actual.get("sourceCandidateIds", []),
            })
        if remaining is not None:
            remaining -= selected_count
    if not question_rows:
        raise ValueError("no questions selected for replay")
    ids = [row["id"] for row in question_rows]
    if len(ids) != len(set(ids)):
        raise ValueError("duplicate question ids in replay output")
    return question_rows


def build_qa_map(samples: list[dict[str, Any]], selected_ids: list[str]) -> dict[str, dict[str, Any]]:
    wanted = set(selected_ids)
    mapping: dict[str, dict[str, Any]] = {}
    for sample in samples:
        replay = build_replay_input(sample)
        for question_row, qa in zip(replay["questions"], sample.get("qa", [])):
            if question_row["id"] in wanted:
                mapping[question_row["id"]] = {
                    "sample": sample, "qa": qa,
                    "source_turns": get_source_turns(sample),
                }
    if set(mapping) != wanted:
        raise ValueError("selected question IDs cannot be joined back to dataset gold")
    return mapping


def make_tasks(question_rows: list[dict[str, Any]], arms: list[str]) -> list[dict[str, Any]]:
    tasks = []
    for row in question_rows:
        for arm in arms:
            source_passages = row.get("source_passages", [])
            source_candidate_ids = row.get("source_candidate_ids", [])
            source_prompt = row["source_prompt"]
            if arm == "memory":
                message = build_answer_message(source_prompt)
            elif arm == "source":
                source_prompt = source_prompt_with_passages(source_prompt, source_passages)
                message = build_answer_message(source_prompt)
            else:
                message = build_empty_answer_message(row["question"])
                source_prompt = None
            message = add_temporal_hint(message, int(row["category"]))
            source_evidence_ids = [str(p["diaId"]) for p in source_passages
                                   if isinstance(p, dict) and p.get("diaId") is not None]
            tasks.append({
                "id": row["id"], "sample_id": row["sample_id"], "question": row["question"],
                "category": row["category"], "arm": arm, "message": message,
                "source_prompt": source_prompt,
                "source_evidence_ids": source_evidence_ids if arm == "source" else [],
                "source_candidate_ids": source_candidate_ids if arm == "source" else [],
                "source_passages": source_passages if arm == "source" else [],
                "prompt_sha256": sha256_bytes(message.encode("utf-8")),
            })
    return tasks


def evaluate(tasks: list[dict[str, Any]], results: dict[tuple[str, str], dict[str, Any]],
             qa_by_id: dict[str, dict[str, Any]], run_dir: Path, arms: list[str]) -> dict[str, Any]:
    summaries: dict[str, Any] = {"arms": {}, "paired": {}}
    scored_by_arm: dict[str, list[dict[str, Any]]] = {}
    for arm in arms:
        rows = []
        by_category: dict[int, list[dict[str, Any]]] = defaultdict(list)
        for task in tasks:
            if task["arm"] != arm:
                continue
            result = results.get((task["id"], arm))
            if result is None:
                continue
            source = qa_by_id[task["id"]]
            qa = source["qa"]
            category = int(qa["category"])
            expected = "no information available" if category == 5 else qa.get("answer")
            score = score_answer(result.get("prediction"), expected, category,
                                 status=result.get("status", "error"))
            history, retrieval, _ = audit_sections(task.get("source_prompt"))
            evidence_ids = flatten_strings(qa.get("evidence", []))
            evidence_turns = [source["source_turns"][key] for key in evidence_ids
                              if key in source["source_turns"]]
            record = {
                "id": task["id"], "sample_id": task["sample_id"], "arm": arm,
                "category": category, "category_name": CATEGORY_NAMES[category],
                "question": task["question"], "status": result.get("status"),
                "prediction": result.get("prediction"), "expected": expected,
                "adversarial_answer": qa.get("adversarial_answer") if category == 5 else None,
                "official_score": score, "evidence_ids": evidence_ids,
                "evidence_turns": evidence_turns,
                "evidence_ids_in_history": sum(key in history for key in evidence_ids),
                "evidence_ids_in_retrieval": sum(key in retrieval for key in evidence_ids),
                "source_turns_in_history": sum(
                    bool(turn["text"]) and normalized_contains(history, turn["text"])
                    for turn in evidence_turns
                ),
                "source_turns_in_retrieval": sum(
                    bool(turn["text"]) and normalized_contains(retrieval, turn["text"])
                    for turn in evidence_turns
                ),
                "model": result.get("model"), "requested_model": result.get("requested_model"),
                "prompt_tokens": result.get("prompt_tokens"),
                "completion_tokens": result.get("completion_tokens"),
                "finish_reason": result.get("finish_reason"),
                "latency_ms": result.get("latency_ms"),
                "prompt_sha256": result.get("prompt_sha256"),
                "prior_errors": result.get("prior_errors", []),
            }
            rows.append(record)
            by_category[category].append(record)
        scored_by_arm[arm] = rows
        write_jsonl(run_dir / f"scored-{arm}.jsonl", rows)
        cat_summary = {}
        for category in range(1, 6):
            group = by_category.get(category, [])
            successful = [row for row in group if row["status"] == "ok"]
            values = [row["official_score"] for row in successful if row["official_score"] is not None]
            cat_summary[str(category)] = {
                "name": CATEGORY_NAMES[category], "total": len(group),
                "scored": len(values), "failed_or_unverified": len(group) - len(values),
                "coverage": (len(values) / len(group)) if group else None,
                "official_score_mean_on_scored": statistics.mean(values) if values else None,
                "failure_statuses": dict(Counter(
                    row["status"] for row in group if row["status"] != "ok"
                )),
            }
        summaries["arms"][arm] = {
            "total": len(rows), "scored": sum(row["status"] == "ok" for row in rows),
            "failed_or_unverified": sum(row["status"] != "ok" for row in rows),
            "categories": cat_summary,
        }
    if "memory" in arms and "empty" in arms:
        memory = {(row["id"]): row for row in scored_by_arm.get("memory", [])}
        empty = {(row["id"]): row for row in scored_by_arm.get("empty", [])}
        paired: dict[int, list[float]] = defaultdict(list)
        counts: dict[int, int] = Counter()
        for item_id in memory.keys() & empty.keys():
            m, e = memory[item_id], empty[item_id]
            if m["status"] == "ok" and e["status"] == "ok":
                paired[m["category"]].append(m["official_score"] - e["official_score"])
                counts[m["category"]] += 1
        summaries["paired"] = {
            str(category): {
                "name": CATEGORY_NAMES[category], "paired_items": counts[category],
                "mean_memory_minus_empty": statistics.mean(values) if values else None,
            }
            for category, values in sorted(paired.items())
        }
    return summaries


def select_question_ids(samples: list[dict[str, Any]], limit: int) -> list[str]:
    selected: list[str] = []
    remaining = limit if limit > 0 else None
    for sample in samples:
        questions = build_replay_input(sample)["questions"]
        count = len(questions) if remaining is None else min(len(questions), remaining)
        selected.extend(row["id"] for row in questions[:count])
        if remaining is not None:
            remaining -= count
            if remaining == 0:
                break
    return selected


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dataset", type=Path, required=True)
    parser.add_argument("--executable", type=Path, required=True)
    parser.add_argument("--resources", type=Path, required=True)
    parser.add_argument("--run-dir", type=Path, required=True)
    parser.add_argument("--base-url", default="http://127.0.0.1:8000/v1")
    parser.add_argument("--model", default="Qwen4-35B-A3B-oQ3e-mtp")
    parser.add_argument("--settings", type=Path, default=Path.home() / ".omlx/settings.json")
    parser.add_argument("--limit", type=int, default=0, help="0 means all items")
    parser.add_argument("--concurrency", type=int, default=2)
    parser.add_argument("--timeout", type=int, default=180)
    parser.add_argument("--arms", default="memory,empty")
    args = parser.parse_args()
    if args.limit < 0 or args.concurrency < 1:
        parser.error("--limit must be >= 0 and --concurrency must be >= 1")
    arms = [arm.strip() for arm in args.arms.split(",") if arm.strip()]
    if not arms or any(arm not in ("memory", "source", "empty") for arm in arms) or len(arms) != len(set(arms)):
        parser.error("--arms must contain unique values from memory,source,empty")
    for required in (args.dataset, args.executable, args.resources):
        if not required.exists():
            parser.error(f"required path does not exist: {required}")
    args.run_dir.mkdir(parents=True, exist_ok=True)
    samples = load_dataset(args.dataset)
    selected_question_ids = select_question_ids(samples, args.limit)
    if not selected_question_ids:
        raise ValueError("no questions selected for replay")
    endpoint = api_url(args.base_url)
    manifest_data = {
        "started_at": datetime.now().astimezone().isoformat(),
        "dataset_path": str(args.dataset.resolve()), "dataset_sha256": sha256_file(args.dataset),
        "sample_count": len(samples), "selected_question_count": len(selected_question_ids),
        "selected_question_ids": selected_question_ids,
        "model": args.model, "base_url": args.base_url, "endpoint": endpoint,
        "temperature": 0, "max_tokens": 1024, "enable_thinking": False,
        "arms": arms, "limit": args.limit, "concurrency": args.concurrency,
        "executable_sha256": sha256_file(args.executable),
        "replay_source_sha256": sha256_file(Path(__file__).with_name("LoCoMoSwiftReplay.swift")),
        "qa_harness_sha256": sha256_file(Path(__file__).with_name("locomo_swift_eval.py")),
        "gold_answer_or_evidence_sent_to_model": False,
    }
    manifest_path = args.run_dir / "manifest.json"
    if manifest_path.exists():
        previous = json.loads(manifest_path.read_text(encoding="utf-8"))
        immutable = ("dataset_sha256", "selected_question_ids", "model", "endpoint", "arms",
                     "executable_sha256", "replay_source_sha256", "qa_harness_sha256")
        for key in immutable:
            if previous.get(key) != manifest_data.get(key):
                raise ValueError(f"run directory manifest mismatch: {key}")
    else:
        existing = [p for p in args.run_dir.iterdir() if p.name != "manifest.json"]
        if existing:
            raise ValueError("run directory has data but no manifest; choose a fresh run directory")
        write_json(manifest_path, manifest_data)

    question_rows = run_replay(
        samples, executable=args.executable.resolve(), resources=args.resources.resolve(),
        run_dir=args.run_dir, limit=args.limit, source_recall="source" in arms,
    )
    if [row["id"] for row in question_rows] != selected_question_ids:
        raise ValueError("replay output question IDs differ from the manifest")
    tasks = make_tasks(question_rows, arms)

    prompt_rows = [{key: task[key] for key in (
        "id", "sample_id", "arm", "category", "question", "message", "source_prompt",
        "source_evidence_ids", "source_candidate_ids", "source_passages", "prompt_sha256"
    )} for task in tasks]
    write_jsonl(args.run_dir / "prompts.jsonl", prompt_rows)
    results_path = args.run_dir / "results.jsonl"
    old_results = load_jsonl(results_path)
    successful: dict[tuple[str, str], dict[str, Any]] = {}
    latest: dict[tuple[str, str], dict[str, Any]] = {}
    for row in old_results:
        key = (row["id"], row["arm"])
        latest[key] = row
        if row.get("status") == "ok":
            successful[key] = row
    for task in tasks:
        key = (task["id"], task["arm"])
        old = latest.get(key)
        if old and old.get("prompt_sha256") != task["prompt_sha256"]:
            raise ValueError(f"cached result prompt mismatch for {key}")
    pending = [task for task in tasks if (task["id"], task["arm"]) not in successful]
    print(f"REPLAYED_QUESTIONS={len(question_rows)} MODEL_TASKS={len(tasks)} RESUME_SKIPS={len(tasks)-len(pending)}")
    if pending:
        api_key = load_api_key(args.settings)
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.concurrency) as pool:
            future_tasks = {
                pool.submit(call_model, task, endpoint=endpoint, model=args.model,
                           api_key=api_key, timeout=args.timeout): task
                for task in pending
            }
            completed_count = 0
            with results_path.open("a", encoding="utf-8") as output:
                for future in concurrent.futures.as_completed(future_tasks):
                    task = future_tasks[future]
                    try:
                        result = future.result()
                    except Exception as exc:
                        result = result_row(task, args.model, "runner_error", 0,
                                            [type(exc).__name__])
                    output.write(json.dumps(result, ensure_ascii=False, separators=(",", ":")) + "\n")
                    output.flush()
                    latest[(task["id"], task["arm"])] = result
                    if result.get("status") == "ok":
                        successful[(task["id"], task["arm"])] = result
                    completed_count += 1
                    if completed_count % 25 == 0 or completed_count == len(pending):
                        print(f"COMPLETED={completed_count}/{len(pending)} LAST_STATUS={result['status']}")
    final_results = dict(latest)
    final_results.update(successful)
    qa_by_id = build_qa_map(samples, selected_question_ids)
    summary = evaluate(tasks, final_results, qa_by_id, args.run_dir, arms)
    summary["run"] = {
        "dataset_sha256": manifest_data["dataset_sha256"],
        "selected_questions": len(question_rows), "model_tasks": len(tasks),
        "arms": arms, "model": args.model, "endpoint": endpoint,
    }
    write_json(args.run_dir / "summary.json", summary)
    write_jsonl(args.run_dir / "final-results.jsonl", [
        final_results[(task["id"], task["arm"])]
        for task in tasks if (task["id"], task["arm"]) in final_results
    ])
    print("SUMMARY", json.dumps(summary, ensure_ascii=False, separators=(",", ":")))
    print(f"REPORT_DIR={args.run_dir.resolve()}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
