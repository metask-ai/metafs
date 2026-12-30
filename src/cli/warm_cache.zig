//! ABI-keyed warm build cache subsystem: `sys warm`, Zig auto-harvest,
//! true file-level LRU pruning, bucket budget eviction, and Zig 0.16 manifest relativization.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const adapter = @import("adapter");
const args_mod = @import("args.zig");
const json_mod = @import("json.zig");
const commands = @import("commands.zig");
const exec_env = @import("exec_env.zig");

const Io = std.Io;
const Dir = Io.Dir;

pub const warm_provenance: []const u8 = "metafs_warm_clean_b0_build";
pub const warm_provenance_harvest: []const u8 = "metafs_auto_harvest";

pub const WarmManifest = struct {
    schema_version: u32 = 3,
    provenance: []const u8 = "",
    warm_key: []const u8,
    source_commit_sha: ?[]const u8 = null,
    cargo_lock_sha256: ?[]const u8 = null,
    rustc_vv: []const u8,
    profile: []const u8,
    target_triple: ?[]const u8 = null,
    features: []const u8,
    effective_rustflags: []const u8,
    size_bytes: u64 = 0,
    created_at_ms: i64,
};

pub const ZigWarmManifest = struct {
    schema_version: u32 = 3,
    adapter: []const u8 = "zig",
    provenance: []const u8 = "",
    warm_key: []const u8,
    source_commit_sha: ?[]const u8 = null,
    zig_version: []const u8,
    step: []const u8 = "",
    optimize: []const u8 = "Debug",
    target_triple: ?[]const u8 = null,
    size_bytes: u64 = 0,
    created_at_ms: i64,
};

pub const ZigCacheMtimes = struct {
    h_mtime_ns: ?i96 = null,
    o_mtime_ns: ?i96 = null,
};

pub fn warmLockName(bucket: []const u8) []const u8 {
    if (std.mem.eql(u8, bucket, "zig-warm-cache")) return "warm-zig-promote";
    if (std.mem.eql(u8, bucket, "rust-warm-target")) return "warm-rust-promote";
    return "warm-generic-promote";
}

fn sha256HexLower(bytes: []const u8) [64]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn optNonEmpty(s: ?[]const u8) ?[]const u8 {
    if (s) |v| {
        if (v.len > 0) return v;
    }
    return null;
}

fn optStrEql(a_opt: ?[]const u8, b_opt: ?[]const u8) bool {
    if (a_opt == null and b_opt == null) return true;
    if (a_opt == null or b_opt == null) return false;
    return std.mem.eql(u8, a_opt.?, b_opt.?);
}

fn statLastUsedNs(st: Io.File.Stat) i96 {
    if (st.atime) |at| return @max(st.mtime.nanoseconds, at.nanoseconds);
    return st.mtime.nanoseconds;
}

const SubtreeStats = struct {
    size_bytes: u64 = 0,
    last_used_ns: i96 = 0,
};

pub fn statSubtreeSizeAndLastUse(
    allocator: std.mem.Allocator,
    io: Io,
    root_path: []const u8,
) !SubtreeStats {
    var out: SubtreeStats = .{};
    var saw_any = false;

    if (Dir.cwd().statFile(io, root_path, .{ .follow_symlinks = false })) |root_st| {
        out.last_used_ns = statLastUsedNs(root_st);
        saw_any = true;
        if (root_st.kind == .file) {
            out.size_bytes = root_st.size;
            return out;
        }
        if (root_st.kind != .directory) return out;
    } else |err| switch (err) {
        error.FileNotFound, error.NotDir => return out,
        else => return err,
    }

    var stack: std.ArrayList([]u8) = .empty;
    defer {
        for (stack.items) |p| allocator.free(p);
        stack.deinit(allocator);
    }
    try stack.append(allocator, try allocator.dupe(u8, root_path));

    while (stack.pop()) |dir_path| {
        defer allocator.free(dir_path);
        var d = Dir.cwd().openDir(io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch continue) |entry| {
            if (entry.kind == .directory) {
                const child_path = Dir.path.join(allocator, &.{ dir_path, entry.name }) catch continue;
                errdefer allocator.free(child_path);
                if (d.statFile(io, entry.name, .{ .follow_symlinks = false })) |st| {
                    const lu = statLastUsedNs(st);
                    if (!saw_any or lu > out.last_used_ns) {
                        out.last_used_ns = lu;
                        saw_any = true;
                    }
                } else |_| {}
                try stack.append(allocator, child_path);
            } else if (entry.kind == .file) {
                const st = d.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
                out.size_bytes +|= st.size;
                const lu = statLastUsedNs(st);
                if (!saw_any or lu > out.last_used_ns) {
                    out.last_used_ns = lu;
                    saw_any = true;
                }
            }
        }
    }
    return out;
}

pub fn computeDirSizeBytes(
    allocator: std.mem.Allocator,
    io: Io,
    root_path: []const u8,
) !u64 {
    return (try statSubtreeSizeAndLastUse(allocator, io, root_path)).size_bytes;
}

const CacheEntryMeta = struct {
    name: []u8,
    last_used_ns: i96,
    size_bytes: u64,
};

fn cacheEntryLessThan(_: void, a_item: CacheEntryMeta, b_item: CacheEntryMeta) bool {
    if (a_item.last_used_ns != b_item.last_used_ns) return a_item.last_used_ns < b_item.last_used_ns;
    return std.mem.order(u8, a_item.name, b_item.name) == .lt;
}

fn freeCacheEntryMetas(allocator: std.mem.Allocator, list: *std.ArrayList(CacheEntryMeta)) void {
    for (list.items) |it| allocator.free(it.name);
    list.deinit(allocator);
}

pub fn pruneZigCacheToBudget(
    allocator: std.mem.Allocator,
    io: Io,
    zig_cache_dir: []const u8,
    max_bytes: u64,
) !u64 {
    var total = try computeDirSizeBytes(allocator, io, zig_cache_dir);
    if (max_bytes == 0 or total <= max_bytes) return total;

    const target_bytes = (max_bytes / 4) * 3;
    const h_dir = try Dir.path.join(allocator, &.{ zig_cache_dir, "h" });
    defer allocator.free(h_dir);
    const o_dir = try Dir.path.join(allocator, &.{ zig_cache_dir, "o" });
    defer allocator.free(o_dir);
    const z_dir = try Dir.path.join(allocator, &.{ zig_cache_dir, "z" });
    defer allocator.free(z_dir);

    // Phase 1: evict least-recently-used `o/<hash>` subtrees using max file atime/mtime.
    // Do NOT delete `h/<o_hash>.txt` — Zig 0.16 manifest hashes live in a separate namespace.
    if (total > target_bytes) {
        var o_items: std.ArrayList(CacheEntryMeta) = .empty;
        defer freeCacheEntryMetas(allocator, &o_items);
        if (Dir.cwd().openDir(io, o_dir, .{ .iterate = true, .follow_symlinks = false })) |dir_val| {
            var od = dir_val;
            defer od.close(io);
            var it = od.iterate();
            while (it.next(io) catch null) |entry| {
                if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
                const ep = Dir.path.join(allocator, &.{ o_dir, entry.name }) catch continue;
                defer allocator.free(ep);
                const stats = statSubtreeSizeAndLastUse(allocator, io, ep) catch continue;
                const nm = allocator.dupe(u8, entry.name) catch continue;
                o_items.append(allocator, .{ .name = nm, .last_used_ns = stats.last_used_ns, .size_bytes = stats.size_bytes }) catch {
                    allocator.free(nm);
                    continue;
                };
            }
        } else |_| {}
        std.mem.sort(CacheEntryMeta, o_items.items, {}, cacheEntryLessThan);
        for (o_items.items) |item| {
            if (total <= target_bytes) break;
            cow.removeSubtree(o_dir, item.name) catch continue;
            total -|= item.size_bytes;
        }
    }

    // Phase 2 & 3: evict oldest files in `z/` then `h/` if still above target.
    for ([_][]const u8{ z_dir, h_dir }) |sub_dir| {
        if (total <= target_bytes) break;
        var items: std.ArrayList(CacheEntryMeta) = .empty;
        defer freeCacheEntryMetas(allocator, &items);
        if (Dir.cwd().openDir(io, sub_dir, .{ .iterate = true, .follow_symlinks = false })) |dir_val| {
            var sd = dir_val;
            defer sd.close(io);
            var it = sd.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind != .file) continue;
                const st = sd.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
                const nm = allocator.dupe(u8, entry.name) catch continue;
                items.append(allocator, .{ .name = nm, .last_used_ns = statLastUsedNs(st), .size_bytes = st.size }) catch {
                    allocator.free(nm);
                    continue;
                };
            }
        } else |_| {}
        std.mem.sort(CacheEntryMeta, items.items, {}, cacheEntryLessThan);
        for (items.items) |item| {
            if (total <= target_bytes) break;
            const fp = Dir.path.join(allocator, &.{ sub_dir, item.name }) catch continue;
            defer allocator.free(fp);
            Dir.cwd().deleteFile(io, fp) catch continue;
            total -|= item.size_bytes;
        }
    }

    return total;
}

const WarmBucketEntry = struct {
    bucket_root: []u8,
    bucket: []const u8,
    name: []u8,
    created_at_ms: i64,
    size_bytes: u64,
};

fn warmBucketEntryLessThan(_: void, a_item: WarmBucketEntry, b_item: WarmBucketEntry) bool {
    if (a_item.created_at_ms != b_item.created_at_ms) return a_item.created_at_ms < b_item.created_at_ms;
    return std.mem.order(u8, a_item.name, b_item.name) == .lt;
}

