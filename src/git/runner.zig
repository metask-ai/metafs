//! External Git command runner and plumbing helpers (DESIGN.md §5.1).
//! Pure Zig 0.16.0 with zero libc dependency so `git` cross-compiles cleanly to Linux musl.

const builtin = @import("builtin");
const std = @import("std");
const core = @import("core");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;

pub const zero_sha: [40]u8 = [_]u8{'0'} ** 40;

pub const max_stdout_bytes: usize = 64 * 1024 * 1024;
pub const max_stderr_bytes: usize = 4 * 1024 * 1024;

pub const GitEnv = struct {
    git_dir: []const u8,
    work_tree: []const u8,
    index_file: []const u8,
    check_stat_minimal: bool = true,
    /// Optional parent environment to clone before injecting `GIT_*` overrides.
    /// When null, a clean minimal environment map is built.
    base_environ: ?*const std.process.Environ.Map = null,
    /// Optional repo-relative ephemeral patterns excluded from `runGitAddAll` via negative pathspecs.
    /// Never applied by `rollback.zig` so rollback still sees and classifies ephemeral entries.
    ephemeral_excludes: []const []const u8 = &.{},
};

pub const GitError = error{
    GitFailed,
    GitSpawnFailed,
    NotAGitRepo,
    InvalidSha,
    InvalidRef,
    InvalidNodeId,
    CannotOverwriteHostHead,
    CannotOverwriteCheckedOutBranch,
    SymbolicRefForbidden,
    InvalidExportNamespace,
    ForkOntoBaseForbidden,
    SymlinkEscape,
    UnexpectedDirectory,
    RefNotFastForward,
    CasMismatch,
    ObjectPruned,
    IndexParseError,
    AmbiguousSha,
    SnapshotNotFound,
    CacheTrailerMismatch,
    DuplicateSeqConflict,
    MissingBase,
};

pub const RunResult = struct {
    stdout: []u8,
    stderr: []u8,
    exit_code: u8,

    pub fn deinit(self: *RunResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
        self.* = undefined;
    }
};

var temp_index_counter: std.atomic.Value(u64) = .init(0);

const stripped_git_env_keys: []const []const u8 = &.{
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_COMMON_DIR",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_PREFIX",
    "GIT_CONFIG",
    "GIT_CONFIG_COUNT",
    "GIT_CONFIG_PARAMETERS",
    "GIT_LITERAL_PATHSPECS",
    "GIT_GLOB_PATHSPECS",
    "GIT_NOGLOB_PATHSPECS",
    "GIT_ICASE_PATHSPECS",
    "GIT_OPTIONAL_LOCKS",
};

const stripped_metafs_git_shim_keys: []const []const u8 = &.{
    "METAFS_GIT_SHIM_MODE",
    "METAFS_GIT_SHIM_DIR",
    "METAFS_GIT_SHIM_GIT_DIR",
    "METAFS_GIT_SHIM_WORK_TREE",
    "METAFS_GIT_SHIM_INDEX_FILE",
    "METAFS_GIT_SHIM_REAL_GIT",
    "METAFS_GIT_SHIM_NODE_ID",
    "METAFS_GIT_SHIM_WS_NAME",
};

fn trimTrailingSlashesExceptRoot(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') : (end -= 1) {}
    return p[0..end];
}

/// Removes colon-separated segments equal to `dir_to_strip` (ignoring trailing slashes) from `path_val`.
pub fn stripPathDir(
    allocator: std.mem.Allocator,
    path_val: []const u8,
    dir_to_strip: []const u8,
) ![]u8 {
    if (dir_to_strip.len == 0) return allocator.dupe(u8, path_val);
    const norm_strip = trimTrailingSlashesExceptRoot(dir_to_strip);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var first = true;
    var it = std.mem.splitScalar(u8, path_val, ':');
    while (it.next()) |seg| {
        if (seg.len > 0 and std.mem.eql(u8, trimTrailingSlashesExceptRoot(seg), norm_strip)) continue;
        if (!first) try out.append(allocator, ':');
        first = false;
        try out.appendSlice(allocator, seg);
    }
    return out.toOwnedSlice(allocator);
}

fn isExecutableGitFile(io: Io, abs_path: []const u8) bool {
    const st = Dir.cwd().statFile(io, abs_path, .{ .follow_symlinks = true }) catch return false;
    if (st.kind == .directory) return false;
    return (st.permissions.toMode() & 0o111) != 0;
}

fn isSelfOrShimGit(
    allocator: std.mem.Allocator,
    io: Io,
    cand: []const u8,
    self_raw: ?[]const u8,
    self_canon: ?[]const u8,
    shim_git_canon: ?[]const u8,
) bool {
    if (self_raw) |sr| {
        if (std.mem.eql(u8, cand, sr)) return true;
    }
    if (self_canon != null or shim_git_canon != null) {
        if (Dir.cwd().realPathFileAlloc(io, cand, allocator)) |cc| {
            defer allocator.free(cc);
            if (self_canon) |sc| {
                if (std.mem.eql(u8, cc, sc)) return true;
            }
            if (shim_git_canon) |sgc| {
                if (std.mem.eql(u8, cc, sgc)) return true;
            }
        } else |_| {}
    }
    return false;
}

fn findGitInPath(
    allocator: std.mem.Allocator,
    io: Io,
    path_val: []const u8,
    self_raw: ?[]const u8,
    self_canon: ?[]const u8,
    shim_git_canon: ?[]const u8,
) !?[]u8 {
    var it = std.mem.splitScalar(u8, path_val, ':');
    while (it.next()) |dir| {
        if (dir.len == 0 or !Dir.path.isAbsolute(dir)) continue;
        const cand = try Dir.path.join(allocator, &.{ dir, "git" });
        if (isExecutableGitFile(io, cand) and !isSelfOrShimGit(allocator, io, cand, self_raw, self_canon, shim_git_canon)) {
            return cand;
        }
        allocator.free(cand);
    }
    return null;
}

/// Resolves an explicit real `git` path, unconditionally skipping `metafs` itself
/// (and any `METAFS_GIT_SHIM_DIR/git`) even when `METAFS_GIT_SHIM_*` env vars are
/// unset or `base_environ` is null. Required because Zig 0.16.0's POSIX
/// `processSpawnPosix` searches the calling process's `PATH`, not `environ_map["PATH"]`.
pub fn resolveUnshimmedGitExe(
    allocator: std.mem.Allocator,
    io: Io,
    base_environ: ?*const std.process.Environ.Map,
    env_map: *const std.process.Environ.Map,
) !?[]u8 {
    const self_raw: ?[:0]u8 = std.process.executablePathAlloc(io, allocator) catch null;
    defer if (self_raw) |p| allocator.free(p);
    const self_canon: ?[:0]u8 = if (self_raw) |sr|
        Dir.cwd().realPathFileAlloc(io, sr, allocator) catch null
    else
        null;
    defer if (self_canon) |p| allocator.free(p);

    const shim_git_canon: ?[:0]u8 = blk: {
        const base = base_environ orelse break :blk null;
        const sd = base.get("METAFS_GIT_SHIM_DIR") orelse break :blk null;
        if (sd.len == 0) break :blk null;
        const sg = Dir.path.join(allocator, &.{ sd, "git" }) catch break :blk null;
        defer allocator.free(sg);
        break :blk Dir.cwd().realPathFileAlloc(io, sg, allocator) catch null;
    };
    defer if (shim_git_canon) |p| allocator.free(p);

    const self_raw_slice: ?[]const u8 = if (self_raw) |p| p else null;
    const self_canon_slice: ?[]const u8 = if (self_canon) |p| p else null;
    const shim_canon_slice: ?[]const u8 = if (shim_git_canon) |p| p else null;

    if (env_map.get("PATH")) |path_val| {
        if (try findGitInPath(allocator, io, path_val, self_raw_slice, self_canon_slice, shim_canon_slice)) |found| {
            return found;
        }
    }
    if (try findGitInPath(allocator, io, "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", self_raw_slice, self_canon_slice, shim_canon_slice)) |found| {
        return found;
    }
    if (base_environ) |base| {
        if (base.get("METAFS_GIT_SHIM_REAL_GIT")) |rg| {
            if (rg.len > 0 and Dir.path.isAbsolute(rg) and isExecutableGitFile(io, rg) and
                !isSelfOrShimGit(allocator, io, rg, self_raw_slice, self_canon_slice, shim_canon_slice))
            {
                return try allocator.dupe(u8, rg);
            }
        }
    }
    return null;
}

pub fn buildEnvironMap(
    allocator: std.mem.Allocator,
    base_environ: ?*const std.process.Environ.Map,
    git_dir: ?[]const u8,
    work_tree: ?[]const u8,
    index_file: ?[]const u8,
    optional_locks_zero: bool,
) !std.process.Environ.Map {
    var map = if (base_environ) |base|
        try base.clone(allocator)
    else
        std.process.Environ.Map.init(allocator);
    errdefer map.deinit();

    // When `metafs` is invoked from inside a shimmed shell, strip the shim dir
    // from PATH and drop all METAFS_GIT_SHIM_* variables so internal git calls
    // always invoke the real `git` binary.
    if (map.get("METAFS_GIT_SHIM_DIR")) |shim_dir| {
        if (shim_dir.len > 0) {
            if (map.get("PATH")) |path_val| {
                const stripped = try stripPathDir(allocator, path_val, shim_dir);
                defer allocator.free(stripped);
                try map.put("PATH", stripped);
            }
        }
    }
    for (stripped_metafs_git_shim_keys) |key| {
        _ = map.swapRemove(key);
    }

    for (stripped_git_env_keys) |key| {
        _ = map.swapRemove(key);
    }

    if (git_dir) |gd| try map.put("GIT_DIR", gd);
    if (work_tree) |wt| try map.put("GIT_WORK_TREE", wt);
    if (index_file) |idx| try map.put("GIT_INDEX_FILE", idx);
    if (optional_locks_zero) try map.put("GIT_OPTIONAL_LOCKS", "0");

    // Ensure deterministic English diagnostics for stderr classification (e.g. CAS mismatches).
    try map.put("LC_ALL", "C");

    return map;
}

fn isEnvUnsetOrEmpty(map: std.process.Environ.Map, key: []const u8) bool {
    const val = map.get(key) orelse return true;
    return val.len == 0;
}

fn isCommitTreeCommand(args: []const []const u8) bool {
    return args.len > 0 and std.mem.eql(u8, args[0], "commit-tree");
}

