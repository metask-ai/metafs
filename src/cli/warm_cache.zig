//! Language-agnostic declarative `warm_dirs` cache engine (MetaFS v2.0.0).
//! Stores CoW warm snapshots under `<repo_store>/warm/dirs/<slug>/{data, manifest.json}`:
//!   - Seed on `create` (`probeAndSeedWarmDirs`, dry-run parity)
//!   - Atomic lazy CoW seed before pooled `exec` (`lazySeedWarmDirs`)
//!   - Non-blocking auto-harvest after pooled `exec` exit 0 (`autoHarvestWarmDirs`)
//!   - Simplified `metafs sys warm [<ws>|--from host|<ws>] ... -- <cmd...>`
//! Uses regular-file timestamps ONLY (never directory `atime`, which Linux `relatime` bumps on `readdir()`).

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const args_mod = @import("args.zig");
const json_mod = @import("json.zig");
const commands = @import("commands.zig");
const cmd_ctx = @import("cmd_ctx.zig");
const exec_env = @import("exec_env.zig");
const git_shim = @import("git_shim.zig");

const Io = std.Io;
const Dir = Io.Dir;
const Sha256 = std.crypto.hash.sha2.Sha256;

const mib_bytes: u64 = 1024 * 1024;
const warm_manifest_schema: u32 = 4;
const max_warm_walk_depth: usize = 128;

var seed_tmp_counter: std.atomic.Value(u64) = .init(0);

fn parseStrictPositiveI64(raw: []const u8) ?i64 {
    if (raw.len == 0) return null;
    for (raw) |ch| if (ch < '0' or ch > '9') return null;
    const v = std.fmt.parseInt(i64, raw, 10) catch return null;
    return if (v > 0) v else null;
}

fn parseStrictNonNegU64(raw: []const u8) bool {
    if (raw.len == 0) return false;
    for (raw) |ch| if (ch < '0' or ch > '9') return false;
    _ = std.fmt.parseInt(u64, raw, 10) catch return false;
    return true;
}

/// Extracts `<pid>` from `.tmp-stage-<pid>-<seq>`, `.tmp-<slug>-<pid>-<seq>`,
/// `.old-<slug>-<pid>-<seq>`, or `<base>.metafs-seed.<pid>.<seq>`.
pub fn extractEmbeddedPid(name: []const u8) ?i64 {
    if (std.mem.startsWith(u8, name, ".tmp-stage-") or
        std.mem.startsWith(u8, name, ".tmp-") or
        std.mem.startsWith(u8, name, ".old-"))
    {
        const last_dash = std.mem.lastIndexOfScalar(u8, name, '-') orelse return null;
        if (!parseStrictNonNegU64(name[last_dash + 1 ..])) return null;
        const head = name[0..last_dash];
        const prev_dash = std.mem.lastIndexOfScalar(u8, head, '-') orelse return null;
        return parseStrictPositiveI64(head[prev_dash + 1 ..]);
    }
    const marker = ".metafs-seed.";
    const idx = std.mem.indexOf(u8, name, marker) orelse return null;
    const tail = name[idx + marker.len ..];
    const dot = std.mem.indexOfScalar(u8, tail, '.') orelse return null;
    if (!parseStrictNonNegU64(tail[dot + 1 ..])) return null;
    return parseStrictPositiveI64(tail[0..dot]);
}

pub const WarmDirManifest = struct {
    schema_version: u32 = warm_manifest_schema,
    path: []const u8,
    size_bytes: u64 = 0,
    updated_at_ms: i64 = 0,
    source_commit_sha: ?[]const u8 = null,
    src_file_count: u64 = 0,
    src_size_bytes: u64 = 0,
    src_max_mtime_ns: i64 = 0,
    src_meta_hash: u64 = 0,
};

pub const WarmDirSeedStatus = struct {
    path: []const u8,
    status: []const u8, // "hit" | "miss" | "skipped" | "error"
    reason: []const u8,
    size_bytes: u64 = 0,
    age_ms: u64 = 0,
};

pub const WarmDirFingerprint = struct {
    exists: bool = false,
    file_count: u64 = 0,
    size_bytes: u64 = 0,
    /// Max regular-file mtime only (never atime) so reads never false-trigger harvest.
    max_file_mtime_ns: i96 = 0,
    /// Commutative 64-bit metadata digest across `(rel_path, size, mtime_ns)` for Seqlock verification.
    meta_hash: u64 = 0,

    pub fn eql(self: WarmDirFingerprint, other: WarmDirFingerprint) bool {
        return self.exists == other.exists and
            self.file_count == other.file_count and
            self.size_bytes == other.size_bytes and
            self.max_file_mtime_ns == other.max_file_mtime_ns and
            self.meta_hash == other.meta_hash;
    }
};

pub fn warmDirSlug(allocator: std.mem.Allocator, raw_path: []const u8) ![]u8 {
    const norm = core.normalizeConfigRelPath(raw_path);
    var hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(norm, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);

    var prefix: std.ArrayList(u8) = .empty;
    defer prefix.deinit(allocator);
    for (norm) |ch| {
        if (prefix.items.len >= 32) break;
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9');
        if (ok) {
            try prefix.append(allocator, std.ascii.toLower(ch));
        } else if (prefix.items.len > 0 and prefix.items[prefix.items.len - 1] != '-') {
            try prefix.append(allocator, '-');
        }
    }
    while (prefix.items.len > 0 and prefix.items[prefix.items.len - 1] == '-') _ = prefix.pop();
    return std.fmt.allocPrint(allocator, "{s}-{s}", .{ if (prefix.items.len > 0) prefix.items else "dir", hex[0..12] });
}

pub fn warmDirLockName(allocator: std.mem.Allocator, slug: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "warm-dir-{s}", .{slug});
}

pub fn warmPubLockName(allocator: std.mem.Allocator, slug: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "warm-pub-{s}", .{slug});
}

pub fn warmWaitLockName(allocator: std.mem.Allocator, slug: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "warm-wait-{s}", .{slug});
}

pub fn warmDirsRootPath(allocator: std.mem.Allocator, repo_store: []const u8) ![]u8 {
    return Dir.path.join(allocator, &.{ repo_store, "warm", "dirs" });
}

pub fn warmLockName(bucket: []const u8) []const u8 {
    if (std.mem.eql(u8, bucket, "rust-warm-target")) return "warm-rust-warm-target";
    if (std.mem.eql(u8, bucket, "zig-warm-cache")) return "warm-zig-warm-cache";
    return "warm-dirs";
}

fn statLastUsedNs(st: Io.File.Stat) i96 {
    if (st.atime) |at| return @max(st.mtime.nanoseconds, at.nanoseconds);
    return st.mtime.nanoseconds;
}

const FileLruEntry = struct {
    rel_path: []u8,
    last_used_ns: i96,
    size_bytes: u64,
};

fn mixChildPathHash(parent_hash: u64, name: []const u8) u64 {
    return std.hash.Wyhash.hash(parent_hash ^ 0x9e3779b97f4a7c15, name);
}

fn mixFileMetaHash(path_hash: u64, size: u64, mtime_ns: i96) u64 {
    var buf: [24]u8 = undefined;
    std.mem.writeInt(u64, buf[0..8], size, .little);
    std.mem.writeInt(i128, buf[8..24], mtime_ns, .little);
    return std.hash.Wyhash.hash(path_hash, &buf);
}

fn clampI96ToI64(v: i96) i64 {
    if (v > std.math.maxInt(i64)) return std.math.maxInt(i64);
    if (v < std.math.minInt(i64)) return std.math.minInt(i64);
    return @intCast(v);
}

