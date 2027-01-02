# MetaFS Internal Architecture (`v2.1.3`)

Single source of truth for MetaFS `v2.1.3` (`CLI v2` / `JSON_SCHEMA_V2`) internals.
Pair this manual with:
- [`ENGINEERING_DISCIPLINE.md`](ENGINEERING_DISCIPLINE.md) — 7 anti-bloat rules & Zig `0.16.0` safety idioms
- [`../JSON_SCHEMA_V2.md`](../JSON_SCHEMA_V2.md) — frozen `schema_version: 2` CLI wire contract & exit codes
- [`../../specs/tla/COVERAGE_MATRIX.md`](../../specs/tla/COVERAGE_MATRIX.md) — TLA+, trace, and RV traceability

---

## 1. Architectural Philosophy & Non-Goals (`"不属于自己的问题绝不强行解决"`)

MetaFS is a **Git-aligned four-dimensional workspace substrate** built on OS Copy-on-Write
(`clonefileat(2)` on macOS APFS; `ioctl(FICLONE)` on Linux `btrfs`, `xfs (reflink=1)`, and
`bcachefs`, with explicit `copy_fallback` preview on `ext4`/`overlay` and `metafs sys pool init`
loopback CoW pools).

Its core design law is strict domain honesty: **expose real filesystem, Git, and process-group
semantics through minimal orthogonal primitives and explicit `effects` envelopes, and refuse to
solve problems that belong to the OS kernel, container runtime, or build system.**

### Explicit Non-Goals (and Why MetaFS Rejects Them)

1. **No FUSE, overlay daemon, or custom CAS/CDC object store**:
   Virtual filesystems inject syscall latency on every `stat`/`open`, break `mmap` and inode
   assumptions inside compilers, and duplicate Git's battle-tested content-addressable DAG.
   MetaFS materializes real POSIX directories via kernel CoW and stores every immutable snapshot
   as a standard 40-hex Git commit object.
2. **No OS security sandboxing (containers, namespaces, Landlock, Seatbelt, seccomp)**:
   MetaFS coordinates collaborating humans and coding agents sharing a host or container.
   Containing untrusted or hostile code belongs to real container/VM runtimes. (`0444 ro-gitdir`,
   `--git-shim=readonly`, and harness `PreToolUse` path remapping are ergonomic anti-footgun
   guardrails, never kernel security boundaries.)
3. **No Bazel/Nix hermetic `PATH` or ambient-environment build hashing**:
   Hashing compiler binaries along `PATH`, computing caller-environment HMACs, or hashing mutable
   build caches (`warm_dirs`) produces false misses and fragile half-hermeticity. MetaFS tracks
   workspace-scoped `(state_digest, seeds_digest, git_shim, argv)` causality and leaves hermetic
   toolchains to Nix or Bazel.
4. **No language-specific compiler shims or adapters (`src/adapter/`, `zig_shim`)**:
   Retired in `v2.0.0`. Injecting `RUSTC_WRAPPER`, `--remap-path-prefix`, or language-specific
   wrappers coupled MetaFS to compiler quirks and yielded `0%` cross-path `sccache` hits.
   Declarative `warm_dirs`, `exclude_dirs`, and `slots` stay 100% toolchain-agnostic.

---

## 2. Symmetrical 4D Orthogonal Domain Model & Storage Invariants

OS CoW is the underlying physical cloning substrate, never a user-facing dimension. Every module,
CLI command, SQLite table, and JSON field belongs to exactly one of four orthogonal dimensions:

| Dimension | Domain Object | Source of Truth (SoT) | Responsibility |
| --- | --- | --- | --- |
| **Isolation** | `Workspace` (+ `Snapshot` & `Root`) | Git `refs/metafs/*` + `state.db` (`workspaces`) | CoW `work/`, external `index`, `ro-gitdir`, 4-state lifecycle, branch `export` |
| **Cache** | `WarmDir` | `.metafs/warm/dirs/<slug>/` | Non-versioned outward CoW build-cache seeding, harvest, and whole-bucket LRU |
| **Resource** | `Slot & Lease` (`HostEnvelope`, `domain_id`) | `~/.metafs/resources.db` + `state.db` | Two-plane port/pool claims, cgroup/OS-throttled PGID leases, `--lock` mutexes |
| **Trajectory** | `Step` | `state.db` (`steps`) | Markov `before_digest -> act -> after_digest` ledger, `verify_key`, `cost_priors` |

