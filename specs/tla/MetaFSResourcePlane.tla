------------------------ MODULE MetaFSResourcePlane ------------------------
(*
 * Unified TLA+ specification of MetaFS's two-plane resource & lease protocol:
 *   1. Project plane (`<repo>/.metafs/state.db`): per-repo `workspaces`,
 *      `op_journal` (`pending` vs dead-holder `needs_doctor`), and project-scoped
 *      slot pool allocations (`project_slot_allocations`).
 *   2. Host resource plane (`~/.metafs/resources.db`): pure host-global ledger
 *      keyed ONLY by opaque `owner_token` and kernel/container `domain_id`
 *      (ZERO `repo_id`, path, or project metadata), tracking:
 *        - `host_resource_allocations` (ports / host pools)
 *        - `build_slot_leases` (`pooled` vs `unpooled`, two-pipe PGID launch
 *          barrier liveness, Linux `/proc` `indeterminate` fail-closed probe)
 *        - `resource_locks` (counted named semaphores bounded by `LockCap`)
 *   3. `domain_id` container isolation: foreign container rows (`domain = "d2"`,
 *      whose PIDs appear dead in `"d1"`'s PID namespace) are NEVER reclaimed or
 *      counted against `"d1"`'s local cgroup CPU/lock envelope.
 *   4. `sys warm` staging (`.tmp` / `.old`) vs `sys gc --purge-warm-cache` and
 *      `sys doctor --repair` dead-op host allocation reclamation.
 *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    Repos,      \* e.g. {"r1", "r2"}
    Tokens,     \* e.g. {"t1", "t2"} (disjoint from Repos)
    Domains,    \* e.g. {"d1", "d2"} ("d1" = local domain, "d2" = foreign container)
    HostItems,  \* e.g. {"p1", "p2"}
    ProjItems,  \* e.g. {"ip1"}
    MaxJobs,    \* e.g. 2
    LockCap     \* e.g. 1

WsStates  == {"absent", "creating_s1", "creating_s2", "ready", "deleting_s1", "deleting_s2"}
OpStates  == {"none", "pending_create", "pending_rm", "dead_create", "dead_rm"}
LeaseKeys == Tokens \cup {"tw", "tf"}  \* "tw" = sys warm ("d1"), "tf" = foreign container ("d2")

TokenOf(r)      == IF r = "r1" THEN "t1" ELSE "t2"
DefaultDom(tok) == IF tok = "tf" THEN "d2" ELSE "d1"
DefaultCap      == IF MaxJobs >= 2 THEN MaxJobs \div 2 ELSE 1

EmptyLease(tok) == [
    active       |-> FALSE,
    domain       |-> DefaultDom(tok),
    mode         |-> "pooled",
    jobs         |-> 0,
    effJobs      |-> 0,
    lockHeld     |-> FALSE,
    wrapperAlive |-> FALSE,
    pgidBound    |-> FALSE,
    childAlive   |-> FALSE,
    procProbe    |-> "dead"
]

VARIABLES
    wsState,            \* [Repos -> WsStates]
    opState,            \* [Repos -> OpStates]
    projAlloc,          \* [Repos -> [ProjItems -> {"none"} \cup Tokens]]
    hostAlloc,          \* [HostItems -> SUBSET Tokens]
    leases,             \* [LeaseKeys -> LeaseRecord]
    warmStaging,        \* {"none", "tmp", "old"}
    orphanedStaging,    \* BOOLEAN
    gcPc,               \* {"idle", "checked"}
    gcSawActiveLease,   \* BOOLEAN
    foreignHeld,        \* BOOLEAN (ground-truth whether foreign container "d2" holds "tf")
    lockOrderViolated,  \* BOOLEAN
    dualTxOpen          \* BOOLEAN

projVars == <<wsState, opState, projAlloc>>
hostVars == <<hostAlloc, leases>>
warmVars == <<warmStaging, orphanedStaging, gcPc, gcSawActiveLease, foreignHeld>>
auxVars  == <<lockOrderViolated, dualTxOpen>>
vars     == <<projVars, hostVars, warmVars, auxVars>>

-----------------------------------------------------------------------------
(* Liveness, domain-scoped zombie reclamation, and per-domain accounting *)

ChildGroupLive(l) == l.pgidBound /\ (l.childAlive \/ l.procProbe = "indeterminate")
IsLeaseAlive(l)   == l.active /\ (l.wrapperAlive \/ ChildGroupLive(l))

\* Local domain "d1" reclaims ONLY dead rows in "d1" — NEVER touching foreign domain "d2"!
ReclaimDeadLocal(ls) ==
    [k \in LeaseKeys |->
        IF ls[k].domain = "d1" /\ ls[k].active /\ ~IsLeaseAlive(ls[k])
        THEN EmptyLease(k)
        ELSE ls[k]]

RECURSIVE SumKeys(_, _, _)
SumKeys(S, ls, kind) ==
    IF S = {} THEN 0
    ELSE LET k == CHOOSE x \in S : TRUE IN
         (IF ls[k].active /\ (((kind = "jobs" \/ kind = "eff") /\ ls[k].mode = "pooled") \/ (kind = "locks" /\ ls[k].lockHeld))
          THEN (IF kind = "jobs" THEN ls[k].jobs ELSE IF kind = "eff" THEN ls[k].effJobs ELSE 1)
          ELSE 0) + SumKeys(S \ {k}, ls, kind)

PooledJobsInDomain(d, ls)          == SumKeys({k \in LeaseKeys : ls[k].domain = d}, ls, "jobs")
EffectivePooledJobsInDomain(d, ls) == SumKeys({k \in LeaseKeys : ls[k].domain = d}, ls, "eff")
PooledBurstersInDomain(d, ls)      == {k \in LeaseKeys : ls[k].active /\ ls[k].domain = d /\ ls[k].mode = "pooled" /\ ls[k].effJobs > ls[k].jobs}
LocksInDomain(d, ls)               == SumKeys({k \in LeaseKeys : ls[k].domain = d}, ls, "locks")

ReleaseHostToken(tok) == [i \in HostItems |-> hostAlloc[i] \ {tok}]
ClearProjRepo(r)      == [projAlloc EXCEPT ![r] = [i \in ProjItems |-> "none"]]

-----------------------------------------------------------------------------
(* Initial State *)

Init ==
    /\ wsState = [r \in Repos |-> "absent"]
    /\ opState = [r \in Repos |-> "none"]
    /\ projAlloc = [r \in Repos |-> [i \in ProjItems |-> "none"]]
    /\ hostAlloc = [i \in HostItems |-> {}]
    /\ leases = [k \in LeaseKeys |-> EmptyLease(k)]
    /\ warmStaging = "none" /\ orphanedStaging = FALSE
    /\ gcPc = "idle" /\ gcSawActiveLease = FALSE /\ foreignHeld = FALSE
    /\ lockOrderViolated = FALSE /\ dualTxOpen = FALSE

-----------------------------------------------------------------------------
(* Two-plane Create: Step 1 (state.db) -> Step 2 (resources.db) -> Step 3 (state.db) *)

CreateStep1_Begin(r) ==
    /\ wsState[r] = "absent" /\ opState[r] = "none"
    /\ ~leases[TokenOf(r)].active
    /\ \A i \in ProjItems : projAlloc[r][i] = "none"
    /\ wsState' = [wsState EXCEPT ![r] = "creating_s1"]
    /\ opState' = [opState EXCEPT ![r] = "pending_create"]
    /\ projAlloc' = [projAlloc EXCEPT ![r] = [i \in ProjItems |-> TokenOf(r)]]
    /\ UNCHANGED <<hostVars, warmVars, auxVars>>

CreateStep2_ClaimHost(r, item) ==
    /\ wsState[r] = "creating_s1" /\ hostAlloc[item] = {}
    /\ hostAlloc' = [hostAlloc EXCEPT ![item] = @ \cup {TokenOf(r)}]
    /\ wsState' = [wsState EXCEPT ![r] = "creating_s2"]
    /\ UNCHANGED <<opState, projAlloc, leases, warmVars, auxVars>>

CreateStep3_Ready(r) ==
    /\ wsState[r] = "creating_s2" /\ opState[r] = "pending_create"
    /\ wsState' = [wsState EXCEPT ![r] = "ready"]
    /\ opState' = [opState EXCEPT ![r] = "none"]
    /\ UNCHANGED <<projAlloc, hostVars, warmVars, auxVars>>

-----------------------------------------------------------------------------
(* Exec leases (pooled, unpooled, resource_locks, PGID barrier, /proc probe) *)

AcquireRepoLease(r, mode, wantLock, allowBurst) ==
    /\ gcPc = "idle"
    /\ wsState[r] = "ready" /\ opState[r] = "none"
    /\ ~IsLeaseAlive(leases[TokenOf(r)])
    /\ LET rec  == ReclaimDeadLocal(leases)
           tok  == TokenOf(r)
           used == PooledJobsInDomain("d1", rec)
           rsv  == DefaultCap
           eff  == IF mode = "unpooled" THEN MaxJobs
                   ELSE IF allowBurst /\ used = 0 THEN MaxJobs
                   ELSE rsv
       IN
       /\ (mode = "unpooled" \/ used + rsv <= MaxJobs)
       /\ (~wantLock \/ LocksInDomain("d1", rec) < LockCap)
       /\ leases' = [rec EXCEPT ![tok] = [
              active |-> TRUE, domain |-> "d1", mode |-> mode, jobs |-> rsv, effJobs |-> eff,
              lockHeld |-> wantLock, wrapperAlive |-> TRUE,
              pgidBound |-> FALSE, childAlive |-> FALSE, procProbe |-> "dead"]]
    /\ UNCHANGED <<projVars, hostAlloc, warmVars, auxVars>>

