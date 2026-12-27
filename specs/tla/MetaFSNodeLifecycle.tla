------------------------ MODULE MetaFSNodeLifecycle ------------------------
(*
 * Formal TLA+ specification of MetaFS's crash-injectable lifecycle state machine
 * with Track 3 converged per-node Git ref protocol:
 *   - clone_nodes (5 persisted states + absent tombstone-purged state)
 *   - O(1) Git refs per node: immutable baseRef + single mutable headRef + on-demand
 *     pinRefs created strictly before headRef advances on rollback divergence
 *   - SQLite node_git_refs projections (dbHeadRef, dbPinRefs) updated outside/after Git CAS
 *   - op_journal (partial unique index: <= 1 pending op per node)
 *   - create / fork (live auto-ckpt & historical --at) / checkpoint (linear & divergent) /
 *     rollback / commit / rm / GC (Fast-Delete & Fast-Rewind)
 *   - crash injection at modeled non-atomic boundaries (single-leaf GC delete/rewind;
 *     bounded CkptIds={1,2,3}) + doctor --repair reconciliation
 *
 * Mirrors:
 *   src/core/root.zig       (NodeState.canTransitionTo)
 *   src/store/node.zig      (transitionNodeState, updateNodeReady)
 *   src/store/lock.zig      (beginOp, reclaimDeadPendingOp, hasRecoverableOpForNode)
 *   src/store/checkpoint.zig (upsertNodeGitRef, findCoveringRefForCheckpoint)
 *   src/store/gc.zig        (findGcRefActions, finalizeGcRefAction, tombstone guards)
 *   src/git/checkpoint.zig  (createCheckpointAtRef: pin-before-head CAS protocol)
 *   src/cli/commands.zig    (cmdCreate, cmdFork, cmdCheckpoint, cmdRollback, cmdCommit, cmdRm, cmdGc)
 *   src/cli/doctor.zig      (cmdDoctor --repair)
 *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    Nodes,      \* e.g. {"n1", "n2"} ("root" is the implicit host_root)
    Names,      \* e.g. {"a", "b"}
    CkptIds,    \* e.g. {1, 2, 3} (reusable pool of unused checkpoint IDs)
    Workers     \* e.g. {"w1", "w2"} (model values w1, w2)

NodeStates == {"absent", "creating", "ready", "pruning", "pruned", "corrupted"}
OpTypes == {"none", "create", "fork", "checkpoint", "rollback", "commit", "rm", "gc"}
OpStatuses == {"none", "pending", "needs_doctor"}
GcRefKinds == {"none", "base", "head", "pin"}
GcActions == {"none", "delete", "rewind"}
WorkerPhases == {
    "idle",
    "create_reserved", "create_ref_written",
    "fork_reserved", "fork_ref_written",
    "ckpt_begun", "ckpt_div_begun", "ckpt_pin_written",
    "ckpt_head_written", "ckpt_div_head_written",
    "rollback_begun",
    "commit_begun",
    "rm_pruning",
    "gc_del_claimed", "gc_del_exec",
    "gc_rew_claimed", "gc_rew_exec"
}

NoOp == [
    status |-> "none",
    opType |-> "none",
    alive |-> FALSE,
    worker |-> "none",
    targetCkpt |-> 0,
    parentCkpt |-> 0,
    expectedOldHead |-> 0,
    pinCkpt |-> 0,
    gcRefKind |-> "none",
    gcAction |-> "none",
    gcTarget |-> 0
]

IdleWorker == [
    phase |-> "idle",
    node |-> "none"
]

VARIABLES
    nodeState,
    nodeName,
    nodeParent,
    nodeOriginCkpt,
    nodeActiveCkpt,
    nodePrunedAt,
    ckptExists,
    ckptOwner,
    ckptParent,
    baseRef,
    headRef,
    pinRefs,
    dbHeadRef,
    dbPinRefs,
    nodeOp,
    workerState,
    lastTransitionValid

vars == <<
    nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt, nodePrunedAt,
    ckptExists, ckptOwner, ckptParent, baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs,
    nodeOp, workerState, lastTransitionValid
>>

Symmetry == Permutations(Workers)

-----------------------------------------------------------------------------
(* Helpers *)

DeadOp(n) ==
    \/ (nodeOp[n].status = "pending" /\ ~nodeOp[n].alive)
    \/ nodeOp[n].status = "needs_doctor"

(*
 * Effective parent in the Git commit graph: committed checkpoints use ckptParent[c];
 * uncommitted in-flight create/fork/checkpoint tips already carry their parent SHA
 * inside the Git commit object header before SQLite commits the row.
 *)
EffectiveParent(c) ==
    IF c = 0 THEN 0
    ELSE IF ckptExists[c] THEN ckptParent[c]
    ELSE IF \E n \in Nodes :
                /\ nodeOp[n].status \in {"pending", "needs_doctor"}
                /\ nodeOp[n].opType \in {"create", "fork", "checkpoint"}
                /\ nodeOp[n].targetCkpt = c
         THEN nodeOp[CHOOSE n \in Nodes :
                /\ nodeOp[n].status \in {"pending", "needs_doctor"}
                /\ nodeOp[n].opType \in {"create", "fork", "checkpoint"}
                /\ nodeOp[n].targetCkpt = c].parentCkpt
         ELSE 0

RECURSIVE AncestorsBounded(_, _)
AncestorsBounded(c, depth) ==
    IF c = 0 THEN {}
    ELSE IF depth = 0 THEN {c}
    ELSE {c} \cup AncestorsBounded(EffectiveParent(c), depth - 1)

AncestorsOrSelf(tip) == AncestorsBounded(tip, Cardinality(CkptIds) - 1)

NodeGitTips(n) ==
    ({baseRef[n], headRef[n]} \cup pinRefs[n]) \ {0}

OtherNodeGitTips(n, refKind, pinTip) ==
    LET b == IF refKind = "base" THEN 0 ELSE baseRef[n]
        h == IF refKind = "head" THEN 0 ELSE headRef[n]
        p == IF refKind = "pin" THEN pinRefs[n] \ {pinTip} ELSE pinRefs[n]
    IN ({b, h} \cup p) \ {0}

CoveredByNodeRefs(n, c) ==
    \E tip \in NodeGitTips(n) : c \in AncestorsOrSelf(tip)

CoveredByOtherNodeRefs(n, refKind, pinTip, c) ==
    \E tip \in OtherNodeGitTips(n, refKind, pinTip) : c \in AncestorsOrSelf(tip)

CkptReachableInGit(c) ==
    \E n \in Nodes : CoveredByNodeRefs(n, c)

IsRefTip(n, refKind, c) ==
    \/ (refKind = "base" /\ c # 0 /\ baseRef[n] = c)
    \/ (refKind = "head" /\ c # 0 /\ headRef[n] = c)
    \/ (refKind = "pin" /\ c \in pinRefs[n])

IsBeingGcDeleted(c) ==
    \E n \in Nodes :
        /\ nodeOp[n].status \in {"pending", "needs_doctor"}
        /\ nodeOp[n].opType = "gc"
        /\ nodeOp[n].targetCkpt = c

IsCheckpointPinned(c) ==
    \/ \E n \in Nodes : nodeState[n] # "absent" /\ nodeOriginCkpt[n] = c
    \/ \E ch \in CkptIds : ckptExists[ch] /\ ckptParent[ch] = c
    \/ \E n \in Nodes : nodeState[n] \notin {"absent", "pruned"} /\ nodeActiveCkpt[n] = c

IsUnusedCkpt(c) ==
    /\ ~ckptExists[c]
    /\ \A n \in Nodes :
        /\ baseRef[n] # c
        /\ headRef[n] # c
        /\ c \notin pinRefs[n]
        /\ dbHeadRef[n] # c
        /\ c \notin dbPinRefs[n]
        /\ nodeOp[n].targetCkpt # c
        /\ nodeOp[n].parentCkpt # c
        /\ nodeOp[n].expectedOldHead # c
        /\ nodeOp[n].pinCkpt # c
        /\ nodeOp[n].gcTarget # c

HasUnusedCkpt == \E c \in CkptIds : IsUnusedCkpt(c)
PickUnusedCkpt == CHOOSE c \in CkptIds : IsUnusedCkpt(c)

NameIsActive(nm) ==
    \E m \in Nodes : nodeState[m] \notin {"absent", "pruned"} /\ nodeName[m] = nm

HasFreeName == \E nm \in Names : ~NameIsActive(nm)
PickFreeName == CHOOSE nm \in Names : ~NameIsActive(nm)

HasChildNode(n) ==
    \E m \in Nodes : nodeState[m] # "absent" /\ nodeParent[m] = n

HasAnyCkpt(n) ==
    \E c \in CkptIds : ckptExists[c] /\ ckptOwner[c] = n

LegalNodeStep(old, new) ==
    \/ old = new
    \/ (old = "absent" /\ new = "creating")
    \/ (old = "creating" /\ new \in {"ready", "corrupted"})
    \/ (old = "creating" /\ new = "pruning")  \* Atomic 2-step creating -> corrupted -> pruning in cmdRm --force
    \/ (old = "ready" /\ new \in {"pruning", "corrupted"})
    \/ (old = "pruning" /\ new \in {"pruned", "corrupted"})
    \/ (old = "corrupted" /\ new = "pruning")
    \/ (old = "pruned" /\ new = "absent")     \* Tombstone purge after all guards clear

CheckTransitions(newNodeState) ==
    \A n \in Nodes : LegalNodeStep(nodeState[n], newNodeState[n])

-----------------------------------------------------------------------------
(* Initial State *)

Init ==
    /\ nodeState = [n \in Nodes |-> "absent"]
    /\ nodeName = [n \in Nodes |-> "none"]
    /\ nodeParent = [n \in Nodes |-> "none"]
    /\ nodeOriginCkpt = [n \in Nodes |-> 0]
    /\ nodeActiveCkpt = [n \in Nodes |-> 0]
    /\ nodePrunedAt = [n \in Nodes |-> FALSE]
    /\ ckptExists = [c \in CkptIds |-> FALSE]
    /\ ckptOwner = [c \in CkptIds |-> "none"]
    /\ ckptParent = [c \in CkptIds |-> 0]
    /\ baseRef = [n \in Nodes |-> 0]
    /\ headRef = [n \in Nodes |-> 0]
    /\ pinRefs = [n \in Nodes |-> {}]
    /\ dbHeadRef = [n \in Nodes |-> 0]
    /\ dbPinRefs = [n \in Nodes |-> {}]
    /\ nodeOp = [n \in Nodes |-> NoOp]
    /\ workerState = [w \in Workers |-> IdleWorker]
    /\ lastTransitionValid = TRUE

-----------------------------------------------------------------------------
(* CREATE: absent -> creating -> ready (immutable baseRef at seq=0) *)

CreateReserve(w, n) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "absent"
    /\ nodeOp[n].status = "none"
    /\ HasFreeName
    /\ HasUnusedCkpt
    /\ LET nm == PickFreeName
           c == PickUnusedCkpt
           newState == [nodeState EXCEPT ![n] = "creating"]
       IN
       /\ nodeState' = newState
       /\ nodeName' = [nodeName EXCEPT ![n] = nm]
       /\ nodeParent' = [nodeParent EXCEPT ![n] = "root"]
       /\ nodeOriginCkpt' = [nodeOriginCkpt EXCEPT ![n] = 0]
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = 0]
       /\ nodePrunedAt' = [nodePrunedAt EXCEPT ![n] = FALSE]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "pending", !.opType = "create",
                          !.alive = TRUE, !.worker = w,
                          !.targetCkpt = c, !.parentCkpt = 0]]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "create_reserved", node |-> n]]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<ckptExists, ckptOwner, ckptParent, baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

