# Một database PostgreSQL cho toàn dự án

Đích ứng dụng duy nhất: **`iot_platform_lab`**, PostgreSQL **17.11**, container **`iot-postgres17-database`**. Tất cả module dùng schema `public`, lịch sử migration ở `migration_control`. Các tên có hậu tố `lab` là tên engine hiện hữu đã được định danh; đây là database thật được áp bằng lệnh ngoài sandbox, không là mô phỏng SQL.

## Nguồn canonical

| Artifact | Cách dùng |
| --- | --- |
| [../platform.sql](../platform.sql) | Một file psql gồm 49 migration, có 0045–0047 của Batch 2A và 0053–0057 của Batch 2B, cùng target guard, ledger checksum và transaction từng version |
| `0001_identity.sql`…`0026_template_publication_guard.sql`, `0027_workspace_ota_quota.sql`, `0028_device_metadata.sql` | 0001–0006 là bản comment chi tiết để đọc; SQL đã áp giữ byte gốc ở [applied_sql](applied_sql/README.md); runner so token và dùng checksum gốc, không rewrite ledger |
| [schema.sql](schema.sql) | Schema-only snapshot có mục đích tiếng Việt trước từng bảng và công dụng từng cột; không chứa row/credential hoặc ledger history; chỉ dựng DB trống thay cho numbered migration |
| [manifest.json](manifest.json) | 101 bảng public, description bảng/cột và mọi null/default/PK/UK/FK/CHECK/index lấy từ engine, phủ 88 relation catalog |

Verifier đọc [bản chiếu catalog](../../../ops/database/schema-catalog-grains.json) từ Git để lấy tên bảng và grain. Catalog thiết kế `docs/plan/database/schema-catalog.md` là nguồn để reviewer đối chiếu. Checkout chạy verifier chỉ cần bản chiếu. `source.sha256` ghi SHA-256 byte gốc của catalog, còn manifest và evidence ghi thêm SHA-256 bản chiếu sau khi chuẩn hóa LF.

Khi catalog thay đổi, cập nhật cặp tên bảng và grain từ các dòng dạng `| table — grain |`, ghi SHA-256 của đúng catalog nguồn rồi đưa cả hai vào cùng lượt review. Verifier vẫn đối chiếu tập bảng PostgreSQL với DDL numbered và kiểm grain, candidate key, native comments. Manifest sinh từ engine là đầu ra của phép kiểm này.

Không dùng snapshot auth ở thư mục cha làm baseline này. `platform.sql` là artifact sinh từ source, không sửa tay. Snapshot không có các hàng applied_migrations; không đưa DB dựng từ snapshot vào runner apply nếu chưa có adoption ledger được kiểm chứng.

Batch 3 dùng các bảng đã có ở 0029. Migration 0041 điền preference thiếu, 0042 thêm dữ liệu registration, 0043 thêm provenance cho projection và 0044 thêm ràng buộc dispatch. Batch 1 dùng 0030–0036; Batch 2A đăng ký 0037–0038. Khi bổ sung version, kiểm cả dựng sạch và nâng cấp từ ledger hiện có; giữ nguyên checksum đã áp và sinh lại bundle, snapshot, manifest, relations và evidence từ registry.

Batch 2A thêm 0045 cho publication bất biến, 0046 cho profile lịch và 0047 cho epoch cùng ý định suspend. 0047 giữ nguyên provenance trống của operation lịch sử. Quyền ghi suspend và xác nhận broker đi qua các cổng kiểm chứng riêng.

Batch 2B thêm lịch sử execution (0053), Event và đích giao nhận (0054), ledger rate và quyền lúc admission (0055), action lease của Command (0056), và private realtime (0057). Các cột provenance mới giữ NULL cho hàng legacy. Runner áp các phiên bản theo thứ tự và giữ checksum của toàn bộ migration Batch 2A.

Ngày13/11/2026,0020 đã áp forward trên DB canonical sau khi đối chiếu19version/checksum trước. Migration mở CHECK sessions/audit_events cho IOS và cập nhật metadata comment, không sửa row. Bundle giữ target/transaction/ledger/advisory-lock guards. Snapshot/manifest/relations đã refresh từ catalog20versions, exact native comments đạt92tables/5views. Lượt này không chạy empty-database rebuild suite của CLI verify. [Evidence và giới hạn](../../../docs/test-reports/FEAT-TN-001-ios-provider-and-policy-2026-11-13.md).

