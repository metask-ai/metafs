//! Git `-z` index/tree parsers, case/Unicode-folded seed & ephemeral pattern matcher,
//! FD-anchored on-disk path/inode resolution, and deletion eligibility classifiers.

const builtin = @import("builtin");
const std = @import("std");
const runner = @import("runner.zig");
const seeds = @import("seeds.zig");
const worktree_fd = @import("worktree_fd.zig");
const unicode_fold = @import("unicode_fold.zig");

const Io = std.Io;
const Dir = Io.Dir;
const InodeType = worktree_fd.InodeType;
const ICaseStringSet = unicode_fold.ICaseStringSet;
const ICaseStringMap = unicode_fold.ICaseStringMap;
const ICaseDirIndex = unicode_fold.ICaseDirIndex;

pub const TrackedModeMap = std.StringHashMapUnmanaged(bool); // value: true if gitlink/dir (160000/040000)

pub const TargetEntry = struct {
    mode: []const u8,
    obj_type: []const u8,
    sha: [40]u8,

    pub fn isDirLike(self: TargetEntry) bool {
        return std.mem.eql(u8, self.mode, "160000") or std.mem.eql(u8, self.mode, "040000");
    }
};

pub fn freeStringSet(allocator: std.mem.Allocator, set: *std.StringHashMapUnmanaged(void)) void {
    var it = set.keyIterator();
    while (it.next()) |k| allocator.free(k.*);
    set.deinit(allocator);
}

pub fn freeTrackedModeMap(allocator: std.mem.Allocator, map: *TrackedModeMap) void {
    var it = map.keyIterator();
    while (it.next()) |k| allocator.free(k.*);
    map.deinit(allocator);
}

pub fn freeTargetMap(allocator: std.mem.Allocator, map: *std.StringHashMapUnmanaged(TargetEntry)) void {
    var it = map.iterator();
    while (it.next()) |kv| {
        allocator.free(kv.key_ptr.*);
        allocator.free(kv.value_ptr.mode);
        allocator.free(kv.value_ptr.obj_type);
    }
    map.deinit(allocator);
}

pub fn collectNullSeparatedSet(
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
        {
            errdefer allocator.free(dup);
            try set.put(allocator, dup, {});
        }
    }
    return set;
}

pub fn parseLsFilesStageZ(allocator: std.mem.Allocator, raw: []const u8) !TrackedModeMap {
    var map: TrackedModeMap = .empty;
    errdefer freeTrackedModeMap(allocator, &map);

    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        const tab_idx = std.mem.indexOfScalar(u8, rec, '\t') orelse continue;
        const meta = rec[0..tab_idx];
        const norm = runner.normalizeRelPath(rec[tab_idx + 1 ..]);
        if (norm.len == 0) continue;
        const sp_idx = std.mem.indexOfScalar(u8, meta, ' ') orelse continue;
        const mode = meta[0..sp_idx];
        const is_dir_like = std.mem.eql(u8, mode, "160000") or std.mem.eql(u8, mode, "040000");

        if (map.getPtr(norm)) |existing| {
            if (is_dir_like) existing.* = true;
            continue;
        }
        const dup = try allocator.dupe(u8, norm);
        {
            errdefer allocator.free(dup);
            try map.put(allocator, dup, is_dir_like);
        }
    }
    return map;
}

pub fn parseLsTreeZ(allocator: std.mem.Allocator, raw: []const u8) !std.StringHashMapUnmanaged(TargetEntry) {
    var map: std.StringHashMapUnmanaged(TargetEntry) = .empty;
    errdefer freeTargetMap(allocator, &map);

    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        const tab_idx = std.mem.indexOfScalar(u8, rec, '\t') orelse continue;
        const meta = rec[0..tab_idx];
        const norm = runner.normalizeRelPath(rec[tab_idx + 1 ..]);
        if (norm.len == 0) continue;

        const sp1 = std.mem.indexOfScalar(u8, meta, ' ') orelse continue;
        const sp2 = std.mem.indexOfScalarPos(u8, meta, sp1 + 1, ' ') orelse continue;
        const mode_str = meta[0..sp1];
        const type_str = meta[sp1 + 1 .. sp2];
        const sha_str = meta[sp2 + 1 ..];
        const sha = runner.parseShaHex(sha_str) orelse return error.InvalidSha;

        if (map.contains(norm)) continue;
        try map.ensureUnusedCapacity(allocator, 1);
        {
            const key_dup = try allocator.dupe(u8, norm);
            errdefer allocator.free(key_dup);
            const mode_dup = try allocator.dupe(u8, mode_str);
            errdefer allocator.free(mode_dup);
            const type_dup = try allocator.dupe(u8, type_str);

            map.putAssumeCapacityNoClobber(key_dup, .{
                .mode = mode_dup,
                .obj_type = type_dup,
                .sha = sha,
            });
        }
    }
    return map;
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

