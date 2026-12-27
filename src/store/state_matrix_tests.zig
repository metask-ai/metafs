//! Exhaustive schema v4 state-machine, deletion, hygiene, v3 -> v4 migration,
//! quiescent guard, backup, and liveness truth-table tests.
//! Zero leaks enforced under `std.testing.allocator`.

const std = @import("std");
const core = @import("core");
const store = @import("root.zig");

const Db = store.Db;
const Error = store.Error;

const sha_a = "1111111111111111111111111111111111111111";
const sha_b = "2222222222222222222222222222222222222222";
const sha_c = "3333333333333333333333333333333333333333";

fn setupMatrixRepo(db: *Db) Error![16]u8 {
    try db.initSchemaV2();
    const repo_id = store.computeRepoId("/matrix/repo");
    try store.insertRepo(db, .{
        .repo_id = &repo_id,
        .host_root_path = "/matrix/repo",
        .git_dir_path = "/matrix/repo/.git",
        .ws_root_path = "/matrix/ws",
        .fs_type = .apfs,
        .cow_capability = .apfs_clonefile,
        .created_at_ms = 1,
        .updated_at_ms = 1,
    });
    return repo_id;
}

fn insertWsInState(
    db: *Db,
    repo_id: []const u8,
    node_id: []const u8,
    name: []const u8,
    state: core.NodeState,
    slot: ?i64,
) Error!void {
    try store.insertWorkspace(db, .{
        .node_id = node_id,
        .repo_id = repo_id,
        .name = name,
        .state = state,
        .backend_used = .apfs_clonefile,
        .work_path = "/matrix/ws/work",
        .index_path = "/matrix/ws/index",
        .base_commit_sha = if (state == .creating) "" else sha_a,
        .cursor_commit_sha = if (state == .creating) "" else sha_a,
        .origin_kind = .host,
        .origin_source_name = "host",
        .slot = slot,
        .created_at_ms = 10,
        .updated_at_ms = 10,
    });
}

