//! Opt-in read-only `git` shim via multi-call `metafs` symlink (`$METAFS_HOME/shims/readonly/git`).
//! Keeps zero `.git` inside workspace `work/` trees, enforces a fail-closed read-only subcommand
//! allowlist + all-arg dangerous-option-prefix denylist (exit 126), scrubs ambient `GIT_*` /
//! `METAFS_GIT_SHIM_*` vars before `execve`, and pins `0444` `ro-gitdir` + read-only git flags.

const std = @import("std");
const core = @import("core");
const store = @import("store");
const git = @import("git");

const Io = std.Io;
const Dir = Io.Dir;

var shim_tmp_counter: std.atomic.Value(u64) = .init(0);

pub const RoGitDirStatus = union(enum) {
    ok: []u8,
    stale: struct { code: []const u8, message: []const u8 },
    unavailable: struct { code: []const u8, message: []const u8 },
};

pub const ReadonlyEnvPlan = struct {
    entries: []core.EnvEntry,
    shim_dir: []u8,
    real_git: []u8,
    owned_values: [][]u8,

    pub fn deinit(self: *ReadonlyEnvPlan, allocator: std.mem.Allocator) void {
        for (self.owned_values) |v| allocator.free(v);
        allocator.free(self.owned_values);
        allocator.free(self.entries);
        allocator.free(self.shim_dir);
        allocator.free(self.real_git);
        self.* = undefined;
    }
};

pub const ValidationResult = union(enum) { allow, reject: []const u8 };

fn realPathOwned(allocator: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    const z = try Dir.cwd().realPathFileAlloc(io, path, allocator);
    defer allocator.free(z);
    return allocator.dupe(u8, z);
}

fn isExecutableFile(io: Io, path_z: [:0]const u8) bool {
    const st = Dir.cwd().statFile(io, path_z, .{ .follow_symlinks = true }) catch return false;
    return st.kind != .directory and std.c.access(path_z.ptr, std.c.X_OK) == 0;
}

pub fn resolveCanonSelfExe(allocator: std.mem.Allocator, io: Io) ![]u8 {
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    return realPathOwned(allocator, io, self_exe);
}

fn trimSingleTrailingNewline(bytes: []const u8) []const u8 {
    return if (bytes.len > 0 and bytes[bytes.len - 1] == '\n') bytes[0 .. bytes.len - 1] else bytes;
}

fn hasNoControlNewlineOrNul(s: []const u8) bool {
    for (s) |ch| if (ch == 0 or ch == '\n' or ch == '\r') return false;
    return true;
}

fn trimTrailingSlashesExceptRoot(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') : (end -= 1) {}
    return p[0..end];
}

fn verifyRoGitDirFiles(allocator: std.mem.Allocator, io: Io, ro_git_dir: []const u8) ?[]const u8 {
    const dir_st = Dir.cwd().statFile(io, trimTrailingSlashesExceptRoot(ro_git_dir), .{ .follow_symlinks = false }) catch
        return "ro-gitdir directory is missing or inaccessible";
    if (dir_st.kind != .directory) return "ro-gitdir path is not a directory";

    const head_path = Dir.path.join(allocator, &.{ ro_git_dir, "HEAD" }) catch return "out of memory validating ro-gitdir/HEAD";
    defer allocator.free(head_path);
    const head_st = Dir.cwd().statFile(io, head_path, .{ .follow_symlinks = false }) catch return "ro-gitdir/HEAD is missing";
    if (head_st.kind != .file) return "ro-gitdir/HEAD is not a regular file";
    const head_bytes = Dir.cwd().readFileAlloc(io, head_path, allocator, .limited(128)) catch return "ro-gitdir/HEAD is unreadable";
    defer allocator.free(head_bytes);
    if (!core.isFullHexSha(trimSingleTrailingNewline(head_bytes))) return "ro-gitdir/HEAD does not contain a valid 40-hex commit SHA";

    const common_path = Dir.path.join(allocator, &.{ ro_git_dir, "commondir" }) catch return "out of memory validating ro-gitdir/commondir";
    defer allocator.free(common_path);
    const common_st = Dir.cwd().statFile(io, common_path, .{ .follow_symlinks = false }) catch return "ro-gitdir/commondir is missing";
    if (common_st.kind != .file) return "ro-gitdir/commondir is not a regular file";
    const common_bytes = Dir.cwd().readFileAlloc(io, common_path, allocator, .limited(Dir.max_path_bytes + 2)) catch return "ro-gitdir/commondir is unreadable";
    defer allocator.free(common_bytes);
    const common_val = trimSingleTrailingNewline(common_bytes);
    if (common_val.len == 0 or !Dir.path.isAbsolute(common_val) or !hasNoControlNewlineOrNul(common_val)) {
        return "ro-gitdir/commondir does not contain a valid absolute path";
    }
    return null;
}

fn syncRoGitDirFile0444(allocator: std.mem.Allocator, io: Io, dir_path: []const u8, file_name: []const u8, expected: []const u8) !void {
    const final_path = try Dir.path.join(allocator, &.{ dir_path, file_name });
    defer allocator.free(final_path);
    if (Dir.cwd().statFile(io, final_path, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .file and (st.permissions.toMode() & 0o777) == 0o444 and st.size == expected.len) {
            if (Dir.cwd().readFileAlloc(io, final_path, allocator, .limited(expected.len + 1)) catch null) |actual| {
                defer allocator.free(actual);
                if (std.mem.eql(u8, actual, expected)) return;
            }
        }
    } else |_| {}

    const tmp_name = try std.fmt.allocPrint(allocator, ".{s}.tmp.{d}.{d}", .{ file_name, std.c.getpid(), shim_tmp_counter.fetchAdd(1, .monotonic) });
    defer allocator.free(tmp_name);
    const tmp_path = try Dir.path.join(allocator, &.{ dir_path, tmp_name });
    defer allocator.free(tmp_path);

    var f = try Dir.cwd().createFile(io, tmp_path, .{ .truncate = true, .permissions = .fromMode(0o600) });
    errdefer Dir.cwd().deleteFile(io, tmp_path) catch {};
    {
        defer f.close(io);
        try f.writeStreamingAll(io, expected);
        try f.setPermissions(io, .fromMode(0o444));
    }
    try Dir.renameAbsolute(tmp_path, final_path, io);
}

