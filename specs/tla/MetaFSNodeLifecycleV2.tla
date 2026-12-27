------------------------ MODULE MetaFSNodeLifecycleV2 ------------------------
(*
 * Formal TLA+ specification of the MetaFS v2 tombstone-free domain model
 * (`PRAGMA user_version = 4`, Stage 1 RFC contract):
 *
 * Domain ontology & storage separation:
 *   - 4 live workspace states: creating | ready | deleting | corrupted (+ absent).
 *     ZERO `pruned` tombstone state, ZERO cross-node foreign keys, ZERO dbHeadRef/dbPinRefs.
 *   - Explicit Git object store (source of truth for Snapshot graph & survival Roots):
 *       gitCommitLive, gitCommitParent, gitCommitNode (MetaFS-Node); MetaFS-Seq abstracted out
 *       baseRef[n]       -> refs/metafs/nodes/<node_id>/base
 *       headRef[n]       -> refs/metafs/nodes/<node_id>/head
 *       branchRefs[n]    -> refs/metafs/nodes/<node_id>/branch/<seq>  (renamed from v1 pin-<seq>)
 *       cursorRef[n]     -> refs/metafs/nodes/<node_id>/cursor        (external restore only)
 *       cursorNextRef[n] -> refs/metafs/nodes/<node_id>/cursor-next   (transient staging ref during external A -> B restore)
 *       userPins[p]      -> refs/metafs/pins/<name>                   (lifecycle-independent)
 *   - Explicit SQLite state (`user_version = 4`):
 *       nodeState, nodeName, nodeOriginSha (plain SHA, no FK), nodeCursor,
 *       snapCache (rebuildable cache, zero incoming FKs), nodeCacheIntact,
 *       hasDeletedAudit (immutable deleted_workspaces record), nodeOp (<= 1 pending op/node).
 *   - Explicit nodeLock modeling strict lock hierarchy:
 *       0 locks for pin/unpin, <= 1 lock for single-node ops, strict src -> new (2 locks)
 *       for CreateFromWs / CreateFromSnap referencing a live source workspace,
 *       zero child -> parent acquisition paths.
 *
 * Host base commit modeling:
 *   `NoSnap` ("none") is the implicit immutable host commit anchor / ref-absent sentinel
 *   outside `Snaps`. `Snaps = {s1, s2, s3}` are model values (reusable MetaFS commit IDs).
 *   - `CreateHost*` allocates a base commit `c \in Snaps` with `gitCommitParent[c] = NoSnap`,
 *     `gitCommitNode[c] = n` so GitGcPruneUnreachable genuinely
 *     exercises base-root survival (clean reuse of immutable host commit `0` is strictly
 *     easier because host refs outside `refs/metafs/` never prune `0`).
 *   - Clean `CreateFromWs` / `CreateFromSnap` reuse the source commit SHA directly as
 *     `baseRef[new] = origin` (foreign `MetaFS-Node` excluded from `new`'s `snapCache`).
 *   - `born_dirty` `CreateFromWs` allocates `c \in Snaps` with `gitCommitParent[c] = origin`,
 *     `gitCommitNode[c] = new`.
 *   - Note: monotonic `MetaFS-Seq` (`next_seq += 1`) is a single-node counter orthogonal
 *     to cross-node reachability and is abstracted out; `RebuildCacheFromGit` verifies
 *     `MetaFS-Node` + `baseRef[n]` stopping-condition cache reconstruction directly.
 *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    Nodes,      \* e.g. {n1, n2} (model values)
    Names,      \* e.g. {nm1, nm2} (model values)
    Snaps,      \* e.g. {s1, s2, s3} (model values; NoSnap = host root / absent)
    Pins,       \* e.g. {p1} (model values)
    Workers     \* e.g. {w1, w2} (model values)

NodeStates == {"absent", "creating", "ready", "deleting", "corrupted"}
OpTypes == {"none", "create_host", "create_ws", "create_snap", "snap", "restore", "restore_ext", "rm"}
OpStatuses == {"none", "pending", "needs_doctor"}
NoSnap == "none"

WorkerPhases == {
    "idle",
    "create_host_reserved", "create_host_ref_written",
    "ws_src_locked", "ws_reserved", "ws_ref_written",
    "snap_pin_reserved", "snap_pin_ref_written",
    "snap_begun", "snap_div_begun", "snap_branch_written",
    "snap_head_written", "snap_div_head_written",
    "restore_int_begun",
    "restore_ext_begun", "restore_ext_ref_written",
    "rm_deleting", "rm_refs_deleted"
}

NoOp == [
    status |-> "none",
    opType |-> "none",
    alive |-> FALSE,
    worker |-> "none",
    targetSnap |-> NoSnap,
    parentSnap |-> NoSnap,
    expectedOldHead |-> NoSnap,
    branchSnap |-> NoSnap,
    prevCursorRef |-> NoSnap
]

IdleWorker == [
    phase |-> "idle",
    node |-> "none",
    srcNode |-> "none"
]

VARIABLES
    \* Git object store (source of truth)
    gitCommitLive,
    gitCommitParent,
    gitCommitNode,
    \* Git survival Roots under refs/metafs/
    baseRef,
    headRef,
    branchRefs,
    cursorRef,
    cursorNextRef,
    userPins,
    \* SQLite state (user_version = 4)
    nodeState,
    nodeName,
    nodeOriginSha,
    nodeCursor,
    snapCache,
    nodeCacheIntact,
    hasDeletedAudit,
    nodeOp,
    \* Runtime coordination & verification auxiliary
    nodeLock,
    workerState,
    lastTransitionValid

vars == <<
    gitCommitLive, gitCommitParent, gitCommitNode,
    baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
    nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact,
    hasDeletedAudit, nodeOp,
    nodeLock, workerState, lastTransitionValid
>>

Symmetry ==
    { pW @@ pN @@ pS @@ pNm :
      pW \in Permutations(Workers),
      pN \in Permutations(Nodes),
      pS \in Permutations(Snaps),
      pNm \in Permutations(Names) }

\* Exclude ONLY write-only deleted-audit history bit from TLC fingerprinting;
\* hasDeletedAudit is still updated on RmComplete/DoctorRepairRmFinish and
\* checked inside CheckTransitions on every state transition.
StateView == <<
    gitCommitLive, gitCommitParent, gitCommitNode,
    baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
    nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact,
    nodeOp, nodeLock, workerState, lastTransitionValid
>>

-----------------------------------------------------------------------------
(* Helpers: Git DAG reachability, Roots, rebuild, and resource selection *)

RECURSIVE AncestorsBounded(_, _)
AncestorsBounded(c, depth) ==
    IF c = NoSnap \/ ~gitCommitLive[c] THEN {}
    ELSE IF depth = 0 THEN {c}
    ELSE {c} \cup AncestorsBounded(gitCommitParent[c], depth - 1)

AncestorsOrSelf(tip) == AncestorsBounded(tip, Cardinality(Snaps))

NodeCoreTips(n) ==
    ({baseRef[n], headRef[n]} \cup branchRefs[n]) \ {NoSnap}

NodeAllTips(n) ==
    NodeCoreTips(n)
    \cup (IF cursorRef[n] = NoSnap THEN {} ELSE {cursorRef[n]})
    \cup (IF cursorNextRef[n] = NoSnap THEN {} ELSE {cursorNextRef[n]})

AllRootTips ==
    (UNION {NodeAllTips(n) : n \in Nodes})
    \cup {userPins[p] : p \in {q \in Pins : userPins[q] # NoSnap}}

ReachableFromNodeCoreRoots(n) ==
    UNION {AncestorsOrSelf(tip) : tip \in NodeCoreTips(n)}

ReachableFromNodeAllRoots(n) ==
    UNION {AncestorsOrSelf(tip) : tip \in NodeAllTips(n)}

ReachableFromAllRoots ==
    UNION {AncestorsOrSelf(tip) : tip \in AllRootTips}

CoveredByNodeCoreRefs(n, c) ==
    c \in ReachableFromNodeCoreRoots(n)

CoveredByNodeAllRefs(n, c) ==
    c \in ReachableFromNodeAllRoots(n)

\* Explicit `sys doctor --rebuild-cache` walk stopping at baseRef[n] inclusive,
\* matching MetaFS-Node == n (monotonic MetaFS-Seq is abstracted out).
RECURSIVE WalkToBaseBounded(_, _, _)
WalkToBaseBounded(c, base, depth) ==
    IF c = NoSnap \/ ~gitCommitLive[c] THEN {}
    ELSE IF c = base THEN {c}
    ELSE IF depth = 0 THEN {c}
    ELSE {c} \cup WalkToBaseBounded(gitCommitParent[c], base, depth - 1)

RebuildCacheFromGit(n) ==
    LET walked == UNION {WalkToBaseBounded(tip, baseRef[n], Cardinality(Snaps)) : tip \in NodeCoreTips(n)}
    IN {c \in walked : gitCommitLive[c] /\ gitCommitNode[c] = n}

\* Commits protected from adversarial `git gc --prune=now`:
\* reachable from ANY Root, OR the target commit of an ALIVE in-flight op.
\* Crashed uncommitted op targets are intentionally NOT protected so GC can prune them.
LiveInFlightTarget(c) ==
    \E n \in Nodes :
        /\ nodeOp[n].status = "pending"
        /\ nodeOp[n].alive
        /\ nodeOp[n].opType \in {"create_host", "create_ws", "snap"}
        /\ nodeOp[n].targetSnap = c

IsCommitProtected(c) ==
    c \in ReachableFromAllRoots \/ LiveInFlightTarget(c)

IsUnusedSnap(c) ==
    /\ ~gitCommitLive[c]
    /\ \A p \in Pins : userPins[p] # c
    /\ \A n \in Nodes :
        /\ baseRef[n] # c
        /\ headRef[n] # c
        /\ c \notin branchRefs[n]
        /\ cursorRef[n] # c
        /\ cursorNextRef[n] # c
        /\ nodeOriginSha[n] # c
        /\ nodeCursor[n] # c
        /\ c \notin snapCache[n]
        /\ nodeOp[n].targetSnap # c
        /\ nodeOp[n].parentSnap # c
        /\ nodeOp[n].expectedOldHead # c
        /\ nodeOp[n].branchSnap # c
        /\ nodeOp[n].prevCursorRef # c

NameIsActive(nm) ==
    \E m \in Nodes : nodeState[m] # "absent" /\ nodeName[m] = nm

\* Real MetaFS assigns globally unique node_ids (never reused while commits carry that MetaFS-Node).
NodeIdUnusedInGit(n) ==
    \A c \in Snaps : gitCommitLive[c] => gitCommitNode[c] # n

DeadOp(n) ==
    \/ (nodeOp[n].status = "pending" /\ ~nodeOp[n].alive)
    \/ nodeOp[n].status = "needs_doctor"

LocksHeldBy(w) ==
    {n \in Nodes : nodeLock[n] = w}

ReleaseWorkerLocks(w) ==
    [n \in Nodes |-> IF nodeLock[n] = w THEN "none" ELSE nodeLock[n]]

\* V2 tombstone-free 4 live states + absent (zero `pruned` state, zero `--force` shortcuts).
LegalNodeStep(old, new) ==
    \/ old = new
    \/ (old = "absent" /\ new = "creating")
    \/ (old = "creating" /\ new \in {"ready", "corrupted"})
    \/ (old = "ready" /\ new \in {"deleting", "corrupted"})
    \/ (old = "corrupted" /\ new = "deleting")
    \/ (old = "deleting" /\ new \in {"absent", "corrupted"})

CheckTransitions(newNodeState, newHasDeletedAudit) ==
    \A n \in Nodes :
        /\ LegalNodeStep(nodeState[n], newNodeState[n])
        /\ (hasDeletedAudit[n] => newHasDeletedAudit[n])
        /\ ((nodeState[n] = "deleting" /\ newNodeState[n] = "absent") => newHasDeletedAudit[n])

-----------------------------------------------------------------------------
(* Initial State *)

Init ==
    /\ gitCommitLive = [c \in Snaps |-> FALSE]
    /\ gitCommitParent = [c \in Snaps |-> NoSnap]
    /\ gitCommitNode = [c \in Snaps |-> "none"]
    /\ baseRef = [n \in Nodes |-> NoSnap]
    /\ headRef = [n \in Nodes |-> NoSnap]
    /\ branchRefs = [n \in Nodes |-> {}]
    /\ cursorRef = [n \in Nodes |-> NoSnap]
    /\ cursorNextRef = [n \in Nodes |-> NoSnap]
    /\ userPins = [p \in Pins |-> NoSnap]
    /\ nodeState = [n \in Nodes |-> "absent"]
    /\ nodeName = [n \in Nodes |-> "none"]
    /\ nodeOriginSha = [n \in Nodes |-> NoSnap]
    /\ nodeCursor = [n \in Nodes |-> NoSnap]
    /\ snapCache = [n \in Nodes |-> {}]
    /\ nodeCacheIntact = [n \in Nodes |-> TRUE]
    /\ hasDeletedAudit = [n \in Nodes |-> FALSE]
    /\ nodeOp = [n \in Nodes |-> NoOp]
    /\ nodeLock = [n \in Nodes |-> "none"]
    /\ workerState = [w \in Workers |-> IdleWorker]
    /\ lastTransitionValid = TRUE

-----------------------------------------------------------------------------
(* CREATE HOST: 1 lock (new), absent -> creating -> ready | corrupted *)

CreateHostReserve(w, n, nm, c) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "absent"
    /\ nodeOp[n].status = "none"
    /\ nodeLock[n] = "none"
    /\ NodeIdUnusedInGit(n)
    /\ ~NameIsActive(nm)
    /\ IsUnusedSnap(c)
    /\ LET newState == [nodeState EXCEPT ![n] = "creating"]
       IN
       /\ gitCommitLive' = [gitCommitLive EXCEPT ![c] = TRUE]
       /\ gitCommitParent' = [gitCommitParent EXCEPT ![c] = NoSnap]
       /\ gitCommitNode' = [gitCommitNode EXCEPT ![c] = n]
       /\ nodeState' = newState
       /\ nodeName' = [nodeName EXCEPT ![n] = nm]
       /\ nodeOriginSha' = [nodeOriginSha EXCEPT ![n] = NoSnap]
       /\ nodeCursor' = [nodeCursor EXCEPT ![n] = NoSnap]
       /\ snapCache' = [snapCache EXCEPT ![n] = {}]
       /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![n] = TRUE]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "pending", !.opType = "create_host",
                          !.alive = TRUE, !.worker = w,
                          !.targetSnap = c, !.parentSnap = NoSnap]]
       /\ nodeLock' = [nodeLock EXCEPT ![n] = w]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "create_host_reserved", node |-> n, srcNode |-> "none"]]
       /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins, hasDeletedAudit>>

CreateHostWriteBaseRef(w) ==
    /\ workerState[w].phase = "create_host_reserved"
    /\ LET n == workerState[w].node
           c == nodeOp[n].targetSnap
       IN
       /\ gitCommitLive[c]
       /\ baseRef' = [baseRef EXCEPT ![n] = c]
       /\ workerState' = [workerState EXCEPT ![w].phase = "create_host_ref_written"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeOp, nodeLock>>

CreateHostCommitReady(w) ==
    /\ workerState[w].phase = "create_host_ref_written"
    /\ LET n == workerState[w].node
           c == nodeOp[n].targetSnap
           newState == [nodeState EXCEPT ![n] = "ready"]
       IN
       /\ baseRef[n] = c
       /\ nodeState' = newState
       /\ nodeCursor' = [nodeCursor EXCEPT ![n] = c]
       /\ snapCache' = [snapCache EXCEPT ![n] = {c}]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeName, nodeOriginSha, nodeCacheIntact, hasDeletedAudit>>

CreateHostAbortClean(w) ==
    /\ workerState[w].phase \in {"create_host_reserved", "create_host_ref_written"}
    /\ LET n == workerState[w].node
           c == nodeOp[n].targetSnap
           newState == [nodeState EXCEPT ![n] = "corrupted"]
       IN
       /\ baseRef' = IF baseRef[n] = c THEN [baseRef EXCEPT ![n] = NoSnap] ELSE baseRef
       /\ nodeState' = newState
       /\ nodeCursor' = [nodeCursor EXCEPT ![n] = NoSnap]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeName, nodeOriginSha, snapCache, nodeCacheIntact, hasDeletedAudit>>

-----------------------------------------------------------------------------
(* CREATE FROM WS: strict 2-lock hierarchy NodeLock(src) -> NodeLock(new),
 * optional auto-snap on live src, plus clean and born_dirty paths. *)

CreateFromWsLockSrc(w, src) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[src] = "ready"
    /\ nodeOp[src].status = "none"
    /\ nodeLock[src] = "none"
    /\ nodeCursor[src] # NoSnap
    /\ \E new \in Nodes :
        /\ new # src
        /\ nodeState[new] = "absent"
        /\ nodeOp[new].status = "none"
        /\ nodeLock[new] = "none"
        /\ NodeIdUnusedInGit(new)
    /\ \E nm \in Names : ~NameIsActive(nm)
    /\ nodeLock' = [nodeLock EXCEPT ![src] = w]
    /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "ws_src_locked", node |-> "none", srcNode |-> src]]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeOp>>

