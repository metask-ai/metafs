# MetaFS Linux (`aarch64-linux-musl`) E2E & Release Packaging Report

> **Linux Support Status: `btrfs` / `xfs (reflink=1)` Production-ready (native kernel verified on Ubuntu 22.04 `x86_64`) · `ext4`/`overlay` Preview (`copy_fallback`)**
> Native `btrfs` and `xfs (reflink=1)` `FICLONE` block-level CoW, real loopback `metafs pool init`, physical space sharing, anti-stale rollback (`cpp` & `rust`), `SIGKILL` zombie PGID reclaim, and `10k` BEFORE/AFTER concurrency benchmarks all passed **`12/12` (`6/6` each)** on `linux-x86_64-host` (`linux-x86_64-host`, kernel `6.8.0-101-generic`). `ext4`/`overlay` `copy_fallback` mode remains **Preview** (verified `12/12` in `linux/arm64` Docker with both `--init` and non-`--init` PID 1). `btrfs_subvol` and `bcachefs` remain unverified.

- **Commit tested**: `fb2e333646a698e292105b10302fd1a0b8cb34ab` (`main`, `git_commit` embedded as `fb2e333646a6`)
- **Reproduce**:
  ```bash
  ./scripts/build_release.sh --allow-dirty
  python3 -B bench/run_linux_e2e.py
  ```
- **Raw dataset**: [results_m3_linux.json](results_m3_linux.json)
- **Script**: [run_linux_e2e.py](run_linux_e2e.py) (stdlib-only Python 3.9+, extracts `metafs` directly from `dist/metafs-0.1.0-aarch64-linux-musl.tar.gz`)
- **Runtime**: Docker `27.5.1` (`linux/arm64`), `nginx:alpine` ephemeral `--rm` containers with `apk add --no-cache -q git python3 sqlite`
- **Container kernel / tools**: `Linux 6.18.58 #3 SMP Thu Nov 19 05:52:24 UTC 2026 aarch64 Linux`, `git version 2.54.1`, `2` CPUs, `MemTotal: 8018 MiB`, root FS `overlay`

## 1. Release Packaging (`scripts/build_release.sh --allow-dirty` on `fb2e333`)

All three targets built cleanly in `ReleaseSafe` with `-Dgit-commit=fb2e333646a6` and `COPYFILE_DISABLE=1`. Every tarball contains strictly: `metafs`, `LICENSE`, `README.md`, `CHANGELOG.md`, `DESIGN.md`, `docs/JSON_SCHEMA_V1.md` (zero `._*` AppleDouble entries). `shasum -a 256 -c dist/SHA256SUMS.txt` passed for all three archives.

> Final signed/published release digests will be generated from the clean tagged commit via `./scripts/build_release.sh --check-tag` at tag `v0.1.0`. The digests below correspond strictly to the current `dist/` build from `fb2e333`.

| Artifact | Size (bytes) | SHA-256 | `shasum -c` |
| --- | ---: | --- | :---: |
| `metafs-0.1.0-aarch64-macos.tar.gz` | `1,464,493` | `67941354c0ffb9a95ebd67e42e90c3b00b3654a49655c3b255e35aa3b78f5b24` | **OK** |
| `metafs-0.1.0-x86_64-linux-musl.tar.gz` | `4,898,586` | `85dc0ef9b068c85cc7d946a5da5b28120fb61fc1d436d7dba7a5fef3194805cc` | **OK** |
| `metafs-0.1.0-aarch64-linux-musl.tar.gz` | `4,882,972` | `de5471bb19eaa201e9a6fccd0c0f46485d280b9510863fa357a858a5ea711959` | **OK** |
| Extracted `aarch64-linux-musl` `metafs` binary | `15,709,184` | `6b65d3a846144e2b49d7e4a7bed6fb5410d0277abd8bc80ceb0209729eed61f2` | *(extracted & run)* |
| `SHA256SUMS.txt` | `309` | *(manifest)* | **OK** |

## 2. Linux Docker Matrix (`fb2e333` — `--init`: `12/12 PASS`, non-`--init`: `12/12 PASS`)

