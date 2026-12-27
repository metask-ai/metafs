------------------------- MODULE MetaFSBuildSlots -------------------------
(*
 * Formal TLA+ specification of MetaFS's build slot lease pool, lock hierarchy,
 * two-pipe PGID launch barrier, dual-liveness (holder_pid OR holder_pgid),
 * Linux /proc tri-state indeterminate fail-closed probe, rm/rollback exclusion,
 * warm-cache staging (.tmp / .old) vs concurrent gc --purge-warm-cache,
 * unified process/op/lease liveness (ProcAlive), doctor --revoke-lease for
 * indeterminate leases, and orthogonal clone_nodes.slot lifecycle.
 *
 * Mirrors:
 *   src/store/liveness.zig   (isProcessAlive, classifyLeaseLiveness, isOpHolderAlive)
 *   src/store/slots.zig      (BuildSlotsLock, acquireBuildSlot, isLeaseRecordAlive, reclaimDeadBuildSlots, revokeBuildSlotLocked)
 *   src/store/lock.zig       (op_journal.pid_start_time_ms, inspectRecoverableOpForNode, hasRecoverableOpForNode)
 *   src/cli/exec_env.zig     (cmdExec, cmdWarm, spawnWithLaunchBarrier)
 *   src/cli/commands.zig     (cmdRm, cmdRollback, purgeWarmCaches)
 *   src/cli/doctor.zig       (doctor --repair, doctor --revoke-lease --ack-unsafe)
 *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    BuildWorkers,   \* e.g. {"b1", "b2"}
    GlobalMaxJobs   \* e.g. 2

EmptyLease == [
    active |-> FALSE,
    mode |-> "pooled",
    jobs |-> 0,
    wrapperAlive |-> FALSE,
    wrapperStartOk |-> FALSE,
    pgidBound |-> FALSE,
    childAlive |-> FALSE,
    childStartOk |-> FALSE,
    procProbe |-> "dead"
]

EmptyOp == [
    status |-> "none",
    pidAlive |-> FALSE,
    pidStartOk |-> FALSE
]

BuildPcs == {
    "idle",
    "exec_nlock", "exec_slock", "exec_tx", "exec_barrier_spawned", "exec_running", "exec_child_done",
    "warm_nlock", "warm_slock", "warm_tx", "warm_tmp_created", "warm_cargo_running", "warm_promoting"
}

MutPcs == {"idle", "nlock", "slock", "tx", "mutating"}
GcPcs == {"idle", "slock", "tx", "purging"}

VARIABLES
    nodeState,
    nodeLock,
    slotsLock,
    dbTx,
    leases,
    bPc,
    mutPc,
    gcPc,
    gcSawActiveLease,
    warmStaging,
    orphanedStaging,
    nodeOp,
    nodeSlotAllocated

vars == <<
    nodeState, nodeLock, slotsLock, dbTx, leases, bPc,
    mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging,
    nodeOp, nodeSlotAllocated
>>

Symmetry == Permutations(BuildWorkers)

-----------------------------------------------------------------------------
(* Unified process/op/lease liveness helpers matching src/store/liveness.zig *)

ProcAlive(alive, startOk) == alive /\ startOk

WrapperAlive(l) == ProcAlive(l.wrapperAlive, l.wrapperStartOk)

ChildAlive(l) ==
    l.pgidBound /\ (ProcAlive(l.childAlive, l.childStartOk) \/ l.procProbe = "indeterminate")

OpHolderAlive(op) ==
    op.status = "pending" /\ ProcAlive(op.pidAlive, op.pidStartOk)

IsLeaseAlive(l) == l.active /\ (WrapperAlive(l) \/ ChildAlive(l))

AnyLiveLease == \E w \in BuildWorkers : IsLeaseAlive(leases[w])

ReclaimDead(ls) ==
    [w \in BuildWorkers |->
        IF ls[w].active /\ ~IsLeaseAlive(ls[w])
        THEN EmptyLease
        ELSE ls[w]]

SumPooledJobs(ls) ==
    LET Add[S \in SUBSET BuildWorkers] ==
        IF S = {} THEN 0
        ELSE LET x == CHOOSE y \in S : TRUE IN
             (IF ls[x].active /\ ls[x].mode = "pooled" THEN ls[x].jobs ELSE 0)
             + Add[S \ {x}]
    IN Add[BuildWorkers]

-----------------------------------------------------------------------------
(* Initial State *)

Init ==
    /\ nodeState = "ready"
    /\ nodeLock = "none"
    /\ slotsLock = "none"
    /\ dbTx = "none"
    /\ leases = [w \in BuildWorkers |-> EmptyLease]
    /\ bPc = [w \in BuildWorkers |-> "idle"]
    /\ mutPc = "idle"
    /\ gcPc = "idle"
    /\ gcSawActiveLease = FALSE
    /\ warmStaging = [w \in BuildWorkers |-> "none"]
    /\ orphanedStaging = FALSE
    /\ nodeOp = EmptyOp
    /\ nodeSlotAllocated = TRUE

-----------------------------------------------------------------------------
(* EXEC (pooled & unpooled --no-slot) *)

ExecStartAcquireNodeLock(w) ==
    /\ bPc[w] = "idle"
    /\ ~leases[w].active
    /\ nodeLock = "none"
    /\ nodeLock' = w
    /\ bPc' = [bPc EXCEPT ![w] = "exec_nlock"]
    /\ UNCHANGED <<nodeState, slotsLock, dbTx, leases, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

ExecAcquireSlotsLock(w) ==
    /\ bPc[w] = "exec_nlock"
    /\ slotsLock = "none"
    /\ slotsLock' = w
    /\ bPc' = [bPc EXCEPT ![w] = "exec_slock"]
    /\ UNCHANGED <<nodeState, nodeLock, dbTx, leases, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

ExecBeginTxAndAcquire(w, mode) ==
    /\ bPc[w] = "exec_slock"
    /\ dbTx = "none"
    /\ mode \in {"pooled", "unpooled"}
    /\ LET reclaimed == ReclaimDead(leases)
           used == SumPooledJobs(reclaimed)
           canFit == (mode = "unpooled") \/ (used < GlobalMaxJobs)
       IN
       IF nodeState = "ready" /\ nodeOp.status = "none" /\ canFit
       THEN
           /\ leases' = [reclaimed EXCEPT ![w] = [
                  active |-> TRUE, mode |-> mode, jobs |-> 1,
                  wrapperAlive |-> TRUE, wrapperStartOk |-> TRUE,
                  pgidBound |-> FALSE, childAlive |-> FALSE,
                  childStartOk |-> FALSE, procProbe |-> "dead"]]
           /\ bPc' = [bPc EXCEPT ![w] = "exec_barrier_spawned"]
       ELSE
           /\ leases' = reclaimed
           /\ bPc' = [bPc EXCEPT ![w] = "idle"]
    /\ nodeLock' = "none"
    /\ slotsLock' = "none"
    /\ dbTx' = "none"
    /\ UNCHANGED <<nodeState, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

