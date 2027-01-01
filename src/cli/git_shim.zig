//! Opt-in read-only `git` shim via multi-call `metafs` symlink (`$METAFS_HOME/shims/readonly/git`).
//! Keeps zero `.git` inside workspace `work/` trees, blocks mutating/escape git invocations with
//! exit code 126, scrubs ambient `GIT_*` / `METAFS_GIT_SHIM_*` vars before `execve`, and pins
//! read-only git config flags so node external `index` and host `.git` stay untouched.

const std = @import("std");
const core = @import("core");
const store = @import("store");
const git = @import("git");

const Io = std.Io;
const Dir = Io.Dir;

var shim_tmp_counter: std.atomic.Value(u64) = .init(0);

pub const RoGitDirStatus = union(enum) {
    /// Canonical absolute `ro-gitdir` path (caller frees).
    ok: []u8,
    /// Refresh failed, but valid previous `ro-gitdir/{HEAD,commondir}` remain on disk.
    stale: struct { code: []const u8, message: []const u8 },
    /// `ro-gitdir` could not be created/validated and no valid previous copy exists.
    unavailable: struct { code: []const u8, message: []const u8 },
};

fn realPathOwned(allocator: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    const z = try Dir.cwd().realPathFileAlloc(io, path, allocator);
    defer allocator.free(z);
    return try allocator.dupe(u8, z);
}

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

pub const ValidationResult = union(enum) {
    allow,
    reject: []const u8,
};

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

fn trimSingleTrailingNewline(bytes: []const u8) []const u8 {
    if (bytes.len > 0 and bytes[bytes.len - 1] == '\n') return bytes[0 .. bytes.len - 1];
    return bytes;
}

fn hasNoControlNewlineOrNul(s: []const u8) bool {
    for (s) |ch| {
        if (ch == 0 or ch == '\n' or ch == '\r') return false;
    }
    return true;
}

/// Validates that `ro_git_dir` itself is a real directory (not a symlink) and that
/// `ro_git_dir/HEAD` and `ro_git_dir/commondir` exist as readable regular files
/// (never symlinks) containing a 40-hex commit SHA and an absolute path.
/// Returns `null` when valid, or a static reason string on failure.
fn verifyRoGitDirFiles(allocator: std.mem.Allocator, io: Io, ro_git_dir: []const u8) ?[]const u8 {
    const ro_dir_trimmed = trimTrailingSlashesExceptRoot(ro_git_dir);
    const dir_st = Dir.cwd().statFile(io, ro_dir_trimmed, .{ .follow_symlinks = false }) catch {
        return "ro-gitdir directory is missing or inaccessible";
    };
    if (dir_st.kind != .directory) {
        return "ro-gitdir path is not a directory";
    }

    const head_path = Dir.path.join(allocator, &.{ ro_git_dir, "HEAD" }) catch return "out of memory validating ro-gitdir/HEAD";
    defer allocator.free(head_path);
    const head_st = Dir.cwd().statFile(io, head_path, .{ .follow_symlinks = false }) catch {
        return "ro-gitdir/HEAD is missing";
    };
    if (head_st.kind != .file) {
        return "ro-gitdir/HEAD is not a regular file";
    }
    const head_bytes = Dir.cwd().readFileAlloc(io, head_path, allocator, .limited(128)) catch {
        return "ro-gitdir/HEAD is unreadable";
    };
    defer allocator.free(head_bytes);
    const head_sha = trimSingleTrailingNewline(head_bytes);
    if (!core.isFullHexSha(head_sha)) {
        return "ro-gitdir/HEAD does not contain a valid 40-hex commit SHA";
    }

    const common_path = Dir.path.join(allocator, &.{ ro_git_dir, "commondir" }) catch return "out of memory validating ro-gitdir/commondir";
    defer allocator.free(common_path);
    const common_st = Dir.cwd().statFile(io, common_path, .{ .follow_symlinks = false }) catch {
        return "ro-gitdir/commondir is missing";
    };
    if (common_st.kind != .file) {
        return "ro-gitdir/commondir is not a regular file";
    }
    const common_bytes = Dir.cwd().readFileAlloc(io, common_path, allocator, .limited(Dir.max_path_bytes + 2)) catch {
        return "ro-gitdir/commondir is unreadable";
    };
    defer allocator.free(common_bytes);
    const common_val = trimSingleTrailingNewline(common_bytes);
    if (common_val.len == 0 or !Dir.path.isAbsolute(common_val) or !hasNoControlNewlineOrNul(common_val)) {
        return "ro-gitdir/commondir does not contain a valid absolute path";
    }
    return null;
}

fn fileMatchesContentAndMode0444(
    allocator: std.mem.Allocator,
    io: Io,
    path: []const u8,
    expected: []const u8,
) bool {
    const st = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    if (st.kind != .file) return false;
    if ((st.permissions.toMode() & 0o777) != 0o444) return false;
    if (st.size != expected.len) return false;
    const actual = Dir.cwd().readFileAlloc(io, path, allocator, .limited(expected.len + 1)) catch return false;
    defer allocator.free(actual);
    return std.mem.eql(u8, actual, expected);
}

fn writeAtomicReadOnlyFile(
    allocator: std.mem.Allocator,
    io: Io,
    dir_path: []const u8,
    file_name: []const u8,
    contents: []const u8,
) !void {
    const pid = std.c.getpid();
    const seq = shim_tmp_counter.fetchAdd(1, .monotonic);
    const tmp_name = try std.fmt.allocPrint(allocator, ".{s}.tmp.{d}.{d}", .{ file_name, pid, seq });
    defer allocator.free(tmp_name);
    const tmp_path = try Dir.path.join(allocator, &.{ dir_path, tmp_name });
    defer allocator.free(tmp_path);
    const final_path = try Dir.path.join(allocator, &.{ dir_path, file_name });
    defer allocator.free(final_path);

    var f = try Dir.cwd().createFile(io, tmp_path, .{ .truncate = true, .permissions = .fromMode(0o600) });
    errdefer Dir.cwd().deleteFile(io, tmp_path) catch {};
    {
        defer f.close(io);
        try f.writeStreamingAll(io, contents);
        try f.setPermissions(io, .fromMode(0o444));
    }
    try Dir.renameAbsolute(tmp_path, final_path, io);
}

fn roGitDirFailStatus(allocator: std.mem.Allocator, io: Io, ro_dir_path: []const u8, msg: []const u8) RoGitDirStatus {
    if (verifyRoGitDirFiles(allocator, io, ro_dir_path) == null) {
        return .{ .stale = .{ .code = "RO_GITDIR_STALE", .message = msg } };
    }
    return .{ .unavailable = .{ .code = "RO_GITDIR_UNAVAILABLE", .message = msg } };
}

/// Atomically maintains `<node_dir>/ro-gitdir/` (mode `0755`) containing read-only
/// (`0444`) `HEAD` (`<40-hex>\n`) and `commondir` (`<canonical common_git_dir>\n`).
/// Never fails the caller; returns `.stale` when a valid previous copy remains on disk,
/// or `.unavailable` otherwise.
pub fn ensureRoGitDir(
    allocator: std.mem.Allocator,
    io: Io,
    node_dir: []const u8,
    cursor_commit_sha: []const u8,
    common_git_dir: []const u8,
) RoGitDirStatus {
    if (!core.isFullHexSha(cursor_commit_sha)) {
        return .{ .unavailable = .{
            .code = "RO_GITDIR_UNAVAILABLE",
            .message = "cursor commit SHA is not a valid 40-char lowercase hex SHA",
        } };
    }

    const ro_dir_path = Dir.path.join(allocator, &.{ node_dir, "ro-gitdir" }) catch {
        return .{ .unavailable = .{ .code = "RO_GITDIR_UNAVAILABLE", .message = "out of memory constructing ro-gitdir path" } };
    };
    defer allocator.free(ro_dir_path);

    if (common_git_dir.len == 0 or !Dir.path.isAbsolute(common_git_dir) or !hasNoControlNewlineOrNul(common_git_dir)) {
        return roGitDirFailStatus(allocator, io, ro_dir_path, "common git dir path is empty, relative, or invalid");
    }

    const canon_common = realPathOwned(allocator, io, common_git_dir) catch {
        return roGitDirFailStatus(allocator, io, ro_dir_path, "failed to canonicalize common git dir path");
    };
    defer allocator.free(canon_common);
    if (!hasNoControlNewlineOrNul(canon_common)) {
        return roGitDirFailStatus(allocator, io, ro_dir_path, "canonical common git dir contains invalid control characters");
    }

    const ro_dir_trimmed = trimTrailingSlashesExceptRoot(ro_dir_path);
    if (Dir.cwd().statFile(io, ro_dir_trimmed, .{ .follow_symlinks = false })) |st| {
        if (st.kind != .directory) {
            return .{ .unavailable = .{
                .code = "RO_GITDIR_UNAVAILABLE",
                .message = "ro-gitdir path is not a directory",
            } };
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return roGitDirFailStatus(allocator, io, ro_dir_path, "failed to stat ro-gitdir directory"),
    }

    Dir.cwd().createDirPath(io, ro_dir_path) catch {
        return roGitDirFailStatus(allocator, io, ro_dir_path, "failed to create ro-gitdir directory");
    };
    const post_dir_st = Dir.cwd().statFile(io, ro_dir_trimmed, .{ .follow_symlinks = false }) catch {
        return roGitDirFailStatus(allocator, io, ro_dir_path, "failed to stat ro-gitdir directory");
    };
    if (post_dir_st.kind != .directory) {
        return .{ .unavailable = .{
            .code = "RO_GITDIR_UNAVAILABLE",
            .message = "ro-gitdir path is not a directory",
        } };
    }
    const canon_ro_dir = realPathOwned(allocator, io, ro_dir_path) catch {
        return roGitDirFailStatus(allocator, io, ro_dir_path, "failed to canonicalize ro-gitdir directory");
    };
    errdefer allocator.free(canon_ro_dir);

    // `.iterate = true` avoids Zig 0.16 opening with O_PATH on Linux, which makes fchmod() fail with EBADF.
    var d = Dir.cwd().openDir(io, canon_ro_dir, .{ .iterate = true, .follow_symlinks = false }) catch {
        allocator.free(canon_ro_dir);
        return roGitDirFailStatus(allocator, io, ro_dir_path, "failed to open ro-gitdir directory");
    };
    d.setPermissions(io, .fromMode(0o755)) catch {
        d.close(io);
        allocator.free(canon_ro_dir);
        return roGitDirFailStatus(allocator, io, ro_dir_path, "failed to set ro-gitdir directory mode 0755");
    };
    d.close(io);

    const head_expected = std.fmt.allocPrint(allocator, "{s}\n", .{cursor_commit_sha}) catch {
        allocator.free(canon_ro_dir);
        return roGitDirFailStatus(allocator, io, ro_dir_path, "out of memory formatting ro-gitdir/HEAD");
    };
    defer allocator.free(head_expected);

    const common_expected = std.fmt.allocPrint(allocator, "{s}\n", .{canon_common}) catch {
        allocator.free(canon_ro_dir);
        return roGitDirFailStatus(allocator, io, ro_dir_path, "out of memory formatting ro-gitdir/commondir");
    };
    defer allocator.free(common_expected);

    const head_path = Dir.path.join(allocator, &.{ canon_ro_dir, "HEAD" }) catch {
        allocator.free(canon_ro_dir);
        return roGitDirFailStatus(allocator, io, ro_dir_path, "out of memory constructing ro-gitdir/HEAD path");
    };
    defer allocator.free(head_path);

    const common_path = Dir.path.join(allocator, &.{ canon_ro_dir, "commondir" }) catch {
        allocator.free(canon_ro_dir);
        return roGitDirFailStatus(allocator, io, ro_dir_path, "out of memory constructing ro-gitdir/commondir path");
    };
    defer allocator.free(common_path);

    if (!fileMatchesContentAndMode0444(allocator, io, head_path, head_expected)) {
        writeAtomicReadOnlyFile(allocator, io, canon_ro_dir, "HEAD", head_expected) catch {
            allocator.free(canon_ro_dir);
            return roGitDirFailStatus(allocator, io, ro_dir_path, "failed to atomically write ro-gitdir/HEAD");
        };
    }

    if (!fileMatchesContentAndMode0444(allocator, io, common_path, common_expected)) {
        writeAtomicReadOnlyFile(allocator, io, canon_ro_dir, "commondir", common_expected) catch {
            allocator.free(canon_ro_dir);
            return roGitDirFailStatus(allocator, io, ro_dir_path, "failed to atomically write ro-gitdir/commondir");
        };
    }

    return .{ .ok = canon_ro_dir };
}

/// Ensures `$METAFS_HOME/shims/readonly/git` exists as a symlink to the canonical
/// current `metafs` executable. Returns the allocated `shim_dir` path.
pub fn ensureReadonlyGitShim(
    allocator: std.mem.Allocator,
    io: Io,
    metafs_home: []const u8,
) ![]u8 {
    const canon_self_exe = try resolveCanonSelfExe(allocator, io);
    defer allocator.free(canon_self_exe);

    const shim_dir = try Dir.path.join(allocator, &.{ metafs_home, "shims", "readonly" });
    errdefer allocator.free(shim_dir);
    try Dir.cwd().createDirPath(io, shim_dir);

    const git_link = try Dir.path.join(allocator, &.{ shim_dir, "git" });
    defer allocator.free(git_link);

    var link_buf: [Dir.max_path_bytes]u8 = undefined;
    if (Dir.cwd().readLink(io, git_link, &link_buf)) |n| {
        if (std.mem.eql(u8, link_buf[0..n], canon_self_exe)) {
            return shim_dir;
        }
    } else |_| {}

    const pid = std.c.getpid();
    const seq = shim_tmp_counter.fetchAdd(1, .monotonic);
    const tmp_name = try std.fmt.allocPrint(allocator, ".git.tmp.{d}.{d}", .{ pid, seq });
    defer allocator.free(tmp_name);
    const tmp_link = try Dir.path.join(allocator, &.{ shim_dir, tmp_name });
    defer allocator.free(tmp_link);

    try Dir.cwd().symLink(io, canon_self_exe, tmp_link, .{});
    errdefer Dir.cwd().deleteFile(io, tmp_link) catch {};
    try Dir.rename(Dir.cwd(), tmp_link, Dir.cwd(), git_link, io);

    return shim_dir;
}

/// Finds the real `git` executable in `PATH`, skipping empty segments, `shim_dir`
/// (exact or canonical), non-absolute segments, and any binary resolving to `canon_self_exe`.
pub fn resolveRealGitPath(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    shim_dir: []const u8,
    canon_self_exe: []const u8,
) ![]u8 {
    const path_env = environ_map.get("PATH") orelse return error.GitNotFound;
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

        const cand = try Dir.path.join(allocator, &.{ dir, "git" });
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
    return error.GitNotFound;
}

/// Ensures the readonly shim symlink exists, resolves real `git`, and returns the
/// env entries to inject into `metafs env` / `metafs exec`. Never emits `GIT_DIR`,
/// `GIT_WORK_TREE`, or `GIT_INDEX_FILE`, and never falls back to `repo.git_dir_path`.
pub fn prepareReadonlyEnv(
    allocator: std.mem.Allocator,
    io: Io,
    metafs_home: []const u8,
    environ_map: *const std.process.Environ.Map,
    repo: *const store.RepoRecord,
    ws: *const store.WorkspaceRecord,
    ro_git_dir: []const u8,
) !ReadonlyEnvPlan {
    _ = repo;
    return prepareReadonlyEnvForPaths(
        allocator,
        io,
        metafs_home,
        environ_map,
        ws.work_path,
        ws.index_path,
        ro_git_dir,
        ws.node_id,
        ws.name,
    );
}

/// Ensures the readonly shim symlink exists, resolves real `git`, and returns the
/// env entries to inject for any workspace or host-staging tree backed by a
/// verified `ro-gitdir` and isolated `index_path`. Never emits `GIT_DIR`,
/// `GIT_WORK_TREE`, or `GIT_INDEX_FILE`, and never falls back to `repo.git_dir_path`.
pub fn prepareReadonlyEnvForPaths(
    allocator: std.mem.Allocator,
    io: Io,
    metafs_home: []const u8,
    environ_map: *const std.process.Environ.Map,
    work_path: []const u8,
    index_path: []const u8,
    ro_git_dir: []const u8,
    node_id: []const u8,
    ws_name: []const u8,
) !ReadonlyEnvPlan {
    if (index_path.len == 0) return error.MissingIndex;
    if (ro_git_dir.len == 0 or !Dir.path.isAbsolute(ro_git_dir)) return error.MissingRoGitDir;

    if (verifyRoGitDirFiles(allocator, io, ro_git_dir) != null) {
        return error.MissingRoGitDir;
    }
    const canon_ro_git_dir = realPathOwned(allocator, io, ro_git_dir) catch return error.MissingRoGitDir;
    defer allocator.free(canon_ro_git_dir);
    try core.rv.require(Dir.path.isAbsolute(canon_ro_git_dir), "git_shim_ro_gitdir_abs");

    const shim_dir = try ensureReadonlyGitShim(allocator, io, metafs_home);
    errdefer allocator.free(shim_dir);

    return finishReadonlyEnvPlan(
        allocator,
        io,
        environ_map,
        shim_dir,
        canon_ro_git_dir,
        work_path,
        index_path,
        node_id,
        ws_name,
    );
}

/// Pure read-only preview of `prepareReadonlyEnv` for `metafs env --git-shim=readonly --dry-run`.
/// Performs ZERO disk writes (does not create `ro-gitdir` or `shims/readonly/git`).
pub fn planReadonlyEnvDryRun(
    allocator: std.mem.Allocator,
    io: Io,
    metafs_home: []const u8,
    environ_map: *const std.process.Environ.Map,
    ws: *const store.WorkspaceRecord,
    ro_git_dir: []const u8,
) !ReadonlyEnvPlan {
    if (ws.index_path.len == 0) return error.MissingIndex;
    if (ro_git_dir.len == 0 or !Dir.path.isAbsolute(ro_git_dir)) return error.MissingRoGitDir;

    const ro_owned = realPathOwned(allocator, io, ro_git_dir) catch try allocator.dupe(u8, ro_git_dir);
    defer allocator.free(ro_owned);
    const shim_dir = try Dir.path.join(allocator, &.{ metafs_home, "shims", "readonly" });
    errdefer allocator.free(shim_dir);

    return finishReadonlyEnvPlan(
        allocator,
        io,
        environ_map,
        shim_dir,
        ro_owned,
        ws.work_path,
        ws.index_path,
        ws.node_id,
        ws.name,
    );
}

fn finishReadonlyEnvPlan(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    shim_dir: []u8,
    ro_git_dir: []const u8,
    work_path: []const u8,
    index_path: []const u8,
    node_id: []const u8,
    ws_name: []const u8,
) !ReadonlyEnvPlan {
    const canon_self_exe = try resolveCanonSelfExe(allocator, io);
    defer allocator.free(canon_self_exe);

    const real_git = try resolveRealGitPath(allocator, io, environ_map, shim_dir, canon_self_exe);
    errdefer allocator.free(real_git);

    const existing_path = environ_map.get("PATH") orelse "";
    const cleaned_path = try git.runner.stripPathDir(allocator, existing_path, shim_dir);
    defer allocator.free(cleaned_path);

    const new_path = if (cleaned_path.len > 0)
        try std.fmt.allocPrint(allocator, "{s}:{s}", .{ shim_dir, cleaned_path })
    else
        try allocator.dupe(u8, shim_dir);
    errdefer allocator.free(new_path);

    const owned_values = try allocator.alloc([]u8, 9);
    var filled: usize = 0;
    errdefer {
        for (owned_values[0..filled]) |v| allocator.free(v);
        allocator.free(owned_values);
    }

    owned_values[0] = new_path;
    filled = 1;
    owned_values[1] = try allocator.dupe(u8, "readonly");
    filled = 2;
    owned_values[2] = try allocator.dupe(u8, shim_dir);
    filled = 3;
    owned_values[3] = try allocator.dupe(u8, ro_git_dir);
    filled = 4;
    owned_values[4] = try allocator.dupe(u8, work_path);
    filled = 5;
    owned_values[5] = try allocator.dupe(u8, index_path);
    filled = 6;
    owned_values[6] = try allocator.dupe(u8, real_git);
    filled = 7;
    owned_values[7] = try allocator.dupe(u8, node_id);
    filled = 8;
    owned_values[8] = try allocator.dupe(u8, ws_name);
    filled = 9;

    const entries = try allocator.alloc(core.EnvEntry, 9);
    entries[0] = .{ .key = "PATH", .value = owned_values[0] };
    entries[1] = .{ .key = "METAFS_GIT_SHIM_MODE", .value = owned_values[1] };
    entries[2] = .{ .key = "METAFS_GIT_SHIM_DIR", .value = owned_values[2] };
    entries[3] = .{ .key = "METAFS_GIT_SHIM_GIT_DIR", .value = owned_values[3] };
    entries[4] = .{ .key = "METAFS_GIT_SHIM_WORK_TREE", .value = owned_values[4] };
    entries[5] = .{ .key = "METAFS_GIT_SHIM_INDEX_FILE", .value = owned_values[5] };
    entries[6] = .{ .key = "METAFS_GIT_SHIM_REAL_GIT", .value = owned_values[6] };
    entries[7] = .{ .key = "METAFS_GIT_SHIM_NODE_ID", .value = owned_values[7] };
    entries[8] = .{ .key = "METAFS_GIT_SHIM_WS_NAME", .value = owned_values[8] };

    return .{
        .entries = entries,
        .shim_dir = shim_dir,
        .real_git = real_git,
        .owned_values = owned_values,
    };
}

fn trimTrailingSlashesExceptRoot(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') : (end -= 1) {}
    return p[0..end];
}

/// Returns true iff canonical `cwd_canon` equals `wt_canon` or sits strictly underneath it
/// on a `/` directory boundary (`/tmp/work-evil` does NOT match `/tmp/work`).
pub fn isPathInsideWorkTree(cwd_canon: []const u8, wt_canon: []const u8) bool {
    if (cwd_canon.len == 0 or wt_canon.len == 0) return false;
    const cwd_trim = trimTrailingSlashesExceptRoot(cwd_canon);
    const wt_trim = trimTrailingSlashesExceptRoot(wt_canon);
    if (std.mem.eql(u8, wt_trim, "/")) {
        return cwd_trim[0] == '/';
    }
    if (std.mem.eql(u8, cwd_trim, wt_trim)) return true;
    return cwd_trim.len > wt_trim.len and
        std.mem.startsWith(u8, cwd_trim, wt_trim) and
        cwd_trim[wt_trim.len] == '/';
}

fn isAllowedZeroArgGlobalFlag(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "--no-pager") or
        std.mem.eql(u8, tok, "-P") or
        std.mem.eql(u8, tok, "--no-optional-locks") or
        std.mem.eql(u8, tok, "--no-replace-objects") or
        std.mem.eql(u8, tok, "--literal-pathspecs") or
        std.mem.eql(u8, tok, "--glob-pathspecs") or
        std.mem.eql(u8, tok, "--noglob-pathspecs") or
        std.mem.eql(u8, tok, "--icase-pathspecs");
}