CreateWriteBaseRef(w) ==
    /\ workerState[w].phase = "create_reserved"
    /\ LET n == workerState[w].node
           c == nodeOp[n].targetCkpt
       IN
       /\ baseRef' = [baseRef EXCEPT ![n] = c]
       /\ workerState' = [workerState EXCEPT ![w].phase = "create_ref_written"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   headRef, pinRefs, dbHeadRef, dbPinRefs, nodeOp>>

CreateCommitReady(w) ==
    /\ workerState[w].phase = "create_ref_written"
    /\ LET n == workerState[w].node
           c == nodeOp[n].targetCkpt
           newState == [nodeState EXCEPT ![n] = "ready"]
       IN
       /\ baseRef[n] = c
       /\ nodeState' = newState
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = c]
       /\ ckptExists' = [ckptExists EXCEPT ![c] = TRUE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = n]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = 0]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodePrunedAt,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

CreateAbortClean(w) ==
    /\ workerState[w].phase \in {"create_reserved", "create_ref_written"}
    /\ LET n == workerState[w].node
           c == nodeOp[n].targetCkpt
           newState == [nodeState EXCEPT ![n] = "corrupted"]
       IN
       /\ baseRef' = IF baseRef[n] = c THEN [baseRef EXCEPT ![n] = 0] ELSE baseRef
       /\ nodeState' = newState
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   headRef, pinRefs, dbHeadRef, dbPinRefs>>

