# MetaFS

**The `git worktree` replacement built for parallel AI coding agents: native CoW sub-second real directories, zero FUSE, zero host repo pollution, zero cold-build penalty.**

[简体中文](README.zh-CN.md) · `v2.1.0` (`CLI v2` / `JSON_SCHEMA_V2`) · macOS APFS & Linux `btrfs`/`xfs` (`ext4`/`overlay` preview) · MIT License

### Give This Prompt to Your Coding Agent (Fastest Start)

Paste this single prompt into **Antigravity**, **Claude Code**, **Codex**, or **Cursor** (works from any directory — installs MetaFS on your machine without touching any repo):

```text
Install MetaFS by following https://metafs.metask.ai/INSTALL.md
```

Start a fresh session (or reload plugins) so the installed plugin/skill activates; once active, it guides the agent on when to run `metafs sys init` inside a target Git repo.

Or run directly in your terminal (Cloudflare R2 CDN, zero `jq`/sudo/Zig/git-clone, mandatory SHA-256 verification):

```sh
# 1. Machine-level install (once, from any directory)
curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --auto

# 2. Per-project usage (later, inside a specific Git repository)
cd /path/to/your-git-repo
metafs sys init && metafs create agent-1
metafs exec agent-1 --git-shim=readonly -- <your-build-or-test-cmd>
metafs export agent-1 --branch metafs/agent-1 -m "feat: winner"
metafs rm agent-1
```

---

## Why You Need MetaFS

Running 5–10 AI coding agents concurrently on a compiled monorepo breaks `git worktree`, `cp -R`, and FUSE-based virtual filesystems at once:

- **Disk explosion & cold builds.** `git worktree` and `cp -R` duplicate every byte. Across 8 agents on a `~1.6 GiB` Zig monorepo, `cp -R` writes **`13,818 MiB`** in **`299.96 s`** (and even `cp -cR` takes **`129.89 s`**) — still starting with empty build directories.
- **Shared build corruption & stale binaries.** Cargo's `.cargo-lock` serializes shared `target/` directories; CMake/Ninja manifests overwrite each other. Naive clones or blunt `git checkout` calls leave equal or future-dated artifact mtimes, shipping stale binaries or dirty-manifest loops.
- **Unbounded compiler RSS.** 8 unconstrained agents spawning parallel compilers spike peak RSS past **`6,881 MiB`** (and risk orphaned compiler trees on `SIGKILL`).
- **FUSE VFS syscall tax.** Compilers issue hundreds of thousands of `stat`, `open`, `readlink`, and `mmap` calls; routing them through userspace FUSE adds constant overhead and macOS kext friction.
- **Host repo & resource collisions.** Parallel agents dirty working trees, fight over `HEAD`/branches, collide on hardcoded debug ports, and leave orphaned speculative branches behind.

**What MetaFS gives you instead — Four Orthogonal Dimensions on a CoW Storage Substrate:**

CoW (`clonefileat` on macOS APFS, `FICLONE` on Linux `btrfs`/`xfs`, zero FUSE) is the underlying storage substrate — **not** a standalone user-facing primitive. Every capability in MetaFS `v2.1.0` maps symmetrically onto **4 Capability Dimensions ↔ 4 First-Class Domain Objects**:

