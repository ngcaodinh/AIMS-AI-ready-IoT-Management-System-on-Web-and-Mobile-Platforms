# Disposable PostgreSQL repository probe

Chạy `ProbePhase::Template` bằng binary `repository-probe` của checkout hiện hành. Cần Windows, Python 3.13, pinned Rust GNU toolchain của `backend`, GCC UCRT tại `C:\msys64\ucrt64\bin`, cache Cargo offline và Docker Desktop chạy Linux containers. Docker phải có sẵn image local `postgres@sha256:858bb5e98eed02eb8cafbcdc007f9a65d1b613972028944a8ec2133ccaf80d27`.

Từ root của checkout chứa backend cần kiểm:

```powershell
python -B -E -S -W error -m unittest discover -s ops/database -p 'test_*.py'
python -B -E -S ops/database/run_repository_probe.py --disposable --phase template
```

Runner build offline với `--locked --offline --features repository-probe --bin repository-probe` vào target run-local mặc định. Trên Windows có thể opt-in target chung bằng biến môi trường:

```powershell
$env:AIMS_SHARED_CARGO_TARGET_DIR = 'C:/ao-cargo-target'
$env:CARGO_BUILD_JOBS = '1'
python -B -E -S ops/database/run_repository_probe.py --disposable --phase template
Remove-Item Env:AIMS_SHARED_CARGO_TARGET_DIR
Remove-Item Env:CARGO_BUILD_JOBS
```

Chỉ root `C:/ao-cargo-target` được chấp nhận; path tùy ý hoặc thành phần symlink/junction/reparse bị từ chối. Bucket cố định là `C:/ao-cargo-target/aims-ai-ready-iot-backend/x86_64-pc-windows-gnu-<64-char-compatibility-hash>`; SHA-256 dùng project/layout, target GNU, Cargo manifests, Cargo.lock, rust-toolchain pin và `.cargo/config.toml`, không dùng đường dẫn worktree. Vì vậy các QA worktree có cùng compatibility inputs chọn cùng target. Child environment vẫn allowlisted và Cargo luôn chạy với một build job, `--locked` và `--offline` trước khi binary được tin cậy. Cargo fingerprint quyết định dependency artifact nào có thể tái dùng và source nào cần rebuild. Receipt ghi checkout ID, bucket ID, Cargo source SHA-256, Cargo.lock SHA-256, path GNU tương đối và hash của binary đúng dưới `x86_64-pc-windows-gnu/debug/repository-probe.exe`; source, lockfile, path và hash được kiểm lại trước spawn. Shared target không chứng minh code-level incremental reuse hoặc speedup; cần đo riêng trước khi kết luận.

Sau khi lane Cargo/Docker được giải phóng, kiểm tra tuần tự bằng hai worktree Windows sạch có cùng manifests, lockfile, toolchain pin, config và target. Đặt cùng `AIMS_SHARED_CARGO_TARGET_DIR=C:/ao-cargo-target` và `CARGO_BUILD_JOBS=1` cho cả hai lần; không chạy song song. So sánh `cargoCacheBucketId` trong receipt phải giống nhau, `cargoCheckoutId` khác nhau; lưu `cargoSourceSha256` và `binarySha256` cho mỗi lượt. Cả hai phải gọi build locked/offline và xác nhận executable GNU trước spawn. Chỉ báo cáo reuse hoặc cải thiện thời gian sau khi đo trực tiếp.

