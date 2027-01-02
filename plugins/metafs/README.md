# MetaFS Unified Agent Plugin (`v2.1.3` — Antigravity · Claude Code · Codex)

One shared plugin bundle (`scripts/mcp-server.mjs`, `scripts/metafs-lib.mjs`, `scripts/claude-hook.mjs`, and `skills/`) with native manifests for **Antigravity**, **Claude Code**, and **Codex**. Replaces cold `git worktree` / `EnterWorktree` / `swarm(workspace: "share"|"branch")` checkouts with MetaFS `v2.1.3`'s four-dimensional workspace model:
- **Isolation (`Workspace`)**: Sub-second native CoW directories (`<repo>/.metafs/nodes/<id>/work`) and Snapshot DAG, merging back to the host repo solely via `metafs export`.
- **Cache (`WarmDir`)**: Declarative `warm_dirs` CoW build-cache seeding and clean-build auto-harvest across workspaces.
- **Resource (`Slot & Lease`)**: Container/OS `HostEnvelope`-throttled build leases, unique per-workspace ports/bindings (`METAFS_SLOT_*`), and dynamic `--lock` mutexes.
- **Trajectory (`Step`)**: Active Markov trajectory push — birth `verified_commands` (scoped to `state_digest`, `seeds_digest`, and `git_shim`), workload `cost_priors` (`recommended_max_jobs`), and `ZERO_PROGRESS_RETRY` advisories across `metafs_prepare_worker`, `SessionStart` / `SubagentStart`, and `PreToolUse`.

## Bundle Contents

- **Shared MCP server (`stdio` JSON-RPC):** [`scripts/mcp-server.mjs`](scripts/mcp-server.mjs) exposing 3 model-visible tools (`metafs_overview`, `metafs_prepare_worker`, `metafs_studio`), 3 app-only Studio tools (`app_studio_state`, `app_studio_diff`, `app_studio_action`), and `ui://metafs/studio.html`.
- **Antigravity manifests:** [`plugin.json`](plugin.json), [`mcp_config.json`](mcp_config.json) (all 3 tools `eager: true`), [`hooks.json`](hooks.json) (`scripts/session-start.mjs` + `scripts/pre-tool-use.mjs`), [`rules/AGENTS.md`](rules/AGENTS.md), and pre-built single-file Studio UI [`dist/studio.html`](dist/studio.html).
- **Claude Code manifests:** [`.claude-plugin/plugin.json`](.claude-plugin/plugin.json) (inline `mcpServers` via `${CLAUDE_PLUGIN_ROOT}`), [`hooks/hooks.json`](hooks/hooks.json) (`scripts/claude-hook.mjs` for `SessionStart` + `PreToolUse` blocking `EnterWorktree`, `Agent(isolation:"worktree")`, `Bash` `git worktree add`, and workspace `git init`/`.metafs` writes), and repo-root [`.claude-plugin/marketplace.json`](../../.claude-plugin/marketplace.json).
- **Codex manifests:** [`.codex-plugin/plugin.json`](.codex-plugin/plugin.json), [`.codex-plugin/mcp.json`](.codex-plugin/mcp.json), repo-root [`.agents/plugins/marketplace.json`](../../.agents/plugins/marketplace.json), and opt-in project-local [`templates/codex-hooks.json`](templates/codex-hooks.json) (used while Codex CLI `plugin_hooks` remains `removed`).
- **Shared skills:** `skills/metafs-swarm/SKILL.md` (coordinator runbook) and `skills/metafs-workspace/SKILL.md` (exact copy of `skills/metafs/SKILL.md` with `name: metafs-workspace`).

## Prerequisites

- Node.js (for the stdio MCP server and hook scripts).
- MetaFS binary (`metafs`) resolved from `METAFS_BIN`, `PATH`, `~/.local/bin/metafs`, `$PLUGIN_DATA/bin/metafs`, `/usr/local/bin/metafs`, or `/opt/homebrew/bin/metafs`.
- Zig `0.16.0` only if building from source via `./scripts/install_plugin.sh` (skip with `--skip-build`, or use the Cloudflare R2 prebuilt installer below).

## Install

### Fast Path (Cloudflare R2 Prebuilt — Zero Clone, Zero Zig)

```sh
# Installs ~/.local/bin/metafs + standalone skill + auto-detects Antigravity / Claude Code / Codex
curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --auto
```

### Per-Harness Native Commands