```mermaid
flowchart LR
    subgraph Git["Host Git Object DB & refs/metafs/*"]
        Roots["Survival Roots (nodes/*, pins/*)"] --> Snaps["Immutable Snapshots (40-hex commits)"]
    end
    subgraph Proj["Project Plane (<repo>/.metafs/state.db uv=5)"]
        WS["Workspace (work/, index, ro-gitdir)"] --> Snaps
        Warm["WarmDir (warm/dirs/<slug>/)"] -.->|"outward CoW seed/harvest"| WS
        Step["Step Ledger (steps, verify_key)"] --> WS
    end
    subgraph Host["Host Resource Plane (~/.metafs/resources.db uv=1)"]
        Res["Opaque owner_token Slots, PGID Leases & resource_locks"] -.->|"domain_id + HostEnvelope"| WS
    end
```

### 2.1 `Isolation ↔ Workspace` (Barriers, Survival Roots, Restore & 3-Way Export)

- **Physical node layout (`<repo>/.metafs/nodes/<node_id>/`)**:
  - `work/`: CoW-cloned working tree with **zero `.git` entries** at any depth (nested `.git` dirs,
    gitfiles, or gitlinks fail closed with `NESTED_GIT_UNSUPPORTED` / `SUBMODULE_GITLINK_UNSUPPORTED`).
  - `index`: dedicated external `GIT_INDEX_FILE` seeded by CoW-cloning `<host>/.git/index` under
    `-c core.checkStat=minimal` and inspected via pure-Zig `DIRC` v2/v3 + `TREE` parsing
    (`src/git/index_reader.zig`).
  - `ro-gitdir/`: `0755` directory holding two atomic `0444` files (`HEAD` with `<cursor_sha>\n`
    and `commondir` with canonical `--git-common-dir\n`). Isolates read-only Git queries from host
    branch switches, `MERGE_HEAD`, and `rebase-merge/` without touching `.git/worktrees/`. Not a
    GC root; deleted with `nodes/<id>/` on `rm`.
- **Two-layer `.git` barrier (`metafs sys init`)**:
  1. **Clean-shield (`<repo>/.metafs/.git/`, `0755` bare stub + `0444` `HEAD`/`config`)**: shields
     `.metafs/` from host `git clean -fdx` while keeping `0755` directories so `rm -rf <repo>`
     never hits `EACCES`.
  2. **Upward-walk stopper (`<repo>/.metafs/nodes/.git`, `0444` invalid gitfile)**: forces raw
     `git` inside `nodes/<id>/work/**` outside `metafs exec` to abort immediately (`exit 128`,
     `fatal: invalid gitfile format`) instead of piercing upward into host `.git`.
  3. **Hard exclusion**: root-anchored `.metafs/**` is hard-excluded alongside `.git` in CoW
     policy, index scans, and nested-`.git` checks, and added to `<common_git_dir>/info/exclude`
     plus `.gitignore`, `CACHEDIR.TAG`, `.metadata_never_index`, and macOS Time Machine `setxattr`.
- **24-command read-only Git shim (`src/cli/git_shim.zig`, `--git-shim=readonly`)**:
  Multi-call `metafs` symlink at `.metafs/shims/readonly/git`. Permits only a **24-subcommand
  read-only allowlist** (`status`, `diff`, `log`, `show`, `rev-parse`, `ls-files`, `ls-tree`,
  `cat-file`, `for-each-ref`, `show-ref`, `grep`, `blame`, `shortlog`, `describe`, `name-rev`,
  `check-ignore`, `check-attr`, `merge-base`, `rev-list`, `diff-tree`, `diff-index`, `diff-files`,
  `var`, `version`, plus read-only `branch --show-current|--list|-a|-r`), blocks dangerous options
  (`--output`, `--ext-diff`, `--textconv`, `--filters`, `--no-index`, `--git-dir`, `--work-tree`,
  `--exec-path`, `--config-env`, `-O`, `status -v`), scrubs ambient `GIT_*` / `METAFS_GIT_SHIM_*` /
  pager variables, pins `-c diff.autoRefreshIndex=false` + `GIT_OPTIONAL_LOCKS=0`, and exits
  **`126`** fail-closed on any violation or missing `ro-gitdir/{HEAD,commondir}`.