fn seedSampleV3Db(db: *Db) Error!void {
    try db.exec(
        \\CREATE TABLE repos (
        \\    repo_id          TEXT PRIMARY KEY,
        \\    host_root_path   TEXT NOT NULL UNIQUE,
        \\    git_dir_path     TEXT NOT NULL,
        \\    ws_root_path     TEXT NOT NULL,
        \\    fs_type          TEXT NOT NULL,
        \\    cow_capability   TEXT NOT NULL,
        \\    default_adapters TEXT NOT NULL DEFAULT '[]',
        \\    default_excludes TEXT NOT NULL DEFAULT '[]',
        \\    created_at_ms    INTEGER NOT NULL,
        \\    updated_at_ms    INTEGER NOT NULL
        \\);
        \\CREATE TABLE clone_nodes (
        \\    node_id              TEXT PRIMARY KEY,
        \\    repo_id              TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
        \\    name                 TEXT NOT NULL,
        \\    node_kind            TEXT NOT NULL,
        \\    parent_node_id       TEXT REFERENCES clone_nodes(node_id) ON DELETE RESTRICT,
        \\    origin_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE RESTRICT,
        \\    depth                INTEGER NOT NULL,
        \\    state                TEXT NOT NULL,
        \\    backend_used         TEXT NOT NULL,
        \\    work_path            TEXT NOT NULL,
        \\    ephemeral_root_path  TEXT,
        \\    index_path           TEXT,
        \\    base_commit_sha      TEXT,
        \\    host_head_sha        TEXT,
        \\    public_base_sha      TEXT,
        \\    host_dirty_state     TEXT NOT NULL DEFAULT 'clean',
        \\    active_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE SET NULL,
        \\    last_export_ref      TEXT,
        \\    last_export_sha      TEXT,
        \\    last_export_tree_sha TEXT,
        \\    build_generation     INTEGER NOT NULL DEFAULT 0,
        \\    created_at_ms        INTEGER NOT NULL,
        \\    updated_at_ms        INTEGER NOT NULL,
        \\    pruned_at_ms         INTEGER,
        \\    metadata_json        TEXT NOT NULL DEFAULT '{}',
        \\    slot                 INTEGER
        \\);
        \\CREATE TABLE checkpoints (
        \\    checkpoint_id        TEXT PRIMARY KEY,
        \\    node_id              TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE RESTRICT,
        \\    seq                  INTEGER NOT NULL CHECK (seq >= 0),
        \\    kind                 TEXT NOT NULL CHECK (kind IN ('base', 'checkpoint', 'export')),
        \\    git_commit_sha       TEXT NOT NULL,
        \\    git_ref              TEXT NOT NULL,
        \\    parent_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE RESTRICT,
        \\    message              TEXT NOT NULL DEFAULT '',
        \\    files_changed        INTEGER NOT NULL DEFAULT 0 CHECK (files_changed >= 0),
        \\    pinned_for_fork      INTEGER NOT NULL DEFAULT 0 CHECK (pinned_for_fork >= 0),
        \\    created_at_ms        INTEGER NOT NULL,
        \\    UNIQUE (node_id, seq)
        \\);
        \\CREATE TABLE node_git_refs (
        \\    ref_name          TEXT PRIMARY KEY,
        \\    node_id           TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE RESTRICT,
        \\    ref_kind          TEXT NOT NULL CHECK (ref_kind IN ('base', 'head', 'pin', 'legacy_ckpt')),
        \\    tip_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE RESTRICT,
        \\    tip_commit_sha    TEXT NOT NULL,
        \\    created_at_ms     INTEGER NOT NULL,
        \\    updated_at_ms     INTEGER NOT NULL
        \\);
        \\CREATE TABLE node_policy_map (
        \\    node_id     TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE CASCADE,
        \\    rel_path    TEXT NOT NULL,
        \\    entry_kind  TEXT NOT NULL,
        \\    policy      TEXT NOT NULL,
        \\    placement   TEXT NOT NULL DEFAULT 'in_work_tree',
        \\    seed_mode   TEXT NOT NULL DEFAULT 'empty',
        \\    source_rule TEXT NOT NULL,
        \\    bytes_hint  INTEGER NOT NULL DEFAULT 0,
        \\    PRIMARY KEY (node_id, rel_path)
        \\);
        \\CREATE TABLE node_seed_entries (
        \\    node_id    TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE CASCADE,
        \\    rel_path   TEXT NOT NULL,
        \\    origin     TEXT NOT NULL,
        \\    entry_kind TEXT NOT NULL,
        \\    size_bytes INTEGER,
        \\    mtime_ns   INTEGER NOT NULL,
        \\    mode       INTEGER NOT NULL,
        \\    sha256     TEXT,
        \\    PRIMARY KEY (node_id, rel_path)
        \\);
        \\CREATE TABLE build_slot_leases (
        \\    slot_id            INTEGER PRIMARY KEY AUTOINCREMENT,
        \\    holder_pid         INTEGER NOT NULL,
        \\    pid_start_time_ms  INTEGER NOT NULL,
        \\    holder_pgid        INTEGER NOT NULL DEFAULT 0,
        \\    pgid_start_time_ms INTEGER NOT NULL DEFAULT 0,
        \\    node_id            TEXT REFERENCES clone_nodes(node_id) ON DELETE SET NULL,
        \\    adapter            TEXT NOT NULL,
        \\    jobs_granted       INTEGER NOT NULL CHECK (jobs_granted > 0),
        \\    mem_budget_mb      INTEGER NOT NULL CHECK (mem_budget_mb >= 0),
        \\    acquired_at_ms     INTEGER NOT NULL,
        \\    heartbeat_at_ms    INTEGER NOT NULL,
        \\    command            TEXT NOT NULL DEFAULT '',
        \\    lease_mode         TEXT NOT NULL DEFAULT 'pooled'
        \\);
        \\CREATE TABLE op_journal (
        \\    op_id             TEXT PRIMARY KEY,
        \\    repo_id           TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
        \\    node_id           TEXT REFERENCES clone_nodes(node_id) ON DELETE SET NULL,
        \\    op_type           TEXT NOT NULL,
        \\    step              TEXT NOT NULL,
        \\    status            TEXT NOT NULL,
        \\    payload_json      TEXT NOT NULL DEFAULT '{}',
        \\    pid               INTEGER NOT NULL,
        \\    pid_start_time_ms INTEGER NOT NULL DEFAULT 0,
        \\    started_at_ms     INTEGER NOT NULL,
        \\    updated_at_ms     INTEGER NOT NULL,
        \\    error_message     TEXT
        \\);
        \\
        \\INSERT INTO repos VALUES ('r_v3', '/v3', '/v3/.git', '/v3-ws', 'apfs', 'clonefile', '["zig"]', '[]', 1, 1);
        \\-- Fake host_root row (must be stripped).
        \\INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, depth, state, backend_used, work_path, created_at_ms, updated_at_ms)
        \\VALUES ('n_host', 'r_v3', 'host_root', 'host_root', 0, 'ready', 'host_direct', '/v3', 1, 1);
        \\-- Pruned parent with base + checkpoint seq 2 referenced by live child n_child!
        \\INSERT INTO clone_nodes (
        \\    node_id, repo_id, name, node_kind, parent_node_id, depth, state, backend_used,
        \\    work_path, index_path, base_commit_sha, host_head_sha, public_base_sha,
        \\    last_export_ref, last_export_sha, created_at_ms, updated_at_ms, pruned_at_ms, metadata_json, slot
        \\) VALUES (
        \\    'n_pruned', 'r_v3', 'old-ws', 'workspace', 'n_host', 1, 'pruned', 'clonefile',
        \\    '/v3-ws/n_pruned/work', '/v3-ws/n_pruned/index', '1111111111111111111111111111111111111111',
        \\    '1111111111111111111111111111111111111111', '1111111111111111111111111111111111111111',
        \\    'refs/heads/metafs/old-ws', '2222222222222222222222222222222222222222',
        \\    10, 50, 50, '{"born_dirty":true}', 0
        \\);
        \\-- Pruned node with NULL base_commit_sha (creating -> corrupted -> pruned).
        \\INSERT INTO clone_nodes (
        \\    node_id, repo_id, name, node_kind, parent_node_id, depth, state, backend_used,
        \\    work_path, index_path, base_commit_sha, created_at_ms, updated_at_ms, pruned_at_ms
        \\) VALUES (
        \\    'n_pruned_null', 'r_v3', 'aborted-ws', 'workspace', 'n_host', 1, 'pruned', 'clonefile',
        \\    '/v3-ws/n_pn/work', NULL, NULL, 12, 15, 15
        \\);
        \\-- Live child forked from n_pruned ckpt seq=2, carrying public_base_sha and pin-1 ref!
        \\INSERT INTO clone_nodes (
        \\    node_id, repo_id, name, node_kind, parent_node_id, origin_checkpoint_id, depth, state, backend_used,
        \\    work_path, index_path, base_commit_sha, public_base_sha, active_checkpoint_id,
        \\    created_at_ms, updated_at_ms, metadata_json, slot
        \\) VALUES (
        \\    'n_child', 'r_v3', 'child-ws', 'workspace', 'n_pruned', NULL, 2, 'ready', 'clonefile',
        \\    '/v3-ws/n_child/work', '/v3-ws/n_child/index', '2222222222222222222222222222222222222222',
        \\    '1111111111111111111111111111111111111111', NULL,
        \\    20, 60, '{}', 1
        \\);
        \\-- Live corrupted node with NULL base_commit_sha and NULL index_path.
        \\INSERT INTO clone_nodes (
        \\    node_id, repo_id, name, node_kind, parent_node_id, depth, state, backend_used,
        \\    work_path, index_path, base_commit_sha, created_at_ms, updated_at_ms
        \\) VALUES (
        \\    'n_corrupt_null', 'r_v3', 'broken-ws', 'workspace', 'n_host', 1, 'corrupted', 'copy_fallback',
        \\    '/v3-ws/n_broken/work', NULL, NULL, 25, 26
        \\);
        \\INSERT INTO checkpoints VALUES ('c_p0', 'n_pruned', 0, 'base', '1111111111111111111111111111111111111111', 'refs/metafs/nodes/n_pruned/base', NULL, 'base', 0, 0, 10);
        \\INSERT INTO checkpoints VALUES ('c_p2', 'n_pruned', 2, 'checkpoint', '2222222222222222222222222222222222222222', 'refs/metafs/nodes/n_pruned/head', 'c_p0', 'fork src', 3, 1, 15);
        \\INSERT INTO checkpoints VALUES ('c_k0', 'n_child', 0, 'base', '2222222222222222222222222222222222222222', 'refs/metafs/nodes/n_child/base', NULL, '', 0, 0, 20);
        \\INSERT INTO checkpoints VALUES ('c_k1', 'n_child', 1, 'checkpoint', '3333333333333333333333333333333333333333', 'refs/metafs/nodes/n_child/pin-1', 'c_k0', 'branch 1', 1, 0, 21);
        \\INSERT INTO checkpoints VALUES ('c_k3', 'n_child', 3, 'checkpoint', '4444444444444444444444444444444444444444', 'refs/metafs/nodes/n_child/head', 'c_k0', 'tip 3', 2, 0, 22);
        \\INSERT INTO checkpoints VALUES ('c_k_exp', 'n_child', 4, 'export', '5555555555555555555555555555555555555555', 'refs/heads/metafs/child', 'c_k3', 'exp', 1, 0, 23);
        \\UPDATE clone_nodes SET origin_checkpoint_id = 'c_p2', active_checkpoint_id = 'c_k3' WHERE node_id = 'n_child';
        \\
        \\INSERT INTO node_git_refs VALUES ('refs/metafs/nodes/n_pruned/pin-9', 'n_pruned', 'pin', 'c_p2', '2222222222222222222222222222222222222222', 15, 15);
        \\INSERT INTO node_git_refs VALUES ('refs/metafs/nodes/n_child/base', 'n_child', 'base', 'c_k0', '2222222222222222222222222222222222222222', 20, 20);
        \\INSERT INTO node_git_refs VALUES ('refs/metafs/nodes/n_child/pin-1', 'n_child', 'pin', 'c_k1', '3333333333333333333333333333333333333333', 21, 21);
        \\INSERT INTO node_git_refs VALUES ('refs/metafs/nodes/n_child/head', 'n_child', 'head', 'c_k3', '4444444444444444444444444444444444444444', 22, 22);
        \\
        \\INSERT INTO node_policy_map VALUES ('n_host', 'target', 'dir', 'ephemeral', 'in_work_tree', 'empty', 'host', 0);
        \\INSERT INTO node_policy_map VALUES ('n_pruned', 'target', 'dir', 'ephemeral', 'in_work_tree', 'empty', 'pruned', 0);
        \\INSERT INTO node_policy_map VALUES ('n_child', 'target', 'dir', 'ephemeral', 'external_dir', 'cow_from_warm_base', 'rust', 4096);
        \\INSERT INTO node_seed_entries VALUES ('n_pruned', '.env', 'host_ignored', 'file', 10, 100, 384, NULL);
        \\INSERT INTO node_seed_entries VALUES ('n_child', '.env', 'parent_inherited', 'file', 12, 101, 384, 'abcd');
        \\
        \\-- Dead zombie build lease (must NOT block quiescent migration and must survive).
        \\INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, node_id, adapter, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, command)
        \\VALUES (999999999, 1000, 'n_pruned', 'zig', 1, 900, 5, 5, 'zombie-v3');
        \\
        \\-- Committed ops exercising every legacy op_type mapping.
        \\INSERT INTO op_journal VALUES ('op_ckpt', 'r_v3', 'n_child', 'checkpoint', 'done', 'committed', '{}', 1, 0, 1, 2, NULL);
        \\INSERT INTO op_journal VALUES ('op_rb', 'r_v3', 'n_child', 'rollback', 'done', 'committed', '{}', 1, 0, 3, 4, NULL);
        \\INSERT INTO op_journal VALUES ('op_cm', 'r_v3', 'n_pruned', 'commit', 'done', 'committed', '{}', 1, 0, 5, 6, NULL);
        \\INSERT INTO op_journal VALUES ('op_fk', 'r_v3', 'n_child', 'fork', 'done', 'committed', '{}', 1, 0, 7, 8, NULL);
        \\INSERT INTO op_journal VALUES ('op_init', 'r_v3', 'n_host', 'init', 'done', 'committed', '{}', 1, 0, 9, 10, NULL);
        \\PRAGMA user_version = 3;
    );
}

