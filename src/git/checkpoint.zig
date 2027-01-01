//! Two-tier read-only workspace state digest / tree SHA / diff inspection and mutating
//! checkpoint creation (DESIGN.md §5.4).
//!
//! Architecture:
//! - **Fast tier**: `index_reader.collectWorkspaceDelta` (`DIRC` v2/v3 + `TREE` reader, parallel
//!   worktree scan, non-excluded untracked directory expansion, batch `check-ignore`).
//! - **Fallback tier**: Git plumbing (`TempIndex` + `runGitAddAll` / `git diff` / `ls-files`).
//! - **Uniform `ephemeral_excludes` law**: `ephemeral_excludes` applies strictly to untracked
//!   candidates everywhere — never to tracked index entries — so `computeFastStateDigest`,
//!   `currentWorkTreeSha`, `isWorkTreeCleanAgainst`, `diffWorkspace`, and `snap` NEVER disagree.

const builtin = @import("builtin");
const std = @import("std");
const core = @import("core");
const index_reader = @import("index_reader.zig");
const refs = @import("refs.zig");
const runner = @import("runner.zig");
const worktree_fd = @import("worktree_fd.zig");

const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const pm = core.policy_match;

const max_argv_path_bytes: usize = 64 * 1024;
const max_dirty_content_hash_bytes: u64 = 4 * 1024 * 1024;
const gc_retry_delays_ms: []const u64 = &.{ 30, 60, 90, 120, 150, 180, 210, 240 };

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

fn resolveCommitTree(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    commit_sha: [40]u8,
    base_environ: ?*const std.process.Environ.Map,
) ![40]u8 {
    if (index_reader.resolveCommitTreeShaFast(allocator, io, git_dir, commit_sha)) |fast_sha| {
        return fast_sha;
    }
    return runner.resolveTreeSha(allocator, io, git_dir, commit_sha, base_environ);
}

