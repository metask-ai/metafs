//! Lightweight atomic branch export without mutating host HEAD/index/worktree (DESIGN.md §5.5).
//!
//! Git-native parent resolution (`resolveExportParent`):
//! 1. **Promoted stacked-fork**: when a forked workspace's `base_commit_sha` tree equals live
//!    host `HEAD` (`tree(live_head) == tree(base_commit_sha)`) or `origin_export_sha`'s tree,
//!    its base is now a public commit — parent directly onto `live_head` / `origin_export_sha`
//!    with `flattened_fork = false` (100% lossless stacked FF!).
//! 2. **Parallel sibling safety**: when `live_head` diverged from `base_commit_sha`'s tree,
//!    never blindly `commit-tree <ws_tree> -p <live_head>` (which would silently revert sibling
//!    commits); either 3-way merge in object DB (`mergeTreeOntoParent` via `git merge-tree`),
//!    fail closed (`error.HeadDivergedFromBase`), or parent onto birth `public_base_sha`.

const std = @import("std");
const core = @import("core");
const index_reader = @import("index_reader.zig");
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
    /// When set (and `source_tree_sha` is null), resolves `<commit>^{tree}` without workspace index.
    source_commit_sha: ?[40]u8 = null,
    /// Optional explicit live host `HEAD` SHA (auto-probed from `env.git_dir` when null on `.head`).
    live_head_sha: ?[40]u8 = null,
    /// Optional exported commit SHA of the origin/parent workspace for pre-FF stacked-fork promotion.
    origin_export_sha: ?[40]u8 = null,
    /// When true and `live_head` diverged from `base_commit_sha`, 3-way merges `<ws_tree>` onto
    /// `live_head` via `git merge-tree --write-tree --merge-base=<base>` instead of using `public_base_sha`.
    merge_onto_head: bool = false,
    /// When true and `live_head` diverged (and `merge_onto_head == false`), fails closed with `HeadDivergedFromBase`.
    fail_on_diverged_head: bool = false,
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

pub const MergeTreeOutcome = union(enum) {
    clean: [40]u8,
    conflict: []u8,

    pub fn deinit(self: *MergeTreeOutcome, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .clean => {},
            .conflict => |msg| allocator.free(msg),
        }
        self.* = undefined;
    }
};

pub const ExportParentOptions = struct {
    onto: core.ExportOnto,
    node_depth: u32,
    public_base_sha: [40]u8,
    base_commit_sha: [40]u8,
    live_head_sha: ?[40]u8 = null,
    origin_export_sha: ?[40]u8 = null,
    ws_tree_sha: ?[40]u8 = null,
    merge_onto_head: bool = false,
    fail_on_diverged_head: bool = false,
};

pub const ExportParentResolution = struct {
    parent_sha: [40]u8,
    tree_sha: ?[40]u8 = null,
    flattened_fork: bool,
    promoted_stacked_fork: bool = false,
};

/// Fast loose-header-first tree SHA reader for a commit (`<commit>^{tree}`).
pub fn readCommitTreeSha(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    commit_sha: [40]u8,
    base_environ: ?*const std.process.Environ.Map,
) ![40]u8 {
    if (runner.isZeroSha(commit_sha)) return error.InvalidSha;
    if (index_reader.resolveCommitTreeShaFast(allocator, io, git_dir, commit_sha)) |fast_sha| {
        return fast_sha;
    }
    return runner.resolveTreeSha(allocator, io, git_dir, commit_sha, base_environ);
}

fn readLiveHeadInGitDir(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) ?[40]u8 {
    var res = runner.runBareGit(
        allocator,
        io,
        git_dir,
        &.{ "rev-parse", "--verify", "-q", "HEAD" },
        true,
        base_environ,
    ) catch return null;
    defer res.deinit(allocator);
    if (res.exit_code != 0) return null;
    return runner.parseShaHex(res.stdout);
}

