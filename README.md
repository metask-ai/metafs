# MetaFS

**Run 5–10 parallel AI coding agents in one Git repo without `git worktree` disk bloat, cold compiler rebuilds, port clashes, or dirtying your host branch — sub-second native Copy-on-Write directories, zero FUSE.**

[简体中文](README.zh-CN.md) · `v2.1.1` (`CLI v2` / `JSON_SCHEMA_V2`) · macOS APFS & Linux `btrfs`/`xfs` (`ext4`/Docker preview) · [MIT License](LICENSE)

### 30-Second Start

**For Your Coding Agent** — paste into **Antigravity**, **Claude Code**, **Codex**, or **Cursor** from any directory (machine-level install, touches zero repos):

```text
Install MetaFS by following https://metafs.metask.ai/INSTALL.md
```

Start a fresh session (or reload plugins) so the installed plugin/skill activates; it will guide the agent to run `metafs sys init` when you need parallel workspaces in a Git repo.

**For Your Terminal** — Cloudflare R2 CDN, mandatory SHA-256 verification, zero `sudo`/`jq`/Zig:

```sh
# 1. Machine-level install (run once from any directory)
curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --auto

# 2. Per-repo workflow (inside any Git repository)
cd /path/to/your-git-repo
metafs sys init && metafs create agent-1
metafs exec agent-1 --git-shim=readonly -- <your-build-or-test-cmd>
metafs export agent-1 --branch metafs/agent-1 -m "feat: winner" && metafs rm agent-1
```

Need CLI-only or specific harnesses? Omit `--auto` (installs `~/.local/bin/metafs` only) or pass `--with-skill`, `--with-antigravity`, `--with-claude`, `--with-codex` (GitHub Releases mirror: `METAFS_BASE_URL=https://github.com/metask-ai/metafs/releases`).

---

## Why MetaFS Instead of `git worktree`?

Running 5–10 concurrent coding agents on a compiled codebase breaks `git worktree`, `cp -R`, and FUSE virtual filesystems at once. Here is what changes in measured benchmarks ([`RESULTS_V1_0_0.md`](bench/RESULTS_V1_0_0.md), [`RESULTS_COW_CACHE.md`](bench/RESULTS_COW_CACHE.md), [`RESULTS_M3_LINUX.md`](bench/RESULTS_M3_LINUX.md), [`RESULTS_M3_SCALE.md`](bench/RESULTS_M3_SCALE.md)):

| Bottleneck (5–10 Parallel Agents) | Without MetaFS (`git worktree` / `cp -R` / FUSE) | With MetaFS `v2.1.1` |
| --- | --- | --- |
| **Workspace creation** (`~1.6 GiB` repo × 8 agents; `10k`-file repo) | `cp -R` takes **`300 s`** & **`13.8 GiB`** disk (`cp -cR`: `130 s`); `git worktree` rewrites every file; FUSE taxes every compiler syscall | **`6.1 s` total** & **`250 MiB`** APFS delta (**`49×` faster**, **`55×` less disk**); `10k`-file create in **`398 ms`** median (`111 ms` Linux `xfs`, `286 ms` `btrfs`), real native directories |
| **Compiler caches** (`.zig-cache`, `target/`) | Every new worktree rebuilds cold from scratch; sharing one directory deadlocks `.cargo-lock` or corrupts incremental manifests | **Shared `warm_dirs` CoW cache across branches** (**`3.9×` faster** Zig Debug rebuilds; **`100%` fresh** Rust `target/` crate reuse with `debug/incremental` excluded) — isolated per workspace |
| **Parallel compiler OOM & port clashes** | Unbounded parallel compilers spike **`6.9 GiB` RSS** and collide on port `3000` or shared test databases | **Container- & OS-aware build leases** (**`4.4 GiB` peak RSS, `-36%`**) + isolated per-workspace ports (`20000+`) & named `--lock` mutexes |
| **Host repo safety & blind agent retries** | Dirty `HEAD`, stray `.git/worktrees` metadata, and agents re-running passed test suites or looping on unchanged broken code | **Host working tree & `HEAD` stay 100% clean** until `metafs export`; `metafs status` reports already-passed commands (`verified_commands`) and flags `ZERO_PROGRESS_RETRY` |

