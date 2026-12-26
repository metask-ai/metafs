------------------------ MODULE MetaFSNodeLifecycle ------------------------
(*
 * Formal TLA+ specification of MetaFS's crash-injectable lifecycle state machine:
 *   - clone_nodes (5 persisted states + absent tombstone-purged state)
 *   - checkpoints & external Git refs (mutated outside SQLite transactions)
 *   - op_journal (partial unique index: <= 1 pending op per node)
 *   - create / fork (live auto-ckpt & historical --at) / checkpoint / rollback / commit / rm / gc
 *   - crash injection at every non-atomic boundary + doctor --repair reconciliation
 *
 * Mirrors:
 *   src/core/root.zig       (NodeState.canTransitionTo)
 *   src/store/node.zig      (transitionNodeState, updateNodeReady)
 *   src/store/lock.zig      (beginOp, reclaimDeadPendingOp, hasRecoverableOpForNode)
 *   src/store/gc.zig        (3-guard checkpoint & 3-guard tombstone queries/deletes)
 *   src/cli/commands.zig    (cmdCreate, cmdFork, cmdCheckpoint, cmdRollback, cmdCommit, cmdRm, cmdGc)
 *   src/cli/doctor.zig      (cmdDoctor --repair)
 *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    Nodes,      \* e.g. {"n1", "n2"} ("root" is the implicit host_root)
    Names,      \* e.g. {"a", "b"}
    CkptIds,    \* e.g. {1, 2, 3} (reusable pool of unused checkpoint IDs)
    Workers     \* e.g. {"w1", "w2"}

NodeStates == {"absent", "creating", "ready", "pruning", "pruned", "corrupted"}
OpTypes == {"none", "create", "fork", "checkpoint", "rollback", "commit", "rm", "gc"}
OpStatuses == {"none", "pending", "needs_doctor"}
WorkerPhases == {
    "idle",
    "create_reserved", "create_ref_written",
    "fork_parent_ckpt_begun", "fork_parent_ref_written",
    "fork_reserved", "fork_ref_written",
    "ckpt_begun", "ckpt_ref_written",
    "rollback_begun",
    "commit_begun",
    "rm_pruning",
    "gc_claimed", "gc_ref_deleted"
}

NoOp == [
    status |-> "none",
    opType |-> "none",
    alive |-> FALSE,
    worker |-> "none",
    targetCkpt |-> 0,
    parentCkpt |-> 0
]

IdleWorker == [
    phase |-> "idle",
    node |-> "none",
    parent |-> "none",
    ckpt |-> 0,
    originCkpt |-> 0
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
    gitRef,
    nodeOp,
    workerState,
    lastTransitionValid

vars == <<
    nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt, nodePrunedAt,
    ckptExists, ckptOwner, ckptParent, gitRef, nodeOp, workerState, lastTransitionValid
>>

Symmetry == Permutations(Workers)

-----------------------------------------------------------------------------
(* Helpers *)

IsCheckpointPinned(c) ==
    \/ \E n \in Nodes : nodeState[n] # "absent" /\ nodeOriginCkpt[n] = c
    \/ \E ch \in CkptIds : ckptExists[ch] /\ ckptParent[ch] = c
    \/ \E n \in Nodes : nodeState[n] \notin {"absent", "pruned"} /\ nodeActiveCkpt[n] = c

IsUnusedCkpt(c) ==
    /\ ~ckptExists[c]
    /\ ~gitRef[c]
    /\ \A n \in Nodes : nodeOp[n].targetCkpt # c
    /\ \A w \in Workers : workerState[w].ckpt # c /\ workerState[w].originCkpt # c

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
    \/ (old = "pruned" /\ new = "absent")     \* Tombstone purge after 3 guards clear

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
    /\ gitRef = [c \in CkptIds |-> FALSE]
    /\ nodeOp = [n \in Nodes |-> NoOp]
    /\ workerState = [w \in Workers |-> IdleWorker]
    /\ lastTransitionValid = TRUE

-----------------------------------------------------------------------------
(* CREATE: absent -> creating -> ready (or abort -> corrupted) *)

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
              status |-> "pending", opType |-> "create", alive |-> TRUE,
              worker |-> w, targetCkpt |-> c, parentCkpt |-> 0]]
       /\ workerState' = [workerState EXCEPT ![w] = [
              phase |-> "create_reserved", node |-> n, parent |-> "root",
              ckpt |-> c, originCkpt |-> 0]]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<ckptExists, ckptOwner, ckptParent, gitRef>>

