//! Host repository discovery, guarded Method B eligibility checks, and `freezeBase` (DESIGN.md §5.2).

const std = @import("std");
const core = @import("core");
const runner = @import("runner.zig");
const refs = @import("refs.zig");
const Io = std.Io;
const Dir = Io.Dir;

/// Guard result determining whether Method B (clone host index + checkStat=minimal) is safe
/// or must fall back to Method A (`read-tree` + `add -A`) (Method B eligibility guard).
pub const MethodBEligibility = struct {
    eligible: bool = false,
    has_assume_unchanged: bool = false,
    has_skip_worktree: bool = false,
    has_unmerged: bool = false,
    has_split_index: bool = false,
    has_sparse_index: bool = false,
    has_gitlink: bool = false,
    host_dirty_state: core.HostDirtyState = .clean,
    reason: []const u8 = "",
};

pub const FreezeBaseOptions = struct {
    allow_method_b: bool = true,
    /// Optional override for `MetaFS-Node` trailer (defaults to the `node_id` argument).
    node_id: ?[]const u8 = null,
    /// Optional `MetaFS-Origin` commit SHA on synthesized dirty `base` commits.
    /// Defaults to `head_sha` when host has HEAD and this field is null.
    origin_sha: ?[40]u8 = null,
    /// Emits `MetaFS-Born-Dirty: true` on synthesized dirty `base` commits when true.
    born_dirty: bool = false,
};

pub const FreezeBaseResult = struct {
    base_commit_sha: [40]u8,
    base_tree_sha: [40]u8,
    host_head_sha: [40]u8,
    public_base_sha: [40]u8,
    host_dirty_state: core.HostDirtyState,
    used_method_b: bool,
    has_gitlink: bool = false,
};

pub const RepoInfo = struct {
    host_root: []u8,
    git_dir: []u8,
    head_sha: ?[40]u8,
    head_branch_ref: ?[]u8,
    host_dirty_state: core.HostDirtyState,

    pub fn deinit(self: *RepoInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.host_root);
        allocator.free(self.git_dir);
        if (self.head_branch_ref) |ref| allocator.free(ref);
        self.* = undefined;
    }
};

pub const CopyIndexFn = *const fn (io: Io, src_index_path: []const u8, dst_index_path: []const u8) anyerror!void;

const max_index_bytes: usize = 128 * 1024 * 1024;

pub fn discoverRepo(allocator: std.mem.Allocator, io: Io, start_path: []const u8) !RepoInfo {
    return discoverRepoWithEnv(allocator, io, start_path, null);
}

pub fn discoverRepoWithEnv(
    allocator: std.mem.Allocator,
    io: Io,
    start_path: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) !RepoInfo {
    var top_res = try runner.runGitInCwdWithEnv(allocator, io, start_path, &.{ "rev-parse", "--show-toplevel" }, true, base_environ);
    defer top_res.deinit(allocator);
    if (top_res.exit_code != 0) return error.NotAGitRepo;
    const host_root = try allocator.dupe(u8, runner.trimAsciiRight(top_res.stdout));
    errdefer allocator.free(host_root);

    var gd_res = try runner.runGitInCwdWithEnv(allocator, io, start_path, &.{ "rev-parse", "--path-format=absolute", "--git-dir" }, true, base_environ);
    defer gd_res.deinit(allocator);
    if (gd_res.exit_code != 0) return error.NotAGitRepo;
    const git_dir = try allocator.dupe(u8, runner.trimAsciiRight(gd_res.stdout));
    errdefer allocator.free(git_dir);

    var head_sha: ?[40]u8 = null;
    {
        var head_res = try runner.runHostGitWithEnv(allocator, io, host_root, git_dir, &.{ "rev-parse", "--verify", "-q", "HEAD" }, true, base_environ);
        defer head_res.deinit(allocator);
        if (head_res.exit_code == 0) {
            head_sha = runner.parseShaHex(head_res.stdout) orelse return error.InvalidSha;
        } else if (head_res.exit_code != 1) {
            return error.GitFailed;
        }
    }

    var head_branch_ref: ?[]u8 = null;
    errdefer if (head_branch_ref) |r| allocator.free(r);
    {
        var sym_res = try runner.runHostGitWithEnv(allocator, io, host_root, git_dir, &.{ "symbolic-ref", "-q", "HEAD" }, true, base_environ);
        defer sym_res.deinit(allocator);
        if (sym_res.exit_code == 0) {
            const trimmed = runner.trimAsciiRight(sym_res.stdout);
            if (trimmed.len > 0) {
                head_branch_ref = try allocator.dupe(u8, trimmed);
            }
        } else if (sym_res.exit_code != 1) {
            return error.GitFailed;
        }
    }

    const host_dirty_state = try detectHostDirtyStateWithEnv(allocator, io, host_root, git_dir, base_environ);

    return .{
        .host_root = host_root,
        .git_dir = git_dir,
        .head_sha = head_sha,
        .head_branch_ref = head_branch_ref,
        .host_dirty_state = host_dirty_state,
    };
}

/// Discovers the canonical host repository root by walking upward from `start_path`.
/// Zero `git` subprocesses for normal `.git` directories; falls back to a single
/// `git rev-parse --show-toplevel` for linked worktrees / submodules (`.git` file).
pub fn discoverRepoRoot(allocator: std.mem.Allocator, io: Io, start_path: []const u8) ![]u8 {
    return discoverRepoRootWithEnv(allocator, io, start_path, null);
}

