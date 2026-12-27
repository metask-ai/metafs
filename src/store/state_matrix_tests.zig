//! Exhaustive state-machine transition, guard, and liveness truth-table tests
//! backing the 3 TLA+ specifications (`specs/tla/*.tla`).
//! Zero leaks enforced under `std.testing.allocator`.

const std = @import("std");
const core = @import("core");
const store = @import("root.zig");

const Db = store.Db;
const Error = store.Error;

fn setupMatrixRepo(db: *Db) Error![16]u8 {
    try db.initSchemaV1();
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
    try store.insertNode(db, .{
        .node_id = "n_root",
        .repo_id = &repo_id,
        .name = "host_root",
        .node_kind = .host_root,
        .depth = 0,
        .state = .ready,
        .backend_used = .host_direct,
        .work_path = "/matrix/repo",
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
    parent_id: []const u8,
    depth: i64,
    origin_ckpt: ?[]const u8,
    active_ckpt: ?[]const u8,
) Error!void {
    try store.insertNode(db, .{
        .node_id = node_id,
        .repo_id = repo_id,
        .name = name,
        .node_kind = .workspace,
        .parent_node_id = parent_id,
        .origin_checkpoint_id = origin_ckpt,
        .depth = depth,
        .state = state,
        .backend_used = .apfs_clonefile,
        .work_path = "/matrix/ws/work",
        .active_checkpoint_id = active_ckpt,
        .created_at_ms = 10,
        .updated_at_ms = 10,
        .pruned_at_ms = if (state == .pruned) 20 else null,
    });
}

test "exhaustive 5x5 SQLite transitionNodeState matrix, pruned_at_ms checks, and CAS conflicts" {
    const gpa = std.testing.allocator;
    const all_states = std.meta.tags(core.NodeState);
    var legal: usize = 0;
    var illegal: usize = 0;

    for (all_states) |from| {
        for (all_states) |to| {
            var db = try Db.openMemory();
            defer db.close();
            const repo_id = try setupMatrixRepo(&db);

            try insertWsInState(&db, &repo_id, "n_cell", "ws-cell", from, "n_root", 1, null, null);

            if (from.canTransitionTo(to)) {
                legal += 1;
                // Wrong pruned_at_ms nullability must be rejected without mutating row.
                const bad_pruned_at: ?i64 = if (to == .pruned) null else 999;
                try std.testing.expectError(
                    error.InvalidInput,
                    store.transitionNodeState(&db, "n_cell", from, to, bad_pruned_at, 50),
                );
                var unchanged = (try store.getNodeById(gpa, &db, "n_cell")).?;
                defer unchanged.deinit(gpa);
                try std.testing.expectEqual(from, unchanged.state);

                // Wrong expected `from_state` on a legal edge must fail CAS with StateConflict.
                const wrong_from: core.NodeState = if (from == .creating) .corrupted else .creating;
                if (wrong_from.canTransitionTo(to)) {
                    try std.testing.expectError(
                        error.StateConflict,
                        store.transitionNodeState(&db, "n_cell", wrong_from, to, if (to == .pruned) 50 else null, 50),
                    );
                }

                // Valid edge succeeds and sets state + pruned_at_ms accurately.
                const good_pruned_at: ?i64 = if (to == .pruned) 50 else null;
                try store.transitionNodeState(&db, "n_cell", from, to, good_pruned_at, 50);
                var updated = (try store.getNodeById(gpa, &db, "n_cell")).?;
                defer updated.deinit(gpa);
                try std.testing.expectEqual(to, updated.state);
                try std.testing.expectEqual(good_pruned_at, updated.pruned_at_ms);

                // Re-running the same transition after state moved must fail CAS with StateConflict.
                try std.testing.expectError(
                    error.StateConflict,
                    store.transitionNodeState(&db, "n_cell", from, to, good_pruned_at, 51),
                );
            } else {
                illegal += 1;
                const pruned_at: ?i64 = if (to == .pruned) 50 else null;
                try std.testing.expectError(
                    error.InvalidStateTransition,
                    store.transitionNodeState(&db, "n_cell", from, to, pruned_at, 50),
                );
                var unchanged = (try store.getNodeById(gpa, &db, "n_cell")).?;
                defer unchanged.deinit(gpa);
                try std.testing.expectEqual(from, unchanged.state);
            }
        }
    }

    try std.testing.expectEqual(@as(usize, 7), legal);
    try std.testing.expectEqual(@as(usize, 18), illegal);
}

test "state-gated node mutations and active-name uniqueness across all 5 NodeStates" {
    const gpa = std.testing.allocator;
    const all_states = std.meta.tags(core.NodeState);
    const sha_a = "1111111111111111111111111111111111111111";

    for (all_states) |st| {
        var db = try Db.openMemory();
        defer db.close();
        const repo_id = try setupMatrixRepo(&db);

        try insertWsInState(&db, &repo_id, "n_target", "dup-name", st, "n_root", 1, null, null);

        // idx_clone_nodes_active_name blocks duplicate active name in all 4 non-pruned states,
        // and allows reuse once existing node is pruned.
        const dup_res = insertWsInState(&db, &repo_id, "n_dup", "dup-name", .creating, "n_root", 1, null, null);
        if (st == .pruned) {
            try dup_res;
        } else {
            try std.testing.expectError(error.ConstraintViolation, dup_res);
        }

        // updateNodeBackendUsed, updateNodeExport, updateNodeActiveCheckpoint reject ONLY pruned.
        const backend_res = store.updateNodeBackendUsed(&db, "n_target", .copy_fallback, 20);
        const export_res = store.updateNodeExport(&db, "n_target", "refs/heads/metafs/t", sha_a, sha_a, 21);
        const active_res = store.updateNodeActiveCheckpoint(&db, "n_target", null, true, 22);
        if (st == .pruned) {
            try std.testing.expectError(error.StateConflict, backend_res);
            try std.testing.expectError(error.StateConflict, export_res);
            try std.testing.expectError(error.StateConflict, active_res);
        } else {
            try backend_res;
            try export_res;
            try active_res;
            var rec = (try store.getNodeById(gpa, &db, "n_target")).?;
            defer rec.deinit(gpa);
            try std.testing.expectEqual(core.BackendUsed.copy_fallback, rec.backend_used);
            try std.testing.expectEqualStrings("refs/heads/metafs/t", rec.last_export_ref.?);
            try std.testing.expectEqual(@as(i64, 1), rec.build_generation);
        }

        // updateNodeReady succeeds ONLY on creating.
        const ready_res = store.updateNodeReady(&db, "n_target", sha_a, sha_a, sha_a, .clean, null, 30);
        if (st == .creating) {
            try ready_res;
            var rec = (try store.getNodeById(gpa, &db, "n_target")).?;
            defer rec.deinit(gpa);
            try std.testing.expectEqual(core.NodeState.ready, rec.state);
        } else {
            try std.testing.expectError(error.StateConflict, ready_res);
        }
    }
}

test "isolated GC guard matrix covers all 3 checkpoint guards, non-pruned owners, and 4 tombstone guards" {
    const gpa = std.testing.allocator;
    const sha_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const sha_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

    // 1. Non-pruned owners never surface checkpoints in findGcEligibleCheckpoints.
    for ([_]core.NodeState{ .creating, .ready, .pruning, .corrupted }) |st| {
        var db = try Db.openMemory();
        defer db.close();
        const repo_id = try setupMatrixRepo(&db);
        try insertWsInState(&db, &repo_id, "n_live", "ws-live", st, "n_root", 1, null, null);
        try store.insertCheckpoint(&db, .{
            .checkpoint_id = "c_live",
            .node_id = "n_live",
            .seq = 0,
            .kind = .base,
            .git_commit_sha = sha_a,
            .git_ref = "refs/metafs/nodes/n_live/base",
            .created_at_ms = 1,
        });
        const cands = try store.findGcEligibleCheckpoints(gpa, &db, &repo_id);
        defer store.freeRecords(store.GcCheckpointCandidate, gpa, cands);
        try std.testing.expectEqual(@as(usize, 0), cands.len);
        const tombs = try store.findPurgeableTombstones(gpa, &db, &repo_id);
        defer store.freeRecords(store.PurgeableTombstone, gpa, tombs);
        try std.testing.expectEqual(@as(usize, 0), tombs.len);
        try std.testing.expectError(error.StateConflict, store.deleteTombstoneNodeRow(&db, "n_live"));
    }

    // 2. Checkpoint guard 1 ALONE: origin_checkpoint_id.
    {
        var db = try Db.openMemory();
        defer db.close();
        const repo_id = try setupMatrixRepo(&db);
        try insertWsInState(&db, &repo_id, "n_p", "ws-p", .pruned, "n_root", 1, null, null);
        try store.insertCheckpoint(&db, .{
            .checkpoint_id = "c_origin",
            .node_id = "n_p",
            .seq = 0,
            .kind = .base,
            .git_commit_sha = sha_a,
            .git_ref = "refs/metafs/nodes/n_p/base",
            .created_at_ms = 1,
        });
        // Unrelated parent_node_id = n_root so only origin_checkpoint_id pins c_origin.
        try insertWsInState(&db, &repo_id, "n_pin", "ws-pin", .ready, "n_root", 1, "c_origin", null);

        const c1 = try store.findGcEligibleCheckpoints(gpa, &db, &repo_id);
        defer store.freeRecords(store.GcCheckpointCandidate, gpa, c1);
        try std.testing.expectEqual(@as(usize, 0), c1.len);
        try std.testing.expectError(error.StateConflict, store.deleteCheckpointRow(&db, "c_origin"));

        try store.transitionNodeState(&db, "n_pin", .ready, .pruning, null, 2);
        try store.transitionNodeState(&db, "n_pin", .pruning, .pruned, 3, 3);
        try store.deleteTombstoneNodeRow(&db, "n_pin");

        const c2 = try store.findGcEligibleCheckpoints(gpa, &db, &repo_id);
        defer store.freeRecords(store.GcCheckpointCandidate, gpa, c2);
        try std.testing.expectEqual(@as(usize, 1), c2.len);
        try store.deleteCheckpointRow(&db, "c_origin");
    }

    // 3. Checkpoint guard 2 ALONE: parent_checkpoint_id.
    {
        var db = try Db.openMemory();
        defer db.close();
        const repo_id = try setupMatrixRepo(&db);
        try insertWsInState(&db, &repo_id, "n_p", "ws-p", .pruned, "n_root", 1, null, null);
        try insertWsInState(&db, &repo_id, "n_q", "ws-q", .ready, "n_root", 1, null, null);
        try store.insertCheckpoint(&db, .{
            .checkpoint_id = "c_parent",
            .node_id = "n_p",
            .seq = 0,
            .kind = .base,
            .git_commit_sha = sha_a,
            .git_ref = "refs/metafs/nodes/n_p/base",
            .created_at_ms = 1,
        });
        try store.insertCheckpoint(&db, .{
            .checkpoint_id = "c_child",
            .node_id = "n_q",
            .seq = 0,
            .kind = .base,
            .git_commit_sha = sha_b,
            .git_ref = "refs/metafs/nodes/n_q/base",
            .parent_checkpoint_id = "c_parent",
            .created_at_ms = 2,
        });

        const c1 = try store.findGcEligibleCheckpoints(gpa, &db, &repo_id);
        defer store.freeRecords(store.GcCheckpointCandidate, gpa, c1);
        try std.testing.expectEqual(@as(usize, 0), c1.len);
        try std.testing.expectError(error.StateConflict, store.deleteCheckpointRow(&db, "c_parent"));

        try store.deleteCheckpointRow(&db, "c_child");
        const c2 = try store.findGcEligibleCheckpoints(gpa, &db, &repo_id);
        defer store.freeRecords(store.GcCheckpointCandidate, gpa, c2);
        try std.testing.expectEqual(@as(usize, 1), c2.len);
        try store.deleteCheckpointRow(&db, "c_parent");
    }

    // 4. Checkpoint guard 3 ALONE: active_checkpoint_id.
    {
        var db = try Db.openMemory();
        defer db.close();
        const repo_id = try setupMatrixRepo(&db);
        try insertWsInState(&db, &repo_id, "n_p", "ws-p", .pruned, "n_root", 1, null, null);
        try store.insertCheckpoint(&db, .{
            .checkpoint_id = "c_active",
            .node_id = "n_p",
            .seq = 0,
            .kind = .base,
            .git_commit_sha = sha_a,
            .git_ref = "refs/metafs/nodes/n_p/base",
            .created_at_ms = 1,
        });
        try insertWsInState(&db, &repo_id, "n_holder", "ws-h", .ready, "n_root", 1, null, "c_active");

        const c1 = try store.findGcEligibleCheckpoints(gpa, &db, &repo_id);
        defer store.freeRecords(store.GcCheckpointCandidate, gpa, c1);
        try std.testing.expectEqual(@as(usize, 0), c1.len);
        try std.testing.expectError(error.StateConflict, store.deleteCheckpointRow(&db, "c_active"));

        try store.updateNodeActiveCheckpoint(&db, "n_holder", null, false, 5);
        const c2 = try store.findGcEligibleCheckpoints(gpa, &db, &repo_id);
        defer store.freeRecords(store.GcCheckpointCandidate, gpa, c2);
        try std.testing.expectEqual(@as(usize, 1), c2.len);
        try store.deleteCheckpointRow(&db, "c_active");
    }

    // 5. Tombstone guards individually: child, remaining checkpoint, pending op, needs_doctor op;
    //    committed and aborted ops must NOT block tombstone purge.
    {
        var db = try Db.openMemory();
        defer db.close();
        const repo_id = try setupMatrixRepo(&db);
        try insertWsInState(&db, &repo_id, "n_tomb", "ws-tomb", .pruned, "n_root", 1, null, null);

        // Guard A: child node alone.
        try insertWsInState(&db, &repo_id, "n_kid", "ws-kid", .pruned, "n_tomb", 2, null, null);
        const ta = try store.findPurgeableTombstones(gpa, &db, &repo_id);
        defer store.freeRecords(store.PurgeableTombstone, gpa, ta);
        try std.testing.expectEqual(@as(usize, 1), ta.len);
        try std.testing.expectEqualStrings("n_kid", ta[0].node_id);
        try std.testing.expectError(error.StateConflict, store.deleteTombstoneNodeRow(&db, "n_tomb"));
        try store.deleteTombstoneNodeRow(&db, "n_kid");

        // Guard B: checkpoint alone.
        try store.insertCheckpoint(&db, .{
            .checkpoint_id = "c_tomb",
            .node_id = "n_tomb",
            .seq = 0,
            .kind = .base,
            .git_commit_sha = sha_a,
            .git_ref = "refs/metafs/nodes/n_tomb/base",
            .created_at_ms = 1,
        });
        const tb = try store.findPurgeableTombstones(gpa, &db, &repo_id);
        defer store.freeRecords(store.PurgeableTombstone, gpa, tb);
        try std.testing.expectEqual(@as(usize, 0), tb.len);
        try std.testing.expectError(error.StateConflict, store.deleteTombstoneNodeRow(&db, "n_tomb"));
        try store.deleteCheckpointRow(&db, "c_tomb");

        // Guard C: pending op alone.
        try store.beginOp(&db, "op_t1", &repo_id, "n_tomb", .gc, "del", "{}", 1, 1);
        const tc = try store.findPurgeableTombstones(gpa, &db, &repo_id);
        defer store.freeRecords(store.PurgeableTombstone, gpa, tc);
        try std.testing.expectEqual(@as(usize, 0), tc.len);
        try std.testing.expectError(error.StateConflict, store.deleteTombstoneNodeRow(&db, "n_tomb"));

        // Guard D: needs_doctor op alone.
        try store.markOpStatus(&db, "op_t1", .needs_doctor, "stuck", 2);
        const td = try store.findPurgeableTombstones(gpa, &db, &repo_id);
        defer store.freeRecords(store.PurgeableTombstone, gpa, td);
        try std.testing.expectEqual(@as(usize, 0), td.len);
        try std.testing.expectError(error.StateConflict, store.deleteTombstoneNodeRow(&db, "n_tomb"));

        // Non-blocking: aborted op allows purge; committed op also allows purge.
        try store.markOpStatus(&db, "op_t1", .aborted, "aborted", 3);
        const te = try store.findPurgeableTombstones(gpa, &db, &repo_id);
        defer store.freeRecords(store.PurgeableTombstone, gpa, te);
        try std.testing.expectEqual(@as(usize, 1), te.len);

        try store.markOpStatus(&db, "op_t1", .committed, null, 4);
        const tf = try store.findPurgeableTombstones(gpa, &db, &repo_id);
        defer store.freeRecords(store.PurgeableTombstone, gpa, tf);
        try std.testing.expectEqual(@as(usize, 1), tf.len);
        try store.deleteTombstoneNodeRow(&db, "n_tomb");
    }
}

test "hasRecoverableOpForNode and acquireBuildSlot validate_node_ready cover all NodeStates x OpStatuses" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var locks_buf: [128]u8 = undefined;
    const locks_path = try std.fmt.bufPrint(&locks_buf, ".zig-cache/tmp/{s}/locks", .{&tmp.sub_path});

    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);

    // hasRecoverableOpForNode across empty + all 4 OpStatus values.
    try insertWsInState(&db, &repo_id, "n_op", "ws-op", .ready, "n_root", 1, null, null);
    try std.testing.expect(!try store.hasRecoverableOpForNode(&db, "n_op"));

    try store.beginOp(&db, "op_mat", &repo_id, "n_op", .checkpoint, "step", "{}", 123, 1);
    try std.testing.expect(try store.hasRecoverableOpForNode(&db, "n_op"));

    try store.markOpStatus(&db, "op_mat", .needs_doctor, "boom", 2);
    try std.testing.expect(try store.hasRecoverableOpForNode(&db, "n_op"));

    try store.markOpStatus(&db, "op_mat", .aborted, "cancel", 3);
    try std.testing.expect(!try store.hasRecoverableOpForNode(&db, "n_op"));

    try store.markOpStatus(&db, "op_mat", .committed, null, 4);
    try std.testing.expect(!try store.hasRecoverableOpForNode(&db, "n_op"));

    // acquireBuildSlot(validate_node_ready=true) across all 5 NodeStates.
    for (std.meta.tags(core.NodeState)) |st| {
        var id_buf: [32]u8 = undefined;
        var nm_buf: [32]u8 = undefined;
        const nid = try std.fmt.bufPrint(&id_buf, "n_slot_{s}", .{st.asString()});
        const nm = try std.fmt.bufPrint(&nm_buf, "ws-slot-{s}", .{st.asString()});
        try insertWsInState(&db, &repo_id, nid, nm, st, "n_root", 1, null, null);

        const res = store.acquireBuildSlot(gpa, io, &db, locks_path, .{
            .node_id = nid,
            .adapter = "zig",
            .requested_jobs = 1,
            .timeout_ms = 0,
            .global_max_jobs_override = 2,
            .validate_node_ready = true,
        });
        if (st == .ready) {
            const slot = try res;
            try store.releaseBuildSlot(io, &db, locks_path, slot.slot_id);
        } else {
            try std.testing.expectError(error.NodeNotReady, res);
        }
    }

    // acquireBuildSlot on ready node across all 4 OpStatus values: only `pending` returns NodeBusy.
    for (std.meta.tags(store.OpStatus)) |ost| {
        if (ost == .pending) {
            try store.markOpStatus(&db, "op_mat", .pending, null, 10);
            try std.testing.expectError(error.NodeBusy, store.acquireBuildSlot(gpa, io, &db, locks_path, .{
                .node_id = "n_op",
                .adapter = "zig",
                .requested_jobs = 1,
                .timeout_ms = 0,
                .global_max_jobs_override = 2,
                .validate_node_ready = true,
            }));
        } else {
            try store.markOpStatus(&db, "op_mat", ost, null, 11);
            const slot = try store.acquireBuildSlot(gpa, io, &db, locks_path, .{
                .node_id = "n_op",
                .adapter = "zig",
                .requested_jobs = 1,
                .timeout_ms = 0,
                .global_max_jobs_override = 2,
                .validate_node_ready = true,
            });
            try store.releaseBuildSlot(io, &db, locks_path, slot.slot_id);
        }
    }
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
    defer {
        live_child.kill(io);
    }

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

test "legacy schema migration drops UNIQUE(git_ref), backfills node_git_refs, and preserves FKs" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();

    // Create legacy schema with UNIQUE constraint on checkpoints.git_ref and NO node_git_refs table.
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
        \\CREATE INDEX idx_checkpoints_node_seq ON checkpoints(node_id, seq DESC);
    );

    const repo_id = "repolegacy000001";
    try db.exec(
        "INSERT INTO repos (repo_id, host_root_path, git_dir_path, ws_root_path, fs_type, cow_capability, created_at_ms, updated_at_ms) " ++
            "VALUES ('repolegacy000001', '/legacy', '/legacy/.git', '/legacy-ws', 'apfs', 'clonefile', 1, 1);",
    );
    try db.exec(
        "INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, depth, state, backend_used, work_path, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_root', 'repolegacy000001', 'host_root', 'host_root', 0, 'ready', 'host_direct', '/legacy', 1, 1);" ++
            "INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, parent_node_id, depth, state, backend_used, work_path, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_leg', 'repolegacy000001', 'leg', 'workspace', 'n_root', 1, 'ready', 'clonefile', '/legacy-ws/n_leg/work', 2, 2);",
    );
    try db.exec(
        "INSERT INTO checkpoints (checkpoint_id, node_id, seq, kind, git_commit_sha, git_ref, parent_checkpoint_id, created_at_ms) VALUES " ++
            "('c_0', 'n_leg', 0, 'base', '0000000000000000000000000000000000000000', 'refs/metafs/nodes/n_leg/base', NULL, 10)," ++
            "('c_1', 'n_leg', 1, 'checkpoint', '1111111111111111111111111111111111111111', 'refs/metafs/nodes/n_leg/ckpt-1', 'c_0', 11)," ++
            "('c_2', 'n_leg', 2, 'checkpoint', '2222222222222222222222222222222222222222', 'refs/metafs/nodes/n_leg/ckpt-2', 'c_1', 12);",
    );

    // Run migration twice (must be idempotent).
    try db.initSchemaV1();
    try db.initSchemaV1();

    // FK enforcement must still be active and clean.
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("PRAGMA foreign_keys;"));
    var fk_stmt = try db.prepare("PRAGMA foreign_key_check;");
    defer fk_stmt.deinit();
    try std.testing.expect(!(try fk_stmt.step()));

    // Backfilled node_git_refs: base + 2 legacy_ckpt rows.
    const refs = try store.listNodeGitRefs(gpa, &db, "n_leg");
    defer store.freeRecords(store.NodeGitRefRecord, gpa, refs);
    try std.testing.expectEqual(@as(usize, 3), refs.len);
    var saw_base = false;
    var legacy_count: usize = 0;
    for (refs) |r| {
        if (r.ref_kind == .base) {
            saw_base = true;
            try std.testing.expectEqualStrings("c_0", r.tip_checkpoint_id.?);
        } else if (r.ref_kind == .legacy_ckpt) {
            legacy_count += 1;
        }
    }
    try std.testing.expect(saw_base);
    try std.testing.expectEqual(@as(usize, 2), legacy_count);

    // Shared `.../head` git_ref across multiple checkpoint rows MUST now be allowed!
    try store.insertCheckpoint(&db, .{
        .checkpoint_id = "c_3",
        .node_id = "n_leg",
        .seq = 3,
        .kind = .checkpoint,
        .git_commit_sha = "3333333333333333333333333333333333333333",
        .git_ref = "refs/metafs/nodes/n_leg/head",
        .parent_checkpoint_id = "c_2",
        .created_at_ms = 13,
    });
    try store.insertCheckpoint(&db, .{
        .checkpoint_id = "c_4",
        .node_id = "n_leg",
        .seq = 4,
        .kind = .checkpoint,
        .git_commit_sha = "4444444444444444444444444444444444444444",
        .git_ref = "refs/metafs/nodes/n_leg/head",
        .parent_checkpoint_id = "c_3",
        .created_at_ms = 14,
    });
    // Subsequent initSchemaV1() must NOT resurrect deleted `node_git_refs` rows on live DBs!
    try db.initSchemaV1();
    try std.testing.expect((try store.getNodeHeadRef(gpa, &db, "n_leg")) == null);
    try std.testing.expectEqualStrings(repo_id, repo_id);

    // Dropping node_git_refs simulates upgrading a legacy DB with shared .../head -> picks highest seq (c_4).
    try db.exec("DROP TABLE node_git_refs;");
    try db.initSchemaV1();
    var head_ref = (try store.getNodeHeadRef(gpa, &db, "n_leg")).?;
    defer head_ref.deinit(gpa);
    try std.testing.expectEqualStrings("c_4", head_ref.tip_checkpoint_id.?);

    // Verify self-FK on checkpoints is preserved after rebuild.
    try std.testing.expectError(error.ConstraintViolation, store.insertCheckpoint(&db, .{
        .checkpoint_id = "c_bad_fk",
        .node_id = "n_leg",
        .seq = 9,
        .kind = .checkpoint,
        .git_commit_sha = "9999999999999999999999999999999999999999",
        .git_ref = "refs/metafs/nodes/n_leg/head",
        .parent_checkpoint_id = "missing_parent",
        .created_at_ms = 19,
    }));
}