/// Shared iterative FD-relative directory walker (`follow_symlinks = false`, depth-capped, `DT_UNKNOWN`-safe).
/// When `files_out`, `dirs_out`, and `excludes` are empty, performs zero per-file path allocations.
fn walkRegularFilesNoFollow(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    excludes: []const []const u8,
    files_out: ?*std.ArrayList(FileLruEntry),
    dirs_out: ?*std.ArrayList([]u8),
) !WarmDirFingerprint {
    var out: WarmDirFingerprint = .{ .exists = true };
    const collect_paths = files_out != null or dirs_out != null or excludes.len > 0;
    const Frame = struct {
        dir: Dir,
        owned: bool,
        rel: []u8,
        path_hash: u64,
        iter: Dir.Iterator,
        depth: usize,
    };
    var stack: std.ArrayList(Frame) = .empty;
    defer {
        for (stack.items) |*f| {
            if (f.owned) f.dir.close(io);
            if (collect_paths) allocator.free(f.rel);
        }
        stack.deinit(allocator);
    }
    try stack.append(allocator, .{
        .dir = root_dir,
        .owned = false,
        .rel = if (collect_paths) try allocator.dupe(u8, "") else &.{},
        .path_hash = 0,
        .iter = root_dir.iterate(),
        .depth = 0,
    });

    while (stack.items.len > 0) {
        const idx = stack.items.len - 1;
        const entry_opt = stack.items[idx].iter.next(io) catch {
            var popped = stack.pop().?;
            if (popped.owned) popped.dir.close(io);
            if (collect_paths) allocator.free(popped.rel);
            continue;
        };
        const entry = entry_opt orelse {
            var popped = stack.pop().?;
            if (popped.owned) popped.dir.close(io);
            if (collect_paths) allocator.free(popped.rel);
            continue;
        };
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;

        const parent_dir = stack.items[idx].dir;
        const cur_depth = stack.items[idx].depth;
        const child_hash = mixChildPathHash(stack.items[idx].path_hash, entry.name);
        var kind = entry.kind;
        var st_opt: ?Io.File.Stat = null;
        if (kind == .unknown) {
            const st = parent_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            kind = st.kind;
            st_opt = st;
        }
        if (kind == .sym_link) continue;

        if (kind == .directory) {
            if (cur_depth >= max_warm_walk_depth) continue;
            const rel_child: []u8 = if (collect_paths)
                (if (stack.items[idx].rel.len == 0)
                    try allocator.dupe(u8, entry.name)
                else
                    try std.fmt.allocPrint(allocator, "{s}/{s}", .{ stack.items[idx].rel, entry.name }))
            else
                &.{};
            if (excludes.len > 0 and core.policy_match.matchesAnyPattern(rel_child, excludes)) {
                allocator.free(rel_child);
                continue;
            }
            errdefer if (collect_paths) allocator.free(rel_child);
            const child_dir = parent_dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch {
                if (collect_paths) allocator.free(rel_child);
                continue;
            };
            var child_pushed = false;
            errdefer if (!child_pushed) {
                var cd = child_dir;
                cd.close(io);
            };
            if (dirs_out) |do| try do.append(allocator, try allocator.dupe(u8, rel_child));
            try stack.append(allocator, .{ .dir = child_dir, .owned = true, .rel = rel_child, .path_hash = child_hash, .iter = child_dir.iterate(), .depth = cur_depth + 1 });
            child_pushed = true;
        } else if (kind == .file) {
            var rel_file_opt: ?[]u8 = null;
            defer if (rel_file_opt) |rf| allocator.free(rf);
            if (excludes.len > 0 or files_out != null) {
                rel_file_opt = if (stack.items[idx].rel.len == 0)
                    try allocator.dupe(u8, entry.name)
                else
                    try std.fmt.allocPrint(allocator, "{s}/{s}", .{ stack.items[idx].rel, entry.name });
                if (excludes.len > 0 and core.policy_match.matchesAnyPattern(rel_file_opt.?, excludes)) continue;
            }
            const st = st_opt orelse (parent_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue);
            if (st.kind != .file) continue;
            out.file_count +|= 1;
            out.size_bytes +|= st.size;
            if (out.file_count == 1 or st.mtime.nanoseconds > out.max_file_mtime_ns) {
                out.max_file_mtime_ns = st.mtime.nanoseconds;
            }
            out.meta_hash +%= mixFileMetaHash(child_hash, st.size, st.mtime.nanoseconds);
            if (files_out) |fo| {
                const rel_owned = rel_file_opt.?;
                rel_file_opt = null;
                errdefer allocator.free(rel_owned);
                try fo.append(allocator, .{ .rel_path = rel_owned, .last_used_ns = statLastUsedNs(st), .size_bytes = st.size });
            }
        }
    }
    return out;
}

pub fn snapshotWarmDirStatsWithExcludes(allocator: std.mem.Allocator, io: Io, root_path: []const u8, excludes: []const []const u8) WarmDirFingerprint {
    var root_dir = Dir.cwd().openDir(io, root_path, .{ .iterate = true, .follow_symlinks = false }) catch return .{};
    defer root_dir.close(io);
    return walkRegularFilesNoFollow(allocator, io, root_dir, excludes, null, null) catch .{};
}

pub fn snapshotWarmDirStats(allocator: std.mem.Allocator, io: Io, root_path: []const u8) WarmDirFingerprint {
    return snapshotWarmDirStatsWithExcludes(allocator, io, root_path, &.{});
}

pub fn pruneDirToBudget(allocator: std.mem.Allocator, io: Io, root_dir: []const u8, max_bytes: u64) !u64 {
    if (max_bytes == 0) return snapshotWarmDirStats(allocator, io, root_dir).size_bytes;

    var root_handle = Dir.cwd().openDir(io, root_dir, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return 0,
        else => return err,
    };
    defer root_handle.close(io);

    var files: std.ArrayList(FileLruEntry) = .empty;
    defer {
        for (files.items) |it| allocator.free(it.rel_path);
        files.deinit(allocator);
    }
    var all_dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (all_dirs.items) |p| allocator.free(p);
        all_dirs.deinit(allocator);
    }

    const stats = try walkRegularFilesNoFollow(allocator, io, root_handle, &.{}, &files, &all_dirs);
    var total = stats.size_bytes;
    if (total <= max_bytes) return total;

    const target_bytes = (max_bytes / 4) * 3;
    std.mem.sort(FileLruEntry, files.items, {}, struct {
        fn lessThan(_: void, a_item: FileLruEntry, b_item: FileLruEntry) bool {
            if (a_item.last_used_ns != b_item.last_used_ns) return a_item.last_used_ns < b_item.last_used_ns;
            return std.mem.order(u8, a_item.rel_path, b_item.rel_path) == .lt;
        }
    }.lessThan);
    for (files.items) |f| {
        if (total <= target_bytes) break;
        const full = Dir.path.join(allocator, &.{ root_dir, f.rel_path }) catch continue;
        defer allocator.free(full);
        Dir.cwd().deleteFile(io, full) catch continue;
        total -|= f.size_bytes;
    }

    var i: usize = all_dirs.items.len;
    while (i > 0) {
        i -= 1;
        const full = Dir.path.join(allocator, &.{ root_dir, all_dirs.items[i] }) catch continue;
        defer allocator.free(full);
        Dir.cwd().deleteDir(io, full) catch {};
    }
    return total;
}

const BucketEntry = struct { name: []u8, updated_at_ms: i64, size_bytes: u64 };

pub fn evictWarmDirBucketsToBudget(
    allocator: std.mem.Allocator,
    io: Io,
    warm_dirs_root: []const u8,
    locks_dir_opt: ?[]const u8,
    max_bytes: u64,
    keep_slug: ?[]const u8,
) !void {
    if (max_bytes == 0) return;
    var d = Dir.cwd().openDir(io, warm_dirs_root, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer d.close(io);

    const canon_root = commands.realPathOwned(allocator, io, warm_dirs_root) catch return;
    defer allocator.free(canon_root);

    var entries: std.ArrayList(BucketEntry) = .empty;
    defer {
        for (entries.items) |e| allocator.free(e.name);
        entries.deinit(allocator);
    }

    var total: u64 = 0;
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.startsWith(u8, entry.name, ".tmp-") or std.mem.startsWith(u8, entry.name, ".old-")) continue;

        const mpath = Dir.path.join(allocator, &.{ canon_root, entry.name, "manifest.json" }) catch continue;
        defer allocator.free(mpath);
        var sz: u64 = 0;
        var ts: i64 = 0;
        if (Dir.cwd().readFileAlloc(io, mpath, allocator, .limited(64 * 1024))) |mb| {
            defer allocator.free(mb);
            if (std.json.parseFromSlice(WarmDirManifest, allocator, mb, .{ .ignore_unknown_fields = true, .allocate = .alloc_always })) |mp_val| {
                var mp = mp_val;
                defer mp.deinit();
                sz = mp.value.size_bytes;
                ts = mp.value.updated_at_ms;
            } else |_| {}
        } else |_| {}
        if (sz == 0) {
            const dp = Dir.path.join(allocator, &.{ canon_root, entry.name, "data" }) catch continue;
            defer allocator.free(dp);
            sz = snapshotWarmDirStats(allocator, io, dp).size_bytes;
        }
        total +|= sz;

        if (keep_slug != null and std.mem.eql(u8, entry.name, keep_slug.?)) continue;
        const nm = allocator.dupe(u8, entry.name) catch continue;
        entries.append(allocator, .{ .name = nm, .updated_at_ms = ts, .size_bytes = sz }) catch allocator.free(nm);
    }

    if (total <= max_bytes) return;
    std.mem.sort(BucketEntry, entries.items, {}, struct {
        fn lessThan(_: void, a_item: BucketEntry, b_item: BucketEntry) bool {
            if (a_item.updated_at_ms != b_item.updated_at_ms) return a_item.updated_at_ms < b_item.updated_at_ms;
            return std.mem.order(u8, a_item.name, b_item.name) == .lt;
        }
    }.lessThan);
    for (entries.items) |b| {
        if (total <= max_bytes) break;
        var pub_guard: ?store.NodeLock = null;
        if (locks_dir_opt) |ld| {
            const pl_name = warmPubLockName(allocator, b.name) catch continue;
            defer allocator.free(pl_name);
            pub_guard = (store.NodeLock.tryAcquire(io, ld, pl_name) catch null) orelse continue;
        }
        defer if (pub_guard) |*pg| pg.release();
        cow.removeSubtree(canon_root, b.name) catch continue;
        total -|= b.size_bytes;
    }
}

