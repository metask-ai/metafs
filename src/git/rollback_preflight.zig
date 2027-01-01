//! Pre-mutation rollback safety preflight (`preflightVerifyCleanCheckoutPaths`):
//! verifies target tree paths against preserved seeds, post-clone gitignored files,
//! ephemeral build outputs, symlink escapes, non-directory blockers, unexpected
//! blocking directories, and gitlinks — recording the exact conflicting path on failure.

const builtin = @import("builtin");
const std = @import("std");
const worktree_fd = @import("worktree_fd.zig");
const unicode_fold = @import("unicode_fold.zig");
const fs_matcher = @import("fs_matcher.zig");

const Io = std.Io;
const Dir = Io.Dir;
const InodeType = worktree_fd.InodeType;
const ICaseStringSet = unicode_fold.ICaseStringSet;
const ICaseDirIndex = unicode_fold.ICaseDirIndex;
const TrackedModeMap = fs_matcher.TrackedModeMap;
const TargetEntry = fs_matcher.TargetEntry;
const FsMatcher = fs_matcher.FsMatcher;
const PreservedLookupCache = fs_matcher.PreservedLookupCache;
const DeletableCtx = fs_matcher.DeletableCtx;

pub const PreservedConflictError = error{
    PreservedSeedConflict,
    PreservedIgnoredConflict,
    PreservedBuildConflict,
};

pub fn recordConflictPath(
    allocator: std.mem.Allocator,
    out_conflict_path: ?*?[]u8,
    rel_path: []const u8,
) std.mem.Allocator.Error!void {
    const slot = out_conflict_path orelse return;
    if (slot.* != null) return;
    slot.* = try allocator.dupe(u8, rel_path);
}

/// Classifies an existing on-disk non-tracked entry at `rel_path` (`want_inode`) that would be
/// overwritten or replaced by checking out a target commit entry or creating a target parent dir.
/// Returns a distinct conflict error when the entry is a preserved seed, preserved post-clone
/// gitignored entry (`!ctx.clean_ignored`), or preserved ephemeral entry (`!ctx.clean_build`),
/// recording the resolved relative path in `out_conflict_path`.
pub fn classifyPreservedCollision(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    ctx: DeletableCtx,
    rel_path: []const u8,
    want_inode: InodeType,
    kind: Io.File.Kind,
    out_conflict_path: ?*?[]u8,
) (std.mem.Allocator.Error || PreservedConflictError)!?PreservedConflictError {
    var resolved_opt = try fs_matcher.resolveOnDiskRelPathAndInodes(allocator, io, root_dir, rel_path, ctx.ignore_case);
    defer if (resolved_opt) |*r| r.deinit(allocator);
    const disk_rel = if (resolved_opt) |r| r.disk_rel else rel_path;
    const chain_inodes: []const InodeType = if (resolved_opt) |r| r.inodes else &.{want_inode};

    // 1. Ephemeral policy (`exclude_dirs` / `warm_dirs`): preserved when `!clean_build`, replaceable when `clean_build`.
    var is_ephemeral = try fs_matcher.matchesAnyPatternForFs(allocator, rel_path, ctx.ephemeral_policy_paths, ctx.ignore_case);
    if (!is_ephemeral and !std.mem.eql(u8, disk_rel, rel_path)) {
        is_ephemeral = try fs_matcher.matchesAnyPatternForFs(allocator, disk_rel, ctx.ephemeral_policy_paths, ctx.ignore_case);
    }
    if (!is_ephemeral and (ctx.ignore_case or (comptime builtin.os.tag == .macos)) and ctx.ephemeral_policy_paths.len > 0) {
        if (!ctx.cache.eph_inodes_loaded) {
            try fs_matcher.populateLiteralCandidateInodes(allocator, io, root_dir, ctx.ephemeral_policy_paths, &ctx.cache.eph_inodes);
            ctx.cache.eph_inodes_loaded = true;
        }
        for (chain_inodes) |ino| {
            if (ctx.cache.eph_inodes.contains(ino)) {
                is_ephemeral = true;
                break;
            }
        }
    }
    if (is_ephemeral) {
        if (!ctx.clean_build) {
            try recordConflictPath(allocator, out_conflict_path, disk_rel);
            return error.PreservedBuildConflict;
        }
        return null;
    }

    // 2. Inherited workspace seeds: ALWAYS survive restore (even under `--clean-ignored` / `--clean-build`).
    if (ctx.seed_rel_paths.len > 0) {
        var is_seed = try fs_matcher.matchesAnyPatternForFs(allocator, rel_path, ctx.seed_rel_paths, ctx.ignore_case);
        if (!is_seed and !std.mem.eql(u8, disk_rel, rel_path)) {
            is_seed = try fs_matcher.matchesAnyPatternForFs(allocator, disk_rel, ctx.seed_rel_paths, ctx.ignore_case);
        }
        if (!is_seed and (ctx.ignore_case or (comptime builtin.os.tag == .macos))) {
            for (chain_inodes) |ino| {
                if (ctx.seed_inodes.contains(ino)) {
                    is_seed = true;
                    break;
                }
            }
        }
        if (is_seed) {
            try recordConflictPath(allocator, out_conflict_path, disk_rel);
            return error.PreservedSeedConflict;
        }
    }

    // 3. Post-clone gitignored files/symlinks: any on-disk `.file`/`.sym_link` that is neither
    //    currently tracked nor listed in `ls-files --others --exclude-standard` (`untracked_set`)
    //    is excluded by `.gitignore` / `.git/info/exclude` / global excludes.
    if (kind == .file or kind == .sym_link) {
        const is_untracked_non_ignored = try fs_matcher.isUntrackedNonIgnoredOrAlias(
            allocator,
            io,
            root_dir,
            ctx,
            rel_path,
            disk_rel,
            want_inode,
        );
        if (!is_untracked_non_ignored) {
            if (!ctx.clean_ignored) {
                try recordConflictPath(allocator, out_conflict_path, disk_rel);
                return error.PreservedIgnoredConflict;
            }
            return null;
        }
    }

    return null;
}