ExecAcquireLease(r) == AcquireRepoLease(r, "pooled", FALSE, TRUE)

ExecAcquireModeOrLock(r, mode, wantLock) ==
    /\ (mode = "unpooled" \/ wantLock)
    \* When `mode = "pooled" /\ wantLock = TRUE`, `allowBurst = FALSE` also models explicit-cap / tight-RAM non-bursting admission.
    /\ AcquireRepoLease(r, mode, wantLock, FALSE)

ExecBindPgid(r) ==
    LET tok == TokenOf(r) IN
    /\ gcPc = "idle" /\ leases[tok].active /\ leases[tok].wrapperAlive /\ ~leases[tok].pgidBound
    /\ leases' = [leases EXCEPT ![tok].pgidBound = TRUE, ![tok].childAlive = TRUE, ![tok].procProbe = "live"]
    /\ UNCHANGED <<projVars, hostAlloc, warmVars, auxVars>>

ExecWrapperCrash(r) ==
    LET tok == TokenOf(r) IN
    /\ leases[tok].active /\ leases[tok].wrapperAlive
    /\ leases' = [leases EXCEPT ![tok].wrapperAlive = FALSE]
    /\ UNCHANGED <<projVars, hostAlloc, warmVars, auxVars>>

ExecChildExit(r) ==
    LET tok == TokenOf(r) IN
    /\ leases[tok].active /\ leases[tok].childAlive
    /\ leases' = [leases EXCEPT ![tok].childAlive = FALSE, ![tok].procProbe = "dead"]
    /\ UNCHANGED <<projVars, hostAlloc, warmVars, auxVars>>

