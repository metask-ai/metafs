# MetaFS TLA+ & Runtime Verification Coverage Matrix

Authoritative traceability mapping MetaFS's three orthogonal TLA+ specifications ([`MetaFSResourcePlane.tla`](MetaFSResourcePlane.tla), [`MetaFSGitSubstrate.tla`](MetaFSGitSubstrate.tla), [`MetaFSWorkspaceTrajectory.tla`](MetaFSWorkspaceTrajectory.tla)), Layer 3 post-commit delta trace validator ([`MetaFSResourcePlaneTrace.tla`](MetaFSResourcePlaneTrace.tla)), and Layer 1/Layer 2 Runtime Verification (`src/core/rv.zig`) to concrete Zig and Node.js tests (see [`docs/internal/ARCHITECTURE.md`](../../docs/internal/ARCHITECTURE.md) §4).

> **Verification Boundary (CCF vs. MongoDB Lesson)**:
> - **Layer 3 (TLA+ & Delta Trace)**: Exhaustively verifies protocol concurrency, lock hierarchies, non-atomic crash/GC windows, two-plane resource isolation, `domain_id` container partitioning, and the Markov `Step` causal ledger.
> - **Layers 1 & 2 (`src/core/rv.zig` + Dirty-World Chains)**: Compiled-in `OpStep`/`OpStatus` DFAs, required per-step payloads, `rv.require` / `rv.requireImplies` paired invariants, `rv.Probe` (`sometimes`) coverage assertions, in-process declarative hook guardrail tables (`plugins/metafs/scripts/test_plugin.mjs`), and native macOS/Linux CoW filesystem suites (`test-macos`, `test-linux`, `linux-reflink-smoke`).

---

## 1. Consolidated TLC Model Checking Suite (`./scripts/check_tla.sh`)

Reproduce via `./scripts/check_tla.sh` (honors `-workers "${METAFS_BUILD_JOBS:-auto}"`, deadlock checking enabled, `-coverage 1` enforcing 100% top-level action coverage with zero unfired actions).

| Specification | Scope & Role | Generated / Distinct States | Safety Invariants | Actions | TLC Runtime |
| --- | --- | ---: | ---: | ---: | ---: |
| **`MetaFSResourcePlane.tla`** | Two-plane `<repo>/.metafs/state.db` + `~/.metafs/resources.db` opaque `owner_token`, `domain_id` container isolation, `pooled`/`unpooled` PGID leases (`reserved` vs `effJobs` bounded opportunistic overcommit + reachability witnesses & counterexample check), `resource_locks`, `warm` vs `gc`, `doctor` dead-op host release | 1,311,691 / 160,848 | 12/12 | 39/39 (100%) | **5s (0 errors)** |
| **`MetaFSGitSubstrate.tla`** | Two-layer `files` ref backend (`looseRef` + `packedRef`) seqlock `for-each-ref` + `update-ref` CAS + `.git/objects/<xx>/` fanout retry under concurrent `git pack-refs --all --prune` & `git gc` `rmdir` | 6,162 / 3,201 | 8/8 | 43/43 (100%) | **<1s (0 errors)** |
| **`MetaFSWorkspaceTrajectory.tla`** | 4-state Workspace (`creating \| ready \| deleting \| corrupted` + `absent`), Git Survival Roots (`base`, `head`, `branch/*`, `cursor`, `cursor-next`, `pins/*`), adversarial `git gc`, and **Markov `Step` Causal Ledger** (`(wsDigest, wsSeeds)` verification equivalence, `EditSeeds`, `verified -> revoked` failure revocation, `snap` bridge, revocation-safe pruning) | 304,339 / 107,883 | 22/22 | 62/62 (100%) | **9s (0 errors)** |

---

## 2. Specification-to-Code & Test Traceability

### 2.1 `MetaFSWorkspaceTrajectory.tla` (Lifecycle, Git Roots & Markov `Step` Ledger)

