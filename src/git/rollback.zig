//! Historical checkout (`fork --at <ckpt>`) and 4-class diff-only rollback with
//! FD-anchored deletions/timestamp updates and anti-stale timestamp bump
//! (DESIGN.md §5.3, §5.4).
//!
//! Modularized into focused sub-modules:
//! - `worktree_fd.zig`: `O_NOFOLLOW` FD traversal, stat, deletion, and parent pruning.
//! - `unicode_fold.zig`: APFS/Unicode Planes 0–16 NFD + D145 case folding & collision check.
//! - `fs_matcher.zig`: Git `-z` parsers, folded pattern matcher, and inode resolution.
//! - `rollback_preflight.zig`: Pre-mutation seed/ignored/build/symlink safety preflight.
//! - `rollback_verify.zig`: Post-checkout `write-tree` and $O(\text{dirents})$ inode verification.

const builtin = @import("builtin");
const std = @import("std");
const core = @import("core");
const runner = @import("runner.zig");

pub const worktree_fd = @import("worktree_fd.zig");
pub const unicode_fold = @import("unicode_fold.zig");
pub const fs_matcher = @import("fs_matcher.zig");
pub const rollback_preflight = @import("rollback_preflight.zig");
pub const rollback_verify = @import("rollback_verify.zig");

const Io = std.Io;
const Dir = Io.Dir;
const InodeType = worktree_fd.InodeType;

// Public helper re-exports preserving `git.rollback.*` API stability.
pub const TrackedModeMap = fs_matcher.TrackedModeMap;
pub const TargetEntry = fs_matcher.TargetEntry;
pub const AsciiIgnoreCaseContext = unicode_fold.AsciiIgnoreCaseContext;
pub const ICaseStringSet = unicode_fold.ICaseStringSet;
pub const ICaseDirIndex = unicode_fold.ICaseDirIndex;
pub const buildAncestorDirSet = unicode_fold.buildAncestorDirSet;
pub const buildTargetICaseDirIndex = unicode_fold.buildTargetICaseDirIndex;
pub const foldUnicodeComponent = unicode_fold.foldUnicodeComponent;
pub const checkTargetTreeRepresentable = unicode_fold.checkTargetTreeRepresentable;
pub const checkTargetTreeRepresentableWithDetail = unicode_fold.checkTargetTreeRepresentableWithDetail;
pub const freeStringSet = fs_matcher.freeStringSet;
pub const freeTrackedModeMap = fs_matcher.freeTrackedModeMap;
pub const freeTargetMap = fs_matcher.freeTargetMap;
pub const collectNullSeparatedSet = fs_matcher.collectNullSeparatedSet;
pub const parseLsFilesStageZ = fs_matcher.parseLsFilesStageZ;
pub const parseLsTreeZ = fs_matcher.parseLsTreeZ;
pub const preflightVerifyCleanCheckoutPaths = rollback_preflight.preflightVerifyCleanCheckoutPaths;
pub const verifyIndexWriteTreeMatches = rollback_verify.verifyIndexWriteTreeMatches;
pub const verifyPostCheckoutWorktree = rollback_verify.verifyPostCheckoutWorktree;

pub const RollbackOptions = struct {
    target_commit_sha: []const u8,
    clean_build: bool = false,
    /// When true, deletes `post_clone_ignored` entries while still preserving
    /// `inherited_seed` entries (and `ephemeral` unless `clean_build == true`).
    clean_ignored: bool = false,
    dry_run: bool = false,
    /// Optional highest artifact mtime observed before rollback (anti-stale mtime bump).
    artifact_max_mtime_ns: ?i128 = null,
    /// Optional full ephemeral policy patterns (used when `ephemeral_rel_paths` omits subtrees
    /// containing target-tracked files under `--clean-build`). Defaults to `ephemeral_rel_paths`.
    ephemeral_policy_paths: []const []const u8 = &.{},
    /// Set to `false` on entry and flipped to `true` immediately before any index or worktree write.
    out_mutated: ?*bool = null,
    /// Optional output slot populated with an `allocator`-owned copy of the exact conflicting
    /// relative path (or `"pathA vs pathB"` for colliding target trees) when rollback fails
    /// with a conflict error. Caller frees `if (conflict_path) |p| allocator.free(p)`.
    out_conflict_path: ?*?[]u8 = null,
};