1. **Isolation ↔ `Workspace` (incl. Snapshot DAG)** — Git commit algebra + native CoW working directory (`<repo>/.metafs/nodes/<id>/work`, zero `.git`) + `0444 ro-gitdir` one-way read-only barrier (`--git-shim=readonly`). Strictly isolated inward (`create`/`fork`/`snap`/`restore`/`diff`/`rm`/`pin` + `exclude_dirs`), merging back to the host repo **only** via `export` (with stacked-fork auto-promotion & safe 3-way `--onto head` non-revert merge).
2. **Cache ↔ `WarmDir`** — Outside Git version truth (`.metafs/warm/dirs/<slug>/`), monotonically flowing outward across branches via CoW (`warm_dirs` + `sys warm` + exit-`0` pooled `exec` auto-harvest), and lossily LRU-evictable (`build.warm_max_mb`) without ever polluting version truth.
3. **Resource ↔ `Slot & Lease` (incl. `HostEnvelope`)** — Short-half-life physical quotas: per-workspace `slots`/ports (`METAFS_SLOT_*`, safe host port range `20000–29999`), container `domain_id`- & Linux cgroup v2 / OS `HostEnvelope`-throttled pooled build `Lease`, and dynamic `--lock` scarce mutexes — atomically admitted at `exec` commit time or returning a fresh `SLOT_TIMEOUT` Rejection Receipt.
4. **Trajectory ↔ `Step`** — Markov state-transition edge (`before_digest -> act -> after_digest` + `verify_key` + `cost`), folding ~2ms zero-object-write `FastStateDigest`, local `.gitignore`d `seeds_digest` (excluding `warm_dirs`/`exclude_dirs` derived caches), `WarmDir` seed provenance, and resource cost (`wait_ms`, `run_ms`, `cpu_ms`, `max_proc_rss_mb`) onto discrete causal edges (`status` / `log` / `sys doctor`) to drive **Active Markov Closed-Loop Control**:
   - **Skip redundant verification** via `here.verified_commands` — scoped to **`here.state_digest` (Git tree + non-ignored untracked files) + `here.seeds_digest` (local `.gitignore`d seed files/symlinks/dirs, excluding `warm_dirs`/`exclude_dirs`) + `(git_shim, exact argv)`** across `snap` bridges and `fork` lineage (`seeds_digest: null` fails closed; any newer failure revokes prior green qualification; historical `here.observed`/`log` rows alone never authorize skipping).
   - **Stop blind retries (`ZERO_PROGRESS_RETRY`)** via `here.failed_at_digest` / `status.warnings` / `metafs log` whenever a command fails repeatedly at an unchanged `state_digest`.
   - **Right-size `--jobs`** via `here.cost_priors` (`recommended_max_jobs` sized against live `HostEnvelope` RAM/CPU).

---

## 60-Second Quickstart

### Install

```sh
# Recommended: binary + skill + auto-detect Antigravity / Claude Code / Codex plugins (Cloudflare R2 CDN, SHA-256 verified)
curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --auto

# Minimal: CLI binary only -> ~/.local/bin/metafs (no plugins or skills)
curl -fsSL https://metafs.metask.ai/install.sh | sh

# Explicit harness flags, self-update & clean uninstall
curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --with-skill --with-antigravity --with-claude --with-codex
metafs update           # or: metafs update --check | --binary-only | --version <ver>
curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --uninstall

# Or build from source (requires exact Zig 0.16.0)
git clone https://github.com/metask-ai/metafs.git && cd metafs
zig build -Doptimize=ReleaseSafe && ./zig-out/bin/metafs --version --json
```

Prebuilt release tarballs (`aarch64-macos`, `x86_64-linux-musl`, `aarch64-linux-musl` + `SHA256SUMS.txt` + offline plugin bundle) are served from Cloudflare R2 at `https://metafs.metask.ai` (and mirrored on GitHub Releases; override via `METAFS_BASE_URL`). Verify anytime with `shasum -a 256 -c SHA256SUMS.txt`.

### 5-Step Core Workflow

```sh
# 1. Initialize project-local .metafs/ and two-layer .git barrier in your Git repo (language-agnostic)
metafs sys init

# 2. Spawn an isolated CoW workspace (auto-allocates slot index, namespace, and runtime bindings; named ports & METAFS_SLOT_* if declared in .metafs.json)
metafs create agent-1

# 3. Run commands under build-slot pooling, optional dynamic `--lock`, universal job env vars, and read-only git (no .git in work/)
metafs exec agent-1 --git-shim=readonly --lock db -- cmake --build build
# Inspect resolved env vars anytime: metafs env agent-1 --format sh  (or read bindings.json)

# 4. Inspect Markov state, causal Step trajectory, snapshot, and diff without touching host
metafs status agent-1 --json && metafs log agent-1 --limit 10
metafs snap agent-1 -m "baseline fix"
metafs diff agent-1@base..agent-1 --stat

# 5. Export the winning patch to a standard Git branch (stacked-fork FF & 3-way --onto head safe) and delete in O(1)
metafs export agent-1 --branch metafs/agent-1 -m "feat: winner"
metafs rm agent-1
```

