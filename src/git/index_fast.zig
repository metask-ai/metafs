//! Pure-Zig fast Git index parser, parallel worktree scanner, loose commit header reader,
//! and in-place DIRC v2 / TREE cache-tree patcher (Track 2 latency fast path).
//!
//! Zero libc linkage on non-macOS targets so `x86_64-linux-musl` and `aarch64-linux-musl`
//! cross-compile cleanly with zero C symbols. Darwin `getattrlistbulk(2)` is strictly gated
//! inside `comptime builtin.os.tag == .macos`.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const runner = @import("runner.zig");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Sha1 = std.crypto.hash.Sha1;
const flate = std.compress.flate;

pub const max_index_bytes: usize = 128 * 1024 * 1024;
pub const max_racy_hash_bytes: u64 = 16 * 1024 * 1024;
pub const max_fast_dirty: usize = 256;
pub const max_fast_untracked: usize = 256;

const native_endian = builtin.cpu.arch.endian();

pub const IndexEntry = struct {
    byte_offset: usize,
    mtime_sec: u32,
    mtime_nsec: u32,
    mode: u32,
    size: u32,
    sha1: [20]u8,
    path: []const u8,
};

pub const TreeCacheEntry = struct {
    entry_count: i32,
    sha1: ?[20]u8,
    sha1_byte_offset: ?usize,
};

pub const DirInfo = struct {
    rel_path: []const u8,
    direct_files: []u32,
    child_dirs: [][]const u8,
};

pub const ParsedIndex = struct {
    bytes: []u8,
    index_mtime_sec: i64,
    version: u32,
    entries: []IndexEntry,
    tree_cache: std.StringHashMapUnmanaged(TreeCacheEntry),
    root_tree_sha: ?[20]u8,
    tracked_dirs: []DirInfo,
    has_gitattributes: bool,

    direct_files_buf: []u32,
    child_dirs_buf: [][]const u8,
    owned_tree_keys: std.ArrayList([]u8),

    pub fn deinit(self: *ParsedIndex, allocator: std.mem.Allocator) void {
        self.tree_cache.deinit(allocator);
        for (self.owned_tree_keys.items) |k| allocator.free(k);
        self.owned_tree_keys.deinit(allocator);
        if (self.child_dirs_buf.len > 0) allocator.free(self.child_dirs_buf);
        if (self.direct_files_buf.len > 0) allocator.free(self.direct_files_buf);
        if (self.tracked_dirs.len > 0) allocator.free(self.tracked_dirs);
        if (self.entries.len > 0) allocator.free(self.entries);
        allocator.free(self.bytes);
        self.* = undefined;
    }
};

pub const DirtyKind = enum {
    modified_regular,
    mode_only,
    deleted,
    typechange,
    symlink_modified,
};

pub const DirtyEntry = struct {
    entry_idx: u32,
    kind: DirtyKind,
};

pub const UntrackedCandidate = struct {
    rel_path: []u8,
    is_dir: bool,
};

pub const ScanResult = struct {
    dirty: []DirtyEntry,
    untracked: []UntrackedCandidate,
    needs_fallback: bool,

    pub fn deinit(self: *ScanResult, allocator: std.mem.Allocator) void {
        for (self.untracked) |u| allocator.free(u.rel_path);
        if (self.untracked.len > 0) allocator.free(self.untracked);
        if (self.dirty.len > 0) allocator.free(self.dirty);
        self.* = undefined;
    }
};

pub const PreHashStat = struct {
    ctime_sec: u32,
    ctime_nsec: u32,
    mtime_sec: u32,
    mtime_nsec: u32,
    mode: u32,
    size: u32,
};

pub const PatchResult = struct {
    tree_sha: [40]u8,
    actual_changed: u64,
    staged_lock_path: ?[]u8 = null,

    pub fn commit(self: *PatchResult, allocator: std.mem.Allocator, io: Io, index_file: []const u8) !void {
        const lock_path = self.staged_lock_path orelse return;
        try Dir.rename(Dir.cwd(), lock_path, Dir.cwd(), index_file, io);
        allocator.free(lock_path);
        self.staged_lock_path = null;
    }

    pub fn discard(self: *PatchResult, allocator: std.mem.Allocator, io: Io) void {
        const lock_path = self.staged_lock_path orelse return;
        Dir.cwd().deleteFile(io, lock_path) catch {};
        allocator.free(lock_path);
        self.staged_lock_path = null;
    }
};

var tmp_obj_counter: std.atomic.Value(u64) = .init(0);

fn readU16Be(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .big);
}

fn readU32Be(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .big);
}

fn writeU32Be(bytes: []u8, offset: usize, val: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], val, .big);
}

fn leafName(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |idx| path[idx + 1 ..] else path;
}

fn dirName(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |idx| path[0..idx] else "";
}

fn isMetaConfigBasename(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, ".gitignore") or
        std.ascii.eqlIgnoreCase(name, ".gitattributes") or
        std.ascii.eqlIgnoreCase(name, ".gitmodules");
}

fn isDotGitName(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, ".git");
}

fn isRootMetafsName(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, ".metafs");
}

fn hasNonAscii(s: []const u8) bool {
    for (s) |b| {
        if (b >= 0x80) return true;
    }
    return false;
}

const fs_may_normalize_unicode = (builtin.os.tag == .macos or builtin.os.tag == .windows);

fn pathDepth(rel_path: []const u8) usize {
    if (rel_path.len == 0) return 0;
    var depth: usize = 1;
    for (rel_path) |ch| {
        if (ch == '/') depth += 1;
    }
    return depth;
}

fn isSafeHashObjectPath(path: []const u8) bool {
    if (path.len == 0) return false;
    for (path) |ch| {
        if (ch < 0x20 or ch == '"' or ch == '\\') return false;
    }
    return true;
}

fn hexFromDigest(digest: [20]u8) [40]u8 {
    return std.fmt.bytesToHex(digest, .lower);
}

fn computeGitBlobSha1(data: []const u8) [20]u8 {
    var hasher = Sha1.init(.{});
    var hdr_buf: [64]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "blob {d}\x00", .{data.len}) catch unreachable;
    hasher.update(hdr);
    hasher.update(data);
    var out: [20]u8 = undefined;
    hasher.final(&out);
    return out;
}

/// Resolves the Git objects directory, honoring `<git_dir>/commondir` for linked worktrees.
fn resolveObjectsDir(allocator: std.mem.Allocator, io: Io, git_dir: []const u8) ![]u8 {
    const commondir_file = try Dir.path.join(allocator, &.{ git_dir, "commondir" });
    defer allocator.free(commondir_file);

    const raw = Dir.cwd().readFileAlloc(io, commondir_file, allocator, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return Dir.path.join(allocator, &.{ git_dir, "objects" }),
        else => return err,
    };
    defer allocator.free(raw);

    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return Dir.path.join(allocator, &.{ git_dir, "objects" });
    if (Dir.path.isAbsolute(trimmed)) {
        return Dir.path.join(allocator, &.{ trimmed, "objects" });
    }
    return Dir.path.join(allocator, &.{ git_dir, trimmed, "objects" });
}

fn hasNonEmptyAttributesFile(allocator: std.mem.Allocator, io: Io, git_dir: []const u8) bool {
    const attr_path = Dir.path.join(allocator, &.{ git_dir, "info", "attributes" }) catch return true;
    defer allocator.free(attr_path);
    if (Dir.cwd().statFile(io, attr_path, .{ .follow_symlinks = false })) |st| {
        if (st.size > 0) return true;
    } else |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        else => return true,
    }

    const commondir_file = Dir.path.join(allocator, &.{ git_dir, "commondir" }) catch return true;
    defer allocator.free(commondir_file);
    const raw = Dir.cwd().readFileAlloc(io, commondir_file, allocator, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return true,
    };
    defer allocator.free(raw);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return false;
    const common_attr = if (Dir.path.isAbsolute(trimmed))
        Dir.path.join(allocator, &.{ trimmed, "info", "attributes" }) catch return true
    else
        Dir.path.join(allocator, &.{ git_dir, trimmed, "info", "attributes" }) catch return true;
    defer allocator.free(common_attr);
    if (Dir.cwd().statFile(io, common_attr, .{ .follow_symlinks = false })) |st| {
        if (st.size > 0) return true;
    } else |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        else => return true,
    }
    return false;
}

fn clearTreeCache(
    allocator: std.mem.Allocator,
    tree_cache: *std.StringHashMapUnmanaged(TreeCacheEntry),
    owned_keys: *std.ArrayList([]u8),
) void {
    tree_cache.clearRetainingCapacity();
    for (owned_keys.items) |k| allocator.free(k);
    owned_keys.clearRetainingCapacity();
}

const max_tree_ext_depth: usize = 256;

