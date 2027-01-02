---
name: metafs-swarm
description: Coordinator runbook replacing git worktree, EnterWorktree, Agent(isolation:"worktree"), and swarm(workspace:"share"|"branch") with MetaFS's four orthogonal dimensions on CoW — Isolation (Workspace & Snapshot DAG + clean branch export), Cache (WarmDir + sys warm), Resource (Slot & Lease, HostEnvelope, --lock), and Trajectory (Markov Step ledger & closed-loop control).
---

# MetaFS Swarm Orchestration (`CLI v2`)

Coordinate parallel coding agents via MetaFS instead of `git worktree` (see `metafs-workspace`, `metafs help config`, and `metafs help <cmd>` for full schema and flags; CoW is the underlying storage substrate).

## Four Orthogonal Dimensions

- **Isolation (`Workspace` & Snapshot DAG)**: project-local `<repo>/.metafs/` (`mv <repo>` safe), two-layer `.git` barrier + `0444 ro-gitdir` one-way read-only view, zero `.git/worktrees/` or host branch pollution, strictly isolated inward (`create`/`fork`/`snap`/`restore`/`diff`/`rm`/`pin` + `exclude_dirs`), merging back to host ONLY via `export` (stacked-fork auto-promotion & 3-way `--onto head` non-revert merge).
- **Cache (`WarmDir`)**: outside Git version truth under `.metafs/warm/dirs/<slug>/`, flowing outward across branches via CoW (`warm_dirs` + `sys warm` + detached background exit-`0` pooled `exec` harvest) and lossily LRU-evictable (`build.warm_max_mb`).
- **Resource (`Slot & Lease` + `HostEnvelope`)**: per-workspace `slots`/ports (`METAFS_SLOT_*`), container `domain_id`- & cgroup v2/OS `HostEnvelope`-throttled pooled build `Lease` (auto-bursting to RAM-safe `global_max_jobs` when uncontended while reserving `default_cap` for arriving peers), and dynamic `--lock <name>[:count]` (`resources`), atomically admitted at `exec` commit time or returning a fresh `SLOT_TIMEOUT` Rejection Receipt.
- **Trajectory (`Step`)**: Markov state-transition edge (`before_digest -> act -> after_digest` + `verify_key` + `cost`), folding ~2ms zero-object-write `FastStateDigest`, local `.gitignore`d `seeds_digest` (excluding `warm_dirs`/`exclude_dirs`), cache seed provenance, and resource telemetry (`wait_ms`, `run_ms`, `cpu_ms`, `max_proc_rss_mb`) onto causal edges (`status` / `log` / `sys doctor`).

## Active Markov Control Laws (Coordinator & Workers)

1. **Skip redundant verification**: Check `status --json` (`here.verified_commands`, or birth `trajectory` in `worker_brief`, scoped to `here.state_digest` + `here.seeds_digest` + `(git_shim, exact argv)`; `seeds_digest: null` fails closed). Skip ONLY an exact command listed in `here.verified_commands` while workspace files, local seeds, `--git-shim`, and external OS env/`PATH` toolchain (not fingerprinted by MetaFS) stay unchanged; historical `here.observed`/`log` rows alone never authorize skipping, and any newer failure revokes prior green qualification.
2. **Never blind-retry unchanged state (`ZERO_PROGRESS_RETRY`)**: If `here.failed_at_digest` / `status.warnings` shows a command already failed deterministically at the current `state_digest`, mutate files/seeds/flags or inspect `metafs log <ws> --json` before retrying.
3. **Size `--jobs` from `here.cost_priors` & `leases.envelope`**: When `here.cost_priors` shows high peak RSS (`max_proc_rss_mb > 900`), pass `--jobs <= recommended_max_jobs`.

## Isolation Modes (Guardrails, Not an OS Sandbox)

Use a container/VM for untrusted code; always verify `metafs_overview` (`host_dirty_count`) before landing:

1. **Path-Remapping Guardrail (Recommended) — `invoke_subagent(TypeName: "self", Workspace: "inherit")`**: `metafs_prepare_worker(..., mode: "subagent")` puts `[metafs-jail v1 ...]` on line 1 of `worker_brief`, activating `PreToolUse` only inside that subagent. Auto-remaps host paths to `work_path`, allows own `runtime/<node_id>/`, blocks host `.git`/`.metafs/**` internals/`~/.metafs/{state,resources}.db*`, blocks nested spawns and destructive `metafs` subcommands (`create`/`rm`), and wraps shell commands in `metafs exec`.
2. **Scoped Env + Read-Only Git Shim — External CLI (`agy` / `claude` / `codex`)**: `metafs exec <ws> --no-slot --git-shim=readonly -- agy|claude -p "<task>"` sets `cwd = work_path`, scrubbed `GIT_*`, `METAFS_*`, and detached `0444 ro-gitdir`.
3. **Cooperative `/swarm` — `swarm(action: "add", workspace: "inherit")`**: `metafs_prepare_worker(..., mode: "swarm")`. `/swarm` workers do **not** run `PreToolUse` hooks or mount plugin MCP/`rules/`; isolation is brief-guided + `metafs exec`.