> **Tip — `v2.1.0` four orthogonal dimensions in `.metafs.json` (or gitignored `.metafs/config.json`):** Configure `exclude_dirs` (`Isolation / Workspace`), `warm_dirs` (`Cache / WarmDir`), and `resources` + `slots` (`Resource / Slot & Lease`) declaratively with zero shell hooks — while `Trajectory / Step` (`metafs status` + `metafs log`) tracks causal digests, cache provenance, and RSS priors automatically:
> ```json
> {
>   "version": 2,
>   "git_shim": "readonly",
>   "exclude_dirs": ["build"],
>   "warm_dirs": [{ "path": "target", "exclude": ["debug/incremental"], "max_mb": 2048 }],
>   "resources": { "gpu": 2, "db": 1 },
>   "slots": {
>     "http_port": { "kind": "port" },
>     "server": { "kind": "pool", "values": ["10.0.1.10", "10.0.1.11"] },
>     "api_url": { "kind": "template", "value": "http://127.0.0.1:${slots.http_port}" },
>     "mode": "ci"
>   }
> }
> ```
> Pre-warm caches explicitly with `metafs sys warm -- <build-cmd>`, throttle scarce shared resources with `--lock gpu:2 --lock db` (canonical `METAFS_LOCKS`), and reclaim orphans after `rm -rf <repo>` via `metafs sys resources ls` / `metafs sys resources release <owner_token>`.

---

## Core Advantages & Deep Dive

### Two-Plane Storage Architecture

MetaFS ships **28 operational CLI commands** (`8` mutating, `8` read-only [incl. `log`], `3` sugar, `8` `sys`, `1` `update`) over a single two-plane layout backing the 4 first-class domain objects (`Workspace` & Snapshot DAG, `WarmDir`, `Slot & Lease`, `Step`):

```text
<repo>/                                    Host Git Repo (working tree, HEAD, branches untouched)
├── .git/refs/metafs/
│   ├── nodes/<id>/                        private base/head/branch/cursor survival roots
│   └── pins/<name>                        lifecycle-independent pinned snapshots
└── .metafs/                               project-local, relocatable via `mv <repo>`
    ├── .git/                              Layer 1 barrier (non-bare; bare = false; shields .metafs/ from `git clean -fdx`)
    ├── state.db                           workspaces, snapshot_cache, steps causal ledger, project slots, op_journal
    ├── locks/                             store.lock + nodes/<id>.lock
    ├── nodes/
    │   ├── .git                           Layer 2 barrier (invalid gitfile; stops raw `git` inside work/)
    │   └── <id>/{work/,index,ro-gitdir/}  real dir (zero .git) · external index · detached 0444 HEAD
    ├── runtime/<id>/                      0444 bindings.json / bindings.env + exclusive dirs
    ├── warm/dirs/<slug>/                  declarative warm_dirs CoW snapshots (outside work/)
    ├── cache/                             project cache storage
    └── shims/readonly/                    opt-in read-only `git` allowlist shim (`--git-shim=readonly`)

~/.metafs/                                 pure host-global ledger (ZERO project metadata)
├── resources.db                           domain_id-partitioned opaque `owner_token` leases, locks & host pools (20000–29999)
├── resources.json                         optional user-defined host pools & port_range
└── locks/resources.lock                   cross-project serialization lock
```

- **Zero host pollution, two-layer `.git` barrier.** Host `git clean -fdx` skips `.metafs/`, raw `git` inside `work/` exits `128` without walking up to host `.git`, and `--git-shim=readonly` uses detached `ro-gitdir/` (`0444` `HEAD` + `commondir`) with a strict 24-subcommand read-only allowlist + dangerous-option denylist (blocked flags or missing/corrupt `ro-gitdir/` fail closed with exit `126`).
- **Zero global project pollution & zero-sidecar read-only queries.** 100% of project state (`state.db`, `nodes/`, `work/`, `runtime/`, `warm/`, `cache/`, `shims/`) lives inside `<repo>/.metafs/`. `sys init`, read-only queries (`ls`/`show`/`diff`/`refs`/`ops`/`status`/`log`), and `--dry-run` open WAL databases through an in-memory heap-SHM VFS (`metafs-ro-wal`) creating **zero** `-wal`/`-shm` sidecars and **zero** files under `~/.metafs/`. On live `create`/`exec`, `~/.metafs/resources.db` stores only opaque `owner_token`s and kernel `domain_id`s (`<boot_id>:<pid_ns_ino>`, zero repo paths or metadata) for container-safe cross-project port (`20000–29999`) and build-slot coordination; set `METAFS_HOST_RESOURCES=local` (or if `~/.metafs/` is unwritable) to keep live runs strictly inside `<repo>/.metafs/state.db` with zero `~/.metafs/` directory at all (emits `LOCAL_RESOURCE_POOL_FALLBACK`).
- **Anti-stale `restore`, container-aware `HostEnvelope`, & Markov `Step` ledger.** `restore` uses 4-class diff-only rollback (preserving seeds and build artifacts unless cleaned), bumps restored source mtimes above artifact mtimes, and clamps future-dated artifacts. `exec` and `try` run inside process-group `Lease` slots throttled by `HostEnvelope` (Linux cgroup v2 `cpu.max`/`memory.max`/PSI/`oom_kill` or OS RAM + low-memory circuit breaker, `mem_per_job_mb = 900` default), record causal `Step` transitions (`before_digest -> act -> after_digest`), and reject nested pooled `exec`.

