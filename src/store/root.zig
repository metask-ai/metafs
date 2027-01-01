//! SQLite WAL persistence layer wrapping vendored `vendor/sqlite3/sqlite3.c`
//! (schema v4 / MetaFS v1.0.0).
//! Dependency rule (DESIGN.md §2.2): depends on `core` and vendored `sqlite3.c`.

const std = @import("std");
const core = @import("core");

pub const sqlite = @import("sqlite.zig");
pub const types = @import("types.zig");
pub const layout = @import("layout.zig");
pub const repo = @import("repo.zig");
pub const node = @import("node.zig");
pub const checkpoint = @import("checkpoint.zig");
pub const lock = @import("lock.zig");
pub const gc = @import("gc.zig");
pub const slots = @import("slots.zig");
pub const steps = @import("steps.zig");
pub const resources = @import("resources.zig");
pub const ledger_trace = @import("ledger_trace.zig");
pub const liveness = @import("liveness.zig");

// Core SQLite bindings & database handle
pub const sqlite3 = sqlite.sqlite3;
pub const sqlite3_stmt = sqlite.sqlite3_stmt;
pub const SQLITE_OK = sqlite.SQLITE_OK;
pub const SQLITE_BUSY = sqlite.SQLITE_BUSY;
pub const SQLITE_LOCKED = sqlite.SQLITE_LOCKED;
pub const SQLITE_CONSTRAINT = sqlite.SQLITE_CONSTRAINT;
pub const SQLITE_ROW = sqlite.SQLITE_ROW;
pub const SQLITE_DONE = sqlite.SQLITE_DONE;
pub const SQLITE_INTEGER = sqlite.SQLITE_INTEGER;
pub const SQLITE_FLOAT = sqlite.SQLITE_FLOAT;
pub const SQLITE_TEXT = sqlite.SQLITE_TEXT;
pub const SQLITE_BLOB = sqlite.SQLITE_BLOB;
pub const SQLITE_NULL = sqlite.SQLITE_NULL;
pub const SQLITE_OPEN_READWRITE = sqlite.SQLITE_OPEN_READWRITE;
pub const SQLITE_OPEN_CREATE = sqlite.SQLITE_OPEN_CREATE;
pub const SQLITE_OPEN_MEMORY = sqlite.SQLITE_OPEN_MEMORY;

pub const Error = sqlite.Error;
pub const Db = sqlite.Db;
pub const Stmt = sqlite.Stmt;
pub const schema_v2_sql = sqlite.schema_v2_sql;
pub const sqliteVersion = sqlite.sqliteVersion;
pub const isThreadsafe = sqlite.isThreadsafe;
pub const isLoadExtensionOmitted = sqlite.isLoadExtensionOmitted;
pub const isFts5Enabled = sqlite.isFts5Enabled;

// Types & enum codecs
pub const FsType = types.FsType;
pub const SnapshotKind = types.SnapshotKind;
pub const PolicyEntryKind = types.PolicyEntryKind;
pub const SeedOrigin = types.SeedOrigin;
pub const OpType = types.OpType;
pub const OpStep = types.OpStep;
pub const OpStatus = types.OpStatus;
pub const freeRecords = types.freeRecords;

pub const RepoInsert = types.RepoInsert;
pub const RepoRecord = types.RepoRecord;
pub const WorkspaceInsert = types.WorkspaceInsert;
pub const WorkspaceRecord = types.WorkspaceRecord;
pub const DeletedWorkspaceInsert = types.DeletedWorkspaceInsert;
pub const DeletedWorkspaceRecord = types.DeletedWorkspaceRecord;
pub const SnapshotCacheInsert = types.SnapshotCacheInsert;
pub const SnapshotCacheRecord = types.SnapshotCacheRecord;
pub const PolicyEntryInput = types.PolicyEntryInput;
pub const PolicyEntryRecord = types.PolicyEntryRecord;
pub const SeedEntryInput = types.SeedEntryInput;
pub const SeedEntryRecord = types.SeedEntryRecord;
pub const OpJournalRecord = types.OpJournalRecord;

// ID & layout helpers
pub const computeRepoId = layout.computeRepoId;
pub const generateId = layout.generateId;
pub const resolveHomeFromEnv = layout.resolveHomeFromEnv;
pub const resolveMetafsHome = layout.resolveMetafsHome;
pub const stateDbPath = layout.stateDbPath;
pub const locksDir = layout.locksDir;
pub const storeLockPath = layout.storeLockPath;
pub const buildSlotsLockPath = layout.buildSlotsLockPath;
pub const nodeLocksDir = layout.nodeLocksDir;
pub const nodeLockPath = layout.nodeLockPath;
pub const repoDir = layout.repoDir;
pub const nodeDir = layout.nodeDir;
pub const nodeIndexPath = layout.nodeIndexPath;
pub const nodeWorkPath = layout.nodeWorkPath;
pub const nodeRoGitDirPath = layout.nodeRoGitDirPath;
pub const nodeRoGitHeadPath = layout.nodeRoGitHeadPath;
pub const nodeRoGitCommonDirPath = layout.nodeRoGitCommonDirPath;
pub const nodeEphemeralPath = layout.nodeEphemeralPath;
pub const repoRuntimeRoot = layout.repoRuntimeRoot;
pub const nodeRuntimeDir = layout.nodeRuntimeDir;
pub const nodeBindingsJsonPath = layout.nodeBindingsJsonPath;
pub const nodeBindingsEnvPath = layout.nodeBindingsEnvPath;
pub const projectStoreDir = layout.projectStoreDir;
pub const projectStateDbPath = layout.projectStateDbPath;
pub const projectLocksDir = layout.projectLocksDir;
pub const projectNodesDir = layout.projectNodesDir;
pub const projectNodeDir = layout.projectNodeDir;
pub const projectNodeWorkPath = layout.projectNodeWorkPath;
pub const projectNodeIndexPath = layout.projectNodeIndexPath;
pub const projectNodeRoGitDirPath = layout.projectNodeRoGitDirPath;
pub const projectNodeEphemeralPath = layout.projectNodeEphemeralPath;
pub const projectRuntimeRoot = layout.projectRuntimeRoot;
pub const projectNodeRuntimeDir = layout.projectNodeRuntimeDir;
pub const projectNodeBindingsJsonPath = layout.projectNodeBindingsJsonPath;
pub const projectNodeBindingsEnvPath = layout.projectNodeBindingsEnvPath;
pub const projectShimsDir = layout.projectShimsDir;
pub const resolveProjectPath = layout.resolveProjectPath;
pub const toRelProjectPath = layout.toRelProjectPath;
pub const hostResourcesDbPath = layout.hostResourcesDbPath;
pub const hostResourcesConfigPath = layout.hostResourcesConfigPath;
pub const hostResourcesLocksDir = layout.hostResourcesLocksDir;
pub const hostResourcesLockPath = layout.hostResourcesLockPath;

