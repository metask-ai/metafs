//! Language-agnostic declarative `warm_dirs` cache engine (MetaFS v2.0.0).
//! Stores CoW warm snapshots under `<repo_store>/warm/dirs/<slug>/{data, manifest.json}`:
//!   - Seed on `create` (`probeAndSeedWarmDirs`, dry-run parity)
//!   - Atomic lazy CoW seed before pooled `exec` (`lazySeedWarmDirs`)
//!   - Non-blocking auto-harvest after pooled `exec` exit 0 (`autoHarvestWarmDirs`)
//!   - Simplified `metafs sys warm [<ws>|--from host|<ws>] ... -- <cmd...>`
//! Uses regular-file timestamps ONLY (never directory `atime`, which Linux `relatime` bumps on `readdir()`).

const std = @import("std");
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
const zig_shim = @import("zig_shim.zig");

const Io = std.Io;
const Dir = Io.Dir;
const Sha256 = std.crypto.hash.sha2.Sha256;

const mib_bytes: u64 = 1024 * 1024;
const warm_manifest_schema: u32 = 4;
const max_warm_walk_depth: usize = 128;

var seed_tmp_counter: std.atomic.Value(u64) = .init(0);

fn parseStrictPositiveI64(raw: []const u8) ?i64 {
    if (raw.len == 0) return null;
    for (raw) |ch| {
        if (ch < '0' or ch > '9') return null;
    }
    const v = std.fmt.parseInt(i64, raw, 10) catch return null;
    return if (v > 0) v else null;
}

fn parseStrictNonNegU64(raw: []const u8) bool {
    if (raw.len == 0) return false;
    for (raw) |ch| {
        if (ch < '0' or ch > '9') return false;
    }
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

    pub fn eql(self: WarmDirFingerprint, other: WarmDirFingerprint) bool {
        return self.exists == other.exists and
            self.file_count == other.file_count and
            self.size_bytes == other.size_bytes and
            self.max_file_mtime_ns == other.max_file_mtime_ns;
    }
};

/// Returns deterministic `<sanitized_prefix>-<sha256_hex_12>` slug for a normalized relative path.
pub fn warmDirSlug(allocator: std.mem.Allocator, raw_path: []const u8) ![]u8 {
    const norm = core.normalizeConfigRelPath(raw_path);
    var hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(norm, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);

    var prefix: std.ArrayList(u8) = .empty;
    defer prefix.deinit(allocator);
    for (norm) |ch| {
        if (prefix.items.len >= 32) break;
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9');
        if (ok) {
            try prefix.append(allocator, std.ascii.toLower(ch));
        } else if (prefix.items.len > 0 and prefix.items[prefix.items.len - 1] != '-') {
            try prefix.append(allocator, '-');
        }
    }
    while (prefix.items.len > 0 and prefix.items[prefix.items.len - 1] == '-') {
        _ = prefix.pop();
    }
    const label: []const u8 = if (prefix.items.len > 0) prefix.items else "dir";
    return std.fmt.allocPrint(allocator, "{s}-{s}", .{ label, hex[0..12] });
}

pub fn warmDirLockName(allocator: std.mem.Allocator, slug: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "warm-dir-{s}", .{slug});
}

pub fn warmDirsRootPath(allocator: std.mem.Allocator, repo_store: []const u8) ![]u8 {
    return Dir.path.join(allocator, &.{ repo_store, "warm", "dirs" });
}

/// Legacy bucket lock helper retained for `cmd_sys.zig:purgeWarmCaches` cleanup.
pub fn warmLockName(bucket: []const u8) []const u8 {
    if (std.mem.eql(u8, bucket, "rust-warm-target")) return "warm-rust-warm-target";
    if (std.mem.eql(u8, bucket, "zig-warm-cache")) return "warm-zig-warm-cache";
    return "warm-dirs";
}

fn statLastUsedNs(st: Io.File.Stat) i96 {
    if (st.atime) |at| return @max(st.mtime.nanoseconds, at.nanoseconds);
    return st.mtime.nanoseconds;
}

/// Walks regular files beneath `root_path` using FD-relative handles (depth-capped, `DT_UNKNOWN`-safe)
/// and records count, total size, and max `mtime`.
/// Never uses directory timestamps, symlinks, or file `atime` so reads never trigger spurious re-harvests.
pub fn snapshotWarmDirStats(
    allocator: std.mem.Allocator,
    io: Io,
    root_path: []const u8,
) WarmDirFingerprint {
    var out: WarmDirFingerprint = .{};
    var root_dir = Dir.cwd().openDir(io, root_path, .{ .iterate = true, .follow_symlinks = false }) catch return out;
    defer root_dir.close(io);
    out.exists = true;

    const Frame = struct {
        dir: Dir,
        owned: bool,
        iter: Dir.Iterator,
        depth: usize,
    };
    var stack: std.ArrayList(Frame) = .empty;
    defer {
        for (stack.items) |*f| {
            if (f.owned) f.dir.close(io);
        }
        stack.deinit(allocator);
    }
    stack.append(allocator, .{
        .dir = root_dir,
        .owned = false,
        .iter = root_dir.iterate(),
        .depth = 0,
    }) catch return out;

    while (stack.items.len > 0) {
        const idx = stack.items.len - 1;
        const entry_opt = stack.items[idx].iter.next(io) catch {
            var popped = stack.pop().?;
            if (popped.owned) popped.dir.close(io);
            continue;
        };
        const entry = entry_opt orelse {
            var popped = stack.pop().?;
            if (popped.owned) popped.dir.close(io);
            continue;
        };
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;

        const parent_dir = stack.items[idx].dir;
        const cur_depth = stack.items[idx].depth;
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
            const child_dir = parent_dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
            stack.append(allocator, .{
                .dir = child_dir,
                .owned = true,
                .iter = child_dir.iterate(),
                .depth = cur_depth + 1,
            }) catch {
                var cd = child_dir;
                cd.close(io);
                continue;
            };
        } else if (kind == .file) {
            const st = st_opt orelse (parent_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue);
            if (st.kind != .file) continue;
            out.file_count +|= 1;
            out.size_bytes +|= st.size;
            if (out.file_count == 1 or st.mtime.nanoseconds > out.max_file_mtime_ns) {
                out.max_file_mtime_ns = st.mtime.nanoseconds;
            }
        }
    }
    return out;
}

const FileLruEntry = struct {
    rel_path: []u8,
    last_used_ns: i96,
    size_bytes: u64,
};

