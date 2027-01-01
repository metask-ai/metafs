//! Read-only tree SHA / diff inspection and mutating checkpoint creation (DESIGN.md §5.4).

const builtin = @import("builtin");
const std = @import("std");
const base = @import("base.zig");
const index_fast = @import("index_fast.zig");
const refs = @import("refs.zig");
const runner = @import("runner.zig");
const worktree_fd = @import("worktree_fd.zig");
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

const max_argv_path_bytes: usize = 64 * 1024;

/// Pure Git diff output (no store/lifecycle `NodeState` leak; export freshness invariant).
pub const DiffSummary = struct {
    files_changed: u64 = 0,
    additions: u64 = 0,
    deletions: u64 = 0,
    has_unmerged: bool = false,
};

pub const DiffTier = enum {
    index_fast_clean,
    index_fast_dirty,
    git_ls_fast,
    slow_fallback,
};

pub const DiffResult = struct {
    summary: DiffSummary,
    patch: []u8,
    tier: DiffTier = .slow_fallback,

    pub fn deinit(self: *DiffResult, allocator: std.mem.Allocator) void {
        allocator.free(self.patch);
        self.* = undefined;
    }
};

pub const CheckpointTier = enum {
    tier0_clean,
    tier1_inplace,
    tier2_incremental,
    tier3_slow_fallback,
};

pub const DiffTreeSpec = struct {
    work_tree: []const u8,
    index_file: []const u8,
    ephemeral_excludes: []const []const u8 = &.{},
};

pub const DiffEndpoint = union(enum) {
    snapshot: [40]u8,
    tree: DiffTreeSpec,
};

pub const CheckpointRefTarget = struct {
    git_ref: []const u8,
    expected_old_sha: [40]u8 = runner.zero_sha,
    pin_ref: ?[]const u8 = null,
    pin_sha: ?[40]u8 = null,
    out_ref_published: ?*bool = null,
    /// Optional v2 trailer metadata. When `seq` is non-null, `createCheckpointAtRef`
    /// appends `MetaFS-Node`, `MetaFS-Seq`, `MetaFS-Kind: snap` (plus optional
    /// `MetaFS-Origin` / `MetaFS-Public-Base` / `MetaFS-Host-Dirty` / `MetaFS-Born-Dirty`)
    /// trailers to the commit message.
    seq: ?u64 = null,
    node_id: ?[]const u8 = null,
    origin_sha: ?[40]u8 = null,
    public_base_sha: ?[40]u8 = null,
    host_dirty: bool = false,
    born_dirty: bool = false,
};

pub const CheckpointResult = struct {
    commit_sha: [40]u8,
    tree_sha: [40]u8,
    git_ref: []u8,
    unchanged: bool,
    files_changed: u64,
    tier: CheckpointTier = .tier3_slow_fallback,

    pub fn deinit(self: *CheckpointResult, allocator: std.mem.Allocator) void {
        allocator.free(self.git_ref);
        self.* = undefined;
    }
};

pub const FastStateDigest = struct {
    state_digest: [40]u8,
    cursor_tree_sha: [40]u8,
    changed_since_cursor: u32,
    is_clean_at_cursor: bool,
};

const DigestChange = struct { rel_path: []const u8, tag: u8 };

fn collectNonIgnoredUntrackedFiles(allocator: std.mem.Allocator, io: Io, work_tree: []const u8, untracked: []const index_fast.UntrackedCandidate, ci: *const runner.CheckIgnoreBatchResult, out_files: ?*std.ArrayList([]const u8)) !bool {
    for (ci.non_ignored) |ni| {
        var is_dir = false;
        for (untracked) |u| if (std.mem.eql(u8, u.rel_path, ni)) {
            is_dir = u.is_dir;
            break;
        };
        if (is_dir) {
            if (!isWorkTreeSubDirEmpty(io, work_tree, ni)) return false;
        } else if (out_files) |out| {
            try out.append(allocator, ni);
        } else return false;
    }
    return true;
}

fn filterScanUntracked(allocator: std.mem.Allocator, io: Io, env: runner.GitEnv, untracked: []const index_fast.UntrackedCandidate, out_files: ?*std.ArrayList([]const u8)) !bool {
    if (untracked.len == 0) return true;
    const cands = try buildIgnoreCandidates(allocator, untracked);
    defer if (cands.len > 0) allocator.free(cands);
    var ci = try runner.checkIgnoreBatch(allocator, io, env, cands);
    defer ci.deinit(allocator);
    return if (ci.all_ignored) true else collectNonIgnoredUntrackedFiles(allocator, io, env.work_tree, untracked, &ci, out_files);
}

fn hashCanonicalChange(hasher: *Sha256, io: Io, root_dir: ?Io.Dir, item: DigestChange) void {
    var hdr: [5]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], @intCast(@min(item.rel_path.len, std.math.maxInt(u32))), .little);
    hdr[4] = item.tag;
    hasher.update(&hdr);
    hasher.update(item.rel_path);
    var meta: [28]u8 = .{0} ** 28;
    if (item.tag != 'D') if (root_dir) |rd| if (worktree_fd.statRelAtRootNoFollow(io, rd, item.rel_path)) |st| {
        const perm: u32 = if (comptime builtin.os.tag == .windows) 0 else @intCast(st.permissions.toMode());
        const mode_kind_exec: u32 = switch (st.kind) {
            .file => if ((perm & 0o100) != 0) 0o100755 else 0o100644,
            .sym_link => 0o120000,
            else => @as(u32, @intFromEnum(st.kind)) + 1,
        };
        std.mem.writeInt(u32, meta[0..4], mode_kind_exec, .little);
        std.mem.writeInt(u64, meta[4..12], st.size, .little);
        std.mem.writeInt(i128, meta[12..28], st.mtime.toNanoseconds(), .little);
        hasher.update(&meta);
        if (st.kind == .sym_link) if (worktree_fd.openParentDirNoFollow(io, rd, item.rel_path)) |ph_val| {
            var ph = ph_val;
            defer ph.deinit(io);
            var link_buf: [Io.Dir.max_path_bytes]u8 = undefined;
            if (ph.dir.readLink(io, ph.leaf, &link_buf)) |n| hasher.update(link_buf[0..n]) else |_| {}
        } else |_| {};
        return;
    };
    hasher.update(&meta);
}

