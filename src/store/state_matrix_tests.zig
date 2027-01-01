//! Exhaustive schema v5 state-machine, deletion, hygiene, schema guard,
//! compiled-in `OpStep`/`OpStatus` DFA, pure liveness truth-table, `domain_id`
//! container isolation, and Markov `Step` causal ledger tests.
//! Zero leaks enforced under `std.testing.allocator`.

const std = @import("std");
const core = @import("core");
const store = @import("root.zig");

const Db = store.Db;
const Error = store.Error;

const sha_a = "1111111111111111111111111111111111111111";
const sha_b = "2222222222222222222222222222222222222222";
const sha_c = "3333333333333333333333333333333333333333";
const sha_d = "4444444444444444444444444444444444444444";

fn setupMatrixRepo(db: *Db) Error![16]u8 {
    try db.initSchemaV2();
    const repo_id = store.computeRepoId("/matrix/repo");
    try store.insertRepo(db, .{ .repo_id = &repo_id, .host_root_path = "/matrix/repo", .git_dir_path = "/matrix/repo/.git", .ws_root_path = "/matrix/ws", .fs_type = .apfs, .cow_capability = .apfs_clonefile, .created_at_ms = 1, .updated_at_ms = 1 });
    return repo_id;
}

fn insertWsInState(db: *Db, repo_id: []const u8, node_id: []const u8, name: []const u8, state: core.NodeState, slot: ?i64) Error!void {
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

test "exhaustive 4x4 SQLite transitionWorkspaceState matrix, state-gated mutations, and stuck listing" {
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
                    try std.testing.expectError(error.StateConflict, store.transitionWorkspaceState(&db, "ws_cell", wrong_from, to, 50));
                }
                try store.transitionWorkspaceState(&db, "ws_cell", from, to, 50);
                var updated = (try store.getWorkspaceById(gpa, &db, "ws_cell")).?;
                defer updated.deinit(gpa);
                try std.testing.expectEqual(to, updated.state);
                try std.testing.expectError(error.StateConflict, store.transitionWorkspaceState(&db, "ws_cell", from, to, 51));
            } else {
                illegal += 1;
                try std.testing.expectError(error.InvalidStateTransition, store.transitionWorkspaceState(&db, "ws_cell", from, to, 50));
            }
        }

        var db = try Db.openMemory();
        defer db.close();
        const repo_id = try setupMatrixRepo(&db);
        try insertWsInState(&db, &repo_id, "ws_target", "dup-name", from, 0);
        try std.testing.expectError(error.ConstraintViolation, insertWsInState(&db, &repo_id, "ws_dup_name", "dup-name", .creating, 1));
        try std.testing.expectError(error.ConstraintViolation, insertWsInState(&db, &repo_id, "ws_dup_slot", "other-name", .creating, 0));
        try store.updateWorkspaceBackendUsed(&db, "ws_target", .copy_fallback, 20);
        try std.testing.expectError(error.InvalidInput, store.updateWorkspaceBackendUsed(&db, "ws_target", .host_direct, 20));
        try store.updateWorkspaceExport(&db, "ws_target", "refs/heads/metafs/t", sha_a, sha_b, 21);
        try store.updateWorkspaceCursor(&db, "ws_target", sha_c, true, 22);

        const ready_res = store.updateWorkspaceReady(&db, "ws_target", sha_a, sha_a, sha_a, sha_a, false, .clean, 30);
        if (from == .creating) try ready_res else try std.testing.expectError(error.StateConflict, ready_res);
    }

    try std.testing.expectEqual(@as(usize, 6), legal);
    try std.testing.expectEqual(@as(usize, 10), illegal);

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
}