fn readValidManifest(allocator: std.mem.Allocator, io: Io, bucket_dir: []const u8, expected_norm_path: []const u8) ?WarmDirManifest {
    const data_dir = Dir.path.join(allocator, &.{ bucket_dir, "data" }) catch return null;
    defer allocator.free(data_dir);
    const dst = Dir.cwd().statFile(io, data_dir, .{ .follow_symlinks = false }) catch return null;
    if (dst.kind != .directory) return null;

    const mpath = Dir.path.join(allocator, &.{ bucket_dir, "manifest.json" }) catch return null;
    defer allocator.free(mpath);
    const mbytes = Dir.cwd().readFileAlloc(io, mpath, allocator, .limited(64 * 1024)) catch return null;
    defer allocator.free(mbytes);

    var parsed = std.json.parseFromSlice(WarmDirManifest, allocator, mbytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
    defer parsed.deinit();
    if (parsed.value.schema_version != warm_manifest_schema) return null;
    if (!std.mem.eql(u8, core.normalizeConfigRelPath(parsed.value.path), expected_norm_path)) return null;

    return .{
        .schema_version = parsed.value.schema_version,
        .path = allocator.dupe(u8, parsed.value.path) catch return null,
        .size_bytes = parsed.value.size_bytes,
        .updated_at_ms = parsed.value.updated_at_ms,
        .source_commit_sha = if (parsed.value.source_commit_sha) |s| (allocator.dupe(u8, s) catch null) else null,
        .src_file_count = parsed.value.src_file_count,
        .src_size_bytes = parsed.value.src_size_bytes,
        .src_max_mtime_ns = parsed.value.src_max_mtime_ns,
        .src_meta_hash = parsed.value.src_meta_hash,
    };
}

fn freeManifest(allocator: std.mem.Allocator, m: *WarmDirManifest) void {
    allocator.free(m.path);
    if (m.source_commit_sha) |s| allocator.free(s);
}

const ContainedWorkTarget = struct {
    canon_parent: []u8,
    leaf: []const u8,
    full_path: []u8,

    fn deinit(self: *ContainedWorkTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.canon_parent);
        allocator.free(self.full_path);
        self.* = undefined;
    }
};

fn isWithinCanonRoot(canon_root: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, path, canon_root)) return true;
    return path.len > canon_root.len and path[canon_root.len] == '/' and std.mem.startsWith(u8, path, canon_root);
}

fn resolveContainedWorkTarget(
    allocator: std.mem.Allocator,
    io: Io,
    work_path: []const u8,
    raw_rel: []const u8,
    create_parents: bool,
) !ContainedWorkTarget {
    const norm = core.normalizeConfigRelPath(raw_rel);
    if (norm.len == 0 or norm[0] == '/') return error.InvalidPath;

    const canon_work = try commands.realPathOwned(allocator, io, work_path);
    defer allocator.free(canon_work);

    var segs: std.ArrayList([]const u8) = .empty;
    defer segs.deinit(allocator);
    var it = std.mem.splitScalar(u8, norm, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return error.InvalidPath;
        try segs.append(allocator, seg);
    }
    if (segs.items.len == 0) return error.InvalidPath;

    var cur = try allocator.dupe(u8, canon_work);
    errdefer allocator.free(cur);

    for (segs.items[0 .. segs.items.len - 1]) |comp| {
        const next = try Dir.path.join(allocator, &.{ cur, comp });
        errdefer allocator.free(next);
        if (Dir.cwd().statFile(io, next, .{ .follow_symlinks = false })) |st| {
            if (st.kind == .sym_link) return error.SymlinkEscape;
            if (st.kind != .directory) return error.NotDir;
        } else |err| switch (err) {
            error.FileNotFound => {
                if (!create_parents) return error.FileNotFound;
                Dir.cwd().createDir(io, next, .default_dir) catch |cerr| switch (cerr) {
                    error.PathAlreadyExists => {
                        const st2 = try Dir.cwd().statFile(io, next, .{ .follow_symlinks = false });
                        if (st2.kind == .sym_link) return error.SymlinkEscape;
                        if (st2.kind != .directory) return error.NotDir;
                    },
                    else => return cerr,
                };
            },
            else => return err,
        }
        allocator.free(cur);
        cur = next;
    }

    const canon_parent = try commands.realPathOwned(allocator, io, cur);
    allocator.free(cur);
    errdefer allocator.free(canon_parent);
    if (!isWithinCanonRoot(canon_work, canon_parent)) return error.SymlinkEscape;

    const leaf = segs.items[segs.items.len - 1];
    const full_path = try Dir.path.join(allocator, &.{ canon_parent, leaf });
    errdefer allocator.free(full_path);

    if (Dir.cwd().statFile(io, full_path, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .sym_link) return error.SymlinkEscape;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    return .{ .canon_parent = canon_parent, .leaf = leaf, .full_path = full_path };
}

fn cloneWarmDataAtomically(
    allocator: std.mem.Allocator,
    io: Io,
    backend: cow.CowBackend,
    src_data: []const u8,
    work_path: []const u8,
    norm_rel: []const u8,
) !bool {
    var target = try resolveContainedWorkTarget(allocator, io, work_path, norm_rel, true);
    defer target.deinit(allocator);

    const tmp_name = try std.fmt.allocPrint(allocator, "{s}.metafs-seed.{d}.{d}", .{ target.leaf, std.c.getpid(), seed_tmp_counter.fetchAdd(1, .monotonic) });
    defer allocator.free(tmp_name);
    const tmp_path = try Dir.path.join(allocator, &.{ target.canon_parent, tmp_name });
    defer allocator.free(tmp_path);

    var moved = false;
    errdefer if (!moved) cow.removeSubtree(target.canon_parent, tmp_name) catch {};

    const empty_pol: core.CompiledPolicy = .{};
    _ = try backend.cloneTree(allocator, src_data, tmp_path, &empty_pol);

    Dir.rename(Dir.cwd(), tmp_path, Dir.cwd(), target.full_path, io) catch |err| switch (err) {
        error.DirNotEmpty, error.IsDir, error.NotDir => {
            cow.removeSubtree(target.canon_parent, tmp_name) catch {};
            return false;
        },
        else => return err,
    };
    moved = true;
    return true;
}

fn containsNormPath(list: []const []const u8, norm_target: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, core.normalizeConfigRelPath(item), norm_target)) return true;
    return false;
}

fn checkTargetPresence(allocator: std.mem.Allocator, io: Io, work_path: []const u8, norm: []const u8) enum { absent, present, symlink_escape, stat_failed } {
    var ct = resolveContainedWorkTarget(allocator, io, work_path, norm, false) catch |err| return switch (err) {
        error.SymlinkEscape => .symlink_escape,
        error.FileNotFound => .absent,
        else => .stat_failed,
    };
    defer ct.deinit(allocator);
    if (Dir.cwd().statFile(io, ct.full_path, .{ .follow_symlinks = false })) |_| return .present else |err| return switch (err) {
        error.FileNotFound => .absent,
        else => .stat_failed,
    };
}

fn seedSingleWarmDir(
    allocator: std.mem.Allocator,
    io: Io,
    warm_root: []const u8,
    locks_dir_opt: ?[]const u8,
    work_path: []const u8,
    norm: []const u8,
    path_label: []const u8,
    backend: cow.CowBackend,
    dry_run: bool,
    check_presence_first: bool,
    now_ms: i64,
) !WarmDirSeedStatus {
    if (check_presence_first and !dry_run) {
        switch (checkTargetPresence(allocator, io, work_path, norm)) {
            .present => return .{ .path = path_label, .status = "skipped", .reason = "already_present" },
            .symlink_escape => return .{ .path = path_label, .status = "error", .reason = "symlink_escape" },
            .stat_failed => return .{ .path = path_label, .status = "error", .reason = "stat_failed" },
            .absent => {},
        }
    }

    const slug = try warmDirSlug(allocator, norm);
    defer allocator.free(slug);
    const bucket_dir = try Dir.path.join(allocator, &.{ warm_root, slug });
    defer allocator.free(bucket_dir);

    // Hold shared publication lock ONLY across manifest read + CoW clone on mutating calls
    // (0 locks/sidecars on `--dry-run`; never blocks on background harvest `warm-dir-<slug>.lock`,
    // so cold in-flight harvests return an immediate fast `"miss"` with 0ms cost transfer while
    // published replacements never delete `.old-*` underneath an active reader).
    var pub_lock_opt: ?store.NodeLock = null;
    if (!dry_run) {
        if (locks_dir_opt) |ld| {
            if (warmPubLockName(allocator, slug) catch null) |pl_name| {
                defer allocator.free(pl_name);
                pub_lock_opt = store.NodeLock.acquireShared(io, ld, pl_name) catch null;
            }
        }
    }
    defer if (pub_lock_opt) |*pl| pl.release();

    var man = readValidManifest(allocator, io, bucket_dir, norm) orelse
        return .{ .path = path_label, .status = "miss", .reason = "no_warm_cache" };
    const age_ms: u64 = if (now_ms > man.updated_at_ms) @intCast(now_ms - man.updated_at_ms) else 0;
    const size_bytes = man.size_bytes;
    freeManifest(allocator, &man);

    if (dry_run) {
        return .{ .path = path_label, .status = "hit", .reason = "would_seed_from_warm", .size_bytes = size_bytes, .age_ms = age_ms };
    }

    if (!check_presence_first) {
        switch (checkTargetPresence(allocator, io, work_path, norm)) {
            .present => return .{ .path = path_label, .status = "skipped", .reason = "already_present", .size_bytes = size_bytes, .age_ms = age_ms },
            .symlink_escape => return .{ .path = path_label, .status = "error", .reason = "symlink_escape" },
            .stat_failed => return .{ .path = path_label, .status = "error", .reason = "stat_failed" },
            .absent => {},
        }
    }

    const src_data = try Dir.path.join(allocator, &.{ bucket_dir, "data" });
    defer allocator.free(src_data);
    const placed = cloneWarmDataAtomically(allocator, io, backend, src_data, work_path, norm) catch |err| return switch (err) {
        error.SymlinkEscape => .{ .path = path_label, .status = "error", .reason = "symlink_escape" },
        else => .{ .path = path_label, .status = "error", .reason = "clone_failed" },
    };
    return .{
        .path = path_label,
        .status = if (placed) "hit" else "skipped",
        .reason = if (placed) "seeded_from_warm" else "already_present",
        .size_bytes = size_bytes,
        .age_ms = age_ms,
    };
}