pub fn discoverRepoRootWithEnv(
    allocator: std.mem.Allocator,
    io: Io,
    start_path: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) ![]u8 {
    const canonical_z = try Dir.cwd().realPathFileAlloc(io, start_path, allocator);
    defer allocator.free(canonical_z);

    var cur: []const u8 = canonical_z;
    while (true) {
        const dot_git = try Dir.path.join(allocator, &.{ cur, ".git" });
        defer allocator.free(dot_git);
        if (Dir.cwd().statFile(io, dot_git, .{ .follow_symlinks = false })) |st| {
            switch (st.kind) {
                .directory => return allocator.dupe(u8, cur),
                .file, .sym_link => break,
                else => break,
            }
        } else |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => return err,
        }
        cur = Dir.path.dirname(cur) orelse return error.NotAGitRepo;
    }

    var top_res = try runner.runGitInCwdWithEnv(allocator, io, cur, &.{ "rev-parse", "--show-toplevel" }, true, base_environ);
    defer top_res.deinit(allocator);
    if (top_res.exit_code != 0) return error.NotAGitRepo;
    return allocator.dupe(u8, runner.trimAsciiRight(top_res.stdout));
}

fn canonicalizePathOwned(allocator: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    const canon_z = try Dir.cwd().realPathFileAlloc(io, path, allocator);
    defer allocator.free(canon_z);
    return allocator.dupe(u8, canon_z);
}

/// Dynamically resolves the canonical absolute Git common directory for `git_dir`
/// (RFC Decision #5: no `repos.common_git_dir_path` column).
/// Fast path (0 subprocesses): reads `<git_dir>/commondir`, joins relative paths
/// against `git_dir`, and canonicalizes via `realPathFileAlloc`.
/// Fallback on unexpected failure: `git rev-parse --path-format=absolute --git-common-dir`.
/// Always returns a canonical absolute path with no trailing newline.
pub fn resolveCommonGitDir(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) ![]u8 {
    const fast_result: ?[]u8 = blk: {
        const commondir_file = Dir.path.join(allocator, &.{ git_dir, "commondir" }) catch break :blk null;
        defer allocator.free(commondir_file);

        const raw = Dir.cwd().readFileAlloc(io, commondir_file, allocator, .limited(4096)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                break :blk canonicalizePathOwned(allocator, io, git_dir) catch null;
            },
            else => break :blk null,
        };
        defer allocator.free(raw);

        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) break :blk null;

        if (Dir.path.isAbsolute(trimmed)) {
            break :blk canonicalizePathOwned(allocator, io, trimmed) catch null;
        }
        const joined = Dir.path.join(allocator, &.{ git_dir, trimmed }) catch break :blk null;
        defer allocator.free(joined);
        break :blk canonicalizePathOwned(allocator, io, joined) catch null;
    };
    if (fast_result) |p| return p;

    var res = try runner.runBareGit(
        allocator,
        io,
        git_dir,
        &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" },
        true,
        base_environ,
    );
    defer res.deinit(allocator);
    if (res.exit_code != 0) return error.GitFailed;
    const trimmed = runner.trimAsciiRight(res.stdout);
    if (trimmed.len == 0) return error.GitFailed;
    return canonicalizePathOwned(allocator, io, trimmed) catch allocator.dupe(u8, trimmed);
}

/// Reads the current host HEAD commit SHA via a single `git rev-parse --verify -q HEAD`.
/// Returns `null` on exit code 1 (unborn/empty repository).
pub fn readHeadSha(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    git_dir: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) !?[40]u8 {
    var head_res = try runner.runHostGitWithEnv(
        allocator,
        io,
        host_root,
        git_dir,
        &.{ "rev-parse", "--verify", "-q", "HEAD" },
        true,
        base_environ,
    );
    defer head_res.deinit(allocator);
    if (head_res.exit_code == 0) {
        return runner.parseShaHex(head_res.stdout) orelse return error.InvalidSha;
    }
    if (head_res.exit_code == 1) return null;
    return error.GitFailed;
}

/// Pure-Zig merge/rebase state detection via `lstat` on `MERGE_HEAD`, `CHERRY_PICK_HEAD`,
/// `REVERT_HEAD`, `rebase-merge`, and `rebase-apply` (zero `git` subprocesses).
pub fn detectHostMergeRebaseState(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
) !core.HostDirtyState {
    const merge_markers = [_][]const u8{ "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD" };
    for (merge_markers) |marker| {
        const path = try Dir.path.join(allocator, &.{ git_dir, marker });
        defer allocator.free(path);
        if (runner.pathExistsNoFollow(io, path)) return .merging;
    }

    const rebase_merge = try Dir.path.join(allocator, &.{ git_dir, "rebase-merge" });
    defer allocator.free(rebase_merge);
    if (runner.pathExistsNoFollow(io, rebase_merge)) return .rebasing;

    const rebase_apply = try Dir.path.join(allocator, &.{ git_dir, "rebase-apply" });
    defer allocator.free(rebase_apply);
    if (runner.pathExistsNoFollow(io, rebase_apply)) return .rebasing;

    return .clean;
}

pub fn detectHostDirtyState(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    git_dir: []const u8,
) !core.HostDirtyState {
    return detectHostDirtyStateWithEnv(allocator, io, host_root, git_dir, null);
}

pub fn detectHostDirtyStateWithEnv(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    git_dir: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) !core.HostDirtyState {
    const mr_state = try detectHostMergeRebaseState(allocator, io, git_dir);
    if (mr_state != .clean) return mr_state;

    var status_res = try runner.runHostGitWithEnv(allocator, io, host_root, git_dir, &.{ "status", "--porcelain" }, true, base_environ);
    defer status_res.deinit(allocator);
    if (status_res.exit_code != 0) return error.GitFailed;

    return if (runner.trimAsciiRight(status_res.stdout).len > 0) .dirty else .clean;
}

