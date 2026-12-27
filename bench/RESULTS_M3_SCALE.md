# MetaFS `v0.1.0` (`b01dc26`) Scale, 12-Case Anti-Stale & the private Zig monorepo Dogfood Results

- **Commit tested (Final)**: `b01dc2661578ab921447334093e7541e993c8f78` (`main`, embedded `git_commit: "b01dc2661578"`)
- **Prior checkpoints**: `5e7fcb27b7b395d75002573505495261d41d2ea7` (`fe646c13`) and `9427e473ac2ba8fa399ce7b27daa41ecefbca605` (`a121c30`)
- **Script**: [run_m3_scale_bench.py](run_m3_scale_bench.py) (stdlib-only Python 3.9.6; run with `--bin /private/tmp/metafs-bench-bin/bin/metafs --exps 10k,50k,stale,private Zig monorepo,dogfood --skip-dogfood-cpcr`)
- **Raw dataset**: [results_m3_scale.json](results_m3_scale.json)
- **Cross-session reference**: [results_m2_w3d.json](results_m2_w3d.json) (`ffc01cc167fb025071d136f6dc90d92dfd183893`, labeled below)
- **Host / OS**: Apple M5 (`10` logical CPUs, `32.0 GiB` RAM), macOS `27.2.1` (`26B131`), APFS (`/System/Volumes/Data`, `4096 B` blocks, `st_dev = 16777234`, `0` local snapshots)
- **Binary**: ReleaseSafe `/private/tmp/metafs-bench-bin/bin/metafs` (`3,221,000` B / `3.07 MiB`, `metafs 0.1.0 (b01dc2661578, zig 0.16.0, sqlite 3.55.0)`; deleted after run, repo `zig-out/bin/metafs` untouched)
- **Tools**: `zig 0.16.0`, `cargo/rustc 1.95.0`, `ccache 4.14.4`, `sccache 0.15.0`, `cmake 4.3.2`, `ninja 1.13.2`, `Apple clang++ 21.0.0`, `git 2.54.0`
- **Pre-suite host load**: `loadavg_1m = 4.57` *(note: concurrent Track 3B `scripts/build_release.sh` + Docker ran on the same 10-core host during part of this run)*

