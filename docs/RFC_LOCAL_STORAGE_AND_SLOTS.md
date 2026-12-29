# RFC: Project-Local Storage (`<repo>/.metafs/`), Pure Host Resource Ledger, and Flexible `key:value` Slots

- **Status**: Implemented (`v1.1.0+` — Zig core/store/cli & Antigravity plugin landed; `6/6` active TLA+ specs + Layer 3 delta trace validation passing)
- **Target**: `v1.1.0+` (builds on [`RFC_V2_DOMAIN_MODEL.md`](RFC_V2_DOMAIN_MODEL.md) and [`JSON_SCHEMA_V2.md`](JSON_SCHEMA_V2.md))
- **Formal Models**: [`specs/tla/MetaFSResourceLedger.tla`](../specs/tla/MetaFSResourceLedger.tla), [`specs/tla/MetaFSResourceLedgerTrace.tla`](../specs/tla/MetaFSResourceLedgerTrace.tla), [`specs/tla/MetaFSPreToolJail.tla`](../specs/tla/MetaFSPreToolJail.tla)

This RFC freezes five architectural contracts ratified to support agent harnesses whose write-root is restricted to `<repo>`, make repositories safely relocatable via `mv`, eliminate cross-project port/resource collisions without leaking project metadata into `~/.metafs/`, generalize workspace `slots` into declarative `key:value` resource bindings, and keep the `PreToolUse` path-remapping guardrail sound when `work_path` lives inside `host_root`.

---

## 1. Two-Plane Storage Split (Single Layout Mode)

There is **one** layout mode — no `--layout global|local` branching.

| Plane | Location | Contents | Project Metadata Allowed? |
| --- | --- | --- | --- |
| **Project plane** | `<repo>/.metafs/` | `state.db` (`repos`, `workspaces`, `snapshot_cache`, `deleted_workspaces`, `op_journal`, project-scoped slot allocations), `locks/{store.lock,nodes/<id>.lock}`, `nodes/<id>/{work,index,ro-gitdir}`, `runtime/<id>/bindings.{json,env}`, `ephemeral/<id>`, `warm/`, `cache/`, `shims/readonly/` | Yes (self-contained) |
| **Host resource plane** | `~/.metafs/` | `resources.db` (`build_slot_leases`, `host_resource_allocations`, `global_config`), `resources.json` (optional user-defined host pools), `locks/resources.lock` | **No** (zero `repo_id`, `host_root_path`, repo name, or `work_path` — opaque `owner_token` only) |

### 1.1 Relocation & Stability Invariants
- `repo_id` is generated randomly at `metafs sys init` instead of SHA-256 of the absolute `host_root_path`.
- All project-plane paths stored inside `<repo>/.metafs/state.db` are **relative to `<repo>/.metafs/`** (`nodes/<id>/work`, `nodes/<id>/index`, `ephemeral/<id>`, `runtime/<id>`). Runtime commands resolve absolute paths dynamically against the discovered canonical `host_root`.
- `ro-gitdir/commondir` and `runtime/<id>/bindings.{json,env}` are refreshed against the live `host_root` on `exec`, `env`, and `sys doctor --repair`.
- Moving or renaming a repository (`mv /a/repo /b/repo`) preserves all workspaces, snapshots, refs, and history with zero migration or path rot.
- `--ws-root <external-dir>` remains available solely as an explicit escape hatch for Linux ext4 loopback CoW pools (`metafs sys pool init`); `state.db`, `locks/`, and `runtime/` remain in `<repo>/.metafs/`.

### 1.2 Pure Host Resource Ledger (`~/.metafs/resources.db`)
- Stores **only** opaque `owner_token` strings and pure resource rows:
  - `build_slot_leases(lease_id, owner_token, holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms, jobs_granted, mem_budget_mb, lease_mode, acquired_at_ms, heartbeat_at_ms)`
  - `host_resource_allocations(pool_name, item_key, value_json, owner_token, allocated_at_ms)`
  - `global_config(key, value_json)`
- Covers both cross-project port blocks (eliminating Project A vs. Project B debug-port collisions) and optional user-defined host pools declared in `~/.metafs/resources.json` (e.g., `gpu`, `proxy_port`, `port_range`).
- **Strict sandbox fallback**: if `~/.metafs/` is unwritable (`EACCES`/`EROFS`) or `METAFS_HOST_RESOURCES=local` is set, MetaFS falls back to local tables inside `<repo>/.metafs/state.db` and **must** emit an explicit degradation entry:
  `{ "code": "LOCAL_RESOURCE_POOL_FALLBACK", "message": "..." }`.
