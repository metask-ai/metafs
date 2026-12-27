# MetaFS TLA+ Verification & State-Branch Coverage Matrix

This document maps MetaFS's three formal TLA+ specifications (`specs/tla/*.tla`) to concrete Zig unit and end-to-end tests so that every protocol invariant, state transition, crash-recovery path, concurrency guard, and Git/`git worktree` edge case is verified both **at the model level (TLC)** and **against the real SQLite + filesystem + Git implementation**.

> **Scope & Honesty Boundary**: TLA+ / TLC exhaustively verifies protocol logic, crash interleavings, lock ordering, and state-machine invariants inside a finite model. It does **not** prove OS kernel syscall behavior (for example, macOS `clonefileat` flag support, Linux `btrfs` `FICLONE`, or Darwin `setpgid` fork races). Those remain covered by native macOS and Linux CI jobs (`test-macos`, `test-linux`, and `linux-reflink-smoke`).

---

## 1. TLC Model Checking Summary

Reproduce locally or in CI with `./scripts/check_tla.sh` (pinned `tla2tools.jar v1.8.0`, SHA-256 verified, deadlock checking enabled, `-coverage 1` enforcing zero unfired top-level actions):

| Specification | States Generated | Distinct States | Actions Fired | Result | Runtime |
| --- | ---: | ---: | ---: | --- | ---: |
| `MetaFSNodeLifecycle.tla` | 660,199 | 148,822 | 63/63 (10 revisit-only) | 0 errors, deadlock-free | ~18s |
| `MetaFSBuildSlots.tla` | 387,081 | 58,284 | 48/48 (6 revisit-only) | 0 errors, deadlock-free | ~3s |
| `MetaFSGitWorktree.tla` | 5,182,501 | 831,396 | 46/46 (0 revisit-only) | 0 errors, deadlock-free | ~32s |

Note on `revisit-only`: in TLC `-coverage 1`, `<distinct>:<total>` counts new distinct states vs total firings; actions such as clean aborts (`RollbackAbort`, `CommitAbort`, etc.), resets (`OpComplete`, `DoctorReclaimDeadOp`, `DoctorRevokeIndeterminateLease`, `WarmReleaseSlot`, `GcPurgeWarmExecute`, `ResetPrunedNode`), and shared-post-state paths (`CheckpointBegin`/`CheckpointBeginDivergent` matching `ForkLiveAutoCkptBegin`, `DoctorRepairCheckpointAdopt` matching `CheckpointCommit*`, `DoctorRepairGcFinishRewind` matching `GcCommitRewindRef`, `DoctorRepairCheckpointAbortAndDropOrphanPin` matching `CheckpointAbortClean`) legitimately return to previously visited states (`distinct = 0, total > 0`). `scripts/check_tla.sh` fails if any top-level action has `total = 0`.
(Search depths: `MetaFSNodeLifecycle` = 45, `MetaFSBuildSlots` = 30, `MetaFSGitWorktree` = 29; runtimes above measured with all three specs run sequentially under `./scripts/check_tla.sh`.)

---

## 2. Bugs Found & Fixed Before/During Formalization

