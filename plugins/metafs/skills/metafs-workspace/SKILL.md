---
name: metafs-workspace
description: Runtime decision contract for coding agents inside an isolated MetaFS workspace (project-local <repo>/.metafs/, CLI v2 / JSON_SCHEMA_V2, METAFS_NODE_ID set, work/ has no .git). Enforces dynamic binding and slot KV overrides, four-surface file discipline, --no-slot vs pooled exec, read-only ro-gitdir shim rules, and deterministic error recovery.
---

# MetaFS Workspace Runtime Contract (`CLI v2` / `JSON_SCHEMA_V2`)

Obey every rule below inside a MetaFS workspace (`schema_version = 2`, project-local `<repo>/.metafs/`). **Hard cut to CLI v2**: zero v1 aliases, zero `DEPRECATED` shims, zero `--force`.

## 1. Environment Detection & Storage Layout
- `METAFS_NODE_ID` set means you are inside an isolated MetaFS workspace at `<repo>/.metafs/nodes/<id>/work`. `work/` has **no `.git`** — never run `git init` or create a nested `.git`.
- Never read or modify `<repo>/.metafs/` internals (`state.db*`, `locks/`, `nodes/<other>`, `nodes/.git`, `.metafs/.git`, `warm/`, `ephemeral/`) or `~/.metafs/{state,resources}.db*`. Only your own `$METAFS_BINDINGS_FILE` (under `runtime/<node_id>/`, mode `0444`) is readable.
- Before starting any server, worker, or integration test, inspect `$METAFS_BINDINGS_FILE` or run `metafs status <ws> --json`:
  - Keys: `slot`, `namespace`, `port_pool.{base,stride}`, `port_base`, `runtime_dir`, `bindings_file`, `env_file`, `ports.<name>.{value,probe}`, `dirs.<name>`, `shared.<name>.{path,mode}`, `env.<key>`, `slots.<key>`.
  - Env vars: `METAFS_SLOT`, `METAFS_NAMESPACE`, `METAFS_PORT_BASE`, `METAFS_PORT_STRIDE`, `METAFS_BINDINGS_FILE`, `METAFS_ENV_FILE`, `METAFS_SLOT_<UPPER_KEY>`, `METAFS_LEASE_MODE`, `METAFS_LEASE_ID`.
- Default host-global ports allocate from the safe non-ephemeral range **`20000–29999`** (preventing overlap with Linux ephemeral `32768–60999` and cross-project collisions via pure opaque-token `~/.metafs/resources.db`).
- If `$METAFS_BINDINGS_FILE` is unset (legacy `slot: null`), verify `metafs status <ws> --json` reports `bindings: null` before using repo defaults.

## 2. Dynamic Binding & `slots` KV Override Priority (Iron Law)
MetaFS `bindings` (`ports`, `dirs`, `namespace`, `shared`) and lifecycle-bound `slots` (`METAFS_SLOT_*`) **always outrank** repo defaults (`:3000`, `:5432`, `/tmp/*`, hardcoded names/sockets).

Apply overrides in strict order:
1. **CLI args / process env** (preferred, zero file edits): e.g. `--port "$PORT"`, `TMPDIR=...`, `$METAFS_SLOT_<KEY>`.
2. **Gitignored local override** (confirm ignored first). Never edit `$METAFS_BINDINGS_FILE` or `$METAFS_ENV_FILE` (`0444`).
3. **Forbidden**: Never write `slot`, allocated ports, `namespace`, `slots`, or `runtime/` paths into Git-tracked files.

Bind listeners to `127.0.0.1` using `ports.<name>.value` (or `slots` host ports). All `slots` allocations and `runtime/<node_id>/` are freed cleanly on `metafs rm`. Verify via `metafs diff <ws> --stat` before `snap` or `export`.

## 3. Four-Surface File Discipline
| Surface | Path | Rules & Lifecycle |
| --- | --- | --- |
| Versioned | `work/` (tracked) | Edit freely; persist via `metafs snap` / `metafs export`; reverted by `metafs restore`. |
| Seed / Local-Ignored | `work/` (gitignored) | Preserved across `metafs restore`; `--clean-ignored` deletes post-clone Local-Ignored only. |
| Ephemeral / Runtime | `build/`, `dirs.*` | Build outputs (`--clean-build` clears) and `runtime/<node_id>/` (**wiped on `metafs rm`**). |
| Shared external | `shared.*` | `mode=ro` forbids write/delete/chmod; coordinate `mode=rw`. Never touch on `rm`. |

