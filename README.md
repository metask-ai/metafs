# MetaFS

**Sub-second isolated workspaces + zero-pollution snapshot/rollback/export + controlled execution with resource admission and dynamic binding isolation — real directories, zero FUSE, zero host repo pollution.**

[简体中文](README.zh-CN.md) · **Status:** `v0.3.0` · macOS `aarch64` (APFS) & Linux `btrfs`/`xfs` (reflink) Ready · Linux `ext4`/`overlay` Preview · MIT License

---

## The Real Problem: Why Running 10 Coding Agents on Compiled Code Breaks Everything

Running parallel AI agents on Python or TypeScript is forgiving. Running 8–10 agents in parallel on a C++, Rust, or Zig monorepo breaks five things at once:

1. **Disk explosion and cold-build tax.** `git worktree` and `cp -R` duplicate every byte: 8 agents on a `~1.6 GiB` monorepo consume **`13.8 GiB`** (`299.96 s` to copy) and still start with empty `target/` or `build/` directories.
2. **Shared build directories corrupt or serialize; naive clones ship *stale binaries*.** Cargo's `.cargo-lock` turns parallel builds back into a serial queue. CMake/Ninja manifests overwrite each other. Raw `cp -cR` or blunt `git checkout` leaves equal or future-dated artifact mtimes, causing compilers to skip rebuilds and emit stale binaries — or trapping Ninja in a `manifest 'build.ninja' still dirty` loop.
3. **Unbounded parallel builds OOM-thrash the host.** 8 agents running `-j10` spawn 80 concurrent compilers and linkers, spiking RSS past `6.8–10+ GiB` and leaking orphaned compiler trees if an agent is killed with `SIGKILL`.
4. **FUSE / virtual layered filesystems punish compilers.** Builds issue hundreds of thousands of `stat`, `open`, `readlink`, and `mmap` syscalls. Routing them through userspace FUSE pays constant VFS tax and creates macOS kernel-extension friction.
5. **Host repo pollution and missing speculative branching.** Agent loops want to checkpoint, backtrack, fork at `ckpt-N`, discard 9 dead ends, and export only the winning patch — while keeping the developer's working tree, `HEAD`, and `git status` untouched.

## How MetaFS Solves It (Without FUSE)

- **Kernel CoW workspaces (real directories).** Uses `clonefileat` on macOS APFS (and `FICLONE` on Linux `btrfs`/`xfs`, with explicit `copy_fallback` on `ext4`/`overlay`). Zero userspace VFS overhead; compilers, linkers, and debuggers run at native speed.
- **External Git indexes and O(1) converged hidden refs.** Every workspace keeps its own Git index inside `$METAFS_HOME` and tracks host-side refs under `refs/metafs/nodes/<node_id>/base` plus a single advancing `head` (creating on-demand `pin-<seq>` refs only on rollback divergence), reclaimed by crash-safe Fast-Delete / Fast-Rewind GC (`50` linear checkpoints use **`2` refs** instead of `51`). Verified by **`3/3` TLA+ specs** (TLC, `0` errors / `100%` action coverage) and a **`20×20` concurrent stress test** (`bench/test_track3_ref_stress.py`, concurrent host `git gc`, quiescent `git pack-refs --all && git gc --prune=now && git fsck --strict --full`, `0` leaked refs). The host repository's working tree, `HEAD`, index, and branches stay untouched until you explicitly run `metafs commit`.
- **Policy-driven per-language cache isolation.** Tracks what is source, what is ignored seed data (`.env.local`, local configs), and what is ephemeral build output (`build/`, `cmake-build-*`, `target/`, `.zig-cache/`, `zig-out/`), preventing cache cross-contamination while keeping rebuilds fast.
- **4-class diff-only anti-stale rollback.** Restores only changed tracked files, preserves ignored seeds and build artifacts, bumps restored file mtimes above artifact mtimes, and clamps future-dated ephemeral artifacts (`> now + 1s`) to `now - 2s` so Ninja/Cargo/Zig never skip rebuilds or loop on clock skew.
- **SQLite WAL global build-slot pool, unified liveness, & safe operator recovery.** Enforces host-wide CPU/memory resource admission across all agents with durable process-group (`PGID`) leases, `op_journal.pid_start_time_ms` PID-reuse detection, read-only `metafs leases [--json]`, explicit `metafs doctor --revoke-lease <slot_id> --ack-unsafe` with audit warnings, nested pooled `exec` rejection (`NESTED_POOLED_EXEC`, exit `3`), and Linux `getdents64` `/proc` scanning for unreaped `<defunct>` leaders.
- **Dynamic workspace bindings & disk space floor guard.** Optional `.metafs.json` `"bindings"` allocates the smallest free `slot` per repo (`port_base = base + slot * stride`), materializes read-only (`0444`) `bindings.json` / `bindings.env` and exclusive `dirs` outside `work/` (cleaned on `metafs rm`), probes loopback ports with non-blocking warnings, protects `METAFS_*`/`GIT_*`/`PATH`/adapter keys, and recalculates fresh bindings on `fork`. `min_free_disk_mb` (default `512`) guards `create`/`fork` via `statfs` (`DISK_SPACE_LOW`, exit `5`).