// Repo CRUD
pub const insertRepo = repo.insertRepo;
pub const getRepoByRoot = repo.getRepoByRoot;
pub const getRepoById = repo.getRepoById;
pub const getPrimaryRepo = repo.getPrimaryRepo;

// Workspaces, deleted_workspaces audit, Layer B1/B2
pub const insertWorkspace = node.insertWorkspace;
pub const hydrateWorkspacePaths = node.hydrateWorkspacePaths;
pub const updateWorkspaceSlotValues = node.updateWorkspaceSlotValues;
pub const allocateSmallestFreeSlot = node.allocateSmallestFreeSlot;
pub const getWorkspaceById = node.getWorkspaceById;
pub const getWorkspaceByName = node.getWorkspaceByName;
pub const getWorkspaceByWorkPath = node.getWorkspaceByWorkPath;
pub const listWorkspaces = node.listWorkspaces;
pub const listStuckWorkspaces = node.listStuckWorkspaces;
pub const transitionWorkspaceState = node.transitionWorkspaceState;
pub const updateWorkspaceReady = node.updateWorkspaceReady;
pub const updateWorkspaceBackendUsed = node.updateWorkspaceBackendUsed;
pub const updateWorkspaceCursor = node.updateWorkspaceCursor;
pub const updateWorkspaceExport = node.updateWorkspaceExport;
pub const incrementWorkspaceNextSeq = node.incrementWorkspaceNextSeq;
pub const updateWorkspaceMetadata = node.updateWorkspaceMetadata;
pub const completeWorkspaceDeletion = node.completeWorkspaceDeletion;
pub const deleteAbortedCreatingWorkspace = node.deleteAbortedCreatingWorkspace;
pub const deleteCorruptedGhostWorkspace = node.deleteCorruptedGhostWorkspace;
pub const listDeletedWorkspaces = node.listDeletedWorkspaces;
pub const findLatestDeletedByName = node.findLatestDeletedByName;
pub const putPolicyEntries = node.putPolicyEntries;
pub const listPolicyEntries = node.listPolicyEntries;
pub const putSeedEntries = node.putSeedEntries;
pub const listSeedEntries = node.listSeedEntries;

// Rebuildable snapshot_cache
pub const insertSnapshotCache = checkpoint.insertSnapshotCache;
pub const getSnapshotCacheBySeq = checkpoint.getSnapshotCacheBySeq;
pub const getSnapshotCacheBySha = checkpoint.getSnapshotCacheBySha;
pub const listSnapshotCache = checkpoint.listSnapshotCache;
pub const replaceSnapshotCacheForNode = checkpoint.replaceSnapshotCacheForNode;

// Locking, op_journal, build leases
pub const NodeLock = lock.NodeLock;
pub const NodeOpStatus = lock.NodeOpStatus;
pub const LeaseAliveStatus = liveness.LeaseAliveStatus;
pub const isPidAlive = liveness.isPidAlive;
pub const isProcessGroupAlive = liveness.isProcessGroupAlive;
pub const classifyLeaseLiveness = liveness.classifyLeaseLiveness;
pub const isOpHolderAlive = liveness.isOpHolderAlive;
pub const dead_holder_error_message = lock.dead_holder_error_message;
pub const getPendingOpForNode = lock.getPendingOpForNode;
pub const markOpStatus = lock.markOpStatus;
pub const reclaimDeadPendingOp = lock.reclaimDeadPendingOp;
pub const beginOp = lock.beginOp;
pub const beginOpWithStartTime = lock.beginOpWithStartTime;
pub const updateOpStep = lock.updateOpStep;
pub const finishOp = lock.finishOp;
pub const listPendingOps = lock.listPendingOps;
pub const listRecoverableOps = lock.listRecoverableOps;
pub const listOps = lock.listOps;
pub const hasActiveBuildLeases = lock.hasActiveBuildLeases;
pub const inspectRecoverableOpForNode = lock.inspectRecoverableOpForNode;
pub const hasRecoverableOpForNode = lock.hasRecoverableOpForNode;

// Pure hygiene GC
pub const purgeOldFinishedOps = gc.purgeOldFinishedOps;
pub const purgeOrphanSteps = gc.purgeOrphanSteps;