test "Item H regression: atomic idempotent v0.1.0 -> v0.3.0 migration with PRAGMA user_version = 3" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const db_path = try std.fmt.allocPrint(gpa, "{s}/state.db", .{dir_path});
    defer gpa.free(db_path);
    const db_z = try gpa.dupeZ(u8, db_path);
    defer gpa.free(db_z);

    var db = try Db.openFile(db_z);
    defer db.close();

    // Authentic v0.1.0 schema: repos lacks default_excludes, build_slot_leases lacks
    // holder_pgid/pgid_start_time_ms/lease_mode, checkpoints has UNIQUE(git_ref),
    // no node_git_refs table, PRAGMA user_version = 0.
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
        \\CREATE TABLE build_slot_leases (
        \\    lease_id          TEXT PRIMARY KEY,
        \\    repo_id           TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
        \\    holder_pid        INTEGER NOT NULL,
        \\    pid_start_time_ms INTEGER NOT NULL,
        \\    node_id           TEXT REFERENCES clone_nodes(node_id) ON DELETE SET NULL,
        \\    adapter           TEXT NOT NULL,
        \\    jobs_granted      INTEGER NOT NULL CHECK (jobs_granted > 0),
        \\    mem_budget_mb     INTEGER NOT NULL CHECK (mem_budget_mb >= 0),
        \\    acquired_at_ms    INTEGER NOT NULL,
        \\    heartbeat_at_ms   INTEGER NOT NULL,
        \\    command           TEXT NOT NULL DEFAULT ''
        \\);
        \\INSERT INTO repos (repo_id, host_root_path, git_dir_path, ws_root_path, fs_type, cow_capability, created_at_ms, updated_at_ms)
        \\VALUES ('repo_v010', '/v010', '/v010/.git', '/v010-ws', 'apfs', 'clonefile', 1, 1);
        \\INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, depth, state, backend_used, work_path, created_at_ms, updated_at_ms)
        \\VALUES ('n_root0', 'repo_v010', 'host_root', 'host_root', 0, 'ready', 'host_direct', '/v010', 1, 1);
        \\INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, parent_node_id, depth, state, backend_used, work_path, created_at_ms, updated_at_ms)
        \\VALUES ('n_v010', 'repo_v010', 'ws0', 'workspace', 'n_root0', 1, 'ready', 'clonefile', '/v010-ws/n_v010/work', 2, 2);
        \\INSERT INTO checkpoints (checkpoint_id, node_id, seq, kind, git_commit_sha, git_ref, parent_checkpoint_id, created_at_ms) VALUES
        \\    ('cv_0', 'n_v010', 0, 'base', '0000000000000000000000000000000000000000', 'refs/metafs/nodes/n_v010/base', NULL, 10),
        \\    ('cv_1', 'n_v010', 1, 'checkpoint', '1111111111111111111111111111111111111111', 'refs/metafs/nodes/n_v010/ckpt-1', 'cv_0', 11),
        \\    ('cv_2', 'n_v010', 2, 'checkpoint', '2222222222222222222222222222222222222222', 'refs/metafs/nodes/n_v010/ckpt-2', 'cv_1', 12);
        \\PRAGMA user_version = 0;
    );

    try db.initSchemaV1();
    // 1. user_version MUST be bumped to 3.
    try std.testing.expectEqual(@as(i64, 3), try db.getUserVersion());

    // 2. node_git_refs backfilled: base + 2 legacy_ckpt rows; FK check clean.
    var fk_stmt = try db.prepare("PRAGMA foreign_key_check;");
    defer fk_stmt.deinit();
    try std.testing.expect(!(try fk_stmt.step()));
    const refs1 = try store.listNodeGitRefs(gpa, &db, "n_v010");
    defer store.freeRecords(store.NodeGitRefRecord, gpa, refs1);
    try std.testing.expectEqual(@as(usize, 3), refs1.len);

    // 3. Re-opening / re-running initSchemaV1() MUST NOT resurrect a deleted node_git_refs row.
    try db.exec("DELETE FROM node_git_refs WHERE ref_name = 'refs/metafs/nodes/n_v010/ckpt-2';");
    try db.initSchemaV1();
    try std.testing.expectEqual(@as(i64, 3), try db.getUserVersion());
    const refs2 = try store.listNodeGitRefs(gpa, &db, "n_v010");
    defer store.freeRecords(store.NodeGitRefRecord, gpa, refs2);
    try std.testing.expectEqual(@as(usize, 2), refs2.len);

    // 4. Interrupted migration (user_version = 0, node_git_refs exists but empty) MUST backfill on next open!
    try db.exec("DELETE FROM node_git_refs; PRAGMA user_version = 0;");
    try db.initSchemaV1();
    try std.testing.expectEqual(@as(i64, 3), try db.getUserVersion());
    const refs3 = try store.listNodeGitRefs(gpa, &db, "n_v010");
    defer store.freeRecords(store.NodeGitRefRecord, gpa, refs3);
    try std.testing.expectEqual(@as(usize, 3), refs3.len);

    // 5. Post-migration shared .../head checkpoints and findGcRefActions work cleanly.
    try store.insertCheckpoint(&db, .{
        .checkpoint_id = "cv_3",
        .node_id = "n_v010",
        .seq = 3,
        .kind = .checkpoint,
        .git_commit_sha = "3333333333333333333333333333333333333333",
        .git_ref = "refs/metafs/nodes/n_v010/head",
        .parent_checkpoint_id = "cv_2",
        .created_at_ms = 13,
    });
    try store.insertCheckpoint(&db, .{
        .checkpoint_id = "cv_4",
        .node_id = "n_v010",
        .seq = 4,
        .kind = .checkpoint,
        .git_commit_sha = "4444444444444444444444444444444444444444",
        .git_ref = "refs/metafs/nodes/n_v010/head",
        .parent_checkpoint_id = "cv_3",
        .created_at_ms = 14,
    });
    try store.upsertNodeGitRef(&db, .{
        .ref_name = "refs/metafs/nodes/n_v010/head",
        .node_id = "n_v010",
        .ref_kind = .head,
        .tip_checkpoint_id = "cv_4",
        .tip_commit_sha = "4444444444444444444444444444444444444444",
        .created_at_ms = 14,
        .updated_at_ms = 14,
    });
    try db.exec("UPDATE clone_nodes SET state = 'pruned', pruned_at_ms = 20 WHERE node_id = 'n_v010';");
    const gc_acts = try store.findGcRefActions(gpa, &db, "repo_v010");
    defer store.freeRecords(store.GcRefAction, gpa, gc_acts);
    try std.testing.expect(gc_acts.len >= 1);
}