fn prefoldPatternSlice(
    arena: std.mem.Allocator,
    raw_list: []const []const u8,
    ignore_case: bool,
    ignore_unicode_norm: bool,
) std.mem.Allocator.Error![]const []const u8 {
    if (raw_list.len == 0 or (!ignore_case and !ignore_unicode_norm)) return &.{};
    const out = try arena.alloc([]const u8, raw_list.len);
    for (raw_list, 0..) |p, idx| {
        out[idx] = try unicode_fold.foldRelPathOwned(arena, p, ignore_case, ignore_unicode_norm);
    }
    return out;
}

/// Pre-folded pattern matcher unifying case-insensitive and Unicode-canonical-equivalent
/// (`NFD` + Planes 0–16 case folding) matching for inherited seeds and ephemeral policies.
pub const FsMatcher = struct {
    ignore_case: bool,
    ignore_unicode_norm: bool,
    raw_seeds: []const []const u8,
    raw_ephemeral: []const []const u8,
    raw_ephemeral_policy: []const []const u8,
    folded_seeds: []const []const u8 = &.{},
    folded_ephemeral: []const []const u8 = &.{},
    folded_ephemeral_policy: []const []const u8 = &.{},

    pub fn init(
        arena: std.mem.Allocator,
        ignore_case: bool,
        ignore_unicode_norm: bool,
        seed_rel_paths: []const []const u8,
        ephemeral_rel_paths: []const []const u8,
        ephemeral_policy_paths: []const []const u8,
    ) std.mem.Allocator.Error!FsMatcher {
        return .{
            .ignore_case = ignore_case,
            .ignore_unicode_norm = ignore_unicode_norm,
            .raw_seeds = seed_rel_paths,
            .raw_ephemeral = ephemeral_rel_paths,
            .raw_ephemeral_policy = ephemeral_policy_paths,
            .folded_seeds = try prefoldPatternSlice(arena, seed_rel_paths, ignore_case, ignore_unicode_norm),
            .folded_ephemeral = try prefoldPatternSlice(arena, ephemeral_rel_paths, ignore_case, ignore_unicode_norm),
            .folded_ephemeral_policy = try prefoldPatternSlice(arena, ephemeral_policy_paths, ignore_case, ignore_unicode_norm),
        };
    }

    pub fn isSeedPathOrParent(self: *const FsMatcher, fallback_allocator: std.mem.Allocator, rel_path: []const u8) bool {
        if (isPathOrParentOfAny(rel_path, self.raw_seeds)) return true;
        if (self.folded_seeds.len == 0) return false;
        var sfb = std.heap.stackFallback(512, fallback_allocator);
        const alloc = sfb.get();
        const folded = unicode_fold.foldRelPathOwned(alloc, rel_path, self.ignore_case, self.ignore_unicode_norm) catch return false;
        defer alloc.free(folded);
        return isPathOrParentOfAny(folded, self.folded_seeds);
    }

    pub fn isEphemeralPathOrParent(self: *const FsMatcher, fallback_allocator: std.mem.Allocator, rel_path: []const u8) bool {
        if (isPathOrParentOfAny(rel_path, self.raw_ephemeral)) return true;
        if (self.folded_ephemeral.len == 0) return false;
        var sfb = std.heap.stackFallback(512, fallback_allocator);
        const alloc = sfb.get();
        const folded = unicode_fold.foldRelPathOwned(alloc, rel_path, self.ignore_case, self.ignore_unicode_norm) catch return false;
        defer alloc.free(folded);
        return isPathOrParentOfAny(folded, self.folded_ephemeral);
    }

    pub fn matchesEphemeral(self: *const FsMatcher, fallback_allocator: std.mem.Allocator, rel_path: []const u8) bool {
        if (seeds.matchesAnyPattern(rel_path, self.raw_ephemeral)) return true;
        if (self.folded_ephemeral.len == 0) return false;
        var sfb = std.heap.stackFallback(512, fallback_allocator);
        const alloc = sfb.get();
        const folded = unicode_fold.foldRelPathOwned(alloc, rel_path, self.ignore_case, self.ignore_unicode_norm) catch return false;
        defer alloc.free(folded);
        return seeds.matchesAnyPattern(folded, self.folded_ephemeral);
    }

    pub fn matchesEphemeralPolicy(self: *const FsMatcher, fallback_allocator: std.mem.Allocator, rel_path: []const u8) bool {
        if (seeds.matchesAnyPattern(rel_path, self.raw_ephemeral_policy)) return true;
        if (self.folded_ephemeral_policy.len == 0) return false;
        var sfb = std.heap.stackFallback(512, fallback_allocator);
        const alloc = sfb.get();
        const folded = unicode_fold.foldRelPathOwned(alloc, rel_path, self.ignore_case, self.ignore_unicode_norm) catch return false;
        defer alloc.free(folded);
        return seeds.matchesAnyPattern(folded, self.folded_ephemeral_policy);
    }
};