pub fn evictWarmBucketsToBudget(
    allocator: std.mem.Allocator,
    io: Io,
    repo_store: []const u8,
    max_bytes: u64,
    keep_bucket: []const u8,
    keep_key: []const u8,
) void {
    if (max_bytes == 0) return;

    const ManifestMeta = struct {
        size_bytes: u64 = 0,
        created_at_ms: i64 = 0,
    };

    var entries: std.ArrayList(WarmBucketEntry) = .empty;
    defer {
        for (entries.items) |e| {
            allocator.free(e.bucket_root);
            allocator.free(e.name);
        }
        entries.deinit(allocator);
    }

    var total: u64 = 0;
    const buckets = [_][]const u8{ "zig-warm-cache", "rust-warm-target" };
    for (buckets) |bucket| {
        const root = Dir.path.join(allocator, &.{ repo_store, "warm", bucket }) catch continue;
        defer allocator.free(root);
        var d = Dir.cwd().openDir(io, root, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            if (std.mem.startsWith(u8, entry.name, ".tmp-") or std.mem.startsWith(u8, entry.name, ".old-")) continue;
            const entry_path = Dir.path.join(allocator, &.{ root, entry.name }) catch continue;
            defer allocator.free(entry_path);
            const mp = Dir.path.join(allocator, &.{ entry_path, "manifest.json" }) catch continue;
            defer allocator.free(mp);
            var size_bytes: u64 = 0;
            var created_at_ms: i64 = 0;
            if (Dir.cwd().readFileAlloc(io, mp, allocator, .limited(256 * 1024))) |mb| {
                defer allocator.free(mb);
                if (std.json.parseFromSlice(ManifestMeta, allocator, mb, .{ .ignore_unknown_fields = true })) |pv| {
                    var p = pv;
                    defer p.deinit();
                    size_bytes = p.value.size_bytes;
                    created_at_ms = p.value.created_at_ms;
                } else |_| {}
            } else |_| {}
            if (size_bytes == 0) {
                size_bytes = computeDirSizeBytes(allocator, io, entry_path) catch 0;
            }
            if (created_at_ms == 0) {
                if (d.statFile(io, entry.name, .{ .follow_symlinks = false })) |st| {
                    created_at_ms = st.mtime.toMilliseconds();
                } else |_| {}
            }
            total +|= size_bytes;
            const br_dup = allocator.dupe(u8, root) catch continue;
            const nm_dup = allocator.dupe(u8, entry.name) catch {
                allocator.free(br_dup);
                continue;
            };
            entries.append(allocator, .{
                .bucket_root = br_dup,
                .bucket = bucket,
                .name = nm_dup,
                .created_at_ms = created_at_ms,
                .size_bytes = size_bytes,
            }) catch {
                allocator.free(br_dup);
                allocator.free(nm_dup);
            };
        }
    }

    if (total <= max_bytes) return;
    std.mem.sort(WarmBucketEntry, entries.items, {}, warmBucketEntryLessThan);
    for (entries.items) |e| {
        if (total <= max_bytes) break;
        if (std.mem.eql(u8, e.bucket, keep_bucket) and std.mem.eql(u8, e.name, keep_key)) continue;
        cow.removeSubtree(e.bucket_root, e.name) catch continue;
        total -|= e.size_bytes;
    }
}

pub const DetectedZigFlags = struct {
    optimize: ?[]u8 = null,
    target_triple: ?[]u8 = null,
    conflict: bool = false,

    pub fn deinit(self: *DetectedZigFlags, allocator: std.mem.Allocator) void {
        if (self.optimize) |s| allocator.free(s);
        if (self.target_triple) |s| allocator.free(s);
        self.optimize = null;
        self.target_triple = null;
    }
};

fn inspectZigFlagToken(allocator: std.mem.Allocator, tok: []const u8, out: *DetectedZigFlags) void {
    if (std.mem.startsWith(u8, tok, "-Doptimize=")) {
        const val = tok["-Doptimize=".len..];
        if (val.len == 0 or !core.isValidZigOptimize(val)) {
            out.conflict = true;
            return;
        }
        if (out.optimize) |prev| {
            if (!std.mem.eql(u8, prev, val)) out.conflict = true;
        } else {
            out.optimize = allocator.dupe(u8, val) catch {
                out.conflict = true;
                return;
            };
        }
    } else if (std.mem.startsWith(u8, tok, "-Dtarget=")) {
        const val = tok["-Dtarget=".len..];
        if (val.len == 0) {
            out.conflict = true;
            return;
        }
        if (out.target_triple) |prev| {
            if (!std.mem.eql(u8, prev, val)) out.conflict = true;
        } else {
            out.target_triple = allocator.dupe(u8, val) catch {
                out.conflict = true;
                return;
            };
        }
    }
}

fn isShellBasename(argv0: []const u8) bool {
    const base = Dir.path.basename(argv0);
    return std.mem.eql(u8, base, "sh") or std.mem.eql(u8, base, "bash") or std.mem.eql(u8, base, "zsh");
}

fn isShellSep(ch: u8) bool {
    return ch == ';' or ch == '&' or ch == '|';
}

fn tokenizeSimpleShell(allocator: std.mem.Allocator, cmd: []const u8, out: *std.ArrayList([]u8)) !void {
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(allocator);
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < cmd.len) : (i += 1) {
        const ch = cmd[i];
        if (in_single) {
            if (ch == '\'') {
                in_single = false;
            } else {
                try cur.append(allocator, ch);
            }
        } else if (in_double) {
            if (ch == '"') {
                in_double = false;
            } else if (ch == '\\' and i + 1 < cmd.len) {
                i += 1;
                try cur.append(allocator, cmd[i]);
            } else {
                try cur.append(allocator, ch);
            }
        } else if (ch == '\'') {
            in_single = true;
        } else if (ch == '"') {
            in_double = true;
        } else if (ch == '\\' and i + 1 < cmd.len) {
            i += 1;
            try cur.append(allocator, cmd[i]);
        } else if (std.ascii.isWhitespace(ch) or isShellSep(ch)) {
            if (cur.items.len > 0) {
                try out.append(allocator, try cur.toOwnedSlice(allocator));
            }
            if (isShellSep(ch)) {
                try out.append(allocator, try allocator.dupe(u8, ";"));
            }
        } else {
            try cur.append(allocator, ch);
        }
    }
    if (cur.items.len > 0) {
        try out.append(allocator, try cur.toOwnedSlice(allocator));
    }
}

fn tokenSliceHasZigCommand(tokens: []const []const u8) bool {
    var at_cmd = true;
    for (tokens) |tok| {
        if (std.mem.eql(u8, tok, ";")) {
            at_cmd = true;
            continue;
        }
        if (!at_cmd) continue;
        // Skip leading shell variable assignments and wrapper commands (`env`, `time`, `command`, `exec`).
        if (std.mem.indexOfScalar(u8, tok, '=') != null and !std.mem.startsWith(u8, tok, "/") and !std.mem.startsWith(u8, tok, "./")) {
            continue;
        }
        const base = Dir.path.basename(tok);
        if (std.mem.eql(u8, base, "env") or std.mem.eql(u8, base, "time") or
            std.mem.eql(u8, base, "command") or std.mem.eql(u8, base, "exec"))
        {
            continue;
        }
        if (std.mem.eql(u8, base, "zig")) return true;
        at_cmd = false;
    }
    return false;
}

pub fn argvInvokesZig(allocator: std.mem.Allocator, argv: []const []const u8) bool {
    if (argv.len == 0) return false;
    if (tokenSliceHasZigCommand(argv)) return true;
    if (argv.len >= 3 and isShellBasename(argv[0]) and std.mem.eql(u8, argv[1], "-c")) {
        var toks: std.ArrayList([]u8) = .empty;
        defer {
            for (toks.items) |t| allocator.free(t);
            toks.deinit(allocator);
        }
        tokenizeSimpleShell(allocator, argv[2], &toks) catch return false;
        const slices = allocator.alloc([]const u8, toks.items.len) catch return false;
        defer allocator.free(slices);
        for (toks.items, 0..) |t, idx| slices[idx] = t;
        return tokenSliceHasZigCommand(slices);
    }
    return false;
}

pub fn detectZigBuildFlagsFromArgv(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
) DetectedZigFlags {
    var out: DetectedZigFlags = .{};
    for (argv) |tok| {
        inspectZigFlagToken(allocator, tok, &out);
        if (out.conflict) return out;
    }
    if (argv.len >= 3 and isShellBasename(argv[0]) and std.mem.eql(u8, argv[1], "-c")) {
        var toks: std.ArrayList([]u8) = .empty;
        defer {
            for (toks.items) |t| allocator.free(t);
            toks.deinit(allocator);
        }
        tokenizeSimpleShell(allocator, argv[2], &toks) catch {
            out.conflict = true;
            return out;
        };
        for (toks.items) |tok| {
            inspectZigFlagToken(allocator, tok, &out);
            if (out.conflict) return out;
        }
    }
    return out;
}

fn statSubdirMtimeNs(a: std.mem.Allocator, io: Io, work_path: []const u8, sub: []const u8) ?i96 {
    const dir_p = Dir.path.join(a, &.{ work_path, ".zig-cache", sub }) catch return null;
    defer a.free(dir_p);
    const st = Dir.cwd().statFile(io, dir_p, .{ .follow_symlinks = false }) catch return null;
    if (st.kind != .directory) return null;
    return st.mtime.nanoseconds;
}

pub fn statZigCacheMtimes(a: std.mem.Allocator, io: Io, work_path: []const u8) ZigCacheMtimes {
    return .{
        .h_mtime_ns = statSubdirMtimeNs(a, io, work_path, "h"),
        .o_mtime_ns = statSubdirMtimeNs(a, io, work_path, "o"),
    };
}

