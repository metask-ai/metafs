--------------------- MODULE MetaFSWorkspaceTrajectory ---------------------
(*
 * Authoritative TLA+ specification of the MetaFS v2 workspace lifecycle,
 * Git survival roots, adversarial `git gc`, AND the Markov `Step` causal ledger:
 *   1. 4-state Workspace (`creating | ready | deleting | corrupted` + `absent`),
 *      lock hierarchy (`0` locks `pin`/`unpin`, `1` lock single-node ops,
 *      `src -> new` 2 locks on live-source fork), and `deleted_workspaces` audit.
 *   2. Git Survival Roots (`base`, `head`, `branch/<seq>`, `cursor`, `cursor-next`,
 *      and `pins/<name>`) under concurrent `rm`, `unpin`, and `git gc`.
 *   3. Markov `Step` Causal Ledger (`src/store/steps.zig` & `src/store/gc.zig`):
 *      `wsDigest` (`tree | dirty`), `ExecBegin -> ExecFinish | ExecLost`,
 *      `Snap` (`dirty -> tree` verification bridge, content-addressed across forks),
 *      `CreateFromWs` & `CreateFromSnapOrPin` `originStepId` lineage, `Restore`,
 *      bounded `PruneExecSteps` (500-row cap preserving latest green + fork origins),
 *      and repo-wide `PurgeOrphanSteps`.
 *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS Nodes, Names, Snaps, Pins, ExecKeepLimit, MaxStepSeq

NoSnap      == "none"
NoStep      == <<"none", 0>>
NoDigest    == <<"none", "none", 0>>
TreeD(c)    == <<"tree", c, 0>>
DirtyD(n,g) == <<"dirty", n, g>>
IsDirty(d)  == d[1] = "dirty"

NodeStates == {"absent", "creating", "ready", "deleting", "corrupted"}
OpStatuses == {"none", "pending", "needs_doctor"}
OpKinds    == {
    "none", "create_reserved", "create_ref_written",
    "snap_begun", "snap_div_begun", "snap_branch_written", "snap_head_written",
    "restore_int_begun", "restore_ext_begun", "restore_ext_ref_written",
    "rm_deleting", "rm_refs_deleted"
}

IdleOp == [
    status |-> "none", kind |-> "none", srcNode |-> "none",
    targetSnap |-> NoSnap, branchSnap |-> NoSnap,
    originKind |-> "host", originStep |-> NoStep, targetVerified |-> FALSE
]

VARIABLES
    gitLive, gitParent, gitNode, snapVerifiedGhost,
    baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins,
    nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact,
    uuidUsed, hasDeletedAudit, nodeOp, nodeLock, lastTransitionValid,
    wsDigest, wsVerifiedTruth, nodeOriginHasStep, steps

gitVars  == <<gitLive, gitParent, gitNode, snapVerifiedGhost>>
refVars  == <<baseRef, headRef, branchRefs, cursorRef, cursorNextRef, userPins>>
dbVars   == <<nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact, uuidUsed, hasDeletedAudit, nodeOp, nodeLock, lastTransitionValid>>
stepVars == <<wsDigest, wsVerifiedTruth, nodeOriginHasStep, steps>>
vars     == <<gitVars, refVars, dbVars, stepVars>>

Symmetry ==
    { pN @@ pS @@ pNm :
      pN \in Permutations(Nodes), pS \in Permutations(Snaps), pNm \in Permutations(Names) }

StateView == <<
    gitVars, refVars, nodeState, nodeName, nodeOriginSha, nodeCursor,
    snapCache, nodeCacheIntact, uuidUsed, nodeOp, nodeLock, stepVars
>>

-----------------------------------------------------------------------------
(* Git DAG reachability, rebuild, and GC protection helpers (unrolled for |Snaps|=3) *)

AncOrSelf(c) ==
    IF c = NoSnap \/ ~gitLive[c] THEN {}
    ELSE LET p1 == gitParent[c] IN
         IF p1 = NoSnap \/ ~gitLive[p1] THEN {c}
         ELSE LET p2 == gitParent[p1] IN
              IF p2 = NoSnap \/ ~gitLive[p2] THEN {c, p1} ELSE {c, p1, p2}

NodeCoreTips(n) == ({baseRef[n], headRef[n]} \cup branchRefs[n]) \ {NoSnap}
NodeAllTips(n)  == NodeCoreTips(n) \cup ({cursorRef[n], cursorNextRef[n]} \ {NoSnap})
AllRootTips     == (UNION {NodeAllTips(n) : n \in Nodes}) \cup ({userPins[p] : p \in Pins} \ {NoSnap})
ReadyOrPinTips  == (UNION {NodeAllTips(n) : n \in {m \in Nodes : nodeState[m] = "ready"}}) \cup ({userPins[p] : p \in Pins} \ {NoSnap})
ReachCore(n)    == UNION {AncOrSelf(t) : t \in NodeCoreTips(n)}
ReachAllRoots   == UNION {AncOrSelf(t) : t \in AllRootTips}
ReachPinTargets == UNION {AncOrSelf(t) : t \in ReadyOrPinTips}

WalkBase(c, b) ==
    IF c = NoSnap \/ ~gitLive[c] THEN {}
    ELSE IF c = b THEN {c}
    ELSE LET p1 == gitParent[c] IN
         IF p1 = NoSnap \/ ~gitLive[p1] THEN {c}
         ELSE IF p1 = b THEN {c, p1}
         ELSE LET p2 == gitParent[p1] IN
              IF p2 = NoSnap \/ ~gitLive[p2] THEN {c, p1} ELSE {c, p1, p2}

RebuildCacheFromGit(n) ==
    LET w == UNION {WalkBase(t, baseRef[n]) : t \in NodeCoreTips(n)}
    IN {c \in w : gitLive[c] /\ gitNode[c] = n}

\* Freshly minted in-flight commit objects (`CreateHostBegin` & `SnapBegin`) are protected by Git's
\* `gc.pruneExpire` window; unlocked existing `pin:<p>` targets are NOT until `baseRef` is written.
LiveInFlightTarget(c) ==
    \E n \in Nodes :
        /\ nodeOp[n].status = "pending" /\ nodeOp[n].targetSnap = c
        /\ ( (nodeOp[n].kind = "create_reserved" /\ nodeOp[n].originKind = "host")
             \/ nodeOp[n].kind \in {"snap_begun", "snap_div_begun", "snap_branch_written"} )

IsUnusedSnap(c) ==
    /\ ~gitLive[c]
    /\ \A n \in Nodes : c \notin ({baseRef[n], headRef[n], cursorRef[n], cursorNextRef[n],
                                   nodeOriginSha[n], nodeCursor[n], nodeOp[n].targetSnap, nodeOp[n].branchSnap}
                                  \cup branchRefs[n] \cup snapCache[n])
    /\ \A p \in Pins : userPins[p] # c
    /\ \A s \in Snaps : gitLive[s] => gitParent[s] # c
    /\ \A st \in steps : st.snapSha # c /\ st.beforeD # TreeD(c) /\ st.afterD # TreeD(c)

LegalStep(a, b) ==
    \/ a = b
    \/ (a = "absent" /\ b = "creating")
    \/ (a = "creating" /\ b \in {"ready", "absent"})
    \/ (a = "ready" /\ b \in {"deleting", "corrupted"})
    \/ (a = "deleting" /\ b \in {"absent", "corrupted"})
    \/ (a = "corrupted" /\ b \in {"deleting", "absent"})

ValidStepCheck(ns, del) ==
    /\ \A n \in Nodes : LegalStep(nodeState[n], ns[n])
    /\ \A n \in Nodes : (nodeState[n] = "deleting" /\ ns[n] = "absent") => del[n]
    /\ \A n \in Nodes : hasDeletedAudit[n] => del[n]

-----------------------------------------------------------------------------
(* Markov Step Ledger Operators (`src/store/steps.zig`: Bug 1, Bug 2, Bug 3 fixes) *)

StepsOf(S, n)       == {s \in S : s.node = n}
RunningExecOf(S, n) == {s \in S : s.node = n /\ s.act = "exec" /\ s.status = "running"}
FinishedExecs(S, n) == {s \in S : s.node = n /\ s.act = "exec" /\ s.status # "running"}

LatestStepId(S, n) ==
    LET ns == StepsOf(S, n) IN
    IF ns = {} THEN NoStep ELSE (CHOOSE s \in ns : \A o \in ns : s.seq >= o.seq).id

MaxSeqOf(S, n) ==
    LET ns == StepsOf(S, n) IN
    IF ns = {} THEN 0 ELSE (CHOOSE s \in ns : \A o \in ns : s.seq >= o.seq).seq

ExecUsedDigest(S, d) == \E e \in S : e.act = "exec" /\ (e.beforeD = d \/ e.afterD = d)
CanMintDirty(S, n)   == ~ExecUsedDigest(S, DirtyD(n, 2)) /\ (~ExecUsedDigest(S, DirtyD(n, 1)) \/ (\A m \in Nodes \ {n} : ~ExecUsedDigest(S, DirtyD(m, 1))))
FreshDirtyD(S, n)    == IF ExecUsedDigest(S, DirtyD(n, 1)) THEN DirtyD(n, 2) ELSE DirtyD(n, 1)

\* Bug 2 Fix (`findOriginStepIdForSnapshot`): links `create --from ws@ckpt | pin:<name>` to origin step.
FindOriginStepForSnap(S, srcOpt, c) ==
    LET onSrc    == {s \in S : s.node = srcOpt /\ s.act \in {"snap", "create"} /\ s.snapSha = c}
        origSnap == {s \in S : s.act = "snap" /\ s.snapSha = c}
        rootCr   == {s \in S : s.act = "create" /\ s.snapSha = c /\ s.originStepId = NoStep}
    IN IF srcOpt # "none" /\ onSrc # {} THEN (CHOOSE s \in onSrc : \A o \in onSrc : s.seq >= o.seq).id
       ELSE IF origSnap # {} THEN (CHOOSE s \in origSnap : TRUE).id
       ELSE IF rootCr # {} THEN (CHOOSE s \in rootCr : TRUE).id
       ELSE NoStep

\* Bug 3 Fix (`listObservedStepsForDigest`): content-addressed across repo's `snap` Markov bridge.
ObservedExecSteps(S, n, d) ==
    IF IsDirty(d)
    THEN {e \in S : e.node = n /\ e.act = "exec" /\
            ((e.beforeD = e.afterD /\ e.afterD = d) \/ (e.status = "running" /\ e.beforeD = d))}
    ELSE {e \in S : e.act = "exec" /\ e.beforeD = e.afterD /\
            (e.afterD = d \/ (\E sp \in S : sp.node = e.node /\ sp.act = "snap" /\ sp.afterD = d /\ sp.beforeD = e.afterD))}

IsVerifiedInLedger(S, n, d) ==
    \E e \in ObservedExecSteps(S, n, d) : e.status = "done" /\ e.exitOk

\* Bug 1 Fix (`pruneWorkspaceExecSteps`): preserves newest `ExecKeepLimit`, latest green per `afterD`, AND `originStepId`.
PrunedStepsForNode(S, n) ==
    LET fin == FinishedExecs(S, n) IN
    IF Cardinality(fin) <= ExecKeepLimit THEN S
    ELSE S \ {e \in fin :
                /\ (\E newer \in fin : newer.seq > e.seq)
                /\ ~(e.exitOk /\ e.afterD # NoDigest /\
                     ~(\E g \in fin : g.exitOk /\ g.afterD = e.afterD /\ g.seq > e.seq))
                /\ ~(\E child \in S : child.originStepId = e.id)}

ParentStepHop(S, sid) ==
    IF sid = NoStep THEN <<"NONE", NoStep>>
    ELSE LET m == {p \in S : p.id = sid} IN
         IF m = {} THEN <<"DANGLING", NoStep>>
         ELSE LET p  == CHOOSE x \in m : TRUE
                  cr == {c \in S : c.node = p.node /\ c.seq <= p.seq /\ c.originStepId # NoStep}
                  nx == IF cr = {} THEN NoStep
                        ELSE (CHOOSE c \in cr : \A o \in cr : c.seq >= o.seq).originStepId
              IN <<p.node, nx>>

AncestorNodesOfStep(S, sid) ==
    LET h1 == ParentStepHop(S, sid) IN
    IF h1[1] = "NONE" THEN {}
    ELSE IF h1[1] = "DANGLING" THEN {"DANGLING"}
    ELSE LET h2 == ParentStepHop(S, h1[2]) IN
         IF h2[1] = "NONE" THEN {h1[1]} ELSE {h1[1], h2[1]}

MakeStep(n, seq, orig, act, st, bd, ad, sha, ok) == [
    id |-> <<n, seq>>, node |-> n, seq |-> seq, originStepId |-> orig,
    act |-> act, status |-> st, beforeD |-> bd, afterD |-> ad, snapSha |-> sha, exitOk |-> ok
]

-----------------------------------------------------------------------------
(* Initial State & Scheduling Guards *)

Init ==
    /\ gitLive = [c \in Snaps |-> FALSE] /\ gitParent = [c \in Snaps |-> NoSnap]
    /\ gitNode = [c \in Snaps |-> "none"] /\ snapVerifiedGhost = [c \in Snaps |-> FALSE]
    /\ baseRef = [n \in Nodes |-> NoSnap] /\ headRef = [n \in Nodes |-> NoSnap]
    /\ branchRefs = [n \in Nodes |-> {}] /\ cursorRef = [n \in Nodes |-> NoSnap]
    /\ cursorNextRef = [n \in Nodes |-> NoSnap] /\ userPins = [p \in Pins |-> NoSnap]
    /\ nodeState = [n \in Nodes |-> "absent"] /\ nodeName = [n \in Nodes |-> "none"]
    /\ nodeOriginSha = [n \in Nodes |-> NoSnap] /\ nodeCursor = [n \in Nodes |-> NoSnap]
    /\ snapCache = [n \in Nodes |-> {}] /\ nodeCacheIntact = [n \in Nodes |-> TRUE]
    /\ uuidUsed = [n \in Nodes |-> FALSE] /\ hasDeletedAudit = [n \in Nodes |-> FALSE]
    /\ nodeOp = [n \in Nodes |-> IdleOp]
    /\ nodeLock = [n \in Nodes |-> "none"] /\ lastTransitionValid = TRUE
    /\ wsDigest = [n \in Nodes |-> NoDigest]
    /\ wsVerifiedTruth = [n \in Nodes |-> FALSE] /\ nodeOriginHasStep = [n \in Nodes |-> FALSE]
    /\ steps = {}

LiveTreeDigests ==
    {TreeD(nodeCursor[m]) : m \in {x \in Nodes : nodeState[x] # "absent" /\ nodeCursor[x] # NoSnap}}
    \cup {sm.afterD : sm \in {s \in steps : nodeState[s.node] # "absent" /\ ~IsDirty(s.afterD) /\ s.afterD # NoDigest}}

IsNodeProtectedForSteps(n) ==
    \/ nodeState[n] # "absent"
    \/ (\E m \in Nodes : nodeState[m] # "absent" /\
        ( (\E s \in StepsOf(steps, m) : n \in AncestorNodesOfStep(steps, s.originStepId))
          \/ (\E c \in NodeAllTips(m) : gitNode[c] = n) ))
    \/ (\E sn \in StepsOf(steps, n) :
        /\ sn.act = "exec" /\ sn.status = "done" /\ sn.exitOk /\ sn.beforeD = sn.afterD
        /\ (sn.afterD \in LiveTreeDigests
            \/ (\E sp \in StepsOf(steps, n) : sp.act = "snap" /\ sp.beforeD = sn.afterD /\ sp.afterD \in LiveTreeDigests)))

ExecRows        == {s \in steps : s.act = "exec"}
ExecCleanGreen  == Cardinality(ExecRows) <= 1 /\ (\A e \in ExecRows : e.status = "done" /\ e.exitOk /\ e.beforeD = e.afterD)
ExecDoneClean   == Cardinality(ExecRows) <= 1 /\ (\A e \in ExecRows : e.status = "done" /\ e.beforeD = e.afterD)
NoFaultOrDoctor == \A m \in Nodes : nodeOp[m].status # "needs_doctor" /\ nodeCacheIntact[m] /\ nodeState[m] # "corrupted"
NoDeleting      == \A m \in Nodes : nodeState[m] # "deleting"
NoRunningExec   == \A m \in Nodes : RunningExecOf(steps, m) = {}
NoOtherDirty(n) == \A m \in Nodes \ {n} : ~IsDirty(wsDigest[m])
AllIdle         == NoFaultOrDoctor /\ NoRunningExec /\ (\A m \in Nodes : nodeOp[m].status = "none")
StepModeIdle    == (ExecRows = {}) \/ AllIdle
HasUnpurgedOrphan == AllIdle /\ (\E m \in Nodes : ~IsNodeProtectedForSteps(m) /\ StepsOf(steps, m) # {})
QuiescentReady(n) == nodeState[n] = "ready" /\ nodeOp[n].status = "none" /\ nodeLock[n] = "none" /\ RunningExecOf(steps, n) = {}
MaxExecStepsCap == IF \E c \in steps, e \in ExecRows : c.originStepId = e.id THEN 4 ELSE 3

-----------------------------------------------------------------------------
(* Parameterized Create (`host`, live `workspace`, `ws@ckpt`, `pin:<name>`) *)

CanAllocNode(n, nm) ==
    /\ ~uuidUsed[n] /\ nodeState[n] = "absent" /\ nodeOp[n].status = "none" /\ nodeLock[n] = "none"
    /\ \A m \in Nodes : nodeState[m] # "absent" => nodeName[m] # nm
    /\ NoFaultOrDoctor /\ StepModeIdle /\ NoRunningExec /\ NoOtherDirty(n)
    /\ Cardinality(steps) < 4 /\ (\A c \in Snaps : gitNode[c] # n)
    /\ StepsOf(steps, n) = {} /\ ~HasUnpurgedOrphan

CreateHostBegin(n, nm, c) ==
    /\ ~gitLive[c] /\ NoDeleting /\ ExecCleanGreen /\ CanAllocNode(n, nm) /\ IsUnusedSnap(c)
    /\ LET ns == [nodeState EXCEPT ![n] = "creating"] IN
       /\ gitLive' = [gitLive EXCEPT ![c] = TRUE] /\ gitParent' = [gitParent EXCEPT ![c] = NoSnap]
       /\ gitNode' = [gitNode EXCEPT ![c] = n] /\ nodeState' = ns /\ nodeName' = [nodeName EXCEPT ![n] = nm]
       /\ uuidUsed' = [uuidUsed EXCEPT ![n] = TRUE] /\ nodeLock' = [nodeLock EXCEPT ![n] = n]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [IdleOp EXCEPT !.status = "pending", !.kind = "create_reserved", !.targetSnap = c, !.originKind = "host"]]
       /\ lastTransitionValid' = ValidStepCheck(ns, hasDeletedAudit)
    /\ UNCHANGED <<snapVerifiedGhost, refVars, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact, hasDeletedAudit, stepVars>>

CreateFromWsBegin(src, new, nm) ==
    /\ src # new /\ nodeState[src] = "ready" /\ NoDeleting /\ ExecDoneClean /\ CanAllocNode(new, nm)
    /\ QuiescentReady(src) /\ nodeCacheIntact[src] /\ wsDigest[src] = TreeD(nodeCursor[src])
    /\ LET ns == [nodeState EXCEPT ![new] = "creating"] IN
       /\ nodeState' = ns /\ nodeName' = [nodeName EXCEPT ![new] = nm]
       /\ uuidUsed' = [uuidUsed EXCEPT ![new] = TRUE]
       /\ nodeOriginSha' = [nodeOriginSha EXCEPT ![new] = nodeCursor[src]]
       /\ nodeLock' = [nodeLock EXCEPT ![src] = new, ![new] = new]
       /\ nodeOp' = [nodeOp EXCEPT ![new] = [
              IdleOp EXCEPT !.status = "pending", !.kind = "create_reserved", !.srcNode = src,
                            !.targetSnap = nodeCursor[src], !.originKind = "workspace",
                            !.originStep = LatestStepId(steps, src), !.targetVerified = wsVerifiedTruth[src]]]
       /\ lastTransitionValid' = ValidStepCheck(ns, hasDeletedAudit)
    /\ UNCHANGED <<gitVars, refVars, nodeCursor, snapCache, nodeCacheIntact, hasDeletedAudit, stepVars>>

CreateFromSnapBegin(src, new, nm, c) ==
    /\ src # new /\ nodeState[src] = "ready" /\ gitLive[c] /\ NoDeleting /\ ExecCleanGreen /\ CanAllocNode(new, nm)
    /\ QuiescentReady(src) /\ c \in ReachCore(src)
    /\ LET ns == [nodeState EXCEPT ![new] = "creating"] IN
       /\ nodeState' = ns /\ nodeName' = [nodeName EXCEPT ![new] = nm]
       /\ uuidUsed' = [uuidUsed EXCEPT ![new] = TRUE]
       /\ nodeOriginSha' = [nodeOriginSha EXCEPT ![new] = c]
       /\ nodeLock' = [nodeLock EXCEPT ![src] = new, ![new] = new]
       /\ nodeOp' = [nodeOp EXCEPT ![new] = [
              IdleOp EXCEPT !.status = "pending", !.kind = "create_reserved", !.srcNode = src,
                            !.targetSnap = c, !.originKind = "snapshot",
                            !.originStep = FindOriginStepForSnap(steps, src, c), !.targetVerified = snapVerifiedGhost[c]]]
       /\ lastTransitionValid' = ValidStepCheck(ns, hasDeletedAudit)
    /\ UNCHANGED <<gitVars, refVars, nodeCursor, snapCache, nodeCacheIntact, hasDeletedAudit, stepVars>>

CreateFromPinBegin(p, new, nm) ==
    /\ userPins[p] # NoSnap /\ gitLive[userPins[p]] /\ ExecCleanGreen /\ CanAllocNode(new, nm)
    /\ LET c  == userPins[p]
           ns == [nodeState EXCEPT ![new] = "creating"]
       IN
       /\ nodeState' = ns /\ nodeName' = [nodeName EXCEPT ![new] = nm]
       /\ uuidUsed' = [uuidUsed EXCEPT ![new] = TRUE]
       /\ nodeOriginSha' = [nodeOriginSha EXCEPT ![new] = c]
       /\ nodeLock' = [nodeLock EXCEPT ![new] = new]
       /\ nodeOp' = [nodeOp EXCEPT ![new] = [
              IdleOp EXCEPT !.status = "pending", !.kind = "create_reserved", !.srcNode = "none",
                            !.targetSnap = c, !.originKind = "pin",
                            !.originStep = FindOriginStepForSnap(steps, "none", c), !.targetVerified = snapVerifiedGhost[c]]]
       /\ lastTransitionValid' = ValidStepCheck(ns, hasDeletedAudit)
    /\ UNCHANGED <<gitVars, refVars, nodeCursor, snapCache, nodeCacheIntact, hasDeletedAudit, stepVars>>

CreateWriteRefs(n) ==
    /\ nodeState[n] = "creating" /\ nodeOp[n].status = "pending" /\ nodeOp[n].kind = "create_reserved"
    /\ gitLive[nodeOp[n].targetSnap]
    /\ LET c == nodeOp[n].targetSnap IN
       /\ baseRef' = [baseRef EXCEPT ![n] = c] /\ headRef' = [headRef EXCEPT ![n] = c]
       /\ nodeOp' = [nodeOp EXCEPT ![n].kind = "create_ref_written"]
    /\ UNCHANGED <<gitVars, branchRefs, cursorRef, cursorNextRef, userPins, nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact, uuidUsed, hasDeletedAudit, nodeLock, lastTransitionValid, stepVars>>

CreateCommitReady(n) ==
    /\ nodeState[n] = "creating" /\ nodeOp[n].status = "pending" /\ nodeOp[n].kind = "create_ref_written"
    /\ LET c == nodeOp[n].targetSnap  src == nodeOp[n].srcNode  oid == nodeOp[n].originStep
           ns == [nodeState EXCEPT ![n] = "ready"]
           st == MakeStep(n, 1, oid, "create", "done", NoDigest, TreeD(c), c, TRUE)
       IN
       /\ nodeState' = ns /\ nodeCursor' = [nodeCursor EXCEPT ![n] = c]
       /\ snapCache' = [snapCache EXCEPT ![n] = IF gitNode[c] = n THEN {c} ELSE {}]
       /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![n] = TRUE] /\ nodeOp' = [nodeOp EXCEPT ![n] = IdleOp]
       /\ nodeLock' = IF src # "none" THEN [nodeLock EXCEPT ![src] = "none", ![n] = "none"] ELSE [nodeLock EXCEPT ![n] = "none"]
       /\ wsDigest' = [wsDigest EXCEPT ![n] = TreeD(c)]
       /\ wsVerifiedTruth' = [wsVerifiedTruth EXCEPT ![n] = nodeOp[n].targetVerified]
       /\ nodeOriginHasStep' = [nodeOriginHasStep EXCEPT ![n] = (oid # NoStep)]
       /\ steps' = steps \cup {st}
       /\ lastTransitionValid' = ValidStepCheck(ns, hasDeletedAudit)
    /\ UNCHANGED <<gitVars, refVars, nodeName, nodeOriginSha, uuidUsed, hasDeletedAudit>>

-----------------------------------------------------------------------------
(* Markov `Step` Trajectory: `EditMakeDirty`, `Exec*`, `PruneExecSteps` *)

EditMakeDirty(n) ==
    /\ QuiescentReady(n) /\ ExecCleanGreen /\ (~IsDirty(wsDigest[n]) \/ wsVerifiedTruth[n])
    /\ MaxSeqOf(steps, n) < MaxStepSeq /\ (Cardinality(steps) < 3 \/ wsVerifiedTruth[n])
    /\ AllIdle /\ NoOtherDirty(n) /\ CanMintDirty(steps, n) /\ ~HasUnpurgedOrphan
    /\ wsDigest' = [wsDigest EXCEPT ![n] = FreshDirtyD(steps, n)]
    /\ wsVerifiedTruth' = [wsVerifiedTruth EXCEPT ![n] = FALSE]
    /\ UNCHANGED <<gitVars, refVars, dbVars, nodeOriginHasStep, steps>>

ExecBegin(n) ==
    /\ QuiescentReady(n) /\ AllIdle /\ NoOtherDirty(n) /\ (\A p \in Pins : userPins[p] = NoSnap)
    /\ Cardinality(ExecRows) < 2 /\ (\A m \in Nodes \ {n} : StepsOf(ExecRows, m) = {})
    /\ MaxSeqOf(steps, n) < MaxStepSeq /\ Cardinality(steps) < MaxExecStepsCap /\ ~HasUnpurgedOrphan
    /\ LET seq == MaxSeqOf(steps, n) + 1 IN
       steps' = steps \cup {MakeStep(n, seq, NoStep, "exec", "running", wsDigest[n], NoDigest, NoSnap, FALSE)}
    /\ UNCHANGED <<gitVars, refVars, dbVars, wsDigest, wsVerifiedTruth, nodeOriginHasStep>>

ExecFinish(n, exitOk, mutated) ==
    /\ NoFaultOrDoctor /\ nodeState[n] = "ready" /\ nodeOp[n].status = "none" /\ RunningExecOf(steps, n) # {}
    /\ LET cur == CHOOSE e \in RunningExecOf(steps, n) : TRUE IN
       /\ (~mutated \/ (CanMintDirty(steps, n) /\ (~IsDirty(cur.beforeD) \/ wsVerifiedTruth[n])))
       /\ LET ad  == IF mutated THEN FreshDirtyD(steps, n) ELSE cur.beforeD
              ver == IF mutated THEN FALSE ELSE (wsVerifiedTruth[n] \/ exitOk)
              c   == nodeCursor[n]
          IN
          /\ wsDigest' = [wsDigest EXCEPT ![n] = ad]
          /\ wsVerifiedTruth' = [wsVerifiedTruth EXCEPT ![n] = ver]
          /\ snapVerifiedGhost' = IF ~mutated /\ exitOk /\ ad = TreeD(c) THEN [snapVerifiedGhost EXCEPT ![c] = TRUE] ELSE snapVerifiedGhost
          /\ steps' = (steps \ {cur}) \cup {[cur EXCEPT !.status = "done", !.afterD = ad, !.exitOk = exitOk]}
    /\ UNCHANGED <<gitLive, gitParent, gitNode, refVars, dbVars, nodeOriginHasStep>>

ExecLost(n) ==
    /\ NoFaultOrDoctor /\ RunningExecOf(steps, n) # {}
    /\ LET cur == CHOOSE e \in RunningExecOf(steps, n) : TRUE IN
       steps' = (steps \ {cur}) \cup {[cur EXCEPT !.status = "lost"]}
    /\ UNCHANGED <<gitVars, refVars, dbVars, wsDigest, wsVerifiedTruth, nodeOriginHasStep>>

PruneExecSteps(n) ==
    /\ AllIdle /\ Cardinality(FinishedExecs(steps, n)) > ExecKeepLimit /\ PrunedStepsForNode(steps, n) # steps
    /\ steps' = PrunedStepsForNode(steps, n)
    /\ UNCHANGED <<gitVars, refVars, dbVars, wsDigest, wsVerifiedTruth, nodeOriginHasStep>>

-----------------------------------------------------------------------------
(* `Snap`, `Restore` (internal & external `cursor`/`cursor-next`), `Pin`/`Unpin`, `Rm` *)

SnapBegin(n, c) ==
    /\ ~gitLive[c] /\ IsDirty(wsDigest[n]) /\ QuiescentReady(n) /\ ExecCleanGreen
    /\ NoDeleting /\ NoFaultOrDoctor /\ NoRunningExec /\ StepModeIdle
    /\ Cardinality(steps) < 3 /\ MaxSeqOf(steps, n) < MaxStepSeq /\ IsUnusedSnap(c) /\ ~HasUnpurgedOrphan
    /\ LET div == (nodeCursor[n] # headRef[n]) IN
       /\ gitLive' = [gitLive EXCEPT ![c] = TRUE] /\ gitParent' = [gitParent EXCEPT ![c] = nodeCursor[n]]
       /\ gitNode' = [gitNode EXCEPT ![c] = n] /\ nodeLock' = [nodeLock EXCEPT ![n] = n]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [
              IdleOp EXCEPT !.status = "pending", !.kind = IF div THEN "snap_div_begun" ELSE "snap_begun",
                            !.targetSnap = c, !.branchSnap = IF div THEN headRef[n] ELSE NoSnap,
                            !.targetVerified = wsVerifiedTruth[n]]]
    /\ UNCHANGED <<snapVerifiedGhost, refVars, nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact, uuidUsed, hasDeletedAudit, lastTransitionValid, stepVars>>

SnapWriteBranchRef(n) ==
    /\ nodeState[n] = "ready" /\ nodeOp[n].status = "pending" /\ nodeOp[n].kind = "snap_div_begun"
    /\ branchRefs' = [branchRefs EXCEPT ![n] = @ \cup {nodeOp[n].branchSnap}]
    /\ nodeOp' = [nodeOp EXCEPT ![n].kind = "snap_branch_written"]
    /\ UNCHANGED <<gitVars, baseRef, headRef, cursorRef, cursorNextRef, userPins, nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact, uuidUsed, hasDeletedAudit, nodeLock, lastTransitionValid, stepVars>>

SnapAdvanceHeadRef(n) ==
    /\ nodeState[n] = "ready" /\ nodeOp[n].status = "pending" /\ nodeOp[n].kind \in {"snap_begun", "snap_branch_written"}
    /\ headRef' = [headRef EXCEPT ![n] = nodeOp[n].targetSnap]
    /\ nodeOp' = [nodeOp EXCEPT ![n].kind = "snap_head_written"]
    /\ UNCHANGED <<gitVars, baseRef, branchRefs, cursorRef, cursorNextRef, userPins, nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact, uuidUsed, hasDeletedAudit, nodeLock, lastTransitionValid, stepVars>>

SnapCommit(n) ==
    /\ nodeState[n] = "ready" /\ nodeOp[n].status = "pending" /\ nodeOp[n].kind = "snap_head_written"
    /\ LET c == nodeOp[n].targetSnap  seq == MaxSeqOf(steps, n) + 1 IN
       /\ snapVerifiedGhost' = [snapVerifiedGhost EXCEPT ![c] = wsVerifiedTruth[n]]
       /\ cursorRef' = [cursorRef EXCEPT ![n] = NoSnap] /\ nodeCursor' = [nodeCursor EXCEPT ![n] = c]
       /\ snapCache' = [snapCache EXCEPT ![n] = @ \cup {c}] /\ nodeOp' = [nodeOp EXCEPT ![n] = IdleOp]
       /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"] /\ wsDigest' = [wsDigest EXCEPT ![n] = TreeD(c)]
       /\ steps' = steps \cup {MakeStep(n, seq, NoStep, "snap", "done", wsDigest[n], TreeD(c), c, TRUE)}
    /\ UNCHANGED <<gitLive, gitParent, gitNode, baseRef, headRef, branchRefs, cursorNextRef, userPins, nodeState, nodeName, nodeOriginSha, nodeCacheIntact, uuidUsed, hasDeletedAudit, lastTransitionValid, wsVerifiedTruth, nodeOriginHasStep>>

RestoreBegin(n, c) ==
    /\ gitLive[c] /\ QuiescentReady(n) /\ (nodeCursor[n] # c \/ IsDirty(wsDigest[n]))
    /\ (ExecRows = {} \/ (\A p \in Pins : userPins[p] = NoSnap))
    /\ ExecCleanGreen /\ NoFaultOrDoctor /\ NoRunningExec /\ NoOtherDirty(n) /\ StepModeIdle
    /\ c \in ReachAllRoots /\ ~HasUnpurgedOrphan
    /\ nodeLock' = [nodeLock EXCEPT ![n] = n]
    /\ nodeOp' = [nodeOp EXCEPT ![n] = [
           IdleOp EXCEPT !.status = "pending", !.targetSnap = c,
                         !.kind = IF c \in ReachCore(n) THEN "restore_int_begun" ELSE "restore_ext_begun"]]
    /\ UNCHANGED <<gitVars, refVars, nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact, uuidUsed, hasDeletedAudit, lastTransitionValid, stepVars>>

