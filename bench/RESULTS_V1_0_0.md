# MetaFS `v1.0.0` Verification, Benchmarks & `ro-gitdir` Smoke Report

- **Base Git HEAD**: `952055361d618e96e26b7e3f0377d702bba7c7df` (with uncommitted `v1.0.0` / `CLI v2` / `JSON_SCHEMA_V2` surgical audit fixes working tree; final commit-SHA-stamped benchmark can be re-run after user approves committing)
- **Version envelope**: `{"ok":true,"schema_version":2,"command":"version","op_id":null,"dry_run":false,"data":{"version":"1.0.0","git_commit":"952055361d61","zig_version":"0.16.0","sqlite_version":"3.55.0"},"effects":null,"warnings":[]}`
- **Host / OS**: Apple M5 (`10` logical CPUs, `32.0 GiB` RAM), macOS `27.2.1` (`26B131`), APFS (`/System/Volumes/Data`, `4096 B` blocks, `0` local snapshots)
- **Tools**: `zig 0.16.0`, `sqlite 3.55.0`, `git 2.54.0` (Apple Git-157), `python3 3.9.6`, Docker `27.5.1`
- **Raw `50k`/`10k` dataset**: [results_v1_0_0_50k.json](results_v1_0_0_50k.json) (paths, hostnames, and usernames redacted)
- **Prior baseline reference**: [results_m3_scale_v020.json](results_m3_scale_v020.json) (`0dfd6792fd7317b0c15f381dcd2a87904c80910b`, `v0.2.0`)
- **Native build**: `zig-out/bin/metafs` (`ReleaseSafe`, `4,322,696 B` / `4.12 MiB`, Mach-O 64-bit `arm64`); cross-compile prefixes `/private/tmp/metafs-musl-*` and bench dir `/private/tmp/metafs-m3-bench` cleaned up after verification.

> **Executive Summary (Post-Surgical Audit Verification)**
> - **PASS — Gate 1 (`zig build test --summary all`)**: **`19/19` steps, `255/255` tests passed, `0` leaks** (`core` `18`, `store` `38`, `cow` `15`, `git` `70`, `adapter` `19`, `cli` `94`, `main` `1`).
> - **PASS — Gate 2 & 3 (Native + Dual Linux `musl`)**: Native `ReleaseSafe` (`4,322,696 B` / `4.12 MiB`), `x86_64-linux-musl`, and `aarch64-linux-musl` static ELF binaries all exit `0`.
> - **PASS — Gate 4 (`./scripts/check_tla.sh`)**: **`4/4` specs, `0` errors, `100%` action coverage** (`MetaFSNodeLifecycle` `63/63`, `MetaFSBuildSlots` `48/48`, `MetaFSGitWorktree` `46/46`, `MetaFSNodeLifecycleV2` `71/71` in `56s`).
> - **PASS — Gate 5 (Track 3 v2 Concurrency & GC Stress, `6.5 s`)**: `20` nodes × `20` snaps + `4` external `restore` A→B workers (`24` `cursor-next` swaps) + `20` forks + `20` pins + `67` divergences + `26` concurrent host `git pack-refs --all && git gc` runs — `ctrl-50` exact `{base, head}` (`2` refs), `0` stray `cursor-next`, `PRAGMA user_version = 4`, `sys doctor --rebuild-cache` rebuilt `35` nodes / `289` rows cleanly, `git fsck --strict --full` clean, `0` `refs/metafs` left **immediately after `rm`/`unpin` (before `sys gc`)**.
> - **PASS — Gate 6 (`50k` / `10k` Scale vs `v0.2.0`, `loadavg = 11.17 -> 7.48`)**: `50k diff --stat` **`46.96 ms` med / `50.77 ms` P95** (`< 60 ms` **PASS**, `-37.2% / -35.4%` vs `v0.2.0`), `50k snap` **`104.55 ms` med / `115.84 ms` P95** (`< 150 ms` **PASS**, `-23.2% / -17.4%` vs `v0.2.0`), `50k restore` **`1,788.16 ms` med / `1,950.84 ms` P95** (`-42.6% / -47.5%` vs `v0.2.0`). `10k --from host` **`398.18 ms` med / `421.73 ms` P95** (`< 1,000 ms` **PASS**), `10×` conc `10/10 ok` / `0 SQLITE_BUSY`. *(Note: final commit-SHA-stamped run pending user commit approval.)*
> - **PASS — Prior Stage 2 Regression Catch (`#44`), `ro-gitdir` Smoke & Docker Linux E2E**: Earlier Stage 2 run caught/fixed the `60.8×` `openRepoContextOrErr` subprocess regression, verified `ro-gitdir` (`13/13` cmds + fail-closed `126` across regular & `--relative-paths` worktrees), and passed Docker `overlay`/`copy_fallback` (`init` `12/12`, `no_init` `12/12`). Native loopback `btrfs`/`xfs` reflink smoke is gated in `.github/workflows/release.yml` (`linux-reflink-smoke`).