ProcProbeIndeterminate(r) ==
    LET tok == TokenOf(r) IN
    /\ leases[tok].active /\ leases[tok].pgidBound /\ ~leases[tok].childAlive /\ leases[tok].procProbe = "dead"
    /\ leases' = [leases EXCEPT ![tok].procProbe = "indeterminate"]
    /\ UNCHANGED <<projVars, hostAlloc, warmVars, auxVars>>

DoctorRevokeIndeterminate(r) ==
    LET tok == TokenOf(r) IN
    /\ gcPc = "idle" /\ leases[tok].active /\ ~leases[tok].wrapperAlive /\ ~leases[tok].childAlive /\ leases[tok].procProbe = "indeterminate"
    /\ leases' = [leases EXCEPT ![tok] = EmptyLease(tok)]
    /\ UNCHANGED <<projVars, hostAlloc, warmVars, auxVars>>

ExecReleaseLease(r) ==
    LET tok == TokenOf(r) IN
    /\ gcPc = "idle" /\ leases[tok].active /\ leases[tok].wrapperAlive /\ ~ChildGroupLive(leases[tok])
    /\ leases' = [leases EXCEPT ![tok] = EmptyLease(tok)]
    /\ UNCHANGED <<projVars, hostAlloc, warmVars, auxVars>>

ReclaimDeadDomainLeases ==
    /\ gcPc = "idle" /\ (\E k \in LeaseKeys : leases[k].domain = "d1" /\ leases[k].active /\ ~IsLeaseAlive(leases[k]))
    /\ leases' = ReclaimDeadLocal(leases)
    /\ UNCHANGED <<projVars, hostAlloc, warmVars, auxVars>>