CreateWriteBaseRef(w) ==
    /\ workerState[w].phase = "create_reserved"
    /\ LET n == workerState[w].node
           c == workerState[w].ckpt
       IN
       /\ gitRef' = [gitRef EXCEPT ![c] = TRUE]
       /\ workerState' = [workerState EXCEPT ![w].phase = "create_ref_written"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, nodeOp>>

CreateCommitReady(w) ==
    /\ workerState[w].phase = "create_ref_written"
    /\ LET n == workerState[w].node
           c == workerState[w].ckpt
           newState == [nodeState EXCEPT ![n] = "ready"]
       IN
       /\ gitRef[c]
       /\ nodeState' = newState
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = c]
       /\ ckptExists' = [ckptExists EXCEPT ![c] = TRUE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = n]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = 0]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodePrunedAt, gitRef>>

CreateAbortClean(w) ==
    /\ workerState[w].phase \in {"create_reserved", "create_ref_written"}
    /\ LET n == workerState[w].node
           c == workerState[w].ckpt
           newState == [nodeState EXCEPT ![n] = "corrupted"]
       IN
       /\ gitRef' = [gitRef EXCEPT ![c] = FALSE]
       /\ nodeState' = newState
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent>>

-----------------------------------------------------------------------------
(* FORK: live auto-checkpoint (journaled!) + child reserve/write/commit *)

ForkLiveAutoCkptBegin(w, p) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[p] = "ready"
    /\ nodeOp[p].status = "none"
    /\ nodeActiveCkpt[p] # 0
    /\ HasUnusedCkpt
    /\ LET c == PickUnusedCkpt
           baseC == nodeActiveCkpt[p]
       IN
       /\ nodeOp' = [nodeOp EXCEPT ![p] = [
              status |-> "pending", opType |-> "checkpoint", alive |-> TRUE,
              worker |-> w, targetCkpt |-> c, parentCkpt |-> baseC]]
       /\ workerState' = [workerState EXCEPT ![w] = [
              phase |-> "fork_parent_ckpt_begun", node |-> p, parent |-> p,
              ckpt |-> c, originCkpt |-> baseC]]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, gitRef>>

ForkLiveAutoCkptWriteRef(w) ==
    /\ workerState[w].phase = "fork_parent_ckpt_begun"
    /\ LET c == workerState[w].ckpt IN
       /\ gitRef' = [gitRef EXCEPT ![c] = TRUE]
       /\ workerState' = [workerState EXCEPT ![w].phase = "fork_parent_ref_written"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, nodeOp>>

ForkLiveAutoCkptCommit(w) ==
    /\ workerState[w].phase = "fork_parent_ref_written"
    /\ LET p == workerState[w].parent
           c == workerState[w].ckpt
           baseC == workerState[w].originCkpt
       IN
       /\ gitRef[c]
       /\ ckptExists' = [ckptExists EXCEPT ![c] = TRUE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = p]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = baseC]
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![p] = c]
       /\ nodeOp' = [nodeOp EXCEPT ![p] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodePrunedAt, gitRef>>

ForkReserveLive(w, p, n) ==
    /\ workerState[w].phase = "idle"
    /\ n # p
    /\ nodeState[p] = "ready"
    /\ nodeOp[p].status = "none"          \* Bug #2/#3 fix: parent must have no pending/needs_doctor op
    /\ nodeActiveCkpt[p] # 0
    /\ gitRef[nodeActiveCkpt[p]]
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
              status |-> "pending", opType |-> "fork", alive |-> TRUE,
              worker |-> w, targetCkpt |-> c, parentCkpt |-> origin]]
       /\ workerState' = [workerState EXCEPT ![w] = [
              phase |-> "fork_reserved", node |-> n, parent |-> p,
              ckpt |-> c, originCkpt |-> origin]]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<ckptExists, ckptOwner, ckptParent, gitRef>>