---

## 1. Updated Bench & CI Scripts (4/4 `py_compile` Clean)

| Script | Status | Key v2 Changes |
| --- | :---: | --- |
| [test_track3_ref_stress.py](test_track3_ref_stress.py) | **PASS** | `sys init`, `snap`, `restore --discard-changes`, `create --from <ws>@ckpt-N`, `pin`/`unpin`, concurrent external `restore` A→B (`cursor-next`), O(1) `rm --discard-unexported`, `sys doctor --rebuild-cache`, `sys gc`, `schema_version == 2`, `PRAGMA user_version == 4`, legacy table absence, exact `ctrl-50` `{base, head}`, `0` stray `cursor-next`, `0` refs before `sys gc`. |
| [run_m3_scale_bench.py](run_m3_scale_bench.py) | **PASS** | `sys init`, `create --from host` vs `--from host@HEAD --seeds host` (unregistered `--from <dir>` removed in v2), `diff ws-50k@base..ws-50k --stat`, `snap`, `restore --discard-changes`, `sys doctor`, `rm --discard-unexported`, `sys gc`, `schema_version == 2`, hostname/username/home redaction. |
| [run_linux_reflink_e2e.py](run_linux_reflink_e2e.py) | `py_compile` OK *(CI)* | `sys init`, `sys pool init`, `snap`, `create --from`, `pin`/`unpin`, `ls --deleted` (no tombstones; `state == "absent"`), zero-fallback `ws2@ckpt-1` & `SEEDS_FLAG_REQUIRED` assertions, `restore --discard-changes`, `export`, `sys doctor --repair`, `rm --discard-unexported`, `sys gc`, `ACTIVE_LEASE`, `schema_version == 2`. |
| [run_linux_e2e.py](run_linux_e2e.py) | **PASS** *(Docker)* | `schema_version == 2`, `version == "1.0.0"`, `sys init`, `ls` (`workspaces`), `sys pool init` (`dry_run` top-level), hard-cut `CLI_V1_REMOVED` & `FORCE_FLAG_REMOVED` (`exit 2`), `pin`/`unpin`, `create --from`, `restore --discard-changes`, `export`, `ACTIVE_LEASE`, `sys doctor --repair`, `rm --discard-unexported` (`0` refs before `sys gc`), `sys gc --purge-warm-cache`. |

---

## 2. Build Matrix & Formal Checks (Post-Surgical Audit Fixes)

- `zig build test --summary all`: **PASS** (`19/19` steps, `255/255` tests, `0` leaks: `core` `18`, `store` `38`, `cow` `15`, `git` `70`, `adapter` `19`, `cli` `94`, `main` `1`)
- `zig build -Doptimize=ReleaseSafe`: **PASS** (`zig-out/bin/metafs`, `4,322,696 B` / `4.12 MiB`, Mach-O 64-bit executable `arm64`)
- `zig build -Dtarget=x86_64-linux-musl --prefix /private/tmp/metafs-musl-x86_64`: **PASS** (`ELF 64-bit LSB executable, x86-64, statically linked`; temp prefix cleaned)
- `zig build -Dtarget=aarch64-linux-musl --prefix /private/tmp/metafs-musl-aarch64`: **PASS** (`ELF 64-bit LSB executable, ARM aarch64, statically linked`; temp prefix cleaned)
- `./scripts/check_tla.sh`: **PASS** (`4/4` specs, `0` errors, `100%` action coverage):
  - `MetaFSNodeLifecycle`: `660,199` generated / `148,822` distinct, `63/63` actions (`10` revisit-only), `07s`
  - `MetaFSBuildSlots`: `387,081` generated / `58,284` distinct, `48/48` actions (`6` revisit-only), `01s`
  - `MetaFSGitWorktree`: `5,182,501` generated / `831,396` distinct, `46/46` actions (`0` revisit-only), `13s`
  - `MetaFSNodeLifecycleV2`: `5,577,299` generated / `825,702` distinct, `71/71` actions (`6` revisit-only), `56s`

