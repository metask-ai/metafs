# Contributing to MetaFS

Thank you for contributing to MetaFS (`v2.1.3` / `CLI v2` / `JSON_SCHEMA_V2`). Before modifying
`src/`, `build.zig`, or `specs/tla/`, read the authoritative internal manuals and contracts:

- [`docs/internal/ARCHITECTURE.md`](docs/internal/ARCHITECTURE.md) — 4D orthogonal domain model,
  two-plane SQLite storage, unidirectional module DAG, lock hierarchy, and 3-layer verification.
- [`docs/internal/ENGINEERING_DISCIPLINE.md`](docs/internal/ENGINEERING_DISCIPLINE.md) — 7 hard
  anti-bloat rules and copy-paste-verified Zig `0.16.0` & `O_NOFOLLOW` filesystem idioms.
- [`docs/JSON_SCHEMA_V2.md`](docs/JSON_SCHEMA_V2.md) — frozen `schema_version: 2` CLI wire contract.
- [`specs/tla/COVERAGE_MATRIX.md`](specs/tla/COVERAGE_MATRIX.md) — TLA+ model checking, SQLite
  delta trace validation, and `src/core/rv.zig` runtime verification traceability.
- [`AGENTS.md`](AGENTS.md) / [`skills/metafs/SKILL.md`](skills/metafs/SKILL.md) — dogfood workspace
  isolation (`metafs create` / `metafs export`, never `git worktree`).

## Symmetrical Four-Dimensional Domain Model

Keep code, CLI flags, frozen SQLite tables (`13` in `state.db` `uv=5` + `4` in `resources.db`
`uv=1`), tests, and documentation strictly orthogonal across the 4 capability dimensions (OS CoW is
the physical cloning substrate, never a top-level dimension):

1. **Isolation ↔ `Workspace` (Snapshot DAG & Survival Roots)**: Git commit algebra + CoW `work/` +
   two-layer `.git` barrier + `0444 ro-gitdir` / 24-command `--git-shim=readonly` (`exit 126`),
   4-state tombstone-free lifecycle (`creating | ready | deleting | corrupted` +
   `deleted_workspaces`), `cursor-next` staging, 4-class anti-stale `restore`, and stacked-fork /
   3-way `git merge-tree` `export --onto head`.
2. **Cache ↔ `WarmDir`**: Outside Git version truth and verification digests
   (`.metafs/warm/dirs/<slug>/`), flowing outward via CoW (`sys warm` + exit-`0` pooled `exec`
   harvest) under whole-bucket LRU (`build.warm_max_mb`).
3. **Resource ↔ `Slot & Lease` (`HostEnvelope` & `domain_id`)**: Two-plane split
   (`<repo>/.metafs/state.db` relative paths + `metafs-ro-wal` zero-sidecar read-only VFS vs.
   zero-project-metadata `~/.metafs/resources.db` opaque `owner_token`), container `domain_id`,
   cgroup v2/OS `HostEnvelope` pooled PGID leases, and `--lock` mutexes (`SLOT_TIMEOUT` receipt).
4. **Trajectory ↔ `Step`**: Single `steps` Markov ledger (`before_digest -> act -> after_digest`),
   `~2ms` zero-object-write `FastStateDigest`, stat-first `4MiB/16MiB/512` `seeds_digest`,
   `(git_shim, argv)` `cmd_id` & `verify_key`, monotonic failure revocation, `:revoked:`-safe
   500-row pruning, `status --git-shim`, `metafs log`, and `cost_priors`.

## Toolchain & Verification Loop

- **Exact Zig version**: **`0.16.0`** (enforced by `.zigversion` and [`build.zig`](build.zig)).
- **Dependencies**: `git` (`2.30+` recommended), C toolchain (compiles `vendor/sqlite3/sqlite3.c`
  once via `cwd_relative` `cRelPath` for cross-workspace `.zig-cache` reuse). Optional for full
  gates: Node.js, Python 3, Java (`check_tla*.sh`), `cargo`/`cmake`/`ninja`/`ccache`, Linux
  `btrfs-progs`/`xfsprogs`.

```sh
# Fast inner loop (Debug backend, <30s)
zig fmt --check src/ build.zig && zig build test-unit test-e2e --summary all

# Full pre-merge & release gates
zig build -Doptimize=ReleaseSafe && zig build test --summary all
./scripts/check_tla.sh && ./scripts/check_tla_trace.sh
python3 bench/test_track3_ref_stress.py --bin zig-out/bin/metafs
METAFS_BIN="$PWD/zig-out/bin/metafs" node plugins/metafs/scripts/test_plugin.mjs
python3 bench/skill_eval/run.py --self-test
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe
```