test "exhaustive 4x4 SQLite transitionWorkspaceState matrix and CAS conflicts" {
    const gpa = std.testing.allocator;
    const all_states = std.meta.tags(core.NodeState);
    var legal: usize = 0;
    var illegal: usize = 0;

    for (all_states) |from| {
        for (all_states) |to| {
            var db = try Db.openMemory();
            defer db.close();
            const repo_id = try setupMatrixRepo(&db);
            try insertWsInState(&db, &repo_id, "ws_cell", "ws-cell", from, 0);

            if (from.canTransitionTo(to)) {
                legal += 1;
                const wrong_from: core.NodeState = if (from == .creating) .corrupted else .creating;
                if (wrong_from.canTransitionTo(to)) {
                    try std.testing.expectError(
                        error.StateConflict,
                        store.transitionWorkspaceState(&db, "ws_cell", wrong_from, to, 50),
                    );
                }

                try store.transitionWorkspaceState(&db, "ws_cell", from, to, 50);
                var updated = (try store.getWorkspaceById(gpa, &db, "ws_cell")).?;
                defer updated.deinit(gpa);
                try std.testing.expectEqual(to, updated.state);
                try std.testing.expectEqual(@as(i64, 50), updated.updated_at_ms);

                // Re-running after state moved fails CAS with StateConflict.
                try std.testing.expectError(
                    error.StateConflict,
                    store.transitionWorkspaceState(&db, "ws_cell", from, to, 51),
                );
            } else {
                illegal += 1;
                try std.testing.expectError(
                    error.InvalidStateTransition,
                    store.transitionWorkspaceState(&db, "ws_cell", from, to, 50),
                );
                var unchanged = (try store.getWorkspaceById(gpa, &db, "ws_cell")).?;
                defer unchanged.deinit(gpa);
                try std.testing.expectEqual(from, unchanged.state);
            }
        }
    }

    try std.testing.expectEqual(@as(usize, 6), legal);
    try std.testing.expectEqual(@as(usize, 10), illegal);
}

test "state-gated workspace mutations, name/slot uniqueness, and stuck listing" {
    const gpa = std.testing.allocator;
    const all_states = std.meta.tags(core.NodeState);

    for (all_states) |st| {
        var db = try Db.openMemory();
        defer db.close();
        const repo_id = try setupMatrixRepo(&db);
        try insertWsInState(&db, &repo_id, "ws_target", "dup-name", st, 0);

        // UNIQUE(repo_id, name) rejects duplicates in all 4 active states.
        try std.testing.expectError(
            error.ConstraintViolation,
            insertWsInState(&db, &repo_id, "ws_dup_name", "dup-name", .creating, 1),
        );
        // Partial UNIQUE(repo_id, slot) rejects duplicate slot in all 4 active states.
        try std.testing.expectError(
            error.ConstraintViolation,
            insertWsInState(&db, &repo_id, "ws_dup_slot", "other-name", .creating, 0),
        );

        try store.updateWorkspaceBackendUsed(&db, "ws_target", .copy_fallback, 20);
        try std.testing.expectError(
            error.InvalidInput,
            store.updateWorkspaceBackendUsed(&db, "ws_target", .host_direct, 20),
        );
        try store.updateWorkspaceExport(&db, "ws_target", "refs/heads/metafs/t", sha_a, sha_b, 21);
        try store.updateWorkspaceCursor(&db, "ws_target", sha_c, true, 22);

        const ready_res = store.updateWorkspaceReady(&db, "ws_target", sha_a, sha_a, sha_a, sha_a, false, .clean, 30);
        if (st == .creating) {
            try ready_res;
            var rec = (try store.getWorkspaceById(gpa, &db, "ws_target")).?;
            defer rec.deinit(gpa);
            try std.testing.expectEqual(core.NodeState.ready, rec.state);
        } else {
            try std.testing.expectError(error.StateConflict, ready_res);
        }
    }

    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "ws_cr", "c", .creating, 0);
    try insertWsInState(&db, &repo_id, "ws_dl", "d", .deleting, 1);
    try insertWsInState(&db, &repo_id, "ws_rd", "r", .ready, 2);
    try insertWsInState(&db, &repo_id, "ws_co", "x", .corrupted, 3);

    const stuck = try store.listStuckWorkspaces(gpa, &db, &repo_id);
    defer store.freeRecords(store.WorkspaceRecord, gpa, stuck);
    try std.testing.expectEqual(@as(usize, 2), stuck.len);
    try std.testing.expectEqualStrings("ws_cr", stuck[0].node_id);
    try std.testing.expectEqualStrings("ws_dl", stuck[1].node_id);
}

