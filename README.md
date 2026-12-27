# MetaFS

**Sub-second isolated workspaces + Git-grade orthogonal snapshot/restore/export + controlled execution with resource admission, dynamic binding isolation, and detached `ro-gitdir` — real directories, zero FUSE, zero host repo pollution.**

[简体中文](README.zh-CN.md) · **Status:** `v1.0.0` (`CLI v2` / `JSON_SCHEMA_V2` / SQLite `v4`) · macOS `aarch64` (APFS) & Linux `btrfs`/`xfs` (reflink) Ready · Linux `ext4`/`overlay` Preview · MIT License

---

## The Real Problem: Why Running 10 Coding Agents on Compiled Code Breaks Everything

Running parallel AI agents on Python or TypeScript is forgiving. Running 8–10 agents in parallel on a C++, Rust, or Zig monorepo breaks five things at once:

1. **Disk explosion and cold-build tax.** `git worktree` and `cp -R` duplicate every byte: 8 agents on a `~1.6 GiB` monorepo consume **`13.8 GiB`** (`299.96 s` to copy) and still start with empty `target/` or `build/` directories.
2. **Shared build directories corrupt or serialize; naive clones ship *stale binaries*.** Cargo's `.cargo-lock` turns parallel builds back into a serial queue. CMake/Ninja manifests overwrite each other. Raw `cp -cR` or blunt `git checkout` leaves equal or future-dated artifact mtimes, causing compilers to skip rebuilds and emit stale binaries — or trapping Ninja in a `manifest 'build.ninja' still dirty` loop.
3. **Unbounded parallel builds OOM-thrash the host.** 8 agents running `-j10` spawn 80 concurrent compilers and linkers, spiking RSS past `6.8–10+ GiB` and leaking orphaned compiler trees if an agent is killed with `SIGKILL`.
4. **FUSE / virtual layered filesystems punish compilers.** Builds issue hundreds of thousands of `stat`, `open`, `readlink`, and `mmap` syscalls. Routing them through userspace FUSE pays constant VFS tax and creates macOS kernel-extension friction.
5. **Host repo pollution and muddled speculative branching.** Agent loops want to snapshot, backtrack, branch from immutable commits, pin keepers across workspace deletion, discard 9 dead ends in O(1), and export only the winning patch — while keeping the developer's working tree, `HEAD`, and `git status` untouched.

## What's New in `v1.0.0`: 5-Object Orthogonal Domain Model (`CLI v2`)

`v1.0.0` is a **hard cut** to `CLI v2` (`schema_version = 2`, SQLite `PRAGMA user_version = 4`). Zero `v1` aliases, zero `DEPRECATED` shims, zero `--force`: removed commands and flags fail immediately with exit `2` (`CLI_V1_REMOVED` / `FORCE_FLAG_REMOVED`) and exact replacement hints.

- **5 irreducible first-class objects** ([`docs/RFC_V2_DOMAIN_MODEL.md`](docs/RFC_V2_DOMAIN_MODEL.md)):
  1. **`Snapshot`** — immutable 40-hex Git commit (Versioned facet only, carrying `MetaFS-Node`, `MetaFS-Seq`, `MetaFS-Kind` trailers when minted by MetaFS; clean `base` reuses host/source commit SHA).
  2. **`Workspace`** — mutable materialized real directory (`creating | ready | deleting | corrupted`, no pseudo `host_root` row, no `pruned` tombstones) with external `index`, `ro-gitdir/`, `public_base_sha`, monotonic `next_seq`, and derived `Binding` slot.
  3. **`Root`** — Git survival roots under `refs/metafs/` (`nodes/<id>/{base,head,branch/<seq>,cursor,cursor-next}` and lifecycle-independent user `pins/<name>`). Git is the sole SoT for reachability and `snapshot_cache` is rebuildable via `sys doctor --rebuild-cache`.
  4. **`Lease`** — durable PID/PGID build-slot interlock (`pooled` vs `--no-slot` `unpooled`) with tri-state Linux `/proc` liveness and nested pooled `exec` rejection (`NESTED_POOLED_EXEC`, exit `3`).
  5. **`Op`** — `op_journal` intent & audit rows (no `node_id` FK so audit history survives O(1) deletion; `pid_start_time_ms` PID-reuse guard).
