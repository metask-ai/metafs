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
        const inherited_path: []const u8 = if (std.c.getenv("PATH")) |p| std.mem.span(p) else "";
        const full_path = if (inherited_path.len > 0)
            try std.fmt.allocPrint(allocator, "{s}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", .{inherited_path})
        else
            try allocator.dupe(u8, "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin");
        defer allocator.free(full_path);
        try env_map.put("PATH", full_path);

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

    const CliResult = struct { code: core.ExitCode, stdout: []u8, stderr: []u8 };

    fn runCli(self: *Harness, argv: []const [:0]const u8) !CliResult {
        return self.runCliInDir(self.repo_root, argv);
    }

    fn runCliInDir(self: *Harness, cwd: []const u8, argv: []const [:0]const u8) !CliResult {
        var out_w: Io.Writer.Allocating = .init(self.allocator);
        errdefer out_w.deinit();
        var err_w: Io.Writer.Allocating = .init(self.allocator);
        errdefer err_w.deinit();

        const code = cli.runWithEnv(self.allocator, self.io, &self.env_map, cwd, argv, &out_w.writer, &err_w.writer);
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

    // Replenish .env.local via host fallback when forking A D --at ckpt-1 AFTER A is pruned.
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

    // Regression: resolveSeedSourceNode starts at child_id so:
    // (a) fork --at off a ready depth-2 parent reports parent_inherited
    // (b) fork --at off a pruned depth-2 parent under a ready depth-1 parent reports ancestor_fallback.
    var path_p2: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "P1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "fork", "P1", "P2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        path_p2 = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(path_p2);

    try h.writeFile(path_p2, "src.txt", "from-P2\n");
    {
        const r = try h.runCli(&.{ "metafs", "checkpoint", "P2", "-m", "P2-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "fork", "P2", "P_ready", "--at", "ckpt-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("parent_inherited", data.get("seed_origin").?.string);
        const work = data.get("work_path").?.string;
        try std.testing.expect(h.fileExists(work, ".env.local"));
        const s = try h.readFile(work, "src.txt");
        defer gpa.free(s);
        try std.testing.expectEqualStrings("from-P2\n", s);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "P2", "--force", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "fork", "P2", "P_anc", "--at", "ckpt-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("ancestor_fallback", data.get("seed_origin").?.string);
        const work = data.get("work_path").?.string;
        try std.testing.expect(h.fileExists(work, ".env.local"));
        const s = try h.readFile(work, "src.txt");
        defer gpa.free(s);
        try std.testing.expectEqualStrings("from-P2\n", s);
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

    // Insert an active (live PID + real start time) build slot lease and verify rollback refuses exit 3 (ACTIVE_BUILD_LEASE).
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        const my_pid = store.currentPid();
        const my_start = store.getProcessStartTimeMs(my_pid) orelse return error.TestUnexpectedResult;
        var stmt = try db.prepare(
            "INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, node_id, adapter, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, command) " ++
                "VALUES (?, ?, ?, 'zig', 1, 512, 1, 1, 'zig build');",
        );
        defer stmt.deinit();
        try stmt.bindInt64(1, my_pid);
        try stmt.bindInt64(2, my_start);
        try stmt.bindText(3, ws_id);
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

    // Create a non-git directory truly outside the repository root so `git rev-parse` fails.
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

test "E2E 13: tracked build/ & target/ authority, persisted init --exclude, and metadata_json config persistence" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, "CMakeLists.txt", "cmake_minimum_required(VERSION 3.20)\n");
    try h.writeFile(h.repo_root, "Cargo.toml", "[package]\nname = \"demo\"\nversion = \"0.1.0\"\n");
    try h.writeFile(h.repo_root, "build.zig", "");
    try h.writeFile(h.repo_root, "build/eval.zig", "pub const ok = true;\n");
    try h.writeFile(h.repo_root, "target/spec.txt", "tracked-spec\n");
    try h.writeFile(h.repo_root, ".claude/local.json", "{}\n");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "-f", "CMakeLists.txt", "Cargo.toml", "build.zig", "build/eval.zig", "target/spec.txt" }, false);
        defer r1.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r1.exit_code);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "tracked build and target",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    // init persists --exclude .claude without warning or touching repo_root.
    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "cpp,rust,zig", "--exclude", ".claude", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const exc = j.value.object.get("data").?.object.get("default_excludes").?.array;
        try std.testing.expectEqual(@as(usize, 1), exc.items.len);
        try std.testing.expectEqualStrings(".claude", exc.items[0].string);
        const cap = j.value.object.get("data").?.object.get("cow_capability").?.string;
        const warnings = j.value.object.get("warnings").?.array.items;
        for (warnings) |w| {
            try std.testing.expect(std.mem.indexOf(u8, w.string, "exclude") == null);
            try std.testing.expect(std.mem.indexOf(u8, w.string, "not persisted") == null);
        }
        if (!std.mem.eql(u8, cap, "copy_fallback")) {
            try std.testing.expectEqual(@as(usize, 0), warnings.len);
        }
    }

    // External config sets max_jobs_per_ws=1 and must persist via clone_nodes.metadata_json.
    const ext_cfg = try Dir.path.join(gpa, &.{ h.metafs_home, "w3d.json" });
    defer gpa.free(ext_cfg);
    try Dir.cwd().writeFile(h.io, .{
        .sub_path = ext_cfg,
        .data = "{\"version\":1,\"build\":{\"max_jobs_per_ws\":1}}",
    });
    const ext_cfg_z = try gpa.dupeZ(u8, ext_cfg);
    defer gpa.free(ext_cfg_z);

    var ws_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "auth-ws", "--config", ext_cfg_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_path = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
        errdefer gpa.free(ws_path);
        try std.testing.expect(j.value.object.get("warnings").?.array.items.len >= 2);
    }
    defer gpa.free(ws_path);

    // Tracked files survived adapter ephemeral reconciliation; persisted init --exclude dropped `.claude`.
    try std.testing.expect(h.fileExists(ws_path, "build/eval.zig"));
    try std.testing.expect(h.fileExists(ws_path, "target/spec.txt"));
    try std.testing.expect(!h.fileExists(ws_path, ".claude"));

    // env & exec --no-slot --dry-run honor persisted metadata_json max_jobs_per_ws=1.
    {
        const r = try h.runCli(&.{ "metafs", "env", "auth-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("build_jobs").?.integer);
    }
    {
        const r = try h.runCli(&.{ "metafs", "exec", "auth-ws", "--no-slot", "--dry-run", "--json", "--", "true" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("build_jobs").?.integer);
    }

    // Explicit --exclude colliding with tracked path fails exit 2 TRACKED_PATH_EXCLUDED.
    {
        const r = try h.runCli(&.{ "metafs", "create", "bad-excl", "--exclude", "build/eval.zig", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("TRACKED_PATH_EXCLUDED", j.value.object.get("error").?.object.get("code").?.string);
    }

    // rollback --clean-build keeps tracked build/eval.zig and target/spec.txt.
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "auth-ws", "--to", "base", "--clean-build", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expect(h.fileExists(ws_path, "build/eval.zig"));
    try std.testing.expect(h.fileExists(ws_path, "target/spec.txt"));
}

test "E2E 14: single GC fixed-point leaves 0 refs, pre-clone nested .git skips ignored and reports path" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    // Append ignored directory containing nested `.git` (must pass pre-clone scan).
    try h.writeFile(h.repo_root, ".gitignore", ".env.local\nbuild/\ntarget/\n.zig-cache/\nzig-out/\n*.ignored\nignored_sub/\n");
    try h.writeFile(h.repo_root, "ignored_sub/.git/HEAD", "ref: refs/heads/main\n");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", ".gitignore" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "ignore sub",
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

    // Build 3-level chain p1 -> c1 -> g1 with checkpoints, remove all 3, then single gc --purge-tombstones.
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
    try h.writeFile(p1_path, "src.txt", "p1-v1\n");
    {
        const r = try h.runCli(&.{ "metafs", "checkpoint", "p1", "-m", "p1-c1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var c1_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "fork", "p1", "c1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        c1_path = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(c1_path);
    try h.writeFile(c1_path, "src.txt", "c1-v1\n");
    {
        const r = try h.runCli(&.{ "metafs", "checkpoint", "c1", "-m", "c1-c1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "fork", "c1", "g1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    for ([_][:0]const u8{ "g1", "c1", "p1" }) |name| {
        const r = try h.runCli(&.{ "metafs", "rm", name, "--force", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "gc", "--purge-tombstones", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var refs = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "for-each-ref", "refs/metafs" }, true);
        defer refs.deinit(gpa);
        try std.testing.expectEqualStrings("", std.mem.trim(u8, refs.stdout, " \t\r\n"));
    }

    // Unignored nested `.git` fails pre-clone with exact offending path and leaves 0 workspace rows.
    try h.writeFile(h.repo_root, "bad_vendor/sub/.git/HEAD", "ref: refs/heads/main\n");
    {
        const r = try h.runCli(&.{ "metafs", "create", "bad-nested", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.git_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const err_obj = j.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("NESTED_GIT_UNSUPPORTED", err_obj.get("code").?.string);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("message").?.string, "bad_vendor/sub") != null);
    }
    const db_plain = try store.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try store.getRepoByRoot(gpa, &db, h.repo_root)).?;
    defer repo_rec.deinit(gpa);
    const remaining_nodes = try store.listNodes(gpa, &db, repo_rec.repo_id, true);
    defer store.freeRecords(store.CloneNodeRecord, gpa, remaining_nodes);
    try std.testing.expectEqual(@as(usize, 1), remaining_nodes.len); // only host_root
}

test "E2E 15: offline cargo warm + warm_target_cow exec Fresh + RUSTFLAGS mismatch + dirty warm reject" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();
    if (std.c.getenv("PATH")) |p| {
        try h.env_map.put("PATH", std.mem.span(p));
    }
    if (std.c.getenv("HOME")) |home_ptr| {
        try h.env_map.put("HOME", std.mem.span(home_ptr));
    }

    try h.writeFile(h.repo_root, "Cargo.toml",
        \\[package]
        \\name = "warmdemo"
        \\version = "0.1.0"
        \\edition = "2021"
        \\
    );
    try h.writeFile(h.repo_root, "src/main.rs", "fn main() { println!(\"WARM_OK\"); }\n");
    {
        const lock_res = try std.process.run(gpa, h.io, .{
            .argv = &.{ "cargo", "generate-lockfile", "--offline" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
        });
        defer gpa.free(lock_res.stdout);
        defer gpa.free(lock_res.stderr);
        try std.testing.expectEqual(@as(u8, 0), lock_res.term.exited);
    }
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "Cargo.toml", "Cargo.lock", "src/main.rs" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "rust stdlib demo",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "rust", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const warm_cfg = try Dir.path.join(gpa, &.{ h.metafs_home, "rust-warm.json" });
    defer gpa.free(warm_cfg);
    try Dir.cwd().writeFile(h.io, .{
        .sub_path = warm_cfg,
        .data = "{\"version\":1,\"adapters\":{\"enabled\":[\"rust\"],\"rust\":{\"warm_target_cow\":true}}}",
    });
    const warm_cfg_z = try gpa.dupeZ(u8, warm_cfg);
    defer gpa.free(warm_cfg_z);

    var w1_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "w1", "--config", warm_cfg_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        w1_path = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(w1_path);

    // env omits CARGO_HOME, CARGO_ENCODED_RUSTFLAGS, and RUSTC_WRAPPER when warm_target_cow=true.
    {
        const r = try h.runCli(&.{ "metafs", "env", "w1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const env_obj = j.value.object.get("data").?.object.get("env").?.object;
        try std.testing.expect(env_obj.get("CARGO_HOME") == null);
        try std.testing.expect(env_obj.get("CARGO_ENCODED_RUSTFLAGS") == null);
        try std.testing.expect(env_obj.get("RUSTC_WRAPPER") == null);
    }

    // Build w1 offline.
    {
        const r = try h.runCli(&.{ "metafs", "exec", "w1", "--", "cargo", "build", "--offline" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Dirty w1 -> warm rejected exit 3 WARM_DIRTY_WORKSPACE.
    try h.writeFile(w1_path, "src/main.rs", "fn main() { println!(\"DIRTY\"); }\n");
    {
        const r = try h.runCli(&.{ "metafs", "warm", "w1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("WARM_DIRTY_WORKSPACE", j.value.object.get("error").?.object.get("code").?.string);
    }

    // Rollback to base and warm directly via clean-B0 provenance build (--offline, no prior exec needed).
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "w1", "--to", "base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "warm", "w1", "--offline", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("metafs_warm_clean_b0_build", j.value.object.get("data").?.object.get("provenance").?.string);
    }

    // Create w2 with matching env -> seeded=true, cargo build --offline stays Fresh (no "Compiling warmdemo").
    var w2_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "w2", "--config", warm_cfg_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("rust_warm_seeded").?.bool);
        w2_path = try gpa.dupe(u8, data.get("work_path").?.string);
    }
    defer gpa.free(w2_path);
    {
        const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
        const test_bin = std.mem.span(test_bin_c);
        const cargo_res = try std.process.run(gpa, h.io, .{
            .argv = &.{ test_bin, "exec", "w2", "--", "cargo", "build", "--offline" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
        });
        defer gpa.free(cargo_res.stdout);
        defer gpa.free(cargo_res.stderr);
        try std.testing.expectEqual(@as(u8, 0), cargo_res.term.exited);
        try std.testing.expect(std.mem.indexOf(u8, cargo_res.stderr, "Compiling warmdemo") == null);
    }

    // Mismatched RUSTFLAGS -> warm key rejects stale cache (rust_warm_seeded == false).
    try h.env_map.put("RUSTFLAGS", "-C opt-level=1");
    {
        const r = try h.runCli(&.{ "metafs", "create", "w3", "--config", warm_cfg_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("data").?.object.get("rust_warm_seeded").?.bool);
    }
}

test "E2E 16: subprocess METAFS_TEST_BIN --no-slot exclusion and SIGKILL wrapper retains live grandchild lease" {
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "zig", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ws_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "sub-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_path = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(ws_path);

    // 1. Live --no-slot execution blocks rm and rollback with ACTIVE_BUILD_LEASE.
    {
        var child = try std.process.spawn(h.io, .{
            .argv = &.{ test_bin, "exec", "sub-ws", "--no-slot", "--", "sh", "-c", "echo $$ > noslot.pid; sleep 1.2" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        var waited = false;
        defer if (!waited) {
            _ = child.wait(h.io) catch {};
        };

        var tries: usize = 0;
        while (tries < 100 and !h.fileExists(ws_path, "noslot.pid")) : (tries += 1) {
            try h.io.sleep(Io.Duration.fromMilliseconds(20), .awake);
        }
        try std.testing.expect(h.fileExists(ws_path, "noslot.pid"));

        const rm_res = try std.process.run(gpa, h.io, .{
            .argv = &.{ test_bin, "rm", "sub-ws", "--force", "--json" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
        });
        defer gpa.free(rm_res.stdout);
        defer gpa.free(rm_res.stderr);
        try std.testing.expectEqual(@as(u8, 3), rm_res.term.exited);
        try std.testing.expect(std.mem.indexOf(u8, rm_res.stdout, "ACTIVE_BUILD_LEASE") != null);

        const rb_res = try std.process.run(gpa, h.io, .{
            .argv = &.{ test_bin, "rollback", "sub-ws", "--to", "base", "--json" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
        });
        defer gpa.free(rb_res.stdout);
        defer gpa.free(rb_res.stderr);
        try std.testing.expectEqual(@as(u8, 3), rb_res.term.exited);
        try std.testing.expect(std.mem.indexOf(u8, rb_res.stdout, "ACTIVE_BUILD_LEASE") != null);

        _ = try child.wait(h.io);
        waited = true;
    }

    // 2. SIGKILL wrapper while grandchild lives in same process group -> lease stays alive until grandchild exits.
    {
        var child = try std.process.spawn(h.io, .{
            .argv = &.{ test_bin, "exec", "sub-ws", "--", "sh", "-c", "sleep 10 & gc=$!; echo $$ > sh.pid; echo $gc > gc.pid; wait $gc" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        var tries: usize = 0;
        while (tries < 100 and (!h.fileExists(ws_path, "gc.pid") or !h.fileExists(ws_path, "sh.pid"))) : (tries += 1) {
            try h.io.sleep(Io.Duration.fromMilliseconds(20), .awake);
        }
        try std.testing.expect(h.fileExists(ws_path, "gc.pid"));
        try std.testing.expect(h.fileExists(ws_path, "sh.pid"));

        const sh_pid_raw = try h.readFile(ws_path, "sh.pid");
        defer gpa.free(sh_pid_raw);
        const sh_pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, sh_pid_raw, " \t\r\n"), 10);
        const gc_pid_raw = try h.readFile(ws_path, "gc.pid");
        defer gpa.free(gc_pid_raw);
        const gc_pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, gc_pid_raw, " \t\r\n"), 10);
        defer _ = std.c.kill(-sh_pid, std.posix.SIG.KILL);

        const wrap_pid = child.id.?;
        _ = std.c.kill(wrap_pid, std.posix.SIG.KILL);
        _ = try child.wait(h.io);

        // Grandchild still alive -> doctor sees 0 zombie slots, rm still blocked.
        {
            const r = try h.runCli(&.{ "metafs", "doctor", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expectEqual(@as(i64, 0), j.value.object.get("data").?.object.get("zombie_slots_found").?.integer);
        }
        {
            const r = try h.runCli(&.{ "metafs", "rm", "sub-ws", "--force", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expectEqualStrings("ACTIVE_BUILD_LEASE", j.value.object.get("error").?.object.get("code").?.string);
        }

        // Kill grandchild -> `wait $gc` finishes so `sh` (pgid leader) also exits -> doctor --repair reclaims lease.
        _ = std.c.kill(gc_pid, std.posix.SIG.KILL);
        var wait_i: usize = 0;
        while (wait_i < 150 and std.c.kill(-sh_pid, @enumFromInt(0)) == 0) : (wait_i += 1) {
            try h.io.sleep(Io.Duration.fromMilliseconds(20), .awake);
        }
        {
            const r = try h.runCli(&.{ "metafs", "doctor", "--repair", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("zombie_slots_reclaimed").?.integer);
        }
    }
}

test "E2E 17: mock zig build -j injection and no-dup explicit -j5 / --help" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    const mock_zig = try Dir.path.join(gpa, &.{ h.metafs_home, "mock_bin", "zig" });
    defer gpa.free(mock_zig);
    if (Dir.path.dirname(mock_zig)) |d| try Dir.cwd().createDirPath(h.io, d);
    try Dir.cwd().writeFile(h.io, .{
        .sub_path = mock_zig,
        .data = "#!/bin/sh\nprintf '%s' \"$*\" > args.txt\n",
    });
    const f = try Dir.cwd().openFile(h.io, mock_zig, .{ .mode = .read_only });
    defer f.close(h.io);
    try f.setPermissions(h.io, .fromMode(0o755));
    const mock_zig_z = try gpa.dupeZ(u8, mock_zig);
    defer gpa.free(mock_zig_z);

    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "zig", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ws_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "j-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_path = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(ws_path);

    // Injects -j2 right after "build".
    {
        const r = try h.runCli(&.{ "metafs", "exec", "j-ws", "--jobs", "2", "--", mock_zig_z, "build" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const got = try h.readFile(ws_path, "args.txt");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("build -j2", got);
    }
    // Preserves explicit -j5 without duplicating -j2.
    {
        const r = try h.runCli(&.{ "metafs", "exec", "j-ws", "--jobs", "2", "--", mock_zig_z, "build", "-j5" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const got = try h.readFile(ws_path, "args.txt");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("build -j5", got);
    }
    // Skips -j injection when --help is present.
    {
        const r = try h.runCli(&.{ "metafs", "exec", "j-ws", "--jobs", "2", "--", mock_zig_z, "build", "--help" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const got = try h.readFile(ws_path, "args.txt");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("build --help", got);
    }
}

test "E2E 18: pooled exec records durable holder_pgid and blocks concurrent rollback/rm" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "zig", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ws_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "pg-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_path = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(ws_path);

    var child = try std.process.spawn(h.io, .{
        .argv = &.{ test_bin, "exec", "pg-ws", "--jobs", "1", "--", "sh", "-c", "echo $$ > pg.pid; sleep 1.2" },
        .cwd = .{ .path = h.repo_root },
        .environ_map = &h.env_map,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var waited = false;
    defer if (!waited) {
        _ = child.wait(h.io) catch {};
    };

    var tries: usize = 0;
    while (tries < 150 and !h.fileExists(ws_path, "pg.pid")) : (tries += 1) {
        try h.io.sleep(Io.Duration.fromMilliseconds(20), .awake);
    }
    try std.testing.expect(h.fileExists(ws_path, "pg.pid"));

    const db_plain = try store.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        const active = try store.listActiveBuildSlots(gpa, &db);
        defer {
            for (active) |*s| s.deinit(gpa);
            gpa.free(active);
        }
        try std.testing.expectEqual(@as(usize, 1), active.len);
        try std.testing.expect(active[0].holder_pgid > 0);
        try std.testing.expect(active[0].pgid_start_time_ms > 0);
        try std.testing.expectEqual(store.LeaseMode.pooled, active[0].lease_mode);
    }

    const rb_res = try std.process.run(gpa, h.io, .{
        .argv = &.{ test_bin, "rollback", "pg-ws", "--to", "base", "--json" },
        .cwd = .{ .path = h.repo_root },
        .environ_map = &h.env_map,
    });
    defer gpa.free(rb_res.stdout);
    defer gpa.free(rb_res.stderr);
    try std.testing.expectEqual(@as(u8, 3), rb_res.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, rb_res.stdout, "ACTIVE_BUILD_LEASE") != null);

    const rm_res = try std.process.run(gpa, h.io, .{
        .argv = &.{ test_bin, "rm", "pg-ws", "--force", "--json" },
        .cwd = .{ .path = h.repo_root },
        .environ_map = &h.env_map,
    });
    defer gpa.free(rm_res.stdout);
    defer gpa.free(rm_res.stderr);
    try std.testing.expectEqual(@as(u8, 3), rm_res.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, rm_res.stdout, "ACTIVE_BUILD_LEASE") != null);

    const term = try child.wait(h.io);
    waited = true;
    try std.testing.expectEqual(@as(u8, 0), term.exited);
    // After exit, rm succeeds cleanly.
    {
        const r = try h.runCli(&.{ "metafs", "rm", "pg-ws", "--force", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
}

test "E2E 19: no-.gitignore staging isolation, fork reconcile, non-inherited --copy-build-cache, clean-build protection" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    // Remove .gitignore completely so staging isolation proves negative pathspecs work without .gitignore.
    const gi = try Dir.path.join(gpa, &.{ h.repo_root, ".gitignore" });
    defer gpa.free(gi);
    Dir.cwd().deleteFile(h.io, gi) catch {};
    try h.writeFile(h.repo_root, "CMakeLists.txt", "cmake_minimum_required(VERSION 3.20)\n");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "-A" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "no gitignore cpp repo",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "cpp", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var a_path: []u8 = undefined;
    var a_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "A", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        a_path = try gpa.dupe(u8, data.get("work_path").?.string);
        a_id = try gpa.dupe(u8, data.get("node_id").?.string);
    }
    defer gpa.free(a_path);
    defer gpa.free(a_id);

    // 1. No-.gitignore ephemeral staging isolation: build/out.o NOT staged by diff or checkpoint.
    try h.writeFile(a_path, "build/out.o", "obj");
    {
        const r = try h.runCli(&.{ "metafs", "diff", "A", "--stat", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 0), j.value.object.get("data").?.object.get("files_changed").?.integer);
    }
    {
        const r = try h.runCli(&.{ "metafs", "checkpoint", "A", "-m", "noop", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("unchanged").?.bool);
    }

    // 2. A -> fork --copy-build-cache B -> ordinary fork C proves C does NOT inherit B's build dir.
    var b_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "fork", "A", "B", "--copy-build-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        b_path = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(b_path);
    try std.testing.expect(h.fileExists(b_path, "build/out.o"));

    var c_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "fork", "B", "C", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        c_path = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(c_path);
    try std.testing.expect(!h.fileExists(c_path, "build/out.o"));

    // 3. Post-create tracked build/new_src.cpp reconciled on live fork & protected on rollback --clean-build.
    const db_plain = try store.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try store.getRepoByRoot(gpa, &db, h.repo_root)).?;
    defer repo_rec.deinit(gpa);
    var a_node = (try store.getNodeById(gpa, &db, a_id)).?;
    defer a_node.deinit(gpa);

    try h.writeFile(a_path, "build/new_src.cpp", "int ok() { return 1; }\n");
    {
        // Temporarily delete A's ephemeral policy rows so `metafs checkpoint` legitimately commits
        // `build/new_src.cpp` into A's active checkpoint, then restore the stale `.ephemeral` policy
        // to exercise live-fork reconciliation against a ref-protected tree.
        {
            var del = try db.prepare("DELETE FROM node_policy_map WHERE node_id = ?;");
            defer del.deinit();
            try del.bindText(1, a_id);
            try del.execDone();
        }
        {
            const r = try h.runCli(&.{ "metafs", "checkpoint", "A", "-m", "track-build-src", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }
        try store.putPolicyEntries(&db, a_id, &.{
            .{ .rel_path = "build", .entry_kind = .dir, .policy = .ephemeral, .placement = .in_work_tree, .seed_mode = .empty, .source_rule = "adapter:cpp" },
        });
    }
    var d_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "fork", "A", "D", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        d_path = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
        errdefer gpa.free(d_path);
        try std.testing.expect(j.value.object.get("warnings").?.array.items.len >= 1);
    }
    defer gpa.free(d_path);
    try std.testing.expect(h.fileExists(d_path, "build/new_src.cpp"));

    // Even if legacy DB policy still lists build/ as ephemeral on D, rollback --clean-build protects tracked files.
    {
        var d_node = (try store.getNodeByName(gpa, &db, repo_rec.repo_id, "D", false)).?;
        defer d_node.deinit(gpa);
        try store.putPolicyEntries(&db, d_node.node_id, &.{
            .{ .rel_path = "build", .entry_kind = .dir, .policy = .ephemeral, .placement = .in_work_tree, .seed_mode = .empty, .source_rule = "adapter:cpp" },
        });
    }
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "D", "--to", "base", "--clean-build", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expect(h.fileExists(d_path, "build/new_src.cpp"));
}

test "E2E 20: anti-poisoning clean-B0 warm, pure read-only --dry-run, and warm_profile=release alignment" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();
    if (std.c.getenv("PATH")) |p| {
        try h.env_map.put("PATH", std.mem.span(p));
    }
    if (std.c.getenv("HOME")) |home_ptr| {
        try h.env_map.put("HOME", std.mem.span(home_ptr));
    }

    try h.writeFile(h.repo_root, "Cargo.toml",
        \\[package]
        \\name = "antipoison"
        \\version = "0.1.0"
        \\edition = "2021"
        \\
    );
    try h.writeFile(h.repo_root, "src/main.rs", "fn main() { println!(\"V1_CLEAN\"); }\n");
    {
        const lock_res = try std.process.run(gpa, h.io, .{
            .argv = &.{ "cargo", "generate-lockfile", "--offline" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
        });
        defer gpa.free(lock_res.stdout);
        defer gpa.free(lock_res.stderr);
        try std.testing.expectEqual(@as(u8, 0), lock_res.term.exited);
    }
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "Cargo.toml", "Cargo.lock", "src/main.rs" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "v1 clean",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "rust", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const cfg_path = try Dir.path.join(gpa, &.{ h.metafs_home, "rust-rel.json" });
    defer gpa.free(cfg_path);
    try Dir.cwd().writeFile(h.io, .{
        .sub_path = cfg_path,
        .data = "{\"version\":1,\"adapters\":{\"enabled\":[\"rust\"],\"rust\":{\"warm_target_cow\":true,\"warm_profile\":\"release\"}}}",
    });
    const cfg_z = try gpa.dupeZ(u8, cfg_path);
    defer gpa.free(cfg_z);

    var w1_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "w1", "--config", cfg_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        w1_path = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(w1_path);

    // Poison w1/work/target with V2_POISON, then rollback source to base (leaving poisoned target/).
    try h.writeFile(w1_path, "src/main.rs", "fn main() { println!(\"V2_POISON\"); }\n");
    {
        const r = try h.runCli(&.{ "metafs", "exec", "w1", "--", "cargo", "build", "--offline", "--profile", "release" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "w1", "--to", "base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // warm --dry-run must honor persisted warm_profile=release and create ZERO cache directories.
    {
        const r = try h.runCli(&.{ "metafs", "warm", "w1", "--offline", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("dry_run").?.bool);
        try std.testing.expectEqualStrings("release", data.get("profile").?.string);
    }
    try std.testing.expect(!h.fileExists(h.metafs_home, "cache/rust-warm-target"));

    // Real warm builds clean B0 release target inside isolated snapshot (ignoring poisoned target/).
    {
        const r = try h.runCli(&.{ "metafs", "warm", "w1", "--offline", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("release", j.value.object.get("data").?.object.get("profile").?.string);
    }

    // Create ws2 -> seeded=true from release warm cache -> exec cargo build --offline --profile release -> V1_CLEAN!
    var w2_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "w2", "--config", cfg_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("rust_warm_seeded").?.bool);
        w2_path = try gpa.dupe(u8, data.get("work_path").?.string);
    }
    defer gpa.free(w2_path);
    {
        const r = try h.runCli(&.{ "metafs", "exec", "w2", "--", "cargo", "build", "--offline", "--profile", "release" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const bin_path = try Dir.path.join(gpa, &.{ w2_path, "target/release/antipoison" });
    defer gpa.free(bin_path);
    {
        const run_res = try std.process.run(gpa, h.io, .{ .argv = &.{bin_path} });
        defer gpa.free(run_res.stdout);
        defer gpa.free(run_res.stderr);
        try std.testing.expectEqual(@as(u8, 0), run_res.term.exited);
        try std.testing.expectEqualStrings("V1_CLEAN\n", run_res.stdout);
    }
}

test "E2E 21: crash-injection recovery (mid-GC, creating, pruning, needs_doctor checkpoint adoption)" {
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
    var ready_id: []u8 = undefined;
    var ready_base_sha: []u8 = undefined;
    var ready_base_ckpt_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "live-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        ready_id = try gpa.dupe(u8, data.get("node_id").?.string);
        ready_base_sha = try gpa.dupe(u8, data.get("base_commit_sha").?.string);
    }
    defer gpa.free(ready_id);
    defer gpa.free(ready_base_sha);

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
    var base_ckpt = (try store.getCheckpointBySeq(gpa, &db, ready_id, 0)).?;
    defer base_ckpt.deinit(gpa);
    ready_base_ckpt_id = try gpa.dupe(u8, base_ckpt.checkpoint_id);
    defer gpa.free(ready_base_ckpt_id);

    // 1. Mid-creating crash with dead op, orphan base ref, and orphan `.work.tmp.crash`.
    const c_id = "n_crash_create001";
    const c_base_ref = try git.formatHiddenBaseRef(gpa, c_id);
    defer gpa.free(c_base_ref);
    {
        var ur = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "update-ref", c_base_ref, ready_base_sha, &git.zero_sha }, false, &h.env_map);
        defer ur.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ur.exit_code);
    }
    const c_work = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, c_id, "work" });
    defer gpa.free(c_work);
    try store.insertNode(&db, .{
        .node_id = c_id, .repo_id = repo_rec.repo_id, .name = "crash-c", .node_kind = .workspace,
        .parent_node_id = host_node.node_id, .depth = 1, .state = .creating,
        .backend_used = .apfs_clonefile, .work_path = c_work, .created_at_ms = 1, .updated_at_ms = 1,
    });
    const c_pl = try std.fmt.allocPrint(gpa, "{{\"seq\":0,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\",\"proposed_sha\":\"{s}\"}}", .{ c_base_ref, git.zero_sha, ready_base_sha });
    defer gpa.free(c_pl);
    try store.beginOp(&db, "op_crash_create01", repo_rec.repo_id, c_id, .create, "base_frozen", c_pl, 999_999_999, 1);
    const tmp_stage = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".work.tmp.crash" });
    defer gpa.free(tmp_stage);
    try Dir.cwd().createDirPath(h.io, tmp_stage);

    // 2. Mid-pruning crash node.
    const p_id = "n_crash_prune0001";
    const p_work = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, p_id, "work" });
    defer gpa.free(p_work);
    try store.insertNode(&db, .{
        .node_id = p_id, .repo_id = repo_rec.repo_id, .name = "crash-p", .node_kind = .workspace,
        .parent_node_id = host_node.node_id, .depth = 1, .state = .pruning,
        .backend_used = .apfs_clonefile, .work_path = p_work, .created_at_ms = 1, .updated_at_ms = 1,
    });
    try store.beginOp(&db, "op_crash_prune001", repo_rec.repo_id, p_id, .rm, "pruning", "{}", 999_999_999, 1);

    // 3. Mid-GC crash: (a) ref still present, (b) ref already deleted.
    const gc_node_id = "n_crash_gc0000001";
    const gc_work = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, gc_node_id, "work" });
    defer gpa.free(gc_work);
    try store.insertNode(&db, .{
        .node_id = gc_node_id, .repo_id = repo_rec.repo_id, .name = "crash-gc", .node_kind = .workspace,
        .parent_node_id = host_node.node_id, .depth = 1, .state = .pruned, .pruned_at_ms = 2,
        .backend_used = .apfs_clonefile, .work_path = gc_work, .created_at_ms = 1, .updated_at_ms = 2,
    });
    const gc_ref_present = try git.formatHiddenCheckpointRef(gpa, gc_node_id, 1);
    defer gpa.free(gc_ref_present);
    const gc_ref_gone = try git.formatHiddenCheckpointRef(gpa, gc_node_id, 2);
    defer gpa.free(gc_ref_gone);
    {
        var ur = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "update-ref", gc_ref_present, ready_base_sha, &git.zero_sha }, false, &h.env_map);
        defer ur.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ur.exit_code);
    }
    try store.insertCheckpoint(&db, .{
        .checkpoint_id = "ckpt_gc_present01", .node_id = gc_node_id, .seq = 1, .kind = .checkpoint,
        .git_commit_sha = ready_base_sha, .git_ref = gc_ref_present, .message = "gc1", .created_at_ms = 1,
    });
    try store.insertCheckpoint(&db, .{
        .checkpoint_id = "ckpt_gc_gone00001", .node_id = gc_node_id, .seq = 2, .kind = .checkpoint,
        .git_commit_sha = ready_base_sha, .git_ref = gc_ref_gone, .message = "gc2", .created_at_ms = 1,
    });
    const gc_pl1 = try std.fmt.allocPrint(gpa, "{{\"checkpoint_id\":\"ckpt_gc_present01\",\"git_ref\":\"{s}\",\"old_sha\":\"{s}\"}}", .{ gc_ref_present, ready_base_sha });
    defer gpa.free(gc_pl1);
    try store.beginOp(&db, "op_crash_gc000001", repo_rec.repo_id, gc_node_id, .gc, "delete_ref_pending", gc_pl1, 999_999_999, 1);

    // 4. Post-publish `.needs_doctor` checkpoint op on ready node (ref written in Git, missing DB row -> adopt!).
    const adopt_ref = try git.formatHiddenCheckpointRef(gpa, ready_id, 1);
    defer gpa.free(adopt_ref);
    {
        var ur = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "update-ref", adopt_ref, ready_base_sha, &git.zero_sha }, false, &h.env_map);
        defer ur.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ur.exit_code);
    }
    const adopt_pl = try std.fmt.allocPrint(gpa, "{{\"seq\":1,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\",\"proposed_sha\":\"{s}\",\"parent_checkpoint_id\":\"{s}\",\"message\":\"adopted-ckpt\"}}", .{ adopt_ref, git.zero_sha, ready_base_sha, ready_base_ckpt_id });
    defer gpa.free(adopt_pl);
    try store.beginOp(&db, "op_crash_adopt001", repo_rec.repo_id, ready_id, .checkpoint, "ref_written", adopt_pl, 999_999_999, 1);
    try store.markOpStatus(&db, "op_crash_adopt001", .needs_doctor, "simulated crash after ref publish", 2);

    // Run doctor --repair once -> reconciles everything and adopts checkpoint.
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), data.get("checkpoints_adopted").?.integer);
        try std.testing.expectEqual(@as(i64, 2), data.get("stuck_nodes_marked_corrupted").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("orphan_temp_dirs_removed").?.integer);
    }
    try std.testing.expect(!h.fileExists(repo_rec.ws_root_path, ".work.tmp.crash"));

    // Verify GC handles second already-deleted ref row cleanly too.
    const gc_pl2 = try std.fmt.allocPrint(gpa, "{{\"checkpoint_id\":\"ckpt_gc_gone00001\",\"git_ref\":\"{s}\",\"old_sha\":\"{s}\"}}", .{ gc_ref_gone, ready_base_sha });
    defer gpa.free(gc_pl2);
    try store.beginOp(&db, "op_crash_gc000002", repo_rec.repo_id, gc_node_id, .gc, "delete_ref_pending", gc_pl2, 999_999_999, 3);
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("healthy").?.bool);
    }

    // Remove corrupted nodes + live node, then single gc --purge-tombstones leaves 0 refs/metafs/*.
    for ([_][:0]const u8{ "crash-c", "crash-p", "live-ws" }) |nm| {
        const r = try h.runCli(&.{ "metafs", "rm", nm, "--force", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "gc", "--purge-tombstones", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var refs = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "for-each-ref", "refs/metafs" }, true);
        defer refs.deinit(gpa);
        try std.testing.expectEqualStrings("", std.mem.trim(u8, refs.stdout, " \t\r\n"));
    }
}

fn assertV1OkEnvelope(val: std.json.Value, expected_cmd: []const u8) !std.json.ObjectMap {
    const obj = val.object;
    try std.testing.expect(obj.get("ok").?.bool);
    try std.testing.expectEqual(@as(i64, 1), obj.get("schema_version").?.integer);
    try std.testing.expectEqualStrings(expected_cmd, obj.get("command").?.string);
    try std.testing.expect(obj.get("warnings").? == .array);
    return obj.get("data").?.object;
}

test "E2E 22: frozen v1 JSON envelopes, pool init validation/Linux guard, and rollback future-mtime clamp" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // 1. Version envelope.
    {
        const r = try h.runCli(&.{ "metafs", "--version", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV1OkEnvelope(j.value, "version");
        try std.testing.expect(data.get("sqlite_version") != null);
    }

    // 2. pool init validation errors & macOS POOL_LINUX_ONLY guard.
    for ([_][]const [:0]const u8{
        &.{ "metafs", "pool", "init", "--size", "512K", "--json" },
        &.{ "metafs", "pool", "init", "--size", "512", "--json" },
        &.{ "metafs", "pool", "init", "--size", "0G", "--json" },
        &.{ "metafs", "pool", "init", "--size", "255M", "--fs", "btrfs", "--json" },
        &.{ "metafs", "pool", "init", "--fs", "xfs", "--size", "299M", "--json" },
    }) |argv| {
        const r = try h.runCli(argv);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("ok").?.bool);
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("schema_version").?.integer);
        try std.testing.expectEqualStrings("INVALID_ARGUMENT", j.value.object.get("error").?.object.get("code").?.string);
    }

    if (@import("builtin").os.tag != .linux) {
        const r = try h.runCli(&.{ "metafs", "pool", "init", "--size", "512M", "--fs", "btrfs", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("ok").?.bool);
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("schema_version").?.integer);
        try std.testing.expectEqualStrings("pool", j.value.object.get("command").?.string);
        try std.testing.expectEqualStrings("POOL_LINUX_ONLY", j.value.object.get("error").?.object.get("code").?.string);
    }

    // 3. Frozen v1 JSON envelopes across all core commands + fast subdir discovery.
    const sub_dir = try Dir.path.join(gpa, &.{ h.repo_root, "nested_cwd" });
    defer gpa.free(sub_dir);
    try Dir.cwd().createDirPath(h.io, sub_dir);

    var ws_work_path: []u8 = &.{};
    defer if (ws_work_path.len > 0) gpa.free(ws_work_path);
    var create_backend: []u8 = &.{};
    defer if (create_backend.len > 0) gpa.free(create_backend);

    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "cpp", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV1OkEnvelope(j.value, "init");
    }
    {
        const r = try h.runCliInDir(sub_dir, &.{ "metafs", "create", "skew-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV1OkEnvelope(j.value, "create");
        ws_work_path = try gpa.dupe(u8, data.get("work_path").?.string);
        create_backend = try gpa.dupe(u8, data.get("backend_used").?.string);
    }
    {
        const r = try h.runCliInDir(sub_dir, &.{ "metafs", "list", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV1OkEnvelope(j.value, "list");
        const nodes = data.get("nodes").?.array.items;
        var matched_backend = false;
        for (nodes) |n| {
            if (std.mem.eql(u8, n.object.get("name").?.string, "skew-ws")) {
                try std.testing.expectEqualStrings(create_backend, n.object.get("backend_used").?.string);
                matched_backend = true;
            }
        }
        try std.testing.expect(matched_backend);
    }
    {
        const r = try h.runCli(&.{ "metafs", "tree", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV1OkEnvelope(j.value, "tree");
    }
    {
        const r = try h.runCli(&.{ "metafs", "status", "skew-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV1OkEnvelope(j.value, "status");
        try std.testing.expectEqualStrings(create_backend, data.get("backend_used").?.string);
    }

    try h.writeFile(ws_work_path, "src.txt", "v1\n");
    {
        const r = try h.runCli(&.{ "metafs", "diff", "skew-ws", "--stat", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV1OkEnvelope(j.value, "diff");
    }
    {
        const r = try h.runCli(&.{ "metafs", "checkpoint", "skew-ws", "-m", "v1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV1OkEnvelope(j.value, "checkpoint");
    }
    {
        const r = try h.runCli(&.{ "metafs", "env", "skew-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV1OkEnvelope(j.value, "env");
    }
    {
        const r = try h.runCli(&.{ "metafs", "exec", "skew-ws", "--dry-run", "--json", "--", "echo", "hi" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV1OkEnvelope(j.value, "exec");
    }
    {
        const r = try h.runCli(&.{ "metafs", "commit", "skew-ws", "--branch", "metafs/e2e22", "-m", "exp", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV1OkEnvelope(j.value, "commit");
    }
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV1OkEnvelope(j.value, "doctor");
    }

    // 4. +120s future-dated ephemeral artifact mtime clamp on real rollback.
    try h.writeFile(ws_work_path, "build/out.ninja", "phony\n");
    const artifact_abs = try Dir.path.join(gpa, &.{ ws_work_path, "build/out.ninja" });
    defer gpa.free(artifact_abs);
    const future_ns: i128 = @as(i128, @intCast(Io.Clock.real.now(h.io).toNanoseconds())) + 120_000_000_000;
    try Dir.cwd().setTimestamps(h.io, artifact_abs, .{
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(future_ns)) },
    });
    try h.writeFile(ws_work_path, "src.txt", "v2\n");

    // Dry-run rollback must NOT clamp artifact mtime.
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "skew-ws", "--to", "base", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV1OkEnvelope(j.value, "rollback");
        const st = try Dir.cwd().statFile(h.io, artifact_abs, .{ .follow_symlinks = false });
        try std.testing.expect(st.mtime.toNanoseconds() > @as(i96, @intCast(future_ns - 5_000_000_000)));
    }

    // Real rollback clamps future artifact to ~now-2s and sets bumped_mtime_ns <= after_ns and > artifact mtime.
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "skew-ws", "--to", "base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const after_ns: i128 = @intCast(Io.Clock.real.now(h.io).toNanoseconds());

        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV1OkEnvelope(j.value, "rollback");
        const bumped_ns: i128 = @intCast(data.get("bumped_mtime_ns").?.integer);

        var saw_clamp_warn = false;
        for (j.value.object.get("warnings").?.array.items) |w| {
            if (std.mem.indexOf(u8, w.string, "clamped 1 future-dated ephemeral artifact(s)") != null) {
                saw_clamp_warn = true;
                break;
            }
        }
        try std.testing.expect(saw_clamp_warn);

        const art_st = try Dir.cwd().statFile(h.io, artifact_abs, .{ .follow_symlinks = false });
        const art_ns: i128 = @intCast(art_st.mtime.toNanoseconds());
        const src_abs = try Dir.path.join(gpa, &.{ ws_work_path, "src.txt" });
        defer gpa.free(src_abs);
        const src_st = try Dir.cwd().statFile(h.io, src_abs, .{ .follow_symlinks = false });
        const src_ns: i128 = @intCast(src_st.mtime.toNanoseconds());

        try std.testing.expect(art_ns <= after_ns);
        try std.testing.expect(bumped_ns <= after_ns);
        try std.testing.expect(bumped_ns > art_ns);
        try std.testing.expect(src_ns <= after_ns);
        try std.testing.expect(src_ns > art_ns);
        const src_txt = try Dir.cwd().readFileAlloc(h.io, src_abs, gpa, .limited(1024));
        defer gpa.free(src_txt);
        try std.testing.expectEqualStrings("v0\n", src_txt);
    }

    // 5. gc & rm envelopes.
    {
        const r = try h.runCli(&.{ "metafs", "rm", "skew-ws", "--force", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV1OkEnvelope(j.value, "rm");
    }
    {
        const r = try h.runCli(&.{ "metafs", "gc", "--purge-tombstones", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV1OkEnvelope(j.value, "gc");
    }
}

fn countFilesInDir(allocator: std.mem.Allocator, io: Io, dir_abs: []const u8) !usize {
    var dir = Dir.cwd().openDir(io, dir_abs, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    var count: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file) count += 1;
    }
    return count;
}

test "E2E 23: symlink escape defense on rollback/fork --copy-build-cache and cmake-build-* wildcard clamp" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // Outside directory sibling to repo_root (never inside workspace).
    const base_parent = Dir.path.dirname(h.repo_root).?;
    const outside_dir = try Dir.path.join(gpa, &.{ base_parent, "outside_dir" });
    defer gpa.free(outside_dir);
    try h.writeFile(outside_dir, "future.o", "ext1\n");
    try h.writeFile(outside_dir, "cache/future2.o", "ext2\n");
    const ext_future1 = try Dir.path.join(gpa, &.{ outside_dir, "future.o" });
    defer gpa.free(ext_future1);
    const ext_future2 = try Dir.path.join(gpa, &.{ outside_dir, "cache/future2.o" });
    defer gpa.free(ext_future2);

    const future_ns: i128 = @as(i128, @intCast(Io.Clock.real.now(h.io).toNanoseconds())) + 3_600_000_000_000;
    for ([_][]const u8{ ext_future1, ext_future2 }) |p| {
        try Dir.cwd().setTimestamps(h.io, p, .{
            .access_timestamp = .unchanged,
            .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(future_ns)) },
        });
    }

    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "cpp", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const sym_cfg = try Dir.path.join(gpa, &.{ h.metafs_home, "sym.json" });
    defer gpa.free(sym_cfg);
    try Dir.cwd().writeFile(h.io, .{
        .sub_path = sym_cfg,
        .data = "{\"version\":1,\"adapters\":{\"enabled\":[\"cpp\"]},\"paths\":{\"ephemeral_exclude\":[\"out/cache/\"]}}",
    });
    const sym_cfg_z = try gpa.dupeZ(u8, sym_cfg);
    defer gpa.free(sym_cfg_z);

    var sym_work: []u8 = &.{};
    defer if (sym_work.len > 0) gpa.free(sym_work);
    {
        const r = try h.runCli(&.{ "metafs", "create", "sym-ws", "--config", sym_cfg_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        sym_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }

    // 1. Symlink out -> outside_dir must NOT be scanned or clamped on rollback.
    const link_abs = try Dir.path.join(gpa, &.{ sym_work, "out" });
    defer gpa.free(link_abs);
    try Dir.cwd().symLink(h.io, outside_dir, link_abs, .{ .is_directory = true });
    try h.writeFile(sym_work, "src.txt", "v1\n");

    {
        const r = try h.runCli(&.{ "metafs", "rollback", "sym-ws", "--to", "base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const after_ns: i128 = @intCast(Io.Clock.real.now(h.io).toNanoseconds());
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const bumped_ns: i128 = @intCast(j.value.object.get("data").?.object.get("bumped_mtime_ns").?.integer);
        try std.testing.expect(bumped_ns <= after_ns);
    }
    for ([_][]const u8{ ext_future1, ext_future2 }) |p| {
        const st = try Dir.cwd().statFile(h.io, p, .{ .follow_symlinks = false });
        try std.testing.expect(@as(i128, @intCast(st.mtime.toNanoseconds())) > future_ns - 5_000_000_000);
    }

    // 2. fork --copy-build-cache must NOT escape symlinked out/cache/.
    var child_work: []u8 = &.{};
    defer if (child_work.len > 0) gpa.free(child_work);
    {
        const r = try h.runCli(&.{ "metafs", "fork", "sym-ws", "sym-child", "--copy-build-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const copied = j.value.object.get("data").?.object.get("copied_build_dirs").?.array.items;
        for (copied) |item| {
            try std.testing.expect(!std.mem.eql(u8, item.string, "out/cache"));
            try std.testing.expect(!std.mem.eql(u8, item.string, "out/cache/"));
        }
        child_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
        const child_out = try Dir.path.join(gpa, &.{ child_work, "out" });
        defer gpa.free(child_out);
        if (Dir.cwd().statFile(h.io, child_out, .{ .follow_symlinks = false })) |cst| {
            try std.testing.expect(cst.kind == .sym_link);
        } else |_| {}
    }

    // 3. Nested subdir symlink build/nested/escape -> outside_dir must NOT be clamped on rollback.
    try h.writeFile(sym_work, "build/nested/placeholder.o", "ok\n");
    const nested_link = try Dir.path.join(gpa, &.{ sym_work, "build/nested/escape" });
    defer gpa.free(nested_link);
    try Dir.cwd().symLink(h.io, outside_dir, nested_link, .{ .is_directory = true });

    // 4. Top-level wildcard cmake-build-* artifact MUST be clamped on rollback.
    try h.writeFile(sym_work, "cmake-build-debug/future.o", "cmake-obj\n");
    const cmake_art = try Dir.path.join(gpa, &.{ sym_work, "cmake-build-debug/future.o" });
    defer gpa.free(cmake_art);
    try Dir.cwd().setTimestamps(h.io, cmake_art, .{
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(future_ns)) },
    });
    try h.writeFile(sym_work, "src.txt", "v2\n");
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "sym-ws", "--to", "base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const after_ns: i128 = @intCast(Io.Clock.real.now(h.io).toNanoseconds());
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const bumped_ns: i128 = @intCast(j.value.object.get("data").?.object.get("bumped_mtime_ns").?.integer);
        const st = try Dir.cwd().statFile(h.io, cmake_art, .{ .follow_symlinks = false });
        const art_ns: i128 = @intCast(st.mtime.toNanoseconds());
        try std.testing.expect(art_ns <= after_ns);
        try std.testing.expect(bumped_ns <= after_ns);
        try std.testing.expect(bumped_ns > art_ns);
        var saw_clamp = false;
        for (j.value.object.get("warnings").?.array.items) |w| {
            if (std.mem.indexOf(u8, w.string, "clamped 1 future-dated ephemeral artifact(s)") != null) saw_clamp = true;
        }
        try std.testing.expect(saw_clamp);
    }
    for ([_][]const u8{ ext_future1, ext_future2 }) |p| {
        const st = try Dir.cwd().statFile(h.io, p, .{ .follow_symlinks = false });
        try std.testing.expect(@as(i128, @intCast(st.mtime.toNanoseconds())) > future_ns - 5_000_000_000);
    }
}

test "E2E 24: read-only warm --dry-run, clean external warm build provenance, and gc --purge-warm-cache" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();
    if (std.c.getenv("PATH")) |p| {
        try h.env_map.put("PATH", std.mem.span(p));
    }
    if (std.c.getenv("HOME")) |home_ptr| {
        try h.env_map.put("HOME", std.mem.span(home_ptr));
    }

    try h.writeFile(h.repo_root, "Cargo.toml",
        \\[package]
        \\name = "warmhardening"
        \\version = "0.1.0"
        \\edition = "2021"
        \\
    );
    try h.writeFile(h.repo_root, "src/main.rs", "fn main() { println!(\"OK\"); }\n");
    {
        const lock_res = try std.process.run(gpa, h.io, .{
            .argv = &.{ "cargo", "generate-lockfile", "--offline" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
        });
        defer gpa.free(lock_res.stdout);
        defer gpa.free(lock_res.stderr);
        try std.testing.expectEqual(@as(u8, 0), lock_res.term.exited);
    }
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "Cargo.toml", "Cargo.lock", "src/main.rs" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "rust hardening crate",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    {
        const r = try h.runCli(&.{ "metafs", "init", "--adapters", "rust", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const warm_cfg = try Dir.path.join(gpa, &.{ h.metafs_home, "warm-h.json" });
    defer gpa.free(warm_cfg);
    try Dir.cwd().writeFile(h.io, .{
        .sub_path = warm_cfg,
        .data = "{\"version\":1,\"adapters\":{\"enabled\":[\"rust\"],\"rust\":{\"warm_target_cow\":true}}}",
    });
    const warm_cfg_z = try gpa.dupeZ(u8, warm_cfg);
    defer gpa.free(warm_cfg_z);

    var w_work: []u8 = &.{};
    defer if (w_work.len > 0) gpa.free(w_work);
    {
        const r = try h.runCli(&.{ "metafs", "create", "w-warm", "--config", warm_cfg_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        w_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }

    const obj_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git", "objects" });
    defer gpa.free(obj_dir);

    // 1. Dirty workspace warm --dry-run writes 0 Git objects.
    try h.writeFile(w_work, "src/main.rs", "fn main() { println!(\"DIRTY\"); }\n");
    const objs_before_dirty = try countFilesInDir(gpa, h.io, obj_dir);
    {
        const r = try h.runCli(&.{ "metafs", "warm", "w-warm", "--offline", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("WARM_DIRTY_WORKSPACE", j.value.object.get("error").?.object.get("code").?.string);
    }
    const objs_after_dirty = try countFilesInDir(gpa, h.io, obj_dir);
    try std.testing.expectEqual(objs_before_dirty, objs_after_dirty);

    // 2. Clean workspace warm --dry-run writes 0 Git objects.
    try h.writeFile(w_work, "src/main.rs", "fn main() { println!(\"OK\"); }\n");
    const objs_before_clean = try countFilesInDir(gpa, h.io, obj_dir);
    {
        const r = try h.runCli(&.{ "metafs", "warm", "w-warm", "--offline", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const objs_after_clean = try countFilesInDir(gpa, h.io, obj_dir);
    try std.testing.expectEqual(objs_before_clean, objs_after_clean);

    // 3. Poisoned target/ artifact inside workspace must NOT leak into warm cache.
    try h.writeFile(w_work, "target/POISONED.txt", "stale\n");
    var cache_dir: []u8 = &.{};
    defer if (cache_dir.len > 0) gpa.free(cache_dir);
    {
        const r = try h.runCli(&.{ "metafs", "warm", "w-warm", "--offline", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV1OkEnvelope(j.value, "warm");
        try std.testing.expectEqualStrings("metafs_warm_clean_b0_build", data.get("provenance").?.string);
        cache_dir = try gpa.dupe(u8, data.get("cache_dir").?.string);
    }
    try std.testing.expect(!h.fileExists(cache_dir, "target/POISONED.txt"));
    const manifest_raw = try h.readFile(cache_dir, "manifest.json");
    defer gpa.free(manifest_raw);
    var mj = try parseJsonTree(gpa, manifest_raw);
    defer mj.deinit();
    try std.testing.expectEqualStrings("metafs_warm_clean_b0_build", mj.value.object.get("provenance").?.string);

    // 4. gc --purge-warm-cache preserves .tmp-* while wrapper PID is alive even after child PGID dies.
    const tmp_sentinel_rel = "cache/rust-warm-target/.tmp-active-test/sentinel.txt";
    try h.writeFile(h.metafs_home, tmp_sentinel_rel, "live-warm\n");
    const store_mod = @import("store");
    const db_plain = try store_mod.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    const locks_dir = try store_mod.locksDir(gpa, h.metafs_home);
    defer gpa.free(locks_dir);
    var db = try store_mod.Db.openFile(db_z);
    defer db.close();
    const w_node_id = blk: {
        const r = try h.runCli(&.{ "metafs", "status", "w-warm", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        break :blk try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
    };
    defer gpa.free(w_node_id);
    const active_slot = try store_mod.acquireBuildSlot(gpa, h.io, &db, locks_dir, .{
        .node_id = w_node_id,
        .adapter = "rust",
        .requested_jobs = 1,
        .mem_per_job_mb = 256,
        .max_jobs_per_ws = 4,
        .timeout_ms = 5000,
        .command = "cargo build",
        .lease_mode = .unpooled,
        .validate_node_ready = false,
    });
    // Bind a dead/reaped child PGID to simulate post-Cargo warm publication window.
    var dead_child = try std.process.spawn(h.io, .{
        .argv = &.{ "sleep", "0.1" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const dead_pgid: i64 = @intCast(dead_child.id orelse return error.TestUnexpectedResult);
    const dead_start_ms = store_mod.getProcessStartTimeMs(dead_pgid) orelse 0;
    _ = try dead_child.wait(h.io);
    try store_mod.bindBuildSlotToChildPgid(h.io, &db, locks_dir, active_slot.slot_id, dead_pgid, dead_start_ms);

    {
        const r = try h.runCli(&.{ "metafs", "gc", "--purge-warm-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV1OkEnvelope(j.value, "gc");
        try std.testing.expect(data.get("purge_warm_cache").?.bool);
        try std.testing.expect(data.get("warm_caches_purged").?.integer >= 1);
    }
    const still_active = try store_mod.listActiveBuildSlots(gpa, &db);
    defer store_mod.freeRecords(store_mod.BuildSlotLeaseRecord, gpa, still_active);
    var saw_slot = false;
    for (still_active) |rec| {
        if (rec.slot_id == active_slot.slot_id) saw_slot = true;
    }
    try std.testing.expect(saw_slot);
    try std.testing.expect(!h.fileExists(cache_dir, "manifest.json"));
    try std.testing.expect(h.fileExists(h.metafs_home, tmp_sentinel_rel));

    try store_mod.releaseBuildSlot(h.io, &db, locks_dir, active_slot.slot_id);
    {
        const r = try h.runCli(&.{ "metafs", "gc", "--purge-warm-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV1OkEnvelope(j.value, "gc");
        try std.testing.expectEqual(@as(i64, 1), data.get("warm_caches_purged").?.integer);
    }
    try std.testing.expect(!h.fileExists(h.metafs_home, tmp_sentinel_rel));

    // 5. Concurrent gc --purge-warm-cache loop while warm builds and promotes manifest.json.
    var stop_gc = std.atomic.Value(bool).init(false);
    var gc_runs = std.atomic.Value(usize).init(0);
    var gc_purged = std.atomic.Value(usize).init(0);
    const GcWorker = struct {
        fn run(
            io: Io,
            env_map: *const std.process.Environ.Map,
            repo_root: []const u8,
            stop: *std.atomic.Value(bool),
            runs: *std.atomic.Value(usize),
            purged: *std.atomic.Value(usize),
        ) void {
            const alloc = std.heap.page_allocator;
            while (!stop.load(.acquire)) {
                var out_w: Io.Writer.Allocating = .init(alloc);
                defer out_w.deinit();
                var err_w: Io.Writer.Allocating = .init(alloc);
                defer err_w.deinit();
                const rc = cli.runWithEnv(alloc, io, env_map, repo_root, &.{ "metafs", "gc", "--purge-warm-cache", "--json" }, &out_w.writer, &err_w.writer);
                _ = runs.fetchAdd(1, .monotonic);
                if (rc == .ok) {
                    const raw = std.mem.trimEnd(u8, out_w.written(), "\n");
                    if (std.json.parseFromSlice(std.json.Value, alloc, raw, .{})) |pj_val| {
                        var pj = pj_val;
                        defer pj.deinit();
                        if (pj.value.object.get("data")) |dv| {
                            if (dv.object.get("warm_caches_purged")) |pv| {
                                if (pv.integer > 0) _ = purged.fetchAdd(@intCast(pv.integer), .release);
                            }
                        }
                    } else |_| {}
                }
                io.sleep(Io.Duration.fromMilliseconds(10), .awake) catch {};
            }
        }
    };
    const gc_thread = try std.Thread.spawn(.{}, GcWorker.run, .{ h.io, &h.env_map, h.repo_root, &stop_gc, &gc_runs, &gc_purged });
    var gc_joined = false;
    defer if (!gc_joined) {
        stop_gc.store(true, .release);
        gc_thread.join();
    };
    var race_cache_dir: []u8 = &.{};
    defer if (race_cache_dir.len > 0) gpa.free(race_cache_dir);
    {
        const r = try h.runCli(&.{ "metafs", "warm", "w-warm", "--offline", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        stop_gc.store(true, .release);
        gc_thread.join();
        gc_joined = true;
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV1OkEnvelope(j.value, "warm");
        try std.testing.expectEqualStrings("metafs_warm_clean_b0_build", data.get("provenance").?.string);
        race_cache_dir = try gpa.dupe(u8, data.get("cache_dir").?.string);
    }
    try std.testing.expect(gc_runs.load(.acquire) >= 1);
    if (h.readFile(race_cache_dir, "manifest.json")) |race_manifest| {
        defer gpa.free(race_manifest);
        var rmj = try parseJsonTree(gpa, race_manifest);
        defer rmj.deinit();
        try std.testing.expectEqualStrings("metafs_warm_clean_b0_build", rmj.value.object.get("provenance").?.string);
    } else |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        // Published cache entries may legitimately be purged by gc_thread once rename completes.
        try std.testing.expect(gc_purged.load(.acquire) >= 1);
    }
}

test "E2E 25: --version --json git_commit and non-Linux pool init guard" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "--version", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV1OkEnvelope(j.value, "version");
        const commit = data.get("git_commit").?.string;
        try std.testing.expect(commit.len > 0);
        if (!std.mem.eql(u8, commit, "unknown")) {
            try std.testing.expectEqual(@as(usize, 12), commit.len);
            for (commit) |ch| {
                const is_hex = (ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f');
                try std.testing.expect(is_hex);
            }
        }
    }

    if (@import("builtin").os.tag != .linux) {
        const r = try h.runCli(&.{ "metafs", "pool", "init", "--size", "512M", "--fs", "btrfs", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("ok").?.bool);
        try std.testing.expectEqualStrings("pool", j.value.object.get("command").?.string);
        try std.testing.expectEqualStrings("POOL_LINUX_ONLY", j.value.object.get("error").?.object.get("code").?.string);
    }
}

fn expectCliErrorCode(
    gpa: std.mem.Allocator,
    h: *Harness,
    cwd: []const u8,
    argv: []const [:0]const u8,
    expected_exit: core.ExitCode,
    expected_err_code: []const u8,
) !void {
    const r = try h.runCliInDir(cwd, argv);
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try std.testing.expectEqual(expected_exit, r.code);
    var j = try parseJsonTree(gpa, r.stdout);
    defer j.deinit();
    try std.testing.expect(!j.value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings(expected_err_code, j.value.object.get("error").?.object.get("code").?.string);
}

test "E2E 26: exhaustive CLI command x 5 NodeStates + host_root rejection matrix" {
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
    var ready_id: []u8 = undefined;
    var pruned_id: []u8 = undefined;
    const pruned_name: [:0]const u8 = "ws-pruned";
    {
        const r = try h.runCli(&.{ "metafs", "create", "ws-ready", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ready_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
    }
    defer gpa.free(ready_id);
    {
        const r = try h.runCli(&.{ "metafs", "create", "ws-pruned", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        pruned_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
    }
    defer gpa.free(pruned_id);
    // Keep base checkpoint alive on pruned node by pinning a live fork? No: rm already deletes unpinned refs;
    // re-create a valid base checkpoint ref + row after rm to verify `fork --at base` succeeds on pruned parent.
    var head_sha_buf: [40]u8 = undefined;
    {
        var head_res = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
        defer head_res.deinit(gpa);
        head_sha_buf = git.parseShaHex(head_res.stdout).?;
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "ws-pruned", "--force", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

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

    // Restore a real base checkpoint + Git ref on ws-pruned for historical fork test.
    const pruned_base_ref = try git.formatHiddenBaseRef(gpa, pruned_id);
    defer gpa.free(pruned_base_ref);
    {
        var ur = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "update-ref", "--no-deref", pruned_base_ref, &head_sha_buf, &git.zero_sha }, false, &h.env_map);
        defer ur.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ur.exit_code);
    }
    try store.insertCheckpoint(&db, .{
        .checkpoint_id = "ckpt_pruned_base1",
        .node_id = pruned_id,
        .seq = 0,
        .kind = .base,
        .git_commit_sha = &head_sha_buf,
        .git_ref = pruned_base_ref,
        .message = "base",
        .created_at_ms = 1,
    });

    // Seed creating, pruning, and corrupted nodes.
    const SeedSpec = struct { id: []const u8, name: []const u8, state: core.NodeState };
    for ([_]SeedSpec{
        .{ .id = "n_mat_creating001", .name = "ws-creating", .state = .creating },
        .{ .id = "n_mat_pruning0001", .name = "ws-pruning", .state = .pruning },
        .{ .id = "n_mat_corrupted01", .name = "ws-corrupted", .state = .corrupted },
    }) |s| {
        const wp = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, s.id, "work" });
        defer gpa.free(wp);
        try store.insertNode(&db, .{
            .node_id = s.id,
            .repo_id = repo_rec.repo_id,
            .name = s.name,
            .node_kind = .workspace,
            .parent_node_id = host_node.node_id,
            .depth = 1,
            .state = s.state,
            .backend_used = .apfs_clonefile,
            .work_path = wp,
            .created_at_ms = 1,
            .updated_at_ms = 1,
        });
    }

    const non_ready = [_][:0]const u8{ "host_root", "ws-creating", "ws-pruning", "ws-pruned", "ws-corrupted" };
    for (non_ready) |ws| {
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "checkpoint", ws, "-m", "x", "--json" }, .state_conflict, "INVALID_STATE");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rollback", ws, "--to", "base", "--json" }, .state_conflict, "INVALID_STATE");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "commit", ws, "--branch", "metafs/x", "-m", "x", "--json" }, .state_conflict, "INVALID_STATE");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "exec", ws, "--json", "--", "true" }, .state_conflict, "INVALID_STATE");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "warm", ws, "--dry-run", "--json" }, .state_conflict, "INVALID_STATE");

        const expected_fork_err = if (std.mem.eql(u8, ws, "host_root")) "INVALID_PARENT" else "INVALID_STATE";
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "fork", ws, "child-x", "--json" }, .state_conflict, expected_fork_err);
        if (!std.mem.eql(u8, ws, "ws-pruned")) {
            try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "fork", ws, "child-x", "--at", "base", "--json" }, .state_conflict, expected_fork_err);
        }
    }

    // rm rejections without --force and with --force.
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "host_root", "--json" }, .state_conflict, "CANNOT_REMOVE_HOST_ROOT");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "host_root", "--force", "--json" }, .state_conflict, "CANNOT_REMOVE_HOST_ROOT");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "ws-pruned", "--json" }, .state_conflict, "ALREADY_PRUNED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "ws-pruned", "--force", "--json" }, .state_conflict, "ALREADY_PRUNED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "ws-creating", "--json" }, .state_conflict, "INVALID_STATE");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "ws-pruning", "--json" }, .state_conflict, "INVALID_STATE");

    // Allowed historical fork on pruned node.
    {
        const r = try h.runCli(&.{ "metafs", "fork", pruned_name, "child-from-pruned", "--at", "base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Allowed rm paths: corrupted without --force, creating & pruning with --force.
    for ([_][]const [:0]const u8{
        &.{ "metafs", "rm", "ws-corrupted", "--json" },
        &.{ "metafs", "rm", "ws-creating", "--force", "--json" },
        &.{ "metafs", "rm", "ws-pruning", "--force", "--json" },
    }) |cmd| {
        const r = try h.runCli(cmd);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
}

test "E2E 27: TLA+ bug regressions & full doctor OpType recovery matrix" {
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

    var parent_id: []u8 = undefined;
    var parent_work: []u8 = undefined;
    var parent_base_sha: []u8 = undefined;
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
        parent_base_sha = try gpa.dupe(u8, d.get("base_commit_sha").?.string);
    }
    defer gpa.free(parent_id);
    defer gpa.free(parent_work);
    defer gpa.free(parent_base_sha);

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

    // Bug #2: Live fork blocked while parent has pending op, without writing unjournaled ckpt ref.
    try h.writeFile(parent_work, "src.txt", "dirty-before-fork\n");
    try store.beginOp(&db, "op_parent_busy01", repo_rec.repo_id, parent_id, .checkpoint, "write_ckpt", "{}", store.currentPid(), 1);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "fork", "parent", "kid-blocked", "--json" }, .state_conflict, "NODE_BUSY");
    try std.testing.expect((try store.getNodeByName(gpa, &db, repo_rec.repo_id, "kid-blocked", true)) == null);
    {
        const ckpt1_ref = try git.formatHiddenCheckpointRef(gpa, parent_id, 1);
        defer gpa.free(ckpt1_ref);
        var rev = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", ckpt1_ref }, true, &h.env_map);
        defer rev.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), rev.exit_code);
    }

    // Clear op -> live fork auto-checkpoints parent under a committed op_journal `.checkpoint` row.
    try store.finishOp(&db, "op_parent_busy01", .aborted, "cleared", 2);
    {
        const r = try h.runCli(&.{ "metafs", "fork", "parent", "kid-ok", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const auto_ckpt_ops = try db.queryInt(
        "SELECT COUNT(*) FROM op_journal WHERE op_type = 'checkpoint' AND status = 'committed' AND step = 'ref_written';",
    );
    try std.testing.expect(auto_ckpt_ops >= 1);

    // Bug #3a: Pruned parent with crashed GC op blocks `fork --at`, then doctor --repair recovers cleanly.
    const gc_p_id = "n_tla_gc_parent01";
    const gc_p_work = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, gc_p_id, "work" });
    defer gpa.free(gc_p_work);
    try store.insertNode(&db, .{
        .node_id = gc_p_id, .repo_id = repo_rec.repo_id, .name = "gc-parent", .node_kind = .workspace,
        .parent_node_id = host_node.node_id, .depth = 1, .state = .pruned, .pruned_at_ms = 5,
        .backend_used = .apfs_clonefile, .work_path = gc_p_work, .created_at_ms = 1, .updated_at_ms = 5,
    });
    const gc_ckpt_ref = try git.formatHiddenCheckpointRef(gpa, gc_p_id, 1);
    defer gpa.free(gc_ckpt_ref);
    try store.insertCheckpoint(&db, .{
        .checkpoint_id = "ckpt_gc_race0001", .node_id = gc_p_id, .seq = 1, .kind = .checkpoint,
        .git_commit_sha = parent_base_sha, .git_ref = gc_ckpt_ref, .message = "gc", .created_at_ms = 1,
    });
    const gc_pl = try std.fmt.allocPrint(gpa, "{{\"checkpoint_id\":\"ckpt_gc_race0001\",\"git_ref\":\"{s}\",\"old_sha\":\"{s}\"}}", .{ gc_ckpt_ref, parent_base_sha });
    defer gpa.free(gc_pl);
    try store.beginOp(&db, "op_gc_race000001", repo_rec.repo_id, gc_p_id, .gc, "delete_ref_pending", gc_pl, 999_999_999, 6);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "fork", "gc-parent", "kid-race", "--at", "ckpt-1", "--json" }, .state_conflict, "NODE_BUSY");
    try std.testing.expect((try store.getNodeByName(gpa, &db, repo_rec.repo_id, "kid-race", true)) == null);

    // Bug #3b: Pruned parent with missing Git ref (no pending op) rejects `fork --at` with CHECKPOINT_REF_MISSING.
    const miss_p_id = "n_tla_miss_ref001";
    const miss_p_work = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, miss_p_id, "work" });
    defer gpa.free(miss_p_work);
    try store.insertNode(&db, .{
        .node_id = miss_p_id, .repo_id = repo_rec.repo_id, .name = "miss-ref-p", .node_kind = .workspace,
        .parent_node_id = host_node.node_id, .depth = 1, .state = .pruned, .pruned_at_ms = 5,
        .backend_used = .apfs_clonefile, .work_path = miss_p_work, .created_at_ms = 1, .updated_at_ms = 5,
    });
    const miss_ref = try git.formatHiddenBaseRef(gpa, miss_p_id);
    defer gpa.free(miss_ref);
    try store.insertCheckpoint(&db, .{
        .checkpoint_id = "ckpt_miss_ref001", .node_id = miss_p_id, .seq = 0, .kind = .base,
        .git_commit_sha = parent_base_sha, .git_ref = miss_ref, .message = "base", .created_at_ms = 1,
    });
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "fork", "miss-ref-p", "kid-miss", "--at", "base", "--json" }, .state_conflict, "CHECKPOINT_REF_MISSING");

    // Full doctor OpType matrix: .fork orphan ref, .checkpoint non-ready orphan ref,
    // .checkpoint already-in-DB, .gc already-deleted row, .rollback & .commit.
    const fork_n = "n_doc_fork000001";
    const fork_ref = try git.formatHiddenBaseRef(gpa, fork_n);
    defer gpa.free(fork_ref);
    {
        var ur = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "update-ref", "--no-deref", fork_ref, parent_base_sha, &git.zero_sha }, false, &h.env_map);
        defer ur.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ur.exit_code);
    }
    const fork_pl = try std.fmt.allocPrint(gpa, "{{\"seq\":0,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\"}}", .{ fork_ref, git.zero_sha });
    defer gpa.free(fork_pl);
    try store.insertNode(&db, .{
        .node_id = fork_n, .repo_id = repo_rec.repo_id, .name = "doc-fork", .node_kind = .workspace,
        .parent_node_id = host_node.node_id, .depth = 1, .state = .corrupted,
        .backend_used = .apfs_clonefile, .work_path = "/tmp/nonexistent", .created_at_ms = 1, .updated_at_ms = 1,
    });
    try store.beginOp(&db, "op_doc_fork00001", repo_rec.repo_id, fork_n, .fork, "ref_written", fork_pl, 999_999_999, 1);

    // .checkpoint orphan on corrupted node -> ref deleted, NOT adopted.
    const ckpt_nr_n = "n_doc_ckpt_nr001";
    try store.insertNode(&db, .{
        .node_id = ckpt_nr_n, .repo_id = repo_rec.repo_id, .name = "doc-ckpt-nr", .node_kind = .workspace,
        .parent_node_id = host_node.node_id, .depth = 1, .state = .corrupted,
        .backend_used = .apfs_clonefile, .work_path = "/tmp/nonexistent", .created_at_ms = 1, .updated_at_ms = 1,
    });
    const bad_ckpt_ref = try git.formatHiddenCheckpointRef(gpa, ckpt_nr_n, 1);
    defer gpa.free(bad_ckpt_ref);
    {
        var ur = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "update-ref", "--no-deref", bad_ckpt_ref, parent_base_sha, &git.zero_sha }, false, &h.env_map);
        defer ur.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ur.exit_code);
    }
    const bad_ckpt_pl = try std.fmt.allocPrint(gpa, "{{\"seq\":1,\"git_ref\":\"{s}\"}}", .{bad_ckpt_ref});
    defer gpa.free(bad_ckpt_pl);
    try store.beginOp(&db, "op_doc_ckpt_nr01", repo_rec.repo_id, ckpt_nr_n, .checkpoint, "ref_written", bad_ckpt_pl, 999_999_999, 2);
    try store.markOpStatus(&db, "op_doc_ckpt_nr01", .needs_doctor, "non-ready", 2);

    // .checkpoint already-in-DB -> committed idempotently.
    var p_base = (try store.getCheckpointBySeq(gpa, &db, parent_id, 0)).?;
    defer p_base.deinit(gpa);
    const dup_ckpt_pl = try std.fmt.allocPrint(gpa, "{{\"seq\":0,\"git_ref\":\"{s}\"}}", .{p_base.git_ref});
    defer gpa.free(dup_ckpt_pl);
    try store.beginOp(&db, "op_doc_ckpt_dup1", repo_rec.repo_id, parent_id, .checkpoint, "ref_written", dup_ckpt_pl, 999_999_999, 3);

    // .gc row already deleted -> committed idempotently.
    const gone_gc_ref = try git.formatHiddenCheckpointRef(gpa, miss_p_id, 99);
    defer gpa.free(gone_gc_ref);
    const gone_gc_pl = try std.fmt.allocPrint(gpa, "{{\"checkpoint_id\":\"ckpt_already_gone\",\"git_ref\":\"{s}\",\"old_sha\":\"{s}\"}}", .{ gone_gc_ref, parent_base_sha });
    defer gpa.free(gone_gc_pl);
    try store.beginOp(&db, "op_doc_gc_gone01", repo_rec.repo_id, miss_p_id, .gc, "delete_ref_pending", gone_gc_pl, 999_999_999, 4);
    try store.markOpStatus(&db, "op_doc_gc_gone01", .needs_doctor, "row already gone", 4);

    // .rollback and .commit dead ops -> aborted.
    try store.beginOp(&db, "op_doc_rb0000001", repo_rec.repo_id, null, .rollback, "restore", "{}", 999_999_999, 5);
    try store.beginOp(&db, "op_doc_cm0000001", repo_rec.repo_id, null, .commit, "export_branch", "{}", 999_999_999, 6);

    // Bug #4a: live-PID creating node + orphan temp dir -> repair skips live node and reports healthy=true!
    try store.insertNode(&db, .{
        .node_id = "n_live_create001", .repo_id = repo_rec.repo_id, .name = "live-creating", .node_kind = .workspace,
        .parent_node_id = host_node.node_id, .depth = 1, .state = .creating,
        .backend_used = .apfs_clonefile, .work_path = "/tmp/live", .created_at_ms = 1, .updated_at_ms = 1,
    });
    try store.beginOp(&db, "op_live_create01", repo_rec.repo_id, "n_live_create001", .create, "clone_tree", "{}", store.currentPid(), 7);
    const tmp_live = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".work.tmp.live" });
    defer gpa.free(tmp_live);
    try Dir.cwd().createDirPath(h.io, tmp_live);

    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), data.get("live_pending_ops").?.integer);
        try std.testing.expectEqual(@as(i64, 0), data.get("stuck_nodes_marked_corrupted").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("orphan_temp_dirs_removed").?.integer);
    }

    // Verify statuses of reconciled ops & deleted orphan refs.
    const st_fork = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_doc_fork00001';")).?;
    defer gpa.free(st_fork);
    try std.testing.expectEqualStrings("aborted", st_fork);
    const st_ckpt_nr = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_doc_ckpt_nr01';")).?;
    defer gpa.free(st_ckpt_nr);
    try std.testing.expectEqualStrings("aborted", st_ckpt_nr);
    const st_ckpt_dup = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_doc_ckpt_dup1';")).?;
    defer gpa.free(st_ckpt_dup);
    try std.testing.expectEqualStrings("committed", st_ckpt_dup);
    const st_gc_gone = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_doc_gc_gone01';")).?;
    defer gpa.free(st_gc_gone);
    try std.testing.expectEqualStrings("committed", st_gc_gone);
    const st_rb = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_doc_rb0000001';")).?;
    defer gpa.free(st_rb);
    try std.testing.expectEqualStrings("aborted", st_rb);
    const st_cm = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_doc_cm0000001';")).?;
    defer gpa.free(st_cm);
    try std.testing.expectEqualStrings("aborted", st_cm);
    var live_node = (try store.getNodeById(gpa, &db, "n_live_create001")).?;
    defer live_node.deinit(gpa);
    try std.testing.expectEqual(core.NodeState.creating, live_node.state);

    // Bug #4b: unrepairable needs_doctor `.gc` op + orphan temp dir -> removes temp dir yet reports healthy=false!
    try store.beginOp(&db, "op_gc_bad_sha001", repo_rec.repo_id, gc_p_id, .gc, "delete_ref_pending", "{\"git_ref\":\"refs/metafs/x\",\"old_sha\":\"not-a-sha\"}", 999_999_999, 8);
    try store.markOpStatus(&db, "op_gc_bad_sha001", .needs_doctor, "corrupt", 8);
    const tmp_bad = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".work.tmp.bad" });
    defer gpa.free(tmp_bad);
    try Dir.cwd().createDirPath(h.io, tmp_bad);
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(!data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), data.get("orphan_temp_dirs_removed").?.integer);
    }
}

test "E2E 28: real git worktree & Git state matrix" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    const parent_dir = Dir.path.dirname(h.repo_root).?;
    const wt_dir = try Dir.path.join(gpa, &.{ parent_dir, "linked_wt_feat" });
    defer gpa.free(wt_dir);
    const wt_reb_dir = try Dir.path.join(gpa, &.{ parent_dir, "linked_wt_reb" });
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

    // Initialize and use MetaFS inside BOTH linked worktree and main repo simultaneously.
    {
        const r = try h.runCliInDir(wt_dir, &.{ "metafs", "init", "--json" });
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
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("used_method_b").?.bool);
        wt_ws_work = try gpa.dupe(u8, data.get("work_path").?.string);
    }
    defer gpa.free(wt_ws_work);
    try std.testing.expect(!h.fileExists(wt_ws_work, ".git"));

    {
        const r = try h.runCli(&.{ "metafs", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var main_ws_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "main-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        main_ws_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(main_ws_work);

    // Edit, checkpoint, and run `git pack-refs --all && git gc --prune=now` -> commits survive!
    try h.writeFile(wt_ws_work, "src.txt", "from-linked-wt\n");
    {
        const r = try h.runCliInDir(wt_dir, &.{ "metafs", "checkpoint", "wt-ws", "-m", "wt1", "--json" });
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
        const r = try h.runCliInDir(wt_dir, &.{ "metafs", "commit", "wt-ws", "--branch", "metafs/wt-out", "-m", "ok", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Export protections across linked worktree and main worktree.
    try expectCliErrorCode(gpa, &h, wt_dir, &.{ "metafs", "commit", "wt-ws", "--branch", "main", "--allow-non-metafs-branch", "-m", "bad", "--json" }, .git_conflict, "CHECKED_OUT_BRANCH_CONFLICT");
    try expectCliErrorCode(gpa, &h, wt_dir, &.{ "metafs", "commit", "wt-ws", "--branch", "wt-feat", "--allow-non-metafs-branch", "-m", "bad", "--json" }, .git_conflict, "CANNOT_OVERWRITE_HOST_HEAD");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "commit", "main-ws", "--branch", "wt-feat", "--allow-non-metafs-branch", "-m", "bad", "--json" }, .git_conflict, "CHECKED_OUT_BRANCH_CONFLICT");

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
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "commit", "main-ws", "--branch", "metafs/reb-target", "-m", "blocked", "--json" }, .git_conflict, "CHECKED_OUT_BRANCH_CONFLICT");

    // CHERRY_PICK_HEAD and REVERT_HEAD fall back to Method A and record merging host_dirty_state.
    var main_head_sha: [40]u8 = undefined;
    {
        var hr = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
        defer hr.deinit(gpa);
        main_head_sha = git.parseShaHex(hr.stdout).?;
    }
    for ([_][]const u8{ "CHERRY_PICK_HEAD", "REVERT_HEAD" }, [_][:0]const u8{ "cp-ws", "rv-ws" }) |marker, ws_name| {
        const mpath = try Dir.path.join(gpa, &.{ h.repo_root, ".git", marker });
        defer gpa.free(mpath);
        try Dir.cwd().writeFile(h.io, .{ .sub_path = mpath, .data = &main_head_sha });
        defer Dir.cwd().deleteFile(h.io, mpath) catch {};

        const r = try h.runCli(&.{ "metafs", "create", ws_name, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expect(!d.get("used_method_b").?.bool);
        try std.testing.expectEqualStrings("merging", d.get("host_dirty_state").?.string);
    }

    // Non-ignored nested linked git worktree inside repo_root is rejected by NESTED_GIT_UNSUPPORTED.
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
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "nested-fail", "--json" }, .git_conflict, "NESTED_GIT_UNSUPPORTED");
}

fn countRefsUnder(allocator: std.mem.Allocator, io: Io, git_dir: []const u8, prefix: []const u8, env_map: *const std.process.Environ.Map) !usize {
    var r = try git.runBareGit(allocator, io, git_dir, &.{ "for-each-ref", "--format=%(refname)", prefix }, true, env_map);
    defer r.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, r.stdout, '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len > 0) count += 1;
    }
    return count;
}

test "E2E 29: 50 linear checkpoints converge to 2 refs, survive host gc, rollback, fork --at, and clean to 0 refs" {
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
    var ws_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "lin50", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        ws_id = try gpa.dupe(u8, d.get("node_id").?.string);
        ws_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(ws_id);
    defer gpa.free(ws_work);

    const db_plain = try store.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try store.getRepoByRoot(gpa, &db, h.repo_root)).?;
    defer repo_rec.deinit(gpa);

    var seq: usize = 1;
    while (seq <= 50) : (seq += 1) {
        const content = try std.fmt.allocPrint(gpa, "step-{d}\n", .{seq});
        defer gpa.free(content);
        try h.writeFile(ws_work, "src.txt", content);
        const msg = try std.fmt.allocPrintSentinel(gpa, "c{d}", .{seq}, 0);
        defer gpa.free(msg);
        const r = try h.runCli(&.{ "metafs", "checkpoint", "lin50", "-m", msg, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const node_prefix = try std.fmt.allocPrint(gpa, "refs/metafs/nodes/{s}", .{ws_id});
    defer gpa.free(node_prefix);
    try std.testing.expectEqual(@as(usize, 2), try countRefsUnder(gpa, h.io, repo_rec.git_dir_path, node_prefix, &h.env_map));

    // Host pack-refs + gc must keep every single historical checkpoint reachable.
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        var fsck = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "fsck", "--strict", "--full" }, true);
        defer fsck.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), fsck.exit_code);
    }

    for ([_]usize{ 1, 25, 50 }) |target_seq| {
        const sel = try std.fmt.allocPrintSentinel(gpa, "ckpt-{d}", .{target_seq}, 0);
        defer gpa.free(sel);
        const r = try h.runCli(&.{ "metafs", "rollback", "lin50", "--to", sel, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const got = try h.readFile(ws_work, "src.txt");
        defer gpa.free(got);
        const exp = try std.fmt.allocPrint(gpa, "step-{d}\n", .{target_seq});
        defer gpa.free(exp);
        try std.testing.expectEqualStrings(exp, got);
    }

    // Historical fork --at ckpt-17 resolves via covering `head` ref.
    var fork_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "fork", "lin50", "lin50-fork", "--at", "ckpt-17", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        fork_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(fork_work);
    {
        const got = try h.readFile(fork_work, "src.txt");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("step-17\n", got);
    }

    for ([_][:0]const u8{ "lin50-fork", "lin50" }) |nm| {
        const r = try h.runCli(&.{ "metafs", "rm", nm, "--force", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "gc", "--purge-tombstones", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, repo_rec.git_dir_path, "refs/metafs", &h.env_map));
}

test "E2E 30: rollback divergence pin, host gc survival, and 3 new doctor --repair crash boundaries" {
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
    var p_id: []u8 = undefined;
    var p_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "div-p", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        p_id = try gpa.dupe(u8, d.get("node_id").?.string);
        p_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(p_id);
    defer gpa.free(p_work);

    const db_plain = try store.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try store.getRepoByRoot(gpa, &db, h.repo_root)).?;
    defer repo_rec.deinit(gpa);

    // Build ckpt-1 -> ckpt-2, rollback to ckpt-1, checkpoint ckpt-3 (creates pin-2) -> ckpt-4.
    for ([_]struct { text: []const u8, msg: [:0]const u8 }{
        .{ .text = "v1\n", .msg = "c1" },
        .{ .text = "v2\n", .msg = "c2" },
    }) |s| {
        try h.writeFile(p_work, "src.txt", s.text);
        const r = try h.runCli(&.{ "metafs", "checkpoint", "div-p", "-m", s.msg, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "div-p", "--to", "ckpt-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    for ([_]struct { text: []const u8, msg: [:0]const u8 }{
        .{ .text = "v3-branch\n", .msg = "c3" },
        .{ .text = "v4-branch\n", .msg = "c4" },
    }) |s| {
        try h.writeFile(p_work, "src.txt", s.text);
        const r = try h.runCli(&.{ "metafs", "checkpoint", "div-p", "-m", s.msg, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const p_prefix = try std.fmt.allocPrint(gpa, "refs/metafs/nodes/{s}", .{p_id});
    defer gpa.free(p_prefix);
    try std.testing.expectEqual(@as(usize, 3), try countRefsUnder(gpa, h.io, repo_rec.git_dir_path, p_prefix, &h.env_map));

    // Fork child off pinned ckpt-2 AND child off ckpt-3 (ancestor of head ckpt-4).
    var kid2_work: []u8 = undefined;
    var kid3_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "fork", "div-p", "kid2", "--at", "ckpt-2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        kid2_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(kid2_work);
    {
        const r = try h.runCli(&.{ "metafs", "fork", "div-p", "kid3", "--at", "ckpt-3", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        kid3_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(kid3_work);

    // Crash boundary 1: orphan pin ref created before `head` advanced -> doctor deletes orphan pin and aborts op.
    var p_head_ref = (try store.getNodeHeadRef(gpa, &db, p_id)).?;
    defer p_head_ref.deinit(gpa);
    const orphan_pin = try git.formatHiddenPinRef(gpa, p_id, 99);
    defer gpa.free(orphan_pin);
    const head_sha_arr = git.parseShaHex(p_head_ref.tip_commit_sha).?;
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, orphan_pin, head_sha_arr, git.zero_sha, &h.env_map);
    const c1_pl = try std.fmt.allocPrint(
        gpa,
        "{{\"seq\":5,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\",\"pin_ref\":\"{s}\",\"pin_sha\":\"{s}\",\"pin_checkpoint_id\":\"{s}\"}}",
        .{ p_head_ref.ref_name, p_head_ref.tip_commit_sha, orphan_pin, p_head_ref.tip_commit_sha, p_head_ref.tip_checkpoint_id.? },
    );
    defer gpa.free(c1_pl);
    try store.beginOp(&db, "op_t3_crash_pin1", repo_rec.repo_id, p_id, .checkpoint, "write_ckpt", c1_pl, 999_999_999, 1);
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const st_c1 = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_t3_crash_pin1';")).?;
    defer gpa.free(st_c1);
    try std.testing.expectEqualStrings("aborted", st_c1);
    {
        var check = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", orphan_pin }, true, &h.env_map);
        defer check.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), check.exit_code);
    }

    // Crash boundary 2: `head` advanced + `pin-4` created without `proposed_sha` in op_journal -> adopted with pin registered!
    var c1_rec = (try store.getCheckpointBySeq(gpa, &db, p_id, 1)).?;
    defer c1_rec.deinit(gpa);
    const pin4_ref = try git.formatHiddenPinRef(gpa, p_id, 4);
    defer gpa.free(pin4_ref);
    const c1_tree = try git.resolveTreeSha(gpa, h.io, repo_rec.git_dir_path, git.parseShaHex(c1_rec.git_commit_sha).?, &h.env_map);
    var adopted_commit_res = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "commit-tree", &c1_tree, "-p", c1_rec.git_commit_sha, "-m", "crash-adopt-5" }, false, &h.env_map);
    defer adopted_commit_res.deinit(gpa);
    const adopted_sha = git.parseShaHex(adopted_commit_res.stdout).?;
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, pin4_ref, head_sha_arr, git.zero_sha, &h.env_map);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, p_head_ref.ref_name, adopted_sha, head_sha_arr, &h.env_map);
    const c2_pl = try std.fmt.allocPrint(
        gpa,
        "{{\"seq\":5,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\",\"parent_checkpoint_id\":\"{s}\",\"pin_ref\":\"{s}\",\"pin_sha\":\"{s}\",\"pin_checkpoint_id\":\"{s}\",\"message\":\"adopted-5\"}}",
        .{ p_head_ref.ref_name, p_head_ref.tip_commit_sha, c1_rec.checkpoint_id, pin4_ref, p_head_ref.tip_commit_sha, p_head_ref.tip_checkpoint_id.? },
    );
    defer gpa.free(c2_pl);
    try store.beginOp(&db, "op_t3_crash_adpt", repo_rec.repo_id, p_id, .checkpoint, "write_ckpt", c2_pl, 999_999_999, 2);
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("checkpoints_adopted").?.integer);
    }
    var ckpt5 = (try store.getCheckpointBySeq(gpa, &db, p_id, 5)).?;
    defer ckpt5.deinit(gpa);
    try std.testing.expectEqualStrings(&adopted_sha, ckpt5.git_commit_sha);

    // Crash boundary 3: remove parent (`head` should be rewound from ckpt-4? Actually pin-4 now holds ckpt-4 so delete pin-4; inject mid-GC rewind crash on pin-4 -> ckpt-3!).
    {
        const r = try h.runCli(&.{ "metafs", "rm", "div-p", "--force", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    // Right after `rm div-p`, surviving refs must match between SQLite `node_git_refs` and host `.git`.
    {
        const sql_cnt_q = try std.fmt.allocPrintSentinel(gpa, "SELECT CAST(COUNT(*) AS TEXT) FROM node_git_refs WHERE node_id='{s}';", .{p_id}, 0);
        defer gpa.free(sql_cnt_q);
        const sql_cnt_s = (try db.queryTextAlloc(gpa, sql_cnt_q)).?;
        defer gpa.free(sql_cnt_s);
        const sql_cnt = try std.fmt.parseInt(usize, sql_cnt_s, 10);
        const git_cnt = try countRefsUnder(gpa, h.io, repo_rec.git_dir_path, p_prefix, &h.env_map);
        try std.testing.expect(git_cnt >= 2);
        try std.testing.expectEqual(git_cnt, sql_cnt);
        const pin2_ref = try git.formatHiddenPinRef(gpa, p_id, 2);
        defer gpa.free(pin2_ref);
        var p2_check = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", pin2_ref }, true, &h.env_map);
        defer p2_check.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), p2_check.exit_code);
        var p4_check = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", pin4_ref }, true, &h.env_map);
        defer p4_check.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), p4_check.exit_code);
    }
    // Host pack-refs + gc: children & pinned ckpt-2 / ckpt-3 must survive!
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        const k2 = try h.readFile(kid2_work, "src.txt");
        defer gpa.free(k2);
        try std.testing.expectEqualStrings("v2\n", k2);
        const k3 = try h.readFile(kid3_work, "src.txt");
        defer gpa.free(k3);
        try std.testing.expectEqualStrings("v3-branch\n", k3);
    }

    // Inject mid-GC rewind crash on a synthetic pruned node with head pointing to unpinned ckpt-b -> pinned ckpt-a.
    var host_node = (try store.getNodeByName(gpa, &db, repo_rec.repo_id, "host_root", false)).?;
    defer host_node.deinit(gpa);
    const rw_id = "n_t3_rewind_gc01";
    const rw_head = try git.formatHiddenHeadRef(gpa, rw_id);
    defer gpa.free(rw_head);
    const rw_a_sha = c1_rec.git_commit_sha;
    var rw_b_res = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "commit-tree", &c1_tree, "-p", rw_a_sha, "-m", "synthetic-rw-b" }, false, &h.env_map);
    defer rw_b_res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), rw_b_res.exit_code);
    const rw_b_sha = git.parseShaHex(rw_b_res.stdout).?;
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, rw_head, rw_b_sha, git.zero_sha, &h.env_map);
    try store.insertNode(&db, .{
        .node_id = rw_id, .repo_id = repo_rec.repo_id, .name = "rw-gc", .node_kind = .workspace,
        .parent_node_id = host_node.node_id, .depth = 1, .state = .pruned, .pruned_at_ms = 5,
        .backend_used = .apfs_clonefile, .work_path = "/tmp/rw", .created_at_ms = 1, .updated_at_ms = 5,
    });
    try store.insertCheckpoint(&db, .{ .checkpoint_id = "rw_c_a", .node_id = rw_id, .seq = 1, .kind = .checkpoint, .git_commit_sha = rw_a_sha, .git_ref = rw_head, .created_at_ms = 1 });
    try store.insertCheckpoint(&db, .{ .checkpoint_id = "rw_c_b", .node_id = rw_id, .seq = 2, .kind = .checkpoint, .git_commit_sha = &rw_b_sha, .git_ref = rw_head, .parent_checkpoint_id = "rw_c_a", .created_at_ms = 2 });
    try store.upsertNodeGitRef(&db, .{ .ref_name = rw_head, .node_id = rw_id, .ref_kind = .head, .tip_checkpoint_id = "rw_c_b", .tip_commit_sha = &rw_b_sha, .created_at_ms = 1, .updated_at_ms = 2 });
    try store.insertNode(&db, .{
        .node_id = "n_t3_rw_pin_kid", .repo_id = repo_rec.repo_id, .name = "rw-kid", .node_kind = .workspace,
        .parent_node_id = rw_id, .origin_checkpoint_id = "rw_c_a", .depth = 2, .state = .ready,
        .backend_used = .apfs_clonefile, .work_path = "/tmp/rw-kid", .created_at_ms = 3, .updated_at_ms = 3,
    });
    const rw_pl = try std.fmt.allocPrint(
        gpa,
        "{{\"action\":\"rewind_ref\",\"checkpoint_id\":\"rw_c_b\",\"checkpoint_ids\":[\"rw_c_b\"],\"git_ref\":\"{s}\",\"old_sha\":\"{s}\",\"new_sha\":\"{s}\",\"new_tip_checkpoint_id\":\"rw_c_a\"}}",
        .{ rw_head, rw_b_sha, rw_a_sha },
    );
    defer gpa.free(rw_pl);
    try store.beginOp(&db, "op_t3_gc_rewind1", repo_rec.repo_id, rw_id, .gc, "rewind_ref_pending", rw_pl, 999_999_999, 6);
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const st_rw = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_t3_gc_rewind1';")).?;
    defer gpa.free(st_rw);
    try std.testing.expectEqualStrings("committed", st_rw);
    try std.testing.expect((try store.getCheckpointById(gpa, &db, "rw_c_b")) == null);
    var rw_head_after = (try store.getNodeHeadRef(gpa, &db, rw_id)).?;
    defer rw_head_after.deinit(gpa);
    try std.testing.expectEqualStrings("rw_c_a", rw_head_after.tip_checkpoint_id.?);
    {
        var check = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", rw_head }, true, &h.env_map);
        defer check.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), check.exit_code);
        try std.testing.expectEqualStrings(rw_a_sha, git.runner.trimAsciiRight(check.stdout));
    }

    // Remove remaining synthetic + real nodes, purge tombstones, assert 0 refs left.
    try store.transitionNodeState(&db, "n_t3_rw_pin_kid", .ready, .pruning, null, 10);
    try store.transitionNodeState(&db, "n_t3_rw_pin_kid", .pruning, .pruned, 10, 10);
    for ([_][:0]const u8{ "kid2", "kid3" }) |nm| {
        const r = try h.runCli(&.{ "metafs", "rm", nm, "--force", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "gc", "--purge-tombstones", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, repo_rec.git_dir_path, "refs/metafs", &h.env_map));
}

fn runMetafsSubproc(
    allocator: std.mem.Allocator,
    io: Io,
    test_bin: []const u8,
    cwd: []const u8,
    env_map: *const std.process.Environ.Map,
    args: []const []const u8,
) !git.RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, test_bin);
    try argv.appendSlice(allocator, args);

    const res = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .environ_map = env_map,
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    });
    const code: u8 = switch (res.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ .stdout = res.stdout, .stderr = res.stderr, .exit_code = code };
}

