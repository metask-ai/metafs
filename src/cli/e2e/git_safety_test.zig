//! Consolidated E2E Git safety, dirty host, linked worktree, path validation, and fork/snapshot export tests.
//! Consolidates legacy E2E 3, 8, 28, 34, 55.

const std = @import("std");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const cli = @import("cli");
const hmod = @import("harness.zig");
const Harness = hmod.Harness;
const parseJsonTree = hmod.parseJsonTree;
const expectCliErrorCode = hmod.expectCliErrorCode;
const Io = std.Io;
const Dir = Io.Dir;

test "E2E Git Safety: dirty host, linked worktree, Git state matrix, nested .git, path validation, and fork/snapshot export" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // 1. Non-git cwd --json returns NOT_A_GIT_REPO (E2E 8).
    const nongit = try std.fmt.allocPrint(gpa, "/tmp/metafs-nongit-{s}", .{&h.tmp.sub_path});
    defer gpa.free(nongit);
    Dir.cwd().deleteTree(h.io, nongit) catch {};
    try Dir.cwd().createDirPath(h.io, nongit);
    defer Dir.cwd().deleteTree(h.io, nongit) catch {};
    {
        var out_w: Io.Writer.Allocating = .init(gpa);
        defer out_w.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        const code = cli.runWithEnv(gpa, h.io, &h.env_map, nongit, &.{ "metafs", "status", "foo", "--json" }, &out_w.writer, &err_w.writer);
        try std.testing.expectEqual(core.ExitCode.git_conflict, code);
        var j = try parseJsonTree(gpa, out_w.writer.buffered());
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("ok").?.bool);
        try std.testing.expectEqual(@as(i64, 2), j.value.object.get("schema_version").?.integer);
        try std.testing.expectEqualStrings("NOT_A_GIT_REPO", j.value.object.get("error").?.object.get("code").?.string);
    }

    // 2. Capture host dirty baseline before any `sys init` call, then reject ws_root inside/equal to repo (E2E 3, 34).
    try h.writeFile(h.repo_root, "src.txt", "host-dirty\n");
    var host_head_before = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
    defer host_head_before.deinit(gpa);
    var host_status_before = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "status", "--porcelain" }, true);
    defer host_status_before.deinit(gpa);
    const host_head_sha = git.parseShaHex(host_head_before.stdout).?;

    const nested_ws = try Dir.path.join(gpa, &.{ h.repo_root, "ws" });
    defer gpa.free(nested_ws);
    const nested_ws_z = try gpa.dupeZ(u8, nested_ws);
    defer gpa.free(nested_ws_z);
    const repo_root_z = try gpa.dupeZ(u8, h.repo_root);
    defer gpa.free(repo_root_z);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "init", "--ws-root", nested_ws_z, "--json" }, .usage_or_config, "INVALID_PATH");
    try std.testing.expect(!h.fileExists(h.repo_root, "ws"));
    try std.testing.expect(!h.fileExists(h.repo_root, ".metafs"));
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "init", "--ws-root", repo_root_z, "--json" }, .usage_or_config, "INVALID_PATH");
    try std.testing.expect(!h.fileExists(h.repo_root, ".metafs"));

    // 3. External ws_root to test path:<parent_of_ws_root> (E2E 34, 55).

    const ws_parent = try Dir.path.join(gpa, &.{ h.metafs_home, "parent_ws" });
    defer gpa.free(ws_parent);
    const ws_parent_from_z = try std.fmt.allocPrintSentinel(gpa, "path:{s}", .{ws_parent}, 0);
    defer gpa.free(ws_parent_from_z);
    const ext_ws = try Dir.path.join(gpa, &.{ ws_parent, "ws" });
    defer gpa.free(ext_ws);
    const ext_ws_z = try gpa.dupeZ(u8, ext_ws);
    defer gpa.free(ext_ws_z);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--ws-root", ext_ws_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // path:<dir> validations (E2E 8, 34).
    const base_dir = Dir.path.dirname(h.repo_root).?;
    const alt_src = try Dir.path.join(gpa, &.{ base_dir, "alt_src" });
    defer gpa.free(alt_src);
    try Dir.cwd().createDirPath(h.io, alt_src);
    try h.writeFile(alt_src, "src.txt", "alt\n");
    const alt_from_z = try std.fmt.allocPrintSentinel(gpa, "path:{s}", .{alt_src}, 0);
    defer gpa.free(alt_from_z);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "from-unreg", "--from", alt_from_z, "--json" }, .state_conflict, "TARGET_NOT_FOUND");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "from-miss", "--from", "path:/tmp/metafs-does-not-exist-xyz", "--json" }, .usage_or_config, "INVALID_PATH");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "bad-self", "--from", ws_parent_from_z, "--allow-cross-fs-copy", "--json" }, .state_conflict, "TARGET_NOT_FOUND");

    // Dirty-host export guard, fork/snapshot dirty+public_base inheritance, depth>=2 flattening, orphan snapshot export (E2E 3, 55 / B.7).
    var path_p: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "parent", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("dirty", data.get("host_dirty_state").?.string);
        path_p = try gpa.dupe(u8, data.get("work_path").?.string);
    }
    defer gpa.free(path_p);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", "parent", "--branch", "metafs/dirty-test", "-m", "nope", "--json" }, .git_conflict, "DIRTY_HOST_ONTO_REQUIRED");
    try h.writeFile(path_p, "src.txt", "parent-edit\n");
    {
        const r = try h.runCli(&.{ "metafs", "export", "parent", "--branch", "metafs/parent-exp", "-m", "parent export", "--onto", "head", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("includes_host_dirty").?.bool);
    }
    // Live fork inherits host_dirty_state=dirty and public_base_sha=host HEAD.
    {
        const r = try h.runCli(&.{ "metafs", "fork", "parent", "child", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("dirty", d.get("host_dirty_state").?.string);
        try std.testing.expectEqualStrings(&host_head_sha, d.get("public_base_sha").?.string);
        try h.writeFile(d.get("work_path").?.string, "child.txt", "hi\n");
    }
    // Snapshot fork does NOT store private snap SHA in public_base_sha.
    try h.writeFile(path_p, "src.txt", "snap-1\n");
    var snap_sha: [:0]u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "snap", "parent", "-m", "s1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        snap_sha = try gpa.dupeZ(u8, j.value.object.get("data").?.object.get("git_commit_sha").?.string);
    }
    defer gpa.free(snap_sha);
    {
        const r = try h.runCli(&.{ "metafs", "create", "snap-child", "--from", snap_sha, "--seeds", "none", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expect(!std.mem.eql(u8, snap_sha, d.get("public_base_sha").?.string));
        try std.testing.expectEqualStrings(&host_head_sha, d.get("public_base_sha").?.string);
    }
    // rm parent, then export child --onto head flattens fork via public_base_sha.
    {
        const r = try h.runCli(&.{ "metafs", "rm", "parent", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "export", "child", "--branch", "metafs/child-exp", "-m", "child flat", "--onto", "head", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("flattened_fork").?.bool);
    }
    {
        var log_res = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "log", "--format=%s", "refs/heads/metafs/child-exp" }, true);
        defer log_res.deinit(gpa);
        try std.testing.expect(std.mem.indexOf(u8, log_res.stdout, "metafs:base:") == null);
        try std.testing.expect(std.mem.indexOf(u8, log_res.stdout, "metafs:auto-fork:") == null);
    }

    // Bare private MetaFS-Node commit without origin -> --onto base fails MISSING_BASE; --onto head logs node_id IS NULL (E2E 55 / B.7).
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);
    const base_tree = try git.resolveTreeSha(gpa, h.io, repo_rec.git_dir_path, host_head_sha, &h.env_map);
    var orphan_snap_res = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{
        "commit-tree", &base_tree, "-m", "private-no-origin\n\nMetaFS-Node: ws_ghost000000001\nMetaFS-Seq: 1\nMetaFS-Kind: snap",
    }, false, &h.env_map);
    defer orphan_snap_res.deinit(gpa);
    const orphan_snap = git.parseShaHex(orphan_snap_res.stdout).?;
    try git.pinRefCas(gpa, h.io, repo_rec.git_dir_path, "orphan-snap", orphan_snap, git.zero_sha, &h.env_map);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", "pin:orphan-snap", "--branch", "metafs/bad-base", "-m", "x", "--onto", "base", "--json" }, .state_conflict, "MISSING_BASE");
    var exp_op_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "export", "pin:orphan-snap", "--branch", "metafs/ok-head", "-m", "exp", "--onto", "head", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        exp_op_id = try gpa.dupe(u8, j.value.object.get("op_id").?.string);
    }
    defer gpa.free(exp_op_id);
    {
        const sql = try std.fmt.allocPrintSentinel(gpa, "SELECT COUNT(*) FROM op_journal WHERE op_id = '{s}' AND node_id IS NULL;", .{exp_op_id}, 0);
        defer gpa.free(sql);
        try std.testing.expectEqual(@as(i64, 1), try db.queryInt(sql));
    }

    // Host HEAD, status, and dirty file untouched after all dirty/fork/orphan exports.
    {
        var host_head_after = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
        defer host_head_after.deinit(gpa);
        var host_status_after = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "status", "--porcelain" }, true);
        defer host_status_after.deinit(gpa);
        try std.testing.expectEqualStrings(host_head_before.stdout, host_head_after.stdout);
        try std.testing.expectEqualStrings(host_status_before.stdout, host_status_after.stdout);
        const host_src = try h.readFile(h.repo_root, "src.txt");
        defer gpa.free(host_src);
        try std.testing.expectEqualStrings("host-dirty\n", host_src);
    }

    // 4. Linked git worktree & Git state matrix (E2E 28).
    const wt_dir = try Dir.path.join(gpa, &.{ base_dir, "linked_wt_feat" });
    defer gpa.free(wt_dir);
    const wt_reb_dir = try Dir.path.join(gpa, &.{ base_dir, "linked_wt_reb" });
    defer gpa.free(wt_reb_dir);
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "worktree", "add", "-b", "wt-feat", wt_dir, "HEAD" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    defer {
        if (git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "worktree", "remove", "--force", wt_dir }, false)) |res_val| {
            var res = res_val;
            res.deinit(gpa);
        } else |_| {}
    }
    {
        const r = try h.runCliInDir(wt_dir, &.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var wt_ws_work: []u8 = undefined;
    {
        const r = try h.runCliInDir(wt_dir, &.{ "metafs", "create", "wt-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        wt_ws_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(wt_ws_work);
    try std.testing.expect(!h.fileExists(wt_ws_work, ".git"));
    try h.writeFile(wt_ws_work, "src.txt", "from-linked-wt\n");
    {
        const r = try h.runCliInDir(wt_dir, &.{ "metafs", "snap", "wt-ws", "-m", "wt1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "pack-refs", "--all" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        const r = try h.runCliInDir(wt_dir, &.{ "metafs", "export", "wt-ws", "--branch", "metafs/wt-out", "-m", "ok", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try expectCliErrorCode(gpa, &h, wt_dir, &.{ "metafs", "export", "wt-ws", "--branch", "main", "--allow-branch-namespace", "-m", "bad", "--json" }, .git_conflict, "CHECKED_OUT_BRANCH_CONFLICT");
    try expectCliErrorCode(gpa, &h, wt_dir, &.{ "metafs", "export", "wt-ws", "--branch", "wt-feat", "--allow-branch-namespace", "-m", "bad", "--json" }, .git_conflict, "CANNOT_OVERWRITE_HOST_HEAD");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", "child", "--branch", "wt-feat", "--allow-branch-namespace", "--onto", "head", "-m", "bad", "--json" }, .git_conflict, "CHECKED_OUT_BRANCH_CONFLICT");

    // Linked worktree mid-rebase (detached HEAD + rebase-merge/head-name) blocks export.
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "worktree", "add", "--detach", wt_reb_dir, "HEAD" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    defer {
        if (git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "worktree", "remove", "--force", wt_reb_dir }, false)) |res_val| {
            var res = res_val;
            res.deinit(gpa);
        } else |_| {}
    }
    {
        const reb_dot_git = try Dir.path.join(gpa, &.{ wt_reb_dir, ".git" });
        defer gpa.free(reb_dot_git);
        const reb_raw = try Dir.cwd().readFileAlloc(h.io, reb_dot_git, gpa, .limited(4096));
        defer gpa.free(reb_raw);
        const reb_git_dir = std.mem.trim(u8, std.mem.trimStart(u8, std.mem.trim(u8, reb_raw, " \t\r\n"), "gitdir:"), " \t\r\n");
        const reb_rm_dir = try Dir.path.join(gpa, &.{ reb_git_dir, "rebase-merge" });
        defer gpa.free(reb_rm_dir);
        try Dir.cwd().createDirPath(h.io, reb_rm_dir);
        const reb_head_name = try Dir.path.join(gpa, &.{ reb_rm_dir, "head-name" });
        defer gpa.free(reb_head_name);
        try Dir.cwd().writeFile(h.io, .{ .sub_path = reb_head_name, .data = "refs/heads/metafs/reb-target\n" });
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", "child", "--branch", "metafs/reb-target", "--onto", "head", "-m", "blocked", "--json" }, .git_conflict, "CHECKED_OUT_BRANCH_CONFLICT");

    // CHERRY_PICK_HEAD and REVERT_HEAD record merging host_dirty_state.
    for ([_][]const u8{ "CHERRY_PICK_HEAD", "REVERT_HEAD" }, [_][:0]const u8{ "cp-ws", "rv-ws" }) |marker, ws_name| {
        const mpath = try Dir.path.join(gpa, &.{ h.repo_root, ".git", marker });
        defer gpa.free(mpath);
        try Dir.cwd().writeFile(h.io, .{ .sub_path = mpath, .data = &host_head_sha });
        defer Dir.cwd().deleteFile(h.io, mpath) catch {};

        const r = try h.runCli(&.{ "metafs", "create", ws_name, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("merging", j.value.object.get("data").?.object.get("host_dirty_state").?.string);
    }

    // Nested linked worktree and nested .git directory inside repo_root both fail NESTED_GIT_UNSUPPORTED (E2E 8, 28).
    const nested_wt = try Dir.path.join(gpa, &.{ h.repo_root, "nested_wt" });
    defer gpa.free(nested_wt);
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "worktree", "add", "--detach", nested_wt, "HEAD" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    defer {
        if (git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "worktree", "remove", "--force", nested_wt }, false)) |res_val| {
            var res = res_val;
            res.deinit(gpa);
        } else |_| {}
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "nested-wt-fail", "--json" }, .git_conflict, "NESTED_GIT_UNSUPPORTED");
    const nested_git = try Dir.path.join(gpa, &.{ h.repo_root, "sub", ".git" });
    defer gpa.free(nested_git);
    try Dir.cwd().createDirPath(h.io, nested_git);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "nested-ws", "--json" }, .git_conflict, "NESTED_GIT_UNSUPPORTED");
}