pub const IndexScan = struct {
    exists: bool = false,
    parsed_ok: bool = false,
    has_split_index: bool = false,
    has_sparse_index: bool = false,
    has_fsmn: bool = false,
    has_unknown_mandatory_ext: bool = false,
    has_assume_unchanged: bool = false,
    has_skip_worktree: bool = false,
    has_unmerged: bool = false,
    has_gitlink: bool = false,
};

fn readU16Be(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .big);
}

fn readU32Be(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .big);
}

pub fn parseIndexBytes(bytes: []const u8) IndexScan {
    var scan: IndexScan = .{ .exists = true };
    // Header (12 bytes) + SHA-1 trailer (20 bytes)
    if (bytes.len < 32) return scan;
    if (!std.mem.eql(u8, bytes[0..4], "DIRC")) return scan;

    const version = readU32Be(bytes, 4);
    if (version < 2 or version > 4) return scan;

    const entry_count = readU32Be(bytes, 8);
    const body_end = bytes.len - 20;
    var offset: usize = 12;

    var i: u32 = 0;
    while (i < entry_count) : (i += 1) {
        if (offset + 62 > body_end) return scan;
        const entry_start = offset;
        const mode = readU32Be(bytes, entry_start + 24);
        if ((mode & 0o170000) == 0o040000) {
            scan.has_sparse_index = true;
        } else if ((mode & 0o170000) == 0o160000) {
            scan.has_gitlink = true;
        }
        const flags = readU16Be(bytes, entry_start + 60);
        if ((flags & 0x8000) != 0) scan.has_assume_unchanged = true;
        if (((flags >> 12) & 0x3) != 0) scan.has_unmerged = true;

        var cursor = entry_start + 62;
        if ((flags & 0x4000) != 0) {
            if (version < 3 or cursor + 2 > body_end) return scan;
            const ext_flags = readU16Be(bytes, cursor);
            if ((ext_flags & 0x4000) != 0) scan.has_skip_worktree = true;
            if ((ext_flags & 0x2000) != 0) scan.has_unknown_mandatory_ext = true; // intent-to-add
            cursor += 2;
        }

        if (version == 4) {
            // Prefix-compression strip length varint (MSB continuation encoding)
            var found_end = false;
            while (cursor < body_end) {
                const b = bytes[cursor];
                cursor += 1;
                if ((b & 0x80) == 0) {
                    found_end = true;
                    break;
                }
            }
            if (!found_end) return scan;
            const nul_rel = std.mem.indexOfScalar(u8, bytes[cursor..body_end], 0) orelse return scan;
            offset = cursor + nul_rel + 1;
        } else {
            const name_len = flags & 0x0FFF;
            const name_end = if (name_len < 0x0FFF) blk: {
                const candidate = cursor + name_len;
                if (candidate >= body_end or bytes[candidate] != 0) return scan;
                break :blk candidate;
            } else blk: {
                const nul_rel = std.mem.indexOfScalar(u8, bytes[cursor..body_end], 0) orelse return scan;
                break :blk cursor + nul_rel;
            };
            const unpadded = name_end - entry_start;
            offset = entry_start + ((unpadded + 8) & ~@as(usize, 7));
            if (offset > body_end) return scan;
        }
    }

    // Parse extension blocks up to the 20-byte SHA-1 trailer.
    while (offset < body_end) {
        if (offset + 8 > body_end) return scan;
        const sig = bytes[offset .. offset + 4];
        const ext_size: usize = readU32Be(bytes, offset + 4);
        offset += 8;
        if (ext_size > body_end - offset) return scan;

        if (std.mem.eql(u8, sig, "link")) {
            scan.has_split_index = true;
        } else if (std.mem.eql(u8, sig, "sdir")) {
            scan.has_sparse_index = true;
        } else if (std.mem.eql(u8, sig, "FSMN")) {
            scan.has_fsmn = true;
        } else if (sig[0] >= 'a' and sig[0] <= 'z') {
            scan.has_unknown_mandatory_ext = true;
        }
        offset += ext_size;
    }

    scan.parsed_ok = (offset == body_end);
    return scan;
}