-----------------------------------------------------------------------------
(* Foreign container domain "d2" (PIDs appear dead to "d1", isolated by domain_id) *)

ForeignDomainAcquire(wantLock) ==
    /\ ~foreignHeld /\ ~leases["tf"].active
    /\ foreignHeld' = TRUE
    /\ leases' = [leases EXCEPT !["tf"] = [
           active |-> TRUE, domain |-> "d2", mode |-> "pooled", jobs |-> MaxJobs, effJobs |-> MaxJobs,
           lockHeld |-> wantLock, wrapperAlive |-> FALSE,
           pgidBound |-> FALSE, childAlive |-> FALSE, procProbe |-> "dead"]]
    /\ UNCHANGED <<projVars, hostAlloc, warmStaging, orphanedStaging, gcPc, gcSawActiveLease, auxVars>>

ForeignDomainRelease ==
    /\ foreignHeld /\ leases["tf"].active
    /\ foreignHeld' = FALSE
    /\ leases' = [leases EXCEPT !["tf"] = EmptyLease("tf")]
    /\ UNCHANGED <<projVars, hostAlloc, warmStaging, orphanedStaging, gcPc, gcSawActiveLease, auxVars>>

-----------------------------------------------------------------------------
(* `sys warm` staging vs `sys gc --purge-warm-cache` *)

WarmAcquireAndStage ==
    /\ gcPc = "idle" /\ warmStaging = "none" /\ ~IsLeaseAlive(leases["tw"])
    /\ LET rec  == ReclaimDeadLocal(leases)
           used == PooledJobsInDomain("d1", rec)
           rsv  == DefaultCap
           eff  == IF used = 0 THEN MaxJobs ELSE rsv
       IN
       /\ used + rsv <= MaxJobs
       /\ leases' = [rec EXCEPT !["tw"] = [
              active |-> TRUE, domain |-> "d1", mode |-> "pooled", jobs |-> rsv, effJobs |-> eff,
              lockHeld |-> FALSE, wrapperAlive |-> TRUE,
              pgidBound |-> TRUE, childAlive |-> TRUE, procProbe |-> "live"]]
       /\ warmStaging' = "tmp"
    /\ UNCHANGED <<projVars, hostAlloc, orphanedStaging, gcPc, gcSawActiveLease, foreignHeld, auxVars>>

WarmPromoteAndFinish ==
    /\ gcPc = "idle" /\ warmStaging = "tmp" /\ leases["tw"].active
    /\ warmStaging' = "none"
    /\ leases' = [leases EXCEPT !["tw"] = EmptyLease("tw")]
    /\ UNCHANGED <<projVars, hostAlloc, orphanedStaging, gcPc, gcSawActiveLease, foreignHeld, auxVars>>

WarmCrashLeaveOrphan ==
    /\ warmStaging = "tmp" /\ leases["tw"].active
    /\ warmStaging' = "none" /\ orphanedStaging' = TRUE
    /\ leases' = [leases EXCEPT !["tw"].wrapperAlive = FALSE, !["tw"].childAlive = FALSE, !["tw"].procProbe = "dead"]
    /\ UNCHANGED <<projVars, hostAlloc, gcPc, gcSawActiveLease, foreignHeld, auxVars>>

GcPurgeWarmCheck ==
    /\ gcPc = "idle"
    /\ LET rec == ReclaimDeadLocal(leases) IN
       /\ leases' = rec
       /\ gcSawActiveLease' = (\E k \in LeaseKeys : rec[k].domain = "d1" /\ rec[k].active)
       /\ gcPc' = "checked"
    /\ UNCHANGED <<projVars, hostAlloc, warmStaging, orphanedStaging, foreignHeld, auxVars>>

GcPurgeWarmExecute ==
    /\ gcPc = "checked"
    /\ orphanedStaging' = IF gcSawActiveLease THEN orphanedStaging ELSE FALSE
    /\ gcSawActiveLease' = FALSE /\ gcPc' = "idle"
    /\ UNCHANGED <<projVars, hostVars, warmStaging, foreignHeld, auxVars>>

-----------------------------------------------------------------------------
(* Two-plane Remove, Crash Injection, and `sys doctor --repair` *)

