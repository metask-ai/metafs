//! Shared E2E test harness and helpers for modular `src/cli/e2e/*_test.zig` suites.
//! Uses isolated `METAFS_HOME` and real temp git repositories inside `std.testing.tmpDir`,
//! executing under `std.testing.allocator` with zero leak tolerance.

const std = @import("std");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const cli = @import("cli");
const Io = std.Io;
const Dir = Io.Dir;

pub const Harness = struct {
    allocator: std.mem.Allocator,
    io: Io,
    tmp: std.testing.TmpDir,
    metafs_home: []u8,
    repo_root: []u8,
    env_map: std.process.Environ.Map,

    pub fn init(allocator: std.mem.Allocator) !Harness {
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

    pub fn deinit(self: *Harness) void {
        self.env_map.deinit();
        self.allocator.free(self.repo_root);
        self.allocator.free(self.metafs_home);
        self.tmp.cleanup();
    }

    pub fn repoStorePath(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        return Dir.path.join(allocator, &.{ self.repo_root, ".metafs" });
    }

    pub fn projectDbPath(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        const rs = try self.repoStorePath(allocator);
        defer allocator.free(rs);
        return store.projectStateDbPath(allocator, rs);
    }

    pub fn projectLocksDir(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        const rs = try self.repoStorePath(allocator);
        defer allocator.free(rs);
        return store.projectLocksDir(allocator, rs);
    }

    pub fn resourcesDbPath(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        return store.hostResourcesDbPath(allocator, self.metafs_home);
    }

    pub fn resourcesLocksDir(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        return store.hostResourcesLocksDir(allocator, self.metafs_home);
    }

    pub fn getHydratedRepo(self: *const Harness, allocator: std.mem.Allocator, db: *store.Db) !?store.RepoRecord {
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

    pub fn getHydratedWs(self: *const Harness, allocator: std.mem.Allocator, db: *store.Db, node_id: []const u8) !?store.WorkspaceRecord {
        var ws = (try store.getWorkspaceById(allocator, db, node_id)) orelse return null;
        errdefer ws.deinit(allocator);
        const rs = try self.repoStorePath(allocator);
        defer allocator.free(rs);
        try store.hydrateWorkspacePaths(allocator, rs, &ws);
        return ws;
    }

    pub fn initGitRepo(self: *Harness) !void {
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

    pub fn writeFile(self: *Harness, dir_abs: []const u8, rel: []const u8, content: []const u8) !void {
        const p = try Dir.path.join(self.allocator, &.{ dir_abs, rel });
        defer self.allocator.free(p);
        if (Dir.path.dirname(p)) |parent| {
            try Dir.cwd().createDirPath(self.io, parent);
        }
        try Dir.cwd().writeFile(self.io, .{ .sub_path = p, .data = content });
    }

    pub fn readFile(self: *Harness, dir_abs: []const u8, rel: []const u8) ![]u8 {
        const p = try Dir.path.join(self.allocator, &.{ dir_abs, rel });
        defer self.allocator.free(p);
        return try Dir.cwd().readFileAlloc(self.io, p, self.allocator, .limited(1024 * 1024));
    }

    pub fn fileExists(self: *const Harness, dir_abs: []const u8, rel: []const u8) bool {
        const p = Dir.path.join(self.allocator, &.{ dir_abs, rel }) catch return false;
        defer self.allocator.free(p);
        _ = Dir.cwd().statFile(self.io, p, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    pub const CliResult = struct { code: core.ExitCode, stdout: []u8, stderr: []u8 };

    pub fn runCli(self: *Harness, argv: []const [:0]const u8) !CliResult {
        return self.runCliInDir(self.repo_root, argv);
    }

    pub fn runCliInDir(self: *Harness, cwd: []const u8, argv: []const [:0]const u8) !CliResult {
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

    pub const InvariantOpts = struct {
        expect_zero_leases: bool = true,
        run_fsck: bool = false,
        repo_id: ?[]const u8 = null,
    };

    /// Global cross-layer oracle checking invariants that individual command tests overlook:
    /// 1. Host HEAD/status/config/index/non-metafs refs unchanged.
    /// 2. Zero `.metafs/` or `.git/` leaked inside any ready workspace `work_path`.
    /// 3. Every `refs/metafs/nodes/<node_id>/*` ref belongs to a live row in `workspaces`.
    /// 4. `resources.db` holds zero project metadata (and zero build leases when quiescent).
    /// 5. Zero stray `.lock` files under `<repo>/.git/refs/metafs`.
    /// 6. Optional `git fsck --strict --no-dangling`.
    pub fn assertGlobalInvariants(self: *const Harness, baseline: HostGitSnapshot, opts: InvariantOpts) !void {
        const a = self.allocator;

        // 1. Host zero-mutation check.
        var cur_host = try HostGitSnapshot.capture(a, self.io, self.repo_root, &self.env_map);
        defer cur_host.deinit(a);
        try baseline.expectHostUntouched(cur_host);

        // 2 & 3. Worktree isolation + Git <-> DB ref parity.
        const rs = try self.repoStorePath(a);
        defer a.free(rs);
        const db_plain = try store.projectStateDbPath(a, rs);
        defer a.free(db_plain);
        const db_z = try a.dupeZ(u8, db_plain);
        defer a.free(db_z);
        var db = try store.Db.openFileReadOnly(db_z);
        defer db.close();

        var repo_opt = try store.getPrimaryRepo(a, &db);
        defer if (repo_opt) |*r| r.deinit(a);
        const repo_rec = repo_opt orelse return error.TestUnexpectedResult;
        const wss = try store.listWorkspaces(a, &db, repo_rec.repo_id);
        defer store.freeRecords(store.WorkspaceRecord, a, wss);

        var live_ids: std.StringHashMap(void) = .init(a);
        defer live_ids.deinit();
        for (wss) |*ws| {
            try live_ids.put(ws.node_id, {});
            if (ws.state == .ready) {
                const abs_work = try store.resolveProjectPath(a, rs, ws.work_path);
                defer a.free(abs_work);
                try std.testing.expect(!self.fileExists(abs_work, ".metafs"));
                try std.testing.expect(!self.fileExists(abs_work, ".git"));
            }
        }

        const git_dir = try Dir.path.join(a, &.{ self.repo_root, ".git" });
        defer a.free(git_dir);
        {
            var it = std.mem.splitScalar(u8, cur_host.refs, '\n');
            while (it.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " \t\r");
                if (trimmed.len == 0) continue;
                const sp = std.mem.indexOfScalar(u8, trimmed, ' ') orelse continue;
                const refname = trimmed[sp + 1 ..];
                const prefix = "refs/metafs/nodes/";
                if (std.mem.startsWith(u8, refname, prefix)) {
                    const rest = refname[prefix.len..];
                    const nid = std.mem.sliceTo(rest, '/');
                    if (!live_ids.contains(nid)) {
                        std.debug.print("INVARIANT VIOLATION: orphan node ref `{s}` (node_id `{s}` absent from workspaces)\n", .{ refname, nid });
                        return error.TestUnexpectedResult;
                    }
                }
            }
        }

        // 4. `resources.db` zero-metadata privacy & lease hygiene.
        const rdb_plain = try self.resourcesDbPath(a);
        defer a.free(rdb_plain);
        if (Dir.cwd().statFile(self.io, rdb_plain, .{ .follow_symlinks = false })) |_| {
            const rdb_z = try a.dupeZ(u8, rdb_plain);
            defer a.free(rdb_z);
            var rdb = try store.Db.openFileReadOnly(rdb_z);
            defer rdb.close();

            if ((try rdb.queryInt("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='host_resource_allocations';")) > 0) {
                const allocs = try store.listHostAllocations(a, &rdb);
                defer store.freeRecords(store.HostAllocationRecord, a, allocs);
                for (allocs) |al| {
                    const haystacks = [_][]const u8{ al.pool_name, al.item_key, al.value_json, al.owner_token };
                    for (haystacks) |hs| {
                        try std.testing.expect(std.mem.indexOf(u8, hs, self.repo_root) == null);
                        if (opts.repo_id) |rid| try std.testing.expect(std.mem.indexOf(u8, hs, rid) == null);
                        for (wss) |ws| {
                            if (ws.name.len >= 3) {
                                try std.testing.expect(std.mem.indexOf(u8, hs, ws.name) == null);
                            }
                        }
                    }
                }
            }
            if (opts.expect_zero_leases and (try rdb.queryInt("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='build_slot_leases';")) > 0) {
                try std.testing.expectEqual(@as(i64, 0), try rdb.queryInt("SELECT COUNT(*) FROM build_slot_leases;"));
            }
            if (opts.expect_zero_leases and (try rdb.queryInt("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='resource_locks';")) > 0) {
                try std.testing.expectEqual(@as(i64, 0), try rdb.queryInt("SELECT COUNT(*) FROM resource_locks;"));
            }
        } else |_| {}
        if (opts.expect_zero_leases and (try db.queryInt("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='build_slot_leases';")) > 0) {
            try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM build_slot_leases;"));
        }
        if (opts.expect_zero_leases and (try db.queryInt("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='resource_locks';")) > 0) {
            try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM resource_locks;"));
        }

        // 5. Zero stray `.lock` files under `<repo>/.git/refs/metafs`.
        const metafs_refs_dir = try Dir.path.join(a, &.{ git_dir, "refs/metafs" });
        defer a.free(metafs_refs_dir);
        if (Dir.cwd().openDir(self.io, metafs_refs_dir, .{ .iterate = true, .follow_symlinks = false })) |dir_val| {
            var dir = dir_val;
            defer dir.close(self.io);
            var walker = try dir.walk(a);
            defer walker.deinit();
            while (try walker.next(self.io)) |entry| {
                if (std.mem.endsWith(u8, entry.basename, ".lock")) {
                    std.debug.print("INVARIANT VIOLATION: stray ref lock `{s}`\n", .{entry.path});
                    return error.TestUnexpectedResult;
                }
            }
        } else |_| {}

        // 6. Optional strict Git fsck.
        if (opts.run_fsck) {
            var fsck = try git.runGitInCwd(a, self.io, self.repo_root, &.{ "fsck", "--strict", "--no-dangling" }, true);
            defer fsck.deinit(a);
            try std.testing.expectEqual(@as(u8, 0), fsck.exit_code);
        }
    }
};

pub fn parseJsonTree(allocator: std.mem.Allocator, raw: []const u8) !std.json.Parsed(std.json.Value) {
    const trimmed = std.mem.trimEnd(u8, raw, "\n");
    return try std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{});
}

pub fn backdatePathMtimeHours(io: Io, path: []const u8, hours: i128) !void {
    const now_ns: i128 = @intCast(Io.Clock.real.now(io).toNanoseconds());
    const target_ns: i128 = now_ns - hours * 3_600 * 1_000_000_000;
    try Dir.cwd().setTimestamps(io, path, .{
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(target_ns)) },
    });
}

pub fn assertV2OkEnvelope(val: std.json.Value, expected_cmd: []const u8) !std.json.ObjectMap {
    const obj = val.object;
    try std.testing.expect(obj.get("ok").?.bool);
    try std.testing.expectEqual(@as(i64, 2), obj.get("schema_version").?.integer);
    try std.testing.expectEqualStrings(expected_cmd, obj.get("command").?.string);
    try std.testing.expect(obj.get("warnings").? == .array);
    return obj.get("data").?.object;
}

pub fn countFilesInDir(allocator: std.mem.Allocator, io: Io, dir_abs: []const u8) !usize {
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

pub fn expectCliErrorCode(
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

pub fn countRefsUnder(allocator: std.mem.Allocator, io: Io, git_dir: []const u8, prefix: []const u8, env_map: *const std.process.Environ.Map) !usize {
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

pub fn runMetafsSubproc(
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

pub fn snapshotFileBytesAndMtime(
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

pub const HostGitSnapshot = struct {
    head: []u8,
    status: []u8,
    refs: []u8,
    non_metafs_refs: []u8,
    config: []u8,
    index_bytes: []u8,

    fn filterNonMetafsRefs(allocator: std.mem.Allocator, raw_refs: []const u8) ![]u8 {
        var aw: Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        var it = std.mem.splitScalar(u8, raw_refs, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trimEnd(u8, line, "\r");
            if (trimmed.len == 0) continue;
            if (std.mem.indexOfScalar(u8, trimmed, ' ')) |sp| {
                const refname = trimmed[sp + 1 ..];
                if (std.mem.startsWith(u8, refname, "refs/metafs/") or
                    std.mem.startsWith(u8, refname, "refs/heads/metafs/"))
                {
                    continue;
                }
            }
            try aw.writer.writeAll(trimmed);
            try aw.writer.writeByte('\n');
        }
        return aw.toOwnedSlice();
    }

    pub fn capture(allocator: std.mem.Allocator, io: Io, repo_root: []const u8, env_map: *const std.process.Environ.Map) !HostGitSnapshot {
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

        const idx_path = try Dir.path.join(allocator, &.{ git_dir, "index" });
        defer allocator.free(idx_path);
        const idx_bytes = Dir.cwd().readFileAlloc(io, idx_path, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => try allocator.dupe(u8, ""),
            else => return err,
        };
        errdefer allocator.free(idx_bytes);

        const non_metafs = try filterNonMetafsRefs(allocator, r_refs.stdout);
        errdefer allocator.free(non_metafs);

        return .{
            .head = try allocator.dupe(u8, r_head.stdout),
            .status = try allocator.dupe(u8, r_status.stdout),
            .refs = try allocator.dupe(u8, r_refs.stdout),
            .non_metafs_refs = non_metafs,
            .config = cfg,
            .index_bytes = idx_bytes,
        };
    }

    pub fn deinit(self: *HostGitSnapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.head);
        allocator.free(self.status);
        allocator.free(self.refs);
        allocator.free(self.non_metafs_refs);
        allocator.free(self.config);
        allocator.free(self.index_bytes);
    }

    pub fn expectEqual(expected: HostGitSnapshot, actual: HostGitSnapshot) !void {
        try std.testing.expectEqualStrings(expected.head, actual.head);
        try std.testing.expectEqualStrings(expected.status, actual.status);
        try std.testing.expectEqualStrings(expected.refs, actual.refs);
        try std.testing.expectEqualStrings(expected.config, actual.config);
        try std.testing.expectEqualSlices(u8, expected.index_bytes, actual.index_bytes);
    }

    pub fn expectHostUntouched(expected: HostGitSnapshot, actual: HostGitSnapshot) !void {
        try std.testing.expectEqualStrings(expected.head, actual.head);
        try std.testing.expectEqualStrings(expected.status, actual.status);
        try std.testing.expectEqualStrings(expected.non_metafs_refs, actual.non_metafs_refs);
        try std.testing.expectEqualStrings(expected.config, actual.config);
        try std.testing.expectEqualSlices(u8, expected.index_bytes, actual.index_bytes);
    }
};

pub fn assertEffectsObjectKeys(effects_val: std.json.Value) !std.json.ObjectMap {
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

