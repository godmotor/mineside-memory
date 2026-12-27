import json
import unittest
from pathlib import Path

from word_network_pilot import (
    build_network,
    classify_pos,
    parse_seed_tsv,
)


class FakeRelationTeacher:
    def classify_pairs(self, pairs, language):
        out = []
        for pair in pairs:
            relation = "synonym" if set(pair["words"]) == {"走", "行走"} else "near_synonym"
            out.append({"pair_id": pair["pair_id"], "relation": relation})
        return out


class WordNetworkPilotTests(unittest.TestCase):
    def test_pos_is_collapsed_to_one_memory_class(self):
        self.assertEqual(classify_pos("名词"), "noun")
        self.assertEqual(classify_pos("动词"), "verb")
        self.assertEqual(classify_pos("副词"), "condition")
        self.assertEqual(classify_pos("形容词"), "condition")
        self.assertEqual(classify_pos("助动词"), "condition")

    def test_seed_parsing_and_weighted_edges(self):
        rows = parse_seed_tsv(
            """node_id\tnode_kind\tlanguage\tlemma\twordform\treading\tpos\tsense_id\tsense_gloss\tsource_gloss_en\tparent_id\trelation_kind\tdepth\tidf_term\tidf_status\tidf_N\tidf_df\tidf_value\tidf_corpus_id\tsource_url\tsource_license\tcuration_note
zh:lex:zou3-v-walk\t词项\tzh\t走\t走\tzou3\t动词\twalk\t行走\tto walk\tzh:category:motion\tbelongs_to_curated\t3\t\t\t\t\t\t\tfixture\tMIT\t
zh:lex:xing2zou3-v-walk\t词项\tzh\t行走\t行走\txing2 zou3\t动词\twalk\t行走\tto walk\tzh:category:motion\tbelongs_to_curated\t3\t\t\t\t\t\t\tfixture\tMIT\t
zh:lex:kuai4le4-adj-happy\t词项\tzh\t快乐\t快乐\tkuai4 le4\t形容词\thappy\tjoyful\tzh:category:emotion\tbelongs_to_curated\t3\t\t\t\t\t\t\tfixture\tMIT\t
zh:lex:xian4zai4-adv-now\t词项\tzh\t现在\t现在\txian4 zai4\t副词\tnow\tcurrently\tzh:category:time\tbelongs_to_curated\t3\t\t\t\t\t\t\tfixture\tMIT\t
""".splitlines()
        )
        network = build_network(rows, relation_teacher=FakeRelationTeacher())
        self.assertEqual(network["lexical_node_count"], 4)
        lexical_nodes = [n for n in network["nodes"] if n["node_kind"] == "word"]
        self.assertEqual(len(lexical_nodes), 4)
        self.assertEqual({n["class"] for n in lexical_nodes}, {"verb", "condition"})
        edges = {(e["source"], e["target"]): e for e in network["edges"]}
        self.assertTrue(any(e["relation"] == "hypernym" and e["weight"] == 0.8 for e in edges.values()))
        self.assertTrue(any(e["relation"] == "synonym" and e["weight"] == 1.0 for e in edges.values()))
        self.assertTrue(any(e["relation"] == "near_synonym" and e["weight"] == 0.8 for e in edges.values()))
        self.assertTrue(all(e["source"] != e["target"] for e in edges.values()))

    def test_output_is_json_serializable(self):
        fixture = Path(__file__).with_name("word_network_fixture.tsv")
        fixture.write_text(
            "node_id\tnode_kind\tlanguage\tlemma\twordform\treading\tpos\tsense_id\tsense_gloss\tsource_gloss_en\tparent_id\trelation_kind\tdepth\tidf_term\tidf_status\tidf_N\tidf_df\tidf_value\tidf_corpus_id\tsource_url\tsource_license\tcuration_note\n"
            "zh:lex:mao1-n-cat\t词项\tzh\t猫\t猫\tmao1\t名词\tcat\t猫\tcat\tzh:category:animal\tbelongs_to_curated\t4\t\t\t\t\t\t\tfixture\tMIT\t\n",
            encoding="utf-8",
        )
        try:
            network = build_network(parse_seed_tsv(fixture), relation_teacher=FakeRelationTeacher())
            json.dumps(network, ensure_ascii=False)
        finally:
            fixture.unlink(missing_ok=True)


if __name__ == "__main__":
    unittest.main()