RestoreExternalWriteCursorRef(n) ==
    /\ nodeState[n] = "ready" /\ nodeOp[n].status = "pending" /\ nodeOp[n].kind = "restore_ext_begun"
    /\ LET c == nodeOp[n].targetSnap IN
       /\ c \in ReachAllRoots /\ gitLive[c]
       /\ IF cursorRef[n] = NoSnap \/ cursorRef[n] = c
          THEN /\ cursorRef' = [cursorRef EXCEPT ![n] = c] /\ UNCHANGED cursorNextRef
          ELSE /\ cursorNextRef' = [cursorNextRef EXCEPT ![n] = c] /\ UNCHANGED cursorRef
       /\ nodeOp' = [nodeOp EXCEPT ![n].kind = "restore_ext_ref_written"]
    /\ UNCHANGED <<gitVars, baseRef, headRef, branchRefs, userPins, nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact, uuidUsed, hasDeletedAudit, nodeLock, lastTransitionValid, stepVars>>

RestoreCommit(n) ==
    /\ nodeState[n] = "ready" /\ nodeOp[n].status = "pending" /\ nodeOp[n].kind \in {"restore_int_begun", "restore_ext_ref_written"}
    /\ LET c == nodeOp[n].targetSnap  ext == (nodeOp[n].kind = "restore_ext_ref_written") IN
       /\ cursorRef' = [cursorRef EXCEPT ![n] = IF ext THEN c ELSE NoSnap]
       /\ cursorNextRef' = [cursorNextRef EXCEPT ![n] = NoSnap] /\ nodeCursor' = [nodeCursor EXCEPT ![n] = c]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = IdleOp] /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"]
       /\ wsDigest' = [wsDigest EXCEPT ![n] = TreeD(c)]
       /\ wsVerifiedTruth' = [wsVerifiedTruth EXCEPT ![n] = IsVerifiedInLedger(steps, n, TreeD(c))]
    /\ UNCHANGED <<gitVars, baseRef, headRef, branchRefs, userPins, nodeState, nodeName, nodeOriginSha, snapCache, nodeCacheIntact, uuidUsed, hasDeletedAudit, lastTransitionValid, nodeOriginHasStep, steps>>