ForkReserveHistorical(w, p, n, origin) ==
    /\ workerState[w].phase = "idle"
    /\ n # p
    /\ nodeState[p] \in {"ready", "pruned"}
    /\ nodeOp[p].status = "none"          \* Bug #3 fix: reject fork --at if gc/op is pending or needs_doctor
    /\ ckptExists[origin]
    /\ ckptOwner[origin] = p
    /\ gitRef[origin]                     \* Bug #3 fix: reject fork --at if checkpoint Git ref is missing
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
              status |-> "pending", opType |-> "fork", alive |-> TRUE,
              worker |-> w, targetCkpt |-> c, parentCkpt |-> origin]]
       /\ workerState' = [workerState EXCEPT ![w] = [
              phase |-> "fork_reserved", node |-> n, parent |-> p,
              ckpt |-> c, originCkpt |-> origin]]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<ckptExists, ckptOwner, ckptParent, gitRef>>

ForkWriteBaseRef(w) ==
    /\ workerState[w].phase = "fork_reserved"
    /\ LET c == workerState[w].ckpt IN
       /\ gitRef' = [gitRef EXCEPT ![c] = TRUE]
       /\ workerState' = [workerState EXCEPT ![w].phase = "fork_ref_written"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, nodeOp>>

ForkCommitReady(w) ==
    /\ workerState[w].phase = "fork_ref_written"
    /\ LET n == workerState[w].node
           c == workerState[w].ckpt
           origin == workerState[w].originCkpt
           newState == [nodeState EXCEPT ![n] = "ready"]
       IN
       /\ gitRef[c]
       /\ nodeState' = newState
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = c]
       /\ ckptExists' = [ckptExists EXCEPT ![c] = TRUE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = n]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = origin]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodePrunedAt, gitRef>>

ForkAbortClean(w) ==
    /\ workerState[w].phase \in {"fork_reserved", "fork_ref_written"}
    /\ LET n == workerState[w].node
           c == workerState[w].ckpt
           newState == [nodeState EXCEPT ![n] = "corrupted"]
       IN
       /\ gitRef' = [gitRef EXCEPT ![c] = FALSE]
       /\ nodeState' = newState
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent>>

-----------------------------------------------------------------------------
(* CHECKPOINT: guarded by post-NodeLock state == ready (Bug #1 fix) *)

CheckpointBegin(w, n) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "ready"
    /\ nodeOp[n].status = "none"
    /\ nodeActiveCkpt[n] # 0
    /\ HasUnusedCkpt
    /\ LET c == PickUnusedCkpt
           baseC == nodeActiveCkpt[n]
       IN
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              status |-> "pending", opType |-> "checkpoint", alive |-> TRUE,
              worker |-> w, targetCkpt |-> c, parentCkpt |-> baseC]]
       /\ workerState' = [workerState EXCEPT ![w] = [
              phase |-> "ckpt_begun", node |-> n, parent |-> "none",
              ckpt |-> c, originCkpt |-> baseC]]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, gitRef>>

CheckpointWriteRef(w) ==
    /\ workerState[w].phase = "ckpt_begun"
    /\ LET c == workerState[w].ckpt IN
       /\ gitRef' = [gitRef EXCEPT ![c] = TRUE]
       /\ workerState' = [workerState EXCEPT ![w].phase = "ckpt_ref_written"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, nodeOp>>

CheckpointCommit(w) ==
    /\ workerState[w].phase = "ckpt_ref_written"
    /\ LET n == workerState[w].node
           c == workerState[w].ckpt
           baseC == workerState[w].originCkpt
       IN
       /\ gitRef[c]
       /\ ckptExists' = [ckptExists EXCEPT ![c] = TRUE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = n]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = baseC]
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = c]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodePrunedAt, gitRef>>

CheckpointAbortClean(w) ==
    /\ workerState[w].phase = "ckpt_begun"
    /\ LET n == workerState[w].node IN
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, gitRef>>