-----------------------------------------------------------------------------
(* FORK: live auto-checkpoint shares converged head/pin path + child reserve/write/commit *)

ForkLiveAutoCkptBegin(w, p) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[p] = "ready"
    /\ nodeOp[p].status = "none"
    /\ nodeActiveCkpt[p] # 0
    /\ HasUnusedCkpt
    /\ LET c == PickUnusedCkpt
           baseC == nodeActiveCkpt[p]
           oldH == dbHeadRef[p]
           isDiv == oldH # 0 /\ baseC # oldH
           pinC == IF isDiv THEN oldH ELSE 0
           nextPhase == IF isDiv THEN "ckpt_div_begun" ELSE "ckpt_begun"
       IN
       /\ nodeOp' = [nodeOp EXCEPT ![p] = [
              NoOp EXCEPT !.status = "pending", !.opType = "checkpoint",
                          !.alive = TRUE, !.worker = w,
                          !.targetCkpt = c, !.parentCkpt = baseC,
                          !.expectedOldHead = oldH, !.pinCkpt = pinC]]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> nextPhase, node |-> p]]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

ForkReserveLive(w, p, n) ==
    /\ workerState[w].phase = "idle"
    /\ n # p
    /\ nodeState[p] = "ready"
    /\ nodeOp[p].status = "none"
    /\ nodeActiveCkpt[p] # 0
    /\ CoveredByNodeRefs(p, nodeActiveCkpt[p])
    /\ nodeState[n] = "absent"
    /\ nodeOp[n].status = "none"
    /\ HasFreeName
    /\ HasUnusedCkpt
    /\ LET nm == PickFreeName
           c == PickUnusedCkpt
           origin == nodeActiveCkpt[p]
           newState == [nodeState EXCEPT ![n] = "creating"]
       IN
       /\ nodeState' = newState
       /\ nodeName' = [nodeName EXCEPT ![n] = nm]
       /\ nodeParent' = [nodeParent EXCEPT ![n] = p]
       /\ nodeOriginCkpt' = [nodeOriginCkpt EXCEPT ![n] = origin]
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = 0]
       /\ nodePrunedAt' = [nodePrunedAt EXCEPT ![n] = FALSE]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "pending", !.opType = "fork",
                          !.alive = TRUE, !.worker = w,
                          !.targetCkpt = c, !.parentCkpt = origin]]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "fork_reserved", node |-> n]]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<ckptExists, ckptOwner, ckptParent, baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

ForkReserveHistorical(w, p, n, origin) ==
    /\ workerState[w].phase = "idle"
    /\ n # p
    /\ nodeState[p] \in {"ready", "pruned"}
    /\ nodeOp[p].status = "none"
    /\ ckptExists[origin]
    /\ ckptOwner[origin] = p
    /\ CoveredByNodeRefs(p, origin)
    /\ nodeState[n] = "absent"
    /\ nodeOp[n].status = "none"
    /\ HasFreeName
    /\ HasUnusedCkpt
    /\ LET nm == PickFreeName
           c == PickUnusedCkpt
           newState == [nodeState EXCEPT ![n] = "creating"]
       IN
       /\ nodeState' = newState
       /\ nodeName' = [nodeName EXCEPT ![n] = nm]
       /\ nodeParent' = [nodeParent EXCEPT ![n] = p]
       /\ nodeOriginCkpt' = [nodeOriginCkpt EXCEPT ![n] = origin]
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = 0]
       /\ nodePrunedAt' = [nodePrunedAt EXCEPT ![n] = FALSE]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "pending", !.opType = "fork",
                          !.alive = TRUE, !.worker = w,
                          !.targetCkpt = c, !.parentCkpt = origin]]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "fork_reserved", node |-> n]]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<ckptExists, ckptOwner, ckptParent, baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

ForkWriteBaseRef(w) ==
    /\ workerState[w].phase = "fork_reserved"
    /\ LET n == workerState[w].node
           c == nodeOp[n].targetCkpt
       IN
       /\ baseRef' = [baseRef EXCEPT ![n] = c]
       /\ workerState' = [workerState EXCEPT ![w].phase = "fork_ref_written"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   headRef, pinRefs, dbHeadRef, dbPinRefs, nodeOp>>

ForkCommitReady(w) ==
    /\ workerState[w].phase = "fork_ref_written"
    /\ LET n == workerState[w].node
           c == nodeOp[n].targetCkpt
           origin == nodeOriginCkpt[n]
           newState == [nodeState EXCEPT ![n] = "ready"]
       IN
       /\ baseRef[n] = c
       /\ nodeState' = newState
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = c]
       /\ ckptExists' = [ckptExists EXCEPT ![c] = TRUE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = n]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = origin]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodePrunedAt,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

ForkAbortClean(w) ==
    /\ workerState[w].phase \in {"fork_reserved", "fork_ref_written"}
    /\ LET n == workerState[w].node
           c == nodeOp[n].targetCkpt
           newState == [nodeState EXCEPT ![n] = "corrupted"]
       IN
       /\ baseRef' = IF baseRef[n] = c THEN [baseRef EXCEPT ![n] = 0] ELSE baseRef
       /\ nodeState' = newState
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   headRef, pinRefs, dbHeadRef, dbPinRefs>>

-----------------------------------------------------------------------------
(* CHECKPOINT: linear CAS advance vs divergent pin-before-head CAS protocol *)