- **4-state tombstone-free lifecycle**:
  Active `workspaces` rows occupy `creating | ready | deleting | corrupted` (zero `pruned`
  tombstones, zero `host_root` pseudo-rows, zero cross-node FKs). `metafs rm <ws>` performs O(1)
  single-node deletion to logical `absent`, writing an immutable audit row to `deleted_workspaces`
  and immediately freeing `name` and `slot`. `sys gc` is optional hygiene only.
- **Git Survival Roots (`src/git/refs.zig`)**: Git `refs/metafs/` is the sole reachability SoT
  under concurrent `git pack-refs --all --prune` and `git gc --prune=now` (`snapshot_cache` has
  zero inbound FKs and rebuilds from Git + `MetaFS-*` trailers via `sys doctor --rebuild-cache`):

| Ref Pattern | Scope | Invariant |
| --- | --- | --- |
| `refs/metafs/nodes/<id>/base` | Node | Written once at creation (`seq = 0`); immutable until `rm` |
| `refs/metafs/nodes/<id>/head` | Node | Latest `snap` commit on the workspace; CAS-advanced |
| `refs/metafs/nodes/<id>/branch/<seq>` | Node | Divergent history anchor written strictly **before** non-descendant `head` advance |
| `refs/metafs/nodes/<id>/cursor` | Node | Protects an external `restore` snapshot not reachable from owned `{base,head,branch/*}` |
| `refs/metafs/nodes/<id>/cursor-next` | Node (transient) | Two-phase staging ref for external `restore` `A -> B` before `cursor` CAS promotion |
| `refs/metafs/pins/<name>` | Repo | User-managed survival root independent of workspace `rm` |

- **Four-facet file contract & 4-class anti-stale `restore` (`src/git/rollback.zig`)**:
  Files inside `work/` divide into **Versioned** (tracked + non-ignored untracked; sole content of
  `Snapshot` and `export`), **Seed** (inherited gitignored baseline in `node_seed_entries`),
  **Local-Ignored** (post-clone gitignored), and **Ephemeral** (`build/`, `target/`, `.zig-cache/`,
  `zig-out/`, `exclude_dirs`). `create --from <snapshot>` never silently falls back on missing seed
  sources (`SEEDS_FLAG_REQUIRED` / `SEED_SOURCE_DELETED`). `restore` checks Unicode NFD/case-fold
  collisions (`unicode_fold.zig`), preserves `Seed` (and `Local-Ignored`/`Ephemeral` unless
  `--clean-ignored`/`--clean-build`), clamps future artifact mtimes, bumps restored file
  `mtime = now` + `build_generation += 1`, and post-verifies `write-tree` + inode parity.
- **Stacked-fork auto-promotion & pure object-DB 3-way `export` (`src/git/export_branch.zig`)**:
  `export` writes strictly to the Git object DB and CAS-updates `refs/heads/<branch>` without
  touching host `HEAD`, `.git/index`, or working tree. When a forked workspace's `base_commit_sha`
  tree matches live host `HEAD`'s tree (or its parent's exported commit tree `origin_export_sha`),
  `resolveExportParent` auto-promotes it to a clean stacked fast-forward (`flattened_fork = false`).
  When sibling commits have advanced live `HEAD`, `export --onto head` runs a pure object-DB 3-way
  merge via `git merge-tree --write-tree --merge-base=<base> <live_head> <ws_tree>` instead of
  blindly parenting onto `live_head` (which would silently revert sibling commits).

### 2.2 `Cache ↔ WarmDir`