fn parseTreeExtNode(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    pos: *usize,
    end: usize,
    parent_prefix: ?[]const u8,
    depth: usize,
    tree_cache: *std.StringHashMapUnmanaged(TreeCacheEntry),
    owned_keys: *std.ArrayList([]u8),
) bool {
    if (depth > max_tree_ext_depth) return false;
    const nul = std.mem.indexOfScalarPos(u8, bytes[0..end], pos.*, 0) orelse return false;
    const comp = bytes[pos.*..nul];
    pos.* = nul + 1;

    const nl = std.mem.indexOfScalarPos(u8, bytes[0..end], pos.*, '\n') orelse return false;
    const counts = bytes[pos.*..nl];
    pos.* = nl + 1;

    const sp = std.mem.indexOfScalar(u8, counts, ' ') orelse return false;
    if (std.mem.indexOfScalarPos(u8, counts, sp + 1, ' ') != null) return false;
    const entry_count = std.fmt.parseInt(i32, counts[0..sp], 10) catch return false;
    const subtree_count = std.fmt.parseInt(u32, counts[sp + 1 ..], 10) catch return false;

    var sha1: ?[20]u8 = null;
    var sha1_offset: ?usize = null;
    if (entry_count >= 0) {
        if (end - pos.* < 20) return false;
        sha1_offset = pos.*;
        sha1 = bytes[pos.*..][0..20].*;
        pos.* += 20;
    }

    const full_path: []const u8 = if (parent_prefix == null) blk: {
        if (comp.len != 0) return false;
        break :blk "";
    } else blk: {
        if (comp.len == 0) return false;
        const owned = if (parent_prefix.?.len == 0)
            allocator.dupe(u8, comp) catch return false
        else
            std.fmt.allocPrint(allocator, "{s}/{s}", .{ parent_prefix.?, comp }) catch return false;
        owned_keys.append(allocator, owned) catch {
            allocator.free(owned);
            return false;
        };
        break :blk owned;
    };

    if (tree_cache.contains(full_path)) return false;
    tree_cache.put(allocator, full_path, .{
        .entry_count = entry_count,
        .sha1 = sha1,
        .sha1_byte_offset = sha1_offset,
    }) catch return false;

    var i: u32 = 0;
    while (i < subtree_count) : (i += 1) {
        if (!parseTreeExtNode(allocator, bytes, pos, end, full_path, depth + 1, tree_cache, owned_keys)) {
            return false;
        }
    }
    return true;
}

fn sortIndexEntriesByLeaf(entries: []const IndexEntry, idxs: []u32) void {
    if (idxs.len <= 1) return;
    var sorted = true;
    var i: usize = 1;
    while (i < idxs.len) : (i += 1) {
        if (std.mem.order(u8, leafName(entries[idxs[i - 1]].path), leafName(entries[idxs[i]].path)) != .lt) {
            sorted = false;
            break;
        }
    }
    if (sorted) return;
    const Ctx = struct {
        entries: []const IndexEntry,
        fn lessThan(ctx: @This(), a: u32, b: u32) bool {
            return std.mem.order(u8, leafName(ctx.entries[a].path), leafName(ctx.entries[b].path)) == .lt;
        }
    };
    std.mem.sortUnstable(u32, idxs, Ctx{ .entries = entries }, Ctx.lessThan);
}

fn sortStringSlice(items: [][]const u8) void {
    if (items.len <= 1) return;
    var sorted = true;
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        if (std.mem.order(u8, items[i - 1], items[i]) != .lt) {
            sorted = false;
            break;
        }
    }
    if (sorted) return;
    const Ctx = struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    };
    std.mem.sortUnstable([]const u8, items, {}, Ctx.lessThan);
}

/// Parses `env.index_file` into a zero-copy `ParsedIndex` (entries + `TREE` cache + dir tree).
/// Always verifies the 20-byte SHA-1 trailer.
/// Returns `null` on missing, corrupt, unsupported, split/sparse/FSMN, unmerged, assume-unchanged,
/// skip-worktree, gitlink, or unsorted index so callers fall back cleanly to Git plumbing.
pub fn parseIndex(allocator: std.mem.Allocator, io: Io, env: runner.GitEnv) ?ParsedIndex {
    return parseIndexFallible(allocator, io, env, true) catch null;
}

/// Parses `env.index_file` without blocking on trailer SHA-1 so callers can overlap
/// `verifyTrailer(&parsed)` with `scanWorkTree`. Callers MUST verify `verifyTrailer(&parsed)`
/// before trusting `parsed` for output or mutation.
pub fn parseIndexUnverified(allocator: std.mem.Allocator, io: Io, env: runner.GitEnv) ?ParsedIndex {
    return parseIndexFallible(allocator, io, env, false) catch null;
}

pub fn verifyTrailer(parsed: *const ParsedIndex) bool {
    if (parsed.bytes.len < 32) return false;
    const body_end = parsed.bytes.len - 20;
    var expected: [20]u8 = undefined;
    Sha1.hash(parsed.bytes[0..body_end], &expected, .{});
    return std.mem.eql(u8, &expected, parsed.bytes[body_end..parsed.bytes.len]);
}