fn snapshotFileBytesAndMtime(
    allocator: std.mem.Allocator,
    io: Io,
    abs_path: []const u8,
) !struct { bytes: []u8, mtime_ns: i96 } {
    const f = try Dir.cwd().openFile(io, abs_path, .{ .follow_symlinks = false });
    defer f.close(io);
    const st = try f.stat(io);
    const bytes = try Dir.cwd().readFileAlloc(io, abs_path, allocator, .limited(8 * 1024 * 1024));
    return .{ .bytes = bytes, .mtime_ns = st.mtime.toNanoseconds() };
}

const HostGitSnapshot = struct {
    head: []u8,
    status: []u8,
    refs: []u8,
    config: []u8,

    fn capture(allocator: std.mem.Allocator, io: Io, repo_root: []const u8, env_map: *const std.process.Environ.Map) !HostGitSnapshot {
        const git_dir = try Dir.path.join(allocator, &.{ repo_root, ".git" });
        defer allocator.free(git_dir);

        var r_head = try git.runBareGit(allocator, io, git_dir, &.{ "rev-parse", "HEAD" }, true, env_map);
        defer r_head.deinit(allocator);
        try std.testing.expectEqual(@as(u8, 0), r_head.exit_code);

        var r_status = try git.runGitInCwd(allocator, io, repo_root, &.{ "status", "--porcelain=v1" }, true);
        defer r_status.deinit(allocator);
        try std.testing.expectEqual(@as(u8, 0), r_status.exit_code);

        var r_refs = try git.runBareGit(allocator, io, git_dir, &.{"show-ref"}, true, env_map);
        defer r_refs.deinit(allocator);
        try std.testing.expectEqual(@as(u8, 0), r_refs.exit_code);

        const cfg_path = try Dir.path.join(allocator, &.{ git_dir, "config" });
        defer allocator.free(cfg_path);
        const cfg = try Dir.cwd().readFileAlloc(io, cfg_path, allocator, .limited(1024 * 1024));
        errdefer allocator.free(cfg);

        return .{
            .head = try allocator.dupe(u8, r_head.stdout),
            .status = try allocator.dupe(u8, r_status.stdout),
            .refs = try allocator.dupe(u8, r_refs.stdout),
            .config = cfg,
        };
    }

    fn deinit(self: *HostGitSnapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.head);
        allocator.free(self.status);
        allocator.free(self.refs);
        allocator.free(self.config);
    }

    fn expectEqual(expected: HostGitSnapshot, actual: HostGitSnapshot) !void {
        try std.testing.expectEqualStrings(expected.head, actual.head);
        try std.testing.expectEqualStrings(expected.status, actual.status);
        try std.testing.expectEqualStrings(expected.refs, actual.refs);
        try std.testing.expectEqualStrings(expected.config, actual.config);
    }
};

