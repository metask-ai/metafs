//! Pre-mutation rollback safety preflight (`preflightVerifyCleanCheckoutPaths`):
//! verifies target tree paths against preserved seeds, post-clone gitignored files,
//! ephemeral build outputs, symlink escapes, non-directory blockers, and unexpected
//! blocking directories using FD-anchored `(st_dev, st_ino)` (`DevIno`) sets.

const builtin = @import("builtin");
const std = @import("std");
const core = @import("core");
const worktree_fd = @import("worktree_fd.zig");
const unicode_fold = @import("unicode_fold.zig");
const fs_matcher = @import("fs_matcher.zig");

const Io = std.Io;
const Dir = Io.Dir;
const pm = core.policy_match;
const DevIno = worktree_fd.DevIno;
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

pub fn classifyPreservedCollision(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    ctx: DeletableCtx,
    rel_path: []const u8,
    want_st: worktree_fd.StatDevIno,
    out_conflict_path: ?*?[]u8,
) (std.mem.Allocator.Error || PreservedConflictError)!?PreservedConflictError {
    var resolved_opt = try fs_matcher.resolveOnDiskRelPathAndInodes(allocator, io, root_dir, rel_path, ctx.ignore_case);
    defer if (resolved_opt) |*r| r.deinit(allocator);
    const disk_rel = if (resolved_opt) |r| r.disk_rel else rel_path;
    const chain_inodes: []const DevIno = if (resolved_opt) |r| r.inodes else &.{want_st.dev_ino};

    // 1. Ephemeral policy (`exclude_dirs` / `warm_dirs`).
    var is_ephemeral = pm.matchesAnyPatternMode(rel_path, ctx.ephemeral_policy_paths, ctx.ignore_case) or
        (!std.mem.eql(u8, disk_rel, rel_path) and pm.matchesAnyPatternMode(disk_rel, ctx.ephemeral_policy_paths, ctx.ignore_case));
    if (!is_ephemeral and (ctx.ignore_case or (comptime builtin.os.tag == .macos)) and ctx.ephemeral_policy_paths.len > 0) {
        if (!ctx.cache.eph_inodes_loaded) {
            try fs_matcher.populateLiteralCandidateInodes(allocator, io, root_dir, ctx.ephemeral_policy_paths, &ctx.cache.eph_inodes);
            ctx.cache.eph_inodes_loaded = true;
        }
        for (chain_inodes) |di| {
            if (ctx.cache.eph_inodes.contains(di)) {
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

    // 2. Inherited workspace seeds: ALWAYS survive restore.
    if (ctx.seed_rel_paths.len > 0) {
        var is_seed = pm.matchesAnyPatternMode(rel_path, ctx.seed_rel_paths, ctx.ignore_case) or
            (!std.mem.eql(u8, disk_rel, rel_path) and pm.matchesAnyPatternMode(disk_rel, ctx.seed_rel_paths, ctx.ignore_case));
        if (!is_seed and (ctx.ignore_case or (comptime builtin.os.tag == .macos))) {
            for (chain_inodes) |di| {
                if (ctx.seed_inodes.contains(di)) {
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

    // 3. Post-clone gitignored files/symlinks.
    if (want_st.kind == .file or want_st.kind == .sym_link) {
        const is_untracked_non_ignored = try fs_matcher.isUntrackedNonIgnoredOrAlias(
            allocator,
            io,
            root_dir,
            ctx,
            rel_path,
            disk_rel,
            want_st,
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
                const st = worktree_fd.fstatatLeafNoFollow(io, cur, comp) orelse return false;
                if (st.kind == .sym_link) {
                    if (ctx.current_tracked_ancestors.contains(prefix_rel) or
                        (ctx.ignore_case and ctx.current_tracked_icase_ancestors.contains(prefix_rel)))
                    {
                        try recordConflictPath(allocator, out_conflict_path, prefix_rel);
                        return error.SymlinkEscape;
                    }
                    if (for_target_checkout) {
                        if (fs_matcher.isNonDirScheduledForDelete(ctx, prefix_rel) or
                            fs_matcher.isNonDirScheduledForDeleteByInode(io, root_dir, ctx, prefix_rel, st.dev_ino))
                        {
                            return false;
                        }
                        if (try classifyPreservedCollision(allocator, io, root_dir, ctx, prefix_rel, st, out_conflict_path)) |conflict_err| {
                            return conflict_err;
                        }
                    }
                    try recordConflictPath(allocator, out_conflict_path, prefix_rel);
                    return error.SymlinkEscape;
                }
                if (for_target_checkout) {
                    if (fs_matcher.isNonDirScheduledForDelete(ctx, prefix_rel) or
                        fs_matcher.isNonDirScheduledForDeleteByInode(io, root_dir, ctx, prefix_rel, st.dev_ino))
                    {
                        return false;
                    }
                    if (try classifyPreservedCollision(allocator, io, root_dir, ctx, prefix_rel, st, out_conflict_path)) |conflict_err| {
                        return conflict_err;
                    }
                    try recordConflictPath(allocator, out_conflict_path, prefix_rel);
                    return error.NotDir;
                }
                return false;
            },
            else => return err,
        };
        if (cur_owned) cur.close(io);
        cur = next;
        cur_owned = true;
    }

    const dup = try allocator.dupe(u8, parent_rel);
    errdefer allocator.free(dup);
    try checked_dirs.put(allocator, dup, {});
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
    if (worktree_fd.statDirDevIno(io, dir)) |dir_di| {
        if (ctx.seed_inodes.contains(dir_di) or
            (!ctx.clean_build and ctx.ephemeral_inodes.contains(dir_di)))
        {
            dir_blocked_by_inode = true;
        }
        if (!covered_by_deletable_ignored and ctx.deletable_ignored_inodes.contains(dir_di)) {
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

        var child_di: ?DevIno = null;
        const kind: Io.File.Kind = switch (entry.kind) {
            .unknown => blk: {
                const st = worktree_fd.fstatatLeafNoFollow(io, dir, entry.name) orelse continue;
                child_di = st.dev_ino;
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
                if (child_di == null) {
                    const st = worktree_fd.fstatatLeafNoFollow(io, dir, entry.name) orelse continue;
                    child_di = st.dev_ino;
                }
                if (fs_matcher.isNonDirScheduledForDeleteByInode(io, root_dir, ctx, child_rel, child_di)) {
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
    target_ancestor_inodes: *std.AutoHashMapUnmanaged(DevIno, void),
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

    const st = worktree_fd.fstatatLeafNoFollow(io, ph.dir, ph.leaf) orelse return false;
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
        st.dev_ino,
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

    const st = worktree_fd.fstatatLeafNoFollow(io, ph.dir, ph.leaf) orelse return;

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

    if (try fs_matcher.isCurrentlyTrackedOrAlias(allocator, io, root_dir, ctx, rel_path, st, false)) {
        return;
    }
    if (try classifyPreservedCollision(allocator, io, root_dir, ctx, rel_path, st, out_conflict_path)) |conflict_err| {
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
    target_ancestor_inodes: *std.AutoHashMapUnmanaged(DevIno, void),
    target_ancestors_loaded: *bool,
    untracked_set: *const std.StringHashMapUnmanaged(void),
    deletable_ignored: []const []const u8,
    fs_matcher: *const FsMatcher,
    seed_rel_paths: []const []const u8,
    ephemeral_policy_paths: []const []const u8,
    seed_inodes: *const std.AutoHashMapUnmanaged(DevIno, void),
    ephemeral_inodes: *const std.AutoHashMapUnmanaged(DevIno, void),
    deletable_ignored_inodes: *const std.AutoHashMapUnmanaged(DevIno, void),
    clean_build: bool,
    clean_ignored: bool,
    ignore_case: bool,
    out_conflict_path: ?*?[]u8 = null,
};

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
