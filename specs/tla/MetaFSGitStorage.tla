------------------------- MODULE MetaFSGitStorage -------------------------
(*
 * Formal TLA+ specification of MetaFS <-> Git non-atomic storage substrates:
 *   1. Two-layer `files` ref backend (`looseRef` + `packedRef`) under concurrent
 *      `git pack-refs --all --prune` vs `for-each-ref` scans, CAS updates/deletes,
 *      and empty ref-directory removal (`try_remove_empty_parents` clearing
 *      `refs/metafs/nodes/<node_id>/` -> `unable to create directory for`).
 *   2. Loose object fanout directory (`.git/objects/<xx>/`) under concurrent
 *      `git gc` (`prune-packed`) rmdir of an empty fanout dir between dir creation
 *      and `tmp_obj_*` creation (`commit-tree`/`write-tree`/`hash-object`/`add`/`update-index`).
 *      On macOS/APFS/XNU this race can surface as `EINVAL` (`Invalid argument` in
 *      `git` stderr / `error.BadPathName` in Zig 0.16.0) as well as POSIX `ENOENT`
 *      (`No such file or directory` / `error.FileNotFound`).
 *
 * Real failures modeled (reproduced on 3f6b793 & ec498f0 in bench/test_track3_ref_stress.py):
 *   - Repro 1 (`commit-tree`): ENOENT / APFS EINVAL (`Invalid argument`, Zig
 *     `error.BadPathName`) creating `tmp_obj_*` after `git gc` rmdirs the empty
 *     `.git/objects/<xx>/` fanout dir.
 *   - Repro 2 (`snap` / `rm`): non-atomic `for-each-ref` reads `packed-refs` then
 *     loose refs while `git pack-refs --all` moves refs into `packed-refs` and
 *     unlinks loose files, yielding a phantom `null` read -> false `CasMismatch`
 *     (on a node protected by `NodeLock`) or missed ref in `deleteNodeRefsAtomic`
 *     (leaking an orphan ref after `rm`).
 *   - Repro 3 (`update-ref`): `git pack-refs --all --prune` removes the empty
 *     `refs/metafs/nodes/<node_id>/` directory (`try_remove_empty_parents`) after
 *     all loose refs are pruned, causing `cannot lock ref '...': unable to create
 *     directory for ...` (or `Invalid argument`), previously misclassified as
 *     `CasMismatch` with 0 retries.
 *
 * Fixed protocol verified when `SeqlockEnabled = TRUE`, `ObjRetryEnabled = TRUE`,
 * and `RefDirRetryEnabled = TRUE`:
 *   - Seqlock around `for-each-ref`: capture `packedVer` before reading `packed-refs`
 *     and re-check after reading loose refs; retry on mismatch instead of trusting
 *     a torn scan.
 *   - Transient `.lock` contention and `unable to create directory for` / `EINVAL`
 *     retry on `update-ref` / `update-ref --stdin` (never misclassified as `CasMismatch`).
 *   - `rm` re-scans via seqlock-protected scan after `deleteNodeRefsAtomic` to verify
 *     zero refs remain before marking `rm` complete.
 *   - Retry loose-object writes on transient fanout-dir `ENOENT` or APFS `EINVAL`
 *     (`Invalid argument` / `error.BadPathName`) from `ObjWriteEnsureDir`.
 *
 * Finite-model scope note:
 *   `MaxPackRuns = MaxRetries`, `gcRmdirBudget` starts at `MaxRetries`, and
 *   `refDirRmdirBudget` starts at `MaxRetries`, bounding adversarial interference
 *   per operation to `<= MaxRetries` (with `SnapUpdateRefLockContention` and
 *   `GitPackRefsRmdirEmptyRefDir` sharing the single `casRetries` budget during
 *   `snap_update_ref`, matching `updateRefCas`'s unified retry loop). Beyond
 *   `MaxRetries`, real MetaFS fails closed with transient `GitFailed` rather than
 *   issuing a false `CasMismatch` or marking `rm` complete with remaining refs.
 *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    Refs,               \* e.g. {"base", "head"}
    Vals,               \* e.g. {1, 2} (0 = absent)
    MaxPackRuns,        \* e.g. 2 (bounds packedVer in 0..MaxPackRuns)
    MaxRetries,         \* e.g. 2
    SeqlockEnabled,     \* TRUE in fixed protocol; FALSE reproduces Red counterexamples
    ObjRetryEnabled,    \* TRUE in fixed protocol; FALSE reproduces Red counterexample
    RefDirRetryEnabled  \* TRUE in fixed protocol; FALSE reproduces Red counterexample

OwnerPhases == {
    "idle",
    "snap_scan_start",
    "snap_scan_finish",
    "snap_obj_ensure_dir",
    "snap_obj_create_tmp",
    "snap_update_ref_ensure_dir",
    "snap_update_ref",
    "rm_scan_start",
    "rm_scan_finish",
    "rm_delete",
    "rm_verify_start",
    "rm_verify_finish",
    "failed"
}

PackPhases == {"idle", "packed_written"}

VARIABLES
    \* Two-layer Git files ref backend
    looseRef,
    packedRef,
    packedVer,
    packPhase,
    packToPrune,
    refDirExists,
    refDirRmdirBudget,
    \* Ghost ground-truth ref map (mutated only by MetaFS owner CAS ops)
    logicalRef,
    \* Non-atomic for-each-ref scan state (owned by NodeLock holder)
    scanPackedSnap,
    scanVerBefore,
    scanRetries,
    \* Loose object fanout directory & writer state
    objDirExists,
    objWritten,
    gcRmdirBudget,
    objRetries,
    objWriteFailed,
    \* MetaFS NodeLock owner state (snap / rm are mutually exclusive under NodeLock)
    ownerPhase,
    snapExpectedOld,
    snapCasMismatch,
    snapDone,
    rmScanVals,
    rmCasMismatch,
    rmDone,
    casRetries

vars == <<
    looseRef, packedRef, packedVer, packPhase, packToPrune,
    refDirExists, refDirRmdirBudget,
    logicalRef,
    scanPackedSnap, scanVerBefore, scanRetries,
    objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
    ownerPhase, snapExpectedOld, snapCasMismatch, snapDone,
    rmScanVals, rmCasMismatch, rmDone, casRetries
>>

-----------------------------------------------------------------------------
(* Helpers *)

ZeroRefMap == [r \in Refs |-> 0]
InitRefMap == [r \in Refs |-> 1]

EffectiveRef(r) ==
    IF looseRef[r] # 0 THEN looseRef[r] ELSE packedRef[r]

MergedScan(loose, packedSnap) ==
    [r \in Refs |-> IF loose[r] # 0 THEN loose[r] ELSE packedSnap[r]]

-----------------------------------------------------------------------------
(* Initial State *)

Init ==
    /\ looseRef = InitRefMap
    /\ packedRef = ZeroRefMap
    /\ packedVer = 0
    /\ packPhase = "idle"
    /\ packToPrune = {}
    /\ refDirExists = TRUE
    /\ refDirRmdirBudget = MaxRetries
    /\ logicalRef = InitRefMap
    /\ scanPackedSnap = ZeroRefMap
    /\ scanVerBefore = 0
    /\ scanRetries = 0
    /\ objDirExists = FALSE
    /\ objWritten = FALSE
    /\ gcRmdirBudget = MaxRetries
    /\ objRetries = 0
    /\ objWriteFailed = FALSE
    /\ ownerPhase = "idle"
    /\ snapExpectedOld = 0
    /\ snapCasMismatch = FALSE
    /\ snapDone = FALSE
    /\ rmScanVals = ZeroRefMap
    /\ rmCasMismatch = FALSE
    /\ rmDone = FALSE
    /\ casRetries = 0

-----------------------------------------------------------------------------
(* Concurrent Git background maintenance actions *)

(*
 * `git pack-refs --all` Step 1:
 * Atomically writes a new `packed-refs` merging EffectiveRef into packedRef
 * (bumping packedVer to model atomic rename replacing inode/mtime/content hash)
 * and records currently loose refs to verify-and-unlink in Step 2.
 *)
GitPackRefsWritePacked ==
    /\ packPhase = "idle"
    /\ packedVer < MaxPackRuns
    /\ LET toPrune == {r \in Refs : looseRef[r] # 0} IN
       /\ packedRef' = [r \in Refs |-> EffectiveRef(r)]
       /\ packedVer' = packedVer + 1
       /\ packToPrune' = toPrune
       /\ packPhase' = IF toPrune = {} THEN "idle" ELSE "packed_written"
    /\ UNCHANGED <<looseRef, refDirExists, refDirRmdirBudget, logicalRef,
                   scanPackedSnap, scanVerBefore, scanRetries,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   ownerPhase, snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone, casRetries>>

(*
 * `git pack-refs --all` Step 2:
 * Locks loose ref `r` and unlinks it only if it still equals `packedRef[r]`
 * (preserving any newer concurrent `update-ref` written after Step 1).
 *)
GitPackRefsPruneOne(r) ==
    /\ packPhase = "packed_written"
    /\ r \in packToPrune
    /\ looseRef' = [looseRef EXCEPT ![r] = IF looseRef[r] = packedRef[r] THEN 0 ELSE looseRef[r]]
    /\ LET rem == packToPrune \ {r} IN
       /\ packToPrune' = rem
       /\ packPhase' = IF rem = {} THEN "idle" ELSE "packed_written"
    /\ UNCHANGED <<packedRef, packedVer, refDirExists, refDirRmdirBudget, logicalRef,
                   scanPackedSnap, scanVerBefore, scanRetries,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   ownerPhase, snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone, casRetries>>

(*
 * `git pack-refs --all --prune` (`try_remove_empty_parents`) removes the empty
 * `refs/metafs/nodes/<node_id>/` directory once all loose refs are pruned.
 * During `snap_update_ref`, shares the unified `casRetries` bound with
 * `SnapUpdateRefLockContention` so total adversarial faults per `update-ref`
 * call remain `<= MaxRetries`.
 *)
GitPackRefsRmdirEmptyRefDir ==
    /\ refDirExists
    /\ \A r \in Refs : looseRef[r] = 0
    /\ refDirRmdirBudget > 0
    /\ ownerPhase = "snap_update_ref" => casRetries < MaxRetries
    /\ refDirExists' = FALSE
    /\ refDirRmdirBudget' = refDirRmdirBudget - 1
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   logicalRef,
                   scanPackedSnap, scanVerBefore, scanRetries,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   ownerPhase, snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone, casRetries>>

(*
 * Background `git gc` (`prune-packed`) removes an empty `.git/objects/<xx>/`
 * fanout directory before `tmp_obj_*` is created inside it.
 *)
GitGcRmdirEmptyObjDir ==
    /\ objDirExists
    /\ ~objWritten
    /\ gcRmdirBudget > 0
    /\ objDirExists' = FALSE
    /\ gcRmdirBudget' = gcRmdirBudget - 1
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   refDirExists, refDirRmdirBudget, logicalRef,
                   scanPackedSnap, scanVerBefore, scanRetries,
                   objWritten, objRetries, objWriteFailed,
                   ownerPhase, snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone, casRetries>>

-----------------------------------------------------------------------------
(* MetaFS `snap` under exclusive NodeLock *)

SnapBegin ==
    /\ ownerPhase = "idle"
    /\ ~snapDone
    /\ ~rmDone
    /\ ownerPhase' = "snap_scan_start"
    /\ scanRetries' = 0
    /\ objRetries' = 0
    /\ casRetries' = 0
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   refDirExists, refDirRmdirBudget, logicalRef,
                   scanPackedSnap, scanVerBefore,
                   objDirExists, objWritten, gcRmdirBudget, objWriteFailed,
                   snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone>>

SnapScanStart ==
    /\ ownerPhase = "snap_scan_start"
    /\ scanPackedSnap' = packedRef
    /\ scanVerBefore' = packedVer
    /\ ownerPhase' = "snap_scan_finish"
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   refDirExists, refDirRmdirBudget, logicalRef,
                   scanRetries,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone, casRetries>>

SnapScanFinish ==
    /\ ownerPhase = "snap_scan_finish"
    /\ IF SeqlockEnabled /\ packedVer # scanVerBefore
       THEN /\ scanRetries < MaxRetries
            /\ scanRetries' = scanRetries + 1
            /\ ownerPhase' = "snap_scan_start"
            /\ UNCHANGED snapExpectedOld
       ELSE /\ snapExpectedOld' = MergedScan(looseRef, scanPackedSnap)["head"]
            /\ ownerPhase' = "snap_obj_ensure_dir"
            /\ UNCHANGED scanRetries
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   refDirExists, refDirRmdirBudget, logicalRef,
                   scanPackedSnap, scanVerBefore,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone, casRetries>>

SnapObjEnsureDir ==
    /\ ownerPhase = "snap_obj_ensure_dir"
    /\ objDirExists' = TRUE
    /\ ownerPhase' = "snap_obj_create_tmp"
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   refDirExists, refDirRmdirBudget, logicalRef,
                   scanPackedSnap, scanVerBefore, scanRetries,
                   objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone, casRetries>>

SnapObjCreateTmp ==
    /\ ownerPhase = "snap_obj_create_tmp"
    /\ IF objDirExists
       THEN /\ objWritten' = TRUE
            /\ ownerPhase' = "snap_update_ref_ensure_dir"
            /\ UNCHANGED <<objRetries, objWriteFailed>>
       ELSE IF ObjRetryEnabled /\ objRetries < MaxRetries
            THEN /\ objRetries' = objRetries + 1
                 /\ ownerPhase' = "snap_obj_ensure_dir"
                 /\ UNCHANGED <<objWritten, objWriteFailed>>
            ELSE /\ objWriteFailed' = TRUE
                 /\ ownerPhase' = "failed"
                 /\ UNCHANGED <<objWritten, objRetries>>
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   refDirExists, refDirRmdirBudget, logicalRef,
                   scanPackedSnap, scanVerBefore, scanRetries,
                   objDirExists, gcRmdirBudget,
                   snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone, casRetries>>

SnapUpdateRefEnsureDir ==
    /\ ownerPhase = "snap_update_ref_ensure_dir"
    /\ refDirExists' = TRUE
    /\ ownerPhase' = "snap_update_ref"
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   refDirRmdirBudget, logicalRef,
                   scanPackedSnap, scanVerBefore, scanRetries,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone, casRetries>>

(*
 * Transient `.lock` contention (e.g. `pack-refs.lock` / `<ref>.lock`) during
 * `update-ref`: retried up to MaxRetries, never misclassified as CasMismatch.
 *)
SnapUpdateRefLockContention ==
    /\ ownerPhase = "snap_update_ref"
    /\ refDirExists
    /\ packPhase = "packed_written"
    /\ casRetries < MaxRetries
    /\ casRetries' = casRetries + 1
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   refDirExists, refDirRmdirBudget, logicalRef,
                   scanPackedSnap, scanVerBefore, scanRetries,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   ownerPhase, snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone>>

SnapUpdateRefCas ==
    /\ ownerPhase = "snap_update_ref"
    /\ IF ~refDirExists
       THEN IF RefDirRetryEnabled /\ casRetries < MaxRetries
            THEN /\ casRetries' = casRetries + 1
                 /\ ownerPhase' = "snap_update_ref_ensure_dir"
                 /\ UNCHANGED <<looseRef, logicalRef, snapCasMismatch, snapDone>>
            ELSE /\ snapCasMismatch' = TRUE
                 /\ ownerPhase' = "failed"
                 /\ UNCHANGED <<looseRef, logicalRef, snapDone, casRetries>>
       ELSE IF snapExpectedOld = EffectiveRef("head")
            THEN /\ looseRef' = [looseRef EXCEPT !["head"] = 2]
                 /\ logicalRef' = [logicalRef EXCEPT !["head"] = 2]
                 /\ snapDone' = TRUE
                 /\ ownerPhase' = "idle"
                 /\ UNCHANGED <<snapCasMismatch, casRetries>>
            ELSE /\ snapCasMismatch' = TRUE
                 /\ ownerPhase' = "failed"
                 /\ UNCHANGED <<looseRef, logicalRef, snapDone, casRetries>>
    /\ UNCHANGED <<packedRef, packedVer, packPhase, packToPrune,
                   refDirExists, refDirRmdirBudget,
                   scanPackedSnap, scanVerBefore, scanRetries,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   snapExpectedOld,
                   rmScanVals, rmCasMismatch, rmDone>>

-----------------------------------------------------------------------------
(* MetaFS `rm` under exclusive NodeLock *)

RmBegin ==
    /\ ownerPhase = "idle"
    /\ ~rmDone
    /\ ownerPhase' = "rm_scan_start"
    /\ scanRetries' = 0
    /\ casRetries' = 0
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   refDirExists, refDirRmdirBudget, logicalRef,
                   scanPackedSnap, scanVerBefore,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone>>

RmScanStart ==
    /\ ownerPhase = "rm_scan_start"
    /\ scanPackedSnap' = packedRef
    /\ scanVerBefore' = packedVer
    /\ ownerPhase' = "rm_scan_finish"
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   refDirExists, refDirRmdirBudget, logicalRef,
                   scanRetries,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone, casRetries>>

RmScanFinish ==
    /\ ownerPhase = "rm_scan_finish"
    /\ IF SeqlockEnabled /\ packedVer # scanVerBefore
       THEN /\ scanRetries < MaxRetries
            /\ scanRetries' = scanRetries + 1
            /\ ownerPhase' = "rm_scan_start"
            /\ UNCHANGED rmScanVals
       ELSE /\ rmScanVals' = MergedScan(looseRef, scanPackedSnap)
            /\ ownerPhase' = "rm_delete"
            /\ UNCHANGED scanRetries
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   refDirExists, refDirRmdirBudget, logicalRef,
                   scanPackedSnap, scanVerBefore,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   snapExpectedOld, snapCasMismatch, snapDone,
                   rmCasMismatch, rmDone, casRetries>>

RmDeleteLockContention ==
    /\ ownerPhase = "rm_delete"
    /\ packPhase = "packed_written"
    /\ \E r \in Refs : rmScanVals[r] # 0
    /\ casRetries < MaxRetries
    /\ casRetries' = casRetries + 1
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   refDirExists, refDirRmdirBudget, logicalRef,
                   scanPackedSnap, scanVerBefore, scanRetries,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   ownerPhase, snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone>>

(*
 * Atomic batch CAS delete (`git update-ref --no-deref --stdin`):
 * deletes every `(r, sha)` present in `rmScanVals` if all match `EffectiveRef(r)`.
 * Under the fixed protocol, proceeds to a seqlock-protected re-scan before
 * marking `rm` complete.
 *)
RmDeleteBatch ==
    /\ ownerPhase = "rm_delete"
    /\ LET toDel == {r \in Refs : rmScanVals[r] # 0} IN
       IF \A r \in toDel : rmScanVals[r] = EffectiveRef(r)
       THEN /\ looseRef' = [r \in Refs |-> IF r \in toDel THEN 0 ELSE looseRef[r]]
            /\ packedRef' = [r \in Refs |-> IF r \in toDel THEN 0 ELSE packedRef[r]]
            /\ logicalRef' = [r \in Refs |-> IF r \in toDel THEN 0 ELSE logicalRef[r]]
            /\ LET rem == packToPrune \ toDel IN
               /\ packToPrune' = rem
               /\ packPhase' = IF rem = {} THEN "idle" ELSE "packed_written"
            /\ IF SeqlockEnabled
               THEN /\ ownerPhase' = "rm_verify_start"
                    /\ UNCHANGED rmDone
               ELSE /\ rmDone' = TRUE
                    /\ ownerPhase' = "idle"
            /\ UNCHANGED rmCasMismatch
       ELSE /\ rmCasMismatch' = TRUE
            /\ ownerPhase' = "failed"
            /\ UNCHANGED <<looseRef, packedRef, logicalRef, packToPrune, packPhase, rmDone>>
    /\ UNCHANGED <<packedVer, refDirExists, refDirRmdirBudget,
                   scanPackedSnap, scanVerBefore, scanRetries,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, casRetries>>

RmVerifyStart ==
    /\ ownerPhase = "rm_verify_start"
    /\ scanPackedSnap' = packedRef
    /\ scanVerBefore' = packedVer
    /\ ownerPhase' = "rm_verify_finish"
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   refDirExists, refDirRmdirBudget, logicalRef,
                   scanRetries,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   snapExpectedOld, snapCasMismatch, snapDone,
                   rmScanVals, rmCasMismatch, rmDone, casRetries>>

RmVerifyFinish ==
    /\ ownerPhase = "rm_verify_finish"
    /\ IF SeqlockEnabled /\ packedVer # scanVerBefore
       THEN /\ scanRetries < MaxRetries
            /\ scanRetries' = scanRetries + 1
            /\ ownerPhase' = "rm_verify_start"
            /\ UNCHANGED <<rmScanVals, rmDone>>
       ELSE LET seen == MergedScan(looseRef, scanPackedSnap) IN
            IF \E r \in Refs : seen[r] # 0
            THEN /\ rmScanVals' = seen
                 /\ ownerPhase' = "rm_delete"
                 /\ UNCHANGED <<scanRetries, rmDone>>
            ELSE /\ rmDone' = TRUE
                 /\ ownerPhase' = "idle"
                 /\ UNCHANGED <<scanRetries, rmScanVals>>
    /\ UNCHANGED <<looseRef, packedRef, packedVer, packPhase, packToPrune,
                   refDirExists, refDirRmdirBudget, logicalRef,
                   scanPackedSnap, scanVerBefore,
                   objDirExists, objWritten, gcRmdirBudget, objRetries, objWriteFailed,
                   snapExpectedOld, snapCasMismatch, snapDone,
                   rmCasMismatch, casRetries>>

-----------------------------------------------------------------------------
(* Cycle back to fresh node after clean deletion (prevents terminal deadlock) *)

ResetNode ==
    /\ ownerPhase = "idle"
    /\ rmDone
    /\ packPhase = "idle"
    /\ looseRef' = InitRefMap
    /\ packedRef' = ZeroRefMap
    /\ packedVer' = 0
    /\ packToPrune' = {}
    /\ refDirExists' = TRUE
    /\ refDirRmdirBudget' = MaxRetries
    /\ logicalRef' = InitRefMap
    /\ scanPackedSnap' = ZeroRefMap
    /\ scanVerBefore' = 0
    /\ scanRetries' = 0
    /\ objDirExists' = FALSE
    /\ objWritten' = FALSE
    /\ gcRmdirBudget' = MaxRetries
    /\ objRetries' = 0
    /\ objWriteFailed' = FALSE
    /\ ownerPhase' = "idle"
    /\ snapExpectedOld' = 0
    /\ snapCasMismatch' = FALSE
    /\ snapDone' = FALSE
    /\ rmScanVals' = ZeroRefMap
    /\ rmCasMismatch' = FALSE
    /\ rmDone' = FALSE
    /\ casRetries' = 0
    /\ UNCHANGED packPhase

-----------------------------------------------------------------------------
(* Next-state relation *)

Next ==
    \/ GitPackRefsWritePacked
    \/ \E r \in Refs : GitPackRefsPruneOne(r)
    \/ GitPackRefsRmdirEmptyRefDir
    \/ GitGcRmdirEmptyObjDir
    \/ SnapBegin
    \/ SnapScanStart
    \/ SnapScanFinish
    \/ SnapObjEnsureDir
    \/ SnapObjCreateTmp
    \/ SnapUpdateRefEnsureDir
    \/ SnapUpdateRefLockContention
    \/ SnapUpdateRefCas
    \/ RmBegin
    \/ RmScanStart
    \/ RmScanFinish
    \/ RmDeleteLockContention
    \/ RmDeleteBatch
    \/ RmVerifyStart
    \/ RmVerifyFinish
    \/ ResetNode

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety Invariants *)

TypeOK ==
    /\ looseRef \in [Refs -> Vals \cup {0}]
    /\ packedRef \in [Refs -> Vals \cup {0}]
    /\ packedVer \in 0..MaxPackRuns
    /\ packPhase \in PackPhases
    /\ packToPrune \subseteq Refs
    /\ refDirExists \in BOOLEAN
    /\ refDirRmdirBudget \in 0..MaxRetries
    /\ logicalRef \in [Refs -> Vals \cup {0}]
    /\ scanPackedSnap \in [Refs -> Vals \cup {0}]
    /\ scanVerBefore \in 0..MaxPackRuns
    /\ scanRetries \in 0..MaxRetries
    /\ objDirExists \in BOOLEAN
    /\ objWritten \in BOOLEAN
    /\ gcRmdirBudget \in 0..MaxRetries
    /\ objRetries \in 0..MaxRetries
    /\ objWriteFailed \in BOOLEAN
    /\ ownerPhase \in OwnerPhases
    /\ snapExpectedOld \in Vals \cup {0}
    /\ snapCasMismatch \in BOOLEAN
    /\ snapDone \in BOOLEAN
    /\ rmScanVals \in [Refs -> Vals \cup {0}]
    /\ rmCasMismatch \in BOOLEAN
    /\ rmDone \in BOOLEAN
    /\ casRetries \in 0..MaxRetries

NoFalseCasOnOwnedRef == ~snapCasMismatch /\ ~rmCasMismatch

RmLeavesZeroRefs == rmDone => \A r \in Refs : EffectiveRef(r) = 0

NoTransientObjWriteFailure == ~objWriteFailed

EffectiveRefMatchesLogical == \A r \in Refs : EffectiveRef(r) = logicalRef[r]

PackToPruneCleanWhenIdle == (packPhase = "idle") => (packToPrune = {})

SnapUpdatesHead ==
    (snapDone /\ ~rmDone /\ ownerPhase \notin {"rm_verify_start", "rm_verify_finish"})
        => (EffectiveRef("head") = 2)

ObjWrittenDisjointFromFailure == ~(objWritten /\ objWriteFailed)

=============================================================================