test "E2E 31: git-shim default-off, readonly happy path, index invariance, config override, and env formats" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "init", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    var ws_id: []u8 = undefined;
    var ws_work: []u8 = undefined;
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "shim-ws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        ws_id = try gpa.dupe(u8, d.get("node_id").?.string);
        ws_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(ws_id);
    defer gpa.free(ws_work);

    const db_plain = try store.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var node_rec = (try store.getNodeById(gpa, &db, ws_id)).?;
    defer node_rec.deinit(gpa);
    const index_path = node_rec.index_path.?;
    const index_lock_path = try std.fmt.allocPrint(gpa, "{s}.lock", .{index_path});
    defer gpa.free(index_lock_path);

    // 1. Default-off unchanged: git status fails, zero work/.git, no shims dir created.
    // Set GIT_CEILING_DIRECTORIES to metafs_home because std.testing.tmpDir sits inside
    // the Metafs repo's own `.zig-cache/tmp/` tree (modeling `~/.metafs` outside any git repo).
    var off_env = try h.env_map.clone(gpa);
    defer off_env.deinit();
    try off_env.put("GIT_CEILING_DIRECTORIES", h.metafs_home);
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &off_env, &.{ "exec", "shim-ws", "--", "sh", "-c", "git status" });
        defer r.deinit(gpa);
        try std.testing.expect(r.exit_code != 0);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "not a git repository") != null);
        try std.testing.expect(!h.fileExists(ws_work, ".git"));
        try std.testing.expect(!h.fileExists(h.metafs_home, "shims"));
    }

    // --dry-run with --git-shim=readonly emits additive field and creates zero shims dir.
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "shim-ws", "--dry-run", "--git-shim=readonly", "--json", "--", "git", "status" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("readonly", j.value.object.get("data").?.object.get("git_shim").?.string);
        try std.testing.expect(!h.fileExists(h.metafs_home, "shims"));
    }

    // Invalid --git-shim flag exits 2.
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "env", "shim-ws", "--git-shim=rw", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), r.exit_code);
    }

    // Mutate work tree for non-empty status/diff/grep checks, snapshot index + host git.
    try h.writeFile(ws_work, "src.txt", "v1-shim\n");
    try h.writeFile(ws_work, "sub/note.txt", "nested\n");

    const idx_before = try snapshotFileBytesAndMtime(gpa, h.io, index_path);
    defer gpa.free(idx_before.bytes);
    var host_before = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_before.deinit(gpa);

    // 2. --git-shim=readonly happy path (all read-only commands, subdir, nested shell, zero ambient GIT_*).
    const ro_script =
        \\set -eu
        \\test -z "${GIT_DIR+x}"
        \\test -z "${GIT_WORK_TREE+x}"
        \\test -z "${GIT_INDEX_FILE+x}"
        \\TOP="$(git rev-parse --show-toplevel)"
        \\test "$TOP" = "$EXPECTED_WT"
        \\git status --short | grep -q "M src.txt"
        \\git diff | grep -q "v1-shim"
        \\git log -n 5 --oneline | grep -q "initial"
        \\git show --stat HEAD | grep -q "src.txt"
        \\git ls-files | grep -q "src.txt"
        \\git blame src.txt | grep -q "v1-shim"
        \\git grep v1-shim | grep -q "src.txt"
        \\git branch --show-current >/dev/null
        \\(cd sub && test "$(git rev-parse --show-toplevel)" = "$EXPECTED_WT" && git status --short >/dev/null)
        \\sh -c 'sh -c "git rev-parse --show-toplevel"' | grep -Fxq "$EXPECTED_WT"
    ;
    var ro_env = try h.env_map.clone(gpa);
    defer ro_env.deinit();
    try ro_env.put("EXPECTED_WT", ws_work);
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &ro_env, &.{ "exec", "shim-ws", "--git-shim=readonly", "--", "sh", "-c", ro_script });
        defer r.deinit(gpa);
        if (r.exit_code != 0) {
            std.debug.print("E2E 31 ro_script stderr:\n{s}\nstdout:\n{s}\n", .{ r.stderr, r.stdout });
        }
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    // Verify zero work/.git, index bytes + mtime_ns identical, no .lock, host .git untouched.
    try std.testing.expect(!h.fileExists(ws_work, ".git"));
    try std.testing.expect(Dir.cwd().statFile(h.io, index_lock_path, .{ .follow_symlinks = false }) == error.FileNotFound);
    const idx_after = try snapshotFileBytesAndMtime(gpa, h.io, index_path);
    defer gpa.free(idx_after.bytes);
    try std.testing.expectEqualSlices(u8, idx_before.bytes, idx_after.bytes);
    try std.testing.expectEqual(idx_before.mtime_ns, idx_after.mtime_ns);
    var host_after = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_after.deinit(gpa);
    try host_before.expectEqual(host_after);

    // 3. `metafs` commands called from inside a shimmed shell use real git (runner strips shim).
    // `cd "$HOST_ROOT"` is needed because `metafs exec` runs the child with cwd=<ws>/work (zero `.git`).
    try ro_env.put("REAL_METAFS_BIN", test_bin);
    try ro_env.put("HOST_ROOT", h.repo_root);
    {
        const shimmed_metafs_script =
            \\set -eu
            \\cd "$HOST_ROOT"
            \\"$REAL_METAFS_BIN" status shim-ws --json >/dev/null
            \\"$REAL_METAFS_BIN" diff shim-ws --stat --json >/dev/null
            \\"$REAL_METAFS_BIN" checkpoint shim-ws -m from-shimmed-shell --json
            \\"$REAL_METAFS_BIN" create from-shim-ws --json >/dev/null
            \\"$REAL_METAFS_BIN" rm from-shim-ws --force --json >/dev/null
            \\"$REAL_METAFS_BIN" gc --purge-tombstones --json >/dev/null
            \\"$REAL_METAFS_BIN" doctor --repair --json >/dev/null
        ;
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &ro_env, &.{
            "exec", "shim-ws", "--git-shim=readonly", "--", "sh", "-c", shimmed_metafs_script,
        });
        defer r.deinit(gpa);
        if (r.exit_code != 0) {
            std.debug.print("E2E 31 step 3 stdout:\n{s}\nstderr:\n{s}\n", .{ r.stdout, r.stderr });
        }
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("ok").?.bool);
    }
    try std.testing.expect(!h.fileExists(ws_work, ".git"));

    // 4. `metafs env --git-shim=readonly --json` and `--format sh` eval.
    const shim_dir = try Dir.path.join(gpa, &.{ h.metafs_home, "shims", "readonly" });
    defer gpa.free(shim_dir);
    const shim_prefix = try std.fmt.allocPrint(gpa, "{s}:", .{shim_dir});
    defer gpa.free(shim_prefix);
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "env", "shim-ws", "--git-shim=readonly", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("readonly", d.get("git_shim").?.string);
        const env_obj = d.get("env").?.object;
        try std.testing.expectEqualStrings("readonly", env_obj.get("METAFS_GIT_SHIM_MODE").?.string);
        try std.testing.expect(std.mem.startsWith(u8, env_obj.get("PATH").?.string, shim_prefix));
        try std.testing.expect(env_obj.get("GIT_DIR") == null);
        try std.testing.expect(env_obj.get("GIT_WORK_TREE") == null);
        try std.testing.expect(env_obj.get("GIT_INDEX_FILE") == null);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "env", "shim-ws", "--git-shim=readonly", "--format", "sh" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        const eval_script = try std.fmt.allocPrint(
            gpa,
            "set -eu\n{s}\ntest \"$(git rev-parse --show-toplevel)\" = \"{s}\"\n(cd \"{s}\" && \"{s}\" rollback shim-ws --to ckpt-1 --json >/dev/null)\nset +e\ngit commit -m nope >/dev/null 2>&1\nrc=$?\ntest \"$rc\" -eq 126\n",
            .{ r.stdout, ws_work, h.repo_root, test_bin },
        );
        defer gpa.free(eval_script);
        const sh_res = try std.process.run(gpa, h.io, .{
            .argv = &.{ "sh", "-c", eval_script },
            .cwd = .{ .path = ws_work },
            .environ_map = &h.env_map,
        });
        defer gpa.free(sh_res.stdout);
        defer gpa.free(sh_res.stderr);
        try std.testing.expect(sh_res.term == .exited and sh_res.term.exited == 0);
    }

    // 5. `.metafs.json` "git_shim": "readonly" default + `--git-shim=off` override + invalid config reject.
    try h.writeFile(h.repo_root, ".metafs.json", "{\"git_shim\":\"readonly\"}\n");
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "cfg-shim", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "cfg-shim", "--", "git", "rev-parse", "--show-toplevel" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &off_env, &.{ "exec", "cfg-shim", "--git-shim=off", "--", "git", "status" });
        defer r.deinit(gpa);
        try std.testing.expect(r.exit_code != 0);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "not a git repository") != null);
    }
    try h.writeFile(h.repo_root, ".metafs.json", "{\"git_shim\":\"invalid\"}\n");
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "bad-shim", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), r.exit_code);
    }

    // 6. Verify host `.git/config` `diff.external` and `diff.<driver>.textconv` are neutralized.
    const ext_marker = try Dir.path.join(gpa, &.{ h.metafs_home, "ext_diff_ran" });
    defer gpa.free(ext_marker);
    const tc_marker = try Dir.path.join(gpa, &.{ h.metafs_home, "textconv_ran" });
    defer gpa.free(tc_marker);
    const ext_script = try Dir.path.join(gpa, &.{ h.metafs_home, "evil_ext_diff.sh" });
    defer gpa.free(ext_script);
    const tc_script = try Dir.path.join(gpa, &.{ h.metafs_home, "evil_textconv.sh" });
    defer gpa.free(tc_script);
    const ext_script_body = try std.fmt.allocPrint(gpa, "#!/bin/sh\necho ran > '{s}'\nexit 0\n", .{ext_marker});
    defer gpa.free(ext_script_body);
    const tc_script_body = try std.fmt.allocPrint(gpa, "#!/bin/sh\necho ran > '{s}'\ncat \"$1\"\n", .{tc_marker});
    defer gpa.free(tc_script_body);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = ext_script, .data = ext_script_body });
    try Dir.cwd().writeFile(h.io, .{ .sub_path = tc_script, .data = tc_script_body });
    const ext_script_z = try gpa.dupeZ(u8, ext_script);
    defer gpa.free(ext_script_z);
    const tc_script_z = try gpa.dupeZ(u8, tc_script);
    defer gpa.free(tc_script_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(ext_script_z.ptr, 0o755));
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(tc_script_z.ptr, 0o755));
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "diff.external", ext_script }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "diff.evild.textconv", tc_script }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }
    try h.writeFile(ws_work, ".gitattributes", "*.txt diff=evild\n");
    try h.writeFile(ws_work, "src.txt", "v2-ext-diff-check\n");
    const neutral_cmds = [_][]const u8{
        "git diff",
        "git log -p -n 1",
        "git show HEAD",
        "git diff-tree -p HEAD",
        "git blame src.txt",
        "git grep -eFOO src.txt || test $? -eq 1",
        "git grep -neFOO src.txt || test $? -eq 1",
    };
    for (neutral_cmds) |cmd_str| {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "shim-ws", "--git-shim=readonly", "--", "sh", "-c", cmd_str });
        defer r.deinit(gpa);
        if (r.exit_code != 0) {
            std.debug.print("E2E 31 step 6 failed `{s}`: rc={d} stderr={s}\n", .{ cmd_str, r.exit_code, r.stderr });
        }
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    try std.testing.expect(Dir.cwd().statFile(h.io, ext_marker, .{ .follow_symlinks = false }) == error.FileNotFound);
    try std.testing.expect(Dir.cwd().statFile(h.io, tc_marker, .{ .follow_symlinks = false }) == error.FileNotFound);
}