fn fileLruLessThan(_: void, a_item: FileLruEntry, b_item: FileLruEntry) bool {
    if (a_item.last_used_ns != b_item.last_used_ns) return a_item.last_used_ns < b_item.last_used_ns;
    return std.mem.order(u8, a_item.rel_path, b_item.rel_path) == .lt;
}

fn freeFileLruEntries(allocator: std.mem.Allocator, list: *std.ArrayList(FileLruEntry)) void {
    for (list.items) |it| allocator.free(it.rel_path);
    list.deinit(allocator);
}

/// Evicts oldest regular files (using file `max(mtime, atime)` — NEVER directory `atime`)
/// until `root_dir` is `<= 75%` of `max_bytes`, then prunes empty subdirectories.
/// Uses zero-alloc `snapshotWarmDirStats` fast path when `max_bytes == 0`.
pub fn pruneDirToBudget(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: []const u8,
    max_bytes: u64,
) !u64 {
    if (max_bytes == 0) {
        return snapshotWarmDirStats(allocator, io, root_dir).size_bytes;
    }

    var root_handle = Dir.cwd().openDir(io, root_dir, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return 0,
        else => return err,
    };
    defer root_handle.close(io);

    var files: std.ArrayList(FileLruEntry) = .empty;
    defer freeFileLruEntries(allocator, &files);
    var all_dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (all_dirs.items) |p| allocator.free(p);
        all_dirs.deinit(allocator);
    }

    const Frame = struct {
        dir: Dir,
        owned: bool,
        rel: []u8,
        iter: Dir.Iterator,
        depth: usize,
    };
    var total: u64 = 0;
    var stack: std.ArrayList(Frame) = .empty;
    defer {
        for (stack.items) |*f| {
            if (f.owned) f.dir.close(io);
            allocator.free(f.rel);
        }
        stack.deinit(allocator);
    }
    try stack.append(allocator, .{
        .dir = root_handle,
        .owned = false,
        .rel = try allocator.dupe(u8, ""),
        .iter = root_handle.iterate(),
        .depth = 0,
    });

    while (stack.items.len > 0) {
        const idx = stack.items.len - 1;
        const entry_opt = stack.items[idx].iter.next(io) catch {
            var popped = stack.pop().?;
            if (popped.owned) popped.dir.close(io);
            allocator.free(popped.rel);
            continue;
        };
        const entry = entry_opt orelse {
            var popped = stack.pop().?;
            if (popped.owned) popped.dir.close(io);
            allocator.free(popped.rel);
            continue;
        };
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;

        const parent_dir = stack.items[idx].dir;
        const cur_depth = stack.items[idx].depth;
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
            const rel_child = if (stack.items[idx].rel.len == 0)
                try allocator.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(allocator, "{s}/{s}", .{ stack.items[idx].rel, entry.name });
            errdefer allocator.free(rel_child);
            const child_dir = parent_dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch {
                allocator.free(rel_child);
                continue;
            };
            var child_owned_by_stack = false;
            errdefer if (!child_owned_by_stack) {
                var cd = child_dir;
                cd.close(io);
            };
            try all_dirs.append(allocator, try allocator.dupe(u8, rel_child));
            try stack.append(allocator, .{
                .dir = child_dir,
                .owned = true,
                .rel = rel_child,
                .iter = child_dir.iterate(),
                .depth = cur_depth + 1,
            });
            child_owned_by_stack = true;
        } else if (kind == .file) {
            const st = st_opt orelse (parent_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue);
            if (st.kind != .file) continue;
            const rel_child = if (stack.items[idx].rel.len == 0)
                try allocator.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(allocator, "{s}/{s}", .{ stack.items[idx].rel, entry.name });
            errdefer allocator.free(rel_child);
            total +|= st.size;
            try files.append(allocator, .{
                .rel_path = rel_child,
                .last_used_ns = statLastUsedNs(st),
                .size_bytes = st.size,
            });
        }
    }

    if (total <= max_bytes) return total;
    const target_bytes = (max_bytes / 4) * 3;

    std.mem.sort(FileLruEntry, files.items, {}, fileLruLessThan);
    for (files.items) |f| {
        if (total <= target_bytes) break;
        const full = Dir.path.join(allocator, &.{ root_dir, f.rel_path }) catch continue;
        defer allocator.free(full);
        Dir.cwd().deleteFile(io, full) catch continue;
        total -|= f.size_bytes;
    }

    // Prune empty subdirectories deepest-first (DFS discovery pushes parents before children).
    var i: usize = all_dirs.items.len;
    while (i > 0) {
        i -= 1;
        const full = Dir.path.join(allocator, &.{ root_dir, all_dirs.items[i] }) catch continue;
        defer allocator.free(full);
        Dir.cwd().deleteDir(io, full) catch {};
    }

    return total;
}

const BucketEntry = struct {
    name: []u8,
    updated_at_ms: i64,
    size_bytes: u64,
};

fn bucketLessThan(_: void, a_item: BucketEntry, b_item: BucketEntry) bool {
    if (a_item.updated_at_ms != b_item.updated_at_ms) return a_item.updated_at_ms < b_item.updated_at_ms;
    return std.mem.order(u8, a_item.name, b_item.name) == .lt;
}

pub fn evictWarmDirBucketsToBudget(
    allocator: std.mem.Allocator,
    io: Io,
    warm_dirs_root: []const u8,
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

        const is_keep = if (keep_slug) |k| std.mem.eql(u8, entry.name, k) else false;
        if (is_keep) continue;

        const nm = allocator.dupe(u8, entry.name) catch continue;
        entries.append(allocator, .{ .name = nm, .updated_at_ms = ts, .size_bytes = sz }) catch {
            allocator.free(nm);
        };
    }

    if (total <= max_bytes) return;
    std.mem.sort(BucketEntry, entries.items, {}, bucketLessThan);
    for (entries.items) |b| {
        if (total <= max_bytes) break;
        cow.removeSubtree(canon_root, b.name) catch continue;
        total -|= b.size_bytes;
    }
}

