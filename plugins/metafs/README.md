# MetaFS Antigravity Plugin

Replaces cold `git worktree` / `swarm(workspace: "share"|"branch")` checkouts in Antigravity with sub-second MetaFS CoW workspaces, dynamic `Binding` port/dir isolation, pooled `Lease` build slots, and host-clean branch export.

## Bundle Contents

- **MCP server (`core`, stdio JSON-RPC):** [`scripts/mcp-server.mjs`](scripts/mcp-server.mjs) exposing `metafs_overview` and `metafs_prepare_worker` (both `eager: true` in [`mcp_config.json`](mcp_config.json)).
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

Environment overrides: `METAFS_BIN_DIR` (default `~/.local/bin`) and `METAFS_PLUGIN_DIR` (default `~/.gemini/config/plugins/metafs`). The installer verifies parity between `skills/metafs/SKILL.md` and `plugins/metafs/skills/metafs-workspace/SKILL.md` and omits `scripts/test_plugin.mjs` from the installed bundle.

## MCP Tools

Both tools wrap `metafs ... --json` (CLI v2):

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
| `owner_scope` | Yes | Files, modules, or scope owned by the worker. |
| `done_criteria` | Yes | Verification commands and completion conditions. |
| `cwd` | No | Absolute path inside the target Git repo (defaults to server `cwd`). |
| `from` | No | Source tree or snapshot (default: `"host"`). |
| `seeds` | No | Explicit `--seeds` (`host`, `<ws>`, or `none`), required for pin/SHA sources. |
| `git_shim` | No | `"readonly"` (default) or `"off"`, embedded in the generated `worker_brief`. |
| `no_snap_source` | No | Pass `--no-snap-source` to reject dirty source workspaces. |
| `require_clean` | No | Pass `--require-clean` to fail if the source changes during clone. |
| `dry_run` | No | Pass `--dry-run` to preview isomorphic `effects` without mutating state. |
| `toolSummary` | No | Optional short display summary. |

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

Run the end-to-end plugin test suite (validates bundle schema, rule/skill parity, both `SessionStart` modes, 10 `PreToolUse` cases, stdio JSON-RPC MCP calls, and O(1) `rm` leaving 0 `refs/metafs` in an isolated temp repo):

```sh
node plugins/metafs/scripts/test_plugin.mjs
# or point at a freshly built binary:
METAFS_BIN=./zig-out/bin/metafs node plugins/metafs/scripts/test_plugin.mjs
```