// First-class Step ledger
pub const StepAct = steps.StepAct;
pub const StepStatus = steps.StepStatus;
pub const StepRecord = steps.StepRecord;
pub const CompletedStepInput = steps.CompletedStepInput;
pub const BeginExecStepInput = steps.BeginExecStepInput;
pub const FinishExecStepInput = steps.FinishExecStepInput;
pub const sanitizeCommandPreview = steps.sanitizeCommandPreview;
pub const computeCommandId = steps.computeCommandId;
pub const recordCompletedStep = steps.recordCompletedStep;
pub const beginExecStep = steps.beginExecStep;
pub const finishExecStep = steps.finishExecStep;
pub const pruneWorkspaceExecSteps = steps.pruneWorkspaceExecSteps;
pub const latestStepIdForNode = steps.latestStepIdForNode;
pub const listRecentSteps = steps.listRecentSteps;
pub const listRepoSteps = steps.listRepoSteps;
pub const listObservedStepsForDigest = steps.listObservedStepsForDigest;
pub const traceLineageSteps = steps.traceLineageSteps;

// Global build concurrency slot pool
pub const LeaseMode = slots.LeaseMode;
pub const HostResources = slots.HostResources;
pub const EnvelopeSource = slots.EnvelopeSource;
pub const HostEnvelope = slots.HostEnvelope;
pub const BuildSlotLeaseRecord = slots.BuildSlotLeaseRecord;
pub const LockSpec = slots.LockSpec;
pub const ResourceLockRecord = slots.ResourceLockRecord;
pub const AcquiredResources = slots.AcquiredResources;
pub const SlotRequest = slots.SlotRequest;
pub const AcquiredSlot = slots.AcquiredSlot;
pub const BuildSlotsLock = slots.BuildSlotsLock;
pub const currentKernelDomainId = slots.currentKernelDomainId;
pub const probeHostEnvelope = slots.probeHostEnvelope;
pub const probeContainerOomKills = slots.probeContainerOomKills;
pub const probeHostResources = slots.probeHostResources;
pub const computeGlobalMaxJobs = slots.computeGlobalMaxJobs;
pub const isLowMemThrottled = slots.isLowMemThrottled;
pub const parseCgroupSelfRelPath = slots.parseCgroupSelfRelPath;
pub const parseCgroupCpuMax = slots.parseCgroupCpuMax;
pub const parseCgroupMemoryMax = slots.parseCgroupMemoryMax;
pub const parseCgroupInactiveFileBytes = slots.parseCgroupInactiveFileBytes;
pub const parseCgroupOomKills = slots.parseCgroupOomKills;
pub const parsePsiSomeAvg10 = slots.parsePsiSomeAvg10;
pub const defaultPooledJobsCap = slots.defaultPooledJobsCap;
pub const computeGrantedJobs = slots.computeGrantedJobs;
pub const currentPid = slots.currentPid;
pub const getProcessStartTimeMs = slots.getProcessStartTimeMs;
pub const isProcessAlive = slots.isProcessAlive;
pub const isLeaseRecordAlive = slots.isLeaseRecordAlive;
pub const isLeaseHolderAlive = slots.isLeaseHolderAlive;
pub const reclaimDeadBuildSlots = slots.reclaimDeadBuildSlots;
pub const reclaimDeadBuildSlotsLocked = slots.reclaimDeadBuildSlotsLocked;
pub const reclaimDeadResourceLocks = slots.reclaimDeadResourceLocks;
pub const reclaimDeadResourceLocksLocked = slots.reclaimDeadResourceLocksLocked;
pub const acquireBuildSlot = slots.acquireBuildSlot;
pub const acquireBuildSlotAndLocks = slots.acquireBuildSlotAndLocks;
pub const bindBuildSlotToChildPgid = slots.bindBuildSlotToChildPgid;
pub const bindChildPgidToLocks = slots.bindChildPgidToLocks;
pub const releaseBuildSlot = slots.releaseBuildSlot;
pub const releaseResourceLocks = slots.releaseResourceLocks;
pub const revokeBuildSlotLocked = slots.revokeBuildSlotLocked;
pub const revokeResourceLock = slots.revokeResourceLock;
pub const listActiveBuildSlots = slots.listActiveBuildSlots;
pub const listActiveBuildSlotsReadOnly = slots.listActiveBuildSlotsReadOnly;
pub const listActiveResourceLocks = slots.listActiveResourceLocks;
pub const listActiveResourceLocksReadOnly = slots.listActiveResourceLocksReadOnly;
pub const hasActiveResourceLocks = slots.hasActiveResourceLocks;

// Pure host-global resource ledger & project-scoped slot allocations
pub const PortRangeConfig = resources.PortRangeConfig;
pub const HostResourcesConfig = resources.HostResourcesConfig;
pub const parseHostResourcesConfig = resources.parseHostResourcesConfig;
pub const HostResourceLock = resources.HostResourceLock;
pub const HostAllocationRecord = resources.HostAllocationRecord;
pub const ProjectAllocationRecord = resources.ProjectAllocationRecord;
pub const freePoolItem = resources.freePoolItem;
pub const serializePoolItem = resources.serializePoolItem;
pub const computePoolItemKey = resources.computePoolItemKey;
pub const isLoopbackPortFree = resources.isLoopbackPortFree;
pub const claimHostPorts = resources.claimHostPorts;
pub const claimHostPortsExcluding = resources.claimHostPortsExcluding;
pub const claimHostPortsUnprobed = resources.claimHostPortsUnprobed;
pub const claimHostPoolItem = resources.claimHostPoolItem;
pub const releaseAllHostAllocations = resources.releaseAllHostAllocations;
pub const listHostAllocations = resources.listHostAllocations;
pub const claimProjectPort = resources.claimProjectPort;
pub const claimProjectPortExcluding = resources.claimProjectPortExcluding;
pub const claimProjectPoolItem = resources.claimProjectPoolItem;
pub const releaseProjectAllocationsForNode = resources.releaseProjectAllocationsForNode;
pub const listProjectAllocationsForNode = resources.listProjectAllocationsForNode;