CreateFromWsAutoSnapBegin(w, c) ==
    /\ workerState[w].phase = "ws_src_locked"
    /\ LET src == workerState[w].srcNode
           baseC == nodeCursor[src]
           oldH == headRef[src]
           isDiv == oldH # NoSnap /\ baseC # oldH
           brC == IF isDiv THEN oldH ELSE NoSnap
           nextPhase == IF isDiv THEN "snap_div_begun" ELSE "snap_begun"
       IN
       /\ nodeState[src] = "ready"
       /\ nodeOp[src].status = "none"
       /\ nodeLock[src] = w
       /\ baseC # NoSnap
       /\ \E new \in Nodes :
           /\ new # src
           /\ nodeState[new] = "absent"
           /\ nodeOp[new].status = "none"
           /\ nodeLock[new] = "none"
           /\ NodeIdUnusedInGit(new)
       /\ IsUnusedSnap(c)
       /\ gitCommitLive' = [gitCommitLive EXCEPT ![c] = TRUE]
          /\ gitCommitParent' = [gitCommitParent EXCEPT ![c] = baseC]
          /\ gitCommitNode' = [gitCommitNode EXCEPT ![c] = src]
          /\ nodeOp' = [nodeOp EXCEPT ![src] = [
                 NoOp EXCEPT !.status = "pending", !.opType = "snap",
                             !.alive = TRUE, !.worker = w,
                             !.targetSnap = c, !.parentSnap = baseC,
                             !.expectedOldHead = oldH, !.branchSnap = brC]]
          /\ workerState' = [workerState EXCEPT ![w] = [phase |-> nextPhase, node |-> src, srcNode |-> src]]
          /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeLock>>