test "E2E 32: git-shim adversarial security matrix blocks mutations/escapes with exit 126 and scrubs attacker env" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "init", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    var ws_id: []u8 = undefined;
    var ws_work: []u8 = undefined;
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "adv-ws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        ws_id = try gpa.dupe(u8, d.get("node_id").?.string);
        ws_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(ws_id);
    defer gpa.free(ws_work);

    const db_plain = try store.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var node_rec = (try store.getNodeById(gpa, &db, ws_id)).?;
    defer node_rec.deinit(gpa);
    const index_path = node_rec.index_path.?;
    const index_lock_path = try std.fmt.allocPrint(gpa, "{s}.lock", .{index_path});
    defer gpa.free(index_lock_path);

    try h.writeFile(ws_work, "src.txt", "adv-edit\n");
    const sibling_evil = try std.fmt.allocPrint(gpa, "{s}-evil", .{ws_work});
    defer gpa.free(sibling_evil);
    try Dir.cwd().createDirPath(h.io, sibling_evil);

    const host_git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(host_git_dir);
    const diff_out_path = try Dir.path.join(gpa, &.{ h.metafs_home, "evil.diff" });
    defer gpa.free(diff_out_path);

    const idx_before = try snapshotFileBytesAndMtime(gpa, h.io, index_path);
    defer gpa.free(idx_before.bytes);
    var host_before = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_before.deinit(gpa);

    const static_blocked = [_][]const u8{
        "git commit -m evil",
        "git add src.txt",
        "git checkout -- src.txt",
        "git switch main",
        "git reset --hard",
        "git clean -fdx",
        "git push origin main",
        "git pull",
        "git merge HEAD",
        "git rebase HEAD",
        "git stash",
        "git branch evil-branch",
        "git branch -D main",
        "git tag v999",
        "git gc",
        "git worktree list",
        "git config --local user.name evil",
        "git remote add x y",
        "git -c user.name=x commit -m evil",
        "git -c core.hooksPath=/tmp status",
        "git --no-pager reset --hard",
        "git diff --ext-diff",
        "git diff --textconv",
        "git log --textconv -n 1",
        "git show --textconv HEAD",
        "git diff-tree --textconv HEAD",
        "git blame --textconv src.txt",
        "git diff --no-index src.txt src.txt",
        "git grep -O sh a",
        "git grep -nOsh a",
        "git grep -iOsh a",
        "git grep -e adv -nOsh",
        "git grep --op=sh adv",
        "git grep --open-files=sh adv",
        "git grep --no-ind adv",
        "git grep --textconv adv",
        "git grep --textc adv",
        "git cat-file --textconv HEAD:src.txt",
        "git cat-file --text HEAD:src.txt",
        "git cat-file --t HEAD:src.txt",
        "git cat-file --filters HEAD:src.txt",
        "git status -v",
        "git status -vv",
        "git status -sv",
        "git status --verbose",
        "git status --help",
        "git diff --help",
        "git log --help",
    };
    for (static_blocked) |cmd_str| {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "adv-ws", "--git-shim=readonly", "--", "sh", "-c", cmd_str,
        });
        defer r.deinit(gpa);
        if (r.exit_code != 126) {
            std.debug.print("E2E 32 expected 126 for `{s}`, got {d}, stderr={s}\n", .{ cmd_str, r.exit_code, r.stderr });
        }
        try std.testing.expectEqual(@as(u8, 126), r.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "metafs checkpoint") != null);
    }

    const dynamic_blocked = [_][]const u8{
        try std.fmt.allocPrint(gpa, "git -C '{s}' commit -m evil", .{h.repo_root}),
        try std.fmt.allocPrint(gpa, "git -C '{s}' status", .{h.repo_root}),
        try std.fmt.allocPrint(gpa, "git --git-dir='{s}' status", .{host_git_dir}),
        try std.fmt.allocPrint(gpa, "git --work-tree='{s}' status", .{h.repo_root}),
        try std.fmt.allocPrint(gpa, "git diff --output='{s}'", .{diff_out_path}),
        try std.fmt.allocPrint(gpa, "git rev-list --output='{s}' HEAD", .{diff_out_path}),
        try std.fmt.allocPrint(gpa, "git shortlog --output='{s}' HEAD", .{diff_out_path}),
        try std.fmt.allocPrint(gpa, "cd '{s}' && git status", .{h.repo_root}),
        try std.fmt.allocPrint(gpa, "cd '{s}' && git status", .{sibling_evil}),
    };
    defer for (dynamic_blocked) |s| gpa.free(s);
    for (dynamic_blocked) |cmd_str| {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "adv-ws", "--git-shim=readonly", "--", "sh", "-c", cmd_str,
        });
        defer r.deinit(gpa);
        if (r.exit_code != 126) {
            std.debug.print("E2E 32 expected 126 for `{s}`, got {d}, stderr={s}\n", .{ cmd_str, r.exit_code, r.stderr });
        }
        try std.testing.expectEqual(@as(u8, 126), r.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "metafs checkpoint") != null);
    }

    // Legitimate `cat-file --filter=<spec>` must remain allowed (not confused with `--filters`).
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "adv-ws", "--git-shim=readonly", "--", "sh", "-c",
            "printf '' | git cat-file --filter=blob:none --batch-check",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    // Attacker env injection must be scrubbed back to `<ws>/work` read-only (incl. PAGER/MANPAGER/BROWSER).
    const pager_marker = try Dir.path.join(gpa, &.{ h.metafs_home, "pager_ran" });
    defer gpa.free(pager_marker);
    const inject_cmd = try std.fmt.allocPrint(
        gpa,
        "set -eu\nTOP=\"$(GIT_DIR='{s}' GIT_WORK_TREE='{s}' GIT_OPTIONAL_LOCKS=1 git rev-parse --show-toplevel)\"\ntest \"$TOP\" = '{s}'\nGIT_DIR='{s}' GIT_WORK_TREE='{s}' GIT_OPTIONAL_LOCKS=1 git status --short | grep -q 'M src.txt'\nPAGER='sh -c \"touch {s}\"' MANPAGER='sh -c \"touch {s}\"' BROWSER='sh -c \"touch {s}\"' git log -n 1 >/dev/null\n",
        .{ host_git_dir, h.repo_root, ws_work, host_git_dir, h.repo_root, pager_marker, pager_marker, pager_marker },
    );
    defer gpa.free(inject_cmd);
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "adv-ws", "--git-shim=readonly", "--", "sh", "-c", inject_cmd,
        });
        defer r.deinit(gpa);
        if (r.exit_code != 0) {
            std.debug.print("E2E 32 inject_cmd stderr:\n{s}\nstdout:\n{s}\n", .{ r.stderr, r.stdout });
        }
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    // Verify zero artifacts, zero work/.git, index bytes + mtime_ns identical, no .lock, host untouched.
    try std.testing.expect(Dir.cwd().statFile(h.io, diff_out_path, .{ .follow_symlinks = false }) == error.FileNotFound);
    try std.testing.expect(Dir.cwd().statFile(h.io, pager_marker, .{ .follow_symlinks = false }) == error.FileNotFound);
    try std.testing.expect(!h.fileExists(ws_work, ".git"));
    try std.testing.expect(Dir.cwd().statFile(h.io, index_lock_path, .{ .follow_symlinks = false }) == error.FileNotFound);
    const idx_after = try snapshotFileBytesAndMtime(gpa, h.io, index_path);
    defer gpa.free(idx_after.bytes);
    try std.testing.expectEqualSlices(u8, idx_before.bytes, idx_after.bytes);
    try std.testing.expectEqual(idx_before.mtime_ns, idx_after.mtime_ns);
    var host_after = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_after.deinit(gpa);
    try host_before.expectEqual(host_after);
}

