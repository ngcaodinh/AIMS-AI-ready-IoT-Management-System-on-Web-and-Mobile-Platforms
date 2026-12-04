"""Kiểm shape trace v1 nội bộ và tránh đưa giá trị mẫu vào JSON trace."""

from copy import deepcopy
from pathlib import Path
import unittest

try:
    from test_templates_devices_contract import load_json, matches_schema
except ModuleNotFoundError:
    from contracts.tests.test_templates_devices_contract import load_json, matches_schema


ROOT = Path(__file__).resolve().parents[1]
SCHEMA = ROOT / "schemas/rule/condition-trace.v1.json"
FIXTURE = ROOT / "fixtures/rule/condition-trace.v1.json"


class ConditionTraceContractTests(unittest.TestCase):
    """Giữ thứ tự DFS, lý do UNKNOWN và key dùng lại khỏi payload sensor."""

    def test_dfs_trace_retains_unknown_branches_and_reused_inputs(self):
        """Xác nhận trace fixture và hai lá cùng inputRef nhưng khác vị trí."""
        trace = load_json(FIXTURE)["mixedOr"]
        self.assertTrue(matches_schema(trace, load_json(SCHEMA), SCHEMA))
        self.assertEqual(trace["rootTruth"], trace["nodes"][0]["truth"])
        self.assertEqual([node["path"] for node in trace["nodes"]],
                         ["/conditions"] + [f"/conditions/children/{n}" for n in range(4)])
        self.assertEqual(trace["nodes"][1]["inputRef"], trace["nodes"][4]["inputRef"])
        self.assertEqual([node["reasonCode"] for node in trace["nodes"] if node["truth"] == "UNKNOWN"],
                         ["MISSING", "PRESENCE_UNKNOWN"])

    def test_rejects_leaky_or_wrongly_typed_input(self):
        """Từ chối giá trị raw, tham chiếu đặt trên group hoặc reason không thuộc node."""
        trace = load_json(FIXTURE)["mixedOr"]
        schema = load_json(SCHEMA)
        for index, key, value in [
            (1, "value", 32),
            (0, "inputRef", trace["nodes"][1]["inputRef"]),
            (2, "reasonCode", "PRESENCE_UNKNOWN"),
            (3, "inputRef", trace["nodes"][1]["inputRef"]),
            (4, "path", "/conditions/children/0/children/0/children/0"),
        ]:
            with self.subTest(node=index, key=key):
                invalid = deepcopy(trace)
                invalid["nodes"][index][key] = value
                self.assertFalse(matches_schema(invalid, schema, SCHEMA))