ExecSpawnAndBindPgid(w) ==
    /\ bPc[w] = "exec_barrier_spawned"
    /\ slotsLock = "none"
    /\ dbTx = "none"
    /\ leases' = [leases EXCEPT ![w].pgidBound = TRUE,
                                ![w].childAlive = TRUE,
                                ![w].childStartOk = TRUE,
                                ![w].procProbe = "live"]
    /\ bPc' = [bPc EXCEPT ![w] = "exec_running"]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

ExecAbortBeforeBind(w) ==
    /\ bPc[w] = "exec_barrier_spawned"
    /\ leases' = [leases EXCEPT ![w].wrapperAlive = FALSE]
    /\ bPc' = [bPc EXCEPT ![w] = "idle"]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

ExecChildExit(w) ==
    /\ bPc[w] = "exec_running"
    /\ leases[w].childAlive
    /\ leases' = [leases EXCEPT ![w].childAlive = FALSE, ![w].procProbe = "dead"]
    /\ bPc' = [bPc EXCEPT ![w] = "exec_child_done"]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

ExecWrapperRelease(w) ==
    /\ bPc[w] = "exec_child_done"
    /\ slotsLock = "none"
    /\ dbTx = "none"
    /\ leases' = IF ChildAlive(leases[w])
                 THEN [leases EXCEPT ![w].wrapperAlive = FALSE]
                 ELSE [leases EXCEPT ![w] = EmptyLease]
    /\ bPc' = [bPc EXCEPT ![w] = "idle"]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

ExecWrapperSigkill(w) ==
    /\ bPc[w] = "exec_running"
    /\ leases[w].pgidBound
    /\ leases[w].childAlive
    /\ leases' = [leases EXCEPT ![w].wrapperAlive = FALSE]
    /\ bPc' = [bPc EXCEPT ![w] = "idle"]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