| Check | `--init` (`PID 1=init`) | non-`--init` (`PID 1=python3`) | Key Evidence (`fb2e333`) |
| --- | :---: | :---: | --- |
| `version_json` | **PASS** | **PASS** | `{"version":"0.1.0","git_commit":"fb2e333646a6","zig_version":"0.16.0","sqlite_version":"3.55.0"}` |
| `init_and_fs_probe` | **PASS** | **PASS** | `fs_type: "ext4_fallback"`, `cow_capability: "copy_fallback"`, warning `"copy_fallback active: filesystem does not support native block-level CoW"` |
| `create_and_backend` | **PASS** | **PASS** | `create`, `list`, and `status` all report `backend_used: "copy_fallback"`, warning `"copy_fallback used"` |
| `pool_init_checks` | **PASS** | **PASS** | Valid `--dry-run` exit `0` (`size_bytes: 536870912`, `parent_fs_type: "other"`, `parent_cow_capability: "copy_fallback"`, `dry_run: true`, `mounted: false`, zero image created); `--path /`, `--path /tmp/..`, symlink parent, and symlink mount path all exit `2` `INVALID_PATH`; non-empty dir under `0o700` parent w/ fake `mkfs.btrfs` stub exits `3` `POOL_DIR_NOT_EMPTY` (`mkfs_stub_called: false`, `non_empty_img_created: false`) |
| `pool_untrusted_parent` | **PASS** | **PASS** | `0o777` non-sticky parent dir exits `2` `UNTRUSTED_PARENT_DIR` (`mkfs_stub_called: false`, `img_created: false`) |
| `pool_private_staging_linkat` | **PASS** | **PASS** | `0o700` parent dir: fake `mkfs.btrfs` ran inside `.metafs-pool-stage-*` (`mode: "0o700"`, `argv[1:] == ["-f", "./image.img"]`), `linkat` published `pool.img` (`268,435,456` B), `leftover_stages: []`, `mount -o loop` exited `5` `MOUNT_PERMISSION_REQUIRED` |
| `linux_proc_meminfo_slot_sizing` | **PASS** | **PASS** | `MemAvail=668 MiB` (`--init`) / `642 MiB` (non-`--init`), `cpus=2` -> `got_jobs=1` |
| `full_lifecycle` | **PASS** | **PASS** | `init` -> `create` -> `diff` (`1`) -> `checkpoint` (`seq=1`) -> `fork` -> `rollback` (`hello-linux-v2`) -> `commit` (`refs/heads/metafs/linux-export`); `fork`, `status ws2`, and `list ws2` all report `copy_fallback` + warning `"copy_fallback used"` |
| `exec_barrier_and_exit_42` | **PASS** | **PASS** | `rc=42`, `barrier_txt="n_eace9702fc13d837\|1"` (`--init`) / `"n_70232f635aec330f\|1"` (non-`--init`) |
| `noslot_unpooled_exclusion` | **PASS** | **PASS** | `build_slot_leases` row `lease_mode='unpooled'`; live `rm --force` -> `rc=3 ACTIVE_BUILD_LEASE`, `rollback` -> `rc=3 ACTIVE_BUILD_LEASE` |
| `sigkill_pgid_survival_and_proc_stat` | **PASS** | **PASS** | `isLeaseRecordAlive` (`isHolderPidAlive` OR `isHolderPgidAlive`) + `getdents64` `/proc` scan + `diff_ms=0` both runs; live grandchild keeps `alive_zombie_found=0` and blocks `rm --force` (`rc=3`); after grandchild killed: `--init` (`leader_pid=107`, `leader_state_after="gone"`) and non-`--init` (`leader_pid=106`, `leader_state_after="Z"` confirmed via `/proc/106/stat`) both reclaim cleanly (`repaired_zombies=1, repaired_healthy=true`), subsequent `rm --force` returns `rc=0` |
| `doctor_orphan_and_single_gc` | **PASS** | **PASS** | `.work.tmp.orphan-check` removed (`orphan_temp_dirs_removed=1`); single `gc --purge-tombstones --purge-warm-cache --json` returns `purge_warm_cache: true`, `tombstones_purged: 2`, `warm_caches_purged: 0`, `checkpoints_deleted: 2`, `refs/metafs` empty (`""`) |

## 3. Native Linux `btrfs` & `xfs (reflink=1)` Verification (`linux-x86_64-host`, `12/12 PASS`)

