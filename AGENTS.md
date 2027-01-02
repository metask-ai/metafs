# MetaFS Agent Contributor Constitution (`v2.1.2`)

Mandatory guardrails for every AI coding agent working in MetaFS.

## 1. Required Reading Before Editing `src/`, `build.zig`, or `specs/tla/`
- [`docs/internal/ARCHITECTURE.md`](docs/internal/ARCHITECTURE.md) — 4D domain model,
  two-plane SQLite invariants, module DAG, lock hierarchy, and 3-layer RV/TLA+ architecture.
- [`docs/internal/ENGINEERING_DISCIPLINE.md`](docs/internal/ENGINEERING_DISCIPLINE.md) — 7 hard
  anti-bloat rules and verified Zig `0.16.0` / `O_NOFOLLOW` filesystem idioms.
- [`docs/JSON_SCHEMA_V2.md`](docs/JSON_SCHEMA_V2.md) & [`CONTRIBUTING.md`](CONTRIBUTING.md) —
  frozen `CLI v2` (`schema_version: 2`) wire contract and verification gates.

## 2. Dogfood Workspace Isolation (Never `git worktree`)
- Follow [`skills/metafs/SKILL.md`](skills/metafs/SKILL.md): isolate parallel work inside CoW
  workspaces via `metafs create` / `metafs fork` (or `metafs_prepare_worker` in multi-agent swarms)
  and land commits cleanly via `metafs export` — **never** `git worktree`.
- Run compilations and test suites through pooled `metafs exec <ws> -- <cmd...>`. Reserve
  `--no-slot` strictly for lightweight read-only checks or long-lived servers; **never** bypass
  `SLOT_TIMEOUT` on heavy builds with `--no-slot`.

## 3. 4D Orthogonality, Module DAG & Lock Hierarchy
- Keep the 4 dimensions orthogonal: **Isolation ↔ `Workspace`**, **Cache ↔ `WarmDir`**,
  **Resource ↔ `Slot & Lease`** (`<repo>/.metafs/state.db` `uv=5` vs. zero-project-metadata
  `~/.metafs/resources.db` `uv=1`), and **Trajectory ↔ `Step`**.
- Obey the unidirectional `build.zig` DAG:
  `core` -> `{store (+ cwd_relative sqlite3), cow, git}` -> `cli` -> `metafs` -> single-link
  6-shard `e2e` (`src/cli/e2e/suite_all.zig`). Zero sideways imports; zero `src/adapter/` shims.
- Obey strict lock order: `store.lock` -> `nodes/<id>.lock` (`src -> new` on fork) ->
  `resources.lock` -> single-DB `BEGIN IMMEDIATE` (`state.db` **OR** `resources.db`, never both).
  Read-only commands and `--dry-run` take **0** blocking locks and write **0** sidecars (`metafs-ro-wal`).

## 4. Anti-Bloat, Zig `0.16.0` & Verification Redlines
- **Fix boundary violations, never symptom-patch (`严禁头痛医头脚痛医脚`)**: keep `stat-first`
  `seeds_digest` budgets tight (`4 MiB`/`16 MiB`/`512` entries, 0 file bytes read on overflow ->
  `null`); move caches to `warm_dirs` or `exclude_dirs`.
- **No half-Bazel / half-container**: no `PATH` binary hashing, no caller-env HMAC, no hashing
  `warm_dirs`/`exclude_dirs`, and no Landlock/Seatbelt syscalls.
- **Reuse before inventing (`> 300` net LOC = design smell)**: the `13` `state.db` and `4`
  `resources.db` tables are frozen; reuse `steps`, `core.policy_match`, `git.worktree_fd`, and
  `args.FlagCursor`.
- **Exact Zig `0.16.0` & `O_NOFOLLOW`**: use `std.process.Init`, `Io.File.Writer.flush()`,
  unmanaged `.empty` collections, `std.testing.allocator` (0 leaks), and FD-anchored
  `openDir(.{ .follow_symlinks = false })` — **never** `Dir.walk()` on mutable trees.
- **Black-box oracles & fast inner loop**: keep `metafs exec` 100% pipe-pure and `CLI v2` free of
  `v1` aliases; validate E2E in `suite_all.zig` (`<30s`) via `oracle.zig`,
  `verification_oracle_test.zig`, and real `TestFailpoint` + `sys doctor --repair` (never fake SQL
  rows), backed by [`specs/tla/COVERAGE_MATRIX.md`](specs/tla/COVERAGE_MATRIX.md) (`<15s` TLA+).