/// Validates every parent component of `rel_path` with `O_NOFOLLOW`.
/// Returns `true` when every parent directory currently exists on disk as a real directory,
/// or `false` when an ancestor does not exist yet or is an allowed outgoing non-directory entry
/// (`file -> dir` / `symlink -> dir` transition).
pub fn checkParentDirSafe(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    checked_dirs: *std.StringHashMapUnmanaged(void),
    ctx: DeletableCtx,
    for_target_checkout: bool,
    out_conflict_path: ?*?[]u8,
) !bool {
    const trimmed = worktree_fd.validateRelPathStrict(rel_path) catch |err| {
        if (err == error.SymlinkEscape) try recordConflictPath(allocator, out_conflict_path, rel_path);
        return err;
    };
    const parent_rel = Dir.path.dirname(trimmed) orelse return true;
    if (parent_rel.len == 0 or std.mem.eql(u8, parent_rel, ".")) return true;
    if (checked_dirs.contains(parent_rel)) return true;

    var cur = root_dir;
    var cur_owned = false;
    defer if (cur_owned) cur.close(io);

    var prefix_end: usize = 0;
    var it = std.mem.splitScalar(u8, parent_rel, '/');
    while (it.next()) |comp| {
        prefix_end = if (prefix_end == 0) comp.len else prefix_end + 1 + comp.len;
        const prefix_rel = parent_rel[0..prefix_end];

        const next = cur.openDir(io, comp, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => return false,
            error.SymLinkLoop, error.NotDir => {
                const st = cur.statFile(io, comp, .{ .follow_symlinks = false }) catch |st_err| switch (st_err) {
                    error.FileNotFound => return false,
                    else => return st_err,
                };
                if (st.kind == .sym_link) {
                    // Reject any symlink replacing a directory that currently tracks descendants.
                    if (ctx.current_tracked_ancestors.contains(prefix_rel) or
                        (ctx.ignore_case and ctx.current_tracked_icase_ancestors.contains(prefix_rel)))
                    {
                        try recordConflictPath(allocator, out_conflict_path, prefix_rel);
                        return error.SymlinkEscape;
                    }
                    if (for_target_checkout) {
                        if (fs_matcher.isNonDirScheduledForDelete(ctx, prefix_rel) or
                            fs_matcher.isNonDirScheduledForDeleteByInode(io, root_dir, ctx, prefix_rel, st.inode))
                        {
                            return false;
                        }
                        if (try classifyPreservedCollision(allocator, io, root_dir, ctx, prefix_rel, st.inode, st.kind, out_conflict_path)) |conflict_err| {
                            return conflict_err;
                        }
                    }
                    try recordConflictPath(allocator, out_conflict_path, prefix_rel);
                    return error.SymlinkEscape;
                }
                if (for_target_checkout) {
                    // Allow `file -> dir` transition iff the blocking non-dir entry will be deleted.
                    if (fs_matcher.isNonDirScheduledForDelete(ctx, prefix_rel) or
                        fs_matcher.isNonDirScheduledForDeleteByInode(io, root_dir, ctx, prefix_rel, st.inode))
                    {
                        return false;
                    }
                    if (try classifyPreservedCollision(allocator, io, root_dir, ctx, prefix_rel, st.inode, st.kind, out_conflict_path)) |conflict_err| {
                        return conflict_err;
                    }
                    try recordConflictPath(allocator, out_conflict_path, prefix_rel);
                    return error.NotDir;
                }
                // For outgoing tracked/untracked checks, a non-symlink file that already replaced
                // an ancestor directory on disk is not a symlink escape.
                return false;
            },
            else => return err,
        };
        if (cur_owned) cur.close(io);
        cur = next;
        cur_owned = true;
    }

    const dup = try allocator.dupe(u8, parent_rel);
    {
        errdefer allocator.free(dup);
        try checked_dirs.put(allocator, dup, {});
    }
    return true;
}

