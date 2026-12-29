//! Multi-call `zig` PATH shim (`<repo_store>/shims/zig/zig` -> canonical `metafs` exe).
//! Ensures `zig build` invocations nested inside `sh -c`, Makefiles, or test scripts honor
//! `METAFS_BUILD_JOBS` granted by the pooled build-slot lease, without touching `PATH`,
//! `METAFS_GIT_SHIM_*`, or `ZIG_*` environment variables.

const std = @import("std");
const core = @import("core");
const git = @import("git");

const Io = std.Io;
const Dir = Io.Dir;

var shim_tmp_counter: std.atomic.Value(u64) = .init(0);

pub const ZigShimEnvPlan = struct {
    entries: []core.EnvEntry,
    shim_dir: []u8,
    real_zig: []u8,
    owned_values: [][]u8,

    pub fn deinit(self: *ZigShimEnvPlan, allocator: std.mem.Allocator) void {
        for (self.owned_values) |v| allocator.free(v);
        allocator.free(self.owned_values);
        allocator.free(self.entries);
        allocator.free(self.shim_dir);
        allocator.free(self.real_zig);
        self.* = undefined;
    }
};

fn realPathOwned(allocator: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    const z = try Dir.cwd().realPathFileAlloc(io, path, allocator);
    defer allocator.free(z);
    return try allocator.dupe(u8, z);
}

fn isExecutableFile(io: Io, path_z: [:0]const u8) bool {
    const st = Dir.cwd().statFile(io, path_z, .{ .follow_symlinks = true }) catch return false;
    if (st.kind == .directory) return false;
    return std.c.access(path_z.ptr, std.c.X_OK) == 0;
}

fn resolveCanonSelfExe(allocator: std.mem.Allocator, io: Io) ![]u8 {
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    return realPathOwned(allocator, io, self_exe);
}

/// Returns true iff `-j<jobs>` should be injected into `zig build <args_after_build...>`.
/// Skips injection when `-h`, `--help`, `-j`, or `-j*` appears before `--`.
pub fn shouldInjectBuildJobs(args_after_build: []const []const u8) bool {
    for (args_after_build) |tok| {
        if (std.mem.eql(u8, tok, "--")) break;
        if (std.mem.eql(u8, tok, "-h") or
            std.mem.eql(u8, tok, "--help") or
            std.mem.eql(u8, tok, "-j") or
            std.mem.startsWith(u8, tok, "-j"))
        {
            return false;
        }
    }
    return true;
}

/// Atomically ensures `<repo_store>/shims/zig/zig` exists as a symlink to the canonical
/// current `metafs` executable. Returns the allocated `shim_dir` path.
pub fn ensureZigShim(
    allocator: std.mem.Allocator,
    io: Io,
    repo_store: []const u8,
) ![]u8 {
    const canon_self_exe = try resolveCanonSelfExe(allocator, io);
    defer allocator.free(canon_self_exe);

    const shim_dir = try Dir.path.join(allocator, &.{ repo_store, "shims", "zig" });
    errdefer allocator.free(shim_dir);
    try Dir.cwd().createDirPath(io, shim_dir);

    const zig_link = try Dir.path.join(allocator, &.{ shim_dir, "zig" });
    defer allocator.free(zig_link);

    var link_buf: [Dir.max_path_bytes]u8 = undefined;
    if (Dir.cwd().readLink(io, zig_link, &link_buf)) |n| {
        if (std.mem.eql(u8, link_buf[0..n], canon_self_exe)) {
            return shim_dir;
        }
    } else |_| {}

    const pid = std.c.getpid();
    const seq = shim_tmp_counter.fetchAdd(1, .monotonic);
    const tmp_name = try std.fmt.allocPrint(allocator, ".zig.tmp.{d}.{d}", .{ pid, seq });
    defer allocator.free(tmp_name);
    const tmp_link = try Dir.path.join(allocator, &.{ shim_dir, tmp_name });
    defer allocator.free(tmp_link);

    try Dir.cwd().symLink(io, canon_self_exe, tmp_link, .{});
    errdefer Dir.cwd().deleteFile(io, tmp_link) catch {};
    try Dir.rename(Dir.cwd(), tmp_link, Dir.cwd(), zig_link, io);

    return shim_dir;
}