- **Claude Code** (one-step from marketplace, Claude Code `2.1.275+`):
  ```text
  /plugin install metafs --marketplace metask-ai/metafs
  ```
  Or per-session with zero global install: `claude --plugin-dir ~/.local/share/metafs/plugin`
- **Codex**:
  ```sh
  codex plugin marketplace add ~/.local/share/metafs/marketplace
  codex plugin add metafs@metafs
  # Optional: add project-local <repo>/.codex/hooks.json (zero global ~/.codex/hooks.json edit)
  curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --init-codex-hooks .
  ```
- **Antigravity (from source repo)**:
  ```sh
  ./scripts/install_plugin.sh          # builds ReleaseSafe metafs + installs plugin & standalone skill
  ./scripts/install_plugin.sh --skip-build
  ```

Environment overrides: `METAFS_BIN_DIR` (default `~/.local/bin`), `METAFS_PLUGIN_DIR` (default `~/.gemini/config/plugins/metafs`), `METAFS_SKILL_DIR` (default `~/.agents/skills/metafs`), and `METAFS_STUDIO_HTML` (optional runtime override for the Studio HTML path). The installer verifies parity between `skills/metafs/SKILL.md` and `plugins/metafs/skills/metafs-workspace/SKILL.md`, keeps `dist/studio.html`, and omits `studio-ui` and `scripts/test_plugin.mjs` from the installed bundle.

## Rebuilding MetaFS Studio UI

The plugin ships a pre-built single-file [`dist/studio.html`](dist/studio.html), so end users do not need to run a frontend build. When modifying `plugins/metafs/studio-ui/`:

```sh
cd plugins/metafs/studio-ui
npm ci
npm run typecheck
npm run build
```

`build.mjs` bundles and minifies into `plugins/metafs/dist/studio.html` (enforced `< 250 KiB`, zero external `http(s)://` `<script>`/`<link>` references). Commit the rebuilt `dist/studio.html` alongside `studio-ui/` changes.

## MCP Tools & UI Resource

All tools wrap `metafs ... --json` (`CLI v2` / `v2.1.3`).

| Name | Visibility | Purpose |
| --- | --- | --- |
| `metafs_overview` | Model (`eager`) | Read-only aggregated status (`ls`, `refs`, `leases`, `ops`, host `git status --porcelain`). |
| `metafs_prepare_worker` | Model (`eager`) | Creates an isolated CoW workspace and returns `work_path`, `bindings`, `warm_cache`, `trajectory`, `effects`, and `worker_brief`. |
| `metafs_studio` | Model (`eager`) | Opens the MetaFS Studio UI (`ui://metafs/studio.html`) via `aux_pane` or `global` entrypoints. |
| `app_studio_state` | App-only | Returns full structured `StudioState` (`workspaces`, `deleted`, `pins`, `refs`, `leases`, `ops`, `blocking_ops`). |
| `app_studio_diff` | App-only | Computes a bounded `metafs diff <from>..<to>` (optional `--stat`; patch capped at `256 KiB`). |
| `app_studio_action` | App-only | Runs an allowlisted verb (`snap`, `restore`, `export`, `rm`, `pin`, `unpin`, `doctor`, `gc`) with `dry_run` preview via `execFile`. |

App-only tools set `_meta.ui.visibility: ["app"]` (hidden from the model and called directly by `dist/studio.html`).

### `metafs_overview`

Read-only aggregated status for a repository. Runs `metafs ls [--deleted]`, `metafs refs`, `metafs leases`, `metafs ops`, and host `git status --porcelain` in parallel.

| Argument | Required | Description |
| --- | --- | --- |
| `cwd` | No | Absolute path inside the target Git repo (defaults to server `cwd`). |
| `include_deleted` | No | Pass `--deleted` to include `deleted_workspaces` audit rows. |
| `toolSummary` | No | Optional short display summary. |

### `metafs_prepare_worker`

Runs `metafs create <name> --from <from> --json`, queries shim-scoped birth trajectory (`metafs status <name> --git-shim=<readonly|off> --json`), and returns `work_path`, `bindings`, `warm_cache`, `trajectory` (`state_digest`, `seeds_digest`, `verified_commands`, `cost_priors`), `effects`, `recommended_subagent_call` (`{ TypeName: "self", Workspace: "inherit" }`), `recommended_swarm_call` (`{ action: "add", name, workspace: "inherit" }`), and a self-contained `worker_brief` whose line 1 carries the `[metafs-jail v1 ws=... node=... shim=... host=... work=...]` wire marker used by the `PreToolUse` path-remapping guardrail.