fn patternCoversZigCache(patterns: []const []const u8) bool {
    for (patterns) |pat| {
        const trimmed = std.mem.trimEnd(u8, pat, "/");
        if (std.mem.eql(u8, trimmed, ".zig-cache")) return true;
    }
    return false;
}

fn isValidZigWarmManifestFile(a: std.mem.Allocator, io: Io, warm_dir: []const u8, warm_key: []const u8) bool {
    const mp = Dir.path.join(a, &.{ warm_dir, "manifest.json" }) catch return false;
    defer a.free(mp);
    const mb = Dir.cwd().readFileAlloc(io, mp, a, .limited(256 * 1024)) catch return false;
    defer a.free(mb);
    var parsed = std.json.parseFromSlice(ZigWarmManifest, a, mb, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return false;
    defer parsed.deinit();
    const m = parsed.value;
    return m.schema_version == 3 and
        std.mem.eql(u8, m.adapter, "zig") and
        std.mem.eql(u8, m.warm_key, warm_key) and
        (std.mem.eql(u8, m.provenance, warm_provenance) or std.mem.eql(u8, m.provenance, warm_provenance_harvest));
}

pub fn maybeAutoHarvestZigWarmCache(
    a: std.mem.Allocator,
    env: commands.ExecEnv,
    ctx: *commands.RepoCtx,
    ws: *const store.WorkspaceRecord,
    eff: *const exec_env.EffectiveNodeState,
    argv: []const []const u8,
    pre: ZigCacheMtimes,
) void {
    const src_cache = Dir.path.join(a, &.{ ws.work_path, ".zig-cache" }) catch return;
    defer a.free(src_cache);
    const post = statZigCacheMtimes(a, env.io, ws.work_path);
    if (post.h_mtime_ns == null or post.o_mtime_ns == null) return;

    var eph = commands.loadNodeEphemeralExcludes(a, &ctx.db, ws.node_id) catch return;
    defer eph.deinit(a);
    if (!patternCoversZigCache(eph.patterns)) return;

    // Never cross-pollute another ABI bucket when a workspace overrides -Doptimize / -Dtarget ad-hoc.
    const cfg_opt = core.effectiveZigOptimize(eff.cfg.adapters.zig.warm_optimize);
    const cfg_target = optNonEmpty(eff.cfg.adapters.zig.warm_target);
    var detected = detectZigBuildFlagsFromArgv(a, argv);
    defer detected.deinit(a);
    if (detected.conflict) return;
    if (detected.optimize) |opt| {
        if (!std.mem.eql(u8, opt, cfg_opt)) return;
    }
    if (detected.target_triple) |tgt| {
        if (!optStrEql(optNonEmpty(tgt), cfg_target)) return;
    }

    const zig_ver_owned = exec_env.probeZigVersion(a, env.io, env.environ_map) orelse return;
    defer a.free(zig_ver_owned);

    const warm_key = adapter.computeZigWarmKeyV2(.{
        .zig_version = zig_ver_owned,
        .optimize = cfg_opt,
        .target_triple = cfg_target,
    });

    const warm_root = Dir.path.join(a, &.{ ctx.repo_store, "warm", "zig-warm-cache" }) catch return;
    defer a.free(warm_root);
    const final_dir = Dir.path.join(a, &.{ warm_root, &warm_key }) catch return;
    defer a.free(final_dir);

    const wrote_cache = (pre.h_mtime_ns == null or post.h_mtime_ns.? != pre.h_mtime_ns.?) or
        (pre.o_mtime_ns == null or post.o_mtime_ns.? != pre.o_mtime_ns.?);
    if (!wrote_cache) {
        if (isValidZigWarmManifestFile(a, env.io, final_dir, &warm_key)) return;
        if (!argvInvokesZig(a, argv)) return;
    }

    var lock = (store.NodeLock.tryAcquire(env.io, ctx.locks_dir, warmLockName("zig-warm-cache")) catch return) orelse return;
    defer lock.release();

    Dir.cwd().createDirPath(env.io, warm_root) catch return;
    const canon_warm_root = commands.realPathOwned(a, env.io, warm_root) catch return;
    defer a.free(canon_warm_root);

    const backend = cow.nativeBackend();
    const fs_probe = backend.probeSameFs(src_cache, canon_warm_root) catch return;
    if (!fs_probe.same_fs or fs_probe.cow_capability == .copy_fallback) {
        const src_size = computeDirSizeBytes(a, env.io, src_cache) catch return;
        if (src_size > 256 * 1024 * 1024) return;
    }

    const tmp_id = store.generateId(a, "harvest", env.io) catch return;
    defer a.free(tmp_id);
    const tmp_name = std.fmt.allocPrint(a, ".tmp-{s}", .{tmp_id}) catch return;
    defer a.free(tmp_name);
    const tmp_dir = Dir.path.join(a, &.{ canon_warm_root, tmp_name }) catch return;
    defer a.free(tmp_dir);
    Dir.cwd().createDirPath(env.io, tmp_dir) catch return;
    var promoted = false;
    defer if (!promoted) {
        cow.removeSubtree(canon_warm_root, tmp_name) catch {};
    };

    const staged_cache = Dir.path.join(a, &.{ tmp_dir, ".zig-cache" }) catch return;
    defer a.free(staged_cache);
    const empty_pol: core.CompiledPolicy = .{};
    _ = backend.cloneTree(a, src_cache, staged_cache, &empty_pol) catch return;
    cow.removeSubtree(staged_cache, "tmp") catch {};
    relativizeZigCacheManifests(a, env.io, staged_cache, ws.work_path) catch return;

    const max_bytes = std.math.mul(u64, eff.cfg.build.warm_max_mb, 1024 * 1024) catch std.math.maxInt(u64);
    const final_size = pruneZigCacheToBudget(a, env.io, staged_cache, max_bytes) catch return;

    const manifest: ZigWarmManifest = .{
        .schema_version = 3,
        .adapter = "zig",
        .provenance = warm_provenance_harvest,
        .warm_key = &warm_key,
        .source_commit_sha = if (ws.cursor_commit_sha.len > 0) ws.cursor_commit_sha else null,
        .zig_version = zig_ver_owned,
        .step = eff.cfg.adapters.zig.warm_step,
        .optimize = cfg_opt,
        .target_triple = cfg_target,
        .size_bytes = final_size,
        .created_at_ms = commands.nowMs(env.io),
    };
    const manifest_json = std.json.Stringify.valueAlloc(a, manifest, .{}) catch return;
    defer a.free(manifest_json);
    const manifest_path = Dir.path.join(a, &.{ tmp_dir, "manifest.json" }) catch return;
    defer a.free(manifest_path);
    Dir.cwd().writeFile(env.io, .{ .sub_path = manifest_path, .data = manifest_json }) catch return;

    const canon_final_dir = Dir.path.join(a, &.{ canon_warm_root, &warm_key }) catch return;
    defer a.free(canon_final_dir);
    const old_name = std.fmt.allocPrint(a, ".old-{s}", .{tmp_id}) catch return;
    defer a.free(old_name);
    const old_dir = Dir.path.join(a, &.{ canon_warm_root, old_name }) catch return;
    defer a.free(old_dir);

    const had_existing = (Dir.cwd().statFile(env.io, canon_final_dir, .{ .follow_symlinks = false }) catch null) != null;
    if (had_existing) {
        Dir.renameAbsolute(canon_final_dir, old_dir, env.io) catch return;
    }
    Dir.renameAbsolute(tmp_dir, canon_final_dir, env.io) catch {
        if (had_existing) Dir.renameAbsolute(old_dir, canon_final_dir, env.io) catch {};
        return;
    };
    promoted = true;
    if (had_existing) cow.removeSubtree(canon_warm_root, old_name) catch {};

    evictWarmBucketsToBudget(a, env.io, ctx.repo_store, max_bytes, "zig-warm-cache", &warm_key);
}

fn isCargoNetOffline(env_map: *const std.process.Environ.Map) bool {
    const val = env_map.get("CARGO_NET_OFFLINE") orelse return false;
    return std.mem.eql(u8, val, "true");
}

fn buildWarmCargoArgv(
    allocator: std.mem.Allocator,
    profile: []const u8,
    target_triple: ?[]const u8,
    features_csv: []const u8,
    offline: bool,
    env_map: *const std.process.Environ.Map,
) ![][]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(allocator);
    try argv.append(allocator, "cargo");
    try argv.append(allocator, "build");
    if (!std.mem.eql(u8, profile, "dev")) {
        try argv.append(allocator, "--profile");
        try argv.append(allocator, profile);
    }
    if (target_triple) |triple| {
        try argv.append(allocator, "--target");
        try argv.append(allocator, triple);
    }
    if (features_csv.len > 0) {
        try argv.append(allocator, "--features");
        try argv.append(allocator, features_csv);
    }
    if (offline or isCargoNetOffline(env_map)) {
        try argv.append(allocator, "--offline");
    }
    return argv.toOwnedSlice(allocator);
}

const OwnedArgv = struct {
    argv: [][]const u8,
    owned: [][]u8,

    fn deinit(self: *OwnedArgv, allocator: std.mem.Allocator) void {
        for (self.owned) |s| allocator.free(s);
        allocator.free(self.owned);
        allocator.free(self.argv);
        self.* = undefined;
    }
};

