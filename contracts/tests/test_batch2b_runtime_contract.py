"""Kiểm shape và quan hệ định danh của contract Batch 2B, độc lập provider."""

import json
from pathlib import Path
import unittest

from test_device_detail_contract import matches_schema


CONTRACTS = Path(__file__).resolve().parents[1]


def load_json(relative):
    """Đọc artifact JSON trong contracts, với relative path cố định của bộ test."""
    return json.loads((CONTRACTS / relative).read_text(encoding="utf-8"))


class Batch2bRuntimeContract(unittest.TestCase):
    """Kiểm shape lịch sử/realtime và lỗi có khả năng ảnh hưởng đến consumer cũ."""

    def test_history_reference_and_unadmitted_shape(self):
        """Hai đường GET có schema dùng chung; decision skip không có thời điểm chạy giả."""
        spec = load_json("openapi/rule-executions.v1.json")
        path = CONTRACTS / "schemas/rule/execution-history.v1.json"
        schema = json.loads(path.read_text(encoding="utf-8"))["$defs"]
        self.assertEqual(set(spec["paths"]), {"/api/v1/rules/{id}/executions", "/api/v1/executions/{id}"})
        page = load_json("fixtures/rule/batch2b-runtime.v1.json")["historyPage"]
        self.assertTrue(matches_schema(page, schema["Page"], path))
        item = page["items"][0]
        condition = schema["Common"]
        self.assertTrue(matches_schema(item, condition["if"], path))
        self.assertTrue(matches_schema(item, condition["then"], path))
        self.assertFalse(matches_schema({**item, "startedAt": item["createdAt"]}, condition["then"], path))
        self.assertFalse(matches_schema({**item, "status": "SKIPPED_BUSY"}, condition, path))

    def test_realtime_uses_distinct_occurrences_and_private_wire_shape(self):
        """Occurrence tách resource ID, và wire không chứa recipient dùng cho routing nội bộ."""
        path = CONTRACTS / "schemas/rule/batch2b-realtime.v1.json"
        schema = json.loads(path.read_text(encoding="utf-8"))
        expected = load_json("fixtures/rule/batch2b-runtime.v1.json")["realtime"]
        for envelope in expected:
            self.assertTrue(matches_schema(envelope, schema, path))
            for branch in schema["allOf"]:
                if matches_schema(envelope, branch["if"], path):
                    self.assertTrue(matches_schema(envelope, branch["then"], path))
            self.assertNotEqual(envelope["eventId"], envelope["resourceId"])
        created = next(frame for frame in expected if frame["type"] == "notification.created")
        self.assertEqual(created["resourceId"], created["data"]["notificationId"])
        self.assertEqual(created["revision"], 1)
        self.assertNotIn("recipientId", created["data"])
        updated = schema["$defs"]["NotificationUpdated"]
        data = next(frame["data"] for frame in expected if frame["type"] == "notification.updated")
        self.assertTrue(matches_schema(data, updated["if"], path))
        self.assertTrue(matches_schema(data, updated["then"], path))
        self.assertFalse(matches_schema({**data, "kind": "EVENT"}, updated["else"], path))
        self.assertFalse(matches_schema({**data, "recipientId": data["notificationId"]}, updated, path))


if __name__ == "__main__":
    unittest.main()
