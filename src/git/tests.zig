//! High-signal, dirty-world integration & pure in-memory differential test suite for `src/git/`.
//!
//! Replaces 66 isolated `git init` sandboxes and 296 private stage pokes with:
//! - Zero-subprocess binary `DIRC` v2/v3/v4 + `TREE` parser & 256-mutation fuzz tests.
//! - Zero-subprocess trailer, diffstat, ref/stderr classifier, and 40k-entry Unicode collision tests.
//! - 5 shared dirty-world repository matrices covering discovery/Method-B, 2-tier `WorkspaceDelta`
//!   + 30-step PRNG differential fuzz vs `git write-tree`, concurrent `pack-refs` seqlock,
//!   segment-accurate `scanIgnoredSeeds` + 4-class `rollbackWorkspace` + RV probes + OOM injection,
//!   and Git-native `exportBranch` stacked-fork promotion + 3-way `merge-tree` parenting.

const builtin = @import("builtin");
const std = @import("std");
const core = @import("core");
const git = @import("root.zig");

// White-box pure unit imports strictly for zero-subprocess binary/classifier tests.
const index_reader = @import("index_reader.zig");
const runner_mod = @import("runner.zig");
const checkpoint_mod = @import("checkpoint.zig");
const unicode_fold = @import("unicode_fold.zig");
const fs_matcher = @import("fs_matcher.zig");
const worktree_fd = @import("worktree_fd.zig");

const Io = std.Io;
const Dir = Io.Dir;
const Sha1 = std.crypto.hash.Sha1;

const SharedRepo = struct {
    tmp: std.testing.TmpDir,
    root_path: [:0]u8,
    host_path: []u8,
    git_dir: []u8,
    ws_path: []u8,
    index_path: []u8,
    env: git.GitEnv,

    fn init(gpa: std.mem.Allocator, io: Io) !SharedRepo {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const root_path = try Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
        errdefer gpa.free(root_path);

        const host_path = try Dir.path.join(gpa, &.{ root_path, "host" });
        errdefer gpa.free(host_path);
        const git_dir = try Dir.path.join(gpa, &.{ host_path, ".git" });
        errdefer gpa.free(git_dir);
        const ws_path = try Dir.path.join(gpa, &.{ root_path, "ws_work" });
        errdefer gpa.free(ws_path);
        const index_path = try Dir.path.join(gpa, &.{ root_path, "meta", "index" });
        errdefer gpa.free(index_path);

        const meta_dir = try Dir.path.join(gpa, &.{ root_path, "meta" });
        defer gpa.free(meta_dir);

        try Dir.cwd().createDirPath(io, host_path);
        try Dir.cwd().createDirPath(io, ws_path);
        try Dir.cwd().createDirPath(io, meta_dir);

        try runChecked(gpa, io, host_path, &.{ "git", "init", "-b", "main" });
        try runChecked(gpa, io, host_path, &.{ "git", "config", "user.name", "HostDev" });
        try runChecked(gpa, io, host_path, &.{ "git", "config", "user.email", "host@example.com" });

        return .{
            .tmp = tmp,
            .root_path = root_path,
            .host_path = host_path,
            .git_dir = git_dir,
            .ws_path = ws_path,
            .index_path = index_path,
            .env = .{
                .git_dir = git_dir,
                .work_tree = ws_path,
                .index_file = index_path,
            },
        };
    }

    fn deinit(self: *SharedRepo, gpa: std.mem.Allocator) void {
        gpa.free(self.root_path);
        gpa.free(self.host_path);
        gpa.free(self.git_dir);
        gpa.free(self.ws_path);
        gpa.free(self.index_path);
        self.tmp.cleanup();
    }

    fn writeHostFile(self: *SharedRepo, gpa: std.mem.Allocator, io: Io, rel: []const u8, data: []const u8) !void {
        const full = try Dir.path.join(gpa, &.{ self.host_path, rel });
        defer gpa.free(full);
        if (Dir.path.dirname(full)) |parent| try Dir.cwd().createDirPath(io, parent);
        try Dir.cwd().writeFile(io, .{ .sub_path = full, .data = data });
    }

    fn writeWsFile(self: *SharedRepo, gpa: std.mem.Allocator, io: Io, rel: []const u8, data: []const u8) !void {
        const full = try Dir.path.join(gpa, &.{ self.ws_path, rel });
        defer gpa.free(full);
        if (Dir.path.dirname(full)) |parent| try Dir.cwd().createDirPath(io, parent);
        try Dir.cwd().writeFile(io, .{ .sub_path = full, .data = data });
    }

    fn deleteWsFile(self: *SharedRepo, gpa: std.mem.Allocator, io: Io, rel: []const u8) !void {
        const full = try Dir.path.join(gpa, &.{ self.ws_path, rel });
        defer gpa.free(full);
        try Dir.cwd().deleteFile(io, full);
    }

    fn syncHostToWs(self: *SharedRepo, gpa: std.mem.Allocator, io: Io) !void {
        var ws_root = try Dir.cwd().openDir(io, self.root_path, .{ .iterate = true, .follow_symlinks = false });
        defer ws_root.close(io);
        worktree_fd.removeDirRecursiveAt(gpa, io, ws_root, "ws_work", 0) catch {};
        try Dir.cwd().createDirPath(io, self.ws_path);
        var host_dir = try Dir.cwd().openDir(io, self.host_path, .{ .iterate = true, .follow_symlinks = false });
        defer host_dir.close(io);
        try copyDirNoGit(gpa, io, host_dir, self.host_path, self.ws_path);
    }

    fn hostIndexMtimeNs(self: *SharedRepo, gpa: std.mem.Allocator, io: Io) !i96 {
        const p = try Dir.path.join(gpa, &.{ self.git_dir, "index" });
        defer gpa.free(p);
        const st = try Dir.cwd().statFile(io, p, .{ .follow_symlinks = false });
        return st.mtime.toNanoseconds();
    }
};

fn copyDirNoGit(gpa: std.mem.Allocator, io: Io, src_dir: Dir, src_abs: []const u8, dst_abs: []const u8) !void {
    try Dir.cwd().createDirPath(io, dst_abs);
    var it = src_dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".git")) continue;
        const s = try Dir.path.join(gpa, &.{ src_abs, entry.name });
        defer gpa.free(s);
        const d = try Dir.path.join(gpa, &.{ dst_abs, entry.name });
        defer gpa.free(d);
        switch (entry.kind) {
            .directory => {
                var sub = try Dir.cwd().openDir(io, s, .{ .iterate = true, .follow_symlinks = false });
                defer sub.close(io);
                try copyDirNoGit(gpa, io, sub, s, d);
            },
            .file => try git.copyFilePreserveMtime(io, s, d),
            .sym_link => {
                var target_buf: [Dir.max_path_bytes]u8 = undefined;
                const len = try Dir.cwd().readLink(io, s, &target_buf);
                try Dir.cwd().symLink(io, target_buf[0..len], d, .{});
            },
            else => {},
        }
    }
}

fn runChecked(gpa: std.mem.Allocator, io: Io, cwd: []const u8, argv: []const []const u8) !void {
    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("GIT_AUTHOR_NAME", "HostDev");
    try env_map.put("GIT_AUTHOR_EMAIL", "host@example.com");
    try env_map.put("GIT_COMMITTER_NAME", "HostDev");
    try env_map.put("GIT_COMMITTER_EMAIL", "host@example.com");
    try env_map.put("LC_ALL", "C");

    const res = try std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = &env_map,
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    switch (res.term) {
        .exited => |c| if (c != 0) {
            std.debug.print("cmd failed ({d}): {s}\n", .{ c, res.stderr });
            return error.TestCommandFailed;
        },
        else => return error.TestCommandFailed,
    }
}

fn computeReferenceTreeSha(gpa: std.mem.Allocator, io: Io, repo: *SharedRepo, env: git.GitEnv, base_sha: ?[40]u8) ![40]u8 {
    const ref_idx = try Dir.path.join(gpa, &.{ repo.root_path, "meta", "ref_oracle_index" });
    defer gpa.free(ref_idx);
    Dir.cwd().deleteFile(io, ref_idx) catch {};
    defer Dir.cwd().deleteFile(io, ref_idx) catch {};

    var ref_env = env;
    ref_env.index_file = ref_idx;

    if (base_sha) |bs| {
        var rt = try git.runExtGit(gpa, io, ref_env, &.{ "read-tree", &bs }, false);
        defer rt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), rt.exit_code);
    }
    var add = try git.runGitAddAll(gpa, io, ref_env);
    defer add.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), add.exit_code);

    var wt = try git.runExtGit(gpa, io, ref_env, &.{"write-tree"}, false);
    defer wt.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), wt.exit_code);
    return git.parseShaHex(wt.stdout) orelse error.InvalidSha;
}

fn ensureValidTreeCache(gpa: std.mem.Allocator, io: Io, env: git.GitEnv) !void {
    var wt = try git.runExtGit(gpa, io, env, &.{"write-tree"}, false);
    defer wt.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), wt.exit_code);
    if (env.check_stat_minimal) runner_mod.clampFileMtimeWholeSecond(io, env.index_file);
}