-----------------------------------------------------------------------------
(* ROLLBACK & COMMIT (export) *)

RollbackBegin(w, n, target) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "ready"
    /\ nodeOp[n].status = "none"
    /\ ckptExists[target]
    /\ ckptOwner[target] = n
    /\ gitRef[target]
    /\ target # nodeActiveCkpt[n]
    /\ nodeOp' = [nodeOp EXCEPT ![n] = [
           status |-> "pending", opType |-> "rollback", alive |-> TRUE,
           worker |-> w, targetCkpt |-> target, parentCkpt |-> 0]]
    /\ workerState' = [workerState EXCEPT ![w] = [
           phase |-> "rollback_begun", node |-> n, parent |-> "none",
           ckpt |-> target, originCkpt |-> 0]]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, gitRef>>

RollbackCommit(w) ==
    /\ workerState[w].phase = "rollback_begun"
    /\ LET n == workerState[w].node
           target == workerState[w].ckpt
       IN
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = target]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodePrunedAt,
                   ckptExists, ckptOwner, ckptParent, gitRef>>

RollbackAbort(w) ==
    /\ workerState[w].phase = "rollback_begun"
    /\ LET n == workerState[w].node IN
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, gitRef>>

CommitBegin(w, n) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "ready"
    /\ nodeOp[n].status = "none"
    /\ nodeOp' = [nodeOp EXCEPT ![n] = [
           status |-> "pending", opType |-> "commit", alive |-> TRUE,
           worker |-> w, targetCkpt |-> 0, parentCkpt |-> 0]]
    /\ workerState' = [workerState EXCEPT ![w] = [
           phase |-> "commit_begun", node |-> n, parent |-> "none",
           ckpt |-> 0, originCkpt |-> 0]]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, gitRef>>

CommitCommit(w) ==
    /\ workerState[w].phase = "commit_begun"
    /\ LET n == workerState[w].node IN
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, gitRef>>

CommitAbort(w) ==
    /\ workerState[w].phase = "commit_begun"
    /\ LET n == workerState[w].node IN
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, gitRef>>

-----------------------------------------------------------------------------
(* RM: ready/corrupted -> pruning -> pruned, plus --force on stuck creating/pruning *)

RmStartNormal(w, n) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] \in {"ready", "corrupted"}
    /\ nodeOp[n].status = "none"
    /\ LET newState == [nodeState EXCEPT ![n] = "pruning"] IN
       /\ nodeState' = newState
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              status |-> "pending", opType |-> "rm", alive |-> TRUE,
              worker |-> w, targetCkpt |-> 0, parentCkpt |-> 0]]
       /\ workerState' = [workerState EXCEPT ![w] = [
              phase |-> "rm_pruning", node |-> n, parent |-> "none",
              ckpt |-> 0, originCkpt |-> 0]]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, gitRef>>

RmForceStartCreating(w, n) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "creating"
    /\ \/ nodeOp[n].status = "none"
       \/ (nodeOp[n].status = "pending" /\ ~nodeOp[n].alive)
    /\ LET orphanC == nodeOp[n].targetCkpt
           newState == [nodeState EXCEPT ![n] = "pruning"]
       IN
       /\ nodeState' = newState
       /\ gitRef' = IF orphanC # 0 /\ ~ckptExists[orphanC]
                    THEN [gitRef EXCEPT ![orphanC] = FALSE]
                    ELSE gitRef
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              status |-> "pending", opType |-> "rm", alive |-> TRUE,
              worker |-> w, targetCkpt |-> 0, parentCkpt |-> 0]]
       /\ workerState' = [workerState EXCEPT ![w] = [
              phase |-> "rm_pruning", node |-> n, parent |-> "none",
              ckpt |-> 0, originCkpt |-> 0]]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent>>

