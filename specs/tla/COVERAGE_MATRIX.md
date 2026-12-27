# MetaFS TLA+ Verification & State-Branch Coverage Matrix

This document maps MetaFS's seven formal TLA+ specifications (`specs/tla/*.tla`) to concrete Zig unit/end-to-end tests and Node.js plugin adversarial tests so that every protocol invariant, state transition, crash-recovery path, concurrency guard, Git/`git worktree`/storage-substrate edge case, Antigravity `PreToolUse` Path-Jail guarantee, and two-plane `<repo>/.metafs/` ↔ `~/.metafs/resources.db` resource ledger protocol is verified both **at the model level (TLC)** and **against the real implementation**.

> **Authoritative vs. Legacy/Companion Specs (`v1.0.0`+)**:
> - **Authoritative `v1.0.0` node lifecycle model**: [`MetaFSNodeLifecycleV2.tla`](MetaFSNodeLifecycleV2.tla) (tombstone-free 4-state `workspaces` + `deleted_workspaces` + `cursor`/`cursor-next`, `PRAGMA user_version = 4`; §4 below).
> - **Companion `v1.0.0` Git storage-substrate model**: [`MetaFSGitStorage.tla`](MetaFSGitStorage.tla) (two-layer `files` ref backend under `git pack-refs --all` + `.git/objects/<xx>/` fanout dir under `git gc`; §5 below).
> - **Companion Antigravity plugin `PreToolUse` Path-Jail model**: [`MetaFSPreToolJail.tla`](MetaFSPreToolJail.tla) (harness-layer conversation jail discovery, monotonic cache, fail-closed deletion, strict write-root & symlink checks, `mcp_agy-fast`/shell/wrapper/control-plane blocking, and `<host>/.metafs/**` isolation; §6 below).
> - **Companion two-plane resource ledger model**: [`MetaFSResourceLedger.tla`](MetaFSResourceLedger.tla) (project-local `<repo>/.metafs/state.db` + pure host-global `~/.metafs/resources.db` keyed by opaque `owner_token`, crash-safe `create`/`rm`/`exec`/`doctor`; §7 below).
> - **Legacy `v0.3.0` tombstone model (retained for historical/regression coverage)**: [`MetaFSNodeLifecycle.tla`](MetaFSNodeLifecycle.tla) (§3.1; documents the superseded `v0.3.0` 5-state `pruned` tombstone model and deleted `v1` GC helpers).
> - **Companion `v0.3.0` models still enforced in `v1.0.0`**: [`MetaFSBuildSlots.tla`](MetaFSBuildSlots.tla) (§3.2; build-slot lease lock hierarchy & liveness) and [`MetaFSGitWorktree.tla`](MetaFSGitWorktree.tla) (§3.3; linked `git worktree` & export branch protection).
>
> **Scope & Honesty Boundary**: TLA+ / TLC exhaustively verifies protocol logic, crash interleavings, lock ordering, and state-machine invariants inside a finite model. It does **not** prove OS kernel syscall behavior (for example, macOS `clonefileat` flag support, Linux `btrfs` `FICLONE`, or Darwin `setpgid` fork races). Those remain covered by native macOS and Linux CI jobs (`test-macos`, `test-linux`, and `linux-reflink-smoke`, gated in both `ci.yml` and `release.yml`).

---

## 1. TLC Model Checking Summary

Reproduce locally or in CI with `./scripts/check_tla.sh` (pinned `tla2tools.jar v1.8.0`, SHA-256 verified, deadlock checking enabled, `-coverage 1` enforcing zero unfired top-level actions).

### 1.1 Authoritative & Companion `v1.0.0` Specifications

| Specification | Role | States Generated | Distinct States | Actions Fired | Search Depth | Result | Runtime |
| --- | --- | ---: | ---: | ---: | ---: | --- | ---: |
| **`MetaFSNodeLifecycleV2.tla`** | **Authoritative `v1.0.0` (`user_version = 4`)** | **5,577,299** | **825,702** | **71/71 (6 revisit-only)** | **38** | **0 errors, deadlock-free** | **48s** |
| **`MetaFSGitStorage.tla`** | **Companion `v1.0.0` (Git storage substrate)** | **6,162** | **3,201** | **45/45 (1 revisit-only)** | **32** | **0 errors, deadlock-free** | **00s** |

### 1.2 Legacy & Companion `v0.3.0` Specifications

| Specification | Role | States Generated | Distinct States | Actions Fired | Search Depth | Result | Runtime |
| --- | --- | ---: | ---: | ---: | ---: | --- | ---: |
| `MetaFSNodeLifecycle.tla` | Legacy `v0.3.0` tombstone model *(superseded by V2)* | 660,199 | 148,822 | 63/63 (10 revisit-only) | 45 | 0 errors, deadlock-free | ~18s |
| `MetaFSBuildSlots.tla` | Companion `v0.3.0` *(still enforced)* | 387,081 | 58,284 | 48/48 (6 revisit-only) | 30 | 0 errors, deadlock-free | ~3s |
| `MetaFSGitWorktree.tla` | Companion `v0.3.0` *(still enforced)* | 5,182,501 | 831,396 | 46/46 (0 revisit-only) | 29 | 0 errors, deadlock-free | ~32s |

*(Note: in §1.2, the ~18s/~3s/~32s figures are the original baseline CI runtimes; §4.1 and §5.1 record the exact 2026-12-27 sequential macOS run for all 5 specs totaling `1m8s`.)*

Note on `revisit-only`: in TLC `-coverage 1`, `<distinct>:<total>` counts new distinct states vs total firings; actions such as clean aborts (`RollbackAbort`, `CommitAbort`, etc.), resets (`OpComplete`, `DoctorReclaimDeadOp`, `DoctorRevokeIndeterminateLease`, `WarmReleaseSlot`, `GcPurgeWarmExecute`, `ResetPrunedNode`), and shared-post-state paths (`CheckpointBegin`/`CheckpointBeginDivergent` matching `ForkLiveAutoCkptBegin`, `DoctorRepairCheckpointAdopt` matching `CheckpointCommit*`, `DoctorRepairGcFinishRewind` matching `GcCommitRewindRef`, `DoctorRepairCheckpointAbortAndDropOrphanPin` matching `CheckpointAbortClean`) legitimately return to previously visited states (`distinct = 0, total > 0`). `scripts/check_tla.sh` fails if any top-level action has `total = 0`.

---

## 2. Historical `v0.3.0` Bugs Found & Fixed Before/During Formalization

*(Entries below use the `v0.3.0` command/function names at the time each bug was caught; in `v1.0.0` `cmdCheckpoint`/`cmdCommit`/`cmdFork` were replaced by `CLI v2` `snap`/`export`/`create`.)*