fn syncRoGitDirInner(allocator: std.mem.Allocator, io: Io, ro_dir_path: []const u8, cursor_commit_sha: []const u8, common_git_dir: []const u8) ![]u8 {
    if (common_git_dir.len == 0 or !Dir.path.isAbsolute(common_git_dir) or !hasNoControlNewlineOrNul(common_git_dir)) return error.InvalidCommonDir;
    const canon_common = try realPathOwned(allocator, io, common_git_dir);
    defer allocator.free(canon_common);
    if (!hasNoControlNewlineOrNul(canon_common)) return error.InvalidCommonDir;

    const ro_trimmed = trimTrailingSlashesExceptRoot(ro_dir_path);
    if (Dir.cwd().statFile(io, ro_trimmed, .{ .follow_symlinks = false })) |st| {
        if (st.kind != .directory) return error.RoGitDirNotDirectory;
    } else |err| if (err != error.FileNotFound) return err;

    try Dir.cwd().createDirPath(io, ro_dir_path);
    if ((try Dir.cwd().statFile(io, ro_trimmed, .{ .follow_symlinks = false })).kind != .directory) return error.RoGitDirNotDirectory;

    const canon_ro_dir = try realPathOwned(allocator, io, ro_dir_path);
    errdefer allocator.free(canon_ro_dir);

    var d = try Dir.cwd().openDir(io, canon_ro_dir, .{ .iterate = true, .follow_symlinks = false });
    defer d.close(io);
    try d.setPermissions(io, .fromMode(0o755));

    const head_expected = try std.fmt.allocPrint(allocator, "{s}\n", .{cursor_commit_sha});
    defer allocator.free(head_expected);
    const common_expected = try std.fmt.allocPrint(allocator, "{s}\n", .{canon_common});
    defer allocator.free(common_expected);

    try syncRoGitDirFile0444(allocator, io, canon_ro_dir, "HEAD", head_expected);
    try syncRoGitDirFile0444(allocator, io, canon_ro_dir, "commondir", common_expected);
    return canon_ro_dir;
}

pub fn ensureRoGitDir(allocator: std.mem.Allocator, io: Io, node_dir: []const u8, cursor_commit_sha: []const u8, common_git_dir: []const u8) RoGitDirStatus {
    if (!core.isFullHexSha(cursor_commit_sha)) {
        return .{ .unavailable = .{ .code = "RO_GITDIR_UNAVAILABLE", .message = "cursor commit SHA is not a valid 40-char lowercase hex SHA" } };
    }
    const ro_dir_path = Dir.path.join(allocator, &.{ node_dir, "ro-gitdir" }) catch
        return .{ .unavailable = .{ .code = "RO_GITDIR_UNAVAILABLE", .message = "out of memory constructing ro-gitdir path" } };
    defer allocator.free(ro_dir_path);

    return if (syncRoGitDirInner(allocator, io, ro_dir_path, cursor_commit_sha, common_git_dir)) |canon_ro|
        .{ .ok = canon_ro }
    else |err| switch (err) {
        error.RoGitDirNotDirectory => .{ .unavailable = .{ .code = "RO_GITDIR_UNAVAILABLE", .message = "ro-gitdir path is not a directory" } },
        else => if (verifyRoGitDirFiles(allocator, io, ro_dir_path) == null)
            .{ .stale = .{ .code = "RO_GITDIR_STALE", .message = "failed to refresh ro-gitdir; using existing verified copy" } }
        else
            .{ .unavailable = .{ .code = "RO_GITDIR_UNAVAILABLE", .message = "failed to materialize ro-gitdir" } },
    };
}

pub fn ensureReadonlyGitShim(allocator: std.mem.Allocator, io: Io, metafs_home: []const u8) ![]u8 {
    const canon_self_exe = try resolveCanonSelfExe(allocator, io);
    defer allocator.free(canon_self_exe);

    const shim_dir = try Dir.path.join(allocator, &.{ metafs_home, "shims", "readonly" });
    errdefer allocator.free(shim_dir);
    try Dir.cwd().createDirPath(io, shim_dir);

    const git_link = try Dir.path.join(allocator, &.{ shim_dir, "git" });
    defer allocator.free(git_link);

    var link_buf: [Dir.max_path_bytes]u8 = undefined;
    if (Dir.cwd().readLink(io, git_link, &link_buf)) |n| {
        if (std.mem.eql(u8, link_buf[0..n], canon_self_exe)) return shim_dir;
    } else |_| {}

    const tmp_name = try std.fmt.allocPrint(allocator, ".git.tmp.{d}.{d}", .{ std.c.getpid(), shim_tmp_counter.fetchAdd(1, .monotonic) });
    defer allocator.free(tmp_name);
    const tmp_link = try Dir.path.join(allocator, &.{ shim_dir, tmp_name });
    defer allocator.free(tmp_link);

    try Dir.cwd().symLink(io, canon_self_exe, tmp_link, .{});
    errdefer Dir.cwd().deleteFile(io, tmp_link) catch {};
    try Dir.rename(Dir.cwd(), tmp_link, Dir.cwd(), git_link, io);
    return shim_dir;
}

pub fn resolveRealGitPath(allocator: std.mem.Allocator, io: Io, environ_map: *const std.process.Environ.Map, shim_dir: []const u8, canon_self_exe: []const u8) ![]u8 {
    const path_env = environ_map.get("PATH") orelse return error.GitNotFound;
    const canon_shim_dir: ?[]u8 = realPathOwned(allocator, io, shim_dir) catch null;
    defer if (canon_shim_dir) |p| allocator.free(p);

    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0 or !Dir.path.isAbsolute(dir) or std.mem.eql(u8, dir, shim_dir)) continue;
        if (canon_shim_dir) |cs| {
            if (realPathOwned(allocator, io, dir) catch null) |cd| {
                defer allocator.free(cd);
                if (std.mem.eql(u8, cd, cs)) continue;
            }
        }
        const cand = try Dir.path.join(allocator, &.{ dir, "git" });
        const cand_z = allocator.dupeZ(u8, cand) catch |err| {
            allocator.free(cand);
            return err;
        };
        defer allocator.free(cand_z);
        const cand_canon = if (isExecutableFile(io, cand_z)) (realPathOwned(allocator, io, cand) catch null) else null;
        if (cand_canon) |cc| {
            defer allocator.free(cc);
            if (!std.mem.eql(u8, cc, canon_self_exe)) return cand;
        }
        allocator.free(cand);
    }
    return error.GitNotFound;
}