fn isInfoOnlyGlobalFlag(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "--version") or
        std.mem.eql(u8, tok, "-v") or
        std.mem.eql(u8, tok, "--help") or
        std.mem.eql(u8, tok, "-h");
}

fn isPureReadonlySubcommand(subcmd: []const u8) bool {
    return std.mem.eql(u8, subcmd, "rev-parse") or
        std.mem.eql(u8, subcmd, "ls-files") or
        std.mem.eql(u8, subcmd, "merge-base") or
        std.mem.eql(u8, subcmd, "ls-tree") or
        std.mem.eql(u8, subcmd, "show-ref") or
        std.mem.eql(u8, subcmd, "for-each-ref") or
        std.mem.eql(u8, subcmd, "check-ignore");
}

fn isShortClusterOf(tok: []const u8, allowed_chars: []const u8) bool {
    if (tok.len < 2 or tok[0] != '-' or tok[1] == '-') return false;
    for (tok[1..]) |ch| {
        if (std.mem.indexOfScalar(u8, allowed_chars, ch) == null) return false;
    }
    return true;
}

fn isAllowedBranchZeroArgFlag(tok: []const u8) bool {
    if (isShortClusterOf(tok, "arviq")) return true;
    return std.mem.eql(u8, tok, "--show-current") or
        std.mem.eql(u8, tok, "--list") or
        std.mem.eql(u8, tok, "--all") or
        std.mem.eql(u8, tok, "--remotes") or
        std.mem.eql(u8, tok, "--verbose") or
        std.mem.eql(u8, tok, "--no-color") or
        std.mem.eql(u8, tok, "--color") or
        std.mem.eql(u8, tok, "--no-abbrev") or
        std.mem.eql(u8, tok, "--abbrev") or
        std.mem.eql(u8, tok, "--no-column") or
        std.mem.eql(u8, tok, "--column") or
        std.mem.eql(u8, tok, "--ignore-case") or
        std.mem.eql(u8, tok, "--quiet") or
        std.mem.eql(u8, tok, "--merged") or
        std.mem.eql(u8, tok, "--no-merged");
}

fn isAllowedBranchEqFlag(tok: []const u8) bool {
    return std.mem.startsWith(u8, tok, "--format=") or
        std.mem.startsWith(u8, tok, "--sort=") or
        std.mem.startsWith(u8, tok, "--color=") or
        std.mem.startsWith(u8, tok, "--abbrev=") or
        std.mem.startsWith(u8, tok, "--column=") or
        std.mem.startsWith(u8, tok, "--contains=") or
        std.mem.startsWith(u8, tok, "--no-contains=") or
        std.mem.startsWith(u8, tok, "--points-at=") or
        std.mem.startsWith(u8, tok, "--merged=") or
        std.mem.startsWith(u8, tok, "--no-merged=");
}

fn isAllowedBranchValueFlag(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "--format") or
        std.mem.eql(u8, tok, "--sort") or
        std.mem.eql(u8, tok, "--contains") or
        std.mem.eql(u8, tok, "--no-contains") or
        std.mem.eql(u8, tok, "--points-at");
}

fn validateBranchArgs(rest: []const []const u8) ValidationResult {
    var saw_list = false;
    var saw_positional_or_dd = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const tok = rest[i];
        if (std.mem.eql(u8, tok, "--")) {
            saw_positional_or_dd = true;
            break;
        }
        if (std.mem.startsWith(u8, tok, "-")) {
            if (isHelpLongFlag(tok)) {
                return .{ .reject = "`--help` on git subcommands is blocked in readonly mode (use `-h` for inline usage)" };
            }
            if (isOutputFlag(tok)) {
                return .{ .reject = "`--output` is blocked in readonly git shim mode" };
            }
            if (isAllowedBranchZeroArgFlag(tok)) {
                if (std.mem.eql(u8, tok, "--list")) saw_list = true;
                continue;
            }
            if (isAllowedBranchEqFlag(tok)) continue;
            if (isAllowedBranchValueFlag(tok)) {
                if (i + 1 >= rest.len) {
                    return .{ .reject = "missing value for read-only git branch option" };
                }
                i += 1;
                continue;
            }
            return .{ .reject = "mutating or unsupported `git branch` flag is blocked in readonly mode (use `git branch --list`, `git branch -a/-r/-v`, or `metafs export <ws> --branch metafs/<name> -m <msg>`)" };
        }
        saw_positional_or_dd = true;
    }
    if (saw_positional_or_dd and !saw_list) {
        return .{ .reject = "positional arguments (and `--`) to `git branch` create branches unless `--list` is passed; use `git branch --list <pattern>` or `metafs export <ws> --branch metafs/<name> -m <msg>`" };
    }
    return .allow;
}

fn longOptName(tok: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, tok, "--") or tok.len <= 2) return null;
    return if (std.mem.indexOfScalar(u8, tok, '=')) |eq| tok[0..eq] else tok;
}

/// Returns true iff `tok` is a long option (`--...` or `--...=...`) whose option name
/// is a prefix of `full_opt` with length >= `min_prefix_len`. Defends against Git
/// `parse-options` unambiguous long-option abbreviation bypasses (e.g. `--op=sh`, `--t`).
fn isLongOptPrefix(tok: []const u8, full_opt: []const u8, min_prefix_len: usize) bool {
    const name = longOptName(tok) orelse return false;
    return name.len >= min_prefix_len and
        name.len <= full_opt.len and
        std.mem.startsWith(u8, full_opt, name);
}

fn isOutputFlag(tok: []const u8) bool {
    return isLongOptPrefix(tok, "--output", "--o".len);
}

fn isHelpLongFlag(tok: []const u8) bool {
    return isLongOptPrefix(tok, "--help", "--h".len);
}

fn isExtDiffFlag(tok: []const u8) bool {
    return isLongOptPrefix(tok, "--ext-diff", "--ext".len);
}

fn isTextconvFlag(tok: []const u8, min_prefix_len: usize) bool {
    return isLongOptPrefix(tok, "--textconv", min_prefix_len);
}

fn isNoIndexFlag(tok: []const u8) bool {
    return isLongOptPrefix(tok, "--no-index", "--no-ind".len);
}

fn isGrepValueShortFlag(ch: u8) bool {
    return ch == 'e' or ch == 'f' or ch == 'C' or ch == 'B' or ch == 'A' or ch == 'm';
}

fn isGrepKnownZeroArgShortChar(ch: u8) bool {
    return (ch >= '0' and ch <= '9') or switch (ch) {
        'v', 'i', 'w', 'a', 'I', 'r', 'E', 'G', 'F', 'P', 'n', 'h', 'H', 'l', 'L', 'z', 'o', 'c', 'p', 'W', 'q' => true,
        else => false,
    };
}

fn isGrepValueLongFlag(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "--max-depth") or
        std.mem.eql(u8, tok, "--threads") or
        std.mem.eql(u8, tok, "--context") or
        std.mem.eql(u8, tok, "--before-context") or
        std.mem.eql(u8, tok, "--after-context") or
        std.mem.eql(u8, tok, "--max-count");
}