pub const PreservedLookupCache = struct {
    tracked_icase_loaded: bool = false,
    tracked_icase_file: ICaseStringMap = .empty,
    tracked_icase_dir: ICaseStringMap = .empty,
    tracked_non_ascii_checked: bool = false,
    tracked_has_non_ascii: bool = false,
    tracked_non_ascii_inodes: std.AutoHashMapUnmanaged(InodeType, []const u8) = .empty,
    untracked_inodes_loaded: bool = false,
    untracked_inodes: std.AutoHashMapUnmanaged(InodeType, void) = .empty,
    eph_inodes_loaded: bool = false,
    eph_inodes: std.AutoHashMapUnmanaged(InodeType, void) = .empty,

    pub fn deinit(self: *PreservedLookupCache, allocator: std.mem.Allocator) void {
        self.tracked_icase_file.deinit(allocator);
        self.tracked_icase_dir.deinit(allocator);
        self.tracked_non_ascii_inodes.deinit(allocator);
        self.untracked_inodes.deinit(allocator);
        self.eph_inodes.deinit(allocator);
        self.* = undefined;
    }
};

pub const DeletableCtx = struct {
    allocator: std.mem.Allocator,
    current_tracked: *const TrackedModeMap,
    current_tracked_ancestors: *const std.StringHashMapUnmanaged(void),
    current_tracked_icase_ancestors: *const ICaseStringSet,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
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
    cache: *PreservedLookupCache,
};

pub fn isPathCoveredByAnyDirOrExact(rel_path: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |p| {
        if (p.len == 0) continue;
        if (std.mem.eql(u8, rel_path, p)) return true;
        if (rel_path.len > p.len and
            std.mem.startsWith(u8, rel_path, p) and
            rel_path[p.len] == '/')
        {
            return true;
        }
    }
    return false;
}

pub fn isNonDirScheduledForDelete(ctx: DeletableCtx, rel_path: []const u8) bool {
    if (ctx.target_map.contains(rel_path)) return false;
    if (ctx.current_tracked.get(rel_path)) |is_dir_like| {
        if (!is_dir_like) return true;
        return !ctx.fs_matcher.isSeedPathOrParent(ctx.allocator, rel_path);
    }
    if (ctx.untracked_set.contains(rel_path)) {
        if (ctx.fs_matcher.matchesEphemeralPolicy(ctx.allocator, rel_path)) {
            return ctx.clean_build;
        }
        if (ctx.fs_matcher.isSeedPathOrParent(ctx.allocator, rel_path)) {
            return false;
        }
        return true;
    }
    if (isPathCoveredByAnyDirOrExact(rel_path, ctx.deletable_ignored)) {
        return true;
    }
    if (ctx.clean_build and ctx.fs_matcher.matchesEphemeralPolicy(ctx.allocator, rel_path) and
        !ctx.fs_matcher.isSeedPathOrParent(ctx.allocator, rel_path))
    {
        return true;
    }
    return false;
}