| # | Bug Found | Fix Location *(historical `v0.3.0` names)* | Regression Test |
| --- | --- | --- | --- |
| 1 | `cmdCheckpoint` reloaded `fresh` under `NodeLock` without re-checking `state == .ready && node_kind != .host_root` | `src/cli/commands.zig` *(v2: `snap` handler)* | `E2E 26` (state rejection matrix) |
| 2 | `cmdFork` live auto-checkpoint wrote hidden `ckpt-N` refs without a `pending` `.checkpoint` row in `op_journal` or checking `hasRecoverableOpForNode(parent)` | `src/store/lock.zig`, `src/cli/commands.zig` *(v2: `create` / `fork`)* | `E2E 27` (busy parent reject + committed auto-ckpt op) |
| 3 | `cmdFork --at` did not reject `pending`/`needs_doctor` ops on `parent` or verify `tgt.git_ref` still existed in Git (race with crashed GC) | `src/store/lock.zig`, `src/cli/commands.zig` *(v2: `create --from <ws>@<sel>`)* | `E2E 27` (`NODE_BUSY` and `SNAPSHOT_NOT_FOUND` / legacy `CHECKPOINT_REF_MISSING`) |
| 4 | `doctor --repair` computed `healthy` without checking `ops_reconciled == dead_ops_found`, counted live-PID creating nodes in `stuck.len`, and failed to idempotently commit `.gc` when the checkpoint row was already deleted | `src/cli/doctor.zig` | `E2E 27` (live-PID skip + unrepairable `.gc` + already-deleted `.gc`) |
| 5 | `exportBranch` missed branches actively mid-rebase (`rebase-merge/head-name`, `rebase-apply/head-name`) or mid-bisect (`BISECT_START`) under detached `HEAD` in host or linked `git worktree` (including relative `gitdir:`) | `src/git/export_branch.zig` | `src/git/tests.zig` (`exportBranch blocks rebasing/bisecting branches...`), `E2E 28` |
| 6 | `exportBranch` had a TOCTOU window between worktree/HEAD checks and `update-ref --no-deref`; `cmdCommit` lacked explicit `CasMismatch` -> `REF_CAS_CONFLICT` mapping | `src/git/export_branch.zig`, `src/cli/commands.zig` *(v2: `export`)* | `MetaFSGitWorktree.tla` (`MetafsExportAbortOnRace`), `src/git/tests.zig` |
| 7 | `MetaFSGitWorktree.tla` initially omitted `merging`/`cherry_picking` from `BranchProtectedByAnyWt` (caught by TLC `WorktreeBranchDisjoint` violation at depth 4) | `specs/tla/MetaFSGitWorktree.tla` | TLC `MetaFSGitWorktree` (`0` violations) |
| 8 | `detectHostMergeRebaseState` ignored `CHERRY_PICK_HEAD`/`REVERT_HEAD`; `freezeBaseWithOptions` wrote base refs without CAS `zero_sha` | `src/git/base.zig` | `src/git/tests.zig` (`detectHostMergeRebaseState treats CHERRY_PICK_HEAD/REVERT_HEAD...`), `E2E 28` |

---

## 3. Legacy & Companion `v0.3.0` Specification-to-Test Traceability

### 3.1 `MetaFSNodeLifecycle.tla` *(Legacy `v0.3.0` Tombstone Model — Superseded by §4 `MetaFSNodeLifecycleV2.tla`)*

**Invariants (15)**: `TypeOK`, `ValidNodeTransitions`, `PrunedTimestampInvariant`, `NoActiveNameCollision`, `NoDanglingOriginPin`, `NoDanglingParentPin`, `NoDanglingActivePin`, `NoOrphanParentNode`, `LiveNodeCkptsReachableInGit`, `AllUnclaimedCkptsReachableInGit`, `GcNeverDeletesPinnedCkpt`, `NoLeakedRefsOnAbsentNode`, `SinglePendingOpPerNode`, plus Track 3 protocol invariants `DivergentHeadOnlyAfterPin` and `QuiescentRefsMatchDb`.

> **Mapping to `v1.0.0` (`user_version = 4`)**: The `v0.3.0` `pruned` tombstone table (`clone_nodes`), `node_git_refs`, and batched GC ref-pruning helpers (`findGcRefActions`, `finalizeGcRefAction`) referenced in this legacy section were **removed in `v1.0.0`**. In `v1.0.0`, `rm` performs O(1) ref cleanup via `deleteNodeRefsAtomic` (`src/git/refs.zig`), `src/store/gc.zig` retains only hygiene-only `purgeOldFinishedOps`, `snapshot_cache` is rebuilt via `walkOwnedCommitsForRebuild` (`src/git/refs.zig`), and `clone_nodes` exists only as an empty sentinel view (`SELECT 1 WHERE 0`).

**Finite-Model Abstraction Notes (`v0.3.0`)**:
- **Single-leaf GC vs batched `dead_chain`**: `MetaFSNodeLifecycle.tla` modeled single-leaf `delete` / `rewind` steps within `CkptIds = {1, 2, 3}`, whereas legacy `v0.3.0` `src/store/gc.zig` (`findGcRefActions` / `finalizeGcRefAction`, removed in `v1.0.0`) batched unpinned non-branching `dead_chain` rows in one SQLite transaction.
- **Pin rewind & non-ready revert bounds**: with `CkptIds = {1, 2, 3}`, `GcClaimRewindRef` / `DoctorRepairGcFinishRewind` exercise `head` rewinds (`3 -> 2`) while `pin` is exercised by `GcClaimDeleteRef` / `DoctorRepairGcFinishDelete` (rewinding a `pin` requires a 4-checkpoint chain). `FaultCorruptReadyNodeWithDeadCkpt` models external corruption / manual DB repair so `DoctorRepairCheckpointNonReadyRevert` is actively checked rather than unreachable.
- **Track 3 test status**: `state_matrix_tests.zig` (legacy migration and `v3 -> v4` upgrade), `src/git/tests.zig`, `E2E 29`, `E2E 30`, and `bench/test_track3_ref_stress.py` (`20×20` concurrent + per-checkpoint `git cat-file -e` + exact `{base, head}` check on `ctrl-50`) all **PASS** in CI (`test-macos`, `test-linux`, and `release.yml`).
- **Crash-boundary scope note**: `MetaFSNodeLifecycle.tla` models crash injection at modeled non-atomic boundaries within `CkptIds = {1, 2, 3}` (single-leaf GC delete/rewind); real OS `SIGKILL` timings and filesystem/Git binary edge cases are verified by `E2E 21`, `E2E 30`, `E2E 33`, and `E2E 37`.