pub const RollbackFileAction = enum {
    restore,
    delete,
    preserve,
};

pub const RollbackFileEntry = struct {
    rel_path: []u8,
    class: core.RollbackFileClass,
    action: RollbackFileAction,
};

pub const RollbackReport = struct {
    target_commit_sha: [40]u8,
    dry_run: bool,
    tracked_restored: u64 = 0,
    tracked_deleted: u64 = 0,
    seeds_preserved: u64 = 0,
    post_clone_ignored_preserved: u64 = 0,
    post_clone_ignored_deleted: u64 = 0,
    ephemeral_preserved: u64 = 0,
    ephemeral_deleted: u64 = 0,
    untracked_deleted: u64 = 0,
    bumped_mtime_ns: i128 = 0,
    files: []RollbackFileEntry = &.{},

    pub fn deinit(self: *RollbackReport, allocator: std.mem.Allocator) void {
        for (self.files) |entry| {
            allocator.free(entry.rel_path);
        }
        if (self.files.len > 0) {
            allocator.free(self.files);
        }
        self.* = undefined;
    }
};

fn recordPathOnFsConflict(
    allocator: std.mem.Allocator,
    out_conflict_path: ?*?[]u8,
    rel_path: []const u8,
    err: anyerror,
) std.mem.Allocator.Error!void {
    switch (err) {
        error.SymlinkEscape,
        error.UnexpectedDirectory,
        error.NotDir,
        error.PreservedSeedConflict,
        error.PreservedIgnoredConflict,
        error.PreservedBuildConflict,
        => try rollback_preflight.recordConflictPath(allocator, out_conflict_path, rel_path),
        else => {},
    }
}

fn deleteRelAtRootRecordingConflict(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel: []const u8,
    allow_dir: bool,
    out_conflict_path: ?*?[]u8,
) !void {
    worktree_fd.deleteEntryAtRoot(allocator, io, root_dir, rel, allow_dir) catch |err| {
        try recordPathOnFsConflict(allocator, out_conflict_path, rel, err);
        return err;
    };
}

fn appendNullSeparatedPaths(allocator: std.mem.Allocator, paths: []const []const u8) !std.ArrayList(u8) {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    for (paths) |rel| {
        try buf.appendSlice(allocator, rel);
        try buf.append(allocator, 0);
    }
    return buf;
}

/// Checks out `commit_sha` into `env.work_tree` using the external index (`fork --at <ckpt>`),
/// bumping mtime of all checked-out regular files to `now()` via FD-anchored handles.
pub fn checkoutCommitToWorkTree(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    commit_sha: []const u8,
) !void {
    const sha = runner.parseShaHex(commit_sha) orelse return error.InvalidSha;

    if (Dir.path.dirname(env.index_file)) |parent| {
        if (parent.len > 0) try Dir.cwd().createDirPath(io, parent);
    }
    try Dir.cwd().createDirPath(io, env.work_tree);

    var root_dir = try worktree_fd.openRootDirNoFollow(io, env.work_tree);
    defer root_dir.close(io);

    {
        var rt_res = try runner.runExtGit(allocator, io, env, &.{ "read-tree", &sha }, false);
        defer rt_res.deinit(allocator);
        if (rt_res.exit_code != 0) return error.GitFailed;
    }

    {
        var co_res = try runner.runExtGit(allocator, io, env, &.{ "checkout-index", "-a", "-f" }, false);
        defer co_res.deinit(allocator);
        if (co_res.exit_code != 0) return error.GitFailed;
    }

    const now_ns: i128 = @intCast(Io.Clock.real.now(io).toNanoseconds());
    var ls_res = try runner.runExtGit(allocator, io, env, &.{ "ls-files", "-z" }, true);
    defer ls_res.deinit(allocator);
    if (ls_res.exit_code != 0) return error.GitFailed;

    var it = std.mem.splitScalar(u8, ls_res.stdout, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        try worktree_fd.setFileMtimeNsAtRoot(io, root_dir, rec, now_ns);
    }
}