pub fn probeAndSeedWarmDirs(
    allocator: std.mem.Allocator,
    io: Io,
    repo_store: []const u8,
    work_path: []const u8,
    warm_dirs: []const core.WarmDirConfig,
    backend: cow.CowBackend,
    dry_run: bool,
    copied_build_dirs: []const []const u8,
    dry_run_copy_src: ?[]const u8,
    owned_strs: *std.ArrayList([]u8),
) ![]WarmDirSeedStatus {
    if (warm_dirs.len == 0) return &.{};
    const out = try allocator.alloc(WarmDirSeedStatus, warm_dirs.len);
    const warm_root = try warmDirsRootPath(allocator, repo_store);
    defer allocator.free(warm_root);
    const locks_dir_opt = if (!dry_run) (store.projectLocksDir(allocator, repo_store) catch null) else null;
    defer if (locks_dir_opt) |ld| allocator.free(ld);
    const now_ms: i64 = cmd_ctx.nowMs(io);

    for (warm_dirs, 0..) |wd, i| {
        const norm = core.normalizeConfigRelPath(wd.path);
        const path_owned = try allocator.dupe(u8, norm);
        errdefer allocator.free(path_owned);
        try owned_strs.append(allocator, path_owned);

        if (!dry_run and containsNormPath(copied_build_dirs, norm)) {
            out[i] = .{ .path = path_owned, .status = "skipped", .reason = "copy_build_cache" };
            continue;
        }
        if (dry_run) {
            if (dry_run_copy_src) |copy_src| {
                if (checkTargetPresence(allocator, io, copy_src, norm) == .present) {
                    out[i] = .{ .path = path_owned, .status = "skipped", .reason = "copy_build_cache" };
                    continue;
                }
            }
        }
        out[i] = try seedSingleWarmDir(allocator, io, warm_root, locks_dir_opt, work_path, norm, path_owned, backend, dry_run, false, now_ms);
    }
    return out;
}

pub const WarmSeedOutcome = struct {
    path: []const u8,
    status: []const u8,
    reason: []const u8,
};

pub const WarmSeedReport = struct {
    items: []WarmDirSeedStatus = &.{},
    seed_ms: i64 = 0,
    seed_json: ?[]u8 = null,

    pub fn deinit(self: *WarmSeedReport, allocator: std.mem.Allocator) void {
        if (self.items.len > 0) allocator.free(self.items);
        if (self.seed_json) |sj| allocator.free(sj);
        self.* = .{};
    }
};

pub fn encodeWarmSeedJson(allocator: std.mem.Allocator, items: []const WarmDirSeedStatus) !?[]u8 {
    if (items.len == 0) return null;
    const outcomes = try allocator.alloc(WarmSeedOutcome, items.len);
    defer allocator.free(outcomes);
    for (items, 0..) |it, idx| outcomes[idx] = .{ .path = it.path, .status = it.status, .reason = it.reason };
    return try std.json.Stringify.valueAlloc(allocator, outcomes, .{});
}

pub fn probeAndSeedWarmDirsWithReport(
    allocator: std.mem.Allocator,
    io: Io,
    repo_store: []const u8,
    work_path: []const u8,
    warm_dirs: []const core.WarmDirConfig,
    backend: cow.CowBackend,
    dry_run: bool,
    copied_build_dirs: []const []const u8,
    dry_run_copy_src: ?[]const u8,
    owned_strs: *std.ArrayList([]u8),
) !WarmSeedReport {
    const t0 = cmd_ctx.nowMs(io);
    const items = try probeAndSeedWarmDirs(allocator, io, repo_store, work_path, warm_dirs, backend, dry_run, copied_build_dirs, dry_run_copy_src, owned_strs);
    errdefer if (items.len > 0) allocator.free(items);
    return .{
        .items = items,
        .seed_ms = @max(@as(i64, 0), cmd_ctx.nowMs(io) - t0),
        .seed_json = encodeWarmSeedJson(allocator, items) catch null,
    };
}

pub fn lazySeedWarmDirsWithReport(
    allocator: std.mem.Allocator,
    io: Io,
    repo_store: []const u8,
    work_path: []const u8,
    warm_dirs: []const core.WarmDirConfig,
    backend: cow.CowBackend,
) WarmSeedReport {
    if (warm_dirs.len == 0) return .{};
    const t0 = cmd_ctx.nowMs(io);
    const out = allocator.alloc(WarmDirSeedStatus, warm_dirs.len) catch return .{};
    const warm_root = warmDirsRootPath(allocator, repo_store) catch {
        for (warm_dirs, 0..) |wd, i| out[i] = .{ .path = core.normalizeConfigRelPath(wd.path), .status = "error", .reason = "warm_root_failed" };
        return .{ .items = out, .seed_ms = @max(@as(i64, 0), cmd_ctx.nowMs(io) - t0), .seed_json = encodeWarmSeedJson(allocator, out) catch null };
    };
    defer allocator.free(warm_root);
    const locks_dir_opt = store.projectLocksDir(allocator, repo_store) catch null;
    defer if (locks_dir_opt) |ld| allocator.free(ld);
    const now_ms: i64 = cmd_ctx.nowMs(io);

    for (warm_dirs, 0..) |wd, i| {
        const norm = core.normalizeConfigRelPath(wd.path);
        out[i] = seedSingleWarmDir(allocator, io, warm_root, locks_dir_opt, work_path, norm, norm, backend, false, true, now_ms) catch
            .{ .path = norm, .status = "error", .reason = "slug_failed" };
    }
    return .{
        .items = out,
        .seed_ms = @max(@as(i64, 0), cmd_ctx.nowMs(io) - t0),
        .seed_json = encodeWarmSeedJson(allocator, out) catch null,
    };
}

pub fn lazySeedWarmDirs(
    allocator: std.mem.Allocator,
    io: Io,
    repo_store: []const u8,
    work_path: []const u8,
    warm_dirs: []const core.WarmDirConfig,
    backend: cow.CowBackend,
) void {
    var rep = lazySeedWarmDirsWithReport(allocator, io, repo_store, work_path, warm_dirs, backend);
    rep.deinit(allocator);
}

fn sweepDeadStagingForSlug(allocator: std.mem.Allocator, io: Io, canon_warm_root: []const u8, slug: []const u8) void {
    var d = Dir.cwd().openDir(io, canon_warm_root, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer d.close(io);
    const tmp_pref = std.fmt.allocPrint(allocator, ".tmp-{s}-", .{slug}) catch return;
    defer allocator.free(tmp_pref);
    const old_pref = std.fmt.allocPrint(allocator, ".old-{s}-", .{slug}) catch return;
    defer allocator.free(old_pref);
    var dead: std.ArrayList([]u8) = .empty;
    defer {
        for (dead.items) |n| allocator.free(n);
        dead.deinit(allocator);
    }
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, tmp_pref) and !std.mem.startsWith(u8, entry.name, old_pref)) continue;
        const pid = extractEmbeddedPid(entry.name) orelse continue;
        if (!store.isProcessAlive(pid, 0)) {
            if (allocator.dupe(u8, entry.name) catch null) |cp| dead.append(allocator, cp) catch allocator.free(cp);
        }
    }
    for (dead.items) |name| cow.removeSubtree(canon_warm_root, name) catch {};
}