fn computeRegularFileSha256(io: Io, rd: Io.Dir, rel_path: []const u8) ?[32]u8 {
    var ph = worktree_fd.openParentDirNoFollow(io, rd, rel_path) catch return null;
    defer ph.deinit(io);
    const f = ph.dir.openFile(io, ph.leaf, .{ .mode = .read_only, .follow_symlinks = false, .allow_directory = false }) catch return null;
    defer f.close(io);
    var h = Sha256.init(.{});
    var rbuf: [8192]u8 = undefined;
    var chunk: [8192]u8 = undefined;
    var fr = f.reader(io, &rbuf);
    var total: u64 = 0;
    while (true) {
        const n = fr.interface.readSliceShort(&chunk) catch return null;
        if (n == 0) break;
        total += n;
        if (total > max_dirty_content_hash_bytes) return null;
        h.update(chunk[0..n]);
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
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
        if (st.kind == .file and st.size <= max_dirty_content_hash_bytes) {
            if (computeRegularFileSha256(io, rd, item.rel_path)) |csha| {
                hasher.update(&meta);
                hasher.update(&csha);
                return;
            }
        }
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
    if (items.len == 0) {
        return .{
            .state_digest = cursor_tree_sha,
            .cursor_tree_sha = cursor_tree_sha,
            .changed_since_cursor = 0,
            .is_clean_at_cursor = true,
        };
    }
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
    return .{
        .state_digest = out,
        .cursor_tree_sha = cursor_tree_sha,
        .changed_since_cursor = @intCast(@min(unique_count, std.math.maxInt(u32))),
        .is_clean_at_cursor = false,
    };
}

fn rawUntrackedHasGitattributes(raw_ls: []const u8) bool {
    var it = std.mem.splitScalar(u8, raw_ls, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        const leaf = if (std.mem.lastIndexOfScalar(u8, rec, '/')) |idx| rec[idx + 1 ..] else rec;
        if (std.ascii.eqlIgnoreCase(leaf, ".gitattributes")) return true;
    }
    return false;
}

/// Verifies whether a stat-dirty `M` entry (`old_mode == new_mode` and `new_sha == zero_sha`)
/// reported by `git -c diff.autoRefreshIndex=false diff --raw` actually matches `old_sha` on disk
/// without writing any temp index files or `.git/objects` loose objects.
fn isStatDirtyEntryActuallyClean(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    cursor_sha: [40]u8,
    root_dir: ?Io.Dir,
    has_gitattributes: bool,
    rel_path: []const u8,
    old_mode: []const u8,
    old_sha: [40]u8,
) !bool {
    if (std.mem.eql(u8, old_mode, "120000")) {
        const rd = root_dir orelse return false;
        const st = worktree_fd.statRelAtRootNoFollow(io, rd, rel_path) orelse return false;
        if (st.kind != .sym_link) return false;
        var ph = worktree_fd.openParentDirNoFollow(io, rd, rel_path) catch return false;
        defer ph.deinit(io);
        var link_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = ph.dir.readLink(io, ph.leaf, &link_buf) catch return false;
        const blob_hex = std.fmt.bytesToHex(index_reader.computeGitBlobSha1(link_buf[0..n]), .lower);
        return std.mem.eql(u8, &blob_hex, &old_sha);
    }

    const want_exec = std.mem.eql(u8, old_mode, "100755");
    if (!want_exec and !std.mem.eql(u8, old_mode, "100644")) return false;

    if (root_dir) |rd| {
        const st = worktree_fd.statRelAtRootNoFollow(io, rd, rel_path) orelse return false;
        if (st.kind != .file) return false;
        if (comptime builtin.os.tag != .windows) {
            const is_exec = (st.permissions.toMode() & 0o100) != 0;
            if (is_exec != want_exec) return false;
        }
        if (!has_gitattributes and st.size <= index_reader.max_racy_hash_bytes) {
            var ph = worktree_fd.openParentDirNoFollow(io, rd, rel_path) catch return false;
            defer ph.deinit(io);
            const bytes = ph.dir.readFileAlloc(io, ph.leaf, allocator, .limited(@intCast(index_reader.max_racy_hash_bytes))) catch return false;
            defer allocator.free(bytes);
            const blob_hex = std.fmt.bytesToHex(index_reader.computeGitBlobSha1(bytes), .lower);
            return std.mem.eql(u8, &blob_hex, &old_sha);
        }
    }

    var diff_one = try runner.runExtGitLiteral(
        allocator,
        io,
        env,
        &.{ "--no-optional-locks", "-c", "diff.autoRefreshIndex=false", "diff", "--no-color", "--no-ext-diff", &cursor_sha, "--", rel_path },
        true,
    );
    defer diff_one.deinit(allocator);
    return diff_one.exit_code == 0 and diff_one.stdout.len == 0;
}

/// Computes a ~2ms read-only workspace state digest with zero `.git/objects` writes and zero temp indexes.
pub fn computeFastStateDigest(allocator: std.mem.Allocator, io: Io, env: runner.GitEnv, cursor_commit_sha: []const u8) !FastStateDigest {
    return computeFastStateDigestMode(allocator, io, env, cursor_commit_sha, true);
}

pub fn computeFastStateDigestMode(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    cursor_commit_sha: []const u8,
    allow_fast: bool,
) !FastStateDigest {
    const cursor_sha = runner.parseShaHex(cursor_commit_sha) orelse return error.InvalidSha;
    const cursor_tree_sha = try resolveCommitTree(allocator, io, env.git_dir, cursor_sha, env.base_environ);
    var root_dir = Io.Dir.cwd().openDir(io, env.work_tree, .{ .iterate = true, .follow_symlinks = false }) catch null;
    defer if (root_dir) |*rd| rd.close(io);

    if (allow_fast) {
        switch (try index_reader.collectWorkspaceDelta(allocator, io, env, cursor_tree_sha)) {
            .ok => |delta_val| {
                var delta = delta_val;
                defer delta.deinit(allocator);

                var changes: std.ArrayList(DigestChange) = .empty;
                defer changes.deinit(allocator);
                for (delta.dirty_tracked) |d| {
                    const rel = delta.parsed.entries[d.entry_idx].path;
                    try changes.append(allocator, .{ .rel_path = rel, .tag = if (d.kind == .deleted) 'D' else 'M' });
                }
                for (delta.added_untracked) |up| {
                    try changes.append(allocator, .{ .rel_path = up, .tag = 'U' });
                }
                return digestFromCanonicalChanges(io, root_dir, cursor_tree_sha, changes.items);
            },
            .root_tree_mismatch, .fallback => {},
        }
    }

    var diff_res = try runner.runExtGit(
        allocator,
        io,
        env,
        &.{ "--no-optional-locks", "-c", "diff.autoRefreshIndex=false", "diff", "--no-renames", "--no-color", "--no-ext-diff", "--raw", "--abbrev=40", "-z", &cursor_sha, "--" },
        true,
    );
    defer diff_res.deinit(allocator);
    if (diff_res.exit_code != 0) return error.GitFailed;

    var ls_res = try runner.listUntrackedWithEphemeralPathspecs(allocator, io, env, true);
    defer ls_res.deinit(allocator);
    if (ls_res.exit_code != 0) return error.GitFailed;

    var has_gitattrs_opt: ?bool = null;
    var changes: std.ArrayList(DigestChange) = .empty;
    defer changes.deinit(allocator);

    var dit = std.mem.splitScalar(u8, diff_res.stdout, 0);
    while (dit.next()) |hdr| {
        if (hdr.len == 0) continue;
        const rel = dit.next() orelse break;
        const trimmed_hdr = std.mem.trimStart(u8, hdr, ":");
        const last_sp = std.mem.lastIndexOfScalar(u8, trimmed_hdr, ' ') orelse continue;
        const status = trimmed_hdr[last_sp + 1 ..];
        if (status.len == 0) continue;
        const code0 = status[0];
        const target_rel = if (code0 == 'R' or code0 == 'C') (dit.next() orelse rel) else rel;

        if (code0 == 'M' and std.mem.startsWith(u8, hdr, ":") and !std.mem.startsWith(u8, hdr, "::")) {
            var sp_it = std.mem.splitScalar(u8, trimmed_hdr[0..last_sp], ' ');
            const old_mode = sp_it.next() orelse "";
            const new_mode = sp_it.next() orelse "";
            const old_sha_s = sp_it.next() orelse "";
            const new_sha_s = sp_it.next() orelse "";
            if (std.mem.eql(u8, old_mode, new_mode)) {
                if (runner.parseShaHex(old_sha_s)) |old_sha| {
                    if (runner.parseShaHex(new_sha_s)) |new_sha| {
                        if (runner.isZeroSha(new_sha)) {
                            const has_gitattrs = has_gitattrs_opt orelse blk: {
                                const idx_scan = index_reader.inspectIndexFile(allocator, io, env.index_file);
                                const v = idx_scan.has_gitattributes or
                                    rawUntrackedHasGitattributes(ls_res.stdout) or
                                    index_reader.hasNonEmptyAttributesFile(allocator, io, env.git_dir);
                                has_gitattrs_opt = v;
                                break :blk v;
                            };
                            if (try isStatDirtyEntryActuallyClean(allocator, io, env, cursor_sha, root_dir, has_gitattrs, target_rel, old_mode, old_sha)) {
                                continue;
                            }
                        }
                    }
                }
            }
        }

        const tag: u8 = if (code0 == 'D') 'D' else if (code0 == 'A') 'U' else 'M';
        try changes.append(allocator, .{ .rel_path = target_rel, .tag = tag });
    }

    var uit = std.mem.splitScalar(u8, ls_res.stdout, 0);
    while (uit.next()) |raw_u| {
        if (raw_u.len == 0) continue;
        if (pm.matchesAnyPattern(raw_u, env.ephemeral_excludes)) continue;
        const norm = pm.normalizeRelPath(raw_u);
        if (norm.len == 0) continue;
        if (pm.sliceHasNonAscii(norm)) {
            if (root_dir) |rd| {
                if (!runner.pathExistsExactInReaddir(io, rd, norm)) {
                    // Check if phantom APFS precomposeUnicode alias of a tracked file.
                    if (!try runner.hasNonEphemeralUntracked(allocator, io, env, raw_u)) continue;
                }
            }
        }
        try changes.append(allocator, .{ .rel_path = norm, .tag = 'U' });
    }

    return digestFromCanonicalChanges(io, root_dir, cursor_tree_sha, changes.items);
}

/// Computes the current workspace tree SHA without mutating `env.index_file`.
pub fn currentWorkTreeSha(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
) ![40]u8 {
    switch (try index_reader.collectWorkspaceDelta(allocator, io, env, null)) {
        .ok => |delta_val| {
            var delta = delta_val;
            defer delta.deinit(allocator);
            if (delta.isClean()) return delta.root_tree_sha;
        },
        .root_tree_mismatch, .fallback => {},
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

fn collectDirtyPathsBounded(
    allocator: std.mem.Allocator,
    parsed: *const index_reader.ParsedIndex,
    dirty: []const index_reader.DirtyEntry,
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

/// Genuinely read-only cleanliness check against `target_sha` (zero temp index copies,
/// zero `git add`, zero `git write-tree`, zero `.git/objects/` writes).
pub fn isWorkTreeCleanAgainst(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    target_sha: []const u8,
) !bool {
    const digest = computeFastStateDigest(allocator, io, env, target_sha) catch |err| switch (err) {
        error.GitFailed => {
            const idx_scan = index_reader.inspectIndexFile(allocator, io, env.index_file);
            if (!idx_scan.exists or !idx_scan.parsed_ok or idx_scan.has_unmerged) return false;
            return err;
        },
        else => return err,
    };
    if (!digest.is_clean_at_cursor) return false;
    const idx_scan = index_reader.inspectIndexFile(allocator, io, env.index_file);
    return idx_scan.exists and idx_scan.parsed_ok and !idx_scan.has_unmerged;
}

fn parseUintPrefix(s: []const u8, expected_a: []const u8, expected_b: []const u8) ?u64 {
    const sp = std.mem.indexOfScalar(u8, s, ' ') orelse return null;
    const num_str = s[0..sp];
    const rest = s[sp + 1 ..];
    if (!std.mem.eql(u8, rest, expected_a) and !std.mem.eql(u8, rest, expected_b)) return null;
    return std.fmt.parseInt(u64, num_str, 10) catch null;
}

/// Parses the trailing summary line of `git diff --stat` (with `LC_ALL=C`).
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
        if (path_str.len == 0) {
            const old_end = std.mem.indexOfScalarPos(u8, raw, i, 0) orelse raw.len;
            const new_start = @min(old_end + 1, raw.len);
            const new_end = std.mem.indexOfScalarPos(u8, raw, new_start, 0) orelse raw.len;
            i = @min(new_end + 1, raw.len);
        }
    }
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
    ctx.result = (if (ctx.literal_pathspecs)
        runner.runExtGitLiteral(ctx.allocator, ctx.io, ctx.env, ctx.args, true)
    else
        runner.runExtGit(ctx.allocator, ctx.io, ctx.env, ctx.args, true)) catch |err| {
        ctx.err = err;
        return;
    };
}

fn runScopedDiff(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    sha: [40]u8,
    cached: bool,
    stat_only: bool,
    paths: []const []const u8,
) !?DiffResult {
    if (stat_only) {
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(allocator);
        try args.ensureTotalCapacity(allocator, 9 + paths.len);
        if (cached) {
            args.appendSliceAssumeCapacity(&.{ "diff", "--no-color", "--no-ext-diff", "--cached", "--stat", &sha, "--" });
        } else {
            args.appendSliceAssumeCapacity(&.{ "-c", "diff.autoRefreshIndex=false", "diff", "--no-color", "--no-ext-diff", "--stat", &sha, "--" });
        }
        args.appendSliceAssumeCapacity(paths);

        var diff_res = try runner.runExtGitLiteral(allocator, io, env, args.items, true);
        defer diff_res.deinit(allocator);
        if (diff_res.exit_code != 0) return error.GitFailed;
        const summary = parseDiffStatSummary(diff_res.stdout) orelse return null;
        return .{ .summary = summary, .patch = try allocator.dupe(u8, diff_res.stdout), .tier = .index_fast_dirty };
    }

    var num_args: std.ArrayList([]const u8) = .empty;
    defer num_args.deinit(allocator);
    try num_args.ensureTotalCapacity(allocator, 10 + paths.len);
    if (cached) {
        num_args.appendSliceAssumeCapacity(&.{ "diff", "--no-color", "--no-ext-diff", "--cached", "--numstat", "-z", &sha, "--" });
    } else {
        num_args.appendSliceAssumeCapacity(&.{ "-c", "diff.autoRefreshIndex=false", "diff", "--no-color", "--no-ext-diff", "--numstat", "-z", &sha, "--" });
    }
    num_args.appendSliceAssumeCapacity(paths);

    var patch_args: std.ArrayList([]const u8) = .empty;
    defer patch_args.deinit(allocator);
    try patch_args.ensureTotalCapacity(allocator, 8 + paths.len);
    if (cached) {
        patch_args.appendSliceAssumeCapacity(&.{ "diff", "--no-color", "--no-ext-diff", "--cached", &sha, "--" });
    } else {
        patch_args.appendSliceAssumeCapacity(&.{ "-c", "diff.autoRefreshIndex=false", "diff", "--no-color", "--no-ext-diff", &sha, "--" });
    }
    patch_args.appendSliceAssumeCapacity(paths);

    var num_ctx: GitCmdCtx = .{ .allocator = allocator, .io = io, .env = env, .args = num_args.items, .literal_pathspecs = true };
    var patch_ctx: GitCmdCtx = .{ .allocator = allocator, .io = io, .env = env, .args = patch_args.items, .literal_pathspecs = true };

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

    if (num_ctx.err) |e| return e;
    if (patch_ctx.err) |e| return e;
    const num_res = num_ctx.result orelse return error.GitFailed;
    const patch_res = patch_ctx.result orelse return error.GitFailed;
    if (num_res.exit_code != 0 or patch_res.exit_code != 0) return error.GitFailed;

    var summary: DiffSummary = .{ .has_unmerged = false };
    parseNumstatZ(num_res.stdout, &summary);
    const patch = if (summary.files_changed == 0 or patch_res.stdout.len == 0) blk: {
        if (patch_res.stdout.len == 0) summary = .{ .has_unmerged = false };
        break :blk try allocator.dupe(u8, "");
    } else try allocator.dupe(u8, patch_res.stdout);
    return .{ .summary = summary, .patch = patch, .tier = .index_fast_dirty };
}

fn buildDeltaStdin(allocator: std.mem.Allocator, delta: *const index_reader.WorkspaceDelta) !std.ArrayList(u8) {
    var stdin_buf: std.ArrayList(u8) = .empty;
    errdefer stdin_buf.deinit(allocator);
    for (delta.dirty_tracked) |d| {
        try stdin_buf.appendSlice(allocator, delta.parsed.entries[d.entry_idx].path);
        try stdin_buf.append(allocator, 0);
    }
    for (delta.added_untracked) |p| {
        try stdin_buf.appendSlice(allocator, p);
        try stdin_buf.append(allocator, 0);
    }
    return stdin_buf;
}

/// Diffs the full workspace (including newly added untracked non-ignored files) against `against_sha`
/// using the 2-tier `WorkspaceDelta` -> `TempIndex` + `git add -A` boundary.
pub fn diffWorkspace(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    against_sha: []const u8,
    stat_only: bool,
) !DiffResult {
    const sha = runner.parseShaHex(against_sha) orelse return error.InvalidSha;
    const against_tree = try resolveCommitTree(allocator, io, env.git_dir, sha, env.base_environ);

    switch (try index_reader.collectWorkspaceDelta(allocator, io, env, against_tree)) {
        .ok => |delta_val| {
            var delta = delta_val;
            defer delta.deinit(allocator);

            if (delta.isClean()) {
                return .{ .summary = .{}, .patch = try allocator.dupe(u8, ""), .tier = .index_fast_clean };
            }

            if (delta.added_untracked.len == 0) {
                if (try collectDirtyPathsBounded(allocator, &delta.parsed, delta.dirty_tracked)) |dirty_paths| {
                    defer allocator.free(dirty_paths);
                    if (try runScopedDiff(allocator, io, env, sha, false, stat_only, dirty_paths)) |fast_res| {
                        return fast_res;
                    }
                }
            } else if (delta.dirty_tracked.len + delta.added_untracked.len <= index_reader.max_fast_dirty) {
                var all_paths: std.ArrayList([]const u8) = .empty;
                defer all_paths.deinit(allocator);
                var total_bytes: usize = 0;
                var bounded = true;
                for (delta.dirty_tracked) |d| {
                    const p = delta.parsed.entries[d.entry_idx].path;
                    total_bytes += p.len + 1;
                    if (total_bytes > max_argv_path_bytes) {
                        bounded = false;
                        break;
                    }
                    try all_paths.append(allocator, p);
                }
                if (bounded) {
                    for (delta.added_untracked) |p| {
                        total_bytes += p.len + 1;
                        if (total_bytes > max_argv_path_bytes) {
                            bounded = false;
                            break;
                        }
                        try all_paths.append(allocator, p);
                    }
                }
                if (bounded) {
                    var tmp = try runner.createTempIndexCopy(allocator, io, env);
                    defer tmp.deinit(allocator, io);
                    var ui_stdin = try buildDeltaStdin(allocator, &delta);
                    defer ui_stdin.deinit(allocator);
                    var ui_res = runner.runExtGitWithStdin(
                        allocator,
                        io,
                        tmp.env,
                        &.{ "update-index", "--add", "--remove", "-z", "--stdin" },
                        ui_stdin.items,
                        false,
                    ) catch null;
                    if (ui_res) |*r| {
                        const ok = r.exit_code == 0;
                        r.deinit(allocator);
                        if (ok) {
                            if (tmp.env.check_stat_minimal) runner.clampFileMtimeWholeSecond(io, tmp.path);
                            if (try runScopedDiff(allocator, io, tmp.env, sha, true, stat_only, all_paths.items)) |fast_res| {
                                return fast_res;
                            }
                        }
                    }
                }
            }
        },
        .root_tree_mismatch, .fallback => {},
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

    var has_unmerged = false;
    {
        var u_res = try runner.runExtGit(allocator, io, tmp.env, &.{ "ls-files", "-u", "-z" }, true);
        defer u_res.deinit(allocator);
        if (u_res.exit_code == 0 and u_res.stdout.len > 0) has_unmerged = true;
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

    return .{ .summary = summary, .patch = patch, .tier = .slow_fallback };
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
        return .{ .summary = summary, .patch = try allocator.dupe(u8, res.stdout), .tier = .index_fast_dirty };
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
        return .{ .summary = summary, .patch = try allocator.dupe(u8, ""), .tier = .index_fast_clean };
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
    return .{ .summary = summary, .patch = p_res.stdout, .tier = .index_fast_dirty };
}

/// Four-quadrant zero-index-mutation diff (`snap..snap`, `snap..tree`, `tree..snap`, `tree..tree`).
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
            .snapshot => |right_sha| return diffSnapshots(allocator, io, git_dir, left_sha, right_sha, stat_only, base_environ),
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
                    const right_tree_sha = try resolveCommitTree(allocator, io, git_dir, right_sha, base_environ);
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
    var dt_thread: ?std.Thread = std.Thread.spawn(.{}, diffTreeCountThread, .{&dt_ctx}) catch null;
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

    if (dt_thread) |t| {
        t.join();
        dt_thread = null;
    } else {
        diffTreeCountThread(&dt_ctx);
    }
    if (dt_ctx.err) |e| return e;

    if (target.pin_ref) |pin_ref| {
        const pin_sha = target.pin_sha orelse return error.InvalidSha;
        runner.updateRefCas(allocator, io, env.git_dir, pin_ref, pin_sha, runner.zero_sha, env.base_environ) catch |err| switch (err) {
            error.CasMismatch => {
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
        .files_changed = dt_ctx.files_changed,
        .tier = tier,
    };
}

/// Captures a workspace checkpoint commit and creates hidden ref `refs/metafs/nodes/<node_id>/ckpt-<seq>`.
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

/// Captures a workspace checkpoint commit using the 2-tier `WorkspaceDelta` (`tier0_clean` /
/// `tier2_incremental`) -> `runGitAddAll` (`tier3_slow_fallback`) architecture and publishes via CAS.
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
    const parent_tree_sha = try resolveCommitTree(allocator, io, env.git_dir, parent_sha, env.base_environ);

    switch (try index_reader.collectWorkspaceDelta(allocator, io, env, parent_tree_sha)) {
        .root_tree_mismatch => {
            return retryCheckpointAfterObjectPruned(allocator, io, env, node_id, target, parent_sha, message, true);
        },
        .ok => |delta_val| {
            var delta = delta_val;
            defer delta.deinit(allocator);

            const git_ref = try allocator.dupe(u8, target.git_ref);
            errdefer allocator.free(git_ref);

            if (delta.isClean()) {
                return .{
                    .commit_sha = parent_sha,
                    .tree_sha = parent_tree_sha,
                    .git_ref = git_ref,
                    .unchanged = true,
                    .files_changed = 0,
                    .tier = .tier0_clean,
                };
            }

            if (delta.dirty_tracked.len + delta.added_untracked.len <= index_reader.max_fast_dirty) {
                var ui_stdin = try buildDeltaStdin(allocator, &delta);
                defer ui_stdin.deinit(allocator);

                var ui_res = runner.runExtGitWithStdin(
                    allocator,
                    io,
                    env,
                    &.{ "update-index", "--add", "--remove", "-z", "--stdin" },
                    ui_stdin.items,
                    false,
                ) catch null;
                var ui_ok = false;
                if (ui_res) |*r| {
                    ui_ok = r.exit_code == 0;
                    r.deinit(allocator);
                }
                if (ui_ok) {
                    var wt_res = try runner.runExtGit(allocator, io, env, &.{"write-tree"}, false);
                    defer wt_res.deinit(allocator);
                    if (wt_res.exit_code != 0) {
                        return if (runner.isObjectPrunedStderr(wt_res.stderr)) error.ObjectPruned else error.GitFailed;
                    }
                    if (env.check_stat_minimal) runner.clampFileMtimeWholeSecond(io, env.index_file);
                    const tree_sha = runner.parseShaHex(wt_res.stdout) orelse return error.InvalidSha;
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
                        .tier2_incremental,
                        message,
                    );
                }
            }
            allocator.free(git_ref);
        },
        .fallback => {},
    }

    const git_ref = try allocator.dupe(u8, target.git_ref);
    errdefer allocator.free(git_ref);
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
    const parent_tree_sha = try resolveCommitTree(allocator, io, env.git_dir, parent_sha, env.base_environ);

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
        if (env.check_stat_minimal) runner.clampFileMtimeWholeSecond(io, env.index_file);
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
        .tier3_slow_fallback,
        message,
    );
}
