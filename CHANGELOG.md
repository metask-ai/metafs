# Changelog

## v2.0.2 (2026-12-30)

Read-only `git` parity for host `sys warm`, two-tier progressive CLI help (`metafs help config` + rich subcommand `--help`), and a 58% smaller three-primitive `SKILL.md` (`4.5 KB`, zero comprehension regression on `H11–H14`). Keeps SQLite schemas unchanged (`state.db` `user_version = 5`, `resources.db` `user_version = 1`).

### Fixed
- **`sys warm --from host` read-only `git` shim parity (`src/cli/git_shim.zig`, `src/cli/exec_env.zig`, `src/cli/warm_cache.zig`)**: extracted `prepareReadonlyEnvForPaths`; host staging now uses `.tmp-stage-<pid>-<seq>/{work,ro-gitdir,index}` (preserving crash-cleanup prefix) and runs under the read-only `git` shim so read-only `git rev-parse` works while mutating `git` exits `126` and host `HEAD`/index stay untouched. Added paired fail-closed check on `ro_gitdir`/`index_path`, strict `readHeadSha` error handling, regular-file check (`st.kind == .file`) rejecting symlinked `.git/index` with `CLONE_FAILED`, and `defer` cleanup for `stage_index`.
- **Three-primitive plugin metadata & worker briefs (`plugins/metafs/`)**: replaced legacy `"four-surface"` prompts in `plugin.json` and `.codex-plugin/plugin.json`, aligned descriptions across AGY/Claude/Codex manifests, exposed `warm_cache` in `metafs_prepare_worker` schema description, and added `--lock` + `- Warm cache:` lines to `buildWorkerBrief`.

### Added
- **Rich `--help` & `metafs help config` (`src/cli/help.zig`, `src/cli/args.zig`, `src/cli/root.zig`)**: reorganized `metafs --help` by primitive (`Isolation`, `Resource`, `Cache`, `Observe & Repair`, `Other`) with addressing reference and added full version-locked config schema + per-command reference docs (`details` field added to `--help --json`).
- **Slim 3-primitive skills (`skills/metafs/SKILL.md`, `plugins/metafs/skills/metafs-{workspace,swarm}/SKILL.md`)**: cut `SKILL.md` from `10.7 KB` to `4.5 KB` (`51` lines) and `metafs-swarm/SKILL.md` from `9.9 KB` to `4.6 KB` (`53` lines) by removing v1 `adapters` baggage, clarifying relocatable vs path-pinned cache placement and `warm_dirs` pitfalls (array replacement, relative `exclude`, cold host `miss`, `hit` != compiler hit), and offloading flag lists and full schema to `metafs help`.
- **Zero-config `H14` eval scenario (`bench/skill_eval/scenarios_l2.py`)**: tests autonomous `.metafs/config.json` creation (`dist` in `exclude_dirs`, `apps/svc/build-cache` in `warm_dirs` excluding relative `tmp`) + host `sys warm` read-only `git rev-parse`.

## v2.0.1 (2026-12-30)

Linus-level hardening and performance release preparing `v2.0.x` for large real-world Zig/Rust monorepos (such as `metacodes`). Keeps SQLite schemas unchanged (`state.db` `user_version = 5`, `resources.db` `user_version = 1`).

### Fixed
- **FD-relative, `DT_UNKNOWN`-safe `warm_dirs` traversal (`src/cli/warm_cache.zig`)**: rewrote `snapshotWarmDirStats` and `pruneDirToBudget` to use depth-capped (`128`), FD-relative `openDir(..., .iterate = true, .follow_symlinks = false)` stacks with `entry.kind == .unknown` fallback (`statFile` no-follow), fixing Linux XFS `DT_UNKNOWN` skips and eliminating repeated path re-walks.
- **Avoid redundant harvest walk & zero-alloc `max_bytes == 0` path (`src/cli/warm_cache.zig`)**: `autoHarvestWarmDirs` passes `post.size_bytes` into `harvestOneWarmDir` to skip redundant size scans (and skips `pruneDirToBudget` when `wd.exclude.len == 0` and within budget); `pruneDirToBudget(..., 0)` delegates directly to `snapshotWarmDirStats`.
- **Concurrent warm target races (`src/cli/warm_cache.zig`)**: `resolveContainedWorkTarget(create_parents=true)` tolerates `PathAlreadyExists` with no-follow re-stat (rejecting symlinks/non-dirs); `cloneWarmDataAtomically` handles `NotDir` / `PathAlreadyExists` on atomic rename races.
- **Partial `--copy-build-cache` warm backfill (`src/cli/warm_cache.zig`, `src/cli/cmd_create.zig`)**: only skips `warm_dirs` actually copied from the source tree (`copied_build_dirs` live / source presence on `--dry-run`), allowing absent configured `warm_dirs` to still seed from warm cache.
- **`sys warm --json` stdout purity & host `default_excludes` (`src/cli/warm_cache.zig`, `src/cli/exec_env.zig`)**: added `redirect_stdout_to_stderr` on `BarrierSpawnOptions` / `RunWarmCmdOpts` (enabled only for `sys warm --json`) so noisy child stdout never corrupts the single-line JSON envelope; host `sys warm` staging now honors `repo.default_excludes_json`; `runCommandInStagingDir` gains `NESTED_POOLED_EXEC` check and `METAFS_LEASE_ID` parity.
- **`purgeWarmCaches` lock scope & live-PID safety (`src/cli/cmd_sys.zig`, `src/cli/warm_cache.zig`)**: moved `extractEmbeddedPid` to `warm_cache.zig`; released `BuildSlotsLock` (now also checking `resource_locks`) before scanning/deleting; skipped live-PID `.tmp-stage-*` / `.tmp-*` / `.old-*` entries and locked each `dirs/<slug>` entry individually via `warmDirLockName` before deletion.
- **Retry-loop commit waste (`src/store/slots.zig`)**: `acquireBuildSlotAndLocks` now commits on blocked retry iterations only when zombie slots or locks were reclaimed in *that* iteration.
- **Live `build.warm_max_mb` overlay & exact `MAKEFLAGS` (`src/cli/exec_env.zig`)**: `loadEffectiveNodeState` overlays live host `build.warm_max_mb`; `buildMakeflagsWithJobs` matches `-j`, `-j<digits>`, `--jobs`, `--jobs=`, and `--jobserver-` without false-matching `-jfoo`.
- **Doctor Step 4b dedup & v1→v2 migration warnings (`src/cli/doctor.zig`, `src/cli/cmd_create.zig`)**: scans nested `warm_dirs` parents from both host config and workspace `metadata_json`, deduplicating canonical parent directories; emits non-fatal warnings when legacy `.metafs/warm/{zig-warm-cache,rust-warm-target}` or v1 `default_adapters` remain without v2 config.
- **Plugin jail, Studio UI & docs parity (`plugins/metafs/`, `docs/JSON_SCHEMA_V2.md`, `README*.md`, `CONTRIBUTING.md`)**: allowed `--lock` and `--lock-wait-timeout` while dropping dead `--strict-cache` in `metafs-lib.mjs`; updated Studio UI `Active Build-Slot Leases` table to display `workspace_name`/`owner_token` and `ledger`; fixed command count (`27`), Layer-1 barrier wording (`non-bare; bare = false`), and `test_plugin.mjs` count (`9/9`).