| State / Action / Guard *(legacy `v0.3.0`)* | `v1.0.0` Code Mapping | Zig Test Coverage |
| --- | --- | --- |
| 5×5 `NodeState` matrix (7 legal, 18 illegal) | Replaced by 4 live states + `absent` in `src/core/root.zig`, `src/store/node.zig` (§4) | `src/core/root.zig`, `src/store/state_matrix_tests.zig` |
| `pruned_at_ms` nullability & CAS conflict | Removed in `v1.0.0` (`deleted_workspaces.deleted_at_ms` audit table) | `src/store/state_matrix_tests.zig` |
| State-gated mutations *(legacy `updateNodeReady`, `updateNodeBackendUsed`, `updateNodeExport`, `updateNodeActiveCheckpoint`)* | `src/store/node.zig` (`updateWorkspaceReady`, `updateWorkspaceBackendUsed`, `updateWorkspaceExport`, `updateWorkspaceCursor`) | `src/store/state_matrix_tests.zig` |
| Active-name uniqueness across 4 active states + reuse after delete | `src/store/sqlite.zig` (`idx_workspaces_repo_name`; replaces legacy `idx_clone_nodes_active_name`) | `src/store/state_matrix_tests.zig` |
| Converged ref model (`base`, `head`, `branch/*` replacing legacy `pin-<seq>`), legacy `node_git_refs` dropped | `src/store/sqlite.zig`, `src/store/checkpoint.zig`, `src/git/refs.zig` (`walkOwnedCommitsForRebuild`) | `src/store/state_matrix_tests.zig`, `E2E 29`, `E2E 41` |
| Linear checkpoint CAS advance & divergent pin-before-head (`DivergentHeadOnlyAfterPin`) | `src/git/checkpoint.zig`, `src/cli/commands.zig` (`snap` / `create`) | `src/git/tests.zig`, `E2E 29`, `E2E 30` |
| `EffectiveParent` / `AncestorsOrSelf` reachability | `src/store/checkpoint.zig`, `src/git/checkpoint.zig`, `src/git/refs.zig` | `E2E 29`, `E2E 30` |
| `create` / `fork` / `snap` / `restore` / `export` / `rm` | `src/cli/commands.zig` | `E2E 1–3`, `E2E 6–7`, `E2E 21`, `E2E 26`, `E2E 27`, `E2E 29`, `E2E 30` |
| Legacy GC Fast-Delete / Fast-Rewind *(removed `findGcRefActions`, `finalizeGcRefAction`)* | Replaced by O(1) `deleteNodeRefsAtomic` (`src/git/refs.zig`) on `rm` & hygiene-only `purgeOldFinishedOps` (`src/store/gc.zig`) | `src/store/state_matrix_tests.zig`, `E2E 29`, `E2E 30`, `E2E 42` |
| `gc` tombstone guards *(legacy `v0.3.0`)* | Tombstones removed in `v1.0.0`; `workspaces` deleted atomically into `deleted_workspaces` | `src/store/state_matrix_tests.zig`, `E2E 41` |
| `hasRecoverableOpForNode` across empty + 4 `OpStatus` values | `src/store/lock.zig` | `src/store/state_matrix_tests.zig` |
| `doctor --repair` recovery matrix & `QuiescentRefsMatchDb` | `src/cli/doctor.zig` (`sys doctor --repair --rebuild-cache`) | `E2E 6`, `E2E 21`, `E2E 27`, `E2E 30`, `E2E 44`, `E2E 45` |

### 3.2 `MetaFSBuildSlots.tla` *(Companion `v0.3.0` Model — Still Enforced in `v1.0.0`)*

**Invariants (8)**: `TypeOK`, `LockHierarchyInvariant`, `PooledBudgetNeverExceeded`, `NoMutDuringLiveBuild`, `GcNeverDeletesLiveWarmStaging`, `DeadLeaseReclaimable`, `PidReusedOpReclaimable`, `SlotTracksNonPrunedNode`.

**v0.3.0 Safety Boundary Note (`--revoke-lease --ack-unsafe`)**: `DoctorRevokeIndeterminateLease(w)` models `metafs doctor --revoke-lease <slot_id> --ack-unsafe` strictly when the wrapper is dead, `childAlive` is `FALSE`, and `/proc` returned `indeterminate`. Running `--revoke-lease --ack-unsafe` on a *truly live* build (`WrapperAlive` or `childAlive = TRUE`) intentionally breaks `NoMutDuringLiveBuild` by explicit operator choice and lies outside the safety invariant.

| State / Action / Guard | Code Location | Zig Test Coverage |
| --- | --- | --- |
| `NodeLock -> BuildSlotsLock -> BEGIN IMMEDIATE` & pooled cap | `src/store/slots.zig` | `src/store/slots.zig` (`acquireBuildSlot saturation...`, `8-thread contention test...`) |
| `unpooled` (`--no-slot`) bypasses pool budget yet blocks `rm`/`rollback` | `src/store/slots.zig`, `src/cli/exec_env.zig` | `src/store/slots.zig` (`unpooled lease bypasses...`), `E2E 16` |
| `validate_node_ready` across all 5 `NodeState`s × 4 `OpStatus`es | `src/store/slots.zig` | `src/store/slots.zig`, `src/store/state_matrix_tests.zig` (`hasRecoverableOpForNode and acquireBuildSlot...`) |
| Launch barrier (`fork -> setpgid -> bind_cb -> go_pipe -> execve`) | `src/cli/exec_env.zig` | `src/cli/exec_env.zig` (`spawnWithLaunchBarrier failing bind_cb...`, `succeeding bind_cb...`) |
| Unified `ProcAlive(alive, startOk)` across `WrapperAlive`, `ChildAlive`, `OpHolderAlive` (v0.3.0) | `src/store/liveness.zig`, `src/store/slots.zig`, `src/store/lock.zig` | `src/store/state_matrix_tests.zig` (`isLeaseRecordAlive`, v0.3.0 `classifyLeaseLiveness` / `isOpHolderAlive`) |
| `nodeOp` pending op lifecycle (`OpStart`, `OpComplete`, `OpCrash`, `OpPidReuse`, `DoctorReclaimDeadOp`), `nodeOp.status = "none"` gate on `ExecBeginTxAndAcquire`/`WarmBeginTxAndAcquire`/`MutBeginTxCheckLeases`, `PidReusedOpReclaimable` (v0.3.0) | `src/store/lock.zig` (`op_journal.pid_start_time_ms`, `inspectRecoverableOpForNode`), `src/cli/doctor.zig` | `src/store/state_matrix_tests.zig` (v0.3.0 `inspectRecoverableOpForNode` & v2->v3 `pid_start_time_ms` migration) |
| `DoctorRevokeIndeterminateLease(w)` — indeterminate-only `doctor --revoke-lease <slot_id> --ack-unsafe` (v0.3.0) | `src/store/slots.zig` (`revokeBuildSlotLocked`), `src/cli/doctor.zig` | `src/store/state_matrix_tests.zig` (v0.3.0 `revokeBuildSlotLocked`) |
| Orthogonal `nodeSlotAllocated` (`MutFinish("pruned")`, `ResetPrunedNode`, `SlotTracksNonPrunedNode`) independent of `build_slot_leases` | `src/store/sqlite.zig` (`workspaces.slot`; replaces legacy `v0.3.0` `clone_nodes.slot`), `src/store/node.zig` (`allocateSmallestFreeSlot`) | `src/store/state_matrix_tests.zig` (`v2->v3` legacy migration + `v4` `workspaces.slot` uniqueness & reuse) |
| `isLeaseRecordAlive` full `holder_pid` × `holder_pgid` truth table (alive/dead/mismatched/start0) | `src/store/slots.zig` | `src/store/state_matrix_tests.zig` (`isLeaseRecordAlive full holder_pid x holder_pgid truth table`), `E2E 16`, `E2E 18` |
| Linux `/proc` tri-state indeterminate fail-closed scan | `src/store/slots.zig` | `src/store/slots.zig` (`parseProcStatStateAndPgrp...`, `aggregateProcScan...`) |
| `warm` acquires slot before `.tmp-*`, holds wrapper PID through rename/`.old-*`, concurrent `gc --purge-warm-cache` skips live staging | `src/cli/exec_env.zig`, `src/cli/commands.zig` | `E2E 15`, `E2E 20`, `E2E 24` |

### 3.3 `MetaFSGitWorktree.tla` *(Companion `v0.3.0` Model — Still Enforced in `v1.0.0`)*

