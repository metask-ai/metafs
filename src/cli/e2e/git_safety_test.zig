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

    // Commit NFC non-ASCII + Linux-authored NFD + ASCII case-collision candidates on host, then
    // poison host `.git/config` with `core.ignorecase=false` and `core.precomposeUnicode=false`!
    const nfc_rel = "caf\xc3\xa9.txt";
    const nfd_rel = "cafe\xcc\x81.txt";
    const linux_nfd_rel = "linux_cafe\xcc\x81.txt";
    const linux_nfc_rel = "linux_caf\xc3\xa9.txt";
    try h.writeFile(h.repo_root, nfc_rel, "v1-host-nfc\n");
    try h.writeFile(h.repo_root, "docs/\xe4\xb8\xad\xe6\x96\x87.md", "cjk-host\n");
    try h.writeFile(h.repo_root, "case_file.txt", "ascii-v1\n");
    try h.writeFile(h.repo_root, "src/case_dir/item.zig", "pub const k = 1;\n");
    {
        var r_cfg = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "core.precomposeUnicode", "true" }, false);
        defer r_cfg.deinit(gpa);
        var r_add = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "." }, false);
        defer r_add.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_add.exit_code);

        // Inject a Linux-authored NFD path directly into the initial host commit (`Repro C`).
        try h.writeFile(h.repo_root, linux_nfd_rel, "linux-nfd-v1\n");
        const linux_nfd_abs = try Dir.path.join(gpa, &.{ h.repo_root, linux_nfd_rel });
        defer gpa.free(linux_nfd_abs);
        var r_ho = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "hash-object", "-w", linux_nfd_abs }, false);
        defer r_ho.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_ho.exit_code);
        const nfd_blob = git.parseShaHex(r_ho.stdout).?;
        const cacheinfo_arg = try std.fmt.allocPrint(gpa, "100644,{s},{s}", .{ &nfd_blob, linux_nfd_rel });
        defer gpa.free(cacheinfo_arg);
        var r_ui = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "update-index", "--add", "--cacheinfo", cacheinfo_arg }, false);
        defer r_ui.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_ui.exit_code);

        var r_cm = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "add nfc + linux nfd files",
        }, false);
        defer r_cm.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_cm.exit_code);

        // Poison `.git/config` (`Repro A` + `Repro B`) before `metafs sys init` / `metafs create`.
        var r_ic = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "core.ignorecase", "false" }, false);
        defer r_ic.deinit(gpa);
        var r_pu = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "core.precomposeUnicode", "false" }, false);
        defer r_pu.deinit(gpa);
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

    // 1A. Atomic unlink + recreate across BOTH NFC->NFD AND ASCII case-changes (`case_file.txt` -> `CASE_FILE.txt`,
    //     `src/case_dir` -> `src/CASE_DIR`) followed by `metafs snap` must emit strictly ONE tree entry per item.
    {
        const nfc_abs = try Dir.path.join(gpa, &.{ work_dir, nfc_rel });
        defer gpa.free(nfc_abs);
        try Dir.cwd().deleteFile(h.io, nfc_abs);
        try h.writeFile(work_dir, nfd_rel, "v2-atomic-nfd-save\n");

        const cf_abs = try Dir.path.join(gpa, &.{ work_dir, "case_file.txt" });
        defer gpa.free(cf_abs);
        try Dir.cwd().deleteFile(h.io, cf_abs);
        try h.writeFile(work_dir, "CASE_FILE.txt", "ascii-v2-upper\n");

        const cd_abs = try Dir.path.join(gpa, &.{ work_dir, "src", "case_dir" });
        defer gpa.free(cd_abs);
        try Dir.cwd().deleteTree(h.io, cd_abs);
        try h.writeFile(work_dir, "src/CASE_DIR/item.zig", "pub const k = 2;\n");
        try h.writeFile(work_dir, "src/CASE_DIR/item2.zig", "pub const k2 = 3;\n");
        try h.writeFile(work_dir, linux_nfd_rel, "linux-nfd-v2-edited\n");

        const r = try h.runCli(&.{ "metafs", "snap", "w1", "-m", "snap after nfd and ascii case changes", "--json" });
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
        var linux_cafe_entries: usize = 0;
        var case_file_entries: usize = 0;
        var lower_dir_entries: usize = 0;
        var upper_dir_entries: usize = 0;
        var it = std.mem.splitScalar(u8, ls.stdout, 0);
        while (it.next()) |rec| {
            if (rec.len == 0) continue;
            const tab = std.mem.indexOfScalar(u8, rec, '\t') orelse continue;
            const path = rec[tab + 1 ..];
            if (std.mem.eql(u8, path, nfc_rel) or std.mem.eql(u8, path, nfd_rel)) {
                cafe_entries += 1;
                if (builtin.os.tag == .macos) try std.testing.expectEqualStrings(nfc_rel, path);
            }
            if (std.mem.eql(u8, path, linux_nfd_rel) or std.mem.eql(u8, path, linux_nfc_rel)) {
                linux_cafe_entries += 1;
            }
            if (std.ascii.eqlIgnoreCase(path, "case_file.txt")) case_file_entries += 1;
            if (std.mem.startsWith(u8, path, "src/case_dir/")) lower_dir_entries += 1;
            if (std.mem.startsWith(u8, path, "src/CASE_DIR/")) upper_dir_entries += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), cafe_entries);
        try std.testing.expectEqual(@as(usize, 1), linux_cafe_entries);
        try std.testing.expectEqual(@as(usize, 1), case_file_entries);
        try std.testing.expectEqual(@as(usize, 2), lower_dir_entries + upper_dir_entries);
        try std.testing.expect(lower_dir_entries == 0 or upper_dir_entries == 0);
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

    // Preserved ignored file under `bar/` must fail closed without `--clean-ignored`, then succeed with `--clean-ignored`
    // even when `bar/` also contains a bound Unix domain socket (`app.sock`) and a read-only `0o555` directory.
    try h.writeFile(work_dir, "bar/local.ignored", "keep-unless-clean-ignored\n");
    try h.writeFile(work_dir, "bar/ro_dir/ro.txt", "ro-payload\n");
    var sock_fd: c_int = -1;
    defer if (builtin.os.tag != .windows and sock_fd >= 0) {
        _ = std.c.close(sock_fd);
    };
    if (builtin.os.tag != .windows) {
        const ro_dir_abs = try Dir.path.join(gpa, &.{ work_dir, "bar", "ro_dir" });
        defer gpa.free(ro_dir_abs);
        var ro_d = try Dir.cwd().openDir(h.io, ro_dir_abs, .{ .follow_symlinks = false });
        defer ro_d.close(h.io);
        try ro_d.setPermissions(h.io, .fromMode(0o555));

        const sock_abs = try std.fmt.allocPrintSentinel(gpa, "{s}/bar/app.sock", .{work_dir}, 0);
        defer gpa.free(sock_abs);
        var sun: std.c.sockaddr.un = std.mem.zeroes(std.c.sockaddr.un);
        if (sock_abs.len < sun.path.len) {
            sock_fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
            if (sock_fd >= 0) {
                sun.family = std.c.AF.UNIX;
                @memcpy(std.mem.asBytes(&sun.path)[0..sock_abs.len], sock_abs[0..sock_abs.len]);
                _ = std.c.bind(sock_fd, @ptrCast(&sun), @intCast(@sizeOf(std.c.sockaddr.un)));
            }
        }
    }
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

    // 1C. Round-2 restore regressions:
    //     - Outgoing tracked files replaced by unsnapped non-empty dir (`out_nonempty/wip.txt`),
    //       unsnapped empty dir (`out_empty/`), and outgoing dir containing a bound `AF_UNIX` socket
    //       (`out_sock_dir/app.sock`).
    //     - Case-aliased target ancestor dir (`ckpt_dir` tracks `bar/mod.zig`, `s_upper` snaps uppercase
    //       file `BAR`, unsnapped `rm BAR && mkdir bar && write bar/wip.txt` -> restore `ckpt_dir`).
    {
        const r0 = try h.runCli(&.{ "metafs", "restore", "w1", ckpt_dir, "--discard-changes", "--json" });
        defer gpa.free(r0.stdout);
        defer gpa.free(r0.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r0.code);

        try Dir.cwd().deleteTree(h.io, bar_abs);
        try h.writeFile(work_dir, "BAR", "uppercase-tracked-bar\n");
        try h.writeFile(work_dir, "out_nonempty", "was-a-file-1\n");
        try h.writeFile(work_dir, "out_empty", "was-a-file-2\n");
        try h.writeFile(work_dir, "out_sock_dir/tracked.txt", "outgoing-with-socket\n");

        const rs = try h.runCli(&.{ "metafs", "snap", "w1", "-m", "outgoing files + BAR + out_sock_dir", "--json" });
        defer gpa.free(rs.stdout);
        defer gpa.free(rs.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rs.code);

        const upper_bar_abs = try Dir.path.join(gpa, &.{ work_dir, "BAR" });
        defer gpa.free(upper_bar_abs);
        const out_ne_abs = try Dir.path.join(gpa, &.{ work_dir, "out_nonempty" });
        defer gpa.free(out_ne_abs);
        const out_em_abs = try Dir.path.join(gpa, &.{ work_dir, "out_empty" });
        defer gpa.free(out_em_abs);

        try Dir.cwd().deleteFile(h.io, upper_bar_abs);
        try h.writeFile(work_dir, "bar/wip.txt", "unsnapped-in-bar\n");
        try Dir.cwd().deleteFile(h.io, out_ne_abs);
        try h.writeFile(work_dir, "out_nonempty/wip.txt", "unsnapped-in-out-nonempty\n");
        try Dir.cwd().deleteFile(h.io, out_em_abs);
        try Dir.cwd().createDirPath(h.io, out_em_abs);

        var out_sock_fd: c_int = -1;
        defer if (builtin.os.tag != .windows and out_sock_fd >= 0) {
            _ = std.c.close(out_sock_fd);
        };
        if (builtin.os.tag != .windows) {
            const out_sock_abs = try std.fmt.allocPrintSentinel(gpa, "{s}/out_sock_dir/app.sock", .{work_dir}, 0);
            defer gpa.free(out_sock_abs);
            var sun2: std.c.sockaddr.un = std.mem.zeroes(std.c.sockaddr.un);
            if (out_sock_abs.len < sun2.path.len) {
                out_sock_fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
                if (out_sock_fd >= 0) {
                    sun2.family = std.c.AF.UNIX;
                    @memcpy(std.mem.asBytes(&sun2.path)[0..out_sock_abs.len], out_sock_abs[0..out_sock_abs.len]);
                    _ = std.c.bind(out_sock_fd, @ptrCast(&sun2), @intCast(@sizeOf(std.c.sockaddr.un)));
                }
            }
        }

        const rr = try h.runCli(&.{ "metafs", "restore", "w1", ckpt_dir, "--discard-changes", "--clean-ignored", "--clean-build", "--json" });
        defer gpa.free(rr.stdout);
        defer gpa.free(rr.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rr.code);

        try std.testing.expect(!h.fileExists(work_dir, "out_nonempty"));
        try std.testing.expect(!h.fileExists(work_dir, "out_empty"));
        try std.testing.expect(!h.fileExists(work_dir, "out_sock_dir"));
        try std.testing.expect(!h.fileExists(work_dir, "bar/wip.txt"));
        const mod_bytes = try h.readFile(work_dir, "bar/mod.zig");
        defer gpa.free(mod_bytes);
        try std.testing.expectEqualStrings("pub const x = 1;\n", mod_bytes);
    }

    // 1D. macOS `clonefileatSafe` same-inode guard via `cow.macos`.
    if (builtin.os.tag == .macos) {
        var wd = try Dir.cwd().openDir(h.io, work_dir, .{ .iterate = true, .follow_symlinks = false });
        defer wd.close(h.io);
        const rc = cow.macos.clonefileatSafe(wd.handle, "bar", wd.handle, "bar");
        try std.testing.expectEqual(@as(c_int, -1), rc);
        try std.testing.expectEqual(std.c.E.EXIST, std.c.errno(rc));
    }

    // 1E. Round-3 regressions:
    //     - Clean `metafs restore w1 w1@base` (WITHOUT `--discard-changes`) when `w1@base` tracks a
    //       Linux-authored NFD path (`linux_cafe\xcc\x81.txt`) and `work_dir` has a nested empty
    //       directory `empty_parent/empty_child` (forcing `isWorkTreeCleanAgainst` into `ls-files --others`).
    //     - Zero-write `metafs restore w1 w1@base --discard-changes --dry-run` on a dirty worktree:
    //       writes ZERO loose objects into `<repo>/.git/objects/` and succeeds when `nodes/<id>` and
    //       `<repo>/.git/objects` are `0o555` read-only.
    {
        const r_to_base = try h.runCli(&.{ "metafs", "restore", "w1", "w1@base", "--discard-changes", "--json" });
        defer gpa.free(r_to_base.stdout);
        defer gpa.free(r_to_base.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r_to_base.code);

        const empty_nested = try Dir.path.join(gpa, &.{ work_dir, "empty_parent", "empty_child" });
        defer gpa.free(empty_nested);
        try Dir.cwd().createDirPath(h.io, empty_nested);

        // Must NOT fail with `DIRTY_WORKTREE` (`exit 3`) due to precomposed NFC `ls-files --others` alias.
        const r_clean_restore = try h.runCli(&.{ "metafs", "restore", "w1", "w1@base", "--json" });
        defer gpa.free(r_clean_restore.stdout);
        defer gpa.free(r_clean_restore.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r_clean_restore.code);

        try h.writeFile(work_dir, "dirty_dry_run.txt", "unique-dry-run-payload-zero-loose-objects\n");

        const CountObjs = struct {
            fn count(io_h: Io, p: []const u8) !usize {
                var d = try Dir.cwd().openDir(io_h, p, .{ .iterate = true, .follow_symlinks = false });
                defer d.close(io_h);
                return walk(io_h, d);
            }
            fn walk(io_h: Io, d: Dir) !usize {
                var n: usize = 0;
                var it = d.iterate();
                while (try it.next(io_h)) |ent| {
                    if (std.mem.eql(u8, ent.name, ".") or std.mem.eql(u8, ent.name, "..")) continue;
                    const kind = switch (ent.kind) {
                        .unknown => (try d.statFile(io_h, ent.name, .{ .follow_symlinks = false })).kind,
                        else => ent.kind,
                    };
                    if (kind == .directory) {
                        var sub = try d.openDir(io_h, ent.name, .{ .iterate = true, .follow_symlinks = false });
                        defer sub.close(io_h);
                        n += try walk(io_h, sub);
                    } else {
                        n += 1;
                    }
                }
                return n;
            }
        };

        const git_objs_abs = try Dir.path.join(gpa, &.{ h.repo_root, ".git", "objects" });
        defer gpa.free(git_objs_abs);
        const node_dir_abs = Dir.path.dirname(work_dir).?;
        const objs_before = try CountObjs.count(h.io, git_objs_abs);

        if (builtin.os.tag != .windows) {
            var nd = try Dir.cwd().openDir(h.io, node_dir_abs, .{ .follow_symlinks = false });
            defer nd.close(h.io);
            try nd.setPermissions(h.io, .fromMode(0o555));
            var od = try Dir.cwd().openDir(h.io, git_objs_abs, .{ .follow_symlinks = false });
            defer od.close(h.io);
            try od.setPermissions(h.io, .fromMode(0o555));
        }
        defer if (builtin.os.tag != .windows) {
            if (Dir.cwd().openDir(h.io, git_objs_abs, .{ .follow_symlinks = false })) |od_val| {
                var od = od_val;
                od.setPermissions(h.io, .fromMode(0o755)) catch {};
                od.close(h.io);
            } else |_| {}
            if (Dir.cwd().openDir(h.io, node_dir_abs, .{ .follow_symlinks = false })) |nd_val| {
                var nd = nd_val;
                nd.setPermissions(h.io, .fromMode(0o755)) catch {};
                nd.close(h.io);
            } else |_| {}
        };

        const r_dry = try h.runCli(&.{ "metafs", "restore", "w1", "w1@base", "--discard-changes", "--dry-run", "--json" });
        defer gpa.free(r_dry.stdout);
        defer gpa.free(r_dry.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r_dry.code);
        try std.testing.expect(h.fileExists(work_dir, "dirty_dry_run.txt"));
        try std.testing.expectEqual(objs_before, try CountObjs.count(h.io, git_objs_abs));

        if (builtin.os.tag != .windows) {
            var od = try Dir.cwd().openDir(h.io, git_objs_abs, .{ .follow_symlinks = false });
            try od.setPermissions(h.io, .fromMode(0o755));
            od.close(h.io);
            var nd = try Dir.cwd().openDir(h.io, node_dir_abs, .{ .follow_symlinks = false });
            try nd.setPermissions(h.io, .fromMode(0o755));
            nd.close(h.io);
        }
        const dirty_abs = try Dir.path.join(gpa, &.{ work_dir, "dirty_dry_run.txt" });
        defer gpa.free(dirty_abs);
        try Dir.cwd().deleteFile(h.io, dirty_abs);
        const empty_parent_abs = try Dir.path.join(gpa, &.{ work_dir, "empty_parent" });
        defer gpa.free(empty_parent_abs);
        try Dir.cwd().deleteTree(h.io, empty_parent_abs);
    }

    try h.assertGlobalInvariants(host_snap, .{ .run_fsck = true });
}