test {
    _ = liveness;
    _ = slots;
    _ = steps;
    _ = ledger_trace;
    _ = @import("state_matrix_tests.zig");
}

// ---------------------------------------------------------------------------
// Core persistence contract tests (schema v5 / MetaFS v1.1+)
// ---------------------------------------------------------------------------

test "sqlite compile options and v2 version constants" {
    try std.testing.expect(sqliteVersion().len > 0);
    try std.testing.expectEqualStrings("3.55.0", sqliteVersion());
    try std.testing.expect(isThreadsafe());
    try std.testing.expect(isLoadExtensionOmitted());
    try std.testing.expect(!isFts5Enabled());
    try std.testing.expectEqual(@as(u32, 2), core.schema_version);
    try std.testing.expectEqualStrings("2.0.2", core.app_version);
}

test "Db.openFileReadOnlyImmutable reads WAL DB without creating -shm" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [128]u8 = undefined;
    const db_path = try std.fmt.bufPrintZ(&path_buf, ".zig-cache/tmp/{s}/imm.db", .{&tmp.sub_path});
    var shm_buf: [140]u8 = undefined;
    const shm_path = try std.fmt.bufPrint(&shm_buf, "{s}-shm", .{db_path});
    var wal_buf: [140]u8 = undefined;
    const wal_path = try std.fmt.bufPrint(&wal_buf, "{s}-wal", .{db_path});

    {
        var db = try Db.openFile(db_path);
        try db.exec("CREATE TABLE kv (k TEXT PRIMARY KEY, v INTEGER); INSERT INTO kv VALUES ('a', 42);");
        try db.exec("PRAGMA wal_checkpoint(TRUNCATE);");
        db.close();
    }
    std.Io.Dir.cwd().deleteFile(std.testing.io, wal_path) catch {};
    std.Io.Dir.cwd().deleteFile(std.testing.io, shm_path) catch {};

    var rdb = try Db.openFileReadOnlyImmutable(gpa, db_path);
    defer rdb.close();
    try std.testing.expectEqual(@as(i64, 1), try rdb.queryInt("PRAGMA query_only;"));
    try std.testing.expectEqual(@as(i64, 42), try rdb.queryInt("SELECT v FROM kv WHERE k = 'a';"));
    const shm_stat = std.Io.Dir.cwd().statFile(std.testing.io, shm_path, .{});
    try std.testing.expectError(error.FileNotFound, shm_stat);
}

test "Db.openFile enforces WAL, foreign_keys, and busy_timeout without initSchemaV2" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [128]u8 = undefined;
    const db_path = try std.fmt.bufPrintZ(&path_buf, ".zig-cache/tmp/{s}/state.db", .{&tmp.sub_path});

    var db = try Db.openFile(db_path);
    defer db.close();

    const mode = (try db.queryTextAlloc(gpa, "PRAGMA journal_mode;")).?;
    defer gpa.free(mode);
    try std.testing.expectEqualStrings("wal", mode);
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("PRAGMA foreign_keys;"));
    try std.testing.expectEqual(@as(i64, 5000), try db.queryInt("PRAGMA busy_timeout;"));
}

