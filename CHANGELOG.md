# Changelog

## v0.3.0 (2026-12-27)

Resource admission, dynamic workspace bindings, unified op/lease liveness, disk floor guard, runtime AI agent contract, and TLA+ model updates (`schema_version: 1` strictly additive).

### Added
- **Module 1 — Dynamic Workspace Bindings (`930b78b`)**: SQLite `PRAGMA user_version = 3` adding `clone_nodes.slot` with partial unique index `idx_clone_nodes_active_slot` and smallest-free slot allocation (`0, 1, 2, ...`); zero-libc declarative `bindings` schema and evaluator (`src/core/bindings.zig`: `port_pool`, `ports`, `dirs`, `shared`, `env` allowlisted placeholders, ephemeral-range warnings); runtime materialization outside `work/` (`<metafs_home>/repos/<repo_id>/runtime/<node_id>/`, read-only `0444` `bindings.json` / `bindings.env`, removed on `metafs rm`); loopback TCP port probing (non-blocking warnings on `create`, `fork`, `status`, `exec`); fresh recalculation on `fork`; additive `bindings` JSON on `create`/`fork`/`status`; and `bindings.env` protection for `METAFS_*`, `GIT_*`, `PATH`, and adapter/git-shim keys.
- **Module 2 — Leases Inspection, Safe Revocation, Unified Liveness & Nested Exec Guard (`1cc342b`)**: Read-only `metafs leases [--json]` (`global_max_jobs`, `used_pooled_jobs`, 9-field `leases[]` without creating `state.db` or mutating schema — compatible with pre-v2 DBs); `metafs doctor --revoke-lease <slot_id> --ack-unsafe` (`ACK_UNSAFE_REQUIRED` exit `2`, `LEASE_NOT_FOUND` exit `3`, `AUDIT` warning); unified `src/store/liveness.zig` with `op_journal.pid_start_time_ms` v2→v3 migration and PID-reuse detection; `METAFS_LEASE_MODE` / `METAFS_LEASE_ID` injection locked against `bindings.env` overrides; and nested pooled `exec` rejection (`NESTED_POOLED_EXEC`, exit `3`).
- **Module 3 — Disk Free Space Floor Guard (`c13e43f`)**: `min_free_disk_mb` in `.metafs.json` (default `512`, `0` disables) checked via `statfs` before `create` and `fork` reservations (`DISK_SPACE_LOW`, exit `5`, zero partial DB rows or dirs).
- **Module 4 — Runtime AI Agent Decision Contract (`f3f3beb`)**: Added concise `skills/metafs/SKILL.md` (`61` lines) covering dynamic binding override priority, four-surface file discipline, `--no-slot` vs pooled `exec`, read-only `git` shim fallback, and deterministic error-code recovery; bundled in release tarballs via `scripts/build_release.sh`.
- **Module 5 — TLA+ Integration, E2E Suite, Version Bump & Docs**: Folded `specs/tla/MetaFSBuildSlots.tla`, `MetaFSBuildSlots.cfg`, and `COVERAGE_MATRIX.md` (modeling unified op/lease liveness, `doctor --revoke-lease`, and orthogonal node slots — 3/3 TLC passing, 100% action coverage); added `Db.openFileReadOnly` + `listActiveBuildSlotsReadOnly` for pre-v2 `cmdLeases` compatibility; added E2E 39–40 covering bindings lifecycle/concurrency/probing/validation/env protection, `DISK_SPACE_LOW`, 9-field `leases`, and pre-v2 DB read-only inspection; bumped version to `0.3.0`; and calibrated `docs/JSON_SCHEMA_V1.md`, `README.md`, and `README.zh-CN.md`.