| Invariant / Mechanism | Production Implementation | Test & RV Coverage |
| --- | --- | --- |
| `ValidNodeTransitions`, `NoActiveNameCollision`, `NoOpOnAbsentNode` (4 live states + `deleted_workspaces`) | `src/store/sqlite.zig` (`user_version = 5`), `src/store/node.zig` (`completeWorkspaceDeletion`) | `src/store/state_matrix_tests.zig` (`4x4` CAS matrix, O(1) deletion), `rv.Probe.rm_complete_o1` |
| `SinglePendingOpPerNode`, `LockHierarchyDeadlockFree` (`0` locks `pin`/`unpin`, `1` lock single-node, `src -> new` 2-lock fork) | `src/store/lock.zig` (`NodeLock`, `op_journal` DFA), `src/cli/cmd_create.zig` | `src/store/state_matrix_tests.zig`, `src/cli/e2e/lineage_and_export_test.zig`, `src/cli/e2e/model_and_trace_test.zig` |
| `LiveWorkspaceBaseReachable`, `LiveWorkspaceCursorReachable`, `AllRootsPointToLiveCommits`, `ReachableDagClosed`, `DivergentHeadOnlyAfterBranch`, `NoLeakedRefsOnAbsentNode` | `src/git/refs.zig` (`base`, `head`, `branch/<seq>`, `cursor`, `cursor-next`, `pins/<name>`), `src/cli/cmd_snap_restore.zig` | `src/cli/e2e/lineage_and_export_test.zig`, `src/cli/e2e/fault_and_doctor_test.zig`, `rv.Probe.snap_divergent_branch_ref`, `rv.Probe.restore_external_cursor_next_promote` |
| `SnapCacheSubsetOfOwnedReachable`, `DoctorRebuildMatchesOwnedGitCommits` | `src/cli/doctor.zig` (`--rebuild-cache`), `src/store/checkpoint.zig` | `src/cli/e2e/fault_and_doctor_test.zig`, `rv.Probe.doctor_rebuild_cache_from_git` |
| `VerifySoundnessInv`, `SeedsMismatchNotVerifiedInv`, `MarkovSnapPreservesVerified`, `MutatingOrFailedExecNeverVerifies`, `RestorableIffCleanAtCursor` | `src/git/seeds.zig` (`computeSeedsDigest` stat-first budget excluding `warm_dirs`/`exclude_dirs`), `src/git/checkpoint.zig` (`computeFastStateDigest`), `src/store/steps.zig` (`verify_key`, `computeScopedCommandId`, `revokeMatchingVerificationsOnFailure`, `listObservedStepsForDigest`), `src/cli/exec_env.zig`, `src/cli/cmd_step_log.zig` | `src/cli/e2e/verification_oracle_test.zig` (direct-execution black-box oracle), `src/store/state_matrix_tests.zig`, `rv.Probe.{verify_reuse_qualified_hit, verify_reuse_rejected_input_or_env, verify_revoked_by_newer_failure, step_snap_verified_bridge}` |
| `PrunePreservesVerifiedAndForkLineage`, `PruneNeverResurrectsRevokedInv`, `CausalLineageIntactAcrossFork` | `src/store/steps.zig` (`pruneWorkspaceExecSteps` protecting `origin_step_id` + `:ok:` anchors without preserving/resurrecting `:revoked:`, `findOriginStepIdForSnapshot`, `traceLineageSteps`), `src/store/gc.zig` (`purgeOrphanSteps`) | `src/store/state_matrix_tests.zig` (500-row revocation- & fork-safe prune, snapshot/pin origin lookup, live-lineage orphan GC), `src/cli/e2e/verification_oracle_test.zig`, `rv.Probe.{step_lineage_cross_fork, step_prune_preserves_green_and_origin}` |

### 2.2 `MetaFSResourcePlane.tla` & `MetaFSResourcePlaneTrace.tla` (Two-Plane Ledger & Containers)

| Invariant / Mechanism | Production Implementation | Test & RV Coverage |
| --- | --- | --- |
| `HostLedgerContainsZeroProjectInfo`, `NoCrossRepoResourceCollision`, `NoProjectPoolCollision` | `src/store/resources.zig` (`validateOpaqueOwnerToken`, `claimScopedPoolItem`, `claimHostPorts*`) | `src/store/state_matrix_tests.zig`, `src/cli/e2e/cache_and_resource_test.zig` |
| `ForeignDomainNeverReclaimedOrCounted`, `PooledBudgetNeverExceededPerDomain`, `IdleBurstBoundedOvercommit`, `ResourceLockCapacityNeverExceeded` | `src/store/slots.zig` (`currentKernelDomainId`, `computePlannedJobs`, `acquireBuildSlotAndLocks`, `reclaimDeadDomainRows`, `CompositeLeaseView`) | `src/store/slots.zig`, `src/store/state_matrix_tests.zig`, `src/cli/e2e/cache_and_resource_test.zig` (independent black-box oracle), `./scripts/check_tla.sh` (`WitnessNoIdleBurstEverFires`, `WitnessNoOpportunisticOvercommit`, negative guard-removal counterexample), `rv.Probe.{slot_foreign_domain_isolated, resource_lock_contended_or_reclaimed}` |
| `NoLeakedHostResourceWhenQuiescent`, `NoMutOrReleaseDuringLiveBuild`, `GcNeverDeletesLiveWarmStaging` | `src/store/liveness.zig` (`evalSingleHolderLiveness`, `evalLeaseLiveness`), `src/cli/exec_env.zig`, `src/cli/doctor.zig` | `src/store/state_matrix_tests.zig` (108-state pure truth table), `src/cli/e2e/cache_and_resource_test.zig`, `./scripts/check_tla_trace.sh` |

- **Layer 3 Ground-Truth Delta Trace (`./scripts/check_tla_trace.sh`)**: Captures real post-commit SQLite snapshots (`src/store/ledger_trace.zig`) from a two-repo Zig E2E scenario (`zig build test-ledger-trace`), verifies all 12 trace actions and 12 `MetaFSResourcePlane` invariants in TLC, and runs 4 Red-Phase mutation self-tests (`scripts/check_tla_trace.py`) asserting both the **exact violated safety invariant** (`NoLeakedHostResourceWhenQuiescent`, `NoCrossRepoResourceCollision`, `ForeignDomainNeverReclaimedOrCounted`) and the **exact failing `traceIdx`**.

### 2.3 `MetaFSGitSubstrate.tla` (Git `files` Ref Backend & Loose Object Fanout)

| Invariant / Mechanism | Production Implementation | Test & RV Coverage |
| --- | --- | --- |
| `NoFalseCasOnOwnedRef`, `RmLeavesZeroRefs`, `EffectiveRefMatchesLogical`, `SnapUpdatesHead` | `src/git/refs.zig` (seqlock `packed-refs` scan, `deleteNodeRefsAtomic` post-verify), `src/git/runner.zig` (`updateRefCas` ref-dir/`.lock` retry) | `src/git/tests.zig`, `bench/test_track3_ref_stress.py` |
| `NoTransientObjWriteFailure`, `ObjWrittenDisjointFromFailure` | `src/git/runner.zig` (loose object fanout `ENOENT`/APFS `EINVAL` retry under `git gc`) | `src/git/tests.zig`, `bench/test_track3_ref_stress.py` |