pub fn verifyDirTreeAllDeletable(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    dir: Dir,
    dir_rel: []const u8,
    ctx: DeletableCtx,
    ancestor_covered_by_deletable_ignored: bool,
    depth: usize,
    out_conflict_path: ?*?[]u8,
) !void {
    if (depth > worktree_fd.max_dir_walk_depth) {
        try recordConflictPath(allocator, out_conflict_path, dir_rel);
        return error.UnexpectedDirectory;
    }
    var covered_by_deletable_ignored = ancestor_covered_by_deletable_ignored or
        fs_matcher.isPathCoveredByAnyDirOrExact(dir_rel, ctx.deletable_ignored);
    var dir_blocked_by_inode = false;
    if (worktree_fd.statRelAtRootNoFollow(io, root_dir, dir_rel)) |dir_st| {
        if (ctx.seed_inodes.contains(dir_st.inode) or
            (!ctx.clean_build and ctx.ephemeral_inodes.contains(dir_st.inode)))
        {
            dir_blocked_by_inode = true;
        }
        if (!covered_by_deletable_ignored and ctx.deletable_ignored_inodes.contains(dir_st.inode)) {
            covered_by_deletable_ignored = true;
        }
    }

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        const child_rel = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_rel, entry.name });
        defer allocator.free(child_rel);

        if (std.ascii.eqlIgnoreCase(entry.name, ".git")) {
            try recordConflictPath(allocator, out_conflict_path, child_rel);
            return error.UnexpectedDirectory;
        }

        var child_inode: ?InodeType = null;
        const kind: Io.File.Kind = switch (entry.kind) {
            .unknown => blk: {
                const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                child_inode = st.inode;
                break :blk st.kind;
            },
            else => entry.kind,
        };

        if (kind == .directory) {
            var sub = worktree_fd.openChildDirNoFollow(io, dir, entry.name) catch |err| {
                if (err == error.SymlinkEscape) try recordConflictPath(allocator, out_conflict_path, child_rel);
                return err;
            };
            defer sub.close(io);
            try verifyDirTreeAllDeletable(allocator, io, root_dir, sub, child_rel, ctx, covered_by_deletable_ignored, depth + 1, out_conflict_path);
        } else if (kind == .file or kind == .sym_link) {
            if (ctx.fs_matcher.isSeedPathOrParent(allocator, child_rel)) {
                try recordConflictPath(allocator, out_conflict_path, child_rel);
                return error.UnexpectedDirectory;
            }
            if (!ctx.clean_build and ctx.fs_matcher.matchesEphemeral(allocator, child_rel)) {
                try recordConflictPath(allocator, out_conflict_path, child_rel);
                return error.UnexpectedDirectory;
            }
            if (!covered_by_deletable_ignored and !fs_matcher.isNonDirScheduledForDelete(ctx, child_rel)) {
                if (child_inode == null) {
                    const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => return err,
                    };
                    child_inode = st.inode;
                }
                if (fs_matcher.isNonDirScheduledForDeleteByInode(io, root_dir, ctx, child_rel, child_inode)) {
                    continue;
                }
                try recordConflictPath(allocator, out_conflict_path, child_rel);
                return error.UnexpectedDirectory;
            }
        } else if (worktree_fd.isEphemeralSpecialKind(kind)) {
            if (ctx.fs_matcher.isSeedPathOrParent(allocator, child_rel)) {
                try recordConflictPath(allocator, out_conflict_path, child_rel);
                return error.UnexpectedDirectory;
            }
            if (!ctx.clean_build and ctx.fs_matcher.matchesEphemeral(allocator, child_rel)) {
                try recordConflictPath(allocator, out_conflict_path, child_rel);
                return error.UnexpectedDirectory;
            }
        } else {
            try recordConflictPath(allocator, out_conflict_path, child_rel);
            return error.UnexpectedDirectory;
        }
    }

    if (dir_blocked_by_inode or
        ctx.fs_matcher.isSeedPathOrParent(allocator, dir_rel) or
        (!ctx.clean_build and ctx.fs_matcher.isEphemeralPathOrParent(allocator, dir_rel)))
    {
        try recordConflictPath(allocator, out_conflict_path, dir_rel);
        return error.UnexpectedDirectory;
    }
}