- **Outward CoW flow & consistency boundary (`src/cli/warm_cache.zig`)**:
  Declarative `warm_dirs` reside under `<repo>/.metafs/warm/dirs/<slug>/{data, manifest.json}`
  (`WarmDirManifest` v4). `WarmDir` is strictly a **disposable, untrusted performance hint** —
  never verification truth or content-addressed artifact provenance:
  - Seeded on `create` / lazy pre-`exec` under a shared publication lock (`warm-pub-<slug>.lock`
    `LOCK_SH`, `0` locks on `--dry-run`, **never** blocking on in-flight background harvests so cold
    buckets return an immediate `"miss"` with `0 ms` cost transfer).
  - Auto-harvested in a detached double-fork worker (`__warm-harvest`, `warm-dir-<slug>.lock` +
    at-most-1 trailing coalesced waiter `warm-wait-<slug>.lock`) after clean exit-`0` pooled `exec`
    whenever regular-file `(file_count, size_bytes, max_file_mtime_ns, meta_hash)` stat fingerprints
    change (`0` file bytes read; in-place content overwrites with identical `(path, size, mtime)`
    intentionally do not re-harvest).
  - Staging clones into `.tmp-<slug>-<pid>-<seq>` with pre/post-clone Seqlock verification, holds
    `warm-pub-<slug>.lock` (`LOCK_EX`) **only** across the two O(1) directory renames
    (`final_dir -> .old-*`, `.tmp-* -> final_dir`, `~20 µs`), and unlinks `.old-*` after unlock so
    concurrent readers never hit `ENOENT` or torn trees.
- **Whole-bucket LRU vs. per-dir `max_mb` manifest pitfall**:
  - `build.warm_max_mb` (default `4096` MiB) runs **whole-bucket LRU** (`evictWarmDirBucketsToBudget`),
    deleting entire cold `<slug>/` buckets so surviving compiler caches stay internally coherent.
  - Setting a tight per-dir `warm_dirs[].max_mb` invokes intra-directory file pruning
    (`pruneDirToBudget`), which can delete individual files referenced by compiler manifests
    (`.zig-cache/h/*` or Cargo `.fingerprint/*`). Leave per-dir `max_mb` unset (`0`) unless caching
    independent flat blobs.
- **Orthogonality**: `WarmDir` is excluded from Git commits, `FastStateDigest`, and `seeds_digest`;
  cache hits, misses, or evictions never alter version truth or `here.verified`.

### 2.3 `Resource ↔ Slot & Lease`

- **Two-plane SQLite split (`src/store/sqlite.zig`, `src/store/resources.zig`)**:
  1. **Project plane (`<repo>/.metafs/state.db`, `PRAGMA user_version = 5`, 13 frozen tables)**:
     `repos`, `workspaces`, `snapshot_cache`, `node_policy_map`, `node_seed_entries`,
     `project_slot_allocations`, `op_journal`, `deleted_workspaces`, `steps`, plus 4 local-fallback
     resource mirror tables (`build_slot_leases`, `resource_locks`, `host_resource_allocations`,
     `global_config`). Random `repo_id` + paths stored **relative to `<repo>/.metafs/`** make
     `mv /a/repo /b/repo` zero-migration safe (`ro-gitdir/commondir` and `0444`
     `runtime/<id>/bindings.{json,env}` refresh dynamically).
  2. **Zero-sidecar read-only WAL VFS (`metafs-ro-wal`, `src/store/ro_wal_vfs.zig`)**:
     Read-only queries and `--dry-run` open SQLite via `metafs-ro-wal`, reading uncheckpointed WAL
     frames with private heap SHM (`ro_shm_heap`), writing **0** `-wal`/`-shm` sidecars even on
     `0555` directories, and failing closed (`SYMLINK_NOFOLLOW`) on symlinked `-wal` files.
  3. **Host resource plane (`~/.metafs/resources.db`, `PRAGMA user_version = 1`, 4 frozen tables)**:
     `build_slot_leases`, `resource_locks`, `host_resource_allocations`, `global_config`. Enforces
     **zero project metadata** (no `repo_id`, `host_root_path`, repo name, or `work_path` — opaque
     `owner_token` only, managed via `sys resources ls|release`). Unwritable `~/.metafs/` or
     `METAFS_HOST_RESOURCES=local` falls back to `state.db` with `LOCAL_RESOURCE_POOL_FALLBACK`
     and cross-checks read-only peer ledgers via `CompositeLeaseView`.