pub fn inspectIndexFile(allocator: std.mem.Allocator, io: Io, index_path: []const u8) IndexScan {
    const bytes = Dir.cwd().readFileAlloc(io, index_path, allocator, .limited(max_index_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .{ .exists = false },
        else => return .{ .exists = true, .parsed_ok = false },
    };
    defer allocator.free(bytes);

    return parseIndexBytes(bytes);
}

fn inspectHostIndex(allocator: std.mem.Allocator, io: Io, git_dir: []const u8) !IndexScan {
    const index_path = try Dir.path.join(allocator, &.{ git_dir, "index" });
    defer allocator.free(index_path);
    return inspectIndexFile(allocator, io, index_path);
}

fn scanIsMethodBSafe(scan: IndexScan) bool {
    return scan.exists and
        scan.parsed_ok and
        !scan.has_split_index and
        !scan.has_sparse_index and
        !scan.has_fsmn and
        !scan.has_unknown_mandatory_ext and
        !scan.has_assume_unchanged and
        !scan.has_skip_worktree and
        !scan.has_unmerged and
        !scan.has_gitlink;
}

fn configIsTrue(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    git_dir: []const u8,
    key: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) !bool {
    var res = try runner.runHostGitWithEnv(allocator, io, host_root, git_dir, &.{ "config", "--get", key }, true, base_environ);
    defer res.deinit(allocator);
    if (res.exit_code == 1) return false;
    if (res.exit_code != 0) return false;
    return std.ascii.eqlIgnoreCase(runner.trimAsciiRight(res.stdout), "true");
}

pub fn checkMethodBEligibility(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    git_dir: []const u8,
) !MethodBEligibility {
    var result: MethodBEligibility = .{
        .host_dirty_state = try detectHostDirtyState(allocator, io, host_root, git_dir),
    };

    // Check unmerged entries via ls-files -u -z
    {
        var res = try runner.runHostGit(allocator, io, host_root, git_dir, &.{ "ls-files", "-u", "-z" }, true);
        defer res.deinit(allocator);
        if (res.exit_code == 0 and res.stdout.len > 0) {
            result.has_unmerged = true;
        } else if (res.exit_code != 0) {
            result.reason = "git ls-files -u failed";
            return result;
        }
    }

    // Check assume-unchanged (lowercase tags) and skip-worktree ('S' / 's') via ls-files -v -z
    {
        var res = try runner.runHostGit(allocator, io, host_root, git_dir, &.{ "ls-files", "-v", "-z" }, true);
        defer res.deinit(allocator);
        if (res.exit_code != 0) {
            result.reason = "git ls-files -v failed";
            return result;
        }
        var it = std.mem.splitScalar(u8, res.stdout, 0);
        while (it.next()) |rec| {
            if (rec.len < 2 or rec[1] != ' ') continue;
            switch (rec[0]) {
                'h', 'm', 'r', 'c', 'k' => result.has_assume_unchanged = true,
                's' => {
                    result.has_assume_unchanged = true;
                    result.has_skip_worktree = true;
                },
                'S' => result.has_skip_worktree = true,
                'M' => result.has_unmerged = true,
                else => {},
            }
            if (rec[0] == 'm') result.has_unmerged = true;
        }
    }

    // Inspect config flags for split-index / sparse-index.
    if (try configIsTrue(allocator, io, host_root, git_dir, "core.splitIndex", null)) {
        result.has_split_index = true;
    }
    if (try configIsTrue(allocator, io, host_root, git_dir, "index.sparse", null) or
        try configIsTrue(allocator, io, host_root, git_dir, "extensions.sparse", null))
    {
        result.has_sparse_index = true;
    }

    // Inspect binary index header & extensions.
    const idx_scan = try inspectHostIndex(allocator, io, git_dir);
    if (idx_scan.has_split_index) result.has_split_index = true;
    if (idx_scan.has_sparse_index) result.has_sparse_index = true;
    if (idx_scan.has_assume_unchanged) result.has_assume_unchanged = true;
    if (idx_scan.has_skip_worktree) result.has_skip_worktree = true;
    if (idx_scan.has_unmerged) result.has_unmerged = true;
    if (idx_scan.has_gitlink) result.has_gitlink = true;

    // Empty repo (no HEAD) is ineligible per DESIGN.md §5.2.
    var has_head = false;
    {
        var head_res = try runner.runHostGit(allocator, io, host_root, git_dir, &.{ "rev-parse", "--verify", "-q", "HEAD" }, true);
        defer head_res.deinit(allocator);
        if (head_res.exit_code == 0 and runner.parseShaHex(head_res.stdout) != null) {
            has_head = true;
        }
    }

    if (result.host_dirty_state == .merging) {
        result.reason = "host repository is merging";
        return result;
    }
    if (result.host_dirty_state == .rebasing) {
        result.reason = "host repository is rebasing";
        return result;
    }
    if (!has_head) {
        result.reason = "empty repository (no HEAD)";
        return result;
    }
    if (!idx_scan.exists) {
        result.reason = "host index file missing";
        return result;
    }
    if (!idx_scan.parsed_ok) {
        result.reason = "host index format unrecognized or unreadable";
        return result;
    }
    if (result.has_unmerged) {
        result.reason = "host index has unmerged entries";
        return result;
    }
    if (result.has_assume_unchanged) {
        result.reason = "host index has assume-unchanged entries";
        return result;
    }
    if (result.has_skip_worktree) {
        result.reason = "host index has skip-worktree entries";
        return result;
    }
    if (result.has_split_index) {
        result.reason = "host index uses splitIndex";
        return result;
    }
    if (result.has_sparse_index) {
        result.reason = "host index uses sparseIndex";
        return result;
    }
    if (result.has_gitlink) {
        result.reason = "host index has gitlink (submodule) entries";
        return result;
    }
    if (idx_scan.has_fsmn) {
        result.reason = "host index has fsmonitor (FSMN) extension";
        return result;
    }
    if (idx_scan.has_unknown_mandatory_ext) {
        result.reason = "host index has unknown mandatory extension";
        return result;
    }

    result.eligible = true;
    result.reason = "eligible";
    return result;
}

/// Freezes the workspace baseline commit `B0` using copy-then-validate Method B (fast path)
/// or Method A (`read-tree` + `add -A` fallback), writing `refs/metafs/nodes/<node_id>/base`.
/// For unborn/empty repos (`head_sha_opt == null`), `host_head_sha` and `public_base_sha` are `zero_sha`.
pub fn freezeBase(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    node_id: []const u8,
    host_root: []const u8,
    head_sha_opt: ?[40]u8,
    copy_index_fn_opt: ?CopyIndexFn,
) !FreezeBaseResult {
    return freezeBaseWithOptions(allocator, io, env, node_id, host_root, head_sha_opt, copy_index_fn_opt, .{});
}

/// Option-bearing variant of `freezeBase` allowing callers (e.g. `--from <path>`) to disable Method B.
/// Method B copies `<git_dir>/index` to an immutable `<index_file>.cand` FIRST, runs binary index
/// inspection on the copied candidate bytes, and promotes it only if every guard passes.
pub fn freezeBaseWithOptions(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    node_id: []const u8,
    host_root: []const u8,
    head_sha_opt: ?[40]u8,
    copy_index_fn_opt: ?CopyIndexFn,
    opts: FreezeBaseOptions,
) !FreezeBaseResult {
    try runner.validateNodeId(node_id);

    var host_dirty_state = try detectHostMergeRebaseState(allocator, io, env.git_dir);

    if (Dir.path.dirname(env.index_file)) |parent| {
        if (parent.len > 0) try Dir.cwd().createDirPath(io, parent);
    }

    var use_method_b = false;
    var has_gitlink = false;

    if (opts.allow_method_b and head_sha_opt != null and
        host_dirty_state != .merging and host_dirty_state != .rebasing)
    {
        const has_split_cfg = try configIsTrue(allocator, io, host_root, env.git_dir, "core.splitIndex", env.base_environ);
        const has_sparse_cfg = (try configIsTrue(allocator, io, host_root, env.git_dir, "index.sparse", env.base_environ)) or
            (try configIsTrue(allocator, io, host_root, env.git_dir, "extensions.sparse", env.base_environ));

        if (!has_split_cfg and !has_sparse_cfg) {
            const src_index = try Dir.path.join(allocator, &.{ env.git_dir, "index" });
            defer allocator.free(src_index);
            const cand_index = try std.fmt.allocPrint(allocator, "{s}.cand", .{env.index_file});
            defer allocator.free(cand_index);
            var cand_present = false;
            defer if (cand_present) {
                Dir.cwd().deleteFile(io, cand_index) catch {};
            };

            const copy_ok = blk: {
                if (copy_index_fn_opt) |copy_fn| {
                    copy_fn(io, src_index, cand_index) catch |err| switch (err) {
                        error.FileNotFound => break :blk false,
                        else => return err,
                    };
                } else {
                    runner.copyFilePreserveMtime(io, src_index, cand_index) catch |err| switch (err) {
                        error.FileNotFound => break :blk false,
                        else => return err,
                    };
                }
                break :blk true;
            };

            if (copy_ok) {
                cand_present = true;
                // Validate the exact immutable copied candidate bytes (defeats host index TOCTOU).
                const cand_scan = inspectIndexFile(allocator, io, cand_index);
                if (cand_scan.has_gitlink) has_gitlink = true;

                // Re-check host merge/rebase state after copying.
                const post_dirty = try detectHostMergeRebaseState(allocator, io, env.git_dir);
                host_dirty_state = post_dirty;

                if (post_dirty != .merging and post_dirty != .rebasing and scanIsMethodBSafe(cand_scan)) {
                    try Dir.rename(Dir.cwd(), cand_index, Dir.cwd(), env.index_file, io);
                    cand_present = false;
                    use_method_b = true;
                }
            }
        }
    }

    if (!use_method_b) {
        // Method A: start from a clean index to avoid inheriting unsafe flags/extensions.
        Dir.cwd().deleteFile(io, env.index_file) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        if (head_sha_opt) |head_sha| {
            var rt_res = try runner.runExtGit(allocator, io, env, &.{ "read-tree", &head_sha }, false);
            defer rt_res.deinit(allocator);
            if (rt_res.exit_code != 0) return error.GitFailed;
        }
    }

    // Best-effort: enable untracked cache without probing `work_tree`.
    // Never use `--untracked-cache` without `--force-`, which creates a test file inside `work_tree`.
    if (runner.runExtGit(allocator, io, env, &.{ "update-index", "--force-untracked-cache" }, false)) |res_val| {
        var uc_res = res_val;
        uc_res.deinit(allocator);
    } else |_| {}

    {
        var add_res = try runner.runGitAddAll(allocator, io, env);
        defer add_res.deinit(allocator);
        if (add_res.exit_code != 0) return error.GitFailed;
    }

    // Detect gitlinks (`160000`) when Method A ran so callers can warn/reject submodules too.
    if (!has_gitlink and !use_method_b) {
        const final_scan = inspectIndexFile(allocator, io, env.index_file);
        if (final_scan.has_gitlink) has_gitlink = true;
    }

    const base_tree_sha: [40]u8 = blk: {
        var wt_res = try runner.runExtGit(allocator, io, env, &.{"write-tree"}, false);
        defer wt_res.deinit(allocator);
        if (wt_res.exit_code != 0) return error.GitFailed;
        break :blk runner.parseShaHex(wt_res.stdout) orelse return error.InvalidSha;
    };

    var base_commit_sha: [40]u8 = undefined;
    var host_head_sha: [40]u8 = runner.zero_sha;
    var public_base_sha: [40]u8 = runner.zero_sha;

    const trailer_node_id = opts.node_id orelse node_id;
    try runner.validateNodeId(trailer_node_id);

    if (head_sha_opt) |head_sha| {
        host_head_sha = head_sha;
        public_base_sha = head_sha;
        const head_tree_sha = try runner.resolveTreeSha(allocator, io, env.git_dir, head_sha, env.base_environ);
        if (std.mem.eql(u8, &base_tree_sha, &head_tree_sha)) {
            base_commit_sha = head_sha;
            if (host_dirty_state != .merging and host_dirty_state != .rebasing) {
                host_dirty_state = .clean;
            }
        } else {
            const subject = try std.fmt.allocPrint(allocator, "metafs:base:{s}", .{trailer_node_id});
            defer allocator.free(subject);
            const msg = try refs.formatCommitWithTrailers(
                allocator,
                subject,
                trailer_node_id,
                0,
                .base,
                opts.origin_sha orelse head_sha,
                opts.born_dirty,
            );
            defer allocator.free(msg);
            var ct_res = try runner.runBareGit(
                allocator,
                io,
                env.git_dir,
                &.{ "commit-tree", &base_tree_sha, "-p", &head_sha, "-m", msg },
                false,
                env.base_environ,
            );
            defer ct_res.deinit(allocator);
            if (ct_res.exit_code != 0) return error.GitFailed;
            base_commit_sha = runner.parseShaHex(ct_res.stdout) orelse return error.InvalidSha;
            if (host_dirty_state != .merging and host_dirty_state != .rebasing) {
                host_dirty_state = .dirty;
            }
        }
    } else {
        const subject = try std.fmt.allocPrint(allocator, "metafs:base:{s}", .{trailer_node_id});
        defer allocator.free(subject);
        const msg = try refs.formatCommitWithTrailers(
            allocator,
            subject,
            trailer_node_id,
            0,
            .base,
            opts.origin_sha,
            opts.born_dirty,
        );
        defer allocator.free(msg);
        var ct_res = try runner.runBareGit(
            allocator,
            io,
            env.git_dir,
            &.{ "commit-tree", &base_tree_sha, "-m", msg },
            false,
            env.base_environ,
        );
        defer ct_res.deinit(allocator);
        if (ct_res.exit_code != 0) return error.GitFailed;
        base_commit_sha = runner.parseShaHex(ct_res.stdout) orelse return error.InvalidSha;
        if (host_dirty_state != .merging and host_dirty_state != .rebasing) {
            host_dirty_state = .dirty;
        }
    }

    const base_ref = try runner.formatHiddenBaseRef(allocator, node_id);
    defer allocator.free(base_ref);
    try runner.updateRefCas(allocator, io, env.git_dir, base_ref, base_commit_sha, runner.zero_sha, env.base_environ);

    return .{
        .base_commit_sha = base_commit_sha,
        .base_tree_sha = base_tree_sha,
        .host_head_sha = host_head_sha,
        .public_base_sha = public_base_sha,
        .host_dirty_state = host_dirty_state,
        .used_method_b = use_method_b,
        .has_gitlink = has_gitlink,
    };
}

pub fn freeStringSlice(allocator: std.mem.Allocator, items: [][]u8) void {
    for (items) |item| allocator.free(item);
    allocator.free(items);
}

pub fn freeNestedGitDirs(allocator: std.mem.Allocator, dirs: [][]u8) void {
    freeStringSlice(allocator, dirs);
}

fn splitNulEntries(allocator: std.mem.Allocator, bytes: []const u8, only_dirs: bool) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }

    var it = std.mem.splitScalar(u8, bytes, 0);
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        if (only_dirs and raw[raw.len - 1] != '/') continue;
        const normalized = if (only_dirs) runner.normalizeRelPath(raw) else raw;
        if (normalized.len == 0) continue;
        const copy = try allocator.dupe(u8, normalized);
        errdefer allocator.free(copy);
        try out.append(allocator, copy);
    }

    return out.toOwnedSlice(allocator);
}