- **Tombstone-free O(1) `rm` + explicit `pin` / `unpin`.** `metafs rm <ws> [--discard-unexported]` deletes dirs, atomic node refs, and the `workspaces` row under a single `NodeLock`, moving audit metadata to `deleted_workspaces` (`ls --deleted`) and freeing `name` and `slot` immediately. Keep snapshots past creator deletion with `metafs pin <snapshot> <name>` (pure Git atomic CAS, 0 `NodeLock`, `op_id: null`).
- **Detached `ro-gitdir` isolation under `--git-shim=readonly`.** Each workspace maintains `<node_dir>/ro-gitdir/` (`0755` dir, detached `0444` `HEAD` at `cursor_commit_sha` + canonical `0444` `commondir`; dynamically resolved via pure-Zig `resolveCommonGitDir`, never a GC root, never registered in `.git/worktrees/`). Host branch switches, commits, merges, and rebases stay isolated from the agent's read-only `git` view; missing/corrupt `ro-gitdir` fails closed with exit `126`.
- **Uniform `<tree>` / `<snapshot>` / `<range>` addressing & isomorphic `--dry-run` `effects`.** `create --from <tree|snapshot>` separates live trees (auto-`snap` or `--no-snap-source` / `SOURCE_DIRTY`) from immutable snapshots (zero silent seed fallback; `pin:`/`<sha>` require explicit `--seeds <tree>|none`). `diff <range>` covers all 4 quadrants (`snap..snap`, `snap..tree`, `tree..snap`, `tree..tree`) with zero index mutation. Every mutating command emits structured `effects` (`snapshots_created`, `refs_written`, `refs_deleted`, `workspaces_mutated`, `facets_touched`, `runtime_paths`, `degradations`), isomorphic under `--dry-run`.
- **Formally verified (`5/5` TLA+ specs, `0` errors, 100% action coverage).** Stage 1 modeling in `specs/tla/MetaFSNodeLifecycleV2.tla` (`5,577,299` states generated, `825,702` distinct, `71/71` actions, `14/14` invariants) caught 2 real `RestoreExternal` concurrency races — fixed in `v1.0.0` via atomic reachability verification on ref publish and transient `cursor-next` 6-step staging (`A -> B`). Companion `specs/tla/MetaFSGitStorage.tla` (`6,162` states generated, `3,201` distinct, `45/45` actions, `8/8` invariants) verifies two-layer `files` ref backend and loose object fanout directory races under concurrent `git pack-refs` / `git gc`.

## How MetaFS Works (Without FUSE)

- **Kernel CoW workspaces (real directories).** Uses `clonefileat` on macOS APFS (and `FICLONE` on Linux `btrfs`/`xfs`, with explicit `copy_fallback` on `ext4`/`overlay`). Zero userspace VFS overhead; compilers, linkers, and debuggers run at native speed.
- **External Git indexes and O(1) converged hidden refs.** Every workspace keeps its own Git index inside `$METAFS_HOME` and tracks host-side refs under `refs/metafs/nodes/<node_id>/base` plus a single advancing `head` (creating on-demand `branch/<seq>` refs only on restore divergence, plus `cursor`/`cursor-next` for external snapshot restores). `50` linear snapshots use **`2` refs** instead of `51`. The host repository's working tree, `HEAD`, index, and branches stay untouched until you explicitly run `metafs export`.
- **Policy-driven per-language cache isolation.** Tracks what is source (Versioned), what is ignored seed data (`.env.local`, local configs), what is post-clone Local-Ignored, and what is ephemeral build output (`build/`, `cmake-build-*`, `target/`, `.zig-cache/`, `zig-out/`).
- **4-class diff-only anti-stale `restore`.** Refuses dirty worktrees (`DIRTY_WORKTREE`, exit `3`) unless `--discard-changes` or `--snap-first` is supplied; preserves seeds, local-ignored (unless `--clean-ignored`), and build artifacts (unless `--clean-build`); bumps restored file mtimes above artifact mtimes; and clamps future-dated ephemeral artifacts (`> now + 1s`) to `now - 2s`.
- **SQLite WAL global build-slot pool, dynamic bindings, and disk floor guard.** Optional `.metafs.json` `"bindings"` allocates the smallest free `slot` per repo (`port_base = base + slot * stride`), materializes read-only (`0444`) `bindings.json` / `bindings.env` and exclusive `dirs` outside `work/` (cleaned on `metafs rm`), probes loopback ports with non-blocking warnings, protects `METAFS_*`/`GIT_*`/`PATH`/adapter/shim keys, and recalculates fresh bindings on `create`/`fork`. `min_free_disk_mb` (default `512`) guards `create`/`fork` via `statfs` (`DISK_SPACE_LOW`, exit `5`).

