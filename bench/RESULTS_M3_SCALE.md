# MetaFS M3 Batch 1 Scale, Anti-Stale & Fair `cp -cR` Baseline Results

- **Commit tested**: `5e7fcb27b7b395d75002573505495261d41d2ea7` (`main`)
- **Script**: [run_m3_scale_bench.py](file:///Users/david/prj/Metafs/bench/run_m3_scale_bench.py) (stdlib-only Python 3.9.6)
- **Raw dataset**: [results_m3_scale.json](file:///Users/david/prj/Metafs/bench/results_m3_scale.json)
- **Cross-session reference**: [results_m2_w3d.json](file:///Users/david/prj/Metafs/bench/results_m2_w3d.json) (`ffc01cc167fb025071d136f6dc90d92dfd183893`, clearly labeled below)
- **Host / OS**: Apple M5 (`10` logical CPUs, `32.0 GiB` RAM), macOS `27.2.1` (`26B131`), APFS (`/System/Volumes/Data`, `4096 B` blocks, `st_dev = 16777234`, `0` local snapshots)
- **Binary**: ReleaseSafe `/private/tmp/metafs-m3-bench/rel-out/bin/metafs` (`3,164,344` B / `3.02 MiB`, `metafs 0.1.0 / zig 0.16.0 / sqlite 3.55.0`; deleted in `finally:`, repo `zig-out/bin/metafs` left untouched at `14,259,832` B)
- **Tools**: `zig 0.16.0`, `cargo/rustc 1.95.0`, `ccache 4.14.4`, `sccache 0.15.0`, `cmake 4.3.2`, `ninja 1.13.2`, `Apple clang++ 21.0.0`, `git 2.54.0`
- **Pre-suite host load**: `loadavg_1m = 6.23` (`5m = 7.72`, `15m = 8.27`)

> **Executive Summary (Scoreboard vs `DESIGN.md §9.2` Targets)**
> - **PASS**: **10× concurrent `10k` `create`** — `10/10 ok`, `10/10` Method B, `0` `SQLITE_BUSY`, APFS physical delta **`49.35 MiB` (`1.009×` single cloned logical tree, target `< 1.5×`)**, `0` refs left after single `gc --purge-tombstones`, host `HEAD`/status clean.
> - **PASS**: **Fair `metacodes` APFS `cp -cR` baseline (`n=3`)** — `zero_pollution_ok: true`. Shows APFS `clonefile` itself drives the disk savings (`cp -cR` median `199.23 MiB` ≈ Wave 3D MetaFS `204.80 MiB`), while MetaFS directory-level `clonefile(2)` beats `/bin/cp -cR` file-by-file cloning by **`14.67×` at median create** (`8.85 s` vs `129.89 s`, cross-session).
> - **FAIL (real perf regressions vs M0 microbenchmarks)**:
>   - **`10k create` P95**: Method B **`2,203.71 ms`** (`2.20×` over `< 1.0 s` target; `12.56×` M0's `175.44 ms`); Method A (`--from`) **`4,702.10 ms`** (`4.70×` over target).
>   - **`50k diff --stat` P95**: **`454.57 ms`** (`7.58×` over `< 60 ms` target; `8.85×` M0's `51.34 ms`).
>   - **`50k checkpoint` P95**: **`499.85 ms`** (`3.33×` over `< 150 ms` target; `3.89×` M0's `128.43 ms`).
>   - *Root cause*: `src/git/runner.zig:318-397` (`runGitAddAll`) + `src/git/checkpoint.zig:62-120` (`diffWorkspace`) spawn **5 `git` subprocesses** including a full 50k `ls-files --others` walk whenever `ephemeral_excludes` is non-empty, instead of M0's single `diff-files` / `diff --stat` call.
> - **3/4 PASS, 1 FAIL on C++ anti-stale matrix** (`2/2` PASS on bonus Rust/Zig `future_artifact_mtime`):
>   - `equal_timestamp`, `deleted_header`, and `interrupted_build` (default `rollback`, no `--clean-build`) all **PASSED** (`V1_BASE:OK`).
>   - **`future_artifact_mtime` FAILED (`rc=1`, `stdout=""`)**: `metafs rollback` did bump `include/version.h` to `future_ts + 1.0s` (no stale binary served!), but pushing `build/build.ninja` + `build/CMakeCache.txt` to `now + 120s` trapped Ninja in `manifest 'build.ninja' still dirty after 100 tries`.

---

## 1. 10,000-File `metafs create` Latency & 10× Concurrency

Synthetic repo (`seed=42`): `10,000` nested `.rs`/`.cpp`/`.zig` files (`48.92 MiB`), `50` excluded `build/` files (`25.00 MiB`), `.git/` (`10.45 MiB`); single cloned working tree (`10,003` files excl. `.git/` & `build/`): **`51,291,858` B (`48.92 MiB`)**. Initialized with `--adapters cpp,rust,zig`.

### 1.1 Method B vs Forced `--from` Method A (`n=5` sequential)

| Mode | Wall median (ms) | Wall P95 (ms) | Min / Max (ms) | Internal `duration_ms` P95 | M0 §9.2 baseline (P95) | Target (`< 1.0 s`) | `used_method_b` | Single-GC refs left |
| --- | ---: | ---: | ---: | ---: | ---: | :---: | :---: | ---: |
| **Method B** (default `create`) | **1,985.60** | **2,203.71** | 1,952.42 / 2,224.77 | 2,197.00 | `175.44 ms` *(12.56× faster)* | **FAIL** *(2.20× over)* | `5/5 true` | `0` (`5` tombstones purged) |
| **Method A** (`--from` clone, no `.git`) | **3,853.49** | **4,702.10** | 3,783.43 / 4,911.96 | 4,694.20 | `1,296.90 ms` *(3.63× faster)* | **FAIL** *(4.70× over)* | `5/5 false` | `0` (`5` tombstones purged) |

*Raw wall samples (ms)*:
- Method B: `[1983.958, 2224.768, 2119.473, 1985.595, 1952.424]` (`init = 123.65 ms`, `warnings = []`).
- Method A: `[4911.962, 3862.633, 3836.201, 3853.488, 3783.431]` (`warnings = []`).

*Why Method B is `1.94×` faster than Method A yet `12.56×` slower than M0*: M0 measured bare `clonefile(2)` + raw `read-tree`/`add`/`write-tree`/`commit-tree`/`update-ref`. End-to-end `metafs create` additionally performs pre-clone `listTrackedFiles`/`listTreeFiles`, nested-`.git` checking, `cloneTree`, `scanIgnoredSeeds`, two-step `ephemeral_excludes` staging (`runGitAddAll`), and SQLite journaling.

### 1.2 10 Concurrent `metafs create` (10k repo)

| Metric | Measured | Target / Status |
| --- | --- | :---: |
| Succeeded / Method B / `SQLITE_BUSY` | **`10/10` / `10/10` / `0`** | **PASS** |
| Batch wall time / per-create med / P95 | `6,925.12 ms` / `6,903.61 ms` / `6,909.20 ms` *(min `6,898.16`, max `6,910.55`)* | Serialized by lock/SQLite write phase |
| APFS physical delta (`statvfs` `bavail` & `used`) | **`49.35 MiB`** (`51,744,768` B) = **`1.009×`** single cloned logical tree | **PASS** (`< 1.5×`) |
| APFS physical delta (`diskutil info`) | **`49.34 MiB`** (`51,740,672` B) = **`1.009×`** | **PASS** (`< 1.5×`) |
| `du -sk` sum of 10 `work/` dirs *(caveat)* | `652.27 MiB` = **`13.334×`** (`home` `du` = `0.18 MiB`) | Overcounts shared APFS extents + 4 KiB block rounding |
| Host Git integrity & cleanup | `HEAD` unchanged, `status == ""`, `mid_refs = 10`, single `gc` left **`0` refs** (`10` tombstones purged, `133.48 ms`) | **PASS** |
| Host loadavg (`1m`) | `5.64` (pre) → `12.29` (post) | — |

---

## 2. 50,000-File State Operations (`n=5`, 10 Modified Files / Round)

Synthetic repo (`seed=99`): `50,000` source files (`243.75 MiB`), `build/` (`25.00 MiB`), `.git/` (`51.96 MiB`), generated in `46.59 s`. `init = 194.51 ms`, `create ws-50k = 8,301.03 ms` (`used_method_b = true`). Each round appended a unique marker to 10 distinct files, ran `diff --stat`, `checkpoint`, `rollback --to base`, verified all 10 files reverted, and confirmed `diff --against base --stat` returned `files_changed = 0`.

| Operation (`n=5`) | Median (ms) | P95 (ms) | Min / Max (ms) | M0 §9.2 baseline (P95) | Target | Status |
| --- | ---: | ---: | ---: | ---: | ---: | :---: |
| **`metafs diff --stat`** | **409.66** | **454.57** | 405.05 / 461.45 | `51.34 ms` *(8.85× slower)* | `< 60 ms` | **FAIL** *(7.58× over)* |
| **`metafs checkpoint`** | **479.93** | **499.85** | 451.46 / 504.01 | `128.43 ms` *(3.89× slower)* | `< 150 ms` | **FAIL** *(3.33× over)* |
| **`metafs rollback --to base`** | **3,056.17** | **3,327.13** | 3,017.67 / 3,392.22 | — | `5/5` clean revert | **Correctness PASS** |

*Per-iteration samples*:
- `iter 0..4` `diff_wall_ms`: `[406.053, 405.051, 409.663, 461.45, 427.069]` (all `files_changed = 10`).
- `iter 0..4` `ckpt_wall_ms`: `[470.046, 483.201, 451.458, 504.015, 479.925]` (`seq = 1..5`, all `unchanged = false`, `files_changed = 10`).
- `iter 0..4` `rollback_wall_ms`: `[3017.667, 3056.166, 3392.222, 3066.746, 3041.797]` (`5/5` `reverted_ok = true`, `post_rollback_files_changed = 0`).
- Single `gc --purge-tombstones` (`191.32 ms`): `tombstones_purged = 1`, `refs_after_single_gc = []`.

*Why `diff` and `checkpoint` regressed*: `diffWorkspace` (`src/git/checkpoint.zig:62-120`) copies the 50k index file and executes **5 `git` calls** (`ls-files -u`, `add -u`, `ls-files --others --exclude-standard -z -- . :(exclude)...`, `diff --cached --numstat`, `diff --cached --stat`) because `runGitAddAll` (`src/git/runner.zig:318-397`) falls back to two-step staging whenever `ephemeral_excludes` is non-empty, forcing a full 50k working-tree walk on every `diff` and `checkpoint`. Similarly, `rollbackWorkspace` (`src/git/rollback.zig:530-600`) runs 4+ full-tree `git` listings (`ls-tree -r`, `ls-files -s`, `ls-files --others`, `ls-files --others --ignored`).

---

## 3. 4-Case Anti-Stale Matrix (Real `metafs`)

### 3.1 C++ (CMake + Ninja, `clang++ 21.0.0`, real `metafs exec` & `rollback`)

| Case | Setup / Adversarial Condition | Header/src mtime bump | Default `rollback` result | Build `rc` / stdout | Pass? |
| --- | --- | --- | --- | --- | :---: |
| **1. `equal_timestamp`** | `V2_EDIT` built; `src`, `hdr`, and all `build/` files aligned to exact integer `1798291748.0` | Yes (`1798291749.0`, `+1.0 s`) | `tracked_restored=1`, `gen=1` | `0` / **`V1_BASE:OK`** (`1,143.03 ms`) | **PASS** |
| **2. `future_artifact_mtime`** | `V2_FUTURE` built; all `18` files in `build/` pushed `+120 s` to `1798291872.0` | Yes (`1798291873.0`, `+1.0 s`) | `tracked_restored=1`, `gen=1` | **`1` / `""`** (`7,874.43 ms`) | **FAIL** *(no stale binary; Ninja loop)* |
| **3. `deleted_header`** | `include/extra.h` deleted → rebuild failed (`rc=1`); rolled back to `base` | Yes (`now`) | `header_restored=true`, `gen=1` | `0` / **`V1_BASE:OK`** (`477.61 ms`) | **PASS** |
| **4. `interrupted_build`** | `main.cpp.o` overwritten with truncated garbage, `build/probe` deleted, `exec exit 137` | Yes (`now`) | Recovered without `--clean-build` (`clean_fallback=null`) | `0` / **`V1_BASE:OK`** (`477.78 ms`) | **PASS** |

- **Exact `future_artifact_mtime` stderr**:
  `ninja: error: manifest 'build.ninja' still dirty after 100 tries, perhaps system time is not set`
- **Diagnosis**: MetaFS's `max(now, artifact_max_mtime + 1s)` logic **worked** (`version.h` moved to `1798291873.0` > `1798291872.0`, so no stale binary was emitted). However, when the **entire `build/` directory** (including `build/build.ninja` and `build/CMakeCache.txt`) carries future timestamps (realistic under clock skew), CMake regenerates manifest outputs at wall-clock `now` (`120 s` behind the untouched future files in `build/`), causing Ninja to abort in an infinite manifest-dirty loop unless `--clean-build` or clean reconfigure is triggered.
- Cleanup: single `gc --purge-tombstones` (`103.47 ms`) purged `4` tombstones, leaving `0` refs.

### 3.2 Bonus Rust & Zig `future_artifact_mtime` Checks

| Language | Future timestamp (`+120 s`) | `src` mtime after `rollback` | Build `rc` / stdout | Pass? |
| --- | ---: | ---: | --- | :---: |
| **Rust** (minimal std Cargo) | `1798291888.0` | `1798291889.0` (`+1.0 s`, bumped) | `0` / **`RUST_V1_BASE`** | **PASS** |
| **Zig** (`zig build`) | `1798291899.0` | `1798291900.0` (`+1.0 s`, bumped) | `0` / **`ZIG_V1_BASE`** | **PASS** |

---

## 4. Fair `metacodes` APFS `cp -cR` Baseline (`n=3`, Zero Pollution)

Matches Wave 3D's exact exclusion set (`[".claude", ".git", ".zig-cache", "zig-out"]`) on the same APFS volume (`st_dev = 16777234`). Ignored `evals/runs/` and `tests/e2e/runs/` were copied identically to Wave 3D `naive_8x_baseline` and Wave 3D MetaFS `r0..r2`; `build/eval.zig` was present and all 4 excluded directories were absent on every round.

### 4.1 `cp -cR` `n=3` Raw Rounds (This Suite, `5e7fcb2`)

| Round | 8× `cp -cR` prep (ms) | Create APFS `statvfs` (MiB) | Create APFS `diskutil` (MiB) | Load pre / post | `exec` 8× `sandbox:helper -j2` |
| --- | ---: | ---: | ---: | --- | --- |
| **`r0`** | `131,690.20` | `286.62` | `286.55` | `6.18 / 7.04` | `44,904.43 ms` (`8/8 ok`, P50 `44,684.10 ms`, RSS **`6,880.92 MiB`**, APFS `368.48 MiB`, `io_peak=219.83 MB/s`) |
| **`r1`** | `125,807.91` | `69.36` | `88.80` | `8.75 / 7.86` | *(create-only)* |
| **`r2`** | `129,886.98` | `199.23` | `199.23` | `6.29 / 8.20` | *(create-only)* |
| **Summary** | **med `129,886.98` / P95 `131,509.88`** | **med `199.23`** *(min `69.36`, max `286.62`)* | — | — | — |

### 4.2 Cross-Session Comparison (`metacodes`, 8 Agents)

*(Wave 3D MetaFS and `cp -R` numbers below are from [results_m2_w3d.json](file:///Users/david/prj/Metafs/bench/results_m2_w3d.json) on `ffc01cc` in a separate session — pre-suite load `11.23` vs `6.23` here.)*

| Method (`excl = .git,.zig-cache,.claude,zig-out`) | Create wall (s) | Create APFS (MiB) | Exec 8× wall (s) | Total `create+exec` (s) | Peak RSS (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: |
| **Naive `cp -R`** *(Wave 3D, `n=1`)* | `299.96` | `13,817.82` | `40.39` | `340.36` | `6,595.66` |
| **Fair APFS `cp -cR`** *(this run, `n=3` create / `r0` exec)* | **`125.81–131.69`** *(med `129.89`)* | **`199.23`** *(med)* | **`44.90`** | **`176.59`** *(r0)* | **`6,880.92`** |
| **MetaFS** *(Wave 3D `r0/r1/r2`, `n=3`, pooled `4/8`)* | **`8.42–8.98`** *(med `8.85`)* | **`197.19–331.97`** *(med `204.80`)* | `55.07 / 49.56 / 115.19*` | **`57.98–124.04`** | **`3,652.72–4,529.55`** |

*\*Wave 3D `r2` exec hit `462.58 MB/s` background `disk0` load.*

**Honest takeaway**:
1. **Disk savings come from APFS `clonefile`, not MetaFS alone**: `cp -cR` (`199.23 MiB` median) matches MetaFS (`204.80 MiB` median), both `~69×` smaller than `cp -R` (`13,817.82 MiB / 199.23 MiB = 69.36×`).
2. **Create speed is MetaFS's massive win over `/bin/cp -cR`**: directory-level `clonefile(2)` finishes `8×` `metacodes` clones **`14.67×` faster at median** (`129.89 s / 8.85 s`, range `14.47–15.42×`) because `/bin/cp -cR` walks and clones files individually rather than cloning whole subdirectories in one syscall. (`cp -cR` was `2.31×` faster than `cp -R`.)
3. **Exec speed vs RSS tradeoff**: unpooled `cp -cR` `r0` exec (`44.90 s`) beat Wave 3D MetaFS `r0`/`r1` (`55.07 / 49.56 s`, `0.82×` / `0.91×`) because pooled slots cap concurrency (`4/8`), while MetaFS cut peak RSS by **`1.52–1.88×`** (`3,652.72–4,529.55 MiB` vs `6,880.92 MiB`) and total `create + exec` by **`1.42–3.05×`** (`57.98–124.04 s` vs `176.59 s` in `r0`).

### 4.3 `metacodes` Zero-Pollution Post-Flight Proof

- Pre-flight & post-flight **`HEAD`**: `4cf1b35ffe54257104ddf70942ba73f766e48693` (unchanged)
- `git status --short`: `""` (clean)
- `git for-each-ref refs/metafs`: `""` (empty)
- Top-level directory entries: identical before and after (**`zero_pollution_ok: true`**)

---

## 5. Priority Recommendations (Actionable Follow-Up)

1. **[P0 — Perf] Eliminate full-tree `ls-files --others` on every `diff` / `checkpoint` / `create` (`src/git/runner.zig:318-397`, `src/git/checkpoint.zig:62-120`)**:
   - Currently `ephemeral_excludes.len > 0` forces two-step `add -u` + full `ls-files --others` even when those ephemeral dirs are already `.gitignore`d (50k `diff`: `454.57 ms` vs `< 60 ms`; 50k `checkpoint`: `499.85 ms` vs `< 150 ms`; 10k `create`: `2,203.71 ms` vs `< 1.0 s`).
   - Fast fix: check whether `ephemeral_excludes` paths are already ignored (or use `git diff-files` / untracked-cache + `fsmonitor` / single `add -A` when no ephemeral path matches a `.gitignore`d dir via `check-ignore`), cutting `diff` back toward M0's `~51 ms`.
2. **[P1 — Anti-Stale] Handle future-dated CMake/Ninja manifests (`build.ninja`, `CMakeCache.txt`)**:
   - When `rollback` detects `artifact_max_mtime_ns > now_ns` on a C++ workspace containing `build/build.ninja` / `build/CMakeCache.txt`, either emit an explicit actionable warning recommending `--clean-build` or auto-invalidate/remove `build.ninja`/`CMakeCache.txt` so clock skew cannot trap Ninja in its 100-try manifest-dirty loop.
3. **[P2 — `metacodes` Create] Optional exclusion of `.gitignore`d nested-`.git` run directories**:
   - Even without extra exclusions, MetaFS (`8.85 s`) beats `/bin/cp -cR` (`129.89 s`) by `14.67×`; excluding `evals/runs` & `tests/e2e/runs` drops `create` further to `1.69 s` (Wave 3C).
