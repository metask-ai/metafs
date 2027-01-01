//! Consolidated E2E sys doctor, NodeState matrix, OpType/two-DB/cursor-next/barrier recovery, and cache rebuild tests.
//! Consolidates legacy E2E 6, 21, 26, 27, 33, 37, 45, 51, 52, 56, 58 (F).

const std = @import("std");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const hmod = @import("harness.zig");
const Harness = hmod.Harness;
const parseJsonTree = hmod.parseJsonTree;
const backdatePathMtimeHours = hmod.backdatePathMtimeHours;
const assertV2OkEnvelope = hmod.assertV2OkEnvelope;
const expectCliErrorCode = hmod.expectCliErrorCode;
const Dir = std.Io.Dir;

test "E2E Doctor 1: NodeState x CLI matrix, OpType/two-DB/cursor-next/barrier crash recovery, and locked ref/tmp hygiene" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);

    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    var rdb = try store.Db.openFile(rdb_z);
    defer rdb.close();
    try rdb.initHostResourcesSchema();

    const head_sha = (try git.readHeadSha(gpa, h.io, h.repo_root, repo_rec.git_dir_path, &h.env_map)).?;

    // -----------------------------------------------------------------------
    // 1. Exhaustive CLI v2 command x 4 NodeStates + host rejection matrix (E2E 26)
    // -----------------------------------------------------------------------
    const SeedSpec = struct { id: []const u8, name: []const u8, state: core.NodeState };
    for ([_]SeedSpec{
        .{ .id = "ws_mat_creating01", .name = "ws-creating", .state = .creating },
        .{ .id = "ws_mat_deleting01", .name = "ws-deleting", .state = .deleting },
        .{ .id = "ws_mat_corrupt001", .name = "ws-corrupted", .state = .corrupted },
    }) |s| {
        const wp = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, s.id, "work" });
        defer gpa.free(wp);
        const ip = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, s.id, "index" });
        defer gpa.free(ip);
        try store.insertWorkspace(&db, .{
            .node_id = s.id,
            .repo_id = repo_rec.repo_id,
            .name = s.name,
            .state = s.state,
            .backend_used = .apfs_clonefile,
            .work_path = wp,
            .index_path = ip,
            .base_commit_sha = &head_sha,
            .cursor_commit_sha = &head_sha,
            .origin_kind = .host,
            .created_at_ms = 1,
            .updated_at_ms = 1,
        });
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "snap", "host", "-m", "x", "--json" }, .usage_or_config, "INVALID_NAME");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "host", "host@HEAD", "--json" }, .usage_or_config, "INVALID_NAME");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", "host", "--branch", "metafs/x", "-m", "x", "--json" }, .usage_or_config, "INVALID_NAME");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "exec", "host", "--json", "--", "true" }, .usage_or_config, "INVALID_NAME");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "warm", "host", "--dry-run", "--json", "--", "true" }, .usage_or_config, "NO_WARM_DIRS_CONFIGURED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "host", "--json" }, .usage_or_config, "INVALID_NAME");
    for ([_][:0]const u8{ "ws-creating", "ws-deleting", "ws-corrupted" }) |ws| {
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "snap", ws, "-m", "x", "--json" }, .state_conflict, "INVALID_STATE");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", ws, "ws-creating@base", "--json" }, .state_conflict, "INVALID_STATE");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", ws, "--branch", "metafs/x", "-m", "x", "--json" }, .state_conflict, "INVALID_STATE");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "exec", ws, "--json", "--", "true" }, .state_conflict, "INVALID_STATE");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "warm", ws, "--dry-run", "--json", "--", "true" }, .state_conflict, "INVALID_STATE");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "fork", ws, "child-x", "--json" }, .state_conflict, "INVALID_STATE");
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "ws-creating", "--json" }, .state_conflict, "INVALID_STATE");
    for ([_][:0]const u8{ "ws-corrupted", "ws-deleting" }) |nm| {
        const r = try h.runCli(&.{ "metafs", "rm", nm, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "ws-creating", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // -----------------------------------------------------------------------
    // 2. Locked orphan base ref fails rm with GIT_FAILED + corrupted + needs_doctor (E2E 37)
    // -----------------------------------------------------------------------
    {
        const nid = "ws_deadf000000001";
        const work_p = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, nid, "work" });
        defer gpa.free(work_p);
        const idx_p = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, nid, "index" });
        defer gpa.free(idx_p);
        try store.insertWorkspace(&db, .{
            .node_id = nid,
            .repo_id = repo_rec.repo_id,
            .name = "stuck-ref-lock",
            .state = .corrupted,
            .backend_used = .apfs_clonefile,
            .work_path = work_p,
            .index_path = idx_p,
            .base_commit_sha = &head_sha,
            .cursor_commit_sha = &head_sha,
            .origin_kind = .host,
            .created_at_ms = 2,
            .updated_at_ms = 2,
        });
        const base_ref = try git.formatBaseRef(gpa, nid);
        defer gpa.free(base_ref);
        try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, base_ref, head_sha, git.zero_sha, &h.env_map);
        const lock_path = try std.fmt.allocPrint(gpa, "{s}/{s}.lock", .{ repo_rec.git_dir_path, base_ref });
        defer gpa.free(lock_path);
        if (Dir.path.dirname(lock_path)) |d| try Dir.cwd().createDirPath(h.io, d);
        try Dir.cwd().writeFile(h.io, .{ .sub_path = lock_path, .data = "" });
        {
            const r = try h.runCli(&.{ "metafs", "rm", "stuck-ref-lock", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.git_conflict, r.code);
            try std.testing.expect(std.mem.indexOf(u8, r.stdout, "GIT_FAILED") != null);
        }
        var n_after = (try h.getHydratedWs(gpa, &db, nid)).?;
        defer n_after.deinit(gpa);
        try std.testing.expect(n_after.state == .corrupted);
        const op_st = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE node_id='ws_deadf000000001' ORDER BY started_at_ms DESC LIMIT 1;")).?;
        defer gpa.free(op_st);
        try std.testing.expectEqualStrings("needs_doctor", op_st);
        var check = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", base_ref }, true, &h.env_map);
        defer check.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), check.exit_code);
        Dir.cwd().deleteFile(h.io, lock_path) catch {};
        {
            const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }
        {
            const r = try h.runCli(&.{ "metafs", "rm", "stuck-ref-lock", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }
    }

    // -----------------------------------------------------------------------
    // 3. Busy-parent fork reject (NODE_BUSY) + committed auto-snap op (E2E 27)
    // -----------------------------------------------------------------------
    var parent_id: []u8 = undefined;
    var parent_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "parent", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        parent_id = try gpa.dupe(u8, d.get("node_id").?.string);
        parent_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(parent_id);
    defer gpa.free(parent_work);

    try h.writeFile(parent_work, "src.txt", "dirty-before-fork\n");
    try store.beginOp(&db, "op_parent_busy01", repo_rec.repo_id, parent_id, .snap, .write_snap, "{}", store.currentPid(), 1);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "fork", "parent", "kid-blocked", "--json" }, .state_conflict, "NODE_BUSY");
    try std.testing.expect((try store.getWorkspaceByName(gpa, &db, repo_rec.repo_id, "kid-blocked")) == null);
    {
        const p_head_ref = try git.formatHeadRef(gpa, parent_id);
        defer gpa.free(p_head_ref);
        var rev = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", p_head_ref }, true, &h.env_map);
        defer rev.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), rev.exit_code);
    }
    try store.finishOp(&db, "op_parent_busy01", .aborted, "cleared", 2);
    {
        const r = try h.runCli(&.{ "metafs", "fork", "parent", "kid-ok", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        var saw_auto = false;
        for (j.value.object.get("effects").?.object.get("snapshots_created").?.array.items) |s| {
            if (std.mem.eql(u8, s.object.get("reason").?.string, "auto_snap_source")) saw_auto = true;
        }
        try std.testing.expect(saw_auto);
    }
    try std.testing.expect((try db.queryInt("SELECT COUNT(*) FROM op_journal WHERE op_type = 'snap' AND status = 'committed' AND step = 'ref_written';")) >= 1);

    // -----------------------------------------------------------------------
    // 4. Combined sys doctor --repair matrix: E2E 6, 21, 27, 56 (1-3), 58 (F)
    //    (Dead create/rm/snap/cursor-next failpoints are exercised in Synthesis 2.)
    // -----------------------------------------------------------------------
    var cn_a_id: []u8 = undefined;
    var cn_b_id: []u8 = undefined;
    var bad_ref_id: []u8 = undefined;
    for ([_]struct { nm: [:0]const u8, out: *[]u8 }{
        .{ .nm = "cn-promote", .out = &cn_a_id },
        .{ .nm = "cn-reclaim", .out = &cn_b_id },
        .{ .nm = "bad-ref-ws", .out = &bad_ref_id },
    }) |spec| {
        const r = try h.runCli(&.{ "metafs", "create", spec.nm, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        spec.out.* = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
    }
    defer gpa.free(cn_a_id);
    defer gpa.free(cn_b_id);
    defer gpa.free(bad_ref_id);

    // 4d. OpType matrix: .snap non-ready orphan head ref, .restore & .export dead ops, live-PID creating node.
    const sn_n = "ws_doc_snap_nr01";
    try store.insertWorkspace(&db, .{
        .node_id = sn_n,
        .repo_id = repo_rec.repo_id,
        .name = "doc-snap-nr",
        .state = .corrupted,
        .backend_used = .apfs_clonefile,
        .work_path = "/tmp/nonexistent",
        .index_path = "/tmp/nonexistent-index",
        .base_commit_sha = &head_sha,
        .cursor_commit_sha = &head_sha,
        .origin_kind = .host,
        .created_at_ms = 1,
        .updated_at_ms = 1,
    });
    const bad_head_ref = try git.formatHeadRef(gpa, sn_n);
    defer gpa.free(bad_head_ref);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, bad_head_ref, head_sha, git.zero_sha, &h.env_map);
    const bad_snap_pl = try std.fmt.allocPrint(gpa, "{{\"seq\":1,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\"}}", .{ bad_head_ref, git.zero_sha });
    defer gpa.free(bad_snap_pl);
    try store.beginOp(&db, "op_doc_snap_nr01", repo_rec.repo_id, sn_n, .snap, .write_snap, bad_snap_pl, 999_999_999, 5);
    try store.updateOpStep(&db, "op_doc_snap_nr01", .ref_written, bad_snap_pl, 5);
    try store.markOpStatus(&db, "op_doc_snap_nr01", .needs_doctor, "non-ready", 5);
    try store.beginOp(&db, "op_doc_rs0000001", repo_rec.repo_id, null, .restore, .checkout, "{}", 999_999_999, 6);
    try store.beginOp(&db, "op_doc_ex0000001", repo_rec.repo_id, null, .@"export", .export_branch, "{}", 999_999_999, 7);
    try store.insertWorkspace(&db, .{
        .node_id = "ws_live_create01",
        .repo_id = repo_rec.repo_id,
        .name = "live-creating",
        .state = .creating,
        .backend_used = .apfs_clonefile,
        .work_path = "/tmp/live",
        .index_path = "/tmp/live-index",
        .base_commit_sha = &head_sha,
        .cursor_commit_sha = &head_sha,
        .origin_kind = .host,
        .created_at_ms = 1,
        .updated_at_ms = 1,
    });
    try store.beginOp(&db, "op_live_create01", repo_rec.repo_id, "ws_live_create01", .create, .clone_tree, "{}", store.currentPid(), 8);

    // 4e. Orphan cursor-next promote & reclaim, non-refs/metafs/ payload ref refusal (E2E 56 / B.8).
    const cn_a = try git.formatCursorNextRef(gpa, cn_a_id);
    defer gpa.free(cn_a);
    const cur_a = try git.formatCursorRef(gpa, cn_a_id);
    defer gpa.free(cur_a);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, cn_a, head_sha, git.zero_sha, &h.env_map);
    const cn_b = try git.formatCursorNextRef(gpa, cn_b_id);
    defer gpa.free(cn_b);
    const tree_b = try git.resolveTreeSha(gpa, h.io, repo_rec.git_dir_path, head_sha, &h.env_map);
    var other_res = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "commit-tree", &tree_b, "-p", &head_sha, "-m", "other" }, false, &h.env_map);
    defer other_res.deinit(gpa);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, cn_b, git.parseShaHex(other_res.stdout).?, git.zero_sha, &h.env_map);
    const bad_ref_pl = try std.fmt.allocPrint(gpa, "{{\"seq\":1,\"git_ref\":\"refs/heads/main\",\"expected_old_sha\":\"{s}\"}}", .{git.zero_sha});
    defer gpa.free(bad_ref_pl);
    try store.beginOp(&db, "op_bad_ref_b8", repo_rec.repo_id, bad_ref_id, .snap, .write_snap, bad_ref_pl, 999_999_999, 9);
    try store.updateOpStep(&db, "op_bad_ref_b8", .ref_written, bad_ref_pl, 9);

    // 4f. Corrupted Layer-2 barrier (E2E 58 / F) + stale root .work.tmp.* (E2E 6, 21).
    const l2_path = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".git" });
    defer gpa.free(l2_path);
    const l2_z = try gpa.dupeZ(u8, l2_path);
    defer gpa.free(l2_z);
    if (@hasDecl(std.c, "chmod")) _ = std.c.chmod(l2_z.ptr, 0o644);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = l2_path, .data = "corrupted\n" });

    const tmp_stage = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".work.tmp.crash" });
    defer gpa.free(tmp_stage);
    try Dir.cwd().createDirPath(h.io, tmp_stage);
    try backdatePathMtimeHours(h.io, tmp_stage, 2);

    // Read-only doctor detects issues before repair (E2E 6).
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(!data.get("healthy").?.bool);
        try std.testing.expect(data.get("stuck_nodes_found").?.integer >= 1);
        try std.testing.expectEqual(@as(i64, 1), data.get("orphan_temp_dirs_found").?.integer);
    }

    // Repair resolves all repairable faults and reports healthy=false because op_bad_ref_b8 stays needs_doctor.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(!data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 0), data.get("stuck_nodes_marked_corrupted").?.integer);
        try std.testing.expectEqual(@as(i64, 0), data.get("deleting_nodes_finished").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("orphan_temp_dirs_removed").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("live_pending_ops").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("cursor_next_promoted").?.integer);
        try std.testing.expectEqual(@as(i64, 2), data.get("cursor_next_reclaimed").?.integer);
        try std.testing.expect(j.value.object.get("effects").?.object.get("refs_deleted").?.array.items.len >= 1);
    }
    try std.testing.expect(!h.fileExists(repo_rec.ws_root_path, ".work.tmp.crash"));
    for ([_][]const u8{ "op_doc_snap_nr01", "op_doc_rs0000001", "op_doc_ex0000001" }) |oid| {
        const sql = try std.fmt.allocPrintSentinel(gpa, "SELECT status FROM op_journal WHERE op_id='{s}';", .{oid}, 0);
        defer gpa.free(sql);
        const st = (try db.queryTextAlloc(gpa, sql)).?;
        defer gpa.free(st);
        try std.testing.expectEqualStrings("aborted", st);
    }
    {
        const bad_st = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id = 'op_bad_ref_b8';")).?;
        defer gpa.free(bad_st);
        try std.testing.expectEqualStrings("needs_doctor", bad_st);
        try std.testing.expect((try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, "refs/heads/main", &h.env_map)) != null);
    }
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, cn_a, &h.env_map)) == null);
    try std.testing.expectEqualStrings(&head_sha, &(try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, cur_a, &h.env_map)).?);
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, cn_b, &h.env_map)) == null);
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, bad_head_ref, &h.env_map)) == null);
    {
        const l2_after = try Dir.cwd().readFileAlloc(h.io, l2_path, gpa, .limited(256));
        defer gpa.free(l2_after);
        try std.testing.expect(std.mem.indexOf(u8, l2_after, "not a git repository") != null);
    }
    var live_node = (try h.getHydratedWs(gpa, &db, "ws_live_create01")).?;
    defer live_node.deinit(gpa);
    try std.testing.expectEqual(core.NodeState.creating, live_node.state);

    // -----------------------------------------------------------------------
    // 5. gc & doctor --repair respect NodeLock & age threshold for .work.tmp.* (E2E 52 / B.4)
    // -----------------------------------------------------------------------
    {
        const locks_dir = try h.projectLocksDir(gpa);
        defer gpa.free(locks_dir);
        const node_dir = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, cn_a_id });
        defer gpa.free(node_dir);
        const locked_tmp = try Dir.path.join(gpa, &.{ node_dir, ".work.tmp.locked" });
        defer gpa.free(locked_tmp);
        const root_fresh = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".work.tmp.fresh" });
        defer gpa.free(root_fresh);
        const root_stale_gc = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".work.tmp.stale_gc" });
        defer gpa.free(root_stale_gc);
        const root_stale_doc = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".work.tmp.stale_doc" });
        defer gpa.free(root_stale_doc);
        try Dir.cwd().createDirPath(h.io, locked_tmp);
        try Dir.cwd().createDirPath(h.io, root_fresh);
        try Dir.cwd().createDirPath(h.io, root_stale_gc);
        try backdatePathMtimeHours(h.io, root_stale_gc, 2);

        var holder = (try store.NodeLock.tryAcquire(h.io, locks_dir, cn_a_id)).?;
        defer holder.release();
        {
            const r = try h.runCli(&.{ "metafs", "sys", "gc", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("orphan_temp_dirs_removed").?.integer);
        }
        try std.testing.expect(h.fileExists(node_dir, ".work.tmp.locked"));
        try std.testing.expect(h.fileExists(repo_rec.ws_root_path, ".work.tmp.fresh"));
        try std.testing.expect(!h.fileExists(repo_rec.ws_root_path, ".work.tmp.stale_gc"));

        try Dir.cwd().createDirPath(h.io, root_stale_doc);
        try backdatePathMtimeHours(h.io, root_stale_doc, 2);
        {
            const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("orphan_temp_dirs_removed").?.integer);
        }
        try std.testing.expect(h.fileExists(node_dir, ".work.tmp.locked"));
        try std.testing.expect(h.fileExists(repo_rec.ws_root_path, ".work.tmp.fresh"));
        try std.testing.expect(!h.fileExists(repo_rec.ws_root_path, ".work.tmp.stale_doc"));
    }

    // -----------------------------------------------------------------------
    // 6. needs_doctor blocks writes, pre-ref fail aborts, revert_ok=false preserves branch/<seq> (E2E 33)
    // -----------------------------------------------------------------------
    try h.writeFile(parent_work, "src.txt", "c1\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "parent", "-m", "c1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.writeFile(parent_work, "src.txt", "c2\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "parent", "-m", "c2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "parent", "parent@ckpt-1", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try store.beginOp(&db, "op_nd_block", repo_rec.repo_id, parent_id, .snap, .write_snap, "{}", 999_999_999, 10);
    try store.finishOp(&db, "op_nd_block", .needs_doctor, "blocked", 11);
    for ([_][]const [:0]const u8{
        &.{ "metafs", "snap", "parent", "-m", "x", "--json" },
        &.{ "metafs", "restore", "parent", "parent@base", "--json" },
        &.{ "metafs", "export", "parent", "--branch", "metafs/blk", "-m", "blocked", "--json" },
        &.{ "metafs", "rm", "parent", "--discard-unexported", "--json" },
    }) |argv| {
        const r = try h.runCli(argv);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "NODE_BUSY") != null);
    }
    try store.finishOp(&db, "op_nd_block", .aborted, "cleared", 12);

    var p_rec = (try h.getHydratedWs(gpa, &db, parent_id)).?;
    defer p_rec.deinit(gpa);
    const orig_idx = try Dir.cwd().readFileAlloc(h.io, p_rec.index_path, gpa, .limited(1024 * 1024));
    defer gpa.free(orig_idx);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = p_rec.index_path, .data = "NOPE_CORRUPT_INDEX" });
    try h.writeFile(parent_work, "src.txt", "c3-fail\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "parent", "-m", "fail-pre-ref", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expect(r.code != .ok);
    }
    {
        const st_fail = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_type='snap' ORDER BY started_at_ms DESC LIMIT 1;")).?;
        defer gpa.free(st_fail);
        try std.testing.expectEqualStrings("aborted", st_fail);
    }
    try Dir.cwd().writeFile(h.io, .{ .sub_path = p_rec.index_path, .data = orig_idx });

    const p_head_ref = try git.formatHeadRef(gpa, parent_id);
    defer gpa.free(p_head_ref);
    const p_head_sha = (try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, p_head_ref, &h.env_map)).?;
    var p_c1 = (try store.getSnapshotCacheBySeq(gpa, &db, parent_id, 1)).?;
    defer p_c1.deinit(gpa);
    try store.transitionWorkspaceState(&db, parent_id, .ready, .corrupted, 24);
    const br98 = try git.formatBranchRef(gpa, parent_id, 98);
    defer gpa.free(br98);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, br98, p_head_sha, git.zero_sha, &h.env_map);
    const rv_pl = try std.fmt.allocPrint(gpa, "{{\"seq\":6,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\",\"pin_ref\":\"{s}\",\"pin_sha\":\"{s}\"}}", .{ p_head_ref, p_c1.git_commit_sha, br98, p_head_sha });
    defer gpa.free(rv_pl);
    try store.beginOp(&db, "op_rv_fail", repo_rec.repo_id, parent_id, .snap, .write_snap, rv_pl, 999_999_999, 25);
    try store.finishOp(&db, "op_rv_fail", .needs_doctor, "rv-fail", 26);
    const head_lock = try std.fmt.allocPrint(gpa, "{s}/{s}.lock", .{ repo_rec.git_dir_path, p_head_ref });
    defer gpa.free(head_lock);
    if (Dir.path.dirname(head_lock)) |d| try Dir.cwd().createDirPath(h.io, d);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = head_lock, .data = "" });
    defer Dir.cwd().deleteFile(h.io, head_lock) catch {};
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var pcheck = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", br98 }, true, &h.env_map);
        defer pcheck.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), pcheck.exit_code);
        const st_rv = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_rv_fail';")).?;
        defer gpa.free(st_rv);
        try std.testing.expectEqualStrings("needs_doctor", st_rv);
    }
    try core.rv.expectHitSince(rv_before, .doctor_repair_snap_revert);
}