ExecOrphanChildExit(w) ==
    /\ leases[w].active
    /\ ~leases[w].wrapperAlive
    /\ leases[w].pgidBound
    /\ leases[w].childAlive
    /\ leases' = [leases EXCEPT ![w].childAlive = FALSE, ![w].procProbe = "dead"]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, bPc, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

-----------------------------------------------------------------------------
(* WARM: slot acquired BEFORE .tmp-*, wrapper stays alive through promotion *)

WarmStartAcquireNodeLock(w) ==
    /\ bPc[w] = "idle"
    /\ ~leases[w].active
    /\ nodeLock = "none"
    /\ nodeLock' = w
    /\ bPc' = [bPc EXCEPT ![w] = "warm_nlock"]
    /\ UNCHANGED <<nodeState, slotsLock, dbTx, leases, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

WarmAcquireSlotsLock(w) ==
    /\ bPc[w] = "warm_nlock"
    /\ slotsLock = "none"
    /\ slotsLock' = w
    /\ bPc' = [bPc EXCEPT ![w] = "warm_slock"]
    /\ UNCHANGED <<nodeState, nodeLock, dbTx, leases, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

WarmBeginTxAndAcquire(w) ==
    /\ bPc[w] = "warm_slock"
    /\ dbTx = "none"
    /\ LET reclaimed == ReclaimDead(leases)
           used == SumPooledJobs(reclaimed)
       IN
       IF nodeState = "ready" /\ nodeOp.status = "none" /\ used < GlobalMaxJobs
       THEN
           /\ leases' = [reclaimed EXCEPT ![w] = [
                  active |-> TRUE, mode |-> "pooled", jobs |-> 1,
                  wrapperAlive |-> TRUE, wrapperStartOk |-> TRUE,
                  pgidBound |-> FALSE, childAlive |-> FALSE,
                  childStartOk |-> FALSE, procProbe |-> "dead"]]
           /\ bPc' = [bPc EXCEPT ![w] = "warm_tmp_created"]
       ELSE
           /\ leases' = reclaimed
           /\ bPc' = [bPc EXCEPT ![w] = "idle"]
    /\ nodeLock' = "none"
    /\ slotsLock' = "none"
    /\ dbTx' = "none"
    /\ UNCHANGED <<nodeState, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

WarmCreateTmp(w) ==
    /\ bPc[w] = "warm_tmp_created"
    /\ leases[w].active
    /\ warmStaging' = [warmStaging EXCEPT ![w] = "tmp"]
    /\ bPc' = [bPc EXCEPT ![w] = "warm_cargo_running"]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, leases, mutPc, gcPc, gcSawActiveLease, orphanedStaging, nodeOp, nodeSlotAllocated>>

WarmSpawnCargoBindPgid(w) ==
    /\ bPc[w] = "warm_cargo_running"
    /\ ~leases[w].pgidBound
    /\ slotsLock = "none"
    /\ dbTx = "none"
    /\ leases' = [leases EXCEPT ![w].pgidBound = TRUE,
                                ![w].childAlive = TRUE,
                                ![w].childStartOk = TRUE,
                                ![w].procProbe = "live"]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, bPc, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

WarmCargoExit(w) ==
    /\ bPc[w] = "warm_cargo_running"
    /\ leases[w].pgidBound
    /\ leases[w].childAlive
    /\ leases' = [leases EXCEPT ![w].childAlive = FALSE, ![w].procProbe = "dead"]
    /\ warmStaging' = [warmStaging EXCEPT ![w] = "old"]
    /\ bPc' = [bPc EXCEPT ![w] = "warm_promoting"]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, mutPc, gcPc, gcSawActiveLease, orphanedStaging, nodeOp, nodeSlotAllocated>>

WarmReleaseSlot(w) ==
    /\ bPc[w] = "warm_promoting"
    /\ slotsLock = "none"
    /\ dbTx = "none"
    /\ warmStaging' = [warmStaging EXCEPT ![w] = "none"]
    /\ leases' = [leases EXCEPT ![w] = EmptyLease]
    /\ bPc' = [bPc EXCEPT ![w] = "idle"]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, mutPc, gcPc, gcSawActiveLease, orphanedStaging, nodeOp, nodeSlotAllocated>>

