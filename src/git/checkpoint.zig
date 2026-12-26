//! Read-only tree SHA / diff inspection and mutating checkpoint creation (DESIGN.md §5.4).

const std = @import("std");
const base = @import("base.zig");
const runner = @import("runner.zig");
const Io = std.Io;

/// Pure Git diff output (no store/lifecycle `NodeState` leak per Gate 0 F5).
pub const DiffSummary = struct {
    files_changed: u64 = 0,
    additions: u64 = 0,
    deletions: u64 = 0,
    has_unmerged: bool = false,
};

pub const DiffResult = struct {
    summary: DiffSummary,
    patch: []u8,

    pub fn deinit(self: *DiffResult, allocator: std.mem.Allocator) void {
        allocator.free(self.patch);
        self.* = undefined;
    }
};

pub const CheckpointResult = struct {
    commit_sha: [40]u8,
    tree_sha: [40]u8,
    git_ref: []u8,
    unchanged: bool,
    files_changed: u64,

    pub fn deinit(self: *CheckpointResult, allocator: std.mem.Allocator) void {
        allocator.free(self.git_ref);
        self.* = undefined;
    }
};

/// Computes the current workspace tree SHA using a temporary copy of `env.index_file`
/// so the real external index is never mutated.
pub fn currentWorkTreeSha(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
) ![40]u8 {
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

const LsOthersCtx = struct {
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    result: ?runner.RunResult = null,
    err: ?anyerror = null,
};

fn runLsOthersThread(ctx: *LsOthersCtx) void {
    const res = runner.runExtGit(
        ctx.allocator,
        ctx.io,
        ctx.env,
        &.{ "ls-files", "--others", "--exclude-standard", "--directory", "--no-empty-directory", "-z" },
        true,
    ) catch |err| {
        ctx.err = err;
        return;
    };
    ctx.result = res;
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

fn hasNonEphemeralUntracked(raw: []const u8, ephemeral_excludes: []const []const u8) bool {
    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        if (!runner.matchesAnyExcludePattern(rec, ephemeral_excludes)) return true;
    }
    return false;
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
/// Fast path avoids temp index copy and staging when `env.index_file` is valid/unmerged-free and
/// there are zero non-ephemeral untracked entries.
pub fn diffWorkspace(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    against_sha: []const u8,
    stat_only: bool,
) !DiffResult {
    const sha = runner.parseShaHex(against_sha) orelse return error.InvalidSha;

    const idx_scan = base.inspectIndexFile(allocator, io, env.index_file);
    if (idx_scan.exists and idx_scan.parsed_ok and !idx_scan.has_unmerged) {
        var ls_ctx: LsOthersCtx = .{
            .allocator = allocator,
            .io = io,
            .env = env,
        };
        var ls_thread: ?std.Thread = std.Thread.spawn(.{}, runLsOthersThread, .{&ls_ctx}) catch null;
        if (ls_thread == null) {
            runLsOthersThread(&ls_ctx);
        }

        const fast_diff_args: []const []const u8 = if (stat_only)
            &.{ "diff", "--stat", &sha, "--" }
        else
            &.{ "diff", "--numstat", "-z", &sha, "--" };

        var diff_res = runner.runExtGit(allocator, io, env, fast_diff_args, true) catch |err| {
            if (ls_thread) |t| t.join();
            if (ls_ctx.result) |*r| r.deinit(allocator);
            return err;
        };
        defer diff_res.deinit(allocator);

        if (ls_thread) |t| t.join();
        ls_thread = null;
        defer if (ls_ctx.result) |*r| r.deinit(allocator);

        if (ls_ctx.err == null and diff_res.exit_code == 0) {
            if (ls_ctx.result) |ls_res| {
                if (ls_res.exit_code == 0 and !hasNonEphemeralUntracked(ls_res.stdout, env.ephemeral_excludes)) {
                    if (stat_only) {
                        if (parseDiffStatSummary(diff_res.stdout)) |summary| {
                            const patch = try allocator.dupe(u8, diff_res.stdout);
                            return .{ .summary = summary, .patch = patch };
                        }
                    } else {
                        var summary: DiffSummary = .{ .has_unmerged = false };
                        parseNumstatZ(diff_res.stdout, &summary);
                        const patch: []u8 = if (summary.files_changed == 0)
                            try allocator.dupe(u8, "")
                        else blk: {
                            var p_res = try runner.runExtGit(allocator, io, env, &.{ "diff", &sha, "--" }, true);
                            errdefer p_res.deinit(allocator);
                            if (p_res.exit_code != 0) return error.GitFailed;
                            allocator.free(p_res.stderr);
                            break :blk p_res.stdout;
                        };
                        return .{ .summary = summary, .patch = patch };
                    }
                }
            }
        }
    }

    return diffWorkspaceSlow(allocator, io, env, sha, stat_only);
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
            &.{ "diff", "--cached", "--numstat", "-z", &sha, "--" },
            true,
        );
        defer num_res.deinit(allocator);
        if (num_res.exit_code != 0) return error.GitFailed;
        parseNumstatZ(num_res.stdout, &summary);
    }

    const patch: []u8 = blk: {
        const diff_args: []const []const u8 = if (stat_only)
            &.{ "diff", "--cached", "--stat", &sha, "--" }
        else
            &.{ "diff", "--cached", &sha, "--" };
        var p_res = try runner.runExtGit(allocator, io, tmp.env, diff_args, true);
        errdefer p_res.deinit(allocator);
        if (p_res.exit_code != 0) return error.GitFailed;
        allocator.free(p_res.stderr);
        break :blk p_res.stdout;
    };

    return .{
        .summary = summary,
        .patch = patch,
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
    const parent_sha = runner.parseShaHex(parent_commit_sha) orelse return error.InvalidSha;

    const git_ref = try runner.formatHiddenCheckpointRef(allocator, node_id, seq);
    errdefer allocator.free(git_ref);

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
        if (wt_res.exit_code != 0) return error.GitFailed;
        break :blk runner.parseShaHex(wt_res.stdout) orelse return error.InvalidSha;
    };

    if (tree_thread) |t| {
        t.join();
        tree_thread = null;
    }
    const parent_tree_sha = if (parent_tree_ctx.err) |e| return e else parent_tree_ctx.tree_sha.?;
    if (std.mem.eql(u8, &tree_sha, &parent_tree_sha)) {
        return .{
            .commit_sha = parent_sha,
            .tree_sha = tree_sha,
            .git_ref = git_ref,
            .unchanged = true,
            .files_changed = 0,
        };
    }

    var files_changed: u64 = 0;
    {
        var dt_res = try runner.runBareGit(
            allocator,
            io,
            env.git_dir,
            &.{ "diff-tree", "-r", "--name-only", "-z", &parent_sha, &tree_sha },
            true,
            env.base_environ,
        );
        defer dt_res.deinit(allocator);
        if (dt_res.exit_code != 0) return error.GitFailed;
        var it = std.mem.splitScalar(u8, dt_res.stdout, 0);
        while (it.next()) |rec| {
            if (rec.len > 0) files_changed += 1;
        }
    }

    const commit_sha: [40]u8 = blk: {
        var ct_res = try runner.runBareGit(
            allocator,
            io,
            env.git_dir,
            &.{ "commit-tree", &tree_sha, "-p", &parent_sha, "-m", message },
            false,
            env.base_environ,
        );
        defer ct_res.deinit(allocator);
        if (ct_res.exit_code != 0) return error.GitFailed;
        break :blk runner.parseShaHex(ct_res.stdout) orelse return error.InvalidSha;
    };

    // CAS with zero old SHA enforces monotonic, non-overwriting checkpoint refs.
    {
        var ur_res = try runner.runBareGit(
            allocator,
            io,
            env.git_dir,
            &.{ "update-ref", "--no-deref", git_ref, &commit_sha, &runner.zero_sha },
            false,
            env.base_environ,
        );
        defer ur_res.deinit(allocator);
        if (ur_res.exit_code != 0) return error.CasMismatch;
    }

    return .{
        .commit_sha = commit_sha,
        .tree_sha = tree_sha,
        .git_ref = git_ref,
        .unchanged = false,
        .files_changed = files_changed,
    };
}