/// Performs an in-object-DB 3-way merge of `ws_tree_sha` (relative to `merge_base_sha`) onto
/// `parent_commit_sha` via `git merge-tree --write-tree --merge-base=<base> <parent> <ws_tree>`.
/// Never touches host `HEAD`, `.git/index`, or working tree.
pub fn mergeTreeOntoParent(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    merge_base_sha: [40]u8,
    parent_commit_sha: [40]u8,
    ws_tree_sha: [40]u8,
    base_environ: ?*const std.process.Environ.Map,
) !MergeTreeOutcome {
    if (runner.isZeroSha(merge_base_sha) or runner.isZeroSha(parent_commit_sha) or runner.isZeroSha(ws_tree_sha)) {
        return error.InvalidSha;
    }
    var mb_arg_buf: [64]u8 = undefined;
    const mb_arg = std.fmt.bufPrint(&mb_arg_buf, "--merge-base={s}", .{&merge_base_sha}) catch unreachable;

    var mt_res = try runner.runBareGit(
        allocator,
        io,
        git_dir,
        &.{ "merge-tree", "--write-tree", "--messages", mb_arg, &parent_commit_sha, &ws_tree_sha },
        false,
        base_environ,
    );
    defer mt_res.deinit(allocator);

    if (mt_res.exit_code == 0) {
        const first_nl = std.mem.indexOfScalar(u8, mt_res.stdout, '\n') orelse mt_res.stdout.len;
        const tree_sha = runner.parseShaHex(mt_res.stdout[0..first_nl]) orelse return error.InvalidSha;
        return .{ .clean = tree_sha };
    }
    if (mt_res.exit_code == 1) {
        const first_nl = std.mem.indexOfScalar(u8, mt_res.stdout, '\n');
        const detail_src = if (first_nl) |nl| std.mem.trim(u8, mt_res.stdout[nl + 1 ..], " \t\r\n") else std.mem.trim(u8, mt_res.stdout, " \t\r\n");
        const detail = try allocator.dupe(u8, if (detail_src.len > 0) detail_src else "3-way merge conflict onto HEAD");
        return .{ .conflict = detail };
    }
    return if (runner.isObjectPrunedStderr(mt_res.stderr)) error.ObjectPruned else error.GitFailed;
}