```text
  Host Git Repo (untouched working tree, HEAD, index, branches)
        │
        │  clonefileat (APFS) / FICLONE (btrfs/xfs) / copy_fallback
        ├──► $METAFS_HOME/repos/<id>/nodes/
        │       ├── <node_id>/work/       (real dir, zero .git)
        │       ├── <node_id>/index       (isolated external Git index)
        │       ├── <node_id>/ro-gitdir/  (0755 dir; 0444 HEAD + commondir)
        │       └── refs/metafs/          (nodes/<id>/{base,head,branch/*,cursor,cursor-next} + pins/*)
        │
        ├──► Language Cache Layer         (ccache/sccache · warm Rust target/ · ZIG_GLOBAL_CACHE_DIR)
        └──► SQLite WAL State Store v4    (workspaces · deleted_workspaces · snapshot_cache · leases · op_journal)
```

| Capability | **MetaFS `v1.0.0`** | `git worktree` | Manual `cp -cR` (APFS) | FUSE / OverlayFS |
| --- | --- | --- | --- | --- |
| 10k-file workspace create | **398.18 / 421.73 ms** *(`v1.0.0`, P95)* | Full checkout + index rebuild | Fast clone, manual Git wiring | Fast mount, VFS tax |
| Host repo isolation | **Untouched** (`refs/metafs/*` + external index + `ro-gitdir`) | Shared worktree/lock metadata | Easy to corrupt shared `.git` | Risk of stale upper/lower layers |
| Branch from snapshot / pin | **Built-in** (`create --from <ws>@<sel> \| pin:<name>`) | Manual branch + copy | Manual | Manual snapshot ops |
| Tombstone-free O(1) delete | **Built-in** (`rm` frees `name` & `slot` immediately) | `worktree remove` | Manual | Manual |
| Anti-stale restore | **Built-in** (4-class diff + mtime clamp + `cursor-next`) | Blunt checkout | None | None |
| Compiler / linker I/O path | **Native filesystem** | Native filesystem | Native filesystem | Userspace VFS overhead |
| Global build-slot pooling | **Built-in** (SQLite WAL + PGID leases + `leases` + nested guard) | None | None | None |
| Dynamic bindings & disk guard | **Built-in** (`slot` / ports / `runtime/` + `min_free_disk_mb`) | Manual | Manual | Manual |

## Measured Results (Honest Benchmarks)

Baseline benchmarks below were measured on Apple M5 (10 cores, 32 GiB RAM, macOS APFS), native Ubuntu 22.04 `x86_64` (`6.8.0-101-generic`, 8 cores, 31 GiB RAM, loopback `btrfs`/`xfs`), and Docker (`linux/arm64`, `overlay`) via reproducible scripts in [`bench/`](bench/). See **[RESULTS_V1_0_0.md](bench/RESULTS_V1_0_0.md)** ([raw JSON](bench/results_v1_0_0_50k.json)) for the full `v1.0.0` verification report (`255/255` Zig tests across `19/19` steps, `4/4` TLA+ specs at report time — now `5/5` with `MetaFSGitStorage.tla` in [`COVERAGE_MATRIX.md`](specs/tla/COVERAGE_MATRIX.md), Track 3 stress, `50k`/`10k` scale, and `ro-gitdir` smoke; `v1.0.0` rows below note dirty-tree base HEAD `952055361d61`).