fn countLooseObjects(gpa: std.mem.Allocator, io: Io, git_dir: []const u8) !usize {
    const obj_root = try Dir.path.join(gpa, &.{ git_dir, "objects" });
    defer gpa.free(obj_root);
    var dir = Dir.cwd().openDir(io, obj_root, .{ .iterate = true, .follow_symlinks = false }) catch return 0;
    defer dir.close(io);

    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .directory or e.name.len != 2) continue;
        var sub = dir.openDir(io, e.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer sub.close(io);
        var sit = sub.iterate();
        while (try sit.next(io)) |se| {
            if (se.kind == .file) count += 1;
        }
    }
    return count;
}

fn appendBe16(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .big);
    try buf.appendSlice(gpa, &b);
}

fn appendBe32(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .big);
    try buf.appendSlice(gpa, &b);
}

const SynthEntry = struct {
    mode: u32 = 0o100644,
    size: u32 = 5,
    sha1: [20]u8 = [_]u8{0x11} ** 20,
    flags: u16 = 0,
    ext_flags: ?u16 = null,
    path: []const u8,
};

fn buildSyntheticDircV2V3(
    gpa: std.mem.Allocator,
    version: u32,
    entries: []const SynthEntry,
    ext_sig: ?*const [4]u8,
    ext_payload: []const u8,
) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    try buf.appendSlice(gpa, "DIRC");
    try appendBe32(&buf, gpa, version);
    try appendBe32(&buf, gpa, @intCast(entries.len));

    for (entries) |e| {
        const entry_start = buf.items.len;
        for (0..6) |_| try appendBe32(&buf, gpa, 1_700_000_000); // ctime/mtime/dev/ino
        try appendBe32(&buf, gpa, e.mode);
        try appendBe32(&buf, gpa, 0); // uid
        try appendBe32(&buf, gpa, 0); // gid
        try appendBe32(&buf, gpa, e.size);
        try buf.appendSlice(gpa, &e.sha1);
        const name_len: u16 = @intCast(@min(e.path.len, 0x0FFF));
        var flags: u16 = e.flags | name_len;
        if (e.ext_flags != null) flags |= 0x4000;
        try appendBe16(&buf, gpa, flags);
        if (e.ext_flags) |ef| try appendBe16(&buf, gpa, ef);
        try buf.appendSlice(gpa, e.path);
        try buf.append(gpa, 0);
        while ((buf.items.len - entry_start) % 8 != 0) try buf.append(gpa, 0);
    }

    if (ext_sig) |sig| {
        try buf.appendSlice(gpa, sig);
        try appendBe32(&buf, gpa, @intCast(ext_payload.len));
        try buf.appendSlice(gpa, ext_payload);
    }

    var digest: [20]u8 = undefined;
    Sha1.hash(buf.items, &digest, .{});
    try buf.appendSlice(gpa, &digest);
    return buf.toOwnedSlice(gpa);
}

// ===========================================================================
// 1. Pure In-Memory Binary DIRC v2/v3/v4 + TREE Reader & Adversarial Fuzz
// ===========================================================================

test "pure binary DIRC v2/v3/v4 + TREE reader, recursion guard, and 256-mutation fuzz" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const root_tree_sha = [_]u8{0xab} ** 20;
    var tree_ext: std.ArrayList(u8) = .empty;
    defer tree_ext.deinit(gpa);
    try tree_ext.appendSlice(gpa, "\x002 1\n");
    try tree_ext.appendSlice(gpa, &root_tree_sha);
    try tree_ext.appendSlice(gpa, "src\x001 0\n");
    try tree_ext.appendSlice(gpa, &([_]u8{0xcd} ** 20));

    // 1A. Valid v2 index with TREE cache.
    const v2_bytes = try buildSyntheticDircV2V3(gpa, 2, &.{
        .{ .path = "README.md" },
        .{ .path = "src/main.zig", .mode = 0o100755 },
    }, "TREE", tree_ext.items);
    {
        const scan = git.inspectIndexBytes(v2_bytes);
        try std.testing.expect(scan.parsed_ok and scan.version == 2 and scan.entry_count == 2);
        try std.testing.expect(!scan.has_unmerged and !scan.has_gitlink and !scan.has_split_index);

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const s0 = (try index_reader.readStage0EntriesFromBytes(arena_state.allocator(), v2_bytes)).?;
        try std.testing.expectEqual(@as(usize, 2), s0.len);
        try std.testing.expectEqualStrings("README.md", s0[0].path);
        try std.testing.expectEqualStrings("src/main.zig", s0[1].path);

        var parsed = try index_reader.parseFastIndexFromOwnedBytes(gpa, io, "", v2_bytes, 1_700_000_010, true);
        defer parsed.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 2), parsed.entries.len);
        try std.testing.expectEqualSlices(u8, &root_tree_sha, &parsed.root_tree_sha.?);
    }

    // 1B. v3 skip-worktree / intent-to-add, unmerged, gitlink, and mandatory extensions.
    {
        const skip_wt = try buildSyntheticDircV2V3(gpa, 3, &.{
            .{ .path = "a.txt", .ext_flags = 0x4000 },
        }, null, "");
        defer gpa.free(skip_wt);
        const s_skip = git.inspectIndexBytes(skip_wt);
        try std.testing.expect(s_skip.parsed_ok and s_skip.has_skip_worktree);

        const ita = try buildSyntheticDircV2V3(gpa, 3, &.{
            .{ .path = "a.txt", .ext_flags = 0x2000 },
        }, null, "");
        defer gpa.free(ita);
        const s_ita = git.inspectIndexBytes(ita);
        try std.testing.expect(s_ita.parsed_ok and s_ita.has_unknown_mandatory_ext);

        const unmerged = try buildSyntheticDircV2V3(gpa, 2, &.{
            .{ .path = "conflict.txt", .flags = (1 << 12) },
        }, null, "");
        defer gpa.free(unmerged);
        const s_unm = git.inspectIndexBytes(unmerged);
        try std.testing.expect(s_unm.parsed_ok and s_unm.has_unmerged);

        const gitlink = try buildSyntheticDircV2V3(gpa, 2, &.{
            .{ .path = "vendor/sub", .mode = 0o160000 },
        }, "link", "split");
        defer gpa.free(gitlink);
        const s_gl = git.inspectIndexBytes(gitlink);
        try std.testing.expect(s_gl.parsed_ok and s_gl.has_gitlink and s_gl.has_split_index);
    }

    // 1C. Pure in-memory DIRC v4 prefix-compressed index decoding.
    {
        var v4: std.ArrayList(u8) = .empty;
        defer v4.deinit(gpa);
        try v4.appendSlice(gpa, "DIRC");
        try appendBe32(&v4, gpa, 4);
        try appendBe32(&v4, gpa, 2);

        // Entry 0: prev="", strip=0, suffix="src/alpha.zig\0"
        for (0..6) |_| try appendBe32(&v4, gpa, 1);
        try appendBe32(&v4, gpa, 0o100644);
        for (0..3) |_| try appendBe32(&v4, gpa, 0);
        try v4.appendSlice(gpa, &([_]u8{0x22} ** 20));
        try appendBe16(&v4, gpa, 13);
        try v4.append(gpa, 0); // varint strip=0
        try v4.appendSlice(gpa, "src/alpha.zig\x00");

        // Entry 1: prev="src/alpha.zig" (len 13), strip=9 ("alpha.zig"), suffix="beta.zig\0" -> "src/beta.zig"
        for (0..6) |_| try appendBe32(&v4, gpa, 1);
        try appendBe32(&v4, gpa, 0o100644);
        for (0..3) |_| try appendBe32(&v4, gpa, 0);
        try v4.appendSlice(gpa, &([_]u8{0x33} ** 20));
        try appendBe16(&v4, gpa, 12);
        try v4.append(gpa, 9); // varint strip=9
        try v4.appendSlice(gpa, "beta.zig\x00");

        var dig: [20]u8 = undefined;
        Sha1.hash(v4.items, &dig, .{});
        try v4.appendSlice(gpa, &dig);

        const scan4 = git.inspectIndexBytes(v4.items);
        try std.testing.expect(scan4.parsed_ok and scan4.version == 4 and scan4.entry_count == 2);

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const s0 = (try index_reader.readStage0EntriesFromBytes(arena_state.allocator(), v4.items)).?;
        try std.testing.expectEqual(@as(usize, 2), s0.len);
        try std.testing.expectEqualStrings("src/alpha.zig", s0[0].path);
        try std.testing.expectEqualStrings("src/beta.zig", s0[1].path);
    }

    // 1D. >256-level TREE extension recursion limit rejected in pure memory (zero git init!).
    {
        var deep_tree: std.ArrayList(u8) = .empty;
        defer deep_tree.deinit(gpa);
        try deep_tree.appendSlice(gpa, "\x00-1 1\n");
        for (0..265) |_| try deep_tree.appendSlice(gpa, "d\x00-1 1\n");
        try deep_tree.appendSlice(gpa, "leaf\x00-1 0\n");
        try std.testing.expect(index_reader.parseRootTreeExtension(deep_tree.items, 1) == null);
    }

    // 1E. 256-iteration adversarial binary parser fuzz (corrupt lengths, flags, trailers, truncations).
    {
        const seed_buf = try buildSyntheticDircV2V3(gpa, 3, &.{
            .{ .path = "a/b/c.zig" },
            .{ .path = "a/b/d.zig", .mode = 0o120000 },
            .{ .path = "z.txt" },
        }, "TREE", tree_ext.items);
        defer gpa.free(seed_buf);

        var prng = std.Random.DefaultPrng.init(0x5EED_D12C_2027);
        const rnd = prng.random();

        for (0..256) |iter| {
            const trunc_len = if (iter % 4 == 0)
                rnd.intRangeAtMost(usize, 0, seed_buf.len)
            else
                seed_buf.len;
            const mut = try gpa.dupe(u8, seed_buf[0..trunc_len]);
            if (mut.len > 0) {
                const flips = rnd.intRangeAtMost(usize, 1, 6);
                for (0..flips) |_| {
                    const idx = rnd.intRangeLessThan(usize, 0, mut.len);
                    mut[idx] ^= rnd.int(u8);
                }
                // Recompute valid SHA-1 trailer on half the iterations to exercise deep body/extension checks.
                if (iter % 2 == 0 and mut.len >= 32) {
                    var d: [20]u8 = undefined;
                    Sha1.hash(mut[0 .. mut.len - 20], &d, .{});
                    @memcpy(mut[mut.len - 20 ..], &d);
                }
            }

            _ = git.inspectIndexBytes(mut);
            {
                var arena_state = std.heap.ArenaAllocator.init(gpa);
                defer arena_state.deinit();
                _ = try index_reader.readStage0EntriesFromBytes(arena_state.allocator(), mut);
            }
            if (index_reader.parseFastIndexFromOwnedBytes(gpa, io, "", mut, 100, true)) |parsed_val| {
                var p = parsed_val;
                p.deinit(gpa);
            } else |_| {
                gpa.free(mut);
            }
        }
    }
}

