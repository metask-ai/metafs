//! SQLite WAL persistence layer wrapping vendored `vendor/sqlite3/sqlite3.c`.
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
pub const schema_v1_sql = sqlite.schema_v1_sql;
pub const active_slot_index_sql = sqlite.active_slot_index_sql;
pub const sqliteVersion = sqlite.sqliteVersion;
pub const isThreadsafe = sqlite.isThreadsafe;
pub const isLoadExtensionOmitted = sqlite.isLoadExtensionOmitted;
pub const isFts5Enabled = sqlite.isFts5Enabled;

// Types & enum codecs
pub const FsType = types.FsType;
pub const NodeKind = types.NodeKind;
pub const CheckpointKind = types.CheckpointKind;
pub const NodeGitRefKind = types.NodeGitRefKind;
pub const GcRefActionKind = types.GcRefActionKind;
pub const PolicyEntryKind = types.PolicyEntryKind;
pub const SeedOrigin = types.SeedOrigin;
pub const ResolvedSeedOrigin = types.ResolvedSeedOrigin;
pub const OpType = types.OpType;
pub const OpStatus = types.OpStatus;
pub const freeRecords = types.freeRecords;

pub const RepoInsert = types.RepoInsert;
pub const RepoRecord = types.RepoRecord;
pub const CloneNodeInsert = types.CloneNodeInsert;
pub const CloneNodeRecord = types.CloneNodeRecord;
pub const TreeNodeRecord = types.TreeNodeRecord;
pub const CheckpointInsert = types.CheckpointInsert;
pub const CheckpointRecord = types.CheckpointRecord;
pub const PolicyEntryInput = types.PolicyEntryInput;
pub const PolicyEntryRecord = types.PolicyEntryRecord;
pub const SeedEntryInput = types.SeedEntryInput;
pub const SeedEntryRecord = types.SeedEntryRecord;
pub const SeedSourceResolution = types.SeedSourceResolution;
pub const OpJournalRecord = types.OpJournalRecord;
pub const GcCheckpointCandidate = types.GcCheckpointCandidate;
pub const PurgeableTombstone = types.PurgeableTombstone;
pub const NodeGitRefInsert = types.NodeGitRefInsert;
pub const NodeGitRefRecord = types.NodeGitRefRecord;
pub const GcRefAction = types.GcRefAction;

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
pub const nodeEphemeralPath = layout.nodeEphemeralPath;
pub const repoRuntimeRoot = layout.repoRuntimeRoot;
pub const nodeRuntimeDir = layout.nodeRuntimeDir;
pub const nodeBindingsJsonPath = layout.nodeBindingsJsonPath;
pub const nodeBindingsEnvPath = layout.nodeBindingsEnvPath;

// Repo CRUD
pub const insertRepo = repo.insertRepo;
pub const getRepoByRoot = repo.getRepoByRoot;
pub const getRepoById = repo.getRepoById;

// Clone node, Layer B1/B2, tree query, seed fallback resolver
pub const insertNode = node.insertNode;
pub const allocateSmallestFreeSlot = node.allocateSmallestFreeSlot;
pub const getNodeById = node.getNodeById;
pub const getNodeByName = node.getNodeByName;
pub const listNodes = node.listNodes;
pub const listStuckNodes = node.listStuckNodes;
pub const transitionNodeState = node.transitionNodeState;
pub const updateNodeReady = node.updateNodeReady;
pub const updateNodeBackendUsed = node.updateNodeBackendUsed;
pub const updateNodeExport = node.updateNodeExport;
pub const updateNodeActiveCheckpoint = node.updateNodeActiveCheckpoint;
pub const updateNodeMetadata = node.updateNodeMetadata;
pub const listTreeNodes = node.listTreeNodes;
pub const putPolicyEntries = node.putPolicyEntries;
pub const listPolicyEntries = node.listPolicyEntries;
pub const putSeedEntries = node.putSeedEntries;
pub const listSeedEntries = node.listSeedEntries;
pub const resolveSeedSourceNode = node.resolveSeedSourceNode;

// Checkpoints
pub const insertCheckpoint = checkpoint.insertCheckpoint;
pub const getCheckpointById = checkpoint.getCheckpointById;
pub const getCheckpointBySeq = checkpoint.getCheckpointBySeq;
pub const getLatestCheckpoint = checkpoint.getLatestCheckpoint;
pub const nextCheckpointSeq = checkpoint.nextCheckpointSeq;
pub const listCheckpoints = checkpoint.listCheckpoints;
pub const upsertNodeGitRef = checkpoint.upsertNodeGitRef;
pub const getNodeHeadRef = checkpoint.getNodeHeadRef;
pub const listNodeGitRefs = checkpoint.listNodeGitRefs;
pub const deleteNodeGitRef = checkpoint.deleteNodeGitRef;
pub const findCoveringRefForCheckpoint = checkpoint.findCoveringRefForCheckpoint;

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
pub const hasActiveBuildLeases = lock.hasActiveBuildLeases;
pub const inspectRecoverableOpForNode = lock.inspectRecoverableOpForNode;
pub const hasRecoverableOpForNode = lock.hasRecoverableOpForNode;

// Crash-safe GC
pub const findGcEligibleCheckpoints = gc.findGcEligibleCheckpoints;
pub const findGcRefActions = gc.findGcRefActions;
pub const findPurgeableTombstones = gc.findPurgeableTombstones;
pub const deleteCheckpointRow = gc.deleteCheckpointRow;
pub const finalizeGcRefAction = gc.finalizeGcRefAction;
pub const deleteTombstoneNodeRow = gc.deleteTombstoneNodeRow;

// Global build concurrency slot pool (M2)
pub const LeaseMode = slots.LeaseMode;
pub const HostResources = slots.HostResources;
pub const BuildSlotLeaseRecord = slots.BuildSlotLeaseRecord;
pub const SlotRequest = slots.SlotRequest;
pub const AcquiredSlot = slots.AcquiredSlot;
pub const BuildSlotsLock = slots.BuildSlotsLock;
pub const probeHostResources = slots.probeHostResources;
pub const computeGlobalMaxJobs = slots.computeGlobalMaxJobs;
pub const currentPid = slots.currentPid;
pub const getProcessStartTimeMs = slots.getProcessStartTimeMs;
pub const isLeaseRecordAlive = slots.isLeaseRecordAlive;
pub const isLeaseHolderAlive = slots.isLeaseHolderAlive;
pub const reclaimDeadBuildSlots = slots.reclaimDeadBuildSlots;
pub const reclaimDeadBuildSlotsLocked = slots.reclaimDeadBuildSlotsLocked;
pub const acquireBuildSlot = slots.acquireBuildSlot;
pub const bindBuildSlotToChildPgid = slots.bindBuildSlotToChildPgid;
pub const releaseBuildSlot = slots.releaseBuildSlot;
pub const revokeBuildSlotLocked = slots.revokeBuildSlotLocked;
pub const listActiveBuildSlots = slots.listActiveBuildSlots;
pub const listActiveBuildSlotsReadOnly = slots.listActiveBuildSlotsReadOnly;