test "O(1) completeWorkspaceDeletion, deleted_workspaces audit, slot/name reuse, and purgeOldFinishedOps" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);

    try insertWsInState(&db, &repo_id, "ws_del", "reuse-me", .ready, 0);
    try store.insertSnapshotCache(&db, .{ .node_id = "ws_del", .seq = 0, .git_commit_sha = sha_a, .kind = .base, .created_at_ms = 10 });
    try store.putPolicyEntries(&db, "ws_del", &.{.{ .rel_path = "target", .entry_kind = .dir, .policy = .ephemeral, .source_rule = "rust" }});
    try store.putSeedEntries(&db, "ws_del", &.{.{ .rel_path = ".env", .origin = .host_ignored, .entry_kind = .file, .size_bytes = 5, .mtime_ns = 10, .mode = 0o600 }});
    try store.beginOp(&db, "op_rm_del", &repo_id, "ws_del", .rm, .deleting, "{}", store.currentPid(), 12);

    try std.testing.expectError(error.StateConflict, store.completeWorkspaceDeletion(&db, .{ .node_id = "ws_del", .repo_id = &repo_id, .name = "reuse-me", .origin_kind = .host, .base_commit_sha = sha_a, .created_at_ms = 10, .deleted_at_ms = 15 }));

    try store.transitionWorkspaceState(&db, "ws_del", .ready, .deleting, 13);
    try store.completeWorkspaceDeletion(&db, .{ .node_id = "ws_del", .repo_id = &repo_id, .name = "reuse-me", .origin_commit_sha = sha_a, .origin_kind = .host, .origin_source_name = "host", .base_commit_sha = sha_a, .last_cursor_commit_sha = sha_a, .born_dirty = true, .discarded_unexported = true, .slot_released = 0, .created_at_ms = 10, .deleted_at_ms = 15, .deleted_by_op_id = "op_rm_del" });
    try store.finishOp(&db, "op_rm_del", .committed, null, 16);

    try std.testing.expect((try store.getWorkspaceById(gpa, &db, "ws_del")) == null);
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM snapshot_cache WHERE node_id='ws_del';"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM node_policy_map WHERE node_id='ws_del';"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM node_seed_entries WHERE node_id='ws_del';"));

    var latest_del = (try store.findLatestDeletedByName(gpa, &db, &repo_id, "reuse-me")).?;
    defer latest_del.deinit(gpa);
    try std.testing.expectEqualStrings("ws_del", latest_del.node_id);
    try std.testing.expectEqual(@as(i64, 0), try store.allocateSmallestFreeSlot(&db, &repo_id));
    try insertWsInState(&db, &repo_id, "ws_new", "reuse-me", .ready, 0);

    try store.beginOp(&db, "op_old_a", &repo_id, "ws_new", .restore, .checkout, "{}", 1, 20);
    try store.finishOp(&db, "op_old_a", .aborted, "err", 150);
    try store.beginOp(&db, "op_old_nd", &repo_id, "ws_new", .rm, .deleting, "{}", 1, 40);
    try store.finishOp(&db, "op_old_nd", .needs_doctor, "boom", 50);
    try std.testing.expectEqual(@as(u64, 2), try store.purgeOldFinishedOps(&db, 200));
    const open_ops = try store.listOps(gpa, &db, &repo_id, "ws_new", false);
    defer store.freeRecords(store.OpJournalRecord, gpa, open_ops);
    try std.testing.expectEqual(@as(usize, 1), open_ops.len);
    try std.testing.expectEqualStrings("op_old_nd", open_ops[0].op_id);
}