fn buildWarmZigArgv(
    allocator: std.mem.Allocator,
    step: []const u8,
    optimize: []const u8,
    target_triple: ?[]const u8,
    jobs_opt: ?u32,
) !OwnedArgv {
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(allocator);
    var owned: std.ArrayList([]u8) = .empty;
    errdefer {
        for (owned.items) |s| allocator.free(s);
        owned.deinit(allocator);
    }

    try argv.append(allocator, "zig");
    try argv.append(allocator, "build");
    if (jobs_opt) |j| {
        if (j > 0) {
            const jflag = try std.fmt.allocPrint(allocator, "-j{d}", .{j});
            errdefer allocator.free(jflag);
            try owned.append(allocator, jflag);
            try argv.append(allocator, jflag);
        }
    }
    if (step.len > 0) {
        try argv.append(allocator, step);
    }
    if (optimize.len > 0) {
        const oflag = try std.fmt.allocPrint(allocator, "-Doptimize={s}", .{optimize});
        errdefer allocator.free(oflag);
        try owned.append(allocator, oflag);
        try argv.append(allocator, oflag);
    }
    if (target_triple) |triple| {
        const tflag = try std.fmt.allocPrint(allocator, "-Dtarget={s}", .{triple});
        errdefer allocator.free(tflag);
        try owned.append(allocator, tflag);
        try argv.append(allocator, tflag);
    }
    return .{
        .argv = try argv.toOwnedSlice(allocator),
        .owned = try owned.toOwnedSlice(allocator),
    };
}

fn verifyWarmReadyAndNoActiveLeases(
    a: std.mem.Allocator,
    env: commands.ExecEnv,
    ctx: *commands.RepoCtx,
    ws: *store.WorkspaceRecord,
    t_cmd: []const u8,
) ?core.ExitCode {
    var nlock = store.NodeLock.acquire(env.io, ctx.locks_dir, ws.node_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to lock workspace", true, "retry");
    };
    defer nlock.release();

    const reloaded = (store.getWorkspaceById(a, &ctx.db, ws.node_id) catch return .general_error) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "TARGET_NOT_FOUND", "workspace removed concurrently", false, "");
    };
    ws.deinit(a);
    ws.* = reloaded;
    commands.hydrateWs(a, ctx.repo_store, ws);
    if (ws.state != .ready) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "sys warm requires a ready workspace", false, "");
    }
    if (store.hasRecoverableOpForNode(&ctx.db, ws.node_id) catch false) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "workspace has a pending or needs_doctor op", true, "run `metafs sys doctor --repair`");
    }

    const rtok: []const u8 = ws.host_alloc_token orelse ws.node_id;
    var slock = store.BuildSlotsLock.acquire(env.io, ctx.res_locks_dir) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire build_slots lock", true, "retry");
    };
    defer slock.release();
    const rdb = ctx.resDb();
    rdb.beginImmediate() catch return .general_error;
    var tx_done = false;
    defer if (!tx_done) rdb.rollback();
    _ = store.reclaimDeadBuildSlots(a, rdb) catch {};
    if (store.hasActiveBuildLeases(rdb, rtok) catch false) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before warming cache");
    }
    rdb.commit() catch return .general_error;
    tx_done = true;
    return null;
}

const WarmSlotGuard = struct {
    slot_id: i64,
    jobs_granted: u32,
    child_pgid: i64 = 0,
    retain_lease: bool = false,
    released: bool = false,

    const AcquireResult = union(enum) {
        ok: WarmSlotGuard,
        exit_code: core.ExitCode,
    };

    fn acquire(
        a: std.mem.Allocator,
        env: commands.ExecEnv,
        ctx: *commands.RepoCtx,
        ws_opt: ?*const store.WorkspaceRecord,
        eff_build: core.BuildConfig,
        args: args_mod.WarmArgs,
        t_cmd: []const u8,
        warm_global_max: u32,
        lease_mode: store.LeaseMode,
    ) AcquireResult {
        const warm_owner_tok: []const u8 = if (ws_opt) |ws| (ws.host_alloc_token orelse ws.node_id) else ctx.repo.repo_id;
        const slot = store.acquireBuildSlot(a, env.io, ctx.resDb(), ctx.res_locks_dir, .{
            .owner_token = warm_owner_tok,
            .repo_db = &ctx.db,
            .repo_node_id = if (ws_opt) |ws| ws.node_id else null,
            .repo_locks_dir = ctx.locks_dir,
            .requested_jobs = args.jobs,
            .mem_per_job_mb = eff_build.mem_per_job_mb,
            .max_jobs_per_ws = eff_build.max_jobs_per_ws,
            .timeout_ms = 300_000,
            .lease_mode = lease_mode,
            .validate_node_ready = ws_opt != null,
        }) catch |err| switch (err) {
            error.NodeNotReady => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "workspace is no longer ready", false, "") },
            error.NodeBusy => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "another op is pending on this workspace", true, "retry") },
            error.SlotTimeout => return .{ .exit_code = exec_env.emitSlotTimeoutError(a, env, ctx, t_cmd, warm_global_max) },
            else => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "failed to acquire build slot lease", true, "run `metafs sys doctor --repair`") },
        };
        return .{ .ok = .{
            .slot_id = slot.slot_id,
            .jobs_granted = slot.jobs_granted,
        } };
    }

    fn finalize(self: *WarmSlotGuard, env: commands.ExecEnv, ctx: *commands.RepoCtx) void {
        if (self.released) return;
        self.released = true;
        if (self.child_pgid > 0 and store.isProcessGroupAlive(self.child_pgid)) {
            env.io.sleep(Io.Duration.fromMilliseconds(50), .awake) catch {};
            if (store.isProcessGroupAlive(self.child_pgid)) {
                env.stderr.print("warning: child process group {d} still alive after warm exit; retaining build slot lease {d}\n", .{ self.child_pgid, self.slot_id }) catch {};
                self.retain_lease = true;
            }
        }
        if (!self.retain_lease) {
            store.releaseBuildSlot(env.io, ctx.resDb(), ctx.res_locks_dir, self.slot_id) catch {};
        }
    }
};

const WarmStaging = struct {
    bucket_name: []const u8,
    canon_warm_root: []u8,
    op_id: []u8,
    tmp_name: []u8,
    tmp_dir: []u8,
    build_work: []u8,
    op_begun: bool = false,
    op_done: bool = false,
    promoted: bool = false,

    const InitResult = union(enum) {
        ok: WarmStaging,
        exit_code: core.ExitCode,
    };

    fn initAndCheckoutB0(
        a: std.mem.Allocator,
        env: commands.ExecEnv,
        ctx: *commands.RepoCtx,
        ws_node_id: ?[]const u8,
        bucket_name: []const u8,
        base_sha: [40]u8,
        t_cmd: []const u8,
    ) InitResult {
        const warm_root = Dir.path.join(a, &.{ ctx.repo_store, "warm", bucket_name }) catch return .{ .exit_code = .general_error };
        defer a.free(warm_root);
        Dir.cwd().createDirPath(env.io, warm_root) catch return .{ .exit_code = .general_error };
        const canon_warm_root = commands.realPathOwned(a, env.io, warm_root) catch return .{ .exit_code = .general_error };
        var ok = false;
        defer if (!ok) a.free(canon_warm_root);

        const op_id = store.generateId(a, "op", env.io) catch return .{ .exit_code = .general_error };
        defer if (!ok) a.free(op_id);
        const op_begun = if (store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, ws_node_id, .warm, .build_warm, "{}", commands.currentPid(), commands.nowMs(env.io))) |_| true else |_| false;
        defer if (!ok and op_begun) store.finishOp(&ctx.db, op_id, .aborted, "warm failed", commands.nowMs(env.io)) catch {};

        const tmp_name = std.fmt.allocPrint(a, ".tmp-{s}", .{op_id}) catch return .{ .exit_code = .general_error };
        defer if (!ok) a.free(tmp_name);
        const tmp_dir = Dir.path.join(a, &.{ canon_warm_root, tmp_name }) catch return .{ .exit_code = .general_error };
        defer if (!ok) a.free(tmp_dir);
        const build_work = Dir.path.join(a, &.{ tmp_dir, "build_work" }) catch return .{ .exit_code = .general_error };
        defer if (!ok) a.free(build_work);
        const warm_index = Dir.path.join(a, &.{ tmp_dir, "warm.index" }) catch return .{ .exit_code = .general_error };
        defer a.free(warm_index);

        var tmp_created = false;
        defer if (!ok and tmp_created) {
            cow.removeSubtree(canon_warm_root, tmp_name) catch {};
        };

        Dir.cwd().createDirPath(env.io, tmp_dir) catch return .{ .exit_code = .general_error };
        tmp_created = true;
        Dir.cwd().createDirPath(env.io, build_work) catch return .{ .exit_code = .general_error };

        const warm_git_env: git.GitEnv = .{
            .git_dir = ctx.repo.git_dir_path,
            .work_tree = build_work,
            .index_file = warm_index,
            .check_stat_minimal = false,
            .base_environ = env.environ_map,
            .ephemeral_excludes = &.{},
        };
        git.checkoutCommitToWorkTree(a, env.io, warm_git_env, &base_sha) catch {
            return .{ .exit_code = json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, op_id, false, "GIT_FAILED", "failed to materialize immutable B0 commit for warm build", false, "", &.{}) };
        };
        Dir.cwd().deleteFile(env.io, warm_index) catch {};

        ok = true;
        return .{ .ok = .{
            .bucket_name = bucket_name,
            .canon_warm_root = canon_warm_root,
            .op_id = op_id,
            .tmp_name = tmp_name,
            .tmp_dir = tmp_dir,
            .build_work = build_work,
            .op_begun = op_begun,
        } };
    }

    fn promoteAtomic(
        self: *WarmStaging,
        a: std.mem.Allocator,
        env: commands.ExecEnv,
        ctx: *commands.RepoCtx,
        warm_key: []const u8,
        manifest_json: []const u8,
        max_bytes: u64,
    ) ![]u8 {
        var plock = try store.NodeLock.acquire(env.io, ctx.locks_dir, warmLockName(self.bucket_name));
        defer plock.release();

        const manifest_path = try Dir.path.join(a, &.{ self.tmp_dir, "manifest.json" });
        defer a.free(manifest_path);
        try Dir.cwd().writeFile(env.io, .{ .sub_path = manifest_path, .data = manifest_json });

        const final_dir = try Dir.path.join(a, &.{ self.canon_warm_root, warm_key });
        errdefer a.free(final_dir);

        const old_name = try std.fmt.allocPrint(a, ".old-{s}", .{self.op_id});
        defer a.free(old_name);
        const old_dir = try Dir.path.join(a, &.{ self.canon_warm_root, old_name });
        defer a.free(old_dir);

        const had_existing = (Dir.cwd().statFile(env.io, final_dir, .{ .follow_symlinks = false }) catch null) != null;
        if (had_existing) {
            try Dir.renameAbsolute(final_dir, old_dir, env.io);
        }
        Dir.renameAbsolute(self.tmp_dir, final_dir, env.io) catch |err| {
            if (had_existing) Dir.renameAbsolute(old_dir, final_dir, env.io) catch {};
            return err;
        };
        self.promoted = true;
        if (had_existing) cow.removeSubtree(self.canon_warm_root, old_name) catch {};

        evictWarmBucketsToBudget(a, env.io, ctx.repo_store, max_bytes, self.bucket_name, warm_key);

        if (self.op_begun) {
            store.finishOp(&ctx.db, self.op_id, .committed, null, commands.nowMs(env.io)) catch {};
        }
        self.op_done = true;
        return final_dir;
    }

    fn deinit(
        self: *WarmStaging,
        a: std.mem.Allocator,
        env: commands.ExecEnv,
        ctx: *commands.RepoCtx,
        slot_guard: *WarmSlotGuard,
    ) void {
        slot_guard.finalize(env, ctx);
        if (self.op_begun and !self.op_done) {
            store.finishOp(&ctx.db, self.op_id, .aborted, "warm failed", commands.nowMs(env.io)) catch {};
        }
        if (!self.promoted and !slot_guard.retain_lease) {
            cow.removeSubtree(self.canon_warm_root, self.tmp_name) catch {};
        }
        a.free(self.canon_warm_root);
        a.free(self.op_id);
        a.free(self.tmp_name);
        a.free(self.tmp_dir);
        a.free(self.build_work);
    }
};