/// Ensures `commit-tree` has a valid author and committer identity without overriding
/// user-configured env vars or Git config (`user.*`, `author.*`, `committer.*`).
/// Called only for `commit-tree` commands so read-only Git operations incur zero extra spawns.
fn ensureCommitIdentityEnv(
    allocator: std.mem.Allocator,
    io: Io,
    git_exe: []const u8,
    env_map: *std.process.Environ.Map,
) !void {
    const need_author_name = isEnvUnsetOrEmpty(env_map.*, "GIT_AUTHOR_NAME");
    const need_author_email = isEnvUnsetOrEmpty(env_map.*, "GIT_AUTHOR_EMAIL");
    const need_committer_name = isEnvUnsetOrEmpty(env_map.*, "GIT_COMMITTER_NAME");
    const need_committer_email = isEnvUnsetOrEmpty(env_map.*, "GIT_COMMITTER_EMAIL");
    if (!need_author_name and !need_author_email and !need_committer_name and !need_committer_email) {
        return;
    }

    var has_user_name = false;
    var has_user_email = false;
    var has_author_name = false;
    var has_author_email = false;
    var has_committer_name = false;
    var has_committer_email = false;

    const cfg_argv = [_][]const u8{
        git_exe,
        "-c",
        "core.quotepath=false",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.splitIndex=false",
        "config",
        "-z",
        "--get-regexp",
        "^(user|author|committer)\\.(name|email)$",
    };
    var cfg_res = execGit(allocator, io, &cfg_argv, .inherit, env_map) catch return;
    defer cfg_res.deinit(allocator);
    if (cfg_res.exit_code == 0) {
        var it = std.mem.splitScalar(u8, cfg_res.stdout, 0);
        while (it.next()) |rec| {
            if (rec.len == 0) continue;
            const nl = std.mem.indexOfScalar(u8, rec, '\n') orelse continue;
            const key = rec[0..nl];
            const val = std.mem.trim(u8, rec[nl + 1 ..], " \t\r\n");
            const present = val.len > 0;
            if (std.ascii.eqlIgnoreCase(key, "user.name")) {
                has_user_name = present;
            } else if (std.ascii.eqlIgnoreCase(key, "user.email")) {
                has_user_email = present;
            } else if (std.ascii.eqlIgnoreCase(key, "author.name")) {
                has_author_name = present;
            } else if (std.ascii.eqlIgnoreCase(key, "author.email")) {
                has_author_email = present;
            } else if (std.ascii.eqlIgnoreCase(key, "committer.name")) {
                has_committer_name = present;
            } else if (std.ascii.eqlIgnoreCase(key, "committer.email")) {
                has_committer_email = present;
            }
        }
    } else if (cfg_res.exit_code != 1) {
        // Exit code 1 means no matching keys; higher codes indicate config error — let commit-tree report it.
        return;
    }

    const has_email_env = !isEnvUnsetOrEmpty(env_map.*, "EMAIL");
    if (need_author_name and !has_author_name and !has_user_name) {
        try env_map.put("GIT_AUTHOR_NAME", "MetaFS");
    }
    if (need_author_email and !has_author_email and !has_user_email and !has_email_env) {
        try env_map.put("GIT_AUTHOR_EMAIL", "metafs@localhost");
    }
    if (need_committer_name and !has_committer_name and !has_user_name) {
        try env_map.put("GIT_COMMITTER_NAME", "MetaFS");
    }
    if (need_committer_email and !has_committer_email and !has_user_email and !has_email_env) {
        try env_map.put("GIT_COMMITTER_EMAIL", "metafs@localhost");
    }
}

fn execGit(
    allocator: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: std.process.Child.Cwd,
    env_map: *const std.process.Environ.Map,
) !RunResult {
    const res = std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = cwd,
        .environ_map = env_map,
        .stdout_limit = .limited(max_stdout_bytes),
        .stderr_limit = .limited(max_stderr_bytes),
    }) catch {
        return error.GitSpawnFailed;
    };
    errdefer {
        allocator.free(res.stdout);
        allocator.free(res.stderr);
    }

    const exit_code: u8 = switch (res.term) {
        .exited => |code| code,
        else => 255,
    };
    return .{
        .stdout = res.stdout,
        .stderr = res.stderr,
        .exit_code = exit_code,
    };
}

fn execGitWithStdin(
    allocator: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: std.process.Child.Cwd,
    env_map: *const std.process.Environ.Map,
    stdin_data: []const u8,
) !RunResult {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = cwd,
        .environ_map = env_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch {
        return error.GitSpawnFailed;
    };
    defer child.kill(io);

    if (child.stdin) |stdin_file| {
        defer {
            stdin_file.close(io);
            child.stdin = null;
        }
        stdin_file.writeStreamingAll(io, stdin_data) catch |err| switch (err) {
            // Child may have exited early with an error diagnostic on stderr.
            error.BrokenPipe => {},
            else => return err,
        };
    }

    var multi_reader_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: Io.File.MultiReader = undefined;
    multi_reader.init(allocator, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);

    while (multi_reader.fill(64, .none)) |_| {
        if (stdout_reader.buffered().len > max_stdout_bytes) return error.GitFailed;
        if (stderr_reader.buffered().len > max_stderr_bytes) return error.GitFailed;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return error.GitFailed,
    }

    multi_reader.checkAnyError() catch return error.GitFailed;
    const term = child.wait(io) catch return error.GitSpawnFailed;

    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer allocator.free(stdout_slice);
    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer allocator.free(stderr_slice);

    const exit_code: u8 = switch (term) {
        .exited => |code| code,
        else => 255,
    };
    return .{
        .stdout = stdout_slice,
        .stderr = stderr_slice,
        .exit_code = exit_code,
    };
}

fn execGitMaybeRetryObjWrite(
    allocator: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: std.process.Child.Cwd,
    env_map: *const std.process.Environ.Map,
    retry_obj_write: bool,
) !RunResult {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        var res = try execGit(allocator, io, argv, cwd, env_map);
        if (!retry_obj_write or res.exit_code == 0 or !isTransientObjectWriteStderr(res.stderr) or attempt >= obj_write_retry_delays_ms.len) {
            return res;
        }
        res.deinit(allocator);
        io.sleep(Io.Duration.fromMilliseconds(@intCast(obj_write_retry_delays_ms[attempt])), .awake) catch {};
    }
}

fn execGitWithStdinMaybeRetryObjWrite(
    allocator: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: std.process.Child.Cwd,
    env_map: *const std.process.Environ.Map,
    stdin_data: []const u8,
    retry_obj_write: bool,
) !RunResult {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        var res = try execGitWithStdin(allocator, io, argv, cwd, env_map, stdin_data);
        if (!retry_obj_write or res.exit_code == 0 or !isTransientObjectWriteStderr(res.stderr) or attempt >= obj_write_retry_delays_ms.len) {
            return res;
        }
        res.deinit(allocator);
        io.sleep(Io.Duration.fromMilliseconds(@intCast(obj_write_retry_delays_ms[attempt])), .awake) catch {};
    }
}

fn hasAsciiAlpha(s: []const u8) bool {
    for (s) |c| {
        if (std.ascii.isAlphabetic(c)) return true;
    }
    return false;
}

fn countAsciiAlpha(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| {
        if (std.ascii.isAlphabetic(c)) n += 1;
    }
    return n;
}

fn makeCaseFlippedProbe(dst: []u8, src: []const u8, variant: u2) ?[]const u8 {
    if (src.len == 0 or src.len > dst.len) return null;
    var alpha_idx: usize = 0;
    var flipped = false;
    for (src, 0..) |c, i| {
        if (std.ascii.isAlphabetic(c)) {
            const do_flip = switch (variant) {
                0 => (alpha_idx & 1) == 0,
                1 => true,
                2 => (alpha_idx & 1) == 1,
                3 => alpha_idx == 0,
            };
            if (do_flip) {
                dst[i] = if (std.ascii.isUpper(c)) std.ascii.toLower(c) else std.ascii.toUpper(c);
                flipped = true;
            } else {
                dst[i] = c;
            }
            alpha_idx += 1;
        } else {
            dst[i] = c;
        }
    }
    if (!flipped or std.mem.eql(u8, dst[0..src.len], src)) return null;
    return dst[0..src.len];
}

fn probeDirIgnoreCase(io: Io, dir: Dir) ?bool {
    var cand_buf: [256]u8 = undefined;
    var cand_len: usize = 0;
    var have_cand = false;
    var saw_icase_sibling = false;
    var scanned: usize = 0;
    var probe_buf: [256]u8 = undefined;

    var iter = dir.iterate();
    while (scanned < 64) : (scanned += 1) {
        const entry = (iter.next(io) catch break) orelse break;
        if (entry.name.len == 0 or entry.name.len > probe_buf.len) continue;
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (!hasAsciiAlpha(entry.name)) continue;

        const kind: File.Kind = switch (entry.kind) {
            .unknown => blk: {
                const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
                break :blk st.kind;
            },
            else => entry.kind,
        };

        // POSIX directories cannot be hardlinked: equal inodes across distinct casings is 100% decisive.
        if (kind == .directory) {
            const st1 = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            const probe = makeCaseFlippedProbe(&probe_buf, entry.name, 0) orelse continue;
            const st2 = dir.statFile(io, probe, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => return false,
                else => continue,
            };
            return st1.inode == st2.inode;
        }

        if (!have_cand) {
            @memcpy(cand_buf[0..entry.name.len], entry.name);
            cand_len = entry.name.len;
            have_cand = true;
        } else if (std.ascii.eqlIgnoreCase(entry.name, cand_buf[0..cand_len]) and
            !std.mem.eql(u8, entry.name, cand_buf[0..cand_len]))
        {
            // Two distinct case-colliding entries stored simultaneously in one directory => case-sensitive FS.
            saw_icase_sibling = true;
        }
    }

    if (saw_icase_sibling) return false;
    if (!have_cand) return null;

    const cand = cand_buf[0..cand_len];
    const st1 = dir.statFile(io, cand, .{ .follow_symlinks = false }) catch return null;
    const probe0 = makeCaseFlippedProbe(&probe_buf, cand, 0) orelse return null;
    const st2 = dir.statFile(io, probe0, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return null,
    };
    if (st1.inode != st2.inode) return false;

    if (countAsciiAlpha(cand) >= 2) {
        var probe2_buf: [256]u8 = undefined;
        if (makeCaseFlippedProbe(&probe2_buf, cand, 2)) |probe2| {
            const st3 = dir.statFile(io, probe2, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => return false,
                else => return null,
            };
            return st1.inode == st3.inode;
        }
    }
    return true;
}

/// Probes whether `work_tree`'s underlying filesystem resolves ASCII case-insensitively
/// without creating or mutating any files (zero writes, zero heap allocations, zero libc).
pub fn probeWorkTreeIgnoreCase(io: Io, work_tree: []const u8) bool {
    if (work_tree.len > 0) {
        if (Dir.cwd().openDir(io, work_tree, .{ .iterate = true, .follow_symlinks = false })) |wt_val| {
            var wt_dir = wt_val;
            defer wt_dir.close(io);
            if (probeDirIgnoreCase(io, wt_dir)) |res| return res;
        } else |_| {}

        // Fallback for empty worktrees with no ASCII-named entries: probe ancestor directory leaves.
        var cur_path: []const u8 = trimTrailingSlashesExceptRoot(work_tree);
        var probe_buf: [256]u8 = undefined;
        var depth: usize = 0;
        while (depth < 64) : (depth += 1) {
            const base = Dir.path.basename(cur_path);
            const parent_raw = Dir.path.dirname(cur_path) orelse break;
            const parent_path = if (parent_raw.len == 0) "." else parent_raw;
            if (base.len > 0 and base.len <= probe_buf.len and hasAsciiAlpha(base)) {
                if (Dir.cwd().openDir(io, parent_path, .{ .follow_symlinks = false })) |pdir_val| {
                    var pdir = pdir_val;
                    defer pdir.close(io);
                    if (pdir.statFile(io, base, .{ .follow_symlinks = false })) |st1| {
                        if (makeCaseFlippedProbe(&probe_buf, base, 0)) |probe| {
                            if (pdir.statFile(io, probe, .{ .follow_symlinks = false })) |st2| {
                                return st1.inode == st2.inode;
                            } else |err| switch (err) {
                                error.FileNotFound => return false,
                                else => {},
                            }
                        }
                    } else |_| {}
                } else |_| {}
            }
            if (std.mem.eql(u8, parent_raw, cur_path)) break;
            cur_path = parent_raw;
        }
    }
    return comptime (builtin.os.tag == .macos or builtin.os.tag == .windows);
}

