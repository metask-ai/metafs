//! Canonical read-only Git `DIRC` v2/v3/v4 + `TREE` binary index reader, parallel worktree
//! scanner (with non-excluded untracked directory expansion), loose commit header reader,
//! and `WorkspaceDelta` builder.
//!
//! Zero binary index writer, zero custom loose object writer, and zero libc linkage on
//! non-macOS targets so `x86_64-linux-musl` and `aarch64-linux-musl` cross-compile cleanly.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const runner = @import("runner.zig");
const worktree_fd = @import("worktree_fd.zig");
const pm = core.policy_match;

const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Sha1 = std.crypto.hash.Sha1;
const flate = std.compress.flate;

pub const max_index_bytes: usize = 128 * 1024 * 1024;
pub const max_racy_hash_bytes: u64 = 16 * 1024 * 1024;
pub const max_fast_dirty: usize = 256;
pub const max_fast_untracked: usize = 256;
pub const max_tree_ext_depth: usize = 256;
const max_untracked_walk_depth: usize = 64;

const native_endian = builtin.cpu.arch.endian();
const fs_may_normalize_unicode = (builtin.os.tag == .macos or builtin.os.tag == .windows);

pub const IndexScan = struct {
    exists: bool = false,
    parsed_ok: bool = false,
    version: u32 = 0,
    entry_count: u32 = 0,
    has_split_index: bool = false,
    has_sparse_index: bool = false,
    has_fsmn: bool = false,
    has_unknown_mandatory_ext: bool = false,
    has_assume_unchanged: bool = false,
    has_skip_worktree: bool = false,
    has_unmerged: bool = false,
    has_gitlink: bool = false,
    has_gitattributes: bool = false,
};

pub const Stage0Entry = struct {
    mode: u32,
    sha_hex: [40]u8,
    path: []const u8,
};

pub const IndexEntry = struct {
    mtime_sec: u32,
    mtime_nsec: u32,
    mode: u32,
    size: u32,
    sha1: [20]u8,
    path: []const u8,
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
    root_tree_sha: ?[20]u8,
    tracked_dirs: []DirInfo,
    has_gitattributes: bool,
    direct_files_buf: []u32,
    child_dirs_buf: [][]const u8,

    pub fn deinit(self: *ParsedIndex, allocator: std.mem.Allocator) void {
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

pub const WorkspaceDelta = struct {
    parsed: ParsedIndex,
    root_tree_sha: [40]u8,
    dirty_tracked: []DirtyEntry,
    added_untracked: [][]u8,

    pub fn isClean(self: *const WorkspaceDelta) bool {
        return self.dirty_tracked.len == 0 and self.added_untracked.len == 0;
    }

    pub fn deinit(self: *WorkspaceDelta, allocator: std.mem.Allocator) void {
        for (self.added_untracked) |p| allocator.free(p);
        if (self.added_untracked.len > 0) allocator.free(self.added_untracked);
        if (self.dirty_tracked.len > 0) allocator.free(self.dirty_tracked);
        self.parsed.deinit(allocator);
        self.* = undefined;
    }
};

pub const DeltaAttempt = union(enum) {
    fallback,
    root_tree_mismatch,
    ok: WorkspaceDelta,
};

fn readU16Be(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .big);
}

fn readU32Be(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .big);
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

pub fn computeGitBlobSha1(data: []const u8) [20]u8 {
    var hasher = Sha1.init(.{});
    var hdr_buf: [64]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "blob {d}\x00", .{data.len}) catch unreachable;
    hasher.update(hdr);
    hasher.update(data);
    var out: [20]u8 = undefined;
    hasher.final(&out);
    return out;
}

fn decodeV4StripVarint(bytes: []const u8, cursor: *usize, body_end: usize) ?usize {
    if (cursor.* >= body_end) return null;
    var b = bytes[cursor.*];
    cursor.* += 1;
    var val: usize = b & 0x7f;
    var steps: usize = 0;
    while ((b & 0x80) != 0) : (steps += 1) {
        if (cursor.* >= body_end or steps >= 8) return null;
        b = bytes[cursor.*];
        cursor.* += 1;
        val = std.math.add(usize, val, 1) catch return null;
        if (val > (std.math.maxInt(usize) >> 7)) return null;
        val = (val << 7) + (b & 0x7f);
    }
    return val;
}