fn harvestOneWarmDir(
    allocator: std.mem.Allocator,
    io: Io,
    repo_store: []const u8,
    locks_dir: []const u8,
    work_path: []const u8,
    source_commit_sha: ?[]const u8,
    wd: core.WarmDirConfig,
    global_max_mb: u64,
    backend: cow.CowBackend,
    blocking_lock: bool,
) !bool {
    const norm = core.normalizeConfigRelPath(wd.path);
    var target = resolveContainedWorkTarget(allocator, io, work_path, norm, false) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    defer target.deinit(allocator);
    const src_dir = target.full_path;

    const st = Dir.cwd().statFile(io, src_dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    if (st.kind != .directory) return false;

    const slug = try warmDirSlug(allocator, norm);
    defer allocator.free(slug);
    const lock_name = try warmDirLockName(allocator, slug);
    defer allocator.free(lock_name);

    // Acquire per-slug lock BEFORE walking inodes so concurrent harvests never trigger lstat storms.
    // In detached async mode (`!blocking_lock`), bound queuing to at most 1 coalesced trailing waiter
    // (`warm-wait-<slug>`) so back-to-back passing `exec`s capture the final delta without process pile-ups.
    var lock_guard: store.NodeLock = if (blocking_lock)
        try store.NodeLock.acquire(io, locks_dir, lock_name)
    else blk: {
        if (try store.NodeLock.tryAcquire(io, locks_dir, lock_name)) |lg| break :blk lg;
        const wait_name = try warmWaitLockName(allocator, slug);
        defer allocator.free(wait_name);
        var wait_guard = (store.NodeLock.tryAcquire(io, locks_dir, wait_name) catch return false) orelse return false;
        defer wait_guard.release();
        break :blk try store.NodeLock.acquire(io, locks_dir, lock_name);
    };
    defer lock_guard.release();

    const warm_root = try warmDirsRootPath(allocator, repo_store);
    defer allocator.free(warm_root);
    try Dir.cwd().createDirPath(io, warm_root);
    const canon_warm_root = try commands.realPathOwned(allocator, io, warm_root);
    defer allocator.free(canon_warm_root);
    sweepDeadStagingForSlug(allocator, io, canon_warm_root, slug);
    const final_dir = try Dir.path.join(allocator, &.{ canon_warm_root, slug });
    defer allocator.free(final_dir);

    const fp_before = snapshotWarmDirStatsWithExcludes(allocator, io, src_dir, wd.exclude);
    if (!fp_before.exists) return false;
    const fp_mtime_i64 = clampI96ToI64(fp_before.max_file_mtime_ns);
    if (!blocking_lock) {
        if (fp_before.file_count == 0) return false;
        if (readValidManifest(allocator, io, final_dir, norm)) |man_val| {
            var man = man_val;
            defer freeManifest(allocator, &man);
            if (man.src_file_count > 0 or man.src_meta_hash != 0) {
                if (man.src_file_count == fp_before.file_count and
                    man.src_size_bytes == fp_before.size_bytes and
                    man.src_max_mtime_ns == fp_mtime_i64 and
                    man.src_meta_hash == fp_before.meta_hash)
                {
                    return false;
                }
                if (fp_mtime_i64 < man.src_max_mtime_ns) {
                    return false;
                }
            }
        }
    }

    const fs_probe = try backend.probeSameFs(src_dir, canon_warm_root);
    if (!fs_probe.same_fs or fs_probe.cow_capability == .copy_fallback) {
        if (fp_before.size_bytes > 256 * mib_bytes) return false;
    }

    const pid = std.c.getpid();
    const seq = seed_tmp_counter.fetchAdd(1, .monotonic);
    const tmp_name = try std.fmt.allocPrint(allocator, ".tmp-{s}-{d}-{d}", .{ slug, pid, seq });
    defer allocator.free(tmp_name);
    const tmp_dir = try Dir.path.join(allocator, &.{ canon_warm_root, tmp_name });
    defer allocator.free(tmp_dir);
    try Dir.cwd().createDirPath(io, tmp_dir);

    var promoted = false;
    defer if (!promoted) cow.removeSubtree(canon_warm_root, tmp_name) catch {};

    var rules: std.ArrayList(core.PolicyRule) = .empty;
    defer rules.deinit(allocator);
    for (wd.exclude) |ex| {
        const ex_norm = core.normalizeConfigRelPath(ex);
        if (ex_norm.len > 0) try rules.append(allocator, .{ .rel_pattern = ex_norm, .policy = .ephemeral, .source_rule = "config:warm_dirs.exclude" });
    }
    const pol: core.CompiledPolicy = .{ .rules = rules.items };

    const staged_data = try Dir.path.join(allocator, &.{ tmp_dir, "data" });
    defer allocator.free(staged_data);
    _ = try backend.cloneTree(allocator, src_dir, staged_data, &pol);

    // Seqlock verification: abort promotion if a concurrent command mutated/deleted `src_dir` mid-clone.
    if (!blocking_lock) {
        const fp_after = snapshotWarmDirStatsWithExcludes(allocator, io, src_dir, wd.exclude);
        if (!fp_after.exists or !fp_after.eql(fp_before)) return false;
    }

    const effective_max_mb: u64 = if (wd.max_mb > 0) wd.max_mb else global_max_mb;
    const max_bytes = std.math.mul(u64, effective_max_mb, mib_bytes) catch std.math.maxInt(u64);
    const final_size: u64 = if (max_bytes == 0 or fp_before.size_bytes <= max_bytes)
        fp_before.size_bytes
    else
        try pruneDirToBudget(allocator, io, staged_data, max_bytes);

    const mbytes = try std.json.Stringify.valueAlloc(allocator, WarmDirManifest{
        .schema_version = warm_manifest_schema,
        .path = norm,
        .size_bytes = final_size,
        .updated_at_ms = cmd_ctx.nowMs(io),
        .source_commit_sha = source_commit_sha,
        .src_file_count = fp_before.file_count,
        .src_size_bytes = fp_before.size_bytes,
        .src_max_mtime_ns = fp_mtime_i64,
        .src_meta_hash = fp_before.meta_hash,
    }, .{});
    defer allocator.free(mbytes);
    const mpath = try Dir.path.join(allocator, &.{ tmp_dir, "manifest.json" });
    defer allocator.free(mpath);
    try Dir.cwd().writeFile(io, .{ .sub_path = mpath, .data = mbytes });

    const old_name = try std.fmt.allocPrint(allocator, ".old-{s}-{d}-{d}", .{ slug, pid, seq });
    defer allocator.free(old_name);
    const old_dir = try Dir.path.join(allocator, &.{ canon_warm_root, old_name });
    defer allocator.free(old_dir);

    const pub_lock_name = try warmPubLockName(allocator, slug);
    defer allocator.free(pub_lock_name);
    var had_old = false;
    {
        // Acquire exclusive publication lock ONLY across the two O(1) directory renames (~20us):
        // waits for active `LOCK_SH` readers of the previous generation to finish cloning before
        // `final_dir -> old_dir`, closes the `ENOENT` window between renames, and unlocks BEFORE
        // `removeSubtree(old_dir)` so deletion never blocks new readers or races old readers.
        var pub_lock = try store.NodeLock.acquire(io, locks_dir, pub_lock_name);
        defer pub_lock.release();

        if (Dir.cwd().statFile(io, final_dir, .{ .follow_symlinks = false })) |_| {
            try Dir.rename(Dir.cwd(), final_dir, Dir.cwd(), old_dir, io);
            had_old = true;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        Dir.rename(Dir.cwd(), tmp_dir, Dir.cwd(), final_dir, io) catch |err| {
            if (had_old) Dir.rename(Dir.cwd(), old_dir, Dir.cwd(), final_dir, io) catch {};
            return err;
        };
        promoted = true;
    }
    if (had_old) cow.removeSubtree(canon_warm_root, old_name) catch {};

    const global_max_bytes = std.math.mul(u64, global_max_mb, mib_bytes) catch std.math.maxInt(u64);
    evictWarmDirBucketsToBudget(allocator, io, canon_warm_root, locks_dir, global_max_bytes, slug) catch {};
    return true;
}

extern "c" fn setsid() std.c.pid_t;
extern "c" fn waitpid(pid: std.c.pid_t, status: ?*c_int, options: c_int) std.c.pid_t;

fn closeInheritedFdsFrom3() void {
    if (builtin.os.tag == .linux) {
        const rc = std.os.linux.syscall3(.close_range, 3, ~@as(usize, 0), 0);
        if (std.os.linux.errno(rc) == .SUCCESS) return;
    }
    var fd: c_int = 3;
    while (fd < 1024) : (fd += 1) _ = std.c.close(fd);
}

pub fn autoHarvestWarmDirsSync(
    allocator: std.mem.Allocator,
    io: Io,
    repo_store: []const u8,
    locks_dir: []const u8,
    work_path: []const u8,
    source_commit_sha: ?[]const u8,
    warm_dirs: []const core.WarmDirConfig,
    global_max_mb: u64,
    backend: cow.CowBackend,
) void {
    for (warm_dirs) |wd| {
        _ = harvestOneWarmDir(allocator, io, repo_store, locks_dir, work_path, source_commit_sha, wd, global_max_mb, backend, false) catch {};
    }
}

fn hasAnyUnlockedPresentWarmDir(
    allocator: std.mem.Allocator,
    io: Io,
    locks_dir: []const u8,
    work_path: []const u8,
    warm_dirs: []const core.WarmDirConfig,
) bool {
    for (warm_dirs) |wd| {
        const norm = core.normalizeConfigRelPath(wd.path);
        var target = resolveContainedWorkTarget(allocator, io, work_path, norm, false) catch continue;
        defer target.deinit(allocator);
        const st = Dir.cwd().statFile(io, target.full_path, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .directory) continue;
        const slug = warmDirSlug(allocator, norm) catch continue;
        defer allocator.free(slug);
        const lock_name = warmDirLockName(allocator, slug) catch continue;
        defer allocator.free(lock_name);
        if (!store.NodeLock.isLockedByAnotherReadOnly(io, locks_dir, lock_name)) return true;
        const wait_name = warmWaitLockName(allocator, slug) catch continue;
        defer allocator.free(wait_name);
        if (!store.NodeLock.isLockedByAnotherReadOnly(io, locks_dir, wait_name)) return true;
    }
    return false;
}

pub fn autoHarvestWarmDirs(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    repo_store: []const u8,
    locks_dir: []const u8,
    work_path: []const u8,
    source_commit_sha: ?[]const u8,
    warm_dirs: []const core.WarmDirConfig,
    global_max_mb: u64,
    backend: cow.CowBackend,
) void {
    if (warm_dirs.len == 0) return;
    const mode = environ_map.get("METAFS_WARM_HARVEST_MODE") orelse "async";
    if (std.ascii.eqlIgnoreCase(mode, "off")) return;
    if (comptime builtin.is_test) {
        autoHarvestWarmDirsSync(allocator, io, repo_store, locks_dir, work_path, source_commit_sha, warm_dirs, global_max_mb, backend);
        return;
    }
    if (std.ascii.eqlIgnoreCase(mode, "sync") or (builtin.os.tag != .macos and builtin.os.tag != .linux)) {
        autoHarvestWarmDirsSync(allocator, io, repo_store, locks_dir, work_path, source_commit_sha, warm_dirs, global_max_mb, backend);
        return;
    }
    if (!hasAnyUnlockedPresentWarmDir(allocator, io, locks_dir, work_path, warm_dirs)) return;

    const self_exe = git_shim.resolveCanonSelfExe(allocator, io) catch return;
    defer allocator.free(self_exe);
    const exe_z = allocator.dupeZ(u8, self_exe) catch return;
    defer allocator.free(exe_z);
    const cmd_z = allocator.dupeZ(u8, "__warm-harvest") catch return;
    defer allocator.free(cmd_z);
    const store_z = allocator.dupeZ(u8, repo_store) catch return;
    defer allocator.free(store_z);
    const locks_z = allocator.dupeZ(u8, locks_dir) catch return;
    defer allocator.free(locks_z);
    const work_z = allocator.dupeZ(u8, work_path) catch return;
    defer allocator.free(work_z);
    const sha_z = allocator.dupeZ(u8, source_commit_sha orelse "") catch return;
    defer allocator.free(sha_z);
    const max_mb_z = std.fmt.allocPrintSentinel(allocator, "{d}", .{global_max_mb}, 0) catch return;
    defer allocator.free(max_mb_z);
    const wds_json = std.json.Stringify.valueAlloc(allocator, warm_dirs, .{}) catch return;
    defer allocator.free(wds_json);
    const wds_z = allocator.dupeZ(u8, wds_json) catch return;
    defer allocator.free(wds_z);

    var argv_ptrs: [8:null]?[*:0]const u8 = .{
        exe_z.ptr,
        cmd_z.ptr,
        store_z.ptr,
        locks_z.ptr,
        work_z.ptr,
        sha_z.ptr,
        max_mb_z.ptr,
        wds_z.ptr,
    };

    const keep_keys = [_][]const u8{ "PATH", "HOME", "METAFS_HOME", "TMPDIR" };
    var env_strs: [keep_keys.len]?[:0]u8 = .{ null, null, null, null };
    defer for (env_strs) |es| if (es) |s| allocator.free(s);
    var env_n: usize = 0;
    for (keep_keys, 0..) |k, idx| {
        if (environ_map.get(k)) |v| {
            if (std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ k, v }, 0) catch null) |pz| {
                env_strs[idx] = pz;
                env_n += 1;
            }
        }
    }
    const env_ptrs = allocator.allocSentinel(?[*:0]const u8, env_n, null) catch return;
    defer allocator.free(env_ptrs);
    var write_i: usize = 0;
    for (env_strs) |es| if (es) |pz| {
        env_ptrs[write_i] = pz.ptr;
        write_i += 1;
    };

    const pid1 = std.c.fork();
    if (pid1 < 0) return;
    if (pid1 == 0) {
        _ = setsid();
        _ = std.c.chdir("/");
        const null_flags: std.c.O = .{ .ACCMODE = .RDWR };
        const devnull = std.c.open("/dev/null", null_flags);
        if (devnull >= 0) {
            _ = std.c.dup2(devnull, 0);
            _ = std.c.dup2(devnull, 1);
            _ = std.c.dup2(devnull, 2);
            if (devnull > 2) _ = std.c.close(devnull);
        }
        closeInheritedFdsFrom3();
        const pid2 = std.c.fork();
        if (pid2 != 0) std.c._exit(0);
        _ = std.c.execve(exe_z.ptr, &argv_ptrs, env_ptrs.ptr);
        std.c._exit(0);
    }
    var st: c_int = 0;
    while (true) {
        const w = waitpid(pid1, &st, 0);
        if (w < 0 and std.c.errno(w) == .INTR) continue;
        break;
    }
}

