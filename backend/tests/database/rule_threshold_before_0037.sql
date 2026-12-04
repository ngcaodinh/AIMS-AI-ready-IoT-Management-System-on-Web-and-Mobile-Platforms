/* Receipt terminal thật được ghi trên schema 0035 trước khi áp nguồn 0037. */
INSERT INTO rule_trigger_receipts (workspace_id, rule_version_id, trigger_key, decision, decided_at)
VALUES (pg_temp.fixture_id(101), pg_temp.fixture_id(810), 'legacy:final', 'REJECTED', '2026-01-01T00:00:00Z');