fn resolveRealZigFromPathEnv(
    allocator: std.mem.Allocator,
    io: Io,
    path_env: []const u8,
    shim_dir: []const u8,
    canon_self_exe: []const u8,
) ![]u8 {
    const canon_shim_dir: ?[]u8 = realPathOwned(allocator, io, shim_dir) catch null;
    defer if (canon_shim_dir) |p| allocator.free(p);

    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        if (!Dir.path.isAbsolute(dir)) continue;
        if (std.mem.eql(u8, dir, shim_dir)) continue;

        if (canon_shim_dir) |cs| {
            const canon_dir_opt = realPathOwned(allocator, io, dir) catch null;
            if (canon_dir_opt) |cd| {
                defer allocator.free(cd);
                if (std.mem.eql(u8, cd, cs)) continue;
            }
        }

        const cand = try Dir.path.join(allocator, &.{ dir, "zig" });
        errdefer allocator.free(cand);
        const cand_z = try allocator.dupeZ(u8, cand);
        defer allocator.free(cand_z);
        if (!isExecutableFile(io, cand_z)) {
            allocator.free(cand);
            continue;
        }

        const cand_canon = realPathOwned(allocator, io, cand) catch {
            allocator.free(cand);
            continue;
        };
        defer allocator.free(cand_canon);
        if (std.mem.eql(u8, cand_canon, canon_self_exe)) {
            allocator.free(cand);
            continue;
        }
        return cand;
    }
    return error.ZigNotFound;
}

/// Finds the real `zig` executable in `PATH`, skipping empty segments, relative segments,
/// `shim_dir` (exact or canonical), and any executable resolving to `canon_self_exe`.
pub fn resolveRealZigPath(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    shim_dir: []const u8,
    canon_self_exe: []const u8,
) ![]u8 {
    const path_env = environ_map.get("PATH") orelse return error.ZigNotFound;
    return resolveRealZigFromPathEnv(allocator, io, path_env, shim_dir, canon_self_exe);
}

/// Ensures the `zig` shim symlink exists, resolves real `zig`, and returns env entries
/// prepending `shim_dir` onto `base_path` (preserving any earlier `git_shim` prefix).
/// Returns `null` if `zig` is not found in `PATH` (non-fatal).
pub fn prepareEnv(
    allocator: std.mem.Allocator,
    io: Io,
    repo_store: []const u8,
    environ_map: *const std.process.Environ.Map,
    base_path: []const u8,
) !?ZigShimEnvPlan {
    const expected_shim_dir = try Dir.path.join(allocator, &.{ repo_store, "shims", "zig" });
    defer allocator.free(expected_shim_dir);

    const canon_self_exe = try resolveCanonSelfExe(allocator, io);
    defer allocator.free(canon_self_exe);

    // Check PATH BEFORE creating `shims/zig/zig` so non-Zig hosts stay clean.
    const real_zig = resolveRealZigPath(allocator, io, environ_map, expected_shim_dir, canon_self_exe) catch |err| switch (err) {
        error.ZigNotFound => return null,
        else => return err,
    };
    errdefer allocator.free(real_zig);

    const shim_dir = try ensureZigShim(allocator, io, repo_store);
    errdefer allocator.free(shim_dir);

    const cleaned_path = try git.runner.stripPathDir(allocator, base_path, shim_dir);
    defer allocator.free(cleaned_path);

    const new_path = if (cleaned_path.len > 0)
        try std.fmt.allocPrint(allocator, "{s}:{s}", .{ shim_dir, cleaned_path })
    else
        try allocator.dupe(u8, shim_dir);
    errdefer allocator.free(new_path);

    const owned_values = try allocator.alloc([]u8, 3);
    var filled: usize = 0;
    errdefer {
        for (owned_values[0..filled]) |v| allocator.free(v);
        allocator.free(owned_values);
    }
    owned_values[0] = new_path;
    filled = 1;
    owned_values[1] = try allocator.dupe(u8, shim_dir);
    filled = 2;
    owned_values[2] = try allocator.dupe(u8, real_zig);
    filled = 3;

    const entries = try allocator.alloc(core.EnvEntry, 3);
    entries[0] = .{ .key = "PATH", .value = owned_values[0] };
    entries[1] = .{ .key = "METAFS_ZIG_SHIM_DIR", .value = owned_values[1] };
    entries[2] = .{ .key = "METAFS_ZIG_SHIM_REAL", .value = owned_values[2] };

    return .{
        .entries = entries,
        .shim_dir = shim_dir,
        .real_zig = real_zig,
        .owned_values = owned_values,
    };
}