| Argument | Required | Description |
| --- | --- | --- |
| `name` | Yes | Workspace name (match the swarm worker roster name). |
| `owner_scope` | Yes | Files, modules, or scope owned by the worker (multiline `\n`/`\t` supported). |
| `done_criteria` | Yes | Verification commands and completion conditions (multiline `\n`/`\t` supported). |
| `cwd` | No | Absolute path inside the target Git repo (defaults to server `cwd`). |
| `from` | No | Source tree or snapshot (default: `"host"`). |
| `seeds` | No | Explicit `--seeds` (`host`, `<ws>`, or `none`), required for pin/SHA sources. |
| `git_shim` | No | `"readonly"` (default) or `"off"`, propagated to birth `trajectory` and embedded in `worker_brief`. |
| `mode` | No | `"subagent"` (default) or `"swarm"`, sets the handoff format in `worker_brief`. |
| `no_snap_source` | No | Pass `--no-snap-source` to reject dirty source workspaces. |
| `require_clean` | No | Pass `--require-clean` to fail if the source changes during clone. |
| `dry_run` | No | Pass `--dry-run` to preview isomorphic `effects` without mutating state. |
| `toolSummary` | No | Optional short display summary. |

### `metafs_studio` & Resource `ui://metafs/studio.html`

Opens the interactive MetaFS Studio MCP App (MIME `text/html;profile=mcp-app`, `_meta.ui.prefersBorder: false`, entrypoints `aux_pane` and `global`) to inspect live workspaces, runtime bindings, pins/refs, build-slot leases & resource locks, op journal, deleted audit history, live diffs, and dry-run-confirmed actions.

| Argument | Required | Description |
| --- | --- | --- |
| `cwd` | No | Absolute path inside the target Git repo (defaults to server `cwd`). |
| `include_deleted` | No | Pass `--deleted` to include `deleted_workspaces` audit rows. |
| `toolSummary` | No | Optional short display summary. |

### App-only Studio Tools (`_meta.ui.visibility: ["app"]`)

- **`app_studio_state`** (`cwd?`, `include_deleted?`): fetches full `StudioState` (`ls [--deleted]`, `show` bindings enrichment, `refs`, `leases`, `ops --all`, host `git status --porcelain`).
- **`app_studio_diff`** (`from`, `to`, `cwd?`, `stat_only?`): validates safe non-flag selectors (rejecting `..`), runs `metafs diff <from>..<to> [--stat] --json`, and caps `patch` at `256 KiB` (`truncated: true`).
- **`app_studio_action`** (`action`, `dry_run?`, `cwd?`, action-specific fields): enforces a strict verb allowlist (`snap`, `restore`, `export`, `rm`, `pin`, `unpin`, `doctor`, `gc`) and safe-arg validation with zero shell interpolation.

## Hooks (`hooks.json`)

Hooks time out after `5s` and stay non-intrusive on non-MetaFS repositories.

### `SessionStart` & `SubagentStart` (`metafs-context`)

- **Inside a MetaFS workspace** (`METAFS_NODE_ID` set or inferred from `<repo>/.metafs/nodes/<id>/work`): injects node ID, `slot`, `namespace`, port range/ports (from `METAFS_BINDINGS_FILE` when present), live trajectory signals (`state_digest`, `seeds_digest`, `verified_commands`, `failed_at_digest` / `ZERO_PROGRESS_RETRY`, heavy `cost_priors` weighted against `METAFS_GIT_SHIM_MODE`), and a reminder never to run `git init` in `work/`.
- **In an initialized host repo**: injects workspace summary, `active_leases`, `active_locks_count`, `blocking_ops` (warning to run `metafs sys doctor --repair` when `> 0`), and the anti-worktree rule.
- **Outside / uninitialized repos**: emits `{}`.

### Isolation Modes Comparison (Anti-Footgun Guardrails, Not an OS Sandbox)

