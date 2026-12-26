//! Lightweight atomic branch export without mutating host HEAD/index/worktree (DESIGN.md §5.5).
//! Enforces Decision 1: forked workspaces (`depth >= 2`) always flatten onto `public_base_sha`.

const std = @import("std");
const core = @import("core");
const runner = @import("runner.zig");
const checkpoint = @import("checkpoint.zig");
const Io = std.Io;

pub const ExportOptions = struct {
    onto: core.ExportOnto,
    branch: []const u8,
    message: []const u8,
    force: bool = false,
};

pub const ExportResult = struct {
    branch_ref: []u8,
    commit_sha: [40]u8,
    tree_sha: [40]u8,
    parent_sha: [40]u8,
    previous_sha: ?[40]u8,
    flattened_fork: bool,

    pub fn deinit(self: *ExportResult, allocator: std.mem.Allocator) void {
        allocator.free(self.branch_ref);
        self.* = undefined;
    }
};

fn normalizeBranchRef(allocator: std.mem.Allocator, raw_branch: []const u8) ![]u8 {
    if (raw_branch.len == 0) return error.InvalidRef;
    const full_ref = if (std.mem.startsWith(u8, raw_branch, "refs/heads/"))
        try allocator.dupe(u8, raw_branch)
    else if (std.mem.startsWith(u8, raw_branch, "refs/"))
        return error.InvalidRef
    else
        try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{raw_branch});
    errdefer allocator.free(full_ref);

    try runner.validateRefArg(full_ref);
    return full_ref;
}

/// Exports the workspace snapshot as a single commit onto `opts.branch` using atomic CAS `update-ref`.
/// Never touches host `.git/index`, host `HEAD`, or host working tree.
pub fn exportBranch(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    opts: ExportOptions,
    node_depth: u32,
    public_base_sha: [40]u8,
    base_commit_sha: [40]u8,
) !ExportResult {
    const branch_ref = try normalizeBranchRef(allocator, opts.branch);
    errdefer allocator.free(branch_ref);

    // Validate full ref format using git itself.
    {
        var chk_res = try runner.runBareGit(
            allocator,
            io,
            env.git_dir,
            &.{ "check-ref-format", branch_ref },
            true,
            env.base_environ,
        );
        defer chk_res.deinit(allocator);
        if (chk_res.exit_code != 0) return error.InvalidRef;
    }

    // Refuse overwriting the host repository's currently checked-out branch.
    {
        var sym_res = try runner.runBareGit(
            allocator,
            io,
            env.git_dir,
            &.{ "symbolic-ref", "-q", "HEAD" },
            true,
            env.base_environ,
        );
        defer sym_res.deinit(allocator);
        if (sym_res.exit_code == 0) {
            const head_ref = runner.trimAsciiRight(sym_res.stdout);
            if (std.mem.eql(u8, head_ref, branch_ref)) {
                return error.CannotOverwriteHostHead;
            }
        } else if (sym_res.exit_code != 1) {
            return error.GitFailed;
        }
    }

    // Compute workspace tree via a temp index so failed exports leave `env.index_file` intact.
    const tree_sha = try checkpoint.currentWorkTreeSha(allocator, io, env);

    // Parent selection (locked Decision 1):
    // - depth >= 2 (forked child): ALWAYS flatten onto `public_base_sha`.
    // - depth < 2 and onto == .head: `public_base_sha`.
    // - depth < 2 and onto == .base: `base_commit_sha`.
    const flattened_fork = node_depth >= 2;
    const parent_sha: [40]u8 = if (flattened_fork or opts.onto == .head)
        public_base_sha
    else
        base_commit_sha;

    // Check existing target ref for fast-forward safety & CAS expected SHA.
    var previous_sha: ?[40]u8 = null;
    {
        var rev_res = try runner.runBareGit(
            allocator,
            io,
            env.git_dir,
            &.{ "rev-parse", "--verify", "-q", branch_ref },
            true,
            env.base_environ,
        );
        defer rev_res.deinit(allocator);
        if (rev_res.exit_code == 0) {
            const old_sha = runner.parseShaHex(rev_res.stdout) orelse return error.InvalidSha;
            previous_sha = old_sha;

            const is_ff: bool = if (runner.isZeroSha(parent_sha))
                false
            else ff_blk: {
                var mb_res = try runner.runBareGit(
                    allocator,
                    io,
                    env.git_dir,
                    &.{ "merge-base", "--is-ancestor", &old_sha, &parent_sha },
                    true,
                    env.base_environ,
                );
                defer mb_res.deinit(allocator);
                break :ff_blk mb_res.exit_code == 0;
            };

            if (!is_ff and !opts.force) {
                return error.RefNotFastForward;
            }
        } else if (rev_res.exit_code != 1) {
            return error.GitFailed;
        }
    }

    const expected_old: [40]u8 = previous_sha orelse runner.zero_sha;

    // Build single exported commit.
    const commit_sha: [40]u8 = blk: {
        const ct_args: []const []const u8 = if (runner.isZeroSha(parent_sha))
            &.{ "commit-tree", &tree_sha, "-m", opts.message }
        else
            &.{ "commit-tree", &tree_sha, "-p", &parent_sha, "-m", opts.message };

        var ct_res = try runner.runBareGit(
            allocator,
            io,
            env.git_dir,
            ct_args,
            false,
            env.base_environ,
        );
        defer ct_res.deinit(allocator);
        if (ct_res.exit_code != 0) return error.GitFailed;
        break :blk runner.parseShaHex(ct_res.stdout) orelse return error.InvalidSha;
    };

    // Atomic CAS update-ref.
    {
        var ur_res = try runner.runBareGit(
            allocator,
            io,
            env.git_dir,
            &.{ "update-ref", branch_ref, &commit_sha, &expected_old },
            false,
            env.base_environ,
        );
        defer ur_res.deinit(allocator);
        if (ur_res.exit_code != 0) return error.CasMismatch;
    }

    return .{
        .branch_ref = branch_ref,
        .commit_sha = commit_sha,
        .tree_sha = tree_sha,
        .parent_sha = parent_sha,
        .previous_sha = previous_sha,
        .flattened_fork = flattened_fork,
    };
}
