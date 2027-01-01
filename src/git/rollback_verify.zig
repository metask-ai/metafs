//! Post-checkout index tree parity (`verifyIndexWriteTreeMatches`) and worktree
//! inode/kind verification (`verifyPostCheckoutWorktree`), with $O(\text{dirents})$
//! single-pass-per-parent-directory multi-hardlink verification.

const builtin = @import("builtin");
const std = @import("std");
const runner = @import("runner.zig");
const worktree_fd = @import("worktree_fd.zig");
const fs_matcher = @import("fs_matcher.zig");

const Io = std.Io;
const Dir = Io.Dir;
const DevIno = worktree_fd.DevIno;
const TargetEntry = fs_matcher.TargetEntry;

fn expectedKindForTargetEntry(te: TargetEntry) Io.File.Kind {
    if (te.isDirLike()) return .directory;
    if (std.mem.eql(u8, te.mode, "120000")) return .sym_link;
    return .file;
}

/// Runs `git write-tree` on `env` and verifies the resulting 40-hex tree SHA matches `expected_tree_sha`.
pub fn verifyIndexWriteTreeMatches(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    expected_tree_sha: [40]u8,
) !void {
    var wt_res = try runner.runExtGit(allocator, io, env, &.{"write-tree"}, true);
    defer wt_res.deinit(allocator);
    if (wt_res.exit_code != 0) return error.GitFailed;
    const actual_tree_sha = runner.parseShaHex(wt_res.stdout) orelse return error.RestoreTreeMismatch;
    if (!std.mem.eql(u8, &actual_tree_sha, &expected_tree_sha)) {
        return error.RestoreTreeMismatch;
    }
}