## Áp và kiểm trực tiếp

Từ root, Docker Desktop phải đang chạy. Runner kiểm đúng label, image digest, owner và namespace trước ghi; không nhận URI hoặc credential từ shell/environment.

```powershell
python -B ops/database/verify_platform.py apply
python -B ops/database/verify_platform.py verify
python -B -m unittest discover -s backend/tests/database -p 'test_*.py' -v
```

`apply` tạo duy nhất DB canonical nếu chưa tồn tại rồi áp các version còn thiếu và xuất SQL tổng hợp. Với baseline hiện tại, cả `apply` lẫn `verify` yêu cầu các bảng ứng dụng trống; runner dừng nếu thấy dữ liệu. Sau khi có dữ liệu thật cần runner rollout có preflight/backfill tương ứng; không dùng kiểm thử baseline làm đường nâng cấp production.

`verify` chạy constraint/permission tests, năm race hai connection thật, checksum drift, migration fault rollback, dựng sạch và restore metadata/ACL/functions/views/comments trong transaction rollback trên **chính DB này**. Không tạo DB test/restore mới. Clean/restore tạm khóa schema, chỉ chạy trên DB trống khi chưa mở traffic. Sau kiểm, schema/ledger gốc và trạng thái không có dữ liệu ứng dụng được đối chiếu lại.

### Owner riêng của seal template (DB-08)

Trước khi áp 0026 hoặc restore snapshot, quản trị viên cluster đã được ủy quyền phải chuẩn bị
`iot_template_guard_owner` trên đúng đích. Hai bootstrap lab nạp cùng
[`template_guard_role.sql`](../lab/template_guard_role.sql) sau khi tạo database và
`iot_migrator`. Với đích ngoài lab, quản trị viên được ủy quyền phải thiết lập cùng
hợp đồng role trước khi runner thực thi. Owner là `NOLOGIN NOINHERIT NOSUPERUSER
NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS`, không thuộc role khác.
Chỉ `iot_migrator` được cấp membership `SET TRUE, INHERIT FALSE, ADMIN FALSE`.

Trên lab, bootstrap lấy cùng khóa transaction độc quyền `(17001, 1)` với runner
trước khi kiểm tra role và giữ khóa đến hết xác thực. Bootstrap kết thúc transaction
trước khi runner bắt đầu áp migration. Trên lab dùng một lần đã áp đến 0025 và
chưa có guard owner, chạy `python ops/database/verify_platform.py verify-template-guard-bootstrap`
để kiểm hai phiên quản trị đồng thời. Lệnh giữ lại owner vừa tạo để có thể áp 0026 tiếp.

Migration giữ ACL ứng dụng và chỉ gắn guard riêng vào ba bảng child của template.
Owner có `USAGE` trên `public` và `SELECT` trên bốn cột định danh/marker của
`public.template_versions`. Quyền `CREATE` chỉ tồn tại trong transaction chuyển
ownership. Verifier kiểm owner, ACL, binding và đường SET/EXECUTE trên DDL đã áp,
dựng sạch và snapshot restore, đồng thời kiểm luồng INSERT dưới phiên runtime hạn chế.
Trước khi ghi ledger, 0026 kiểm owner chỉ đọc được đúng bốn cột, kể cả quyền
nhận qua `PUBLIC`. Trên lab dùng một lần đã áp tới 0025 và đã bootstrap owner,
chạy `python ops/database/verify_platform.py verify-template-guard-upgrade-drift`
để thử quyền SELECT ngoài allowlist qua `PUBLIC` và xác nhận schema, ledger rollback.

### Threshold receipt và Rule realtime (0037–0038)

`0037` lưu watermark, receipt và fence cooldown bền vững; receipt cũ giữ
`phase=NULL`. Các lệnh ALTER kiểm dữ liệu hiện có và lấy khóa bảng. `0038` thêm
projection Rule trong scope workspace; role runtime không có SELECT trên outbox thô.