pub fn prepareReadonlyEnv(allocator: std.mem.Allocator, io: Io, metafs_home: []const u8, environ_map: *const std.process.Environ.Map, repo: *const store.RepoRecord, ws: *const store.WorkspaceRecord, ro_git_dir: []const u8) !ReadonlyEnvPlan {
    _ = repo;
    return prepareReadonlyEnvForPaths(allocator, io, metafs_home, environ_map, ws.work_path, ws.index_path, ro_git_dir, ws.node_id, ws.name);
}

pub fn prepareReadonlyEnvForPaths(allocator: std.mem.Allocator, io: Io, metafs_home: []const u8, environ_map: *const std.process.Environ.Map, work_path: []const u8, index_path: []const u8, ro_git_dir: []const u8, node_id: []const u8, ws_name: []const u8) !ReadonlyEnvPlan {
    return buildReadonlyEnvPlan(allocator, io, metafs_home, environ_map, work_path, index_path, ro_git_dir, node_id, ws_name, false);
}

pub fn planReadonlyEnvDryRun(allocator: std.mem.Allocator, io: Io, metafs_home: []const u8, environ_map: *const std.process.Environ.Map, ws: *const store.WorkspaceRecord, ro_git_dir: []const u8) !ReadonlyEnvPlan {
    return buildReadonlyEnvPlan(allocator, io, metafs_home, environ_map, ws.work_path, ws.index_path, ro_git_dir, ws.node_id, ws.name, true);
}

fn buildReadonlyEnvPlan(allocator: std.mem.Allocator, io: Io, metafs_home: []const u8, environ_map: *const std.process.Environ.Map, work_path: []const u8, index_path: []const u8, ro_git_dir: []const u8, node_id: []const u8, ws_name: []const u8, dry_run: bool) !ReadonlyEnvPlan {
    if (index_path.len == 0) return error.MissingIndex;
    if (ro_git_dir.len == 0 or !Dir.path.isAbsolute(ro_git_dir)) return error.MissingRoGitDir;
    if (!dry_run and verifyRoGitDirFiles(allocator, io, ro_git_dir) != null) return error.MissingRoGitDir;

    const canon_ro = if (dry_run)
        (realPathOwned(allocator, io, ro_git_dir) catch try allocator.dupe(u8, ro_git_dir))
    else
        (realPathOwned(allocator, io, ro_git_dir) catch return error.MissingRoGitDir);
    defer allocator.free(canon_ro);
    try core.rv.require(Dir.path.isAbsolute(canon_ro), "git_shim_ro_gitdir_abs");

    const shim_dir = if (dry_run)
        try Dir.path.join(allocator, &.{ metafs_home, "shims", "readonly" })
    else
        try ensureReadonlyGitShim(allocator, io, metafs_home);
    errdefer allocator.free(shim_dir);

    const canon_self_exe = try resolveCanonSelfExe(allocator, io);
    defer allocator.free(canon_self_exe);
    const real_git = try resolveRealGitPath(allocator, io, environ_map, shim_dir, canon_self_exe);
    errdefer allocator.free(real_git);

    const cleaned_path = try git.runner.stripPathDir(allocator, environ_map.get("PATH") orelse "", shim_dir);
    defer allocator.free(cleaned_path);
    const new_path = if (cleaned_path.len > 0) try std.fmt.allocPrint(allocator, "{s}:{s}", .{ shim_dir, cleaned_path }) else try allocator.dupe(u8, shim_dir);
    errdefer allocator.free(new_path);

    const keys = [_][]const u8{ "PATH", "METAFS_GIT_SHIM_MODE", "METAFS_GIT_SHIM_DIR", "METAFS_GIT_SHIM_GIT_DIR", "METAFS_GIT_SHIM_WORK_TREE", "METAFS_GIT_SHIM_INDEX_FILE", "METAFS_GIT_SHIM_REAL_GIT", "METAFS_GIT_SHIM_NODE_ID", "METAFS_GIT_SHIM_WS_NAME" };
    const vals = [_][]const u8{ new_path, "readonly", shim_dir, canon_ro, work_path, index_path, real_git, node_id, ws_name };

    const owned_values = try allocator.alloc([]u8, keys.len);
    var filled: usize = 0;
    errdefer {
        for (owned_values[0..filled]) |v| allocator.free(v);
        allocator.free(owned_values);
    }
    owned_values[0] = new_path;
    filled = 1;
    for (vals[1..], 1..) |v, i| {
        owned_values[i] = try allocator.dupe(u8, v);
        filled += 1;
    }

    const entries = try allocator.alloc(core.EnvEntry, keys.len);
    for (keys, 0..) |k, i| entries[i] = .{ .key = k, .value = owned_values[i] };
    return .{ .entries = entries, .shim_dir = shim_dir, .real_git = real_git, .owned_values = owned_values };
}

pub fn isPathInsideWorkTree(cwd_canon: []const u8, wt_canon: []const u8) bool {
    if (cwd_canon.len == 0 or wt_canon.len == 0) return false;
    const cwd_trim = trimTrailingSlashesExceptRoot(cwd_canon);
    const wt_trim = trimTrailingSlashesExceptRoot(wt_canon);
    if (std.mem.eql(u8, wt_trim, "/")) return cwd_trim[0] == '/';
    return std.mem.eql(u8, cwd_trim, wt_trim) or
        (cwd_trim.len > wt_trim.len and std.mem.startsWith(u8, cwd_trim, wt_trim) and cwd_trim[wt_trim.len] == '/');
}

// ---------------------------------------------------------------------------
// Fail-closed read-only subcommand allowlist + all-arg dangerous-option denylist
// ---------------------------------------------------------------------------

const allowed_subcommands = std.StaticStringMap(void).initComptime(.{
    .{"status"},       .{"diff"},       .{"log"},      .{"show"},      .{"rev-parse"},  .{"ls-files"},   .{"ls-tree"},  .{"cat-file"},
    .{"for-each-ref"}, .{"show-ref"},   .{"grep"},     .{"blame"},     .{"shortlog"},   .{"describe"},   .{"name-rev"}, .{"check-ignore"},
    .{"check-attr"},   .{"merge-base"}, .{"rev-list"}, .{"diff-tree"}, .{"diff-index"}, .{"diff-files"}, .{"var"},      .{"version"},
});

