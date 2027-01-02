# MetaFS JSON Schema v2 (Frozen — `CLI v2` / `v2.1.2`)

`schema_version` is frozen at `2`. All `--json` responses emit **exact single-line JSON** to `stdout` matching either the success envelope or the error envelope below (exception: non-`--dry-run` `metafs exec` streams child stdout/stderr and preserves the child exit code `0–255` directly).

> **Scope note (`v2.1.2`)**: Symmetrical four-dimensional orthogonal domain model on a CoW storage substrate — **Isolation ↔ `Workspace` (incl. Snapshot DAG)**, **Cache ↔ `WarmDir`**, **Resource ↔ `Slot & Lease` (incl. `HostEnvelope` & `domain_id`)**, and **Trajectory ↔ `Step`** (Markov causal ledger + `(state_digest, seeds_digest, git_shim, exact argv)` verification equivalence & failure revocation + active closed-loop push: `metafs log`, `here.seeds_digest`, `here.verified_commands`, `here.failed_at_digest` / `ZERO_PROGRESS_RETRY`, `here.cost_priors`). Hard cut to `CLI v2` (`28` operational commands + `version`) — zero `v1` aliases, zero `DEPRECATED` shims, zero language adapters (`src/adapter/*`), zero compiler-specific PATH shims, and zero shell hooks in `.metafs.json`. `plugins/metafs/` ships a shared stdio MCP wrapper (`metafs_overview`, `metafs_prepare_worker`, `metafs_studio` + 3 app-only Studio tools) over `CLI v2 --json`. Two-plane local storage (`<repo>/.metafs/` + `~/.metafs/resources.db`), project `state.db` `PRAGMA user_version = 5` (with additive `steps` [incl. `verify_key`] and `resource_locks` tables, plus zero-write in-memory heap-SHM `metafs-ro-wal` VFS for `--dry-run` and read-only queries), host `resources.db` `PRAGMA user_version = 1` (with additive `resource_locks`, `slot_key`, and `domain_id` columns), and declarative `.metafs.json` `"slots"`, `"resources"`, `"exclude_dirs"`, and `"warm_dirs"` are all served under `schema_version = 2`. For internal storage, domain model, and verification architecture, see [`docs/internal/ARCHITECTURE.md`](internal/ARCHITECTURE.md).

## Envelopes

### Success Envelope

```json
{
  "ok": true,
  "schema_version": 2,
  "command": "<canonical_v2_command>",
  "op_id": "<op_... | null>",
  "dry_run": false,
  "data": { ... },
  "effects": {
    "snapshots_created": [],
    "refs_written": [],
    "refs_deleted": [],
    "workspaces_mutated": [],
    "facets_touched": [],
    "runtime_paths": [],
    "degradations": []
  },
  "warnings": ["..."]
}
```

### Error Envelope

```json
{
  "ok": false,
  "schema_version": 2,
  "command": "<canonical_v2_command>",
  "op_id": "<op_... | null>",
  "dry_run": false,
  "error": {
    "code": "<UPPER_SNAKE_CODE>",
    "message": "<human-readable detail>",
    "retryable": false,
    "hint": "<actionable hint or empty string>"
  },
  "effects": null,
  "warnings": ["..."]
}
```

### Envelope Rules

| Command class | `op_id` | `dry_run` | `effects` |
| --- | --- | --- | --- |
| Mutating commands (live) | `op_journal.op_id` (`string`) | `false` | Full `Effects` object |
| `pin`, `unpin` (live) | `null` *(pure Git atomic CAS; zero `NodeLock`, zero `op_journal` write)* | `false` | Full `Effects` object (`refs_written` / `refs_deleted`) |
| Mutating / `pin` / `unpin` (`--dry-run`) | `null` | `true` | Full `Effects` object **isomorphic** to live execution (predicted snapshots, refs, mutations, facets, runtime paths, degradations) |
| Read-only commands (`ls`, `show`, `diff`, `refs`, `leases`, `ops`, `env`, `log`, `status`, `version`) | `null` | `false` | `null` |
| Any error response | `op_id` if an op was created, else `null` | request value | `null` |

Canonical `command` values match the v2 verb (including `"log"`, `"sys init"`, `"sys doctor"`, `"sys gc"`, `"sys pool init"`, `"sys warm"`, `"sys lease revoke"`, `"sys resources ls"`, `"sys resources release"`, and `"version"` for `--version --json`).

### Dispatcher Fallback Guarantee

For all `--json` commands except non-`--dry-run` `metafs exec`, if a command exits non-zero without writing any bytes to `stdout`, the dispatcher emits:

```json
{"ok":false,"schema_version":2,"command":"<command>","op_id":null,"dry_run":false,"error":{"code":"INTERNAL_ERROR","message":"command failed without emitting structured error","retryable":false,"hint":""},"effects":null,"warnings":[]}
```

## `effects` Object Schema

```ts
type Effects = {
  snapshots_created: Array<{
    sha: string;          // 40-hex commit SHA
    node_id: string;      // "ws_..."
    seq: number;          // 0 for dirty host base, >= 1 for snap
    kind: "base" | "snap";
    reason: "explicit" | "auto_snap_source" | "snap_first" | "try_pre_snap" | "dirty_host_base";
  }>;
  refs_written: Array<{
    ref: string;          // e.g. "refs/metafs/nodes/<id>/head", ".../cursor", ".../cursor-next", "refs/metafs/pins/<name>"
    old_sha: string | null; // null when newly created
    new_sha: string;      // 40-hex SHA
  }>;
  refs_deleted: Array<{
    ref: string;
    old_sha: string;      // 40-hex SHA
  }>;
  workspaces_mutated: Array<{
    node_id: string;
    name: string;
    action: "created" | "snapped" | "restored" | "exported" | "deleted" | "state_changed";
  }>;
  facets_touched: Array<
    "versioned" | "seed" | "local_ignored" | "ephemeral" | "runtime" | "binding_files" | "git_refs"
  >;
  runtime_paths: string[]; // absolute paths touched (work/, ephemeral/, runtime/, index, ro-gitdir/)
  degradations: Array<{
    code: string;         // e.g. "BORN_DIRTY", "COPY_FALLBACK", "RO_GITDIR_STALE", "RO_GITDIR_UNAVAILABLE", "LOCAL_RESOURCE_POOL_FALLBACK", "CURSOR_CLEANUP_FAILED", "CURSOR_NEXT_CLEANUP_FAILED"
    message: string;
  }>;
};
```

- `ro-gitdir/` is included in `runtime_paths` whenever `create`, `snap`, or `restore` refreshes `<node_dir>/ro-gitdir/`; failures record `RO_GITDIR_STALE` or `RO_GITDIR_UNAVAILABLE` in `degradations` without failing the primary mutation.
- `facets_touched` includes `"local_ignored"` on `restore --clean-ignored` and `"ephemeral"` on `restore --clean-build` / `create --copy-build-cache`.

## Shared Types

### `BindingsObject`

Emitted on `create`, `fork`, `show <ws>`, and `status` (`null` for legacy `slot == null` nodes). Cross-workspace unique logical slot allocation — **NOT** an OS kernel port reservation.