Trước khi áp bundle hoặc restore snapshot, quản trị viên lab chạy
[`rule_projection_owner.sql`](../lab/rule_projection_owner.sql) trên đích đã chuẩn bị
`iot_migrator`. Bootstrap chuẩn của runner nạp cả owner Template và owner Rule.
Role Rule là NOLOGIN, chỉ migrator được SET; snapshot chuyển ownership trong
transaction và kiểm lại quyền EXECUTE cùng allowlist cột của owner. Không mở
RuleDraft writer, publication v2 hoặc activate/RunNow mặc định.

### Rule publication chưa kích hoạt (0045)

Trước khi áp bundle hoặc restore snapshot, bootstrap chuẩn nạp thêm
[`rule_publication_guard_owner.sql`](../lab/rule_publication_guard_owner.sql).
Migration giữ tên lịch sử ở NULL, niêm phong hai bảng child cùng transaction tạo
version, và cấp runtime quyền gọi projection v2. Launcher tích hợp cấp riêng
các quyền ghi cột cần cho publication. Kích hoạt và RunNow cần admission có guard.

### Quota OTA theo workspace (FEAT-TN-065-B)

Migration `0027_workspace_ota_quota.sql` thêm `active_ota_jobs` với invariant
0/1. Migration khóa bảng liên quan trước backfill, chỉ cập nhật counter OTA ở
quota đã có và giữ `active_execution_count`/`revision`; chỉ dựng quota thiếu khi
ledger còn OTA chưa settle, không seed workspace rỗng. Trigger `SECURITY DEFINER`
có `search_path=pg_catalog` kiểm occupancy settlement trước `UPDATE`, rồi chỉ ghi
admission sau `INSERT` thành công; hai bước của handoff cùng transaction giữ đúng
một slot. `RECOVERY_REQUIRED` vẫn giữ slot. Các partial unique index OTA hiện có
được giữ làm rào cuối, không cấp runtime quyền ghi counter, gọi trigger hoặc
truncate.

Disposable PostgreSQL 17.11 run `0ef9735f-d0ba-4193-961b-3547c9656578` đã kiểm
clean/upgrade, rollback, race hai kết nối, ACL, active index và catalogue restore
sau DB-08 0026 rồi quota 0027 trên shipping commit
`3a920ba534a07f210abb3e1d3f8ef92bfaded5d8` (tree
`0065f096726c1ec3fcfb89ae24e78edf983609c9`); cả 27 phase đều đạt và cleanup
được xác nhận. Kết quả này chỉ chứng minh source của commit đó, trước PR28-001;
nó chưa xác minh cách settlement/admission mới. `manifest.json` và `platform.sql`
khớp byte với catalogue/bundle đã kiểm ở commit đó. Snapshot `schema.sql` chỉ khác
dump mới ở cặp nonce `\restrict`/`\unrestrict` do pg_dump sinh cho từng lần capture;
`relations.md` trong bundle có thêm một LF cuối so với canonical renderer.

PR28-001 hiện là source-only correction. `platform.sql` được dựng lại bằng pure
bundle renderer; `schema.sql` và `manifest.json` được chiếu từ migration source
(một quota trigger đổi thành hai, nên trigger count tăng một). Các output này cần
được đối chiếu bằng clean/upgrade PostgreSQL thật và canonical catalogue export
trước khi dùng làm engine evidence; chưa có run nào chứng minh source đã sửa.

Bài upgrade phải áp prefix đến 0026, tạo fixture legacy rồi áp riêng 0027. Verifier
dùng hai database logic trong cùng một container disposable, bootstrap các role
lab bằng SQL nguồn đã có, kiểm quyền hiệu lực của `iot_runtime`, đọc lại chính xác
hai active index và chạy admission race bằng hai connection. Catalogue export giữ
inspection ACL theo policy cột hiện hữu; chỉ tạo bundle sau khi restore và
fingerprint từ PostgreSQL thật khớp.

Để áp file tổng hợp đã có, chuẩn bị owner trước, rồi sao chép nguyên file UTF-8 vào container và dùng psql:

```powershell
docker cp backend/migrations/platform.sql iot-postgres17-database:/tmp/iot-platform.sql
docker exec iot-postgres17-database psql -X -w -v ON_ERROR_STOP=1 -h /tmp -U iot_migrator -d iot_platform_lab -f /tmp/iot-platform.sql
```