CreateFromWsReserveClean(w, new, nm) ==
    /\ workerState[w].phase = "ws_src_locked"
    /\ LET src == workerState[w].srcNode
           origin == nodeCursor[src]
       IN
       /\ new # src
       /\ nodeState[new] = "absent"
       /\ nodeOp[new].status = "none"
       /\ nodeLock[new] = "none"
       /\ NodeIdUnusedInGit(new)
       /\ origin # NoSnap
       /\ gitCommitLive[origin]
       /\ CoveredByNodeAllRefs(src, origin)
       /\ ~NameIsActive(nm)
       /\ LET newState == [nodeState EXCEPT ![new] = "creating"]
          IN
          /\ nodeState' = newState
          /\ nodeName' = [nodeName EXCEPT ![new] = nm]
          /\ nodeOriginSha' = [nodeOriginSha EXCEPT ![new] = origin]
          /\ nodeCursor' = [nodeCursor EXCEPT ![new] = NoSnap]
          /\ snapCache' = [snapCache EXCEPT ![new] = {}]
          /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![new] = TRUE]
          /\ nodeOp' = [nodeOp EXCEPT ![new] = [
                 NoOp EXCEPT !.status = "pending", !.opType = "create_ws",
                             !.alive = TRUE, !.worker = w,
                             !.targetSnap = NoSnap, !.parentSnap = origin]]
          /\ nodeLock' = [nodeLock EXCEPT ![new] = w]
          /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "ws_reserved", node |-> new, srcNode |-> src]]
          /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins, hasDeletedAudit>>

CreateFromWsReserveBornDirty(w, new, nm, c) ==
    /\ workerState[w].phase = "ws_src_locked"
    /\ LET src == workerState[w].srcNode
           origin == nodeCursor[src]
       IN
       /\ new # src
       /\ nodeState[new] = "absent"
       /\ nodeOp[new].status = "none"
       /\ nodeLock[new] = "none"
       /\ NodeIdUnusedInGit(new)
       /\ origin # NoSnap
       /\ gitCommitLive[origin]
       /\ CoveredByNodeAllRefs(src, origin)
       /\ ~NameIsActive(nm)
       /\ IsUnusedSnap(c)
       /\ LET newState == [nodeState EXCEPT ![new] = "creating"]
          IN
          /\ gitCommitLive' = [gitCommitLive EXCEPT ![c] = TRUE]
          /\ gitCommitParent' = [gitCommitParent EXCEPT ![c] = origin]
          /\ gitCommitNode' = [gitCommitNode EXCEPT ![c] = new]
          /\ nodeState' = newState
          /\ nodeName' = [nodeName EXCEPT ![new] = nm]
          /\ nodeOriginSha' = [nodeOriginSha EXCEPT ![new] = origin]
          /\ nodeCursor' = [nodeCursor EXCEPT ![new] = NoSnap]
          /\ snapCache' = [snapCache EXCEPT ![new] = {}]
          /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![new] = TRUE]
          /\ nodeOp' = [nodeOp EXCEPT ![new] = [
                 NoOp EXCEPT !.status = "pending", !.opType = "create_ws",
                             !.alive = TRUE, !.worker = w,
                             !.targetSnap = c, !.parentSnap = origin]]
          /\ nodeLock' = [nodeLock EXCEPT ![new] = w]
          /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "ws_reserved", node |-> new, srcNode |-> src]]
          /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins, hasDeletedAudit>>

CreateFromWsAbortSrc(w) ==
    /\ workerState[w].phase = "ws_src_locked"
    /\ LET src == workerState[w].srcNode IN
       /\ nodeLock' = [nodeLock EXCEPT ![src] = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeOp>>

CreateFromWsWriteBaseRef(w) ==
    /\ workerState[w].phase = "ws_reserved"
    /\ LET new == workerState[w].node
           t == nodeOp[new].targetSnap
           origin == nodeOp[new].parentSnap
           b == IF t # NoSnap THEN t ELSE origin
       IN
       /\ gitCommitLive[b]
       /\ baseRef' = [baseRef EXCEPT ![new] = b]
       /\ workerState' = [workerState EXCEPT ![w].phase = "ws_ref_written"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeOp, nodeLock>>

CreateFromWsCommitReady(w) ==
    /\ workerState[w].phase = "ws_ref_written"
    /\ LET new == workerState[w].node
           src == workerState[w].srcNode
           t == nodeOp[new].targetSnap
           origin == nodeOp[new].parentSnap
           b == IF t # NoSnap THEN t ELSE origin
           newState == [nodeState EXCEPT ![new] = "ready"]
       IN
       /\ baseRef[new] = b
       /\ nodeState' = newState
       /\ nodeCursor' = [nodeCursor EXCEPT ![new] = b]
       /\ snapCache' = IF t # NoSnap THEN [snapCache EXCEPT ![new] = {t}] ELSE snapCache
       /\ nodeOp' = [nodeOp EXCEPT ![new] = NoOp]
       /\ nodeLock' = [nodeLock EXCEPT ![new] = "none", ![src] = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeName, nodeOriginSha, nodeCacheIntact, hasDeletedAudit>>

