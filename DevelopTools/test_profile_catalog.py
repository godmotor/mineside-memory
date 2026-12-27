import hashlib
import json
import tempfile
import unittest
from pathlib import Path

from profile_catalog import (
    ADDED_PROFILE_PROJECTION_FIELDS,
    build_catalog,
    load_catalog,
    validate_profile_projection_fields,
    write_catalog,
)


ROOT = Path(__file__).resolve().parents[1]
MEMORY = ROOT / "APP/Mineside/Cells/Memory"


class ProfileCatalogTests(unittest.TestCase):
    def test_catalog_contains_only_durable_profile_candidates(self):
        rows, manifest = build_catalog(MEMORY / "slots_closed_set.tsv")
        self.assertEqual(len(rows), 928)
        self.assertEqual(len({row["id"] for row in rows}), 928)
        self.assertEqual(len({row["label"] for row in rows}), 928)
        self.assertEqual(manifest["count"], 928)
        self.assertEqual(manifest["source_slot_count"], 34854)
        self.assertIn("like_most.fruit@base", {row["id"] for row in rows})
        self.assertIn("like.fruit@base", {row["id"] for row in rows})
        self.assertIn("dislike.fruit@base", {row["id"] for row in rows})
        self.assertEqual(next(row for row in rows if row["id"] == "like.smell@base")["label"], "喜欢：味道")
        self.assertEqual(next(row for row in rows if row["id"] == "dislike.game_mechanic@base")["label"], "不喜欢：游戏机制")
        self.assertIn("plain.birth_date@base", {row["id"] for row in rows})
        self.assertIn("plain.residence@base", {row["id"] for row in rows})
        self.assertIn("plain.job@base", {row["id"] for row in rows})
        self.assertIn("good_at.skill@base", {row["id"] for row in rows})
        self.assertNotIn("bad_at.brand@base", {row["id"] for row in rows})
        self.assertNotIn("good_at.fruit@base", {row["id"] for row in rows})
        self.assertNotIn("secret.app@base", {row["id"] for row in rows})
        self.assertNotIn("pricey.breakfast@base", {row["id"] for row in rows})
        self.assertNotIn("plain.achievement@base", {row["id"] for row in rows})
        self.assertNotIn("often_go.park@base", {row["id"] for row in rows})
        self.assertNotIn("recent.fruit@base", {row["id"] for row in rows})
        self.assertNotIn("new_change.phone_model@base", {row["id"] for row in rows})
        self.assertNotIn("weekday.office_place@base", {row["id"] for row in rows})
        self.assertNotIn("weekend.scenic@base", {row["id"] for row in rows})
        self.assertNotIn("like_most.fruit@happy_q", {row["id"] for row in rows})
        self.assertNotIn("like_most.fruit@recent_q", {row["id"] for row in rows})
        self.assertNotIn("childhood.park@base", {row["id"] for row in rows})
        self.assertNotIn("like_most.park@base", {row["id"] for row in rows})
        self.assertNotIn("ideal.city@base", {row["id"] for row in rows})
        self.assertIn("plain.hometown@base", {row["id"] for row in rows})
        self.assertNotIn("childhood.fruit@base", {row["id"] for row in rows})
        self.assertNotIn("want.fruit@base", {row["id"] for row in rows})
        self.assertNotIn("often_eat.fruit@base", {row["id"] for row in rows})
        # The same utterance can write both stores: source/event memory records
        # that the subject said it, while an explicit preference/property maps to
        # a profile field. An object label with historical/context wording is not
        # itself a reason to delete the profile relation from the catalog.
        self.assertIn("like_most.childhood_anime@base", {row["id"] for row in rows})
        self.assertIn("hate_most.weekend_plan@base", {row["id"] for row in rows})
        self.assertIn("plain.wanted_skill@base", {row["id"] for row in rows})
        self.assertTrue(all(row["qualifier"] == "base" for row in rows))
        self.assertEqual(manifest["qualifiers"], ["base"])
        self.assertEqual(manifest["excluded_domains"], ["事件"])
        self.assertEqual(manifest["excluded_temporal_attributes"], ["new_change", "often_go", "recent", "weekday", "weekend"])
        self.assertEqual(manifest["added_core_fields"], ["birth_date", "residence", "hometown", "education"])
        self.assertEqual(manifest["attributes"], ["bad_at", "good_at", "hate_most", "like_most", "plain"])
        self.assertEqual(manifest["added_profile_projection_field_count"], 163)
        self.assertEqual(manifest["direct_preference_projection_field_count"], 355)
        self.assertEqual(manifest["direct_preference_projection_attributes"], ["dislike", "like"])
        self.assertEqual(manifest["projection_attributes"], ["avoid", "pref"])
        self.assertEqual(manifest["added_profile_projection_categories"], [
            "交互偏好", "内容偏好", "决策偏好", "工作偏好", "心理支持偏好（仅明确表达）",
            "推荐偏好", "推荐排除", "职业能力",
        ])
        validate_profile_projection_fields(ADDED_PROFILE_PROJECTION_FIELDS)
        self.assertEqual(len(ADDED_PROFILE_PROJECTION_FIELDS), 163)
        with self.assertRaisesRegex(ValueError, "temporal or event"):
            validate_profile_projection_fields(
                ADDED_PROFILE_PROJECTION_FIELDS +
                (("pref.last_event@base", "最后事件", "事件", "pref", "last_event", "base"),)
            )
        self.assertIn("pref.response_length@base", {row["id"] for row in rows})
        self.assertIn("pref.recommendation_diversity@base", {row["id"] for row in rows})
        self.assertIn("pref.content_refresh_frequency@base", {row["id"] for row in rows})
        self.assertIn("avoid.sponsored_content@base", {row["id"] for row in rows})
        self.assertIn("good_at.ad_bidding@base", {row["id"] for row in rows})
        self.assertIn("bad_at.recommendation_reranking@base", {row["id"] for row in rows})
        self.assertNotIn("pref.content_update_frequency@base", {row["id"] for row in rows})
        self.assertNotIn("plain.current_budget@base", {row["id"] for row in rows})
        self.assertNotIn("plain.last_purchase@base", {row["id"] for row in rows})
        self.assertNotIn("plain.big_five_openness@base", {row["id"] for row in rows})
        fruit = next(row for row in rows if row["id"] == "like_most.fruit@base")
        self.assertEqual(fruit, {
            "id": "like_most.fruit@base", "label": "最喜欢的水果", "domain": "饮食",
            "aid": "like_most", "oid": "fruit", "qualifier": "base",
        })

    def test_written_catalog_is_deterministic_and_manifest_binds_source_and_output(self):
        with tempfile.TemporaryDirectory() as raw:
            directory = Path(raw)
            source = MEMORY / "slots_closed_set.tsv"
            catalog_a, manifest_a = directory / "a.tsv", directory / "a.json"
            catalog_b, manifest_b = directory / "b.tsv", directory / "b.json"
            write_catalog(source, catalog_a, manifest_a)
            write_catalog(source, catalog_b, manifest_b)
            self.assertEqual(catalog_a.read_bytes(), catalog_b.read_bytes())
            ma = json.loads(manifest_a.read_text(encoding="utf-8"))
            mb = json.loads(manifest_b.read_text(encoding="utf-8"))
            self.assertEqual(ma, mb)
            self.assertEqual(ma["output_sha256"], hashlib.sha256(catalog_a.read_bytes()).hexdigest())
            self.assertEqual(ma["source_sha256"], hashlib.sha256(source.read_bytes()).hexdigest())
            rows = load_catalog(catalog_a)
            self.assertEqual(len(rows), ma["count"])
            self.assertEqual(rows[0]["id"], "avoid.content_spoiler@base")
            self.assertEqual(rows[0]["aid"], "avoid")

    def test_loader_rejects_duplicate_or_malformed_catalog_rows(self):
        with tempfile.TemporaryDirectory() as raw:
            path = Path(raw) / "broken.tsv"
            path.write_text("x.a@base\t字段A\t域\tx\ta\tbase\nx.a@base\t字段A\t域\tx\ta\tbase\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "duplicate"):
                load_catalog(path)
            path.write_text("x.a@base\t\t域\tx\ta\tbase\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "malformed"):
                load_catalog(path)


if __name__ == "__main__":
    unittest.main()