test "E2E Doctor 2: --rebuild-cache Stop Rules 1 & 2, Skip Rule, legacy v0.3.0 preservation, and MISSING_BASE -> corrupted" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();
    var h = try Harness.init(gpa);
    defer h.deinit();

    // Add a second host commit without MetaFS-Node trailer (Stop Rule 2 target).
    try h.writeFile(h.repo_root, "src.txt", "host-rev-2\n");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "src.txt" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "host commit 2",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }
    var host2_res = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
    defer host2_res.deinit(gpa);
    const host2_sha = git.parseShaHex(host2_res.stdout).?;

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    var n1_id: []u8 = undefined;
    var n1_work: []u8 = undefined;
    var n2_work: []u8 = undefined;
    var leg_id: []u8 = undefined;
    var leg_base: [40]u8 = undefined;
    var miss_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "n1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        n1_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
        n1_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(n1_id);
    defer gpa.free(n1_work);
    {
        const r = try h.runCli(&.{ "metafs", "create", "n2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        n2_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(n2_work);
    {
        const r = try h.runCli(&.{ "metafs", "create", "legacy-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        leg_id = try gpa.dupe(u8, d.get("node_id").?.string);
        leg_base = git.parseShaHex(d.get("base_commit_sha").?.string).?;
    }
    defer gpa.free(leg_id);
    {
        const r = try h.runCli(&.{ "metafs", "create", "miss-base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        miss_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
    }
    defer gpa.free(miss_id);

    // n2 creates foreign snapshots and pins n2-s2.
    try h.writeFile(n2_work, "src.txt", "n2-s1\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "n2", "-m", "n2-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.writeFile(n2_work, "src.txt", "n2-s2\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "n2", "-m", "n2-2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "pin", "n2@ckpt-2", "n2-s2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // n1: snap s1 -> restore host@HEAD (Stop Rule 2) + snap s2 -> restore pin:n2-s2 (Skip Rule) + snap s3.
    try h.writeFile(n1_work, "src.txt", "n1-s1\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "n1", "-m", "n1-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const host_sel = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{host2_sha}, 0);
    defer gpa.free(host_sel);
    {
        const r = try h.runCli(&.{ "metafs", "restore", "n1", host_sel, "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.writeFile(n1_work, "src.txt", "n1-after-host\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "n1", "-m", "n1-2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "n1", "pin:n2-s2", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.writeFile(n1_work, "src.txt", "n1-after-n2\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "n1", "-m", "n1-3", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);

    // Seed untagged v0.3.0 commits on legacy-ws (E2E 51 / A.3).
    const base_tree = try git.resolveTreeSha(gpa, h.io, repo_rec.git_dir_path, leg_base, &h.env_map);
    var c1_res = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "commit-tree", &base_tree, "-p", &leg_base, "-m", "v03-ckpt-1" }, false, &h.env_map);
    defer c1_res.deinit(gpa);
    const c1_sha = git.parseShaHex(c1_res.stdout).?;
    var c2_res = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "commit-tree", &base_tree, "-p", &c1_sha, "-m", "v03-ckpt-2" }, false, &h.env_map);
    defer c2_res.deinit(gpa);
    const c2_sha = git.parseShaHex(c2_res.stdout).?;
    var dead_res = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "commit-tree", &base_tree, "-p", &leg_base, "-m", "unreachable-old" }, false, &h.env_map);
    defer dead_res.deinit(gpa);
    const dead_sha = git.parseShaHex(dead_res.stdout).?;
    const leg_head = try git.formatHeadRef(gpa, leg_id);
    defer gpa.free(leg_head);
    const leg_br2 = try std.fmt.allocPrint(gpa, "refs/metafs/nodes/{s}/branch/2", .{leg_id});
    defer gpa.free(leg_br2);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, leg_head, c1_sha, git.zero_sha, &h.env_map);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, leg_br2, c2_sha, git.zero_sha, &h.env_map);
    try store.replaceSnapshotCacheForNode(&db, leg_id, &.{
        .{ .node_id = leg_id, .seq = 0, .git_commit_sha = &leg_base, .kind = .base, .parent_commit_sha = null, .message = "base", .files_changed = 0, .born_dirty = false, .created_at_ms = 1 },
        .{ .node_id = leg_id, .seq = 1, .git_commit_sha = &c1_sha, .kind = .snap, .parent_commit_sha = &leg_base, .message = "legacy-1", .files_changed = 1, .born_dirty = false, .created_at_ms = 2 },
        .{ .node_id = leg_id, .seq = 2, .git_commit_sha = &c2_sha, .kind = .snap, .parent_commit_sha = &c1_sha, .message = "legacy-2", .files_changed = 2, .born_dirty = false, .created_at_ms = 3 },
        .{ .node_id = leg_id, .seq = 9, .git_commit_sha = &dead_sha, .kind = .snap, .parent_commit_sha = &leg_base, .message = "unreachable", .files_changed = 0, .born_dirty = false, .created_at_ms = 4 },
    });

    // Delete n1's cache (Stop Rules 1 & 2 + Skip Rule) and run first --rebuild-cache.
    {
        var del = try db.prepare("DELETE FROM snapshot_cache WHERE node_id != ?;");
        defer del.deinit();
        try del.bindText(1, leg_id);
        try del.execDone();
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--rebuild-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "sys doctor");
        try std.testing.expect(d.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 4), d.get("cache_nodes_rebuilt").?.integer);
        try std.testing.expectEqual(@as(usize, 0), d.get("cache_trailer_mismatches").?.array.items.len);
        try std.testing.expectEqual(@as(usize, 0), d.get("duplicate_seq_conflicts").?.array.items.len);
    }

    // Verify n1 Stop/Skip Rules.
    {
        const rows = try store.listSnapshotCache(gpa, &db, n1_id);
        defer store.freeRecords(store.SnapshotCacheRecord, gpa, rows);
        var saw_base = false;
        var saw_s1 = false;
        var saw_s2 = false;
        var saw_s3 = false;
        for (rows) |row| {
            if (row.seq == 0) saw_base = true;
            if (row.seq == 1) saw_s1 = true;
            if (row.seq == 2) saw_s2 = true;
            if (row.seq == 3) saw_s3 = true;
            try std.testing.expect(!std.mem.eql(u8, row.git_commit_sha, &host2_sha) or row.seq == 0);
        }
        try std.testing.expect(saw_base and saw_s1 and saw_s2 and saw_s3);
        var n1_ws = (try h.getHydratedWs(gpa, &db, n1_id)).?;
        defer n1_ws.deinit(gpa);
        try std.testing.expect(n1_ws.next_seq >= 4);
    }
    // Verify legacy-ws kept reachable untagged v0.3.0 rows and pruned unreachable seq=9.
    {
        var r1 = (try store.getSnapshotCacheBySeq(gpa, &db, leg_id, 1)).?;
        defer r1.deinit(gpa);
        try std.testing.expectEqualStrings(&c1_sha, r1.git_commit_sha);
        try std.testing.expectEqualStrings("legacy-1", r1.message);
        var r2 = (try store.getSnapshotCacheBySeq(gpa, &db, leg_id, 2)).?;
        defer r2.deinit(gpa);
        try std.testing.expectEqualStrings(&c2_sha, r2.git_commit_sha);
        try std.testing.expectEqualStrings("legacy-2", r2.message);
        try std.testing.expect((try store.getSnapshotCacheBySeq(gpa, &db, leg_id, 9)) == null);
    }

    // MISSING_BASE -> transitions ready -> corrupted and reports healthy == false (E2E 56 / B.8 part 4).
    const base_miss = try git.formatBaseRef(gpa, miss_id);
    defer gpa.free(base_miss);
    try git.deleteRefCas(gpa, h.io, repo_rec.git_dir_path, base_miss, leg_base, &h.env_map);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--rebuild-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(!data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), data.get("stuck_nodes_marked_corrupted").?.integer);
    }
    var wc = (try h.getHydratedWs(gpa, &db, miss_id)).?;
    defer wc.deinit(gpa);
    try std.testing.expectEqual(core.NodeState.corrupted, wc.state);
    try core.rv.expectAllHitSince(rv_before, &.{
        .doctor_rebuild_cache_from_git,
        .restore_external_direct_cursor,
    });
}

