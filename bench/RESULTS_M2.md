# MetaFS M2 (Wave 3C) Benchmark & Real-World Dogfooding Results

- **Commit tested**: `7f20c73d6665742a0c13af1c9b0e9346fb43593f` (`main`)
- **Script**: [run_m2_bench.py](run_m2_bench.py) (stdlib-only Python 3.9.6)
- **Raw dataset**: [results_m2.json](results_m2.json)
- **Host / OS**: Apple M5 (10 CPUs, 32.0 GiB RAM), macOS 27.2.1 (`26B131`), APFS (`st_dev = 16777234`, `0` local snapshots)
- **Binaries**:
  - Debug (`zig-out/bin/metafs`): `13,871,256` B (`13.23 MiB`), `metafs 0.1.0 / zig 0.16.0 / sqlite 3.55.0`
  - ReleaseSafe (`/private/tmp/metafs-m2-bench/rel-out/bin/metafs`, used for all runs, deleted in `finally:`): **`2,952,408` B (`2.82 MiB`)**, `metafs 0.1.0 / zig 0.16.0 / sqlite 3.55.0`
- **Tools**: `zig 0.16.0`, `cargo/rustc 1.95.0`, `ccache 4.14.4`, `sccache 0.15.0`, `cmake 4.3.2`, `ninja 1.13.2`, `Apple clang++ 21.0.0`, `git 2.54.0`
- **Pre-suite host load**: `loadavg_1m = 31.17` (after earlier test/Arm A burst; per-arm `pre`/`peak`/`post` load recorded below)

> **Executive Summary (Honest Framing — Wave 3D §4 Supersedes Wave 3C Headlines)**
> - **Correction to Wave 3C framing**: Earlier Wave 3C headlines (`9.17×` C++, `22.47×` Rust, `5.12×` the private Zig monorepo) overstated MetaFS's own build-speed contribution — Wave 3C compared `ccache`-enabled MetaFS against a no-`ccache` naive baseline, bypassed `metafs exec` for Rust because of two bugs, and compared the private Zig monorepo against `8×` serial solo builds rather than parallel copies. **Do not cite those as MetaFS build speedups.**
> - **What MetaFS actually wins (Wave 3D §4 fair re-benchmark on `ffc01cc`)**:
>   - **Isolation & anti-stale correctness**: per-workspace CoW trees + external Git index (`core.checkStat=minimal`), `warm_target_cow` provenance checks (`TREE_Y_NEW` built cleanly vs raw `clonefile` serving stale `TREE_X_OLD`; `RUSTFLAGS` mismatch misses safely), and `<tracked-build-file>=true` without manual overrides.
>   - **Peak RSS control (`1.75–39.6×` less)**: C++ global slots (`--jobs 2`) cut peak RSS to **`241.47 MiB`** (**`39.6×` less** vs uncached naive `9,551.75 MiB`, **`2.05×` less** vs fair `cp -R + ccache` `495.53 MiB`); Rust product path (`create` + `exec --jobs 2`) cut peak RSS to **`578.39 MiB`** (**`1.75×` less** vs unpooled `cp -cR` `1,010.94 MiB`, `10.94×` less vs cold `6,329.50 MiB`); the private Zig monorepo cut RSS from `6,595.66 MiB` to `3,652.72–4,529.55 MiB`, with **`0` leaked slots** across all arms.
>   - **Physical disk & create savings (`30–70×` less APFS vs naive copies)**: Rust product path consumed **`10.45 MiB`** median vs **`316.11 MiB`** cold (**`30.25×` less**); the private Zig monorepo 8× `create` took **`8.42–8.98 s` / `197.19–331.97 MiB`** vs naive 8× `cp -R` **`299.96 s` / `13,817.82 MiB`** (**`33.4–35.6×` faster create**, **`41.6–70.1×` less physical disk**). *(See `RESULTS_M3_SCALE.md` for the fair the private Zig monorepo APFS `cp -cR` baseline.)*
>   - **Single-pass zero-pollution GC**: one `metafs gc --purge-tombstones` deleted `2` checkpoints + `26` tombstones leaving **`0` refs** (`native_gc_zero_refs_without_fallback: true`) and spotless the private Zig monorepo post-flight (`zero_pollution_ok: true`).
> - **Honest tradeoffs vs fair naive baselines (Wave 3D §4)**:
>   - **C++ (`n=5`, 25-TU)**: **`ccache 4.14.4` drives the `17.8×` build speedup** (`33,220.80 -> 1,866.35 ms`). MetaFS `--no-slot` (Arm B) matches `cp -R + ccache` on median build (**`1,903.33 ms`, `1.02×`**, lower P95 `3,638.81` vs `4,052.25 ms`), adding **`+2.87 s` prep overhead** (`3,355.62` vs `484.23 ms` for 8× git/SQLite/clonefile). Pooled slots (Arm C) trade **`2.01×` median build latency** (`3,751.94` vs `1,866.35 ms`) for half the RSS.
>   - **Rust (`n=5`, offline `serde + serde_json`)**: MetaFS product path is `10.10×` faster than cold naive (`15,754.09 -> 1,559.38 ms`) but **`2.22×` slower on build** than unpooled `cp -cR` warm naive (`703.40 ms`; `6,398.74` vs `1,083.92 ms` total) because pooled slots (`≤4/7`) serialize agents and `create` runs git/SQLite bookkeeping.
>   - **the private Zig monorepo (`n=3`, `<build-cmd>`)**: MetaFS `r0`/`r1` exec (`55.07 / 49.56 s`) ran slower than naive 8× `cp -R` (`40.39 s`) due to slot throttling (`4/8`), with `r2` spiking to `115.19 s` under `462.58 MB/s` background `disk0` load; total `create + exec` still beat `cp -R` (`57.98–124.04 s` vs `340.36 s`) because `cp -R` cannot share APFS extents.
> - **Wave 3C (`7f20c73`) defects documented in §§1–3 — all 7 closed in Wave 3D (`ffc01cc`, §4.1)**: `rust.zig:68-71` remap, `commands.zig:287-297` `build/` exclusion, `exec_env.zig:179,285` external `--config`, `commands.zig:951-957` nested-`.git` scan, `gc` leftover refs, `--no-slot` lease tracking, and `init --exclude` persistence. (Non-blocking note: ignored dirs with nested `.git` are still copied by `cloneTree` unless excluded; `rollback` inode replacement noted in §3.)