test {
    _ = liveness;
    _ = slots;
    _ = @import("state_matrix_tests.zig");
}

// ---------------------------------------------------------------------------
// Core persistence contract tests
// ---------------------------------------------------------------------------

test "sqlite compile options and version" {
    try std.testing.expect(sqliteVersion().len > 0);
    try std.testing.expectEqualStrings("3.55.0", sqliteVersion());
    try std.testing.expect(isThreadsafe());
    try std.testing.expect(isLoadExtensionOmitted());
    try std.testing.expect(!isFts5Enabled());
    try std.testing.expectEqual(@as(u32, 1), core.schema_version);
}

test "Db.openFile enforces WAL, foreign_keys, and busy_timeout without initSchemaV1" {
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

test "schema v1 enforces 5-state check, FK, pending op uniqueness, and v1.1 columns" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();

    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("PRAGMA foreign_keys;"));
    try std.testing.expectEqual(@as(i64, 5000), try db.queryInt("PRAGMA busy_timeout;"));
    const mode = (try db.queryTextAlloc(gpa, "PRAGMA journal_mode;")).?;
    defer gpa.free(mode);
    try std.testing.expectEqualStrings("memory", mode);

    try db.initSchemaV1();

    const table_count = try db.queryInt(
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN (" ++
            "'repos','clone_nodes','checkpoints','node_policy_map'," ++
            "'node_seed_entries','build_slot_leases','op_journal');",
    );
    try std.testing.expectEqual(@as(i64, 7), table_count);

    // Foreign key violation must be rejected immediately.
    try std.testing.expectError(error.ExecFailed, db.exec(
        "INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, depth, state, backend_used, work_path, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_bad', 'missing_repo', 'ws', 'host_root', 0, 'ready', 'host_direct', '/tmp', 0, 0);",
    ));

    try db.exec(
        "INSERT INTO repos (repo_id, host_root_path, git_dir_path, ws_root_path, fs_type, cow_capability, created_at_ms, updated_at_ms) " ++
            "VALUES ('r_1', '/repo', '/repo/.git', '/ws', 'apfs', 'clonefile', 1, 1);",
    );

    // Removed 'committed' state must be rejected by clone_nodes.state CHECK.
    try std.testing.expectError(error.ExecFailed, db.exec(
        "INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, depth, state, backend_used, work_path, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_root', 'r_1', 'host', 'host_root', 0, 'committed', 'host_direct', '/repo', 1, 1);",
    ));

    // Valid host_root with new v1.1 columns.
    try db.exec(
        "INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, depth, state, backend_used, work_path, host_dirty_state, public_base_sha, last_export_tree_sha, build_generation, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_root', 'r_1', 'host', 'host_root', 0, 'ready', 'host_direct', '/repo', 'merging', NULL, NULL, 0, 1, 1);",
    );

    // Orthogonal node_policy_map placement + seed_mode and nullable dir seed entries.
    try db.exec(
        "INSERT INTO node_policy_map (node_id, rel_path, entry_kind, policy, placement, seed_mode, source_rule) " ++
            "VALUES ('n_root', 'target', 'dir', 'ephemeral', 'external_dir', 'cow_from_warm_base', 'adapter:rust');",
    );
    try db.exec(
        "INSERT INTO node_seed_entries (node_id, rel_path, origin, entry_kind, size_bytes, mtime_ns, mode, sha256) " ++
            "VALUES ('n_root', 'config/local', 'host_ignored', 'dir', NULL, 100, 493, NULL);",
    );

    // Partial unique index idx_op_journal_node_pending rejects duplicate pending ops for same node_id.
    try db.exec(
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) " ++
            "VALUES ('op_1', 'r_1', 'n_root', 'checkpoint', 'init', 'pending', 123, 1, 1);",
    );
    try std.testing.expectError(error.ExecFailed, db.exec(
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) " ++
            "VALUES ('op_2', 'r_1', 'n_root', 'rm', 'init', 'pending', 124, 2, 2);",
    ));
    // Non-pending rows and NULL node_id pending rows remain allowed.
    try db.exec(
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) " ++
            "VALUES ('op_3', 'r_1', 'n_root', 'checkpoint', 'done', 'committed', 123, 1, 3);",
    );
    try db.exec(
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) " ++
            "VALUES ('op_4', 'r_1', NULL, 'gc', 'scan', 'pending', 125, 4, 4);",
    );
}

// ---------------------------------------------------------------------------
// M1 tests (0 leaks under std.testing.allocator)
// ---------------------------------------------------------------------------

fn setupTestRepoAndRoot(db: *Db) Error![16]u8 {
    try db.initSchemaV1();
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
    try insertNode(db, .{
        .node_id = "n_root",
        .repo_id = &repo_id,
        .name = "host_root",
        .node_kind = .host_root,
        .depth = 0,
        .state = .ready,
        .backend_used = .host_direct,
        .work_path = "/abs/path/to/repo",
        .created_at_ms = 100,
        .updated_at_ms = 100,
    });
    return repo_id;
}

test "layout ID generators and path resolution" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const r1 = computeRepoId("/repo/alpha");
    const r2 = computeRepoId("/repo/alpha");
    const r3 = computeRepoId("/repo/beta");
    try std.testing.expectEqualStrings(&r1, &r2);
    try std.testing.expect(!std.mem.eql(u8, &r1, &r3));
    for (r1) |c| try std.testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));

    const nid1 = try generateId(gpa, "n", io);
    defer gpa.free(nid1);
    const nid2 = try generateId(gpa, "n", io);
    defer gpa.free(nid2);
    try std.testing.expect(std.mem.startsWith(u8, nid1, "n_"));
    try std.testing.expectEqual(@as(usize, 18), nid1.len);
    try std.testing.expect(!std.mem.eql(u8, nid1, nid2));

    const cid = try generateId(gpa, "ckpt", io);
    defer gpa.free(cid);
    try std.testing.expect(std.mem.startsWith(u8, cid, "ckpt_"));
    try std.testing.expectEqual(@as(usize, 21), cid.len);

    const h_override = try resolveHomeFromEnv(gpa, "/custom/metafs", "/Users/alice");
    defer gpa.free(h_override);
    try std.testing.expectEqualStrings("/custom/metafs", h_override);

    const h_default = try resolveHomeFromEnv(gpa, "", "/Users/alice");
    defer gpa.free(h_default);
    try std.testing.expectEqualStrings("/Users/alice/.metafs", h_default);

    try std.testing.expectError(error.InvalidInput, resolveHomeFromEnv(gpa, null, null));

    const sdb = try stateDbPath(gpa, h_override);
    defer gpa.free(sdb);
    try std.testing.expectEqualStrings("/custom/metafs/state.db", sdb);

    const sl = try storeLockPath(gpa, h_override);
    defer gpa.free(sl);
    try std.testing.expectEqualStrings("/custom/metafs/locks/store.lock", sl);

    const nl = try nodeLockPath(gpa, h_override, "n_abc");
    defer gpa.free(nl);
    try std.testing.expectEqualStrings("/custom/metafs/locks/nodes/n_abc.lock", nl);

    const ni = try nodeIndexPath(gpa, h_override, &r1, "n_abc");
    defer gpa.free(ni);
    const nw = try nodeWorkPath(gpa, h_override, &r1, "n_abc");
    defer gpa.free(nw);
    try std.testing.expect(std.mem.endsWith(u8, ni, "/n_abc/index"));
    try std.testing.expect(std.mem.endsWith(u8, nw, "/n_abc/work"));

    try std.testing.expectError(error.InvalidInput, nodeLockPath(gpa, h_override, "../escape"));
    try std.testing.expectError(error.InvalidInput, nodeWorkPath(gpa, h_override, &r1, "a/b"));
}