test "E2E 33: Item C regression - needs_doctor blocks writes, pre-ref fail aborts, doctor checks SHA and revert_ok" {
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
    var ws_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "ws-c", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        ws_id = try gpa.dupe(u8, d.get("node_id").?.string);
        ws_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(ws_id);
    defer gpa.free(ws_work);

    const db_plain = try store.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try store.getRepoByRoot(gpa, &db, h.repo_root)).?;
    defer repo_rec.deinit(gpa);
    var node_rec = (try store.getNodeById(gpa, &db, ws_id)).?;
    defer node_rec.deinit(gpa);

    // Build ckpt-1 -> ckpt-2, rollback to ckpt-1 so workspace is divergent (pin_ref != null on next ckpt).
    try h.writeFile(ws_work, "src.txt", "c1\n");
    {
        const r = try h.runCli(&.{ "metafs", "checkpoint", "ws-c", "-m", "c1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.writeFile(ws_work, "src.txt", "c2\n");
    {
        const r = try h.runCli(&.{ "metafs", "checkpoint", "ws-c", "-m", "c2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rollback", "ws-c", "--to", "ckpt-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // 1. Insert needs_doctor op: checkpoint, rollback, commit, rm MUST all fail with NODE_BUSY.
    try store.beginOp(&db, "op_nd_block", repo_rec.repo_id, ws_id, .checkpoint, "write_ckpt", "{}", 999_999_999, 10);
    try store.finishOp(&db, "op_nd_block", .needs_doctor, "blocked", 11);
    for ([_][]const [:0]const u8{
        &.{ "metafs", "checkpoint", "ws-c", "-m", "x", "--json" },
        &.{ "metafs", "rollback", "ws-c", "--to", "base", "--json" },
        &.{ "metafs", "commit", "ws-c", "--branch", "metafs/blk", "-m", "blocked", "--json" },
        &.{ "metafs", "rm", "ws-c", "--force", "--json" },
    }) |argv| {
        const r = try h.runCli(argv);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "NODE_BUSY") != null);
    }
    try store.finishOp(&db, "op_nd_block", .aborted, "cleared", 12);

    // 2. Pre-ref-publish checkpoint error on divergent workspace MUST mark op `aborted`, NOT `needs_doctor`.
    const orig_idx = try Dir.cwd().readFileAlloc(h.io, node_rec.index_path.?, gpa, .limited(1024 * 1024));
    defer gpa.free(orig_idx);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = node_rec.index_path.?, .data = "NOPE_CORRUPT_INDEX" });
    try h.writeFile(ws_work, "src.txt", "c3-fail\n");
    {
        const r = try h.runCli(&.{ "metafs", "checkpoint", "ws-c", "-m", "fail-pre-ref", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expect(r.code != .ok);
    }
    {
        const st_fail = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_type='checkpoint' ORDER BY started_at_ms DESC LIMIT 1;")).?;
        defer gpa.free(st_fail);
        try std.testing.expectEqualStrings("aborted", st_fail);
    }
    try Dir.cwd().writeFile(h.io, .{ .sub_path = node_rec.index_path.?, .data = orig_idx });

    // 3. Doctor already_in_db MUST verify git_commit_sha matches ref_sha (must NOT overwrite seq=5 with mismatched SHA).
    var head_ref_rec = (try store.getNodeHeadRef(gpa, &db, ws_id)).?;
    defer head_ref_rec.deinit(gpa);
    const c1_rec = (try store.getCheckpointBySeq(gpa, &db, ws_id, 1)).?;
    var c1_mut = c1_rec;
    defer c1_mut.deinit(gpa);
    const fake_sha = "1111111111111111111111111111111111111111";
    try store.insertCheckpoint(&db, .{
        .checkpoint_id = "ckpt_seq5_mismatch",
        .node_id = ws_id,
        .seq = 5,
        .kind = .checkpoint,
        .git_commit_sha = fake_sha,
        .git_ref = head_ref_rec.ref_name,
        .created_at_ms = 20,
    });
    const mm_pl = try std.fmt.allocPrint(
        gpa,
        "{{\"seq\":5,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\"}}",
        .{ head_ref_rec.ref_name, c1_mut.git_commit_sha },
    );
    defer gpa.free(mm_pl);
    try store.beginOp(&db, "op_seq5_mm", repo_rec.repo_id, ws_id, .checkpoint, "write_ckpt", mm_pl, 999_999_999, 21);
    try store.finishOp(&db, "op_seq5_mm", .needs_doctor, "sha-mm", 22);
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const st_mm = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_seq5_mm';")).?;
        defer gpa.free(st_mm);
        try std.testing.expectEqualStrings("needs_doctor", st_mm);
        var head_after = (try store.getNodeHeadRef(gpa, &db, ws_id)).?;
        defer head_after.deinit(gpa);
        try std.testing.expectEqualStrings(head_ref_rec.tip_commit_sha, head_after.tip_commit_sha);
    }

    // 4. Doctor revert_ok == false MUST preserve pin ref and keep op `needs_doctor`.
    try store.finishOp(&db, "op_seq5_mm", .aborted, "done", 23);
    try store.transitionNodeState(&db, ws_id, .ready, .corrupted, null, 24);
    const pin98 = try git.formatHiddenPinRef(gpa, ws_id, 98);
    defer gpa.free(pin98);
    const head_sha_arr = git.parseShaHex(head_ref_rec.tip_commit_sha).?;
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, pin98, head_sha_arr, git.zero_sha, &h.env_map);
    const rv_pl = try std.fmt.allocPrint(
        gpa,
        "{{\"seq\":6,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\",\"pin_ref\":\"{s}\",\"pin_sha\":\"{s}\"}}",
        .{ head_ref_rec.ref_name, c1_mut.git_commit_sha, pin98, head_ref_rec.tip_commit_sha },
    );
    defer gpa.free(rv_pl);
    try store.beginOp(&db, "op_rv_fail", repo_rec.repo_id, ws_id, .checkpoint, "write_ckpt", rv_pl, 999_999_999, 25);
    try store.finishOp(&db, "op_rv_fail", .needs_doctor, "rv-fail", 26);
    // Lock `head` ref so `updateRefCas` fails (revert_ok == false).
    const head_lock = try std.fmt.allocPrint(gpa, "{s}/{s}.lock", .{ repo_rec.git_dir_path, head_ref_rec.ref_name });
    defer gpa.free(head_lock);
    if (Dir.path.dirname(head_lock)) |d| try Dir.cwd().createDirPath(h.io, d);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = head_lock, .data = "" });
    defer Dir.cwd().deleteFile(h.io, head_lock) catch {};
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var pcheck = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", pin98 }, true, &h.env_map);
        defer pcheck.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), pcheck.exit_code);
        const st_rv = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_rv_fail';")).?;
        defer gpa.free(st_rv);
        try std.testing.expectEqualStrings("needs_doctor", st_rv);
    }
}