CreateFromWsAbortClean(w) ==
    /\ workerState[w].phase \in {"ws_reserved", "ws_ref_written"}
    /\ LET new == workerState[w].node
           src == workerState[w].srcNode
           newState == [nodeState EXCEPT ![new] = "corrupted"]
       IN
       /\ baseRef' = [baseRef EXCEPT ![new] = NoSnap]
       /\ nodeState' = newState
       /\ nodeCursor' = [nodeCursor EXCEPT ![new] = NoSnap]
       /\ nodeOp' = [nodeOp EXCEPT ![new] = NoOp]
       /\ nodeLock' = [nodeLock EXCEPT ![new] = "none", ![src] = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeName, nodeOriginSha, snapCache, nodeCacheIntact, hasDeletedAudit>>

-----------------------------------------------------------------------------
(* CREATE FROM SNAP:
 *  - From live workspace snapshot: strict 2-lock src -> new (reuses ws_reserved -> ws_ref_written)
 *  - From userPins[p]: 1 lock (new), works even AFTER original creator workspace was rm'd! *)

CreateFromSnapWsReserve(w, new, nm, target) ==
    /\ workerState[w].phase = "ws_src_locked"
    /\ LET src == workerState[w].srcNode IN
       /\ new # src
       /\ nodeState[new] = "absent"
       /\ nodeOp[new].status = "none"
       /\ nodeLock[new] = "none"
       /\ NodeIdUnusedInGit(new)
       /\ gitCommitLive[target]
       /\ CoveredByNodeAllRefs(src, target)
       /\ ~NameIsActive(nm)
       /\ LET newState == [nodeState EXCEPT ![new] = "creating"]
          IN
          /\ nodeState' = newState
          /\ nodeName' = [nodeName EXCEPT ![new] = nm]
          /\ nodeOriginSha' = [nodeOriginSha EXCEPT ![new] = target]
          /\ nodeCursor' = [nodeCursor EXCEPT ![new] = NoSnap]
          /\ snapCache' = [snapCache EXCEPT ![new] = {}]
          /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![new] = TRUE]
          /\ nodeOp' = [nodeOp EXCEPT ![new] = [
                 NoOp EXCEPT !.status = "pending", !.opType = "create_snap",
                             !.alive = TRUE, !.worker = w,
                             !.targetSnap = NoSnap, !.parentSnap = target]]
          /\ nodeLock' = [nodeLock EXCEPT ![new] = w]
          /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "ws_reserved", node |-> new, srcNode |-> src]]
          /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins, hasDeletedAudit>>

CreateFromSnapPinReserve(w, p, new, nm) ==
    /\ workerState[w].phase = "idle"
    /\ userPins[p] # NoSnap
    /\ gitCommitLive[userPins[p]]
    /\ nodeState[new] = "absent"
    /\ nodeOp[new].status = "none"
    /\ nodeLock[new] = "none"
    /\ NodeIdUnusedInGit(new)
    /\ ~NameIsActive(nm)
    /\ LET target == userPins[p]
           newState == [nodeState EXCEPT ![new] = "creating"]
       IN
       /\ nodeState' = newState
       /\ nodeName' = [nodeName EXCEPT ![new] = nm]
       /\ nodeOriginSha' = [nodeOriginSha EXCEPT ![new] = target]
       /\ nodeCursor' = [nodeCursor EXCEPT ![new] = NoSnap]
       /\ snapCache' = [snapCache EXCEPT ![new] = {}]
       /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![new] = TRUE]
       /\ nodeOp' = [nodeOp EXCEPT ![new] = [
              NoOp EXCEPT !.status = "pending", !.opType = "create_snap",
                          !.alive = TRUE, !.worker = w,
                          !.targetSnap = NoSnap, !.parentSnap = target]]
       /\ nodeLock' = [nodeLock EXCEPT ![new] = w]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "snap_pin_reserved", node |-> new, srcNode |-> "none"]]
       /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins, hasDeletedAudit>>

CreateFromSnapPinWriteBaseRef(w) ==
    /\ workerState[w].phase = "snap_pin_reserved"
    /\ LET new == workerState[w].node
           target == nodeOp[new].parentSnap
       IN
       /\ gitCommitLive[target]
       /\ target \in ReachableFromAllRoots
       /\ baseRef' = [baseRef EXCEPT ![new] = target]
       /\ workerState' = [workerState EXCEPT ![w].phase = "snap_pin_ref_written"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeOp, nodeLock>>

CreateFromSnapPinCommitReady(w) ==
    /\ workerState[w].phase = "snap_pin_ref_written"
    /\ LET new == workerState[w].node
           target == nodeOp[new].parentSnap
           newState == [nodeState EXCEPT ![new] = "ready"]
       IN
       /\ baseRef[new] = target
       /\ nodeState' = newState
       /\ nodeCursor' = [nodeCursor EXCEPT ![new] = target]
       /\ nodeOp' = [nodeOp EXCEPT ![new] = NoOp]
       /\ nodeLock' = [nodeLock EXCEPT ![new] = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeName, nodeOriginSha, snapCache, nodeCacheIntact, hasDeletedAudit>>

CreateFromSnapPinAbortClean(w) ==
    /\ workerState[w].phase \in {"snap_pin_reserved", "snap_pin_ref_written"}
    /\ LET new == workerState[w].node
           newState == [nodeState EXCEPT ![new] = "corrupted"]
       IN
       /\ baseRef' = [baseRef EXCEPT ![new] = NoSnap]
       /\ nodeState' = newState
       /\ nodeCursor' = [nodeCursor EXCEPT ![new] = NoSnap]
       /\ nodeOp' = [nodeOp EXCEPT ![new] = NoOp]
       /\ nodeLock' = [nodeLock EXCEPT ![new] = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeName, nodeOriginSha, snapCache, nodeCacheIntact, hasDeletedAudit>>

-----------------------------------------------------------------------------
(* SNAP: 1 lock, linear headRef CAS advance vs divergent branchRefs-before-headRef *)

SnapBeginLinear(w, n, c) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "ready"
    /\ nodeOp[n].status = "none"
    /\ nodeLock[n] = "none"
    /\ nodeCursor[n] # NoSnap
    /\ (headRef[n] = NoSnap \/ nodeCursor[n] = headRef[n])
    /\ IsUnusedSnap(c)
    /\ LET baseC == nodeCursor[n]
           oldH == headRef[n]
       IN
       /\ gitCommitLive' = [gitCommitLive EXCEPT ![c] = TRUE]
       /\ gitCommitParent' = [gitCommitParent EXCEPT ![c] = baseC]
       /\ gitCommitNode' = [gitCommitNode EXCEPT ![c] = n]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "pending", !.opType = "snap",
                          !.alive = TRUE, !.worker = w,
                          !.targetSnap = c, !.parentSnap = baseC,
                          !.expectedOldHead = oldH, !.branchSnap = NoSnap]]
       /\ nodeLock' = [nodeLock EXCEPT ![n] = w]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "snap_begun", node |-> n, srcNode |-> "none"]]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit>>

SnapBeginDivergent(w, n, c) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "ready"
    /\ nodeOp[n].status = "none"
    /\ nodeLock[n] = "none"
    /\ nodeCursor[n] # NoSnap
    /\ headRef[n] # NoSnap
    /\ nodeCursor[n] # headRef[n]
    /\ IsUnusedSnap(c)
    /\ LET baseC == nodeCursor[n]
           oldH == headRef[n]
       IN
       /\ gitCommitLive' = [gitCommitLive EXCEPT ![c] = TRUE]
       /\ gitCommitParent' = [gitCommitParent EXCEPT ![c] = baseC]
       /\ gitCommitNode' = [gitCommitNode EXCEPT ![c] = n]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "pending", !.opType = "snap",
                          !.alive = TRUE, !.worker = w,
                          !.targetSnap = c, !.parentSnap = baseC,
                          !.expectedOldHead = oldH, !.branchSnap = oldH]]
       /\ nodeLock' = [nodeLock EXCEPT ![n] = w]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "snap_div_begun", node |-> n, srcNode |-> "none"]]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit>>

