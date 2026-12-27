//! Lightweight atomic branch export without mutating host HEAD/index/worktree (DESIGN.md §5.5).
//! Enforces fork export semantics: forked workspaces (`depth >= 2`) always flatten onto `public_base_sha`.

const std = @import("std");
const core = @import("core");
const runner = @import("runner.zig");
const checkpoint = @import("checkpoint.zig");
const Io = std.Io;
const Dir = Io.Dir;

pub const ExportOptions = struct {
    onto: core.ExportOnto,
    branch: []const u8,
    message: []const u8,
    overwrite_ref: bool = false,
    allow_branch_namespace: bool = false,
    expected_last_export_sha: ?[]const u8 = null,
    /// When set, exports this immutable tree SHA directly without touching any workspace index.
    source_tree_sha: ?[40]u8 = null,
    /// When set (and `source_tree_sha` is null), resolves `<commit>^{tree}` via `resolveTreeSha`
    /// without touching any workspace index.
    source_commit_sha: ?[40]u8 = null,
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

fn readTrimmedRefFile(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    rel_path: []const u8,
) !?[]u8 {
    const full = try Dir.path.join(allocator, &.{ git_dir, rel_path });
    defer allocator.free(full);
    const bytes = Dir.cwd().readFileAlloc(io, full, allocator, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    errdefer allocator.free(bytes);
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) {
        allocator.free(bytes);
        return null;
    }
    if (trimmed.ptr == bytes.ptr and trimmed.len == bytes.len) return bytes;
    const dup = try allocator.dupe(u8, trimmed);
    allocator.free(bytes);
    return dup;
}

/// Detects branches actively being rebased or bisected while HEAD is detached.
fn isBranchActiveInGitDir(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    branch_ref: []const u8,
) !bool {
    const rebase_files = [_][]const u8{
        "rebase-merge/head-name",
        "rebase-apply/head-name",
    };
    for (rebase_files) |rel| {
        if (try readTrimmedRefFile(allocator, io, git_dir, rel)) |head_name| {
            defer allocator.free(head_name);
            if (std.mem.eql(u8, head_name, branch_ref)) return true;
        }
    }

    if (try readTrimmedRefFile(allocator, io, git_dir, "BISECT_START")) |bisect_start| {
        defer allocator.free(bisect_start);
        if (std.mem.startsWith(u8, branch_ref, "refs/heads/") and
            std.mem.eql(u8, branch_ref["refs/heads/".len..], bisect_start))
        {
            return true;
        }
    }
    return false;
}

fn resolveWorktreeGitDir(
    allocator: std.mem.Allocator,
    io: Io,
    wt_path: []const u8,
) !?[]u8 {
    const dot_git = try Dir.path.join(allocator, &.{ wt_path, ".git" });
    defer allocator.free(dot_git);

    const st = Dir.cwd().statFile(io, dot_git, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    switch (st.kind) {
        .directory => return try allocator.dupe(u8, dot_git),
        .file => {
            const bytes = Dir.cwd().readFileAlloc(io, dot_git, allocator, .limited(4096)) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return null,
                else => return err,
            };
            defer allocator.free(bytes);
            const first_nl = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
            const first_line = std.mem.trim(u8, bytes[0..first_nl], " \t\r");
            if (!std.mem.startsWith(u8, first_line, "gitdir:")) return null;
            const raw_dir = std.mem.trim(u8, first_line["gitdir:".len..], " \t\r");
            if (raw_dir.len == 0) return null;
            if (raw_dir[0] == '/') return try allocator.dupe(u8, raw_dir);
            return try Dir.path.join(allocator, &.{ wt_path, raw_dir });
        },
        else => return null,
    }
}

fn checkHostHeadNotTarget(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    branch_ref: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) !void {
    var sym_res = try runner.runBareGit(
        allocator,
        io,
        git_dir,
        &.{ "symbolic-ref", "-q", "HEAD" },
        true,
        base_environ,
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

    if (try isBranchActiveInGitDir(allocator, io, git_dir, branch_ref)) {
        return error.CannotOverwriteHostHead;
    }
}

fn isBranchCheckedOutInAnyWorktree(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    branch_ref: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) !bool {
    var wt_res = try runner.runBareGit(
        allocator,
        io,
        git_dir,
        &.{ "worktree", "list", "--porcelain" },
        true,
        base_environ,
    );
    defer wt_res.deinit(allocator);
    if (wt_res.exit_code != 0) return error.GitFailed;

    var cur_wt_path: ?[]const u8 = null;
    var cur_wt_is_bare = false;
    var lines = std.mem.splitScalar(u8, wt_res.stdout, '\n');
    while (true) {
        const raw_line_opt = lines.next();
        const at_eof = raw_line_opt == null;
        const line = if (raw_line_opt) |raw_line| std.mem.trimEnd(u8, raw_line, "\r") else "";

        if (at_eof or line.len == 0) {
            if (!cur_wt_is_bare) {
                if (cur_wt_path) |wt_path| {
                    if (try resolveWorktreeGitDir(allocator, io, wt_path)) |wt_git_dir| {
                        defer allocator.free(wt_git_dir);
                        if (try isBranchActiveInGitDir(allocator, io, wt_git_dir, branch_ref)) {
                            return true;
                        }
                    }
                }
            }
            cur_wt_path = null;
            cur_wt_is_bare = false;
            if (at_eof) break;
            continue;
        }

        if (std.mem.startsWith(u8, line, "worktree ")) {
            cur_wt_path = line["worktree ".len..];
        } else if (std.mem.eql(u8, line, "bare")) {
            cur_wt_is_bare = true;
        } else if (std.mem.startsWith(u8, line, "branch ")) {
            const checked_ref = line["branch ".len..];
            if (std.mem.eql(u8, checked_ref, branch_ref)) return true;
        }
    }
    return false;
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
    if (node_depth >= 2 and opts.onto == .base) {
        return error.ForkOntoBaseForbidden;
    }

    const expected_last_sha: ?[40]u8 = if (opts.expected_last_export_sha) |raw|
        runner.parseShaHex(raw) orelse return error.InvalidSha
    else
        null;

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

    // Reject symbolic destination refs so CAS/update-ref can never redirect onto a checked-out branch.
    {
        var dest_sym = try runner.runBareGit(
            allocator,
            io,
            env.git_dir,
            &.{ "symbolic-ref", "-q", branch_ref },
            true,
            env.base_environ,
        );
        defer dest_sym.deinit(allocator);
        if (dest_sym.exit_code == 0) {
            return error.SymbolicRefForbidden;
        } else if (dest_sym.exit_code != 1) {
            return error.GitFailed;
        }
    }

    // Refuse overwriting the host repository's currently checked-out, rebasing, or bisecting branch.
    try checkHostHeadNotTarget(allocator, io, env.git_dir, branch_ref, env.base_environ);

    // Refuse overwriting any branch checked out, rebasing, or bisecting in any linked worktree.
    if (try isBranchCheckedOutInAnyWorktree(allocator, io, env.git_dir, branch_ref, env.base_environ)) {
        return error.CannotOverwriteCheckedOutBranch;
    }

    // Enforce default `refs/heads/metafs/*` namespace unless explicitly overridden.
    if (!opts.allow_branch_namespace and !std.mem.startsWith(u8, branch_ref, "refs/heads/metafs/")) {
        return error.InvalidExportNamespace;
    }

    // Resolve exported tree from either an immutable snapshot (zero workspace index access)
    // or the live workspace (via `currentWorkTreeSha`, zero index mutation).
    const tree_sha: [40]u8 = if (opts.source_tree_sha) |src_tree| blk: {
        var spec_buf: [48]u8 = undefined;
        const spec = std.fmt.bufPrint(&spec_buf, "{s}^{{tree}}", .{src_tree}) catch unreachable;
        var chk_tree = try runner.runBareGit(
            allocator,
            io,
            env.git_dir,
            &.{ "cat-file", "-e", spec },
            true,
            env.base_environ,
        );
        defer chk_tree.deinit(allocator);
        if (chk_tree.exit_code != 0) {
            return if (runner.isObjectPrunedStderr(chk_tree.stderr)) error.ObjectPruned else error.SnapshotNotFound;
        }
        break :blk src_tree;
    } else if (opts.source_commit_sha) |src_commit|
        try runner.resolveTreeSha(allocator, io, env.git_dir, src_commit, env.base_environ)
    else
        try checkpoint.currentWorkTreeSha(allocator, io, env);

    // Parent selection (fork flattening & dirty-host policy):
    // - depth >= 2 (forked child): ALWAYS flatten onto `public_base_sha` (`onto == .base` already rejected).
    // - depth < 2 and onto == .head: `public_base_sha`.
    // - depth < 2 and onto == .base: `base_commit_sha`.
    const flattened_fork = node_depth >= 2;
    const parent_sha: [40]u8 = if (flattened_fork or opts.onto == .head)
        public_base_sha
    else
        base_commit_sha;

    // Check existing target ref for CAS fast-forward / same-workspace re-export safety.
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

            const matches_last_export = if (expected_last_sha) |last|
                std.mem.eql(u8, &old_sha, &last)
            else
                false;
            const matches_parent = !runner.isZeroSha(parent_sha) and std.mem.eql(u8, &old_sha, &parent_sha);

            if (!matches_last_export and !matches_parent and !opts.overwrite_ref) {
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

    // Re-verify host & linked worktree protection immediately before CAS update-ref to close TOCTOU window.
    try checkHostHeadNotTarget(allocator, io, env.git_dir, branch_ref, env.base_environ);
    if (try isBranchCheckedOutInAnyWorktree(allocator, io, env.git_dir, branch_ref, env.base_environ)) {
        return error.CannotOverwriteCheckedOutBranch;
    }

    // Atomic CAS update-ref without dereferencing symbolic refs.
    {
        var ur_res = try runner.runBareGit(
            allocator,
            io,
            env.git_dir,
            &.{ "update-ref", "--no-deref", branch_ref, &commit_sha, &expected_old },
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
