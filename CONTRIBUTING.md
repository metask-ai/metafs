# Contributing to MetaFS

Thank you for contributing to MetaFS (`v2.1.0` / `CLI v2` / `JSON_SCHEMA_V2`). Please follow the conventions below so builds, formal specs, memory safety guarantees, causal trajectory invariants, and JSON contracts stay rock solid.

Authoritative specifications for `v2.1+`: [`docs/RFC_V2_DOMAIN_MODEL.md`](docs/RFC_V2_DOMAIN_MODEL.md), [`docs/RFC_LOCAL_STORAGE_AND_SLOTS.md`](docs/RFC_LOCAL_STORAGE_AND_SLOTS.md), [`docs/JSON_SCHEMA_V2.md`](docs/JSON_SCHEMA_V2.md), and [`specs/tla/COVERAGE_MATRIX.md`](specs/tla/COVERAGE_MATRIX.md). (`DESIGN.md` preserves historical `v0.2.0` M0 benchmarks with a `v2.1.0` supersession header; `docs/JSON_SCHEMA_V1.md` is historical `v0.3.0`.)

## Symmetrical Four-Dimensional Domain Model

Keep code, CLI flags, tests, and documentation strictly orthogonal across the 4 capability dimensions (CoW is the underlying storage substrate, never a top-level primitive):

1. **Isolation ↔ `Workspace` (incl. Snapshot DAG)**: Git commit algebra + CoW `work/` + `0444 ro-gitdir` one-way read-only barrier (`create`/`fork`/`snap`/`restore`/`diff`/`rm`/`pin` + `exclude_dirs`), merging back to host ONLY via `export` (stacked-fork auto-promotion & 3-way `--onto head` merge).
2. **Cache ↔ `WarmDir`**: Outside Git version truth (`.metafs/warm/dirs/<slug>/`), flowing outward across branches via CoW (`warm_dirs` + `sys warm` + exit-`0` pooled `exec` harvest) and lossily LRU-evictable (`build.warm_max_mb`).
3. **Resource ↔ `Slot & Lease` (incl. `HostEnvelope` & `domain_id`)**: Per-workspace `slots`/ports, container `domain_id`- & cgroup v2/OS `HostEnvelope`-throttled pooled build `Lease`, and `--lock` mutexes (`SLOT_TIMEOUT` Rejection Receipt).
4. **Trajectory ↔ `Step`**: Markov state-transition edge (`before_digest -> act -> after_digest` + `cost`), ~2ms zero-object-write `FastStateDigest`, `metafs log`, and active closed-loop signals (`verified_commands`, `failed_at_digest` / `ZERO_PROGRESS_RETRY`, `cost_priors`).

## Toolchain & Setup

- **Exact Zig version**: **`0.16.0`** (enforced by `.zigversion` and a comptime guard in `build.zig`).
- **System dependencies**: `git` (`2.30+` recommended), standard C toolchain (compiles the vendored SQLite amalgamation in `vendor/sqlite3/sqlite3.c` once as a `cwd_relative` static `sqlite3` library so `.zig-cache` `sqlite3.o` reuses across MetaFS workspaces).
- Optional tools for full verification coverage: Node.js (`plugins/metafs/scripts/test_plugin.mjs`), `cargo`/`rustc`, `cmake`, `ninja`, `ccache`/`sccache` (`zig build test-toolchains`), Java (`./scripts/check_tla.sh` and `./scripts/check_tla_trace.sh`), and on Linux `btrfs-progs`/`xfsprogs`/`e2fsprogs` (`bench/run_linux_reflink_e2e.py`).

```sh
zig fmt --check src/ build.zig
zig build test-unit --summary all
zig build test-e2e --summary all
zig build -Doptimize=ReleaseSafe && zig build test --summary all
python3 bench/test_track3_ref_stress.py --bin zig-out/bin/metafs
METAFS_BIN="$PWD/zig-out/bin/metafs" node plugins/metafs/scripts/test_plugin.mjs
./scripts/check_tla.sh
./scripts/check_tla_trace.sh
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe
```

## Module Dependency DAG & Single-Link Dual-Oracle E2E

MetaFS enforces a strict unidirectional module graph in `build.zig`:

```text
core            -> std only (+ build_options)
sqlite3 (lib)   -> standalone static C archive (vendor/sqlite3/sqlite3.c via cRelPath)
store           -> core (+ sqlite3 static library)
cow             -> core
git             -> core
cli             -> core, store, cow, git
metafs (exe)    -> cli, core
e2e (suite_all) -> core, store, cow, git, cli (1 single-link binary, 5 parallel domain shards)
```

Do not introduce reverse or sideways imports across `store`, `cow`, and `git`, and do not re-introduce language-specific shims or adapters (`src/adapter/`).