---

## Four Simple Concepts

MetaFS keeps your familiar Git workflow and organizes parallel work around four plain building blocks on top of native OS Copy-on-Write (`clonefile` on macOS APFS, `FICLONE` on Linux `btrfs`/`xfs`):

- **`Workspace` (Isolation)** — An instant CoW working directory inside `<repo>/.metafs/` with no `.git` folder inside to corrupt. Snapshot (`snap` saves tracked and non-ignored untracked files), roll back (`restore` without stale-mtime binary bugs), diff (`diff`), fork (`fork`), pin (`pin`), and delete (`rm` in O(1)) freely; your host branch only receives a commit when you run `metafs export`.
- **`WarmDir` (Shared Build Cache)** — Reusable compiler cache directories (`target`, `.zig-cache`) kept outside Git history, CoW-seeded into new workspaces and harvested automatically after clean pooled builds (`exit 0`) or `metafs sys warm`, bounded by a whole-bucket LRU budget (`build.warm_max_mb`).
- **`Slot & Lease` (CPU, RAM & Port Guard)** — Automatic build-concurrency pooling sized to live host or Linux cgroup v2 CPU/RAM limits (exporting `METAFS_BUILD_JOBS`, `CARGO_BUILD_JOBS`, `CMAKE_BUILD_PARALLEL_LEVEL`, and `MAKEFLAGS`), unique per-workspace ports/env bindings (`METAFS_SLOT_*`, ports `20000–29999`), and `--lock <name>[:count]` mutexes for scarce GPUs or test DBs.
- **`Step` (Execution History & Smart Test Skip)** — Every create, snapshot, build, test, and export is recorded in `metafs log` and `metafs status`, so agents can skip redundant test runs when workspace files and local seeds have not changed (`verified_commands`), stop zero-progress retry loops (`ZERO_PROGRESS_RETRY`), and right-size `--jobs` from observed peak memory (`cost_priors`).

---

## Daily 5-Command Workflow & Config Recipes

```sh
# 1. Initialize MetaFS once in your Git repo (and optionally pre-warm declared build caches)
metafs sys init
metafs sys warm --from host -- cargo test --no-run

# 2. Spawn isolated CoW workspaces for parallel agents or experiments
metafs create fix-a && metafs create fix-b

# 3. Run builds/tests with pooled CPU/RAM leases, optional resource locks, and read-only git
metafs exec fix-a --git-shim=readonly --lock db -- cargo test

# 4. Inspect verified status & execution history, checkpoint milestones, or auto-rollback risky runs
metafs status fix-a --json && metafs log fix-a --limit 10
metafs snap fix-a -m "tests green" && metafs diff fix-a@base..fix-a --stat
metafs try fix-a -m "risky refactor" --git-shim=readonly -- cargo test   # auto-restores if non-zero
metafs create fix-a2 --from fix-a@ckpt-1                                 # branch off any snapshot

# 5. Export the winner as a clean commit on a standard Git branch (3-way --onto head safe) and delete in O(1)
metafs export fix-a --branch metafs/fix-a -m "fix: approach A"
git merge --ff-only metafs/fix-a && metafs rm fix-a && metafs rm fix-b --discard-unexported
```

Upgrade anytime with `metafs update` (`--check`, `--version <ver>`), uninstall cleanly with `curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --uninstall`, or build from source with Zig `0.16.0` (`zig build -Doptimize=ReleaseSafe`).

### Copy-Paste `.metafs/config.json` Recipes

Put machine-local tuning in gitignored `.metafs/config.json` (or team defaults in committed `.metafs.json`; object sections deep-merge, while `exclude_dirs` and `warm_dirs` arrays replace wholesale).

> **Cache budget rule:** Cap cache disk usage with whole-bucket `"build": { "warm_max_mb": 4096 }` (default `4096`) rather than per-dir `max_mb` on manifest-coupled compiler caches (`target`, `.zig-cache`). Whole-bucket eviction removes old cache buckets intact instead of pruning individual object files out from under compiler manifests. (`warm_dirs` are auto-excluded from clone/diff/snap; `exclude` patterns inside `warm_dirs` are relative to `path`.)