fn readValidManifest(
    allocator: std.mem.Allocator,
    io: Io,
    bucket_dir: []const u8,
    expected_norm_path: []const u8,
) ?WarmDirManifest {
    const data_dir = Dir.path.join(allocator, &.{ bucket_dir, "data" }) catch return null;
    defer allocator.free(data_dir);
    const dst = Dir.cwd().statFile(io, data_dir, .{ .follow_symlinks = false }) catch return null;
    if (dst.kind != .directory) return null;

    const mpath = Dir.path.join(allocator, &.{ bucket_dir, "manifest.json" }) catch return null;
    defer allocator.free(mpath);
    const mbytes = Dir.cwd().readFileAlloc(io, mpath, allocator, .limited(64 * 1024)) catch return null;
    defer allocator.free(mbytes);

    var parsed = std.json.parseFromSlice(WarmDirManifest, allocator, mbytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return null;
    defer parsed.deinit();

    if (parsed.value.schema_version != warm_manifest_schema) return null;
    if (!std.mem.eql(u8, core.normalizeConfigRelPath(parsed.value.path), expected_norm_path)) return null;

    return .{
        .schema_version = parsed.value.schema_version,
        .path = allocator.dupe(u8, parsed.value.path) catch return null,
        .size_bytes = parsed.value.size_bytes,
        .updated_at_ms = parsed.value.updated_at_ms,
        .source_commit_sha = if (parsed.value.source_commit_sha) |s| (allocator.dupe(u8, s) catch null) else null,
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
    return path.len > canon_root.len and
        path[canon_root.len] == '/' and
        std.mem.startsWith(u8, path, canon_root);
}

/// Resolves `norm_rel` strictly beneath canonical `work_path`, rejecting any symlink
/// ancestor or leaf (fail-closed) and optionally creating missing intermediate dirs safely.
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
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return error.InvalidPath;
        }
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

    return .{
        .canon_parent = canon_parent,
        .leaf = leaf,
        .full_path = full_path,
    };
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

    const pid = std.c.getpid();
    const seq = seed_tmp_counter.fetchAdd(1, .monotonic);
    const tmp_name = try std.fmt.allocPrint(allocator, "{s}.metafs-seed.{d}.{d}", .{ target.leaf, pid, seq });
    defer allocator.free(tmp_name);
    const tmp_path = try Dir.path.join(allocator, &.{ target.canon_parent, tmp_name });
    defer allocator.free(tmp_path);

    var moved = false;
    errdefer if (!moved) {
        cow.removeSubtree(target.canon_parent, tmp_name) catch {};
    };

    const empty_pol: core.CompiledPolicy = .{};
    _ = try backend.cloneTree(allocator, src_data, tmp_path, &empty_pol);

    // Atomic rename: if another process raced and created target first, drop temp dir cleanly.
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
    for (list) |item| {
        if (std.mem.eql(u8, core.normalizeConfigRelPath(item), norm_target)) return true;
    }
    return false;
}