fn createSyntheticExternalCommit(
    gpa: std.mem.Allocator,
    h: *Harness,
    git_dir: []const u8,
    parent_sha: [40]u8,
    ref_name: []const u8,
    entries: []const struct { mode: []const u8, path: []const u8, content: []const u8 },
    msg: []const u8,
) ![40]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try Dir.realPathFileAlloc(tmp.dir, h.io, ".", gpa);
    defer gpa.free(tmp_root);
    const tmp_idx = try Dir.path.join(gpa, &.{ tmp_root, "ext_synth_idx" });
    defer gpa.free(tmp_idx);

    const tmp_env: git.GitEnv = .{
        .git_dir = git_dir,
        .work_tree = tmp_root,
        .index_file = tmp_idx,
        .base_environ = &h.env_map,
    };

    var info_buf: std.ArrayList(u8) = .empty;
    defer info_buf.deinit(gpa);
    for (entries) |e| {
        if (std.mem.eql(u8, e.mode, "160000")) {
            const sub_sha = git.parseShaHex(e.content).?;
            try info_buf.print(gpa, "160000 commit {s}\t{s}\x00", .{ &sub_sha, e.path });
        } else {
            var ho = try git.runBareGitWithStdin(gpa, h.io, git_dir, &.{ "hash-object", "-w", "--stdin" }, e.content, false, &h.env_map);
            defer ho.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), ho.exit_code);
            const blob_sha = git.parseShaHex(ho.stdout).?;
            try info_buf.print(gpa, "{s} blob {s}\t{s}\x00", .{ e.mode, &blob_sha, e.path });
        }
    }

    var ui = try git.runExtGitWithStdin(gpa, h.io, tmp_env, &.{ "update-index", "-z", "--index-info" }, info_buf.items, false);
    defer ui.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ui.exit_code);

    var wt = try git.runExtGit(gpa, h.io, tmp_env, &.{"write-tree"}, false);
    defer wt.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), wt.exit_code);
    const tree_sha = git.parseShaHex(wt.stdout).?;

    var ct = try git.runBareGit(gpa, h.io, git_dir, &.{ "commit-tree", &tree_sha, "-p", &parent_sha, "-m", msg }, false, &h.env_map);
    defer ct.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ct.exit_code);
    const commit_sha = git.parseShaHex(ct.stdout).?;

    try git.updateRefCas(gpa, h.io, git_dir, ref_name, commit_sha, git.zero_sha, &h.env_map);
    return commit_sha;
}

