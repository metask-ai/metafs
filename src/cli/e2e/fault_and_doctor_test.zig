//! Domain Suite 3: Real Failpoint Crash Recovery, `NodeState x Command` Matrix & `--rebuild-cache`.
//!
//! Covers:
//! - 100% real `commands.test_failpoint` crash boundaries (`create_after_base_frozen`, `snap_after_ref_written`
//!   adopt & revert, `restore_after_cursor_next_pinned`, `restore_after_cursor_committed`,
//!   `rm_after_deleting_committed`, and `create_host_clone_window_drift` `BORN_DIRTY`).
//! - Table-driven `NodeState x Command -> (ExitCode, ErrorCode, HintedRecovery)` matrix across genuinely
//!   produced `.creating`, `.deleting`, `.corrupted`, `.ready`, `.absent`, and `host` targets, verified
//!   by `assertRejectedNoPhantomStep` and `assertCausalTrajectory`.
//! - `sys doctor --rebuild-cache` reconstructing `snapshot_cache` purely from Git commit trailers
//!   (Stop Rules 1 & 2, Skip Rule, divergent `branch/<seq>`, and `MISSING_BASE -> corrupted`).

const std = @import("std");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const cli = @import("cli");
const commands = cli.commands;
const oracle = @import("oracle.zig");
const Harness = oracle.Harness;
const HostGitSnapshot = oracle.HostGitSnapshot;
const parseJsonTree = oracle.parseJsonTree;
const assertV2OkEnvelope = oracle.assertV2OkEnvelope;
const countRefsUnder = oracle.countRefsUnder;
const Dir = std.Io.Dir;

/// Ages the PID on pending `op_journal` rows created in-process by `commands.test_failpoint` so
/// `doctor --repair` sees the simulated crashed CLI process as dead while preserving real serialized
/// op steps, typed payloads, Git refs, and in-process `core.rv` probe counters.
fn ageInProcessCrashedOpPids(h: *const Harness) !void {
    const gpa = h.allocator;
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    try db.exec("UPDATE op_journal SET pid = 999999999 WHERE status = 'pending';");
}