- **Commits tested**: baseline `0bec2dd` vs candidate `0770ef1` (`src/` unchanged through `a71aed4`); harness `a71aed4` (from `f3eb95b`)
- **Local & Docker re-verification on `0770ef1`**: `zig build test --summary all` **`19/19` steps, `138/138` tests PASS** (`0` leaks, `E2E 12` clean); Docker `aarch64` `bench/run_linux_e2e.py` **`12/12 PASS`** (`--init` and non-`--init`).
- **Host / Kernel / Tools**: `linux-x86_64-host` (`linux-x86_64-host`), Ubuntu 22.04 `x86_64`, `Linux 6.8.0-101-generic`, `8` CPUs, `31 GiB` RAM, `git version 2.34.1`, `btrfs-progs v5.16.2`, `mkfs.xfs version 5.13.0`, `/usr/bin/g++`, `rust` (`cargo`/`rustc`), `zig 0.15.2` (skipped; MetaFS anti-stale check requires exact `0.16.0`)
- **Raw dataset**: [results_linux_reflink.json](results_linux_reflink.json) (`all_passed: true`, `warnings: []`, `NO_LEAKED_MOUNTS`, `NO_LEAKED_LOOPS`)
- **Script**: [run_linux_reflink_e2e.py](run_linux_reflink_e2e.py) (stdlib-only Python 3.9+, `--fs btrfs,xfs --rounds 5`)
- **Reproduce**:
  ```bash
  python3 -B bench/run_linux_reflink_e2e.py \
    --bin /path/to/metafs-new \
    --baseline-bin /path/to/metafs-baseline \
    --fs btrfs,xfs --rounds 5 \
    --output bench/results_linux_reflink.json
  ```

### 3.1 Functional, Pool Init, Space Sharing, Anti-Stale & Crash Recovery (`6/6` each)

| Test | `btrfs` | `xfs (reflink=1)` | Key Evidence |
| --- | :---: | :---: | --- |
| `test_1_full_lifecycle` | **PASS** (`0.26 s`) | **PASS** (`0.22 s`) | `fs_type`: `btrfs` / `xfs_reflink`, `cow_capability: "ficlone"`, `ws1` `used_method_b: true`; 3-level fork (`ws1 -> ws2 -> ws3`), `rm ws2 --force` keeps tombstone (`is_tombstone_placeholder: true`), `ws3` stays rw, `fork ws2 ws4 --at ckpt-1` returns `seed_origin: "ancestor_fallback"` + `backend_used: "ficlone"` + `.env.local` restored; `rollback`, `commit`, host untouched, single `gc` -> `0` `refs/metafs` |
| `test_2_pool_init_e2e` | **PASS** (`0.19 s`) | **PASS** (`0.16 s`) | Real `metafs pool init --size 512M` under root-owned `0700` parent (`/tmp/...`); XFS `commands` contains `mkfs.xfs -m reflink=1 -f`; distinct `st_dev` (`2050` vs `153`/`1793`); `init` and `create` return `rc=5 EXDEV_CROSS_FS` without flag; `--allow-cross-fs-copy` ingests via `copy_fallback`; in-pool `fork ws-in ws-fork` runs **`ficlone`**; `0` `refs/metafs` |
| `test_3_physical_block_sharing` (`40 × 1 MiB` random × `5` = `200 MiB` logical) | **PASS** (`2.28 s`) | **PASS** (`2.18 s`) | `statvfs` physical delta: **`btrfs` `249,856 B` (`0.006×` single logical)** · **`xfs` `159,744 B` (`0.0038×` single logical)** vs `du -sb` `209,719,600 B` (`btrfs`) / `209,735,680 B` (`xfs`) and `du -B1` `209,715,200 B` (`btrfs`) / `209,735,680 B` (`xfs`); all `5/5` `ficlone`, `0` `refs/metafs` |
| `test_4_anti_stale` | **PASS** (`2.06 s`) | **PASS** (`1.93 s`) | `cpp` (`/usr/bin/g++` + CMake + Ninja) & `rust` (`cargo build --offline`) both pass `equal_timestamp` and `future_artifact_mtime` (`+120 s` clamped & bumped) -> fresh `V1_BASE:OK` / `RUST_V1_BASE:OK` (`zig=0.15.2` skipped) |
| `test_5_sigkill_recovery` | **PASS** (`0.49 s`) | **PASS** (`0.47 s`) | `pgid_start_time_ms` drift `diff_ms=0`; live grandchild keeps `alive_zombie_found=0` and blocks `rm --force` (`rc=3 ACTIVE_BUILD_LEASE`); after grandchild kill (`leader_state_after="gone"` under PID 1), `doctor --repair` reclaims `zombie_slots_reclaimed=1`, `healthy=true`; subsequent `rm` + `gc` clean |

