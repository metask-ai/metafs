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
        if (std.c.getenv("RUSTUP_HOME")) |rh| {
            const rh_slice = std.mem.span(rh);
            if (rh_slice.len > 0) try env_map.put("RUSTUP_HOME", rh_slice);
        } else if (std.c.getenv("HOME")) |host_home| {
            const hh_slice = std.mem.span(host_home);
            if (hh_slice.len > 0) {
                const rustup_home = try Dir.path.join(allocator, &.{ hh_slice, ".rustup" });
                defer allocator.free(rustup_home);
                try env_map.put("RUSTUP_HOME", rustup_home);
            }
        }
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

    fn repoStorePath(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        return Dir.path.join(allocator, &.{ self.repo_root, ".metafs" });
    }

    fn projectDbPath(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        const store = @import("store");
        const rs = try self.repoStorePath(allocator);
        defer allocator.free(rs);
        return store.projectStateDbPath(allocator, rs);
    }

    fn projectLocksDir(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        const store = @import("store");
        const rs = try self.repoStorePath(allocator);
        defer allocator.free(rs);
        return store.projectLocksDir(allocator, rs);
    }

    fn resourcesDbPath(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        const store = @import("store");
        return store.hostResourcesDbPath(allocator, self.metafs_home);
    }

    fn resourcesLocksDir(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        const store = @import("store");
        return store.hostResourcesLocksDir(allocator, self.metafs_home);
    }

    fn getHydratedRepo(self: *const Harness, allocator: std.mem.Allocator, db: *@import("store").Db) !?@import("store").RepoRecord {
        const store = @import("store");
        var repo = (try store.getPrimaryRepo(allocator, db)) orelse return null;
        errdefer repo.deinit(allocator);
        const rs = try self.repoStorePath(allocator);
        defer allocator.free(rs);
        const new_host = try allocator.dupe(u8, self.repo_root);
        allocator.free(repo.host_root_path);
        repo.host_root_path = new_host;
        const new_ws = try store.resolveProjectPath(allocator, rs, repo.ws_root_path);
        allocator.free(repo.ws_root_path);
        repo.ws_root_path = new_ws;
        return repo;
    }

    fn getHydratedWs(self: *const Harness, allocator: std.mem.Allocator, db: *@import("store").Db, node_id: []const u8) !?@import("store").WorkspaceRecord {
        const store = @import("store");
        var ws = (try store.getWorkspaceById(allocator, db, node_id)) orelse return null;
        errdefer ws.deinit(allocator);
        const rs = try self.repoStorePath(allocator);
        defer allocator.free(rs);
        try store.hydrateWorkspacePaths(allocator, rs, &ws);
        return ws;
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

fn backdatePathMtimeHours(io: Io, path: []const u8, hours: i128) !void {
    const now_ns: i128 = @intCast(Io.Clock.real.now(io).toNanoseconds());
    const target_ns: i128 = now_ns - hours * 3_600 * 1_000_000_000;
    try Dir.cwd().setTimestamps(io, path, .{
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(target_ns)) },
    });
}

test "E2E 1: full M1 lifecycle with dry-run, JSON envelopes, and GC purge" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // sys init
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("ok").?.bool);
        try std.testing.expectEqual(@as(i64, 2), j.value.object.get("schema_version").?.integer);
        try std.testing.expectEqualStrings("sys init", j.value.object.get("command").?.string);
    }

    // idempotent sys init
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "snap", "ws-1", "-m", "v1 edit", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("seq").?.integer);
        try std.testing.expect(!j.value.object.get("data").?.object.get("unchanged").?.bool);
    }

    // further edit + untracked + restore --dry-run (leaves disk untouched) + real restore
    try h.writeFile(ws1_path, "src.txt", "v2\n");
    try h.writeFile(ws1_path, "temp.txt", "untracked\n");
    {
        const r = try h.runCli(&.{ "metafs", "restore", "ws-1", "ws-1@ckpt-1", "--discard-changes", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expect(h.fileExists(ws1_path, "temp.txt"));
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "ws-1", "ws-1@ckpt-1", "--discard-changes", "--json" });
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

    // export + ls + refs + rm (now export_fresh -> succeeds without --discard-unexported) + sys gc
    {
        const r = try h.runCli(&.{ "metafs", "export", "ws-1", "--branch", "metafs/task-1", "-m", "ship v1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "refs", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "ws-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("absent", j.value.object.get("data").?.object.get("state").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "ls", "--deleted", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const del_arr = j.value.object.get("data").?.object.get("deleted_workspaces").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), del_arr.len);
        try std.testing.expectEqualStrings("ws-1", del_arr[0].object.get("name").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 0), j.value.object.get("data").?.object.get("orphan_temp_dirs_removed").?.integer);
    }
}