const allowed_zero_global_flags = std.StaticStringMap(void).initComptime(.{
    .{"-p"},                  .{"--paginate"},       .{"-P"},                 .{"--no-pager"},        .{"--no-optional-locks"}, .{"--no-replace-objects"},
    .{"--literal-pathspecs"}, .{"--glob-pathspecs"}, .{"--noglob-pathspecs"}, .{"--icase-pathspecs"},
});

const safe_ro_config_keys = [_][]const u8{
    "color.ui",            "color.diff",          "color.status",       "color.branch",    "color.grep",                "color.decorate",          "color.interactive",
    "core.quotepath",      "core.abbrev",         "core.autocrlf",      "core.safecrlf",   "core.precomposeunicode",    "diff.algorithm",          "diff.renames",
    "diff.mnemonicprefix", "diff.noprefix",       "diff.context",       "diff.colormoved", "diff.submodule",            "log.date",                "log.decorate",
    "log.abbrevcommit",    "log.follow",          "status.short",       "status.branch",   "status.showuntrackedfiles", "status.submodulesummary", "grep.linenumber",
    "grep.patterntype",    "grep.extendedregexp", "versionsort.suffix",
};

fn isSafeReadonlyConfigPair(raw: []const u8) bool {
    if (raw.len == 0 or !hasNoControlNewlineOrNul(raw)) return false;
    const key = if (std.mem.indexOfScalar(u8, raw, '=')) |eq| raw[0..eq] else raw;
    for (safe_ro_config_keys) |allowed| if (std.ascii.eqlIgnoreCase(key, allowed)) return true;
    return false;
}

const GlobalFlagStep = union(enum) {
    zero_arg,
    info_only,
    config_pair: usize,
    change_dir: struct { path: []const u8, next_idx: usize },
    subcommand,
    reject: []const u8,
};

fn advanceGlobalFlag(user_args: []const []const u8, idx: usize) GlobalFlagStep {
    const tok = user_args[idx];
    if (allowed_zero_global_flags.has(tok)) return .zero_arg;
    if (std.mem.eql(u8, tok, "--version") or std.mem.eql(u8, tok, "-v") or std.mem.eql(u8, tok, "--help") or std.mem.eql(u8, tok, "-h")) return .info_only;
    if (std.mem.eql(u8, tok, "-C") or (tok.len > 2 and std.mem.startsWith(u8, tok, "-C"))) {
        const path, const next_idx = if (tok.len == 2) blk: {
            if (idx + 1 >= user_args.len) return .{ .reject = "missing directory value for `-C` in readonly git shim mode" };
            break :blk .{ user_args[idx + 1], idx + 2 };
        } else .{ tok[2..], idx + 1 };
        return if (path.len == 0) .{ .reject = "empty directory value for `-C` in readonly git shim mode" } else .{ .change_dir = .{ .path = path, .next_idx = next_idx } };
    }
    if (std.mem.eql(u8, tok, "-c") or (tok.len > 2 and std.mem.startsWith(u8, tok, "-c"))) {
        const pair, const next_idx = if (tok.len == 2) blk: {
            if (idx + 1 >= user_args.len) return .{ .reject = "missing key=value for `-c` in readonly git shim mode" };
            break :blk .{ user_args[idx + 1], idx + 2 };
        } else .{ tok[2..], idx + 1 };
        return if (isSafeReadonlyConfigPair(pair)) .{ .config_pair = next_idx } else .{ .reject = "disallowed `-c` config key in readonly git shim mode" };
    }
    if (std.mem.startsWith(u8, tok, "-")) return .{ .reject = "global git option is blocked in readonly mode (allowed: `-C <dir>`, `-p`, `--no-pager`, `--version`, `-c <safe-ro-key>`)" };
    return .subcommand;
}

pub fn resolveAndValidateCPaths(allocator: std.mem.Allocator, io: Io, user_args: []const []const u8, cwd_canon: []const u8, wt_canon: []const u8) ValidationResult {
    var cur_dir = allocator.dupe(u8, cwd_canon) catch return .{ .reject = "out of memory while resolving `-C` target path" };
    defer allocator.free(cur_dir);

    var idx: usize = 0;
    while (idx < user_args.len) {
        switch (advanceGlobalFlag(user_args, idx)) {
            .zero_arg, .info_only => idx += 1,
            .config_pair => |next_idx| idx = next_idx,
            .change_dir => |cd| {
                const candidate = (if (Dir.path.isAbsolute(cd.path)) allocator.dupe(u8, cd.path) else Dir.path.join(allocator, &.{ cur_dir, cd.path })) catch
                    return .{ .reject = "out of memory while resolving `-C` target path" };
                defer allocator.free(candidate);
                const next_canon = realPathOwned(allocator, io, candidate) catch return .{ .reject = "-C target path does not exist or is inaccessible in readonly mode" };
                allocator.free(cur_dir);
                cur_dir = next_canon;
                idx = cd.next_idx;
            },
            .subcommand => break,
            .reject => |reason| return .{ .reject = reason },
        }
    }
    return if (isPathInsideWorkTree(cur_dir, wt_canon)) .allow else .{ .reject = "-C target path escapes the active MetaFS workspace work tree" };
}

fn isLongOptAbbrev(tok: []const u8, full_opt: []const u8, min_len: usize) bool {
    if (!std.mem.startsWith(u8, tok, "--") or tok.len <= 2) return false;
    const name = if (std.mem.indexOfScalar(u8, tok, '=')) |eq| tok[0..eq] else tok;
    return name.len >= min_len and name.len <= full_opt.len and std.mem.startsWith(u8, full_opt, name);
}

const blocked_long_opts = [_]struct { full: []const u8, min: usize, msg: []const u8 }{
    .{ .full = "--output", .min = "--out".len, .msg = "`--output` is blocked in readonly git shim mode" },
    .{ .full = "--ext-diff", .min = "--ext-".len, .msg = "`--ext-diff` is blocked in readonly git shim mode" },
    .{ .full = "--filters", .min = "--filters".len, .msg = "`--filters` is blocked in readonly git shim mode" },
    .{ .full = "--no-index", .min = "--no-ind".len, .msg = "`--no-index` is blocked in readonly git shim mode" },
    .{ .full = "--open-files-in-pager", .min = "--op".len, .msg = "`--open-files-in-pager` is blocked in readonly git shim mode" },
    .{ .full = "--broken", .min = "--brok".len, .msg = "`--broken` is blocked in readonly git shim mode" },
    .{ .full = "--work-tree", .min = "--work-tree".len, .msg = "`--work-tree` is blocked in readonly git shim mode" },
    .{ .full = "--exec-path", .min = "--exec-path".len, .msg = "`--exec-path` is blocked in readonly git shim mode" },
    .{ .full = "--config-env", .min = "--config-env".len, .msg = "`--config-env` is blocked in readonly git shim mode" },
};