/// Lists tracked relative file paths in the host repository (`git ls-files -z`).
pub fn listTrackedFiles(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    git_dir: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) ![][]u8 {
    var res = try runner.runHostGitWithEnv(
        allocator,
        io,
        host_root,
        git_dir,
        &.{ "ls-files", "-z" },
        true,
        base_environ,
    );
    defer res.deinit(allocator);
    if (res.exit_code != 0) return error.GitFailed;
    return splitNulEntries(allocator, res.stdout, false);
}

/// Lists relative file paths in a commit or tree object (`git ls-tree -r --name-only -z <sha>`).
pub fn listTreeFiles(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    commit_or_tree_sha: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) ![][]u8 {
    if (commit_or_tree_sha.len == 0 or commit_or_tree_sha[0] == '-') return error.InvalidSha;
    var res = try runner.runBareGit(
        allocator,
        io,
        git_dir,
        &.{ "ls-tree", "-r", "--name-only", "-z", commit_or_tree_sha },
        true,
        base_environ,
    );
    defer res.deinit(allocator);
    if (res.exit_code != 0) return error.GitFailed;
    return splitNulEntries(allocator, res.stdout, false);
}

/// Lists git-ignored directory paths relative to `host_root` with trailing `/` stripped
/// (`git ls-files --others --ignored --exclude-standard --directory -z`).
/// Regular ignored files are skipped (only entries ending in `/` are returned).
pub fn listIgnoredDirs(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    git_dir: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) ![][]u8 {
    var res = try runner.runHostGitWithEnv(
        allocator,
        io,
        host_root,
        git_dir,
        &.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z" },
        true,
        base_environ,
    );
    defer res.deinit(allocator);
    if (res.exit_code != 0) return error.GitFailed;
    return splitNulEntries(allocator, res.stdout, true);
}