Chỉ dùng một Cargo/Docker lane cho cả repository probe và integrated auth lab; không chạy hai launcher cùng lúc. Shared cache nằm ngoài run directory, receipt và Docker config; runner không xóa cache. Khi biến opt-in vắng mặt, target tiếp tục nằm trong thư mục disposable của run. Cargo semantics được ghi tại [build cache](https://doc.rust-lang.org/cargo/reference/build-cache.html), [environment variables](https://doc.rust-lang.org/cargo/reference/environment-variables.html) và [cargo build options](https://doc.rust-lang.org/cargo/commands/cargo-build.html). Container có nhãn run, `network=none`, tmpfs, Docker port bindings rỗng và PostgreSQL chỉ mở Unix socket. Migrations nguồn áp theo số, checksum đọc lại từ ledger. Hai workspace và ba tài khoản thuộc run do owner seed. Role probe có PostgreSQL SCRAM và ACL dành riêng cho Template. Binary đọc JSON từ stdin qua pipe riêng, kết nối `127.0.0.1` qua bridge do runner giữ. Relay chạy dưới OS user `nobody`, còn session quản trị cần peer `postgres` trong container.

Exit `0` yêu cầu đủ năm check của binary, đọc lại hai published version và xác nhận device vẫn pin v1, cùng proof cleanup. Receipt JSON ở thư mục temp ghi image, daemon, run/container ID, role OID, cổng, PID đã reap, migration checksums, build identity và trạng thái. Password, key và raw output chỉ tồn tại trong bộ nhớ hoặc pipe. Target run-local và Docker config tạm được dọn khi custody đã xác minh; shared cache không thuộc cleanup này.

Nếu `cleanup` là `retained` hoặc `pending`, giữ receipt và dùng đúng daemon, full container ID, nhãn run, role OID/marker và port từ receipt khi điều tra. Runner dừng khi chưa có bằng chứng sở hữu hoặc teardown. Không chạy lại để thay thế proof của lượt trước. `probe=notRun` cùng `build=passed` chỉ xác nhận build. Phase audit fault, các phase repository khác và HTTP/browser acceptance có test entry point riêng.


## Review follow-up: executable custody and QA287

In this section, `cargoArtifactPath` names Cargo's GNU output; `binaryPath` names the private executable copy.

In shared-cache mode, Cargo still builds with `--locked --offline` into the fixed compatibility bucket. The receipt field `cargoArtifactPath` names the exact `x86_64-pc-windows-gnu/debug/repository-probe.exe` output and `cargoArtifactSha256` hashes it. The runner copies those verified bytes to `repository-probe.exe` directly inside the fresh private run directory; `binaryPath` and `binarySha256` describe that copy, which is the only executable launched. The per-run directory prevents cross-run/worktree reuse, while checkout/source/lock IDs remain in the receipt and are revalidated before spawn. The two hashes must match for each run, and checkout, bucket, source, lock, and target identities are checked before spawn. Before Cargo starts, the runner scans existing bucket descendants without following links and fails closed on any symlink, junction, reparse point, or unreadable directory. The nested SHA path exceeded the legacy Windows path limit in the reported fixture (265 characters), so the executable now sits directly under its fresh run directory. Verified cleanup removes only that exact private executable; it never cleans the shared bucket. Without opt-in, the existing disposable target and cleanup remain unchanged.

After the Cargo/Docker lane is released, run the focused nested-reparse regression from `ops/database`:

```powershell
py -3 -B -E -S -m unittest test_disposable_repository_probe.CargoCachePolicyTests.test_nested_reparse_point_is_rejected_without_following_or_deleting_target
```

For changed-source A/B/A, use one disposable Windows worktree. Keep manifests, Cargo.lock, toolchain, config, and checkout path fixed; save the exact bytes of one included Rust source input as A, change only that input to B, then restore the exact A bytes. Run `py -3 -B -E -S ops/database/run_repository_probe.py --disposable --phase template` once at A, once at B, and once after restoring A, serially with `AIMS_SHARED_CARGO_TARGET_DIR=C:/ao-cargo-target` and `CARGO_BUILD_JOBS=1`. Each invocation must finish with exit 0 and run Cargo locked/offline. Require one bucket ID and checkout ID across the three receipts, source IDs A/B/A with A repeated and B distinct, the exact GNU `cargoArtifactPath`, matching Cargo/executed hashes per invocation, and run-private `binaryPath` values distinct across invocations. Do not infer code-level incremental reuse or speed from this sequence. Never overlap this lane with the Auth runner.