test "pure liveness truth table (zero sleep spawns), inspectRecoverableOpForNode, and revokeBuildSlotLocked" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const statuses = std.enums.values(store.LeaseAliveStatus);
    const opt_bools = [_]?bool{ false, true, null };
    var checked: usize = 0;
    for (statuses) |kill_st| {
        for ([_]bool{ false, true }) |has_start| {
            for (opt_bools) |start_m| {
                for ([_]bool{ false, true }) |is_pid| {
                    for (opt_bools) |proc_live| {
                        const got = store.evalSingleHolderLiveness(kill_st, has_start, start_m, is_pid, proc_live);
                        const exp: store.LeaseAliveStatus = if (kill_st != .alive)
                            kill_st
                        else if (has_start and start_m != null and !start_m.?)
                            .dead
                        else if (has_start and start_m == null and is_pid)
                            .indeterminate
                        else if (proc_live == null)
                            .indeterminate
                        else if (!proc_live.?)
                            .dead
                        else if (has_start and start_m == null)
                            .indeterminate
                        else
                            .alive;
                        try std.testing.expectEqual(exp, got);
                        checked += 1;
                    }
                }
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 108), checked);

    for (statuses) |pid_st| {
        for ([_]bool{ false, true }) |has_pgid| {
            for (statuses) |pgid_st| {
                const got = store.evalLeaseLiveness(pid_st, has_pgid, pgid_st);
                const exp: store.LeaseAliveStatus = if (pid_st == .alive or (has_pgid and pgid_st == .alive))
                    .alive
                else if (has_pgid and (pid_st == .indeterminate or pgid_st == .indeterminate))
                    .indeterminate
                else if (has_pgid)
                    .dead
                else
                    pid_st;
                try std.testing.expectEqual(exp, got);
            }
        }
    }

    const my_pid = store.currentPid();
    const my_start = store.getProcessStartTimeMs(my_pid) orelse return error.TestUnexpectedResult;
    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "ws_insp", "ws-insp", .ready, 0);

    try store.beginOpWithStartTime(&db, "op_reused", &repo_id, "ws_insp", .snap, .write_snap, "{}", my_pid, my_start + 60_000, 3);
    try std.testing.expectEqual(store.NodeOpStatus.dead_pending, try store.inspectRecoverableOpForNode(&db, "ws_insp"));
    var reclaimed = (try store.reclaimDeadPendingOp(gpa, &db, "ws_insp", 4)).?;
    defer reclaimed.deinit(gpa);
    try std.testing.expectEqual(store.NodeOpStatus.needs_doctor, try store.inspectRecoverableOpForNode(&db, "ws_insp"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const locks_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(locks_dir);
    try std.testing.expectError(error.NodeBusy, store.acquireBuildSlot(gpa, io, &db, locks_dir, .{ .owner_token = "ws_insp", .repo_db = &db, .repo_node_id = "ws_insp", .repo_locks_dir = locks_dir, .validate_node_ready = true, .timeout_ms = 50 }));
    try store.markOpStatus(&db, "op_reused", .aborted, "fixed", 5);

    const s1 = try store.acquireBuildSlot(gpa, io, &db, locks_dir, .{ .owner_token = "ws_insp", .repo_db = &db, .repo_node_id = "ws_insp", .repo_locks_dir = locks_dir, .requested_jobs = 1, .global_max_jobs_override = 4 });
    var revoked = (try store.revokeBuildSlotLocked(gpa, io, &db, locks_dir, s1.slot_id)).?;
    defer revoked.deinit(gpa);
    try std.testing.expectEqual(s1.slot_id, revoked.slot_id);
    try std.testing.expect((try store.revokeBuildSlotLocked(gpa, io, &db, locks_dir, s1.slot_id)) == null);
}

test "schema guards, read-only empty/v5 open, >128B sha256 pool keys, and deleting/creating CAS guards" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    for ([_]struct { sql: [:0]const u8, err: Error }{
        .{ .sql = "PRAGMA user_version = 6;", .err = error.UnsupportedFutureSchema },
        .{ .sql = "PRAGMA user_version = 3;", .err = error.UnsupportedLegacySchema },
        .{ .sql = "PRAGMA user_version = 4;", .err = error.UnsupportedLegacySchema },
        .{ .sql = "CREATE TABLE clone_nodes (node_id TEXT PRIMARY KEY);", .err = error.UnsupportedLegacySchema },
    }) |c| {
        var db = try Db.openMemory();
        defer db.close();
        try db.exec(c.sql);
        try std.testing.expectError(c.err, db.initSchemaV2());
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_abs);
    const empty_z = try std.Io.Dir.path.joinZ(gpa, &.{ dir_abs, "empty.db" });
    defer gpa.free(empty_z);
    {
        var wdb = try Db.openFile(empty_z);
        wdb.close();
        var rdb = try Db.openFileReadOnly(empty_z);
        defer rdb.close();
        const rows = try store.listActiveBuildSlotsReadOnly(gpa, &rdb);
        defer store.freeRecords(store.BuildSlotLeaseRecord, gpa, rows);
        try std.testing.expectEqual(@as(usize, 0), rows.len);
    }

    const kvs_a = [_]core.SlotKv{
        .{ .key = "id", .value = "alpha" },
        .{ .key = "endpoint", .value = "https://alpha-gpu-runner-internal.example.local:8443/v1/lease/runner_alpha_01" },
        .{ .key = "ssh_key", .value = "/etc/keys/ed25519_runner_alpha_shard_01_very_long_key_path" },
    };
    const kvs_b = [_]core.SlotKv{
        .{ .key = "id", .value = "beta" },
        .{ .key = "endpoint", .value = "https://beta-gpu-runner-internal.example.local:8443/v1/lease/runner_beta_02" },
        .{ .key = "ssh_key", .value = "/etc/keys/ed25519_runner_beta_shard_02_very_long_key_path" },
    };
    const items = [_]core.SlotPoolItem{ .{ .map = &kvs_a }, .{ .map = &kvs_b } };
    var rdb = try Db.openMemory();
    defer rdb.close();
    try rdb.initHostResourcesSchema();

    const c1 = try store.claimHostPoolItem(gpa, &rdb, "runners", "runner_a", &items, "tok_2", 10);
    defer store.freePoolItem(gpa, c1);
    const c1_retry = try store.claimHostPoolItem(gpa, &rdb, "runners", "runner_a", &items, "tok_2", 11);
    defer store.freePoolItem(gpa, c1_retry);
    const c2 = try store.claimHostPoolItem(gpa, &rdb, "runners", "runner_b", &items, "tok_2", 12);
    defer store.freePoolItem(gpa, c2);
    try std.testing.expectEqualStrings("alpha", c1.map[0].value);
    try std.testing.expectEqualStrings("alpha", c1_retry.map[0].value);
    try std.testing.expectEqualStrings("beta", c2.map[0].value);

    const stored_key = (try rdb.queryTextAlloc(gpa, "SELECT item_key FROM host_resource_allocations WHERE owner_token='tok_2' AND slot_key='runner_a';")).?;
    defer gpa.free(stored_key);
    try std.testing.expectEqual(@as(usize, 71), stored_key.len);
    try std.testing.expect(std.mem.startsWith(u8, stored_key, "sha256:"));
    try std.testing.expectError(error.SlotResourceExhausted, store.claimHostPoolItem(gpa, &rdb, "runners", "runner_c", &items, "tok_2", 13));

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
    try std.testing.expectEqual(@as(i64, 1), try sdb.queryInt("SELECT COUNT(*) FROM workspaces;"));
}