CheckpointBegin(w, n) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "ready"
    /\ nodeOp[n].status = "none"
    /\ nodeActiveCkpt[n] # 0
    /\ (dbHeadRef[n] = 0 \/ nodeActiveCkpt[n] = dbHeadRef[n])
    /\ HasUnusedCkpt
    /\ LET c == PickUnusedCkpt
           baseC == nodeActiveCkpt[n]
           oldH == dbHeadRef[n]
       IN
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "pending", !.opType = "checkpoint",
                          !.alive = TRUE, !.worker = w,
                          !.targetCkpt = c, !.parentCkpt = baseC,
                          !.expectedOldHead = oldH, !.pinCkpt = 0]]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "ckpt_begun", node |-> n]]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

CheckpointBeginDivergent(w, n) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "ready"
    /\ nodeOp[n].status = "none"
    /\ nodeActiveCkpt[n] # 0
    /\ dbHeadRef[n] # 0
    /\ nodeActiveCkpt[n] # dbHeadRef[n]
    /\ HasUnusedCkpt
    /\ LET c == PickUnusedCkpt
           baseC == nodeActiveCkpt[n]
           oldH == dbHeadRef[n]
       IN
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "pending", !.opType = "checkpoint",
                          !.alive = TRUE, !.worker = w,
                          !.targetCkpt = c, !.parentCkpt = baseC,
                          !.expectedOldHead = oldH, !.pinCkpt = oldH]]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "ckpt_div_begun", node |-> n]]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

CheckpointWritePinRef(w) ==
    /\ workerState[w].phase = "ckpt_div_begun"
    /\ LET n == workerState[w].node
           pinC == nodeOp[n].pinCkpt
       IN
       /\ pinC # 0
       /\ pinRefs' = [pinRefs EXCEPT ![n] = @ \cup {pinC}]
       /\ workerState' = [workerState EXCEPT ![w].phase = "ckpt_pin_written"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, dbHeadRef, dbPinRefs, nodeOp>>

CheckpointAdvanceHeadRef(w) ==
    /\ workerState[w].phase \in {"ckpt_begun", "ckpt_pin_written"}
    /\ LET n == workerState[w].node
           c == nodeOp[n].targetCkpt
           oldH == nodeOp[n].expectedOldHead
           pinC == nodeOp[n].pinCkpt
           nextPhase == IF pinC # 0 THEN "ckpt_div_head_written" ELSE "ckpt_head_written"
       IN
       /\ headRef[n] = oldH
       /\ (pinC # 0 => pinC \in pinRefs[n])
       /\ headRef' = [headRef EXCEPT ![n] = c]
       /\ workerState' = [workerState EXCEPT ![w].phase = nextPhase]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, pinRefs, dbHeadRef, dbPinRefs, nodeOp>>

CheckpointCommit(w) ==
    /\ workerState[w].phase = "ckpt_head_written"
    /\ LET n == workerState[w].node
           c == nodeOp[n].targetCkpt
           baseC == nodeOp[n].parentCkpt
       IN
       /\ nodeOp[n].pinCkpt = 0
       /\ headRef[n] = c
       /\ ckptExists' = [ckptExists EXCEPT ![c] = TRUE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = n]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = baseC]
       /\ dbHeadRef' = [dbHeadRef EXCEPT ![n] = c]
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = c]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodePrunedAt,
                   baseRef, headRef, pinRefs, dbPinRefs>>

CheckpointCommitDivergent(w) ==
    /\ workerState[w].phase = "ckpt_div_head_written"
    /\ LET n == workerState[w].node
           c == nodeOp[n].targetCkpt
           baseC == nodeOp[n].parentCkpt
           pinC == nodeOp[n].pinCkpt
       IN
       /\ pinC # 0
       /\ pinC \in pinRefs[n]
       /\ headRef[n] = c
       /\ ckptExists' = [ckptExists EXCEPT ![c] = TRUE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = n]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = baseC]
       /\ dbPinRefs' = [dbPinRefs EXCEPT ![n] = @ \cup {pinC}]
       /\ dbHeadRef' = [dbHeadRef EXCEPT ![n] = c]
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = c]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodePrunedAt,
                   baseRef, headRef, pinRefs>>

CheckpointAbortClean(w) ==
    /\ workerState[w].phase \in {"ckpt_begun", "ckpt_div_begun", "ckpt_pin_written"}
    /\ LET n == workerState[w].node
           pinC == nodeOp[n].pinCkpt
       IN
       /\ pinRefs' = IF pinC # 0 /\ pinC \notin dbPinRefs[n]
                     THEN [pinRefs EXCEPT ![n] = @ \ {pinC}]
                     ELSE pinRefs
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, dbHeadRef, dbPinRefs>>

-----------------------------------------------------------------------------
(* ROLLBACK & COMMIT (export) *)

RollbackBegin(w, n, target) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "ready"
    /\ nodeOp[n].status = "none"
    /\ ckptExists[target]
    /\ ckptOwner[target] = n
    /\ CoveredByNodeRefs(n, target)
    /\ target # nodeActiveCkpt[n]
    /\ nodeOp' = [nodeOp EXCEPT ![n] = [
           NoOp EXCEPT !.status = "pending", !.opType = "rollback",
                       !.alive = TRUE, !.worker = w, !.targetCkpt = target]]
    /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "rollback_begun", node |-> n]]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

RollbackCommit(w) ==
    /\ workerState[w].phase = "rollback_begun"
    /\ LET n == workerState[w].node
           target == nodeOp[n].targetCkpt
       IN
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = target]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodePrunedAt,
                   ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

RollbackAbort(w) ==
    /\ workerState[w].phase = "rollback_begun"
    /\ LET n == workerState[w].node IN
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

CommitBegin(w, n) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "ready"
    /\ nodeOp[n].status = "none"
    /\ nodeOp' = [nodeOp EXCEPT ![n] = [
           NoOp EXCEPT !.status = "pending", !.opType = "commit",
                       !.alive = TRUE, !.worker = w]]
    /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "commit_begun", node |-> n]]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

CommitCommit(w) ==
    /\ workerState[w].phase = "commit_begun"
    /\ LET n == workerState[w].node IN
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

CommitAbort(w) ==
    /\ workerState[w].phase = "commit_begun"
    /\ LET n == workerState[w].node IN
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