WarmCrash(w) ==
    /\ bPc[w] \in {"warm_tmp_created", "warm_cargo_running", "warm_promoting"}
    /\ leases' = [leases EXCEPT ![w].wrapperAlive = FALSE,
                                ![w].childAlive = FALSE,
                                ![w].procProbe = "dead"]
    /\ warmStaging' = [warmStaging EXCEPT ![w] = "none"]
    /\ orphanedStaging' = IF warmStaging[w] # "none" THEN TRUE ELSE orphanedStaging
    /\ bPc' = [bPc EXCEPT ![w] = "idle"]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, mutPc, gcPc, gcSawActiveLease, nodeOp, nodeSlotAllocated>>

-----------------------------------------------------------------------------
(* MUTATOR (rm / rollback): NodeLock -> BuildSlotsLock -> BEGIN IMMEDIATE *)

MutStartNodeLock ==
    /\ mutPc = "idle"
    /\ nodeState = "ready"
    /\ nodeLock = "none"
    /\ nodeLock' = "mut"
    /\ mutPc' = "nlock"
    /\ UNCHANGED <<nodeState, slotsLock, dbTx, leases, bPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

MutAcquireSlotsLock ==
    /\ mutPc = "nlock"
    /\ slotsLock = "none"
    /\ slotsLock' = "mut"
    /\ mutPc' = "slock"
    /\ UNCHANGED <<nodeState, nodeLock, dbTx, leases, bPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

MutBeginTxCheckLeases ==
    /\ mutPc = "slock"
    /\ dbTx = "none"
    /\ LET reclaimed == ReclaimDead(leases) IN
       /\ leases' = reclaimed
       /\ IF nodeState = "ready" /\ nodeOp.status = "none" /\ ~(\E w \in BuildWorkers : IsLeaseAlive(reclaimed[w]))
          THEN
              /\ nodeState' = "pruning"
              /\ mutPc' = "mutating"
              /\ slotsLock' = "none"
              /\ dbTx' = "none"
              /\ UNCHANGED nodeLock
          ELSE
              /\ nodeState' = nodeState
              /\ mutPc' = "idle"
              /\ nodeLock' = "none"
              /\ slotsLock' = "none"
              /\ dbTx' = "none"
    /\ UNCHANGED <<bPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

\* clone_nodes.slot is strictly orthogonal to build_slot_leases and
\* NoMutDuringLiveBuild: it is released only when the node transitions to
\* "pruned" and re-allocated when a fresh node is created (ResetPrunedNode).
MutFinish(target) ==
    /\ mutPc = "mutating"
    /\ target \in {"ready", "pruned"}
    /\ nodeState' = target
    /\ nodeSlotAllocated' = IF target = "pruned" THEN FALSE ELSE nodeSlotAllocated
    /\ mutPc' = "idle"
    /\ nodeLock' = "none"
    /\ UNCHANGED <<slotsLock, dbTx, leases, bPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp>>

-----------------------------------------------------------------------------
(* OP JOURNAL (unified liveness with pid_start_time_ms & doctor reclaim) *)

OpStart ==
    /\ nodeOp.status = "none"
    /\ nodeState = "ready"
    /\ mutPc = "idle"
    /\ nodeOp' = [status |-> "pending", pidAlive |-> TRUE, pidStartOk |-> TRUE]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, leases, bPc, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeSlotAllocated>>

OpComplete ==
    /\ nodeOp.status = "pending"
    /\ OpHolderAlive(nodeOp)
    /\ nodeOp' = EmptyOp
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, leases, bPc, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeSlotAllocated>>

OpCrash ==
    /\ nodeOp.status = "pending"
    /\ nodeOp.pidAlive
    /\ nodeOp.pidStartOk
    /\ nodeOp' = [nodeOp EXCEPT !.pidAlive = FALSE]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, leases, bPc, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeSlotAllocated>>

OpPidReuse ==
    /\ nodeOp.status = "pending"
    /\ ~nodeOp.pidAlive
    /\ nodeOp.pidStartOk
    /\ nodeOp' = [nodeOp EXCEPT !.pidAlive = TRUE, !.pidStartOk = FALSE]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, leases, bPc, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeSlotAllocated>>

DoctorReclaimDeadOp ==
    /\ nodeOp.status = "pending"
    /\ ~OpHolderAlive(nodeOp)
    /\ nodeOp' = EmptyOp
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, leases, bPc, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeSlotAllocated>>

-----------------------------------------------------------------------------
(* GC --purge-warm-cache: BuildSlotsLock -> Tx (check) -> purge outside Tx *)

GcPurgeWarmStartSlotsLock ==
    /\ gcPc = "idle"
    /\ slotsLock = "none"
    /\ slotsLock' = "gc"
    /\ gcPc' = "slock"
    /\ UNCHANGED <<nodeState, nodeLock, dbTx, leases, bPc, mutPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