/// Runs `git` against an isolated external workspace (zero `.git` inside `env.work_tree`),
/// feeding `stdin_data` to standard input.
pub fn runExtGitWithStdin(
    allocator: std.mem.Allocator,
    io: Io,
    env: GitEnv,
    args: []const []const u8,
    stdin_data: []const u8,
    optional_locks_zero: bool,
) !RunResult {
    return runExtGitWithStdinOpts(allocator, io, env, args, stdin_data, optional_locks_zero, false);
}

fn runExtGitWithStdinOpts(
    allocator: std.mem.Allocator,
    io: Io,
    env: GitEnv,
    args: []const []const u8,
    stdin_data: []const u8,
    optional_locks_zero: bool,
    literal_pathspecs: bool,
) !RunResult {
    var env_map = try buildEnvironMap(
        allocator,
        env.base_environ,
        env.git_dir,
        env.work_tree,
        env.index_file,
        optional_locks_zero,
    );
    defer env_map.deinit();
    if (literal_pathspecs) {
        try env_map.put("GIT_LITERAL_PATHSPECS", "1");
    }

    const git_exe_opt = resolveUnshimmedGitExe(allocator, io, env.base_environ, &env_map) catch null;
    defer if (git_exe_opt) |p| allocator.free(p);
    const git_exe: []const u8 = git_exe_opt orelse "git";

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);

    const ignore_case = probeWorkTreeIgnoreCase(io, env.work_tree);
    try argv.appendSlice(allocator, &.{
        git_exe,
        "-c",
        if (env.check_stat_minimal) "core.checkStat=minimal" else "core.checkStat=default",
        "-c",
        "core.fileMode=true",
        "-c",
        if (ignore_case) "core.ignorecase=true" else "core.ignorecase=false",
        "-c",
        "core.quotepath=false",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.splitIndex=false",
        "-c",
        "core.untrackedCache=true",
    });
    if (comptime builtin.os.tag == .macos) {
        try argv.appendSlice(allocator, &.{ "-c", "core.precomposeUnicode=true" });
    }
    try argv.appendSlice(allocator, args);

    return execGitWithStdinMaybeRetryObjWrite(allocator, io, argv.items, .{ .path = env.work_tree }, &env_map, stdin_data, isRetryableObjWriteCmd(args));
}

/// Runs `git` against an isolated external workspace (zero `.git` inside `env.work_tree`).
/// Always passes the locked MetaFS config overrides so host `.git/config` is never mutated.
pub fn runExtGit(
    allocator: std.mem.Allocator,
    io: Io,
    env: GitEnv,
    args: []const []const u8,
    optional_locks_zero: bool,
) !RunResult {
    return runExtGitOpts(allocator, io, env, args, optional_locks_zero, false);
}

/// Runs `git` against an isolated external workspace with `GIT_LITERAL_PATHSPECS=1` so
/// exact dirty paths containing `[a]`, `*`, or `?` are matched verbatim.
pub fn runExtGitLiteral(
    allocator: std.mem.Allocator,
    io: Io,
    env: GitEnv,
    args: []const []const u8,
    optional_locks_zero: bool,
) !RunResult {
    return runExtGitOpts(allocator, io, env, args, optional_locks_zero, true);
}

fn runExtGitOpts(
    allocator: std.mem.Allocator,
    io: Io,
    env: GitEnv,
    args: []const []const u8,
    optional_locks_zero: bool,
    literal_pathspecs: bool,
) !RunResult {
    var env_map = try buildEnvironMap(
        allocator,
        env.base_environ,
        env.git_dir,
        env.work_tree,
        env.index_file,
        optional_locks_zero,
    );
    defer env_map.deinit();
    if (literal_pathspecs) {
        try env_map.put("GIT_LITERAL_PATHSPECS", "1");
    }

    const git_exe_opt = resolveUnshimmedGitExe(allocator, io, env.base_environ, &env_map) catch null;
    defer if (git_exe_opt) |p| allocator.free(p);
    const git_exe: []const u8 = git_exe_opt orelse "git";

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);

    const ignore_case = probeWorkTreeIgnoreCase(io, env.work_tree);
    try argv.appendSlice(allocator, &.{
        git_exe,
        "-c",
        if (env.check_stat_minimal) "core.checkStat=minimal" else "core.checkStat=default",
        "-c",
        "core.fileMode=true",
        "-c",
        if (ignore_case) "core.ignorecase=true" else "core.ignorecase=false",
        "-c",
        "core.quotepath=false",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.splitIndex=false",
        "-c",
        "core.untrackedCache=true",
    });
    if (comptime builtin.os.tag == .macos) {
        try argv.appendSlice(allocator, &.{ "-c", "core.precomposeUnicode=true" });
    }
    try argv.appendSlice(allocator, args);

    return execGitMaybeRetryObjWrite(allocator, io, argv.items, .{ .path = env.work_tree }, &env_map, isRetryableObjWriteCmd(args));
}

pub const IgnoreCandidate = struct {
    rel_path: []const u8,
    is_dir: bool,
};

pub const CheckIgnoreBatchResult = struct {
    /// Slices borrow from input `candidates` (`rel_path`); `deinit` frees the slice buffer only.
    non_ignored: [][]const u8,
    all_ignored: bool,

    pub fn deinit(self: *CheckIgnoreBatchResult, allocator: std.mem.Allocator) void {
        if (self.non_ignored.len > 0) allocator.free(self.non_ignored);
        self.* = undefined;
    }
};

/// Checks a batch of untracked candidates with a single `git check-ignore --stdin -z`.
/// Existing directories are sent WITHOUT a trailing `/` (Git `lstat`s them so rules like
/// `build/` still match, whereas sending `logs/` falsely matches `logs/*` even with `!logs/keep.txt`).
pub fn checkIgnoreBatch(
    allocator: std.mem.Allocator,
    io: Io,
    env: GitEnv,
    candidates: []const IgnoreCandidate,
) !CheckIgnoreBatchResult {
    if (candidates.len == 0) {
        return .{ .non_ignored = &.{}, .all_ignored = true };
    }

    var stdin_buf: std.ArrayList(u8) = .empty;
    defer stdin_buf.deinit(allocator);

    for (candidates) |cand| {
        const norm = normalizeRelPath(cand.rel_path);
        try stdin_buf.appendSlice(allocator, norm);
        try stdin_buf.append(allocator, 0);
    }

    var ci_res = try runExtGitWithStdin(
        allocator,
        io,
        env,
        &.{ "check-ignore", "--stdin", "-z" },
        stdin_buf.items,
        true,
    );
    defer ci_res.deinit(allocator);

    // Exit 0 = some/all ignored, 1 = none ignored, anything else = error.
    if (ci_res.exit_code != 0 and ci_res.exit_code != 1) return error.GitFailed;

    var ignored_set: std.StringHashMapUnmanaged(void) = .empty;
    defer ignored_set.deinit(allocator);

    if (ci_res.exit_code == 0) {
        var it = std.mem.splitScalar(u8, ci_res.stdout, 0);
        while (it.next()) |rec| {
            const norm = normalizeRelPath(rec);
            if (norm.len == 0) continue;
            try ignored_set.put(allocator, norm, {});
        }
    }

    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    for (candidates) |cand| {
        const norm = normalizeRelPath(cand.rel_path);
        if (!ignored_set.contains(norm)) {
            try out.append(allocator, cand.rel_path);
        }
    }

    const non_ignored = try out.toOwnedSlice(allocator);
    return .{
        .non_ignored = non_ignored,
        .all_ignored = non_ignored.len == 0,
    };
}

pub fn normalizeExcludePattern(raw: []const u8) []const u8 {
    var p = raw;
    while (true) {
        if (std.mem.startsWith(u8, p, "./")) {
            p = p[2..];
        } else if (std.mem.startsWith(u8, p, "/")) {
            p = p[1..];
        } else {
            break;
        }
    }
    while (p.len > 0 and p[p.len - 1] == '/') {
        p = p[0 .. p.len - 1];
    }
    return p;
}

/// Iterative glob matcher supporting `*` (any sequence of bytes) and `?` (single byte).
pub fn matchGlob(pattern: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < text.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star_pi = pi;
            star_ti = ti;
            pi += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }

    while (pi < pattern.len and pattern[pi] == '*') {
        pi += 1;
    }
    return pi == pattern.len;
}

fn hasBasicGlobChars(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "*?") != null;
}

fn hasAnyGitGlobChars(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "*?[\\") != null;
}

fn equalsOrInsidePrefix(path: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return false;
    return std.mem.eql(u8, path, prefix) or
        (path.len > prefix.len and path[prefix.len] == '/' and std.mem.startsWith(u8, path, prefix));
}

const max_inline_segs = 64;

fn splitSegments(path: []const u8, buf: *[max_inline_segs][]const u8) ?[]const []const u8 {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (count >= max_inline_segs) return null;
        buf[count] = seg;
        count += 1;
    }
    return buf[0..count];
}

fn matchesSegments(pat_segs: []const []const u8, path_segs: []const []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;

    while (t < path_segs.len) {
        if (p < pat_segs.len and std.mem.eql(u8, pat_segs[p], "**")) {
            star_p = p;
            star_t = t;
            p += 1;
        } else if (p < pat_segs.len and matchGlob(pat_segs[p], path_segs[t])) {
            p += 1;
            t += 1;
        } else if (star_p) |sp| {
            p = sp + 1;
            star_t += 1;
            t = star_t;
        } else {
            return false;
        }
    }
    while (p < pat_segs.len and std.mem.eql(u8, pat_segs[p], "**")) {
        p += 1;
    }
    return p == pat_segs.len;
}

/// Root-anchored exclude matcher consistent with `cow/policy.zig` and `runGitAddAll`:
/// patterns without leading `**/` match from repo root; patterns with leading `**/` match
/// at any depth. Conservatively returns `false` for Git glob syntax beyond `*`/`?`.
pub fn matchesExcludePattern(raw_path: []const u8, raw_pattern: []const u8) bool {
    const path = normalizeExcludePattern(raw_path);
    const pat = normalizeExcludePattern(raw_pattern);
    if (pat.len == 0 or path.len == 0) return false;
    if (std.mem.indexOfAny(u8, pat, "[\\") != null) return false;

    const has_slash = std.mem.indexOfScalar(u8, pat, '/') != null;
    const is_glob = hasBasicGlobChars(pat);

    if (!has_slash) {
        if (!is_glob) return equalsOrInsidePrefix(path, pat);
        if (std.mem.eql(u8, pat, "**")) return true;
        if (std.mem.indexOf(u8, pat, "**") != null) return false;
        const first_seg = if (std.mem.indexOfScalar(u8, path, '/')) |idx| path[0..idx] else path;
        return matchGlob(pat, first_seg);
    }

    if (!is_glob) return equalsOrInsidePrefix(path, pat);

    var pat_buf: [max_inline_segs][]const u8 = undefined;
    var path_buf: [max_inline_segs][]const u8 = undefined;
    const pat_segs = splitSegments(pat, &pat_buf) orelse return false;
    const path_segs = splitSegments(path, &path_buf) orelse return false;
    for (pat_segs) |seg| {
        if (std.mem.indexOf(u8, seg, "**") != null and !std.mem.eql(u8, seg, "**")) {
            return false;
        }
    }

    var end: usize = 1;
    while (end <= path_segs.len) : (end += 1) {
        if (matchesSegments(pat_segs, path_segs[0..end])) return true;
    }
    return false;
}