test "findGcRefActions collapses 50-ckpt chains, rewinds pinned ancestors, deletes pins, and guards tombstones" {
    const gpa = std.testing.allocator;
    const sha_prefix = "00000000000000000000000000000000000000";

    // 1. 50-checkpoint linear chain collapses into 1 delete_ref (head: 50..1) + 1 delete_ref (base: 0).
    {
        var db = try Db.openMemory();
        defer db.close();
        const repo_id = try setupMatrixRepo(&db);
        try insertWsInState(&db, &repo_id, "n_lin", "lin", .pruned, "n_root", 1, null, null);

        var prev_id_buf: [16]u8 = undefined;
        var prev_id: ?[]const u8 = null;
        var tip_sha: [40]u8 = undefined;
        var seq: i64 = 0;
        while (seq <= 50) : (seq += 1) {
            var cid_buf: [16]u8 = undefined;
            var sha_buf: [40]u8 = undefined;
            const cid = try std.fmt.bufPrint(&cid_buf, "c_{d}", .{seq});
            const sha = try std.fmt.bufPrint(&sha_buf, "{s}{x:0>2}", .{ sha_prefix, @as(u8, @intCast(seq)) });
            const ref_name: []const u8 = if (seq == 0) "refs/metafs/nodes/n_lin/base" else "refs/metafs/nodes/n_lin/head";
            try store.insertCheckpoint(&db, .{
                .checkpoint_id = cid,
                .node_id = "n_lin",
                .seq = seq,
                .kind = if (seq == 0) .base else .checkpoint,
                .git_commit_sha = sha,
                .git_ref = ref_name,
                .parent_checkpoint_id = prev_id,
                .created_at_ms = seq + 1,
            });
            @memcpy(&tip_sha, sha);
            @memcpy(prev_id_buf[0..cid.len], cid);
            prev_id = prev_id_buf[0..cid.len];
        }
        try store.upsertNodeGitRef(&db, .{
            .ref_name = "refs/metafs/nodes/n_lin/base",
            .node_id = "n_lin",
            .ref_kind = .base,
            .tip_checkpoint_id = "c_0",
            .tip_commit_sha = sha_prefix ++ "00",
            .created_at_ms = 1,
            .updated_at_ms = 1,
        });
        try store.upsertNodeGitRef(&db, .{
            .ref_name = "refs/metafs/nodes/n_lin/head",
            .node_id = "n_lin",
            .ref_kind = .head,
            .tip_checkpoint_id = "c_50",
            .tip_commit_sha = &tip_sha,
            .created_at_ms = 2,
            .updated_at_ms = 51,
        });

        // findCoveringRefForCheckpoint covers intermediate ckpt-17 via head and ckpt-0 via base.
        const cov17 = (try store.findCoveringRefForCheckpoint(gpa, &db, "n_lin", "c_17")).?;
        defer gpa.free(cov17);
        try std.testing.expectEqualStrings("refs/metafs/nodes/n_lin/head", cov17);
        const cov0 = (try store.findCoveringRefForCheckpoint(gpa, &db, "n_lin", "c_0")).?;
        defer gpa.free(cov0);
        try std.testing.expectEqualStrings("refs/metafs/nodes/n_lin/base", cov0);

        const acts1 = try store.findGcRefActions(gpa, &db, &repo_id);
        defer store.freeRecords(store.GcRefAction, gpa, acts1);
        try std.testing.expectEqual(@as(usize, 1), acts1.len);
        try std.testing.expectEqual(store.GcRefActionKind.delete_ref, acts1[0].action);
        try std.testing.expectEqualStrings("refs/metafs/nodes/n_lin/head", acts1[0].git_ref.?);
        try std.testing.expectEqual(@as(usize, 50), acts1[0].checkpoint_ids.len);
        try std.testing.expectEqualStrings("c_50", acts1[0].checkpoint_ids[0]);
        try std.testing.expectEqualStrings("c_1", acts1[0].checkpoint_ids[49]);

        const cids1 = try gpa.alloc([]const u8, acts1[0].checkpoint_ids.len);
        defer gpa.free(cids1);
        for (acts1[0].checkpoint_ids, 0..) |id, idx| cids1[idx] = id;
        try store.finalizeGcRefAction(&db, acts1[0].action, acts1[0].git_ref, null, null, cids1, 100);

        const acts2 = try store.findGcRefActions(gpa, &db, &repo_id);
        defer store.freeRecords(store.GcRefAction, gpa, acts2);
        try std.testing.expectEqual(@as(usize, 1), acts2.len);
        try std.testing.expectEqual(store.GcRefActionKind.delete_ref, acts2[0].action);
        try std.testing.expectEqualStrings("refs/metafs/nodes/n_lin/base", acts2[0].git_ref.?);
        try std.testing.expectEqual(@as(usize, 1), acts2[0].checkpoint_ids.len);
        const cids2 = try gpa.alloc([]const u8, acts2[0].checkpoint_ids.len);
        defer gpa.free(cids2);
        cids2[0] = acts2[0].checkpoint_ids[0];
        try store.finalizeGcRefAction(&db, acts2[0].action, acts2[0].git_ref, null, null, cids2, 101);

        const tombs = try store.findPurgeableTombstones(gpa, &db, &repo_id);
        defer store.freeRecords(store.PurgeableTombstone, gpa, tombs);
        try std.testing.expectEqual(@as(usize, 1), tombs.len);
    }

    // 2. Pinned-ancestor fast-rewind (head 4->3->2(pinned)->1->0(base)) + divergent pin delete.
    {
        var db = try Db.openMemory();
        defer db.close();
        const repo_id = try setupMatrixRepo(&db);
        try insertWsInState(&db, &repo_id, "n_p", "p", .pruned, "n_root", 1, null, null);
        try store.insertCheckpoint(&db, .{ .checkpoint_id = "p0", .node_id = "n_p", .seq = 0, .kind = .base, .git_commit_sha = sha_prefix ++ "00", .git_ref = "refs/metafs/nodes/n_p/base", .created_at_ms = 1 });
        try store.insertCheckpoint(&db, .{ .checkpoint_id = "p1", .node_id = "n_p", .seq = 1, .kind = .checkpoint, .git_commit_sha = sha_prefix ++ "01", .git_ref = "refs/metafs/nodes/n_p/head", .parent_checkpoint_id = "p0", .created_at_ms = 2 });
        try store.insertCheckpoint(&db, .{ .checkpoint_id = "p2", .node_id = "n_p", .seq = 2, .kind = .checkpoint, .git_commit_sha = sha_prefix ++ "02", .git_ref = "refs/metafs/nodes/n_p/head", .parent_checkpoint_id = "p1", .created_at_ms = 3 });
        try store.insertCheckpoint(&db, .{ .checkpoint_id = "p3", .node_id = "n_p", .seq = 3, .kind = .checkpoint, .git_commit_sha = sha_prefix ++ "03", .git_ref = "refs/metafs/nodes/n_p/head", .parent_checkpoint_id = "p2", .created_at_ms = 4 });
        try store.insertCheckpoint(&db, .{ .checkpoint_id = "p4", .node_id = "n_p", .seq = 4, .kind = .checkpoint, .git_commit_sha = sha_prefix ++ "04", .git_ref = "refs/metafs/nodes/n_p/head", .parent_checkpoint_id = "p3", .created_at_ms = 5 });
        try store.upsertNodeGitRef(&db, .{ .ref_name = "refs/metafs/nodes/n_p/base", .node_id = "n_p", .ref_kind = .base, .tip_checkpoint_id = "p0", .tip_commit_sha = sha_prefix ++ "00", .created_at_ms = 1, .updated_at_ms = 1 });
        try store.upsertNodeGitRef(&db, .{ .ref_name = "refs/metafs/nodes/n_p/head", .node_id = "n_p", .ref_kind = .head, .tip_checkpoint_id = "p4", .tip_commit_sha = sha_prefix ++ "04", .created_at_ms = 2, .updated_at_ms = 5 });
        try insertWsInState(&db, &repo_id, "n_kid", "kid", .ready, "n_p", 2, "p2", null);

        const acts = try store.findGcRefActions(gpa, &db, &repo_id);
        defer store.freeRecords(store.GcRefAction, gpa, acts);
        try std.testing.expectEqual(@as(usize, 1), acts.len);
        try std.testing.expectEqual(store.GcRefActionKind.rewind_ref, acts[0].action);
        try std.testing.expectEqualStrings("p2", acts[0].new_tip_checkpoint_id.?);
        try std.testing.expectEqualStrings(sha_prefix ++ "02", acts[0].new_sha.?);
        try std.testing.expectEqual(@as(usize, 2), acts[0].checkpoint_ids.len);
        try std.testing.expectEqualStrings("p4", acts[0].checkpoint_ids[0]);
        try std.testing.expectEqualStrings("p3", acts[0].checkpoint_ids[1]);

        const cids = try gpa.alloc([]const u8, acts[0].checkpoint_ids.len);
        defer gpa.free(cids);
        cids[0] = acts[0].checkpoint_ids[0];
        cids[1] = acts[0].checkpoint_ids[1];
        try store.finalizeGcRefAction(&db, acts[0].action, acts[0].git_ref, acts[0].new_tip_checkpoint_id, acts[0].new_sha, cids, 10);

        // Now p2 is pinned at head tip -> no further GC actions!
        const acts_none = try store.findGcRefActions(gpa, &db, &repo_id);
        defer store.freeRecords(store.GcRefAction, gpa, acts_none);
        try std.testing.expectEqual(@as(usize, 0), acts_none.len);

        // Add divergent unpinned pin branch p5 off p1; GC emits delete_ref for pin-5 without touching head.
        try store.insertCheckpoint(&db, .{ .checkpoint_id = "p5", .node_id = "n_p", .seq = 5, .kind = .checkpoint, .git_commit_sha = sha_prefix ++ "05", .git_ref = "refs/metafs/nodes/n_p/pin-5", .parent_checkpoint_id = "p1", .created_at_ms = 6 });
        try store.upsertNodeGitRef(&db, .{ .ref_name = "refs/metafs/nodes/n_p/pin-5", .node_id = "n_p", .ref_kind = .pin, .tip_checkpoint_id = "p5", .tip_commit_sha = sha_prefix ++ "05", .created_at_ms = 6, .updated_at_ms = 6 });
        const pin_acts = try store.findGcRefActions(gpa, &db, &repo_id);
        defer store.freeRecords(store.GcRefAction, gpa, pin_acts);
        try std.testing.expectEqual(@as(usize, 1), pin_acts.len);
        try std.testing.expectEqual(store.GcRefActionKind.delete_ref, pin_acts[0].action);
        try std.testing.expectEqualStrings("refs/metafs/nodes/n_p/pin-5", pin_acts[0].git_ref.?);
        try std.testing.expectEqual(@as(usize, 1), pin_acts[0].checkpoint_ids.len);
    }

    // 3. Tombstone guard rejects purged node if any node_git_refs row remains (even with 0 checkpoints).
    {
        var db = try Db.openMemory();
        defer db.close();
        const repo_id = try setupMatrixRepo(&db);
        try insertWsInState(&db, &repo_id, "n_refonly", "refonly", .pruned, "n_root", 1, null, null);
        try store.upsertNodeGitRef(&db, .{
            .ref_name = "refs/metafs/nodes/n_refonly/head",
            .node_id = "n_refonly",
            .ref_kind = .head,
            .tip_checkpoint_id = null,
            .tip_commit_sha = sha_prefix ++ "00",
            .created_at_ms = 1,
            .updated_at_ms = 1,
        });
        const tombs = try store.findPurgeableTombstones(gpa, &db, &repo_id);
        defer store.freeRecords(store.PurgeableTombstone, gpa, tombs);
        try std.testing.expectEqual(@as(usize, 0), tombs.len);
        try std.testing.expectError(error.StateConflict, store.deleteTombstoneNodeRow(&db, "n_refonly"));

        // findGcRefActions MUST surface the orphan 0-checkpoint ref so `metafs gc` can reclaim it.
        const orphan_acts = try store.findGcRefActions(gpa, &db, &repo_id);
        defer store.freeRecords(store.GcRefAction, gpa, orphan_acts);
        try std.testing.expectEqual(@as(usize, 1), orphan_acts.len);
        try std.testing.expectEqual(store.GcRefActionKind.delete_ref, orphan_acts[0].action);
        try std.testing.expectEqualStrings("refs/metafs/nodes/n_refonly/head", orphan_acts[0].git_ref.?);
        try std.testing.expectEqual(@as(usize, 0), orphan_acts[0].checkpoint_ids.len);
        try store.finalizeGcRefAction(&db, orphan_acts[0].action, orphan_acts[0].git_ref, null, null, &.{}, 2);

        const tombs2 = try store.findPurgeableTombstones(gpa, &db, &repo_id);
        defer store.freeRecords(store.PurgeableTombstone, gpa, tombs2);
        try std.testing.expectEqual(@as(usize, 1), tombs2.len);
        try store.deleteTombstoneNodeRow(&db, "n_refonly");
    }
}

