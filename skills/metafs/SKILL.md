---
name: metafs
description: Runtime decision contract for coding agents inside an isolated MetaFS workspace (METAFS_NODE_ID set, work/ has no .git). Enforces dynamic binding overrides, four-surface file discipline, --no-slot vs pooled exec, read-only Git fallback, and deterministic error recovery.
---

# MetaFS Workspace Runtime Contract

Obey every rule below whenever operating inside a MetaFS workspace.

## 1. Environment Detection
- `METAFS_NODE_ID` in env means you are inside an isolated MetaFS workspace.
- `work/` intentionally lacks `.git`. Never run `git init` or create a nested `.git`.
- Before starting any server, database, worker, or integration test, read `$METAFS_BINDINGS_FILE` (JSON):
  - Keys: `slot`, `namespace`, `port_pool.{base,stride}`, `port_base`, `runtime_dir`, `bindings_file`, `env_file`, `ports.<name>.{value,probe}`, `dirs.<name>`, `shared.<name>.{path,mode}`, `env.<key>`.
  - Matching env vars: `METAFS_SLOT`, `METAFS_NAMESPACE`, `METAFS_PORT_BASE`, `METAFS_PORT_STRIDE`, `METAFS_BINDINGS_FILE`, `METAFS_ENV_FILE`, `METAFS_LEASE_MODE`, `METAFS_LEASE_ID`.
- If `$METAFS_BINDINGS_FILE` is unset (legacy `slot: null` node), verify `metafs status <ws> --json` reports `bindings: null` before using repo defaults.

## 2. Dynamic Binding Override Priority (Iron Law)
MetaFS `bindings` (`ports`, `dirs`, `namespace`, `shared`, and reserved range `METAFS_PORT_BASE`..`METAFS_PORT_BASE + METAFS_PORT_STRIDE - 1`) **ALWAYS outrank** repo defaults (`:3000`, `:5432`, `/tmp/*`, default DB/schema names, hardcoded socket paths).

Apply overrides in strict order:
1. **CLI args or process env** (preferred — zero file edits): e.g., `--port "$PORT"`, `DATABASE_URL=...`, `TMPDIR=...`.
2. **`$METAFS_ENV_FILE` or a gitignored local override** (confirm ignored before editing). Never edit `$METAFS_BINDINGS_FILE` or `$METAFS_ENV_FILE` (mode `0444`).
3. **FORBIDDEN**: Never write workspace `slot`, allocated ports, `namespace`, or `runtime/` paths into Git-tracked files.

- Bind listeners to loopback (`127.0.0.1`) using `ports.<name>.value`; pick extra ad-hoc ports only within `METAFS_PORT_BASE`..`+STRIDE-1`.
- Namespace DB schemas, Redis prefixes, lock names, and service tags with `METAFS_NAMESPACE` (`ws_<slot>`).
- Pass dynamic overrides at process launch; confirm via `metafs diff <ws> --stat` that no workspace-local value leaked into tracked files before `checkpoint` or `commit`.

## 3. Four-Surface File Discipline
| Surface | Path | Rules & Lifecycle |
| --- | --- | --- |
| Tracked source | `work/` (Git-tracked) | Edit freely; persist with `metafs checkpoint` / `metafs commit`. Reverted by `metafs rollback`. |
| Ignored seeds | `work/` (gitignored) | Preserved across `metafs rollback`; keep local generated caches/seeds here. |
| Exclusive runtime | `dirs.*` (outside `work/`) | Exclusive tmp/socket/DB data under `runtime/<node_id>/`. **Wiped on `metafs rm`.** |
| Shared external | `shared.*` | Shared across workspaces. `mode=ro` is **forbidden to write** (no write/delete/chmod). Coordinate writes for `mode=rw`. |

Check `shared.<name>.mode` before writing any path under `shared.*`. Never point disposable test fixtures at `shared.*` when `dirs.*` fits.

## 4. Execution & Read-Only Git Discipline
- **Outer vs leaf exec**: Outer long-lived shells, agent sessions, and dev servers MUST run under `metafs exec <ws> --no-slot -- <cmd...>`. Reserve default pooled `metafs exec` strictly for leaf heavy build/test commands.
- **No nested pooled exec**: When `METAFS_LEASE_MODE=pooled`, run leaf commands directly; never nest another pooled `metafs exec`.
- **Read-only Git shim (`exit 126`)**: Mutating `git` commands (`add`, `commit`, `checkout`, `switch`, `reset`, `rebase`, `stash`) fail with exit `126` inside `work/`. Stop retrying `git` and switch immediately to:
  - Save snapshot: `metafs checkpoint <ws> -m "<msg>"`
  - Revert state: `metafs rollback <ws> --to <base|ckpt-N>`
  - Branch workspace: `metafs fork <ws> <child> [--at <base|ckpt-N>]`
  - Export to host Git: `metafs commit <ws> --branch <name> -m "<msg>" [--onto head|base]`

Under `--git-shim=readonly`, read-only `git` inspection runs against the workspace's external index; prefer `metafs status <ws>` and `metafs diff <ws>` when unsure.

## 5. Deterministic Error-Code Decision Table
| Code / Signal | Exit | Exact Next Action |
| --- | --- | --- |
| `ACTIVE_BUILD_LEASE` | `3` | Inspect `metafs leases --json` and wait for the running build to exit, then retry. Never revoke a live lease; only for a dead/stuck `indeterminate` lease with PID+PGID confirmed gone, escalate to operator `metafs doctor --revoke-lease <slot_id> --ack-unsafe`. |
| `SLOT_TIMEOUT` | `6` | Global pooled capacity is saturated. Inspect `metafs leases --json`, reduce concurrent pooled builds, or retry with `--slot-wait-timeout <S>`. Do NOT switch heavy builds to `--no-slot` to bypass throttling. |
| `NESTED_POOLED_EXEC` | `3` | Pooled `metafs exec` was called while `METAFS_LEASE_MODE=pooled`. Run the leaf command directly without re-wrapping, or relaunch the outer session with `metafs exec <ws> --no-slot`. |
| `NODE_BUSY` | `3` | Another op is pending or unreconciled on this workspace. Wait briefly and retry once; if it persists, run `metafs doctor --json`, then `metafs doctor --repair`. |
| `DISK_SPACE_LOW` | `5` | `ws_root` fell below `min_free_disk_mb`. Stop `create`/`fork`; run `metafs gc --json` or free disk space. Ask the user before lowering `min_free_disk_mb` in `.metafs.json`. |
| Port `probe != "free"` | warn | On `in_use` or `probe_error` in `$METAFS_BINDINGS_FILE` or `metafs status <ws> --json` (`bindings.ports.<name>.probe`): do NOT kill unknown host processes or edit tracked config. Report the colliding port/service; override via CLI/env to a free port in `METAFS_PORT_BASE`..`+STRIDE-1` only if safe, else abort and ask the user. |

Note: `metafs exec` warns (never blocks) on non-free ports; treat `probe != "free"` as a hard preflight check before launching any listener.
