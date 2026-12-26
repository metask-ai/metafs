# MetaFS

MetaFS is a copy-on-write (CoW) multi-workspace orchestrator for AI coding agents working on compiled-language repositories (C++, Rust, Zig). It gives each agent an isolated real-directory working tree, independent Git index, compiler-friendly caches, and fast anti-stale rollbacks without FUSE overhead or polluting the host repository.

## Why MetaFS?

| Capability | **MetaFS** | `git worktree` | `cp -cR` (manual APFS) | FUSE / OverlayFS |
| --- | --- | --- | --- | --- |
| Workspace creation (10k files) | **275–318 ms P95** (CoW + Method B index) | Full checkout + index rebuild | Fast clone, slow manual Git setup | Fast mount, VFS overhead |
| Host repo pollution | **None** (`refs/metafs/*` + external indexes) | Shares branch locks / worktree metadata | Easy to corrupt shared `.git` | Risk of stale upper/lower state |
| Fork at any checkpoint (`--at`) | **Built-in** (`ckpt-N`, seed replenishment) | Manual branch + copy | Manual | Manual snapshot management |
| Anti-stale build rollback | **Built-in** (4-class diff-only + mtime clamp) | Checkout resets mtimes bluntly | None | None |
| Compiler / linker speed | **Native FS** (no FUSE) | Native FS | Native FS | Syscall/VFS tax |
| Global build-slot governance | **Built-in** (SQLite WAL + PGID leases) | None | None | None |

## Platform Support Matrix

| Platform / Filesystem | Status | Workspace Backend | Notes |
| --- | --- | --- | --- |
| macOS `aarch64` / APFS | **Production-ready** | `clonefile` | Verified end-to-end (`10k create` P95 `275–318 ms`, `10x` concurrent `0 SQLITE_BUSY`, `12/12` 3-language anti-stale matrix, `~1.6 GiB` Zig monorepo 8-agent dogfood) |
| Linux `aarch64` / `x86_64` (`ext4` / `overlay`) | **Preview-only** | `copy_fallback` | Verified in `linux/arm64` Docker (`12/12` pass in both `--init` and non-`--init`, `pool init` staging/trust checks, `getdents64` `/proc` zombie leader reclaim); no block-level CoW |
| Linux `btrfs` / `xfs` (reflink) | **Preview-only (pending native kernel validation)** | `ficlone` | Syscall path and hardened `metafs pool init` cross-compile cleanly and dry-run in Docker; native `btrfs`/`xfs` `FICLONE` and loopback mounting are wired into CI (`linux-reflink-smoke`) and require a kernel with `btrfs`/`xfs` support |

## Installation

### Prebuilt Release Tarballs

Download the archive for your target from GitHub Releases (`aarch64-macos`, `x86_64-linux-musl`, or `aarch64-linux-musl`), along with `SHA256SUMS.txt`:

```sh
shasum -a 256 -c SHA256SUMS.txt
tar -xzf metafs-0.1.0-<target>.tar.gz
sudo install -m 0755 metafs-0.1.0-<target>/metafs /usr/local/bin/metafs
metafs --version --json
```

### Build from Source

Building from source requires **exact Zig `0.16.0`** (enforced at compile time by `build.zig` and `.zigversion`):

```sh
git clone <repo-url> metafs
cd metafs
zig build -Doptimize=ReleaseSafe
zig build test --summary all
./zig-out/bin/metafs --version --json
```

## Quickstart

```sh
# 1. Initialize MetaFS for the current Git repository (same volume by default)
metafs init --adapters cpp,rust,zig

# 2. Create an isolated workspace (and optionally pre-warm Rust target/ cache)
metafs create agent-1 --json
metafs warm agent-1 --offline --dry-run

# 3. Run parallel builds under global build-slot governance
metafs exec agent-1 -- cmake --build build

# 4. Checkpoint, fork from history, and roll back without wiping build caches
metafs checkpoint agent-1 -m "step 1"
metafs fork agent-1 agent-2 --at ckpt-1
metafs rollback agent-1 --to base

# 5. Export clean commits to a branch, prune, and garbage-collect
metafs commit agent-1 --branch metafs/agent-1 -m "feat: done"
metafs rm agent-1
metafs gc --purge-tombstones --purge-warm-cache
```

## Build Cache Reuse by Language