pub const SkipDirFn = *const fn (ctx: *const anyopaque, rel_dir: []const u8) bool;

fn shouldSkipDir(
    rel_dir: []const u8,
    skip_fn: ?SkipDirFn,
    skip_ctx: ?*const anyopaque,
    skip_exact_dirs: []const []const u8,
) bool {
    if (skip_fn) |f| {
        if (skip_ctx) |c| {
            if (f(c, rel_dir)) return true;
        }
    }
    for (skip_exact_dirs) |raw| {
        const norm = runner.normalizeRelPath(raw);
        if (norm.len == 0) continue;
        if (std.mem.eql(u8, rel_dir, norm)) return true;
        if (rel_dir.len > norm.len and
            std.mem.startsWith(u8, rel_dir, norm) and
            rel_dir[norm.len] == '/')
        {
            return true;
        }
    }
    return false;
}

fn scanNestedGitRecursive(
    allocator: std.mem.Allocator,
    io: Io,
    dir: Dir,
    rel_dir: []const u8,
    skip_fn: ?SkipDirFn,
    skip_ctx: ?*const anyopaque,
    skip_exact_dirs: []const []const u8,
    out: *std.ArrayList([]u8),
) !void {
    if (rel_dir.len > 0) {
        if (dir.statFile(io, ".git", .{ .follow_symlinks = false })) |_| {
            const copy = try allocator.dupe(u8, rel_dir);
            errdefer allocator.free(copy);
            try out.append(allocator, copy);
            return;
        } else |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => return err,
        }
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".git")) continue;
        if (rel_dir.len == 0 and std.mem.eql(u8, entry.name, ".metafs")) continue;

        const is_dir = switch (entry.kind) {
            .directory => true,
            .unknown => blk: {
                const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
                break :blk st.kind == .directory;
            },
            else => false,
        };
        if (!is_dir) continue;

        const child_rel = if (rel_dir.len == 0)
            try allocator.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel_dir, entry.name });
        defer allocator.free(child_rel);

        if (shouldSkipDir(child_rel, skip_fn, skip_ctx, skip_exact_dirs)) continue;

        var sub = dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop, error.AccessDenied => continue,
            else => return err,
        };
        defer sub.close(io);

        try scanNestedGitRecursive(allocator, io, sub, child_rel, skip_fn, skip_ctx, skip_exact_dirs, out);
    }
}

