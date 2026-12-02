# Toolchain compatibility decision record

Status — PostgreSQL lab PoC verified, Mosquitto G1 candidate pinned with lab evidence, production readiness pending.

| Component | Candidate | Lock artifact | PoC evidence required | Status |
| --- | --- | --- | --- | --- |
| Rust |1.99.1 GNU cho máy Windows hiện hành; SQLx0.8.6 | `backend/rust-toolchain.toml`, `backend/Cargo.lock` | Workspace/core + PostgreSQL use-case PoC | SQLx slice verified45 checks/43 Rust tests; Axum/MQTT/platform production pending |
| Node/Web | Node 22.13.0 present | `package-lock.json` | TypeScript build and browser smoke test | Pending |
| Flutter | Flutter 3.47.5 / Dart 3.13.4 | `pubspec.lock` | Android, BLE and push PoC | Pending — iOS deferred by ADR-001 |
| ESP-IDF | selected through EIM | ESP-IDF/config/component locks | Board, BLE and dual-slot OTA PoC | Pending |
| PostgreSQL | 17.11 Debian for lab | `ops/database/verify_database.py` pinned image digest; PoC ledger | clean/re-run/drift/rollback, runtime role, dump/restore | Imported schema repaired: 44 SQL / 6 races PASS; production pending |
| Mosquitto | 2.1.4 Alpine, `linux/amd64` | OCI index pin and platform manifest below, [broker ingress contract](mosquitto-ingress-contract.md) | Product TLS, exact 008/009 core ACL, authenticated generation and restart-safe delivery to the consumer | Lab PASS, product G1 open |

No entry becomes pinned merely because it is the newest available version. Record the version, owner, date, compatibility evidence and rollback path once each PoC succeeds. iOS is out of scope in the current BA/handoff source documents; a future iOS track requires a new source-document decision and toolchain PoC.

## Mosquitto G1 candidate — 2026-12-01

| Option | Evidence and decision |
| --- | --- |
| 2.0.23 with Dynamic Security | Retain as the lifecycle comparison fixture. PR #11 verified clean reconnect, administrative disconnect on rotate/revoke, rejection of old credentials and isolation of device B. Its admission checks used synthetic metadata. The 2.0.23 plugin event API lacks the post-authentication CONNECT event used by PR #13. [PR #11](https://github.com/ngcaodinh/AIMS-AI-ready-IoT-Management-System-on-Web-and-Mobile-Platforms/pull/11), [2.0.23 event definitions](https://github.com/eclipse-mosquitto/mosquitto/blob/v2.0.23/include/mosquitto_broker.h) |
| 2.1.4 Alpine with Dynamic Security and a broker callback | **Selected for G1 verification.** PR #13 observed authenticated `CONNECT`, `MESSAGE_IN` and `DISCONNECT` from real broker client contexts. Its runner rejected held ingress after same-boot reconnect, rotate and revoke, and rejected missing or cross-device bindings. Its epochs and delivery were process-local. [PR #13](https://github.com/ngcaodinh/AIMS-AI-ready-IoT-Management-System-on-Web-and-Mobile-Platforms/pull/13), [2.1.4 broker API](https://github.com/eclipse-mosquitto/mosquitto/blob/v2.1.4/include/mosquitto/broker.h) |

The broker and infrastructure owners carry the pin through G1 verification with Security and Backend. The independently tested platform is `linux/amd64` on Docker Engine 29.2.1. PR #13 post-merge QA at `c368e094e409e4803f4feb9700835f54a54a6acc` used the index reference below in run `PRESENCE1-POSTMERGE-MQTT214-20261201-A` and recorded lab PASS and cleanup. [Independent QA session](ao://sessions/do_an_3/do_an_3-220), [tracked runner](../messaging/run_presence_provenance.py).