-----------------------------------------------------------------------------
(* RM: ready/corrupted -> pruning -> pruned, plus --force on stuck creating/pruning *)

RmStartNormal(w, n) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] \in {"ready", "corrupted"}
    /\ nodeOp[n].status = "none"
    /\ LET newState == [nodeState EXCEPT ![n] = "pruning"] IN
       /\ nodeState' = newState
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "pending", !.opType = "rm",
                          !.alive = TRUE, !.worker = w]]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "rm_pruning", node |-> n]]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

RmForceStartCreating(w, n) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "creating"
    /\ (nodeOp[n].status = "none" \/ DeadOp(n))
    /\ LET orphanC == nodeOp[n].targetCkpt
           newState == [nodeState EXCEPT ![n] = "pruning"]
       IN
       /\ nodeState' = newState
       /\ baseRef' = IF orphanC # 0 /\ ~ckptExists[orphanC] /\ baseRef[n] = orphanC
                     THEN [baseRef EXCEPT ![n] = 0]
                     ELSE baseRef
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "pending", !.opType = "rm",
                          !.alive = TRUE, !.worker = w]]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "rm_pruning", node |-> n]]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   headRef, pinRefs, dbHeadRef, dbPinRefs>>

RmForceStartPruning(w, n) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "pruning"
    /\ (nodeOp[n].status = "none" \/ DeadOp(n))
    /\ nodeOp' = [nodeOp EXCEPT ![n] = [
           NoOp EXCEPT !.status = "pending", !.opType = "rm",
                       !.alive = TRUE, !.worker = w]]
    /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "rm_pruning", node |-> n]]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

RmFailToCorrupted(w) ==
    /\ workerState[w].phase = "rm_pruning"
    /\ LET n == workerState[w].node
           newState == [nodeState EXCEPT ![n] = "corrupted"]
       IN
       /\ nodeState' = newState
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "needs_doctor", !.opType = "rm",
                          !.alive = FALSE, !.worker = "none"]]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

RmCompletePruned(w) ==
    /\ workerState[w].phase = "rm_pruning"
    /\ LET n == workerState[w].node
           newState == [nodeState EXCEPT ![n] = "pruned"]
       IN
       /\ nodeState' = newState
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = 0]
       /\ nodePrunedAt' = [nodePrunedAt EXCEPT ![n] = TRUE]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

-----------------------------------------------------------------------------
(*
 * GC: Fast-Delete & Fast-Rewind (single-leaf step to exercise every crash boundary
 * within CkptIds = {1, 2, 3}; src/store/gc.zig batches dead non-branching chains
 * inside the same finalizeGcRefAction transaction) + guarded tombstone purge.
 *)

GcClaimDeleteRef(w, n, refKind, c) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "pruned"
    /\ nodeOp[n].status = "none"
    /\ refKind \in {"base", "head", "pin"}
    /\ IsRefTip(n, refKind, c)
    /\ ckptExists[c]
    /\ ckptOwner[c] = n
    /\ ~IsCheckpointPinned(c)
    /\ LET p == ckptParent[c] IN
       /\ (IF p = 0 THEN TRUE ELSE (ckptOwner[p] # n \/ CoveredByOtherNodeRefs(n, refKind, c, p)))
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "pending", !.opType = "gc",
                          !.alive = TRUE, !.worker = w,
                          !.targetCkpt = c, !.parentCkpt = p,
                          !.gcRefKind = refKind, !.gcAction = "delete", !.gcTarget = 0]]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "gc_del_claimed", node |-> n]]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

GcExecDeleteRef(w) ==
    /\ workerState[w].phase = "gc_del_claimed"
    /\ LET n == workerState[w].node
           refKind == nodeOp[n].gcRefKind
           c == nodeOp[n].targetCkpt
       IN
       /\ baseRef' = IF refKind = "base" THEN [baseRef EXCEPT ![n] = 0] ELSE baseRef
       /\ headRef' = IF refKind = "head" THEN [headRef EXCEPT ![n] = 0] ELSE headRef
       /\ pinRefs' = IF refKind = "pin" THEN [pinRefs EXCEPT ![n] = @ \ {c}] ELSE pinRefs
       /\ workerState' = [workerState EXCEPT ![w].phase = "gc_del_exec"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   dbHeadRef, dbPinRefs, nodeOp>>

GcCommitDeleteRef(w) ==
    /\ workerState[w].phase = "gc_del_exec"
    /\ LET n == workerState[w].node
           refKind == nodeOp[n].gcRefKind
           c == nodeOp[n].targetCkpt
       IN
       /\ ~IsRefTip(n, refKind, c)
       /\ ~IsCheckpointPinned(c)
       /\ dbHeadRef' = IF refKind = "head" THEN [dbHeadRef EXCEPT ![n] = 0] ELSE dbHeadRef
       /\ dbPinRefs' = IF refKind = "pin" THEN [dbPinRefs EXCEPT ![n] = @ \ {c}] ELSE dbPinRefs
       /\ ckptExists' = [ckptExists EXCEPT ![c] = FALSE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = "none"]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = 0]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, baseRef, headRef, pinRefs>>

GcClaimRewindRef(w, n, refKind, c) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "pruned"
    /\ nodeOp[n].status = "none"
    /\ refKind \in {"head", "pin"}
    /\ IsRefTip(n, refKind, c)
    /\ ckptExists[c]
    /\ ckptOwner[c] = n
    /\ ~IsCheckpointPinned(c)
    /\ LET p == ckptParent[c] IN
       /\ (IF p = 0 THEN FALSE ELSE (ckptExists[p] /\ ckptOwner[p] = n /\ ~CoveredByOtherNodeRefs(n, refKind, c, p)))
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              NoOp EXCEPT !.status = "pending", !.opType = "gc",
                          !.alive = TRUE, !.worker = w,
                          !.targetCkpt = c, !.parentCkpt = p,
                          !.gcRefKind = refKind, !.gcAction = "rewind", !.gcTarget = p]]
       /\ workerState' = [workerState EXCEPT ![w] = [phase |-> "gc_rew_claimed", node |-> n]]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

