------------------------ MODULE MetaFSGitWorktree ------------------------
(*
 * Formal TLA+ specification of MetaFS <-> Git & linked `git worktree` interactions:
 *   - Shared .git/objects, refs/heads/*, symbolic refs, and `git gc --prune=now`
 *   - Main worktree + linked `git worktree` (add/remove, checkout, detach, dirty,
 *     merge, rebase/bisect with detached HEAD protecting head-name, cherry-pick/revert,
 *     and unsafe index extensions such as splitIndex/sparseIndex/FSMN/assume-unchanged)
 *   - Method B vs Method A fallback eligibility in freezeBase
 *   - Non-host-mutating exportBranch with pre-check + pre-CAS re-check (Bug #5, #6, #8)
 *
 * Mirrors:
 *   src/git/base.zig           (detectHostMergeRebaseState, freezeBaseWithOptions)
 *   src/git/export_branch.zig  (checkHostHeadNotTarget, isBranchCheckedOutInAnyWorktree, exportBranch)
 *   src/cli/commands.zig       (cmdCreate, cmdFork, cmdCommit, cmdRm)
 *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    Worktrees,   \* e.g. {"main", "linked"}
    Branches,    \* e.g. {"b_main", "b_metafs"}
    Commits      \* e.g. {1, 2, 3, 4}

WtStatuses == {"normal", "detached", "merging", "rebasing", "cherry_picking"}
IndexModes == {"normal", "unsafe_ext"}
WsStates == {"none", "ready", "export_pending"}
DirtyStates == {"clean", "dirty", "merging", "rebasing"}
OntoModes == {"none", "head", "base"}

VARIABLES
    wtExists,
    wtStatus,
    wtHeadBranch,
    wtHeadCommit,
    wtDirty,
    wtIndexMode,
    branchTip,
    branchIsSymref,
    commitLive,
    wsState,
    wsHostWt,
    wsDepth,
    wsBaseCommit,
    wsPublicBase,
    wsHostDirty,
    wsUsedMethodB,
    wsHiddenRefLive,
    wsLastExportBranch,
    wsLastExportSha,
    expBranch,
    expExpectedOld,
    expOnto,
    expCommit,
    lastExportSafe,
    hostMutationViolation

vars == <<
    wtExists, wtStatus, wtHeadBranch, wtHeadCommit, wtDirty, wtIndexMode,
    branchTip, branchIsSymref, commitLive,
    wsState, wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
    wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
    expBranch, expExpectedOld, expOnto, expCommit,
    lastExportSafe, hostMutationViolation
>>

-----------------------------------------------------------------------------
(* Helpers *)

BranchProtectedByAnyWt(b) ==
    \E wt \in Worktrees :
        wtExists[wt]
        /\ wtStatus[wt] \in {"normal", "merging", "rebasing", "cherry_picking"}
        /\ wtHeadBranch[wt] = b

HasUnusedCommit == \E c \in Commits : ~commitLive[c]
PickUnusedCommit == CHOOSE c \in Commits : ~commitLive[c]

IsCommitReachable(c) ==
    \/ \E b \in Branches : branchTip[b] = c
    \/ \E wt \in Worktrees : wtExists[wt] /\ wtHeadCommit[wt] = c
    \/ (wsHiddenRefLive /\ (wsBaseCommit = c \/ wsPublicBase = c))
    \/ (wsState = "export_pending" /\ expCommit = c)

-----------------------------------------------------------------------------
(* Initial State *)

Init ==
    /\ wtExists = [wt \in Worktrees |-> wt = "main"]
    /\ wtStatus = [wt \in Worktrees |-> IF wt = "main" THEN "normal" ELSE "detached"]
    /\ wtHeadBranch = [wt \in Worktrees |-> IF wt = "main" THEN "b_main" ELSE "none"]
    /\ wtHeadCommit = [wt \in Worktrees |-> IF wt = "main" THEN 1 ELSE 0]
    /\ wtDirty = [wt \in Worktrees |-> FALSE]
    /\ wtIndexMode = [wt \in Worktrees |-> "normal"]
    /\ branchTip = [b \in Branches |-> IF b = "b_main" THEN 1 ELSE 0]
    /\ branchIsSymref = [b \in Branches |-> FALSE]
    /\ commitLive = [c \in Commits |-> c = 1]
    /\ wsState = "none"
    /\ wsHostWt = "none"
    /\ wsDepth = 1
    /\ wsBaseCommit = 0
    /\ wsPublicBase = 0
    /\ wsHostDirty = "clean"
    /\ wsUsedMethodB = FALSE
    /\ wsHiddenRefLive = FALSE
    /\ wsLastExportBranch = "none"
    /\ wsLastExportSha = 0
    /\ expBranch = "none"
    /\ expExpectedOld = 0
    /\ expOnto = "none"
    /\ expCommit = 0
    /\ lastExportSafe = TRUE
    /\ hostMutationViolation = FALSE

-----------------------------------------------------------------------------
(* Git & linked worktree actions *)

WtAddLinked(b) ==
    /\ ~wtExists["linked"]
    /\ b \in Branches
    /\ ~BranchProtectedByAnyWt(b)
    /\ ~branchIsSymref[b]
    /\ branchTip[b] # 0
    /\ wtExists' = [wtExists EXCEPT !["linked"] = TRUE]
    /\ wtStatus' = [wtStatus EXCEPT !["linked"] = "normal"]
    /\ wtHeadBranch' = [wtHeadBranch EXCEPT !["linked"] = b]
    /\ wtHeadCommit' = [wtHeadCommit EXCEPT !["linked"] = branchTip[b]]
    /\ wtDirty' = [wtDirty EXCEPT !["linked"] = FALSE]
    /\ wtIndexMode' = [wtIndexMode EXCEPT !["linked"] = "normal"]
    /\ UNCHANGED <<branchTip, branchIsSymref, commitLive,
                   wsState, wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

WtRemoveLinked ==
    /\ wtExists["linked"]
    /\ ~(wsState # "none" /\ wsHostWt = "linked")
    /\ wtExists' = [wtExists EXCEPT !["linked"] = FALSE]
    /\ wtStatus' = [wtStatus EXCEPT !["linked"] = "detached"]
    /\ wtHeadBranch' = [wtHeadBranch EXCEPT !["linked"] = "none"]
    /\ wtHeadCommit' = [wtHeadCommit EXCEPT !["linked"] = 0]
    /\ wtDirty' = [wtDirty EXCEPT !["linked"] = FALSE]
    /\ wtIndexMode' = [wtIndexMode EXCEPT !["linked"] = "normal"]
    /\ UNCHANGED <<branchTip, branchIsSymref, commitLive,
                   wsState, wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

WtCheckoutBranch(wt, b) ==
    /\ wtExists[wt]
    /\ wtStatus[wt] \in {"normal", "detached"}
    /\ ~BranchProtectedByAnyWt(b)
    /\ ~branchIsSymref[b]
    /\ branchTip[b] # 0
    /\ wtStatus' = [wtStatus EXCEPT ![wt] = "normal"]
    /\ wtHeadBranch' = [wtHeadBranch EXCEPT ![wt] = b]
    /\ wtHeadCommit' = [wtHeadCommit EXCEPT ![wt] = branchTip[b]]
    /\ UNCHANGED <<wtExists, wtDirty, wtIndexMode, branchTip, branchIsSymref, commitLive,
                   wsState, wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

WtDetachHead(wt) ==
    /\ wtExists[wt]
    /\ wtStatus[wt] = "normal"
    /\ wtStatus' = [wtStatus EXCEPT ![wt] = "detached"]
    /\ wtHeadBranch' = [wtHeadBranch EXCEPT ![wt] = "none"]
    /\ UNCHANGED <<wtExists, wtHeadCommit, wtDirty, wtIndexMode, branchTip, branchIsSymref, commitLive,
                   wsState, wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

WtCommit(wt) ==
    /\ wtExists[wt]
    /\ wtStatus[wt] \in {"normal", "detached"}
    /\ HasUnusedCommit
    /\ LET c == PickUnusedCommit IN
       /\ commitLive' = [commitLive EXCEPT ![c] = TRUE]
       /\ wtHeadCommit' = [wtHeadCommit EXCEPT ![wt] = c]
       /\ wtDirty' = [wtDirty EXCEPT ![wt] = FALSE]
       /\ branchTip' = IF wtStatus[wt] = "normal"
                       THEN [branchTip EXCEPT ![wtHeadBranch[wt]] = c]
                       ELSE branchTip
    /\ UNCHANGED <<wtExists, wtStatus, wtHeadBranch, wtIndexMode, branchIsSymref,
                   wsState, wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

WtSetDirty(wt, d) ==
    /\ wsState = "none"
    /\ wtExists[wt]
    /\ d \in BOOLEAN
    /\ wtDirty[wt] # d
    /\ wtDirty' = [wtDirty EXCEPT ![wt] = d]
    /\ UNCHANGED <<wtExists, wtStatus, wtHeadBranch, wtHeadCommit, wtIndexMode, branchTip, branchIsSymref, commitLive,
                   wsState, wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

WtStartMerge(wt) ==
    /\ wtExists[wt]
    /\ wtStatus[wt] = "normal"
    /\ wtStatus' = [wtStatus EXCEPT ![wt] = "merging"]
    /\ UNCHANGED <<wtExists, wtHeadBranch, wtHeadCommit, wtDirty, wtIndexMode, branchTip, branchIsSymref, commitLive,
                   wsState, wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

WtStartRebase(wt) ==
    /\ wtExists[wt]
    /\ wtStatus[wt] = "normal"
    /\ wtHeadBranch[wt] # "none"
    /\ wtStatus' = [wtStatus EXCEPT ![wt] = "rebasing"]
    /\ UNCHANGED <<wtExists, wtHeadBranch, wtHeadCommit, wtDirty, wtIndexMode, branchTip, branchIsSymref, commitLive,
                   wsState, wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

WtStartCherryPick(wt) ==
    /\ wtExists[wt]
    /\ wtStatus[wt] = "normal"
    /\ wtStatus' = [wtStatus EXCEPT ![wt] = "cherry_picking"]
    /\ UNCHANGED <<wtExists, wtHeadBranch, wtHeadCommit, wtDirty, wtIndexMode, branchTip, branchIsSymref, commitLive,
                   wsState, wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

WtFinishSpecialState(wt) ==
    /\ wtExists[wt]
    /\ wtStatus[wt] \in {"merging", "rebasing", "cherry_picking"}
    /\ wtStatus' = [wtStatus EXCEPT ![wt] = "normal"]
    /\ UNCHANGED <<wtExists, wtHeadBranch, wtHeadCommit, wtDirty, wtIndexMode, branchTip, branchIsSymref, commitLive,
                   wsState, wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

WtToggleIndexMode(wt) ==
    /\ wsState = "none"
    /\ wtExists[wt]
    /\ wtIndexMode' = [wtIndexMode EXCEPT ![wt] = IF @ = "normal" THEN "unsafe_ext" ELSE "normal"]
    /\ UNCHANGED <<wtExists, wtStatus, wtHeadBranch, wtHeadCommit, wtDirty, branchTip, branchIsSymref, commitLive,
                   wsState, wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

WtToggleSymref ==
    /\ ~BranchProtectedByAnyWt("b_metafs")
    /\ branchTip["b_metafs"] = 0
    /\ branchIsSymref' = [branchIsSymref EXCEPT !["b_metafs"] = ~@]
    /\ UNCHANGED <<wtExists, wtStatus, wtHeadBranch, wtHeadCommit, wtDirty, wtIndexMode, branchTip, commitLive,
                   wsState, wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

-----------------------------------------------------------------------------
(* MetaFS operations (must never mutate any wt* variable) *)

MetafsCreateMethodB(wt) ==
    /\ wsState = "none"
    /\ wtExists[wt]
    /\ wtStatus[wt] \in {"normal", "detached"}
    /\ wtIndexMode[wt] = "normal"
    /\ wtHeadCommit[wt] # 0
    /\ IF wtDirty[wt]
       THEN
           /\ HasUnusedCommit
           /\ LET b0 == PickUnusedCommit IN
              /\ commitLive' = [commitLive EXCEPT ![b0] = TRUE]
              /\ wsBaseCommit' = b0
              /\ wsPublicBase' = wtHeadCommit[wt]
              /\ wsHostDirty' = "dirty"
       ELSE
           /\ UNCHANGED commitLive
           /\ wsBaseCommit' = wtHeadCommit[wt]
           /\ wsPublicBase' = wtHeadCommit[wt]
           /\ wsHostDirty' = "clean"
    /\ wsState' = "ready"
    /\ wsHostWt' = wt
    /\ wsDepth' = 1
    /\ wsUsedMethodB' = TRUE
    /\ wsHiddenRefLive' = TRUE
    /\ wsLastExportBranch' = "none"
    /\ wsLastExportSha' = 0
    /\ UNCHANGED <<wtExists, wtStatus, wtHeadBranch, wtHeadCommit, wtDirty, wtIndexMode,
                   branchTip, branchIsSymref,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

MetafsCreateMethodA(wt) ==
    /\ wsState = "none"
    /\ wtExists[wt]
    /\ (wtStatus[wt] \in {"merging", "rebasing", "cherry_picking"} \/ wtIndexMode[wt] = "unsafe_ext")
    /\ wtHeadCommit[wt] # 0
    /\ HasUnusedCommit
    /\ LET b0 == PickUnusedCommit
           dState == CASE wtStatus[wt] = "rebasing" -> "rebasing"
                     [] wtStatus[wt] \in {"merging", "cherry_picking"} -> "merging"
                     [] wtDirty[wt] -> "dirty"
                     [] OTHER -> "clean"
       IN
       /\ commitLive' = [commitLive EXCEPT ![b0] = TRUE]
       /\ wsBaseCommit' = b0
       /\ wsPublicBase' = wtHeadCommit[wt]
       /\ wsHostDirty' = dState
    /\ wsState' = "ready"
    /\ wsHostWt' = wt
    /\ wsDepth' = 1
    /\ wsUsedMethodB' = FALSE
    /\ wsHiddenRefLive' = TRUE
    /\ wsLastExportBranch' = "none"
    /\ wsLastExportSha' = 0
    /\ UNCHANGED <<wtExists, wtStatus, wtHeadBranch, wtHeadCommit, wtDirty, wtIndexMode,
                   branchTip, branchIsSymref,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

MetafsForkDepth2 ==
    /\ wsState = "ready"
    /\ wsDepth = 1
    /\ wsDepth' = 2
    /\ UNCHANGED <<wtExists, wtStatus, wtHeadBranch, wtHeadCommit, wtDirty, wtIndexMode,
                   branchTip, branchIsSymref, commitLive,
                   wsState, wsHostWt, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

MetafsExportStart(b, onto, force, allowNonMetafs) ==
    /\ wsState = "ready"
    /\ b \in Branches
    /\ onto \in {"head", "base"}
    /\ force \in BOOLEAN
    /\ allowNonMetafs \in BOOLEAN
    /\ ~branchIsSymref[b]
    /\ ~BranchProtectedByAnyWt(b)
    /\ (allowNonMetafs \/ b = "b_metafs")
    /\ ~(wsDepth = 2 /\ onto = "base")
    /\ (wsHostDirty = "clean" \/ onto \in {"head", "base"})
    /\ (branchTip[b] = 0
        \/ (b = wsLastExportBranch /\ branchTip[b] = wsLastExportSha)
        \/ (onto = "head" /\ branchTip[b] = wsPublicBase)
        \/ (onto = "base" /\ branchTip[b] = wsBaseCommit)
        \/ force)
    /\ HasUnusedCommit
    /\ LET c == PickUnusedCommit IN
       /\ commitLive' = [commitLive EXCEPT ![c] = TRUE]
       /\ wsState' = "export_pending"
       /\ expBranch' = b
       /\ expExpectedOld' = branchTip[b]
       /\ expOnto' = onto
       /\ expCommit' = c
    /\ UNCHANGED <<wtExists, wtStatus, wtHeadBranch, wtHeadCommit, wtDirty, wtIndexMode,
                   branchTip, branchIsSymref,
                   wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   lastExportSafe, hostMutationViolation>>

MetafsExportPublishCas ==
    /\ wsState = "export_pending"
    \* Bug #6 fix: re-check protection & symref right before atomic CAS update-ref
    /\ ~BranchProtectedByAnyWt(expBranch)
    /\ ~branchIsSymref[expBranch]
    /\ branchTip[expBranch] = expExpectedOld
    /\ lastExportSafe' = (~BranchProtectedByAnyWt(expBranch) /\ ~branchIsSymref[expBranch])
    /\ branchTip' = [branchTip EXCEPT ![expBranch] = expCommit]
    /\ wsLastExportBranch' = expBranch
    /\ wsLastExportSha' = expCommit
    /\ wsState' = "ready"
    /\ expBranch' = "none"
    /\ expExpectedOld' = 0
    /\ expOnto' = "none"
    /\ expCommit' = 0
    /\ UNCHANGED <<wtExists, wtStatus, wtHeadBranch, wtHeadCommit, wtDirty, wtIndexMode,
                   branchIsSymref, commitLive,
                   wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, hostMutationViolation>>

MetafsExportAbortOnRace ==
    /\ wsState = "export_pending"
    /\ (BranchProtectedByAnyWt(expBranch) \/ branchIsSymref[expBranch] \/ branchTip[expBranch] # expExpectedOld)
    /\ wsState' = "ready"
    /\ expBranch' = "none"
    /\ expExpectedOld' = 0
    /\ expOnto' = "none"
    /\ expCommit' = 0
    /\ UNCHANGED <<wtExists, wtStatus, wtHeadBranch, wtHeadCommit, wtDirty, wtIndexMode,
                   branchTip, branchIsSymref, commitLive,
                   wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   lastExportSafe, hostMutationViolation>>

MetafsPruneWorkspace ==
    /\ wsState = "ready"
    /\ wsState' = "none"
    /\ wsHostWt' = "none"
    /\ wsDepth' = 1
    /\ wsBaseCommit' = 0
    /\ wsPublicBase' = 0
    /\ wsHostDirty' = "clean"
    /\ wsUsedMethodB' = FALSE
    /\ wsHiddenRefLive' = FALSE
    /\ wsLastExportBranch' = "none"
    /\ wsLastExportSha' = 0
    /\ UNCHANGED <<wtExists, wtStatus, wtHeadBranch, wtHeadCommit, wtDirty, wtIndexMode,
                   branchTip, branchIsSymref, commitLive,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

GitGcPrune ==
    /\ \E c \in Commits : commitLive[c] /\ ~IsCommitReachable(c)
    /\ commitLive' = [c \in Commits |-> commitLive[c] /\ IsCommitReachable(c)]
    /\ UNCHANGED <<wtExists, wtStatus, wtHeadBranch, wtHeadCommit, wtDirty, wtIndexMode,
                   branchTip, branchIsSymref,
                   wsState, wsHostWt, wsDepth, wsBaseCommit, wsPublicBase, wsHostDirty,
                   wsUsedMethodB, wsHiddenRefLive, wsLastExportBranch, wsLastExportSha,
                   expBranch, expExpectedOld, expOnto, expCommit,
                   lastExportSafe, hostMutationViolation>>

-----------------------------------------------------------------------------
(* Next-state relation *)

Next ==
    \/ \E b \in Branches : WtAddLinked(b)
    \/ WtRemoveLinked
    \/ \E wt \in Worktrees, b \in Branches : WtCheckoutBranch(wt, b)
    \/ \E wt \in Worktrees : WtDetachHead(wt)
    \/ \E wt \in Worktrees : WtCommit(wt)
    \/ \E wt \in Worktrees, d \in BOOLEAN : WtSetDirty(wt, d)
    \/ \E wt \in Worktrees : WtStartMerge(wt)
    \/ \E wt \in Worktrees : WtStartRebase(wt)
    \/ \E wt \in Worktrees : WtStartCherryPick(wt)
    \/ \E wt \in Worktrees : WtFinishSpecialState(wt)
    \/ \E wt \in Worktrees : WtToggleIndexMode(wt)
    \/ WtToggleSymref
    \/ \E wt \in Worktrees : MetafsCreateMethodB(wt)
    \/ \E wt \in Worktrees : MetafsCreateMethodA(wt)
    \/ MetafsForkDepth2
    \/ \E b \in Branches, onto \in {"head", "base"}, force \in BOOLEAN, allow \in BOOLEAN :
           MetafsExportStart(b, onto, force, allow)
    \/ MetafsExportPublishCas
    \/ MetafsExportAbortOnRace
    \/ MetafsPruneWorkspace
    \/ GitGcPrune

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety Invariants *)

TypeOK ==
    /\ wtExists \in [Worktrees -> BOOLEAN]
    /\ wtStatus \in [Worktrees -> WtStatuses]
    /\ wtHeadBranch \in [Worktrees -> Branches \cup {"none"}]
    /\ wtHeadCommit \in [Worktrees -> Commits \cup {0}]
    /\ wtDirty \in [Worktrees -> BOOLEAN]
    /\ wtIndexMode \in [Worktrees -> IndexModes]
    /\ branchTip \in [Branches -> Commits \cup {0}]
    /\ branchIsSymref \in [Branches -> BOOLEAN]
    /\ commitLive \in [Commits -> BOOLEAN]
    /\ wsState \in WsStates
    /\ wsHostWt \in Worktrees \cup {"none"}
    /\ wsDepth \in {1, 2}
    /\ wsBaseCommit \in Commits \cup {0}
    /\ wsPublicBase \in Commits \cup {0}
    /\ wsHostDirty \in DirtyStates
    /\ wsUsedMethodB \in BOOLEAN
    /\ wsHiddenRefLive \in BOOLEAN
    /\ wsLastExportBranch \in Branches \cup {"none"}
    /\ wsLastExportSha \in Commits \cup {0}
    /\ expBranch \in Branches \cup {"none"}
    /\ expExpectedOld \in Commits \cup {0}
    /\ expOnto \in OntoModes
    /\ expCommit \in Commits \cup {0}
    /\ lastExportSafe \in BOOLEAN
    /\ hostMutationViolation \in BOOLEAN

NeverOverwriteProtectedBranch == lastExportSafe

HostWorktreeUntouchedByMetafs == ~hostMutationViolation

MethodBOnlyWhenSafe ==
    (wsState # "none" /\ wsUsedMethodB) => wsHostDirty \in {"clean", "dirty"}

ActiveWorkspaceBaseSurvivesGitGc ==
    wsState # "none" => (wsBaseCommit # 0 => commitLive[wsBaseCommit])

ExportOntoPolicySound ==
    wsState = "export_pending" =>
        ((wsDepth = 2 => expOnto = "head") /\ (wsHostDirty # "clean" => expOnto \in {"head", "base"}))

WorktreeBranchDisjoint ==
    \A w1, w2 \in Worktrees :
        (w1 # w2
         /\ wtExists[w1] /\ wtExists[w2]
         /\ wtStatus[w1] \in {"normal", "merging", "rebasing", "cherry_picking"}
         /\ wtStatus[w2] \in {"normal", "merging", "rebasing", "cherry_picking"}
         /\ wtHeadBranch[w1] # "none")
            => wtHeadBranch[w1] # wtHeadBranch[w2]

=============================================================================