pub fn cmdWarm(env: commands.ExecEnv, args: args_mod.WarmArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys warm";
    var ctx = switch (commands.openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const from_host = args.ws == null or std.mem.eql(u8, args.ws.?, "host");

    var ws_owned: ?store.WorkspaceRecord = null;
    defer if (ws_owned) |*w| w.deinit(a);

    var eff_node_opt: ?exec_env.EffectiveNodeState = null;
    defer if (eff_node_opt) |*e| e.deinit(a);

    var parsed_host_cfg: ?std.json.Parsed(core.MetafsConfig) = null;
    defer if (parsed_host_cfg) |*p| p.deinit();
    var host_enabled_owned: ?[][]u8 = null;
    defer if (host_enabled_owned) |list| adapter.deinitAdapterIds(a, list);

    var cfg_val: core.MetafsConfig = .{};
    var enabled_adapters: []const []const u8 = &.{};
    var base_sha: [40]u8 = undefined;
    var source_label: []const u8 = "host";

    if (from_host) {
        parsed_host_cfg = exec_env.loadMetafsConfig(a, env.io, ctx.repo.host_root_path, null) catch |err| switch (err) {
            error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json / .metafs/config.json", false, ""),
            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to read repository config", false, ""),
        };
        cfg_val = if (parsed_host_cfg) |p| p.value else .{};
        host_enabled_owned = exec_env.resolveAdaptersForRepo(a, env.io, ctx.repo.host_root_path, ctx.repo.default_adapters_json, &cfg_val) catch |err| switch (err) {
            error.UnknownAdapter => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter configured", false, ""),
            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to resolve repository adapters", false, ""),
        };
        enabled_adapters = host_enabled_owned.?;
        const head_opt = git.readHeadSha(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, env.environ_map) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to resolve host HEAD", false, "");
        };
        base_sha = head_opt orelse {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "UNBORN_HEAD", "repository has no commits yet", false, "create an initial commit before running sys warm");
        };
    } else {
        var ws = switch (commands.resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, args.ws.?)) {
            .ok => |w| w,
            .exit_code => |code| return code,
        };
        if (ws.state != .ready) {
            ws.deinit(a);
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "sys warm requires a ready workspace", false, "");
        }
        const eff = exec_env.loadEffectiveNodeState(a, env.io, &ctx.repo, &ws) catch |err| {
            ws.deinit(a);
            return switch (err) {
                error.InvalidConfig => json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json / .metafs/config.json", false, ""),
                error.UnknownAdapter => json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter configured", false, ""),
                else => json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to read effective workspace config", false, ""),
            };
        };
        ws_owned = ws;
        eff_node_opt = eff;
        cfg_val = eff_node_opt.?.cfg;
        enabled_adapters = eff_node_opt.?.enabled;
        source_label = ws_owned.?.name;
        base_sha = git.parseShaHex(ws_owned.?.base_commit_sha) orelse {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_BASE", "workspace lacks valid base_commit_sha", false, "");
        };
    }

    const has_rust_flags = (args.profile != null or args.features_csv != null or args.offline);
    const has_zig_flags = (args.optimize != null or args.step != null);
    const rust_enabled = exec_env.isAdapterEnabled(enabled_adapters, "rust");
    const zig_enabled = exec_env.isAdapterEnabled(enabled_adapters, "zig");

    const WarmAdapter = enum { rust, zig };
    const selected: WarmAdapter = if (args.adapter) |ad| blk: {
        if (std.mem.eql(u8, ad, "rust")) {
            if (!rust_enabled) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNSUPPORTED_ADAPTER", "rust adapter is not enabled for this target", false, "enable rust in .metafs.json or pass --adapter zig");
            }
            break :blk .rust;
        }
        if (!zig_enabled) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNSUPPORTED_ADAPTER", "zig adapter is not enabled for this target", false, "enable zig in .metafs.json or pass --adapter rust");
        }
        break :blk .zig;
    } else if (rust_enabled and !zig_enabled) blk: {
        if (has_zig_flags) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_ARGUMENT", "zig-only flag passed for rust repository", false, "use --profile, --features, --offline, and --target");
        }
        break :blk .rust;
    } else if (zig_enabled and !rust_enabled) blk: {
        if (has_rust_flags) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_ARGUMENT", "rust-only flag passed for zig repository", false, "use --optimize, --step, and --target");
        }
        break :blk .zig;
    } else if (rust_enabled and zig_enabled) blk: {
        if (has_rust_flags) break :blk .rust;
        if (has_zig_flags) break :blk .zig;
        if (cfg_val.adapters.rust.warm_target_cow and !cfg_val.adapters.zig.warm_cache_cow) break :blk .rust;
        if (cfg_val.adapters.zig.warm_cache_cow and !cfg_val.adapters.rust.warm_target_cow) break :blk .zig;
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_ARGUMENT", "both rust and zig adapters are enabled; pass --adapter rust or --adapter zig", false, "pass --adapter rust or --adapter zig explicitly");
    } else {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNSUPPORTED_ADAPTER", "sys warm requires an enabled rust or zig adapter", false, "enable rust or zig in .metafs.json");
    };

    if (ws_owned) |*ws| {
        const b0_tree_sha = git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, base_sha, env.environ_map) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to resolve base tree SHA", false, "");
        };
        var warm_eph = commands.loadNodeEphemeralExcludes(a, &ctx.db, ws.node_id) catch return .general_error;
        defer warm_eph.deinit(a);
        if (ws.index_path.len == 0) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "workspace lacks index_path", false, "");
        }
        const g_env = commands.makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, warm_eph.patterns);
        const clean_pre = git.isWorkTreeCleanAgainst(a, env.io, g_env, &b0_tree_sha) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to verify cleanliness against B0", false, "");
        };
        if (!clean_pre) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "DIRTY_WORKTREE", "workspace tracked tree differs from B0; sys warm requires a clean baseline workspace", false, "create a clean workspace or restore to base first");
        }
    }

    const ws_ptr: ?*store.WorkspaceRecord = if (ws_owned != null) &ws_owned.? else null;
    if (selected == .zig) {
        return cmdWarmZig(env, args, t_cmd, &ctx, ws_ptr, source_label, cfg_val, base_sha);
    }

    const eff_profile: []const u8 = args.profile orelse cfg_val.adapters.rust.warm_profile;
    const eff_target = optNonEmpty(args.target_triple orelse cfg_val.adapters.rust.warm_target);
    const eff_features: []const u8 = args.features_csv orelse cfg_val.adapters.rust.warm_features;

    const rustc_vv_owned = exec_env.probeRustcVerboseVersion(a, env.io, env.environ_map);
    defer if (rustc_vv_owned) |v| a.free(v);
    const rustc_vv: []const u8 = rustc_vv_owned orelse "unknown";

    const effective_rustflags = adapter.extractEffectiveRustflags(a, env.environ_map) catch return .general_error;
    defer a.free(effective_rustflags);

    const warm_key = adapter.computeRustWarmKeyV3(.{
        .rustc_vv = rustc_vv,
        .profile = eff_profile,
        .target_triple = eff_target,
        .features = eff_features,
        .effective_rustflags = effective_rustflags,
    });

    const preview_final_dir = Dir.path.join(a, &.{ ctx.repo_store, "warm", "rust-warm-target", &warm_key }) catch return .general_error;
    defer a.free(preview_final_dir);

    const cargo_argv = buildWarmCargoArgv(a, eff_profile, eff_target, eff_features, args.offline, env.environ_map) catch return .general_error;
    defer a.free(cargo_argv);

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    effects.addFacet(a, .ephemeral) catch {};
    effects.addRuntimePath(a, preview_final_dir) catch {};

    const ws_node_id_opt: ?[]const u8 = if (ws_ptr) |ws| ws.node_id else null;
    if (env.dry_run) {
        if (ws_ptr) |ws| {
            const ws_token: []const u8 = ws.host_alloc_token orelse ws.node_id;
            if (store.hasActiveBuildLeases(ctx.resDb(), ws_token) catch false) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before warming cache");
            }
        }
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                .adapter = "rust",
                .source = source_label,
                .node_id = ws_node_id_opt,
                .warm_key = &warm_key,
                .source_commit_sha = &base_sha,
                .cache_dir = preview_final_dir,
                .profile = eff_profile,
                .target_triple = eff_target,
                .features = eff_features,
                .provenance = warm_provenance,
                .rustc_vv = @as(?[]const u8, null),
                .effective_rustflags = @as(?[]const u8, null),
                .cargo_argv = cargo_argv,
            }, effects.build(), &.{});
        }
        env.stdout.print("dry-run sys warm {s} -> {s}\n", .{ source_label, preview_final_dir }) catch return .general_error;
        return .ok;
    }

    if (ws_ptr) |ws| {
        if (verifyWarmReadyAndNoActiveLeases(a, env, &ctx, ws, t_cmd)) |code| return code;
    }

    const warm_global_max = store.computeGlobalMaxJobs(store.probeHostResources(), cfg_val.build.mem_per_job_mb);
    const lease_mode: store.LeaseMode = if (args.no_slot) .unpooled else .pooled;
    var slot_guard = switch (WarmSlotGuard.acquire(a, env, &ctx, ws_ptr, cfg_val.build, args, t_cmd, warm_global_max, lease_mode)) {
        .ok => |g| g,
        .exit_code => |code| return code,
    };
    defer slot_guard.finalize(env, &ctx);

    var staging = switch (WarmStaging.initAndCheckoutB0(a, env, &ctx, ws_node_id_opt, "rust-warm-target", base_sha, t_cmd)) {
        .ok => |s| s,
        .exit_code => |code| return code,
    };
    defer staging.deinit(a, env, &ctx, &slot_guard);

    const fresh_target = Dir.path.join(a, &.{ staging.tmp_dir, "fresh_target" }) catch return .general_error;
    defer a.free(fresh_target);
    Dir.cwd().createDirPath(env.io, fresh_target) catch return .general_error;

    const tmp_target = Dir.path.join(a, &.{ staging.tmp_dir, "target" }) catch return .general_error;
    defer a.free(tmp_target);

    var warm_env = env.environ_map.clone(a) catch return .general_error;
    defer warm_env.deinit();
    exec_env.scrubGitEnvAndSetCeiling(&warm_env, staging.tmp_dir) catch return .general_error;
    const jobs_str = std.fmt.allocPrint(a, "{d}", .{@max(@as(u32, 1), slot_guard.jobs_granted)}) catch return .general_error;
    defer a.free(jobs_str);
    warm_env.put("CARGO_INCREMENTAL", "0") catch return .general_error;
    warm_env.put("CARGO_TARGET_DIR", fresh_target) catch return .general_error;
    warm_env.put("CARGO_BUILD_JOBS", jobs_str) catch return .general_error;
    _ = warm_env.swapRemove("RUSTC_WRAPPER");

    var bind_ctx: exec_env.SlotBindCtx = .{
        .io = env.io,
        .db = ctx.resDb(),
        .locks_dir = ctx.res_locks_dir,
        .slot_id = slot_guard.slot_id,
        .out_child_pgid = &slot_guard.child_pgid,
    };
    const build_res = exec_env.spawnWithLaunchBarrier(a, env.io, .{
        .argv = cargo_argv,
        .cwd = staging.build_work,
        .env_map = &warm_env,
        .install_signals = !builtin.is_test,
        .bind_ctx = &bind_ctx,
        .bind_cb = exec_env.bindSlotCb,
    }) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "warm cargo build failed to launch", false, "ensure cargo is installed", &.{});
    };
    slot_guard.child_pgid = build_res.child_pgid;
    if (build_res.exit_code != 0) {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "clean-B0 cargo build failed", false, "fix build errors or pass --offline", &.{});
    }

    var lock_sha_buf: [64]u8 = undefined;
    var cargo_lock_sha256: ?[]const u8 = null;
    const locked_lock_path = Dir.path.join(a, &.{ staging.build_work, "Cargo.lock" }) catch return .general_error;
    defer a.free(locked_lock_path);
    if (Dir.cwd().readFileAlloc(env.io, locked_lock_path, a, .limited(16 * 1024 * 1024))) |lb| {
        defer a.free(lb);
        lock_sha_buf = sha256HexLower(lb);
        cargo_lock_sha256 = &lock_sha_buf;
    } else |_| {}

    Dir.renameAbsolute(fresh_target, tmp_target, env.io) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "failed to stage warm cargo target directory", false, "", &.{});
    };
    cow.removeSubtree(staging.tmp_dir, "build_work") catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "failed to remove temporary warm build_work directory", false, "", &.{});
    };
    commands.stripIncrementalDirsUnderAbsPath(a, env.io, staging.tmp_dir, "target");

    const size_bytes = computeDirSizeBytes(a, env.io, tmp_target) catch 0;
    const now = commands.nowMs(env.io);
    const manifest: WarmManifest = .{
        .schema_version = 3,
        .provenance = warm_provenance,
        .warm_key = &warm_key,
        .source_commit_sha = &base_sha,
        .cargo_lock_sha256 = cargo_lock_sha256,
        .rustc_vv = rustc_vv,
        .profile = eff_profile,
        .target_triple = eff_target,
        .features = eff_features,
        .effective_rustflags = effective_rustflags,
        .size_bytes = size_bytes,
        .created_at_ms = now,
    };
    const manifest_json = std.json.Stringify.valueAlloc(a, manifest, .{}) catch return .general_error;
    defer a.free(manifest_json);

    const max_bytes = std.math.mul(u64, cfg_val.build.warm_max_mb, 1024 * 1024) catch std.math.maxInt(u64);
    const final_dir = staging.promoteAtomic(a, env, &ctx, &warm_key, manifest_json, max_bytes) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "failed to promote warm cargo cache atomically", false, "", &.{});
    };
    defer a.free(final_dir);

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, staging.op_id, false, .{
            .adapter = "rust",
            .source = source_label,
            .node_id = ws_node_id_opt,
            .warm_key = &warm_key,
            .source_commit_sha = &base_sha,
            .cache_dir = final_dir,
            .profile = eff_profile,
            .target_triple = eff_target,
            .features = eff_features,
            .provenance = warm_provenance,
            .size_bytes = size_bytes,
            .rustc_vv = rustc_vv,
            .effective_rustflags = effective_rustflags,
            .cargo_argv = cargo_argv,
        }, effects.build(), &.{});
    }
    env.stdout.print("warmed {s} -> {s} [key={s}]\n", .{ source_label, final_dir, warm_key[0..12] }) catch return .general_error;
    return .ok;
}

