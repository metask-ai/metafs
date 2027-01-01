//! Git `-z` index/tree parsers, FD-anchored `(st_dev, st_ino)` on-disk aliasing oracle,
//! and rollback deletion/preservation classifiers.
//!
//! Uses `core.policy_match` for segment-accurate path/glob matching and FD-anchored `DevIno`
//! `(st_dev, st_ino)` sets as the single kernel oracle for existing on-disk case/NFD aliases
//! (with `nlink` / `pathExistsExactInReaddir` hardlink disambiguation), keeping Unicode NFD
//! table folding strictly limited to unmaterialized target-tree representability checks.

const builtin = @import("builtin");
const std = @import("std");
const core = @import("core");
const runner = @import("runner.zig");
const worktree_fd = @import("worktree_fd.zig");
const unicode_fold = @import("unicode_fold.zig");

const Io = std.Io;
const Dir = Io.Dir;
const pm = core.policy_match;
const DevIno = worktree_fd.DevIno;
const ICaseStringSet = unicode_fold.ICaseStringSet;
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
        const norm = pm.normalizeRelPath(rec);
        if (norm.len == 0 or set.contains(norm)) continue;
        const dup = try allocator.dupe(u8, norm);
        errdefer allocator.free(dup);
        try set.put(allocator, dup, {});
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
        const norm = pm.normalizeRelPath(rec[tab_idx + 1 ..]);
        if (norm.len == 0) continue;
        const sp_idx = std.mem.indexOfScalar(u8, meta, ' ') orelse continue;
        const mode = meta[0..sp_idx];
        const is_dir_like = std.mem.eql(u8, mode, "160000") or std.mem.eql(u8, mode, "040000");

        if (map.getPtr(norm)) |existing| {
            if (is_dir_like) existing.* = true;
            continue;
        }
        const dup = try allocator.dupe(u8, norm);
        errdefer allocator.free(dup);
        try map.put(allocator, dup, is_dir_like);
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
        const norm = pm.normalizeRelPath(rec[tab_idx + 1 ..]);
        if (norm.len == 0) continue;

        const sp1 = std.mem.indexOfScalar(u8, meta, ' ') orelse continue;
        const sp2 = std.mem.indexOfScalarPos(u8, meta, sp1 + 1, ' ') orelse continue;
        const mode_str = meta[0..sp1];
        const type_str = meta[sp1 + 1 .. sp2];
        const sha_str = meta[sp2 + 1 ..];
        const sha = runner.parseShaHex(sha_str) orelse return error.InvalidSha;

        if (map.contains(norm)) continue;
        try map.ensureUnusedCapacity(allocator, 1);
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
    return map;
}

/// Zero-allocation segment-accurate seed and ephemeral policy matcher backed by `core.policy_match`.
/// All on-disk APFS NFC/NFD & case aliasing is handled by FD-anchored `DevIno` `(st_dev, st_ino)` sets.
pub const FsMatcher = struct {
    ignore_case: bool,
    raw_seeds: []const []const u8,
    raw_ephemeral: []const []const u8,
    raw_ephemeral_policy: []const []const u8,

    pub fn init(
        ignore_case: bool,
        seed_rel_paths: []const []const u8,
        ephemeral_rel_paths: []const []const u8,
        ephemeral_policy_paths: []const []const u8,
    ) FsMatcher {
        return .{
            .ignore_case = ignore_case,
            .raw_seeds = seed_rel_paths,
            .raw_ephemeral = ephemeral_rel_paths,
            .raw_ephemeral_policy = ephemeral_policy_paths,
        };
    }

    pub fn isSeedPathOrParent(self: *const FsMatcher, _: std.mem.Allocator, rel_path: []const u8) bool {
        return pm.isPathOrParentOfAnyMode(rel_path, self.raw_seeds, self.ignore_case);
    }

    pub fn isEphemeralPathOrParent(self: *const FsMatcher, _: std.mem.Allocator, rel_path: []const u8) bool {
        return pm.isPathOrParentOfAnyMode(rel_path, self.raw_ephemeral, self.ignore_case);
    }

    pub fn matchesEphemeral(self: *const FsMatcher, _: std.mem.Allocator, rel_path: []const u8) bool {
        return pm.matchesAnyPatternMode(rel_path, self.raw_ephemeral, self.ignore_case);
    }

    pub fn matchesEphemeralPolicy(self: *const FsMatcher, _: std.mem.Allocator, rel_path: []const u8) bool {
        return pm.matchesAnyPatternMode(rel_path, self.raw_ephemeral_policy, self.ignore_case);
    }
};