test "O(1) completeWorkspaceDeletion frees name and slot, cascades child tables, keeps op_journal" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);

    try insertWsInState(&db, &repo_id, "ws_del", "reuse-me", .ready, 0);
    try store.insertSnapshotCache(&db, .{
        .node_id = "ws_del",
        .seq = 0,
        .git_commit_sha = sha_a,
        .kind = .base,
        .created_at_ms = 10,
    });
    try store.putPolicyEntries(&db, "ws_del", &.{.{
        .rel_path = "target",
        .entry_kind = .dir,
        .policy = .ephemeral,
        .source_rule = "rust",
    }});
    try store.putSeedEntries(&db, "ws_del", &.{.{
        .rel_path = ".env",
        .origin = .host_ignored,
        .entry_kind = .file,
        .size_bytes = 5,
        .mtime_ns = 10,
        .mode = 0o600,
    }});
    try store.beginOp(&db, "op_rm_del", &repo_id, "ws_del", .rm, "deleting", "{}", store.currentPid(), 12);

    // Cannot complete deletion while state == 'ready'.
    try std.testing.expectError(error.StateConflict, store.completeWorkspaceDeletion(&db, .{
        .node_id = "ws_del",
        .repo_id = &repo_id,
        .name = "reuse-me",
        .origin_kind = .host,
        .base_commit_sha = sha_a,
        .created_at_ms = 10,
        .deleted_at_ms = 15,
    }));

    try store.transitionWorkspaceState(&db, "ws_del", .ready, .deleting, 13);
    try store.completeWorkspaceDeletion(&db, .{
        .node_id = "ws_del",
        .repo_id = &repo_id,
        .name = "reuse-me",
        .origin_commit_sha = sha_a,
        .origin_kind = .host,
        .origin_source_name = "host",
        .base_commit_sha = sha_a,
        .last_cursor_commit_sha = sha_a,
        .born_dirty = true,
        .discarded_unexported = true,
        .slot_released = 0,
        .created_at_ms = 10,
        .deleted_at_ms = 15,
        .deleted_by_op_id = "op_rm_del",
    });
    try store.finishOp(&db, "op_rm_del", .committed, null, 16);

    // Workspace gone; CASCADE wiped snapshot_cache, node_policy_map, node_seed_entries.
    try std.testing.expect((try store.getWorkspaceById(gpa, &db, "ws_del")) == null);
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM snapshot_cache WHERE node_id='ws_del';"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM node_policy_map WHERE node_id='ws_del';"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM node_seed_entries WHERE node_id='ws_del';"));

    // op_journal row survived deletion untouched.
    const ops = try store.listOps(gpa, &db, &repo_id, "ws_del", true);
    defer store.freeRecords(store.OpJournalRecord, gpa, ops);
    try std.testing.expectEqual(@as(usize, 1), ops.len);
    try std.testing.expectEqualStrings("op_rm_del", ops[0].op_id);
    try std.testing.expectEqual(store.OpStatus.committed, ops[0].status);

    // Audit row present and lookupable by name.
    var latest_del = (try store.findLatestDeletedByName(gpa, &db, &repo_id, "reuse-me")).?;
    defer latest_del.deinit(gpa);
    try std.testing.expectEqualStrings("ws_del", latest_del.node_id);
    try std.testing.expect(latest_del.born_dirty);
    try std.testing.expect(latest_del.discarded_unexported);
    try std.testing.expectEqual(@as(?i64, 0), latest_del.slot_released);

    const all_del = try store.listDeletedWorkspaces(gpa, &db, &repo_id);
    defer store.freeRecords(store.DeletedWorkspaceRecord, gpa, all_del);
    try std.testing.expectEqual(@as(usize, 1), all_del.len);

    // Name AND slot 0 are immediately reusable!
    try std.testing.expectEqual(@as(i64, 0), try store.allocateSmallestFreeSlot(&db, &repo_id));
    try insertWsInState(&db, &repo_id, "ws_new", "reuse-me", .ready, 0);
    var reused = (try store.getWorkspaceByName(gpa, &db, &repo_id, "reuse-me")).?;
    defer reused.deinit(gpa);
    try std.testing.expectEqualStrings("ws_new", reused.node_id);
}

test "purgeOldFinishedOps and listOps filters preserve pending/needs_doctor and live workspaces" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "ws_keep", "keep", .ready, 0);

    try store.beginOp(&db, "op_old_c", &repo_id, "ws_keep", .snap, "done", "{}", 1, 10);
    try store.finishOp(&db, "op_old_c", .committed, null, 100);
    try store.beginOp(&db, "op_old_a", &repo_id, "ws_keep", .restore, "done", "{}", 1, 20);
    try store.finishOp(&db, "op_old_a", .aborted, "err", 150);
    try store.beginOp(&db, "op_new_c", &repo_id, "ws_keep", .@"export", "done", "{}", 1, 30);
    try store.finishOp(&db, "op_new_c", .committed, null, 300);
    try store.beginOp(&db, "op_old_nd", &repo_id, "ws_keep", .rm, "err", "{}", 1, 40);
    try store.finishOp(&db, "op_old_nd", .needs_doctor, "boom", 50);
    try store.beginOp(&db, "op_old_p", &repo_id, "ws_keep", .doctor, "run", "{}", 1, 50);

    const purged = try store.purgeOldFinishedOps(&db, 200);
    try std.testing.expectEqual(@as(u64, 2), purged);

    const open_ops = try store.listOps(gpa, &db, &repo_id, "ws_keep", false);
    defer store.freeRecords(store.OpJournalRecord, gpa, open_ops);
    try std.testing.expectEqual(@as(usize, 2), open_ops.len);
    try std.testing.expectEqualStrings("op_old_p", open_ops[0].op_id);
    try std.testing.expectEqualStrings("op_old_nd", open_ops[1].op_id);

    const all_ops = try store.listOps(gpa, &db, null, null, true);
    defer store.freeRecords(store.OpJournalRecord, gpa, all_ops);
    try std.testing.expectEqual(@as(usize, 3), all_ops.len);

    var kept = (try store.getWorkspaceById(gpa, &db, "ws_keep")).?;
    defer kept.deinit(gpa);
    try std.testing.expectEqual(core.NodeState.ready, kept.state);
}