PinSet(p, c) ==
    /\ userPins[p] = NoSnap /\ gitLive[c] /\ AllIdle /\ ExecCleanGreen
    /\ (\A m \in Nodes : ~IsDirty(wsDigest[m])) /\ c \in ReachPinTargets
    /\ userPins' = [userPins EXCEPT ![p] = c]
    /\ UNCHANGED <<gitVars, baseRef, headRef, branchRefs, cursorRef, cursorNextRef, dbVars, stepVars>>

Unpin(p) ==
    /\ StepModeIdle /\ NoRunningExec /\ (\A m \in Nodes : nodeCacheIntact[m]) /\ userPins[p] # NoSnap
    /\ userPins' = [userPins EXCEPT ![p] = NoSnap]
    /\ UNCHANGED <<gitVars, baseRef, headRef, branchRefs, cursorRef, cursorNextRef, dbVars, stepVars>>

RmStart(n) ==
    /\ StepModeIdle /\ NoDeleting /\ NoRunningExec /\ NoOtherDirty(n) /\ (\A m \in Nodes : nodeCacheIntact[m])
    /\ nodeState[n] \in {"ready", "corrupted"} /\ nodeOp[n].status = "none" /\ nodeLock[n] = "none"
    /\ LET ns == [nodeState EXCEPT ![n] = "deleting"] IN
       /\ nodeState' = ns /\ nodeLock' = [nodeLock EXCEPT ![n] = n]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = [IdleOp EXCEPT !.status = "pending", !.kind = "rm_deleting"]]
       /\ lastTransitionValid' = ValidStepCheck(ns, hasDeletedAudit)
    /\ UNCHANGED <<gitVars, refVars, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact, uuidUsed, hasDeletedAudit, stepVars>>