> **Executive Summary (`b01dc26` vs `DESIGN.md §9.2` Targets)**
> - **PASS — `10k create` Method B P95**: **`317.55 ms`** (med `290.28 ms`, internal P95 `311.80 ms`) — **`3.15×` under `< 1.0 s`**, **`6.94×` faster** than `5e7fcb2` (`2,203.71 ms`).
> - **PASS — `10×` concurrent `10k create`**: **`1,611.27 ms` wall** (`4.30×` faster than `5e7fcb2`), `10/10 ok`, `10/10` Method B, **`0` `SQLITE_BUSY`**, APFS **`5.65 MiB` (`statvfs` & `diskutil`, `0.116×`/`0.115×`)* (`< 1.5×`)**, `0` refs left after single `gc` (`11.81 ms`).
> - **PASS — Full 3-language × 4-case Anti-Stale Matrix**: **`12/12 (100%) PASS`** — C++ `4/4`, Rust `4/4`, Zig `4/4` (all via real `metafs`; zero stale binaries; clock-skew clamping emitted **no** `'cmake-build-*'` wildcard warning on `b01dc26`!).
> - **PASS — Final-commit the private Zig monorepo 8-agent dogfood (`b01dc26`)**: `create 8× = 6.02 s / 198.68 MiB` (`0.122×` of 1 `ws-0` `du` `1,633.86 MiB`, `21.58×` faster than `5e7fcb2` `cp -cR`), `exec 8× = 32.31 s` (`8/8 ok`, `pooled=5/9`, RSS `5,452.02 MiB`, `0 SQLITE_BUSY`), `fork/diff/ckpt/rb/doctor` all `rc=0`, single `gc = 30.14 ms` (**`native_gc_zero_refs_without_fallback: true`**), **`zero_pollution_ok: true`**.
> - **Track 2 & `v0.2.0` (`0dfd6792fd73`) `50k` latency summary (macOS APFS `getattrlistbulk` only; Linux `statx` unbenchmarked at `50k`) — see §6–§7 below:** Under moderate load (`17a64b7`, `loadavg_1m=9.65`), `diff --stat` P95 was **`53.39 ms`** (`< 60 ms`) and `checkpoint` P95 was **`84.92 ms`** (`< 150 ms`). Under heavy contention (`loadavg_1m=15.05` spike on `17a64b7`: `diff` P95 **`63.59 ms`**, `ckpt` P95 `98.66 ms`; `loadavg=5.52/13.54/19.31` on `0dfd679`: `gen` `40.49 s` vs `22.12 s`, `diff` P95 `78.71 ms`, `ckpt` P95 `144.36 ms`), `diff --stat` P95 exceeds `< 60 ms`. In a back-to-back paired run on the same throttled host state (§7), `0dfd679` (`v0.2.0`, `tier1_inplace: 5/5`, `index_fast_dirty: 5/5`) **beat** `17a64b7` (`diff` `74.72 / 78.56 ms` vs `79.76 / 92.26 ms`; `ckpt` `136.19 / 140.23 ms` vs `136.79 / 166.20 ms`; `rb` `3,115.76 ms` vs `3,500.41 ms`), confirming zero code regression from Phase 1 hardening. Historical `b01dc26` (`v0.1.0`) results below are preserved verbatim as the Track 2 baseline.
> - **HONEST MISS (Historical `b01dc26` baseline) — `50k` end-to-end CLI state ops (above raw M0 targets prior to Track 2)**:
>   - **`50k diff --stat` P95**: **`100.48 ms`** on `b01dc26` (`loadavg_1m=4.57`, concurrent release build; med `86.30 ms`, min `74.14 ms`, max `102.44 ms`; `9427e47`, `loadavg_1m=9.03`, standalone run: `78.56 ms` P95 / `71.63 ms` med) — **`+40.48 ms` (`+18.56 ms` on `9427e47`) over `< 60 ms`**.
>   - **`50k checkpoint` P95**: **`250.25 ms`** on `b01dc26` (`loadavg_1m=4.57`, concurrent release build; med `182.36 ms`, min `173.76 ms`, max `251.06 ms`; `9427e47`, `loadavg_1m=9.03`, standalone run: `182.84 ms` P95 / `174.10 ms` med) — **`+100.25 ms` (`+32.84 ms` on `9427e47`) over `< 150 ms`**.
>   - *Context*: `b01dc26` (`loadavg_1m=4.57`) ran concurrently with Track 3B's 3 `ReleaseSafe` tarball builds + Docker on the same host (causing `iter 1–2` spikes). In the standalone `9427e47` run (`loadavg_1m=9.03`), `core.untrackedCache=true` + parallel `inspectIndexFile` did not bring full CLI `50k diff` / `checkpoint` under raw M0 bare-git targets (`51.34 ms` / `128.43 ms`).

---

## 0. Three-Checkpoint Progression (`5e7fcb2` → `9427e47` → `b01dc26`)