test "E2E 2: 3-level lineage, tombstone-free O(1) rm, explicit pin survival, and zero silent seed fallback" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // host -> A -> B -> C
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
        const r = try h.runCli(&.{ "metafs", "snap", "A", "-m", "A-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    // Pin A@ckpt-1 before deleting A so D can be created after A is removed + git gc.
    {
        const r = try h.runCli(&.{ "metafs", "pin", "A@ckpt-1", "a-keep", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("op_id").? == .null);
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
        try std.testing.expectEqualStrings("workspace", j.value.object.get("data").?.object.get("origin_kind").?.string);
        try std.testing.expectEqualStrings("A", j.value.object.get("data").?.object.get("origin_source_name").?.string);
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
    }
    defer gpa.free(path_c);

    // O(1) rm A while B and C are alive (zero tombstones; A moves to deleted_workspaces).
    {
        const r = try h.runCli(&.{ "metafs", "rm", "A", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "ls", "--deleted", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        for (data.get("workspaces").?.array.items) |n| {
            try std.testing.expect(!std.mem.eql(u8, n.object.get("name").?.string, "A"));
        }
        var found_a = false;
        for (data.get("deleted_workspaces").?.array.items) |n| {
            if (std.mem.eql(u8, n.object.get("name").?.string, "A")) found_a = true;
        }
        try std.testing.expect(found_a);
    }

    // B and C continue working cleanly after A is deleted + host git gc!
    {
        var gcr = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer gcr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gcr.exit_code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "status", "B", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "C", "C@base", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Creating from pin:a-keep without --seeds fails SEEDS_FLAG_REQUIRED (exit 2).
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "D-noseeds", "--from", "pin:a-keep", "--json" }, .usage_or_config, "SEEDS_FLAG_REQUIRED");
    // Explicit --seeds host replenishes .env.local cleanly from host after A deletion + git gc.
    {
        const r = try h.runCli(&.{ "metafs", "create", "D", "--from", "pin:a-keep", "--seeds", "host", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("host", data.get("seed_source").?.string);
        const path_d = data.get("work_path").?.string;
        try std.testing.expect(h.fileExists(path_d, ".env.local"));
        try std.testing.expect(!h.fileExists(path_d, ".metafs"));
        try std.testing.expect(!h.fileExists(path_d, ".git"));
        const d_src = try h.readFile(path_d, "src.txt");
        defer gpa.free(d_src);
        try std.testing.expectEqualStrings("from-A\n", d_src);
    }
    // Zero silent fallback: --seeds pointing at deleted A fails SEED_SOURCE_DELETED (exit 3).
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "D-badseed", "--from", "pin:a-keep", "--seeds", "A", "--json" }, .state_conflict, "SEED_SOURCE_DELETED");
    // Creating from ready P2@ckpt-1 defaults seeds to P2; after P2 rm, fails loudly (TARGET_NOT_FOUND).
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
        const r = try h.runCli(&.{ "metafs", "snap", "P2", "-m", "P2-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "P_ready", "--from", "P2@ckpt-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("P2", data.get("seed_source").?.string);
        const work = data.get("work_path").?.string;
        try std.testing.expect(h.fileExists(work, ".env.local"));
        const s = try h.readFile(work, "src.txt");
        defer gpa.free(s);
        try std.testing.expectEqualStrings("from-P2\n", s);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "P2", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "P_gone", "--from", "P2@ckpt-1", "--json" }, .state_conflict, "TARGET_NOT_FOUND");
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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

    // Unflagged export on dirty-host workspace MUST exit 4 with DIRTY_HOST_ONTO_REQUIRED.
    {
        const r = try h.runCli(&.{ "metafs", "export", "parent", "--branch", "metafs/dirty-test", "-m", "nope", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.git_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("DIRTY_HOST_ONTO_REQUIRED", j.value.object.get("error").?.object.get("code").?.string);
    }

    // export --onto head succeeds with includes_host_dirty = true.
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

    // Fork child, rm parent, then export child with --onto head: fork flattening via public_base_sha!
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

test "E2E 4: 10 concurrent threads create + snap on shared WAL DB" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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

            const k_res = ctx.h.runCli(&.{ "metafs", "snap", name_z, "-m", "worker-snap", "--json" }) catch return;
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

    // Verify ls sees exactly 10 workspaces (no pseudo host_root row!).
    const list_res = try h.runCli(&.{ "metafs", "ls", "--json" });
    defer gpa.free(list_res.stdout);
    defer gpa.free(list_res.stderr);
    try std.testing.expectEqual(core.ExitCode.ok, list_res.code);
    var j = try parseJsonTree(gpa, list_res.stdout);
    defer j.deinit();
    try std.testing.expectEqual(@as(usize, 10), j.value.object.get("data").?.object.get("workspaces").?.array.items.len);
}

test "E2E 5: restore refuses active build lease (ACTIVE_LEASE) and op_journal survives O(1) rm" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);

    // Insert an active (live PID + real start time) build slot lease and verify restore refuses exit 3 (ACTIVE_LEASE).
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        var ws_rec = (try h.getHydratedWs(gpa, &db, ws_id)).?;
        defer ws_rec.deinit(gpa);
        const owner_tok = ws_rec.host_alloc_token orelse ws_id;
        var rdb = try store.Db.openFile(rdb_z);
        defer rdb.close();
        try rdb.initHostResourcesSchema();
        const my_pid = store.currentPid();
        const my_start = store.getProcessStartTimeMs(my_pid) orelse return error.TestUnexpectedResult;
        var stmt = try rdb.prepare(
            "INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms) " ++
                "VALUES (?, ?, ?, 1, 512, 1, 1);",
        );
        defer stmt.deinit();
        try stmt.bindInt64(1, my_pid);
        try stmt.bindInt64(2, my_start);
        try stmt.bindText(3, owner_tok);
        try stmt.execDone();
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "lease-ws", "lease-ws@base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("ACTIVE_LEASE", j.value.object.get("error").?.object.get("code").?.string);
    }

    // Clear lease, rm node, and verify op_journal retains rm row with original node_id (no FK wipe!).
    {
        var rdb = try store.Db.openFile(rdb_z);
        defer rdb.close();
        try rdb.exec("DELETE FROM build_slot_leases;");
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
        const q = try std.fmt.allocPrintSentinel(gpa, "SELECT op_type FROM op_journal WHERE node_id = '{s}' AND op_type = 'rm' AND status = 'committed' LIMIT 1;", .{ws_id}, 0);
        defer gpa.free(q);
        const op_t = (try db.queryTextAlloc(gpa, q)).?;
        defer gpa.free(op_t);
        try std.testing.expectEqualStrings("rm", op_t);
    }
}

test "E2E 6: sys doctor --repair recovers dead-PID pending op, stuck creating node, orphan ref, and .work.tmp.*" {
    const gpa = std.testing.allocator;
    const store = @import("store");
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

    var head_res = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
    defer head_res.deinit(gpa);
    const head_sha = git.parseShaHex(head_res.stdout).?;

    const stuck_id = "ws_dead0000000001";
    const orphan_ref = try git.formatBaseRef(gpa, stuck_id);
    defer gpa.free(orphan_ref);
    {
        var ur = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "update-ref", orphan_ref, &head_sha, &git.zero_sha }, false, &h.env_map);
        defer ur.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ur.exit_code);
    }

    const work_p = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, stuck_id, "work" });
    defer gpa.free(work_p);
    const idx_p = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, stuck_id, "index" });
    defer gpa.free(idx_p);
    try store.insertWorkspace(&db, .{
        .node_id = stuck_id,
        .repo_id = repo_rec.repo_id,
        .name = "stuck-ws",
        .state = .creating,
        .backend_used = .apfs_clonefile,
        .work_path = work_p,
        .index_path = idx_p,
        .base_commit_sha = &head_sha,
        .cursor_commit_sha = &head_sha,
        .origin_kind = .host,
        .created_at_ms = 1,
        .updated_at_ms = 1,
    });
    const dead_payload = try std.fmt.allocPrint(gpa, "{{\"seq\":0,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\",\"proposed_sha\":\"{s}\"}}", .{ orphan_ref, git.zero_sha, head_sha });
    defer gpa.free(dead_payload);
    try store.beginOp(&db, "op_dead00000000001", repo_rec.repo_id, stuck_id, .create, "base_frozen", dead_payload, 999_999_999, 1);

    const tmp_stage = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".work.tmp.dead" });
    defer gpa.free(tmp_stage);
    try Dir.cwd().createDirPath(h.io, tmp_stage);
    try backdatePathMtimeHours(h.io, tmp_stage, 2);

    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--json" });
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

    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), data.get("ops_reconciled").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("stuck_nodes_marked_corrupted").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("orphan_temp_dirs_removed").?.integer);
        try std.testing.expect(j.value.object.get("effects").?.object.get("refs_deleted").?.array.items.len >= 1);
    }
    try std.testing.expect(!h.fileExists(repo_rec.ws_root_path, ".work.tmp.dead"));
    {
        var rev = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", orphan_ref }, true, &h.env_map);
        defer rev.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), rev.exit_code);
    }

    // Now rm succeeds cleanly on the repaired corrupted node.
    {
        const r = try h.runCli(&.{ "metafs", "rm", "stuck-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
}

test "E2E 7: re-export without --overwrite-ref, namespace guard, forked --onto base reject, restore inode+mtime" {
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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

    // 2nd export without --overwrite-ref succeeds via expected_last_export_sha.
    try h.writeFile(ws_path, "src.txt", "exp1\n");
    {
        const r = try h.runCli(&.{ "metafs", "export", "exp-ws", "--branch", "metafs/reexport", "-m", "first", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.writeFile(ws_path, "src.txt", "exp2\n");
    {
        const r = try h.runCli(&.{ "metafs", "export", "exp-ws", "--branch", "metafs/reexport", "-m", "second", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Namespace guard rejects feature/custom by default (exit 4), allows with --allow-branch-namespace.
    {
        const r = try h.runCli(&.{ "metafs", "export", "exp-ws", "--branch", "feature/custom", "-m", "ns-nope", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.git_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("INVALID_EXPORT_NAMESPACE", j.value.object.get("error").?.object.get("code").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "export", "exp-ws", "--branch", "feature/custom", "-m", "ns-ok", "--allow-branch-namespace", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Forked workspace --onto base forbidden.
    {
        const r = try h.runCli(&.{ "metafs", "fork", "exp-ws", "exp-child", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "export", "exp-child", "--branch", "metafs/bad-onto", "-m", "nope", "--onto", "base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("FORK_ONTO_BASE_FORBIDDEN", j.value.object.get("error").?.object.get("code").?.string);
    }

    // Restore preserves unchanged keep.txt inode and mtime.
    const keep_abs = try Dir.path.join(gpa, &.{ ws_path, "keep.txt" });
    defer gpa.free(keep_abs);
    const st_before = try Dir.cwd().statFile(h.io, keep_abs, .{ .follow_symlinks = false });
    try h.writeFile(ws_path, "src.txt", "changed-after-base\n");
    {
        const r = try h.runCli(&.{ "metafs", "restore", "exp-ws", "exp-ws@base", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const st_after = try Dir.cwd().statFile(h.io, keep_abs, .{ .follow_symlinks = false });
    try std.testing.expectEqual(st_before.inode, st_after.inode);
    try std.testing.expectEqual(st_before.mtime.toNanoseconds(), st_after.mtime.toNanoseconds());
}

test "E2E 8: non-git --json error envelope, path:<dir> validation, and nested .git guard" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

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

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const base_dir = Dir.path.dirname(h.repo_root).?;
    const alt_src = try Dir.path.join(gpa, &.{ base_dir, "alt_src" });
    defer gpa.free(alt_src);
    try Dir.cwd().createDirPath(h.io, alt_src);
    try h.writeFile(alt_src, "src.txt", "alt\n");
    const alt_from_z = try std.fmt.allocPrintSentinel(gpa, "path:{s}", .{alt_src}, 0);
    defer gpa.free(alt_from_z);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "from-unreg", "--from", alt_from_z, "--json" }, .state_conflict, "TARGET_NOT_FOUND");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "from-miss", "--from", "path:/tmp/metafs-does-not-exist-xyz", "--json" }, .usage_or_config, "INVALID_PATH");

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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "bogus", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("UNKNOWN_ADAPTER", j.value.object.get("error").?.object.get("code").?.string);
    }

    // Valid sys init persists sorted default_adapters.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "zig,cpp", "--json" });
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

    // sys doctor --json reports adapter health entries.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--json" });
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

test "E2E 10: exec slot release, exit code 42 passthrough, lease blocks rm/restore/exec, sys doctor --repair zombie & Spotlight" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "zig", "--json" });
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

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    var rdb = try store.Db.openFile(rdb_z);
    defer rdb.close();
    try rdb.initHostResourcesSchema();

    // Verify 0 leases remain after normal + non-zero exec.
    {
        const active = try store.listActiveBuildSlots(gpa, &rdb);
        defer {
            for (active) |*s| s.deinit(gpa);
            gpa.free(active);
        }
        try std.testing.expectEqual(@as(usize, 0), active.len);
    }

    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);
    var exec_ws = (try h.getHydratedWs(gpa, &db, node_id)).?;
    defer exec_ws.deinit(gpa);
    const exec_tok = exec_ws.host_alloc_token orelse node_id;

    // Insert live saturating lease -> blocks rm, rollback, and exec (--slot-wait-timeout 0 -> exit 6).
    const my_pid = store.currentPid();
    const my_start = store.getProcessStartTimeMs(my_pid) orelse return error.TestUnexpectedResult;
    {
        var ins = try rdb.prepare(
            \\INSERT INTO build_slot_leases (
            \\    holder_pid, pid_start_time_ms, owner_token, jobs_granted,
            \\    mem_budget_mb, acquired_at_ms, heartbeat_at_ms
            \\) VALUES (?, ?, ?, 999, 1024, 1, 1);
        );
        defer ins.deinit();
        try ins.bindInt64(1, my_pid);
        try ins.bindInt64(2, my_start);
        try ins.bindText(3, exec_tok);
        try ins.execDone();
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "exec-ws", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("ACTIVE_LEASE", j.value.object.get("error").?.object.get("code").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "exec-ws", "exec-ws@base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("ACTIVE_LEASE", j.value.object.get("error").?.object.get("code").?.string);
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
    try rdb.exec("DELETE FROM build_slot_leases;");
    try rdb.exec(
        \\INSERT INTO build_slot_leases (
        \\    holder_pid, pid_start_time_ms, owner_token, jobs_granted,
        \\    mem_budget_mb, acquired_at_ms, heartbeat_at_ms
        \\) VALUES (999999999, 1000, NULL, 4, 1024, 1, 1);
    );
    const ws_marker = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".metadata_never_index" });
    defer gpa.free(ws_marker);
    if (@import("builtin").os.tag == .macos) {
        Dir.cwd().deleteFile(h.io, ws_marker) catch {};
    }

    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "rust,zig", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "zig", "--json" });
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

    // Restore to base (no --clean-build), rebuild, run -> BUILD_V1 (anti-stale bump works).
    {
        const r = try h.runCli(&.{ "metafs", "restore", "zws", "zws@base", "--discard-changes", "--json" });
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

    // sys init persists --exclude .claude without warning or touching repo_root.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "cpp,rust,zig", "--exclude", ".claude", "--json" });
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
            try std.testing.expect(std.mem.indexOf(u8, w.string, "--exclude") == null);
            try std.testing.expect(std.mem.indexOf(u8, w.string, "not persisted") == null);
        }
        if (!std.mem.eql(u8, cap, "copy_fallback")) {
            for (warnings) |w| {
                const is_advisory = std.mem.startsWith(u8, w.string, "note: tools that ignore .git/info/exclude");
                try std.testing.expect(is_advisory);
            }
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

    // Explicit --exclude colliding with tracked path fails exit 2 INVALID_CONFIG.
    {
        const r = try h.runCli(&.{ "metafs", "create", "bad-excl", "--exclude", "build/eval.zig", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const err_obj = j.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("INVALID_CONFIG", err_obj.get("code").?.string);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("message").?.string, "collides with tracked file") != null);
    }

    // restore --clean-build keeps tracked build/eval.zig and target/spec.txt.
    {
        const r = try h.runCli(&.{ "metafs", "restore", "auth-ws", "auth-ws@base", "--clean-build", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Build 3-level chain p1 -> c1 -> g1 with snaps, O(1) remove all 3 -> 0 refs immediately without GC.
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
        const r = try h.runCli(&.{ "metafs", "snap", "p1", "-m", "p1-c1", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "snap", "c1", "-m", "c1-c1", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "rm", name, "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--json" });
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
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);
    const remaining_ws = try store.listWorkspaces(gpa, &db, repo_rec.repo_id);
    defer store.freeRecords(store.WorkspaceRecord, gpa, remaining_ws);
    try std.testing.expectEqual(@as(usize, 0), remaining_ws.len);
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "rust", "--json" });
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

    // Dirty w1 -> sys warm rejected exit 3 DIRTY_WORKTREE.
    try h.writeFile(w1_path, "src/main.rs", "fn main() { println!(\"DIRTY\"); }\n");
    {
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "w1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("DIRTY_WORKTREE", j.value.object.get("error").?.object.get("code").?.string);
    }

    // Restore to base and warm directly via clean-B0 provenance build (--offline, no prior exec needed).
    {
        const r = try h.runCli(&.{ "metafs", "restore", "w1", "w1@base", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "w1", "--offline", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "zig", "--json" });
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

    // 1. Live --no-slot execution blocks rm and restore with ACTIVE_LEASE.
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
            .argv = &.{ test_bin, "rm", "sub-ws", "--discard-unexported", "--json" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
        });
        defer gpa.free(rm_res.stdout);
        defer gpa.free(rm_res.stderr);
        try std.testing.expectEqual(@as(u8, 3), rm_res.term.exited);
        try std.testing.expect(std.mem.indexOf(u8, rm_res.stdout, "ACTIVE_LEASE") != null);

        const rb_res = try std.process.run(gpa, h.io, .{
            .argv = &.{ test_bin, "restore", "sub-ws", "sub-ws@base", "--json" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
        });
        defer gpa.free(rb_res.stdout);
        defer gpa.free(rb_res.stderr);
        try std.testing.expectEqual(@as(u8, 3), rb_res.term.exited);
        try std.testing.expect(std.mem.indexOf(u8, rb_res.stdout, "ACTIVE_LEASE") != null);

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

        // Grandchild still alive -> sys doctor sees 0 zombie slots, rm still blocked.
        {
            const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expectEqual(@as(i64, 0), j.value.object.get("data").?.object.get("zombie_slots_found").?.integer);
        }
        {
            const r = try h.runCli(&.{ "metafs", "rm", "sub-ws", "--discard-unexported", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expectEqualStrings("ACTIVE_LEASE", j.value.object.get("error").?.object.get("code").?.string);
        }

        // Kill grandchild -> `wait $gc` finishes so `sh` (pgid leader) also exits -> sys doctor --repair reclaims lease.
        _ = std.c.kill(gc_pid, std.posix.SIG.KILL);
        var wait_i: usize = 0;
        while (wait_i < 150 and std.c.kill(-sh_pid, @enumFromInt(0)) == 0) : (wait_i += 1) {
            try h.io.sleep(Io.Duration.fromMilliseconds(20), .awake);
        }
        {
            const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "zig", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "zig", "--json" });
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

    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    {
        var rdb = try store.Db.openFile(rdb_z);
        defer rdb.close();
        const active = try store.listActiveBuildSlots(gpa, &rdb);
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
        .argv = &.{ test_bin, "restore", "pg-ws", "pg-ws@base", "--json" },
        .cwd = .{ .path = h.repo_root },
        .environ_map = &h.env_map,
    });
    defer gpa.free(rb_res.stdout);
    defer gpa.free(rb_res.stderr);
    try std.testing.expectEqual(@as(u8, 3), rb_res.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, rb_res.stdout, "ACTIVE_LEASE") != null);

    const rm_res = try std.process.run(gpa, h.io, .{
        .argv = &.{ test_bin, "rm", "pg-ws", "--discard-unexported", "--json" },
        .cwd = .{ .path = h.repo_root },
        .environ_map = &h.env_map,
    });
    defer gpa.free(rm_res.stdout);
    defer gpa.free(rm_res.stderr);
    try std.testing.expectEqual(@as(u8, 3), rm_res.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, rm_res.stdout, "ACTIVE_LEASE") != null);

    const term = try child.wait(h.io);
    waited = true;
    try std.testing.expectEqual(@as(u8, 0), term.exited);
    // After exit, rm succeeds cleanly.
    {
        const r = try h.runCli(&.{ "metafs", "rm", "pg-ws", "--discard-unexported", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "cpp", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "snap", "A", "-m", "noop", "--json" });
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
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);
    var a_node = (try h.getHydratedWs(gpa, &db, a_id)).?;
    defer a_node.deinit(gpa);

    try h.writeFile(a_path, "build/new_src.cpp", "int ok() { return 1; }\n");
    {
        // Temporarily delete A's ephemeral policy rows so `metafs snap` legitimately commits
        // `build/new_src.cpp` into A's active snapshot, then restore the stale `.ephemeral` policy
        // to exercise live-fork reconciliation against a ref-protected tree.
        {
            var del = try db.prepare("DELETE FROM node_policy_map WHERE node_id = ?;");
            defer del.deinit();
            try del.bindText(1, a_id);
            try del.execDone();
        }
        {
            const r = try h.runCli(&.{ "metafs", "snap", "A", "-m", "track-build-src", "--json" });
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

    // Even if legacy DB policy still lists build/ as ephemeral on D, restore --clean-build protects tracked files.
    {
        var d_node = (try store.getWorkspaceByName(gpa, &db, repo_rec.repo_id, "D")).?;
        defer d_node.deinit(gpa);
        try store.putPolicyEntries(&db, d_node.node_id, &.{
            .{ .rel_path = "build", .entry_kind = .dir, .policy = .ephemeral, .placement = .in_work_tree, .seed_mode = .empty, .source_rule = "adapter:cpp" },
        });
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "D", "D@base", "--clean-build", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "rust", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "restore", "w1", "w1@base", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // sys warm --dry-run must honor persisted warm_profile=release and create ZERO cache directories.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "w1", "--offline", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        try std.testing.expectEqualStrings("release", j.value.object.get("data").?.object.get("profile").?.string);
    }
    const warm_rs = try h.repoStorePath(gpa);
    defer gpa.free(warm_rs);
    try std.testing.expect(!h.fileExists(warm_rs, "warm/rust-warm-target"));

    // Real sys warm builds clean B0 release target inside isolated snapshot (ignoring poisoned target/).
    {
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "w1", "--offline", "--json" });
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

test "E2E 21: crash-injection recovery (creating, deleting, needs_doctor snap adoption, orphan .work.tmp.*)" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ready_id: []u8 = undefined;
    var ready_base_sha: []u8 = undefined;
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

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();

    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);

    // 1. Mid-creating crash with dead op, orphan base ref, and orphan `.work.tmp.crash`.
    const c_id = "ws_crash_create01";
    const c_base_ref = try git.formatBaseRef(gpa, c_id);
    defer gpa.free(c_base_ref);
    {
        var ur = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "update-ref", c_base_ref, ready_base_sha, &git.zero_sha }, false, &h.env_map);
        defer ur.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ur.exit_code);
    }
    const c_work = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, c_id, "work" });
    defer gpa.free(c_work);
    const c_idx = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, c_id, "index" });
    defer gpa.free(c_idx);
    try store.insertWorkspace(&db, .{
        .node_id = c_id, .repo_id = repo_rec.repo_id, .name = "crash-c",
        .state = .creating, .backend_used = .apfs_clonefile, .work_path = c_work,
        .index_path = c_idx, .base_commit_sha = ready_base_sha, .cursor_commit_sha = ready_base_sha,
        .origin_kind = .host, .created_at_ms = 1, .updated_at_ms = 1,
    });
    const c_pl = try std.fmt.allocPrint(gpa, "{{\"seq\":0,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\",\"proposed_sha\":\"{s}\"}}", .{ c_base_ref, git.zero_sha, ready_base_sha });
    defer gpa.free(c_pl);
    try store.beginOp(&db, "op_crash_create01", repo_rec.repo_id, c_id, .create, "base_frozen", c_pl, 999_999_999, 1);
    const tmp_stage = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".work.tmp.crash" });
    defer gpa.free(tmp_stage);
    try Dir.cwd().createDirPath(h.io, tmp_stage);
    try backdatePathMtimeHours(h.io, tmp_stage, 2);

    // 2. Mid-deleting crash node -> sys doctor --repair finishes deletion to absent + deleted_workspaces.
    const d_id = "ws_crash_delete01";
    const d_work = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, d_id, "work" });
    defer gpa.free(d_work);
    const d_idx = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, d_id, "index" });
    defer gpa.free(d_idx);
    const d_base_ref = try git.formatBaseRef(gpa, d_id);
    defer gpa.free(d_base_ref);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, d_base_ref, git.parseShaHex(ready_base_sha).?, git.zero_sha, &h.env_map);
    try store.insertWorkspace(&db, .{
        .node_id = d_id, .repo_id = repo_rec.repo_id, .name = "crash-d",
        .state = .deleting, .backend_used = .apfs_clonefile, .work_path = d_work,
        .index_path = d_idx, .base_commit_sha = ready_base_sha, .cursor_commit_sha = ready_base_sha,
        .origin_kind = .host, .created_at_ms = 1, .updated_at_ms = 1,
    });
    try store.beginOp(&db, "op_crash_delete01", repo_rec.repo_id, d_id, .rm, "deleting", "{\"discard_unexported\":true}", 999_999_999, 1);

    // 3. Post-publish `.needs_doctor` snap op on ready node (head ref written in Git, missing cache row -> adopt!).
    const adopt_ref = try git.formatHeadRef(gpa, ready_id);
    defer gpa.free(adopt_ref);
    {
        var ur = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "update-ref", adopt_ref, ready_base_sha, &git.zero_sha }, false, &h.env_map);
        defer ur.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ur.exit_code);
    }
    const adopt_pl = try std.fmt.allocPrint(gpa, "{{\"seq\":1,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\",\"proposed_sha\":\"{s}\",\"parent_sha\":\"{s}\",\"message\":\"adopted-snap\"}}", .{ adopt_ref, git.zero_sha, ready_base_sha, ready_base_sha });
    defer gpa.free(adopt_pl);
    try store.beginOp(&db, "op_crash_adopt001", repo_rec.repo_id, ready_id, .snap, "ref_written", adopt_pl, 999_999_999, 1);
    try store.markOpStatus(&db, "op_crash_adopt001", .needs_doctor, "simulated crash after ref publish", 2);

    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), data.get("stuck_nodes_marked_corrupted").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("deleting_nodes_finished").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("orphan_temp_dirs_removed").?.integer);
    }
    try std.testing.expect(!h.fileExists(repo_rec.ws_root_path, ".work.tmp.crash"));
    try std.testing.expect((try h.getHydratedWs(gpa, &db, d_id)) == null);
    var adopted_row = (try store.getSnapshotCacheBySeq(gpa, &db, ready_id, 1)).?;
    defer adopted_row.deinit(gpa);
    try std.testing.expectEqualStrings(ready_base_sha, adopted_row.git_commit_sha);

    // Remove remaining corrupted + live node -> 0 refs/metafs/* immediately (zero GC required).
    for ([_][:0]const u8{ "crash-c", "live-ws" }) |nm| {
        const r = try h.runCli(&.{ "metafs", "rm", nm, "--discard-unexported", "--json" });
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

fn assertV2OkEnvelope(val: std.json.Value, expected_cmd: []const u8) !std.json.ObjectMap {
    const obj = val.object;
    try std.testing.expect(obj.get("ok").?.bool);
    try std.testing.expectEqual(@as(i64, 2), obj.get("schema_version").?.integer);
    try std.testing.expectEqualStrings(expected_cmd, obj.get("command").?.string);
    try std.testing.expect(obj.get("warnings").? == .array);
    return obj.get("data").?.object;
}

test "E2E 22: frozen v2 JSON envelopes, sys pool init validation/Linux guard, and restore future-mtime clamp" {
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
        const data = try assertV2OkEnvelope(j.value, "version");
        try std.testing.expect(data.get("sqlite_version") != null);
    }

    // 2. sys pool init validation errors & macOS POOL_LINUX_ONLY guard.
    for ([_][]const [:0]const u8{
        &.{ "metafs", "sys", "pool", "init", "--size", "512K", "--json" },
        &.{ "metafs", "sys", "pool", "init", "--size", "512", "--json" },
        &.{ "metafs", "sys", "pool", "init", "--size", "0G", "--json" },
        &.{ "metafs", "sys", "pool", "init", "--size", "255M", "--fs", "btrfs", "--json" },
        &.{ "metafs", "sys", "pool", "init", "--fs", "xfs", "--size", "299M", "--json" },
    }) |argv| {
        const r = try h.runCli(argv);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("ok").?.bool);
        try std.testing.expectEqual(@as(i64, 2), j.value.object.get("schema_version").?.integer);
        try std.testing.expectEqualStrings("INVALID_ARGUMENT", j.value.object.get("error").?.object.get("code").?.string);
    }

    if (@import("builtin").os.tag != .linux) {
        const r = try h.runCli(&.{ "metafs", "sys", "pool", "init", "--size", "512M", "--fs", "btrfs", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("ok").?.bool);
        try std.testing.expectEqual(@as(i64, 2), j.value.object.get("schema_version").?.integer);
        try std.testing.expectEqualStrings("sys pool init", j.value.object.get("command").?.string);
        try std.testing.expectEqualStrings("POOL_LINUX_ONLY", j.value.object.get("error").?.object.get("code").?.string);
    }

    // 3. Frozen v2 JSON envelopes across core commands + fast subdir discovery.
    const sub_dir = try Dir.path.join(gpa, &.{ h.repo_root, "nested_cwd" });
    defer gpa.free(sub_dir);
    try Dir.cwd().createDirPath(h.io, sub_dir);

    var ws_work_path: []u8 = &.{};
    defer if (ws_work_path.len > 0) gpa.free(ws_work_path);
    var create_backend: []u8 = &.{};
    defer if (create_backend.len > 0) gpa.free(create_backend);

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "cpp", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "sys init");
    }
    {
        const r = try h.runCliInDir(sub_dir, &.{ "metafs", "create", "skew-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "create");
        ws_work_path = try gpa.dupe(u8, data.get("work_path").?.string);
        create_backend = try gpa.dupe(u8, data.get("backend_used").?.string);
    }
    {
        const r = try h.runCliInDir(sub_dir, &.{ "metafs", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "ls");
        const nodes = data.get("workspaces").?.array.items;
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
        const r = try h.runCli(&.{ "metafs", "refs", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "refs");
    }
    {
        const r = try h.runCli(&.{ "metafs", "status", "skew-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "status");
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
        _ = try assertV2OkEnvelope(j.value, "diff");
    }
    {
        const r = try h.runCli(&.{ "metafs", "snap", "skew-ws", "-m", "v1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "snap");
    }
    {
        const r = try h.runCli(&.{ "metafs", "env", "skew-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "env");
    }
    {
        const r = try h.runCli(&.{ "metafs", "exec", "skew-ws", "--dry-run", "--json", "--", "echo", "hi" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "exec");
    }
    {
        const r = try h.runCli(&.{ "metafs", "export", "skew-ws", "--branch", "metafs/e2e22", "-m", "exp", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "export");
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "sys doctor");
    }

    // 4. +120s future-dated ephemeral artifact mtime clamp on real restore.
    try h.writeFile(ws_work_path, "build/out.ninja", "phony\n");
    const artifact_abs = try Dir.path.join(gpa, &.{ ws_work_path, "build/out.ninja" });
    defer gpa.free(artifact_abs);
    const future_ns: i128 = @as(i128, @intCast(Io.Clock.real.now(h.io).toNanoseconds())) + 120_000_000_000;
    try Dir.cwd().setTimestamps(h.io, artifact_abs, .{
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(future_ns)) },
    });
    try h.writeFile(ws_work_path, "src.txt", "v2\n");

    {
        const r = try h.runCli(&.{ "metafs", "restore", "skew-ws", "skew-ws@base", "--discard-changes", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "restore");
        const st = try Dir.cwd().statFile(h.io, artifact_abs, .{ .follow_symlinks = false });
        try std.testing.expect(st.mtime.toNanoseconds() > @as(i96, @intCast(future_ns - 5_000_000_000)));
    }

    {
        const r = try h.runCli(&.{ "metafs", "restore", "skew-ws", "skew-ws@base", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const after_ns: i128 = @intCast(Io.Clock.real.now(h.io).toNanoseconds());

        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "restore");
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

    // 5. rm & sys gc envelopes.
    {
        const r = try h.runCli(&.{ "metafs", "rm", "skew-ws", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "rm");
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "sys gc");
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "cpp", "--json" });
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

    // 1. Symlink out -> outside_dir must NOT be scanned or clamped on restore.
    const link_abs = try Dir.path.join(gpa, &.{ sym_work, "out" });
    defer gpa.free(link_abs);
    try Dir.cwd().symLink(h.io, outside_dir, link_abs, .{ .is_directory = true });
    try h.writeFile(sym_work, "src.txt", "v1\n");

    {
        const r = try h.runCli(&.{ "metafs", "restore", "sym-ws", "sym-ws@base", "--discard-changes", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "restore", "sym-ws", "sym-ws@base", "--discard-changes", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "rust", "--json" });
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

    // 1. Dirty workspace sys warm --dry-run writes 0 Git objects.
    try h.writeFile(w_work, "src/main.rs", "fn main() { println!(\"DIRTY\"); }\n");
    const objs_before_dirty = try countFilesInDir(gpa, h.io, obj_dir);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "w-warm", "--offline", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("DIRTY_WORKTREE", j.value.object.get("error").?.object.get("code").?.string);
    }
    const objs_after_dirty = try countFilesInDir(gpa, h.io, obj_dir);
    try std.testing.expectEqual(objs_before_dirty, objs_after_dirty);

    // 2. Clean workspace sys warm --dry-run writes 0 Git objects.
    try h.writeFile(w_work, "src/main.rs", "fn main() { println!(\"OK\"); }\n");
    const objs_before_clean = try countFilesInDir(gpa, h.io, obj_dir);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "w-warm", "--offline", "--dry-run", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "w-warm", "--offline", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys warm");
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
    const tmp_sentinel_rel = "warm/rust-warm-target/.tmp-active-test/sentinel.txt";
    const repo_store = try h.repoStorePath(gpa);
    defer gpa.free(repo_store);
    try h.writeFile(repo_store, tmp_sentinel_rel, "live-warm\n");
    const store_mod = @import("store");
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    const locks_dir = try h.projectLocksDir(gpa);
    defer gpa.free(locks_dir);
    var db = try store_mod.Db.openFile(db_z);
    defer db.close();
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    const rlocks_dir = try h.resourcesLocksDir(gpa);
    defer gpa.free(rlocks_dir);
    var rdb = try store_mod.Db.openFile(rdb_z);
    defer rdb.close();
    try rdb.initHostResourcesSchema();
    const w_node_id = blk: {
        const r = try h.runCli(&.{ "metafs", "status", "w-warm", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        break :blk try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
    };
    defer gpa.free(w_node_id);
    var w_rec = (try h.getHydratedWs(gpa, &db, w_node_id)).?;
    defer w_rec.deinit(gpa);
    const w_tok = w_rec.host_alloc_token orelse w_node_id;
    const active_slot = try store_mod.acquireBuildSlot(gpa, h.io, &rdb, rlocks_dir, .{
        .owner_token = w_tok,
        .repo_db = &db,
        .repo_node_id = w_node_id,
        .repo_locks_dir = locks_dir,
        .requested_jobs = 1,
        .mem_per_job_mb = 256,
        .max_jobs_per_ws = 4,
        .timeout_ms = 5000,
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
    try store_mod.bindBuildSlotToChildPgid(h.io, &rdb, rlocks_dir, active_slot.slot_id, dead_pgid, dead_start_ms);

    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--purge-warm-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys gc");
        try std.testing.expect(data.get("purge_warm_cache").?.bool);
        try std.testing.expect(data.get("warm_caches_purged").?.integer >= 1);
    }
    const still_active = try store_mod.listActiveBuildSlots(gpa, &rdb);
    defer store_mod.freeRecords(store_mod.BuildSlotLeaseRecord, gpa, still_active);
    var saw_slot = false;
    for (still_active) |rec| {
        if (rec.slot_id == active_slot.slot_id) saw_slot = true;
    }
    try std.testing.expect(saw_slot);
    try std.testing.expect(!h.fileExists(cache_dir, "manifest.json"));
    try std.testing.expect(h.fileExists(repo_store, tmp_sentinel_rel));

    try store_mod.releaseBuildSlot(h.io, &rdb, rlocks_dir, active_slot.slot_id);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--purge-warm-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys gc");
        try std.testing.expectEqual(@as(i64, 1), data.get("warm_caches_purged").?.integer);
    }
    try std.testing.expect(!h.fileExists(repo_store, tmp_sentinel_rel));

    // 5. Concurrent sys gc --purge-warm-cache loop while sys warm builds and promotes manifest.json.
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
                const rc = cli.runWithEnv(alloc, io, env_map, repo_root, &.{ "metafs", "sys", "gc", "--purge-warm-cache", "--json" }, &out_w.writer, &err_w.writer);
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
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "w-warm", "--offline", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        stop_gc.store(true, .release);
        gc_thread.join();
        gc_joined = true;
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys warm");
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
        const data = try assertV2OkEnvelope(j.value, "version");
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
        const r = try h.runCli(&.{ "metafs", "sys", "pool", "init", "--size", "512M", "--fs", "btrfs", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("ok").?.bool);
        try std.testing.expectEqualStrings("sys pool init", j.value.object.get("command").?.string);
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

test "E2E 26: exhaustive CLI v2 command x 4 NodeStates + host rejection matrix" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var head_sha_buf: [40]u8 = undefined;
    {
        var head_res = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
        defer head_res.deinit(gpa);
        head_sha_buf = git.parseShaHex(head_res.stdout).?;
    }

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();

    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);

    // Seed creating, deleting, and corrupted workspaces (no pruned, no host_root!).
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
            .base_commit_sha = &head_sha_buf,
            .cursor_commit_sha = &head_sha_buf,
            .origin_kind = .host,
            .created_at_ms = 1,
            .updated_at_ms = 1,
        });
    }

    // `host` is rejected on workspace-only commands with INVALID_NAME (exit 2).
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "snap", "host", "-m", "x", "--json" }, .usage_or_config, "INVALID_NAME");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "host", "host@HEAD", "--json" }, .usage_or_config, "INVALID_NAME");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", "host", "--branch", "metafs/x", "-m", "x", "--json" }, .usage_or_config, "INVALID_NAME");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "exec", "host", "--json", "--", "true" }, .usage_or_config, "INVALID_NAME");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "warm", "host", "--dry-run", "--json" }, .usage_or_config, "INVALID_NAME");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "host", "--json" }, .usage_or_config, "INVALID_NAME");
    // `host` IS a valid source for `create --from host` / `fork host <name>`!
    {
        const r = try h.runCli(&.{ "metafs", "fork", "host", "from-host-ok", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const non_ready = [_][:0]const u8{ "ws-creating", "ws-deleting", "ws-corrupted" };
    for (non_ready) |ws| {
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "snap", ws, "-m", "x", "--json" }, .state_conflict, "INVALID_STATE");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", ws, "ws-creating@base", "--json" }, .state_conflict, "INVALID_STATE");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", ws, "--branch", "metafs/x", "-m", "x", "--json" }, .state_conflict, "INVALID_STATE");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "exec", ws, "--json", "--", "true" }, .state_conflict, "INVALID_STATE");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "warm", ws, "--dry-run", "--json" }, .state_conflict, "INVALID_STATE");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "fork", ws, "child-x", "--json" }, .state_conflict, "INVALID_STATE");
    }

    // `creating -> deleting` is illegal in v2 (`INVALID_STATE`); `corrupted` and `deleting` are removable.
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "ws-creating", "--json" }, .state_conflict, "INVALID_STATE");
    for ([_][:0]const u8{ "ws-corrupted", "ws-deleting" }) |nm| {
        const r = try h.runCli(&.{ "metafs", "rm", nm, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    // `ws-creating` becomes `corrupted` after `sys doctor --repair`, then `rm` removes it cleanly.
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
}

test "E2E 27: TLA+ bug regressions & full sys doctor OpType recovery matrix" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();

    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);

    // Live fork blocked while parent has pending op, without creating head ref.
    try h.writeFile(parent_work, "src.txt", "dirty-before-fork\n");
    try store.beginOp(&db, "op_parent_busy01", repo_rec.repo_id, parent_id, .snap, "write_snap", "{}", store.currentPid(), 1);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "fork", "parent", "kid-blocked", "--json" }, .state_conflict, "NODE_BUSY");
    try std.testing.expect((try store.getWorkspaceByName(gpa, &db, repo_rec.repo_id, "kid-blocked")) == null);
    {
        const p_head_ref = try git.formatHeadRef(gpa, parent_id);
        defer gpa.free(p_head_ref);
        var rev = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", p_head_ref }, true, &h.env_map);
        defer rev.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), rev.exit_code);
    }

    // Clear op -> live fork auto-snaps parent under a committed op_journal `.snap` row.
    try store.finishOp(&db, "op_parent_busy01", .aborted, "cleared", 2);
    {
        const r = try h.runCli(&.{ "metafs", "fork", "parent", "kid-ok", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const snaps = j.value.object.get("effects").?.object.get("snapshots_created").?.array.items;
        var saw_auto = false;
        for (snaps) |s| {
            if (std.mem.eql(u8, s.object.get("reason").?.string, "auto_snap_source")) saw_auto = true;
        }
        try std.testing.expect(saw_auto);
    }
    const auto_snap_ops = try db.queryInt(
        "SELECT COUNT(*) FROM op_journal WHERE op_type = 'snap' AND status = 'committed' AND step = 'ref_written';",
    );
    try std.testing.expect(auto_snap_ops >= 1);

    // Full doctor OpType matrix: .create orphan base ref, .snap non-ready orphan head ref,
    // .restore & .export dead ops -> aborted.
    const c_n = "ws_doc_create001";
    const c_ref = try git.formatBaseRef(gpa, c_n);
    defer gpa.free(c_ref);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, c_ref, git.parseShaHex(parent_base_sha).?, git.zero_sha, &h.env_map);
    const c_pl = try std.fmt.allocPrint(gpa, "{{\"seq\":0,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\"}}", .{ c_ref, git.zero_sha });
    defer gpa.free(c_pl);
    try store.insertWorkspace(&db, .{
        .node_id = c_n, .repo_id = repo_rec.repo_id, .name = "doc-create",
        .state = .corrupted, .backend_used = .apfs_clonefile, .work_path = "/tmp/nonexistent",
        .index_path = "/tmp/nonexistent-index", .base_commit_sha = parent_base_sha, .cursor_commit_sha = parent_base_sha,
        .origin_kind = .host, .created_at_ms = 1, .updated_at_ms = 1,
    });
    try store.beginOp(&db, "op_doc_create001", repo_rec.repo_id, c_n, .create, "ref_written", c_pl, 999_999_999, 1);

    const sn_n = "ws_doc_snap_nr01";
    try store.insertWorkspace(&db, .{
        .node_id = sn_n, .repo_id = repo_rec.repo_id, .name = "doc-snap-nr",
        .state = .corrupted, .backend_used = .apfs_clonefile, .work_path = "/tmp/nonexistent",
        .index_path = "/tmp/nonexistent-index", .base_commit_sha = parent_base_sha, .cursor_commit_sha = parent_base_sha,
        .origin_kind = .host, .created_at_ms = 1, .updated_at_ms = 1,
    });
    const bad_head_ref = try git.formatHeadRef(gpa, sn_n);
    defer gpa.free(bad_head_ref);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, bad_head_ref, git.parseShaHex(parent_base_sha).?, git.zero_sha, &h.env_map);
    const bad_snap_pl = try std.fmt.allocPrint(gpa, "{{\"seq\":1,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\"}}", .{ bad_head_ref, git.zero_sha });
    defer gpa.free(bad_snap_pl);
    try store.beginOp(&db, "op_doc_snap_nr01", repo_rec.repo_id, sn_n, .snap, "ref_written", bad_snap_pl, 999_999_999, 2);
    try store.markOpStatus(&db, "op_doc_snap_nr01", .needs_doctor, "non-ready", 2);

    try store.beginOp(&db, "op_doc_rs0000001", repo_rec.repo_id, null, .restore, "checkout", "{}", 999_999_999, 5);
    try store.beginOp(&db, "op_doc_ex0000001", repo_rec.repo_id, null, .@"export", "export_branch", "{}", 999_999_999, 6);

    // Live-PID creating node + orphan temp dir -> repair skips live node and reports healthy=true.
    try store.insertWorkspace(&db, .{
        .node_id = "ws_live_create01", .repo_id = repo_rec.repo_id, .name = "live-creating",
        .state = .creating, .backend_used = .apfs_clonefile, .work_path = "/tmp/live",
        .index_path = "/tmp/live-index", .base_commit_sha = parent_base_sha, .cursor_commit_sha = parent_base_sha,
        .origin_kind = .host, .created_at_ms = 1, .updated_at_ms = 1,
    });
    try store.beginOp(&db, "op_live_create01", repo_rec.repo_id, "ws_live_create01", .create, "clone_tree", "{}", store.currentPid(), 7);
    const tmp_live = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".work.tmp.live" });
    defer gpa.free(tmp_live);
    try Dir.cwd().createDirPath(h.io, tmp_live);
    try backdatePathMtimeHours(h.io, tmp_live, 2);

    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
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

    const st_c = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_doc_create001';")).?;
    defer gpa.free(st_c);
    try std.testing.expectEqualStrings("aborted", st_c);
    const st_sn = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_doc_snap_nr01';")).?;
    defer gpa.free(st_sn);
    try std.testing.expectEqualStrings("aborted", st_sn);
    const st_rs = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_doc_rs0000001';")).?;
    defer gpa.free(st_rs);
    try std.testing.expectEqualStrings("aborted", st_rs);
    const st_ex = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_doc_ex0000001';")).?;
    defer gpa.free(st_ex);
    try std.testing.expectEqualStrings("aborted", st_ex);
    var live_node = (try h.getHydratedWs(gpa, &db, "ws_live_create01")).?;
    defer live_node.deinit(gpa);
    try std.testing.expectEqual(core.NodeState.creating, live_node.state);
    // Orphan refs dropped.
    for ([_][]const u8{ c_ref, bad_head_ref }) |rname| {
        var check = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", rname }, true, &h.env_map);
        defer check.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), check.exit_code);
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
        const data = j.value.object.get("data").?.object;
        wt_ws_work = try gpa.dupe(u8, data.get("work_path").?.string);
    }
    defer gpa.free(wt_ws_work);
    try std.testing.expect(!h.fileExists(wt_ws_work, ".git"));

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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

    // Edit, snap, and run `git pack-refs --all && git gc --prune=now` -> commits survive!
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

    // Export protections across linked worktree and main worktree.
    try expectCliErrorCode(gpa, &h, wt_dir, &.{ "metafs", "export", "wt-ws", "--branch", "main", "--allow-branch-namespace", "-m", "bad", "--json" }, .git_conflict, "CHECKED_OUT_BRANCH_CONFLICT");
    try expectCliErrorCode(gpa, &h, wt_dir, &.{ "metafs", "export", "wt-ws", "--branch", "wt-feat", "--allow-branch-namespace", "-m", "bad", "--json" }, .git_conflict, "CANNOT_OVERWRITE_HOST_HEAD");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", "main-ws", "--branch", "wt-feat", "--allow-branch-namespace", "-m", "bad", "--json" }, .git_conflict, "CHECKED_OUT_BRANCH_CONFLICT");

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
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", "main-ws", "--branch", "metafs/reb-target", "-m", "blocked", "--json" }, .git_conflict, "CHECKED_OUT_BRANCH_CONFLICT");

    // CHERRY_PICK_HEAD and REVERT_HEAD record merging host_dirty_state.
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

