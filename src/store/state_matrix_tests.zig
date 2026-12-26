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