| Metric | Target (`§9.2`) | `5e7fcb2` (Batch 1) | `9427e47` (Batch 2) | **`b01dc26` (`v0.1.0`)** | Status |
| --- | ---: | ---: | ---: | ---: | :---: |
| **`10k init` (ms)** | — | `123.65` | `69.07` | **`71.39`** | — |
| **`10k create` Method B med / P95 (ms)** | `< 1,000` P95 | `1,985.60 / 2,203.71` | `257.79 / 274.60` | **`290.28 / 317.55`** | **PASS** |
| **`10k create` Method A `--from` med / P95 (ms)** | *(fallback)* | `3,853.49 / 4,702.10` | `1,274.17 / 1,462.01` | **`1,321.02 / 1,349.19`** | *(fallback)* |
| **`10×` conc. `10k create` wall (ms)** | `0 SQLITE_BUSY` | `6,925.12` | `2,130.10` | **`1,611.27`** | **PASS** |
| **`10×` conc. APFS `statvfs` ratio** | `< 1.5×` | `1.009×` (`49.35 MiB`) | `1.199×` (`58.67 MiB`) | **`0.116×` (`5.65 MiB`)\*** | **PASS** |
| **`50k init` / `create` (ms)** | — | `194.51 / 8,301.03` | `120.76 / 1,038.51` | **`119.02 / 1,110.35`** | — |
| **`50k diff --stat` med / P95 (ms)** | `< 60` P95 | `409.66 / 454.57` | `71.63 / 78.56` | **`86.30 / 100.48`** | **FAIL** |
| **`50k checkpoint` med / P95 (ms)** | `< 150` P95 | `479.93 / 499.85` | `174.10 / 182.84` | **`182.36 / 250.25`** | **FAIL** |
| **`50k rollback --to base` med / P95 (ms)** | `5/5` revert | `3,056.17 / 3,327.13` | `1,794.67 / 1,904.73` | **`1,912.31 / 3,091.23`** | **Correctness PASS** |
| **`gc --purge-tombstones` (`10k B/A/10×/50k`, ms)** | `0` refs left | `122.94/136.07/133.48/191.32` | `4.39/5.06/5.28/13.46` | **`4.66/4.79/11.81/4.76`** | **PASS (`0` refs)** |
| **Anti-stale matrix** | `100%` | C++ `3/4` *(Ninja loop)* | C++ `4/4` (+`2/2` bonus) | **C++ `4/4`, Rust `4/4`, Zig `4/4` (`12/12`)** | **PASS** |

*\*System-wide APFS `statvfs`/`diskutil` deltas include concurrent background reclaim noise (`b01dc26` measured `5.65 MiB` during parallel Track 3B activity; earlier runs measured `49.35 MiB` = `1.009×` and `58.67 MiB` = `1.199×`).*

---

## 1. 10,000-File `metafs create` & 10× Concurrency (`b01dc26`)

Repo (`seed=42`): `10,000` source files (`48.92 MiB`), `50` excluded `build/` files (`25.00 MiB`), `.git/` (`10.45 MiB`); single cloned working tree (`10,003` files excl. `.git/` & `build/`): **`51,291,858` B (`48.92 MiB`)**.

- **Method B (`n=5`)**: med **`290.28 ms`**, P95 **`317.55 ms`** (min `279.80`, max `318.86`, internal P95 `311.80 ms`), samples `[290.282, 318.856, 312.322, 282.858, 279.799]`, `5/5 used_method_b=true`, `gc = 4.66 ms` (`0` refs). **PASS (`< 1.0 s`)**.
- **Method A `--from` (`n=5`)**: med **`1,321.02 ms`**, P95 **`1,349.19 ms`** (internal P95 `1,345.00 ms`), samples `[1293.502, 1321.021, 1307.385, 1328.636, 1354.328]`, `5/5 used_method_b=false`, `gc = 4.79 ms` (`0` refs). *(Full-scan fallback.)*
- **10× concurrent `create`**: **`10/10 ok`**, `10/10` Method B, **`0` `SQLITE_BUSY`**, batch wall **`1,611.27 ms`** (per-create med `1,596.23 ms`, P95 `1,601.20 ms`), APFS **`5.65 MiB` (`statvfs`, `0.116×`) / `5.65 MiB` (`diskutil`, `0.115×`)**, `du -sk` sum `652.27 MiB` (`13.334×` overcount caveat: shared extents + 4 KiB block rounding), load `4.27 → 4.25`, `gc = 11.81 ms` (`0` refs).

---

## 2. 50,000-File State Operations (`n=5`, 10 Modified Files / Round, `b01dc26`)

Repo (`seed=99`): `50,000` source files (`243.75 MiB`), `build/` (`25.00 MiB`), `.git/` (`51.96 MiB`), generated in `22.12 s`. `init = 119.02 ms`, `create = 1,110.35 ms` (`used_method_b = true`), `gc = 4.76 ms` (`0` refs).