/// Fallback for case-insensitive and/or normalization-insensitive filesystems (e.g. macOS APFS):
/// `readdir` yields raw on-disk case/NFD bytes while Git (`core.precomposeUnicode`, `ls-tree`,
/// `ls-files`) may carry NFC or canonical index casing (`bar` vs `BAR`, `café` NFC vs NFD).
/// Comparing FD-anchored `O_NOFOLLOW` inode identity bridges both ASCII/Unicode case aliases and
/// NFC<->NFD without Unicode tables while failing closed on preserved seeds/ephemerals/targets.
pub fn isNonDirScheduledForDeleteByInode(
    io: Io,
    root_dir: Dir,
    ctx: DeletableCtx,
    rel_path: []const u8,
    known_inode: ?InodeType,
) bool {
    const want_inode = known_inode orelse blk: {
        const st = worktree_fd.statRelAtRootNoFollow(io, root_dir, rel_path) orelse return false;
        break :blk st.inode;
    };

    if (ctx.seed_inodes.contains(want_inode)) return false;
    if (!ctx.clean_build and ctx.ephemeral_inodes.contains(want_inode)) {
        return false;
    }

    var ct_it = ctx.current_tracked.iterator();
    while (ct_it.next()) |kv| {
        const k = kv.key_ptr.*;
        if (kv.value_ptr.* or ctx.target_map.contains(k)) continue;
        if (worktree_fd.statRelAtRootNoFollow(io, root_dir, k)) |st| {
            if (st.inode == want_inode) return true;
        }
    }

    var ut_it = ctx.untracked_set.keyIterator();
    while (ut_it.next()) |k_ptr| {
        const k = k_ptr.*;
        if (!isNonDirScheduledForDelete(ctx, k)) continue;
        if (worktree_fd.statRelAtRootNoFollow(io, root_dir, k)) |st| {
            if (st.inode == want_inode) return true;
        }
    }

    for (ctx.deletable_ignored) |p| {
        if (worktree_fd.statRelAtRootNoFollow(io, root_dir, p)) |st| {
            if (st.inode == want_inode) return true;
        }
    }
    return false;
}

pub const ResolvedDiskPath = struct {
    disk_rel: []u8,
    inodes: []InodeType,

    pub fn deinit(self: *ResolvedDiskPath, allocator: std.mem.Allocator) void {
        allocator.free(self.disk_rel);
        allocator.free(self.inodes);
        self.* = undefined;
    }
};

pub fn resolveOnDiskRelPathAndInodes(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    ignore_case: bool,
) std.mem.Allocator.Error!?ResolvedDiskPath {
    const trimmed = worktree_fd.validateRelPathStrict(rel_path) catch return null;
    var comp_count: usize = 0;
    var count_it = std.mem.splitScalar(u8, trimmed, '/');
    while (count_it.next()) |_| comp_count += 1;

    var out_path: std.ArrayList(u8) = .empty;
    errdefer out_path.deinit(allocator);
    var inodes: std.ArrayList(InodeType) = .empty;
    errdefer inodes.deinit(allocator);

    var cur = root_dir;
    var cur_owned = false;
    defer if (cur_owned) cur.close(io);

    const may_alias = ignore_case or (comptime builtin.os.tag == .macos);
    var it = std.mem.splitScalar(u8, trimmed, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        const st = cur.statFile(io, comp, .{ .follow_symlinks = false }) catch return null;
        try inodes.append(allocator, st.inode);

        if (idx > 0) try out_path.append(allocator, '/');
        if (!may_alias) {
            try out_path.appendSlice(allocator, comp);
        } else {
            var matched_name: ?[]u8 = null;
            defer if (matched_name) |m| allocator.free(m);

            const comp_non_ascii = unicode_fold.sliceHasNonAscii(comp);
            var iter = cur.iterate();
            while (iter.next(io) catch null) |entry| {
                if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
                if (std.mem.eql(u8, entry.name, comp)) {
                    if (matched_name) |m| allocator.free(m);
                    matched_name = try allocator.dupe(u8, comp);
                    break;
                }
                if (matched_name != null) continue;
                if (!comp_non_ascii and !unicode_fold.sliceHasNonAscii(entry.name)) {
                    if (!ignore_case or !std.ascii.eqlIgnoreCase(entry.name, comp)) continue;
                }
                const est = cur.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
                if (est.inode == st.inode) {
                    matched_name = try allocator.dupe(u8, entry.name);
                }
            }
            try out_path.appendSlice(allocator, matched_name orelse comp);
        }

        if (idx + 1 < comp_count) {
            const next = cur.openDir(io, comp, .{
                .iterate = true,
                .follow_symlinks = false,
            }) catch return null;
            if (cur_owned) cur.close(io);
            cur = next;
            cur_owned = true;
        }
    }

    const disk_rel = try out_path.toOwnedSlice(allocator);
    errdefer allocator.free(disk_rel);
    const inodes_slice = try inodes.toOwnedSlice(allocator);
    return .{
        .disk_rel = disk_rel,
        .inodes = inodes_slice,
    };
}