test "E2E Wave 2 P0-1 & P0-3: external restore protects preserved seeds/ignored/build, unpins cursor refs on preflight abort, and rejects APFS colliding target trees" {
    const builtin = @import("builtin");
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // Seed `.gitignore`, `.metafs.json` (`exclude_dirs: ["dist"]`), and ignored `.env` + `vendor/lib` seeds on host.
    try h.writeFile(h.repo_root, ".gitignore", ".env\n*.ignored\ndist/\nvendor/lib\n");
    try h.writeFile(h.repo_root, ".metafs.json", "{\"version\":2,\"exclude_dirs\":[\"dist\"]}\n");
    try h.writeFile(h.repo_root, "src.txt", "base-v1\n");
    {
        var r_add = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "." }, false);
        defer r_add.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_add.exit_code);
        var r_cm = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "base with gitignore and exclude_dirs",
        }, false);
        defer r_cm.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_cm.exit_code);
    }
    try h.writeFile(h.repo_root, ".env", "HOST_SEED_SECRET=never-overwrite\n");
    try h.writeFile(h.repo_root, "vendor/lib", "SEED_FILE_AT_SUBMOD_PATH=keep\n");

    var head_res = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
    defer head_res.deinit(gpa);
    const base_sha = git.parseShaHex(head_res.stdout).?;
    const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(git_dir);

    // Author external host branches (via bare/temp-index plumbing so host worktree & HEAD stay untouched!).
    const ext_safe_sha = try createSyntheticExternalCommit(gpa, &h, git_dir, base_sha, "refs/heads/ext/safe", &.{
        .{ .mode = "100644", .path = ".gitignore", .content = ".env\n*.ignored\ndist/\nvendor/lib\n" },
        .{ .mode = "100644", .path = ".metafs.json", .content = "{\"version\":2,\"exclude_dirs\":[\"dist\"]}\n" },
        .{ .mode = "100644", .path = "src.txt", .content = "external-safe-v2\n" },
    }, "external safe commit");
    const ext_env_sha = try createSyntheticExternalCommit(gpa, &h, git_dir, base_sha, "refs/heads/ext/tracks-env", &.{
        .{ .mode = "100644", .path = ".gitignore", .content = "*.ignored\ndist/\n" },
        .{ .mode = "100644", .path = "src.txt", .content = "clobber-attempt\n" },
        .{ .mode = "100644", .path = ".env", .content = "TRACKED_PLACEHOLDER=clobbered\n" },
    }, "external commit tracking .env");
    const ext_env_v2_sha = try createSyntheticExternalCommit(gpa, &h, git_dir, ext_env_sha, "refs/heads/ext/tracks-env-v2", &.{
        .{ .mode = "100644", .path = ".gitignore", .content = "*.ignored\ndist/\n" },
        .{ .mode = "100644", .path = "src.txt", .content = "tracked-env-v2\n" },
        .{ .mode = "100644", .path = ".env", .content = "TRACKED_ENV=v2-updated\n" },
    }, "external commit tracking .env v2");
    const ext_env_upper_sha = try createSyntheticExternalCommit(gpa, &h, git_dir, base_sha, "refs/heads/ext/tracks-env-upper", &.{
        .{ .mode = "100644", .path = "src.txt", .content = "clobber-upper\n" },
        .{ .mode = "100644", .path = ".ENV", .content = "UPPER_ENV=clobbered\n" },
    }, "external commit tracking .ENV");
    const ext_ign_sha = try createSyntheticExternalCommit(gpa, &h, git_dir, base_sha, "refs/heads/ext/tracks-ignored", &.{
        .{ .mode = "100644", .path = ".gitignore", .content = ".env\n*.ignored\ndist/\nvendor/lib\n" },
        .{ .mode = "100644", .path = ".metafs.json", .content = "{\"version\":2,\"exclude_dirs\":[\"dist\"]}\n" },
        .{ .mode = "100644", .path = "src.txt", .content = "with-tracked-ignored\n" },
        .{ .mode = "100644", .path = "local.ignored", .content = "TRACKED_IGNORED=from-ext\n" },
    }, "external commit tracking local.ignored");
    const ext_build_sha = try createSyntheticExternalCommit(gpa, &h, git_dir, base_sha, "refs/heads/ext/tracks-dist", &.{
        .{ .mode = "100644", .path = ".gitignore", .content = ".env\n*.ignored\ndist/\nvendor/lib\n" },
        .{ .mode = "100644", .path = ".metafs.json", .content = "{\"version\":2,\"exclude_dirs\":[\"dist\"]}\n" },
        .{ .mode = "100644", .path = "src.txt", .content = "with-tracked-dist\n" },
        .{ .mode = "100644", .path = "dist/bundle.js", .content = "console.log('tracked-dist');\n" },
    }, "external commit tracking dist/bundle.js");
    const ext_case_collide_sha = try createSyntheticExternalCommit(gpa, &h, git_dir, base_sha, "refs/heads/ext/collide-case", &.{
        .{ .mode = "100644", .path = "Foo.txt", .content = "upper\n" },
        .{ .mode = "100644", .path = "foo.txt", .content = "lower\n" },
    }, "external commit with Foo.txt + foo.txt");
    const ext_df_collide_sha = try createSyntheticExternalCommit(gpa, &h, git_dir, base_sha, "refs/heads/ext/collide-df", &.{
        .{ .mode = "100644", .path = "bar", .content = "bar-file\n" },
        .{ .mode = "100644", .path = "BAR/x.txt", .content = "BAR-dir-child\n" },
    }, "external commit with bar + BAR/x.txt");
    const ext_unicode_collide_sha = try createSyntheticExternalCommit(gpa, &h, git_dir, base_sha, "refs/heads/ext/collide-nfc-nfd", &.{
        .{ .mode = "100644", .path = "caf\xc3\xa9.txt", .content = "nfc\n" },
        .{ .mode = "100644", .path = "cafe\xcc\x81.txt", .content = "nfd\n" },
    }, "external commit with NFC + NFD");
    const ext_smp_collide_sha = try createSyntheticExternalCommit(gpa, &h, git_dir, base_sha, "refs/heads/ext/collide-smp-2f800", &.{
        .{ .mode = "100644", .path = "\xf0\xaf\xa0\x80.txt", .content = "smp-2f800\n" },
        .{ .mode = "100644", .path = "\xe4\xb8\xbd.txt", .content = "bmp-4e3d\n" },
    }, "external commit with SMP U+2F800 + U+4E3D");
    const ext_submod_dir_sha = try createSyntheticExternalCommit(gpa, &h, git_dir, base_sha, "refs/heads/ext/submod-as-dir", &.{
        .{ .mode = "100644", .path = ".gitignore", .content = ".env\n*.ignored\ndist/\nvendor/lib\n" },
        .{ .mode = "100644", .path = "src.txt", .content = "vendor-as-tracked-dir\n" },
        .{ .mode = "100644", .path = "vendor/lib/foo.c", .content = "int foo(void) { return 42; }\n" },
    }, "external commit with tracked vendor/lib/foo.c");
    const ext_submod_file_sha = try createSyntheticExternalCommit(gpa, &h, git_dir, base_sha, "refs/heads/ext/submod-as-file", &.{
        .{ .mode = "100644", .path = ".gitignore", .content = ".env\n*.ignored\ndist/\n" },
        .{ .mode = "100644", .path = "src.txt", .content = "vendor-as-regular-file\n" },
        .{ .mode = "100644", .path = "vendor/lib", .content = "VENDOR_LIB_AS_FILE=1\n" },
    }, "external commit with regular file vendor/lib");
    const ext_submod_gitlink_sha = try createSyntheticExternalCommit(gpa, &h, git_dir, base_sha, "refs/heads/ext/submod-gitlink", &.{
        .{ .mode = "100644", .path = ".gitignore", .content = ".env\n*.ignored\ndist/\n" },
        .{ .mode = "100644", .path = "src.txt", .content = "vendor-as-gitlink\n" },
        .{ .mode = "160000", .path = "vendor/lib", .content = &base_sha },
    }, "external commit with 160000 gitlink vendor/lib");

    var host_snap = try hmod.HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_snap.deinit(gpa);

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    var work_dir: []u8 = undefined;
    var node_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "w-p0", "--from", "host", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        work_dir = try gpa.dupe(u8, data.get("work_path").?.string);
        node_id = try gpa.dupe(u8, data.get("node_id").?.string);
    }
    defer gpa.free(work_dir);
    defer gpa.free(node_id);

    // Add post-clone gitignored file and ephemeral build artifact inside `w-p0`.
    try h.writeFile(work_dir, "local.ignored", "POST_CLONE_SECRET=keep\n");
    try h.writeFile(work_dir, "dist/bundle.js", "EPHEMERAL_BUNDLE=keep\n");

    const cursor_ref = try git.formatCursorRef(gpa, node_id);
    defer gpa.free(cursor_ref);
    const cursor_next_ref = try git.formatCursorNextRef(gpa, node_id);
    defer gpa.free(cursor_next_ref);

    const ext_env_spec = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{&ext_env_sha}, 0);
    defer gpa.free(ext_env_spec);
    const ext_env_upper_spec = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{&ext_env_upper_sha}, 0);
    defer gpa.free(ext_env_upper_spec);
    const ext_safe_spec = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{&ext_safe_sha}, 0);
    defer gpa.free(ext_safe_spec);
    const ext_ign_spec = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{&ext_ign_sha}, 0);
    defer gpa.free(ext_ign_spec);
    const ext_build_spec = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{&ext_build_sha}, 0);
    defer gpa.free(ext_build_spec);
    const ext_case_spec = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{&ext_case_collide_sha}, 0);
    defer gpa.free(ext_case_spec);
    const ext_df_spec = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{&ext_df_collide_sha}, 0);
    defer gpa.free(ext_df_spec);
    const ext_unicode_spec = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{&ext_unicode_collide_sha}, 0);
    defer gpa.free(ext_unicode_spec);
    const ext_smp_spec = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{&ext_smp_collide_sha}, 0);
    defer gpa.free(ext_smp_spec);

    // 1. P0-1 (direct `cursor` pin unpin path, `existing_cursor == null`):
    //    External restore to `ext_env_sha` MUST fail closed in preflight (both `--dry-run` and real,
    //    even with `--clean-ignored --clean-build`), preserve `.env`, unpin `cursor_ref`, and leave
    //    `w-p0` in `ready` state (zero `needs_doctor` / `NODE_BUSY`).
    for ([_][]const [:0]const u8{
        &.{ "metafs", "restore", "w-p0", ext_env_spec, "--dry-run", "--json" },
        &.{ "metafs", "restore", "w-p0", ext_env_spec, "--json" },
        &.{ "metafs", "restore", "w-p0", ext_env_spec, "--clean-ignored", "--clean-build", "--json" },
    }) |argv| {
        const r = try h.runCli(argv);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.git_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const err_obj = j.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("GIT_FAILED", err_obj.get("code").?.string);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("message").?.string, "seed") != null);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("hint").?.string, ".env") != null);
    }
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, git_dir, cursor_ref, &h.env_map)) == null);
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, git_dir, cursor_next_ref, &h.env_map)) == null);
    {
        const env_data = try h.readFile(work_dir, ".env");
        defer gpa.free(env_data);
        try std.testing.expectEqualStrings("HOST_SEED_SECRET=never-overwrite\n", env_data);
        const src_data = try h.readFile(work_dir, "src.txt");
        defer gpa.free(src_data);
        try std.testing.expectEqualStrings("base-v1\n", src_data);
    }

    // 2. Restore to safe external commit `ext_safe_sha` so `cursor_ref` IS now populated (`existing_cursor != null`),
    //    then verify preflight aborts ALSO unpin `cursor_next_ref` cleanly!
    {
        const r = try h.runCli(&.{ "metafs", "restore", "w-p0", ext_safe_spec, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expectEqual(ext_safe_sha, (try git.readRefIfExists(gpa, h.io, git_dir, cursor_ref, &h.env_map)).?);
    }

    // Re-test `.env` seed protection (and `.ENV` case-alias on macOS) along the `cursor-next` pin path!
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "w-p0", ext_env_spec, "--json" }, .git_conflict, "GIT_FAILED");
    if (builtin.os.tag == .macos) {
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "w-p0", ext_env_upper_spec, "--json" }, .git_conflict, "GIT_FAILED");
    }
    try std.testing.expectEqual(ext_safe_sha, (try git.readRefIfExists(gpa, h.io, git_dir, cursor_ref, &h.env_map)).?);
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, git_dir, cursor_next_ref, &h.env_map)) == null);

    // 3. Post-clone gitignored (`local.ignored`) and ephemeral build (`dist/bundle.js`) protection + flag unlock.
    {
        const r_ign_fail = try h.runCli(&.{ "metafs", "restore", "w-p0", ext_ign_spec, "--json" });
        defer gpa.free(r_ign_fail.stdout);
        defer gpa.free(r_ign_fail.stderr);
        try std.testing.expectEqual(core.ExitCode.git_conflict, r_ign_fail.code);
        var j = try parseJsonTree(gpa, r_ign_fail.stdout);
        defer j.deinit();
        try std.testing.expect(std.mem.indexOf(u8, j.value.object.get("error").?.object.get("hint").?.string, "--clean-ignored") != null);
        try std.testing.expect((try git.readRefIfExists(gpa, h.io, git_dir, cursor_next_ref, &h.env_map)) == null);

        const r_ign_ok = try h.runCli(&.{ "metafs", "restore", "w-p0", ext_ign_spec, "--clean-ignored", "--json" });
        defer gpa.free(r_ign_ok.stdout);
        defer gpa.free(r_ign_ok.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r_ign_ok.code);
        const ign_after = try h.readFile(work_dir, "local.ignored");
        defer gpa.free(ign_after);
        try std.testing.expectEqualStrings("TRACKED_IGNORED=from-ext\n", ign_after);
    }
    {
        const r_bld_fail = try h.runCli(&.{ "metafs", "restore", "w-p0", ext_build_spec, "--json" });
        defer gpa.free(r_bld_fail.stdout);
        defer gpa.free(r_bld_fail.stderr);
        try std.testing.expectEqual(core.ExitCode.git_conflict, r_bld_fail.code);
        var j = try parseJsonTree(gpa, r_bld_fail.stdout);
        defer j.deinit();
        try std.testing.expect(std.mem.indexOf(u8, j.value.object.get("error").?.object.get("hint").?.string, "--clean-build") != null);
        try std.testing.expect((try git.readRefIfExists(gpa, h.io, git_dir, cursor_next_ref, &h.env_map)) == null);

        const r_bld_ok = try h.runCli(&.{ "metafs", "restore", "w-p0", ext_build_spec, "--clean-build", "--json" });
        defer gpa.free(r_bld_ok.stdout);
        defer gpa.free(r_bld_ok.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r_bld_ok.code);
        const bld_after = try h.readFile(work_dir, "dist/bundle.js");
        defer gpa.free(bld_after);
        try std.testing.expectEqualStrings("console.log('tracked-dist');\n", bld_after);
    }

    // 4. P0-3: Unrepresentable colliding target trees (`Foo.txt` + `foo.txt`, `bar` + `BAR/x.txt`, `NFC` + `NFD`)
    //    reject cleanly in preflight before mutating `work/` and unpin `cursor_next_ref`.
    if (git.runner.probeWorkTreeIgnoreCase(h.io, work_dir)) {
        for ([_][:0]const u8{ ext_case_spec, ext_df_spec }) |bad_spec| {
            const r_bad = try h.runCli(&.{ "metafs", "restore", "w-p0", bad_spec, "--json" });
            defer gpa.free(r_bad.stdout);
            defer gpa.free(r_bad.stderr);
            try std.testing.expectEqual(core.ExitCode.git_conflict, r_bad.code);
            var j = try parseJsonTree(gpa, r_bad.stdout);
            defer j.deinit();
            try std.testing.expectEqualStrings("GIT_FAILED", j.value.object.get("error").?.object.get("code").?.string);
            try std.testing.expect(std.mem.indexOf(u8, j.value.object.get("error").?.object.get("message").?.string, "colliding") != null);
            try std.testing.expect(!h.fileExists(work_dir, "Foo.txt"));
            try std.testing.expect(!h.fileExists(work_dir, "bar"));
            try std.testing.expect((try git.readRefIfExists(gpa, h.io, git_dir, cursor_next_ref, &h.env_map)) == null);
        }
    }
    if (builtin.os.tag == .macos) {
        for ([_][]const [:0]const u8{
            &.{ "metafs", "restore", "w-p0", ext_unicode_spec, "--dry-run", "--json" },
            &.{ "metafs", "restore", "w-p0", ext_unicode_spec, "--json" },
            &.{ "metafs", "restore", "w-p0", ext_smp_spec, "--dry-run", "--json" },
            &.{ "metafs", "restore", "w-p0", ext_smp_spec, "--json" },
        }) |argv| {
            const r_u = try h.runCli(argv);
            defer gpa.free(r_u.stdout);
            defer gpa.free(r_u.stderr);
            try std.testing.expectEqual(core.ExitCode.git_conflict, r_u.code);
            try std.testing.expect(!h.fileExists(work_dir, "caf\xc3\xa9.txt"));
            try std.testing.expect(!h.fileExists(work_dir, "\xf0\xaf\xa0\x80.txt"));
            try std.testing.expect((try git.readRefIfExists(gpa, h.io, git_dir, cursor_next_ref, &h.env_map)) == null);
        }
    }

    // 4b. Wave 3 P0-1 & P0-3 E2E:
    //     - Rename inherited seed `.env` -> `.ENV` on case-insensitive APFS and run `metafs restore w-p0 w-p0@base --clean-ignored`:
    //       `.ENV` MUST survive as `inherited_seed` while post-clone `temp_post.ignored` is deleted!
    //     - Verify real workspace index `git write-tree` matches `w-p0@base^{tree}` after restore!
    if (git.runner.probeWorkTreeIgnoreCase(h.io, work_dir) and builtin.os.tag != .windows) {
        const lower_env_z = try std.fmt.allocPrintSentinel(gpa, "{s}/.env", .{work_dir}, 0);
        defer gpa.free(lower_env_z);
        const upper_env_z = try std.fmt.allocPrintSentinel(gpa, "{s}/.ENV", .{work_dir}, 0);
        defer gpa.free(upper_env_z);
        try std.testing.expectEqual(@as(c_int, 0), std.c.rename(lower_env_z.ptr, upper_env_z.ptr));
        defer _ = std.c.rename(upper_env_z.ptr, lower_env_z.ptr);

        try h.writeFile(work_dir, "temp_post.ignored", "must-be-deleted-by-clean-ignored\n");
        for ([_][]const [:0]const u8{
            &.{ "metafs", "restore", "w-p0", "w-p0@base", "--discard-changes", "--clean-ignored", "--dry-run", "--json" },
            &.{ "metafs", "restore", "w-p0", "w-p0@base", "--discard-changes", "--clean-ignored", "--json" },
        }) |argv| {
            const r_alias = try h.runCli(argv);
            defer gpa.free(r_alias.stdout);
            defer gpa.free(r_alias.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r_alias.code);
            var j_alias = try parseJsonTree(gpa, r_alias.stdout);
            defer j_alias.deinit();
            const d_alias = j_alias.value.object.get("data").?.object;
            try std.testing.expect(d_alias.get("seeds_preserved").?.integer >= 2);
        }
        try std.testing.expect(!h.fileExists(work_dir, "temp_post.ignored"));
        const upper_data = try h.readFile(work_dir, ".ENV");
        defer gpa.free(upper_data);
        try std.testing.expectEqualStrings("HOST_SEED_SECRET=never-overwrite\n", upper_data);

        const ws_index_abs = try std.fmt.allocPrint(gpa, "{s}/index", .{Dir.path.dirname(work_dir).?});
        defer gpa.free(ws_index_abs);
        const ws_git_env: git.GitEnv = .{
            .git_dir = git_dir,
            .work_tree = work_dir,
            .index_file = ws_index_abs,
            .base_environ = &h.env_map,
        };
        var base_tree_res = try git.runBareGit(gpa, h.io, git_dir, &.{ "rev-parse", "--verify", "HEAD^{tree}" }, true, &h.env_map);
        defer base_tree_res.deinit(gpa);
        const base_tree_sha = git.parseShaHex(base_tree_res.stdout).?;
        try git.rollback.verifyIndexWriteTreeMatches(gpa, h.io, ws_git_env, base_tree_sha);
    }

    // 5. Positive control: workspace created from a commit that ALREADY tracks `.env` restores `.env` normally!
    const from_env_spec = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{&ext_env_sha}, 0);
    defer gpa.free(from_env_spec);
    const to_env_v2_spec = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{&ext_env_v2_sha}, 0);
    defer gpa.free(to_env_v2_spec);
    var tracked_env_work: []u8 = undefined;
    {
        const rc = try h.runCli(&.{ "metafs", "create", "w-tracked-env", "--from", from_env_spec, "--seeds", "none", "--json" });
        defer gpa.free(rc.stdout);
        defer gpa.free(rc.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rc.code);
        var j = try parseJsonTree(gpa, rc.stdout);
        defer j.deinit();
        tracked_env_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(tracked_env_work);
    {
        const rr = try h.runCli(&.{ "metafs", "restore", "w-tracked-env", to_env_v2_spec, "--json" });
        defer gpa.free(rr.stdout);
        defer gpa.free(rr.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rr.code);
        const env_v2 = try h.readFile(tracked_env_work, ".env");
        defer gpa.free(env_v2);
        try std.testing.expectEqualStrings("TRACKED_ENV=v2-updated\n", env_v2);
    }

    // 6. Full 4-way `160000` gitlink round-trip E2E regression:
    //    (a) `100644 vendor/lib/foo.c` <-> `160000 vendor/lib` (both directions, without `--clean-ignored`).
    //    (b) `160000 vendor/lib` <-> `100644 vendor/lib` (regular file, plus fail-closed when `vendor/lib/` is populated).
    //    (c) `160000 vendor/lib` -> `absent` (`ext_safe_spec`): preserves populated `vendor/lib/keep.txt` and prunes empty `vendor/lib` + `vendor`.
    //    (d) Preserved non-dir seed file at `vendor/lib` -> `160000 vendor/lib` rejects in preflight and unpins `cursor_next_ref`.
    {
        const sub_dir_spec = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{&ext_submod_dir_sha}, 0);
        defer gpa.free(sub_dir_spec);
        const sub_file_spec = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{&ext_submod_file_sha}, 0);
        defer gpa.free(sub_file_spec);
        const sub_gl_spec = try std.fmt.allocPrintSentinel(gpa, "host@{s}", .{&ext_submod_gitlink_sha}, 0);
        defer gpa.free(sub_gl_spec);

        var sub_work: []u8 = undefined;
        var sub_node_id: []u8 = undefined;
        {
            const rc = try h.runCli(&.{ "metafs", "create", "w-submod", "--from", sub_dir_spec, "--seeds", "none", "--json" });
            defer gpa.free(rc.stdout);
            defer gpa.free(rc.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, rc.code);
            var j = try parseJsonTree(gpa, rc.stdout);
            defer j.deinit();
            const data = j.value.object.get("data").?.object;
            sub_work = try gpa.dupe(u8, data.get("work_path").?.string);
            sub_node_id = try gpa.dupe(u8, data.get("node_id").?.string);
        }
        defer gpa.free(sub_work);
        defer gpa.free(sub_node_id);

        const sub_cursor_next = try git.formatCursorNextRef(gpa, sub_node_id);
        defer gpa.free(sub_cursor_next);

        // (a) `100644 vendor/lib/foo.c -> 160000 vendor/lib -> 100644 vendor/lib/foo.c`.
        {
            const rr_gl = try h.runCli(&.{ "metafs", "restore", "w-submod", sub_gl_spec, "--json" });
            defer gpa.free(rr_gl.stdout);
            defer gpa.free(rr_gl.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, rr_gl.code);
            try std.testing.expect(!h.fileExists(sub_work, "vendor/lib/foo.c"));
        }
        {
            const rr_dir_dry = try h.runCli(&.{ "metafs", "restore", "w-submod", sub_dir_spec, "--dry-run", "--json" });
            defer gpa.free(rr_dir_dry.stdout);
            defer gpa.free(rr_dir_dry.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, rr_dir_dry.code);
            try std.testing.expect(!h.fileExists(sub_work, "vendor/lib/foo.c"));

            const rr_dir = try h.runCli(&.{ "metafs", "restore", "w-submod", sub_dir_spec, "--json" });
            defer gpa.free(rr_dir.stdout);
            defer gpa.free(rr_dir.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, rr_dir.code);
            const foo_c = try h.readFile(sub_work, "vendor/lib/foo.c");
            defer gpa.free(foo_c);
            try std.testing.expectEqualStrings("int foo(void) { return 42; }\n", foo_c);
        }

        // (b) `100644 vendor/lib/foo.c -> 160000 vendor/lib <-> 100644 vendor/lib` (regular file).
        {
            const rr_gl = try h.runCli(&.{ "metafs", "restore", "w-submod", sub_gl_spec, "--json" });
            defer gpa.free(rr_gl.stdout);
            defer gpa.free(rr_gl.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, rr_gl.code);

            const rr_file = try h.runCli(&.{ "metafs", "restore", "w-submod", sub_file_spec, "--json" });
            defer gpa.free(rr_file.stdout);
            defer gpa.free(rr_file.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, rr_file.code);
            const vfile = try h.readFile(sub_work, "vendor/lib");
            defer gpa.free(vfile);
            try std.testing.expectEqualStrings("VENDOR_LIB_AS_FILE=1\n", vfile);

            const rr_back_gl = try h.runCli(&.{ "metafs", "restore", "w-submod", sub_gl_spec, "--json" });
            defer gpa.free(rr_back_gl.stdout);
            defer gpa.free(rr_back_gl.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, rr_back_gl.code);
        }

        // Populate `160000 vendor/lib` with `vendor/lib/keep.txt`:
        // - `160000 vendor/lib -> 100644 vendor/lib` MUST fail closed in preflight and unpin `cursor_next_ref`!
        // - `160000 vendor/lib -> absent` (`ext_safe_spec`) MUST succeed and preserve `vendor/lib/keep.txt`!
        try h.writeFile(sub_work, "vendor/lib/keep.txt", "SUBMOD_POPULATED=keep\n");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "w-submod", sub_file_spec, "--discard-changes", "--json" }, .git_conflict, "GIT_FAILED");
        try std.testing.expect((try git.readRefIfExists(gpa, h.io, git_dir, sub_cursor_next, &h.env_map)) == null);
        {
            const rr_abs_pop = try h.runCli(&.{ "metafs", "restore", "w-submod", ext_safe_spec, "--discard-changes", "--json" });
            defer gpa.free(rr_abs_pop.stdout);
            defer gpa.free(rr_abs_pop.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, rr_abs_pop.code);
            const keep_txt = try h.readFile(sub_work, "vendor/lib/keep.txt");
            defer gpa.free(keep_txt);
            try std.testing.expectEqualStrings("SUBMOD_POPULATED=keep\n", keep_txt);
        }

        // (c) Clean empty `160000 vendor/lib -> absent` (`ext_safe_spec`) prunes empty `vendor/lib` and `vendor`!
        {
            const sub_vendor_abs = try Dir.path.join(gpa, &.{ sub_work, "vendor" });
            defer gpa.free(sub_vendor_abs);
            Dir.cwd().deleteTree(h.io, sub_vendor_abs) catch {};

            const rr_gl_empty = try h.runCli(&.{ "metafs", "restore", "w-submod", sub_gl_spec, "--json" });
            defer gpa.free(rr_gl_empty.stdout);
            defer gpa.free(rr_gl_empty.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, rr_gl_empty.code);
            try std.testing.expect(h.fileExists(sub_work, "vendor/lib"));

            const rr_abs_empty = try h.runCli(&.{ "metafs", "restore", "w-submod", ext_safe_spec, "--json" });
            defer gpa.free(rr_abs_empty.stdout);
            defer gpa.free(rr_abs_empty.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, rr_abs_empty.code);
            try std.testing.expect(!h.fileExists(sub_work, "vendor/lib"));
            try std.testing.expect(!h.fileExists(sub_work, "vendor"));
        }

        // (d) Preserved non-dir seed file at `vendor/lib` inside `w-p0` -> `160000 vendor/lib` rejects in preflight and unpins `cursor_next_ref`.
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "w-p0", sub_gl_spec, "--clean-ignored", "--json" }, .git_conflict, "GIT_FAILED");
        const seed_vlib = try h.readFile(work_dir, "vendor/lib");
        defer gpa.free(seed_vlib);
        try std.testing.expectEqualStrings("SEED_FILE_AT_SUBMOD_PATH=keep\n", seed_vlib);
        try std.testing.expect((try git.readRefIfExists(gpa, h.io, git_dir, cursor_next_ref, &h.env_map)) == null);
    }

    // Verify zero `needs_doctor`/`pending` ops in `op_journal`, `.env` seed in `w-p0` still intact, and global invariants pass!
    {
        const env_final = try h.readFile(work_dir, ".env");
        defer gpa.free(env_final);
        try std.testing.expectEqualStrings("HOST_SEED_SECRET=never-overwrite\n", env_final);

        const st_res = try h.runCli(&.{ "metafs", "status", "w-p0", "--json" });
        defer gpa.free(st_res.stdout);
        defer gpa.free(st_res.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, st_res.code);
    }

    try h.assertGlobalInvariants(host_snap, .{ .run_fsck = true });
}
