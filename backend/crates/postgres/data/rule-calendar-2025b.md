# Rule calendar policy 1

The embedded artifact is generated from the public-domain IANA tzcode and tzdata 2025b release. It records the canonical rule zone offsets, including `UTC`, with no leap-second data. The Windows GNU and Linux GCC 14.3.0 builds of the official `zic` compiler produced the same 1,444,823 bytes. [IANA release and input checksums](https://www.iana.org/time-zones/releases/2025b), [release announcement with SHA-512 values](https://lists.iana.org/hyperkitty/list/tz-announce%40iana.org/thread/6JVHNHLB6I2WAYTQ75L6KEPEQHFXAJK3/).

| Profile field | Value |
| --- | --- |
| Calendar policy version | `1` |
| tzdb version | `2025b` |
| Artifact SHA-256 | `115a3d98ec49864352531fc5fea6786c0015c407f5e6b922d4d2d49649f0d0a7` |
| tzcode archive SHA-512 | `19826b12968c10fc4db7e4b07ba782bfb8590eeebaec6f719d74b92a2e642ab817bd72bceff0015ce52a838edfdb00753b3cd87dd84b35abf2606e5bee445f76` |
| tzdata archive SHA-512 | `7d83741f3cae81fac8131994b43c55b6da7328df18b706e5ee40e9b3212bc506e6f8fc90988b18da424ed59eff69bce593f2783b7b5f18eb483a17aeb94258d6` |

Extract the two verified archives into a temporary directory, run `make zic` on Linux, then run the generator from this repository. The reproducibility check used `gcc@sha256:5e927c284bf55a7dc796262e311a0703344f62f41f5621eb56843111b1d37e15` with `LC_ALL=C`.

```sh
python3 -B ops/database/build_rule_calendar.py --verify /tmp/tzdata2025b.tar.gz /tmp/iana/zic
```

The generator uses slim TZif with explicit transitions across the four-digit date range and two days around either end. It verifies that the UTC offset records from 2500 onward match the complete preceding 400-year Gregorian cycle before storing just that cycle and the earlier history. The resolver verifies the embedded digest before parsing. A future profile should keep this artifact available under its original identifier for existing versions.

For Windows backend validation, use the shared `C:/ao-cargo-target`, `1.99.1-x86_64-pc-windows-gnu`, `--target x86_64-pc-windows-gnu` and `--locked --offline --jobs 2`. Acquire `C:/ao-cargo-target/.cargo-docker.lock` with `FileMode.OpenOrCreate`, `FileAccess.ReadWrite`, and `FileShare.None` for the build, then release it in `finally` before starting an owned fixture.