/// Probes and seeds all configured `warm_dirs` during `create` (with `--dry-run` parity).
/// Returned string slices (`path`, `status`, `reason`) are owned via `owned_strs`.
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
    const now_ms: i64 = cmd_ctx.nowMs(io);

    for (warm_dirs, 0..) |wd, i| {
        const norm = core.normalizeConfigRelPath(wd.path);
        const path_owned = try allocator.dupe(u8, norm);
        errdefer allocator.free(path_owned);
        try owned_strs.append(allocator, path_owned);

        if (!dry_run) {
            if (containsNormPath(copied_build_dirs, norm)) {
                out[i] = .{ .path = path_owned, .status = "skipped", .reason = "copy_build_cache" };
                continue;
            }
        } else if (dry_run_copy_src) |copy_src| {
            var src_check_opt: ?ContainedWorkTarget = resolveContainedWorkTarget(allocator, io, copy_src, norm, false) catch null;
            defer if (src_check_opt) |*sc| sc.deinit(allocator);
            if (src_check_opt) |sc| {
                if (Dir.cwd().statFile(io, sc.full_path, .{ .follow_symlinks = false })) |_| {
                    out[i] = .{ .path = path_owned, .status = "skipped", .reason = "copy_build_cache" };
                    continue;
                } else |_| {}
            }
        }

        const slug = try warmDirSlug(allocator, norm);
        defer allocator.free(slug);
        const bucket_dir = try Dir.path.join(allocator, &.{ warm_root, slug });
        defer allocator.free(bucket_dir);

        var man = readValidManifest(allocator, io, bucket_dir, norm) orelse {
            out[i] = .{ .path = path_owned, .status = "miss", .reason = "no_warm_cache" };
            continue;
        };
        defer freeManifest(allocator, &man);

        const age_ms: u64 = if (now_ms > man.updated_at_ms) @intCast(now_ms - man.updated_at_ms) else 0;
        if (dry_run) {
            out[i] = .{
                .path = path_owned,
                .status = "hit",
                .reason = "would_seed_from_warm",
                .size_bytes = man.size_bytes,
                .age_ms = age_ms,
            };
            continue;
        }

        var check_opt: ?ContainedWorkTarget = resolveContainedWorkTarget(allocator, io, work_path, norm, false) catch |err| switch (err) {
            error.SymlinkEscape => {
                out[i] = .{ .path = path_owned, .status = "error", .reason = "symlink_escape" };
                continue;
            },
            error.FileNotFound => null,
            else => {
                out[i] = .{ .path = path_owned, .status = "error", .reason = "stat_failed" };
                continue;
            },
        };
        defer if (check_opt) |*ct| ct.deinit(allocator);
        if (check_opt) |ct| {
            if (Dir.cwd().statFile(io, ct.full_path, .{ .follow_symlinks = false })) |_| {
                out[i] = .{
                    .path = path_owned,
                    .status = "skipped",
                    .reason = "already_present",
                    .size_bytes = man.size_bytes,
                    .age_ms = age_ms,
                };
                continue;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => {
                    out[i] = .{ .path = path_owned, .status = "error", .reason = "stat_failed" };
                    continue;
                },
            }
        }

        const src_data = try Dir.path.join(allocator, &.{ bucket_dir, "data" });
        defer allocator.free(src_data);
        const placed = cloneWarmDataAtomically(allocator, io, backend, src_data, work_path, norm) catch |err| switch (err) {
            error.SymlinkEscape => {
                out[i] = .{ .path = path_owned, .status = "error", .reason = "symlink_escape" };
                continue;
            },
            else => {
                out[i] = .{ .path = path_owned, .status = "error", .reason = "clone_failed" };
                continue;
            },
        };
        out[i] = .{
            .path = path_owned,
            .status = if (placed) "hit" else "skipped",
            .reason = if (placed) "seeded_from_warm" else "already_present",
            .size_bytes = man.size_bytes,
            .age_ms = age_ms,
        };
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

pub fn encodeWarmSeedJson(
    allocator: std.mem.Allocator,
    items: []const WarmDirSeedStatus,
) !?[]u8 {
    if (items.len == 0) return null;
    const outcomes = try allocator.alloc(WarmSeedOutcome, items.len);
    defer allocator.free(outcomes);
    for (items, 0..) |it, idx| {
        outcomes[idx] = .{
            .path = it.path,
            .status = it.status,
            .reason = it.reason,
        };
    }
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
    const items = try probeAndSeedWarmDirs(
        allocator,
        io,
        repo_store,
        work_path,
        warm_dirs,
        backend,
        dry_run,
        copied_build_dirs,
        dry_run_copy_src,
        owned_strs,
    );
    errdefer if (items.len > 0) allocator.free(items);
    const seed_ms: i64 = @max(@as(i64, 0), cmd_ctx.nowMs(io) - t0);
    const seed_json = encodeWarmSeedJson(allocator, items) catch null;
    return .{
        .items = items,
        .seed_ms = seed_ms,
        .seed_json = seed_json,
    };
}

/// Atomically lazy-seeds any absent `warm_dirs` target before pooled `exec` and returns
/// structured seed provenance (`path`, `status`, `reason`), `seed_ms`, and compact `seed_json`.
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
        for (warm_dirs, 0..) |wd, i| {
            out[i] = .{ .path = core.normalizeConfigRelPath(wd.path), .status = "error", .reason = "warm_root_failed" };
        }
        return .{
            .items = out,
            .seed_ms = @max(@as(i64, 0), cmd_ctx.nowMs(io) - t0),
            .seed_json = encodeWarmSeedJson(allocator, out) catch null,
        };
    };
    defer allocator.free(warm_root);
    const now_ms: i64 = cmd_ctx.nowMs(io);

    for (warm_dirs, 0..) |wd, i| {
        const norm = core.normalizeConfigRelPath(wd.path);
        var check_opt: ?ContainedWorkTarget = resolveContainedWorkTarget(allocator, io, work_path, norm, false) catch |err| switch (err) {
            error.SymlinkEscape => {
                out[i] = .{ .path = norm, .status = "error", .reason = "symlink_escape" };
                continue;
            },
            error.FileNotFound => null,
            else => {
                out[i] = .{ .path = norm, .status = "error", .reason = "stat_failed" };
                continue;
            },
        };
        defer if (check_opt) |*ct| ct.deinit(allocator);
        if (check_opt) |ct| {
            if (Dir.cwd().statFile(io, ct.full_path, .{ .follow_symlinks = false })) |_| {
                out[i] = .{ .path = norm, .status = "skipped", .reason = "already_present" };
                continue;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => {
                    out[i] = .{ .path = norm, .status = "error", .reason = "stat_failed" };
                    continue;
                },
            }
        }

        const slug = warmDirSlug(allocator, norm) catch {
            out[i] = .{ .path = norm, .status = "error", .reason = "slug_failed" };
            continue;
        };
        defer allocator.free(slug);
        const bucket_dir = Dir.path.join(allocator, &.{ warm_root, slug }) catch {
            out[i] = .{ .path = norm, .status = "error", .reason = "slug_failed" };
            continue;
        };
        defer allocator.free(bucket_dir);
        var man = readValidManifest(allocator, io, bucket_dir, norm) orelse {
            out[i] = .{ .path = norm, .status = "miss", .reason = "no_warm_cache" };
            continue;
        };
        const age_ms: u64 = if (now_ms > man.updated_at_ms) @intCast(now_ms - man.updated_at_ms) else 0;
        const size_bytes = man.size_bytes;
        freeManifest(allocator, &man);

        const src_data = Dir.path.join(allocator, &.{ bucket_dir, "data" }) catch {
            out[i] = .{ .path = norm, .status = "error", .reason = "clone_failed" };
            continue;
        };
        defer allocator.free(src_data);
        const placed = cloneWarmDataAtomically(allocator, io, backend, src_data, work_path, norm) catch |err| switch (err) {
            error.SymlinkEscape => {
                out[i] = .{ .path = norm, .status = "error", .reason = "symlink_escape" };
                continue;
            },
            else => {
                out[i] = .{ .path = norm, .status = "error", .reason = "clone_failed" };
                continue;
            },
        };
        out[i] = .{
            .path = norm,
            .status = if (placed) "hit" else "skipped",
            .reason = if (placed) "seeded_from_warm" else "already_present",
            .size_bytes = size_bytes,
            .age_ms = age_ms,
        };
    }

    const seed_ms: i64 = @max(@as(i64, 0), cmd_ctx.nowMs(io) - t0);
    return .{
        .items = out,
        .seed_ms = seed_ms,
        .seed_json = encodeWarmSeedJson(allocator, out) catch null,
    };
}

/// Atomically lazy-seeds any absent `warm_dirs` target before pooled `exec`.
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