**Invariants**: `TypeOK`, `NeverOverwriteProtectedBranch`, `HostWorktreeUntouchedByMetafs`, `MethodBOnlyWhenSafe`, `ActiveWorkspaceBaseSurvivesGitGc`, `ExportOntoPolicySound`, `WorktreeBranchDisjoint`.

| State / Action / Guard | Code Location | Zig Test Coverage |
| --- | --- | --- |
| Main repo + linked `git worktree` (`.git` file, absolute & relative `gitdir:`) | `src/git/base.zig`, `src/git/export_branch.zig` | `E2E 28` (simultaneous main & linked worktree usage, `.git` excluded) |
| `MERGE_HEAD`, `CHERRY_PICK_HEAD`, `REVERT_HEAD`, `rebase-merge`, `rebase-apply` detection & Method B -> Method A fallback | `src/git/base.zig` | `src/git/tests.zig` (`detectHostMergeRebaseState treats CHERRY_PICK_HEAD/REVERT_HEAD...`, `Method A vs Method B...`), `E2E 28` |
| Unsafe index extensions (`splitIndex`, `sparseIndex`, `FSMN`, `assume-unchanged`, `skip-worktree`, `unmerged`, `gitlink`) | `src/git/base.zig` | `src/git/tests.zig` (`Method B guard rejects...`, `Method B copy-then-validate...`) |
| CAS base ref creation (`zero_sha`) preventing ref overwrite | `src/git/base.zig` | `src/git/tests.zig` (`detectHostMergeRebaseState treats CHERRY_PICK_HEAD/REVERT_HEAD...`) |
| Export protection against host/linked checked-out, symbolic, rebasing (`rebase-merge`/`rebase-apply`), and bisecting (`BISECT_START`) branches + pre-CAS re-check | `src/git/export_branch.zig`, `src/cli/commands.zig` | `src/git/tests.zig` (`exportBranch rejects symbolic ref...`, `exportBranch blocks rebasing/bisecting branches...`), `E2E 7`, `E2E 28` |
| Hidden `refs/metafs/nodes/*` keep workspace commits alive across `git pack-refs --all && git gc --prune=now` | `src/git/base.zig`, `src/git/checkpoint.zig` | `E2E 28` |
| Dirty-host `--onto` requirement & `depth >= 2` fork flattening (`--onto base` rejected) | `src/git/export_branch.zig`, `src/cli/commands.zig` | `E2E 3`, `E2E 7` |
| Nested `.git` dir / `.git` file / linked worktree guard | `src/git/base.zig`, `src/cli/commands.zig` | `E2E 8`, `E2E 14`, `E2E 28` |

### 3.4 CLI Command × `NodeState` Rejection Matrix

Covered exhaustively by `E2E 26: exhaustive CLI command x 5 NodeStates + host_root rejection matrix` in `src/cli/e2e_tests.zig`:

| Command | `host_root` | `creating` | `ready` | `pruning` | `pruned` | `corrupted` |
| --- | --- | --- | --- | --- | --- | --- |
| `checkpoint` | `INVALID_STATE` | `INVALID_STATE` | Allowed | `INVALID_STATE` | `INVALID_STATE` | `INVALID_STATE` |
| `rollback` | `INVALID_STATE` | `INVALID_STATE` | Allowed | `INVALID_STATE` | `INVALID_STATE` | `INVALID_STATE` |
| `commit` | `INVALID_STATE` | `INVALID_STATE` | Allowed | `INVALID_STATE` | `INVALID_STATE` | `INVALID_STATE` |
| `exec` | `INVALID_STATE` | `INVALID_STATE` | Allowed | `INVALID_STATE` | `INVALID_STATE` | `INVALID_STATE` |
| `warm` | `INVALID_STATE` | `INVALID_STATE` | Allowed | `INVALID_STATE` | `INVALID_STATE` | `INVALID_STATE` |
| `fork` (live) | `INVALID_PARENT` | `INVALID_STATE` | Allowed | `INVALID_STATE` | `INVALID_STATE` | `INVALID_STATE` |
| `fork --at` | `INVALID_PARENT` | `INVALID_STATE` | Allowed | `INVALID_STATE` | Allowed (if ref exists) | `INVALID_STATE` |
| `rm` | `CANNOT_REMOVE_HOST_ROOT` | `INVALID_STATE` | Allowed | `INVALID_STATE` | `ALREADY_PRUNED` | Allowed (`-> pruning -> pruned`) |
| `rm --force` | `CANNOT_REMOVE_HOST_ROOT` | Allowed (2-step) | Allowed | Allowed (resume) | `ALREADY_PRUNED` | Allowed |

---

## 4. Authoritative `v1.0.0` Model (`MetaFSNodeLifecycleV2.tla` — `PRAGMA user_version = 4`)

Authoritative formal verification of the tombstone-free orthogonal v2 domain model specified in [`docs/RFC_V2_DOMAIN_MODEL.md`](../../docs/RFC_V2_DOMAIN_MODEL.md). Verified via `./scripts/check_tla.sh` alongside the 3 legacy/companion `v0.3.0` specs and companion `v1.0.0` `MetaFSGitStorage.tla` (all 5 specs pass with `0` errors, deadlock-free, and 100% top-level action coverage; total sequential runtime `1m8s`).

### 4.1 TLC Model Checking Stats (Exact `./scripts/check_tla.sh` Run)

| Specification | States Generated | Distinct States | Actions Fired | Search Depth | Result | Runtime |
| --- | ---: | ---: | ---: | ---: | --- | ---: |
| `MetaFSNodeLifecycle.tla` *(v0.3.0)* | 660,199 | 148,822 | 63/63 (10 revisit-only) | 45 | 0 errors, deadlock-free | 06s |
| `MetaFSBuildSlots.tla` *(v0.3.0)* | 387,081 | 58,284 | 48/48 (6 revisit-only) | 30 | 0 errors, deadlock-free | 01s |
| `MetaFSGitWorktree.tla` *(v0.3.0)* | 5,182,501 | 831,396 | 46/46 (0 revisit-only) | 29 | 0 errors, deadlock-free | 10s |
| **`MetaFSNodeLifecycleV2.tla` *(v2)*** | **5,577,299** | **825,702** | **71/71 (6 revisit-only)** | **38** | **0 errors, deadlock-free** | **48s** |
| **`MetaFSGitStorage.tla` *(v1.0.0 substrate)*** | **6,162** | **3,201** | **45/45 (1 revisit-only)** | **32** | **0 errors, deadlock-free** | **00s** |

*(The 6 legitimate revisit-only actions in `MetaFSNodeLifecycleV2.tla` are `CreateFromWsAbortSrc` (`0:32,664`), `RestoreInternalAbort` (`0:191,684`), `DoctorRebuildCacheFromGit` (`0:115,930`), `DoctorRepairSnapAbort` (`0:9,527`), `DoctorRepairSnapAdopt` (`0:10,930`), and `DoctorRepairRestoreAbort` (`0:175,949`), each restoring or matching a previously visited state. Note: the 3 `v0.3.0` rows in §1 retain their original baseline CI runtimes; the table above records the exact sequential macOS run from `./scripts/check_tla.sh` on 2026-12-27.)*

### 4.2 Real Concurrency Bugs Caught by TLC During V2 Formalization