RmDeleteOwnRefs(n) ==
    /\ nodeState[n] = "deleting" /\ nodeOp[n].status = "pending" /\ nodeOp[n].kind = "rm_deleting"
    /\ baseRef' = [baseRef EXCEPT ![n] = NoSnap] /\ headRef' = [headRef EXCEPT ![n] = NoSnap]
    /\ branchRefs' = [branchRefs EXCEPT ![n] = {}]
    /\ cursorRef' = [cursorRef EXCEPT ![n] = NoSnap] /\ cursorNextRef' = [cursorNextRef EXCEPT ![n] = NoSnap]
    /\ nodeOp' = [nodeOp EXCEPT ![n].kind = "rm_refs_deleted"]
    /\ UNCHANGED <<gitVars, userPins, nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact, uuidUsed, hasDeletedAudit, nodeLock, lastTransitionValid, stepVars>>

RmComplete(n) ==
    /\ nodeState[n] = "deleting" /\ nodeOp[n].status = "pending" /\ nodeOp[n].kind = "rm_refs_deleted"
    /\ LET ns == [nodeState EXCEPT ![n] = "absent"]  del == [hasDeletedAudit EXCEPT ![n] = TRUE] IN
       /\ gitNode' = [c \in Snaps |-> IF gitNode[c] = n THEN "none" ELSE gitNode[c]]
       /\ nodeState' = ns /\ hasDeletedAudit' = del /\ nodeName' = [nodeName EXCEPT ![n] = "none"]
       /\ nodeOriginSha' = [nodeOriginSha EXCEPT ![n] = NoSnap] /\ nodeCursor' = [nodeCursor EXCEPT ![n] = NoSnap]
       /\ snapCache' = [snapCache EXCEPT ![n] = {}] /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![n] = TRUE]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = IdleOp] /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"]
       /\ wsDigest' = [wsDigest EXCEPT ![n] = NoDigest] /\ wsVerifiedTruth' = [wsVerifiedTruth EXCEPT ![n] = FALSE]
       /\ nodeOriginHasStep' = [nodeOriginHasStep EXCEPT ![n] = FALSE]
       /\ lastTransitionValid' = ValidStepCheck(ns, del)
    /\ UNCHANGED <<gitLive, gitParent, snapVerifiedGhost, refVars, uuidUsed, steps>>

