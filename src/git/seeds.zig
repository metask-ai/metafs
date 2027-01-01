//! Ignored seed discovery, ephemeral pattern filtering, and stat-first bounded `seeds_digest`
//! computation (`<= 4 MiB` single file, `<= 16 MiB` total, `<= 512` entries, depth `<= 64`).

const builtin = @import("builtin");
const std = @import("std");
const core = @import("core");
const index_reader = @import("index_reader.zig");
const runner = @import("runner.zig");
const worktree_fd = @import("worktree_fd.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_seed_hash_bytes: u64 = 1024 * 1024;
pub const max_seed_digest_file_bytes: u64 = 4 * 1024 * 1024;
pub const max_seed_digest_total_bytes: u64 = 16 * 1024 * 1024;
pub const max_seed_digest_entries: usize = 512;
pub const max_seed_digest_depth: usize = 64;
pub const default_ephemeral_patterns: []const []const u8 = &.{ "build/", "target/", ".zig-cache/", "zig-out/" };

var test_regular_bytes_read: if (builtin.is_test) u64 else void = if (builtin.is_test) 0 else {};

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

pub const SeedsDigestOutcome = union(enum) { complete: [64]u8, unavailable };

pub fn emptySeedsDigestHex() [64]u8 {
    var raw: [32]u8 = undefined;
    Sha256.hash("metafs-seeds-v2\x00", &raw, .{});
    return std.fmt.bytesToHex(raw, .lower);
}

pub fn freeSeedEntries(allocator: std.mem.Allocator, entries: []SeedEntry) void {
    for (entries) |*entry| entry.deinit(allocator);
    allocator.free(entries);
}

pub const matchesPathPattern = core.policy_match.matchesPattern;
pub const matchesAnyPattern = core.policy_match.matchesAnyPattern;

pub fn isBuiltinReservedSeedPath(norm: []const u8) bool {
    return core.policy_match.isBuiltinReservedRootPath(norm);
}

fn filterSeedRelPath(raw_rel: []const u8, ephemeral_patterns: []const []const u8) ?[]const u8 {
    if (raw_rel.len == 0 or raw_rel[0] == '/') return null;
    const norm = core.policy_match.validateSafeRelPath(raw_rel) orelse return null;
    return if (isBuiltinReservedSeedPath(norm) or matchesAnyPattern(norm, ephemeral_patterns)) null else norm;
}

fn computeFileSha256HexAt(io: Io, parent_dir: Dir, leaf: []const u8, max_bytes: u64, out_size: ?*u64) !?[64]u8 {
    const file = parent_dir.openFile(io, leaf, .{ .mode = .read_only, .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop, error.IsDir, error.AccessDenied => return null,
        else => return err,
    };
    defer file.close(io);
    const fst = file.stat(io) catch return null;
    if (fst.kind != .file or fst.size > max_bytes) return null;
    var hasher = Sha256.init(.{});
    var read_buf: [8192]u8 = undefined;
    var chunk: [8192]u8 = undefined;
    var fr = file.reader(io, &read_buf);
    var total_read: u64 = 0;
    while (true) {
        const n = fr.interface.readSliceShort(&chunk) catch return null;
        if (n == 0) break;
        if (comptime builtin.is_test) test_regular_bytes_read += n;
        total_read += n;
        if (total_read > max_bytes) return null;
        hasher.update(chunk[0..n]);
    }
    if (out_size) |sz| sz.* = total_read;
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// Discovers ignored local seed entries inside `env.work_tree` plus explicit `seed_include` paths.
pub fn scanIgnoredSeeds(allocator: std.mem.Allocator, io: Io, env: runner.GitEnv, seed_include: []const []const u8, ephemeral_patterns: []const []const u8) ![]SeedEntry {
    var res = try runner.runExtGit(allocator, io, env, &.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z" }, true);
    defer res.deinit(allocator);
    if (res.exit_code != 0) return error.GitFailed;
    var work_root = try worktree_fd.openRootDirNoFollow(io, env.work_tree);
    defer work_root.close(io);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    var entries: std.ArrayList(SeedEntry) = .empty;
    errdefer {
        for (entries.items) |*e| e.deinit(allocator);
        entries.deinit(allocator);
    }
    var it = std.mem.splitScalar(u8, res.stdout, 0);
    while (it.next()) |raw| if (raw.len > 0) try appendSeedCandidate(allocator, io, work_root, raw, ephemeral_patterns, &seen, &entries);
    for (seed_include) |raw| if (raw.len > 0) try appendSeedCandidate(allocator, io, work_root, raw, ephemeral_patterns, &seen, &entries);
    return entries.toOwnedSlice(allocator);
}

fn appendSeedCandidate(allocator: std.mem.Allocator, io: Io, work_root: Dir, raw_rel: []const u8, ephemeral_patterns: []const []const u8, seen: *std.StringHashMapUnmanaged(void), entries: *std.ArrayList(SeedEntry)) !void {
    const norm = filterSeedRelPath(raw_rel, ephemeral_patterns) orelse return;
    if (seen.contains(norm)) return;
    var ph = worktree_fd.openParentDirNoFollow(io, work_root, norm) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymlinkEscape, error.SymLinkLoop, error.AccessDenied => return,
        else => return err,
    };
    defer ph.deinit(io);
    const st = ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop, error.AccessDenied => return,
        else => return err,
    };
    const entry_kind: core.SeedEntryKind = switch (st.kind) {
        .sym_link => .symlink,
        .directory => .dir,
        .file => .file,
        else => return,
    };
    const sha256: ?[64]u8 = if (entry_kind == .file and st.size <= max_seed_hash_bytes) try computeFileSha256HexAt(io, ph.dir, ph.leaf, max_seed_hash_bytes, null) else null;
    const rel_copy = try allocator.dupe(u8, norm);
    errdefer allocator.free(rel_copy);
    try seen.put(allocator, rel_copy, {});
    try entries.append(allocator, .{ .rel_path = rel_copy, .entry_kind = entry_kind, .size_bytes = if (entry_kind == .file) st.size else null, .mtime_ns = @intCast(st.mtime.toNanoseconds()), .mode = @intCast(st.permissions.toMode()), .sha256 = sha256 });
}

const DigestItem = struct { rel_path: []const u8, kind: u8, mode: u32, size: u64, sha_hex: [64]u8 };

fn checkResolvedTargetReal(canon: []const u8, work_real: []const u8) bool {
    const inside = if (std.mem.eql(u8, work_real, "/")) canon.len > 0 and canon[0] == '/' else canon.len >= work_real.len and std.mem.eql(u8, canon[0..work_real.len], work_real) and (canon.len == work_real.len or canon[work_real.len] == '/');
    if (!inside) return false;
    const tail = if (canon.len > work_real.len) std.mem.trimStart(u8, canon[work_real.len..], "/") else "";
    return !(tail.len > 0 and isBuiltinReservedSeedPath(tail));
}

fn validateSeedSymlink(arena: std.mem.Allocator, io: Io, work_real: []const u8, rel_path: []const u8, raw_target: []const u8) bool {
    if (raw_target.len == 0 or std.mem.indexOfScalar(u8, raw_target, 0) != null) return false;
    const lex = (if (Dir.path.dirname(rel_path)) |pdir| Dir.path.resolve(arena, &.{ work_real, pdir, raw_target }) else Dir.path.resolve(arena, &.{ work_real, raw_target })) catch return false;
    if (!checkResolvedTargetReal(lex, work_real)) return false;
    const abs_link = Dir.path.join(arena, &.{ work_real, rel_path }) catch return false;
    if (Dir.cwd().realPathFileAlloc(io, abs_link, arena)) |canon| return checkResolvedTargetReal(canon, work_real) else |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            var cur: []const u8 = lex;
            while (Dir.path.dirname(cur)) |anc| : (cur = anc) {
                if (Dir.cwd().realPathFileAlloc(io, anc, arena)) |cp| return checkResolvedTargetReal(cp, work_real) else |ae| if (ae != error.FileNotFound and ae != error.NotDir) return false;
                if (std.mem.eql(u8, anc, cur)) break;
            }
            return false;
        },
        else => return false,
    }
}

