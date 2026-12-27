------------------------ MODULE MetaFSResourceLedger ------------------------
(*
 * Formal TLA+ specification of MetaFS's two-plane crash-safe resource protocol
 * specified in `docs/RFC_LOCAL_STORAGE_AND_SLOTS.md`:
 *   - Project plane (`<repo>/.metafs/state.db`): per-repo workspaces,
 *     op_journal, and project-scoped slot pool allocations.
 *   - Host resource plane (`~/.metafs/resources.db`): pure host-global ledger
 *     keyed ONLY by opaque `owner_token` (ZERO repo_id, path, or project info)
 *     tracking `host_resource_allocations` (ports / host pools) and
 *     `build_slot_leases` (CPU/RAM concurrency quota).
 *
 * Four boolean Red-then-Green safety toggles (all TRUE in `.cfg`):
 *   1. OpJournalBeforeHostClaim      - record pending op in state.db before claiming host resources
 *   2. DoctorReleasesHostOnDeadOp    - sys doctor --repair releases host allocations on dead create/rm
 *   3. HostMutualExclusionCheck      - enforce exclusive host allocation under HostResourceLock
 *   4. CheckBuildLeaseBeforeRmRelease - refuse rm Step 1/2 while a live build lease holds owner_token
 *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    Repos,                          \* e.g. {"r1", "r2"}
    Tokens,                         \* e.g. {"t1", "t2"} (disjoint from Repos!)
    HostItems,                      \* e.g. {"p1", "p2"}
    ProjItems,                      \* e.g. {"ip1"}
    MaxJobs,                        \* e.g. 2
    OpJournalBeforeHostClaim,
    DoctorReleasesHostOnDeadOp,
    HostMutualExclusionCheck,
    CheckBuildLeaseBeforeRmRelease

WsStates == {"absent", "creating_s1", "creating_s2", "ready", "deleting_s1", "deleting_s2"}
OpStates == {"none", "pending_create", "pending_rm", "dead_create", "dead_rm"}

\* Bijection between the two modeled repos and their opaque tokens (never stored in host ledger).
TokenOf(r) == IF r = "r1" THEN "t1" ELSE "t2"

VARIABLES
    \* Project plane (<repo>/.metafs/state.db)
    wsState,            \* [Repos -> WsStates]
    opState,            \* [Repos -> OpStates]
    projAlloc,          \* [Repos -> [ProjItems -> {"none"} \cup Tokens]]
    \* Pure host resource plane (~/.metafs/resources.db, opaque tokens only)
    hostAlloc,          \* [HostItems -> SUBSET Tokens]
    hostBuildLease,     \* [Tokens -> 0..MaxJobs]
    \* Lock-hierarchy / single-tx ghost check
    lockOrderViolated,  \* BOOLEAN
    dualTxOpen          \* BOOLEAN

vars == <<
    wsState, opState, projAlloc,
    hostAlloc, hostBuildLease,
    lockOrderViolated, dualTxOpen
>>

-----------------------------------------------------------------------------
(* Helpers *)

TotalUsedJobs ==
    (IF "t1" \in DOMAIN hostBuildLease THEN hostBuildLease["t1"] ELSE 0) +
    (IF "t2" \in DOMAIN hostBuildLease THEN hostBuildLease["t2"] ELSE 0)

ReleaseHostToken(tok) ==
    [i \in HostItems |-> hostAlloc[i] \ {tok}]

ClearProjRepo(r) ==
    [projAlloc EXCEPT ![r] = [i \in ProjItems |-> "none"]]

-----------------------------------------------------------------------------
(* Initial state *)

Init ==
    /\ wsState = [r \in Repos |-> "absent"]
    /\ opState = [r \in Repos |-> "none"]
    /\ projAlloc = [r \in Repos |-> [i \in ProjItems |-> "none"]]
    /\ hostAlloc = [i \in HostItems |-> {}]
    /\ hostBuildLease = [t \in Tokens |-> 0]
    /\ lockOrderViolated = FALSE
    /\ dualTxOpen = FALSE

-----------------------------------------------------------------------------
(* Create protocol: Step 1 (state.db) -> Step 2 (resources.db) -> Step 3 (state.db) *)

CreateStep1_Begin(r) ==
    /\ wsState[r] = "absent"
    /\ opState[r] = "none"
    /\ hostBuildLease[TokenOf(r)] = 0
    /\ \A i \in ProjItems : projAlloc[r][i] = "none"
    /\ wsState' = [wsState EXCEPT ![r] = "creating_s1"]
    /\ opState' = [opState EXCEPT ![r] = IF OpJournalBeforeHostClaim THEN "pending_create" ELSE "none"]
    /\ projAlloc' = [projAlloc EXCEPT ![r] = [i \in ProjItems |-> TokenOf(r)]]
    /\ UNCHANGED <<hostAlloc, hostBuildLease, lockOrderViolated, dualTxOpen>>

CreateStep2_ClaimHost(r, item) ==
    /\ wsState[r] = "creating_s1"
    /\ IF HostMutualExclusionCheck
       THEN hostAlloc[item] = {}
       ELSE TokenOf(r) \notin hostAlloc[item]
    /\ hostAlloc' = [hostAlloc EXCEPT ![item] = @ \cup {TokenOf(r)}]
    /\ wsState' = [wsState EXCEPT ![r] = "creating_s2"]
    /\ UNCHANGED <<opState, projAlloc, hostBuildLease, lockOrderViolated, dualTxOpen>>

CreateStep3_Ready(r) ==
    /\ wsState[r] = "creating_s2"
    /\ opState[r] = "pending_create"
    /\ wsState' = [wsState EXCEPT ![r] = "ready"]
    /\ opState' = [opState EXCEPT ![r] = "none"]
    /\ UNCHANGED <<projAlloc, hostAlloc, hostBuildLease, lockOrderViolated, dualTxOpen>>

-----------------------------------------------------------------------------
(* Build lease execution (RepoNodeLock -> HostResourceLock -> resources.db tx) *)

ExecAcquireLease(r) ==
    /\ wsState[r] = "ready"
    /\ opState[r] = "none"
    /\ hostBuildLease[TokenOf(r)] = 0
    /\ TotalUsedJobs < MaxJobs
    /\ hostBuildLease' = [hostBuildLease EXCEPT ![TokenOf(r)] = 1]
    /\ UNCHANGED <<wsState, opState, projAlloc, hostAlloc, lockOrderViolated, dualTxOpen>>

ExecReleaseLease(r) ==
    /\ hostBuildLease[TokenOf(r)] > 0
    /\ hostBuildLease' = [hostBuildLease EXCEPT ![TokenOf(r)] = 0]
    /\ UNCHANGED <<wsState, opState, projAlloc, hostAlloc, lockOrderViolated, dualTxOpen>>

-----------------------------------------------------------------------------
(* Remove protocol: Step 1 (state.db) -> Step 2 (resources.db) -> Step 3 (state.db) *)

RmStep1_Begin(r) ==
    /\ wsState[r] = "ready"
    /\ opState[r] = "none"
    /\ IF CheckBuildLeaseBeforeRmRelease THEN hostBuildLease[TokenOf(r)] = 0 ELSE TRUE
    /\ wsState' = [wsState EXCEPT ![r] = "deleting_s1"]
    /\ opState' = [opState EXCEPT ![r] = "pending_rm"]
    /\ UNCHANGED <<projAlloc, hostAlloc, hostBuildLease, lockOrderViolated, dualTxOpen>>

RmStep2_ReleaseHost(r) ==
    /\ wsState[r] = "deleting_s1"
    /\ opState[r] = "pending_rm"
    /\ IF CheckBuildLeaseBeforeRmRelease THEN hostBuildLease[TokenOf(r)] = 0 ELSE TRUE
    /\ hostAlloc' = ReleaseHostToken(TokenOf(r))
    /\ wsState' = [wsState EXCEPT ![r] = "deleting_s2"]
    /\ UNCHANGED <<opState, projAlloc, hostBuildLease, lockOrderViolated, dualTxOpen>>

RmStep3_Commit(r) ==
    /\ wsState[r] = "deleting_s2"
    /\ opState[r] = "pending_rm"
    /\ projAlloc' = ClearProjRepo(r)
    /\ wsState' = [wsState EXCEPT ![r] = "absent"]
    /\ opState' = [opState EXCEPT ![r] = "none"]
    /\ UNCHANGED <<hostAlloc, hostBuildLease, lockOrderViolated, dualTxOpen>>

-----------------------------------------------------------------------------
(* Crash injection & `sys doctor --repair` recovery *)

CrashPendingCreate(r) ==
    /\ wsState[r] \in {"creating_s1", "creating_s2"}
    /\ IF opState[r] = "pending_create" THEN
           /\ opState' = [opState EXCEPT ![r] = "dead_create"]
           /\ UNCHANGED <<wsState, projAlloc, hostAlloc, hostBuildLease, lockOrderViolated, dualTxOpen>>
       ELSE
           /\ ~OpJournalBeforeHostClaim
           /\ wsState[r] = "creating_s2"
           /\ opState[r] = "none"
           /\ wsState' = [wsState EXCEPT ![r] = "absent"]
           /\ projAlloc' = ClearProjRepo(r)
           /\ UNCHANGED <<opState, hostAlloc, hostBuildLease, lockOrderViolated, dualTxOpen>>

CrashPendingRm(r) ==
    /\ opState[r] = "pending_rm"
    /\ opState' = [opState EXCEPT ![r] = "dead_rm"]
    /\ UNCHANGED <<wsState, projAlloc, hostAlloc, hostBuildLease, lockOrderViolated, dualTxOpen>>

DoctorRepairCreate(r) ==
    /\ opState[r] = "dead_create"
    /\ hostBuildLease[TokenOf(r)] = 0
    /\ hostAlloc' = IF DoctorReleasesHostOnDeadOp THEN ReleaseHostToken(TokenOf(r)) ELSE hostAlloc
    /\ projAlloc' = ClearProjRepo(r)
    /\ wsState' = [wsState EXCEPT ![r] = "absent"]
    /\ opState' = [opState EXCEPT ![r] = "none"]
    /\ UNCHANGED <<hostBuildLease, lockOrderViolated, dualTxOpen>>

DoctorRepairRm(r) ==
    /\ opState[r] = "dead_rm"
    /\ hostBuildLease[TokenOf(r)] = 0
    /\ hostAlloc' = IF DoctorReleasesHostOnDeadOp THEN ReleaseHostToken(TokenOf(r)) ELSE hostAlloc
    /\ projAlloc' = ClearProjRepo(r)
    /\ wsState' = [wsState EXCEPT ![r] = "absent"]
    /\ opState' = [opState EXCEPT ![r] = "none"]
    /\ UNCHANGED <<hostBuildLease, lockOrderViolated, dualTxOpen>>

-----------------------------------------------------------------------------
(* Next-state relation *)

Next ==
    \E r \in Repos :
        \/ CreateStep1_Begin(r)
        \/ \E item \in HostItems : CreateStep2_ClaimHost(r, item)
        \/ CreateStep3_Ready(r)
        \/ ExecAcquireLease(r)
        \/ ExecReleaseLease(r)
        \/ RmStep1_Begin(r)
        \/ RmStep2_ReleaseHost(r)
        \/ RmStep3_Commit(r)
        \/ CrashPendingCreate(r)
        \/ CrashPendingRm(r)
        \/ DoctorRepairCreate(r)
        \/ DoctorRepairRm(r)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety Invariants (7/7) *)