test "repo CRUD round-trip and parameterized lookups" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupTestRepoAndRoot(&db);

    var by_root = (try getRepoByRoot(gpa, &db, "/abs/path/to/repo")).?;
    defer by_root.deinit(gpa);
    try std.testing.expectEqualStrings(&repo_id, by_root.repo_id);
    try std.testing.expectEqual(FsType.apfs, by_root.fs_type);
    try std.testing.expectEqual(core.CowCapability.apfs_clonefile, by_root.cow_capability);
    try std.testing.expectEqualStrings("[\"zig\",\"rust\"]", by_root.default_adapters_json);

    var by_id = (try getRepoById(gpa, &db, &repo_id)).?;
    defer by_id.deinit(gpa);
    try std.testing.expectEqualStrings("/abs/path/to/repo/.git", by_id.git_dir_path);

    // SQL metacharacters must be safely bound as literal data, never interpolated.
    try std.testing.expect((try getRepoByRoot(gpa, &db, "' OR '1'='1")) == null);
    try std.testing.expect((try getRepoById(gpa, &db, "missing")) == null);
}

test "3-level genealogy tree query retains pruned ancestor A and omits dead leaf D" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupTestRepoAndRoot(&db);

    // host_root -> A -> B -> C, plus sibling leaf D
    try insertNode(&db, .{
        .node_id = "n_a",
        .repo_id = &repo_id,
        .name = "A",
        .node_kind = .workspace,
        .parent_node_id = "n_root",
        .depth = 1,
        .state = .creating,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/A/work",
        .created_at_ms = 101,
        .updated_at_ms = 101,
    });
    // Invalid transition creating -> pruning must fail.
    try std.testing.expectError(error.InvalidStateTransition, transitionNodeState(&db, "n_a", .creating, .pruning, null, 102));
    try updateNodeReady(&db, "n_a", "1111111111111111111111111111111111111111", "head0", "pub0", .dirty, null, 103);
    try updateNodeExport(&db, "n_a", "refs/heads/metafs/a", "exp_sha", "exp_tree", 104);
    // Double-ready must fail state guard.
    try std.testing.expectError(error.StateConflict, updateNodeReady(&db, "n_a", "x", "y", "z", .clean, null, 105));

    try insertNode(&db, .{
        .node_id = "n_b",
        .repo_id = &repo_id,
        .name = "B",
        .node_kind = .workspace,
        .parent_node_id = "n_a",
        .depth = 2,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/B/work",
        .created_at_ms = 110,
        .updated_at_ms = 110,
    });
    try insertNode(&db, .{
        .node_id = "n_c",
        .repo_id = &repo_id,
        .name = "C",
        .node_kind = .workspace,
        .parent_node_id = "n_b",
        .depth = 3,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/C/work",
        .created_at_ms = 120,
        .updated_at_ms = 120,
    });
    try insertNode(&db, .{
        .node_id = "n_d",
        .repo_id = &repo_id,
        .name = "D",
        .node_kind = .workspace,
        .parent_node_id = "n_root",
        .depth = 1,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/D/work",
        .created_at_ms = 130,
        .updated_at_ms = 130,
    });

    // Prune A (has live descendants B -> C) and D (dead leaf).
    try std.testing.expectError(error.StateConflict, transitionNodeState(&db, "n_a", .creating, .corrupted, null, 140));
    try transitionNodeState(&db, "n_a", .ready, .pruning, null, 141);
    try std.testing.expectError(error.InvalidInput, transitionNodeState(&db, "n_a", .pruning, .pruned, null, 142));
    try transitionNodeState(&db, "n_a", .pruning, .pruned, 143, 143);

    try transitionNodeState(&db, "n_d", .ready, .pruning, null, 144);
    try transitionNodeState(&db, "n_d", .pruning, .pruned, 145, 145);

    // Default tree query keeps host_root, A (placeholder!), B, C, and omits D.
    const default_tree = try listTreeNodes(gpa, &db, &repo_id, false);
    defer freeRecords(TreeNodeRecord, gpa, default_tree);
    try std.testing.expectEqual(@as(usize, 4), default_tree.len);
    try std.testing.expectEqualStrings("n_root", default_tree[0].node_id);
    try std.testing.expect(!default_tree[0].is_tombstone_placeholder);
    try std.testing.expectEqualStrings("n_a", default_tree[1].node_id);
    try std.testing.expect(default_tree[1].is_tombstone_placeholder);
    try std.testing.expectEqual(core.NodeState.pruned, default_tree[1].state);
    try std.testing.expectEqualStrings("refs/heads/metafs/a", default_tree[1].last_export_ref.?);
    try std.testing.expectEqualStrings("n_b", default_tree[2].node_id);
    try std.testing.expect(!default_tree[2].is_tombstone_placeholder);
    try std.testing.expectEqualStrings("n_c", default_tree[3].node_id);
    try std.testing.expect(!default_tree[3].is_tombstone_placeholder);

    // include_pruned=true includes dead leaf D.
    const full_tree = try listTreeNodes(gpa, &db, &repo_id, true);
    defer freeRecords(TreeNodeRecord, gpa, full_tree);
    try std.testing.expectEqual(@as(usize, 5), full_tree.len);
    try std.testing.expectEqualStrings("n_d", full_tree[2].node_id);
    try std.testing.expect(full_tree[2].is_tombstone_placeholder);

    // Active name D can be reused after old D is pruned.
    try insertNode(&db, .{
        .node_id = "n_d2",
        .repo_id = &repo_id,
        .name = "D",
        .node_kind = .workspace,
        .parent_node_id = "n_root",
        .depth = 1,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/D2/work",
        .created_at_ms = 150,
        .updated_at_ms = 150,
    });
    var d_active = (try getNodeByName(gpa, &db, &repo_id, "D", false)).?;
    defer d_active.deinit(gpa);
    try std.testing.expectEqualStrings("n_d2", d_active.node_id);

    const live_list = try listNodes(gpa, &db, &repo_id, false);
    defer freeRecords(CloneNodeRecord, gpa, live_list);
    try std.testing.expectEqual(@as(usize, 4), live_list.len);
}