test "E2E 29: 50 linear snaps converge to 2 refs, survive host gc, restore, create --from, and O(1) rm leaves 0 refs" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);

    var seq: usize = 1;
    while (seq <= 50) : (seq += 1) {
        const content = try std.fmt.allocPrint(gpa, "step-{d}\n", .{seq});
        defer gpa.free(content);
        try h.writeFile(ws_work, "src.txt", content);
        const msg = try std.fmt.allocPrintSentinel(gpa, "c{d}", .{seq}, 0);
        defer gpa.free(msg);
        const r = try h.runCli(&.{ "metafs", "snap", "lin50", "-m", msg, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const node_prefix = try std.fmt.allocPrint(gpa, "refs/metafs/nodes/{s}", .{ws_id});
    defer gpa.free(node_prefix);
    try std.testing.expectEqual(@as(usize, 2), try countRefsUnder(gpa, h.io, repo_rec.git_dir_path, node_prefix, &h.env_map));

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
        const sel = try std.fmt.allocPrintSentinel(gpa, "lin50@ckpt-{d}", .{target_seq}, 0);
        defer gpa.free(sel);
        const r = try h.runCli(&.{ "metafs", "restore", "lin50", sel, "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const got = try h.readFile(ws_work, "src.txt");
        defer gpa.free(got);
        const exp = try std.fmt.allocPrint(gpa, "step-{d}\n", .{target_seq});
        defer gpa.free(exp);
        try std.testing.expectEqualStrings(exp, got);
    }

    var fork_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "lin50-fork", "--from", "lin50@ckpt-17", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "rm", nm, "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, repo_rec.git_dir_path, "refs/metafs", &h.env_map));
}

test "E2E 30: restore divergence branch/<seq>, host gc survival, and doctor --repair snap crash boundaries" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);

    // Build ckpt-1 -> ckpt-2, restore to ckpt-1, snap ckpt-3 (creates branch/2) -> ckpt-4.
    for ([_]struct { text: []const u8, msg: [:0]const u8 }{
        .{ .text = "v1\n", .msg = "c1" },
        .{ .text = "v2\n", .msg = "c2" },
    }) |s| {
        try h.writeFile(p_work, "src.txt", s.text);
        const r = try h.runCli(&.{ "metafs", "snap", "div-p", "-m", s.msg, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "div-p", "div-p@ckpt-1", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var branch_ref_written: ?[]u8 = null;
    defer if (branch_ref_written) |b| gpa.free(b);
    for ([_]struct { text: []const u8, msg: [:0]const u8 }{
        .{ .text = "v3-branch\n", .msg = "c3" },
        .{ .text = "v4-branch\n", .msg = "c4" },
    }) |s| {
        try h.writeFile(p_work, "src.txt", s.text);
        const r = try h.runCli(&.{ "metafs", "snap", "div-p", "-m", s.msg, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        if (j.value.object.get("data").?.object.get("branch_ref_written")) |br| {
            if (br == .string) branch_ref_written = try gpa.dupe(u8, br.string);
        }
    }
    try std.testing.expect(branch_ref_written != null);
    try std.testing.expect(std.mem.indexOf(u8, branch_ref_written.?, "/branch/2") != null);

    const p_prefix = try std.fmt.allocPrint(gpa, "refs/metafs/nodes/{s}", .{p_id});
    defer gpa.free(p_prefix);
    try std.testing.expectEqual(@as(usize, 3), try countRefsUnder(gpa, h.io, repo_rec.git_dir_path, p_prefix, &h.env_map));

    // Create children from branch/2-protected ckpt-2 AND ckpt-3.
    var kid2_work: []u8 = undefined;
    var kid3_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "kid2", "--from", "div-p@ckpt-2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        kid2_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(kid2_work);
    {
        const r = try h.runCli(&.{ "metafs", "create", "kid3", "--from", "div-p@ckpt-3", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        kid3_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(kid3_work);

    // Crash boundary 1: orphan branch/99 created before `head` advanced -> doctor deletes orphan branch ref and aborts op.
    const p_head_name = try git.formatHeadRef(gpa, p_id);
    defer gpa.free(p_head_name);
    const head_sha_arr = (try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, p_head_name, &h.env_map)).?;
    const orphan_br = try git.formatBranchRef(gpa, p_id, 99);
    defer gpa.free(orphan_br);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, orphan_br, head_sha_arr, git.zero_sha, &h.env_map);
    const c1_pl = try std.fmt.allocPrint(
        gpa,
        "{{\"seq\":5,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\",\"pin_ref\":\"{s}\",\"pin_sha\":\"{s}\"}}",
        .{ p_head_name, head_sha_arr, orphan_br, head_sha_arr },
    );
    defer gpa.free(c1_pl);
    try store.beginOp(&db, "op_t3_crash_br1", repo_rec.repo_id, p_id, .snap, "write_snap", c1_pl, 999_999_999, 1);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const st_c1 = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id='op_t3_crash_br1';")).?;
    defer gpa.free(st_c1);
    try std.testing.expectEqualStrings("aborted", st_c1);
    {
        var check = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "rev-parse", "--verify", "-q", orphan_br }, true, &h.env_map);
        defer check.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), check.exit_code);
    }

    // Crash boundary 2: `head` advanced + `branch/4` created -> doctor adopts seq=5!
    var c1_rec = (try store.getSnapshotCacheBySeq(gpa, &db, p_id, 1)).?;
    defer c1_rec.deinit(gpa);
    const br4_ref = try git.formatBranchRef(gpa, p_id, 4);
    defer gpa.free(br4_ref);
    const c1_tree = try git.resolveTreeSha(gpa, h.io, repo_rec.git_dir_path, git.parseShaHex(c1_rec.git_commit_sha).?, &h.env_map);
    var adopted_commit_res = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "commit-tree", &c1_tree, "-p", c1_rec.git_commit_sha, "-m", "crash-adopt-5" }, false, &h.env_map);
    defer adopted_commit_res.deinit(gpa);
    const adopted_sha = git.parseShaHex(adopted_commit_res.stdout).?;
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, br4_ref, head_sha_arr, git.zero_sha, &h.env_map);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, p_head_name, adopted_sha, head_sha_arr, &h.env_map);
    const c2_pl = try std.fmt.allocPrint(
        gpa,
        "{{\"seq\":5,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\",\"parent_sha\":\"{s}\",\"pin_ref\":\"{s}\",\"pin_sha\":\"{s}\",\"message\":\"adopted-5\"}}",
        .{ p_head_name, head_sha_arr, c1_rec.git_commit_sha, br4_ref, head_sha_arr },
    );
    defer gpa.free(c2_pl);
    try store.beginOp(&db, "op_t3_crash_adpt", repo_rec.repo_id, p_id, .snap, "write_snap", c2_pl, 999_999_999, 2);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ckpt5 = (try store.getSnapshotCacheBySeq(gpa, &db, p_id, 5)).?;
    defer ckpt5.deinit(gpa);
    try std.testing.expectEqualStrings(&adopted_sha, ckpt5.git_commit_sha);

    // O(1) rm div-p + host gc: kid2 & kid3 own their own base refs and survive!
    {
        const r = try h.runCli(&.{ "metafs", "rm", "div-p", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, repo_rec.git_dir_path, p_prefix, &h.env_map));
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    const k2 = try h.readFile(kid2_work, "src.txt");
    defer gpa.free(k2);
    try std.testing.expectEqualStrings("v2\n", k2);
    const k3 = try h.readFile(kid3_work, "src.txt");
    defer gpa.free(k3);
    try std.testing.expectEqualStrings("v3-branch\n", k3);

    for ([_][:0]const u8{ "kid2", "kid3" }) |nm| {
        const r = try h.runCli(&.{ "metafs", "rm", nm, "--discard-unexported", "--json" });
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
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "sys", "init", "--json" });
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

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var node_rec = (try h.getHydratedWs(gpa, &db, ws_id)).?;
    defer node_rec.deinit(gpa);
    const index_path = node_rec.index_path;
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
            \\"$REAL_METAFS_BIN" snap shim-ws -m from-shimmed-shell --json
            \\"$REAL_METAFS_BIN" create from-shim-ws --json >/dev/null
            \\"$REAL_METAFS_BIN" rm from-shim-ws --discard-unexported --json >/dev/null
            \\"$REAL_METAFS_BIN" sys gc --json >/dev/null
            \\"$REAL_METAFS_BIN" sys doctor --repair --json >/dev/null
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
    const e31_rs = try h.repoStorePath(gpa);
    defer gpa.free(e31_rs);
    const shim_dir = try Dir.path.join(gpa, &.{ e31_rs, "shims", "readonly" });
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
            "set -eu\n{s}\ntest \"$(git rev-parse --show-toplevel)\" = \"{s}\"\n(cd \"{s}\" && \"{s}\" restore shim-ws shim-ws@ckpt-1 --discard-changes --json >/dev/null)\nset +e\ngit commit -m nope >/dev/null 2>&1\nrc=$?\ntest \"$rc\" -eq 126\n",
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
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "sys", "init", "--json" });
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

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var node_rec = (try h.getHydratedWs(gpa, &db, ws_id)).?;
    defer node_rec.deinit(gpa);
    const index_path = node_rec.index_path;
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
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "metafs snap") != null);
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
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "metafs snap") != null);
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

test "E2E 33: needs_doctor blocks writes, pre-ref fail aborts, sys doctor checks SHA mismatch and revert_ok" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);
    var node_rec = (try h.getHydratedWs(gpa, &db, ws_id)).?;
    defer node_rec.deinit(gpa);

    // Build ckpt-1 -> ckpt-2, restore to ckpt-1 so workspace is divergent.
    try h.writeFile(ws_work, "src.txt", "c1\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "ws-c", "-m", "c1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.writeFile(ws_work, "src.txt", "c2\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "ws-c", "-m", "c2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "ws-c", "ws-c@ckpt-1", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // 1. Insert needs_doctor op: snap, restore, export, rm MUST all fail with NODE_BUSY.
    try store.beginOp(&db, "op_nd_block", repo_rec.repo_id, ws_id, .snap, "write_snap", "{}", 999_999_999, 10);
    try store.finishOp(&db, "op_nd_block", .needs_doctor, "blocked", 11);
    for ([_][]const [:0]const u8{
        &.{ "metafs", "snap", "ws-c", "-m", "x", "--json" },
        &.{ "metafs", "restore", "ws-c", "ws-c@base", "--json" },
        &.{ "metafs", "export", "ws-c", "--branch", "metafs/blk", "-m", "blocked", "--json" },
        &.{ "metafs", "rm", "ws-c", "--discard-unexported", "--json" },
    }) |argv| {
        const r = try h.runCli(argv);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "NODE_BUSY") != null);
    }
    try store.finishOp(&db, "op_nd_block", .aborted, "cleared", 12);

    // 2. Pre-ref-publish snap error on divergent workspace MUST mark op `aborted`, NOT `needs_doctor`.
    const orig_idx = try Dir.cwd().readFileAlloc(h.io, node_rec.index_path, gpa, .limited(1024 * 1024));
    defer gpa.free(orig_idx);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = node_rec.index_path, .data = "NOPE_CORRUPT_INDEX" });
    try h.writeFile(ws_work, "src.txt", "c3-fail\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "ws-c", "-m", "fail-pre-ref", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expect(r.code != .ok);
    }
    {
        const st_fail = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_type='snap' ORDER BY started_at_ms DESC LIMIT 1;")).?;
        defer gpa.free(st_fail);
        try std.testing.expectEqualStrings("aborted", st_fail);
    }
    try Dir.cwd().writeFile(h.io, .{ .sub_path = node_rec.index_path, .data = orig_idx });

    // 3. Doctor revert_ok == false MUST preserve branch/<seq> ref and keep op `needs_doctor`.
    const head_ref_name = try git.formatHeadRef(gpa, ws_id);
    defer gpa.free(head_ref_name);
    const head_sha_arr = (try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, head_ref_name, &h.env_map)).?;
    const c1_rec = (try store.getSnapshotCacheBySeq(gpa, &db, ws_id, 1)).?;
    var c1_mut = c1_rec;
    defer c1_mut.deinit(gpa);
    try store.transitionWorkspaceState(&db, ws_id, .ready, .corrupted, 24);
    const br98 = try git.formatBranchRef(gpa, ws_id, 98);
    defer gpa.free(br98);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, br98, head_sha_arr, git.zero_sha, &h.env_map);
    const rv_pl = try std.fmt.allocPrint(
        gpa,
        "{{\"seq\":6,\"git_ref\":\"{s}\",\"expected_old_sha\":\"{s}\",\"pin_ref\":\"{s}\",\"pin_sha\":\"{s}\"}}",
        .{ head_ref_name, c1_mut.git_commit_sha, br98, head_sha_arr },
    );
    defer gpa.free(rv_pl);
    try store.beginOp(&db, "op_rv_fail", repo_rec.repo_id, ws_id, .snap, "write_snap", rv_pl, 999_999_999, 25);
    try store.finishOp(&db, "op_rv_fail", .needs_doctor, "rv-fail", 26);
    const head_lock = try std.fmt.allocPrint(gpa, "{s}/{s}.lock", .{ repo_rec.git_dir_path, head_ref_name });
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
}

test "E2E 34: Item D regression - reject ws_root inside/equal to repo and --from path:<parent_of_ws_root>" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    const nested_ws = try Dir.path.join(gpa, &.{ h.repo_root, "ws" });
    defer gpa.free(nested_ws);
    const nested_ws_z = try gpa.dupeZ(u8, nested_ws);
    defer gpa.free(nested_ws_z);
    const repo_root_z = try gpa.dupeZ(u8, h.repo_root);
    defer gpa.free(repo_root_z);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--ws-root", nested_ws_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "INVALID_PATH") != null);
        try std.testing.expect(!h.fileExists(h.repo_root, "ws"));
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--ws-root", repo_root_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "INVALID_PATH") != null);
    }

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
    {
        const r = try h.runCli(&.{ "metafs", "create", "bad-self", "--from", ws_parent_from_z, "--allow-cross-fs-copy", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "TARGET_NOT_FOUND") != null);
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
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "sys", "init", "--json" });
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

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var node_rec = (try h.getHydratedWs(gpa, &db, ws_id)).?;
    defer node_rec.deinit(gpa);
    const index_path = node_rec.index_path;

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
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "sys", "init", "--json" });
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

    // Ensure `<repo>/.metafs/shims/readonly/git` symlink pointing at `test_bin` exists.
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "env", "shim-unset-ws", "--git-shim=readonly", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    const e34_rs = try h.repoStorePath(gpa);
    defer gpa.free(e34_rs);
    const shim_dir = try Dir.path.join(gpa, &.{ e34_rs, "shims", "readonly" });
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
        &.{ "snap", "shim-unset-ws", "-m", "after-unset", "--json" },
        &.{ "sys", "gc", "--json" },
    }) |argv| {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &bad_env, argv);
        defer r.deinit(gpa);
        if (r.exit_code != 0) {
            std.debug.print("E2E 36 failed `{s}`: rc={d} stdout={s} stderr={s}\n", .{ argv[0], r.exit_code, r.stdout, r.stderr });
        }
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
}

test "E2E 37: locked orphan base ref fails cmdRm with GIT_FAILED and marks corrupted + needs_doctor" {
    const gpa = std.testing.allocator;
    const store = @import("store");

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
    const head_sha = (try git.readHeadSha(gpa, h.io, h.repo_root, repo_rec.git_dir_path, &h.env_map)).?;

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
    defer Dir.cwd().deleteFile(h.io, lock_path) catch {};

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
}

