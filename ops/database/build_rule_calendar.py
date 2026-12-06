"""Build the pinned FEAT026 offset table from official IANA 2025b sources."""

import argparse
import datetime
import hashlib
import pathlib
import struct
import subprocess
import tarfile
import tempfile


ROOT = pathlib.Path(__file__).resolve().parents[2]
NAMES = ROOT / "backend/crates/domain/src/display-timezones-2025b.txt"
ARTIFACT = ROOT / "backend/crates/postgres/data/rule-calendar-2025b.bin"
ARCHIVE_DIGEST = (
    "7d83741f3cae81fac8131994b43c55b6da7328df18b706e5ee40e9b3212bc506e6f8"
    "fc90988b18da424ed59eff69bce593f2783b7b5f18eb483a17aeb94258d6"
)
SOURCE_FILES = (
    "africa", "antarctica", "asia", "australasia", "europe", "northamerica",
    "southamerica", "etcetera", "backward",
)

# Bao thêm hai ngày quanh miền năm của wire để đổi local sang UTC sát biên.
LOWER = -62167392000
UPPER = 253402473600
CYCLE_START = int(datetime.datetime(2100, 1, 1, tzinfo=datetime.UTC).timestamp())
CYCLE_SECONDS = 146097 * 86400
CYCLE_END = CYCLE_START + CYCLE_SECONDS


def read_offsets(path):
    """Đọc các offset thay đổi từ block TZif 64-bit do zic đã pin sinh."""
    data = path.read_bytes()
    if data[:5] not in (b"TZif2", b"TZif3", b"TZif4"):
        raise ValueError(f"unexpected TZif format: {path.name}")
    utc, standard, leaps, times, types, names = struct.unpack_from(">6I", data, 20)
    block = 44 + times * 5 + types * 6 + names + leaps * 8 + standard + utc
    _, _, leaps, times, types, names = struct.unpack_from(">6I", data, block + 20)
    if leaps or data[-2:] != b"\n\n":
        raise ValueError(f"expected explicit POSIX transitions: {path.name}")
    cursor = block + 44
    instants = struct.unpack_from(f">{times}q", data, cursor)
    cursor += 8 * times
    indices = data[cursor:cursor + times]
    cursor += times
    offsets = [struct.unpack_from(">i", data, cursor + 6 * slot)[0] for slot in range(types)]
    initial = offsets[0]
    changes = []
    for instant, index in zip(instants, indices, strict=True):
        if instant <= LOWER:
            initial = offsets[index]
        elif instant < UPPER and offsets[index] != (changes[-1][1] if changes else initial):
            changes.append((instant, offsets[index]))
    return initial, changes


def encode_zone(name, path):
    """Chỉ nén phần tương lai nếu mọi lần lặp khớp bảng zic đến hết miền hỗ trợ."""
    initial, changes = read_offsets(path)
    history = [(at, offset) for at, offset in changes if at < CYCLE_END]
    cycle = [(at, offset) for at, offset in history if at >= CYCLE_START]
    before_cycle = next(
        (offset for at, offset in reversed(history) if at < CYCLE_START), initial
    )
    if (history[-1][1] if history else initial) != before_cycle:
        raise ValueError(f"non-repeating cycle start offset: {name}")
    future = [(at, offset) for at, offset in changes if at >= CYCLE_END]
    expected = [
        (at + shift, offset)
        for shift in range(CYCLE_SECONDS, UPPER - CYCLE_START, CYCLE_SECONDS)
        for at, offset in cycle
        if at + shift < UPPER
    ]
    if future != expected:
        raise ValueError(f"non-repeating transition sequence: {name}")
    label = name.encode("ascii")
    return (
        struct.pack(">B", len(label)) + label
        + struct.pack(">Hi", len(history), initial)
        + b"".join(struct.pack(">qi", at, offset) for at, offset in history)
    )


def build(archive, zic):
    """Kiểm nguồn IANA và phiên bản compiler trước khi sinh artifact có thứ tự cố định."""
    if hashlib.sha512(archive.read_bytes()).hexdigest() != ARCHIVE_DIGEST:
        raise ValueError("IANA tzdata2025b archive digest mismatch")
    version = subprocess.check_output([zic, "--version"], text=True).strip()
    if version != "zic (tzcode) 2025b":
        raise ValueError(f"expected IANA zic 2025b, got {version}")
    with tempfile.TemporaryDirectory(prefix="aims-calendar-") as target:
        work = pathlib.Path(target)
        with tarfile.open(archive) as source:
            for name in SOURCE_FILES:
                with source.extractfile(name) as file:
                    (work / name).write_bytes(file.read())
        subprocess.run(
            [zic, "-b", "slim", "-r", f"@{LOWER}/@{UPPER}", "-R",
             f"@{UPPER - 1}", "-d", "zoneinfo", *SOURCE_FILES],
            cwd=work,
            check=True,
        )
        names = sorted(NAMES.read_text(encoding="ascii").splitlines())
        return b"AIMSTZ1\0" + struct.pack(">H", len(names)) + b"".join(
            encode_zone(name, work / "zoneinfo" / name) for name in names
        )


def main():
    """Tạo hoặc đối chiếu artifact dùng khi build và công bố digest để kiểm pin."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=pathlib.Path)
    parser.add_argument("zic", type=pathlib.Path)
    parser.add_argument("--verify", action="store_true")
    options = parser.parse_args()
    result = build(options.archive.resolve(), options.zic.resolve())
    if options.verify:
        if ARTIFACT.read_bytes() != result:
            parser.error("compiled artifact differs from repository")
    else:
        ARTIFACT.parent.mkdir(parents=True, exist_ok=True)
        ARTIFACT.write_bytes(result)
    print(f"tzdb 2025b {len(result)} bytes SHA-256 {hashlib.sha256(result).hexdigest()}")


if __name__ == "__main__":
    main()