test "E2E Doctor: migrates legacy bare=true .metafs/.git and wildcard .metafs/.gitignore in place" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const repo_store = try h.repoStorePath(gpa);
    defer gpa.free(repo_store);
    const l1_cfg = try Dir.path.join(gpa, &.{ repo_store, ".git", "config" });
    defer gpa.free(l1_cfg);
    const l1_cfg_z = try gpa.dupeZ(u8, l1_cfg);
    defer gpa.free(l1_cfg_z);
    if (@hasDecl(std.c, "chmod")) _ = std.c.chmod(l1_cfg_z.ptr, 0o644);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = l1_cfg, .data = "[core]\n\trepositoryformatversion = 0\n\tbare = true\n" });
    try h.writeFile(repo_store, ".gitignore", "*\n");

    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("data").?.object.get("healthy").?.bool);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("healthy").?.bool);
    }
    const upgraded_cfg = try h.readFile(repo_store, ".git/config");
    defer gpa.free(upgraded_cfg);
    try std.testing.expect(std.mem.indexOf(u8, upgraded_cfg, "bare = false") != null);
    try std.testing.expect(!h.fileExists(repo_store, ".gitignore"));
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("healthy").?.bool);
    }
}

test "E2E Doctor: Step 4b deduplicates shared warm_dir parents and warns on legacy v1 leftovers" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".metafs.json",
        \\{"version":2,"warm_dirs":[{"path":"apps/a/target"},{"path":"apps/a/cache"}]}
    );
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", ".metafs.json" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "shared parent warm dirs",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ws_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "ws-dup", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(ws_work);

    try h.writeFile(ws_work, "apps/a/target.metafs-seed.99999999.0/junk", "x");
    const repo_store = try h.repoStorePath(gpa);
    defer gpa.free(repo_store);
    try h.writeFile(repo_store, "warm/zig-warm-cache/old.bin", "legacy");

    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(!data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), data.get("orphan_temp_dirs_found").?.integer);
        var saw_legacy = false;
        for (j.value.object.get("warnings").?.array.items) |w| {
            if (std.mem.indexOf(u8, w.string, "zig-warm-cache") != null) saw_legacy = true;
        }
        try std.testing.expect(saw_legacy);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), data.get("orphan_temp_dirs_removed").?.integer);
    }
}