| Operation (`n=5`) | Median (ms) | P95 (ms) | Min / Max (ms) | Raw samples (ms) | Target | Status |
| --- | ---: | ---: | ---: | --- | ---: | :---: |
| **`metafs diff --stat`** | **86.30** | **100.48** | 74.14 / 102.44 | `[86.295, 102.436, 92.635, 75.317, 74.137]` | `< 60 ms` | **FAIL** *(+40.48 ms; `9427e47`: +18.56 ms)* |
| **`metafs checkpoint`** | **182.36** | **250.25** | 173.76 / 251.06 | `[182.357, 251.057, 247.028, 178.15, 173.764]` | `< 150 ms` | **FAIL** *(+100.25 ms; `9427e47`: +32.84 ms)* |
| **`metafs rollback --to base`** | **1,912.31** | **3,091.23** | 1,606.12 / 3,367.00 | `[1988.184, 3366.996, 1912.308, 1606.117, 1810.005]` | `5/5` revert | **Correctness PASS** |

All `5/5` iterations reported `files_changed = 10`, `reverted_ok = true`, and `post_rollback_files_changed = 0`. Note `iters 3–4` settled to `75.32 / 74.14 ms` (`diff`) and `178.15 / 173.76 ms` (`checkpoint`) once the concurrent Track 3B release build finished.

---

## 3. Full 12-Case Anti-Stale Matrix (3 Languages × 4 Cases, Real `metafs`, `b01dc26`)

| Language | Case | Key Check / Condition | `bumped_mtime_ns` / Warning | Build `rc` / Exact stdout | Pass? |
| --- | --- | --- | --- | --- | :---: |
| **C++** *(CMake+Ninja)* | `equal_timestamp` | `src`/`hdr`/`build/` aligned to int ts | `1798297330000000000` | `0` / **`V1_BASE:OK`** | **PASS** |
| **C++** *(CMake+Ninja)* | `future_artifact_mtime` | all `18` `build/` files `+120 s` | `1798297331722023000`; clamped `18` files (`now - 2s`) | `0` / **`V1_BASE:OK`** | **PASS** |
| **C++** *(CMake+Ninja)* | `deleted_header` | `include/extra.h` deleted (`rc=1`) → restored | `1798297334296194661` | `0` / **`V1_BASE:OK`** | **PASS** |
| **C++** *(CMake+Ninja)* | `interrupted_build` | corrupt `.o`, delete exe, `exit 137`, default `rb` | *(no `--clean-build` needed)* | `0` / **`V1_BASE:OK`** | **PASS** |
| **Rust** *(Cargo offline)* | `equal_timestamp` | `main.rs`/`msg.rs`/`target/` aligned to int ts | `1798297337000000000` | `0` / **`RUST_V1_BASE:OK`** | **PASS** |
| **Rust** *(Cargo offline)* | `future_artifact_mtime` | `target/` files `+120 s` | `1798297337631608000`; clamped `12` files (`now - 2s`) | `0` / **`RUST_V1_BASE:OK`** | **PASS** |
| **Rust** *(Cargo offline)* | `deleted_module` | `src/msg.rs` deleted (`rc=101`) → restored | `1798297339985658523` | `0` / **`RUST_V1_BASE:OK`** | **PASS** |
| **Rust** *(Cargo offline)* | `interrupted_build` | corrupt `.o`, delete bin, `exit 137`, default `rb` | `1798297341003755367` | `0` / **`RUST_V1_BASE:OK`** | **PASS** |
| **Zig** *(`zig build`)* | `equal_timestamp` | `main.zig`/`msg.zig`/caches aligned to int ts | `1798297347000000000` | `0` / **`ZIG_V1_BASE:OK`** | **PASS** |
| **Zig** *(`zig build`)* | `future_artifact_mtime` | `.zig-cache/` + `zig-out/` `+120 s` | `1798297351741998000`; clamped `13` files (`now - 2s`) | `0` / **`ZIG_V1_BASE:OK`** | **PASS** |
| **Zig** *(`zig build`)* | `deleted_module` | `src/msg.zig` deleted (`rc=1`) → restored | `1798297358493089947` | `0` / **`ZIG_V1_BASE:OK`** | **PASS** |
| **Zig** *(`zig build`)* | `interrupted_build` | corrupt `.o`, delete bin, `exit 137`, default `rb` | `1798297362767672442` | `0` / **`ZIG_V1_BASE:OK`** | **PASS** |

