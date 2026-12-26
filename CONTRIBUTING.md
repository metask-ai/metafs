# Contributing to MetaFS

Thank you for contributing to MetaFS. Please follow the conventions below so builds, memory safety guarantees, and JSON contracts stay rock solid.

## Toolchain & Setup

- **Exact Zig version**: **`0.16.0`** (enforced by `.zigversion` and a comptime guard in `build.zig`).
- **System dependencies**: `git` (`2.30+` recommended), standard C toolchain (only for compiling the vendored SQLite amalgamation in `vendor/sqlite3/sqlite3.c`).
- Optional tools for full E2E coverage: `cargo`/`rustc`, `cmake`, `ninja`, `ccache`/`sccache`.

```sh
zig build
zig build test --summary all
zig build -Dtarget=x86_64-linux-musl
zig build -Dtarget=aarch64-linux-musl
```

## Module Dependency DAG

MetaFS enforces a strict unidirectional module graph in `build.zig` (`DESIGN.md §2.2`):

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

## JSON Schema v1 Backward Compatibility

`docs/JSON_SCHEMA_V1.md` is frozen at `schema_version: 1`:
- You may add new optional fields in a backward-compatible way, documenting them in `docs/JSON_SCHEMA_V1.md`.
- Do not rename, remove, or change the types/enums of existing v1 fields or exit codes (`0–6`; child exit codes `0–255` on non-`--dry-run` `exec`).
- Every non-zero `--json` failure (except non-`--dry-run` `exec`) must emit a valid JSON error envelope.

## Pull Request Checklist

1. `zig build && zig build test --summary all` passes with `0` leaks.
2. `zig build -Dtarget=x86_64-linux-musl` and `zig build -Dtarget=aarch64-linux-musl` compile cleanly.
3. No unrelated edits to `vendor/sqlite3/` or `bench/` datasets.
4. Any new CLI flag or `--json` field is updated in `docs/JSON_SCHEMA_V1.md` and covered by unit/E2E tests.
5. Any change affecting security invariants (`pool init`, symlink handling, lease liveness, warm cache provenance) includes a regression test.