SnapWriteBranchRef(w) ==
    /\ workerState[w].phase = "snap_div_begun"
    /\ LET n == workerState[w].node
           brC == nodeOp[n].branchSnap
       IN
       /\ brC # NoSnap
       /\ gitCommitLive[brC]
       /\ branchRefs' = [branchRefs EXCEPT ![n] = @ \cup {brC}]
       /\ workerState' = [workerState EXCEPT ![w].phase = "snap_branch_written"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeOp, nodeLock>>

SnapAdvanceHeadRef(w) ==
    /\ workerState[w].phase \in {"snap_begun", "snap_branch_written"}
    /\ LET n == workerState[w].node
           c == nodeOp[n].targetSnap
           oldH == nodeOp[n].expectedOldHead
           brC == nodeOp[n].branchSnap
           nextPhase == IF brC # NoSnap THEN "snap_div_head_written" ELSE "snap_head_written"
       IN
       /\ headRef[n] = oldH
       /\ gitCommitLive[c]
       /\ (brC # NoSnap => brC \in branchRefs[n])
       /\ headRef' = [headRef EXCEPT ![n] = c]
       /\ workerState' = [workerState EXCEPT ![w].phase = nextPhase]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeOp, nodeLock>>

SnapCommitLinear(w) ==
    /\ workerState[w].phase = "snap_head_written"
    /\ LET n == workerState[w].node
           src == workerState[w].srcNode
           c == nodeOp[n].targetSnap
       IN
       /\ nodeOp[n].branchSnap = NoSnap
       /\ headRef[n] = c
       /\ nodeCursor' = [nodeCursor EXCEPT ![n] = c]
       /\ cursorRef' = [cursorRef EXCEPT ![n] = NoSnap]  \* Covered now by headRef[n] = c
       /\ snapCache' = [snapCache EXCEPT ![n] = @ \cup {c}]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ IF src # "none"
          THEN /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "ws_src_locked", node |-> "none", srcNode |-> src]]
               /\ UNCHANGED nodeLock
          ELSE /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"]
               /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCacheIntact, hasDeletedAudit>>

SnapCommitDivergent(w) ==
    /\ workerState[w].phase = "snap_div_head_written"
    /\ LET n == workerState[w].node
           src == workerState[w].srcNode
           c == nodeOp[n].targetSnap
           brC == nodeOp[n].branchSnap
       IN
       /\ brC # NoSnap
       /\ brC \in branchRefs[n]
       /\ headRef[n] = c
       /\ nodeCursor' = [nodeCursor EXCEPT ![n] = c]
       /\ cursorRef' = [cursorRef EXCEPT ![n] = NoSnap]  \* Covered now by headRef[n] = c
       /\ snapCache' = [snapCache EXCEPT ![n] = @ \cup {c}]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ IF src # "none"
          THEN /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "ws_src_locked", node |-> "none", srcNode |-> src]]
               /\ UNCHANGED nodeLock
          ELSE /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"]
               /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCacheIntact, hasDeletedAudit>>

SnapAbortClean(w) ==
    /\ workerState[w].phase \in {"snap_begun", "snap_div_begun", "snap_branch_written"}
    /\ LET n == workerState[w].node
           brC == nodeOp[n].branchSnap
       IN
       /\ branchRefs' = IF brC # NoSnap THEN [branchRefs EXCEPT ![n] = @ \ {brC}] ELSE branchRefs
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit>>

-----------------------------------------------------------------------------
(* RESTORE: 1 lock; internal updates nodeCursor directly and clears cursorRef,
 * external writes cursorRef strictly before updating nodeCursor. *)

RestoreInternalBegin(w, n, target) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "ready"
    /\ nodeOp[n].status = "none"
    /\ nodeLock[n] = "none"
    /\ target # nodeCursor[n]
    /\ gitCommitLive[target]
    /\ CoveredByNodeCoreRefs(n, target)
    /\ nodeOp' = [nodeOp EXCEPT ![n] = [
           NoOp EXCEPT !.status = "pending", !.opType = "restore",
                       !.alive = TRUE, !.worker = w,
                       !.targetSnap = target, !.prevCursorRef = cursorRef[n]]]
    /\ nodeLock' = [nodeLock EXCEPT ![n] = w]
    /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "restore_int_begun", node |-> n, srcNode |-> "none"]]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit>>

RestoreInternalCommit(w) ==
    /\ workerState[w].phase = "restore_int_begun"
    /\ LET n == workerState[w].node
           target == nodeOp[n].targetSnap
       IN
       /\ nodeCursor' = [nodeCursor EXCEPT ![n] = target]
       /\ cursorRef' = [cursorRef EXCEPT ![n] = NoSnap]  \* Target is covered by base/head/branch
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, snapCache,
                   nodeCacheIntact, hasDeletedAudit>>

RestoreInternalAbort(w) ==
    /\ workerState[w].phase = "restore_int_begun"
    /\ LET n == workerState[w].node IN
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit>>

RestoreExternalBegin(w, n, target) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "ready"
    /\ nodeOp[n].status = "none"
    /\ nodeLock[n] = "none"
    /\ target # nodeCursor[n]
    /\ gitCommitLive[target]
    /\ target \in ReachableFromAllRoots
    /\ ~CoveredByNodeCoreRefs(n, target)
    /\ nodeOp' = [nodeOp EXCEPT ![n] = [
           NoOp EXCEPT !.status = "pending", !.opType = "restore_ext",
                       !.alive = TRUE, !.worker = w,
                       !.targetSnap = target, !.prevCursorRef = cursorRef[n]]]
    /\ nodeLock' = [nodeLock EXCEPT ![n] = w]
    /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "restore_ext_begun", node |-> n, srcNode |-> "none"]]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit>>

RestoreExternalWriteCursorRef(w) ==
    /\ workerState[w].phase = "restore_ext_begun"
    /\ LET n == workerState[w].node
           target == nodeOp[n].targetSnap
       IN
       /\ gitCommitLive[target]
       /\ target \in ReachableFromAllRoots
       \* When cursorRef[n] already protects an external cursor, stage target in cursor-next
       \* so old cursor remains rooted until nodeCursor commits atomically.
       /\ IF cursorRef[n] = NoSnap
          THEN /\ cursorRef' = [cursorRef EXCEPT ![n] = target]
               /\ UNCHANGED cursorNextRef
          ELSE /\ cursorNextRef' = [cursorNextRef EXCEPT ![n] = target]
               /\ UNCHANGED cursorRef
       /\ workerState' = [workerState EXCEPT ![w].phase = "restore_ext_ref_written"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeOp, nodeLock>>

RestoreExternalCommit(w) ==
    /\ workerState[w].phase = "restore_ext_ref_written"
    /\ LET n == workerState[w].node
           target == nodeOp[n].targetSnap
       IN
       /\ (cursorRef[n] = target \/ cursorNextRef[n] = target)
       /\ cursorRef' = [cursorRef EXCEPT ![n] = target]
       /\ cursorNextRef' = [cursorNextRef EXCEPT ![n] = NoSnap]
       /\ nodeCursor' = [nodeCursor EXCEPT ![n] = target]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, userPins,
                   nodeState, nodeName, nodeOriginSha, snapCache,
                   nodeCacheIntact, hasDeletedAudit>>

RestoreExternalAbort(w) ==
    /\ workerState[w].phase \in {"restore_ext_begun", "restore_ext_ref_written"}
    /\ LET n == workerState[w].node
           prev == nodeOp[n].prevCursorRef
       IN
       /\ cursorRef' = [cursorRef EXCEPT ![n] = prev]
       /\ cursorNextRef' = [cursorNextRef EXCEPT ![n] = NoSnap]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit>>

-----------------------------------------------------------------------------
(* PIN / UNPIN: 0 NodeLocks, pure atomic Git CAS, independent of workspace lifecycle *)

PinCreate(p, target) ==
    /\ userPins[p] = NoSnap
    /\ gitCommitLive[target]
    /\ target \in ReachableFromAllRoots
    /\ userPins' = [userPins EXCEPT ![p] = target]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeOp, nodeLock, workerState>>