pub fn classifyOutgoingTrackedNonDirLeaf(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    ctx: DeletableCtx,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    target_ancestors: *const std.StringHashMapUnmanaged(void),
    target_icase_dirs: *const ICaseDirIndex,
    target_ancestor_inodes: *std.AutoHashMapUnmanaged(InodeType, void),
    target_ancestors_loaded: *bool,
    out_conflict_path: ?*?[]u8,
) !bool {
    var ph = worktree_fd.openParentDirNoFollow(io, root_dir, rel_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        error.SymlinkEscape => {
            try recordConflictPath(allocator, out_conflict_path, rel_path);
            return err;
        },
        else => return err,
    };
    defer ph.deinit(io);

    const st = ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    if (st.kind != .directory) return false;

    if (try fs_matcher.isTargetAncestorDir(
        allocator,
        io,
        root_dir,
        target_map,
        target_ancestors,
        target_icase_dirs,
        target_ancestor_inodes,
        target_ancestors_loaded,
        ctx.ignore_case,
        rel_path,
        st.inode,
    )) {
        return false;
    }

    var leaf_dir = worktree_fd.openChildDirNoFollow(io, ph.dir, ph.leaf) catch |err| {
        if (err == error.SymlinkEscape) try recordConflictPath(allocator, out_conflict_path, rel_path);
        return err;
    };
    defer leaf_dir.close(io);
    try verifyDirTreeAllDeletable(allocator, io, root_dir, leaf_dir, rel_path, ctx, false, 0, out_conflict_path);
    return true;
}

/// Validates a target entry (`file`, `symlink`, or `gitlink`/`tree`):
/// - If `rel_path` is currently a directory on disk where target expects a non-dir leaf
///   (`dir -> file` / `dir -> symlink` rollback), permits it iff every entry under that directory
///   is scheduled to be deleted by this rollback.
/// - If `rel_path` (or a case/NFC-NFD alias on APFS) currently exists on disk as a non-tracked
///   preserved seed, preserved gitignored entry (`!clean_ignored`), or preserved ephemeral build
///   entry (`!clean_build`), fails closed before any disk or index mutation.
pub fn checkTargetEntrySafe(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    target_is_dir_like: bool,
    ctx: DeletableCtx,
    out_conflict_path: ?*?[]u8,
) !void {
    var ph = worktree_fd.openParentDirNoFollow(io, root_dir, rel_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        error.SymlinkEscape => {
            try recordConflictPath(allocator, out_conflict_path, rel_path);
            return err;
        },
        else => return err,
    };
    defer ph.deinit(io);

    const st = ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };

    if (st.kind == .directory) {
        if (!target_is_dir_like) {
            var leaf_dir = worktree_fd.openChildDirNoFollow(io, ph.dir, ph.leaf) catch |err| {
                if (err == error.SymlinkEscape) try recordConflictPath(allocator, out_conflict_path, rel_path);
                return err;
            };
            defer leaf_dir.close(io);
            try verifyDirTreeAllDeletable(allocator, io, root_dir, leaf_dir, rel_path, ctx, false, 0, out_conflict_path);
        }
        return;
    }

    if (try fs_matcher.isCurrentlyTrackedOrAlias(allocator, io, root_dir, ctx, rel_path, st.inode, false)) {
        return;
    }
    if (try classifyPreservedCollision(allocator, io, root_dir, ctx, rel_path, st.inode, st.kind, out_conflict_path)) |conflict_err| {
        return conflict_err;
    }
}