/// Rolls `env.work_tree` back to `opts.target_commit_sha` using diff-only index/worktree updates
/// and strictly FD-anchored deletions/timestamp bumps so unchanged tracked files preserve their
/// exact CoW inode, original mtime, and warm index stat cache entry.
pub fn rollbackWorkspace(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    opts: RollbackOptions,
    seed_rel_paths: []const []const u8,
    ephemeral_rel_paths: []const []const u8,
) !RollbackReport {
    if (opts.out_mutated) |m| m.* = false;
    if (opts.out_conflict_path) |cp| cp.* = null;
    const target_sha = runner.parseShaHex(opts.target_commit_sha) orelse return error.InvalidSha;
    std.debug.assert(core.isFullHexSha(&target_sha));

    const effective_eph_policy: []const []const u8 = if (opts.ephemeral_policy_paths.len > 0)
        opts.ephemeral_policy_paths
    else
        ephemeral_rel_paths;

    const now_ns: i128 = @intCast(Io.Clock.real.now(io).toNanoseconds());
    const artifact_floor_ns: i128 = if (opts.artifact_max_mtime_ns) |am|
        am + 1_000_000_000
    else
        0;
    const bumped_mtime_ns: i128 = @max(now_ns, artifact_floor_ns);

    var root_dir = worktree_fd.openRootDirNoFollow(io, env.work_tree) catch |err| {
        try recordPathOnFsConflict(allocator, opts.out_conflict_path, ".", err);
        return err;
    };
    defer root_dir.close(io);

    const ignore_case = runner.probeWorkTreeIgnoreCase(io, env.work_tree);
    const ignore_unicode_norm = ignore_case or (comptime builtin.os.tag == .macos);

    var fs_match_arena = std.heap.ArenaAllocator.init(allocator);
    defer fs_match_arena.deinit();
    const matcher = try fs_matcher.FsMatcher.init(
        fs_match_arena.allocator(),
        ignore_case,
        ignore_unicode_norm,
        seed_rel_paths,
        ephemeral_rel_paths,
        effective_eph_policy,
    );

    // 1. Resolve target commit's expected root tree SHA (`<target_sha>^{tree}`) and read entries.
    var tree_spec_buf: [47]u8 = undefined;
    const tree_spec = std.fmt.bufPrint(&tree_spec_buf, "{s}^{{tree}}", .{&target_sha}) catch unreachable;
    var tree_rev_res = try runner.runBareGit(
        allocator,
        io,
        env.git_dir,
        &.{ "rev-parse", "--verify", tree_spec },
        true,
        env.base_environ,
    );
    defer tree_rev_res.deinit(allocator);
    if (tree_rev_res.exit_code != 0) return error.GitFailed;
    const expected_tree_sha = runner.parseShaHex(tree_rev_res.stdout) orelse return error.InvalidSha;

    var target_res = try runner.runBareGit(
        allocator,
        io,
        env.git_dir,
        &.{ "ls-tree", "-r", "-z", &target_sha },
        true,
        env.base_environ,
    );
    defer target_res.deinit(allocator);
    if (target_res.exit_code != 0) return error.GitFailed;

    var target_map = try parseLsTreeZ(allocator, target_res.stdout);
    defer freeTargetMap(allocator, &target_map);

    var target_ancestors = try buildAncestorDirSet(TargetEntry, allocator, &target_map);
    defer target_ancestors.deinit(allocator);

    try checkTargetTreeRepresentableWithDetail(
        allocator,
        &target_map,
        &target_ancestors,
        ignore_case,
        ignore_unicode_norm,
        opts.out_conflict_path,
    );

    var target_icase_dirs = try buildTargetICaseDirIndex(allocator, &target_map, &target_ancestors, ignore_case);
    defer target_icase_dirs.deinit(allocator);

    // 2. Read currently tracked paths + modes before staging.
    var tracked_res = try runner.runExtGit(allocator, io, env, &.{ "ls-files", "-s", "-z" }, true);
    defer tracked_res.deinit(allocator);
    if (tracked_res.exit_code != 0) return error.GitFailed;

    var current_tracked_map = try parseLsFilesStageZ(allocator, tracked_res.stdout);
    defer freeTrackedModeMap(allocator, &current_tracked_map);

    var current_tracked_ancestors = try buildAncestorDirSet(bool, allocator, &current_tracked_map);
    defer current_tracked_ancestors.deinit(allocator);

    var current_tracked_icase_ancestors: ICaseStringSet = if (ignore_case)
        try unicode_fold.buildICaseSetFromStringSet(allocator, &current_tracked_ancestors)
    else
        .empty;
    defer current_tracked_icase_ancestors.deinit(allocator);

    // 3. Read untracked non-ignored files before staging (so unignored seeds/ephemerals stay protected).
    var untracked_res = try runner.runExtGit(
        allocator,
        io,
        env,
        &.{ "ls-files", "--others", "--exclude-standard", "-z" },
        true,
    );
    defer untracked_res.deinit(allocator);
    if (untracked_res.exit_code != 0) return error.GitFailed;

    var untracked_set = try collectNullSeparatedSet(allocator, untracked_res.stdout);
    defer freeStringSet(allocator, &untracked_set);
    try runner.filterPhantomUntrackedSet(allocator, io, root_dir, &current_tracked_map, &untracked_set);

    // 4. Read ignored files/dirs (collapsed via --directory).
    var ignored_res = try runner.runExtGit(
        allocator,
        io,
        env,
        &.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z" },
        true,
    );
    defer ignored_res.deinit(allocator);
    if (ignored_res.exit_code != 0) return error.GitFailed;

    var deletable_ignored_pre: std.ArrayList([]const u8) = .empty;
    defer deletable_ignored_pre.deinit(allocator);
    if (opts.clean_build or opts.clean_ignored) {
        var pre_it = std.mem.splitScalar(u8, ignored_res.stdout, 0);
        while (pre_it.next()) |raw| {
            const rel = runner.normalizeRelPath(raw);
            if (rel.len == 0) continue;
            if (matcher.matchesEphemeral(allocator, rel)) {
                if (opts.clean_build) try deletable_ignored_pre.append(allocator, rel);
            } else if (matcher.matchesEphemeralPolicy(allocator, rel)) {
                // Ephemeral directory skipped from whole-dir deletion because target tracks files inside it.
            } else if (!matcher.isSeedPathOrParent(allocator, rel)) {
                if (opts.clean_ignored) try deletable_ignored_pre.append(allocator, rel);
            }
        }
    }

    var seed_inodes: std.AutoHashMapUnmanaged(InodeType, void) = .empty;
    defer seed_inodes.deinit(allocator);
    if (seed_rel_paths.len > 0) {
        try fs_matcher.populateLiteralCandidateInodes(allocator, io, root_dir, seed_rel_paths, &seed_inodes);
    }

    var ephemeral_inodes: std.AutoHashMapUnmanaged(InodeType, void) = .empty;
    defer ephemeral_inodes.deinit(allocator);
    if (!opts.clean_build and ephemeral_rel_paths.len > 0) {
        try fs_matcher.populateLiteralCandidateInodes(allocator, io, root_dir, ephemeral_rel_paths, &ephemeral_inodes);
    }

    var deletable_ignored_inodes: std.AutoHashMapUnmanaged(InodeType, void) = .empty;
    defer deletable_ignored_inodes.deinit(allocator);
    if (deletable_ignored_pre.items.len > 0) {
        try fs_matcher.populateLiteralCandidateInodes(allocator, io, root_dir, deletable_ignored_pre.items, &deletable_ignored_inodes);
    }

    var target_ancestor_inodes: std.AutoHashMapUnmanaged(InodeType, void) = .empty;
    defer target_ancestor_inodes.deinit(allocator);
    var target_ancestors_loaded = false;

    var outgoing_dir_shells: std.ArrayList([]const u8) = .empty;
    defer outgoing_dir_shells.deinit(allocator);

    // 5. Pre-validate symlink containment, preserved seed/ignored/build collisions, and unexpected
    //    file-to-dir transitions BEFORE `git add -A` or any mutation.
    try preflightVerifyCleanCheckoutPaths(
        allocator,
        io,
        root_dir,
        .{
            .current_tracked = &current_tracked_map,
            .current_tracked_ancestors = &current_tracked_ancestors,
            .current_tracked_icase_ancestors = &current_tracked_icase_ancestors,
            .target_map = &target_map,
            .target_ancestors = &target_ancestors,
            .target_icase_dirs = &target_icase_dirs,
            .target_ancestor_inodes = &target_ancestor_inodes,
            .target_ancestors_loaded = &target_ancestors_loaded,
            .untracked_set = &untracked_set,
            .deletable_ignored = deletable_ignored_pre.items,
            .fs_matcher = &matcher,
            .seed_rel_paths = seed_rel_paths,
            .ephemeral_policy_paths = effective_eph_policy,
            .seed_inodes = &seed_inodes,
            .ephemeral_inodes = &ephemeral_inodes,
            .deletable_ignored_inodes = &deletable_ignored_inodes,
            .clean_build = opts.clean_build,
            .clean_ignored = opts.clean_ignored,
            .ignore_case = ignore_case,
            .out_conflict_path = opts.out_conflict_path,
        },
        &outgoing_dir_shells,
    );

    var report: RollbackReport = .{
        .target_commit_sha = target_sha,
        .dry_run = opts.dry_run,
        .bumped_mtime_ns = bumped_mtime_ns,
    };

    var entries: std.ArrayList(RollbackFileEntry) = .empty;
    errdefer {
        for (entries.items) |entry| allocator.free(entry.rel_path);
        entries.deinit(allocator);
    }

    var restore_paths: std.ArrayList([]const u8) = .empty;
    defer restore_paths.deinit(allocator);
    var typechange_paths: std.ArrayList([]const u8) = .empty;
    defer typechange_paths.deinit(allocator);
    var to_delete_tracked: std.ArrayList([]const u8) = .empty;
    defer to_delete_tracked.deinit(allocator);
    var to_delete_untracked: std.ArrayList([]const u8) = .empty;
    defer to_delete_untracked.deinit(allocator);
    var to_delete_ephemeral: std.ArrayList([]const u8) = .empty;
    defer to_delete_ephemeral.deinit(allocator);
    var to_delete_ignored: std.ArrayList([]const u8) = .empty;
    defer to_delete_ignored.deinit(allocator);
    var remove_from_index: std.ArrayList([]const u8) = .empty;
    defer remove_from_index.deinit(allocator);
    var remove_from_index_set: std.StringHashMapUnmanaged(void) = .empty;
    defer remove_from_index_set.deinit(allocator);

    // 6-7. Compute diff against target commit with `--no-renames` (`<status>\0<path>\0`).
    var diff_res = if (opts.dry_run) blk: {
        var dr = try runner.runExtGit(
            allocator,
            io,
            env,
            &.{ "-c", "diff.autoRefreshIndex=false", "diff", "--name-status", "--no-renames", "-z", &target_sha, "--" },
            true,
        );
        errdefer dr.deinit(allocator);
        if (dr.exit_code != 0) return error.GitFailed;
        break :blk dr;
    } else blk: {
        if (opts.out_mutated) |m| m.* = true;
        var add_res = try runner.runExtGit(allocator, io, env, &.{ "add", "-A" }, false);
        defer add_res.deinit(allocator);
        if (add_res.exit_code != 0) return error.GitFailed;
        try runner.deduplicateIndexAliases(allocator, io, env);

        var di = try runner.runExtGit(
            allocator,
            io,
            env,
            &.{ "diff-index", "--cached", "--name-status", "--no-renames", "-z", &target_sha },
            true,
        );
        errdefer di.deinit(allocator);
        if (di.exit_code != 0) return error.GitFailed;
        break :blk di;
    };
    defer diff_res.deinit(allocator);

    var diff_pos: usize = 0;
    while (diff_pos < diff_res.stdout.len) {
        const status_nul = std.mem.indexOfScalarPos(u8, diff_res.stdout, diff_pos, 0) orelse break;
        const status_str = diff_res.stdout[diff_pos..status_nul];
        if (status_str.len == 0) break;

        const path_start = status_nul + 1;
        if (path_start >= diff_res.stdout.len) break;
        const path_nul = std.mem.indexOfScalarPos(u8, diff_res.stdout, path_start, 0) orelse diff_res.stdout.len;
        const raw_path = diff_res.stdout[path_start..path_nul];
        diff_pos = @min(path_nul + 1, diff_res.stdout.len);

        const norm = runner.normalizeRelPath(raw_path);
        if (norm.len == 0) continue;

        switch (status_str[0]) {
            'M', 'D', 'T' => {
                if (target_map.getPtr(norm)) |te_ptr| {
                    if (opts.dry_run) {
                        const check_disk = (status_str[0] != 'D') or untracked_set.contains(norm);
                        if (check_disk and fs_matcher.worktreeEntryMatchesTarget(io, root_dir, norm, te_ptr.*)) {
                            continue;
                        }
                    }
                    const key = target_map.getKey(norm).?;
                    report.tracked_restored += 1;
                    try restore_paths.append(allocator, key);
                    if (status_str[0] == 'T') {
                        try typechange_paths.append(allocator, key);
                    }
                    const dup = try allocator.dupe(u8, key);
                    {
                        errdefer allocator.free(dup);
                        try entries.append(allocator, .{
                            .rel_path = dup,
                            .class = .tracked,
                            .action = .restore,
                        });
                    }
                }
            },
            'A' => {
                if (untracked_set.getKey(norm)) |ukey| {
                    if (!remove_from_index_set.contains(ukey)) {
                        try remove_from_index_set.put(allocator, ukey, {});
                        try remove_from_index.append(allocator, ukey);
                    }
                } else {
                    const dup = try allocator.dupe(u8, norm);
                    {
                        errdefer allocator.free(dup);
                        try entries.append(allocator, .{
                            .rel_path = dup,
                            .class = .tracked,
                            .action = .delete,
                        });
                    }
                    report.tracked_deleted += 1;
                    try to_delete_tracked.append(allocator, dup);
                    if (!remove_from_index_set.contains(dup)) {
                        try remove_from_index_set.put(allocator, dup, {});
                        try remove_from_index.append(allocator, dup);
                    }
                }
            },
            else => {},
        }
    }

    // 8. Classify untracked non-ignored files (preserve seeds / ephemeral unless clean_build).
    {
        var u_it = untracked_set.keyIterator();
        while (u_it.next()) |key| {
            const rel = key.*;
            if (target_map.contains(rel)) continue;
            if (matcher.matchesEphemeral(allocator, rel)) {
                if (opts.clean_build) {
                    report.ephemeral_deleted += 1;
                    try to_delete_ephemeral.append(allocator, rel);
                } else {
                    report.ephemeral_preserved += 1;
                }
                continue;
            }
            if (matcher.matchesEphemeralPolicy(allocator, rel)) {
                report.ephemeral_preserved += 1;
                continue;
            }
            const is_seed_alias = matcher.isSeedPathOrParent(allocator, rel) or blk_ino: {
                if ((!ignore_case and !ignore_unicode_norm) or seed_inodes.count() == 0) break :blk_ino false;
                const st_u = worktree_fd.statRelAtRootNoFollow(io, root_dir, rel) orelse break :blk_ino false;
                break :blk_ino seed_inodes.contains(st_u.inode);
            };
            if (is_seed_alias) {
                report.seeds_preserved += 1;
                const dup = try allocator.dupe(u8, rel);
                {
                    errdefer allocator.free(dup);
                    try entries.append(allocator, .{
                        .rel_path = dup,
                        .class = .inherited_seed,
                        .action = .preserve,
                    });
                }
                continue;
            }

            report.untracked_deleted += 1;
            try to_delete_untracked.append(allocator, rel);
            const dup = try allocator.dupe(u8, rel);
            {
                errdefer allocator.free(dup);
                try entries.append(allocator, .{
                    .rel_path = dup,
                    .class = .untracked,
                    .action = .delete,
                });
            }
        }
    }

    // 9. Classify ignored entries (ephemeral / inherited_seed / post_clone_ignored).
    {
        var seen_ignored: std.StringHashMapUnmanaged(void) = .empty;
        defer seen_ignored.deinit(allocator);

        var it = std.mem.splitScalar(u8, ignored_res.stdout, 0);
        while (it.next()) |raw| {
            const rel = runner.normalizeRelPath(raw);
            if (rel.len == 0 or seen_ignored.contains(rel)) continue;
            try seen_ignored.put(allocator, rel, {});

            if (matcher.matchesEphemeral(allocator, rel)) {
                if (opts.clean_build) {
                    report.ephemeral_deleted += 1;
                    try to_delete_ephemeral.append(allocator, rel);
                } else {
                    report.ephemeral_preserved += 1;
                }
                continue;
            }
            if (matcher.matchesEphemeralPolicy(allocator, rel)) {
                report.ephemeral_preserved += 1;
                continue;
            }
            const is_seed_alias = matcher.isSeedPathOrParent(allocator, rel) or blk_ino: {
                if ((!ignore_case and !ignore_unicode_norm) or seed_inodes.count() == 0) break :blk_ino false;
                const st_i = worktree_fd.statRelAtRootNoFollow(io, root_dir, rel) orelse break :blk_ino false;
                break :blk_ino seed_inodes.contains(st_i.inode);
            };
            if (is_seed_alias) {
                report.seeds_preserved += 1;
                const dup = try allocator.dupe(u8, rel);
                {
                    errdefer allocator.free(dup);
                    try entries.append(allocator, .{
                        .rel_path = dup,
                        .class = .inherited_seed,
                        .action = .preserve,
                    });
                }
                continue;
            }

            const dup = try allocator.dupe(u8, rel);
            {
                errdefer allocator.free(dup);
                try entries.append(allocator, .{
                    .rel_path = dup,
                    .class = .post_clone_ignored,
                    .action = if (opts.clean_ignored) .delete else .preserve,
                });
            }
            if (opts.clean_ignored) {
                report.post_clone_ignored_deleted += 1;
                try to_delete_ignored.append(allocator, dup);
            } else {
                report.post_clone_ignored_preserved += 1;
            }
        }
    }

    if (!opts.dry_run) {
        var outgoing_gitlink_dirs: std.ArrayList([]const u8) = .empty;
        defer outgoing_gitlink_dirs.deinit(allocator);

        for (to_delete_tracked.items) |rel| {
            if (current_tracked_map.get(rel) orelse false) {
                if (worktree_fd.statRelAtRootNoFollow(io, root_dir, rel)) |st| {
                    if (st.kind == .directory) {
                        try outgoing_gitlink_dirs.append(allocator, rel);
                        continue;
                    }
                }
            }
            try deleteRelAtRootRecordingConflict(allocator, io, root_dir, rel, false, opts.out_conflict_path);
        }
        for (to_delete_untracked.items) |rel| {
            try deleteRelAtRootRecordingConflict(allocator, io, root_dir, rel, false, opts.out_conflict_path);
        }
        if (opts.clean_build) {
            for (to_delete_ephemeral.items) |rel| {
                try deleteRelAtRootRecordingConflict(allocator, io, root_dir, rel, true, opts.out_conflict_path);
            }
        }
        if (opts.clean_ignored) {
            for (to_delete_ignored.items) |rel| {
                try deleteRelAtRootRecordingConflict(allocator, io, root_dir, rel, true, opts.out_conflict_path);
            }
        }
        for (typechange_paths.items) |rel| {
            if (worktree_fd.statRelAtRootNoFollow(io, root_dir, rel)) |st| {
                if (st.kind == .directory) continue;
            }
            try deleteRelAtRootRecordingConflict(allocator, io, root_dir, rel, false, opts.out_conflict_path);
        }

        for (outgoing_dir_shells.items) |rel| {
            worktree_fd.pruneOutgoingDirShellAtRoot(allocator, io, root_dir, rel) catch |err| {
                try recordPathOnFsConflict(allocator, opts.out_conflict_path, rel, err);
                return err;
            };
        }

        var non_prunable_dirs: std.StringHashMapUnmanaged(void) = .empty;
        defer non_prunable_dirs.deinit(allocator);

        const prune_ctx: fs_matcher.PruneParentCtx = .{
            .allocator = allocator,
            .target_map = &target_map,
            .target_ancestors = &target_ancestors,
            .target_icase_dirs = &target_icase_dirs,
            .target_ancestor_inodes = &target_ancestor_inodes,
            .target_ancestors_loaded = &target_ancestors_loaded,
            .non_prunable_dirs = &non_prunable_dirs,
            .fs_matcher = &matcher,
            .seed_inodes = &seed_inodes,
            .ephemeral_inodes = &ephemeral_inodes,
            .clean_build = opts.clean_build,
            .ignore_case = ignore_case,
        };

        for (outgoing_gitlink_dirs.items) |rel| {
            try worktree_fd.pruneUnusedOutgoingGitlinkAtRoot(io, root_dir, rel, &prune_ctx);
        }
        for ([_][]const []const u8{
            to_delete_tracked.items,
            to_delete_untracked.items,
            if (opts.clean_build) to_delete_ephemeral.items else &.{},
            if (opts.clean_ignored) to_delete_ignored.items else &.{},
            outgoing_dir_shells.items,
        }) |slice| {
            for (slice) |rel| worktree_fd.pruneEmptyParentsAtRoot(io, root_dir, rel, &prune_ctx);
        }

        for (restore_paths.items) |rel| {
            const te = target_map.get(rel) orelse continue;
            if (te.isDirLike()) {
                if (worktree_fd.statRelAtRootNoFollow(io, root_dir, rel)) |st| {
                    if (st.kind != .directory) {
                        try deleteRelAtRootRecordingConflict(allocator, io, root_dir, rel, false, opts.out_conflict_path);
                    }
                }
                continue;
            }
            worktree_fd.prepareTargetNonDirLeafAtRoot(allocator, io, root_dir, rel, std.mem.eql(u8, te.mode, "120000")) catch |err| {
                try recordPathOnFsConflict(allocator, opts.out_conflict_path, rel, err);
                return err;
            };
        }

        if (remove_from_index.items.len > 0) {
            var rm_buf = try appendNullSeparatedPaths(allocator, remove_from_index.items);
            defer rm_buf.deinit(allocator);
            var rm_res = try runner.runExtGitWithStdin(allocator, io, env, &.{ "update-index", "-z", "--force-remove", "--stdin" }, rm_buf.items, false);
            defer rm_res.deinit(allocator);
            if (rm_res.exit_code != 0) return error.GitFailed;
        }

        if (restore_paths.items.len > 0) {
            var info_buf: std.ArrayList(u8) = .empty;
            defer info_buf.deinit(allocator);
            for (restore_paths.items) |rel| {
                const te = target_map.get(rel) orelse continue;
                try info_buf.print(allocator, "{s} {s} {s}\t{s}", .{ te.mode, te.obj_type, &te.sha, rel });
                try info_buf.append(allocator, 0);
            }
            var ui_res = try runner.runExtGitWithStdin(allocator, io, env, &.{ "update-index", "-z", "--index-info" }, info_buf.items, false);
            defer ui_res.deinit(allocator);
            if (ui_res.exit_code != 0) return error.GitFailed;
        }

        if (restore_paths.items.len == 0 and remove_from_index.items.len == 0) {
            core.rv.hit(.restore_zero_diff_write_tree);
        }
        try verifyIndexWriteTreeMatches(allocator, io, env, expected_tree_sha);

        for (restore_paths.items) |rel| {
            var ph = worktree_fd.openParentDirNoFollow(io, root_dir, rel) catch continue;
            if (ph.owned) worktree_fd.ensureDirOwnerWritable(io, ph.dir);
            ph.deinit(io);
        }

        if (restore_paths.items.len > 0) {
            var co_buf = try appendNullSeparatedPaths(allocator, restore_paths.items);
            defer co_buf.deinit(allocator);
            var co_res = try runner.runExtGitWithStdin(allocator, io, env, &.{ "checkout-index", "-f", "-z", "--stdin" }, co_buf.items, false);
            defer co_res.deinit(allocator);
            if (co_res.exit_code != 0) return error.GitFailed;
        }

        for (restore_paths.items) |rel| {
            const te = target_map.get(rel) orelse continue;
            if (te.isDirLike()) continue;
            worktree_fd.setFileMtimeNsAtRoot(io, root_dir, rel, bumped_mtime_ns) catch |err| {
                try recordPathOnFsConflict(allocator, opts.out_conflict_path, rel, err);
                return err;
            };
        }

        try verifyPostCheckoutWorktree(allocator, io, root_dir, &target_map, restore_paths.items);

        if (restore_paths.items.len > 0) {
            var refresh_buf: std.ArrayList(u8) = .empty;
            defer refresh_buf.deinit(allocator);
            for (restore_paths.items) |rel| {
                const te = target_map.get(rel) orelse continue;
                if (te.isDirLike()) continue;
                try refresh_buf.appendSlice(allocator, rel);
                try refresh_buf.append(allocator, 0);
            }
            if (refresh_buf.items.len > 0) {
                var rf_res = runner.runExtGitWithStdin(
                    allocator,
                    io,
                    env,
                    &.{ "update-index", "-z", "--stdin" },
                    refresh_buf.items,
                    false,
                ) catch null;
                if (rf_res) |*r| r.deinit(allocator);
            }
            try verifyIndexWriteTreeMatches(allocator, io, env, expected_tree_sha);
        }
    }

    report.files = try entries.toOwnedSlice(allocator);
    return report;
}

test {
    _ = worktree_fd;
    _ = unicode_fold;
    _ = fs_matcher;
    _ = rollback_preflight;
    _ = rollback_verify;
}