### Honest Boundaries
- `bindings` provides **cross-workspace unique slot allocation and loopback probing**, **not** kernel-level port reservation, OS-level sandboxing, named tokens, hot-reload/Vault, or 2D CPU/RAM pools.
- `metafs exec` warns (never blocks) when a loopback port probe is `in_use` or `probe_error`.
- `min_free_disk_mb` is a pre-flight `statfs` check on `create`/`fork`, not a live filesystem quota.
- Existing v0.2.0 boundaries (`--git-shim=readonly` guardrail vs sandbox, host `git gc --prune=now`, non-interactive `metafs exec`, macOS-only `50k` latency measurements) continue to apply.

## v0.2.0 (2026-12-27)

Tracks 1–4 production hardening release (macOS `aarch64` / APFS & Linux `btrfs`/`xfs (reflink=1)` Ready; Linux `ext4`/`overlay` Preview).

### Added
- **Track 1 — Linux `btrfs` / `xfs (reflink=1)` (`FICLONE`) Production-Ready**: Parallel FD-anchored `copy_fallback`/reflink directory walk (`src/cow/parallel_walk.zig`) with `fchmod` deepest-first mode restoration for read-only directories (`0o555`); native Linux verification (`12/12 PASS`, `6/6` each) covering `pool init`, physical block sharing, `cpp`/`rust` anti-stale rollback, `SIGKILL` zombie PGID reclaim, and `10k` concurrency benchmarks; CI `linux-reflink-smoke` coverage for both `btrfs` and `xfs -m reflink=1`.
- **Track 2 — Pure-Zig `index_fast` & Tier 0/1/2 Checkpoints**: Zero-libc `src/git/index_fast.zig` (Darwin `getattrlistbulk`, Linux `statx` fallback, recursive `TREE` cache-tree parsing with `max_tree_ext_depth = 256`, racy-git and stat-dirty same-size SHA-1 checking, Tier 1 in-place blob/tree/index patching), pathspec-scoped `GIT_LITERAL_PATHSPECS=1` diff/checkpoint, post-rollback `TREE` rebuild, and additive optional `tier` field on `diff` / `checkpoint` JSON responses.
- **Track 3 — O(1) Per-Node Hidden Git Refs & Crash-Safe GC**: Single mutable `head` ref + immutable `base` ref + on-demand `pin-<seq>` created strictly before `head` advances on rollback divergence; `node_git_refs` projection table; Fast-Delete / Fast-Rewind GC; TLA+ model updated (`63/63`, `40/40`, `46/46` top-level actions fired, 0 errors); `bench/test_track3_ref_stress.py` strengthened with per-checkpoint `git cat-file -e` verification for all live nodes and exact `{base, head}` ref checks.
- **Track 4 — Opt-In Read-Only `git` Shim (`--git-shim=readonly`)**: Multi-call `git` symlink in `$METAFS_HOME/shims/readonly` (zero `.git` inside `work/`), strict fail-closed read-only allowlist (exit `126` on writes/escapes), ambient `GIT_*` and pager/viewer env scrubbing, `metafs env --git-shim=readonly`, and repo config `"git_shim": "readonly"`.