fn parseIndexFallible(allocator: std.mem.Allocator, io: Io, env: runner.GitEnv, check_trailer: bool) !ParsedIndex {
    const file = try Dir.cwd().openFile(io, env.index_file, .{ .follow_symlinks = false });
    defer file.close(io);

    const st = try file.stat(io);
    if (st.kind != .file) return error.UnsupportedIndex;
    if (st.size < 32 or st.size > max_index_bytes) return error.UnsupportedIndex;
    const index_mtime_sec: i64 = @intCast(@divFloor(st.mtime.toNanoseconds(), 1_000_000_000));

    const bytes = try allocator.alloc(u8, @intCast(st.size));
    errdefer allocator.free(bytes);

    var read_buf: [8192]u8 = undefined;
    var fr = file.reader(io, &read_buf);
    try fr.interface.readSliceAll(bytes);

    if (bytes.len < 32) return error.UnsupportedIndex;
    if (!std.mem.eql(u8, bytes[0..4], "DIRC")) return error.UnsupportedIndex;

    const version = readU32Be(bytes, 4);
    if (version != 2 and version != 3) return error.UnsupportedIndex;

    const entry_count_u32 = readU32Be(bytes, 8);
    if (entry_count_u32 > std.math.maxInt(i32)) return error.UnsupportedIndex;
    const entry_count: usize = entry_count_u32;

    const body_end = bytes.len - 20;
    if (entry_count > (body_end - 12) / 62) return error.UnsupportedIndex;

    if (check_trailer) {
        var expected_trailer: [20]u8 = undefined;
        Sha1.hash(bytes[0..body_end], &expected_trailer, .{});
        if (!std.mem.eql(u8, &expected_trailer, bytes[body_end..bytes.len])) return error.UnsupportedIndex;
    }

    var entries: []IndexEntry = if (entry_count > 0)
        try allocator.alloc(IndexEntry, entry_count)
    else
        &.{};
    errdefer if (entries.len > 0) allocator.free(entries);

    var offset: usize = 12;
    var has_gitattributes = false;
    var prev_path: ?[]const u8 = null;

    for (0..entry_count) |i| {
        if (offset + 62 > body_end) return error.UnsupportedIndex;
        const entry_start = offset;
        const mtime_sec = readU32Be(bytes, entry_start + 8);
        const mtime_nsec = readU32Be(bytes, entry_start + 12);
        const mode = readU32Be(bytes, entry_start + 24);
        const size = readU32Be(bytes, entry_start + 36);
        const sha1: [20]u8 = bytes[entry_start + 40 ..][0..20].*;
        const flags = readU16Be(bytes, entry_start + 60);

        const kind_bits = mode & 0o170000;
        if (kind_bits == 0o160000 or kind_bits == 0o040000) return error.UnsupportedIndex;
        if (mode != 0o100644 and mode != 0o100755 and mode != 0o120000) return error.UnsupportedIndex;
        if ((flags & 0x8000) != 0) return error.UnsupportedIndex; // assume-unchanged
        if (((flags >> 12) & 0x3) != 0) return error.UnsupportedIndex; // unmerged stage != 0

        var cursor = entry_start + 62;
        if ((flags & 0x4000) != 0) {
            if (version < 3 or cursor + 2 > body_end) return error.UnsupportedIndex;
            const ext_flags = readU16Be(bytes, cursor);
            // Reject skip-worktree (0x4000), intent-to-add (0x2000), and any unknown v3 extended flag.
            if (ext_flags != 0) return error.UnsupportedIndex;
            cursor += 2;
        }

        const name_len = flags & 0x0FFF;
        const name_end = if (name_len < 0x0FFF) blk: {
            const candidate = cursor + name_len;
            if (candidate >= body_end or bytes[candidate] != 0) return error.UnsupportedIndex;
            break :blk candidate;
        } else blk: {
            const nul_rel = std.mem.indexOfScalar(u8, bytes[cursor..body_end], 0) orelse return error.UnsupportedIndex;
            break :blk cursor + nul_rel;
        };

        const path = bytes[cursor..name_end];
        if (path.len == 0) return error.UnsupportedIndex;
        if (prev_path) |pp| {
            if (std.mem.order(u8, pp, path) != .lt) return error.UnsupportedIndex;
        }
        prev_path = path;

        if (!has_gitattributes and std.ascii.eqlIgnoreCase(leafName(path), ".gitattributes")) {
            has_gitattributes = true;
        }

        const unpadded = name_end - entry_start;
        offset = entry_start + ((unpadded + 8) & ~@as(usize, 7));
        if (offset > body_end) return error.UnsupportedIndex;

        entries[i] = .{
            .byte_offset = entry_start,
            .mtime_sec = mtime_sec,
            .mtime_nsec = mtime_nsec,
            .mode = mode,
            .size = size,
            .sha1 = sha1,
            .path = path,
        };
    }

    var tree_cache: std.StringHashMapUnmanaged(TreeCacheEntry) = .empty;
    errdefer tree_cache.deinit(allocator);
    var owned_tree_keys: std.ArrayList([]u8) = .empty;
    errdefer {
        for (owned_tree_keys.items) |k| allocator.free(k);
        owned_tree_keys.deinit(allocator);
    }

    while (offset < body_end) {
        if (offset + 8 > body_end) return error.UnsupportedIndex;
        const sig = bytes[offset .. offset + 4];
        const ext_size: usize = readU32Be(bytes, offset + 4);
        offset += 8;
        if (ext_size > body_end - offset) return error.UnsupportedIndex;

        if (std.mem.eql(u8, sig, "link") or
            std.mem.eql(u8, sig, "sdir") or
            std.mem.eql(u8, sig, "FSMN"))
        {
            return error.UnsupportedIndex;
        } else if (std.mem.eql(u8, sig, "TREE")) {
            var pos = offset;
            const ext_end = offset + ext_size;
            clearTreeCache(allocator, &tree_cache, &owned_tree_keys);
            if (ext_size > 0) {
                if (!parseTreeExtNode(allocator, bytes, &pos, ext_end, null, 0, &tree_cache, &owned_tree_keys) or pos != ext_end) {
                    clearTreeCache(allocator, &tree_cache, &owned_tree_keys);
                }
            }
        } else if (sig[0] >= 'a' and sig[0] <= 'z') {
            return error.UnsupportedIndex;
        }

        offset += ext_size;
    }

    if (!has_gitattributes) {
        has_gitattributes = hasNonEmptyAttributesFile(allocator, io, env.git_dir);
    }

    const root_tree_sha: ?[20]u8 = if (tree_cache.get("")) |root_tc| blk: {
        if (root_tc.entry_count == @as(i32, @intCast(entry_count)) and root_tc.sha1 != null) {
            break :blk root_tc.sha1;
        }
        break :blk null;
    } else null;

    // Build `tracked_dirs` covering all dirs containing tracked files AND all ancestor dirs up to `""`.
    // Dir 0 is always root `""`.
    var dir_map: std.StringHashMapUnmanaged(u32) = .empty;
    defer dir_map.deinit(allocator);
    var dir_paths: std.ArrayList([]const u8) = .empty;
    defer dir_paths.deinit(allocator);
    var parent_indices: std.ArrayList(u32) = .empty;
    defer parent_indices.deinit(allocator);

    try dir_map.put(allocator, "", 0);
    try dir_paths.append(allocator, "");
    try parent_indices.append(allocator, 0);

    for (entries) |entry| {
        const parent = dirName(entry.path);
        if (parent.len == 0 or dir_map.contains(parent)) continue;

        // Walk upward to the first already-registered ancestor, then register top-down.
        var missing: std.ArrayList([]const u8) = .empty;
        defer missing.deinit(allocator);
        var cur = parent;
        while (cur.len > 0 and !dir_map.contains(cur)) {
            try missing.append(allocator, cur);
            cur = dirName(cur);
        }
        var p_idx: u32 = dir_map.get(cur) orelse 0;
        var k: usize = missing.items.len;
        while (k > 0) {
            k -= 1;
            const d_path = missing.items[k];
            const d_idx: u32 = @intCast(dir_paths.items.len);
            try dir_paths.append(allocator, d_path);
            try parent_indices.append(allocator, p_idx);
            try dir_map.put(allocator, d_path, d_idx);
            p_idx = d_idx;
        }
    }

    const dir_count = dir_paths.items.len;
    const direct_counts = try allocator.alloc(usize, dir_count);
    defer allocator.free(direct_counts);
    @memset(direct_counts, 0);

    const child_counts = try allocator.alloc(usize, dir_count);
    defer allocator.free(child_counts);
    @memset(child_counts, 0);

    // Pass 1: count direct files per dir and child dirs per parent dir.
    for (entries) |entry| {
        const d_idx = dir_map.get(dirName(entry.path)) orelse return error.UnsupportedIndex;
        direct_counts[d_idx] += 1;
    }
    for (1..dir_count) |di| {
        child_counts[parent_indices.items[di]] += 1;
    }

    const direct_files_buf: []u32 = if (entry_count > 0)
        try allocator.alloc(u32, entry_count)
    else
        &.{};
    errdefer if (direct_files_buf.len > 0) allocator.free(direct_files_buf);

    const total_child_dirs = dir_count - 1;
    const child_dirs_buf: [][]const u8 = if (total_child_dirs > 0)
        try allocator.alloc([]const u8, total_child_dirs)
    else
        &.{};
    errdefer if (child_dirs_buf.len > 0) allocator.free(child_dirs_buf);

    const tracked_dirs = try allocator.alloc(DirInfo, dir_count);
    errdefer allocator.free(tracked_dirs);

    const direct_cursors = try allocator.alloc(usize, dir_count);
    defer allocator.free(direct_cursors);
    const child_cursors = try allocator.alloc(usize, dir_count);
    defer allocator.free(child_cursors);

    var d_off: usize = 0;
    var c_off: usize = 0;
    for (0..dir_count) |di| {
        const dc = direct_counts[di];
        const cc = child_counts[di];
        direct_cursors[di] = d_off;
        child_cursors[di] = c_off;
        tracked_dirs[di] = .{
            .rel_path = dir_paths.items[di],
            .direct_files = direct_files_buf[d_off .. d_off + dc],
            .child_dirs = child_dirs_buf[c_off .. c_off + cc],
        };
        d_off += dc;
        c_off += cc;
    }

    // Pass 2: scatter direct file indices and child dir leaf names (handles interleaved entries).
    for (entries, 0..) |entry, ei| {
        const d_idx = dir_map.get(dirName(entry.path)) orelse return error.UnsupportedIndex;
        direct_files_buf[direct_cursors[d_idx]] = @intCast(ei);
        direct_cursors[d_idx] += 1;
    }
    for (1..dir_count) |di| {
        const p_idx = parent_indices.items[di];
        child_dirs_buf[child_cursors[p_idx]] = leafName(dir_paths.items[di]);
        child_cursors[p_idx] += 1;
    }

    for (tracked_dirs) |d| {
        sortIndexEntriesByLeaf(entries, d.direct_files);
        sortStringSlice(d.child_dirs);
    }

    return .{
        .bytes = bytes,
        .index_mtime_sec = index_mtime_sec,
        .version = version,
        .entries = entries,
        .tree_cache = tree_cache,
        .root_tree_sha = root_tree_sha,
        .tracked_dirs = tracked_dirs,
        .has_gitattributes = has_gitattributes,
        .direct_files_buf = direct_files_buf,
        .child_dirs_buf = child_dirs_buf,
        .owned_tree_keys = owned_tree_keys,
    };
}

fn binarySearchDirectFileLocal(entries: []const IndexEntry, direct_files: []const u32, name: []const u8) ?usize {
    var lo: usize = 0;
    var hi: usize = direct_files.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const ei = direct_files[mid];
        switch (std.mem.order(u8, leafName(entries[ei].path), name)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return mid,
        }
    }
    return null;
}

fn binarySearchChildDirIdx(child_dirs: []const []const u8, name: []const u8) ?usize {
    var lo: usize = 0;
    var hi: usize = child_dirs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, child_dirs[mid], name)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return mid,
        }
    }
    return null;
}

/// Returns true if `name` case-insensitively matches any tracked file or child directory
/// in `dir_info` (excluding optional self index when checking an unseen tracked entry).
fn dirHasCaseCollision(
    entries: []const IndexEntry,
    dir_info: DirInfo,
    name: []const u8,
    skip_entry_idx: ?u32,
    skip_child_dir_idx: ?usize,
) bool {
    for (dir_info.direct_files) |ei| {
        if (skip_entry_idx != null and skip_entry_idx.? == ei) continue;
        const leaf = leafName(entries[ei].path);
        if (leaf.len == name.len and std.ascii.eqlIgnoreCase(leaf, name)) return true;
    }
    for (dir_info.child_dirs, 0..) |cd, ci| {
        if (skip_child_dir_idx != null and skip_child_dir_idx.? == ci) continue;
        if (cd.len == name.len and std.ascii.eqlIgnoreCase(cd, name)) return true;
    }
    return false;
}

fn isProperPrefixOfAnyExclude(rel: []const u8, patterns: []const []const u8) bool {
    for (patterns) |raw_pat| {
        const pat = runner.normalizeExcludePattern(raw_pat);
        if (pat.len == 0) continue;
        if (std.mem.startsWith(u8, pat, "**/")) return true;
        if (std.mem.indexOfAny(u8, pat, "*?[\\") != null) {
            if (std.mem.indexOfScalar(u8, pat, '/') != null) return true;
            continue;
        }
        if (pat.len > rel.len and pat[rel.len] == '/' and std.mem.startsWith(u8, pat, rel)) {
            return true;
        }
    }
    return false;
}

fn joinRel(allocator: std.mem.Allocator, parent: []const u8, name: []const u8) ![]u8 {
    if (parent.len == 0) return allocator.dupe(u8, name);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ parent, name });
}

fn hasUnsupportedExcludeSyntax(patterns: []const []const u8) bool {
    for (patterns) |raw_pat| {
        const pat = runner.normalizeExcludePattern(raw_pat);
        if (pat.len == 0) continue;
        if (std.mem.indexOfAny(u8, pat, "[\\") != null) return true;
        var it = std.mem.splitScalar(u8, pat, '/');
        while (it.next()) |seg| {
            if (std.mem.indexOf(u8, seg, "**") != null and !std.mem.eql(u8, seg, "**")) {
                return true;
            }
        }
    }
    return false;
}

fn statRelPathNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) !File.Stat {
    const parent = dirName(rel_path);
    if (parent.len == 0) {
        return root_dir.statFile(io, rel_path, .{ .follow_symlinks = false });
    }
    var parent_dir = try openDirNoFollowByRel(io, root_dir, parent);
    defer parent_dir.close(io);
    return parent_dir.statFile(io, leafName(rel_path), .{ .follow_symlinks = false });
}