- **Declarative `slots`, `domain_id`, `HostEnvelope`, PGID Leases & `--lock`**:
  - `.metafs.json` `slots` (`pool`, `port`, `template`, `const`) and `bindings` probe both IPv4
    `127.0.0.1` and IPv6 `[::1]` loopback sockets and emit `0444` `bindings.{json,env}` +
    `METAFS_SLOT_*`.
  - `domain_id` (`<boot_id>:<pid_ns_ino>`, `currentKernelDomainId()`) isolates container PID
    namespaces sharing `~/.metafs/resources.db` so foreign-domain leases are never reclaimed as
    dead PIDs nor counted against another container's local job budget.
  - `HostEnvelope` reads Linux cgroup v2 (`cpu.max`, `memory.max`, PSI, `oom_kill`) or host OS
    CPU/RAM (`mem_per_job_mb = 900` default; live `.metafs/config.json` `build.*` refreshes
    dynamically on existing workspaces unless pinned via `create --config`). `computePlannedJobs`
    separates ledger `reserved` (`defaultPooledJobsCap`) from `effective` jobs: idle burst
    (`used_pooled == 0`, `!low_mem_throttled`, no explicit `--jobs` / `max_jobs_per_ws`) is
    **opportunistic CPU overcommit** (concurrent peer arrival during a burst can transiently yield
    `Sum(effective) <= global_max + peer_reserve`), while subtracting `peer_reserve` from **both**
    static `70%` RAM and live `avail_ram_mb` so memory-tight hosts do not burst.
  - Launch barrier (`fork -> setpgid -> bind holder_pgid & pgid_start_time_ms -> pipe -> execve`) +
    3-state fail-closed `/proc` liveness (`alive | dead | indeterminate`) blocks `rm`/`restore`
    (`ACTIVE_LEASE`) until the entire PGID exits. `--no-slot` (`unpooled`) skips job throttling
    while holding a live `Lease`; nested pooled `exec` fails with `NESTED_POOLED_EXEC` (exit `3`).
  - `--lock <name>[:<count>]` serializes scarce external resources in `resource_locks`. Contention
    timeout fails closed with exit `4` `SLOT_TIMEOUT` / `LOCK_TIMEOUT` **Rejection Receipt**.

### 2.4 `Trajectory ↔ Step`

- **Single `steps` table (`src/store/steps.zig`)**:
  Stores Markov causal transitions (`before_digest -> act -> after_digest`,
  `act ∈ {create, snap, restore, exec, export}`, `status ∈ {running, done, lost}`), cross-fork
  `origin_step_id` ancestry (depth `<= 32` for `metafs log`), and RSS/CPU/wall `cost_priors`.
- **`~2ms` zero-object-write `FastStateDigest` (`src/git/checkpoint.zig`)**:
  40-char `Versioned` digest: equals the 40-hex Git tree SHA when clean at `cursor`, or
  `"dirty:" ++ <34-hex>` via `DIRC`+`TREE` delta scan + `O_NOFOLLOW` SHA-256 of dirty regular files
  `<= 4 MiB` (0 `.git/objects/` writes). `"dirty:*"` digests stay node-local; 40-hex tree SHAs
  bridge across `snap` steps (`before_digest -> tree_sha`) so forks inherit `here.verified`.
- **Stat-first bounded `seeds_digest` (`src/git/seeds.zig`)**:
  64-hex SHA-256 of non-ephemeral gitignored inputs (excluding `.git`, `.metafs`, `warm_dirs`,
  `exclude_dirs`, and default ephemeral dirs) under strict ceilings: **`<= 4 MiB` file,
  `<= 16 MiB` total, `<= 512` entries, depth `<= 64`**, plus symlink containment checks. File sizes
  are checked via `statFile` *before* reading: on overflow, **0 regular-file bytes are read** and
  `seeds_digest` returns `null` (`.unavailable`), withholding verification reuse without stalling.