RmFailToCorrupted(n) ==
    /\ nodeState[n] = "deleting" /\ nodeOp[n].status = "pending" /\ nodeOp[n].kind = "rm_deleting"
    /\ ExecRows = {} /\ (\A p \in Pins : userPins[p] = NoSnap) /\ NoFaultOrDoctor
    /\ LET ns == [nodeState EXCEPT ![n] = "corrupted"] IN
       /\ nodeState' = ns /\ nodeLock' = [nodeLock EXCEPT ![n] = "none"]
       /\ nodeOp' = [nodeOp EXCEPT ![n].status = "needs_doctor"]
       /\ lastTransitionValid' = ValidStepCheck(ns, hasDeletedAudit)
    /\ UNCHANGED <<gitVars, refVars, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact, uuidUsed, hasDeletedAudit, stepVars>>

-----------------------------------------------------------------------------
(* Adversarial `git gc`, crashes, cache drop, `doctor`, and orphan-step GC *)

GitGcPruneUnreachable ==
    LET dead == {c \in Snaps : gitLive[c] /\ c \notin ReachAllRoots /\ ~LiveInFlightTarget(c)} IN
    /\ dead # {}
    /\ gitLive' = [c \in Snaps |-> IF c \in dead THEN FALSE ELSE gitLive[c]]
    /\ gitParent' = [c \in Snaps |-> IF c \in dead THEN NoSnap ELSE gitParent[c]]
    /\ gitNode' = [c \in Snaps |-> IF c \in dead THEN "none" ELSE gitNode[c]]
    /\ snapVerifiedGhost' = [c \in Snaps |-> IF c \in dead THEN FALSE ELSE snapVerifiedGhost[c]]
    /\ UNCHANGED <<refVars, dbVars, stepVars>>

