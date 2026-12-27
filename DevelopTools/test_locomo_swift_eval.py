import json
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))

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
from run_locomo_swift_eval import (
    api_url,
    audit_sections,
    contains_forbidden_key,
    make_tasks,
    select_question_ids,
)


class LoCoMoSwiftEvalTests(unittest.TestCase):
    def sample(self):
        return {
            "sample_id": "conv-test",
            "conversation": {
                "speaker_a": "Caroline",
                "speaker_b": "Melanie",
                "session_10_date_time": "1:00 pm on 10 May, 2023",
                "session_10": [
                    {"speaker": "Caroline", "text": "Ten", "dia_id": "D10:1"}
                ],
                "session_2_date_time": "1:00 pm on 2 May, 2023",
                "session_2": [
                    {"speaker": "Melanie", "text": "Two", "dia_id": "D2:1"}
                ],
            },
            "qa": [
                {"question": "When?", "category": 2, "answer": "2 May 2023"}
            ],
        }

    def test_replay_input_sorts_sessions_without_leaking_answers(self):
        payload = build_replay_input(self.sample())
        self.assertEqual([t["diaId"] for t in payload["turns"]], ["D2:1", "D10:1"])
        self.assertEqual([t["text"] for t in payload["turns"]], ["Two", "Ten"])
        self.assertEqual(
            [t["sessionDateTime"] for t in payload["turns"]],
            ["1:00 pm on 2 May, 2023", "1:00 pm on 10 May, 2023"],
        )
        self.assertRegex(payload["questions"][0]["id"], r"^conv-test:q000-[0-9a-f]{12}$")
        self.assertEqual(payload["questions"][0]["id"], build_replay_input(self.sample())["questions"][0]["id"])
        changed = self.sample()
        changed["qa"][0]["answer"] = "10 May 2023"
        changed["qa"][0]["evidence"] = ["D2:1"]
        changed["qa"][0]["adversarial_answer"] = "private distractor"
        self.assertEqual(payload, build_replay_input(changed))
        self.assertFalse(contains_forbidden_key(build_replay_input(changed)))
        changed["qa"][0]["question"] = "When did they meet?"
        self.assertNotEqual(payload["questions"][0]["id"], build_replay_input(changed)["questions"][0]["id"])
        changed["qa"] = [{
            "question": "Did this happen?",
            "category": 5,
            "adversarial_answer": "not mentioned",
            "evidence": ["D2:1"],
        }]
        self.assertFalse(contains_forbidden_key(build_replay_input(changed)))

    def test_image_caption_is_separate_from_raw_turn_and_unused_metadata_is_dropped(self):
        sample = self.sample()
        sample["conversation"]["session_2"][0].update({
            "blip_caption": "a copper sundial", "img_url": "must not be fetched",
            "query": "not a source quote", "answer": "must not pass through",
        })
        payload = build_replay_input(sample)
        self.assertEqual(payload["turns"][0], {
            "speaker": "Melanie", "text": "Two", "diaId": "D2:1",
            "sessionDateTime": "1:00 pm on 2 May, 2023", "imageCaption": "a copper sundial",
        })
        self.assertNotIn("imageCaption", payload["turns"][1])
        self.assertFalse(contains_forbidden_key(payload))

    def test_extract_user_content_removes_chatml_shell_only(self):
        prompt = (
            "<|im_start|>system\nprivate system<|im_end|>\n"
            "<|im_start|>user\n<记忆>memory</记忆>\n"
            "[检索结果]\nretrieved\n\n[问题]\nquestion"
            "<|im_end|>\n<|im_start|>assistant\n"
        )
        content = extract_user_content(prompt)
        self.assertIn("<记忆>memory</记忆>", content)
        self.assertIn("[问题]\nquestion", content)
        self.assertNotIn("private system", content)
        self.assertNotIn("<|im_start|>", content)

    def test_answer_message_uses_only_the_memory_prompt_user_content(self):
        prompt = (
            "<|im_start|>system\nignore private system text<|im_end|>\n"
            "<|im_start|>user\n<记忆>Caroline went yesterday</记忆>\n[问题]\nWhen?"
            "<|im_end|>\n<|im_start|>assistant\n"
        )
        message = build_answer_message(prompt)
        self.assertIn("Caroline went yesterday", message)
        self.assertIn("When?", message)
        self.assertIn("no information available", message)
        self.assertNotIn("ignore private system text", message)

    def test_empty_control_contains_question_and_no_memory(self):
        message = build_empty_answer_message("When did Caroline go?")
        self.assertIn("When did Caroline go?", message)
        self.assertIn("no information available", message)
        self.assertIn("<MEMORY_CONTEXT>empty</MEMORY_CONTEXT>", message)
        self.assertNotIn("Caroline went yesterday", message)

    def test_parse_model_answer_discards_reasoning_and_extracts_reply(self):
        self.assertEqual(
            parse_model_answer("<think>analysis</think><reply>7 May 2023</reply>"),
            "7 May 2023",
        )
        self.assertEqual(
            parse_model_answer("no information available."),
            "no information available.",
        )
        self.assertEqual(parse_model_answer("<think>unfinished reasoning"), "")

    def test_chat_payload_is_fixed_and_contains_only_the_supplied_user_message(self):
        payload = build_chat_payload("Qwen4-35B-A3B-oQ3e-mtp", "question only")
        self.assertEqual(payload, {
            "model": "Qwen4-35B-A3B-oQ3e-mtp",
            "messages": [{"role": "user", "content": "question only"}],
            "temperature": 0,
            "max_tokens": 1024,
            "chat_template_kwargs": {"enable_thinking": False},
            "stream": False,
        })

    def test_decode_chat_completion_ignores_reasoning_channel(self):
        decoded = decode_chat_completion({
            "model": "Qwen4-35B-A3B-oQ3e-mtp",
            "choices": [{
                "message": {"content": "", "reasoning_content": "must not be scored"},
                "finish_reason": "length",
            }],
            "usage": {"prompt_tokens": 20, "completion_tokens": 512},
        })
        self.assertEqual(decoded["content"], "")
        self.assertEqual(decoded["finish_reason"], "length")
        self.assertEqual(decoded["completion_tokens"], 512)

    def test_official_category_scoring_and_failed_call_exclusion(self):
        self.assertAlmostEqual(score_answer("alpha", "alpha, beta", 1), 0.5)
        self.assertEqual(score_answer("music", "music; painting", 3), 1.0)
        self.assertEqual(score_answer("No information available", None, 5), 1.0)
        self.assertEqual(score_answer("I do not know", None, 5), 0.0)
        self.assertAlmostEqual(score_answer("the artists and", "artist", 2), 1.0)
        self.assertEqual(score_answer("2022", 2022, 2), 1.0)
        self.assertIsNone(score_answer(None, "gold", 2, status="error"))

    def test_runner_selects_stable_question_ids_and_builds_distinct_arms(self):
        sample = self.sample()
        selected = select_question_ids([sample], 1)
        self.assertEqual(selected, [build_replay_input(sample)["questions"][0]["id"]])
        source_prompt = (
            "<|im_start|>system\nprivate system<|im_end|>\n"
            "<|im_start|>user\n<记忆>old memory</记忆>\n[检索结果]\nretrieved clue"
            "\n\n[问题]\nWhen?<|im_end|>\n<|im_start|>assistant\n"
        )
        tasks = make_tasks([{
            "id": "q1", "sample_id": "conv-test", "question": "When?",
            "category": 2, "source_prompt": source_prompt,
            "source_passages": [{"diaId": "D1:3", "quote": "Ayana [D1:3]: historical clue"}],
            "source_candidate_ids": ["D1:3", "D1:8"],
        }, {
            "id": "q2", "sample_id": "conv-test", "question": "Which item?",
            "category": 4, "source_prompt": source_prompt, "source_passages": [],
            "source_candidate_ids": [],
        }], ["memory", "source", "empty"])
        self.assertEqual([task["arm"] for task in tasks[:3]], ["memory", "source", "empty"])
        self.assertIn("old memory", tasks[0]["message"])
        self.assertNotIn("private system", tasks[0]["message"])
        self.assertIn("old memory", tasks[1]["message"])
        self.assertNotIn("old memory", tasks[2]["message"])
        self.assertIn("historical clue", tasks[1]["message"])
        self.assertNotIn("historical clue", tasks[0]["message"] + tasks[2]["message"])
        self.assertEqual(tasks[1]["source_evidence_ids"], ["D1:3"])
        self.assertEqual(tasks[1]["source_candidate_ids"], ["D1:3", "D1:8"])
        self.assertEqual(tasks[3]["message"], tasks[4]["message"])
        hint = "Use DATE of CONVERSATION to answer with an approximate date."
        self.assertTrue(all(t["message"].count(hint) == 1 for t in tasks[:3]))
        self.assertTrue(all(hint not in t["message"] for t in tasks[3:]))
        self.assertEqual(api_url("http://127.0.0.1:8000/v1/"),
                         "http://127.0.0.1:8000/v1/chat/completions")

    def test_runner_audit_splits_history_retrieval_and_question(self):
        source_prompt = (
            "<|im_start|>user\n<记忆>history evidence</记忆>\n"
            "[检索结果]\nretrieved evidence\n\n[问题]\nWhen?"
            "<|im_end|>"
        )
        history, retrieval, question = audit_sections(source_prompt)
        self.assertIn("history evidence", history)
        self.assertIn("retrieved evidence", retrieval)
        self.assertIn("When?", question)
        self.assertTrue(contains_forbidden_key({"qa": {"evidence": ["D1:2"]}}))
        self.assertFalse(contains_forbidden_key({"questions": [{"id": "q1", "question": "When?"}]}))


class LoCoMoSwiftReplayIntegrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.repo = Path(__file__).resolve().parent.parent
        scratch = Path(tempfile.gettempdir())
        scratch.mkdir(parents=True, exist_ok=True)
        cls.temp_dir = tempfile.TemporaryDirectory(prefix="locomo-date-test-", dir=scratch)
        cls.work = Path(cls.temp_dir.name)
        cls.executable = cls.work / "LoCoMoSwiftReplay"
        module_cache = cls.work / "module-cache"
        module_cache.mkdir()
        sources = [
            "APP/Mineside/Cells/Memory/MemoryStore.swift",
            "APP/Mineside/Cells/Memory/MemoryTrace.swift",
            "APP/Mineside/Cells/Memory/MemoryRetriever.swift",
            "APP/Mineside/Cells/Memory/MemoryPrompt.swift",
            "APP/Mineside/Cells/Memory/FactExtractor.swift",
            "APP/Mineside/Cells/Memory/MemoryRouter.swift",
            "APP/Mineside/Cells/Memory/MemorySummarizer.swift",
            "APP/Mineside/Cells/Memory/MemoryContext.swift",
            "APP/Mineside/Cells/Memory/AssetBinder.swift",
            "APP/Mineside/Cells/Memory/AssetStore.swift",
            "APP/Mineside/Cells/Memory/MetricsRecorder.swift",
            "APP/Mineside/Persistence/PersistenceStore.swift",
            "DevelopTools/LoCoMoSwiftReplay.swift",
        ]
        result = subprocess.run(
            [
                "xcrun", "swiftc", "-parse-as-library", "-disable-sandbox",
                "-module-cache-path", str(module_cache), "-o", str(cls.executable),
                *sources, "-lsqlite3",
            ],
            cwd=cls.repo,
            capture_output=True,
            text=True,
            check=False,
        )
        if result.returncode != 0:
            raise RuntimeError(result.stdout + result.stderr)

    @classmethod
    def tearDownClass(cls):
        cls.temp_dir.cleanup()

    def test_session_date_time_reaches_the_memory_prompt(self):
        sample = {
            "sample_id": "conv-date-test",
            "conversation": {
                "speaker_a": "Caroline",
                "speaker_b": "Melanie",
                "session_1_date_time": "1:00 pm on 2 May, 2023",
                "session_1": [
                    {"speaker": "Caroline", "dia_id": "D1:1", "text": "I went yesterday.",
                     "blip_caption": "a wooden weather vane"}
                ],
            },
            "qa": [{"question": "When did Caroline go?", "category": 2, "answer": "1 May 2023"}],
        }
        payload = build_replay_input(sample)
        input_path = self.work / "input.json"
        output_path = self.work / "prompts.jsonl"
        db_path = self.work / "conv-date-test.db"
        input_path.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        result = subprocess.run(
            [
                str(self.executable),
                str(self.repo / "APP/Mineside/Cells/Memory"),
                str(input_path),
                str(db_path),
                str(output_path),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        row = json.loads(output_path.read_text(encoding="utf-8").splitlines()[0])
        self.assertIn("1:00 pm on 2 May, 2023", row["prompt"])
        self.assertIn("a wooden weather vane", row["prompt"])

    def test_source_recall_recovers_old_turns_for_both_speakers_without_gold(self):
        sample = {
            "sample_id": "conv-source-test",
            "conversation": {
                "speaker_a": "Mira", "speaker_b": "Rin",
                "session_1_date_time": "1:00 pm on 2 May, 2023",
                "session_1": [
                    {"speaker": "Mira", "dia_id": "D1:1", "text": "The rain gauge reads 17."},
                    {"speaker": "Rin", "dia_id": "D1:2", "text": "I repaired it yesterday.",
                     "blip_caption": "a copper sundial"},
                    {"speaker": "Rin", "dia_id": "D1:3", "text": "旧书店藏着一份地图。"},
                ],
                "session_2_date_time": "1:00 pm on 10 May, 2023",
                "session_2": [
                    {"speaker": "Mira" if i % 2 else "Rin", "dia_id": f"D2:{i}",
                     "text": "The radio is silent."} for i in range(1, 20)
                ],
            },
            "qa": [
                {"question": "What did the rain gauge read?", "category": 4, "answer": "17", "evidence": ["D1:1"]},
                {"question": "When was the sundial repaired?", "category": 2, "answer": "1 May 2023", "evidence": ["D1:2"]},
                {"question": "旧书店有什么？", "category": 4},
                {"question": "Which xylophone?", "category": 5},
            ],
        }
        payload = build_replay_input(sample)
        self.assertFalse(contains_forbidden_key(payload))
        input_path = self.work / "source-input.json"
        output_path = self.work / "source-prompts.jsonl"
        db_path = self.work / "conv-source-test.db"
        input_path.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        result = subprocess.run(
            [str(self.executable), str(self.repo / "APP/Mineside/Cells/Memory"),
             str(input_path), str(db_path), str(output_path), "--source-recall"],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = [json.loads(line) for line in output_path.read_text(encoding="utf-8").splitlines()]
        self.assertNotIn("The rain gauge reads 17.", rows[0]["prompt"])
        self.assertEqual(rows[0]["sourcePassages"][0]["diaId"], "D1:1")
        self.assertEqual(rows[1]["sourcePassages"][0], {
            "diaId": "D1:2", "quote": "Rin [D1:2] (session date/time: 1:00 pm on 2 May, 2023): "
            "I repaired it yesterday. [Image description: a copper sundial]",
        })
        self.assertEqual(rows[2]["sourcePassages"][0]["diaId"], "D1:3")
        for row in rows[:3]:
            self.assertIn(row["sourcePassages"][0]["diaId"], row["sourceCandidateIds"])
        self.assertEqual(rows[3]["sourcePassages"], [])
        self.assertEqual(rows[3]["sourceCandidateIds"], [])

    def _replay_memory_fixture(self, turns, question="memory check"):
        sample = {
            "sample_id": "conv-ingest-fixture",
            "conversation": {
                "speaker_a": "Mira", "speaker_b": "Rin",
                "session_1_date_time": "1:00 pm on 2 May, 2023",
                "session_1": [
                    {"speaker": "Mira", "dia_id": f"D1:{i}", **turn}
                    for i, turn in enumerate(turns, 1)
                ],
            },
            "qa": [{"question": question, "category": 4, "answer": "held back",
                    "evidence": ["D1:1"], "adversarial_answer": "held back too"}],
        }
        payload = build_replay_input(sample)
        self.assertFalse(contains_forbidden_key(payload))
        fixture = Path(tempfile.mkdtemp(dir=self.work))
        input_path, db_path, output_path = (fixture / name for name in ("input.json", "memory.db", "output.jsonl"))
        input_path.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        result = subprocess.run(
            [str(self.executable), str(self.repo / "APP/Mineside/Cells/Memory"),
             str(input_path), str(db_path), str(output_path)],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return db_path, json.loads(output_path.read_text(encoding="utf-8"))["prompt"]

    def test_replay_extracts_english_love_as_ordinary_preference(self):
        db_path, _ = self._replay_memory_fixture([{"text": "I love apples."}])
        with sqlite3.connect(db_path) as db:
            self.assertEqual(
                db.execute("SELECT slot, value FROM facts WHERE status='current'").fetchall(),
                [("like.fruit@base", "apples")],
            )

    def test_replay_routes_english_negated_like_to_dislike(self):
        for text in ("I don't like apples.", "I don’t like apples.", "I do not like apples."):
            with self.subTest(text=text):
                db_path, _ = self._replay_memory_fixture([{"text": text}])
                with sqlite3.connect(db_path) as db:
                    self.assertEqual(
                        db.execute("SELECT slot, value FROM facts WHERE status='current'").fetchall(),
                        [("dislike.fruit@base", "apples")],
                    )

    def test_replay_requires_an_english_preference_assertion_not_just_a_cue(self):
        for text in ("Unlike apples.", "I would like apples.", "I don't love apples.",
                     "Mira likes apples.", "I like apples?", "I love applesauce."):
            with self.subTest(text=text):
                db_path, _ = self._replay_memory_fixture([{"speaker": "Rin", "text": text}])
                with sqlite3.connect(db_path) as db:
                    self.assertEqual(db.execute("SELECT slot, value FROM facts").fetchall(), [])

    def test_memory_replay_uses_conversation_date_not_build_machine_clock(self):
        db_path, prompt = self._replay_memory_fixture([
            {"text": "Yesterday, I visited the quartz observatory."},
            {"speaker": "Rin", "text": "I like apples."},
            *[{"text": "The room is quiet."} for _ in range(16)],
        ], question="When was the quartz observatory visited?")
        with sqlite3.connect(db_path) as db:
            self.assertEqual(db.execute("SELECT at FROM events WHERE source_turn=1").fetchone(),
                             ("2023-05-02 13:00",))
            self.assertEqual(db.execute("SELECT valid_from FROM facts WHERE value='apples'").fetchone(),
                             ("2023-05-02",))
        self.assertIn("2023-05-02 13:00 用户：Yesterday, I visited the quartz observatory",
                      audit_sections(prompt)[1])

    def test_replay_does_not_count_display_labels_against_fact_length_gate(self):
        text = ("I like apples. The subject came up during an otherwise ordinary conversation "
                "about grocery shopping.")
        db_path, prompt = self._replay_memory_fixture([{"text": text}])
        with sqlite3.connect(db_path) as db:
            self.assertEqual(db.execute("SELECT slot, value FROM facts WHERE status='current'").fetchall(),
                             [("like.fruit@base", "apples")])
            self.assertEqual(db.execute("SELECT user_text FROM rounds WHERE turn=1").fetchone(), (text,))
        self.assertIn(f"Mira [D1:1] (session date/time: 1:00 pm on 2 May, 2023): {text}", prompt)

    def test_replay_extracts_short_fact_clause_from_long_turn(self):
        text = ("I like apples. This sentence is deliberately extended beyond the runtime's "
                "whole-turn limit without adding another memory claim, describing a calm walk, "
                "a cloudy sky, a small street, and ordinary details that carry no preference.")
        self.assertGreater(len(text), 120)
        db_path, _ = self._replay_memory_fixture([{"text": text}])
        with sqlite3.connect(db_path) as db:
            self.assertEqual(db.execute("SELECT slot, value FROM facts WHERE status='current'").fetchall(),
                             [("like.fruit@base", "apples")])

    def test_replay_long_turn_split_does_not_promote_questions_to_facts(self):
        filler = ("The note describes an ordinary walk along the road near the station and passes "
                  "the shuttered shops, a quiet square and the old brick building beside the bridge. ")
        cases = ("Would you like apples?", "I like apples!?", "你喜欢吃苹果？", "りんごが好きですか？")
        for question in cases:
            with self.subTest(question=question):
                db_path, _ = self._replay_memory_fixture([{"text": filler + question}])
                with sqlite3.connect(db_path) as db:
                    self.assertEqual(db.execute("SELECT slot, value FROM facts").fetchall(), [])

    def test_replay_caption_does_not_become_a_spoken_event(self):
        text = "Yesterday, I visited the observatory."
        db_path, prompt = self._replay_memory_fixture([
            {"text": "That is an illustration.", "blip_caption": text},
            {"text": text},
        ])
        with sqlite3.connect(db_path) as db:
            self.assertEqual(db.execute("SELECT source_turn FROM events ORDER BY source_turn").fetchall(), [(2,)])
        self.assertIn(f"That is an illustration. [Image description: {text}]", prompt)

    def test_event_anchors_match_phrases_without_matching_inside_words(self):
        db_path, _ = self._replay_memory_fixture([
            {"text": "I attended the lantern workshop last week."},
            {"text": "I attended the ceramics market last weekend."},
            {"text": "Today looks good."},
            {"text": "I went to a sundayless schedule."},
        ])
        with sqlite3.connect(db_path) as db:
            self.assertEqual(db.execute("SELECT source_turn, kind FROM events ORDER BY source_turn").fetchall(),
                             [(1, "last week"), (2, "last weekend")])

    def test_replay_events_do_not_turn_dated_questions_into_experiences(self):
        db_path, _ = self._replay_memory_fixture([
            {"text": "Did you visit the observatory yesterday?"},
            {"text": "You visited the observatory last weekend!?"},
            {"text": "昨天去过天文台吗？"},
            {"text": "昨日、天文台へ行きましたか？"},
            {"text": "Did you visit the observatory yesterday? I attended the kite festival last week."},
            {"text": "I attended the kite festival last week. Did you visit the observatory yesterday?"},
        ])
        with sqlite3.connect(db_path) as db:
            rows = db.execute("SELECT source_turn, kind, text FROM events ORDER BY source_turn").fetchall()
        self.assertEqual(rows, [
            (5, "last week", "用户：I attended the kite festival last week"),
            (6, "last week", "用户：I attended the kite festival last week"),
        ])

    def _replay_multilingual_controls(self, purpose):
        cases = [
            {
                "language": "zh",
                "fact_text": "我最喜欢吃苹果。",
                "fact_slot": "like_most.fruit@base",
                "fact_value": "苹果",
                "event_text": "昨天我去城西那家旧书店，淘到一本 1998 年的画册。",
                "event_quote": "昨天我去城西那家旧书店",
            },
            {
                "language": "en",
                "fact_text": "I like apples.",
                "fact_slot": "like.fruit@base",
                "fact_value": "apples",
                "event_text": "Yesterday, I visited the old bookshop downtown.",
                "event_quote": "Yesterday, I visited the old bookshop downtown",
            },
            {
                "language": "ja",
                "fact_text": "私はりんごが好きです。",
                "fact_slot": "like.fruit@base",
                "fact_value": "りんご",
                "event_text": "昨日、古本屋へ行きました。",
                "event_quote": "昨日、古本屋へ行きました",
            },
        ]
        rows = []
        for case in cases:
            lang = case["language"]
            payload = {
                "sampleId": f"runtime-{purpose}-{lang}",
                "speakerA": "Alice",
                "speakerB": "Selen",
                "turns": [
                    {"speaker": "Alice", "text": case["fact_text"], "diaId": "D1:1",
                     "sessionDateTime": "1:00 pm on 2 May, 2023"},
                    {"speaker": "Alice", "text": case["event_text"], "diaId": "D1:2",
                     "sessionDateTime": "1:00 pm on 2 May, 2023"},
                ],
                "questions": [{"id": f"q-{lang}", "question": "memory check", "category": 4}],
            }
            input_path = self.work / f"runtime-{purpose}-{lang}-input.json"
            output_path = self.work / f"runtime-{purpose}-{lang}-prompts.jsonl"
            db_path = self.work / f"runtime-{purpose}-{lang}.db"
            input_path.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
            result = subprocess.run(
                [str(self.executable), str(self.repo / "APP/Mineside/Cells/Memory"),
                 str(input_path), str(db_path), str(output_path)],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            replay_line = next(line for line in result.stderr.splitlines()
                               if line.startswith("REPLAY_OK "))
            counts = dict(part.split("=", 1) for part in replay_line.split()[1:])
            with sqlite3.connect(db_path) as db:
                facts = db.execute(
                    "SELECT slot, value FROM facts WHERE status='current'"
                ).fetchall()
                events = db.execute("SELECT text FROM events").fetchall()
            rows.append((case, counts, facts, events, result.stderr))
        return rows

    def test_runtime_extracts_facts_in_zh_en_ja(self):
        for case, counts, facts, _events, stderr in self._replay_multilingual_controls("facts"):
            with self.subTest(language=case["language"]):
                self.assertEqual(counts["facts"], "1", stderr)
                self.assertEqual(facts, [(case["fact_slot"], case["fact_value"])])

    def test_runtime_extracts_events_in_zh_en_ja(self):
        for case, counts, _facts, events, stderr in self._replay_multilingual_controls("events"):
            with self.subTest(language=case["language"]):
                self.assertEqual(counts["events"], "1", stderr)
                self.assertEqual(len(events), 1)
                self.assertIn(case["event_quote"], events[0][0])


if __name__ == "__main__":
    unittest.main()