test "E2E 38: leases inspection, --revoke-lease --ack-unsafe, nested pooled exec guard, and reused-PID op doctor" {
    const gpa = std.testing.allocator;
    const store = @import("store");

    var h = try Harness.init(gpa);
    defer h.deinit();

    // 1. `metafs leases` before init MUST be read-only and not create METAFS_HOME or state.db.
    const db_plain = try h.projectDbPath(gpa);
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);
    var ws_node = (try store.getWorkspaceByName(gpa, &db, repo_rec.repo_id, "w-lease")).?;
    defer ws_node.deinit(gpa);

    // 2. CLI validation for `sys lease revoke`.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "lease", "revoke", "0", "--ack-unsafe", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "INVALID_ARGUMENT") != null);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "lease", "revoke", "1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "ACK_UNSAFE_REQUIRED") != null);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "lease", "revoke", "99999", "--ack-unsafe", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "LEASE_NOT_FOUND") != null);
    }

    // 3. Populate one live lease + one dead lease; verify `metafs leases --json` classifies both.
    const my_pid = store.currentPid();
    const my_start = store.getProcessStartTimeMs(my_pid) orelse return error.TestUnexpectedResult;
    const locks_dir = try h.projectLocksDir(gpa);
    defer gpa.free(locks_dir);
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    const rlocks_dir = try h.resourcesLocksDir(gpa);
    defer gpa.free(rlocks_dir);
    var rdb = try store.Db.openFile(rdb_z);
    defer rdb.close();
    try rdb.initHostResourcesSchema();
    const w_lease_tok = ws_node.host_alloc_token orelse ws_node.node_id;
    const live_slot = try store.acquireBuildSlot(gpa, h.io, &rdb, rlocks_dir, .{
        .owner_token = w_lease_tok,
        .repo_db = &db,
        .repo_node_id = ws_node.node_id,
        .repo_locks_dir = locks_dir,
        .requested_jobs = 1,
        .global_max_jobs_override = 4,
        .lease_mode = .pooled,
    });
    try rdb.exec(
        "INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode) " ++
            "VALUES (999999999, 1000, 0, 0, NULL, 2, 1800, 5, 5, 'pooled');",
    );
    const dead_slot_id = rdb.lastInsertRowId();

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

    // 4. sys lease revoke --ack-unsafe --dry-run preserves row and emits audit warning.
    var live_id_buf: [32]u8 = undefined;
    const live_id_z = try std.fmt.bufPrintZ(&live_id_buf, "{d}", .{live_slot.slot_id});
    {
        const r = try h.runCli(&.{ "metafs", "sys", "lease", "revoke", live_id_z, "--ack-unsafe", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqual(live_slot.slot_id, data.get("slot_id").?.integer);
        try std.testing.expect(!data.get("lease_revoked").?.bool);
        const warnings = j.value.object.get("warnings").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), warnings.len);
        try std.testing.expect(std.mem.indexOf(u8, warnings[0].string, "AUDIT") != null);
    }

    // 5. Real sys lease revoke --ack-unsafe deletes row + emits audit warning to stderr in text mode.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "lease", "revoke", live_id_z, "--ack-unsafe" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "AUDIT: force-revoked build slot lease") != null);
    }
    // Re-revoking reports LEASE_NOT_FOUND.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "lease", "revoke", live_id_z, "--ack-unsafe", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "LEASE_NOT_FOUND") != null);
    }
    try rdb.exec("DELETE FROM build_slot_leases;");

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

    // 8. sys doctor uses unified isOpHolderAlive: live PID with stale start time (PID reuse) is treated as dead!
    try store.beginOpWithStartTime(&db, "op_reused_pid01", repo_rec.repo_id, ws_node.node_id, .snap, "write_snap", "{}", my_pid, my_start + 60_000, 100);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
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
            const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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
            const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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
            const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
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

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    {
        var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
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

    const nodes_before = try db.queryInt("SELECT COUNT(*) FROM workspaces;");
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
    try std.testing.expectEqual(nodes_before, try db.queryInt("SELECT COUNT(*) FROM workspaces;"));
    try std.testing.expectEqual(ws_entries_before, try countEntries(io, ws_root));
    try std.testing.expectEqual(rt_entries_before, try countEntries(io, rt_root));

    // Verify `metafs leases --json` emits all 9 required fields on a live lease.
    const locks_dir = try h.projectLocksDir(gpa);
    defer gpa.free(locks_dir);
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    const rlocks_dir = try h.resourcesLocksDir(gpa);
    defer gpa.free(rlocks_dir);
    var rdb = try store.Db.openFile(rdb_z);
    defer rdb.close();
    try rdb.initHostResourcesSchema();
    const slot = try store.acquireBuildSlot(gpa, io, &rdb, rlocks_dir, .{
        .owner_token = parent_id,
        .repo_db = &db,
        .repo_node_id = parent_id,
        .repo_locks_dir = locks_dir,
        .requested_jobs = 1,
        .global_max_jobs_override = 4,
        .lease_mode = .pooled,
    });
    defer store.releaseBuildSlot(io, &rdb, rlocks_dir, slot.slot_id) catch {};
    {
        const r = try h.runCli(&.{ "metafs", "leases", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const item = j.value.object.get("data").?.object.get("leases").?.array.items[0].object;
        const required_keys = [_][]const u8{
            "slot_id", "owner_token", "workspace_name", "holder_pid", "holder_pgid",
            "jobs_granted", "lease_mode", "acquired_at_ms", "alive_status",
        };
        for (required_keys) |k| {
            try std.testing.expect(item.get(k) != null);
        }
        try std.testing.expectEqual(slot.slot_id, item.get("slot_id").?.integer);
        try std.testing.expectEqualStrings(parent_id, item.get("owner_token").?.string);
        try std.testing.expectEqualStrings("alive", item.get("alive_status").?.string);
        try std.testing.expect(item.get("workspace_name").? == .null or item.get("workspace_name").? == .string);
    }

    // Verify `metafs leases --json` reads a pre-v2 DB without mutating its schema.
    const base_dir = Dir.path.dirname(h.metafs_home).?;
    const legacy_home = try Dir.path.join(gpa, &.{ base_dir, "legacy-home" });
    defer gpa.free(legacy_home);
    try Dir.cwd().createDirPath(io, legacy_home);
    const legacy_db_plain = try store.hostResourcesDbPath(gpa, legacy_home);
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
        try std.testing.expect(item.get("owner_token").? == .null);
    }
    {
        var ldb = try store.Db.openFileReadOnly(legacy_db_z);
        defer ldb.close();
        try std.testing.expect(!(try ldb.hasColumn("PRAGMA table_info(build_slot_leases);", "holder_pgid")));
    }
}

// ---------------------------------------------------------------------------
// MetaFS v1.0.0 / CLI v2 / JSON_SCHEMA_V2 / SQLite v4 E2E Suite (E2E 41-48)
// ---------------------------------------------------------------------------

fn assertEffectsObjectKeys(effects_val: std.json.Value) !std.json.ObjectMap {
    try std.testing.expect(effects_val == .object);
    const eff = effects_val.object;
    const keys = [_][]const u8{
        "snapshots_created",
        "refs_written",
        "refs_deleted",
        "workspaces_mutated",
        "facets_touched",
        "runtime_paths",
        "degradations",
    };
    for (keys) |k| {
        const v = eff.get(k) orelse return error.TestUnexpectedResult;
        try std.testing.expect(v == .array);
    }
    return eff;
}

test "E2E 41: SQLite v3 -> v4 auto-migration, MIGRATION_REQUIRES_QUIESCENT, pin-<seq> -> branch/<seq>, migrated pins, backup, and idempotent reopen" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(git_dir);
    const ws_root = try Dir.path.join(gpa, &.{ h.metafs_home, "repos", "repo_v3_000001", "ws" });
    defer gpa.free(ws_root);
    try Dir.cwd().createDirPath(h.io, ws_root);

    // Mint real Git commits so pinRefCas ^{commit} checks pass.
    var head_res = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
    defer head_res.deinit(gpa);
    const head_sha = git.parseShaHex(head_res.stdout).?;
    const head_tree = try git.resolveTreeSha(gpa, h.io, git_dir, head_sha, &h.env_map);
    var c1_res = try git.runBareGit(gpa, h.io, git_dir, &.{ "commit-tree", &head_tree, "-p", &head_sha, "-m", "v3-pruned-ckpt-1" }, false, &h.env_map);
    defer c1_res.deinit(gpa);
    const p_c1_sha = git.parseShaHex(c1_res.stdout).?;
    var c2_res = try git.runBareGit(gpa, h.io, git_dir, &.{ "commit-tree", &head_tree, "-p", &p_c1_sha, "-m", "v3-live-ckpt-2" }, false, &h.env_map);
    defer c2_res.deinit(gpa);
    const l_c2_sha = git.parseShaHex(c2_res.stdout).?;

    // Seed host Git refs matching v3 layout: pruned node head, live base/head/pin-2.
    try git.updateRefCas(gpa, h.io, git_dir, "refs/metafs/nodes/ws_v3_pruned1/head", p_c1_sha, git.zero_sha, &h.env_map);
    try git.updateRefCas(gpa, h.io, git_dir, "refs/metafs/nodes/ws_v3_live001/base", head_sha, git.zero_sha, &h.env_map);
    try git.updateRefCas(gpa, h.io, git_dir, "refs/metafs/nodes/ws_v3_live001/head", p_c1_sha, git.zero_sha, &h.env_map);
    try git.updateRefCas(gpa, h.io, git_dir, "refs/metafs/nodes/ws_v3_live001/pin-2", l_c2_sha, git.zero_sha, &h.env_map);

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    try Dir.cwd().createDirPath(h.io, Dir.path.dirname(db_plain).?);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    const live_work = try Dir.path.join(gpa, &.{ ws_root, "ws_v3_live001", "work" });
    defer gpa.free(live_work);
    const live_idx = try Dir.path.join(gpa, &.{ ws_root, "ws_v3_live001", "index" });
    defer gpa.free(live_idx);
    try Dir.cwd().createDirPath(h.io, live_work);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = live_idx, .data = "" });

    // Seed real PRAGMA user_version = 3 SQLite DB.
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try db.exec(
            \\CREATE TABLE repos (
            \\    repo_id TEXT PRIMARY KEY, host_root_path TEXT NOT NULL UNIQUE, git_dir_path TEXT NOT NULL,
            \\    ws_root_path TEXT NOT NULL, fs_type TEXT NOT NULL, cow_capability TEXT NOT NULL,
            \\    default_adapters TEXT NOT NULL DEFAULT '[]', default_excludes TEXT NOT NULL DEFAULT '[]',
            \\    created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL
            \\);
            \\CREATE TABLE clone_nodes (
            \\    node_id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, name TEXT NOT NULL, node_kind TEXT NOT NULL,
            \\    parent_node_id TEXT, origin_checkpoint_id TEXT, depth INTEGER NOT NULL, state TEXT NOT NULL,
            \\    backend_used TEXT NOT NULL, work_path TEXT NOT NULL, ephemeral_root_path TEXT, index_path TEXT,
            \\    base_commit_sha TEXT, host_head_sha TEXT, public_base_sha TEXT,
            \\    host_dirty_state TEXT NOT NULL DEFAULT 'clean', active_checkpoint_id TEXT,
            \\    last_export_ref TEXT, last_export_sha TEXT, last_export_tree_sha TEXT,
            \\    build_generation INTEGER NOT NULL DEFAULT 0, created_at_ms INTEGER NOT NULL,
            \\    updated_at_ms INTEGER NOT NULL, pruned_at_ms INTEGER, metadata_json TEXT NOT NULL DEFAULT '{}',
            \\    slot INTEGER
            \\);
            \\CREATE TABLE checkpoints (
            \\    checkpoint_id TEXT PRIMARY KEY, node_id TEXT NOT NULL, seq INTEGER NOT NULL, kind TEXT NOT NULL,
            \\    git_commit_sha TEXT NOT NULL, git_ref TEXT NOT NULL, parent_checkpoint_id TEXT,
            \\    message TEXT NOT NULL DEFAULT '', files_changed INTEGER NOT NULL DEFAULT 0,
            \\    pinned_for_fork INTEGER NOT NULL DEFAULT 0, created_at_ms INTEGER NOT NULL
            \\);
            \\CREATE TABLE node_git_refs (
            \\    ref_name TEXT PRIMARY KEY, node_id TEXT NOT NULL, ref_kind TEXT NOT NULL,
            \\    tip_checkpoint_id TEXT, tip_commit_sha TEXT NOT NULL, created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL
            \\);
            \\CREATE TABLE node_policy_map (
            \\    node_id TEXT NOT NULL, rel_path TEXT NOT NULL, entry_kind TEXT NOT NULL, policy TEXT NOT NULL,
            \\    placement TEXT NOT NULL DEFAULT 'in_work_tree', seed_mode TEXT NOT NULL DEFAULT 'empty',
            \\    source_rule TEXT NOT NULL, bytes_hint INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (node_id, rel_path)
            \\);
            \\CREATE TABLE node_seed_entries (
            \\    node_id TEXT NOT NULL, rel_path TEXT NOT NULL, origin TEXT NOT NULL, entry_kind TEXT NOT NULL,
            \\    size_bytes INTEGER, mtime_ns INTEGER NOT NULL, mode INTEGER NOT NULL, sha256 TEXT,
            \\    PRIMARY KEY (node_id, rel_path)
            \\);
            \\CREATE TABLE build_slot_leases (
            \\    slot_id INTEGER PRIMARY KEY AUTOINCREMENT, holder_pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL,
            \\    holder_pgid INTEGER NOT NULL DEFAULT 0, pgid_start_time_ms INTEGER NOT NULL DEFAULT 0,
            \\    node_id TEXT, adapter TEXT NOT NULL, jobs_granted INTEGER NOT NULL, mem_budget_mb INTEGER NOT NULL,
            \\    acquired_at_ms INTEGER NOT NULL, heartbeat_at_ms INTEGER NOT NULL, command TEXT NOT NULL DEFAULT '',
            \\    lease_mode TEXT NOT NULL DEFAULT 'pooled'
            \\);
            \\CREATE TABLE op_journal (
            \\    op_id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, node_id TEXT, op_type TEXT NOT NULL,
            \\    step TEXT NOT NULL, status TEXT NOT NULL, payload_json TEXT NOT NULL DEFAULT '{}',
            \\    pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL DEFAULT 0,
            \\    started_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, error_message TEXT
            \\);
            \\PRAGMA user_version = 3;
        );
        var st_repo = try db.prepare("INSERT INTO repos VALUES ('repo_v3_000001', ?, ?, ?, 'apfs', 'clonefile', '[]', '[]', 1, 1);");
        defer st_repo.deinit();
        try st_repo.bindText(1, h.repo_root);
        try st_repo.bindText(2, git_dir);
        try st_repo.bindText(3, ws_root);
        try st_repo.execDone();

        var st_host = try db.prepare("INSERT INTO clone_nodes (node_id,repo_id,name,node_kind,depth,state,backend_used,work_path,created_at_ms,updated_at_ms) VALUES ('host_v3_001','repo_v3_000001','host_root','host_root',0,'ready','host_direct',?,1,1);");
        defer st_host.deinit();
        try st_host.bindText(1, h.repo_root);
        try st_host.execDone();

        var st_pr = try db.prepare("INSERT INTO clone_nodes (node_id,repo_id,name,node_kind,parent_node_id,depth,state,backend_used,work_path,base_commit_sha,created_at_ms,updated_at_ms,pruned_at_ms) VALUES ('ws_v3_pruned1','repo_v3_000001','old-parent','workspace','host_v3_001',1,'pruned','clonefile',?,?,1,50,50);");
        defer st_pr.deinit();
        try st_pr.bindText(1, live_work);
        try st_pr.bindText(2, &head_sha);
        try st_pr.execDone();

        var st_live = try db.prepare("INSERT INTO clone_nodes (node_id,repo_id,name,node_kind,parent_node_id,origin_checkpoint_id,depth,state,backend_used,work_path,index_path,base_commit_sha,public_base_sha,active_checkpoint_id,created_at_ms,updated_at_ms,slot) VALUES ('ws_v3_live001','repo_v3_000001','live-child','workspace','ws_v3_pruned1','ckpt_p_1',2,'ready','clonefile',?,?,?,?, 'ckpt_l_1',2,2,0);");
        defer st_live.deinit();
        try st_live.bindText(1, live_work);
        try st_live.bindText(2, live_idx);
        try st_live.bindText(3, &head_sha);
        try st_live.bindText(4, &head_sha);
        try st_live.execDone();

        // Nullable base_commit_sha edge case on corrupted node.
        try db.exec("INSERT INTO clone_nodes (node_id,repo_id,name,node_kind,parent_node_id,depth,state,backend_used,work_path,base_commit_sha,index_path,created_at_ms,updated_at_ms) VALUES ('ws_v3_nullb','repo_v3_000001','null-base','workspace','host_v3_001',1,'corrupted','clonefile','/tmp/nb',NULL,NULL,3,3);");

        var st_cp1 = try db.prepare("INSERT INTO checkpoints VALUES ('ckpt_p_1','ws_v3_pruned1',1,'checkpoint',?,'refs/metafs/nodes/ws_v3_pruned1/head',NULL,'p1',1,1,10);");
        defer st_cp1.deinit();
        try st_cp1.bindText(1, &p_c1_sha);
        try st_cp1.execDone();
        var st_cl0 = try db.prepare("INSERT INTO checkpoints VALUES ('ckpt_l_0','ws_v3_live001',0,'base',?,'refs/metafs/nodes/ws_v3_live001/base',NULL,'base',0,0,11);");
        defer st_cl0.deinit();
        try st_cl0.bindText(1, &head_sha);
        try st_cl0.execDone();
        var st_cl1 = try db.prepare("INSERT INTO checkpoints VALUES ('ckpt_l_1','ws_v3_live001',1,'checkpoint',?,'refs/metafs/nodes/ws_v3_live001/head','ckpt_l_0','l1',1,0,12);");
        defer st_cl1.deinit();
        try st_cl1.bindText(1, &p_c1_sha);
        try st_cl1.execDone();
        var st_cl2 = try db.prepare("INSERT INTO checkpoints VALUES ('ckpt_l_2','ws_v3_live001',2,'checkpoint',?,'refs/metafs/nodes/ws_v3_live001/pin-2','ckpt_l_0','l2',1,1,13);");
        defer st_cl2.deinit();
        try st_cl2.bindText(1, &l_c2_sha);
        try st_cl2.execDone();

        var st_r1 = try db.prepare("INSERT INTO node_git_refs VALUES ('refs/metafs/nodes/ws_v3_pruned1/head','ws_v3_pruned1','head','ckpt_p_1',?,10,10);");
        defer st_r1.deinit();
        try st_r1.bindText(1, &p_c1_sha);
        try st_r1.execDone();
        var st_r2 = try db.prepare("INSERT INTO node_git_refs VALUES ('refs/metafs/nodes/ws_v3_live001/base','ws_v3_live001','base','ckpt_l_0',?,11,11);");
        defer st_r2.deinit();
        try st_r2.bindText(1, &head_sha);
        try st_r2.execDone();
        var st_r3 = try db.prepare("INSERT INTO node_git_refs VALUES ('refs/metafs/nodes/ws_v3_live001/head','ws_v3_live001','head','ckpt_l_1',?,12,12);");
        defer st_r3.deinit();
        try st_r3.bindText(1, &p_c1_sha);
        try st_r3.execDone();
        var st_r4 = try db.prepare("INSERT INTO node_git_refs VALUES ('refs/metafs/nodes/ws_v3_live001/pin-2','ws_v3_live001','pin','ckpt_l_2',?,13,13);");
        defer st_r4.deinit();
        try st_r4.bindText(1, &l_c2_sha);
        try st_r4.execDone();

        try db.exec("INSERT INTO op_journal VALUES ('op_v3_hist01','repo_v3_000001','ws_v3_pruned1','checkpoint','done','committed','{}',1234,0,5,5,NULL);");
    }

    // 1. Reject migration on pending op, live lease, and pruning node (MIGRATION_REQUIRES_QUIESCENT exit 3).
    const my_pid = store.currentPid();
    const my_start = store.getProcessStartTimeMs(my_pid) orelse return error.TestUnexpectedResult;
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try db.exec("INSERT INTO op_journal VALUES ('op_v3_pend','repo_v3_000001','ws_v3_live001','checkpoint','w','pending','{}',1234,0,6,6,NULL);");
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "ls", "--json" }, .state_conflict, "MIGRATION_REQUIRES_QUIESCENT");
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try db.exec("DELETE FROM op_journal WHERE op_id = 'op_v3_pend';");
        var ins = try db.prepare("INSERT INTO build_slot_leases (holder_pid,pid_start_time_ms,node_id,adapter,jobs_granted,mem_budget_mb,acquired_at_ms,heartbeat_at_ms,command,lease_mode) VALUES (?,?,'ws_v3_live001','zig',1,256,1,1,'live','pooled');");
        defer ins.deinit();
        try ins.bindInt64(1, my_pid);
        try ins.bindInt64(2, my_start);
        try ins.execDone();
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "ls", "--json" }, .state_conflict, "MIGRATION_REQUIRES_QUIESCENT");
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try db.exec("DELETE FROM build_slot_leases;");
        try db.exec("INSERT INTO clone_nodes (node_id,repo_id,name,node_kind,parent_node_id,depth,state,backend_used,work_path,created_at_ms,updated_at_ms) VALUES ('ws_v3_pruning','repo_v3_000001','mid-prune','workspace','host_v3_001',1,'pruning','clonefile','/tmp/p',4,4);");
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "ls", "--json" }, .state_conflict, "MIGRATION_REQUIRES_QUIESCENT");
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try db.exec("DELETE FROM clone_nodes WHERE node_id = 'ws_v3_pruning';");
    }

    // 2. Clean upgrade -> state.db.v3.bak created, refs migrated, schema v4 intact.
    {
        const r = try h.runCli(&.{ "metafs", "ls", "--deleted", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "ls");
        const wss = data.get("workspaces").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), wss.len); // live-child + null-base (NO host_root!)
        var saw_live = false;
        for (wss) |w| {
            try std.testing.expect(!std.mem.eql(u8, w.object.get("name").?.string, "host_root"));
            if (std.mem.eql(u8, w.object.get("name").?.string, "live-child")) {
                saw_live = true;
                try std.testing.expectEqualStrings(&head_sha, w.object.get("public_base_sha").?.string);
                try std.testing.expectEqual(@as(i64, 3), w.object.get("next_seq").?.integer);
            }
        }
        try std.testing.expect(saw_live);
        const del = data.get("deleted_workspaces").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), del.len);
        try std.testing.expectEqualStrings("old-parent", del[0].object.get("name").?.string);
    }
    const e41_rs = try h.repoStorePath(gpa);
    defer gpa.free(e41_rs);
    try std.testing.expect(h.fileExists(e41_rs, "state.db.v3.bak"));

    // Verify Git refs migrated properly: pin-2 -> branch/2, migrated pin created, pruned private refs deleted.
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, git_dir, "refs/metafs/nodes/ws_v3_live001/pin-2", &h.env_map)) == null);
    const br2 = (try git.readRefIfExists(gpa, h.io, git_dir, "refs/metafs/nodes/ws_v3_live001/branch/2", &h.env_map)).?;
    try std.testing.expectEqualStrings(&l_c2_sha, &br2);
    const mig_pin = (try git.readRefIfExists(gpa, h.io, git_dir, "refs/metafs/pins/migrated-ws_v3_pruned1-ckpt-1", &h.env_map)).?;
    try std.testing.expectEqualStrings(&p_c1_sha, &mig_pin);
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, git_dir, "refs/metafs/nodes/ws_v3_pruned1", &h.env_map));

    // Verify user_version == 5, op_journal survived (mapped checkpoint -> snap), and nullable base_commit_sha became "".
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try std.testing.expectEqual(@as(i64, 5), try db.queryInt("PRAGMA user_version;"));
        const op_t = (try db.queryTextAlloc(gpa, "SELECT op_type FROM op_journal WHERE op_id = 'op_v3_hist01';")).?;
        defer gpa.free(op_t);
        try std.testing.expectEqualStrings("snap", op_t);
        const nb_base = (try db.queryTextAlloc(gpa, "SELECT base_commit_sha FROM workspaces WHERE node_id = 'ws_v3_nullb';")).?;
        defer gpa.free(nb_base);
        try std.testing.expectEqualStrings("", nb_base);
    }

    // 3. Idempotent re-open succeeds cleanly.
    {
        const r = try h.runCli(&.{ "metafs", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
}

test "E2E 42: pin / unpin / refs (0 NodeLock, op_id null, --overwrite-ref), post-rm create --seeds none, SEEDS_FLAG_REQUIRED, SEED_SOURCE_DELETED" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ws_id: []u8 = undefined;
    var ws_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "ws-pin", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
        ws_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(ws_id);
    defer gpa.free(ws_work);

    try h.writeFile(ws_work, "src.txt", "pinned-v1\n");
    var c1_sha: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "snap", "ws-pin", "-m", "p1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        c1_sha = try gpa.dupe(u8, j.value.object.get("data").?.object.get("git_commit_sha").?.string);
    }
    defer gpa.free(c1_sha);
    try h.writeFile(ws_work, "src.txt", "pinned-v2\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "ws-pin", "-m", "p2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Prove 0 NodeLock: hold exclusive NodeLock on ws-pin while running pin and unpin!
    const locks_dir = try h.projectLocksDir(gpa);
    defer gpa.free(locks_dir);
    {
        var held = try store.NodeLock.acquire(h.io, locks_dir, ws_id);
        defer held.release();

        {
            const r = try h.runCli(&.{ "metafs", "pin", "ws-pin@ckpt-1", "keep-1", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expect(j.value.object.get("op_id").? == .null);
            _ = try assertEffectsObjectKeys(j.value.object.get("effects").?);
        }
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "pin", "ws-pin@ckpt-2", "keep-1", "--json" }, .git_conflict, "REF_CAS_CONFLICT");
        {
            const r = try h.runCli(&.{ "metafs", "pin", "ws-pin@ckpt-2", "keep-1", "--overwrite-ref", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expect(j.value.object.get("data").?.object.get("overwrote_ref").?.bool);
        }
        // Re-pin back to ckpt-1 and verify unpin under held lock.
        {
            const r = try h.runCli(&.{ "metafs", "pin", "ws-pin@ckpt-1", "keep-tmp", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }
        {
            const r = try h.runCli(&.{ "metafs", "unpin", "keep-tmp", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expect(j.value.object.get("op_id").? == .null);
            try std.testing.expect(j.value.object.get("effects").?.object.get("refs_deleted").?.array.items.len == 1);
        }
        {
            const r = try h.runCli(&.{ "metafs", "pin", "ws-pin@ckpt-1", "keep-1", "--overwrite-ref", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "unpin", "keep-tmp", "--json" }, .state_conflict, "PIN_NOT_FOUND");

    // Verify `refs --pins` and `refs --node`.
    {
        const r = try h.runCli(&.{ "metafs", "refs", "--pins", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const refs = j.value.object.get("data").?.object.get("refs").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), refs.len);
        try std.testing.expectEqualStrings("pin", refs[0].object.get("kind").?.string);
    }

    // Delete creator ws-pin + run git gc --prune=now, then test SEEDS_FLAG_REQUIRED, SEED_SOURCE_DELETED, and --seeds none.
    {
        const r = try h.runCli(&.{ "metafs", "rm", "ws-pin", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var gcr = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer gcr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gcr.exit_code);
    }
    const c1_sha_z = try gpa.dupeZ(u8, c1_sha);
    defer gpa.free(c1_sha_z);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "bad1", "--from", "pin:keep-1", "--json" }, .usage_or_config, "SEEDS_FLAG_REQUIRED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "bad2", "--from", c1_sha_z, "--json" }, .usage_or_config, "SEEDS_FLAG_REQUIRED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "bad3", "--from", "pin:keep-1", "--seeds", "ws-pin", "--json" }, .state_conflict, "SEED_SOURCE_DELETED");
    {
        const r = try h.runCli(&.{ "metafs", "create", "from-pin", "--from", "pin:keep-1", "--seeds", "none", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const wp = j.value.object.get("data").?.object.get("work_path").?.string;
        const txt = try h.readFile(wp, "src.txt");
        defer gpa.free(txt);
        try std.testing.expectEqualStrings("pinned-v1\n", txt);
        try std.testing.expect(!h.fileExists(wp, ".env.local"));
    }
}

test "E2E 43: create --from <tree> auto-snap, --no-snap-source, born_dirty / --require-clean, and path:<dir>" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var src_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "src-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        src_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(src_work);

    // Dirty source + --no-snap-source -> SOURCE_DIRTY (exit 3).
    try h.writeFile(src_work, "src.txt", "dirty-src\n");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "c-nosnap", "--from", "src-ws", "--no-snap-source", "--json" }, .state_conflict, "SOURCE_DIRTY");

    // Dirty source without --no-snap-source -> auto_snap_source recorded in effects.snapshots_created!
    {
        const r = try h.runCli(&.{ "metafs", "create", "c-auto", "--from", "src-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const eff = try assertEffectsObjectKeys(j.value.object.get("effects").?);
        var saw_auto = false;
        for (eff.get("snapshots_created").?.array.items) |sc| {
            if (std.mem.eql(u8, sc.object.get("reason").?.string, "auto_snap_source")) saw_auto = true;
        }
        try std.testing.expect(saw_auto);
    }

    // path:<dir> mapping: host, active workspace, unregistered (exit 3), missing (exit 2).
    const host_path_z = try std.fmt.allocPrintSentinel(gpa, "path:{s}", .{h.repo_root}, 0);
    defer gpa.free(host_path_z);
    const src_path_z = try std.fmt.allocPrintSentinel(gpa, "path:{s}", .{src_work}, 0);
    defer gpa.free(src_path_z);
    {
        const r = try h.runCli(&.{ "metafs", "create", "p-host", "--from", host_path_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("host", j.value.object.get("data").?.object.get("origin_kind").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "p-ws", "--from", src_path_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("workspace", j.value.object.get("data").?.object.get("origin_kind").?.string);
    }
    const base_dir = Dir.path.dirname(h.repo_root).?;
    const unreg_dir = try Dir.path.join(gpa, &.{ base_dir, "unreg_dir" });
    defer gpa.free(unreg_dir);
    try Dir.cwd().createDirPath(h.io, unreg_dir);
    const unreg_z = try std.fmt.allocPrintSentinel(gpa, "path:{s}", .{unreg_dir}, 0);
    defer gpa.free(unreg_z);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "p-unreg", "--from", unreg_z, "--json" }, .state_conflict, "TARGET_NOT_FOUND");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "p-miss", "--from", "path:/tmp/metafs-missing-dir-e2e43", "--json" }, .usage_or_config, "INVALID_PATH");

    // Clean --require-clean succeeds with born_dirty: false.
    {
        const r = try h.runCli(&.{ "metafs", "create", "clean-req", "--require-clean", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("data").?.object.get("born_dirty").?.bool);
    }

    // Dirty host + --no-snap-source -> SOURCE_DIRTY (exit 3).
    try h.writeFile(h.repo_root, "src.txt", "host-dirty-43\n");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "host-ns", "--no-snap-source", "--json" }, .state_conflict, "SOURCE_DIRTY");
}

test "E2E 44: restore DIRTY_WORKTREE/flags/--clean-ignored/--clean-build and external A->B cursor-next 6-step crash recovery" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "cpp", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Create target ws + external pinned snapshots A and B (then rm creators so A/B are external!).
    var a_sha: []u8 = undefined;
    var b_sha: []u8 = undefined;
    for ([_]struct { ws: [:0]const u8, pin: [:0]const u8, txt: []const u8, out: *[]u8 }{
        .{ .ws = "ext-a", .pin = "ext-pin-a", .txt = "EXTERNAL_A\n", .out = &a_sha },
        .{ .ws = "ext-b", .pin = "ext-pin-b", .txt = "EXTERNAL_B\n", .out = &b_sha },
    }) |spec| {
        const cr = try h.runCli(&.{ "metafs", "create", spec.ws, "--json" });
        defer gpa.free(cr.stdout);
        defer gpa.free(cr.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, cr.code);
        var cj = try parseJsonTree(gpa, cr.stdout);
        defer cj.deinit();
        const wp = cj.value.object.get("data").?.object.get("work_path").?.string;
        try h.writeFile(wp, "src.txt", spec.txt);

        const sr = try h.runCli(&.{ "metafs", "snap", spec.ws, "-m", spec.pin, "--json" });
        defer gpa.free(sr.stdout);
        defer gpa.free(sr.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, sr.code);
        var sj = try parseJsonTree(gpa, sr.stdout);
        defer sj.deinit();
        spec.out.* = try gpa.dupe(u8, sj.value.object.get("data").?.object.get("git_commit_sha").?.string);

        const sel = try std.fmt.allocPrintSentinel(gpa, "{s}@ckpt-1", .{spec.ws}, 0);
        defer gpa.free(sel);
        const pr = try h.runCli(&.{ "metafs", "pin", sel, spec.pin, "--json" });
        defer gpa.free(pr.stdout);
        defer gpa.free(pr.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, pr.code);

        const rr = try h.runCli(&.{ "metafs", "rm", spec.ws, "--discard-unexported", "--json" });
        defer gpa.free(rr.stdout);
        defer gpa.free(rr.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rr.code);
    }
    defer gpa.free(a_sha);
    defer gpa.free(b_sha);

    var t_id: []u8 = undefined;
    var t_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "target-r", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        t_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
        t_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(t_id);
    defer gpa.free(t_work);

    // Mutually exclusive flags -> exit 2 MUTUALLY_EXCLUSIVE_FLAGS.
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "target-r", "target-r@base", "--discard-changes", "--snap-first", "--json" }, .usage_or_config, "MUTUALLY_EXCLUSIVE_FLAGS");

    // Tracked dirty -> DIRTY_WORKTREE (exit 3).
    try h.writeFile(t_work, "src.txt", "dirty-tracked\n");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "target-r", "target-r@base", "--json" }, .state_conflict, "DIRTY_WORKTREE");

    // --snap-first saves dirty tracked edit and restores cleanly.
    {
        const r = try h.runCli(&.{ "metafs", "restore", "target-r", "target-r@base", "--snap-first", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("pre_snap_seq").?.integer >= 1);
    }

    // Untracked dirty -> DIRTY_WORKTREE (exit 3).
    try h.writeFile(t_work, "untracked_dirty.txt", "oops\n");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "target-r", "target-r@base", "--json" }, .state_conflict, "DIRTY_WORKTREE");

    // --discard-changes removes untracked; --clean-ignored drops local ignored while keeping seed `.env.local`; --clean-build clears build/.
    try h.writeFile(t_work, "post.ignored", "drop-me\n");
    try h.writeFile(t_work, "build/tmp.o", "drop-build\n");
    {
        const r = try h.runCli(&.{ "metafs", "restore", "target-r", "target-r@base", "--discard-changes", "--clean-ignored", "--clean-build", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expect(d.get("untracked_deleted").?.integer >= 1);
        try std.testing.expect(d.get("local_ignored_deleted").?.integer >= 1);
    }
    try std.testing.expect(!h.fileExists(t_work, "untracked_dirty.txt"));
    try std.testing.expect(!h.fileExists(t_work, "post.ignored"));
    try std.testing.expect(!h.fileExists(t_work, "build/tmp.o"));
    try std.testing.expect(h.fileExists(t_work, ".env.local"));

    // Restore target-r to external pin A -> pins refs/metafs/nodes/<t_id>/cursor -> A.
    {
        const r = try h.runCli(&.{ "metafs", "restore", "target-r", "pin:ext-pin-a", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("external_snapshot").?.bool);
    }
    const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(git_dir);
    const cursor_ref = try git.formatCursorRef(gpa, t_id);
    defer gpa.free(cursor_ref);
    const cursor_next_ref = try git.formatCursorNextRef(gpa, t_id);
    defer gpa.free(cursor_next_ref);
    const a_arr = git.parseShaHex(a_sha).?;
    const b_arr = git.parseShaHex(b_sha).?;
    try std.testing.expectEqualStrings(&a_arr, &(try git.readRefIfExists(gpa, h.io, git_dir, cursor_ref, &h.env_map)).?);

    // Unpin external A & B so ONLY cursor / cursor-next keep them alive across git gc!
    for ([_][:0]const u8{ "ext-pin-a", "ext-pin-b" }) |pn| {
        const r = try h.runCli(&.{ "metafs", "unpin", pn, "--json" });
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

    const pl = try std.fmt.allocPrint(
        gpa,
        "{{\"cursor_ref\":\"{s}\",\"cursor_next_ref\":\"{s}\",\"old_sha\":\"{s}\",\"new_sha\":\"{s}\",\"external\":true}}",
        .{ cursor_ref, cursor_next_ref, a_sha, b_sha },
    );
    defer gpa.free(pl);

    // Crash Case 1: Pre-Step-3 (cursor-next -> B pinned, SQLite not yet updated) -> abort, keep cursor -> A, delete cursor-next!
    try git.updateRefCas(gpa, h.io, git_dir, cursor_next_ref, b_arr, git.zero_sha, &h.env_map);
    try store.beginOp(&db, "op_ext_pre3_001", repo_rec.repo_id, t_id, .restore, "cursor_next_pinned", pl, 999_999_999, 10);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("cursor_next_reclaimed").?.integer >= 1);
    }
    try std.testing.expectEqualStrings(&a_arr, &(try git.readRefIfExists(gpa, h.io, git_dir, cursor_ref, &h.env_map)).?);
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, git_dir, cursor_next_ref, &h.env_map)) == null);
    {
        var gcr = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer gcr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gcr.exit_code);
    }
    var cat_a = try git.runBareGit(gpa, h.io, git_dir, &.{ "cat-file", "-e", a_sha }, true, &h.env_map);
    defer cat_a.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), cat_a.exit_code);

    // Crash Case 2: Post-Step-3 (re-create B commit for test, cursor-next -> B, step = cursor_committed) -> promote cursor A -> B, delete cursor-next!
    const cur_a_arr = (try git.readRefIfExists(gpa, h.io, git_dir, cursor_ref, &h.env_map)).?;
    const b_tree = try git.resolveTreeSha(gpa, h.io, git_dir, cur_a_arr, &h.env_map);
    var b2_res = try git.runBareGit(gpa, h.io, git_dir, &.{ "commit-tree", &b_tree, "-m", "EXTERNAL_B2" }, false, &h.env_map);
    defer b2_res.deinit(gpa);
    const b2_arr = git.parseShaHex(b2_res.stdout).?;
    const pl2 = try std.fmt.allocPrint(
        gpa,
        "{{\"cursor_ref\":\"{s}\",\"cursor_next_ref\":\"{s}\",\"old_sha\":\"{s}\",\"new_sha\":\"{s}\",\"external\":true}}",
        .{ cursor_ref, cursor_next_ref, a_sha, b2_arr },
    );
    defer gpa.free(pl2);
    try git.updateRefCas(gpa, h.io, git_dir, cursor_next_ref, b2_arr, git.zero_sha, &h.env_map);
    try store.updateWorkspaceCursor(&db, t_id, &b2_arr, true, 20);
    try store.beginOp(&db, "op_ext_post3_01", repo_rec.repo_id, t_id, .restore, "cursor_committed", pl2, 999_999_999, 20);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("cursor_next_promoted").?.integer >= 1);
    }
    try std.testing.expectEqualStrings(&b2_arr, &(try git.readRefIfExists(gpa, h.io, git_dir, cursor_ref, &h.env_map)).?);
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, git_dir, cursor_next_ref, &h.env_map)) == null);
    {
        var gcr = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer gcr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gcr.exit_code);
    }
    var cat_b2 = try git.runBareGit(gpa, h.io, git_dir, &.{ "cat-file", "-e", &b2_arr }, true, &h.env_map);
    defer cat_b2.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), cat_b2.exit_code);
}