fn isGrepKnownZeroArgLongFlag(tok: []const u8) bool {
    const base = if (std.mem.startsWith(u8, tok, "--no-")) tok["--no-".len..] else if (std.mem.startsWith(u8, tok, "--")) tok[2..] else return false;
    return std.mem.eql(u8, base, "cached") or
        std.mem.eql(u8, base, "index") or
        std.mem.eql(u8, base, "untracked") or
        std.mem.eql(u8, base, "exclude-standard") or
        std.mem.eql(u8, base, "recurse-submodules") or
        std.mem.eql(u8, base, "invert-match") or
        std.mem.eql(u8, base, "ignore-case") or
        std.mem.eql(u8, base, "word-regexp") or
        std.mem.eql(u8, base, "text") or
        std.mem.eql(u8, base, "recursive") or
        std.mem.eql(u8, base, "extended-regexp") or
        std.mem.eql(u8, base, "basic-regexp") or
        std.mem.eql(u8, base, "fixed-strings") or
        std.mem.eql(u8, base, "perl-regexp") or
        std.mem.eql(u8, base, "line-number") or
        std.mem.eql(u8, base, "column") or
        std.mem.eql(u8, base, "full-name") or
        std.mem.eql(u8, base, "files-with-matches") or
        std.mem.eql(u8, base, "name-only") or
        std.mem.eql(u8, base, "files-without-match") or
        std.mem.eql(u8, base, "null") or
        std.mem.eql(u8, base, "only-matching") or
        std.mem.eql(u8, base, "count") or
        std.mem.eql(u8, base, "color") or
        std.mem.eql(u8, base, "break") or
        std.mem.eql(u8, base, "heading") or
        std.mem.eql(u8, base, "show-function") or
        std.mem.eql(u8, base, "function-context") or
        std.mem.eql(u8, base, "and") or
        std.mem.eql(u8, base, "or") or
        std.mem.eql(u8, base, "not") or
        std.mem.eql(u8, base, "quiet") or
        std.mem.eql(u8, base, "all-match");
}

fn validateGrepArgs(rest: []const []const u8) ValidationResult {
    var prev_was_unknown_flag = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const tok = rest[i];
        if (std.mem.eql(u8, tok, "--")) {
            if (!prev_was_unknown_flag) break;
            prev_was_unknown_flag = false;
            continue;
        }
        if (!std.mem.startsWith(u8, tok, "-") or std.mem.eql(u8, tok, "-")) {
            prev_was_unknown_flag = false;
            continue;
        }
        if (isHelpLongFlag(tok)) {
            return .{ .reject = "`--help` on git subcommands is blocked in readonly mode (use `-h` for inline usage)" };
        }
        if (isOutputFlag(tok)) {
            return .{ .reject = "`--output` is blocked in readonly git shim mode" };
        }
        if (isLongOptPrefix(tok, "--open-files-in-pager", "--op".len)) {
            return .{ .reject = "`git grep -O/--open-files-in-pager` is blocked in readonly git shim mode (pass patterns via `git grep -e <pattern>`)" };
        }
        if (isNoIndexFlag(tok)) {
            return .{ .reject = "`git grep --no-index` is blocked in readonly git shim mode (pass patterns via `git grep -e <pattern>`)" };
        }
        if (isTextconvFlag(tok, "--textc".len)) {
            return .{ .reject = "`git grep --textconv` is blocked in readonly git shim mode (pass patterns via `git grep -e <pattern>`)" };
        }
        if (isGrepValueLongFlag(tok)) {
            if (i + 1 < rest.len) i += 1;
            prev_was_unknown_flag = false;
            continue;
        }
        if (tok.len >= 2 and tok[0] == '-' and tok[1] != '-') {
            var all_known = true;
            var j: usize = 1;
            while (j < tok.len) : (j += 1) {
                const ch = tok[j];
                if (ch == 'O') {
                    return .{ .reject = "`git grep -O/--open-files-in-pager` is blocked in readonly git shim mode (pass patterns via `git grep -e <pattern>`)" };
                }
                if (isGrepValueShortFlag(ch)) {
                    if (j + 1 == tok.len and i + 1 < rest.len) {
                        i += 1;
                    }
                    break;
                }
                if (!isGrepKnownZeroArgShortChar(ch)) all_known = false;
            }
            prev_was_unknown_flag = !all_known;
            continue;
        }
        if (std.mem.indexOfScalar(u8, tok, '=') != null or isGrepKnownZeroArgLongFlag(tok)) {
            prev_was_unknown_flag = false;
        } else {
            prev_was_unknown_flag = true;
        }
    }
    return .allow;
}

fn isDiffRevFamilySeparateValueFlag(subcmd: []const u8, tok: []const u8) bool {
    if (std.mem.eql(u8, tok, "-S") or
        std.mem.eql(u8, tok, "-G") or
        std.mem.eql(u8, tok, "-O") or
        std.mem.eql(u8, tok, "-l") or
        std.mem.eql(u8, tok, "--grep") or
        std.mem.eql(u8, tok, "--author") or
        std.mem.eql(u8, tok, "--date") or
        std.mem.eql(u8, tok, "--glob") or
        std.mem.eql(u8, tok, "--exclude") or
        std.mem.eql(u8, tok, "--max-count") or
        std.mem.eql(u8, tok, "--skip") or
        std.mem.eql(u8, tok, "--since") or
        std.mem.eql(u8, tok, "--after") or
        std.mem.eql(u8, tok, "--until") or
        std.mem.eql(u8, tok, "--before") or
        std.mem.eql(u8, tok, "--encoding") or
        std.mem.eql(u8, tok, "--inter-hunk-context") or
        std.mem.eql(u8, tok, "--find-object") or
        std.mem.eql(u8, tok, "--src-prefix") or
        std.mem.eql(u8, tok, "--dst-prefix") or
        std.mem.eql(u8, tok, "--line-prefix") or
        std.mem.eql(u8, tok, "--word-diff-regex") or
        std.mem.eql(u8, tok, "--anchored") or
        std.mem.eql(u8, tok, "--diff-filter"))
    {
        return true;
    }
    // Note: in `git shortlog`, `-c/--committer` and `-n/--numbered` are zero-arg flags!
    if (!std.mem.eql(u8, subcmd, "shortlog")) {
        if (std.mem.eql(u8, tok, "-n") or std.mem.eql(u8, tok, "--committer")) return true;
    }
    if (std.mem.eql(u8, subcmd, "log") or std.mem.eql(u8, subcmd, "show")) {
        if (std.mem.eql(u8, tok, "-L") or
            std.mem.eql(u8, tok, "--decorate-refs") or
            std.mem.eql(u8, tok, "--decorate-refs-exclude"))
        {
            return true;
        }
    }
    if (std.mem.eql(u8, subcmd, "shortlog")) {
        if (std.mem.eql(u8, tok, "--group")) return true;
    }
    return false;
}

fn isSubcmdSeparateValueFlag(subcmd: []const u8, tok: []const u8) bool {
    if (isDiffFamilySubcommand(subcmd)) {
        return isDiffRevFamilySeparateValueFlag(subcmd, tok);
    }
    if (std.mem.eql(u8, subcmd, "blame")) {
        return std.mem.eql(u8, tok, "-L") or
            std.mem.eql(u8, tok, "-G") or
            std.mem.eql(u8, tok, "--ignore-rev") or
            std.mem.eql(u8, tok, "--since") or
            std.mem.eql(u8, tok, "--after") or
            std.mem.eql(u8, tok, "--until") or
            std.mem.eql(u8, tok, "--before") or
            std.mem.eql(u8, tok, "--author") or
            std.mem.eql(u8, tok, "--committer") or
            std.mem.eql(u8, tok, "--grep") or
            std.mem.eql(u8, tok, "--date") or
            std.mem.eql(u8, tok, "--encoding");
    }
    if (std.mem.eql(u8, subcmd, "describe")) {
        return std.mem.eql(u8, tok, "--candidates") or
            std.mem.eql(u8, tok, "--match") or
            std.mem.eql(u8, tok, "--exclude");
    }
    if (std.mem.eql(u8, subcmd, "cat-file")) {
        return std.mem.eql(u8, tok, "--filter");
    }
    if (std.mem.eql(u8, subcmd, "ls-files")) {
        if (tok.len >= 2 and tok[0] == '-' and tok[1] != '-') {
            // Bundled zero-arg short flags ending in `-x` or `-X` (e.g. `-cx '*.o'`) consume next arg;
            // `-xc` consumes `c` inline so it does NOT consume the next arg!
            if (isShortClusterOf(tok[0 .. tok.len - 1], "ztvfcdmosiku") or tok.len == 2) {
                const last = tok[tok.len - 1];
                if (last == 'x' or last == 'X') return true;
            }
        }
        return std.mem.eql(u8, tok, "--exclude") or
            std.mem.eql(u8, tok, "--exclude-from") or
            std.mem.eql(u8, tok, "--exclude-per-directory") or
            std.mem.eql(u8, tok, "--with-tree") or
            std.mem.eql(u8, tok, "--format");
    }
    if (std.mem.eql(u8, subcmd, "ls-tree")) {
        return std.mem.eql(u8, tok, "--format");
    }
    if (std.mem.eql(u8, subcmd, "for-each-ref")) {
        return std.mem.eql(u8, tok, "--count") or
            std.mem.eql(u8, tok, "--format") or
            std.mem.eql(u8, tok, "--start-after") or
            std.mem.eql(u8, tok, "--exclude") or
            std.mem.eql(u8, tok, "--sort") or
            std.mem.eql(u8, tok, "--points-at");
    }
    if (std.mem.eql(u8, subcmd, "show-ref")) {
        return std.mem.eql(u8, tok, "--exists");
    }
    if (std.mem.eql(u8, subcmd, "rev-parse")) {
        return std.mem.eql(u8, tok, "--prefix") or
            std.mem.eql(u8, tok, "--default");
    }
    return false;
}

fn isAllDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return false;
    }
    return true;
}