- **Exact lab reference** `eclipse-mosquitto@sha256:fa12172a051310efe5bcb7a6a11b77bd5faacb82cbacd7742aa758bf024fd8e4`. This is the OCI index for `docker.io/library/eclipse-mosquitto:2.1.4-alpine`. Use the digest reference with an explicit `linux/amd64` platform for the candidate. [Docker Official Image](https://hub.docker.com/_/eclipse-mosquitto), [upstream release](https://mosquitto.org/blog/2026/11/version-2-1-3-released/).
- **Platform manifest** `docker.io/library/eclipse-mosquitto@sha256:339bc867f81aff6a22c106563858b2b52612b38e4aa783d8a8e018202168d984`. On 2026-12-01 the Docker Hub registry API (`registry-1.docker.io/v2/library/eclipse-mosquitto/manifests/`) returned the same index for the tag and the lab digest. SHA-256 of the returned index and child manifest bytes matched both digests, and the child image config identified `linux/amd64`. This records how the lab index resolves for that platform. The QA runner's recorded runtime reference is the index above.
- **Lab plugin build input** Eclipse `mosquitto-2.1.4.tar.gz`, SHA-256 `ca30b26ccd3041c0e11fc407fe4f2e62bc445e8d8dea94a083cc60c09bd5ea30`, checked against the upstream archive bytes and the Dockerfile `ADD --checksum`. This verifies the lab's archive input. Product plugin build provenance, target image and supply-chain approval remain open. [Upstream archive](https://mosquitto.org/files/source/mosquitto-2.1.4.tar.gz), [lab Dockerfile](../messaging/presence_provenance.Dockerfile).

**Rollback.** Pause the candidate and close product ingress admission for affected devices. Preserve the durable cursor, revocation fences and audit evidence for reconciliation. Resume only after revalidating the active image, TLS/ACL and current authority. Use the 2.0.23 pin in the isolated lifecycle fixture only. [Lifecycle runner](../messaging/run_presence_lifecycle.py).

The comparison fixture uses `eclipse-mosquitto@sha256:c33ca2d1b3d00bd5fd96a168558c489ed8ef1e4c9ae36a06031b77edf8499035`, the `linux/amd64` manifest in the registry's `2.0.23` index. [PR #11](https://github.com/ngcaodinh/AIMS-AI-ready-IoT-Management-System-on-Web-and-Mobile-Platforms/pull/11), [lifecycle runner](../messaging/run_presence_lifecycle.py).

## Rust/SQLx database slice — 2026-10-24

Chỉ đạo thực thi database-plan và Clean Architecture cho phép mở stack Rust/SQLx đã có trong runtime proposal.
MSVC thiếu link.exe; đã cài host toolchain1.99.1 GNU và dùng GCC hiện có để build/test thật,
không dùng metadata-only compile thay test. Direct crate versions pin từ proposal, Cargo.lock đã sinh.
Không thêm Axum/MQTT vào workspace khi chưa có consumer của các dependency đó.

Pool probe8 connection/instance, acquire5s; gateway statement30s/lock5s/idle-tx15s;
hasher2 slot dùng chung, queue5s, Argon2id v1.3 m19456KiB/t2/p1/output32byte.
Đây là budget PoC, chưa là số throughput/RPO/RTO đo cho production.
[ADR-003](../../docs/adr/adr-003-clean-architecture-database-runtime.md),
[evidence](../../docs/test-reports/database-clean-architecture-2026-10-24.md).
Rollback: dừng probe, giữ source/migration additive và ledger; không bỏ guard hoặc giảm acceptance.

## PostgreSQL lab decision — 2026-10-23

Theo yêu cầu download và kiểm thử engine thật ngoài sandbox, chọn PostgreSQL17.11 trên Docker Desktop29.2.1 cho DB-01B. Image official `postgres:17-bookworm` resolve và pin thành `postgres@sha256:858bb5e98eed02eb8cafbcdc007f9a65d1b613972028944a8ec2133ccaf80d27`. Vai trò thực hiện: database architect/agent trong phiên; không ghi người duyệt production giả.

Đích mới: container `iot-postgres17-database`, DB `iot_database_lab`, network none, Unix socket nội bộ, không cổng host. Runner PoC dùng Python stdlib gọi psql17 trong container, không thêm crate/package. Migrator/runtime không superuser; runtime chỉ SELECT ba bảng tổng hợp. Test fixture rollback; ledger PoC checksum/lock và dump/restore đã kiểm trên engine thật. [Evidence](../../docs/test-reports/database-runtime-2026-10-23.md), [runbook](../database/README.md).

Rollback/recovery: lỗi migration rollback cả DDL/ledger; sau commit giữ database và forward repair có review. Runner không reset/drop. Dữ liệu ở writable layer của container, chưa có volume/backup policy production. Kết quả này không chốt SQLx backend runner, password/hash/pool/lock budget, RPO/RTO hoặc custody/rotation của key. Bốn gap đã sửa bằng forward migration0002; toàn bộ SQL và snapshot đã reimport nằm trong backend/migrations. [Evidence mới](../../docs/test-reports/database-integrity-2026-10-23.md). CP-01/02 và DB-02/03 còn checkpoint riêng.
