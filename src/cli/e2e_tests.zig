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