/// Contract (Zig 0.16.0 `std/Build/Cache.zig:84-103,700-825`):
/// `Cache.findPrefixResolved` skips prefix 0 (`cwd`), so post-discovered files under
/// `build_work` are recorded as `0 <abs_build_work>/<rel>`. Because `Cache.Manifest.hit()`
/// hashes each entry's `bin_digest` sequentially and ignores `file_path`, rewriting those
/// entries to `0 <rel>` before deleting `build_work` enables cross-workspace reuse and
/// binds validation to each workspace's own files. Never deduplicate or reorder lines, and
/// only touch manifest format version `"0"` so future Zig format changes degrade safely.
pub fn relativizeZigCacheManifests(
    allocator: std.mem.Allocator,
    io: Io,
    zig_cache_dir: []const u8,
    build_work_dir: []const u8,
) !void {
    const canon_build_work = try commands.realPathOwned(allocator, io, build_work_dir);
    defer allocator.free(canon_build_work);
    const trimmed_root = std.mem.trimEnd(u8, canon_build_work, "/");
    if (trimmed_root.len == 0) return;

    const prefix_slash = try std.fmt.allocPrint(allocator, "{s}/", .{trimmed_root});
    defer allocator.free(prefix_slash);

    const h_dir = try Dir.path.join(allocator, &.{ zig_cache_dir, "h" });
    defer allocator.free(h_dir);

    var h_handle = Dir.cwd().openDir(io, h_dir, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer h_handle.close(io);

    var it = h_handle.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".txt")) continue;

        const bytes = try h_handle.readFileAlloc(io, entry.name, allocator, .limited(64 * 1024 * 1024));
        defer allocator.free(bytes);

        var lines = std.mem.splitScalar(u8, bytes, '\n');
        const first_raw = lines.next() orelse continue;
        const first = std.mem.trimEnd(u8, first_raw, "\r");
        if (!std.mem.eql(u8, first, "0")) continue;

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try out.appendSlice(allocator, "0\n");

        var changed = false;
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) {
                if (lines.index == null) break;
                try out.append(allocator, '\n');
                continue;
            }
            var tok = std.mem.tokenizeScalar(u8, line, ' ');
            const size_s = tok.next();
            const inode_s = tok.next();
            const mtime_s = tok.next();
            const digest_s = tok.next();
            const prefix_s = tok.next();
            const file_path = tok.rest();
            if (size_s != null and inode_s != null and mtime_s != null and
                digest_s != null and digest_s.?.len == 32 and
                prefix_s != null and std.mem.eql(u8, prefix_s.?, "0") and
                std.mem.startsWith(u8, file_path, prefix_slash))
            {
                const rel = file_path[prefix_slash.len..];
                if (rel.len > 0 and rel[0] != '/') {
                    const rewritten = try std.fmt.allocPrint(allocator, "{s} {s} {s} {s} 0 {s}\n", .{
                        size_s.?, inode_s.?, mtime_s.?, digest_s.?, rel,
                    });
                    defer allocator.free(rewritten);
                    try out.appendSlice(allocator, rewritten);
                    changed = true;
                    continue;
                }
            }
            try out.appendSlice(allocator, line);
            try out.append(allocator, '\n');
        }

        if (changed) {
            try h_handle.writeFile(io, .{ .sub_path = entry.name, .data = out.items });
        }
    }
}