RmForceStartPruning(w, n) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "pruning"
    /\ \/ nodeOp[n].status = "none"
       \/ (nodeOp[n].status = "pending" /\ ~nodeOp[n].alive)
    /\ nodeOp' = [nodeOp EXCEPT ![n] = [
           status |-> "pending", opType |-> "rm", alive |-> TRUE,
           worker |-> w, targetCkpt |-> 0, parentCkpt |-> 0]]
    /\ workerState' = [workerState EXCEPT ![w] = [
           phase |-> "rm_pruning", node |-> n, parent |-> "none",
           ckpt |-> 0, originCkpt |-> 0]]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, gitRef>>

RmFailToCorrupted(w) ==
    /\ workerState[w].phase = "rm_pruning"
    /\ LET n == workerState[w].node
           newState == [nodeState EXCEPT ![n] = "corrupted"]
       IN
       /\ nodeState' = newState
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              status |-> "needs_doctor", opType |-> "rm", alive |-> FALSE,
              worker |-> "none", targetCkpt |-> 0, parentCkpt |-> 0]]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, gitRef>>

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
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, ckptExists, ckptOwner, ckptParent, gitRef>>

-----------------------------------------------------------------------------
(* GC: 3-guard checkpoint CAS delete + 3-guard tombstone purge *)

GcClaimCheckpoint(w, n, c) ==
    /\ workerState[w].phase = "idle"
    /\ nodeState[n] = "pruned"
    /\ nodeOp[n].status = "none"
    /\ ckptExists[c]
    /\ ckptOwner[c] = n
    /\ ~IsCheckpointPinned(c)
    /\ nodeOp' = [nodeOp EXCEPT ![n] = [
           status |-> "pending", opType |-> "gc", alive |-> TRUE,
           worker |-> w, targetCkpt |-> c, parentCkpt |-> 0]]
    /\ workerState' = [workerState EXCEPT ![w] = [
           phase |-> "gc_claimed", node |-> n, parent |-> "none",
           ckpt |-> c, originCkpt |-> 0]]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, gitRef>>

GcDeleteGitRef(w) ==
    /\ workerState[w].phase = "gc_claimed"
    /\ LET c == workerState[w].ckpt IN
       /\ gitRef' = [gitRef EXCEPT ![c] = FALSE]
       /\ workerState' = [workerState EXCEPT ![w].phase = "gc_ref_deleted"]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, nodeOp>>

GcCommitDeleteCkpt(w) ==
    /\ workerState[w].phase = "gc_ref_deleted"
    /\ LET n == workerState[w].node
           c == workerState[w].ckpt
       IN
       /\ ~gitRef[c]
       /\ ~IsCheckpointPinned(c)
       /\ ckptExists' = [ckptExists EXCEPT ![c] = FALSE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = "none"]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = 0]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, gitRef>>

GcPurgeTombstone(n) ==
    /\ nodeState[n] = "pruned"
    /\ nodeOp[n].status = "none"
    /\ ~HasChildNode(n)
    /\ ~HasAnyCkpt(n)
    /\ LET newState == [nodeState EXCEPT ![n] = "absent"] IN
       /\ nodeState' = newState
       /\ nodeName' = [nodeName EXCEPT ![n] = "none"]
       /\ nodeParent' = [nodeParent EXCEPT ![n] = "none"]
       /\ nodeOriginCkpt' = [nodeOriginCkpt EXCEPT ![n] = 0]
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = 0]
       /\ nodePrunedAt' = [nodePrunedAt EXCEPT ![n] = FALSE]
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<ckptExists, ckptOwner, ckptParent, gitRef, nodeOp, workerState>>

-----------------------------------------------------------------------------
(* CRASH INJECTION & DOCTOR --REPAIR *)

CrashWorker(w) ==
    /\ workerState[w].phase # "idle"
    /\ LET n == workerState[w].node IN
       /\ nodeOp' = [nodeOp EXCEPT ![n].alive = FALSE, ![n].worker = "none"]
       /\ workerState' = [workerState EXCEPT ![w] = IdleWorker]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, gitRef>>

DoctorRepairGcFinish(n) ==
    /\ \/ (nodeOp[n].status = "pending" /\ ~nodeOp[n].alive)
       \/ nodeOp[n].status = "needs_doctor"
    /\ nodeOp[n].opType = "gc"
    /\ LET c == nodeOp[n].targetCkpt IN
       /\ ~IsCheckpointPinned(c)
       /\ gitRef' = [gitRef EXCEPT ![c] = FALSE]
       /\ ckptExists' = [ckptExists EXCEPT ![c] = FALSE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = "none"]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = 0]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, workerState>>