fn openDirNoFollowByRel(io: Io, root_dir: Dir, rel_path: []const u8) !Dir {
    var cur = root_dir;
    var cur_owned = false;
    errdefer if (cur_owned) cur.close(io);

    var it = std.mem.splitScalar(u8, rel_path, '/');
    while (it.next()) |comp| {
        if (comp.len == 0) continue;
        const next = try cur.openDir(io, comp, .{
            .iterate = true,
            .follow_symlinks = false,
        });
        if (cur_owned) cur.close(io);
        cur = next;
        cur_owned = true;
    }
    if (!cur_owned) return error.FileNotFound;
    return cur;
}

const WorkerOut = struct {
    dirty: std.ArrayList(DirtyEntry) = .empty,
    untracked: std.ArrayList(UntrackedCandidate) = .empty,
    needs_fallback: bool = false,
    err: ?anyerror = null,

    fn deinit(self: *WorkerOut, allocator: std.mem.Allocator) void {
        for (self.untracked.items) |u| allocator.free(u.rel_path);
        self.untracked.deinit(allocator);
        self.dirty.deinit(allocator);
        self.* = undefined;
    }
};

const ScanShared = struct {
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    parsed: *const ParsedIndex,
    root_dir: Dir,
    next_dir: std.atomic.Value(usize),
    abort_flag: std.atomic.Value(bool),
};

const EntryMeta = struct {
    name: []const u8,
    kind: File.Kind,
    size: u64,
    mtime_sec: i64,
    mtime_nsec: i64,
    perm_bits: u32,
};

fn checkFileDirty(
    allocator: std.mem.Allocator,
    io: Io,
    shared: *const ScanShared,
    dir: Dir,
    dir_info: DirInfo,
    entry_idx: u32,
    meta: EntryMeta,
) !?DirtyKind {
    const entry = shared.parsed.entries[entry_idx];
    const is_symlink_entry = entry.mode == 0o120000;

    if (is_symlink_entry) {
        if (meta.kind != .sym_link) return .typechange;
        var link_buf: [Dir.max_path_bytes]u8 = undefined;
        const link_len = dir.readLink(io, meta.name, &link_buf) catch return .symlink_modified;
        const target_sha = computeGitBlobSha1(link_buf[0..link_len]);
        if (!std.mem.eql(u8, &target_sha, &entry.sha1)) return .symlink_modified;
        return null;
    }

    if (meta.kind != .file) return .typechange;

    // Git `ce_mode_from_stat` checks S_IXUSR (0o100), not 0o111.
    const expected_mode: u32 = if ((meta.perm_bits & 0o100) != 0) 0o100755 else 0o100644;
    const mode_changed = expected_mode != entry.mode;

    const size_changed = meta.size >= 0x1_0000_0000 or @as(u32, @truncate(meta.size)) != entry.size;
    const mtime_sec_changed = meta.mtime_sec != @as(i64, entry.mtime_sec);
    const mtime_nsec_changed = (!shared.env.check_stat_minimal) and (meta.mtime_nsec != @as(i64, entry.mtime_nsec));

    if (!size_changed) {
        // Re-hash on racy-git entries OR stat-dirty same-size entries (prevents false
        // positives when read-only `git diff` runs with `-c diff.autoRefreshIndex=false`,
        // notably on touched-but-identical binary files).
        const needs_rehash = mtime_sec_changed or
            mtime_nsec_changed or
            @as(i64, entry.mtime_sec) >= shared.parsed.index_mtime_sec or
            entry.mtime_sec == 0;
        if (needs_rehash) {
            if (shared.parsed.has_gitattributes or meta.size > max_racy_hash_bytes) {
                return .modified_regular;
            }
            const file_bytes = dir.readFileAlloc(io, meta.name, allocator, .limited(@intCast(max_racy_hash_bytes))) catch {
                return .modified_regular;
            };
            defer allocator.free(file_bytes);
            const blob_sha = computeGitBlobSha1(file_bytes);
            if (!std.mem.eql(u8, &blob_sha, &entry.sha1)) {
                return .modified_regular;
            }
        }
        return if (mode_changed) .mode_only else null;
    }

    _ = dir_info;
    return .modified_regular;
}

fn processDirEntry(
    allocator: std.mem.Allocator,
    io: Io,
    shared: *const ScanShared,
    dir: Dir,
    dir_idx: usize,
    dir_info: DirInfo,
    seen_files: []bool,
    seen_dirs: []bool,
    meta: EntryMeta,
    out: *WorkerOut,
) !void {
    if (std.mem.eql(u8, meta.name, ".") or std.mem.eql(u8, meta.name, "..")) return;
    if (isDotGitName(meta.name)) {
        if (dir_idx != 0 or !std.mem.eql(u8, meta.name, ".git")) {
            out.needs_fallback = true;
        }
        return;
    }
    if (dir_idx == 0 and isRootMetafsName(meta.name)) return;

    if (meta.kind == .directory) {
        if (binarySearchChildDirIdx(dir_info.child_dirs, meta.name)) |c_idx| {
            seen_dirs[c_idx] = true;
            return;
        }
        if (binarySearchDirectFileLocal(shared.parsed.entries, dir_info.direct_files, meta.name) != null) {
            out.needs_fallback = true; // file -> dir transition
            return;
        }
        if (comptime fs_may_normalize_unicode) {
            if (hasNonAscii(meta.name)) {
                out.needs_fallback = true;
                return;
            }
        }
        if (dirHasCaseCollision(shared.parsed.entries, dir_info, meta.name, null, null)) {
            out.needs_fallback = true;
            return;
        }
        const rel = try joinRel(allocator, dir_info.rel_path, meta.name);
        errdefer allocator.free(rel);
        if (runner.matchesAnyExcludePattern(rel, shared.env.ephemeral_excludes)) {
            allocator.free(rel);
            return;
        }
        if (isProperPrefixOfAnyExclude(rel, shared.env.ephemeral_excludes)) {
            allocator.free(rel);
            out.needs_fallback = true;
            return;
        }
        try out.untracked.append(allocator, .{ .rel_path = rel, .is_dir = true });
        return;
    }

    if (binarySearchDirectFileLocal(shared.parsed.entries, dir_info.direct_files, meta.name)) |local_idx| {
        const entry_idx = dir_info.direct_files[local_idx];
        seen_files[local_idx] = true;
        if (meta.kind != .file and meta.kind != .sym_link) {
            out.needs_fallback = true;
            return;
        }
        if (try checkFileDirty(allocator, io, shared, dir, dir_info, entry_idx, meta)) |dk| {
            if (isMetaConfigBasename(meta.name)) {
                out.needs_fallback = true;
                return;
            }
            try out.dirty.append(allocator, .{ .entry_idx = entry_idx, .kind = dk });
        }
        return;
    }

    if (binarySearchChildDirIdx(dir_info.child_dirs, meta.name) != null) {
        out.needs_fallback = true; // dir -> file/symlink/special transition
        return;
    }

    // Git ignores untracked FIFOs, Unix domain sockets, and device nodes in `status` and `add -A`.
    if (meta.kind != .file and meta.kind != .sym_link) {
        return;
    }

    if (isMetaConfigBasename(meta.name)) {
        out.needs_fallback = true;
        return;
    }
    if (comptime fs_may_normalize_unicode) {
        if (hasNonAscii(meta.name)) {
            out.needs_fallback = true;
            return;
        }
    }
    if (dirHasCaseCollision(shared.parsed.entries, dir_info, meta.name, null, null)) {
        out.needs_fallback = true;
        return;
    }

    const rel = try joinRel(allocator, dir_info.rel_path, meta.name);
    errdefer allocator.free(rel);
    if (runner.matchesAnyExcludePattern(rel, shared.env.ephemeral_excludes)) {
        allocator.free(rel);
        return;
    }
    try out.untracked.append(allocator, .{ .rel_path = rel, .is_dir = false });
}

fn entryMetaFromStat(name: []const u8, st: File.Stat) EntryMeta {
    const ns = st.mtime.toNanoseconds();
    const perm_bits: u32 = if (builtin.os.tag == .windows) 0 else @intCast(st.permissions.toMode() & 0o7777);
    return .{
        .name = name,
        .kind = st.kind,
        .size = st.size,
        .mtime_sec = @intCast(@divFloor(ns, 1_000_000_000)),
        .mtime_nsec = @intCast(@mod(ns, 1_000_000_000)),
        .perm_bits = perm_bits,
    };
}

fn scanDirWithIterate(
    allocator: std.mem.Allocator,
    io: Io,
    shared: *const ScanShared,
    dir: Dir,
    dir_idx: usize,
    dir_info: DirInfo,
    seen_files: []bool,
    seen_dirs: []bool,
    out: *WorkerOut,
) !void {
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (isDotGitName(entry.name)) {
            if (dir_idx != 0 or !std.mem.eql(u8, entry.name, ".git")) {
                out.needs_fallback = true;
                return;
            }
            continue;
        }
        if (dir_idx == 0 and isRootMetafsName(entry.name)) continue;
        const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => {
                out.needs_fallback = true;
                return;
            },
        };
        try processDirEntry(allocator, io, shared, dir, dir_idx, dir_info, seen_files, seen_dirs, entryMetaFromStat(entry.name, st), out);
        if (out.needs_fallback or out.dirty.items.len > max_fast_dirty or out.untracked.items.len > max_fast_untracked) {
            out.needs_fallback = true;
            return;
        }
    }
}