GcExecRewindRef(w) ==
    /\ workerState[w].phase = "gc_rew_claimed"
    /\ LET n == workerState[w].node
           refKind == nodeOp[n].gcRefKind
           c == nodeOp[n].targetCkpt
           p == nodeOp[n].gcTarget
       IN
       /\ headRef' = IF refKind = "head" THEN [headRef EXCEPT ![n] = p] ELSE headRef
       /\ pinRefs' = IF refKind = "pin" THEN [pinRefs EXCEPT ![n] = (@ \ {c}) \cup {p}] ELSE pinRefs
       /\ workerState' = [workerState EXCEPT ![w].phase = "gc_rew_exec"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, dbHeadRef, dbPinRefs, nodeOp>>

GcCommitRewindRef(w) ==
    /\ workerState[w].phase = "gc_rew_exec"
    /\ LET n == workerState[w].node
           refKind == nodeOp[n].gcRefKind
           c == nodeOp[n].targetCkpt
           p == nodeOp[n].gcTarget
       IN
       /\ IsRefTip(n, refKind, p)
       /\ ~IsCheckpointPinned(c)
       /\ dbHeadRef' = IF refKind = "head" THEN [dbHeadRef EXCEPT ![n] = p] ELSE dbHeadRef
       /\ dbPinRefs' = IF refKind = "pin" THEN [dbPinRefs EXCEPT ![n] = (@ \ {c}) \cup {p}] ELSE dbPinRefs
       /\ ckptExists' = [ckptExists EXCEPT ![c] = FALSE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = "none"]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = 0]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, baseRef, headRef, pinRefs>>

GcPurgeTombstone(n) ==
    /\ nodeState[n] = "pruned"
    /\ nodeOp[n].status = "none"
    /\ ~HasChildNode(n)
    /\ ~HasAnyCkpt(n)
    /\ dbHeadRef[n] = 0
    /\ dbPinRefs[n] = {}
    /\ LET newState == [nodeState EXCEPT ![n] = "absent"] IN
       /\ nodeState' = newState
       /\ nodeName' = [nodeName EXCEPT ![n] = "none"]
       /\ nodeParent' = [nodeParent EXCEPT ![n] = "none"]
       /\ nodeOriginCkpt' = [nodeOriginCkpt EXCEPT ![n] = 0]
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = 0]
       /\ nodePrunedAt' = [nodePrunedAt EXCEPT ![n] = FALSE]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs, nodeOp, workerState>>

-----------------------------------------------------------------------------
(* CRASH INJECTION, EXTERNAL CORRUPTION FAULT & DOCTOR --REPAIR *)

CrashWorker(w) ==
    /\ workerState[w].phase # "idle"
    /\ LET n == workerState[w].node IN
       /\ nodeOp' = [nodeOp EXCEPT ![n].alive = FALSE, ![n].worker = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs>>

(*
 * Models an external fault (e.g. disk corruption or manual DB state repair) marking a
 * ready node with a dead checkpoint op as corrupted, exercising doctor's non-ready revert.
 *)
FaultCorruptReadyNodeWithDeadCkpt(n) ==
    /\ nodeState[n] = "ready"
    /\ DeadOp(n)
    /\ nodeOp[n].opType = "checkpoint"
    /\ nodeOp[n].targetCkpt # 0
    /\ headRef[n] = nodeOp[n].targetCkpt
    /\ nodeOp[n].targetCkpt # nodeOp[n].expectedOldHead
    /\ LET newState == [nodeState EXCEPT ![n] = "corrupted"] IN
       /\ nodeState' = newState
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs, nodeOp, workerState>>

DoctorRepairCheckpointAbortAndDropOrphanPin(n) ==
    /\ DeadOp(n)
    /\ nodeOp[n].opType = "checkpoint"
    /\ headRef[n] = nodeOp[n].expectedOldHead
    /\ LET pinC == nodeOp[n].pinCkpt IN
       /\ pinRefs' = IF pinC # 0 /\ pinC \notin dbPinRefs[n]
                     THEN [pinRefs EXCEPT ![n] = @ \ {pinC}]
                     ELSE pinRefs
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, dbHeadRef, dbPinRefs, workerState>>

DoctorRepairCheckpointAdopt(n) ==
    /\ DeadOp(n)
    /\ nodeOp[n].opType = "checkpoint"
    /\ nodeState[n] = "ready"
    /\ LET c == nodeOp[n].targetCkpt
           parentC == nodeOp[n].parentCkpt
           oldH == nodeOp[n].expectedOldHead
           pinC == nodeOp[n].pinCkpt
       IN
       /\ c # 0
       /\ headRef[n] = c
       /\ c # oldH
       /\ ~ckptExists[c]
       /\ ckptExists' = [ckptExists EXCEPT ![c] = TRUE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = n]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = parentC]
       /\ dbHeadRef' = [dbHeadRef EXCEPT ![n] = c]
       /\ dbPinRefs' = IF pinC # 0
                       THEN [dbPinRefs EXCEPT ![n] = @ \cup {pinC}]
                       ELSE dbPinRefs
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = c]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodePrunedAt,
                   baseRef, headRef, pinRefs, workerState>>

DoctorRepairCheckpointNonReadyRevert(n) ==
    /\ DeadOp(n)
    /\ nodeOp[n].opType = "checkpoint"
    /\ nodeState[n] # "ready"
    /\ LET c == nodeOp[n].targetCkpt
           oldH == nodeOp[n].expectedOldHead
           pinC == nodeOp[n].pinCkpt
       IN
       /\ c # 0
       /\ headRef[n] = c
       /\ c # oldH
       /\ ~ckptExists[c]
       /\ headRef' = [headRef EXCEPT ![n] = oldH]
       /\ pinRefs' = IF pinC # 0 /\ pinC \notin dbPinRefs[n]
                     THEN [pinRefs EXCEPT ![n] = @ \ {pinC}]
                     ELSE pinRefs
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, dbHeadRef, dbPinRefs, workerState>>