*Honest boundaries:* `bindings` provides **cross-workspace unique allocation and loopback probing**, **not** kernel port reservation, OS sandboxing, named tokens, or 2D CPU/RAM pools. Do not store workspace ports/dirs in tracked files or expect `metafs exec` to block on `in_use` ports (it warns only). `min_free_disk_mb` checks free space pre-flight at `create`/`fork` time rather than enforcing live disk quotas.

```text
  Host Git Repo (untouched working tree, HEAD, index, branches)
        │
        │  clonefileat (APFS) / FICLONE (btrfs/xfs) / copy_fallback
        ├──► $METAFS_HOME/repos/<id>/nodes/
        │       ├── agent-1/work/     (real dir, isolated index, refs/metafs/*)
        │       ├── agent-2/work/     (fork --at ckpt-N, seed replenishment)
        │       └── agent-N/work/     (discard dead ends -> rm + single gc)
        │
        ├──► Language Cache Layer     (ccache/sccache · warm Rust target/ · ZIG_GLOBAL_CACHE_DIR)
        └──► SQLite WAL State Store   (node genealogy · op journal · global build-slot pool)
```

| Capability | **MetaFS** | `git worktree` | Manual `cp -cR` (APFS) | FUSE / OverlayFS |
| --- | --- | --- | --- | --- |
| 10k-file workspace create | **275–318 ms P95** (CoW + Method B) | Full checkout + index rebuild | Fast clone, manual Git wiring | Fast mount, VFS tax |
| Host repo isolation | **Untouched** (`refs/metafs/*` + external index) | Shared worktree/lock metadata | Easy to corrupt shared `.git` | Risk of stale upper/lower layers |
| Fork at history (`--at ckpt-N`) | **Built-in** (with seed fallback) | Manual branch + copy | Manual | Manual snapshot ops |
| Anti-stale rollback | **Built-in** (4-class diff + mtime clamp) | Blunt checkout | None | None |
| Compiler / linker I/O path | **Native filesystem** | Native filesystem | Native filesystem | Userspace VFS overhead |
| Global build-slot pooling | **Built-in** (SQLite WAL + PGID leases + `leases` + nested guard) | None | None | None |
| Dynamic bindings & disk guard | **Built-in** (`slot` / ports / `runtime/` + `min_free_disk_mb`) | Manual | Manual | Manual |

## Measured Results (Honest Benchmarks)

Measured on Apple M5 (10 cores, 32 GiB RAM, macOS APFS), native Ubuntu 22.04 `x86_64` (`6.8.0-101-generic`, 8 cores, 31 GiB RAM, loopback `btrfs`/`xfs`), and Docker (`linux/arm64`, `overlay`) via reproducible scripts in [`bench/`](bench/).