### Comparison vs Alternatives

| Capability | **MetaFS `v2.1.0`** | `git worktree` | Manual `cp -cR` (APFS) | FUSE / Virtual Layered FS |
| --- | --- | --- | --- | --- |
| `10k`-file workspace create | **398.18 / 421.73 ms** (med/P95) | Full checkout + index rebuild | Fast clone, manual Git wiring | Fast mount, VFS tax |
| Host repo isolation | **Untouched** (`refs/metafs/*`, `0444 ro-gitdir`) | Shared worktree/lock metadata | Easy to corrupt shared `.git` | Upper/lower layer drift risk |
| Storage locality | **`<repo>/.metafs/`** (relocatable) | Sibling dirs + `.git/worktrees/` | Manual | Mount points |
| Snapshot branch / pin / stacked export | **Built-in** (`--from <ws>@<sel> \| pin:<name>`, 3-way `--onto head`) | Manual branch + copy | Manual | Manual |
| Tombstone-free O(1) delete | **Built-in** (frees name, slot, host leases) | `worktree remove` | Manual | Manual |
| Anti-stale restore | **Built-in** (4-class diff + mtime clamp) | Blunt checkout | None | None |
| Compiler / linker I/O path | **Native filesystem** | Native filesystem | Native filesystem | Userspace VFS overhead |
| Build-slot, cgroup `HostEnvelope` & port/KV isolation | **Built-in** (`Lease`, `HostEnvelope`, `domain_id`, `slots`, `20000–29999`) | None | None | None |
| Causal `Step` trajectory & Markov closed-loop control | **Built-in** (`log`, ~2ms `FastStateDigest`, `verified_commands`, `ZERO_PROGRESS_RETRY`, `cost_priors`) | None | None | None |

### Measured Benchmarks

Provenance: macOS rows ran on **Apple M5** (10 CPUs, `32 GiB` RAM, macOS `27.2.1`, APFS, `zig 0.16.0`, `git 2.54.0`); Linux native rows on **Ubuntu 22.04 `x86_64`** (`6.8.0-101-generic`, 8 CPUs, `31 GiB` RAM, loopback `btrfs`/`xfs`); Docker rows on `linux/arm64` (`6.18.58`, `overlay`). **`v1.0.0` rows ran on base HEAD `952055361d61` with an uncommitted working tree** (pre-two-plane split; re-run pending). Full data: [RESULTS_V1_0_0.md](bench/RESULTS_V1_0_0.md), [results_v1_0_0_50k.json](bench/results_v1_0_0_50k.json), [RESULTS_M3_LINUX.md](bench/RESULTS_M3_LINUX.md), [RESULTS_M3_SCALE.md](bench/RESULTS_M3_SCALE.md), [RESULTS_COW_CACHE.md](bench/RESULTS_COW_CACHE.md).

