# MetaFS Antigravity Plugin

Replaces cold `git worktree` / `swarm(workspace: "share"|"branch")` checkouts in Antigravity with sub-second MetaFS CoW workspaces, dynamic `Binding` port/dir isolation, pooled `Lease` build slots, and host-clean branch export.

## Bundle Contents

- **MCP server (`core`, stdio JSON-RPC):** [`scripts/mcp-server.mjs`](scripts/mcp-server.mjs) exposing 3 model-visible tools (`metafs_overview`, `metafs_prepare_worker`, `metafs_studio`, all `eager: true` in [`mcp_config.json`](mcp_config.json)), 3 app-only tools (`app_studio_state`, `app_studio_diff`, `app_studio_action`), and the MCP App resource `ui://metafs/studio.html`.
- **MetaFS Studio UI:** pre-built single-file bundle [`dist/studio.html`](dist/studio.html) (`text/html;profile=mcp-app`, zero external `<script>`/`<link>` tags). Source lives in `studio-ui/` for rebuilding only and is excluded from the installed plugin bundle.
- **Hooks:** [`hooks.json`](hooks.json) wiring `SessionStart` (`scripts/session-start.mjs`) and `PreToolUse` (`scripts/pre-tool-use.mjs`).
- **Skills & rules:** `skills/metafs-swarm/SKILL.md` (coordinator runbook), `skills/metafs-workspace/SKILL.md` (exact copy of `skills/metafs/SKILL.md` with `name: metafs-workspace`), and [`rules/AGENTS.md`](rules/AGENTS.md).

## Prerequisites

- Node.js (for the stdio MCP server and hook scripts).
- MetaFS binary (`metafs`) resolved from `METAFS_BIN`, `PATH`, `~/.local/bin/metafs`, `$PLUGIN_DATA/bin/metafs`, `/usr/local/bin/metafs`, or `/opt/homebrew/bin/metafs`.
- Zig `0.16.0` if building from source during install (skip with `--skip-build`).

## Install

From the repository root:

```sh
# Build ReleaseSafe metafs -> ~/.local/bin/metafs and install plugin -> ~/.gemini/config/plugins/metafs
./scripts/install_plugin.sh

# Reuse an existing metafs binary without rebuilding
./scripts/install_plugin.sh --skip-build
```

Environment overrides: `METAFS_BIN_DIR` (default `~/.local/bin`), `METAFS_PLUGIN_DIR` (default `~/.gemini/config/plugins/metafs`), and `METAFS_STUDIO_HTML` (optional runtime override for the Studio HTML path). The installer verifies parity between `skills/metafs/SKILL.md` and `plugins/metafs/skills/metafs-workspace/SKILL.md`, keeps `dist/studio.html`, and omits `studio-ui` and `scripts/test_plugin.mjs` from the installed bundle.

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

All tools wrap `metafs ... --json` (CLI v2).

| Name | Visibility | Purpose |
| --- | --- | --- |
| `metafs_overview` | Model (`eager`) | Read-only aggregated status (`ls`, `refs`, `leases`, `ops`, host `git status --porcelain`). |
| `metafs_prepare_worker` | Model (`eager`) | Creates an isolated CoW workspace and returns `work_path`, `bindings`, `effects`, and `worker_brief`. |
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

Runs `metafs create <name> --from <from> --json` and returns `work_path`, `bindings`, `effects`, `recommended_swarm_call` (`{ action: "add", name, workspace: "inherit" }`), and a self-contained `worker_brief` for `swarm(action: "add", workspace: "inherit")`.

| Argument | Required | Description |
| --- | --- | --- |
| `name` | Yes | Workspace name (match the swarm worker roster name). |
| `owner_scope` | Yes | Files, modules, or scope owned by the worker (multiline `\n`/`\t` supported). |
| `done_criteria` | Yes | Verification commands and completion conditions (multiline `\n`/`\t` supported). |
| `cwd` | No | Absolute path inside the target Git repo (defaults to server `cwd`). |
| `from` | No | Source tree or snapshot (default: `"host"`). |
| `seeds` | No | Explicit `--seeds` (`host`, `<ws>`, or `none`), required for pin/SHA sources. |
| `git_shim` | No | `"readonly"` (default) or `"off"`, embedded in the generated `worker_brief`. |
| `no_snap_source` | No | Pass `--no-snap-source` to reject dirty source workspaces. |
| `require_clean` | No | Pass `--require-clean` to fail if the source changes during clone. |
| `dry_run` | No | Pass `--dry-run` to preview isomorphic `effects` without mutating state. |
| `toolSummary` | No | Optional short display summary. |

### `metafs_studio` & Resource `ui://metafs/studio.html`

Opens the interactive MetaFS Studio MCP App (MIME `text/html;profile=mcp-app`, `_meta.ui.prefersBorder: false`, entrypoints `aux_pane` and `global`) to inspect live workspaces, runtime bindings, pins/refs, build-slot leases, op journal, deleted audit history, live diffs, and dry-run-confirmed actions.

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

Both hooks time out after `5s` and stay non-intrusive on non-MetaFS repositories.

### `SessionStart` (`metafs-context`)

- **Inside a MetaFS workspace** (`METAFS_NODE_ID` set): injects node ID, `slot`, `namespace`, port range/ports (from `METAFS_BINDINGS_FILE` when present), and a reminder to load `metafs-workspace` and never run `git init` in `work/`.
- **In an initialized host repo**: injects workspace summary, `active_leases`, `blocking_ops` (warning to run `metafs sys doctor --repair` when `> 0`), and the no-worktree `/swarm` rule.
- **Outside / uninitialized repos**: emits `{}`.

### `PreToolUse` (`metafs-no-worktree`)

Matches `run_command|.*swarm.*|.*subagent.*`. Only denies when the target repository is initialized with MetaFS (otherwise returns `{"decision":"allow"}`):

- **`run_command`**: denies `git worktree add` (ignoring quoted strings such as `echo` or commit messages).
- **Swarm calls** (`swarm` tool names): denies `action: "add"` with `workspace: "share"` or `"branch"`; allows `"inherit"`.
- **Subagent calls** (`*subagent*` tool names): denies `Workspace`/`workspace` set to `"share"` or `"branch"`; allows `"inherit"`.

Set `METAFS_PLUGIN_HOOK_LOG` to a file path to append JSONL hook decisions for debugging.

## Verification

Run the end-to-end plugin test suite (strips inherited `METAFS_*` vars for host-mode hook tests, validates bundle schema, rule/skill parity, both `SessionStart` modes, 10 `PreToolUse` cases, MCP capabilities, `tools/list` for 3 model + 3 app-only tools, `resources/list` & `resources/read` for `ui://metafs/studio.html`, Phase 1 `metafs_overview` / multiline `metafs_prepare_worker`, Phase 2 `metafs_studio` / `app_studio_state` / `app_studio_diff` / `app_studio_action` dry-run & real paths, deleted audit rows, and 0 leaked `refs/metafs` in an isolated temp repo):

```sh
node plugins/metafs/scripts/test_plugin.mjs
# or point at a freshly built binary:
METAFS_BIN=./zig-out/bin/metafs node plugins/metafs/scripts/test_plugin.mjs
# when running from inside a MetaFS workspace:
metafs exec <ws> --git-shim=off -- env METAFS_BIN=/Users/david/.local/bin/metafs node plugins/metafs/scripts/test_plugin.mjs
```
