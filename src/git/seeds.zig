//! Ignored seed discovery and ephemeral pattern filtering (seed replenishment & policy isolation).

const std = @import("std");
const core = @import("core");
const runner = @import("runner.zig");
const Io = std.Io;
const Dir = Io.Dir;

pub const max_seed_hash_bytes: u64 = 1024 * 1024;

pub const default_ephemeral_patterns: []const []const u8 = &.{
    "build/",
    "target/",
    ".zig-cache/",
    "zig-out/",
};

pub const SeedEntry = struct {
    rel_path: []u8,
    entry_kind: core.SeedEntryKind,
    size_bytes: ?u64,
    mtime_ns: i128,
    mode: u32,
    sha256: ?[64]u8,

    pub fn deinit(self: *SeedEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.rel_path);
        self.* = undefined;
    }
};

pub fn freeSeedEntries(allocator: std.mem.Allocator, entries: []SeedEntry) void {
    for (entries) |*entry| {
        entry.deinit(allocator);
    }
    allocator.free(entries);
}

/// Matches a normalized repo-relative POSIX path against an ephemeral/seed rule pattern.
/// Supports exact path, directory prefix (`build/` matches `build` and `build/out`),
/// and leading `**/` (`**/target/` matches `target`, `pkg/target`, `pkg/target/debug`).
pub fn matchesPathPattern(raw_path: []const u8, raw_pattern: []const u8) bool {
    const path = runner.normalizeRelPath(raw_path);
    var pat = runner.normalizeRelPath(raw_pattern);
    if (pat.len == 0 or path.len == 0) return false;

    if (std.mem.startsWith(u8, pat, "**/")) {
        pat = pat[3..];
        if (pat.len == 0) return false;
        if (matchesExactOrPrefix(path, pat)) return true;
        var pos: usize = 0;
        while (std.mem.indexOfScalarPos(u8, path, pos, '/')) |slash_idx| {
            if (matchesExactOrPrefix(path[slash_idx + 1 ..], pat)) return true;
            pos = slash_idx + 1;
        }
        return false;
    }

    return matchesExactOrPrefix(path, pat);
}

fn matchesExactOrPrefix(path: []const u8, pat: []const u8) bool {
    if (std.mem.indexOfAny(u8, pat, "*?") != null) {
        if (std.mem.indexOfScalar(u8, pat, '/') == null) {
            const first_end = std.mem.indexOfScalar(u8, path, '/') orelse path.len;
            return runner.matchGlob(pat, path[0..first_end]);
        }
        return runner.matchGlob(pat, path);
    }
    if (std.mem.eql(u8, path, pat)) return true;
    if (path.len > pat.len and
        std.mem.startsWith(u8, path, pat) and
        path[pat.len] == '/')
    {
        return true;
    }
    return false;
}

pub fn matchesAnyPattern(rel_path: []const u8, patterns: []const []const u8) bool {
    for (patterns) |pat| {
        if (matchesPathPattern(rel_path, pat)) return true;
    }
    return false;
}

/// Root-anchored reserved metadata paths that must never be discovered, copied,
/// or deleted as ignored seed entries (case-insensitive for APFS/NTFS safety).
pub fn isBuiltinReservedSeedPath(norm: []const u8) bool {
    const first_seg = if (std.mem.indexOfScalar(u8, norm, '/')) |idx| norm[0..idx] else norm;
    return std.ascii.eqlIgnoreCase(first_seg, ".git") or
        std.ascii.eqlIgnoreCase(first_seg, ".metafs");
}

fn computeFileSha256HexAt(io: Io, parent_dir: Dir, leaf: []const u8) !?[64]u8 {
    const file = parent_dir.openFile(io, leaf, .{
        .mode = .read_only,
        .follow_symlinks = false,
        .allow_directory = false,
    }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop, error.IsDir, error.AccessDenied => return null,
        else => return err,
    };
    defer file.close(io);

    const fst = file.stat(io) catch return null;
    if (fst.kind != .file or fst.size > max_seed_hash_bytes) return null;

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var read_buf: [8192]u8 = undefined;
    var fr = file.reader(io, &read_buf);
    var total_read: u64 = 0;
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = fr.interface.readSliceShort(&chunk) catch return null;
        if (n == 0) break;
        total_read += n;
        if (total_read > max_seed_hash_bytes) return null;
        hasher.update(chunk[0..n]);
    }

    var digest: [32]u8 = undefined;
    hasher.final(&digest);

    const hex_chars = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    return out;
}

