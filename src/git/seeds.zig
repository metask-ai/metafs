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

fn computeFileSha256Hex(allocator: std.mem.Allocator, io: Io, abs_path: []const u8) !?[64]u8 {
    // Allow +1 byte so exact `max_seed_hash_bytes` files do not hit `error.StreamTooLong`,
    // and return null if the file grew past the limit between `lstat` and read.
    const data = Dir.cwd().readFileAlloc(io, abs_path, allocator, .limited(@intCast(max_seed_hash_bytes + 1))) catch |err| switch (err) {
        error.StreamTooLong => return null,
        else => return err,
    };
    defer allocator.free(data);
    if (data.len > max_seed_hash_bytes) return null;

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});

    const hex_chars = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    return out;
}

/// Discovers ignored local seed entries inside `env.work_tree` plus explicit `seed_include` paths,
/// excluding anything matched by `ephemeral_patterns`. Never follows symlinks (`lstat`).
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
        try appendSeedCandidate(allocator, io, env.work_tree, raw, ephemeral_patterns, &seen, &entries);
    }

    // 2. Merge explicit seed_include entries (skip missing, still filter ephemeral).
    for (seed_include) |raw| {
        if (raw.len == 0) continue;
        try appendSeedCandidate(allocator, io, env.work_tree, raw, ephemeral_patterns, &seen, &entries);
    }

    return entries.toOwnedSlice(allocator);
}

fn appendSeedCandidate(
    allocator: std.mem.Allocator,
    io: Io,
    work_tree: []const u8,
    raw_rel: []const u8,
    ephemeral_patterns: []const []const u8,
    seen: *std.StringHashMapUnmanaged(void),
    entries: *std.ArrayList(SeedEntry),
) !void {
    const norm = runner.normalizeRelPath(raw_rel);
    if (norm.len == 0) return;
    if (matchesAnyPattern(norm, ephemeral_patterns)) return;
    if (seen.contains(norm)) return;

    const abs_path = try Dir.path.join(allocator, &.{ work_tree, norm });
    defer allocator.free(abs_path);

    const st = Dir.cwd().statFile(io, abs_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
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
        try computeFileSha256Hex(allocator, io, abs_path)
    else
        null;

    const key_copy = try allocator.dupe(u8, norm);
    errdefer allocator.free(key_copy);
    try seen.put(allocator, key_copy, {});

    const rel_copy = try allocator.dupe(u8, norm);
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