| Benchmark | Measured Result | Reference / Target | Notes |
| --- | --- | --- | --- |
| `10k`-file `create --from host` | **`398.18 ms` med / `421.73 ms` P95** (`v1.0.0`, `load=11.16`) | Target `< 1,000 ms` (**PASS**) | `0` refs before `sys gc` ([RESULTS_V1_0_0.md](bench/RESULTS_V1_0_0.md)); `v0.2.0` baseline was `274.60–317.55 ms` P95 |
| `10×` concurrent `10k create` | **`1,688.79 ms` wall**, **`10/10 ok`**, **`0 SQLITE_BUSY`** (`v1.0.0`) | Target `< 1.5×` physical (**PASS**) | `0` refs before `sys gc` (APFS delta noisy under host reclaim; `v0.2.0`: `1.61–2.13 s`, `1.01–1.20×` APFS) |
| `50k`-file `diff --stat` / `snap` | **`46.96 / 50.77 ms`** · **`104.55 / 115.84 ms`** P95 (`v1.0.0`, `load=11.17 -> 7.48`) | `< 60 ms` / `< 150 ms` (**PASS**; macOS APFS only) | `restore`: `1,788.16 / 1,950.84 ms` (`5/5` reverted, `-42.6% / -47.5%` vs `v0.2.0`). Prior Stage 2 run at `load=8.30`: `58.89/66.14 ms` & `127.85/138.80 ms`. Linux `statx` unbenchmarked at `50k`. |
| Large Zig monorepo (`~1.6 GiB`, 8 agents) | **`6.10 s` create** · **`250.65 MiB` APFS** · **`4,402 MiB` peak RSS** | `cp -cR`: `129.89 s` (`6,881 MiB` RSS) · `cp -R`: `299.96 s` (`13,818 MiB`) | `v0.2.0` baseline: **`21.3×` faster create vs `cp -cR`**, **`49.2×` vs `cp -R`**, **`55.1×` less disk vs `cp -R`**, **`36.0%` lower peak RSS**, `0 SQLITE_BUSY`, `0` leaked refs |
| 3-language anti-stale matrix | **`12/12 PASS` (100%)** | C++ / Rust / Zig × 4 cases | Equal ts, `+120 s` future artifact mtime, deleted header/module, interrupted build (`v0.2.0` baseline) |
| Linux native `btrfs` / `xfs (reflink=1)` | **`12/12 PASS`** (`6/6` each, `v0.2.0`) · seq `10k`: `btrfs` **`286.39 ms`** (`1.42×`), `xfs` **`111.24 ms`** (`2.14×`) | Real `FICLONE` + `sys pool init` + `10×` conc | `v1.0.0` `CLI v2` publish-gated by CI `linux-reflink-smoke` (`release.yml`); see [RESULTS_M3_LINUX.md](bench/RESULTS_M3_LINUX.md) |
| Linux Docker (`ext4`/`overlay`) | **`12/12 PASS`** (`init` & `no_init`, `v1.0.0`) | `copy_fallback` preview | `aarch64-linux-musl` on `overlay`; covers `pool init` staging & `<defunct>` zombie leader reclaim ([RESULTS_V1_0_0.md](bench/RESULTS_V1_0_0.md)) |

*Honest attribution:* C++ incremental rebuild speedups are driven primarily by `ccache` (MetaFS preserves `in_work_tree` `build/` layout so direct hits stay intact). Global build-slot pooling intentionally trades some wall-clock concurrency for bounded peak RSS and OOM protection (`36.0%` lower peak RSS in the 8-agent dogfood run).

## Build Cache Reuse: What Works & What Doesn't

| Language | Strategy | What Works | Honest Caveat |
| --- | --- | --- | --- |
| **C / C++** | `ccache` primary, `sccache` fallback (`build/`, `cmake-build-*` in worktree) | High direct hit rate across distinct workspace paths | `sccache` disables `-ffile-prefix-map` and `SCCACHE_DIRECT` to prevent a 0% hit regression |
| **Rust** | `metafs sys warm` (clean-B0 build in external sibling dir) + `create --copy-build-cache` (`incremental/` stripped) | Reuses compiled dependencies across workspaces sharing the exact B0 `warm_key` | Cross-branch changes to `b0_tree_sha`, `Cargo.lock`, `rustc -vV`, profile, target, features, or `RUSTFLAGS` trigger a cache miss and need a new warm entry |
| **Zig** | Shared `ZIG_GLOBAL_CACHE_DIR` + per-workspace `.zig-cache` | Shares global package/object entries across workspaces | Zig `0.16.0` `.zig-cache` embeds absolute workspace paths, so expect partial object rebuilds across distinct paths |
| **Other** | Policy excludes (`--exclude`, `.metafs.json`) | Full CoW isolation, snapshots, branching, and restore work out of the box | No language-specific compiler cache env wrapper |

## Opt-In Read-Only `git` Shim (`ro-gitdir`)