All E2E tests compile once into `src/cli/e2e/suite_all.zig` (sharded in parallel across `lineage_and_export_test`, `cache_and_resource_test`, `fault_and_doctor_test`, `shim_and_contracts_test`, and `model_and_trace_test` via `test_runner.zig`) and validate through the two black-box oracles in `src/cli/e2e/oracle.zig`:
- **`assertGlobalInvariants()`**: host Git untouched (`HEAD`, index bytes, refs, working tree), 3-way `ls`/`status`/`refs`/`log` parity, `resources.db` zero-project-metadata privacy, zero stray leases/locks, and `git fsck --strict`.
- **`assertCausalTrajectory()`**: unbroken Markov `Step` digest chains, `here.verified` preservation across `snap` bridges and `fork`, zero phantom steps on `--no-slot` / `--dry-run`, real `commands.test_failpoint` crash boundaries (never fake raw-SQL `op_journal` rows), and closed-loop `error.hint` recovery.

## Memory Safety & Test Hygiene

- All unit tests and E2E tests execute under `std.testing.allocator` with **zero memory leaks tolerated**.
- Pair every allocation with `defer` / `errdefer`.
- Prefer FD-anchored `openDir(..., .{ .follow_symlinks = false })` / `openat(..., O_NOFOLLOW)` over pathname re-resolution for deletion, cloning, and recursive traversal. Do not call `Dir.walk()` on untrusted or mutable workspace trees.
- Never write extra bytes to `metafs exec` child `stdout` or `stderr` (preserve 100% pipe purity), and keep `--dry-run` / read-only queries (`ls`, `show`, `status`, `diff`, `refs`, `leases`, `ops`, `env`, `log`) zero-sidecar-write pure via `metafs-ro-wal`.
- Keep `CLI v2` hard-cut clean: do not re-introduce removed `v1` aliases, `--force`, or `DEPRECATED` shims (`CLI_V1_REMOVED` / `FORCE_FLAG_REMOVED`, exit `2`).

## JSON Schema v2 Contract (`v2.1.0` / `CLI v2`)

`docs/JSON_SCHEMA_V2.md` is frozen at `schema_version: 2`:
- You may add new optional fields in a backward-compatible way, documenting them in `docs/JSON_SCHEMA_V2.md`.
- Do not rename, remove, or change the types/enums of existing `v2` fields or exit codes (`0–6`; child exit codes `0–255` on non-`--dry-run` `exec`/`try`; `126` fail-closed for `--git-shim=readonly`).
- Every non-zero `--json` failure (except non-`--dry-run` `exec`) must emit a valid single-line `schema_version: 2` JSON error envelope.
- `--dry-run` `effects` must remain structurally isomorphic to live execution (`create`, `snap`, `restore`, `export`, `rm --discard-unexported`, `pin`, `unpin`, `exec`, `try`, `sys init`, `sys doctor`, `sys gc`, `sys pool init`, `sys warm`, `sys lease revoke <slot_id|lock:<lock_id>> --ack-unsafe`, `sys resources release <owner_token>`).

## Pull Request & Release Checklist

1. `zig fmt --check src/ build.zig` and `zig build -Doptimize=ReleaseSafe && zig build test --summary all` pass with `0` leaks.
2. `zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe` and `zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe` compile cleanly.
3. `./scripts/check_tla.sh` passes all **`3/3` consolidated TLA+ specs** (`MetaFSResourcePlane`, `MetaFSGitSubstrate`, `MetaFSWorkspaceTrajectory` — `0` errors, `100%` action coverage in `<11s`) and `./scripts/check_tla_trace.sh` passes Layer 3 delta trace validation (`MetaFSResourcePlaneTrace.tla` — `12/12` actions, `11/11` invariants, `4/4` Red-Phase mutations rejected at exact `traceIdx`).
4. `python3 bench/test_track3_ref_stress.py --bin zig-out/bin/metafs` passes with clean `git fsck --strict --full`.
5. `METAFS_BIN="$PWD/zig-out/bin/metafs" node plugins/metafs/scripts/test_plugin.mjs` passes **`5/5` unified suites** (and `skills/metafs/SKILL.md` stays in exact parity with `plugins/metafs/skills/metafs-workspace/SKILL.md`, 55–65 lines).
6. No unrelated edits to `vendor/sqlite3/` or `bench/` datasets.
7. Any new CLI flag, error code, or `--json` field is updated in `docs/JSON_SCHEMA_V2.md` and covered by unit/E2E tests.
8. Any change affecting safety invariants (`sys pool init`, symlink handling, `ro-gitdir` `0755`/`0444` + allowlist `git_shim.zig` exit `126`, `domain_id` / `HostEnvelope` lease liveness, `restore`/`export` 3-way merge/`rm --discard-unexported` guards, `sys warm` provenance, or Markov `Step` causal continuity) includes a regression test.
9. Release tags (`release.yml`) are gated on `tla` (`check_tla.sh` + `check_tla_trace.sh`), `test-linux` (incl. `test_plugin.mjs`), native `linux-reflink-smoke` (`btrfs`/`xfs`), and macOS `zig build test` + `test_plugin.mjs` before publishing via `./scripts/build_release.sh --check-tag`.