pub fn matchesAnyExcludePattern(raw_path: []const u8, patterns: []const []const u8) bool {
    for (patterns) |pat| {
        if (matchesExcludePattern(raw_path, pat)) return true;
    }
    return false;
}

fn allCandidatesIgnored(
    allocator: std.mem.Allocator,
    io: Io,
    env: GitEnv,
    patterns: []const []const u8,
    has_root_glob: bool,
) !bool {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        seen.deinit(allocator);
    }

    var stdin_buf: std.ArrayList(u8) = .empty;
    defer stdin_buf.deinit(allocator);

    for (patterns) |pat| {
        if (hasAnyGitGlobChars(pat)) continue;
        const abs = try Dir.path.join(allocator, &.{ env.work_tree, pat });
        defer allocator.free(abs);
        if (!pathExistsNoFollow(io, abs)) continue;
        if (!seen.contains(pat)) {
            const key = try allocator.dupe(u8, pat);
            errdefer allocator.free(key);
            try seen.put(allocator, key, {});
            try stdin_buf.appendSlice(allocator, pat);
            try stdin_buf.append(allocator, 0);
        }
    }

    if (has_root_glob) {
        var root_dir = Dir.cwd().openDir(io, env.work_tree, .{ .iterate = true, .follow_symlinks = false }) catch {
            return false;
        };
        defer root_dir.close(io);

        var it = root_dir.iterate();
        while (try it.next(io)) |entry| {
            if (std.mem.eql(u8, entry.name, ".git") or std.mem.eql(u8, entry.name, ".metafs")) continue;
            var matched = false;
            for (patterns) |pat| {
                const has_slash = std.mem.indexOfScalar(u8, pat, '/') != null;
                if (!has_slash and hasBasicGlobChars(pat) and matchGlob(pat, entry.name)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) continue;
            if (!seen.contains(entry.name)) {
                const key = try allocator.dupe(u8, entry.name);
                errdefer allocator.free(key);
                try seen.put(allocator, key, {});
                try stdin_buf.appendSlice(allocator, entry.name);
                try stdin_buf.append(allocator, 0);
            }
        }
    }

    // Zero existing candidates on disk => plain `git add -A` is exact.
    if (seen.count() == 0) return true;

    var ci_res = try runExtGitWithStdin(
        allocator,
        io,
        env,
        &.{ "check-ignore", "--stdin", "-z" },
        stdin_buf.items,
        true,
    );
    defer ci_res.deinit(allocator);

    // Exit 1 means none ignored; any non-0 (incl. 128) falls back safely to two-step staging.
    if (ci_res.exit_code != 0) return false;

    var out_it = std.mem.splitScalar(u8, ci_res.stdout, 0);
    while (out_it.next()) |rec| {
        if (rec.len == 0) continue;
        if (seen.fetchRemove(rec)) |kv| {
            allocator.free(kv.key);
        }
    }
    return seen.count() == 0;
}

const Stage0IndexEntry = struct {
    mode: u32,
    sha_hex: [40]u8,
    path: []const u8,
};

const AsciiIgnoreCaseContext = struct {
    pub fn hash(_: @This(), s: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        var buf: [64]u8 = undefined;
        var i: usize = 0;
        while (i < s.len) {
            const n = @min(buf.len, s.len - i);
            for (s[i .. i + n], 0..) |c, j| {
                buf[j] = std.ascii.toLower(c);
            }
            h.update(buf[0..n]);
            i += n;
        }
        return h.final();
    }

    pub fn eql(_: @This(), a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

fn sliceHasNonAscii(s: []const u8) bool {
    for (s) |b| {
        if (b >= 0x80) return true;
    }
    return false;
}

fn formatIndexModeStr(mode: u32) []const u8 {
    return switch (mode) {
        0o100755 => "100755",
        0o120000 => "120000",
        0o160000 => "160000",
        else => "100644",
    };
}

fn parseIndexStage0V2V3(
    arena: std.mem.Allocator,
    bytes: []const u8,
) !?[]Stage0IndexEntry {
    if (bytes.len < 32) return null;
    if (!std.mem.eql(u8, bytes[0..4], "DIRC")) return null;
    const version = std.mem.readInt(u32, bytes[4..8], .big);
    if (version != 2 and version != 3) return null;

    const entry_count_u32 = std.mem.readInt(u32, bytes[8..12], .big);
    const entry_count: usize = entry_count_u32;
    const body_end = bytes.len - 20;
    if (entry_count == 0) return &.{};
    if (entry_count > (body_end - 12) / 62) return null;

    const out = try arena.alloc(Stage0IndexEntry, entry_count);
    var offset: usize = 12;
    for (0..entry_count) |i| {
        if (offset + 62 > body_end) return null;
        const entry_start = offset;
        const mode = std.mem.readInt(u32, bytes[entry_start + 24 ..][0..4], .big);
        const sha1: [20]u8 = bytes[entry_start + 40 ..][0..20].*;
        const flags = std.mem.readInt(u16, bytes[entry_start + 60 ..][0..2], .big);
        if (((flags >> 12) & 0x3) != 0) return null; // unmerged stage != 0

        var cursor = entry_start + 62;
        if ((flags & 0x4000) != 0) {
            if (version < 3 or cursor + 2 > body_end) return null;
            cursor += 2;
        }
        const name_len = flags & 0x0FFF;
        const name_end = if (name_len < 0x0FFF) blk: {
            const cand = cursor + name_len;
            if (cand >= body_end or bytes[cand] != 0) return null;
            break :blk cand;
        } else blk: {
            const nul_rel = std.mem.indexOfScalar(u8, bytes[cursor..body_end], 0) orelse return null;
            break :blk cursor + nul_rel;
        };
        const path = bytes[cursor..name_end];
        if (path.len == 0) return null;
        offset = entry_start + (((name_end - entry_start) + 8) & ~@as(usize, 7));
        if (offset > body_end) return null;

        out[i] = .{
            .mode = mode,
            .sha_hex = std.fmt.bytesToHex(sha1, .lower),
            .path = path,
        };
    }
    return out;
}

fn readIndexStage0Entries(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    env: GitEnv,
) !?[]Stage0IndexEntry {
    const max_idx_bytes: usize = 256 * 1024 * 1024;
    if (Dir.cwd().readFileAlloc(io, env.index_file, arena, .limited(max_idx_bytes))) |bytes| {
        if (try parseIndexStage0V2V3(arena, bytes)) |entries| {
            return entries;
        }
    } else |err| switch (err) {
        error.FileNotFound => return &.{},
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }

    // Fallback for DIRC v4 or non-standard index extensions.
    var ls_res = try runExtGit(allocator, io, env, &.{ "ls-files", "-s", "-z" }, true);
    defer ls_res.deinit(allocator);
    if (ls_res.exit_code != 0) return null;

    var list: std.ArrayList(Stage0IndexEntry) = .empty;
    var it = std.mem.splitScalar(u8, ls_res.stdout, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, rec, '\t') orelse continue;
        const meta = rec[0..tab];
        const path = rec[tab + 1 ..];
        if (path.len == 0) continue;
        const sp1 = std.mem.indexOfScalar(u8, meta, ' ') orelse continue;
        const sp2 = std.mem.indexOfScalarPos(u8, meta, sp1 + 1, ' ') orelse continue;
        const mode_str = meta[0..sp1];
        const sha_str = meta[sp1 + 1 .. sp2];
        const stage_str = meta[sp2 + 1 ..];
        if (!std.mem.eql(u8, stage_str, "0")) return null;
        const sha_hex = parseShaHex(sha_str) orelse continue;
        const mode = std.fmt.parseInt(u32, mode_str, 8) catch 0o100644;
        try list.append(arena, .{
            .mode = mode,
            .sha_hex = sha_hex,
            .path = try arena.dupe(u8, path),
        });
    }
    return try list.toOwnedSlice(arena);
}

fn hasAsciiCaseCollisionInEntries(
    arena: std.mem.Allocator,
    entries: []const Stage0IndexEntry,
) !bool {
    const ICaseSet = std.HashMapUnmanaged([]const u8, void, AsciiIgnoreCaseContext, std.hash_map.default_max_load_percentage);
    var seen_dirs: ICaseSet = .empty;
    var seen_files: ICaseSet = .empty;
    var prev_path: []const u8 = "";

    for (entries) |entry| {
        const p = entry.path;
        var pos: usize = 0;
        while (std.mem.indexOfScalarPos(u8, p, pos, '/')) |sep| {
            const dir_p = p[0..sep];
            if (!(prev_path.len > sep and std.mem.startsWith(u8, prev_path, p[0 .. sep + 1]))) {
                const gop = try seen_dirs.getOrPut(arena, dir_p);
                if (gop.found_existing and !std.mem.eql(u8, gop.key_ptr.*, dir_p)) return true;
            }
            pos = sep + 1;
        }
        const gop = try seen_files.getOrPut(arena, p);
        if (gop.found_existing and !std.mem.eql(u8, gop.key_ptr.*, p)) return true;
        prev_path = p;
    }
    return false;
}

const SplitAtDepth = struct {
    parent_prefix: []const u8,
    comp: []const u8,
    rest: ?[]const u8,
};

fn splitPathAtDepth(path: []const u8, depth: usize) ?SplitAtDepth {
    var d: usize = 0;
    var start: usize = 0;
    while (d < depth) : (d += 1) {
        const sep = std.mem.indexOfScalarPos(u8, path, start, '/') orelse return null;
        start = sep + 1;
    }
    if (start >= path.len) return null;
    const parent_prefix = if (depth == 0) "" else path[0 .. start - 1];
    if (std.mem.indexOfScalarPos(u8, path, start, '/')) |next_sep| {
        return .{
            .parent_prefix = parent_prefix,
            .comp = path[start..next_sep],
            .rest = path[next_sep + 1 ..],
        };
    }
    return .{
        .parent_prefix = parent_prefix,
        .comp = path[start..],
        .rest = null,
    };
}

fn openSubDirAtRootNoFollow(io: Io, root_dir: Dir, rel_dir: []const u8) ?Dir {
    var cur = root_dir;
    var cur_owned = false;
    errdefer if (cur_owned) cur.close(io);

    var it = std.mem.splitScalar(u8, rel_dir, '/');
    while (it.next()) |comp| {
        if (comp.len == 0) continue;
        const next = cur.openDir(io, comp, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch {
            if (cur_owned) cur.close(io);
            return null;
        };
        if (cur_owned) cur.close(io);
        cur = next;
        cur_owned = true;
    }
    return if (cur_owned) cur else null;
}

fn childrenMayAlias(arena: std.mem.Allocator, comps: []const []const u8) !bool {
    if (comps.len < 2) return false;
    for (comps) |c| {
        if (sliceHasNonAscii(c)) return true;
    }
    const ICaseSet = std.HashMapUnmanaged([]const u8, void, AsciiIgnoreCaseContext, std.hash_map.default_max_load_percentage);
    var seen: ICaseSet = .empty;
    for (comps) |c| {
        const gop = try seen.getOrPut(arena, c);
        if (gop.found_existing and !std.mem.eql(u8, gop.key_ptr.*, c)) return true;
    }
    return false;
}

fn validateWorkTreeRelStrict(raw_path: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, raw_path, 0) != null) return null;
    var trimmed = normalizeRelPath(raw_path);
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    if (trimmed.len == 0 or trimmed[0] == '/') return null;
    var it = std.mem.splitScalar(u8, trimmed, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) {
            return null;
        }
    }
    return trimmed;
}

