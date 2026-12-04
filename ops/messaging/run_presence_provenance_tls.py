"""Kiểm QoS của callback hello trong đúng một broker TLS dùng dữ liệu giả."""

import hashlib
from pathlib import Path
import tempfile

from run_device_acl_tls import configure_tls, generate_certificates
from run_presence_provenance import ProvenanceLab, build_plugin, check_qos_delivery, verify_runtime_image


# Kết hợp TLS với callback nguyên bản sau DynSec, chỉ quan sát hướng publish hello của fixture.
def run_provenance_tls():
    verify_runtime_image()
    with tempfile.TemporaryDirectory(prefix="presence-provenance-tls-") as directory:
        workspace = Path(directory)
        plugin = build_plugin(workspace)
        print(f"Fixture plugin SHA-256: {hashlib.sha256(plugin.read_bytes()).hexdigest()}")
        lab = ProvenanceLab(plugin)
        configure_tls(lab, generate_certificates(workspace))
        profile = workspace / "presence-tls.conf"
        # Nạp callback sau Dynamic Security, giữ nguyên listener và các tùy chọn TLS từ lab.
        profile.write_text(lab.profile.read_text(encoding="utf-8") + "\nplugin /presence_provenance.so\n",
                           encoding="utf-8")
        lab.profile = profile
        try:
            check_qos_delivery(lab)
            print("PASS hello QoS callback and subscriber controls over verified TLS")
        finally:
            lab.close()
            print(f"PASS owned TLS callback container cleanup: {lab.container_id}")


if __name__ == "__main__":
    run_provenance_tls()