---

## 1. Multi-Agent Parallel Speedup & Contention

### 1.1 Exp 1 — 8-Agent C++ (25-TU template CMake+Ninja, `clang++ 21.0.0`, `ccache 4.14.4`)

Each agent modified a distinct TU (`tu_00.cpp`..`tu_07.cpp`, genuine constant change), leaving 25/26 TUs cacheable in Arms B/C (expected ideal: `208/216 = 96.30%`). Arms B & C ran a 1-agent cold-populate round first (`5.13 s` / `5.07 s`), removed `warm-seed`, created 8 fresh workspaces, zeroed `ccache` stats, and executed all 8 concurrently.

| Arm | Cold pop (ms) | Prep 8× (ms) | Build wall (ms) | Agent P50 / P95 / Max (ms) | Speedup (build) | `ccache` hit rate | Peak leases / jobs | Leaked | Peak RSS (MiB) | Load pre / peak / post |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **A: Naive** (`cp -R`, `-j10`, no `ccache`) | — | 306.31 | **27,668.23** | 27,600.95 / 27,659.02 / 27,662.95 | 1.00× | N/A | 0 / 0 | — | **10,491.42** | 28.99 / 51.85 / 51.85 |
| **B: MetaFS CoW + `ccache`** (`--no-slot --jobs 10`) | 5,132.45 | 2,998.81 | **3,018.28** | 2,992.56 / 3,013.62 / 3,016.00 | **9.17×** | **96.3%** (`208/216` direct) | 0 / 0 | 0 | **1,320.56** *(7.94× less)* | 41.90 / 41.90 / 41.90 |
| **C: MetaFS CoW + `ccache` + slots** (`--jobs 2`) | 5,066.33 | 3,058.16 | **3,789.31** | 2,235.11 / 3,752.94 / 3,773.76 | **7.30×** | **96.3%** (`208/216` direct) | **5 / 9** *(cap ≤9)* | **0** | **869.27** *(12.07× less)* | 35.83 / 35.83 / 33.37 |