fn dirContainsExactEntryName(io: Io, dir: Dir, want: []const u8) bool {
    var iter = dir.iterate();
    while (iter.next(io) catch return false) |entry| {
        if (std.mem.eql(u8, entry.name, want)) return true;
    }
    return false;
}

/// Returns `true` iff every path component of `rel_path` literally appears as exact raw bytes
/// in `readdir` (`O_NOFOLLOW` from `root_dir`). Distinguishes genuine on-disk files/hardlinks
/// from NFC strings synthesized by Git's `precompose_utf8_readdir` over NFD on-disk paths.
pub fn pathExistsExactInReaddir(io: Io, root_dir: Dir, rel_path: []const u8) bool {
    const trimmed = validateWorkTreeRelStrict(rel_path) orelse return false;
    var comp_count: usize = 0;
    var count_it = std.mem.splitScalar(u8, trimmed, '/');
    while (count_it.next()) |_| comp_count += 1;

    var cur = root_dir;
    var cur_owned = false;
    defer if (cur_owned) cur.close(io);

    var it = std.mem.splitScalar(u8, trimmed, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        if (!dirContainsExactEntryName(io, cur, comp)) return false;
        if (idx + 1 < comp_count) {
            const next = cur.openDir(io, comp, .{
                .iterate = true,
                .follow_symlinks = false,
            }) catch return false;
            if (cur_owned) cur.close(io);
            cur = next;
            cur_owned = true;
        }
    }
    return true;
}

fn statWorkTreeRelNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) ?File.Stat {
    const trimmed = validateWorkTreeRelStrict(rel_path) orelse return null;
    var comp_count: usize = 0;
    var count_it = std.mem.splitScalar(u8, trimmed, '/');
    while (count_it.next()) |_| comp_count += 1;

    var cur = root_dir;
    var cur_owned = false;
    defer if (cur_owned) cur.close(io);

    var it = std.mem.splitScalar(u8, trimmed, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        if (idx + 1 < comp_count) {
            const next = cur.openDir(io, comp, .{
                .iterate = true,
                .follow_symlinks = false,
            }) catch return null;
            if (cur_owned) cur.close(io);
            cur = next;
            cur_owned = true;
        } else {
            return cur.statFile(io, comp, .{ .follow_symlinks = false }) catch null;
        }
    }
    return null;
}

/// Removes phantom `core.precomposeUnicode=true` untracked aliases from `untracked_set` when an
/// index tracks NFD paths (e.g. authored on Linux) whose `O_NOFOLLOW` inodes match on disk while
/// the precomposed NFC spelling is absent from raw `readdir`.
/// Zero syscalls and zero allocations when `untracked_set` has no non-ASCII entries.
pub fn filterPhantomUntrackedSet(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    current_tracked: *const std.StringHashMapUnmanaged(bool),
    untracked_set: *std.StringHashMapUnmanaged(void),
) !void {
    if (current_tracked.count() == 0 or untracked_set.count() == 0) return;

    var any_non_ascii_untracked = false;
    var u_scan = untracked_set.keyIterator();
    while (u_scan.next()) |k| {
        if (sliceHasNonAscii(k.*)) {
            any_non_ascii_untracked = true;
            break;
        }
    }
    if (!any_non_ascii_untracked) return;

    const InodeType = @TypeOf(@as(File.Stat, undefined).inode);
    var tracked_inodes: std.AutoHashMapUnmanaged(InodeType, void) = .empty;
    defer tracked_inodes.deinit(allocator);
    var tracked_loaded = false;

    var to_remove: std.ArrayList([]const u8) = .empty;
    defer to_remove.deinit(allocator);

    var u_it = untracked_set.keyIterator();
    while (u_it.next()) |k_ptr| {
        const u = k_ptr.*;
        if (!sliceHasNonAscii(u)) continue;
        if (pathExistsExactInReaddir(io, root_dir, u)) continue;

        const st_u = statWorkTreeRelNoFollow(io, root_dir, u) orelse continue;
        if (!tracked_loaded) {
            var ct_it = current_tracked.iterator();
            while (ct_it.next()) |kv| {
                if (kv.value_ptr.*) continue;
                if (statWorkTreeRelNoFollow(io, root_dir, kv.key_ptr.*)) |st_t| {
                    try tracked_inodes.put(allocator, st_t.inode, {});
                }
            }
            tracked_loaded = true;
        }
        if (tracked_inodes.contains(st_u.inode)) {
            try to_remove.append(allocator, u);
        }
    }

    for (to_remove.items) |u| {
        if (untracked_set.fetchRemove(u)) |kv| {
            allocator.free(kv.key);
        }
    }
}