pub fn captureWarmDirFingerprints(
    allocator: std.mem.Allocator,
    io: Io,
    work_path: []const u8,
    warm_dirs: []const core.WarmDirConfig,
) ![]WarmDirFingerprint {
    if (warm_dirs.len == 0) return &.{};
    const out = try allocator.alloc(WarmDirFingerprint, warm_dirs.len);
    for (warm_dirs, 0..) |wd, i| {
        const norm = core.normalizeConfigRelPath(wd.path);
        var target = resolveContainedWorkTarget(allocator, io, work_path, norm, false) catch {
            out[i] = .{};
            continue;
        };
        defer target.deinit(allocator);
        out[i] = snapshotWarmDirStats(allocator, io, target.full_path);
    }
    return out;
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
    known_src_size_bytes: ?u64,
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

    var lock_guard: store.NodeLock = if (blocking_lock)
        try store.NodeLock.acquire(io, locks_dir, lock_name)
    else
        (store.NodeLock.tryAcquire(io, locks_dir, lock_name) catch return false) orelse return false;
    defer lock_guard.release();

    const warm_root = try warmDirsRootPath(allocator, repo_store);
    defer allocator.free(warm_root);
    try Dir.cwd().createDirPath(io, warm_root);
    const canon_warm_root = try commands.realPathOwned(allocator, io, warm_root);
    defer allocator.free(canon_warm_root);

    const fs_probe = try backend.probeSameFs(src_dir, canon_warm_root);
    if (!fs_probe.same_fs or fs_probe.cow_capability == .copy_fallback) {
        const src_size = known_src_size_bytes orelse snapshotWarmDirStats(allocator, io, src_dir).size_bytes;
        if (src_size > 256 * mib_bytes) return false;
    }

    const pid = std.c.getpid();
    const seq = seed_tmp_counter.fetchAdd(1, .monotonic);
    const tmp_name = try std.fmt.allocPrint(allocator, ".tmp-{s}-{d}-{d}", .{ slug, pid, seq });
    defer allocator.free(tmp_name);
    const tmp_dir = try Dir.path.join(allocator, &.{ canon_warm_root, tmp_name });
    defer allocator.free(tmp_dir);
    try Dir.cwd().createDirPath(io, tmp_dir);

    var promoted = false;
    defer if (!promoted) {
        cow.removeSubtree(canon_warm_root, tmp_name) catch {};
    };

    var rules: std.ArrayList(core.PolicyRule) = .empty;
    defer rules.deinit(allocator);
    for (wd.exclude) |ex| {
        const ex_norm = core.normalizeConfigRelPath(ex);
        if (ex_norm.len == 0) continue;
        try rules.append(allocator, .{
            .rel_pattern = ex_norm,
            .policy = .ephemeral,
            .source_rule = "config:warm_dirs.exclude",
        });
    }
    const pol: core.CompiledPolicy = .{ .rules = rules.items };

    const staged_data = try Dir.path.join(allocator, &.{ tmp_dir, "data" });
    defer allocator.free(staged_data);
    _ = try backend.cloneTree(allocator, src_dir, staged_data, &pol);

    const effective_max_mb: u64 = if (wd.max_mb > 0) wd.max_mb else global_max_mb;
    const max_bytes = std.math.mul(u64, effective_max_mb, mib_bytes) catch std.math.maxInt(u64);
    const final_size: u64 = if (known_src_size_bytes) |ks| blk: {
        if (max_bytes == 0 or ks <= max_bytes) {
            if (wd.exclude.len == 0) break :blk ks;
            break :blk snapshotWarmDirStats(allocator, io, staged_data).size_bytes;
        }
        break :blk try pruneDirToBudget(allocator, io, staged_data, max_bytes);
    } else try pruneDirToBudget(allocator, io, staged_data, max_bytes);

    const manifest: WarmDirManifest = .{
        .schema_version = warm_manifest_schema,
        .path = norm,
        .size_bytes = final_size,
        .updated_at_ms = cmd_ctx.nowMs(io),
        .source_commit_sha = source_commit_sha,
    };
    const mbytes = try std.json.Stringify.valueAlloc(allocator, manifest, .{});
    defer allocator.free(mbytes);
    const mpath = try Dir.path.join(allocator, &.{ tmp_dir, "manifest.json" });
    defer allocator.free(mpath);
    try Dir.cwd().writeFile(io, .{ .sub_path = mpath, .data = mbytes });

    const final_dir = try Dir.path.join(allocator, &.{ canon_warm_root, slug });
    defer allocator.free(final_dir);
    const old_name = try std.fmt.allocPrint(allocator, ".old-{s}-{d}-{d}", .{ slug, pid, seq });
    defer allocator.free(old_name);
    const old_dir = try Dir.path.join(allocator, &.{ canon_warm_root, old_name });
    defer allocator.free(old_dir);

    var had_old = false;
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

    if (had_old) {
        cow.removeSubtree(canon_warm_root, old_name) catch {};
    }

    const global_max_bytes = std.math.mul(u64, global_max_mb, mib_bytes) catch std.math.maxInt(u64);
    evictWarmDirBucketsToBudget(allocator, io, canon_warm_root, global_max_bytes, slug) catch {};
    return true;
}

/// Non-blocking auto-harvest after pooled `exec` exits `0`.
/// Skips unchanged or empty directories so purged caches are never resurrected by unrelated commands.
pub fn autoHarvestWarmDirs(
    allocator: std.mem.Allocator,
    io: Io,
    repo_store: []const u8,
    locks_dir: []const u8,
    work_path: []const u8,
    source_commit_sha: ?[]const u8,
    warm_dirs: []const core.WarmDirConfig,
    pre_stats: []const WarmDirFingerprint,
    global_max_mb: u64,
    backend: cow.CowBackend,
) void {
    if (warm_dirs.len == 0) return;
    for (warm_dirs, 0..) |wd, i| {
        const norm = core.normalizeConfigRelPath(wd.path);
        var target = resolveContainedWorkTarget(allocator, io, work_path, norm, false) catch continue;
        defer target.deinit(allocator);
        const post = snapshotWarmDirStats(allocator, io, target.full_path);
        if (!post.exists or post.file_count == 0) continue;
        if (i < pre_stats.len and post.eql(pre_stats[i])) continue;
        _ = harvestOneWarmDir(allocator, io, repo_store, locks_dir, work_path, source_commit_sha, wd, global_max_mb, backend, false, post.size_bytes) catch {};
    }
}