test "E2E 45: sys doctor --rebuild-cache enforces Stop Rule 1, Stop Rule 2 (host commit), and Skip Rule (foreign MetaFS-Node)" {
    const gpa = std.testing.allocator;
    const store = @import("store");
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
    {
        const r = try h.runCli(&.{ "metafs", "create", "n1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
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
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        n2_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(n2_work);

    // n2 creates foreign snapshots s1, s2 and pins n2-s2.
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

    // Wipe snapshot_cache completely and rebuild from Git SoT.
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try db.exec("DELETE FROM snapshot_cache;");
        try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM snapshot_cache;"));
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--rebuild-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expectEqual(@as(i64, 2), d.get("cache_nodes_rebuilt").?.integer);
        try std.testing.expectEqual(@as(usize, 0), d.get("cache_trailer_mismatches").?.array.items.len);
        try std.testing.expectEqual(@as(usize, 0), d.get("duplicate_seq_conflicts").?.array.items.len);
    }
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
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
}

test "E2E 46: 4-quadrant diff <range> + bare diff <ws> (zero index mutation), immutable snapshot export (0 NodeLock), show, and ops" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ws_id: []u8 = undefined;
    var ws_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "d-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
        ws_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(ws_id);
    defer gpa.free(ws_work);

    try h.writeFile(ws_work, "src.txt", "d-v1\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "d-ws", "-m", "v1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "pin", "d-ws@ckpt-1", "exp-pin", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.writeFile(ws_work, "src.txt", "d-live\n");

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var ws_rec = (try h.getHydratedWs(gpa, &db, ws_id)).?;
    defer ws_rec.deinit(gpa);
    const idx_before = try snapshotFileBytesAndMtime(gpa, h.io, ws_rec.index_path);
    defer gpa.free(idx_before.bytes);

    // 4 quadrants + bare diff <ws>.
    const cases = [_]struct { arg: [:0]const u8, quad: []const u8 }{
        .{ .arg = "d-ws@base..d-ws@ckpt-1", .quad = "snap..snap" },
        .{ .arg = "d-ws@base..d-ws", .quad = "snap..tree" },
        .{ .arg = "d-ws..d-ws@base", .quad = "tree..snap" },
        .{ .arg = "host..d-ws", .quad = "tree..tree" },
        .{ .arg = "d-ws", .quad = "snap..tree" },
    };
    for (cases) |tc| {
        const r = try h.runCli(&.{ "metafs", "diff", tc.arg, "--stat", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "diff");
        try std.testing.expectEqualStrings(tc.quad, d.get("quadrant").?.string);
        try std.testing.expectEqual(@as(i64, 1), d.get("files_changed").?.integer);
    }
    const idx_after = try snapshotFileBytesAndMtime(gpa, h.io, ws_rec.index_path);
    defer gpa.free(idx_after.bytes);
    try std.testing.expectEqualSlices(u8, idx_before.bytes, idx_after.bytes);
    try std.testing.expectEqual(idx_before.mtime_ns, idx_after.mtime_ns);

    // Immutable snapshot export holds 0 NodeLock!
    const locks_dir = try h.projectLocksDir(gpa);
    defer gpa.free(locks_dir);
    {
        var held = try store.NodeLock.acquire(h.io, locks_dir, ws_id);
        defer held.release();
        const r = try h.runCli(&.{ "metafs", "export", "pin:exp-pin", "--branch", "metafs/snap-exp", "-m", "from pin", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("snapshot", j.value.object.get("data").?.object.get("source_kind").?.string);
    }

    // show <ws> and show pin:<name> + ops --all --node <ws>.
    {
        const r = try h.runCli(&.{ "metafs", "show", "d-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("workspace", j.value.object.get("data").?.object.get("target_kind").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "show", "pin:exp-pin", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("snapshot", d.get("target_kind").?.string);
        try std.testing.expect(d.get("roots").?.array.items.len >= 1);
    }
    {
        const r = try h.runCli(&.{ "metafs", "ops", "--all", "--node", "d-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("ops").?.array.items.len >= 2);
    }
}

test "E2E 47: try batch (success/exit-7/SIGINT/SIGTERM/dry-run) and ro-gitdir (regular + --relative-paths linked worktree)" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    // Add binary file to regular repo for touched-binary index invariance under ro-gitdir.
    try h.writeFile(h.repo_root, "bin.dat", "\x00\x01\x02\x03\xff");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "bin.dat" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "add bin",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "sys", "init", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    var ws_id: []u8 = undefined;
    var ws_work: []u8 = undefined;
    var ws_cursor: []u8 = undefined;
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "try-ws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        ws_id = try gpa.dupe(u8, d.get("node_id").?.string);
        ws_work = try gpa.dupe(u8, d.get("work_path").?.string);
        ws_cursor = try gpa.dupe(u8, d.get("cursor_commit_sha").?.string);
    }
    defer gpa.free(ws_id);
    defer gpa.free(ws_work);
    defer gpa.free(ws_cursor);

    // 1. try: dry-run composed effects, exit 0 keeps edits, exit 7 preserves code & auto-restores.
    try h.writeFile(ws_work, "src.txt", "before-try\n");
    {
        const r = try h.runCli(&.{ "metafs", "try", "try-ws", "--dry-run", "--json", "--", "true" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const eff = try assertEffectsObjectKeys(j.value.object.get("effects").?);
        try std.testing.expect(eff.get("snapshots_created").?.array.items.len >= 1);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "try", "try-ws", "--json", "--", "sh", "-c", "printf 'kept\\n' > src.txt",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("data").?.object.get("auto_restored").?.bool);
        const got = try h.readFile(ws_work, "src.txt");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("kept\n", got);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "try", "try-ws", "--json", "--", "sh", "-c", "printf 'reverted\\n' > src.txt; exit 7",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 7), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("auto_restored").?.bool);
        const got = try h.readFile(ws_work, "src.txt");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("kept\n", got);
    }

    // 2. try SIGINT & SIGTERM: wait for child exit & lease release, then auto-restore.
    for ([_]std.posix.SIG{ std.posix.SIG.INT, std.posix.SIG.TERM }) |sig| {
        const marker_rel = if (sig == std.posix.SIG.INT) "sigint.ready" else "sigterm.ready";
        const cmd_str = try std.fmt.allocPrint(gpa, "printf 'mid-sig\\n' > src.txt; touch {s}; sleep 10", .{marker_rel});
        defer gpa.free(cmd_str);
        var child = try std.process.spawn(h.io, .{
            .argv = &.{ test_bin, "try", "try-ws", "--", "sh", "-c", cmd_str },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        var tries: usize = 0;
        while (tries < 150 and !h.fileExists(ws_work, marker_rel)) : (tries += 1) {
            try h.io.sleep(Io.Duration.fromMilliseconds(20), .awake);
        }
        try std.testing.expect(h.fileExists(ws_work, marker_rel));
        _ = std.c.kill(child.id.?, sig);
        _ = try child.wait(h.io);

        const got = try h.readFile(ws_work, "src.txt");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("kept\n", got);
        const lr = try h.runCli(&.{ "metafs", "leases", "--json" });
        defer gpa.free(lr.stdout);
        defer gpa.free(lr.stderr);
        var lj = try parseJsonTree(gpa, lr.stdout);
        defer lj.deinit();
        try std.testing.expectEqual(@as(usize, 0), lj.value.object.get("data").?.object.get("leases").?.array.items.len);
    }

    // 3. ro-gitdir on regular repo: perms 0755/0444, host branch switch + commit + merge isolation, touched binary index immutability, fail-closed exit 126 when HEAD deleted.
    const node_dir = Dir.path.dirname(ws_work).?;
    const ro_dir = try Dir.path.join(gpa, &.{ node_dir, "ro-gitdir" });
    defer gpa.free(ro_dir);
    const ro_head = try Dir.path.join(gpa, &.{ ro_dir, "HEAD" });
    defer gpa.free(ro_head);
    const ro_common = try Dir.path.join(gpa, &.{ ro_dir, "commondir" });
    defer gpa.free(ro_common);

    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), (try Dir.cwd().statFile(h.io, ro_dir, .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), (try Dir.cwd().statFile(h.io, ro_head, .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), (try Dir.cwd().statFile(h.io, ro_common, .{})).permissions.toMode() & 0o777);

    // Switch host branch + commit + write MERGE_HEAD to prove isolation.
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "checkout", "-b", "host-moved" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        try h.writeFile(h.repo_root, "host_only.txt", "invisible\n");
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "host_only.txt" }, false);
        defer r2.deinit(gpa);
        var r3 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "host moved",
        }, false);
        defer r3.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r3.exit_code);
    }
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var ws_rec = (try h.getHydratedWs(gpa, &db, ws_id)).?;
    defer ws_rec.deinit(gpa);

    // Touch binary file without changing content and verify index bytes + mtime stay immutable.
    const bin_abs = try Dir.path.join(gpa, &.{ ws_work, "bin.dat" });
    defer gpa.free(bin_abs);
    const bin_st = try Dir.cwd().statFile(h.io, bin_abs, .{});
    try Dir.cwd().setTimestamps(h.io, bin_abs, .{
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(@as(i128, @intCast(bin_st.mtime.toNanoseconds())) + 5_000_000_000)) },
    });
    const idx_before = try snapshotFileBytesAndMtime(gpa, h.io, ws_rec.index_path);
    defer gpa.free(idx_before.bytes);
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "try-ws", "--no-slot", "--git-shim=readonly", "--", "sh", "-c",
            "git rev-parse HEAD && git status --short && git diff --stat && git log -n 2 --oneline",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "host moved") == null);
    }
    const idx_after = try snapshotFileBytesAndMtime(gpa, h.io, ws_rec.index_path);
    defer gpa.free(idx_after.bytes);
    try std.testing.expectEqualSlices(u8, idx_before.bytes, idx_after.bytes);
    try std.testing.expectEqual(idx_before.mtime_ns, idx_after.mtime_ns);

    // Fail-closed exit 126 when ro-gitdir/HEAD is deleted (direct shim invocation, no host .git fallback!).
    var env_res = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "env", "try-ws", "--git-shim=readonly", "--json" });
    defer env_res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), env_res.exit_code);
    var ej = try parseJsonTree(gpa, env_res.stdout);
    defer ej.deinit();
    const eobj = ej.value.object.get("data").?.object.get("env").?.object;
    try Dir.cwd().deleteFile(h.io, ro_head);
    {
        var shim_env = try h.env_map.clone(gpa);
        defer shim_env.deinit();
        var it = eobj.iterator();
        while (it.next()) |kv| try shim_env.put(kv.key_ptr.*, kv.value_ptr.*.string);
        const e48_rs = try h.repoStorePath(gpa);
        defer gpa.free(e48_rs);
        const shim_git = try Dir.path.join(gpa, &.{ e48_rs, "shims", "readonly", "git" });
        defer gpa.free(shim_git);
        var sr = try runMetafsSubproc(gpa, h.io, shim_git, ws_work, &shim_env, &.{"status"});
        defer sr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 126), sr.exit_code);
    }

    // rm cleans up ro-gitdir/.
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "rm", "try-ws", "--discard-unexported", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    try std.testing.expect(!h.fileExists(node_dir, "ro-gitdir"));

    // 4. ro-gitdir inside --relative-paths linked git worktree!
    const parent_dir = Dir.path.dirname(h.repo_root).?;
    const rel_wt = try Dir.path.join(gpa, &.{ parent_dir, "rel_wt" });
    defer gpa.free(rel_wt);
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "worktree", "add", "--relative-paths", "-b", "rel-branch", rel_wt, "HEAD" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    defer {
        if (git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "worktree", "remove", "--force", rel_wt }, false)) |rv| {
            var r = rv;
            r.deinit(gpa);
        } else |_| {}
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, rel_wt, &h.env_map, &.{ "sys", "init", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, rel_wt, &h.env_map, &.{ "create", "rel-ws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, rel_wt, &h.env_map, &.{
            "exec", "rel-ws", "--no-slot", "--git-shim=readonly", "--", "sh", "-c",
            "git rev-parse HEAD && git status --short && git ls-files | grep -q src.txt",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, rel_wt, &h.env_map, &.{ "rm", "rel-ws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
}

test "E2E 48: exhaustive CLI_V1_REMOVED / FORCE_FLAG_REMOVED exit 2 matrix and --dry-run effects parity" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // 1. All 10 removed v1 commands -> exit 2 CLI_V1_REMOVED.
    const removed_cmds = [_][:0]const u8{
        "list", "tree", "checkpoint", "commit", "rollback",
        "init", "doctor", "gc", "warm", "pool",
    };
    for (removed_cmds) |verb| {
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", verb, "--json" }, .usage_or_config, "CLI_V1_REMOVED");
    }

    // Removed v1 flags -> exit 2 CLI_V1_REMOVED / FORCE_FLAG_REMOVED.
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "fork", "a", "b", "--at", "base", "--json" }, .usage_or_config, "CLI_V1_REMOVED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "diff", "ws", "--against", "base", "--json" }, .usage_or_config, "CLI_V1_REMOVED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "gc", "--purge-tombstones", "--json" }, .usage_or_config, "CLI_V1_REMOVED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "doctor", "--revoke-lease", "1", "--json" }, .usage_or_config, "CLI_V1_REMOVED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "ws", "--force", "--json" }, .usage_or_config, "FORCE_FLAG_REMOVED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", "ws", "--branch", "metafs/x", "-m", "m", "--force", "--json" }, .usage_or_config, "FORCE_FLAG_REMOVED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "pin", "ws@base", "p", "--force", "--json" }, .usage_or_config, "FORCE_FLAG_REMOVED");

    // 2. --dry-run effects structural parity across mutating commands.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        _ = try assertEffectsObjectKeys(j.value.object.get("effects").?);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "eff-dry", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertEffectsObjectKeys(j.value.object.get("effects").?);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "eff-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "pin", "eff-ws@base", "eff-pin", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const store_mod = @import("store");
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    const rlocks_dir = try h.resourcesLocksDir(gpa);
    defer gpa.free(rlocks_dir);
    var rdb = try store_mod.Db.openFile(rdb_z);
    defer rdb.close();
    try rdb.initHostResourcesSchema();
    const slot = try store_mod.acquireBuildSlot(gpa, h.io, &rdb, rlocks_dir, .{
        .owner_token = null,
        .requested_jobs = 1,
        .global_max_jobs_override = 4,
        .lease_mode = .pooled,
    });
    defer store_mod.releaseBuildSlot(h.io, &rdb, rlocks_dir, slot.slot_id) catch {};
    var slot_buf: [32]u8 = undefined;
    const slot_z = try std.fmt.bufPrintZ(&slot_buf, "{d}", .{slot.slot_id});

    const dry_cmds = [_][]const [:0]const u8{
        &.{ "metafs", "snap", "eff-ws", "-m", "m", "--dry-run", "--json" },
        &.{ "metafs", "restore", "eff-ws", "eff-ws@base", "--dry-run", "--json" },
        &.{ "metafs", "export", "eff-ws", "--branch", "metafs/dry", "-m", "m", "--dry-run", "--json" },
        &.{ "metafs", "rm", "eff-ws", "--dry-run", "--json" },
        &.{ "metafs", "pin", "eff-ws@base", "eff-pin2", "--dry-run", "--json" },
        &.{ "metafs", "unpin", "eff-pin", "--dry-run", "--json" },
        &.{ "metafs", "exec", "eff-ws", "--no-slot", "--dry-run", "--json", "--", "true" },
        &.{ "metafs", "try", "eff-ws", "--no-slot", "--dry-run", "--json", "--", "true" },
        &.{ "metafs", "sys", "gc", "--dry-run", "--json" },
        &.{ "metafs", "sys", "warm", "eff-ws", "--dry-run", "--json" },
        &.{ "metafs", "sys", "lease", "revoke", slot_z, "--ack-unsafe", "--dry-run", "--json" },
    };
    for (dry_cmds) |argv| {
        const r = try h.runCli(argv);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        try std.testing.expect(j.value.object.get("op_id").? == .null);
        _ = try assertEffectsObjectKeys(j.value.object.get("effects").?);
    }
    if (@import("builtin").os.tag == .linux) {
        const r = try h.runCli(&.{ "metafs", "sys", "pool", "init", "--size", "512M", "--fs", "btrfs", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        _ = try assertEffectsObjectKeys(j.value.object.get("effects").?);
    } else {
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "pool", "init", "--size", "512M", "--fs", "btrfs", "--dry-run", "--json" }, .usage_or_config, "POOL_LINUX_ONLY");
    }
}

