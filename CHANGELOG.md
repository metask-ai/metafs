# Changelog

## v0.1.0 (2026-12-26)

Initial release of MetaFS (macOS `aarch64` APFS ready with honest `50k` caveats; Linux preview-only).

### Added
- Full workspace lifecycle: `init`, `create`, `fork` (`--at base|ckpt-N`, `--copy-build-cache`), `tree`, `list`, `status`, `diff`, `checkpoint`, `rollback` (`--clean-build`, `--dry-run`), `commit`, `rm`, `gc` (`--purge-tombstones`, `--purge-warm-cache`), `doctor` (`--repair`), `env`, `exec`, `warm`, and Linux `pool init` (`--dry-run`).
- Vendored SQLite `3.55.0` (WAL mode, `SQLITE_THREADSAFE=1`, loadable extensions and FTS5 disabled) storing node genealogy, policy maps, seed records, op journal, and build slot leases.
- Frozen JSON Schema v1 (`docs/JSON_SCHEMA_V1.md`) with `version.git_commit` embedded via Zig `build_options` and dispatcher fallback `INTERNAL_ERROR` envelope on silent non-zero failures (excluding non-dry-run `exec` child exits).
- Release packaging script (`scripts/build_release.sh`) validating version from `src/core/root.zig`, clean tree (`--allow-dirty` override), optional `--check-tag`, `-Dgit-commit`, `COPYFILE_DISABLE=1`, full doc/license bundle, and `shasum -a 256 -c` verification.
- Cross-FS opt-in (`--allow-cross-fs-copy`) on `init` and `create`, plus Linux `copy_fallback` runtime reporting across `create`, `fork`, `list`, and `status`.

### Hardened (Gate 3 Remediation)
- **Linux `pool init`**: Strict component validation (`validatePoolPathComponents`), FD-anchored `O_NOFOLLOW` traversal, empty mount directory enforcement, exclusive `O_CREAT|O_EXCL|O_NOFOLLOW` image creation, and `(st_dev, st_ino)` pinning before `mkfs`, `mount`, and cleanup `unlinkat`.
- **Rollback & fork symlink safety**: Refactored `scanMaxArtifactMtimeNs`, `clampFutureArtifactMtimes`, and `fork --copy-build-cache` to use FD-anchored `openSubdirNoFollow`, `entry.dir` + `entry.basename`, and top-level wildcard resolution (`cmake-build-*`).
- **Build lease safety**: Tri-state Linux `/proc` PGID scanning (`aggregateProcScan`), `expected_start_ms > 0` / `pgid_start_ms > 0` unverified-start guards (using fallback `0`), and checked `setpgid` in both parent and child inside `spawnWithLaunchBarrier`.
- **Warm cache integrity & read-only `--dry-run`**: External `fresh_target` outside `build_work` and read-only `git.isWorkTreeCleanAgainst` (zero `.git/objects/` writes on `warm --dry-run`).
- **Git performance**: Enabled `core.untrackedCache=true` with best-effort `update-index --force-untracked-cache` and overlapped `inspectIndexFile` with parallel `git diff` + `git ls-files` in `diffWorkspace`.

### Known Limitations
- `50k diff --stat` P95 (`100.48 ms` loaded on `b01dc26`, `load=4.57` / `78.56 ms` quiet on `9427e47`) and `50k checkpoint` P95 (`250.25 ms` loaded on `b01dc26`, `load=4.57` / `182.84 ms` quiet on `9427e47`) exceed `DESIGN.md §9.2` targets (`< 60 ms` / `< 150 ms`).
- Benchmark summary at `b01dc26` (`load=4.57`) / `9427e47` (quiet): `10k create` P95 `317.55 ms` loaded / `274.60 ms` quiet; `12/12` 3-language anti-stale matrix; `metacodes` 8-agent dogfood `8/8` pass (`0 SQLITE_BUSY`, `zero_pollution_ok`).
- Native Linux `btrfs`/`xfs` `FICLONE` and loopback `pool init` mount remain unverified on a kernel with those filesystems; Linux Docker testing covers `overlay`/`ext4` `copy_fallback` only.