pub fn runInternalWarmHarvest(allocator: std.mem.Allocator, io: Io, harvest_args: []const [:0]const u8) void {
    if (harvest_args.len != 6) return;
    const repo_store: []const u8 = harvest_args[0];
    const locks_dir: []const u8 = harvest_args[1];
    const work_path: []const u8 = harvest_args[2];
    const sha_raw: []const u8 = harvest_args[3];
    const max_mb = std.fmt.parseInt(u64, harvest_args[4], 10) catch return;
    const wds_raw: []const u8 = harvest_args[5];
    if (!Dir.path.isAbsolute(repo_store) or !Dir.path.isAbsolute(locks_dir) or !Dir.path.isAbsolute(work_path)) return;

    var parsed = std.json.parseFromSlice([]const core.WarmDirConfig, allocator, wds_raw, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return;
    defer parsed.deinit();

    const sha_opt: ?[]const u8 = if (sha_raw.len > 0) sha_raw else null;
    autoHarvestWarmDirsSync(allocator, io, repo_store, locks_dir, work_path, sha_opt, parsed.value, max_mb, cow.nativeBackend());
}

fn finishWarmHarvestAndEmit(
    env: commands.ExecEnv,
    ctx: *commands.RepoCtx,
    target_label: []const u8,
    work_dir: []const u8,
    source_commit_sha: ?[]const u8,
    cfg: *const core.MetafsConfig,
    dir_names: []const []const u8,
    res: exec_env.ExecOutcome,
    backend: cow.CowBackend,
) core.ExitCode {
    const a = env.allocator;
    if (res.exit_code != 0) return @enumFromInt(res.exit_code);
    const interrupted = res.term_signal != null or res.forwarded_signal != null or res.lease_retained;
    var warm_warnings: std.ArrayList([]const u8) = .empty;
    defer warm_warnings.deinit(a);
    if (interrupted) {
        warm_warnings.append(a, "skipped warm_dirs harvest because command was interrupted by signal or left background processes alive") catch {};
    }

    var harvested: std.ArrayList([]const u8) = .empty;
    defer harvested.deinit(a);
    if (!interrupted) {
        for (cfg.warm_dirs) |wd| {
            const did = harvestOneWarmDir(a, env.io, ctx.repo_store, ctx.locks_dir, work_dir, source_commit_sha, wd, cfg.build.warm_max_mb, backend, true) catch false;
            if (did) harvested.append(a, core.normalizeConfigRelPath(wd.path)) catch {};
        }
    }

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, "sys warm", null, false, .{
            .target = target_label,
            .warm_dirs = dir_names,
            .harvested = harvested.items,
        }, .{}, warm_warnings.items);
    }
    for (warm_warnings.items) |w| env.stderr.print("warning: {s}\n", .{w}) catch {};
    env.stdout.print("warmed {d}/{d} dir(s) from {s}\n", .{ harvested.items.len, dir_names.len, target_label }) catch {};
    return .ok;
}