Nếu database có role inspection đã duyệt `iot_dbeaver_reader`, dùng `python -B ops/database/verify_platform.py apply` để áp migration và làm mới quyền đọc theo cột. Nếu đã dùng lệnh psql ở trên, chạy lại bước `apply` trên lab trống đủ điều kiện. Runner xác minh role và checksum rồi áp lại policy inspection để `SELECT * FROM public.template_versions` có quyền đọc `source_revision` từ migration 0025.

Để restore `schema.sql` vào database trống đã chuẩn bị owner (và role inspection
nếu dump chứa ACL đó), chạy psql với một transaction và dừng ngay khi có lỗi.
Đoạn chuyển owner ở cuối snapshot phải nằm trong cùng transaction với phần tạo
object và trigger. Trước commit, snapshot xác minh ACL EXECUTE chỉ thuộc owner
và owner có SELECT hiệu lực trên đúng bốn cột của `template_versions`. Restore sẽ
rollback nếu default ACL của migrator để lại EXECUTE cho role khác hoặc cấp
SELECT trên toàn bảng cho PUBLIC.

```powershell
docker cp backend/migrations/platform/schema.sql iot-postgres17-database:/tmp/iot-platform-schema.sql
docker exec iot-postgres17-database psql -X -w --single-transaction -v ON_ERROR_STOP=1 -h /tmp -U iot_migrator -d iot_platform_lab -f /tmp/iot-platform-schema.sql
```

Chế độ `verify` kiểm drift ACL của hàm. Trên lab dùng một lần, đã bootstrap và
có catalog rỗng, chạy
`python -B ops/database/verify_platform.py verify-snapshot-parent-acl-drift` để kiểm default PUBLIC SELECT trên PostgreSQL
thật. Khởi tạo role inspection nếu snapshot chứa ACL của role đó.

Lỗi preflight hoặc lỗi trong transaction phải giữ nguyên schema và ledger. Nếu đã
commit, dùng migration sửa tiến đã được review. Chỉ dọn role sau khi xác minh role
không còn dependency.

Lệnh mở DB để quản lý:

```powershell
docker exec -it iot-postgres17-database psql -X -h /tmp -U iot_migrator -d iot_platform_lab
```

## Đọc công dụng bảng và cột

Mở chính0001–0006 và0014–0018 để đọc comment từng dòng: purpose bảng, công dụng/type/NULL/default/PK/UK/FK/CHECK của từng cột. [schema.sql](schema.sql) có cùng hướng dẫn cạnh định nghĩa hiện hành. [0012_schema_comments.sql](0012_schema_comments.sql) và các forward migration sau đã lưu mô tả vào PostgreSQL bằng `COMMENT ON`. Trong psql dùng `\d+ public.users` hoặc `\d+ public.devices`. Native coverage hiện là92 bảng/822 cột gồm ledger và5 view/69 cột view.

[Report mới nhất](../../../docs/test-reports/database-template-2026-10-24.md):151 engine checks/35 Python unit tests đạt; ingestion/retention có81 repository checks và51 Rust tests. [DBeaver local](../../../ops/database/DBEAVER.md) có SCRAM và kiểm quyền riêng. Comment diễn giải mục đích, không thay constraint hoặc nghiệm thu service. Đọc [đối chiếu31 task](../../../docs/plan/database/full-plan-status.md) trước kết luận full plan đã xong.

## Thiết kế và phạm vi bảo vệ

- Khóa tenant `(workspace_id,…)`, FK cùng device/pin/version, global device/serial/key lookup, natural uniqueness, typed source/XOR; không tách DB theo module.
- Snapshot template/rule/firmware chặn UPDATE đổi nội dung; child chỉ append khi marker transaction/cluster của parent chứng minh parent được INSERT cùng transaction. SAVEPOINT/CTE được kiểm. User/Workspace MVCC fences bảo vệ Admin cuối và quota; caller batch giữ thứ tự khóa ổn định, retry toàn transaction khi40001/40P01 trước side effect ngoài DB.
- Telemetry nguyên envelope, điểm typed/range/finite, thời gian copy null-safe; receipt không FK ngược raw. `purge_expired_telemetry` xóa raw quá7 ngày theo batch, giữ dedupe receipt.
- Command terminal không đổi truth; late evidence/resolution tách riêng. Push unique notification/installation dù rebind, attempt≤4; BUSINESS webhook theo occurrence/subscription,6+6 attempt và một manual batch giữ body/key snapshot.
- `RECOVERY_REQUIRED` không release OTA slot. Enrollment expiry không tự release guard khi chưa cleanup proof. Outbox claim/complete dùng lease generation; WebSocket ticket consume một winner và recheck quyền hiện hành.
- History view cắt raw7 ngày, audit/execution/delivery30 ngày; đây là logical visibility, không đồng nghĩa mọi payload/operational guard đã có policy compact/purge production.