- `slot`: `integer` (smallest free non-negative integer per repo; never inherited from parent)
- `namespace`: `string` (`"ws_<slot>"`)
- `port_pool`: `{ base: integer, stride: integer }`
- `port_base`: `integer` (`pool.base + slot * pool.stride`)
- `runtime_dir`: `string` (`<repo>/.metafs/runtime/<node_id>`)
- `bindings_file`: `string` (`<runtime_dir>/bindings.json`, mode `0444`)
- `env_file`: `string` (`<runtime_dir>/bindings.env`, mode `0444`)
- `ports`: `Record<string, { value: integer, probe: "free" | "in_use" | "probe_error" }>`
- `dirs`: `Record<string, string>`
- `shared`: `Record<string, { path: string, mode: "ro" | "rw" }>`
- `env`: `Record<string, string>`
- `slots`: `Record<string, string>` (resolved flat `key:value` map from `.metafs.json` `"slots"`)

### `NodeState`

`"creating" | "ready" | "deleting" | "corrupted"` (no `"pruned"` tombstone state; deleted workspaces move to `deleted_workspaces` audit rows and become `"absent"`).

## `.metafs.json`, `.metafs/config.json`, `exclude_dirs`, `warm_dirs`, `resources`, `min_free_disk_mb`, `build.warm_max_mb`, and `git_shim`

Configuration loads in two layers unless `--config <path>` is passed explicitly (both layers fail closed on invalid JSON, unknown keys, or legacy `"adapters"` -> `CONFIG_V1_ADAPTERS_REMOVED`):
1. `<repo>/.metafs.json` (optional, committed, team-shared).
2. `<repo>/.metafs/config.json` (optional, gitignored, machine-local private overrides merged onto `.metafs.json`; object sections `paths`, `build`, `resources`, `bindings`, and `slots` deep-merge cleanly while individual `slots.<name>` and `bindings.shared.<name>` entries replace atomically).

- `version`: `1 | 2` (default `2`).
- `exclude_dirs`: `string[]` (declarative ephemeral build directories excluded from CoW clone/diff/snap).
- `warm_dirs`: `Array<{ path: string, exclude?: string[], max_mb?: integer }>` (declarative CoW warm cache snapshots stored outside `work/` under `.metafs/warm/dirs/<slug>/{data, manifest.json}`, `schema_version = 4`; symlink ancestors/leaves rejected fail-closed; seeded on `create`, atomically lazy-seeded before pooled `exec`, auto-harvested after clean exit `0`; `exclude` also applies during `--copy-build-cache`).
- `resources`: `Record<string, integer>` (dynamic lock capacities for `--lock <name>[:count]`; default capacity `1` for undeclared lock names).
- `build.warm_max_mb`: `integer` (default `4096`; `0` disables warm cache pruning and LRU bucket eviction under `.metafs/warm/dirs/*`).
- `min_free_disk_mb`: `integer` (default `512`; `0` disables the `statfs` floor check on `create` / `fork`; below floor returns exit `5` / `DISK_SPACE_LOW`).
- `git_shim`: `"off" | "readonly"` (default `"off"`; overridable per invocation with `--git-shim=readonly|off`).
  - Under `"readonly"`, `env`/`exec` prepend `<repo>/.metafs/shims/readonly` to `PATH`, scrub ambient `GIT_*` / `METAFS_GIT_SHIM_*` / `PAGER` / `MANPAGER` / `BROWSER` / `LESSOPEN` / `LESSCLOSE`, pin `--no-pager` / `--no-optional-locks` / `-c core.hooksPath=/dev/null` / `-c core.fsmonitor=false` / `-c core.pager=cat` / `-c diff.autoRefreshIndex=false`, and point `METAFS_GIT_SHIM_GIT_DIR` at canonical `<node_dir>/ro-gitdir` (dir `0755`, detached `HEAD` + canonical `commondir` files `0444`, **never** a GC root, **never** registered in `.git/worktrees/`).
  - `common_git_dir` is resolved dynamically via pure-Zig `<git_dir>/commondir` + `realPath` (0 subprocesses) with `git rev-parse --path-format=absolute --git-common-dir` fallback; `repos` has **no** `common_git_dir_path` column.
  - Enforces a fail-closed 24-subcommand read-only allowlist (`status`, `diff`, `log`, `show`, `rev-parse`, `ls-files`, `ls-tree`, `cat-file`, `for-each-ref`, `grep`, `blame`, `shortlog`, `describe`, `name-rev`, `check-ignore`, `check-attr`, `merge-base`, `rev-list`, `diff-tree`, `diff-index`, `diff-files`, `var`, `version`, plus read-only `branch` inspection) + all-arg dangerous-option-prefix denylist (`--output`, `--ext-diff`, `--textconv`, `--filters`, `--no-index`, `-O`, `--open-files-in-pager`, `--dirty`, `--broken`, `--git-dir`, `--work-tree`, `--exec-path`, mutating `-c` keys, out-of-worktree `-C`); blocked commands/flags and missing/corrupt `ro-gitdir` fail closed with **exit `126`** (never falling back to host `repo.git_dir_path`). Host/global `.gitattributes` `filter.<driver>.clean`/`.smudge` remain outside the shim rewrite boundary.
- `bindings`: optional declarative block:
  - `port_pool`: `{ base: integer (>= 1024, default 20000), stride: integer (>= 1, default 16) }` (`METAFS_PORT_BASE = base + slot * stride`).
  - `ports`: `string[]` (`ports.len <= stride`; allocated ports `port_base + i <= 65535`).
  - `dirs`: `string[]` (exclusive dirs under `runtime/<node_id>/<name>`, deleted on `rm`; `"bindings.json"` and `"bindings.env"` forbidden).
  - `shared`: `Record<string, { path: string, mode?: "ro" | "rw" }>` (default `"ro"`; never touched on `rm`).
  - `env`: `Record<string, string>` (allowed placeholders only: `${slot}`, `${namespace}`, `${ws_name}`, `${node_id}`, `${work_dir}`, `${ports.<name>}`, `${dirs.<name>}`, `${shared.<name>}`; keys starting with `METAFS_` / `GIT_`, equal to `PATH`, or owned by MetaFS or git-shim are skipped with a warning).
- `slots`: optional declarative `key:value` map (`pool`, `port`, `template`, `const`; resolved into `BindingsObject.slots`, `runtime/<node_id>/bindings.{json,env}`, and `METAFS_SLOT_<UPPER_KEY>` env vars; see [`docs/internal/ARCHITECTURE.md`](internal/ARCHITECTURE.md)).

## Hard Cut: Removed `CLI v1` Commands & Flags

Zero v1 aliases, zero `DEPRECATED` shims, zero `METAFS_DISABLE_V1_ALIASES`. All removed forms fail immediately with **exit `2`**:

| Removed v1 form | Error code | Required `v2` replacement |
| --- | --- | --- |
| `list`, `tree` | `CLI_V1_REMOVED` | `ls [--deleted]` / `refs` |
| `checkpoint` | `CLI_V1_REMOVED` | `snap <ws> -m <msg>` |
| `commit` | `CLI_V1_REMOVED` | `export <ws\|snapshot> --branch <name> -m <msg> [--onto head\|base]` |
| `rollback` | `CLI_V1_REMOVED` | `restore <ws> <snapshot> [--discard-changes\|--snap-first] [--clean-build] [--clean-ignored]` |
| `init`, `doctor`, `gc`, `warm`, `pool` | `CLI_V1_REMOVED` | `sys init`, `sys doctor`, `sys gc`, `sys warm`, `sys pool init` |
| `--force` *(any command)* | `FORCE_FLAG_REMOVED` | `--overwrite-ref` (`export`/`pin`) or `--discard-unexported` (`rm`) |
| `fork --at <sel>` | `CLI_V1_REMOVED` | `create <child> --from <parent>@<sel> [--seeds <tree>\|none]` |
| `diff <ws> --against <sel>` | `CLI_V1_REMOVED` | `diff <ws>@<sel>..<ws>` |
| `gc --purge-tombstones` | `CLI_V1_REMOVED` | Tombstone-free in v2; use `rm` and `sys gc [--purge-warm-cache]` |
| `doctor --revoke-lease <id>` | `CLI_V1_REMOVED` | `sys lease revoke <slot_id> --ack-unsafe` |