CrashNodeOp(n) ==
    /\ nodeOp[n].status = "pending" /\ NoFaultOrDoctor
    /\ ( ( ((\A p \in Pins : userPins[p] = NoSnap) \/ nodeOp[n].originKind = "pin")
           /\ (ExecRows = {} \/ (nodeOp[n].kind = "snap_head_written" /\ Cardinality(ExecRows) = 1)) )
         \/ (nodeOp[n].kind \in {"create_reserved", "restore_ext_begun"}
             /\ (~gitLive[nodeOp[n].targetSnap] \/ nodeOp[n].targetSnap \notin ReachAllRoots)) )
    /\ LET src == nodeOp[n].srcNode IN
       /\ nodeOp' = [nodeOp EXCEPT ![n].status = "needs_doctor", ![n].srcNode = "none"]
       /\ nodeLock' = IF src # "none" THEN [nodeLock EXCEPT ![src] = "none", ![n] = "none"] ELSE [nodeLock EXCEPT ![n] = "none"]
    /\ UNCHANGED <<gitVars, refVars, nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact, uuidUsed, hasDeletedAudit, lastTransitionValid, stepVars>>

FaultDropSnapCache(n) ==
    /\ QuiescentReady(n) /\ snapCache[n] # {} /\ ExecRows = {} /\ AllIdle
    /\ (\A m \in Nodes : ~IsDirty(wsDigest[m])) /\ ~HasUnpurgedOrphan
    /\ snapCache' = [snapCache EXCEPT ![n] = {}] /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![n] = FALSE]
    /\ UNCHANGED <<gitVars, refVars, nodeState, nodeName, nodeOriginSha, nodeCursor, uuidUsed, hasDeletedAudit, nodeOp, nodeLock, lastTransitionValid, stepVars>>

DoctorRebuildCache(n) ==
    /\ nodeState[n] = "ready" /\ nodeOp[n].status = "none" /\ ~nodeCacheIntact[n]
    /\ snapCache' = [snapCache EXCEPT ![n] = RebuildCacheFromGit(n)]
    /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![n] = TRUE]
    /\ UNCHANGED <<gitVars, refVars, nodeState, nodeName, nodeOriginSha, nodeCursor, uuidUsed, hasDeletedAudit, nodeOp, nodeLock, lastTransitionValid, stepVars>>

DoctorRepairCreateAbort(n) ==
    /\ nodeState[n] = "creating" /\ nodeOp[n].status = "needs_doctor"
    /\ LET ns == [nodeState EXCEPT ![n] = "absent"] IN
       /\ gitNode' = [c \in Snaps |-> IF gitNode[c] = n THEN "none" ELSE gitNode[c]]
       /\ baseRef' = [baseRef EXCEPT ![n] = NoSnap] /\ headRef' = [headRef EXCEPT ![n] = NoSnap]
       /\ branchRefs' = [branchRefs EXCEPT ![n] = {}]
       /\ cursorRef' = [cursorRef EXCEPT ![n] = NoSnap] /\ cursorNextRef' = [cursorNextRef EXCEPT ![n] = NoSnap]
       /\ nodeState' = ns /\ nodeName' = [nodeName EXCEPT ![n] = "none"] /\ nodeOriginSha' = [nodeOriginSha EXCEPT ![n] = NoSnap]
       /\ snapCache' = [snapCache EXCEPT ![n] = {}] /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![n] = TRUE]
       /\ nodeOp' = [nodeOp EXCEPT ![n] = IdleOp] /\ lastTransitionValid' = ValidStepCheck(ns, hasDeletedAudit)
    /\ UNCHANGED <<gitLive, gitParent, snapVerifiedGhost, userPins, nodeCursor, uuidUsed, hasDeletedAudit, nodeLock, stepVars>>