DoctorRepairGcFinishDelete(n) ==
    /\ DeadOp(n)
    /\ nodeOp[n].opType = "gc"
    /\ nodeOp[n].gcAction = "delete"
    /\ LET refKind == nodeOp[n].gcRefKind
           c == nodeOp[n].targetCkpt
       IN
       /\ ~IsCheckpointPinned(c)
       /\ baseRef' = IF refKind = "base" THEN [baseRef EXCEPT ![n] = 0] ELSE baseRef
       /\ headRef' = IF refKind = "head" THEN [headRef EXCEPT ![n] = 0] ELSE headRef
       /\ pinRefs' = IF refKind = "pin" THEN [pinRefs EXCEPT ![n] = @ \ {c}] ELSE pinRefs
       /\ dbHeadRef' = IF refKind = "head" THEN [dbHeadRef EXCEPT ![n] = 0] ELSE dbHeadRef
       /\ dbPinRefs' = IF refKind = "pin" THEN [dbPinRefs EXCEPT ![n] = @ \ {c}] ELSE dbPinRefs
       /\ ckptExists' = [ckptExists EXCEPT ![c] = FALSE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = "none"]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = 0]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, workerState>>

DoctorRepairGcFinishRewind(n) ==
    /\ DeadOp(n)
    /\ nodeOp[n].opType = "gc"
    /\ nodeOp[n].gcAction = "rewind"
    /\ LET refKind == nodeOp[n].gcRefKind
           c == nodeOp[n].targetCkpt
           p == nodeOp[n].gcTarget
       IN
       /\ ~IsCheckpointPinned(c)
       /\ headRef' = IF refKind = "head" THEN [headRef EXCEPT ![n] = p] ELSE headRef
       /\ pinRefs' = IF refKind = "pin" THEN [pinRefs EXCEPT ![n] = (@ \ {c}) \cup {p}] ELSE pinRefs
       /\ dbHeadRef' = IF refKind = "head" THEN [dbHeadRef EXCEPT ![n] = p] ELSE dbHeadRef
       /\ dbPinRefs' = IF refKind = "pin" THEN [dbPinRefs EXCEPT ![n] = (@ \ {c}) \cup {p}] ELSE dbPinRefs
       /\ ckptExists' = [ckptExists EXCEPT ![c] = FALSE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = "none"]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = 0]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, baseRef, workerState>>

DoctorRepairBaseDropOrphan(n) ==
    /\ DeadOp(n)
    /\ nodeOp[n].opType \in {"create", "fork"}
    /\ LET c == nodeOp[n].targetCkpt IN
       /\ baseRef' = IF c # 0 /\ ~ckptExists[c] /\ baseRef[n] = c
                     THEN [baseRef EXCEPT ![n] = 0]
                     ELSE baseRef
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   headRef, pinRefs, dbHeadRef, dbPinRefs, workerState>>

DoctorRepairSimpleAbort(n) ==
    /\ DeadOp(n)
    /\ nodeOp[n].opType \in {"rollback", "commit", "rm"}
    /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent,
                   baseRef, headRef, pinRefs, dbHeadRef, dbPinRefs, workerState>>

DoctorMarkStuckCorrupted(n) ==
    /\ nodeState[n] \in {"creating", "pruning"}
    /\ ~(nodeOp[n].status = "pending" /\ nodeOp[n].alive)
    /\ LET orphanC == nodeOp[n].targetCkpt
           newState == [nodeState EXCEPT ![n] = "corrupted"]
       IN
       /\ nodeState' = newState
       /\ baseRef' = IF nodeState[n] = "creating" /\ orphanC # 0 /\ ~ckptExists[orphanC] /\ baseRef[n] = orphanC
                     THEN [baseRef EXCEPT ![n] = 0]
                     ELSE baseRef
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt, nodePrunedAt,
                   ckptExists, ckptOwner, ckptParent,
                   headRef, pinRefs, dbHeadRef, dbPinRefs, nodeOp, workerState>>

-----------------------------------------------------------------------------
(* Next-state relation *)

Next ==
    \/ \E w \in Workers, n \in Nodes : CreateReserve(w, n)
    \/ \E w \in Workers : CreateWriteBaseRef(w)
    \/ \E w \in Workers : CreateCommitReady(w)
    \/ \E w \in Workers : CreateAbortClean(w)
    \/ \E w \in Workers, p \in Nodes : ForkLiveAutoCkptBegin(w, p)
    \/ \E w \in Workers, p \in Nodes, n \in Nodes : ForkReserveLive(w, p, n)
    \/ \E w \in Workers, p \in Nodes, n \in Nodes, c \in CkptIds : ForkReserveHistorical(w, p, n, c)
    \/ \E w \in Workers : ForkWriteBaseRef(w)
    \/ \E w \in Workers : ForkCommitReady(w)
    \/ \E w \in Workers : ForkAbortClean(w)
    \/ \E w \in Workers, n \in Nodes : CheckpointBegin(w, n)
    \/ \E w \in Workers, n \in Nodes : CheckpointBeginDivergent(w, n)
    \/ \E w \in Workers : CheckpointWritePinRef(w)
    \/ \E w \in Workers : CheckpointAdvanceHeadRef(w)
    \/ \E w \in Workers : CheckpointCommit(w)
    \/ \E w \in Workers : CheckpointCommitDivergent(w)
    \/ \E w \in Workers : CheckpointAbortClean(w)
    \/ \E w \in Workers, n \in Nodes, c \in CkptIds : RollbackBegin(w, n, c)
    \/ \E w \in Workers : RollbackCommit(w)
    \/ \E w \in Workers : RollbackAbort(w)
    \/ \E w \in Workers, n \in Nodes : CommitBegin(w, n)
    \/ \E w \in Workers : CommitCommit(w)
    \/ \E w \in Workers : CommitAbort(w)
    \/ \E w \in Workers, n \in Nodes : RmStartNormal(w, n)
    \/ \E w \in Workers, n \in Nodes : RmForceStartCreating(w, n)
    \/ \E w \in Workers, n \in Nodes : RmForceStartPruning(w, n)
    \/ \E w \in Workers : RmFailToCorrupted(w)
    \/ \E w \in Workers : RmCompletePruned(w)
    \/ \E w \in Workers, n \in Nodes, rk \in {"base", "head", "pin"}, c \in CkptIds : GcClaimDeleteRef(w, n, rk, c)
    \/ \E w \in Workers : GcExecDeleteRef(w)
    \/ \E w \in Workers : GcCommitDeleteRef(w)
    \/ \E w \in Workers, n \in Nodes, rk \in {"head", "pin"}, c \in CkptIds : GcClaimRewindRef(w, n, rk, c)
    \/ \E w \in Workers : GcExecRewindRef(w)
    \/ \E w \in Workers : GcCommitRewindRef(w)
    \/ \E n \in Nodes : GcPurgeTombstone(n)
    \/ \E w \in Workers : CrashWorker(w)
    \/ \E n \in Nodes : FaultCorruptReadyNodeWithDeadCkpt(n)
    \/ \E n \in Nodes : DoctorRepairCheckpointAbortAndDropOrphanPin(n)
    \/ \E n \in Nodes : DoctorRepairCheckpointAdopt(n)
    \/ \E n \in Nodes : DoctorRepairCheckpointNonReadyRevert(n)
    \/ \E n \in Nodes : DoctorRepairGcFinishDelete(n)
    \/ \E n \in Nodes : DoctorRepairGcFinishRewind(n)
    \/ \E n \in Nodes : DoctorRepairBaseDropOrphan(n)
    \/ \E n \in Nodes : DoctorRepairSimpleAbort(n)
    \/ \E n \in Nodes : DoctorMarkStuckCorrupted(n)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety Invariants *)