| Benchmark | Measured Result | Reference / Target | Version & Notes |
| --- | --- | --- | --- |
| `10k create --from host` | **`398.18 ms` med / `421.73 ms` P95** | `< 1,000 ms` (PASS) | `v1.0.0` (`952055361d61` dirty, `load=11.16`); `0` leaked refs after `rm` (no `sys gc` needed) |
| `10×` conc. `10k create` | **`1,688.79 ms` wall**, `10/10 ok`, `0 SQLITE_BUSY`, `0.98 MiB` (`0.02×`, noisy) | `< 1.5×` APFS (PASS) | `v1.0.0` (`load 10.12→9.71`; `statvfs` noisy under reclaim) |
| `50k diff --stat` / `snap` / `restore` | **`46.96/50.77 ms`** · **`104.55/115.84 ms`** · **`1,788.16/1,950.84 ms`** | `< 60 ms` / `< 150 ms` (PASS) | `v1.0.0` med/P95, **macOS APFS only** (`-37.2%/-23.2%/-42.6%` med vs `v0.2.0`) |
| 8-agent Zig monorepo (`~1.6 GiB`) | **`6.10 s` create** · **`250.65 MiB` APFS** · **`4,402 MiB` peak RSS** | `cp -cR`: `129.89 s` (`6,881 MiB` RSS) · `cp -R`: `299.96 s` (`13,818 MiB` disk) | **`v0.1.0`** (`fb2e333646a6`): `21.3×` faster vs `cp -cR`, `49.2×` vs `cp -R`, `55.1×` less disk vs `cp -R`, `36.0%` lower peak RSS |
| 3-language anti-stale matrix | **`12/12 PASS`** | C++ / Rust / Zig × 4 cases | Equal ts, `+120 s` future mtime, deleted dep, interrupted build (`v0.1.0` baseline) |
| Linux native `btrfs` / `xfs (reflink=1)` | **`12/12 PASS`** (`6/6` each) · seq `10k`: `btrfs` **`286.39 ms`** (`1.42×`), `xfs` **`111.24 ms`** (`2.14×`) | Real `FICLONE` + `10×` conc. | Historical **`0770ef1`**; `v1.0.0` gated by `linux-reflink-smoke` in `ci.yml` & `release.yml` |
| Linux Docker (`overlay`) | **`12/12 PASS`** (`init` & `no_init`) | `copy_fallback` preview | `v1.0.0` (`aarch64-linux-musl`, zombie-leader reclaim verified) |

*Honest attribution:* C++ incremental rebuild speedups come primarily from `ccache` (MetaFS keeps `in_work_tree` `build/` layout so direct hits survive). Global build-slot pooling intentionally trades some wall-clock concurrency for bounded peak RSS and OOM protection (`36.0%` lower peak RSS in the 8-agent Zig dogfood run).

### Language-Agnostic Build Cache Strategy (`WarmDir`)

In **`v2.0+`**, MetaFS removed all language-coupled adapters (`src/adapter/*`) and compiler-specific PATH shims in favor of declarative `warm_dirs` (`[{ "path", "exclude", "max_mb" }]`) plus universal concurrency env vars (`METAFS_BUILD_JOBS`, `CARGO_BUILD_JOBS`, `CMAKE_BUILD_PARALLEL_LEVEL`, `MAKEFLAGS`):

| Stack | Recommended `.metafs.json` Config | Pre-warm / Auto-Harvest Behavior |
| --- | --- | --- |
| **Zig** | `"warm_dirs": [{ "path": ".zig-cache", "exclude": ["tmp"] }]` | CoW-seeded on `create`, lazy-seeded before pooled `exec`, auto-harvested on exit `0` (reuses `.zig-cache/o` C/static archives across paths) |
| **Rust** | `"warm_dirs": [{ "path": "target", "exclude": ["debug/incremental", "tmp"] }]` | Optional `metafs sys warm -- cargo build`; `--copy-build-cache` honors `exclude` |
| **C / C++** | `"exclude_dirs": ["build", "cmake-build-*"]` | Pairs cleanly with `ccache` / `sccache` via in-worktree layout |
| **Any language (JS, Go, Python, ...)** | `"warm_dirs"` / `"exclude_dirs"` / `"resources"` | Identical 4D CoW isolation, `WarmDir` seeding, dynamic `--lock`, and `Step` telemetry |