test "v3 -> v4 migration: backup, git plan, NULL-safe backfill, op mapping, idempotency" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_abs);

    const db_path = try std.Io.Dir.path.joinZ(gpa, &.{ dir_abs, "state.db" });
    defer gpa.free(db_path);
    const bak_path = try std.Io.Dir.path.join(gpa, &.{ dir_abs, "state.db.v3.bak" });
    defer gpa.free(bak_path);
    const bak_z = try gpa.dupeZ(u8, bak_path);
    defer gpa.free(bak_z);

    var db = try Db.openFile(db_path);
    defer db.close();
    try seedSampleV3Db(&db);
    try std.testing.expect(try db.isV3OrOlder());
    try db.checkQuiescentForV4Migration();

    // Backup via VACUUM INTO succeeds and preserves v3 user_version.
    try db.backupDbToFile(bak_path);
    {
        var bak_db = try Db.openFileReadOnly(bak_z);
        defer bak_db.close();
        try std.testing.expectEqual(@as(i64, 3), try bak_db.getUserVersion());
        try std.testing.expect(try bak_db.hasTable("clone_nodes"));
    }

    // Collect Git ref migration plan before DB migration.
    var plan = try db.collectV3GitMigrationPlan(gpa);
    defer plan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), plan.pin_renames.len);
    try std.testing.expectEqualStrings("n_child", plan.pin_renames[0].node_id);
    try std.testing.expectEqualStrings("refs/metafs/nodes/n_child/pin-1", plan.pin_renames[0].old_ref_name);
    try std.testing.expectEqualStrings("refs/metafs/nodes/n_child/branch/1", plan.pin_renames[0].new_ref_name);

    try std.testing.expectEqual(@as(usize, 1), plan.migrated_pins.len);
    try std.testing.expectEqualStrings("n_pruned", plan.migrated_pins[0].pruned_node_id);
    try std.testing.expectEqual(@as(i64, 2), plan.migrated_pins[0].seq);
    try std.testing.expectEqualStrings("migrated-n_pruned-ckpt-2", plan.migrated_pins[0].pin_name);
    try std.testing.expectEqualStrings("refs/metafs/pins/migrated-n_pruned-ckpt-2", plan.migrated_pins[0].pin_ref_name);
    try std.testing.expectEqualStrings(sha_b, plan.migrated_pins[0].git_commit_sha);

    try std.testing.expectEqual(@as(usize, 2), plan.pruned_node_ids.len);
    try std.testing.expectEqualStrings("n_pruned", plan.pruned_node_ids[0]);
    try std.testing.expectEqualStrings("n_pruned_null", plan.pruned_node_ids[1]);

    // Execute migration via initSchemaV2().
    try db.initSchemaV2();
    try std.testing.expectEqual(@as(i64, 5), try db.getUserVersion());
    try std.testing.expect(!try db.isV3OrOlder());

    // Old tables dropped.
    try std.testing.expect(!try db.hasTable("clone_nodes"));
    try std.testing.expect(!try db.hasTable("checkpoints"));
    try std.testing.expect(!try db.hasTable("node_git_refs"));

    // host_root stripped; only n_child and n_corrupt_null live in workspaces.
    const live = try store.listWorkspaces(gpa, &db, "r_v3");
    defer store.freeRecords(store.WorkspaceRecord, gpa, live);
    try std.testing.expectEqual(@as(usize, 2), live.len);

    var child = (try store.getWorkspaceById(gpa, &db, "n_child")).?;
    defer child.deinit(gpa);
    try std.testing.expectEqualStrings(sha_b, child.base_commit_sha);
    try std.testing.expectEqualStrings("4444444444444444444444444444444444444444", child.cursor_commit_sha);
    try std.testing.expectEqualStrings(sha_a, child.public_base_sha.?);
    try std.testing.expectEqual(@as(i64, 5), child.next_seq); // MAX(seq=4) + 1
    try std.testing.expectEqual(core.OriginKind.workspace, child.origin_kind);
    try std.testing.expectEqualStrings("n_pruned", child.origin_source_node_id.?);
    try std.testing.expectEqualStrings("old-ws", child.origin_source_name.?);
    try std.testing.expectEqualStrings(sha_b, child.origin_commit_sha.?);
    try std.testing.expectEqual(@as(?i64, 1), child.slot);

    var broken = (try store.getWorkspaceById(gpa, &db, "n_corrupt_null")).?;
    defer broken.deinit(gpa);
    try std.testing.expectEqual(core.NodeState.corrupted, broken.state);
    try std.testing.expectEqualStrings("", broken.base_commit_sha);
    try std.testing.expectEqualStrings("", broken.cursor_commit_sha);
    try std.testing.expectEqualStrings("", broken.index_path);
    try std.testing.expectEqual(@as(i64, 1), broken.next_seq);
    try std.testing.expectEqual(core.OriginKind.host, broken.origin_kind);
    try std.testing.expect(broken.origin_source_node_id == null);
    try std.testing.expectEqualStrings("host", broken.origin_source_name.?);

    // Pruned nodes moved to deleted_workspaces (born_dirty preserved, NULL base -> '').
    const deleted = try store.listDeletedWorkspaces(gpa, &db, "r_v3");
    defer store.freeRecords(store.DeletedWorkspaceRecord, gpa, deleted);
    try std.testing.expectEqual(@as(usize, 2), deleted.len);
    try std.testing.expectEqualStrings("n_pruned", deleted[0].node_id);
    try std.testing.expect(deleted[0].born_dirty);
    try std.testing.expectEqual(@as(?i64, 0), deleted[0].slot_released);
    try std.testing.expectEqualStrings("n_pruned_null", deleted[1].node_id);
    try std.testing.expectEqualStrings("", deleted[1].base_commit_sha);

    // snapshot_cache keeps n_child's base + checkpoint rows (excludes export seq=4 and pruned).
    const snaps = try store.listSnapshotCache(gpa, &db, "n_child");
    defer store.freeRecords(store.SnapshotCacheRecord, gpa, snaps);
    try std.testing.expectEqual(@as(usize, 3), snaps.len);
    try std.testing.expectEqual(store.SnapshotKind.base, snaps[0].kind);
    try std.testing.expectEqual(store.SnapshotKind.snap, snaps[1].kind);
    try std.testing.expectEqualStrings(sha_b, snaps[1].parent_commit_sha.?);
    try std.testing.expectEqual(@as(i64, 3), snaps[2].seq);

    // Layer B1/B2 kept only for active workspaces.
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM node_policy_map;"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM node_seed_entries;"));

    // Dead zombie lease survived without FK error.
    const leases = try store.listActiveBuildSlots(gpa, &db);
    defer store.freeRecords(store.BuildSlotLeaseRecord, gpa, leases);
    try std.testing.expectEqual(@as(usize, 1), leases.len);
    try std.testing.expectEqual(@as(u32, 1), leases[0].jobs_granted);

    // All 5 op_journal rows survived with mapped op_types.
    const ops = try store.listOps(gpa, &db, "r_v3", null, true);
    defer store.freeRecords(store.OpJournalRecord, gpa, ops);
    try std.testing.expectEqual(@as(usize, 5), ops.len);
    try std.testing.expectEqual(store.OpType.init, ops[0].op_type);
    try std.testing.expectEqual(store.OpType.create, ops[1].op_type);
    try std.testing.expectEqual(store.OpType.@"export", ops[2].op_type);
    try std.testing.expectEqual(store.OpType.restore, ops[3].op_type);
    try std.testing.expectEqual(store.OpType.snap, ops[4].op_type);

    // Calling initSchemaV2 on migrated v4 upgrades cleanly to v5.
    try db.initSchemaV2();
    try std.testing.expectEqual(@as(i64, 5), try db.getUserVersion());
    try std.testing.expectEqual(@as(i64, 2), try db.queryInt("SELECT COUNT(*) FROM workspaces;"));
}

test "checkQuiescentForV4Migration rejects pending, needs_doctor, live lease, and pruning" {
    const my_pid = store.currentPid();
    const my_start = store.getProcessStartTimeMs(my_pid) orelse return error.TestUnexpectedResult;

    // 1. pending op
    {
        var db = try Db.openMemory();
        defer db.close();
        try seedSampleV3Db(&db);
        try db.exec("INSERT INTO op_journal VALUES ('op_p', 'r_v3', 'n_child', 'checkpoint', 'w', 'pending', '{}', 999999999, 0, 1, 1, NULL);");
        try std.testing.expectError(error.MigrationRequiresQuiescent, db.initSchemaV2());
        try std.testing.expectEqual(@as(i64, 3), try db.getUserVersion());
    }
    // 2. needs_doctor op
    {
        var db = try Db.openMemory();
        defer db.close();
        try seedSampleV3Db(&db);
        try db.exec("INSERT INTO op_journal VALUES ('op_nd', 'r_v3', 'n_child', 'rm', 'w', 'needs_doctor', '{}', 999999999, 0, 1, 1, 'err');");
        try std.testing.expectError(error.MigrationRequiresQuiescent, db.initSchemaV2());
    }
    // 3. live build lease
    {
        var db = try Db.openMemory();
        defer db.close();
        try seedSampleV3Db(&db);
        var stmt = try db.prepare(
            "INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, node_id, adapter, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms) " ++
                "VALUES (?, ?, 'n_child', 'zig', 1, 900, 1, 1);",
        );
        defer stmt.deinit();
        try stmt.bindInt64(1, my_pid);
        try stmt.bindInt64(2, my_start);
        try stmt.execDone();
        try std.testing.expectError(error.MigrationRequiresQuiescent, db.initSchemaV2());
    }
    // 4. clone_nodes.state = 'pruning'
    {
        var db = try Db.openMemory();
        defer db.close();
        try seedSampleV3Db(&db);
        try db.exec("UPDATE clone_nodes SET state = 'pruning', pruned_at_ms = NULL WHERE node_id = 'n_child';");
        try std.testing.expectError(error.MigrationRequiresQuiescent, db.initSchemaV2());
    }
}