/// Language-agnostic `metafs sys warm [<ws>|--from host|<ws>] [--jobs N] [--no-slot] [--lock <name>[:count]] [--lock-wait-timeout S] -- <cmd...>`.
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
        return json_mod.emitError(
            env.stdout,
            env.stderr,
            env.json,
            .usage_or_config,
            t_cmd,
            "NO_WARM_DIRS_CONFIGURED",
            "no warm_dirs declared in .metafs.json or .metafs/config.json",
            false,
            "add \"warm_dirs\": [{ \"path\": \"<dir>\" }] to .metafs.json or .metafs/config.json",
        );
    }

    var dir_names = a.alloc([]const u8, cfg.warm_dirs.len) catch return .general_error;
    defer a.free(dir_names);
    for (cfg.warm_dirs, 0..) |wd, i| dir_names[i] = core.normalizeConfigRelPath(wd.path);

    if (env.dry_run) {
        var effects: core.EffectsBuilder = .empty;
        defer effects.deinit(a);
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                .target = from_raw,
                .warm_dirs = dir_names,
                .command = args.cmd,
            }, effects.build(), &.{});
        }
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
                const did = harvestOneWarmDir(
                    a,
                    env.io,
                    ctx.repo_store,
                    ctx.locks_dir,
                    ws.work_path,
                    if (ws.cursor_commit_sha.len > 0) ws.cursor_commit_sha else null,
                    wd,
                    cfg.build.warm_max_mb,
                    backend,
                    true,
                    null,
                ) catch false;
                if (did) harvested.append(a, core.normalizeConfigRelPath(wd.path)) catch {};
            }
        }

        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, false, .{
                .target = from_raw,
                .warm_dirs = dir_names,
                .harvested = harvested.items,
            }, .{}, warm_warnings.items);
        }
        for (warm_warnings.items) |w| env.stderr.print("warning: {s}\n", .{w}) catch {};
        env.stdout.print("warmed {d}/{d} dir(s) from {s}\n", .{ harvested.items.len, dir_names.len, from_raw }) catch {};
        return .ok;
    }

    // Host mode: clone host tree into transient staging under `.metafs/warm/.tmp-stage-*` (never mutates host).
    const warm_parent = Dir.path.join(a, &.{ ctx.repo_store, "warm" }) catch return .general_error;
    defer a.free(warm_parent);
    Dir.cwd().createDirPath(env.io, warm_parent) catch return .general_error;
    const canon_warm_parent = commands.realPathOwned(a, env.io, warm_parent) catch return .general_error;
    defer a.free(canon_warm_parent);

    const pid = std.c.getpid();
    const seq = seed_tmp_counter.fetchAdd(1, .monotonic);
    const stage_name = std.fmt.allocPrint(a, ".tmp-stage-{d}-{d}", .{ pid, seq }) catch return .general_error;
    defer a.free(stage_name);
    const stage_root = Dir.path.join(a, &.{ canon_warm_parent, stage_name }) catch return .general_error;
    defer a.free(stage_root);
    Dir.cwd().createDirPath(env.io, stage_root) catch return .general_error;
    defer cow.removeSubtree(canon_warm_parent, stage_name) catch {};
    const stage_work = Dir.path.join(a, &.{ stage_root, "work" }) catch return .general_error;
    defer a.free(stage_work);

    // Build exclusion policy from repo default_excludes + warm_dirs + exclude_dirs + ephemeral_exclude (never clone `.git`/`.metafs` or stale warm dirs).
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
    _ = backend.cloneTree(a, ctx.repo.host_root_path, stage_work, &clone_pol) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to clone host tree for warm staging", false, "");
    };

    // Pre-seed existing warm dirs into staging for incremental warming.
    lazySeedWarmDirs(a, env.io, ctx.repo_store, stage_work, cfg.warm_dirs, backend);

    const head_sha_opt = git.readHeadSha(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to read host HEAD for warm staging", false, "verify host repository HEAD is readable");
    };
    var stage_ro_gitdir: ?[]u8 = null;
    defer if (stage_ro_gitdir) |p| a.free(p);
    var stage_index: ?[]u8 = null;
    defer if (stage_index) |p| a.free(p);
    if (head_sha_opt) |*head_sha| {
        const common_git_dir = git.resolveCommonGitDir(a, env.io, ctx.repo.git_dir_path, env.environ_map) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "failed to resolve common git dir for host warm staging ro-gitdir", false, "run `metafs sys doctor`");
        };
        defer a.free(common_git_dir);
        switch (git_shim.ensureRoGitDir(a, env.io, stage_root, head_sha[0..], common_git_dir)) {
            .ok => |canon_ro| stage_ro_gitdir = canon_ro,
            .stale, .unavailable => {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "ro-gitdir unavailable for host warm staging (fail closed; never falls back to host .git)", false, "run `metafs sys doctor`");
            },
        }
        const host_index = Dir.path.join(a, &.{ ctx.repo.git_dir_path, "index" }) catch return .general_error;
        defer a.free(host_index);
        stage_index = Dir.path.join(a, &.{ stage_root, "index" }) catch return .general_error;
        if (Dir.cwd().statFile(env.io, host_index, .{ .follow_symlinks = false })) |st| {
            if (st.kind != .file) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "host git index is not a regular file (refusing symlink/non-file for warm staging)", false, "");
            }
            cow.cloneFilePreserveMtime(host_index, stage_index.?) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to clone host git index for warm staging", false, "");
            };
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to inspect host git index for warm staging", false, "");
            },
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
            const did = harvestOneWarmDir(
                a,
                env.io,
                ctx.repo_store,
                ctx.locks_dir,
                stage_work,
                if (head_sha_opt) |*s| s[0..] else null,
                wd,
                cfg.build.warm_max_mb,
                backend,
                true,
                null,
            ) catch false;
            if (did) harvested.append(a, core.normalizeConfigRelPath(wd.path)) catch {};
        }
    }

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, null, false, .{
            .target = "host",
            .warm_dirs = dir_names,
            .harvested = harvested.items,
        }, .{}, warm_warnings.items);
    }
    for (warm_warnings.items) |w| env.stderr.print("warning: {s}\n", .{w}) catch {};
    env.stdout.print("warmed {d}/{d} dir(s) from host\n", .{ harvested.items.len, dir_names.len }) catch {};
    return .ok;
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

    const cache = try Dir.path.join(gpa, &.{ root, "cache" });
    defer gpa.free(cache);
    const dir_a = try Dir.path.join(gpa, &.{ cache, "o", "aaaa" });
    defer gpa.free(dir_a);
    const dir_b = try Dir.path.join(gpa, &.{ cache, "o", "bbbb" });
    defer gpa.free(dir_b);
    try Dir.cwd().createDirPath(io, dir_a);
    io.sleep(Io.Duration.fromMilliseconds(20), .awake) catch {};
    try Dir.cwd().createDirPath(io, dir_b);

    const buf_60 = [_]u8{'x'} ** 60;
    const file_a = try Dir.path.join(gpa, &.{ dir_a, "a.o" });
    defer gpa.free(file_a);
    const file_b = try Dir.path.join(gpa, &.{ dir_b, "b.o" });
    defer gpa.free(file_b);
    try Dir.cwd().writeFile(io, .{ .sub_path = file_b, .data = &buf_60 });
    io.sleep(Io.Duration.fromMilliseconds(25), .awake) catch {};
    try Dir.cwd().writeFile(io, .{ .sub_path = file_a, .data = &buf_60 });

    const after = try pruneDirToBudget(gpa, io, cache, 100);
    try std.testing.expect(after <= 100);
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, file_b, .{}));
    _ = try Dir.cwd().statFile(io, file_a, .{});

    const warm_dirs_root = try Dir.path.join(gpa, &.{ root, "warm", "dirs" });
    defer gpa.free(warm_dirs_root);
    const old_b = try Dir.path.join(gpa, &.{ warm_dirs_root, "old-111" });
    defer gpa.free(old_b);
    const keep_b = try Dir.path.join(gpa, &.{ warm_dirs_root, "keep-222" });
    defer gpa.free(keep_b);
    const tmp_b = try Dir.path.join(gpa, &.{ warm_dirs_root, ".tmp-live" });
    defer gpa.free(tmp_b);
    try Dir.cwd().createDirPath(io, old_b);
    try Dir.cwd().createDirPath(io, keep_b);
    try Dir.cwd().createDirPath(io, tmp_b);
    const mo = try Dir.path.join(gpa, &.{ old_b, "manifest.json" });
    defer gpa.free(mo);
    const mk = try Dir.path.join(gpa, &.{ keep_b, "manifest.json" });
    defer gpa.free(mk);
    try Dir.cwd().writeFile(io, .{ .sub_path = mo, .data = "{\"schema_version\":4,\"path\":\"old\",\"size_bytes\":80,\"updated_at_ms\":10}" });
    try Dir.cwd().writeFile(io, .{ .sub_path = mk, .data = "{\"schema_version\":4,\"path\":\"keep\",\"size_bytes\":80,\"updated_at_ms\":5}" });

    try evictWarmDirBucketsToBudget(gpa, io, warm_dirs_root, 100, "keep-222");
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, old_b, .{}));
    _ = try Dir.cwd().statFile(io, keep_b, .{});
    _ = try Dir.cwd().statFile(io, tmp_b, .{});
}

