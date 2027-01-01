//! Exhaustive schema v5 state-machine, deletion, hygiene, schema guard,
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
    try store.beginOp(&db, "op_rm_del", &repo_id, "ws_del", .rm, .deleting, "{}", store.currentPid(), 12);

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

    try store.beginOp(&db, "op_old_c", &repo_id, "ws_keep", .snap, .write_snap, "{}", 1, 10);
    try store.finishOp(&db, "op_old_c", .committed, null, 100);
    try store.beginOp(&db, "op_old_a", &repo_id, "ws_keep", .restore, .checkout, "{}", 1, 20);
    try store.finishOp(&db, "op_old_a", .aborted, "err", 150);
    try store.beginOp(&db, "op_new_c", &repo_id, "ws_keep", .@"export", .export_branch, "{}", 1, 30);
    try store.finishOp(&db, "op_new_c", .committed, null, 300);
    try store.beginOp(&db, "op_old_nd", &repo_id, "ws_keep", .rm, .deleting, "{}", 1, 40);
    try store.finishOp(&db, "op_old_nd", .needs_doctor, "boom", 50);
    try store.beginOp(&db, "op_old_p", &repo_id, "ws_keep", .doctor, .reconcile, "{}", 1, 50);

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

    try store.beginOp(&db, "op_live", &repo_id, "ws_insp", .snap, .write_snap, "{}", my_pid, 1);
    try std.testing.expectEqual(store.NodeOpStatus.live_pending, try store.inspectRecoverableOpForNode(&db, "ws_insp"));
    try std.testing.expect(try store.hasRecoverableOpForNode(&db, "ws_insp"));
    try store.finishOp(&db, "op_live", .committed, null, 2);

    try store.beginOpWithStartTime(&db, "op_reused", &repo_id, "ws_insp", .snap, .write_snap, "{}", my_pid, my_start + 60_000, 3);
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

test "schema guards reject future uv > 5 and legacy uv < 5 or legacy tables" {
    // 1. uv > 5 -> UnsupportedFutureSchema.
    {
        var db = try Db.openMemory();
        defer db.close();
        try db.exec("PRAGMA user_version = 6;");
        try std.testing.expectError(error.UnsupportedFutureSchema, db.initSchemaV2());
        try std.testing.expectEqual(@as(i64, 6), try db.queryInt("PRAGMA user_version;"));
    }
    // 2. uv = 3 and uv = 4 -> UnsupportedLegacySchema.
    inline for ([_][:0]const u8{ "PRAGMA user_version = 3;", "PRAGMA user_version = 4;" }) |sql| {
        var db = try Db.openMemory();
        defer db.close();
        try db.exec(sql);
        try std.testing.expectError(error.UnsupportedLegacySchema, db.initSchemaV2());
    }
    // 3. uv = 0 with legacy clone_nodes table -> UnsupportedLegacySchema.
    {
        var db = try Db.openMemory();
        defer db.close();
        try db.exec("CREATE TABLE clone_nodes (node_id TEXT PRIMARY KEY);");
        try std.testing.expectError(error.UnsupportedLegacySchema, db.initSchemaV2());
    }
    // 4. Fresh uv = 0 -> succeeds with uv = 5, idempotent, zero clone_nodes object.
    {
        var db = try Db.openMemory();
        defer db.close();
        try db.initSchemaV2();
        try db.initSchemaV2();
        try std.testing.expectEqual(@as(i64, 5), try db.queryInt("PRAGMA user_version;"));
        try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM sqlite_master WHERE name = 'clone_nodes';"));
    }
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

    try store.beginOp(&db, "op_doc", &repo_id, "ws_doc", .snap, .write_snap, "{}", store.currentPid(), 100);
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

test "OpStep and OpStatus compiled-in DFA enforces valid starts, jumps, and terminal states" {
    const all_types = std.enums.values(store.OpType);
    const all_steps = std.enums.values(store.OpStep);
    for (all_types) |ot| {
        for (all_steps) |st| {
            const expected_start = switch (ot) {
                .init => st == .register_repo,
                .create => st == .clone_tree,
                .snap => st == .write_snap,
                .restore => st == .checkout or st == .pin_cursor,
                .@"export" => st == .export_snapshot or st == .export_branch,
                .rm => st == .deleting,
                .gc => st == .hygiene,
                .warm => st == .build_warm,
                .doctor => st == .reconcile or st == .revoke_lease,
                .pool => st == .pool_op,
            };
            try std.testing.expectEqual(expected_start, st.isValidStartFor(ot));
            for (all_steps) |nx| {
                const expected_next = switch (ot) {
                    .create => st == .clone_tree and nx == .base_frozen,
                    .snap => st == .write_snap and nx == .ref_written,
                    .restore => (st == .checkout and nx == .cursor_committed) or
                        (st == .pin_cursor and (nx == .cursor_pinned_direct or nx == .cursor_next_pinned)) or
                        ((st == .cursor_pinned_direct or st == .cursor_next_pinned) and nx == .cursor_committed),
                    else => false,
                };
                try std.testing.expectEqual(expected_next, st.canTransitionTo(ot, nx));
            }
        }
    }

    const all_statuses = std.enums.values(store.OpStatus);
    for (all_statuses) |s| {
        for (all_statuses) |n| {
            const expected = switch (s) {
                .pending => n == .committed or n == .aborted or n == .needs_doctor,
                .needs_doctor => n == .committed or n == .aborted or n == .needs_doctor,
                .committed, .aborted => false,
            };
            try std.testing.expectEqual(expected, s.canTransitionTo(n));
        }
    }

    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "ws_dfa", "ws-dfa", .ready, 0);

    // Invalid start step and missing node_id for node-scoped ops.
    try std.testing.expectError(error.InvalidStateTransition, store.beginOp(&db, "op_bad_start", &repo_id, "ws_dfa", .snap, .deleting, "{}", 1, 1));
    try std.testing.expectError(error.InvariantViolation, store.beginOp(&db, "op_no_nid_c", &repo_id, null, .create, .clone_tree, "{}", 1, 1));
    try std.testing.expectError(error.InvariantViolation, store.beginOp(&db, "op_no_nid_s", &repo_id, null, .snap, .write_snap, "{}", 1, 1));
    try std.testing.expectError(error.InvariantViolation, store.beginOp(&db, "op_no_nid_r", &repo_id, null, .rm, .deleting, "{}", 1, 1));

    // Illegal step jump & updates after leaving pending.
    try store.beginOp(&db, "op_rs_dfa", &repo_id, "ws_dfa", .restore, .pin_cursor, "{}", 1, 10);
    try std.testing.expectError(error.InvalidStateTransition, store.updateOpStep(&db, "op_rs_dfa", .cursor_committed, null, 11));
    try store.updateOpStep(&db, "op_rs_dfa", .cursor_next_pinned, null, 12);
    try std.testing.expectError(error.InvalidStateTransition, store.updateOpStep(&db, "op_rs_dfa", .cursor_pinned_direct, null, 13));
    try store.finishOp(&db, "op_rs_dfa", .needs_doctor, "paused", 14);
    try std.testing.expectError(error.InvalidStateTransition, store.updateOpStep(&db, "op_rs_dfa", .cursor_committed, null, 15));
    try store.markOpStatus(&db, "op_rs_dfa", .needs_doctor, "still waiting", 16);
    try store.finishOp(&db, "op_rs_dfa", .committed, null, 17);
    try std.testing.expectError(error.InvalidStateTransition, store.finishOp(&db, "op_rs_dfa", .aborted, "nope", 18));
    try std.testing.expectError(error.InvalidStateTransition, store.markOpStatus(&db, "op_rs_dfa", .aborted, "nope", 19));
}