/// Verifies on disk after `checkout-index` that:
/// 1. Every entry in `restore_paths` exists (`O_NOFOLLOW`) with its expected `Io.File.Kind`.
/// 2. Every non-dir entry in `target_map` exists with expected kind, and no two distinct
///    `target_map` paths share the same `(dev, ino)` unless they are pre-existing hardlinks
///    (neither restored by `checkout-index`, non-directory, `nlink >= count`, and backed by
///    distinct physical directory entries rather than case/Unicode filesystem aliases).
///
/// Aggregates all required `(child_dev_ino -> needed_count)` per parent directory first and
/// scans each affected parent directory at most **once** ($O(\text{dirents})$ total instead
/// of $O(M^2)$ when a single directory contains many distinct hardlink groups).
pub fn verifyPostCheckoutWorktree(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    restore_paths: []const []const u8,
) !void {
    var restore_set: std.StringHashMapUnmanaged(void) = .empty;
    defer restore_set.deinit(allocator);
    try restore_set.ensureTotalCapacity(allocator, @intCast(restore_paths.len));
    for (restore_paths) |rel| {
        restore_set.putAssumeCapacity(rel, {});
        const te = target_map.get(rel) orelse return error.RestoreWorktreeMismatch;
        const st = worktree_fd.statDevInoAtRootNoFollow(io, root_dir, rel) orelse return error.RestoreWorktreeMismatch;
        if (st.kind != expectedKindForTargetEntry(te)) return error.RestoreWorktreeMismatch;
    }

    const SeenRecord = struct {
        first_rel: []const u8,
        any_restored: bool,
        count: u64,
    };
    var seen_inodes: std.AutoHashMapUnmanaged(DevIno, SeenRecord) = .empty;
    defer seen_inodes.deinit(allocator);
    try seen_inodes.ensureTotalCapacity(allocator, @intCast(target_map.count()));

    var dup_paths: std.AutoHashMapUnmanaged(DevIno, std.ArrayList([]const u8)) = .empty;
    defer {
        var dp_cleanup = dup_paths.valueIterator();
        while (dp_cleanup.next()) |list_ptr| {
            list_ptr.deinit(allocator);
        }
        dup_paths.deinit(allocator);
    }

    var t_it = target_map.iterator();
    while (t_it.next()) |kv| {
        const rel = kv.key_ptr.*;
        const te = kv.value_ptr.*;
        const was_restored = restore_set.contains(rel);
        const st = worktree_fd.statDevInoAtRootNoFollow(io, root_dir, rel) orelse {
            if (te.isDirLike() and !was_restored) continue;
            return error.RestoreWorktreeMismatch;
        };
        if (st.kind != expectedKindForTargetEntry(te)) return error.RestoreWorktreeMismatch;

        const gop = seen_inodes.getOrPutAssumeCapacity(st.dev_ino);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{
                .first_rel = rel,
                .any_restored = was_restored,
                .count = 1,
            };
        } else {
            gop.value_ptr.count += 1;
            if (was_restored) gop.value_ptr.any_restored = true;
            if (te.isDirLike() or st.kind == .directory) return error.RestoreWorktreeMismatch;
            if (gop.value_ptr.any_restored) return error.RestoreWorktreeMismatch;
            if (st.nlink < gop.value_ptr.count) return error.RestoreWorktreeMismatch;
            const dgop = try dup_paths.getOrPut(allocator, st.dev_ino);
            if (!dgop.found_existing) {
                dgop.value_ptr.* = .empty;
                try dgop.value_ptr.append(allocator, gop.value_ptr.first_rel);
            }
            try dgop.value_ptr.append(allocator, rel);
        }
    }

    if (dup_paths.count() == 0) return;

    // Aggregate all duplicate `(child_dev_ino -> needed_count)` per parent directory `(dev, ino)`
    // first so each parent directory with `needed_count >= 2` is scanned at most ONCE (`O(dirents)`).
    const ParentScanPlan = struct {
        sample_rel: []const u8,
        needed_by_inode: std.AutoHashMapUnmanaged(DevIno, usize) = .empty,
        has_multi_in_same_dir: bool = false,

        fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            self.needed_by_inode.deinit(alloc);
            self.* = undefined;
        }
    };

    var plans_by_parent: std.AutoHashMapUnmanaged(DevIno, ParentScanPlan) = .empty;
    defer {
        var pit = plans_by_parent.valueIterator();
        while (pit.next()) |plan| plan.deinit(allocator);
        plans_by_parent.deinit(allocator);
    }

    var dp_it = dup_paths.iterator();
    while (dp_it.next()) |dup_entry| {
        const want_di = dup_entry.key_ptr.*;
        const paths = dup_entry.value_ptr.items;

        for (paths) |rel| {
            var ph = worktree_fd.openParentDirNoFollow(io, root_dir, rel) catch return error.RestoreWorktreeMismatch;
            defer ph.deinit(io);
            const st = worktree_fd.fstatatLeafNoFollow(io, ph.dir, ph.leaf) orelse return error.RestoreWorktreeMismatch;
            if (st.dev_ino.dev != want_di.dev or st.dev_ino.ino != want_di.ino) {
                return error.RestoreWorktreeMismatch;
            }
            const p_di = worktree_fd.statDirDevIno(io, ph.dir) orelse return error.RestoreWorktreeMismatch;
            const pgop = try plans_by_parent.getOrPut(allocator, p_di);
            if (!pgop.found_existing) {
                pgop.value_ptr.* = .{ .sample_rel = rel };
            }
            const ngop = try pgop.value_ptr.needed_by_inode.getOrPut(allocator, want_di);
            if (ngop.found_existing) {
                ngop.value_ptr.* += 1;
                pgop.value_ptr.has_multi_in_same_dir = true;
            } else {
                ngop.value_ptr.* = 1;
            }
        }
    }

    var plan_it = plans_by_parent.iterator();
    while (plan_it.next()) |plan_entry| {
        const expected_parent_di = plan_entry.key_ptr.*;
        const plan = plan_entry.value_ptr;
        if (!plan.has_multi_in_same_dir) continue;

        var unsatisfied_groups: usize = 0;
        var nit = plan.needed_by_inode.valueIterator();
        while (nit.next()) |needed_ptr| {
            if (needed_ptr.* >= 2) {
                unsatisfied_groups += 1;
            } else {
                needed_ptr.* = 0;
            }
        }
        if (unsatisfied_groups == 0) continue;

        var ph = worktree_fd.openParentDirNoFollow(io, root_dir, plan.sample_rel) catch return error.RestoreWorktreeMismatch;
        defer ph.deinit(io);
        const cur_parent_di = worktree_fd.statDirDevIno(io, ph.dir) orelse return error.RestoreWorktreeMismatch;
        if (cur_parent_di.dev != expected_parent_di.dev or cur_parent_di.ino != expected_parent_di.ino) {
            return error.RestoreWorktreeMismatch;
        }

        var iter = ph.dir.iterate();
        while (iter.next(io) catch null) |entry| {
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
            const est = worktree_fd.fstatatLeafNoFollow(io, ph.dir, entry.name) orelse continue;
            if (plan.needed_by_inode.getPtr(est.dev_ino)) |rem_ptr| {
                if (rem_ptr.* > 0) {
                    rem_ptr.* -= 1;
                    if (rem_ptr.* == 0) {
                        unsatisfied_groups -= 1;
                        if (unsatisfied_groups == 0) break;
                    }
                }
            }
        }
        if (unsatisfied_groups != 0) return error.RestoreWorktreeMismatch;
    }
}