## v2.0.0 (2026-12-30)

Language-agnostic 3-primitive architecture refactor (`Workspace`, `Resource`, `Cache`) deleting `src/adapter/` (`~4,000+` lines of compiler-coupled code removed; net `-2,400+` lines across Phase A) while preserving SQLite backward compatibility (`state.db` `PRAGMA user_version = 5`, `resources.db` `PRAGMA user_version = 1`, tolerant decoding for legacy v1.x `metadata_json`).

### Breaking Changes
- **Removed language adapters (`src/adapter/*`)**: deleted C++/Rust/Zig adapters and removed `adapters` / `default_adapters` / `--adapters` / `--strict-cache` / language-specific `sys warm` flags (`--adapter`, `--profile`, `--optimize`, `--step`, `--target`, `--features`, `--offline`). Repos declaring `"adapters"` in `.metafs.json` or `.metafs/config.json` now fail closed with exit `2` / `CONFIG_V1_ADAPTERS_REMOVED`. Replace with declarative `exclude_dirs` and `warm_dirs`.
- **Simplified `metafs sys warm`**: now accepts `metafs sys warm [<ws>|--from host|<ws>] [--jobs N] [--no-slot] [--lock <name>[:count]] [--lock-wait-timeout S] [--dry-run] [--json] -- <cmd...>`. Returns `NO_WARM_DIRS_CONFIGURED` if no `warm_dirs` are declared.
- **Removed hardcoded Rust `incremental/` stripping**: `stripIncrementalDirsUnderTarget` / `stripIncrementalDirsUnderAbsPath` deleted; `--copy-build-cache` now honors declarative `warm_dirs[].exclude` (e.g. `{"path":"target","exclude":["debug/incremental"]}`).
- **Hard redlines preserved**: zero shell hooks (`pre_exec`/`post_exec`/`on_rm`) or executable commands in Git-tracked `.metafs.json`; zero new `metafs cache seed/put` CLI subcommands.

### Added
- **Dynamic named resource locks (`src/store/slots.zig`, `src/store/sqlite.zig`, `src/cli/exec_env.zig`, `src/cli/args.zig`, `src/cli/doctor.zig`)**: added `resource_locks` table (additive `CREATE TABLE IF NOT EXISTS` in `state.db` & `resources.db`), `"resources": {"<name>": <cap>}` config (default capacity `1`), `--lock <name>[:count]` & `--lock-wait-timeout <S>` on `exec`/`try`/`sys warm`, canonical alphabetical deadlock-free acquisition (`METAFS_LOCKS`), independent slot vs. lock timeouts, composite peer DB accounting (`LOCK_TIMEOUT`, `LOCK_EXCEEDS_CAPACITY`, `ACTIVE_LEASE`), zombie lock detection/repair in `sys doctor`, `resource_locks` in `leases --json`, and `metafs sys lease revoke lock:<lock_id> --ack-unsafe`.
- **Universal parallel-job env vars (`src/cli/exec_env.zig`)**: pooled and unpooled `exec`/`env` now export `METAFS_BUILD_JOBS`, `CARGO_BUILD_JOBS`, `CMAKE_BUILD_PARALLEL_LEVEL`, and `MAKEFLAGS` (preserving caller flags), with thin `zig build -jN` shim decoupled from adapters.
- **Declarative `warm_dirs` CoW cache engine (`src/cli/warm_cache.zig`, `src/core/root.zig`)**: replaced language-specific warm buckets with `<repo_store>/warm/dirs/<slug>/{data, manifest.json}` (`schema_version = 4`), `exclude_dirs` and `warm_dirs: [{path, exclude, max_mb}]`, CoW seed on `create`, atomic lazy CoW seed before pooled `exec`, non-blocking auto-harvest on clean exit `0`, regular-file-only LRU eviction (zero directory `atime` poisoning), and strict symlink containment (`resolveContainedWorkTarget`).
- **Live-PID warm temp hygiene (`src/cli/doctor.zig`)**: Step 4b scans `.metafs/warm/{.tmp-stage-*, dirs/.tmp-*, dirs/.old-*}` and workspace-contained `*.metafs-seed.*` directories, skipping entries owned by live embedded PIDs (`extractEmbeddedPid`).
- **Plugin, MCP, Studio UI & Skill Bench v2.0.0 (`plugins/metafs/`, `skills/`, `bench/skill_eval/`)**: added `active_locks_count` and `resource_locks` to `metafs_overview`, hooks, and Studio UI (`dist/studio.html`); updated skills and added v2.0.0 scenario `H13` (`warm_dirs` + `resources` + `--lock`).

### Fixed
- **Canonical `METAFS_LOCKS` ordering (`src/cli/exec_env.zig`)**: sorted `resolveLockSpecs` output alphabetically by name to match lock acquisition order.
- **Fail-closed host config (`src/cli/exec_env.zig`)**: `loadEffectiveNodeState` now rejects invalid/legacy host `.metafs.json` / `.metafs/config.json` even when the node already has persisted `metadata_json`.
- **`cmdWarm` target validation order (`src/cli/warm_cache.zig`)**: validates non-host target existence and `ready` state before checking `warm_dirs.len == 0` or `--dry-run`.

## v1.2.1 (2026-12-30)

Foundation stabilization fixing split-brain lease accounting, non-bare Layer-1 `.metafs/.git` compatibility with `libgit2`/Cargo, in-worktree `-C` traversal in `git-shim=readonly`, and MCP `warm_cache` forwarding (`CLI v2` / `JSON_SCHEMA_V2` / `schema_version = 2`; `state.db` `user_version = 5` and `resources.db` `user_version = 1` unchanged).

