//! Historical checkout (`fork --at <ckpt>`) and 4-class diff-only rollback with
//! FD-anchored deletions/timestamp updates and anti-stale timestamp bump
//! (DESIGN.md §5.3, §5.4).

const std = @import("std");
const core = @import("core");
const runner = @import("runner.zig");
const seeds = @import("seeds.zig");
const Io = std.Io;
const Dir = Io.Dir;

pub const RollbackOptions = struct {
    target_commit_sha: []const u8,
    clean_build: bool = false,
    /// When true, deletes `post_clone_ignored` entries while still preserving
    /// `inherited_seed` entries (and `ephemeral` unless `clean_build == true`).
    clean_ignored: bool = false,
    dry_run: bool = false,
    /// Optional highest artifact mtime observed before rollback (anti-stale mtime bump).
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
    post_clone_ignored_deleted: u64 = 0,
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

pub const TrackedModeMap = std.StringHashMapUnmanaged(bool); // value: true if gitlink/dir (160000/040000)

pub const TargetEntry = struct {
    mode: []const u8,
    obj_type: []const u8,
    sha: [40]u8,

    fn isDirLike(self: TargetEntry) bool {
        return std.mem.eql(u8, self.mode, "160000") or std.mem.eql(u8, self.mode, "040000");
    }
};

const ParentHandle = struct {
    dir: Dir,
    owned: bool,
    leaf: []const u8,

    fn deinit(self: *ParentHandle, io: Io) void {
        if (self.owned) {
            self.dir.close(io);
        }
        self.* = undefined;
    }
};

fn validateRelPathStrict(raw_path: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw_path, 0) != null) return error.SymlinkEscape;
    var trimmed = raw_path;
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    if (trimmed.len == 0 or trimmed[0] == '/') return error.SymlinkEscape;

    var it = std.mem.splitScalar(u8, trimmed, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) {
            return error.SymlinkEscape;
        }
    }
    return trimmed;
}

fn openRootDirNoFollow(io: Io, work_tree: []const u8) !Dir {
    return Dir.cwd().openDir(io, work_tree, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.SymLinkLoop => return error.SymlinkEscape,
        error.NotDir => {
            const st = Dir.cwd().statFile(io, work_tree, .{ .follow_symlinks = false }) catch return err;
            if (st.kind == .sym_link) return error.SymlinkEscape;
            return err;
        },
        else => return err,
    };
}

fn openChildDirNoFollow(io: Io, parent: Dir, comp: []const u8) !Dir {
    return parent.openDir(io, comp, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.SymLinkLoop => return error.SymlinkEscape,
        error.NotDir => {
            const st = parent.statFile(io, comp, .{ .follow_symlinks = false }) catch return err;
            if (st.kind == .sym_link) return error.SymlinkEscape;
            return err;
        },
        else => return err,
    };
}

/// Traverses `rel_path` strictly component-by-component anchored at `root_dir` using
/// `openat(O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` via `std.Io.Dir`.
fn openParentDirNoFollow(io: Io, root_dir: Dir, raw_rel_path: []const u8) !ParentHandle {
    const trimmed = try validateRelPathStrict(raw_rel_path);

    var comp_count: usize = 0;
    var count_it = std.mem.splitScalar(u8, trimmed, '/');
    while (count_it.next()) |_| comp_count += 1;

    var cur = root_dir;
    var cur_owned = false;
    errdefer if (cur_owned) cur.close(io);

    var it = std.mem.splitScalar(u8, trimmed, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        if (idx + 1 < comp_count) {
            const next = try openChildDirNoFollow(io, cur, comp);
            if (cur_owned) cur.close(io);
            cur = next;
            cur_owned = true;
        } else {
            return .{
                .dir = cur,
                .owned = cur_owned,
                .leaf = comp,
            };
        }
    }
    return error.SymlinkEscape;
}

fn setFileMtimeNsAtRoot(io: Io, root_dir: Dir, rel_path: []const u8, mtime_ns: i128) !void {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer ph.deinit(io);

    const file = ph.dir.openFile(io, ph.leaf, .{
        .mode = .read_only,
        .follow_symlinks = false,
        .allow_directory = false,
    }) catch |err| switch (err) {
        error.FileNotFound, error.IsDir, error.SymLinkLoop => return,
        else => return err,
    };
    defer file.close(io);

    const st = try file.stat(io);
    if (st.kind != .file) return;

    const ts: Io.Timestamp = .fromNanoseconds(@intCast(mtime_ns));
    try file.setTimestamps(io, .{
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = ts },
    });
}