fn isKnownZeroArgSubcmdFlag(subcmd: []const u8, tok: []const u8) bool {
    if (std.mem.eql(u8, tok, "-h")) return true;
    if (isDiffFamilySubcommand(subcmd)) {
        if (tok.len > 1 and tok[0] == '-' and tok[1] != '-' and isAllDigits(tok[1..])) return true;
        if (isShortClusterOf(tok, "pusqrtmczwbaUBMCD")) return true;
        if (std.mem.eql(u8, tok, "--cc")) return true;
        if (std.mem.eql(u8, subcmd, "shortlog") and
            (isShortClusterOf(tok, "sne") or
                std.mem.eql(u8, tok, "--committer") or std.mem.eql(u8, tok, "--numbered") or
                std.mem.eql(u8, tok, "--summary") or std.mem.eql(u8, tok, "--email")))
        {
            return true;
        }
        const base = if (std.mem.startsWith(u8, tok, "--no-")) tok["--no-".len..] else if (std.mem.startsWith(u8, tok, "--")) tok[2..] else return false;
        return std.mem.eql(u8, base, "stat") or std.mem.eql(u8, base, "numstat") or
            std.mem.eql(u8, base, "shortstat") or std.mem.eql(u8, base, "dirstat") or
            std.mem.eql(u8, base, "summary") or std.mem.eql(u8, base, "patch") or
            std.mem.eql(u8, base, "name-only") or std.mem.eql(u8, base, "name-status") or
            std.mem.eql(u8, base, "raw") or std.mem.eql(u8, base, "cached") or
            std.mem.eql(u8, base, "staged") or std.mem.eql(u8, base, "check") or
            std.mem.eql(u8, base, "exit-code") or std.mem.eql(u8, base, "quiet") or
            std.mem.eql(u8, base, "oneline") or std.mem.eql(u8, base, "graph") or
            std.mem.eql(u8, base, "decorate") or std.mem.eql(u8, base, "all") or
            std.mem.eql(u8, base, "branches") or std.mem.eql(u8, base, "tags") or
            std.mem.eql(u8, base, "remotes") or std.mem.eql(u8, base, "first-parent") or
            std.mem.eql(u8, base, "merges") or std.mem.eql(u8, base, "reverse") or
            std.mem.eql(u8, base, "walk-reflogs") or std.mem.eql(u8, base, "topo-order") or
            std.mem.eql(u8, base, "date-order") or std.mem.eql(u8, base, "author-date-order") or
            std.mem.eql(u8, base, "full-history") or std.mem.eql(u8, base, "simplify-merges") or
            std.mem.eql(u8, base, "ancestry-path") or std.mem.eql(u8, base, "count") or
            std.mem.eql(u8, base, "objects") or std.mem.eql(u8, base, "left-right") or
            std.mem.eql(u8, base, "cherry-pick") or std.mem.eql(u8, base, "cherry-mark") or
            std.mem.eql(u8, base, "cherry") or std.mem.eql(u8, base, "boundary") or
            std.mem.eql(u8, base, "abbrev-commit") or std.mem.eql(u8, base, "abbrev") or
            std.mem.eql(u8, base, "full-index") or std.mem.eql(u8, base, "binary") or
            std.mem.eql(u8, base, "text") or std.mem.eql(u8, base, "color") or
            std.mem.eql(u8, base, "ext-diff") or std.mem.eql(u8, base, "textconv") or
            std.mem.eql(u8, base, "renames") or std.mem.eql(u8, base, "full-diff") or
            std.mem.eql(u8, base, "follow") or std.mem.eql(u8, base, "source") or
            std.mem.eql(u8, base, "notes") or std.mem.eql(u8, base, "unified") or
            std.mem.eql(u8, base, "relative") or std.mem.eql(u8, base, "mailmap") or
            std.mem.eql(u8, base, "use-mailmap");
    }
    if (std.mem.eql(u8, subcmd, "status")) {
        if (tok.len >= 2 and tok[0] == '-' and tok[1] != '-') {
            var k: usize = 1;
            while (k < tok.len) : (k += 1) {
                const ch = tok[k];
                if (ch == 's' or ch == 'b' or ch == 'z') continue;
                if (ch == 'u') return true; // `-u[<mode>]` consumes remainder of cluster
                return false;
            }
            return true;
        }
        return std.mem.eql(u8, tok, "--short") or
            std.mem.eql(u8, tok, "--branch") or
            std.mem.eql(u8, tok, "--show-stash") or std.mem.eql(u8, tok, "--no-show-stash") or
            std.mem.eql(u8, tok, "--ahead-behind") or std.mem.eql(u8, tok, "--no-ahead-behind") or
            std.mem.eql(u8, tok, "--porcelain") or std.mem.eql(u8, tok, "--long") or
            std.mem.eql(u8, tok, "--null") or
            std.mem.eql(u8, tok, "--untracked-files") or
            std.mem.eql(u8, tok, "--ignored") or std.mem.eql(u8, tok, "--no-renames") or
            std.mem.eql(u8, tok, "--renames") or std.mem.eql(u8, tok, "--column") or
            std.mem.eql(u8, tok, "--no-column");
    }
    if (std.mem.eql(u8, subcmd, "blame")) {
        if (isShortClusterOf(tok, "bctlsewpfn")) return true;
        return std.mem.eql(u8, tok, "--root") or
            std.mem.eql(u8, tok, "--porcelain") or
            std.mem.eql(u8, tok, "--line-porcelain") or std.mem.eql(u8, tok, "--incremental") or
            std.mem.eql(u8, tok, "--show-stats") or std.mem.eql(u8, tok, "--show-name") or
            std.mem.eql(u8, tok, "--show-number") or std.mem.eql(u8, tok, "--show-email") or
            std.mem.eql(u8, tok, "--abbrev") or std.mem.eql(u8, tok, "--no-abbrev") or
            std.mem.eql(u8, tok, "--color-lines") or std.mem.eql(u8, tok, "--color-by-age") or
            std.mem.eql(u8, tok, "--first-parent") or std.mem.eql(u8, tok, "--reverse");
    }
    if (std.mem.eql(u8, subcmd, "describe")) {
        return std.mem.eql(u8, tok, "--contains") or std.mem.eql(u8, tok, "--debug") or
            std.mem.eql(u8, tok, "--all") or std.mem.eql(u8, tok, "--tags") or
            std.mem.eql(u8, tok, "--long") or std.mem.eql(u8, tok, "--first-parent") or
            std.mem.eql(u8, tok, "--abbrev") or std.mem.eql(u8, tok, "--exact-match") or
            std.mem.eql(u8, tok, "--always");
    }
    if (std.mem.eql(u8, subcmd, "cat-file")) {
        return std.mem.eql(u8, tok, "-e") or std.mem.eql(u8, tok, "-p") or
            std.mem.eql(u8, tok, "-t") or std.mem.eql(u8, tok, "-s") or
            std.mem.eql(u8, tok, "-Z") or std.mem.eql(u8, tok, "--batch") or
            std.mem.eql(u8, tok, "--batch-check") or std.mem.eql(u8, tok, "--batch-command") or
            std.mem.eql(u8, tok, "--batch-all-objects") or std.mem.eql(u8, tok, "--buffer") or
            std.mem.eql(u8, tok, "--no-buffer") or std.mem.eql(u8, tok, "--follow-symlinks") or
            std.mem.eql(u8, tok, "--unordered") or std.mem.eql(u8, tok, "--use-mailmap") or
            std.mem.eql(u8, tok, "--mailmap");
    }
    if (std.mem.eql(u8, subcmd, "ls-files")) {
        if (isShortClusterOf(tok, "ztvfcdmosiku")) return true;
        return std.mem.eql(u8, tok, "--cached") or
            std.mem.eql(u8, tok, "--deleted") or
            std.mem.eql(u8, tok, "--modified") or
            std.mem.eql(u8, tok, "--others") or
            std.mem.eql(u8, tok, "--ignored") or
            std.mem.eql(u8, tok, "--stage") or
            std.mem.eql(u8, tok, "--killed") or
            std.mem.eql(u8, tok, "--unmerged") or
            std.mem.eql(u8, tok, "--directory") or std.mem.eql(u8, tok, "--eol") or
            std.mem.eql(u8, tok, "--empty-directory") or std.mem.eql(u8, tok, "--resolve-undo") or
            std.mem.eql(u8, tok, "--exclude-standard") or std.mem.eql(u8, tok, "--full-name") or
            std.mem.eql(u8, tok, "--recurse-submodules") or std.mem.eql(u8, tok, "--error-unmatch") or
            std.mem.eql(u8, tok, "--debug") or std.mem.eql(u8, tok, "--deduplicate") or
            std.mem.eql(u8, tok, "--sparse");
    }
    if (std.mem.eql(u8, subcmd, "ls-tree")) {
        if (isShortClusterOf(tok, "drtzl")) return true;
        return std.mem.eql(u8, tok, "--long") or
            std.mem.eql(u8, tok, "--name-only") or std.mem.eql(u8, tok, "--name-status") or
            std.mem.eql(u8, tok, "--object-only") or std.mem.eql(u8, tok, "--full-name") or
            std.mem.eql(u8, tok, "--full-tree") or std.mem.eql(u8, tok, "--abbrev");
    }
    if (std.mem.eql(u8, subcmd, "for-each-ref")) {
        return std.mem.eql(u8, tok, "-s") or std.mem.eql(u8, tok, "--shell") or
            std.mem.eql(u8, tok, "-p") or std.mem.eql(u8, tok, "--perl") or
            std.mem.eql(u8, tok, "--python") or std.mem.eql(u8, tok, "--tcl") or
            std.mem.eql(u8, tok, "--omit-empty") or std.mem.eql(u8, tok, "--color") or
            std.mem.eql(u8, tok, "--no-color") or std.mem.eql(u8, tok, "--ignore-case") or
            std.mem.eql(u8, tok, "--stdin") or std.mem.eql(u8, tok, "--include-root-refs") or
            std.mem.eql(u8, tok, "--merged") or std.mem.eql(u8, tok, "--no-merged") or
            std.mem.eql(u8, tok, "--contains") or std.mem.eql(u8, tok, "--no-contains");
    }
    if (std.mem.eql(u8, subcmd, "show-ref")) {
        if (isShortClusterOf(tok, "dsq")) return true;
        return std.mem.eql(u8, tok, "--tags") or std.mem.eql(u8, tok, "--branches") or
            std.mem.eql(u8, tok, "--verify") or std.mem.eql(u8, tok, "--head") or
            std.mem.eql(u8, tok, "--dereference") or
            std.mem.eql(u8, tok, "--hash") or
            std.mem.eql(u8, tok, "--abbrev") or
            std.mem.eql(u8, tok, "--quiet") or std.mem.eql(u8, tok, "--exclude-existing");
    }
    if (std.mem.eql(u8, subcmd, "merge-base")) {
        return std.mem.eql(u8, tok, "-a") or std.mem.eql(u8, tok, "--all") or
            std.mem.eql(u8, tok, "--octopus") or std.mem.eql(u8, tok, "--independent") or
            std.mem.eql(u8, tok, "--is-ancestor") or std.mem.eql(u8, tok, "--fork-point");
    }
    if (std.mem.eql(u8, subcmd, "check-ignore")) {
        if (isShortClusterOf(tok, "qvzn")) return true;
        return std.mem.eql(u8, tok, "--quiet") or
            std.mem.eql(u8, tok, "--verbose") or
            std.mem.eql(u8, tok, "--stdin") or
            std.mem.eql(u8, tok, "--non-matching") or
            std.mem.eql(u8, tok, "--no-index") or std.mem.eql(u8, tok, "--index");
    }
    if (std.mem.eql(u8, subcmd, "rev-parse")) {
        return std.mem.eql(u8, tok, "--show-toplevel") or std.mem.eql(u8, tok, "--git-dir") or
            std.mem.eql(u8, tok, "--git-common-dir") or std.mem.eql(u8, tok, "--is-inside-work-tree") or
            std.mem.eql(u8, tok, "--is-inside-git-dir") or std.mem.eql(u8, tok, "--is-bare-repository") or
            std.mem.eql(u8, tok, "--is-shallow-repository") or std.mem.eql(u8, tok, "--symbolic") or
            std.mem.eql(u8, tok, "--symbolic-full-name") or std.mem.eql(u8, tok, "--abbrev-ref") or
            std.mem.eql(u8, tok, "--verify") or std.mem.eql(u8, tok, "-q") or
            std.mem.eql(u8, tok, "--quiet") or std.mem.eql(u8, tok, "--sq") or
            std.mem.eql(u8, tok, "--sq-quote") or std.mem.eql(u8, tok, "--not") or
            std.mem.eql(u8, tok, "--all") or std.mem.eql(u8, tok, "--branches") or
            std.mem.eql(u8, tok, "--tags") or std.mem.eql(u8, tok, "--remotes");
    }
    return false;
}

fn checkSubcmdOptionBlocked(subcmd: []const u8, tok: []const u8) ValidationResult {
    if (isHelpLongFlag(tok)) {
        return .{ .reject = "`--help` on git subcommands is blocked in readonly mode (use `-h` for inline usage)" };
    }
    if (isOutputFlag(tok)) {
        return .{ .reject = "`--output` is blocked in readonly git shim mode" };
    }

    if (std.mem.eql(u8, subcmd, "describe")) {
        if (isLongOptPrefix(tok, "--dirty", "--di".len)) {
            return .{ .reject = "`git describe --dirty` is blocked in readonly git shim mode" };
        }
        if (isLongOptPrefix(tok, "--broken", "--b".len)) {
            return .{ .reject = "`git describe --broken` is blocked in readonly git shim mode" };
        }
        return .allow;
    }

    if (std.mem.eql(u8, subcmd, "rev-list") or std.mem.eql(u8, subcmd, "shortlog")) {
        if (isExtDiffFlag(tok)) {
            return .{ .reject = "`--ext-diff` is blocked in readonly git shim mode" };
        }
        if (isTextconvFlag(tok, "--textc".len)) {
            return .{ .reject = "`--textconv` is blocked in readonly git shim mode" };
        }
        return .allow;
    }

    if (std.mem.eql(u8, subcmd, "status")) {
        if (isLongOptPrefix(tok, "--verbose", "--v".len)) {
            return .{ .reject = "`git status -v/--verbose` is blocked in readonly git shim mode (use `git status` and `git diff`)" };
        }
        if (tok.len >= 2 and tok[0] == '-' and tok[1] != '-') {
            var j: usize = 1;
            while (j < tok.len) : (j += 1) {
                const ch = tok[j];
                if (ch == 'v') {
                    return .{ .reject = "`git status -v/--verbose` is blocked in readonly git shim mode (use `git status` and `git diff`)" };
                }
                // `-u[<mode>]` consumes the remainder of the token as its optional mode value.
                if (ch == 'u') break;
            }
        }
        return .allow;
    }

    if (std.mem.eql(u8, subcmd, "diff") or
        std.mem.eql(u8, subcmd, "log") or
        std.mem.eql(u8, subcmd, "show") or
        std.mem.eql(u8, subcmd, "diff-tree"))
    {
        if (isExtDiffFlag(tok)) {
            return .{ .reject = "`--ext-diff` is blocked in readonly git shim mode" };
        }
        if (isTextconvFlag(tok, "--textc".len)) {
            return .{ .reject = "`--textconv` is blocked in readonly git shim mode" };
        }
        if (std.mem.eql(u8, subcmd, "diff") and isNoIndexFlag(tok)) {
            return .{ .reject = "`git diff --no-index` is blocked in readonly git shim mode" };
        }
        return .allow;
    }

    if (std.mem.eql(u8, subcmd, "blame")) {
        if (isTextconvFlag(tok, "--textc".len)) {
            return .{ .reject = "`git blame --textconv` is blocked in readonly git shim mode" };
        }
        return .allow;
    }

    if (std.mem.eql(u8, subcmd, "cat-file")) {
        if (isTextconvFlag(tok, "--t".len)) {
            return .{ .reject = "`git cat-file --textconv` is blocked in readonly git shim mode" };
        }
        if (isLongOptPrefix(tok, "--filters", "--filters".len)) {
            return .{ .reject = "`git cat-file --filters` is blocked in readonly git shim mode" };
        }
        return .allow;
    }

    return .allow;
}

fn validateOptionAwareSubcmdArgs(subcmd: []const u8, rest: []const []const u8) ValidationResult {
    var prev_was_unknown_flag = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const tok = rest[i];
        if (std.mem.eql(u8, tok, "--")) {
            // Only honor `--` as end-of-options when it was not swallowed as the argument to a
            // preceding value-taking option (known value-taking flags already skipped `i += 1`;
            // unrecognized flags without `=` stay fail-closed and continue scanning past `--`).
            if (!prev_was_unknown_flag) break;
            prev_was_unknown_flag = false;
            continue;
        }
        if (!std.mem.startsWith(u8, tok, "-") or std.mem.eql(u8, tok, "-")) {
            prev_was_unknown_flag = false;
            continue;
        }
        switch (checkSubcmdOptionBlocked(subcmd, tok)) {
            .allow => {},
            .reject => |reason| return .{ .reject = reason },
        }
        if (isSubcmdSeparateValueFlag(subcmd, tok)) {
            if (i + 1 < rest.len) i += 1;
            prev_was_unknown_flag = false;
            continue;
        }
        if (std.mem.indexOfScalar(u8, tok, '=') != null or isKnownZeroArgSubcmdFlag(subcmd, tok)) {
            prev_was_unknown_flag = false;
        } else {
            prev_was_unknown_flag = true;
        }
    }
    return .allow;
}

const GlobalFlagStep = union(enum) {
    zero_arg,
    info_only,
    change_dir: struct {
        path: []const u8,
        next_idx: usize,
    },
    subcommand,
    reject: []const u8,
};

fn advanceGlobalFlag(user_args: []const []const u8, idx: usize) GlobalFlagStep {
    const tok = user_args[idx];
    if (isAllowedZeroArgGlobalFlag(tok)) return .zero_arg;
    if (isInfoOnlyGlobalFlag(tok)) return .info_only;
    if (std.mem.eql(u8, tok, "-C")) {
        if (idx + 1 >= user_args.len) {
            return .{ .reject = "missing directory value for `-C` in readonly git shim mode" };
        }
        const path = user_args[idx + 1];
        if (path.len == 0) {
            return .{ .reject = "empty directory value for `-C` in readonly git shim mode" };
        }
        return .{ .change_dir = .{ .path = path, .next_idx = idx + 2 } };
    }
    if (tok.len > 2 and std.mem.startsWith(u8, tok, "-C")) {
        return .{ .change_dir = .{ .path = tok[2..], .next_idx = idx + 1 } };
    }
    if (std.mem.startsWith(u8, tok, "-")) {
        return .{ .reject = "global git option is blocked in readonly mode (use workspace cwd or in-worktree `-C <dir>` without -c/--git-dir/--work-tree)" };
    }
    return .subcommand;
}

/// Folds leading `-C` flags in order (matching POSIX `chdir` across symlinks) and
/// verifies the canonical final directory stays within `wt_canon`.
pub fn resolveAndValidateCPaths(
    allocator: std.mem.Allocator,
    io: Io,
    user_args: []const []const u8,
    cwd_canon: []const u8,
    wt_canon: []const u8,
) ValidationResult {
    var cur_dir = allocator.dupe(u8, cwd_canon) catch {
        return .{ .reject = "out of memory while resolving `-C` target path" };
    };
    defer allocator.free(cur_dir);

    var idx: usize = 0;
    while (idx < user_args.len) {
        switch (advanceGlobalFlag(user_args, idx)) {
            .zero_arg, .info_only => idx += 1,
            .change_dir => |cd| {
                if (cd.path.len == 0) {
                    return .{ .reject = "empty directory value for `-C` in readonly git shim mode" };
                }
                const candidate = if (Dir.path.isAbsolute(cd.path))
                    allocator.dupe(u8, cd.path) catch return .{ .reject = "out of memory while resolving `-C` target path" }
                else
                    Dir.path.join(allocator, &.{ cur_dir, cd.path }) catch return .{ .reject = "out of memory while resolving `-C` target path" };
                defer allocator.free(candidate);
                const next_canon = realPathOwned(allocator, io, candidate) catch {
                    return .{ .reject = "-C target path does not exist or is inaccessible in readonly mode" };
                };
                allocator.free(cur_dir);
                cur_dir = next_canon;
                idx = cd.next_idx;
            },
            .subcommand => break,
            .reject => |reason| return .{ .reject = reason },
        }
    }

    if (!isPathInsideWorkTree(cur_dir, wt_canon)) {
        return .{ .reject = "-C target path escapes the active MetaFS workspace work tree" };
    }
    return .allow;
}