test "store paired invariants reject non-40-hex SHAs and path-containing host owner tokens" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "ws_inv", "ws-inv", .creating, 0);

    const valid_sha = "1" ** 40;
    try std.testing.expectError(error.InvariantViolation, store.updateWorkspaceReady(&db, "ws_inv", "badsha", valid_sha, null, null, false, .clean, 10));
    try std.testing.expectError(error.InvariantViolation, store.updateWorkspaceReady(&db, "ws_inv", valid_sha, valid_sha, "short", null, false, .clean, 10));
    try std.testing.expectError(error.InvariantViolation, store.updateWorkspaceCursor(&db, "ws_inv", "not-a-sha", false, 10));

    var rdb = try Db.openMemory();
    defer rdb.close();
    try rdb.initHostResourcesSchema();
    const items = [_]core.SlotPoolItem{.{ .scalar = "val0" }};
    try std.testing.expectError(error.InvariantViolation, store.claimHostPoolItem(gpa, &rdb, "p", "slot_a", &items, "/Users/me/repo", 10));
    try std.testing.expectError(error.InvariantViolation, store.claimHostPoolItem(gpa, &rdb, "p", "bad/slot", &items, "tok_ok", 10));
    try std.testing.expectError(error.InvariantViolation, store.claimHostPorts(gpa, &rdb, "tok\\bad", "__ports__", "PORT", 1, 20000, 20010, 10));
    try std.testing.expectError(error.InvariantViolation, store.claimHostPorts(gpa, &rdb, "tok_ok", "__ports__", "bad\\slot", 1, 20000, 20010, 10));
    try std.testing.expectError(error.InvariantViolation, store.releaseAllHostAllocations(&rdb, "a/b"));
}