const darwin = if (builtin.os.tag == .macos) struct {
    const ATTR_BIT_MAP_COUNT: u16 = 5;
    const ATTR_CMN_NAME: u32 = 0x00000001;
    const ATTR_CMN_OBJTYPE: u32 = 0x00000008;
    const ATTR_CMN_MODTIME: u32 = 0x00000400;
    const ATTR_CMN_ACCESSMASK: u32 = 0x00020000;
    const ATTR_CMN_RETURNED_ATTRS: u32 = 0x80000000;
    const ATTR_FILE_DATALENGTH: u32 = 0x00000200;

    const VREG: u32 = 1;
    const VDIR: u32 = 2;
    const VLNK: u32 = 5;

    const AttrList = extern struct {
        bitmapcount: u16,
        reserved: u16,
        commonattr: u32,
        volattr: u32,
        dirattr: u32,
        fileattr: u32,
        forkattr: u32,
    };

    extern "c" fn getattrlistbulk(
        dirfd: c_int,
        attrList: *AttrList,
        attrBuf: *anyopaque,
        attrBufSize: usize,
        options: u64,
    ) c_int;
} else struct {};

fn scanDirDarwinBulk(
    allocator: std.mem.Allocator,
    io: Io,
    shared: *const ScanShared,
    dir: Dir,
    dir_idx: usize,
    dir_info: DirInfo,
    seen_files: []bool,
    seen_dirs: []bool,
    attr_buf: []u8,
    out: *WorkerOut,
) !bool {
    if (comptime builtin.os.tag != .macos) {
        return false;
    } else {
        var attr_list: darwin.AttrList = .{
            .bitmapcount = darwin.ATTR_BIT_MAP_COUNT,
            .reserved = 0,
            .commonattr = darwin.ATTR_CMN_RETURNED_ATTRS |
                darwin.ATTR_CMN_NAME |
                darwin.ATTR_CMN_OBJTYPE |
                darwin.ATTR_CMN_MODTIME |
                darwin.ATTR_CMN_ACCESSMASK,
            .volattr = 0,
            .dirattr = 0,
            .fileattr = darwin.ATTR_FILE_DATALENGTH,
            .forkattr = 0,
        };

        var batches_read: usize = 0;
        while (true) {
            const count = darwin.getattrlistbulk(dir.handle, &attr_list, attr_buf.ptr, attr_buf.len, 0);
            if (count < 0) {
                if (batches_read > 0) {
                    out.needs_fallback = true;
                    return true;
                }
                return false;
            }
            if (count == 0) return true;
            batches_read += 1;

            var pos: usize = 0;
            var n: c_int = 0;
            while (n < count) : (n += 1) {
                if (pos + 4 > attr_buf.len) {
                    out.needs_fallback = true;
                    return true;
                }
                const rec_len: usize = std.mem.readInt(u32, attr_buf[pos..][0..4], native_endian);
                if (rec_len < 24 or pos + rec_len > attr_buf.len) {
                    out.needs_fallback = true;
                    return true;
                }
                const rec_end = pos + rec_len;
                var cur = pos + 4;

                // ATTR_CMN_RETURNED_ATTRS (attribute_set_t: 5 * u32) is always first.
                const ret_common = std.mem.readInt(u32, attr_buf[cur..][0..4], native_endian);
                const ret_file = std.mem.readInt(u32, attr_buf[cur + 12 ..][0..4], native_endian);
                cur += 20;

                if ((ret_common & darwin.ATTR_CMN_NAME) == 0 or cur + 8 > rec_end) {
                    out.needs_fallback = true;
                    return true;
                }
                const name_ref_base = cur;
                const name_offset = std.mem.readInt(i32, attr_buf[cur..][0..4], native_endian);
                const name_len = std.mem.readInt(u32, attr_buf[cur + 4 ..][0..4], native_endian);
                cur += 8;

                const name_start_i: i64 = @as(i64, @intCast(name_ref_base)) + @as(i64, name_offset);
                if (name_start_i < @as(i64, @intCast(pos)) or name_start_i >= @as(i64, @intCast(rec_end))) {
                    out.needs_fallback = true;
                    return true;
                }
                const name_start: usize = @intCast(name_start_i);
                if (name_len == 0 or name_len > rec_end - name_start) {
                    out.needs_fallback = true;
                    return true;
                }
                var name = attr_buf[name_start .. name_start + name_len];
                if (name.len > 0 and name[name.len - 1] == 0) name = name[0 .. name.len - 1];
                if (name.len == 0) {
                    out.needs_fallback = true;
                    return true;
                }

                var has_objtype = false;
                var obj_type: u32 = 0;
                if ((ret_common & darwin.ATTR_CMN_OBJTYPE) != 0) {
                    if (cur + 4 > rec_end) {
                        out.needs_fallback = true;
                        return true;
                    }
                    obj_type = std.mem.readInt(u32, attr_buf[cur..][0..4], native_endian);
                    cur += 4;
                    has_objtype = true;
                }

                var has_modtime = false;
                var mtime_sec: i64 = 0;
                var mtime_nsec: i64 = 0;
                if ((ret_common & darwin.ATTR_CMN_MODTIME) != 0) {
                    if (cur + 16 > rec_end) {
                        out.needs_fallback = true;
                        return true;
                    }
                    mtime_sec = std.mem.readInt(i64, attr_buf[cur..][0..8], native_endian);
                    mtime_nsec = std.mem.readInt(i64, attr_buf[cur + 8 ..][0..8], native_endian);
                    cur += 16;
                    has_modtime = true;
                }

                var has_access = false;
                var perm_bits: u32 = 0;
                if ((ret_common & darwin.ATTR_CMN_ACCESSMASK) != 0) {
                    if (cur + 4 > rec_end) {
                        out.needs_fallback = true;
                        return true;
                    }
                    perm_bits = std.mem.readInt(u32, attr_buf[cur..][0..4], native_endian) & 0o7777;
                    cur += 4;
                    has_access = true;
                }

                var has_size = false;
                var file_size: u64 = 0;
                if ((ret_file & darwin.ATTR_FILE_DATALENGTH) != 0) {
                    if (cur + 8 > rec_end) {
                        out.needs_fallback = true;
                        return true;
                    }
                    const raw_size = std.mem.readInt(i64, attr_buf[cur..][0..8], native_endian);
                    if (raw_size >= 0) {
                        file_size = @intCast(raw_size);
                        has_size = true;
                    }
                    cur += 8;
                }

                pos = rec_end;

                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                if (isDotGitName(name)) {
                    if (dir_idx != 0 or !std.mem.eql(u8, name, ".git")) {
                        out.needs_fallback = true;
                        return true;
                    }
                    continue;
                }
                if (dir_idx == 0 and isRootMetafsName(name)) continue;

                const meta: EntryMeta = if (has_objtype and obj_type == darwin.VDIR) .{
                    .name = name,
                    .kind = .directory,
                    .size = 0,
                    .mtime_sec = 0,
                    .mtime_nsec = 0,
                    .perm_bits = 0,
                } else if (has_objtype and obj_type == darwin.VREG and has_modtime and has_access and has_size) .{
                    .name = name,
                    .kind = .file,
                    .size = file_size,
                    .mtime_sec = mtime_sec,
                    .mtime_nsec = mtime_nsec,
                    .perm_bits = perm_bits,
                } else blk: {
                    const st = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => {
                            out.needs_fallback = true;
                            return true;
                        },
                    };
                    break :blk entryMetaFromStat(name, st);
                };

                try processDirEntry(allocator, io, shared, dir, dir_idx, dir_info, seen_files, seen_dirs, meta, out);
                if (out.needs_fallback or out.dirty.items.len > max_fast_dirty or out.untracked.items.len > max_fast_untracked) {
                    out.needs_fallback = true;
                    return true;
                }
            }
        }
    }
}

