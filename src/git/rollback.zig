//! Historical checkout (`fork --at <ckpt>`) and 4-class rollback with anti-stale
//! timestamp bump (DESIGN.md §5.3, §5.4, Astra #4, Fable F4).

const std = @import("std");
const core = @import("core");
const runner = @import("runner.zig");
const seeds = @import("seeds.zig");
const Io = std.Io;
const Dir = Io.Dir;

pub const RollbackOptions = struct {
    target_commit_sha: []const u8,
    clean_build: bool = false,
    dry_run: bool = false,
    /// Optional highest artifact mtime observed before rollback (Astra #4).
    artifact_max_mtime_ns: ?i128 = null,
};

pub const RollbackFileAction = enum {
    restore,
    delete,
    preserve,
};

pub const RollbackFileEntry = struct {
    rel_path: []u8,
    class: core.RollbackFileClass,
    action: RollbackFileAction,
};

pub const RollbackReport = struct {
    target_commit_sha: [40]u8,
    dry_run: bool,
    tracked_restored: u64 = 0,
    tracked_deleted: u64 = 0,
    seeds_preserved: u64 = 0,
    post_clone_ignored_preserved: u64 = 0,
    ephemeral_preserved: u64 = 0,
    ephemeral_deleted: u64 = 0,
    untracked_deleted: u64 = 0,
    bumped_mtime_ns: i128 = 0,
    files: []RollbackFileEntry = &.{},

    pub fn deinit(self: *RollbackReport, allocator: std.mem.Allocator) void {
        for (self.files) |entry| {
            allocator.free(entry.rel_path);
        }
        if (self.files.len > 0) {
            allocator.free(self.files);
        }
        self.* = undefined;
    }
};

fn setFileMtimeNs(io: Io, abs_path: []const u8, mtime_ns: i128) !void {
    const st = Dir.cwd().statFile(io, abs_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (st.kind != .file) return;

    const ts: Io.Timestamp = .fromNanoseconds(@intCast(mtime_ns));
    try Dir.cwd().setTimestamps(io, abs_path, .{
        .follow_symlinks = false,
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = ts },
    });
}

fn collectNullSeparatedSet(
    allocator: std.mem.Allocator,
    raw: []const u8,
) !std.StringHashMapUnmanaged(void) {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    errdefer freeStringSet(allocator, &set);

    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        const norm = runner.normalizeRelPath(rec);
        if (norm.len == 0 or set.contains(norm)) continue;
        const dup = try allocator.dupe(u8, norm);
        errdefer allocator.free(dup);
        try set.put(allocator, dup, {});
    }
    return set;
}

fn freeStringSet(allocator: std.mem.Allocator, set: *std.StringHashMapUnmanaged(void)) void {
    var it = set.keyIterator();
    while (it.next()) |k| allocator.free(k.*);
    set.deinit(allocator);
}

fn isPathOrParentOfAny(rel_path: []const u8, candidates: []const []const u8) bool {
    const norm = runner.normalizeRelPath(rel_path);
    for (candidates) |raw_cand| {
        const cand = runner.normalizeRelPath(raw_cand);
        if (cand.len == 0) continue;
        if (seeds.matchesPathPattern(norm, cand)) return true;
        // Also protect parent directories that contain a seed/ephemeral path.
        if (cand.len > norm.len and
            std.mem.startsWith(u8, cand, norm) and
            cand[norm.len] == '/')
        {
            return true;
        }
    }
    return false;
}

