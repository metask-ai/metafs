# MetaFS M3 Batch 2 — Release Packaging & Real Linux (`aarch64-linux-musl`) Docker Verification

- **Commit tested (final)**: `cca326d289b04610fe203fd1bd23d4a44c700b10` (`main`, includes Step 2 `9427e47` + `cmdFork` `backend_used` fix `cca326d`)
- **Prior baseline (Batch 1)**: `5e7fcb27b7b395d75002573505495261d41d2ea7` (`8/9 PASS`, `1` real bug in `src/cow/linux.zig:218`, non-`--init` zombie caveat)
- **Build source**: `scripts/build_release.sh` (`ReleaseSafe`, extracted `metafs` directly from `dist/metafs-0.1.0-aarch64-linux-musl.tar.gz`)
- **Binary artifact**: `ELF 64-bit LSB executable, ARM aarch64, version 1 (SYSV), statically linked, with debug_info, not stripped`, `15M` (unstripped ReleaseSafe)
- **Runtime**: Docker `27.5.1` (`linux/arm64`), `nginx:alpine` ephemeral `--rm` containers with `apk add --no-cache -q git python3 sqlite`
- **Container kernel / tools**: `Linux 6.18.58 #3 SMP Thu Nov 19 05:52:24 UTC 2026 aarch64 Linux`, `git version 2.54.1`, `2` CPUs, `MemTotal: 8018 MiB`, root FS `overlay`

## 1. Release Packaging (`scripts/build_release.sh`, `cca326d`)

All three targets built cleanly (`ReleaseSafe`), packaged with `metafs` + `DESIGN.md` + `docs/JSON_SCHEMA_V1.md`, and passed `shasum -a 256 -c SHA256SUMS.txt`. `dist/` was deleted after recording sizes and digests.

| Artifact | Size (bytes) | SHA-256 | `shasum -c` |
| --- | ---: | --- | :---: |
| `metafs-0.1.0-aarch64-macos.tar.gz` | `1,439,595` | `774a9cfc23a372c53a24e94900e6a60396fb5c3a0d417f7afbf989fe85c438e8` | **OK** |
| `metafs-0.1.0-x86_64-linux-musl.tar.gz` | `4,822,873` | `8993795dfd78763b11235e7645a181d12ede29dbdf1471b4f3aacc2efa234b9d` | **OK** |
| `metafs-0.1.0-aarch64-linux-musl.tar.gz` | `4,798,133` | `b8fb5540981c458a61c01e3f1f39ee3520ab93b7e7b6c4c8e298dffef97bd578` | **OK** |
| `SHA256SUMS.txt` | `309` | *(manifest)* | **OK** |

*(Intermediate `9427e47` packaging run also passed `shasum -a 256 -c` before `cca326d` rebuilt the artifacts above: macOS `1,439,385` B `b0663ea0…`, x86_64 `4,821,832` B `46f5423b…`, aarch64 `4,796,499` B `489c9bd4…`.)*

## 2. Linux Docker Matrix (`cca326d` — BOTH `--init` and non-`--init`: `10/10 PASS`)