pub fn cmdWarm(env: commands.ExecEnv, args: args_mod.WarmArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys warm";

    var ctx = switch (commands.openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const from_raw: []const u8 = args.from orelse "host";
    const use_host = std.mem.eql(u8, from_raw, "host");

    var ws_opt: ?store.WorkspaceRecord = null;
    defer if (ws_opt) |*w| w.deinit(a);
    if (!use_host) {
        var ws = switch (commands.resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, from_raw)) {
            .ok => |w| w,
            .exit_code => |code| return code,
        };
        if (ws.state != .ready) {
            defer ws.deinit(a);
            return commands.emitWorkspaceNotReadyError(a, env, t_cmd, env.dry_run, "workspace", ws.name, ws.state);
        }
        ws_opt = ws;
    }

    var cfg_parsed = exec_env.loadMetafsConfig(a, env.io, ctx.repo.host_root_path, null) catch |err| switch (err) {
        error.LegacyAdaptersRemoved => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "CONFIG_V1_ADAPTERS_REMOVED", "adapters were removed in v2.0.0; declare warm_dirs / exclude_dirs instead", false, "update .metafs.json to version 2 with warm_dirs"),
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json / .metafs/config.json configuration", false, "fix syntax or validation errors in .metafs.json"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to load .metafs.json / .metafs/config.json", false, ""),
    };
    defer if (cfg_parsed) |*pc| pc.deinit();

    const default_cfg: core.MetafsConfig = .{};
    const cfg: *const core.MetafsConfig = if (cfg_parsed) |*pc| &pc.value else &default_cfg;
    if (cfg.warm_dirs.len == 0) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "NO_WARM_DIRS_CONFIGURED", "no warm_dirs declared in .metafs.json or .metafs/config.json", false, "add \"warm_dirs\": [{ \"path\": \"<dir>\" }] to .metafs.json or .metafs/config.json");
    }

    var dir_names = a.alloc([]const u8, cfg.warm_dirs.len) catch return .general_error;
    defer a.free(dir_names);
    for (cfg.warm_dirs, 0..) |wd, i| dir_names[i] = core.normalizeConfigRelPath(wd.path);

    if (env.dry_run) {
        var effects: core.EffectsBuilder = .empty;
        defer effects.deinit(a);
        if (env.json) return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{ .target = from_raw, .warm_dirs = dir_names, .command = args.cmd }, effects.build(), &.{});
        env.stdout.print("dry-run sys warm [{s}]: {d} warm_dir(s)\n", .{ from_raw, dir_names.len }) catch {};
        return .ok;
    }

    const backend = cow.nativeBackend();
    if (ws_opt) |*ws| {
        const res = exec_env.runCommandInWorkspace(env, &ctx, ws, .{
            .jobs = args.jobs,
            .no_slot = args.no_slot,
            .locks = args.locks,
            .slot_wait_timeout_s = args.lock_wait_timeout_s,
            .lock_wait_timeout_s = args.lock_wait_timeout_s,
            .git_shim_override = .readonly,
            .redirect_stdout_to_stderr = env.json,
            .cmd = args.cmd,
            .t_cmd = t_cmd,
        });
        return finishWarmHarvestAndEmit(env, &ctx, from_raw, ws.work_path, if (ws.cursor_commit_sha.len > 0) ws.cursor_commit_sha else null, cfg, dir_names, res, backend);
    }

    const warm_parent = Dir.path.join(a, &.{ ctx.repo_store, "warm" }) catch return .general_error;
    defer a.free(warm_parent);
    Dir.cwd().createDirPath(env.io, warm_parent) catch return .general_error;
    const canon_warm_parent = commands.realPathOwned(a, env.io, warm_parent) catch return .general_error;
    defer a.free(canon_warm_parent);

    const stage_name = std.fmt.allocPrint(a, ".tmp-stage-{d}-{d}", .{ std.c.getpid(), seed_tmp_counter.fetchAdd(1, .monotonic) }) catch return .general_error;
    defer a.free(stage_name);
    const stage_root = Dir.path.join(a, &.{ canon_warm_parent, stage_name }) catch return .general_error;
    defer a.free(stage_root);
    Dir.cwd().createDirPath(env.io, stage_root) catch return .general_error;
    defer cow.removeSubtree(canon_warm_parent, stage_name) catch {};
    const stage_work = Dir.path.join(a, &.{ stage_root, "work" }) catch return .general_error;
    defer a.free(stage_work);

    const default_excludes = exec_env.decodeStringListJson(a, ctx.repo.default_excludes_json) catch return .general_error;
    defer exec_env.freeStringList(a, default_excludes);
    var rules: std.ArrayList(core.PolicyRule) = .empty;
    defer rules.deinit(a);
    for (default_excludes) |ex| {
        const n = core.normalizeConfigRelPath(ex);
        if (n.len > 0) rules.append(a, .{ .rel_pattern = n, .policy = .ephemeral, .source_rule = "repo:default_exclude" }) catch return .general_error;
    }
    for (cfg.exclude_dirs) |ex| {
        const n = core.normalizeConfigRelPath(ex);
        if (n.len > 0) rules.append(a, .{ .rel_pattern = n, .policy = .ephemeral, .source_rule = "config:exclude_dirs" }) catch return .general_error;
    }
    for (cfg.paths.ephemeral_exclude) |ex| {
        const n = core.normalizeConfigRelPath(ex);
        if (n.len > 0) rules.append(a, .{ .rel_pattern = n, .policy = .ephemeral, .source_rule = "config:ephemeral_exclude" }) catch return .general_error;
    }
    for (cfg.warm_dirs) |wd| {
        const n = core.normalizeConfigRelPath(wd.path);
        if (n.len > 0) rules.append(a, .{ .rel_pattern = n, .policy = .ephemeral, .source_rule = "config:warm_dirs" }) catch return .general_error;
    }
    const clone_pol: core.CompiledPolicy = .{ .rules = rules.items };
    _ = backend.cloneTree(a, ctx.repo.host_root_path, stage_work, &clone_pol) catch
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to clone host tree for warm staging", false, "");

    lazySeedWarmDirs(a, env.io, ctx.repo_store, stage_work, cfg.warm_dirs, backend);

    const head_sha_opt = git.readHeadSha(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, env.environ_map) catch
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to read host HEAD for warm staging", false, "verify host repository HEAD is readable");
    var stage_ro_gitdir: ?[]u8 = null;
    defer if (stage_ro_gitdir) |p| a.free(p);
    var stage_index: ?[]u8 = null;
    defer if (stage_index) |p| a.free(p);
    if (head_sha_opt) |*head_sha| {
        const common_git_dir = git.resolveCommonGitDir(a, env.io, ctx.repo.git_dir_path, env.environ_map) catch
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "failed to resolve common git dir for host warm staging ro-gitdir", false, "run `metafs sys doctor`");
        defer a.free(common_git_dir);
        switch (git_shim.ensureRoGitDir(a, env.io, stage_root, head_sha[0..], common_git_dir)) {
            .ok => |canon_ro| stage_ro_gitdir = canon_ro,
            .stale, .unavailable => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "ro-gitdir unavailable for host warm staging (fail closed; never falls back to host .git)", false, "run `metafs sys doctor`"),
        }
        const host_index = Dir.path.join(a, &.{ ctx.repo.git_dir_path, "index" }) catch return .general_error;
        defer a.free(host_index);
        stage_index = Dir.path.join(a, &.{ stage_root, "index" }) catch return .general_error;
        if (Dir.cwd().statFile(env.io, host_index, .{ .follow_symlinks = false })) |st| {
            if (st.kind != .file) return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "host git index is not a regular file (refusing symlink/non-file for warm staging)", false, "");
            cow.cloneFilePreserveMtime(host_index, stage_index.?) catch
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to clone host git index for warm staging", false, "");
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to inspect host git index for warm staging", false, ""),
        }
    }

    const res = exec_env.runCommandInStagingDir(env, &ctx, stage_work, cfg, .{
        .jobs = args.jobs,
        .no_slot = args.no_slot,
        .locks = args.locks,
        .slot_wait_timeout_s = args.lock_wait_timeout_s,
        .lock_wait_timeout_s = args.lock_wait_timeout_s,
        .redirect_stdout_to_stderr = env.json,
        .ro_gitdir = stage_ro_gitdir,
        .index_path = stage_index,
        .cmd = args.cmd,
        .t_cmd = t_cmd,
    });
    return finishWarmHarvestAndEmit(env, &ctx, "host", stage_work, if (head_sha_opt) |*s| s[0..] else null, cfg, dir_names, res, backend);
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "warmDirSlug is deterministic and path-safe" {
    const gpa = std.testing.allocator;
    const s1 = try warmDirSlug(gpa, ".zig-cache");
    defer gpa.free(s1);
    const s2 = try warmDirSlug(gpa, "./.zig-cache/");
    defer gpa.free(s2);
    const s3 = try warmDirSlug(gpa, "apps/tui/target");
    defer gpa.free(s3);
    try std.testing.expectEqualStrings(s1, s2);
    try std.testing.expect(!std.mem.eql(u8, s1, s3));
    try std.testing.expect(std.mem.startsWith(u8, s1, "zig-cache-"));
    try std.testing.expect(std.mem.startsWith(u8, s3, "apps-tui-target-"));
}