fn checkDangerousArg(subcmd: []const u8, tok: []const u8) ValidationResult {
    if (tok.len < 2 or tok[0] != '-') return .allow;
    if (tok[1] == '-') {
        if (tok.len == 2) return .allow;
        if (std.mem.eql(u8, tok, "--help")) return .{ .reject = "`--help` on git subcommands is blocked in readonly mode (use `-h`)" };
        for (blocked_long_opts) |b| if (isLongOptAbbrev(tok, b.full, b.min)) return .{ .reject = b.msg };
        if (isLongOptAbbrev(tok, "--textconv", if (std.mem.eql(u8, subcmd, "cat-file")) "--t".len else "--textc".len)) return .{ .reject = "`--textconv` is blocked in readonly git shim mode" };
        if (isLongOptAbbrev(tok, "--dirty", if (std.mem.eql(u8, subcmd, "describe")) "--di".len else "--dirt".len)) return .{ .reject = "`--dirty` is blocked in readonly git shim mode" };
        if (isLongOptAbbrev(tok, "--git-dir", "--git-dir".len) and !(std.mem.eql(u8, subcmd, "rev-parse") and std.mem.eql(u8, tok, "--git-dir"))) {
            return .{ .reject = "`--git-dir` override is blocked in readonly git shim mode" };
        }
        if (std.mem.eql(u8, subcmd, "status") and isLongOptAbbrev(tok, "--verbose", "--v".len)) {
            return .{ .reject = "`git status -v/--verbose` is blocked in readonly mode (use `git status` + `git diff`)" };
        }
        return .allow;
    }

    if (tok[1] == 'O') return .{ .reject = "`-O` (`--open-files-in-pager` / orderfile) is blocked in readonly git shim mode" };
    if (std.mem.eql(u8, subcmd, "grep")) {
        for (tok[1..]) |ch| {
            if (ch == 'O') return .{ .reject = "`git grep -O` (`--open-files-in-pager`) is blocked in readonly git shim mode" };
            if (ch == 'e' or ch == 'f' or ch == 'C' or ch == 'A' or ch == 'B' or ch == 'm') break;
        }
    } else if (std.mem.eql(u8, subcmd, "status")) {
        for (tok[1..]) |ch| {
            if (ch == 'v') return .{ .reject = "`git status -v/--verbose` is blocked in readonly mode (use `git status` + `git diff`)" };
            if (ch == 'u') break;
        }
    }
    return .allow;
}

const branch_ro_flags = std.StaticStringMap(void).initComptime(.{
    .{"-v"}, .{"-vv"}, .{"--verbose"}, .{"--no-abbrev"}, .{"--no-color"}, .{"--no-column"}, .{"-i"}, .{"--ignore-case"}, .{"-h"},
});

fn validateReadonlyBranchArgs(rest: []const []const u8) ValidationResult {
    var saw_query = false;
    var saw_show_current = false;
    var saw_non_flag = false;
    for (rest) |tok| {
        switch (checkDangerousArg("branch", tok)) {
            .allow => {},
            .reject => |r| return .{ .reject = r },
        }
        if (std.mem.eql(u8, tok, "--show-current")) {
            saw_show_current = true;
            saw_query = true;
        } else if (std.mem.eql(u8, tok, "--list") or std.mem.eql(u8, tok, "-l") or std.mem.eql(u8, tok, "-a") or std.mem.eql(u8, tok, "--all") or std.mem.eql(u8, tok, "-r") or std.mem.eql(u8, tok, "--remotes")) {
            saw_query = true;
        } else if (branch_ro_flags.has(tok) or std.mem.startsWith(u8, tok, "--format=") or std.mem.startsWith(u8, tok, "--sort=") or std.mem.startsWith(u8, tok, "--abbrev=") or std.mem.startsWith(u8, tok, "--color=") or std.mem.startsWith(u8, tok, "--points-at=") or std.mem.startsWith(u8, tok, "--contains=") or std.mem.startsWith(u8, tok, "--no-contains=") or std.mem.startsWith(u8, tok, "--merged=") or std.mem.startsWith(u8, tok, "--no-merged=")) {} else if (std.mem.startsWith(u8, tok, "-")) {
            return .{ .reject = "`git branch` mutating flag is blocked in readonly mode (allowed: `--show-current`, `--list`, `-a`, `-r`)" };
        } else saw_non_flag = true;
    }
    return if (saw_query and !(saw_show_current and saw_non_flag)) .allow else .{ .reject = "`git branch` mutation is blocked in readonly mode (use `git branch --show-current` or `git branch --list`)" };
}

pub fn validateArgs(user_args: []const []const u8) ValidationResult {
    var idx: usize = 0;
    var saw_info_flag = false;
    while (idx < user_args.len) {
        if (saw_info_flag) return .{ .reject = "info flags (--version/-v/--help/-h) cannot be combined with other flags or subcommands" };
        switch (advanceGlobalFlag(user_args, idx)) {
            .zero_arg => idx += 1,
            .info_only => {
                saw_info_flag = true;
                idx += 1;
            },
            .config_pair => |next_idx| idx = next_idx,
            .change_dir => |cd| idx = cd.next_idx,
            .subcommand => break,
            .reject => |reason| return .{ .reject = reason },
        }
    }
    if (idx >= user_args.len) return .allow;

    const subcmd = user_args[idx];
    const rest = user_args[idx + 1 ..];
    if (std.mem.eql(u8, subcmd, "add") or std.mem.eql(u8, subcmd, "commit") or std.mem.eql(u8, subcmd, "stash")) {
        return .{ .reject = "`git add/commit/stash` is blocked in readonly workspace mode; use `metafs snap` or `metafs export`" };
    }
    if (std.mem.eql(u8, subcmd, "checkout") or std.mem.eql(u8, subcmd, "switch") or std.mem.eql(u8, subcmd, "reset") or std.mem.eql(u8, subcmd, "restore") or std.mem.eql(u8, subcmd, "clean")) {
        return .{ .reject = "`git checkout/switch/reset/restore/clean` is blocked in readonly workspace mode; use `metafs restore` or `metafs fork`" };
    }
    if (std.mem.eql(u8, subcmd, "worktree")) return .{ .reject = "`git worktree` is blocked inside MetaFS; use `metafs create` or `metafs fork`" };
    if (std.mem.eql(u8, subcmd, "branch")) return validateReadonlyBranchArgs(rest);
    if (!allowed_subcommands.has(subcmd)) return .{ .reject = "git subcommand is not allowed in readonly workspace mode" };

    for (rest) |tok| switch (checkDangerousArg(subcmd, tok)) {
        .allow => {},
        .reject => |reason| return .{ .reject = reason },
    };
    return .allow;
}