GcPurgeWarmCheckLeases ==
    /\ gcPc = "slock"
    /\ dbTx = "none"
    /\ LET reclaimed == ReclaimDead(leases) IN
       /\ leases' = reclaimed
       /\ gcSawActiveLease' = \E w \in BuildWorkers : reclaimed[w].active
       /\ gcPc' = "purging"
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, bPc, mutPc, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

GcPurgeWarmExecute ==
    /\ gcPc = "purging"
    /\ orphanedStaging' = IF gcSawActiveLease THEN orphanedStaging ELSE FALSE
    /\ gcSawActiveLease' = FALSE
    /\ gcPc' = "idle"
    /\ slotsLock' = "none"
    /\ UNCHANGED <<nodeState, nodeLock, dbTx, leases, bPc, mutPc, warmStaging, nodeOp, nodeSlotAllocated>>

-----------------------------------------------------------------------------
(* Reclaim, doctor --revoke-lease, PID-reuse, Linux /proc tri-state, reset *)

ReclaimDeadLeasesAction ==
    /\ slotsLock = "none"
    /\ dbTx = "none"
    /\ \E w \in BuildWorkers : leases[w].active /\ ~IsLeaseAlive(leases[w])
    /\ leases' = ReclaimDead(leases)
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, bPc, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

(*
 * Models `metafs doctor --revoke-lease <slot_id> --ack-unsafe` on an
 * indeterminate lease whose wrapper and child are no longer live.
 * NOTE: Invoking `--revoke-lease --ack-unsafe` on a *truly live* build
 * (WrapperAlive or childAlive=TRUE) intentionally breaks NoMutDuringLiveBuild
 * by explicit operator choice and is therefore outside this safety invariant.
 *)
DoctorRevokeIndeterminateLease(w) ==
    /\ slotsLock = "none"
    /\ dbTx = "none"
    /\ leases[w].active
    /\ ~WrapperAlive(leases[w])
    /\ ~leases[w].childAlive
    /\ leases[w].procProbe = "indeterminate"
    /\ leases' = [leases EXCEPT ![w] = EmptyLease]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, bPc, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

PidReuseFlipsStartMatch(w) ==
    /\ leases[w].active
    /\ ( (~leases[w].wrapperAlive /\ leases[w].wrapperStartOk)
         \/ (leases[w].pgidBound /\ ~leases[w].childAlive /\ leases[w].childStartOk) )
    /\ leases' = [leases EXCEPT ![w].wrapperStartOk = IF ~leases[w].wrapperAlive THEN FALSE ELSE leases[w].wrapperStartOk,
                                ![w].childStartOk = IF leases[w].pgidBound /\ ~leases[w].childAlive THEN FALSE ELSE leases[w].childStartOk]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, bPc, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

ProcProbeFluctuate(w, st) ==
    /\ leases[w].active
    /\ leases[w].pgidBound
    /\ st \in {"dead", "indeterminate"}
    /\ ~leases[w].childAlive
    /\ leases[w].procProbe # st
    /\ leases' = [leases EXCEPT ![w].procProbe = st]
    /\ UNCHANGED <<nodeState, nodeLock, slotsLock, dbTx, bPc, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp, nodeSlotAllocated>>

ResetPrunedNode ==
    /\ nodeState = "pruned"
    /\ mutPc = "idle"
    /\ gcPc = "idle"
    /\ nodeLock = "none"
    /\ slotsLock = "none"
    /\ dbTx = "none"
    /\ \A w \in BuildWorkers : bPc[w] = "idle" /\ ~leases[w].active
    /\ nodeState' = "ready"
    /\ nodeSlotAllocated' = TRUE
    /\ UNCHANGED <<nodeLock, slotsLock, dbTx, leases, bPc, mutPc, gcPc, gcSawActiveLease, warmStaging, orphanedStaging, nodeOp>>

-----------------------------------------------------------------------------
(* Next-state relation *)