/// Returns `true` iff `raw_ls_others` (`\0`-separated `git ls-files --others` output) contains at
/// least one genuine non-ephemeral untracked entry, filtering out phantom `precomposeUnicode` NFC
/// aliases of tracked NFD index entries.
/// Zero syscalls and zero allocations when all non-ephemeral entries are ASCII (or none exist).
pub fn hasNonEphemeralUntracked(
    allocator: std.mem.Allocator,
    io: Io,
    env: GitEnv,
    raw_ls_others: []const u8,
) !bool {
    var saw_non_ascii_cand = false;
    var saw_dir_collapsed = false;
    {
        var it = std.mem.splitScalar(u8, raw_ls_others, 0);
        while (it.next()) |rec| {
            if (rec.len == 0) continue;
            if (matchesAnyExcludePattern(rec, env.ephemeral_excludes)) continue;
            if (!sliceHasNonAscii(rec)) return true;
            saw_non_ascii_cand = true;
            if (rec[rec.len - 1] == '/') saw_dir_collapsed = true;
        }
    }
    if (!saw_non_ascii_cand) return false;

    var root_dir = Dir.cwd().openDir(io, env.work_tree, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch return true;
    defer root_dir.close(io);

    // If any non-ephemeral candidate literally exists under those exact bytes in raw `readdir`,
    // it was not synthesized from an NFD tracked entry and is genuinely untracked.
    {
        var it = std.mem.splitScalar(u8, raw_ls_others, 0);
        while (it.next()) |rec| {
            if (rec.len == 0) continue;
            if (matchesAnyExcludePattern(rec, env.ephemeral_excludes)) continue;
            const norm = normalizeRelPath(rec);
            if (norm.len == 0) continue;
            if (pathExistsExactInReaddir(io, root_dir, norm)) return true;
        }
    }

    // Expand `--directory`-collapsed NFD directory records (which could contain both tracked and
    // genuinely untracked leaves) into leaf paths.
    var expanded_res: ?RunResult = null;
    defer if (expanded_res) |*r| r.deinit(allocator);
    const leaf_raw: []const u8 = if (saw_dir_collapsed) blk: {
        const res = try runExtGit(
            allocator,
            io,
            env,
            &.{ "ls-files", "--others", "--exclude-standard", "-z" },
            true,
        );
        expanded_res = res;
        if (res.exit_code != 0) return true;
        break :blk res.stdout;
    } else raw_ls_others;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entries = (try readIndexStage0Entries(allocator, arena, io, env)) orelse return true;
    const InodeType = @TypeOf(@as(File.Stat, undefined).inode);
    var tracked_inodes: std.AutoHashMapUnmanaged(InodeType, void) = .empty;
    for (entries) |e| {
        if ((e.mode & 0o170000) == 0o160000 or (e.mode & 0o170000) == 0o040000) continue;
        if (statWorkTreeRelNoFollow(io, root_dir, e.path)) |st_t| {
            try tracked_inodes.put(arena, st_t.inode, {});
        }
    }

    var leaf_it = std.mem.splitScalar(u8, leaf_raw, 0);
    while (leaf_it.next()) |rec| {
        if (rec.len == 0) continue;
        if (matchesAnyExcludePattern(rec, env.ephemeral_excludes)) continue;
        const norm = normalizeRelPath(rec);
        if (norm.len == 0) continue;
        if (!sliceHasNonAscii(norm)) return true;
        if (pathExistsExactInReaddir(io, root_dir, norm)) return true;
        const st_u = statWorkTreeRelNoFollow(io, root_dir, norm) orelse return true;
        if (!tracked_inodes.contains(st_u.inode)) return true;
    }
    return false;
}

/// Deduplicates phantom single-inode filesystem aliases in `env.index_file` (e.g. Linux-authored
/// NFD paths + APFS `precomposeUnicode` NFC paths, or pre-existing dual-case paths resolving to
/// one directory/file inode on a case-insensitive filesystem) while preserving real POSIX hardlinks
/// (where both exact filenames literally appear in `readdir`).
/// Zero syscalls and zero subprocesses when the index has no non-ASCII or case-colliding siblings.
pub fn deduplicateIndexAliases(
    allocator: std.mem.Allocator,
    io: Io,
    env: GitEnv,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entries = (try readIndexStage0Entries(allocator, arena, io, env)) orelse return;
    if (entries.len <= 1) return;

    var has_non_ascii = false;
    for (entries) |e| {
        if (sliceHasNonAscii(e.path)) {
            has_non_ascii = true;
            break;
        }
    }
    if (!has_non_ascii and !(try hasAsciiCaseCollisionInEntries(arena, entries))) {
        return;
    }

    var root_dir = Dir.cwd().openDir(io, env.work_tree, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch return;
    defer root_dir.close(io);

    const cur_paths = try arena.alloc([]const u8, entries.len);
    const alive = try arena.alloc(bool, entries.len);
    for (entries, 0..) |e, i| {
        cur_paths[i] = e.path;
        alive[i] = true;
    }

    const InodeType = @TypeOf(@as(File.Stat, undefined).inode);
    const InodeKey = struct {
        inode: InodeType,
        is_dir: bool,
    };

    var any_rewritten = false;
    var depth: usize = 0;
    while (depth < 128) : (depth += 1) {
        var dir_children: std.StringArrayHashMapUnmanaged(std.StringArrayHashMapUnmanaged(void)) = .empty;
        var reached_depth = false;

        for (cur_paths, 0..) |cp, i| {
            if (!alive[i]) continue;
            const sp = splitPathAtDepth(cp, depth) orelse continue;
            reached_depth = true;
            const gop = try dir_children.getOrPut(arena, sp.parent_prefix);
            if (!gop.found_existing) {
                gop.value_ptr.* = .empty;
            }
            try gop.value_ptr.put(arena, sp.comp, {});
        }
        if (!reached_depth) break;

        var remap_by_parent: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged([]const u8)) = .empty;

        for (dir_children.keys(), dir_children.values()) |parent_prefix, *child_set| {
            const comps = child_set.keys();
            if (!(try childrenMayAlias(arena, comps))) continue;

            var sub_owned: ?Dir = null;
            if (parent_prefix.len > 0) {
                sub_owned = openSubDirAtRootNoFollow(io, root_dir, parent_prefix) orelse continue;
            }
            defer if (sub_owned) |*d| d.close(io);
            const dir_handle = if (sub_owned) |d| d else root_dir;

            var disk_names: std.StringHashMapUnmanaged(void) = .empty;
            var iter = dir_handle.iterate();
            while (iter.next(io) catch null) |dent| {
                if (std.mem.eql(u8, dent.name, ".") or std.mem.eql(u8, dent.name, "..")) continue;
                if (!disk_names.contains(dent.name)) {
                    try disk_names.put(arena, try arena.dupe(u8, dent.name), {});
                }
            }

            var all_exact = true;
            for (comps) |c| {
                if (!disk_names.contains(c)) {
                    all_exact = false;
                    break;
                }
            }
            if (all_exact) continue;

            var by_inode: std.AutoArrayHashMapUnmanaged(InodeKey, std.ArrayList([]const u8)) = .empty;
            for (comps) |c| {
                const st = dir_handle.statFile(io, c, .{ .follow_symlinks = false }) catch continue;
                const ikey: InodeKey = .{ .inode = st.inode, .is_dir = (st.kind == .directory) };
                const gop = try by_inode.getOrPut(arena, ikey);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .empty;
                }
                try gop.value_ptr.append(arena, c);
            }

            var local_remap: std.StringHashMapUnmanaged([]const u8) = .empty;
            for (by_inode.values()) |*group| {
                if (group.items.len < 2) continue;
                var on_disk_winner: ?[]const u8 = null;
                var on_disk_count: usize = 0;
                for (group.items) |c| {
                    if (disk_names.contains(c)) {
                        on_disk_count += 1;
                        if (on_disk_winner == null) on_disk_winner = c;
                    }
                }
                // All distinct names physically present in `readdir` => real POSIX hardlinks.
                if (on_disk_count == group.items.len) continue;

                if (on_disk_winner) |winner| {
                    for (group.items) |c| {
                        if (!disk_names.contains(c)) {
                            try local_remap.put(arena, c, winner);
                        }
                    }
                } else {
                    const Less = struct {
                        fn lt(_: void, a: []const u8, b: []const u8) bool {
                            return std.mem.order(u8, a, b) == .lt;
                        }
                    };
                    std.mem.sortUnstable([]const u8, group.items, {}, Less.lt);
                    const winner = group.items[0];
                    for (group.items[1..]) |c| {
                        try local_remap.put(arena, c, winner);
                    }
                }
            }

            if (local_remap.count() > 0) {
                try remap_by_parent.put(arena, parent_prefix, local_remap);
            }
        }

        if (remap_by_parent.count() == 0) continue;

        for (cur_paths, 0..) |cp, i| {
            if (!alive[i]) continue;
            const sp = splitPathAtDepth(cp, depth) orelse continue;
            const local_remap = remap_by_parent.get(sp.parent_prefix) orelse continue;
            const winner = local_remap.get(sp.comp) orelse continue;

            const new_path = if (sp.parent_prefix.len == 0) blk: {
                break :blk if (sp.rest) |r|
                    try std.fmt.allocPrint(arena, "{s}/{s}", .{ winner, r })
                else
                    winner;
            } else blk: {
                break :blk if (sp.rest) |r|
                    try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ sp.parent_prefix, winner, r })
                else
                    try std.fmt.allocPrint(arena, "{s}/{s}", .{ sp.parent_prefix, winner });
            };
            cur_paths[i] = new_path;
            any_rewritten = true;
        }

        // Deduplicate entries that collapsed onto the same rewritten path, preferring the
        // entry whose original index path already matched (warm stat cache).
        var seen_paths: std.StringHashMapUnmanaged(usize) = .empty;
        for (cur_paths, 0..) |cp, i| {
            if (!alive[i]) continue;
            const gop = try seen_paths.getOrPut(arena, cp);
            if (!gop.found_existing) {
                gop.value_ptr.* = i;
            } else {
                const prev_i = gop.value_ptr.*;
                const cur_is_orig = std.mem.eql(u8, cp, entries[i].path);
                const prev_is_orig = std.mem.eql(u8, cp, entries[prev_i].path);
                if (cur_is_orig and !prev_is_orig) {
                    alive[prev_i] = false;
                    gop.value_ptr.* = i;
                } else {
                    alive[i] = false;
                }
            }
        }
    }

    if (!any_rewritten) return;

    var rm_buf: std.ArrayList(u8) = .empty;
    var info_buf: std.ArrayList(u8) = .empty;
    var refresh_buf: std.ArrayList(u8) = .empty;

    for (entries, 0..) |e, i| {
        const changed = !alive[i] or !std.mem.eql(u8, cur_paths[i], e.path);
        if (changed) {
            try rm_buf.appendSlice(arena, e.path);
            try rm_buf.append(arena, 0);
        }
        if (alive[i] and !std.mem.eql(u8, cur_paths[i], e.path)) {
            const mode_str = formatIndexModeStr(e.mode);
            const obj_type = if ((e.mode & 0o170000) == 0o160000) "commit" else "blob";
            try info_buf.print(arena, "{s} {s} {s}\t{s}", .{ mode_str, obj_type, &e.sha_hex, cur_paths[i] });
            try info_buf.append(arena, 0);
            try refresh_buf.appendSlice(arena, cur_paths[i]);
            try refresh_buf.append(arena, 0);
        }
    }

    if (rm_buf.items.len > 0) {
        var rm_res = try runExtGitWithStdin(
            allocator,
            io,
            env,
            &.{ "update-index", "-z", "--force-remove", "--stdin" },
            rm_buf.items,
            false,
        );
        defer rm_res.deinit(allocator);
        if (rm_res.exit_code != 0) return error.GitFailed;
    }

    if (info_buf.items.len > 0) {
        var ui_res = try runExtGitWithStdin(
            allocator,
            io,
            env,
            &.{ "update-index", "-z", "--index-info" },
            info_buf.items,
            false,
        );
        defer ui_res.deinit(allocator);
        if (ui_res.exit_code != 0) return error.GitFailed;

        if (refresh_buf.items.len > 0) {
            var rf_res = runExtGitWithStdin(
                allocator,
                io,
                env,
                &.{ "update-index", "-z", "--stdin" },
                refresh_buf.items,
                false,
            ) catch null;
            if (rf_res) |*r| r.deinit(allocator);
        }
    }
}

/// Stages all workspace changes via `git add -A`, applying negative Git pathspecs for
/// any non-empty normalized pattern in `env.ephemeral_excludes`, and deduplicating any
/// single-inode case/Unicode aliases left in `env.index_file`.
/// Fast path: when all existing matching disk candidates are already `.gitignore`d (or none exist),
/// executes a single `git add -A`.
pub fn runGitAddAll(
    allocator: std.mem.Allocator,
    io: Io,
    env: GitEnv,
) !RunResult {
    var res = try runGitAddAllInner(allocator, io, env);
    errdefer res.deinit(allocator);
    if (res.exit_code == 0) {
        try deduplicateIndexAliases(allocator, io, env);
    }
    return res;
}

fn runGitAddAllInner(
    allocator: std.mem.Allocator,
    io: Io,
    env: GitEnv,
) !RunResult {
    if (env.ephemeral_excludes.len == 0) {
        return runExtGit(allocator, io, env, &.{ "add", "-A" }, false);
    }

    var patterns: std.ArrayList([]const u8) = .empty;
    defer patterns.deinit(allocator);

    var can_fast_path = true;
    var has_root_glob = false;

    for (env.ephemeral_excludes) |raw_pat| {
        const pat = normalizeExcludePattern(raw_pat);
        if (pat.len == 0) continue;
        try patterns.append(allocator, pat);

        const has_slash = std.mem.indexOfScalar(u8, pat, '/') != null;
        const has_glob = hasAnyGitGlobChars(pat);
        const has_double_star = std.mem.indexOf(u8, pat, "**") != null;
        if (std.mem.startsWith(u8, pat, "**/") or has_double_star or (has_slash and has_glob) or
            std.mem.indexOfAny(u8, pat, "[\\") != null)
        {
            can_fast_path = false;
        } else if (has_glob) {
            has_root_glob = true;
        }
    }

    if (patterns.items.len == 0) {
        return runExtGit(allocator, io, env, &.{ "add", "-A" }, false);
    }

    if (can_fast_path and try allCandidatesIgnored(allocator, io, env, patterns.items, has_root_glob)) {
        return runExtGit(allocator, io, env, &.{ "add", "-A" }, false);
    }

    var owned_specs: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_specs.items) |s| allocator.free(s);
        owned_specs.deinit(allocator);
    }

    for (patterns.items) |pat| {
        const spec_self: []u8 = if (std.mem.startsWith(u8, pat, "**/"))
            try std.fmt.allocPrint(allocator, ":(exclude,glob){s}", .{pat})
        else
            try std.fmt.allocPrint(allocator, ":(exclude,glob,top){s}", .{pat});
        errdefer allocator.free(spec_self);
        try owned_specs.append(allocator, spec_self);

        const spec_tree: []u8 = if (std.mem.startsWith(u8, pat, "**/"))
            try std.fmt.allocPrint(allocator, ":(exclude,glob){s}/**", .{pat})
        else
            try std.fmt.allocPrint(allocator, ":(exclude,glob,top){s}/**", .{pat});
        errdefer allocator.free(spec_tree);
        try owned_specs.append(allocator, spec_tree);
    }

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    try args.ensureTotalCapacity(allocator, 6 + owned_specs.items.len);
    args.appendSliceAssumeCapacity(&.{ "ls-files", "--others", "--exclude-standard", "-z", "--", "." });
    for (owned_specs.items) |spec| {
        args.appendAssumeCapacity(spec);
    }

    // Two-step staging avoids Git's `add -A` bug where `:(exclude)` pathspecs matching a
    // `.gitignore`d directory trigger `advice.addIgnoredFile` and exit 1.
    var add_u_res = try runExtGit(allocator, io, env, &.{ "add", "-u" }, false);
    if (add_u_res.exit_code != 0) return add_u_res;

    var ls_res = try runExtGit(allocator, io, env, args.items, false);
    defer ls_res.deinit(allocator);
    if (ls_res.exit_code != 0) {
        add_u_res.deinit(allocator);
        const out = try allocator.dupe(u8, ls_res.stdout);
        errdefer allocator.free(out);
        const err_out = try allocator.dupe(u8, ls_res.stderr);
        return .{ .stdout = out, .stderr = err_out, .exit_code = ls_res.exit_code };
    }

    if (ls_res.stdout.len == 0) {
        return add_u_res;
    }

    add_u_res.deinit(allocator);
    // GIT_LITERAL_PATHSPECS=1 MUST only apply to step 3 so ls-files glob pathspecs stay active
    // while literal filenames containing `[...]` / `*` / `?` stage verbatim.
    return runExtGitWithStdinOpts(
        allocator,
        io,
        env,
        &.{ "add", "--pathspec-from-file=-", "--pathspec-file-nul" },
        ls_res.stdout,
        false,
        true,
    );
}