### Fixed
- **Unified `CompositeResourceLedger` (`src/cli/cmd_ctx.zig`, `src/store/slots.zig`, `src/cli/exec_env.zig`, `src/cli/cmd_export_rm.zig`, `src/cli/cmd_snap_restore.zig`, `src/cli/cmd_sys.zig`, `src/cli/doctor.zig`, `src/cli/warm_cache.zig`)**: accounts and checks active/zombie build slot leases across both `$HOME/.metafs/resources.db` and `<repo>/.metafs/state.db` (deduped on `(holder_pid, pid_start_time_ms)`) without lock or transaction nesting, exposes `ledger_scope` (`"global" | "repo_fallback" | "composite"`) and per-lease `ledger` (`"global" | "repo_local"`) in `metafs leases --json`, probes `hasTable("build_slot_leases")` and falls back to `immutable=1` read-only peer DB handles under read-only/Seatbelt `METAFS_HOME`, and avoids touching `$HOME/.metafs` on read-only and `--no-slot` commands.
- **Non-bare Layer-1 clean-shield barrier (`src/cli/barrier.zig`, `src/cli/cmd_ctx.zig`)**: switched `.metafs/.git/config` from `bare = true` to `bare = false` and stopped writing (and auto-removes legacy) wildcard `.metafs/.gitignore` (`*`), unblocking `libgit2` and Cargo (`cargo test`, `cargo package --list --allow-dirty`) inside workspaces while keeping host `git clean -fdx` protection and automatically migrating existing repositories via `metafs sys doctor --repair`. Also matches `.metafs/.git/HEAD` directly so legacy/partial barrier configs never confuse host repo discovery.
- **In-worktree chained `-C <dir>` in `git-shim=readonly` (`src/cli/git_shim.zig`)**: resolves `-C <dir>` step by step via `realPathOwned` and enforces `isPathInsideWorkTree` so read-only Git queries across subdirectories inside `work/` work without relaxing `ro-gitdir`, `GIT_WORK_TREE`, `GIT_INDEX_FILE`, or `--no-ext-diff`/`--no-textconv` isolation.
- **MCP `warm_cache` forwarding (`plugins/metafs/scripts/mcp-server.mjs`)**: `metafs_prepare_worker` now forwards `warm_cache: data.warm_cache ?? null` from `metafs create --json`.

## v1.2.0 (2026-12-30)

Dual-layer configuration, ABI-keyed warm build caches, default-on self-populating Zig auto-harvest with true file-level LRU caps, and concurrency-hardened `warm_cache.zig` extraction (`CLI v2` / `JSON_SCHEMA_V2` / `schema_version = 2`; `state.db` `user_version = 5` and `resources.db` `user_version = 1` unchanged).

### Added
- **Dual-layer config (`.metafs.json` + `.metafs/config.json`) (`src/cli/exec_env.zig`, `src/cli/cmd_sys.zig`, `src/cli/cmd_create.zig`)**: supports optional gitignored `<repo>/.metafs/config.json` local overrides merged cleanly onto optional committed `<repo>/.metafs.json` (object sections deep-merge; individual `slots.<name>` and `bindings.shared.<name>` entries replace atomically; unknown or invalid fields in either layer fail closed).
- **Default-on self-populating Zig auto-harvest & budget/LRU controls (`src/cli/warm_cache.zig`, `src/core/root.zig`)**: enabled `adapters.zig.warm_cache_cow` by default, added `build.warm_max_mb` (default `4096`; `0` disables pruning/eviction), auto-harvested clean `metafs exec` Zig builds after lease release using non-blocking promote locks, relativized `.zig-cache/h/*.txt` manifests, and added `pruneZigCacheToBudget` (single-pass file-level `max(mtime, atime)` LRU on `o/` without bogus `h/<o_name>.txt` deletion) plus cross-bucket `evictWarmBucketsToBudget`.
- **`create` warm-cache observability & dry-run parity (`src/cli/cmd_create.zig`, `docs/JSON_SCHEMA_V2.md`)**: added `data.warm_cache.{zig,rust}` (`status`, `reason`, `provenance`, `warm_key`, `size_bytes`, `age_ms`) shared across `--dry-run` and live `create`, concise `warm=...` human summary output, and explicit `policy_map` `.empty` reset on miss/disabled/skipped.
- **Host-default `metafs sys warm` (`src/cli/args.zig`, `src/cli/warm_cache.zig`)**: accepts `metafs sys warm [<ws>|--from host|<ws>]`, defaulting directly to host `HEAD` without requiring a temporary workspace.

### Changed
- **ABI-keyed warm caches (`src/adapter/zig_lang.zig`, `src/adapter/rust.zig`, `src/cli/warm_cache.zig`)**: added `computeZigWarmKeyV2` (`zig_version`, `effectiveZigOptimize`, `target_triple`) and `computeRustWarmKeyV3` (`rustc_vv`, `profile`, `target_triple`, `features`, `effective_rustflags`), dropping `b0_tree_sha` (and `step` / `Cargo.lock`) from warm keys so caches survive across commits and steps; bumped warm manifests to `schema_version = 3` with `size_bytes` and `source_commit_sha`.
- **Modular extraction & honest docs/skills (`src/cli/warm_cache.zig`, `src/cli/exec_env.zig`, `plugins/metafs/skills/metafs-swarm/SKILL.md`, `README.md`, `README.zh-CN.md`)**: extracted the warm-cache subsystem into `src/cli/warm_cache.zig` (shrinking `src/cli/exec_env.zig` by `1520` lines) and updated docs/swarm skill text to match actual behavior.

### Fixed
- **Warm-cache race & poisoning hardening (`src/cli/warm_cache.zig`, `src/cli/cmd_sys.zig`, `src/cli/cmd_create.zig`)**: added `warmLockName` locking across `WarmStaging.promoteAtomic`, `maybeAutoHarvestZigWarmCache`, and `purgeWarmCaches`; skipped auto-harvest when ad-hoc `-Doptimize`/`-Dtarget` diverges from workspace ABI; added `ZigCacheMtimes` (`h/` + `o/`) and command-position `argvInvokesZig` so non-Zig commands never resurrect purged caches; added `already_present` check in `probeRustWarmTarget` to protect `--copy-build-cache` `target/`; removed dead array keys from `mergeJsonObjectKeys` and skipped `git.resolveTreeSha` on host `sys warm`.

## v1.1.7 (2026-12-30)

Self-update release adding the pure-Zig `metafs update` subcommand with SHA-256 verification and pre-swap binary validation (`CLI v2` / `JSON_SCHEMA_V2` / `schema_version = 2`; `state.db` `user_version = 5` and `resources.db` `user_version = 1` unchanged).