fn deleteEntryNoFollow(allocator: std.mem.Allocator, io: Io, work_tree: []const u8, rel_path: []const u8) !void {
    const abs_path = try Dir.path.join(allocator, &.{ work_tree, rel_path });
    defer allocator.free(abs_path);

    const st = Dir.cwd().statFile(io, abs_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (st.kind == .directory) {
        try Dir.cwd().deleteTree(io, abs_path);
    } else {
        Dir.cwd().deleteFile(io, abs_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
}

fn pruneEmptyParents(
    allocator: std.mem.Allocator,
    io: Io,
    work_tree: []const u8,
    rel_path: []const u8,
    seed_rel_paths: []const []const u8,
    ephemeral_rel_paths: []const []const u8,
) void {
    var current = Dir.path.dirname(rel_path);
    while (current) |dir_rel| {
        if (dir_rel.len == 0 or std.mem.eql(u8, dir_rel, ".")) break;
        if (isPathOrParentOfAny(dir_rel, seed_rel_paths)) break;
        if (isPathOrParentOfAny(dir_rel, ephemeral_rel_paths)) break;

        const abs_dir = Dir.path.join(allocator, &.{ work_tree, dir_rel }) catch break;
        defer allocator.free(abs_dir);
        Dir.cwd().deleteDir(io, abs_dir) catch break;
        current = Dir.path.dirname(dir_rel);
    }
}

/// Checks out `commit_sha` into `env.work_tree` using the external index (`fork --at <ckpt>`),
/// bumping mtime of all checked-out regular files to `now()`.
pub fn checkoutCommitToWorkTree(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    commit_sha: []const u8,
) !void {
    const sha = runner.parseShaHex(commit_sha) orelse return error.InvalidSha;

    if (Dir.path.dirname(env.index_file)) |parent| {
        if (parent.len > 0) try Dir.cwd().createDirPath(io, parent);
    }
    try Dir.cwd().createDirPath(io, env.work_tree);

    {
        var rt_res = try runner.runExtGit(allocator, io, env, &.{ "read-tree", &sha }, false);
        defer rt_res.deinit(allocator);
        if (rt_res.exit_code != 0) return error.GitFailed;
    }

    {
        var co_res = try runner.runExtGit(allocator, io, env, &.{ "checkout-index", "-a", "-f" }, false);
        defer co_res.deinit(allocator);
        if (co_res.exit_code != 0) return error.GitFailed;
    }

    const now_ns: i128 = @intCast(Io.Clock.real.now(io).toNanoseconds());
    var ls_res = try runner.runExtGit(allocator, io, env, &.{ "ls-files", "-z" }, true);
    defer ls_res.deinit(allocator);
    if (ls_res.exit_code != 0) return error.GitFailed;

    var it = std.mem.splitScalar(u8, ls_res.stdout, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        const abs_path = try Dir.path.join(allocator, &.{ env.work_tree, rec });
        defer allocator.free(abs_path);
        try setFileMtimeNs(io, abs_path, now_ns);
    }
}

/// Rolls `env.work_tree` back to `opts.target_commit_sha` enforcing the 4-class file disposition
/// table and anti-stale timestamp bump (`max(now, artifact_max_mtime + 1s)`).
pub fn rollbackWorkspace(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    opts: RollbackOptions,
    seed_rel_paths: []const []const u8,
    ephemeral_rel_paths: []const []const u8,
) !RollbackReport {
    const target_sha = runner.parseShaHex(opts.target_commit_sha) orelse return error.InvalidSha;

    const now_ns: i128 = @intCast(Io.Clock.real.now(io).toNanoseconds());
    const artifact_floor_ns: i128 = if (opts.artifact_max_mtime_ns) |am|
        am + 1_000_000_000
    else
        0;
    const bumped_mtime_ns: i128 = @max(now_ns, artifact_floor_ns);

    // 1. Files in target commit tree.
    var target_res = try runner.runBareGit(
        allocator,
        io,
        env.git_dir,
        &.{ "ls-tree", "-r", "--name-only", "-z", &target_sha },
        true,
        env.base_environ,
    );
    defer target_res.deinit(allocator);
    if (target_res.exit_code != 0) return error.GitFailed;

    var target_set = try collectNullSeparatedSet(allocator, target_res.stdout);
    defer freeStringSet(allocator, &target_set);

    // 2. Files currently tracked in the workspace index.
    var tracked_res = try runner.runExtGit(allocator, io, env, &.{ "ls-files", "-z" }, true);
    defer tracked_res.deinit(allocator);
    if (tracked_res.exit_code != 0) return error.GitFailed;

    var current_tracked_set = try collectNullSeparatedSet(allocator, tracked_res.stdout);
    defer freeStringSet(allocator, &current_tracked_set);

    // 3. Untracked non-ignored files.
    var untracked_res = try runner.runExtGit(
        allocator,
        io,
        env,
        &.{ "ls-files", "--others", "--exclude-standard", "-z" },
        true,
    );
    defer untracked_res.deinit(allocator);
    if (untracked_res.exit_code != 0) return error.GitFailed;

    // 4. Ignored files/dirs (collapsed via --directory).
    var ignored_res = try runner.runExtGit(
        allocator,
        io,
        env,
        &.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z" },
        true,
    );
    defer ignored_res.deinit(allocator);
    if (ignored_res.exit_code != 0) return error.GitFailed;

    var report: RollbackReport = .{
        .target_commit_sha = target_sha,
        .dry_run = opts.dry_run,
        .bumped_mtime_ns = bumped_mtime_ns,
    };

    var entries: std.ArrayList(RollbackFileEntry) = .empty;
    errdefer {
        for (entries.items) |entry| allocator.free(entry.rel_path);
        entries.deinit(allocator);
    }

    var to_delete_tracked: std.ArrayList([]const u8) = .empty;
    defer to_delete_tracked.deinit(allocator);
    var to_delete_untracked: std.ArrayList([]const u8) = .empty;
    defer to_delete_untracked.deinit(allocator);
    var to_delete_ephemeral: std.ArrayList([]const u8) = .empty;
    defer to_delete_ephemeral.deinit(allocator);

    // Classify tracked files to restore (every path in target tree).
    {
        var it = target_set.keyIterator();
        while (it.next()) |key| {
            const rel = key.*;
            report.tracked_restored += 1;
            const dup = try allocator.dupe(u8, rel);
            errdefer allocator.free(dup);
            try entries.append(allocator, .{
                .rel_path = dup,
                .class = .tracked,
                .action = .restore,
            });
        }
    }

    // Classify tracked files absent in target tree -> delete.
    {
        var it = current_tracked_set.keyIterator();
        while (it.next()) |key| {
            const rel = key.*;
            if (target_set.contains(rel)) continue;
            report.tracked_deleted += 1;
            try to_delete_tracked.append(allocator, rel);
            const dup = try allocator.dupe(u8, rel);
            errdefer allocator.free(dup);
            try entries.append(allocator, .{
                .rel_path = dup,
                .class = .tracked,
                .action = .delete,
            });
        }
    }

    // Classify untracked non-ignored files.
    {
        var seen_untracked: std.StringHashMapUnmanaged(void) = .empty;
        defer seen_untracked.deinit(allocator);

        var it = std.mem.splitScalar(u8, untracked_res.stdout, 0);
        while (it.next()) |raw| {
            const rel = runner.normalizeRelPath(raw);
            if (rel.len == 0 or seen_untracked.contains(rel)) continue;
            try seen_untracked.put(allocator, rel, {});

            if (seeds.matchesAnyPattern(rel, ephemeral_rel_paths)) {
                if (opts.clean_build) {
                    report.ephemeral_deleted += 1;
                    try to_delete_ephemeral.append(allocator, rel);
                } else {
                    report.ephemeral_preserved += 1;
                }
                continue;
            }
            if (isPathOrParentOfAny(rel, seed_rel_paths)) {
                report.seeds_preserved += 1;
                const dup = try allocator.dupe(u8, rel);
                errdefer allocator.free(dup);
                try entries.append(allocator, .{
                    .rel_path = dup,
                    .class = .inherited_seed,
                    .action = .preserve,
                });
                continue;
            }

            report.untracked_deleted += 1;
            try to_delete_untracked.append(allocator, rel);
            const dup = try allocator.dupe(u8, rel);
            errdefer allocator.free(dup);
            try entries.append(allocator, .{
                .rel_path = dup,
                .class = .untracked,
                .action = .delete,
            });
        }
    }

    // Classify ignored entries (ephemeral / inherited_seed / post_clone_ignored).
    {
        var seen_ignored: std.StringHashMapUnmanaged(void) = .empty;
        defer seen_ignored.deinit(allocator);

        var it = std.mem.splitScalar(u8, ignored_res.stdout, 0);
        while (it.next()) |raw| {
            const rel = runner.normalizeRelPath(raw);
            if (rel.len == 0 or seen_ignored.contains(rel)) continue;
            try seen_ignored.put(allocator, rel, {});

            if (seeds.matchesAnyPattern(rel, ephemeral_rel_paths)) {
                if (opts.clean_build) {
                    report.ephemeral_deleted += 1;
                    try to_delete_ephemeral.append(allocator, rel);
                } else {
                    report.ephemeral_preserved += 1;
                }
                continue;
            }
            if (isPathOrParentOfAny(rel, seed_rel_paths)) {
                report.seeds_preserved += 1;
                const dup = try allocator.dupe(u8, rel);
                errdefer allocator.free(dup);
                try entries.append(allocator, .{
                    .rel_path = dup,
                    .class = .inherited_seed,
                    .action = .preserve,
                });
                continue;
            }

            report.post_clone_ignored_preserved += 1;
            const dup = try allocator.dupe(u8, rel);
            errdefer allocator.free(dup);
            try entries.append(allocator, .{
                .rel_path = dup,
                .class = .post_clone_ignored,
                .action = .preserve,
            });
        }
    }

    if (!opts.dry_run) {
        for (to_delete_tracked.items) |rel| {
            try deleteEntryNoFollow(allocator, io, env.work_tree, rel);
        }
        for (to_delete_untracked.items) |rel| {
            try deleteEntryNoFollow(allocator, io, env.work_tree, rel);
        }
        if (opts.clean_build) {
            for (to_delete_ephemeral.items) |rel| {
                try deleteEntryNoFollow(allocator, io, env.work_tree, rel);
            }
        }

        // Restore target tree and index.
        {
            var rt_res = try runner.runExtGit(allocator, io, env, &.{ "read-tree", &target_sha }, false);
            defer rt_res.deinit(allocator);
            if (rt_res.exit_code != 0) return error.GitFailed;
        }
        {
            var co_res = try runner.runExtGit(allocator, io, env, &.{ "checkout-index", "-a", "-f" }, false);
            defer co_res.deinit(allocator);
            if (co_res.exit_code != 0) return error.GitFailed;
        }

        // Prune empty parent directories left by deletions (never removing seed/ephemeral dirs).
        for (to_delete_tracked.items) |rel| {
            pruneEmptyParents(allocator, io, env.work_tree, rel, seed_rel_paths, ephemeral_rel_paths);
        }
        for (to_delete_untracked.items) |rel| {
            pruneEmptyParents(allocator, io, env.work_tree, rel, seed_rel_paths, ephemeral_rel_paths);
        }

        // Anti-stale mtime bump across all restored/existing tracked files.
        var it = target_set.keyIterator();
        while (it.next()) |key| {
            const abs_path = try Dir.path.join(allocator, &.{ env.work_tree, key.* });
            defer allocator.free(abs_path);
            try setFileMtimeNs(io, abs_path, bumped_mtime_ns);
        }
    }

    report.files = try entries.toOwnedSlice(allocator);
    return report;
}