fn cmdWarmZig(
    env: commands.ExecEnv,
    args: args_mod.WarmArgs,
    t_cmd: []const u8,
    ctx: *commands.RepoCtx,
    ws_opt: ?*store.WorkspaceRecord,
    source_label: []const u8,
    cfg_val: core.MetafsConfig,
    base_sha: [40]u8,
) core.ExitCode {
    const a = env.allocator;
    const eff_step: []const u8 = args.step orelse cfg_val.adapters.zig.warm_step;
    const eff_optimize: []const u8 = core.effectiveZigOptimize(args.optimize orelse cfg_val.adapters.zig.warm_optimize);
    const eff_target = optNonEmpty(args.target_triple orelse cfg_val.adapters.zig.warm_target);

    const zig_ver_owned = exec_env.probeZigVersion(a, env.io, env.environ_map);
    defer if (zig_ver_owned) |v| a.free(v);
    if (!env.dry_run and zig_ver_owned == null) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "zig not found in PATH", false, "install zig and retry");
    }
    const zig_version: []const u8 = zig_ver_owned orelse "unknown";

    const warm_key = adapter.computeZigWarmKeyV2(.{
        .zig_version = zig_version,
        .optimize = eff_optimize,
        .target_triple = eff_target,
    });

    const preview_final_dir = Dir.path.join(a, &.{ ctx.repo_store, "warm", "zig-warm-cache", &warm_key }) catch return .general_error;
    defer a.free(preview_final_dir);

    const warm_global_max = store.computeGlobalMaxJobs(store.probeHostResources(), cfg_val.build.mem_per_job_mb);
    const lease_mode: store.LeaseMode = if (args.no_slot) .unpooled else .pooled;

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    effects.addFacet(a, .ephemeral) catch {};
    effects.addRuntimePath(a, preview_final_dir) catch {};

    const ws_node_id_opt: ?[]const u8 = if (ws_opt) |ws| ws.node_id else null;
    if (env.dry_run) {
        if (ws_opt) |ws| {
            const ws_token: []const u8 = ws.host_alloc_token orelse ws.node_id;
            if (store.hasActiveBuildLeases(ctx.resDb(), ws_token) catch false) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before warming cache");
            }
        }
        const preview_jobs = store.computeGrantedJobs(lease_mode, warm_global_max, warm_global_max, args.jobs, cfg_val.build.max_jobs_per_ws);
        var preview_argv = buildWarmZigArgv(a, eff_step, eff_optimize, eff_target, preview_jobs) catch return .general_error;
        defer preview_argv.deinit(a);
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                .adapter = "zig",
                .source = source_label,
                .node_id = ws_node_id_opt,
                .warm_key = &warm_key,
                .source_commit_sha = &base_sha,
                .cache_dir = preview_final_dir,
                .step = eff_step,
                .optimize = eff_optimize,
                .target_triple = eff_target,
                .provenance = warm_provenance,
                .zig_version = @as(?[]const u8, null),
                .zig_argv = preview_argv.argv,
            }, effects.build(), &.{});
        }
        env.stdout.print("dry-run sys warm {s} -> {s}\n", .{ source_label, preview_final_dir }) catch return .general_error;
        return .ok;
    }

    if (ws_opt) |ws| {
        if (verifyWarmReadyAndNoActiveLeases(a, env, ctx, ws, t_cmd)) |code| return code;
    }

    var slot_guard = switch (WarmSlotGuard.acquire(a, env, ctx, ws_opt, cfg_val.build, args, t_cmd, warm_global_max, lease_mode)) {
        .ok => |g| g,
        .exit_code => |code| return code,
    };
    defer slot_guard.finalize(env, ctx);

    var staging = switch (WarmStaging.initAndCheckoutB0(a, env, ctx, ws_node_id_opt, "zig-warm-cache", base_sha, t_cmd)) {
        .ok => |s| s,
        .exit_code => |code| return code,
    };
    defer staging.deinit(a, env, ctx, &slot_guard);

    const fresh_cache = Dir.path.join(a, &.{ staging.build_work, ".zig-cache" }) catch return .general_error;
    defer a.free(fresh_cache);

    const cache_root = exec_env.ensureCacheRoot(a, env.io, ctx.repo_store) catch return .general_error;
    defer a.free(cache_root);
    const zig_global = Dir.path.join(a, &.{ cache_root, "zig-global" }) catch return .general_error;
    defer a.free(zig_global);
    Dir.cwd().createDirPath(env.io, zig_global) catch return .general_error;

    var zig_argv = buildWarmZigArgv(a, eff_step, eff_optimize, eff_target, @max(@as(u32, 1), slot_guard.jobs_granted)) catch return .general_error;
    defer zig_argv.deinit(a);

    var warm_env = env.environ_map.clone(a) catch return .general_error;
    defer warm_env.deinit();
    exec_env.scrubGitEnvAndSetCeiling(&warm_env, staging.tmp_dir) catch return .general_error;
    warm_env.put("ZIG_GLOBAL_CACHE_DIR", zig_global) catch return .general_error;
    warm_env.put("ZIG_LOCAL_CACHE_DIR", fresh_cache) catch return .general_error;

    var bind_ctx: exec_env.SlotBindCtx = .{
        .io = env.io,
        .db = ctx.resDb(),
        .locks_dir = ctx.res_locks_dir,
        .slot_id = slot_guard.slot_id,
        .out_child_pgid = &slot_guard.child_pgid,
    };
    const build_res = exec_env.spawnWithLaunchBarrier(a, env.io, .{
        .argv = zig_argv.argv,
        .cwd = staging.build_work,
        .env_map = &warm_env,
        .install_signals = !builtin.is_test,
        .bind_ctx = &bind_ctx,
        .bind_cb = exec_env.bindSlotCb,
    }) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "warm zig build failed to launch", false, "ensure zig is installed", &.{});
    };
    slot_guard.child_pgid = build_res.child_pgid;
    if (build_res.exit_code != 0) {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "clean-B0 zig build failed", false, "fix build errors and retry", &.{});
    }

    const fc_stat = Dir.cwd().statFile(env.io, fresh_cache, .{ .follow_symlinks = false }) catch null;
    if (fc_stat == null or fc_stat.?.kind != .directory) {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "clean-B0 zig build produced no .zig-cache directory", false, "", &.{});
    }
    cow.removeSubtree(fresh_cache, "tmp") catch {};
    relativizeZigCacheManifests(a, env.io, fresh_cache, staging.build_work) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "failed to relativize warm zig cache manifests", false, "", &.{});
    };

    const max_bytes = std.math.mul(u64, cfg_val.build.warm_max_mb, 1024 * 1024) catch std.math.maxInt(u64);
    const size_bytes = pruneZigCacheToBudget(a, env.io, fresh_cache, max_bytes) catch 0;

    const tmp_cache = Dir.path.join(a, &.{ staging.tmp_dir, ".zig-cache" }) catch return .general_error;
    defer a.free(tmp_cache);

    Dir.renameAbsolute(fresh_cache, tmp_cache, env.io) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "failed to stage warm zig cache directory", false, "", &.{});
    };
    cow.removeSubtree(staging.tmp_dir, "build_work") catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "failed to remove temporary warm build_work directory", false, "", &.{});
    };

    const now = commands.nowMs(env.io);
    const manifest: ZigWarmManifest = .{
        .schema_version = 3,
        .adapter = "zig",
        .provenance = warm_provenance,
        .warm_key = &warm_key,
        .source_commit_sha = &base_sha,
        .zig_version = zig_version,
        .step = eff_step,
        .optimize = eff_optimize,
        .target_triple = eff_target,
        .size_bytes = size_bytes,
        .created_at_ms = now,
    };
    const manifest_json = std.json.Stringify.valueAlloc(a, manifest, .{}) catch return .general_error;
    defer a.free(manifest_json);

    const final_dir = staging.promoteAtomic(a, env, ctx, &warm_key, manifest_json, max_bytes) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "failed to promote warm zig cache atomically", false, "", &.{});
    };
    defer a.free(final_dir);

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, staging.op_id, false, .{
            .adapter = "zig",
            .source = source_label,
            .node_id = ws_node_id_opt,
            .warm_key = &warm_key,
            .source_commit_sha = &base_sha,
            .cache_dir = final_dir,
            .step = eff_step,
            .optimize = eff_optimize,
            .target_triple = eff_target,
            .provenance = warm_provenance,
            .size_bytes = size_bytes,
            .zig_version = zig_version,
            .zig_argv = zig_argv.argv,
        }, effects.build(), &.{});
    }
    env.stdout.print("warmed {s} -> {s} [key={s}]\n", .{ source_label, final_dir, warm_key[0..12] }) catch return .general_error;
    return .ok;
}