fn isSafeWorkTreeRelPath(raw_rel: []const u8, norm: []const u8) bool {
    if (raw_rel.len == 0 or norm.len == 0) return false;
    if (raw_rel[0] == '/' or norm[0] == '/') return false;
    if (std.mem.indexOfScalar(u8, raw_rel, 0) != null) return false;
    var it = std.mem.splitScalar(u8, norm, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) {
            return false;
        }
    }
    return true;
}

/// Discovers ignored local seed entries inside `env.work_tree` plus explicit `seed_include` paths,
/// excluding anything matched by `ephemeral_patterns`. Never follows symlinks (`O_NOFOLLOW` per component).
pub fn scanIgnoredSeeds(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    seed_include: []const []const u8,
    ephemeral_patterns: []const []const u8,
) ![]SeedEntry {
    var res = try runner.runExtGit(
        allocator,
        io,
        env,
        &.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z" },
        true,
    );
    defer res.deinit(allocator);
    if (res.exit_code != 0) return error.GitFailed;

    var work_root = try Dir.cwd().openDir(io, env.work_tree, .{});
    defer work_root.close(io);

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        seen.deinit(allocator);
    }

    var entries: std.ArrayList(SeedEntry) = .empty;
    errdefer {
        for (entries.items) |*e| e.deinit(allocator);
        entries.deinit(allocator);
    }

    // 1. Collect git-ignored entries.
    var it = std.mem.splitScalar(u8, res.stdout, 0);
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        try appendSeedCandidate(allocator, io, work_root, raw, ephemeral_patterns, &seen, &entries);
    }

    // 2. Merge explicit seed_include entries (skip missing/unsafe, still filter ephemeral).
    for (seed_include) |raw| {
        if (raw.len == 0) continue;
        try appendSeedCandidate(allocator, io, work_root, raw, ephemeral_patterns, &seen, &entries);
    }

    return entries.toOwnedSlice(allocator);
}

fn appendSeedCandidate(
    allocator: std.mem.Allocator,
    io: Io,
    work_root: Dir,
    raw_rel: []const u8,
    ephemeral_patterns: []const []const u8,
    seen: *std.StringHashMapUnmanaged(void),
    entries: *std.ArrayList(SeedEntry),
) !void {
    const norm = runner.normalizeRelPath(raw_rel);
    if (!isSafeWorkTreeRelPath(raw_rel, norm)) return;
    if (isBuiltinReservedSeedPath(norm)) return;
    if (matchesAnyPattern(norm, ephemeral_patterns)) return;
    if (seen.contains(norm)) return;

    var cur_dir = work_root;
    var owns_cur = false;
    defer if (owns_cur) cur_dir.close(io);

    var leaf: []const u8 = norm;
    if (std.mem.lastIndexOfScalar(u8, norm, '/')) |last_slash| {
        leaf = norm[last_slash + 1 ..];
        var comp_it = std.mem.splitScalar(u8, norm[0..last_slash], '/');
        while (comp_it.next()) |comp| {
            const next_dir = cur_dir.openDir(io, comp, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop, error.AccessDenied => return,
                else => return err,
            };
            if (owns_cur) cur_dir.close(io);
            cur_dir = next_dir;
            owns_cur = true;
        }
    }

    const st = cur_dir.statFile(io, leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop, error.AccessDenied => return,
        else => return err,
    };

    const entry_kind: core.SeedEntryKind = switch (st.kind) {
        .sym_link => .symlink,
        .directory => .dir,
        .file => .file,
        else => return,
    };

    const size_bytes: ?u64 = switch (entry_kind) {
        .file => st.size,
        .dir, .symlink => null,
    };

    const sha256: ?[64]u8 = if (entry_kind == .file and st.size <= max_seed_hash_bytes)
        try computeFileSha256HexAt(io, cur_dir, leaf)
    else
        null;

    const key_copy = try allocator.dupe(u8, norm);
    {
        errdefer allocator.free(key_copy);
        try seen.put(allocator, key_copy, {});
    }

    const rel_copy = try allocator.dupe(u8, norm);
    {
        errdefer allocator.free(rel_copy);
        try entries.append(allocator, .{
            .rel_path = rel_copy,
            .entry_kind = entry_kind,
            .size_bytes = size_bytes,
            .mtime_ns = @intCast(st.mtime.toNanoseconds()),
            .mode = @intCast(st.permissions.toMode()),
            .sha256 = sha256,
        });
    }
}