/// Pure fail-closed allowlist validator for git arguments under `--git-shim=readonly`.
pub fn validateArgs(user_args: []const []const u8) ValidationResult {
    var idx: usize = 0;
    var saw_info_flag = false;
    while (idx < user_args.len) {
        if (saw_info_flag) {
            return .{ .reject = "info flags (--version/-v/--help/-h) cannot be combined with other flags or subcommands" };
        }
        switch (advanceGlobalFlag(user_args, idx)) {
            .zero_arg => idx += 1,
            .info_only => {
                saw_info_flag = true;
                idx += 1;
            },
            .change_dir => |cd| idx = cd.next_idx,
            .subcommand => break,
            .reject => |reason| return .{ .reject = reason },
        }
    }

    if (idx >= user_args.len) {
        return .allow;
    }

    const subcmd = user_args[idx];
    const rest = user_args[idx + 1 ..];

    if (std.mem.eql(u8, subcmd, "grep")) {
        return validateGrepArgs(rest);
    }

    if (std.mem.eql(u8, subcmd, "branch")) {
        return validateBranchArgs(rest);
    }

    if (isPureReadonlySubcommand(subcmd) or
        std.mem.eql(u8, subcmd, "describe") or
        std.mem.eql(u8, subcmd, "rev-list") or
        std.mem.eql(u8, subcmd, "shortlog") or
        std.mem.eql(u8, subcmd, "status") or
        std.mem.eql(u8, subcmd, "diff") or
        std.mem.eql(u8, subcmd, "log") or
        std.mem.eql(u8, subcmd, "show") or
        std.mem.eql(u8, subcmd, "diff-tree") or
        std.mem.eql(u8, subcmd, "blame") or
        std.mem.eql(u8, subcmd, "cat-file"))
    {
        return validateOptionAwareSubcmdArgs(subcmd, rest);
    }

    if (std.mem.eql(u8, subcmd, "add") or std.mem.eql(u8, subcmd, "commit") or std.mem.eql(u8, subcmd, "stash")) {
        return .{ .reject = "`git add/commit/stash` is blocked in readonly workspace mode; use `metafs snap <ws> -m \"<msg>\"` to checkpoint or `metafs export <ws> --branch metafs/<name> -m \"<msg>\"` to export a branch" };
    }
    if (std.mem.eql(u8, subcmd, "checkout") or std.mem.eql(u8, subcmd, "switch") or
        std.mem.eql(u8, subcmd, "reset") or std.mem.eql(u8, subcmd, "restore") or std.mem.eql(u8, subcmd, "clean"))
    {
        return .{ .reject = "`git checkout/switch/reset/restore/clean` is blocked in readonly workspace mode; use `metafs restore <ws> <snapshot> [--discard-changes|--snap-first]` or `metafs fork <ws> <new>`" };
    }
    if (std.mem.eql(u8, subcmd, "worktree")) {
        return .{ .reject = "`git worktree` is blocked inside MetaFS; use `metafs create <name>` or `metafs fork <src> <new>` for isolated CoW workspaces" };
    }

    return .{ .reject = "git subcommand is not allowed in readonly workspace mode (allowed read-only subcommands: status, diff, log, show, grep, blame, ls-files, ls-tree, rev-parse, rev-list, cat-file, branch --list, show-ref, for-each-ref, describe, shortlog, diff-tree, merge-base, check-ignore)" };
}

fn writeBlocked(stderr: *Io.Writer, reason: []const u8) u8 {
    stderr.print(
        "metafs git-shim (readonly): blocked: {s}\nUse MetaFS commands instead: metafs snap | metafs restore | metafs fork | metafs export\n",
        .{reason},
    ) catch {};
    return 126;
}

const pinned_readonly_args: []const []const u8 = &.{
    "--no-pager",
    "-c",
    "core.pager=cat",
    "-c",
    "core.checkStat=minimal",
    "-c",
    "core.fileMode=true",
    "-c",
    "core.quotepath=false",
    "-c",
    "core.fsmonitor=false",
    "-c",
    "core.splitIndex=false",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "gc.auto=0",
    "-c",
    "maintenance.auto=false",
    "-c",
    "core.writeCommitGraph=false",
    "-c",
    "diff.autoRefreshIndex=false",
};

fn isScrubbedExternalExecEnv(key: []const u8) bool {
    return std.mem.eql(u8, key, "PAGER") or
        std.mem.eql(u8, key, "MANPAGER") or
        std.mem.eql(u8, key, "BROWSER") or
        std.mem.eql(u8, key, "LESSOPEN") or
        std.mem.eql(u8, key, "LESSCLOSE");
}

fn isDiffFamilySubcommand(subcmd: []const u8) bool {
    return std.mem.eql(u8, subcmd, "diff") or
        std.mem.eql(u8, subcmd, "log") or
        std.mem.eql(u8, subcmd, "show") or
        std.mem.eql(u8, subcmd, "diff-tree") or
        std.mem.eql(u8, subcmd, "rev-list") or
        std.mem.eql(u8, subcmd, "shortlog");
}

const InjectedFlags = struct {
    subcmd_idx: usize,
    flags: []const [:0]const u8,
};

const diff_family_injected_flags: []const [:0]const u8 = &.{ "--no-ext-diff", "--no-textconv" };
const no_textconv_injected_flags: []const [:0]const u8 = &.{"--no-textconv"};

/// Returns the subcommand index and neutralizing flags to inject immediately after it.
/// Note: `-c diff.external=` cannot be used because Git treats empty string as an executable
/// path and errors out with `error: cannot run : No such file or directory`.
fn injectedFlagsForSubcommand(user_args: []const []const u8) ?InjectedFlags {
    var idx: usize = 0;
    while (idx < user_args.len) {
        switch (advanceGlobalFlag(user_args, idx)) {
            .zero_arg => idx += 1,
            .info_only => return null,
            .change_dir => |cd| idx = cd.next_idx,
            .reject => return null,
            .subcommand => {
                const tok = user_args[idx];
                if (isDiffFamilySubcommand(tok)) {
                    return .{ .subcmd_idx = idx, .flags = diff_family_injected_flags };
                }
                if (std.mem.eql(u8, tok, "blame") or std.mem.eql(u8, tok, "grep")) {
                    return .{ .subcmd_idx = idx, .flags = no_textconv_injected_flags };
                }
                return null;
            },
        }
    }
    return null;
}

/// Builds the scrubbed `envp` list for `execve`: drops every `GIT_*`, `METAFS_GIT_SHIM_*`,
/// and pager/browser var, strips `shim_dir` from `PATH`, and pins readonly/non-interactive vars.
fn buildScrubbedEnv(
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    shim_dir: []const u8,
    canon_git_dir: []const u8,
    work_tree: []const u8,
    index_file: []const u8,
) !std.ArrayList([:0]u8) {
    var envp_z: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (envp_z.items) |item| allocator.free(item);
        envp_z.deinit(allocator);
    }

    var it = environ_map.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        if (std.mem.startsWith(u8, key, "GIT_") or
            std.mem.startsWith(u8, key, "METAFS_GIT_SHIM_") or
            isScrubbedExternalExecEnv(key))
        {
            continue;
        }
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
        .{ .key = "GIT_DIR", .value = canon_git_dir },
        .{ .key = "GIT_WORK_TREE", .value = work_tree },
        .{ .key = "GIT_INDEX_FILE", .value = index_file },
        .{ .key = "GIT_OPTIONAL_LOCKS", .value = "0" },
        .{ .key = "GIT_NO_LAZY_FETCH", .value = "1" },
        .{ .key = "GIT_TERMINAL_PROMPT", .value = "0" },
    };
    for (injected) |e| {
        const pair = try std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ e.key, e.value }, 0);
        errdefer allocator.free(pair);
        try envp_z.append(allocator, pair);
    }

    return envp_z;
}

