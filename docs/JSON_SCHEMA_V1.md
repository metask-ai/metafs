# MetaFS JSON Schema v1 (Frozen)

`schema_version` is frozen at `1`. All `--json` responses emit exactly one single-line JSON object to `stdout` matching either the success envelope or the error envelope below.

## Envelopes

### Success Envelope

```json
{
  "ok": true,
  "schema_version": 1,
  "command": "<command>",
  "data": { ... },
  "warnings": ["..."]
}
```

### Error Envelope

```json
{
  "ok": false,
  "schema_version": 1,
  "command": "<command>",
  "error": {
    "code": "<UPPER_SNAKE_CODE>",
    "message": "<human-readable detail>",
    "retryable": false,
    "hint": "<actionable hint or empty string>"
  }
}
```

## Exit Codes

| Code | Name | Meaning |
| --- | --- | --- |
| `0` | `ok` | Command succeeded |
| `1` | `general_error` | Unexpected internal, I/O, or database error |
| `2` | `usage_or_config` | Invalid CLI arguments, `.metafs.json`, or unsupported platform command (`INVALID_CONFIG`, `ACK_UNSAFE_REQUIRED`) |
| `3` | `state_conflict` | Invalid node state, name conflict, pending op, active/nested build lease, missing lease, unexported changes, or existing image (`NESTED_POOLED_EXEC`, `LEASE_NOT_FOUND`) |
| `4` | `git_conflict` | Git operation failed, not a git repo, nested `.git`, or ref conflict |
| `5` | `env_missing` | Missing tool (`mkfs.*`, cache tool under `--strict-cache`), cross-FS `EXDEV`, missing mount privilege, or insufficient disk space (`DISK_SPACE_LOW`) |
| `6` | `slot_timeout` | Timed out waiting for a global build slot |

### Key v0.3.0 Error Codes

| Code | Exit | Meaning |
| --- | --- | --- |
| `ACK_UNSAFE_REQUIRED` | `2` | `doctor --revoke-lease <slot_id>` refused without `--ack-unsafe` |
| `INVALID_CONFIG` | `2` | Malformed `.metafs.json` or invalid `bindings` (bad `port_pool`, `ports.len > stride`, port `> 65535`, invalid `shared.mode`, or unknown `${...}` placeholder) |
| `NESTED_POOLED_EXEC` | `3` | Pooled `metafs exec` invoked while `METAFS_LEASE_MODE=pooled` (use `--no-slot` for outer sessions) |
| `LEASE_NOT_FOUND` | `3` | `doctor --revoke-lease <slot_id>` matched no stored lease |
| `DISK_SPACE_LOW` | `5` | Free space on `ws_root` volume is below `min_free_disk_mb` during `create` or `fork` |

Standard MetaFS commands use exit codes `0–6`. `metafs exec` (non-`--dry-run`) preserves the spawned child process exit code (`0–255`) directly.

### Dispatcher Fallback Guarantee

For all `--json` commands except non-`--dry-run` `metafs exec`, if a command returns a non-zero exit code without writing any bytes to `stdout`, the dispatcher emits a fallback JSON error envelope:

```json
{"ok":false,"schema_version":1,"command":"<command>","error":{"code":"INTERNAL_ERROR","message":"command failed without emitting structured error","retryable":false,"hint":""}}
```

## `.metafs.json` Additions (v0.3.0)

- `min_free_disk_mb`: `integer` (default `512`; `0` disables the `statfs` floor check on `create` and `fork`).
- `bindings`: optional declarative workspace binding block:
  - `port_pool`: `{ base: integer (>= 1024, default 20000), stride: integer (>= 1, default 16) }` — `METAFS_PORT_BASE = pool.base + slot * pool.stride`.
  - `ports`: `string[]` (`ports.len <= stride`; allocated ports are `port_base + i <= 65535`).
  - `dirs`: `string[]` (exclusive directories created under `runtime/<node_id>/<name>`, removed on `metafs rm`; names cannot be `"bindings.json"` or `"bindings.env"`).
  - `shared`: `Record<string, { path: string, mode?: "ro" | "rw" }>` (default `mode: "ro"`).
  - `env`: `Record<string, string>` (allowed placeholders only: `${slot}`, `${namespace}`, `${ws_name}`, `${node_id}`, `${work_dir}`, `${ports.<name>}`, `${dirs.<name>}`, `${shared.<name>}`; keys starting with `METAFS_` / `GIT_`, equal to `PATH`, or already set by an adapter/git-shim are skipped with a warning).

## Command `data` Schemas

### `version` (`metafs --version --json`)
- `version`: `string`
- `git_commit`: `string` (12-char short SHA or `"unknown"`)
- `zig_version`: `string`
- `sqlite_version`: `string`