Tools like Claude Code, Codex CLI, Cursor, and Aider often run `git status` or `git diff` to orient themselves — which breaks when `work/` intentionally contains no `.git`. Enable the opt-in read-only `git` shim per command (`--git-shim=readonly` on `metafs exec` / `metafs try` / `metafs env`) or per repo (`"git_shim": "readonly"` in `.metafs.json`; default stays `"off"` and `--git-shim=off` overrides repo config).

- **Workspace-scoped detached `ro-gitdir`, zero `.git` in `work/`.** `create`, `snap`, `restore`, `env`, and `exec` maintain `<node_dir>/ro-gitdir/` (`0755` dir, detached `0444` `HEAD` at `cursor_commit_sha`, canonical `0444` `commondir`). Host branch switches, commits, merges, and rebases do not leak into the agent's read-only view. `ro-gitdir/` is **never** a GC root and **never** registered in `.git/worktrees/`, and is cleaned on `metafs rm`.
- **Zero ambient leakage, strict allowlist.** Prepends `$METAFS_HOME/shims/readonly` to `PATH`, scrubs ambient `GIT_*`, `METAFS_GIT_SHIM_*`, and pager/viewer vars (`PAGER`, `MANPAGER`, `BROWSER`, `LESSOPEN`, `LESSCLOSE`), injects `--no-pager`, `GIT_OPTIONAL_LOCKS=0`, `-c core.pager=cat`, `-c diff.autoRefreshIndex=false`, `-c core.fsmonitor=false`, `-c core.hooksPath=/dev/null`, `-c gc.auto=0`, `-c maintenance.auto=false`, and allows read-only queries (`status` without `-v`/`--verbose`, `diff`, `log`, `show`, `diff-tree`, `rev-parse`, `rev-list`, `merge-base`, `describe`, `shortlog`, `ls-files`, `ls-tree`, `cat-file` without `--textconv`/`--filters`, `show-ref`, `for-each-ref`, `check-ignore`, `blame`, `grep`, and read-only `branch` forms).
- **Fail-closed rejection (exit `126`).** Blocks write/mutating commands, dangerous flags and their `parse-options` prefix abbreviations (`--output`, `--help`, `status -v`/`--verbose`, `--ext-diff`, `--textconv`, `cat-file --filters`, `--no-index`, `grep -*O*`/`--open-files-in-pager`), global escape flags (`-C`, `--git-dir`, `--work-tree`, `-c`, `--config-env`), and **missing/corrupt `ro-gitdir`** — never falling back to host `.git`.

## Antigravity Plugin (Replacing `git worktree` in `/swarm`)

[`plugins/metafs/`](plugins/metafs/README.md) ships an Antigravity plugin that replaces cold `git worktree` / `swarm(workspace: "share"|"branch")` checkouts with MetaFS CoW workspaces:

- **Install:** `./scripts/install_plugin.sh` builds `ReleaseSafe` `metafs` into `~/.local/bin/metafs` and installs the plugin into `~/.gemini/config/plugins/metafs` (pass `--skip-build` to reuse an existing binary).
- **Two eager MCP tools** wrapping `CLI v2` `--json`: `metafs_overview` (read-only status across `ls`, `refs`, `leases`, `ops`, and host `git status --porcelain`) and `metafs_prepare_worker` (provisions an isolated workspace and returns `work_path`, `bindings`, and a self-contained `worker_brief` for `swarm(action: "add", workspace: "inherit")`).
- **No-worktree hooks:** `SessionStart` injects workspace or repo status (silent outside MetaFS repos); `PreToolUse` denies `git worktree add`, `swarm` `share`/`branch`, and subagent `share`/`branch` inside MetaFS-initialized repos with actionable MetaFS hints.
- **Bundled skills & rules:** `metafs-swarm`, `metafs-workspace` (synced with `skills/metafs/SKILL.md`), and `rules/AGENTS.md`. See [`plugins/metafs/README.md`](plugins/metafs/README.md) for arguments, overrides, and `node plugins/metafs/scripts/test_plugin.mjs`.

## Honest Boundaries