pub const PreservedLookupCache = struct {
    tracked_loaded: bool = false,
    tracked_file_inodes: std.AutoHashMapUnmanaged(DevIno, []const u8) = .empty,
    tracked_dir_inodes: std.AutoHashMapUnmanaged(DevIno, []const u8) = .empty,
    untracked_inodes_loaded: bool = false,
    untracked_inodes: std.AutoHashMapUnmanaged(DevIno, void) = .empty,
    eph_inodes_loaded: bool = false,
    eph_inodes: std.AutoHashMapUnmanaged(DevIno, void) = .empty,

    pub fn deinit(self: *PreservedLookupCache, allocator: std.mem.Allocator) void {
        self.tracked_file_inodes.deinit(allocator);
        self.tracked_dir_inodes.deinit(allocator);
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
    seed_inodes: *const std.AutoHashMapUnmanaged(DevIno, void),
    ephemeral_inodes: *const std.AutoHashMapUnmanaged(DevIno, void),
    deletable_ignored_inodes: *const std.AutoHashMapUnmanaged(DevIno, void),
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

/// FD-anchored `(st_dev, st_ino)` oracle for case/NFD aliases on disk.
/// Disambiguates true filesystem aliases (`nlink == 1`, directory, or synthesized spelling not
/// separately present in `readdir`) from distinct POSIX hardlinks.
fn sameInodeIsFilesystemAlias(
    io: Io,
    root_dir: Dir,
    st: worktree_fd.StatDevIno,
    path_a: []const u8,
    path_b: []const u8,
) bool {
    if (std.mem.eql(u8, path_a, path_b)) return true;
    if (st.kind == .directory or st.nlink <= 1) return true;
    return !(runner.pathExistsExactInReaddir(io, root_dir, path_a) and
        runner.pathExistsExactInReaddir(io, root_dir, path_b));
}

pub fn isNonDirScheduledForDeleteByInode(
    io: Io,
    root_dir: Dir,
    ctx: DeletableCtx,
    rel_path: []const u8,
    known_dev_ino: ?DevIno,
) bool {
    const want_st: worktree_fd.StatDevIno = if (known_dev_ino) |di|
        .{ .dev_ino = di, .nlink = 1, .kind = .file }
    else
        worktree_fd.statDevInoAtRootNoFollow(io, root_dir, rel_path) orelse return false;
    const want_di = want_st.dev_ino;

    if (ctx.seed_inodes.contains(want_di)) return false;
    if (!ctx.clean_build and ctx.ephemeral_inodes.contains(want_di)) return false;

    var ct_it = ctx.current_tracked.iterator();
    while (ct_it.next()) |kv| {
        const k = kv.key_ptr.*;
        if (kv.value_ptr.* or ctx.target_map.contains(k)) continue;
        if (worktree_fd.statDevInoAtRootNoFollow(io, root_dir, k)) |st| {
            if (st.dev_ino.dev == want_di.dev and st.dev_ino.ino == want_di.ino and
                sameInodeIsFilesystemAlias(io, root_dir, st, rel_path, k))
            {
                return true;
            }
        }
    }

    var ut_it = ctx.untracked_set.keyIterator();
    while (ut_it.next()) |k_ptr| {
        const k = k_ptr.*;
        if (!isNonDirScheduledForDelete(ctx, k)) continue;
        if (worktree_fd.statDevInoAtRootNoFollow(io, root_dir, k)) |st| {
            if (st.dev_ino.dev == want_di.dev and st.dev_ino.ino == want_di.ino and
                sameInodeIsFilesystemAlias(io, root_dir, st, rel_path, k))
            {
                return true;
            }
        }
    }

    for (ctx.deletable_ignored) |p| {
        if (worktree_fd.statDevInoAtRootNoFollow(io, root_dir, p)) |st| {
            if (st.dev_ino.dev == want_di.dev and st.dev_ino.ino == want_di.ino) return true;
        }
    }
    return false;
}

pub const ResolvedDiskPath = struct {
    disk_rel: []u8,
    inodes: []DevIno,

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
    var inodes: std.ArrayList(DevIno) = .empty;
    errdefer inodes.deinit(allocator);

    var cur = root_dir;
    var cur_owned = false;
    defer if (cur_owned) cur.close(io);

    const may_alias = ignore_case or (comptime builtin.os.tag == .macos);
    var it = std.mem.splitScalar(u8, trimmed, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        const st = worktree_fd.fstatatLeafNoFollow(io, cur, comp) orelse return null;
        try inodes.append(allocator, st.dev_ino);

        if (idx > 0) try out_path.append(allocator, '/');
        if (!may_alias) {
            try out_path.appendSlice(allocator, comp);
        } else {
            var matched_name: ?[]u8 = null;
            defer if (matched_name) |m| allocator.free(m);

            const comp_non_ascii = pm.sliceHasNonAscii(comp);
            var iter = cur.iterate();
            while (iter.next(io) catch null) |entry| {
                if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
                if (std.mem.eql(u8, entry.name, comp)) {
                    if (matched_name) |m| allocator.free(m);
                    matched_name = try allocator.dupe(u8, comp);
                    break;
                }
                if (matched_name != null) continue;
                if (!comp_non_ascii and !pm.sliceHasNonAscii(entry.name)) {
                    if (!ignore_case or !std.ascii.eqlIgnoreCase(entry.name, comp)) continue;
                }
                const est = worktree_fd.fstatatLeafNoFollow(io, cur, entry.name) orelse continue;
                if (est.dev_ino.dev == st.dev_ino.dev and est.dev_ino.ino == st.dev_ino.ino) {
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

pub fn populateLiteralCandidateInodes(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    candidates: []const []const u8,
    out_set: *std.AutoHashMapUnmanaged(DevIno, void),
) !void {
    for (candidates) |raw_cand| {
        const cand = pm.normalizePattern(raw_cand);
        if (cand.len == 0 or std.mem.indexOfAny(u8, cand, "*?[") != null) continue;
        if (worktree_fd.statDevInoAtRootNoFollow(io, root_dir, cand)) |st| {
            try out_set.put(allocator, st.dev_ino, {});
        }
    }
}

pub fn isCurrentlyTrackedOrAlias(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    ctx: DeletableCtx,
    rel_path: []const u8,
    want_st: worktree_fd.StatDevIno,
    want_dir_like: bool,
) !bool {
    if (ctx.current_tracked.get(rel_path)) |is_dir_like| {
        if (is_dir_like == want_dir_like or !ctx.fs_matcher.isSeedPathOrParent(allocator, rel_path)) return true;
    }
    if (!ctx.ignore_case and (comptime builtin.os.tag != .macos)) return false;

    if (!ctx.cache.tracked_loaded) {
        var it = ctx.current_tracked.iterator();
        while (it.next()) |kv| {
            if (worktree_fd.statDevInoAtRootNoFollow(io, root_dir, kv.key_ptr.*)) |st_t| {
                const map_ptr = if (kv.value_ptr.*) &ctx.cache.tracked_dir_inodes else &ctx.cache.tracked_file_inodes;
                if (!map_ptr.contains(st_t.dev_ino)) {
                    try map_ptr.put(allocator, st_t.dev_ino, kv.key_ptr.*);
                }
            }
        }
        ctx.cache.tracked_loaded = true;
    }

    const map_ptr = if (want_dir_like) &ctx.cache.tracked_dir_inodes else &ctx.cache.tracked_file_inodes;
    if (map_ptr.get(want_st.dev_ino)) |tracked_key| {
        if (sameInodeIsFilesystemAlias(io, root_dir, want_st, rel_path, tracked_key)) {
            return true;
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
    want_st: worktree_fd.StatDevIno,
) !bool {
    if (ctx.untracked_set.contains(rel_path) or ctx.untracked_set.contains(disk_rel)) return true;
    if (!ctx.ignore_case and (comptime builtin.os.tag != .macos)) return false;

    if (!ctx.cache.untracked_inodes_loaded) {
        var it = ctx.untracked_set.keyIterator();
        while (it.next()) |k_ptr| {
            if (worktree_fd.statDevInoAtRootNoFollow(io, root_dir, k_ptr.*)) |st_u| {
                if (st_u.nlink <= 1 or !runner.pathExistsExactInReaddir(io, root_dir, k_ptr.*)) {
                    try ctx.cache.untracked_inodes.put(allocator, st_u.dev_ino, {});
                }
            }
        }
        ctx.cache.untracked_inodes_loaded = true;
    }
    if (want_st.nlink <= 1 or !runner.pathExistsExactInReaddir(io, root_dir, disk_rel)) {
        return ctx.cache.untracked_inodes.contains(want_st.dev_ino);
    }
    return false;
}

pub fn populateTargetAncestorInodes(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    target_ancestors: *const std.StringHashMapUnmanaged(void),
    out_inodes: *std.AutoHashMapUnmanaged(DevIno, void),
) !void {
    var anc_it = target_ancestors.keyIterator();
    while (anc_it.next()) |a_ptr| {
        if (worktree_fd.statDevInoAtRootNoFollow(io, root_dir, a_ptr.*)) |st| {
            if (st.kind == .directory) try out_inodes.put(allocator, st.dev_ino, {});
        }
    }
    var it = target_map.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.isDirLike()) {
            if (worktree_fd.statDevInoAtRootNoFollow(io, root_dir, kv.key_ptr.*)) |st| {
                if (st.kind == .directory) try out_inodes.put(allocator, st.dev_ino, {});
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
    target_ancestor_inodes: *std.AutoHashMapUnmanaged(DevIno, void),
    target_ancestors_loaded: *bool,
    ignore_case: bool,
    dir_rel: []const u8,
    dir_dev_ino: ?DevIno,
) !bool {
    if (target_map.get(dir_rel)) |te| {
        if (te.isDirLike()) return true;
    }
    if (target_ancestors.contains(dir_rel)) return true;
    if (ignore_case and target_icase_dirs.set.contains(dir_rel)) return true;

    if (!ignore_case and (comptime builtin.os.tag != .macos)) return false;
    if (!target_icase_dirs.has_non_ascii and !pm.sliceHasNonAscii(dir_rel)) return false;

    const di = dir_dev_ino orelse blk: {
        const st = worktree_fd.statDevInoAtRootNoFollow(io, root_dir, dir_rel) orelse return false;
        if (st.kind != .directory) return false;
        break :blk st.dev_ino;
    };
    if (!target_ancestors_loaded.*) {
        try populateTargetAncestorInodes(allocator, io, root_dir, target_map, target_ancestors, target_ancestor_inodes);
        target_ancestors_loaded.* = true;
    }
    return target_ancestor_inodes.contains(di);
}

pub const PruneParentCtx = struct {
    allocator: std.mem.Allocator,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    target_ancestors: *const std.StringHashMapUnmanaged(void),
    target_icase_dirs: *const ICaseDirIndex,
    target_ancestor_inodes: *std.AutoHashMapUnmanaged(DevIno, void),
    target_ancestors_loaded: *bool,
    non_prunable_dirs: *std.StringHashMapUnmanaged(void),
    fs_matcher: *const FsMatcher,
    seed_inodes: *const std.AutoHashMapUnmanaged(DevIno, void),
    ephemeral_inodes: *const std.AutoHashMapUnmanaged(DevIno, void),
    clean_build: bool,
    ignore_case: bool,

    pub fn isTargetAncestor(
        self: *const PruneParentCtx,
        io: Io,
        root_dir: Dir,
        dir_rel: []const u8,
        dev_ino: DevIno,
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
            dev_ino,
        );
    }
};

/// Pure-Zig, zero-write verification of whether `rel_path` in `root_dir` currently matches
/// `te` (both file mode and Git `"blob <len>\x00<bytes>"` SHA-1).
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