test "resource ledger migration adds slot_key, scopes multi-slot idempotency, hashes >128B pool keys, and blocks legacy idx_* double-lease" {
    const gpa = std.testing.allocator;

    const alpha_kvs = [_]core.SlotKv{
        .{ .key = "id", .value = "alpha-node" },
        .{ .key = "endpoint", .value = "https://alpha-gpu-runner-internal.example.local:8443" },
        .{ .key = "ssh_key", .value = "/etc/keys/ed25519_runner_alpha_shard_01_very_long_path" },
    };
    const zero_kvs = [_]core.SlotKv{
        .{ .key = "id", .value = "zero-node" },
        .{ .key = "endpoint", .value = "https://zero-gpu-runner-internal.example.local:8443" },
        .{ .key = "ssh_key", .value = "/etc/keys/ed25519_runner_zero_shard_00_very_long_path" },
    };
    const beta_kvs = [_]core.SlotKv{
        .{ .key = "id", .value = "beta-node" },
        .{ .key = "endpoint", .value = "https://beta-gpu-runner-internal.example.local:8443" },
        .{ .key = "ssh_key", .value = "/etc/keys/ed25519_runner_beta_shard_02_very_long_path" },
    };
    const item_alpha: core.SlotPoolItem = .{ .map = &alpha_kvs };
    const item_zero: core.SlotPoolItem = .{ .map = &zero_kvs };
    const item_beta: core.SlotPoolItem = .{ .map = &beta_kvs };

    const alpha_json = try store.serializePoolItem(gpa, item_alpha);
    defer gpa.free(alpha_json);
    try std.testing.expect(alpha_json.len > 128);

    // 1. Pre-migration uv=1 host resources.db lacking slot_key column with a legacy idx_0 row.
    var rdb = try Db.openMemory();
    defer rdb.close();
    try rdb.exec(
        \\CREATE TABLE build_slot_leases (slot_id INTEGER PRIMARY KEY AUTOINCREMENT, holder_pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL, jobs_granted INTEGER NOT NULL, mem_budget_mb INTEGER NOT NULL, acquired_at_ms INTEGER NOT NULL, heartbeat_at_ms INTEGER NOT NULL);
        \\CREATE TABLE host_resource_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, owner_token TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
        \\PRAGMA user_version = 1;
    );
    {
        var ins = try rdb.prepare("INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, allocated_at_ms) VALUES ('runners', 'idx_0', ?, 'tok_legacy', 1);");
        defer ins.deinit();
        try ins.bindText(1, alpha_json);
        try ins.execDone();
    }
    try rdb.initHostResourcesSchema();
    try std.testing.expectEqual(@as(i64, 1), try rdb.getUserVersion());
    try std.testing.expect(try rdb.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key"));

    const prepended_items = [_]core.SlotPoolItem{ item_zero, item_alpha, item_beta };
    const c1 = try store.claimHostPoolItem(gpa, &rdb, "runners", "runner_a", &prepended_items, "tok_2", 10);
    defer store.freePoolItem(gpa, c1);
    try std.testing.expectEqualStrings("zero-node", c1.map[0].value);

    // Idempotent retry on same (owner_token, slot_key) returns zero-node.
    const c1_retry = try store.claimHostPoolItem(gpa, &rdb, "runners", "runner_a", &prepended_items, "tok_2", 11);
    defer store.freePoolItem(gpa, c1_retry);
    try std.testing.expectEqualStrings("zero-node", c1_retry.map[0].value);

    // Second slot on same pool for same owner_token skips zero-node (sha256 key) AND alpha-node (legacy idx_0 value_json match) -> gets beta-node!
    const c2 = try store.claimHostPoolItem(gpa, &rdb, "runners", "runner_b", &prepended_items, "tok_2", 12);
    defer store.freePoolItem(gpa, c2);
    try std.testing.expectEqualStrings("beta-node", c2.map[0].value);

    // Verify 71-byte sha256:<64hex> item_key stored on disk.
    const stored_key = (try rdb.queryTextAlloc(gpa, "SELECT item_key FROM host_resource_allocations WHERE owner_token = 'tok_2' AND slot_key = 'runner_a';")).?;
    defer gpa.free(stored_key);
    try std.testing.expectEqual(@as(usize, 71), stored_key.len);
    try std.testing.expect(std.mem.startsWith(u8, stored_key, "sha256:"));

    try std.testing.expectError(error.SlotResourceExhausted, store.claimHostPoolItem(gpa, &rdb, "runners", "runner_c", &prepended_items, "tok_2", 13));
    try std.testing.expectEqual(@as(u64, 2), try store.releaseAllHostAllocations(&rdb, "tok_2"));
    try std.testing.expectEqual(@as(i64, 1), try rdb.queryInt("SELECT COUNT(*) FROM host_resource_allocations WHERE owner_token = 'tok_legacy';"));

    // 2. deleteAbortedCreatingWorkspace and deleteCorruptedGhostWorkspace CAS guards.
    var sdb = try Db.openMemory();
    defer sdb.close();
    const repo_id = try setupMatrixRepo(&sdb);
    try insertWsInState(&sdb, &repo_id, "ws_ab", "ab", .creating, 0);
    try insertWsInState(&sdb, &repo_id, "ws_gh", "gh", .corrupted, 1);
    try insertWsInState(&sdb, &repo_id, "ws_rd", "rd", .ready, 2);

    try std.testing.expectError(error.StateConflict, store.deleteAbortedCreatingWorkspace(&sdb, "ws_rd"));
    try std.testing.expectError(error.StateConflict, store.deleteCorruptedGhostWorkspace(&sdb, "ws_rd"));
    try store.deleteAbortedCreatingWorkspace(&sdb, "ws_ab");
    try store.deleteCorruptedGhostWorkspace(&sdb, "ws_gh");
    try std.testing.expectEqual(@as(i64, 0), try sdb.queryInt("SELECT COUNT(*) FROM deleted_workspaces;"));
    try std.testing.expectEqual(@as(i64, 1), try sdb.queryInt("SELECT COUNT(*) FROM workspaces;"));
}

test "v2.0.2 pre-slot_key read-only open creates zero sidecars/migrations, NodeLock read-only probe creates zero files, hydrateWorkspacePaths guards nested --ws-root, and IPv6 [::1] port probe blocks in-use ports" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    // 1. Real on-disk v2.0.2 state.db (uv=5 WITHOUT slot_key or resource_locks) opened via openFileReadOnlyAuto + validateSchemaV2ReadOnly.
    const db_dir = try std.Io.Dir.path.join(gpa, &.{ root, "v202_db" });
    defer gpa.free(db_dir);
    try std.Io.Dir.cwd().createDirPath(io, db_dir);
    const db_plain = try std.Io.Dir.path.join(gpa, &.{ db_dir, "state.db" });
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    {
        var wdb = try Db.openFile(db_z);
        defer wdb.close();
        try wdb.exec(
            \\CREATE TABLE repos (repo_id TEXT PRIMARY KEY, host_root_path TEXT NOT NULL, git_dir_path TEXT NOT NULL, ws_root_path TEXT NOT NULL, fs_type TEXT NOT NULL, cow_capability TEXT NOT NULL, default_adapters_json TEXT NOT NULL DEFAULT '[]', default_excludes_json TEXT NOT NULL DEFAULT '[]', created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL);
            \\CREATE TABLE workspaces (node_id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, name TEXT NOT NULL, state TEXT NOT NULL, backend_used TEXT NOT NULL, work_path TEXT NOT NULL, ephemeral_root_path TEXT, index_path TEXT NOT NULL, base_commit_sha TEXT NOT NULL DEFAULT '', cursor_commit_sha TEXT NOT NULL DEFAULT '', public_base_sha TEXT, next_seq INTEGER NOT NULL DEFAULT 1, origin_commit_sha TEXT, origin_kind TEXT NOT NULL DEFAULT 'host', origin_source_node_id TEXT, origin_source_name TEXT, born_dirty INTEGER NOT NULL DEFAULT 0, host_dirty_state TEXT NOT NULL DEFAULT 'clean', last_export_ref TEXT, last_export_sha TEXT, last_export_tree_sha TEXT, build_generation INTEGER NOT NULL DEFAULT 0, slot INTEGER, host_alloc_token TEXT, slot_values_json TEXT NOT NULL DEFAULT '{}', created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
            \\CREATE TABLE snapshot_cache (commit_sha TEXT PRIMARY KEY);
            \\CREATE TABLE deleted_workspaces (node_id TEXT PRIMARY KEY);
            \\CREATE TABLE node_policy_map (node_id TEXT NOT NULL, rel_path TEXT NOT NULL, PRIMARY KEY (node_id, rel_path));
            \\CREATE TABLE node_seed_entries (node_id TEXT NOT NULL, rel_path TEXT NOT NULL, PRIMARY KEY (node_id, rel_path));
            \\CREATE TABLE op_journal (op_id TEXT PRIMARY KEY);
            \\CREATE TABLE build_slot_leases (slot_id INTEGER PRIMARY KEY AUTOINCREMENT, holder_pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL, jobs_granted INTEGER NOT NULL, mem_budget_mb INTEGER NOT NULL, acquired_at_ms INTEGER NOT NULL, heartbeat_at_ms INTEGER NOT NULL);
            \\CREATE TABLE project_slot_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, node_id TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
            \\CREATE TABLE host_resource_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, owner_token TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
            \\PRAGMA user_version = 5;
            \\PRAGMA wal_checkpoint(TRUNCATE);
        );
    }
    const wal_p = try std.fmt.allocPrint(gpa, "{s}-wal", .{db_plain});
    defer gpa.free(wal_p);
    const shm_p = try std.fmt.allocPrint(gpa, "{s}-shm", .{db_plain});
    defer gpa.free(shm_p);
    std.Io.Dir.cwd().deleteFile(io, wal_p) catch {};
    std.Io.Dir.cwd().deleteFile(io, shm_p) catch {};

    {
        var ro = try Db.openFileReadOnlyAuto(gpa, io, db_z, db_plain, true);
        defer ro.db.close();
        try std.testing.expect(!ro.degraded_immutable);
        try ro.db.validateSchemaV2ReadOnly();
        try std.testing.expect(!(try ro.db.hasColumn("PRAGMA table_info(project_slot_allocations);", "slot_key")));
        try std.testing.expect(!(try ro.db.hasTable("resource_locks")));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, wal_p, .{}));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, shm_p, .{}));
    }

    // Live non-`--dry-run` `openFileReadOnlyAuto(..., false)` on a writable dir with no initial `-wal`
    // MUST use standard WAL-locking `openFileReadOnly` (NOT `immutable=1`) so concurrent writer WAL
    // commits made AFTER the reader opened are visible and never clobber B-tree pages under the reader!
    {
        var live_ro = try Db.openFileReadOnlyAuto(gpa, io, db_z, db_plain, false);
        defer live_ro.db.close();
        try std.testing.expect(!live_ro.degraded_immutable);
        try std.testing.expectEqual(@as(i64, 0), try live_ro.db.queryInt("SELECT COUNT(*) FROM host_resource_allocations;"));

        var concurrent_writer = try Db.openFile(db_z);
        defer concurrent_writer.close();
        try concurrent_writer.exec("INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, allocated_at_ms) VALUES ('__ports__', '29999', '{\"port\":29999}', 'tok_live_wal', 1);");

        // `live_ro` (opened BEFORE `-wal` was recreated by `concurrent_writer`) MUST observe the WAL commit!
        try std.testing.expectEqual(@as(i64, 1), try live_ro.db.queryInt("SELECT COUNT(*) FROM host_resource_allocations;"));
        try concurrent_writer.exec("DELETE FROM host_resource_allocations WHERE owner_token = 'tok_live_wal'; PRAGMA wal_checkpoint(TRUNCATE);");
    }
    std.Io.Dir.cwd().deleteFile(io, wal_p) catch {};
    std.Io.Dir.cwd().deleteFile(io, shm_p) catch {};

    if (@hasDecl(std.c, "chmod") and (!@hasDecl(std.c, "geteuid") or std.c.geteuid() != 0)) {
        const db_dir_z = try gpa.dupeZ(u8, db_dir);
        defer gpa.free(db_dir_z);
        try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(db_dir_z.ptr, 0o555));
        defer _ = std.c.chmod(db_dir_z.ptr, 0o755);

        var ro_deg = try Db.openFileReadOnlyAuto(gpa, io, db_z, db_plain, false);
        defer ro_deg.db.close();
        try std.testing.expect(ro_deg.degraded_immutable);
        try ro_deg.db.validateSchemaV2ReadOnly();
    }

    // 2. NodeLock read-only probes never create locks/nodes or .lock files, and detect active contention.
    const ghost_locks = try std.Io.Dir.path.join(gpa, &.{ root, "ghost_locks" });
    defer gpa.free(ghost_locks);
    try std.testing.expect(!store.NodeLock.isLockedByAnotherReadOnly(io, ghost_locks, "ws_absent"));
    try std.testing.expect((try store.NodeLock.tryAcquireExisting(io, ghost_locks, "ws_absent")) == .missing_unlocked);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, ghost_locks, .{}));

    const real_locks = try std.Io.Dir.path.join(gpa, &.{ root, "real_locks" });
    defer gpa.free(real_locks);
    {
        var held = try store.NodeLock.acquire(io, real_locks, "ws_busy");
        defer held.release();
        try std.testing.expect(store.NodeLock.isLockedByAnotherReadOnly(io, real_locks, "ws_busy"));
        try std.testing.expect((try store.NodeLock.tryAcquireExisting(io, real_locks, "ws_busy")) == .contended);
    }
    try std.testing.expect(!store.NodeLock.isLockedByAnotherReadOnly(io, real_locks, "ws_busy"));

    // 3. hydrateWorkspacePaths relocates legacy absolute in-store paths while keeping nested external --ws-root paths untouched.
    {
        var ws_in: store.WorkspaceRecord = .{
            .node_id = try gpa.dupe(u8, "ws_inner01"),
            .repo_id = try gpa.dupe(u8, "repo_1"),
            .name = try gpa.dupe(u8, "w1"),
            .state = .ready,
            .backend_used = .apfs_clonefile,
            .work_path = try gpa.dupe(u8, "/old/repo/.metafs/nodes/ws_inner01/work"),
            .ephemeral_root_path = try gpa.dupe(u8, "/old/repo/.metafs/ephemeral/ws_inner01"),
            .index_path = try gpa.dupe(u8, "/old/repo/.metafs/nodes/ws_inner01/index"),
            .base_commit_sha = try gpa.dupe(u8, ""),
            .cursor_commit_sha = try gpa.dupe(u8, ""),
            .public_base_sha = null,
            .next_seq = 1,
            .origin_commit_sha = null,
            .origin_kind = .host,
            .origin_source_node_id = null,
            .origin_source_name = null,
            .born_dirty = false,
            .host_dirty_state = .clean,
            .last_export_ref = null,
            .last_export_sha = null,
            .last_export_tree_sha = null,
            .build_generation = 0,
            .slot = 0,
            .host_alloc_token = null,
            .slot_values_json = try gpa.dupe(u8, "{}"),
            .created_at_ms = 1,
            .updated_at_ms = 1,
            .metadata_json = try gpa.dupe(u8, "{}"),
        };
        defer ws_in.deinit(gpa);
        try store.hydrateWorkspacePaths(gpa, "/new/repo/.metafs", &ws_in);
        try std.testing.expectEqualStrings("/new/repo/.metafs/nodes/ws_inner01/work", ws_in.work_path);
        try std.testing.expectEqualStrings("/new/repo/.metafs/nodes/ws_inner01/index", ws_in.index_path);
        try std.testing.expectEqualStrings("/new/repo/.metafs/ephemeral/ws_inner01", ws_in.ephemeral_root_path.?);

        const ext_nested = "/outer/.metafs/nodes/ws_outer99/work/.zig-cache/tmp/ext_ws/ws_inner01/work";
        gpa.free(ws_in.work_path);
        ws_in.work_path = try gpa.dupe(u8, ext_nested);
        try store.hydrateWorkspacePaths(gpa, "/new/repo/.metafs", &ws_in);
        try std.testing.expectEqualStrings(ext_nested, ws_in.work_path);
    }

    // 4. IPv6 [::1] IPV6_V6ONLY=1 listener is detected by isLoopbackPortFree and skipped by claimHostPorts.
    const posix = std.posix;
    const v6_rc = posix.system.socket(posix.AF.INET6, posix.SOCK.STREAM, 0);
    if (posix.errno(v6_rc) == .SUCCESS) {
        const v6_fd: posix.fd_t = @intCast(v6_rc);
        defer _ = posix.system.close(v6_fd);
        const opt_v6only: ?u32 = if (@import("builtin").os.tag.isDarwin()) 27 else if (@import("builtin").os.tag == .linux) 26 else null;
        if (opt_v6only) |opt| {
            const one: c_int = 1;
            _ = posix.system.setsockopt(v6_fd, posix.IPPROTO.IPV6, opt, @ptrCast(&one), @sizeOf(c_int));
        }
        var in6 = [_]u8{0} ** 16;
        in6[15] = 1;
        var bind_addr: posix.sockaddr.in6 = .{
            .port = 0,
            .flowinfo = 0,
            .addr = in6,
            .scope_id = 0,
        };
        if (posix.errno(posix.system.bind(v6_fd, @ptrCast(&bind_addr), @sizeOf(posix.sockaddr.in6))) == .SUCCESS and
            posix.errno(posix.system.listen(v6_fd, 1)) == .SUCCESS)
        {
            var addr_len: posix.socklen_t = @sizeOf(posix.sockaddr.in6);
            try std.testing.expectEqual(posix.E.SUCCESS, posix.errno(posix.system.getsockname(v6_fd, @ptrCast(&bind_addr), &addr_len)));
            const v6_port = std.mem.bigToNative(u16, bind_addr.port);
            if (v6_port >= 1024 and v6_port < 65530) {
                try std.testing.expect(!store.isLoopbackPortFree(v6_port));
                var rdb = try Db.openMemory();
                defer rdb.close();
                try rdb.initHostResourcesSchema();
                const claimed = try store.claimHostPorts(gpa, &rdb, "tok_v6", "__ports__", "api", 1, v6_port, v6_port + 4, 10);
                defer gpa.free(claimed);
                try std.testing.expect(claimed[0] != v6_port);
            }
        }
    }
}

