# Integrated Auth Lab launcher

Chạy `auth-lab.exe` của checkout hiện tại trên PostgreSQL disposable. Target mặc định vẫn riêng theo Orchestrator session và checkout.

## Interactive manual session

Lệnh này mở một lab để dùng thủ công và cố ý chờ backend chạy. `run_local.py --integrated-lab --verify` nếu không kèm bounded smoke mode cũng đi vào interactive wait; không dùng hai dạng này làm QA command cần tự kết thúc.

```powershell
python -B -E -S ops/auth/run_integrated_lab.py --run
```

## Bounded denial-smoke QA

Cho QA cần kết quả hữu hạn và cleanup có proof, dùng bounded denial-smoke qua entrypoint được hỗ trợ:

```powershell
py -3 -B -E -S ops/auth/run_local.py --integrated-lab --verify --denial-smoke --port 3000
```

Exit code `0` yêu cầu denial HTTP matrix, runtime ACL verification, backend stop, role/bridge/port cleanup và marker `PASS INTEGRATED_LAB_DENIAL_SMOKE AND OWNED_CLEANUP_VERIFIED`. Scope này không chạy browser Picker/Workbench hoặc write-acceptance template/device.

## Shared Cargo target tùy chọn trên Windows

Chỉ khi cần tái dùng Cargo target giữa các run, đặt biến opt-in đúng root đã duyệt. Runner chỉ nhận `C:/ao-cargo-target`; path khác, relative/UNC path hoặc thành phần symlink/junction/reparse point sẽ bị từ chối trước build. Bucket nằm tại `C:/ao-cargo-target/aims-ai-ready-iot-backend/x86_64-pc-windows-gnu-<64-char-compatibility-hash>`, dùng SHA-256 của project/layout, target GNU, các Cargo manifest, Cargo.lock, rust-toolchain pin và `.cargo/config.toml`. Bucket không phụ thuộc đường dẫn worktree nên các QA worktree có cùng compatibility inputs chọn cùng target.

```powershell
$env:AIMS_SHARED_CARGO_TARGET_DIR = 'C:/ao-cargo-target'
$env:CARGO_BUILD_JOBS = '1'
py -3 -B -E -S ops/auth/run_local.py --integrated-lab --verify --denial-smoke --port 3000
Remove-Item Env:AIMS_SHARED_CARGO_TARGET_DIR
Remove-Item Env:CARGO_BUILD_JOBS
```

Launcher tiếp tục cấp child environment theo allowlist, ghim `CARGO_BUILD_JOBS=1`, và luôn gọi Cargo với `--locked --offline` trước khi dùng binary. Cargo fingerprint quyết định dependency artifact nào có thể tái dùng và source nào cần rebuild. Metadata ghi checkout ID, bucket ID, Cargo source SHA-256, Cargo.lock SHA-256, đường dẫn GNU tương đối và SHA-256 binary; source, lockfile, path và hash được kiểm lại ngay trước khi spawn `auth-lab.exe`. Shared target không chứng minh code-level incremental reuse hoặc speedup; cần đo riêng trước khi đưa ra kết luận. Tham chiếu chính thức: [Cargo build cache](https://doc.rust-lang.org/cargo/reference/build-cache.html), [Cargo environment variables](https://doc.rust-lang.org/cargo/reference/environment-variables.html), [Cargo build options](https://doc.rust-lang.org/cargo/commands/cargo-build.html).

### Kiểm tra tuần tự qua hai worktree

Sau khi lane Cargo/Docker được giải phóng, chạy bounded denial-smoke command ở trên lần lượt từ hai worktree Windows sạch có cùng Cargo manifests, lockfile, toolchain pin, config và target. Đặt cùng `AIMS_SHARED_CARGO_TARGET_DIR=C:/ao-cargo-target` và `CARGO_BUILD_JOBS=1` cho cả hai lần; không chạy song song. So sánh `cargoCacheBucketId` phải giống nhau, còn `cargoCheckoutId` khác nhau. Ghi lại `cargoSourceSha256` và `binarySha256` của từng lượt; mỗi lượt vẫn phải chạy Cargo locked/offline và kiểm tra binary GNU trước spawn. Chỉ báo cáo reuse hoặc cải thiện thời gian sau khi có phép đo trực tiếp.

Chỉ dùng một Cargo/Docker lane cho cả integrated lab và repository probe; không chạy hai launcher cùng lúc. Shared target nằm ngoài custody/cleanup của PostgreSQL run và runner không xóa nội dung cache. Khi opt-in không được đặt, target mặc định cùng luồng cleanup hiện tại được giữ nguyên. Dùng password lab nhập kín; không đưa credential vào argv hoặc environment.


## Review follow-up: executable custody and QA287

In this section, `cargoArtifactPath` names Cargo's GNU output; `binaryPath` names the private executable copy.

In shared-cache mode, Cargo still builds with `--locked --offline` into the fixed compatibility bucket. `cargoArtifactPath` names the exact `x86_64-pc-windows-gnu/debug/auth-lab.exe` output and `cargoArtifactSha256` hashes it. The runner copies those verified bytes to `auth-lab.exe` directly inside a fresh, private run directory; `binaryPath` and `binarySha256` describe that copy, which is the only executable launched. The per-run directory prevents cross-run/worktree reuse, while checkout/source/lock IDs remain in build metadata and are revalidated before spawn. The two hashes must match for each run. Before Cargo starts, the runner scans existing bucket descendants without following links and fails closed on any symlink, junction, reparse point, or unreadable directory. The shared bucket is never cleaned. With opt-in absent, the prior target and cleanup path remains in effect.

After the Cargo/Docker lane is released, first run the focused nested-reparse regression from `ops/auth/tests`:

```powershell
py -3 -B -E -S -m unittest test_integrated_lab.IntegratedBuildEnvironmentTests.test_nested_reparse_point_is_rejected_without_following_or_deleting_target
```

For changed-source A/B/A, use one disposable Windows worktree. Keep manifests, Cargo.lock, toolchain, config, and checkout path fixed; save the exact bytes of one included Rust source input as A, change only that input to B, then restore the exact A bytes. Run the bounded denial-smoke command once at A, once at B, and once after restoring A, serially with `AIMS_SHARED_CARGO_TARGET_DIR=C:/ao-cargo-target` and `CARGO_BUILD_JOBS=1`. Each invocation must exit 0 and run Cargo locked/offline. Require one bucket ID and checkout ID across the three logs, source IDs A/B/A with A repeated and B distinct, the exact GNU `cargoArtifactPath`, and matching Cargo/executed binary hashes per invocation. `binaryPath` must name the run-private executable; the receipt checkout/source/lock identities must match the current worktree before spawn. Do not infer code-level incremental reuse or speed from this sequence. Never overlap this lane with the repository probe.