const DigestWalkCtx = struct {
    arena: std.mem.Allocator,
    io: Io,
    work_tree: []const u8,
    work_root: Dir,
    work_real: ?[]const u8 = null,
    ephemeral_patterns: []const []const u8,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    items: std.ArrayList(DigestItem) = .empty,
    total_bytes: u64 = 0,
};

fn recordDigestNode(ctx: *DigestWalkCtx, norm: []const u8, parent_dir: Dir, leaf: []const u8, depth: usize, allow_missing: bool) !bool {
    if (depth > max_seed_digest_depth) return false;
    const st = parent_dir.statFile(ctx.io, leaf, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => allow_missing,
        else => false,
    };
    if (ctx.items.items.len >= max_seed_digest_entries) return false;
    const mode: u32 = if (comptime builtin.os.tag == .windows) 0 else @as(u32, @intCast(st.permissions.toMode())) & 0o777;
    const key = try ctx.arena.dupe(u8, norm);

    switch (st.kind) {
        .file => {
            if (st.size > max_seed_digest_file_bytes or ctx.total_bytes + st.size > max_seed_digest_total_bytes) return false;
            ctx.total_bytes += st.size;
            try ctx.seen.put(ctx.arena, key, {});
            try ctx.items.append(ctx.arena, .{ .rel_path = key, .kind = 'F', .mode = mode, .size = st.size, .sha_hex = undefined });
            return true;
        },
        .sym_link => {
            var lbuf: [Dir.max_path_bytes]u8 = undefined;
            const n = parent_dir.readLink(ctx.io, leaf, &lbuf) catch return false;
            if (ctx.work_real == null) ctx.work_real = Dir.cwd().realPathFileAlloc(ctx.io, ctx.work_tree, ctx.arena) catch return false;
            if (!validateSeedSymlink(ctx.arena, ctx.io, ctx.work_real.?, key, lbuf[0..n])) return false;
            var raw_sha: [32]u8 = undefined;
            Sha256.hash(lbuf[0..n], &raw_sha, .{});
            try ctx.seen.put(ctx.arena, key, {});
            try ctx.items.append(ctx.arena, .{ .rel_path = key, .kind = 'L', .mode = mode, .size = n, .sha_hex = std.fmt.bytesToHex(raw_sha, .lower) });
            return true;
        },
        .directory => {
            var sub = parent_dir.openDir(ctx.io, leaf, .{ .iterate = true, .follow_symlinks = false }) catch return false;
            defer sub.close(ctx.io);
            try ctx.seen.put(ctx.arena, key, {});
            try ctx.items.append(ctx.arena, .{ .rel_path = key, .kind = 'D', .mode = mode, .size = 0, .sha_hex = [_]u8{'0'} ** 64 });
            var iter = sub.iterate();
            while (try iter.next(ctx.io)) |entry| {
                if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
                const child_rel = try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ key, entry.name });
                if (core.policy_match.validateSafeRelPath(child_rel) == null) return false;
                if (matchesAnyPattern(child_rel, ctx.ephemeral_patterns) or ctx.seen.contains(child_rel)) continue;
                if (!try recordDigestNode(ctx, child_rel, sub, entry.name, depth + 1, false)) return false;
            }
            return true;
        },
        else => return false,
    }
}