test "cgroup v2 pure parsers, HostEnvelope, static ceiling vs low-RAM circuit breaker, and domain_id isolation" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Pure cgroup v2 parser helpers (exercised on both macOS and Linux).
    try std.testing.expectEqualStrings(
        "kubepods.slice/pod123/ctr_abc",
        store.parseCgroupSelfRelPath("1:name=systemd:/\n0::/kubepods.slice/pod123/ctr_abc\n").?,
    );
    try std.testing.expectEqualStrings("", store.parseCgroupSelfRelPath("0::/\r\n").?);
    try std.testing.expect(store.parseCgroupSelfRelPath("1:cpu:/docker/abc\n") == null);
    try std.testing.expect(store.parseCgroupSelfRelPath("0::/kubepods/../escape\n") == null);

    try std.testing.expect(store.parseCgroupCpuMax("max 100000\n") == null);
    try std.testing.expectEqual(@as(?u32, 2), store.parseCgroupCpuMax("200000 100000\n"));
    try std.testing.expectEqual(@as(?u32, 3), store.parseCgroupCpuMax("250000 100000\n"));
    try std.testing.expectEqual(@as(?u32, 1), store.parseCgroupCpuMax("50000 100000\n"));
    try std.testing.expect(store.parseCgroupCpuMax("0 100000") == null);
    try std.testing.expect(store.parseCgroupCpuMax("100000 0") == null);

    try std.testing.expect(store.parseCgroupMemoryMax("max\n") == null);
    try std.testing.expectEqual(@as(?u64, 4_294_967_296), store.parseCgroupMemoryMax("4294967296\n"));
    try std.testing.expect(store.parseCgroupMemoryMax("9223372036854771712\n") == null);

    const mem_stat = "anon 104857600\nfile 524288000\ninactive_file 419430400\nactive_file 104857600\n";
    try std.testing.expectEqual(@as(?u64, 419_430_400), store.parseCgroupInactiveFileBytes(mem_stat));

    const mem_events = "low 0\nhigh 0\nmax 9\noom 12\noom_kill 7\noom_group_kill 1\n";
    try std.testing.expectEqual(@as(?u64, 7), store.parseCgroupOomKills(mem_events));

    const psi = "some avg10=14.25 avg60=3.10 avg300=0.50 total=999\nfull avg10=1.50 avg60=0.10 avg300=0.00 total=12\n";
    try std.testing.expectApproxEqAbs(@as(f32, 14.25), store.parsePsiSomeAvg10(psi).?, 0.001);

    const env = store.probeHostEnvelope();
    try std.testing.expect(env.effective_cpus >= 1);
    try std.testing.expect(env.max_ram_mb >= 1);
    try std.testing.expect(env.avail_ram_mb <= env.max_ram_mb);
    _ = store.probeContainerOomKills();

    const dom1 = store.currentKernelDomainId();
    const dom2 = store.currentKernelDomainId();
    try std.testing.expect(dom1.len > 0 and dom1.len <= 96);
    try std.testing.expectEqualStrings(dom1, dom2);

    // 2. domain_id partitioning across containers + raw-SQL `domain_id = ''` visibility + unmigrated v2.0.2 read-only compatibility.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const locks_dir = try std.Io.Dir.path.join(gpa, &.{ root, "dom_locks" });
    defer gpa.free(locks_dir);

    var db = try Db.openMemory();
    defer db.close();
    try db.initHostResourcesSchema();

    // Insert dead-PID rows belonging to ANOTHER container domain (`other-boot:4242`) that would otherwise saturate max_jobs=2 & lock `gpu` cap=1.
    try db.exec(
        \\INSERT INTO build_slot_leases (owner_token, holder_pid, pid_start_time_ms, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode, domain_id)
        \\VALUES ('tok_other_ctr', 999999991, 1000, 2, 1800, 1, 1, 'pooled', 'other-boot:4242');
        \\INSERT INTO resource_locks (resource_name, count_granted, capacity_hint, owner_token, holder_pid, pid_start_time_ms, acquired_at_ms, heartbeat_at_ms, domain_id)
        \\VALUES ('gpu', 1, 1, 'tok_other_ctr', 999999991, 1000, 1, 1, 'other-boot:4242');
    );

    // Foreign-domain rows must NEVER be falsely reclaimed, listed, or counted against local capacity!
    try std.testing.expectEqual(@as(u64, 0), try store.reclaimDeadBuildSlotsLocked(gpa, io, &db, locks_dir));
    try std.testing.expectEqual(@as(u64, 0), try store.reclaimDeadResourceLocksLocked(gpa, io, &db, locks_dir));
    try std.testing.expect(!(try store.hasActiveResourceLocks(&db, "tok_other_ctr")));

    var acq = try store.acquireBuildSlotAndLocks(gpa, io, &db, locks_dir, .{
        .owner_token = "tok_this_ctr",
        .requested_jobs = 2,
        .global_max_jobs_override = 2,
        .locks = &.{.{ .name = "gpu", .count = 1, .capacity = 1 }},
        .timeout_ms = 50,
        .lock_timeout_ms = 50,
    });
    defer acq.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), acq.slot.?.jobs_granted);

    const visible_slots = try store.listActiveBuildSlots(gpa, &db);
    defer store.freeRecords(store.BuildSlotLeaseRecord, gpa, visible_slots);
    try std.testing.expectEqual(@as(usize, 1), visible_slots.len);
    try std.testing.expectEqualStrings(dom1, visible_slots[0].domain_id);

    const visible_locks = try store.listActiveResourceLocks(gpa, &db);
    defer store.freeRecords(store.ResourceLockRecord, gpa, visible_locks);
    try std.testing.expectEqual(@as(usize, 1), visible_locks.len);
    try std.testing.expectEqualStrings(dom1, visible_locks[0].domain_id);

    try store.releaseResourceLocks(io, &db, locks_dir, acq.lock_ids);
    try store.releaseBuildSlot(io, &db, locks_dir, acq.slot.?.slot_id);

    // Foreign container rows are STILL intact in SQLite after local acquire + reclaim + release!
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM build_slot_leases WHERE domain_id = 'other-boot:4242';"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM resource_locks WHERE domain_id = 'other-boot:4242';"));

    // Raw-SQL test rows (`domain_id = ''`) remain visible and reclaimable in the current domain.
    try db.exec("INSERT INTO build_slot_leases (owner_token, holder_pid, pid_start_time_ms, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms) VALUES ('tok_raw_empty', 999999992, 1000, 1, 900, 1, 1);");
    try std.testing.expectEqual(@as(u64, 1), try store.reclaimDeadBuildSlotsLocked(gpa, io, &db, locks_dir));

    // Unmigrated v2.0.2 read-only `resources.db` lacking `domain_id` on `resource_locks` and `build_slot_leases`.
    const v202_res_z = try std.Io.Dir.path.joinZ(gpa, &.{ root, "v202_res.db" });
    defer gpa.free(v202_res_z);
    {
        var w = try Db.openFile(v202_res_z);
        defer w.close();
        try w.exec(
            \\CREATE TABLE build_slot_leases (slot_id INTEGER PRIMARY KEY AUTOINCREMENT, owner_token TEXT, holder_pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL, holder_pgid INTEGER NOT NULL DEFAULT 0, pgid_start_time_ms INTEGER NOT NULL DEFAULT 0, jobs_granted INTEGER NOT NULL, mem_budget_mb INTEGER NOT NULL, acquired_at_ms INTEGER NOT NULL, heartbeat_at_ms INTEGER NOT NULL, lease_mode TEXT NOT NULL DEFAULT 'pooled');
            \\CREATE TABLE resource_locks (lock_id INTEGER PRIMARY KEY AUTOINCREMENT, resource_name TEXT NOT NULL, count_granted INTEGER NOT NULL, capacity_hint INTEGER NOT NULL, owner_token TEXT, holder_pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL, holder_pgid INTEGER NOT NULL DEFAULT 0, pgid_start_time_ms INTEGER NOT NULL DEFAULT 0, acquired_at_ms INTEGER NOT NULL, heartbeat_at_ms INTEGER NOT NULL);
            \\INSERT INTO build_slot_leases (owner_token, holder_pid, pid_start_time_ms, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms) VALUES ('tok_v202', 1, 0, 2, 1800, 10, 10);
            \\INSERT INTO resource_locks (resource_name, count_granted, capacity_hint, owner_token, holder_pid, pid_start_time_ms, acquired_at_ms, heartbeat_at_ms) VALUES ('db', 1, 1, 'tok_v202', 1, 0, 10, 10);
            \\PRAGMA user_version = 1;
        );
    }
    {
        var ro = try Db.openFileReadOnly(v202_res_z);
        defer ro.close();
        const s_ro = try store.listActiveBuildSlotsReadOnly(gpa, &ro);
        defer store.freeRecords(store.BuildSlotLeaseRecord, gpa, s_ro);
        try std.testing.expectEqual(@as(usize, 1), s_ro.len);
        try std.testing.expectEqualStrings("", s_ro[0].domain_id);

        const l_ro = try store.listActiveResourceLocksReadOnly(gpa, &ro);
        defer store.freeRecords(store.ResourceLockRecord, gpa, l_ro);
        try std.testing.expectEqual(@as(usize, 1), l_ro.len);
        try std.testing.expectEqualStrings("", l_ro[0].domain_id);
    }
}