test "resolveSeedSourceNode walks through pruned ancestors accurately" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupTestRepoAndRoot(&db);

    // Branch 1: host_root -> A (pruned) -> B (ready)
    try insertNode(&db, .{
        .node_id = "n_a",
        .repo_id = &repo_id,
        .name = "A",
        .node_kind = .workspace,
        .parent_node_id = "n_root",
        .depth = 1,
        .state = .pruned,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/A/work",
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .pruned_at_ms = 2,
    });
    try insertNode(&db, .{
        .node_id = "n_b",
        .repo_id = &repo_id,
        .name = "B",
        .node_kind = .workspace,
        .parent_node_id = "n_a",
        .depth = 2,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/B/work",
        .created_at_ms = 3,
        .updated_at_ms = 3,
    });

    var res_b = try resolveSeedSourceNode(gpa, &db, "n_b");
    defer res_b.deinit(gpa);
    try std.testing.expectEqualStrings("n_root", res_b.source_node_id);
    try std.testing.expectEqualStrings("/abs/path/to/repo", res_b.work_path);
    try std.testing.expectEqual(ResolvedSeedOrigin.host_fallback, res_b.seed_origin);

    // Branch 2: host_root -> G (ready) -> F (pruned) -> E (ready)
    try insertNode(&db, .{
        .node_id = "n_g",
        .repo_id = &repo_id,
        .name = "G",
        .node_kind = .workspace,
        .parent_node_id = "n_root",
        .depth = 1,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/G/work",
        .created_at_ms = 4,
        .updated_at_ms = 4,
    });
    try insertNode(&db, .{
        .node_id = "n_f",
        .repo_id = &repo_id,
        .name = "F",
        .node_kind = .workspace,
        .parent_node_id = "n_g",
        .depth = 2,
        .state = .pruned,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/F/work",
        .created_at_ms = 5,
        .updated_at_ms = 6,
        .pruned_at_ms = 6,
    });
    try insertNode(&db, .{
        .node_id = "n_e",
        .repo_id = &repo_id,
        .name = "E",
        .node_kind = .workspace,
        .parent_node_id = "n_f",
        .depth = 3,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/E/work",
        .created_at_ms = 7,
        .updated_at_ms = 7,
    });

    var res_e = try resolveSeedSourceNode(gpa, &db, "n_e");
    defer res_e.deinit(gpa);
    try std.testing.expectEqualStrings("n_g", res_e.source_node_id);
    try std.testing.expectEqualStrings("/ws/G/work", res_e.work_path);
    try std.testing.expectEqual(ResolvedSeedOrigin.ancestor_fallback, res_e.seed_origin);

    // Direct living workspace parent -> parent_inherited.
    try insertNode(&db, .{
        .node_id = "n_h",
        .repo_id = &repo_id,
        .name = "H",
        .node_kind = .workspace,
        .parent_node_id = "n_g",
        .depth = 2,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/H/work",
        .created_at_ms = 8,
        .updated_at_ms = 8,
    });
    var res_h = try resolveSeedSourceNode(gpa, &db, "n_h");
    defer res_h.deinit(gpa);
    try std.testing.expectEqualStrings("n_g", res_h.source_node_id);
    try std.testing.expectEqual(ResolvedSeedOrigin.parent_inherited, res_h.seed_origin);
}

test "checkpoints monotonic seq after rollback and Layer B1/B2 CRUD" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupTestRepoAndRoot(&db);

    try insertNode(&db, .{
        .node_id = "n_ws",
        .repo_id = &repo_id,
        .name = "ws",
        .node_kind = .workspace,
        .parent_node_id = "n_root",
        .depth = 1,
        .state = .creating,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/work",
        .created_at_ms = 1,
        .updated_at_ms = 1,
    });

    try std.testing.expectEqual(@as(i64, 0), try nextCheckpointSeq(&db, "n_ws"));
    try insertCheckpoint(&db, .{
        .checkpoint_id = "ckpt_0",
        .node_id = "n_ws",
        .seq = 0,
        .kind = .base,
        .git_commit_sha = "sha0",
        .git_ref = "refs/metafs/nodes/n_ws/base",
        .created_at_ms = 1,
    });
    try updateNodeReady(&db, "n_ws", "sha0", "head0", "pub0", .clean, "ckpt_0", 2);

    try std.testing.expectEqual(@as(i64, 1), try nextCheckpointSeq(&db, "n_ws"));
    try insertCheckpoint(&db, .{
        .checkpoint_id = "ckpt_1",
        .node_id = "n_ws",
        .seq = 1,
        .kind = .checkpoint,
        .git_commit_sha = "sha1",
        .git_ref = "refs/metafs/nodes/n_ws/ckpt-1",
        .parent_checkpoint_id = "ckpt_0",
        .message = "step 1",
        .files_changed = 3,
        .created_at_ms = 3,
    });
    try updateNodeActiveCheckpoint(&db, "n_ws", "ckpt_1", false, 4);

    // Simulate rollback to ckpt_0 (bumping build_generation); next seq must still be 2!
    try updateNodeActiveCheckpoint(&db, "n_ws", "ckpt_0", true, 5);
    var ws = (try getNodeById(gpa, &db, "n_ws")).?;
    defer ws.deinit(gpa);
    try std.testing.expectEqualStrings("ckpt_0", ws.active_checkpoint_id.?);
    try std.testing.expectEqual(@as(i64, 1), ws.build_generation);
    try std.testing.expectEqual(@as(i64, 2), try nextCheckpointSeq(&db, "n_ws"));

    var c1 = (try getCheckpointBySeq(gpa, &db, "n_ws", 1)).?;
    defer c1.deinit(gpa);
    try std.testing.expectEqualStrings("ckpt_1", c1.checkpoint_id);
    try std.testing.expectEqual(@as(i64, 3), c1.files_changed);

    var latest = (try getLatestCheckpoint(gpa, &db, "n_ws")).?;
    defer latest.deinit(gpa);
    try std.testing.expectEqualStrings("ckpt_1", latest.checkpoint_id);

    const all_ckpts = try listCheckpoints(gpa, &db, "n_ws");
    defer freeRecords(CheckpointRecord, gpa, all_ckpts);
    try std.testing.expectEqual(@as(usize, 2), all_ckpts.len);

    // Layer B1: policy entries with orthogonal placement + seed_mode + upsert
    try putPolicyEntries(&db, "n_ws", &.{
        .{
            .rel_path = "target",
            .entry_kind = .dir,
            .policy = .ephemeral,
            .placement = .external_dir,
            .seed_mode = .cow_from_warm_base,
            .source_rule = "adapter:rust",
            .bytes_hint = 1024,
        },
        .{
            .rel_path = ".git",
            .entry_kind = .dir,
            .policy = .excluded_git,
            .source_rule = "builtin:git",
        },
    });
    try putPolicyEntries(&db, "n_ws", &.{
        .{
            .rel_path = "target",
            .entry_kind = .dir,
            .policy = .ephemeral,
            .placement = .in_work_tree,
            .seed_mode = .cow_from_warm_base,
            .source_rule = "adapter:rust:v2",
            .bytes_hint = 2048,
        },
    });
    const policies = try listPolicyEntries(gpa, &db, "n_ws");
    defer freeRecords(PolicyEntryRecord, gpa, policies);
    try std.testing.expectEqual(@as(usize, 2), policies.len);
    try std.testing.expectEqualStrings("target", policies[1].rel_path);
    try std.testing.expectEqual(core.Placement.in_work_tree, policies[1].placement);
    try std.testing.expectEqual(core.SeedMode.cow_from_warm_base, policies[1].seed_mode);
    try std.testing.expectEqual(@as(i64, 2048), policies[1].bytes_hint);

    // Layer B2: seed entries including dir with nullable size_bytes and sha256
    try putSeedEntries(&db, "n_ws", &.{
        .{
            .rel_path = "config/local",
            .origin = .host_ignored,
            .entry_kind = .dir,
            .size_bytes = null,
            .mtime_ns = 1000,
            .mode = 0o755,
            .sha256 = null,
        },
        .{
            .rel_path = ".env.local",
            .origin = .parent_inherited,
            .entry_kind = .file,
            .size_bytes = 42,
            .mtime_ns = 2000,
            .mode = 0o600,
            .sha256 = "deadbeef",
        },
    });
    const seeds = try listSeedEntries(gpa, &db, "n_ws");
    defer freeRecords(SeedEntryRecord, gpa, seeds);
    try std.testing.expectEqual(@as(usize, 2), seeds.len);
    try std.testing.expectEqualStrings(".env.local", seeds[0].rel_path);
    try std.testing.expectEqual(@as(?i64, 42), seeds[0].size_bytes);
    try std.testing.expectEqualStrings("deadbeef", seeds[0].sha256.?);
    try std.testing.expectEqual(core.SeedEntryKind.dir, seeds[1].entry_kind);
    try std.testing.expectEqual(@as(?i64, null), seeds[1].size_bytes);
    try std.testing.expect(seeds[1].sha256 == null);
}