**Upgrading from `v1.x` / `v2.0.x` -> `v2.1.0`:**
1. Remove any legacy `"adapters"` from `.metafs.json` / `.metafs/config.json` (else exit `2` / `CONFIG_V1_ADAPTERS_REMOVED`).
2. Use `"version": 2`, `"exclude_dirs"`, `"warm_dirs"`, and optional `"resources"` / `"slots"`.
3. Drop removed v1 `--adapters`, `--strict-cache`, and language-specific `sys warm` flags; pass `-- <cmd...>` to `metafs sys warm`.
4. Existing `state.db` (`uv=5`) and `resources.db` (`uv=1`) upgrade additively on open (`steps`, `resource_locks`, `slot_key`, and `domain_id` columns/tables are created automatically).

### AI Agent & Harness Integration (Reliability Tiers)

Not every integration mechanism is equally reliable. **Prefer a native Plugin (deterministic hooks + MCP) whenever your harness supports it**, because standalone Skills rely on probabilistic LLM triggering and require the user to remind the agent:

| Tier | Harness / Mechanism | Install (`--auto` detects automatically) | Deterministic Enforcement | Honest Caveat |
| --- | --- | --- | --- | --- |
| **Tier 1 (Strongest)** | **Antigravity Plugin** (`plugins/metafs/`) | `install.sh --auto` (or `--with-antigravity`) | `SessionStart` + `PreToolUse` (path-remapping guardrail + anti-worktree) + MCP (`metafs_overview`, `metafs_prepare_worker`, `metafs_studio` Studio UI) + `rules/AGENTS.md` + Skills | `/swarm` workers do not run `PreToolUse` hooks; verify `metafs_overview` before landing |
| **Tier 1 (Strongest)** | **Claude Code Plugin** (`.claude-plugin/`) | `install.sh --auto` (or `/plugin install metafs --marketplace metask-ai/metafs`) | `SessionStart` + `PreToolUse` (blocks `EnterWorktree`, `Agent(isolation:"worktree")`, `Bash` `git worktree add`, and workspace `git init`/`.metafs` writes) + MCP + Skills | Guardrail against accidental worktree/host writes, not an OS kernel sandbox |
| **Tier 1 / 1.5** | **Codex Plugin** (`.codex-plugin/`) | `install.sh --auto` (or `codex plugin marketplace add` + `codex plugin add metafs@metafs`) | Native MCP (`metafs_overview`, `metafs_prepare_worker`, `metafs_studio`) + Skills; optional project-local `.codex/hooks.json` via `install.sh --init-codex-hooks <repo>` | Codex CLI `0.179.0` currently has `plugin_hooks = removed`, so plugin-bundled hooks do not auto-run yet; opt into project-local `.codex/hooks.json` (zero global `~/.codex/hooks.json` edit) and trust via `/hooks` |
| **Tier 2 (Manual / Fallback)** | **Standalone Skill** (`~/.agents/skills/metafs/SKILL.md`) | `install.sh --with-skill` | Agent reads `SKILL.md` when triggered (Cursor, OpenCode, Aider, etc.) | **Skill triggering is probabilistic** — explicitly ask the agent to use MetaFS or add a 1-line note in your repo's `AGENTS.md` / `CLAUDE.md` |

- **External Headless CLIs (`claude`, `codex`, `agy`, Aider)**: Wrap the agent with `metafs exec <ws> --no-slot --git-shim=readonly -- <agent>`. `--no-slot` keeps the outer agent session from holding a build slot so inner leaf builds can acquire pooled `Lease` slots; `--git-shim=readonly` lets read-only `git` commands work without `.git` in `work/`.
- See [`plugins/metafs/README.md`](plugins/metafs/README.md) for the complete 3-harness plugin guide, MCP schemas, Studio UI, and hook verification.

| Workflow Mode | How to Launch | Guardrail Behavior *(not an OS kernel sandbox)* | Best For |
| --- | --- | --- | --- |
| **Path-Remapping Guardrail** *(recommended in Antigravity)* | `invoke_subagent(TypeName: "self", Workspace: "inherit")` with `worker_brief` | `PreToolUse` hook auto-remaps host paths to `work_path`, blocks host `.git` & `.metafs/**`, guards write-root/symlinks, and wraps shell in `metafs exec` | Parallel subagents inside Antigravity |
| **Native Plugin Hooks + MCP** *(Claude Code & Codex)* | Installed via `install.sh --auto` (plus optional `--init-codex-hooks .` for Codex) | `SessionStart` injects live workspace state; `PreToolUse` blocks `EnterWorktree` / `Agent(isolation:"worktree")` / `git worktree add` and workspace `git init` | Parallel coding sessions in Claude Code & Codex |
| **Scoped Process Env + Read-Only Git Shim** | `metafs exec <ws> --no-slot --git-shim=readonly -- <agent>` | Sets `cwd = work_path`, scrubs `GIT_*`, attaches detached `ro-gitdir` (mutating `git` exits `126`), keeps outer `--no-slot` | External headless CLIs (`claude`, `codex`, `agy`) |
| **Cooperative `/swarm`** | `swarm(action: "add", name, workspace: "inherit", brief: worker_brief)` | Brief-guided file edits + `metafs exec` for shell (verify `metafs_overview` `host_dirty_count` before landing) | Multi-agent `/swarm` coordination |