### Fixed & Hardened
- **Tier 1 `hash -> stat` race (Item A)**: Captures FD-anchored `stat_before` before `hash-object`, compares `stat_after` (`size`, `mtime` sec+nsec, `mode`), rejects concurrent mutations to safe fallback, and writes `stat_before` into the index.
- **Tier 1 pruned-object safety & `TREE` depth cap (Item B)**: Defers Tier 1 index rename until after ref CAS succeeds, gates Tier 1 on `pre_root_matches_parent` (rebuilding from `parent` via `read-tree` on mismatch), matches Git `2.54.0` `write-tree` stderr (`"invalid object "` / `"error building trees"`), and caps `parseTreeExtNode` recursion at `256`.
- **`needs_doctor` write blocking & doctor guards (Item C)**: Accurate `out_ref_published` tracking (pre-ref errors mark `aborted`), `NODE_BUSY` enforcement on `checkpoint`/`rollback`/`commit`/`rm` (allowing `--force` stuck `creating`/`pruning` recovery), `doctor` `already_in_db` SHA match verification, and orphan `pin` cleanup gated on `revert_ok`.
- **Self-contained `ws_root` / `--from` rejection (Item D)**: Rejects `init --ws-root` equal to or inside repo root (`INVALID_WS_ROOT`) and `create --from` containing `ws_root` (`INVALID_FROM`).
- **`git-shim` full-token scan & index-preserving `diff` (Item E)**: Removed `--` early breaks in all dangerous-option scanners, moved `describe`/`rev-list`/`shortlog` out of pure allowlist (`describe --dirty`/`--di`/`--broken`/`--b` blocked; `cat-file --filter=<spec>` preserved), added `-c diff.autoRefreshIndex=false` to shim and read-only `checkpoint.zig` `diff` calls (verified empirically on Git `2.54.0`, where `GIT_OPTIONAL_LOCKS=0 git diff` still rewrites `.git/index`), and replaced `diff --quiet` with `--numstat -z` (+ patch check for binary-only) in `isWorkTreeCleanAgainst`.
- **Unconditional self-exe/shim skipping & non-silent `deleteRefCas` (Item F)**: `runner.zig` resolves real `git` unconditionally skipping self exe/shim even when `METAFS_GIT_SHIM_*` is unset or `base_environ` is null; eliminated silent `deleteRefCas ... catch {}` in `cmdCreate`, `cmdFork`, and `cmdRm` (`REF_CLEANUP_FAILED` / `needs_doctor`).
- **Atomic idempotent SQLite `v0.1.0 -> v0.2.0` migration (Item H)**: Single `BEGIN IMMEDIATE ... COMMIT` migration transaction guarded by `PRAGMA user_version = 2` with idempotent `node_git_refs` backfill on incomplete upgrades.
- **Additional hardening**: Prioritized `.lock` over `"expected"` in `classifyRefUpdateFailure` (tightened CAS match to `"but expected"`), switched loose object temp files to `tmp_obj_metafs_` for `git prune` cleanup, and fell back to `git ls-files --no-empty-directory` in `isWorkTreeCleanAgainst` on non-ignored untracked directories.
- **Release & CI hygiene**: `.github/workflows/release.yml` now gates releases on `tla-model-check` and `test-linux`; TLC invoked with `-noGenerateSpecTE` and `specs/tla/*_TTrace_*` ignored; redacted internal hostnames and local paths from benchmark docs/JSON.

### Known Limitations
- **`--git-shim=readonly` boundary**: Guardrail against AI Agent accidental writes, **not** an OS-level security sandbox (real `git` and `GIT_DIR` remain reachable in the same UID). Pre-configured `.gitattributes` `filter.*` drivers remain outside dynamic rewrite. Under `-c diff.autoRefreshIndex=false`, `git diff --stat` via the shim may report `Bin N -> N bytes` for a touched-but-identical binary file (index stays untouched).
- **Shim `HEAD`**: Currently reflects host `HEAD`; workspace-scoped virtual read-only `gitdir` is deferred to `v0.2.1`.
- **Host `git gc --prune=now`**: Do not manually run `git gc --prune=now` on the host repo while active workspaces exist.
- **`50k` scope**: `50k` latency targets are verified on macOS APFS (`getattrlistbulk`) only; Linux `statx` has not yet been benchmarked at `50k`. `50k rollback --to base` remains `~1.8–2.1 s`.
- **Deferred hardening items**: XFS real `FICLONE` probe in `cmdInit` (beyond `statfs` magic), `fork --at` directory-seed policy rebase, `op_journal.pid_start_time_ms` PID-reuse guard, XFS `10×` concurrent `10k` baseline vs `10×8` thread-oversubscription check, and interactive TTY (`tcsetpgrp`) job control in `metafs exec` (non-interactive commands only).
- **Zig `0.16.0` `.zig-cache`**: Distinct absolute workspace paths remain sensitive and trigger partial object rebuilds.

## v0.1.0 (2026-12-26)

Initial release of MetaFS (macOS `aarch64` / APFS production-ready; Linux preview-only).