test "E2E Doctor: surfaces .corrupted rows as unhealthy and repairs .corrupted ghosts + repo-scoped leaked host tokens without touching peer repos (3B)" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    const base_dir = Dir.path.dirname(h.repo_root).?;
    const repo_b = try Dir.path.join(gpa, &.{ base_dir, "repo_peer_b" });
    defer gpa.free(repo_b);
    try Dir.cwd().createDirPath(h.io, repo_b);
    {
        var r = try git.runGitInCwd(gpa, h.io, repo_b, &.{ "init", "-b", "main" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    try h.writeFile(h.metafs_home, "resources.json", "{\"pools\":{\"workers\":[\"w-peer\",\"w-ghost\"]}}\n");
    const slot_cfg = "{\"version\":2,\"slots\":{\"worker\":{\"kind\":\"pool\",\"scope\":\"host\",\"pool\":\"workers\"}}}\n";
    try h.writeFile(h.repo_root, ".metafs.json", slot_cfg);
    try h.writeFile(repo_b, ".metafs.json", slot_cfg);
    inline for (.{ h.repo_root, repo_b }) |rp| {
        var r1 = try git.runGitInCwd(gpa, h.io, rp, &.{ "add", "." }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, rp, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "pool cfg" }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
        const ri = try h.runCliInDir(rp, &.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(ri.stdout);
        defer gpa.free(ri.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, ri.code);
    }

    // Peer repo_b creates `wb1` holding `"w-peer"` in shared resources.db.
    {
        const r = try h.runCliInDir(repo_b, &.{ "metafs", "create", "wb1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);

    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    var rdb = try store.Db.openFile(rdb_z);
    defer rdb.close();

    // Seed an upgraded-v2.0.2 `.corrupted` ghost row `w2` (no work/ dir, no live refs, leaked host token `tok_ghost_a` owning `"w-ghost"`)
    // AND an `.aborted` create op in Repo A's op_journal owning leaked host port `29876` under `tok_aborted_a`.
    const ghost_id = "ws_ghost_corrupt1";
    const ghost_wp = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ghost_id, "work" });
    defer gpa.free(ghost_wp);
    const ghost_ip = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ghost_id, "index" });
    defer gpa.free(ghost_ip);
    try store.insertWorkspace(&db, .{
        .node_id = ghost_id,
        .repo_id = repo_rec.repo_id,
        .name = "w2",
        .state = .corrupted,
        .backend_used = .apfs_clonefile,
        .work_path = ghost_wp,
        .index_path = ghost_ip,
        .origin_kind = .host,
        .slot = 0,
        .host_alloc_token = "tok_ghost_a",
        .created_at_ms = 10,
        .updated_at_ms = 10,
    });
    try db.exec("INSERT INTO project_slot_allocations (pool_name, item_key, value_json, node_id, slot_key, allocated_at_ms) VALUES ('dbs', '\"db0\"', '\"db0\"', 'ws_ghost_corrupt1', 'db', 10);");
    try rdb.exec("INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, slot_key, allocated_at_ms) VALUES ('workers', '\"w-ghost\"', '\"w-ghost\"', 'tok_ghost_a', 'worker', 10);");
    try rdb.exec("INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, slot_key, allocated_at_ms) VALUES ('__ports__', '29876', '{\"port\":29876}', 'tok_aborted_a', 'api', 11);");
    try store.beginOp(&db, "op_aborted_leak1", repo_rec.repo_id, "ws_gone_node0001", .create, .clone_tree, "{\"seq\":0,\"git_ref\":\"refs/metafs/nodes/ws_gone_node0001/base\",\"expected_old_sha\":\"0000000000000000000000000000000000000000\",\"host_alloc_token\":\"tok_aborted_a\"}", 999_999_999, 11);
    try store.finishOp(&db, "op_aborted_leak1", .aborted, "create failed", 12);

    // 1. Read-only `sys doctor` surfaces `.corrupted` ghost and leaked tokens (`healthy == false`).
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(!data.get("healthy").?.bool);
        try std.testing.expect(data.get("issues").?.array.items.len >= 2);
    }

    // 2. `sys doctor --repair` deletes `.corrupted` ghost `w2`, releases `tok_ghost_a` + `tok_aborted_a`, and leaves peer `repo_b`'s allocation untouched!
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("healthy").?.bool);
    }
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM workspaces WHERE name = 'w2';"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM deleted_workspaces WHERE name = 'w2';"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM project_slot_allocations;"));
    try std.testing.expectEqual(@as(i64, 1), try rdb.queryInt("SELECT COUNT(*) FROM host_resource_allocations;"));
    try std.testing.expectEqual(@as(i64, 1), try rdb.queryInt("SELECT COUNT(*) FROM host_resource_allocations WHERE item_key = '\"w-peer\"';"));

    // 3. `create w2` now succeeds cleanly and claims freed `"w-ghost"`.
    var w2_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "w2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        w2_id = try gpa.dupe(u8, d.get("node_id").?.string);
        try std.testing.expectEqualStrings("w-ghost", d.get("bindings").?.object.get("slots").?.object.get("worker").?.string);
    }
    defer gpa.free(w2_id);

    // 4. A pre-existing `.corrupted` workspace WITH an on-disk `work/` tree is flagged unhealthy and preserved (not auto-deleted) until `metafs rm`.
    try store.transitionWorkspaceState(&db, w2_id, .ready, .corrupted, 99);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("data").?.object.get("healthy").?.bool);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("data").?.object.get("healthy").?.bool);
    }
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM workspaces WHERE name = 'w2' AND state = 'corrupted';"));
    {
        const r = try h.runCli(&.{ "metafs", "rm", "w2", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // 5. Doctor vs live concurrent `NodeLock` + active build lease on `.corrupted` ghost:
    //    `sys doctor --repair` MUST NOT delete or release `host_alloc_token` while an active build lease
    //    or live `NodeLock` is held, preventing port/pool double-lease races!
    const busy_ghost_id = "ws_busy_corrupt01";
    const busy_ghost_wp = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, busy_ghost_id, "work" });
    defer gpa.free(busy_ghost_wp);
    const busy_ghost_ip = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, busy_ghost_id, "index" });
    defer gpa.free(busy_ghost_ip);
    try store.insertWorkspace(&db, .{
        .node_id = busy_ghost_id,
        .repo_id = repo_rec.repo_id,
        .name = "w-busy-ghost",
        .state = .corrupted,
        .backend_used = .apfs_clonefile,
        .work_path = busy_ghost_wp,
        .index_path = busy_ghost_ip,
        .origin_kind = .host,
        .slot = 0,
        .host_alloc_token = "tok_busy_ghost",
        .created_at_ms = 20,
        .updated_at_ms = 20,
    });
    try rdb.exec("INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, slot_key, allocated_at_ms) VALUES ('workers', '\"w-ghost\"', '\"w-ghost\"', 'tok_busy_ghost', 'worker', 20);");

    var live_holder = try std.process.spawn(h.io, .{ .argv = &.{ "sleep", "30" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer {
        _ = std.c.kill(live_holder.id.?, std.posix.SIG.KILL);
        _ = live_holder.wait(h.io) catch {};
    }
    const lpid: i64 = @intCast(live_holder.id.?);
    const lstart = store.getProcessStartTimeMs(lpid) orelse return error.TestUnexpectedResult;
    {
        var ins = try rdb.prepare("INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode) VALUES (?, ?, 'tok_busy_ghost', 1, 512, 20, 20, 'pooled');");
        defer ins.deinit();
        try ins.bindInt64(1, lpid);
        try ins.bindInt64(2, lstart);
        try ins.execDone();
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("data").?.object.get("healthy").?.bool);
    }
    // Both `.corrupted` row and its `"w-ghost"` host allocation remain intact while lease is alive!
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM workspaces WHERE node_id = 'ws_busy_corrupt01';"));
    try std.testing.expectEqual(@as(i64, 1), try rdb.queryInt("SELECT COUNT(*) FROM host_resource_allocations WHERE owner_token = 'tok_busy_ghost';"));

    // Once lease is gone, also verify a concurrently held `NodeLock` still defers doctor cleanup;
    // releasing `NodeLock` then lets `doctor --repair` clean both row and host token cleanly.
    try rdb.exec("DELETE FROM build_slot_leases WHERE owner_token = 'tok_busy_ghost';");
    const repo_locks = try h.projectLocksDir(gpa);
    defer gpa.free(repo_locks);
    {
        var held_lock = try store.NodeLock.acquire(h.io, repo_locks, busy_ghost_id);
        defer held_lock.release();
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM workspaces WHERE node_id = 'ws_busy_corrupt01';"));
        try std.testing.expectEqual(@as(i64, 1), try rdb.queryInt("SELECT COUNT(*) FROM host_resource_allocations WHERE owner_token = 'tok_busy_ghost';"));
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("healthy").?.bool);
    }
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM workspaces WHERE node_id = 'ws_busy_corrupt01';"));
    try std.testing.expectEqual(@as(i64, 0), try rdb.queryInt("SELECT COUNT(*) FROM host_resource_allocations WHERE owner_token = 'tok_busy_ghost';"));

    // 6. Actionable self-correcting `restore` hint (#37) when an on-disk directory containing preserved ignored files blocks a target file.
    try h.writeFile(h.repo_root, ".gitignore", "*.ign\n");
    {
        var g1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", ".gitignore" }, false);
        defer g1.deinit(gpa);
        var g2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "add gitignore" }, false);
        defer g2.deinit(gpa);
    }
    var w3_work: []u8 = undefined;
    {
        const rc = try h.runCli(&.{ "metafs", "create", "w3", "--json" });
        defer gpa.free(rc.stdout);
        defer gpa.free(rc.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rc.code);
        var jc = try parseJsonTree(gpa, rc.stdout);
        defer jc.deinit();
        w3_work = try gpa.dupe(u8, jc.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(w3_work);

    const src_txt = try Dir.path.join(gpa, &.{ w3_work, "src.txt" });
    defer gpa.free(src_txt);
    try Dir.cwd().deleteFile(h.io, src_txt);
    try h.writeFile(w3_work, "src.txt/keep.ign", "preserved-ignored\n");
    {
        const rr = try h.runCli(&.{ "metafs", "restore", "w3", "w3@base", "--discard-changes", "--json" });
        defer gpa.free(rr.stdout);
        defer gpa.free(rr.stderr);
        try std.testing.expectEqual(core.ExitCode.git_conflict, rr.code);
        var jr = try parseJsonTree(gpa, rr.stdout);
        defer jr.deinit();
        const err_obj = jr.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("GIT_FAILED", err_obj.get("code").?.string);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("message").?.string, "directory") != null);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("hint").?.string, "--clean-ignored") != null);
    }
    {
        const rr_ok = try h.runCli(&.{ "metafs", "restore", "w3", "w3@base", "--discard-changes", "--clean-ignored", "--json" });
        defer gpa.free(rr_ok.stdout);
        defer gpa.free(rr_ok.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rr_ok.code);
    }
}