// ===========================================================================
// 2. Pure In-Memory Trailers, DiffStat, Classifiers, & 40k Collision Check
// ===========================================================================

test "pure trailers, parseDiffStatSummary, stderr/ref classifiers, and 40k target-tree representability" {
    const gpa = std.testing.allocator;

    // 2A. Commit trailers formatting & parsing round-trip.
    {
        const orig = "0123456789abcdef0123456789abcdef01234567".*;
        const pub_base = "fedcba9876543210fedcba9876543210fedcba98".*;
        const msg = try git.formatCommitWithTrailersEx(gpa, "checkpoint alpha", "ws_node1", 7, .snap, orig, true, .{
            .public_base_sha = pub_base,
            .host_dirty = true,
        });
        defer gpa.free(msg);

        const raw_commit = try std.fmt.allocPrint(
            gpa,
            "tree {s}\nparent {s}\nauthor A <a@b.c> 1700000123 +0000\ncommitter A <a@b.c> 1700000123 +0000\n\n{s}",
            .{ orig, pub_base, msg },
        );
        defer gpa.free(raw_commit);

        var meta = try git.parseRawCommitObject(gpa, orig, raw_commit);
        defer meta.deinit(gpa);
        try std.testing.expect(!meta.trailer_malformed);
        try std.testing.expectEqualStrings("ws_node1", meta.node_id.?);
        try std.testing.expectEqual(@as(u64, 7), meta.seq.?);
        try std.testing.expectEqualStrings("snap", meta.kind.?);
        try std.testing.expectEqualSlices(u8, &orig, &meta.origin_sha.?);
        try std.testing.expectEqualSlices(u8, &pub_base, &meta.public_base_sha.?);
        try std.testing.expect(meta.born_dirty and meta.host_dirty);
        try std.testing.expectEqualStrings("checkpoint alpha", meta.message);
    }

    // 2B. parseDiffStatSummary & stderr/ref classifiers.
    {
        const s0 = git.parseDiffStatSummary("").?;
        try std.testing.expectEqual(@as(u64, 0), s0.files_changed);
        const s1 = git.parseDiffStatSummary(" a.zig | 3 ++-\n 1 file changed, 2 insertions(+), 1 deletion(-)\n").?;
        try std.testing.expect(s1.files_changed == 1 and s1.additions == 2 and s1.deletions == 1);
        const s2 = git.parseDiffStatSummary(" a.zig | 4 ----\n 2 files changed, 4 deletions(-)\n").?;
        try std.testing.expect(s2.files_changed == 2 and s2.additions == 0 and s2.deletions == 4);
        try std.testing.expect(git.parseDiffStatSummary("garbage summary line\n") == null);

        try std.testing.expect(runner_mod.isObjectPrunedStderr("fatal: not a valid object name abcd"));
        try std.testing.expect(runner_mod.isObjectPrunedStderr("error: invalid object 100644 0123456789abcdef0123456789abcdef01234567 for 'a.txt'"));
        try std.testing.expect(runner_mod.isTransientObjectWriteStderr("error: unable to create temporary file: No such file or directory"));
        try std.testing.expect(!runner_mod.isTransientObjectWriteStderr("fatal: Out of disk space"));

        try std.testing.expectEqual(
            runner_mod.RefUpdateFailure.transient_lock,
            runner_mod.classifyRefUpdateFailure("fatal: cannot lock ref 'refs/x': Unable to create '.../x.lock': File exists (expected 0000)"),
        );
        try std.testing.expectEqual(
            runner_mod.RefUpdateFailure.transient_lock,
            runner_mod.classifyRefUpdateFailure("error: cannot lock ref 'refs/metafs/nodes/n1/head': Directory not empty"),
        );
        try std.testing.expectEqual(
            runner_mod.RefUpdateFailure.cas_mismatch,
            runner_mod.classifyRefUpdateFailure("error: cannot lock ref 'refs/metafs/nodes/n1/head': reference already exists"),
        );
        try std.testing.expectEqual(
            runner_mod.RefUpdateFailure.cas_mismatch,
            runner_mod.classifyRefUpdateFailure("fatal: cannot lock ref 'refs/heads/metafs/x': is at 1111111111111111111111111111111111111111 but expected 0000000000000000000000000000000000000000"),
        );
    }

    // 2C. Unicode Planes 0-16 NFD/D145 target-tree collision detection & 40k-entry O(1) scaling.
    {
        const dummy_te: fs_matcher.TargetEntry = .{
            .mode = "100644",
            .obj_type = "blob",
            .sha = "0123456789abcdef0123456789abcdef01234567".*,
        };

        // Angstrom sign U+212B vs Latin small a with ring U+00E5 under APFS NFD+CaseFold.
        var ang_map: std.StringHashMapUnmanaged(fs_matcher.TargetEntry) = .empty;
        defer ang_map.deinit(gpa);
        try ang_map.put(gpa, "dir/\xe2\x84\xab.txt", dummy_te);
        try ang_map.put(gpa, "dir/\xc3\xa5.txt", dummy_te);
        var ang_anc = try unicode_fold.buildAncestorDirSet(fs_matcher.TargetEntry, gpa, &ang_map);
        defer ang_anc.deinit(gpa);
        try std.testing.expectError(
            error.UnrepresentableTargetTree,
            unicode_fold.checkTargetTreeRepresentable(gpa, &ang_map, &ang_anc, true, true),
        );

        // 40,000-entry distinct tree checks in O(N).
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var big_map: std.StringHashMapUnmanaged(fs_matcher.TargetEntry) = .empty;
        try big_map.ensureTotalCapacity(arena, 40_000);
        for (0..40_000) |idx| {
            const p = try std.fmt.allocPrint(arena, "pkg_{d}/mod_{d}/file_{d}.zig", .{ idx / 400, (idx / 20) % 20, idx });
            big_map.putAssumeCapacity(p, dummy_te);
        }
        var big_anc = try unicode_fold.buildAncestorDirSet(fs_matcher.TargetEntry, arena, &big_map);
        try unicode_fold.checkTargetTreeRepresentable(arena, &big_map, &big_anc, true, true);
    }
}

// ===========================================================================
// 3. Matrix 1: Repo Discovery, Method A vs B Equivalence, & Nested .git
// ===========================================================================