/// Multi-call entrypoint executed when invoked via `.../shims/readonly/git` or
/// `metafs __git-shim ...`. Replaces the current process with real `git` on allow,
/// or prints guidance to `stderr` and returns exit code `126` on deny.
pub fn runExec(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cwd: []const u8,
    user_args: []const [:0]const u8,
    stderr: *Io.Writer,
) u8 {
    const mode = environ_map.get("METAFS_GIT_SHIM_MODE") orelse return writeBlocked(stderr, "missing METAFS_GIT_SHIM_MODE");
    if (!std.mem.eql(u8, mode, "readonly")) {
        return writeBlocked(stderr, "unsupported METAFS_GIT_SHIM_MODE");
    }
    const git_dir = environ_map.get("METAFS_GIT_SHIM_GIT_DIR") orelse "";
    const work_tree = environ_map.get("METAFS_GIT_SHIM_WORK_TREE") orelse "";
    const index_file = environ_map.get("METAFS_GIT_SHIM_INDEX_FILE") orelse "";
    const real_git = environ_map.get("METAFS_GIT_SHIM_REAL_GIT") orelse "";
    const shim_dir = environ_map.get("METAFS_GIT_SHIM_DIR") orelse "";

    if (git_dir.len == 0 or work_tree.len == 0 or index_file.len == 0 or real_git.len == 0) {
        return writeBlocked(stderr, "incomplete METAFS_GIT_SHIM_* environment");
    }

    if (verifyRoGitDirFiles(allocator, io, git_dir)) |reason| {
        return writeBlocked(stderr, reason);
    }

    const canon_git_dir = realPathOwned(allocator, io, git_dir) catch {
        return writeBlocked(stderr, "ro-gitdir is missing or inaccessible");
    };
    defer allocator.free(canon_git_dir);

    const cwd_canon = realPathOwned(allocator, io, cwd) catch {
        return writeBlocked(stderr, "failed to canonicalize current working directory");
    };
    defer allocator.free(cwd_canon);

    const wt_canon = realPathOwned(allocator, io, work_tree) catch {
        return writeBlocked(stderr, "failed to canonicalize workspace work tree");
    };
    defer allocator.free(wt_canon);

    if (!isPathInsideWorkTree(cwd_canon, wt_canon)) {
        return writeBlocked(stderr, "current working directory is outside the active MetaFS workspace work tree");
    }

    const canon_self_exe = resolveCanonSelfExe(allocator, io) catch {
        return writeBlocked(stderr, "failed to resolve current metafs executable path");
    };
    defer allocator.free(canon_self_exe);

    const canon_real_git = realPathOwned(allocator, io, real_git) catch {
        return writeBlocked(stderr, "failed to resolve METAFS_GIT_SHIM_REAL_GIT");
    };
    defer allocator.free(canon_real_git);

    if (std.mem.eql(u8, canon_real_git, canon_self_exe)) {
        return writeBlocked(stderr, "METAFS_GIT_SHIM_REAL_GIT resolves to metafs itself");
    }

    const slice_args = allocator.alloc([]const u8, user_args.len) catch {
        stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
        return 127;
    };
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

    var envp_z = buildScrubbedEnv(allocator, environ_map, shim_dir, canon_git_dir, work_tree, index_file) catch {
        stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
        return 127;
    };
    defer {
        for (envp_z.items) |item| allocator.free(item);
        envp_z.deinit(allocator);
    }

    const envp_ptrs = allocator.allocSentinel(?[*:0]const u8, envp_z.items.len, null) catch {
        stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
        return 127;
    };
    defer allocator.free(envp_ptrs);
    for (envp_z.items, 0..) |entry, i| envp_ptrs[i] = entry.ptr;

    const real_git_z = allocator.dupeZ(u8, real_git) catch {
        stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
        return 127;
    };
    defer allocator.free(real_git_z);

    var pinned_z: [pinned_readonly_args.len][:0]u8 = undefined;
    var pinned_built: usize = 0;
    defer {
        for (pinned_z[0..pinned_built]) |s| allocator.free(s);
    }
    for (pinned_readonly_args, 0..) |arg, i| {
        pinned_z[i] = allocator.dupeZ(u8, arg) catch {
            stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
            return 127;
        };
        pinned_built += 1;
    }

    const injected_plan = injectedFlagsForSubcommand(slice_args);
    const extra_flag_count: usize = if (injected_plan) |p| p.flags.len else 0;
    const total_argv = 1 + pinned_readonly_args.len + user_args.len + extra_flag_count;
    const argv_ptrs = allocator.allocSentinel(?[*:0]const u8, total_argv, null) catch {
        stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
        return 127;
    };
    defer allocator.free(argv_ptrs);

    var out_i: usize = 0;
    argv_ptrs[out_i] = real_git_z.ptr;
    out_i += 1;
    for (pinned_z) |s| {
        argv_ptrs[out_i] = s.ptr;
        out_i += 1;
    }
    if (injected_plan) |plan| {
        for (user_args[0 .. plan.subcmd_idx + 1]) |s| {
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
        for (user_args) |s| {
            argv_ptrs[out_i] = s.ptr;
            out_i += 1;
        }
    }

    std.debug.assert(argv_ptrs[0] != null);
    const rc = std.c.execve(real_git_z.ptr, argv_ptrs.ptr, envp_ptrs.ptr);
    const err_name = @tagName(std.c.errno(rc));
    stderr.print("metafs git-shim (readonly): failed to exec '{s}': {s}\n", .{ real_git, err_name }) catch {};
    return 127;
}

test "isPathInsideWorkTree enforces directory boundary" {
    try std.testing.expect(isPathInsideWorkTree("/tmp/work", "/tmp/work"));
    try std.testing.expect(isPathInsideWorkTree("/tmp/work/", "/tmp/work"));
    try std.testing.expect(isPathInsideWorkTree("/tmp/work", "/tmp/work/"));
    try std.testing.expect(isPathInsideWorkTree("/tmp/work/sub/dir", "/tmp/work"));
    try std.testing.expect(!isPathInsideWorkTree("/tmp/work-evil", "/tmp/work"));
    try std.testing.expect(!isPathInsideWorkTree("/tmp/work2/sub", "/tmp/work"));
    try std.testing.expect(!isPathInsideWorkTree("/tmp", "/tmp/work"));
    try std.testing.expect(!isPathInsideWorkTree("", "/tmp/work"));
    try std.testing.expect(!isPathInsideWorkTree("/tmp/work", ""));
    try std.testing.expect(isPathInsideWorkTree("/anything", "/"));
}

test "validateArgs enforces strict fail-closed allowlist" {
    const expectAllow = struct {
        fn call(args: []const []const u8) !void {
            switch (validateArgs(args)) {
                .allow => {},
                .reject => |r| {
                    std.debug.print("unexpected reject for {any}: {s}\n", .{ args, r });
                    return error.TestUnexpectedResult;
                },
            }
        }
    }.call;

    const expectReject = struct {
        fn call(args: []const []const u8) !void {
            switch (validateArgs(args)) {
                .allow => {
                    std.debug.print("unexpected allow for {any}\n", .{args});
                    return error.TestUnexpectedResult;
                },
                .reject => {},
            }
        }
    }.call;

    // Zero args and info flags without subcommand.
    try expectAllow(&.{});
    try expectAllow(&.{"--version"});
    try expectAllow(&.{"-v"});
    try expectAllow(&.{"--help"});
    try expectAllow(&.{"-h"});
    try expectAllow(&.{ "--no-pager", "--version" });
    try expectReject(&.{ "--help", "commit" });
    try expectReject(&.{ "--version", "status" });
    try expectReject(&.{ "--version", "--help" });
    try expectReject(&.{ "-v", "-h" });
    try expectReject(&.{ "--version", "--version" });
    try expectReject(&.{ "-h", "--help" });
    try expectReject(&.{ "--no-pager", "--version", "--help" });
    try expectReject(&.{ "--version", "--no-pager" });

    // Allowed zero-arg global flags + read-only subcommands.
    try expectAllow(&.{ "--no-pager", "log", "-n", "5", "--oneline" });
    try expectAllow(&.{ "-P", "status", "--short" });
    try expectAllow(&.{ "--no-optional-locks", "diff", "HEAD" });
    try expectAllow(&.{ "--no-replace-objects", "show", "--stat", "HEAD" });
    try expectAllow(&.{ "--literal-pathspecs", "ls-files" });
    try expectAllow(&.{ "--glob-pathspecs", "status" });
    try expectAllow(&.{ "--noglob-pathspecs", "status" });
    try expectAllow(&.{ "--icase-pathspecs", "grep", "foo" });
    try expectAllow(&.{ "rev-parse", "--show-toplevel" });
    try expectAllow(&.{ "rev-list", "--count", "HEAD" });
    try expectAllow(&.{ "merge-base", "HEAD", "HEAD" });
    try expectAllow(&.{ "describe", "--always" });
    try expectAllow(&.{ "shortlog", "-sn" });
    try expectAllow(&.{ "ls-tree", "HEAD" });
    try expectAllow(&.{ "cat-file", "-p", "HEAD" });
    try expectAllow(&.{ "cat-file", "-t", "HEAD" });
    try expectAllow(&.{ "cat-file", "--follow-symlinks", "-p", "HEAD:a" });
    try expectAllow(&.{ "cat-file", "--filter=blob:none", "--batch-check" });
    try expectAllow(&.{ "describe", "--tags", "--always" });
    try expectAllow(&.{ "grep", "--text", "foo" });
    try expectAllow(&.{ "grep", "--or", "-e", "a", "-e", "b" });
    try expectAllow(&.{ "diff", "--exit-code", "HEAD" });
    try expectAllow(&.{ "diff", "--text", "HEAD" });
    try expectAllow(&.{ "status", "-s", "-b", "-uall" });
    try expectAllow(&.{ "status", "-h" });
    try expectAllow(&.{ "diff", "-h" });
    try expectAllow(&.{ "grep", "-eFOO", "a" });
    try expectAllow(&.{ "grep", "-neFOO", "a" });
    try expectAllow(&.{ "grep", "-e", "-O", "a" });
    try expectAllow(&.{ "grep", "-e", "-O", "foo" });
    try expectAllow(&.{ "grep", "--regexp=-O", "foo" });
    try expectAllow(&.{ "grep", "-f", "/tmp/pats", "a" });
    try expectAllow(&.{ "grep", "-f/tmp/patsO", "a" });
    try expectAllow(&.{ "grep", "-C2", "a" });
    try expectAllow(&.{ "grep", "-m", "5", "a" });
    try expectAllow(&.{"show-ref"});
    try expectAllow(&.{"for-each-ref"});
    try expectAllow(&.{ "check-ignore", "foo" });
    try expectAllow(&.{ "diff-tree", "HEAD" });
    try expectAllow(&.{ "blame", "src.txt" });

    // `-C` is syntactically allowed only with non-empty value (path containment enforced by resolveAndValidateCPaths).
    try expectAllow(&.{ "-C", "/tmp/work", "status" });
    try expectAllow(&.{ "-C/tmp/work", "status" });
    try expectAllow(&.{ "-C", "sub", "-C", "..", "diff" });
    try expectReject(&.{"-C"});
    try expectReject(&.{ "-C", "", "status" });
    try expectReject(&.{ "-C", "/tmp/work", "commit", "-m", "evil" });
    try expectReject(&.{ "-C", "/tmp/work", "diff", "--ext-diff" });
    try expectReject(&.{ "--version", "-C", "/tmp/work" });

    // Blocked global bypass flags.
    try expectReject(&.{ "--git-dir=/tmp/host/.git", "status" });
    try expectReject(&.{ "--git-dir", "/tmp/host/.git", "status" });
    try expectReject(&.{ "--work-tree=/tmp/host", "status" });
    try expectReject(&.{ "--work-tree", "/tmp/host", "status" });
    try expectReject(&.{ "-c", "core.hooksPath=/tmp", "status" });
    try expectReject(&.{ "-ccore.hooksPath=/tmp", "status" });
    try expectReject(&.{ "--config-env=foo=BAR", "status" });
    try expectReject(&.{ "--config-env", "foo=BAR", "status" });
    try expectReject(&.{ "--bare", "status" });
    try expectReject(&.{ "--namespace=ns", "status" });
    try expectReject(&.{ "--exec-path=/tmp", "status" });
    try expectReject(&.{ "--super-prefix=x", "status" });
    try expectReject(&.{ "--optional-locks", "status" });
    try expectReject(&.{ "--unknown-flag", "status" });
    try expectReject(&.{ "--", "status" });
    try expectReject(&.{ "--no-pager", "reset", "--hard" });

    // Dangerous subcommand flags.
    try expectReject(&.{ "diff", "--output=/tmp/x" });
    try expectReject(&.{ "diff", "--output", "/tmp/x" });
    try expectReject(&.{ "diff", "--ext-diff" });
    try expectReject(&.{ "diff", "--no-index", "a", "b" });
    try expectReject(&.{ "log", "--output=/tmp/x" });
    try expectReject(&.{ "log", "--ext-diff" });
    try expectReject(&.{ "show", "--output", "/tmp/x" });
    try expectReject(&.{ "show", "--ext-diff" });
    try expectReject(&.{ "diff-tree", "--output=/tmp/x" });
    try expectReject(&.{ "diff-tree", "--ext-diff" });
    try expectReject(&.{ "blame", "--output=/tmp/x", "a" });
    try expectReject(&.{ "blame", "--output", "/tmp/x", "a" });
    try expectReject(&.{ "grep", "-O", "sh", "a" });
    try expectReject(&.{ "grep", "-Osh", "a" });
    try expectReject(&.{ "grep", "-nOsh", "a" });
    try expectReject(&.{ "grep", "-iOsh -c x", "a" });
    try expectReject(&.{ "grep", "-lO", "a" });
    try expectReject(&.{ "grep", "-e", "foo", "-nOsh", "a" });
    try expectReject(&.{ "grep", "--open-files-in-pager", "sh", "a" });
    try expectReject(&.{ "grep", "--open-files-in-pager=sh", "a" });
    try expectReject(&.{ "grep", "--no-index", "a" });
    try expectReject(&.{ "grep", "--textconv", "a" });
    try expectReject(&.{ "diff", "--textconv" });
    try expectReject(&.{ "log", "--textconv" });
    try expectReject(&.{ "show", "--textconv", "HEAD" });
    try expectReject(&.{ "diff-tree", "--textconv", "HEAD" });
    try expectReject(&.{ "blame", "--textconv", "a" });
    try expectReject(&.{ "cat-file", "--textconv", "HEAD:a" });
    try expectReject(&.{ "cat-file", "--text", "HEAD:a" });
    try expectReject(&.{ "cat-file", "--textc", "HEAD:a" });
    try expectReject(&.{ "cat-file", "--t", "HEAD:a" });
    try expectReject(&.{ "cat-file", "--filters", "HEAD:a" });
    try expectReject(&.{ "cat-file", "--batch", "--filters" });
    try expectReject(&.{ "grep", "--op=sh", "a" });
    try expectReject(&.{ "grep", "--open-files=sh", "a" });
    try expectReject(&.{ "grep", "--open-files-in-p", "sh", "a" });
    try expectReject(&.{ "grep", "--no-ind", "a" });
    try expectReject(&.{ "grep", "--textc", "a" });
    try expectReject(&.{ "diff", "--ext" });
    try expectReject(&.{ "diff", "--textc" });
    try expectReject(&.{ "diff", "--no-ind", "a", "b" });
    try expectReject(&.{ "rev-list", "--output=/tmp/x", "HEAD" });
    try expectReject(&.{ "rev-list", "--output", "/tmp/x", "HEAD" });
    try expectReject(&.{ "shortlog", "--output=/tmp/x", "HEAD" });
    try expectReject(&.{ "shortlog", "--output", "/tmp/x", "HEAD" });
    try expectReject(&.{ "status", "-v" });
    try expectReject(&.{ "status", "-vv" });
    try expectReject(&.{ "status", "-sv" });
    try expectReject(&.{ "status", "--verbose" });
    try expectReject(&.{ "status", "--verb" });
    try expectReject(&.{ "status", "--help" });
    try expectReject(&.{ "diff", "--help" });
    try expectReject(&.{ "log", "--help" });

    // Value-taking options & unswallowed `--` end-of-options allow flag-like patterns/pathspecs,
    // while swallowed `--` or non-separate-arg flags remain strictly fail-closed.
    try expectAllow(&.{ "grep", "-e", "--output" });
    try expectAllow(&.{ "grep", "-e", "--help", "src.txt" });
    try expectAllow(&.{ "grep", "-ne", "--output", "src.txt" });
    try expectAllow(&.{ "grep", "--threads", "2", "--max-depth", "1", "-e", "--textconv" });
    try expectAllow(&.{ "grep", "foo", "--", "-O", "--output", "--help" });
    try expectAllow(&.{ "grep", "-n", "--", "-Osh", "--open-files-in-pager=sh" });
    try expectAllow(&.{ "log", "-S", "--help" });
    try expectAllow(&.{ "log", "-S", "--output=/tmp/not-a-flag", "-G", "--ext-diff" });
    try expectAllow(&.{ "log", "--grep", "--help", "--author", "--output", "--committer", "--textconv" });
    try expectAllow(&.{ "log", "-L", "1,10:src.zig", "--date", "--help", "--glob", "--output", "--exclude", "--ext-diff" });
    try expectAllow(&.{ "diff", "-S", "--output", "-G", "--help" });
    try expectAllow(&.{ "diff", "--", "--output=/tmp/pathspec" });
    try expectAllow(&.{ "diff", "HEAD", "--", "--output=/tmp/pathspec", "--ext-diff" });
    try expectAllow(&.{ "log", "--oneline", "--", "--ext-diff", "--help" });
    try expectAllow(&.{ "show", "HEAD", "--", "--textconv" });
    try expectAllow(&.{ "blame", "-L", "1,5", "--", "--textconv" });
    try expectAllow(&.{ "cat-file", "--filter", "--textconv", "--batch-check" });
    try expectAllow(&.{ "cat-file", "--", "--filters" });
    try expectAllow(&.{ "cat-file", "--", "--t" });
    try expectAllow(&.{ "status", "--", "-v", "--verbose" });
    try expectAllow(&.{ "rev-list", "--grep", "--output", "HEAD", "--", "--output=/tmp/pathspec" });
    try expectAllow(&.{ "shortlog", "--grep", "--output", "--group", "--help", "HEAD", "--", "--output=/tmp/pathspec" });
    try expectAllow(&.{ "describe", "--match", "--dirty", "--exclude", "--broken", "--", "--dirty" });
    try expectAllow(&.{ "ls-files", "-x", "--help", "--exclude", "--output", "--", "--help" });
    try expectAllow(&.{ "for-each-ref", "--format", "--help", "--exclude", "--output" });
    try expectAllow(&.{ "branch", "--format", "--help", "--list", "--", "--output" });

    // Swallowed `--`, zero-arg/eq-only flags (`--tags`, `--pretty`, `shortlog --committer`), and unknown flags before `--` stay fail-closed!
    try expectReject(&.{ "diff", "-S", "--", "--output=/tmp/pwn" });
    try expectReject(&.{ "log", "-S", "--", "--help" });
    try expectReject(&.{ "log", "--grep", "--", "--ext-diff" });
    try expectReject(&.{ "log", "--tags", "--output=/tmp/pwn" });
    try expectReject(&.{ "log", "--branches", "--output=/tmp/pwn" });
    try expectReject(&.{ "log", "--remotes", "--output=/tmp/pwn" });
    try expectReject(&.{ "log", "--pretty", "--output=/tmp/pwn" });
    try expectReject(&.{ "log", "--format", "--output=/tmp/pwn" });
    try expectReject(&.{ "shortlog", "--committer", "--output=/tmp/pwn", "HEAD" });
    try expectReject(&.{ "shortlog", "-n", "--output=/tmp/pwn", "HEAD" });
    try expectReject(&.{ "diff", "-L", "--output=/tmp/pwn" });
    try expectReject(&.{ "diff", "-U", "--output=/tmp/pwn" });
    try expectReject(&.{ "diff", "--unified", "--output=/tmp/pwn" });
    try expectReject(&.{ "diff", "--relative", "--output=/tmp/pwn" });
    try expectReject(&.{ "diff", "--abbrev", "--output=/tmp/pwn" });
    try expectReject(&.{ "diff", "--unknown-future-opt", "--", "--output=/tmp/pwn" });
    try expectReject(&.{ "grep", "-e", "--", "-Osh" });
    try expectReject(&.{ "grep", "-e", "--", "--open-files-in-pager=sh" });
    try expectReject(&.{ "grep", "-e", "--", "--output=/tmp/pwn" });
    try expectReject(&.{ "grep", "--unknown-future-opt", "--", "-Osh" });
    try expectReject(&.{ "rev-list", "-p", "--ext-diff" });
    try expectReject(&.{ "branch", "--help" });
    try expectReject(&.{ "branch", "--output=/tmp/pwn" });
    try expectReject(&.{ "branch", "--contains", "--", "--help" });
    try expectReject(&.{ "describe", "--dirty" });
    try expectReject(&.{ "describe", "--dir" });
    try expectReject(&.{ "describe", "--di" });
    try expectReject(&.{ "describe", "--broken" });
    try expectReject(&.{ "describe", "--b" });
    try expectReject(&.{ "describe", "--unknown-future-opt", "--", "--dirty" });
    try expectAllow(&.{ "describe", "--", "--dirty" });

    // Branch strict read-only allowlist vs mutating / positional creates.
    try expectAllow(&.{"branch"});
    try expectAllow(&.{ "branch", "--show-current" });
    try expectAllow(&.{ "branch", "--list" });
    try expectAllow(&.{ "branch", "--list", "main*" });
    try expectAllow(&.{ "branch", "--list", "--", "main*" });
    try expectAllow(&.{ "branch", "-a", "-vv", "--no-color", "--no-abbrev", "--no-column", "-i", "-q" });
    try expectAllow(&.{ "branch", "--all", "--remotes", "--verbose", "--color=always", "--abbrev=8", "--column=auto", "--ignore-case", "--quiet" });
    try expectAllow(&.{ "branch", "--merged", "--no-merged" });
    try expectAllow(&.{ "branch", "--merged=HEAD", "--no-merged=HEAD" });
    try expectAllow(&.{ "branch", "--format=%(refname:short)", "--sort=-committerdate" });
    try expectAllow(&.{ "branch", "--format", "%(refname:short)", "--sort", "refname" });
    try expectAllow(&.{ "branch", "--contains", "HEAD", "--no-contains", "HEAD", "--points-at", "HEAD" });
    try expectAllow(&.{ "branch", "--contains=HEAD", "--no-contains=HEAD", "--points-at=HEAD" });
    try expectReject(&.{ "branch", "new-name" });
    try expectReject(&.{ "branch", "--" });
    try expectReject(&.{ "branch", "--merged=HEAD", "new-name" });
    try expectReject(&.{ "branch", "-d", "main" });
    try expectReject(&.{ "branch", "-D", "main" });
    try expectReject(&.{ "branch", "--delete", "main" });
    try expectReject(&.{ "branch", "-f", "main" });
    try expectReject(&.{ "branch", "--force" });
    try expectReject(&.{ "branch", "-m", "a", "b" });
    try expectReject(&.{ "branch", "-M", "a", "b" });
    try expectReject(&.{ "branch", "-c", "a", "b" });
    try expectReject(&.{ "branch", "-C", "a", "b" });
    try expectReject(&.{ "branch", "-u", "origin/main" });
    try expectReject(&.{ "branch", "--set-upstream-to=origin/main" });
    try expectReject(&.{ "branch", "--unset-upstream" });
    try expectReject(&.{ "branch", "--edit-description" });
    try expectReject(&.{ "branch", "--create-reflog" });
    try expectReject(&.{ "branch", "-t" });
    try expectReject(&.{ "branch", "--track" });
    try expectReject(&.{ "branch", "--no-track" });
    try expectReject(&.{ "branch", "-l" });
    try expectReject(&.{ "branch", "--contains" });

    // Bundled short-flag ordering (`grep -ne` vs `-en`, `ls-files -cx` vs `-xc`, `status -sb`, `branch -av`),
    // unambiguous `--hel` / `--out` prefix blocks, and self-correcting reject hints.
    try expectAllow(&.{ "grep", "-ne", "--output" });
    try expectAllow(&.{ "grep", "-inF", "-e", "--help" });
    try expectReject(&.{ "grep", "-en", "--output" });
    try expectReject(&.{ "grep", "-en", "--output=/tmp/pwn" });
    try expectReject(&.{ "grep", "-en", "--out=/tmp/pwn" });
    try expectReject(&.{ "grep", "-en", "-Osh" });
    try expectReject(&.{ "grep", "-en", "--help" });
    try expectAllow(&.{ "ls-files", "-cx", "--output" });
    try expectAllow(&.{ "ls-files", "-co", "--", "--help" });
    try expectReject(&.{ "ls-files", "-xc", "--output" });
    try expectAllow(&.{ "status", "-sb", "--", "-v" });
    try expectAllow(&.{ "status", "-szuall" });
    try expectReject(&.{ "status", "-sbv" });
    try expectAllow(&.{ "branch", "-avr" });
    try expectReject(&.{ "branch", "-ad", "main" });
    try expectAllow(&.{ "ls-tree", "-rt", "HEAD" });
    try expectAllow(&.{ "show-ref", "-ds" });
    try expectAllow(&.{ "check-ignore", "-qv", "foo" });
    try expectAllow(&.{ "blame", "-ln", "--", "--textconv" });
    try expectReject(&.{ "blame", "--hel", "src.zig" });
    try expectReject(&.{ "branch", "--hel" });
    try expectReject(&.{ "status", "--hel" });
    try expectReject(&.{ "diff", "--out=/tmp/pwn" });

    switch (validateArgs(&.{"commit"})) {
        .allow => return error.TestUnexpectedResult,
        .reject => |msg| try std.testing.expect(std.mem.indexOf(u8, msg, "metafs snap") != null),
    }
    switch (validateArgs(&.{"checkout"})) {
        .allow => return error.TestUnexpectedResult,
        .reject => |msg| try std.testing.expect(std.mem.indexOf(u8, msg, "metafs restore") != null),
    }
    switch (validateArgs(&.{"worktree"})) {
        .allow => return error.TestUnexpectedResult,
        .reject => |msg| try std.testing.expect(std.mem.indexOf(u8, msg, "metafs create") != null),
    }
    switch (validateArgs(&.{ "branch", "new-feat" })) {
        .allow => return error.TestUnexpectedResult,
        .reject => |msg| try std.testing.expect(std.mem.indexOf(u8, msg, "metafs export") != null),
    }

    // All mutating / unsafe / unknown subcommands rejected.
    const blocked = [_][]const u8{
        "commit",       "checkout",    "switch",      "reset",      "clean",
        "push",         "pull",        "fetch",       "merge",      "rebase",
        "cherry-pick",  "revert",      "stash",       "add",        "rm",
        "mv",           "restore",     "tag",         "gc",         "prune",
        "repack",       "pack-refs",   "worktree",    "config",     "remote",
        "submodule",    "init",        "clone",       "update-ref", "update-index",
        "write-tree",   "commit-tree", "hash-object", "mktree",     "symbolic-ref",
        "notes",        "replace",     "bisect",      "am",         "apply",
        "format-patch", "maintenance", "fsck",        "reflog",     "my-alias",
    };
    for (blocked) |cmd| {
        try expectReject(&.{cmd});
    }
}

test "resolveRealGitPath skips shim dir and self-referencing symlinks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const shim_dir = try Dir.path.join(gpa, &.{ root, "shim" });
    defer gpa.free(shim_dir);
    const loop_dir = try Dir.path.join(gpa, &.{ root, "loop" });
    defer gpa.free(loop_dir);
    const real_dir = try Dir.path.join(gpa, &.{ root, "real" });
    defer gpa.free(real_dir);
    try Dir.cwd().createDirPath(io, shim_dir);
    try Dir.cwd().createDirPath(io, loop_dir);
    try Dir.cwd().createDirPath(io, real_dir);

    const canon_self = try resolveCanonSelfExe(gpa, io);
    defer gpa.free(canon_self);

    const shim_git = try Dir.path.join(gpa, &.{ shim_dir, "git" });
    defer gpa.free(shim_git);
    try Dir.cwd().symLink(io, canon_self, shim_git, .{});

    const loop_git = try Dir.path.join(gpa, &.{ loop_dir, "git" });
    defer gpa.free(loop_git);
    try Dir.cwd().symLink(io, canon_self, loop_git, .{});

    const fake_real = try Dir.path.join(gpa, &.{ real_dir, "git" });
    defer gpa.free(fake_real);
    try Dir.cwd().writeFile(io, .{ .sub_path = fake_real, .data = "#!/bin/sh\nexit 0\n" });
    const fake_real_z = try gpa.dupeZ(u8, fake_real);
    defer gpa.free(fake_real_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(fake_real_z.ptr, 0o755));

    const path_val = try std.fmt.allocPrint(gpa, "relative/dir:{s}:{s}:{s}", .{ shim_dir, loop_dir, real_dir });
    defer gpa.free(path_val);
    var emap = std.process.Environ.Map.init(gpa);
    defer emap.deinit();
    try emap.put("PATH", path_val);

    const found = try resolveRealGitPath(gpa, io, &emap, shim_dir, canon_self);
    defer gpa.free(found);
    try std.testing.expectEqualStrings(fake_real, found);

    // Without real_dir, must return error.GitNotFound instead of looping back to self.
    const loop_only = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ shim_dir, loop_dir });
    defer gpa.free(loop_only);
    try emap.put("PATH", loop_only);
    try std.testing.expectError(error.GitNotFound, resolveRealGitPath(gpa, io, &emap, shim_dir, canon_self));
}