const RawEntryHeader = struct {
    mtime_sec: u32,
    mtime_nsec: u32,
    mode: u32,
    size: u32,
    sha1: [20]u8,
    flags: u16,
    ext_flags: u16,
    name_cursor: usize,
};

fn decodeEntryHeader(bytes: []const u8, version: u32, offset: usize, body_end: usize, scan: *IndexScan) ?RawEntryHeader {
    if (offset + 62 > body_end) return null;
    const mtime_sec = readU32Be(bytes, offset + 8);
    const mtime_nsec = readU32Be(bytes, offset + 12);
    const mode = readU32Be(bytes, offset + 24);
    const size = readU32Be(bytes, offset + 36);
    const sha1: [20]u8 = bytes[offset + 40 ..][0..20].*;
    const flags = readU16Be(bytes, offset + 60);

    const kind_bits = mode & 0o170000;
    if (kind_bits == 0o040000) scan.has_sparse_index = true;
    if (kind_bits == 0o160000) scan.has_gitlink = true;
    if ((flags & 0x8000) != 0) scan.has_assume_unchanged = true;
    if (((flags >> 12) & 0x3) != 0) scan.has_unmerged = true;

    var cursor = offset + 62;
    var ext_flags: u16 = 0;
    if ((flags & 0x4000) != 0) {
        if (version < 3 or cursor + 2 > body_end) return null;
        ext_flags = readU16Be(bytes, cursor);
        if ((ext_flags & 0x4000) != 0) scan.has_skip_worktree = true;
        if ((ext_flags & ~@as(u16, 0x4000)) != 0) scan.has_unknown_mandatory_ext = true;
        cursor += 2;
    }

    return .{
        .mtime_sec = mtime_sec,
        .mtime_nsec = mtime_nsec,
        .mode = mode,
        .size = size,
        .sha1 = sha1,
        .flags = flags,
        .ext_flags = ext_flags,
        .name_cursor = cursor,
    };
}

fn decodeV2V3Path(bytes: []const u8, entry_start: usize, cursor: usize, flags: u16, body_end: usize, next_offset: *usize) ?[]const u8 {
    const name_len = flags & 0x0FFF;
    const name_end = if (name_len < 0x0FFF) blk: {
        const candidate = cursor + name_len;
        if (candidate >= body_end or bytes[candidate] != 0) return null;
        break :blk candidate;
    } else blk: {
        const nul_rel = std.mem.indexOfScalar(u8, bytes[cursor..body_end], 0) orelse return null;
        break :blk cursor + nul_rel;
    };
    const unpadded = name_end - entry_start;
    const padded = entry_start + ((unpadded + 8) & ~@as(usize, 7));
    if (padded > body_end) return null;
    next_offset.* = padded;
    return bytes[cursor..name_end];
}

fn scanExtensions(bytes: []const u8, start_offset: usize, body_end: usize, scan: *IndexScan, out_tree_slice: ?*?[]const u8) bool {
    var offset = start_offset;
    while (offset < body_end) {
        if (offset + 8 > body_end) return false;
        const sig = bytes[offset .. offset + 4];
        const ext_size: usize = readU32Be(bytes, offset + 4);
        offset += 8;
        if (ext_size > body_end - offset) return false;

        if (std.mem.eql(u8, sig, "link")) {
            scan.has_split_index = true;
        } else if (std.mem.eql(u8, sig, "sdir")) {
            scan.has_sparse_index = true;
        } else if (std.mem.eql(u8, sig, "FSMN")) {
            scan.has_fsmn = true;
        } else if (std.mem.eql(u8, sig, "TREE")) {
            if (out_tree_slice) |slot| slot.* = bytes[offset .. offset + ext_size];
        } else if (sig[0] >= 'a' and sig[0] <= 'z') {
            scan.has_unknown_mandatory_ext = true;
        }
        offset += ext_size;
    }
    return offset == body_end;
}