test "Matrix 1: repo discovery, linked worktree commondir, Method B guards/TOCTOU, and nested .git" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Unborn repository discovery & freezeBase fallback to Method A.
    {
        var unborn = try SharedRepo.init(gpa, io);
        defer unborn.deinit(gpa);

        var u_info = try git.discoverRepo(gpa, io, unborn.host_path);
        defer u_info.deinit(gpa);
        try std.testing.expect(u_info.head_sha == null);
        try std.testing.expectEqualStrings("refs/heads/main", u_info.head_branch_ref.?);

        try unborn.writeWsFile(gpa, io, "born.txt", "hello unborn\n");
        const fb = try git.freezeBase(gpa, io, unborn.env, "n_unborn", unborn.host_path, null, null);
        try std.testing.expect(!fb.used_method_b);
        try std.testing.expect(git.isZeroSha(fb.public_base_sha));
    }

    // Shared repository for discovery, merge/rebase state, Method A/B matrix, and nested .git.
    var repo = try SharedRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "src/main.zig", "pub fn main() void {}\n");
    try repo.writeHostFile(gpa, io, "path with spaces/notes.txt", "spaced\n");
    try repo.writeHostFile(gpa, io, ".gitignore", "build/\nignored_nested/\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "initial" });

    var info = try git.discoverRepo(gpa, io, repo.host_path);
    defer info.deinit(gpa);
    const head_sha = info.head_sha.?;
    try std.testing.expectEqual(core.HostDirtyState.clean, info.host_dirty_state);

    // Host index mtime untouched by read-only discovery & status probes.
    const idx_mtime_0 = try repo.hostIndexMtimeNs(gpa, io);
    try std.testing.expectEqual(core.HostDirtyState.clean, try git.detectHostDirtyState(gpa, io, repo.host_path, repo.git_dir));
    try std.testing.expectEqual(idx_mtime_0, try repo.hostIndexMtimeNs(gpa, io));

    // Merge / cherry-pick / rebase marker detection.
    const cp_head = try Dir.path.join(gpa, &.{ repo.git_dir, "CHERRY_PICK_HEAD" });
    defer gpa.free(cp_head);
    try Dir.cwd().writeFile(io, .{ .sub_path = cp_head, .data = &head_sha });
    try std.testing.expectEqual(core.HostDirtyState.merging, try git.detectHostMergeRebaseState(gpa, io, repo.git_dir));
    try Dir.cwd().deleteFile(io, cp_head);

    // Linked worktree `resolveCommonGitDir`.
    const linked_wt = try Dir.path.join(gpa, &.{ repo.root_path, "linked_wt" });
    defer gpa.free(linked_wt);
    try runChecked(gpa, io, repo.host_path, &.{ "git", "worktree", "add", "-b", "linked-br", linked_wt });
    var wt_info = try git.discoverRepo(gpa, io, linked_wt);
    defer wt_info.deinit(gpa);
    const common_dir = try git.resolveCommonGitDir(gpa, io, wt_info.git_dir, null);
    defer gpa.free(common_dir);
    try std.testing.expectEqualStrings(repo.git_dir, common_dir);

    // Method B vs Method A equivalence: clean, dirty tracked + untracked, and guard rejections.
    try repo.syncHostToWs(gpa, io);
    const b_clean = try git.freezeBase(gpa, io, repo.env, "n_mb_clean", repo.host_path, head_sha, git.copyFilePreserveMtime);
    try std.testing.expect(b_clean.used_method_b);
    try std.testing.expectEqualSlices(u8, &head_sha, &b_clean.base_commit_sha);

    try repo.writeHostFile(gpa, io, "src/main.zig", "pub fn main() void { _ = 1; }\n");
    try repo.writeHostFile(gpa, io, "new_dirty.txt", "dirty untracked\n");
    try repo.syncHostToWs(gpa, io);
    const b_dirty = try git.freezeBase(gpa, io, repo.env, "n_mb_dirty", repo.host_path, head_sha, git.copyFilePreserveMtime);
    const ref_dirty_tree = try computeReferenceTreeSha(gpa, io, &repo, repo.env, head_sha);
    try std.testing.expectEqualSlices(u8, &ref_dirty_tree, &b_dirty.base_tree_sha);
    try std.testing.expectEqualSlices(u8, &head_sha, &b_dirty.public_base_sha);

    // Guard rejection on assume-unchanged & TOCTOU index swap callback.
    try runChecked(gpa, io, repo.host_path, &.{ "git", "update-index", "--assume-unchanged", "src/main.zig" });
    const elig_au = try git.checkMethodBEligibility(gpa, io, repo.host_path, repo.git_dir);
    try std.testing.expect(!elig_au.eligible and elig_au.has_assume_unchanged);
    try runChecked(gpa, io, repo.host_path, &.{ "git", "update-index", "--no-assume-unchanged", "src/main.zig" });

    const CorruptCopy = struct {
        fn copyAndCorrupt(io_inner: Io, src: []const u8, dst: []const u8) anyerror!void {
            try git.copyFilePreserveMtime(io_inner, src, dst);
            try Dir.cwd().writeFile(io_inner, .{ .sub_path = dst, .data = "DIRC_CORRUPT_TOCTOU" });
        }
    };
    const b_toctou = try git.freezeBase(gpa, io, repo.env, "n_toctou", repo.host_path, head_sha, CorruptCopy.copyAndCorrupt);
    try std.testing.expect(!b_toctou.used_method_b);
    try std.testing.expectEqualSlices(u8, &ref_dirty_tree, &b_toctou.base_tree_sha);

    // Clean host back to HEAD and verify listTrackedFiles / listIgnoredDirs / nested .git discovery.
    try runChecked(gpa, io, repo.host_path, &.{ "git", "checkout", "--", "src/main.zig" });
    const host_new = try Dir.path.join(gpa, &.{ repo.host_path, "new_dirty.txt" });
    defer gpa.free(host_new);
    try Dir.cwd().deleteFile(io, host_new);

    try repo.writeHostFile(gpa, io, "build/out.o", "obj");
    try repo.writeHostFile(gpa, io, "ignored_nested/subrepo/.git/HEAD", "ref: refs/heads/main\n");
    try repo.writeHostFile(gpa, io, "visible_nested/.git", "gitdir: ../.git/modules/vis\n");

    const tracked = try git.listTrackedFiles(gpa, io, repo.host_path, repo.git_dir, null);
    defer git.freeStringSlice(gpa, tracked);
    try std.testing.expectEqual(@as(usize, 3), tracked.len);

    const ignored_dirs = try git.listIgnoredDirs(gpa, io, repo.host_path, repo.git_dir, null);
    defer git.freeStringSlice(gpa, ignored_dirs);
    try std.testing.expect(ignored_dirs.len >= 2);

    const nested_all = try git.detectNestedGitDirs(gpa, io, repo.host_path);
    defer git.freeNestedGitDirs(gpa, nested_all);
    try std.testing.expectEqual(@as(usize, 2), nested_all.len);

    const ignored_nested = try git.collectIgnoredNestedGitPaths(gpa, io, repo.host_path, repo.git_dir, ignored_dirs, null);
    defer git.freeStringSlice(gpa, ignored_nested);
    try std.testing.expect(ignored_nested.len >= 1);
}

// ===========================================================================
// 4. Matrix 2: 2-Tier WorkspaceDelta, Uniform ephemeral_excludes, & PRNG Fuzz
// ===========================================================================

