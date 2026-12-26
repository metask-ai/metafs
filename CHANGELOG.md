# Changelog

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