test "ensureReadonlyGitShim atomically replaces stale symlink with zero leftover tmp" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const metafs_home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(metafs_home);

    const shim_dir = try Dir.path.join(gpa, &.{ metafs_home, "shims", "readonly" });
    defer gpa.free(shim_dir);
    try Dir.cwd().createDirPath(io, shim_dir);

    const git_link = try Dir.path.join(gpa, &.{ shim_dir, "git" });
    defer gpa.free(git_link);
    try Dir.cwd().symLink(io, "/nonexistent/stale/metafs", git_link, .{});

    const returned_dir = try ensureReadonlyGitShim(gpa, io, metafs_home);
    defer gpa.free(returned_dir);
    try std.testing.expectEqualStrings(shim_dir, returned_dir);

    const canon_self = try resolveCanonSelfExe(gpa, io);
    defer gpa.free(canon_self);
    var link_buf: [Dir.max_path_bytes]u8 = undefined;
    const n = try Dir.cwd().readLink(io, git_link, &link_buf);
    try std.testing.expectEqualStrings(canon_self, link_buf[0..n]);

    // Verify no leftover `.git.tmp.*` entries in shim_dir.
    var d = try Dir.cwd().openDir(io, shim_dir, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".git.tmp."));
    }
}

test "ensureRoGitDir creates 0755 dir, 0444 HEAD/commondir, refreshes atomically, skips idempotent, and rejects bad SHA" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const node_dir = try Dir.path.join(gpa, &.{ root, "node1" });
    defer gpa.free(node_dir);
    const common_dir = try Dir.path.join(gpa, &.{ root, "repo.git" });
    defer gpa.free(common_dir);
    try Dir.cwd().createDirPath(io, node_dir);
    try Dir.cwd().createDirPath(io, common_dir);

    const sha_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const sha_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

    // Invalid SHAs return .unavailable without creating ro-gitdir.
    inline for (.{ "", "not-a-sha", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }) |bad_sha| {
        const res = ensureRoGitDir(gpa, io, node_dir, bad_sha, common_dir);
        try std.testing.expect(res == .unavailable);
        try std.testing.expectEqualStrings("RO_GITDIR_UNAVAILABLE", res.unavailable.code);
    }
    const ro_path_expected = try Dir.path.join(gpa, &.{ node_dir, "ro-gitdir" });
    defer gpa.free(ro_path_expected);
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, ro_path_expected, .{}));

    // Initial creation: dir 0755, HEAD and commondir 0444 with exact trailing newlines.
    const r1 = ensureRoGitDir(gpa, io, node_dir, sha_a, common_dir);
    try std.testing.expect(r1 == .ok);
    defer gpa.free(r1.ok);
    const canon_ro = r1.ok;
    const canon_expected = try realPathOwned(gpa, io, ro_path_expected);
    defer gpa.free(canon_expected);
    try std.testing.expectEqualStrings(canon_expected, canon_ro);

    const dir_st = try Dir.cwd().statFile(io, canon_ro, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), dir_st.permissions.toMode() & 0o777);

    const head_path = try Dir.path.join(gpa, &.{ canon_ro, "HEAD" });
    defer gpa.free(head_path);
    const common_file_path = try Dir.path.join(gpa, &.{ canon_ro, "commondir" });
    defer gpa.free(common_file_path);

    const head_st_1 = try Dir.cwd().statFile(io, head_path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), head_st_1.permissions.toMode() & 0o777);
    const common_st_1 = try Dir.cwd().statFile(io, common_file_path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), common_st_1.permissions.toMode() & 0o777);

    const head_data_1 = try Dir.cwd().readFileAlloc(io, head_path, gpa, .limited(128));
    defer gpa.free(head_data_1);
    try std.testing.expectEqualStrings(sha_a ++ "\n", head_data_1);

    const canon_common = try realPathOwned(gpa, io, common_dir);
    defer gpa.free(canon_common);
    const expected_common_data = try std.fmt.allocPrint(gpa, "{s}\n", .{canon_common});
    defer gpa.free(expected_common_data);
    const actual_common_data = try Dir.cwd().readFileAlloc(io, common_file_path, gpa, .limited(Dir.max_path_bytes + 2));
    defer gpa.free(actual_common_data);
    try std.testing.expectEqualStrings(expected_common_data, actual_common_data);

    // Idempotent call skips rewriting both HEAD and commondir (inode unchanged).
    const r2 = ensureRoGitDir(gpa, io, node_dir, sha_a, common_dir);
    try std.testing.expect(r2 == .ok);
    defer gpa.free(r2.ok);
    const head_st_2 = try Dir.cwd().statFile(io, head_path, .{ .follow_symlinks = false });
    const common_st_2 = try Dir.cwd().statFile(io, common_file_path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(head_st_1.inode, head_st_2.inode);
    try std.testing.expectEqual(common_st_1.inode, common_st_2.inode);

    // Atomic refresh A -> B updates HEAD (0444) while keeping commondir untouched.
    const r3 = ensureRoGitDir(gpa, io, node_dir, sha_b, common_dir);
    try std.testing.expect(r3 == .ok);
    defer gpa.free(r3.ok);
    const head_st_3 = try Dir.cwd().statFile(io, head_path, .{ .follow_symlinks = false });
    const common_st_3 = try Dir.cwd().statFile(io, common_file_path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), head_st_3.permissions.toMode() & 0o777);
    try std.testing.expectEqual(common_st_1.inode, common_st_3.inode);
    const head_data_3 = try Dir.cwd().readFileAlloc(io, head_path, gpa, .limited(128));
    defer gpa.free(head_data_3);
    try std.testing.expectEqualStrings(sha_b ++ "\n", head_data_3);

    // Verify no leftover temp files.
    var d = try Dir.cwd().openDir(io, canon_ro, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, "."));
    }

    // Stale fallback when valid ro-gitdir exists and refresh target common_git_dir fails.
    const bad_common = try Dir.path.join(gpa, &.{ root, "missing.git" });
    defer gpa.free(bad_common);
    const r_stale = ensureRoGitDir(gpa, io, node_dir, sha_b, bad_common);
    try std.testing.expect(r_stale == .stale);
    try std.testing.expectEqualStrings("RO_GITDIR_STALE", r_stale.stale.code);

    // Unavailable fallback when no ro-gitdir exists yet and node_dir cannot be created.
    const blocker_file = try Dir.path.join(gpa, &.{ root, "file_blocker" });
    defer gpa.free(blocker_file);
    try Dir.cwd().writeFile(io, .{ .sub_path = blocker_file, .data = "x" });
    const r_unavail = ensureRoGitDir(gpa, io, blocker_file, sha_b, common_dir);
    try std.testing.expect(r_unavail == .unavailable);
    try std.testing.expectEqualStrings("RO_GITDIR_UNAVAILABLE", r_unavail.unavailable.code);
}