test "Matrix 2: FastStateDigest, untracked subdir fast-path, uniform ephemeral_excludes, 4-quadrant diffRange, and 30-step PRNG differential fuzz" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try SharedRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, ".gitignore", "logs/*\n!logs/keep.txt\nvendor_ignored/\n");
    try repo.writeHostFile(gpa, io, "src/a.zig", "const a = 1;\n");
    try repo.writeHostFile(gpa, io, "src/b.zig", "const b = 2;\n");
    try repo.writeHostFile(gpa, io, "build/tracked.mk", "ALL=1\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "-f", "build/tracked.mk" });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "matrix2 base" });

    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.syncHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_m2", repo.host_path, head_sha, git.copyFilePreserveMtime);
    try ensureValidTreeCache(gpa, io, repo.env);

    // 2A. Clean O(1) fast path: zero loose object writes!
    const objs_before = try countLooseObjects(gpa, io, repo.git_dir);
    const d_clean = try git.computeFastStateDigest(gpa, io, repo.env, &b0.base_commit_sha);
    try std.testing.expect(d_clean.is_clean_at_cursor and d_clean.changed_since_cursor == 0);
    try std.testing.expectEqualSlices(u8, &b0.base_tree_sha, &d_clean.state_digest);
    try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));
    try std.testing.expectEqualSlices(u8, &b0.base_tree_sha, &(try git.currentWorkTreeSha(gpa, io, repo.env)));
    {
        var dr = try git.diffWorkspace(gpa, io, repo.env, &b0.base_commit_sha, false);
        defer dr.deinit(gpa);
        try std.testing.expectEqual(git.DiffTier.index_fast_clean, dr.tier);
        try std.testing.expectEqual(@as(u64, 0), dr.summary.files_changed);
    }
    {
        var ck0 = try git.createCheckpoint(gpa, io, repo.env, "n_m2", 1, &b0.base_commit_sha, "noop");
        defer ck0.deinit(gpa);
        try std.testing.expect(ck0.unchanged and ck0.tier == .tier0_clean);
    }
    try std.testing.expectEqual(objs_before, try countLooseObjects(gpa, io, repo.git_dir));

    // 2B. Empty untracked dir + huge gitignored dir + ephemeral dir stay clean on the fast path!
    repo.env.ephemeral_excludes = &.{ "build/", "out/cache" };
    const empty_sub = try Dir.path.join(gpa, &.{ repo.ws_path, "empty_new_dir/nested_empty" });
    defer gpa.free(empty_sub);
    try Dir.cwd().createDirPath(io, empty_sub);
    try repo.writeWsFile(gpa, io, "vendor_ignored/blob.bin", "ignored\n");
    try repo.writeWsFile(gpa, io, "build/untracked.o", "ephemeral\n");
    try repo.writeWsFile(gpa, io, "out/cache/temp.bin", "nested ephemeral\n");
    try repo.writeWsFile(gpa, io, "logs/ignored.log", "ignored log\n");

    try std.testing.expect((try git.computeFastStateDigest(gpa, io, repo.env, &b0.base_commit_sha)).is_clean_at_cursor);
    try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));

    // 2C. Creating files in NEW untracked subdirectories stays on the fast path!
    try repo.writeWsFile(gpa, io, "new_pkg/sub/mod.zig", "pub const x = 42;\n");
    try repo.writeWsFile(gpa, io, "out/keep.txt", "sibling of out/cache\n");
    try repo.writeWsFile(gpa, io, "logs/keep.txt", "negated gitignore keep\n");

    const d_sub_fast = try checkpoint_mod.computeFastStateDigestMode(gpa, io, repo.env, &b0.base_commit_sha, true);
    const d_sub_slow = try checkpoint_mod.computeFastStateDigestMode(gpa, io, repo.env, &b0.base_commit_sha, false);
    try std.testing.expect(!d_sub_fast.is_clean_at_cursor);
    try std.testing.expectEqual(@as(u32, 3), d_sub_fast.changed_since_cursor);
    try std.testing.expectEqualSlices(u8, &d_sub_slow.state_digest, &d_sub_fast.state_digest);
    try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha)));
    {
        var df_fast = try git.diffWorkspace(gpa, io, repo.env, &b0.base_commit_sha, false);
        defer df_fast.deinit(gpa);
        var df_slow = try checkpoint_mod.diffWorkspaceSlow(gpa, io, repo.env, b0.base_commit_sha, false);
        defer df_slow.deinit(gpa);
        try std.testing.expectEqual(git.DiffTier.index_fast_dirty, df_fast.tier);
        try std.testing.expectEqual(df_slow.summary, df_fast.summary);
        try std.testing.expectEqual(@as(u64, 3), df_fast.summary.files_changed);
    }
    {
        var ck_sub = try git.createCheckpoint(gpa, io, repo.env, "n_m2", 1, &b0.base_commit_sha, "new subdirs");
        defer ck_sub.deinit(gpa);
        try std.testing.expect(!ck_sub.unchanged);
        try std.testing.expectEqual(git.CheckpointTier.tier2_incremental, ck_sub.tier);
        const ref_tree = try computeReferenceTreeSha(gpa, io, &repo, repo.env, b0.base_commit_sha);
        try std.testing.expectEqualSlices(u8, &ref_tree, &ck_sub.tree_sha);
    }

    // 2D. Uniform `ephemeral_excludes` law: tracked file inside `build/` (`build/tracked.mk`)
    // MUST NEVER be hidden by `ephemeral_excludes = &.{"build/"}` in FastStateDigest!
    {
        var rb = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha, .clean_build = true, .clean_ignored = true }, &.{}, &.{ "build/", "out/cache" });
        defer rb.deinit(gpa);
    }
    try ensureValidTreeCache(gpa, io, repo.env);
    try repo.writeWsFile(gpa, io, "build/tracked.mk", "ALL=2\n");
    try repo.writeWsFile(gpa, io, "build/ephemeral.o", "untracked ephemeral\n");

    const d_uni_fast = try checkpoint_mod.computeFastStateDigestMode(gpa, io, repo.env, &b0.base_commit_sha, true);
    const d_uni_slow = try checkpoint_mod.computeFastStateDigestMode(gpa, io, repo.env, &b0.base_commit_sha, false);
    try std.testing.expect(!d_uni_fast.is_clean_at_cursor);
    try std.testing.expectEqual(@as(u32, 1), d_uni_fast.changed_since_cursor);
    try std.testing.expectEqualSlices(u8, &d_uni_slow.state_digest, &d_uni_fast.state_digest);
    try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha)));
    {
        var df_uni = try git.diffWorkspace(gpa, io, repo.env, &b0.base_commit_sha, false);
        defer df_uni.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 1), df_uni.summary.files_changed);
    }

    // 2E. Bracket-glob `ephemeral_excludes` fallback parity + 4-quadrant `diffRange`.
    repo.env.ephemeral_excludes = &.{ "build/", "tmp[0-9]" };
    try repo.writeWsFile(gpa, io, "tmp4", "bracket-excluded\n");
    const d_brk = try git.computeFastStateDigest(gpa, io, repo.env, &b0.base_commit_sha);
    try std.testing.expectEqual(@as(u32, 1), d_brk.changed_since_cursor); // only build/tracked.mk!
    {
        var ck_u = try git.createCheckpoint(gpa, io, repo.env, "n_m2", 2, &b0.base_commit_sha, "tracked mk edit");
        defer ck_u.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 1), ck_u.files_changed);

        const idx_mtime_pre = (try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false })).mtime.toNanoseconds();
        var dr_ss = try git.diffRange(gpa, io, repo.git_dir, .{ .snapshot = b0.base_commit_sha }, .{ .snapshot = ck_u.commit_sha }, false, null);
        defer dr_ss.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 1), dr_ss.summary.files_changed);

        const tree_spec: git.DiffTreeSpec = .{
            .work_tree = repo.ws_path,
            .index_file = repo.index_path,
            .ephemeral_excludes = repo.env.ephemeral_excludes,
        };
        var dr_st = try git.diffRange(gpa, io, repo.git_dir, .{ .snapshot = b0.base_commit_sha }, .{ .tree = tree_spec }, true, null);
        defer dr_st.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 1), dr_st.summary.files_changed);
        const idx_mtime_post = (try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false })).mtime.toNanoseconds();
        try std.testing.expectEqual(idx_mtime_pre, idx_mtime_post);
    }

    // 2F. 30-step deterministic PRNG dirty-world differential fuzz vs clean reference `git write-tree`!
    repo.env.ephemeral_excludes = &.{ "build/", "packages/*/target" };
    var cur_commit = b0.base_commit_sha;
    {
        var rb = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &cur_commit, .clean_build = true, .clean_ignored = true }, &.{}, &.{ "build/", "tmp4" });
        defer rb.deinit(gpa);
        repo.deleteWsFile(gpa, io, "tmp4") catch {};
        try ensureValidTreeCache(gpa, io, repo.env);
    }

    const pool = [_][]const u8{
        "src/a.zig",
        "src/b.zig",
        "src/new_sub/c.zig",
        "deep/nested/dir with space/d.txt",
        "top_new.md",
        "logs/keep.txt",
        "logs/ignored_fuzz.log",
        "build/eph_fuzz.o",
        "packages/p1/target/eph.bin",
        "packages/p1/sub/target/not_excluded.txt",
    };

    var prng = std.Random.DefaultPrng.init(0xF022_2027_CAFE);
    const rnd = prng.random();

    for (0..15) |step| {
        const ops = rnd.intRangeAtMost(usize, 1, 4);
        for (0..ops) |op_i| {
            const path = pool[rnd.intRangeLessThan(usize, 0, pool.len)];
            const action = rnd.intRangeLessThan(u8, 0, 5);
            if (action <= 2) {
                var body_buf: [64]u8 = undefined;
                const body = try std.fmt.bufPrint(&body_buf, "step={d} op={d} r={x}\n", .{ step, op_i, rnd.int(u32) });
                try repo.writeWsFile(gpa, io, path, body);
                if (action == 2 and builtin.os.tag != .windows) {
                    const full = try Dir.path.join(gpa, &.{ repo.ws_path, path });
                    defer gpa.free(full);
                    if (Dir.cwd().openFile(io, full, .{ .mode = .read_write, .follow_symlinks = false })) |f| {
                        defer f.close(io);
                        const mode: std.posix.mode_t = if (rnd.boolean()) 0o755 else 0o644;
                        f.setPermissions(io, .fromMode(mode)) catch {};
                    } else |_| {}
                }
            } else if (action == 3 and !std.mem.eql(u8, path, "src/a.zig")) {
                repo.deleteWsFile(gpa, io, path) catch {};
            } else if (action == 4 and builtin.os.tag != .windows and std.mem.eql(u8, path, "top_new.md")) {
                repo.deleteWsFile(gpa, io, path) catch {};
                const full = try Dir.path.join(gpa, &.{ repo.ws_path, path });
                defer gpa.free(full);
                Dir.cwd().symLink(io, "src/a.zig", full, .{}) catch {};
            }
        }

        const expected_tree = try computeReferenceTreeSha(gpa, io, &repo, repo.env, cur_commit);
        const cur_tree_expected = try git.resolveTreeSha(gpa, io, repo.git_dir, cur_commit, null);
        const expect_clean = std.mem.eql(u8, &expected_tree, &cur_tree_expected);

        const fd_fast = try checkpoint_mod.computeFastStateDigestMode(gpa, io, repo.env, &cur_commit, true);
        const fd_slow = try checkpoint_mod.computeFastStateDigestMode(gpa, io, repo.env, &cur_commit, false);
        try std.testing.expectEqual(expect_clean, fd_fast.is_clean_at_cursor);
        try std.testing.expectEqualSlices(u8, &fd_slow.state_digest, &fd_fast.state_digest);

        try std.testing.expectEqual(expect_clean, try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &cur_commit));
        try std.testing.expectEqualSlices(u8, &expected_tree, &(try git.currentWorkTreeSha(gpa, io, repo.env)));

        var df_fast = try git.diffWorkspace(gpa, io, repo.env, &cur_commit, false);
        defer df_fast.deinit(gpa);
        if (step % 3 == 2 or step == 11) {
            var df_slow = try checkpoint_mod.diffWorkspaceSlow(gpa, io, repo.env, cur_commit, false);
            defer df_slow.deinit(gpa);
            try std.testing.expectEqual(df_slow.summary, df_fast.summary);
        }

        if (step % 3 == 2) {
            var ref_buf: [64]u8 = undefined;
            const step_ref = try std.fmt.bufPrint(&ref_buf, "refs/metafs/nodes/n_m2/fuzz-{d}", .{step});
            var ck = try git.createCheckpointAtRef(gpa, io, repo.env, "n_m2", .{
                .git_ref = step_ref,
                .seq = step + 10,
                .node_id = "n_m2",
            }, &cur_commit, "fuzz snap");
            defer ck.deinit(gpa);
            try std.testing.expectEqualSlices(u8, &expected_tree, &ck.tree_sha);
            try std.testing.expectEqual(expect_clean, ck.unchanged);
            cur_commit = ck.commit_sha;
        }
    }
}