Next ==
    \/ \E w \in BuildWorkers : ExecStartAcquireNodeLock(w)
    \/ \E w \in BuildWorkers : ExecAcquireSlotsLock(w)
    \/ \E w \in BuildWorkers, m \in {"pooled", "unpooled"} : ExecBeginTxAndAcquire(w, m)
    \/ \E w \in BuildWorkers : ExecSpawnAndBindPgid(w)
    \/ \E w \in BuildWorkers : ExecAbortBeforeBind(w)
    \/ \E w \in BuildWorkers : ExecChildExit(w)
    \/ \E w \in BuildWorkers : ExecWrapperRelease(w)
    \/ \E w \in BuildWorkers : ExecWrapperSigkill(w)
    \/ \E w \in BuildWorkers : ExecOrphanChildExit(w)
    \/ \E w \in BuildWorkers : WarmStartAcquireNodeLock(w)
    \/ \E w \in BuildWorkers : WarmAcquireSlotsLock(w)
    \/ \E w \in BuildWorkers : WarmBeginTxAndAcquire(w)
    \/ \E w \in BuildWorkers : WarmCreateTmp(w)
    \/ \E w \in BuildWorkers : WarmSpawnCargoBindPgid(w)
    \/ \E w \in BuildWorkers : WarmCargoExit(w)
    \/ \E w \in BuildWorkers : WarmReleaseSlot(w)
    \/ \E w \in BuildWorkers : WarmCrash(w)
    \/ MutStartNodeLock
    \/ MutAcquireSlotsLock
    \/ MutBeginTxCheckLeases
    \/ \E t \in {"ready", "pruned"} : MutFinish(t)
    \/ OpStart
    \/ OpComplete
    \/ OpCrash
    \/ OpPidReuse
    \/ DoctorReclaimDeadOp
    \/ GcPurgeWarmStartSlotsLock
    \/ GcPurgeWarmCheckLeases
    \/ GcPurgeWarmExecute
    \/ ReclaimDeadLeasesAction
    \/ \E w \in BuildWorkers : DoctorRevokeIndeterminateLease(w)
    \/ \E w \in BuildWorkers : PidReuseFlipsStartMatch(w)
    \/ \E w \in BuildWorkers, st \in {"dead", "indeterminate"} : ProcProbeFluctuate(w, st)
    \/ ResetPrunedNode

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety Invariants *)

TypeOK ==
    /\ nodeState \in {"ready", "pruning", "pruned"}
    /\ nodeLock \in BuildWorkers \cup {"none", "mut"}
    /\ slotsLock \in BuildWorkers \cup {"none", "mut", "gc"}
    /\ dbTx \in BuildWorkers \cup {"none", "mut", "gc"}
    /\ leases \in [BuildWorkers -> [
           active : BOOLEAN,
           mode : {"pooled", "unpooled"},
           jobs : 0..GlobalMaxJobs,
           wrapperAlive : BOOLEAN,
           wrapperStartOk : BOOLEAN,
           pgidBound : BOOLEAN,
           childAlive : BOOLEAN,
           childStartOk : BOOLEAN,
           procProbe : {"live", "dead", "indeterminate"}]]
    /\ bPc \in [BuildWorkers -> BuildPcs]
    /\ mutPc \in MutPcs
    /\ gcPc \in GcPcs
    /\ gcSawActiveLease \in BOOLEAN
    /\ warmStaging \in [BuildWorkers -> {"none", "tmp", "old"}]
    /\ orphanedStaging \in BOOLEAN
    /\ nodeOp \in [status : {"none", "pending"}, pidAlive : BOOLEAN, pidStartOk : BOOLEAN]
    /\ nodeSlotAllocated \in BOOLEAN

LockHierarchyInvariant ==
    dbTx # "none" => slotsLock = dbTx

PooledBudgetNeverExceeded ==
    SumPooledJobs(leases) <= GlobalMaxJobs

NoMutDuringLiveBuild ==
    mutPc = "mutating" => \A w \in BuildWorkers : ~IsLeaseAlive(leases[w])

GcNeverDeletesLiveWarmStaging ==
    (gcPc = "purging" /\ ~gcSawActiveLease)
        => \A w \in BuildWorkers : warmStaging[w] = "none"

DeadLeaseReclaimable ==
    \A w \in BuildWorkers :
        (leases[w].active
         /\ (~leases[w].wrapperAlive \/ ~leases[w].wrapperStartOk)
         /\ (~leases[w].pgidBound \/ ((~leases[w].childAlive \/ ~leases[w].childStartOk) /\ leases[w].procProbe # "indeterminate")))
            => ~IsLeaseAlive(leases[w])

PidReusedOpReclaimable ==
    (nodeOp.status = "pending" /\ nodeOp.pidAlive /\ ~nodeOp.pidStartOk)
        => ~OpHolderAlive(nodeOp)

SlotTracksNonPrunedNode ==
    nodeSlotAllocated <=> (nodeState # "pruned")

=============================================================================