fn removeDirRecursiveAt(allocator: std.mem.Allocator, io: Io, parent: Dir, name: []const u8) !void {
    var child = openChildDirNoFollow(io, parent, name) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    var child_open = true;
    defer if (child_open) child.close(io);

    const EntryItem = struct {
        name: []u8,
        is_dir: bool,
    };
    var items: std.ArrayList(EntryItem) = .empty;
    defer {
        for (items.items) |it| allocator.free(it.name);
        items.deinit(allocator);
    }

    var iter = child.iterate();
    while (try iter.next(io)) |entry| {
        const is_dir = switch (entry.kind) {
            .directory => true,
            .unknown => blk: {
                const st = child.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                break :blk st.kind == .directory;
            },
            else => false,
        };
        const name_copy = try allocator.dupe(u8, entry.name);
        {
            errdefer allocator.free(name_copy);
            try items.append(allocator, .{ .name = name_copy, .is_dir = is_dir });
        }
    }

    for (items.items) |it| {
        if (it.is_dir) {
            try removeDirRecursiveAt(allocator, io, child, it.name);
        } else {
            child.deleteFile(io, it.name) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
    }

    child.close(io);
    child_open = false;

    parent.deleteDir(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Strictly FD-anchored deletion rooted at `root_dir`. Rejects symlink-replaced intermediate
/// directories with `error.SymlinkEscape`, and rejects unexpected directories when `allow_dir`
/// is `false` with `error.UnexpectedDirectory` instead of recursively deleting their contents.
fn deleteEntryAtRoot(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    allow_dir: bool,
) !void {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer ph.deinit(io);

    const st = ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (st.kind == .directory) {
        if (!allow_dir) return error.UnexpectedDirectory;
        try removeDirRecursiveAt(allocator, io, ph.dir, ph.leaf);
    } else {
        ph.dir.deleteFile(io, ph.leaf) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
}

fn pruneEmptyParentsAtRoot(
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    seed_rel_paths: []const []const u8,
    ephemeral_rel_paths: []const []const u8,
) void {
    var current = Dir.path.dirname(rel_path);
    while (current) |dir_rel| {
        if (dir_rel.len == 0 or std.mem.eql(u8, dir_rel, ".")) break;
        if (isPathOrParentOfAny(dir_rel, seed_rel_paths)) break;
        if (isPathOrParentOfAny(dir_rel, ephemeral_rel_paths)) break;

        var ph = openParentDirNoFollow(io, root_dir, dir_rel) catch break;
        const ok = if (ph.dir.deleteDir(io, ph.leaf)) |_| true else |_| false;
        ph.deinit(io);
        if (!ok) break;
        current = Dir.path.dirname(dir_rel);
    }
}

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

const DeletableCtx = struct {
    current_tracked: *const TrackedModeMap,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    untracked_set: *const std.StringHashMapUnmanaged(void),
    deletable_ignored: []const []const u8,
    seed_rel_paths: []const []const u8,
    ephemeral_rel_paths: []const []const u8,
    clean_build: bool,
};

fn hasMapDescendant(comptime V: type, map: *const std.StringHashMapUnmanaged(V), dir_rel: []const u8) bool {
    var it = map.keyIterator();
    while (it.next()) |k| {
        const key = k.*;
        if (key.len > dir_rel.len and
            std.mem.startsWith(u8, key, dir_rel) and
            key[dir_rel.len] == '/')
        {
            return true;
        }
    }
    return false;
}

fn isPathCoveredByAnyDirOrExact(rel_path: []const u8, prefixes: []const []const u8) bool {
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

fn isNonDirScheduledForDelete(ctx: DeletableCtx, rel_path: []const u8) bool {
    if (ctx.target_map.contains(rel_path)) return false;
    if (ctx.current_tracked.get(rel_path)) |is_dir_like| {
        return !is_dir_like;
    }
    if (ctx.untracked_set.contains(rel_path)) {
        if (seeds.matchesAnyPattern(rel_path, ctx.ephemeral_rel_paths)) {
            return ctx.clean_build;
        }
        if (isPathOrParentOfAny(rel_path, ctx.seed_rel_paths)) {
            return false;
        }
        return true;
    }
    if (isPathCoveredByAnyDirOrExact(rel_path, ctx.deletable_ignored)) {
        return true;
    }
    return false;
}

const InodeType = @TypeOf(@as(Io.File.Stat, undefined).inode);

fn hasNonAsciiBytes(s: []const u8) bool {
    for (s) |b| {
        if (b >= 0x80) return true;
    }
    return false;
}

fn statRelAtRootNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) ?Io.File.Stat {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch return null;
    defer ph.deinit(io);
    return ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch null;
}

fn anyPathMatchesInodeAtRoot(
    io: Io,
    root_dir: Dir,
    candidates: []const []const u8,
    want_inode: InodeType,
) bool {
    for (candidates) |raw_cand| {
        const cand = runner.normalizeRelPath(raw_cand);
        if (cand.len == 0 or std.mem.indexOfAny(u8, cand, "*?[") != null) continue;
        if (statRelAtRootNoFollow(io, root_dir, cand)) |st| {
            if (st.inode == want_inode) return true;
        }
    }
    return false;
}

/// Fallback for normalization-insensitive / normalization-preserving filesystems (macOS APFS):
/// `readdir` yields raw on-disk NFD bytes while Git (`core.precomposeUnicode=true`) emits NFC
/// paths in `ls-files`. Comparing FD-anchored `O_NOFOLLOW` inode identity bridges NFC<->NFD
/// without Unicode tables while still failing closed on preserved seeds/ephemerals.
fn isNonDirScheduledForDeleteByInode(
    io: Io,
    root_dir: Dir,
    ctx: DeletableCtx,
    rel_path: []const u8,
    known_inode: ?InodeType,
) bool {
    if (!hasNonAsciiBytes(rel_path)) return false;
    const want_inode = known_inode orelse blk: {
        const st = statRelAtRootNoFollow(io, root_dir, rel_path) orelse return false;
        break :blk st.inode;
    };

    if (anyPathMatchesInodeAtRoot(io, root_dir, ctx.seed_rel_paths, want_inode)) return false;
    if (!ctx.clean_build and anyPathMatchesInodeAtRoot(io, root_dir, ctx.ephemeral_rel_paths, want_inode)) {
        return false;
    }

    var ct_it = ctx.current_tracked.iterator();
    while (ct_it.next()) |kv| {
        const k = kv.key_ptr.*;
        if (kv.value_ptr.* or !hasNonAsciiBytes(k) or ctx.target_map.contains(k)) continue;
        if (statRelAtRootNoFollow(io, root_dir, k)) |st| {
            if (st.inode == want_inode) return true;
        }
    }

    var ut_it = ctx.untracked_set.keyIterator();
    while (ut_it.next()) |k_ptr| {
        const k = k_ptr.*;
        if (!hasNonAsciiBytes(k) or !isNonDirScheduledForDelete(ctx, k)) continue;
        if (statRelAtRootNoFollow(io, root_dir, k)) |st| {
            if (st.inode == want_inode) return true;
        }
    }

    for (ctx.deletable_ignored) |p| {
        if (!hasNonAsciiBytes(p)) continue;
        if (statRelAtRootNoFollow(io, root_dir, p)) |st| {
            if (st.inode == want_inode) return true;
        }
    }
    return false;
}

/// Validates every parent component of `rel_path` with `O_NOFOLLOW`.
/// Returns `true` when every parent directory currently exists on disk as a real directory,
/// or `false` when an ancestor does not exist yet or is an allowed outgoing non-directory entry
/// (`file -> dir` / `symlink -> dir` transition).
fn checkParentDirSafe(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    checked_dirs: *std.StringHashMapUnmanaged(void),
    ctx: DeletableCtx,
    for_target_checkout: bool,
) !bool {
    const trimmed = try validateRelPathStrict(rel_path);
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
                    if (hasMapDescendant(bool, ctx.current_tracked, prefix_rel)) {
                        return error.SymlinkEscape;
                    }
                    if (for_target_checkout and
                        (isNonDirScheduledForDelete(ctx, prefix_rel) or
                            isNonDirScheduledForDeleteByInode(io, root_dir, ctx, prefix_rel, st.inode)))
                    {
                        return false;
                    }
                    return error.SymlinkEscape;
                }
                if (for_target_checkout) {
                    // Allow `file -> dir` transition iff the blocking non-dir entry will be deleted.
                    if (isNonDirScheduledForDelete(ctx, prefix_rel) or
                        isNonDirScheduledForDeleteByInode(io, root_dir, ctx, prefix_rel, st.inode))
                    {
                        return false;
                    }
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

fn checkLeafNotUnexpectedDir(io: Io, root_dir: Dir, rel_path: []const u8) !void {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer ph.deinit(io);

    const st = ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    if (st.kind == .directory) return error.UnexpectedDirectory;
}

fn verifyDirTreeAllDeletable(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    dir: Dir,
    dir_rel: []const u8,
    ctx: DeletableCtx,
) !void {
    if (isPathOrParentOfAny(dir_rel, ctx.seed_rel_paths)) return error.UnexpectedDirectory;
    if (!ctx.clean_build and isPathOrParentOfAny(dir_rel, ctx.ephemeral_rel_paths)) {
        return error.UnexpectedDirectory;
    }
    var covered_by_deletable_ignored = isPathCoveredByAnyDirOrExact(dir_rel, ctx.deletable_ignored);
    if (!covered_by_deletable_ignored and hasNonAsciiBytes(dir_rel)) {
        if (statRelAtRootNoFollow(io, root_dir, dir_rel)) |dir_st| {
            if (anyPathMatchesInodeAtRoot(io, root_dir, ctx.seed_rel_paths, dir_st.inode)) {
                return error.UnexpectedDirectory;
            }
            if (!ctx.clean_build and anyPathMatchesInodeAtRoot(io, root_dir, ctx.ephemeral_rel_paths, dir_st.inode)) {
                return error.UnexpectedDirectory;
            }
            if (anyPathMatchesInodeAtRoot(io, root_dir, ctx.deletable_ignored, dir_st.inode)) {
                covered_by_deletable_ignored = true;
            }
        }
    }

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (std.mem.eql(u8, entry.name, ".git")) return error.UnexpectedDirectory;

        const child_rel = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_rel, entry.name });
        defer allocator.free(child_rel);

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
            var sub = try openChildDirNoFollow(io, dir, entry.name);
            defer sub.close(io);
            try verifyDirTreeAllDeletable(allocator, io, root_dir, sub, child_rel, ctx);
        } else if (kind == .file or kind == .sym_link) {
            if (isPathOrParentOfAny(child_rel, ctx.seed_rel_paths)) return error.UnexpectedDirectory;
            if (!ctx.clean_build and seeds.matchesAnyPattern(child_rel, ctx.ephemeral_rel_paths)) {
                return error.UnexpectedDirectory;
            }
            if (!covered_by_deletable_ignored and !isNonDirScheduledForDelete(ctx, child_rel)) {
                if (hasNonAsciiBytes(child_rel)) {
                    if (child_inode == null) {
                        const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                            error.FileNotFound => continue,
                            else => return err,
                        };
                        child_inode = st.inode;
                    }
                    if (isNonDirScheduledForDeleteByInode(io, root_dir, ctx, child_rel, child_inode)) {
                        continue;
                    }
                }
                return error.UnexpectedDirectory;
            }
        } else {
            return error.UnexpectedDirectory;
        }
    }
}