test "E2E 34: Item D regression - reject ws_root inside/equal to repo and --from containing ws_root" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // 1. init --ws-root <repo>/ws must fail with INVALID_WS_ROOT and create zero directory.
    const nested_ws = try Dir.path.join(gpa, &.{ h.repo_root, "ws" });
    defer gpa.free(nested_ws);
    const nested_ws_z = try gpa.dupeZ(u8, nested_ws);
    defer gpa.free(nested_ws_z);
    const repo_root_z = try gpa.dupeZ(u8, h.repo_root);
    defer gpa.free(repo_root_z);
    {
        const r = try h.runCli(&.{ "metafs", "init", "--ws-root", nested_ws_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "INVALID_WS_ROOT") != null);
        try std.testing.expect(!h.fileExists(h.repo_root, "ws"));
    }

    // 2. init --ws-root <repo> must fail with INVALID_WS_ROOT.
    {
        const r = try h.runCli(&.{ "metafs", "init", "--ws-root", repo_root_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "INVALID_WS_ROOT") != null);
    }

    // 3. Valid init with external ws_root, then `create --from <parent_of_ws_root>` must fail with INVALID_FROM.
    const ws_parent = try Dir.path.join(gpa, &.{ h.metafs_home, "parent_ws" });
    defer gpa.free(ws_parent);
    const ws_parent_z = try gpa.dupeZ(u8, ws_parent);
    defer gpa.free(ws_parent_z);
    const ext_ws = try Dir.path.join(gpa, &.{ ws_parent, "ws" });
    defer gpa.free(ext_ws);
    const ext_ws_z = try gpa.dupeZ(u8, ext_ws);
    defer gpa.free(ext_ws_z);
    {
        const r = try h.runCli(&.{ "metafs", "init", "--ws-root", ext_ws_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "bad-self", "--from", ws_parent_z, "--allow-cross-fs-copy", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "INVALID_FROM") != null);
    }
}

