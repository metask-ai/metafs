# MetaFS M3 Batch 2 Scale, Anti-Stale & Fair `cp -cR` Baseline Results

- **Commit tested (After)**: `9427e473ac2ba8fa399ce7b27daa41ecefbca605` (`main`, M3 Batch 2 Step 2)
- **Baseline commit (Before)**: `5e7fcb27b7b395d75002573505495261d41d2ea7` (`fe646c131f65999ba8eaef928d08e6a88c4efe5c:bench/results_m3_scale.json`)
- **Script**: [run_m3_scale_bench.py](file:///Users/david/prj/Metafs/bench/run_m3_scale_bench.py) (stdlib-only Python 3.9.6; run with `--skip-metacodes-cpcr`)
- **Raw dataset**: [results_m3_scale.json](file:///Users/david/prj/Metafs/bench/results_m3_scale.json)
- **Cross-session reference**: [results_m2_w3d.json](file:///Users/david/prj/Metafs/bench/results_m2_w3d.json) (`ffc01cc167fb025071d136f6dc90d92dfd183893`, labeled below)
- **Host / OS**: Apple M5 (`10` logical CPUs, `32.0 GiB` RAM), macOS `27.2.1` (`26B131`), APFS (`/System/Volumes/Data`, `4096 B` blocks, `st_dev = 16777234`, `0` local snapshots)
- **Binary**: ReleaseSafe `/private/tmp/metafs-m3-bench/rel-out/bin/metafs` (`3,202,072` B / `3.05 MiB`, `metafs 0.1.0 / zig 0.16.0 / sqlite 3.55.0`; deleted in `finally:`, repo `zig-out/bin/metafs` untouched)
- **Tools**: `zig 0.16.0`, `cargo/rustc 1.95.0`, `ccache 4.14.4`, `sccache 0.15.0`, `cmake 4.3.2`, `ninja 1.13.2`, `Apple clang++ 21.0.0`, `git 2.54.0`
- **Pre-suite host load**: `loadavg_1m = 9.03` (Before `5e7fcb2`: `6.23`)

> **Executive Summary (Before `5e7fcb2` vs After `9427e47` vs `DESIGN.md §9.2` Targets)**
> - **PASS — `10k create` Method B P95**: **`2,203.71 → 274.60 ms` (`8.03×` faster)**, **`3.64×` under `< 1.0 s` target** (`5/5 used_method_b=true`).
> - **PASS — `10×` concurrent `10k create`**: **`6,925.12 → 2,130.10 ms` wall (`3.25×` faster)**, `10/10 ok`, `10/10` Method B, `0` `SQLITE_BUSY`, APFS **`58.67 MiB` (`statvfs`, `1.199×`) / `61.52 MiB` (`diskutil`, `1.258×`)** (target `< 1.5×`), `0` refs left after single `gc` (`5.28 ms`).
> - **PASS — Anti-stale matrix (real `metafs`)**: **C++ `4/4 PASS`** (up from `3/4`; `future_artifact_mtime` now clamps `+120 s` ephemeral files to `wall clock - 2s` and rebuilds `V1_BASE:OK` with `rc=0`) + **bonus Rust/Zig `2/2 PASS`**.
> - **PASS (reused) — Fair `metacodes` APFS `cp -cR` baseline (`n=3`)**: reused from `5e7fcb2` via `--skip-metacodes-cpcr` (`med 129.89 s`, `199.23 MiB` APFS, `zero_pollution_ok: true`; zero `metacodes` reads/writes in this run).
> - **HONEST MISS (much closer after `5.79×` / `2.73×` speedups, still slightly over end-to-end CLI target)**:
>   - **`50k diff --stat` P95**: **`454.57 → 78.56 ms` (`5.79×` faster)** — **`+18.56 ms` (`1.31×`) over `< 60 ms` target** (`4/5` samples `71.00–74.68 ms`, one `79.53 ms`; real CLI wall time incl. process startup, `discoverRepoRoot`, `inspectIndexFile`, and parallel `git diff --stat` + `git ls-files --others`).
>   - **`50k checkpoint` P95**: **`499.85 → 182.84 ms` (`2.73×` faster)** — **`+32.84 ms` (`1.22×`) over `< 150 ms` target** (med `174.10 ms`, min `161.50 ms`).
>   - *Note*: `10k` **Method A** (`--from` full-scan fallback) improved `4,702.10 → 1,462.01 ms` P95 (`3.22×` faster), still `> 1.0 s` as expected for non-Method-B fallback.

---

## 0. Before (`5e7fcb2`) vs After (`9427e47`) Comparison Table

| Benchmark Metric | Target (`§9.2`) | Before (`5e7fcb2`) | After (`9427e47`) | Speedup | Status |
| --- | ---: | ---: | ---: | ---: | :---: |
| **`10k init` (ms)** | — | `123.65` | **`69.07`** | `1.79×` | — |
| **`10k create` Method B med / P95 (ms)** | `< 1,000` P95 | `1,985.60 / 2,203.71` | **`257.79 / 274.60`** | **`7.70× / 8.03×`** | **PASS** |
| **`10k create` Method A `--from` med / P95 (ms)** | *(fallback)* | `3,853.49 / 4,702.10` | **`1,274.17 / 1,462.01`** | `3.02× / 3.22×` | *(fallback)* |
| **`10×` concurrent `10k create` wall (ms)** | `0 SQLITE_BUSY` | `6,925.12` | **`2,130.10`** | **`3.25×`** | **PASS** |
| **`10×` concurrent APFS `statvfs` ratio** | `< 1.5×` | `1.009×` (`49.35 MiB`) | **`1.199×` (`58.67 MiB`)** | — | **PASS** |
| **`50k init` (ms)** | — | `194.51` | **`120.76`** | `1.61×` | — |
| **`50k create` (ms, Method B)** | — | `8,301.03` | **`1,038.51`** | **`7.99×`** | — |
| **`50k diff --stat` med / P95 (ms)** | `< 60` P95 | `409.66 / 454.57` | **`71.63 / 78.56`** | **`5.72× / 5.79×`** | **FAIL (`+18.56 ms`)** |
| **`50k checkpoint` med / P95 (ms)** | `< 150` P95 | `479.93 / 499.85` | **`174.10 / 182.84`** | **`2.76× / 2.73×`** | **FAIL (`+32.84 ms`)** |
| **`50k rollback --to base` med / P95 (ms)** | `5/5` revert | `3,056.17 / 3,327.13` | **`1,794.67 / 1,904.73`** | `1.70× / 1.75×` | **Correctness PASS** |
| **`gc --purge-tombstones` (`10k B / 10k A / 10× / 50k`, ms)** | `0` refs left | `122.94 / 136.07 / 133.48 / 191.32` | **`4.39 / 5.06 / 5.28 / 13.46`** | **`14.2–28.0×`** | **PASS (`0` refs)** |
| **C++ 4-case anti-stale matrix** | `4/4` | `3/4` *(future Ninja loop)* | **`4/4`** | — | **PASS** |
| **Bonus Rust & Zig `future_artifact_mtime`** | `2/2` | `2/2` | **`2/2`** | — | **PASS** |

*Note*: `gc` sped up **`14.2–28.0×`** because `openRepoContextOrErr` switched from `git status --porcelain` to pure-Zig `discoverRepoRoot` (plus `50k` / `10k` fast paths). Before load was `6.23` vs After load `9.03` — Batch 2 achieved these gains under *higher* host load.

---

## 1. 10,000-File `metafs create` Latency & 10× Concurrency (`9427e47`)

Synthetic repo (`seed=42`): `10,000` nested `.rs`/`.cpp`/`.zig` files (`48.92 MiB`), `50` excluded `build/` files (`25.00 MiB`), `.git/` (`10.45 MiB`); single cloned working tree (`10,003` files excl. `.git/` & `build/`): **`51,291,858` B (`48.92 MiB`)**. Initialized with `--adapters cpp,rust,zig` (`init = 69.07 ms`).

### 1.1 Method B vs Forced `--from` Method A (`n=5` sequential)

| Mode | Wall median (ms) | Wall P95 (ms) | Min / Max (ms) | Internal `duration_ms` P95 | M0 §9.2 baseline (P95) | Target (`< 1.0 s`) | `used_method_b` | Single-GC refs left |
| --- | ---: | ---: | ---: | ---: | ---: | :---: | :---: | ---: |
| **Method B** (default `create`) | **257.79** | **274.60** | 248.30 / 275.96 | 270.80 | `175.44 ms` *(1.57×)* | **PASS** *(3.64× under)* | `5/5 true` | `0` (`4.39 ms`) |
| **Method A** (`--from` clone, no `.git`) | **1,274.17** | **1,462.01** | 1,251.61 / 1,505.82 | 1,458.40 | `1,296.90 ms` *(1.13×)* | *(fallback > 1.0 s)* | `5/5 false` | `0` (`5.06 ms`) |

*Raw wall samples (ms)*:
- Method B: `[269.149, 257.788, 275.963, 248.303, 253.789]` (`warnings = []`).
- Method A: `[1251.612, 1261.081, 1286.771, 1274.173, 1505.822]` (`warnings = []`).

### 1.2 10 Concurrent `metafs create` (10k repo)

| Metric | Measured (`9427e47`) | Target / Status |
| --- | --- | :---: |
| Succeeded / Method B / `SQLITE_BUSY` | **`10/10` / `10/10` / `0`** | **PASS** |
| Batch wall / per-create med / P95 | **`2,130.10 ms`** / `2,108.44 ms` / `2,120.87 ms` *(min `2,074.65`, max `2,121.30`)* | **PASS** *(3.25× faster vs `5e7fcb2`)* |
| APFS physical delta (`statvfs` `bavail` & `used`) | **`58.67 MiB`** (`61,521,920` B) = **`1.199×`** single cloned logical tree | **PASS** (`< 1.5×`) |
| APFS physical delta (`diskutil info`) | **`61.52 MiB`** = **`1.258×`** | **PASS** (`< 1.5×`) |
| `du -sk` sum of 10 `work/` dirs *(caveat)* | `652.27 MiB` = **`13.334×`** (`home` `du` = `0.18 MiB`) | Overcounts shared APFS extents + 4 KiB rounding |
| Host Git integrity & cleanup | `HEAD` unchanged, `status == ""`, `mid_refs = 10`, single `gc` left **`0` refs** (`5.28 ms`) | **PASS** |
| Host loadavg (`1m`) | `9.76` (pre) → `9.54` (post) | — |

---

## 2. 50,000-File State Operations (`n=5`, 10 Modified Files / Round)

Synthetic repo (`seed=99`): `50,000` source files (`243.75 MiB`), `build/` (`25.00 MiB`), `.git/` (`51.96 MiB`), generated in `24.1 s`. `init = 120.76 ms`, `create ws-50k = 1,038.51 ms` (`used_method_b = true`). Each round appended a unique marker to 10 distinct files, ran `diff --stat`, `checkpoint`, `rollback --to base`, verified all 10 files reverted, and confirmed `diff --against base --stat` returned `files_changed = 0`.

| Operation (`n=5`) | Median (ms) | P95 (ms) | Min / Max (ms) | M0 §9.2 baseline (P95) | Target | Status |
| --- | ---: | ---: | ---: | ---: | ---: | :---: |
| **`metafs diff --stat`** | **71.63** | **78.56** | 71.00 / 79.53 | `51.34 ms` *(1.53×)* | `< 60 ms` | **FAIL** *(+18.56 ms)* |
| **`metafs checkpoint`** | **174.10** | **182.84** | 161.50 / 184.13 | `128.43 ms` *(1.42×)* | `< 150 ms` | **FAIL** *(+32.84 ms)* |
| **`metafs rollback --to base`** | **1,794.67** | **1,904.73** | 1,597.21 / 1,909.01 | — | `5/5` clean revert | **Correctness PASS** |

*Per-iteration samples (`9427e47`)*:
- `diff_wall_ms`: `[71.003, 79.534, 71.634, 71.232, 74.684]` (all `files_changed = 10`).
- `ckpt_wall_ms`: `[177.663, 184.129, 174.099, 168.704, 161.504]` (`seq = 1..5`, all `unchanged = false`, `files_changed = 10`).
- `rollback_wall_ms`: `[1887.589, 1909.011, 1663.302, 1597.208, 1794.672]` (`5/5` `reverted_ok = true`, `post_rollback_files_changed = 0`).
- Single `gc --purge-tombstones` (`13.46 ms`): `refs_after_single_gc = []`.

*Why `diff` and `checkpoint` still sit `18–33 ms` above the raw M0 microbenchmark targets*: M0 measured bare `git diff --stat` (`51.34 ms`) and raw 4-call `checkpoint` (`128.43 ms`) inside a single shell loop without spawning `metafs`, opening SQLite, running `discoverRepoRoot` / `inspectIndexFile`, or running `git ls-files --others` concurrently alongside `git diff --stat`. Achieving `< 60 ms` / `< 150 ms` end-to-end on 50k files will likely require Git's `core.untrackedCache=true` or `core.fsmonitor` (outside Batch 2 scope). *(Script note: `_safe_rmtree` was hardened in `run_m3_scale_bench.py` to retry `ENOENT`/`ENOTEMPTY` races caused by background `git gc --auto` repacking `.git/objects/` during temp-dir cleanup.)*

---

## 3. 4-Case Anti-Stale Matrix (Real `metafs`, `9427e47`)

### 3.1 C++ (CMake + Ninja, `clang++ 21.0.0`, real `metafs exec` & `rollback`)

| Case | Setup / Adversarial Condition | Post-rollback mtime state | Default `rollback` result | Build `rc` / stdout | Pass? |
| --- | --- | --- | --- | --- | :---: |
| **1. `equal_timestamp`** | `V2_EDIT` built; `src`, `hdr`, and all `build/` files aligned to exact integer ts | `hdr > exe` (`bumped=true`) | `tracked_restored=1`, `gen=1` | `0` / **`V1_BASE:OK`** (`847.48 ms`) | **PASS** |
| **2. `future_artifact_mtime`** | `V2_FUTURE` built; all `18` files in `build/` pushed `+120 s` | `hdr=1798295592.0 > build_max=1798295590.0` (clamped to `now - 2s`) | `18` files clamped; warning emitted | `0` / **`V1_BASE:OK`** (`546.90 ms`) | **PASS** |
| **3. `deleted_header`** | `include/extra.h` deleted → rebuild failed (`rc=1`); rolled back to `base` | `hdr` bumped (`now`) | `header_restored=true`, `gen=1` | `0` / **`V1_BASE:OK`** (`256.83 ms`) | **PASS** |
| **4. `interrupted_build`** | `main.cpp.o` overwritten with truncated garbage, `build/probe` deleted, `exec exit 137` | `hdr` bumped (`now`) | Recovered without `--clean-build` | `0` / **`V1_BASE:OK`** (`278.79 ms`) | **PASS** |

- **Exact `future_artifact_mtime` rollback warnings (verbatim from JSON)**:
  1. `"artifact mtime scan skipped wildcard ephemeral pattern 'cmake-build-*'"`
  2. `"clamped 18 future-dated ephemeral artifact(s) to wall clock - 2s to avoid build tool clock-skew loops"`
- *Note*: Wildcard ephemeral directories (like `cmake-build-*`) are skipped by the clock-skew scanner — honest non-blocking caveat for projects using out-of-default wildcard build dirs.

### 3.2 Bonus Rust & Zig `future_artifact_mtime` Checks (`9427e47`)

| Language | Future timestamp (`+120 s`) | Post-rollback `src` / artifact mtime | Build `rc` / stdout | Pass? |
| --- | ---: | --- | --- | :---: |
| **Rust** (minimal std Cargo) | `1798295715.0` | `src=1798295595.83 > target_max=1798295593.83` (`gt_future=false`, `gt_art_after=true`) | `0` / **`RUST_V1_BASE`** | **PASS** |
| **Zig** (`zig build`) | `1798295721.0` | `src=1798295601.66` (`gt_future=false`, clamped) | `0` / **`ZIG_V1_BASE`** | **PASS** |

---

## 4. Fair `metacodes` APFS `cp -cR` Baseline (`n=3`, Reused from `5e7fcb2`)

> **Provenance note**: Skipped re-run in this `9427e47` invocation via `--skip-metacodes-cpcr` (`reused_from_commit: "5e7fcb27b7b395d75002573505495261d41d2ea7"`, blob `fe646c131f65999ba8eaef928d08e6a88c4efe5c:bench/results_m3_scale.json`). Zero reads/writes occurred inside `/Users/david/prj/cc-t2z/metacodes` during the `9427e47` run.

Exclusion set: `[".claude", ".git", ".zig-cache", "zig-out"]` (matching Wave 3D `naive_8x_baseline`; ignored `evals/runs/` and `tests/e2e/runs/` copied identically to Wave 3D MetaFS `r0..r2`; `build/eval.zig` present on all runs).

### 4.1 `cp -cR` `n=3` Raw Rounds (`5e7fcb2`)

| Round | 8× `cp -cR` prep (ms) | Create APFS `statvfs` (MiB) | Create APFS `diskutil` (MiB) | `exec` 8× `sandbox:helper -j2` |
| --- | ---: | ---: | ---: | --- |
| **`r0`** | `131,690.20` | `286.62` | `286.55` | `44,904.43 ms` (`8/8 ok`, P50 `44,684.10 ms`, RSS **`6,880.92 MiB`**, APFS `368.48 MiB`, `io_peak=219.83 MB/s`) |
| **`r1`** | `125,807.91` | `69.36` | `88.80` | *(create-only)* |
| **`r2`** | `129,886.98` | `199.23` | `199.23` | *(create-only)* |
| **Summary** | **med `129,886.98` / P95 `131,509.88`** | **med `199.23`** *(min `69.36`, max `286.62`)* | — | — |

### 4.2 Cross-Session Comparison (`metacodes`, 8 Agents)

*(Wave 3D MetaFS and `cp -R` numbers from [results_m2_w3d.json](file:///Users/david/prj/Metafs/bench/results_m2_w3d.json) on `ffc01cc`; `cp -cR` from `5e7fcb2`.)*

| Method (`excl = .git,.zig-cache,.claude,zig-out`) | Create wall (s) | Create APFS (MiB) | Exec 8× wall (s) | Total `create+exec` (s) | Peak RSS (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: |
| **Naive `cp -R`** *(Wave 3D, `n=1`)* | `299.96` | `13,817.82` | `40.39` | `340.36` | `6,595.66` |
| **Fair APFS `cp -cR`** *(`5e7fcb2`, `n=3` create / `r0` exec)* | `125.81–131.69` *(med `129.89`)* | `199.23` *(med)* | `44.90` | `176.59` *(r0)* | `6,880.92` |
| **MetaFS** *(Wave 3D `r0/r1/r2`, `n=3`, pooled `4/8`)* | **`8.42–8.98`** *(med `8.85`)* | `197.19–331.97` *(med `204.80`)* | `55.07 / 49.56 / 115.19*` | **`57.98–124.04`** | **`3,652.72–4,529.55`** |

*\*Wave 3D `r2` exec hit `462.58 MB/s` background `disk0` load.*

- **Honest takeaway**: APFS `clonefile` drives the `~69×` disk savings vs `cp -R` (`199.23` vs `13,817.82 MiB`), while MetaFS's directory-level `clonefile(2)` beats `/bin/cp -cR` file-by-file cloning by **`14.67×` at median create** (`8.85 s` vs `129.89 s`) and cuts peak RSS by **`1.52–1.88×`** (`3,652.72–4,529.55` vs `6,880.92 MiB`).
- **`metacodes` post-flight (`5e7fcb2` run)**: `HEAD = 4cf1b35ffe54257104ddf70942ba73f766e48693`, `status_short = ""`, `refs_metafs = ""`, identical top-level entries (**`zero_pollution_ok: true`**).

---

## 5. Remaining Open Items (Post-Batch 2)

1. **`50k diff --stat` (`78.56 ms` P95 vs `< 60 ms`) & `50k checkpoint` (`182.84 ms` P95 vs `< 150 ms`)**: huge wins (`5.79×` / `2.73×`) but still slightly over raw M0 targets. Closing the last `19–33 ms` requires `core.untrackedCache=true` or `core.fsmonitor` (worth evaluating only if 50k+ repos are a primary target; otherwise document as the real CLI-overhead ceiling).
2. **Wildcard ephemeral clock-skew warning**: `cmake-build-*` is skipped during `future_artifact_mtime` clamping (emitted explicitly as a warning).