fn scanWorker(shared: *ScanShared, out: *WorkerOut) void {
    const allocator = shared.allocator;
    const io = shared.io;

    const attr_buf: []align(8) u8 = if (comptime builtin.os.tag == .macos)
        allocator.alignedAlloc(u8, .@"8", 65536) catch |err| {
            out.err = err;
            return;
        }
    else
        &.{};
    defer if (comptime builtin.os.tag == .macos) allocator.free(attr_buf);

    while (true) {
        if (shared.abort_flag.load(.monotonic)) return;
        const dir_idx = shared.next_dir.fetchAdd(1, .monotonic);
        if (dir_idx >= shared.parsed.tracked_dirs.len) return;

        const dir_info = shared.parsed.tracked_dirs[dir_idx];
        const dir_owned = dir_idx != 0;
        const dir: Dir = if (dir_idx == 0)
            shared.root_dir
        else
            openDirNoFollowByRel(io, shared.root_dir, dir_info.rel_path) catch |err| switch (err) {
                error.FileNotFound => {
                    if (dir_info.child_dirs.len > 0) {
                        out.needs_fallback = true;
                        shared.abort_flag.store(true, .monotonic);
                        return;
                    }
                    if (comptime fs_may_normalize_unicode) {
                        if (hasNonAscii(dir_info.rel_path)) {
                            out.needs_fallback = true;
                            shared.abort_flag.store(true, .monotonic);
                            return;
                        }
                    }
                    for (dir_info.direct_files) |ei| {
                        const leaf = leafName(shared.parsed.entries[ei].path);
                        if (isMetaConfigBasename(leaf) or ((comptime fs_may_normalize_unicode) and hasNonAscii(leaf))) {
                            out.needs_fallback = true;
                            shared.abort_flag.store(true, .monotonic);
                            return;
                        }
                        out.dirty.append(allocator, .{ .entry_idx = ei, .kind = .deleted }) catch |e| {
                            out.err = e;
                            return;
                        };
                        if (out.dirty.items.len > max_fast_dirty) {
                            out.needs_fallback = true;
                            shared.abort_flag.store(true, .monotonic);
                            return;
                        }
                    }
                    continue;
                },
                error.NotDir, error.SymLinkLoop => {
                    out.needs_fallback = true;
                    shared.abort_flag.store(true, .monotonic);
                    return;
                },
                else => {
                    out.needs_fallback = true;
                    shared.abort_flag.store(true, .monotonic);
                    return;
                },
            };
        defer if (dir_owned) dir.close(io);

        const seen_files: []bool = if (dir_info.direct_files.len > 0)
            allocator.alloc(bool, dir_info.direct_files.len) catch |err| {
                out.err = err;
                return;
            }
        else
            &.{};
        defer if (seen_files.len > 0) allocator.free(seen_files);
        @memset(seen_files, false);

        const seen_dirs: []bool = if (dir_info.child_dirs.len > 0)
            allocator.alloc(bool, dir_info.child_dirs.len) catch |err| {
                out.err = err;
                return;
            }
        else
            &.{};
        defer if (seen_dirs.len > 0) allocator.free(seen_dirs);
        @memset(seen_dirs, false);

        const dirty_start = out.dirty.items.len;
        const untracked_start = out.untracked.items.len;

        var used_bulk = false;
        if (comptime builtin.os.tag == .macos) {
            used_bulk = scanDirDarwinBulk(allocator, io, shared, dir, dir_idx, dir_info, seen_files, seen_dirs, attr_buf, out) catch |err| {
                out.err = err;
                return;
            };
        }
        if (!used_bulk) {
            // Reset partial directory state before retrying with pure-Zig `dir.iterate()`.
            out.dirty.shrinkRetainingCapacity(dirty_start);
            for (out.untracked.items[untracked_start..]) |u| allocator.free(u.rel_path);
            out.untracked.shrinkRetainingCapacity(untracked_start);
            out.needs_fallback = false;
            @memset(seen_files, false);
            @memset(seen_dirs, false);

            scanDirWithIterate(allocator, io, shared, dir, dir_idx, dir_info, seen_files, seen_dirs, out) catch |err| {
                out.err = err;
                return;
            };
        }

        if (out.needs_fallback) {
            shared.abort_flag.store(true, .monotonic);
            return;
        }

        for (dir_info.child_dirs, 0..) |child_name, ci| {
            if (!seen_dirs[ci]) {
                if (((comptime fs_may_normalize_unicode) and hasNonAscii(child_name)) or
                    dirHasCaseCollision(shared.parsed.entries, dir_info, child_name, null, ci))
                {
                    out.needs_fallback = true;
                    shared.abort_flag.store(true, .monotonic);
                    return;
                }
            }
        }

        for (dir_info.direct_files, 0..) |ei, i| {
            if (!seen_files[i]) {
                const leaf = leafName(shared.parsed.entries[ei].path);
                if (isMetaConfigBasename(leaf) or
                    ((comptime fs_may_normalize_unicode) and hasNonAscii(leaf)) or
                    dirHasCaseCollision(shared.parsed.entries, dir_info, leaf, ei, null))
                {
                    out.needs_fallback = true;
                    shared.abort_flag.store(true, .monotonic);
                    return;
                }
                out.dirty.append(allocator, .{ .entry_idx = ei, .kind = .deleted }) catch |e| {
                    out.err = e;
                    return;
                };
                if (out.dirty.items.len > max_fast_dirty) {
                    out.needs_fallback = true;
                    shared.abort_flag.store(true, .monotonic);
                    return;
                }
            }
        }

        if (out.dirty.items.len > max_fast_dirty or out.untracked.items.len > max_fast_untracked) {
            out.needs_fallback = true;
            shared.abort_flag.store(true, .monotonic);
            return;
        }
    }
}

/// Scans `env.work_tree` in parallel against `parsed` (using Darwin `getattrlistbulk` on macOS
/// and pure-Zig `dir.iterate()` + `statFile` elsewhere).
pub fn scanWorkTree(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    parsed: *const ParsedIndex,
) !ScanResult {
    if (hasUnsupportedExcludeSyntax(env.ephemeral_excludes)) {
        return .{ .dirty = &.{}, .untracked = &.{}, .needs_fallback = true };
    }

    var root_dir = Dir.cwd().openDir(io, env.work_tree, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch {
        return .{ .dirty = &.{}, .untracked = &.{}, .needs_fallback = true };
    };
    defer root_dir.close(io);

    const cpu_count = std.Thread.getCpuCount() catch 4;
    const max_workers = @min(@max(cpu_count, 1), 8);
    const worker_count: usize = if (parsed.tracked_dirs.len <= 8) 1 else @min(max_workers, parsed.tracked_dirs.len);

    var shared: ScanShared = .{
        .allocator = allocator,
        .io = io,
        .env = env,
        .parsed = parsed,
        .root_dir = root_dir,
        .next_dir = .init(0),
        .abort_flag = .init(false),
    };

    const outs = try allocator.alloc(WorkerOut, worker_count);
    for (outs) |*o| o.* = .{};
    defer {
        for (outs) |*o| o.deinit(allocator);
        allocator.free(outs);
    }

    var threads: [7]?std.Thread = .{null} ** 7;
    const extra_count = worker_count - 1;
    for (0..extra_count) |ti| {
        threads[ti] = std.Thread.spawn(.{}, scanWorker, .{ &shared, &outs[ti + 1] }) catch null;
    }

    // Calling thread always acts as worker 0.
    scanWorker(&shared, &outs[0]);

    for (0..extra_count) |ti| {
        if (threads[ti]) |t| {
            t.join();
        } else {
            scanWorker(&shared, &outs[ti + 1]);
        }
    }

    var needs_fallback = false;
    var total_dirty: usize = 0;
    var total_untracked: usize = 0;
    for (outs) |*o| {
        if (o.err) |e| return e;
        if (o.needs_fallback) needs_fallback = true;
        total_dirty += o.dirty.items.len;
        total_untracked += o.untracked.items.len;
    }

    if (needs_fallback or total_dirty > max_fast_dirty or total_untracked > max_fast_untracked) {
        return .{ .dirty = &.{}, .untracked = &.{}, .needs_fallback = true };
    }

    var dirty_all: []DirtyEntry = if (total_dirty > 0) try allocator.alloc(DirtyEntry, total_dirty) else &.{};
    errdefer if (dirty_all.len > 0) allocator.free(dirty_all);

    var untracked_all: []UntrackedCandidate = if (total_untracked > 0) try allocator.alloc(UntrackedCandidate, total_untracked) else &.{};
    var ui: usize = 0;
    errdefer {
        for (untracked_all[0..ui]) |u| allocator.free(u.rel_path);
        if (untracked_all.len > 0) allocator.free(untracked_all);
    }

    var di: usize = 0;
    for (outs) |*o| {
        for (o.dirty.items) |d| {
            dirty_all[di] = d;
            di += 1;
        }
        for (o.untracked.items) |u| {
            untracked_all[ui] = u;
            ui += 1;
        }
        // Ownership transferred to `untracked_all`.
        o.untracked.clearRetainingCapacity();
    }

    if (dirty_all.len > 1) {
        const Ctx = struct {
            fn lessThan(_: void, a: DirtyEntry, b: DirtyEntry) bool {
                return a.entry_idx < b.entry_idx;
            }
        };
        std.mem.sortUnstable(DirtyEntry, dirty_all, {}, Ctx.lessThan);
    }
    if (untracked_all.len > 1) {
        const Ctx = struct {
            fn lessThan(_: void, a: UntrackedCandidate, b: UntrackedCandidate) bool {
                return std.mem.order(u8, a.rel_path, b.rel_path) == .lt;
            }
        };
        std.mem.sortUnstable(UntrackedCandidate, untracked_all, {}, Ctx.lessThan);
    }

    return .{
        .dirty = dirty_all,
        .untracked = untracked_all,
        .needs_fallback = false,
    };
}

/// Reads the tree SHA directly from a loose commit object without spawning `git`.
/// Returns `null` for packed/missing/malformed objects so callers fall back to `runner.resolveTreeSha`.
pub fn resolveCommitTreeShaFast(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    commit_sha: [40]u8,
) ?[40]u8 {
    const objects_dir = resolveObjectsDir(allocator, io, git_dir) catch return null;
    defer allocator.free(objects_dir);

    const obj_path = std.fmt.allocPrint(allocator, "{s}/{s}/{s}", .{
        objects_dir,
        commit_sha[0..2],
        commit_sha[2..40],
    }) catch return null;
    defer allocator.free(obj_path);

    const file = Dir.cwd().openFile(io, obj_path, .{ .follow_symlinks = false }) catch return null;
    defer file.close(io);

    var compressed: [4096]u8 = undefined;
    var fbuf: [4096]u8 = undefined;
    var fr = file.reader(io, &fbuf);
    const n_read = fr.interface.readSliceShort(&compressed) catch return null;
    if (n_read == 0) return null;

    const decomp_buf = allocator.alloc(u8, flate.max_window_len) catch return null;
    defer allocator.free(decomp_buf);

    var in_reader = Io.Reader.fixed(compressed[0..n_read]);
    var decomp = flate.Decompress.init(&in_reader, .zlib, decomp_buf);

    var hdr: [256]u8 = undefined;
    const hdr_len = decomp.reader.readSliceShort(&hdr) catch |err| switch (err) {
        else => return null,
    };
    const data = hdr[0..hdr_len];
    if (!std.mem.startsWith(u8, data, "commit ")) return null;
    const nul = std.mem.indexOfScalar(u8, data, 0) orelse return null;
    const body = data[nul + 1 ..];
    if (!std.mem.startsWith(u8, body, "tree ")) return null;
    const rest = body[5..];
    if (rest.len < 41 or rest[40] != '\n') return null;
    return runner.parseShaHex(rest[0..40]);
}

fn baseNameCompare(a_name: []const u8, a_is_dir: bool, b_name: []const u8, b_is_dir: bool) std.math.Order {
    const min_len = @min(a_name.len, b_name.len);
    const cmp = std.mem.order(u8, a_name[0..min_len], b_name[0..min_len]);
    if (cmp != .eq) return cmp;
    const c_a: u16 = if (a_name.len > min_len) a_name[min_len] else if (a_is_dir) '/' else 0;
    const c_b: u16 = if (b_name.len > min_len) b_name[min_len] else if (b_is_dir) '/' else 0;
    return std.math.order(c_a, c_b);
}

pub fn writeLooseObject(
    allocator: std.mem.Allocator,
    io: Io,
    objects_dir: []const u8,
    sha1: [20]u8,
    header: []const u8,
    payload: []const u8,
) !void {
    const hex = hexFromDigest(sha1);
    const subdir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ objects_dir, hex[0..2] });
    defer allocator.free(subdir);
    const final_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ subdir, hex[2..40] });
    defer allocator.free(final_path);

    if (runner.pathExistsNoFollow(io, final_path)) return;

    var out: Io.Writer.Allocating = try .initCapacity(allocator, @max(payload.len + 64, 512));
    defer out.deinit();
    {
        const compressor = try allocator.create(flate.Compress);
        defer allocator.destroy(compressor);
        const comp_buf = try allocator.alloc(u8, flate.max_window_len);
        defer allocator.free(comp_buf);

        compressor.* = try flate.Compress.init(&out.writer, comp_buf, .zlib, .default);
        try compressor.writer.writeAll(header);
        try compressor.writer.writeAll(payload);
        try compressor.finish();
        try out.writer.flush();
    }

    const perms: File.Permissions = if (comptime builtin.os.tag == .windows)
        .default_file
    else
        .fromMode(0o444);

    const delays: []const u64 = &.{ 10, 20, 40, 80, 120, 200 };
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        if (runner.pathExistsNoFollow(io, final_path)) return;

        Dir.cwd().createDirPath(io, subdir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            error.BadPathName => {
                if (runner.pathExistsNoFollow(io, final_path)) return;
                if (attempt >= delays.len) return err;
                io.sleep(Io.Duration.fromMilliseconds(@intCast(delays[attempt])), .awake) catch {};
                continue;
            },
            else => return err,
        };

        const seq = tmp_obj_counter.fetchAdd(1, .monotonic);
        const now_ns: u128 = @bitCast(@as(i128, Io.Clock.real.now(io).toNanoseconds()));
        var rnd: [4]u8 = undefined;
        io.random(&rnd);
        const rnd_hex = std.fmt.bytesToHex(rnd, .lower);
        const tmp_path = try std.fmt.allocPrint(allocator, "{s}/tmp_obj_metafs_{x}_{x}_{s}", .{ subdir, now_ns, seq, &rnd_hex });
        defer allocator.free(tmp_path);

        const f = Dir.cwd().createFile(io, tmp_path, .{
            .exclusive = true,
            .truncate = true,
            .permissions = perms,
        }) catch |err| switch (err) {
            error.FileNotFound, error.BadPathName => {
                Dir.cwd().deleteFile(io, tmp_path) catch {};
                if (runner.pathExistsNoFollow(io, final_path)) return;
                if (attempt >= delays.len) return err;
                io.sleep(Io.Duration.fromMilliseconds(@intCast(delays[attempt])), .awake) catch {};
                continue;
            },
            else => return err,
        };
        {
            errdefer {
                f.close(io);
                Dir.cwd().deleteFile(io, tmp_path) catch {};
            }
            try f.writeStreamingAll(io, out.written());
            f.close(io);
        }

        Dir.rename(Dir.cwd(), tmp_path, Dir.cwd(), final_path, io) catch |err| {
            Dir.cwd().deleteFile(io, tmp_path) catch {};
            switch (err) {
                error.FileNotFound, error.BadPathName => {
                    if (runner.pathExistsNoFollow(io, final_path)) return;
                    if (attempt >= delays.len) return err;
                    io.sleep(Io.Duration.fromMilliseconds(@intCast(delays[attempt])), .awake) catch {};
                    continue;
                },
                error.AccessDenied => {
                    if (runner.pathExistsNoFollow(io, final_path)) return;
                    return err;
                },
                else => return err,
            }
        };
        return;
    }
}