DoctorRepairCheckpointAdopt(n) ==
    /\ \/ (nodeOp[n].status = "pending" /\ ~nodeOp[n].alive)
       \/ nodeOp[n].status = "needs_doctor"
    /\ nodeOp[n].opType = "checkpoint"
    /\ nodeState[n] = "ready"
    /\ LET c == nodeOp[n].targetCkpt
           parentC == nodeOp[n].parentCkpt
       IN
       /\ c # 0
       /\ gitRef[c]
       /\ ~ckptExists[c]
       /\ ckptExists' = [ckptExists EXCEPT ![c] = TRUE]
       /\ ckptOwner' = [ckptOwner EXCEPT ![c] = n]
       /\ ckptParent' = [ckptParent EXCEPT ![c] = parentC]
       /\ nodeActiveCkpt' = [nodeActiveCkpt EXCEPT ![n] = c]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodePrunedAt,
                   gitRef, workerState>>

DoctorRepairCheckpointNoRefOrNonReady(n) ==
    /\ \/ (nodeOp[n].status = "pending" /\ ~nodeOp[n].alive)
       \/ nodeOp[n].status = "needs_doctor"
    /\ nodeOp[n].opType = "checkpoint"
    /\ LET c == nodeOp[n].targetCkpt IN
       /\ (~gitRef[c] \/ nodeState[n] # "ready" \/ ckptExists[c])
       /\ gitRef' = IF c # 0 /\ ~ckptExists[c] /\ nodeState[n] # "ready"
                    THEN [gitRef EXCEPT ![c] = FALSE]
                    ELSE gitRef
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, workerState>>

DoctorRepairBaseDropOrphan(n) ==
    /\ \/ (nodeOp[n].status = "pending" /\ ~nodeOp[n].alive)
       \/ nodeOp[n].status = "needs_doctor"
    /\ nodeOp[n].opType \in {"create", "fork"}
    /\ LET c == nodeOp[n].targetCkpt IN
       /\ gitRef' = IF c # 0 /\ ~ckptExists[c]
                    THEN [gitRef EXCEPT ![c] = FALSE]
                    ELSE gitRef
       /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
       /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, workerState>>

DoctorRepairSimpleAbort(n) ==
    /\ \/ (nodeOp[n].status = "pending" /\ ~nodeOp[n].alive)
       \/ nodeOp[n].status = "needs_doctor"
    /\ nodeOp[n].opType \in {"rollback", "commit", "rm"}
    /\ nodeOp' = [nodeOp EXCEPT ![n] = NoOp]
    /\ lastTransitionValid' = TRUE
    /\ UNCHANGED <<nodeState, nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt,
                   nodePrunedAt, ckptExists, ckptOwner, ckptParent, gitRef, workerState>>

DoctorMarkStuckCorrupted(n) ==
    /\ nodeState[n] \in {"creating", "pruning"}
    /\ ~(nodeOp[n].status = "pending" /\ nodeOp[n].alive)
    /\ LET orphanC == nodeOp[n].targetCkpt
           newState == [nodeState EXCEPT ![n] = "corrupted"]
       IN
       /\ nodeState' = newState
       /\ gitRef' = IF nodeState[n] = "creating" /\ orphanC # 0 /\ ~ckptExists[orphanC]
                    THEN [gitRef EXCEPT ![orphanC] = FALSE]
                    ELSE gitRef
       /\ lastTransitionValid' = CheckTransitions(newState)
    /\ UNCHANGED <<nodeName, nodeParent, nodeOriginCkpt, nodeActiveCkpt, nodePrunedAt,
                   ckptExists, ckptOwner, ckptParent, nodeOp, workerState>>

-----------------------------------------------------------------------------
(* Next-state relation *)

Next ==
    \/ \E w \in Workers, n \in Nodes : CreateReserve(w, n)
    \/ \E w \in Workers : CreateWriteBaseRef(w)
    \/ \E w \in Workers : CreateCommitReady(w)
    \/ \E w \in Workers : CreateAbortClean(w)
    \/ \E w \in Workers, p \in Nodes : ForkLiveAutoCkptBegin(w, p)
    \/ \E w \in Workers : ForkLiveAutoCkptWriteRef(w)
    \/ \E w \in Workers : ForkLiveAutoCkptCommit(w)
    \/ \E w \in Workers, p \in Nodes, n \in Nodes : ForkReserveLive(w, p, n)
    \/ \E w \in Workers, p \in Nodes, n \in Nodes, c \in CkptIds : ForkReserveHistorical(w, p, n, c)
    \/ \E w \in Workers : ForkWriteBaseRef(w)
    \/ \E w \in Workers : ForkCommitReady(w)
    \/ \E w \in Workers : ForkAbortClean(w)
    \/ \E w \in Workers, n \in Nodes : CheckpointBegin(w, n)
    \/ \E w \in Workers : CheckpointWriteRef(w)
    \/ \E w \in Workers : CheckpointCommit(w)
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
    \/ \E w \in Workers, n \in Nodes, c \in CkptIds : GcClaimCheckpoint(w, n, c)
    \/ \E w \in Workers : GcDeleteGitRef(w)
    \/ \E w \in Workers : GcCommitDeleteCkpt(w)
    \/ \E n \in Nodes : GcPurgeTombstone(n)
    \/ \E w \in Workers : CrashWorker(w)
    \/ \E n \in Nodes : DoctorRepairGcFinish(n)
    \/ \E n \in Nodes : DoctorRepairCheckpointAdopt(n)
    \/ \E n \in Nodes : DoctorRepairCheckpointNoRefOrNonReady(n)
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
    /\ gitRef \in [CkptIds -> BOOLEAN]
    /\ nodeOp \in [Nodes -> [
           status : OpStatuses,
           opType : OpTypes,
           alive : BOOLEAN,
           worker : Workers \cup {"none"},
           targetCkpt : CkptIds \cup {0},
           parentCkpt : CkptIds \cup {0}]]
    /\ workerState \in [Workers -> [
           phase : WorkerPhases,
           node : Nodes \cup {"none"},
           parent : Nodes \cup {"root", "none"},
           ckpt : CkptIds \cup {0},
           originCkpt : CkptIds \cup {0}]]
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
            => (ckptExists[nodeOriginCkpt[n]] /\ gitRef[nodeOriginCkpt[n]])

NoDanglingParentPin ==
    \A c \in CkptIds :
        (ckptExists[c] /\ ckptParent[c] # 0)
            => (ckptExists[ckptParent[c]] /\ gitRef[ckptParent[c]])

NoDanglingActivePin ==
    \A n \in Nodes :
        (nodeState[n] \notin {"absent", "pruned"} /\ nodeActiveCkpt[n] # 0)
            => (ckptExists[nodeActiveCkpt[n]] /\ gitRef[nodeActiveCkpt[n]])

NoOrphanParentNode ==
    \A n \in Nodes :
        (nodeState[n] # "absent" /\ nodeParent[n] \in Nodes)
            => nodeState[nodeParent[n]] # "absent"

LiveNodeCkptsHaveGitRef ==
    \A c \in CkptIds :
        (ckptExists[c] /\ ckptOwner[c] \in Nodes /\ nodeState[ckptOwner[c]] # "pruned")
            => gitRef[c]

GcNeverDeletesPinnedCkpt ==
    \A n \in Nodes :
        (nodeOp[n].status \in {"pending", "needs_doctor"} /\ nodeOp[n].opType = "gc" /\ nodeOp[n].targetCkpt # 0)
            => ~IsCheckpointPinned(nodeOp[n].targetCkpt)

SinglePendingOpPerNode ==
    \A w1, w2 \in Workers :
        (w1 # w2 /\ workerState[w1].phase # "idle" /\ workerState[w2].phase # "idle")
            => workerState[w1].node # workerState[w2].node

=============================================================================