fn buildPassthroughEnv(
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
) !std.ArrayList([:0]u8) {
    var list: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (list.items) |item| allocator.free(item);
        list.deinit(allocator);
    }
    var it = environ_map.iterator();
    while (it.next()) |entry| {
        const kv = try std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }, 0);
        errdefer allocator.free(kv);
        try list.append(allocator, kv);
    }
    return list;
}

/// Multi-call shim entrypoint invoked via `zig` symlink or `metafs __zig-shim`.
/// Injects `-j<METAFS_BUILD_JOBS>` on `zig build` when no explicit `-j`/`-h`/`--help` is given,
/// preserving the full environment so nested `git_shim` and `ZIG_*` variables remain active.
pub fn runExec(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    argv0: [:0]const u8,
    user_args: []const [:0]const u8,
    stderr: *Io.Writer,
) u8 {
    const canon_self_exe = resolveCanonSelfExe(allocator, io) catch {
        stderr.writeAll("metafs zig-shim: failed to resolve current metafs executable path\n") catch {};
        return 127;
    };
    defer allocator.free(canon_self_exe);

    // Fall back to resolving real `zig` from PATH when callers run `env -i PATH=... zig`.
    var fallback_real_zig: ?[]u8 = null;
    defer if (fallback_real_zig) |p| allocator.free(p);
    const real_zig: []const u8 = blk: {
        if (environ_map.get("METAFS_ZIG_SHIM_REAL")) |env_real| {
            if (env_real.len > 0) break :blk env_real;
        }
        const skip_dir = environ_map.get("METAFS_ZIG_SHIM_DIR") orelse (Dir.path.dirname(argv0) orelse "");
        const resolved = resolveRealZigPath(allocator, io, environ_map, skip_dir, canon_self_exe) catch {
            stderr.writeAll("metafs zig-shim: real zig not found in PATH\n") catch {};
            return 127;
        };
        fallback_real_zig = resolved;
        break :blk resolved;
    };

    const canon_real_zig = realPathOwned(allocator, io, real_zig) catch {
        stderr.writeAll("metafs zig-shim: failed to resolve METAFS_ZIG_SHIM_REAL\n") catch {};
        return 127;
    };
    defer allocator.free(canon_real_zig);

    if (std.mem.eql(u8, canon_real_zig, canon_self_exe)) {
        stderr.writeAll("metafs zig-shim: METAFS_ZIG_SHIM_REAL resolves to metafs itself\n") catch {};
        return 127;
    }

    var jobs_to_inject: ?u32 = null;
    if (user_args.len >= 1 and std.mem.eql(u8, user_args[0], "build")) {
        if (environ_map.get("METAFS_BUILD_JOBS")) |jobs_raw| {
            const parsed = std.fmt.parseInt(u32, jobs_raw, 10) catch 0;
            if (parsed >= 1) {
                const rest = allocator.alloc([]const u8, user_args.len - 1) catch {
                    stderr.writeAll("metafs zig-shim: out of memory\n") catch {};
                    return 127;
                };
                defer allocator.free(rest);
                for (user_args[1..], 0..) |tok, i| rest[i] = tok;
                if (shouldInjectBuildJobs(rest)) {
                    jobs_to_inject = parsed;
                }
            }
        }
    }

    const real_zig_z = allocator.dupeZ(u8, real_zig) catch {
        stderr.writeAll("metafs zig-shim: out of memory\n") catch {};
        return 127;
    };
    defer allocator.free(real_zig_z);

    var injected_flag_opt: ?[:0]u8 = null;
    defer if (injected_flag_opt) |f| allocator.free(f);

    const extra_count: usize = if (jobs_to_inject != null) 1 else 0;
    const total_argv = 1 + user_args.len + extra_count;
    const argv_ptrs = allocator.allocSentinel(?[*:0]const u8, total_argv, null) catch {
        stderr.writeAll("metafs zig-shim: out of memory\n") catch {};
        return 127;
    };
    defer allocator.free(argv_ptrs);

    var out_i: usize = 0;
    argv_ptrs[out_i] = real_zig_z.ptr;
    out_i += 1;
    if (jobs_to_inject) |jobs| {
        const flag_z = std.fmt.allocPrintSentinel(allocator, "-j{d}", .{jobs}, 0) catch {
            stderr.writeAll("metafs zig-shim: out of memory\n") catch {};
            return 127;
        };
        injected_flag_opt = flag_z;
        argv_ptrs[out_i] = user_args[0].ptr;
        out_i += 1;
        argv_ptrs[out_i] = flag_z.ptr;
        out_i += 1;
        for (user_args[1..]) |tok| {
            argv_ptrs[out_i] = tok.ptr;
            out_i += 1;
        }
    } else {
        for (user_args) |tok| {
            argv_ptrs[out_i] = tok.ptr;
            out_i += 1;
        }
    }

    var envp_z = buildPassthroughEnv(allocator, environ_map) catch {
        stderr.writeAll("metafs zig-shim: out of memory\n") catch {};
        return 127;
    };
    defer {
        for (envp_z.items) |item| allocator.free(item);
        envp_z.deinit(allocator);
    }

    const envp_ptrs = allocator.allocSentinel(?[*:0]const u8, envp_z.items.len, null) catch {
        stderr.writeAll("metafs zig-shim: out of memory\n") catch {};
        return 127;
    };
    defer allocator.free(envp_ptrs);
    for (envp_z.items, 0..) |entry, i| envp_ptrs[i] = entry.ptr;

    std.debug.assert(argv_ptrs[0] != null);
    const rc = std.c.execve(real_zig_z.ptr, argv_ptrs.ptr, envp_ptrs.ptr);
    const err_name = @tagName(std.c.errno(rc));
    stderr.print("metafs zig-shim: failed to exec '{s}': {s}\n", .{ real_zig, err_name }) catch {};
    return 127;
}

