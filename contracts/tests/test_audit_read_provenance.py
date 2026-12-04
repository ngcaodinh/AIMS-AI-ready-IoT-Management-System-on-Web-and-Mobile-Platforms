"""Kiểm oracle provenance FEAT040 với fixture đã freeze của writer FEAT023."""

from copy import deepcopy
from pathlib import Path
import unittest

try:
    from test_templates_devices_contract import load_json, matches_schema
except ModuleNotFoundError:
    from contracts.tests.test_templates_devices_contract import load_json, matches_schema


ROOT = Path(__file__).resolve().parents[1]
SCHEMA = ROOT / "schemas/rule/draft-write-effects.v1.json"


def proven_rule_draft(case, schema):
    """Oracle chỉ coi cặp audit/occurrence exact cùng correlation là evidence của fixture writer 023."""
    audit, outbox = case.get("audit"), case.get("outbox")
    defs = schema["$defs"]
    if not (matches_schema(audit, defs["AuditRecord"], SCHEMA)
            and matches_schema(outbox, defs["StoredOutbox"], SCHEMA)):
        return False
    payload = outbox["payload"]
    return (audit["workspaceId"], audit["resourceId"], audit["correlationId"], audit["occurredAt"],
            audit["redactedDiff"]["revision_after"]) == (
                payload["workspaceId"], payload["resourceId"], payload["correlationId"], payload["occurredAt"],
                payload["revision"],
            ) and outbox["eventKey"] == f"rule:{payload['resourceId']}:{payload['revision']}"


class AuditReadProvenanceTests(unittest.TestCase):
    """Các case không đủ evidence nằm ngoài DTO strict, không bị bỏ khỏi keyset nội bộ."""

    def test_requires_specific_writer_evidence(self):
        """Action/outcome, client transport và JSON metadata riêng lẻ không chứng minh nguồn."""
        schema = load_json(SCHEMA)
        cases = load_json(ROOT / "fixtures/rule/draft-write-effects.v1.json")["committed"]
        self.assertEqual(len(cases), 3)
        self.assertTrue(all(proven_rule_draft(case, schema) for case in cases))
        base = cases[0]
        for path, value in (
            (("audit", "workspaceId"), None),
            (("audit", "eventType"), "DATA_EXPORTED"),
            (("audit", "actorType"), "SYSTEM"),
            (("audit", "correlationId"), base["outbox"]["payload"]["eventId"]),
            (("audit", "redactedDiff", "diff"), ["privateCanary"]),
            (("outbox", "eventKey"), "rule:unproven:1"),
        ):
            with self.subTest(path=path):
                damaged = deepcopy(base)
                container = damaged
                for part in path[:-1]:
                    container = container[part]
                container[path[-1]] = value
                self.assertFalse(proven_rule_draft(damaged, schema))
        self.assertFalse(proven_rule_draft({"audit": base["audit"]}, schema))