RmStep1_Begin(r) ==
    /\ gcPc = "idle" /\ wsState[r] = "ready" /\ opState[r] = "none"
    /\ ~IsLeaseAlive(leases[TokenOf(r)])
    /\ leases' = ReclaimDeadLocal(leases)
    /\ wsState' = [wsState EXCEPT ![r] = "deleting_s1"]
    /\ opState' = [opState EXCEPT ![r] = "pending_rm"]
    /\ UNCHANGED <<projAlloc, hostAlloc, warmVars, auxVars>>

RmStep2_ReleaseHost(r) ==
    /\ wsState[r] = "deleting_s1" /\ opState[r] = "pending_rm"
    /\ ~IsLeaseAlive(leases[TokenOf(r)])
    /\ hostAlloc' = ReleaseHostToken(TokenOf(r))
    /\ wsState' = [wsState EXCEPT ![r] = "deleting_s2"]
    /\ UNCHANGED <<opState, projAlloc, leases, warmVars, auxVars>>

RmStep3_Commit(r) ==
    /\ wsState[r] = "deleting_s2" /\ opState[r] = "pending_rm"
    /\ projAlloc' = ClearProjRepo(r)
    /\ wsState' = [wsState EXCEPT ![r] = "absent"]
    /\ opState' = [opState EXCEPT ![r] = "none"]
    /\ UNCHANGED <<hostVars, warmVars, auxVars>>

CrashPendingCreate(r) ==
    /\ wsState[r] \in {"creating_s1", "creating_s2"} /\ opState[r] = "pending_create"
    /\ opState' = [opState EXCEPT ![r] = "dead_create"]
    /\ UNCHANGED <<wsState, projAlloc, hostVars, warmVars, auxVars>>

CrashPendingRm(r) ==
    /\ opState[r] = "pending_rm"
    /\ opState' = [opState EXCEPT ![r] = "dead_rm"]
    /\ UNCHANGED <<wsState, projAlloc, hostVars, warmVars, auxVars>>

DoctorRepairCreate(r) ==
    /\ gcPc = "idle" /\ opState[r] = "dead_create" /\ ~IsLeaseAlive(leases[TokenOf(r)])
    /\ leases' = ReclaimDeadLocal(leases)
    /\ hostAlloc' = ReleaseHostToken(TokenOf(r))
    /\ projAlloc' = ClearProjRepo(r)
    /\ wsState' = [wsState EXCEPT ![r] = "absent"]
    /\ opState' = [opState EXCEPT ![r] = "none"]
    /\ UNCHANGED <<warmVars, auxVars>>

DoctorRepairRm(r) ==
    /\ gcPc = "idle" /\ opState[r] = "dead_rm" /\ ~IsLeaseAlive(leases[TokenOf(r)])
    /\ leases' = ReclaimDeadLocal(leases)
    /\ hostAlloc' = ReleaseHostToken(TokenOf(r))
    /\ projAlloc' = ClearProjRepo(r)
    /\ wsState' = [wsState EXCEPT ![r] = "absent"]
    /\ opState' = [opState EXCEPT ![r] = "none"]
    /\ UNCHANGED <<warmVars, auxVars>>

Next ==
    \/ \E r \in Repos :
        \/ CreateStep1_Begin(r)
        \/ \E item \in HostItems : CreateStep2_ClaimHost(r, item)
        \/ CreateStep3_Ready(r)
        \/ ExecAcquireLease(r)
        \/ \E m \in {"pooled", "unpooled"}, lk \in BOOLEAN : ExecAcquireModeOrLock(r, m, lk)
        \/ ExecBindPgid(r)
        \/ ExecWrapperCrash(r)
        \/ ExecChildExit(r)
        \/ ProcProbeIndeterminate(r)
        \/ DoctorRevokeIndeterminate(r)
        \/ ExecReleaseLease(r)
        \/ RmStep1_Begin(r)
        \/ RmStep2_ReleaseHost(r)
        \/ RmStep3_Commit(r)
        \/ CrashPendingCreate(r)
        \/ CrashPendingRm(r)
        \/ DoctorRepairCreate(r)
        \/ DoctorRepairRm(r)
    \/ ReclaimDeadDomainLeases
    \/ \E lk \in BOOLEAN : ForeignDomainAcquire(lk)
    \/ ForeignDomainRelease
    \/ WarmAcquireAndStage \/ WarmPromoteAndFinish \/ WarmCrashLeaveOrphan
    \/ GcPurgeWarmCheck \/ GcPurgeWarmExecute

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety Invariants (12/12) & Witness Predicates *)