test "pre-v3 (v1) DB upgrades through v3 cleanly into v4" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();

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
        \\CREATE TABLE clone_nodes (
        \\    node_id              TEXT PRIMARY KEY,
        \\    repo_id              TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
        \\    name                 TEXT NOT NULL,
        \\    node_kind            TEXT NOT NULL,
        \\    parent_node_id       TEXT REFERENCES clone_nodes(node_id) ON DELETE RESTRICT,
        \\    origin_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE RESTRICT,
        \\    depth                INTEGER NOT NULL,
        \\    state                TEXT NOT NULL,
        \\    backend_used         TEXT NOT NULL,
        \\    work_path            TEXT NOT NULL,
        \\    ephemeral_root_path  TEXT,
        \\    index_path           TEXT,
        \\    base_commit_sha      TEXT,
        \\    host_head_sha        TEXT,
        \\    public_base_sha      TEXT,
        \\    host_dirty_state     TEXT NOT NULL DEFAULT 'clean',
        \\    active_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE SET NULL,
        \\    last_export_ref      TEXT,
        \\    last_export_sha      TEXT,
        \\    last_export_tree_sha TEXT,
        \\    build_generation     INTEGER NOT NULL DEFAULT 0,
        \\    created_at_ms        INTEGER NOT NULL,
        \\    updated_at_ms        INTEGER NOT NULL,
        \\    pruned_at_ms         INTEGER,
        \\    metadata_json        TEXT NOT NULL DEFAULT '{}'
        \\);
        \\CREATE TABLE checkpoints (
        \\    checkpoint_id        TEXT PRIMARY KEY,
        \\    node_id              TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE RESTRICT,
        \\    seq                  INTEGER NOT NULL CHECK (seq >= 0),
        \\    kind                 TEXT NOT NULL CHECK (kind IN ('base', 'checkpoint', 'export')),
        \\    git_commit_sha       TEXT NOT NULL,
        \\    git_ref              TEXT NOT NULL UNIQUE,
        \\    parent_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE RESTRICT,
        \\    message              TEXT NOT NULL DEFAULT '',
        \\    files_changed        INTEGER NOT NULL DEFAULT 0 CHECK (files_changed >= 0),
        \\    pinned_for_fork      INTEGER NOT NULL DEFAULT 0 CHECK (pinned_for_fork >= 0),
        \\    created_at_ms        INTEGER NOT NULL,
        \\    UNIQUE (node_id, seq)
        \\);
        \\INSERT INTO repos VALUES ('r_v1', '/v1', '/v1/.git', '/v1-ws', 'apfs', 'clonefile', '[]', 1, 1);
        \\INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, depth, state, backend_used, work_path, created_at_ms, updated_at_ms)
        \\VALUES ('n_r1', 'r_v1', 'host_root', 'host_root', 0, 'ready', 'host_direct', '/v1', 1, 1);
        \\INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, parent_node_id, depth, state, backend_used, work_path, base_commit_sha, created_at_ms, updated_at_ms)
        \\VALUES ('n_w1', 'r_v1', 'w1', 'workspace', 'n_r1', 1, 'ready', 'clonefile', '/v1-ws/w1/work', '1111111111111111111111111111111111111111', 2, 2);
        \\INSERT INTO checkpoints VALUES ('c_v1_0', 'n_w1', 0, 'base', '1111111111111111111111111111111111111111', 'refs/metafs/nodes/n_w1/base', NULL, '', 0, 0, 2);
        \\PRAGMA user_version = 1;
    );

    try std.testing.expect(try db.isV3OrOlder());
    try db.initSchemaV2();
    try std.testing.expectEqual(@as(i64, 5), try db.getUserVersion());
    try std.testing.expect(!try db.hasTable("clone_nodes"));

    var w1 = (try store.getWorkspaceById(gpa, &db, "n_w1")).?;
    defer w1.deinit(gpa);
    try std.testing.expectEqualStrings(sha_a, w1.base_commit_sha);
    try std.testing.expectEqual(@as(i64, 1), w1.next_seq);
    try std.testing.expect(w1.slot == null);
}

test "isLeaseRecordAlive full holder_pid x holder_pgid truth table" {
    const io = std.testing.io;
    const my_pid = store.currentPid();
    const my_start = store.getProcessStartTimeMs(my_pid) orelse return error.TestUnexpectedResult;
    const dead_pid: i64 = 999_999_999;

    var live_child = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const live_pgid: i64 = @intCast(live_child.id orelse return error.TestUnexpectedResult);
    const live_pgid_start = store.getProcessStartTimeMs(live_pgid) orelse return error.TestUnexpectedResult;
    defer live_child.kill(io);

    var dead_child = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "0.05" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const dead_pgid: i64 = @intCast(dead_child.id orelse return error.TestUnexpectedResult);
    const dead_pgid_start = store.getProcessStartTimeMs(dead_pgid) orelse 0;
    _ = try dead_child.wait(io);
    try std.testing.expect(!store.isProcessGroupAlive(dead_pgid));

    const PidCase = struct { pid: i64, start: i64, alive: bool };
    const pid_cases = [_]PidCase{
        .{ .pid = dead_pid, .start = 1000, .alive = false },
        .{ .pid = my_pid, .start = my_start, .alive = true },
        .{ .pid = my_pid, .start = my_start + 60_000, .alive = false },
        .{ .pid = my_pid, .start = 0, .alive = true },
    };
    const PgidCase = struct { pgid: i64, start: i64, alive: bool };
    const pgid_cases = [_]PgidCase{
        .{ .pgid = 0, .start = 0, .alive = false },
        .{ .pgid = dead_pgid, .start = dead_pgid_start, .alive = false },
        .{ .pgid = live_pgid, .start = live_pgid_start, .alive = true },
        .{ .pgid = live_pgid, .start = live_pgid_start + 60_000, .alive = false },
        .{ .pgid = live_pgid, .start = 0, .alive = true },
    };

    for (pid_cases) |pc| {
        for (pgid_cases) |gc| {
            const expected = pc.alive or gc.alive;
            try std.testing.expectEqual(
                expected,
                store.isLeaseRecordAlive(pc.pid, pc.start, gc.pgid, gc.start),
            );
        }
    }
}