/// Resolves the Git-native export parent commit (and optional 3-way merged tree) without silent reverts.
pub fn resolveExportParent(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    opts: ExportParentOptions,
    base_environ: ?*const std.process.Environ.Map,
) !ExportParentResolution {
    if (opts.node_depth >= 2 and opts.onto == .base) {
        return error.ForkOntoBaseForbidden;
    }

    if (opts.node_depth < 2 and opts.onto == .base) {
        return .{
            .parent_sha = opts.base_commit_sha,
            .flattened_fork = false,
        };
    }

    const base_tree_opt: ?[40]u8 = if (!runner.isZeroSha(opts.base_commit_sha))
        readCommitTreeSha(allocator, io, git_dir, opts.base_commit_sha, base_environ) catch null
    else
        null;

    // 1. Live HEAD check: promote stacked fork when `tree(live_head) == tree(base_commit_sha)`,
    //    or 3-way merge / fail closed when explicitly requested on diverged HEAD.
    if (opts.live_head_sha) |live_head| {
        if (!runner.isZeroSha(live_head) and !std.mem.eql(u8, &live_head, &opts.public_base_sha)) {
            if (base_tree_opt) |base_tree| {
                if (readCommitTreeSha(allocator, io, git_dir, live_head, base_environ)) |head_tree| {
                    if (std.mem.eql(u8, &head_tree, &base_tree)) {
                        return .{
                            .parent_sha = live_head,
                            .flattened_fork = false,
                            .promoted_stacked_fork = opts.node_depth >= 2,
                        };
                    }
                } else |_| {}
            }

            if (opts.merge_onto_head) {
                const ws_tree = opts.ws_tree_sha orelse return error.InvalidSha;
                const merge_base = if (!runner.isZeroSha(opts.base_commit_sha)) opts.base_commit_sha else opts.public_base_sha;
                var outcome = try mergeTreeOntoParent(allocator, io, git_dir, merge_base, live_head, ws_tree, base_environ);
                defer outcome.deinit(allocator);
                return switch (outcome) {
                    .clean => |merged_tree| .{
                        .parent_sha = live_head,
                        .tree_sha = merged_tree,
                        .flattened_fork = false,
                    },
                    .conflict => error.ExportMergeConflict,
                };
            }

            if (opts.fail_on_diverged_head) {
                return error.HeadDivergedFromBase;
            }
        }
    }

    // 2. Origin workspace exported commit check (pre-FF stacked fork promotion).
    if (opts.origin_export_sha) |origin_exp| {
        if (!runner.isZeroSha(origin_exp)) {
            if (base_tree_opt) |base_tree| {
                if (readCommitTreeSha(allocator, io, git_dir, origin_exp, base_environ)) |orig_tree| {
                    if (std.mem.eql(u8, &orig_tree, &base_tree)) {
                        return .{
                            .parent_sha = origin_exp,
                            .flattened_fork = false,
                            .promoted_stacked_fork = opts.node_depth >= 2,
                        };
                    }
                } else |_| {}
            }
        }
    }

    // 3. Default birth public_base_sha anchor (flattens unexported forks; protects sibling deltas).
    return .{
        .parent_sha = opts.public_base_sha,
        .flattened_fork = opts.node_depth >= 2,
    };
}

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

    try checkHostHeadNotTarget(allocator, io, env.git_dir, branch_ref, env.base_environ);
    if (try isBranchCheckedOutInAnyWorktree(allocator, io, env.git_dir, branch_ref, env.base_environ)) {
        return error.CannotOverwriteCheckedOutBranch;
    }

    if (!opts.allow_branch_namespace and !std.mem.startsWith(u8, branch_ref, "refs/heads/metafs/")) {
        return error.InvalidExportNamespace;
    }

    const raw_tree_sha: [40]u8 = if (opts.source_tree_sha) |src_tree| blk: {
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
        try readCommitTreeSha(allocator, io, env.git_dir, src_commit, env.base_environ)
    else
        try checkpoint.currentWorkTreeSha(allocator, io, env);

    const probed_live_head: ?[40]u8 = if (opts.live_head_sha) |lh|
        lh
    else if (opts.onto == .head and (node_depth >= 2 or opts.merge_onto_head or opts.fail_on_diverged_head))
        readLiveHeadInGitDir(allocator, io, env.git_dir, env.base_environ)
    else
        null;

    const parent_res = try resolveExportParent(allocator, io, env.git_dir, .{
        .onto = opts.onto,
        .node_depth = node_depth,
        .public_base_sha = public_base_sha,
        .base_commit_sha = base_commit_sha,
        .live_head_sha = probed_live_head,
        .origin_export_sha = opts.origin_export_sha,
        .ws_tree_sha = raw_tree_sha,
        .merge_onto_head = opts.merge_onto_head,
        .fail_on_diverged_head = opts.fail_on_diverged_head,
    }, env.base_environ);

    const tree_sha = parent_res.tree_sha orelse raw_tree_sha;
    const parent_sha = parent_res.parent_sha;
    const flattened_fork = parent_res.flattened_fork;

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

    try checkHostHeadNotTarget(allocator, io, env.git_dir, branch_ref, env.base_environ);
    if (try isBranchCheckedOutInAnyWorktree(allocator, io, env.git_dir, branch_ref, env.base_environ)) {
        return error.CannotOverwriteCheckedOutBranch;
    }

    try runner.updateRefCas(
        allocator,
        io,
        env.git_dir,
        branch_ref,
        commit_sha,
        expected_old,
        env.base_environ,
    );

    return .{
        .branch_ref = branch_ref,
        .commit_sha = commit_sha,
        .tree_sha = tree_sha,
        .parent_sha = parent_sha,
        .previous_sha = previous_sha,
        .flattened_fork = flattened_fork,
    };
}
