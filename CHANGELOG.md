# Changelog

## v0.1.0 (2026-12-26)

Initial release of MetaFS (macOS `aarch64` APFS ready with honest `50k` caveats; Linux preview-only).

### Added
- Full workspace lifecycle: `init`, `create`, `fork` (`--at base|ckpt-N`, `--copy-build-cache`), `tree`, `list`, `status`, `diff`, `checkpoint`, `rollback` (`--clean-build`, `--dry-run`), `commit`, `rm`, `gc` (`--purge-tombstones`, `--purge-warm-cache`), `doctor` (`--repair`), `env`, `exec`, `warm`, and Linux `pool init` (`--dry-run`).
- Vendored SQLite `3.55.0` (WAL mode, `SQLITE_THREADSAFE=1`, loadable extensions and FTS5 disabled) storing node genealogy, policy maps, seed records, op journal, and build slot leases.
- Frozen JSON Schema v1 (`docs/JSON_SCHEMA_V1.md`) with `version.git_commit` embedded via Zig `build_options` and dispatcher fallback `INTERNAL_ERROR` envelope on silent non-zero failures (excluding non-dry-run `exec` child exits).
- Release packaging script (`scripts/build_release.sh`) validating version from `src/core/root.zig`, clean tree (`--allow-dirty` override), optional `--check-tag`, `-Dgit-commit`, `COPYFILE_DISABLE=1`, full doc/license bundle, and `shasum -a 256 -c` verification.
- Cross-FS opt-in (`--allow-cross-fs-copy`) on `init` and `create`, plus Linux `copy_fallback` runtime reporting across `create`, `fork`, `list`, and `status`.

### Hardened (Gate 3 / 3b / 3c Remediation)
- **Linux `pool init`**: Strict component validation (`validatePoolPathComponents`), FD-anchored `O_NOFOLLOW` traversal, parent ownership/sticky-bit trust (`validateDirTrust`), private `0o700` staging directory (`createPrivateStagingDirAt`), retained `mount.fd` & `img.fd`, `fchdir(stage.fd)` `./image.img` formatting, atomic `linkat` publish (`EEXIST` -> `POOL_IMAGE_EXISTS`), and `fchdir(parent_fd)` `mount`.
- **Rollback & fork symlink safety**: Explicit-stack FD-anchored `walkDirNoFollow` (zero `Dir.walk()` calls in `src/cli/commands.zig`), top-level wildcard resolution (`cmake-build-*`) + `src/git/seeds.zig` glob preservation, and `cow.CowBackend.cloneTreeAt` wired into `fork --copy-build-cache`.
- **Build lease safety**: Tri-state Linux `/proc` `getdents64` scanning (`aggregateProcScan`, distinguishing EOF from errors), `expected_start_ms > 0` / `pgid_start_ms > 0` unverified-start guards (fallback `0`), checked `setpgid` in `spawnWithLaunchBarrier`, and `isLeaseRecordAlive` keeping leases alive while EITHER wrapper PID OR bound child PGID is alive.
- **Warm cache integrity & read-only `--dry-run`**: Immutable `B0` checkout via `git.checkoutCommitToWorkTree` (throwaway `warm.index`) with external `fresh_target`, read-only `git.isWorkTreeCleanAgainst` (zero `.git/objects/` writes on `warm --dry-run`), and build-slot acquisition before creating `.tmp-<op_id>`.
- **Git performance**: Enabled `core.untrackedCache=true` with best-effort `update-index --force-untracked-cache` and overlapped `inspectIndexFile` with parallel `git diff` + `git ls-files` in `diffWorkspace`.

### Known Limitations
- `50k diff --stat` P95 (`100.48 ms` on `b01dc26`, `loadavg_1m=4.57`, concurrent release build / `78.56 ms` on `9427e47`, `loadavg_1m=9.03`, standalone run) and `50k checkpoint` P95 (`250.25 ms` on `b01dc26`, `loadavg_1m=4.57`, concurrent release build / `182.84 ms` on `9427e47`, `loadavg_1m=9.03`, standalone run) exceed `DESIGN.md §9.2` targets (`< 60 ms` / `< 150 ms`).
- Benchmark summary: `10k create` P95 `317.55 ms` (`b01dc26`, `loadavg_1m=4.57`, concurrent release build) / `274.60 ms` (`9427e47`, `loadavg_1m=9.03`, standalone run); `12/12` 3-language anti-stale matrix; `metacodes` 8-agent dogfood `8/8` pass (`0 SQLITE_BUSY`, `zero_pollution_ok`).
- Native Linux `btrfs`/`xfs` `FICLONE` and loopback `pool init` mount remain unverified on a kernel with those filesystems; Linux Docker testing covers `overlay`/`ext4` `copy_fallback` only.