- **`cmd_id`, `verify_key`, write-time revocation & `:revoked:`-safe pruning**:
  - `cmd_id` (`computeScopedCommandId`): 16-hex SHA-256 of `"metafs-cmd-v2"` + length-prefixed
    `(git_shim, argv[])`. `cmd_preview` redacts leading `KEY=VAL` to `KEY=***` (`<= 240` bytes).
  - `verify_key`: `<git_shim>:<ok|lossy|ineligible|revoked>:<64-hex seeds_digest>`. Only
    non-mutating (`before_digest == after_digest`), clean `exit_code == 0` runs with non-lossy,
    non-colliding previews and complete `seeds_digest` earn `:ok:`.
  - **Write-time monotonic revocation**: when a non-mutating `exec` fails,
    `revokeMatchingVerificationsOnFailure` atomically rewrites matching `:ok:`/`:lossy:` rows
    (including across `snap` bridges) to `:revoked:`.
  - **Single-Map `Latest-Wins` & `status --git-shim`**: `deriveObservedDigestSignals`
    (`src/cli/cmd_step_log.zig`) folds reverse-chronological steps in one `by_cmd` map, surfacing
    `here.verified_commands`, `failed_at_digest`, `ZERO_PROGRESS_RETRY` (`fail_count >= 2`), and
    `SHIM_SCOPED_VERIFICATION` (inspectable via `metafs status <ws> --git-shim=readonly|off`).
  - **`:revoked:`-safe 500-row pruning**: `pruneWorkspaceExecSteps` retains the newest `500`
    finished `exec` rows per workspace plus `origin_step_id` anchors and the single latest `:ok:`
    row per `after_digest` — **never** exempting or resurrecting `:revoked:` rows.
- **100% `metafs exec` pipe purity**: `exec` inherits child `stdin`/`stdout`/`stderr` directly and
  writes **0** wrapper bytes to child streams.

---

## 3. Unidirectional Module DAG & Global Lock Hierarchy

### 3.1 Unidirectional Module DAG (`build.zig`)

```text
core            -> std + build_options ONLY (address, bindings, effects, policy_match, rv, domain types)
sqlite3 (lib)   -> standalone static C archive (vendor/sqlite3/sqlite3.c via cwd_relative cRelPath)
store           -> core + sqlite3 (sqlite, ro_wal_vfs, layout, lock, liveness, resources, slots, steps, gc)
cow             -> core (macos clonefileat, linux FICLONE, parallel_walk, policy, O_NOFOLLOW posix_fs)
git             -> core (index_reader, checkpoint, seeds, refs, rollback, export_branch, worktree_fd)
cli             -> core, store, cow, git (args, commands, cmd_*, exec_env, git_shim, warm_cache, doctor)
metafs (exe)    -> cli, core (src/main.zig)
e2e (suite_all) -> core, store, cow, git, cli (1 single-link binary, 6 parallel METAFS_E2E_FILTER shards)
```

- **Zero sideways/reverse imports**: `store`, `cow`, and `git` never import each other or `cli`.
- **Cross-workspace `sqlite3.o` reuse**: `cRelPath` compiles `vendor/sqlite3/sqlite3.c` via a
  `cwd_relative` path (`-DSQLITE_THREADSAFE=1 -DSQLITE_OMIT_LOAD_EXTENSION=1 -USQLITE_ENABLE_FTS5
  -DSQLITE_DQS=0`) so `.zig-cache` `libsqlite3.a` reuses across CoW workspaces while
  `core_mod.addIncludePath(b.path("src"))` scopes Zig manifests per workspace.
- **Single-link 6-shard E2E (`src/cli/e2e/suite_all.zig`)**: runs in parallel via `test_runner.zig`
  across `lineage_and_export_test`, `cache_and_resource_test`, `fault_and_doctor_test`,
  `shim_and_contracts_test`, `model_and_trace_test`, and `verification_oracle_test` (external
  compilers isolated in opt-in `zig build test-toolchains`).

### 3.2 Deadlock-Free Global Lock Hierarchy

All mutations acquire POSIX `flock(LOCK_EX)` locks and SQLite write transactions in strict order:

1. **Project Store Lock** (`<repo>/.metafs/locks/store.lock`) — `sys init` / store-level setup.
2. **Workspace Node Lock(s)** (`<repo>/.metafs/locks/nodes/<node_id>.lock`) — `0` locks on
   `pin`/`unpin`; `1` lock on single-workspace ops (`rm`, `snap`, `restore`); `2` locks on live
   workspace fork strictly **`src_ws` -> `new_ws`** (never `child -> parent`); non-blocking leaf
   `warm-dir-<slug>.lock` for cache harvest.
3. **Host Resource / Slot Locks** (`~/.metafs/locks/resources.lock` & `build_slots.lock`).
4. **Leaf SQLite Write Transaction** (`BEGIN IMMEDIATE` on `state.db` **OR** `resources.db` —
   **never** hold open write transactions on both DBs simultaneously, and **never** acquire a
   `NodeLock` while holding `HostResourceLock` / `BuildSlotsLock`).

Read-only queries and `--dry-run` acquire **zero blocking file locks** (`NodeLock.tryAcquireExisting`
+ `metafs-ro-wal`).

---

## 4. Three-Layer Verification System

Traceability across all layers is maintained in
[`../../specs/tla/COVERAGE_MATRIX.md`](../../specs/tla/COVERAGE_MATRIX.md):

1. **Layer 1 — Fail-Closed Production Runtime Verification (`src/core/rv.zig`)**:
   - `rv.require(cond, tag)` and `rv.requireImplies(premise, conclusion, tag)` stay active in
     `ReleaseSafe`, returning `error.InvariantViolation` without panicking so `defer` cleanup runs
     and the CLI emits a valid `JSON_SCHEMA_V2` error envelope.
   - `op_journal` transitions enforce compiled-in `OpType`/`OpStatus` DFAs and required-field
     per-step payload structs (`src/cli/cmd_ctx.zig`), with zero O(N) full-state scans on hot paths.
2. **Layer 2 — `sometimes` Probes, Dual Black-Box Oracles & Real Crash Failpoints**:
   - `rv.Probe` defines `36` zero-cost-in-release (`comptime builtin.is_test`) atomic counters
     verified via `rv.expectHitSince` / `rv.expectAllHitSince` so rare protocol paths cannot pass
     vacuously.
   - `src/cli/e2e/oracle.zig` enforces **`assertGlobalInvariants()`** (host `HEAD`/index/worktree
     untouched, `ls`/`status`/`refs`/`log` parity, `resources.db` zero-project-metadata privacy,
     zero leaked locks/leases, `git fsck --strict`) and **`assertCausalTrajectory()`**.
   - `src/cli/e2e/verification_oracle_test.zig` runs a black-box **Direct-Execution Oracle**
     checking `here.verified` equivalence against ground-truth execution across seed edits, shim
     switches, revocations, and 500-row pruning.
   - Real `cmd_ctx.TestFailpoint` crash hooks (`create_after_base_frozen`,
     `create_host_clone_window_drift`, `snap_after_ref_written`,
     `restore_after_cursor_next_pinned`, `restore_after_cursor_committed`,
     `rm_after_deleting_committed`) test recovery exclusively through `metafs sys doctor --repair`.
3. **Layer 3 — `<15s` Orthogonal TLA+ Suite & SQLite Delta Trace Replay (`specs/tla/`)**:
   - `./scripts/check_tla.sh` model-checks **3 orthogonal specs** in `<15s` (`-coverage 1`, 100%
     action coverage, 0 errors): `MetaFSWorkspaceTrajectory.tla` (`22/22` invariants, `62/62`
     actions), `MetaFSResourcePlane.tla` (`11/11` invariants, `39/39` actions), and
     `MetaFSGitSubstrate.tla` (`8/8` invariants, `43/43` actions).
   - `./scripts/check_tla_trace.sh` (`MetaFSResourcePlaneTrace.tla`) replays real post-commit
     SQLite delta snapshots (`src/store/ledger_trace.zig`) across all 12 actions and 11 invariants,
     backed by 4 Red-Phase mutation tests asserting exact violated invariant and `traceIdx`.