| # | Invariant Violated | Counterexample Depth | Root Cause | Fix Verified in `MetaFSNodeLifecycleV2.tla` |
| --- | --- | ---: | --- | --- |
| 1 | `ReachableDagClosed` | 15 | `RestoreExternalBegin` checked `target \in ReachableFromAllRoots` before writing `cursorRef`, allowing concurrent `Rm(n1)` + `GitGcPruneUnreachable` to prune `target`'s parent while only `target` was held live by `LiveInFlightTarget` (TOCTOU race) | Removed `restore` / `restore_ext` from `LiveInFlightTarget`; re-verify `target \in ReachableFromAllRoots` atomically inside `RestoreExternalWriteCursorRef` when publishing `cursor` / `cursor-next` |
| 2 | `LiveWorkspaceCursorReachable` | 17 | Overwriting single `cursorRef[n]` (`3 -> 1`) while `nodeCursor[n] = 3` dropped Git survival protection for `3` before commit when concurrent `Rm(n1)` deleted `n1`'s refs | Added transient staging ref `cursorNextRef[n]` (`refs/metafs/nodes/<node_id>/cursor-next`) whenever replacing an existing `cursorRef[n] # NoSnap`; `cursor` keeps `A` rooted until commit promotes `cursor -> B` and clears `cursor-next`; `doctor --repair` / abort clears orphan `cursor-next` |

### 4.3 Safety Invariants (14/14 Verified, Zero `STATE_CONSTRAINT`)