test "schema v4 enforces 4-state check, FK rules, no node_id FK on op_journal/leases, and indexes" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();

    try db.initSchemaV2();
    try std.testing.expectEqual(@as(i64, 5), try db.getUserVersion());

    const mode = (try db.queryTextAlloc(gpa, "PRAGMA journal_mode;")).?;
    defer gpa.free(mode);
    try std.testing.expectEqualStrings("memory", mode);

    const table_count = try db.queryInt(
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN (" ++
            "'repos','workspaces','snapshot_cache','node_policy_map'," ++
            "'node_seed_entries','build_slot_leases','op_journal','deleted_workspaces'," ++
            "'project_slot_allocations','host_resource_allocations','global_config');",
    );
    try std.testing.expectEqual(@as(i64, 11), table_count);
    try std.testing.expect(!try db.hasTable("clone_nodes"));
    try std.testing.expect(!try db.hasTable("checkpoints"));
    try std.testing.expect(!try db.hasTable("node_git_refs"));
    try std.testing.expect(!try db.hasColumn("PRAGMA table_info(repos);", "common_git_dir_path"));
    try std.testing.expect(try db.hasColumn("PRAGMA table_info(workspaces);", "public_base_sha"));
    try std.testing.expect(try db.hasColumn("PRAGMA table_info(workspaces);", "next_seq"));

    // Foreign key violation on repos must be rejected immediately.
    try std.testing.expectError(error.ExecFailed, db.exec(
        "INSERT INTO workspaces (node_id, repo_id, name, state, backend_used, work_path, index_path, base_commit_sha, cursor_commit_sha, origin_kind, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_bad', 'missing_repo', 'ws', 'ready', 'clonefile', '/w', '/i', '', '', 'host', 0, 0);",
    ));

    try db.exec(
        "INSERT INTO repos (repo_id, host_root_path, git_dir_path, ws_root_path, fs_type, cow_capability, created_at_ms, updated_at_ms) " ++
            "VALUES ('r_1', '/repo', '/repo/.git', '/ws', 'apfs', 'clonefile', 1, 1);",
    );

    // Removed 'pruned', 'pruning', and 'host_direct' must be rejected by CHECK.
    try std.testing.expectError(error.ExecFailed, db.exec(
        "INSERT INTO workspaces (node_id, repo_id, name, state, backend_used, work_path, index_path, base_commit_sha, cursor_commit_sha, origin_kind, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_p', 'r_1', 'ws-p', 'pruned', 'clonefile', '/w', '/i', '', '', 'host', 1, 1);",
    ));
    try std.testing.expectError(error.ExecFailed, db.exec(
        "INSERT INTO workspaces (node_id, repo_id, name, state, backend_used, work_path, index_path, base_commit_sha, cursor_commit_sha, origin_kind, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_pg', 'r_1', 'ws-pg', 'pruning', 'clonefile', '/w', '/i', '', '', 'host', 1, 1);",
    ));
    try std.testing.expectError(error.ExecFailed, db.exec(
        "INSERT INTO workspaces (node_id, repo_id, name, state, backend_used, work_path, index_path, base_commit_sha, cursor_commit_sha, origin_kind, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_hd', 'r_1', 'ws-hd', 'ready', 'host_direct', '/w', '/i', '', '', 'host', 1, 1);",
    ));

    // Rejected legacy op_types must fail op_journal CHECK.
    for ([_][:0]const u8{
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) VALUES ('o1', 'r_1', NULL, 'checkpoint', 's', 'pending', 1, 1, 1);",
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) VALUES ('o2', 'r_1', NULL, 'rollback', 's', 'pending', 1, 1, 1);",
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) VALUES ('o3', 'r_1', NULL, 'commit', 's', 'pending', 1, 1, 1);",
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) VALUES ('o4', 'r_1', NULL, 'fork', 's', 'pending', 1, 1, 1);",
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) VALUES ('o5', 'r_1', NULL, 'pin', 's', 'pending', 1, 1, 1);",
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) VALUES ('o6', 'r_1', NULL, 'unpin', 's', 'pending', 1, 1, 1);",
    }) |bad_sql| {
        try std.testing.expectError(error.ExecFailed, db.exec(bad_sql));
    }

    // op_journal and build_slot_leases allow non-existent node_id (no FK).
    try db.exec(
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) " ++
            "VALUES ('op_ghost', 'r_1', 'ws_deleted_id', 'snap', 'init', 'pending', 123, 1, 1);",
    );
    try std.testing.expectError(error.ExecFailed, db.exec(
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) " ++
            "VALUES ('op_ghost_dup', 'r_1', 'ws_deleted_id', 'rm', 'init', 'pending', 124, 2, 2);",
    ));
    try db.exec(
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) " ++
            "VALUES ('op_pool', 'r_1', NULL, 'pool', 'scan', 'committed', 125, 3, 3);",
    );
    try db.exec(
        "INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms) " ++
            "VALUES (123, 1, 'tok_deleted_id', 1, 900, 1, 1);",
    );

    // Idempotent initSchemaV2 on v5 returns cleanly.
    try db.initSchemaV2();
    try std.testing.expectEqual(@as(i64, 5), try db.getUserVersion());
}

fn setupTestRepo(db: *Db) Error![16]u8 {
    try db.initSchemaV2();
    const repo_id = computeRepoId("/abs/path/to/repo");
    try insertRepo(db, .{
        .repo_id = &repo_id,
        .host_root_path = "/abs/path/to/repo",
        .git_dir_path = "/abs/path/to/repo/.git",
        .ws_root_path = "/home/u/.metafs/repos",
        .fs_type = .apfs,
        .cow_capability = .apfs_clonefile,
        .default_adapters_json = "[\"zig\",\"rust\"]",
        .created_at_ms = 100,
        .updated_at_ms = 100,
    });
    return repo_id;
}

test "layout ID generators and ro-gitdir path helpers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const r1 = computeRepoId("/repo/alpha");
    const r2 = computeRepoId("/repo/alpha");
    const r3 = computeRepoId("/repo/beta");
    try std.testing.expectEqualStrings(&r1, &r2);
    try std.testing.expect(!std.mem.eql(u8, &r1, &r3));

    const nid1 = try generateId(gpa, "ws", io);
    defer gpa.free(nid1);
    const nid2 = try generateId(gpa, "ws", io);
    defer gpa.free(nid2);
    try std.testing.expect(std.mem.startsWith(u8, nid1, "ws_"));
    try std.testing.expectEqual(@as(usize, 19), nid1.len);
    try std.testing.expect(!std.mem.eql(u8, nid1, nid2));

    const h_override = try resolveHomeFromEnv(gpa, "/custom/metafs", "/Users/alice");
    defer gpa.free(h_override);
    try std.testing.expectEqualStrings("/custom/metafs", h_override);

    const h_default = try resolveHomeFromEnv(gpa, "", "/Users/alice");
    defer gpa.free(h_default);
    try std.testing.expectEqualStrings("/Users/alice/.metafs", h_default);
    try std.testing.expectError(error.InvalidInput, resolveHomeFromEnv(gpa, null, null));

    const ro_dir = try nodeRoGitDirPath(gpa, h_override, &r1, "ws_abc");
    defer gpa.free(ro_dir);
    const ro_head = try nodeRoGitHeadPath(gpa, h_override, &r1, "ws_abc");
    defer gpa.free(ro_head);
    const ro_common = try nodeRoGitCommonDirPath(gpa, h_override, &r1, "ws_abc");
    defer gpa.free(ro_common);
    try std.testing.expect(std.mem.endsWith(u8, ro_dir, "/nodes/ws_abc/ro-gitdir"));
    try std.testing.expect(std.mem.endsWith(u8, ro_head, "/nodes/ws_abc/ro-gitdir/HEAD"));
    try std.testing.expect(std.mem.endsWith(u8, ro_common, "/nodes/ws_abc/ro-gitdir/commondir"));

    try std.testing.expectError(error.InvalidInput, nodeRoGitDirPath(gpa, h_override, &r1, "../escape"));
    try std.testing.expectError(error.InvalidInput, nodeRoGitHeadPath(gpa, h_override, "a/b", "ws_abc"));
    try std.testing.expectError(error.InvalidInput, nodeRoGitCommonDirPath(gpa, h_override, &r1, "x\\y"));
}