fn nsToU32Pair(ns: i96) ?struct { sec: u32, nsec: u32 } {
    if (ns < 0) return null;
    const sec_i = @divFloor(ns, 1_000_000_000);
    if (sec_i < 0 or sec_i > std.math.maxInt(u32)) return null;
    const nsec_i = @mod(ns, 1_000_000_000);
    return .{
        .sec = @intCast(sec_i),
        .nsec = @intCast(nsec_i),
    };
}

pub fn isTier1Eligible(
    env: runner.GitEnv,
    parsed: *const ParsedIndex,
    dirty: []const DirtyEntry,
) bool {
    if (parsed.version != 2) return false;
    if (!env.check_stat_minimal) return false;
    if (parsed.root_tree_sha == null) return false;
    if (parsed.has_gitattributes) return false;
    if (dirty.len == 0 or dirty.len > max_fast_dirty) return false;

    for (dirty) |d| {
        switch (d.kind) {
            .modified_regular, .mode_only => {},
            else => return false,
        }
        const path = parsed.entries[d.entry_idx].path;
        if (!isSafeHashObjectPath(path)) return false;
        if (isMetaConfigBasename(leafName(path))) return false;
    }
    return true;
}

/// Captures FD-anchored pre-hash `stat` snapshots for all dirty entries BEFORE `hash-object` runs.
/// Returns `null` if any entry is non-regular, >= 4 GiB, or fails stat/timestamp conversion.
pub fn capturePreHashStats(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    parsed: *const ParsedIndex,
    dirty: []const DirtyEntry,
) ?[]PreHashStat {
    return capturePreHashStatsFallible(allocator, io, env, parsed, dirty) catch null;
}

fn capturePreHashStatsFallible(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    parsed: *const ParsedIndex,
    dirty: []const DirtyEntry,
) ![]PreHashStat {
    var root_dir = try Dir.cwd().openDir(io, env.work_tree, .{ .follow_symlinks = false });
    defer root_dir.close(io);

    const out = try allocator.alloc(PreHashStat, dirty.len);
    errdefer allocator.free(out);

    for (dirty, 0..) |d, i| {
        const entry = parsed.entries[d.entry_idx];
        const st = try statRelPathNoFollow(io, root_dir, entry.path);
        if (st.kind != .file) return error.NotEligible;
        if (st.size >= 0x1_0000_0000) return error.NotEligible;
        const ctime = nsToU32Pair(st.ctime.toNanoseconds()) orelse return error.NotEligible;
        const mtime = nsToU32Pair(st.mtime.toNanoseconds()) orelse return error.NotEligible;
        const perm_bits: u32 = if (builtin.os.tag == .windows) 0 else @intCast(st.permissions.toMode() & 0o7777);
        const mode: u32 = if ((perm_bits & 0o100) != 0) 0o100755 else 0o100644;
        out[i] = .{
            .ctime_sec = ctime.sec,
            .ctime_nsec = ctime.nsec,
            .mtime_sec = mtime.sec,
            .mtime_nsec = mtime.nsec,
            .mode = mode,
            .size = @intCast(st.size),
        };
    }
    return out;
}

/// Patches modified regular / mode-only entries directly in `parsed.bytes`, writes updated loose
/// Git tree objects bottom-up (preserving exact `base_name_compare` sort order), patches `TREE`
/// cache-tree SHAs in-place, recomputes the index trailer SHA-1, and stages the patched index at
/// `<env.index_file>.lock`. Callers MUST call `PatchResult.commit` ONLY after ref CAS succeeds
/// (or `PatchResult.discard` on any failure) so a failed checkpoint never publishes a stale index.
///
/// Re-stats every dirty entry after `hash-object` and aborts if size, mtime (sec+nsec), or mode
/// changed relative to `pre_stats`. Always writes `pre_stats` into the index (never `stat_after`).
pub fn applyInPlaceRegularPatch(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    parsed: *ParsedIndex,
    dirty: []const DirtyEntry,
    pre_stats: []const PreHashStat,
    new_blob_shas: []const [20]u8,
) ?PatchResult {
    return applyInPlaceRegularPatchFallible(allocator, io, env, parsed, dirty, pre_stats, new_blob_shas) catch null;
}