## Module Dependency DAG & Single-Link 6-Shard E2E

`build.zig` enforces a unidirectional module graph — zero sideways/reverse imports across `store`,
`cow`, and `git`, and zero language-specific adapters (`src/adapter/`):

```text
core -> std (+ build_options) | store -> core (+ static sqlite3) | cow -> core | git -> core
cli  -> core, store, cow, git | metafs (exe) -> cli, core        | e2e (suite_all) -> all (6 shards)
```

All core E2E suites link once into `src/cli/e2e/suite_all.zig` and fan out in parallel via
`test_runner.zig` (`METAFS_E2E_FILTER`) across **6 orthogonal domain shards**:
1. `lineage_and_export_test` — lifecycle, snapshots, 4-class `restore`, stacked-fork & 3-way `export`
2. `cache_and_resource_test` — `warm_dirs`, `slots`/`bindings`, `domain_id`/`HostEnvelope` leases, `--lock`
3. `fault_and_doctor_test` — real `TestFailpoint` crash boundaries & `sys doctor --repair` / `--rebuild-cache`
4. `shim_and_contracts_test` — two-layer `.git` barrier, `0444 ro-gitdir`, 24-cmd `git_shim`, `CLI v2` / `JSON_SCHEMA_V2`
5. `model_and_trace_test` — stateful coverage-guided model & two-repo `MetaFSResourcePlaneTrace` capture
6. `verification_oracle_test` — black-box Direct-Execution Oracle for `verify_key`, `seeds_digest`, revocation & pruning

State mutations validate through `src/cli/e2e/oracle.zig` (`assertGlobalInvariants()` +
`assertCausalTrajectory()`) with zero white-box mocks or hand-crafted SQL rows.

## Anti-Bloat, Safety & JSON Schema v2 Discipline

- Enforce all 7 anti-bloat rules and Zig `0.16.0` idioms in
  [`docs/internal/ENGINEERING_DISCIPLINE.md`](docs/internal/ENGINEERING_DISCIPLINE.md): diagnose
  boundary violations instead of inflating budgets, treat `> 300` net LOC as a design smell, run
  all tests under `std.testing.allocator` (`0` leaks), use FD-anchored
  `openDir(..., .{ .follow_symlinks = false })` / `O_NOFOLLOW` (never `Dir.walk()` on mutable
  trees), keep `metafs exec` 100% pipe-pure, and keep read-only / `--dry-run` paths 0-byte &
  0-sidecar pure via `metafs-ro-wal`.
- Keep `CLI v2` hard-cut clean (`CLI_V1_REMOVED` / `FORCE_FLAG_REMOVED` /
  `CONFIG_V1_ADAPTERS_REMOVED`, exit `2`). Only backward-compatible optional fields may be added to
  `schema_version: 2` (documented in [`docs/JSON_SCHEMA_V2.md`](docs/JSON_SCHEMA_V2.md)), and
  `--dry-run` `effects` must remain structurally isomorphic to live execution.

## Pull Request & Release Checklist

1. `zig fmt --check src/ build.zig` and `zig build -Doptimize=ReleaseSafe && zig build test --summary all` pass (`0` leaks, 6/6 E2E shards).
2. `x86_64-linux-musl` and `aarch64-linux-musl` `ReleaseSafe` cross-compiles succeed cleanly.
3. `./scripts/check_tla.sh` (`3/3` specs, `<15s`, `100%` action coverage) and `./scripts/check_tla_trace.sh` (`12/12` actions, `11/11` invariants, `4/4` Red-Phase mutations) pass.
4. `python3 bench/test_track3_ref_stress.py --bin zig-out/bin/metafs` passes with clean `git fsck --strict --full`.
5. `node plugins/metafs/scripts/test_plugin.mjs` (`5/5`) and `python3 bench/skill_eval/run.py --self-test` pass, keeping `skills/metafs/SKILL.md` synced with `plugins/metafs/skills/metafs-workspace/SKILL.md`.
6. New CLI flags/errors/JSON fields are documented in [`docs/JSON_SCHEMA_V2.md`](docs/JSON_SCHEMA_V2.md), safety invariants include regression tests + `rv.Probe` hits, and release tags pass CI (`tla`, `test-linux`, `linux-reflink-smoke`, macOS `test`) before `./scripts/build_release.sh --check-tag`.