| Benchmark | Measured Result | Reference / Target | Notes |
| --- | --- | --- | --- |
| `10k`-file `create` (Method B) | **274.60–317.55 ms P95** | Target `< 1,000 ms` (**PASS**) | `274.60 ms` (`loadavg_1m=9.03`, standalone); `317.55 ms` (`loadavg_1m=4.57`, concurrent release build) |
| `10×` concurrent `10k create` | **1.61–2.13 s wall**, **1.01–1.20× APFS**, **`0 SQLITE_BUSY`** | Target `< 1.5×` physical (**PASS**) | `10/10 ok`, Method B on all 10 workspaces |
| `50k`-file `diff --stat` / `checkpoint` | **`53.39 ms` / `84.92 ms` P95** (`17a64b7`, `loadavg_1m=9.65`) | `< 60 ms` / `< 150 ms` (load-dependent; macOS APFS only) | Pure-Zig `index_fast` + Darwin `getattrlistbulk` + Tier 0/1/2 (`5/5` `tier1_inplace` on `0dfd679`). Spikes above `60 ms` under heavy load (`17a64b7` `load=15.05`: `63.59/98.66 ms`; paired throttled host: `0dfd679` `74.72/78.56 ms` & `136.19/140.23 ms` vs `17a64b7` `79.76/92.26 ms` & `136.79/166.20 ms`). Linux `statx` unbenchmarked at `50k`. |
| Large Zig monorepo (`~1.6 GiB`, 8 agents) | **`6.10 s` create** · **`250.65 MiB` APFS** · **`4,402 MiB` peak RSS** | `cp -cR`: `129.89 s` (`6,881 MiB` RSS) · `cp -R`: `299.96 s` (`13,818 MiB`) | **`21.3×` faster create vs `cp -cR`**, **`49.2×` vs `cp -R`**, **`55.1×` less disk vs `cp -R`**, **`36.0%` lower peak RSS**, `0 SQLITE_BUSY`, `0` leaked refs, `0` host pollution |
| 3-language anti-stale matrix | **`12/12 PASS` (100%)** | C++ / Rust / Zig × 4 cases | Equal ts, `+120 s` future artifact mtime, deleted header/module, interrupted build |
| Linux native `btrfs` / `xfs (reflink=1)` | **`12/12 PASS`** (`6/6` each) · seq `10k`: `btrfs` **`286.39 ms`** (`1.42×`), `xfs` **`111.24 ms`** (`2.14×`) | Real `FICLONE` + `pool init` + `10×` conc | `5×40 MiB` random: `btrfs` `0.006×`, `xfs` `0.0038×` · `10×` conc `10k`: `0 SQLITE_BUSY`, `btrfs` `Data +8.85 MB` (`0.1733×`, `Metadata DUP +53.62 MB × 2`, raw `statvfs 2.2737×`, `filefrag 20/20 shared`, `2.41 s`), `xfs` raw `statvfs 68.67 MB` (`1.3448× < 1.5×`, `5.74 s` on loopback) · see [RESULTS_M3_LINUX.md](bench/RESULTS_M3_LINUX.md) |
| Linux Docker (`ext4`/`overlay`) | **`12/12 PASS`** (`--init` & non-`--init`) | `copy_fallback` preview | Includes `pool init` path/trust/staging checks & `<defunct>` zombie leader reclaim |

*Honest attribution:* C++ incremental rebuild speedups are driven primarily by `ccache` (MetaFS preserves `in_work_tree` `build/` layout so direct hits stay intact). Global build-slot pooling intentionally trades some wall-clock concurrency for bounded peak RSS and OOM protection (`36.0%` lower peak RSS in the 8-agent dogfood run).

## Build Cache Reuse: What Works & What Doesn't

| Language | Strategy | What Works | Honest Caveat |
| --- | --- | --- | --- |
| **C / C++** | `ccache` primary, `sccache` fallback (`build/`, `cmake-build-*` in worktree) | High direct hit rate across distinct workspace paths | `sccache` disables `-ffile-prefix-map` and `SCCACHE_DIRECT` to prevent a 0% hit regression |
| **Rust** | `metafs warm` (clean-B0 build in external sibling dir) + `fork --copy-build-cache` (`incremental/` stripped) | Reuses compiled dependencies across workspaces sharing the exact B0 `warm_key` | Cross-branch changes to `b0_tree_sha`, `Cargo.lock`, `rustc -vV`, profile, target, features, or `RUSTFLAGS` trigger a cache miss and need a new warm entry |
| **Zig** | Shared `ZIG_GLOBAL_CACHE_DIR` + per-workspace `.zig-cache` | Shares global package/object entries across workspaces | Zig `0.16.0` `.zig-cache` embeds absolute workspace paths, so expect partial object rebuilds across distinct paths |
| **Other** | Policy excludes (`--exclude`, `.metafs.json`) | Full CoW isolation, checkpoints, forks, and rollback work out of the box | No language-specific compiler cache env wrapper |

## Opt-In Read-Only `git` Shim

Tools like Claude Code, Codex CLI, Cursor, and Aider often run `git status` or `git diff` to orient themselves — which breaks when `work/` intentionally contains no `.git`. Enable the opt-in read-only `git` shim per command (`--git-shim=readonly` on `metafs exec` / `metafs env`) or per repo (`"git_shim": "readonly"` in `.metafs.json`; default stays `"off"` and `--git-shim=off` overrides repo config).