pub const PreflightParams = struct {
    current_tracked: *const TrackedModeMap,
    current_tracked_ancestors: *const std.StringHashMapUnmanaged(void),
    current_tracked_icase_ancestors: *const ICaseStringSet,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    target_ancestors: *const std.StringHashMapUnmanaged(void),
    target_icase_dirs: *const ICaseDirIndex,
    target_ancestor_inodes: *std.AutoHashMapUnmanaged(InodeType, void),
    target_ancestors_loaded: *bool,
    untracked_set: *const std.StringHashMapUnmanaged(void),
    deletable_ignored: []const []const u8,
    fs_matcher: *const FsMatcher,
    seed_rel_paths: []const []const u8,
    ephemeral_policy_paths: []const []const u8,
    seed_inodes: *const std.AutoHashMapUnmanaged(InodeType, void),
    ephemeral_inodes: *const std.AutoHashMapUnmanaged(InodeType, void),
    deletable_ignored_inodes: *const std.AutoHashMapUnmanaged(InodeType, void),
    clean_build: bool,
    clean_ignored: bool,
    ignore_case: bool,
    out_conflict_path: ?*?[]u8 = null,
};

/// Pre-validates symlink containment, preserved seed/ignored/build collisions, unexpected
/// blocking directories, gitlinks, and file-to-dir transitions BEFORE `git add -A` or any
/// index/worktree mutation. Populates `params.out_conflict_path` on any conflict error.
pub fn preflightVerifyCleanCheckoutPaths(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    params: PreflightParams,
    outgoing_dir_shells: *std.ArrayList([]const u8),
) !void {
    var checked_dirs: std.StringHashMapUnmanaged(void) = .empty;
    defer fs_matcher.freeStringSet(allocator, &checked_dirs);
    var preserved_cache: PreservedLookupCache = .{};
    defer preserved_cache.deinit(allocator);

    const del_ctx: DeletableCtx = .{
        .allocator = allocator,
        .current_tracked = params.current_tracked,
        .current_tracked_ancestors = params.current_tracked_ancestors,
        .current_tracked_icase_ancestors = params.current_tracked_icase_ancestors,
        .target_map = params.target_map,
        .untracked_set = params.untracked_set,
        .deletable_ignored = params.deletable_ignored,
        .fs_matcher = params.fs_matcher,
        .seed_rel_paths = params.seed_rel_paths,
        .ephemeral_policy_paths = params.ephemeral_policy_paths,
        .seed_inodes = params.seed_inodes,
        .ephemeral_inodes = params.ephemeral_inodes,
        .deletable_ignored_inodes = params.deletable_ignored_inodes,
        .clean_build = params.clean_build,
        .clean_ignored = params.clean_ignored,
        .ignore_case = params.ignore_case,
        .cache = &preserved_cache,
    };

    var t_it = params.target_map.iterator();
    while (t_it.next()) |kv| {
        const rel = kv.key_ptr.*;
        const parent_is_dir = try checkParentDirSafe(allocator, io, root_dir, rel, &checked_dirs, del_ctx, true, params.out_conflict_path);
        if (parent_is_dir) {
            try checkTargetEntrySafe(allocator, io, root_dir, rel, kv.value_ptr.isDirLike(), del_ctx, params.out_conflict_path);
        }
    }

    var c_it = params.current_tracked.iterator();
    while (c_it.next()) |kv| {
        const rel = kv.key_ptr.*;
        const is_dir_like = kv.value_ptr.*;
        const parent_is_dir = try checkParentDirSafe(allocator, io, root_dir, rel, &checked_dirs, del_ctx, false, params.out_conflict_path);
        if (parent_is_dir and !is_dir_like and !params.target_map.contains(rel) and !params.target_ancestors.contains(rel)) {
            if (try classifyOutgoingTrackedNonDirLeaf(
                allocator,
                io,
                root_dir,
                rel,
                del_ctx,
                params.target_map,
                params.target_ancestors,
                params.target_icase_dirs,
                params.target_ancestor_inodes,
                params.target_ancestors_loaded,
                params.out_conflict_path,
            )) {
                try outgoing_dir_shells.append(allocator, rel);
            }
        }
    }

    var u_it = params.untracked_set.keyIterator();
    while (u_it.next()) |key| {
        _ = try checkParentDirSafe(allocator, io, root_dir, key.*, &checked_dirs, del_ctx, false, params.out_conflict_path);
    }
}

