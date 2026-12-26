# MetaFS Pre-M1 Cross-Path CoW Build-Cache Mini-Bench Results

- **Run timestamp (UTC)**: `2026-12-26T09:46:22Z`
- **Script**: [run_cow_cache_bench.py](file:///Users/david/prj/Metafs/bench/run_cow_cache_bench.py) (stdlib-only Python 3.9.6)
- **Raw dataset**: [results_cow_cache.json](file:///Users/david/prj/Metafs/bench/results_cow_cache.json)
- **Environment**: Apple M5 (10 CPUs, 32.0 GiB RAM), macOS 27.2.1 (`26B131`), APFS (`st_dev = 16777234`, `0` local snapshots), `zig 0.16.0`, `cargo/rustc 1.95.0`
- **Temp workspace**: `/private/tmp/metafs-cow-bench` (same APFS volume; deleted on exit)

> **Headline Findings**
> 1. **Rust `warm_target_cow` (`in_work_tree` `target/`, `CARGO_INCREMENTAL=0`, no `sccache`) achieves `100.0%` `fresh` across distinct absolute paths (`ws1 -> ws2`)**:
>    - Offline 12-crate + `ext_dep` (with `proc-macro` + `build.rs`): `clonefile` `3.06 ms`, `ws2` clean **`68.32 ms`** (`13/13 = 100.0%` fresh; **30.08×** vs cold `2,055.19 ms`, **24.06×** vs empty `1,643.69 ms`, **1.47×** of same-path warm `46.43 ms`).
>    - Real crates.io deps (`serde 1.0.229` + `serde_derive` + `serde_json 1.0.151` + `syn`/`quote`/`proc-macro2`/`zmij`/`memchr`/`itoa`, **6 build scripts**, `42.5 MiB` `target/`): `clonefile` `4.75 ms`, `ws2` clean **`70.03 ms`** (`18/18 = 100.0%` fresh, **`17/17` registry fresh**; **68.58×** vs cold `4,802.32 ms`, **62.36×** vs empty `4,366.97 ms`, **1.50×** of same-path warm `46.59 ms`).
>    - Moving `target/` out of the work tree (`ephemeral/ws2/target`) dropped offline `fresh` from **`13/13 -> 3/13 (23.08%)`** (`1,082.49 ms`) and real `serde_json` from **`18/18 -> 17/18 (94.44%)`** (`656.44 ms`, `real_dep_bench` recompiled). **Keep `target/` `in_work_tree` when using CoW seeding.**
> 2. **Zig 0.16.0 `.zig-cache` APFS `clonefile` across paths yields partial reuse (large speedup vs empty, NOT 0-rebuild)**:
>    - `Debug`: `clonefile` `3.43 ms`, `ws2_empty` `7,929.41 ms` -> `ws2_cow` **`2,019.82 ms`** (**4.76×** vs cold, **3.93×** vs empty, **10.54×** vs same-path warm `191.62 ms`), `o_reused = 4/4` (`+2` new `o/` dirs).
>    - `ReleaseSafe`: `clonefile` `0.99 ms`, `ws2_empty` `13,528.45 ms` -> `ws2_cow` **`8,428.63 ms`** (**1.82×** vs cold, **1.61×** vs empty, **38.62×** vs same-path warm `218.25 ms`), `o_reused = 4/4` (`+2` new `o/` dirs).

---

## 1. Zig 0.16.0: APFS `clonefile(ws1/.zig-cache -> ws2/.zig-cache)`

Fixture: 12 Zig comptime/generic modules + `src/c_helper.c` (`addCSourceFile`), shared `ZIG_GLOBAL_CACHE_DIR`, `ZIG_LOCAL_CACHE_DIR=<ws>/.zig-cache`. Outputs matched between `ws1` and `ws2_cow` in both modes (`outputs_match = true`).

| Optimize | `ws1` cold (ms) | `ws1` warm same-path (ms) | `ws2` empty (ms) | `clonefile` (ms) | `ws2` CoW clean (ms) | `ws2` CoW 1-file edit (ms) | vs cold / empty / warm | `.zig-cache/o` diff (`ws1 -> ws2_cow`) | `statvfs` delta (clone / post-build) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |
| `Debug` (`21.1 MiB` local) | 9,621.01 | 191.62 | 7,929.41 | **3.43** | **2,019.82** | 1,902.72 | **4.76×** / **3.93×** / 10.54× | `4/4` reused, `0` mod, `+2` added *(edit: `+1`)* | `8 KiB` / `6.96 MiB` |
| `ReleaseSafe` (`18.9 MiB` local) | 15,340.40 | 218.25 | 13,528.45 | **0.99** | **8,428.63** | 8,501.89 | **1.82×** / **1.61×** / 38.62× | `4/4` reused, `0` mod, `+2` added *(edit: `+1`)* | `1.01 MiB` / `14.65 MiB` |

*Interpretation*: All 4 original `o/` object dirs kept identical names, sizes, and `mtime_ns` (`reused_unchanged = 4/4`), saving `5.91 s` (`Debug`) and `5.10 s` (`ReleaseSafe`) vs empty `.zig-cache`. However, Zig still wrote **2 new `o/` entries** on the clean `ws2` build (roughly matching the 1-file edit time: `2.02 s` vs `1.90 s` Debug, `8.43 s` vs `8.50 s` ReleaseSafe), meaning the root executable manifest/artifact is path-sensitive and still recompiles/relinks across workspace path changes. Note `statvfs` deltas reflect transient APFS background noise + new rebuilt `o/` entries.

---

## 2. Rust: `warm_target_cow` (`clonefile(ws1/target -> ws2/target)`, `CARGO_INCREMENTAL=0`, no `sccache`)

All runs stripped `target/**/incremental` prior to `clonefile` (with `CARGO_INCREMENTAL=0`, `removed_dirs = 1, removed_bytes = 0` in both cases). Real crates.io test ran 100% offline from `~/.cargo/registry/cache`.

### 2.1 Summary Comparison

| Workspace | `target/` (`du`) | `clonefile` (ms) | `ws1` cold (ms) | `ws1` warm same-path (ms) | `ws2` empty (ms) | `ws2` CoW in-ws clean (ms) | vs cold / empty / warm | `ws2` CoW top edit (ms) | `ws2` CoW external `target` (ms) | `statvfs` delta (clone / post-clean) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: | --- |
| `offline_12crate_plus_ext` *(13 artifacts)* | 8.58 MiB | **3.06** | 2,055.19 | 46.43 | 1,643.69 | **68.32** (`13/13` = **100.0%**) | **30.08×** / **24.06×** / **1.47×** | 375.81 (`12/13`) | 1,082.49 (`3/13` = **23.08%**) | `84 KiB` / `164 KiB` |
| `real_crates_io_control` *(`serde` + `serde_derive` + `serde_json`, 18 artifacts, 6 build scripts)* | 42.50 MiB | **4.75** | 4,802.32 | 46.59 | 4,366.97 | **70.03** (`18/18` = **100.0%**, reg `17/17`) | **68.58×** / **62.36×** / **1.50×** | 608.86 (`17/18`) | 656.44 (`17/18` = **94.44%**, reg `17/17`) | `88 KiB` / `64 KiB` |

### 2.2 Per-Crate `fresh` Breakdown

- **`offline_12crate_plus_ext`**:
  - `ws2` CoW in-ws clean (`68.32 ms`): **13/13 fresh** (`ext_dep`, `build-script-build`, `bench_macros`, `lib_core`..`lib_runtime`, `bench_app`).
  - `ws2` CoW in-ws top edit (`bench_app/src/main.rs`, `375.81 ms`): **12/13 fresh**; only `bench_app(bin)` recompiled.
  - `ws2` CoW in-ws bottom edit (`lib_core/src/lib.rs`, `1,079.13 ms`): **3/13 fresh** (`ext_dep`, `build-script-build`, `bench_macros`); `lib_core..lib_runtime` + `bench_app` recompiled.
  - `ws2` CoW **external** `ephemeral/offline_ws2/target` clean (`1,082.49 ms`): **3/13 fresh**; **`lib_core` (with `build.rs` `OUT_DIR`) + all 8 downstream libs + `bench_app` recompiled!**
- **`real_crates_io_control`** (18 artifacts: 6× `build-script-build`, `unicode_ident`, `itoa`, `memchr`, `proc_macro2`, `quote`, `serde_core`, `zmij`, `syn`, `serde_json`, `serde_derive`, `serde`, `real_dep_bench`):
  - `ws2` CoW in-ws clean (`70.03 ms`): **18/18 fresh** (**17/17 registry crates fresh**, including `serde_derive` proc-macro and all 6 build scripts).
  - `ws2` CoW in-ws top edit (`src/main.rs`, `608.86 ms`): **17/18 fresh**; only `real_dep_bench(bin)` recompiled.
  - `ws2` CoW **external** `ephemeral/real_serde_json_ws2/target` clean (`656.44 ms`): **17/18 fresh** (`17/17` registry fresh); `real_dep_bench(bin)` recompiled.

---

## 3. Design Implications & Caveats

1. **Unified `placement = in_work_tree` win**: Just like `ccache` (`100%` in-ws vs `0%` external `ephemeral/`), Rust `warm_target_cow` achieved **`100.0%` `fresh` (`1.47–1.50×` same-path warm)** with `target/` inside `<work_dir>/target/`, whereas moving `target/` to external `ephemeral/<node_id>/target/` invalidated `lib_core` (`build.rs`) and `real_dep_bench`.
2. **Rust `warm_target_cow` is empirically validated** over `sccache 0.15.0` (`0.0%` cross-path hits on distinct `CARGO_TARGET_DIR`) as the primary cross-path reuse mechanism when `CARGO_INCREMENTAL=0` and `incremental/` is stripped.
3. **Zig `.zig-cache` CoW (`seed_mode = cow_from_parent | cow_from_warm_base`) is genuinely worthwhile** (`3.93×` Debug, `1.61×` ReleaseSafe vs empty cache), though `DESIGN.md §9.2` must NOT promise `1.5×` warm parity for Zig across paths (`10.54×` Debug / `38.62×` ReleaseSafe vs same-path warm due to `+2` rebuilt `o/` entries).
4. **Honest caveats**:
   - Real crates.io test had `18` artifacts (`42.5 MiB` `target/`), not a `200+` crate / `5 GiB` workspace where link-step write amplification on core edits is much larger.
   - A `build.rs` that bakes `OUT_DIR` or `CARGO_MANIFEST_DIR` into runtime string literals can retain the golden builder's path string inside cached artifacts until that crate rebuilds.
   - With `CARGO_INCREMENTAL=0`, Cargo still created an empty `incremental/` directory (`0` bytes), so stripping `target/**/incremental` remains clean hygiene.
   - Concurrent background system load affects absolute cold/warm timings (note `ws1_cold` Zig Debug `9.6 s` vs earlier M0 `6.0 s`); relative ratios within the same session and discrete `fresh` / `o/` counts are the robust metrics.