/// Validates a target non-directory leaf (`file` or `symlink`): if `rel_path` is currently a
/// directory on disk (`dir -> file` / `dir -> symlink` rollback), permits it iff every entry
/// under that directory is scheduled to be deleted by this rollback (no preserved seeds,
/// preserved ignored files, preserved ephemerals, or nested `.git`).
fn checkTargetNonDirLeafSafe(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    ctx: DeletableCtx,
) !void {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer ph.deinit(io);

    const st = ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    if (st.kind != .directory) return;

    var leaf_dir = try openChildDirNoFollow(io, ph.dir, ph.leaf);
    defer leaf_dir.close(io);
    try verifyDirTreeAllDeletable(allocator, io, root_dir, leaf_dir, rel_path, ctx);
}

fn pruneEmptyDirTreeAt(allocator: std.mem.Allocator, io: Io, parent: Dir, name: []const u8) !void {
    var child = openChildDirNoFollow(io, parent, name) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    var child_open = true;
    defer if (child_open) child.close(io);

    var subdirs: std.ArrayList([]u8) = .empty;
    defer {
        for (subdirs.items) |s| allocator.free(s);
        subdirs.deinit(allocator);
    }

    var iter = child.iterate();
    while (try iter.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        const kind: Io.File.Kind = switch (entry.kind) {
            .unknown => blk: {
                const st = child.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                break :blk st.kind;
            },
            else => entry.kind,
        };
        if (kind != .directory) return error.UnexpectedDirectory;
        const dup = try allocator.dupe(u8, entry.name);
        {
            errdefer allocator.free(dup);
            try subdirs.append(allocator, dup);
        }
    }

    for (subdirs.items) |sub_name| {
        try pruneEmptyDirTreeAt(allocator, io, child, sub_name);
    }

    child.close(io);
    child_open = false;

    parent.deleteDir(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        error.DirNotEmpty => return error.UnexpectedDirectory,
        else => return err,
    };
}