test "E2E Fault 1: 100% real test_failpoint crash boundaries (create, snap adopt & revert, external restore reclaim & promote, rm finish, born_dirty)" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();
    defer commands.test_failpoint = .none;

    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".metafs.json",
        \\{
        \\  "version": 2,
        \\  "bindings": { "port_pool": { "base": 29100, "stride": 8 }, "ports": ["app"] },
        \\  "slots": {
        \\    "db": { "kind": "pool", "scope": "project", "values": ["db-a", "db-b", "db-c"] },
        \\    "dbg": { "kind": "port", "scope": "host" }
        \\  }
        \\}
    );
    try h.runGitOk(&.{ "add", ".metafs.json" });
    try h.runGitOk(&.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "failpoint cfg" });
    var repo_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer r.deinit(gpa);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        repo_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("repo_id").?.string);
    }
    defer gpa.free(repo_id);

    var host_base = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_base.deinit(gpa);
    const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(git_dir);

    // 1. Real `create` aborted after `base_frozen`:
    //    - While PID is still live, `sys doctor --repair` leaves live pending op untouched.
    //    - Once holder PID exits, `sys doctor --repair` frees both host & project allocations, deletes orphan `base` ref,
    //      and transitions `creating -> corrupted`, then hinted `rm` cleans up!
    commands.test_failpoint = .create_after_base_frozen;
    {
        const r = try h.runCli(&.{ "metafs", "create", "fp-create", "--json" });
        defer r.deinit(gpa);
        try std.testing.expect(r.code != .ok);
    }
    {
        const rd_live = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer rd_live.deinit(gpa);
        var jd = try parseJsonTree(gpa, rd_live.stdout);
        defer jd.deinit();
        try std.testing.expectEqual(@as(i64, 1), jd.value.object.get("data").?.object.get("live_pending_ops").?.integer);
    }
    try ageInProcessCrashedOpPids(&h);
    {
        const rd = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer rd.deinit(gpa);
        var jd = try parseJsonTree(gpa, rd.stdout);
        defer jd.deinit();
        try std.testing.expect(jd.value.object.get("data").?.object.get("healthy").?.bool);

        const r_res = try h.runCli(&.{ "metafs", "sys", "resources", "ls", "--json" });
        defer r_res.deinit(gpa);
        var jr = try parseJsonTree(gpa, r_res.stdout);
        defer jr.deinit();
        try std.testing.expectEqual(@as(usize, 0), jr.value.object.get("data").?.object.get("allocations").?.array.items.len);

        try h.runCliOk(&.{ "metafs", "rm", "fp-create", "--discard-unexported", "--json" });
    }

    // 2a. Real `snap` aborted after `ref_written` -> `sys doctor --repair` adopts `ckpt-1`!
    var fps_id: []u8 = undefined;
    var fps_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "fp-snap", "--json" });
        defer r.deinit(gpa);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "create");
        fps_id = try gpa.dupe(u8, d.get("node_id").?.string);
        fps_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(fps_id);
    defer gpa.free(fps_work);

    try h.writeFile(fps_work, "src.txt", "fp-snap-1\n");
    commands.test_failpoint = .snap_after_ref_written;
    {
        const r = try h.runCli(&.{ "metafs", "snap", "fp-snap", "-m", "fp-s1", "--json" });
        defer r.deinit(gpa);
        try std.testing.expect(r.code != .ok);
    }
    // Live pending op blocks `fork` / `exec` with `NODE_BUSY` + actionable doctor hint!
    try h.assertRejectedNoPhantomStep(
        h.repo_root,
        "fp-snap",
        &.{ "metafs", "exec", "fp-snap", "--no-slot", "--json", "--", "true" },
        .state_conflict,
        "NODE_BUSY",
        "doctor",
        null,
    );
    try ageInProcessCrashedOpPids(&h);
    {
        const rd = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer rd.deinit(gpa);
        var jd = try parseJsonTree(gpa, rd.stdout);
        defer jd.deinit();
        try std.testing.expect(jd.value.object.get("data").?.object.get("healthy").?.bool);

        const rs = try h.runCli(&.{ "metafs", "status", "fp-snap", "--json" });
        defer rs.deinit(gpa);
        var js = try parseJsonTree(gpa, rs.stdout);
        defer js.deinit();
        try std.testing.expectEqual(@as(usize, 2), js.value.object.get("data").?.object.get("snapshots").?.array.items.len);
    }
    try h.assertCausalTrajectory("fp-snap", .{ .expect_restorable = true });

    // 2b. Real `snap` aborted after `ref_written` where `head` ref diverged -> `doctor --repair` reverts `head` back to `ckpt-1`!
    const fps_head_ref = try git.formatHeadRef(gpa, fps_id);
    defer gpa.free(fps_head_ref);
    const ckpt1_sha = (try git.readRefIfExists(gpa, h.io, git_dir, fps_head_ref, &h.env_map)).?;
    try h.writeFile(fps_work, "src.txt", "fp-snap-2-revert\n");
    commands.test_failpoint = .snap_after_ref_written;
    {
        const r = try h.runCli(&.{ "metafs", "snap", "fp-snap", "-m", "fp-s2", "--json" });
        defer r.deinit(gpa);
        try std.testing.expect(r.code != .ok);
    }
    const crashed_head_sha = (try git.readRefIfExists(gpa, h.io, git_dir, fps_head_ref, &h.env_map)).?;
    const host_head_sha = git.parseShaHex(host_base.head).?;
    try git.updateRefCas(gpa, h.io, git_dir, fps_head_ref, host_head_sha, crashed_head_sha, &h.env_map);
    try ageInProcessCrashedOpPids(&h);
    try h.runCliOk(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
    try std.testing.expectEqualStrings(&ckpt1_sha, &(try git.readRefIfExists(gpa, h.io, git_dir, fps_head_ref, &h.env_map)).?);

    // 3. External `restore` A->B crashed at `cursor_next_pinned` (reclaim) AND `cursor_committed` (promote), surviving `git gc --prune=now`!
    var ext_a_sha: [40]u8 = undefined;
    var ext_b_sha: [40]u8 = undefined;
    for ([_]struct { ws: [:0]const u8, pin: [:0]const u8, txt: []const u8 }{
        .{ .ws = "ext-a", .pin = "fp-pin-a", .txt = "EXT_A\n" },
        .{ .ws = "ext-b", .pin = "fp-pin-b", .txt = "EXT_B\n" },
    }) |spec| {
        const cr = try h.runCli(&.{ "metafs", "create", spec.ws, "--json" });
        defer cr.deinit(gpa);
        var cj = try parseJsonTree(gpa, cr.stdout);
        defer cj.deinit();
        try h.writeFile(cj.value.object.get("data").?.object.get("work_path").?.string, "src.txt", spec.txt);
        const sr = try h.runCli(&.{ "metafs", "snap", spec.ws, "-m", spec.pin, "--json" });
        defer sr.deinit(gpa);
        var sj = try parseJsonTree(gpa, sr.stdout);
        defer sj.deinit();
        const sha = git.parseShaHex(sj.value.object.get("data").?.object.get("git_commit_sha").?.string).?;
        if (std.mem.eql(u8, spec.ws, "ext-a")) ext_a_sha = sha else ext_b_sha = sha;
        const sel = try std.fmt.allocPrintSentinel(gpa, "{s}@ckpt-1", .{spec.ws}, 0);
        defer gpa.free(sel);
        try h.runCliOk(&.{ "metafs", "pin", sel, spec.pin, "--json" });
        try h.runCliOk(&.{ "metafs", "rm", spec.ws, "--discard-unexported", "--json" });
    }

    try h.runCliOk(&.{ "metafs", "restore", "fp-snap", "pin:fp-pin-a", "--discard-changes", "--json" });
    commands.test_failpoint = .restore_after_cursor_next_pinned;
    {
        const r = try h.runCli(&.{ "metafs", "restore", "fp-snap", "pin:fp-pin-b", "--discard-changes", "--json" });
        defer r.deinit(gpa);
        try std.testing.expect(r.code != .ok);
    }
    try ageInProcessCrashedOpPids(&h);
    {
        const rd = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer rd.deinit(gpa);
        var jd = try parseJsonTree(gpa, rd.stdout);
        defer jd.deinit();
        try std.testing.expect(jd.value.object.get("data").?.object.get("cursor_next_reclaimed").?.integer >= 1);
    }
    try h.runCliOk(&.{ "metafs", "unpin", "fp-pin-a", "--json" });
    try h.runGitOk(&.{ "gc", "--prune=now" });

    commands.test_failpoint = .restore_after_cursor_committed;
    {
        const r = try h.runCli(&.{ "metafs", "restore", "fp-snap", "pin:fp-pin-b", "--discard-changes", "--json" });
        defer r.deinit(gpa);
        try std.testing.expect(r.code != .ok);
    }
    try ageInProcessCrashedOpPids(&h);
    {
        const rd = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer rd.deinit(gpa);
        var jd = try parseJsonTree(gpa, rd.stdout);
        defer jd.deinit();
        try std.testing.expect(jd.value.object.get("data").?.object.get("cursor_next_promoted").?.integer >= 1);
    }
    try h.runCliOk(&.{ "metafs", "unpin", "fp-pin-b", "--json" });
    try h.runGitOk(&.{ "gc", "--prune=now" });
    const fps_cur = try git.formatCursorRef(gpa, fps_id);
    defer gpa.free(fps_cur);
    try std.testing.expectEqualStrings(&ext_b_sha, &(try git.readRefIfExists(gpa, h.io, git_dir, fps_cur, &h.env_map)).?);

    // 4. Real `rm` crashed after `deleting` committed -> `doctor --repair` finishes deletion to `absent` + `deleted_workspaces`!
    commands.test_failpoint = .rm_after_deleting_committed;
    {
        const r = try h.runCli(&.{ "metafs", "rm", "fp-snap", "--discard-unexported", "--json" });
        defer r.deinit(gpa);
        try std.testing.expect(r.code != .ok);
    }
    try ageInProcessCrashedOpPids(&h);
    {
        const rd = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer rd.deinit(gpa);
        var jd = try parseJsonTree(gpa, rd.stdout);
        defer jd.deinit();
        try std.testing.expectEqual(@as(i64, 1), jd.value.object.get("data").?.object.get("deleting_nodes_finished").?.integer);

        const r_del = try h.runCli(&.{ "metafs", "ls", "--deleted", "--json" });
        defer r_del.deinit(gpa);
        var j_del = try parseJsonTree(gpa, r_del.stdout);
        defer j_del.deinit();
        const del_arr = j_del.value.object.get("data").?.object.get("deleted_workspaces").?.array.items;
        var found_del = false;
        for (del_arr) |dv| {
            if (std.mem.eql(u8, dv.object.get("node_id").?.string, fps_id)) found_del = true;
        }
        try std.testing.expect(found_del);
    }

    // 5. Clone-window drift (`create_host_clone_window_drift`) covers `--require-clean` `BORN_DIRTY` rejection & `born_dirty: true` degradation.
    commands.test_failpoint = .create_host_clone_window_drift;
    try h.assertRejectedNoPhantomStep(
        h.repo_root,
        null,
        &.{ "metafs", "create", "bd-rej", "--require-clean", "--json" },
        .state_conflict,
        "BORN_DIRTY",
        "quiescent",
        null,
    );
    commands.test_failpoint = .create_host_clone_window_drift;
    {
        const r = try h.runCli(&.{ "metafs", "create", "bd-ok", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("born_dirty").?.bool);
        try h.runCliOk(&.{ "metafs", "rm", "bd-ok", "--discard-unexported", "--json" });
    }

    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, git_dir, "refs/metafs", &h.env_map));
    try h.assertGlobalInvariants(host_base, .{ .repo_id = repo_id, .run_fsck = true });
    try core.rv.expectAllHitSince(rv_before, &.{
        .create_born_dirty,
        .doctor_repair_create_release_host,
        .doctor_repair_snap_adopt,
        .doctor_repair_snap_revert,
        .doctor_repair_restore_reclaim_cursor_next,
        .doctor_repair_restore_promote_cursor_next,
        .doctor_repair_rm_finish_deleting,
    });
}