*Note*: Arm C briefly sampled `5` lease rows / `9` total jobs (4×2 + 1×1 granted dynamically by slot allocator, strictly respecting `cpu_budget = 9`). All 8/8 agents exited `0` in all 3 arms.

### 1.2 Exp 2a — 8-Agent Rust (`serde = "=1.0.228" (derive) + serde_json = "=1.0.151"`, offline, 18 artifacts)

*Note*: `serde = 1.0.229` is yanked in the local crates.io index, so `1.0.228` (cached, unyanked) was used. Warm seed (`target/`, `42.58 MiB` `du`, built in `4,187.31 ms`, `incremental/` stripped: `1` empty dir / `0 B`) matched `computeRustWarmKey` (`d2bebdafc453dd41bc1193c6200e7d86df291f34daccd813e3a47d2af3d0bc14`) with **8/8 workspaces seeded and `warnings: []`**.

| Arm | Prep 8× (ms) | Build wall (ms) | Agent P50 / P95 / Max (ms) | Speedup (build) | Fresh / total | Peak RSS (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Cold naive** (8× fresh `CARGO_TARGET_DIR`) | 140.63 | **12,383.87** | 12,285.97 / 12,378.29 / 12,378.43 | 1.00× | 0/18 | **6,511.09** |
| **Warm CoW (no remap, unedited single)** | — | 52.80 | — | — | **18/18 (100.0%)** | — |
| **Warm CoW (no remap, 8× 1-line edit)** | 3,397.78 *(med `423.82`, P95 `437.35`)* | **551.07** | 523.09 / 536.03 / 540.34 | **22.47×** | **17/18 (94.4%)** | **647.78** *(10.05× less)* |
| **Bug proof: unmodified `metafs exec`** (`ws-0` clean) | — | — | — | — | **0/18 (0.0%)** *(wrapper=`sccache`)* | — |
| **Bug proof: `--remap-path-prefix` flag** (`ws-1` clean) | — | 4,062.07 | — | 76.9× slower vs clean | **0/18 (0.0%)** | — |

### 1.3 Exp 2b — stale-binary mtime hazard Anti-Stale-Binary Regression Proof

Tree X warm `target/` was built at `T1 = 1798285161.764` (`TREE_X_OLD`). Tree Y changed `src/main.rs` to print `TREE_Y_NEW` with `mtime = T1 - 120s` (`1798285041.764`, preserved inside `ws-y/work/src/main.rs`).

| Arm | `key` match? | `target/` seeded? | Fresh | Exact binary stdout | Stale? |
| --- | :---: | :---: | :---: | --- | :---: |
| **Raw unguarded `clonefile`** | N/A | yes | 18/18 (100%) | `TREE_X_OLD {"id":7,"tag":"TREE_X_OLD","vals":[1,2,3]}` | **YES (stale hazard reproduced)** |
| **Guarded MetaFS (`metafs create --config`)** | **NO** (`59a646746a60` ≠ `cb90f82d66dc`) | **NO** (`cache miss` warning) | clean rebuild | `TREE_Y_NEW {"id":7,"tag":"TREE_Y_NEW","vals":[1,2,3]}` | **NO (0% stale)** |

---

## 2. Disk Throughput & Physical Space Controllability

| Experiment / Arm | `iostat` `disk0` Peak / Mean / Total MB* | APFS `statvfs` `bavail` delta (MiB) | `diskutil` Volume Used delta (MiB) | Notes |
| --- | ---: | ---: | ---: | --- |
| Exp 1 Arm A (naive C++ 8×) | 81.16 / 10.14 / 273.82 | 206.53 | 206.55 | Full `build/` + full `cp -R` ×8 |
| Exp 1 Arm B (`ccache --no-slot`) | 110.72 / 96.00 / 192.00 | 209.05 | 209.07 | `ccache` `6,084 KiB` (`70` files) |
| Exp 1 Arm C (`ccache` slots `-j2`) | 156.31 / 98.64 / 295.92 | **179.86** | **179.86** | `ccache` `6,084 KiB` (`70` files) |
| Exp 2a Rust cold naive 8× | 140.53 / 56.74 / 680.84 | **302.16** | **302.16** | 8 independent `target/` compiles |
| Exp 2a Rust warm CoW 8× (no remap) | *(N/A — finished in `0.55 s` < 1 s sample)* | **10.28** | **10.28** | **29.39× less disk** than cold naive |
| Exp 3 the private Zig monorepo 8× `create` | — | **155.91** | **145.87** | vs `~79 GiB` single / `~632 GiB` naive ×8 |
| Exp 3 the private Zig monorepo 8× `exec` (`<build-target>`) | 134.84 / 27.67 / 1,272.89 | **406.02** | **387.61** | 8 distinct `.zig-cache` (`40.7 MiB` solo) |
| Exp 3 the private Zig monorepo `fork --copy-build-cache` | — | **22.42** | **27.65** | Cloned `.zig-cache` + `zig-out` + `build` |

*\*Caveats (honest)*: macOS `iostat -d -w 1` reports **disk-wide combined read+write MB/s** for `disk0` (not per-process write-only); `statvfs`/`diskutil` reflect system-wide APFS volume deltas subject to minor background OS noise (notice `statvfs` and `diskutil` agree within `0.02–18 MiB`). `warm_target_cow` assumes `target/**/incremental` is **pre-stripped** before placing into `cache/rust-warm-target/<key>/target`.

---

## 3. Exp 3 — private Zig monorepo (~1.6 GiB working tree) 8-Agent Zero-Pollution Dogfooding

### 3.1 Three Iterative Runs (Honest Record)

| Attempt | Excludes / Config | Result | Exact Finding |
| --- | --- | --- | --- |
| **Attempt 1** | `--exclude .claude` | **`0/8 create` (`35.37 s`)** | `NESTED_GIT_UNSUPPORTED` (200+ nested `.git` dirs inside `.gitignore`d `<ignored-runs-dir>/` & `<ignored-e2e-runs-dir>/`). Scan ran **post-clone** (`35.3 s × 8`) and omitted offending paths in error message. |
| **Attempt 2** | `--exclude .claude --exclude <ignored-runs-dir> --exclude <ignored-e2e-runs-dir>` | `8/8 create` (`1.59 s`, `159.46 MiB`), **solo probes `rc=2`** | Both `<build-target>` and `<alt-target>` failed with `<tracked-build-file>: FileNotFound`: `src/cli/commands.zig:287-297` unconditionally appended `git.default_ephemeral_patterns` (`"build/"`) even with `--adapters zig`. |
| **Attempt 3** | Attempt 2 excludes + external config workaround `paths.seed_include: ["build/"]` | **`8/8 create`, `8/8 exec` OK, `zero_pollution=True`** | Full dogfooding & lifecycle succeeded (see §3.2). |

### 3.2 Attempt 3 Metrics & Lifecycle Verification

- **`metafs init --adapters zig --ws-root /private/tmp/metafs-dogfood-private Zig monorepo`**: `362.56 ms`, `private Zig monorepo_top_level_unchanged = true`. Warning emitted honestly: `init --exclude is not persisted in schema v1 (no files written into repo); pass --exclude or --config to metafs create`.
- **8× parallel `metafs create ws-0..ws-7`**: **`8/8 ok`**, `1,685.26 ms` wall (P50 `1,635.67 ms`, P95 `1,669.48 ms`, max `1,669.73 ms`), `0` `SQLITE_BUSY` errors, `.git`/`.zig-cache`/`.claude`/`<ignored-runs-dir>`/`<ignored-e2e-runs-dir>` all absent from every cloned `work/`.
- **Solo probe (`ws-0`)**: `<build-cmd>` -> `rc=0`, **`29,882.61 ms`**, produced `<helper-bin>` (`223,888` B), `.zig-cache` `40.72 MiB` (`42,704,896` B).
- **8× parallel `metafs exec --jobs 2 -- zig build <build-target>`** (8 distinct harmless comment edits in `<target-module>.zig`): **`8/8 ok`**, **`46,708.90 ms` wall** (**`5.12×`** vs `8 × 29.88 s = 239.06 s` linear), P50 `25,905.45 ms`, P95 `46,685.53 ms`, `leases_peak = 4 / jobs = 8 (<= 9)`, `leaked = 0`, peak RSS `4,121.73 MiB`, load `9.50 -> 9.50 -> 7.76`.
- **Lifecycle on `ws-0`**:
  - `fork ws-0 ws-0-child --copy-build-cache`: `rc=0`, **`349.26 ms`**, `copied_build_dirs = [".zig-cache", "zig-out", "build"]`, child rebuild `rc=0` in **`38,415.44 ms`** *(confirms M0 CoW mini-bench caveat: Zig 0.16.0 still rebuilds heavily across absolute path changes despite CoW-copied `.zig-cache`)*.
  - `diff ws-0 --stat`: `rc=0`, `files_changed=1, additions=2, deletions=0`.
  - `checkpoint ws-0`: `rc=0`, `seq=1`, `unchanged=true` (`fork` auto-checkpointed `ws-0` to `ckpt-1` `b637cdc4d704...`).
  - `rollback ws-0 --to ckpt-1`: `rc=0`, `content_reverted=true`, `post_rollback_rebuild_rc=0`, `seeds_preserved=21`, `ephemeral_preserved=2`, `build_generation=1`, **`inode_preserved=false` (`379972293 -> 380006195`)**.
  - `commit ws-0 --dry-run --branch metafs/dogfood-probe`: `rc=0`, `onto="head"`, `flattened_fork=false`, `includes_host_dirty=false` *(real branch export skipped on the private Zig monorepo for strict zero-mutation guarantee; covered by `src/cli/e2e_tests.zig`)*.
  - `doctor --json`: `rc=0`, `healthy=true`, `0` issues, `0` zombie slots, `0` orphan refs.
- **Cleanup & Post-Flight Zero-Pollution Assertions**:
  - After `metafs rm --force` on all 9 workspaces (`ws-0-child` before `ws-0`) and `metafs gc --purge-tombstones`, **`2` refs lingered in `private Zig monorepo/.git`**: `refs/metafs/nodes/n_1b20b288da9c58a1/base` and `refs/metafs/nodes/n_1b20b288da9c58a1/ckpt-1` (cleaned by script fallback so final state is spotless).
  - Final the private Zig monorepo check: `HEAD = <redacted-head-sha>` (unchanged), `git status --short == ""`, `git for-each-ref refs/metafs == ""`, top-level directory listing unchanged (`zero_pollution_ok = true`).

---

## 4. Wave 3D Fair Re-Benchmark & Before/After (`ffc01cc167fb025071d136f6dc90d92dfd183893`)

- **Script**: [run_w3d_bench.py](run_w3d_bench.py)
- **Raw dataset**: [results_m2_w3d.json](results_m2_w3d.json)
- **ReleaseSafe binary**: `/private/tmp/metafs-w3d-bench/rel-out/bin/metafs` (`3,093,944` B / `2.95 MiB`, deleted on exit)
- **Pre-suite host load**: `loadavg_1m = 11.23`; free disk `269.2 GiB` (`>= 40 GiB` -> naive 8× the private Zig monorepo baseline executed)

### 4.1 Before/After Closure Table (Wave 3C `7f20c73` vs Wave 3D `ffc01cc`)

| Defect / Gate Item | Wave 3C (`7f20c73`) | Wave 3D (`ffc01cc`) | Status |
| --- | --- | --- | --- |
| **Rust `warm_target_cow` end-to-end (`metafs warm` + `exec`)** | Bypassed `metafs exec` (`exec` gave **`0/18`** fresh, `wrapper=sccache`) | **`metafs warm` (`200.06 ms`) + `metafs exec`**: **`18/18` clean (`170.12 ms`)**, **`17/18` across 5×8 edited rounds**, `env(wrap=False, rf=False, home=False)` | **CLOSED** |
| **Rust `RUSTFLAGS` mismatch guard** | Untested (`rust.zig` always injected varying remap flag) | `RUSTFLAGS="-C debuginfo=1"` on Tree X: `cache miss` (`3168fdc14890`), `seeded=False`, `0/18` fresh | **CLOSED** |
| **External Zig monorepo tracked `build/*.zig` w/o override** | Failed `rc=2` (`<tracked-build-file>: FileNotFound`; needed `seed_include`) | `init --adapters zig --exclude .claude` only: **`<tracked-build-file>=True`** on `probe-ws` and all `24/24` round workspaces | **CLOSED** |
| **the private Zig monorepo pre-clone nested `.git` scan** | `0/8` post-clone failure (`35.37 s × 8`) | `probe-ws` created in **`2,650.25 ms`** (ignored `<ignored-runs-dir>` & `<ignored-e2e-runs-dir>` skipped by scan) | **CLOSED** *(note: `cloneTree` still copies ignored dirs)* |
| **Single `metafs gc --purge-tombstones`** | Left **`2` refs** in `private Zig monorepo/.git` (needed fallback) | **`checkpoints_deleted=2`, `tombstones_purged=26`, `refs=[]` (`native_gc_zero_refs_without_fallback: true`)** | **CLOSED** |
| **`--no-slot` lease tracking** | Untracked (`leases_peak=0`) | Tracked as **`unpooled`** (`peak_unpooled=8`, `peak_pooled=0/0`, `leaked=0`) | **CLOSED** |
| **`init --exclude` persistence** | Warning (not persisted) | Persisted (`default_excludes: [".claude"]`, `warnings: []`, `.claude` absent from all workspaces) | **CLOSED** |

### 4.2 Exp 1 — Fair `n=5` Rounds, 8-Agent C++ (25-TU Template CMake+Ninja, `ccache 4.14.4`)

| Arm (`n=5` rounds) | Cold pop (ms) | Prep med / P95 (ms) | Build med / P95 (ms) | Total med / P95 (ms) | Peak RSS med / P95 (MiB) | `ccache` hits (r0 / r1–r4) | Pooled / Unpooled / Leaked | APFS med (MiB)* |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- | ---: |
| **A: Naive** (`cp -R`, `-j10`, no `ccache`) | — | 380.31 / 475.88 | **33,220.80** / 36,892.40 | 33,717.39 / 37,221.55 | **9,551.75** / 9,719.57 | N/A | N/A | 188.96 |
| **A2: Fair Naive** (`cp -R` + `ccache`, `-j10`) | 6,051.59 | 484.23 / 769.08 | **1,866.35** / 4,052.25 | **2,281.58** / 4,702.85 | 495.53 / 1,191.82 | `96.3%` (`208/216`) / `100.0%` | N/A | 273.80 |
| **B: MetaFS CoW + `ccache`** (`--no-slot --jobs 10`) | 6,499.52 | 3,355.62 / 4,898.59 | **1,903.33** / 3,638.81 | 5,255.06 / 7,603.93 | 423.16 / 1,176.96 | `96.3%` / `100.0%` | `0/0` / `8` / **`0`** | 219.10 |
| **C: MetaFS CoW + `ccache` + slots** (`--jobs 2`) | 8,237.33 | 3,626.55 / 5,079.97 | **3,751.94** / 9,536.96 | 7,378.49 / 14,463.85 | **241.47** / 534.76 | `96.3%` / `100.0%` | `≤5/7` / `0` / **`0`** | 378.80 |

*Fair interpretation*: On this 26-TU fixture, **`ccache` drives the `17.8×` build speedup** (Arm A `33.22 s` -> Arm A2 `1.87 s`). MetaFS Arm B adds **`+37 ms` (`1.02×`)** on median build time (with lower P95 `3.64 s` vs `4.05 s`), plus **`+2.87 s`** total workspace-create overhead (`8×` git/SQLite/clonefile). Arm C trades `2.0×` median build latency vs A2 to cut median peak RSS in half (**`241.47 MiB` vs `495.53 MiB`**, **`39.6×` less than Arm A**). Note Rounds 1–4 hit `100.0%` in A2/B/C because Round 0 populated the 8 edited TUs into `ccache`.

### 4.3 Exp 2a — Fair `n=5` Rounds, 8-Agent Rust (100% Production Path `metafs warm` + `exec`)

`warm_seed_build_ms = 4,378.71 ms`, `metafs warm` = **`200.06 ms`**, `warm_key = d360b870a6c0...` (`b0_tree = 1973276be4a6...`, `warnings: []` across all 5×8 creates). Single unedited `metafs exec` = **`170.12 ms` (`18/18 = 100.0%` fresh, `17/17` registry)**. Injected env keys omit `RUSTC_WRAPPER`, `CARGO_ENCODED_RUSTFLAGS`, and `CARGO_HOME`.

| Arm (`n=5` rounds) | Prep med / P95 (ms) | Build med / P95 (ms) | Total med / P95 (ms) | Fresh / agent | Peak RSS med (MiB) | Pooled / Leaked | APFS med (MiB)* |
| --- | ---: | ---: | ---: | --- | ---: | --- | ---: |
| **Cold naive** (8× fresh `CARGO_TARGET_DIR`) | 168.50 / 194.39 | **15,754.09** / 20,624.71 | 15,954.19 / 20,791.55 | `0/18` | 6,329.50 | N/A | 316.11 |
| **Warm naive** (8× `cp -cR` pre-built `target/`) | 379.33 / 385.22 | **703.40** / 752.20 | **1,083.92** / 1,129.60 | `17/18` | 1,010.94 | N/A | 10.50 |
| **MetaFS product path** (`create` + `exec --jobs 2`) | 4,519.94 / 5,925.59 | **1,559.38** / 2,195.66 | 6,398.74 / 7,468.27 | **`17/18`** *(all 40/40)* | **578.39** *(1.75× less vs warm naive)* | `≤4/7` / **`0`** | **10.45** *(30.25× less vs cold)* |

*Note*: MetaFS `build` is **`10.10×` faster** than cold naive and `2.22×` slower than unpooled `warm naive` because `pooled ≤ 7` serializes agents (cutting peak RSS from `1,010.94 -> 578.39 MiB`). *`statvfs` APFS noise*: system-wide background reclaim caused negative single-round deltas (`Arm C` min `-491.79 MiB`; Rust product min `-365.73 MiB`, max `620.84 MiB`), so medians and `warm naive`'s steady `10.50 MiB` are the reliable anchor.

### 4.4 Exp 2b — Anti-Stale Regression + `RUSTFLAGS` Mismatch

- **Raw unguarded `clonefile(X/target -> Y)`** (`src/main.rs` backdated `T1 - 120s`): `18/18` fresh, stdout **`TREE_X_OLD {"id":7,"tag":"TREE_X_OLD","vals":[1,2,3]}`** (`stale_hazard_reproduced: true`).
- **Guarded MetaFS (`metafs create` + `metafs exec` on Tree Y)**: `cache miss` warning for `bf2f8c3199be`, `target_seeded_after_create: false`, stdout **`TREE_Y_NEW {"id":7,"tag":"TREE_Y_NEW","vals":[1,2,3]}`** (`is_fresh_tree_y: true`).
- **`RUSTFLAGS="-C debuginfo=1"` mismatch on SAME Tree X**: `cache miss` warning for `3168fdc14890`, `target_seeded_after_create: false`, `0/18` fresh (`exec_fresh_info.fresh = 0`).

### 4.5 Exp 3 — External Zig Monorepo W3D Dogfooding (`init --adapters zig --exclude .claude` only)

- **`init`**: `133.53 ms`, `default_excludes: [".claude"]`, `warnings: []`, `dogfood_top_level_unchanged: true`.
- **Cold `probe-ws`** (deleted + `zig-global` wiped before `r0`): `create = 2,650.25 ms`, **`<tracked-build-file> = true`**, `.claude = absent`, `exec_rc = 0`, `solo = 28,864.96 ms`, `<helper-bin> = 223,888 B`, `.zig-cache = 40.72 MiB`. *(Non-blocking note confirmed: `ignored_dir_1_copied_note = true`, `ignored_dir_2_copied_note = true`, explaining `create` `8.85 s` vs `1.69 s` in Wave 3C when those dirs were excluded.)*

| Run / Round | Cache state | Create wall (ms) | Create APFS (MiB) | Exec wall (ms) | Agent P50 / P95 / Max (ms) | Total `create + exec` (s) | Pooled / Leaked | Peak RSS (MiB) | Exec APFS (MiB) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: |
| **Naive 8× `cp -R`** *(excl. `.git/.zig-cache/.claude/zig-out`, `-j2`)* | cold | **299,961.46** | **13,817.82** | **40,394.77** | 40,271.91 / — / — | **340.36 s** | N/A | **6,595.66** | 360.22 |
| **MetaFS `r0`** (`8/8`, `<tracked-build-file>=True`) | cold | **8,977.67** | **197.19** | 55,067.75 | 42,657.93 / 55,048.50 / 55,048.70 | **64.05 s** *(5.31× faster)* | `4/8` / `0` | 4,529.55 | 406.20 |
| **MetaFS `r1`** (`8/8`, `<tracked-build-file>=True`) | warm | **8,422.53** | **331.97** | 49,558.11 | 36,820.15 / 49,314.97 / 49,547.69 | **57.98 s** *(5.87× faster)* | `4/8` / `0` | 4,169.09 | 445.01 |
| **MetaFS `r2`** (`8/8`, `<tracked-build-file>=True`) | warm | **8,852.98** | **204.80** | 115,188.00* | 73,118.98 / 114,921.96 / 115,173.94 | **124.04 s** *(2.74× faster)* | `4/8` / `0` | 3,652.72 | 852.62 |

*\*`r2` outlier*: `iostat` spiked to `462.58 MB/s` / `4,223.35 MB` total (vs `r1` `113.05 MB/s` / `870.19 MB`) under concurrent host activity; `create` stayed rock-steady (`8.42–8.98 s`, **33.4–35.6× faster** and **41.6–70.1× less physical disk** than `naive 8× cp -R`'s `300.0 s` / `13.49 GiB`!).
- **Lifecycle (`r2` `ws-0`)**: `fork --copy-build-cache` `rc=0` (`1,641.76 ms`, `copied_build_dirs=[".zig-cache", "zig-out"]`, child rebuild `rc=0` in `44,831.17 ms`), `diff` `rc=0` (`1 file, +2`), `checkpoint` `rc=0` (`seq=1, unchanged=true`), `rollback` `rc=0` (`content_reverted=true`, `post_rollback_rebuild_rc=0`), `commit --dry-run` `rc=0` (`onto="head"`), `doctor` `rc=0` (`healthy=true`).
- **Single GC & Zero-Pollution**: after `rm --force` on all live workspaces, **one** `metafs gc --purge-tombstones` deleted `2` checkpoints + `26` tombstones with **`refs_after_single_gc: []` (`native_gc_zero_refs_without_fallback: true`)**; the private Zig monorepo post-flight `zero_pollution_ok: true` (`HEAD=<redacted-head-sha>`, `git status --short=""`, `refs/metafs=""`, top-level unchanged).
- **Remaining non-blocking note (#96)**: tracked `target/` combined with `warm_target_cow=true` (`src/cli/commands.zig:1289-1350`) was not exercised by these fixtures; ignored dirs containing nested `.git` are still copied by `cloneTree` unless explicitly excluded (causing `8.85 s` vs `1.69 s` create).