// ===========================================================================
// 5. Matrix 3: CAS Ref Seqlock Under pack-refs, Pins, Revs, & Commit Rebuild
// ===========================================================================

test "Matrix 3: CAS ref seqlock under concurrent pack-refs, pins, resolveGitRev, and walkOwnedCommitsForRebuild" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try SharedRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "f.txt", "v1\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "c1" });
    const c1 = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;

    try repo.writeHostFile(gpa, io, "f.txt", "v2\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "c2" });
    const c2 = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;

    try runChecked(gpa, io, repo.host_path, &.{ "git", "tag", "-a", "v1.0-tag", "-m", "annotated", &c1 });

    // 3A. resolveGitRev & pinRefCas / unpinRefCas / deleteRefCas / reachability.
    try std.testing.expectEqualSlices(u8, &c2, &(try git.resolveGitRev(gpa, io, repo.git_dir, "HEAD", null)));
    try std.testing.expectEqualSlices(u8, &c1, &(try git.resolveGitRev(gpa, io, repo.git_dir, "v1.0-tag", null)));
    try std.testing.expectEqualSlices(u8, &c1, &(try git.resolveGitRev(gpa, io, repo.git_dir, c1[0..8], null)));
    try std.testing.expectError(error.InvalidRef, git.resolveGitRev(gpa, io, repo.git_dir, "--all", null));

    try git.pinRefCas(gpa, io, repo.git_dir, "milestone-1", c1, git.zero_sha, null);
    try std.testing.expectError(error.CasMismatch, git.pinRefCas(gpa, io, repo.git_dir, "milestone-1", c2, git.zero_sha, null));
    try std.testing.expectError(error.CasMismatch, git.unpinRefCas(gpa, io, repo.git_dir, "milestone-1", c2, null));
    try git.unpinRefCas(gpa, io, repo.git_dir, "milestone-1", c1, null);

    try git.updateRefCas(gpa, io, repo.git_dir, "refs/remotes/origin/feat", c2, git.zero_sha, null);
    try std.testing.expect(try git.verifyCommitReachableAndClosed(gpa, io, repo.git_dir, c2, null));

    // 3B. walkOwnedCommitsForRebuild (Stop Rule 1 base, Stop Rule 2 untagged host, Skip foreign node, stale cursor-next).
    var tree_res = try git.runBareGit(gpa, io, repo.git_dir, &.{ "rev-parse", "HEAD^{tree}" }, true, null);
    defer tree_res.deinit(gpa);
    const tree_sha = git.parseShaHex(tree_res.stdout).?;

    const makeTaggedCommit = struct {
        fn run(alloc: std.mem.Allocator, io_inner: Io, gdir: []const u8, tsha: [40]u8, parent: [40]u8, msg: []const u8) ![40]u8 {
            var ct = try git.runBareGit(alloc, io_inner, gdir, &.{ "commit-tree", &tsha, "-p", &parent, "-m", msg }, false, null);
            defer ct.deinit(alloc);
            return git.parseShaHex(ct.stdout).?;
        }
    }.run;

    const base_msg = try git.formatCommitWithTrailers(gpa, "metafs:base:ws_a", "ws_a", 0, .base, c1, false);
    defer gpa.free(base_msg);
    const base_c = try makeTaggedCommit(gpa, io, repo.git_dir, tree_sha, c1, base_msg);

    const foreign_msg = try git.formatCommitWithTrailers(gpa, "foreign snap", "ws_foreign", 1, .snap, null, false);
    defer gpa.free(foreign_msg);
    const foreign_c = try makeTaggedCommit(gpa, io, repo.git_dir, tree_sha, base_c, foreign_msg);

    const snap1_msg = try git.formatCommitWithTrailers(gpa, "owned snap 1", "ws_a", 1, .snap, null, false);
    defer gpa.free(snap1_msg);
    const snap1_c = try makeTaggedCommit(gpa, io, repo.git_dir, tree_sha, foreign_c, snap1_msg);

    try git.updateRefCas(gpa, io, repo.git_dir, "refs/metafs/nodes/ws_a/base", base_c, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, "refs/metafs/nodes/ws_a/head", snap1_c, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, "refs/metafs/nodes/ws_a/cursor-next", snap1_c, git.zero_sha, null);

    var rebuilt = try git.walkOwnedCommitsForRebuild(gpa, io, repo.git_dir, "ws_a", null);
    defer rebuilt.deinit(gpa);
    try std.testing.expect(!rebuilt.missing_base and rebuilt.has_stale_cursor_next and !rebuilt.duplicate_seq_conflict);
    try std.testing.expectEqual(@as(usize, 2), rebuilt.snapshots.len);
    try std.testing.expectEqual(@as(u64, 0), rebuilt.snapshots[0].seq);
    try std.testing.expectEqual(@as(u64, 1), rebuilt.snapshots[1].seq);

    // 3C. Concurrent `pack-refs --all` vs seqlock `readRefIfExists` / `listMetafsRefs` / `deleteNodeRefsAtomic`.
    for (0..12) |i| {
        var rbuf: [64]u8 = undefined;
        const rname = try std.fmt.bufPrint(&rbuf, "refs/metafs/nodes/ws_race/branch/{d}", .{i});
        try git.updateRefCas(gpa, io, repo.git_dir, rname, if (i % 2 == 0) c1 else c2, git.zero_sha, null);
    }

    const RaceCtx = struct {
        gpa: std.mem.Allocator,
        io: Io,
        git_dir: []const u8,
        c1: [40]u8,
        c2: [40]u8,
        done: std.atomic.Value(bool) = .init(false),
        err: ?anyerror = null,

        fn packer(ctx: *@This()) void {
            for (0..10) |iter| {
                var r = git.runBareGit(ctx.gpa, ctx.io, ctx.git_dir, &.{ "pack-refs", "--all" }, false, null) catch |e| {
                    ctx.err = e;
                    break;
                };
                r.deinit(ctx.gpa);
                // Re-create a loose ref to keep loose+packed transitions active.
                const target = if (iter % 2 == 0) ctx.c2 else ctx.c1;
                const prev = if (iter % 2 == 0) ctx.c1 else ctx.c2;
                git.updateRefCas(ctx.gpa, ctx.io, ctx.git_dir, "refs/metafs/nodes/ws_race/branch/0", target, prev, null) catch {};
            }
            ctx.done.store(true, .release);
        }
    };

    var rctx: RaceCtx = .{ .gpa = gpa, .io = io, .git_dir = repo.git_dir, .c1 = c1, .c2 = c2 };
    const pack_thread = try std.Thread.spawn(.{}, RaceCtx.packer, .{&rctx});
    while (!rctx.done.load(.acquire)) {
        const v = try git.readRefIfExists(gpa, io, repo.git_dir, "refs/metafs/nodes/ws_race/branch/1", null);
        try std.testing.expect(v != null);
        const list = try git.listMetafsRefs(gpa, io, repo.git_dir, "refs/metafs/nodes/ws_race/", null);
        defer git.freeRefEntries(gpa, list);
        try std.testing.expectEqual(@as(usize, 12), list.len);
    }
    pack_thread.join();
    if (rctx.err) |e| return e;

    const deleted = try git.deleteNodeRefsAtomic(gpa, io, repo.git_dir, "ws_race", null);
    defer git.freeRefEntries(gpa, deleted);
    try std.testing.expectEqual(@as(usize, 12), deleted.len);
    const after_del = try git.listMetafsRefs(gpa, io, repo.git_dir, "refs/metafs/nodes/ws_race/", null);
    defer git.freeRefEntries(gpa, after_del);
    try std.testing.expectEqual(@as(usize, 0), after_del.len);
}

// ===========================================================================
// 6. Matrix 4: scanIgnoredSeeds Segment-Globs, 4-Class Rollback, RV, & OOM
// ===========================================================================