### Added
- **`metafs update` self-updater (`src/cli/cmd_update.zig`, `src/cli/args.zig`, `src/cli/root.zig`, `docs/JSON_SCHEMA_V2.md`, `docs/AGENT_INSTALL.md`, `README.md`, `README.zh-CN.md`)**: supports `--version <ver>`, `--check`, `--binary-only`, `--dry-run`, and `--json` without requiring a Git repo, `.metafs/`, or remote shell execution. Uses `METAFS_BASE_URL` (default `https://metafs.metask.ai`, supports GitHub Releases `.../releases` and `file://` for offline testing) and `METAFS_INSTALL_DIR` (defaults to the running binary's directory). Enforces strict single-entry 64-hex SHA-256 verification before extraction, pre-swap `<stage_bin> --version` validation before atomic replacement, `DEV_BUILD_SELF_UPDATE` protection for `.../zig-out/bin/metafs`, cryptographic lazy temp directories (`store.generateId` + atomic `createDir`), and best-effort sync of standalone skill, Antigravity plugin, and Claude Code / Codex offline marketplace.
- **Plugin jail guard & offline E2E suite (`plugins/metafs/scripts/metafs-lib.mjs`, `plugins/metafs/scripts/test_plugin.mjs`, `src/cli/e2e/contracts_test.zig`)**: blocked `metafs update` inside jailed workspaces and added an 8-scenario offline E2E test covering `--check`, `--dry-run`, verified install + skill/plugin sync, `--binary-only`, `already_latest`, tampered archive `CHECKSUM_MISMATCH`, `DEV_BUILD_SELF_UPDATE`, and broken-binary pre-swap `VERIFY_FAILED` rollback preservation.

### Fixed
- **Single-source version validator & CLI help parity (`src/cli/args.zig`, `src/cli/root.zig`, `src/cli/cmd_update.zig`)**: exported `args.normalizeReleaseVersion` shared by argument parsing and `cmd_update`, rejected trailing tokens on matching `SHA256SUMS.txt` lines, reported accurate `update_available` and canonical `effects.runtime_paths`, made Claude CLI plugin sync accept successful `update` after `add`, and listed `metafs version [--json]` in `metafs --help`.

## v1.1.6 (2026-12-30)

Zig warm-cache release adding clean-B0 Zig `sys warm`, `adapters.zig.warm_cache_cow` CoW seeding, and automatic Zig `0.16.0` `.zig-cache/h/*.txt` manifest relativization (`CLI v2` / `JSON_SCHEMA_V2` / `schema_version = 2` unchanged; `state.db` `user_version = 5` and `resources.db` `user_version = 1` unchanged).

### Added
- **Zig `sys warm` & `adapters.zig.warm_cache_cow` (`src/core/root.zig`, `src/adapter/zig_lang.zig`, `src/adapter/registry.zig`, `src/adapter/root.zig`, `src/cli/args.zig`, `src/cli/exec_env.zig`, `src/cli/cmd_create.zig`, `docs/JSON_SCHEMA_V2.md`)**: extended `sys warm` with `--adapter rust|zig`, `--optimize`, and `--step` (additive `adapter` field under `schema_version = 2`), added collision-free `computeZigWarmKeyV1`, opt-in `adapters.zig.warm_cache_cow` (`warm_step`/`warm_optimize`/`warm_target`) seeding `.zig-cache/` with `zig_warm_seeded` reported on `create`, and strict polyglot/cross-flag rejection.
- **Zig `0.16.0` manifest relativization (`src/cli/exec_env.zig`)**: added `relativizeZigCacheManifests` to rewrite version-`"0"` `prefix=0` `<canon_build_work>/<rel>` entries in `.zig-cache/h/*.txt` to `<rel>` before deleting `build_work` (preserving exact line order and failing safe on unknown manifest versions), enabling cross-path cache hits for unmodified Zig targets while binding validation to each workspace's own files.
- **Cross-path Zig+C & polyglot E2E coverage (`src/cli/e2e/toolchain_heavy_test.zig`, `src/cli/e2e/contracts_test.zig`, `src/cli/exec_env.zig`)**: verified zero new `o/` dirs across workspaces, `helper.o` reuse across `@import("msg.zig")` post-file edits, `git=false` isolation, polyglot `rust+zig` dispatch, and `relativizeZigCacheManifests` space-path/idempotency unit tests.

### Fixed
- **Warm-build isolation, DRY slot/staging lifecycle & LIFO defer order (`src/cli/exec_env.zig`)**: extracted `scrubGitEnvAndSetCeiling`, `verifyWarmReadyAndNoActiveLeases`, `WarmSlotGuard`, and `WarmStaging` shared by Rust and Zig `sys warm`; prevented warm builds from escaping into host `.git`; ensured `slot_guard.finalize` runs before deciding whether to remove staging `.tmp-*`.
- **Partial `cloneTree` cleanup & JSON v2 error envelopes (`src/cli/cmd_create.zig`, `src/cli/exec_env.zig`)**: cleaned up partial `target/` or `.zig-cache/` directories with warnings on `cloneTree` failures during warm seeding, and routed post-build warm I/O failures through `emitErrorWithOp` so `--json` always emits a valid JSON v2 error envelope.
- **`purgeWarmCaches` fast-path & `bindings_slots_test` flake (`src/cli/cmd_sys.zig`, `src/cli/e2e/bindings_slots_test.zig`)**: purged both `rust-warm-target` and `zig-warm-cache` while skipping `BuildSlotsLock` and `BEGIN IMMEDIATE` when neither bucket exists; fixed `u16` upper-bound port selection (`65535 - 100`).

## v1.1.5 (2026-12-29)

Production hardening release fixing 5 issues uncovered during live parallel AGY `/swarm` runs (`CLI v2` / `JSON_SCHEMA_V2` / `schema_version = 2` unchanged).

### Added
- **Multi-call `zig` PATH shim (`src/cli/zig_shim.zig`, `src/cli/exec_env.zig`, `src/main.zig`, `src/cli/e2e/exec_lease_test.zig`)**: prepend `<repo_store>/shims/zig/zig` symlink when the `zig` adapter is active and real `zig` exists on `PATH`, injecting `-j<METAFS_BUILD_JOBS>` into nested `sh -c 'zig build ...'` invocations without colliding with `git_shim` or failing when `METAFS_ZIG_SHIM_REAL` is stripped.

### Fixed
- **Default pooled build-slot fair-share cap & DRY `computeGrantedJobs` (`src/store/slots.zig`, `src/store/root.zig`, `src/cli/exec_env.zig`)**: cap default pooled grants (when `--jobs` is omitted and `max_jobs_per_ws == 0`) at `max(1, global_max / 2)` so parallel workspaces share build slots instead of one worker starving all siblings; explicit `--jobs <N>` still overrides up to `global_max`; unified `acquireBuildSlot`, `cmdEnv`, and `exec --dry-run` on `computeGrantedJobs`.
- **Actionable `SLOT_TIMEOUT` diagnostics (`src/cli/exec_env.zig`, `src/cli/e2e/exec_lease_test.zig`)**: report live `used/global_max jobs held across N active pooled lease(s)` and replace the misleading `"retry or pass --no-slot"` hint with guidance to inspect `metafs leases --json`, share slots with `--jobs <N>`, or reserve `--no-slot` for lightweight non-build commands.
- **Auto-exclude gitignored nested `.git` & linked worktrees (`src/git/base.zig`, `src/git/root.zig`, `src/git/tests.zig`, `src/cli/cmd_create.zig`, `src/cli/e2e/lifecycle_test.zig`)**: detect gitignored nested `.git` directories and registered linked worktrees (e.g. `.claude/worktrees/`) via `git worktree list --porcelain` + shallow `depth <= 2` probes, collapsing pure containers while preserving mixed sibling files and excluding them consistently from `cloneTree`, `scanIgnoredSeeds`, `copyHostIgnoredSeeds`, `removeClonedIgnoredEntries`, and `copySeedsFromWorkspace` / `materializeFromWsTree` (unignored nested `.git` remains fail-closed with `NESTED_GIT_UNSUPPORTED`).
- **Light read-only `PreToolUse` `--no-slot` routing & skill doc sync (`plugins/metafs/scripts/metafs-lib.mjs`, `plugins/metafs/scripts/test_plugin.mjs`, `skills/metafs/SKILL.md`, `plugins/metafs/skills/metafs-workspace/SKILL.md`, `plugins/metafs/skills/metafs-swarm/SKILL.md`)**: route pure read-only shell commands (`rg`, `ls`, `cat`, `git status/log/diff` under `readonly` shim, `find` without mutating flags, `sed -n`, bare `env`, etc. — rejecting command substitution `$()` / backticks and redirects) to `--no-slot` while keeping builds/tests/mutations pooled, and sync exec pooling docs.

## v1.1.4 (2026-12-29)

Reliability, hook-guardrail, agent-ergonomics, and skill-evaluation release following three rounds of line-by-line review (`CLI v2` / `JSON_SCHEMA_V2` / `schema_version = 2` unchanged).

### Added
- **O(1) snapshot inheritance trailers (`src/git/refs.zig`, `src/git/checkpoint.zig`, `src/cli/cmd_snap_restore.zig`, `src/cli/cmd_create.zig`, `docs/RFC_V2_DOMAIN_MODEL.md`)**: `snap` now writes optional `MetaFS-Public-Base` and `MetaFS-Host-Dirty` commit trailers so `pin:` / `<sha>` recovery resolves inheritance in O(1) without history walks.
- **Value-aware per-command `--help` & `help <topic>` (`src/cli/args.zig`, `src/cli/root.zig`)**: consolidated CLI usage into one `args.zig` table and implemented value-aware `--help` / `-h` parsing (supporting `--json`, rejecting unknown `sys` subcommands, and treating `-m -h` / `-m --help` as literal messages).
- **`SubagentStart` hooks for Claude Code & Codex (`plugins/metafs/hooks/hooks.json`, `plugins/metafs/templates/codex-hooks.json`, `plugins/metafs/scripts/claude-hook.mjs`)**: injects workspace boundary guidance at subagent startup (including cwd-inferred `work/` sessions without `METAFS_NODE_ID`).
- **Chinese Agent/Harness Skill Evaluation Bench (`bench/skill_eval/`)**: local-only (excluded from release tarballs and CI) deterministic bench with 17 scenarios (`H0`–`H12`, `O1`–`O3`), transparent `metafs`/`git` PATH shims, Hard-Veto oracles, paired concurrent DB-slot isolation checks, and 17 adversarial/unit self-tests.

### Fixed
- **`work/` host auto-discovery & `sys init --ws-root` canonicalization (`src/cli/cmd_ctx.zig`, `src/cli/cmd_sys.zig`)**: validated the Layer-2 barrier content before auto-discovering host repos from `work/`, and unified `sys init --ws-root` resolution on canonicalized `cwd_canon` without creating `.metafs/` on rejected paths.
- **Pinned dirty-host snapshot export semantics (`src/cli/cmd_export_rm.zig`, `src/cli/e2e/git_safety_test.zig`)**: added `resolveDirtySnapshotBaseSha` (with cycle detection and `FORK_ONTO_BASE_FORBIDDEN` rejection for forked dirty snapshots) so `export pin:<dirty> --onto base` anchors at the owning synthetic dirty base, and fixed `includes_host_dirty` on both dry-run and live snapshot exports.
- **Unborn `.base` dirty classification & default `port_pool.base` alignment (`src/cli/cmd_create.zig`, `src/cli/e2e/bindings_slots_test.zig`)**: marked unborn `.base` commits dirty and aligned default `port_pool.base` with `~/.metafs/resources.json` `port_range.min`.
- **Plugin barrier bypass & workspace-mode guardrails (`plugins/metafs/scripts/metafs-lib.mjs`, `plugins/metafs/scripts/claude-hook.mjs`, `plugins/metafs/scripts/pre-tool-use.mjs`, `plugins/metafs/scripts/test_plugin.mjs`)**: skipped MetaFS Layer-1/2 `.git` barriers in `findGitRoot`, added `extractWriteTargetPath` (`write_file.Path`) and `METAFS_WORK_DIR` support, hoisted worktree denials into workspace mode, and expanded Claude/Codex hook tests to `37/37`.

### Changed
- **Refined agent skill guidance & fast-mode hook probes (`skills/metafs/SKILL.md`, `plugins/metafs/skills/metafs-workspace/SKILL.md`, `plugins/metafs/skills/metafs-swarm/SKILL.md`)**: documented `--jobs <N>`, default pooled `exec` serialization, required `--seeds` for `pin:`/`<sha>`, and subagent directory awareness; switched `PreToolUse` / `SubagentStart` repo probes to zero-subprocess `isMetaFsRepoSync(..., { fast: true })`.

## v1.1.3 (2026-12-29)

Engineering hygiene release fixing Claude Code plugin upgrades in `install.sh`, enabling selective TLA+ verification, and accelerating CI/Release pipelines.

### Fixed
- **Claude Code plugin upgrade in `install.sh` (`install.sh`, `plugins/metafs/scripts/test_plugin.mjs`)**: run `claude plugin marketplace update metafs` and `claude plugin update metafs@metafs` in `install_claude_from_marketplace()` so upgrades refresh `~/.claude/plugins/installed_plugins.json` and plugin cache directories instead of silently leaving older cached versions behind; added `PASS 9/9` POSIX syntax and isolated `file://` auto-install/upgrade/uninstall contract test.

### Changed
- **Selective TLA+ runner (`scripts/check_tla.sh`)**: accept optional spec names on CLI (zero args still runs all 6 specs; unknown spec exits `2`).
- **Faster CI & parallel Release pipelines (`.github/workflows/ci.yml`, `.github/workflows/release.yml`)**: split `tla-core-and-trace` (always-on) from `tla-lifecycle-v2` (gated on `specs/tla/`, `scripts/check_tla.sh`, and `ci.yml` changes); switched self-hosted macOS runner to `use-cache: false` with a persistent local `$RUNNER_TOOL_CACHE/metafs-zig-cache-0.16.0` (2 GiB cap via `$GITHUB_ENV`); gave Linux jobs distinct Zig `cache-key` values to stop matrix cache collisions; started `build-macos` in parallel from `t=0` uploading `release-dist` to a fast `ubuntu-latest` `publish` job; dropped redundant Linux `ReleaseSafe` build; and added `sync_static_only` dispatch for rapid static R2 updates.

## v1.1.2 (2026-12-29)

Fixes 3 real bugs caught during live end-to-end verification across Antigravity (`1.6.5`), Claude Code (`2.1.354`), and Codex (`0.179.0`), and switches macOS CI/release runners to self-hosted `AppledeMac-Studio`.

### Fixed
- **Claude Code / Codex inside-workspace write guard bypass (`plugins/metafs/scripts/claude-hook.mjs`, `plugins/metafs/scripts/metafs-lib.mjs`)**: added `findHostRepoRootFromWorkspace` and symlink normalization (`resolveRealPathFollowingDangling`) so `Write`/`Edit` guardrails bypass the Layer-2 (`<repo>/.metafs/nodes/.git`) and Layer-1 (`<repo>/.metafs/.git`) barriers, normalize macOS `/tmp` -> `/private/tmp`, and block writes to `<repo>/.git/`, `<repo>/.metafs/**` (outside own `work/`), and `~/.metafs/{state,resources}.db*`.
- **Antigravity cross-repo `run_command` auto-wrap (`plugins/metafs/scripts/metafs-lib.mjs`, `plugins/metafs/scripts/pre-tool-use.mjs`)**: passed caller `cwd` into `evaluateJailToolCall` and prefixed `cd '<hostReal>' && ` on both wrapped shell commands and allowed `metafs` invocations whenever the subagent's shell cwd differs from `jail.host` (preventing `TARGET_NOT_FOUND` on cross-repo subagent tasks).
- **Read-only `metafs leases` and `metafs sys resources ls` in read-only sandboxes (`src/store/sqlite.zig`, `src/cli/exec_env.zig`, `src/cli/cmd_sys.zig`)**: added `Db.openFileReadOnlyImmutable` (`SQLITE_OPEN_READONLY | SQLITE_OPEN_URI` with `?immutable=1`) and automatic fallback + warning when `~/.metafs/resources.db` cannot create/write WAL `-shm` (fixing `DB_QUERY_FAILED` inside Codex `workspace-write` sandbox).

## v1.1.1 (2026-12-29)

Reliability hardening, 3-layer runtime verification, modular CLI/E2E architecture, CI acceleration, honest guardrail positioning, and pre-release API/documentation alignment (`CLI v2` / `JSON_SCHEMA_V2` / `schema_version = 2` unchanged).

### Added
- **3-layer Runtime Verification (`src/core/rv.zig`, `src/store/ledger_trace.zig`)**: compiled-in `OpStep`/`OpStatus` DFA, per-step strongly typed `op_journal` payloads, fail-closed `INTERNAL_INVARIANT_VIOLATION` exits, zero-cost-in-release `core.rv.Probe` (`sometimes`) assertions across 27 critical protocol branches, and **Layer 3 ground-truth SQLite delta trace validation** (`specs/tla/MetaFSResourceLedgerTrace.tla`, `./scripts/check_tla_trace.sh`, `12/12` actions + `3/3` Red-Phase rejections).
- **Differential & binary fuzzing for `index_fast` (`src/git/tests.zig`)**: 30-step PRNG differential fuzz vs `git write-tree`, deterministic `racy-git` verification, 256-case adversarial binary index parser fuzz, and 64-bit Linux ABI comptime guard (`src/cow/linux.zig`).
- **Cloudflare R2 CDN distribution (`https://metafs.metask.ai`) & 1-prompt agent onboarding (`install.sh`, `README.md`, `README.zh-CN.md`, `.github/workflows/release.yml`)**: moved default prebuilt download origin from GitHub Releases to Cloudflare R2 (`metafs-releases` / `https://metafs.metask.ai`) with mandatory SHA-256 verification; upgraded `install.sh` with `--auto`, `--with-skill`, `--with-antigravity`, `--with-claude`, `--with-codex`, `--init-codex-hooks`, and `--uninstall` using offline plugin/marketplace bundles embedded in each release tarball; added top-of-README 1-prompt setup for coding agents.
- **Unified 3-harness plugin support (Antigravity + Claude Code + Codex)**: added native `.claude-plugin/plugin.json`, `hooks/hooks.json`, `.claude-plugin/marketplace.json`, `.codex-plugin/plugin.json`, `.codex-plugin/mcp.json`, `.agents/plugins/marketplace.json`, `templates/codex-hooks.json`, and shared `scripts/claude-hook.mjs` (`SessionStart` + `PreToolUse` blocking `EnterWorktree`, `Agent(isolation:"worktree")`, `git worktree add`, and workspace `git init`/`.metafs` writes), validated against native `claude plugin validate`, `codex plugin marketplace add` / `codex plugin add`, and `test_plugin.mjs` `8/8`.
- **Release hygiene gates (`scripts/build_release.sh`, `.github/workflows/release.yml`)**: automated cross-manifest version sync checks across Zig, Antigravity, Claude Code, Codex, MCP server, and Studio UI; standalone vs. plugin `SKILL.md` parity verification; `test_plugin.mjs` gating on both Linux and macOS release jobs; and optional Cloudflare R2 upload step on tag publish.

### Changed
- **Honest guardrail positioning**: clearly positioned MetaFS as a CoW workspace manager and build-slot orchestrator (`git worktree`++) — **not** an OS kernel security sandbox — replacing `"Hard Path-Jail"` / `"Hard OS Isolation"` overclaims with accurate `"Path-Remapping Guardrail"` / `"Scoped Process Env + Read-Only Git Shim"` descriptions across READMEs, `SECURITY.md`, plugin rules/docs/skills, MCP tool metadata, RFCs, and `COVERAGE_MATRIX.md`.
- **Modularized CLI & parallel E2E suites**: split the 7,565-line `src/cli/commands.zig` into a thin facade + 7 domain modules (`cmd_ctx`, `cmd_fs`, `cmd_sys`, `cmd_snap_restore`, `cmd_create`, `cmd_export_rm`, `cmd_query`); refactored monolithic E2E into 4 native multi-core parallel suites (`suite_core`, `suite_safety`, `suite_runtime`, `suite_synthesis`) plus opt-in `zig build test-toolchains`; split dual `linux-musl` `ReleaseSafe` builds into a parallel CI matrix job (`test-linux` down to ~1 min).
- **Dropped legacy pre-`v1.0` migration & v1 TLA+ baggage**: removed unused `v3 -> v4` / `v4 -> v5` SQLite migrations, `clone_nodes` sentinel view, dead `formatMigratedPinRef`/`renameRefCreateThenDelete` helpers, and superseded `specs/tla/MetaFSNodeLifecycle.tla` (`6/6` active TLA+ specs + Layer 3 trace validation).
- **Aligned all docs & API schemas**: synced `docs/JSON_SCHEMA_V2.md` (`BARRIER_FAILED`, `SLOT_RESOURCE_EXHAUSTED`, `CURSOR_*CLEANUP_FAILED`, `sys resources`), `SECURITY.md`, `CONTRIBUTING.md`, `specs/tla/COVERAGE_MATRIX.md`, and `bench/test_track3_ref_stress.py`; scrubbed a leaked local path in `plugins/metafs/README.md`.

### Fixed
- **macOS `tmutil` 11 s stall & `racy-git` CI flake**: replaced `tmutil addexclusion` subprocesses with native `setxattr` (`src/cow/`), bounded ref-lock retries, and pinned per-worktree `mtime` in the `racy-git` test.
- **`index_fast` empty untracked directory fallback cliff**: moved empty-dir handling post-`check-ignore` (`allNonIgnoredAreEmptyDirs` in `src/git/checkpoint.zig`) so ignored directories incur zero extra syscalls and Tier 1 stays hot.
- **Systems invariants & concurrency hygiene**: fixed non-atomic `env_cached_ptr` race in `src/store/ledger_trace.zig` (single atomic `usize` word), fixed tautological PGID assert in `src/cli/exec_env.zig`, added `validateSingleComponentName` on `*At` primitives in `src/cow/posix_fs.zig`, and fixed 4 exit-code/error-code mismatches (`CONFIG_READ_FAILED` in `src/cli/exec_env.zig`, `REMOVE_FAILED` in `src/cli/cmd_sys.zig`).
- **Zero global `~/.metafs/` writes on `sys init`, read-only commands, and `--dry-run` (`src/cli/cmd_ctx.zig`, `src/cli/cmd_sys.zig`)**: gated host resource ledger directory/DB creation on mutating live host-resource commands only, and added 24h TTL pruning on plugin hook temp cache (`plugins/metafs/scripts/metafs-lib.mjs`).

## v1.1.0 (2026-12-28)

### Added
- **Project-local `<repo>/.metafs/` single-layout storage & pure host resource ledger** (`docs/RFC_LOCAL_STORAGE_AND_SLOTS.md`): self-contained relocatable `<repo>/.metafs/` (two-layer `.git` barrier, `state.db` `PRAGMA user_version = 5`, `locks/`, `nodes/`, `runtime/`, `ephemeral/`, `warm/`, `cache/`, `shims/readonly/`) paired with zero-project-metadata `~/.metafs/resources.db` (`PRAGMA user_version = 1`, safe port range `20000–29999`, `METAFS_HOST_RESOURCES=local` / `LOCAL_RESOURCE_POOL_FALLBACK`).
- **Flexible declarative `key:value` `.metafs.json` `"slots"`**: `pool`, `port`, `template`, and `const` entries exposed via `bindings.{json,env}`, `METAFS_SLOT_*`, and `show`/`ls` JSON (`SLOT_RESOURCE_EXHAUSTED` on exhaustion).
- **Host resource ledger CLI (`26` operational CLI v2 commands total)**: added `sys resources ls` and `sys resources release <owner_token>`.
- **Antigravity plugin & MetaFS Studio MCP App (`plugins/metafs/`)**: `3` eager model-visible MCP tools (`metafs_overview`, `metafs_prepare_worker`, `metafs_studio`), `3` app-only Studio tools (`app_studio_state`, `app_studio_diff`, `app_studio_action`), self-contained `ui://metafs/studio.html`, `PreToolUse` Path-Jail for `invoke_subagent(TypeName: "self", Workspace: "inherit")`, and `test_plugin.mjs` in CI.
- **Formal verification (`7/7` TLA+ specs)**: added `MetaFSGitStorage.tla`, `MetaFSPreToolJail.tla`, and `MetaFSResourceLedger.tla`; pinned `tla2tools.jar v1.8.0` SHA-256 in `scripts/check_tla.sh`.
- **One-line POSIX installer (`install.sh`)**: `curl -fsSL https://raw.githubusercontent.com/metask-ai/metafs/main/install.sh | sh` with mandatory SHA-256 verification.

### Changed
- Rewrote `README.md` and `README.zh-CN.md` as developer- & AI-agent-focused homepages aligned with current `main`.
- Updated `docs/JSON_SCHEMA_V2.md`, `docs/RFC_LOCAL_STORAGE_AND_SLOTS.md`, `src/cli/args.zig` / `src/cli/root.zig` / `src/store/sqlite.zig` comments, and `scripts/build_release.sh` (now bundles `docs/RFC_LOCAL_STORAGE_AND_SLOTS.md` and `plugins/metafs/`).
- Added `timeout-minutes: 60` on CI/Release jobs (`test-macos`, `test-linux`, `release`) so regressions fail fast instead of hanging 6 hours.

### Fixed
- **`.metafs/` / `.git/` recursive seed cloning (`src/git/seeds.zig`, `src/cli/commands.zig`, `src/cow/parallel_walk.zig`)**: excluded root `.metafs` and `.git` (even via `info/exclude` or `seed_include`) via `isBuiltinReservedSeedPath`, and added a `(dst_dev, dst_ino)` self-containment guard in `cloneTreeParallel` returning `CowError.SymlinkEscape`. Previously caused Linux `E2E 2` to recurse infinitely in `parallel_walk` and macOS APFS `clonefileat` to silently clone `<repo>/.metafs/` into `work/.metafs/` during `--seeds host` creation.
- **Linux reflink `SIGKILL` test DB path (`bench/run_linux_reflink_e2e.py`)**: updated `test_5_sigkill_recovery` to query `build_slot_leases` from `resources.db` instead of `state.db`.

### Honest Boundaries
- **`PreToolUse` Path-Jail** is a harness-layer guardrail (not an OS kernel sandbox); untrusted shell scripts running inside `metafs exec` can still access host files unless isolated in a container or VM.
- **`.git/info/exclude`** hides `.metafs/` from Git and ripgrep, though raw `find` or unconfigured IDE indexers may still traverse it.
- **`install.sh`** is POSIX-syntax checked (`sh -n`, `bash --posix -n`) and macOS `aarch64` E2E verified; native Linux/BusyBox container smoke testing is not yet wired into CI.
- Existing `v1.0.0` boundaries (`ro-gitdir` guardrail vs sandbox, non-interactive `try`/`exec`, Linux `50k` / `btrfs_subvol` unverified) continue to apply.

## v1.0.0 (2026-12-27)

Git-grade orthogonal 5-object domain model (`CLI v2` / `JSON_SCHEMA_V2`, `schema_version = 2`, SQLite `PRAGMA user_version = 4`), tombstone-free O(1) deletion, detached `ro-gitdir`, formal TLA+ v2 verification, and hard cut from `v1` commands and `--force`.

### Breaking Changes (Hard Cut to `CLI v2`)
- **Zero `v1` aliases, zero `DEPRECATED` shims, zero `--force`**: removed commands (`list`, `tree`, `checkpoint`, `commit`, `rollback`, `init`, `doctor`, `gc`, `warm`, `pool`), `--force`, `fork --at`, `diff --against`, `gc --purge-tombstones`, and `doctor --revoke-lease` all return exit `2` (`CLI_V1_REMOVED` / `FORCE_FLAG_REMOVED`) with exact `v2` replacement hints.
- **`JSON_SCHEMA_V2` (`schema_version = 2`)**: unified `op_id`, `dry_run`, and isomorphic `effects` envelope (`snapshots_created`, `refs_written`, `refs_deleted`, `workspaces_mutated`, `facets_touched`, `runtime_paths`, `degradations`) across all 24 canonical commands (`sys init`, `sys doctor`, `sys gc`, `sys pool init`, `sys warm`, `sys lease revoke`, `create`, `snap`, `restore`, `export`, `rm`, `pin`, `unpin`, `exec`, `ls`, `show`, `diff`, `refs`, `leases`, `ops`, `env`, `fork`, `try`, `status`). Renamed `ACTIVE_BUILD_LEASE` -> `ACTIVE_LEASE`.
- **No tombstones / no `host_root` row**: `NodeState` reduced from 5 states to 4 live states (`creating | ready | deleting | corrupted`) + `absent` (`deleted_workspaces` audit table). `pin-<seq>` refs renamed to `branch/<seq>`.

### Added
- **5-Object Orthogonal Domain Model (`docs/RFC_V2_DOMAIN_MODEL.md`, `src/core/{address,effects}.zig`)**: irreducible `Snapshot`, `Workspace`, `Root`, `Lease`, and `Op` objects with uniform `<tree>` / `<snapshot>` / `<range>` grammar (`host`, `<ws>`, `id:<id>`, `path:<dir>`, `pin:<name>`, `<tree>@<sel>`, 7–40 hex SHA).
- **SQLite `v4` & Safe `v3 -> v4` Auto-Migration (`src/store/`)**: Git is the sole survival/ref authority (`node_git_refs`, `checkpoints`, and `clone_nodes` dropped; `workspaces`, `snapshot_cache`, `deleted_workspaces` added; `public_base_sha` and monotonic `next_seq` preserved; no `common_git_dir_path` column in `repos`). Auto-migration checks quiescence (`MIGRATION_REQUIRES_QUIESCENT`, exit `3`), writes `state.db.v3.bak`, renames `pin-<seq> -> branch/<seq>`, pins live-child-referenced tombstones under `refs/metafs/pins/migrated-*`, removes pruned-node private refs, and migrates tombstones to `deleted_workspaces`.
- **Git-SoT `refs/metafs/*`, `pin`/`unpin`, 4-Quadrant `diff`, Snapshot `export`, and Cache Rebuild (`src/git/refs.zig`, `src/cli/`)**: pure Git atomic CAS `pin`/`unpin` (0 `NodeLock`, `op_id: null`), `create --from <tree>` auto-`snap` / `--no-snap-source` / `born_dirty` / `--require-clean`, strict `--seeds <tree>|none` on `pin:`/`<sha>` (`SEEDS_FLAG_REQUIRED`, `SEED_SOURCE_DELETED`), 4-quadrant zero-index-mutation `diff <range>`, `export <ws|snapshot>` (0 `NodeLock` on snapshots, fork flattening via `public_base_sha`), `restore --clean-ignored` / `--snap-first` / `--discard-changes` / `DIRTY_WORKTREE` guard, `sys doctor --rebuild-cache` (Stop Rule 1/2 + foreign `MetaFS-Node` Skip Rule), `ls --deleted`, `show <ws|snapshot>`, `refs`, `ops [--all] [--node]`, and `status <ws>`.
- **Detached `ro-gitdir` Read-Only `git` Isolation (`src/cli/git_shim.zig`, `src/git/base.zig`)**: `<node_dir>/ro-gitdir/` (`0755` dir, detached `0444` `HEAD` at `cursor_commit_sha` + canonical `0444` `commondir`) resolved via pure-Zig `resolveCommonGitDir` (regular repos and `--relative-paths` linked worktrees). Never a GC root, never registered in `.git/worktrees/`, isolates host branch/commit/merge/rebase state, refreshes under `NodeLock` strictly before `BuildSlotsLock`, and fails closed with exit `126` when missing/corrupt.
- **Non-Interactive Batch `try` (`src/cli/exec_env.zig`)**: runs `snap` -> `exec` (PGID-managed) and auto-restores on non-zero exit or `SIGINT`/`SIGTERM` after waiting for child PGID exit and lease release (keeping edits on exit `0`; `SIGKILL` emits manual `restore_hint`).
- **TLA+ V2 Formal Model (`specs/tla/MetaFSNodeLifecycleV2.tla`)**: `4/4` TLA+ specs pass via `./scripts/check_tla.sh` (`5,577,299` states generated, `825,702` distinct, `71/71` actions, `14/14` invariants, `0` errors).

### Fixed (Caught by TLC in `MetaFSNodeLifecycleV2.tla`)
- **External `restore` TOCTOU reachability race (`ReachableDagClosed`)**: removed `restore` from `LiveInFlightTarget` and re-verified `target` reachability + DAG closure atomically when publishing `cursor` / `cursor-next`.
- **External `restore` `A -> B` single-ref drop (`LiveWorkspaceCursorReachable`)**: replaced direct `cursor` overwrite with a 6-step transient `refs/metafs/nodes/<id>/cursor-next` staging protocol so `cursor -> A` remains rooted until SQLite commits and promotes `cursor: A -> B`, with pre-Step-3 abort and post-Step-3 promote recovery in `sys doctor --repair`.

### Honest Boundaries
- **`ro-gitdir` / `--git-shim=readonly`** is a guardrail against accidental AI agent mutations, **not** an OS-level security sandbox (host/global `.gitattributes` `filter.*` drivers remain outside the shim rewrite boundary).
- **`try` and `exec`** are non-interactive batch only (`SIGKILL` cannot run auto-restore).
- **MCP Server** is deferred to `v1.1.0+` (CLI `--json` only in `v1.0.0`).
- **Native Linux `btrfs`/`xfs` verification** for `CLI v2` is executed via CI `linux-reflink-smoke`; `btrfs_subvol` and `bcachefs` remain unverified.
- **`50k` latency measurements** remain macOS APFS (`getattrlistbulk`) only; Linux `statx` is unbenchmarked at `50k`.
- **`bindings` / `min_free_disk_mb`** boundaries from `v0.3.0` continue to apply.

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