| Check | Batch 1 (`5e7fcb2`) | Batch 2 `--init` (`PID 1=init`) | Batch 2 non-`--init` (`PID 1=python3`) | Key Evidence (`cca326d`) |
| --- | :---: | :---: | :---: | --- |
| `version_json` | PASS | **PASS** | **PASS** | `{"version":"0.1.0","zig_version":"0.16.0","sqlite_version":"3.55.0"}` |
| `init_and_fs_probe` | PASS | **PASS** | **PASS** | `fs_type: "ext4_fallback"`, `cow_capability: "copy_fallback"`, warning `"copy_fallback active: filesystem does not support native block-level CoW"` |
| `create_and_backend` | **FAIL** (`ficlone`) | **PASS** | **PASS** | `create`, `list`, `status` all report `backend_used: "copy_fallback"`, warning `"copy_fallback used"` |
| `pool_init_dry_run` | *(new)* | **PASS** | **PASS** | `metafs pool init --size 512M --fs btrfs --dry-run --json` exit `0`, `size_bytes: 536870912`, `parent_fs_type: "other"`, `parent_cow_capability: "copy_fallback"`, `dry_run: true`, `mounted: false`, zero image file created |
| `linux_proc_meminfo_slot_sizing` | PASS | **PASS** | **PASS** | `MemAvail=1448 MiB` (`--init`) / `964 MiB` (non-`--init`), `cpus=2` -> `got_jobs=1` |
| `full_lifecycle` | PASS | **PASS** | **PASS** | `init` -> `create` -> `diff` (`1`) -> `checkpoint` (`seq=1`) -> `fork` -> `rollback` (`hello-linux-v2`) -> `commit` (`refs/heads/metafs/linux-export`); **`fork`, `status ws2`, and `list ws2` all report `copy_fallback` + warning `"copy_fallback used"`** |
| `exec_barrier_and_exit_42` | PASS | **PASS** | **PASS** | `rc=42`, `barrier_txt="n_410fbe2ae42ffe2c\|1"` (`--init`) / `"n_8e8f46f3da8af7bc\|1"` (non-`--init`) |
| `noslot_unpooled_exclusion` | PASS | **PASS** | **PASS** | `build_slot_leases` row `lease_mode='unpooled'`; live `rm --force` -> `rc=3 ACTIVE_BUILD_LEASE`, `rollback` -> `rc=3 ACTIVE_BUILD_LEASE` |
| `sigkill_pgid_survival_and_proc_stat` | PASS (`--init` only) | **PASS** | **PASS** | **`diff_ms=0`** both runs; live grandchild keeps `alive_zombie_found=0`; after grandchild killed: `--init` (`leader_state_after="gone"`) and **non-`--init` (`leader_state_after="Z"`, `<defunct>` confirmed via `/proc/93/stat`)** both reclaim cleanly (`repaired_zombies=1, repaired_healthy=true`), subsequent `rm --force` returns `rc=0` |
| `doctor_orphan_and_single_gc` | PASS | **PASS** | **PASS** | `.work.tmp.orphan-check` removed (`orphan_temp_dirs_removed=1`); single `gc --purge-tombstones` deleted `2` checkpoints + `2` tombstones; `refs/metafs` empty (`""`) |

## 3. Defects Found & Closed During Batch 2 Verification

1. **`src/cow/linux.zig:218` hardcoded `.linux_ficlone` on fallback copies** — fixed in `d9c6775` (`selectBackendUsed`), verified on `9427e47` and `cca326d` (`create`/`list`/`status` all report `copy_fallback` + `"copy_fallback used"`).
2. **Non-`--init` unreaped `<defunct>` leader kept `kill(-pgid, 0) == 0`** — fixed in `d9c6775` (`/proc/<pid>/stat` state `'Z'`/`'X'` + `/proc` PGID scan), verified on non-`--init` container (`PID 1=python3`, `leader_pid=93`, `leader_state_after="Z"`, `repaired_zombies=1`, `repaired_healthy=true`).
3. **`docs/JSON_SCHEMA_V1.md` listed Zig enum tag names instead of `dbName()` strings** — caught in Step 2 review, fixed in `9427e47` (`"clonefile" | "ficlone" | "btrfs_subvol" | "copy_fallback"`).
4. **`cmdFork` (`src/cli/commands.zig:1980,2067,2170,2223,2248`) reported `backend_used: "ficlone"` on Linux `overlay`** — caught during `9427e47` Track B Docker run (`full_lifecycle.fork_backend == "ficlone"`), fixed in `cca326d` (probes filesystem + captures `cloneTree` report across live fork, `--copy-build-cache`, and historical dir seeds + calls `updateNodeBackendUsed` + emits `"copy_fallback used"` warning), re-verified in `cca326d` release tarball Docker runs (`--init` and non-`--init`).

## 4. Cleanup & Environment Integrity

- `dist/` removed after recording tarball sizes and SHA-256 digests.
- `/private/tmp/metafs-m3-linux` removed after `cca326d` Docker runs completed.
- Native `zig-out/bin/metafs` on macOS was not overwritten.
- `pool init` real `mkfs.btrfs`/`mount -o loop` execution was not run inside unprivileged `nginx:alpine` (no `btrfs-progs` / `CAP_SYS_ADMIN`); `--dry-run` path and macOS `POOL_LINUX_ONLY` guard are verified.