| # | Bug Found | Fix Location | Regression Test |
| --- | --- | --- | --- |
| 1 | `cmdCheckpoint` reloaded `fresh` under `NodeLock` without re-checking `state == .ready && node_kind != .host_root` | `src/cli/commands.zig` (`cmdCheckpoint`) | `E2E 26` (state rejection matrix) |
| 2 | `cmdFork` live auto-checkpoint wrote hidden `ckpt-N` refs without a `pending` `.checkpoint` row in `op_journal` or checking `hasRecoverableOpForNode(parent)` | `src/store/lock.zig`, `src/cli/commands.zig` (`cmdFork`) | `E2E 27` (busy parent reject + committed auto-ckpt op) |
| 3 | `cmdFork --at` did not reject `pending`/`needs_doctor` ops on `parent` or verify `tgt.git_ref` still existed in Git (race with crashed GC) | `src/store/lock.zig`, `src/cli/commands.zig` (`cmdFork`) | `E2E 27` (`NODE_BUSY` and `CHECKPOINT_REF_MISSING`) |
| 4 | `doctor --repair` computed `healthy` without checking `ops_reconciled == dead_ops_found`, counted live-PID creating nodes in `stuck.len`, and failed to idempotently commit `.gc` when the checkpoint row was already deleted | `src/cli/doctor.zig` | `E2E 27` (live-PID skip + unrepairable `.gc` + already-deleted `.gc`) |
| 5 | `exportBranch` missed branches actively mid-rebase (`rebase-merge/head-name`, `rebase-apply/head-name`) or mid-bisect (`BISECT_START`) under detached `HEAD` in host or linked `git worktree` (including relative `gitdir:`) | `src/git/export_branch.zig` | `src/git/tests.zig` (`exportBranch blocks rebasing/bisecting branches...`), `E2E 28` |
| 6 | `exportBranch` had a TOCTOU window between worktree/HEAD checks and `update-ref --no-deref`; `cmdCommit` lacked explicit `CasMismatch` -> `REF_CAS_CONFLICT` mapping | `src/git/export_branch.zig`, `src/cli/commands.zig` (`cmdCommit`) | `MetaFSGitWorktree.tla` (`MetafsExportAbortOnRace`), `src/git/tests.zig` |
| 7 | `MetaFSGitWorktree.tla` initially omitted `merging`/`cherry_picking` from `BranchProtectedByAnyWt` (caught by TLC `WorktreeBranchDisjoint` violation at depth 4) | `specs/tla/MetaFSGitWorktree.tla` | TLC `MetaFSGitWorktree` (`0` violations) |
| 8 | `detectHostMergeRebaseState` ignored `CHERRY_PICK_HEAD`/`REVERT_HEAD`; `freezeBaseWithOptions` wrote base refs without CAS `zero_sha` | `src/git/base.zig` | `src/git/tests.zig` (`detectHostMergeRebaseState treats CHERRY_PICK_HEAD/REVERT_HEAD...`), `E2E 28` |

---

## 3. Specification-to-Test Traceability

### 3.1 `MetaFSNodeLifecycle.tla`

**Invariants (15)**: `TypeOK`, `ValidNodeTransitions`, `PrunedTimestampInvariant`, `NoActiveNameCollision`, `NoDanglingOriginPin`, `NoDanglingParentPin`, `NoDanglingActivePin`, `NoOrphanParentNode`, `LiveNodeCkptsReachableInGit`, `AllUnclaimedCkptsReachableInGit`, `GcNeverDeletesPinnedCkpt`, `NoLeakedRefsOnAbsentNode`, `SinglePendingOpPerNode`, plus Track 3 protocol invariants `DivergentHeadOnlyAfterPin` and `QuiescentRefsMatchDb`.

**Finite-Model Abstraction Notes**:
- **Single-leaf GC vs batched `dead_chain`**: `MetaFSNodeLifecycle.tla` models single-leaf `delete` / `rewind` steps so every crash boundary is exercised within `CkptIds = {1, 2, 3}`, whereas `src/store/gc.zig` (`findGcRefActions` / `finalizeGcRefAction`) batches unpinned non-branching `dead_chain` rows in one SQLite transaction.
- **Pin rewind & non-ready revert bounds**: with `CkptIds = {1, 2, 3}`, `GcClaimRewindRef` / `DoctorRepairGcFinishRewind` exercise `head` rewinds (`3 -> 2`) while `pin` is exercised by `GcClaimDeleteRef` / `DoctorRepairGcFinishDelete` (rewinding a `pin` requires a 4-checkpoint chain). `FaultCorruptReadyNodeWithDeadCkpt` models external corruption / manual DB repair so `DoctorRepairCheckpointNonReadyRevert` is actively checked rather than unreachable.
- **Track 3 test status**: `state_matrix_tests.zig` (legacy migration, `node_git_refs` backfill, atomic `PRAGMA user_version = 2` migration), `src/git/tests.zig`, `E2E 29`, `E2E 30`, and `bench/test_track3_ref_stress.py` (`20×20` concurrent + per-checkpoint `git cat-file -e` + exact `{base, head}` check on `ctrl-50`) all **PASS** locally on macOS `v0.2.0` and are wired into CI (`test-macos`, `test-linux`, and `release.yml`).
- **Crash-boundary scope note**: `MetaFSNodeLifecycle.tla` models crash injection at modeled non-atomic boundaries within `CkptIds = {1, 2, 3}` (single-leaf GC delete/rewind); multi-row `dead_chain` batching, real OS `SIGKILL` timings, and filesystem/Git binary edge cases are verified by `E2E 21`, `E2E 30`, `E2E 33`, and `E2E 37`.