test "Step ledger: redaction, cmd_id, 500-row digest-preserving prune, snap bridge, dead-PID lost resolution, multi-hop lineage, and orphan GC" {
    const gpa = std.testing.allocator;

    // 1. sanitizeCommandPreview & computeCommandId.
    const prev1 = try store.sanitizeCommandPreview(gpa, &.{ "env", "API_TOKEN=super_secret", "FOO_2=bar", "zig", "build", "-Dflag=keep_me" });
    defer gpa.free(prev1);
    try std.testing.expectEqualStrings("env API_TOKEN=*** FOO_2=*** zig build -Dflag=keep_me", prev1);

    const long_arg = "a" ** 300;
    const prev_long = try store.sanitizeCommandPreview(gpa, &.{ "SECRET=hide", "echo", long_arg });
    defer gpa.free(prev_long);
    try std.testing.expectEqual(@as(usize, 240), prev_long.len);
    try std.testing.expect(std.mem.startsWith(u8, prev_long, "SECRET=*** echo aaaa"));

    const id1 = store.computeCommandId(&.{ "KEY=a", "cargo", "test" });
    const id2 = store.computeCommandId(&.{ "KEY=b", "cargo", "test" });
    const id_boundary_a = store.computeCommandId(&.{ "a b", "c" });
    const id_boundary_b = store.computeCommandId(&.{ "a", "b c" });
    try std.testing.expect(!std.mem.eql(u8, &id1, &id2));
    try std.testing.expect(!std.mem.eql(u8, &id_boundary_a, &id_boundary_b));

    // 2. Step lifecycle, observed steps across `snap` bridge, and dead-PID `.running` -> `.lost`.
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "ws_root", "root", .ready, 0);
    try insertWsInState(&db, &repo_id, "ws_child", "child", .ready, 1);

    try store.recordCompletedStep(&db, .{
        .step_id = "st_r_create",
        .repo_id = &repo_id,
        .node_id = "ws_root",
        .act = .create,
        .after_digest = sha_a,
        .snapshot_sha = sha_a,
        .seed_ms = 3,
        .seed_json = "{\"warm\":\"hit\"}",
        .started_at_ms = 100,
        .ended_at_ms = 105,
    });

    // Green non-mutating exec on dirty state, followed by mutating exec (excluded), crashed exec (.lost), live running exec, and snap!
    const dirty_d = "dirty:0123456789abcdef0123456789abcdef01";
    try store.beginExecStep(&db, .{
        .step_id = "st_r_green",
        .repo_id = &repo_id,
        .node_id = "ws_root",
        .origin_step_id = "st_r_create",
        .before_digest = dirty_d,
        .cmd_preview = "zig build test",
        .cmd_id = &id1,
        .jobs_granted = 4,
        .wait_ms = 2,
        .started_at_ms = 200,
    });
    try store.finishExecStep(&db, .{
        .step_id = "st_r_green",
        .after_digest = dirty_d,
        .exit_code = 0,
        .run_ms = 150,
        .cpu_ms = 420,
        .max_proc_rss_mb = 128,
        .oom_kills_during = 0,
        .ended_at_ms = 350,
    });
    try std.testing.expectError(error.StateConflict, store.finishExecStep(&db, .{ .step_id = "st_r_green", .ended_at_ms = 351 }));

    // Mutating exec (`before_digest != after_digest`) must NOT count as observing `dirty_d`.
    try store.recordCompletedStep(&db, .{
        .step_id = "st_r_mut",
        .repo_id = &repo_id,
        .node_id = "ws_root",
        .act = .exec,
        .before_digest = sha_a,
        .after_digest = dirty_d,
        .exit_code = 0,
        .started_at_ms = 150,
        .ended_at_ms = 160,
    });

    // Crashed running exec with dead PID -> resolved to `.lost`.
    try store.beginExecStep(&db, .{
        .step_id = "st_r_crashed",
        .repo_id = &repo_id,
        .node_id = "ws_root",
        .holder_pid = 999_999_993,
        .pid_start_time_ms = 1000,
        .before_digest = dirty_d,
        .cmd_preview = "cargo test",
        .started_at_ms = 360,
    });

    // Snap transitions `dirty_d` -> `sha_b`.
    try store.recordCompletedStep(&db, .{
        .step_id = "st_r_snap1",
        .repo_id = &repo_id,
        .node_id = "ws_root",
        .act = .snap,
        .before_digest = dirty_d,
        .after_digest = sha_b,
        .snapshot_sha = sha_b,
        .started_at_ms = 400,
        .ended_at_ms = 405,
    });

    // Post-fork step on `ws_root` (must NOT appear in `ws_child` lineage forked at `st_r_snap1`!).
    try store.recordCompletedStep(&db, .{
        .step_id = "st_r_postfork",
        .repo_id = &repo_id,
        .node_id = "ws_root",
        .act = .@"export",
        .before_digest = sha_b,
        .after_digest = sha_b,
        .started_at_ms = 900,
        .ended_at_ms = 905,
    });

    const obs = try store.listObservedStepsForDigest(gpa, &db, "ws_root", sha_b);
    defer store.freeRecords(store.StepRecord, gpa, obs);
    try std.testing.expectEqual(@as(usize, 2), obs.len);
    try std.testing.expectEqualStrings("st_r_crashed", obs[0].step_id);
    try std.testing.expectEqual(store.StepStatus.lost, obs[0].status);
    try std.testing.expectEqualStrings("st_r_green", obs[1].step_id);
    try std.testing.expectEqual(store.StepStatus.done, obs[1].status);
    try std.testing.expectEqual(@as(?i64, 0), obs[1].exit_code);

    // 3. Causal lineage across `origin_step_id` + cycle / 32-hop depth guard.
    try store.recordCompletedStep(&db, .{
        .step_id = "st_c_create",
        .repo_id = &repo_id,
        .node_id = "ws_child",
        .origin_step_id = "st_r_snap1",
        .act = .create,
        .after_digest = sha_b,
        .started_at_ms = 500,
        .ended_at_ms = 502,
    });
    try store.recordCompletedStep(&db, .{
        .step_id = "st_c_restore",
        .repo_id = &repo_id,
        .node_id = "ws_child",
        .origin_step_id = "st_c_create",
        .act = .restore,
        .before_digest = sha_b,
        .after_digest = sha_a,
        .started_at_ms = 600,
        .ended_at_ms = 605,
    });

    const latest_c = (try store.latestStepIdForNode(gpa, &db, "ws_child")).?;
    defer gpa.free(latest_c);
    try std.testing.expectEqualStrings("st_c_restore", latest_c);

    const lineage = try store.traceLineageSteps(gpa, &db, "ws_child", 20);
    defer store.freeRecords(store.StepRecord, gpa, lineage);
    try std.testing.expectEqual(@as(usize, 7), lineage.len);
    try std.testing.expectEqualStrings("st_c_restore", lineage[0].step_id);
    try std.testing.expectEqualStrings("st_c_create", lineage[1].step_id);
    try std.testing.expectEqualStrings("st_r_snap1", lineage[2].step_id);
    try std.testing.expectEqualStrings("st_r_create", lineage[6].step_id);
    for (lineage) |sr| try std.testing.expect(!std.mem.eql(u8, sr.step_id, "st_r_postfork"));

    // Adversarial cycle (`ws_cyc_a <-> ws_cyc_b`) and 40-hop chain (> 32 guard).
    try store.recordCompletedStep(&db, .{ .step_id = "cyc_a", .repo_id = &repo_id, .node_id = "ws_cyc_a", .origin_step_id = "cyc_b", .act = .create, .started_at_ms = 10 });
    try store.recordCompletedStep(&db, .{ .step_id = "cyc_b", .repo_id = &repo_id, .node_id = "ws_cyc_b", .origin_step_id = "cyc_a", .act = .create, .started_at_ms = 20 });
    const cyc_lin = try store.traceLineageSteps(gpa, &db, "ws_cyc_a", 50);
    defer store.freeRecords(store.StepRecord, gpa, cyc_lin);
    try std.testing.expectEqual(@as(usize, 2), cyc_lin.len);

    var prev_step_buf: [32]u8 = undefined;
    var prev_step: ?[]const u8 = null;
    for (0..36) |hop| {
        var sid_buf: [32]u8 = undefined;
        var nid_buf: [32]u8 = undefined;
        const sid = try std.fmt.bufPrint(&sid_buf, "st_hop_{d}", .{hop});
        const nid = try std.fmt.bufPrint(&nid_buf, "ws_hop_{d}", .{hop});
        try store.recordCompletedStep(&db, .{
            .step_id = sid,
            .repo_id = &repo_id,
            .node_id = nid,
            .origin_step_id = prev_step,
            .act = .create,
            .started_at_ms = @intCast(1000 + hop),
        });
        @memcpy(prev_step_buf[0..sid.len], sid);
        prev_step = prev_step_buf[0..sid.len];
    }
    const deep_lin = try store.traceLineageSteps(gpa, &db, "ws_hop_35", 100);
    defer store.freeRecords(store.StepRecord, gpa, deep_lin);
    try std.testing.expectEqual(@as(usize, 32), deep_lin.len);

    // 4. `finishExecStep` auto-prunes beyond 500 finished exec rows while preserving latest `exit_code == 0` per distinct `after_digest` and active `running` rows!
    try insertWsInState(&db, &repo_id, "ws_prune", "prune", .ready, 2);
    // Oldest #0: unique green digest -> MUST survive beyond newest 500!
    try store.recordCompletedStep(&db, .{ .step_id = "st_p_green_uniq", .repo_id = &repo_id, .node_id = "ws_prune", .act = .exec, .after_digest = "d_uniq_green", .exit_code = 0, .started_at_ms = 1, .ended_at_ms = 2 });
    // Oldest #1 and #2: duplicate green digest -> only #2 (`st_p_green_dup_latest`) MUST survive!
    try store.recordCompletedStep(&db, .{ .step_id = "st_p_green_dup_old", .repo_id = &repo_id, .node_id = "ws_prune", .act = .exec, .after_digest = "d_dup_green", .exit_code = 0, .started_at_ms = 3, .ended_at_ms = 4 });
    try store.recordCompletedStep(&db, .{ .step_id = "st_p_green_dup_latest", .repo_id = &repo_id, .node_id = "ws_prune", .act = .exec, .after_digest = "d_dup_green", .exit_code = 0, .started_at_ms = 5, .ended_at_ms = 6 });
    // Oldest #3: failed digest (`exit_code = 1`) -> MUST be pruned!
    try store.recordCompletedStep(&db, .{ .step_id = "st_p_red_old", .repo_id = &repo_id, .node_id = "ws_prune", .act = .exec, .after_digest = "d_red_old", .exit_code = 1, .started_at_ms = 7, .ended_at_ms = 8 });
    // Old running row -> MUST survive!
    try store.beginExecStep(&db, .{ .step_id = "st_p_running", .repo_id = &repo_id, .node_id = "ws_prune", .before_digest = sha_a, .started_at_ms = 9 });

    for (0..499) |idx| {
        var sbuf: [32]u8 = undefined;
        const sid = try std.fmt.bufPrint(&sbuf, "st_p_bulk_{d}", .{idx});
        try store.recordCompletedStep(&db, .{ .step_id = sid, .repo_id = &repo_id, .node_id = "ws_prune", .act = .exec, .after_digest = sha_c, .exit_code = 1, .started_at_ms = @intCast(100 + idx), .ended_at_ms = @intCast(101 + idx) });
    }
    // 500th newest finished exec via `beginExecStep` + `finishExecStep` triggers `pruneWorkspaceExecSteps(db, "ws_prune", 500)`.
    try store.beginExecStep(&db, .{ .step_id = "st_p_trigger", .repo_id = &repo_id, .node_id = "ws_prune", .before_digest = sha_c, .started_at_ms = 999 });
    try store.finishExecStep(&db, .{ .step_id = "st_p_trigger", .after_digest = sha_c, .exit_code = 1, .ended_at_ms = 1000 });

    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id = 'st_p_green_uniq';"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id = 'st_p_green_dup_old';"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id = 'st_p_green_dup_latest';"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id = 'st_p_red_old';"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id = 'st_p_running';"));
    // Total on ws_prune: 500 newest finished + 2 protected older green digests + 1 running = 503.
    try std.testing.expectEqual(@as(i64, 503), try db.queryInt("SELECT COUNT(*) FROM steps WHERE node_id = 'ws_prune';"));

    // 5. `purgeOrphanSteps` deletes orphan steps older than cutoff while keeping live workspace steps and newer orphan steps.
    const purged_steps = try store.purgeOrphanSteps(&db, 1020);
    // `cyc_a` (10), `cyc_b` (20), and `ws_hop_0..ws_hop_19` (1000..1019) are orphans (`NOT IN workspaces`) with `started_at_ms < 1020` -> 22 rows purged!
    try std.testing.expectEqual(@as(u64, 22), purged_steps);
    try std.testing.expectEqual(@as(i64, 16), try db.queryInt("SELECT COUNT(*) FROM steps WHERE node_id LIKE 'ws_hop_%';"));
    try std.testing.expectEqual(@as(i64, 503), try db.queryInt("SELECT COUNT(*) FROM steps WHERE node_id = 'ws_prune';"));
}