/// Canonical zero-allocation `DIRC` v2/v3/v4 binary index inspector.
pub fn inspectIndexBytes(bytes: []const u8) IndexScan {
    var scan: IndexScan = .{ .exists = true };
    if (bytes.len < 32 or !std.mem.eql(u8, bytes[0..4], "DIRC")) return scan;

    const version = readU32Be(bytes, 4);
    if (version < 2 or version > 4) return scan;
    scan.version = version;

    const entry_count = readU32Be(bytes, 8);
    scan.entry_count = entry_count;
    const body_end = bytes.len - 20;
    var offset: usize = 12;
    var prev_v4_len: usize = 0;

    var i: u32 = 0;
    while (i < entry_count) : (i += 1) {
        const hdr = decodeEntryHeader(bytes, version, offset, body_end, &scan) orelse return scan;
        if (version == 4) {
            var cursor = hdr.name_cursor;
            const strip_len = decodeV4StripVarint(bytes, &cursor, body_end) orelse return scan;
            if (strip_len > prev_v4_len) return scan;
            const nul_rel = std.mem.indexOfScalar(u8, bytes[cursor..body_end], 0) orelse return scan;
            const suffix = bytes[cursor .. cursor + nul_rel];
            if (!scan.has_gitattributes and
                (std.ascii.endsWithIgnoreCase(suffix, ".gitattributes") or
                    (prev_v4_len > strip_len and suffix.len > 0 and suffix.len < ".gitattributes".len and std.ascii.endsWithIgnoreCase(".gitattributes", suffix))))
            {
                scan.has_gitattributes = true;
            }
            prev_v4_len = (prev_v4_len - strip_len) + nul_rel;
            offset = cursor + nul_rel + 1;
        } else {
            const path = decodeV2V3Path(bytes, offset, hdr.name_cursor, hdr.flags, body_end, &offset) orelse return scan;
            if (!scan.has_gitattributes and std.ascii.eqlIgnoreCase(leafName(path), ".gitattributes")) {
                scan.has_gitattributes = true;
            }
        }
    }

    scan.parsed_ok = scanExtensions(bytes, offset, body_end, &scan, null);
    return scan;
}