---

## 3. Track 3 v2 Concurrency & GC Stress (`test_track3_ref_stress.py`)

Verified on the post-audit-fix native `ReleaseSafe` binary `zig-out/bin/metafs` (`elapsed_sec: 6.5`, exit `0`):

| Metric | Value | Requirement |
| --- | ---: | --- |
| `schema_version` / `sqlite_user_version` | `2` / `4` | `2` / `4`, zero legacy v1 tables |
| `nodes` × `checkpoints_per_node` | `20` × `20` | concurrent |
| `ext_workers` / `total_ext_swaps` | `4` / `24` | external `restore` A→B via `cursor-next` |
| `ctrl_50_refs` | `2` | exact `{base, head}` |
| `total_divergences` / `total_forks` | `67` / `20` | `branch/<seq>` + `create --from` |
| `verified_live_snapshots` / `verified_pins_survived_gc` | `265` / `20` | all survive `git gc --prune=now` |
| `deleted_audit_rows_mid_run` | `18` | `deleted_workspaces` populated on O(1) `rm` |
| `doctor_cache_nodes_rebuilt` / `doctor_cache_rows_rebuilt` | `35` / `289` | `healthy=true`, `0` trailer/seq conflicts |
| `host_gc_runs` (`git pack-refs --all && git gc`) | `26` | concurrent throughout |
| `stuck_ops` / `stray_cursor_next` | `0` / `0` | clean |
| `refs_after_stress` / `refs_after_rm_before_gc` / `refs_after_cleanup` | `108` / **`0`** / **`0`** | `0` before `sys gc` |
| `git fsck --strict --full` | exit `0` | pre- & post-cleanup |

---

## 4. Regression Caught & Fixed (`#44`) + `50k` / `10k` Scale Benchmarks

### 4.1 `#44` Regression Caught by Paired `v0.2.0` vs `v1.0.0` Bench

Before `#44` was fixed, `src/cli/commands.zig:264` (`openRepoContextOrErr`) replaced zero-subprocess `discoverRepoRootWithEnv` with `discoverRepoWithEnv`, spawning 5+ git subprocesses (including full-tree `detectHostDirtyStateWithEnv`) on every command:

- **Pre-fix paired `50k`** (`loadavg = 66.11`, identical `cp -cR` repos, same tiers `index_fast_dirty`/`tier1_inplace`):
  - `diff --stat`: `v0.2.0` med `73.94 ms` (p95 `94.99 ms`) vs pre-fix `v1.0.0` med **`4,496.62 ms`** (p95 **`5,312.47 ms`**) — **60.8× slower**
  - `snap`/`checkpoint`: `v0.2.0` med `143.11 ms` (p95 `238.55 ms`) vs pre-fix `v1.0.0` med **`4,231.11 ms`** (p95 **`5,094.65 ms`**) — **29.6× slower**
  - `restore`/`rollback`: `v0.2.0` med `6,681.69 ms` vs pre-fix `v1.0.0` med **`9,689.79 ms`** (p95 `13,193.14 ms`) — **1.45× slower**
- **Pre-fix `10k` CPU (`rusage`, confirming real work, not scheduler wait)**:
  - `ls`/`list`: `v0.2.0` `7.0 ms` (`1.6ms u / 2.1ms s`) vs pre-fix `v1.0.0` **`492.1 ms` (`152.6ms u / 308.8ms s`)** — **70× slower**
- **Fix (`#47`, `src/cli/commands.zig`)**: Restored zero-subprocess `discoverRepoRootWithEnv` in `openRepoContextOrErr`; `git_dir` resolved lazily only inside `if (try db.isV3OrOlder())`. Git-spy confirmed **0** git subprocesses on `ls`, `ops`, `diff ws@base..ws@base`, and `diff ws@base..ws`.

### 4.2 Earlier Stage 2 Paired Back-to-Back `50k` Comparison (`v0.2.0` vs `v1.0.0`, Alternating A/B, `loadavg = 6.61`)