test "rollbackWorkspace pre-cached seed_inodes preserves multiple untracked and gitignored seed inode aliases in O(1)" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const runner = @import("runner.zig");
    const seeds = @import("seeds.zig");
    const rollback = @import("rollback.zig");
    const rollback_verify = @import("rollback_verify.zig");

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(root_path);

    const git_dir = try Dir.path.join(gpa, &.{ root_path, "repo.git" });
    defer gpa.free(git_dir);
    const ws_path = try Dir.path.join(gpa, &.{ root_path, "work" });
    defer gpa.free(ws_path);
    const index_path = try Dir.path.join(gpa, &.{ root_path, "meta", "index" });
    defer gpa.free(index_path);

    try Dir.cwd().createDirPath(io, git_dir);
    try Dir.cwd().createDirPath(io, ws_path);
    const meta_dir = try Dir.path.join(gpa, &.{ root_path, "meta" });
    defer gpa.free(meta_dir);
    try Dir.cwd().createDirPath(io, meta_dir);

    {
        var r = try runner.runBareGit(gpa, io, git_dir, &.{ "init", "--bare" }, false, null);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    const env: runner.GitEnv = .{
        .git_dir = git_dir,
        .work_tree = ws_path,
        .index_file = index_path,
    };

    const gi_abs = try Dir.path.join(gpa, &.{ ws_path, ".gitignore" });
    defer gpa.free(gi_abs);
    const keep_abs = try Dir.path.join(gpa, &.{ ws_path, "keep.txt" });
    defer gpa.free(keep_abs);
    try Dir.cwd().writeFile(io, .{ .sub_path = gi_abs, .data = "*.secret\n.env\n" });
    try Dir.cwd().writeFile(io, .{ .sub_path = keep_abs, .data = "v1\n" });

    {
        var add_r = try runner.runExtGit(gpa, io, env, &.{ "add", "-A" }, false);
        defer add_r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), add_r.exit_code);
    }
    const base_sha: [40]u8 = blk: {
        var wt = try runner.runExtGit(gpa, io, env, &.{"write-tree"}, false);
        defer wt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), wt.exit_code);
        const tree_sha = runner.parseShaHex(wt.stdout).?;
        var ct = try runner.runBareGit(gpa, io, git_dir, &.{ "commit-tree", &tree_sha, "-m", "base" }, false, null);
        defer ct.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ct.exit_code);
        break :blk runner.parseShaHex(ct.stdout).?;
    };

    const cfg_dir = try Dir.path.join(gpa, &.{ ws_path, "cfg" });
    defer gpa.free(cfg_dir);
    try Dir.cwd().createDirPath(io, cfg_dir);

    const seed_env_z = try std.fmt.allocPrintSentinel(gpa, "{s}/.env", .{ws_path}, 0);
    defer gpa.free(seed_env_z);
    const seed_tok_z = try std.fmt.allocPrintSentinel(gpa, "{s}/cfg/api.secret", .{ws_path}, 0);
    defer gpa.free(seed_tok_z);
    const seed_pub_z = try std.fmt.allocPrintSentinel(gpa, "{s}/cfg/local_seed.cfg", .{ws_path}, 0);
    defer gpa.free(seed_pub_z);
    try Dir.cwd().writeFile(io, .{ .sub_path = seed_env_z, .data = "ENV=1\n" });
    try Dir.cwd().writeFile(io, .{ .sub_path = seed_tok_z, .data = "TOK=2\n" });
    try Dir.cwd().writeFile(io, .{ .sub_path = seed_pub_z, .data = "PUB=3\n" });

    const untracked_alias_1_z = try std.fmt.allocPrintSentinel(gpa, "{s}/alias_one.untracked", .{ws_path}, 0);
    defer gpa.free(untracked_alias_1_z);
    const untracked_alias_2_z = try std.fmt.allocPrintSentinel(gpa, "{s}/cfg/alias_two.untracked", .{ws_path}, 0);
    defer gpa.free(untracked_alias_2_z);
    const ignored_alias_1_z = try std.fmt.allocPrintSentinel(gpa, "{s}/alias_three.secret", .{ws_path}, 0);
    defer gpa.free(ignored_alias_1_z);
    const ignored_alias_2_z = try std.fmt.allocPrintSentinel(gpa, "{s}/cfg/alias_four.secret", .{ws_path}, 0);
    defer gpa.free(ignored_alias_2_z);
    try rollback_verify.createPosixHardLinkForTest(seed_env_z, untracked_alias_1_z);
    try rollback_verify.createPosixHardLinkForTest(seed_pub_z, untracked_alias_2_z);
    try rollback_verify.createPosixHardLinkForTest(seed_env_z, ignored_alias_1_z);
    try rollback_verify.createPosixHardLinkForTest(seed_tok_z, ignored_alias_2_z);

    const del_u1 = try Dir.path.join(gpa, &.{ ws_path, "junk_u1.tmp" });
    defer gpa.free(del_u1);
    const del_u2 = try Dir.path.join(gpa, &.{ ws_path, "junk_u2.tmp" });
    defer gpa.free(del_u2);
    const del_i1 = try Dir.path.join(gpa, &.{ ws_path, "junk_i1.secret" });
    defer gpa.free(del_i1);
    const del_i2 = try Dir.path.join(gpa, &.{ ws_path, "junk_i2.secret" });
    defer gpa.free(del_i2);
    try Dir.cwd().writeFile(io, .{ .sub_path = del_u1, .data = "del\n" });
    try Dir.cwd().writeFile(io, .{ .sub_path = del_u2, .data = "del\n" });
    try Dir.cwd().writeFile(io, .{ .sub_path = del_i1, .data = "del\n" });
    try Dir.cwd().writeFile(io, .{ .sub_path = del_i2, .data = "del\n" });

    const ignore_case = runner.probeWorkTreeIgnoreCase(io, ws_path);
    const ignore_unicode_norm = ignore_case or (comptime builtin.os.tag == .macos);
    const seed_list: []const []const u8 = if (ignore_case)
        &.{ ".ENV", "CFG/API.SECRET", "CFG/LOCAL_SEED.CFG" }
    else
        &.{ ".env", "cfg/api.secret", "cfg/local_seed.cfg" };

    var rep = try rollback.rollbackWorkspace(
        gpa,
        io,
        env,
        .{ .target_commit_sha = &base_sha, .clean_ignored = true },
        seed_list,
        seeds.default_ephemeral_patterns,
    );
    defer rep.deinit(gpa);

    try std.testing.expect(runner.pathExistsNoFollow(io, seed_env_z));
    try std.testing.expect(runner.pathExistsNoFollow(io, seed_tok_z));
    try std.testing.expect(runner.pathExistsNoFollow(io, seed_pub_z));
    try std.testing.expect(!runner.pathExistsNoFollow(io, del_u1));
    try std.testing.expect(!runner.pathExistsNoFollow(io, del_u2));
    try std.testing.expect(!runner.pathExistsNoFollow(io, del_i1));
    try std.testing.expect(!runner.pathExistsNoFollow(io, del_i2));

    if (ignore_case or ignore_unicode_norm) {
        try std.testing.expectEqual(@as(u64, 7), rep.seeds_preserved);
        try std.testing.expectEqual(@as(u64, 2), rep.untracked_deleted);
        try std.testing.expectEqual(@as(u64, 2), rep.post_clone_ignored_deleted);
        try std.testing.expect(runner.pathExistsNoFollow(io, untracked_alias_1_z));
        try std.testing.expect(runner.pathExistsNoFollow(io, untracked_alias_2_z));
        try std.testing.expect(runner.pathExistsNoFollow(io, ignored_alias_1_z));
        try std.testing.expect(runner.pathExistsNoFollow(io, ignored_alias_2_z));
    } else {
        try std.testing.expectEqual(@as(u64, 3), rep.seeds_preserved);
    }
}