`iot_runtime` có INSERT audit theo column allowlist, loại created_at; migration0028 bổ sung CAS snapshot SELECT, UPDATE chỉ name/room/tags/revision/updated_at và INSERT intent theo column allowlist trên outbox. Runtime vẫn không có SELECT audit, UPDATE/DELETE identity/runtime, DDL hoặc helper EXECUTE. Grant full detail projection thuộc FEAT-TN-010 ACL gate riêng. Worker retention role trong probe tách pool, có SELECT/DELETE audit và UPDATE(ID) để khóa row, immutable trigger chặn sửa ID. Đây là role kiểm thử được cleanup, chưa triển khai credential worker production. Schema owner là role migration tin cậy và phải tuân thủ retention/write protocol. FK không chứng minh current authorization; JSON object CHECK không chứng minh AST/reference bijection; nhãn VERIFIED không kiểm chữ ký firmware bằng SQL.

## Những gate còn lại

DDL đã được kiểm; không đánh đồng với hoàn thành31 task full stack trong database-plan. Backend writer policy, validation AST/dashboard/manifest, key custody/rotation, dispatch fences và provider/board reconciliation, physical backup+artifact/key recovery, RPO/RTO và tải100 simulator trong30 phút vẫn cần acceptance riêng. Repository đã có scoped audit read và audit-retention kernel; HTTP endpoints và worker production chưa có trong phạm vi này.

Engine hiện tại giữ cluster trong writable layer của container, network none và Unix socket `/tmp`, không publish TCP. Stop/start cùng container giữ dữ liệu; xóa container mất cluster. Chưa cấp kết nối TCP/credential cho backend Windows hoặc triển khai durable volume/backup production. Không suy DB đã tạo thành hệ thống production-ready.

DB auth/restore cũ được giữ làm lịch sử, không là dependency ứng dụng. Không tự DROP database hay xóa container khi chưa có yêu cầu đúng đích.

### FEAT-TN-011 CAS metadata thiết bị (0028)

`0028_device_metadata.sql` là migration kế tiếp sau 0027, thêm room cloud-owned có thể clear
và tags theo thứ tự caller gửi, cùng kiểm tra shape giới hạn ở database. Grant cho role ứng dụng
chỉ gồm metadata snapshot trong tenant, các cột metadata/revision/time được phép sửa và các cột
intent `device.updated` đã redacted. Migration không tạo `outbox_consumptions` hay sửa
`device_runtime`; delivery của FEAT-TN-067 và coexistence presence của FEAT-TN-009 vẫn là gate riêng.

`schema.sql`, `manifest.json` và `relations.md` được sinh từ PostgreSQL 17.11 disposable sau khi
áp đủ 27 migration. Kiểm chứng dựng sạch, khôi phục snapshot vào database trống, so fingerprint
và ACL, ledger restore không có hàng, và chạy lại bundle giữ nguyên ledger đều đạt. Target Rust
mounted-router bị ignore tường minh; target kiểm CAS, rollback, audit/intent, bảo toàn heartbeat
đã seed và các đường đọc detail hiện hành.

### FEAT-TN-066 M2 revoke sau expiry đã ghi (0029)

`0029_invitation_expired_revoke.sql` thay CHECK terminal sau 0028, không backfill.
USED vẫn loại trừ expiry và revoke. Revoke có thể đi sau expiry đã ghi, giữ nguyên
mốc cũ và revision do trigger quản lý. ALTER TABLE lấy ACCESS EXCLUSIVE khi kiểm
hàng hiện có. Rollback ứng dụng giữ các mốc đã commit, không áp ngược CHECK 0016.

Bundle được dựng bằng renderer canonical. Catalogue/snapshot là bản chiếu từ
CHECK 0029. Runner disposable M2 đối chiếu definition thật và restore snapshot
trong transaction rollback trước khi seed. Fixture ACL chỉ dùng cho test,
không cấp quyền production cho runtime 001/065/066.