## Coordinator Loop

### Step 0: Check State & Configure Cache/Resources
- Verify `git` and >=1 commit; call `metafs_overview` (or `metafs ls --json`); run `metafs sys init --json` if uninitialized; run `metafs sys doctor --repair --json` if `ops` has `needs_doctor`.
- On compiled/monorepo repos without config, write gitignored `.metafs/config.json` (arrays `exclude_dirs`/`warm_dirs` **replace** `.metafs.json`; `warm_dirs` are auto-excluded, do not duplicate in `exclude_dirs`):
  - `exclude_dirs`: disposable outputs (`["zig-out", "dist", ".pytest_cache"]`) — do **not** put `.zig-cache` here on C/SQLite-heavy Zig repos.
  - `warm_dirs`: CoW-reusable build caches (`exclude` relative to `path`), e.g. Cargo `[{"path": "target", "exclude": ["debug/incremental", "tmp"]}]` or Zig `[{"path": ".zig-cache", "exclude": ["tmp"], "max_mb": 1024}]` (reuses `.zig-cache/o` C/object subtrees across workspace paths while root Zig steps re-link).
  - `resources`: scarce locks (e.g. `{"db": 1, "gpu": 2}`).
- Run `metafs sys warm --from host --json -- <build-cmd>` before fan-out (uses read-only `git` shim); otherwise wave 1 starts cold (`miss`) even if host has the dir unless `--copy-build-cache` is passed.

### Step 1: Provision Workers (NEVER `workspace: "share"` / `"branch"`)
- For each writer, call `metafs_prepare_worker` (`name`, `from: "host"|<ws>|<ws>@<sel>`, `mode: "subagent"|"swarm"`, `owner_scope`, `done_criteria`, `git_shim: "readonly"|"off"`).
- Inspect `warm_cache` (`hit` confirms CoW seeding only, not compiler cache reuse) and `trajectory` (`state_digest`, `seeds_digest`, `verified_commands`, & heavy `cost_priors` are auto-injected into `worker_brief`).
- Read-only investigators reuse `Workspace: "inherit"` without a new workspace.

### Step 2: Fan Out (`Workspace: "inherit"`)
- **Recommended**: `invoke_subagent(TypeName: "self", Workspace: "inherit", Role: "<role>", Prompt: <worker_brief>)` (keep line 1 `[metafs-jail v1 ...]` intact). Wait for completion notifications; do not poll.
- **Secondary (`/swarm`)**: `swarm(action: "add", name: "<name>", workspace: "inherit", brief: <worker_brief>)` (`mode: "swarm"`).

### Step 3: Verify, Land, Clean Up
1. Call `metafs_overview` (`host_dirty_count == 0`) and inspect `metafs status <name> --json` / `metafs log <name> --json` (`here.verified`, `zero_progress_retry`).
2. `metafs diff <name>@base..<name> --stat --json` -> `metafs export <name> --branch metafs/<name> -m "<msg>" --json` (stacked-fork auto-promotes onto exported parent; `--onto head` 3-way merges onto diverged `HEAD` or returns `EXPORT_MERGE_CONFLICT` with conflicting paths) -> `git merge --ff-only` / `git cherry-pick` -> `metafs rm <name> --json && git branch -D metafs/<name>`.
3. **Never leave idle built workspaces resident awaiting delayed review**: export/pin and `metafs rm <name> --json` (re-materializes in `<50ms` via `metafs create <name> --from <branch|pin:...>` with CoW warm seeding), or if allocated ports/seeds must stay bound, dehydrate build directories in-place via `metafs snap <name> -m "<msg>" --json && metafs restore <name> <name>@cursor --clean-build --json`.

## External CLI Agents

```sh
metafs create feat-a --from host --json
metafs exec feat-a --no-slot --git-shim=readonly -- claude -p "<task>"
```

Always pass `--no-slot` on the outer session so inner builds can pool without `NESTED_POOLED_EXEC`.