---

## Engineering Reliability, Boundaries & Further Reading

### Formal Verification

**`3/3` consolidated TLA+ specs (`<15s` TLC runtime), `0` errors, `144/144` (`100%`) top-level action coverage, `41/41` safety invariants, deadlock-free** (`./scripts/check_tla.sh`, pinned `tla2tools.jar v1.8.0`), plus **Layer 3 ground-truth SQLite delta trace validation** (`MetaFSResourcePlaneTrace.tla`, `./scripts/check_tla_trace.sh`, `18` post-commit events, `11/11` invariants, `12/12` actions, & `4/4` Red-Phase mutation rejections at exact `traceIdx`). See [specs/tla/COVERAGE_MATRIX.md](specs/tla/COVERAGE_MATRIX.md) for full traceability to Layer 1/2 Runtime Verification (`src/core/rv.zig`) and black-box E2E oracles (`src/cli/e2e/{oracle.zig,verification_oracle_test.zig}`).

| Spec | States Gen. | Distinct | Actions | Invariants | Key Property Verified |
| --- | ---: | ---: | ---: | ---: | --- |
| `MetaFSWorkspaceTrajectory.tla` | `304,339` | `107,883` | `62/62` | `22/22` | 4-state `Workspace` lifecycle, Git survival roots under concurrent `git gc`, and Markov `Step` causal ledger (`(state_digest, seeds_digest)` equivalence, `EditSeeds`, failure revocation, `snap` bridge, revocation- & fork-safe pruning, lineage GC) |
| `MetaFSResourcePlane.tla` | `666,049` | `82,818` | `39/39` | `11/11` | Two-plane `.metafs/state.db` ↔ `~/.metafs/resources.db` opaque `owner_token` privacy, `domain_id` container isolation, `pooled`/`unpooled` PGID leases, `resource_locks`, `warm` vs `gc` (+ Layer 3 trace replay) |
| `MetaFSGitSubstrate.tla` | `6,162` | `3,201` | `43/43` | `8/8` | Two-layer `files` ref backend (`looseRef` + `packedRef`) seqlock `for-each-ref`, `update-ref` CAS, and loose-object fanout retry under concurrent `git pack-refs` / `git gc` |

*Finite model checking verifies protocol logic — it does not prove OS kernel syscall implementations (`clonefileat`, `FICLONE`, `setpgid`).*

### Platform Support Matrix

| Platform / Filesystem | Status | CoW Backend | Verification Scope |
| --- | --- | --- | --- |
| macOS `aarch64` / APFS | **Production-ready** | `clonefile` | Scale, anti-stale, dogfood, and `CLI v2` E2E suites |
| Linux `btrfs` / `xfs (reflink=1)` | **Production-ready** | `ficlone` | Historical `0770ef1` native `12/12`; `v1.0.0` gated by `linux-reflink-smoke` in **both** `ci.yml` & `release.yml` |
| Linux `ext4` / `overlay` | **Preview-only** | `copy_fallback` | Verified in Docker (`--init` and non-`--init`); no block-level CoW |

### Honest Boundaries