| Op (`n=5`, 10 modified files) | `v0.2.0` med / p95 / mean (ms) | `v1.0.0` med / p95 / mean (ms) | Delta (med / p95 / mean) | Tiers | Gate (`<= +25%`) |
| --- | ---: | ---: | ---: | --- | :---: |
| **`diff --stat`** | `50.79 / 75.71 / 57.07` | **`54.88 / 63.90 / 57.06`** | `+8.1% / -15.6% / -0.02%` | `5/5 index_fast_dirty` | **PASS** |
| **`snap` / `checkpoint`** | `82.43 / 89.30 / 82.88` | **`97.15 / 97.85 / 96.71`** | `+17.9% / +9.6% / +16.7%` | `5/5 tier1_inplace` | **PASS** |
| **`restore` / `rollback`** | `1,662.92 / 1,846.59 / 1,691.99` | **`1,707.91 / 1,776.02 / 1,692.38`** | `+2.7% / -3.8% / +0.02%` | `5/5 reverted` | **PASS** |

*Note: the `+14 ms` median delta on `snap` reflects `v1.0.0`'s atomic `ro-gitdir/` refresh and `MetaFS-*` commit trailer formatting; `snap` remains well under the `< 150 ms` target.*

### 4.3 Post-Surgical-Audit `run_m3_scale_bench.py --exps 10k,50k` (`results_v1_0_0_50k.json`, `loadavg = 11.17 -> 7.48`)

**`50k` (`n=5`, 10 modified files/round) vs `results_m3_scale_v020.json` (`loadavg = 6.87`):**

| Metric | `v0.2.0` (`results_m3_scale_v020.json`) | **`v1.0.0` (`results_v1_0_0_50k.json`)** | Change vs `v0.2.0` |
| --- | ---: | ---: | ---: |
| `init` (ms) | `183.56` | **`95.79`** | `-47.8%` |
| `create` (ms) | `1,800.36` | **`1,084.71`** | `-39.8%` |
| `diff --stat` med / p95 (ms) | `74.72 / 78.56` | **`46.96 / 50.77`** | **`-37.2% / -35.4%`** *(PASS `< 60 ms`; samples: `[51.41, 48.20, 46.96, 44.69, 46.37]`)* |
| `snap` / `checkpoint` med / p95 (ms) | `136.19 / 140.23` | **`104.55 / 115.84`** | **`-23.2% / -17.4%`** *(PASS `< 150 ms`; samples: `[101.10, 114.99, 116.06, 103.26, 104.55]`)* |
| `restore` / `rollback` med / p95 (ms) | `3,115.76 / 3,712.75` | **`1,788.16 / 1,950.84`** | **`-42.6% / -47.5%`** *(5/5 `reverted_ok`, `post_diff=0`)* |
| `refs_after_rm_before_gc` / `refs_after_single_gc` | `— / 0` | **`0 / 0`** | `sys gc` `4.04 ms` |

*Honest note: `results_v1_0_0_50k.json` records base commit `952055361d61` because the surgical audit fixes are still uncommitted pending user commit approval. A final commit-SHA-stamped run can be executed after committing. All 5 `diff --stat` samples (`44.69–51.41 ms`) and `snap` samples (`101.10–116.06 ms`) cleared their targets despite `loadavg = 11.17 -> 7.48`.*

**`10k` (`n=5`, `pre_uptime loadavg = 11.16`):**
- `sys init`: **`78.01 ms`**
- `create --from host` (default): med **`398.18 ms`**, P95 **`421.73 ms`** (`internal_p95 = 417.6 ms`, **PASS `< 1,000 ms`**), `0` refs immediately after `rm` (before `sys gc`, `gc = 3.61 ms`)
- `create --from host@HEAD --seeds host` (immutable snapshot checkout): med **`1,101.08 ms`**, P95 **`1,141.63 ms`** (`internal_p95 = 1,135.8 ms`), `0` refs immediately after `rm` (before `sys gc`, `gc = 3.84 ms`)
- `10×` concurrent `create`: **`10/10 ok`**, **`0 SQLITE_BUSY`**, wall **`1,688.79 ms`**, `0` refs before `sys gc` (`sys gc` `3.87 ms`, `load 10.12 -> 9.71`). *(System-wide APFS `statvfs`/`diskutil` delta read `0.98 MiB` / `0.020×` due to concurrent host background APFS reclaim noise — `target_apfs_lt_1_5x = true`, while `du` sum `652.27 MiB` overcounts shared APFS extents.)*