DoctorRepairSnap(n) ==
    /\ nodeState[n] = "ready" /\ nodeOp[n].status = "needs_doctor"
    /\ nodeOp[n].kind \in {"snap_begun", "snap_div_begun", "snap_branch_written", "snap_head_written"}
    /\ IF nodeOp[n].kind = "snap_head_written"
       THEN LET c == headRef[n]  seq == MaxSeqOf(steps, n) + 1 IN
            /\ snapVerifiedGhost' = [snapVerifiedGhost EXCEPT ![c] = wsVerifiedTruth[n]]
            /\ cursorRef' = [cursorRef EXCEPT ![n] = NoSnap] /\ nodeCursor' = [nodeCursor EXCEPT ![n] = c]
            /\ snapCache' = [snapCache EXCEPT ![n] = @ \cup {c}] /\ wsDigest' = [wsDigest EXCEPT ![n] = TreeD(c)]
            /\ steps' = steps \cup {MakeStep(n, seq, NoStep, "snap", "done", wsDigest[n], TreeD(c), c, TRUE)}
            /\ UNCHANGED branchRefs
       ELSE /\ branchRefs' = IF nodeOp[n].kind = "snap_branch_written" THEN [branchRefs EXCEPT ![n] = @ \ {nodeOp[n].branchSnap}] ELSE branchRefs
            /\ UNCHANGED <<snapVerifiedGhost, cursorRef, nodeCursor, snapCache, wsDigest, steps>>
    /\ nodeOp' = [nodeOp EXCEPT ![n] = IdleOp]
    /\ UNCHANGED <<gitLive, gitParent, gitNode, baseRef, headRef, cursorNextRef, userPins, nodeState, nodeName, nodeOriginSha, nodeCacheIntact, uuidUsed, hasDeletedAudit, nodeLock, lastTransitionValid, wsVerifiedTruth, nodeOriginHasStep>>

DoctorRepairRestoreAbort(n) ==
    /\ nodeState[n] = "ready" /\ nodeOp[n].status = "needs_doctor"
    /\ nodeOp[n].kind \in {"restore_int_begun", "restore_ext_begun", "restore_ext_ref_written"}
    /\ cursorNextRef' = [cursorNextRef EXCEPT ![n] = NoSnap]
    /\ cursorRef' = [cursorRef EXCEPT ![n] = IF nodeCursor[n] \in ReachCore(n) THEN NoSnap ELSE nodeCursor[n]]
    /\ nodeOp' = [nodeOp EXCEPT ![n] = IdleOp]
    /\ UNCHANGED <<gitVars, baseRef, headRef, branchRefs, userPins, nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact, uuidUsed, hasDeletedAudit, nodeLock, lastTransitionValid, stepVars>>

DoctorRepairRmOrCorrupted(n) ==
    /\ nodeOp[n].status = "needs_doctor" /\ nodeState[n] \in {"deleting", "corrupted"}
    /\ IF nodeState[n] = "corrupted"
       THEN /\ nodeOp' = [nodeOp EXCEPT ![n] = IdleOp]
            /\ UNCHANGED <<gitNode, refVars, nodeState, nodeName, nodeOriginSha, nodeCursor, snapCache, nodeCacheIntact, uuidUsed, hasDeletedAudit, lastTransitionValid, stepVars>>
       ELSE LET ns == [nodeState EXCEPT ![n] = "absent"]  del == [hasDeletedAudit EXCEPT ![n] = TRUE] IN
            /\ gitNode' = [c \in Snaps |-> IF gitNode[c] = n THEN "none" ELSE gitNode[c]]
            /\ baseRef' = [baseRef EXCEPT ![n] = NoSnap] /\ headRef' = [headRef EXCEPT ![n] = NoSnap]
            /\ branchRefs' = [branchRefs EXCEPT ![n] = {}]
            /\ cursorRef' = [cursorRef EXCEPT ![n] = NoSnap] /\ cursorNextRef' = [cursorNextRef EXCEPT ![n] = NoSnap]
            /\ nodeState' = ns /\ hasDeletedAudit' = del
            /\ nodeName' = [nodeName EXCEPT ![n] = "none"] /\ nodeOriginSha' = [nodeOriginSha EXCEPT ![n] = NoSnap]
            /\ nodeCursor' = [nodeCursor EXCEPT ![n] = NoSnap] /\ snapCache' = [snapCache EXCEPT ![n] = {}]
            /\ nodeCacheIntact' = [nodeCacheIntact EXCEPT ![n] = TRUE] /\ nodeOp' = [nodeOp EXCEPT ![n] = IdleOp]
            /\ wsDigest' = [wsDigest EXCEPT ![n] = NoDigest] /\ wsVerifiedTruth' = [wsVerifiedTruth EXCEPT ![n] = FALSE]
            /\ nodeOriginHasStep' = [nodeOriginHasStep EXCEPT ![n] = FALSE] /\ lastTransitionValid' = ValidStepCheck(ns, del)
            /\ UNCHANGED <<userPins, uuidUsed, steps>>
    /\ UNCHANGED <<gitLive, gitParent, snapVerifiedGhost, nodeLock>>

PurgeOrphanSteps ==
    /\ AllIdle
    /\ LET purgeNodes == {n \in Nodes : ~IsNodeProtectedForSteps(n) /\ StepsOf(steps, n) # {}}
           rem        == {s \in steps : s.node \notin purgeNodes}
           probeNode  == CHOOSE x \in Nodes : TRUE
       IN
       /\ purgeNodes # {}
       /\ steps' = rem
       /\ snapVerifiedGhost' = [c \in Snaps |-> snapVerifiedGhost[c] /\ IsVerifiedInLedger(rem, probeNode, TreeD(c))]
    /\ UNCHANGED <<gitLive, gitParent, gitNode, refVars, dbVars, wsDigest, wsVerifiedTruth, nodeOriginHasStep>>

QuiescentEnd ==
    /\ (\E n \in Nodes : uuidUsed[n])
    /\ \A n \in Nodes : nodeState[n] = "absent" /\ nodeOp[n].status = "none"
    /\ steps = {} /\ (\A p \in Pins : userPins[p] = NoSnap) /\ (\A c \in Snaps : ~gitLive[c])
    /\ UNCHANGED vars

-----------------------------------------------------------------------------
(* Next-state relation *)

Next ==
    \/ \E n \in Nodes, nm \in Names, c \in Snaps : CreateHostBegin(n, nm, c)
    \/ \E src, new \in Nodes, nm \in Names : CreateFromWsBegin(src, new, nm)
    \/ \E src, new \in Nodes, nm \in Names, c \in Snaps : CreateFromSnapBegin(src, new, nm, c)
    \/ \E p \in Pins, new \in Nodes, nm \in Names : CreateFromPinBegin(p, new, nm)
    \/ \E n \in Nodes :
        \/ CreateWriteRefs(n) \/ CreateCommitReady(n)
        \/ EditMakeDirty(n) \/ ExecBegin(n)
        \/ \E ok, mut \in BOOLEAN : ExecFinish(n, ok, mut)
        \/ ExecLost(n) \/ PruneExecSteps(n)
        \/ \E c \in Snaps : SnapBegin(n, c)
        \/ SnapWriteBranchRef(n) \/ SnapAdvanceHeadRef(n) \/ SnapCommit(n)
        \/ \E c \in Snaps : RestoreBegin(n, c)
        \/ RestoreExternalWriteCursorRef(n) \/ RestoreCommit(n)
        \/ RmStart(n) \/ RmDeleteOwnRefs(n) \/ RmComplete(n) \/ RmFailToCorrupted(n)
        \/ CrashNodeOp(n) \/ FaultDropSnapCache(n) \/ DoctorRebuildCache(n)
        \/ DoctorRepairCreateAbort(n) \/ DoctorRepairSnap(n)
        \/ DoctorRepairRestoreAbort(n) \/ DoctorRepairRmOrCorrupted(n)
    \/ PurgeOrphanSteps
    \/ \E p \in Pins, c \in Snaps : PinSet(p, c)
    \/ \E p \in Pins : Unpin(p)
    \/ GitGcPruneUnreachable
    \/ QuiescentEnd

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* 19 Safety Invariants (14 Lifecycle/Git-Root + 5 Markov Step Causal Ledger) *)