PinOverwrite(p, target) ==
    /\ userPins[p] # NoSnap
    /\ userPins[p] # target
    /\ gitCommitLive[target]
    /\ target \in ReachableFromAllRoots
    /\ userPins' = [userPins EXCEPT ![p] = target]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeOp, nodeLock, workerState>>

Unpin(p) ==
    /\ userPins[p] # NoSnap
    /\ userPins' = [userPins EXCEPT ![p] = NoSnap]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeOp, nodeLock, workerState>>

-----------------------------------------------------------------------------
(* O(1) RM: acquires ONLY NodeLock(n), deletes ONLY n's own refs, zero cross-node traversal *)

RmStart(w, n) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] \in {"ready", "corrupted"}
    /\ nodeOp[n].status = "none"
    /\ nodeLock[n] = "none"
    /\ LET newState == [nodeState EXCEPT ![n] = "deleting"] IN
       /\ nodeState' = newState
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "pending", !.opType = "rm",
                          !.alive = TRUE, !.worker = w]]
       /\ nodeLock' = [nodeLock EXCEPT ![n] = w]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "rm_deleting", node |-> n, srcNode |-> "none"]]
       /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit>>

RmDeleteOwnRefs(w) ==
    /\ workerState[w].phase = "rm_deleting"
    /\ LET n == workerState[w].node IN
       /\ baseRef' = [baseRef EXCEPT ![n] = NoSnap]
       /\ headRef' = [headRef EXCEPT ![n] = NoSnap]
       /\ branchRefs' = [branchRefs EXCEPT ![n] = {}]
       /\ cursorRef' = [cursorRef EXCEPT ![n] = NoSnap]
       /\ cursorNextRef' = [cursorNextRef EXCEPT ![n] = NoSnap]
       /\ workerState' = [workerState EXCEPT ![w].phase = "rm_refs_deleted"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   userPins, nodeState, nodeName, nodeOriginSha, nodeCursor,
                   snapCache, nodeCacheIntact, hasDeletedAudit, nodeOp, nodeLock>>

RmComplete(w) ==
    /\ workerState[w].phase = "rm_refs_deleted"
    /\ LET n == workerState[w].node
           newState == [nodeState EXCEPT ![n] = "absent"]
           newAudit == [hasDeletedAudit EXCEPT ![n] = TRUE]
       IN
       /\ nodeState' = newState
       /\ nodeName' = [nodeName EXCEPT ![n] = "none"]
       /\ nodeOriginSha' = [nodeOriginSha EXCEPT ![n] = NoSnap]
       /\ nodeCursor' = [nodeCursor EXCEPT ![n] = NoSnap]
       /\ snapCache' = [snapCache EXCEPT ![n] = {}]
       /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![n] = TRUE]
       /\ hasDeletedAudit' = newAudit
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState, newAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins>>

RmFailToCorrupted(w) ==
    /\ workerState[w].phase = "rm_deleting"
    /\ \A m \in Nodes : ~DeadOp(m)
    /\ LET n == workerState[w].node
           newState == [nodeState EXCEPT ![n] = "corrupted"]
       IN
       /\ nodeState' = newState
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "needs_doctor", !.opType = "rm",
                          !.alive = FALSE, !.worker = "none"]]
       /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit>>

-----------------------------------------------------------------------------
(* ADVERSARIAL GIT GC, CRASH INJECTION & FAULT INJECTION *)

GitGcPruneUnreachable ==
    LET toPrune == {c \in Snaps : gitCommitLive[c] /\ ~IsCommitProtected(c)} IN
    /\ toPrune # {}
    /\ gitCommitLive' = [c \in Snaps |-> IF c \in toPrune THEN FALSE ELSE gitCommitLive[c]]
    /\ gitCommitParent' = [c \in Snaps |-> IF c \in toPrune THEN NoSnap ELSE gitCommitParent[c]]
    /\ gitCommitNode' = [c \in Snaps |-> IF c \in toPrune THEN "none" ELSE gitCommitNode[c]]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeOp, nodeLock, workerState>>

CrashWorker(w) ==
    /\ workerState[w].phase \notin {"idle", "ws_src_locked"}
    /\ \A m \in Nodes : ~DeadOp(m)
    /\ nodeOp' = [n \in Nodes |->
           IF nodeOp[n].status = "pending" /\ nodeOp[n].worker = w
           THEN [nodeOp[n] EXCEPT !.alive = FALSE, !.worker = "none"]
           ELSE nodeOp[n]]
    /\ nodeLock' = ReleaseWorkerLocks(w)
    /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit>>

FaultDropSnapCache(n) ==
    /\ nodeState[n] = "ready"
    /\ nodeOp[n].status = "none"
    /\ nodeLock[n] = "none"
    /\ \A m \in Nodes : nodeCacheIntact[m]
    /\ snapCache[n] # {}
    /\ snapCache' = [snapCache EXCEPT ![n] = {}]
    /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![n] = FALSE]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor,
                   hasDeletedAudit, nodeOp, nodeLock, workerState>>

FaultCorruptReadyNodeWithDeadSnap(n) ==
    /\ nodeState[n] = "ready"
    /\ DeadOp(n)
    /\ nodeOp[n].opType = "snap"
    /\ nodeOp[n].targetSnap # NoSnap
    /\ headRef[n] = nodeOp[n].targetSnap
    /\ nodeOp[n].targetSnap # nodeOp[n].expectedOldHead
    /\ LET newState == [nodeState EXCEPT ![n] = "corrupted"] IN
       /\ nodeState' = newState
       /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeOp, nodeLock, workerState>>

-----------------------------------------------------------------------------
(* DOCTOR --REPAIR / --REBUILD-CACHE *)

DoctorRebuildCacheFromGit(n) ==
    /\ nodeState[n] # "absent"
    /\ nodeOp[n].status = "none"
    /\ nodeLock[n] = "none"
    /\ ~nodeCacheIntact[n]
    /\ snapCache' = [snapCache EXCEPT ![n] = RebuildCacheFromGit(n)]
    /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![n] = TRUE]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor,
                   hasDeletedAudit, nodeOp, nodeLock, workerState>>

DoctorRepairCreateAbort(n) ==
    /\ nodeState[n] = "creating"
    /\ DeadOp(n)
    /\ nodeLock[n] = "none"
    /\ nodeOp[n].opType \in {"create_host", "create_ws", "create_snap"}
    /\ LET newState == [nodeState EXCEPT ![n] = "corrupted"] IN
       /\ baseRef' = [baseRef EXCEPT ![n] = NoSnap]
       /\ nodeState' = newState
       /\ nodeCursor' = [nodeCursor EXCEPT ![n] = NoSnap]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeName, nodeOriginSha, snapCache, nodeCacheIntact,
                   hasDeletedAudit, nodeLock, workerState>>

DoctorRepairSnapAbort(n) ==
    /\ DeadOp(n)
    /\ nodeLock[n] = "none"
    /\ nodeOp[n].opType = "snap"
    /\ headRef[n] = nodeOp[n].expectedOldHead
    /\ LET brC == nodeOp[n].branchSnap IN
       /\ branchRefs' = IF brC # NoSnap THEN [branchRefs EXCEPT ![n] = @ \ {brC}] ELSE branchRefs
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeLock, workerState>>

DoctorRepairSnapAdopt(n) ==
    /\ DeadOp(n)
    /\ nodeLock[n] = "none"
    /\ nodeOp[n].opType = "snap"
    /\ nodeState[n] = "ready"
    /\ LET c == nodeOp[n].targetSnap
           oldH == nodeOp[n].expectedOldHead
       IN
       /\ c # NoSnap
       /\ headRef[n] = c
       /\ c # oldH
       /\ gitCommitLive[c]
       /\ nodeCursor' = [nodeCursor EXCEPT ![n] = c]
       /\ cursorRef' = [cursorRef EXCEPT ![n] = NoSnap]
       /\ snapCache' = [snapCache EXCEPT ![n] = @ \cup {c}]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCacheIntact,
                   hasDeletedAudit, nodeLock, workerState>>