fn writeBlocked(stderr: *Io.Writer, reason: []const u8) u8 {
    stderr.print("metafs git-shim (readonly): blocked: {s}\nUse MetaFS commands instead: metafs snap | metafs restore | metafs fork | metafs export\n", .{reason}) catch {};
    return 126;
}

const pinned_readonly_args = [_][:0]const u8{
    "--no-pager", "--no-optional-locks",
    "-c",         "core.hooksPath=/dev/null",
    "-c",         "core.fsmonitor=false",
    "-c",         "core.pager=cat",
    "-c",         "core.checkStat=minimal",
    "-c",         "core.fileMode=true",
    "-c",         "core.quotepath=false",
    "-c",         "core.splitIndex=false",
    "-c",         "gc.auto=0",
    "-c",         "maintenance.auto=false",
    "-c",         "core.writeCommitGraph=false",
    "-c",         "diff.autoRefreshIndex=false",
};

const diff_family_subcommands = std.StaticStringMap(void).initComptime(.{
    .{"diff"}, .{"log"}, .{"show"}, .{"diff-tree"}, .{"diff-index"}, .{"diff-files"}, .{"rev-list"}, .{"shortlog"},
});

const InjectedFlags = struct { subcmd_idx: usize, flags: []const [:0]const u8 };
const diff_family_injected_flags: []const [:0]const u8 = &.{ "--no-ext-diff", "--no-textconv" };
const no_textconv_injected_flags: []const [:0]const u8 = &.{"--no-textconv"};

fn injectedFlagsForSubcommand(user_args: []const []const u8) ?InjectedFlags {
    var idx: usize = 0;
    while (idx < user_args.len) {
        switch (advanceGlobalFlag(user_args, idx)) {
            .zero_arg => idx += 1,
            .config_pair => |next_idx| idx = next_idx,
            .change_dir => |cd| idx = cd.next_idx,
            .info_only, .reject => return null,
            .subcommand => {
                const tok = user_args[idx];
                if (diff_family_subcommands.has(tok)) return .{ .subcmd_idx = idx, .flags = diff_family_injected_flags };
                if (std.mem.eql(u8, tok, "blame") or std.mem.eql(u8, tok, "grep")) return .{ .subcmd_idx = idx, .flags = no_textconv_injected_flags };
                return null;
            },
        }
    }
    return null;
}

fn buildScrubbedEnv(allocator: std.mem.Allocator, environ_map: *const std.process.Environ.Map, shim_dir: []const u8, canon_git_dir: []const u8, work_tree: []const u8, index_file: []const u8) !std.ArrayList([:0]u8) {
    var envp_z: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (envp_z.items) |item| allocator.free(item);
        envp_z.deinit(allocator);
    }
    var it = environ_map.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        if (std.mem.startsWith(u8, key, "GIT_") or std.mem.startsWith(u8, key, "METAFS_GIT_SHIM_") or
            std.mem.eql(u8, key, "PAGER") or std.mem.eql(u8, key, "MANPAGER") or std.mem.eql(u8, key, "BROWSER") or
            std.mem.eql(u8, key, "LESSOPEN") or std.mem.eql(u8, key, "LESSCLOSE")) continue;
        if (std.mem.eql(u8, key, "PATH") and shim_dir.len > 0) {
            const stripped = try git.runner.stripPathDir(allocator, kv.value_ptr.*, shim_dir);
            defer allocator.free(stripped);
            const pair = try std.fmt.allocPrintSentinel(allocator, "PATH={s}", .{stripped}, 0);
            errdefer allocator.free(pair);
            try envp_z.append(allocator, pair);
            continue;
        }
        const pair = try std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ key, kv.value_ptr.* }, 0);
        errdefer allocator.free(pair);
        try envp_z.append(allocator, pair);
    }
    const injected = [_]core.EnvEntry{
        .{ .key = "GIT_DIR", .value = canon_git_dir },     .{ .key = "GIT_WORK_TREE", .value = work_tree },
        .{ .key = "GIT_INDEX_FILE", .value = index_file }, .{ .key = "GIT_OPTIONAL_LOCKS", .value = "0" },
        .{ .key = "GIT_NO_LAZY_FETCH", .value = "1" },     .{ .key = "GIT_TERMINAL_PROMPT", .value = "0" },
    };
    for (injected) |e| {
        const pair = try std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ e.key, e.value }, 0);
        errdefer allocator.free(pair);
        try envp_z.append(allocator, pair);
    }
    return envp_z;
}

