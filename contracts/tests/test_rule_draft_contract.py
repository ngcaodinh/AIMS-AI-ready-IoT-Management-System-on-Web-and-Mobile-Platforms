"""Kiểm tra các biến thể request và PATCH thay nguyên field của FEAT-TN-023."""

from pathlib import Path
import unittest

try:
    from test_templates_devices_contract import load_json, matches_schema
except ModuleNotFoundError:
    from contracts.tests.test_templates_devices_contract import load_json, matches_schema


ROOT = Path(__file__).resolve().parents[1]
SCHEMA_PATH = ROOT / "schemas/rule/draft.v1.json"
FIXTURE_PATH = ROOT / "fixtures/rule/draft.v1.json"


class RuleDraftContractTests(unittest.TestCase):
    """Xác nhận shape request độc lập với quyền binding và adapter CAS."""

    def test_v1_request_fixtures(self):
        """Đối chiếu các request tổng hợp với nhánh Create hoặc Patch đúng phiên bản."""
        document = load_json(SCHEMA_PATH)
        fixture = load_json(FIXTURE_PATH)
        self.assertEqual(document["x-schema-version"], fixture["schemaVersion"])
        self.assertEqual(document["$ref"], "#/$defs/Create")
        for bucket, expected in (("valid", True), ("invalid", False)):
            for case in fixture[bucket]:
                with self.subTest(vector=case["id"]):
                    schema = document["$defs"][case["target"]]
                    self.assertEqual(matches_schema(case["payload"], schema, SCHEMA_PATH), expected)

    def test_read_dto_separates_page_metadata_from_definition(self):
        """Kiểm detail flat, hai con trỏ độc lập và list không đưa nội dung private."""
        schema = load_json(SCHEMA_PATH)["$defs"]
        definition = load_json(FIXTURE_PATH)["valid"][0]["payload"]
        metadata = {
            "id": "00000000-0000-4000-8000-000000000001",
            "workspaceId": "00000000-0000-4000-8000-000000000002",
            "ownerId": "00000000-0000-4000-8000-000000000003",
            "name": definition["name"],
            "status": "ENABLED",
            "publishedVersionId": "00000000-0000-4000-8000-000000000004",
            "activeVersionId": "00000000-0000-4000-8000-000000000005",
            "nextRunAt": None,
            "revision": 9,
            "draftRevision": 4,
            "createdAt": "2026-12-03T10:00:00Z",
            "updatedAt": "2026-12-03T12:00:00Z",
        }
        detail = metadata | definition
        self.assertTrue(matches_schema(detail, schema["Draft"], SCHEMA_PATH))
        self.assertTrue(matches_schema({"items": [metadata], "nextCursor": None}, schema["Page"], SCHEMA_PATH))
        self.assertFalse(matches_schema({"items": [detail], "nextCursor": None}, schema["Page"], SCHEMA_PATH))


if __name__ == "__main__":
    unittest.main()