fn prepareTargetNonDirLeafAtRoot(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    target_is_symlink: bool,
) !void {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer ph.deinit(io);

    const st = ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    switch (st.kind) {
        .directory => try pruneEmptyDirTreeAt(allocator, io, ph.dir, ph.leaf),
        .sym_link => {
            ph.dir.deleteFile(io, ph.leaf) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        },
        .file => {
            if (target_is_symlink) {
                ph.dir.deleteFile(io, ph.leaf) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
            }
        },
        else => {
            ph.dir.deleteFile(io, ph.leaf) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        },
    }
}

/// Checks out `commit_sha` into `env.work_tree` using the external index (`fork --at <ckpt>`),
/// bumping mtime of all checked-out regular files to `now()` via FD-anchored handles.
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

    var root_dir = try openRootDirNoFollow(io, env.work_tree);
    defer root_dir.close(io);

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
        try setFileMtimeNsAtRoot(io, root_dir, rec, now_ns);
    }
}

/// Rolls `env.work_tree` back to `opts.target_commit_sha` using diff-only index/worktree updates
/// and strictly FD-anchored deletions/timestamp bumps so unchanged tracked files preserve their
/// exact CoW inode, original mtime, and warm index stat cache entry.
pub fn rollbackWorkspace(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    opts: RollbackOptions,
    seed_rel_paths: []const []const u8,
    ephemeral_rel_paths: []const []const u8,
) !RollbackReport {
    const target_sha = runner.parseShaHex(opts.target_commit_sha) orelse return error.InvalidSha;
    std.debug.assert(core.isFullHexSha(&target_sha));

    const now_ns: i128 = @intCast(Io.Clock.real.now(io).toNanoseconds());
    const artifact_floor_ns: i128 = if (opts.artifact_max_mtime_ns) |am|
        am + 1_000_000_000
    else
        0;
    const bumped_mtime_ns: i128 = @max(now_ns, artifact_floor_ns);

    var root_dir = try openRootDirNoFollow(io, env.work_tree);
    defer root_dir.close(io);

    // 1. Read target commit entries (`<mode> <type> <sha>\t<path>\0`).
    var target_res = try runner.runBareGit(
        allocator,
        io,
        env.git_dir,
        &.{ "ls-tree", "-r", "-z", &target_sha },
        true,
        env.base_environ,
    );
    defer target_res.deinit(allocator);
    if (target_res.exit_code != 0) return error.GitFailed;

    var target_map = try parseLsTreeZ(allocator, target_res.stdout);
    defer freeTargetMap(allocator, &target_map);

    // 2. Read currently tracked paths + modes before staging.
    var tracked_res = try runner.runExtGit(allocator, io, env, &.{ "ls-files", "-s", "-z" }, true);
    defer tracked_res.deinit(allocator);
    if (tracked_res.exit_code != 0) return error.GitFailed;

    var current_tracked_map = try parseLsFilesStageZ(allocator, tracked_res.stdout);
    defer freeTrackedModeMap(allocator, &current_tracked_map);

    // 3. Read untracked non-ignored files before staging (so unignored seeds/ephemerals stay protected).
    var untracked_res = try runner.runExtGit(
        allocator,
        io,
        env,
        &.{ "ls-files", "--others", "--exclude-standard", "-z" },
        true,
    );
    defer untracked_res.deinit(allocator);
    if (untracked_res.exit_code != 0) return error.GitFailed;

    var untracked_set = try collectNullSeparatedSet(allocator, untracked_res.stdout);
    defer freeStringSet(allocator, &untracked_set);

    // 4. Read ignored files/dirs (collapsed via --directory).
    var ignored_res = try runner.runExtGit(
        allocator,
        io,
        env,
        &.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z" },
        true,
    );
    defer ignored_res.deinit(allocator);
    if (ignored_res.exit_code != 0) return error.GitFailed;

    // Pre-collect ignored paths that will be deleted so Step 5 can accurately determine
    // whether blocking files/directories will be cleared before checkout-index runs.
    var deletable_ignored_pre: std.ArrayList([]const u8) = .empty;
    defer deletable_ignored_pre.deinit(allocator);
    if (opts.clean_build or opts.clean_ignored) {
        var pre_it = std.mem.splitScalar(u8, ignored_res.stdout, 0);
        while (pre_it.next()) |raw| {
            const rel = runner.normalizeRelPath(raw);
            if (rel.len == 0) continue;
            if (seeds.matchesAnyPattern(rel, ephemeral_rel_paths)) {
                if (opts.clean_build) try deletable_ignored_pre.append(allocator, rel);
            } else if (!isPathOrParentOfAny(rel, seed_rel_paths)) {
                if (opts.clean_ignored) try deletable_ignored_pre.append(allocator, rel);
            }
        }
    }

    // 5. Pre-validate symlink containment and unexpected file-to-dir transitions BEFORE `git add -A`
    //    or any mutation (catches tracked dir replaced by symlink to outside even before staging).
    {
        var checked_dirs: std.StringHashMapUnmanaged(void) = .empty;
        defer freeStringSet(allocator, &checked_dirs);

        const del_ctx: DeletableCtx = .{
            .current_tracked = &current_tracked_map,
            .target_map = &target_map,
            .untracked_set = &untracked_set,
            .deletable_ignored = deletable_ignored_pre.items,
            .seed_rel_paths = seed_rel_paths,
            .ephemeral_rel_paths = ephemeral_rel_paths,
            .clean_build = opts.clean_build,
        };

        var t_it = target_map.iterator();
        while (t_it.next()) |kv| {
            const rel = kv.key_ptr.*;
            const parent_is_dir = try checkParentDirSafe(allocator, io, root_dir, rel, &checked_dirs, del_ctx, true);
            if (parent_is_dir and !kv.value_ptr.isDirLike()) {
                try checkTargetNonDirLeafSafe(allocator, io, root_dir, rel, del_ctx);
            }
        }

        var c_it = current_tracked_map.iterator();
        while (c_it.next()) |kv| {
            const rel = kv.key_ptr.*;
            const is_dir_like = kv.value_ptr.*;
            const parent_is_dir = try checkParentDirSafe(allocator, io, root_dir, rel, &checked_dirs, del_ctx, false);
            if (parent_is_dir and !is_dir_like and !target_map.contains(rel) and !hasMapDescendant(TargetEntry, &target_map, rel)) {
                try checkLeafNotUnexpectedDir(io, root_dir, rel);
            }
        }

        var u_it = untracked_set.keyIterator();
        while (u_it.next()) |key| {
            _ = try checkParentDirSafe(allocator, io, root_dir, key.*, &checked_dirs, del_ctx, false);
        }
    }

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

    var restore_paths: std.ArrayList([]const u8) = .empty;
    defer restore_paths.deinit(allocator);
    var typechange_paths: std.ArrayList([]const u8) = .empty;
    defer typechange_paths.deinit(allocator);
    var to_delete_tracked: std.ArrayList([]const u8) = .empty;
    defer to_delete_tracked.deinit(allocator);
    var to_delete_untracked: std.ArrayList([]const u8) = .empty;
    defer to_delete_untracked.deinit(allocator);
    var to_delete_ephemeral: std.ArrayList([]const u8) = .empty;
    defer to_delete_ephemeral.deinit(allocator);
    var to_delete_ignored: std.ArrayList([]const u8) = .empty;
    defer to_delete_ignored.deinit(allocator);
    var remove_from_index: std.ArrayList([]const u8) = .empty;
    defer remove_from_index.deinit(allocator);
    var remove_from_index_set: std.StringHashMapUnmanaged(void) = .empty;
    defer remove_from_index_set.deinit(allocator);

    // 6. Stage current worktree into real index (or temp copy during dry_run) so unchanged
    //    tracked entries retain their warm stat cache and are excluded from diff-index.
    var temp_idx: ?runner.TempIndex = if (opts.dry_run)
        try runner.createTempIndexCopy(allocator, io, env)
    else
        null;
    defer if (temp_idx) |*ti| ti.deinit(allocator, io);
    const stage_env = if (temp_idx) |ti| ti.env else env;

    {
        var add_res = try runner.runExtGit(allocator, io, stage_env, &.{ "add", "-A" }, false);
        defer add_res.deinit(allocator);
        if (add_res.exit_code != 0) return error.GitFailed;
    }

    // 7. Compute exact diff against target commit with `--no-renames` so every record is `<status>\0<path>\0`.
    var diff_res = try runner.runExtGit(
        allocator,
        io,
        stage_env,
        &.{ "diff-index", "--cached", "--name-status", "--no-renames", "-z", &target_sha },
        true,
    );
    defer diff_res.deinit(allocator);
    if (diff_res.exit_code != 0) return error.GitFailed;

    var diff_pos: usize = 0;
    while (diff_pos < diff_res.stdout.len) {
        const status_nul = std.mem.indexOfScalarPos(u8, diff_res.stdout, diff_pos, 0) orelse break;
        const status_str = diff_res.stdout[diff_pos..status_nul];
        if (status_str.len == 0) break;

        const path_start = status_nul + 1;
        if (path_start >= diff_res.stdout.len) break;
        const path_nul = std.mem.indexOfScalarPos(u8, diff_res.stdout, path_start, 0) orelse diff_res.stdout.len;
        const raw_path = diff_res.stdout[path_start..path_nul];
        diff_pos = @min(path_nul + 1, diff_res.stdout.len);

        const norm = runner.normalizeRelPath(raw_path);
        if (norm.len == 0) continue;

        switch (status_str[0]) {
            'M', 'D', 'T' => {
                if (target_map.getKey(norm)) |key| {
                    report.tracked_restored += 1;
                    try restore_paths.append(allocator, key);
                    if (status_str[0] == 'T') {
                        try typechange_paths.append(allocator, key);
                    }
                    const dup = try allocator.dupe(u8, key);
                    {
                        errdefer allocator.free(dup);
                        try entries.append(allocator, .{
                            .rel_path = dup,
                            .class = .tracked,
                            .action = .restore,
                        });
                    }
                }
            },
            'A' => {
                if (untracked_set.getKey(norm)) |ukey| {
                    // Untracked non-ignored file staged by `add -A`: remove from index after
                    // classification below (do not double-count as tracked_deleted).
                    if (!remove_from_index_set.contains(ukey)) {
                        try remove_from_index_set.put(allocator, ukey, {});
                        try remove_from_index.append(allocator, ukey);
                    }
                } else {
                    const dup = try allocator.dupe(u8, norm);
                    {
                        errdefer allocator.free(dup);
                        try entries.append(allocator, .{
                            .rel_path = dup,
                            .class = .tracked,
                            .action = .delete,
                        });
                    }
                    report.tracked_deleted += 1;
                    try to_delete_tracked.append(allocator, dup);
                    if (!remove_from_index_set.contains(dup)) {
                        try remove_from_index_set.put(allocator, dup, {});
                        try remove_from_index.append(allocator, dup);
                    }
                }
            },
            else => {},
        }
    }

    // 8. Classify untracked non-ignored files (preserve seeds / ephemeral unless clean_build).
    {
        var u_it = untracked_set.keyIterator();
        while (u_it.next()) |key| {
            const rel = key.*;
            if (target_map.contains(rel)) continue;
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
                {
                    errdefer allocator.free(dup);
                    try entries.append(allocator, .{
                        .rel_path = dup,
                        .class = .inherited_seed,
                        .action = .preserve,
                    });
                }
                continue;
            }

            report.untracked_deleted += 1;
            try to_delete_untracked.append(allocator, rel);
            const dup = try allocator.dupe(u8, rel);
            {
                errdefer allocator.free(dup);
                try entries.append(allocator, .{
                    .rel_path = dup,
                    .class = .untracked,
                    .action = .delete,
                });
            }
        }
    }

    // 9. Classify ignored entries (ephemeral / inherited_seed / post_clone_ignored).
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
                {
                    errdefer allocator.free(dup);
                    try entries.append(allocator, .{
                        .rel_path = dup,
                        .class = .inherited_seed,
                        .action = .preserve,
                    });
                }
                continue;
            }

            const dup = try allocator.dupe(u8, rel);
            {
                errdefer allocator.free(dup);
                try entries.append(allocator, .{
                    .rel_path = dup,
                    .class = .post_clone_ignored,
                    .action = if (opts.clean_ignored) .delete else .preserve,
                });
            }
            if (opts.clean_ignored) {
                report.post_clone_ignored_deleted += 1;
                try to_delete_ignored.append(allocator, dup);
            } else {
                report.post_clone_ignored_preserved += 1;
            }
        }
    }

    if (!opts.dry_run) {
        // Delete removed tracked entries (files/symlinks only — never recursively delete unexpected dirs).
        for (to_delete_tracked.items) |rel| {
            try deleteEntryAtRoot(allocator, io, root_dir, rel, false);
        }
        // Delete untracked non-ignored entries (files/symlinks only).
        for (to_delete_untracked.items) |rel| {
            try deleteEntryAtRoot(allocator, io, root_dir, rel, false);
        }
        // Delete ephemeral entries (may be directories like `build/` or `target/`).
        if (opts.clean_build) {
            for (to_delete_ephemeral.items) |rel| {
                try deleteEntryAtRoot(allocator, io, root_dir, rel, true);
            }
        }
        // Delete post-clone local-ignored entries (may be directories; seeds/ephemeral already filtered out).
        if (opts.clean_ignored) {
            for (to_delete_ignored.items) |rel| {
                try deleteEntryAtRoot(allocator, io, root_dir, rel, true);
            }
        }
        // Unlink existing leaves for typechanges (file <-> symlink) before checkout.
        for (typechange_paths.items) |rel| {
            try deleteEntryAtRoot(allocator, io, root_dir, rel, false);
        }

        // Prune empty parent directories BEFORE checkout so dir->file transitions succeed cleanly.
        for (to_delete_tracked.items) |rel| {
            pruneEmptyParentsAtRoot(io, root_dir, rel, seed_rel_paths, ephemeral_rel_paths);
        }
        for (to_delete_untracked.items) |rel| {
            pruneEmptyParentsAtRoot(io, root_dir, rel, seed_rel_paths, ephemeral_rel_paths);
        }
        if (opts.clean_build) {
            for (to_delete_ephemeral.items) |rel| {
                pruneEmptyParentsAtRoot(io, root_dir, rel, seed_rel_paths, ephemeral_rel_paths);
            }
        }
        if (opts.clean_ignored) {
            for (to_delete_ignored.items) |rel| {
                pruneEmptyParentsAtRoot(io, root_dir, rel, seed_rel_paths, ephemeral_rel_paths);
            }
        }

        // Remove any remaining empty directory shells (or conflicting symlink/file leaves) at
        // target non-dir paths; fails closed with `error.UnexpectedDirectory` if non-empty.
        for (restore_paths.items) |rel| {
            const te = target_map.get(rel) orelse continue;
            if (te.isDirLike()) continue;
            try prepareTargetNonDirLeafAtRoot(allocator, io, root_dir, rel, std.mem.eql(u8, te.mode, "120000"));
        }

        // Remove outgoing entries from the real index strictly BEFORE adding/updating restored
        // entries so `dir <-> file` / `symlink <-> dir` transitions never hit D/F index conflicts.
        if (remove_from_index.items.len > 0) {
            var rm_buf: std.ArrayList(u8) = .empty;
            defer rm_buf.deinit(allocator);
            for (remove_from_index.items) |rel| {
                try rm_buf.appendSlice(allocator, rel);
                try rm_buf.append(allocator, 0);
            }
            var rm_res = try runner.runExtGitWithStdin(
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

        // Update ONLY changed/added entries in the real index.
        if (restore_paths.items.len > 0) {
            var info_buf: std.ArrayList(u8) = .empty;
            defer info_buf.deinit(allocator);
            for (restore_paths.items) |rel| {
                const te = target_map.get(rel) orelse continue;
                try info_buf.print(allocator, "{s} {s} {s}\t{s}", .{ te.mode, te.obj_type, &te.sha, rel });
                try info_buf.append(allocator, 0);
            }
            var ui_res = try runner.runExtGitWithStdin(
                allocator,
                io,
                env,
                &.{ "update-index", "-z", "--index-info" },
                info_buf.items,
                false,
            );
            defer ui_res.deinit(allocator);
            if (ui_res.exit_code != 0) return error.GitFailed;
        }

        // Check out ONLY the changed/added tracked paths (unchanged files stay CoW/untouched).
        if (restore_paths.items.len > 0) {
            var co_buf: std.ArrayList(u8) = .empty;
            defer co_buf.deinit(allocator);
            for (restore_paths.items) |rel| {
                try co_buf.appendSlice(allocator, rel);
                try co_buf.append(allocator, 0);
            }
            var co_res = try runner.runExtGitWithStdin(
                allocator,
                io,
                env,
                &.{ "checkout-index", "-f", "-z", "--stdin" },
                co_buf.items,
                false,
            );
            defer co_res.deinit(allocator);
            if (co_res.exit_code != 0) return error.GitFailed;
        }

        // Bump mtime ONLY on restored/modified tracked regular files via FD-anchored handles.
        for (restore_paths.items) |rel| {
            const te = target_map.get(rel) orelse continue;
            if (te.isDirLike()) continue;
            try setFileMtimeNsAtRoot(io, root_dir, rel, bumped_mtime_ns);
        }

        // Refresh index stat cache for restored non-dir entries and rebuild valid `TREE`
        // cache-tree so subsequent `diff`/`checkpoint` hit the fast path even on zero-diff
        // rollbacks (line 671's `git add -A` may have invalidated `TREE` on touched mtimes).
        if (restore_paths.items.len > 0) {
            var refresh_buf: std.ArrayList(u8) = .empty;
            defer refresh_buf.deinit(allocator);
            for (restore_paths.items) |rel| {
                const te = target_map.get(rel) orelse continue;
                if (te.isDirLike()) continue;
                try refresh_buf.appendSlice(allocator, rel);
                try refresh_buf.append(allocator, 0);
            }
            if (refresh_buf.items.len > 0) {
                var rf_res = runner.runExtGitWithStdin(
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
        if (restore_paths.items.len == 0 and remove_from_index.items.len == 0) {
            core.rv.hit(.restore_zero_diff_write_tree);
        }
        var wt_res = runner.runExtGit(allocator, io, env, &.{"write-tree"}, false) catch null;
        if (wt_res) |*r| r.deinit(allocator);
    }

    report.files = try entries.toOwnedSlice(allocator);
    return report;
}