/// Runs `git` against the host repository without overriding `GIT_INDEX_FILE`.
/// Read-only callers must pass `optional_locks_zero = true` so host `.git/index` is untouched.
pub fn runHostGit(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    git_dir: []const u8,
    args: []const []const u8,
    optional_locks_zero: bool,
) !RunResult {
    return runHostGitWithEnv(allocator, io, host_root, git_dir, args, optional_locks_zero, null);
}

/// Runs `git` against the host repository with an optional parent environment map.
pub fn runHostGitWithEnv(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    git_dir: []const u8,
    args: []const []const u8,
    optional_locks_zero: bool,
    base_environ: ?*const std.process.Environ.Map,
) !RunResult {
    var env_map = try buildEnvironMap(
        allocator,
        base_environ,
        git_dir,
        host_root,
        null,
        optional_locks_zero,
    );
    defer env_map.deinit();

    const git_exe_opt = resolveUnshimmedGitExe(allocator, io, base_environ, &env_map) catch null;
    defer if (git_exe_opt) |p| allocator.free(p);
    const git_exe: []const u8 = git_exe_opt orelse "git";

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);

    try argv.appendSlice(allocator, &.{
        git_exe,
        "-c",
        "core.quotepath=false",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.splitIndex=false",
    });
    try argv.appendSlice(allocator, args);

    return execGit(allocator, io, argv.items, .{ .path = host_root }, &env_map);
}

/// Runs `git` against `git_dir` without binding a working tree (refs, commit-tree, merge-base).
pub fn runBareGit(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    args: []const []const u8,
    optional_locks_zero: bool,
    base_environ: ?*const std.process.Environ.Map,
) !RunResult {
    var env_map = try buildEnvironMap(
        allocator,
        base_environ,
        git_dir,
        null,
        null,
        optional_locks_zero,
    );
    defer env_map.deinit();

    const git_exe_opt = resolveUnshimmedGitExe(allocator, io, base_environ, &env_map) catch null;
    defer if (git_exe_opt) |p| allocator.free(p);
    const git_exe: []const u8 = git_exe_opt orelse "git";
    if (isCommitTreeCommand(args)) {
        try ensureCommitIdentityEnv(allocator, io, git_exe, &env_map);
    }

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);

    try argv.appendSlice(allocator, &.{
        git_exe,
        "-c",
        "core.quotepath=false",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.splitIndex=false",
    });
    try argv.appendSlice(allocator, args);

    return execGitMaybeRetryObjWrite(allocator, io, argv.items, .inherit, &env_map, isRetryableObjWriteCmd(args));
}

/// Runs `git` against `git_dir` without binding a working tree, feeding `stdin_data` to stdin.
pub fn runBareGitWithStdin(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    args: []const []const u8,
    stdin_data: []const u8,
    optional_locks_zero: bool,
    base_environ: ?*const std.process.Environ.Map,
) !RunResult {
    var env_map = try buildEnvironMap(
        allocator,
        base_environ,
        git_dir,
        null,
        null,
        optional_locks_zero,
    );
    defer env_map.deinit();

    const git_exe_opt = resolveUnshimmedGitExe(allocator, io, base_environ, &env_map) catch null;
    defer if (git_exe_opt) |p| allocator.free(p);
    const git_exe: []const u8 = git_exe_opt orelse "git";
    if (isCommitTreeCommand(args)) {
        try ensureCommitIdentityEnv(allocator, io, git_exe, &env_map);
    }

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);

    try argv.appendSlice(allocator, &.{
        git_exe,
        "-c",
        "core.quotepath=false",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.splitIndex=false",
    });
    try argv.appendSlice(allocator, args);

    return execGitWithStdinMaybeRetryObjWrite(allocator, io, argv.items, .inherit, &env_map, stdin_data, isRetryableObjWriteCmd(args));
}

/// Runs `git` in `cwd` with repo-override `GIT_*` vars cleared (used by `discoverRepo`).
pub fn runGitInCwd(
    allocator: std.mem.Allocator,
    io: Io,
    cwd_path: []const u8,
    args: []const []const u8,
    optional_locks_zero: bool,
) !RunResult {
    return runGitInCwdWithEnv(allocator, io, cwd_path, args, optional_locks_zero, null);
}

/// Runs `git` in `cwd` while stripping any active `METAFS_GIT_SHIM_*` wrapper from `base_environ`.
pub fn runGitInCwdWithEnv(
    allocator: std.mem.Allocator,
    io: Io,
    cwd_path: []const u8,
    args: []const []const u8,
    optional_locks_zero: bool,
    base_environ: ?*const std.process.Environ.Map,
) !RunResult {
    var env_map = try buildEnvironMap(
        allocator,
        base_environ,
        null,
        null,
        null,
        optional_locks_zero,
    );
    defer env_map.deinit();

    const git_exe_opt = resolveUnshimmedGitExe(allocator, io, base_environ, &env_map) catch null;
    defer if (git_exe_opt) |p| allocator.free(p);
    const git_exe: []const u8 = git_exe_opt orelse "git";

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);

    try argv.appendSlice(allocator, &.{
        git_exe,
        "-c",
        "core.quotepath=false",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.splitIndex=false",
    });
    try argv.appendSlice(allocator, args);

    return execGit(allocator, io, argv.items, .{ .path = cwd_path }, &env_map);
}

pub fn formatHiddenCheckpointRef(
    allocator: std.mem.Allocator,
    node_id: []const u8,
    seq: u64,
) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "refs/metafs/nodes/{s}/ckpt-{d}", .{ node_id, seq });
}

pub fn formatHiddenBaseRef(
    allocator: std.mem.Allocator,
    node_id: []const u8,
) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "refs/metafs/nodes/{s}/base", .{node_id});
}

pub fn formatHiddenHeadRef(
    allocator: std.mem.Allocator,
    node_id: []const u8,
) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "refs/metafs/nodes/{s}/head", .{node_id});
}

pub fn formatBranchRef(
    allocator: std.mem.Allocator,
    node_id: []const u8,
    seq: u64,
) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "refs/metafs/nodes/{s}/branch/{d}", .{ node_id, seq });
}

/// Alias retained for internal callers; v2 renamed `pin-<seq>` to `branch/<seq>`.
pub const formatHiddenPinRef = formatBranchRef;

pub const RefUpdateFailure = enum {
    cas_mismatch,
    object_pruned,
    transient_lock,
    fatal,
};

/// Detects transient Git object-missing diagnostics caused by a concurrent external
/// `git gc --prune=now` deleting unreferenced loose blobs/trees/commits mid-checkpoint.
pub fn isObjectPrunedStderr(stderr: []const u8) bool {
    return std.mem.indexOf(u8, stderr, "nonexistent object") != null or
        std.mem.indexOf(u8, stderr, "is not a valid object") != null or
        std.mem.indexOf(u8, stderr, "not a valid object name") != null or
        std.mem.indexOf(u8, stderr, "bad object") != null or
        std.mem.indexOf(u8, stderr, "does not exist") != null or
        std.mem.indexOf(u8, stderr, "unable to read") != null or
        std.mem.indexOf(u8, stderr, "invalid object ") != null or
        std.mem.indexOf(u8, stderr, "error building trees") != null or
        std.mem.indexOf(u8, stderr, "missing blob") != null or
        std.mem.indexOf(u8, stderr, "missing tree") != null;
}

/// Detects transient Git object-write failures caused by background `git gc` (`prune-packed`)
/// removing an empty `.git/objects/<xx>/` fanout directory mid-write (POSIX `ENOENT`, or
/// APFS/XNU `EINVAL` / `Invalid argument`).
pub fn isTransientObjectWriteStderr(stderr: []const u8) bool {
    if (std.mem.indexOf(u8, stderr, "No such file or directory") == null and
        std.mem.indexOf(u8, stderr, "Invalid argument") == null)
    {
        return false;
    }
    return std.mem.indexOf(u8, stderr, "unable to create temporary file") != null or
        std.mem.indexOf(u8, stderr, "Unable to create temporary file") != null or
        std.mem.indexOf(u8, stderr, "unable to write sha1 filename") != null or
        std.mem.indexOf(u8, stderr, "unable to write object") != null or
        std.mem.indexOf(u8, stderr, "unable to move ") != null;
}

fn isRetryableObjWriteCmd(args: []const []const u8) bool {
    var i: usize = 0;
    while (i < args.len) {
        if (std.mem.eql(u8, args[i], "-c")) {
            i += 2;
        } else {
            break;
        }
    }
    if (i >= args.len) return false;
    const cmd = args[i];
    return std.mem.eql(u8, cmd, "commit-tree") or
        std.mem.eql(u8, cmd, "write-tree") or
        std.mem.eql(u8, cmd, "hash-object") or
        std.mem.eql(u8, cmd, "add") or
        std.mem.eql(u8, cmd, "update-index");
}

pub fn classifyRefUpdateFailure(stderr: []const u8) RefUpdateFailure {
    // Transient lock / packed-refs contention (checked BEFORE CAS so messages containing
    // "expected" alongside a `.lock` path are still retried rather than misclassified).
    const has_cannot_lock_ref = std.mem.indexOf(u8, stderr, "cannot lock ref") != null;
    if ((std.mem.indexOf(u8, stderr, "Unable to create") != null or has_cannot_lock_ref) and
        std.mem.indexOf(u8, stderr, ".lock") != null)
    {
        return .transient_lock;
    }
    if (std.mem.indexOf(u8, stderr, "packed-refs") != null and
        (std.mem.indexOf(u8, stderr, "lock") != null or
            std.mem.indexOf(u8, stderr, "Unable to create") != null or
            std.mem.indexOf(u8, stderr, "No such file or directory") != null or
            std.mem.indexOf(u8, stderr, "File exists") != null or
            std.mem.indexOf(u8, stderr, "Invalid argument") != null))
    {
        return .transient_lock;
    }
    // Note: bare `unable to resolve reference '<ref>'` (without ENOENT/EINVAL) is emitted by Git
    // for genuinely absent refs on CAS update/delete and must fall through to `.cas_mismatch`.
    if (has_cannot_lock_ref and
        (std.mem.indexOf(u8, stderr, "No such file or directory") != null or
            std.mem.indexOf(u8, stderr, "File exists") != null or
            std.mem.indexOf(u8, stderr, "Directory not empty") != null or
            std.mem.indexOf(u8, stderr, "Another git process") != null or
            std.mem.indexOf(u8, stderr, "unable to create directory for") != null or
            std.mem.indexOf(u8, stderr, "Invalid argument") != null))
    {
        return .transient_lock;
    }
    if (std.mem.indexOf(u8, stderr, "unable to lock") != null and
        (std.mem.indexOf(u8, stderr, ".lock") != null or
            std.mem.indexOf(u8, stderr, "packed-refs") != null))
    {
        return .transient_lock;
    }
    // Genuine CAS mismatches fail immediately without retry.
    if (std.mem.indexOf(u8, stderr, "is at ") != null or
        std.mem.indexOf(u8, stderr, "but expected") != null or
        std.mem.indexOf(u8, stderr, "reference already exists") != null or
        std.mem.indexOf(u8, stderr, "multiple updates for ref") != null)
    {
        return .cas_mismatch;
    }
    if (isObjectPrunedStderr(stderr)) {
        return .object_pruned;
    }
    if (has_cannot_lock_ref) {
        return .cas_mismatch;
    }
    return .fatal;
}

