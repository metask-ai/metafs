---
name: metafs-workspace
description: Runtime decision contract for coding agents inside an isolated MetaFS v1.0.0 workspace (CLI v2 / JSON_SCHEMA_V2, METAFS_NODE_ID set, work/ has no .git). Enforces dynamic binding overrides, four-surface file discipline, --no-slot vs pooled exec, read-only ro-gitdir shim rules, and deterministic error recovery.
---

# MetaFS Workspace Runtime Contract (`CLI v2` / `JSON_SCHEMA_V2`)

Obey every rule below inside a MetaFS workspace (`v1.0.0`, `schema_version = 2`). **Hard cut to CLI v2**: zero v1 aliases, zero `DEPRECATED` shims, zero `--force`.

## 1. Environment Detection
- `METAFS_NODE_ID` set means you are inside an isolated MetaFS workspace. `work/` has **no `.git`** — never run `git init` or create a nested `.git`.
- Before starting any server, DB, worker, or integration test, read `$METAFS_BINDINGS_FILE` (JSON mode `0444`):
  - Keys: `slot`, `namespace`, `port_pool.{base,stride}`, `port_base`, `runtime_dir`, `bindings_file`, `env_file`, `ports.<name>.{value,probe}`, `dirs.<name>`, `shared.<name>.{path,mode}`, `env.<key>`.
  - Env vars: `METAFS_SLOT`, `METAFS_NAMESPACE`, `METAFS_PORT_BASE`, `METAFS_PORT_STRIDE`, `METAFS_BINDINGS_FILE`, `METAFS_ENV_FILE`, `METAFS_LEASE_MODE`, `METAFS_LEASE_ID`.
- If `$METAFS_BINDINGS_FILE` is unset (legacy `slot: null`), verify `metafs status <ws> --json` reports `bindings: null` before using repo defaults.

## 2. Dynamic Binding Override Priority (Iron Law)
MetaFS `bindings` (`ports`, `dirs`, `namespace`, `shared`, range `METAFS_PORT_BASE`..`METAFS_PORT_BASE + METAFS_PORT_STRIDE - 1`) **always outrank** repo defaults (`:3000`, `:5432`, `/tmp/*`, default DB/schema names, hardcoded sockets).

Apply overrides in strict order:
1. **CLI args / process env** (preferred, zero file edits): e.g. `--port "$PORT"`, `DATABASE_URL=...`, `TMPDIR=...`.
2. **Gitignored local override** (confirm ignored first). Never edit `$METAFS_BINDINGS_FILE` or `$METAFS_ENV_FILE` (`0444`).
3. **Forbidden**: Never write `slot`, allocated ports, `namespace`, or `runtime/` paths into Git-tracked files.

Bind listeners to `127.0.0.1` using `ports.<name>.value` (extra ad-hoc ports only inside `METAFS_PORT_BASE`..`+STRIDE-1`). Namespace DB schemas/prefixes/locks with `METAFS_NAMESPACE` (`ws_<slot>`). Verify via `metafs diff <ws> --stat` before `snap` or `export`.

## 3. Four-Surface File Discipline
| Surface | Path | Rules & Lifecycle |
| --- | --- | --- |
| Versioned | `work/` (tracked) | Edit freely; persist via `metafs snap` / `metafs export`; reverted by `metafs restore`. |
| Seed / Local-Ignored | `work/` (gitignored) | Preserved across `metafs restore`; `--clean-ignored` deletes post-clone Local-Ignored only. |
| Ephemeral / Runtime | `build/`, `dirs.*` | Build outputs (`--clean-build` clears) and `runtime/<node_id>/` (**wiped on `metafs rm`**). |
| Shared external | `shared.*` | `mode=ro` forbids write/delete/chmod; coordinate `mode=rw`. Never touch on `rm`. |

