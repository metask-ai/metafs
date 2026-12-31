---
name: metafs-swarm
description: Coordinator runbook replacing git worktree, EnterWorktree, Agent(isolation:"worktree"), and swarm(workspace:"share"|"branch") with MetaFS's three primitives — Isolation (<repo>/.metafs/ CoW workspaces + branch export), Resource (slots/ports, pooled leases, --lock mutexes), and Cache (warm_dirs + sys warm).
---

# MetaFS Swarm Orchestration (`CLI v2`)

Coordinate parallel coding agents via MetaFS instead of `git worktree` (see `metafs-workspace`, `metafs help config`, and `metafs help <cmd>` for full schema and flags).

## Why MetaFS (Three Primitives)
- **Isolation**: project-local `<repo>/.metafs/` (`mv <repo>` safe), two-layer `.git` barrier, zero `.git/worktrees/` or host branch pollution, O(1) `snap`/`restore`/`diff`/`export`/`rm`.
- **Resource**: per-workspace `slots`/ports (`METAFS_SLOT_*`), pooled build `Lease` throttling, and dynamic `--lock <name>[:count]` (`resources`).
- **Cache**: disposable `exclude_dirs` vs CoW-reusable `warm_dirs` under `.metafs/warm/dirs/<slug>/`, seeded on `create`/pooled `exec` and pre-warmed via `sys warm`.

## Isolation Modes (Guardrails, Not an OS Sandbox)

Use a container/VM for untrusted code; always verify `metafs_overview` (`host_dirty_count`) before landing:

1. **Path-Remapping Guardrail (Recommended) — `invoke_subagent(TypeName: "self", Workspace: "inherit")`**: `metafs_prepare_worker(..., mode: "subagent")` puts `[metafs-jail v1 ...]` on line 1 of `worker_brief`, activating `PreToolUse` only inside that subagent. Auto-remaps host paths to `work_path`, allows own `runtime/<node_id>/`, blocks host `.git`/`.metafs/**` internals/`~/.metafs/{state,resources}.db*`, blocks nested spawns and destructive `metafs` subcommands (`create`/`rm`), and wraps shell commands in `metafs exec`.
2. **Scoped Env + Read-Only Git Shim — External CLI (`agy` / `claude` / `codex`)**: `metafs exec <ws> --no-slot --git-shim=readonly -- agy|claude -p "<task>"` sets `cwd = work_path`, scrubbed `GIT_*`, `METAFS_*`, and detached `ro-gitdir`.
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
- Check `warm_cache` in the result (`hit` confirms CoW seeding only, not compiler cache reuse).
- Read-only investigators reuse `Workspace: "inherit"` without a new workspace.

### Step 2: Fan Out (`Workspace: "inherit"`)
- **Recommended**: `invoke_subagent(TypeName: "self", Workspace: "inherit", Role: "<role>", Prompt: <worker_brief>)` (keep line 1 `[metafs-jail v1 ...]` intact). Wait for completion notifications; do not poll.
- **Secondary (`/swarm`)**: `swarm(action: "add", name: "<name>", workspace: "inherit", brief: <worker_brief>)` (`mode: "swarm"`).

### Step 3: Verify, Land, Clean Up
1. Call `metafs_overview` — confirm `host_dirty_count == 0`.
2. `metafs diff <name>@base..<name> --stat --json` -> `metafs export <name> --branch metafs/<name> -m "<msg>" --json` -> `git cherry-pick` / `git merge` -> `metafs rm <name> --json && git branch -D metafs/<name>`.

## External CLI Agents

```sh
metafs create feat-a --from host --json
metafs exec feat-a --no-slot --git-shim=readonly -- claude -p "<task>"
```

Always pass `--no-slot` on the outer session so inner builds can pool without `NESTED_POOLED_EXEC`.