test "v2 -> v3 migration adds slot without resurrecting node_git_refs, plus slot reuse and uniqueness" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const db_path = try std.fmt.allocPrint(gpa, "{s}/v2_state.db", .{dir_path});
    defer gpa.free(db_path);
    const db_z = try gpa.dupeZ(u8, db_path);
    defer gpa.free(db_z);

    var db = try Db.openFile(db_z);
    defer db.close();

    // Build an authentic v2 database (no `slot` column, no `idx_clone_nodes_active_slot`,
    // `user_version = 2`, one checkpoint whose `node_git_refs` row was already deleted by GC).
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
        \\    metadata_json        TEXT NOT NULL DEFAULT '{}'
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
        \\INSERT INTO repos VALUES ('repo_v2', '/v2', '/v2/.git', '/v2-ws', 'apfs', 'clonefile', '[]', '[]', 1, 1);
        \\INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, depth, state, backend_used, work_path, created_at_ms, updated_at_ms)
        \\VALUES ('n_root_v2', 'repo_v2', 'host_root', 'host_root', 0, 'ready', 'host_direct', '/v2', 1, 1);
        \\INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, parent_node_id, depth, state, backend_used, work_path, created_at_ms, updated_at_ms)
        \\VALUES ('n_leg', 'repo_v2', 'legacy', 'workspace', 'n_root_v2', 1, 'ready', 'clonefile', '/v2-ws/n_leg/work', 2, 2);
        \\INSERT INTO checkpoints (checkpoint_id, node_id, seq, kind, git_commit_sha, git_ref, created_at_ms)
        \\VALUES ('c_del', 'n_leg', 1, 'checkpoint', '1111111111111111111111111111111111111111', 'refs/metafs/nodes/n_leg/head', 10);
        \\PRAGMA user_version = 2;
    );

    try db.initSchemaV1();
    try std.testing.expectEqual(@as(i64, 3), try db.getUserVersion());

    // Deleted node_git_refs row MUST NOT be resurrected by v2 -> v3 upgrade.
    const refs = try store.listNodeGitRefs(gpa, &db, "n_leg");
    defer store.freeRecords(store.NodeGitRefRecord, gpa, refs);
    try std.testing.expectEqual(@as(usize, 0), refs.len);

    // Existing legacy node gets slot = NULL.
    var leg = (try store.getNodeById(gpa, &db, "n_leg")).?;
    defer leg.deinit(gpa);
    try std.testing.expect(leg.slot == null);

    // Re-running initSchemaV1 on v3 takes fast path cleanly.
    try db.initSchemaV1();
    try std.testing.expectEqual(@as(i64, 3), try db.getUserVersion());

    // host_root with slot != null and workspace with negative slot are rejected.
    try std.testing.expectError(error.InvalidInput, store.insertNode(&db, .{
        .node_id = "n_bad_root",
        .repo_id = "repo_v2",
        .name = "bad_root",
        .node_kind = .host_root,
        .depth = 0,
        .state = .ready,
        .backend_used = .host_direct,
        .work_path = "/v2b",
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .slot = 0,
    }));
    try std.testing.expectError(error.InvalidInput, store.insertNode(&db, .{
        .node_id = "n_bad_neg",
        .repo_id = "repo_v2",
        .name = "bad_neg",
        .node_kind = .workspace,
        .parent_node_id = "n_root_v2",
        .depth = 1,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/v2-ws/bad/work",
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .slot = -1,
    }));

    // Allocate smallest free slot: 0, 1, 2; prune 1 -> reallocates 1; duplicate active slot rejected.
    try std.testing.expectEqual(@as(i64, 0), try store.allocateSmallestFreeSlot(&db, "repo_v2"));
    try store.insertNode(&db, .{
        .node_id = "n_s0",
        .repo_id = "repo_v2",
        .name = "s0",
        .node_kind = .workspace,
        .parent_node_id = "n_root_v2",
        .depth = 1,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/v2-ws/n_s0/work",
        .created_at_ms = 3,
        .updated_at_ms = 3,
        .slot = 0,
    });
    try std.testing.expectError(error.ConstraintViolation, store.insertNode(&db, .{
        .node_id = "n_s0_dup",
        .repo_id = "repo_v2",
        .name = "s0_dup",
        .node_kind = .workspace,
        .parent_node_id = "n_root_v2",
        .depth = 1,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/v2-ws/n_s0_dup/work",
        .created_at_ms = 4,
        .updated_at_ms = 4,
        .slot = 0,
    }));
    try std.testing.expectEqual(@as(i64, 1), try store.allocateSmallestFreeSlot(&db, "repo_v2"));
    try store.insertNode(&db, .{
        .node_id = "n_s1",
        .repo_id = "repo_v2",
        .name = "s1",
        .node_kind = .workspace,
        .parent_node_id = "n_root_v2",
        .depth = 1,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/v2-ws/n_s1/work",
        .created_at_ms = 5,
        .updated_at_ms = 5,
        .slot = 1,
    });
    try store.insertNode(&db, .{
        .node_id = "n_s2",
        .repo_id = "repo_v2",
        .name = "s2",
        .node_kind = .workspace,
        .parent_node_id = "n_root_v2",
        .depth = 1,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/v2-ws/n_s2/work",
        .created_at_ms = 6,
        .updated_at_ms = 6,
        .slot = 2,
    });
    try std.testing.expectEqual(@as(i64, 3), try store.allocateSmallestFreeSlot(&db, "repo_v2"));

    // Prune slot 1 -> slot 1 becomes smallest free and can be reused while pruned row keeps slot=1.
    try store.transitionNodeState(&db, "n_s1", .ready, .pruning, null, 7);
    try store.transitionNodeState(&db, "n_s1", .pruning, .pruned, 8, 8);
    try std.testing.expectEqual(@as(i64, 1), try store.allocateSmallestFreeSlot(&db, "repo_v2"));
    try store.insertNode(&db, .{
        .node_id = "n_s1_new",
        .repo_id = "repo_v2",
        .name = "s1_new",
        .node_kind = .workspace,
        .parent_node_id = "n_root_v2",
        .depth = 1,
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = "/v2-ws/n_s1_new/work",
        .created_at_ms = 9,
        .updated_at_ms = 9,
        .slot = 1,
    });
    var s1_new = (try store.getNodeById(gpa, &db, "n_s1_new")).?;
    defer s1_new.deinit(gpa);
    try std.testing.expectEqual(@as(?i64, 1), s1_new.slot);
    try std.testing.expectEqual(@as(i64, 3), try store.allocateSmallestFreeSlot(&db, "repo_v2"));

    // Verify layout helpers and traversal rejection.
    const rt_root = try store.repoRuntimeRoot(gpa, "/mh", "repo_v2");
    defer gpa.free(rt_root);
    try std.testing.expectEqualStrings("/mh/repos/repo_v2/runtime", rt_root);
    const rt_dir = try store.nodeRuntimeDir(gpa, "/mh", "repo_v2", "n_s0");
    defer gpa.free(rt_dir);
    try std.testing.expectEqualStrings("/mh/repos/repo_v2/runtime/n_s0", rt_dir);
    const bj = try store.nodeBindingsJsonPath(gpa, "/mh", "repo_v2", "n_s0");
    defer gpa.free(bj);
    try std.testing.expectEqualStrings("/mh/repos/repo_v2/runtime/n_s0/bindings.json", bj);
    const be = try store.nodeBindingsEnvPath(gpa, "/mh", "repo_v2", "n_s0");
    defer gpa.free(be);
    try std.testing.expectEqualStrings("/mh/repos/repo_v2/runtime/n_s0/bindings.env", be);
    try std.testing.expectError(error.InvalidInput, store.nodeRuntimeDir(gpa, "/mh", "repo_v2", "../escape"));
}