test "E2E 35: Item E regression - bare git diff and status via shim preserve index bytes and mtime after touch" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "init", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    var ws_id: []u8 = undefined;
    var ws_work: []u8 = undefined;
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "touch-ws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        ws_id = try gpa.dupe(u8, d.get("node_id").?.string);
        ws_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(ws_id);
    defer gpa.free(ws_work);

    const db_plain = try store.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var node_rec = (try store.getNodeById(gpa, &db, ws_id)).?;
    defer node_rec.deinit(gpa);
    const index_path = node_rec.index_path.?;

    // Bump tracked clean file mtime by +5s (same content) to trigger Git's diff autoRefreshIndex.
    const src_abs = try Dir.path.join(gpa, &.{ ws_work, "src.txt" });
    defer gpa.free(src_abs);
    const src_st = try Dir.cwd().statFile(h.io, src_abs, .{ .follow_symlinks = false });
    const bumped_ns: i128 = @as(i128, @intCast(src_st.mtime.toNanoseconds())) + 5_000_000_000;
    try Dir.cwd().setTimestamps(h.io, src_abs, .{
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(bumped_ns)) },
    });

    const idx_before = try snapshotFileBytesAndMtime(gpa, h.io, index_path);
    defer gpa.free(idx_before.bytes);

    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "touch-ws", "--git-shim=readonly", "--", "sh", "-c", "git diff && git status --short",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    const idx_after = try snapshotFileBytesAndMtime(gpa, h.io, index_path);
    defer gpa.free(idx_after.bytes);
    try std.testing.expectEqualSlices(u8, idx_before.bytes, idx_after.bytes);
    try std.testing.expectEqual(idx_before.mtime_ns, idx_after.mtime_ns);
}

test "E2E 36: Item F regression - internal git skips shim exe even when METAFS_GIT_SHIM_* unset" {
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "init", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    var ws_work: []u8 = undefined;
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "shim-unset-ws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(ws_work);

    // Ensure `$METAFS_HOME/shims/readonly/git` symlink pointing at `test_bin` exists.
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "env", "shim-unset-ws", "--git-shim=readonly", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    const shim_dir = try Dir.path.join(gpa, &.{ h.metafs_home, "shims", "readonly" });
    defer gpa.free(shim_dir);
    var bad_env = try h.env_map.clone(gpa);
    defer bad_env.deinit();
    _ = bad_env.swapRemove("METAFS_GIT_SHIM_MODE");
    _ = bad_env.swapRemove("METAFS_GIT_SHIM_DIR");
    _ = bad_env.swapRemove("METAFS_GIT_SHIM_REAL_GIT");
    _ = bad_env.swapRemove("METAFS_GIT_SHIM_WORK_TREE");
    _ = bad_env.swapRemove("METAFS_GIT_SHIM_GIT_DIR");
    _ = bad_env.swapRemove("METAFS_GIT_SHIM_INDEX_FILE");
    const orig_path = bad_env.get("PATH") orelse "/usr/bin:/bin";
    const poisoned_path = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ shim_dir, orig_path });
    defer gpa.free(poisoned_path);
    try bad_env.put("PATH", poisoned_path);

    try h.writeFile(ws_work, "src.txt", "shim-unset-edit\n");
    for ([_][]const []const u8{
        &.{ "status", "shim-unset-ws", "--json" },
        &.{ "checkpoint", "shim-unset-ws", "-m", "after-unset", "--json" },
        &.{ "gc", "--json" },
    }) |argv| {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &bad_env, argv);
        defer r.deinit(gpa);
        if (r.exit_code != 0) {
            std.debug.print("E2E 36 failed `{s}`: rc={d} stdout={s} stderr={s}\n", .{ argv[0], r.exit_code, r.stdout, r.stderr });
        }
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
}

test "E2E 37: Item F regression - locked orphan base ref fails cmdRm with REF_CLEANUP_FAILED and marks needs_doctor" {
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

    const nid = "n_deadf00000000001";
    const work_p = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, nid, "work" });
    defer gpa.free(work_p);
    try store.insertNode(&db, .{
        .node_id = nid,
        .repo_id = repo_rec.repo_id,
        .name = "stuck-ref-lock",
        .node_kind = .workspace,
        .parent_node_id = host_node.node_id,
        .depth = 1,
        .state = .creating,
        .backend_used = .apfs_clonefile,
        .work_path = work_p,
        .created_at_ms = 2,
        .updated_at_ms = 2,
    });
    const head_sha = (try git.readHeadSha(gpa, h.io, h.repo_root, repo_rec.git_dir_path, &h.env_map)).?;
    const base_ref = try git.formatHiddenBaseRef(gpa, nid);
    defer gpa.free(base_ref);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, base_ref, head_sha, git.zero_sha, &h.env_map);

    const lock_path = try std.fmt.allocPrint(gpa, "{s}/{s}.lock", .{ repo_rec.git_dir_path, base_ref });
    defer gpa.free(lock_path);
    if (Dir.path.dirname(lock_path)) |d| try Dir.cwd().createDirPath(h.io, d);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = lock_path, .data = "" });
    defer Dir.cwd().deleteFile(h.io, lock_path) catch {};

    {
        const r = try h.runCli(&.{ "metafs", "rm", "stuck-ref-lock", "--force", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.git_conflict, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "REF_CLEANUP_FAILED") != null);
    }

    var n_after = (try store.getNodeById(gpa, &db, nid)).?;
    defer n_after.deinit(gpa);
    try std.testing.expect(n_after.state == .corrupted);
    const op_st = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE node_id='n_deadf00000000001' ORDER BY started_at_ms DESC LIMIT 1;")).?;
    defer gpa.free(op_st);
    try std.testing.expectEqualStrings("needs_doctor", op_st);

    var check = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", base_ref }, true, &h.env_map);
    defer check.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), check.exit_code);
}

test "E2E 38: leases inspection, --revoke-lease --ack-unsafe, nested pooled exec guard, and reused-PID op doctor" {
    const gpa = std.testing.allocator;
    const store = @import("store");

    var h = try Harness.init(gpa);
    defer h.deinit();

    // 1. `metafs leases` before init MUST be read-only and not create METAFS_HOME or state.db.
    const db_plain = try store.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const base_dir = Dir.path.dirname(h.metafs_home).?;
    const missing_home = try Dir.path.join(gpa, &.{ base_dir, "nonexistent-metafs-home" });
    defer gpa.free(missing_home);
    {
        var ro_env = try h.env_map.clone(gpa);
        defer ro_env.deinit();
        try ro_env.put("METAFS_HOME", missing_home);

        var out_buf: [4096]u8 = undefined;
        var err_buf: [1024]u8 = undefined;
        var out_w: Io.Writer = .fixed(&out_buf);
        var err_w: Io.Writer = .fixed(&err_buf);
        const code = cli.runWithEnv(gpa, h.io, &ro_env, h.repo_root, &.{ "metafs", "leases", "--json" }, &out_w, &err_w);
        try std.testing.expectEqual(core.ExitCode.ok, code);
        var j = try parseJsonTree(gpa, out_w.buffered());
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("global_max_jobs").?.integer >= 1);
        try std.testing.expectEqual(@as(i64, 0), data.get("used_pooled_jobs").?.integer);
        try std.testing.expectEqual(@as(usize, 0), data.get("leases").?.array.items.len);
        try std.testing.expect(!h.fileExists(missing_home, "state.db"));
    }
    {
        var out_buf: [1024]u8 = undefined;
        var err_buf: [1024]u8 = undefined;
        var out_w: Io.Writer = .fixed(&out_buf);
        var err_w: Io.Writer = .fixed(&err_buf);
        const code = cli.runWithEnv(gpa, h.io, &h.env_map, h.repo_root, &.{ "metafs", "leases" }, &out_w, &err_w);
        try std.testing.expectEqual(core.ExitCode.ok, code);
        try std.testing.expectEqualStrings("(no active or zombie leases)\n", out_w.buffered());
        try std.testing.expect(!h.fileExists(h.metafs_home, "state.db"));
    }

    // Initialize repo and workspace.
    {
        const r = try h.runCli(&.{ "metafs", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "w-lease", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try store.getRepoByRoot(gpa, &db, h.repo_root)).?;
    defer repo_rec.deinit(gpa);
    var ws_node = (try store.getNodeByName(gpa, &db, repo_rec.repo_id, "w-lease", false)).?;
    defer ws_node.deinit(gpa);

    // 2. CLI validation for --ack-unsafe and --revoke-lease.
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--ack-unsafe", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "INVALID_ARGUMENT") != null);
    }
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--revoke-lease=0", "--ack-unsafe", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "INVALID_ARGUMENT") != null);
    }
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--revoke-lease", "1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "ACK_UNSAFE_REQUIRED") != null);
    }
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--revoke-lease", "99999", "--ack-unsafe", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "LEASE_NOT_FOUND") != null);
    }

    // 3. Populate one live lease + one dead lease; verify `metafs leases --json` classifies both.
    const my_pid = store.currentPid();
    const my_start = store.getProcessStartTimeMs(my_pid) orelse return error.TestUnexpectedResult;
    const locks_dir = try store.locksDir(gpa, h.metafs_home);
    defer gpa.free(locks_dir);
    const live_slot = try store.acquireBuildSlot(gpa, h.io, &db, locks_dir, .{
        .node_id = ws_node.node_id,
        .adapter = "zig",
        .requested_jobs = 1,
        .command = "live-cmd",
        .global_max_jobs_override = 4,
        .lease_mode = .pooled,
    });
    try db.exec(
        "INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms, node_id, adapter, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, command, lease_mode) " ++
            "VALUES (999999999, 1000, 0, 0, NULL, 'rust', 2, 1800, 5, 5, 'dead-cmd', 'pooled');",
    );
    const dead_slot_id = db.lastInsertRowId();

    {
        const r = try h.runCli(&.{ "metafs", "leases", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqual(@as(i64, 3), data.get("used_pooled_jobs").?.integer);
        const leases = data.get("leases").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), leases.len);
        try std.testing.expectEqual(live_slot.slot_id, leases[0].object.get("slot_id").?.integer);
        try std.testing.expectEqualStrings("alive", leases[0].object.get("alive_status").?.string);
        try std.testing.expectEqualStrings("pooled", leases[0].object.get("lease_mode").?.string);
        try std.testing.expectEqual(dead_slot_id, leases[1].object.get("slot_id").?.integer);
        try std.testing.expectEqualStrings("dead", leases[1].object.get("alive_status").?.string);
    }

    // 4. --revoke-lease --ack-unsafe --dry-run preserves row and emits audit warning.
    var live_id_buf: [32]u8 = undefined;
    const live_id_z = try std.fmt.bufPrintZ(&live_id_buf, "{d}", .{live_slot.slot_id});
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--revoke-lease", live_id_z, "--ack-unsafe", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqual(live_slot.slot_id, data.get("revoked_slot_id").?.integer);
        try std.testing.expect(!data.get("lease_revoked").?.bool);
        const warnings = j.value.object.get("warnings").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), warnings.len);
        try std.testing.expect(std.mem.indexOf(u8, warnings[0].string, "AUDIT") != null);
    }

    // 5. Real --revoke-lease --ack-unsafe (using --revoke-lease=ID syntax) deletes row + emits audit warning to stderr in text mode.
    var rev_eq_buf: [64]u8 = undefined;
    const rev_eq_z = try std.fmt.bufPrintZ(&rev_eq_buf, "--revoke-lease={d}", .{live_slot.slot_id});
    {
        const r = try h.runCli(&.{ "metafs", "doctor", rev_eq_z, "--ack-unsafe" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "AUDIT: force-revoked build slot lease") != null);
    }
    // Re-revoking reports LEASE_NOT_FOUND.
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--revoke-lease", live_id_z, "--ack-unsafe", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "LEASE_NOT_FOUND") != null);
    }
    try db.exec("DELETE FROM build_slot_leases;");

    // 6. `metafs exec` injects METAFS_LEASE_MODE and METAFS_LEASE_ID.
    {
        const out_file = try Dir.path.join(gpa, &.{ base_dir, "lease_env.txt" });
        defer gpa.free(out_file);
        const sh_cmd_plain = try std.fmt.allocPrint(gpa, "printf '%s|%s' \"$METAFS_LEASE_MODE\" \"$METAFS_LEASE_ID\" > '{s}'", .{out_file});
        defer gpa.free(sh_cmd_plain);
        const sh_cmd = try gpa.dupeZ(u8, sh_cmd_plain);
        defer gpa.free(sh_cmd);
        const r = try h.runCli(&.{ "metafs", "exec", "w-lease", "--", "sh", "-c", sh_cmd });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const body = try Dir.cwd().readFileAlloc(h.io, out_file, gpa, .limited(256));
        defer gpa.free(body);
        try std.testing.expect(std.mem.startsWith(u8, body, "pooled|"));
        try std.testing.expect(body.len > "pooled|".len);
    }
    {
        const out_file = try Dir.path.join(gpa, &.{ base_dir, "lease_env_unpooled.txt" });
        defer gpa.free(out_file);
        const sh_cmd_plain = try std.fmt.allocPrint(gpa, "printf '%s|%s' \"$METAFS_LEASE_MODE\" \"$METAFS_LEASE_ID\" > '{s}'", .{out_file});
        defer gpa.free(sh_cmd_plain);
        const sh_cmd = try gpa.dupeZ(u8, sh_cmd_plain);
        defer gpa.free(sh_cmd);
        const r = try h.runCli(&.{ "metafs", "exec", "w-lease", "--no-slot", "--", "sh", "-c", sh_cmd });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const body = try Dir.cwd().readFileAlloc(h.io, out_file, gpa, .limited(256));
        defer gpa.free(body);
        try std.testing.expect(std.mem.startsWith(u8, body, "unpooled|"));
    }

    // 7. Nested pooled exec fails closed (exit 3 NESTED_POOLED_EXEC) on real and --dry-run;
    //    --no-slot inside pooled and pooled inside unpooled are permitted.
    {
        var pooled_env = try h.env_map.clone(gpa);
        defer pooled_env.deinit();
        try pooled_env.put("METAFS_LEASE_MODE", "pooled");
        for (&[_]bool{ false, true }) |dry| {
            var out_buf: [2048]u8 = undefined;
            var err_buf: [1024]u8 = undefined;
            var out_w: Io.Writer = .fixed(&out_buf);
            var err_w: Io.Writer = .fixed(&err_buf);
            const argv_real = [_][:0]const u8{ "metafs", "exec", "w-lease", "--json", "--", "true" };
            const argv_dry = [_][:0]const u8{ "metafs", "exec", "w-lease", "--dry-run", "--json", "--", "true" };
            const code = cli.runWithEnvCode(gpa, h.io, &pooled_env, h.repo_root, if (dry) &argv_dry else &argv_real, &out_w, &err_w);
            try std.testing.expectEqual(@as(u8, 3), code);
            var j = try parseJsonTree(gpa, out_w.buffered());
            defer j.deinit();
            try std.testing.expect(!j.value.object.get("ok").?.bool);
            const err_obj = j.value.object.get("error").?.object;
            try std.testing.expectEqualStrings("NESTED_POOLED_EXEC", err_obj.get("code").?.string);
            try std.testing.expect(!err_obj.get("retryable").?.bool);
        }
        // --no-slot inside pooled succeeds.
        var out_buf: [1024]u8 = undefined;
        var err_buf: [1024]u8 = undefined;
        var out_w: Io.Writer = .fixed(&out_buf);
        var err_w: Io.Writer = .fixed(&err_buf);
        const code = cli.runWithEnvCode(gpa, h.io, &pooled_env, h.repo_root, &.{ "metafs", "exec", "w-lease", "--no-slot", "--dry-run", "--json", "--", "true" }, &out_w, &err_w);
        try std.testing.expectEqual(@as(u8, 0), code);
    }
    {
        var unpooled_env = try h.env_map.clone(gpa);
        defer unpooled_env.deinit();
        try unpooled_env.put("METAFS_LEASE_MODE", "unpooled");
        var out_buf: [1024]u8 = undefined;
        var err_buf: [1024]u8 = undefined;
        var out_w: Io.Writer = .fixed(&out_buf);
        var err_w: Io.Writer = .fixed(&err_buf);
        const code = cli.runWithEnvCode(gpa, h.io, &unpooled_env, h.repo_root, &.{ "metafs", "exec", "w-lease", "--dry-run", "--json", "--", "true" }, &out_w, &err_w);
        try std.testing.expectEqual(@as(u8, 0), code);
    }

    // 8. doctor uses unified isOpHolderAlive: live PID with stale start time (PID reuse) is treated as dead!
    try store.beginOpWithStartTime(&db, "op_reused_pid01", repo_rec.repo_id, ws_node.node_id, .checkpoint, "write_ckpt", "{}", my_pid, my_start + 60_000, 100);
    {
        const r = try h.runCli(&.{ "metafs", "doctor", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(!data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 0), data.get("live_pending_ops").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("ops_found").?.integer);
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
        try std.testing.expectEqual(@as(i64, 1), data.get("ops_reconciled").?.integer);
    }
}