test "shouldInjectBuildJobs handles explicit -j, help flags, and -- separator" {
    try std.testing.expect(shouldInjectBuildJobs(&.{}));
    try std.testing.expect(shouldInjectBuildJobs(&.{ "test", "-Doptimize=ReleaseSafe" }));
    try std.testing.expect(shouldInjectBuildJobs(&.{ "run", "--", "-j2" }));
    try std.testing.expect(shouldInjectBuildJobs(&.{ "run", "--", "--help" }));
    try std.testing.expect(!shouldInjectBuildJobs(&.{ "-j2", "test" }));
    try std.testing.expect(!shouldInjectBuildJobs(&.{ "-j", "4", "test" }));
    try std.testing.expect(!shouldInjectBuildJobs(&.{"-h"}));
    try std.testing.expect(!shouldInjectBuildJobs(&.{"--help"}));
}

test "ensureZigShim, resolveRealZigPath, and prepareEnv handle symlinks, missing zig, and PATH order" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base_abs = try Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(base_abs);

    const repo_store = try Dir.path.join(gpa, &.{ base_abs, "repo_store" });
    defer gpa.free(repo_store);
    const real_bin = try Dir.path.join(gpa, &.{ base_abs, "real_bin" });
    defer gpa.free(real_bin);
    const nonexec_bin = try Dir.path.join(gpa, &.{ base_abs, "nonexec_bin" });
    defer gpa.free(nonexec_bin);
    const self_dir = try Dir.path.join(gpa, &.{ base_abs, "self_dir" });
    defer gpa.free(self_dir);
    const shim_sym = try Dir.path.join(gpa, &.{ base_abs, "shim_sym" });
    defer gpa.free(shim_sym);
    try Dir.cwd().createDirPath(io, real_bin);
    try Dir.cwd().createDirPath(io, nonexec_bin);
    try Dir.cwd().createDirPath(io, self_dir);

    const shim_dir = try ensureZigShim(gpa, io, repo_store);
    defer gpa.free(shim_dir);
    const shim_dir2 = try ensureZigShim(gpa, io, repo_store);
    defer gpa.free(shim_dir2);
    try std.testing.expectEqualStrings(shim_dir, shim_dir2);

    const canon_self_exe = try resolveCanonSelfExe(gpa, io);
    defer gpa.free(canon_self_exe);

    const zig_link = try Dir.path.join(gpa, &.{ shim_dir, "zig" });
    defer gpa.free(zig_link);
    var link_buf: [Dir.max_path_bytes]u8 = undefined;
    const link_n = try Dir.cwd().readLink(io, zig_link, &link_buf);
    try std.testing.expectEqualStrings(canon_self_exe, link_buf[0..link_n]);

    // Symlink to shim_dir and symlink to canon_self_exe must both be skipped.
    try Dir.cwd().symLink(io, shim_dir, shim_sym, .{ .is_directory = true });
    const self_zig = try Dir.path.join(gpa, &.{ self_dir, "zig" });
    defer gpa.free(self_zig);
    try Dir.cwd().symLink(io, canon_self_exe, self_zig, .{});

    const nonexec_zig = try Dir.path.join(gpa, &.{ nonexec_bin, "zig" });
    defer gpa.free(nonexec_zig);
    {
        var f = try Dir.cwd().createFile(io, nonexec_zig, .{ .truncate = true, .permissions = .fromMode(0o644) });
        f.close(io);
    }

    const fake_zig = try Dir.path.join(gpa, &.{ real_bin, "zig" });
    defer gpa.free(fake_zig);
    {
        var f = try Dir.cwd().createFile(io, fake_zig, .{ .truncate = true, .permissions = .fromMode(0o755) });
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/bin/sh\necho fake\n");
    }

    // Missing zig returns null (non-fatal) and must not leave shims/zig/zig behind on disk.
    const empty_store = try Dir.path.join(gpa, &.{ base_abs, "empty_store" });
    defer gpa.free(empty_store);
    const empty_shim_link = try Dir.path.join(gpa, &.{ empty_store, "shims", "zig", "zig" });
    defer gpa.free(empty_shim_link);
    var empty_env = std.process.Environ.Map.init(gpa);
    defer empty_env.deinit();
    const empty_path = try std.fmt.allocPrint(gpa, ":{s}:{s}:{s}", .{ "rel/dir", nonexec_bin, self_dir });
    defer gpa.free(empty_path);
    try empty_env.put("PATH", empty_path);
    try std.testing.expectError(error.ZigNotFound, resolveRealZigPath(gpa, io, &empty_env, shim_dir, canon_self_exe));
    try std.testing.expect((try prepareEnv(gpa, io, empty_store, &empty_env, "/git-shim:/usr/bin")) == null);
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, empty_shim_link, .{ .follow_symlinks = false }));

    // Valid PATH skips empty/relative/shim_dir/shim_sym/nonexec/self and selects real_bin/zig.
    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    const path_val = try std.fmt.allocPrint(gpa, ":rel:{s}:{s}:{s}:{s}:{s}", .{ shim_dir, shim_sym, nonexec_bin, self_dir, real_bin });
    defer gpa.free(path_val);
    try env_map.put("PATH", path_val);

    const found = try resolveRealZigPath(gpa, io, &env_map, shim_dir, canon_self_exe);
    defer gpa.free(found);
    try std.testing.expectEqualStrings(fake_zig, found);

    const base_with_git_shim = try std.fmt.allocPrint(gpa, "/git-shim:{s}:{s}", .{ shim_dir, real_bin });
    defer gpa.free(base_with_git_shim);
    var plan = (try prepareEnv(gpa, io, repo_store, &env_map, base_with_git_shim)).?;
    defer plan.deinit(gpa);

    const expected_path = try std.fmt.allocPrint(gpa, "{s}:/git-shim:{s}", .{ shim_dir, real_bin });
    defer gpa.free(expected_path);
    try std.testing.expectEqual(@as(usize, 3), plan.entries.len);
    try std.testing.expectEqualStrings("PATH", plan.entries[0].key);
    try std.testing.expectEqualStrings(expected_path, plan.entries[0].value);
    try std.testing.expectEqualStrings("METAFS_ZIG_SHIM_DIR", plan.entries[1].key);
    try std.testing.expectEqualStrings(shim_dir, plan.entries[1].value);
    try std.testing.expectEqualStrings("METAFS_ZIG_SHIM_REAL", plan.entries[2].key);
    try std.testing.expectEqualStrings(fake_zig, plan.entries[2].value);
}