fn addTopLevelDigestCandidate(ctx: *DigestWalkCtx, raw_rel: []const u8) !bool {
    const norm = filterSeedRelPath(raw_rel, ctx.ephemeral_patterns) orelse return true;
    if (ctx.seen.contains(norm)) return true;
    var ph = worktree_fd.openParentDirNoFollow(ctx.io, ctx.work_root, norm) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => true,
        error.SymlinkEscape, error.SymLinkLoop, error.AccessDenied => false,
        else => err,
    };
    defer ph.deinit(ctx.io);
    return recordDigestNode(ctx, norm, ph.dir, ph.leaf, std.mem.count(u8, norm, "/") + 1, true);
}

/// Stat-first tight-budget content digest over git-ignored non-ephemeral local seeds + `seed_include`.
pub fn computeSeedsDigest(allocator: std.mem.Allocator, io: Io, env: runner.GitEnv, seed_include: []const []const u8) !SeedsDigestOutcome {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ls_stdout: ?[]const u8 = null;
    var skip_git_ls = false;
    if (index_reader.parseIndexUnverified(arena, io, env)) |fp| {
        const scan = try index_reader.scanWorkTree(arena, io, env, &fp);
        if (!scan.needs_fallback) {
            if (scan.untracked.len == 0) {
                if (seed_include.len == 0) return .{ .complete = emptySeedsDigestHex() };
                skip_git_ls = true;
            } else if (scan.untracked.len <= 64) {
                var args: std.ArrayList([]const u8) = .empty;
                try args.appendSlice(arena, &.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z", "--" });
                var bytes: usize = 0;
                var ok = true;
                for (scan.untracked) |u| {
                    if (u.rel_path.len == 0 or std.mem.indexOfScalar(u8, u.rel_path, 0) != null) ok = false;
                    bytes += u.rel_path.len + 1;
                    try args.append(arena, u.rel_path);
                }
                if (ok and bytes <= 32 * 1024) {
                    const r = try runner.runExtGitLiteral(arena, io, env, args.items, true);
                    if (r.exit_code == 0) ls_stdout = r.stdout;
                }
            }
        }
    }
    if (!skip_git_ls and ls_stdout == null) {
        const r = try runner.runExtGit(arena, io, env, &.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z" }, true);
        if (r.exit_code != 0) return error.GitFailed;
        ls_stdout = r.stdout;
    }

    var work_root = worktree_fd.openRootDirNoFollow(io, env.work_tree) catch return .unavailable;
    defer work_root.close(io);
    var ctx: DigestWalkCtx = .{ .arena = arena, .io = io, .work_tree = env.work_tree, .work_root = work_root, .ephemeral_patterns = env.ephemeral_excludes };
    if (ls_stdout) |raw_ls| {
        var it = std.mem.splitScalar(u8, raw_ls, 0);
        while (it.next()) |raw| if (raw.len > 0 and !try addTopLevelDigestCandidate(&ctx, raw)) return .unavailable;
    }
    for (seed_include) |raw| if (raw.len > 0 and !try addTopLevelDigestCandidate(&ctx, raw)) return .unavailable;
    if (ctx.items.items.len == 0) return .{ .complete = emptySeedsDigestHex() };

    std.mem.sortUnstable(DigestItem, ctx.items.items, {}, struct {
        fn lt(_: void, a: DigestItem, b: DigestItem) bool {
            return std.mem.lessThan(u8, a.rel_path, b.rel_path);
        }
    }.lt);

    var outer = Sha256.init(.{});
    outer.update("metafs-seeds-v2\x00");
    var read_total: u64 = 0;
    for (ctx.items.items) |it| {
        var sha_hex = it.sha_hex;
        if (it.kind == 'F') {
            var ph = worktree_fd.openParentDirNoFollow(io, work_root, it.rel_path) catch return .unavailable;
            defer ph.deinit(io);
            var actual_sz: u64 = 0;
            sha_hex = (try computeFileSha256HexAt(io, ph.dir, ph.leaf, max_seed_digest_file_bytes, &actual_sz)) orelse return .unavailable;
            if (actual_sz != it.size or read_total + actual_sz > max_seed_digest_total_bytes) return .unavailable;
            read_total += actual_sz;
        }
        var len_buf: [4]u8 = undefined;
        var tail_hdr: [13]u8 = undefined;
        std.mem.writeInt(u32, &len_buf, @intCast(it.rel_path.len), .little);
        tail_hdr[0] = it.kind;
        std.mem.writeInt(u32, tail_hdr[1..5], it.mode, .little);
        std.mem.writeInt(u64, tail_hdr[5..13], it.size, .little);
        outer.update(&len_buf);
        outer.update(it.rel_path);
        outer.update(&tail_hdr);
        outer.update(&sha_hex);
    }
    var raw_out: [32]u8 = undefined;
    outer.final(&raw_out);
    return .{ .complete = std.fmt.bytesToHex(raw_out, .lower) };
}

test "computeSeedsDigest: 0-spawn fast path, empty dir 'D', ephemeral skip, symlink confinement, FIFO, and 0-bytes-read stat-first budgets" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    {
        var r1 = try runner.runGitInCwd(gpa, io, root, &.{ "init", "-b", "main" }, false);
        defer r1.deinit(gpa);
        try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = ".env.local\nsecrets/\nempty_ign/\n*.ign\n.zig-cache/\nbig/\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "src.zig", .data = "pub const x = 1;\n" });
        var r2 = try runner.runGitInCwd(gpa, io, root, &.{ "add", ".gitignore", "src.zig" }, false);
        defer r2.deinit(gpa);
        var r3 = try runner.runGitInCwd(gpa, io, root, &.{ "-c", "user.name=T", "-c", "user.email=t@t", "commit", "-m", "init" }, false);
        defer r3.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r3.exit_code);
    }

    const git_dir = try Dir.path.join(gpa, &.{ root, ".git" });
    defer gpa.free(git_dir);
    const idx_path = try Dir.path.join(gpa, &.{ git_dir, "index" });
    defer gpa.free(idx_path);
    const env: runner.GitEnv = .{ .git_dir = git_dir, .work_tree = root, .index_file = idx_path, .ephemeral_excludes = &.{".zig-cache/"} };

    try tmp.dir.createDirPath(io, ".zig-cache/o/123");
    try tmp.dir.writeFile(io, .{ .sub_path = ".zig-cache/o/123/huge.o", .data = "ephemeral-bytes" });
    const d_empty = try computeSeedsDigest(gpa, io, env, &.{});
    try std.testing.expectEqualStrings(&emptySeedsDigestHex(), &d_empty.complete);

    try tmp.dir.createDirPath(io, "empty_ign");
    const d_dir = try computeSeedsDigest(gpa, io, env, &.{});
    try std.testing.expect(!std.mem.eql(u8, &d_empty.complete, &d_dir.complete));

    try tmp.dir.writeFile(io, .{ .sub_path = ".env.local", .data = "A=1\n" });
    const d_env1 = try computeSeedsDigest(gpa, io, env, &.{});
    try tmp.dir.writeFile(io, .{ .sub_path = ".env.local", .data = "A=2\n" });
    const d_env2 = try computeSeedsDigest(gpa, io, env, &.{});
    try std.testing.expect(!std.mem.eql(u8, &d_dir.complete, &d_env1.complete));
    try std.testing.expect(!std.mem.eql(u8, &d_env1.complete, &d_env2.complete));

    try tmp.dir.symLink(io, "src.zig", "ok.ign", .{});
    const d_sym = try computeSeedsDigest(gpa, io, env, &.{});
    try std.testing.expect(d_sym == .complete and !std.mem.eql(u8, &d_env2.complete, &d_sym.complete));

    try tmp.dir.symLink(io, "../outside", "escape.ign", .{});
    test_regular_bytes_read = 0;
    try std.testing.expect((try computeSeedsDigest(gpa, io, env, &.{})) == .unavailable);
    try std.testing.expectEqual(@as(u64, 0), test_regular_bytes_read);
    try tmp.dir.deleteFile(io, "escape.ign");

    try tmp.dir.symLink(io, ".git/HEAD", "git_escape.ign", .{});
    test_regular_bytes_read = 0;
    try std.testing.expect((try computeSeedsDigest(gpa, io, env, &.{})) == .unavailable);
    try std.testing.expectEqual(@as(u64, 0), test_regular_bytes_read);
    try tmp.dir.deleteFile(io, "git_escape.ign");

    try tmp.dir.createDirPath(io, "big");
    {
        const f = try tmp.dir.createFile(io, "big/over4m.bin", .{});
        defer f.close(io);
        try f.setLength(io, max_seed_digest_file_bytes + 1);
    }
    test_regular_bytes_read = 0;
    try std.testing.expect((try computeSeedsDigest(gpa, io, env, &.{})) == .unavailable);
    try std.testing.expectEqual(@as(u64, 0), test_regular_bytes_read);
    try tmp.dir.deleteFile(io, "big/over4m.bin");

    for (0..5) |idx| {
        var nbuf: [32]u8 = undefined;
        const p = try std.fmt.bufPrint(&nbuf, "big/part_{d}.bin", .{idx});
        const f = try tmp.dir.createFile(io, p, .{});
        defer f.close(io);
        try f.setLength(io, 3_500_000);
    }
    test_regular_bytes_read = 0;
    try std.testing.expect((try computeSeedsDigest(gpa, io, env, &.{})) == .unavailable);
    try std.testing.expectEqual(@as(u64, 0), test_regular_bytes_read);
    try tmp.dir.deleteTree(io, "big");

    try tmp.dir.createDirPath(io, "secrets");
    for (0..513) |idx| {
        var nbuf: [40]u8 = undefined;
        const p = try std.fmt.bufPrint(&nbuf, "secrets/f_{d}.key", .{idx});
        try tmp.dir.writeFile(io, .{ .sub_path = p, .data = "k" });
    }
    test_regular_bytes_read = 0;
    try std.testing.expect((try computeSeedsDigest(gpa, io, env, &.{})) == .unavailable);
    try std.testing.expectEqual(@as(u64, 0), test_regular_bytes_read);
    try tmp.dir.deleteTree(io, "secrets");

    if (comptime builtin.os.tag != .windows) {
        try tmp.dir.createDirPath(io, "secrets");
        const fifo_abs = try Dir.path.join(gpa, &.{ root, "secrets", "pipe.ign" });
        defer gpa.free(fifo_abs);
        if (std.process.run(gpa, io, .{ .argv = &.{ "mkfifo", fifo_abs } }) catch null) |res| {
            defer {
                gpa.free(res.stdout);
                gpa.free(res.stderr);
            }
            if (res.term == .exited and res.term.exited == 0) {
                test_regular_bytes_read = 0;
                try std.testing.expect((try computeSeedsDigest(gpa, io, env, &.{})) == .unavailable);
                try std.testing.expectEqual(@as(u64, 0), test_regular_bytes_read);
                test_regular_bytes_read = 0;
                try std.testing.expect((try computeSeedsDigest(gpa, io, env, &.{"secrets/pipe.ign"})) == .unavailable);
                try std.testing.expectEqual(@as(u64, 0), test_regular_bytes_read);
                try tmp.dir.deleteTree(io, "secrets");
            }
        }
    }
}