- **Total**: **`12/12 PASS (100%)`**. Notice `b01dc26`'s `resolveEphemeralDirs` eliminated the `'cmake-build-*'` skipped-wildcard warning seen on `9427e47`.

---

## 4. Final-Commit 8-Agent the private Zig monorepo Dogfood (`b01dc26`, Zero Pollution)

Isolated `METAFS_HOME` and `ws_root` under `/private/tmp/metafs-v010-dogfood-*-1798297362` (removed in `finally:`). Only `init --adapters zig --exclude .claude` was passed (no `build/` or `runs/` override).

| Step | Measured (`b01dc26`) | Cross-session refs |
| --- | --- | --- |
| **`init`** | `67.74 ms`, `warnings: []` | — |
| **`create` 8×** | **`6,019.85 ms`**, **`198.68 MiB`** (`statvfs` & `diskutil`, `0.122×` of 1 `ws-0` `du` `1,633.86 MiB`), `<tracked-build-file>=True` (all 8), `.claude` absent (all 8), **`0 SQLITE_BUSY`** | W3D MetaFS: `8.42–8.98 s` (`197.2–332.0 MiB`); `5e7fcb2` `cp -cR`: **`129.89 s`** (`199.23 MiB`, **`21.58×` slower**); W3D `cp -R`: `299.96 s` (`13,817.82 MiB`) |
| **`exec` 8×** *(`<build-cmd> --jobs 2`)* | **`32,311.09 ms`** (`8/8 ok`, P50 `18,530.79 ms`, P95 `32,285.61 ms`), peak RSS **`5,452.02 MiB`**, `pooled=5/9`, `unpooled=0`, APFS `369.43 MiB`, `io_peak=158.05 MB/s`, **`0 SQLITE_BUSY`**, load `5.23 → 5.82` | `5e7fcb2` `cp -cR r0`: `44.90 s` / `6,880.92 MiB` RSS; W3D MetaFS `r0/r1`: `55.07 / 49.56 s` |
| **Lifecycle (`ws-0`)** | `fork --copy-build-cache` `rc=0` (**`641.46 ms`**, `backend_used="clonefile"`, `seed_files_count=23`, `copied_build_dirs=[".zig-cache", "zig-out"]`); `diff` `rc=0` (`25.18 ms`); `checkpoint` `rc=0` (`42.13 ms`); `rollback --to ckpt-1` `rc=0` (`199.37 ms`); `doctor` `rc=0` (`4.31 ms`, `healthy=true`) | — |
| **Single `gc --purge-tombstones`** | `rm --force` all `9` (`0` failures); single `gc`: **`30.14 ms`**, `checkpoints_deleted=2`, `tombstones_purged=9`, `refs_after_single_gc=[]`, **`native_gc_zero_refs_without_fallback: true`** | — |
| **Post-flight zero-pollution** | `HEAD=<redacted-head-sha>`, `status=""`, `refs/metafs=""`, top-level unchanged (**`zero_pollution_ok: true`**) | — |

### 4.1 Reused the private Zig monorepo Fair APFS `cp -cR` Baseline (`5e7fcb2`, `n=3`)

Skipped re-run via `--skip-dogfood-cpcr` (`reused_from_commit: "5e7fcb27b7b395d75002573505495261d41d2ea7"`, blob `fe646c131f65999ba8eaef928d08e6a88c4efe5c:bench/results_m3_scale.json`). Exact exclusion set `[".claude", ".git", ".zig-cache", "zig-out"]`:
- `r0`: `131,690.20 ms` / `286.62 MiB` APFS (`exec`: `44,904.43 ms`, RSS `6,880.92 MiB`)
- `r1`: `125,807.91 ms` / `69.36 MiB` APFS
- `r2`: `129,886.98 ms` / `199.23 MiB` APFS
- Summary: med **`129,886.98 ms`** / P95 `131,509.88 ms`, APFS med **`199.23 MiB`**.