| State / Action / Guard | Code Location | Zig Test Coverage |
| --- | --- | --- |
| 5×5 `NodeState` matrix (7 legal, 18 illegal) | `src/core/root.zig`, `src/store/node.zig` | `src/core/root.zig` (`5-state NodeState transitions...`), `src/store/state_matrix_tests.zig` (`exhaustive 5x5 SQLite transitionNodeState matrix...`) |
| `pruned_at_ms` nullability & CAS conflict | `src/store/node.zig` | `src/store/state_matrix_tests.zig` (`exhaustive 5x5 SQLite transitionNodeState matrix...`) |
| State-gated mutations (`updateNodeReady`, `updateNodeBackendUsed`, `updateNodeExport`, `updateNodeActiveCheckpoint`) | `src/store/node.zig` | `src/store/state_matrix_tests.zig` (`state-gated node mutations and active-name uniqueness...`) |
| Active-name uniqueness across 4 active states + reuse after `pruned` | `src/store/sqlite.zig` (`idx_clone_nodes_active_name`) | `src/store/state_matrix_tests.zig` (`state-gated node mutations and active-name uniqueness...`) |
| Converged ref model (`baseRef`, `headRef`, `pinRefs`, `dbHeadRef`, `dbPinRefs`), legacy `UNIQUE(git_ref)` schema migration & `node_git_refs` backfill | `src/store/sqlite.zig`, `src/store/checkpoint.zig` | `src/store/state_matrix_tests.zig` (legacy schema migration & `node_git_refs` backfill), `E2E 29` (50 linear checkpoints -> 2 refs: `base` + `head`) |
| Linear checkpoint CAS advance (`CheckpointBegin` -> `CheckpointAdvanceHeadRef` -> `CheckpointCommit`) & shared `ForkLiveAutoCkptBegin` | `src/git/checkpoint.zig`, `src/cli/commands.zig` | `src/git/tests.zig` (`createCheckpointAtRef` linear CAS advance & stale `expected_old_sha` `CasMismatch`), `E2E 29` (50 consecutive linear checkpoints, rollback `ckpt-1`/`ckpt-25`/`ckpt-50`, `fork --at ckpt-17`) |
| Divergent checkpoint pin-before-head (`CheckpointBeginDivergent` -> `CheckpointWritePinRef` -> `CheckpointAdvanceHeadRef` -> `CheckpointCommitDivergent`, `DivergentHeadOnlyAfterPin`) | `src/git/checkpoint.zig`, `src/cli/commands.zig` | `src/git/tests.zig` (`createCheckpointAtRef` divergent `pin-<seq>` created before `head` & idempotent retry), `E2E 30` (rollback divergence -> `pin-<seq>` + `fork --at` + host `git gc --prune=now`) |
| `EffectiveParent` / `AncestorsOrSelf` reachability (`NoDangling*Pin`, `LiveNodeCkptsReachableInGit`, `AllUnclaimedCkptsReachableInGit`) | `src/store/checkpoint.zig`, `src/git/checkpoint.zig`, `src/cli/commands.zig` | `E2E 29`, `E2E 30` (surviving commits across host `git gc --prune=now`) |
| `create` / `fork` (live auto-ckpt & historical `--at`) / `checkpoint` / `rollback` / `commit` / `rm` (`--force` 2-step `creating -> corrupted -> pruning`) | `src/cli/commands.zig` | `E2E 1–3`, `E2E 6–7`, `E2E 21`, `E2E 26`, `E2E 27`, `E2E 29`, `E2E 30` |
| GC Fast-Delete (`GcClaimDeleteRef` -> `GcExecDeleteRef` -> `GcCommitDeleteRef`) & Fast-Rewind (`GcClaimRewindRef` -> `GcExecRewindRef` -> `GcCommitRewindRef`), 3 checkpoint guards + non-pruned owner filter | `src/store/gc.zig`, `src/cli/commands.zig` | `src/store/root.zig` (`GC eligibility enforces...`), `src/store/state_matrix_tests.zig` (`isolated GC guard matrix...`, `findGcRefActions` 50-ckpt linear fast-delete, pinned-ancestor fast-rewind, divergent `pin` delete), `E2E 14`, `E2E 29`, `E2E 30` |
| `gc` tombstone guards (child, checkpoint, `node_git_refs`, `pending` op, `needs_doctor` op; `committed`/`aborted` non-blocking) & `NoLeakedRefsOnAbsentNode` | `src/store/gc.zig` | `src/store/state_matrix_tests.zig` (`isolated GC guard matrix...`, tombstone guard rejecting live `node_git_refs`), `E2E 29`, `E2E 30` |
| `hasRecoverableOpForNode` across empty + 4 `OpStatus` values | `src/store/lock.zig` | `src/store/state_matrix_tests.zig` (`hasRecoverableOpForNode and acquireBuildSlot...`) |
| `doctor --repair` full recovery matrix: `.create`/`.fork` orphan `base` drop, `.checkpoint` abort + orphan `pin` drop (pre-`head` advance), `.checkpoint` adopt with `pin` (post-`head` advance, `ready`), `.checkpoint` non-ready revert + orphan `pin` drop (`FaultCorruptReadyNodeWithDeadCkpt`), `.gc` idempotent finish delete & finish rewind, `.rollback`/`.commit`/`.rm` abort, live-PID skip, stuck `creating`/`pruning`, `QuiescentRefsMatchDb` | `src/cli/doctor.zig` | `E2E 6`, `E2E 21`, `E2E 27`, `E2E 30` (3 Track 3 crash boundaries: orphan `pin` before `head` advance, `head` advanced adopted with `pin`, mid-GC rewind crash completed) |