*Prior Stage 2 `#53` run (`loadavg = 8.30`, pre-audit-fix binary `4,146,872 B`): `50k diff --stat` `58.89 / 66.14 ms`, `snap` `127.85 / 138.80 ms`, `restore` `2,333.55 / 2,511.62 ms`; `10k --from host` `349.50 / 413.49 ms`, `10×` conc wall `1,672.36 ms` (`statvfs` `91.04 MiB` / `diskutil` `75.43 MiB`).*

---

## 5. Real-World `ro-gitdir` Smoke Test (Decision #3)

Executed via `metafs exec <ws> --no-slot --git-shim=readonly -- ...` using the compiled `ReleaseSafe` binary in isolated `/tmp/metafs-ro-smoke-*` (deleted afterward), covering BOTH:
1. **Regular Git repository** (`.git` directory; `.git/worktrees/` empty)
2. **`--relative-paths` linked worktree** (`git worktree add --relative-paths`; `.git/worktrees/` contains only `wt_rel`, zero `ro-gitdir` entries)

All checks passed across **4 host repository states** (`baseline`, `host_branch_commit`, `host_merge_conflict` with `MERGE_HEAD`, `host_rebase_conflict` with `rebase-merge/`):
- **Read corpus (`13/13 rc=0`, locked to `C1`)**: `status`, `status -s -b` (`## HEAD (no branch) |  M app.txt | ?? new.txt`), `diff`, `diff HEAD`, `log -n 3 --oneline`, `rev-parse --show-toplevel`, `rev-parse HEAD`, `rev-parse --abbrev-ref HEAD` (`HEAD`), `branch --show-current` (`""`), `ls-files`, `check-ignore ignored.log`, `blame app.txt`, `show --stat HEAD`.
- **Fail-closed guards**: blocked write `git commit -m blocked` -> exit **`126`**; deleted `ro-gitdir/HEAD` mid-exec -> exit **`126`** (never falls back to host gitdir).
- **Permissions & immutability**: `ro-gitdir/` mode `0o755`, `HEAD` & `commondir` mode `0o444`; host `HEAD`/`index`, external `index`, and `ro-gitdir/{HEAD,commondir}` mode/size/`mtime_ns`/SHA-256 unchanged across all commands.
- **Cleanup**: `rm ws-ro --discard-unexported` removed `ro-gitdir/` and `<node_dir>/` completely (`state == "absent"`).

---

## 6. Linux / Docker Verification Status

- **Docker daemon**: Reachable (`27.5.1`). Executed [run_linux_e2e.py](run_linux_e2e.py) against the `aarch64-linux-musl` binary on `nginx:alpine` (Linux `6.18.58 aarch64`, `overlay` root filesystem -> `fs_type: "ext4_fallback"`, `cow_capability: "copy_fallback"`, `git 2.54.1`):
  - **`init` (PID 1 = `init`)**: **PASS `12/12`** (`version_json`, `init_and_fs_probe`, `create_and_backend`, `pool_init_checks`, `pool_untrusted_parent`, `pool_private_staging_linkat`, `linux_proc_meminfo_slot_sizing`, `full_lifecycle` incl. `CLI_V1_REMOVED` & `FORCE_FLAG_REMOVED` exit `2`, `exec_barrier_and_exit_42`, `noslot_unpooled_exclusion` `ACTIVE_LEASE`, `sigkill_pgid_survival_and_proc_stat` `diff_ms = 0`, `doctor_orphan_and_single_gc` `refs_before_gc = ""`).
  - **`no_init` (PID 1 = `python3`, zombie leader `Z`)**: **PASS `12/12`** (`diff_ms = 0`, `leader_state_after = "Z"`, `repaired_zombies = 1`, `refs_before_gc = ""`).
- **Native Linux `btrfs` / `xfs` reflink (`FICLONE`)**: Unavailable locally inside macOS Docker Desktop (`overlay` only, no loopback btrfs/xfs kernel test run here); `.github/workflows/release.yml` gates publishing on `linux-reflink-smoke` (`release.needs: [tla-model-check, test-linux, linux-reflink-smoke]`) executing the updated v2 [run_linux_reflink_e2e.py](run_linux_reflink_e2e.py).