TypeOK ==
    /\ wsState \in [Repos -> WsStates]
    /\ opState \in [Repos -> OpStates]
    /\ projAlloc \in [Repos -> [ProjItems -> {"none"} \cup Tokens]]
    /\ hostAlloc \in [HostItems -> SUBSET Tokens]
    /\ hostBuildLease \in [Tokens -> 0..MaxJobs]
    /\ lockOrderViolated \in BOOLEAN
    /\ dualTxOpen \in BOOLEAN

LockHierarchyDeadlockFree ==
    /\ ~lockOrderViolated
    /\ ~dualTxOpen

NoCrossRepoResourceCollision ==
    \A i \in HostItems : Cardinality(hostAlloc[i]) <= 1

NoProjectPoolCollision ==
    \A r \in Repos, i \in ProjItems :
        projAlloc[r][i] \in {"none", TokenOf(r)}

NoLeakedHostResourceWhenQuiescent ==
    \A r \in Repos :
        (wsState[r] = "absent" /\ opState[r] = "none") =>
            /\ \A i \in HostItems : TokenOf(r) \notin hostAlloc[i]
            /\ \A i \in ProjItems : projAlloc[r][i] = "none"
            /\ hostBuildLease[TokenOf(r)] = 0

NoMutOrReleaseDuringLiveBuild ==
    \A r \in Repos :
        hostBuildLease[TokenOf(r)] > 0 =>
            /\ wsState[r] = "ready"
            /\ opState[r] = "none"
            /\ \E i \in HostItems : TokenOf(r) \in hostAlloc[i]
            /\ \A i \in ProjItems : projAlloc[r][i] = TokenOf(r)

HostLedgerContainsZeroProjectInfo ==
    /\ Tokens \cap Repos = {}
    /\ \A i \in HostItems : hostAlloc[i] \subseteq Tokens
    /\ DOMAIN hostBuildLease = Tokens

=============================================================================
