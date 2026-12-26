# MetaFS M0 Empirical Benchmark Results

- **Run timestamp (UTC)**: `2026-12-26T08:45:37Z` (initial suite) + `2026-12-26T09:35:25Z` (`ccache 4.14.4` supplement via `--ccache-only`)
- **Script**: [run_m0_bench.py](file:///Users/david/prj/Metafs/bench/run_m0_bench.py) (stdlib-only Python 3.9.6, reproducible via `python3 bench/run_m0_bench.py`)
- **Raw dataset**: [results_m0.json](file:///Users/david/prj/Metafs/bench/results_m0.json)
- **Design reference**: [DESIGN.md](file:///Users/david/prj/Metafs/DESIGN.md) (§4, §5.1, §5.2, §6.2, §9.1, §9.2)
- **Temp workspace**: `/private/tmp/metafs-m0-bench` (same APFS volume `st_dev = 16777234` as `/Users/david/prj/Metafs`; cleaned up on exit)

> **Executive Summary (4 Critical Findings vs `DESIGN.md`)**
> 1. **APFS `clonefile(2)` crushes latency and disk targets** — 10k-file repo clones in **74.7 ms median / 133.8 ms P95**; 10×10k parallel workspaces consume **33.21 MiB** real APFS delta vs **679.66 MiB** for `cp -R` (**20.5× less physical space**, 0.68× single logical repo size). Directory-level short-circuiting is mandatory (**10× faster** than file-by-file `clonefile` at 10k files).
> 2. **External Git `B0` Method A (`read-tree` + `add -A`) fails the `< 1.0 s` 10k target; copying host index + `core.checkStat=minimal` (Method B) beats it by 7.6×** — 10k `clonefile + B0`: **1,210.4 / 1,296.9 ms** (Method A) vs **160.1 / 175.4 ms** (Method B). Omitting `core.checkStat=minimal` after `clonefile` inode change slows `diff --stat` by **34× (10k)** and **61× (50k)**.
> 3. **Compiler cache reality check splits sharply between `ccache` and `sccache` (`DESIGN.md §6.2`/`§9.2`)**:
>    - **C/C++ (`ccache 4.14.4` — PASS, with 1 critical layout constraint)**: `DESIGN.md §6.2`'s exact recipe (`CCACHE_BASEDIR=<realpath(ws)>`, `CCACHE_NOHASHDIR=true`, `-ffile-prefix-map=<ws>=/metafs/ws`, `__FILE__` present) achieves **100.0% direct cache hit (26/26, `6,554.7 -> 267.9 ms`, 24.47×)** **ONLY when CMake `build/` lives inside `<work_dir>/build/`**. Placing `build/` outside `<work_dir>` (e.g., sibling `ephemeral/<node_id>/build/`) drops `ccache` straight to **0.0% (0/26)** because `CCACHE_BASEDIR` rewrites paths relative to `cwd` (`../ws1/src/...` vs `../ws2/src/...`). On `sccache 0.15.0`, default `SCCACHE_DIRECT=true` and `-ffile-prefix-map` both give **0.0%**; `100.0% (26/26, 5.61×)` requires `SCCACHE_DIRECT=false`, no `-ffile-prefix-map`, and no `__FILE__` macro.
>    - **Rust (`sccache 0.15.0` + `cargo 1.95.0`)**: (a) `CARGO_INCREMENTAL=1` **hard-fails** builds (`rc=101`, does not merely skip caching); (b) **distinct `CARGO_TARGET_DIR` paths yield 0.0% hits** even for fixed-path external crates; (c) **workspace-local path crates yield 0.0% hits across `ws1 -> ws2`** even with identical `CARGO_TARGET_DIR` and without `build.rs`/proc-macro.
>    - **Zig (`0.16.0`)**: `ZIG_GLOBAL_CACHE_DIR` caches only 1 shared runtime/stdlib artifact (`o=1`, ~43.4 MiB); all 4 project artifacts (`o=4`, ~19.8–22.1 MiB, including C unit) sit in `ZIG_LOCAL_CACHE_DIR`, limiting isolated-local speedup to **1.40× (Debug) / 1.19× (ReleaseSafe)**.
> 4. **M0 Exit-Gate Recommendation on Rust `warm_target_cow`**: **Do NOT leave `warm_target_cow: false` under the assumption that `sccache` covers v1 — promote opt-in `warm_target_cow` (dependency-only or pre-warmed `target/` with `incremental/` stripped) to v1/M2 scope and validate on a real crates.io workspace.** See [§6 Recommendation](#6-m0-exit-gate-recommendation-rust-warm_target_cow).

---

## 1. Environment & Tool Versions

| Item | Value |
| --- | --- |
| OS / Build | macOS 27.2.1 (`26B131`), `macOS-27.2.1-arm64-arm-64bit` |
| Hardware | Apple M5, 10 logical CPUs, 32.0 GiB RAM (`34,359,738,368` B) |
| Filesystem | APFS (`/System/Volumes/Data`, allocation block size `4,096` B) |
| Volume match | `/Users/david/prj/Metafs` & `/private/tmp/metafs-m0-bench` both `st_dev = 16777234` (`same_volume = true`) |
| Local APFS snapshots | `0` (`tmutil listlocalsnapshots /` empty during run) |
| `clonefile(2)` | Available via `/usr/lib/libSystem.B.dylib`, `CLONE_NOFOLLOW = 0x0001` |
| `zig` | `0.16.0` |
| `cargo` | `cargo 1.95.0 (f2d3ce0bd 2026-03-21)` |
| `rustc` | `rustc 1.95.0 (59807616e 2026-04-14)` |
| `sccache` | `sccache 0.15.0` |
| **`ccache`** | **`ccache version 4.14.4`** *(installed via `brew install ccache` for supplement run `2026-12-26T09:35:25Z`; was `MISSING` during the initial `08:45:37Z` run)* |
| `cmake` | `cmake version 4.3.2` |
| `ninja` | `1.13.2` |
| `clang` / `clang++` | `Apple clang version 21.0.0 (clang-2100.3.34.2)` |
| `git` | `git version 2.54.0 (Apple Git-157)` |
| `python3` | `3.9.6` |

*Percentile method*: linear interpolation (`k = (n - 1) * p / 100`), matching NumPy's default. Note small `n` (`n = 3` on 50k) makes P95 close to max; all raw samples are preserved in [results_m0.json](file:///Users/david/prj/Metafs/bench/results_m0.json).

---

## 2. APFS `clonefile(2)` vs `cp -cR` vs `cp -R`

Synthetic repos contain nested `src/mod_00..19/sub_00..09/` trees with 2–8 KB `.rs`/`.cpp`/`.zig` files, a real committed `.git/` directory, `.gitignore`, `.env.local`, and a synthetic excluded `build/` directory (50 files, `25.0 MiB`).

### 2.1 Clone Latency (with early exclusion of `.git/` and `build/`)

| Repo Size (src / `.git` / `build`) | Method | `n` | Median (ms) | P95 (ms) | Min / Max (ms) | vs `clonefile` short-circuit |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| **1,000 files** (5.0 / 1.1 / 25.0 MiB) | `clonefile` dir short-circuit | 10 | **7.12** | **10.02** | 6.79 / 11.94 | 1.0× |
| | `clonefile` file-by-file walk | 10 | 83.31 | 124.23 | 79.45 / 124.86 | 11.7× slower |
| | `/bin/cp -cR` | 10 | 109.45 | 119.00 | 107.61 / 121.69 | 15.4× slower |
| | `/bin/cp -R` | 10 | 194.54 | 199.44 | 186.53 / 202.90 | 27.3× slower |
| **10,000 files** (48.92 / 10.45 / 25.0 MiB) | `clonefile` dir short-circuit | 7 | **74.69** | **133.82** | 72.74 / 157.21 | 1.0× |
| | `clonefile` file-by-file walk | 7 | 748.30 | 771.59 | 742.16 / 773.61 | 10.0× slower |
| | `/bin/cp -cR` | 7 | 844.76 | 866.85 | 832.70 / 867.83 | 11.3× slower |
| | `/bin/cp -R` | 5 | 1,638.90 | 1,655.43 | 1,614.82 / 1,657.64 | 21.9× slower |
| **50,000 files** (243.7 / 51.95 / 25.0 MiB) | `clonefile` dir short-circuit | 3 | **647.01** | **668.80** | 586.35 / 671.22 | 1.0× |
| | `clonefile` file-by-file walk | 3 | 5,800.91 | 6,212.82 | 4,850.44 / 6,258.59 | 9.0× slower |
| | `/bin/cp -cR` | 3 | 5,002.26 | 5,043.48 | 4,683.77 / 5,048.07 | 7.7× slower |
| | `/bin/cp -R` | 1 | 13,872.51 | 13,872.51 | 13,872.51 / 13,872.51 | 21.4× slower |

Verified on all 3 sizes: `git_excluded = true`, `build_excluded = true`, and **`inode_changed = true`** (e.g., 10k sample inode `376962629 -> 377005558`).

*Takeaway*: Calling `clonefile(2)` on non-excluded top-level directories is **9–12× faster** than walking file-by-file (and **8–15× faster** than `/bin/cp -cR`, which performs per-entry traversal + fork/exec). A native Zig implementation should avoid nested recursive walks whenever a subtree contains no exclusion rule match. Note Python `ctypes` adds minor overhead relative to Zig, so Zig should match or beat these numbers.

### 2.2 Real Physical Disk Delta (10 parallel workspaces of the 10k-file repo)

Single cloned workspace: `10,003` files, **`51,291,858` B (`48.92 MiB`) logical**, **`68,395,008` B (`65.23 MiB`) `du`/4 KiB-block-rounded** (`st_blocks * 512`).

| Metric (10 workspaces) | `clonefile` (10×) | `/bin/cp -R` (10×) |
| --- | ---: | ---: |
| Batch elapsed time | **847.03 ms** | 28,092.63 ms (**33.2× slower**) |
| Sum logical bytes (`st_size`) | 489.16 MiB (`512,918,580` B) | 489.16 MiB (`512,918,580` B) |
| `du -sk` reported bytes | **652.27 MiB** (overcounts shared extents!) | 652.27 MiB |
| `sum(st_blocks * 512)` | **652.27 MiB** (overcounts shared extents!) | 652.27 MiB |
| **`diskutil info` Volume Used delta** | **+33.21 MiB** (`34,828,288` B) | **+679.66 MiB** (`712,679,424` B) |
| **`os.statvfs` Used delta** | **+33.04 MiB** (`34,648,064` B) | **+679.66 MiB** (`712,679,424` B) |
| Physical delta / single logical repo | **0.679×** (`diskutil`) / **0.676×** (`statvfs`) | **13.895×** |

*Measurement methodology & caveats*: macOS `du` and `stat.st_blocks` count logical allocated blocks per inode and **do not deduplicate shared APFS clone extents**, so both falsely report `652.27 MiB` for `clonefile`. Physical delta was measured via `os.sync()` + 1.5 s settle + `os.sync()` bracketing both `diskutil info /System/Volumes/Data` (`Volume Used Space` exact bytes) and `os.statvfs`, with 0 local APFS snapshots active. Background macOS writes can add small noise (notice `diskutil` and `statvfs` agree within `0.17 MiB`). The `~33 MiB` delta for 100,030 cloned files is real APFS inode + directory B-tree metadata (~348 B/file), matching the `679.66 - 652.27 ≈ 27.4 MiB` metadata overhead seen in `cp -R`.

---

## 3. External Git Index (`GIT_DIR` / `GIT_WORK_TREE` / `GIT_INDEX_FILE`)

Verified on both 10k and 50k repos: `ws_has_ancestor_git = false`, `host_head_unchanged = true`, `host_index_unchanged = true`.

### 3.1 `B0` Baseline Freeze: Method A (`read-tree`) vs Method B (copy host index + `checkStat=minimal`)

| Repo | Method | Clone med / P95 (ms) | Freeze med / P95 (ms) | Total `clone + B0` med / P95 (ms) | Dirty `commit-tree` (ms) |
| --- | --- | ---: | ---: | ---: | ---: |
| **10k** (`n=7`) | **A**: `read-tree` + `add -A` (literal `DESIGN.md §5.2`) | 77.67 / 99.83 | 1,137.97 / 1,197.07 | **1,210.44 / 1,296.90** *(misses `< 1.0 s`)* | — |
| **10k** (`n=7`) | **B**: copy host `index` + `checkStat=minimal` + `add -A` | *(included in total)* | 84.20 / 94.30 | **160.15 / 175.44** *(7.6× faster!)* | 95.83 |
| **50k** (`n=3`) | **A**: `read-tree` + `add -A` | 503.58 / 590.33 | 6,434.58 / 7,429.69 | **6,927.88 / 8,019.00** | — |
| **50k** (`n=3`) | **B**: copy host `index` + `checkStat=minimal` + `add -A` | *(included in total)* | 328.77 / 335.06 | **886.64 / 898.51** *(7.8× faster!)* | 329.29 |

*Root cause*: `git read-tree <HEAD>` populates the index with zeroed `lstat` cache fields, forcing the immediately following `git add -A` to re-hash every file's content. Copying `<host>/.git/index` and running `git -c core.checkStat=minimal add -A` preserves stat cache entries while ignoring the new `clonefile` inodes (and avoids touching the host index). **M1 (`src/git`) should adopt Method B (falling back to Method A only for unborn/empty repos or missing host index).**

### 3.2 `core.checkStat=minimal` vs `default` A/B (10 modified files)

**A. Post-clone inode-mismatch** (freshly copied host index on every iteration; genuine inode mismatch):

| Repo | Op | `checkStat=minimal` med / P95 (ms) | `checkStat=default` med / P95 (ms) | Speedup |
| --- | --- | ---: | ---: | ---: |
| **10k** (`n=10`) | `diff --stat` | **16.71 / 31.92** | 569.92 / 1,087.93 | **34.1×** |
| | `status --short` | **23.20 / 24.44** | 238.48 / 244.08 | **10.3×** |
| | `checkpoint` (4 git cmds) | **51.95 / 56.05** | 295.46 / 319.23 | **5.7×** |
| **50k** (`n=3`) | `diff --stat` | **53.48 / 234.44** *(sample 0: 254.55; then 53.48, 50.46)* | 3,289.17 / 7,256.52 | **61.5×** |
| | `status --short` | **78.07 / 78.44** | 1,380.09 / 1,429.01 | **17.7×** |
| | `checkpoint` (4 git cmds) | **126.91 / 134.52** | 1,560.92 / 1,690.87 | **12.3×** |

**B. Steady-state post-`B0`** (external index already aligned with cloned inodes):

| Repo | Op | `checkStat=minimal` med / P95 (ms) | `checkStat=default` med / P95 (ms) |
| --- | --- | ---: | ---: |
| **10k** (`n=10`) | `diff --stat` | **18.44 / 20.07** | 17.83 / 762.44 *(sample 0 spike: 1,371.13 ms)* |
| | `diff-files --name-only` | **17.30 / 18.40** | 16.78 / 17.65 |
| | `checkpoint` (4 git cmds) | **61.48 / 66.45** | 57.87 / 59.44 |
| **50k** (`n=3`) | `diff --stat` | **50.55 / 51.34** | 59.40 / 6,897.35 *(sample 0 spike: 7,657.12 ms)* |
| | `diff-files --name-only` | **48.75 / 49.58** | 54.56 / 59.71 |
| | `checkpoint` (4 git cmds) | **123.91 / 128.43** | 140.49 / 154.45 |

*Note on `default` sample-0 spikes*: Switching from `minimal` to `default` on an index written under `minimal` triggered a one-time full-tree re-hash (`1.37 s` on 10k, `7.66 s` on 50k) because `minimal` leaves non-minimal stat fields mismatched/stale for `default`. This reinforces `DESIGN.md §5.1`: **never mix `default` and `minimal` on the same external index — always pass `-c core.checkStat=minimal` unconditionally.**
*Note on 50k `< 50 ms` target*: `diff-files` (`49.58 ms` P95) barely clears `50 ms`, `diff --stat` (`51.34 ms` P95) misses by `1.3 ms`, and `checkpoint` (`128.43 ms` P95) exceeds it because it forks 4 sequential `git` processes (`add -A`, `write-tree`, `commit-tree`, `update-ref`) and scans 50k paths.

---

## 4. Cross-Path Compiler Cache Hit Rate & Speedup (`ws1 -> ws2`)

All `sccache` experiments used isolated `SCCACHE_DIR` + dedicated ephemeral `SCCACHE_SERVER_PORT` with daemon shutdown after each run (`pgrep -lf sccache` verified empty afterward).

### 4.1 Zig 0.16.0 (`ZIG_GLOBAL_CACHE_DIR` + C unit)

Project: 12 comptime/generic Zig modules + `src/c_helper.c` (`addCSourceFile`, `-O2 -Wall`, `link_libc = true`) + executable. Verified `ws2_has_dot_zig_cache = false` and `outputs_match = true`.

| Optimize | `ws1` cold (ms) | `ws2` isolated local (ms) | Speedup (iso) | `ws2` reusing `ws1` local (ms) | `ws2` 1-file edit (ms) | Global cache (`o/` / bytes / `ws2` delta) | Local cache (`o/` / bytes) |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- |
| `Debug` | 6,008.20 | 4,299.48 | **1.40×** | 1,051.46 (**5.71×**) | 912.29 | `o=1` / 43.44 MiB / `+6,028 B` (`+0` `o/`) | `o=4` / 22.13 MiB |
| `ReleaseSafe` | 9,258.27 | 7,768.23 | **1.19×** | 4,235.57 (**2.19×**) | 4,389.44 | `o=1` / 43.44 MiB / `+6,035 B` (`+0` `o/`) | `o=4` / 19.82 MiB |

*Interpretation*: `ZIG_GLOBAL_CACHE_DIR` successfully avoided rebuilding the shared runtime/stdlib artifact (`+0` new `o/` dirs, `+6 KiB` delta), saving `~1.5–1.7 s` (`~19–28%` wall-clock). **However, all 4 workspace object artifacts (Zig modules + `c_helper.c`, `~20–22 MiB`) landed in `ZIG_LOCAL_CACHE_DIR`**, which is isolated per workspace. Reusing `ws1`'s local cache cut `Debug` down to `1.05 s` (`5.71×`), proving `ZIG_GLOBAL_CACHE_DIR` alone does **not** give ≥90% cross-path hit rate for a workspace's own Zig/C code.

### 4.2 C/C++ (CMake 4.3.2 + Ninja 1.13.2 + Apple clang++ 21.0.0)

Project: 25 template-heavy `.cpp` translation units (`STATIC` lib) + `src/main.cpp` executable (`26` TUs total), `-O2 -g`; `build/` footprint is `22.0 MiB` (`23.08–23.10 MB`).

#### A. `ccache 4.14.4` (`DESIGN.md §6.2` primary launcher; supplement run `2026-12-26T09:35:25Z`)

All runs passed `CCACHE_DIR=<isolated>`, `CCACHE_BASEDIR=<realpath(ws)>`, `CCACHE_NOHASHDIR=true`, `CCACHE_SLOPPINESS=pch_defines,time_macros,locale`, `CMAKE_CXX_COMPILER_LAUNCHER=ccache`.

| Case | `build/` inside `ws`? | `-ffile-prefix-map` | `__FILE__` macro | `ws1` cold (ms) | `ws2` warm (ms) | Speedup | `ws2` hit rate (direct / preproc / miss) | `compile` / `archive+link` span in `ws2` (ms) |
| --- | :---: | :---: | :---: | ---: | ---: | ---: | ---: | ---: |
| **`inws_design_ffile_prefix_map_with_FILE`** *(exact `DESIGN.md §6.2`)* | **yes** | **yes** | **yes** | **6,554.66** | **267.88** | **24.47×** | **100.0%** (`26 / 0 / 0`) | **115 / 137** |
| `inws_no_prefix_map_with_FILE` | yes | no | yes | 5,333.72 | 273.31 | 19.52× | **100.0%** (`26 / 0 / 0`) | 116 / 141 |
| `inws_no_prefix_map_no_FILE` | yes | no | no | 6,028.75 | 252.26 | 23.90× | **100.0%** (`26 / 0 / 0`) | 108 / 129 |
| `outws_ephemeral_trap_no_prefix_no_FILE` | **no** | no | no | 5,898.89 | 6,367.34 | 0.93× | **0.0%** (`0 / 0 / 26`) | 6,182 / 168 |

*Critical layout finding (verified via `CCACHE_DEBUG=true` input-text dump)*:
- When `build/` is **inside** `<work_dir>/build/`, `ccache` rewrites absolute paths under `CCACHE_BASEDIR` to `../src/tu_XX.cpp` for both `ws1` and `ws2`, achieving **100.0% direct cache hits (26/26)** even with `-ffile-prefix-map=<ws>=/metafs/ws` and `__FILE__` (CMake configure took `387–426 ms`; `ws2` `cache_size_kibibyte` unchanged at `4,632 KiB` / `52` files).
- When `build/` is **outside** `<work_dir>` (e.g., `~/.metafs/repos/<id>/ephemeral/<node_id>/build/` per `DESIGN.md §2.4`), `CCACHE_BASEDIR` produces `../ws1/src/tu_XX.cpp` vs `../ws2/src/tu_XX.cpp` in `### inputfile`, dropping hit rate from **100.0% straight to 0.0% (0/26)** and doubling cache storage (`4,644 -> 9,264 KiB`). **M1/M2 MUST keep CMake `build/` inside `<work_dir>/build/` (excluded from `clonefile` and ignored by Git), not in a sibling `ephemeral/<node_id>/` directory.**
- *Timing caveat*: `ccache` cold `ws1` builds (`5.33–6.55 s`) ran in a separate session ~50 min after the `sccache` run (`3.13–3.74 s`), so treat warm `ws2` absolute time (`252–273 ms`, link `129–141 ms`) vs `sccache` (`564 ms`, link `78 ms`) rather than cross-session cold speedup ratios as the cleaner comparison.

#### B. `sccache 0.15.0` (initial run `2026-12-26T08:45:37Z`, fallback/comparison)

Ninja `.ninja_log` link/archive span was `75–89 ms` (`~2–3%` of cold compile span `3.0–3.6 s`; `~14%` of warm hit span `555 ms`).

| Case | `SCCACHE_DIRECT` | `-ffile-prefix-map` | `__FILE__` macro | `ws1` build (ms) | `ws2` build (ms) | Speedup | `ws2` hit rate (hits / reqs) | `compile` / `archive+link` span in `ws2` (ms) |
| --- | :---: | :---: | :---: | ---: | ---: | ---: | ---: | ---: |
| `design_ffile_prefix_map_direct_true` *(matches `DESIGN.md §6.2`)* | `true` | yes | yes | 3,739.03 | 3,642.49 | 1.03× | **0.0% (0/26)** | 3,542 / 89 |
| `ffile_prefix_map_direct_false` | `false` | yes | yes | 3,165.64 | 2,999.29 | 1.06× | **0.0% (0/26)** | 2,914 / 76 |
| `no_prefix_map_with_FILE_direct_false` | `false` | no | yes | 3,126.05 | 3,127.08 | 1.00× | **3.85% (1/26)** *(only `main.cpp`)* | 3,039 / 79 |
| `no_prefix_map_no_FILE_direct_true` | `true` | no | no | 3,223.88 | 3,153.90 | 1.02× | **0.0% (0/26)** | 3,069 / 77 |
| **`no_prefix_map_no_FILE_direct_false`** | **`false`** | **no** | **no** | **3,163.17** | **564.07** | **5.61×** | **100.0% (26/26)** | **484 / 78** |
| `same_ws_sanity_direct_true` *(same `ws1`)* | `true` | no | yes | 3,320.49 | 309.53 | 10.73× | **100.0% (26/26)** | 232 / 76 |

*Two critical `sccache 0.15.0` gotchas* (all runs passed `SCCACHE_BASEDIRS=<realpath(ws)>`):
1. **`SCCACHE_DIRECT=true` (the `sccache 0.15.0` default `use_preprocessor_cache_mode`) returns 0.0% cross-path hits** even without `-ffile-prefix-map` and without `__FILE__`.
2. **`-ffile-prefix-map=<ws>=/metafs/ws` kills `sccache` cross-path hits (100% -> 0%)**, because `sccache` hashes the literal compiler argument string (verified via `SCCACHE_LOG=trace`), which differs between `ws1` and `ws2`. Also note CMake configure added `~201–254 ms` (first cold run `626 ms`).
3. **Conclusion**: Use **`ccache`** (NOT `sccache`) for C/C++ in MetaFS v1, with `build/` inside `<work_dir>/build/`.

### 4.3 Rust (Cargo 1.95.0 + rustc 1.95.0 + `sccache 0.15.0`, 100% offline)

Workspace: 1 zero-dep `proc-macro` crate (`bench_macros`), 9 layered generic/const-generic local `lib` crates (`lib_core` includes a `build.rs` writing `OUT_DIR/generated.rs` and `cargo:rustc-env`), and 1 binary crate (`bench_app`).

| Experiment | `ws1` cold (ms) | `ws2` / ctrl (ms) | Speedup | Cache hit rate (hits / cacheable) | Non-cacheable reqs (`not_cached`) | `target/` size |
| --- | ---: | ---: | ---: | ---: | --- | ---: |
| `remap_debug` (`inc=0`, `--remap-path-prefix`, diff `target`) | 2,395.58 | 1,630.76 | 1.47× | **0.0% (0/9)** | 6 (`crate-type:3, missing input:2, -:1`) | **8.53 MiB** |
| `remap_release` (`inc=0`, `--remap-path-prefix`, diff `target`) | 2,923.13 | 2,389.62 | 1.22× | **0.0% (0/9)** | 7 (`crate-type:4, missing input:2, -:1`) | **4.96 MiB** |
| `noremap_debug_control` (`inc=0`, no remap, diff `target`) | 2,112.04 | 1,651.94 | 1.28× | **0.0% (0/9)** | 6 | — |
| `ws2` bottom-layer comment edit (`lib_core`, Debug) | — | 884.48 | — | 11.11% (1/9) | 1 (`crate-type:1`) | 8.53 MiB |
| `ws2` bottom-layer comment edit (`lib_core`, Release) | — | 1,586.28 | — | 11.11% (1/9) | 1 (`crate-type:1`) | 4.96 MiB |
| Ctrl: **same `ws1` + same `target_dir`** (wiped) | 2,034.33 | 1,179.58 | 1.72× | **100.0% (9/9)** | 6 | — |
| Ctrl: **same `ws1` + diff `target_dir`** | 2,034.33 | 1,971.44 | 1.03× | **0.0% (0/9)** | 6 | — |
| Ctrl: **`+ext_dep` fixed-path crate**, `ws2` + **same `target_dir`** | 1,558.58 | 1,144.87 | 1.36× | **25.0% (1/4)** *(only `ext_dep` hit!)* | 7 | — |
| Ctrl: **`+ext_dep` fixed-path crate**, `ws2` + **diff `target_dir`** | 1,558.58 | 1,118.99 | 1.39× | **0.0% (0/4)** *(even `ext_dep` missed!)* | 6 | — |
| Ctrl: **`CARGO_INCREMENTAL=1`** | — | **FAIL (`rc=101`)** | — | N/A (`0` writes, `0` hits) | `sccache: incremental compilation is prohibited: Unset CARGO_INCREMENTAL to continue.` | — |

**Phase breakdown** (from `cargo build --offline --message-format=json` wall-clock timestamps):
- `remap_debug` `ws2` (`1,630.76 ms`): `build_script_compile` done `223 ms`, `proc_macro` done `245 ms`, `build_script` run done `415 ms` (**25.4%** of total before first lib finishes!), 9 `lib` crates done `1,544 ms`, `bin_link` tail `84.64 ms` (**5.2%**).
- `remap_release` `ws2` (`2,389.62 ms`): `build_script_compile` `243 ms`, `proc_macro` `299 ms`, `build_script` run `445 ms` (**18.6%**), 9 `lib` crates `2,292 ms`, `bin_link` tail `94.33 ms` (**3.9%**).
- *Note*: `ws1` -> `ws2` showed `1.22–1.47×` speedup despite **0.0%** `sccache` hits because of warm OS page cache and `rustc`/`sccache` binary caching (not cache artifact hits — `cache_size_bytes` doubled verbatim: `587,238 B -> 1,174,457 B` in debug, `352,203 B -> 704,406 B` in release!).

*Exact root causes verified via `SCCACHE_LOG=trace`*:
1. **`CARGO_INCREMENTAL=1` is a hard build failure** in `sccache 0.15.0` (`rc=101` on `sccache rustc -vV`), contradicting `DESIGN.md §6.2`'s softer phrasing ("跳过缓存"). `metafs exec` MUST force `CARGO_INCREMENTAL=0` whenever `RUSTC_WRAPPER=sccache` is injected.
2. **`CARGO_TARGET_DIR` path mismatch breaks ALL `sccache` Rust hits** (even for external fixed-path dependencies!): `sccache` hashes `--out-dir`, `-L dependency=...`, and `--extern ...` absolute paths. Switching `td1 -> td2` on the *identical* `ws1` dropped hits from **9/9 (100.0%) -> 0/9 (0.0%)**.
3. **Workspace-local path crates miss across `ws1 -> ws2` regardless**: even with identical `CARGO_TARGET_DIR`, no `--remap-path-prefix`, no `build.rs`, and no `proc-macro`, local crates got `0/3` across `ws1 -> ws2` (only the fixed-path `ext_dep` hit `1/4 = 25.0%`).
4. **Always uncacheable**: `proc-macro` (`crate-type`), `build.rs` compile (`custom-build` bin), and final `bin` crate (`crate-type`) — 6–7 non-cacheable invocations per build (note `missing input` includes `rustc -vV` probes).

*Caveat on synthetic Rust workspace size*: Our offline workspace has zero crates.io dependencies, so `target/` is only `5.0–8.5 MiB` and `bin_link` is `85–94 ms`. On real-world Rust repos (200–500 crates, `1–10 GiB` `target/`), uncacheable `proc-macro` + `build.rs` + `syn`/`serde` + link costs dominate far more heavily — and `CARGO_TARGET_DIR` path variance wipes out third-party `sccache` hits completely.

---

## 5. Comparison Against `DESIGN.md §9.2` Targets

| Dimension | `DESIGN.md §9.2` Target | M0 Measured Result | Status |
| --- | --- | --- | --- |
| **Clone + `B0` (10k files)** | P95 **< 1.0 s** | Method A (`read-tree`): **1,296.90 ms** P95<br>Method B (copy index + `minimal`): **175.44 ms** P95 *(clone alone: `133.82 ms`)* | **FAIL** for Method A; **PASS (5.7× margin)** for Method B |
| **State ops (50k files, 10 modified)** | P95 **< 50 ms** | `diff-files`: **49.58 ms** P95 (`minimal`)<br>`diff --stat`: **51.34 ms** P95 (`minimal`)<br>`checkpoint`: **128.43 ms** P95 (`minimal`, 4 git forks)<br>*(10k steady: `diff` `20.07 ms`, `ckpt` `66.45 ms` P95)* | **BORDERLINE / PARTIAL MISS** on 50k (`diff --stat` +1.3 ms; `checkpoint` 2.6× over due to 4 forks) |
| **Disk delta (10 parallel 10k ws)** | **< 1.5×** single source | **0.679×** single logical (`33.21 MiB` vs `48.92 MiB`; `cp -R`: `13.90×`) | **PASS (2.2× margin)** |
| **Zig cross-path cache** | ≥ 90% direct hit rate | Global cache reused 1/1 shared runtime artifact (`+0` new `o/`), **but** 4/4 app/C artifacts recompiled in local cache → **1.40× (Debug) / 1.19× (ReleaseSafe)** | **PARTIAL / MISLEADING TARGET** (`ZIG_GLOBAL_CACHE_DIR` only covers stdlib/runtime/packages, not workspace code) |
| **C++ cross-path cache** | `ccache` ≥ 90% | **`ccache 4.14.4` (in-ws `build/`): `100.0%` direct hit (`26/26`, `267.9 ms`, 24.47×)**.<br>`ccache` (out-of-ws `ephemeral/`): **`0.0% (0/26)`**.<br>`sccache 0.15.0` w/ `DESIGN.md` flags: `0.0%`; w/ `DIRECT=false`, no prefix-map, no `__FILE__`: `100.0%` | **PASS (with in-ws `build/` constraint)**; FAIL if `build/` moved to `ephemeral/` |
| **Rust cross-path cache** | `sccache` ≥ 80% cacheable | **0.0% (0/9)** local crates; **0.0% (0/4)** even with fixed-path `ext_dep` when `CARGO_TARGET_DIR` differs *(100% only on same `ws` + same `target_dir`)* | **FAIL** under current `DESIGN.md §6.2` architecture |
| Concurrency / rollback matrix / crash recovery | M1–M2 scope | Not part of M0 benchmark | **Deferred to M1–M2** |

---

## 6. M0 Exit-Gate Recommendation: Rust `warm_target_cow`

**Verdict: Elevate `warm_target_cow` into v1/M2 design scope (do NOT leave v1 relying solely on `sccache` with `warm_target_cow: false`).**

### Why the data forces this decision
1. **The premise behind deferring `warm_target_cow` is false on `sccache 0.15.0` + `rustc 1.95.0`**: `DESIGN.md §6.2` assumes `RUSTC_WRAPPER=sccache` + `CARGO_TARGET_DIR=<ephemeral_dir>/target` + `--remap-path-prefix` yields ≥80% cache hits on cacheable crates while leaving `warm_target_cow` for Stage 2. In reality, **per-workspace `CARGO_TARGET_DIR` produces `0.0%` `sccache` hits even for fixed-path external dependencies**, and workspace-local path crates also miss (`0.0%`) across distinct workspace roots.
2. **Even without `target_dir` mismatch, `proc-macro`, `build.rs`, and `bin` are unconditionally uncacheable** (6–7 uncacheable requests in a tiny 11-crate workspace; `build.rs` + `proc-macro` consumed 18.6–25.4% of `ws2` wall time here and far more in real crates.io trees with `syn`/`serde`/`tonic`/`openssl-sys`).
3. **APFS `clonefile(2)` makes pre-warmed CoW cloning cheap**: directory-level `clonefile` is `~75 ms` for 10k files with near-zero physical disk overhead for unchanged files.

### Recommended Action Plan (ordered by leverage)
1. **Design & validate a dependency-warm `warm_target_cow` mode for v1/M2 (opt-in flag ready in v1, benchmarked on a real crates.io repo first)**:
   - Pre-build third-party dependencies once into a golden `<cache>/rust-warm-target/` (with `CARGO_INCREMENTAL=0`, stripping `incremental/`), then APFS `clonefile` / Linux `FICLONE` it into each workspace's `<ephemeral_dir>/target`.
   - Keep `warm_target_cow` **configurable** (and test link/disk amplification honestly on a real 200+ crate workspace, since LayerFS saw 4.5–5 GB relinks on core crate edits). Do **not** blindly flip it on for every repo before measuring one real multi-hundred-crate Cargo workspace (risk: `build.rs` `OUT_DIR` path baking + large test binary relinks).
2. **Update `DESIGN.md §5.2`, `§6.2`, and `§9.2` before M1/M2 coding**:
   - **§5.2 (`git`)**: Switch `B0` freeze from `read-tree` (1,297 ms P95 on 10k) to **copy host `index` + `-c core.checkStat=minimal`** (175 ms P95 on 10k; 899 ms on 50k). Add warning against mixing `checkStat=default` and `minimal`.
   - **§6.2 (`rust`)**: Document that `CARGO_INCREMENTAL=1` **hard-fails** `sccache 0.15.0` (`rc=101`), and that per-workspace `CARGO_TARGET_DIR` breaks `sccache` cross-path reuse. Also note an alternative worth testing in M2: `CARGO_TARGET_DIR` via fixed-path staging/symlink (only viable if serialized or container/namespace-isolated, NOT concurrent native host) vs `warm_target_cow` vs `cargo-chef`-style dep caching.
   - **§2.4 & §6.2 (`cpp`)**: Keep `ccache` as the primary C/C++ launcher (`100.0%` direct hit with `CCACHE_BASEDIR`, `CCACHE_NOHASHDIR=true`, `-ffile-prefix-map`). **Explicitly mandate that CMake `build/` stays inside `<work_dir>/build/`** (excluded from `clonefile` and ignored by Git), NOT under sibling `ephemeral/<node_id>/build/`, which drops `ccache` to **0.0%**. If falling back to `sccache`, set `SCCACHE_DIRECT=false` and omit varying `-ffile-prefix-map=<ws>=/metafs/ws`.
   - **§9.2 (`zig` & `50k git`)**: Narrow the Zig `≥90%` claim explicitly to stdlib/`compiler_rt`/fetched packages (not workspace source when `ZIG_LOCAL_CACHE_DIR` is isolated); note `50k` `checkpoint` is `128 ms` P95 (not `< 50 ms`) unless batching/reducing git subprocess spawns (e.g., `git commit-tree` + `update-ref` / `libgit2` / plumbing optimization).
3. **M2 validation gap to close**: Because the Rust workspace had zero crates.io dependencies, run one follow-up M2 benchmark on a real-world Cargo workspace comparing `sccache` vs `warm_target_cow` (cold, warm, and core-crate edit disk delta), and verify `ccache` behavior with non-trivial relative include paths / out-of-tree generated headers in a real CMake repo.