pub fn runExec(allocator: std.mem.Allocator, io: Io, environ_map: *const std.process.Environ.Map, cwd: []const u8, user_args: []const [:0]const u8, stderr: *Io.Writer) u8 {
    const mode = environ_map.get("METAFS_GIT_SHIM_MODE") orelse return writeBlocked(stderr, "missing METAFS_GIT_SHIM_MODE");
    if (!std.mem.eql(u8, mode, "readonly")) return writeBlocked(stderr, "unsupported METAFS_GIT_SHIM_MODE");

    const git_dir = environ_map.get("METAFS_GIT_SHIM_GIT_DIR") orelse "";
    const work_tree = environ_map.get("METAFS_GIT_SHIM_WORK_TREE") orelse "";
    const index_file = environ_map.get("METAFS_GIT_SHIM_INDEX_FILE") orelse "";
    const real_git = environ_map.get("METAFS_GIT_SHIM_REAL_GIT") orelse "";
    const shim_dir = environ_map.get("METAFS_GIT_SHIM_DIR") orelse "";
    if (git_dir.len == 0 or work_tree.len == 0 or index_file.len == 0 or real_git.len == 0) return writeBlocked(stderr, "incomplete METAFS_GIT_SHIM_* environment");
    if (verifyRoGitDirFiles(allocator, io, git_dir)) |reason| return writeBlocked(stderr, reason);

    const canon_git_dir = realPathOwned(allocator, io, git_dir) catch return writeBlocked(stderr, "ro-gitdir is missing or inaccessible");
    defer allocator.free(canon_git_dir);
    const cwd_canon = realPathOwned(allocator, io, cwd) catch return writeBlocked(stderr, "failed to canonicalize current working directory");
    defer allocator.free(cwd_canon);
    const wt_canon = realPathOwned(allocator, io, work_tree) catch return writeBlocked(stderr, "failed to canonicalize workspace work tree");
    defer allocator.free(wt_canon);
    if (!isPathInsideWorkTree(cwd_canon, wt_canon)) return writeBlocked(stderr, "current working directory is outside the active MetaFS workspace work tree");

    const canon_self_exe = resolveCanonSelfExe(allocator, io) catch return writeBlocked(stderr, "failed to resolve current metafs executable path");
    defer allocator.free(canon_self_exe);
    const canon_real_git = realPathOwned(allocator, io, real_git) catch return writeBlocked(stderr, "failed to resolve METAFS_GIT_SHIM_REAL_GIT");
    defer allocator.free(canon_real_git);
    if (std.mem.eql(u8, canon_real_git, canon_self_exe)) return writeBlocked(stderr, "METAFS_GIT_SHIM_REAL_GIT resolves to metafs itself");

    const slice_args = allocator.alloc([]const u8, user_args.len) catch return 127;
    defer allocator.free(slice_args);
    for (user_args, 0..) |a, i| slice_args[i] = a;

    switch (validateArgs(slice_args)) {
        .allow => {},
        .reject => |reason| return writeBlocked(stderr, reason),
    }
    switch (resolveAndValidateCPaths(allocator, io, slice_args, cwd_canon, wt_canon)) {
        .allow => {},
        .reject => |reason| return writeBlocked(stderr, reason),
    }

    var envp_z = buildScrubbedEnv(allocator, environ_map, shim_dir, canon_git_dir, work_tree, index_file) catch return 127;
    defer {
        for (envp_z.items) |item| allocator.free(item);
        envp_z.deinit(allocator);
    }
    const envp_ptrs = allocator.allocSentinel(?[*:0]const u8, envp_z.items.len, null) catch return 127;
    defer allocator.free(envp_ptrs);
    for (envp_z.items, 0..) |entry, i| envp_ptrs[i] = entry.ptr;

    const real_git_z = allocator.dupeZ(u8, real_git) catch return 127;
    defer allocator.free(real_git_z);

    var subcmd_split: usize = 0;
    while (subcmd_split < slice_args.len) {
        switch (advanceGlobalFlag(slice_args, subcmd_split)) {
            .zero_arg => subcmd_split += 1,
            .config_pair => |next_idx| subcmd_split = next_idx,
            .change_dir => |cd| subcmd_split = cd.next_idx,
            .info_only, .subcommand, .reject => break,
        }
    }

    const injected_plan = injectedFlagsForSubcommand(slice_args);
    const total_argv = 1 + pinned_readonly_args.len + user_args.len + (if (injected_plan) |p| p.flags.len else 0);
    const argv_ptrs = allocator.allocSentinel(?[*:0]const u8, total_argv, null) catch return 127;
    defer allocator.free(argv_ptrs);

    var out_i: usize = 0;
    argv_ptrs[out_i] = real_git_z.ptr;
    out_i += 1;
    for (user_args[0..subcmd_split]) |s| {
        argv_ptrs[out_i] = s.ptr;
        out_i += 1;
    }
    for (pinned_readonly_args) |s| {
        argv_ptrs[out_i] = s.ptr;
        out_i += 1;
    }
    if (injected_plan) |plan| {
        for (user_args[subcmd_split .. plan.subcmd_idx + 1]) |s| {
            argv_ptrs[out_i] = s.ptr;
            out_i += 1;
        }
        for (plan.flags) |flag| {
            argv_ptrs[out_i] = flag.ptr;
            out_i += 1;
        }
        for (user_args[plan.subcmd_idx + 1 ..]) |s| {
            argv_ptrs[out_i] = s.ptr;
            out_i += 1;
        }
    } else {
        for (user_args[subcmd_split..]) |s| {
            argv_ptrs[out_i] = s.ptr;
            out_i += 1;
        }
    }

    const rc = std.c.execve(real_git_z.ptr, argv_ptrs.ptr, envp_ptrs.ptr);
    stderr.print("metafs git-shim (readonly): failed to exec '{s}': {s}\n", .{ real_git, @tagName(std.c.errno(rc)) }) catch {};
    return 127;
}

// ---------------------------------------------------------------------------
// Declarative capability matrix & ro-gitdir barrier unit tests
// ---------------------------------------------------------------------------