pub fn matchesAnyPatternForFs(
    allocator: std.mem.Allocator,
    rel_path: []const u8,
    patterns: []const []const u8,
    ignore_case: bool,
) !bool {
    if (seeds.matchesAnyPattern(rel_path, patterns)) return true;
    const ignore_unicode_norm = ignore_case or (comptime builtin.os.tag == .macos);
    if ((!ignore_case and !ignore_unicode_norm) or patterns.len == 0) return false;

    const folded_path = try unicode_fold.foldRelPathOwned(allocator, rel_path, ignore_case, ignore_unicode_norm);
    defer allocator.free(folded_path);
    for (patterns) |pat| {
        const folded_pat = try unicode_fold.foldRelPathOwned(allocator, pat, ignore_case, ignore_unicode_norm);
        defer allocator.free(folded_pat);
        if (seeds.matchesPathPattern(folded_path, folded_pat)) return true;
    }
    return false;
}

pub fn populateLiteralCandidateInodes(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    candidates: []const []const u8,
    out_set: *std.AutoHashMapUnmanaged(InodeType, void),
) !void {
    for (candidates) |raw_cand| {
        const cand = runner.normalizeRelPath(raw_cand);
        if (cand.len == 0 or std.mem.indexOfAny(u8, cand, "*?[") != null) continue;
        if (worktree_fd.statRelAtRootNoFollow(io, root_dir, cand)) |st| {
            try out_set.put(allocator, st.inode, {});
        }
    }
}

pub fn isCurrentlyTrackedOrAlias(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    ctx: DeletableCtx,
    rel_path: []const u8,
    want_inode: InodeType,
    want_dir_like: bool,
) !bool {
    if (ctx.current_tracked.get(rel_path)) |is_dir_like| {
        if (is_dir_like == want_dir_like or !ctx.fs_matcher.isSeedPathOrParent(allocator, rel_path)) return true;
    }
    if (!ctx.ignore_case and (comptime builtin.os.tag != .macos)) return false;

    if (ctx.ignore_case) {
        if (!ctx.cache.tracked_icase_loaded) {
            var it = ctx.current_tracked.iterator();
            while (it.next()) |kv| {
                const map_ptr = if (kv.value_ptr.*) &ctx.cache.tracked_icase_dir else &ctx.cache.tracked_icase_file;
                if (!map_ptr.contains(kv.key_ptr.*)) {
                    try map_ptr.put(allocator, kv.key_ptr.*, kv.key_ptr.*);
                }
            }
            ctx.cache.tracked_icase_loaded = true;
        }
        const map_ptr = if (want_dir_like) &ctx.cache.tracked_icase_dir else &ctx.cache.tracked_icase_file;
        if (map_ptr.get(rel_path)) |tracked_key| {
            if (worktree_fd.statRelAtRootNoFollow(io, root_dir, tracked_key)) |st_t| {
                if (st_t.inode == want_inode) return true;
            }
        }
    }

    if (!ctx.cache.tracked_non_ascii_checked) {
        var has_na = false;
        var it = ctx.current_tracked.keyIterator();
        while (it.next()) |k_ptr| {
            if (unicode_fold.sliceHasNonAscii(k_ptr.*)) {
                has_na = true;
                break;
            }
        }
        ctx.cache.tracked_has_non_ascii = has_na;
        if (has_na) {
            var it2 = ctx.current_tracked.iterator();
            while (it2.next()) |kv| {
                if (worktree_fd.statRelAtRootNoFollow(io, root_dir, kv.key_ptr.*)) |st_t| {
                    try ctx.cache.tracked_non_ascii_inodes.put(allocator, st_t.inode, kv.key_ptr.*);
                }
            }
        }
        ctx.cache.tracked_non_ascii_checked = true;
    }

    if (ctx.cache.tracked_has_non_ascii or unicode_fold.sliceHasNonAscii(rel_path)) {
        if (ctx.cache.tracked_non_ascii_inodes.get(want_inode)) |tracked_key| {
            if (ctx.current_tracked.get(tracked_key)) |is_dir_like| {
                if (is_dir_like == want_dir_like and
                    try unicode_fold.pathsAliasUnderUnicodeFold(allocator, rel_path, tracked_key, ctx.ignore_case))
                {
                    return true;
                }
            }
        }
    }
    return false;
}

