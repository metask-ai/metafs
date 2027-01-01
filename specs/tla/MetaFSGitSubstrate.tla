------------------------ MODULE MetaFSGitSubstrate ------------------------
(*
 * Compact TLA+ model of MetaFS <-> Git non-atomic storage substrates:
 *   1. Two-layer `files` ref backend (`looseRef` + `packedRef`) under concurrent
 *      `git pack-refs --all --prune` (atomic `packed-refs` bump, per-ref lock-checked
 *      loose unlink, and `try_remove_empty_parents` removing empty ref directories)
 *      vs seqlock-guarded `for-each-ref` scans and `update-ref` CAS retries.
 *   2. Loose object fanout directory (`.git/objects/<xx>/`) under concurrent
 *      `git gc` (`prune-packed`) empty-dir `rmdir` (`ENOENT` / APFS `EINVAL` retry).
 *
 * Mirrors: `src/git/refs.zig` (`readRefIfExists`, `listMetafsRefs`, `deleteNodeRefsAtomic`)
 * and `src/git/runner.zig` (`updateRefCas`, transient ref-dir/object write retries).
 *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    Refs,           \* e.g. {"base", "head"}
    Vals,           \* e.g. {1, 2} (0 = absent)
    MaxPackRuns,    \* e.g. 2
    MaxRetries      \* e.g. 2

OwnerPhases == {
    "idle",
    "snap_scan_start", "snap_scan_finish",
    "snap_obj_ensure_dir", "snap_obj_create_tmp",
    "snap_update_ref_ensure_dir", "snap_update_ref",
    "rm_scan_start", "rm_scan_finish",
    "rm_delete", "rm_verify_start", "rm_verify_finish",
    "failed"
}

VARIABLES
    looseRef, packedRef, packedVer, packPhase, packToPrune,
    refDirExists, refDirRmdirBudget, logicalRef,
    scanPackedSnap, scanVerBefore, scanRetries,
    objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
    ownerPhase, snapExpectedOld, snapCasMismatch, snapDone,
    rmScanVals, rmCasMismatch, rmDone, casRetries

refVars   == <<looseRef, packedRef, packedVer, packPhase, packToPrune, refDirExists, refDirRmdirBudget, logicalRef>>
scanVars  == <<scanPackedSnap, scanVerBefore, scanRetries>>
objVars   == <<objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed>>
ownerVars == <<ownerPhase, snapExpectedOld, snapCasMismatch, snapDone, rmScanVals, rmCasMismatch, rmDone, casRetries>>
vars      == <<refVars, scanVars, objVars, ownerVars>>

ZeroRefMap == [r \in Refs |-> 0]
InitRefMap == [r \in Refs |-> 1]
EffectiveRef(r) == IF looseRef[r] # 0 THEN looseRef[r] ELSE packedRef[r]
MergedScan(l, p) == [r \in Refs |-> IF l[r] # 0 THEN l[r] ELSE p[r]]

\* Parameterized seqlock `for-each-ref` start: snapshots `packed-refs` version before loose scan.
SeqlockBegin(fromPhase, toPhase) ==
    /\ ownerPhase = fromPhase
    /\ scanPackedSnap' = packedRef
    /\ scanVerBefore' = packedVer
    /\ ownerPhase' = toPhase
    /\ UNCHANGED <<refVars, scanRetries, objVars, snapExpectedOld, snapCasMismatch, snapDone, rmScanVals, rmCasMismatch, rmDone, casRetries>>

SeqlockRetry(retryPhase) ==
    /\ packedVer # scanVerBefore
    /\ scanRetries < MaxRetries
    /\ scanRetries' = scanRetries + 1
    /\ ownerPhase' = retryPhase
    /\ UNCHANGED <<refVars, scanPackedSnap, scanVerBefore, objVars, snapExpectedOld, snapCasMismatch, snapDone, rmScanVals, rmCasMismatch, rmDone, casRetries>>

Init ==
    /\ looseRef = InitRefMap /\ packedRef = ZeroRefMap /\ packedVer = 0
    /\ packPhase = "idle" /\ packToPrune = {}
    /\ refDirExists = TRUE /\ refDirRmdirBudget = MaxRetries /\ logicalRef = InitRefMap
    /\ scanPackedSnap = ZeroRefMap /\ scanVerBefore = 0 /\ scanRetries = 0
    /\ objDirExists = FALSE /\ objWritten = FALSE /\ gcRmdirBudget = MaxRetries
    /\ objRetries = 0 /\ objWriteFailed = FALSE
    /\ ownerPhase = "idle" /\ snapExpectedOld = 0 /\ snapCasMismatch = FALSE /\ snapDone = FALSE
    /\ rmScanVals = ZeroRefMap /\ rmCasMismatch = FALSE /\ rmDone = FALSE /\ casRetries = 0

-----------------------------------------------------------------------------
(* Concurrent Git maintenance: `git pack-refs --all --prune` & `git gc` *)

GitPackRefsWritePacked ==
    /\ packPhase = "idle" /\ packedVer < MaxPackRuns
    /\ LET toPrune == {r \in Refs : looseRef[r] # 0} IN
       /\ packedRef' = [r \in Refs |-> EffectiveRef(r)]
       /\ packedVer' = packedVer + 1
       /\ packToPrune' = toPrune
       /\ packPhase' = IF toPrune = {} THEN "idle" ELSE "packed_written"
    /\ UNCHANGED <<looseRef, refDirExists, refDirRmdirBudget, logicalRef, scanVars, objVars, ownerVars>>

GitPackRefsPruneOne(r) ==
    /\ packPhase = "packed_written" /\ r \in packToPrune
    /\ looseRef' = [looseRef EXCEPT ![r] = IF looseRef[r] = packedRef[r] THEN 0 ELSE looseRef[r]]
    /\ LET rem == packToPrune \ {r} IN
       /\ packToPrune' = rem
       /\ packPhase' = IF rem = {} THEN "idle" ELSE "packed_written"
    /\ UNCHANGED <<packedRef, packedVer, refDirExists, refDirRmdirBudget, logicalRef, scanVars, objVars, ownerVars>>

GitPackRefsRmdirEmptyRefDir ==
    /\ refDirExists /\ (\A r \in Refs : looseRef[r] = 0) /\ refDirRmdirBudget > 0
    /\ (ownerPhase = "snap_update_ref" => casRetries < MaxRetries)
    /\ refDirExists' = FALSE /\ refDirRmdirBudget' = refDirRmdirBudget - 1
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune, logicalRef, scanVars, objVars, ownerVars>>

GitGcRmdirEmptyObjDir ==
    /\ objDirExists /\ ~objWritten /\ gcRmdirBudget > 0
    /\ objDirExists' = FALSE /\ gcRmdirBudget' = gcRmdirBudget - 1
    /\ UNCHANGED <<refVars, scanVars, objWritten, objRetries, objWriteFailed, ownerVars>>

-----------------------------------------------------------------------------
(* MetaFS `snap` & `rm` under exclusive `NodeLock` *)

SnapBegin ==
    /\ ownerPhase = "idle" /\ ~snapDone /\ ~rmDone
    /\ ownerPhase' = "snap_scan_start" /\ scanRetries' = 0 /\ objRetries' = 0 /\ casRetries' = 0
    /\ UNCHANGED <<refVars, scanPackedSnap, scanVerBefore, objDirExists, objWritten, gcRmdirBudget, objWriteFailed, snapExpectedOld, snapCasMismatch, snapDone, rmScanVals, rmCasMismatch, rmDone>>

SnapScanStart == SeqlockBegin("snap_scan_start", "snap_scan_finish")

SnapScanFinish ==
    /\ ownerPhase = "snap_scan_finish"
    /\ IF packedVer # scanVerBefore THEN SeqlockRetry("snap_scan_start")
       ELSE /\ snapExpectedOld' = MergedScan(looseRef, scanPackedSnap)["head"]
            /\ ownerPhase' = "snap_obj_ensure_dir"
            /\ UNCHANGED <<refVars, scanVars, objVars, snapCasMismatch, snapDone, rmScanVals, rmCasMismatch, rmDone, casRetries>>

SnapObjEnsureDir ==
    /\ ownerPhase = "snap_obj_ensure_dir"
    /\ objDirExists' = TRUE /\ ownerPhase' = "snap_obj_create_tmp"
    /\ UNCHANGED <<refVars, scanVars, objWritten, gcRmdirBudget, objRetries, objWriteFailed, snapExpectedOld, snapCasMismatch, snapDone, rmScanVals, rmCasMismatch, rmDone, casRetries>>

SnapObjCreateTmp ==
    /\ ownerPhase = "snap_obj_create_tmp"
    /\ IF objDirExists
       THEN /\ objWritten' = TRUE /\ ownerPhase' = "snap_update_ref_ensure_dir"
            /\ UNCHANGED <<objRetries, objWriteFailed>>
       ELSE IF objRetries < MaxRetries
            THEN /\ objRetries' = objRetries + 1 /\ ownerPhase' = "snap_obj_ensure_dir"
                 /\ UNCHANGED <<objWritten, objWriteFailed>>
            ELSE /\ objWriteFailed' = TRUE /\ ownerPhase' = "failed"
                 /\ UNCHANGED <<objWritten, objRetries>>
    /\ UNCHANGED <<refVars, scanVars, objDirExists, gcRmdirBudget, snapExpectedOld, snapCasMismatch, snapDone, rmScanVals, rmCasMismatch, rmDone, casRetries>>

SnapUpdateRefEnsureDir ==
    /\ ownerPhase = "snap_update_ref_ensure_dir"
    /\ refDirExists' = TRUE /\ ownerPhase' = "snap_update_ref"
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune, refDirRmdirBudget, logicalRef, scanVars, objVars, snapExpectedOld, snapCasMismatch, snapDone, rmScanVals, rmCasMismatch, rmDone, casRetries>>

SnapUpdateRefLockContention ==
    /\ ownerPhase = "snap_update_ref" /\ refDirExists /\ packPhase = "packed_written" /\ casRetries < MaxRetries
    /\ casRetries' = casRetries + 1
    /\ UNCHANGED <<refVars, scanVars, objVars, ownerPhase, snapExpectedOld, snapCasMismatch, snapDone, rmScanVals, rmCasMismatch, rmDone>>

SnapUpdateRefCas ==
    /\ ownerPhase = "snap_update_ref"
    /\ IF ~refDirExists
       THEN IF casRetries < MaxRetries
            THEN /\ casRetries' = casRetries + 1 /\ ownerPhase' = "snap_update_ref_ensure_dir"
                 /\ UNCHANGED <<looseRef, logicalRef, snapCasMismatch, snapDone>>
            ELSE /\ snapCasMismatch' = TRUE /\ ownerPhase' = "failed"
                 /\ UNCHANGED <<looseRef, logicalRef, snapDone, casRetries>>
       ELSE IF snapExpectedOld = EffectiveRef("head")
            THEN /\ looseRef' = [looseRef EXCEPT !["head"] = 2]
                 /\ logicalRef' = [logicalRef EXCEPT !["head"] = 2]
                 /\ snapDone' = TRUE /\ ownerPhase' = "idle"
                 /\ UNCHANGED <<snapCasMismatch, casRetries>>
            ELSE /\ snapCasMismatch' = TRUE /\ ownerPhase' = "failed"
                 /\ UNCHANGED <<looseRef, logicalRef, snapDone, casRetries>>
    /\ UNCHANGED <<packedRef, packedVer, packPhase, packToPrune, refDirExists, refDirRmdirBudget, scanVars, objVars, snapExpectedOld, rmScanVals, rmCasMismatch, rmDone>>

RmBegin ==
    /\ ownerPhase = "idle" /\ ~rmDone
    /\ ownerPhase' = "rm_scan_start" /\ scanRetries' = 0 /\ casRetries' = 0
    /\ UNCHANGED <<refVars, scanPackedSnap, scanVerBefore, objVars, snapExpectedOld, snapCasMismatch, snapDone, rmScanVals, rmCasMismatch, rmDone>>

RmScanStart == SeqlockBegin("rm_scan_start", "rm_scan_finish")

RmScanFinish ==
    /\ ownerPhase = "rm_scan_finish"
    /\ IF packedVer # scanVerBefore THEN SeqlockRetry("rm_scan_start")
       ELSE /\ rmScanVals' = MergedScan(looseRef, scanPackedSnap)
            /\ ownerPhase' = "rm_delete"
            /\ UNCHANGED <<refVars, scanVars, objVars, snapExpectedOld, snapCasMismatch, snapDone, rmCasMismatch, rmDone, casRetries>>

RmDeleteLockContention ==
    /\ ownerPhase = "rm_delete" /\ packPhase = "packed_written" /\ (\E r \in Refs : rmScanVals[r] # 0) /\ casRetries < MaxRetries
    /\ casRetries' = casRetries + 1
    /\ UNCHANGED <<refVars, scanVars, objVars, ownerPhase, snapExpectedOld, snapCasMismatch, snapDone, rmScanVals, rmCasMismatch, rmDone>>

RmDeleteBatch ==
    /\ ownerPhase = "rm_delete"
    /\ LET toDel == {r \in Refs : rmScanVals[r] # 0} IN
       IF \A r \in toDel : rmScanVals[r] = EffectiveRef(r)
       THEN /\ looseRef' = [r \in Refs |-> IF r \in toDel THEN 0 ELSE looseRef[r]]
            /\ packedRef' = [r \in Refs |-> IF r \in toDel THEN 0 ELSE packedRef[r]]
            /\ logicalRef' = [r \in Refs |-> IF r \in toDel THEN 0 ELSE logicalRef[r]]
            /\ LET rem == packToPrune \ toDel IN
               /\ packToPrune' = rem /\ packPhase' = IF rem = {} THEN "idle" ELSE "packed_written"
            /\ ownerPhase' = "rm_verify_start"
            /\ UNCHANGED <<rmCasMismatch, rmDone>>
       ELSE /\ rmCasMismatch' = TRUE /\ ownerPhase' = "failed"
            /\ UNCHANGED <<looseRef, packedRef, logicalRef, packToPrune, packPhase, rmDone>>
    /\ UNCHANGED <<packedVer, refDirExists, refDirRmdirBudget, scanVars, objVars, snapExpectedOld, snapCasMismatch, snapDone, rmScanVals, casRetries>>

RmVerifyStart == SeqlockBegin("rm_verify_start", "rm_verify_finish")

RmVerifyFinish ==
    /\ ownerPhase = "rm_verify_finish"
    /\ IF packedVer # scanVerBefore THEN SeqlockRetry("rm_verify_start")
       ELSE LET seen == MergedScan(looseRef, scanPackedSnap) IN
            IF \E r \in Refs : seen[r] # 0
            THEN /\ rmScanVals' = seen /\ ownerPhase' = "rm_delete" /\ UNCHANGED rmDone
            ELSE /\ rmDone' = TRUE /\ ownerPhase' = "idle" /\ UNCHANGED rmScanVals
            /\ UNCHANGED <<refVars, scanVars, objVars, snapExpectedOld, snapCasMismatch, snapDone, rmCasMismatch, casRetries>>

ResetNode ==
    /\ ownerPhase = "idle" /\ rmDone /\ packPhase = "idle"
    /\ looseRef' = InitRefMap /\ packedRef' = ZeroRefMap /\ packedVer' = 0 /\ packToPrune' = {}
    /\ refDirExists' = TRUE /\ refDirRmdirBudget' = MaxRetries /\ logicalRef' = InitRefMap
    /\ scanPackedSnap' = ZeroRefMap /\ scanVerBefore' = 0 /\ scanRetries' = 0
    /\ objDirExists' = FALSE /\ objWritten' = FALSE /\ gcRmdirBudget' = MaxRetries /\ objRetries' = 0 /\ objWriteFailed' = FALSE
    /\ ownerPhase' = "idle" /\ snapExpectedOld' = 0 /\ snapCasMismatch' = FALSE /\ snapDone' = FALSE
    /\ rmScanVals' = ZeroRefMap /\ rmCasMismatch' = FALSE /\ rmDone' = FALSE /\ casRetries' = 0
    /\ UNCHANGED packPhase

Next ==
    \/ GitPackRefsWritePacked
    \/ \E r \in Refs : GitPackRefsPruneOne(r)
    \/ GitPackRefsRmdirEmptyRefDir
    \/ GitGcRmdirEmptyObjDir
    \/ SnapBegin \/ SnapScanStart \/ SnapScanFinish
    \/ SnapObjEnsureDir \/ SnapObjCreateTmp
    \/ SnapUpdateRefEnsureDir \/ SnapUpdateRefLockContention \/ SnapUpdateRefCas
    \/ RmBegin \/ RmScanStart \/ RmScanFinish
    \/ RmDeleteLockContention \/ RmDeleteBatch \/ RmVerifyStart \/ RmVerifyFinish
    \/ ResetNode

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ looseRef \in [Refs -> Vals \cup {0}] /\ packedRef \in [Refs -> Vals \cup {0}]
    /\ packedVer \in 0..MaxPackRuns /\ packPhase \in {"idle", "packed_written"} /\ packToPrune \subseteq Refs
    /\ refDirExists \in BOOLEAN /\ refDirRmdirBudget \in 0..MaxRetries /\ logicalRef \in [Refs -> Vals \cup {0}]
    /\ scanPackedSnap \in [Refs -> Vals \cup {0}] /\ scanVerBefore \in 0..MaxPackRuns /\ scanRetries \in 0..MaxRetries
    /\ objDirExists \in BOOLEAN /\ objWritten \in BOOLEAN /\ gcRmdirBudget \in 0..MaxRetries
    /\ objRetries \in 0..MaxRetries /\ objWriteFailed \in BOOLEAN /\ ownerPhase \in OwnerPhases
    /\ snapExpectedOld \in Vals \cup {0} /\ snapCasMismatch \in BOOLEAN /\ snapDone \in BOOLEAN
    /\ rmScanVals \in [Refs -> Vals \cup {0}] /\ rmCasMismatch \in BOOLEAN /\ rmDone \in BOOLEAN /\ casRetries \in 0..MaxRetries

NoFalseCasOnOwnedRef      == ~snapCasMismatch /\ ~rmCasMismatch
RmLeavesZeroRefs          == rmDone => \A r \in Refs : EffectiveRef(r) = 0
NoTransientObjWriteFailure == ~objWriteFailed
EffectiveRefMatchesLogical == \A r \in Refs : EffectiveRef(r) = logicalRef[r]
PackToPruneCleanWhenIdle  == (packPhase = "idle") => (packToPrune = {})
SnapUpdatesHead           == (snapDone /\ ~rmDone /\ ownerPhase \notin {"rm_verify_start", "rm_verify_finish"}) => (EffectiveRef("head") = 2)
ObjWrittenDisjointFromFailure == ~(objWritten /\ objWriteFailed)

=============================================================================