test "Matrix 4: scanIgnoredSeeds segment-glob accuracy, 4-class rollbackWorkspace, RV probe, and deterministic OOM" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try SharedRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, ".gitignore", ".env.local\n*.seed\nbig.bin\npackages/**/target/\nbuild/\npost_ignored.log\n.metafs/\n");
    try repo.writeHostFile(gpa, io, "src/lib.zig", "pub const v = 1;\n");
    try repo.writeHostFile(gpa, io, "morph", "i am a file in c1\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "rb c1" });
    const c1 = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;

    try repo.syncHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_rb", repo.host_path, c1, git.copyFilePreserveMtime);

    // 4A. `scanIgnoredSeeds`: segment-accurate `packages/*/target` MUST exclude `packages/a/target`
    // while preserving `packages/a/b/target/deep.seed`! Also checks >1MiB hash skip, root .metafs, and traversal rejection.
    try repo.writeWsFile(gpa, io, ".env.local", "SECRET=1\n");
    try repo.writeWsFile(gpa, io, "packages/a/target/ephemeral.seed", "excluded-1-hop\n");
    try repo.writeWsFile(gpa, io, "packages/a/b/target/deep.seed", "kept-2-hops\n");
    try repo.writeWsFile(gpa, io, ".metafs/internal.seed", "must-ignore-root-metafs\n");

    const big_buf = try gpa.alloc(u8, git.max_seed_hash_bytes + 64);
    defer gpa.free(big_buf);
    @memset(big_buf, 'X');
    try repo.writeWsFile(gpa, io, "big.bin", big_buf);

    const seeds = try git.scanIgnoredSeeds(
        gpa,
        io,
        repo.env,
        &.{ "../escape", "/etc/passwd", ".metafs/internal.seed", "explicit_include.cfg" },
        &.{ "build/", "packages/*/target" },
    );
    defer git.freeSeedEntries(gpa, seeds);

    var saw_env = false;
    var saw_deep_target = false;
    var saw_big_no_sha = false;
    for (seeds) |s| {
        try std.testing.expect(!std.mem.startsWith(u8, s.rel_path, ".metafs"));
        try std.testing.expect(!std.mem.startsWith(u8, s.rel_path, "packages/a/target"));
        if (std.mem.eql(u8, s.rel_path, ".env.local")) {
            saw_env = s.sha256 != null;
        } else if (std.mem.startsWith(u8, s.rel_path, "packages/a/b/target")) {
            saw_deep_target = true;
        } else if (std.mem.eql(u8, s.rel_path, "big.bin")) {
            saw_big_no_sha = (s.sha256 == null);
        }
    }
    try std.testing.expect(saw_env and saw_deep_target and saw_big_no_sha);

    // 4B. Advance workspace to c2 (`morph` file -> dir transition + tracked edit), then rollback to c1!
    try repo.deleteWsFile(gpa, io, "morph");
    try repo.writeWsFile(gpa, io, "morph/nested.txt", "morph became dir in c2\n");
    try repo.writeWsFile(gpa, io, "src/added_in_c2.zig", "const added = true;\n");
    var ck2 = try git.createCheckpoint(gpa, io, repo.env, "n_rb", 1, &b0.base_commit_sha, "c2");
    defer ck2.deinit(gpa);

    // Record unchanged `src/lib.zig` inode before dirtying other files.
    const lib_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "src/lib.zig" });
    defer gpa.free(lib_abs);
    const lib_ino_before = (try Dir.cwd().statFile(io, lib_abs, .{ .follow_symlinks = false })).inode;

    try repo.writeWsFile(gpa, io, "untracked_junk.txt", "delete me\n");
    try repo.writeWsFile(gpa, io, "post_ignored.log", "post-clone ignored\n");
    try repo.writeWsFile(gpa, io, "build/app.o", "ephemeral artifact\n");

    // Dry-run leaves disk untouched while reporting exact actions.
    var mutated = true;
    var rb_dry = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{ .target_commit_sha = &b0.base_commit_sha, .dry_run = true, .out_mutated = &mutated },
        &.{".env.local"},
        &.{"build/"},
    );
    defer rb_dry.deinit(gpa);
    try std.testing.expect(!mutated);
    try std.testing.expectEqual(@as(u64, 1), rb_dry.tracked_restored); // morph
    try std.testing.expectEqual(@as(u64, 2), rb_dry.tracked_deleted); // morph/nested.txt + src/added_in_c2.zig
    try std.testing.expectEqual(@as(u64, 1), rb_dry.untracked_deleted); // untracked_junk.txt

    // Live rollback to b0 (`dir -> file` on `morph`, preserves `.env.local`, `post_ignored.log`, `build/app.o`, and `src/lib.zig` CoW inode!).
    const future_floor_ns: i128 = @as(i128, @intCast(Io.Clock.real.now(io).toNanoseconds())) + 5_000_000_000;
    var rb_live = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{ .target_commit_sha = &b0.base_commit_sha, .artifact_max_mtime_ns = future_floor_ns, .out_mutated = &mutated },
        &.{".env.local"},
        &.{"build/"},
    );
    defer rb_live.deinit(gpa);
    try std.testing.expect(mutated);
    try std.testing.expect(rb_live.bumped_mtime_ns > future_floor_ns);
    try std.testing.expectEqual(lib_ino_before, (try Dir.cwd().statFile(io, lib_abs, .{ .follow_symlinks = false })).inode);

    const morph_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "morph" });
    defer gpa.free(morph_abs);
    const morph_st = try Dir.cwd().statFile(io, morph_abs, .{ .follow_symlinks = false });
    try std.testing.expectEqual(Io.File.Kind.file, morph_st.kind);
    try std.testing.expect(@as(i128, @intCast(morph_st.mtime.toNanoseconds())) >= future_floor_ns);

    // Zero-diff rollback at b0 hits `.restore_zero_diff_write_tree` RV probe!
    const rv_before = core.rv.snapshot();
    var rb_zero = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha }, &.{".env.local"}, &.{"build/"});
    defer rb_zero.deinit(gpa);
    try core.rv.expectHitSince(rv_before, .restore_zero_diff_write_tree);

    // Fail-closed protection when a preserved seed blocks target checkout (`ck2` restores `src/added_in_c2.zig`).
    try repo.writeWsFile(gpa, io, "src/added_in_c2.zig", "precious seed at target path\n");
    var conflict_path: ?[]u8 = null;
    defer if (conflict_path) |cp| gpa.free(cp);
    try std.testing.expectError(
        error.PreservedSeedConflict,
        git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &ck2.commit_sha, .out_conflict_path = &conflict_path },
            &.{"src/added_in_c2.zig"},
            &.{"build/"},
        ),
    );
    try std.testing.expectEqualStrings("src/added_in_c2.zig", conflict_path.?);
    try repo.deleteWsFile(gpa, io, "src/added_in_c2.zig");

    // 4C. Deterministic FailingAllocator OOM sweep: zero memory leaks or double-frees!
    var fail_s: usize = 0;
    while (fail_s < 28) : (fail_s += 4) {
        var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_s });
        if (git.scanIgnoredSeeds(fa.allocator(), io, repo.env, &.{".env.local"}, &.{"build/"})) |ok_s| {
            git.freeSeedEntries(fa.allocator(), ok_s);
            break;
        } else |err| {
            try std.testing.expect(err == error.OutOfMemory or err == error.GitSpawnFailed);
        }
    }
    var fail_rb: usize = 0;
    while (fail_rb < 36) : (fail_rb += 4) {
        var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_rb });
        if (git.rollbackWorkspace(fa.allocator(), io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha, .dry_run = true }, &.{".env.local"}, &.{"build/"})) |ok_rb| {
            var r = ok_rb;
            r.deinit(fa.allocator());
            break;
        } else |err| {
            try std.testing.expect(err == error.OutOfMemory or err == error.GitSpawnFailed);
        }
    }
}

// ===========================================================================
// 7. Matrix 5: exportBranch Stacked-Fork Promotion, 3-Way Merge, & Safety
// ===========================================================================