test "GC eligibility enforces all 3 checkpoint refs and tombstone guards" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupTestRepoAndRoot(&db);

    // Pruned node P with ckpt_base (active) <- ckpt_mid (child origin_checkpoint_id) <- ckpt_leaf (free)
    try insertNode(&db, .{
        .node_id = "n_p",
        .repo_id = &repo_id,
        .name = "P",
        .node_kind = .workspace,
        .parent_node_id = "n_root",
        .depth = 1,
        .state = .pruned,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/P/work",
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .pruned_at_ms = 2,
    });
    try insertCheckpoint(&db, .{
        .checkpoint_id = "ckpt_base",
        .node_id = "n_p",
        .seq = 0,
        .kind = .base,
        .git_commit_sha = "sha0",
        .git_ref = "refs/metafs/nodes/n_p/base",
        .created_at_ms = 1,
    });
    try insertCheckpoint(&db, .{
        .checkpoint_id = "ckpt_mid",
        .node_id = "n_p",
        .seq = 1,
        .kind = .checkpoint,
        .git_commit_sha = "sha1",
        .git_ref = "refs/metafs/nodes/n_p/ckpt-1",
        .parent_checkpoint_id = "ckpt_base",
        .created_at_ms = 2,
    });
    try insertCheckpoint(&db, .{
        .checkpoint_id = "ckpt_leaf",
        .node_id = "n_p",
        .seq = 2,
        .kind = .checkpoint,
        .git_commit_sha = "sha2",
        .git_ref = "refs/metafs/nodes/n_p/ckpt-2",
        .parent_checkpoint_id = "ckpt_mid",
        .created_at_ms = 3,
    });

    // Separate live node holding active_checkpoint_id = ckpt_base and origin_checkpoint_id = ckpt_mid.
    try insertNode(&db, .{
        .node_id = "n_child",
        .repo_id = &repo_id,
        .name = "child",
        .node_kind = .workspace,
        .parent_node_id = "n_p",
        .origin_checkpoint_id = "ckpt_mid",
        .depth = 2,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/child/work",
        .active_checkpoint_id = "ckpt_base",
        .created_at_ms = 4,
        .updated_at_ms = 4,
    });

    try db.beginImmediate();
    errdefer db.rollback();

    // Only ckpt_leaf is eligible; ckpt_mid is blocked by origin_checkpoint_id AND parent_checkpoint_id;
    // ckpt_base is blocked by parent_checkpoint_id AND active_checkpoint_id.
    const cands1 = try findGcEligibleCheckpoints(gpa, &db, &repo_id);
    defer freeRecords(GcCheckpointCandidate, gpa, cands1);
    try std.testing.expectEqual(@as(usize, 1), cands1.len);
    try std.testing.expectEqualStrings("ckpt_leaf", cands1[0].checkpoint_id);

    try std.testing.expectError(error.StateConflict, deleteCheckpointRow(&db, "ckpt_mid"));
    try std.testing.expectError(error.StateConflict, deleteCheckpointRow(&db, "ckpt_base"));
    try std.testing.expectError(error.StateConflict, deleteTombstoneNodeRow(&db, "n_p"));

    // Delete leaf -> ckpt_mid is still blocked by origin_checkpoint_id.
    try deleteCheckpointRow(&db, "ckpt_leaf");
    const cands2 = try findGcEligibleCheckpoints(gpa, &db, &repo_id);
    defer freeRecords(GcCheckpointCandidate, gpa, cands2);
    try std.testing.expectEqual(@as(usize, 0), cands2.len);

    // Prune and remove child (clearing origin_checkpoint_id and active_checkpoint_id refs).
    try transitionNodeState(&db, "n_child", .ready, .pruning, null, 5);
    try transitionNodeState(&db, "n_child", .pruning, .pruned, 6, 6);
    try deleteTombstoneNodeRow(&db, "n_child");

    // Now ckpt_mid becomes eligible, while ckpt_base is blocked by parent_checkpoint_id.
    const cands3 = try findGcEligibleCheckpoints(gpa, &db, &repo_id);
    defer freeRecords(GcCheckpointCandidate, gpa, cands3);
    try std.testing.expectEqual(@as(usize, 1), cands3.len);
    try std.testing.expectEqualStrings("ckpt_mid", cands3[0].checkpoint_id);

    try deleteCheckpointRow(&db, "ckpt_mid");
    // Now ckpt_base becomes eligible; deleting it leaves P with 0 checkpoints.
    const cands4 = try findGcEligibleCheckpoints(gpa, &db, &repo_id);
    defer freeRecords(GcCheckpointCandidate, gpa, cands4);
    try std.testing.expectEqual(@as(usize, 1), cands4.len);
    try std.testing.expectEqualStrings("ckpt_base", cands4[0].checkpoint_id);
    try deleteCheckpointRow(&db, "ckpt_base");

    // Pending op_journal blocks tombstone purge.
    try beginOp(&db, "op_gc", &repo_id, "n_p", .gc, "delete_ref_pending", "{}", 42, 7);
    const t1 = try findPurgeableTombstones(gpa, &db, &repo_id);
    defer freeRecords(PurgeableTombstone, gpa, t1);
    try std.testing.expectEqual(@as(usize, 0), t1.len);
    try std.testing.expectError(error.StateConflict, deleteTombstoneNodeRow(&db, "n_p"));

    // Finish op -> tombstone becomes purgeable.
    try finishOp(&db, "op_gc", .committed, null, 8);
    const t2 = try findPurgeableTombstones(gpa, &db, &repo_id);
    defer freeRecords(PurgeableTombstone, gpa, t2);
    try std.testing.expectEqual(@as(usize, 1), t2.len);
    try std.testing.expectEqualStrings("n_p", t2[0].node_id);

    try deleteTombstoneNodeRow(&db, "n_p");
    try db.commit();

    try std.testing.expect((try getNodeById(gpa, &db, "n_p")) == null);
}

