---------------------- MODULE MetaFSResourceLedgerTrace ----------------------
(*
 * Layer 3 CCF-style Delta Trace Validator for `MetaFSResourceLedger.tla`.
 * Consumes a normalized ground-truth persisted-state sequence `Trace` generated
 * by `scripts/check_tla_trace.py` (in `MetaFSResourceLedgerTraceData.tla`) and
 * forces TLC to replay every event strictly through `MetaFSResourceLedger`'s
 * next-state relation while checking all 7 safety invariants on every step.
 *
 * Each event is exposed as a top-level `Trace_<Action>` disjunct so TLC's
 * native `-coverage 1` report counts exact real-trace hits per action.
 * Any illegal transition, skipped step, cross-repo host collision, or leaked
 * persisted allocation causes immediate TLC failure/deadlock at `traceIdx`.
 *)
EXTENDS MetaFSResourceLedger, Sequences, MetaFSResourceLedgerTraceData

VARIABLE traceIdx

traceVars == <<vars, traceIdx>>

TraceInit ==
    /\ Init
    /\ traceIdx = 0

MatchRepoPostState(e) ==
    /\ wsState'[e.repo] = e.ws_state
    /\ opState'[e.repo] = e.op_state
    /\ (e.proj_owner = "none" => projAlloc'[e.repo]["ip1"] = "none")
    /\ (e.proj_owner # "none" => projAlloc'[e.repo]["ip1"] = TokenOf(e.repo))
    /\ (e.host_alloc_count = 0 => \A i \in HostItems : TokenOf(e.repo) \notin hostAlloc'[i])
    /\ (e.host_alloc_count > 0 => \E i \in HostItems : TokenOf(e.repo) \in hostAlloc'[i])
    /\ (e.host_item # "none" => Cardinality(hostAlloc'[e.host_item]) = e.host_item_owners)
    /\ hostBuildLease'[TokenOf(e.repo)] = e.lease_jobs

MatchLeasePostState(e) ==
    hostBuildLease'[TokenOf(e.repo)] = e.lease_jobs

StepGuard(ev_name) ==
    /\ traceIdx < Len(Trace)
    /\ Trace[traceIdx + 1].event = ev_name
    /\ traceIdx' = traceIdx + 1

Trace_CreateStep1_Begin ==
    StepGuard("CreateStep1_Begin") /\ LET e == Trace[traceIdx + 1] IN CreateStep1_Begin(e.repo) /\ MatchRepoPostState(e)
Trace_CreateStep2_ClaimHost ==
    StepGuard("CreateStep2_ClaimHost") /\ LET e == Trace[traceIdx + 1] IN CreateStep2_ClaimHost(e.repo, e.item) /\ MatchRepoPostState(e)
Trace_CreateStep3_Ready ==
    StepGuard("CreateStep3_Ready") /\ LET e == Trace[traceIdx + 1] IN CreateStep3_Ready(e.repo) /\ MatchRepoPostState(e)
Trace_ExecAcquireLease ==
    StepGuard("ExecAcquireLease") /\ LET e == Trace[traceIdx + 1] IN ExecAcquireLease(e.repo) /\ MatchLeasePostState(e)
Trace_ExecReleaseLease ==
    StepGuard("ExecReleaseLease") /\ LET e == Trace[traceIdx + 1] IN ExecReleaseLease(e.repo) /\ MatchLeasePostState(e)
Trace_RmStep1_Begin ==
    StepGuard("RmStep1_Begin") /\ LET e == Trace[traceIdx + 1] IN RmStep1_Begin(e.repo) /\ MatchRepoPostState(e)
Trace_RmStep2_ReleaseHost ==
    StepGuard("RmStep2_ReleaseHost") /\ LET e == Trace[traceIdx + 1] IN RmStep2_ReleaseHost(e.repo) /\ MatchRepoPostState(e)
Trace_RmStep3_Commit ==
    StepGuard("RmStep3_Commit") /\ LET e == Trace[traceIdx + 1] IN RmStep3_Commit(e.repo) /\ MatchRepoPostState(e)
Trace_CrashPendingCreate ==
    StepGuard("CrashPendingCreate") /\ LET e == Trace[traceIdx + 1] IN CrashPendingCreate(e.repo) /\ MatchRepoPostState(e)
Trace_CrashPendingRm ==
    StepGuard("CrashPendingRm") /\ LET e == Trace[traceIdx + 1] IN CrashPendingRm(e.repo) /\ MatchRepoPostState(e)
Trace_DoctorRepairCreate ==
    StepGuard("DoctorRepairCreate") /\ LET e == Trace[traceIdx + 1] IN DoctorRepairCreate(e.repo) /\ MatchRepoPostState(e)
Trace_DoctorRepairRm ==
    StepGuard("DoctorRepairRm") /\ LET e == Trace[traceIdx + 1] IN DoctorRepairRm(e.repo) /\ MatchRepoPostState(e)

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
    \/ TraceDone

TraceSpec == TraceInit /\ [][TraceNext]_traceVars

=============================================================================
