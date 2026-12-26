# MetaFS M3 Batch 1 — Real Linux (`aarch64-linux-musl`) Docker Verification

- **Commit tested**: `5e7fcb27b7b395d75002573505495261d41d2ea7` (`main`)
- **Build command**: `zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe --prefix /private/tmp/metafs-m3-linux` (repo `zig-out/bin/metafs` left untouched)
- **Binary artifact**: `ELF 64-bit LSB executable, ARM aarch64, version 1 (SYSV), statically linked, with debug_info, not stripped`, `14M` (`zig-out/bin/metafs` unstripped ReleaseSafe)
- **Runtime**: Docker `27.5.1` (`linux/arm64`), `nginx:alpine` ephemeral `--rm` container with `apk add --no-cache git python3 sqlite`
- **Container kernel / tools**: `Linux 6.18.58 #3 SMP Thu Nov 19 05:52:24 UTC 2026 aarch64 Linux`, `git version 2.54.1`, `2` CPUs, `MemTotal: 8018 MiB`, root FS `overlay`

## Results Summary (`--init` run: `8/9 PASS`, `1 REAL BUG FOUND`)

| Check | Result | Key Evidence |
| --- | :---: | --- |
| `version_json` | **PASS** | `{"version":"0.1.0","zig_version":"0.16.0","sqlite_version":"3.55.0"}` |
| `init_and_fs_probe` | **PASS** | `fs_type: "ext4_fallback"`, `cow_capability: "copy_fallback"`, warning `"copy_fallback active: filesystem does not support native block-level CoW"` |
| `create_and_backend` | **FAIL** | **`backend_used: "ficlone"`, `warnings: []`** despite `overlay` FS falling back via `EOPNOTSUPP`/`EINVAL` (see bug below) |
| `linux_proc_meminfo_slot_sizing` | **PASS** | `MemTotal=8018 MiB, MemAvailable=1181 MiB, cpus=2` -> `got_jobs=1` (`expected_max_jobs=1`) |
| `full_lifecycle` | **PASS** | `init` -> `create` -> `diff` (`files_changed=1`) -> `checkpoint` (`seq=1`) -> `fork` -> `rollback` (`hello-linux-v2`) -> `commit` (`refs/heads/metafs/linux-export` = `hello-linux-v2`) |
| `exec_barrier_and_exit_42` | **PASS** | `rc=42`, `barrier_txt="n_ba8535bda21ed90a\|1"` (env + `cwd` + exact exit code passthrough via POSIX launch barrier) |
| `noslot_unpooled_exclusion` | **PASS** | SQLite row `(127, 1798291567110, 133, 1798291567120, 'unpooled')`; live `rm --force` -> `rc=3 ACTIVE_BUILD_LEASE`, `rollback` -> `rc=3 ACTIVE_BUILD_LEASE` |
| `sigkill_pgid_survival_and_proc_stat` | **PASS** (`--init`) | `recorded_pgid_start=1798291569150`, `/proc/<pid>/stat` + `/proc/stat` `btime` expected `1798291569150` (**`diff_ms=0`**); after `SIGKILL` wrapper: `zombie_slots_found=0`, `rm_alive_rc=3`; after killing grandchild + reap: `zombie_slots_reclaimed=1`, `healthy=true` |
| `doctor_orphan_and_single_gc` | **PASS** | `orphan_temp_dirs_removed=1`, single `gc --purge-tombstones` deleted `2` checkpoints + `2` tombstones, `refs/metafs` empty (`""`) |

## Findings & Caveats

### 1. Real Bug — `src/cow/linux.zig:218` reports `backend_used = "ficlone"` on fallback copies
- On Linux `overlay`, `metafs init` probes `fstatfs` and honestly reports `fs_type: "ext4_fallback"`, `cow_capability: "copy_fallback"` with a fallback warning.
- However, `src/cow/linux.zig:217-225` hardcodes `.backend = .linux_ficlone` even when `ficlone()` returns `OPNOTSUPP`/`INVAL` and `cloneDirRecursive` falls back to `copyFileFallbackFromFds` (`stats.fallback_copies > 0`).
- `LinuxFicloneBackend.cloneTreeImpl` (`src/cow/root.zig:225-242`) passes `.backend` through verbatim, so `metafs create` falsely records `backend_used: "ficlone"` with `warnings: []`.
- **Suggested fix**: return `.backend = if (stats.fallback_copies > 0) .copy_fallback else blk: { ... }` (also check `fsInfoFromMagic` when `entries_cloned == 0` so empty fallback repos report `.copy_fallback` accurately), plus a unit test verifying `backend == .copy_fallback` when fallback copies occur.

### 2. Container PID-1 Zombie Caveat (non-`--init` run)
- On the first run **without** `docker run --init`, container PID 1 was `sh -c ...` (which does not reap adopted orphaned children). After `SIGKILL`ing `metafs exec` and later killing the grandchild, the process-group leader `sh` remained `<defunct>` (`State: Z`).
- On Linux, `kill(-pgid, 0)` returns `0` for an unreaped zombie process group, so `doctor --repair` reported `zombie_slots_reclaimed=0` and `rm --force` stayed blocked with `rc=3 ACTIVE_BUILD_LEASE`.
- Re-running with `docker run --init` (tini PID-1 reaping) passed cleanly (`repaired_zombies=1, repaired_healthy=true`).
- **Caveat / future hardening**: in environments where a dead wrapper's child is reparented to a non-reaping PID 1, `isProcessGroupAlive` could treat `'Z'` leaders with no non-zombie members in the group as dead (checking `/proc/<pid>/stat` state field).

### 3. Additional Note
- Repo's `overlay` mount had `MemAvailable=20 MiB` during the first run and `1181 MiB` during the `--init` run (both produced `expected_max_jobs=1` with `cpus=2`).
- Native `zig-out/bin/metafs` on macOS was not modified. Temporary directory `/private/tmp/metafs-m3-linux` was removed after collecting these results.