test "repo CRUD round-trip and parameterized lookups" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupTestRepo(&db);

    var by_root = (try getRepoByRoot(gpa, &db, "/abs/path/to/repo")).?;
    defer by_root.deinit(gpa);
    try std.testing.expectEqualStrings(&repo_id, by_root.repo_id);
    try std.testing.expectEqual(FsType.apfs, by_root.fs_type);
    try std.testing.expectEqual(core.CowCapability.apfs_clonefile, by_root.cow_capability);
    try std.testing.expectEqualStrings("[\"zig\",\"rust\"]", by_root.default_adapters_json);

    var by_id = (try getRepoById(gpa, &db, &repo_id)).?;
    defer by_id.deinit(gpa);
    try std.testing.expectEqualStrings("/abs/path/to/repo/.git", by_id.git_dir_path);

    try std.testing.expect((try getRepoByRoot(gpa, &db, "' OR '1'='1")) == null);
    try std.testing.expect((try getRepoById(gpa, &db, "missing")) == null);
}

test "workspace CRUD, next_seq, Layer B1/B2, and snapshot_cache round-trip" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupTestRepo(&db);
    const sha0 = "0000000000000000000000000000000000000000";
    const sha1 = "1111111111111111111111111111111111111111";
    const sha2 = "2222222222222222222222222222222222222222";

    try std.testing.expectError(error.InvalidInput, insertWorkspace(&db, .{
        .node_id = "ws_bad",
        .repo_id = &repo_id,
        .name = "bad",
        .state = .creating,
        .backend_used = .host_direct,
        .work_path = "/ws/bad/work",
        .index_path = "/ws/bad/index",
        .origin_kind = .host,
        .created_at_ms = 1,
        .updated_at_ms = 1,
    }));

    const slot0 = try allocateSmallestFreeSlot(&db, &repo_id);
    try std.testing.expectEqual(@as(i64, 0), slot0);

    try insertWorkspace(&db, .{
        .node_id = "ws_1",
        .repo_id = &repo_id,
        .name = "alpha",
        .state = .creating,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/1/work",
        .index_path = "/ws/1/index",
        .origin_kind = .host,
        .origin_source_name = "host",
        .slot = slot0,
        .created_at_ms = 10,
        .updated_at_ms = 10,
    });
    try updateWorkspaceReady(&db, "ws_1", sha0, sha0, sha0, sha0, true, .dirty, 11);
    try updateWorkspaceExport(&db, "ws_1", "refs/heads/metafs/alpha", sha1, sha2, 12);
    try updateWorkspaceCursor(&db, "ws_1", sha1, true, 13);
    try updateWorkspaceMetadata(&db, "ws_1", "{\"note\":\"ok\"}", 14);

    try std.testing.expectEqual(@as(i64, 1), try incrementWorkspaceNextSeq(&db, "ws_1", 15));
    try std.testing.expectEqual(@as(i64, 2), try incrementWorkspaceNextSeq(&db, "ws_1", 16));

    var by_path = (try getWorkspaceByWorkPath(gpa, &db, "/ws/1/work")).?;
    defer by_path.deinit(gpa);
    try std.testing.expectEqualStrings("ws_1", by_path.node_id);
    try std.testing.expectEqualStrings(sha0, by_path.base_commit_sha);
    try std.testing.expectEqualStrings(sha1, by_path.cursor_commit_sha);
    try std.testing.expectEqualStrings(sha0, by_path.public_base_sha.?);
    try std.testing.expectEqual(@as(i64, 3), by_path.next_seq);
    try std.testing.expect(by_path.born_dirty);
    try std.testing.expectEqual(core.HostDirtyState.dirty, by_path.host_dirty_state);
    try std.testing.expectEqual(@as(i64, 1), by_path.build_generation);
    try std.testing.expectEqualStrings("{\"note\":\"ok\"}", by_path.metadata_json);

    // snapshot_cache insert & replace (never moves next_seq backwards).
    try insertSnapshotCache(&db, .{
        .node_id = "ws_1",
        .seq = 0,
        .git_commit_sha = sha0,
        .kind = .base,
        .born_dirty = true,
        .created_at_ms = 11,
    });
    try insertSnapshotCache(&db, .{
        .node_id = "ws_1",
        .seq = 1,
        .git_commit_sha = sha1,
        .kind = .snap,
        .parent_commit_sha = sha0,
        .message = "step 1",
        .files_changed = 4,
        .created_at_ms = 15,
    });

    var by_seq = (try getSnapshotCacheBySeq(gpa, &db, "ws_1", 1)).?;
    defer by_seq.deinit(gpa);
    try std.testing.expectEqualStrings(sha1, by_seq.git_commit_sha);
    try std.testing.expectEqual(SnapshotKind.snap, by_seq.kind);

    var by_sha = (try getSnapshotCacheBySha(gpa, &db, "ws_1", sha0)).?;
    defer by_sha.deinit(gpa);
    try std.testing.expectEqual(@as(i64, 0), by_sha.seq);
    try std.testing.expect(by_sha.born_dirty);

    // Replace with seq 0..1 keeps next_seq=3 (never regresses to 2).
    try replaceSnapshotCacheForNode(&db, "ws_1", &.{
        .{
            .node_id = "ws_1",
            .seq = 0,
            .git_commit_sha = sha0,
            .kind = .base,
            .created_at_ms = 11,
        },
        .{
            .node_id = "ws_1",
            .seq = 1,
            .git_commit_sha = sha2,
            .kind = .snap,
            .parent_commit_sha = sha0,
            .message = "rebuilt",
            .files_changed = 2,
            .created_at_ms = 20,
        },
    });
    var ws_after = (try getWorkspaceById(gpa, &db, "ws_1")).?;
    defer ws_after.deinit(gpa);
    try std.testing.expectEqual(@as(i64, 3), ws_after.next_seq);

    // Replace with seq 5 advances next_seq monotonically to 6.
    try replaceSnapshotCacheForNode(&db, "ws_1", &.{
        .{
            .node_id = "ws_1",
            .seq = 5,
            .git_commit_sha = sha2,
            .kind = .snap,
            .created_at_ms = 25,
        },
    });
    var ws_after2 = (try getWorkspaceById(gpa, &db, "ws_1")).?;
    defer ws_after2.deinit(gpa);
    try std.testing.expectEqual(@as(i64, 6), ws_after2.next_seq);

    const list = try listSnapshotCache(gpa, &db, "ws_1");
    defer freeRecords(SnapshotCacheRecord, gpa, list);
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqual(@as(i64, 5), list[0].seq);

    // Layer B1/B2 entries round-trip.
    try putPolicyEntries(&db, "ws_1", &.{.{
        .rel_path = "target",
        .entry_kind = .dir,
        .policy = .ephemeral,
        .placement = .external_dir,
        .seed_mode = .cow_from_warm_base,
        .source_rule = "adapter:rust",
        .bytes_hint = 1024,
    }});
    try putSeedEntries(&db, "ws_1", &.{.{
        .rel_path = ".env.local",
        .origin = .host_ignored,
        .entry_kind = .file,
        .size_bytes = 42,
        .mtime_ns = 2000,
        .mode = 0o600,
        .sha256 = "deadbeef",
    }});
    const policies = try listPolicyEntries(gpa, &db, "ws_1");
    defer freeRecords(PolicyEntryRecord, gpa, policies);
    const seeds = try listSeedEntries(gpa, &db, "ws_1");
    defer freeRecords(SeedEntryRecord, gpa, seeds);
    try std.testing.expectEqual(@as(usize, 1), policies.len);
    try std.testing.expectEqual(@as(usize, 1), seeds.len);
}