- **Zero `.git` inside `work/`, zero ambient leakage.** When enabled, MetaFS prepends `$METAFS_HOME/shims/readonly` (containing a multi-call `git` symlink to `metafs`) to `PATH` and passes `METAFS_GIT_SHIM_*` vars without leaking `GIT_DIR`, `GIT_WORK_TREE`, or `GIT_INDEX_FILE` into the child shell. Calling `metafs` inside a shimmed shell strips the shim directory from `PATH` so internal plumbing always runs real `git`.
- **Read-only allowlist without mutating index or host `.git`.** Scrubs incoming `GIT_*`, `METAFS_GIT_SHIM_*`, and pager/viewer vars (`PAGER`, `MANPAGER`, `BROWSER`, `LESSOPEN`, `LESSCLOSE`), enforces `cwd` inside `work/`, injects `--no-pager`, `GIT_OPTIONAL_LOCKS=0`, read-only `-c` overrides (`core.pager=cat`, `core.fsmonitor=false`, `core.hooksPath=/dev/null`, `gc.auto=0`, `maintenance.auto=false`), `--no-ext-diff` + `--no-textconv` (for `diff`/`log`/`show`/`diff-tree`), and `--no-textconv` (for `blame`), and allows `status` (without `-v`/`--verbose`), `diff`, `log`, `show`, `diff-tree`, `rev-parse`, `rev-list`, `merge-base`, `describe`, `shortlog`, `ls-files`, `ls-tree`, `cat-file` (without `--textconv`/`--filters`), `show-ref`, `for-each-ref`, `check-ignore`, `blame`, `grep`, and read-only `branch` forms (`--show-current`, `--list`, `-a`/`-r`/`-v`, etc.; positionals require `--list`).
- **Fail-closed rejection (exit `126`).** Blocks write/mutating commands (`commit`, `checkout`, `switch`, `reset`, `clean`, `push`, `pull`, `merge`, `rebase`, `stash`, `add`, `rm`, `tag`, `config`, `worktree`, etc.), mutating `branch` forms, dangerous flags and their `parse-options` prefix abbreviations (`--output` and `--help` on any subcommand, `status -v`/`--verbose`, `--ext-diff`, `--textconv`, `cat-file --t*`/`--filters`, `diff`/`grep --no-ind*`, `grep` `-O`/bundled `-*O*`/`--op*`), and global escape flags (`-C`, `--git-dir`, `--work-tree`, `-c`, `--config-env`, etc.) with guidance toward `metafs checkpoint`, `rollback`, `fork`, and `commit`.

*Honest note & architecture boundaries:*
- `--git-shim=readonly` is a **guardrail against accidental AI Agent mutations**, **not** an OS-level security sandbox: inside the same UID, the real `git` binary and host `GIT_DIR` remain reachable if explicitly bypassed. Pre-configured host/global `filter.<driver>.clean`/`.smudge` drivers matched by `.gitattributes` are not dynamically rewritten on `status`/`diff`/`blame` (only explicit `cat-file --filters` / `--textconv` are blocked). Under `-c diff.autoRefreshIndex=false`, `git diff --stat` via the shim may report `Bin N -> N bytes` for a touched-but-identical binary file (while keeping the index untouched).
- Shim `HEAD` currently reflects the host repository's `HEAD`; a workspace-scoped virtual read-only `gitdir` is deferred to `v0.2.1`.
- Do **not** manually run `git gc --prune=now` on the host repository while active MetaFS workspaces exist.
- `metafs exec` is for **non-interactive commands** only (no `tcsetpgrp` interactive TTY job control).

## Platform Support Matrix

| Platform / Filesystem | Status | Workspace Backend | Notes |
| --- | --- | --- | --- |
| macOS `aarch64` / APFS | **Production-ready** | `clonefile` | Verified end-to-end across scale, anti-stale, dogfood, and E2E 1–25 suites |
| Linux `aarch64` / `x86_64` (`ext4` / `overlay`) | **Preview-only** | `copy_fallback` | Verified `12/12` in Docker (`--init` and non-`--init`); no block-level CoW |
| Linux `btrfs` / `xfs` (reflink) | **Production-ready** | `ficlone` | Native kernel verified **`12/12 PASS`** on Ubuntu 22.04 `x86_64` (`6.8.0-101-generic`), incl. parallel walk, `pool init` (XFS `-m reflink=1`), anti-stale (`cpp`/`rust`), `SIGKILL` reclaim, and `10k` bench (`btrfs` default `Metadata, DUP` adds `2×` physical metadata for 100k tiny inodes; `xfs` `10×` conc `5.74 s` on 1G loopback; `btrfs_subvol` & `bcachefs` unverified) |

