# MetaFS

MetaFS is a copy-on-write (CoW) multi-workspace orchestrator for AI coding agents working on compiled-language repositories (C++, Rust, Zig).

## What It Solves

1. **Parallel isolated agent workspaces**: Spin up independent workspaces (`create`, `fork --at <ckpt>`) with isolated Git index files and hidden refs (`refs/metafs/*`), without polluting the host repository's working tree, branches, or `git status`.
2. **Near-zero APFS CoW disk overhead**: On macOS APFS, workspaces share unchanged file extents via `clonefileat` while keeping build artifacts (`build/`, `cmake-build-*`, `target/`, `.zig-cache/`, `zig-out/`) isolated per workspace. Benchmarked at `1.199x` (`statvfs`) / `1.258x` (`diskutil`) physical footprint for 10 concurrent 10k-file workspaces.
3. **Compiler-friendly caches, slot pooling, and anti-stale rollback**: Language adapters preserve `ccache`/`sccache` and Zig cache hits, `exec` enforces global memory/CPU build slot budgets with PGID durability, `warm` builds clean B0-keyed Rust `target/` caches in an external sibling directory, and `rollback` performs 4-class diff-only restores with anti-stale timestamp bumping and future-mtime clamping.

## Platform Support Matrix

| Platform / Filesystem | Status | Workspace Backend | Notes |
| --- | --- | --- | --- |
| macOS `aarch64` / APFS | **Production-ready (conditional)** | `clonefile` | Verified end-to-end (`10k create` P95 `317.55 ms` [`b01dc26`, `loadavg_1m=4.57`, concurrent release build] / `274.60 ms` [`9427e47`, `loadavg_1m=9.03`, standalone run]; `10x` concurrent `0 SQLITE_BUSY`; `12/12` 3-language anti-stale matrix and `metacodes` 8-agent dogfood `8/8` pass [`0 SQLITE_BUSY`, `native_gc_zero_refs_without_fallback`, `zero_pollution_ok`] re-verified on `fb2e333` [`loadavg_1m=3.22`]) |
| Linux `aarch64` / `x86_64` (`ext4` / `overlay`) | **Preview-only** | `copy_fallback` | Verified in `linux/arm64` Docker (`--init` and non-`--init` `12/12` pass, `pool init` staging/trust checks, `getdents64` `/proc` zombie leader reclaim); no block-level CoW |
| Linux `btrfs` / `xfs` (reflink) | **Preview-only (unverified on native kernel)** | `ficlone` (planned native validation) | Syscall path and `metafs pool init` hardening cross-compile and dry-run cleanly, but native `btrfs`/`xfs` `FICLONE` and loopback `mount -o loop` have **not** been tested on a kernel with those filesystems |

## Quickstart

```sh
# 1. Initialize MetaFS for the current Git repository (same volume by default)
metafs init --adapters cpp,rust,zig

# 2. Create an isolated workspace and inspect status
metafs create agent-1 --json
metafs status agent-1

# 3. Run builds under global build-slot governance and compiler cache env
metafs exec agent-1 -- cmake --build build
metafs warm agent-1 --offline --dry-run

# 4. Checkpoint, fork, and roll back cleanly without wiping build caches
metafs checkpoint agent-1 -m "step 1"
metafs fork agent-1 agent-2 --at ckpt-1
metafs rollback agent-1 --to base

# 5. Export to a branch, prune, and garbage-collect hidden refs / warm caches
metafs commit agent-1 --branch metafs/agent-1 -m "feat: done"
metafs rm agent-1
metafs gc --purge-tombstones --purge-warm-cache
```

## Honest Trade-offs & Current Limits

- **No FUSE / virtual filesystem**: MetaFS uses real OS directories and CoW clones so compilers, linkers, and debuggers run at native speed without FUSE overhead.
- **External Git plumbing**: Workspace indexes and refs live in `$METAFS_HOME` and `refs/metafs/*`. Submodules (`160000` gitlinks) and nested `.git` directories are rejected.
- **Warm Rust cache provenance**: `metafs warm` requires a clean B0 workspace (verified read-only against `.git/objects/`) and builds `CARGO_TARGET_DIR` into an external sibling directory outside `work_path` so pre-existing artifacts cannot contaminate `metafs_warm_clean_b0_build`.
- **Two `50k` latency targets miss `DESIGN.md §9.2`**: `50k diff --stat` P95 `100.48 ms` (`b01dc26`, `loadavg_1m=4.57`, concurrent release build) / `78.56 ms` (`9427e47`, `loadavg_1m=9.03`, standalone run) vs target `< 60 ms`; `50k checkpoint` P95 `250.25 ms` (`b01dc26`, `loadavg_1m=4.57`, concurrent release build) / `182.84 ms` (`9427e47`, `loadavg_1m=9.03`, standalone run) vs target `< 150 ms`. `core.untrackedCache` and parallel `diffWorkspace` index inspection are enabled for further optimization.
- **Linux CoW**: Native `btrfs`/`xfs` `FICLONE` and loopback `pool init` mounting require a real Linux host/kernel with `btrfs-progs`/`xfsprogs` and `CAP_SYS_ADMIN`.

## Documentation

- [DESIGN.md](DESIGN.md) — Architecture, CoW backends, SQLite WAL schema, Git plumbing invariants, and §9.2 targets
- [docs/JSON_SCHEMA_V1.md](docs/JSON_SCHEMA_V1.md) — Frozen v1 `--json` envelopes, exit codes, and command schemas
- [CHANGELOG.md](CHANGELOG.md) — Release history
- [bench/RESULTS_M3_SCALE.md](bench/RESULTS_M3_SCALE.md) & [bench/RESULTS_M3_LINUX.md](bench/RESULTS_M3_LINUX.md) — Measured scale benchmarks, anti-stale matrix, and Linux Docker verification