pub const ref_lock_retry_delays_ms: []const u64 = &.{ 20, 40, 80, 160 };
const obj_write_retry_delays_ms: []const u64 = &.{ 10, 20, 40, 80, 120, 200 };

/// Atomically updates `ref_name` from `expected_old_sha` to `new_sha` (`--no-deref`) with
/// lock-timeout configs and bounded retry on transient `.lock` contention.
pub fn updateRefCas(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    ref_name: []const u8,
    new_sha: [40]u8,
    expected_old_sha: [40]u8,
    base_environ: ?*const std.process.Environ.Map,
) !void {
    try validateRefArg(ref_name);
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        var res = try runBareGit(
            allocator,
            io,
            git_dir,
            &.{
                "-c",
                "core.filesRefLockTimeout=400",
                "-c",
                "core.packedRefsTimeout=800",
                "update-ref",
                "--no-deref",
                ref_name,
                &new_sha,
                &expected_old_sha,
            },
            false,
            base_environ,
        );
        defer res.deinit(allocator);

        if (res.exit_code == 0) return;
        switch (classifyRefUpdateFailure(res.stderr)) {
            .cas_mismatch => return error.CasMismatch,
            .object_pruned => return error.ObjectPruned,
            .transient_lock => {
                if (attempt >= ref_lock_retry_delays_ms.len) return error.GitFailed;
                io.sleep(Io.Duration.fromMilliseconds(@intCast(ref_lock_retry_delays_ms[attempt])), .awake) catch {};
            },
            .fatal => return error.GitFailed,
        }
    }
}

/// Atomically deletes `ref_name` only if it still points to `expected_old_sha` (CAS ref deletion).
pub fn deleteRefCas(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    ref_name: []const u8,
    expected_old_sha: [40]u8,
    base_environ: ?*const std.process.Environ.Map,
) !void {
    try validateRefArg(ref_name);
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        var res = try runBareGit(
            allocator,
            io,
            git_dir,
            &.{
                "-c",
                "core.filesRefLockTimeout=400",
                "-c",
                "core.packedRefsTimeout=800",
                "update-ref",
                "--no-deref",
                "-d",
                ref_name,
                &expected_old_sha,
            },
            false,
            base_environ,
        );
        defer res.deinit(allocator);

        if (res.exit_code == 0) return;
        switch (classifyRefUpdateFailure(res.stderr)) {
            .cas_mismatch => return error.CasMismatch,
            .object_pruned => return error.ObjectPruned,
            .transient_lock => {
                if (attempt >= ref_lock_retry_delays_ms.len) return error.GitFailed;
                io.sleep(Io.Duration.fromMilliseconds(@intCast(ref_lock_retry_delays_ms[attempt])), .awake) catch {};
            },
            .fatal => return error.GitFailed,
        }
    }
}

pub fn resolveTreeSha(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    commit_sha: [40]u8,
    base_environ: ?*const std.process.Environ.Map,
) ![40]u8 {
    var spec_buf: [47]u8 = undefined;
    const spec = std.fmt.bufPrint(&spec_buf, "{s}^{{tree}}", .{commit_sha}) catch unreachable;

    var res = try runBareGit(
        allocator,
        io,
        git_dir,
        &.{ "rev-parse", "--verify", spec },
        true,
        base_environ,
    );
    defer res.deinit(allocator);

    if (res.exit_code != 0) return error.GitFailed;
    return parseShaHex(res.stdout) orelse error.InvalidSha;
}

pub fn trimAsciiRight(bytes: []const u8) []const u8 {
    return std.mem.trimEnd(u8, bytes, " \t\r\n");
}

pub fn parseShaHex(raw: []const u8) ?[40]u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len != 40) return null;
    var out: [40]u8 = undefined;
    for (s, 0..) |ch, i| {
        if (ch >= '0' and ch <= '9') {
            out[i] = ch;
        } else if (ch >= 'a' and ch <= 'f') {
            out[i] = ch;
        } else if (ch >= 'A' and ch <= 'F') {
            out[i] = ch - 'A' + 'a';
        } else {
            return null;
        }
    }
    return out;
}

pub fn isZeroSha(sha: [40]u8) bool {
    return std.mem.eql(u8, &sha, &zero_sha);
}

pub fn validateRefArg(ref_name: []const u8) !void {
    if (ref_name.len == 0 or ref_name[0] == '-') return error.InvalidRef;
    for (ref_name) |ch| {
        if (ch <= 0x20 or ch == 0x7f or ch == '~' or ch == '^' or ch == ':' or ch == '?' or ch == '*' or ch == '[' or ch == '\\') {
            return error.InvalidRef;
        }
    }
    if (std.mem.indexOf(u8, ref_name, "..") != null) return error.InvalidRef;
    if (std.mem.indexOf(u8, ref_name, "@{") != null) return error.InvalidRef;
}

pub fn validateNodeId(node_id: []const u8) !void {
    if (node_id.len == 0 or node_id[0] == '-' or node_id[0] == '.') return error.InvalidNodeId;
    if (std.mem.indexOf(u8, node_id, "..") != null) return error.InvalidNodeId;
    for (node_id) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '_' or ch == '-' or ch == '.';
        if (!ok) return error.InvalidNodeId;
    }
}

/// Normalizes a repo-relative POSIX path by stripping leading `./` and trailing `/`.
pub fn normalizeRelPath(raw: []const u8) []const u8 {
    var p = raw;
    while (std.mem.startsWith(u8, p, "./")) {
        p = p[2..];
    }
    while (p.len > 0 and p[p.len - 1] == '/') {
        p = p[0 .. p.len - 1];
    }
    return p;
}

/// Checks if a path exists without following symlinks (`lstat`).
pub fn pathExistsNoFollow(io: Io, abs_path: []const u8) bool {
    _ = Dir.cwd().statFile(io, abs_path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

/// Pure-Zig file copy preserving permissions and exact nanosecond modification/access timestamps.
/// Required by Method B under `core.checkStat=minimal` to retain racy-git protection.
pub fn copyFilePreserveMtime(io: Io, src_path: []const u8, dst_path: []const u8) !void {
    const src_file = try Dir.cwd().openFile(io, src_path, .{ .follow_symlinks = false });
    defer src_file.close(io);

    const st = try src_file.stat(io);
    if (st.kind != .file) return error.InvalidFileKind;

    if (Dir.path.dirname(dst_path)) |parent| {
        if (parent.len > 0) {
            try Dir.cwd().createDirPath(io, parent);
        }
    }

    try Dir.copyFile(Dir.cwd(), src_path, Dir.cwd(), dst_path, io, .{
        .replace = true,
        .permissions = st.permissions,
    });

    const dst_file = try Dir.cwd().openFile(io, dst_path, .{ .mode = .read_write, .follow_symlinks = false });
    defer dst_file.close(io);

    const atime = st.atime orelse st.mtime;
    try dst_file.setTimestamps(io, .{
        .access_timestamp = .{ .new = atime },
        .modify_timestamp = .{ .new = st.mtime },
    });
}

/// Temporary copy of `env.index_file` so read-only commands (`status`/`diff`/`currentWorkTreeSha`)
/// never mutate the workspace's real external index.
pub const TempIndex = struct {
    path: []u8,
    env: GitEnv,

    pub fn deinit(self: *TempIndex, allocator: std.mem.Allocator, io: Io) void {
        Dir.cwd().deleteFile(io, self.path) catch {};
        allocator.free(self.path);
        self.* = undefined;
    }
};

pub fn createTempIndexCopy(allocator: std.mem.Allocator, io: Io, env: GitEnv) !TempIndex {
    const seq = temp_index_counter.fetchAdd(1, .monotonic);
    const now_ns = Io.Clock.real.now(io).toNanoseconds();
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    const rnd_hex = std.fmt.bytesToHex(rnd, .lower);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.ro.{x}.{x}.{s}", .{
        env.index_file,
        @as(u128, @bitCast(@as(i128, now_ns))),
        seq,
        &rnd_hex,
    });
    errdefer {
        Dir.cwd().deleteFile(io, tmp_path) catch {};
        allocator.free(tmp_path);
    }

    if (Dir.path.dirname(tmp_path)) |parent| {
        if (parent.len > 0) {
            try Dir.cwd().createDirPath(io, parent);
        }
    }

    copyFilePreserveMtime(io, env.index_file, tmp_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    var tmp_env = env;
    tmp_env.index_file = tmp_path;
    return .{
        .path = tmp_path,
        .env = tmp_env,
    };
}

test "stripPathDir strips exact colon-separated segments and buildEnvironMap scrubs shim env" {
    const gpa = std.testing.allocator;

    const s1 = try stripPathDir(gpa, "/tmp/shim:/usr/bin:/bin", "/tmp/shim");
    defer gpa.free(s1);
    try std.testing.expectEqualStrings("/usr/bin:/bin", s1);

    const s2 = try stripPathDir(gpa, "/usr/bin:/tmp/shim-other:/tmp/shim:/bin", "/tmp/shim");
    defer gpa.free(s2);
    try std.testing.expectEqualStrings("/usr/bin:/tmp/shim-other:/bin", s2);

    const s3 = try stripPathDir(gpa, "/tmp/shim:/tmp/shim", "/tmp/shim");
    defer gpa.free(s3);
    try std.testing.expectEqualStrings("", s3);

    const s4 = try stripPathDir(gpa, "/usr/bin:/tmp/shim", "/tmp/shim");
    defer gpa.free(s4);
    try std.testing.expectEqualStrings("/usr/bin", s4);

    const s5 = try stripPathDir(gpa, "/usr/bin:/bin", "");
    defer gpa.free(s5);
    try std.testing.expectEqualStrings("/usr/bin:/bin", s5);

    var base = std.process.Environ.Map.init(gpa);
    defer base.deinit();
    try base.put("PATH", "/tmp/shim:/tmp/shim-keep:/usr/bin:/bin");
    try base.put("METAFS_GIT_SHIM_MODE", "readonly");
    try base.put("METAFS_GIT_SHIM_DIR", "/tmp/shim");
    try base.put("METAFS_GIT_SHIM_GIT_DIR", "/repo/.git");
    try base.put("METAFS_GIT_SHIM_WORK_TREE", "/ws/work");
    try base.put("METAFS_GIT_SHIM_INDEX_FILE", "/ws/index");
    try base.put("METAFS_GIT_SHIM_REAL_GIT", "/usr/bin/git");
    try base.put("METAFS_GIT_SHIM_NODE_ID", "n_1");
    try base.put("METAFS_GIT_SHIM_WS_NAME", "w1");

    var scrubbed = try buildEnvironMap(gpa, &base, null, null, null, false);
    defer scrubbed.deinit();
    try std.testing.expectEqualStrings("/tmp/shim-keep:/usr/bin:/bin", scrubbed.get("PATH").?);
    for (stripped_metafs_git_shim_keys) |key| {
        try std.testing.expect(scrubbed.get(key) == null);
    }
}