## Exit Codes (`0–6`) & Complete Error-Code Catalog

Standard commands emit exit codes `0–6`. Non-`--dry-run` `metafs exec` and `metafs try` propagate child exit codes (`0–255`).

| Exit | Category | Error Codes |
| --- | --- | --- |
| `0` | `ok` | Command succeeded |
| `1` | `general_error` | `INTERNAL_ERROR`, `INTERNAL_INVARIANT_VIOLATION`, `ENV_REQUIRED`, `BARRIER_FAILED`, `DB_OPEN_FAILED`, `DB_QUERY_FAILED`, `DB_INSERT_FAILED`, `DB_TX_FAILED`, `DB_COMMIT_FAILED`, `LOCK_FAILED`, `JOURNAL_FAILED`, `CLONE_FAILED`, `MKDIR_FAILED`, `REMOVE_FAILED`, `REALPATH_FAILED`, `PATH_FAILED`, `FS_PROBE_FAILED`, `CONFIG_READ_FAILED`, `POLICY_LOAD_FAILED`, `BINDINGS_FAILED`, `BINDINGS_MATERIALIZE_FAILED`, `IMAGE_CREATE_FAILED`, `IMAGE_PUBLISH_FAILED`, `TRUNCATE_FAILED`, `MKFS_FAILED`, `OOM` |
| `2` | `usage_or_config` | `INVALID_ARGUMENT`, `CLI_V1_REMOVED`, `FORCE_FLAG_REMOVED`, `INVALID_NAME`, `INVALID_CONFIG`, `CONFIG_V1_ADAPTERS_REMOVED`, `NO_WARM_DIRS_CONFIGURED`, `LOCK_EXCEEDS_CAPACITY`, `INVALID_SELECTOR`, `INVALID_REF`, `INVALID_PATH`, `SEEDS_FLAG_REQUIRED`, `MUTUALLY_EXCLUSIVE_FLAGS`, `ACK_UNSAFE_REQUIRED`, `FORK_ONTO_BASE_FORBIDDEN`, `POOL_LINUX_ONLY`, `UNTRUSTED_PARENT_DIR`, `SYMLINK_ESCAPE` |
| `3` | `state_conflict` | `TARGET_NOT_FOUND`, `SEED_SOURCE_DELETED`, `SNAPSHOT_NOT_FOUND`, `PIN_NOT_FOUND`, `NAME_CONFLICT`, `REPO_NOT_INITIALIZED`, `INVALID_STATE`, `DIRTY_WORKTREE`, `SOURCE_DIRTY`, `BORN_DIRTY`, `UNEXPORTED_CHANGES`, `ACTIVE_LEASE`, `NESTED_POOLED_EXEC`, `NODE_BUSY`, `LEASE_NOT_FOUND`, `LOCK_NOT_FOUND`, `SLOT_RESOURCE_EXHAUSTED`, `UNSUPPORTED_LEGACY_SCHEMA`, `UNSUPPORTED_FUTURE_SCHEMA`, `MISSING_BASE`, `MISSING_INDEX`, `POOL_IMAGE_EXISTS`, `POOL_DIR_NOT_EMPTY`, `POOL_IMAGE_TAMPERED` |
| `4` | `git_conflict` | `NOT_A_GIT_REPO`, `NO_HOST_HEAD`, `NESTED_GIT_UNSUPPORTED`, `SUBMODULE_GITLINK_UNSUPPORTED`, `CANNOT_OVERWRITE_HOST_HEAD`, `CHECKED_OUT_BRANCH_CONFLICT`, `SYMBOLIC_REF_FORBIDDEN`, `DIRTY_HOST_ONTO_REQUIRED`, `EXPORT_MERGE_CONFLICT`, `REF_NOT_FAST_FORWARD`, `REF_CAS_CONFLICT`, `INVALID_EXPORT_NAMESPACE`, `AMBIGUOUS_SHA`, `OBJECT_PRUNED`, `CACHE_TRAILER_MISMATCH` *(diagnostic)*, `DUPLICATE_SEQ_CONFLICT`, `GIT_FAILED` |
| `5` | `env_missing` | `EXDEV_CROSS_FS`, `DISK_SPACE_LOW`, `CACHE_TOOL_MISSING`, `MKFS_TOOL_MISSING`, `MOUNT_PERMISSION_REQUIRED` |
| `6` | `slot_timeout` | `SLOT_TIMEOUT`, `LOCK_TIMEOUT` |

### Key `v2` Error Codes