pub fn inspectIndexFile(allocator: std.mem.Allocator, io: Io, index_path: []const u8) IndexScan {
    const bytes = Dir.cwd().readFileAlloc(io, index_path, allocator, .limited(max_index_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .{ .exists = false },
        else => return .{ .exists = true, .parsed_ok = false },
    };
    defer allocator.free(bytes);
    return inspectIndexBytes(bytes);
}

/// Decodes stage-0 entries from `DIRC` v2, v3, or v4 index bytes using the single canonical parser.
/// Returns `null` when unmerged, split-index, sparse-index, or malformed so callers fall back safely.
pub fn readStage0EntriesFromBytes(arena: std.mem.Allocator, bytes: []const u8) !?[]Stage0Entry {
    if (bytes.len < 32 or !std.mem.eql(u8, bytes[0..4], "DIRC")) return null;
    const version = readU32Be(bytes, 4);
    if (version < 2 or version > 4) return null;

    const entry_count_u32 = readU32Be(bytes, 8);
    const entry_count: usize = entry_count_u32;
    const body_end = bytes.len - 20;
    if (entry_count > (body_end - 12) / 62) return null;

    var scan: IndexScan = .{ .exists = true, .version = version, .entry_count = entry_count_u32 };
    const out: []Stage0Entry = if (entry_count > 0) try arena.alloc(Stage0Entry, entry_count) else &.{};

    var offset: usize = 12;
    var prev_v4_path: []const u8 = "";

    for (0..entry_count) |i| {
        const hdr = decodeEntryHeader(bytes, version, offset, body_end, &scan) orelse return null;
        if (scan.has_unmerged or scan.has_sparse_index) return null;

        const path: []const u8 = if (version == 4) blk: {
            var cursor = hdr.name_cursor;
            const strip_len = decodeV4StripVarint(bytes, &cursor, body_end) orelse return null;
            if (strip_len > prev_v4_path.len) return null;
            const nul_rel = std.mem.indexOfScalar(u8, bytes[cursor..body_end], 0) orelse return null;
            const suffix = bytes[cursor .. cursor + nul_rel];
            const keep_len = prev_v4_path.len - strip_len;
            if (keep_len + suffix.len == 0) return null;
            const reconstructed = try arena.alloc(u8, keep_len + suffix.len);
            @memcpy(reconstructed[0..keep_len], prev_v4_path[0..keep_len]);
            @memcpy(reconstructed[keep_len..], suffix);
            prev_v4_path = reconstructed;
            offset = cursor + nul_rel + 1;
            break :blk reconstructed;
        } else blk: {
            const p = decodeV2V3Path(bytes, offset, hdr.name_cursor, hdr.flags, body_end, &offset) orelse return null;
            if (p.len == 0) return null;
            break :blk p;
        };

        out[i] = .{
            .mode = hdr.mode,
            .sha_hex = std.fmt.bytesToHex(hdr.sha1, .lower),
            .path = path,
        };
    }

    if (!scanExtensions(bytes, offset, body_end, &scan, null)) return null;
    if (scan.has_split_index or scan.has_sparse_index) return null;
    return out;
}

/// Validates a `TREE` extension block with bounded recursion (`<= 256`) and zero heap allocations,
/// returning the root tree 20-byte SHA-1 iff valid and `root.entry_count == expected_entry_count`.
pub fn parseRootTreeExtension(ext_bytes: []const u8, expected_entry_count: usize) ?[20]u8 {
    if (ext_bytes.len == 0 or expected_entry_count > std.math.maxInt(i32)) return null;
    var pos: usize = 0;
    var root_count: i32 = -1;
    var root_sha: ?[20]u8 = null;
    if (!validateTreeExtNode(ext_bytes, &pos, true, 0, &root_count, &root_sha)) return null;
    if (pos != ext_bytes.len) return null;
    if (root_count == @as(i32, @intCast(expected_entry_count))) return root_sha;
    return null;
}

fn validateTreeExtNode(
    ext_bytes: []const u8,
    pos: *usize,
    is_root: bool,
    depth: usize,
    out_entry_count: ?*i32,
    out_sha1: ?*?[20]u8,
) bool {
    if (depth > max_tree_ext_depth) return false;
    const nul = std.mem.indexOfScalarPos(u8, ext_bytes, pos.*, 0) orelse return false;
    const comp = ext_bytes[pos.*..nul];
    if (is_root) {
        if (comp.len != 0) return false;
    } else {
        if (comp.len == 0) return false;
    }
    pos.* = nul + 1;

    const nl = std.mem.indexOfScalarPos(u8, ext_bytes, pos.*, '\n') orelse return false;
    const counts = ext_bytes[pos.*..nl];
    pos.* = nl + 1;

    const sp = std.mem.indexOfScalar(u8, counts, ' ') orelse return false;
    if (std.mem.indexOfScalarPos(u8, counts, sp + 1, ' ') != null) return false;
    const entry_count = std.fmt.parseInt(i32, counts[0..sp], 10) catch return false;
    const subtree_count = std.fmt.parseInt(u32, counts[sp + 1 ..], 10) catch return false;

    var sha1: ?[20]u8 = null;
    if (entry_count >= 0) {
        if (ext_bytes.len - pos.* < 20) return false;
        sha1 = ext_bytes[pos.*..][0..20].*;
        pos.* += 20;
    }
    if (out_entry_count) |ec| ec.* = entry_count;
    if (out_sha1) |sh| sh.* = sha1;

    var prev_child: ?[]const u8 = null;
    var i: u32 = 0;
    while (i < subtree_count) : (i += 1) {
        const child_nul = std.mem.indexOfScalarPos(u8, ext_bytes, pos.*, 0) orelse return false;
        const child_name = ext_bytes[pos.*..child_nul];
        if (prev_child) |pc| {
            if (std.mem.eql(u8, pc, child_name)) return false;
        }
        prev_child = child_name;
        if (!validateTreeExtNode(ext_bytes, pos, false, depth + 1, null, null)) return false;
    }
    return true;
}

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

pub fn hasNonEmptyAttributesFile(allocator: std.mem.Allocator, io: Io, git_dir: []const u8) bool {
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

pub fn parseIndex(allocator: std.mem.Allocator, io: Io, env: runner.GitEnv) ?ParsedIndex {
    return parseIndexFallible(allocator, io, env, true) catch null;
}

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
    if (st.kind != .file or st.size < 32 or st.size > max_index_bytes) return error.UnsupportedIndex;
    const index_mtime_sec: i64 = @intCast(@divFloor(st.mtime.toNanoseconds(), 1_000_000_000));

    const bytes = try allocator.alloc(u8, @intCast(st.size));
    errdefer allocator.free(bytes);

    var read_buf: [8192]u8 = undefined;
    var fr = file.reader(io, &read_buf);
    try fr.interface.readSliceAll(bytes);

    return parseFastIndexFromOwnedBytes(allocator, io, env.git_dir, bytes, index_mtime_sec, check_trailer);
}

pub fn parseFastIndexFromOwnedBytes(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    bytes: []u8,
    index_mtime_sec: i64,
    check_trailer: bool,
) !ParsedIndex {
    if (bytes.len < 32 or !std.mem.eql(u8, bytes[0..4], "DIRC")) return error.UnsupportedIndex;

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

    var scan: IndexScan = .{ .exists = true, .version = version, .entry_count = entry_count_u32 };
    var offset: usize = 12;
    var has_gitattributes = false;
    var prev_path: ?[]const u8 = null;

    for (0..entry_count) |i| {
        const hdr = decodeEntryHeader(bytes, version, offset, body_end, &scan) orelse return error.UnsupportedIndex;
        if (hdr.mode != 0o100644 and hdr.mode != 0o100755 and hdr.mode != 0o120000) return error.UnsupportedIndex;
        if (scan.has_assume_unchanged or scan.has_unmerged or scan.has_skip_worktree or scan.has_unknown_mandatory_ext or hdr.ext_flags != 0) {
            return error.UnsupportedIndex;
        }

        const path = decodeV2V3Path(bytes, offset, hdr.name_cursor, hdr.flags, body_end, &offset) orelse return error.UnsupportedIndex;
        if (path.len == 0) return error.UnsupportedIndex;
        if (prev_path) |pp| {
            if (std.mem.order(u8, pp, path) != .lt) return error.UnsupportedIndex;
        }
        prev_path = path;

        if (!has_gitattributes and std.ascii.eqlIgnoreCase(leafName(path), ".gitattributes")) {
            has_gitattributes = true;
        }

        entries[i] = .{
            .mtime_sec = hdr.mtime_sec,
            .mtime_nsec = hdr.mtime_nsec,
            .mode = hdr.mode,
            .size = hdr.size,
            .sha1 = hdr.sha1,
            .path = path,
        };
    }

    var last_tree_ext: ?[]const u8 = null;
    if (!scanExtensions(bytes, offset, body_end, &scan, &last_tree_ext)) return error.UnsupportedIndex;
    if (scan.has_split_index or scan.has_sparse_index or scan.has_fsmn or scan.has_unknown_mandatory_ext) {
        return error.UnsupportedIndex;
    }

    if (!has_gitattributes and git_dir.len > 0) {
        has_gitattributes = hasNonEmptyAttributesFile(allocator, io, git_dir);
    }

    const root_tree_sha: ?[20]u8 = if (last_tree_ext) |te| parseRootTreeExtension(te, entry_count) else null;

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

    for (entries) |entry| {
        const d_idx = dir_map.get(dirName(entry.path)) orelse return error.UnsupportedIndex;
        direct_counts[d_idx] += 1;
    }
    for (1..dir_count) |di| {
        child_counts[parent_indices.items[di]] += 1;
    }

    const direct_files_buf: []u32 = if (entry_count > 0) try allocator.alloc(u32, entry_count) else &.{};
    errdefer if (direct_files_buf.len > 0) allocator.free(direct_files_buf);

    const total_child_dirs = dir_count - 1;
    const child_dirs_buf: [][]const u8 = if (total_child_dirs > 0) try allocator.alloc([]const u8, total_child_dirs) else &.{};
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
        .root_tree_sha = root_tree_sha,
        .tracked_dirs = tracked_dirs,
        .has_gitattributes = has_gitattributes,
        .direct_files_buf = direct_files_buf,
        .child_dirs_buf = child_dirs_buf,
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

fn joinRel(allocator: std.mem.Allocator, parent: []const u8, name: []const u8) ![]u8 {
    if (parent.len == 0) return allocator.dupe(u8, name);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ parent, name });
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
    entry_idx: u32,
    meta: EntryMeta,
    out: *WorkerOut,
) !?DirtyKind {
    const entry = shared.parsed.entries[entry_idx];
    if (entry.mode == 0o120000) {
        if (meta.kind != .sym_link) return .typechange;
        var link_buf: [Dir.max_path_bytes]u8 = undefined;
        const link_len = dir.readLink(io, meta.name, &link_buf) catch return .symlink_modified;
        const target_sha = computeGitBlobSha1(link_buf[0..link_len]);
        return if (!std.mem.eql(u8, &target_sha, &entry.sha1)) .symlink_modified else null;
    }

    if (meta.kind != .file) return .typechange;

    const expected_mode: u32 = if ((meta.perm_bits & 0o100) != 0) 0o100755 else 0o100644;
    const mode_changed = expected_mode != entry.mode;
    const size_changed = meta.size >= 0x1_0000_0000 or @as(u32, @truncate(meta.size)) != entry.size;
    const mtime_sec_changed = meta.mtime_sec != @as(i64, entry.mtime_sec);
    const mtime_nsec_changed = (!shared.env.check_stat_minimal) and (meta.mtime_nsec != @as(i64, entry.mtime_nsec));

    if (!size_changed) {
        const needs_rehash = mtime_sec_changed or
            mtime_nsec_changed or
            @as(i64, entry.mtime_sec) >= shared.parsed.index_mtime_sec or
            entry.mtime_sec == 0;
        if (needs_rehash) {
            if (shared.parsed.has_gitattributes or meta.size > max_racy_hash_bytes) {
                out.needs_fallback = true;
                return null;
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
            out.needs_fallback = true;
            return;
        }
        if (comptime fs_may_normalize_unicode) {
            if (pm.sliceHasNonAscii(meta.name)) {
                out.needs_fallback = true;
                return;
            }
        }
        if (dirHasCaseCollision(shared.parsed.entries, dir_info, meta.name, null, null)) {
            out.needs_fallback = true;
            return;
        }
        const rel = try joinRel(allocator, dir_info.rel_path, meta.name);
        if (pm.matchesAnyPattern(rel, shared.env.ephemeral_excludes)) {
            allocator.free(rel);
            return;
        }
        errdefer allocator.free(rel);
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
        if (try checkFileDirty(allocator, io, shared, dir, entry_idx, meta, out)) |dk| {
            if (isMetaConfigBasename(meta.name)) {
                out.needs_fallback = true;
                return;
            }
            try out.dirty.append(allocator, .{ .entry_idx = entry_idx, .kind = dk });
        }
        return;
    }

    if (binarySearchChildDirIdx(dir_info.child_dirs, meta.name) != null) {
        out.needs_fallback = true;
        return;
    }

    if (meta.kind != .file and meta.kind != .sym_link) return;

    if (isMetaConfigBasename(meta.name)) {
        out.needs_fallback = true;
        return;
    }
    if (comptime fs_may_normalize_unicode) {
        if (pm.sliceHasNonAscii(meta.name)) {
            out.needs_fallback = true;
            return;
        }
    }
    if (dirHasCaseCollision(shared.parsed.entries, dir_info, meta.name, null, null)) {
        out.needs_fallback = true;
        return;
    }

    const rel = try joinRel(allocator, dir_info.rel_path, meta.name);
    if (pm.matchesAnyPattern(rel, shared.env.ephemeral_excludes)) {
        allocator.free(rel);
        return;
    }
    errdefer allocator.free(rel);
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
            worktree_fd.openSubDirAtRootNoFollow(io, shared.root_dir, dir_info.rel_path) catch |err| switch (err) {
                error.FileNotFound => {
                    if (dir_info.child_dirs.len > 0) {
                        out.needs_fallback = true;
                        shared.abort_flag.store(true, .monotonic);
                        return;
                    }
                    if (comptime fs_may_normalize_unicode) {
                        if (pm.sliceHasNonAscii(dir_info.rel_path)) {
                            out.needs_fallback = true;
                            shared.abort_flag.store(true, .monotonic);
                            return;
                        }
                    }
                    for (dir_info.direct_files) |ei| {
                        const leaf = leafName(shared.parsed.entries[ei].path);
                        if (isMetaConfigBasename(leaf) or ((comptime fs_may_normalize_unicode) and pm.sliceHasNonAscii(leaf))) {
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
                if (((comptime fs_may_normalize_unicode) and pm.sliceHasNonAscii(child_name)) or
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
                    ((comptime fs_may_normalize_unicode) and pm.sliceHasNonAscii(leaf)) or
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

pub fn scanWorkTree(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    parsed: *const ParsedIndex,
) !ScanResult {
    if (pm.hasUnsupportedPatterns(env.ephemeral_excludes)) {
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

/// Descends into a non-ignored, non-excluded untracked directory (`O_NOFOLLOW`), collecting
/// candidate leaf files/symlinks up to `max_fast_untracked` total. Returns `false` if any
/// nested `.git`, `.gitignore`/`.gitattributes`/`.gitmodules`, non-ASCII component (macOS/Win),
/// or count overflow requires Git fallback.
fn walkUntrackedDirRecursive(
    allocator: std.mem.Allocator,
    io: Io,
    dir: Dir,
    dir_rel: []const u8,
    ephemeral_excludes: []const []const u8,
    existing_count: usize,
    out_files: *std.ArrayList([]u8),
    depth: usize,
) !bool {
    if (depth > max_untracked_walk_depth) return false;

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (isDotGitName(entry.name) or isMetaConfigBasename(entry.name)) return false;
        if (comptime fs_may_normalize_unicode) {
            if (pm.sliceHasNonAscii(entry.name)) return false;
        }

        const child_rel = try joinRel(allocator, dir_rel, entry.name);
        if (pm.matchesAnyPattern(child_rel, ephemeral_excludes)) {
            allocator.free(child_rel);
            continue;
        }

        const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| {
            allocator.free(child_rel);
            return switch (err) {
                error.FileNotFound => continue,
                else => false,
            };
        };

        switch (st.kind) {
            .directory => {
                defer allocator.free(child_rel);
                var sub = worktree_fd.openChildDirNoFollow(io, dir, entry.name) catch return false;
                defer sub.close(io);
                if (!try walkUntrackedDirRecursive(allocator, io, sub, child_rel, ephemeral_excludes, existing_count, out_files, depth + 1)) {
                    return false;
                }
            },
            .file, .sym_link => {
                if (existing_count + out_files.items.len >= max_fast_untracked) {
                    allocator.free(child_rel);
                    return false;
                }
                errdefer allocator.free(child_rel);
                try out_files.append(allocator, child_rel);
            },
            else => {
                // FIFOs, sockets, and device nodes are ignored by Git.
                allocator.free(child_rel);
            },
        }
    }
    return true;
}

fn freeOwnedStrings(allocator: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |s| allocator.free(s);
    list.deinit(allocator);
}

const VerifyTrailerCtx = struct {
    parsed: *const ParsedIndex,
    ok: bool = false,
};

fn verifyTrailerThread(ctx: *VerifyTrailerCtx) void {
    ctx.ok = verifyTrailer(ctx.parsed);
}

/// Builds the canonical `WorkspaceDelta` for `env`:
/// 1. Parses `env.index_file` (overlapping SHA-1 trailer check with worktree scan on large indexes).
/// 2. Scans all tracked directories in parallel (`getattrlistbulk` on macOS).
/// 3. Batch-checks top-level untracked files/dirs against `git check-ignore`, descends into any
///    non-ignored, non-excluded untracked directories (`<= 256` files), and batch-checks discovered
///    nested leaf files once so new source files/directories stay on the fast path!
pub fn collectWorkspaceDelta(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    expected_root_tree_sha: ?[40]u8,
) !DeltaAttempt {
    var parsed = parseIndexUnverified(allocator, io, env) orelse return .fallback;
    errdefer parsed.deinit(allocator);

    var trailer_ctx: VerifyTrailerCtx = .{ .parsed = &parsed };
    var trailer_thread: ?std.Thread = if (parsed.bytes.len >= 256 * 1024)
        std.Thread.spawn(.{}, verifyTrailerThread, .{&trailer_ctx}) catch null
    else
        null;
    if (trailer_thread == null) trailer_ctx.ok = verifyTrailer(&parsed);
    defer if (trailer_thread) |t| t.join();

    var scan = try scanWorkTree(allocator, io, env, &parsed);
    errdefer scan.deinit(allocator);

    if (trailer_thread) |t| {
        t.join();
        trailer_thread = null;
    }
    if (!trailer_ctx.ok or scan.needs_fallback) {
        scan.deinit(allocator);
        parsed.deinit(allocator);
        return .fallback;
    }

    const rts = parsed.root_tree_sha orelse {
        scan.deinit(allocator);
        parsed.deinit(allocator);
        return if (expected_root_tree_sha != null) .root_tree_mismatch else .fallback;
    };
    const root_hex = std.fmt.bytesToHex(rts, .lower);
    if (expected_root_tree_sha) |exp| {
        if (!std.mem.eql(u8, &root_hex, &exp)) {
            scan.deinit(allocator);
            parsed.deinit(allocator);
            return .root_tree_mismatch;
        }
    }

    var added: std.ArrayList([]u8) = .empty;
    errdefer freeOwnedStrings(allocator, &added);

    if (scan.untracked.len > 0) {
        const top_cands = try allocator.alloc(runner.IgnoreCandidate, scan.untracked.len);
        defer allocator.free(top_cands);
        for (scan.untracked, 0..) |u, i| {
            top_cands[i] = .{ .rel_path = u.rel_path, .is_dir = u.is_dir };
        }

        var top_ci = runner.checkIgnoreBatch(allocator, io, env, top_cands) catch {
            scan.deinit(allocator);
            parsed.deinit(allocator);
            return .fallback;
        };
        defer top_ci.deinit(allocator);

        if (!top_ci.all_ignored) {
            var dir_map: std.StringHashMapUnmanaged(bool) = .empty;
            defer dir_map.deinit(allocator);
            for (scan.untracked) |u| {
                try dir_map.put(allocator, u.rel_path, u.is_dir);
            }

            var dirs_to_expand: std.ArrayList([]const u8) = .empty;
            defer dirs_to_expand.deinit(allocator);

            for (top_ci.non_ignored) |ni| {
                const is_dir = dir_map.get(ni) orelse false;
                if (is_dir) {
                    try dirs_to_expand.append(allocator, ni);
                } else {
                    const dup = try allocator.dupe(u8, ni);
                    errdefer allocator.free(dup);
                    try added.append(allocator, dup);
                }
            }

            if (dirs_to_expand.items.len > 0) {
                var root_dir = Dir.cwd().openDir(io, env.work_tree, .{ .iterate = true, .follow_symlinks = false }) catch {
                    freeOwnedStrings(allocator, &added);
                    scan.deinit(allocator);
                    parsed.deinit(allocator);
                    return .fallback;
                };
                defer root_dir.close(io);

                var nested_files: std.ArrayList([]u8) = .empty;
                defer freeOwnedStrings(allocator, &nested_files);

                for (dirs_to_expand.items) |d_rel| {
                    var sub_dir = worktree_fd.openSubDirAtRootNoFollow(io, root_dir, d_rel) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => {
                            freeOwnedStrings(allocator, &added);
                            scan.deinit(allocator);
                            parsed.deinit(allocator);
                            return .fallback;
                        },
                    };
                    defer sub_dir.close(io);

                    const walk_ok = try walkUntrackedDirRecursive(
                        allocator,
                        io,
                        sub_dir,
                        d_rel,
                        env.ephemeral_excludes,
                        added.items.len,
                        &nested_files,
                        0,
                    );
                    if (!walk_ok) {
                        freeOwnedStrings(allocator, &added);
                        scan.deinit(allocator);
                        parsed.deinit(allocator);
                        return .fallback;
                    }
                }

                if (nested_files.items.len > 0) {
                    const nested_cands = try allocator.alloc(runner.IgnoreCandidate, nested_files.items.len);
                    defer allocator.free(nested_cands);
                    for (nested_files.items, 0..) |nf, idx| {
                        nested_cands[idx] = .{ .rel_path = nf, .is_dir = false };
                    }
                    var nested_ci = runner.checkIgnoreBatch(allocator, io, env, nested_cands) catch {
                        freeOwnedStrings(allocator, &added);
                        scan.deinit(allocator);
                        parsed.deinit(allocator);
                        return .fallback;
                    };
                    defer nested_ci.deinit(allocator);

                    for (nested_ci.non_ignored) |ni| {
                        const dup = try allocator.dupe(u8, ni);
                        errdefer allocator.free(dup);
                        try added.append(allocator, dup);
                    }
                }
            }
        }
    }

    if (added.items.len > 1) {
        const Less = struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        };
        std.mem.sortUnstable([]u8, added.items, {}, Less.lt);
    }

    const dirty_owned = scan.dirty;
    scan.dirty = &.{};
    scan.deinit(allocator);

    const added_owned = try added.toOwnedSlice(allocator);
    return .{
        .ok = .{
            .parsed = parsed,
            .root_tree_sha = root_hex,
            .dirty_tracked = dirty_owned,
            .added_untracked = added_owned,
        },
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
    const hdr_len = decomp.reader.readSliceShort(&hdr) catch return null;
    const data = hdr[0..hdr_len];
    if (!std.mem.startsWith(u8, data, "commit ")) return null;
    const nul = std.mem.indexOfScalar(u8, data, 0) orelse return null;
    const body = data[nul + 1 ..];
    if (!std.mem.startsWith(u8, body, "tree ")) return null;
    const rest = body[5..];
    if (rest.len < 41 or rest[40] != '\n') return null;
    return runner.parseShaHex(rest[0..40]);
}