test "relativizeZigCacheManifests rewrites only v0 prefix-0 build_work paths idempotently" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const build_work = try Dir.path.join(gpa, &.{ tmp_abs, "build work" });
    defer gpa.free(build_work);
    const cache_dir = try Dir.path.join(gpa, &.{ tmp_abs, ".zig-cache" });
    defer gpa.free(cache_dir);
    const h_dir = try Dir.path.join(gpa, &.{ cache_dir, "h" });
    defer gpa.free(h_dir);
    try Dir.cwd().createDirPath(io, build_work);
    try Dir.cwd().createDirPath(io, h_dir);

    const d = "0123456789abcdef0123456789abcdef";
    const v0_in = try std.fmt.allocPrint(gpa,
        \\0
        \\10 1 100 {s} 0 {s}/src/my file.zig
        \\20 2 200 {s} 0 src/main.zig
        \\30 3 300 {s} 0 /usr/include/stdio.h
        \\40 4 400 {s} 1 std/std.zig
        \\50 5 500 {s} 2 o/abc/dependencies.zig
        \\
    , .{ d, build_work, d, d, d, d });
    defer gpa.free(v0_in);
    const v0_expected = try std.fmt.allocPrint(gpa,
        \\0
        \\10 1 100 {s} 0 src/my file.zig
        \\20 2 200 {s} 0 src/main.zig
        \\30 3 300 {s} 0 /usr/include/stdio.h
        \\40 4 400 {s} 1 std/std.zig
        \\50 5 500 {s} 2 o/abc/dependencies.zig
        \\
    , .{ d, d, d, d, d });
    defer gpa.free(v0_expected);
    const v1_in = try std.fmt.allocPrint(gpa,
        \\1
        \\10 1 100 {s} 0 {s}/src/main.zig
        \\
    , .{ d, build_work });
    defer gpa.free(v1_in);

    const v0_path = try Dir.path.join(gpa, &.{ h_dir, "v0.txt" });
    defer gpa.free(v0_path);
    const v1_path = try Dir.path.join(gpa, &.{ h_dir, "v1.txt" });
    defer gpa.free(v1_path);
    try Dir.cwd().writeFile(io, .{ .sub_path = v0_path, .data = v0_in });
    try Dir.cwd().writeFile(io, .{ .sub_path = v1_path, .data = v1_in });

    try relativizeZigCacheManifests(gpa, io, cache_dir, build_work);
    const v0_after1 = try Dir.cwd().readFileAlloc(io, v0_path, gpa, .limited(1024 * 1024));
    defer gpa.free(v0_after1);
    const v1_after1 = try Dir.cwd().readFileAlloc(io, v1_path, gpa, .limited(1024 * 1024));
    defer gpa.free(v1_after1);
    try std.testing.expectEqualStrings(v0_expected, v0_after1);
    try std.testing.expectEqualStrings(v1_in, v1_after1);

    // Idempotency check.
    try relativizeZigCacheManifests(gpa, io, cache_dir, build_work);
    const v0_after2 = try Dir.cwd().readFileAlloc(io, v0_path, gpa, .limited(1024 * 1024));
    defer gpa.free(v0_after2);
    try std.testing.expectEqualStrings(v0_expected, v0_after2);
}

test "detectZigBuildFlagsFromArgv and argvInvokesZig handle direct, shell-wrapped, and non-zig commands" {
    const gpa = std.testing.allocator;
    var d1 = detectZigBuildFlagsFromArgv(gpa, &.{ "zig", "build" });
    defer d1.deinit(gpa);
    try std.testing.expect(!d1.conflict);
    try std.testing.expect(d1.optimize == null);
    try std.testing.expect(d1.target_triple == null);
    try std.testing.expect(argvInvokesZig(gpa, &.{ "zig", "build" }));

    var d2 = detectZigBuildFlagsFromArgv(gpa, &.{ "zig", "build", "-Doptimize=ReleaseSafe" });
    defer d2.deinit(gpa);
    try std.testing.expect(!d2.conflict);
    try std.testing.expectEqualStrings("ReleaseSafe", d2.optimize.?);

    var d3 = detectZigBuildFlagsFromArgv(gpa, &.{ "sh", "-c", "FOO=1 /opt/homebrew/bin/zig build -Doptimize=ReleaseFast -Dtarget=x86_64-linux-musl" });
    defer d3.deinit(gpa);
    try std.testing.expect(!d3.conflict);
    try std.testing.expectEqualStrings("ReleaseFast", d3.optimize.?);
    try std.testing.expectEqualStrings("x86_64-linux-musl", d3.target_triple.?);
    try std.testing.expect(argvInvokesZig(gpa, &.{ "sh", "-c", "FOO=1 /opt/homebrew/bin/zig build -Doptimize=ReleaseFast" }));
    try std.testing.expect(argvInvokesZig(gpa, &.{ "/opt/homebrew/bin/zig", "test" }));
    try std.testing.expect(!argvInvokesZig(gpa, &.{ "ls", "-la" }));
    try std.testing.expect(!argvInvokesZig(gpa, &.{ "sh", "-c", "echo zig && true" }));

    var d4 = detectZigBuildFlagsFromArgv(gpa, &.{ "sh", "-c", "zig build -Doptimize=Debug && zig build -Doptimize=ReleaseSafe" });
    defer d4.deinit(gpa);
    try std.testing.expect(d4.conflict);
}

test "pruneZigCacheToBudget uses true subtree file LRU without deleting h/<o_name>.txt and evictWarmBucketsToBudget respects keep_key" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    // 1. Create `o/aaaa` dir BEFORE `o/bbbb` dir, then rewrite `o/aaaa/a.o` AFTER `o/bbbb/b.o`.
    // File-level LRU must keep `o/aaaa`, evict `o/bbbb`, and NEVER delete `h/bbbb.txt`.
    const zcache = try Dir.path.join(gpa, &.{ root, "zc" });
    defer gpa.free(zcache);
    const dir_a = try Dir.path.join(gpa, &.{ zcache, "o", "aaaa" });
    defer gpa.free(dir_a);
    const dir_b = try Dir.path.join(gpa, &.{ zcache, "o", "bbbb" });
    defer gpa.free(dir_b);
    const h_dir = try Dir.path.join(gpa, &.{ zcache, "h" });
    defer gpa.free(h_dir);
    try Dir.cwd().createDirPath(io, dir_a);
    io.sleep(Io.Duration.fromMilliseconds(20), .awake) catch {};
    try Dir.cwd().createDirPath(io, dir_b);
    try Dir.cwd().createDirPath(io, h_dir);

    const buf_60 = [_]u8{'x'} ** 60;
    const file_a = try Dir.path.join(gpa, &.{ dir_a, "a.o" });
    defer gpa.free(file_a);
    const file_b = try Dir.path.join(gpa, &.{ dir_b, "b.o" });
    defer gpa.free(file_b);
    const h_b = try Dir.path.join(gpa, &.{ h_dir, "bbbb.txt" });
    defer gpa.free(h_b);

    try Dir.cwd().writeFile(io, .{ .sub_path = file_b, .data = &buf_60 });
    try Dir.cwd().writeFile(io, .{ .sub_path = h_b, .data = "keep-manifest" });
    io.sleep(Io.Duration.fromMilliseconds(25), .awake) catch {};
    try Dir.cwd().writeFile(io, .{ .sub_path = file_a, .data = &buf_60 });

    const after = try pruneZigCacheToBudget(gpa, io, zcache, 100);
    try std.testing.expect(after <= 100);
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, dir_b, .{}));
    _ = try Dir.cwd().statFile(io, dir_a, .{});
    _ = try Dir.cwd().statFile(io, h_b, .{});

    // 2. evictWarmBucketsToBudget deletes oldest sibling while protecting keep_key and .tmp-*.
    const warm_z = try Dir.path.join(gpa, &.{ root, "store", "warm", "zig-warm-cache" });
    defer gpa.free(warm_z);
    const e_old = try Dir.path.join(gpa, &.{ warm_z, "oldkey" });
    defer gpa.free(e_old);
    const e_keep = try Dir.path.join(gpa, &.{ warm_z, "keepkey" });
    defer gpa.free(e_keep);
    const e_tmp = try Dir.path.join(gpa, &.{ warm_z, ".tmp-live" });
    defer gpa.free(e_tmp);
    try Dir.cwd().createDirPath(io, e_old);
    try Dir.cwd().createDirPath(io, e_keep);
    try Dir.cwd().createDirPath(io, e_tmp);
    const m_old = try Dir.path.join(gpa, &.{ e_old, "manifest.json" });
    defer gpa.free(m_old);
    const m_keep = try Dir.path.join(gpa, &.{ e_keep, "manifest.json" });
    defer gpa.free(m_keep);
    try Dir.cwd().writeFile(io, .{ .sub_path = m_old, .data = "{\"size_bytes\":80,\"created_at_ms\":10}" });
    try Dir.cwd().writeFile(io, .{ .sub_path = m_keep, .data = "{\"size_bytes\":80,\"created_at_ms\":5}" });
    const repo_store = try Dir.path.join(gpa, &.{ root, "store" });
    defer gpa.free(repo_store);
    evictWarmBucketsToBudget(gpa, io, repo_store, 100, "zig-warm-cache", "keepkey");
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, e_old, .{}));
    _ = try Dir.cwd().statFile(io, e_keep, .{});
    _ = try Dir.cwd().statFile(io, e_tmp, .{});
}