- **Workspace guardrails (`PreToolUse` & `ro-gitdir`), NOT an OS security sandbox:** MetaFS is a CoW workspace manager (`git worktree`++) for trusted collaborating agents — not a Landlock/Seatbelt/container sandbox. `PreToolUse` auto-remaps host paths and catches common tool-call slips (dynamic scripts inside `sh` are not AST-checked, user hooks fail open on crash/timeout, and `/swarm` workers do not execute plugin `PreToolUse` hooks). Within the same UID, real `git` and host files remain reachable if deliberately bypassed; pre-configured `.gitattributes` clean/smudge filters stay outside shim scope. Always verify host cleanliness via `metafs_overview` / `git status` before landing, and run untrusted code in a container or VM.
- **Verification equivalence boundary (`here.verified_commands`), NOT hermetic Bazel hashing:** `here.verified_commands` (`here.verified`) is scoped to `here.state_digest` (Git tree + non-ignored untracked files) + `here.seeds_digest` (local `.gitignore`d seed files/symlinks/dirs, excluding `warm_dirs`/`exclude_dirs` derived caches; over-budget or escaping-symlink seeds fail closed with `seeds_digest: null`) + `(git_shim, exact argv)`. MetaFS does **not** fingerprint external OS environment variables, `PATH` toolchains, wall-clock time, or external services; `--lock` and `shared`-binding runs are excluded, historical `here.observed`/`log` rows alone never authorize skipping, and any newer failure revokes prior green qualification.
- **Non-interactive batch `exec`/`try` only:** no interactive TTY job control. On `SIGINT`/`SIGTERM`, `try` waits for child PGID exit before restoring; `SIGKILL` leaves `pre_snap` intact for manual `metafs restore`.
- **Local single-machine scope:** not a cloud or cross-machine workspace sync engine.
- **Logical allocation & disk floor, not hard OS quotas:** `slot`/port allocation guarantees uniqueness and advisory loopback probing — not kernel port reservation. `min_free_disk_mb` (default `512`) is a pre-flight `statfs` check on `create`/`fork`, not a live disk quota.
- **Verification gaps:** `50k` latency targets are verified on macOS APFS only (Linux `statx` unbenchmarked at `50k`); `btrfs_subvol` and `bcachefs` remain unverified; `linux-reflink-smoke` runs in CI (`ci.yml` and `release.yml`).
- **Host `git gc --prune=now`:** preserves all commits reachable from `refs/metafs/nodes/*` and `refs/metafs/pins/*`; unpinned deleted-workspace history becomes prunable after `rm`.
- **Tools ignoring `.git/info/exclude`:** `vitest`/`jest`, broad `tsconfig.json`, `docker build .` without `.dockerignore`, and Linux IDE `inotify` watchers should explicitly exclude `.metafs/`.
- **Full CLI MCP server:** beyond the 3 eager (+ 3 app-only) Antigravity plugin tools, a full standalone MCP server covering the CLI remains future work.

### Further Reading

- [docs/AGENT_INSTALL.md](docs/AGENT_INSTALL.md) — Concise agent-facing machine-level installation runbook (`https://metafs.metask.ai/INSTALL.md`)
- [docs/RFC_LOCAL_STORAGE_AND_SLOTS.md](docs/RFC_LOCAL_STORAGE_AND_SLOTS.md) — Project-local `<repo>/.metafs/`, pure host resource ledger, two-layer `.git` barrier, and flexible `slots`
- [docs/RFC_V2_DOMAIN_MODEL.md](docs/RFC_V2_DOMAIN_MODEL.md) — 5-object domain model, lock ordering, `ro-gitdir`, and storage/migration internals
- [docs/JSON_SCHEMA_V2.md](docs/JSON_SCHEMA_V2.md) — `JSON_SCHEMA_V2` envelopes, `effects`, exit codes, and CLI reference
- [plugins/metafs/README.md](plugins/metafs/README.md) — Antigravity plugin, `metafs_studio` MCP App UI, path-remapping guardrail, and hooks
- [skills/metafs/SKILL.md](skills/metafs/SKILL.md) — 4D AI agent runtime contract and Active Markov Control Laws
- [specs/tla/COVERAGE_MATRIX.md](specs/tla/COVERAGE_MATRIX.md) — `3/3` consolidated TLA+ verification matrix, Layer 3 delta trace validation, and Layer 1/2 RV traceability
- [DESIGN.md](DESIGN.md) · [CHANGELOG.md](CHANGELOG.md) · [CONTRIBUTING.md](CONTRIBUTING.md) · [SECURITY.md](SECURITY.md) · [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) · [LICENSE](LICENSE)
- [docs/JSON_SCHEMA_V1.md](docs/JSON_SCHEMA_V1.md) — *Historical / archived `v0.3.0` (`schema_version = 1`) reference*