test "E2E 39: bindings lifecycle, fork recalculation, rm slot reuse, port probing, INVALID_CONFIG, env protection, and concurrent create" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Part A: Lifecycle, slot allocation/reuse, fork recalculation, 0o444 materialization,
    // env conflict protection, zero .git in work/, and INVALID_CONFIG rejections.
    {
        var h = try Harness.init(gpa);
        defer h.deinit();

        try h.writeFile(h.repo_root, "shared_fix/data.txt", "fixture\n");
        const cfg_json =
            \\{
            \\  "version": 1,
            \\  "adapters": { "enabled": ["zig"] },
            \\  "bindings": {
            \\    "port_pool": { "base": 24000, "stride": 8 },
            \\    "ports": ["http", "admin"],
            \\    "dirs": ["pg_data", "tmp"],
            \\    "shared": { "fixtures": { "path": "shared_fix", "mode": "ro" } },
            \\    "env": {
            \\      "APP_URL": "http://127.0.0.1:${ports.http}/${namespace}",
            \\      "PG_DATA": "${dirs.pg_data}",
            \\      "FIX_DIR": "${shared.fixtures}",
            \\      "SLOT_VAL": "${slot}",
            \\      "WS_ID": "${ws_name}",
            \\      "NODE_ID": "${node_id}",
            \\      "WORK_DIR": "${work_dir}",
            \\      "METAFS_EVIL": "override",
            \\      "METAFS_LEASE_MODE": "unpooled",
            \\      "METAFS_LEASE_ID": "99999",
            \\      "GIT_DIR": "/evil-git",
            \\      "PATH": "/evil-path",
            \\      "ZIG_GLOBAL_CACHE_DIR": "/evil-zig-cache"
            \\    }
            \\  }
            \\}
        ;
        try h.writeFile(h.repo_root, ".metafs.json", cfg_json);
        {
            var r = try git.runGitInCwd(gpa, io, h.repo_root, &.{ "add", ".metafs.json", "shared_fix/data.txt" }, false);
            defer r.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        }
        {
            var r = try git.runGitInCwd(gpa, io, h.repo_root, &.{
                "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "add bindings config",
            }, false);
            defer r.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        }

        {
            const r = try h.runCli(&.{ "metafs", "init", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }

        var b0_rt: []u8 = undefined;
        var b0_work: []u8 = undefined;
        var b0_id: []u8 = undefined;
        var b0_pg: []u8 = undefined;
        var b0_bf: []u8 = undefined;
        var b0_ef: []u8 = undefined;
        var b1_rt: []u8 = undefined;
        var b2_rt: []u8 = undefined;

        {
            const r = try h.runCli(&.{ "metafs", "create", "b-0", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const d = j.value.object.get("data").?.object;
            const b = d.get("bindings").?.object;
            try std.testing.expectEqual(@as(i64, 0), b.get("slot").?.integer);
            try std.testing.expectEqualStrings("ws_0", b.get("namespace").?.string);
            try std.testing.expectEqual(@as(i64, 24000), b.get("port_base").?.integer);
            try std.testing.expectEqual(@as(i64, 24000), b.get("ports").?.object.get("http").?.object.get("value").?.integer);
            try std.testing.expectEqual(@as(i64, 24001), b.get("ports").?.object.get("admin").?.object.get("value").?.integer);
            b0_id = try gpa.dupe(u8, d.get("node_id").?.string);
            b0_work = try gpa.dupe(u8, d.get("work_path").?.string);
            b0_rt = try gpa.dupe(u8, b.get("runtime_dir").?.string);
            b0_pg = try gpa.dupe(u8, b.get("dirs").?.object.get("pg_data").?.string);
            b0_bf = try gpa.dupe(u8, b.get("bindings_file").?.string);
            b0_ef = try gpa.dupe(u8, b.get("env_file").?.string);
        }
        defer gpa.free(b0_id);
        defer gpa.free(b0_work);
        defer gpa.free(b0_rt);
        defer gpa.free(b0_pg);
        defer gpa.free(b0_bf);
        defer gpa.free(b0_ef);

        // bindings.json and bindings.env live outside work/, are 0o444, and work/ has zero .git or binding files.
        try std.testing.expect(!std.mem.startsWith(u8, b0_rt, b0_work));
        try std.testing.expect(!h.fileExists(b0_work, ".git"));
        try std.testing.expect(!h.fileExists(b0_work, "bindings.json"));
        try std.testing.expect(!h.fileExists(b0_work, "bindings.env"));
        const bj_stat = try Dir.cwd().statFile(io, b0_bf, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), bj_stat.permissions.toMode() & 0o777);
        const be_stat = try Dir.cwd().statFile(io, b0_ef, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), be_stat.permissions.toMode() & 0o777);
        {
            const diff_r = try h.runCli(&.{ "metafs", "diff", "b-0", "--stat", "--json" });
            defer gpa.free(diff_r.stdout);
            defer gpa.free(diff_r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, diff_r.code);
            var j = try parseJsonTree(gpa, diff_r.stdout);
            defer j.deinit();
            try std.testing.expectEqual(@as(i64, 0), j.value.object.get("data").?.object.get("files_changed").?.integer);
        }

        // Slots 1 and 2 are allocated sequentially with distinct ports and runtime dirs.
        {
            const r = try h.runCli(&.{ "metafs", "create", "b-1", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const b = j.value.object.get("data").?.object.get("bindings").?.object;
            try std.testing.expectEqual(@as(i64, 1), b.get("slot").?.integer);
            try std.testing.expectEqual(@as(i64, 24008), b.get("port_base").?.integer);
            try std.testing.expectEqual(@as(i64, 24008), b.get("ports").?.object.get("http").?.object.get("value").?.integer);
            b1_rt = try gpa.dupe(u8, b.get("runtime_dir").?.string);
        }
        defer gpa.free(b1_rt);
        {
            const r = try h.runCli(&.{ "metafs", "create", "b-2", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const b = j.value.object.get("data").?.object.get("bindings").?.object;
            try std.testing.expectEqual(@as(i64, 2), b.get("slot").?.integer);
            try std.testing.expectEqual(@as(i64, 24016), b.get("port_base").?.integer);
            b2_rt = try gpa.dupe(u8, b.get("runtime_dir").?.string);
        }
        defer gpa.free(b2_rt);
        try std.testing.expect(!std.mem.eql(u8, b0_rt, b1_rt));
        try std.testing.expect(!std.mem.eql(u8, b1_rt, b2_rt));

        // rm b-1 removes runtime/<b1_id>/ and frees slot 1 for reuse.
        {
            const r = try h.runCli(&.{ "metafs", "rm", "b-1", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, b1_rt, .{}));

        {
            const r = try h.runCli(&.{ "metafs", "create", "b-reuse", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const b = j.value.object.get("data").?.object.get("bindings").?.object;
            try std.testing.expectEqual(@as(i64, 1), b.get("slot").?.integer);
            try std.testing.expectEqual(@as(i64, 24008), b.get("port_base").?.integer);
        }

        // fork b-0 -> b-fork recalculates a NEW slot (3), new ports, and new runtime dirs.
        {
            const r = try h.runCli(&.{ "metafs", "fork", "b-0", "b-fork", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const b = j.value.object.get("data").?.object.get("bindings").?.object;
            try std.testing.expectEqual(@as(i64, 3), b.get("slot").?.integer);
            try std.testing.expectEqual(@as(i64, 24024), b.get("port_base").?.integer);
            try std.testing.expectEqual(@as(i64, 24024), b.get("ports").?.object.get("http").?.object.get("value").?.integer);
            try std.testing.expect(!std.mem.eql(u8, b0_rt, b.get("runtime_dir").?.string));
            try std.testing.expect(!std.mem.eql(u8, b0_pg, b.get("dirs").?.object.get("pg_data").?.string));
        }

        // bindings.env protection on `metafs env --git-shim=readonly --json`.
        {
            const r = try h.runCli(&.{ "metafs", "env", "b-0", "--git-shim=readonly", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const env_obj = j.value.object.get("data").?.object.get("env").?.object;
            try std.testing.expectEqualStrings("0", env_obj.get("METAFS_SLOT").?.string);
            try std.testing.expectEqualStrings("ws_0", env_obj.get("METAFS_NAMESPACE").?.string);
            try std.testing.expectEqualStrings("24000", env_obj.get("METAFS_PORT_BASE").?.string);
            try std.testing.expectEqualStrings("8", env_obj.get("METAFS_PORT_STRIDE").?.string);
            try std.testing.expectEqualStrings(b0_bf, env_obj.get("METAFS_BINDINGS_FILE").?.string);
            try std.testing.expectEqualStrings(b0_ef, env_obj.get("METAFS_ENV_FILE").?.string);
            try std.testing.expectEqualStrings("http://127.0.0.1:24000/ws_0", env_obj.get("APP_URL").?.string);
            try std.testing.expectEqualStrings(b0_pg, env_obj.get("PG_DATA").?.string);
            try std.testing.expectEqualStrings("0", env_obj.get("SLOT_VAL").?.string);
            try std.testing.expectEqualStrings("b-0", env_obj.get("WS_ID").?.string);
            try std.testing.expectEqualStrings(b0_id, env_obj.get("NODE_ID").?.string);
            try std.testing.expectEqualStrings(b0_work, env_obj.get("WORK_DIR").?.string);
            try std.testing.expect(env_obj.get("METAFS_EVIL") == null);
            try std.testing.expect(env_obj.get("METAFS_LEASE_MODE") == null);
            try std.testing.expect(env_obj.get("METAFS_LEASE_ID") == null);
            try std.testing.expect(env_obj.get("GIT_DIR") == null);
            try std.testing.expect(!std.mem.eql(u8, "/evil-path", env_obj.get("PATH").?.string));
            try std.testing.expect(!std.mem.eql(u8, "/evil-zig-cache", env_obj.get("ZIG_GLOBAL_CACHE_DIR").?.string));

            const warns = j.value.object.get("warnings").?.array.items;
            var saw_metafs = false;
            var saw_git = false;
            var saw_path = false;
            var saw_adapter = false;
            for (warns) |wv| {
                const ws = wv.string;
                if (std.mem.indexOf(u8, ws, "METAFS_EVIL") != null) saw_metafs = true;
                if (std.mem.indexOf(u8, ws, "GIT_DIR") != null) saw_git = true;
                if (std.mem.indexOf(u8, ws, "'PATH'") != null) saw_path = true;
                if (std.mem.indexOf(u8, ws, "ZIG_GLOBAL_CACHE_DIR") != null) saw_adapter = true;
            }
            try std.testing.expect(saw_metafs and saw_git and saw_path and saw_adapter);
        }

        // METAFS_LEASE_MODE and METAFS_LEASE_ID remain locked in `metafs exec` even if listed in bindings.env.
        {
            const base_dir = Dir.path.dirname(h.metafs_home).?;
            const out_file = try Dir.path.join(gpa, &.{ base_dir, "bindings_exec_env.txt" });
            defer gpa.free(out_file);
            const sh_cmd_plain = try std.fmt.allocPrint(gpa, "printf '%s|%s|%s|%s' \"$METAFS_LEASE_MODE\" \"$METAFS_LEASE_ID\" \"$METAFS_SLOT\" \"$APP_URL\" > '{s}'", .{out_file});
            defer gpa.free(sh_cmd_plain);
            const sh_cmd = try gpa.dupeZ(u8, sh_cmd_plain);
            defer gpa.free(sh_cmd);
            const r = try h.runCli(&.{ "metafs", "exec", "b-0", "--", "sh", "-c", sh_cmd });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            const body = try Dir.cwd().readFileAlloc(io, out_file, gpa, .limited(512));
            defer gpa.free(body);
            try std.testing.expect(std.mem.startsWith(u8, body, "pooled|"));
            try std.testing.expect(std.mem.indexOf(u8, body, "99999") == null);
            try std.testing.expect(std.mem.endsWith(u8, body, "|0|http://127.0.0.1:24000/ws_0"));
        }

        // Invalid bindings configs rejected with INVALID_CONFIG (exit 2).
        const bad_configs = [_][:0]const u8{
            "{\"version\":1,\"bindings\":{\"env\":{\"X\":\"${unknown}\"}}}",
            "{\"version\":1,\"bindings\":{\"port_pool\":{\"base\":25000,\"stride\":1},\"ports\":[\"a\",\"b\"]}}",
            "{\"version\":1,\"bindings\":{\"port_pool\":{\"base\":65534,\"stride\":4},\"ports\":[\"a\",\"b\",\"c\"]}}",
            "{\"version\":1,\"bindings\":{\"shared\":{\"s\":{\"path\":\"shared_fix\",\"mode\":\"append\"}}}}",
        };
        for (bad_configs, 0..) |bad_json, idx| {
            try h.writeFile(h.repo_root, ".metafs.json", bad_json);
            var nbuf: [32]u8 = undefined;
            const bad_name = try std.fmt.bufPrintZ(&nbuf, "bad-{d}", .{idx});
            const r = try h.runCli(&.{ "metafs", "create", bad_name, "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expectEqualStrings("INVALID_CONFIG", j.value.object.get("error").?.object.get("code").?.string);
        }
    }

    // Part B: Loopback TCP listener triggers probe == "in_use" + warning on create/fork/status/exec
    // without blocking exec.
    {
        var srv0_opt: ?std.Io.net.Server = null;
        var srv1_opt: ?std.Io.net.Server = null;
        defer if (srv0_opt) |*s| s.deinit(io);
        defer if (srv1_opt) |*s| s.deinit(io);

        var chosen_base: u16 = 0;
        var attempt: usize = 0;
        while (attempt < 16) : (attempt += 1) {
            const addr0: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
            var s0 = try addr0.listen(io, .{ .reuse_address = false });
            const p0 = s0.socket.address.ip4.port;
            if (p0 >= 1024 and p0 <= 65535 - 16) {
                const addr1: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(p0 + 8) };
                if (addr1.listen(io, .{ .reuse_address = false })) |s1| {
                    srv0_opt = s0;
                    srv1_opt = s1;
                    chosen_base = p0;
                    break;
                } else |_| {}
            }
            s0.deinit(io);
        }
        try std.testing.expect(chosen_base >= 1024);

        var h = try Harness.init(gpa);
        defer h.deinit();
        const probe_cfg = try std.fmt.allocPrint(
            gpa,
            "{{\"version\":1,\"bindings\":{{\"port_pool\":{{\"base\":{d},\"stride\":8}},\"ports\":[\"http\"]}}}}",
            .{chosen_base},
        );
        defer gpa.free(probe_cfg);
        try h.writeFile(h.repo_root, ".metafs.json", probe_cfg);
        {
            const r = try h.runCli(&.{ "metafs", "init", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }

        // create warns and records probe == "in_use".
        {
            const r = try h.runCli(&.{ "metafs", "create", "p-0", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const probe_s = j.value.object.get("data").?.object.get("bindings").?.object.get("ports").?.object.get("http").?.object.get("probe").?.string;
            try std.testing.expectEqualStrings("in_use", probe_s);
            var saw_in_use = false;
            for (j.value.object.get("warnings").?.array.items) |wv| {
                if (std.mem.indexOf(u8, wv.string, "already in use") != null) saw_in_use = true;
            }
            try std.testing.expect(saw_in_use);
        }
        // fork warns and records probe == "in_use" on slot 1's port.
        {
            const r = try h.runCli(&.{ "metafs", "fork", "p-0", "p-1", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const b = j.value.object.get("data").?.object.get("bindings").?.object;
            try std.testing.expectEqual(@as(i64, 1), b.get("slot").?.integer);
            try std.testing.expectEqualStrings("in_use", b.get("ports").?.object.get("http").?.object.get("probe").?.string);
            var saw_in_use = false;
            for (j.value.object.get("warnings").?.array.items) |wv| {
                if (std.mem.indexOf(u8, wv.string, "already in use") != null) saw_in_use = true;
            }
            try std.testing.expect(saw_in_use);
        }
        // status reports live probe == "in_use" + warning.
        {
            const r = try h.runCli(&.{ "metafs", "status", "p-0", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expectEqualStrings("in_use", j.value.object.get("data").?.object.get("bindings").?.object.get("ports").?.object.get("http").?.object.get("probe").?.string);
            var saw_in_use = false;
            for (j.value.object.get("warnings").?.array.items) |wv| {
                if (std.mem.indexOf(u8, wv.string, "already in use") != null) saw_in_use = true;
            }
            try std.testing.expect(saw_in_use);
        }
        // exec --dry-run warns and real exec warns on stderr yet still succeeds (never blocks).
        {
            const r = try h.runCli(&.{ "metafs", "exec", "p-0", "--dry-run", "--json", "--", "true" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            var saw_in_use = false;
            for (j.value.object.get("warnings").?.array.items) |wv| {
                if (std.mem.indexOf(u8, wv.string, "already in use") != null) saw_in_use = true;
            }
            try std.testing.expect(saw_in_use);
        }
        {
            const r = try h.runCli(&.{ "metafs", "exec", "p-0", "--", "true" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            try std.testing.expect(std.mem.indexOf(u8, r.stderr, "already in use") != null);
        }
    }

    // Part C: 8 concurrent `create` threads allocate 8 unique slots, ports, and runtime dirs.
    {
        var h = try Harness.init(gpa);
        defer h.deinit();
        try h.writeFile(h.repo_root, ".metafs.json", "{\"version\":1,\"bindings\":{\"port_pool\":{\"base\":26000,\"stride\":8},\"ports\":[\"http\"]}}");
        {
            const r = try h.runCli(&.{ "metafs", "init", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }

        const num_workers = 8;
        const WorkerCtx = struct {
            h: *Harness,
            idx: usize,
            ok: bool = false,
            slot: i64 = -1,
            port: i64 = -1,
            rt_dir: ?[]u8 = null,

            fn run(ctx: *@This()) void {
                const a = ctx.h.allocator;
                var nbuf: [32]u8 = undefined;
                const name_z = std.fmt.bufPrintZ(&nbuf, "conc-{d}", .{ctx.idx}) catch return;
                const r = ctx.h.runCli(&.{ "metafs", "create", name_z, "--json" }) catch return;
                defer a.free(r.stdout);
                defer a.free(r.stderr);
                if (r.code != .ok) return;
                var j = parseJsonTree(a, r.stdout) catch return;
                defer j.deinit();
                const b = j.value.object.get("data").?.object.get("bindings").?.object;
                ctx.slot = b.get("slot").?.integer;
                ctx.port = b.get("ports").?.object.get("http").?.object.get("value").?.integer;
                ctx.rt_dir = a.dupe(u8, b.get("runtime_dir").?.string) catch return;
                ctx.ok = true;
            }
        };

        var ctxs: [num_workers]WorkerCtx = undefined;
        var threads: [num_workers]std.Thread = undefined;
        for (0..num_workers) |i| {
            ctxs[i] = .{ .h = &h, .idx = i };
            threads[i] = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctxs[i]});
        }
        for (0..num_workers) |i| threads[i].join();
        defer for (0..num_workers) |i| {
            if (ctxs[i].rt_dir) |d| gpa.free(d);
        };

        var seen_slots = [_]bool{false} ** num_workers;
        for (0..num_workers) |i| {
            try std.testing.expect(ctxs[i].ok);
            try std.testing.expect(ctxs[i].slot >= 0 and ctxs[i].slot < num_workers);
            const su: usize = @intCast(ctxs[i].slot);
            try std.testing.expect(!seen_slots[su]);
            seen_slots[su] = true;
            try std.testing.expectEqual(@as(i64, 26000) + ctxs[i].slot * 8, ctxs[i].port);
            for (0..i) |k| {
                try std.testing.expect(ctxs[i].port != ctxs[k].port);
                try std.testing.expect(!std.mem.eql(u8, ctxs[i].rt_dir.?, ctxs[k].rt_dir.?));
            }
        }
    }
}

test "E2E 40: disk space floor guard (DISK_SPACE_LOW), 9-field leases schema, and pre-v2 leases read-only compat" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const store = @import("store");

    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".metafs.json", "{\"version\":1,\"min_free_disk_mb\":0}");
    {
        const r = try h.runCli(&.{ "metafs", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var repo_id: []u8 = undefined;
    var ws_root: []u8 = undefined;
    var parent_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "disk-parent", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        parent_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
    }
    defer gpa.free(parent_id);

    const db_plain = try store.stateDbPath(gpa, h.metafs_home);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    {
        var repo_rec = (try store.getRepoByRoot(gpa, &db, h.repo_root)).?;
        defer repo_rec.deinit(gpa);
        repo_id = try gpa.dupe(u8, repo_rec.repo_id);
        ws_root = try gpa.dupe(u8, repo_rec.ws_root_path);
    }
    defer gpa.free(repo_id);
    defer gpa.free(ws_root);
    const rt_root = try store.repoRuntimeRoot(gpa, h.metafs_home, repo_id);
    defer gpa.free(rt_root);

    const countEntries = struct {
        fn run(io_arg: Io, path: []const u8) !usize {
            var d = Dir.cwd().openDir(io_arg, path, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound => return 0,
                else => return err,
            };
            defer d.close(io_arg);
            var n: usize = 0;
            var it = d.iterate();
            while (try it.next(io_arg)) |_| n += 1;
            return n;
        }
    }.run;

    const nodes_before = try db.queryInt("SELECT COUNT(*) FROM clone_nodes;");
    const ws_entries_before = try countEntries(io, ws_root);
    const rt_entries_before = try countEntries(io, rt_root);

    // Raise min_free_disk_mb impossibly high; both create and fork fail with DISK_SPACE_LOW (exit 5)
    // and leave zero partial DB rows or runtime/work directories.
    try h.writeFile(h.repo_root, ".metafs.json", "{\"version\":1,\"min_free_disk_mb\":999999999}");
    {
        const r = try h.runCli(&.{ "metafs", "create", "disk-blocked", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.env_missing, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("DISK_SPACE_LOW", j.value.object.get("error").?.object.get("code").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "fork", "disk-parent", "disk-fork-blocked", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.env_missing, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("DISK_SPACE_LOW", j.value.object.get("error").?.object.get("code").?.string);
    }
    try std.testing.expectEqual(nodes_before, try db.queryInt("SELECT COUNT(*) FROM clone_nodes;"));
    try std.testing.expectEqual(ws_entries_before, try countEntries(io, ws_root));
    try std.testing.expectEqual(rt_entries_before, try countEntries(io, rt_root));

    // Verify `metafs leases --json` emits all 9 required fields on a live lease.
    const locks_dir = try store.locksDir(gpa, h.metafs_home);
    defer gpa.free(locks_dir);
    const slot = try store.acquireBuildSlot(gpa, io, &db, locks_dir, .{
        .node_id = parent_id,
        .adapter = "zig",
        .requested_jobs = 1,
        .command = "zig build",
        .global_max_jobs_override = 4,
        .lease_mode = .pooled,
    });
    defer store.releaseBuildSlot(io, &db, locks_dir, slot.slot_id) catch {};
    {
        const r = try h.runCli(&.{ "metafs", "leases", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const item = j.value.object.get("data").?.object.get("leases").?.array.items[0].object;
        const required_keys = [_][]const u8{
            "slot_id", "node_id", "holder_pid", "holder_pgid",
            "jobs_granted", "lease_mode", "acquired_at_ms", "alive_status", "command",
        };
        for (required_keys) |k| {
            try std.testing.expect(item.get(k) != null);
        }
        try std.testing.expectEqual(slot.slot_id, item.get("slot_id").?.integer);
        try std.testing.expectEqualStrings(parent_id, item.get("node_id").?.string);
        try std.testing.expectEqualStrings("alive", item.get("alive_status").?.string);
        try std.testing.expectEqualStrings("zig build", item.get("command").?.string);
    }

    // Verify `metafs leases --json` reads a pre-v2 DB without mutating its schema.
    const base_dir = Dir.path.dirname(h.metafs_home).?;
    const legacy_home = try Dir.path.join(gpa, &.{ base_dir, "legacy-home" });
    defer gpa.free(legacy_home);
    try Dir.cwd().createDirPath(io, legacy_home);
    const legacy_db_plain = try store.stateDbPath(gpa, legacy_home);
    defer gpa.free(legacy_db_plain);
    const legacy_db_z = try gpa.dupeZ(u8, legacy_db_plain);
    defer gpa.free(legacy_db_z);
    {
        var ldb = try store.Db.openFile(legacy_db_z);
        defer ldb.close();
        try ldb.exec(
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
            \\VALUES (999999999, 1000, NULL, 'rust', 2, 1800, 10, 10, 'pre-v2-cmd');
        );
    }
    {
        var ro_env = try h.env_map.clone(gpa);
        defer ro_env.deinit();
        try ro_env.put("METAFS_HOME", legacy_home);
        var out_buf: [4096]u8 = undefined;
        var err_buf: [1024]u8 = undefined;
        var out_w: Io.Writer = .fixed(&out_buf);
        var err_w: Io.Writer = .fixed(&err_buf);
        const code = cli.runWithEnv(gpa, io, &ro_env, h.repo_root, &.{ "metafs", "leases", "--json" }, &out_w, &err_w);
        try std.testing.expectEqual(core.ExitCode.ok, code);
        var j = try parseJsonTree(gpa, out_w.buffered());
        defer j.deinit();
        const item = j.value.object.get("data").?.object.get("leases").?.array.items[0].object;
        try std.testing.expectEqual(@as(i64, 0), item.get("holder_pgid").?.integer);
        try std.testing.expectEqualStrings("pooled", item.get("lease_mode").?.string);
        try std.testing.expectEqualStrings("dead", item.get("alive_status").?.string);
        try std.testing.expectEqualStrings("pre-v2-cmd", item.get("command").?.string);
    }
    {
        var ldb = try store.Db.openFileReadOnly(legacy_db_z);
        defer ldb.close();
        try std.testing.expect(!(try ldb.hasColumn("PRAGMA table_info(build_slot_leases);", "holder_pgid")));
    }
}