- **Operator hygiene**: if a repo directory is deleted with `rm -rf` instead of `metafs rm`, operators inspect and reclaim orphan host allocations via:
  - `metafs sys resources ls [--json]`
  - `metafs sys resources release <owner_token> [--json]`

---

## 2. Two-Layer Git Barrier & Ecosystem Hygiene

Putting `<repo>/.metafs/` inside the repository introduces two concrete failure modes when verified against real `git`:
1. An invalid `.git` file stops raw `git` upward walk, but `git clean -fdx` still deletes `.metafs/`.
2. A valid dummy `.git/` directory shields `.metafs/` from `git clean -fdx`, but causes raw `git` inside `work/` to treat the dummy dir as a repo.

Therefore `metafs sys init` installs a **two-layer Git barrier** (empirically verified 6/6 on real `git`):

- **Layer 1 — `<repo>/.metafs/.git/` (`0755` directory so `rm -rf <repo>` never hits `EACCES`)**:
  - `HEAD` (`0444`): `ref: refs/heads/metafs-clean-shield\n`
  - `config` (`0444`): `[core]\n\trepositoryformatversion = 0\n\tbare = true\n`
  - Empty `objects/` and `refs/` directories.
  - Effect: host `git clean -fdx` skips `.metafs/` completely; raw `git status` inside `.metafs/` fails with exit `128` (`fatal: this operation must be run in a work tree`).
- **Layer 2 — `<repo>/.metafs/nodes/.git` (`0444` regular file)**:
  - Content: `not a git repository (MetaFS barrier: use metafs exec)\n`
  - Effect: raw `git` inside `<repo>/.metafs/nodes/<id>/work/**` outside `metafs exec` aborts immediately with exit `128` (`fatal: invalid gitfile format`) — zero upward pierce to host `.git`. Under `metafs exec --git-shim=readonly`, explicit `GIT_DIR` + `GIT_WORK_TREE` bypasses discovery cleanly.

### 2.1 Hard Exclusion & Ecosystem Hygiene
- Root-anchored `.metafs` / `.metafs/**` is hard-excluded alongside `.git` in CoW policy (`src/cow/policy.zig`), host index/scan (`src/git/base.zig`, `src/git/index_fast.zig`, `src/git/runner.zig`), and `detectNestedGitDirs` so cloning never recurses and our own barrier is never flagged as a nested repo.
- `isPathSameOrInside(ws_root, host_root)` permits only the canonical `<host_root>/.metafs` tree (still rejecting `host_root` itself or arbitrary subdirectories such as `<repo>/src`).
- `sys init` idempotently writes:
  - `/.metafs/` into `<common_git_dir>/info/exclude` (works for both main repos and linked worktrees);
  - `<repo>/.metafs/.gitignore` (`*\n`), `.metadata_never_index`, `CACHEDIR.TAG`, and calls `excludeFromTimeMachine`.
- **Honest warnings**: `sys init` emits explicit warnings noting tools that do not respect `.git/info/exclude` (`vitest`/`jest` default excludes, broad `tsconfig.json` `include`, `docker build .` without `.dockerignore`, and Linux IDE `inotify` watcher limits).

---

## 3. Flexible Declarative `key:value` `slots` Schema

Project `.metafs.json` gains an orthogonal `slots` map (`"slots": { "<name>": <SlotDef> }`) alongside existing `bindings.{ports,dirs,shared,env}` (which remain backward-compatible; `bindings.ports` automatically allocates through the host-unique port ledger).

| `kind` | Default `scope` | Definition | Semantics |
| --- | --- | --- | --- |
| `"pool"` | `"project"` | `{ "kind": "pool", "scope"?: "project"\|"host", "values"?: [string \| {k:v}], "pool"?: "<host_pool_name>" }` | Exclusive lease from finite project-local `values` (e.g., server IPs or `{ "ip", "user" }` records) or a named pool in `~/.metafs/resources.json`. Exhaustion at `create` fails closed with `SLOT_RESOURCE_EXHAUSTED`. |
| `"port"` | `"host"` | `{ "kind": "port", "scope"?: "host"\|"project" }` | Allocates a unique TCP port (host-wide unique by default via `resources.db` to prevent cross-project collisions). |
| `"template"` | `"project"` | `{ "kind": "template", "value": "<tmpl>" }` | Deterministic interpolation supporting `${slot_index}`, `${namespace}`, `${ws_name}`, `${node_id}`, `${work_dir}`, `${runtime_dir}`, and `${slots.<key>}`. |
| `"const"` | `"project"` | `{ "kind": "const", "value": "<str>" }` or string shorthand `"<name>": "<str>"` | Static key-value pair attached to every workspace. |