```json
{
  "version": 2,
  "git_shim": "readonly",
  "exclude_dirs": ["dist", "zig-out"],
  "warm_dirs": [
    { "path": "target", "exclude": ["debug/incremental", "tmp"] }
  ],
  "build": { "warm_max_mb": 4096 },
  "resources": { "db": 1, "gpu": 2 },
  "slots": {
    "api_port": { "kind": "port" },
    "api_url": { "kind": "template", "value": "http://127.0.0.1:${slots.api_port}" }
  }
}
```

| Stack | Copy-Paste `exclude_dirs` / `warm_dirs` Recipe | Notes |
| --- | --- | --- |
| **Rust (Cargo)** | `"warm_dirs": [{ "path": "target", "exclude": ["debug/incremental", "tmp"] }]` | Pre-warm via `metafs sys warm -- cargo build`; `100%` crate reuse across workspace paths |
| **Zig** | `"exclude_dirs": ["zig-out"], "warm_dirs": [{ "path": ".zig-cache", "exclude": ["tmp"] }]` | Reuses `.zig-cache/o` C/static object subtrees (`~1.4–3.9×` faster); root binary re-links |
| **C / C++ (CMake / Ninja)** | `"exclude_dirs": ["build", "cmake-build-*"]` | Preserves in-worktree directory layout so `ccache` / `sccache` direct hits work at full speed |
| **Node / Python / Go** | `"exclude_dirs": ["dist", ".next", ".pytest_cache", "bin"]` | Pair with `"slots"` (`METAFS_SLOT_*`) and `"resources"` (`--lock db`) to isolate parallel e2e runs |

---

## Agent Harness Integration

Prefer a **native Plugin** (deterministic hooks + MCP tools) whenever your harness supports it; standalone Skills rely on probabilistic LLM triggering unless pinned in your prompt or repo `AGENTS.md` / `CLAUDE.md`.

| Harness / Mode | Install (`install.sh --auto` auto-detects) | What You Get | Operational Note |
| --- | --- | --- | --- |
| **Antigravity Plugin** ([`plugins/metafs/`](plugins/metafs/README.md)) | `install.sh --auto` (or `--with-antigravity`) | `SessionStart` + `PreToolUse` path-remapping & anti-worktree guardrail + MCP (`metafs_overview`, `metafs_prepare_worker`, `metafs_studio` UI) + Skills | `/swarm` workers do not execute plugin `PreToolUse` hooks; verify `metafs_overview` before landing |
| **Claude Code Plugin** (`.claude-plugin/`) | `install.sh --auto` (or `/plugin install metafs --marketplace metask-ai/metafs`) | `SessionStart` + `PreToolUse` (blocks `EnterWorktree`, `Agent(isolation:"worktree")`, `git worktree add`, and workspace `git init`) + MCP + Skills | Anti-footgun guardrail for collaborating agents, not an OS kernel sandbox |
| **Codex Plugin** (`.codex-plugin/`) | `install.sh --auto` (+ optional `install.sh --init-codex-hooks <repo>`) | Native MCP (`metafs_overview`, `metafs_prepare_worker`, `metafs_studio`) + Skills + opt-in project-local `.codex/hooks.json` | Enable `--init-codex-hooks <repo>` and trust via `/hooks` while Codex CLI `plugin_hooks` is disabled |
| **Standalone Skill & Headless CLIs** ([`skills/metafs/SKILL.md`](skills/metafs/SKILL.md)) | `install.sh --with-skill` · wrap CLI with `metafs exec <ws> --no-slot --git-shim=readonly -- <agent>` | Works with Cursor, Aider, OpenCode, and headless `claude` / `codex` / `agy` sessions | Pass `--no-slot` on the outer agent session so inner compiler runs can acquire pooled build leases |