---

## 5. Final-Commit Verification (`fb2e333646a6`, `loadavg_1m = 3.22`)

Stored under `final_commit_verification` in [results_m3_scale.json](results_m3_scale.json) (all `b01dc26` `10k`/`50k` sections preserved intact above).

- **Binary**: ReleaseSafe `/private/tmp/metafs-final-bin/bin/metafs` (`3,254,920` B / `3.10 MiB`, `git_commit: "fb2e333646a6"`; deleted after run).
- **12-Case Anti-Stale Matrix (real `metafs`)**: **`12/12 PASS (100%)`** (`matrix_12_all_passed: true`) — C++ `4/4` (`V1_BASE:OK`), Rust `4/4` (`RUST_V1_BASE:OK`), Zig `4/4` (`ZIG_V1_BASE:OK`).
- **External Zig Monorepo 8-Agent Dogfood (`init --adapters zig --exclude .claude`, zero pollution)**:
  - **`create` 8×**: **`6,096.09 ms`** (**`21.31×`** faster than `5e7fcb2` `cp -cR` `129.89 s`), **`250.65 MiB`** APFS (`statvfs` & `diskutil`, `0.153×` of 1 `ws-0` `du` `1,633.86 MiB`), `<tracked-build-file>=True` (all 8), `.claude` absent (all 8), **`0 SQLITE_BUSY`**.
  - **`exec` 8×** (`<build-cmd> --jobs 2`): **`31,545.44 ms`** (`8/8 ok`, P50 `15,595.10 ms`, P95 `31,422.31 ms`), peak RSS **`4,402.16 MiB`**, `pooled=5/9`, `unpooled=0`, APFS `373.81 MiB`, `io_peak=188.76 MB/s`, **`0 SQLITE_BUSY`**.
  - **Lifecycle (`ws-0`)**: `fork --copy-build-cache` `rc=0` (`618.35 ms`, `backend_used="clonefile"`, `seed_files_count=23`, `copied_build_dirs=[".zig-cache", "zig-out"]`); `diff` `rc=0` (`22.81 ms`); `checkpoint` `rc=0` (`38.02 ms`); `rollback --to ckpt-1` `rc=0` (`185.07 ms`); `doctor` `rc=0` (`3.82 ms`, `healthy=true`).
  - **Single `gc --purge-tombstones`**: `rm --force` all `9` (`0` failures); single `gc`: **`24.46 ms`**, `checkpoints_deleted=2`, `tombstones_purged=9`, `refs_after_single_gc=[]`, **`native_gc_zero_refs_without_fallback: true`**.
  - **Post-flight zero-pollution**: `HEAD=<redacted-head-sha>`, `status=""`, `refs/metafs=""`, top-level unchanged (**`zero_pollution_ok: true`**).

---

## 6. Track 2: Pure-Zig `index_fast`, Tier 0/1/2 Checkpoint & Rollback `TREE` Rebuild (`17a64b7`)

Raw datasets saved to [results_m3_scale_track2.json](results_m3_scale_track2.json) (both the full `loadavg_1m=15.05` run and the `loadavg_1m=9.65` `50k` re-check). Binary: ReleaseSafe `<repo>/zig-out/bin/metafs` (`3,489,544` B / `3.33 MiB`, `git_commit: "17a64b734a0a"`, Mach-O `arm64`, built with Zig `0.16.0` + SQLite `3.55.0`).

Changes: added pure-Zig zero-libc `src/git/index_fast.zig` (parallel FD-anchored scan with comptime-gated Darwin `getattrlistbulk` and Linux `statx` fallback, recursive `TREE` cache-tree parsing, `S_IXUSR` `0o100` exec-bit check, racy-git re-hash, loose commit reader, overlapped trailer SHA-1 verification, Tier 1 in-place blob/tree/index patching), pathspec-scoped `GIT_LITERAL_PATHSPECS=1` `diffWorkspace` / Tier 0–2 `createCheckpoint` (parallel `check-ignore` & `hash-object`), and post-rollback best-effort `update-index` + `write-tree` `TREE` rebuild strictly after `bumped_mtime_ns`.