### `init` (`metafs init [--ws-root <path>] [--adapters csv] [--exclude pat] [--allow-cross-fs-copy] --json`)
- `repo_id`: `string`
- `host_root_path`: `string`
- `git_dir_path`: `string`
- `ws_root_path`: `string`
- `fs_type`: `"apfs" | "btrfs" | "xfs_reflink" | "bcachefs" | "ext4_fallback"` (`FsType` in `src/store/types.zig` also defines `"loopback_btrfs" | "loopback_xfs"`, not currently emitted by `fsTypeFromProbe`)
- `cow_capability`: `"clonefile" | "ficlone" | "btrfs_subvol" | "copy_fallback"`
- `default_adapters`: `string[]`
- `default_excludes`: `string[]`
- `already_initialized`: `boolean`

### `create` (`metafs create <name> [--from <path>] [--exclude pat] [--config <path>] [--allow-cross-fs-copy] --json`)
- `node_id`: `string`
- `name`: `string`
- `parent_node_id`: `string`
- `depth`: `integer`
- `state`: `"ready"`
- `backend_used`: `"clonefile" | "ficlone" | "btrfs_subvol" | "copy_fallback" | "host_direct"`
- `work_path`: `string`
- `base_commit_sha`: `string` (40-hex SHA)
- `host_head_sha`: `string | null`
- `public_base_sha`: `string | null`
- `host_dirty_state`: `"clean" | "dirty" | "merging" | "rebasing"`
- `used_method_b`: `boolean`
- `seed_files_count`: `integer`
- `adapters`: `string[]`
- `rust_warm_seeded`: `boolean`
- `bindings`: `BindingsObject` *(additive v0.3.0; cross-workspace unique slot allocation, **NOT** kernel port reservation)*
- `duration_ms`: `integer`

`BindingsObject` fields (emitted on `create`, `fork`, and `status`; `null` on `status` for legacy `slot == null` nodes):
- `slot`: `integer` (smallest free non-negative integer per repo)
- `namespace`: `string` (`"ws_<slot>"`)
- `port_pool`: `{ base: integer, stride: integer }`
- `port_base`: `integer` (`pool.base + slot * pool.stride`)
- `runtime_dir`: `string` (`<metafs_home>/repos/<repo_id>/runtime/<node_id>`)
- `bindings_file`: `string` (`<runtime_dir>/bindings.json`, mode `0444`)
- `env_file`: `string` (`<runtime_dir>/bindings.env`, mode `0444`)
- `ports`: `Record<string, { value: integer, probe: "free" | "in_use" | "probe_error" }>`
- `dirs`: `Record<string, string>`
- `shared`: `Record<string, { path: string, mode: "ro" | "rw" }>`
- `env`: `Record<string, string>`

### `fork` (`metafs fork <parent> <child> [--at base|ckpt-N] [--copy-build-cache] --json`)
- `node_id`: `string`
- `name`: `string`
- `parent_node_id`: `string`
- `origin_checkpoint_id`: `string`
- `depth`: `integer`
- `state`: `"ready"`
- `backend_used`: `string`
- `work_path`: `string`
- `base_commit_sha`: `string`
- `public_base_sha`: `string | null`
- `seed_origin`: `string`
- `seed_files_count`: `integer`
- `copied_build_dirs`: `string[]`
- `bindings`: `BindingsObject` *(additive v0.3.0; freshly allocated slot, ports, and `runtime_dir` — never inherited from parent)*
- `duration_ms`: `integer`

### `tree` (`metafs tree [--all] [--detail] --json`)
- `repo_id`: `string`
- `nodes`: `Array<{ node_id, name, node_kind, parent_node_id, origin_checkpoint_id, depth, state, backend_used, base_commit_sha, public_base_sha, last_export_ref, build_generation, is_tombstone_placeholder }>`

### `list` (`metafs list [--all] --json`)
- `repo_id`: `string`
- `nodes`: `Array<{ node_id, name, node_kind, depth, state, backend_used, work_path, last_export_ref, host_dirty_state }>`

### `status` (`metafs status <ws> --json`)
- `node_id`: `string`
- `name`: `string`
- `state`: `string`
- `depth`: `integer`
- `backend_used`: `string`
- `work_path`: `string`
- `base_commit_sha`: `string`
- `public_base_sha`: `string | null`
- `host_dirty_state`: `string`
- `build_generation`: `integer`
- `current_tree_sha`: `string`
- `files_changed`: `integer`
- `additions`: `integer`
- `deletions`: `integer`
- `export_fresh`: `boolean`
- `last_export_ref`: `string | null`
- `seed_files_count`: `integer`
- `bindings`: `BindingsObject | null` *(additive v0.3.0; live loopback port probes, `null` for legacy `slot == null` nodes)*