test "NodeLock contention, op_journal uniqueness, and hasActiveBuildLeases" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var locks_buf: [128]u8 = undefined;
    const locks_path = try std.fmt.bufPrint(&locks_buf, ".zig-cache/tmp/{s}/locks", .{&tmp.sub_path});

    var l1 = try NodeLock.acquire(io, locks_path, "ws_lock");
    defer l1.release();
    try std.testing.expect((try NodeLock.tryAcquire(io, locks_path, "ws_lock")) == null);

    var other = (try NodeLock.tryAcquire(io, locks_path, "ws_other")).?;
    other.release();
    l1.release();
    var l2 = (try NodeLock.tryAcquire(io, locks_path, "ws_lock")).?;
    l2.release();

    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupTestRepo(&db);

    try beginOp(&db, "op_1", &repo_id, "ws_1", .snap, .write_snap, "{\"k\":1}", 100, 1);
    try std.testing.expectError(
        error.PendingOpExists,
        beginOp(&db, "op_2", &repo_id, "ws_1", .rm, .deleting, "{}", 101, 2),
    );
    try updateOpStep(&db, "op_1", .ref_written, "{\"k\":2}", 3);

    const pending = try listPendingOps(gpa, &db, &repo_id);
    defer freeRecords(OpJournalRecord, gpa, pending);
    try std.testing.expectEqual(@as(usize, 1), pending.len);
    try std.testing.expectEqualStrings("ref_written", pending[0].step);

    try finishOp(&db, "op_1", .committed, null, 4);
    try beginOp(&db, "op_3", &repo_id, "ws_1", .rm, .deleting, "{}", 102, 5);
    try finishOp(&db, "op_3", .needs_doctor, "simulated crash", 6);
    const recoverable = try listRecoverableOps(gpa, &db, &repo_id);
    defer freeRecords(OpJournalRecord, gpa, recoverable);
    try std.testing.expectEqual(@as(usize, 1), recoverable.len);
    try std.testing.expectEqual(OpStatus.needs_doctor, recoverable[0].status);

    try std.testing.expect(!try hasActiveBuildLeases(&db, "ws_1"));
    try db.exec(
        "INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms) " ++
            "VALUES (999, 1000, 'ws_1', 2, 1800, 10, 10);",
    );
    try std.testing.expect(try hasActiveBuildLeases(&db, "ws_1"));
}

