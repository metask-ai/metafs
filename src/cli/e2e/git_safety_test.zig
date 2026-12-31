//! Consolidated E2E Git safety, dirty host, linked worktree, path validation, and fork/snapshot export tests.
//! Consolidates legacy E2E 3, 8, 28, 34, 55.

const std = @import("std");
const core = @import("core");
const cow = @import("cow");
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

test "E2E Workspace Auto-Discovery: metafs inside work/ resolves host while raw git stays barred" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    var ws_work: []u8 = undefined;
    var ws_bindings: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "ws-in", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        ws_work = try gpa.dupe(u8, data.get("work_path").?.string);
        const node_id = data.get("node_id").?.string;
        ws_bindings = try Dir.path.join(gpa, &.{ h.repo_root, ".metafs", "runtime", node_id, "bindings.json" });
    }
    defer gpa.free(ws_work);
    defer gpa.free(ws_bindings);

    // Ensure bindings.json exists for the stale-env negative check below.
    if (!h.fileExists(ws_work, "")) return error.TestUnexpectedResult;
    const sub_dir = try Dir.path.join(gpa, &.{ ws_work, "sub", "dir" });
    defer gpa.free(sub_dir);
    try Dir.cwd().createDirPath(h.io, sub_dir);
    try h.writeFile(ws_work, "src.txt", "edited-in-work\n");

    // 1. Inside work/ and nested work/sub/dir/, repo-scoped commands resolve the host repo cleanly.
    for ([_][]const u8{ ws_work, sub_dir }, 0..) |cwd, idx| {
        {
            const r = try h.runCliInDir(cwd, &.{ "metafs", "status", "ws-in", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expect(j.value.object.get("ok").?.bool);
        }
        {
            const r = try h.runCliInDir(cwd, &.{ "metafs", "ls", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const wss = j.value.object.get("data").?.object.get("workspaces").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), wss.len);
            try std.testing.expectEqualStrings("ws-in", wss[0].object.get("name").?.string);
        }
        {
            const msg: [:0]const u8 = if (idx == 0) "from-work" else "from-work-sub";
            const r = try h.runCliInDir(cwd, &.{ "metafs", "snap", "ws-in", "-m", msg, "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }
        {
            const r = try h.runCliInDir(cwd, &.{ "metafs", "leases", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }
        {
            const r = try h.runCliInDir(cwd, &.{ "metafs", "sys", "init", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expect(j.value.object.get("data").?.object.get("already_initialized").?.bool);
            try std.testing.expect(!h.fileExists(ws_work, ".metafs"));
        }
    }

    // 2. Direct `metafs exec` invoked from inside work/ runs inside workspace cleanly.
    {
        const r = try h.runCliInDir(ws_work, &.{
            "metafs", "exec", "ws-in", "--git-shim=readonly", "--", "sh", "-c", "echo NESTED_OK > nested.txt",
        });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const nested = try h.readFile(ws_work, "nested.txt");
        defer gpa.free(nested);
        try std.testing.expectEqualStrings("NESTED_OK\n", nested);
    }

    // 3. Raw `git status` inside work/ MUST still hit the Layer-2 barrier (exit 128).
    {
        var raw_git = try git.runGitInCwd(gpa, h.io, ws_work, &.{"status"}, true);
        defer raw_git.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 128), raw_git.exit_code);
    }

    // 4. Linked git worktree workspace work/ also resolves host cleanly.
    const base_dir = Dir.path.dirname(h.repo_root).?;
    const wt_dir = try Dir.path.join(gpa, &.{ base_dir, "linked_wt_auto" });
    defer gpa.free(wt_dir);
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "worktree", "add", "-b", "wt-auto", wt_dir, "HEAD" }, false);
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
    {
        const r = try h.runCliInDir(wt_ws_work, &.{ "metafs", "status", "wt-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("ok").?.bool);
    }

    // 5. Fail-closed negative checks (use /tmp so parent repo `.git` never shadows non-git cases).
    const tmp_neg = try std.fmt.allocPrint(gpa, "/tmp/metafs-autodisc-{s}", .{&h.tmp.sub_path});
    defer gpa.free(tmp_neg);
    Dir.cwd().deleteTree(h.io, tmp_neg) catch {};
    try Dir.cwd().createDirPath(h.io, tmp_neg);
    defer Dir.cwd().deleteTree(h.io, tmp_neg) catch {};

    const nongit = try Dir.path.join(gpa, &.{ tmp_neg, "fake_nongit" });
    defer gpa.free(nongit);
    const fake_work = try Dir.path.join(gpa, &.{ nongit, ".metafs", "nodes", "ws_fake", "work" });
    defer gpa.free(fake_work);
    try Dir.cwd().createDirPath(h.io, fake_work);
    // 5a. Missing state.db -> NOT_A_GIT_REPO
    try expectCliErrorCode(gpa, &h, fake_work, &.{ "metafs", "status", "ws-in", "--json" }, .git_conflict, "NOT_A_GIT_REPO");
    // 5b. Dummy state.db under non-git parent -> NOT_A_GIT_REPO
    const fake_db = try Dir.path.join(gpa, &.{ nongit, ".metafs", "state.db" });
    defer gpa.free(fake_db);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = fake_db, .data = "" });
    try expectCliErrorCode(gpa, &h, fake_work, &.{ "metafs", "status", "ws-in", "--json" }, .git_conflict, "NOT_A_GIT_REPO");
    // 5c. Inside <repo>/.metafs/locks (not under work/) -> NOT_A_GIT_REPO
    // Anchor under `tmp_neg` so running `zig build test` inside an outer `metafs exec` workspace
    // does not walk past `.zig-cache/tmp` into the outer workspace's `work/` ancestor.
    const neg_repo = try Dir.path.join(gpa, &.{ tmp_neg, "neg_repo" });
    defer gpa.free(neg_repo);
    try Dir.cwd().createDirPath(h.io, neg_repo);
    {
        var r_init = try git.runGitInCwd(gpa, h.io, neg_repo, &.{ "init", "-b", "main" }, false);
        defer r_init.deinit(gpa);
        try h.writeFile(neg_repo, "a.txt", "a\n");
        var r_add = try git.runGitInCwd(gpa, h.io, neg_repo, &.{ "add", "a.txt" }, false);
        defer r_add.deinit(gpa);
        var r_cm = try git.runGitInCwd(gpa, h.io, neg_repo, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "init",
        }, false);
        defer r_cm.deinit(gpa);
        const r_sys = try h.runCliInDir(neg_repo, &.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r_sys.stdout);
        defer gpa.free(r_sys.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r_sys.code);
    }
    const locks_dir = try Dir.path.join(gpa, &.{ neg_repo, ".metafs", "locks" });
    defer gpa.free(locks_dir);
    try expectCliErrorCode(gpa, &h, locks_dir, &.{ "metafs", "status", "ws-in", "--json" }, .git_conflict, "NOT_A_GIT_REPO");
    // 5d. Unrelated non-git dir with stale METAFS_WORK_DIR + METAFS_BINDINGS_FILE -> NOT_A_GIT_REPO
    const unrelated = try Dir.path.join(gpa, &.{ tmp_neg, "unrelated_cwd" });
    defer gpa.free(unrelated);
    try Dir.cwd().createDirPath(h.io, unrelated);
    try h.env_map.put("METAFS_WORK_DIR", ws_work);
    defer _ = h.env_map.swapRemove("METAFS_WORK_DIR");
    try h.env_map.put("METAFS_BINDINGS_FILE", ws_bindings);
    defer _ = h.env_map.swapRemove("METAFS_BINDINGS_FILE");
    try expectCliErrorCode(gpa, &h, unrelated, &.{ "metafs", "status", "ws-in", "--json" }, .git_conflict, "NOT_A_GIT_REPO");

    // 5e. `<host>/.metafs/runtime/fake_node/work` lacks a Layer-2 barrier -> NOT_A_GIT_REPO.
    const fake_rt_work = try Dir.path.join(gpa, &.{ neg_repo, ".metafs", "runtime", "fake_node", "work" });
    defer gpa.free(fake_rt_work);
    try Dir.cwd().createDirPath(h.io, fake_rt_work);
    try expectCliErrorCode(gpa, &h, fake_rt_work, &.{ "metafs", "status", "ws-in", "--json" }, .git_conflict, "NOT_A_GIT_REPO");

    // 5f. `metafs sys init --json` from inside `work/` reports already_initialized=true.
    {
        const r = try h.runCliInDir(ws_work, &.{ "metafs", "sys", "init", "--ws-root", "../rel-ignored", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("already_initialized").?.bool);
    }
}

test "E2E Pin Recovery Export: workspace created from pin after rm + git gc inherits public_base_sha" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    var head_res = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
    defer head_res.deinit(gpa);
    const host_head_sha = git.parseShaHex(head_res.stdout).?;

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var orig_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "orig", "--from", "host", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        orig_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(orig_work);
    try h.writeFile(orig_work, "src.txt", "v1-pin\n");
    var snap_sha: [40]u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "snap", "orig", "-m", "v1 pin", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        snap_sha = git.parseShaHex(j.value.object.get("data").?.object.get("git_commit_sha").?.string).?;
    }
    // Snapshot commit carries MetaFS-Public-Base directly for O(1) inheritance lookup.
    {
        const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
        defer gpa.free(git_dir);
        var smeta = try git.readCommitTrailers(gpa, h.io, git_dir, snap_sha, &h.env_map);
        defer smeta.deinit(gpa);
        try std.testing.expectEqual(host_head_sha, smeta.public_base_sha.?);
        try std.testing.expect(!smeta.host_dirty);
    }
    {
        const r = try h.runCli(&.{ "metafs", "pin", "orig@ckpt-1", "keep-p1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "orig", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    var rec_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "rec", "--from", "pin:keep-p1", "--seeds", "host", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        const pbs = data.get("public_base_sha").?;
        try std.testing.expect(pbs == .string);
        try std.testing.expectEqualStrings(&host_head_sha, pbs.string);
        rec_work = try gpa.dupe(u8, data.get("work_path").?.string);
    }
    defer gpa.free(rec_work);

    try h.writeFile(rec_work, "src.txt", "v2-recovered\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "rec", "-m", "v2 rec", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "export", "rec", "--branch", "metafs/from-pin-ws", "--onto", "head", "-m", "recovered", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var show_res = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "show", "metafs/from-pin-ws:src.txt" }, true);
        defer show_res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), show_res.exit_code);
        try std.testing.expectEqualStrings("v2-recovered\n", show_res.stdout);
    }

    // Dirty-host workspace pin -> rm -> git gc -> recover preserves host_dirty_state=dirty and requires --onto.
    try h.writeFile(h.repo_root, "src.txt", "dirty-host-wip\n");
    var d_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "dirty-orig", "--from", "host", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("dirty", j.value.object.get("data").?.object.get("host_dirty_state").?.string);
        d_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(d_work);
    try h.writeFile(d_work, "ws_only.txt", "delta-only\n");
    var d_snap_sha: [40]u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "snap", "dirty-orig", "-m", "dirty pin", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        d_snap_sha = git.parseShaHex(j.value.object.get("data").?.object.get("git_commit_sha").?.string).?;
    }
    {
        const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
        defer gpa.free(git_dir);
        var dmeta = try git.readCommitTrailers(gpa, h.io, git_dir, d_snap_sha, &h.env_map);
        defer dmeta.deinit(gpa);
        try std.testing.expectEqual(host_head_sha, dmeta.public_base_sha.?);
        try std.testing.expect(dmeta.host_dirty);
    }
    {
        const r = try h.runCli(&.{ "metafs", "pin", "dirty-orig@ckpt-1", "keep-dirty", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "dirty-orig", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "dirty-rec", "--from", "pin:keep-dirty", "--seeds", "host", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings(&host_head_sha, data.get("public_base_sha").?.string);
        try std.testing.expectEqualStrings("dirty", data.get("host_dirty_state").?.string);
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", "dirty-rec", "--branch", "metafs/dirty-no-onto", "-m", "nope", "--json" }, .git_conflict, "DIRTY_HOST_ONTO_REQUIRED");
    // Exporting pinned dirty snapshot --onto base anchors at synthetic dirty base (delta only),
    // while --onto head anchors at public_base_sha and sets includes_host_dirty=true.
    {
        const r = try h.runCli(&.{ "metafs", "export", "pin:keep-dirty", "--branch", "metafs/pin-dirty-base", "--onto", "base", "-m", "delta only", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(!data.get("includes_host_dirty").?.bool);
        try std.testing.expect(!std.mem.eql(u8, &host_head_sha, data.get("parent_sha").?.string));
        var df = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "diff", "--name-only", "metafs/pin-dirty-base~1..metafs/pin-dirty-base" }, true);
        defer df.deinit(gpa);
        try std.testing.expectEqualStrings("ws_only.txt\n", df.stdout);
    }
    {
        const r = try h.runCli(&.{ "metafs", "export", "pin:keep-dirty", "--branch", "metafs/pin-dirty-head", "--onto", "head", "-m", "with wip", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("includes_host_dirty").?.bool);
        try std.testing.expectEqualStrings(&host_head_sha, data.get("parent_sha").?.string);
        var df = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "diff", "--name-only", "metafs/pin-dirty-head~1..metafs/pin-dirty-head" }, true);
        defer df.deinit(gpa);
        try std.testing.expect(std.mem.indexOf(u8, df.stdout, "src.txt") != null);
        try std.testing.expect(std.mem.indexOf(u8, df.stdout, "ws_only.txt") != null);
    }
}

test "E2E Issue #1: APFS NFC/NFD snap deduplication, dir<->file/symlink restore --discard-changes, and clonefileatSafe identity guard" {
    const builtin = @import("builtin");
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // Commit an NFC non-ASCII filename on host before capturing baseline so Method B / host clone includes it.
    const nfc_rel = "caf\xc3\xa9.txt";
    const nfd_rel = "cafe\xcc\x81.txt";
    try h.writeFile(h.repo_root, nfc_rel, "v1-host-nfc\n");
    {
        var r_cfg = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "core.precomposeUnicode", "true" }, false);
        defer r_cfg.deinit(gpa);
        var r_add = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "." }, false);
        defer r_add.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_add.exit_code);
        var r_cm = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "add nfc file",
        }, false);
        defer r_cm.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_cm.exit_code);
    }

    var host_snap = try hmod.HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_snap.deinit(gpa);

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    var work_dir: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "w1", "--from", "host", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        work_dir = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(work_dir);

    // 1A. Atomic unlink(NFC) + recreate(NFD) on APFS followed by `metafs snap` must emit strictly ONE tree entry.
    {
        const nfc_abs = try Dir.path.join(gpa, &.{ work_dir, nfc_rel });
        defer gpa.free(nfc_abs);
        try Dir.cwd().deleteFile(h.io, nfc_abs);
        try h.writeFile(work_dir, nfd_rel, "v2-atomic-nfd-save\n");

        const r = try h.runCli(&.{ "metafs", "snap", "w1", "-m", "snap after atomic nfd save", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const snap_sha = j.value.object.get("data").?.object.get("git_commit_sha").?.string;

        var ls = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "ls-tree", "-r", "-z", snap_sha }, true);
        defer ls.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ls.exit_code);

        var cafe_entries: usize = 0;
        var it = std.mem.splitScalar(u8, ls.stdout, 0);
        while (it.next()) |rec| {
            if (rec.len == 0) continue;
            const tab = std.mem.indexOfScalar(u8, rec, '\t') orelse continue;
            const path = rec[tab + 1 ..];
            if (std.mem.eql(u8, path, nfc_rel) or std.mem.eql(u8, path, nfd_rel)) {
                cafe_entries += 1;
                if (builtin.os.tag == .macos) try std.testing.expectEqualStrings(nfc_rel, path);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), cafe_entries);
    }

    // 1B. `metafs restore --discard-changes` across `file <-> dir` and `symlink <-> dir`.
    try h.writeFile(work_dir, "bar", "i am a file\n");
    const sym_abs = try Dir.path.join(gpa, &.{ work_dir, "sym_item" });
    defer gpa.free(sym_abs);
    try Dir.cwd().symLink(h.io, "src.txt", sym_abs, .{});

    var ckpt_file: [:0]u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "snap", "w1", "-m", "bar-is-file-sym-is-link", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ckpt_file = try gpa.dupeZ(u8, j.value.object.get("data").?.object.get("git_commit_sha").?.string);
    }
    defer gpa.free(ckpt_file);

    const bar_abs = try Dir.path.join(gpa, &.{ work_dir, "bar" });
    defer gpa.free(bar_abs);
    try Dir.cwd().deleteFile(h.io, bar_abs);
    try h.writeFile(work_dir, "bar/mod.zig", "pub const x = 1;\n");
    try Dir.cwd().deleteFile(h.io, sym_abs);
    try h.writeFile(work_dir, "sym_item/inner.zig", "pub const s = 2;\n");

    var ckpt_dir: [:0]u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "snap", "w1", "-m", "bar-and-sym-are-dirs", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ckpt_dir = try gpa.dupeZ(u8, j.value.object.get("data").?.object.get("git_commit_sha").?.string);
    }
    defer gpa.free(ckpt_dir);

    // Restore `dir -> file` and `dir -> symlink`.
    {
        const r = try h.runCli(&.{ "metafs", "restore", "w1", ckpt_file, "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);

        const bar_bytes = try h.readFile(work_dir, "bar");
        defer gpa.free(bar_bytes);
        try std.testing.expectEqualStrings("i am a file\n", bar_bytes);

        const sym_st = try Dir.cwd().statFile(h.io, sym_abs, .{ .follow_symlinks = false });
        try std.testing.expectEqual(Io.File.Kind.sym_link, sym_st.kind);
    }

    // Restore `file -> dir` and `symlink -> dir`.
    {
        const r = try h.runCli(&.{ "metafs", "restore", "w1", ckpt_dir, "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);

        const mod_bytes = try h.readFile(work_dir, "bar/mod.zig");
        defer gpa.free(mod_bytes);
        try std.testing.expectEqualStrings("pub const x = 1;\n", mod_bytes);
        const sym_inner = try h.readFile(work_dir, "sym_item/inner.zig");
        defer gpa.free(sym_inner);
        try std.testing.expectEqualStrings("pub const s = 2;\n", sym_inner);
    }

    // Preserved ignored file under `bar/` must fail closed without `--clean-ignored`, then succeed with `--clean-ignored`.
    try h.writeFile(work_dir, "bar/local.ignored", "keep-unless-clean-ignored\n");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "w1", ckpt_file, "--discard-changes", "--json" }, .git_conflict, "GIT_FAILED");
    try std.testing.expect(h.fileExists(work_dir, "bar/local.ignored"));
    {
        const r = try h.runCli(&.{ "metafs", "restore", "w1", ckpt_file, "--discard-changes", "--clean-ignored", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const bar_bytes = try h.readFile(work_dir, "bar");
        defer gpa.free(bar_bytes);
        try std.testing.expectEqualStrings("i am a file\n", bar_bytes);
    }

    // 1D. macOS `clonefileatSafe` same-inode guard via `cow.macos`.
    if (builtin.os.tag == .macos) {
        var wd = try Dir.cwd().openDir(h.io, work_dir, .{ .iterate = true, .follow_symlinks = false });
        defer wd.close(h.io);
        const rc = cow.macos.clonefileatSafe(wd.handle, "bar", wd.handle, "bar");
        try std.testing.expectEqual(@as(c_int, -1), rc);
        try std.testing.expectEqual(std.c.E.EXIST, std.c.errno(rc));
    }

    try h.assertGlobalInvariants(host_snap, .{ .run_fsck = true });
}