test "isOpHolderAlive and classifyLeaseLiveness share start-time and PGID semantics" {
    const io = std.testing.io;
    const my_pid = store.currentPid();
    const my_start = store.getProcessStartTimeMs(my_pid) orelse return error.TestUnexpectedResult;

    try std.testing.expect(store.isOpHolderAlive(my_pid, my_start));
    try std.testing.expect(store.isOpHolderAlive(my_pid, my_start + 1500));
    try std.testing.expect(store.isOpHolderAlive(my_pid, 0));
    try std.testing.expect(!store.isOpHolderAlive(my_pid, my_start + 60_000));
    try std.testing.expect(!store.isOpHolderAlive(999_999_999, 0));
    try std.testing.expect(!store.isOpHolderAlive(0, 0));
    try std.testing.expect(!store.isOpHolderAlive(-1, 0));

    try std.testing.expectEqual(store.LeaseAliveStatus.alive, store.classifyLeaseLiveness(my_pid, my_start, 0, 0));
    try std.testing.expectEqual(store.LeaseAliveStatus.dead, store.classifyLeaseLiveness(my_pid, my_start + 60_000, 0, 0));
    try std.testing.expectEqual(store.LeaseAliveStatus.dead, store.classifyLeaseLiveness(999_999_999, 1000, 0, 0));

    var child = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    var reaped = false;
    defer if (!reaped) child.kill(io);
    const child_pgid: i64 = @intCast(child.id orelse return error.TestUnexpectedResult);
    const child_start = store.getProcessStartTimeMs(child_pgid) orelse return error.TestUnexpectedResult;

    try std.testing.expectEqual(store.LeaseAliveStatus.alive, store.classifyLeaseLiveness(999_999_999, 1000, child_pgid, child_start));
    try std.testing.expectEqual(store.LeaseAliveStatus.dead, store.classifyLeaseLiveness(999_999_999, 1000, child_pgid, child_start + 60_000));
    child.kill(io);
    reaped = true;
    try std.testing.expectEqual(store.LeaseAliveStatus.dead, store.classifyLeaseLiveness(999_999_999, 1000, child_pgid, child_start));
}

