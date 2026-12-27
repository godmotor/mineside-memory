import csv
import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "DevelopTools/rag"))
from ingest.resolve import VALUE_OBJECT_OVERRIDES, resolve_slot

ROOT = Path(__file__).resolve().parents[1]
MEMORY = ROOT / "APP/Mineside/Cells/Memory"
GENERATOR = ROOT / "APP/Tests/MemorySession/gen_memory_lexicon.py"


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def read_tsv(path):
    with path.open(encoding="utf-8", newline="") as stream:
        return list(csv.reader(stream, delimiter="\t"))


class MemorySlotExtensionTests(unittest.TestCase):
    def test_generator_emits_pinned_ordinary_preference_slots_without_changing_base(self):
        base_source = MEMORY / "slots_closed_set.tsv"
        profile_source = MEMORY / "profile_fields_v1.tsv"
        profile_manifest_source = MEMORY / "profile_fields_v1.manifest.json"
        with tempfile.TemporaryDirectory() as raw:
            out = Path(raw)
            proc = subprocess.run(
                [sys.executable, str(GENERATOR), str(out)],
                cwd=ROOT,
                text=True,
                capture_output=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

            generated_base = out / "slots_closed_set.tsv"
            self.assertEqual(generated_base.read_bytes(), base_source.read_bytes())
            base_rows = read_tsv(generated_base)
            self.assertEqual(len(base_rows), 34854)

            extension_path = out / "memory_slot_extensions.tsv"
            self.assertTrue(extension_path.is_file())
            extension_rows = read_tsv(extension_path)
            self.assertEqual(len(extension_rows), 355)
            self.assertTrue(all(len(row) == 3 and all(row) for row in extension_rows))
            by_id = {row[0]: row for row in extension_rows}
            self.assertEqual(len(by_id), 355)
            self.assertIn("like.fruit@base", by_id)
            self.assertIn("dislike.fruit@base", by_id)
            self.assertNotIn("like_most.fruit@base", by_id)
            self.assertNotIn("hate_most.fruit@base", by_id)

            profile_rows = read_tsv(profile_source)
            expected = [
                list(row)
                for row in sorted(
                    (row[0], row[1], row[2])
                    for row in profile_rows
                    if len(row) == 6 and row[3] in {"dislike", "like"} and row[5] == "base"
                )
            ]
            self.assertEqual(extension_rows, expected)
            self.assertTrue(all(row[2] != "事件" for row in extension_rows))

            manifest_path = out / "memory_slot_extensions.manifest.json"
            self.assertTrue(manifest_path.is_file())
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            self.assertEqual(manifest["format"], 1)
            self.assertEqual(manifest["kind"], "memory_slot_extensions")
            self.assertEqual(manifest["count"], 355)
            self.assertEqual(manifest["source_slot_count"], 34854)
            self.assertEqual(manifest["attributes"], ["dislike", "like"])
            self.assertEqual(manifest["source_slot_sha256"], sha256(generated_base))
            self.assertEqual(manifest["profile_catalog_sha256"], sha256(profile_source))
            self.assertEqual(
                manifest["profile_catalog_manifest_sha256"], sha256(profile_manifest_source)
            )
            self.assertEqual(manifest["output_sha256"], sha256(extension_path))

            values = read_tsv(out / "value_align.tsv")
            value_owner = dict(values)
            self.assertEqual(len(values), 5112)
            for value, oid in VALUE_OBJECT_OVERRIDES.items():
                self.assertEqual(value_owner[value], oid)
            self.assertEqual(value_owner["apples"], "fruit")
            self.assertEqual(value_owner["りんご"], "fruit")

    def test_checked_in_memory_resources_match_generator(self):
        with tempfile.TemporaryDirectory() as raw:
            out = Path(raw)
            proc = subprocess.run(
                [sys.executable, str(GENERATOR), str(out)],
                cwd=ROOT,
                text=True,
                capture_output=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            for name in (
                "slots_closed_set.tsv",
                "objects_taxonomy.tsv",
                "value_align.tsv",
                "memory_slot_extensions.tsv",
                "memory_slot_extensions.manifest.json",
            ):
                with self.subTest(resource=name):
                    self.assertEqual((MEMORY / name).read_bytes(), (out / name).read_bytes())

    def test_frozen_slot_rule_manifest_matches_all_pinned_files(self):
        manifest_path = ROOT / "DevelopTools/memory6-slot-rules.lock.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertEqual(manifest["kind"], "memory_slot_rules_freeze")
        self.assertEqual(len(manifest["files"]), 20)
        for item in manifest["files"]:
            path = ROOT / item["path"]
            with self.subTest(path=item["path"]):
                self.assertEqual(path.stat().st_size, item["bytes"])
                self.assertEqual(sha256(path), item["sha256"])

        rag_lock = json.loads((ROOT / "DevelopTools/rag-source-lock.json").read_text(encoding="utf-8"))
        self.assertEqual(rag_lock["source_git_head"], manifest["source_git_head"])
        for item in rag_lock["files"]:
            path = ROOT / "DevelopTools/rag" / item["path"]
            with self.subTest(rag_source=item["path"]):
                self.assertEqual(path.stat().st_size, item["bytes"])
                self.assertEqual(sha256(path), item["sha256"])

    def test_python_resolver_preserves_four_preference_polarities(self):
        expected = {
            "我喜欢吃苹果": "like.fruit@base",
            "我爱吃苹果": "like.fruit@base",
            "我偏好吃苹果": "like.fruit@base",
            "我最喜欢吃苹果": "like_most.fruit@base",
            "我最爱吃苹果": "like_most.fruit@base",
            "我不喜欢吃苹果": "dislike.fruit@base",
            "我不太喜欢苹果": "dislike.fruit@base",
            "我不太爱吃苹果": "dislike.fruit@base",
            "我不爱吃苹果": "dislike.fruit@base",
            "我讨厌苦瓜": "dislike.vegetable@base",
            "我受不了苦瓜": "dislike.vegetable@base",
            "我小时候喜欢看书": "childhood.book@base",
            "我小时候最喜欢看书": "like_most.book@childhood_q",
            "我小时候最爱读书": "like_most.book@childhood_q",
            "我喜爱吃苹果": "like.fruit@base",
            "我厌恶苦瓜": "dislike.vegetable@base",
            "我喜欢喝啤酒": "like.liquor@base",
            "我喜欢听古典音乐": "like.genre@base",
            "我最喜欢的音乐是古典音乐": "like_most.genre@base",
            "我喜欢所有舞蹈": "like.hobby@base",
            "我喜欢打篮球": "like.sport@base",
            "我最讨厌苦瓜": "hate_most.vegetable@base",
            "我最不喜欢苹果": "hate_most.fruit@base",
            "我最受不了苦瓜": "hate_most.vegetable@base",
            "I like apples.": "like.fruit@base",
            "私はりんごが好きです。": "like.fruit@base",
        }
        for text, sid in expected.items():
            with self.subTest(text=text):
                self.assertEqual(resolve_slot(text).sid, sid)
        self.assertIsNone(resolve_slot("我不吃苦瓜").sid)
        self.assertIsNone(resolve_slot("我不是不喜欢苹果").sid)
        for text in ("我热爱游戏", "我偏爱剧情片和浪漫喜剧", "这是我家人的照片",
                     "上周末在咖啡馆的美好时光干杯",
                     "爱尔兰音乐", "我喜欢舞蹈工作室。",
                     "乔恩最喜欢的舞蹈风格是什么？", "吉娜最喜欢的舞蹈回忆是什么？",
                     "约翰喜欢什么类型的音乐？", "乔琳提到瑜伽练习时喜欢听哪些音乐人？"):
            with self.subTest(guarded=text):
                self.assertIsNone(resolve_slot(text).sid)

    def test_preference_extraction_routes_ordinary_and_superlative_relations_separately(self):
        with tempfile.TemporaryDirectory() as raw:
            work = Path(raw)
            resources = work / "resources"
            resources.mkdir()
            proc = subprocess.run(
                [sys.executable, str(GENERATOR), str(resources)],
                cwd=ROOT,
                text=True,
                capture_output=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

            context_source = (MEMORY / "MemoryContext.swift").read_text(encoding="utf-8")
            start = context_source.index("final class MemoryTaxonomy {")
            end = context_source.index("// MARK: - 记忆层策略", start)
            taxonomy_source = work / "MemoryTaxonomyUnderTest.swift"
            taxonomy_source.write_text(
                "import Foundation\nimport CryptoKit\n\n" + context_source[start:end].rstrip() + "\n",
                encoding="utf-8",
            )

            executable = work / "slot-rules"
            compile_proc = subprocess.run(
                [
                    "xcrun", "swiftc", "-module-cache-path", str(work / "module-cache"),
                    "-o", str(executable),
                    str(MEMORY / "FactExtractor.swift"),
                    str(taxonomy_source),
                    str(ROOT / "APP/Tests/MemorySession/SlotRulesHarness.swift"),
                ],
                cwd=ROOT,
                text=True,
                capture_output=True,
                check=False,
            )
            self.assertEqual(
                compile_proc.returncode, 0, compile_proc.stdout + compile_proc.stderr
            )
            run_proc = subprocess.run(
                [str(executable), str(resources)],
                cwd=ROOT,
                text=True,
                capture_output=True,
                check=False,
            )
            self.assertEqual(run_proc.returncode, 0, run_proc.stdout + run_proc.stderr)
            self.assertEqual(run_proc.stdout.strip(), "SLOT_RULES_PASS checks=88 preference_cases=16")


if __name__ == "__main__":
    unittest.main()