fn seedLegacyV3Schema(db: anytype) !void {
    try db.exec(
        \\CREATE TABLE repos (
        \\    repo_id TEXT PRIMARY KEY, host_root_path TEXT NOT NULL UNIQUE, git_dir_path TEXT NOT NULL,
        \\    ws_root_path TEXT NOT NULL, fs_type TEXT NOT NULL, cow_capability TEXT NOT NULL,
        \\    default_adapters TEXT NOT NULL DEFAULT '[]', default_excludes TEXT NOT NULL DEFAULT '[]',
        \\    created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL
        \\);
        \\CREATE TABLE clone_nodes (
        \\    node_id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, name TEXT NOT NULL, node_kind TEXT NOT NULL,
        \\    parent_node_id TEXT, origin_checkpoint_id TEXT, depth INTEGER NOT NULL, state TEXT NOT NULL,
        \\    backend_used TEXT NOT NULL, work_path TEXT NOT NULL, ephemeral_root_path TEXT, index_path TEXT,
        \\    base_commit_sha TEXT, host_head_sha TEXT, public_base_sha TEXT,
        \\    host_dirty_state TEXT NOT NULL DEFAULT 'clean', active_checkpoint_id TEXT,
        \\    last_export_ref TEXT, last_export_sha TEXT, last_export_tree_sha TEXT,
        \\    build_generation INTEGER NOT NULL DEFAULT 0, created_at_ms INTEGER NOT NULL,
        \\    updated_at_ms INTEGER NOT NULL, pruned_at_ms INTEGER, metadata_json TEXT NOT NULL DEFAULT '{}',
        \\    slot INTEGER
        \\);
        \\CREATE TABLE checkpoints (
        \\    checkpoint_id TEXT PRIMARY KEY, node_id TEXT NOT NULL, seq INTEGER NOT NULL, kind TEXT NOT NULL,
        \\    git_commit_sha TEXT NOT NULL, git_ref TEXT NOT NULL, parent_checkpoint_id TEXT,
        \\    message TEXT NOT NULL DEFAULT '', files_changed INTEGER NOT NULL DEFAULT 0,
        \\    pinned_for_fork INTEGER NOT NULL DEFAULT 0, created_at_ms INTEGER NOT NULL
        \\);
        \\CREATE TABLE node_git_refs (
        \\    ref_name TEXT PRIMARY KEY, node_id TEXT NOT NULL, ref_kind TEXT NOT NULL,
        \\    tip_checkpoint_id TEXT, tip_commit_sha TEXT NOT NULL, created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL
        \\);
        \\CREATE TABLE node_policy_map (
        \\    node_id TEXT NOT NULL, rel_path TEXT NOT NULL, entry_kind TEXT NOT NULL, policy TEXT NOT NULL,
        \\    placement TEXT NOT NULL DEFAULT 'in_work_tree', seed_mode TEXT NOT NULL DEFAULT 'empty',
        \\    source_rule TEXT NOT NULL, bytes_hint INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (node_id, rel_path)
        \\);
        \\CREATE TABLE node_seed_entries (
        \\    node_id TEXT NOT NULL, rel_path TEXT NOT NULL, origin TEXT NOT NULL, entry_kind TEXT NOT NULL,
        \\    size_bytes INTEGER, mtime_ns INTEGER NOT NULL, mode INTEGER NOT NULL, sha256 TEXT,
        \\    PRIMARY KEY (node_id, rel_path)
        \\);
        \\CREATE TABLE build_slot_leases (
        \\    slot_id INTEGER PRIMARY KEY AUTOINCREMENT, holder_pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL,
        \\    holder_pgid INTEGER NOT NULL DEFAULT 0, pgid_start_time_ms INTEGER NOT NULL DEFAULT 0,
        \\    node_id TEXT, adapter TEXT NOT NULL, jobs_granted INTEGER NOT NULL, mem_budget_mb INTEGER NOT NULL,
        \\    acquired_at_ms INTEGER NOT NULL, heartbeat_at_ms INTEGER NOT NULL, command TEXT NOT NULL DEFAULT '',
        \\    lease_mode TEXT NOT NULL DEFAULT 'pooled'
        \\);
        \\CREATE TABLE op_journal (
        \\    op_id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, node_id TEXT, op_type TEXT NOT NULL,
        \\    step TEXT NOT NULL, status TEXT NOT NULL, payload_json TEXT NOT NULL DEFAULT '{}',
        \\    pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL DEFAULT 0,
        \\    started_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, error_message TEXT
        \\);
        \\PRAGMA user_version = 3;
    );
}

test "E2E 49: A.1 multi-repo v3->v4 with missing git_dir, atomic backup, and uv>4 UNSUPPORTED_FUTURE_SCHEMA" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    const live_git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(live_git_dir);
    const live_ws_root = try Dir.path.join(gpa, &.{ h.metafs_home, "repos", "repo_live_a1", "ws" });
    defer gpa.free(live_ws_root);
    const dead_repo_root = try Dir.path.join(gpa, &.{ Dir.path.dirname(h.repo_root).?, "deleted_repo_a1" });
    defer gpa.free(dead_repo_root);
    const dead_git_dir = try Dir.path.join(gpa, &.{ dead_repo_root, ".git" });
    defer gpa.free(dead_git_dir);
    const dead_ws_root = try Dir.path.join(gpa, &.{ h.metafs_home, "repos", "repo_dead_a1", "ws" });
    defer gpa.free(dead_ws_root);
    try Dir.cwd().createDirPath(h.io, live_ws_root);

    var head_res = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
    defer head_res.deinit(gpa);
    const head_sha = git.parseShaHex(head_res.stdout).?;
    const head_tree = try git.resolveTreeSha(gpa, h.io, live_git_dir, head_sha, &h.env_map);
    var c1_res = try git.runBareGit(gpa, h.io, live_git_dir, &.{ "commit-tree", &head_tree, "-p", &head_sha, "-m", "a1-live-pin-2" }, false, &h.env_map);
    defer c1_res.deinit(gpa);
    const pin_sha = git.parseShaHex(c1_res.stdout).?;

    // Live repo has v3 pin-2 ref to rename; dead repo's git_dir does not exist on disk.
    try git.updateRefCas(gpa, h.io, live_git_dir, "refs/metafs/nodes/ws_a1_live/base", head_sha, git.zero_sha, &h.env_map);
    try git.updateRefCas(gpa, h.io, live_git_dir, "refs/metafs/nodes/ws_a1_live/head", head_sha, git.zero_sha, &h.env_map);
    try git.updateRefCas(gpa, h.io, live_git_dir, "refs/metafs/nodes/ws_a1_live/pin-2", pin_sha, git.zero_sha, &h.env_map);

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    try Dir.cwd().createDirPath(h.io, Dir.path.dirname(db_plain).?);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);

    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try seedLegacyV3Schema(&db);

        var st_r1 = try db.prepare("INSERT INTO repos VALUES ('repo_live_a1', ?, ?, ?, 'apfs', 'clonefile', '[]', '[]', 1, 1);");
        defer st_r1.deinit();
        try st_r1.bindText(1, h.repo_root);
        try st_r1.bindText(2, live_git_dir);
        try st_r1.bindText(3, live_ws_root);
        try st_r1.execDone();

        var st_r2 = try db.prepare("INSERT INTO repos VALUES ('repo_dead_a1', ?, ?, ?, 'apfs', 'clonefile', '[]', '[]', 1, 1);");
        defer st_r2.deinit();
        try st_r2.bindText(1, dead_repo_root);
        try st_r2.bindText(2, dead_git_dir);
        try st_r2.bindText(3, dead_ws_root);
        try st_r2.execDone();

        // Live repo workspace + pin-2 ref.
        var st_l = try db.prepare("INSERT INTO clone_nodes (node_id,repo_id,name,node_kind,depth,state,backend_used,work_path,base_commit_sha,public_base_sha,created_at_ms,updated_at_ms,slot) VALUES ('ws_a1_live','repo_live_a1','live-a1','workspace',1,'ready','clonefile',?,?,?,1,1,0);");
        defer st_l.deinit();
        try st_l.bindText(1, live_ws_root);
        try st_l.bindText(2, &head_sha);
        try st_l.bindText(3, &head_sha);
        try st_l.execDone();

        var st_rl = try db.prepare("INSERT INTO node_git_refs VALUES ('refs/metafs/nodes/ws_a1_live/pin-2','ws_a1_live','pin',NULL,?,1,1);");
        defer st_rl.deinit();
        try st_rl.bindText(1, &pin_sha);
        try st_rl.execDone();

        // Dead repo workspace + pin-1 ref pointing to deleted git_dir (must NOT touch cwd .git or block live repo).
        try db.exec("INSERT INTO clone_nodes (node_id,repo_id,name,node_kind,depth,state,backend_used,work_path,base_commit_sha,created_at_ms,updated_at_ms,slot) VALUES ('ws_a1_dead','repo_dead_a1','dead-a1','workspace',1,'ready','clonefile','/tmp/dead',NULL,1,1,0);");
        var st_rd = try db.prepare("INSERT INTO node_git_refs VALUES ('refs/metafs/nodes/ws_a1_dead/pin-1','ws_a1_dead','pin',NULL,?,1,1);");
        defer st_rd.deinit();
        try st_rd.bindText(1, &pin_sha);
        try st_rd.execDone();
    }

    // Run migration from live repo cwd; expect ok, warning on stderr for missing git_dir, live ref renamed, no .tmp.* backup file left.
    {
        const r = try h.runCli(&.{ "metafs", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "ls");
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "warning:") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "ws_a1_dead") != null);
    }

    // Live repo pin-2 was renamed to branch/2; dead repo never polluted live repo's .git.
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, live_git_dir, "refs/metafs/nodes/ws_a1_live/pin-2", &h.env_map)) == null);
    const br2 = (try git.readRefIfExists(gpa, h.io, live_git_dir, "refs/metafs/nodes/ws_a1_live/branch/2", &h.env_map)).?;
    try std.testing.expectEqualStrings(&pin_sha, &br2);
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, live_git_dir, "refs/metafs/nodes/ws_a1_dead", &h.env_map));

    // state.db.v3.bak exists and no state.db.v3.bak.tmp.* remains.
    const e49_rs = try h.repoStorePath(gpa);
    defer gpa.free(e49_rs);
    try std.testing.expect(h.fileExists(e49_rs, "state.db.v3.bak"));
    {
        var dir = try Dir.cwd().openDir(h.io, e49_rs, .{ .iterate = true });
        defer dir.close(h.io);
        var it = dir.iterate();
        while (try it.next(h.io)) |entry| {
            try std.testing.expect(std.mem.indexOf(u8, entry.name, "state.db.v3.bak.tmp.") == null);
        }
    }

    // uv > 4 rejected with UNSUPPORTED_FUTURE_SCHEMA (exit 3).
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try db.exec("PRAGMA user_version = 99;");
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "ls", "--json" }, .state_conflict, "UNSUPPORTED_FUTURE_SCHEMA");
}

test "E2E 50: A.2 sentinel clone_nodes view, MIXED_SCHEMA_STATE exit 3, and empty legacy self-heal" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    // Fresh v4 DB has sentinel clone_nodes view.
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
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        const obj_type = (try db.queryTextAlloc(gpa, "SELECT type FROM sqlite_master WHERE name = 'clone_nodes';")).?;
        defer gpa.free(obj_type);
        try std.testing.expectEqualStrings("view", obj_type);
        try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM clone_nodes;"));
    }

    // Downgrade uv = 3 with workspaces + non-empty legacy clone_nodes TABLE -> MIXED_SCHEMA_STATE (exit 3).
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try db.exec(
            \\DROP VIEW clone_nodes;
            \\CREATE TABLE clone_nodes (node_id TEXT PRIMARY KEY);
            \\INSERT INTO clone_nodes VALUES ('legacy_row');
            \\PRAGMA user_version = 3;
        );
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "ls", "--json" }, .state_conflict, "MIXED_SCHEMA_STATE");

    // Empty legacy tables self-heal to uv = 4 with sentinel view restored.
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try db.exec("DELETE FROM clone_nodes;");
    }
    {
        const r = try h.runCli(&.{ "metafs", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try std.testing.expectEqual(@as(i64, 5), try db.queryInt("PRAGMA user_version;"));
        const obj_type = (try db.queryTextAlloc(gpa, "SELECT type FROM sqlite_master WHERE name = 'clone_nodes';")).?;
        defer gpa.free(obj_type);
        try std.testing.expectEqualStrings("view", obj_type);
    }
}

test "E2E 51: A.3 doctor --rebuild-cache preserves reachable untagged v0.3.0 rows and prunes unreachable" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ws_id: []u8 = undefined;
    var base_sha: [40]u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "legacy-cache-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        ws_id = try gpa.dupe(u8, d.get("node_id").?.string);
        base_sha = git.parseShaHex(d.get("base_commit_sha").?.string).?;
    }
    defer gpa.free(ws_id);

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);

    // Mint untagged v0.3.0 commits (no MetaFS-* trailers): ckpt-1 on head, ckpt-2 on branch/2, and dead unreachable commit.
    const base_tree = try git.resolveTreeSha(gpa, h.io, repo_rec.git_dir_path, base_sha, &h.env_map);
    var c1_res = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "commit-tree", &base_tree, "-p", &base_sha, "-m", "v03-ckpt-1" }, false, &h.env_map);
    defer c1_res.deinit(gpa);
    const c1_sha = git.parseShaHex(c1_res.stdout).?;
    var c2_res = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "commit-tree", &base_tree, "-p", &c1_sha, "-m", "v03-ckpt-2" }, false, &h.env_map);
    defer c2_res.deinit(gpa);
    const c2_sha = git.parseShaHex(c2_res.stdout).?;
    var dead_res = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "commit-tree", &base_tree, "-p", &base_sha, "-m", "unreachable-old" }, false, &h.env_map);
    defer dead_res.deinit(gpa);
    const dead_sha = git.parseShaHex(dead_res.stdout).?;

    const head_ref = try git.formatHeadRef(gpa, ws_id);
    defer gpa.free(head_ref);
    const br2_ref = try std.fmt.allocPrint(gpa, "refs/metafs/nodes/{s}/branch/2", .{ws_id});
    defer gpa.free(br2_ref);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, head_ref, c1_sha, git.zero_sha, &h.env_map);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, br2_ref, c2_sha, git.zero_sha, &h.env_map);

    try store.replaceSnapshotCacheForNode(&db, ws_id, &.{
        .{ .node_id = ws_id, .seq = 0, .git_commit_sha = &base_sha, .kind = .base, .parent_commit_sha = null, .message = "base", .files_changed = 0, .born_dirty = false, .created_at_ms = 1 },
        .{ .node_id = ws_id, .seq = 1, .git_commit_sha = &c1_sha, .kind = .snap, .parent_commit_sha = &base_sha, .message = "legacy-1", .files_changed = 1, .born_dirty = false, .created_at_ms = 2 },
        .{ .node_id = ws_id, .seq = 2, .git_commit_sha = &c2_sha, .kind = .snap, .parent_commit_sha = &c1_sha, .message = "legacy-2", .files_changed = 2, .born_dirty = false, .created_at_ms = 3 },
        .{ .node_id = ws_id, .seq = 9, .git_commit_sha = &dead_sha, .kind = .snap, .parent_commit_sha = &base_sha, .message = "unreachable", .files_changed = 0, .born_dirty = false, .created_at_ms = 4 },
    });

    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--rebuild-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys doctor");
        try std.testing.expect(data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 3), data.get("cache_rows_rebuilt").?.integer);
    }

    var r1 = (try store.getSnapshotCacheBySeq(gpa, &db, ws_id, 1)).?;
    defer r1.deinit(gpa);
    try std.testing.expectEqualStrings(&c1_sha, r1.git_commit_sha);
    try std.testing.expectEqualStrings("legacy-1", r1.message);

    var r2 = (try store.getSnapshotCacheBySeq(gpa, &db, ws_id, 2)).?;
    defer r2.deinit(gpa);
    try std.testing.expectEqualStrings(&c2_sha, r2.git_commit_sha);
    try std.testing.expectEqualStrings("legacy-2", r2.message);

    try std.testing.expect((try store.getSnapshotCacheBySeq(gpa, &db, ws_id, 9)) == null);
}