pub fn createPosixHardLinkForTest(old_abs_z: [:0]const u8, new_abs_z: [:0]const u8) !void {
    if (comptime builtin.os.tag == .linux) {
        const rc = std.os.linux.linkat(
            std.os.linux.AT.FDCWD,
            old_abs_z.ptr,
            std.os.linux.AT.FDCWD,
            new_abs_z.ptr,
            0,
        );
        if (std.os.linux.errno(rc) != .SUCCESS) return error.LinkFailed;
        return;
    }
    if (comptime builtin.os.tag != .windows) {
        if (std.c.link(old_abs_z.ptr, new_abs_z.ptr) != 0) return error.LinkFailed;
        return;
    }
    return error.SkipZigTest;
}

test "verifyPostCheckoutWorktree and rollbackWorkspace preserve multi-hardlink files (nlink >= 3 across same & different dirs, plus M=64 groups in one dir) and reject case-aliased single dirents" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const seeds = @import("seeds.zig");
    const rollback = @import("rollback.zig");

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(root_path);

    const git_dir = try Dir.path.join(gpa, &.{ root_path, "repo.git" });
    defer gpa.free(git_dir);
    const ws_path = try Dir.path.join(gpa, &.{ root_path, "work" });
    defer gpa.free(ws_path);
    const index_path = try Dir.path.join(gpa, &.{ root_path, "meta", "index" });
    defer gpa.free(index_path);

    try Dir.cwd().createDirPath(io, git_dir);
    try Dir.cwd().createDirPath(io, ws_path);
    const meta_dir = try Dir.path.join(gpa, &.{ root_path, "meta" });
    defer gpa.free(meta_dir);
    try Dir.cwd().createDirPath(io, meta_dir);

    {
        var r = try runner.runBareGit(gpa, io, git_dir, &.{ "init", "--bare" }, false, null);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    const env: runner.GitEnv = .{
        .git_dir = git_dir,
        .work_tree = ws_path,
        .index_file = index_path,
    };

    const same_dir = try Dir.path.join(gpa, &.{ ws_path, "same" });
    defer gpa.free(same_dir);
    const many_dir = try Dir.path.join(gpa, &.{ ws_path, "same_many" });
    defer gpa.free(many_dir);
    const other_a_dir = try Dir.path.join(gpa, &.{ ws_path, "other_a" });
    defer gpa.free(other_a_dir);
    const other_b_dir = try Dir.path.join(gpa, &.{ ws_path, "nested", "other_b" });
    defer gpa.free(other_b_dir);
    const src_dir = try Dir.path.join(gpa, &.{ ws_path, "src" });
    defer gpa.free(src_dir);
    try Dir.cwd().createDirPath(io, same_dir);
    try Dir.cwd().createDirPath(io, many_dir);
    try Dir.cwd().createDirPath(io, other_a_dir);
    try Dir.cwd().createDirPath(io, other_b_dir);
    try Dir.cwd().createDirPath(io, src_dir);

    const h1_z = try std.fmt.allocPrintSentinel(gpa, "{s}/same/h1.txt", .{ws_path}, 0);
    defer gpa.free(h1_z);
    const h2_z = try std.fmt.allocPrintSentinel(gpa, "{s}/same/h2.txt", .{ws_path}, 0);
    defer gpa.free(h2_z);
    const h3_z = try std.fmt.allocPrintSentinel(gpa, "{s}/same/h3.txt", .{ws_path}, 0);
    defer gpa.free(h3_z);
    const h4_z = try std.fmt.allocPrintSentinel(gpa, "{s}/other_a/h4.txt", .{ws_path}, 0);
    defer gpa.free(h4_z);
    const h5_z = try std.fmt.allocPrintSentinel(gpa, "{s}/nested/other_b/h5.txt", .{ws_path}, 0);
    defer gpa.free(h5_z);
    const mod_abs = try Dir.path.join(gpa, &.{ ws_path, "src", "mod.txt" });
    defer gpa.free(mod_abs);

    try Dir.cwd().writeFile(io, .{ .sub_path = h1_z, .data = "five-way-hardlink\n" });
    try createPosixHardLinkForTest(h1_z, h2_z);
    try createPosixHardLinkForTest(h1_z, h3_z);
    try createPosixHardLinkForTest(h1_z, h4_z);
    try createPosixHardLinkForTest(h1_z, h5_z);
    try Dir.cwd().writeFile(io, .{ .sub_path = mod_abs, .data = "clean-v1\n" });

    // Also create M=64 distinct hardlink pairs inside a single directory `same_many/` to verify
    // single-pass per-parent-directory `O(dirents)` aggregation.
    const num_groups: usize = 64;
    for (0..num_groups) |g| {
        const a_z = try std.fmt.allocPrintSentinel(gpa, "{s}/same_many/g{d}_a.txt", .{ ws_path, g }, 0);
        defer gpa.free(a_z);
        const b_z = try std.fmt.allocPrintSentinel(gpa, "{s}/same_many/g{d}_b.txt", .{ ws_path, g }, 0);
        defer gpa.free(b_z);
        var payload_buf: [64]u8 = undefined;
        const payload = try std.fmt.bufPrint(&payload_buf, "group-{d}\n", .{g});
        try Dir.cwd().writeFile(io, .{ .sub_path = a_z, .data = payload });
        try createPosixHardLinkForTest(a_z, b_z);
    }

    {
        var add_r = try runner.runExtGit(gpa, io, env, &.{ "add", "-A" }, false);
        defer add_r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), add_r.exit_code);
    }
    const snap_sha: [40]u8 = blk: {
        var wt = try runner.runExtGit(gpa, io, env, &.{"write-tree"}, false);
        defer wt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), wt.exit_code);
        const tree_sha = runner.parseShaHex(wt.stdout).?;
        var ct = try runner.runBareGit(gpa, io, git_dir, &.{ "commit-tree", &tree_sha, "-m", "multi-hardlink snap" }, false, null);
        defer ct.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ct.exit_code);
        break :blk runner.parseShaHex(ct.stdout).?;
    };

    var root_dir = try worktree_fd.openRootDirNoFollow(io, ws_path);
    defer root_dir.close(io);
    const orig_di = worktree_fd.statDevInoAtRootNoFollow(io, root_dir, "same/h1.txt").?;
    try std.testing.expectEqual(@as(u64, 5), orig_di.nlink);

    // Dirty `src/mod.txt` + add untracked file, then rollback: all 5 hardlinks + all 64 pairs must stay preserved.
    try Dir.cwd().writeFile(io, .{ .sub_path = mod_abs, .data = "dirty-v2\n" });
    const untracked_abs = try Dir.path.join(gpa, &.{ ws_path, "scratch.tmp" });
    defer gpa.free(untracked_abs);
    try Dir.cwd().writeFile(io, .{ .sub_path = untracked_abs, .data = "temp\n" });

    var rep = try rollback.rollbackWorkspace(
        gpa,
        io,
        env,
        .{ .target_commit_sha = &snap_sha },
        &.{},
        seeds.default_ephemeral_patterns,
    );
    defer rep.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), rep.tracked_restored);
    try std.testing.expectEqual(@as(u64, 1), rep.untracked_deleted);

    for ([_][]const u8{
        "same/h1.txt",
        "same/h2.txt",
        "same/h3.txt",
        "other_a/h4.txt",
        "nested/other_b/h5.txt",
    }) |hl_rel| {
        const st = worktree_fd.statDevInoAtRootNoFollow(io, root_dir, hl_rel).?;
        try std.testing.expectEqual(orig_di.dev_ino.dev, st.dev_ino.dev);
        try std.testing.expectEqual(orig_di.dev_ino.ino, st.dev_ino.ino);
        try std.testing.expectEqual(@as(u64, 5), st.nlink);
    }

    for (0..num_groups) |g| {
        var rel_a_buf: [64]u8 = undefined;
        var rel_b_buf: [64]u8 = undefined;
        const rel_a = try std.fmt.bufPrint(&rel_a_buf, "same_many/g{d}_a.txt", .{g});
        const rel_b = try std.fmt.bufPrint(&rel_b_buf, "same_many/g{d}_b.txt", .{g});
        const st_a = worktree_fd.statDevInoAtRootNoFollow(io, root_dir, rel_a).?;
        const st_b = worktree_fd.statDevInoAtRootNoFollow(io, root_dir, rel_b).?;
        try std.testing.expectEqual(st_a.dev_ino.ino, st_b.dev_ino.ino);
        try std.testing.expectEqual(@as(u64, 2), st_a.nlink);
    }

    // If a case-insensitive filesystem aliases `other_a/h4.txt` and `other_a/H4.TXT` to the single dirent `h4.txt`
    // (even though `nlink == 5 >= 2` thanks to the links in `same/`), `verifyPostCheckoutWorktree` MUST reject it!
    if (runner.probeWorkTreeIgnoreCase(io, ws_path)) {
        var alias_map: std.StringHashMapUnmanaged(TargetEntry) = .empty;
        defer alias_map.deinit(gpa);
        const dummy_te: TargetEntry = .{
            .mode = "100644",
            .obj_type = "blob",
            .sha = "0123456789abcdef0123456789abcdef01234567".*,
        };
        try alias_map.put(gpa, "other_a/h4.txt", dummy_te);
        try alias_map.put(gpa, "other_a/H4.TXT", dummy_te);
        try std.testing.expectError(
            error.RestoreWorktreeMismatch,
            verifyPostCheckoutWorktree(gpa, io, root_dir, &alias_map, &.{}),
        );
    }
}