## 4. Execution, `CLI v2` Verbs & Read-Only `ro-gitdir` Shim
- **Outer vs leaf exec**: Long-lived shells, agent sessions, and dev servers MUST run under `metafs exec <ws> --no-slot -- <cmd...>`. Reserve default pooled `exec` for leaf heavy builds/tests. Never nest pooled `exec` when `METAFS_LEASE_MODE=pooled`.
- **Detached `ro-gitdir` under `--git-shim=readonly`**: `METAFS_GIT_SHIM_GIT_DIR` points to `<node_dir>/ro-gitdir/` (`0755` dir, detached `0444` `HEAD` at `cursor_commit_sha` + canonical `0444` `commondir`). It is **never a GC root** and never registered in `.git/worktrees/`. Mutating `git` commands (`add`, `commit`, `checkout`, `switch`, `reset`, `rebase`, `stash`), `--output`, `--help`, and missing/corrupt `ro-gitdir` fail closed with **exit `126`** (never falls back to host `.git`). Switch immediately to `CLI v2`:
  - Snapshot: `metafs snap <ws> -m "<msg>"`
  - Restore: `metafs restore <ws> <snapshot> [--discard-changes|--snap-first] [--clean-build] [--clean-ignored]`
  - Branch / create: `metafs create <child> --from <parent>@<sel> [--seeds <tree>|none]` (or `metafs fork <parent> <child>`)
  - Export: `metafs export <ws|snapshot> --branch <name> -m "<msg>" [--onto head|base] [--overwrite-ref] [--allow-branch-namespace]`
  - Remove / retain: `metafs rm <ws> [--discard-unexported]` · `metafs pin <snapshot> <name>` · `metafs unpin <name>`
  - Inspect: `metafs ls [--deleted]` · `metafs show <ws|snapshot>` · `metafs diff <ws>@<sel>..<ws> [--stat]` · `metafs refs [--node <ws>] [--pins]` · `metafs ops [--all] [--node <ws>]` · `metafs leases`
  - Batch rollback wrapper: `metafs try <ws> [-m "<msg>"] -- <cmd...>` (non-interactive batch only; `SIGINT`/`SIGTERM` waits for PGID exit + Lease release then auto-restores; `SIGKILL` cannot auto-restore — run emitted `pre_snap` hint)
  - Maintenance: `metafs sys doctor [--repair] [--rebuild-cache]` · `metafs sys gc [--purge-warm-cache]` · `metafs sys lease revoke <slot_id> --ack-unsafe`

All mutating `--json` responses include `op_id`, `dry_run`, and `effects` (`--dry-run` is isomorphic; `pin`/`unpin` emit `op_id: null`; read-only emits `op_id: null, effects: null`).

## 5. Deterministic Error-Code Decision Table
| Code / Signal | Exit | Exact Next Action |
| --- | --- | --- |
| `ACTIVE_LEASE` | `3` | Check `metafs leases --json` and wait for build exit; retry. Only if PID+PGID are confirmed dead/stuck `indeterminate`, escalate to operator `metafs sys lease revoke <slot_id> --ack-unsafe`. |
| `DIRTY_WORKTREE` | `3` | Run `metafs diff <ws>`; re-run `restore` with `--snap-first` (keep changes) or `--discard-changes` (drop tracked/staged/untracked changes). |
| `SOURCE_DIRTY` | `3` | Remove `--no-snap-source`, or run `metafs snap <src> -m "<msg>"` first before `create --from <src>`. |
| `SEEDS_FLAG_REQUIRED` | `2` | Creating from `pin:<name>` or `<sha>` requires explicit `--seeds <tree>\|none` (e.g. `--seeds host` or `--seeds none`). |
| `SEED_SOURCE_DELETED` | `3` | Default/named seed source workspace was deleted; re-run with explicit `--seeds <live_tree>\|none` (zero silent fallback). |
| `CLI_V1_REMOVED` | `2` | Hard cut to `CLI v2` (no aliases/shims); follow `error.hint` (e.g. `checkpoint`->`snap`, `commit`->`export`, `rollback`->`restore`, `doctor`->`sys doctor`, `gc`->`sys gc`). |
| `FORCE_FLAG_REMOVED` | `2` | `--force` is removed; use `--overwrite-ref` (`export`/`pin`) or `--discard-unexported` (`rm`). |
| `NESTED_POOLED_EXEC` | `3` | `METAFS_LEASE_MODE=pooled` is active; run the leaf command directly, or relaunch outer session with `metafs exec <ws> --no-slot`. |
| `NODE_BUSY` | `3` | Pending/`needs_doctor` op blocks node; inspect `metafs ops --node <ws> --json`, wait/retry once, else run `metafs sys doctor --repair`. |
| `DISK_SPACE_LOW` | `5` | `ws_root` below `min_free_disk_mb`; run `metafs sys gc --json` or free space. Ask user before lowering `min_free_disk_mb`. |
| `SLOT_TIMEOUT` | `6` | Global pool saturated; inspect `metafs leases --json`, reduce concurrency, or raise `--slot-wait-timeout <S>`. Do NOT bypass with `--no-slot`. |
| Port `probe != "free"` | warn | On `in_use`/`probe_error` in `$METAFS_BINDINGS_FILE` or `status --json`: do NOT kill unknown host processes or edit tracked files; pick a free port in `METAFS_PORT_BASE`..`+STRIDE-1` via CLI/env if safe, else ask user. |