test "inspectRecoverableOpForNode classifies live, dead, reused-PID, and needs_doctor while keeping writes fail-closed" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "n_insp", "ws-insp", .ready, "n_root", 1, null, null);

    const my_pid = store.currentPid();
    const my_start = store.getProcessStartTimeMs(my_pid) orelse return error.TestUnexpectedResult;

    try std.testing.expectEqual(store.NodeOpStatus.clear, try store.inspectRecoverableOpForNode(&db, "n_insp"));
    try std.testing.expect(!try store.hasRecoverableOpForNode(&db, "n_insp"));

    // Live pending op (auto-populated pid_start_time_ms via beginOp).
    try store.beginOp(&db, "op_insp_live", &repo_id, "n_insp", .checkpoint, "write", "{}", my_pid, 1);
    var live_rec = (try store.getPendingOpForNode(gpa, &db, "n_insp")).?;
    defer live_rec.deinit(gpa);
    try std.testing.expectEqual(my_start, live_rec.pid_start_time_ms);
    try std.testing.expectEqual(store.NodeOpStatus.live_pending, try store.inspectRecoverableOpForNode(&db, "n_insp"));
    try std.testing.expect(try store.hasRecoverableOpForNode(&db, "n_insp"));
    try store.finishOp(&db, "op_insp_live", .committed, null, 2);

    // Dead pending op (PID reused: live PID + stale start time) must still return true from hasRecoverableOpForNode!
    try store.beginOpWithStartTime(&db, "op_insp_reused", &repo_id, "n_insp", .checkpoint, "write", "{}", my_pid, my_start + 60_000, 3);
    try std.testing.expectEqual(store.NodeOpStatus.dead_pending, try store.inspectRecoverableOpForNode(&db, "n_insp"));
    try std.testing.expect(try store.hasRecoverableOpForNode(&db, "n_insp"));

    // reclaimDeadPendingOp uses unified isOpHolderAlive and reclaims reused-PID pending op.
    var reclaimed = (try store.reclaimDeadPendingOp(gpa, &db, "n_insp", 4)).?;
    defer reclaimed.deinit(gpa);
    try std.testing.expectEqual(store.OpStatus.needs_doctor, reclaimed.status);
    try std.testing.expectEqual(store.NodeOpStatus.needs_doctor, try store.inspectRecoverableOpForNode(&db, "n_insp"));
    try std.testing.expect(try store.hasRecoverableOpForNode(&db, "n_insp"));

    // Coexisting needs_doctor + live pending prefers needs_doctor.
    try store.beginOp(&db, "op_insp_live2", &repo_id, "n_insp", .rm, "step", "{}", my_pid, 5);
    try std.testing.expectEqual(store.NodeOpStatus.needs_doctor, try store.inspectRecoverableOpForNode(&db, "n_insp"));
    try store.finishOp(&db, "op_insp_live2", .aborted, "done", 6);
    try store.markOpStatus(&db, "op_insp_reused", .aborted, "repaired", 7);
    try std.testing.expectEqual(store.NodeOpStatus.clear, try store.inspectRecoverableOpForNode(&db, "n_insp"));
    try std.testing.expect(!try store.hasRecoverableOpForNode(&db, "n_insp"));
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
    try insertWsInState(&db, &repo_id, "n_rev", "ws-rev", .ready, "n_root", 1, null, null);

    try std.testing.expect((try store.revokeBuildSlotLocked(gpa, io, &db, locks_path, 999)) == null);

    const s1 = try store.acquireBuildSlot(gpa, io, &db, locks_path, .{
        .node_id = "n_rev",
        .adapter = "zig",
        .requested_jobs = 1,
        .command = "rev-1",
        .global_max_jobs_override = 4,
    });
    const s2 = try store.acquireBuildSlot(gpa, io, &db, locks_path, .{
        .node_id = "n_rev",
        .adapter = "rust",
        .requested_jobs = 2,
        .command = "rev-2",
        .global_max_jobs_override = 4,
        .lease_mode = .unpooled,
    });

    var revoked = (try store.revokeBuildSlotLocked(gpa, io, &db, locks_path, s1.slot_id)).?;
    defer revoked.deinit(gpa);
    try std.testing.expectEqual(s1.slot_id, revoked.slot_id);
    try std.testing.expectEqualStrings("n_rev", revoked.node_id.?);
    try std.testing.expectEqualStrings("zig", revoked.adapter);
    try std.testing.expectEqualStrings("rev-1", revoked.command);
    try std.testing.expectEqual(store.LeaseMode.pooled, revoked.lease_mode);

    // Second revoke of the same slot_id returns null.
    try std.testing.expect((try store.revokeBuildSlotLocked(gpa, io, &db, locks_path, s1.slot_id)) == null);

    // Unrelated lease remains intact.
    const active = try store.listActiveBuildSlots(gpa, &db);
    defer store.freeRecords(store.BuildSlotLeaseRecord, gpa, active);
    try std.testing.expectEqual(@as(usize, 1), active.len);
    try std.testing.expectEqual(s2.slot_id, active[0].slot_id);
}