TypeOK ==
    /\ nodeState \in [Nodes -> NodeStates]
    /\ nodeName \in [Nodes -> Names \cup {"none"}]
    /\ nodeParent \in [Nodes -> Nodes \cup {"root", "none"}]
    /\ nodeOriginCkpt \in [Nodes -> CkptIds \cup {0}]
    /\ nodeActiveCkpt \in [Nodes -> CkptIds \cup {0}]
    /\ nodePrunedAt \in [Nodes -> BOOLEAN]
    /\ ckptExists \in [CkptIds -> BOOLEAN]
    /\ ckptOwner \in [CkptIds -> Nodes \cup {"none"}]
    /\ ckptParent \in [CkptIds -> CkptIds \cup {0}]
    /\ baseRef \in [Nodes -> CkptIds \cup {0}]
    /\ headRef \in [Nodes -> CkptIds \cup {0}]
    /\ pinRefs \in [Nodes -> SUBSET CkptIds]
    /\ dbHeadRef \in [Nodes -> CkptIds \cup {0}]
    /\ dbPinRefs \in [Nodes -> SUBSET CkptIds]
    /\ nodeOp \in [Nodes -> [
           status : OpStatuses,
           opType : OpTypes,
           alive : BOOLEAN,
           worker : Workers \cup {"none"},
           targetCkpt : CkptIds \cup {0},
           parentCkpt : CkptIds \cup {0},
           expectedOldHead : CkptIds \cup {0},
           pinCkpt : CkptIds \cup {0},
           gcRefKind : GcRefKinds,
           gcAction : GcActions,
           gcTarget : CkptIds \cup {0}]]
    /\ workerState \in [Workers -> [
           phase : WorkerPhases,
           node : Nodes \cup {"none"}]]
    /\ lastTransitionValid \in BOOLEAN

ValidNodeTransitions == lastTransitionValid

PrunedTimestampInvariant ==
    \A n \in Nodes : (nodeState[n] = "pruned") <=> nodePrunedAt[n]

NoActiveNameCollision ==
    \A n1, n2 \in Nodes :
        (n1 # n2 /\ nodeState[n1] \notin {"absent", "pruned"} /\ nodeState[n2] \notin {"absent", "pruned"})
            => nodeName[n1] # nodeName[n2]

NoDanglingOriginPin ==
    \A n \in Nodes :
        (nodeState[n] # "absent" /\ nodeOriginCkpt[n] # 0)
            => (ckptExists[nodeOriginCkpt[n]] /\ CkptReachableInGit(nodeOriginCkpt[n]))

NoDanglingParentPin ==
    \A c \in CkptIds :
        (ckptExists[c] /\ ckptParent[c] # 0)
            => (ckptExists[ckptParent[c]] /\ CkptReachableInGit(ckptParent[c]))

NoDanglingActivePin ==
    \A n \in Nodes :
        (nodeState[n] \notin {"absent", "pruned"} /\ nodeActiveCkpt[n] # 0)
            => (ckptExists[nodeActiveCkpt[n]] /\ CkptReachableInGit(nodeActiveCkpt[n]))

NoOrphanParentNode ==
    \A n \in Nodes :
        (nodeState[n] # "absent" /\ nodeParent[n] \in Nodes)
            => nodeState[nodeParent[n]] # "absent"

LiveNodeCkptsReachableInGit ==
    \A c \in CkptIds :
        (ckptExists[c] /\ ckptOwner[c] \in Nodes /\ nodeState[ckptOwner[c]] # "pruned")
            => CkptReachableInGit(c)

AllUnclaimedCkptsReachableInGit ==
    \A c \in CkptIds :
        (ckptExists[c] /\ ~IsBeingGcDeleted(c))
            => CkptReachableInGit(c)

GcNeverDeletesPinnedCkpt ==
    \A n \in Nodes :
        (nodeOp[n].status \in {"pending", "needs_doctor"} /\ nodeOp[n].opType = "gc" /\ nodeOp[n].targetCkpt # 0)
            => ~IsCheckpointPinned(nodeOp[n].targetCkpt)

NoLeakedRefsOnAbsentNode ==
    \A n \in Nodes :
        nodeState[n] = "absent" =>
            /\ baseRef[n] = 0
            /\ headRef[n] = 0
            /\ pinRefs[n] = {}
            /\ dbHeadRef[n] = 0
            /\ dbPinRefs[n] = {}

SinglePendingOpPerNode ==
    \A w1, w2 \in Workers :
        (w1 # w2 /\ workerState[w1].phase # "idle" /\ workerState[w2].phase # "idle")
            => workerState[w1].node # workerState[w2].node

DivergentHeadOnlyAfterPin ==
    \A n \in Nodes :
        (nodeOp[n].status \in {"pending", "needs_doctor"}
            /\ nodeOp[n].opType = "checkpoint"
            /\ nodeOp[n].pinCkpt # 0
            /\ headRef[n] = nodeOp[n].targetCkpt)
            => nodeOp[n].pinCkpt \in pinRefs[n]

QuiescentRefsMatchDb ==
    \A n \in Nodes :
        nodeOp[n].status = "none" =>
            /\ headRef[n] = dbHeadRef[n]
            /\ pinRefs[n] = dbPinRefs[n]

=============================================================================