test "isOpHolderAlive, classifyLeaseLiveness, and inspectRecoverableOpForNode" {
    const gpa = std.testing.allocator;
    const my_pid = store.currentPid();
    const my_start = store.getProcessStartTimeMs(my_pid) orelse return error.TestUnexpectedResult;

    try std.testing.expect(store.isOpHolderAlive(my_pid, my_start));
    try std.testing.expect(!store.isOpHolderAlive(my_pid, my_start + 60_000));
    try std.testing.expect(!store.isOpHolderAlive(999_999_999, 0));
    try std.testing.expectEqual(store.LeaseAliveStatus.alive, store.classifyLeaseLiveness(my_pid, my_start, 0, 0));
    try std.testing.expectEqual(store.LeaseAliveStatus.dead, store.classifyLeaseLiveness(my_pid, my_start + 60_000, 0, 0));

    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "ws_insp", "ws-insp", .ready, 0);

    try std.testing.expectEqual(store.NodeOpStatus.clear, try store.inspectRecoverableOpForNode(&db, "ws_insp"));
    try std.testing.expect(!try store.hasRecoverableOpForNode(&db, "ws_insp"));

    try store.beginOp(&db, "op_live", &repo_id, "ws_insp", .snap, "w", "{}", my_pid, 1);
    try std.testing.expectEqual(store.NodeOpStatus.live_pending, try store.inspectRecoverableOpForNode(&db, "ws_insp"));
    try std.testing.expect(try store.hasRecoverableOpForNode(&db, "ws_insp"));
    try store.finishOp(&db, "op_live", .committed, null, 2);

    try store.beginOpWithStartTime(&db, "op_reused", &repo_id, "ws_insp", .snap, "w", "{}", my_pid, my_start + 60_000, 3);
    try std.testing.expectEqual(store.NodeOpStatus.dead_pending, try store.inspectRecoverableOpForNode(&db, "ws_insp"));
    try std.testing.expect(try store.hasRecoverableOpForNode(&db, "ws_insp"));

    var reclaimed = (try store.reclaimDeadPendingOp(gpa, &db, "ws_insp", 4)).?;
    defer reclaimed.deinit(gpa);
    try std.testing.expectEqual(store.NodeOpStatus.needs_doctor, try store.inspectRecoverableOpForNode(&db, "ws_insp"));
    try store.markOpStatus(&db, "op_reused", .aborted, "fixed", 5);
    try std.testing.expectEqual(store.NodeOpStatus.clear, try store.inspectRecoverableOpForNode(&db, "ws_insp"));
}

test "revokeBuildSlotLocked removes matching lease and returns null when absent" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var locks_buf: [128]u8 = undefined;
    const locks_path = try std.fmt.bufPrint(&locks_buf, ".zig-cache/tmp/{s}/locks", .{&tmp.sub_path});

    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "ws_rev", "ws-rev", .ready, 0);

    try std.testing.expect((try store.revokeBuildSlotLocked(gpa, io, &db, locks_path, 999)) == null);

    const s1 = try store.acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "ws_rev",
        .repo_db = &db,
        .repo_node_id = "ws_rev",
        .repo_locks_dir = locks_path,
        .requested_jobs = 1,
        .global_max_jobs_override = 4,
    });
    const s2 = try store.acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "ws_rev",
        .repo_db = &db,
        .repo_node_id = "ws_rev",
        .repo_locks_dir = locks_path,
        .requested_jobs = 2,
        .global_max_jobs_override = 4,
        .lease_mode = .unpooled,
    });

    var revoked = (try store.revokeBuildSlotLocked(gpa, io, &db, locks_path, s1.slot_id)).?;
    defer revoked.deinit(gpa);
    try std.testing.expectEqual(s1.slot_id, revoked.slot_id);
    try std.testing.expectEqualStrings("ws_rev", revoked.owner_token.?);
    try std.testing.expect((try store.revokeBuildSlotLocked(gpa, io, &db, locks_path, s1.slot_id)) == null);

    const active = try store.listActiveBuildSlots(gpa, &db);
    defer store.freeRecords(store.BuildSlotLeaseRecord, gpa, active);
    try std.testing.expectEqual(@as(usize, 1), active.len);
    try std.testing.expectEqual(s2.slot_id, active[0].slot_id);
}

test "Db.openFileReadOnly and listActiveBuildSlotsReadOnly handle empty, pre-v2, v3, and v4 DBs without mutation" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_abs);

    // 1. Empty DB.
    const empty_path = try std.Io.Dir.path.joinZ(gpa, &.{ dir_abs, "empty.db" });
    defer gpa.free(empty_path);
    {
        var wdb = try store.Db.openFile(empty_path);
        wdb.close();
    }
    {
        var rdb = try store.Db.openFileReadOnly(empty_path);
        defer rdb.close();
        const rows = try store.listActiveBuildSlotsReadOnly(gpa, &rdb);
        defer store.freeRecords(store.BuildSlotLeaseRecord, gpa, rows);
        try std.testing.expectEqual(@as(usize, 0), rows.len);
    }

    // 2. Pre-v2 DB missing pgid / lease_mode.
    const legacy_path = try std.Io.Dir.path.joinZ(gpa, &.{ dir_abs, "legacy.db" });
    defer gpa.free(legacy_path);
    {
        var wdb = try store.Db.openFile(legacy_path);
        defer wdb.close();
        try wdb.exec(
            \\CREATE TABLE build_slot_leases (
            \\    slot_id           INTEGER PRIMARY KEY AUTOINCREMENT,
            \\    holder_pid        INTEGER NOT NULL,
            \\    pid_start_time_ms INTEGER NOT NULL,
            \\    node_id           TEXT,
            \\    adapter           TEXT NOT NULL,
            \\    jobs_granted      INTEGER NOT NULL,
            \\    mem_budget_mb     INTEGER NOT NULL,
            \\    acquired_at_ms    INTEGER NOT NULL,
            \\    heartbeat_at_ms   INTEGER NOT NULL,
            \\    command           TEXT NOT NULL DEFAULT ''
            \\);
            \\INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, node_id, adapter, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, command)
            \\VALUES (999999999, 1000, NULL, 'zig', 2, 1800, 10, 10, 'legacy-build');
        );
    }
    {
        var rdb = try store.Db.openFileReadOnly(legacy_path);
        defer rdb.close();
        const rows = try store.listActiveBuildSlotsReadOnly(gpa, &rdb);
        defer store.freeRecords(store.BuildSlotLeaseRecord, gpa, rows);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqual(@as(i64, 0), rows[0].holder_pgid);
        try std.testing.expectEqual(store.LeaseMode.pooled, rows[0].lease_mode);
        try std.testing.expect(!(try rdb.hasColumn("PRAGMA table_info(build_slot_leases);", "holder_pgid")));
    }

    // 3. v3 DB read-only (must stay at user_version = 3).
    const v3_path = try std.Io.Dir.path.joinZ(gpa, &.{ dir_abs, "v3.db" });
    defer gpa.free(v3_path);
    {
        var wdb = try store.Db.openFile(v3_path);
        defer wdb.close();
        try seedSampleV3Db(&wdb);
    }
    {
        var rdb = try store.Db.openFileReadOnly(v3_path);
        defer rdb.close();
        const rows = try store.listActiveBuildSlotsReadOnly(gpa, &rdb);
        defer store.freeRecords(store.BuildSlotLeaseRecord, gpa, rows);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqual(@as(u32, 1), rows[0].jobs_granted);
        try std.testing.expectEqual(@as(i64, 3), try rdb.getUserVersion());
    }

    // 4. v5 DB read-only (must stay at user_version = 5).
    const v4_path = try std.Io.Dir.path.joinZ(gpa, &.{ dir_abs, "v4.db" });
    defer gpa.free(v4_path);
    {
        var wdb = try store.Db.openFile(v4_path);
        defer wdb.close();
        try wdb.initSchemaV2();
        try wdb.exec(
            "INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode) " ++
                "VALUES (999999999, 1000, 'tok_1', 3, 2700, 10, 10, 'unpooled');",
        );
    }
    {
        var rdb = try store.Db.openFileReadOnly(v4_path);
        defer rdb.close();
        const rows = try store.listActiveBuildSlotsReadOnly(gpa, &rdb);
        defer store.freeRecords(store.BuildSlotLeaseRecord, gpa, rows);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("tok_1", rows[0].owner_token.?);
        try std.testing.expectEqual(store.LeaseMode.unpooled, rows[0].lease_mode);
        try std.testing.expectEqual(@as(i64, 5), try rdb.getUserVersion());
    }
}