## 4. Minimal Execution Primitives, Read-Only Observability & `ro-gitdir` Shim
- **Outer vs leaf exec**: Long-lived shells, agent sessions, and dev servers MUST run under `metafs exec <ws> --no-slot -- <cmd...>`. Reserve default pooled `exec` for leaf heavy builds/tests. Never nest pooled `exec` when `METAFS_LEASE_MODE=pooled`.
- **Detached `ro-gitdir` under `--git-shim=readonly`**: `METAFS_GIT_SHIM_GIT_DIR` points to `<repo>/.metafs/nodes/<id>/ro-gitdir/` (`0755` dir, detached `0444` `HEAD` at `cursor_commit_sha` + canonical `0444` `commondir`). Mutating `git` commands (`add`, `commit`, `checkout`, `switch`, `reset`, `rebase`, `stash`), `--output`, `--help`, and missing/corrupt `ro-gitdir` fail closed with **exit `126`** (raw `git` inside `work/` outside `metafs exec` exits `128` via the two-layer barrier).
- **Minimal write primitives**:
  - Snapshot: `metafs snap <ws> -m "<msg>"`
  - Restore: `metafs restore <ws> <snapshot> [--discard-changes|--snap-first] [--clean-build] [--clean-ignored]`
  - Create / branch: `metafs create <child> --from <host|ws|ws@sel> [--seeds <tree>|none]`
  - Export: `metafs export <ws|snapshot> --branch <name> -m "<msg>" [--onto head|base] [--overwrite-ref] [--allow-branch-namespace]`
  - Remove / retain: `metafs rm <ws> [--discard-unexported]` · `metafs pin <snapshot> <name>` · `metafs unpin <name>`
- **Rich read-only observability** (always inspect before acting — never guess or run `lsof | xargs kill -9`):
  - `metafs status <ws> --json` · `metafs ls [--deleted] --json` · `metafs show <ws|snapshot> --json` · `metafs diff <ws>@<sel>..<ws> [--stat]` · `metafs refs [--node <ws>] [--pins]` · `metafs ops [--all] [--node <ws>]` · `metafs leases --json`
- **Maintenance**: `metafs sys doctor [--repair] [--rebuild-cache]` · `metafs sys gc [--purge-warm-cache]` · `metafs sys resources ls|release <owner_token>` · `metafs sys lease revoke <slot_id> --ack-unsafe`

All mutating `--json` responses include `op_id`, `dry_run`, and `effects` (`--dry-run` is isomorphic; `pin`/`unpin` emit `op_id: null`; read-only emits `op_id: null, effects: null`).

## 5. Deterministic Error-Code Decision Table
| Code / Signal | Exit | Exact Next Action |
| --- | --- | --- |
| `ACTIVE_LEASE` | `3` | Check `metafs leases --json` and wait for build exit; retry. Only if PID+PGID are confirmed dead/stuck `indeterminate`, escalate to operator `metafs sys lease revoke <slot_id> --ack-unsafe`. |
| `DIRTY_WORKTREE` | `3` | Run `metafs diff <ws>`; re-run `restore` with `--snap-first` (keep changes) or `--discard-changes` (drop tracked/staged/untracked changes). |
| `SOURCE_DIRTY` | `3` | Remove `--no-snap-source`, or run `metafs snap <src> -m "<msg>"` first before `create --from <src>`. |
| `SLOT_RESOURCE_EXHAUSTED` | `3` | Finite `slots` pool or host port range (`20000–29999`) is full; release unused workspaces via `metafs rm` or inspect `metafs sys resources ls --json`. |
| `LOCAL_RESOURCE_POOL_FALLBACK` | warn | `~/.metafs/` was unwritable or `METAFS_HOST_RESOURCES=local` was set; allocations stay project-local in `<repo>/.metafs/state.db` (no cross-project collision protection). |
| `SEEDS_FLAG_REQUIRED` | `2` | Creating from `pin:<name>` or `<sha>` requires explicit `--seeds <tree>\|none` (e.g. `--seeds host` or `--seeds none`). |
| `SEED_SOURCE_DELETED` | `3` | Default/named seed source workspace was deleted; re-run with explicit `--seeds <live_tree>\|none` (zero silent fallback). |
| `CLI_V1_REMOVED` | `2` | Hard cut to `CLI v2` (no aliases/shims); follow `error.hint` (e.g. `checkpoint`->`snap`, `commit`->`export`, `rollback`->`restore`, `doctor`->`sys doctor`, `gc`->`sys gc`). |
| `FORCE_FLAG_REMOVED` | `2` | `--force` is removed; use `--overwrite-ref` (`export`/`pin`) or `--discard-unexported` (`rm`). |
| `NESTED_POOLED_EXEC` | `3` | `METAFS_LEASE_MODE=pooled` is active; run the leaf command directly, or relaunch outer session with `metafs exec <ws> --no-slot`. |
| `NODE_BUSY` | `3` | Pending/`needs_doctor` op blocks node; inspect `metafs ops --node <ws> --json`, wait/retry once, else run `metafs sys doctor --repair`. |
| `DISK_SPACE_LOW` | `5` | `ws_root` below `min_free_disk_mb`; run `metafs sys gc --json` or free space. Ask user before lowering `min_free_disk_mb`. |
| `SLOT_TIMEOUT` | `6` | Global pool saturated; inspect `metafs leases --json`, reduce concurrency, or raise `--slot-wait-timeout <S>`. Do NOT bypass with `--no-slot`. |
| Port `probe != "free"` | warn | On `in_use`/`probe_error` in `$METAFS_BINDINGS_FILE` or `status --json`: do NOT kill unknown host processes or edit tracked files; pick a free port via CLI/env if safe, else ask user. |