- Resolved values are emitted as a flat deterministic `key: value` map in:
  - `runtime/<id>/bindings.json` under `"slots"`,
  - `runtime/<id>/bindings.env` and `metafs exec` env as `METAFS_SLOT_<UPPER_KEY>=...` (non-alphanumeric normalized to `_`),
  - `create`, `show`, and `ls` JSON outputs.
- Object-valued pool entries flatten cleanly as `<name>.<subkey>` in `slots` and `METAFS_SLOT_<UPPER_NAME>_<UPPER_SUBKEY>` in env.

---

## 4. Two-DB Crash-Safe Protocol & Lock Hierarchy

Formally verified in [`specs/tla/MetaFSResourceLedger.tla`](../specs/tla/MetaFSResourceLedger.tla).

### 4.1 Deadlock-Free Lock Hierarchy
1. `RepoNodeLock(<repo>/.metafs/locks/nodes/<id>.lock)`
2. `HostResourceLock(~/.metafs/locks/resources.lock)`
3. Single SQLite `BEGIN IMMEDIATE` transaction (either `state.db` OR `resources.db` — **never** hold open write transactions on both DBs simultaneously, and **never** acquire `RepoNodeLock` while holding `HostResourceLock`).

### 4.2 Operation Protocols
- **`create`**:
  1. `state.db` tx: insert `workspaces(state='creating', host_alloc_token=tok)` + `op_journal(op='create', status='pending', payload={host_alloc_token: tok})` + claim project-scoped slot pools -> `COMMIT`.
  2. `resources.db` tx (under `HostResourceLock`): idempotently claim host-scoped ports/pools keyed by opaque `owner_token = tok` -> `COMMIT`.
  3. `state.db` tx: persist resolved `slot_values_json`, transition `creating -> ready`, mark `op` `committed` -> `COMMIT`.
- **`rm`**:
  1. `state.db` tx: mark workspace `deleting` + `op_journal(op='rm', status='pending', payload={host_alloc_token: tok})` -> `COMMIT`.
  2. `resources.db` tx (under `HostResourceLock`): verify zero live `build_slot_leases` exist for `owner_token = tok`, then idempotently delete `host_resource_allocations` for `tok` -> `COMMIT`.
  3. Delete Git refs + `work_path` -> `state.db` tx: release project slot allocations, insert immutable `deleted_workspaces` audit row, delete `workspaces` row, mark `op` `committed` -> `COMMIT`.
- **`exec`**: acquires/releases `build_slot_leases` keyed by `owner_token = tok` in `resources.db` under `RepoNodeLock -> HostResourceLock` (strictly checking workspace `state == 'ready'` and no blocking op first).
- **`sys doctor --repair`**:
  - Dead `create` op: release `tok` from `resources.db` (idempotent), release project slot allocations, clean up `creating` workspace, mark op repaired.
  - Dead `rm` op: idempotently release `tok` from `resources.db`, finish ref/dir cleanup, release project slot allocations, record `deleted_workspaces`, mark op repaired.

---

## 5. `PreToolUse` Path-Remapping Guardrail Rules for `work_inside_host`

Because `work_path = <repo>/.metafs/nodes/<id>/work` now lies **inside** `host_root`, path evaluation must enforce strict prefix precedence (modeled in [`specs/tla/MetaFSPreToolJail.tla`](../specs/tla/MetaFSPreToolJail.tla) with toggle `BlockHostMetafsInternal`):

1. Host `.git` (lexical and symlink-resolved) -> **DENY** (read & write).
2. Own `work_path` (lexical and symlink-resolved, incl. dangling symlinks) -> **ALLOW** (read & write; symlinks resolving outside own `workReal` -> **DENY**).
3. Own `runtime/<node_id>` (read-only only, e.g., `bindings.json`) -> **ALLOW** read, **DENY** write.
4. Any other path inside `<host_root>/.metafs/**` (`state.db*`, `locks/`, `nodes/<other>`, `nodes/.git`, `.metafs/.git`, `ephemeral/`, `warm/`, other `runtime/`) -> **HARD DENY** (never remapped into `work/.metafs/...`), both for file tools, `mcp_agy-fast`, and shell commands.
5. Remaining `host_root` paths -> remap to `work_path` + post-remap symlink re-verification (unchanged from `v1.0.0`).
6. External paths outside `host_root` -> **DENY** write, read-only checked against `~/.metafs/resources.db*` and `~/.metafs/state.db*`.

*(Honest boundary remains unchanged: ergonomic harness-layer path-remapping and anti-footgun guardrail for trusted collaborating agents — not an OS kernel sandbox; run untrusted code in a container or VM.)*