test "schema uv > 5 rejected with UnsupportedFutureSchema" {
    var db = try Db.openMemory();
    defer db.close();
    try db.exec("PRAGMA user_version = 6;");

    try std.testing.expectError(error.UnsupportedFutureSchema, db.isV3OrOlder());
    try std.testing.expectError(error.UnsupportedFutureSchema, db.migrateV3ToV4InTx());
    try std.testing.expectError(error.UnsupportedFutureSchema, db.initSchemaV2());
    try std.testing.expectEqual(@as(i64, 6), try db.getUserVersion());
}

test "sentinel clone_nodes view created on fresh init, v3->v4 migration, and missing v4 heal" {
    // 1. Fresh initSchemaV2().
    {
        var db = try Db.openMemory();
        defer db.close();
        try db.initSchemaV2();
        try std.testing.expect(!try db.hasTable("clone_nodes"));
        try std.testing.expectEqual(
            @as(i64, 1),
            try db.queryInt("SELECT COUNT(*) FROM sqlite_master WHERE type = 'view' AND name = 'clone_nodes';"),
        );
        try std.testing.expectError(error.ExecFailed, db.exec("CREATE INDEX idx_bad ON clone_nodes(repo_id);"));
    }

    // 2. After v3 -> v4 migration.
    {
        var db = try Db.openMemory();
        defer db.close();
        try seedSampleV3Db(&db);
        try db.initSchemaV2();
        try std.testing.expect(!try db.hasTable("clone_nodes"));
        try std.testing.expectEqual(
            @as(i64, 1),
            try db.queryInt("SELECT COUNT(*) FROM sqlite_master WHERE type = 'view' AND name = 'clone_nodes';"),
        );
        try std.testing.expectError(error.ExecFailed, db.exec("CREATE INDEX idx_bad ON clone_nodes(repo_id);"));
    }

    // 3. Restored when missing on an existing user_version = 4 DB.
    {
        var db = try Db.openMemory();
        defer db.close();
        try db.initSchemaV2();
        try db.exec("DROP VIEW clone_nodes;");
        try std.testing.expect(!try db.hasObject("clone_nodes"));
        try db.initSchemaV2();
        try std.testing.expectEqual(
            @as(i64, 1),
            try db.queryInt("SELECT COUNT(*) FROM sqlite_master WHERE type = 'view' AND name = 'clone_nodes';"),
        );
        try std.testing.expectError(error.ExecFailed, db.exec("CREATE INDEX idx_bad ON clone_nodes(repo_id);"));
    }
}

test "uv < 4 with workspaces and empty legacy tables self-heals to v4 and sentinel view" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "ws_ok", "ws-ok", .ready, 0);

    // Simulate a downgraded v0.3.0 run that created empty legacy tables and lowered user_version.
    try db.exec(
        \\DROP VIEW clone_nodes;
        \\CREATE TABLE clone_nodes (
        \\    node_id        TEXT PRIMARY KEY,
        \\    repo_id        TEXT NOT NULL,
        \\    parent_node_id TEXT REFERENCES clone_nodes(node_id)
        \\);
        \\CREATE TABLE checkpoints (
        \\    checkpoint_id TEXT PRIMARY KEY,
        \\    node_id       TEXT NOT NULL REFERENCES clone_nodes(node_id)
        \\);
        \\CREATE TABLE node_git_refs (
        \\    ref_name TEXT PRIMARY KEY,
        \\    node_id  TEXT NOT NULL REFERENCES clone_nodes(node_id)
        \\);
        \\PRAGMA user_version = 3;
    );

    try std.testing.expect(!try db.isV3OrOlder());
    try db.initSchemaV2();
    try std.testing.expectEqual(@as(i64, 5), try db.getUserVersion());
    try std.testing.expect(!try db.hasTable("clone_nodes"));
    try std.testing.expect(!try db.hasTable("checkpoints"));
    try std.testing.expect(!try db.hasTable("node_git_refs"));
    try std.testing.expectEqual(
        @as(i64, 1),
        try db.queryInt("SELECT COUNT(*) FROM sqlite_master WHERE type = 'view' AND name = 'clone_nodes';"),
    );

    var ws = (try store.getWorkspaceById(gpa, &db, "ws_ok")).?;
    defer ws.deinit(gpa);
    try std.testing.expectEqualStrings("ws-ok", ws.name);
}

test "uv < 4 with workspaces and non-empty legacy clone_nodes returns MixedSchemaState" {
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "ws_keep", "ws-keep", .ready, 0);

    try db.exec(
        \\DROP VIEW clone_nodes;
        \\CREATE TABLE clone_nodes (
        \\    node_id TEXT PRIMARY KEY,
        \\    repo_id TEXT NOT NULL
        \\);
        \\INSERT INTO clone_nodes (node_id, repo_id) VALUES ('legacy_row', 'r_old');
        \\PRAGMA user_version = 3;
    );

    try std.testing.expect(!try db.isV3OrOlder());
    try std.testing.expectError(error.MixedSchemaState, db.initSchemaV2());
    try std.testing.expectError(error.MixedSchemaState, db.migrateV3ToV4InTx());
    try std.testing.expectEqual(@as(i64, 3), try db.getUserVersion());
    try std.testing.expect(try db.hasTable("clone_nodes"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM clone_nodes;"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM workspaces;"));
}

test "migrateV3ToV4InTx rolls back cleanly when pre-commit foreign_key_check fails" {
    var db = try Db.openMemory();
    defer db.close();
    try seedSampleV3Db(&db);

    // Inject an orphan repo_id into clone_nodes; copied into workspaces it violates repos FK.
    try db.exec("PRAGMA foreign_keys = OFF;");
    try db.exec(
        \\INSERT INTO clone_nodes (
        \\    node_id, repo_id, name, node_kind, depth, state, backend_used, work_path, created_at_ms, updated_at_ms
        \\) VALUES (
        \\    'n_bad_fk', 'missing_repo', 'bad-fk', 'workspace', 1, 'ready', 'clonefile', '/bad', 1, 1
        \\);
    );
    try db.exec("PRAGMA foreign_keys = ON;");

    try std.testing.expectError(error.ConstraintViolation, db.migrateV3ToV4InTx());
    try std.testing.expectEqual(@as(i64, 3), try db.getUserVersion());
    try std.testing.expect(try db.hasTable("clone_nodes"));
    try std.testing.expect(!try db.hasTable("workspaces"));
}

test "acquireBuildSlot with validate_node_ready rejects needs_doctor op with NodeBusy" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const locks_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(locks_dir);

    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "ws_doc", "ws-doc", .ready, 0);

    try store.beginOp(&db, "op_doc", &repo_id, "ws_doc", .snap, "mid", "{}", store.currentPid(), 100);
    try store.markOpStatus(&db, "op_doc", .needs_doctor, "simulated crash", 101);

    try std.testing.expectError(
        error.NodeBusy,
        store.acquireBuildSlot(gpa, io, &db, locks_dir, .{
            .owner_token = "ws_doc",
            .repo_db = &db,
            .repo_node_id = "ws_doc",
            .repo_locks_dir = locks_dir,
            .validate_node_ready = true,
            .timeout_ms = 500,
        }),
    );
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM build_slot_leases;"));
}
