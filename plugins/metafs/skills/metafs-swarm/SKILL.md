---
name: metafs-swarm
description: Coordinator runbook for replacing git worktree / swarm(workspace:"share") with sub-second MetaFS CoW workspaces, dynamic port/dir bindings, pooled build leases, and clean branch export in Antigravity /swarm and parallel CLI agent workflows.
---

# MetaFS Swarm & Parallel-Agent Orchestration (`CLI v2`)

Use this runbook whenever you coordinate parallel coding agents, Antigravity `/swarm` workers, or isolated risky experiments in a repository backed by MetaFS.

## Why MetaFS Replaces `git worktree`
- **Sub-second CoW with seeds & warm build cache**: avoids cold `target/` / `node_modules/` / `.zig-cache/` rebuilds across every worker.
- **Deterministic runtime isolation (`Binding`)**: each workspace gets its own `slot`, `namespace` (`ws_<slot>`), `port_base..+stride-1`, `dirs`, and `runtime/` paths — no `:3000` / `:5432` collisions.
- **Global build concurrency control (`Lease`)**: `metafs exec <ws> -- <cmd>` throttles parallel heavy builds automatically instead of OOM-thrashing the host.
- **Zero `.git/worktrees/` or host branch pollution**: O(1) `snap`, `restore`, `try`, `diff`, `export`, and `rm`.

## Isolation Modes (Honest Enforcement Matrix)

Choose the isolation mode that matches your runner and threat model:

1. **Hard Path-Jail — `invoke_subagent(TypeName: "self", Workspace: "inherit")` (Recommended)**
   - `metafs_prepare_worker` puts a `[metafs-jail v1 ...]` marker on line 1 of `worker_brief` and returns `recommended_subagent_call`.
   - `PreToolUse` activates only when the conversation transcript's first lines contain a `SYSTEM` / `SYSTEM_MESSAGE` with `[Message] ... sender=... content=[metafs-jail v1 ...]` (never jailing the Coordinator, even if the marker appears in `MODEL` or `GENERIC` output).
   - Harness-enforced even for `flash` models: remaps host paths to `work_path` on built-in file tools and `mcp_agy-fast`, blocks direct host `.git` access, blocks nested `workspace: "share"|"branch"`, blocks cross-workspace or destructive `metafs` subcommands, and wraps `run_command` in `metafs exec <ws> --git-shim=<readonly|off> -- sh -c '...'`.
2. **Hard OS Isolation — External CLI (`agy` / `claude` / `codex`)**
   - `metafs exec <ws> --no-slot --git-shim=readonly -- agy|claude -p "<task>"` enforces OS-level `cwd = work_path`, `METAFS_NODE_ID`, `METAFS_BINDINGS_FILE`, and read-only `ro-gitdir`.
3. **Cooperative `/swarm` — `swarm(action: "add", workspace: "inherit")`**
   - Antigravity `/swarm` workers do **not** execute plugin `PreToolUse` hooks or mount plugin MCP/`rules/`.
   - The **shell layer** stays hard-isolated via `metafs exec`; the **file layer** is brief-enforced and must be post-checked with `metafs_overview` (`host_dirty_count`) before landing.

## 1. Coordinator Loop (`invoke_subagent` / Antigravity `/swarm`)

The **Coordinator** provisions workspaces and passes the self-contained, jail-marked `worker_brief` returned by `metafs_prepare_worker`.

### Step 0: Check State
- Call `metafs_overview` (or `metafs ls --json`).
- If the repo is not initialized yet, run `metafs sys init --json` once.
- If `ops` shows any `needs_doctor` item, run `metafs sys doctor --repair --json` before spawning workers.

### Step 1: Provision Worker Workspaces (NEVER `workspace: "share"` / `"branch"`)
- For each author worker that will edit or build, call `metafs_prepare_worker`:
  - `name`: match the worker's roster name (e.g. `parser-fix`)
  - `from`: `"host"` (or `<ws>` / `<ws>@<sel>` to branch from another workspace)
  - `owner_scope`: exact file/module ownership
  - `done_criteria`: exact verification commands & acceptance criteria
  - `git_shim`: `"readonly"` (default; supports `git rev-parse`/`git status` in build tools while failing closed with exit `126` on mutating `git`) or `"off"`
- `metafs_prepare_worker` runs `metafs create` and returns `work_path`, `bindings`, `recommended_subagent_call`, `recommended_swarm_call`, and the jail-marked `worker_brief`.
- Read-only investigators and verifiers do **not** need a new workspace — spawn them with `workspace: "inherit"` pointed at the host or target worker's `work_path`.

### Step 2: Spawn Worker with `workspace: "inherit"`
- **Recommended (Hard Path-Jail)**: invoke `invoke_subagent(TypeName: "self", Workspace: "inherit", Prompt: <worker_brief>)` (keep line 1 `[metafs-jail v1 ...]` untouched so `PreToolUse` activates).
- **Cooperative `/swarm`**: call `swarm(action: "add", name: "<name>", workspace: "inherit", brief: <worker_brief>)`. Remember `/swarm` workers do not execute `PreToolUse` hooks; rely on `metafs exec` for shell isolation and `metafs_overview` for file post-checks.
- Because `workspace` is `"inherit"`, Antigravity creates **zero `git worktree`s**.
- The worker edits files inside `<work_path>`, runs builds/tests through `metafs exec <name> --git-shim=readonly -- <cmd>`, and finishes with `metafs snap <name> -m "<summary>" --json`.

### Step 3: Verify, Land, and Clean Up
1. Call `metafs_overview` — check `host_dirty_count` to confirm no worker accidentally touched the host working tree.
2. Inspect the worker's exact changes:
   ```bash
   metafs diff <name>@base..<name> --stat --json
   metafs diff <name>@base..<name>
   ```
3. Export a clean single commit onto a branch in host `.git` (never touches host working tree / index / `HEAD`):
   ```bash
   metafs export <name> --branch metafs/<name> -m "<commit message>" --json
   ```
   *(If exporting from a forked workspace or overwriting an existing staging branch, pass `--onto head|base` or `--overwrite-ref` explicitly.)*
4. Integrate onto your active branch (e.g. `git cherry-pick metafs/<name>` or `git merge --ff-only metafs/<name>`), then clean up:
   ```bash
   metafs rm <name> --json
   git branch -D metafs/<name>
   ```
   - To retain a snapshot after deleting the workspace, pin it first: `metafs pin <name>@cursor <pin-name>`.
   - To discard unexported experimental work intentionally: `metafs rm <name> --discard-unexported --json`.

## 2. External Headless CLI Agents (`claude` / `codex` / `agy`)

When launching an external CLI agent subprocess instead of an Antigravity swarm worker, run the agent **inside** `metafs exec --no-slot` for true OS-process-level `cwd = work_path`, `METAFS_NODE_ID`, `METAFS_BINDINGS_FILE`, and read-only `ro-gitdir` enforcement:

```bash
metafs create feat-a --from host --json
metafs exec feat-a --no-slot --git-shim=readonly -- claude -p "<task>"
# or: metafs exec feat-a --no-slot --git-shim=readonly -- agy -p "<task>"
```

- Always pass `--no-slot` on the outer agent session so inner leaf builds/tests can acquire pooled `Lease` slots without triggering `NESTED_POOLED_EXEC`.
- Use `metafs try <ws> -m "pre-experiment" -- <cmd>` for single-agent risky commands that should auto-restore on non-zero exit or `SIGINT`/`SIGTERM`.