test "warm_dirs lifecycle: harvest -> seed on create -> lazy seed -> skip unchanged" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const repo_store = try Dir.path.join(gpa, &.{ root, ".metafs" });
    defer gpa.free(repo_store);
    const locks_dir = try Dir.path.join(gpa, &.{ repo_store, "locks" });
    defer gpa.free(locks_dir);
    const ws1 = try Dir.path.join(gpa, &.{ root, "ws1" });
    defer gpa.free(ws1);
    const ws2 = try Dir.path.join(gpa, &.{ root, "ws2" });
    defer gpa.free(ws2);
    const ws3 = try Dir.path.join(gpa, &.{ root, "ws3" });
    defer gpa.free(ws3);
    try Dir.cwd().createDirPath(io, locks_dir);
    try Dir.cwd().createDirPath(io, ws1);
    try Dir.cwd().createDirPath(io, ws2);
    try Dir.cwd().createDirPath(io, ws3);

    const cache1 = try Dir.path.join(gpa, &.{ ws1, "build-cache" });
    defer gpa.free(cache1);
    const tmp_sub = try Dir.path.join(gpa, &.{ cache1, "tmp" });
    defer gpa.free(tmp_sub);
    try Dir.cwd().createDirPath(io, tmp_sub);
    const keep_f = try Dir.path.join(gpa, &.{ cache1, "artifact.bin" });
    defer gpa.free(keep_f);
    const drop_f = try Dir.path.join(gpa, &.{ tmp_sub, "junk.tmp" });
    defer gpa.free(drop_f);
    try Dir.cwd().writeFile(io, .{ .sub_path = keep_f, .data = "hello-warm" });
    try Dir.cwd().writeFile(io, .{ .sub_path = drop_f, .data = "drop-me" });

    const wds = [_]core.WarmDirConfig{.{ .path = "build-cache", .exclude = &.{"tmp/"} }};
    const backend = cow.nativeBackend();

    const pre = try captureWarmDirFingerprints(gpa, io, ws1, &wds);
    defer gpa.free(pre);
    // Empty pre vs populated post triggers harvest and drops `tmp/`.
    const empty_pre = [_]WarmDirFingerprint{.{}};
    autoHarvestWarmDirs(gpa, io, repo_store, locks_dir, ws1, "abc123", &wds, &empty_pre, 1024, backend);

    var owned_strs: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_strs.items) |s| gpa.free(s);
        owned_strs.deinit(gpa);
    }
    const seeded = try probeAndSeedWarmDirs(gpa, io, repo_store, ws2, &wds, backend, false, &.{}, null, &owned_strs);
    defer gpa.free(seeded);
    try std.testing.expectEqual(@as(usize, 1), seeded.len);
    try std.testing.expectEqualStrings("hit", seeded[0].status);

    const ws2_keep = try Dir.path.join(gpa, &.{ ws2, "build-cache", "artifact.bin" });
    defer gpa.free(ws2_keep);
    const ws2_drop = try Dir.path.join(gpa, &.{ ws2, "build-cache", "tmp", "junk.tmp" });
    defer gpa.free(ws2_drop);
    const got = try Dir.cwd().readFileAlloc(io, ws2_keep, gpa, .limited(64));
    defer gpa.free(got);
    try std.testing.expectEqualStrings("hello-warm", got);
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, ws2_drop, .{}));

    // Lazy seed populates absent dir in ws3.
    lazySeedWarmDirs(gpa, io, repo_store, ws3, &wds, backend);
    const ws3_keep = try Dir.path.join(gpa, &.{ ws3, "build-cache", "artifact.bin" });
    defer gpa.free(ws3_keep);
    _ = try Dir.cwd().statFile(io, ws3_keep, .{});

    // Purging warm root + unchanged autoHarvest must NOT resurrect warm cache.
    const wroot = try warmDirsRootPath(gpa, repo_store);
    defer gpa.free(wroot);
    const cw = try commands.realPathOwned(gpa, io, wroot);
    defer gpa.free(cw);
    const slug = try warmDirSlug(gpa, "build-cache");
    defer gpa.free(slug);
    try cow.removeSubtree(cw, slug);
    autoHarvestWarmDirs(gpa, io, repo_store, locks_dir, ws1, "abc123", &wds, pre, 1024, backend);
    const check_after = try Dir.path.join(gpa, &.{ cw, slug });
    defer gpa.free(check_after);
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, check_after, .{}));
}