test "NodeLock contention, op_journal uniqueness, and hasActiveBuildLeases" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var locks_buf: [128]u8 = undefined;
    const locks_path = try std.fmt.bufPrint(&locks_buf, ".zig-cache/tmp/{s}/locks", .{&tmp.sub_path});

    var l1 = try NodeLock.acquire(io, locks_path, "n_lock");
    defer l1.release();

    // Contending non-blocking acquisition on the same node_id must return null.
    try std.testing.expect((try NodeLock.tryAcquire(io, locks_path, "n_lock")) == null);

    // Distinct node_id must succeed immediately.
    var other = (try NodeLock.tryAcquire(io, locks_path, "n_other")).?;
    other.release();

    // After release, acquiring n_lock succeeds.
    l1.release();
    var l2 = (try NodeLock.tryAcquire(io, locks_path, "n_lock")).?;
    l2.release();

    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupTestRepoAndRoot(&db);

    try beginOp(&db, "op_1", &repo_id, "n_root", .checkpoint, "init", "{\"k\":1}", 100, 1);
    try std.testing.expectError(
        error.PendingOpExists,
        beginOp(&db, "op_2", &repo_id, "n_root", .rm, "init", "{}", 101, 2),
    );
    try updateOpStep(&db, "op_1", "write_tree", "{\"k\":2}", 3);

    const pending = try listPendingOps(gpa, &db, &repo_id);
    defer freeRecords(OpJournalRecord, gpa, pending);
    try std.testing.expectEqual(@as(usize, 1), pending.len);
    try std.testing.expectEqualStrings("write_tree", pending[0].step);
    try std.testing.expectEqualStrings("{\"k\":2}", pending[0].payload_json);

    try finishOp(&db, "op_1", .committed, null, 4);
    const pending_after = try listPendingOps(gpa, &db, null);
    defer freeRecords(OpJournalRecord, gpa, pending_after);
    try std.testing.expectEqual(@as(usize, 0), pending_after.len);

    // Second pending op on n_root is allowed once op_1 committed.
    try beginOp(&db, "op_3", &repo_id, "n_root", .rm, "check", "{}", 102, 5);
    try finishOp(&db, "op_3", .needs_doctor, "simulated crash", 6);
    const recoverable = try listRecoverableOps(gpa, &db, &repo_id);
    defer freeRecords(OpJournalRecord, gpa, recoverable);
    try std.testing.expectEqual(@as(usize, 1), recoverable.len);
    try std.testing.expectEqual(OpStatus.needs_doctor, recoverable[0].status);

    // hasActiveBuildLeases blocks rm while lease exists.
    try std.testing.expect(!try hasActiveBuildLeases(&db, "n_root"));
    var lease_stmt = try db.prepare(
        \\INSERT INTO build_slot_leases (
        \\    holder_pid, pid_start_time_ms, node_id, adapter, jobs_granted,
        \\    mem_budget_mb, acquired_at_ms, heartbeat_at_ms, command
        \\) VALUES (999, 1000, ?, 'zig', 2, 1800, 10, 10, 'zig build');
    );
    defer lease_stmt.deinit();
    try lease_stmt.bindText(1, "n_root");
    try lease_stmt.execDone();
    try std.testing.expect(try hasActiveBuildLeases(&db, "n_root"));

    var del_stmt = try db.prepare("DELETE FROM build_slot_leases WHERE node_id = ?;");
    defer del_stmt.deinit();
    try del_stmt.bindText(1, "n_root");
    try del_stmt.execDone();
    try std.testing.expect(!try hasActiveBuildLeases(&db, "n_root"));
}