### `diff` (`metafs diff <ws> [--against base|head|ckpt-N] [--stat] --json`)
- `node_id`: `string`
- `against_sha`: `string`
- `files_changed`: `integer`
- `additions`: `integer`
- `deletions`: `integer`
- `has_unmerged`: `boolean`
- `patch`: `string`
- `tier`: `string` *(additive optional field: `"index_fast_clean" | "index_fast_dirty" | "git_ls_fast" | "slow_fallback"`)*

### `checkpoint` (`metafs checkpoint <ws> -m <message> --json`)
- `node_id`: `string`
- `checkpoint_id`: `string | null`
- `seq`: `integer`
- `git_commit_sha`: `string`
- `git_ref`: `string`
- `files_changed`: `integer`
- `unchanged`: `boolean`
- `tier`: `string` *(additive optional field: `"tier0_clean" | "tier1_inplace" | "tier2_incremental" | "tier3_slow_fallback"`)*

### `rollback` (`metafs rollback <ws> --to base|ckpt-N [--clean-build] [--dry-run] --json`)
- `node_id`: `string`
- `target_checkpoint_id`: `string`
- `target_commit_sha`: `string`
- `dry_run`: `boolean`
- `build_generation`: `integer`
- `tracked_restored`: `integer`
- `tracked_deleted`: `integer`
- `seeds_preserved`: `integer`
- `post_clone_ignored_preserved`: `integer`
- `ephemeral_preserved`: `integer`
- `ephemeral_deleted`: `integer`
- `untracked_deleted`: `integer`
- `bumped_mtime_ns`: `integer`

### `commit` (`metafs commit <ws> --branch <name> -m <msg> [--onto head|base] [--force] [--allow-non-metafs-branch] [--dry-run] --json`)
When `dry_run == false`:
- `node_id`: `string`
- `branch_ref`: `string`
- `commit_sha`: `string`
- `tree_sha`: `string`
- `parent_sha`: `string`
- `flattened_fork`: `boolean`
- `includes_host_dirty`: `boolean`

When `dry_run == true`:
- `node_id`: `string`
- `branch_ref`: `string`
- `dry_run`: `true`
- `onto`: `"head" | "base"`
- `flattened_fork`: `boolean`
- `includes_host_dirty`: `boolean`

### `rm` (`metafs rm <ws> [--force] [--dry-run] --json`)
When `dry_run == false`:
- `node_id`: `string`
- `name`: `string`
- `state`: `"pruned"`
- `checkpoints_deleted`: `integer`

When `dry_run == true`:
- `node_id`: `string`
- `name`: `string`
- `dry_run`: `true`
- `would_prune`: `true`

### `gc` (`metafs gc [--purge-tombstones] [--purge-warm-cache] [--dry-run] --json`)
- `dry_run`: `boolean`
- `purge_tombstones`: `boolean`
- `purge_warm_cache`: `boolean`
- `checkpoints_deleted`: `integer`
- `checkpoints_skipped`: `integer`
- `tombstones_purged`: `integer`
- `warm_caches_purged`: `integer`

### `leases` (`metafs leases --json`)
Read-only inspection of global `build_slot_leases` rows across `$METAFS_HOME/state.db` (never creates directories, `state.db`, or mutates schema; compatible with pre-v2 DBs).
- `global_max_jobs`: `integer`
- `used_pooled_jobs`: `integer`
- `leases`: `Array<{ slot_id: integer, node_id: string | null, holder_pid: integer, holder_pgid: integer, jobs_granted: integer, lease_mode: "pooled" | "unpooled", acquired_at_ms: integer, alive_status: "alive" | "dead" | "indeterminate", command: string }>`

### `doctor` (`metafs doctor [--repair] [--revoke-lease <slot_id> --ack-unsafe] [--dry-run] --json`)
- `healthy`: `boolean`
- `repair`: `boolean`
- `dry_run`: `boolean`
- `live_pending_ops`: `integer`
- `ops_found`: `integer`
- `ops_reconciled`: `integer`
- `orphan_refs_deleted`: `integer`
- `checkpoints_adopted`: `integer`
- `stuck_nodes_found`: `integer`
- `stuck_nodes_marked_corrupted`: `integer`
- `orphan_temp_dirs_found`: `integer`
- `orphan_temp_dirs_removed`: `integer`
- `zombie_slots_found`: `integer`
- `zombie_slots_reclaimed`: `integer`
- `spotlight_markers_missing`: `integer`
- `spotlight_markers_repaired`: `integer`
- `revoked_slot_id`: `integer | null` *(additive v0.3.0; present when `--revoke-lease` is passed)*
- `lease_revoked`: `boolean` *(additive v0.3.0; `false` under `--dry-run` or when not requested; emits an `AUDIT` entry in `warnings[]`)*
- `adapters`: `Array<{ adapter_id, ok, summary, missing_cache_tool }>`
- `issues`: `string[]`

