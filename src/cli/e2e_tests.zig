//! M1 End-to-End integration and acceptance test suite (Phase 3).
//! Uses isolated `METAFS_HOME` and real temp git repositories inside `std.testing.tmpDir`,
//! executing under `std.testing.allocator` with zero leak tolerance.

const std = @import("std");
const core = @import("core");
const git = @import("git");
const cli = @import("root.zig");
const Io = std.Io;
const Dir = Io.Dir;

const Harness = struct {
    allocator: std.mem.Allocator,
    io: Io,
    tmp: std.testing.TmpDir,
    metafs_home: []u8,
    repo_root: []u8,
    env_map: std.process.Environ.Map,

    fn init(allocator: std.mem.Allocator) !Harness {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        var rel_buf: [128]u8 = undefined;
        const rel = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        const base_z = try Dir.cwd().realPathFileAlloc(io, rel, allocator);
        defer allocator.free(base_z);

        const home = try Dir.path.join(allocator, &.{ base_z, "metafs_home" });
        errdefer allocator.free(home);
        const repo = try Dir.path.join(allocator, &.{ base_z, "repo" });
        errdefer allocator.free(repo);

        try Dir.cwd().createDirPath(io, home);
        try Dir.cwd().createDirPath(io, repo);

        var env_map = std.process.Environ.Map.init(allocator);
        errdefer env_map.deinit();
        try env_map.put("METAFS_HOME", home);
        try env_map.put("HOME", home);
        try env_map.put("GIT_AUTHOR_NAME", "Test");
        try env_map.put("GIT_AUTHOR_EMAIL", "test@localhost");
        try env_map.put("GIT_COMMITTER_NAME", "Test");
        try env_map.put("GIT_COMMITTER_EMAIL", "test@localhost");
        try env_map.put("PATH", "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin");

        var h: Harness = .{
            .allocator = allocator,
            .io = io,
            .tmp = tmp,
            .metafs_home = home,
            .repo_root = repo,
            .env_map = env_map,
        };
        try h.initGitRepo();
        return h;
    }

    fn deinit(self: *Harness) void {
        self.env_map.deinit();
        self.allocator.free(self.repo_root);
        self.allocator.free(self.metafs_home);
        self.tmp.cleanup();
    }

    fn initGitRepo(self: *Harness) !void {
        const a = self.allocator;
        {
            var r = try git.runGitInCwd(a, self.io, self.repo_root, &.{ "init", "-b", "main" }, false);
            defer r.deinit(a);
            try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        }
        try self.writeFile(self.repo_root, ".gitignore", ".env.local\nbuild/\ntarget/\n.zig-cache/\nzig-out/\n*.ignored\n");
        try self.writeFile(self.repo_root, "src.txt", "v0\n");
        try self.writeFile(self.repo_root, ".env.local", "SECRET=42\n");
        {
            var r = try git.runGitInCwd(a, self.io, self.repo_root, &.{ "add", ".gitignore", "src.txt" }, false);
            defer r.deinit(a);
            try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        }
        {
            var r = try git.runGitInCwd(a, self.io, self.repo_root, &.{
                "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "initial",
            }, false);
            defer r.deinit(a);
            try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        }
    }

    fn writeFile(self: *Harness, dir_abs: []const u8, rel: []const u8, content: []const u8) !void {
        const p = try Dir.path.join(self.allocator, &.{ dir_abs, rel });
        defer self.allocator.free(p);
        if (Dir.path.dirname(p)) |parent| {
            try Dir.cwd().createDirPath(self.io, parent);
        }
        try Dir.cwd().writeFile(self.io, .{ .sub_path = p, .data = content });
    }

    fn readFile(self: *Harness, dir_abs: []const u8, rel: []const u8) ![]u8 {
        const p = try Dir.path.join(self.allocator, &.{ dir_abs, rel });
        defer self.allocator.free(p);
        return try Dir.cwd().readFileAlloc(self.io, p, self.allocator, .limited(1024 * 1024));
    }

    fn fileExists(self: *Harness, dir_abs: []const u8, rel: []const u8) bool {
        const p = Dir.path.join(self.allocator, &.{ dir_abs, rel }) catch return false;
        defer self.allocator.free(p);
        _ = Dir.cwd().statFile(self.io, p, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    fn runCli(self: *Harness, argv: []const [:0]const u8) !struct { code: core.ExitCode, stdout: []u8, stderr: []u8 } {
        var out_w: Io.Writer.Allocating = .init(self.allocator);
        errdefer out_w.deinit();
        var err_w: Io.Writer.Allocating = .init(self.allocator);
        errdefer err_w.deinit();

        const code = cli.runWithEnv(self.allocator, self.io, &self.env_map, self.repo_root, argv, &out_w.writer, &err_w.writer);
        const out = try out_w.toOwnedSlice();
        errdefer self.allocator.free(out);
        const err_out = try err_w.toOwnedSlice();
        return .{ .code = code, .stdout = out, .stderr = err_out };
    }
};

fn parseJsonTree(allocator: std.mem.Allocator, raw: []const u8) !std.json.Parsed(std.json.Value) {
    const trimmed = std.mem.trimEnd(u8, raw, "\n");
    return try std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{});
}

test "E2E 1: full M1 lifecycle with dry-run, JSON envelopes, and GC purge" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // init
    {
        const r = try h.runCli(&.{ "metafs", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("ok").?.bool);
        try std.testing.expectEqualStrings("init", j.value.object.get("command").?.string);
    }

    // idempotent init
    {
        const r = try h.runCli(&.{ "metafs", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("already_initialized").?.bool);
    }

    // create ws-1
    var ws1_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "ws-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        ws1_path = try gpa.dupe(u8, data.get("work_path").?.string);
        try std.testing.expectEqual(@as(i64, 1), data.get("seed_files_count").?.integer);
        try std.testing.expectEqualStrings("clean", data.get("host_dirty_state").?.string);
    }
    defer gpa.free(ws1_path);

    // No `.git` or `.metadata_never_index` inside workspace; Spotlight marker sits in `<node_id>/`.
    try std.testing.expect(!h.fileExists(ws1_path, ".git"));
    try std.testing.expect(!h.fileExists(ws1_path, ".metadata_never_index"));
    try std.testing.expect(h.fileExists(ws1_path, ".env.local"));
    if (@import("builtin").os.tag == .macos) {
        const node_parent = Dir.path.dirname(ws1_path).?;
        try std.testing.expect(h.fileExists(node_parent, ".metadata_never_index"));
    }

    // duplicate name -> exit 3
    {
        const r = try h.runCli(&.{ "metafs", "create", "ws-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
    }

    // edit + status + diff + checkpoint
    try h.writeFile(ws1_path, "src.txt", "v1\n");
    {
        const r = try h.runCli(&.{ "metafs", "status", "ws-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("files_changed").?.integer);
    }
    {
        const r = try h.runCli(&.{ "metafs", "diff", "ws-1", "--stat", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "checkpoint", "ws-1", "-m", "v1 edit", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("seq").?.integer);
        try std.testing.expect(!j.value.object.get("data").?.object.get("unchanged").?.bool);
    }

    // further edit + untracked + rollback --dry-run (leaves disk untouched) + real rollback
    try h.writeFile(ws1_path, "src.txt", "v2\n");
    try h.writeFile(ws1_path, "temp.txt", "untracked\n");
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "ws-1", "--to", "ckpt-1", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expect(h.fileExists(ws1_path, "temp.txt"));
    }
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "ws-1", "--to", "ckpt-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("build_generation").?.integer);
    }
    const content = try h.readFile(ws1_path, "src.txt");
    defer gpa.free(content);
    try std.testing.expectEqualStrings("v1\n", content);
    try std.testing.expect(!h.fileExists(ws1_path, "temp.txt"));
    try std.testing.expect(h.fileExists(ws1_path, ".env.local"));

    // commit + rm (now export_fresh -> succeeds without --force) + gc --purge-tombstones
    {
        const r = try h.runCli(&.{ "metafs", "commit", "ws-1", "--branch", "metafs/task-1", "-m", "ship v1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "tree", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "list", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "ws-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "gc", "--purge-tombstones", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("tombstones_purged").?.integer);
    }
}

test "E2E 2: 3-level genealogy, tombstone survival, and Decision 2A seed fallback" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // host_root -> A -> B -> C
    var path_a: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "A", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        path_a = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(path_a);

    try h.writeFile(path_a, "src.txt", "from-A\n");
    {
        const r = try h.runCli(&.{ "metafs", "checkpoint", "A", "-m", "A-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    var path_b: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "fork", "A", "B", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        path_b = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(path_b);

    try h.writeFile(path_b, "src.txt", "from-B\n");
    var path_c: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "fork", "B", "C", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        path_c = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
        try std.testing.expectEqual(@as(i64, 3), j.value.object.get("data").?.object.get("depth").?.integer);
    }
    defer gpa.free(path_c);

    // Prune parent A while B and C are alive.
    {
        const r = try h.runCli(&.{ "metafs", "rm", "A", "--force", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // tree --json preserves A as tombstone placeholder above B -> C.
    {
        const r = try h.runCli(&.{ "metafs", "tree", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const nodes = j.value.object.get("data").?.object.get("nodes").?.array.items;
        var found_a = false;
        for (nodes) |n| {
            const o = n.object;
            if (std.mem.eql(u8, o.get("name").?.string, "A")) {
                found_a = true;
                try std.testing.expect(o.get("is_tombstone_placeholder").?.bool);
                try std.testing.expectEqualStrings("pruned", o.get("state").?.string);
            }
        }
        try std.testing.expect(found_a);
    }

    // B and C continue working cleanly; gc --purge-tombstones refuses to delete A.
    {
        const r = try h.runCli(&.{ "metafs", "status", "B", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "C", "--to", "base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "gc", "--purge-tombstones", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 0), j.value.object.get("data").?.object.get("tombstones_purged").?.integer);
    }

    // Decision 2A: fork A D --at ckpt-1 AFTER A is pruned replenishes .env.local with host_fallback!
    {
        const r = try h.runCli(&.{ "metafs", "fork", "A", "D", "--at", "ckpt-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("host_fallback", data.get("seed_origin").?.string);
        const path_d = data.get("work_path").?.string;
        try std.testing.expect(h.fileExists(path_d, ".env.local"));
        const d_src = try h.readFile(path_d, "src.txt");
        defer gpa.free(d_src);
        try std.testing.expectEqualStrings("from-A\n", d_src);
    }
}

test "E2E 3: dirty-host export guard and depth>=2 fork flattening with zero host mutation" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // Dirty the host repo before init/create.
    try h.writeFile(h.repo_root, "src.txt", "host-dirty\n");
    var host_head_before = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
    defer host_head_before.deinit(gpa);
    var host_status_before = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "status", "--porcelain" }, true);
    defer host_status_before.deinit(gpa);

    {
        const r = try h.runCli(&.{ "metafs", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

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

    // Unflagged commit on dirty-host workspace MUST exit 4 with DIRTY_HOST_ONTO_REQUIRED.
    {
        const r = try h.runCli(&.{ "metafs", "commit", "parent", "--branch", "metafs/dirty-test", "-m", "nope", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.git_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("DIRTY_HOST_ONTO_REQUIRED", j.value.object.get("error").?.object.get("code").?.string);
    }

    // commit --onto head succeeds with includes_host_dirty = true.
    try h.writeFile(path_p, "src.txt", "parent-edit\n");
    {
        const r = try h.runCli(&.{ "metafs", "commit", "parent", "--branch", "metafs/parent-exp", "-m", "parent export", "--onto", "head", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("includes_host_dirty").?.bool);
    }

    // Fork child (depth=2), export with --onto head: ZERO metafs:base / ckpt- commits in rev-list!
    {
        const r = try h.runCli(&.{ "metafs", "fork", "parent", "child", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const cpath = j.value.object.get("data").?.object.get("work_path").?.string;
        try h.writeFile(cpath, "child.txt", "hi\n");
    }
    {
        const r = try h.runCli(&.{ "metafs", "commit", "child", "--branch", "metafs/child-exp", "-m", "child flat", "--onto", "head", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("flattened_fork").?.bool);
    }
    var log_res = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "log", "--format=%s", "refs/heads/metafs/child-exp" }, true);
    defer log_res.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, log_res.stdout, "metafs:base:") == null);
    try std.testing.expect(std.mem.indexOf(u8, log_res.stdout, "metafs:auto-fork:") == null);

    // Host HEAD, status, and dirty file untouched.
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

test "E2E 4: 10 concurrent threads create + checkpoint on shared WAL DB" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const num_workers = 10;
    const WorkerCtx = struct {
        h: *Harness,
        idx: usize,
        ok: bool = false,
        fn run(ctx: *@This()) void {
            const a = ctx.h.allocator;
            var name_buf: [32]u8 = undefined;
            const name_z = std.fmt.bufPrintZ(&name_buf, "worker-{d}", .{ctx.idx}) catch return;

            const c_res = ctx.h.runCli(&.{ "metafs", "create", name_z, "--json" }) catch return;
            defer a.free(c_res.stdout);
            defer a.free(c_res.stderr);
            if (c_res.code != .ok) return;

            var j = parseJsonTree(a, c_res.stdout) catch return;
            defer j.deinit();
            const work_path = j.value.object.get("data").?.object.get("work_path").?.string;
            ctx.h.writeFile(work_path, "src.txt", name_z) catch return;

            const k_res = ctx.h.runCli(&.{ "metafs", "checkpoint", name_z, "-m", "worker-ckpt", "--json" }) catch return;
            defer a.free(k_res.stdout);
            defer a.free(k_res.stderr);
            if (k_res.code != .ok) return;

            ctx.ok = true;
        }
    };

    var contexts: [num_workers]WorkerCtx = undefined;
    var threads: [num_workers]std.Thread = undefined;
    for (0..num_workers) |i| {
        contexts[i] = .{ .h = &h, .idx = i };
        threads[i] = try std.Thread.spawn(.{}, WorkerCtx.run, .{&contexts[i]});
    }
    for (0..num_workers) |i| {
        threads[i].join();
    }
    for (0..num_workers) |i| {
        try std.testing.expect(contexts[i].ok);
    }

    // Verify list sees host_root + 10 workspaces.
    const list_res = try h.runCli(&.{ "metafs", "list", "--json" });
    defer gpa.free(list_res.stdout);
    defer gpa.free(list_res.stderr);
    try std.testing.expectEqual(core.ExitCode.ok, list_res.code);
    var j = try parseJsonTree(gpa, list_res.stdout);
    defer j.deinit();
    try std.testing.expectEqual(@as(usize, 11), j.value.object.get("data").?.object.get("nodes").?.array.items.len);
}

test "E2E 5: rollback refuses active build lease and gc records recovery payload_json" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    var ws_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "lease-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
    }
    defer gpa.free(ws_id);

    const db_plain = try store.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);

    // Insert an active build slot lease and verify rollback refuses exit 3 (ACTIVE_BUILD_LEASE).
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        var stmt = try db.prepare(
            "INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, node_id, adapter, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, command) " ++
                "VALUES (99999, 1, ?, 'zig', 1, 512, 1, 1, 'zig build');",
        );
        defer stmt.deinit();
        try stmt.bindText(1, ws_id);
        try stmt.execDone();
    }
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "lease-ws", "--to", "base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("ACTIVE_BUILD_LEASE", j.value.object.get("error").?.object.get("code").?.string);
    }

    // Clear lease, rm node (runs GC), and verify op_journal recorded checkpoint_id/git_ref/old_sha payload.
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try db.exec("DELETE FROM build_slot_leases;");
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "lease-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        const payload = (try db.queryTextAlloc(gpa, "SELECT payload_json FROM op_journal WHERE op_type = 'gc' LIMIT 1;")).?;
        defer gpa.free(payload);
        var j = try parseJsonTree(gpa, payload);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("checkpoint_id") != null);
        try std.testing.expect(j.value.object.get("git_ref") != null);
        try std.testing.expect(j.value.object.get("old_sha") != null);
    }
}

test "E2E 6: doctor --repair recovers dead-PID pending op, stuck creating node, orphan ref, and .work.tmp.*" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Grab repo_id, host_root id, ws_root, git_dir.
    const db_plain = try store.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);

    var db = try store.Db.openFile(db_z);
    defer db.close();

    var repo_rec = (try store.getRepoByRoot(gpa, &db, h.repo_root)).?;
    defer repo_rec.deinit(gpa);
    var host_node = (try store.getNodeByName(gpa, &db, repo_rec.repo_id, "host_root", false)).?;
    defer host_node.deinit(gpa);

    // Resolve HEAD sha to create a real orphan hidden ref.
    var head_res = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
    defer head_res.deinit(gpa);
    const head_sha = git.parseShaHex(head_res.stdout).?;

    const stuck_id = "n_dead000000000001";
    const orphan_ref = try git.formatHiddenBaseRef(gpa, stuck_id);
    defer gpa.free(orphan_ref);
    {
        var ur = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "update-ref", orphan_ref, &head_sha, &git.zero_sha }, false, &h.env_map);
        defer ur.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ur.exit_code);
    }

    // Insert stuck `creating` node + dead-PID pending op_journal row with payload.
    const work_p = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, stuck_id, "work" });
    defer gpa.free(work_p);
    try store.insertNode(&db, .{
        .node_id = stuck_id,
        .repo_id = repo_rec.repo_id,
        .name = "stuck-ws",
        .node_kind = .workspace,
        .parent_node_id = host_node.node_id,
        .depth = 1,
        .state = .creating,
        .backend_used = .apfs_clonefile,
        .work_path = work_p,
        .created_at_ms = 1,
        .updated_at_ms = 1,
    });
    const dead_payload = try std.fmt.allocPrint(gpa, "{{\"seq\":0,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\",\"proposed_sha\":\"{s}\"}}", .{ orphan_ref, git.zero_sha, head_sha });
    defer gpa.free(dead_payload);
    try store.beginOp(&db, "op_dead00000000001", repo_rec.repo_id, stuck_id, .create, "base_frozen", dead_payload, 999_999_999, 1);

    // Create orphan `.work.tmp.dead` staging directory.
    const tmp_stage = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".work.tmp.dead" });
    defer gpa.free(tmp_stage);
    try Dir.cwd().createDirPath(h.io, tmp_stage);

    // Diagnostic doctor reports unhealthy without mutating.
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(!data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), data.get("stuck_nodes_found").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("orphan_temp_dirs_found").?.integer);
    }

    // doctor --repair cleans everything.
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), data.get("ops_reconciled").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("orphan_refs_deleted").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("stuck_nodes_marked_corrupted").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("orphan_temp_dirs_removed").?.integer);
    }
    try std.testing.expect(!h.fileExists(repo_rec.ws_root_path, ".work.tmp.dead"));

    // Orphan ref must be gone in Git.
    {
        var rev = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", orphan_ref }, true, &h.env_map);
        defer rev.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), rev.exit_code);
    }

    // Now rm --force succeeds on the repaired node.
    {
        const r = try h.runCli(&.{ "metafs", "rm", "stuck-ws", "--force", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Also test rm --force directly on a fresh stuck `creating` node with dead pending op.
    try store.insertNode(&db, .{
        .node_id = "n_dead000000000002",
        .repo_id = repo_rec.repo_id,
        .name = "stuck-direct",
        .node_kind = .workspace,
        .parent_node_id = host_node.node_id,
        .depth = 1,
        .state = .creating,
        .backend_used = .apfs_clonefile,
        .work_path = work_p,
        .created_at_ms = 2,
        .updated_at_ms = 2,
    });
    try store.beginOp(&db, "op_dead00000000002", repo_rec.repo_id, "n_dead000000000002", .create, "clone_tree", "{}", 999_999_999, 2);
    {
        const r = try h.runCli(&.{ "metafs", "rm", "stuck-direct", "--force", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
}

test "E2E 7: re-export without --force, namespace guard, depth>=2 --onto base reject, rollback inode+mtime" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, "keep.txt", "unchanged\n");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "keep.txt" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "add keep",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    {
        const r = try h.runCli(&.{ "metafs", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    var ws_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "exp-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_path = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(ws_path);

    // 2nd commit without --force succeeds via expected_last_export_sha.
    try h.writeFile(ws_path, "src.txt", "exp1\n");
    {
        const r = try h.runCli(&.{ "metafs", "commit", "exp-ws", "--branch", "metafs/reexport", "-m", "first", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.writeFile(ws_path, "src.txt", "exp2\n");
    {
        const r = try h.runCli(&.{ "metafs", "commit", "exp-ws", "--branch", "metafs/reexport", "-m", "second", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Namespace guard rejects feature/custom by default, allows with flag.
    {
        const r = try h.runCli(&.{ "metafs", "commit", "exp-ws", "--branch", "feature/custom", "-m", "ns-nope", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("INVALID_EXPORT_NAMESPACE", j.value.object.get("error").?.object.get("code").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "commit", "exp-ws", "--branch", "feature/custom", "-m", "ns-ok", "--allow-non-metafs-branch", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // depth >= 2 --onto base forbidden.
    {
        const r = try h.runCli(&.{ "metafs", "fork", "exp-ws", "exp-child", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "commit", "exp-child", "--branch", "metafs/bad-onto", "-m", "nope", "--onto", "base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("FORK_ONTO_BASE_FORBIDDEN", j.value.object.get("error").?.object.get("code").?.string);
    }

    // Rollback preserves unchanged keep.txt inode and mtime.
    const keep_abs = try Dir.path.join(gpa, &.{ ws_path, "keep.txt" });
    defer gpa.free(keep_abs);
    const st_before = try Dir.cwd().statFile(h.io, keep_abs, .{ .follow_symlinks = false });
    try h.writeFile(ws_path, "src.txt", "changed-after-base\n");
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "exp-ws", "--to", "base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const st_after = try Dir.cwd().statFile(h.io, keep_abs, .{ .follow_symlinks = false });
    try std.testing.expectEqual(st_before.inode, st_after.inode);
    try std.testing.expectEqual(st_before.mtime.toNanoseconds(), st_after.mtime.toNanoseconds());
}

test "E2E 8: non-git --json error envelope, --from disables Method B, and nested .git guard" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // Create a non-git directory truly outside `/Users/david/prj/Metafs` so `git rev-parse` fails.
    const base_dir = Dir.path.dirname(h.repo_root).?;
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
        try std.testing.expectEqualStrings("NOT_A_GIT_REPO", j.value.object.get("error").?.object.get("code").?.string);
    }

    // init repo, then create --from <alt_src> disables Method B.
    {
        const r = try h.runCli(&.{ "metafs", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const alt_src = try Dir.path.join(gpa, &.{ base_dir, "alt_src" });
    defer gpa.free(alt_src);
    try Dir.cwd().createDirPath(h.io, alt_src);
    try h.writeFile(alt_src, "src.txt", "alt\n");
    try h.writeFile(alt_src, ".gitignore", ".env.local\n");
    const alt_src_z = try gpa.dupeZ(u8, alt_src);
    defer gpa.free(alt_src_z);
    {
        const r = try h.runCli(&.{ "metafs", "create", "from-ws", "--from", alt_src_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("data").?.object.get("used_method_b").?.bool);
    }

    // Nested `.git` inside host repo rejects create with NESTED_GIT_UNSUPPORTED.
    const nested_git = try Dir.path.join(gpa, &.{ h.repo_root, "sub", ".git" });
    defer gpa.free(nested_git);
    try Dir.cwd().createDirPath(h.io, nested_git);
    {
        const r = try h.runCli(&.{ "metafs", "create", "nested-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.git_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("NESTED_GIT_UNSUPPORTED", j.value.object.get("error").?.object.get("code").?.string);
    }
}

test "E2E 9: init --adapters, external --config + --exclude, env formats, --strict-cache, doctor adapters" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".claude/secret.txt", "ignore-me\n");
    try h.writeFile(h.repo_root, "CMakeLists.txt", "cmake_minimum_required(VERSION 3.20)\n");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "CMakeLists.txt" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "add cmake",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    // Unknown adapter rejected with exit 2.
    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "bogus", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("UNKNOWN_ADAPTER", j.value.object.get("error").?.object.get("code").?.string);
    }

    // Valid init persists sorted default_adapters.
    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "zig,cpp", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const arr = j.value.object.get("data").?.object.get("default_adapters").?.array;
        try std.testing.expectEqual(@as(usize, 2), arr.items.len);
        try std.testing.expectEqualStrings("cpp", arr.items[0].string);
        try std.testing.expectEqualStrings("zig", arr.items[1].string);
    }

    // External config placed outside repo_root so zero files are written in host repo.
    const ext_cfg_path = try Dir.path.join(gpa, &.{ h.metafs_home, "ext.metafs.json" });
    defer gpa.free(ext_cfg_path);
    try Dir.cwd().writeFile(h.io, .{
        .sub_path = ext_cfg_path,
        .data =
        \\{
        \\  "version": 1,
        \\  "paths": {
        \\    "seed_include": [".env.local"],
        \\    "ephemeral_exclude": []
        \\  }
        \\}
        ,
    });
    const ext_cfg_z = try gpa.dupeZ(u8, ext_cfg_path);
    defer gpa.free(ext_cfg_z);

    var ws_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "cfg-ws", "--config", ext_cfg_z, "--exclude", ".claude", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        ws_path = try gpa.dupe(u8, data.get("work_path").?.string);
        try std.testing.expectEqual(@as(i64, 1), data.get("seed_files_count").?.integer);
    }
    defer gpa.free(ws_path);

    // Zero .metafs.json created in host repo, `.claude` excluded from workspace, `.env.local` seeded.
    try std.testing.expect(!h.fileExists(h.repo_root, ".metafs.json"));
    try std.testing.expect(!h.fileExists(ws_path, ".claude"));
    try std.testing.expect(h.fileExists(ws_path, ".env.local"));

    // env formats: dotenv, sh, json, and --json envelope.
    {
        const r = try h.runCli(&.{ "metafs", "env", "cfg-ws", "--format", "dotenv", "--jobs", "2" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "METAFS_BUILD_JOBS=2") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "ZIG_LOCAL_CACHE_DIR=") != null);
    }
    {
        const r = try h.runCli(&.{ "metafs", "env", "cfg-ws", "--format", "sh", "--jobs", "3" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "export METAFS_BUILD_JOBS='3'") != null);
    }
    {
        const r = try h.runCli(&.{ "metafs", "env", "cfg-ws", "--format", "json", "--jobs", "4" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("4", j.value.object.get("METAFS_BUILD_JOBS").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "env", "cfg-ws", "--json", "--jobs", "2" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const env_obj = j.value.object.get("data").?.object.get("env").?.object;
        try std.testing.expectEqualStrings("2", env_obj.get("METAFS_BUILD_JOBS").?.string);
    }

    // --strict-cache with empty PATH lacking ccache/sccache -> exit 5 CACHE_TOOL_MISSING.
    const empty_bin = try Dir.path.join(gpa, &.{ h.metafs_home, "empty_bin" });
    defer gpa.free(empty_bin);
    try Dir.cwd().createDirPath(h.io, empty_bin);
    const old_path = try gpa.dupe(u8, h.env_map.get("PATH").?);
    defer gpa.free(old_path);
    try h.env_map.put("PATH", empty_bin);
    {
        const r = try h.runCli(&.{ "metafs", "env", "cfg-ws", "--strict-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.env_missing, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("CACHE_TOOL_MISSING", j.value.object.get("error").?.object.get("code").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "exec", "cfg-ws", "--strict-cache", "--json", "--", "true" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.env_missing, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("CACHE_TOOL_MISSING", j.value.object.get("error").?.object.get("code").?.string);
    }
    try h.env_map.put("PATH", old_path);

    // doctor --json reports adapter health entries.
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const adapters = j.value.object.get("data").?.object.get("adapters").?.array;
        try std.testing.expectEqual(@as(usize, 2), adapters.items.len);
        try std.testing.expectEqualStrings("cpp", adapters.items[0].object.get("adapter_id").?.string);
        try std.testing.expectEqualStrings("zig", adapters.items[1].object.get("adapter_id").?.string);
    }
    _ = store;
}

test "E2E 10: exec slot release, exit code 42 passthrough, lease blocks rm/rollback/exec, doctor --repair zombie & Spotlight" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "zig", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    var node_id: []u8 = undefined;
    var ws_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "exec-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        node_id = try gpa.dupe(u8, data.get("node_id").?.string);
        ws_path = try gpa.dupe(u8, data.get("work_path").?.string);
    }
    defer gpa.free(node_id);
    defer gpa.free(ws_path);

    // Real exec writes METAFS_* env inside work_dir and releases slot on completion.
    {
        var out_w: Io.Writer.Allocating = .init(gpa);
        defer out_w.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        const code = cli.runWithEnvCode(gpa, h.io, &h.env_map, h.repo_root, &.{
            "metafs", "exec", "exec-ws", "--jobs", "2", "--", "sh", "-c", "printf '%s|%s' \"$METAFS_NODE_ID\" \"$METAFS_BUILD_JOBS\" > env_out.txt",
        }, &out_w.writer, &err_w.writer);
        try std.testing.expectEqual(@as(u8, 0), code);
    }
    const env_out = try h.readFile(ws_path, "env_out.txt");
    defer gpa.free(env_out);
    const expected_env = try std.fmt.allocPrint(gpa, "{s}|2", .{node_id});
    defer gpa.free(expected_env);
    try std.testing.expectEqualStrings(expected_env, env_out);

    // Child exit code 42 passed through losslessly and slot released.
    {
        var out_w: Io.Writer.Allocating = .init(gpa);
        defer out_w.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        const code = cli.runWithEnvCode(gpa, h.io, &h.env_map, h.repo_root, &.{
            "metafs", "exec", "exec-ws", "--", "sh", "-c", "exit 42",
        }, &out_w.writer, &err_w.writer);
        try std.testing.expectEqual(@as(u8, 42), code);
    }

    const db_plain = try store.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();

    // Verify 0 leases remain after normal + non-zero exec.
    {
        const active = try store.listActiveBuildSlots(gpa, &db);
        defer {
            for (active) |*s| s.deinit(gpa);
            gpa.free(active);
        }
        try std.testing.expectEqual(@as(usize, 0), active.len);
    }

    var repo_rec = (try store.getRepoByRoot(gpa, &db, h.repo_root)).?;
    defer repo_rec.deinit(gpa);

    // Insert live saturating lease -> blocks rm, rollback, and exec (--slot-wait-timeout 0 -> exit 6).
    const my_pid = store.currentPid();
    const my_start = store.getProcessStartTimeMs(my_pid) orelse return error.TestUnexpectedResult;
    {
        var ins = try db.prepare(
            \\INSERT INTO build_slot_leases (
            \\    holder_pid, pid_start_time_ms, node_id, adapter, jobs_granted,
            \\    mem_budget_mb, acquired_at_ms, heartbeat_at_ms, command
            \\) VALUES (?, ?, ?, 'zig', 999, 1024, 1, 1, 'live-saturate');
        );
        defer ins.deinit();
        try ins.bindInt64(1, my_pid);
        try ins.bindInt64(2, my_start);
        try ins.bindText(3, node_id);
        try ins.execDone();
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "exec-ws", "--force", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("ACTIVE_BUILD_LEASE", j.value.object.get("error").?.object.get("code").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "exec-ws", "--to", "base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("ACTIVE_BUILD_LEASE", j.value.object.get("error").?.object.get("code").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "exec", "exec-ws", "--slot-wait-timeout", "0", "--json", "--", "true" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.slot_timeout, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("SLOT_TIMEOUT", j.value.object.get("error").?.object.get("code").?.string);
    }

    // Replace live lease with zombie PID lease and remove Spotlight marker on macOS.
    try db.exec("DELETE FROM build_slot_leases;");
    try db.exec(
        \\INSERT INTO build_slot_leases (
        \\    holder_pid, pid_start_time_ms, node_id, adapter, jobs_granted,
        \\    mem_budget_mb, acquired_at_ms, heartbeat_at_ms, command
        \\) VALUES (999999999, 1000, NULL, 'zig', 4, 1024, 1, 1, 'zombie-build');
    );
    const ws_marker = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".metadata_never_index" });
    defer gpa.free(ws_marker);
    if (@import("builtin").os.tag == .macos) {
        Dir.cwd().deleteFile(h.io, ws_marker) catch {};
    }

    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(!data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), data.get("zombie_slots_found").?.integer);
        if (@import("builtin").os.tag == .macos) {
            try std.testing.expectEqual(@as(i64, 1), data.get("spotlight_markers_missing").?.integer);
        }
    }
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), data.get("zombie_slots_reclaimed").?.integer);
        if (@import("builtin").os.tag == .macos) {
            try std.testing.expectEqual(@as(i64, 1), data.get("spotlight_markers_repaired").?.integer);
            try std.testing.expect(h.fileExists(repo_rec.ws_root_path, ".metadata_never_index"));
        }
    }
}

test "E2E 11: fork --copy-build-cache clones ephemeral build dir and strips rust incremental" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, "Cargo.toml", "[package]\nname = \"demo\"\nversion = \"0.1.0\"\n");
    try h.writeFile(h.repo_root, "build.zig", "");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "Cargo.toml", "build.zig" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "markers",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "rust,zig", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    var p1_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "p1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        p1_path = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(p1_path);

    try h.writeFile(p1_path, ".zig-cache/dummy.o", "obj-bytes");
    try h.writeFile(p1_path, "target/debug/libkeep.rlib", "keep-me");
    try h.writeFile(p1_path, "target/debug/incremental/stale.bin", "drop-me");

    var p2_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "fork", "p1", "p2", "--copy-build-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        p2_path = try gpa.dupe(u8, data.get("work_path").?.string);
        const copied = data.get("copied_build_dirs").?.array;
        try std.testing.expect(copied.items.len >= 2);
    }
    defer gpa.free(p2_path);

    try std.testing.expect(h.fileExists(p2_path, ".zig-cache/dummy.o"));
    try std.testing.expect(h.fileExists(p2_path, "target/debug/libkeep.rlib"));
    try std.testing.expect(!h.fileExists(p2_path, "target/debug/incremental"));
    // Parent's own incremental dir must remain untouched.
    try std.testing.expect(h.fileExists(p1_path, "target/debug/incremental/stale.bin"));
}

test "E2E 12: real Zig build -> edit -> rebuild -> rollback -> rebuild anti-stale binary" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    const build_zig =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const exe = b.addExecutable(.{
        \\        .name = "demo",
        \\        .root_module = b.createModule(.{
        \\            .root_source_file = b.path("src/main.zig"),
        \\            .target = target,
        \\        }),
        \\    });
        \\    b.installArtifact(exe);
        \\}
        \\
    ;
    const main_v1 =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    var buf: [64]u8 = undefined;
        \\    var w: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buf);
        \\    try w.interface.writeAll("BUILD_V1\n");
        \\    try w.flush();
        \\}
        \\
    ;
    const main_v2 =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    var buf: [64]u8 = undefined;
        \\    var w: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buf);
        \\    try w.interface.writeAll("BUILD_V2\n");
        \\    try w.flush();
        \\}
        \\
    ;

    try h.writeFile(h.repo_root, "build.zig", build_zig);
    try h.writeFile(h.repo_root, "src/main.zig", main_v1);
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "build.zig", "src/main.zig" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "zig demo v1",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "zig", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    var ws_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "zws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_path = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(ws_path);

    const bin_path = try Dir.path.join(gpa, &.{ ws_path, "zig-out/bin/demo" });
    defer gpa.free(bin_path);

    // Build v1 via metafs exec.
    {
        const r = try h.runCli(&.{ "metafs", "exec", "zws", "--", "zig", "build" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const run_res = try std.process.run(gpa, h.io, .{ .argv = &.{bin_path} });
        defer gpa.free(run_res.stdout);
        defer gpa.free(run_res.stderr);
        try std.testing.expectEqualStrings("BUILD_V1\n", run_res.stdout);
    }

    // Edit to v2, rebuild, run -> BUILD_V2.
    try h.writeFile(ws_path, "src/main.zig", main_v2);
    {
        const r = try h.runCli(&.{ "metafs", "exec", "zws", "--", "zig", "build" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const run_res = try std.process.run(gpa, h.io, .{ .argv = &.{bin_path} });
        defer gpa.free(run_res.stdout);
        defer gpa.free(run_res.stderr);
        try std.testing.expectEqualStrings("BUILD_V2\n", run_res.stdout);
    }

    // Rollback to base (no --clean-build), rebuild, run -> BUILD_V1 (anti-stale bump works).
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "zws", "--to", "base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "exec", "zws", "--", "zig", "build" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const run_res = try std.process.run(gpa, h.io, .{ .argv = &.{bin_path} });
        defer gpa.free(run_res.stdout);
        defer gpa.free(run_res.stderr);
        try std.testing.expectEqualStrings("BUILD_V1\n", run_res.stdout);
    }
}