- **`ro-gitdir` / `--git-shim=readonly` is a guardrail, not an OS sandbox:** within the same UID, the real `git` binary and host `GIT_DIR` remain reachable if explicitly bypassed. Pre-configured host/global `.gitattributes` `filter.<driver>.clean`/`.smudge` drivers remain outside the shim rewrite boundary. Under `-c diff.autoRefreshIndex=false`, `git diff --stat` via the shim may report `Bin N -> N bytes` for a touched-but-identical binary file (index stays untouched).
- **`metafs try` and `metafs exec` are non-interactive batch only:** no `tcsetpgrp` interactive TTY job control. On `SIGINT`/`SIGTERM`, `try` waits for child PGID exit and `Lease` release before auto-restoring; `SIGKILL` cannot run cleanup and leaves the `pre_snap` SHA intact for manual `metafs restore`.
- **Full standalone MCP Server deferred to `v1.1.0+`:** the core CLI exposes `--json` (`JSON_SCHEMA_V2`), and [`plugins/metafs/`](plugins/metafs/README.md) adds a 2-tool stdio MCP wrapper (`metafs_overview`, `metafs_prepare_worker`) for Antigravity orchestration; a full MCP server covering all 24 commands remains deferred.
- **`bindings` and `min_free_disk_mb`:** `slot` guarantees cross-workspace unique logical allocation and advisory loopback probing — **not** OS kernel port reservation, sandboxing, or 2D CPU/RAM pools. `min_free_disk_mb` is a pre-flight `statfs` check on `create`/`fork`, not a live disk quota.
- **Linux native `btrfs`/`xfs` verification scope:** native kernel `FICLONE` verification for `CLI v2` is **publish-gated** in `.github/workflows/release.yml` by `linux-reflink-smoke` (`bench/run_linux_reflink_e2e.py`); `btrfs_subvol` and `bcachefs` remain unverified.
- **`50k` latency scope:** `50k` latency targets (`< 60 ms` `diff --stat` P95 / `< 150 ms` `snap` P95) are verified on **macOS APFS (`getattrlistbulk`) only**; Linux `statx` has **not** yet been benchmarked at `50k`.
- **Host `git gc --prune=now`:** safe for all commits reachable from `refs/metafs/nodes/*` and `refs/metafs/pins/*`; unpinned deleted-workspace history becomes eligible for pruning after `rm`.

## Platform Support Matrix

| Platform / Filesystem | Status | Workspace Backend | Notes |
| --- | --- | --- | --- |
| macOS `aarch64` / APFS | **Production-ready** | `clonefile` | Verified end-to-end across scale, anti-stale, dogfood, and `CLI v2` E2E suites |
| Linux `aarch64` / `x86_64` (`ext4` / `overlay`) | **Preview-only** | `copy_fallback` | Verified in Docker (`--init` and non-`--init`); no block-level CoW |
| Linux `btrfs` / `xfs` (reflink) | **Production-ready** | `ficlone` | `v0.2.0` native kernel `12/12 PASS`; `v1.0.0` `CLI v2` publish-gated by CI `linux-reflink-smoke` (`release.yml`) |

## Installation

### Prebuilt Release Tarballs

Download the archive for your target (`aarch64-macos`, `x86_64-linux-musl`, or `aarch64-linux-musl`) and `SHA256SUMS.txt` from GitHub Releases:

```sh
shasum -a 256 -c SHA256SUMS.txt
tar -xzf metafs-1.0.0-<target>.tar.gz
sudo install -m 0755 metafs-1.0.0-<target>/metafs /usr/local/bin/metafs
metafs --version --json
```

### Build from Source

Requires **exact Zig `0.16.0`** (enforced at compile time by `build.zig` and `.zigversion`):

```sh
git clone https://github.com/metask-ai/metafs.git
cd metafs
zig build -Doptimize=ReleaseSafe
zig build test --summary all
./zig-out/bin/metafs --version --json
```

## 60-Second Quickstart (`CLI v2`)

```sh
# 1. Initialize MetaFS for the current Git repo (same volume by default)
metafs sys init --adapters cpp,rust,zig

# 2. Spawn isolated workspaces (and optionally pre-warm Rust target/ cache)
metafs create agent-1 --json
metafs sys warm agent-1 --offline --dry-run    # optional, Rust repos only

# 3. Run builds under global build-slot pooling (or wrap risky experiments in `try`)
metafs exec agent-1 -- cmake --build build
metafs try agent-1 -m "speculative fix" -- cmake --build build

# 4. Snapshot, inspect 4-quadrant diff, branch from snapshot, pin a keeper, and restore
metafs snap agent-1 -m "baseline fix"
metafs diff agent-1@base..agent-1 --stat
metafs pin agent-1@ckpt-1 keeper-1
metafs create agent-2 --from agent-1@ckpt-1
metafs restore agent-1 agent-1@base --discard-changes

# 5. Export the winning patch (from workspace OR immutable snapshot/pin), O(1) rm, and hygiene gc
metafs export agent-1 --branch metafs/agent-1 -m "feat: winner"
metafs rm agent-2 --discard-unexported
metafs rm agent-1
metafs create agent-3 --from pin:keeper-1 --seeds none   # survives agent-1 rm + git gc!
metafs ls --deleted --json
metafs sys gc --purge-warm-cache
```