test "10-thread concurrent WAL stress test creates nodes and checkpoints with 0 errors" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [128]u8 = undefined;
    const db_path = try std.fmt.bufPrintZ(&path_buf, ".zig-cache/tmp/{s}/wal_stress.db", .{&tmp.sub_path});

    var main_db = try Db.openFile(db_path);
    defer main_db.close();
    const repo_id = try setupTestRepoAndRoot(&main_db);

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
            var cid_buf: [64]u8 = undefined;
            var ref_buf: [128]u8 = undefined;
            var sha_buf: [64]u8 = undefined;

            var i: usize = 0;
            while (i < ops_per_thread) : (i += 1) {
                const nid = std.fmt.bufPrint(&nid_buf, "n_t{d}_{d}", .{ ctx.tid, i }) catch return error.InvalidInput;
                const name = std.fmt.bufPrint(&name_buf, "ws-t{d}-{d}", .{ ctx.tid, i }) catch return error.InvalidInput;
                const work_path = std.fmt.bufPrint(&work_buf, "/ws/t{d}/{d}/work", .{ ctx.tid, i }) catch return error.InvalidInput;
                const cid = std.fmt.bufPrint(&cid_buf, "ckpt_t{d}_{d}", .{ ctx.tid, i }) catch return error.InvalidInput;
                const git_ref = std.fmt.bufPrint(&ref_buf, "refs/metafs/nodes/{s}/base", .{nid}) catch return error.InvalidInput;
                const sha = std.fmt.bufPrint(&sha_buf, "{x:0>40}", .{ctx.tid * 1000 + i}) catch return error.InvalidInput;
                const ts: i64 = @intCast(1000 + ctx.tid * 100 + i);

                try db.beginImmediate();
                errdefer db.rollback();

                try insertNode(&db, .{
                    .node_id = nid,
                    .repo_id = &ctx.repo_id,
                    .name = name,
                    .node_kind = .workspace,
                    .parent_node_id = "n_root",
                    .depth = 1,
                    .state = .creating,
                    .backend_used = .apfs_clonefile,
                    .work_path = work_path,
                    .created_at_ms = ts,
                    .updated_at_ms = ts,
                });
                try insertCheckpoint(&db, .{
                    .checkpoint_id = cid,
                    .node_id = nid,
                    .seq = 0,
                    .kind = .base,
                    .git_commit_sha = sha,
                    .git_ref = git_ref,
                    .created_at_ms = ts,
                });
                try updateNodeReady(&db, nid, sha, sha, sha, .clean, cid, ts + 1);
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

    const expected_nodes: usize = 1 + num_threads * ops_per_thread;
    const expected_ckpts: i64 = num_threads * ops_per_thread;
    const nodes = try listNodes(gpa, &main_db, &repo_id, true);
    defer freeRecords(CloneNodeRecord, gpa, nodes);
    try std.testing.expectEqual(expected_nodes, nodes.len);
    try std.testing.expectEqual(expected_ckpts, try main_db.queryInt("SELECT COUNT(*) FROM checkpoints;"));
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
    const repo_id = try setupTestRepoAndRoot(&db);

    try insertNode(&db, .{
        .node_id = "n_dead",
        .repo_id = &repo_id,
        .name = "ws-dead",
        .node_kind = .workspace,
        .parent_node_id = "n_root",
        .depth = 1,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/dead/work",
        .created_at_ms = 1,
        .updated_at_ms = 1,
    });
    try insertNode(&db, .{
        .node_id = "n_live",
        .repo_id = &repo_id,
        .name = "ws-live",
        .node_kind = .workspace,
        .parent_node_id = "n_root",
        .depth = 1,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/live/work",
        .created_at_ms = 1,
        .updated_at_ms = 1,
    });

    // No pending op yet.
    try std.testing.expect((try getPendingOpForNode(gpa, &db, "n_dead")) == null);
    try std.testing.expect((try reclaimDeadPendingOp(gpa, &db, "n_dead", 10)) == null);

    // Dead PID pending op blocks beginOp until reclaimed to needs_doctor.
    try beginOp(&db, "op_dead", &repo_id, "n_dead", .checkpoint, "write_ref", "{\"seq\":1}", dead_pid, 10);
    try std.testing.expectError(
        error.PendingOpExists,
        beginOp(&db, "op_dead_2", &repo_id, "n_dead", .checkpoint, "init", "{}", my_pid, 11),
    );

    var found_dead = (try getPendingOpForNode(gpa, &db, "n_dead")).?;
    defer found_dead.deinit(gpa);
    try std.testing.expectEqualStrings("op_dead", found_dead.op_id);
    try std.testing.expectEqual(OpStatus.pending, found_dead.status);

    var reclaimed = (try reclaimDeadPendingOp(gpa, &db, "n_dead", 12)).?;
    defer reclaimed.deinit(gpa);
    try std.testing.expectEqualStrings("op_dead", reclaimed.op_id);
    try std.testing.expectEqual(OpStatus.needs_doctor, reclaimed.status);
    try std.testing.expectEqualStrings(dead_holder_error_message, reclaimed.error_message.?);
    try std.testing.expectEqual(@as(i64, 12), reclaimed.updated_at_ms);

    // Subsequent reclaim sees no pending op; new beginOp for n_dead is now unblocked.
    try std.testing.expect((try getPendingOpForNode(gpa, &db, "n_dead")) == null);
    try std.testing.expect((try reclaimDeadPendingOp(gpa, &db, "n_dead", 13)) == null);
    try beginOp(&db, "op_dead_2", &repo_id, "n_dead", .checkpoint, "init", "{}", my_pid, 14);

    // markOpStatus transitions op_dead to committed and rejects duplicate pending / missing IDs.
    try markOpStatus(&db, "op_dead", .committed, null, 15);
    try std.testing.expectError(error.PendingOpExists, markOpStatus(&db, "op_dead", .pending, null, 16));
    try std.testing.expectError(error.NotFound, markOpStatus(&db, "op_missing", .aborted, "nope", 16));
    try markOpStatus(&db, "op_dead_2", .aborted, "rolled back", 17);
    try std.testing.expect((try getPendingOpForNode(gpa, &db, "n_dead")) == null);

    // Live PID pending op must NOT be stolen by reclaimDeadPendingOp.
    try beginOp(&db, "op_live", &repo_id, "n_live", .rollback, "restore", "{}", my_pid, 20);
    try std.testing.expect((try reclaimDeadPendingOp(gpa, &db, "n_live", 21)) == null);
    var still_live = (try getPendingOpForNode(gpa, &db, "n_live")).?;
    defer still_live.deinit(gpa);
    try std.testing.expectEqualStrings("op_live", still_live.op_id);
    try std.testing.expectEqual(OpStatus.pending, still_live.status);
    try std.testing.expectError(
        error.PendingOpExists,
        beginOp(&db, "op_live_2", &repo_id, "n_live", .rm, "init", "{}", my_pid, 22),
    );
}