test "10-thread concurrent WAL stress test creates workspaces and snapshots with 0 errors" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [128]u8 = undefined;
    const db_path = try std.fmt.bufPrintZ(&path_buf, ".zig-cache/tmp/{s}/wal_stress.db", .{&tmp.sub_path});

    var main_db = try Db.openFile(db_path);
    defer main_db.close();
    const repo_id = try setupTestRepo(&main_db);

    const num_threads = 10;
    const ops_per_thread = 10;

    const WorkerCtx = struct {
        db_path: [:0]const u8,
        repo_id: [16]u8,
        tid: usize,
        err: ?anyerror = null,

        fn run(ctx: *@This()) void {
            ctx.work() catch |e| {
                ctx.err = e;
            };
        }

        fn work(ctx: *@This()) Error!void {
            var db = try Db.openFile(ctx.db_path);
            defer db.close();

            var nid_buf: [64]u8 = undefined;
            var name_buf: [64]u8 = undefined;
            var work_buf: [96]u8 = undefined;
            var idx_buf: [96]u8 = undefined;
            var sha_buf: [64]u8 = undefined;

            var i: usize = 0;
            while (i < ops_per_thread) : (i += 1) {
                const nid = std.fmt.bufPrint(&nid_buf, "ws_t{d}_{d}", .{ ctx.tid, i }) catch return error.InvalidInput;
                const name = std.fmt.bufPrint(&name_buf, "ws-t{d}-{d}", .{ ctx.tid, i }) catch return error.InvalidInput;
                const work_path = std.fmt.bufPrint(&work_buf, "/ws/t{d}/{d}/work", .{ ctx.tid, i }) catch return error.InvalidInput;
                const index_path = std.fmt.bufPrint(&idx_buf, "/ws/t{d}/{d}/index", .{ ctx.tid, i }) catch return error.InvalidInput;
                const sha = std.fmt.bufPrint(&sha_buf, "{x:0>40}", .{ctx.tid * 1000 + i}) catch return error.InvalidInput;
                const ts: i64 = @intCast(1000 + ctx.tid * 100 + i);

                try db.beginImmediate();
                errdefer db.rollback();

                try insertWorkspace(&db, .{
                    .node_id = nid,
                    .repo_id = &ctx.repo_id,
                    .name = name,
                    .state = .creating,
                    .backend_used = .apfs_clonefile,
                    .work_path = work_path,
                    .index_path = index_path,
                    .origin_kind = .host,
                    .created_at_ms = ts,
                    .updated_at_ms = ts,
                });
                try insertSnapshotCache(&db, .{
                    .node_id = nid,
                    .seq = 0,
                    .git_commit_sha = sha,
                    .kind = .base,
                    .created_at_ms = ts,
                });
                try updateWorkspaceReady(&db, nid, sha, sha, sha, sha, false, .clean, ts + 1);
                try db.commit();
            }
        }
    };

    var ctxs: [num_threads]WorkerCtx = undefined;
    var threads: [num_threads]std.Thread = undefined;
    for (0..num_threads) |tid| {
        ctxs[tid] = .{
            .db_path = db_path,
            .repo_id = repo_id,
            .tid = tid,
        };
        threads[tid] = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctxs[tid]});
    }
    for (&threads) |*t| t.join();

    for (&ctxs) |*ctx| {
        if (ctx.err) |e| return e;
    }

    const expected: usize = num_threads * ops_per_thread;
    const rows = try listWorkspaces(gpa, &main_db, &repo_id);
    defer freeRecords(WorkspaceRecord, gpa, rows);
    try std.testing.expectEqual(expected, rows.len);
    try std.testing.expectEqual(@as(i64, expected), try main_db.queryInt("SELECT COUNT(*) FROM snapshot_cache;"));
}

test "isPidAlive, reclaimDeadPendingOp, getPendingOpForNode, and markOpStatus" {
    const gpa = std.testing.allocator;
    const my_pid: i64 = @intCast(std.c.getpid());
    const dead_pid: i64 = 999_999_999;

    try std.testing.expect(isPidAlive(my_pid));
    try std.testing.expect(!isPidAlive(dead_pid));
    try std.testing.expect(!isPidAlive(0));
    try std.testing.expect(!isPidAlive(-1));
    try std.testing.expect(!isPidAlive(std.math.maxInt(i64)));

    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupTestRepo(&db);

    try std.testing.expect((try getPendingOpForNode(gpa, &db, "ws_dead")) == null);
    try std.testing.expect((try reclaimDeadPendingOp(gpa, &db, "ws_dead", 10)) == null);

    try beginOp(&db, "op_dead", &repo_id, "ws_dead", .snap, .write_snap, "{\"seq\":1}", dead_pid, 10);
    try std.testing.expectError(
        error.PendingOpExists,
        beginOp(&db, "op_dead_2", &repo_id, "ws_dead", .snap, .write_snap, "{}", my_pid, 11),
    );

    var reclaimed = (try reclaimDeadPendingOp(gpa, &db, "ws_dead", 12)).?;
    defer reclaimed.deinit(gpa);
    try std.testing.expectEqual(OpStatus.needs_doctor, reclaimed.status);
    try std.testing.expectEqualStrings(dead_holder_error_message, reclaimed.error_message.?);

    try beginOp(&db, "op_dead_2", &repo_id, "ws_dead", .snap, .write_snap, "{}", my_pid, 14);
    try markOpStatus(&db, "op_dead", .committed, null, 15);
    try std.testing.expectError(error.InvalidStateTransition, markOpStatus(&db, "op_dead", .pending, null, 16));
    try std.testing.expectError(error.NotFound, markOpStatus(&db, "op_missing", .aborted, "nope", 16));
    try markOpStatus(&db, "op_dead_2", .aborted, "rolled back", 17);
    try std.testing.expect((try getPendingOpForNode(gpa, &db, "ws_dead")) == null);

    try beginOp(&db, "op_live", &repo_id, "ws_live", .restore, .checkout, "{}", my_pid, 20);
    try std.testing.expect((try reclaimDeadPendingOp(gpa, &db, "ws_live", 21)) == null);
    var still_live = (try getPendingOpForNode(gpa, &db, "ws_live")).?;
    defer still_live.deinit(gpa);
    try std.testing.expectEqualStrings("op_live", still_live.op_id);
}
