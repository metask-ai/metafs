---
name: metafs-swarm
description: Coordinator runbook for replacing git worktree, EnterWorktree, Agent(isolation:"worktree"), and swarm(workspace:"share"|"branch") with MetaFS's three primitives — Isolation (sub-second CoW workspaces under <repo>/.metafs/ and clean branch export), Resource (lifecycle-bound slots/ports, pooled build leases, and dynamic --lock mutexes), and Cache (declarative warm_dirs and sys warm CoW caching) across Antigravity, Claude Code, and Codex.
---

# MetaFS Parallel-Agent & Swarm Orchestration (`CLI v2`)

Use this runbook whenever you coordinate parallel coding agents or isolated risky experiments in a repository backed by MetaFS.

## Why MetaFS Replaces `git worktree` (Three Primitives)
- **1. Isolation (`<repo>/.metafs/`)**: zero writes outside the repo for code copies (`nodes/`), `state.db`, `runtime/`, `ephemeral/`, `warm/`, or `shims/`; `mv <repo>` works with zero migration; two-layer Git barrier shields `.metafs/` from `git clean -fdx` and blocks raw `git` inside `work/` with exit `128`; zero `.git/worktrees/` or host branch pollution with O(1) `snap`, `restore`, `diff`, `export`, and `rm`.
- **2. Resource (`slots`/`bindings`, `Lease`, & `--lock`)**: each workspace gets its own `slot`, `namespace`, safe non-ephemeral TCP ports (`20000–29999` by default via host-global `~/.metafs/resources.db` with zero project metadata), `dirs`, and lifecycle-bound free KV variables (`slots` / `METAFS_SLOT_*`) wiped on `rm`. `metafs exec <ws> -- <cmd>` throttles parallel heavy builds automatically (`Lease`) instead of OOM-thrashing the host. Shared scarce resources use `metafs exec --lock <name>[:count]` (configured via `"resources": {"<name>": <cap>}`, deadlock-free alphabetical acquisition, `METAFS_LOCKS`).
- **3. Cache (`exclude_dirs` & `warm_dirs`)**: separate disposable outputs (`exclude_dirs`) from reusable build caches (`"warm_dirs": [{"path":"<dir>","exclude":[...],"max_mb":N}]`, bounded by `build.warm_max_mb`, default `4096`) in `.metafs.json` or gitignored `.metafs/config.json`. Snapshots live outside `work/` under `.metafs/warm/dirs/<slug>/` — CoW-seeded on `create`, lazy-seeded before pooled `exec`, auto-harvested on clean exit `0`, and explicitly pre-warmed via `metafs sys warm [<ws>|--from host|<ws>] -- <cmd...>`.

## Isolation Modes (Anti-Footgun Guardrails — Not an OS Security Sandbox)

MetaFS is a CoW workspace manager (`git worktree`++), **not** an OS kernel security sandbox. Choose the workflow mode that matches your runner, and always verify `metafs_overview` (`host_dirty_count`) / `git status` before landing changes (use a container or VM if running untrusted code):

1. **Path-Remapping Guardrail (Primary / Recommended) — `invoke_subagent(TypeName: "self", Workspace: "inherit")`**
   - Call `metafs_prepare_worker(..., mode: "subagent")` (default). Line 1 of `worker_brief` carries the `[metafs-jail v1 ...]` wire marker.
   - `PreToolUse` activates only when the subagent's transcript begins with a `SYSTEM` / `SYSTEM_MESSAGE` birth `[Message]` carrying `[metafs-jail v1 ...]` (never affecting the Coordinator).
   - Ergonomic path-remapping & anti-footgun guardrail: auto-remaps host paths to `work_path`, allows read-only access to own `runtime/<node_id>/`, blocks host `.git` and other `<host>/.metafs/**` internals (`state.db*`, `locks/`, `nodes/<other>`, `nodes/.git`, `.metafs/.git`, `warm/`, `ephemeral/`) as well as `~/.metafs/{state,resources}.db*`, blocks nested spawns and destructive `metafs` subcommands, and wraps shell commands in `metafs exec <ws> --git-shim=<readonly|off> -- sh -c '...'`.
   - Honest boundary: harness-layer guardrail against accidental path slips, **not** an OS kernel sandbox (dynamic scripts inside `sh` can still reach host paths in the same UID).
2. **Scoped Process Env + Read-Only Git Shim — External CLI (`agy` / `claude` / `codex`)**
   - `metafs exec <ws> --no-slot --git-shim=readonly -- agy|claude -p "<task>"` launches the agent with `cwd = work_path`, scrubbed `GIT_*`, `METAFS_NODE_ID`, `METAFS_BINDINGS_FILE`, `METAFS_SLOT_*`, and detached read-only `ro-gitdir` (guardrail against accidental `git` mutations, not a kernel sandbox).
3. **Cooperative `/swarm` — `swarm(action: "add", workspace: "inherit")`**
   - Call `metafs_prepare_worker(..., mode: "swarm")`. Antigravity `/swarm` workers do **not** execute plugin `PreToolUse` hooks or mount plugin MCP/`rules/`.
   - File edits are brief-guided and shell commands run through `metafs exec`; always verify `metafs_overview` (`host_dirty_count`) before landing.