test "E2E 52: B.4 gc and doctor --repair skip locked node .work.tmp.* and fresh root .work.tmp.*, remove stale" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ws_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "b4-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
    }
    defer gpa.free(ws_id);

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);
    const locks_dir = try h.projectLocksDir(gpa);
    defer gpa.free(locks_dir);

    const node_dir = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ws_id });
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

    // Hold NodeLock in-process while running sys gc and sys doctor --repair.
    var holder = (try store.NodeLock.tryAcquire(h.io, locks_dir, ws_id)).?;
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
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqual(@as(i64, 1), data.get("orphan_temp_dirs_removed").?.integer);
    }
    try std.testing.expect(h.fileExists(node_dir, ".work.tmp.locked"));
    try std.testing.expect(h.fileExists(repo_rec.ws_root_path, ".work.tmp.fresh"));
    try std.testing.expect(!h.fileExists(repo_rec.ws_root_path, ".work.tmp.stale_doc"));
}

test "E2E 53: B.5 restore --discard-changes preserves target-tracked file currently untracked with same content" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ws_id: []u8 = undefined;
    var ws_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "b5-ws", "--json" });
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

    // Track keep.txt in ckpt-1, remove from index via a snap without keep.txt, then place identical untracked keep.txt in work/.
    try h.writeFile(ws_work, "keep.txt", "same-bytes\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "b5-ws", "-m", "add keep", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const keep_abs = try Dir.path.join(gpa, &.{ ws_work, "keep.txt" });
    defer gpa.free(keep_abs);
    try Dir.cwd().deleteFile(h.io, keep_abs);
    {
        const r = try h.runCli(&.{ "metafs", "snap", "b5-ws", "-m", "rm keep", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.writeFile(ws_work, "keep.txt", "same-bytes\n");
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var ws_rec = (try h.getHydratedWs(gpa, &db, ws_id)).?;
    defer ws_rec.deinit(gpa);
    try std.testing.expect(ws_rec.index_path.len > 0);

    {
        const r = try h.runCli(&.{ "metafs", "restore", "b5-ws", "b5-ws@ckpt-1", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqual(@as(i64, 0), data.get("untracked_deleted").?.integer);
    }
    const got = try h.readFile(ws_work, "keep.txt");
    defer gpa.free(got);
    try std.testing.expectEqualStrings("same-bytes\n", got);
}

test "E2E 54: B.6 rm refuses unexported head/branch/* commits on ready and corrupted nodes matching ls export_fresh" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ws_id: []u8 = undefined;
    var ws_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "b6-ws", "--json" });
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

    // Create ckpt-1, restore back to base (so ckpt-1 lives only on branch/1, while worktree matches base!).
    try h.writeFile(ws_work, "src.txt", "branch-only-change\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "b6-ws", "-m", "c1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "b6-ws", "b6-ws@base", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const w = j.value.object.get("data").?.object.get("workspaces").?.array.items[0].object;
        try std.testing.expect(!w.get("export_fresh").?.bool);
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "b6-ws", "--json" }, .state_conflict, "UNEXPORTED_CHANGES");

    // Flip node to corrupted and confirm rm STILL refuses without --discard-unexported.
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try store.transitionWorkspaceState(&db, ws_id, .ready, .corrupted, 100);
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "b6-ws", "--json" }, .state_conflict, "UNEXPORTED_CHANGES");

    // --discard-unexported succeeds.
    {
        const r = try h.runCli(&.{ "metafs", "rm", "b6-ws", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
}

test "E2E 55: B.7 fork/snapshot dirty+public_base inheritance and export <snapshot> semantics" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    // Dirty host so create inherits host_dirty_state = dirty.
    try h.writeFile(h.repo_root, "src.txt", "host-dirty\n");
    var host_head_sha: [40]u8 = undefined;
    {
        var hr = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, true);
        defer hr.deinit(gpa);
        host_head_sha = git.parseShaHex(hr.stdout).?;
    }
    var p_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "dirty-p", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("dirty", d.get("host_dirty_state").?.string);
        p_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(p_work);

    // Fork from live dirty parent inherits host_dirty_state == dirty and public_base_sha == host HEAD.
    {
        const r = try h.runCli(&.{ "metafs", "create", "dirty-child", "--from", "dirty-p", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("dirty", d.get("host_dirty_state").?.string);
        try std.testing.expectEqualStrings(&host_head_sha, d.get("public_base_sha").?.string);
    }

    // Create a private snap on dirty-p, fork via snapshot SHA: public_base_sha must NOT be the private snap SHA.
    try h.writeFile(p_work, "src.txt", "snap-1\n");
    var snap_sha: [:0]u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "snap", "dirty-p", "-m", "s1", "--json" });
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

    // Remove dirty-p? Keep it or export bare snap SHA: check export <snap> --onto base rejects self/private with MISSING_BASE, --onto head succeeds with op_journal.node_id IS NULL.
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);

    // Bare private MetaFS-Node commit without origin -> --onto base MUST fail MISSING_BASE.
    const base_tree = try git.resolveTreeSha(gpa, h.io, repo_rec.git_dir_path, host_head_sha, &h.env_map);
    var orphan_snap_res = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{
        "commit-tree", &base_tree, "-m", "private-no-origin\n\nMetaFS-Node: ws_ghost000000001\nMetaFS-Seq: 1\nMetaFS-Kind: snap",
    }, false, &h.env_map);
    defer orphan_snap_res.deinit(gpa);
    const orphan_snap = git.parseShaHex(orphan_snap_res.stdout).?;
    try git.pinRefCas(gpa, h.io, repo_rec.git_dir_path, "orphan-snap", orphan_snap, git.zero_sha, &h.env_map);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", "pin:orphan-snap", "--branch", "metafs/bad-base", "-m", "x", "--onto", "base", "--json" }, .state_conflict, "MISSING_BASE");

    // export pin:orphan-snap --onto head succeeds and logs op_journal.node_id IS NULL.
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
    const sql = try std.fmt.allocPrintSentinel(gpa, "SELECT COUNT(*) FROM op_journal WHERE op_id = '{s}' AND node_id IS NULL;", .{exp_op_id}, 0);
    defer gpa.free(sql);
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(sql));
}

test "E2E 56: B.8 doctor cursor-next promote/reclaim, non-metafs ref reject, and MISSING_BASE -> corrupted" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var id_a: []u8 = undefined;
    var sha_a: [40]u8 = undefined;
    var id_b: []u8 = undefined;
    var sha_b: [40]u8 = undefined;
    var id_c: []u8 = undefined;
    var id_d: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "cn-promote", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        id_a = try gpa.dupe(u8, d.get("node_id").?.string);
        sha_a = git.parseShaHex(d.get("cursor_commit_sha").?.string).?;
    }
    defer gpa.free(id_a);
    {
        const r = try h.runCli(&.{ "metafs", "create", "cn-reclaim", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        id_b = try gpa.dupe(u8, d.get("node_id").?.string);
        sha_b = git.parseShaHex(d.get("cursor_commit_sha").?.string).?;
    }
    defer gpa.free(id_b);
    {
        const r = try h.runCli(&.{ "metafs", "create", "miss-base", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        id_c = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
    }
    defer gpa.free(id_c);
    {
        const r = try h.runCli(&.{ "metafs", "create", "bad-ref-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        id_d = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
    }
    defer gpa.free(id_d);

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);

    // 1. Orphan cursor-next matching ws.cursor_commit_sha -> promoted & reclaimed.
    const cn_a = try git.formatCursorNextRef(gpa, id_a);
    defer gpa.free(cn_a);
    const cur_a = try git.formatCursorRef(gpa, id_a);
    defer gpa.free(cur_a);
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, cn_a, sha_a, git.zero_sha, &h.env_map);

    // 2. Orphan cursor-next mismatching ws.cursor_commit_sha -> reclaimed only.
    const cn_b = try git.formatCursorNextRef(gpa, id_b);
    defer gpa.free(cn_b);
    const tree_b = try git.resolveTreeSha(gpa, h.io, repo_rec.git_dir_path, sha_b, &h.env_map);
    var other_res = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "commit-tree", &tree_b, "-p", &sha_b, "-m", "other" }, false, &h.env_map);
    defer other_res.deinit(gpa);
    const other_sha = git.parseShaHex(other_res.stdout).?;
    try git.updateRefCas(gpa, h.io, repo_rec.git_dir_path, cn_b, other_sha, git.zero_sha, &h.env_map);

    // 3. Non-refs/metafs/ ref inside op_journal.payload_json (snap op) must be refused and left untouched.
    const bad_pl = try std.fmt.allocPrint(gpa, "{{\"seq\":1,\"git_ref\":\"refs/heads/main\",\"expected_old_sha\":\"{s}\"}}", .{git.zero_sha});
    defer gpa.free(bad_pl);
    try store.beginOp(&db, "op_bad_ref_b8", repo_rec.repo_id, id_d, .snap, "ref_written", bad_pl, 999_999_999, 1);

    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(!data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), data.get("cursor_next_promoted").?.integer);
        try std.testing.expectEqual(@as(i64, 2), data.get("cursor_next_reclaimed").?.integer);
    }
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, cn_a, &h.env_map)) == null);
    const cur_a_after = (try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, cur_a, &h.env_map)).?;
    try std.testing.expectEqualStrings(&sha_a, &cur_a_after);
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, cn_b, &h.env_map)) == null);
    // refs/heads/main still exists and op_bad_ref_b8 is marked needs_doctor.
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, "refs/heads/main", &h.env_map)) != null);
    const bad_st = (try db.queryTextAlloc(gpa, "SELECT status FROM op_journal WHERE op_id = 'op_bad_ref_b8';")).?;
    defer gpa.free(bad_st);
    try std.testing.expectEqualStrings("needs_doctor", bad_st);

    // 4. --rebuild-cache on MISSING_BASE transitions .ready -> .corrupted and reports healthy == false.
    const base_c = try git.formatBaseRef(gpa, id_c);
    defer gpa.free(base_c);
    try git.deleteRefCas(gpa, h.io, repo_rec.git_dir_path, base_c, sha_a, &h.env_map);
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
    var wc = (try h.getHydratedWs(gpa, &db, id_c)).?;
    defer wc.deinit(gpa);
    try std.testing.expectEqual(core.NodeState.corrupted, wc.state);
}

test "E2E 57: B.9 7-char lowercase hex workspace name resolves before SHA across show/diff/export/create --from" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var work_p: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "deadbee", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        work_p = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(work_p);
    try h.writeFile(work_p, "src.txt", "hex-name-edit\n");

    // show
    {
        const r = try h.runCli(&.{ "metafs", "show", "deadbee", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("workspace", j.value.object.get("data").?.object.get("target_kind").?.string);
        try std.testing.expectEqualStrings("deadbee", j.value.object.get("data").?.object.get("name").?.string);
    }
    // diff
    {
        const r = try h.runCli(&.{ "metafs", "diff", "deadbee", "--stat", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("files_changed").?.integer);
    }
    // create --from deadbee
    {
        const r = try h.runCli(&.{ "metafs", "create", "from-hex", "--from", "deadbee", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("workspace", d.get("origin_kind").?.string);
        try std.testing.expectEqualStrings("deadbee", d.get("origin_source_name").?.string);
    }
    // export deadbee
    {
        const r = try h.runCli(&.{ "metafs", "export", "deadbee", "--branch", "metafs/hex", "-m", "hex-exp", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("workspace", j.value.object.get("data").?.object.get("source_kind").?.string);
    }
}

test "E2E 58: B.10 create --seeds matrix (none/host/<ws>) and rejects non-ready --seeds <ws>" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var src_work: []u8 = undefined;
    var src_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "seed-src", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        src_id = try gpa.dupe(u8, d.get("node_id").?.string);
        src_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(src_id);
    defer gpa.free(src_work);

    // Distinct seeds in host vs seed-src.
    try h.writeFile(h.repo_root, ".env.local", "FROM_HOST=1\n");
    try h.writeFile(src_work, ".env.local", "FROM_WS=1\n");

    // 1. --from seed-src --seeds none strips cloned ignored seeds.
    {
        const r = try h.runCli(&.{ "metafs", "create", "s-none", "--from", "seed-src", "--seeds", "none", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const wp = j.value.object.get("data").?.object.get("work_path").?.string;
        try std.testing.expect(!h.fileExists(wp, ".env.local"));
    }
    // 2. --from seed-src --seeds host copies host seeds.
    {
        const r = try h.runCli(&.{ "metafs", "create", "s-host", "--from", "seed-src", "--seeds", "host", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const wp = j.value.object.get("data").?.object.get("work_path").?.string;
        const got = try h.readFile(wp, ".env.local");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("FROM_HOST=1\n", got);
    }
    // 3. --from host --seeds seed-src copies seed-src seeds.
    {
        const r = try h.runCli(&.{ "metafs", "create", "s-ws", "--from", "host", "--seeds", "seed-src", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const wp = j.value.object.get("data").?.object.get("work_path").?.string;
        const got = try h.readFile(wp, ".env.local");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("FROM_WS=1\n", got);
    }
    // 4. Rejects non-ready --seeds <ws>.
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try store.transitionWorkspaceState(&db, src_id, .ready, .corrupted, 100);
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "s-bad", "--from", "host", "--seeds", "seed-src", "--json" }, .state_conflict, "INVALID_STATE");
}

test "E2E 59: B.11 try --json single line on failed auto-restore, exec needs_doctor NODE_BUSY, and git-shim=off ceiling" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ws_id: []u8 = undefined;
    var ws_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "b11-ws", "--json" });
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

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);
    var ws_rec = (try h.getHydratedWs(gpa, &db, ws_id)).?;
    defer ws_rec.deinit(gpa);

    // 1. --git-shim=off scrubs inherited GIT_DIR and sets GIT_CEILING_DIRECTORIES so git rev-parse cannot escape work/.
    {
        const parent_git = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".git" });
        defer gpa.free(parent_git);
        var gi = try git.runGitInCwd(gpa, h.io, repo_rec.ws_root_path, &.{ "init", "-b", "trap" }, false);
        defer gi.deinit(gpa);
        defer Dir.cwd().deleteTree(h.io, parent_git) catch {};

        const repo_git = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
        defer gpa.free(repo_git);
        try h.env_map.put("GIT_DIR", repo_git);
        defer _ = h.env_map.swapRemove("GIT_DIR");

        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "b11-ws", "--no-slot", "--git-shim=off", "--", "sh", "-c",
            "printf 'GD=%s\\nCEIL=%s\\n' \"${GIT_DIR-UNSET}\" \"${GIT_CEILING_DIRECTORIES-UNSET}\"; git rev-parse --show-toplevel",
        });
        defer r.deinit(gpa);
        try std.testing.expect(r.exit_code != 0);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "GD=UNSET") != null);
        const want_ceil = try std.fmt.allocPrint(gpa, "CEIL={s}", .{Dir.path.dirname(ws_work).?});
        defer gpa.free(want_ceil);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, want_ceil) != null);
    }

    // 2. try --json emits strictly ONE JSON line even when auto-restore fails (replace index_path with directory before exit 7).
    {
        const cmd_str = try std.fmt.allocPrint(gpa, "rm -f '{s}'; mkdir '{s}'; exit 7", .{ ws_rec.index_path, ws_rec.index_path });
        defer gpa.free(cmd_str);
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "try", "b11-ws", "--no-slot", "--json", "--", "sh", "-c", cmd_str,
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 7), r.exit_code);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.stdout, "\n"));
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expect(!d.get("auto_restored").?.bool);
        try std.testing.expect(d.get("restore_hint").? == .string);
        try std.testing.expect(j.value.object.get("warnings").?.array.items.len >= 1);
    }

    // 3. exec rejects needs_doctor op with NODE_BUSY.
    try store.beginOp(&db, "op_nd_exec_b11", repo_rec.repo_id, ws_id, .snap, "ref_written", "{}", 999_999_999, 1);
    try store.markOpStatus(&db, "op_nd_exec_b11", .needs_doctor, "stuck", 2);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "exec", "b11-ws", "--no-slot", "--json", "--", "true" }, .state_conflict, "NODE_BUSY");
}

test "E2E 60: B.12 git-shim multi-info/symlinked ro-gitdir/env, UTF-8 JSON sanitization, emitErrorDry, and repo git identity" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    // Configure local repo user.name/user.email and strip GIT_AUTHOR_*/GIT_COMMITTER_* from env_map.
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "user.name", "LocalAuthor" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "user.email", "local@example.com" }, false);
        defer r2.deinit(gpa);
    }
    _ = h.env_map.swapRemove("GIT_AUTHOR_NAME");
    _ = h.env_map.swapRemove("GIT_AUTHOR_EMAIL");
    _ = h.env_map.swapRemove("GIT_COMMITTER_NAME");
    _ = h.env_map.swapRemove("GIT_COMMITTER_EMAIL");

    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "sys", "init", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    // Dirty host so create mints a dirty base commit honoring repo user.name/user.email.
    try h.writeFile(h.repo_root, "src.txt", "dirty-id\n");
    var ws_work: []u8 = undefined;
    var base_sha: []u8 = undefined;
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "b12-ws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        ws_work = try gpa.dupe(u8, d.get("work_path").?.string);
        base_sha = try gpa.dupe(u8, d.get("base_commit_sha").?.string);
    }
    defer gpa.free(ws_work);
    defer gpa.free(base_sha);
    {
        var log_r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "show", "-s", "--format=%an<%ae>", base_sha }, true);
        defer log_r.deinit(gpa);
        try std.testing.expectEqualStrings("LocalAuthor<local@example.com>", std.mem.trim(u8, log_r.stdout, " \t\r\n"));
    }

    // snap also honors repo user.name/user.email.
    try h.writeFile(ws_work, "src.txt", "snap-id\n");
    var snap_sha: []u8 = undefined;
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "snap", "b12-ws", "-m", "s1", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        snap_sha = try gpa.dupe(u8, j.value.object.get("data").?.object.get("git_commit_sha").?.string);
    }
    defer gpa.free(snap_sha);
    {
        var log_r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "show", "-s", "--format=%an<%ae>", snap_sha }, true);
        defer log_r.deinit(gpa);
        try std.testing.expectEqualStrings("LocalAuthor<local@example.com>", std.mem.trim(u8, log_r.stdout, " \t\r\n"));
    }

    // emitErrorDry preserves dry_run: true on dirty restore --dry-run.
    try h.writeFile(ws_work, "src.txt", "dirty-for-dry\n");
    {
        const r = try h.runCli(&.{ "metafs", "restore", "b12-ws", "b12-ws@base", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        try std.testing.expectEqualStrings("DIRTY_WORKTREE", j.value.object.get("error").?.object.get("code").?.string);
    }

    // Raw invalid UTF-8 bytes in commit object round-trip via show --json as valid UTF-8 with U+FFFD.
    // (Use hash-object -t commit because git commit-tree transcodes non-UTF-8 -m/stdin as Latin-1.)
    const git_dir_b12 = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(git_dir_b12);
    const base_arr = git.parseShaHex(base_sha).?;
    const base_tree_b12 = try git.resolveTreeSha(gpa, h.io, git_dir_b12, base_arr, &h.env_map);
    const raw_commit = try std.fmt.allocPrint(
        gpa,
        "tree {s}\nauthor LocalAuthor <local@example.com> 1700000000 +0000\ncommitter LocalAuthor <local@example.com> 1700000000 +0000\n\nmsg-\xff\xfe-end\n",
        .{base_tree_b12},
    );
    defer gpa.free(raw_commit);
    var bad_snap_sha: [:0]u8 = undefined;
    {
        var ho = try git.runBareGitWithStdin(gpa, h.io, git_dir_b12, &.{ "hash-object", "-t", "commit", "-w", "--stdin" }, raw_commit, false, &h.env_map);
        defer ho.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ho.exit_code);
        bad_snap_sha = try gpa.dupeZ(u8, std.mem.trim(u8, ho.stdout, " \t\r\n"));
    }
    defer gpa.free(bad_snap_sha);
    {
        const r = try h.runCli(&.{ "metafs", "show", bad_snap_sha, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expect(std.unicode.utf8ValidateSlice(r.stdout));
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const msg_str = j.value.object.get("data").?.object.get("message").?.string;
        try std.testing.expect(std.mem.indexOf(u8, msg_str, "\xef\xbf\xbd") != null);
    }

    // git-shim rejects `--version --help` (126), symlinked ro-gitdir (126), and exports GIT_NO_LAZY_FETCH=1 / GIT_TERMINAL_PROMPT=0.
    _ = store;
    var env_r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "env", "b12-ws", "--git-shim=readonly", "--json" });
    defer env_r.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), env_r.exit_code);
    var ej = try parseJsonTree(gpa, env_r.stdout);
    defer ej.deinit();
    const shim_env = ej.value.object.get("data").?.object.get("env").?.object;
    const ro_dir = shim_env.get("METAFS_GIT_SHIM_GIT_DIR").?.string;
    const shim_path = shim_env.get("PATH").?.string;
    const first_path = std.mem.sliceTo(shim_path, ':');
    const shim_bin = try Dir.path.join(gpa, &.{ first_path, "git" });
    defer gpa.free(shim_bin);

    var senv = std.process.Environ.Map.init(gpa);
    defer senv.deinit();
    var sit = shim_env.iterator();
    while (sit.next()) |entry| {
        if (entry.value_ptr.* == .string) {
            try senv.put(entry.key_ptr.*, entry.value_ptr.*.string);
        }
    }
    // Baseline valid invocation passes (ensures subsequent 126s test the exact rejected condition).
    {
        var r = try runMetafsSubproc(gpa, h.io, shim_bin, ws_work, &senv, &.{ "rev-parse", "HEAD" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, shim_bin, ws_work, &senv, &.{ "--version", "--help" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 126), r.exit_code);
    }

    // Symlinked ro-gitdir -> exit 126.
    const ro_sym = try Dir.path.join(gpa, &.{ Dir.path.dirname(ro_dir).?, "ro-gitdir-sym" });
    defer gpa.free(ro_sym);
    try Dir.cwd().symLink(h.io, ro_dir, ro_sym, .{ .is_directory = true });
    try senv.put("METAFS_GIT_SHIM_GIT_DIR", ro_sym);
    {
        var r = try runMetafsSubproc(gpa, h.io, shim_bin, ws_work, &senv, &.{ "rev-parse", "HEAD" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 126), r.exit_code);
    }
}