| Code | Exit | Retryable | Meaning |
| --- | --- | --- | --- |
| `INVALID_ARGUMENT` | `2` | `false` | Default CLI v2 parse error for missing/malformed arguments or unknown flags |
| `CLI_V1_REMOVED` | `2` | `false` | Removed v1 command or flag (`hint` gives exact v2 replacement) |
| `FORCE_FLAG_REMOVED` | `2` | `false` | `--force` removed; use `--overwrite-ref` or `--discard-unexported` |
| `INVALID_NAME` | `2` | `false` | Workspace name violates rules (`1..128`, forbids `host`, `none`, `.`, `..`, `@`, `..`, `:`, `/`, `\`, whitespace, controls, NUL, 40-hex lowercase SHA) |
| `INVALID_SELECTOR` | `2` | `false` | Bad `<sel>` (e.g. `<git-rev>` on non-host tree, `host@base`, `host@tip`, malformed `ckpt-N`) |
| `SEEDS_FLAG_REQUIRED` | `2` | `false` | `create --from pin:<name>` or `<sha>` missing explicit `--seeds <tree>\|none` |
| `MUTUALLY_EXCLUSIVE_FLAGS` | `2` | `false` | Conflicting flags supplied (e.g. `restore --discard-changes --snap-first`) |
| `ACK_UNSAFE_REQUIRED` | `2` | `false` | `sys lease revoke <slot_id>` refused without `--ack-unsafe` |
| `FORK_ONTO_BASE_FORBIDDEN` | `2` | `false` | Forked workspace (`origin_kind == "workspace"`) must flatten onto `public_base_sha`; `--onto base` is forbidden |
| `UNTRUSTED_PARENT_DIR` | `2` | `false` | `sys pool init` parent/mount directory ownership or sticky-bit trust check failed |
| `SEED_SOURCE_DELETED` | `3` | `false` | Default or explicit seed source workspace no longer exists (no silent fallback) |
| `DIRTY_WORKTREE` | `3` | `false` | `restore` refused due to tracked, staged, or untracked non-ignored changes without `--discard-changes` or `--snap-first` |
| `SOURCE_DIRTY` | `3` | `false` | `create --from <tree> --no-snap-source` refused because source is dirty |
| `BORN_DIRTY` | `3` | `true` | `create --require-clean` aborted because source mutated during clone window |
| `UNEXPORTED_CHANGES` | `3` | `false` | `rm` refused because `export_fresh == false` without `--discard-unexported` |
| `ACTIVE_LEASE` | `3` | `true` | `alive` or `indeterminate` build lease blocks `rm` / `restore` (renamed from v1 `ACTIVE_BUILD_LEASE`) |
| `NESTED_POOLED_EXEC` | `3` | `false` | Pooled `exec` called while `METAFS_LEASE_MODE=pooled` (use `--no-slot` for outer sessions) |
| `NODE_BUSY` | `3` | `true` | Pending or `needs_doctor` op in `op_journal` blocks mutation / `exec` / `warm` |
| `SLOT_RESOURCE_EXHAUSTED` | `3` | `false` | Finite project/host `slots` pool or port range (`20000–29999`) is full |
| `UNSUPPORTED_LEGACY_SCHEMA` | `3` | `false` | Pre-v1.0 `state.db` schema (`user_version < 5` or legacy tables present) is unsupported; remove `<repo>/.metafs/state.db` and re-run `metafs sys init` |
| `POOL_IMAGE_TAMPERED` | `3` | `false` | Staged or published loopback pool image `(st_dev, st_ino)` identity changed before `mkfs`, publish, or `mount` |
| `DIRTY_HOST_ONTO_REQUIRED` | `4` | `false` | Workspace created from a dirty host requires explicit `--onto head` or `--onto base` on `export` |
| `EXPORT_MERGE_CONFLICT` | `4` | `false` | 3-way object-DB merge onto diverged live `HEAD` (`export --onto head`) conflicted; `message` lists conflicting paths and `hint` guides `--onto base` / birth-base export or conflict resolution |
| `DISK_SPACE_LOW` | `5` | `false` | Free volume space on `ws_root` below `min_free_disk_mb` |
| `MOUNT_PERMISSION_REQUIRED` | `5` | `false` | Pool image formatted, but `mount -o loop` failed due to missing `CAP_SYS_ADMIN`/root or loop device support |
| `SLOT_TIMEOUT` | `6` | `true` | Pooled build-slot Rejection Receipt reporting live `used/global_max` jobs, `HostEnvelope` (`source`, `cpus`, `avail_mb/max_ram_mb`, `low_mem_throttled`), and `oldest_holder=(age_ms,scope=same_repo\|foreign)` |
| `LOCK_TIMEOUT` | `6` | `true` | Dynamic `--lock` wait timed out; reports active lock holder count and guides `metafs leases --json` or `--lock-wait-timeout <S>` |
| `REALPATH_FAILED` | `1` | `false` | Canonical path resolution (`realpath`) failed for repository root, `git_dir`, or `ws_root` |
| `BARRIER_FAILED` | `1` | `false` | `sys init` failed to install the two-layer `.git` barrier under `<repo>/.metafs/` or update `.git/info/exclude` |
| `FS_PROBE_FAILED` | `1` | `false` | Filesystem capability or same-FS probe failed |
| `JOURNAL_FAILED` | `1` | `true`/`false` | Failed to insert or finalize an `op_journal` entry |
| `INTERNAL_INVARIANT_VIOLATION` | `1` | `false` | Fail-closed runtime verification check rejected an illegal `op_journal` step/status transition or malformed op payload |
| `REMOVE_FAILED` | `1` | `true` | Failed to safely remove workspace directories during `rm` |
| `UNSUPPORTED_FUTURE_SCHEMA` | `3` | `false` | `state.db` `PRAGMA user_version > 5` rejected (host `resources.db` uses `PRAGMA user_version = 1`; `sqlite.Error.UnsupportedFutureSchema` mapped to exit `3` by `emitOpenHomeDbError`) |
| `CACHE_TRAILER_MISMATCH` | `4` | `false` | Diagnostic: commit claiming `MetaFS-Node == node_id` has missing/malformed `MetaFS-Seq` or `MetaFS-Kind` trailer (foreign `MetaFS-Node` and non-MetaFS commits never trigger this) |
| `DUPLICATE_SEQ_CONFLICT` | `4` | `false` | Two distinct commit SHAs claim the same `(MetaFS-Node, MetaFS-Seq)` during cache rebuild |

*(Degradation codes emitted in `effects.degradations[]`: `BORN_DIRTY`, `COPY_FALLBACK`, `RO_GITDIR_STALE`, `RO_GITDIR_UNAVAILABLE`, `LOCAL_RESOURCE_POOL_FALLBACK`, `CURSOR_CLEANUP_FAILED`, `CURSOR_NEXT_CLEANUP_FAILED`. When `--git-shim=readonly` cannot resolve a valid `ro-gitdir`, `env`/`exec` fail closed with `INTERNAL_ERROR` and inside the shim subprocess with exit `126` — never falling back to host `repo.git_dir_path`.)*

---

## Command `data` Schemas (28 CLI v2 Commands + `--version`)

### Version

#### `version` (`metafs --version --json`)
Read-only (`op_id: null`, `effects: null`).
- `version`: `string` (`"2.1.2"`)
- `git_commit`: `string` (12-char short SHA or `"unknown"`)
- `zig_version`: `string`
- `sqlite_version`: `string`

### A. 8 Mutating Primitives

#### 1. `create` (`metafs create <name> [--from <tree|snapshot>] [--seeds <tree|none>] [--no-snap-source] [--require-clean] [--copy-build-cache] [--config <path>] [--exclude <pat>] [--allow-cross-fs-copy] [--dry-run] --json`)
- `node_id`: `string` (`"ws_<16 hex>"`)
- `name`: `string`
- `state`: `"ready"` *(on `--dry-run`: `"ready"` predicted)*
- `backend_used`: `"clonefile" | "ficlone" | "btrfs_subvol" | "copy_fallback"`
- `work_path`: `string`
- `base_commit_sha`: `string` (40-hex)
- `cursor_commit_sha`: `string` (40-hex)
- `public_base_sha`: `string | null` (40-hex)
- `origin_commit_sha`: `string | null` (40-hex)
- `origin_kind`: `"host" | "workspace" | "snapshot" | "pin"`
- `origin_source_node_id`: `string | null` *(non-FK audit)*
- `origin_source_name`: `string | null` *(non-FK audit)*
- `next_seq`: `integer` (`1`)
- `born_dirty`: `boolean`
- `host_dirty_state`: `"clean" | "dirty" | "merging" | "rebasing"`
- `seed_source`: `string | null` (`"host" | "<ws>" | "id:<id>" | "none"`)
- `seed_files_count`: `integer`
- `copied_build_dirs`: `string[]`
- `warm_cache`: `Array<{ path: string, status: "hit" | "miss" | "skipped" | "error", reason: string, size_bytes: integer, age_ms: integer }>` *(populated identically on `--dry-run`)*
- `bindings`: `BindingsObject`
- `duration_ms`: `integer`

`effects`: records `auto_snap_source` or `dirty_host_base` snapshot if created, `base` ref write, `created` (plus `snapped` if source auto-snapped) in `workspaces_mutated`, touched facets, `runtime_paths` (incl. `ro-gitdir/` when refreshed), and `BORN_DIRTY` / `COPY_FALLBACK` / `RO_GITDIR_*` in `degradations`.

#### 2. `snap` (`metafs snap <ws> -m <msg> [--dry-run] --json`)
- `node_id`: `string`
- `name`: `string`
- `seq`: `integer` (`>= 1` on new snap; current cursor seq if `unchanged`)
- `git_commit_sha`: `string` (40-hex)
- `git_ref`: `string` (`"refs/metafs/nodes/<node_id>/head"`)
- `branch_ref_written`: `string | null` (`"refs/metafs/nodes/<node_id>/branch/<old_seq>"` on divergence)
- `files_changed`: `integer`
- `unchanged`: `boolean`
- `next_seq`: `integer`
- `tier`: `"tier0_clean" | "tier1_inplace" | "tier2_incremental" | "tier3_slow_fallback"`

#### 3. `restore` (`metafs restore <ws> <snapshot> [--discard-changes | --snap-first] [--clean-build] [--clean-ignored] [--dry-run] --json`)
- `node_id`: `string`
- `name`: `string`
- `target_commit_sha`: `string` (40-hex)
- `external_snapshot`: `boolean` (`true` when `cursor` / transient `cursor-next` 6-step protocol applies)
- `build_generation`: `integer` *(predicted next value on `--dry-run`)*
- `pre_snap_sha`: `string | null` *(populated when `--snap-first` ran)*
- `pre_snap_seq`: `integer | null`
- `tracked_restored`: `integer`
- `tracked_deleted`: `integer`
- `seeds_preserved`: `integer`
- `local_ignored_preserved`: `integer`
- `local_ignored_deleted`: `integer` *(non-zero only with `--clean-ignored`)*
- `ephemeral_preserved`: `integer`
- `ephemeral_deleted`: `integer` *(non-zero only with `--clean-build`)*
- `untracked_deleted`: `integer` *(non-zero only with `--discard-changes`)*
- `bumped_mtime_ns`: `integer`

#### 4. `export` (`metafs export <ws|snapshot> --branch <name> -m <msg> [--onto head|base] [--overwrite-ref] [--allow-branch-namespace] [--dry-run] --json`)
Accepts either a live workspace `<ws>` (uses live `host_head`, `public_base_sha`, and `base_commit_sha`, updating `last_export_*` and recording an `act: "export"` `Step`) or an immutable `<snapshot>` (zero `NodeLock`, zero workspace mutation).
- **Stacked-fork auto-promotion**: when a forked workspace's base tree equals `tree(live_head)` (parent already exported and fast-forwarded onto host `HEAD`) or equals its origin workspace's `last_export_tree_sha`, `export` auto-promotes `parent_sha` to `live_head` / `origin.last_export_sha` with `flattened_fork: false` (lossless fast-forward).
- **Safe 3-way `--onto head` merge**: when `--onto head` is explicitly requested and live host `HEAD` has diverged from `public_base_sha` / `base_commit_sha`, `export` performs a pure object-DB 3-way merge (`git merge-tree`) onto live `HEAD` without touching host working tree/index or reverting sibling commits; conflicting paths fail closed with exit `4` / `EXPORT_MERGE_CONFLICT`.
- `source_kind`: `"workspace" | "snapshot"`
- `node_id`: `string | null` *(`null` when exporting a bare `<sha>` or `pin:<name>` snapshot not bound to a live workspace)*
- `source_commit_sha`: `string | null` (40-hex when `source_kind == "snapshot"`, else `null` or cursor)
- `branch_ref`: `string` (full ref e.g. `"refs/heads/metafs/<name>"`)
- `onto`: `"head" | "base"`
- `commit_sha`: `string | null` (`null` on `--dry-run`)
- `tree_sha`: `string | null` (`null` on `--dry-run`)
- `parent_sha`: `string | null` (`null` on `--dry-run`)
- `flattened_fork`: `boolean`
- `includes_host_dirty`: `boolean`
- `overwrote_ref`: `boolean`

#### 5. `rm` (`metafs rm <ws> [--discard-unexported] [--dry-run] --json`)
O(1) single-lock deletion; immediately releases `name` and `slot`.
- `node_id`: `string`
- `name`: `string`
- `state`: `"absent"` *(on `--dry-run`: `"absent"` predicted; never `"pruned"`)*
- `discarded_unexported`: `boolean`
- `slot_released`: `integer | null`
- `refs_deleted_count`: `integer`
- `deleted_at_ms`: `integer | null` (`null` on `--dry-run`)

#### 6. `pin` (`metafs pin <snapshot> <name> [--overwrite-ref] [--dry-run] --json`)
Pure Git atomic CAS (`op_id: null`).
- `pin_name`: `string`
- `pin_ref`: `string` (`"refs/metafs/pins/<name>"`)
- `target_commit_sha`: `string` (40-hex)
- `old_commit_sha`: `string | null`
- `overwrote_ref`: `boolean`

#### 7. `unpin` (`metafs unpin <name> [--dry-run] --json`)
Pure Git atomic CAS (`op_id: null`).
- `pin_name`: `string`
- `pin_ref`: `string` (`"refs/metafs/pins/<name>"`)
- `deleted_commit_sha`: `string` (40-hex)

#### 8. `exec` (`metafs exec <ws> [--jobs N] [--no-slot] [--lock <name>[:count]] [--lock-wait-timeout S] [--slot-wait-timeout S] [--git-shim=readonly|off] [--dry-run] --json -- <cmd...>`)
- **Live (`dry_run: false`)**: passes child `stdout`, `stderr`, and exit code (`0–255`) directly. Injects `METAFS_LEASE_MODE` (`"pooled" | "unpooled"`), `METAFS_LEASE_ID`, universal build-job env vars (`METAFS_BUILD_JOBS`, `CARGO_BUILD_JOBS`, `CMAKE_BUILD_PARALLEL_LEVEL`, `MAKEFLAGS`), canonical alphabetical `METAFS_LOCKS`, binding vars, and (when `git_shim == "readonly"`) `METAFS_GIT_SHIM_*` pointing at canonical `<node_dir>/ro-gitdir` (lazily refreshed under `NodeLock(ws)` strictly before acquiring `BuildSlotsLock`). Pooled `exec` inside `METAFS_LEASE_MODE=pooled` fails with exit `3` / `NESTED_POOLED_EXEC`.
- **Dry-run (`--dry-run --json`)**:
  - `node_id`: `string`
  - `name`: `string`
  - `build_jobs`: `integer`
  - `no_slot`: `boolean`
  - `lease_mode`: `"pooled" | "unpooled"`
  - `git_shim`: `"off" | "readonly"`
  - `ro_gitdir`: `string | null`
  - `command`: `string`
  - `argv`: `string[]`

### B. 8 Read-Only Observations (`op_id: null`, `effects: null`)

#### 9. `ls` (`metafs ls [--deleted] --json`)
- `repo_id`: `string`
- `include_deleted`: `boolean`
- `workspaces`: `Array<{ node_id: string, name: string, state: NodeState, slot: integer | null, backend_used: string, work_path: string, base_commit_sha: string, cursor_commit_sha: string, public_base_sha: string | null, next_seq: integer, origin_kind: "host"|"workspace"|"snapshot"|"pin", origin_commit_sha: string | null, origin_source_node_id: string | null, origin_source_name: string | null, export_fresh: boolean, last_export_ref: string | null, born_dirty: boolean, host_dirty_state: string, build_generation: integer, slots: Record<string, string> }>`
- `deleted_workspaces`: `Array<{ node_id: string, name: string, origin_kind: "host"|"workspace"|"snapshot"|"pin", origin_commit_sha: string | null, origin_source_node_id: string | null, origin_source_name: string | null, base_commit_sha: string, last_cursor_commit_sha: string | null, last_export_ref: string | null, last_export_sha: string | null, born_dirty: boolean, discarded_unexported: boolean, slot_released: integer | null, created_at_ms: integer, deleted_at_ms: integer, deleted_by_op_id: string | null }>` *(empty `[]` unless `--deleted`)*

#### 10. `show` (`metafs show <ws|snapshot> --json`)
Discriminated by `target_kind`:
- When `target_kind == "workspace"`:
  - `target_kind`: `"workspace"`
  - `node_id`, `name`, `state`, `backend_used`, `work_path`, `index_path`, `ephemeral_root_path: string | null`, `ro_gitdir_path: string`
  - `base_commit_sha`, `cursor_commit_sha`, `public_base_sha: string | null`, `next_seq: integer`, `build_generation: integer`
  - `origin_kind`, `origin_commit_sha: string | null`, `origin_source_node_id: string | null`, `origin_source_name: string | null`
  - `born_dirty: boolean`, `host_dirty_state: string`, `export_fresh: boolean`, `last_export_ref: string | null`, `last_export_sha: string | null`
  - `seed_files_count: integer`, `snapshots_count: integer`, `bindings: BindingsObject | null`, `created_at_ms: integer`, `updated_at_ms: integer`
- When `target_kind == "snapshot"`:
  - `target_kind`: `"snapshot"`
  - `commit_sha`: `string` (40-hex)
  - `tree_sha`: `string` (40-hex)
  - `parent_shas`: `string[]`
  - `message`: `string`
  - `created_at_ms`: `integer`
  - `trailers`: `{ node_id: string | null, seq: integer | null, kind: "base"|"snap"|null, origin: string | null, born_dirty: boolean }`
  - `roots`: `string[]` *(all `refs/metafs/*` pointing at or reaching this commit)*

#### 11. `diff` (`metafs diff <range> [--stat] --json`)
Zero side effects on any external `index` or host `.git/index`. Bare `diff <ws>` ≡ `diff <ws>@base..<ws>`.
- `from`: `{ raw: string, kind: "tree" | "snapshot", commit_sha: string | null, node_id: string | null }`
- `to`: `{ raw: string, kind: "tree" | "snapshot", commit_sha: string | null, node_id: string | null }`
- `quadrant`: `"snap..snap" | "snap..tree" | "tree..snap" | "tree..tree"`
- `files_changed`: `integer`
- `additions`: `integer`
- `deletions`: `integer`
- `has_unmerged`: `boolean`
- `patch`: `string` *(empty `""` when `--stat`)*
- `tier`: `"index_fast_clean" | "index_fast_dirty" | "git_ls_fast" | "slow_fallback"`

#### 12. `refs` (`metafs refs [--node <ws>] [--pins] --json`)
Reads Git `refs/metafs/*` directly (no SQLite `node_git_refs` table).
- `repo_id`: `string`
- `refs`: `Array<{ ref: string, sha: string, kind: "base" | "head" | "branch" | "cursor" | "cursor_next" | "pin", node_id: string | null, seq: integer | null, pin_name: string | null, transient: boolean }>`

#### 13. `leases` (`metafs leases --json`)
Read-only across `~/.metafs/resources.db` and project `<repo>/.metafs/state.db` via `CompositeLeaseView` (deduped across ledgers on `(domain_id, holder_pid, pid_start_time_ms)` and partitioned by kernel `domain_id` so bind-mounted containers never false-reclaim sibling PID namespaces; uses zero-write in-memory heap-SHM `metafs-ro-wal` VFS with `immutable=1` fallback; never creates directories, DBs, or migrates schema).
- `ledger_scope`: `"global" | "repo_fallback" | "composite"`
- `domain_id`: `string` *(kernel boot + PID-namespace domain identifier, e.g. `"<boot_id>:<pid_ns_ino>"` on Linux)*
- `envelope`: `{ source: "cgroup_v2" | "host_os", effective_cpus: integer, max_ram_mb: integer, avail_ram_mb: integer, low_mem_throttled: boolean, cpu_pressure_avg10: number | null, mem_pressure_avg10: number | null, oom_kill_count: integer | null }`
- `global_max_jobs`: `integer`
- `used_pooled_jobs`: `integer`
- `leases`: `Array<{ slot_id: integer, domain_id: string, owner_token: string | null, workspace_name: string | null, holder_pid: integer, holder_pgid: integer, jobs_granted: integer, lease_mode: "pooled" | "unpooled", acquired_at_ms: integer, alive_status: "alive" | "dead" | "indeterminate", ledger: "global" | "repo_local" }>`
- `resource_locks`: `Array<{ lock_id: integer, domain_id: string, resource_name: string, count_granted: integer, capacity_hint: integer, owner_token: string | null, workspace_name: string | null, holder_pid: integer, holder_pgid: integer, acquired_at_ms: integer, alive_status: "alive" | "dead" | "indeterminate", ledger: "global" | "repo_local" }>`

#### 14. `ops` (`metafs ops [--all] [--node <ws>] --json`)
Default returns `status IN ('pending', 'needs_doctor')`; `--all` includes `committed` and `aborted`.
- `repo_id`: `string`
- `include_all`: `boolean`
- `ops`: `Array<{ op_id: string, node_id: string | null, op_type: string, step: string, status: "pending" | "committed" | "aborted" | "needs_doctor", pid: integer, pid_start_time_ms: integer, alive_status: "alive" | "dead" | "indeterminate", started_at_ms: integer, updated_at_ms: integer, error_message: string | null, payload_json: string }>`

#### 15. `env` (`metafs env <ws> [--format dotenv|sh|json] [--jobs N] [--git-shim=readonly|off] --json`)
- `node_id`: `string`
- `name`: `string`
- `build_jobs`: `integer`
- `git_shim`: `"off" | "readonly"`
- `ro_gitdir`: `string | null`
- `env`: `Record<string, string>` *(includes `METAFS_BUILD_JOBS`, `CARGO_BUILD_JOBS`, `CMAKE_BUILD_PARALLEL_LEVEL`, `MAKEFLAGS`)*

#### 16. `log` (`metafs log <ws> [--limit <1..500>] [--json]`)
Read-only causal `Step` lineage across workspace fork history (`op_id: null`, `effects: null`; default `--limit 20`, accepts `<ws>`, `<node_id>`, or `id:<node_id>` for both active and deleted workspaces).
- `target_kind`: `"workspace_log"`
- `node_id`: `string`
- `name`: `string`
- `steps`: `Array<{`
  - `step_id`: `string` (`"step_<16 hex>"`)
  - `node_id`: `string`
  - `workspace_name`: `string | null`
  - `origin_step_id`: `string | null` *(causal parent `step_id` across `create` / `fork`, `<ws>@ckpt-N`, and `pin:<name>`)*
  - `act`: `"create" | "snap" | "restore" | "exec" | "export"`
  - `status`: `"running" | "done" | "lost"`
  - `before_digest`: `string | null` *(40-char `FastStateDigest`: 40-hex Git tree SHA when clean at cursor, or `"dirty:<34-hex>"`)*
  - `after_digest`: `string | null`
  - `snapshot_sha`: `string | null` *(40-hex commit SHA on `create` / `snap` / `restore` / `export`)*
  - `cmd_preview`: `string | null` *(leading `KEY=VAL` assignments redacted as `KEY=***`, truncated to `<= 240` UTF-8 bytes)*
  - `cmd_id`: `string | null` *(16-hex deterministic command fingerprint on `exec`, scoped to `(git_shim, exact argv[])`)*
  - `exit_code`: `integer | null`
  - `term_signal`: `integer | null`
  - `zero_progress_retry`: `boolean` *(`true` when an `exec` step failed deterministically without mutating `state_digest` after an older deterministic failure for the same `(before_digest, cmd_id)` without an intervening green run)*
  - `started_at_ms`: `integer`
  - `ended_at_ms`: `integer | null`
  - `cost`: `{ jobs_granted: integer | null, wait_ms: integer | null, seed_ms: integer | null, run_ms: integer | null, cpu_ms: integer | null, max_proc_rss_mb: integer | null, oom_kills_during: integer | null }`
  - `seed`: `Array<{ path: string, status: string, reason: string }> | null`
`}>`

### C. 3 Sugar Commands (Isomorphic `effects` to Expanded Primitives)

#### 17. `fork` (`metafs fork <a> <b> [flags] [--dry-run] --json`)
Strictly isomorphic to `create <b> --from <a> [flags]`. Identical `data` and `effects` schema as `create` (`command: "fork"`). Rejects removed `--at` with exit `2` / `CLI_V1_REMOVED`.

#### 18. `try` (`metafs try <ws> [-m <msg>] [exec-flags] [--dry-run] -- <cmd...> --json`)
Non-interactive batch only (`SIGINT`/`SIGTERM` waits for child PGID exit and `Lease` release, then auto-runs `restore <ws> <pre_snap> --discard-changes`; caught `SIGINT` exiting `0` preserves `exit_code: 0` without rollback; `SIGKILL` cannot auto-restore and emits `restore_hint`).
- `node_id`: `string`
- `name`: `string`
- `pre_snap_sha`: `string | null` (`null` on `--dry-run`)
- `pre_snap_seq`: `integer | null`
- `exit_code`: `integer | null` (`null` on `--dry-run` or killed by signal)
- `signal`: `string | null` (e.g. `"SIGINT"`, `"SIGTERM"`, `null`)
- `auto_restored`: `boolean`
- `restore_hint`: `string | null` *(non-null manual `metafs restore` command when auto-restore could not run)*
- `command`: `string`
- `argv`: `string[]`

Envelope `effects`: includes `try_pre_snap` in `snapshots_created` (when created) and `restored` in `workspaces_mutated` (when auto-restored).

#### 19. `status` (`metafs status <ws> [--git-shim=readonly|off] --json`)
Read-only (`op_id: null`, `effects: null`, zero `NodeLock` / sidecar writes). Combines `show <ws>` + `diff <ws>@base..<ws> --stat` + active `Lease` + ~2ms `FastStateDigest` Markov `Step` state & closed-loop control signals:
- All fields from `show <ws>` (`target_kind: "workspace"`), plus:
- `active_lease`: `{ slot_id: integer, holder_pid: integer, jobs_granted: integer, lease_mode: "pooled" | "unpooled", ledger: "global" | "repo_local", elapsed_ms: integer } | null`
- `current_tree_sha`: `string`
- `files_changed`: `integer`
- `additions`: `integer`
- `deletions`: `integer`
- `snapshots`: `Array<{ seq: integer, commit_sha: string, parent_commit_sha: string | null, parent_seq: integer | null, kind: "base" | "snap", message: string, files_changed: integer, on_cursor_lineage: boolean }>`
- `here`: `{`
  - `state_digest`: `string` *(40-hex Git tree SHA when clean at cursor, or `"dirty:<34-hex>"` over tracked + non-ignored untracked files; dirty regular files `<= 4 MiB` hash full SHA-256 content alongside executable bit and size)*
  - `seeds_digest`: `string | null` *(64-hex SHA-256 over local `.gitignore`d seed files, symlinks, and directories — excluding `.git`, `.metafs`, and `warm_dirs` / `exclude_dirs` derived caches; `null` when unavailable or over the tight stat-first budget [`<= 4 MiB` single file, `<= 16 MiB` total bytes, `<= 512` entries, depth `<= 64`], escaping symlink, or special file [FIFO/socket/device], failing closed to `verified: false` and `verified_commands: []`)*
  - `git_shim`: `"off" | "readonly"` *(active Git shim mode scoping `verified`, `verified_commands`, and `failed_at_digest`; resolved via `--git-shim` flag -> `METAFS_GIT_SHIM_MODE` env -> workspace `cfg.git_shim` -> `"off"`)*
  - `cursor_tree_sha`: `string` *(40-hex)*
  - `changed_since_cursor`: `integer`
  - `is_clean_at_cursor`: `boolean`
  - `restorable`: `boolean` *(`true` iff `is_clean_at_cursor`)*
  - `verified`: `boolean` *(`true` iff `verified_commands.length > 0`; fails closed to `false` whenever `seeds_digest == null`)*
  - `verified_commands`: `string[]` *(distinct non-lossy, non-colliding `cmd_preview`s whose latest qualified run for `(state_digest, seeds_digest, active git_shim, exact argv)` finished `done` with `exit_code == 0` and `term_signal == null` without mutating `state_digest` or `seeds_digest`, content-addressed across `snap` bridges and `fork` lineage. Runs with `--lock` or `shared` bindings, forwarded signals, retained leases, or legacy `verify_key == null` rows are ineligible; any newer failing run — including `--no-slot` or mutating failures — revokes prior green qualification; historical `here.observed` / `log` rows alone never authorize skipping; and MetaFS does NOT fingerprint external OS environment variables or `PATH` toolchains)*
  - `failed_at_digest`: `Array<{ cmd_id: string, cmd_preview: string, fail_count: integer, last_exit_code: integer | null, last_term_signal: integer | null, last_step_id: string }>` *(commands that deterministically failed without mutating `state_digest` and have no newer `exit_code == 0` step for the same `cmd_id` at `state_digest`; strictly disjoint from `verified_commands`)*
  - `cost_priors`: `Array<{ cmd_id: string, cmd_preview: string, runs: integer, max_proc_rss_mb: integer, max_run_ms: integer | null, recommended_max_jobs: integer }>` *(top-5 recent distinct `cmd_id` workloads in repo ordered by peak RSS, sizing `recommended_max_jobs` against `HostEnvelope`)*
  - `observed`: `Array<{ step_id: string, cmd_preview: string | null, status: "running" | "done" | "lost", exit_code: integer | null, term_signal: integer | null, ended_at_ms: integer | null, elapsed_ms: integer | null }>` *(up to 5 historical observed steps at `state_digest` for diagnostic inspection only — never sufficient alone to authorize skipping; `elapsed_ms` is non-null while `status == "running"`)*
`}`
- `trail`: `Array<{ step_id: string, act: "create" | "snap" | "restore" | "exec" | "export", status: "running" | "done" | "lost", cmd_preview: string | null, exit_code: integer | null, term_signal: integer | null, snapshot_sha: string | null, wait_ms: integer | null, run_ms: integer | null, elapsed_ms: integer | null, started_at_ms: integer }>` *(up to 5 recent workspace steps; `elapsed_ms` is non-null while `status == "running"`)*
- Envelope `warnings[]`: includes `"ZERO_PROGRESS_RETRY: command '<cmd_preview>' failed <fail_count>x at unchanged state_digest <short_digest>; mutate files/flags or inspect 'metafs log <ws>' before retrying"` whenever any `here.failed_at_digest` entry has `fail_count >= 2`, and `"SHIM_SCOPED_VERIFICATION: <N> command(s) verified under --git-shim=readonly; pass 'metafs status <ws> --git-shim=readonly' to inspect"` when implicit default `here.git_shim == "off"` is unverified while `--git-shim=readonly` has unrevoked verified commands at the same `(state_digest, seeds_digest)`.

### D. 8 `sys` Operations Commands

#### 20. `sys init` (`metafs sys init [--ws-root <path>] [--exclude pat] [--allow-cross-fs-copy] [--dry-run] --json`)
`command: "sys init"`. Defaults to single-layout project-local `<repo>/.metafs/` (`--ws-root` is an optional external escape hatch, e.g. for Linux loopback CoW pools). `--adapters` was removed in `v2.0.0`. `repos` table stores no `common_git_dir_path` column.
- `repo_id`: `string`
- `host_root_path`: `string`
- `git_dir_path`: `string`
- `ws_root_path`: `string`
- `fs_type`: `"apfs" | "btrfs" | "xfs_reflink" | "bcachefs" | "ext4_fallback" | "loopback_btrfs" | "loopback_xfs"`
- `cow_capability`: `"clonefile" | "ficlone" | "btrfs_subvol" | "copy_fallback"`
- `default_excludes`: `string[]`
- `already_initialized`: `boolean`

#### 21. `sys doctor` (`metafs sys doctor [--repair] [--rebuild-cache] [--dry-run] --json`)
`command: "sys doctor"`.
- `healthy`: `boolean`
- `repair`: `boolean`
- `rebuild_cache`: `boolean`
- `live_pending_ops`: `integer`
- `ops_found`: `integer`
- `ops_reconciled`: `integer`
- `cursor_next_reclaimed`: `integer`
- `cursor_next_promoted`: `integer`
- `stuck_nodes_found`: `integer`
- `stuck_nodes_marked_corrupted`: `integer`
- `deleting_nodes_finished`: `integer`
- `orphan_temp_dirs_found`: `integer`
- `orphan_temp_dirs_removed`: `integer`
- `zombie_slots_found`: `integer`
- `zombie_slots_reclaimed`: `integer`
- `zombie_locks_found`: `integer`
- `zombie_locks_reclaimed`: `integer`
- `spotlight_markers_missing`: `integer`
- `spotlight_markers_repaired`: `integer`
- `cache_nodes_rebuilt`: `integer`
- `cache_rows_rebuilt`: `integer`
- `cache_trailer_mismatches`: `string[]`
- `duplicate_seq_conflicts`: `string[]`
- `issues`: `string[]`

#### 22. `sys gc` (`metafs sys gc [--purge-warm-cache] [--dry-run] --json`)
`command: "sys gc"`. Pure hygiene — never touches live refs or `workspaces` correctness (no tombstones in v2; prunes finished `op_journal` rows older than 30 days and orphan `steps` outside live workspace/fork lineage and live tree digests).
- `purge_warm_cache`: `boolean`
- `orphan_temp_dirs_removed`: `integer`
- `stale_lock_files_removed`: `integer`
- `old_ops_pruned`: `integer`
- `warm_caches_purged`: `integer`

#### 23. `sys pool init` (`metafs sys pool init [--size <40G|512M|...>] [--fs btrfs|xfs] [--path <dir>] [--dry-run] --json`)
`command: "sys pool init"`. Linux only (non-Linux hosts return exit `2` / `POOL_LINUX_ONLY`).
- `pool_dir`: `string`
- `image_path`: `string`
- `fs_type`: `"btrfs" | "xfs"`
- `size_str`: `string`
- `size_bytes`: `integer`
- `parent_fs_type`: `string`
- `parent_cow_capability`: `"clonefile" | "ficlone" | "btrfs_subvol" | "copy_fallback"`
- `mounted`: `boolean`
- `commands`: `string[]`
- `next_steps`: `string[]`

#### 24. `sys warm` (`metafs sys warm [<ws>|--from host|<ws>] [--jobs N] [--no-slot] [--lock <name>[:count]] [--lock-wait-timeout S] [--dry-run] [--json] -- <cmd...>`)
`command: "sys warm"`. Language-agnostic; requires `warm_dirs` in `.metafs.json` / `.metafs/config.json` (else `NO_WARM_DIRS_CONFIGURED`). Defaults to `host` staging under `.metafs/warm/.tmp-stage-<pid>-<seq>/{work,ro-gitdir,index}` and runs under the read-only `git` shim (matching workspace mode). Warm manifests under `.metafs/warm/dirs/<slug>/manifest.json` use `schema_version: 4`. When `--json` is passed, child stdout is redirected to stderr so stdout remains a valid single-line JSON envelope.
- `target`: `string` (`"host"` or workspace name)
- `warm_dirs`: `string[]`
- `command`: `string[]` *(on `--dry-run`)*
- `harvested`: `string[]` *(on live run)*

#### 25. `sys lease revoke` (`metafs sys lease revoke <slot_id|lock:<lock_id>> --ack-unsafe [--dry-run] --json`)
`command: "sys lease revoke"`. Requires `--ack-unsafe` (else exit `2` / `ACK_UNSAFE_REQUIRED`). Emits an `AUDIT` entry in `warnings[]`. Returns `LEASE_NOT_FOUND` (for `<slot_id>`) or `LOCK_NOT_FOUND` (for `lock:<lock_id>`) if absent.
- Build slot (`<slot_id>`): `slot_id`, `owner_token`, `holder_pid`, `holder_pgid`, `alive_status`, `lease_revoked`
- Dynamic lock (`lock:<lock_id>`): `lock_id`, `resource_name`, `owner_token`, `holder_pid`, `holder_pgid`, `alive_status`, `lease_revoked`

#### 26. `sys resources ls` (`metafs sys resources ls --json`)
`command: "sys resources ls"`. Read-only (`op_id: null`, `effects: null`) across `~/.metafs/resources.db` (returns empty `allocations` if `resources.db` does not exist).
- `allocations`: `Array<{ pool_name: string, item_key: string, value_json: string, owner_token: string, allocated_at_ms: integer }>`

#### 27. `sys resources release` (`metafs sys resources release <owner_token> [--dry-run] --json`)
`command: "sys resources release"`. Releases orphan host allocations keyed by opaque `owner_token` in `~/.metafs/resources.db` (`op_id: null`, `effects.facets_touched: ["runtime"]`).
- `owner_token`: `string`
- `released_count`: `integer`

#### 28. `update` (`metafs update [--version <ver>] [--check] [--binary-only] [--dry-run] --json`)
`command: "update"`. Pure-Zig SHA-256-verified binary self-updater (`op_id: null`). Does not require a Git repository or `.metafs/`, and never runs remote shell scripts or plugin marketplace subprocesses (use `install.sh --auto` to install or refresh harness plugins/skills). Uses `METAFS_BASE_URL` (default `https://metafs.metask.ai`; supports GitHub Releases `.../releases` and `file://` for offline testing) and `METAFS_INSTALL_DIR` (defaults to the running executable's directory; refuses live self-update of `.../zig-out/bin/metafs` with `DEV_BUILD_SELF_UPDATE`).
- `effects`: `null` on `--check`; otherwise `facets_touched: ["runtime"]` with `runtime_paths: [<install_path>]`.
- `current_version`: `string`
- `target_version`: `string`
- `target_triple`: `string` (`"aarch64-macos" | "x86_64-linux-musl" | "aarch64-linux-musl"`)
- `base_url`: `string`
- `install_path`: `string`
- `update_available`: `boolean`
- `updated`: `boolean`
- `already_latest`: `boolean`
- `binary_only`: `boolean`
- `sha256`: `string | null` (`null` on `--check`, `--dry-run`, or `already_latest`)
- `verified_version`: `string | null` (`<target_bin> --version` stdout when `updated: true`)
- `synced_components`: `string[]` (`["binary"]` when `updated: true`, else `[]`)
- Error codes: `UNSUPPORTED_PLATFORM`, `INVALID_CONFIG`, `INVALID_ARGUMENT`, `DEV_BUILD_SELF_UPDATE`, `DOWNLOAD_FAILED`, `INVALID_VERSION`, `INVALID_CHECKSUM`, `CHECKSUM_MISMATCH`, `EXTRACT_FAILED`, `INVALID_ARCHIVE`, `VERIFY_FAILED`, `INTERNAL_ERROR`.