test "OpStep/OpStatus compiled-in DFA, paired SHA/token invariants, and domain_id container isolation" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    for (std.enums.values(store.OpType)) |ot| {
        for (std.enums.values(store.OpStep)) |st| {
            const exp_start = switch (ot) {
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
            try std.testing.expectEqual(exp_start, st.isValidStartFor(ot));
        }
    }

    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "ws_dfa", "ws-dfa", .creating, 0);
    try std.testing.expectError(error.InvalidStateTransition, store.beginOp(&db, "op_bad", &repo_id, "ws_dfa", .snap, .deleting, "{}", 1, 1));
    try std.testing.expectError(error.InvariantViolation, store.beginOp(&db, "op_nonid", &repo_id, null, .create, .clone_tree, "{}", 1, 1));
    try std.testing.expectError(error.InvariantViolation, store.updateWorkspaceReady(&db, "ws_dfa", "badsha", sha_a, null, null, false, .clean, 10));
    try std.testing.expectError(error.InvariantViolation, store.updateWorkspaceCursor(&db, "ws_dfa", "not-a-sha", false, 10));

    var rdb = try Db.openMemory();
    defer rdb.close();
    try rdb.initHostResourcesSchema();
    const items = [_]core.SlotPoolItem{.{ .scalar = "val0" }};
    try std.testing.expectError(error.InvariantViolation, store.claimHostPoolItem(gpa, &rdb, "p", "slot_a", &items, "/Users/me/repo", 10));
    try std.testing.expectError(error.InvariantViolation, store.claimHostPorts(gpa, &rdb, "tok\\bad", "__ports__", "PORT", 1, 20000, 20010, 10));
    try std.testing.expectError(error.InvariantViolation, store.releaseAllHostAllocations(&rdb, "a/b"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const locks_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(locks_dir);
    const rv_before = core.rv.snapshot();

    try rdb.exec(
        \\INSERT INTO build_slot_leases (owner_token, holder_pid, pid_start_time_ms, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode, domain_id)
        \\VALUES ('tok_foreign', 999999991, 1000, 2, 1800, 1, 1, 'pooled', 'foreign-boot:4242');
        \\INSERT INTO resource_locks (resource_name, count_granted, capacity_hint, owner_token, holder_pid, pid_start_time_ms, acquired_at_ms, heartbeat_at_ms, domain_id)
        \\VALUES ('gpu', 1, 1, 'tok_foreign', 999999991, 1000, 1, 1, 'foreign-boot:4242'),
        \\       ('gpu', 1, 1, 'tok_dead_local', 999999992, 1000, 1, 1, '');
    );

    try std.testing.expectEqual(@as(u64, 0), try store.reclaimDeadBuildSlotsLocked(gpa, io, &rdb, locks_dir));
    try std.testing.expect(!(try store.hasActiveResourceLocks(&rdb, "tok_foreign")));

    var acq = try store.acquireBuildSlotAndLocks(gpa, io, &rdb, locks_dir, .{
        .owner_token = "tok_local",
        .requested_jobs = 2,
        .global_max_jobs_override = 2,
        .locks = &.{.{ .name = "gpu", .count = 1, .capacity = 1 }},
        .timeout_ms = 50,
        .lock_timeout_ms = 50,
    });
    defer acq.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), acq.slot.?.jobs_granted);
    try std.testing.expectEqual(@as(u64, 1), acq.reclaimed_zombie_locks);
    try core.rv.expectAllHitSince(rv_before, &.{ .slot_foreign_domain_isolated, .resource_lock_contended_or_reclaimed });

    try store.releaseResourceLocks(io, &rdb, locks_dir, acq.lock_ids);
    try store.releaseBuildSlot(io, &rdb, locks_dir, acq.slot.?.slot_id);
    try std.testing.expectEqual(@as(i64, 1), try rdb.queryInt("SELECT COUNT(*) FROM build_slot_leases WHERE domain_id='foreign-boot:4242';"));
    try std.testing.expectEqual(@as(i64, 1), try rdb.queryInt("SELECT COUNT(*) FROM resource_locks WHERE domain_id='foreign-boot:4242';"));
}