test "runExec fails closed with exit 126 when ro-gitdir is missing or corrupt" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const wt = try Dir.path.join(gpa, &.{ root, "work" });
    defer gpa.free(wt);
    const idx = try Dir.path.join(gpa, &.{ root, "index" });
    defer gpa.free(idx);
    const missing_ro = try Dir.path.join(gpa, &.{ root, "missing-ro-gitdir" });
    defer gpa.free(missing_ro);
    const fake_git = try Dir.path.join(gpa, &.{ root, "fake-git" });
    defer gpa.free(fake_git);
    try Dir.cwd().createDirPath(io, wt);
    try Dir.cwd().writeFile(io, .{ .sub_path = fake_git, .data = "#!/bin/sh\nexit 0\n" });

    var emap = std.process.Environ.Map.init(gpa);
    defer emap.deinit();
    try emap.put("METAFS_GIT_SHIM_MODE", "readonly");
    try emap.put("METAFS_GIT_SHIM_GIT_DIR", missing_ro);
    try emap.put("METAFS_GIT_SHIM_WORK_TREE", wt);
    try emap.put("METAFS_GIT_SHIM_INDEX_FILE", idx);
    try emap.put("METAFS_GIT_SHIM_REAL_GIT", fake_git);

    var err_buf: [512]u8 = undefined;
    var err_w: Io.Writer = .fixed(&err_buf);
    const argv = [_][:0]const u8{"status"};
    try std.testing.expectEqual(@as(u8, 126), runExec(gpa, io, &emap, wt, &argv, &err_w));
    try std.testing.expect(std.mem.indexOf(u8, err_w.buffered(), "ro-gitdir") != null);

    // Partial ro-gitdir (HEAD present, commondir missing) also fails closed with 126.
    const partial_ro = try Dir.path.join(gpa, &.{ root, "partial-ro" });
    defer gpa.free(partial_ro);
    try Dir.cwd().createDirPath(io, partial_ro);
    const head_p = try Dir.path.join(gpa, &.{ partial_ro, "HEAD" });
    defer gpa.free(head_p);
    try Dir.cwd().writeFile(io, .{ .sub_path = head_p, .data = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n" });
    try emap.put("METAFS_GIT_SHIM_GIT_DIR", partial_ro);
    err_w = .fixed(&err_buf);
    try std.testing.expectEqual(@as(u8, 126), runExec(gpa, io, &emap, wt, &argv, &err_w));
    try std.testing.expect(std.mem.indexOf(u8, err_w.buffered(), "commondir") != null);

    // Symlink HEAD fails closed with 126.
    const sym_ro = try Dir.path.join(gpa, &.{ root, "sym-ro" });
    defer gpa.free(sym_ro);
    try Dir.cwd().createDirPath(io, sym_ro);
    const sym_head = try Dir.path.join(gpa, &.{ sym_ro, "HEAD" });
    defer gpa.free(sym_head);
    try Dir.cwd().symLink(io, head_p, sym_head, .{});
    const sym_common = try Dir.path.join(gpa, &.{ root, "sym-ro", "commondir" });
    defer gpa.free(sym_common);
    const sym_common_data = try std.fmt.allocPrint(gpa, "{s}\n", .{root});
    defer gpa.free(sym_common_data);
    try Dir.cwd().writeFile(io, .{ .sub_path = sym_common, .data = sym_common_data });
    try emap.put("METAFS_GIT_SHIM_GIT_DIR", sym_ro);
    err_w = .fixed(&err_buf);
    try std.testing.expectEqual(@as(u8, 126), runExec(gpa, io, &emap, wt, &argv, &err_w));
    try std.testing.expect(std.mem.indexOf(u8, err_w.buffered(), "regular file") != null);

    // Symlinked ro-gitdir itself fails closed with 126 (even if target is a valid ro-gitdir).
    const real_ro = try Dir.path.join(gpa, &.{ root, "real-ro" });
    defer gpa.free(real_ro);
    try Dir.cwd().createDirPath(io, real_ro);
    const real_head = try Dir.path.join(gpa, &.{ real_ro, "HEAD" });
    defer gpa.free(real_head);
    try Dir.cwd().writeFile(io, .{ .sub_path = real_head, .data = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n" });
    const real_common = try Dir.path.join(gpa, &.{ real_ro, "commondir" });
    defer gpa.free(real_common);
    try Dir.cwd().writeFile(io, .{ .sub_path = real_common, .data = sym_common_data });

    const sym_ro_dir = try Dir.path.join(gpa, &.{ root, "sym-ro-dir" });
    defer gpa.free(sym_ro_dir);
    try Dir.cwd().symLink(io, real_ro, sym_ro_dir, .{});
    try emap.put("METAFS_GIT_SHIM_GIT_DIR", sym_ro_dir);
    err_w = .fixed(&err_buf);
    try std.testing.expectEqual(@as(u8, 126), runExec(gpa, io, &emap, wt, &argv, &err_w));
    try std.testing.expect(std.mem.indexOf(u8, err_w.buffered(), "not a directory") != null);

    // Trailing slash on symlinked ro-gitdir is also rejected.
    const sym_ro_dir_slash = try std.fmt.allocPrint(gpa, "{s}/", .{sym_ro_dir});
    defer gpa.free(sym_ro_dir_slash);
    try emap.put("METAFS_GIT_SHIM_GIT_DIR", sym_ro_dir_slash);
    err_w = .fixed(&err_buf);
    try std.testing.expectEqual(@as(u8, 126), runExec(gpa, io, &emap, wt, &argv, &err_w));
    try std.testing.expect(std.mem.indexOf(u8, err_w.buffered(), "not a directory") != null);
}

test "injectedFlagsForSubcommand neutralizes rev-list, shortlog, grep, blame, and diff family" {
    const rev_list = injectedFlagsForSubcommand(&.{ "--no-pager", "rev-list", "HEAD" }).?;
    try std.testing.expectEqual(@as(usize, 1), rev_list.subcmd_idx);
    try std.testing.expectEqual(@as(usize, 2), rev_list.flags.len);
    try std.testing.expectEqualStrings("--no-ext-diff", rev_list.flags[0]);
    try std.testing.expectEqualStrings("--no-textconv", rev_list.flags[1]);

    const shortlog = injectedFlagsForSubcommand(&.{ "shortlog", "-sn", "HEAD" }).?;
    try std.testing.expectEqual(@as(usize, 0), shortlog.subcmd_idx);
    try std.testing.expectEqual(@as(usize, 2), shortlog.flags.len);
    try std.testing.expectEqualStrings("--no-ext-diff", shortlog.flags[0]);
    try std.testing.expectEqualStrings("--no-textconv", shortlog.flags[1]);

    const grep_plan = injectedFlagsForSubcommand(&.{ "grep", "needle" }).?;
    try std.testing.expectEqual(@as(usize, 0), grep_plan.subcmd_idx);
    try std.testing.expectEqual(@as(usize, 1), grep_plan.flags.len);
    try std.testing.expectEqualStrings("--no-textconv", grep_plan.flags[0]);

    const blame_plan = injectedFlagsForSubcommand(&.{ "blame", "a.zig" }).?;
    try std.testing.expectEqual(@as(usize, 1), blame_plan.flags.len);
    try std.testing.expectEqualStrings("--no-textconv", blame_plan.flags[0]);

    const diff_plan = injectedFlagsForSubcommand(&.{ "diff", "HEAD" }).?;
    try std.testing.expectEqual(@as(usize, 2), diff_plan.flags.len);
    const c_diff_plan = injectedFlagsForSubcommand(&.{ "-C", "sub", "-C", "..", "diff", "HEAD" }).?;
    try std.testing.expectEqual(@as(usize, 4), c_diff_plan.subcmd_idx);
    try std.testing.expectEqualStrings("--no-ext-diff", c_diff_plan.flags[0]);
    try std.testing.expectEqualStrings("--no-textconv", c_diff_plan.flags[1]);
    const c_grep_plan = injectedFlagsForSubcommand(&.{ "-Csub", "grep", "needle" }).?;
    try std.testing.expectEqual(@as(usize, 1), c_grep_plan.subcmd_idx);
    try std.testing.expectEqualStrings("--no-textconv", c_grep_plan.flags[0]);
    try std.testing.expect(injectedFlagsForSubcommand(&.{"status"}) == null);
    try std.testing.expect(injectedFlagsForSubcommand(&.{"--version"}) == null);
}

test "resolveAndValidateCPaths enforces canonical containment across chained -C and symlinks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const wt = try Dir.path.join(gpa, &.{ root, "work" });
    defer gpa.free(wt);
    const sub = try Dir.path.join(gpa, &.{ wt, "a", "b" });
    defer gpa.free(sub);
    const sibling = try Dir.path.join(gpa, &.{ root, "work-evil" });
    defer gpa.free(sibling);
    const outside = try Dir.path.join(gpa, &.{ root, "outside" });
    defer gpa.free(outside);
    try Dir.cwd().createDirPath(io, sub);
    try Dir.cwd().createDirPath(io, sibling);
    try Dir.cwd().createDirPath(io, outside);

    const sym_out = try Dir.path.join(gpa, &.{ wt, "sym-out" });
    defer gpa.free(sym_out);
    try Dir.cwd().symLink(io, outside, sym_out, .{});

    const expectCAllow = struct {
        fn call(a: std.mem.Allocator, io_arg: Io, args: []const []const u8, cwd_c: []const u8, wt_c: []const u8) !void {
            switch (resolveAndValidateCPaths(a, io_arg, args, cwd_c, wt_c)) {
                .allow => {},
                .reject => |r| {
                    std.debug.print("unexpected -C reject for {any}: {s}\n", .{ args, r });
                    return error.TestUnexpectedResult;
                },
            }
        }
    }.call;
    const expectCReject = struct {
        fn call(a: std.mem.Allocator, io_arg: Io, args: []const []const u8, cwd_c: []const u8, wt_c: []const u8) !void {
            switch (resolveAndValidateCPaths(a, io_arg, args, cwd_c, wt_c)) {
                .allow => {
                    std.debug.print("unexpected -C allow for {any}\n", .{args});
                    return error.TestUnexpectedResult;
                },
                .reject => {},
            }
        }
    }.call;

    try expectCAllow(gpa, io, &.{"status"}, wt, wt);
    try expectCAllow(gpa, io, &.{ "-C", wt, "ls-files" }, wt, wt);
    try expectCAllow(gpa, io, &.{ "-C", "a", "-C", "b", "-C", "../..", "status" }, wt, wt);
    try expectCAllow(gpa, io, &.{ "-Ca", "-Cb", "diff" }, wt, wt);
    try expectCAllow(gpa, io, &.{ "-C", "..", "status" }, sub, wt);
    try expectCReject(gpa, io, &.{ "-C", "..", "status" }, wt, wt);
    try expectCReject(gpa, io, &.{ "-C", "a", "-C", "../..", "status" }, wt, wt);
    try expectCReject(gpa, io, &.{ "-C", sibling, "status" }, wt, wt);
    try expectCReject(gpa, io, &.{ "-C", sym_out, "status" }, wt, wt);
    try expectCReject(gpa, io, &.{ "-C", "nonexistent", "status" }, wt, wt);
    try expectCReject(gpa, io, &.{ "-C", "", "status" }, wt, wt);
    try expectCReject(gpa, io, &.{"-C"}, wt, wt);
}

test "ensureRoGitDir rejects symlinked ro-gitdir as unavailable" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const node_dir = try Dir.path.join(gpa, &.{ root, "node-sym" });
    defer gpa.free(node_dir);
    const real_target = try Dir.path.join(gpa, &.{ root, "real-target" });
    defer gpa.free(real_target);
    const common_dir = try Dir.path.join(gpa, &.{ root, "repo.git" });
    defer gpa.free(common_dir);
    try Dir.cwd().createDirPath(io, node_dir);
    try Dir.cwd().createDirPath(io, real_target);
    try Dir.cwd().createDirPath(io, common_dir);

    const sym_ro = try Dir.path.join(gpa, &.{ node_dir, "ro-gitdir" });
    defer gpa.free(sym_ro);
    try Dir.cwd().symLink(io, real_target, sym_ro, .{});

    const sha_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const res = ensureRoGitDir(gpa, io, node_dir, sha_a, common_dir);
    try std.testing.expect(res == .unavailable);
    try std.testing.expectEqualStrings("RO_GITDIR_UNAVAILABLE", res.unavailable.code);

    // Ensure symlink target was not populated with HEAD/commondir.
    const leaked_head = try Dir.path.join(gpa, &.{ real_target, "HEAD" });
    defer gpa.free(leaked_head);
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, leaked_head, .{}));
}

test "buildScrubbedEnv scrubs pre-existing GIT_* vars and pins GIT_OPTIONAL_LOCKS, GIT_NO_LAZY_FETCH, GIT_TERMINAL_PROMPT" {
    const gpa = std.testing.allocator;
    var emap = std.process.Environ.Map.init(gpa);
    defer emap.deinit();
    try emap.put("PATH", "/tmp/shim:/usr/bin:/bin");
    try emap.put("HOME", "/tmp/home");
    try emap.put("GIT_OPTIONAL_LOCKS", "1");
    try emap.put("GIT_NO_LAZY_FETCH", "0");
    try emap.put("GIT_TERMINAL_PROMPT", "1");
    try emap.put("GIT_CONFIG_COUNT", "1");
    try emap.put("METAFS_GIT_SHIM_MODE", "readonly");
    try emap.put("PAGER", "less");

    var envp = try buildScrubbedEnv(gpa, &emap, "/tmp/shim", "/tmp/ro", "/tmp/wt", "/tmp/idx");
    defer {
        for (envp.items) |item| gpa.free(item);
        envp.deinit(gpa);
    }

    var count_optional_locks: usize = 0;
    var count_no_lazy_fetch: usize = 0;
    var count_terminal_prompt: usize = 0;
    var saw_path = false;
    var saw_home = false;
    for (envp.items) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry, "GIT_CONFIG_COUNT="));
        try std.testing.expect(!std.mem.startsWith(u8, entry, "METAFS_GIT_SHIM_"));
        try std.testing.expect(!std.mem.startsWith(u8, entry, "PAGER="));
        if (std.mem.startsWith(u8, entry, "GIT_OPTIONAL_LOCKS=")) {
            count_optional_locks += 1;
            try std.testing.expectEqualStrings("GIT_OPTIONAL_LOCKS=0", entry);
        } else if (std.mem.startsWith(u8, entry, "GIT_NO_LAZY_FETCH=")) {
            count_no_lazy_fetch += 1;
            try std.testing.expectEqualStrings("GIT_NO_LAZY_FETCH=1", entry);
        } else if (std.mem.startsWith(u8, entry, "GIT_TERMINAL_PROMPT=")) {
            count_terminal_prompt += 1;
            try std.testing.expectEqualStrings("GIT_TERMINAL_PROMPT=0", entry);
        } else if (std.mem.startsWith(u8, entry, "PATH=")) {
            saw_path = true;
            try std.testing.expectEqualStrings("PATH=/usr/bin:/bin", entry);
        } else if (std.mem.eql(u8, entry, "HOME=/tmp/home")) {
            saw_home = true;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), count_optional_locks);
    try std.testing.expectEqual(@as(usize, 1), count_no_lazy_fetch);
    try std.testing.expectEqual(@as(usize, 1), count_terminal_prompt);
    try std.testing.expect(saw_path);
    try std.testing.expect(saw_home);
}