fn digestFromCanonicalChanges(io: Io, root_dir: ?Io.Dir, cursor_tree_sha: [40]u8, items: []DigestChange) FastStateDigest {
    if (items.len == 0) return .{ .state_digest = cursor_tree_sha, .cursor_tree_sha = cursor_tree_sha, .changed_since_cursor = 0, .is_clean_at_cursor = true };
    const Less = struct {
        fn lt(_: void, a: DigestChange, b: DigestChange) bool {
            const ord = std.mem.order(u8, a.rel_path, b.rel_path);
            return if (ord == .eq) a.tag < b.tag else ord == .lt;
        }
    };
    std.mem.sortUnstable(DigestChange, items, {}, Less.lt);
    var hasher = Sha256.init(.{});
    hasher.update(&cursor_tree_sha);
    var unique_count: usize = 0;
    for (items, 0..) |it, idx| {
        if (idx > 0 and std.mem.eql(u8, items[idx - 1].rel_path, it.rel_path)) continue;
        hashCanonicalChange(&hasher, io, root_dir, it);
        unique_count += 1;
    }
    var raw: [32]u8 = undefined;
    hasher.final(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    var out: [40]u8 = undefined;
    @memcpy(out[0..6], "dirty:");
    @memcpy(out[6..40], hex[0..34]);
    return .{ .state_digest = out, .cursor_tree_sha = cursor_tree_sha, .changed_since_cursor = @intCast(@min(unique_count, std.math.maxInt(u32))), .is_clean_at_cursor = false };
}

/// Computes a ~2ms read-only workspace state digest with zero `.git/objects` writes and zero temp indexes.
pub fn computeFastStateDigest(allocator: std.mem.Allocator, io: Io, env: runner.GitEnv, cursor_commit_sha: []const u8) !FastStateDigest {
    return computeFastStateDigestMode(allocator, io, env, cursor_commit_sha, true);
}

pub fn computeFastStateDigestMode(allocator: std.mem.Allocator, io: Io, env: runner.GitEnv, cursor_commit_sha: []const u8, allow_fast: bool) !FastStateDigest {
    const cursor_sha = runner.parseShaHex(cursor_commit_sha) orelse return error.InvalidSha;
    const cursor_tree_sha = index_fast.resolveCommitTreeShaFast(allocator, io, env.git_dir, cursor_sha) orelse
        try runner.resolveTreeSha(allocator, io, env.git_dir, cursor_sha, env.base_environ);
    var root_dir = Io.Dir.cwd().openDir(io, env.work_tree, .{ .follow_symlinks = false }) catch null;
    defer if (root_dir) |*rd| rd.close(io);

    if (allow_fast) if (index_fast.parseIndex(allocator, io, env)) |parsed_val| {
        var parsed = parsed_val;
        defer parsed.deinit(allocator);
        if (index_fast.verifyTrailer(&parsed)) {
            var scan = try index_fast.scanWorkTree(allocator, io, env, &parsed);
            defer scan.deinit(allocator);
            if (!scan.needs_fallback and parsed.root_tree_sha != null and std.mem.eql(u8, &std.fmt.bytesToHex(parsed.root_tree_sha.?, .lower), &cursor_tree_sha)) {
                var unignored: std.ArrayList([]const u8) = .empty;
                defer unignored.deinit(allocator);
                if (try filterScanUntracked(allocator, io, env, scan.untracked, &unignored)) {
                    var changes: std.ArrayList(DigestChange) = .empty;
                    defer changes.deinit(allocator);
                    for (scan.dirty) |d| {
                        const rel = parsed.entries[d.entry_idx].path;
                        if (!runner.matchesAnyExcludePattern(rel, env.ephemeral_excludes)) try changes.append(allocator, .{ .rel_path = rel, .tag = if (d.kind == .deleted) 'D' else 'M' });
                    }
                    for (unignored.items) |up| {
                        if (!runner.matchesAnyExcludePattern(up, env.ephemeral_excludes)) try changes.append(allocator, .{ .rel_path = up, .tag = 'U' });
                    }
                    return digestFromCanonicalChanges(io, root_dir, cursor_tree_sha, changes.items);
                }
            }
        }
    };

    var st_res = try runner.runExtGit(allocator, io, env, &.{ "--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=all" }, true);
    defer st_res.deinit(allocator);
    if (st_res.exit_code != 0) return error.GitFailed;
    var diff_res = try runner.runExtGit(allocator, io, env, &.{ "--no-optional-locks", "-c", "diff.autoRefreshIndex=false", "diff", "--no-renames", "--no-color", "--no-ext-diff", "--name-status", "-z", &cursor_sha, "--" }, true);
    defer diff_res.deinit(allocator);
    if (diff_res.exit_code != 0) return error.GitFailed;

    var changes: std.ArrayList(DigestChange) = .empty;
    defer changes.deinit(allocator);
    var dit = std.mem.splitScalar(u8, diff_res.stdout, 0);
    while (dit.next()) |code| {
        if (code.len == 0) continue;
        const rel = dit.next() orelse break;
        const target_rel = if (code[0] == 'R' or code[0] == 'C') (dit.next() orelse rel) else rel;
        if (runner.matchesAnyExcludePattern(target_rel, env.ephemeral_excludes)) continue;
        const tag: u8 = if (code[0] == 'D') 'D' else if (code[0] == 'A') 'U' else 'M';
        try changes.append(allocator, .{ .rel_path = target_rel, .tag = tag });
    }
    var sit = std.mem.splitScalar(u8, st_res.stdout, 0);
    while (sit.next()) |rec| {
        if (rec.len < 4) continue;
        const xy = rec[0..2];
        if (xy[0] == 'R' or xy[0] == 'C' or xy[1] == 'R' or xy[1] == 'C') _ = sit.next();
        if (!std.mem.eql(u8, xy, "??") or runner.matchesAnyExcludePattern(rec[3..], env.ephemeral_excludes)) continue;
        try changes.append(allocator, .{ .rel_path = rec[3..], .tag = 'U' });
    }
    return digestFromCanonicalChanges(io, root_dir, cursor_tree_sha, changes.items);
}

/// Computes the current workspace tree SHA without mutating `env.index_file`.
/// When the index `TREE` cache is valid and the worktree has zero dirty or unignored
/// untracked files, returns the cached root tree SHA directly (zero temp index copy,
/// zero `.git/objects/` writes). Otherwise falls back to a temporary index copy.
pub fn currentWorkTreeSha(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
) ![40]u8 {
    if (index_fast.parseIndex(allocator, io, env)) |parsed_val| {
        var parsed = parsed_val;
        defer parsed.deinit(allocator);

        if (parsed.root_tree_sha) |rts| {
            if (index_fast.verifyTrailer(&parsed)) {
                var scan = try index_fast.scanWorkTree(allocator, io, env, &parsed);
                defer scan.deinit(allocator);
                if (!scan.needs_fallback and scan.dirty.len == 0 and try filterScanUntracked(allocator, io, env, scan.untracked, null)) {
                    return std.fmt.bytesToHex(rts, .lower);
                }
            }
        }
    }

    var tmp = try runner.createTempIndexCopy(allocator, io, env);
    defer tmp.deinit(allocator, io);

    {
        var add_res = try runner.runGitAddAll(allocator, io, tmp.env);
        defer add_res.deinit(allocator);
        if (add_res.exit_code != 0) return error.GitFailed;
    }

    var wt_res = try runner.runExtGit(allocator, io, tmp.env, &.{"write-tree"}, false);
    defer wt_res.deinit(allocator);
    if (wt_res.exit_code != 0) return error.GitFailed;
    return runner.parseShaHex(wt_res.stdout) orelse error.InvalidSha;
}

const GitCmdCtx = struct {
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    args: []const []const u8,
    literal_pathspecs: bool = false,
    result: ?runner.RunResult = null,
    err: ?anyerror = null,
};

fn runExtGitReadOnlyThread(ctx: *GitCmdCtx) void {
    const res = (if (ctx.literal_pathspecs)
        runner.runExtGitLiteral(ctx.allocator, ctx.io, ctx.env, ctx.args, true)
    else
        runner.runExtGit(ctx.allocator, ctx.io, ctx.env, ctx.args, true)) catch |err| {
        ctx.err = err;
        return;
    };
    ctx.result = res;
}

const GitStdinCtx = struct {
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    args: []const []const u8,
    stdin_data: []const u8,
    optional_locks_zero: bool,
    result: ?runner.RunResult = null,
    err: ?anyerror = null,
};

fn runExtGitStdinThread(ctx: *GitStdinCtx) void {
    ctx.result = runner.runExtGitWithStdin(
        ctx.allocator,
        ctx.io,
        ctx.env,
        ctx.args,
        ctx.stdin_data,
        ctx.optional_locks_zero,
    ) catch |err| {
        ctx.err = err;
        return;
    };
}

const CheckIgnoreCtx = struct {
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    candidates: []const runner.IgnoreCandidate,
    result: ?runner.CheckIgnoreBatchResult = null,
    err: ?anyerror = null,
};

fn checkIgnoreThread(ctx: *CheckIgnoreCtx) void {
    ctx.result = runner.checkIgnoreBatch(
        ctx.allocator,
        ctx.io,
        ctx.env,
        ctx.candidates,
    ) catch |err| {
        ctx.err = err;
        return;
    };
}

const DiffTreeCtx = struct {
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    parent_sha: [40]u8,
    tree_sha: [40]u8,
    base_environ: ?*const std.process.Environ.Map,
    files_changed: u64 = 0,
    err: ?anyerror = null,
};

fn diffTreeCountThread(ctx: *DiffTreeCtx) void {
    var dt_res = runner.runBareGit(
        ctx.allocator,
        ctx.io,
        ctx.git_dir,
        &.{ "diff-tree", "-r", "--name-only", "-z", &ctx.parent_sha, &ctx.tree_sha },
        true,
        ctx.base_environ,
    ) catch |err| {
        ctx.err = err;
        return;
    };
    defer dt_res.deinit(ctx.allocator);
    if (dt_res.exit_code != 0) {
        ctx.err = if (runner.isObjectPrunedStderr(dt_res.stderr)) error.ObjectPruned else error.GitFailed;
        return;
    }
    var count: u64 = 0;
    var it = std.mem.splitScalar(u8, dt_res.stdout, 0);
    while (it.next()) |rec| {
        if (rec.len > 0) count += 1;
    }
    ctx.files_changed = count;
}

fn isWorkTreeSubDirEmpty(io: Io, work_tree: []const u8, rel_path: []const u8) bool {
    var root = Io.Dir.cwd().openDir(io, work_tree, .{ .follow_symlinks = false }) catch return false;
    defer root.close(io);
    var sub = root.openDir(io, rel_path, .{ .iterate = true, .follow_symlinks = false }) catch return false;
    defer sub.close(io);
    var it = sub.iterate();
    while (it.next(io) catch return false) |entry| {
        if (!std.mem.eql(u8, entry.name, ".") and !std.mem.eql(u8, entry.name, "..")) return false;
    }
    return true;
}

/// Post-`check-ignore` filter: returns true iff every non-ignored untracked candidate is
/// a genuinely empty directory (zero syscalls paid on `.gitignore`-excluded directories).
fn allNonIgnoredAreEmptyDirs(io: Io, work_tree: []const u8, untracked: []const index_fast.UntrackedCandidate, ci: *const runner.CheckIgnoreBatchResult) bool {
    return ci.all_ignored or (collectNonIgnoredUntrackedFiles(undefined, io, work_tree, untracked, ci, null) catch false);
}

fn buildIgnoreCandidates(
    allocator: std.mem.Allocator,
    untracked: []const index_fast.UntrackedCandidate,
) ![]runner.IgnoreCandidate {
    if (untracked.len == 0) return &.{};
    const out = try allocator.alloc(runner.IgnoreCandidate, untracked.len);
    for (untracked, 0..) |u, i| {
        out[i] = .{ .rel_path = u.rel_path, .is_dir = u.is_dir };
    }
    return out;
}

fn collectDirtyPathsBounded(
    allocator: std.mem.Allocator,
    parsed: *const index_fast.ParsedIndex,
    dirty: []const index_fast.DirtyEntry,
) !?[][]const u8 {
    var total_bytes: usize = 0;
    for (dirty) |d| {
        total_bytes += parsed.entries[d.entry_idx].path.len + 1;
        if (total_bytes > max_argv_path_bytes) return null;
    }
    const paths = try allocator.alloc([]const u8, dirty.len);
    for (dirty, 0..) |d, i| {
        paths[i] = parsed.entries[d.entry_idx].path;
    }
    return paths;
}

fn hasNestedExcludePattern(ephemeral_excludes: []const []const u8) bool {
    for (ephemeral_excludes) |raw_pat| {
        const pat = runner.normalizeExcludePattern(raw_pat);
        if (std.mem.indexOfScalar(u8, pat, '/') != null) return true;
    }
    return false;
}

fn lsOthersArgs(ephemeral_excludes: []const []const u8) []const []const u8 {
    return if (hasNestedExcludePattern(ephemeral_excludes))
        &.{ "ls-files", "--others", "--exclude-standard", "-z" }
    else
        &.{ "ls-files", "--others", "--exclude-standard", "--directory", "--no-empty-directory", "-z" };
}

/// Genuinely read-only cleanliness check against `target_sha`.
/// Performs zero temp index copies, zero `git add`, zero `git write-tree`,
/// and zero writes to `.git/objects/`.
pub fn isWorkTreeCleanAgainst(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    target_sha: []const u8,
) !bool {
    const sha = runner.parseShaHex(target_sha) orelse return error.InvalidSha;

    if (index_fast.parseIndex(allocator, io, env)) |parsed_val| {
        var parsed = parsed_val;
        defer parsed.deinit(allocator);

        if (parsed.root_tree_sha) |rts| {
            const root_hex = std.fmt.bytesToHex(rts, .lower);
            const target_tree = index_fast.resolveCommitTreeShaFast(allocator, io, env.git_dir, sha) orelse
                try runner.resolveTreeSha(allocator, io, env.git_dir, sha, env.base_environ);

            if (std.mem.eql(u8, &root_hex, &target_tree)) fast_clean: {
                var scan = try index_fast.scanWorkTree(allocator, io, env, &parsed);
                defer scan.deinit(allocator);
                if (!scan.needs_fallback) {
                    if (scan.untracked.len > 0) {
                        var files: std.ArrayList([]const u8) = .empty;
                        defer files.deinit(allocator);
                        const no_nonempty_dir = try filterScanUntracked(allocator, io, env, scan.untracked, &files);
                        if (files.items.len > 0) return false;
                        if (!no_nonempty_dir) break :fast_clean;
                    }
                    if (scan.dirty.len == 0) return true;

                    if (try collectDirtyPathsBounded(allocator, &parsed, scan.dirty)) |dirty_paths| {
                        defer allocator.free(dirty_paths);
                        var args: std.ArrayList([]const u8) = .empty;
                        defer args.deinit(allocator);
                        try args.ensureTotalCapacity(allocator, 9 + dirty_paths.len);
                        args.appendSliceAssumeCapacity(&.{ "-c", "diff.autoRefreshIndex=false", "diff", "--no-color", "--no-ext-diff", "--numstat", "-z", &sha, "--" });
                        args.appendSliceAssumeCapacity(dirty_paths);

                        var diff_res = try runner.runExtGitLiteral(allocator, io, env, args.items, true);
                        defer diff_res.deinit(allocator);
                        if (diff_res.exit_code != 0) return error.GitFailed;
                        return diff_res.stdout.len == 0;
                    }
                }
            }
        }
    }

    const idx_scan = base.inspectIndexFile(allocator, io, env.index_file);
    if (!idx_scan.exists or !idx_scan.parsed_ok or idx_scan.has_unmerged) {
        return false;
    }

    {
        var diff_res = try runner.runExtGit(
            allocator,
            io,
            env,
            &.{ "-c", "diff.autoRefreshIndex=false", "diff", "--no-color", "--no-ext-diff", "--numstat", "-z", &sha, "--" },
            true,
        );
        defer diff_res.deinit(allocator);
        if (diff_res.exit_code != 0) return error.GitFailed;
        if (diff_res.stdout.len > 0) {
            var binary_only = true;
            var it = std.mem.splitScalar(u8, diff_res.stdout, 0);
            while (it.next()) |rec| {
                if (rec.len == 0) continue;
                if (!std.mem.startsWith(u8, rec, "-\t-\t")) {
                    binary_only = false;
                    break;
                }
            }
            if (!binary_only) return false;
            // With `diff.autoRefreshIndex=false`, Git emits `-\t-\t<file>` for touched-but-identical
            // binaries; patch mode emits empty stdout unless bytes actually differ.
            var patch_res = try runner.runExtGit(
                allocator,
                io,
                env,
                &.{ "-c", "diff.autoRefreshIndex=false", "diff", "--no-color", "--no-ext-diff", &sha, "--" },
                true,
            );
            defer patch_res.deinit(allocator);
            if (patch_res.exit_code != 0) return error.GitFailed;
            if (patch_res.stdout.len > 0) return false;
        }
    }

    var ls_res = try runner.runExtGit(allocator, io, env, lsOthersArgs(env.ephemeral_excludes), true);
    defer ls_res.deinit(allocator);
    if (ls_res.exit_code != 0) return error.GitFailed;
    return !(try runner.hasNonEphemeralUntracked(allocator, io, env, ls_res.stdout));
}

const ResolveTreeCtx = struct {
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    commit_sha: [40]u8,
    base_environ: ?*const std.process.Environ.Map,
    tree_sha: ?[40]u8 = null,
    err: ?anyerror = null,
};

fn resolveTreeThread(ctx: *ResolveTreeCtx) void {
    ctx.tree_sha = runner.resolveTreeSha(
        ctx.allocator,
        ctx.io,
        ctx.git_dir,
        ctx.commit_sha,
        ctx.base_environ,
    ) catch |err| {
        ctx.err = err;
        return;
    };
}

fn parseUintPrefix(s: []const u8, expected_a: []const u8, expected_b: []const u8) ?u64 {
    const sp = std.mem.indexOfScalar(u8, s, ' ') orelse return null;
    const num_str = s[0..sp];
    const rest = s[sp + 1 ..];
    if (!std.mem.eql(u8, rest, expected_a) and !std.mem.eql(u8, rest, expected_b)) return null;
    return std.fmt.parseInt(u64, num_str, 10) catch null;
}

/// Parses the trailing summary line of `git diff --stat` (with `LC_ALL=C`).
/// Returns `null` if non-empty stdout does not end with a recognized summary line.
pub fn parseDiffStatSummary(raw: []const u8) ?DiffSummary {
    const trimmed_end = std.mem.trimEnd(u8, raw, "\r\n");
    if (trimmed_end.len == 0) return .{};

    const line_start = if (std.mem.lastIndexOfScalar(u8, trimmed_end, '\n')) |nl| nl + 1 else 0;
    const line = std.mem.trim(u8, trimmed_end[line_start..], " \t\r");
    if (line.len == 0) return null;

    var parts = std.mem.splitSequence(u8, line, ", ");
    const first = parts.next() orelse return null;
    var summary: DiffSummary = .{
        .files_changed = parseUintPrefix(first, "file changed", "files changed") orelse return null,
    };

    var seen_ins = false;
    var seen_del = false;
    while (parts.next()) |part| {
        if (!seen_ins) {
            if (parseUintPrefix(part, "insertion(+)", "insertions(+)")) |n| {
                summary.additions = n;
                seen_ins = true;
                continue;
            }
        }
        if (!seen_del) {
            if (parseUintPrefix(part, "deletion(-)", "deletions(-)")) |n| {
                summary.deletions = n;
                seen_del = true;
                continue;
            }
        }
        return null;
    }
    return summary;
}

/// Diffs the full workspace (including newly added untracked non-ignored files) against `against_sha`.
/// Fast path uses `index_fast` + pathspec-scoped `git diff` when `env.index_file` is valid,
/// its `TREE` root matches `against_sha^{tree}`, and all untracked candidates are ignored.
pub fn diffWorkspace(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    against_sha: []const u8,
    stat_only: bool,
) !DiffResult {
    const sha = runner.parseShaHex(against_sha) orelse return error.InvalidSha;

    if (try diffWorkspaceIndexFast(allocator, io, env, sha, stat_only)) |fast_res| {
        return fast_res;
    }

    const fast_diff_args: []const []const u8 = if (stat_only)
        &.{ "-c", "diff.autoRefreshIndex=false", "diff", "--no-color", "--no-ext-diff", "--stat", &sha, "--" }
    else
        &.{ "-c", "diff.autoRefreshIndex=false", "diff", "--no-color", "--no-ext-diff", "--numstat", "-z", &sha, "--" };

    var ls_ctx: GitCmdCtx = .{
        .allocator = allocator,
        .io = io,
        .env = env,
        .args = lsOthersArgs(env.ephemeral_excludes),
    };
    var diff_ctx: GitCmdCtx = .{
        .allocator = allocator,
        .io = io,
        .env = env,
        .args = fast_diff_args,
    };

    const ls_thread: ?std.Thread = std.Thread.spawn(.{}, runExtGitReadOnlyThread, .{&ls_ctx}) catch null;
    const diff_thread: ?std.Thread = std.Thread.spawn(.{}, runExtGitReadOnlyThread, .{&diff_ctx}) catch null;

    // Overlap index parsing 100% with `git ls-files` and `git diff`.
    const idx_scan = base.inspectIndexFile(allocator, io, env.index_file);

    if (ls_thread == null) runExtGitReadOnlyThread(&ls_ctx);
    if (diff_thread == null) runExtGitReadOnlyThread(&diff_ctx);

    if (ls_thread) |t| t.join();
    if (diff_thread) |t| t.join();

    const fast_result: ?DiffResult = blk: {
        defer {
            if (ls_ctx.result) |*r| {
                r.deinit(allocator);
                ls_ctx.result = null;
            }
            if (diff_ctx.result) |*r| {
                r.deinit(allocator);
                diff_ctx.result = null;
            }
        }

        if (!idx_scan.exists or !idx_scan.parsed_ok or idx_scan.has_unmerged) break :blk null;
        if (diff_ctx.err) |e| return e;
        if (ls_ctx.err != null) break :blk null;

        const diff_res = diff_ctx.result orelse break :blk null;
        const ls_res = ls_ctx.result orelse break :blk null;
        if (diff_res.exit_code != 0 or ls_res.exit_code != 0) break :blk null;
        if (try runner.hasNonEphemeralUntracked(allocator, io, env, ls_res.stdout)) break :blk null;

        if (stat_only) {
            const summary = parseDiffStatSummary(diff_res.stdout) orelse break :blk null;
            const patch = try allocator.dupe(u8, diff_res.stdout);
            break :blk .{ .summary = summary, .patch = patch, .tier = .git_ls_fast };
        }

        var summary: DiffSummary = .{ .has_unmerged = false };
        parseNumstatZ(diff_res.stdout, &summary);
        const patch: []u8 = if (summary.files_changed == 0)
            try allocator.dupe(u8, "")
        else pblk: {
            var p_res = try runner.runExtGit(allocator, io, env, &.{ "-c", "diff.autoRefreshIndex=false", "diff", "--no-color", "--no-ext-diff", &sha, "--" }, true);
            errdefer p_res.deinit(allocator);
            if (p_res.exit_code != 0) return error.GitFailed;
            allocator.free(p_res.stderr);
            break :pblk p_res.stdout;
        };
        break :blk .{ .summary = summary, .patch = patch, .tier = .git_ls_fast };
    };
    if (fast_result) |res| return res;

    return diffWorkspaceSlow(allocator, io, env, sha, stat_only);
}

const VerifyTrailerCtx = struct {
    parsed: *const index_fast.ParsedIndex,
    ok: bool = false,
};

fn verifyTrailerThread(ctx: *VerifyTrailerCtx) void {
    ctx.ok = index_fast.verifyTrailer(ctx.parsed);
}

fn diffWorkspaceIndexFast(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    sha: [40]u8,
    stat_only: bool,
) !?DiffResult {
    var parsed = index_fast.parseIndexUnverified(allocator, io, env) orelse return null;
    defer parsed.deinit(allocator);

    var trailer_ctx: VerifyTrailerCtx = .{ .parsed = &parsed };
    var trailer_thread: ?std.Thread = if (parsed.bytes.len >= 256 * 1024)
        std.Thread.spawn(.{}, verifyTrailerThread, .{&trailer_ctx}) catch null
    else
        null;
    if (trailer_thread == null) trailer_ctx.ok = index_fast.verifyTrailer(&parsed);
    defer if (trailer_thread) |t| t.join();

    const root_sha = parsed.root_tree_sha orelse return null;
    const root_hex = std.fmt.bytesToHex(root_sha, .lower);

    var tree_ctx: ResolveTreeCtx = .{
        .allocator = allocator,
        .io = io,
        .git_dir = env.git_dir,
        .commit_sha = sha,
        .base_environ = env.base_environ,
    };
    var tree_thread: ?std.Thread = null;
    const loose_tree = index_fast.resolveCommitTreeShaFast(allocator, io, env.git_dir, sha);
    if (loose_tree == null) {
        tree_thread = std.Thread.spawn(.{}, resolveTreeThread, .{&tree_ctx}) catch null;
        if (tree_thread == null) resolveTreeThread(&tree_ctx);
    }
    defer if (tree_thread) |t| t.join();

    var scan = try index_fast.scanWorkTree(allocator, io, env, &parsed);
    defer scan.deinit(allocator);

    if (trailer_thread) |t| {
        t.join();
        trailer_thread = null;
    }
    if (!trailer_ctx.ok) return null;

    if (tree_thread) |t| {
        t.join();
        tree_thread = null;
    }
    const against_tree: [40]u8 = if (loose_tree) |lt|
        lt
    else if (tree_ctx.err) |e|
        return e
    else
        tree_ctx.tree_sha.?;

    if (scan.needs_fallback) return null;
    if (!std.mem.eql(u8, &root_hex, &against_tree)) return null;

    if (scan.dirty.len == 0 and scan.untracked.len == 0) {
        return .{ .summary = .{}, .patch = try allocator.dupe(u8, ""), .tier = .index_fast_clean };
    }

    const cands = try buildIgnoreCandidates(allocator, scan.untracked);
    defer if (cands.len > 0) allocator.free(cands);

    if (scan.dirty.len == 0) {
        var ci = runner.checkIgnoreBatch(allocator, io, env, cands) catch return null;
        defer ci.deinit(allocator);
        if (!allNonIgnoredAreEmptyDirs(io, env.work_tree, scan.untracked, &ci)) return null;
        return .{ .summary = .{}, .patch = try allocator.dupe(u8, ""), .tier = .index_fast_clean };
    }

    const dirty_paths = (try collectDirtyPathsBounded(allocator, &parsed, scan.dirty)) orelse return null;
    defer allocator.free(dirty_paths);

    var ci_ctx: CheckIgnoreCtx = .{
        .allocator = allocator,
        .io = io,
        .env = env,
        .candidates = cands,
    };
    var ci_thread: ?std.Thread = if (cands.len > 0)
        std.Thread.spawn(.{}, checkIgnoreThread, .{&ci_ctx}) catch null
    else
        null;
    defer {
        if (ci_thread) |t| t.join();
        if (ci_ctx.result) |*r| r.deinit(allocator);
    }

    if (stat_only) {
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(allocator);
        try args.ensureTotalCapacity(allocator, 8 + dirty_paths.len);
        args.appendSliceAssumeCapacity(&.{ "-c", "diff.autoRefreshIndex=false", "diff", "--no-color", "--no-ext-diff", "--stat", &sha, "--" });
        args.appendSliceAssumeCapacity(dirty_paths);

        var diff_res = try runner.runExtGitLiteral(allocator, io, env, args.items, true);
        defer diff_res.deinit(allocator);

        if (cands.len > 0) {
            if (ci_thread) |t| {
                t.join();
                ci_thread = null;
            } else {
                checkIgnoreThread(&ci_ctx);
            }
            if (ci_ctx.err != null) return null;
            const ci_res = ci_ctx.result orelse return null;
            if (!allNonIgnoredAreEmptyDirs(io, env.work_tree, scan.untracked, &ci_res)) return null;
        }

        if (diff_res.exit_code != 0) return error.GitFailed;
        const summary = parseDiffStatSummary(diff_res.stdout) orelse return null;
        return .{
            .summary = summary,
            .patch = try allocator.dupe(u8, diff_res.stdout),
            .tier = .index_fast_dirty,
        };
    }

    var num_args: std.ArrayList([]const u8) = .empty;
    defer num_args.deinit(allocator);
    try num_args.ensureTotalCapacity(allocator, 9 + dirty_paths.len);
    num_args.appendSliceAssumeCapacity(&.{ "-c", "diff.autoRefreshIndex=false", "diff", "--no-color", "--no-ext-diff", "--numstat", "-z", &sha, "--" });
    num_args.appendSliceAssumeCapacity(dirty_paths);

    var patch_args: std.ArrayList([]const u8) = .empty;
    defer patch_args.deinit(allocator);
    try patch_args.ensureTotalCapacity(allocator, 7 + dirty_paths.len);
    patch_args.appendSliceAssumeCapacity(&.{ "-c", "diff.autoRefreshIndex=false", "diff", "--no-color", "--no-ext-diff", &sha, "--" });
    patch_args.appendSliceAssumeCapacity(dirty_paths);

    var num_ctx: GitCmdCtx = .{
        .allocator = allocator,
        .io = io,
        .env = env,
        .args = num_args.items,
        .literal_pathspecs = true,
    };
    var patch_ctx: GitCmdCtx = .{
        .allocator = allocator,
        .io = io,
        .env = env,
        .args = patch_args.items,
        .literal_pathspecs = true,
    };

    const num_thread: ?std.Thread = std.Thread.spawn(.{}, runExtGitReadOnlyThread, .{&num_ctx}) catch null;
    const patch_thread: ?std.Thread = std.Thread.spawn(.{}, runExtGitReadOnlyThread, .{&patch_ctx}) catch null;
    if (num_thread == null) runExtGitReadOnlyThread(&num_ctx);
    if (patch_thread == null) runExtGitReadOnlyThread(&patch_ctx);
    if (num_thread) |t| t.join();
    if (patch_thread) |t| t.join();
    defer {
        if (num_ctx.result) |*r| r.deinit(allocator);
        if (patch_ctx.result) |*r| r.deinit(allocator);
    }

    if (cands.len > 0) {
        if (ci_thread) |t| {
            t.join();
            ci_thread = null;
        } else {
            checkIgnoreThread(&ci_ctx);
        }
        if (ci_ctx.err != null) return null;
        const ci_res = ci_ctx.result orelse return null;
        if (!allNonIgnoredAreEmptyDirs(io, env.work_tree, scan.untracked, &ci_res)) return null;
    }

    if (num_ctx.err) |e| return e;
    if (patch_ctx.err) |e| return e;
    const num_res = num_ctx.result orelse return error.GitFailed;
    const patch_res = patch_ctx.result orelse return error.GitFailed;
    if (num_res.exit_code != 0 or patch_res.exit_code != 0) return error.GitFailed;

    var summary: DiffSummary = .{ .has_unmerged = false };
    parseNumstatZ(num_res.stdout, &summary);
    const patch = if (summary.files_changed == 0)
        try allocator.dupe(u8, "")
    else
        try allocator.dupe(u8, patch_res.stdout);
    return .{ .summary = summary, .patch = patch, .tier = .index_fast_dirty };
}

pub fn diffWorkspaceSlow(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    sha: [40]u8,
    stat_only: bool,
) !DiffResult {
    var tmp = try runner.createTempIndexCopy(allocator, io, env);
    defer tmp.deinit(allocator, io);

    // Detect unmerged entries before `add -A` resolves/stages them in the temp index.
    var has_unmerged = false;
    {
        var u_res = try runner.runExtGit(allocator, io, tmp.env, &.{ "ls-files", "-u", "-z" }, true);
        defer u_res.deinit(allocator);
        if (u_res.exit_code == 0 and u_res.stdout.len > 0) {
            has_unmerged = true;
        }
    }

    {
        var add_res = try runner.runGitAddAll(allocator, io, tmp.env);
        defer add_res.deinit(allocator);
        if (add_res.exit_code != 0) return error.GitFailed;
    }

    var summary: DiffSummary = .{ .has_unmerged = has_unmerged };
    {
        var num_res = try runner.runExtGit(
            allocator,
            io,
            tmp.env,
            &.{ "diff", "--no-color", "--no-ext-diff", "--cached", "--numstat", "-z", &sha, "--" },
            true,
        );
        defer num_res.deinit(allocator);
        if (num_res.exit_code != 0) return error.GitFailed;
        parseNumstatZ(num_res.stdout, &summary);
    }

    const patch: []u8 = blk: {
        const diff_args: []const []const u8 = if (stat_only)
            &.{ "diff", "--no-color", "--no-ext-diff", "--cached", "--stat", &sha, "--" }
        else
            &.{ "diff", "--no-color", "--no-ext-diff", "--cached", &sha, "--" };
        var p_res = try runner.runExtGit(allocator, io, tmp.env, diff_args, true);
        errdefer p_res.deinit(allocator);
        if (p_res.exit_code != 0) return error.GitFailed;
        allocator.free(p_res.stderr);
        break :blk p_res.stdout;
    };

    return .{
        .summary = summary,
        .patch = patch,
        .tier = .slow_fallback,
    };
}

fn parseNumstatZ(raw: []const u8, summary: *DiffSummary) void {
    var i: usize = 0;
    while (i < raw.len) {
        const nul = std.mem.indexOfScalarPos(u8, raw, i, 0) orelse raw.len;
        const rec = raw[i..nul];
        if (rec.len == 0) break;

        const tab1 = std.mem.indexOfScalar(u8, rec, '\t') orelse break;
        const tab2 = std.mem.indexOfScalarPos(u8, rec, tab1 + 1, '\t') orelse break;

        const add_str = rec[0..tab1];
        const del_str = rec[tab1 + 1 .. tab2];
        const path_str = rec[tab2 + 1 ..];

        summary.files_changed += 1;
        if (!std.mem.eql(u8, add_str, "-")) {
            summary.additions += std.fmt.parseInt(u64, add_str, 10) catch 0;
        }
        if (!std.mem.eql(u8, del_str, "-")) {
            summary.deletions += std.fmt.parseInt(u64, del_str, 10) catch 0;
        }

        i = nul + 1;
        // Rename/copy records in `--numstat -z` have an empty path after tab2, followed by old\0new\0.
        if (path_str.len == 0) {
            const old_end = std.mem.indexOfScalarPos(u8, raw, i, 0) orelse raw.len;
            const new_start = @min(old_end + 1, raw.len);
            const new_end = std.mem.indexOfScalarPos(u8, raw, new_start, 0) orelse raw.len;
            i = @min(new_end + 1, raw.len);
        }
    }
}

fn parseHashObjectShas(allocator: std.mem.Allocator, stdout: []const u8, expected_count: usize) !?[][20]u8 {
    var out = try allocator.alloc([20]u8, expected_count);
    errdefer allocator.free(out);

    var idx: usize = 0;
    var it = std.mem.splitScalar(u8, stdout, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        if (idx >= expected_count) {
            allocator.free(out);
            return null;
        }
        const hex = runner.parseShaHex(line) orelse {
            allocator.free(out);
            return null;
        };
        _ = std.fmt.hexToBytes(&out[idx], &hex) catch {
            allocator.free(out);
            return null;
        };
        idx += 1;
    }
    if (idx != expected_count) {
        allocator.free(out);
        return null;
    }
    return out;
}

fn diffSnapshots(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    left_sha: [40]u8,
    right_sha: [40]u8,
    stat_only: bool,
    base_environ: ?*const std.process.Environ.Map,
) !DiffResult {
    if (std.mem.eql(u8, &left_sha, &right_sha)) {
        return .{ .summary = .{}, .patch = try allocator.dupe(u8, ""), .tier = .index_fast_clean };
    }

    if (stat_only) {
        var res = try runner.runBareGit(
            allocator,
            io,
            git_dir,
            &.{ "diff", "--no-color", "--no-ext-diff", "--stat", &left_sha, &right_sha },
            true,
            base_environ,
        );
        defer res.deinit(allocator);
        if (res.exit_code != 0) {
            return if (runner.isObjectPrunedStderr(res.stderr)) error.ObjectPruned else error.GitFailed;
        }
        var summary = parseDiffStatSummary(res.stdout) orelse blk: {
            var ns = try runner.runBareGit(
                allocator,
                io,
                git_dir,
                &.{ "diff", "--no-color", "--no-ext-diff", "--numstat", "-z", &left_sha, &right_sha },
                true,
                base_environ,
            );
            defer ns.deinit(allocator);
            if (ns.exit_code != 0) {
                return if (runner.isObjectPrunedStderr(ns.stderr)) error.ObjectPruned else error.GitFailed;
            }
            var s: DiffSummary = .{};
            parseNumstatZ(ns.stdout, &s);
            break :blk s;
        };
        summary.has_unmerged = false;
        return .{
            .summary = summary,
            .patch = try allocator.dupe(u8, res.stdout),
            .tier = .git_ls_fast,
        };
    }

    var num_res = try runner.runBareGit(
        allocator,
        io,
        git_dir,
        &.{ "diff", "--no-color", "--no-ext-diff", "--numstat", "-z", &left_sha, &right_sha },
        true,
        base_environ,
    );
    defer num_res.deinit(allocator);
    if (num_res.exit_code != 0) {
        return if (runner.isObjectPrunedStderr(num_res.stderr)) error.ObjectPruned else error.GitFailed;
    }

    var summary: DiffSummary = .{ .has_unmerged = false };
    parseNumstatZ(num_res.stdout, &summary);
    if (summary.files_changed == 0) {
        return .{ .summary = summary, .patch = try allocator.dupe(u8, ""), .tier = .git_ls_fast };
    }

    var p_res = try runner.runBareGit(
        allocator,
        io,
        git_dir,
        &.{ "diff", "--no-color", "--no-ext-diff", &left_sha, &right_sha },
        true,
        base_environ,
    );
    errdefer p_res.deinit(allocator);
    if (p_res.exit_code != 0) {
        return if (runner.isObjectPrunedStderr(p_res.stderr)) error.ObjectPruned else error.GitFailed;
    }
    allocator.free(p_res.stderr);
    return .{
        .summary = summary,
        .patch = p_res.stdout,
        .tier = .git_ls_fast,
    };
}

/// Four-quadrant zero-index-mutation diff (`snap..snap`, `snap..tree`, `tree..snap`, `tree..tree`).
/// Never mutates either endpoint's real `index_file`.
pub fn diffRange(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    left: DiffEndpoint,
    right: DiffEndpoint,
    stat_only: bool,
    base_environ: ?*const std.process.Environ.Map,
) !DiffResult {
    switch (left) {
        .snapshot => |left_sha| switch (right) {
            .snapshot => |right_sha| {
                return diffSnapshots(allocator, io, git_dir, left_sha, right_sha, stat_only, base_environ);
            },
            .tree => |right_tree| {
                const right_env: runner.GitEnv = .{
                    .git_dir = git_dir,
                    .work_tree = right_tree.work_tree,
                    .index_file = right_tree.index_file,
                    .base_environ = base_environ,
                    .ephemeral_excludes = right_tree.ephemeral_excludes,
                };
                return diffWorkspace(allocator, io, right_env, &left_sha, stat_only);
            },
        },
        .tree => |left_tree| {
            const left_env: runner.GitEnv = .{
                .git_dir = git_dir,
                .work_tree = left_tree.work_tree,
                .index_file = left_tree.index_file,
                .base_environ = base_environ,
                .ephemeral_excludes = left_tree.ephemeral_excludes,
            };
            const left_tree_sha = try currentWorkTreeSha(allocator, io, left_env);
            switch (right) {
                .snapshot => |right_sha| {
                    const right_tree_sha = try runner.resolveTreeSha(allocator, io, git_dir, right_sha, base_environ);
                    return diffSnapshots(allocator, io, git_dir, left_tree_sha, right_tree_sha, stat_only, base_environ);
                },
                .tree => |right_tree| {
                    const right_env: runner.GitEnv = .{
                        .git_dir = git_dir,
                        .work_tree = right_tree.work_tree,
                        .index_file = right_tree.index_file,
                        .base_environ = base_environ,
                        .ephemeral_excludes = right_tree.ephemeral_excludes,
                    };
                    const right_tree_sha = try currentWorkTreeSha(allocator, io, right_env);
                    return diffSnapshots(allocator, io, git_dir, left_tree_sha, right_tree_sha, stat_only, base_environ);
                },
            }
        },
    }
}

fn finalizeCheckpointCommit(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    node_id: []const u8,
    git_ref: []u8,
    target: CheckpointRefTarget,
    parent_sha: [40]u8,
    parent_tree_sha: [40]u8,
    tree_sha: [40]u8,
    known_files_changed: ?u64,
    tier: CheckpointTier,
    message: []const u8,
) !CheckpointResult {
    if (std.mem.eql(u8, &tree_sha, &parent_tree_sha)) {
        return .{
            .commit_sha = parent_sha,
            .tree_sha = tree_sha,
            .git_ref = git_ref,
            .unchanged = true,
            .files_changed = 0,
            .tier = tier,
        };
    }

    var dt_ctx: DiffTreeCtx = .{
        .allocator = allocator,
        .io = io,
        .git_dir = env.git_dir,
        .parent_sha = parent_sha,
        .tree_sha = tree_sha,
        .base_environ = env.base_environ,
    };
    var dt_thread: ?std.Thread = if (known_files_changed == null)
        std.Thread.spawn(.{}, diffTreeCountThread, .{&dt_ctx}) catch null
    else
        null;
    defer if (dt_thread) |t| t.join();

    const full_msg_owned: ?[]u8 = if (target.seq) |seq| blk: {
        const trailer_node = target.node_id orelse node_id;
        break :blk try refs.formatCommitWithTrailersEx(
            allocator,
            message,
            trailer_node,
            seq,
            .snap,
            target.origin_sha,
            target.born_dirty,
            .{
                .public_base_sha = target.public_base_sha,
                .host_dirty = target.host_dirty,
            },
        );
    } else null;
    defer if (full_msg_owned) |m| allocator.free(m);
    const commit_msg = full_msg_owned orelse message;

    const commit_sha: [40]u8 = blk: {
        var ct_res = try runner.runBareGit(
            allocator,
            io,
            env.git_dir,
            &.{ "commit-tree", &tree_sha, "-p", &parent_sha, "-m", commit_msg },
            false,
            env.base_environ,
        );
        defer ct_res.deinit(allocator);
        if (ct_res.exit_code != 0) {
            return if (runner.isObjectPrunedStderr(ct_res.stderr)) error.ObjectPruned else error.GitFailed;
        }
        break :blk runner.parseShaHex(ct_res.stdout) orelse return error.InvalidSha;
    };

    const files_changed: u64 = if (known_files_changed) |fc| fc else blk: {
        if (dt_thread) |t| {
            t.join();
            dt_thread = null;
        } else {
            diffTreeCountThread(&dt_ctx);
        }
        if (dt_ctx.err) |e| return e;
        break :blk dt_ctx.files_changed;
    };

    // Pin the previous divergent head BEFORE advancing `target.git_ref` so concurrent host
    // `git gc --prune=now` always sees the old head commit reachable from a ref.
    if (target.pin_ref) |pin_ref| {
        const pin_sha = target.pin_sha orelse return error.InvalidSha;
        runner.updateRefCas(allocator, io, env.git_dir, pin_ref, pin_sha, runner.zero_sha, env.base_environ) catch |err| switch (err) {
            error.CasMismatch => {
                // Idempotent retry if `pin_ref` already exists at `pin_sha`.
                var check = try runner.runBareGit(
                    allocator,
                    io,
                    env.git_dir,
                    &.{ "rev-parse", "--verify", "-q", pin_ref },
                    true,
                    env.base_environ,
                );
                defer check.deinit(allocator);
                if (check.exit_code != 0) return error.CasMismatch;
                const existing_sha = runner.parseShaHex(check.stdout) orelse return error.CasMismatch;
                if (!std.mem.eql(u8, &existing_sha, &pin_sha)) return error.CasMismatch;
            },
            error.ObjectPruned => return err,
            else => {
                if (target.out_ref_published) |p| p.* = true;
                return err;
            },
        };
        if (target.out_ref_published) |p| p.* = true;
    }

    runner.updateRefCas(allocator, io, env.git_dir, git_ref, commit_sha, target.expected_old_sha, env.base_environ) catch |err| switch (err) {
        error.CasMismatch, error.ObjectPruned => return err,
        else => {
            if (target.out_ref_published) |p| p.* = true;
            return err;
        },
    };
    if (target.out_ref_published) |p| p.* = true;

    return .{
        .commit_sha = commit_sha,
        .tree_sha = tree_sha,
        .git_ref = git_ref,
        .unchanged = false,
        .files_changed = files_changed,
        .tier = tier,
    };
}

/// Captures a workspace checkpoint commit and creates hidden ref `refs/metafs/nodes/<node_id>/ckpt-<seq>`.
/// Idempotent when `tree_sha == tree(parent_commit_sha)` (returns `unchanged = true`, no new commit/ref).
pub fn createCheckpoint(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    node_id: []const u8,
    seq: u64,
    parent_commit_sha: []const u8,
    message: []const u8,
) !CheckpointResult {
    try runner.validateNodeId(node_id);
    const git_ref = try runner.formatHiddenCheckpointRef(allocator, node_id, seq);
    defer allocator.free(git_ref);
    return createCheckpointAtRef(allocator, io, env, node_id, .{
        .git_ref = git_ref,
        .expected_old_sha = runner.zero_sha,
        .seq = seq,
        .node_id = node_id,
    }, parent_commit_sha, message);
}

/// Captures a workspace checkpoint commit using all Tier 0/1/2/3 fast paths and atomically
/// publishes it to `target.git_ref` (creating `target.pin_ref` first if divergent).
/// On `error.ObjectPruned` (concurrent host `git gc --prune=now` deleting unreferenced loose
/// objects mid-attempt), retries against a fresh temp index seeded from `parent_sha`.
pub fn createCheckpointAtRef(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    node_id: []const u8,
    target: CheckpointRefTarget,
    parent_commit_sha: []const u8,
    message: []const u8,
) !CheckpointResult {
    try runner.validateNodeId(node_id);
    try runner.validateRefArg(target.git_ref);
    if (target.pin_ref) |pin_ref| {
        try runner.validateRefArg(pin_ref);
        if (target.pin_sha == null) return error.InvalidSha;
    }
    const parent_sha = runner.parseShaHex(parent_commit_sha) orelse return error.InvalidSha;

    return createCheckpointAtRefOnce(allocator, io, env, node_id, target, parent_sha, message) catch |err| switch (err) {
        error.ObjectPruned => return retryCheckpointAfterObjectPruned(allocator, io, env, node_id, target, parent_sha, message, false),
        else => return err,
    };
}

const gc_retry_delays_ms: []const u64 = &.{ 30, 60, 90, 120, 150, 180, 210, 240 };

fn retryCheckpointAfterObjectPruned(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    node_id: []const u8,
    target: CheckpointRefTarget,
    parent_sha: [40]u8,
    message: []const u8,
    skip_initial_delay: bool,
) !CheckpointResult {
    const Dir = Io.Dir;
    var attempt: usize = 0;
    while (attempt < gc_retry_delays_ms.len) : (attempt += 1) {
        if (!(attempt == 0 and skip_initial_delay)) {
            io.sleep(Io.Duration.fromMilliseconds(@intCast(gc_retry_delays_ms[attempt])), .awake) catch {};
        }

        const now_ns = Io.Clock.real.now(io).toNanoseconds();
        var rnd: [4]u8 = undefined;
        io.random(&rnd);
        const rnd_hex = std.fmt.bytesToHex(rnd, .lower);
        const tmp_idx = try std.fmt.allocPrint(allocator, "{s}.gcr.{x}.{d}.{s}", .{
            env.index_file,
            @as(u128, @bitCast(@as(i128, now_ns))),
            attempt,
            &rnd_hex,
        });
        defer allocator.free(tmp_idx);
        var renamed = false;
        defer if (!renamed) {
            Dir.cwd().deleteFile(io, tmp_idx) catch {};
        };

        var tmp_env = env;
        tmp_env.index_file = tmp_idx;

        // Rebuild index from the ref-reachable `parent_sha` so pruned blobs/trees are re-hashed from disk.
        {
            var rt_res = try runner.runExtGit(allocator, io, tmp_env, &.{ "read-tree", &parent_sha }, false);
            defer rt_res.deinit(allocator);
            if (rt_res.exit_code != 0) {
                if (runner.isObjectPrunedStderr(rt_res.stderr)) continue;
                return error.GitFailed;
            }
        }

        const git_ref_dup = try allocator.dupe(u8, target.git_ref);
        var res = createCheckpointSlowWithRef(allocator, io, tmp_env, node_id, git_ref_dup, target, parent_sha, message) catch |err| {
            allocator.free(git_ref_dup);
            switch (err) {
                error.ObjectPruned => continue,
                else => return err,
            }
        };
        errdefer res.deinit(allocator);
        try Dir.rename(Dir.cwd(), tmp_idx, Dir.cwd(), env.index_file, io);
        renamed = true;
        return res;
    }
    return error.ObjectPruned;
}

fn createCheckpointAtRefOnce(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    node_id: []const u8,
    target: CheckpointRefTarget,
    parent_sha: [40]u8,
    message: []const u8,
) !CheckpointResult {
    const git_ref = try allocator.dupe(u8, target.git_ref);
    errdefer allocator.free(git_ref);

    if (index_fast.parseIndexUnverified(allocator, io, env)) |parsed_val| {
        var parsed = parsed_val;
        defer parsed.deinit(allocator);

        var trailer_ctx: VerifyTrailerCtx = .{ .parsed = &parsed };
        var trailer_thread: ?std.Thread = if (parsed.bytes.len >= 256 * 1024)
            std.Thread.spawn(.{}, verifyTrailerThread, .{&trailer_ctx}) catch null
        else
            null;
        if (trailer_thread == null) trailer_ctx.ok = index_fast.verifyTrailer(&parsed);
        defer if (trailer_thread) |t| t.join();

        var parent_tree_ctx: ResolveTreeCtx = .{
            .allocator = allocator,
            .io = io,
            .git_dir = env.git_dir,
            .commit_sha = parent_sha,
            .base_environ = env.base_environ,
        };
        const loose_parent_tree = index_fast.resolveCommitTreeShaFast(allocator, io, env.git_dir, parent_sha);
        var tree_thread: ?std.Thread = if (loose_parent_tree == null)
            std.Thread.spawn(.{}, resolveTreeThread, .{&parent_tree_ctx}) catch null
        else
            null;
        if (loose_parent_tree == null and tree_thread == null) {
            resolveTreeThread(&parent_tree_ctx);
        }
        defer if (tree_thread) |t| t.join();

        var scan = try index_fast.scanWorkTree(allocator, io, env, &parsed);
        defer scan.deinit(allocator);

        if (trailer_thread) |t| {
            t.join();
            trailer_thread = null;
        }

        if (tree_thread) |t| {
            t.join();
            tree_thread = null;
        }
        const parent_tree_sha: [40]u8 = if (loose_parent_tree) |lt|
            lt
        else if (parent_tree_ctx.err) |e|
            return e
        else
            parent_tree_ctx.tree_sha.?;

        if (trailer_ctx.ok and !scan.needs_fallback) {
            const pre_root_matches_parent = if (parsed.root_tree_sha) |rts| blk: {
                const root_hex = std.fmt.bytesToHex(rts, .lower);
                break :blk std.mem.eql(u8, &root_hex, &parent_tree_sha);
            } else false;

            // If index root tree is missing or diverges from the ref-protected parent tree,
            // rebuild cleanly from `parent_sha` via `read-tree` instead of trusting possibly
            // pruned cache-tree / staged blob SHAs in Tier 1/2/3.
            if (!pre_root_matches_parent) {
                allocator.free(git_ref);
                return retryCheckpointAfterObjectPruned(allocator, io, env, node_id, target, parent_sha, message, true);
            }

            const cands = try buildIgnoreCandidates(allocator, scan.untracked);
            defer if (cands.len > 0) allocator.free(cands);

            // Tier 0: clean tree with root_tree == parent_tree and all untracked ignored (0..1 spawn).
            if (scan.dirty.len == 0) {
                var all_ignored = true;
                var ci_ok = true;
                if (cands.len > 0) {
                    if (runner.checkIgnoreBatch(allocator, io, env, cands)) |ci_val| {
                        var ci = ci_val;
                        defer ci.deinit(allocator);
                        all_ignored = allNonIgnoredAreEmptyDirs(io, env.work_tree, scan.untracked, &ci);
                    } else |_| {
                        ci_ok = false;
                    }
                }
                if (ci_ok and all_ignored) {
                    return .{
                        .commit_sha = parent_sha,
                        .tree_sha = parent_tree_sha,
                        .git_ref = git_ref,
                        .unchanged = true,
                        .files_changed = 0,
                        .tier = .tier0_clean,
                    };
                }
            }

            // Build `check-ignore` once if we enter Tier 1 or Tier 2.
            var ci_result: ?runner.CheckIgnoreBatchResult = null;
            var ci_failed = false;
            defer if (ci_result) |*r| r.deinit(allocator);

            // Tier 1: in-place DIRC v2 + TREE patch for modified regular / mode-only files.
            if (index_fast.isTier1Eligible(env, &parsed, scan.dirty)) {
                if (index_fast.capturePreHashStats(allocator, io, env, &parsed, scan.dirty)) |pre_stats| {
                    defer allocator.free(pre_stats);

                    var ho_stdin: std.ArrayList(u8) = .empty;
                    defer ho_stdin.deinit(allocator);
                    for (scan.dirty) |d| {
                        try ho_stdin.appendSlice(allocator, parsed.entries[d.entry_idx].path);
                        try ho_stdin.append(allocator, '\n');
                    }

                    var ho_ctx: GitStdinCtx = .{
                        .allocator = allocator,
                        .io = io,
                        .env = env,
                        .args = &.{ "hash-object", "-w", "--stdin-paths" },
                        .stdin_data = ho_stdin.items,
                        .optional_locks_zero = false,
                    };
                    var ci_ctx: CheckIgnoreCtx = .{
                        .allocator = allocator,
                        .io = io,
                        .env = env,
                        .candidates = cands,
                    };

                    const ci_thread: ?std.Thread = if (cands.len > 0)
                        std.Thread.spawn(.{}, checkIgnoreThread, .{&ci_ctx}) catch null
                    else
                        null;
                    const ho_thread: ?std.Thread = std.Thread.spawn(.{}, runExtGitStdinThread, .{&ho_ctx}) catch null;

                    if (cands.len > 0 and ci_thread == null) checkIgnoreThread(&ci_ctx);
                    if (ho_thread == null) runExtGitStdinThread(&ho_ctx);
                    if (ci_thread) |t| t.join();
                    if (ho_thread) |t| t.join();

                    defer if (ho_ctx.result) |*r| r.deinit(allocator);
                    if (cands.len > 0) {
                        if (ci_ctx.err != null) {
                            ci_failed = true;
                        } else {
                            ci_result = ci_ctx.result;
                            ci_ctx.result = null;
                        }
                    }

                    const all_untracked_ignored = (cands.len == 0) or
                        (!ci_failed and ci_result != null and allNonIgnoredAreEmptyDirs(io, env.work_tree, scan.untracked, &ci_result.?));

                    if (all_untracked_ignored and ho_ctx.err == null) {
                        if (ho_ctx.result) |ho_res| {
                            if (ho_res.exit_code == 0) {
                                if (try parseHashObjectShas(allocator, ho_res.stdout, scan.dirty.len)) |blob_shas| {
                                    defer allocator.free(blob_shas);
                                    if (index_fast.applyInPlaceRegularPatch(allocator, io, env, &parsed, scan.dirty, pre_stats, blob_shas)) |patch_val| {
                                        var patch = patch_val;
                                        defer patch.discard(allocator, io);
                                        const res = try finalizeCheckpointCommit(
                                            allocator,
                                            io,
                                            env,
                                            node_id,
                                            git_ref,
                                            target,
                                            parent_sha,
                                            parent_tree_sha,
                                            patch.tree_sha,
                                            patch.actual_changed,
                                            .tier1_inplace,
                                            message,
                                        );
                                        patch.commit(allocator, io, env.index_file) catch {};
                                        return res;
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Tier 2: incremental `git update-index --add --remove -z --stdin` + `write-tree`.
            if (cands.len > 0 and ci_result == null and !ci_failed) {
                if (runner.checkIgnoreBatch(allocator, io, env, cands)) |ci_val| {
                    ci_result = ci_val;
                } else |_| {
                    ci_failed = true;
                }
            }

            if (!ci_failed) {
                var tier2_ok = true;
                var non_ignored_files: std.ArrayList([]const u8) = .empty;
                defer non_ignored_files.deinit(allocator);

                if (ci_result) |ci_res| {
                    if (!ci_res.all_ignored) {
                        tier2_ok = try collectNonIgnoredUntrackedFiles(allocator, io, env.work_tree, scan.untracked, &ci_res, &non_ignored_files);
                    }
                }

                const total_updates = scan.dirty.len + non_ignored_files.items.len;
                if (tier2_ok and total_updates <= index_fast.max_fast_dirty) {
                    var ui_ok = true;
                    if (total_updates > 0) {
                        var ui_stdin: std.ArrayList(u8) = .empty;
                        defer ui_stdin.deinit(allocator);
                        for (scan.dirty) |d| {
                            try ui_stdin.appendSlice(allocator, parsed.entries[d.entry_idx].path);
                            try ui_stdin.append(allocator, 0);
                        }
                        for (non_ignored_files.items) |p| {
                            try ui_stdin.appendSlice(allocator, p);
                            try ui_stdin.append(allocator, 0);
                        }
                        var ui_res = runner.runExtGitWithStdin(
                            allocator,
                            io,
                            env,
                            &.{ "update-index", "--add", "--remove", "-z", "--stdin" },
                            ui_stdin.items,
                            false,
                        ) catch null;
                        if (ui_res) |*r| {
                            ui_ok = r.exit_code == 0;
                            r.deinit(allocator);
                        } else {
                            ui_ok = false;
                        }
                    }

                    if (ui_ok) {
                        const tree_sha: [40]u8 = blk: {
                            var wt_res = try runner.runExtGit(allocator, io, env, &.{"write-tree"}, false);
                            defer wt_res.deinit(allocator);
                            if (wt_res.exit_code != 0) {
                                return if (runner.isObjectPrunedStderr(wt_res.stderr)) error.ObjectPruned else error.GitFailed;
                            }
                            break :blk runner.parseShaHex(wt_res.stdout) orelse return error.InvalidSha;
                        };
                        return finalizeCheckpointCommit(
                            allocator,
                            io,
                            env,
                            node_id,
                            git_ref,
                            target,
                            parent_sha,
                            parent_tree_sha,
                            tree_sha,
                            null,
                            .tier2_incremental,
                            message,
                        );
                    }
                }
            }
        }
    }

    // Tier 3: full `git add -A` + `write-tree`.
    return createCheckpointSlowWithRef(allocator, io, env, node_id, git_ref, target, parent_sha, message);
}

/// Slow reference implementation (`git add -A` + `write-tree`), exposed for equivalence tests.
pub fn createCheckpointSlow(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    node_id: []const u8,
    seq: u64,
    parent_commit_sha: []const u8,
    message: []const u8,
) !CheckpointResult {
    try runner.validateNodeId(node_id);
    const parent_sha = runner.parseShaHex(parent_commit_sha) orelse return error.InvalidSha;
    const git_ref = try runner.formatHiddenCheckpointRef(allocator, node_id, seq);
    errdefer allocator.free(git_ref);
    const target: CheckpointRefTarget = .{
        .git_ref = git_ref,
        .expected_old_sha = runner.zero_sha,
        .seq = seq,
        .node_id = node_id,
    };
    return createCheckpointSlowWithRef(allocator, io, env, node_id, git_ref, target, parent_sha, message);
}

fn createCheckpointSlowWithRef(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    node_id: []const u8,
    git_ref: []u8,
    target: CheckpointRefTarget,
    parent_sha: [40]u8,
    message: []const u8,
) !CheckpointResult {
    var parent_tree_ctx: ResolveTreeCtx = .{
        .allocator = allocator,
        .io = io,
        .git_dir = env.git_dir,
        .commit_sha = parent_sha,
        .base_environ = env.base_environ,
    };
    var tree_thread: ?std.Thread = std.Thread.spawn(.{}, resolveTreeThread, .{&parent_tree_ctx}) catch null;
    if (tree_thread == null) {
        resolveTreeThread(&parent_tree_ctx);
    }
    defer if (tree_thread) |t| t.join();

    {
        var add_res = try runner.runGitAddAll(allocator, io, env);
        defer add_res.deinit(allocator);
        if (add_res.exit_code != 0) return error.GitFailed;
    }

    const tree_sha: [40]u8 = blk: {
        var wt_res = try runner.runExtGit(allocator, io, env, &.{"write-tree"}, false);
        defer wt_res.deinit(allocator);
        if (wt_res.exit_code != 0) {
            return if (runner.isObjectPrunedStderr(wt_res.stderr)) error.ObjectPruned else error.GitFailed;
        }
        break :blk runner.parseShaHex(wt_res.stdout) orelse return error.InvalidSha;
    };

    if (tree_thread) |t| {
        t.join();
        tree_thread = null;
    }
    const parent_tree_sha = if (parent_tree_ctx.err) |e| return e else parent_tree_ctx.tree_sha.?;

    return finalizeCheckpointCommit(
        allocator,
        io,
        env,
        node_id,
        git_ref,
        target,
        parent_sha,
        parent_tree_sha,
        tree_sha,
        null,
        .tier3_slow_fallback,
        message,
    );
}
