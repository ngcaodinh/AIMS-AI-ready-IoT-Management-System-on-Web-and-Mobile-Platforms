# Integrated Auth Lab launcher

Chạy opt-in Auth Lab bằng `auth-lab.exe` của checkout hiện tại trên PostgreSQL disposable. Từ root repository, chế độ mặc định dùng target riêng theo Orchestrator session và checkout:

```powershell
python -B -E -S ops/auth/run_integrated_lab.py --run
```

## Shared Cargo target tùy chọn trên Windows

Chỉ khi cần tái dùng Cargo target giữa các run, đặt biến opt-in đúng root đã duyệt. Runner chỉ nhận `C:/ao-cargo-target`; path khác, relative/UNC path hoặc thành phần symlink/junction/reparse point sẽ bị từ chối trước build. Bucket nằm tại `C:/ao-cargo-target/aims-ai-ready-iot-backend/x86_64-pc-windows-gnu-<64-char-compatibility-hash>`, dùng SHA-256 của project/layout, target GNU, các Cargo manifest, Cargo.lock, rust-toolchain pin và `.cargo/config.toml`. Bucket không phụ thuộc đường dẫn worktree nên các QA worktree có cùng compatibility inputs chọn cùng target.

```powershell
$env:AIMS_SHARED_CARGO_TARGET_DIR = 'C:/ao-cargo-target'
$env:CARGO_BUILD_JOBS = '1'
python -B -E -S ops/auth/run_integrated_lab.py --run
Remove-Item Env:AIMS_SHARED_CARGO_TARGET_DIR
Remove-Item Env:CARGO_BUILD_JOBS
```

Launcher tiếp tục cấp child environment theo allowlist, ghim `CARGO_BUILD_JOBS=1`, và luôn gọi Cargo với `--locked --offline` trước khi dùng binary. Cargo fingerprint quyết định dependency artifact nào có thể tái dùng và source nào cần rebuild. Metadata ghi checkout ID, bucket ID, Cargo source SHA-256, Cargo.lock SHA-256, đường dẫn GNU tương đối và SHA-256 binary; source, lockfile, path và hash được kiểm lại ngay trước khi spawn `auth-lab.exe`. Shared target không chứng minh code-level incremental reuse hoặc speedup; cần đo riêng trước khi đưa ra kết luận. Tham chiếu chính thức: [Cargo build cache](https://doc.rust-lang.org/cargo/reference/build-cache.html), [Cargo environment variables](https://doc.rust-lang.org/cargo/reference/environment-variables.html), [Cargo build options](https://doc.rust-lang.org/cargo/commands/cargo-build.html).

### Kiểm tra tuần tự qua hai worktree

Sau khi lane Cargo/Docker được giải phóng, chạy launcher lần lượt từ hai worktree Windows sạch có cùng Cargo manifests, lockfile, toolchain pin, config và target. Đặt cùng `AIMS_SHARED_CARGO_TARGET_DIR=C:/ao-cargo-target` và `CARGO_BUILD_JOBS=1` cho cả hai lần; không chạy song song. So sánh `cargoCacheBucketId` phải giống nhau, còn `cargoCheckoutId` khác nhau. Ghi lại `cargoSourceSha256` và `binarySha256` của từng lượt; mỗi lượt vẫn phải chạy Cargo locked/offline và kiểm tra binary GNU trước spawn. Chỉ báo cáo reuse hoặc cải thiện thời gian sau khi có phép đo trực tiếp.

Chỉ dùng một Cargo/Docker lane cho cả integrated lab và repository probe; không chạy hai launcher cùng lúc. Shared target nằm ngoài custody/cleanup của PostgreSQL run và runner không xóa nội dung cache. Khi opt-in không được đặt, target mặc định cùng luồng cleanup hiện tại được giữ nguyên. Dùng password lab nhập kín; không đưa credential vào argv hoặc environment.