### 3.2 `10k`-File `create` Latency (`0bec2dd` vs `0770ef1`) & `10×` Concurrent Space Reuse

Synthetic repo: `100` subdirs × `100` files (`src_count=10,000`, `cloned_count=10,003`, `single_logical_bytes=51,061,100` / `48.70 MiB`, `--adapters cpp`, `25 MiB` `build/` excluded, `rounds=5`).

| Filesystem | Sequential Baseline `0bec2dd` (med / P95) | Sequential Candidate `0770ef1` (med / P95) | Speedup (wall / internal) | `10×` Concurrent Wall | Concurrent Result & Space Accounting |
| --- | --- | --- | --- | ---: | --- |
| **`btrfs`** | wall `405.368` / `411.064 ms` · int `400.0` / `409.2 ms` | wall **`286.386`** / `324.582 ms` · int **`284.0`** / `321.6 ms` | **`1.415×`** / **`1.408×`** | **`2,405.66 ms`** | `10/10 ok`, `10/10 ficlone`, `0 SQLITE_BUSY`, `0` refs left · `btrfs` `Data,single`: **`+8,847,360 B` (`0.1733×`)** (~9 KiB above `10 × 883,834 B = 8,838,340 B` Git `index` files) · `Metadata,DUP` (`2×`): `+53,624,832 B` logical (`+107,249,664 B` physical) · raw `statvfs` **`116,097,024 B` (`2.2737×`, `target_ratio_lt_1_5x=false`)** · `du -sb` `513,356,960 B` / `du -B1` `682,065,920 B` · `filefrag` **`20/20 shared`** (`0` inline, `0` non-shared) |
| **`xfs (reflink=1)`** | wall `237.987` / `779.549 ms` *(sample 0 outlier `912.354 ms`)* · int `236.0` / `776.2 ms` | wall **`111.237`** / `119.488 ms` · int **`109.0`** / `117.4 ms` | **`2.139×`** / **`2.165×`** | **`5,743.88 ms`** | `10/10 ok`, `10/10 ficlone`, `0 SQLITE_BUSY`, `0` refs left · raw `statvfs` **`68,665,344 B` (`1.3448× < 1.5×`, PASS)** · `du -sb` `514,748,660 B` / `du -B1` `690,298,880 B` |

*Honest caveats observed on native loopback:*
- **`btrfs` `Metadata, DUP` amplification:** default `mkfs.btrfs` on a single loopback device replicates metadata `2×` (`DUP`). Cloning `100,000` tiny `~5 KiB` inodes adds `53,624,832 B` (`51.14 MiB`) logical metadata = `107,249,664 B` (`102.28 MiB`) physical metadata even with near-zero data duplication (`8,847,360 B + 2 × 53,624,832 B = 116,097,024 B`, matching `statvfs` to the exact byte). Operators creating dedicated `btrfs` loopback pools for small-file monorepos should expect `Metadata, DUP` overhead unless formatting with `-m single`.
- **`xfs` `10×` concurrent wall latency on loopback:** `10×` concurrent `10k create` completed in `5.74 s` on the `1 GiB` loopback `xfs` image (vs `2.41 s` on `btrfs`), despite single-threaded `xfs` being faster (`111.24 ms` vs `286.39 ms` median). This reflects loopback/XFS AG/metadata lock contention under 10 simultaneous directory-tree creates, not `copy_fallback`.
- **CI note:** `.github/workflows/ci.yml` (`linux-reflink-smoke`) runs `bench/run_linux_reflink_e2e.py --fs btrfs,xfs --rounds 3` and uploads `/tmp/linux_reflink_results.json`.

## 4. Remaining Unverified Paths / Preview Limitations

- **`ext4` / `overlay` (`copy_fallback`)** remains **Preview** — no block-level CoW; verified `12/12` in Docker (`--init` and non-`--init`).
- **`btrfs_subvol` and `bcachefs`** capability paths remain **unverified** on native kernels.
- **Zig anti-stale on `linux-x86_64-host`** was skipped because `linux-x86_64-host` has Zig `0.15.2` installed (MetaFS requires exact `0.16.0`); macOS `zig 0.16.0` anti-stale is covered in [RESULTS_M3_SCALE.md](RESULTS_M3_SCALE.md).
