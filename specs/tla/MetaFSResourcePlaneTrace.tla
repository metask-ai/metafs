--------------------- MODULE MetaFSResourcePlaneTrace ---------------------
(*
 * Layer 3 CCF-style Delta Trace Validator for `MetaFSResourcePlane.tla`.
 * Replays ground-truth post-commit SQLite snapshots (`Trace` in
 * `MetaFSResourcePlaneTraceData.tla`) strictly through `MetaFSResourcePlane`'s
 * next-state relation while checking all 11 safety invariants on every step.
 *
 * `Trace_RawFaultInject` is enabled ONLY when `e.raw_inject = TRUE` (never emitted
 * in normal trace replay; used exclusively by `--self-test-mutations` so Red-Phase
 * mutations assert the exact violated safety invariant AND exact `traceIdx`).
 *)
EXTENDS MetaFSResourcePlane, Sequences, MetaFSResourcePlaneTraceData

VARIABLE traceIdx

traceVars == <<vars, traceIdx>>

TraceInit ==
    /\ Init
    /\ traceIdx = 0

MatchRepoPostState(e) ==
    LET tok == TokenOf(e.repo) IN
    /\ wsState'[e.repo] = e.ws_state
    /\ opState'[e.repo] = e.op_state
    /\ (e.proj_owner = "none" => projAlloc'[e.repo]["ip1"] = "none")
    /\ (e.proj_owner # "none" => projAlloc'[e.repo]["ip1"] = tok)
    /\ (e.host_alloc_count = 0 => \A i \in HostItems : tok \notin hostAlloc'[i])
    /\ (e.host_alloc_count > 0 => \E i \in HostItems : tok \in hostAlloc'[i])
    /\ (e.host_item # "none" => Cardinality(hostAlloc'[e.host_item]) = e.host_item_owners)
    /\ leases'[tok].jobs = e.lease_jobs
    /\ leases'[tok].lockHeld = e.lock_held

MatchLeasePostState(e) ==
    LET tok == TokenOf(e.repo) IN
    /\ leases'[tok].jobs = e.lease_jobs
    /\ leases'[tok].lockHeld = e.lock_held
    /\ (e.lease_jobs > 0 => leases'[tok].domain = e.domain)

StepGuard(ev_name) ==
    /\ traceIdx < Len(Trace)
    /\ ~Trace[traceIdx + 1].raw_inject
    /\ Trace[traceIdx + 1].event = ev_name
    /\ traceIdx' = traceIdx + 1

Trace_CreateStep1_Begin   == StepGuard("CreateStep1_Begin")   /\ LET e == Trace[traceIdx + 1] IN CreateStep1_Begin(e.repo) /\ MatchRepoPostState(e)
Trace_CreateStep2_ClaimHost == StepGuard("CreateStep2_ClaimHost") /\ LET e == Trace[traceIdx + 1] IN CreateStep2_ClaimHost(e.repo, e.item) /\ MatchRepoPostState(e)
Trace_CreateStep3_Ready   == StepGuard("CreateStep3_Ready")   /\ LET e == Trace[traceIdx + 1] IN CreateStep3_Ready(e.repo) /\ MatchRepoPostState(e)
Trace_ExecAcquireLease    == StepGuard("ExecAcquireLease")    /\ LET e == Trace[traceIdx + 1] IN ExecAcquireLease(e.repo) /\ MatchLeasePostState(e)
Trace_ExecReleaseLease    == StepGuard("ExecReleaseLease")    /\ LET e == Trace[traceIdx + 1] IN ExecReleaseLease(e.repo) /\ MatchLeasePostState(e)
Trace_RmStep1_Begin       == StepGuard("RmStep1_Begin")       /\ LET e == Trace[traceIdx + 1] IN RmStep1_Begin(e.repo) /\ MatchRepoPostState(e)
Trace_RmStep2_ReleaseHost == StepGuard("RmStep2_ReleaseHost") /\ LET e == Trace[traceIdx + 1] IN RmStep2_ReleaseHost(e.repo) /\ MatchRepoPostState(e)
Trace_RmStep3_Commit      == StepGuard("RmStep3_Commit")      /\ LET e == Trace[traceIdx + 1] IN RmStep3_Commit(e.repo) /\ MatchRepoPostState(e)
Trace_CrashPendingCreate  == StepGuard("CrashPendingCreate")  /\ LET e == Trace[traceIdx + 1] IN CrashPendingCreate(e.repo) /\ MatchRepoPostState(e)
Trace_CrashPendingRm      == StepGuard("CrashPendingRm")      /\ LET e == Trace[traceIdx + 1] IN CrashPendingRm(e.repo) /\ MatchRepoPostState(e)
Trace_DoctorRepairCreate  == StepGuard("DoctorRepairCreate")  /\ LET e == Trace[traceIdx + 1] IN DoctorRepairCreate(e.repo) /\ MatchRepoPostState(e)
Trace_DoctorRepairRm      == StepGuard("DoctorRepairRm")      /\ LET e == Trace[traceIdx + 1] IN DoctorRepairRm(e.repo) /\ MatchRepoPostState(e)

Trace_RawFaultInject ==
    /\ traceIdx < Len(Trace)
    /\ Trace[traceIdx + 1].raw_inject
    /\ LET e   == Trace[traceIdx + 1]
           tok == TokenOf(e.repo)
           hCleared == ReleaseHostToken(tok)
       IN
       /\ wsState' = [wsState EXCEPT ![e.repo] = e.ws_state]
       /\ opState' = [opState EXCEPT ![e.repo] = e.op_state]
       /\ projAlloc' = [projAlloc EXCEPT ![e.repo]["ip1"] = e.proj_owner]
       /\ hostAlloc' = IF e.host_alloc_count > 0 /\ e.host_item # "none"
                       THEN [hCleared EXCEPT ![e.host_item] = @ \cup {tok}]
                       ELSE hCleared
       /\ leases' = [leases EXCEPT
              ![tok] = IF e.lease_jobs > 0
                       THEN [active |-> TRUE, domain |-> e.domain, mode |-> "pooled",
                             jobs |-> e.lease_jobs, effJobs |-> e.lease_jobs, lockHeld |-> e.lock_held,
                             wrapperAlive |-> TRUE, pgidBound |-> FALSE,
                             childAlive |-> FALSE, procProbe |-> "dead"]
                       ELSE EmptyLease(tok),
              !["tf"] = IF e.foreign_active
                        THEN [active |-> TRUE, domain |-> "d2", mode |-> "pooled",
                              jobs |-> MaxJobs, effJobs |-> MaxJobs, lockHeld |-> FALSE,
                              wrapperAlive |-> FALSE, pgidBound |-> FALSE,
                              childAlive |-> FALSE, procProbe |-> "dead"]
                        ELSE EmptyLease("tf")]
       /\ foreignHeld' = e.foreign_held
       /\ traceIdx' = traceIdx + 1
       /\ UNCHANGED <<warmStaging, orphanedStaging, gcPc, gcSawActiveLease, auxVars>>

TraceDone ==
    /\ traceIdx = Len(Trace)
    /\ UNCHANGED traceVars

TraceNext ==
    \/ Trace_CreateStep1_Begin
    \/ Trace_CreateStep2_ClaimHost
    \/ Trace_CreateStep3_Ready
    \/ Trace_ExecAcquireLease
    \/ Trace_ExecReleaseLease
    \/ Trace_RmStep1_Begin
    \/ Trace_RmStep2_ReleaseHost
    \/ Trace_RmStep3_Commit
    \/ Trace_CrashPendingCreate
    \/ Trace_CrashPendingRm
    \/ Trace_DoctorRepairCreate
    \/ Trace_DoctorRepairRm
    \/ Trace_RawFaultInject
    \/ TraceDone

TraceSpec == TraceInit /\ [][TraceNext]_traceVars

=============================================================================
