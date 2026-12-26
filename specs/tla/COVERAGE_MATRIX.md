# MetaFS TLA+ Verification & State-Branch Coverage Matrix

This document maps MetaFS's three formal TLA+ specifications (`specs/tla/*.tla`) to concrete Zig unit and end-to-end tests so that every protocol invariant, state transition, crash-recovery path, concurrency guard, and Git/`git worktree` edge case is verified both **at the model level (TLC)** and **against the real SQLite + filesystem + Git implementation**.

> **Scope & Honesty Boundary**: TLA+ / TLC exhaustively verifies protocol logic, crash interleavings, lock ordering, and state-machine invariants inside a finite model. It does **not** prove OS kernel syscall behavior (for example, macOS `clonefileat` flag support, Linux `btrfs` `FICLONE`, or Darwin `setpgid` fork races). Those remain covered by native macOS and Linux CI jobs (`test-macos`, `test-linux`, and `linux-reflink-smoke`).

---

## 1. TLC Model Checking Summary

Reproduce locally or in CI with `./scripts/check_tla.sh` (pinned `tla2tools.jar v1.8.0`, SHA-256 verified, deadlock checking enabled, `-coverage 1` enforcing zero unfired top-level actions):

| Specification | States Generated | Distinct States | Actions Fired | Result | Runtime |
| --- | ---: | ---: | ---: | --- | ---: |
| `MetaFSNodeLifecycle.tla` | 577,003 | 131,746 | 52/52 (5 revisit-only) | 0 errors, deadlock-free | ~6s |
| `MetaFSBuildSlots.tla` | 75,487 | 14,592 | 40/40 (3 revisit-only) | 0 errors, deadlock-free | ~1s |
| `MetaFSGitWorktree.tla` | 5,182,501 | 831,396 | 46/46 (0 revisit-only) | 0 errors, deadlock-free | ~21s |

Note on `revisit-only`: in TLC `-coverage 1`, `<distinct>:<total>` counts new distinct states vs total firings; actions such as clean aborts (`RollbackAbort`, `CommitAbort`, etc.) legitimately return to previously visited states (`distinct = 0, total > 0`). `scripts/check_tla.sh` fails if any top-level action has `total = 0`.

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

**Invariants**: `TypeOK`, `ValidNodeTransitions`, `PrunedTimestampInvariant`, `NoActiveNameCollision`, `NoDanglingOriginPin`, `NoDanglingParentPin`, `NoDanglingActivePin`, `NoOrphanParentNode`, `LiveNodeCkptsHaveGitRef`, `GcNeverDeletesPinnedCkpt`, `SinglePendingOpPerNode`.

| State / Action / Guard | Code Location | Zig Test Coverage |
| --- | --- | --- |
| 5×5 `NodeState` matrix (7 legal, 18 illegal) | `src/core/root.zig`, `src/store/node.zig` | `src/core/root.zig` (`5-state NodeState transitions...`), `src/store/state_matrix_tests.zig` (`exhaustive 5x5 SQLite transitionNodeState matrix...`) |
| `pruned_at_ms` nullability & CAS conflict | `src/store/node.zig` | `src/store/state_matrix_tests.zig` (`exhaustive 5x5 SQLite transitionNodeState matrix...`) |
| State-gated mutations (`updateNodeReady`, `updateNodeBackendUsed`, `updateNodeExport`, `updateNodeActiveCheckpoint`) | `src/store/node.zig` | `src/store/state_matrix_tests.zig` (`state-gated node mutations and active-name uniqueness...`) |
| Active-name uniqueness across 4 active states + reuse after `pruned` | `src/store/sqlite.zig` (`idx_clone_nodes_active_name`) | `src/store/state_matrix_tests.zig` (`state-gated node mutations and active-name uniqueness...`) |
| `create` / `fork` (live auto-ckpt & historical `--at`) / `checkpoint` / `rollback` / `commit` / `rm` (`--force` 2-step `creating -> corrupted -> pruning`) | `src/cli/commands.zig` | `E2E 1–3`, `E2E 6–7`, `E2E 21`, `E2E 26`, `E2E 27` |
| `gc` 3 checkpoint guards individually (`origin_checkpoint_id`, `parent_checkpoint_id`, `active_checkpoint_id`) + non-pruned owner filter | `src/store/gc.zig` | `src/store/root.zig` (`GC eligibility enforces...`), `src/store/state_matrix_tests.zig` (`isolated GC guard matrix...`), `E2E 14` |
| `gc` 4 tombstone guards individually (child, checkpoint, `pending` op, `needs_doctor` op; `committed`/`aborted` non-blocking) | `src/store/gc.zig` | `src/store/state_matrix_tests.zig` (`isolated GC guard matrix...`) |
| `hasRecoverableOpForNode` across empty + 4 `OpStatus` values | `src/store/lock.zig` | `src/store/state_matrix_tests.zig` (`hasRecoverableOpForNode and acquireBuildSlot...`) |
| `doctor --repair` full `OpType` recovery matrix (`.create`, `.fork`, `.checkpoint` adopt / non-ready / already-in-DB, `.gc` ref present / gone / row gone / invalid SHA, `.rollback`, `.commit`, `.rm`, live-PID skip, stuck `creating`/`pruning`) | `src/cli/doctor.zig` | `E2E 6`, `E2E 21`, `E2E 27` |

### 3.2 `MetaFSBuildSlots.tla`

**Invariants**: `TypeOK`, `LockHierarchyInvariant`, `PooledBudgetNeverExceeded`, `NoMutDuringLiveBuild`, `GcNeverDeletesLiveWarmStaging`, `DeadLeaseReclaimable`.

| State / Action / Guard | Code Location | Zig Test Coverage |
| --- | --- | --- |
| `NodeLock -> BuildSlotsLock -> BEGIN IMMEDIATE` & pooled cap | `src/store/slots.zig` | `src/store/slots.zig` (`acquireBuildSlot saturation...`, `8-thread contention test...`) |
| `unpooled` (`--no-slot`) bypasses pool budget yet blocks `rm`/`rollback` | `src/store/slots.zig`, `src/cli/exec_env.zig` | `src/store/slots.zig` (`unpooled lease bypasses...`), `E2E 16` |
| `validate_node_ready` across all 5 `NodeState`s × 4 `OpStatus`es | `src/store/slots.zig` | `src/store/slots.zig`, `src/store/state_matrix_tests.zig` (`hasRecoverableOpForNode and acquireBuildSlot...`) |
| Launch barrier (`fork -> setpgid -> bind_cb -> go_pipe -> execve`) | `src/cli/exec_env.zig` | `src/cli/exec_env.zig` (`spawnWithLaunchBarrier failing bind_cb...`, `succeeding bind_cb...`) |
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