| Mode | Invocation | Mechanism | File Layer | Shell Layer | Notes / Trade-offs |
| --- | --- | --- | --- | --- | --- |
| **Path-Remapping Guardrail** *(recommended inside Antigravity)* | `invoke_subagent(TypeName: "self", Workspace: "inherit")` with `worker_brief` | Harness-layer `PreToolUse` + `overwrite` | Remaps host paths to `work_path`; guards write-root & symlinks (incl. dangling symlinks); blocks host `.git`, sibling nodes, and `.metafs/` internals | Wraps non-`metafs` commands in `metafs exec <ws> --git-shim=<readonly\|off> -- sh -c`; blocks host / home / plugin-dir escapes, `--git-shim=off` downgrades, nested `metafs exec`, and cross-workspace `metafs` mutations | Activates only when a `[metafs-jail v1 ...]` birth marker is delivered before the first `USER`/`MODEL` turn (never affects the Coordinator; fails closed if `work_path` is deleted or marker is malformed). Also blocks nested agent/swarm spawning inside jailed workers. Architectural invariants documented in [`docs/internal/ARCHITECTURE.md`](../../docs/internal/ARCHITECTURE.md). |
| **Scoped Process Env + Read-Only Git Shim** | `metafs exec <ws> --no-slot --git-shim=readonly -- agy` (or `claude` / `codex`) | Process `cwd`, env scrubbing, detached read-only gitdir | Sets `cwd = work_path` + detached read-only gitdir | `METAFS_NODE_ID`, `METAFS_BINDINGS_FILE`, `METAFS_SLOT_*`, and read-only git shim (mutating `git` exits `126`) | Recommended for external headless CLIs; pass `--no-slot` on the outer agent session so inner builds can acquire pooled `Lease` slots. Guardrail against accidental mutations, not a kernel sandbox. |
| **Cooperative `/swarm`** | `swarm(action: "add", name, workspace: "inherit", brief: worker_brief)` | Cooperative brief + `metafs_overview` post-check | Brief-guided only — `/swarm` workers do **not** execute plugin `PreToolUse` hooks | Scoped via `metafs exec <ws>` when workers follow brief | Use when `/swarm`'s shared message board is needed; always check `metafs_overview` (`host_dirty_count`) before landing. |

> **Honest Boundary (Not a Security Sandbox):** Both `PreToolUse` path-remapping and `metafs exec --git-shim=readonly` are **ergonomic anti-footgun guardrails** for trusted collaborating agents — **not** OS kernel sandboxes (no Landlock/Seatbelt/container containment). Dynamic scripts inside `sh` (e.g., constructing host paths in `python3`) are not AST-checked, user-level `PreToolUse` hooks fail open on hook crash/timeout (internal errors inside `evaluateJailToolCall` fail closed with `{"decision":"deny"}`), and processes in the same UID can still reach host files if deliberately bypassed. Keep `metafs_overview` (`host_dirty_count`) / `git status` in your pre-land check, and run untrusted code inside a container or VM.

### `PreToolUse` (`metafs-no-worktree`)

- **Jailed subagent conversations** (`[metafs-jail v1 ...]` birth marker): enforces symlink-safe `work_path` containment on file/search tools (auto-remapping host paths into `work_path`), blocks nested subagent/swarm/MCP orchestration from inside a worker, blocks host/home/`.metafs` escapes and `--git-shim=off` downgrades in shell commands, auto-wraps allowed shell commands in `metafs exec <ws>`, and surfaces `ZERO_PROGRESS_RETRY` advisories when a command already failed at the current `state_digest`. See [`docs/internal/ARCHITECTURE.md`](../../docs/internal/ARCHITECTURE.md) for the storage and guardrail design.
- **Non-jailed / Coordinator conversations**: only denies when the target repository is initialized with MetaFS (otherwise allows):
  - **Shell / Worktree tools**: blocks `EnterWorktree`, `Agent(isolation: "worktree")`, and unquoted `git worktree add`, plus workspace `git init` and direct `.metafs/` writes.
  - **Swarm & Subagent calls**: denies `workspace: "share"` or `"branch"`; allows `"inherit"`.

Set `METAFS_PLUGIN_HOOK_LOG` to a file path to append JSONL hook decisions for debugging.

## Verification

Run the `5/5` end-to-end plugin test suite (validates bundle manifests & Studio UI `v2` selectors across Antigravity/Claude/Codex, `SKILL.md` parity, in-process unified `SessionStart`/`SubagentStart`/`PreToolUse` guardrail & path-jail table suites, live MCP JSON-RPC + `metafs_overview` / `metafs_prepare_worker` trajectory push / Studio UI dry-run & mutation flows with 0 leaked `refs/metafs`, and the `install.sh` contract test in an isolated temp repo):

```sh
node plugins/metafs/scripts/test_plugin.mjs
# or point at a freshly built binary:
METAFS_BIN=./zig-out/bin/metafs node plugins/metafs/scripts/test_plugin.mjs
# when running from inside a MetaFS workspace:
metafs exec <ws> --no-slot --git-shim=readonly -- env METAFS_BIN="$HOME/.local/bin/metafs" node plugins/metafs/scripts/test_plugin.mjs
```