### 6.1 Before (`b01dc26` / `9427e47`) vs After (`17a64b7`)

| Metric | Target (`§9.2`) | `9427e47` (`load=9.03`) | `b01dc26` (`load=4.57`) | **`17a64b7` (`load=15.05`)** | **`17a64b7` (`load=9.65`)** | Gate |
| --- | ---: | ---: | ---: | ---: | ---: | :---: |
| **`50k init` / `create` (ms)** | — | `120.76 / 1,038.51` | `119.02 / 1,110.35` | `155.44 / 1,104.38` | `112.90 / 1,046.43` | — |
| **`50k diff --stat` med / P95 (ms)** | `< 60` P95 | `71.63 / 78.56` | `86.30 / 100.48` | `57.66 / 63.59` *(spike)* | **`50.66 / 53.39`** | **PASS** *(moderate load)* |
| **`50k checkpoint` med / P95 (ms)** | `< 150` P95 | `174.10 / 182.84` | `182.36 / 250.25` | **`86.46 / 98.66`** | **`80.81 / 84.92`** | **PASS** *(both runs)* |
| **`50k rollback --to base` med / P95 (ms)** | `5/5` revert | `1,794.67 / 1,904.73` | `1,912.31 / 3,091.23` | `1,818.56 / 2,047.49` | `1,971.04 / 2,138.68` | **PASS** (`post_diff=0`) |
| **`10k create` Method B med / P95 (ms)** | `< 1,000` P95 | `257.79 / 274.60` | `290.28 / 317.55` | **`309.98 / 332.52`** | *(not re-run)* | **PASS** |
| **`10k create` Method A `--from` med / P95 (ms)** | *(fallback)* | `1,274.17 / 1,462.01` | `1,321.02 / 1,349.19` | `1,530.95 / 1,701.55` | *(not re-run)* | *(fallback)* |
| **`10×` conc. `10k create` wall (ms)** | `0 SQLITE_BUSY` | `2,130.10` | `1,611.27` | **`1,624.09`** (`10/10 ok`, `0 busy`) | *(not re-run)* | **PASS** |
| **3-lang anti-stale matrix** | `12/12` | C++ `4/4` | `12/12` | **`12/12 PASS`** | *(not re-run)* | **PASS** |

- **Raw `50k` samples (`17a64b7`, `loadavg_1m=9.65 10.71 8.85`)**:
  - `diff --stat`: `[50.656, 51.467, 50.426, 53.874, 47.952]` ms (min `47.952`, max `53.874`, mean `50.875`)
  - `checkpoint`: `[78.753, 85.531, 80.814, 82.467, 77.289]` ms (min `77.289`, max `85.531`, mean `80.971`)
  - `rollback --to base`: `[1971.038, 2155.709, 1856.53, 1812.12, 2070.569]` ms (`all_rollbacks_reverted: true`, `gc = 6.71 ms`, `refs_after_single_gc = []`)
- **Raw `50k` samples (`17a64b7`, `loadavg_1m=15.05 11.24 8.69`)**:
  - `diff --stat`: `[60.497, 64.362, 57.658, 48.535, 46.656]` ms (P95 `63.589` — `target_diff_p95_lt_60ms: false` during initial load spike; settled below `50 ms` on iters 3–4)
  - `checkpoint`: `[99.153, 96.704, 86.46, 78.119, 82.842]` ms (P95 `98.663` — `target_ckpt_p95_lt_150ms: true`)
  - `rollback --to base`: `[2053.142, 2024.886, 1751.347, 1618.593, 1818.56]` ms (`gc = 4.45 ms`, `refs_after_single_gc = []`)