```sh
# Launch any headless coding agent inside an isolated workspace (outer --no-slot, read-only git, isolated ports)
metafs create worker-1 && metafs env worker-1 --format sh
metafs exec worker-1 --no-slot --git-shim=readonly -- claude -p "Fix parser bug and run tests"
```

---

## Platform Matrix & Honest Boundaries

| Platform / Filesystem | Status | CoW Backend | Notes |
| --- | --- | --- | --- |
| **macOS `aarch64` / APFS** | **Production-ready** | `clonefile` | Prebuilt SHA-256-verified binary; sub-second O(1) directory clones |
| **Linux `x86_64` & `aarch64` / `btrfs`, `xfs (reflink=1)`** | **Production-ready** | `ficlone` | Static `musl` binaries; on `ext4` hosts, `metafs sys pool init` provisions a loopback `btrfs`/`xfs` CoW pool |
| **Linux `ext4` / Docker `overlay`** | **Preview-only** | `copy_fallback` | Full functional parity in CI/Docker containers, without block-level CoW cloning |

**Honest Boundaries:**
- **Ergonomic guardrail, not an OS security sandbox:** `PreToolUse` hooks and `--git-shim=readonly` prevent accidental host edits, branch pollution, and `git worktree` sprawl among trusted agents — run untrusted or adversarial code inside a container or VM.
- **Scoped `verified_commands`, not hermetic Bazel hashing:** Smart test-skip qualification covers repo files, local `.gitignore`d seed files (excluding `warm_dirs`/`exclude_dirs`), and `(git_shim, exact argv)` — it does **not** fingerprint external OS environment variables, `PATH` toolchains, or network services, and any newer failure revokes prior green qualification.
- **Non-interactive batch `exec` / `try` only:** Built for batch builds, test suites, and headless agent commands rather than interactive TTY job control (`SIGINT`/`SIGTERM` cleanly drains and rolls back `try`; `SIGKILL` leaves `pre_snap` ready for `metafs restore`).
- **Local single-machine scope:** Coordinates workspaces, ports (`20000–29999`), and container/OS CPU & RAM leases on a single host — not a distributed or cloud workspace sync service.
- **Native CoW vs copy fallback:** Sub-second workspace creation requires macOS APFS or Linux `btrfs` / `xfs (reflink=1)`; `ext4` and Docker `overlay` fall back to byte copying unless backed by `metafs sys pool init`.

---

## Documentation

### User & Agent Guides
- [`docs/AGENT_INSTALL.md`](docs/AGENT_INSTALL.md) — Machine-level installation & verification runbook (`https://metafs.metask.ai/INSTALL.md`)
- [`plugins/metafs/README.md`](plugins/metafs/README.md) — Unified Antigravity, Claude Code & Codex plugin, MCP tools, Studio UI, and guardrails
- [`skills/metafs/SKILL.md`](skills/metafs/SKILL.md) — 4D AI agent runtime contract and Active Markov Control rules
- [`docs/JSON_SCHEMA_V2.md`](docs/JSON_SCHEMA_V2.md) — Frozen `JSON_SCHEMA_V2` envelopes, exit codes, and all 28 CLI v2 command schemas
- [`CHANGELOG.md`](CHANGELOG.md) · [`SECURITY.md`](SECURITY.md) · [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) · [`LICENSE`](LICENSE)

### Internal Architecture & Contributor Discipline
- [`docs/internal/ARCHITECTURE.md`](docs/internal/ARCHITECTURE.md) — Symmetrical 4D domain model, two-plane storage invariants, module DAG, and 3-layer verification
- [`docs/internal/ENGINEERING_DISCIPLINE.md`](docs/internal/ENGINEERING_DISCIPLINE.md) — Anti-bloat orthogonality redlines, black-box oracle rules, and Zig `0.16.0` filesystem safety idioms
- [`CONTRIBUTING.md`](CONTRIBUTING.md) — Contributor workflow, verification gates, and dogfood conventions
- [`specs/tla/COVERAGE_MATRIX.md`](specs/tla/COVERAGE_MATRIX.md) — TLA+ formal specification suite, SQLite delta trace replay, and runtime verification matrix