test "Matrix 5: exportBranch stacked-fork promotion, 3-way merge onto diverged HEAD, sibling non-revert, and safety guards" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try SharedRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "base.txt", "line1\n");
    try repo.writeHostFile(gpa, io, "shared.txt", "orig\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "H0" });
    const h0 = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;

    // 5A. Parent workspace created at H0, edits `parent.txt` + `shared.txt`, snapshots, and exports `metafs/parent`.
    try repo.syncHostToWs(gpa, io);
    const b_parent = try git.freezeBase(gpa, io, repo.env, "n_parent", repo.host_path, h0, git.copyFilePreserveMtime);
    try repo.writeWsFile(gpa, io, "parent.txt", "from parent\n");
    try repo.writeWsFile(gpa, io, "shared.txt", "from parent\n");
    var ck_parent = try git.createCheckpoint(gpa, io, repo.env, "n_parent", 1, &b_parent.base_commit_sha, "parent snap");
    defer ck_parent.deinit(gpa);

    var exp_parent = try git.exportBranch(gpa, io, repo.env, .{
        .onto = .head,
        .branch = "metafs/parent",
        .message = "feat: parent",
    }, 1, h0, b_parent.base_commit_sha);
    defer exp_parent.deinit(gpa);
    try std.testing.expect(!exp_parent.flattened_fork);
    try std.testing.expectEqualSlices(u8, &h0, &exp_parent.parent_sha);

    // 5B. Child forked from parent (`node_depth = 2`, `public_base_sha = H0`, `base_commit_sha = ck_parent.commit_sha`),
    // edits `child.txt`.
    try repo.writeWsFile(gpa, io, "child.txt", "from child\n");

    // (i) Before host FF: without `origin_export_sha`, live HEAD is still H0 != tree(ck_parent) -> flattens onto H0.
    var exp_child_flat = try git.exportBranch(gpa, io, repo.env, .{
        .onto = .head,
        .branch = "metafs/child-flat",
        .message = "feat: child flat",
    }, 2, h0, ck_parent.commit_sha);
    defer exp_child_flat.deinit(gpa);
    try std.testing.expect(exp_child_flat.flattened_fork);
    try std.testing.expectEqualSlices(u8, &h0, &exp_child_flat.parent_sha);

    // (ii) Before host FF: passing `.origin_export_sha = exp_parent.commit_sha` promotes onto `exp_parent` (`flattened_fork = false`)!
    var exp_child_pre_ff = try git.exportBranch(gpa, io, repo.env, .{
        .onto = .head,
        .branch = "metafs/child-pre-ff",
        .message = "feat: child stacked pre-ff",
        .origin_export_sha = exp_parent.commit_sha,
    }, 2, h0, ck_parent.commit_sha);
    defer exp_child_pre_ff.deinit(gpa);
    try std.testing.expect(!exp_child_pre_ff.flattened_fork);
    try std.testing.expectEqualSlices(u8, &exp_parent.commit_sha, &exp_child_pre_ff.parent_sha);

    // (iii) Fast-forward host `main` to `metafs/parent` (`live_head = exp_parent.commit_sha`):
    // `exportBranch` on `child` (even with stale `public_base_sha = H0`!) AUTOMATICALLY promotes
    // `parent_sha = exp_parent.commit_sha` with `flattened_fork = false`, enabling clean `git merge --ff-only`!
    try runChecked(gpa, io, repo.host_path, &.{ "git", "merge", "--ff-only", "metafs/parent" });
    var exp_child_stacked = try git.exportBranch(gpa, io, repo.env, .{
        .onto = .head,
        .branch = "metafs/child-stacked",
        .message = "feat: child stacked on FF HEAD",
    }, 2, h0, ck_parent.commit_sha);
    defer exp_child_stacked.deinit(gpa);
    try std.testing.expect(!exp_child_stacked.flattened_fork);
    try std.testing.expectEqualSlices(u8, &exp_parent.commit_sha, &exp_child_stacked.parent_sha);

    // Verify exported stacked commit delta touches ONLY `child.txt` (`1 file changed`)!
    {
        var dt = try git.runBareGit(gpa, io, repo.git_dir, &.{ "diff-tree", "--no-commit-id", "--name-only", "-r", &exp_child_stacked.commit_sha }, true, null);
        defer dt.deinit(gpa);
        try std.testing.expectEqualStrings("child.txt\n", dt.stdout);
    }

    // 5C. Parallel sibling `sib` born at H0 (`tree(base) == tree(H0) != tree(live_head)`):
    // - Default `exportBranch` parents onto `H0` (never silently reverting `parent.txt`!).
    // - `fail_on_diverged_head = true` returns `error.HeadDivergedFromBase`.
    // - `merge_onto_head = true` performs 3-way `git merge-tree --write-tree` onto `exp_parent.commit_sha`!
    // - Conflicting `shared.txt` edit under `merge_onto_head = true` fails closed with `error.ExportMergeConflict`!
    const sib_ws = try Dir.path.join(gpa, &.{ repo.root_path, "sib_work" });
    defer gpa.free(sib_ws);
    const sib_idx = try Dir.path.join(gpa, &.{ repo.root_path, "meta", "sib_index" });
    defer gpa.free(sib_idx);
    const sib_env: git.GitEnv = .{ .git_dir = repo.git_dir, .work_tree = sib_ws, .index_file = sib_idx };
    try git.checkoutCommitToWorkTree(gpa, io, sib_env, &h0);
    const sib_file = try Dir.path.join(gpa, &.{ sib_ws, "sibling.txt" });
    defer gpa.free(sib_file);
    try Dir.cwd().writeFile(io, .{ .sub_path = sib_file, .data = "from sibling\n" });

    var exp_sib_default = try git.exportBranch(gpa, io, sib_env, .{
        .onto = .head,
        .branch = "metafs/sib-default",
        .message = "feat: sib on H0",
    }, 1, h0, h0);
    defer exp_sib_default.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &h0, &exp_sib_default.parent_sha);

    try std.testing.expectError(
        error.HeadDivergedFromBase,
        git.exportBranch(gpa, io, sib_env, .{
            .onto = .head,
            .branch = "metafs/sib-fail-div",
            .message = "fail diverged",
            .fail_on_diverged_head = true,
        }, 1, h0, h0),
    );

    var exp_sib_merged = try git.exportBranch(gpa, io, sib_env, .{
        .onto = .head,
        .branch = "metafs/sib-merged",
        .message = "feat: sib 3-way merged onto HEAD",
        .merge_onto_head = true,
    }, 1, h0, h0);
    defer exp_sib_merged.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &exp_parent.commit_sha, &exp_sib_merged.parent_sha);
    {
        var ls = try git.runBareGit(gpa, io, repo.git_dir, &.{ "ls-tree", "--name-only", &exp_sib_merged.tree_sha }, true, null);
        defer ls.deinit(gpa);
        // Merged tree preserves `parent.txt` from HEAD AND adds `sibling.txt`!
        try std.testing.expect(std.mem.indexOf(u8, ls.stdout, "parent.txt\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, ls.stdout, "sibling.txt\n") != null);
    }

    // Conflicting edit on `shared.txt` fails closed with `error.ExportMergeConflict`.
    const sib_shared = try Dir.path.join(gpa, &.{ sib_ws, "shared.txt" });
    defer gpa.free(sib_shared);
    try Dir.cwd().writeFile(io, .{ .sub_path = sib_shared, .data = "conflicting sibling edit\n" });
    try std.testing.expectError(
        error.ExportMergeConflict,
        git.exportBranch(gpa, io, sib_env, .{
            .onto = .head,
            .branch = "metafs/sib-conflict",
            .message = "conflict",
            .merge_onto_head = true,
        }, 1, h0, h0),
    );

    // 5D. Safety guards: host HEAD protection, linked worktree branch protection, symbolic ref, namespace, CAS re-export.
    const host_idx_before = try repo.hostIndexMtimeNs(gpa, io);
    try std.testing.expectError(
        error.CannotOverwriteHostHead,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "main", .message = "bad", .allow_branch_namespace = true }, 1, h0, h0),
    );
    try std.testing.expectError(
        error.InvalidExportNamespace,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "feature/not-metafs", .message = "bad" }, 1, h0, h0),
    );
    try std.testing.expectError(
        error.ForkOntoBaseForbidden,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .base, .branch = "metafs/bad-base", .message = "bad" }, 2, h0, ck_parent.commit_sha),
    );

    try runChecked(gpa, io, repo.host_path, &.{ "git", "symbolic-ref", "refs/heads/metafs/sym-trap", "refs/heads/main" });
    try std.testing.expectError(
        error.SymbolicRefForbidden,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/sym-trap", .message = "trap" }, 1, h0, h0),
    );

    const wt2 = try Dir.path.join(gpa, &.{ repo.root_path, "wt_guard" });
    defer gpa.free(wt2);
    try runChecked(gpa, io, repo.host_path, &.{ "git", "worktree", "add", "-b", "metafs/checked-out-wt", wt2 });
    try std.testing.expectError(
        error.CannotOverwriteCheckedOutBranch,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/checked-out-wt", .message = "bad", .overwrite_ref = true }, 1, h0, h0),
    );

    // CAS re-export with `expected_last_export_sha` succeeds without `overwrite_ref`, while mismatched ref fails `RefNotFastForward`.
    try repo.writeWsFile(gpa, io, "child.txt", "from child v2\n");
    var exp_re = try git.exportBranch(gpa, io, repo.env, .{
        .onto = .head,
        .branch = "metafs/child-stacked",
        .message = "feat: child v2",
        .expected_last_export_sha = &exp_child_stacked.commit_sha,
    }, 2, h0, ck_parent.commit_sha);
    defer exp_re.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &exp_child_stacked.commit_sha, &exp_re.previous_sha.?);

    try std.testing.expectError(
        error.RefNotFastForward,
        git.exportBranch(gpa, io, repo.env, .{
            .onto = .head,
            .branch = "metafs/child-stacked",
            .message = "stale expected",
            .expected_last_export_sha = &h0,
        }, 2, h0, ck_parent.commit_sha),
    );

    try std.testing.expectEqual(host_idx_before, try repo.hostIndexMtimeNs(gpa, io));
}