test "Step ledger: Layer 1 RV, cross-fork snap verification (Bug 3), snapshot origin lookup (Bug 2), fork-safe 500-row prune (Bug 1), and live-lineage orphan GC" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();

    const prev = try store.sanitizeCommandPreview(gpa, &.{ "env", "API_TOKEN=secret", "zig", "build", "-Dflag=keep" });
    defer gpa.free(prev);
    try std.testing.expectEqualStrings("env API_TOKEN=*** zig build -Dflag=keep", prev);
    try std.testing.expect(!std.mem.eql(u8, &store.computeCommandId(&.{ "a b", "c" }), &store.computeCommandId(&.{ "a", "b c" })));

    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "ws_root", "root", .ready, 0);
    try insertWsInState(&db, &repo_id, "ws_snap_fork", "snap-fork", .ready, 1);
    try insertWsInState(&db, &repo_id, "ws_exec_fork", "exec-fork", .ready, 2);

    const dirty_d = "dirty:0123456789abcdef0123456789abcdef01";

    // Layer 1 fail-closed RV checks.
    try std.testing.expectError(error.InvariantViolation, store.beginExecStep(&db, .{ .step_id = "bad_intra_exec", .repo_id = &repo_id, .node_id = "ws_root", .origin_step_id = "st_fake", .before_digest = dirty_d, .started_at_ms = 10 }));
    try std.testing.expectError(error.InvariantViolation, store.recordCompletedStep(&db, .{ .step_id = "bad_intra_restore", .repo_id = &repo_id, .node_id = "ws_root", .origin_step_id = "st_fake", .act = .restore, .started_at_ms = 10 }));
    try std.testing.expectError(error.InvariantViolation, store.recordCompletedStep(&db, .{ .step_id = "bad_snap_bridge", .repo_id = &repo_id, .node_id = "ws_root", .act = .snap, .before_digest = dirty_d, .after_digest = dirty_d, .snapshot_sha = sha_b, .started_at_ms = 10 }));
    try std.testing.expectError(error.InvariantViolation, store.recordCompletedStep(&db, .{ .step_id = "bad_time", .repo_id = &repo_id, .node_id = "ws_root", .act = .create, .started_at_ms = 20, .ended_at_ms = 19 }));
    try std.testing.expectError(error.InvariantViolation, store.recordCompletedStep(&db, .{ .step_id = "bad_xor", .repo_id = &repo_id, .node_id = "ws_root", .act = .exec, .exit_code = 0, .term_signal = 9, .started_at_ms = 20, .ended_at_ms = 21 }));

    // Root lifecycle: create -> mutating exec -> green non-mutating exec on `dirty_d` -> dead-PID crashed exec -> snap `dirty_d -> sha_b`.
    try store.recordCompletedStep(&db, .{ .step_id = "st_r_create", .repo_id = &repo_id, .node_id = "ws_root", .act = .create, .after_digest = sha_a, .snapshot_sha = sha_a, .started_at_ms = 100, .ended_at_ms = 105 });
    try store.recordCompletedStep(&db, .{ .step_id = "st_r_mut", .repo_id = &repo_id, .node_id = "ws_root", .act = .exec, .before_digest = sha_a, .after_digest = dirty_d, .exit_code = 0, .started_at_ms = 150, .ended_at_ms = 160 });
    try store.beginExecStep(&db, .{ .step_id = "st_r_green", .repo_id = &repo_id, .node_id = "ws_root", .before_digest = dirty_d, .cmd_preview = "zig build test", .started_at_ms = 200 });
    try store.finishExecStep(&db, .{ .step_id = "st_r_green", .after_digest = dirty_d, .exit_code = 0, .run_ms = 150, .ended_at_ms = 350 });
    try std.testing.expectError(error.StateConflict, store.finishExecStep(&db, .{ .step_id = "st_r_green", .exit_code = 0, .ended_at_ms = 351 }));
    try store.beginExecStep(&db, .{ .step_id = "st_r_crashed", .repo_id = &repo_id, .node_id = "ws_root", .holder_pid = 999_999_993, .pid_start_time_ms = 1000, .before_digest = dirty_d, .started_at_ms = 360 });
    try store.recordCompletedStep(&db, .{ .step_id = "st_r_snap1", .repo_id = &repo_id, .node_id = "ws_root", .act = .snap, .before_digest = dirty_d, .after_digest = sha_b, .snapshot_sha = sha_c, .started_at_ms = 400, .ended_at_ms = 405 });

    // Bug 2 Fix: `findOriginStepIdForSnapshot` resolves `st_r_snap1` for both `<ws>@ckpt-N` and `pin:<name>`.
    const snap_origin_ws = (try store.findOriginStepIdForSnapshot(gpa, &db, "ws_root", sha_c)).?;
    defer gpa.free(snap_origin_ws);
    try std.testing.expectEqualStrings("st_r_snap1", snap_origin_ws);
    const snap_origin_pin = (try store.findOriginStepIdForSnapshot(gpa, &db, null, sha_c)).?;
    defer gpa.free(snap_origin_pin);
    try std.testing.expectEqualStrings("st_r_snap1", snap_origin_pin);

    try store.recordCompletedStep(&db, .{ .step_id = "st_sf_create", .repo_id = &repo_id, .node_id = "ws_snap_fork", .origin_step_id = snap_origin_ws, .act = .create, .after_digest = sha_b, .snapshot_sha = sha_c, .started_at_ms = 500, .ended_at_ms = 502 });
    try store.recordCompletedStep(&db, .{ .step_id = "st_sf_restore", .repo_id = &repo_id, .node_id = "ws_snap_fork", .act = .restore, .before_digest = sha_b, .after_digest = sha_b, .snapshot_sha = sha_c, .started_at_ms = 510, .ended_at_ms = 512 });

    // Bug 3 Fix: `ws_snap_fork` at immutable 40-hex tree `sha_b` immediately sees `ws_root`'s bridged green `exec`!
    const child_obs = try store.listObservedStepsForDigest(gpa, &db, "ws_snap_fork", sha_b);
    defer store.freeRecords(store.StepRecord, gpa, child_obs);
    try std.testing.expectEqual(@as(usize, 1), child_obs.len);
    try std.testing.expectEqualStrings("st_r_green", child_obs[0].step_id);

    const root_obs = try store.listObservedStepsForDigest(gpa, &db, "ws_root", sha_b);
    defer store.freeRecords(store.StepRecord, gpa, root_obs);
    try std.testing.expectEqual(@as(usize, 2), root_obs.len);
    try std.testing.expectEqual(store.StepStatus.lost, root_obs[0].status);
    try std.testing.expectEqual(store.StepStatus.done, root_obs[1].status);

    // Bug 1 Fix: `ws_exec_fork` forks from `st_r_fork_anchor` (a failed exec); >500 newer execs on `ws_root` must NOT prune `st_r_fork_anchor`!
    try store.recordCompletedStep(&db, .{ .step_id = "st_r_fork_anchor", .repo_id = &repo_id, .node_id = "ws_root", .act = .exec, .before_digest = sha_b, .after_digest = sha_b, .exit_code = 1, .started_at_ms = 600, .ended_at_ms = 605 });
    try store.recordCompletedStep(&db, .{ .step_id = "st_ef_create", .repo_id = &repo_id, .node_id = "ws_exec_fork", .origin_step_id = "st_r_fork_anchor", .act = .create, .after_digest = sha_b, .snapshot_sha = sha_c, .started_at_ms = 610, .ended_at_ms = 612 });
    try store.recordCompletedStep(&db, .{ .step_id = "st_r_old_unreferenced_fail", .repo_id = &repo_id, .node_id = "ws_root", .act = .exec, .before_digest = sha_b, .after_digest = sha_b, .exit_code = 1, .started_at_ms = 620, .ended_at_ms = 621 });
    for (0..505) |idx| {
        var sbuf: [32]u8 = undefined;
        const sid = try std.fmt.bufPrint(&sbuf, "st_r_bulk_{d}", .{idx});
        try store.recordCompletedStep(&db, .{ .step_id = sid, .repo_id = &repo_id, .node_id = "ws_root", .act = .exec, .before_digest = sha_d, .after_digest = sha_d, .exit_code = 1, .started_at_ms = @intCast(1000 + idx), .ended_at_ms = @intCast(1001 + idx) });
    }
    const pruned = try store.pruneWorkspaceExecSteps(&db, "ws_root", 500);
    try std.testing.expect(pruned >= 6);
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id='st_r_old_unreferenced_fail';"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id='st_r_fork_anchor';"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id='st_r_green';"));

    const ef_lineage = try store.traceLineageSteps(gpa, &db, "ws_exec_fork", 20);
    defer store.freeRecords(store.StepRecord, gpa, ef_lineage);
    try std.testing.expectEqual(@as(usize, 6), ef_lineage.len);
    try std.testing.expectEqualStrings("st_ef_create", ef_lineage[0].step_id);
    try std.testing.expectEqualStrings("st_r_fork_anchor", ef_lineage[1].step_id);
    try std.testing.expectEqualStrings("st_r_create", ef_lineage[5].step_id);

    // Live-lineage & live-tree orphan GC preserves deleted parent `ws_root` AND deleted verifier `ws_verifier` green proof for live `sha_b`.
    try store.recordCompletedStep(&db, .{ .step_id = "st_ver_green", .repo_id = &repo_id, .node_id = "ws_deleted_verifier", .act = .exec, .before_digest = sha_b, .after_digest = sha_b, .exit_code = 0, .started_at_ms = 60, .ended_at_ms = 65 });
    try store.transitionWorkspaceState(&db, "ws_root", .ready, .deleting, 2000);
    try store.completeWorkspaceDeletion(&db, .{ .node_id = "ws_root", .repo_id = &repo_id, .name = "root", .origin_kind = .host, .base_commit_sha = sha_a, .created_at_ms = 10, .deleted_at_ms = 2001 });
    try store.recordCompletedStep(&db, .{ .step_id = "st_truly_orphan", .repo_id = &repo_id, .node_id = "ws_truly_orphan", .act = .create, .started_at_ms = 50 });
    try std.testing.expectEqual(@as(u64, 1), try store.purgeOrphanSteps(&db, 5000));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id='st_r_fork_anchor';"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id='st_ver_green';"));

    // Top-5 `listTopRepoWorkloadCosts` aggregates `runs`, `MAX(max_proc_rss_mb)`, and `MAX(run_ms)` sorted by RSS DESC, started_at_ms DESC.
    try std.testing.expectError(error.InvalidInput, store.listTopRepoWorkloadCosts(gpa, &db, "", 5));
    inline for (.{
        .{ "st_cost_a1", "cid_a", "zig build", @as(i64, 1400), @as(?i64, 800), @as(i64, 6000) },
        .{ "st_cost_a2", "cid_a", "zig build", @as(i64, 2100), @as(?i64, 1200), @as(i64, 6010) },
        .{ "st_cost_b1", "cid_b", "cargo test", @as(i64, 1800), @as(?i64, 900), @as(i64, 6020) },
        .{ "st_cost_c1", "cid_c", "pytest", @as(i64, 600), @as(?i64, 400), @as(i64, 6030) },
        .{ "st_cost_d1", "cid_d", "npm test", @as(i64, 600), @as(?i64, 500), @as(i64, 6040) },
        .{ "st_cost_e1", "cid_e", "go test", @as(i64, 300), null, @as(i64, 6050) },
        .{ "st_cost_f1", "cid_f", "ls", @as(i64, 50), @as(?i64, 5), @as(i64, 6060) },
    }) |row| {
        try store.recordCompletedStep(&db, .{
            .step_id = row[0],
            .repo_id = &repo_id,
            .node_id = "ws_snap_fork",
            .act = .exec,
            .before_digest = sha_b,
            .after_digest = sha_b,
            .cmd_id = row[1],
            .cmd_preview = row[2],
            .exit_code = 0,
            .max_proc_rss_mb = row[3],
            .run_ms = row[4],
            .started_at_ms = row[5],
            .ended_at_ms = row[5] + 5,
        });
    }
    const top_costs = try store.listTopRepoWorkloadCosts(gpa, &db, &repo_id, 5);
    defer store.freeRecords(store.WorkloadCostRow, gpa, top_costs);
    try std.testing.expectEqual(@as(usize, 5), top_costs.len);
    try std.testing.expectEqualStrings("cid_a", top_costs[0].cmd_id);
    try std.testing.expectEqualStrings("zig build", top_costs[0].cmd_preview);
    try std.testing.expectEqual(@as(u32, 2), top_costs[0].runs);
    try std.testing.expectEqual(@as(i64, 2100), top_costs[0].max_proc_rss_mb);
    try std.testing.expectEqual(@as(?i64, 1200), top_costs[0].max_run_ms);
    try std.testing.expectEqualStrings("cid_b", top_costs[1].cmd_id);
    // Tiebreak at 600 MB: `cid_d` (started_at_ms=6040) beats `cid_c` (started_at_ms=6030).
    try std.testing.expectEqualStrings("cid_d", top_costs[2].cmd_id);
    try std.testing.expectEqualStrings("cid_c", top_costs[3].cmd_id);
    try std.testing.expectEqualStrings("cid_e", top_costs[4].cmd_id);
    try std.testing.expectEqual(@as(?i64, null), top_costs[4].max_run_ms);

    try core.rv.expectAllHitSince(rv_before, &.{ .step_snap_verified_bridge, .step_lineage_cross_fork, .step_prune_preserves_green_and_origin });
}