pub fn isUntrackedNonIgnoredOrAlias(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    ctx: DeletableCtx,
    rel_path: []const u8,
    disk_rel: []const u8,
    want_inode: InodeType,
) !bool {
    if (ctx.untracked_set.contains(rel_path) or ctx.untracked_set.contains(disk_rel)) return true;
    if (!ctx.ignore_case and (comptime builtin.os.tag != .macos)) return false;

    if (!ctx.cache.untracked_inodes_loaded) {
        var it = ctx.untracked_set.keyIterator();
        while (it.next()) |k_ptr| {
            if (worktree_fd.statRelAtRootNoFollow(io, root_dir, k_ptr.*)) |st_u| {
                try ctx.cache.untracked_inodes.put(allocator, st_u.inode, {});
            }
        }
        ctx.cache.untracked_inodes_loaded = true;
    }
    return ctx.cache.untracked_inodes.contains(want_inode);
}

pub fn populateTargetAncestorInodes(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    target_ancestors: *const std.StringHashMapUnmanaged(void),
    out_inodes: *std.AutoHashMapUnmanaged(InodeType, void),
) !void {
    var anc_it = target_ancestors.keyIterator();
    while (anc_it.next()) |a_ptr| {
        if (worktree_fd.statRelAtRootNoFollow(io, root_dir, a_ptr.*)) |st| {
            if (st.kind == .directory) try out_inodes.put(allocator, st.inode, {});
        }
    }
    var it = target_map.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.isDirLike()) {
            if (worktree_fd.statRelAtRootNoFollow(io, root_dir, kv.key_ptr.*)) |st| {
                if (st.kind == .directory) try out_inodes.put(allocator, st.inode, {});
            }
        }
    }
}

pub fn isTargetAncestorDir(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    target_ancestors: *const std.StringHashMapUnmanaged(void),
    target_icase_dirs: *const ICaseDirIndex,
    target_ancestor_inodes: *std.AutoHashMapUnmanaged(InodeType, void),
    target_ancestors_loaded: *bool,
    ignore_case: bool,
    dir_rel: []const u8,
    dir_inode: ?InodeType,
) !bool {
    if (target_map.get(dir_rel)) |te| {
        if (te.isDirLike()) return true;
    }
    if (target_ancestors.contains(dir_rel)) return true;
    if (ignore_case and target_icase_dirs.set.contains(dir_rel)) return true;

    if (!ignore_case and (comptime builtin.os.tag != .macos)) return false;
    if (!target_icase_dirs.has_non_ascii and !unicode_fold.sliceHasNonAscii(dir_rel)) return false;

    const inode = dir_inode orelse blk: {
        const st = worktree_fd.statRelAtRootNoFollow(io, root_dir, dir_rel) orelse return false;
        if (st.kind != .directory) return false;
        break :blk st.inode;
    };
    if (!target_ancestors_loaded.*) {
        try populateTargetAncestorInodes(allocator, io, root_dir, target_map, target_ancestors, target_ancestor_inodes);
        target_ancestors_loaded.* = true;
    }
    return target_ancestor_inodes.contains(inode);
}

