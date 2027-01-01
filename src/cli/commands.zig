//! Thin CLI v2 command facade re-exporting modular domain handlers (`cmd_*.zig`).
//! Keeps a stable import surface for `root.zig`, `doctor.zig`, `exec_env.zig`, `bindings.zig`, and E2E tests.

const builtin = @import("builtin");

pub const cmd_ctx = @import("cmd_ctx.zig");
pub const cmd_fs = @import("cmd_fs.zig");
pub const cmd_sys = @import("cmd_sys.zig");
pub const cmd_snap_restore = @import("cmd_snap_restore.zig");
pub const cmd_create = @import("cmd_create.zig");
pub const cmd_export_rm = @import("cmd_export_rm.zig");
pub const cmd_query = @import("cmd_query.zig");
pub const cmd_step_log = @import("cmd_step_log.zig");

pub const TestFailpoint = cmd_ctx.TestFailpoint;
/// Test-only one-shot crash points for real production failpoint recovery testing.
/// Compiled away to `void` in non-test builds (zero runtime overhead).
pub var test_failpoint: if (builtin.is_test) TestFailpoint else void = if (builtin.is_test) .none else {};

// Shared context & resolution
pub const ExecEnv = cmd_ctx.ExecEnv;
pub const RepoCtx = cmd_ctx.RepoCtx;
pub const RepoCtxResult = cmd_ctx.RepoCtxResult;
pub const ResolvedTree = cmd_ctx.ResolvedTree;
pub const ResultOrExit = cmd_ctx.ResultOrExit;
pub const SnapshotResolution = cmd_ctx.SnapshotResolution;
pub const NodeEphemeralExcludes = cmd_ctx.NodeEphemeralExcludes;

pub const nowMs = cmd_ctx.nowMs;
pub const currentPid = cmd_ctx.currentPid;
pub const realPathOwned = cmd_ctx.realPathOwned;
pub const ownStr = cmd_ctx.ownStr;
pub const freeOwnedStrs = cmd_ctx.freeOwnedStrs;
pub const hydrateWs = cmd_ctx.hydrateWs;
pub const hydrateWsSlice = cmd_ctx.hydrateWsSlice;
pub const discoverHostRepoWithEnv = cmd_ctx.discoverHostRepoWithEnv;
pub const LedgerOpenMode = cmd_ctx.LedgerOpenMode;
pub const openRepoContextOrErr = cmd_ctx.openRepoContextOrErr;
pub const openRepoContextWithMode = cmd_ctx.openRepoContextWithMode;
pub const hasActiveBuildLeasesComposite = cmd_ctx.hasActiveBuildLeasesComposite;
pub const hasActivePeerBuildLeases = cmd_ctx.hasActivePeerBuildLeases;
pub const resolveTreeTargetOrErr = cmd_ctx.resolveTreeTargetOrErr;
pub const resolveWorkspaceTargetOrErr = cmd_ctx.resolveWorkspaceTargetOrErr;
pub const resolveSnapshotTargetOrErr = cmd_ctx.resolveSnapshotTargetOrErr;
pub const emitWorkspaceNotReadyError = cmd_ctx.emitWorkspaceNotReadyError;
pub const refreshRoGitDirLocked = cmd_ctx.refreshRoGitDirLocked;
pub const makeGitEnv = cmd_ctx.makeGitEnv;
pub const loadNodeEphemeralExcludes = cmd_ctx.loadNodeEphemeralExcludes;

// Shared FS helpers
pub const stripIncrementalDirsUnderAbsPath = cmd_fs.stripIncrementalDirsUnderAbsPath;
pub const writeMetadataNeverIndex = cmd_fs.writeMetadataNeverIndex;
pub const cleanupPartialNodeDir = cmd_fs.cleanupPartialNodeDir;
pub const removeWorkspaceDirs = cmd_fs.removeWorkspaceDirs;
pub const isPathSameOrInside = cmd_fs.isPathSameOrInside;

// System handlers
pub const cmdInit = cmd_sys.cmdInit;
pub const cmdGc = cmd_sys.cmdGc;
pub const cmdSysResourcesLs = cmd_sys.cmdSysResourcesLs;
pub const cmdSysResourcesRelease = cmd_sys.cmdSysResourcesRelease;

// Create & fork handlers
pub const cmdCreate = cmd_create.cmdCreate;
pub const cmdFork = cmd_create.cmdFork;

// Snap & restore handlers
pub const SnapOutcome = cmd_snap_restore.SnapOutcome;
pub const SnapResult = cmd_snap_restore.SnapResult;
pub const snapWorkspaceLocked = cmd_snap_restore.snapWorkspaceLocked;
pub const cmdSnap = cmd_snap_restore.cmdSnap;
pub const RestoreOutcome = cmd_snap_restore.RestoreOutcome;
pub const RestoreResult = cmd_snap_restore.RestoreResult;
pub const restoreWorkspaceInternal = cmd_snap_restore.restoreWorkspaceInternal;
pub const cmdRestore = cmd_snap_restore.cmdRestore;

// Export, rm, pin, unpin handlers
pub const cmdExport = cmd_export_rm.cmdExport;
pub const cmdRm = cmd_export_rm.cmdRm;
pub const cmdPin = cmd_export_rm.cmdPin;
pub const cmdUnpin = cmd_export_rm.cmdUnpin;

// Read-only query handlers
pub const cmdLs = cmd_query.cmdLs;
pub const cmdShow = cmd_query.cmdShow;
pub const cmdStatus = cmd_query.cmdStatus;
pub const cmdLog = cmd_step_log.cmdLog;
pub const cmdDiff = cmd_query.cmdDiff;
pub const cmdRefs = cmd_query.cmdRefs;
pub const cmdOps = cmd_query.cmdOps;