| Language | Strategy | Cache Behavior & Caveats |
| --- | --- | --- |
| **C / C++** | `ccache` primary, `sccache` fallback (`build/`, `cmake-build-*` kept in worktree) | High direct hit rate across workspaces; `sccache` disables `-ffile-prefix-map` and `SCCACHE_DIRECT` to avoid 0% hit regression |
| **Rust** | `metafs warm` clean-B0 external build + `fork --copy-build-cache` (`incremental/` stripped) | Reuses compiled dependencies across workspaces sharing the same B0 `warm_key` (`b0_tree_sha`, `Cargo.lock`, `rustc -vV`, profile, target, features, rustflags). Cross-branch changes to `b0_tree_sha` or `Cargo.lock` require a new warm cache entry |
| **Zig** | Shared `ZIG_GLOBAL_CACHE_DIR` + per-workspace `.zig-cache` | Reuses global package/object entries, but Zig `0.16.0` `.zig-cache` paths remain sensitive to absolute workspace paths (expect partial object rebuilds across distinct paths) |
| **Other** | Policy-driven excludes (`--exclude`, `.metafs.json`) | Full workspace isolation, checkpoints, forks, and rollback work out of the box without a language adapter |

## Measured Performance Highlights

All numbers below come from reproducible scripts in [`bench/`](bench/) on Apple M5 (10 cores, 32 GiB RAM, macOS APFS) and Docker (`linux/arm64`):

- **`10k`-file `create` (Method B)**: P95 **`275–318 ms`** (`274.60 ms` standalone at `loadavg_1m=9.03`; `317.55 ms` concurrent with release build at `loadavg_1m=4.57`) — well under the `< 1.0 s` target.
- **`10×` concurrent `10k create`**: **`1.61–2.13 s` wall**, **`1.01–1.20×`** APFS physical disk ratio (target `< 1.5×`), **`0 SQLITE_BUSY`**.
- **Anti-stale rollback matrix**: **`12/12 PASS`** across C++ (`CMake+Ninja`), Rust (`Cargo`), and Zig (`zig build`) covering equal timestamps, `+120 s` future artifact mtimes, deleted headers/modules, and interrupted builds.
- **Large Zig monorepo dogfood** (anonymized `~1.6 GiB` working tree, 8 concurrent agents): **`6.10 s` `create`**, **`250.65 MiB` APFS physical delta** (`0.153×` of one `du`), **`0 SQLITE_BUSY`**, **`0` leaked refs** after a single `gc --purge-tombstones`, zero host pollution.
- **Linux Docker (`ext4`/`overlay`, `copy_fallback`)**: **`12/12 PASS`** in both `--init` and non-`--init` (`PID 1=python3`) modes, including `pool init` path/trust/staging checks and zombie leader lease reclamation.

## Known Limitations & Roadmap

- **`50k`-file latency targets**: `50k diff --stat` (P95 `78.56–100.48 ms` vs `< 60 ms` target) and `50k checkpoint` (P95 `182.84–250.25 ms` vs `< 150 ms` target) remain above `DESIGN.md §9.2` raw-plumbing targets.
- **Zig `0.16.0` cross-path `.zig-cache`**: Absolute workspace paths still trigger partial object rebuilds across distinct workspaces.
- **Roadmap**:
  - `metafs create --ref <branch|tag|sha>` for creating workspaces directly from arbitrary Git refs.
  - Native Linux `btrfs` / `xfs` `FICLONE` and loopback `pool init` kernel validation via CI.
  - Additional language adapters (Go, Python/Node native extensions) and faster `50k` index diff/checkpoint paths.

## Documentation & License

- [DESIGN.md](DESIGN.md) — Architecture, CoW storage engine, SQLite WAL schema, Git plumbing invariants, and §9.2 targets
- [docs/JSON_SCHEMA_V1.md](docs/JSON_SCHEMA_V1.md) — Frozen v1 `--json` envelopes, exit codes, and command schemas
- [CHANGELOG.md](CHANGELOG.md) — Release history
- [CONTRIBUTING.md](CONTRIBUTING.md) — Development setup, module DAG rules, and PR checklist
- [SECURITY.md](SECURITY.md) — Security boundaries and responsible disclosure
- [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) — Vendored SQLite `3.55.0` attribution and checksums
- [bench/RESULTS_M3_SCALE.md](bench/RESULTS_M3_SCALE.md) & [bench/RESULTS_M3_LINUX.md](bench/RESULTS_M3_LINUX.md) — Full benchmark and Linux Docker verification reports
- [LICENSE](LICENSE) — MIT License