### 3.2 `MetaFSBuildSlots.tla`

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
| Orthogonal `nodeSlotAllocated` (`MutFinish("pruned")`, `ResetPrunedNode`, `SlotTracksNonPrunedNode`) independent of `build_slot_leases` (v0.3.0) | `src/store/sqlite.zig` (`clone_nodes.slot`), `src/store/node.zig` (`allocateSmallestFreeSlot`) | `src/store/state_matrix_tests.zig` (v0.3.0 v2->v3 `clone_nodes.slot` migration, uniqueness & reuse) |
| `isLeaseRecordAlive` full `holder_pid` × `holder_pgid` truth table (alive/dead/mismatched/start0) | `src/store/slots.zig` | `src/store/state_matrix_tests.zig` (`isLeaseRecordAlive full holder_pid x holder_pgid truth table`), `E2E 16`, `E2E 18` |
| Linux `/proc` tri-state indeterminate fail-closed scan | `src/store/slots.zig` | `src/store/slots.zig` (`parseProcStatStateAndPgrp...`, `aggregateProcScan...`) |
| `warm` acquires slot before `.tmp-*`, holds wrapper PID through rename/`.old-*`, concurrent `gc --purge-warm-cache` skips live staging | `src/cli/exec_env.zig`, `src/cli/commands.zig` | `E2E 15`, `E2E 20`, `E2E 24` |

### 3.3 `MetaFSGitWorktree.tla`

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