- **`10×` concurrent `10k` APFS delta caveat**: system-wide APFS `statvfs` / `diskutil` recorded `-57.4 MiB` (`-1.173×`) / `-56.81 MiB` (`-1.161×`) due to concurrent OS background reclaim (`du` sum `652.27 MiB` = `13.334×` shared-extent overcount).
- **Non-blocking observations**: `parseTreeExtNode` has no explicit recursion depth cap; racy-git raw-byte re-hash does not evaluate `core.autocrlf` (worst case false-dirty routed to `git hash-object` -> `actual_changed == 0`); `50k rollback` remains `~1.8–2.1 s`.
- **Verification**: `zig build test --summary all` **`19/19` steps, `149/149` tests passed** (`0` leaks, incl. `41/41` `git` with 11 new adversarial equivalence tests & `git fsck --strict --full`); `x86_64-linux-musl` & `aarch64-linux-musl` cross-compiles both exit `0`.

---

## 7. `v0.2.0` (`0dfd6792fd73`) Sealed-Commit `50k` Re-Check & Paired `17a64b7` Comparison

Raw dataset saved to [results_m3_scale_v020.json](results_m3_scale_v020.json) (paths redacted; `binary_commit: "0dfd6792fd73"`, `metafs_version: "0.2.0"`, ReleaseSafe `3.51 MiB`). This run uses the new additive JSON `tier` field to verify that `pre_root_matches_parent`, pre-hash `stat_before`/`stat_after`, and `-c diff.autoRefreshIndex=false` keep **100% fast-path hit rate** (`index_fast_dirty: 5/5`, `tier1_inplace: 5/5`, `ckpt_tier1_ratio: 1.0`).

| Run | Host `loadavg` (`1m / 5m / 15m`) | Python `gen` (s) | `init` / `create` (ms) | `diff --stat` med / P95 (ms) | `checkpoint` med / P95 (ms) | `rollback` med / P95 (ms) | Tier Hits |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| `17a64b7` historical (moderate) | `9.65 / 10.71 / 8.85` | ~`22` | `112.90 / 1,046.43` | **`50.66 / 53.39`** | **`80.81 / 84.92`** | `1,971.04 / 2,138.68` | *(no field)* |
| `17a64b7` historical (spike) | `15.05 / 11.24 / 8.69` | ~`22` | `155.44 / 1,104.38` | `57.66 / 63.59` | `86.46 / 98.66` | `1,818.56 / 2,047.49` | *(no field)* |
| `0dfd679` initial re-check (loaded) | `5.52 / 13.54 / 19.31` | `40.49` | `161.78 / 1,845.15` | `76.26 / 78.71` | `139.02 / 144.36` | `3,109.57 / 3,331.74` | `diff 5/5`, `tier1 5/5` |
| **`17a64b7` paired re-check** | `3.53 / 8.73 / 16.05` | `40.51` | `187.55 / 1,703.97` | `79.76 / 92.26` | `136.79 / 166.20` | `3,500.41 / 6,407.48` | *(no field)* |
| **`0dfd679` paired re-check** | `6.87 / 8.44 / 15.31` | `41.30` | `183.56 / 1,800.36` | **`74.72 / 78.56`** | **`136.19 / 140.23`** | **`3,115.76 / 3,712.75`** | **`index_fast_dirty 5/5`, `tier1_inplace 5/5`** |

*Balanced interpretation:*
- Pure-Python synthetic repo generation (`gen_seconds`) slowed from `~22.1 s` to `40.5–41.3 s` (`~1.85×`) during the `v0.2.0` session due to background desktop/CPU contention (`loadavg_15m = 15.31–19.31`), proportionally inflating all measurements above the `< 60 ms` `diff --stat` target.
- When measured **back-to-back** on the same host state, `0dfd679` (`v0.2.0`) outperformed `17a64b7` on `diff --stat` P95 (`78.56` vs `92.26 ms`), `checkpoint` P95 (`140.23` vs `166.20 ms`), and `rollback` median (`3,115.76` vs `3,500.41 ms`), confirming no code regression from Phase 1 items A–H or `-c diff.autoRefreshIndex=false`.
- **Scope boundary**: `50k` latency targets are verified on **macOS APFS (`getattrlistbulk`) only**; Linux `statx` has not yet been benchmarked at `50k`.