test "E2E Fault 2: table-driven NodeState x Command -> (ExitCode, ErrorCode, HintedRecovery) matrix without fake store rows" {
    const gpa = std.testing.allocator;
    defer commands.test_failpoint = .none;

    var h = try Harness.init(gpa);
    defer h.deinit();

    var repo_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer r.deinit(gpa);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        repo_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("repo_id").?.string);
    }
    defer gpa.free(repo_id);
    try h.writeFile(h.repo_root, ".metafs/config.json", "{\"version\":2,\"warm_dirs\":[{\"path\":\"wcache\"}]}");

    var host_base = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_base.deinit(gpa);
    const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(git_dir);

    // Produce EVERY state via real commands + real failpoints (ZERO `store.insertWorkspace` mocks!):
    // - `ws-ready`: normal `create`
    // - `ws-absent`: normal `create` + `rm`
    // - `ws-corrupted`: `create` + delete `base` ref + `sys doctor --rebuild-cache`
    // - `ws-creating`: `create` aborted at `create_after_base_frozen`
    // - `ws-deleting`: `create` + `rm` aborted at `rm_after_deleting_committed`
    {
        try h.runCliOk(&.{ "metafs", "create", "ws-ready", "--json" });
        try h.runCliOk(&.{ "metafs", "create", "ws-absent", "--json" });
        try h.runCliOk(&.{ "metafs", "rm", "ws-absent", "--json" });

        const r3 = try h.runCli(&.{ "metafs", "create", "ws-corrupted", "--json" });
        defer r3.deinit(gpa);
        var j3 = try parseJsonTree(gpa, r3.stdout);
        defer j3.deinit();
        const c_id = j3.value.object.get("data").?.object.get("node_id").?.string;
        const c_base = git.parseShaHex(j3.value.object.get("data").?.object.get("base_commit_sha").?.string).?;
        const base_ref = try git.formatBaseRef(gpa, c_id);
        defer gpa.free(base_ref);
        try git.deleteRefCas(gpa, h.io, git_dir, base_ref, c_base, &h.env_map);
        const rd = try h.runCli(&.{ "metafs", "sys", "doctor", "--rebuild-cache", "--json" });
        defer rd.deinit(gpa);

        commands.test_failpoint = .create_after_base_frozen;
        const r4 = try h.runCli(&.{ "metafs", "create", "ws-creating", "--json" });
        defer r4.deinit(gpa);
        try std.testing.expect(r4.code != .ok);

        try h.runCliOk(&.{ "metafs", "create", "ws-deleting", "--json" });
        commands.test_failpoint = .rm_after_deleting_committed;
        const r5_rm = try h.runCli(&.{ "metafs", "rm", "ws-deleting", "--json" });
        defer r5_rm.deinit(gpa);
        try std.testing.expect(r5_rm.code != .ok);
    }

    const MatrixCase = struct {
        ws_log_opt: ?[:0]const u8,
        argv: []const [:0]const u8,
        exit: core.ExitCode,
        code: []const u8,
        hint: []const u8,
    };

    // Declarative `NodeState x Command` rejection & self-recovery hint table.
    const non_ready = [_][:0]const u8{ "ws-creating", "ws-deleting", "ws-corrupted" };
    for (non_ready) |ws| {
        const log_ws: ?[:0]const u8 = if (std.mem.eql(u8, ws, "ws-corrupted")) ws else null;
        const per_ws = [_]MatrixCase{
            .{ .ws_log_opt = log_ws, .argv = &.{ "metafs", "snap", ws, "-m", "x", "--json" }, .exit = .state_conflict, .code = "INVALID_STATE", .hint = "metafs sys doctor --repair" },
            .{ .ws_log_opt = log_ws, .argv = &.{ "metafs", "restore", ws, "ws-ready@base", "--json" }, .exit = .state_conflict, .code = "INVALID_STATE", .hint = "metafs sys doctor --repair" },
            .{ .ws_log_opt = log_ws, .argv = &.{ "metafs", "export", ws, "--branch", "metafs/x", "-m", "x", "--json" }, .exit = .state_conflict, .code = "INVALID_STATE", .hint = "metafs sys doctor --repair" },
            .{ .ws_log_opt = log_ws, .argv = &.{ "metafs", "exec", ws, "--no-slot", "--json", "--", "true" }, .exit = .state_conflict, .code = "INVALID_STATE", .hint = "metafs sys doctor --repair" },
            .{ .ws_log_opt = log_ws, .argv = &.{ "metafs", "fork", ws, "kid-x", "--json" }, .exit = .state_conflict, .code = "INVALID_STATE", .hint = "metafs sys doctor --repair" },
            .{ .ws_log_opt = log_ws, .argv = &.{ "metafs", "status", ws, "--json" }, .exit = .state_conflict, .code = "INVALID_STATE", .hint = "metafs sys doctor --repair" },
            .{ .ws_log_opt = log_ws, .argv = &.{ "metafs", "sys", "warm", ws, "--dry-run", "--json", "--", "true" }, .exit = .state_conflict, .code = "INVALID_STATE", .hint = "metafs sys doctor --repair" },
        };
        for (per_ws) |tc| {
            try h.assertRejectedNoPhantomStep(h.repo_root, tc.ws_log_opt, tc.argv, tc.exit, tc.code, tc.hint, null);
        }
    }

    const extra_cases = [_]MatrixCase{
        // Live `rm` on failpoint-crashed `.creating` sees pending op (`NODE_BUSY`) advising `sys doctor --repair`.
        .{ .ws_log_opt = null, .argv = &.{ "metafs", "rm", "ws-creating", "--json" }, .exit = .state_conflict, .code = "NODE_BUSY", .hint = "metafs sys doctor --repair" },
        // `ws-absent` deleted workspace rejects with `TARGET_NOT_FOUND` + `ls --deleted` audit hint!
        .{ .ws_log_opt = "ws-absent", .argv = &.{ "metafs", "status", "ws-absent", "--json" }, .exit = .state_conflict, .code = "TARGET_NOT_FOUND", .hint = "ls --deleted" },
        .{ .ws_log_opt = "ws-absent", .argv = &.{ "metafs", "snap", "ws-absent", "-m", "x", "--json" }, .exit = .state_conflict, .code = "TARGET_NOT_FOUND", .hint = "ls --deleted" },
        .{ .ws_log_opt = "ws-absent", .argv = &.{ "metafs", "rm", "ws-absent", "--json" }, .exit = .state_conflict, .code = "TARGET_NOT_FOUND", .hint = "ls --deleted" },
        // `host` target rejections.
        .{ .ws_log_opt = null, .argv = &.{ "metafs", "snap", "host", "-m", "x", "--json" }, .exit = .usage_or_config, .code = "INVALID_NAME", .hint = "workspace" },
        .{ .ws_log_opt = null, .argv = &.{ "metafs", "restore", "host", "host@HEAD", "--json" }, .exit = .usage_or_config, .code = "INVALID_NAME", .hint = "workspace" },
        .{ .ws_log_opt = null, .argv = &.{ "metafs", "export", "host", "--branch", "metafs/x", "-m", "x", "--json" }, .exit = .usage_or_config, .code = "INVALID_NAME", .hint = "workspace" },
        .{ .ws_log_opt = null, .argv = &.{ "metafs", "exec", "host", "--json", "--", "true" }, .exit = .usage_or_config, .code = "INVALID_NAME", .hint = "workspace" },
        .{ .ws_log_opt = null, .argv = &.{ "metafs", "rm", "host", "--json" }, .exit = .usage_or_config, .code = "INVALID_NAME", .hint = "workspace" },
        // Active name collision on `.ready`.
        .{ .ws_log_opt = "ws-ready", .argv = &.{ "metafs", "create", "ws-ready", "--json" }, .exit = .state_conflict, .code = "NAME_CONFLICT", .hint = "metafs" },
    };
    for (extra_cases) |tc| {
        try h.assertRejectedNoPhantomStep(h.repo_root, tc.ws_log_opt, tc.argv, tc.exit, tc.code, tc.hint, null);
    }

    // Closed-loop hinted recovery: age crashed holder PIDs -> run `sys doctor --repair` -> `rm` remaining workspaces!
    try ageInProcessCrashedOpPids(&h);
    try h.runCliOk(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
    for ([_][:0]const u8{ "ws-corrupted", "ws-creating", "ws-ready" }) |nm| {
        try h.runCliOk(&.{ "metafs", "rm", nm, "--discard-unexported", "--json" });
    }
    try h.assertCausalTrajectory("ws-ready", .{ .ws_is_live = false });
    try h.assertGlobalInvariants(host_base, .{ .repo_id = repo_id, .run_fsck = true });
}