TypeOK ==
    /\ gitLive \in [Snaps -> BOOLEAN] /\ gitParent \in [Snaps -> Snaps \cup {NoSnap}]
    /\ gitNode \in [Snaps -> Nodes \cup {"none"}] /\ snapVerifiedGhost \in [Snaps -> BOOLEAN]
    /\ baseRef \in [Nodes -> Snaps \cup {NoSnap}] /\ headRef \in [Nodes -> Snaps \cup {NoSnap}]
    /\ branchRefs \in [Nodes -> SUBSET Snaps]
    /\ cursorRef \in [Nodes -> Snaps \cup {NoSnap}] /\ cursorNextRef \in [Nodes -> Snaps \cup {NoSnap}]
    /\ userPins \in [Pins -> Snaps \cup {NoSnap}]
    /\ nodeState \in [Nodes -> NodeStates] /\ nodeName \in [Nodes -> Names \cup {"none"}]
    /\ nodeOriginSha \in [Nodes -> Snaps \cup {NoSnap}] /\ nodeCursor \in [Nodes -> Snaps \cup {NoSnap}]
    /\ snapCache \in [Nodes -> SUBSET Snaps] /\ nodeCacheIntact \in [Nodes -> BOOLEAN]
    /\ uuidUsed \in [Nodes -> BOOLEAN] /\ hasDeletedAudit \in [Nodes -> BOOLEAN]
    /\ nodeLock \in [Nodes -> Nodes \cup {"none"}]
    /\ lastTransitionValid \in BOOLEAN
    /\ wsVerifiedTruth \in [Nodes -> BOOLEAN] /\ nodeOriginHasStep \in [Nodes -> BOOLEAN]
    /\ \A n \in Nodes : MaxSeqOf(steps, n) \in 0..MaxStepSeq

ValidNodeTransitions == lastTransitionValid

NoActiveNameCollision ==
    \A n1, n2 \in Nodes :
        (n1 # n2 /\ nodeState[n1] # "absent" /\ nodeState[n2] # "absent") => nodeName[n1] # nodeName[n2]

SinglePendingOpPerNode ==
    \A n \in Nodes : nodeOp[n].status = "pending" => nodeLock[n] = n

LockHierarchyDeadlockFree ==
    /\ \A n \in Nodes : nodeLock[n] # "none" => nodeState[nodeLock[n]] # "absent"
    /\ \A a, b \in Nodes : (a # b /\ nodeLock[a] = b) => (nodeState[a] = "ready" /\ nodeState[b] = "creating" /\ nodeLock[b] = b)

LiveWorkspaceBaseReachable ==
    \A n \in Nodes : nodeState[n] = "ready" =>
        /\ baseRef[n] \in Snaps /\ gitLive[baseRef[n]] /\ baseRef[n] \in ReachAllRoots
        /\ (nodeOriginSha[n] # NoSnap => (gitLive[nodeOriginSha[n]] /\ nodeOriginSha[n] \in ReachAllRoots))

LiveWorkspaceCursorReachable ==
    \A n \in Nodes : nodeState[n] = "ready" =>
        /\ nodeCursor[n] \in Snaps /\ gitLive[nodeCursor[n]] /\ nodeCursor[n] \in ReachAllRoots
        /\ (nodeOp[n].status = "none" => (nodeCursor[n] \in ReachCore(n) \/ cursorRef[n] = nodeCursor[n]))

AllRootsPointToLiveCommits ==
    /\ \A n \in Nodes :
        /\ (baseRef[n] # NoSnap => gitLive[baseRef[n]]) /\ (headRef[n] # NoSnap => gitLive[headRef[n]])
        /\ (\A c \in branchRefs[n] : gitLive[c])
        /\ (cursorRef[n] # NoSnap => gitLive[cursorRef[n]]) /\ (cursorNextRef[n] # NoSnap => gitLive[cursorNextRef[n]])
    /\ \A p \in Pins : userPins[p] # NoSnap => gitLive[userPins[p]]

ReachableDagClosed ==
    \A c \in ReachAllRoots :
        /\ gitLive[c]
        /\ (gitParent[c] # NoSnap => (gitLive[gitParent[c]] /\ gitParent[c] \in ReachAllRoots))
        /\ c \notin AncOrSelf(gitParent[c])

DivergentHeadOnlyAfterBranch ==
    \A n \in Nodes :
        /\ (nodeOp[n].status \in {"pending", "needs_doctor"} /\ nodeOp[n].branchSnap # NoSnap /\ headRef[n] = nodeOp[n].targetSnap)
            => nodeOp[n].branchSnap \in branchRefs[n]
        /\ (headRef[n] # NoSnap /\ headRef[n] \in branchRefs[n]) =>
            (nodeOp[n].status \in {"pending", "needs_doctor"} /\ nodeOp[n].branchSnap = headRef[n])

NoLeakedRefsOnAbsentNode ==
    \A n \in Nodes : nodeState[n] = "absent" =>
        baseRef[n] = NoSnap /\ headRef[n] = NoSnap /\ branchRefs[n] = {} /\ cursorRef[n] = NoSnap /\ cursorNextRef[n] = NoSnap

SnapCacheSubsetOfOwnedReachable ==
    \A n \in Nodes : nodeState[n] \in {"absent", "creating", "ready"} =>
        \A c \in snapCache[n] : gitLive[c] /\ gitNode[c] = n /\ c \in ReachCore(n)

DoctorRebuildMatchesOwnedGitCommits ==
    \A n \in Nodes : (nodeState[n] # "absent" /\ nodeOp[n].status = "none") =>
        /\ RebuildCacheFromGit(n) = {c \in Snaps : gitLive[c] /\ gitNode[c] = n /\ c \in ReachCore(n)}
        /\ ((nodeState[n] \in {"creating", "ready"} /\ nodeCacheIntact[n]) => snapCache[n] = RebuildCacheFromGit(n))

NoOpOnAbsentNode ==
    \A n \in Nodes : nodeState[n] = "absent" =>
        nodeOp[n].status = "none" /\ nodeName[n] = "none" /\ nodeOriginSha[n] = NoSnap /\ nodeCursor[n] = NoSnap /\ snapCache[n] = {} /\ nodeLock[n] = "none"

MarkovSnapPreservesVerified ==
    \A n \in Nodes : (nodeState[n] = "ready" /\ wsVerifiedTruth[n]) => IsVerifiedInLedger(steps, n, wsDigest[n])

MutatingOrFailedExecNeverVerifies ==
    \A n \in Nodes : nodeState[n] = "ready" =>
        /\ (~wsVerifiedTruth[n] /\ IsDirty(wsDigest[n])) => ~IsVerifiedInLedger(steps, n, wsDigest[n])
        /\ \A e \in ObservedExecSteps(steps, n, wsDigest[n]) : (e.status = "done" /\ e.exitOk) => (e.beforeD = e.afterD)

RestorableIffCleanAtCursor ==
    \A n \in Nodes : nodeState[n] = "ready" => ((~IsDirty(wsDigest[n])) <=> (wsDigest[n] = TreeD(nodeCursor[n])))

PrunePreservesVerifiedAndForkLineage ==
    /\ \A s \in steps : s.originStepId # NoStep =>
        s.act = "create" /\ (\E p \in steps : p.id = s.originStepId /\ p.node # s.node)
    /\ \A n \in Nodes : (nodeState[n] = "ready" /\ wsVerifiedTruth[n]) => IsVerifiedInLedger(steps, n, wsDigest[n])

CausalLineageIntactAcrossFork ==
    \A n \in Nodes : (nodeState[n] = "ready" /\ nodeOriginHasStep[n]) =>
        \E c \in StepsOf(steps, n) :
            /\ c.act = "create" /\ c.originStepId # NoStep
            /\ "DANGLING" \notin AncestorNodesOfStep(steps, c.originStepId)
            /\ n \notin AncestorNodesOfStep(steps, c.originStepId)

=============================================================================
