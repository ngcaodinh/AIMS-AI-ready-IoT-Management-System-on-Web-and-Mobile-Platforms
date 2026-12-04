"""Điều phối barrier PostgreSQL thật và oracle NO_MATCH của fixture 024."""

import json
from queue import Empty, Queue
import subprocess
from threading import Thread
from time import monotonic, sleep

from concurrency_checks import SqlSession
import verify_database as lab
import verify_platform as verifier

SNAPSHOT_COLUMNS = "workspace_id,rule_execution_id,input_snapshot,condition_trace"
REVOKE_OWNER = """UPDATE memberships
    SET status='SUSPENDED',revision=revision+1,authorization_version=authorization_version+1
    WHERE workspace_id='00000000-0000-0000-0000-000000000101'
      AND user_id='00000000-0000-0000-0000-000000000003';"""


def marker_sql(fixture, sequence, good, value=35):
    """Tạo SQL data synthetic cố định; không nhận scope, payload hoặc mã SQL từ child."""
    return (fixture.replace("FIXTURE_SEQUENCE", str(sequence))
            .replace("FIXTURE_GOOD", str(good).lower()).replace("FIXTURE_VALUE", str(int(value))))


def verify_evidence(count):
    """So identity và evidence đã copy; receipts terminal không tạo quota/job/command."""
    result = verifier.sql(f"""
        SELECT count(*)={int(count)} AND bool_and(
            r.decision='NO_MATCH' AND e.state='NO_MATCH' AND e.ended_at=r.decided_at
            AND s.condition_trace->>'rootTruth'='UNKNOWN'
            AND s.condition_trace->'nodes'->1->>'reasonCode'='NULL_VALUE'
            AND s.input_snapshot->>'stableTriggerId'=r.trigger_key
            AND s.input_snapshot->>'ruleVersionId'=r.rule_version_id::text
            AND s.input_snapshot->'inputs'->'streams'->0->>'quality'='NULL'
            AND s.input_snapshot->'inputs'->'streams'->0->>'pointId' IS NOT NULL
            AND (s.input_snapshot->'inputs'->'streams'->0->>'markerSequence')::bigint =
                CASE r.trigger_key WHEN 'locked-marker' THEN 2 ELSE 4 END
            AND (s.condition_trace->>'evaluationAt')::timestamptz >=
                (s.input_snapshot->'inputs'->'streams'->0->>'receivedAt')::timestamptz
        )
        AND (SELECT count(*) FROM rule_executions)={int(count)}
        AND (SELECT count(*) FROM rule_execution_snapshots)={int(count)}
        AND (SELECT count(*) FROM rule_trigger_receipts)={int(count)}
        AND NOT EXISTS(SELECT FROM workspace_runtime_quotas WHERE active_execution_count<>0)
        AND NOT EXISTS(SELECT FROM action_jobs)
        AND NOT EXISTS(SELECT FROM action_executions)
        AND NOT EXISTS(SELECT FROM commands)
        AND NOT EXISTS(SELECT FROM outbox_events)
        FROM rule_trigger_receipts r
        JOIN rule_executions e ON (e.workspace_id,e.rule_execution_id,e.rule_version_id,e.trigger_key)
            =(r.workspace_id,r.rule_execution_id,r.rule_version_id,r.trigger_key)
        JOIN rule_execution_snapshots s ON (s.workspace_id,s.rule_execution_id)=(e.workspace_id,e.rule_execution_id);
    """).stdout.strip()
    if result != "t":
        raise RuntimeError("RULE_EVAL_EVIDENCE_MISMATCH")


def lock_marker(process, fixture, role):
    """Chứng minh evaluator chặn bởi source workspace lock rồi mới commit marker NULL."""
    writer = SqlSession(lab.CONTAINER, lab.MIGRATOR, verifier.DATABASE, "READ COMMITTED")
    try:
        writer.send(marker_sql(fixture, 2, False) + "\n\\echo RULE_MARKER_LOCKED")
        writer.wait_for("RULE_MARKER_LOCKED")
        process.stdin.write("OK\n")
        process.stdin.flush()
        until = monotonic() + 8
        while monotonic() < until:
            state = verifier.sql(f"""
                SELECT EXISTS(SELECT FROM pg_stat_activity
                WHERE usename='{role}' AND {writer.backend_pid}=ANY(pg_blocking_pids(pid)));
            """).stdout.strip()
            if state == "t":
                break
            sleep(.05)
        else:
            raise RuntimeError("RULE_EVAL_WORKSPACE_BLOCK_NOT_OBSERVED")
        if writer.finish()[0]:
            raise RuntimeError("RULE_EVAL_MARKER_COMMIT")
    finally:
        writer.close()
    print("PASS:rule_evaluation_waited_for_committed_marker", flush=True)


def run_evaluation(binary, input_data, fixture_root, role, pump_lines):
    """Chạy Rust fixture, điều phối source/race/fault và đối chiếu kết quả terminal."""
    fixture = (fixture_root / "rule_evaluation_marker.sql").read_text(encoding="utf-8")
    verifier.sql(marker_sql(fixture, 1, True))
    with subprocess.Popen(
        [str(binary), "--ignored", "--exact", "rule_evaluation_locks_and_records_no_match_once", "--nocapture"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, encoding="utf-8",
    ) as process:
        lines = Queue()
        thread = Thread(target=pump_lines, args=(process.stdout, lines), daemon=True)
        thread.start()
        try:
            process.stdin.write(json.dumps(input_data) + "\n")
            process.stdin.flush()
            passed = False
            deadline = monotonic() + 70
            while monotonic() < deadline:
                try:
                    line = lines.get(timeout=.5)
                except Empty:
                    if process.poll() is not None:
                        break
                    continue
                if line == "RULE_EVAL_LOCK_MARKER":
                    lock_marker(process, fixture, role)
                    continue
                if line == "RULE_EVAL_ADVANCE_GOOD":
                    verify_evidence(1)
                    verifier.sql(marker_sql(fixture, 3, True))
                elif line == "RULE_EVAL_DENY_SNAPSHOT":
                    verify_evidence(1)
                    verifier.sql(marker_sql(fixture, 4, False))
                    verifier.sql(f"REVOKE INSERT ({SNAPSHOT_COLUMNS}) ON rule_execution_snapshots FROM {role};")
                elif line == "RULE_EVAL_RESTORE_SNAPSHOT":
                    verify_evidence(1)
                    verifier.sql(f"GRANT INSERT ({SNAPSHOT_COLUMNS}) ON rule_execution_snapshots TO {role};")
                    print("PASS:rule_evaluation_snapshot_fault_rolled_back_every_row", flush=True)
                elif line == "RULE_EVAL_REVOKE":
                    verify_evidence(2)
                    verifier.sql(REVOKE_OWNER)
                else:
                    if line == "RULE_EVALUATION_PASS":
                        passed = True
                    elif "panicked" in line or "assertion" in line or line.lstrip().startswith(("left:", "right:")):
                        print(line, flush=True)
                    continue
                process.stdin.write("OK\n")
                process.stdin.flush()
            if process.wait(timeout=5) or not passed:
                raise RuntimeError("RULE_EVALUATION_ASSERTIONS")
            verify_evidence(2)
            print("PASS:rule_evaluation_replay_dedupe_true_gate_and_revocation", flush=True)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)
            thread.join(timeout=5)
