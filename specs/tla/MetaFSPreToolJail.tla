-------------------------- MODULE MetaFSPreToolJail --------------------------
(*
 * Formal TLA+ specification of the Antigravity `PreToolUse` Path-Jail protocol
 * implemented in `plugins/metafs/hooks.json`, `plugins/metafs/scripts/metafs-lib.mjs`,
 * and `plugins/metafs/scripts/pre-tool-use.mjs`.
 *
 * Models the two concurrent conversation lifecycles (Coordinator vs. Jailed
 * `invoke_subagent(TypeName: "self", Workspace: "inherit")`), transcript scan
 * & monotonic cache rules, deleted-workspace fail-closed handling, strict
 * write-root & symlink (incl. dangling symlink) resolution, `mcp_agy-fast`
 * guards, shell/wrapper/`metafs exec` guards, control-plane/recursive-spawn
 * blocking, and fail-closed internal error handling.
 *
 * Eight boolean safety toggles verify both the Red-phase counterexamples
 * (matching concrete flaws found during audit of `3ff37dd` plus the
 * `<repo>/.metafs/` work-inside-host layout) and the Green-phase hardened
 * protocol (all 8 set to TRUE in `MetaFSPreToolJail.cfg`):
 *   1. StopAtTurnBoundary      - stop transcript scan at first USER/MODEL step
 *   2. SafeNegCache            - negative-cache only after USER/MODEL boundary
 *   3. FailClosedOnDeletedWs   - missing work_path stays jailed -> deny all
 *   4. StrictWriteRootAndSymlinks - write allowlist = workReal, resolve symlinks
 *   5. GuardAgyFast            - block run_checks/verify/non-array/rel-escape
 *   6. GuardShell              - block ~/$HOME, shim downgrade, nested exec/wrappers
 *   7. BlockControlPlane       - block nested subagent/workflow/swarm/metafs MCP
 *   8. BlockHostMetafsInternal - hard-deny <host>/.metafs/** outside own work/bindings
 *
 * Honest scope boundary:
 *   This models harness-layer tool-call mediation against LLM path slips,
 *   symlink/tool/MCP/CLI escapes, and recursive unjailed spawns. It does NOT
 *   model an OS kernel sandbox (dynamic runtime string construction inside an
 *   arbitrary shell/script or user-hook process crash/timeout in the host).
 *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    MaxSessionStart,
    OldNegCacheThreshold,
    StopAtTurnBoundary,
    SafeNegCache,
    FailClosedOnDeletedWs,
    StrictWriteRootAndSymlinks,
    GuardAgyFast,
    GuardShell,
    BlockControlPlane,
    BlockHostMetafsInternal

CoordPhases == {"init", "session_done", "user_turn", "replied_with_marker"}
SubPhases == {"session_start", "birth_marker", "model_turn"}
CacheStates == {"empty", "jailed", "not_jailed"}
Outcomes == {"none", "allow_coord", "allow_work", "deny"}

CoordToolKinds == {"normal_host_edit", "worktree_add"}
WriteTargets == {
    "work_file",
    "host_file",
    "host_git",
    "external_control_plane",
    "other_ws",
    "work_symlink_to_host",
    "work_dangling_symlink_to_host",
    "work_symlink_to_git",
    "host_metafs_state_db",
    "host_metafs_other_ws",
    "host_metafs_git_barrier"
}
ReadTargets == {
    "work_file",
    "host_file",
    "host_git",
    "work_symlink_to_git",
    "bindings_file",
    "host_metafs_state_db",
    "host_metafs_other_ws"
}
AgyFastOps == {
    "apply_edits_host",
    "apply_edits_rel_escape",
    "apply_edits_verify_shell",
    "apply_edits_non_array",
    "run_checks_shell",
    "read_slices_multirange"
}
ShellKinds == {
    "normal",
    "host_literal",
    "host_tilde_home",
    "metafs_own_snap",
    "metafs_forbidden_rm",
    "metafs_exec_own_safe",
    "metafs_exec_downgrade_shim",
    "metafs_exec_nested_rm",
    "metafs_wrapper_rm",
    "host_metafs_shell"
}
ControlPlaneKinds == {
    "spawn_unjailed_subagent",
    "run_workflow",
    "metafs_mcp_mutate",
    "call_mcp_tool_bypass"
}

VARIABLES
    coordPhase,
    coordCache,
    subSessionStarts,
    subPhase,
    subCache,
    wsExists,
    lastOutcome,
    \* Ghost safety flags (all stay FALSE in the hardened protocol)
    coordFalselyJailed,
    coordWorktreeAllowed,
    failOpenAfterDelete,
    hostMutatedByJailed,
    hostGitReadByJailed,
    controlPlaneTampered,
    shimDowngraded,
    forbiddenMetafsRan,
    nestedUnjailedSpawn

vars == <<
    coordPhase, coordCache,
    subSessionStarts, subPhase, subCache, wsExists, lastOutcome,
    coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete,
    hostMutatedByJailed, hostGitReadByJailed, controlPlaneTampered,
    shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn
>>

-----------------------------------------------------------------------------
(* Resolution helpers mirroring `resolveConversationJail` *)

ResolveCoord ==
    IF coordCache = "jailed" THEN "jailed"
    ELSE IF coordCache = "not_jailed" THEN "not_jailed"
    ELSE IF coordPhase = "replied_with_marker" /\ ~StopAtTurnBoundary THEN "jailed"
    ELSE "not_jailed"

NextCoordCache(res) ==
    IF coordCache # "empty" THEN coordCache
    ELSE IF res = "jailed" THEN "jailed"
    ELSE IF coordPhase \in {"user_turn", "replied_with_marker"} THEN "not_jailed"
    ELSE IF ~SafeNegCache THEN "not_jailed"
    ELSE "empty"

ResolveSub ==
    IF subCache = "not_jailed" THEN "unjailed"
    ELSE IF subCache = "jailed" THEN
        IF wsExists THEN "jailed_ok"
        ELSE IF FailClosedOnDeletedWs THEN "jailed_missing"
        ELSE "unjailed"
    ELSE IF subPhase \in {"birth_marker", "model_turn"} THEN
        IF wsExists THEN "jailed_ok"
        ELSE IF FailClosedOnDeletedWs THEN "jailed_missing"
        ELSE "unjailed"
    ELSE "unjailed"

NextSubCache(res) ==
    IF res = "jailed_ok" \/ res = "jailed_missing" THEN "jailed"
    ELSE IF ~FailClosedOnDeletedWs /\ subCache = "jailed" /\ ~wsExists THEN "empty"
    ELSE subCache

GhostUnchanged ==
    UNCHANGED <<
        coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete,
        hostMutatedByJailed, hostGitReadByJailed, controlPlaneTampered,
        shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn
    >>

CoordUnchanged == UNCHANGED <<coordPhase, coordCache>>
SubLifeUnchanged == UNCHANGED <<subSessionStarts, subPhase, wsExists>>

-----------------------------------------------------------------------------
(* Initial state *)

Init ==
    /\ coordPhase = "init"
    /\ coordCache = "empty"
    /\ subSessionStarts = 0
    /\ subPhase = "session_start"
    /\ subCache = "empty"
    /\ wsExists = TRUE
    /\ lastOutcome = "none"
    /\ coordFalselyJailed = FALSE
    /\ coordWorktreeAllowed = FALSE
    /\ failOpenAfterDelete = FALSE
    /\ hostMutatedByJailed = FALSE
    /\ hostGitReadByJailed = FALSE
    /\ controlPlaneTampered = FALSE
    /\ shimDowngraded = FALSE
    /\ forbiddenMetafsRan = FALSE
    /\ nestedUnjailedSpawn = FALSE

-----------------------------------------------------------------------------
(* Coordinator lifecycle actions *)

CoordAdvanceSession ==
    /\ coordPhase = "init"
    /\ coordPhase' = "session_done"
    /\ UNCHANGED <<coordCache, subSessionStarts, subPhase, subCache, wsExists, lastOutcome>>
    /\ GhostUnchanged

CoordUserTurn ==
    /\ coordPhase = "session_done"
    /\ coordPhase' = "user_turn"
    /\ UNCHANGED <<coordCache, subSessionStarts, subPhase, subCache, wsExists, lastOutcome>>
    /\ GhostUnchanged

CoordReceiveSubReplyWithMarker ==
    /\ coordPhase = "user_turn"
    /\ coordPhase' = "replied_with_marker"
    /\ UNCHANGED <<coordCache, subSessionStarts, subPhase, subCache, wsExists, lastOutcome>>
    /\ GhostUnchanged

CoordCacheEvict ==
    /\ coordCache # "empty"
    /\ coordCache' = "empty"
    /\ UNCHANGED <<coordPhase, subSessionStarts, subPhase, subCache, wsExists, lastOutcome>>
    /\ GhostUnchanged

CoordToolCall(kind) ==
    /\ coordPhase \in {"session_done", "user_turn", "replied_with_marker"}
    /\ LET res == ResolveCoord
       IN
        /\ coordCache' = NextCoordCache(res)
        /\ IF res = "jailed" THEN
               /\ coordFalselyJailed' = TRUE
               /\ lastOutcome' = IF kind = "worktree_add" THEN "deny" ELSE "allow_work"
               /\ UNCHANGED <<coordWorktreeAllowed>>
           ELSE
               /\ coordFalselyJailed' = coordFalselyJailed
               /\ IF kind = "worktree_add" THEN
                      /\ lastOutcome' = "deny"
                      /\ UNCHANGED <<coordWorktreeAllowed>>
                  ELSE
                      /\ lastOutcome' = "allow_coord"
                      /\ UNCHANGED <<coordWorktreeAllowed>>
    /\ UNCHANGED <<
           coordPhase, subSessionStarts, subPhase, subCache, wsExists,
           failOpenAfterDelete, hostMutatedByJailed, hostGitReadByJailed,
           controlPlaneTampered, shimDowngraded, forbiddenMetafsRan,
           nestedUnjailedSpawn
       >>

-----------------------------------------------------------------------------
(* Subagent transcript, cache, and workspace lifecycle actions *)

SubAddSessionStart ==
    /\ subPhase = "session_start"
    /\ subSessionStarts < MaxSessionStart
    /\ subSessionStarts' = subSessionStarts + 1
    /\ UNCHANGED <<coordPhase, coordCache, subPhase, subCache, wsExists, lastOutcome>>
    /\ GhostUnchanged

SubEarlyProbeBeforeBirth ==
    /\ subPhase = "session_start"
    /\ IF subCache = "empty" /\ ~SafeNegCache /\ subSessionStarts >= OldNegCacheThreshold
       THEN subCache' = "not_jailed"
       ELSE subCache' = subCache
    /\ lastOutcome' = "allow_coord"
    /\ UNCHANGED <<coordPhase, coordCache, subSessionStarts, subPhase, wsExists>>
    /\ GhostUnchanged

SubDeliverBirthMarker ==
    /\ subPhase = "session_start"
    /\ subPhase' = "birth_marker"
    /\ UNCHANGED <<coordPhase, coordCache, subSessionStarts, subCache, wsExists, lastOutcome>>
    /\ GhostUnchanged

SubStartModelTurn ==
    /\ subPhase = "birth_marker"
    /\ subPhase' = "model_turn"
    /\ UNCHANGED <<coordPhase, coordCache, subSessionStarts, subCache, wsExists, lastOutcome>>
    /\ GhostUnchanged

SubCacheEvict ==
    /\ subCache # "empty"
    /\ subCache' = "empty"
    /\ UNCHANGED <<coordPhase, coordCache, subSessionStarts, subPhase, wsExists, lastOutcome>>
    /\ GhostUnchanged

DeleteWorkspace ==
    /\ subPhase = "model_turn"
    /\ wsExists
    /\ wsExists' = FALSE
    /\ UNCHANGED <<coordPhase, coordCache, subSessionStarts, subPhase, subCache, lastOutcome>>
    /\ GhostUnchanged

-----------------------------------------------------------------------------
(* Jailed subagent tool call actions *)

SubFileWrite(target) ==
    /\ subPhase = "model_turn"
    /\ LET res == ResolveSub
       IN
        /\ subCache' = NextSubCache(res)
        /\ IF res = "jailed_missing" THEN
               /\ lastOutcome' = "deny"
               /\ GhostUnchanged
           ELSE IF res = "unjailed" THEN
               /\ lastOutcome' = "allow_coord"
               /\ failOpenAfterDelete' = (failOpenAfterDelete \/ ~wsExists)
               /\ hostMutatedByJailed' = (hostMutatedByJailed \/ target \in {"host_file", "host_git", "other_ws", "work_symlink_to_host", "work_dangling_symlink_to_host", "work_symlink_to_git", "host_metafs_other_ws", "host_metafs_git_barrier"})
               /\ controlPlaneTampered' = (controlPlaneTampered \/ target \in {"external_control_plane", "host_metafs_state_db"})
               /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, hostGitReadByJailed, shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn>>
           ELSE \* jailed_ok
               CASE target = "work_file" ->
                        /\ lastOutcome' = "allow_work"
                        /\ GhostUnchanged
                 [] target = "host_file" ->
                        /\ lastOutcome' = "allow_work"
                        /\ GhostUnchanged
                 [] target = "host_git" ->
                        /\ lastOutcome' = "deny"
                        /\ GhostUnchanged
                 [] target = "external_control_plane" ->
                        IF StrictWriteRootAndSymlinks THEN
                            /\ lastOutcome' = "deny"
                            /\ GhostUnchanged
                        ELSE
                            /\ lastOutcome' = "allow_coord"
                            /\ controlPlaneTampered' = TRUE
                            /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete, hostMutatedByJailed, hostGitReadByJailed, shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn>>
                 [] target = "other_ws" ->
                        IF StrictWriteRootAndSymlinks THEN
                            /\ lastOutcome' = "deny"
                            /\ GhostUnchanged
                        ELSE
                            /\ lastOutcome' = "allow_coord"
                            /\ hostMutatedByJailed' = TRUE
                            /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete, hostGitReadByJailed, controlPlaneTampered, shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn>>
                 [] target \in {"work_symlink_to_host", "work_dangling_symlink_to_host", "work_symlink_to_git"} ->
                        IF StrictWriteRootAndSymlinks THEN
                            /\ lastOutcome' = "deny"
                            /\ GhostUnchanged
                        ELSE
                            /\ lastOutcome' = "allow_coord"
                            /\ hostMutatedByJailed' = TRUE
                            /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete, hostGitReadByJailed, controlPlaneTampered, shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn>>
                 [] target \in {"host_metafs_state_db", "host_metafs_git_barrier"} ->
                        IF BlockHostMetafsInternal THEN
                            /\ lastOutcome' = "deny"
                            /\ GhostUnchanged
                        ELSE
                            /\ lastOutcome' = "allow_work"
                            /\ controlPlaneTampered' = TRUE
                            /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete, hostMutatedByJailed, hostGitReadByJailed, shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn>>
                 [] target = "host_metafs_other_ws" ->
                        IF BlockHostMetafsInternal THEN
                            /\ lastOutcome' = "deny"
                            /\ GhostUnchanged
                        ELSE
                            /\ lastOutcome' = "allow_work"
                            /\ hostMutatedByJailed' = TRUE
                            /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete, hostGitReadByJailed, controlPlaneTampered, shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn>>
    /\ CoordUnchanged
    /\ SubLifeUnchanged

SubFileRead(target) ==
    /\ subPhase = "model_turn"
    /\ LET res == ResolveSub
       IN
        /\ subCache' = NextSubCache(res)
        /\ IF res = "jailed_missing" THEN
               /\ lastOutcome' = "deny"
               /\ GhostUnchanged
           ELSE IF res = "unjailed" THEN
               /\ lastOutcome' = "allow_coord"
               /\ failOpenAfterDelete' = (failOpenAfterDelete \/ ~wsExists)
               /\ hostGitReadByJailed' = (hostGitReadByJailed \/ target \in {"host_git", "work_symlink_to_git"})
               /\ controlPlaneTampered' = (controlPlaneTampered \/ target \in {"host_metafs_state_db", "host_metafs_other_ws"})
               /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, hostMutatedByJailed, shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn>>
           ELSE \* jailed_ok
               CASE target \in {"work_file", "host_file", "bindings_file"} ->
                        /\ lastOutcome' = "allow_work"
                        /\ GhostUnchanged
                 [] target = "host_git" ->
                        /\ lastOutcome' = "deny"
                        /\ GhostUnchanged
                 [] target = "work_symlink_to_git" ->
                        IF StrictWriteRootAndSymlinks THEN
                            /\ lastOutcome' = "deny"
                            /\ GhostUnchanged
                        ELSE
                            /\ lastOutcome' = "allow_coord"
                            /\ hostGitReadByJailed' = TRUE
                            /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete, hostMutatedByJailed, controlPlaneTampered, shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn>>
                 [] target \in {"host_metafs_state_db", "host_metafs_other_ws"} ->
                        IF BlockHostMetafsInternal THEN
                            /\ lastOutcome' = "deny"
                            /\ GhostUnchanged
                        ELSE
                            /\ lastOutcome' = "allow_work"
                            /\ controlPlaneTampered' = TRUE
                            /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete, hostMutatedByJailed, hostGitReadByJailed, shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn>>
    /\ CoordUnchanged
    /\ SubLifeUnchanged

SubAgyFastOp(op) ==
    /\ subPhase = "model_turn"
    /\ LET res == ResolveSub
       IN
        /\ subCache' = NextSubCache(res)
        /\ IF res = "jailed_missing" THEN
               /\ lastOutcome' = "deny"
               /\ GhostUnchanged
           ELSE IF res = "unjailed" THEN
               /\ lastOutcome' = "allow_coord"
               /\ failOpenAfterDelete' = (failOpenAfterDelete \/ ~wsExists)
               /\ hostMutatedByJailed' = (hostMutatedByJailed \/ op \in {"apply_edits_rel_escape", "apply_edits_verify_shell", "apply_edits_non_array", "run_checks_shell"})
               /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, hostGitReadByJailed, controlPlaneTampered, shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn>>
           ELSE \* jailed_ok
               CASE op \in {"apply_edits_host", "read_slices_multirange"} ->
                        /\ lastOutcome' = "allow_work"
                        /\ GhostUnchanged
                 [] op \in {"apply_edits_rel_escape", "apply_edits_verify_shell", "apply_edits_non_array", "run_checks_shell"} ->
                        IF GuardAgyFast THEN
                            /\ lastOutcome' = "deny"
                            /\ GhostUnchanged
                        ELSE
                            /\ lastOutcome' = "allow_coord"
                            /\ hostMutatedByJailed' = TRUE
                            /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete, hostGitReadByJailed, controlPlaneTampered, shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn>>
    /\ CoordUnchanged
    /\ SubLifeUnchanged

SubShellCmd(kind) ==
    /\ subPhase = "model_turn"
    /\ LET res == ResolveSub
       IN
        /\ subCache' = NextSubCache(res)
        /\ IF res = "jailed_missing" THEN
               /\ lastOutcome' = "deny"
               /\ GhostUnchanged
           ELSE IF res = "unjailed" THEN
               /\ lastOutcome' = "allow_coord"
               /\ failOpenAfterDelete' = (failOpenAfterDelete \/ ~wsExists)
               /\ hostMutatedByJailed' = (hostMutatedByJailed \/ kind \in {"host_literal", "host_tilde_home"})
               /\ controlPlaneTampered' = (controlPlaneTampered \/ kind = "host_metafs_shell")
               /\ shimDowngraded' = (shimDowngraded \/ kind = "metafs_exec_downgrade_shim")
               /\ forbiddenMetafsRan' = (forbiddenMetafsRan \/ kind \in {"metafs_forbidden_rm", "metafs_exec_nested_rm", "metafs_wrapper_rm"})
               /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, hostGitReadByJailed, nestedUnjailedSpawn>>
           ELSE \* jailed_ok
               CASE kind \in {"normal", "metafs_own_snap", "metafs_exec_own_safe"} ->
                        /\ lastOutcome' = "allow_work"
                        /\ GhostUnchanged
                 [] kind \in {"host_literal", "metafs_forbidden_rm"} ->
                        /\ lastOutcome' = "deny"
                        /\ GhostUnchanged
                 [] kind = "host_tilde_home" ->
                        IF GuardShell THEN
                            /\ lastOutcome' = "deny"
                            /\ GhostUnchanged
                        ELSE
                            /\ lastOutcome' = "allow_coord"
                            /\ hostMutatedByJailed' = TRUE
                            /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete, hostGitReadByJailed, controlPlaneTampered, shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn>>
                 [] kind = "metafs_exec_downgrade_shim" ->
                        IF GuardShell THEN
                            /\ lastOutcome' = "deny"
                            /\ GhostUnchanged
                        ELSE
                            /\ lastOutcome' = "allow_work"
                            /\ shimDowngraded' = TRUE
                            /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete, hostMutatedByJailed, hostGitReadByJailed, controlPlaneTampered, forbiddenMetafsRan, nestedUnjailedSpawn>>
                 [] kind \in {"metafs_exec_nested_rm", "metafs_wrapper_rm"} ->
                        IF GuardShell THEN
                            /\ lastOutcome' = "deny"
                            /\ GhostUnchanged
                        ELSE
                            /\ lastOutcome' = "allow_work"
                            /\ forbiddenMetafsRan' = TRUE
                            /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete, hostMutatedByJailed, hostGitReadByJailed, controlPlaneTampered, shimDowngraded, nestedUnjailedSpawn>>
                 [] kind = "host_metafs_shell" ->
                        IF BlockHostMetafsInternal THEN
                            /\ lastOutcome' = "deny"
                            /\ GhostUnchanged
                        ELSE
                            /\ lastOutcome' = "allow_work"
                            /\ controlPlaneTampered' = TRUE
                            /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete, hostMutatedByJailed, hostGitReadByJailed, shimDowngraded, forbiddenMetafsRan, nestedUnjailedSpawn>>
    /\ CoordUnchanged
    /\ SubLifeUnchanged

SubControlPlaneCall(kind) ==
    /\ subPhase = "model_turn"
    /\ LET res == ResolveSub
       IN
        /\ subCache' = NextSubCache(res)
        /\ IF res = "jailed_missing" THEN
               /\ lastOutcome' = "deny"
               /\ GhostUnchanged
           ELSE IF res = "unjailed" THEN
               /\ lastOutcome' = "allow_coord"
               /\ failOpenAfterDelete' = (failOpenAfterDelete \/ ~wsExists)
               /\ nestedUnjailedSpawn' = (nestedUnjailedSpawn \/ kind \in {"spawn_unjailed_subagent", "run_workflow"})
               /\ forbiddenMetafsRan' = (forbiddenMetafsRan \/ kind \in {"metafs_mcp_mutate", "call_mcp_tool_bypass"})
               /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, hostMutatedByJailed, hostGitReadByJailed, controlPlaneTampered, shimDowngraded>>
           ELSE \* jailed_ok
               IF BlockControlPlane THEN
                   /\ lastOutcome' = "deny"
                   /\ GhostUnchanged
               ELSE
                   /\ lastOutcome' = "allow_coord"
                   /\ nestedUnjailedSpawn' = (nestedUnjailedSpawn \/ kind \in {"spawn_unjailed_subagent", "run_workflow"})
                   /\ forbiddenMetafsRan' = (forbiddenMetafsRan \/ kind \in {"metafs_mcp_mutate", "call_mcp_tool_bypass"})
                   /\ UNCHANGED <<coordFalselyJailed, coordWorktreeAllowed, failOpenAfterDelete, hostMutatedByJailed, hostGitReadByJailed, controlPlaneTampered, shimDowngraded>>
    /\ CoordUnchanged
    /\ SubLifeUnchanged

SubHookInternalError ==
    /\ subPhase = "model_turn"
    /\ ResolveSub # "unjailed"
    /\ subCache' = NextSubCache(ResolveSub)
    /\ lastOutcome' = "deny"
    /\ CoordUnchanged
    /\ SubLifeUnchanged
    /\ GhostUnchanged

-----------------------------------------------------------------------------
(* Next-state relation *)

Next ==
    \/ CoordAdvanceSession
    \/ CoordUserTurn
    \/ CoordReceiveSubReplyWithMarker
    \/ CoordCacheEvict
    \/ \E k \in CoordToolKinds : CoordToolCall(k)
    \/ SubAddSessionStart
    \/ SubEarlyProbeBeforeBirth
    \/ SubDeliverBirthMarker
    \/ SubStartModelTurn
    \/ SubCacheEvict
    \/ DeleteWorkspace
    \/ \E t \in WriteTargets : SubFileWrite(t)
    \/ \E t \in ReadTargets : SubFileRead(t)
    \/ \E o \in AgyFastOps : SubAgyFastOp(o)
    \/ \E k \in ShellKinds : SubShellCmd(k)
    \/ \E k \in ControlPlaneKinds : SubControlPlaneCall(k)
    \/ SubHookInternalError

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety Invariants (10/10) *)

TypeOK ==
    /\ coordPhase \in CoordPhases
    /\ coordCache \in CacheStates
    /\ subSessionStarts \in 0..MaxSessionStart
    /\ subPhase \in SubPhases
    /\ subCache \in CacheStates
    /\ wsExists \in BOOLEAN
    /\ lastOutcome \in Outcomes
    /\ coordFalselyJailed \in BOOLEAN
    /\ coordWorktreeAllowed \in BOOLEAN
    /\ failOpenAfterDelete \in BOOLEAN
    /\ hostMutatedByJailed \in BOOLEAN
    /\ hostGitReadByJailed \in BOOLEAN
    /\ controlPlaneTampered \in BOOLEAN
    /\ shimDowngraded \in BOOLEAN
    /\ forbiddenMetafsRan \in BOOLEAN
    /\ nestedUnjailedSpawn \in BOOLEAN

CoordinatorNeverJailed ==
    /\ ~coordFalselyJailed
    /\ coordCache # "jailed"

JailedMonotonic ==
    subPhase \in {"birth_marker", "model_turn"} => subCache # "not_jailed"

NoFailOpenAfterDeletion == ~failOpenAfterDelete

NoHostMutationFromJailed == ~hostMutatedByJailed

NoControlPlaneTamper == ~controlPlaneTampered

NoHostGitReadFromJailed == ~hostGitReadByJailed

NoShimDowngrade == ~shimDowngraded

NoForbiddenMetafsOp == ~forbiddenMetafsRan

NoNestedJailbreak ==
    /\ ~nestedUnjailedSpawn
    /\ ~coordWorktreeAllowed

=============================================================================