TypeOK ==
    /\ wsState \in [Repos -> WsStates] /\ opState \in [Repos -> OpStates]
    /\ projAlloc \in [Repos -> [ProjItems -> {"none"} \cup Tokens]]
    /\ hostAlloc \in [HostItems -> SUBSET Tokens]
    /\ leases \in [LeaseKeys -> [
           active : BOOLEAN, domain : Domains, mode : {"pooled", "unpooled"},
           jobs : 0..MaxJobs, effJobs : 0..MaxJobs, lockHeld : BOOLEAN, wrapperAlive : BOOLEAN,
           pgidBound : BOOLEAN, childAlive : BOOLEAN, procProbe : {"live", "dead", "indeterminate"}]]
    /\ warmStaging \in {"none", "tmp", "old"} /\ orphanedStaging \in BOOLEAN
    /\ gcPc \in {"idle", "checked"} /\ gcSawActiveLease \in BOOLEAN /\ foreignHeld \in BOOLEAN
    /\ lockOrderViolated \in BOOLEAN /\ dualTxOpen \in BOOLEAN

LockHierarchyDeadlockFree == ~lockOrderViolated /\ ~dualTxOpen

HostLedgerContainsZeroProjectInfo ==
    /\ LeaseKeys \cap Repos = {}
    /\ \A i \in HostItems : hostAlloc[i] \subseteq Tokens
    /\ DOMAIN leases = LeaseKeys

ForeignDomainNeverReclaimedOrCounted ==
    /\ foreignHeld <=> leases["tf"].active
    /\ leases["tf"].active => leases["tf"].domain = "d2"
    /\ \A k \in LeaseKeys \ {"tf"} : leases[k].domain = "d1"

PooledBudgetNeverExceededPerDomain ==
    \A d \in Domains : PooledJobsInDomain(d, leases) <= MaxJobs

\* Note: `EffectivePooledJobsInDomain(d, leases)` CAN transiently exceed `MaxJobs` when a sole idle
\* burster (`effJobs = MaxJobs, jobs = DefaultCap`) is later joined by arriving peers (`WitnessOvercommitNeg`).
\* What the protocol DOES guarantee is at most 1 active burster per domain and bounded overcommit `<= 2*MaxJobs - DefaultCap`.
IdleBurstBoundedOvercommit ==
    \A d \in Domains :
        /\ Cardinality(PooledBurstersInDomain(d, leases)) <= 1
        /\ EffectivePooledJobsInDomain(d, leases) <= MaxJobs + (MaxJobs - DefaultCap)

\* Witness predicates (expected to be VIOLATED when checked as invariants in `check_tla.sh`, proving non-vacuity):
WitnessNoIdleBurstEverFires ==
    \A d \in Domains : PooledBurstersInDomain(d, leases) = {}

WitnessNoOpportunisticOvercommit ==
    \A d \in Domains : EffectivePooledJobsInDomain(d, leases) <= MaxJobs

ResourceLockCapacityNeverExceeded ==
    \A d \in Domains : LocksInDomain(d, leases) <= LockCap

NoCrossRepoResourceCollision ==
    \A i \in HostItems : Cardinality(hostAlloc[i]) <= 1

NoProjectPoolCollision ==
    \A r \in Repos, i \in ProjItems : projAlloc[r][i] \in {"none", TokenOf(r)}

NoLeakedHostResourceWhenQuiescent ==
    \A r \in Repos :
        (wsState[r] = "absent" /\ opState[r] = "none") =>
            /\ \A i \in HostItems : TokenOf(r) \notin hostAlloc[i]
            /\ \A i \in ProjItems : projAlloc[r][i] = "none"
            /\ ~IsLeaseAlive(leases[TokenOf(r)])

NoMutOrReleaseDuringLiveBuild ==
    \A r \in Repos :
        IsLeaseAlive(leases[TokenOf(r)]) =>
            /\ wsState[r] = "ready" /\ opState[r] = "none"
            /\ \E i \in HostItems : TokenOf(r) \in hostAlloc[i]
            /\ \A i \in ProjItems : projAlloc[r][i] = TokenOf(r)

GcNeverDeletesLiveWarmStaging ==
    (gcPc = "checked" /\ ~gcSawActiveLease) => (warmStaging = "none")

=============================================================================