pub const PruneParentCtx = struct {
    allocator: std.mem.Allocator,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    target_ancestors: *const std.StringHashMapUnmanaged(void),
    target_icase_dirs: *const ICaseDirIndex,
    target_ancestor_inodes: *std.AutoHashMapUnmanaged(InodeType, void),
    target_ancestors_loaded: *bool,
    non_prunable_dirs: *std.StringHashMapUnmanaged(void),
    fs_matcher: *const FsMatcher,
    seed_inodes: *const std.AutoHashMapUnmanaged(InodeType, void),
    ephemeral_inodes: *const std.AutoHashMapUnmanaged(InodeType, void),
    clean_build: bool,
    ignore_case: bool,

    pub fn isTargetAncestor(
        self: *const PruneParentCtx,
        io: Io,
        root_dir: Dir,
        dir_rel: []const u8,
        inode: InodeType,
    ) !bool {
        return isTargetAncestorDir(
            self.allocator,
            io,
            root_dir,
            self.target_map,
            self.target_ancestors,
            self.target_icase_dirs,
            self.target_ancestor_inodes,
            self.target_ancestors_loaded,
            self.ignore_case,
            dir_rel,
            inode,
        );
    }
};

/// Pure-Zig, zero-write verification of whether `rel_path` in `root_dir` currently matches
/// `te` (both file mode and Git `"blob <len>\x00<bytes>"` SHA-1). Used by `opts.dry_run` so
/// stat-dirty tracked files and recreated untracked files are classified accurately without
/// running `git add -A` or writing loose blobs into `<git_dir>/objects/`.
pub fn worktreeEntryMatchesTarget(
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    te: TargetEntry,
) bool {
    const Sha1 = std.crypto.hash.Sha1;
    var ph = worktree_fd.openParentDirNoFollow(io, root_dir, rel_path) catch return false;
    defer ph.deinit(io);

    const st = ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch return false;
    if (std.mem.eql(u8, te.mode, "120000")) {
        if (st.kind != .sym_link) return false;
        var link_buf: [Dir.max_path_bytes]u8 = undefined;
        const link_n = ph.dir.readLink(io, ph.leaf, &link_buf) catch return false;
        var hdr_buf: [64]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hdr_buf, "blob {d}\x00", .{link_n}) catch return false;
        var hasher = Sha1.init(.{});
        hasher.update(hdr);
        hasher.update(link_buf[0..link_n]);
        var digest: [20]u8 = undefined;
        hasher.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);
        return std.mem.eql(u8, &hex, &te.sha);
    }

    const want_exec = if (std.mem.eql(u8, te.mode, "100755"))
        true
    else if (std.mem.eql(u8, te.mode, "100644"))
        false
    else
        return false;

    if (st.kind != .file) return false;
    if (comptime builtin.os.tag != .windows) {
        const is_exec = (st.permissions.toMode() & 0o100) != 0;
        if (is_exec != want_exec) return false;
    }

    const file = ph.dir.openFile(io, ph.leaf, .{
        .mode = .read_only,
        .follow_symlinks = false,
        .allow_directory = false,
    }) catch return false;
    defer file.close(io);

    const fst = file.stat(io) catch return false;
    if (fst.kind != .file) return false;

    var hdr_buf: [64]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "blob {d}\x00", .{fst.size}) catch return false;
    var hasher = Sha1.init(.{});
    hasher.update(hdr);

    var read_buf: [8192]u8 = undefined;
    var fr = file.reader(io, &read_buf);
    var chunk: [8192]u8 = undefined;
    var total_read: u64 = 0;
    while (true) {
        const n = fr.interface.readSliceShort(&chunk) catch return false;
        if (n == 0) break;
        total_read += n;
        if (total_read > fst.size) return false;
        hasher.update(chunk[0..n]);
    }
    if (total_read != fst.size) return false;

    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.mem.eql(u8, &hex, &te.sha);
}
