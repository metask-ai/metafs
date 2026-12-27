//! External Git command runner and plumbing helpers (DESIGN.md §5.1).
//! Pure Zig 0.16.0 with zero libc dependency so `git` cross-compiles cleanly to Linux musl.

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

    try argv.appendSlice(allocator, &.{
        git_exe,
        "-c",
        if (env.check_stat_minimal) "core.checkStat=minimal" else "core.checkStat=default",
        "-c",
        "core.fileMode=true",
        "-c",
        "core.quotepath=false",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.splitIndex=false",
        "-c",
        "core.untrackedCache=true",
    });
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

    try argv.appendSlice(allocator, &.{
        git_exe,
        "-c",
        if (env.check_stat_minimal) "core.checkStat=minimal" else "core.checkStat=default",
        "-c",
        "core.fileMode=true",
        "-c",
        "core.quotepath=false",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.splitIndex=false",
        "-c",
        "core.untrackedCache=true",
    });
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

/// Stages all workspace changes via `git add -A`, applying negative Git pathspecs for
/// any non-empty normalized pattern in `env.ephemeral_excludes`.
/// Fast path: when all existing matching disk candidates are already `.gitignore`d (or none exist),
/// executes a single `git add -A`.
pub fn runGitAddAll(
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

pub const ref_lock_retry_delays_ms: []const u64 = &.{ 20, 40, 60, 80, 120, 180, 250 };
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
                "core.filesRefLockTimeout=5000",
                "-c",
                "core.packedRefsTimeout=5000",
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
                "core.filesRefLockTimeout=5000",
                "-c",
                "core.packedRefsTimeout=5000",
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