## 1. Coordinator Loop (`invoke_subagent`-First)

Keep write commands minimal (`create`, `exec`, `snap`, `export`, `rm`, `restore`); rely on rich read-only observability (`metafs_overview`, `metafs status <ws> --json`, `metafs diff`, `metafs leases --json`, `metafs ops --json`) so agents never guess or run `lsof | xargs kill -9`.

### Step 0: Check State & Configure Cache/Resources
- Ensure `git` is installed and the target directory is a Git repository with at least one commit (run `git init` and make an initial commit first if needed).
- Call `metafs_overview` (or `metafs ls --json`).
- If the repo is not initialized yet, run `metafs sys init --json` once.
- Check `.metafs.json` and gitignored `.metafs/config.json`. On compiled or monorepo projects without config, write gitignored `.metafs/config.json` (do not dirty tracked `.metafs.json` for machine-local tuning) declaring:
  - `exclude_dirs` for disposable outputs (e.g. `["zig-out", "dist", ".pytest_cache"]`)
  - `warm_dirs` for reusable build caches with volatile subdirs excluded (e.g. `[{"path": "target", "exclude": ["debug/incremental", "tmp"], "max_mb": 2048}]` or `[{"path": ".zig-cache", "exclude": ["tmp"], "max_mb": 2048}]`)
  - `build.warm_max_mb` (default `4096`) and scarce `resources` (e.g. `{"db": 1, "gpu": 2}`)
- Optionally run `metafs sys warm --from host --json -- <build-cmd>` before fanning out workers so wave 1 starts warm (otherwise pooled `exec` auto-harvests after the first clean exit `0`).
- If `ops` shows any `needs_doctor` item, run `metafs sys doctor --repair --json` before spawning workers.

### Step 1: Provision Worker Workspaces (NEVER `workspace: "share"` / `"branch"`)
- For each author worker that will edit or build, call `metafs_prepare_worker`:
  - `name`: concise unique workspace name (e.g. `parser-fix`)
  - `from`: `"host"` (or `<ws>` / `<ws>@<sel>` to branch from another workspace)
  - `mode`: `"subagent"` (default for `invoke_subagent`) or `"swarm"` (for `/swarm` board handoff)
  - `owner_scope`: exact file/module ownership
  - `done_criteria`: exact verification commands & acceptance criteria
  - `git_shim`: `"readonly"` (default; supports read-only `git` in build tools while failing closed with exit `126` on mutating `git`) or `"off"`
- `metafs_prepare_worker` runs `metafs create` and returns `work_path`, `bindings`, `warm_cache`, `recommended_subagent_call`, `recommended_swarm_call`, and the guardrail-marked `worker_brief`. Inspect `warm_cache` (`hit`/`miss`/`skipped`/`error`) to confirm CoW cache seeding actually landed.
- Read-only investigators and verifiers do **not** need a new workspace — spawn them with `Workspace: "inherit"` pointed at the host or target worker's `work_path`.

### Step 2: Fan Out Workers with `Workspace: "inherit"`
- **Recommended (`invoke_subagent`)**: launch parallel workers with `invoke_subagent(TypeName: "self", Workspace: "inherit", Role: "<role>", Prompt: <worker_brief>)` (keep line 1 `[metafs-jail v1 ...]` untouched so `PreToolUse` activates). Wait for automatic completion notifications; do not poll.
- **Secondary (`/swarm`)**: call `swarm(action: "add", name: "<name>", workspace: "inherit", brief: <worker_brief>)` with `mode: "swarm"`.
- Because `workspace` is `"inherit"`, Antigravity creates **zero `git worktree`s**.
- Each worker follows skill `metafs-workspace` inside `<work_path>` (never touches host files or `.git`, uses direct `work_path` file/search tools or `metafs exec --no-slot --git-shim=readonly` for lightweight read-only `rg`/`ls`/`git log` commands, reserves pooled `metafs exec` for compiled builds and heavy test suites, and finishes with `metafs snap`).

### Step 3: Verify, Land, and Clean Up
1. Call `metafs_overview` — check `host_dirty_count` to confirm no worker touched the host working tree.
2. Diff (`metafs diff <name>@base..<name> --stat --json`), export (`metafs export <name> --branch metafs/<name> -m "<msg>" --json`), integrate onto your branch (`git cherry-pick` / `git merge`), then remove (`metafs rm <name> --json` + `git branch -D metafs/<name>`). See `metafs-workspace` for snapshot/`--onto`/pin rules.

## 2. External Headless CLI Agents (`claude` / `codex` / `agy`)

When launching an external CLI agent subprocess, run it **inside** `metafs exec --no-slot` to set `cwd = work_path`, `METAFS_NODE_ID`, `METAFS_BINDINGS_FILE`, `METAFS_SLOT_*`, and the read-only `ro-gitdir` guardrail:

```bash
metafs create feat-a --from host --json
metafs exec feat-a --no-slot --git-shim=readonly -- claude -p "<task>"
# or: metafs exec feat-a --no-slot --git-shim=readonly -- agy -p "<task>"
```

- Always pass `--no-slot` on the outer agent session so inner leaf builds/tests can acquire pooled `Lease` slots without triggering `NESTED_POOLED_EXEC`.