fn applyInPlaceRegularPatchFallible(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    parsed: *ParsedIndex,
    dirty: []const DirtyEntry,
    pre_stats: []const PreHashStat,
    new_blob_shas: []const [20]u8,
) !PatchResult {
    if (!isTier1Eligible(env, parsed, dirty)) return error.NotEligible;
    if (pre_stats.len != dirty.len or new_blob_shas.len != dirty.len) return error.NotEligible;
    try core.rv.require(parsed.bytes.len >= 32, "index_fast_min_size");

    // Map dir rel_path -> index in `parsed.tracked_dirs`.
    var dir_idx_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer dir_idx_map.deinit(allocator);
    try dir_idx_map.ensureTotalCapacity(allocator, @intCast(parsed.tracked_dirs.len));
    for (parsed.tracked_dirs, 0..) |d, i| {
        dir_idx_map.putAssumeCapacity(d.rel_path, i);
    }

    // Collect unique dirty dirs + all ancestors up to root (dir 0) and validate `tree_cache` BEFORE mutating.
    var dirty_dir_set: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer dirty_dir_set.deinit(allocator);
    var dirty_dirs: std.ArrayList(usize) = .empty;
    defer dirty_dirs.deinit(allocator);

    for (dirty) |d| {
        var cur = dirName(parsed.entries[d.entry_idx].path);
        while (true) {
            const di = dir_idx_map.get(cur) orelse return error.NotEligible;
            if (!dirty_dir_set.contains(di)) {
                try dirty_dir_set.put(allocator, di, {});
                try dirty_dirs.append(allocator, di);

                const tc = parsed.tree_cache.get(cur) orelse return error.NotEligible;
                if (tc.entry_count < 0 or tc.sha1 == null or tc.sha1_byte_offset == null) return error.NotEligible;

                // Ensure every direct child dir has a valid cached SHA-1 before we build trees.
                for (parsed.tracked_dirs[di].child_dirs) |child_leaf| {
                    const child_rel = try joinRel(allocator, cur, child_leaf);
                    defer allocator.free(child_rel);
                    const ctc = parsed.tree_cache.get(child_rel) orelse return error.NotEligible;
                    if (ctc.entry_count < 0 or ctc.sha1 == null) return error.NotEligible;
                }
            }
            if (cur.len == 0) break;
            cur = dirName(cur);
        }
    }

    // Stat all dirty files BEFORE mutating `parsed.bytes` so failure leaves index clean.
    const PendingPatch = struct {
        entry_idx: u32,
        ctime_sec: u32,
        ctime_nsec: u32,
        mtime_sec: u32,
        mtime_nsec: u32,
        new_mode: u32,
        new_size: u32,
        new_sha: [20]u8,
        changed: bool,
    };
    const pending = try allocator.alloc(PendingPatch, dirty.len);
    defer allocator.free(pending);

    var root_dir = try Dir.cwd().openDir(io, env.work_tree, .{ .follow_symlinks = false });
    defer root_dir.close(io);

    var actual_changed: u64 = 0;
    for (dirty, 0..) |d, i| {
        const entry = parsed.entries[d.entry_idx];
        const pre = pre_stats[i];
        const st_after = try statRelPathNoFollow(io, root_dir, entry.path);
        if (st_after.kind != .file) return error.NotEligible;
        if (st_after.size >= 0x1_0000_0000) return error.NotEligible;
        const mtime_after = nsToU32Pair(st_after.mtime.toNanoseconds()) orelse return error.NotEligible;
        const perm_bits_after: u32 = if (builtin.os.tag == .windows) 0 else @intCast(st_after.permissions.toMode() & 0o7777);
        const mode_after: u32 = if ((perm_bits_after & 0o100) != 0) 0o100755 else 0o100644;

        // Abort Tier 1 if the file changed while `hash-object` was reading it.
        if (@as(u32, @intCast(st_after.size)) != pre.size or
            mtime_after.sec != pre.mtime_sec or
            mtime_after.nsec != pre.mtime_nsec or
            mode_after != pre.mode)
        {
            return error.NotEligible;
        }

        const new_sha = new_blob_shas[i];
        const changed = (pre.mode != entry.mode) or !std.mem.eql(u8, &new_sha, &entry.sha1);
        if (changed) actual_changed += 1;

        pending[i] = .{
            .entry_idx = d.entry_idx,
            .ctime_sec = pre.ctime_sec,
            .ctime_nsec = pre.ctime_nsec,
            .mtime_sec = pre.mtime_sec,
            .mtime_nsec = pre.mtime_nsec,
            .new_mode = pre.mode,
            .new_size = pre.size,
            .new_sha = new_sha,
            .changed = changed,
        };
    }

    // Touched-but-identical files: no tree or index rewrite needed.
    if (actual_changed == 0) {
        return .{
            .tree_sha = hexFromDigest(parsed.root_tree_sha.?),
            .actual_changed = 0,
        };
    }

    // Apply in-memory entry patches.
    for (pending) |p| {
        const e = &parsed.entries[p.entry_idx];
        const off = e.byte_offset;
        writeU32Be(parsed.bytes, off + 0, p.ctime_sec);
        writeU32Be(parsed.bytes, off + 4, p.ctime_nsec);
        writeU32Be(parsed.bytes, off + 8, p.mtime_sec);
        writeU32Be(parsed.bytes, off + 12, p.mtime_nsec);
        writeU32Be(parsed.bytes, off + 24, p.new_mode);
        writeU32Be(parsed.bytes, off + 36, p.new_size);
        @memcpy(parsed.bytes[off + 40 ..][0..20], &p.new_sha);

        e.mtime_sec = p.mtime_sec;
        e.mtime_nsec = p.mtime_nsec;
        e.mode = p.new_mode;
        e.size = p.new_size;
        e.sha1 = p.new_sha;
    }

    const objects_dir = try resolveObjectsDir(allocator, io, env.git_dir);
    defer allocator.free(objects_dir);

    // Sort dirty dirs deepest-first so children's new SHAs are patched before parents read them.
    const DepthCtx = struct {
        dirs: []const DirInfo,
        fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            const da = pathDepth(ctx.dirs[a].rel_path);
            const db = pathDepth(ctx.dirs[b].rel_path);
            if (da != db) return da > db;
            return std.mem.order(u8, ctx.dirs[a].rel_path, ctx.dirs[b].rel_path) == .lt;
        }
    };
    std.mem.sortUnstable(usize, dirty_dirs.items, DepthCtx{ .dirs = parsed.tracked_dirs }, DepthCtx.lessThan);

    const TreeItem = struct {
        name: []const u8,
        is_dir: bool,
        mode_str: []const u8,
        sha1: [20]u8,
    };
    var items: std.ArrayList(TreeItem) = .empty;
    defer items.deinit(allocator);
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);

    var new_root_sha: [20]u8 = parsed.root_tree_sha.?;
    for (dirty_dirs.items) |di| {
        const d = parsed.tracked_dirs[di];
        items.clearRetainingCapacity();
        try items.ensureTotalCapacity(allocator, d.direct_files.len + d.child_dirs.len);

        for (d.direct_files) |ei| {
            const e = parsed.entries[ei];
            const mode_str: []const u8 = switch (e.mode) {
                0o100644 => "100644 ",
                0o100755 => "100755 ",
                0o120000 => "120000 ",
                else => return error.NotEligible,
            };
            items.appendAssumeCapacity(.{
                .name = leafName(e.path),
                .is_dir = false,
                .mode_str = mode_str,
                .sha1 = e.sha1,
            });
        }
        for (d.child_dirs) |child_leaf| {
            const child_rel = try joinRel(allocator, d.rel_path, child_leaf);
            defer allocator.free(child_rel);
            const ctc = parsed.tree_cache.get(child_rel) orelse return error.NotEligible;
            const csha = ctc.sha1 orelse return error.NotEligible;
            items.appendAssumeCapacity(.{
                .name = child_leaf,
                .is_dir = true,
                .mode_str = "40000 ",
                .sha1 = csha,
            });
        }

        const SortCtx = struct {
            fn lessThan(_: void, a: TreeItem, b: TreeItem) bool {
                return baseNameCompare(a.name, a.is_dir, b.name, b.is_dir) == .lt;
            }
        };
        std.mem.sortUnstable(TreeItem, items.items, {}, SortCtx.lessThan);
        for (1..items.items.len) |k| {
            try core.rv.require(
                baseNameCompare(items.items[k - 1].name, items.items[k - 1].is_dir, items.items[k].name, items.items[k].is_dir) == .lt,
                "index_fast_tree_sort_order",
            );
        }

        payload.clearRetainingCapacity();
        for (items.items) |it| {
            try payload.appendSlice(allocator, it.mode_str);
            try payload.appendSlice(allocator, it.name);
            try payload.append(allocator, 0);
            try payload.appendSlice(allocator, &it.sha1);
        }

        var hdr_buf: [64]u8 = undefined;
        const hdr = try std.fmt.bufPrint(&hdr_buf, "tree {d}\x00", .{payload.items.len});
        var hasher = Sha1.init(.{});
        hasher.update(hdr);
        hasher.update(payload.items);
        var tree_sha1: [20]u8 = undefined;
        hasher.final(&tree_sha1);

        try writeLooseObject(allocator, io, objects_dir, tree_sha1, hdr, payload.items);

        const tc_ptr = parsed.tree_cache.getPtr(d.rel_path) orelse return error.NotEligible;
        const sha_off = tc_ptr.sha1_byte_offset orelse return error.NotEligible;
        if (sha_off + 20 > parsed.bytes.len - 20) return error.NotEligible;
        @memcpy(parsed.bytes[sha_off..][0..20], &tree_sha1);
        tc_ptr.sha1 = tree_sha1;
        if (d.rel_path.len == 0) new_root_sha = tree_sha1;
    }

    // Recompute trailer SHA-1 over the full patched index body.
    const body_end = parsed.bytes.len - 20;
    var trailer: [20]u8 = undefined;
    Sha1.hash(parsed.bytes[0..body_end], &trailer, .{});
    @memcpy(parsed.bytes[body_end..parsed.bytes.len], &trailer);
    std.debug.assert(verifyTrailer(parsed));

    // Stage patched index at `<index_file>.lock`; caller commits via rename AFTER ref CAS succeeds.
    const lock_path = try std.fmt.allocPrint(allocator, "{s}.lock", .{env.index_file});
    errdefer allocator.free(lock_path);

    {
        const lock_file = try Dir.cwd().createFile(io, lock_path, .{
            .exclusive = true,
            .truncate = true,
        });
        errdefer {
            lock_file.close(io);
            Dir.cwd().deleteFile(io, lock_path) catch {};
        }
        try lock_file.writeStreamingAll(io, parsed.bytes);
        lock_file.close(io);
    }

    return .{
        .tree_sha = hexFromDigest(new_root_sha),
        .actual_changed = actual_changed,
        .staged_lock_path = lock_path,
    };
}
