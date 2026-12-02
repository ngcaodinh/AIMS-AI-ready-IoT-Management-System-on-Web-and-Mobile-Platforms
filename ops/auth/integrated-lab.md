# Integrated Auth Lab launcher

Chạy opt-in Auth Lab bằng `auth-lab.exe` của checkout hiện tại trên PostgreSQL disposable. Từ root repository, chế độ mặc định dùng target riêng theo Orchestrator session và checkout:

```powershell
python -B -E -S ops/auth/run_integrated_lab.py --run
```

## Shared Cargo target tùy chọn trên Windows

Chỉ khi cần tái dùng Cargo target giữa các run, đặt biến opt-in đúng root đã duyệt. Runner chỉ nhận `C:/ao-cargo-target`; path khác, relative/UNC path hoặc root có symlink/junction/reparse point sẽ bị từ chối trước build. Runner tạo child directory theo SHA-256 của đường dẫn backend checkout đã chuẩn hóa, vì vậy mỗi checkout giữ Cargo identity riêng.

```powershell
$env:AIMS_SHARED_CARGO_TARGET_DIR = 'C:/ao-cargo-target'
$env:CARGO_BUILD_JOBS = '1'
python -B -E -S ops/auth/run_integrated_lab.py --run
Remove-Item Env:AIMS_SHARED_CARGO_TARGET_DIR
Remove-Item Env:CARGO_BUILD_JOBS
```

Launcher tiếp tục cấp child environment theo allowlist, ghim `CARGO_BUILD_JOBS=1`, và chạy Cargo với `--locked --offline`. Cargo kiểm fingerprint source của checkout trên mỗi build; metadata build công bố checkout ID, Cargo.lock SHA-256, đường dẫn GNU tương đối và SHA-256 binary. Path và hash được kiểm lại ngay trước khi spawn `auth-lab.exe`. Tham chiếu chính thức: [Cargo build cache](https://doc.rust-lang.org/cargo/reference/build-cache.html), [Cargo environment variables](https://doc.rust-lang.org/cargo/reference/environment-variables.html), [Cargo build options](https://doc.rust-lang.org/cargo/commands/cargo-build.html).

Chỉ dùng một Cargo/Docker lane cho cả integrated lab và repository probe; không chạy hai launcher cùng lúc. Shared target nằm ngoài custody/cleanup của PostgreSQL run và runner không xóa nội dung cache. Khi opt-in không được đặt, target mặc định cùng luồng cleanup hiện tại được giữ nguyên. Dùng password lab nhập kín; không đưa credential vào argv hoặc environment.