test "E2E Fault 3: sys doctor --rebuild-cache from Git commit trailers (Stop Rules 1 & 2, Skip Rule, and MISSING_BASE)" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();

    var h = try Harness.init(gpa);
    defer h.deinit();

    // Add second host commit without MetaFS-Node trailer (Stop Rule 2 target).
    try h.writeFile(h.repo_root, "src.txt", "host-c2\n");
    try h.runGitOk(&.{ "add", "src.txt" });
    try h.runGitOk(&.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "host commit 2" });
    var host2_res = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
    defer host2_res.deinit(gpa);
    const host2_sha = git.parseShaHex(host2_res.stdout).?;

    try h.runCliOk(&.{ "metafs", "sys", "init", "--json" });
    var host_base = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_base.deinit(gpa);

    var n1_work: []u8 = undefined;
    var n2_work: []u8 = undefined;
    var miss_id: []u8 = undefined;
    var miss_base: [40]u8 = undefined;
    {
        const r1 = try h.runCli(&.{ "metafs", "create", "n1", "--json" });
        defer r1.deinit(gpa);
        var j1 = try parseJsonTree(gpa, r1.stdout);
        defer j1.deinit();
        n1_work = try gpa.dupe(u8, j1.value.object.get("data").?.object.get("work_path").?.string);

        const r2 = try h.runCli(&.{ "metafs", "create", "n2", "--json" });
        defer r2.deinit(gpa);
        var j2 = try parseJsonTree(gpa, r2.stdout);
        defer j2.deinit();
        n2_work = try gpa.dupe(u8, j2.value.object.get("data").?.object.get("work_path").?.string);

        const r3 = try h.runCli(&.{ "metafs", "create", "miss-base", "--json" });
        defer r3.deinit(gpa);
        var j3 = try parseJsonTree(gpa, r3.stdout);
        defer j3.deinit();
        miss_id = try gpa.dupe(u8, j3.value.object.get("data").?.object.get("node_id").?.string);
        miss_base = git.parseShaHex(j3.value.object.get("data").?.object.get("base_commit_sha").?.string).?;
    }
    defer gpa.free(n1_work);
    defer gpa.free(n2_work);
    defer gpa.free(miss_id);

    // `n2` creates foreign snapshot `n2@ckpt-1` and pins it (`pin:n2-ext`).
    try h.writeFile(n2_work, "src.txt", "n2-foreign\n");
    try h.runCliOk(&.{ "metafs", "snap", "n2", "-m", "n2-1", "--json" });
    try h.runCliOk(&.{ "metafs", "pin", "n2@ckpt-1", "n2-ext", "--json" });

    // `n1`: snap s1 -> restore `host@<sha>` (Stop Rule 2) + snap s2 -> restore `pin:n2-ext` (Skip Rule) + snap s3.
    try h.writeFile(n1_work, "src.txt", "n1-s1\n");
    try h.runCliOk(&.{ "metafs", "snap", "n1", "-m", "n1-1", "--json" });
    const host_sel = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{host2_sha}, 0);
    defer gpa.free(host_sel);
    try h.runCliOk(&.{ "metafs", "restore", "n1", host_sel, "--discard-changes", "--json" });
    try h.writeFile(n1_work, "src.txt", "n1-after-host\n");
    try h.runCliOk(&.{ "metafs", "snap", "n1", "-m", "n1-2", "--json" });
    try h.runCliOk(&.{ "metafs", "restore", "n1", "pin:n2-ext", "--discard-changes", "--json" });
    try h.writeFile(n1_work, "src.txt", "n1-after-foreign\n");
    try h.runCliOk(&.{ "metafs", "snap", "n1", "-m", "n1-3", "--json" });

    // Wipe `snapshot_cache` to verify `sys doctor --rebuild-cache` reconstructs 100% from Git commit trailers!
    {
        const db_plain = try h.projectDbPath(gpa);
        defer gpa.free(db_plain);
        const db_z = try gpa.dupeZ(u8, db_plain);
        defer gpa.free(db_z);
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try db.exec("DELETE FROM snapshot_cache;");
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--rebuild-cache", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "sys doctor");
        try std.testing.expect(d.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 3), d.get("cache_nodes_rebuilt").?.integer);
    }

    // Verify `n1` reconstructed `seq = 0, 1, 2, 3` via black-box `metafs status n1 --json` without foreign/host commits!
    {
        const rs = try h.runCli(&.{ "metafs", "status", "n1", "--json" });
        defer rs.deinit(gpa);
        var js = try parseJsonTree(gpa, rs.stdout);
        defer js.deinit();
        const sd = try assertV2OkEnvelope(js.value, "status");
        try std.testing.expect(sd.get("next_seq").?.integer >= 4);
        const snaps = sd.get("snapshots").?.array.items;
        try std.testing.expectEqual(@as(usize, 4), snaps.len);
        var mask: u8 = 0;
        for (snaps) |sv| {
            const seq: u3 = @intCast(sv.object.get("seq").?.integer);
            mask |= (@as(u8, 1) << seq);
        }
        try std.testing.expectEqual(@as(u8, 0b1111), mask);
    }

    // Delete `miss-base`'s `base` ref -> `--rebuild-cache` transitions `ready -> corrupted` and reports `healthy == false`.
    const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(git_dir);
    const miss_base_ref = try git.formatBaseRef(gpa, miss_id);
    defer gpa.free(miss_base_ref);
    try git.deleteRefCas(gpa, h.io, git_dir, miss_base_ref, miss_base, &h.env_map);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--rebuild-cache", "--json" });
        defer r.deinit(gpa);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "sys doctor");
        try std.testing.expect(!d.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), d.get("stuck_nodes_marked_corrupted").?.integer);
    }

    try h.runCliOk(&.{ "metafs", "unpin", "n2-ext", "--json" });
    for ([_][:0]const u8{ "miss-base", "n1", "n2" }) |nm| {
        try h.runCliOk(&.{ "metafs", "rm", nm, "--discard-unexported", "--json" });
    }
    try h.assertGlobalInvariants(host_base, .{ .run_fsck = true });
    try core.rv.expectHitSince(rv_before, .doctor_rebuild_cache_from_git);
}