### `env` (`metafs env <ws> [--format dotenv|sh|json] [--jobs N] [--strict-cache] [--git-shim=readonly|off] --json`)
- `node_id`: `string`
- `name`: `string`
- `adapters`: `string[]`
- `build_jobs`: `integer`
- `missing_required_tools`: `boolean`
- `git_shim`: `"off" | "readonly"` (additive; when `"readonly"`, `env` prepends `$METAFS_HOME/shims/readonly` to `PATH` and includes `METAFS_GIT_SHIM_*` vars — `MODE`, `DIR`, `GIT_DIR`, `WORK_TREE`, `INDEX_FILE`, `REAL_GIT`, `NODE_ID`, `WS_NAME` — with zero ambient `GIT_DIR`, `GIT_WORK_TREE`, or `GIT_INDEX_FILE` leakage; `"off"` leaves `PATH` unchanged. Pins `--no-pager`/`-c core.pager=cat`, scrubs `PAGER`/`MANPAGER`/`BROWSER`/`LESSOPEN`/`LESSCLOSE`, injects `--no-ext-diff`/`--no-textconv` for diff-family commands and `--no-textconv` for `blame`, blocks `--output` and `--help` across all subcommands, blocks `status -v`/`--verbose`, and blocks exact + `parse-options` prefix abbreviations of `grep -*O*`/`--open-files-in-pager`/`--no-index`/`--textconv` and `cat-file --textconv`/`--filters`. Host/global `filter.<driver>.clean`/`.smudge` config matched by `.gitattributes` on `status`/`diff`/`blame` is outside the shim's rewrite boundary.)
- `env`: `Record<string, string>` *(additive v0.3.0 for nodes with `slot != null`: includes `METAFS_SLOT`, `METAFS_NAMESPACE`, `METAFS_PORT_BASE` (`pool.base + slot * pool.stride`), `METAFS_PORT_STRIDE`, `METAFS_BINDINGS_FILE`, `METAFS_ENV_FILE`, plus non-protected user `bindings.env` entries; `METAFS_*`, `GIT_*`, `PATH`, and adapter/git-shim keys are skipped with warnings)*

### `exec` (`metafs exec <ws> [flags] [--git-shim=readonly|off] --dry-run --json -- <cmd...>`)
(`--dry-run --json` emits the envelope below; real executions pass child stdout/stderr and exit code directly and inject `METAFS_LEASE_MODE` (`"pooled" | "unpooled"`) and `METAFS_LEASE_ID` alongside the binding vars above, locking both against `bindings.env` overrides. Pooled `exec` inside `METAFS_LEASE_MODE=pooled` fails with exit `3` / `NESTED_POOLED_EXEC`; non-free port probes emit warnings without blocking execution.)
- `node_id`: `string`
- `dry_run`: `true`
- `build_jobs`: `integer`
- `no_slot`: `boolean`
- `git_shim`: `"off" | "readonly"` (additive; reflects CLI flag or `.metafs.json` `"git_shim"`, default `"off"`)
- `command`: `string`

### `warm` (`metafs warm <ws> [--profile dev|release] [--target triple] [--features csv] [--offline] [--jobs N] [--no-slot] [--dry-run] --json`)
When `dry_run == false`:
- `node_id`: `string`
- `warm_key`: `string`
- `b0_tree_sha`: `string`
- `cache_dir`: `string`
- `profile`: `string`
- `target_triple`: `string | null`
- `features`: `string`
- `provenance`: `string`
- `rustc_vv`: `string`
- `effective_rustflags`: `string`
- `cargo_argv`: `string[]`

When `dry_run == true`:
- `node_id`: `string`
- `dry_run`: `true`
- `warm_key`: `string`
- `b0_tree_sha`: `string`
- `cache_dir`: `string`
- `profile`: `string`
- `target_triple`: `string | null`
- `features`: `string`
- `provenance`: `string`
- `cargo_argv`: `string[]`

### `pool init` (`metafs pool init [--size <40G|512M|...>] [--fs <btrfs|xfs>] [--path <dir>] [--dry-run] --json`)
Emits `command: "pool"` in the envelope. Linux only (non-Linux hosts return exit `2`, error code `POOL_LINUX_ONLY`).
- `pool_dir`: `string`
- `image_path`: `string`
- `fs_type`: `"btrfs" | "xfs"`
- `size_str`: `string`
- `size_bytes`: `integer`
- `parent_fs_type`: `string`
- `parent_cow_capability`: `"clonefile" | "ficlone" | "btrfs_subvol" | "copy_fallback"`
- `dry_run`: `boolean`
- `mounted`: `boolean`
- `commands`: `string[]`
- `next_steps`: `string[]`