### Added
- Full workspace lifecycle: `init`, `create`, `fork` (`--at base|ckpt-N`, `--copy-build-cache`), `tree`, `list`, `status`, `diff`, `checkpoint`, `rollback` (`--clean-build`, `--dry-run`), `commit`, `rm`, `gc` (`--purge-tombstones`, `--purge-warm-cache`), `doctor` (`--repair`), `env`, `exec`, `warm`, and Linux `pool init` (`--dry-run`).
- Vendored SQLite `3.55.0` (WAL mode, `SQLITE_THREADSAFE=1`, loadable extensions and FTS5 disabled) storing node genealogy, policy maps, seed records, op journal, and build slot leases.
- Frozen JSON Schema v1 (`docs/JSON_SCHEMA_V1.md`) with `version.git_commit` embedded via Zig `build_options` and dispatcher fallback `INTERNAL_ERROR` envelope on silent non-zero failures (excluding non-dry-run `exec` child exits).
- Cross-FS opt-in (`--allow-cross-fs-copy`) on `init` and `create`, plus runtime `copy_fallback` reporting across `create`, `fork`, `list`, and `status`.
- Release packaging script (`scripts/build_release.sh`) enforcing version sync with `src/core/root.zig`, clean-tree guard (`--allow-dirty` override), `--check-tag`, `-Dgit-commit`, `COPYFILE_DISABLE=1`, full doc/license/notice bundle, and `shasum -a 256 -c` verification.

### Hardened
- **Linux `pool init`**: Strict component validation (`validatePoolPathComponents`), FD-anchored `O_NOFOLLOW` traversal, parent ownership and sticky-bit trust checks (`validateDirTrust`), private `0o700` staging directory (`createPrivateStagingDirAt`), retained `mount.fd` and `img.fd`, `fchdir`-anchored `mkfs` (`./image.img`), atomic `linkat` publish (`EEXIST` -> `POOL_IMAGE_EXISTS`), and `fchdir`-anchored `mount`.
- **Rollback & fork symlink safety**: Explicit-stack FD-anchored `walkDirNoFollow` (zero `Dir.walk()` calls in `src/cli/commands.zig`), top-level wildcard resolution (`cmake-build-*`) with glob preservation in `src/git/seeds.zig`, and `cow.CowBackend.cloneTreeAt` wired into `fork --copy-build-cache`.
- **Build lease safety**: Tri-state Linux `/proc` `getdents64` scanning (distinguishing EOF from errors), `expected_start_ms > 0` / `pgid_start_ms > 0` unverified-start guards, checked `setpgid` in `spawnWithLaunchBarrier`, and `isLeaseRecordAlive` keeping leases alive while either the wrapper PID or the bound child PGID is alive.
- **Warm cache integrity & read-only `--dry-run`**: Immutable `B0` checkout via `git.checkoutCommitToWorkTree` (throwaway `warm.index`) with external `fresh_target`, read-only `git.isWorkTreeCleanAgainst` (zero `.git/objects/` writes on `warm --dry-run`), and build-slot acquisition prior to creating `.tmp-<op_id>`.
- **Git performance**: Enabled `core.untrackedCache=true` with best-effort `update-index --force-untracked-cache` and overlapped `inspectIndexFile` with parallel `git diff` + `git ls-files` in `diffWorkspace`.

### Known Limitations
- `50k diff --stat` P95 (`78.56–100.48 ms`) and `50k checkpoint` P95 (`182.84–250.25 ms`) exceed `DESIGN.md §9.2` targets (`< 60 ms` / `< 150 ms`).
- Native Linux `btrfs`/`xfs` `FICLONE` and loopback `pool init` mount have not yet been verified on a kernel with those filesystems; Linux Docker verification covers `overlay`/`ext4` `copy_fallback` (`12/12` in both `--init` and non-`--init` modes).
- Zig `0.16.0` `.zig-cache` paths remain sensitive to absolute workspace paths across distinct directories.