test "v2 -> v3 migration adds op_journal.pid_start_time_ms without resurrecting deleted node_git_refs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const db_path = try std.fmt.allocPrint(gpa, "{s}/state_v2.db", .{dir_path});
    defer gpa.free(db_path);
    const db_z = try gpa.dupeZ(u8, db_path);
    defer gpa.free(db_z);

    var db = try Db.openFile(db_z);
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
        \\    metadata_json        TEXT NOT NULL DEFAULT '{}'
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
        \\CREATE TABLE op_journal (
        \\    op_id         TEXT PRIMARY KEY,
        \\    repo_id       TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
        \\    node_id       TEXT REFERENCES clone_nodes(node_id) ON DELETE SET NULL,
        \\    op_type       TEXT NOT NULL CHECK (op_type IN ('init', 'create', 'fork', 'checkpoint', 'rollback', 'commit', 'rm', 'gc')),
        \\    step          TEXT NOT NULL,
        \\    status        TEXT NOT NULL CHECK (status IN ('pending', 'committed', 'aborted', 'needs_doctor')),
        \\    payload_json  TEXT NOT NULL DEFAULT '{}',
        \\    pid           INTEGER NOT NULL,
        \\    started_at_ms INTEGER NOT NULL,
        \\    updated_at_ms INTEGER NOT NULL,
        \\    error_message TEXT
        \\);
        \\INSERT INTO repos (repo_id, host_root_path, git_dir_path, ws_root_path, fs_type, cow_capability, created_at_ms, updated_at_ms)
        \\VALUES ('repo_v2', '/v2', '/v2/.git', '/v2-ws', 'apfs', 'clonefile', 1, 1);
        \\INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, depth, state, backend_used, work_path, created_at_ms, updated_at_ms)
        \\VALUES ('n_v2_root', 'repo_v2', 'host_root', 'host_root', 0, 'ready', 'host_direct', '/v2', 1, 1);
        \\INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, parent_node_id, depth, state, backend_used, work_path, created_at_ms, updated_at_ms)
        \\VALUES ('n_v2_ws', 'repo_v2', 'ws2', 'workspace', 'n_v2_root', 1, 'ready', 'clonefile', '/v2-ws/n_v2_ws/work', 2, 2);
        \\INSERT INTO checkpoints (checkpoint_id, node_id, seq, kind, git_commit_sha, git_ref, created_at_ms)
        \\VALUES ('cv2_0', 'n_v2_ws', 0, 'base', '0000000000000000000000000000000000000000', 'refs/metafs/nodes/n_v2_ws/base', 10);
        \\INSERT INTO checkpoints (checkpoint_id, node_id, seq, kind, git_commit_sha, git_ref, parent_checkpoint_id, created_at_ms)
        \\VALUES ('cv2_1', 'n_v2_ws', 1, 'checkpoint', '1111111111111111111111111111111111111111', 'refs/metafs/nodes/n_v2_ws/head', 'cv2_0', 11);
        \\-- Only base remains in node_git_refs; head was deleted by GC before upgrading to v3.
        \\INSERT INTO node_git_refs (ref_name, node_id, ref_kind, tip_checkpoint_id, tip_commit_sha, created_at_ms, updated_at_ms)
        \\VALUES ('refs/metafs/nodes/n_v2_ws/base', 'n_v2_ws', 'base', 'cv2_0', '0000000000000000000000000000000000000000', 10, 10);
        \\INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, payload_json, pid, started_at_ms, updated_at_ms)
        \\VALUES ('op_v2', 'repo_v2', 'n_v2_ws', 'checkpoint', 'write', 'pending', '{}', 999999999, 12, 12);
        \\PRAGMA user_version = 2;
    );

    try db.initSchemaV1();
    try std.testing.expectEqual(@as(i64, 3), try db.getUserVersion());

    // op_journal row survived migration with default pid_start_time_ms = 0.
    var op = (try store.getPendingOpForNode(gpa, &db, "n_v2_ws")).?;
    defer op.deinit(gpa);
    try std.testing.expectEqualStrings("op_v2", op.op_id);
    try std.testing.expectEqual(@as(i64, 0), op.pid_start_time_ms);

    // Deleted `.../head` row in node_git_refs MUST NOT be resurrected!
    const refs = try store.listNodeGitRefs(gpa, &db, "n_v2_ws");
    defer store.freeRecords(store.NodeGitRefRecord, gpa, refs);
    try std.testing.expectEqual(@as(usize, 1), refs.len);
    try std.testing.expectEqual(store.NodeGitRefKind.base, refs[0].ref_kind);
    try std.testing.expect((try store.getNodeHeadRef(gpa, &db, "n_v2_ws")) == null);
}

test "Db.openFileReadOnly and listActiveBuildSlotsReadOnly handle empty and pre-v2 DBs without mutation" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_abs);

    // 1. Empty DB (no build_slot_leases table) returns empty slice.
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

    // 2. Pre-v2 DB missing holder_pgid, pgid_start_time_ms, and lease_mode returns defaults cleanly.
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
        try std.testing.expectEqual(@as(i64, 0), rows[0].pgid_start_time_ms);
        try std.testing.expectEqual(store.LeaseMode.pooled, rows[0].lease_mode);
        try std.testing.expectEqualStrings("legacy-build", rows[0].command);
        try std.testing.expect(!(try rdb.hasColumn("PRAGMA table_info(build_slot_leases);", "holder_pgid")));
    }
}