DoctorRepairSnapNonReadyRevert(n) ==
    /\ DeadOp(n)
    /\ nodeLock[n] = "none"
    /\ nodeOp[n].opType = "snap"
    /\ nodeState[n] # "ready"
    /\ LET c == nodeOp[n].targetSnap
           oldH == nodeOp[n].expectedOldHead
           brC == nodeOp[n].branchSnap
       IN
       /\ c # NoSnap
       /\ headRef[n] = c
       /\ c # oldH
       /\ headRef' = [headRef EXCEPT ![n] = oldH]
       /\ branchRefs' = IF brC # NoSnap THEN [branchRefs EXCEPT ![n] = @ \ {brC}] ELSE branchRefs
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, cursorRef, cursorNextRef, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeLock, workerState>>

DoctorRepairRestoreAbort(n) ==
    /\ DeadOp(n)
    /\ nodeLock[n] = "none"
    /\ nodeOp[n].opType \in {"restore", "restore_ext"}
    /\ LET prev == nodeOp[n].prevCursorRef IN
       /\ cursorRef' = IF nodeOp[n].opType = "restore_ext"
                       THEN [cursorRef EXCEPT ![n] = prev]
                       ELSE cursorRef
       /\ cursorNextRef' = IF nodeOp[n].opType = "restore_ext"
                           THEN [cursorNextRef EXCEPT ![n] = NoSnap]
                           ELSE cursorNextRef
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, userPins,
                   nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeLock, workerState>>

DoctorRepairRmFinish(n) ==
    /\ nodeState[n] = "deleting"
    /\ DeadOp(n)
    /\ nodeLock[n] = "none"
    /\ nodeOp[n].opType = "rm"
    /\ LET newState == [nodeState EXCEPT ![n] = "absent"]
           newAudit == [hasDeletedAudit EXCEPT ![n] = TRUE]
       IN
       /\ baseRef' = [baseRef EXCEPT ![n] = NoSnap]
       /\ headRef' = [headRef EXCEPT ![n] = NoSnap]
       /\ branchRefs' = [branchRefs EXCEPT ![n] = {}]
       /\ cursorRef' = [cursorRef EXCEPT ![n] = NoSnap]
       /\ cursorNextRef' = [cursorNextRef EXCEPT ![n] = NoSnap]
       /\ nodeState' = newState
       /\ nodeName' = [nodeName EXCEPT ![n] = "none"]
       /\ nodeOriginSha' = [nodeOriginSha EXCEPT ![n] = NoSnap]
       /\ nodeCursor' = [nodeCursor EXCEPT ![n] = NoSnap]
       /\ snapCache' = [snapCache EXCEPT ![n] = {}]
       /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![n] = TRUE]
       /\ hasDeletedAudit' = newAudit
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = CheckTransitions(newState, newAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   userPins, nodeLock, workerState>>

DoctorMarkCorruptedAbortOp(n) ==
    /\ nodeState[n] = "corrupted"
    /\ DeadOp(n)
    /\ nodeLock[n] = "none"
    /\ nodeOp[n].opType = "rm"
    /\ LET newState == [nodeState EXCEPT ![n] = "corrupted"] IN
       /\ nodeState' = newState
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = CheckTransitions(newState, hasDeletedAudit)
    /\ UNCHANGED <<gitCommitLive, gitCommitParent, gitCommitNode,
                   baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
                   nodeName, nodeOriginSha, nodeCursor, snapCache,
                   nodeCacheIntact, hasDeletedAudit, nodeLock, workerState>>

-----------------------------------------------------------------------------
(* Next-state relation *)

Next ==
    \/ \E w \in Workers, n \in Nodes, nm \in Names, c \in Snaps : CreateHostReserve(w, n, nm, c)
    \/ \E w \in Workers : CreateHostWriteBaseRef(w)
    \/ \E w \in Workers : CreateHostCommitReady(w)
    \/ \E w \in Workers : CreateHostAbortClean(w)
    \/ \E w \in Workers, src \in Nodes : CreateFromWsLockSrc(w, src)
    \/ \E w \in Workers, c \in Snaps : CreateFromWsAutoSnapBegin(w, c)
    \/ \E w \in Workers, new \in Nodes, nm \in Names : CreateFromWsReserveClean(w, new, nm)
    \/ \E w \in Workers, new \in Nodes, nm \in Names, c \in Snaps : CreateFromWsReserveBornDirty(w, new, nm, c)
    \/ \E w \in Workers : CreateFromWsAbortSrc(w)
    \/ \E w \in Workers : CreateFromWsWriteBaseRef(w)
    \/ \E w \in Workers : CreateFromWsCommitReady(w)
    \/ \E w \in Workers : CreateFromWsAbortClean(w)
    \/ \E w \in Workers, new \in Nodes, nm \in Names, c \in Snaps : CreateFromSnapWsReserve(w, new, nm, c)
    \/ \E w \in Workers, p \in Pins, new \in Nodes, nm \in Names : CreateFromSnapPinReserve(w, p, new, nm)
    \/ \E w \in Workers : CreateFromSnapPinWriteBaseRef(w)
    \/ \E w \in Workers : CreateFromSnapPinCommitReady(w)
    \/ \E w \in Workers : CreateFromSnapPinAbortClean(w)
    \/ \E w \in Workers, n \in Nodes, c \in Snaps : SnapBeginLinear(w, n, c)
    \/ \E w \in Workers, n \in Nodes, c \in Snaps : SnapBeginDivergent(w, n, c)
    \/ \E w \in Workers : SnapWriteBranchRef(w)
    \/ \E w \in Workers : SnapAdvanceHeadRef(w)
    \/ \E w \in Workers : SnapCommitLinear(w)
    \/ \E w \in Workers : SnapCommitDivergent(w)
    \/ \E w \in Workers : SnapAbortClean(w)
    \/ \E w \in Workers, n \in Nodes, c \in Snaps : RestoreInternalBegin(w, n, c)
    \/ \E w \in Workers : RestoreInternalCommit(w)
    \/ \E w \in Workers : RestoreInternalAbort(w)
    \/ \E w \in Workers, n \in Nodes, c \in Snaps : RestoreExternalBegin(w, n, c)
    \/ \E w \in Workers : RestoreExternalWriteCursorRef(w)
    \/ \E w \in Workers : RestoreExternalCommit(w)
    \/ \E w \in Workers : RestoreExternalAbort(w)
    \/ \E p \in Pins, c \in Snaps : PinCreate(p, c)
    \/ \E p \in Pins, c \in Snaps : PinOverwrite(p, c)
    \/ \E p \in Pins : Unpin(p)
    \/ \E w \in Workers, n \in Nodes : RmStart(w, n)
    \/ \E w \in Workers : RmDeleteOwnRefs(w)
    \/ \E w \in Workers : RmComplete(w)
    \/ \E w \in Workers : RmFailToCorrupted(w)
    \/ GitGcPruneUnreachable
    \/ \E w \in Workers : CrashWorker(w)
    \/ \E n \in Nodes : FaultDropSnapCache(n)
    \/ \E n \in Nodes : FaultCorruptReadyNodeWithDeadSnap(n)
    \/ \E n \in Nodes : DoctorRebuildCacheFromGit(n)
    \/ \E n \in Nodes : DoctorRepairCreateAbort(n)
    \/ \E n \in Nodes : DoctorRepairSnapAbort(n)
    \/ \E n \in Nodes : DoctorRepairSnapAdopt(n)
    \/ \E n \in Nodes : DoctorRepairSnapNonReadyRevert(n)
    \/ \E n \in Nodes : DoctorRepairRestoreAbort(n)
    \/ \E n \in Nodes : DoctorRepairRmFinish(n)
    \/ \E n \in Nodes : DoctorMarkCorruptedAbortOp(n)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* 14 Safety Invariants *)