1. `TypeOK`
2. `ValidNodeTransitions` (4 live states `creating | ready | deleting | corrupted` + `absent`; zero `pruned`; monotonic `hasDeletedAudit` + `deleting -> absent => hasDeletedAudit'[n]`)
3. `NoActiveNameCollision`
4. `SinglePendingOpPerNode`
5. `LockHierarchyDeadlockFree` (0 locks `pin`/`unpin`, `<= 1` lock single-node ops, strict `src -> new` 2 locks on live-source `CreateFromWs`/`CreateFromSnapWs`, zero `child -> parent`)
6. `LiveWorkspaceBaseReachable` (incl. `nodeOriginSha` reachability for `ready` nodes)
7. `LiveWorkspaceCursorReachable` (global reachability always; covered by own core refs or `cursorRef[n]` when quiescent `ready`)
8. `AllRootsPointToLiveCommits` (`base`, `head`, `branch/*`, `cursor`, `cursor-next`, `pins/*`)
9. `ReachableDagClosed` (all ancestors of any reachable commit are live, reachable, and acyclic)
10. `DivergentHeadOnlyAfterBranch` (divergent `head` advances only after `branch/<seq>` exists; quiescent `head \notin branchRefs`)
11. `NoLeakedRefsOnAbsentNode` (`base`, `head`, `branch`, `cursor`, `cursor-next` all empty; `userPins` intentionally independent)
12. `SnapCacheSubsetOfOwnedReachable` (for `absent`/`creating`/`ready`, every `snapCache` entry is live, owned by `n`, and reachable from `n`'s core roots)
13. `DoctorRebuildMatchesOwnedGitCommits` (`RebuildCacheFromGit` walking from core roots stopping at `baseRef[n]` inclusive matches live `n`-owned reachable commits, and equals `snapCache[n]` whenever `nodeCacheIntact[n]` on `creating`/`ready`)
14. `NoOpOnAbsentNode` (no op, name, origin, cursor, cache, or lock on `absent` nodes; `hasDeletedAudit` consistency checked inside `ValidNodeTransitions`)

### 4.4 Model Configuration & Finite-Model Abstractions

- **Constants (`MetaFSNodeLifecycleV2.cfg`)**: pairwise-disjoint model values `Nodes = {n1, n2}`, `Names = {nm1, nm2}`, `Snaps = {s1, s2, s3}`, `Pins = {p1}`, `Workers = {w1, w2}` with exact 48-element product symmetry group `Symmetry == { pW @@ pN @@ pS @@ pNm : ... }` (zero `CHOOSE` operators anywhere in the spec).
- **Host root sentinel**: `NoSnap` (`"none"`) models the immutable host commit anchor / ref-absent sentinel outside `Snaps`. `CreateHost*` allocates a base commit `c \in Snaps` with `gitCommitParent[c] = NoSnap` so `GitGcPruneUnreachable` genuinely exercises base-root survival; clean `CreateFromWs` / `CreateFromSnap` reuse `origin` directly (foreign `MetaFS-Node` excluded from `snapCache`).
- **`VIEW StateView`**: excludes only the write-only `hasDeletedAudit` history bit from TLC fingerprinting; `hasDeletedAudit` is still updated by `RmComplete`/`DoctorRepairRmFinish` and asserted inside `CheckTransitions` on every state transition.
- **Global dead-op bound (`<= 1`)**: `CrashWorker` and `RmFailToCorrupted` require `\A m \in Nodes : ~DeadOp(m)` (still testing every crash boundary against every concurrent live op, keeping `RmFailToCorrupted` explicitly modeled). No-op crash on pre-mutation `ws_src_locked` (where only an OS lock was held) is omitted.
- **`MetaFS-Seq` abstracted out**: `RebuildCacheFromGit(n)` verifies `MetaFS-Node == n` plus the `baseRef[n]` inclusive stopping condition; monotonic single-node `MetaFS-Seq` (`next_seq += 1`) is orthogonal to cross-node reachability and omitted from state.
- **`RestoreExternal` commit granularity**: `RestoreExternalWriteCursorRef` (Step 1: atomic reachability check + write `cursor` or `cursor-next`) and `RestoreExternalCommit` (combining Steps 2–6: checkout + SQLite `nodeCursor` + CAS-promote `cursor` + CAS-delete `cursor-next` + commit op) model the pre-SQLite crash boundary; post-SQLite crash recovery (idempotently finishing Steps 4–5) is specified in `docs/RFC_V2_DOMAIN_MODEL.md` and deferred to Stage 2 E2E tests.
- **`DoctorMarkCorruptedAbortOp` guard**: narrowed to `nodeState[n] = "corrupted"` (1:1 RFC match: crashed `deleting` ops are idempotently completed to `absent` by `DoctorRepairRmFinish`, while I/O-failed `RmFailToCorrupted` leaves `corrupted` + `needs_doctor` which `DoctorMarkCorruptedAbortOp` clears for retry).

### 4.5 V2 Protocol Traceability (`v1.0.0` Implementation)

| V2 Protocol Element | TLA+ Actions / Invariants | `v1.0.0` Implementation Target |
| --- | --- | --- |
| 4 live states (`creating \| ready \| deleting \| corrupted`) + `absent`, zero `pruned` | `LegalNodeStep`, `ValidNodeTransitions`, `NoOpOnAbsentNode` | `src/store/sqlite.zig` (`workspaces`, `deleted_workspaces`, sentinel `clone_nodes` view, `user_version = 4`), `src/store/node.zig` |
| Git SoT & `refs/metafs/` roots (`base`, `head`, `branch/<seq>`, `cursor`, `cursor-next`, `pins/<name>`) | `baseRef`, `headRef`, `branchRefs`, `cursorRef`, `cursorNextRef`, `userPins`, `AllRootsPointToLiveCommits`, `ReachableDagClosed`, `NoLeakedRefsOnAbsentNode` | `src/git/refs.zig` (`formatBranchRef`, `formatCursorRef`, `formatCursorNextRef`, `formatUserPinRef`) |
| `CreateHost*` (1 lock), `CreateFromWs*` (strict 2-lock `src -> new`, auto-snap, clean + `born_dirty`), `CreateFromSnap*` (live ws 2-lock & post-`rm` `userPins` 1-lock) | `CreateHost*`, `CreateFromWs*`, `CreateFromSnap*`, `LockHierarchyDeadlockFree`, `LiveWorkspaceBaseReachable` | `src/cli/commands.zig` (`create --from <tree\|snapshot>`, `NodeLock(src) < NodeLock(new)`) |
| `Snap*` linear CAS & divergent `branch`-before-`head` | `SnapBeginLinear`, `SnapBeginDivergent`, `SnapWriteBranchRef`, `SnapAdvanceHeadRef`, `SnapCommit*`, `SnapAbortClean`, `DivergentHeadOnlyAfterBranch` | `src/git/checkpoint.zig`, `src/cli/commands.zig` (`snap`) |
| `RestoreInternal*` & `RestoreExternal*` (atomic reachability + `cursor-next` staging ref) | `RestoreInternal*`, `RestoreExternalBegin`, `RestoreExternalWriteCursorRef`, `RestoreExternalCommit`, `RestoreExternalAbort`, `LiveWorkspaceCursorReachable` | `src/git/rollback.zig`, `src/cli/commands.zig` (`restore` 6-step protocol) |
| `pin` / `unpin` (0 `NodeLock`s, lifecycle-independent) | `PinCreate`, `PinOverwrite`, `Unpin` | `src/git/refs.zig` (`pinRefCas`, `unpinRefCas`), `src/cli/commands.zig` |
| O(1) single-lock `rm` + immutable `deleted_workspaces` audit | `RmStart`, `RmDeleteOwnRefs`, `RmComplete`, `RmFailToCorrupted`, `hasDeletedAudit` | `src/git/refs.zig` (`deleteNodeRefsAtomic`), `src/store/node.zig` (`completeWorkspaceDeletion`), `src/cli/commands.zig` |
| Adversarial `git gc --prune=now` (prunes unreachable + crashed uncommitted commits) | `GitGcPruneUnreachable`, `IsCommitProtected`, `LiveInFlightTarget` | Git GC reachability axiom (`verifyCommitReachableAndClosed` in `src/git/refs.zig`) |
| Rebuildable `snapshot_cache` & `sys doctor --repair` / `--rebuild-cache` | `FaultDropSnapCache`, `FaultCorruptReadyNodeWithDeadSnap`, `DoctorRebuildCacheFromGit`, `DoctorRepairCreateAbort`, `DoctorRepairSnapAbort`, `DoctorRepairSnapAdopt`, `DoctorRepairSnapNonReadyRevert`, `DoctorRepairRestoreAbort`, `DoctorRepairRmFinish`, `DoctorMarkCorruptedAbortOp`, `SnapCacheSubsetOfOwnedReachable`, `DoctorRebuildMatchesOwnedGitCommits` | `src/cli/doctor.zig`, `src/git/refs.zig` (`walkOwnedCommitsForRebuild` / `walkOwnedCommitsForRebuildWithLegacy`), `src/store/checkpoint.zig` (`replaceSnapshotCacheForNode`) |

---

## 5. Companion `v1.0.0` Git Storage-Substrate Model (`MetaFSGitStorage.tla`)

Formal verification of the two non-atomic Git storage substrates behind the `bench/test_track3_ref_stress.py` failures reproduced on commits `3f6b793` and `ec498f0`:

1. **Two-layer `files` ref backend (`looseRef` + `packedRef`) and empty ref-dir pruning**: concurrent `git pack-refs --all --prune` atomically replaces `packed-refs` (bumping `packedVer`), locks/verifies/unlinks each loose ref one by one, and removes the empty `refs/metafs/nodes/<node_id>/` parent directory (`try_remove_empty_parents`, triggering `cannot lock ref '...': unable to create directory for ...` / `Invalid argument` on concurrent `update-ref`), while `readRefIfExists` / `listMetafsRefs` (`git for-each-ref`) scans `packed-refs` and loose refs non-atomically.
2. **Loose object fanout directory (`.git/objects/<xx>/`)**: concurrent `git gc` (`prune-packed`) removes an empty fanout shard directory between directory creation (`SnapObjEnsureDir`) and `tmp_obj_*` creation (`SnapObjCreateTmp`) in `commit-tree` / `write-tree` / `hash-object` / `add` / `update-index`. On macOS/APFS/XNU this race surfaces as `EINVAL` (`Invalid argument` in `git` stderr / `error.BadPathName` in Zig 0.16.0) as well as POSIX `ENOENT` (`No such file or directory` / `error.FileNotFound`).

### 5.1 Green-Phase TLC Stats (Exact `./scripts/check_tla.sh` Run)

| Specification | Config | States Generated | Distinct States | Actions Fired | Search Depth | Result | Runtime |
| --- | --- | ---: | ---: | ---: | ---: | --- | ---: |
| **`MetaFSGitStorage.tla`** | `SeqlockEnabled = TRUE`, `ObjRetryEnabled = TRUE`, `RefDirRetryEnabled = TRUE` | **6,162** | **3,201** | **45/45 (1 revisit-only)** | **32** | **0 errors, deadlock-free** | **00s** |

*(Note: TLC's `-coverage 1` report parsed by `scripts/check_tla.sh` reports `45/45` entries covering the 24 variable lines, `Init`, and 20 `Next` actions. The single revisit-only action is `ResetNode` (`0:264`), which cycles a cleanly deleted node back to the initial state to prevent terminal deadlock. Inner retry-path coverage confirmed in TLC output: `SnapScanFinish` 11 seqlock retries / 17 clean scans; `RmScanFinish` 68 seqlock retries / 131 clean scans; `RmVerifyFinish` 73 seqlock retries / 191 clean zero-ref checks; `SnapObjCreateTmp` 56 `ENOENT`/`EINVAL` retries / 84 writes; `SnapUpdateRefEnsureDir` `177:183`; `GitPackRefsRmdirEmptyRefDir` `500:920`; `SnapUpdateRefLockContention` `53:54`; `SnapUpdateRefCas` 99 ref-dir retries / 273 CAS commits; `RmDeleteLockContention` `136:288`.)*

### 5.2 Red-Phase Counterexamples Reproduced (Pre-Fix Toggle Verification)

All counterexamples were reproduced deterministically via `tlc2.TLC -workers 1` against [`MetaFSGitStorage.tla`](MetaFSGitStorage.tla) using temporary scratch `.cfg` files under `/tmp/` (not committed):

| # | Toggle Override | Invariant Violated | Counterexample Depth | TLC Search Stats | Shortest Trace Summary |
| --- | --- | --- | ---: | --- | --- |
| 1 | `SeqlockEnabled = FALSE`, `ObjRetryEnabled = TRUE` *(pre-`RefDirRetryEnabled` baseline)* | `NoFalseCasOnOwnedRef` | **9** | 313 generated, 183 distinct, 55 left on queue (`00s`) | `Init -> SnapBegin -> SnapScanStart -> GitPackRefsWritePacked -> GitPackRefsPruneOne("head") -> SnapScanFinish` (phantom `0`) `-> SnapObjEnsureDir -> SnapObjCreateTmp -> SnapUpdateRefCas` (`0 # 1` -> `snapCasMismatch`) |
| 2 | `SeqlockEnabled = FALSE`, `ObjRetryEnabled = TRUE`, `RefDirRetryEnabled = TRUE` | `RmLeavesZeroRefs` | **7** | 169 generated, 105 distinct, 42 left on queue (`00s`) | `Init -> RmBegin -> RmScanStart -> GitPackRefsWritePacked -> GitPackRefsPruneOne("base") -> RmScanFinish` (misses `"base"`) `-> RmDeleteBatch` (`rmDone = TRUE` with `packedRef["base"] = 1`) |
| 3 | `SeqlockEnabled = TRUE`, `ObjRetryEnabled = FALSE`, `RefDirRetryEnabled = TRUE` | `NoTransientObjWriteFailure` | **7** | 172 generated, 107 distinct, 43 left on queue (`00s`) | `Init -> SnapBegin -> SnapScanStart -> SnapScanFinish -> SnapObjEnsureDir -> GitGcRmdirEmptyObjDir -> SnapObjCreateTmp` (`ENOENT`/`EINVAL` -> `objWriteFailed`) |
| 4 | `SeqlockEnabled = TRUE`, `ObjRetryEnabled = TRUE`, `RefDirRetryEnabled = FALSE` | `NoFalseCasOnOwnedRef` | **12** | 941 generated, 508 distinct, 112 left on queue (`00s`) | `Init -> GitPackRefsWritePacked -> GitPackRefsPruneOne("base") -> GitPackRefsPruneOne("head") -> SnapBegin -> SnapScanStart -> SnapScanFinish -> SnapObjEnsureDir -> SnapObjCreateTmp -> SnapUpdateRefEnsureDir -> GitPackRefsRmdirEmptyRefDir` (`refDirExists = FALSE`) `-> SnapUpdateRefCas` (`snapCasMismatch = TRUE`) |

### 5.3 Safety Invariants (8/8 Verified) & Scope Notes

1. `TypeOK`
2. `NoFalseCasOnOwnedRef` (`~snapCasMismatch /\ ~rmCasMismatch` under exclusive `NodeLock`)
3. `RmLeavesZeroRefs` (`rmDone => \A r \in Refs : EffectiveRef(r) = 0`)
4. `NoTransientObjWriteFailure` (`~objWriteFailed`)
5. `EffectiveRefMatchesLogical` (`\A r \in Refs : EffectiveRef(r) = logicalRef[r]`, confirming `git pack-refs --all` write + lock-checked prune preserves logical values)
6. `PackToPruneCleanWhenIdle` (`packPhase = "idle" => packToPrune = {}`)
7. `SnapUpdatesHead` (`snapDone /\ ~rmDone /\ ownerPhase \notin {"rm_verify_start", "rm_verify_finish"} => EffectiveRef("head") = 2`)
8. `ObjWrittenDisjointFromFailure` (`~(objWritten /\ objWriteFailed)`)

- **Model constants (`MetaFSGitStorage.cfg`)**: `Refs = {"base", "head"}`, `Vals = {1, 2}`, `MaxPackRuns = 2`, `MaxRetries = 2`, `SeqlockEnabled = TRUE`, `ObjRetryEnabled = TRUE`, `RefDirRetryEnabled = TRUE`.
- **Finite-bound honesty note**: `MaxPackRuns = MaxRetries`, `gcRmdirBudget` starts at `MaxRetries`, and `refDirRmdirBudget` starts at `MaxRetries`, bounding concurrent `git pack-refs` / `git gc` rmdir interference per operation to `<= MaxRetries` (with `SnapUpdateRefLockContention` and `GitPackRefsRmdirEmptyRefDir` sharing the unified `casRetries` budget during `snap_update_ref`, matching `updateRefCas`). Beyond `MaxRetries`, the production implementation fails closed with a transient error (`GitFailed`) rather than issuing a false `CasMismatch` or marking `rm` complete with remaining refs.
- **Code traceability**: `src/git/refs.zig` (`readRefIfExists`, `listMetafsRefs`, `deleteNodeRefsAtomic`), `src/git/runner.zig` (`updateRefCas`, `classifyRefUpdateFailure` incl. `unable to create directory for` / `Invalid argument`, `isTransientObjectWriteStderr` incl. `ENOENT` / `EINVAL`, object-writing helpers `commit-tree`/`write-tree`/`hash-object`/`add`/`update-index`), `src/git/index_fast.zig` (`writeLooseObject` retrying `error.FileNotFound` / `error.BadPathName`), regression tests in `src/git/tests.zig` and `bench/test_track3_ref_stress.py`.

---

## 6. Antigravity Plugin `PreToolUse` Path-Jail Model (`MetaFSPreToolJail.tla`)

Formal verification of the harness-layer `PreToolUse` Path-Jail protocol for `invoke_subagent(TypeName: "self", Workspace: "inherit")` implemented in [`plugins/metafs/hooks.json`](../../plugins/metafs/hooks.json), [`plugins/metafs/scripts/metafs-lib.mjs`](../../plugins/metafs/scripts/metafs-lib.mjs), and [`plugins/metafs/scripts/pre-tool-use.mjs`](../../plugins/metafs/scripts/pre-tool-use.mjs).

### 6.1 Green-Phase TLC Stats (Exact `./scripts/check_tla.sh` Run)

| Specification | Config | States Generated | Distinct States | Actions Fired | Search Depth | Result | Runtime |
| --- | --- | ---: | ---: | ---: | ---: | --- | ---: |
| **`MetaFSPreToolJail.tla`** | All 8 safety toggles `TRUE` (`MaxSessionStart = 4`, `OldNegCacheThreshold = 4`) | **17,301** | **540** | **34/34 (5 revisit-only)** | **14** | **0 errors, deadlock-free** | **01s** |

*(Note: All 7/7 specs in `./scripts/check_tla.sh` passed with `0` errors and 100% top-level action coverage: `MetaFSNodeLifecycle` 63/63, `MetaFSBuildSlots` 48/48, `MetaFSGitWorktree` 46/46, `MetaFSNodeLifecycleV2` 71/71, `MetaFSGitStorage` 45/45, `MetaFSPreToolJail` 34/34, and `MetaFSResourceLedger` 20/20.)*

### 6.2 Red-Phase Counterexamples Reproduced (Pre-Hardening Toggle Verification)

Each of the 8 safety toggles was flipped individually to `FALSE` via `tlc2.TLC -workers 1` using temporary scratch `.cfg` files (removed immediately after):

| # | Toggle Override (`= FALSE`) | Invariant Violated | Depth | TLC Search Stats | Shortest Counterexample Trace |
| --- | --- | --- | ---: | --- | --- |
| 1 | `StopAtTurnBoundary` | `CoordinatorNeverJailed` | **5** | 97 generated, 39 distinct, 22 left | `Initial -> CoordAdvanceSession -> CoordUserTurn -> CoordReceiveSubReplyWithMarker -> CoordToolCall` |
| 2 | `SafeNegCache` | `JailedMonotonic` | **7** | 2,289 generated, 236 distinct, 93 left | `Initial -> SubAddSessionStart (×4) -> SubEarlyProbeBeforeBirth -> SubDeliverBirthMarker` |
| 3 | `FailClosedOnDeletedWs` | `NoFailOpenAfterDeletion` | **5** | 288 generated, 78 distinct, 41 left | `Initial -> SubDeliverBirthMarker -> SubStartModelTurn -> DeleteWorkspace -> SubFileWrite` |
| 4 | `StrictWriteRootAndSymlinks` | `NoControlPlaneTamper` | **4** | 67 generated, 39 distinct, 23 left | `Initial -> SubDeliverBirthMarker -> SubStartModelTurn -> SubFileWrite` |
| 5 | `GuardAgyFast` | `NoHostMutationFromJailed` | **4** | 78 generated, 39 distinct, 23 left | `Initial -> SubDeliverBirthMarker -> SubStartModelTurn -> SubAgyFastOp` |
| 6 | `GuardShell` | `NoHostMutationFromJailed` | **4** | 85 generated, 39 distinct, 23 left | `Initial -> SubDeliverBirthMarker -> SubStartModelTurn -> SubShellCmd` |
| 7 | `BlockControlPlane` | `NoNestedJailbreak` | **4** | 92 generated, 39 distinct, 23 left | `Initial -> SubDeliverBirthMarker -> SubStartModelTurn -> SubControlPlaneCall` |
| 8 | `BlockHostMetafsInternal` | `NoControlPlaneTamper` | **4** | 72 generated, 39 distinct, 23 left | `Initial -> SubDeliverBirthMarker -> SubStartModelTurn -> SubFileWrite` |

### 6.3 Safety Invariants (10/10 Verified) & Threat-Model Scope Boundary

1. `TypeOK`
2. `CoordinatorNeverJailed` (`~coordFalselyJailed /\ coordCache # "jailed"`)
3. `JailedMonotonic` (`subPhase \in {"birth_marker", "model_turn"} => subCache # "not_jailed"`)
4. `NoFailOpenAfterDeletion` (`~failOpenAfterDelete`)
5. `NoHostMutationFromJailed` (`~hostMutatedByJailed`)
6. `NoControlPlaneTamper` (`~controlPlaneTampered`)
7. `NoHostGitReadFromJailed` (`~hostGitReadByJailed`)
8. `NoShimDowngrade` (`~shimDowngraded`)
9. `NoForbiddenMetafsOp` (`~forbiddenMetafsRan`)
10. `NoNestedJailbreak` (`~nestedUnjailedSpawn /\ ~coordWorktreeAllowed`)

- **Honest threat-model boundary**: `MetaFSPreToolJail.tla` and `PreToolUse` enforce **harness-layer tool mediation** against LLM path slips, symlink/dangling-symlink escapes, `mcp_agy-fast` shell bypasses, recursive unjailed spawns, wrapper/downgrade/nested `metafs` escapes, and premature/stale cache failures. They do **not** model an OS kernel sandbox: arbitrary scripts executing inside `sh` (e.g., dynamically constructed paths in `python3`) and Antigravity's user-hook crash/timeout fail-open behavior remain outside harness-layer guarantees. Use `metafs exec <ws> --no-slot --git-shim=readonly -- agy|claude` for OS-level containment.
- **Test traceability**: adversarial E2E suite in [`plugins/metafs/scripts/test_plugin.mjs`](../../plugins/metafs/scripts/test_plugin.mjs) (8/8 PASS) plus live `flash`-model `invoke_subagent(TypeName: "self", Workspace: "inherit")` 6/6 adversarial probe (host remap allowed into `work/`, symlink write denied, plugin self-edit denied, nested `metafs exec -- metafs rm` denied, recursive `invoke_subagent` denied, `fast_run_checks` denied; host untouched).

---

## 7. Two-Plane Resource Ledger Model (`MetaFSResourceLedger.tla`)

Formal verification of the crash-safe two-DB protocol in [`docs/RFC_LOCAL_STORAGE_AND_SLOTS.md`](../../docs/RFC_LOCAL_STORAGE_AND_SLOTS.md) spanning two independent project-local databases (`<repo>/.metafs/state.db`) sharing one pure host-global ledger (`~/.metafs/resources.db`, opaque `owner_token` only, zero project metadata).

### 7.1 Green-Phase TLC Stats

| Specification | Config | States Generated | Distinct States | Actions Fired | Search Depth | Result | Runtime |
| --- | --- | ---: | ---: | ---: | ---: | --- | ---: |
| **`MetaFSResourceLedger.tla`** | All 4 safety toggles `TRUE` (`Repos={"r1","r2"}`, `Tokens={"t1","t2"}`, `HostItems={"p1","p2"}`, `ProjItems={"ip1"}`, `MaxJobs=2`) | **689** | **217** | **20/20 (4 revisit-only)** | **13** | **0 errors, deadlock-free** | **00s** |

*(The 4 legitimate revisit-only actions are `ExecReleaseLease`, `RmStep3_Commit`, `DoctorRepairCreate`, and `DoctorRepairRm`, each returning to an earlier state cleanly.)*

### 7.2 Red-Phase Counterexamples Reproduced

| # | Toggle Override (`= FALSE`) | Invariant Violated | Depth | TLC Search Stats | Shortest Counterexample Trace |
| --- | --- | --- | ---: | --- | --- |
| 1 | `OpJournalBeforeHostClaim` | `NoLeakedHostResourceWhenQuiescent` | **4** | 10 generated, 9 distinct, 4 left | `Initial -> CreateStep1_Begin -> CreateStep2_ClaimHost -> CrashPendingCreate` |
| 2 | `DoctorReleasesHostOnDeadOp` | `NoLeakedHostResourceWhenQuiescent` | **5** | 41 generated, 28 distinct, 15 left | `Initial -> CreateStep1_Begin -> CreateStep2_ClaimHost -> CrashPendingCreate -> DoctorRepairCreate` |
| 3 | `HostMutualExclusionCheck` | `NoCrossRepoResourceCollision` | **5** | 45 generated, 29 distinct, 15 left | `Initial -> CreateStep1_Begin -> CreateStep2_ClaimHost -> CreateStep1_Begin -> CreateStep2_ClaimHost` |
| 4 | `CheckBuildLeaseBeforeRmRelease` | `NoMutOrReleaseDuringLiveBuild` | **6** | 87 generated, 48 distinct, 22 left | `Initial -> CreateStep1_Begin -> CreateStep2_ClaimHost -> CreateStep3_Ready -> ExecAcquireLease -> RmStep1_Begin` |

### 7.3 Safety Invariants (7/7 Verified)

1. `TypeOK`
2. `LockHierarchyDeadlockFree` (`~lockOrderViolated /\ ~dualTxOpen`)
3. `NoCrossRepoResourceCollision` (`\A i \in HostItems : Cardinality(hostAlloc[i]) <= 1`)
4. `NoProjectPoolCollision` (`\A r \in Repos, i \in ProjItems : projAlloc[r][i] \in {"none", TokenOf(r)}`)
5. `NoLeakedHostResourceWhenQuiescent` (quiescent `absent`/`none` repo holds zero host allocations, zero project allocations, and zero build leases)
6. `NoMutOrReleaseDuringLiveBuild` (live build lease implies `ready`, `opState = "none"`, and active host + project allocations)
7. `HostLedgerContainsZeroProjectInfo` (`Tokens \cap Repos = {}`, `hostAlloc[i] \subseteq Tokens`, `DOMAIN hostBuildLease = Tokens`)