/// Detects nested `.git` directories or `.git` files (submodules / agent `git clone`/`git init`)
/// beneath `work_tree` without following symlinks, skipping directories matched by `skip_fn`
/// or `skip_exact_dirs` (segment-boundary match). Returns repo-relative parent paths (e.g.
/// `"vendor/submod"`). Ignores any `.git` at the root of `work_tree` itself.
pub fn detectNestedGitDirsFiltered(
    allocator: std.mem.Allocator,
    io: Io,
    work_tree: []const u8,
    skip_fn: ?SkipDirFn,
    skip_ctx: ?*const anyopaque,
    skip_exact_dirs: []const []const u8,
) ![][]u8 {
    var root_dir = try Dir.cwd().openDir(io, work_tree, .{ .iterate = true, .follow_symlinks = false });
    defer root_dir.close(io);

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }

    try scanNestedGitRecursive(allocator, io, root_dir, "", skip_fn, skip_ctx, skip_exact_dirs, &out);
    return out.toOwnedSlice(allocator);
}

/// Detects nested `.git` directories or `.git` files (submodules / agent `git clone`/`git init`)
/// beneath `work_tree` without following symlinks. Returns repo-relative parent paths (e.g.
/// `"vendor/submod"`). Ignores any `.git` at the root of `work_tree` itself.
pub fn detectNestedGitDirs(
    allocator: std.mem.Allocator,
    io: Io,
    work_tree: []const u8,
) ![][]u8 {
    return detectNestedGitDirsFiltered(allocator, io, work_tree, null, null, &.{});
}

fn isEqualOrInsidePrefix(path: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return false;
    return std.mem.eql(u8, path, prefix) or
        (path.len > prefix.len and
            std.mem.startsWith(u8, path, prefix) and
            path[prefix.len] == '/');
}

fn isSafeIgnoredDirRel(norm: []const u8) bool {
    if (norm.len == 0 or norm[0] == '/') return false;
    if (isEqualOrInsidePrefix(norm, ".git") or isEqualOrInsidePrefix(norm, ".metafs")) return false;
    var it = std.mem.splitScalar(u8, norm, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return false;
    }
    return true;
}

fn trimTrailingSlashes(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') : (end -= 1) {}
    return p[0..end];
}

fn appendUniqueOwned(
    allocator: std.mem.Allocator,
    list: *std.ArrayList([]u8),
    val: []const u8,
) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, val)) return;
    }
    const copy = try allocator.dupe(u8, val);
    errdefer allocator.free(copy);
    try list.append(allocator, copy);
}

fn isCoveredByAny(path: []const u8, list: []const []u8) bool {
    for (list) |prefix| {
        if (isEqualOrInsidePrefix(path, prefix)) return true;
    }
    return false;
}