TypeOK ==
    /\ gitCommitLive \in [Snaps -> BOOLEAN]
    /\ gitCommitParent \in [Snaps -> Snaps \cup {NoSnap}]
    /\ gitCommitNode \in [Snaps -> Nodes \cup {"none"}]
    /\ baseRef \in [Nodes -> Snaps \cup {NoSnap}]
    /\ headRef \in [Nodes -> Snaps \cup {NoSnap}]
    /\ branchRefs \in [Nodes -> SUBSET Snaps]
    /\ cursorRef \in [Nodes -> Snaps \cup {NoSnap}]
    /\ cursorNextRef \in [Nodes -> Snaps \cup {NoSnap}]
    /\ userPins \in [Pins -> Snaps \cup {NoSnap}]
    /\ nodeState \in [Nodes -> NodeStates]
    /\ nodeName \in [Nodes -> Names \cup {"none"}]
    /\ nodeOriginSha \in [Nodes -> Snaps \cup {NoSnap}]
    /\ nodeCursor \in [Nodes -> Snaps \cup {NoSnap}]
    /\ snapCache \in [Nodes -> SUBSET Snaps]
    /\ nodeCacheIntact \in [Nodes -> BOOLEAN]
    /\ hasDeletedAudit \in [Nodes -> BOOLEAN]
    /\ nodeOp \in [Nodes -> [
           status : OpStatuses,
           opType : OpTypes,
           alive : BOOLEAN,
           worker : Workers \cup {"none"},
           targetSnap : Snaps \cup {NoSnap},
           parentSnap : Snaps \cup {NoSnap},
           expectedOldHead : Snaps \cup {NoSnap},
           branchSnap : Snaps \cup {NoSnap},
           prevCursorRef : Snaps \cup {NoSnap}]]
    /\ nodeLock \in [Nodes -> Workers \cup {"none"}]
    /\ workerState \in [Workers -> [
           phase : WorkerPhases,
           node : Nodes \cup {"none"},
           srcNode : Nodes \cup {"none"}]]
    /\ lastTransitionValid \in BOOLEAN

ValidNodeTransitions == lastTransitionValid

NoActiveNameCollision ==
    \A n1, n2 \in Nodes :
        (n1 # n2 /\ nodeState[n1] # "absent" /\ nodeState[n2] # "absent")
            => nodeName[n1] # nodeName[n2]

SinglePendingOpPerNode ==
    /\ \A n \in Nodes :
        (nodeOp[n].status = "pending" /\ nodeOp[n].alive)
            => /\ nodeOp[n].worker \in Workers
               /\ workerState[nodeOp[n].worker].phase # "idle"
               /\ (workerState[nodeOp[n].worker].node = n \/ workerState[nodeOp[n].worker].srcNode = n)
    /\ \A w1, w2 \in Workers :
        (w1 # w2 /\ workerState[w1].phase # "idle" /\ workerState[w2].phase # "idle")
            => LocksHeldBy(w1) \cap LocksHeldBy(w2) = {}

LockHierarchyDeadlockFree ==
    \A w \in Workers :
        /\ Cardinality(LocksHeldBy(w)) <= 2
        /\ (workerState[w].phase = "idle") => (LocksHeldBy(w) = {})
        /\ (workerState[w].srcNode = "none") => (Cardinality(LocksHeldBy(w)) <= 1)
        /\ (workerState[w].srcNode # "none") =>
            /\ nodeLock[workerState[w].srcNode] = w
            /\ nodeState[workerState[w].srcNode] = "ready"
            /\ (workerState[w].phase \in {"ws_reserved", "ws_ref_written"}) =>
                /\ workerState[w].node \in Nodes
                /\ workerState[w].node # workerState[w].srcNode
                /\ nodeLock[workerState[w].node] = w
                /\ nodeState[workerState[w].node] = "creating"
            /\ (workerState[w].phase \in {"snap_begun", "snap_div_begun", "snap_branch_written",
                                          "snap_head_written", "snap_div_head_written"}) =>
                /\ workerState[w].node = workerState[w].srcNode
                /\ Cardinality(LocksHeldBy(w)) = 1
        /\ \A n \in Nodes :
            (nodeOp[n].status = "pending" /\ nodeOp[n].alive /\ nodeOp[n].worker = w)
                => nodeLock[n] = w

LiveWorkspaceBaseReachable ==
    \A n \in Nodes :
        nodeState[n] = "ready" =>
            /\ baseRef[n] \in Snaps
            /\ gitCommitLive[baseRef[n]]
            /\ baseRef[n] \in ReachableFromAllRoots
            /\ (nodeOriginSha[n] # NoSnap =>
                (gitCommitLive[nodeOriginSha[n]] /\ nodeOriginSha[n] \in ReachableFromAllRoots))

LiveWorkspaceCursorReachable ==
    \A n \in Nodes :
        nodeState[n] = "ready" =>
            /\ nodeCursor[n] \in Snaps
            /\ gitCommitLive[nodeCursor[n]]
            /\ nodeCursor[n] \in ReachableFromAllRoots
            /\ (nodeOp[n].status = "none" =>
                (CoveredByNodeCoreRefs(n, nodeCursor[n]) \/ cursorRef[n] = nodeCursor[n]))

AllRootsPointToLiveCommits ==
    /\ \A n \in Nodes :
        /\ (baseRef[n] # NoSnap => gitCommitLive[baseRef[n]])
        /\ (headRef[n] # NoSnap => gitCommitLive[headRef[n]])
        /\ (\A c \in branchRefs[n] : gitCommitLive[c])
        /\ (cursorRef[n] # NoSnap => gitCommitLive[cursorRef[n]])
        /\ (cursorNextRef[n] # NoSnap => gitCommitLive[cursorNextRef[n]])
    /\ \A p \in Pins :
        (userPins[p] # NoSnap => gitCommitLive[userPins[p]])

ReachableDagClosed ==
    \A c \in ReachableFromAllRoots :
        /\ gitCommitLive[c]
        /\ (gitCommitParent[c] # NoSnap =>
            (gitCommitLive[gitCommitParent[c]] /\ gitCommitParent[c] \in ReachableFromAllRoots))
        /\ c \notin AncestorsOrSelf(gitCommitParent[c])

DivergentHeadOnlyAfterBranch ==
    \A n \in Nodes :
        /\ (nodeOp[n].status \in {"pending", "needs_doctor"}
            /\ nodeOp[n].opType = "snap"
            /\ nodeOp[n].branchSnap # NoSnap
            /\ headRef[n] = nodeOp[n].targetSnap)
            => nodeOp[n].branchSnap \in branchRefs[n]
        /\ (headRef[n] # NoSnap /\ headRef[n] \in branchRefs[n]) =>
            (nodeOp[n].status \in {"pending", "needs_doctor"}
                /\ nodeOp[n].opType = "snap"
                /\ nodeOp[n].branchSnap = headRef[n])

NoLeakedRefsOnAbsentNode ==
    \A n \in Nodes :
        nodeState[n] = "absent" =>
            /\ baseRef[n] = NoSnap
            /\ headRef[n] = NoSnap
            /\ branchRefs[n] = {}
            /\ cursorRef[n] = NoSnap
            /\ cursorNextRef[n] = NoSnap

SnapCacheSubsetOfOwnedReachable ==
    \A n \in Nodes :
        nodeState[n] \in {"absent", "creating", "ready"} =>
            \A c \in snapCache[n] :
                /\ gitCommitLive[c]
                /\ gitCommitNode[c] = n
                /\ c \in ReachableFromNodeCoreRoots(n)

DoctorRebuildMatchesOwnedGitCommits ==
    \A n \in Nodes :
        (nodeState[n] # "absent" /\ nodeOp[n].status = "none") =>
            /\ RebuildCacheFromGit(n) =
                {c \in Snaps : gitCommitLive[c] /\ gitCommitNode[c] = n /\ c \in ReachableFromNodeCoreRoots(n)}
            /\ ((nodeState[n] \in {"creating", "ready"} /\ nodeCacheIntact[n])
                => snapCache[n] = RebuildCacheFromGit(n))

NoOpOnAbsentNode ==
    \A n \in Nodes :
        nodeState[n] = "absent" =>
            /\ nodeOp[n].status = "none"
            /\ nodeName[n] = "none"
            /\ nodeOriginSha[n] = NoSnap
            /\ nodeCursor[n] = NoSnap
            /\ snapCache[n] = {}
            /\ nodeCacheIntact[n]
            /\ nodeLock[n] = "none"

=============================================================================