## Installation

### Prebuilt Release Tarballs

Download the archive for your target (`aarch64-macos`, `x86_64-linux-musl`, or `aarch64-linux-musl`) and `SHA256SUMS.txt` from GitHub Releases:

```sh
shasum -a 256 -c SHA256SUMS.txt
tar -xzf metafs-0.3.0-<target>.tar.gz
sudo install -m 0755 metafs-0.3.0-<target>/metafs /usr/local/bin/metafs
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

## 60-Second Quickstart

```sh
# 1. Initialize MetaFS for the current Git repo (same volume by default)
metafs init --adapters cpp,rust,zig

# 2. Spawn isolated workspaces (and optionally pre-warm Rust target/ cache)
metafs create agent-1 --json
metafs warm agent-1 --offline --dry-run    # optional, Rust repos only

# 3. Run builds under global build-slot pooling and cache env
metafs exec agent-1 -- cmake --build build

# 4. Checkpoint, fork from history, and roll back without wiping caches
metafs checkpoint agent-1 -m "baseline fix"
metafs fork agent-1 agent-2 --at ckpt-1
metafs rollback agent-1 --to base

# 5. Export the winning patch to a branch, discard dead ends, and GC
metafs commit agent-1 --branch metafs/agent-1 -m "feat: winner"
metafs rm agent-2 --force
metafs rm agent-1
metafs gc --purge-tombstones --purge-warm-cache
```

## Known Limitations & Roadmap

- **`50k` latency scope & rollback cost:** `50k` latency targets (`< 60 ms` `diff --stat` P95 / `< 150 ms` `checkpoint` P95) are verified on **macOS APFS (`getattrlistbulk`) only**; Linux `statx` has **not** yet been benchmarked at `50k`. On macOS `17a64b7` (`loadavg_1m=9.65`), `50k diff --stat` P95 was `53.39 ms` and `checkpoint` P95 was `84.92 ms`; under heavy host contention, `diff --stat` P95 exceeded `60 ms` (`17a64b7` `load=15.05`: `63.59 ms`; `0dfd679` `loadavg 5.52/13.54/19.31`: `78.71 ms`, paired back-to-back `78.56 ms` vs `17a64b7` `92.26 ms`, `5/5` `tier1_inplace`; see [bench/RESULTS_M3_SCALE.md](bench/RESULTS_M3_SCALE.md)). `50k rollback --to base` remains `~1.8–3.1 s` depending on load.
- **Zig `0.16.0` cross-path `.zig-cache`:** Distinct absolute workspace paths still cause partial object rebuilds.
- **Roadmap:**
  - `metafs create --ref <branch|tag|sha>` to create workspaces directly from arbitrary Git refs.
  - Native kernel verification for `bcachefs` / `btrfs_subvol` and reducing `xfs` concurrent `10k` metadata contention on loopback.
  - Additional language adapters (Go, Python/Node native extensions) and faster `50k` rollback / Linux `50k` benchmarking.

## Documentation & License

- [skills/metafs/SKILL.md](skills/metafs/SKILL.md) — Runtime AI agent decision contract (dynamic binding override priority, four-surface file discipline, `--no-slot` vs pooled `exec`, error-code recovery)
- [DESIGN.md](DESIGN.md) — Architecture, CoW backends, SQLite WAL schema, Git plumbing invariants, and §9.2 targets
- [docs/JSON_SCHEMA_V1.md](docs/JSON_SCHEMA_V1.md) — Frozen v1 `--json` envelopes, exit codes, and command schemas
- [CHANGELOG.md](CHANGELOG.md) — Release notes
- [CONTRIBUTING.md](CONTRIBUTING.md) — Zig `0.16.0` setup, module DAG rules, and PR checklist
- [SECURITY.md](SECURITY.md) — Security boundaries and responsible disclosure
- [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) — Vendored SQLite `3.55.0` attribution and checksums
- [`bench/`](bench/) — Reproducible scripts, raw JSON datasets, and reports ([scale](bench/RESULTS_M3_SCALE.md), [Linux](bench/RESULTS_M3_LINUX.md))
- [LICENSE](LICENSE) — MIT License
