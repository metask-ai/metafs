# Contributing to MetaFS

Thank you for contributing to MetaFS (`v1.1.1` / `CLI v2` / `JSON_SCHEMA_V2`). Please follow the conventions below so builds, formal specs, memory safety guarantees, and JSON contracts stay rock solid.

Authoritative specifications for `v1.1+`: [`docs/RFC_V2_DOMAIN_MODEL.md`](docs/RFC_V2_DOMAIN_MODEL.md), [`docs/RFC_LOCAL_STORAGE_AND_SLOTS.md`](docs/RFC_LOCAL_STORAGE_AND_SLOTS.md), and [`docs/JSON_SCHEMA_V2.md`](docs/JSON_SCHEMA_V2.md). (`DESIGN.md` is historical `v0.2.0`; `docs/JSON_SCHEMA_V1.md` is historical `v0.3.0`.)

## Toolchain & Setup

- **Exact Zig version**: **`0.16.0`** (enforced by `.zigversion` and a comptime guard in `build.zig`).
- **System dependencies**: `git` (`2.30+` recommended), standard C toolchain (only for compiling the vendored SQLite amalgamation in `vendor/sqlite3/sqlite3.c`).
- Optional tools for full E2E / verification coverage: Node.js (for `plugins/metafs/scripts/test_plugin.mjs`), `cargo`/`rustc`, `cmake`, `ninja`, `ccache`/`sccache`, Java (for `./scripts/check_tla.sh` and `./scripts/check_tla_trace.sh`), and on Linux `btrfs-progs`/`xfsprogs`/`e2fsprogs` (for `bench/run_linux_reflink_e2e.py`).

```sh
zig build -Doptimize=ReleaseSafe
zig build test --summary all
python3 bench/test_track3_ref_stress.py --bin zig-out/bin/metafs
METAFS_BIN="$PWD/zig-out/bin/metafs" node plugins/metafs/scripts/test_plugin.mjs
./scripts/check_tla.sh
./scripts/check_tla_trace.sh
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe
```

## Module Dependency DAG

MetaFS enforces a strict unidirectional module graph in `build.zig`:

```text
core            -> std only (+ build_options)
store           -> core (+ vendored sqlite3.c)
cow             -> core
git             -> core
adapter         -> core
cli             -> core, store, cow, git, adapter
metafs (exe)    -> cli, core
```

Do not introduce reverse or sideways imports across `store`, `cow`, `git`, and `adapter`.

## Memory Safety & Test Hygiene

- All unit tests and E2E tests execute under `std.testing.allocator` with **zero memory leaks tolerated**.
- Pair every allocation with `defer` / `errdefer`.
- Prefer FD-anchored `openDir(..., .{ .follow_symlinks = false })` / `openat(..., O_NOFOLLOW)` over pathname re-resolution for deletion, cloning, and recursive traversal. Do not call `Dir.walk()` on untrusted or mutable workspace trees.
- Never silently swallow errors from Git ref updates, state transitions, or filesystem trust checks.
- Keep `CLI v2` hard-cut clean: do not re-introduce removed `v1` aliases, `--force`, or `DEPRECATED` shims (`CLI_V1_REMOVED` / `FORCE_FLAG_REMOVED`, exit `2`).

## JSON Schema v2 Contract (`v1.1.1` / `CLI v2`)

`docs/JSON_SCHEMA_V2.md` is frozen at `schema_version: 2`:
- You may add new optional fields in a backward-compatible way, documenting them in `docs/JSON_SCHEMA_V2.md`.
- Do not rename, remove, or change the types/enums of existing `v2` fields or exit codes (`0–6`; child exit codes `0–255` on non-`--dry-run` `exec`/`try`; `126` fail-closed for `--git-shim=readonly`).
- Every non-zero `--json` failure (except non-`--dry-run` `exec`) must emit a valid single-line `schema_version: 2` JSON error envelope.
- `--dry-run` `effects` must remain structurally isomorphic to live execution (`create`, `snap`, `restore`, `export`, `rm --discard-unexported`, `pin`, `unpin`, `exec`, `try`, `sys init`, `sys doctor`, `sys gc`, `sys pool init`, `sys warm`, `sys lease revoke <slot_id> --ack-unsafe`, `sys resources release <owner_token>`).

## Pull Request & Release Checklist

1. `zig build -Doptimize=ReleaseSafe && zig build test --summary all` passes with `0` leaks.
2. `zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe` and `zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe` compile cleanly.
3. `./scripts/check_tla.sh` passes all `6/6` active specs (`0` errors, 100% action coverage) and `./scripts/check_tla_trace.sh` passes Layer 3 delta trace validation (`12/12` actions, `3/3` Red-Phase rejections).
4. `python3 bench/test_track3_ref_stress.py --bin zig-out/bin/metafs` passes with clean `git fsck --strict --full`.
5. `METAFS_BIN="$PWD/zig-out/bin/metafs" node plugins/metafs/scripts/test_plugin.mjs` passes `8/8` (and `skills/metafs/SKILL.md` stays in exact parity with `plugins/metafs/skills/metafs-workspace/SKILL.md`).
6. No unrelated edits to `vendor/sqlite3/` or `bench/` datasets.
7. Any new CLI flag, error code, or `--json` field is updated in `docs/JSON_SCHEMA_V2.md` and covered by unit/E2E tests.
8. Any change affecting safety invariants (`sys pool init`, symlink handling, `ro-gitdir` `0755`/`0444` fail-closed exit `126`, lease liveness / `sys lease revoke <slot_id> --ack-unsafe`, `restore`/`export`/`rm --discard-unexported` guards, `sys warm` provenance) includes a regression test.
9. Release tags (`release.yml`) are gated on `tla-model-check` (incl. Layer 3 trace validation), `test-linux` (incl. `test_plugin.mjs`), native `linux-reflink-smoke` (`btrfs`/`xfs`), and macOS `zig build test` + `test_plugin.mjs` before publishing via `./scripts/build_release.sh --check-tag`.