## Upgrading from `v0.3.0` (`SQLite v3 -> v4`, Hard Cut to `CLI v2`)

Opening a `v3` (or older) `$METAFS_HOME/state.db` acquires an exclusive cross-process migration lock, checks quiescence (rejecting live leases, pending/needs_doctor ops, or `pruning` nodes with `MIGRATION_REQUIRES_QUIESCENT`, exit `3`), atomically writes `$METAFS_HOME/state.db.v3.bak`, skips inaccessible legacy repos with a warning (never touching cwd `.git`), renames `pin-<seq>` to `branch/<seq>`, creates `refs/metafs/pins/migrated-*` for any pruned-node checkpoints referenced by live children, removes pruned-node private refs, migrates tombstones into `deleted_workspaces`, strips pseudo `host_root` rows, verifies `PRAGMA foreign_key_check` before committing, installs a sentinel `clone_nodes` view to block legacy `v0.3.0` corruption, and atomically upgrades to `PRAGMA user_version = 4` (future schemas fail with `UNSUPPORTED_FUTURE_SCHEMA` and conflicting legacy/v4 rows fail with `MIXED_SCHEMA_STATE`, both exit `3`).

Removed `v1` commands (`list`, `tree`, `checkpoint`, `commit`, `rollback`, `init`, `doctor`, `gc`, `warm`, `pool`), `--force`, `fork --at`, `diff --against`, `gc --purge-tombstones`, and `doctor --revoke-lease` all return **exit `2`** (`CLI_V1_REMOVED` / `FORCE_FLAG_REMOVED`) with exact `v2` replacement hints.

## Documentation & License

- [docs/RFC_V2_DOMAIN_MODEL.md](docs/RFC_V2_DOMAIN_MODEL.md) — Frozen `v1.0.0` 5-object domain model, four-facet contract, lock order, and `v3 -> v4` DDL
- [docs/JSON_SCHEMA_V2.md](docs/JSON_SCHEMA_V2.md) — Frozen `JSON_SCHEMA_V2` (`schema_version = 2`) envelopes, `effects`, exit codes, and 24 commands
- [plugins/metafs/README.md](plugins/metafs/README.md) — Antigravity plugin install, `metafs_overview` / `metafs_prepare_worker` MCP tools, no-worktree hooks, and tests
- [skills/metafs/SKILL.md](skills/metafs/SKILL.md) — Runtime AI agent decision contract (`CLI v2`, bindings, four-surface discipline, `ro-gitdir`, error recovery)
- [docs/JSON_SCHEMA_V1.md](docs/JSON_SCHEMA_V1.md) — Historical `v0.3.0` (`schema_version = 1`) reference
- [specs/tla/COVERAGE_MATRIX.md](specs/tla/COVERAGE_MATRIX.md) — `5/5` TLA+ formal verification matrix (`MetaFSNodeLifecycleV2.tla` and `MetaFSGitStorage.tla` included)
- [DESIGN.md](DESIGN.md) — CoW backends, Git plumbing invariants, and §9.2 targets
- [CHANGELOG.md](CHANGELOG.md) — Release notes
- [CONTRIBUTING.md](CONTRIBUTING.md) — Zig `0.16.0` setup, module DAG rules, and PR checklist
- [SECURITY.md](SECURITY.md) — Security boundaries and responsible disclosure
- [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) — Vendored SQLite `3.55.0` attribution and checksums
- [`bench/`](bench/) — Reproducible scripts, raw JSON datasets, and reports ([`v1.0.0`](bench/RESULTS_V1_0_0.md), [scale](bench/RESULTS_M3_SCALE.md), [Linux](bench/RESULTS_M3_LINUX.md))
- [LICENSE](LICENSE) — MIT License