test "listStuckNodes and 2-step creating -> corrupted -> pruning -> pruned recovery tx" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupTestRepoAndRoot(&db);

    const other_repo = computeRepoId("/abs/other/repo");
    try insertRepo(&db, .{
        .repo_id = &other_repo,
        .host_root_path = "/abs/other/repo",
        .git_dir_path = "/abs/other/repo/.git",
        .ws_root_path = "/home/u/.metafs/other",
        .fs_type = .apfs,
        .cow_capability = .apfs_clonefile,
        .created_at_ms = 1,
        .updated_at_ms = 1,
    });

    try insertNode(&db, .{
        .node_id = "n_creating",
        .repo_id = &repo_id,
        .name = "ws-creating",
        .node_kind = .workspace,
        .parent_node_id = "n_root",
        .depth = 1,
        .state = .creating,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/creating/work",
        .created_at_ms = 1,
        .updated_at_ms = 10,
    });
    try insertNode(&db, .{
        .node_id = "n_pruning",
        .repo_id = &repo_id,
        .name = "ws-pruning",
        .node_kind = .workspace,
        .parent_node_id = "n_root",
        .depth = 1,
        .state = .pruning,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/pruning/work",
        .created_at_ms = 1,
        .updated_at_ms = 20,
    });
    try insertNode(&db, .{
        .node_id = "n_corrupted",
        .repo_id = &repo_id,
        .name = "ws-corrupted",
        .node_kind = .workspace,
        .parent_node_id = "n_root",
        .depth = 1,
        .state = .corrupted,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/corrupted/work",
        .created_at_ms = 1,
        .updated_at_ms = 5,
    });
    try insertNode(&db, .{
        .node_id = "n_pruned",
        .repo_id = &repo_id,
        .name = "ws-pruned",
        .node_kind = .workspace,
        .parent_node_id = "n_root",
        .depth = 1,
        .state = .pruned,
        .backend_used = .apfs_clonefile,
        .work_path = "/ws/pruned/work",
        .created_at_ms = 1,
        .updated_at_ms = 6,
        .pruned_at_ms = 6,
    });
    try insertNode(&db, .{
        .node_id = "n_other_repo",
        .repo_id = &other_repo,
        .name = "host_root",
        .node_kind = .host_root,
        .depth = 0,
        .state = .creating,
        .backend_used = .host_direct,
        .work_path = "/abs/other/repo",
        .created_at_ms = 1,
        .updated_at_ms = 7,
    });

    const stuck = try listStuckNodes(gpa, &db, &repo_id);
    defer freeRecords(CloneNodeRecord, gpa, stuck);
    try std.testing.expectEqual(@as(usize, 2), stuck.len);
    try std.testing.expectEqualStrings("n_creating", stuck[0].node_id);
    try std.testing.expectEqual(core.NodeState.creating, stuck[0].state);
    try std.testing.expectEqualStrings("n_pruning", stuck[1].node_id);
    try std.testing.expectEqual(core.NodeState.pruning, stuck[1].state);

    // rm --force recovery on stuck 'creating' node: 2-step transition inside one tx.
    try db.beginImmediate();
    errdefer db.rollback();
    try transitionNodeState(&db, "n_creating", .creating, .corrupted, null, 30);
    try transitionNodeState(&db, "n_creating", .corrupted, .pruning, null, 30);
    try db.commit();

    try transitionNodeState(&db, "n_creating", .pruning, .pruned, 31, 31);

    const stuck_after = try listStuckNodes(gpa, &db, &repo_id);
    defer freeRecords(CloneNodeRecord, gpa, stuck_after);
    try std.testing.expectEqual(@as(usize, 1), stuck_after.len);
    try std.testing.expectEqualStrings("n_pruning", stuck_after[0].node_id);
}

test "initSchemaV1 migrates pre-W3D tables idempotently and updateNodeMetadata updates rows" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();

    // Simulate a pre-W3D v1 DB lacking default_excludes, holder_pgid, pgid_start_time_ms, and lease_mode.
    try db.exec(
        \\CREATE TABLE repos (
        \\    repo_id          TEXT PRIMARY KEY,
        \\    host_root_path   TEXT NOT NULL UNIQUE,
        \\    git_dir_path     TEXT NOT NULL,
        \\    ws_root_path     TEXT NOT NULL,
        \\    fs_type          TEXT NOT NULL,
        \\    cow_capability   TEXT NOT NULL,
        \\    default_adapters TEXT NOT NULL DEFAULT '[]',
        \\    created_at_ms    INTEGER NOT NULL,
        \\    updated_at_ms    INTEGER NOT NULL
        \\);
        \\INSERT INTO repos VALUES ('r_old', '/old', '/old/.git', '/ws', 'apfs', 'clonefile', '["zig"]', 1, 1);
        \\CREATE TABLE build_slot_leases (
        \\    slot_id           INTEGER PRIMARY KEY AUTOINCREMENT,
        \\    holder_pid        INTEGER NOT NULL,
        \\    pid_start_time_ms INTEGER NOT NULL,
        \\    node_id           TEXT,
        \\    adapter           TEXT NOT NULL,
        \\    jobs_granted      INTEGER NOT NULL CHECK (jobs_granted > 0),
        \\    mem_budget_mb     INTEGER NOT NULL CHECK (mem_budget_mb >= 0),
        \\    acquired_at_ms    INTEGER NOT NULL,
        \\    heartbeat_at_ms   INTEGER NOT NULL,
        \\    command           TEXT NOT NULL DEFAULT ''
        \\);
        \\INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, node_id, adapter, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, command)
        \\VALUES (1234, 5678, NULL, 'zig', 2, 1800, 10, 10, 'legacy');
    );

    // Run twice to assert idempotency.
    try db.initSchemaV1();
    try db.initSchemaV1();

    var old_repo = (try getRepoById(gpa, &db, "r_old")).?;
    defer old_repo.deinit(gpa);
    try std.testing.expectEqualStrings("[\"zig\"]", old_repo.default_adapters_json);
    try std.testing.expectEqualStrings("[]", old_repo.default_excludes_json);

    // Round-trip non-default default_excludes_json.
    try insertRepo(&db, .{
        .repo_id = "r_new",
        .host_root_path = "/new",
        .git_dir_path = "/new/.git",
        .ws_root_path = "/ws",
        .fs_type = .apfs,
        .cow_capability = .apfs_clonefile,
        .default_adapters_json = "[\"zig\"]",
        .default_excludes_json = "[\"dist\",\"*.log\"]",
        .created_at_ms = 2,
        .updated_at_ms = 2,
    });
    var new_repo = (try getRepoByRoot(gpa, &db, "/new")).?;
    defer new_repo.deinit(gpa);
    try std.testing.expectEqualStrings("[\"dist\",\"*.log\"]", new_repo.default_excludes_json);

    // Migrated lease row reads cleanly with default pgid/lease_mode values.
    const leases = try listActiveBuildSlots(gpa, &db);
    defer freeRecords(BuildSlotLeaseRecord, gpa, leases);
    try std.testing.expectEqual(@as(usize, 1), leases.len);
    try std.testing.expectEqual(@as(i64, 0), leases[0].holder_pgid);
    try std.testing.expectEqual(@as(i64, 0), leases[0].pgid_start_time_ms);
    try std.testing.expectEqual(LeaseMode.pooled, leases[0].lease_mode);

    // Migrated CHECK constraint rejects invalid lease_mode values.
    try std.testing.expectError(error.ExecFailed, db.exec(
        "INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, adapter, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode) " ++
            "VALUES (1, 1, 'zig', 1, 900, 1, 1, 'invalid');",
    ));

    // updateNodeMetadata updates JSON and returns NotFound on missing node_id.
    try insertNode(&db, .{
        .node_id = "n_meta",
        .repo_id = "r_new",
        .name = "host_root",
        .node_kind = .host_root,
        .depth = 0,
        .state = .ready,
        .backend_used = .host_direct,
        .work_path = "/new",
        .created_at_ms = 2,
        .updated_at_ms = 2,
    });
    try updateNodeMetadata(&db, "n_meta", "{\"owner\":\"w3d\"}", 99);
    var meta_node = (try getNodeById(gpa, &db, "n_meta")).?;
    defer meta_node.deinit(gpa);
    try std.testing.expectEqualStrings("{\"owner\":\"w3d\"}", meta_node.metadata_json);
    try std.testing.expectEqual(@as(i64, 99), meta_node.updated_at_ms);

    try std.testing.expectError(error.NotFound, updateNodeMetadata(&db, "n_missing", "{}", 100));
}