test "Step verification: scoped cmd_id, lossy/colliding previews, unbiased cross-node order, snap-bridged revocation, and revoked-green prune GC" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();
    const st = store.steps;

    const cid_off = st.computeScopedCommandId("off", &.{ "zig", "build", "test" });
    const cid_ro = st.computeScopedCommandId("readonly", &.{ "zig", "build", "test" });
    try std.testing.expect(!std.mem.eql(u8, &cid_off, &cid_ro));
    const cid_split1 = st.computeScopedCommandId("off", &.{ "a b", "c" });
    const cid_split2 = st.computeScopedCommandId("off", &.{ "a", "b c" });
    try std.testing.expect(!std.mem.eql(u8, &cid_split1, &cid_split2));

    try std.testing.expect(!st.isCommandPreviewLossy(&.{ "zig", "build", "test" }));
    try std.testing.expect(st.isCommandPreviewLossy(&.{ "API_KEY=secret", "zig", "build" }));
    try std.testing.expect(st.isCommandPreviewLossy(&.{ "env", "FOO=bar", "sh" }));
    try std.testing.expect(st.isCommandPreviewLossy(&.{ "sh", "-c", "echo a\necho b" }));
    try std.testing.expect(st.isCommandPreviewLossy(&.{"x" ** 241}));

    var db = try Db.openMemory();
    defer db.close();
    const repo_id = try setupMatrixRepo(&db);
    try insertWsInState(&db, &repo_id, "ws_v1", "v1", .ready, 0);
    try insertWsInState(&db, &repo_id, "ws_v2", "v2", .ready, 1);

    const seeds_a = "a" ** 64;
    const seeds_b = "b" ** 64;
    const dirty_d = "dirty:fedcba9876543210fedcba9876543210fe";
    var vk_a_buf: [96]u8 = undefined;
    var vk_b_buf: [96]u8 = undefined;
    const vk_a = st.formatVerifyKeyBuf(&vk_a_buf, "off", .ok, seeds_a);
    const vk_b = st.formatVerifyKeyBuf(&vk_b_buf, "off", .ok, seeds_b);

    // 1. `ws_v1` passes on `dirty_d` (seeds_a) & `seeds_b`, then snaps `dirty_d -> sha_b`.
    try store.recordCompletedStep(&db, .{ .step_id = "sv_green_a", .repo_id = &repo_id, .node_id = "ws_v1", .act = .exec, .before_digest = dirty_d, .after_digest = dirty_d, .cmd_id = &cid_off, .cmd_preview = "zig build test", .exit_code = 0, .verify_key = vk_a, .started_at_ms = 100, .ended_at_ms = 105 });
    try store.recordCompletedStep(&db, .{ .step_id = "sv_green_b", .repo_id = &repo_id, .node_id = "ws_v1", .act = .exec, .before_digest = dirty_d, .after_digest = dirty_d, .cmd_id = &cid_off, .cmd_preview = "zig build test", .exit_code = 0, .verify_key = vk_b, .started_at_ms = 110, .ended_at_ms = 115 });
    try store.recordCompletedStep(&db, .{ .step_id = "sv_snap", .repo_id = &repo_id, .node_id = "ws_v1", .act = .snap, .before_digest = dirty_d, .after_digest = sha_b, .snapshot_sha = sha_c, .started_at_ms = 120, .ended_at_ms = 122 });

    // 2. `ws_v2` fails at `sha_b` (seeds_a) at t=200: unbiased ordering places `ws_v2`'s newer failure BEFORE `ws_v1`'s older greens!
    try store.recordCompletedStep(&db, .{ .step_id = "sv_fail_v2", .repo_id = &repo_id, .node_id = "ws_v2", .act = .exec, .before_digest = sha_b, .after_digest = sha_b, .cmd_id = &cid_off, .cmd_preview = "zig build test", .exit_code = 1, .started_at_ms = 200, .ended_at_ms = 205 });
    const obs = try store.listObservedStepsForDigest(gpa, &db, "ws_v1", sha_b);
    defer store.freeRecords(store.StepRecord, gpa, obs);
    try std.testing.expectEqual(@as(usize, 3), obs.len);
    try std.testing.expectEqualStrings("sv_fail_v2", obs[0].step_id);

    // 3. Snap-bridged revocation revokes `sv_green_a` (`:ok:` -> `:revoked:`), leaving `sv_green_b` (`seeds_b`) `:ok:`.
    try st.revokeMatchingVerificationsOnFailure(&db, &repo_id, "ws_v2", &cid_off, "off", sha_b, seeds_a);
    try core.rv.expectHitSince(rv_before, .verify_revoked_by_newer_failure);
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id='sv_green_a' AND verify_key LIKE '%:revoked:%';"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id='sv_green_b' AND verify_key LIKE '%:ok:%';"));

    // 4. Colliding previews detected within same `git_shim`, while distinct `git_shim` (`readonly`) does NOT collide.
    var vk_ro_buf: [96]u8 = undefined;
    const vk_ro = st.formatVerifyKeyBuf(&vk_ro_buf, "readonly", .ok, seeds_a);
    try store.recordCompletedStep(&db, .{ .step_id = "sv_ro_same_prev", .repo_id = &repo_id, .node_id = "ws_v1", .act = .exec, .before_digest = sha_b, .after_digest = sha_b, .cmd_id = &cid_ro, .cmd_preview = "zig build test", .exit_code = 0, .verify_key = vk_ro, .started_at_ms = 210, .ended_at_ms = 215 });
    try store.recordCompletedStep(&db, .{ .step_id = "sv_col_1", .repo_id = &repo_id, .node_id = "ws_v1", .act = .exec, .before_digest = sha_b, .after_digest = sha_b, .cmd_id = &cid_split1, .cmd_preview = "a b c", .exit_code = 0, .verify_key = vk_a, .started_at_ms = 220, .ended_at_ms = 221 });
    try store.recordCompletedStep(&db, .{ .step_id = "sv_col_2", .repo_id = &repo_id, .node_id = "ws_v1", .act = .exec, .before_digest = sha_b, .after_digest = sha_b, .cmd_id = &cid_split2, .cmd_preview = "a b c", .exit_code = 0, .verify_key = vk_a, .started_at_ms = 222, .ended_at_ms = 223 });

    const cols = try st.listCollidingCommandPreviews(gpa, &db, &repo_id, "off");
    defer {
        for (cols) |c| gpa.free(c);
        gpa.free(cols);
    }
    try std.testing.expectEqual(@as(usize, 1), cols.len);
    try std.testing.expectEqualStrings("a b c", cols[0]);

    // 5. `revokeCommandVerifications` revokes remaining `:ok:` for `cid_off` (`sv_green_b`), and `>500` prune drops `:revoked:` greens!
    try st.revokeCommandVerifications(&db, &repo_id, &cid_off);
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id='sv_green_b' AND verify_key LIKE '%:revoked:%';"));
    for (0..505) |idx| {
        var sbuf: [32]u8 = undefined;
        const sid = try std.fmt.bufPrint(&sbuf, "sv_bulk_{d}", .{idx});
        try store.recordCompletedStep(&db, .{ .step_id = sid, .repo_id = &repo_id, .node_id = "ws_v1", .act = .exec, .before_digest = sha_d, .after_digest = sha_d, .exit_code = 1, .started_at_ms = @intCast(1000 + idx), .ended_at_ms = @intCast(1001 + idx) });
    }
    _ = try store.pruneWorkspaceExecSteps(&db, "ws_v1", 500);
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id IN ('sv_green_a', 'sv_green_b');"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM steps WHERE step_id='sv_col_2';"));
}