test "warm_dirs symlink containment blocks escaping ancestors and leaves" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const repo_store = try Dir.path.join(gpa, &.{ root, ".metafs" });
    defer gpa.free(repo_store);
    const locks_dir = try Dir.path.join(gpa, &.{ repo_store, "locks" });
    defer gpa.free(locks_dir);
    const outside = try Dir.path.join(gpa, &.{ root, "outside" });
    defer gpa.free(outside);
    const seed_src = try Dir.path.join(gpa, &.{ root, "seed_src" });
    defer gpa.free(seed_src);
    const ws = try Dir.path.join(gpa, &.{ root, "ws" });
    defer gpa.free(ws);
    const ws_apps = try Dir.path.join(gpa, &.{ ws, "apps" });
    defer gpa.free(ws_apps);
    try Dir.cwd().createDirPath(io, locks_dir);
    try Dir.cwd().createDirPath(io, outside);
    const seed_target = try Dir.path.join(gpa, &.{ seed_src, "apps", "tui", "target" });
    defer gpa.free(seed_target);
    try Dir.cwd().createDirPath(io, seed_target);
    try Dir.cwd().createDirPath(io, ws_apps);

    // Put real file in outside/target so harvest would pick it up if containment failed.
    const out_target = try Dir.path.join(gpa, &.{ outside, "target" });
    defer gpa.free(out_target);
    try Dir.cwd().createDirPath(io, out_target);
    const out_file = try Dir.path.join(gpa, &.{ out_target, "secret.bin" });
    defer gpa.free(out_file);
    try Dir.cwd().writeFile(io, .{ .sub_path = out_file, .data = "outside-secret" });

    // Seed warm cache for `apps/tui/target`.
    const seed_file = try Dir.path.join(gpa, &.{ seed_src, "apps", "tui", "target", "ok.bin" });
    defer gpa.free(seed_file);
    try Dir.cwd().writeFile(io, .{ .sub_path = seed_file, .data = "warm-ok" });
    const wds = [_]core.WarmDirConfig{.{ .path = "apps/tui/target" }};
    const backend = cow.nativeBackend();
    try std.testing.expect(try harvestOneWarmDir(gpa, io, repo_store, locks_dir, seed_src, "sha1", wds[0], 1024, backend, true, null));

    // Symlink ws/apps/tui -> outside.
    const tui_link = try Dir.path.join(gpa, &.{ ws_apps, "tui" });
    defer gpa.free(tui_link);
    try Dir.cwd().symLink(io, outside, tui_link, .{ .is_directory = true });

    // probeAndSeedWarmDirs refuses with symlink_escape.
    var owned: std.ArrayList([]u8) = .empty;
    defer {
        for (owned.items) |s| gpa.free(s);
        owned.deinit(gpa);
    }
    const probed = try probeAndSeedWarmDirs(gpa, io, repo_store, ws, &wds, backend, false, &.{}, null, &owned);
    defer gpa.free(probed);
    try std.testing.expectEqual(@as(usize, 1), probed.len);
    try std.testing.expectEqualStrings("error", probed[0].status);
    try std.testing.expectEqualStrings("symlink_escape", probed[0].reason);

    // lazySeedWarmDirs skips cleanly and does not write into outside/.
    lazySeedWarmDirs(gpa, io, repo_store, ws, &wds, backend);
    const out_seeded = try Dir.path.join(gpa, &.{ outside, "target", "ok.bin" });
    defer gpa.free(out_seeded);
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, out_seeded, .{}));

    // harvestOneWarmDir refuses with SymlinkEscape.
    try std.testing.expectError(
        error.SymlinkEscape,
        harvestOneWarmDir(gpa, io, repo_store, locks_dir, ws, "sha2", wds[0], 1024, backend, true, null),
    );
    const still_there = try Dir.cwd().readFileAlloc(io, out_file, gpa, .limited(64));
    defer gpa.free(still_there);
    try std.testing.expectEqualStrings("outside-secret", still_there);
}

test "extractEmbeddedPid parses warm staging/seed dir names and rejects malformed names" {
    try std.testing.expectEqual(@as(?i64, 12345), extractEmbeddedPid(".tmp-stage-12345-0"));
    try std.testing.expectEqual(@as(?i64, 9876), extractEmbeddedPid(".tmp-apps-tui-target-abcdef012345-9876-3"));
    try std.testing.expectEqual(@as(?i64, 42), extractEmbeddedPid(".old-zig-cache-0123456789ab-42-1"));
    try std.testing.expectEqual(@as(?i64, 54321), extractEmbeddedPid("target.metafs-seed.54321.7"));
    try std.testing.expectEqual(@as(?i64, 99), extractEmbeddedPid("my.dir.metafs-seed.99.0"));
    try std.testing.expectEqual(@as(?i64, null), extractEmbeddedPid(".tmp-live"));
    try std.testing.expectEqual(@as(?i64, null), extractEmbeddedPid(".tmp-stage-0-1"));
    try std.testing.expectEqual(@as(?i64, null), extractEmbeddedPid(".tmp-stage-abc-1"));
    try std.testing.expectEqual(@as(?i64, null), extractEmbeddedPid(".old-foo-123-xyz"));
    try std.testing.expectEqual(@as(?i64, null), extractEmbeddedPid("target.metafs-seed.123"));
    try std.testing.expectEqual(@as(?i64, null), extractEmbeddedPid("target.metafs-seed.-5.0"));
}

test "resolveContainedWorkTarget handles existing parents, rejects symlink parents, and pruneDirToBudget zero cap" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const ws = try Dir.path.join(gpa, &.{ root, "ws" });
    defer gpa.free(ws);
    const outside = try Dir.path.join(gpa, &.{ root, "outside" });
    defer gpa.free(outside);
    try Dir.cwd().createDirPath(io, ws);
    try Dir.cwd().createDirPath(io, outside);

    var t1 = try resolveContainedWorkTarget(gpa, io, ws, "apps/sub/target", true);
    defer t1.deinit(gpa);
    var t2 = try resolveContainedWorkTarget(gpa, io, ws, "apps/sub/target", true);
    defer t2.deinit(gpa);
    try std.testing.expectEqualStrings(t1.full_path, t2.full_path);

    const link_p = try Dir.path.join(gpa, &.{ ws, "link" });
    defer gpa.free(link_p);
    try Dir.cwd().symLink(io, outside, link_p, .{ .is_directory = true });
    try std.testing.expectError(error.SymlinkEscape, resolveContainedWorkTarget(gpa, io, ws, "link/target", true));

    // Zero budget keeps all regular files and returns exact byte sum.
    const cache = try Dir.path.join(gpa, &.{ root, "zero-cap" });
    defer gpa.free(cache);
    const nested = try Dir.path.join(gpa, &.{ cache, "sub" });
    defer gpa.free(nested);
    try Dir.cwd().createDirPath(io, nested);
    const f1 = try Dir.path.join(gpa, &.{ cache, "a.bin" });
    defer gpa.free(f1);
    const f2 = try Dir.path.join(gpa, &.{ nested, "b.bin" });
    defer gpa.free(f2);
    try Dir.cwd().writeFile(io, .{ .sub_path = f1, .data = "12345" });
    try Dir.cwd().writeFile(io, .{ .sub_path = f2, .data = "6789" });
    const sz = try pruneDirToBudget(gpa, io, cache, 0);
    try std.testing.expectEqual(@as(u64, 9), sz);
    _ = try Dir.cwd().statFile(io, f1, .{});
    _ = try Dir.cwd().statFile(io, f2, .{});
}