test "pruneDirToBudget uses regular-file LRU without directory atime poisoning and evictWarmDirBucketsToBudget respects keep_slug" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const cache_dir = try Dir.path.join(gpa, &.{ root, "cache" });
    defer gpa.free(cache_dir);
    const sub_old = try Dir.path.join(gpa, &.{ cache_dir, "old_sub" });
    defer gpa.free(sub_old);
    const sub_new = try Dir.path.join(gpa, &.{ cache_dir, "new_sub" });
    defer gpa.free(sub_new);
    try Dir.cwd().createDirPath(io, sub_old);
    try Dir.cwd().createDirPath(io, sub_new);

    const old_f = try Dir.path.join(gpa, &.{ sub_old, "old.bin" });
    defer gpa.free(old_f);
    const new_f = try Dir.path.join(gpa, &.{ sub_new, "new.bin" });
    defer gpa.free(new_f);
    const blob = [_]u8{'x'} ** 1024;
    try Dir.cwd().writeFile(io, .{ .sub_path = old_f, .data = &blob });
    try Dir.cwd().writeFile(io, .{ .sub_path = new_f, .data = &blob });

    try Dir.cwd().setTimestamps(io, old_f, .{ .access_timestamp = .{ .new = .fromNanoseconds(1_000_000_000) }, .modify_timestamp = .{ .new = .fromNanoseconds(1_000_000_000) } });
    try Dir.cwd().setTimestamps(io, new_f, .{ .access_timestamp = .{ .new = .fromNanoseconds(9_000_000_000) }, .modify_timestamp = .{ .new = .fromNanoseconds(9_000_000_000) } });

    const remaining = try pruneDirToBudget(gpa, io, cache_dir, 1500);
    try std.testing.expectEqual(@as(u64, 1024), remaining);
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, old_f, .{}));
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, sub_old, .{}));
    _ = try Dir.cwd().statFile(io, new_f, .{});

    const buckets = try Dir.path.join(gpa, &.{ root, "buckets" });
    defer gpa.free(buckets);
    const b1 = try Dir.path.join(gpa, &.{ buckets, "b1", "data" });
    defer gpa.free(b1);
    const b2 = try Dir.path.join(gpa, &.{ buckets, "b2", "data" });
    defer gpa.free(b2);
    try Dir.cwd().createDirPath(io, b1);
    try Dir.cwd().createDirPath(io, b2);
    const m1 = try Dir.path.join(gpa, &.{ buckets, "b1", "manifest.json" });
    defer gpa.free(m1);
    const m2 = try Dir.path.join(gpa, &.{ buckets, "b2", "manifest.json" });
    defer gpa.free(m2);
    try Dir.cwd().writeFile(io, .{ .sub_path = m1, .data = "{\"schema_version\":4,\"path\":\"a\",\"size_bytes\":1000,\"updated_at_ms\":10}" });
    try Dir.cwd().writeFile(io, .{ .sub_path = m2, .data = "{\"schema_version\":4,\"path\":\"b\",\"size_bytes\":1000,\"updated_at_ms\":20}" });

    try evictWarmDirBucketsToBudget(gpa, io, buckets, null, 1200, "b1");
    const b1_root = try Dir.path.join(gpa, &.{ buckets, "b1" });
    defer gpa.free(b1_root);
    const b2_root = try Dir.path.join(gpa, &.{ buckets, "b2" });
    defer gpa.free(b2_root);
    _ = try Dir.cwd().statFile(io, b1_root, .{});
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, b2_root, .{}));
}

test "warm_dirs lifecycle: harvest -> seed on create -> lazy seed -> skip unchanged" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const repo_store = try Dir.path.join(gpa, &.{ root, "store" });
    defer gpa.free(repo_store);
    const locks_dir = try Dir.path.join(gpa, &.{ repo_store, "locks" });
    defer gpa.free(locks_dir);
    const ws1 = try Dir.path.join(gpa, &.{ root, "ws1" });
    defer gpa.free(ws1);
    const ws2 = try Dir.path.join(gpa, &.{ root, "ws2" });
    defer gpa.free(ws2);
    try Dir.cwd().createDirPath(io, locks_dir);
    try Dir.cwd().createDirPath(io, ws1);
    try Dir.cwd().createDirPath(io, ws2);

    const wds = [_]core.WarmDirConfig{.{ .path = "target", .exclude = &.{"debug/incremental"} }};

    const inc_dir = try Dir.path.join(gpa, &.{ ws1, "target", "debug", "incremental" });
    defer gpa.free(inc_dir);
    try Dir.cwd().createDirPath(io, inc_dir);
    const kept_f = try Dir.path.join(gpa, &.{ ws1, "target", "debug", "libfoo.rlib" });
    defer gpa.free(kept_f);
    const dropped_f = try Dir.path.join(gpa, &.{ inc_dir, "lock" });
    defer gpa.free(dropped_f);
    try Dir.cwd().writeFile(io, .{ .sub_path = kept_f, .data = "rlib-bytes" });
    try Dir.cwd().writeFile(io, .{ .sub_path = dropped_f, .data = "inc" });

    const backend = cow.nativeBackend();
    autoHarvestWarmDirsSync(gpa, io, repo_store, locks_dir, ws1, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", &wds, 1024, backend);

    // Unchanged source (even with excluded files modified) skips redundant cloneTree via manifest fingerprint.
    try Dir.cwd().writeFile(io, .{ .sub_path = dropped_f, .data = "inc-mutated" });
    try std.testing.expect(!(try harvestOneWarmDir(gpa, io, repo_store, locks_dir, ws1, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", wds[0], 1024, backend, false)));

    // Metadata-fingerprint sensitivity & explicit non-content-digest boundary:
    // (a) Adding a non-max-mtime file changes `(file_count, size_bytes, meta_hash)` and re-harvests.
    const kept_f2 = try Dir.path.join(gpa, &.{ ws1, "target", "debug", "older.rlib" });
    defer gpa.free(kept_f2);
    try Dir.cwd().writeFile(io, .{ .sub_path = kept_f2, .data = "good" });
    try Dir.cwd().setTimestamps(io, kept_f2, .{ .access_timestamp = .{ .new = .fromNanoseconds(1_000_000_000) }, .modify_timestamp = .{ .new = .fromNanoseconds(1_000_000_000) } });
    try std.testing.expect(try harvestOneWarmDir(gpa, io, repo_store, locks_dir, ws1, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", wds[0], 1024, backend, false));
    try std.testing.expect(!(try harvestOneWarmDir(gpa, io, repo_store, locks_dir, ws1, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", wds[0], 1024, backend, false)));

    // (b) Renaming a non-max-mtime file (preserving identical `file_count`, `size_bytes`, and `max_mtime_ns`)
    //     changes `meta_hash` and triggers re-harvest.
    const kept_f2_ren = try Dir.path.join(gpa, &.{ ws1, "target", "debug", "older_ren.rlib" });
    defer gpa.free(kept_f2_ren);
    try Dir.rename(Dir.cwd(), kept_f2, Dir.cwd(), kept_f2_ren, io);
    try std.testing.expect(try harvestOneWarmDir(gpa, io, repo_store, locks_dir, ws1, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", wds[0], 1024, backend, false));

    // (c) In-place content overwrite (`"good"` -> `"evil"`) with preserved `(path, size, mtime_ns)`
    //     intentionally DOES NOT re-harvest: `meta_hash` is a stat-only VFS metadata fingerprint
    //     (0 file bytes read) because `WarmDir` is a disposable performance hint, never artifact truth.
    try Dir.cwd().writeFile(io, .{ .sub_path = kept_f2_ren, .data = "evil" });
    try Dir.cwd().setTimestamps(io, kept_f2_ren, .{ .access_timestamp = .{ .new = .fromNanoseconds(1_000_000_000) }, .modify_timestamp = .{ .new = .fromNanoseconds(1_000_000_000) } });
    try std.testing.expect(!(try harvestOneWarmDir(gpa, io, repo_store, locks_dir, ws1, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", wds[0], 1024, backend, false)));

    var owned_strs: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_strs.items) |s| gpa.free(s);
        owned_strs.deinit(gpa);
    }
    const seeded = try probeAndSeedWarmDirs(gpa, io, repo_store, ws2, &wds, backend, false, &.{}, null, &owned_strs);
    defer gpa.free(seeded);
    try std.testing.expectEqualStrings("hit", seeded[0].status);

    const ws2_kept = try Dir.path.join(gpa, &.{ ws2, "target", "debug", "libfoo.rlib" });
    defer gpa.free(ws2_kept);
    const ws2_inc = try Dir.path.join(gpa, &.{ ws2, "target", "debug", "incremental" });
    defer gpa.free(ws2_inc);
    _ = try Dir.cwd().statFile(io, ws2_kept, .{});
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, ws2_inc, .{}));

    var rep_skip = lazySeedWarmDirsWithReport(gpa, io, repo_store, ws2, &wds, backend);
    defer rep_skip.deinit(gpa);
    try std.testing.expectEqualStrings("skipped", rep_skip.items[0].status);
}

test "warm_dirs symlink containment, extractEmbeddedPid, and zero-cap pruneDirToBudget" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqual(@as(?i64, 12345), extractEmbeddedPid(".tmp-stage-12345-0"));
    try std.testing.expectEqual(@as(?i64, 42), extractEmbeddedPid(".tmp-zig-cache-abc-42-9"));
    try std.testing.expectEqual(@as(?i64, 77), extractEmbeddedPid("target.metafs-seed.77.1"));
    try std.testing.expect(extractEmbeddedPid(".tmp-stage-0-1") == null);
    try std.testing.expect(extractEmbeddedPid("normal_dir") == null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const work = try Dir.path.join(gpa, &.{ root, "work" });
    defer gpa.free(work);
    const outside = try Dir.path.join(gpa, &.{ root, "outside" });
    defer gpa.free(outside);
    try Dir.cwd().createDirPath(io, work);
    try Dir.cwd().createDirPath(io, outside);

    const sym_parent = try Dir.path.join(gpa, &.{ work, "apps" });
    defer gpa.free(sym_parent);
    try Dir.cwd().symLink(io, outside, sym_parent, .{});
    try std.testing.expectError(error.SymlinkEscape, resolveContainedWorkTarget(gpa, io, work, "apps/tui/target", true));

    const f_out = try Dir.path.join(gpa, &.{ outside, "a.bin" });
    defer gpa.free(f_out);
    try Dir.cwd().writeFile(io, .{ .sub_path = f_out, .data = "12345" });
    try std.testing.expectEqual(@as(u64, 5), try pruneDirToBudget(gpa, io, outside, 0));
}
