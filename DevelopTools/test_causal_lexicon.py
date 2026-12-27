import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MEMORY = ROOT / "APP/Mineside/Cells/Memory"
GENERATOR = ROOT / "DevelopTools/causal_lexicon.py"
RESOURCE = MEMORY / "causal_lexicon.tsv"


def load_rows():
    sys.path.insert(0, str(ROOT / "DevelopTools"))
    import causal_lexicon
    return causal_lexicon.causal_relations()


class CausalLexiconTests(unittest.TestCase):
    def test_relations_include_read_book_and_common_action_objects(self):
        rows = load_rows()
        by_pair = {(source, target): (relation, weight) for source, target, relation, weight in rows}
        self.assertEqual(by_pair[("读", "书")], ("verb_object", 1.0))
        for pair in [("吃", "饭"), ("喝", "水"), ("看", "电影"), ("听", "歌"),
                     ("写", "字"), ("洗", "澡"), ("睡", "觉"), ("上", "班"),
                     ("回", "家"), ("养", "宠物"), ("借", "书")]:
            self.assertIn(pair, by_pair)
        self.assertGreaterEqual(len(rows), 200)
        self.assertTrue(all(relation in {"verb_object", "verb_object_compound", "object_verb",
                                         "semantic_related"}
                            for _, _, relation, _ in rows))
        self.assertEqual(by_pair[("书", "读")], ("object_verb", 1.0))

    def test_semantic_groups_link_stress_relief_and_treatment(self):
        rows = load_rows()
        semantic = {frozenset((source, target)): weight
                    for source, target, relation, weight in rows
                    if relation == "semantic_related"}
        self.assertEqual(semantic[frozenset(("压力", "治愈"))], 1.0)
        self.assertEqual(semantic[frozenset(("压力", "减压"))], 1.0)
        self.assertEqual(semantic[frozenset(("治疗", "疗愈"))], 1.0)
        self.assertEqual(semantic[frozenset(("压力", "心理健康"))], 1.0)
        self.assertEqual(semantic[frozenset(("心理咨询", "辅导"))], 0.9)
        self.assertEqual(semantic[frozenset(("生病", "医院"))], 0.85)
        self.assertEqual(semantic[frozenset(("年龄", "岁"))], 0.85)
        self.assertEqual(semantic[frozenset(("符号", "象征"))], 0.85)
        self.assertEqual(semantic[frozenset(("提到", "说过"))], 0.85)
        self.assertEqual(semantic[frozenset(("丈夫", "妻子"))], 0.85)
        self.assertEqual(semantic[frozenset(("书", "阅读"))], 0.9)
        self.assertEqual(semantic[frozenset(("游戏", "玩"))], 0.9)
        self.assertEqual(semantic[frozenset(("电影", "影院"))], 0.9)
        by_pair = {(source, target): (relation, weight) for source, target, relation, weight in rows}
        self.assertEqual(by_pair[("书", "阅读")], ("semantic_related", 0.9))
        self.assertEqual(by_pair[("阅读", "书")], ("verb_object", 0.8))

    def test_relations_are_well_formed_and_sorted(self):
        rows = load_rows()
        pairs = [(source, target) for source, target, _, _ in rows]
        self.assertEqual(len(pairs), len(set(pairs)), "duplicate source-target pairs")
        reverse = {(source, target, relation) for source, target, relation, _ in rows
                   if relation == "object_verb"}
        self.assertTrue(reverse, "explicit reverse cue relations are present")
        self.assertTrue(all(0.0 < weight <= 1.0 for _, _, _, weight in rows))
        self.assertTrue(all(source and target and relation for source, target, relation, _ in rows))
        self.assertFalse(any(ch.isspace() for row in rows for word in row[:2] for ch in word))
        self.assertEqual(rows, sorted(rows, key=lambda row: (-round(row[3] * 1000), row[0], row[2], row[1])))

    def test_checked_in_resource_matches_generator(self):
        self.assertTrue(RESOURCE.is_file(), RESOURCE)
        with tempfile.TemporaryDirectory() as raw:
            out = Path(raw)
            proc = subprocess.run(
                [sys.executable, "-I", str(GENERATOR), str(out)],
                cwd=ROOT, text=True, capture_output=True, check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            generated = (out / "causal_lexicon.tsv").read_bytes()
            self.assertEqual(generated, RESOURCE.read_bytes())
            lines = generated.decode("utf-8").splitlines()
            self.assertEqual(len(lines), len(load_rows()))
            self.assertIn("读\t书\tverb_object\t1.0", lines)
            self.assertTrue(all(len(line.split("\t")) == 4 for line in lines))


if __name__ == "__main__":
    unittest.main()