test "git_shim readonly capability matrix (allowlist, dangerous-option denylist, global flags)" {
    const allow_cmds = [_][]const u8{
        "--version",
        "-h",
        "--no-pager --no-optional-locks status --short -b",
        "-p -C sub -c color.ui=false diff --stat HEAD",
        "-c core.quotepath=false log -n 5 --oneline --decorate",
        "show --stat HEAD",
        "rev-parse --show-toplevel --git-dir --git-common-dir HEAD",
        "ls-files -z",
        "ls-tree -r HEAD",
        "cat-file --filter=blob:none --batch-check",
        "for-each-ref refs/heads",
        "show-ref --heads",
        "grep -n -eFOO -neBAR --text src/main.zig",
        "blame -L 1,10 src/main.zig",
        "shortlog -sn HEAD",
        "describe --tags --always",
        "name-rev HEAD",
        "check-ignore -v zig-out",
        "check-attr -a src/main.zig",
        "merge-base HEAD HEAD",
        "rev-list --count HEAD",
        "diff-tree -r HEAD",
        "diff-index --cached HEAD",
        "diff-files",
        "var GIT_IDENT",
        "version",
        "branch --show-current",
        "branch --list -a",
    };
    const deny_cmds = [_][]const u8{
        "--version --help",              "commit -m x",             "add .",                         "stash",                         "checkout -- a.zig",          "switch main",                     "reset --hard",
        "restore a.zig",                 "clean -fdx",              "worktree list",                 "push origin main",              "pull",                       "merge HEAD",                      "rebase HEAD",
        "tag v1",                        "gc",                      "config --local user.name x",    "branch new-branch",             "branch -D main",             "branch --show-current extra",     "--git-dir=/tmp/g status",
        "--work-tree=/tmp/w status",     "--exec-path=/tmp status", "-c core.hooksPath=/tmp status", "-c diff.external=/bin/sh diff", "-c alias.status=!sh status", "-c user.name=evil status",        "diff --output=/tmp/evil",
        "diff -S -- --output=/tmp/evil", "log --out=/tmp/evil",     "diff --ext-diff",               "diff --textconv",               "blame --textc a.zig",        "cat-file --t HEAD:a.zig",         "cat-file --filters HEAD:a.zig",
        "diff --no-index a b",           "grep --no-ind a",         "grep -O sh a",                  "grep -nOsh a",                  "grep --op=sh a",             "grep --open-files-in-pager=sh a", "diff -O/etc/passwd",
        "describe --dirty",              "describe --broken",       "status -v",                     "status -sv",                    "status --verbose",           "status --help",                   "status --git-dir=/tmp/g",
        "rev-parse --git-dir=/tmp/g",
    };

    const gpa = std.testing.allocator;
    const splitArgs = struct {
        fn call(a: std.mem.Allocator, line: []const u8) ![][]const u8 {
            var list: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeScalar(u8, line, ' ');
            while (it.next()) |tok| try list.append(a, tok);
            return list.toOwnedSlice(a);
        }
    }.call;

    for (allow_cmds) |line| {
        const argv = try splitArgs(gpa, line);
        defer gpa.free(argv);
        try std.testing.expect(validateArgs(argv) == .allow);
    }
    for (deny_cmds) |line| {
        const argv = try splitArgs(gpa, line);
        defer gpa.free(argv);
        try std.testing.expect(validateArgs(argv) == .reject);
    }

    try std.testing.expectEqualStrings("--no-ext-diff", injectedFlagsForSubcommand(&.{ "-C", "sub", "diff", "HEAD" }).?.flags[0]);
    try std.testing.expectEqualStrings("--no-textconv", injectedFlagsForSubcommand(&.{ "grep", "needle" }).?.flags[0]);
    try std.testing.expect(injectedFlagsForSubcommand(&.{"status"}) == null);
}

test "ro-gitdir 0444 barrier, -C canonical containment, symlink rejection, and env scrubbing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(isPathInsideWorkTree("/tmp/work/sub", "/tmp/work"));
    try std.testing.expect(!isPathInsideWorkTree("/tmp/work-evil", "/tmp/work"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const node_dir = try Dir.path.join(gpa, &.{ root, "node1" });
    defer gpa.free(node_dir);
    const common_dir = try Dir.path.join(gpa, &.{ root, "repo.git" });
    defer gpa.free(common_dir);
    const wt = try Dir.path.join(gpa, &.{ node_dir, "work" });
    defer gpa.free(wt);
    const sub = try Dir.path.join(gpa, &.{ wt, "sub" });
    defer gpa.free(sub);
    const outside = try Dir.path.join(gpa, &.{ root, "outside" });
    defer gpa.free(outside);
    try Dir.cwd().createDirPath(io, sub);
    try Dir.cwd().createDirPath(io, common_dir);
    try Dir.cwd().createDirPath(io, outside);

    const sym_out = try Dir.path.join(gpa, &.{ wt, "sym-out" });
    defer gpa.free(sym_out);
    try Dir.cwd().symLink(io, outside, sym_out, .{});

    try std.testing.expect(resolveAndValidateCPaths(gpa, io, &.{ "-C", "sub", "-C", "..", "status" }, wt, wt) == .allow);
    try std.testing.expect(resolveAndValidateCPaths(gpa, io, &.{ "-C", "..", "status" }, wt, wt) == .reject);
    try std.testing.expect(resolveAndValidateCPaths(gpa, io, &.{ "-C", sym_out, "status" }, wt, wt) == .reject);

    try std.testing.expect(ensureRoGitDir(gpa, io, node_dir, "bad", common_dir) == .unavailable);
    const r1 = ensureRoGitDir(gpa, io, node_dir, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", common_dir);
    try std.testing.expect(r1 == .ok);
    defer gpa.free(r1.ok);
    const head_p = try Dir.path.join(gpa, &.{ r1.ok, "HEAD" });
    defer gpa.free(head_p);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), (try Dir.cwd().statFile(io, head_p, .{ .follow_symlinks = false })).permissions.toMode() & 0o777);

    const sym_ro = try Dir.path.join(gpa, &.{ root, "sym-ro" });
    defer gpa.free(sym_ro);
    try Dir.cwd().symLink(io, r1.ok, sym_ro, .{});
    var emap = std.process.Environ.Map.init(gpa);
    defer emap.deinit();
    try emap.put("METAFS_GIT_SHIM_MODE", "readonly");
    try emap.put("METAFS_GIT_SHIM_GIT_DIR", sym_ro);
    try emap.put("METAFS_GIT_SHIM_WORK_TREE", wt);
    try emap.put("METAFS_GIT_SHIM_INDEX_FILE", head_p);
    try emap.put("METAFS_GIT_SHIM_REAL_GIT", "/usr/bin/git");
    try emap.put("GIT_CONFIG_COUNT", "1");
    try emap.put("PAGER", "less");
    try emap.put("PATH", "/tmp/shim:/usr/bin:/bin");

    var err_buf: [512]u8 = undefined;
    var err_w: Io.Writer = .fixed(&err_buf);
    const status_argv = [_][:0]const u8{"status"};
    try std.testing.expectEqual(@as(u8, 126), runExec(gpa, io, &emap, wt, &status_argv, &err_w));

    var envp = try buildScrubbedEnv(gpa, &emap, "/tmp/shim", r1.ok, wt, head_p);
    defer {
        for (envp.items) |item| gpa.free(item);
        envp.deinit(gpa);
    }
    for (envp.items) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry, "GIT_CONFIG_COUNT="));
        try std.testing.expect(!std.mem.startsWith(u8, entry, "METAFS_GIT_SHIM_"));
        try std.testing.expect(!std.mem.startsWith(u8, entry, "PAGER="));
    }
}