test "E2E 53 (A): two-layer Git barrier survives git clean -fdx, blocks raw git, allows exec, and removes cleanly" {
    const gpa = std.testing.allocator;
    const cow = @import("cow");
    var h = try Harness.init(gpa);
    defer h.deinit();

    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.SkipZigTest);
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "sys", "init", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    var ws_work: []u8 = undefined;
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "bar-ws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(ws_work);

    const repo_store = try h.repoStorePath(gpa);
    defer gpa.free(repo_store);
    try std.testing.expect(std.mem.startsWith(u8, ws_work, repo_store));

    // Host `git status --porcelain` stays completely clean.
    {
        var gs = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "status", "--porcelain" }, true);
        defer gs.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gs.exit_code);
        try std.testing.expectEqualStrings("", std.mem.trim(u8, gs.stdout, " \t\r\n"));
    }

    // Host `git clean -fdx` skips `<repo>/.metafs/` completely.
    {
        var gc = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "clean", "-fdx" }, false);
        defer gc.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gc.exit_code);
    }
    try std.testing.expect(h.fileExists(repo_store, "state.db"));
    try std.testing.expect(h.fileExists(ws_work, "src.txt"));

    // Raw `git status` inside `.metafs/` (Layer 1) and `work/` (Layer 2) both exit 128.
    {
        var g1 = try git.runGitInCwd(gpa, h.io, repo_store, &.{"status"}, false);
        defer g1.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 128), g1.exit_code);
    }
    {
        var g2 = try git.runGitInCwd(gpa, h.io, ws_work, &.{"status"}, false);
        defer g2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 128), g2.exit_code);
    }

    // `metafs exec --git-shim=readonly -- git status` succeeds (exit 0).
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "bar-ws", "--git-shim=readonly", "--", "git", "status" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    // `rm -rf <repo>` (removeSubtree) succeeds with zero EACCES.
    const parent = Dir.path.dirname(h.repo_root).?;
    const repo_base = Dir.path.basename(h.repo_root);
    try cow.removeSubtree(parent, repo_base);
    try std.testing.expect(!h.fileExists(parent, repo_base));
}

test "E2E 54 (B): relocating repository via mv preserves all workspaces and refreshes bindings & ro-gitdir" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".metafs.json",
        \\{
        \\  "version": 1,
        \\  "bindings": {
        \\    "port_pool": { "base": 25000, "stride": 8 },
        \\    "ports": ["web"],
        \\    "dirs": ["data"],
        \\    "env": { "DATA_DIR": "${dirs.data}", "RT_DIR": "${runtime_dir}", "WORK_DIR": "${work_dir}" }
        \\  }
        \\}
    );
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", ".metafs.json" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "add bindings" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var old_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "mv-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        old_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(old_work);
    try h.writeFile(old_work, "src.txt", "before-mv\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "mv-ws", "-m", "before mv", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const moved_repo = try Dir.path.join(gpa, &.{ Dir.path.dirname(h.repo_root).?, "moved-repo" });
    defer gpa.free(moved_repo);
    try Dir.renameAbsolute(h.repo_root, moved_repo, h.io);

    const moved_store = try Dir.path.join(gpa, &.{ moved_repo, ".metafs" });
    defer gpa.free(moved_store);
    const runMoved = struct {
        fn call(a: std.mem.Allocator, hh: *Harness, cwd: []const u8, argv: []const [:0]const u8) !struct { code: core.ExitCode, stdout: []u8, stderr: []u8 } {
            var out_aw: Io.Writer.Allocating = .init(a);
            errdefer out_aw.deinit();
            var err_aw: Io.Writer.Allocating = .init(a);
            errdefer err_aw.deinit();
            const code = cli.runWithEnv(a, hh.io, &hh.env_map, cwd, argv, &out_aw.writer, &err_aw.writer);
            return .{ .code = code, .stdout = try out_aw.toOwnedSlice(), .stderr = try err_aw.toOwnedSlice() };
        }
    }.call;

    // `ls`, `show`, `diff`, `snap` all work in moved repo and expose moved paths.
    {
        const r = try runMoved(gpa, &h, moved_repo, &.{ "metafs", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var new_rt: []u8 = undefined;
    var new_bf: []u8 = undefined;
    {
        const r = try runMoved(gpa, &h, moved_repo, &.{ "metafs", "show", "mv-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expect(std.mem.startsWith(u8, d.get("work_path").?.string, moved_store));
        const b = d.get("bindings").?.object;
        new_rt = try gpa.dupe(u8, b.get("runtime_dir").?.string);
        new_bf = try gpa.dupe(u8, b.get("bindings_file").?.string);
        try std.testing.expect(std.mem.startsWith(u8, new_rt, moved_store));
    }
    defer gpa.free(new_rt);
    defer gpa.free(new_bf);

    {
        const r = try runMoved(gpa, &h, moved_repo, &.{ "metafs", "diff", "mv-ws@base..mv-ws", "--stat", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const new_work = blk: {
        const r = try runMoved(gpa, &h, moved_repo, &.{ "metafs", "show", "mv-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        break :blk try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    };
    defer gpa.free(new_work);
    try h.writeFile(new_work, "src.txt", "after-mv\n");
    {
        const r = try runMoved(gpa, &h, moved_repo, &.{ "metafs", "snap", "mv-ws", "-m", "after mv", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // `exec --git-shim=readonly -- git rev-parse HEAD` succeeds AND refreshes bindings.json on disk!
    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.SkipZigTest);
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, moved_repo, &h.env_map, &.{ "exec", "mv-ws", "--git-shim=readonly", "--", "git", "rev-parse", "HEAD" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    const bf_bytes = try Dir.cwd().readFileAlloc(h.io, new_bf, gpa, .limited(64 * 1024));
    defer gpa.free(bf_bytes);
    try std.testing.expect(std.mem.indexOf(u8, bf_bytes, moved_store) != null);
    try std.testing.expect(std.mem.indexOf(u8, bf_bytes, h.repo_root) == null);

    // `export` and `rm` both succeed cleanly after relocation.
    {
        const r = try runMoved(gpa, &h, moved_repo, &.{ "metafs", "export", "mv-ws", "--branch", "metafs/mv-out", "-m", "relocated export", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try runMoved(gpa, &h, moved_repo, &.{ "metafs", "rm", "mv-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
}

test "E2E 55 (C): cross-project host port non-collision, zero metadata in resources.db, and sys resources ls/release" {
    const gpa = std.testing.allocator;
    const store = @import("store");
    var h = try Harness.init(gpa);
    defer h.deinit();

    const base_dir = Dir.path.dirname(h.repo_root).?;
    const repo_b = try Dir.path.join(gpa, &.{ base_dir, "repo_beta" });
    defer gpa.free(repo_b);
    try Dir.cwd().createDirPath(h.io, repo_b);
    {
        var r = try git.runGitInCwd(gpa, h.io, repo_b, &.{ "init", "-b", "main" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    const shared_cfg =
        \\{
        \\  "version": 1,
        \\  "bindings": {
        \\    "port_pool": { "base": 26000, "stride": 8 },
        \\    "ports": ["app", "metrics"]
        \\  },
        \\  "slots": {
        \\    "debug": { "kind": "port", "scope": "host" }
        \\  }
        \\}
    ;
    try h.writeFile(h.repo_root, ".metafs.json", shared_cfg);
    try h.writeFile(repo_b, ".metafs.json", shared_cfg);
    try h.writeFile(repo_b, "b.txt", "beta\n");
    inline for (.{ h.repo_root, repo_b }) |rp| {
        var r1 = try git.runGitInCwd(gpa, h.io, rp, &.{ "add", "." }, false);
        defer r1.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r1.exit_code);
        var r2 = try git.runGitInCwd(gpa, h.io, rp, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "cfg" }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    const runIn = struct {
        fn call(a: std.mem.Allocator, hh: *Harness, cwd: []const u8, argv: []const [:0]const u8) !struct { code: core.ExitCode, stdout: []u8, stderr: []u8 } {
            var out_aw: Io.Writer.Allocating = .init(a);
            errdefer out_aw.deinit();
            var err_aw: Io.Writer.Allocating = .init(a);
            errdefer err_aw.deinit();
            const code = cli.runWithEnv(a, hh.io, &hh.env_map, cwd, argv, &out_aw.writer, &err_aw.writer);
            return .{ .code = code, .stdout = try out_aw.toOwnedSlice(), .stderr = try err_aw.toOwnedSlice() };
        }
    }.call;

    var repo_a_id: []u8 = undefined;
    var repo_b_id: []u8 = undefined;
    {
        const r = try runIn(gpa, &h, h.repo_root, &.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        repo_a_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("repo_id").?.string);
    }
    defer gpa.free(repo_a_id);
    {
        const r = try runIn(gpa, &h, repo_b, &.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        repo_b_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("repo_id").?.string);
    }
    defer gpa.free(repo_b_id);

    var ports: [6]i64 = undefined;
    var work_a: []u8 = undefined;
    var work_b: []u8 = undefined;
    {
        const r = try runIn(gpa, &h, h.repo_root, &.{ "metafs", "create", "wsA", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        const b = d.get("bindings").?.object;
        work_a = try gpa.dupe(u8, d.get("work_path").?.string);
        ports[0] = b.get("ports").?.object.get("app").?.object.get("value").?.integer;
        ports[1] = b.get("ports").?.object.get("metrics").?.object.get("value").?.integer;
        ports[2] = try std.fmt.parseInt(i64, b.get("slots").?.object.get("debug").?.string, 10);
    }
    defer gpa.free(work_a);
    {
        const r = try runIn(gpa, &h, repo_b, &.{ "metafs", "create", "wsB", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        const b = d.get("bindings").?.object;
        work_b = try gpa.dupe(u8, d.get("work_path").?.string);
        ports[3] = b.get("ports").?.object.get("app").?.object.get("value").?.integer;
        ports[4] = b.get("ports").?.object.get("metrics").?.object.get("value").?.integer;
        ports[5] = try std.fmt.parseInt(i64, b.get("slots").?.object.get("debug").?.string, 10);
    }
    defer gpa.free(work_b);

    // ALL 6 ports across both repos and both `bindings.ports` + `slots.debug` must be strictly distinct!
    for (ports, 0..) |p1, i| {
        for (ports[i + 1 ..]) |p2| {
            try std.testing.expect(p1 != p2);
        }
    }

    // Privacy invariant: zero project metadata inside `<METAFS_HOME>/resources.db`.
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    {
        var rdb = try store.Db.openFileReadOnly(rdb_z);
        defer rdb.close();
        const allocs = try store.listHostAllocations(gpa, &rdb);
        defer store.freeRecords(store.HostAllocationRecord, gpa, allocs);
        try std.testing.expectEqual(@as(usize, 6), allocs.len);
        const forbidden = [_][]const u8{ repo_a_id, repo_b_id, h.repo_root, repo_b, "repo_beta", work_a, work_b, "wsA", "wsB" };
        for (allocs) |al| {
            for (forbidden) |needle| {
                try std.testing.expect(std.mem.indexOf(u8, al.pool_name, needle) == null);
                try std.testing.expect(std.mem.indexOf(u8, al.item_key, needle) == null);
                try std.testing.expect(std.mem.indexOf(u8, al.value_json, needle) == null);
                try std.testing.expect(std.mem.indexOf(u8, al.owner_token, needle) == null);
            }
        }
    }

    // `sys resources ls --json` shows 6 allocations; `rm wsA` frees 3; `sys resources release` frees orphan.
    var tok_b: []u8 = undefined;
    {
        const r = try runIn(gpa, &h, h.repo_root, &.{ "metafs", "sys", "resources", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const arr = j.value.object.get("data").?.object.get("allocations").?.array.items;
        try std.testing.expectEqual(@as(usize, 6), arr.len);
    }
    {
        const r = try runIn(gpa, &h, h.repo_root, &.{ "metafs", "rm", "wsA", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try runIn(gpa, &h, h.repo_root, &.{ "metafs", "sys", "resources", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const arr = j.value.object.get("data").?.object.get("allocations").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), arr.len);
        tok_b = try gpa.dupe(u8, arr[0].object.get("owner_token").?.string);
    }
    defer gpa.free(tok_b);
    {
        const tok_bz = try gpa.dupeZ(u8, tok_b);
        defer gpa.free(tok_bz);
        const r = try runIn(gpa, &h, h.repo_root, &.{ "metafs", "sys", "resources", "release", tok_bz, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 3), j.value.object.get("data").?.object.get("released_count").?.integer);
    }
}

test "E2E 56 (D): flexible key:value project & host slot pools, template expansion, METAFS_SLOT_*, and SLOT_RESOURCE_EXHAUSTED" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.SkipZigTest);

    try h.writeFile(h.metafs_home, "resources.json",
        \\{
        \\  "port_range": { "min": 27000, "max": 27100 },
        \\  "pools": {
        \\    "gpu": ["gpu0", "gpu1"]
        \\  }
        \\}
    );
    try h.writeFile(h.repo_root, ".metafs.json",
        \\{
        \\  "version": 1,
        \\  "slots": {
        \\    "db": { "kind": "pool", "scope": "project", "values": ["pg-a", "pg-b"] },
        \\    "server": { "kind": "pool", "scope": "project", "values": [{"ip":"10.0.1.10","user":"dev1"}, {"ip":"10.0.1.11","user":"dev2"}] },
        \\    "gpu": { "kind": "pool", "scope": "host", "pool": "gpu" },
        \\    "api_port": { "kind": "port", "scope": "host" },
        \\    "ssh_cmd": { "kind": "template", "value": "ssh ${slots.server.user}@${slots.server.ip} -p ${slots.api_port}" },
        \\    "region": "us-east"
        \\  }
        \\}
    );
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", ".metafs.json" }, false);
        defer r1.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r1.exit_code);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "slots" }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    var ws1_ip: []u8 = undefined;
    var ws1_gpu: []u8 = undefined;
    var ws1_bf: []u8 = undefined;
    var ws1_ssh: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "s1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const b = j.value.object.get("data").?.object.get("bindings").?.object;
        const slots = b.get("slots").?.object;
        ws1_ip = try gpa.dupe(u8, slots.get("server.ip").?.string);
        ws1_gpu = try gpa.dupe(u8, slots.get("gpu").?.string);
        ws1_ssh = try gpa.dupe(u8, slots.get("ssh_cmd").?.string);
        ws1_bf = try gpa.dupe(u8, b.get("bindings_file").?.string);
        try std.testing.expectEqualStrings("us-east", slots.get("region").?.string);
        try std.testing.expect(std.mem.startsWith(u8, ws1_ssh, "ssh dev1@10.0.1.10 -p "));
    }
    defer gpa.free(ws1_ip);
    defer gpa.free(ws1_gpu);
    defer gpa.free(ws1_ssh);
    defer gpa.free(ws1_bf);

    {
        const r = try h.runCli(&.{ "metafs", "create", "s2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const slots = j.value.object.get("data").?.object.get("bindings").?.object.get("slots").?.object;
        try std.testing.expect(!std.mem.eql(u8, ws1_ip, slots.get("server.ip").?.string));
        try std.testing.expect(!std.mem.eql(u8, ws1_gpu, slots.get("gpu").?.string));
    }

    // `show --json`, `ls --json`, `bindings.json`, and `exec -- env` expose slots & METAFS_SLOT_*.
    {
        const r = try h.runCli(&.{ "metafs", "show", "s1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings(ws1_ssh, j.value.object.get("data").?.object.get("bindings").?.object.get("slots").?.object.get("ssh_cmd").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const wss = j.value.object.get("data").?.object.get("workspaces").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), wss.len);
        try std.testing.expectEqualStrings("us-east", wss[0].object.get("slots").?.object.get("region").?.string);
    }
    const bf_raw = try Dir.cwd().readFileAlloc(h.io, ws1_bf, gpa, .limited(64 * 1024));
    defer gpa.free(bf_raw);
    try std.testing.expect(std.mem.indexOf(u8, bf_raw, ws1_ssh) != null);
    {
        var er = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "s1", "--no-slot", "--", "env" });
        defer er.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), er.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, er.stdout, "METAFS_SLOT_REGION=us-east") != null);
        try std.testing.expect(std.mem.indexOf(u8, er.stdout, "METAFS_SLOT_SERVER_IP=10.0.1.10") != null);
        try std.testing.expect(std.mem.indexOf(u8, er.stdout, "METAFS_SLOT_GPU=gpu0") != null);
    }

    // 3rd workspace fails closed with SLOT_RESOURCE_EXHAUSTED.
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "s3", "--json" }, .state_conflict, "SLOT_RESOURCE_EXHAUSTED");

    // Removing s1 frees its pool items so s3 now succeeds and reuses them.
    {
        const r = try h.runCli(&.{ "metafs", "rm", "s1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "s3", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const slots = j.value.object.get("data").?.object.get("bindings").?.object.get("slots").?.object;
        try std.testing.expectEqualStrings("10.0.1.10", slots.get("server.ip").?.string);
        try std.testing.expectEqualStrings("gpu0", slots.get("gpu").?.string);
    }
}

test "E2E 57 (E): strict sandbox fallback via METAFS_HOST_RESOURCES=local and unwritable METAFS_HOME" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.SkipZigTest);
    const base_dir = Dir.path.dirname(h.metafs_home).?;
    const ro_home = try Dir.path.join(gpa, &.{ base_dir, "ro_metafs_home" });
    defer gpa.free(ro_home);
    try Dir.cwd().createDirPath(h.io, ro_home);

    // 1. Explicit METAFS_HOST_RESOURCES=local.
    {
        var env = try h.env_map.clone(gpa);
        defer env.deinit();
        try env.put("METAFS_HOME", ro_home);
        try env.put("METAFS_HOST_RESOURCES", "local");
        var r_init = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env, &.{ "sys", "init", "--json" });
        defer r_init.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_init.exit_code);
        var r_cr = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env, &.{ "create", "loc-ws", "--json" });
        defer r_cr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_cr.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r_cr.stdout, "LOCAL_RESOURCE_POOL_FALLBACK") != null);
        var r_env = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env, &.{ "env", "loc-ws", "--json" });
        defer r_env.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_env.exit_code);
        var r_ex = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env, &.{ "exec", "loc-ws", "--", "true" });
        defer r_ex.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_ex.exit_code);
        var r_ls = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env, &.{ "leases", "--json" });
        defer r_ls.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_ls.exit_code);
        var r_rm = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env, &.{ "rm", "loc-ws", "--json" });
        defer r_rm.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_rm.exit_code);
        try std.testing.expect(!h.fileExists(ro_home, "resources.db"));
    }

    // 2. Unwritable read-only METAFS_HOME (0555) falls back cleanly with LOCAL_RESOURCE_POOL_FALLBACK.
    if (@hasDecl(std.c, "chmod") and (!@hasDecl(std.c, "geteuid") or std.c.geteuid() != 0)) {
        const ro_z = try gpa.dupeZ(u8, ro_home);
        defer gpa.free(ro_z);
        _ = std.c.chmod(ro_z.ptr, 0o555);
        defer _ = std.c.chmod(ro_z.ptr, 0o755);

        var env = try h.env_map.clone(gpa);
        defer env.deinit();
        try env.put("METAFS_HOME", ro_home);
        var r_cr = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env, &.{ "create", "ro-ws", "--json" });
        defer r_cr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_cr.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r_cr.stdout, "LOCAL_RESOURCE_POOL_FALLBACK") != null);
        try std.testing.expect(!h.fileExists(ro_home, "resources.db"));
    }
}

test "E2E 58 (F): sys doctor --repair recovers two-DB crashed create & rm ops and repairs corrupted barrier" {
    const gpa = std.testing.allocator;
    const store = @import("store");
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

    // Inject crashed `create` op + `creating` workspace + claimed host & project allocations.
    try db.exec(
        "INSERT INTO workspaces (node_id, repo_id, name, state, backend_used, work_path, index_path, base_commit_sha, cursor_commit_sha, origin_kind, host_alloc_token, created_at_ms, updated_at_ms) " ++
            "VALUES ('ws_dead_cr', (SELECT repo_id FROM repos LIMIT 1), 'dead-cr', 'creating', 'clonefile', 'nodes/ws_dead_cr/work', 'nodes/ws_dead_cr/index', '', '', 'host', 'tok_dead_cr', 1, 1);",
    );
    try db.exec(
        "INSERT INTO project_slot_allocations (pool_name, item_key, value_json, node_id, allocated_at_ms) " ++
            "VALUES ('db', 'pg-a', '\"pg-a\"', 'ws_dead_cr', 1);",
    );
    try store.beginOp(&db, "op_dead_cr", repo_rec.repo_id, "ws_dead_cr", .create, "clone_tree", "{\"host_alloc_token\":\"tok_dead_cr\"}", 999_999_999, 1);
    try rdb.exec(
        "INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, allocated_at_ms) " ++
            "VALUES ('__ports__', '28000', '{\"port\":28000}', 'tok_dead_cr', 1);",
    );

    // Inject crashed `rm` op + `deleting` workspace + claimed host & project allocations.
    try db.exec(
        "INSERT INTO workspaces (node_id, repo_id, name, state, backend_used, work_path, index_path, base_commit_sha, cursor_commit_sha, origin_kind, host_alloc_token, created_at_ms, updated_at_ms) " ++
            "VALUES ('ws_dead_rm', (SELECT repo_id FROM repos LIMIT 1), 'dead-rm', 'deleting', 'clonefile', 'nodes/ws_dead_rm/work', 'nodes/ws_dead_rm/index', '0000000000000000000000000000000000000000', '0000000000000000000000000000000000000000', 'host', 'tok_dead_rm', 1, 1);",
    );
    try db.exec(
        "INSERT INTO project_slot_allocations (pool_name, item_key, value_json, node_id, allocated_at_ms) " ++
            "VALUES ('db', 'pg-b', '\"pg-b\"', 'ws_dead_rm', 1);",
    );
    try store.beginOp(&db, "op_dead_rm", repo_rec.repo_id, "ws_dead_rm", .rm, "deleting", "{\"host_alloc_token\":\"tok_dead_rm\"}", 999_999_999, 2);
    try rdb.exec(
        "INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, allocated_at_ms) " ++
            "VALUES ('__ports__', '28001', '{\"port\":28001}', 'tok_dead_rm', 2);",
    );

    // Corrupt Layer-2 barrier file.
    const l2_path = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".git" });
    defer gpa.free(l2_path);
    const l2_z = try gpa.dupeZ(u8, l2_path);
    defer gpa.free(l2_z);
    if (@hasDecl(std.c, "chmod")) _ = std.c.chmod(l2_z.ptr, 0o644);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = l2_path, .data = "corrupted\n" });

    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys doctor");
        try std.testing.expect(data.get("healthy").?.bool);
    }

    try std.testing.expectEqual(@as(i64, 0), try rdb.queryInt("SELECT COUNT(*) FROM host_resource_allocations;"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM project_slot_allocations;"));
    var cr_after = (try h.getHydratedWs(gpa, &db, "ws_dead_cr")).?;
    defer cr_after.deinit(gpa);
    try std.testing.expectEqual(core.NodeState.corrupted, cr_after.state);
    try std.testing.expect((try h.getHydratedWs(gpa, &db, "ws_dead_rm")) == null);
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM deleted_workspaces WHERE node_id = 'ws_dead_rm';"));
    const l2_after = try Dir.cwd().readFileAlloc(h.io, l2_path, gpa, .limited(256));
    defer gpa.free(l2_after);
    try std.testing.expect(std.mem.indexOf(u8, l2_after, "not a git repository") != null);
}