/// Collects repo-relative nested `.git` / linked-worktree paths strictly under `ignored_dirs`
/// without deep-walking build caches (`.zig-cache/`, `target/`, etc.):
///   - Signal 1: `git worktree list --porcelain` (catches arbitrary-depth registered worktrees).
///   - Signal 2: shallow depth <= 2 `stat` probe on each ignored dir (catches ignored clones and
///     pruned worktree remnants; collapses a pure container dir such as `.claude/worktrees` when
///     every non-`.DS_Store` direct child is a nested `.git` dir).
/// Unignored nested `.git` entries are intentionally NOT included so callers still fail closed
/// with `NESTED_GIT_UNSUPPORTED`.
pub fn collectIgnoredNestedGitPaths(
    allocator: std.mem.Allocator,
    io: Io,
    tree_root: []const u8,
    git_dir: []const u8,
    ignored_dirs: []const []const u8,
    base_environ: ?*const std.process.Environ.Map,
) ![][]u8 {
    if (ignored_dirs.len == 0) return try allocator.alloc([]u8, 0);

    var norm_ignored: std.ArrayList([]const u8) = .empty;
    defer norm_ignored.deinit(allocator);
    for (ignored_dirs) |raw| {
        const norm = runner.normalizeRelPath(raw);
        if (!isSafeIgnoredDirRel(norm)) continue;
        try norm_ignored.append(allocator, norm);
    }
    if (norm_ignored.items.len == 0) return try allocator.alloc([]u8, 0);

    const canon_root_owned = Dir.cwd().realPathFileAlloc(io, tree_root, allocator) catch null;
    defer if (canon_root_owned) |p| allocator.free(p);
    const canon_root = trimTrailingSlashes(canon_root_owned orelse tree_root);

    // Signal 1: arbitrary-depth registered linked worktrees falling inside `ignored_dirs`.
    var registered_wt_paths: std.ArrayList([]u8) = .empty;
    defer {
        for (registered_wt_paths.items) |p| allocator.free(p);
        registered_wt_paths.deinit(allocator);
    }
    if (runner.runBareGit(allocator, io, git_dir, &.{ "worktree", "list", "--porcelain" }, true, base_environ)) |wt_res_val| {
        var wt_res = wt_res_val;
        defer wt_res.deinit(allocator);
        if (wt_res.exit_code == 0) {
            var lines = std.mem.splitScalar(u8, wt_res.stdout, '\n');
            while (lines.next()) |raw_line| {
                const line = std.mem.trimEnd(u8, raw_line, "\r");
                if (!std.mem.startsWith(u8, line, "worktree ")) continue;
                const raw_wt = line["worktree ".len..];
                if (raw_wt.len == 0) continue;

                const wt_canon_owned = Dir.cwd().realPathFileAlloc(io, raw_wt, allocator) catch null;
                defer if (wt_canon_owned) |p| allocator.free(p);
                const wt_canon = trimTrailingSlashes(wt_canon_owned orelse raw_wt);
                if (std.mem.eql(u8, wt_canon, canon_root)) continue;

                const rel_raw: ?[]const u8 = if (std.mem.eql(u8, canon_root, "/"))
                    if (wt_canon.len > 1 and wt_canon[0] == '/') wt_canon[1..] else null
                else if (wt_canon.len > canon_root.len and
                    std.mem.startsWith(u8, wt_canon, canon_root) and
                    wt_canon[canon_root.len] == '/')
                    wt_canon[canon_root.len + 1 ..]
                else
                    null;

                const rel = runner.normalizeRelPath(rel_raw orelse continue);
                if (!isSafeIgnoredDirRel(rel)) continue;
                for (norm_ignored.items) |ign_d| {
                    if (isEqualOrInsidePrefix(rel, ign_d)) {
                        try appendUniqueOwned(allocator, &registered_wt_paths, rel);
                        break;
                    }
                }
            }
        }
    } else |_| {}

    var emitted: std.ArrayList([]u8) = .empty;
    errdefer {
        for (emitted.items) |p| allocator.free(p);
        emitted.deinit(allocator);
    }

    // Signal 2: shallow depth <= 2 stat probe on each ignored directory.
    var root_dir = Dir.cwd().openDir(io, tree_root, .{ .iterate = false, .follow_symlinks = false }) catch {
        for (registered_wt_paths.items) |wt| {
            if (!isCoveredByAny(wt, emitted.items)) {
                try appendUniqueOwned(allocator, &emitted, wt);
            }
        }
        return emitted.toOwnedSlice(allocator);
    };
    defer root_dir.close(io);

    for (norm_ignored.items) |d| {
        if (isCoveredByAny(d, emitted.items)) continue;
        const dst = root_dir.statFile(io, d, .{ .follow_symlinks = false }) catch continue;
        if (dst.kind != .directory) continue;

        var sub = root_dir.openDir(io, d, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer sub.close(io);

        // Depth 0: direct ignored repository (`<ignored_dir>/.git`).
        if (sub.statFile(io, ".git", .{ .follow_symlinks = false })) |_| {
            try appendUniqueOwned(allocator, &emitted, d);
            continue;
        } else |_| {}

        // Depth 1: inspect direct children only (never recurse into grandchildren).
        var child_git_paths: std.ArrayList([]u8) = .empty;
        defer {
            for (child_git_paths.items) |p| allocator.free(p);
            child_git_paths.deinit(allocator);
        }
        var has_non_git_entry = false;

        var it = sub.iterate();
        while (it.next(io) catch null) |entry| {
            if (std.mem.eql(u8, entry.name, ".DS_Store")) continue;
            const is_dir = switch (entry.kind) {
                .directory => true,
                .unknown => blk: {
                    const cst = sub.statFile(io, entry.name, .{ .follow_symlinks = false }) catch break :blk false;
                    break :blk cst.kind == .directory;
                },
                else => false,
            };
            if (!is_dir) {
                has_non_git_entry = true;
                continue;
            }

            const child_rel = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ d, entry.name });
            defer allocator.free(child_rel);

            var has_dot_git = false;
            if (sub.openDir(io, entry.name, .{ .iterate = false, .follow_symlinks = false })) |child_dir_val| {
                var child_dir = child_dir_val;
                defer child_dir.close(io);
                if (child_dir.statFile(io, ".git", .{ .follow_symlinks = false })) |_| {
                    has_dot_git = true;
                } else |_| {}
            } else |_| {}

            var is_exact_reg_wt = false;
            for (registered_wt_paths.items) |wt| {
                if (std.mem.eql(u8, wt, child_rel)) {
                    is_exact_reg_wt = true;
                    break;
                }
            }

            if (has_dot_git or is_exact_reg_wt) {
                try appendUniqueOwned(allocator, &child_git_paths, child_rel);
            } else {
                has_non_git_entry = true;
            }
        }

        if (child_git_paths.items.len > 0 and !has_non_git_entry) {
            try appendUniqueOwned(allocator, &emitted, d);
        } else {
            for (child_git_paths.items) |cg| {
                try appendUniqueOwned(allocator, &emitted, cg);
            }
        }
    }

    // Include any deeper registered linked worktree not already covered by emitted paths.
    for (registered_wt_paths.items) |wt| {
        if (!isCoveredByAny(wt, emitted.items)) {
            try appendUniqueOwned(allocator, &emitted, wt);
        }
    }

    return emitted.toOwnedSlice(allocator);
}
