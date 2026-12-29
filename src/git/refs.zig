//! MetaFS v2 `refs/metafs/*` root management, commit trailer parsing/formatting,
//! revision resolution, reachability verification, and Git-SoT cache rebuild walker
//! (RFC_V2_DOMAIN_MODEL.md §1.1, §2.5–2.6, §5.2.1).
//! Pure Zig 0.16.0 with zero libc dependency so Linux musl stays pure.

const std = @import("std");
const core = @import("core");
const runner = @import("runner.zig");
const base = @import("base.zig");
const Io = std.Io;

const ref_scan_retry_delays_ms: []const u64 = &.{ 10, 20, 40, 60, 80, 120, 160, 200 };
const max_batch_object_bytes: usize = 16 * 1024 * 1024;

const PackedRefsToken = struct {
    exists: bool,
    lock_exists: bool,
    inode: Io.File.INode,
    size: u64,
    mtime_ns: i96,

    fn captureBefore(io: Io, packed_refs_path: []const u8, packed_refs_lock_path: []const u8) PackedRefsToken {
        const st_opt = Io.Dir.cwd().statFile(io, packed_refs_path, .{ .follow_symlinks = false }) catch null;
        const lock_exists = runner.pathExistsNoFollow(io, packed_refs_lock_path);
        const st = st_opt orelse return .{
            .exists = false,
            .lock_exists = lock_exists,
            .inode = 0,
            .size = 0,
            .mtime_ns = 0,
        };
        return .{
            .exists = true,
            .lock_exists = lock_exists,
            .inode = st.inode,
            .size = st.size,
            .mtime_ns = st.mtime.toNanoseconds(),
        };
    }

    fn captureAfter(io: Io, packed_refs_path: []const u8, packed_refs_lock_path: []const u8) PackedRefsToken {
        const lock_exists = runner.pathExistsNoFollow(io, packed_refs_lock_path);
        const st = Io.Dir.cwd().statFile(io, packed_refs_path, .{ .follow_symlinks = false }) catch return .{
            .exists = false,
            .lock_exists = lock_exists,
            .inode = 0,
            .size = 0,
            .mtime_ns = 0,
        };
        return .{
            .exists = true,
            .lock_exists = lock_exists,
            .inode = st.inode,
            .size = st.size,
            .mtime_ns = st.mtime.toNanoseconds(),
        };
    }

    fn isStable(before: PackedRefsToken, after: PackedRefsToken) bool {
        return !before.lock_exists and
            !after.lock_exists and
            before.exists == after.exists and
            before.inode == after.inode and
            before.size == after.size and
            before.mtime_ns == after.mtime_ns;
    }
};

// ---------------------------------------------------------------------------
// Ref formatters
// ---------------------------------------------------------------------------

pub fn formatBaseRef(
    allocator: std.mem.Allocator,
    node_id: []const u8,
) std.mem.Allocator.Error![]u8 {
    return runner.formatHiddenBaseRef(allocator, node_id);
}

pub fn formatHeadRef(
    allocator: std.mem.Allocator,
    node_id: []const u8,
) std.mem.Allocator.Error![]u8 {
    return runner.formatHiddenHeadRef(allocator, node_id);
}

/// Internal divergence root (renamed from v1 `pin-<seq>`).
pub fn formatBranchRef(
    allocator: std.mem.Allocator,
    node_id: []const u8,
    seq: u64,
) std.mem.Allocator.Error![]u8 {
    return runner.formatBranchRef(allocator, node_id, seq);
}

pub fn formatCursorRef(
    allocator: std.mem.Allocator,
    node_id: []const u8,
) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "refs/metafs/nodes/{s}/cursor", .{node_id});
}

pub fn formatCursorNextRef(
    allocator: std.mem.Allocator,
    node_id: []const u8,
) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "refs/metafs/nodes/{s}/cursor-next", .{node_id});
}

pub fn formatUserPinRef(
    allocator: std.mem.Allocator,
    pin_name: []const u8,
) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "refs/metafs/pins/{s}", .{pin_name});
}

// ---------------------------------------------------------------------------
// Ref listing / CAS helpers
// ---------------------------------------------------------------------------

pub const RefEntry = struct {
    name: []u8,
    sha: [40]u8,
};

pub fn freeRefEntries(allocator: std.mem.Allocator, entries: []RefEntry) void {
    for (entries) |entry| allocator.free(entry.name);
    if (entries.len > 0) allocator.free(entries);
}

fn validateMetafsPrefix(prefix: []const u8) !void {
    if (!std.mem.startsWith(u8, prefix, "refs/metafs/")) return error.InvalidRef;
    try runner.validateRefArg(prefix);
}

/// Lists all refs under `prefix_opt` (default `"refs/metafs/"`).
/// Rejects any prefix not starting with `"refs/metafs/"`.
pub fn listMetafsRefs(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    prefix_opt: ?[]const u8,
    base_environ: ?*const std.process.Environ.Map,
) ![]RefEntry {
    const prefix = prefix_opt orelse "refs/metafs/";
    try validateMetafsPrefix(prefix);

    const common_git_dir = try base.resolveCommonGitDir(allocator, io, git_dir, base_environ);
    defer allocator.free(common_git_dir);
    const packed_refs_path = try Io.Dir.path.join(allocator, &.{ common_git_dir, "packed-refs" });
    defer allocator.free(packed_refs_path);
    const packed_refs_lock_path = try Io.Dir.path.join(allocator, &.{ common_git_dir, "packed-refs.lock" });
    defer allocator.free(packed_refs_lock_path);

    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const tok_before = PackedRefsToken.captureBefore(io, packed_refs_path, packed_refs_lock_path);
        var res = try runner.runBareGit(
            allocator,
            io,
            git_dir,
            &.{ "for-each-ref", "--format=%(refname) %(objectname)", prefix },
            true,
            base_environ,
        );
        const tok_after = PackedRefsToken.captureAfter(io, packed_refs_path, packed_refs_lock_path);
        if (res.exit_code != 0) {
            res.deinit(allocator);
            return error.GitFailed;
        }
        const stable = PackedRefsToken.isStable(tok_before, tok_after);
        if (!stable and attempt < ref_scan_retry_delays_ms.len) {
            res.deinit(allocator);
            io.sleep(Io.Duration.fromMilliseconds(@intCast(ref_scan_retry_delays_ms[attempt])), .awake) catch {};
            continue;
        }
        defer res.deinit(allocator);

        var out: std.ArrayList(RefEntry) = .empty;
        errdefer {
            for (out.items) |e| allocator.free(e.name);
            out.deinit(allocator);
        }

        var lines = std.mem.splitScalar(u8, res.stdout, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;
            const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return error.GitFailed;
            const name = line[0..sp];
            const sha_raw = line[sp + 1 ..];
            const sha = runner.parseShaHex(sha_raw) orelse return error.InvalidSha;

            const name_dup = try allocator.dupe(u8, name);
            errdefer allocator.free(name_dup);
            try out.append(allocator, .{ .name = name_dup, .sha = sha });
        }

        return out.toOwnedSlice(allocator);
    }
}

/// Reads the exact target SHA of `ref_name` if it exists (no symbolic-ref dereference).
pub fn readRefIfExists(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    ref_name: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) !?[40]u8 {
    try runner.validateRefArg(ref_name);

    const common_git_dir = try base.resolveCommonGitDir(allocator, io, git_dir, base_environ);
    defer allocator.free(common_git_dir);
    const packed_refs_path = try Io.Dir.path.join(allocator, &.{ common_git_dir, "packed-refs" });
    defer allocator.free(packed_refs_path);
    const packed_refs_lock_path = try Io.Dir.path.join(allocator, &.{ common_git_dir, "packed-refs.lock" });
    defer allocator.free(packed_refs_lock_path);

    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const tok_before = PackedRefsToken.captureBefore(io, packed_refs_path, packed_refs_lock_path);
        var res = try runner.runBareGit(
            allocator,
            io,
            git_dir,
            &.{ "for-each-ref", "--format=%(refname) %(objectname)", ref_name },
            true,
            base_environ,
        );
        const tok_after = PackedRefsToken.captureAfter(io, packed_refs_path, packed_refs_lock_path);
        if (res.exit_code != 0) {
            res.deinit(allocator);
            return error.GitFailed;
        }
        const stable = PackedRefsToken.isStable(tok_before, tok_after);
        if (!stable and attempt < ref_scan_retry_delays_ms.len) {
            res.deinit(allocator);
            io.sleep(Io.Duration.fromMilliseconds(@intCast(ref_scan_retry_delays_ms[attempt])), .awake) catch {};
            continue;
        }
        defer res.deinit(allocator);

        var lines = std.mem.splitScalar(u8, res.stdout, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;
            const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return error.GitFailed;
            if (!std.mem.eql(u8, line[0..sp], ref_name)) continue;
            return runner.parseShaHex(line[sp + 1 ..]) orelse return error.InvalidSha;
        }

        if (!stable) {
            var rp = try runner.runBareGit(
                allocator,
                io,
                git_dir,
                &.{ "rev-parse", "--verify", "--quiet", ref_name },
                true,
                base_environ,
            );
            defer rp.deinit(allocator);
            if (rp.exit_code == 0) {
                return runner.parseShaHex(rp.stdout) orelse return error.InvalidSha;
            }
            if (rp.exit_code == 1) return null;
            return error.GitFailed;
        }
        return null;
    }
}

fn checkObjectExists(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    sha: [40]u8,
    suffix: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) !bool {
    var spec_buf: [64]u8 = undefined;
    const spec = std.fmt.bufPrint(&spec_buf, "{s}{s}", .{ sha, suffix }) catch unreachable;

    var res = try runner.runBareGit(
        allocator,
        io,
        git_dir,
        &.{ "cat-file", "-e", spec },
        true,
        base_environ,
    );
    defer res.deinit(allocator);
    return res.exit_code == 0;
}

/// Atomically creates or updates `refs/metafs/pins/<pin_name>` via CAS `update-ref --no-deref`.
/// Validates `pin_name` via `core.address.validatePinName` and verifies `target_sha^{commit}` exists.
pub fn pinRefCas(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    pin_name: []const u8,
    target_sha: [40]u8,
    expected_old_sha: [40]u8,
    base_environ: ?*const std.process.Environ.Map,
) !void {
    core.address.validatePinName(pin_name) catch return error.InvalidRef;
    if (runner.isZeroSha(target_sha)) return error.InvalidSha;
    if (!try checkObjectExists(allocator, io, git_dir, target_sha, "^{commit}", base_environ)) {
        return error.SnapshotNotFound;
    }

    const pin_ref = try formatUserPinRef(allocator, pin_name);
    defer allocator.free(pin_ref);
    try runner.updateRefCas(allocator, io, git_dir, pin_ref, target_sha, expected_old_sha, base_environ);
}

/// Atomically deletes `refs/metafs/pins/<pin_name>` via CAS `update-ref --no-deref -d`.
pub fn unpinRefCas(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    pin_name: []const u8,
    expected_old_sha: [40]u8,
    base_environ: ?*const std.process.Environ.Map,
) !void {
    core.address.validatePinName(pin_name) catch return error.InvalidRef;

    const pin_ref = try formatUserPinRef(allocator, pin_name);
    defer allocator.free(pin_ref);
    try runner.deleteRefCas(allocator, io, git_dir, pin_ref, expected_old_sha, base_environ);
}

/// Atomically deletes all refs under `refs/metafs/nodes/<node_id>/` via `git update-ref --stdin`.
/// Returns an empty slice cleanly if no refs exist. On success returns the deleted `(name, old_sha)`
/// entries (caller frees with `freeRefEntries`) for `effects.refs_deleted`.
pub fn deleteNodeRefsAtomic(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    node_id: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) ![]RefEntry {
    try runner.validateNodeId(node_id);

    const prefix = try std.fmt.allocPrint(allocator, "refs/metafs/nodes/{s}/", .{node_id});
    defer allocator.free(prefix);

    var deleted: std.ArrayList(RefEntry) = .empty;
    errdefer {
        for (deleted.items) |e| allocator.free(e.name);
        deleted.deinit(allocator);
    }

    const max_passes: usize = 4;
    var pass: usize = 0;
    while (pass < max_passes) : (pass += 1) {
        const entries = try listMetafsRefs(allocator, io, git_dir, prefix, base_environ);
        var entries_owned = true;
        errdefer if (entries_owned) freeRefEntries(allocator, entries);

        if (entries.len == 0) {
            entries_owned = false;
            freeRefEntries(allocator, entries);
            return deleted.toOwnedSlice(allocator);
        }

        var tx: std.ArrayList(u8) = .empty;
        defer tx.deinit(allocator);
        try tx.appendSlice(allocator, "start\n");
        for (entries) |entry| {
            try tx.print(allocator, "delete {s} {s}\n", .{ entry.name, entry.sha });
        }
        try tx.appendSlice(allocator, "commit\n");

        var cas_retry = false;
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            var res = try runner.runBareGitWithStdin(
                allocator,
                io,
                git_dir,
                &.{
                    "-c",
                    "core.filesRefLockTimeout=400",
                    "-c",
                    "core.packedRefsTimeout=800",
                    "update-ref",
                    "--no-deref",
                    "--stdin",
                },
                tx.items,
                false,
                base_environ,
            );
            defer res.deinit(allocator);

            if (res.exit_code == 0) break;
            switch (runner.classifyRefUpdateFailure(res.stderr)) {
                .cas_mismatch => {
                    cas_retry = true;
                    break;
                },
                .object_pruned => return error.ObjectPruned,
                .transient_lock => {
                    if (attempt >= runner.ref_lock_retry_delays_ms.len) return error.GitFailed;
                    io.sleep(Io.Duration.fromMilliseconds(@intCast(runner.ref_lock_retry_delays_ms[attempt])), .awake) catch {};
                },
                .fatal => return error.GitFailed,
            }
        }

        if (cas_retry) {
            entries_owned = false;
            freeRefEntries(allocator, entries);
            continue;
        }

        try deleted.ensureUnusedCapacity(allocator, entries.len);
        for (entries) |entry| {
            deleted.appendAssumeCapacity(entry);
        }
        entries_owned = false;
        allocator.free(entries);
    }

    return error.CasMismatch;
}

/// Verifies `sha` exists as a commit, its root tree exists, its commit ancestry DAG is readable,
/// and it is reachable from `refs/metafs/*`, `refs/heads/*`, `refs/tags/*`, or host `HEAD`.
pub fn verifyCommitReachableAndClosed(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    sha: [40]u8,
    base_environ: ?*const std.process.Environ.Map,
) !bool {
    if (runner.isZeroSha(sha)) return false;

    if (!try checkObjectExists(allocator, io, git_dir, sha, "^{commit}", base_environ)) return false;
    if (!try checkObjectExists(allocator, io, git_dir, sha, "^{tree}", base_environ)) return false;

    // Confirm commit ancestor DAG is closed (every reachable parent commit is readable).
    {
        var rl_res = try runner.runBareGit(
            allocator,
            io,
            git_dir,
            &.{ "rev-list", "--quiet", &sha },
            true,
            base_environ,
        );
        defer rl_res.deinit(allocator);
        if (rl_res.exit_code != 0) return false;
    }

    // Fast single-spawn reachability check across all MetaFS roots, branches, tags, and remote-tracking refs.
    {
        var fe_res = try runner.runBareGit(
            allocator,
            io,
            git_dir,
            &.{ "for-each-ref", "--contains", &sha, "--format=%(refname)", "refs/metafs", "refs/heads", "refs/tags", "refs/remotes" },
            true,
            base_environ,
        );
        defer fe_res.deinit(allocator);
        if (fe_res.exit_code != 0) return false;
        if (std.mem.trim(u8, fe_res.stdout, " \t\r\n").len > 0) return true;
    }

    // Detached HEAD fallback (unborn HEAD exits 1 cleanly).
    var head_res = try runner.runBareGit(
        allocator,
        io,
        git_dir,
        &.{ "rev-parse", "--verify", "-q", "HEAD" },
        true,
        base_environ,
    );
    defer head_res.deinit(allocator);
    if (head_res.exit_code != 0) return false;
    const head_sha = runner.parseShaHex(head_res.stdout) orelse return false;
    if (std.mem.eql(u8, &head_sha, &sha)) return true;

    var mb_res = try runner.runBareGit(
        allocator,
        io,
        git_dir,
        &.{ "merge-base", "--is-ancestor", &sha, &head_sha },
        true,
        base_environ,
    );
    defer mb_res.deinit(allocator);
    return mb_res.exit_code == 0;
}

/// Resolves a host Git revision expression (`host@<git-rev>`) or `7..40`-char lowercase hex SHA
/// prefix to a canonical 40-hex commit SHA.
/// Rejects empty strings, leading `-`, whitespace/control chars, missing/non-commit objects,
/// and ambiguous short SHAs (`error.AmbiguousSha`).
pub fn resolveGitRev(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    rev: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) ![40]u8 {
    if (rev.len == 0 or rev[0] == '-') return error.InvalidRef;
    for (rev) |ch| {
        if (ch <= 0x20 or ch == 0x7f) return error.InvalidRef;
    }

    const spec = try std.fmt.allocPrint(allocator, "{s}^{{commit}}", .{rev});
    defer allocator.free(spec);

    var res = try runner.runBareGit(
        allocator,
        io,
        git_dir,
        &.{ "rev-parse", "--verify", spec },
        true,
        base_environ,
    );
    defer res.deinit(allocator);

    if (res.exit_code == 0) {
        return runner.parseShaHex(res.stdout) orelse return error.InvalidSha;
    }
    if (std.mem.indexOf(u8, res.stderr, "ambiguous") != null) {
        return error.AmbiguousSha;
    }
    if (std.mem.indexOf(u8, res.stderr, "not a git repository") != null) {
        return error.NotAGitRepo;
    }
    return error.SnapshotNotFound;
}

// ---------------------------------------------------------------------------
// Commit trailer formatting & parsing
// ---------------------------------------------------------------------------

pub const TrailerExtras = struct {
    public_base_sha: ?[40]u8 = null,
    host_dirty: bool = false,
};

/// Formats a commit message with a standard trailing MetaFS Git trailer block.
pub fn formatCommitWithTrailers(
    allocator: std.mem.Allocator,
    message: []const u8,
    node_id: []const u8,
    seq: u64,
    kind: core.SnapshotKind,
    origin_sha: ?[40]u8,
    born_dirty: bool,
) ![]u8 {
    return formatCommitWithTrailersEx(allocator, message, node_id, seq, kind, origin_sha, born_dirty, .{});
}

/// Formats a commit message with MetaFS trailers including optional O(1) inheritance metadata.
pub fn formatCommitWithTrailersEx(
    allocator: std.mem.Allocator,
    message: []const u8,
    node_id: []const u8,
    seq: u64,
    kind: core.SnapshotKind,
    origin_sha: ?[40]u8,
    born_dirty: bool,
    extras: TrailerExtras,
) ![]u8 {
    try runner.validateNodeId(node_id);

    const body = std.mem.trimEnd(u8, message, "\r\n");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (body.len > 0) {
        try out.appendSlice(allocator, body);
        try out.appendSlice(allocator, "\n\n");
    }
    try out.print(allocator, "MetaFS-Node: {s}\nMetaFS-Seq: {d}\nMetaFS-Kind: {s}\n", .{
        node_id,
        seq,
        kind.asString(),
    });
    if (origin_sha) |origin| {
        try out.print(allocator, "MetaFS-Origin: {s}\n", .{origin});
    }
    if (extras.public_base_sha) |pbs| {
        try out.print(allocator, "MetaFS-Public-Base: {s}\n", .{pbs});
    }
    if (extras.host_dirty) {
        try out.appendSlice(allocator, "MetaFS-Host-Dirty: true\n");
    }
    if (born_dirty) {
        try out.appendSlice(allocator, "MetaFS-Born-Dirty: true\n");
    }
    return out.toOwnedSlice(allocator);
}

pub const CommitMeta = struct {
    sha: [40]u8,
    parent_shas: [][40]u8,
    /// Subject/body with MetaFS trailer lines stripped and trailing whitespace trimmed.
    message: []u8,
    /// Author Unix timestamp in milliseconds.
    created_at_ms: i64,
    node_id: ?[]u8 = null,
    seq: ?u64 = null,
    kind: ?[]u8 = null,
    origin_sha: ?[40]u8 = null,
    public_base_sha: ?[40]u8 = null,
    host_dirty: bool = false,
    born_dirty: bool = false,
    /// True if any `MetaFS-Node` trailer line appeared in the trailing trailer block
    /// (even if its value was empty or invalid).
    has_metafs_node_trailer: bool = false,
    trailer_malformed: bool = false,
    malformed_reason: ?[]u8 = null,

    pub fn deinit(self: *CommitMeta, allocator: std.mem.Allocator) void {
        if (self.parent_shas.len > 0) allocator.free(self.parent_shas);
        allocator.free(self.message);
        if (self.node_id) |s| allocator.free(s);
        if (self.kind) |s| allocator.free(s);
        if (self.malformed_reason) |s| allocator.free(s);
        self.* = undefined;
    }
};

fn setMalformed(allocator: std.mem.Allocator, meta: *CommitMeta, reason: []const u8) !void {
    meta.trailer_malformed = true;
    if (meta.malformed_reason == null) {
        meta.malformed_reason = try allocator.dupe(u8, reason);
    }
}

fn isValidTrailerKeyChar(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or
        (ch >= 'A' and ch <= 'Z') or
        (ch >= '0' and ch <= '9') or
        ch == '-';
}

fn isTrailerSyntaxLine(line: []const u8) bool {
    if (std.mem.startsWith(u8, line, "MetaFS-")) return true;
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return false;
    if (colon == 0) return false;
    for (line[0..colon]) |ch| {
        if (!isValidTrailerKeyChar(ch)) return false;
    }
    return true;
}

fn parseStrictUnsigned(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return null;
    }
    return std.fmt.parseUnsigned(u64, s, 10) catch null;
}

fn parseAuthorTimestampMs(author_line: []const u8) i64 {
    const trimmed = std.mem.trimEnd(u8, author_line, " \t\r");
    // Format: `author Name <email> <unix_secs> <tz>`
    const tz_sp = std.mem.lastIndexOfScalar(u8, trimmed, ' ') orelse return 0;
    const before_tz = std.mem.trimEnd(u8, trimmed[0..tz_sp], " \t");
    const ts_sp = std.mem.lastIndexOfScalar(u8, before_tz, ' ') orelse return 0;
    const secs_str = before_tz[ts_sp + 1 ..];
    const secs = std.fmt.parseInt(i64, secs_str, 10) catch return 0;
    return std.math.mul(i64, secs, 1000) catch {
        return if (secs < 0) std.math.minInt(i64) else std.math.maxInt(i64);
    };
}

/// Parses a raw Git commit object body (as emitted by `git cat-file commit <sha>`).
pub fn parseRawCommitObject(
    allocator: std.mem.Allocator,
    sha: [40]u8,
    raw: []const u8,
) !CommitMeta {
    var parent_list: std.ArrayList([40]u8) = .empty;
    errdefer parent_list.deinit(allocator);

    var created_at_ms: i64 = 0;

    const sep_idx = std.mem.indexOf(u8, raw, "\n\n");
    const headers = if (sep_idx) |idx| raw[0..idx] else raw;
    const raw_body = if (sep_idx) |idx| raw[idx + 2 ..] else "";

    var h_lines = std.mem.splitScalar(u8, headers, '\n');
    while (h_lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0 or line[0] == ' ') continue; // skip continuation lines (e.g. gpgsig)
        if (std.mem.startsWith(u8, line, "parent ")) {
            if (runner.parseShaHex(line["parent ".len..])) |p_sha| {
                try parent_list.append(allocator, p_sha);
            }
        } else if (std.mem.startsWith(u8, line, "author ")) {
            created_at_ms = parseAuthorTimestampMs(line);
        }
    }

    var meta: CommitMeta = .{
        .sha = sha,
        .parent_shas = &.{},
        .message = &.{},
        .created_at_ms = created_at_ms,
    };
    errdefer {
        if (meta.node_id) |s| allocator.free(s);
        if (meta.kind) |s| allocator.free(s);
        if (meta.malformed_reason) |s| allocator.free(s);
    }

    const body_trimmed = std.mem.trimEnd(u8, raw_body, "\r\n");

    // Isolate the final paragraph (after the last blank line `\n\n`).
    const para_start: usize = if (std.mem.lastIndexOf(u8, body_trimmed, "\n\n")) |idx| idx + 2 else 0;
    const last_para = body_trimmed[para_start..];

    var para_lines: std.ArrayList([]const u8) = .empty;
    defer para_lines.deinit(allocator);
    if (last_para.len > 0) {
        var it = std.mem.splitScalar(u8, last_para, '\n');
        while (it.next()) |raw_l| {
            try para_lines.append(allocator, std.mem.trimEnd(u8, raw_l, "\r"));
        }
    }

    // Walk backward across contiguous trailer-shaped lines in the final paragraph.
    var trailer_start: usize = para_lines.items.len;
    while (trailer_start > 0) {
        const line = para_lines.items[trailer_start - 1];
        if (!isTrailerSyntaxLine(line)) break;
        trailer_start -= 1;
    }

    var seen_node = false;
    var seen_seq = false;
    var seen_kind = false;
    var seen_origin = false;
    var seen_public_base = false;
    var seen_host_dirty = false;
    var seen_born_dirty = false;

    var msg_out: std.ArrayList(u8) = .empty;
    errdefer msg_out.deinit(allocator);

    // Preserve everything before the trailer block, plus any non-MetaFS trailers.
    if (para_start > 0) {
        try msg_out.appendSlice(allocator, body_trimmed[0..para_start]);
    }
    for (para_lines.items[0..trailer_start], 0..) |line, idx| {
        if (idx > 0) try msg_out.append(allocator, '\n');
        try msg_out.appendSlice(allocator, line);
    }
    var kept_any_in_last_para = trailer_start > 0;

    for (para_lines.items[trailer_start..]) |line| {
        const is_metafs = std.mem.startsWith(u8, line, "MetaFS-");
        if (!is_metafs) {
            if (kept_any_in_last_para) try msg_out.append(allocator, '\n');
            try msg_out.appendSlice(allocator, line);
            kept_any_in_last_para = true;
            continue;
        }

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse {
            if (std.mem.startsWith(u8, line, "MetaFS-Node")) {
                meta.has_metafs_node_trailer = true;
            }
            try setMalformed(allocator, &meta, "malformed MetaFS trailer line");
            continue;
        };
        const key = line[0..colon];
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t\r");

        if (std.mem.eql(u8, key, "MetaFS-Node")) {
            meta.has_metafs_node_trailer = true;
            if (seen_node) {
                try setMalformed(allocator, &meta, "duplicate MetaFS-Node trailer");
                continue;
            }
            seen_node = true;
            if (runner.validateNodeId(val)) |_| {
                meta.node_id = try allocator.dupe(u8, val);
            } else |_| {
                try setMalformed(allocator, &meta, "invalid MetaFS-Node value");
            }
        } else if (std.mem.eql(u8, key, "MetaFS-Seq")) {
            if (seen_seq) {
                try setMalformed(allocator, &meta, "duplicate MetaFS-Seq trailer");
                continue;
            }
            seen_seq = true;
            if (parseStrictUnsigned(val)) |parsed_seq| {
                meta.seq = parsed_seq;
            } else {
                try setMalformed(allocator, &meta, "invalid MetaFS-Seq value");
            }
        } else if (std.mem.eql(u8, key, "MetaFS-Kind")) {
            if (seen_kind) {
                try setMalformed(allocator, &meta, "duplicate MetaFS-Kind trailer");
                continue;
            }
            seen_kind = true;
            if (std.mem.eql(u8, val, "base") or std.mem.eql(u8, val, "snap")) {
                meta.kind = try allocator.dupe(u8, val);
            } else {
                try setMalformed(allocator, &meta, "invalid MetaFS-Kind value");
            }
        } else if (std.mem.eql(u8, key, "MetaFS-Origin")) {
            if (seen_origin) {
                try setMalformed(allocator, &meta, "duplicate MetaFS-Origin trailer");
                continue;
            }
            seen_origin = true;
            if (runner.parseShaHex(val)) |origin| {
                meta.origin_sha = origin;
            } else {
                try setMalformed(allocator, &meta, "invalid MetaFS-Origin value");
            }
        } else if (std.mem.eql(u8, key, "MetaFS-Public-Base")) {
            if (seen_public_base) {
                try setMalformed(allocator, &meta, "duplicate MetaFS-Public-Base trailer");
                continue;
            }
            seen_public_base = true;
            if (runner.parseShaHex(val)) |pbs| {
                meta.public_base_sha = pbs;
            } else {
                try setMalformed(allocator, &meta, "invalid MetaFS-Public-Base value");
            }
        } else if (std.mem.eql(u8, key, "MetaFS-Host-Dirty")) {
            if (seen_host_dirty) {
                try setMalformed(allocator, &meta, "duplicate MetaFS-Host-Dirty trailer");
                continue;
            }
            seen_host_dirty = true;
            if (std.mem.eql(u8, val, "true")) {
                meta.host_dirty = true;
            } else if (std.mem.eql(u8, val, "false")) {
                meta.host_dirty = false;
            } else {
                try setMalformed(allocator, &meta, "invalid MetaFS-Host-Dirty value");
            }
        } else if (std.mem.eql(u8, key, "MetaFS-Born-Dirty")) {
            if (seen_born_dirty) {
                try setMalformed(allocator, &meta, "duplicate MetaFS-Born-Dirty trailer");
                continue;
            }
            seen_born_dirty = true;
            if (std.mem.eql(u8, val, "true")) {
                meta.born_dirty = true;
            } else if (std.mem.eql(u8, val, "false")) {
                meta.born_dirty = false;
            } else {
                try setMalformed(allocator, &meta, "invalid MetaFS-Born-Dirty value");
            }
        } else {
            // Preserve unknown MetaFS-* headers verbatim in case future versions add keys?
            // Ignore silently without marking malformed.
        }
    }

    const msg_trimmed = std.mem.trimEnd(u8, msg_out.items, " \t\r\n");
    const message = try allocator.dupe(u8, msg_trimmed);
    msg_out.deinit(allocator);
    errdefer allocator.free(message);

    meta.parent_shas = try parent_list.toOwnedSlice(allocator);
    meta.message = message;
    return meta;
}

/// Reads and parses commit metadata and `MetaFS-*` trailers for `sha`.
pub fn readCommitTrailers(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    sha: [40]u8,
    base_environ: ?*const std.process.Environ.Map,
) !CommitMeta {
    if (runner.isZeroSha(sha)) return error.InvalidSha;

    var res = try runner.runBareGit(
        allocator,
        io,
        git_dir,
        &.{ "cat-file", "commit", &sha },
        true,
        base_environ,
    );
    defer res.deinit(allocator);
    if (res.exit_code != 0) {
        return if (runner.isObjectPrunedStderr(res.stderr)) error.ObjectPruned else error.SnapshotNotFound;
    }

    return parseRawCommitObject(allocator, sha, res.stdout);
}

// ---------------------------------------------------------------------------
// Persistent `git cat-file --batch` reader (1 subprocess for full rebuild walk)
// ---------------------------------------------------------------------------

const BatchCatFile = struct {
    child: std.process.Child,
    io: Io,
    read_buf: [16 * 1024]u8 = undefined,
    stdout_reader: Io.File.Reader = undefined,
    initialized: bool = false,

    fn spawn(
        self: *BatchCatFile,
        allocator: std.mem.Allocator,
        io: Io,
        git_dir: []const u8,
        base_environ: ?*const std.process.Environ.Map,
    ) !void {
        var env_map = try runner.buildEnvironMap(allocator, base_environ, git_dir, null, null, true);
        defer env_map.deinit();

        const git_exe_opt = runner.resolveUnshimmedGitExe(allocator, io, base_environ, &env_map) catch null;
        defer if (git_exe_opt) |p| allocator.free(p);
        const git_exe: []const u8 = git_exe_opt orelse "git";

        const argv = [_][]const u8{
            git_exe,
            "-c",
            "core.quotepath=false",
            "-c",
            "core.fsmonitor=false",
            "-c",
            "core.splitIndex=false",
            "cat-file",
            "--batch",
        };

        self.* = .{
            .child = std.process.spawn(io, .{
                .argv = &argv,
                .cwd = .inherit,
                .environ_map = &env_map,
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
            }) catch return error.GitSpawnFailed,
            .io = io,
            .initialized = true,
        };
        self.stdout_reader = self.child.stdout.?.readerStreaming(io, &self.read_buf);
    }

    fn deinit(self: *BatchCatFile) void {
        if (!self.initialized) return;
        if (self.child.stdin) |stdin_file| {
            stdin_file.close(self.io);
            self.child.stdin = null;
        }
        self.child.kill(self.io);
        self.initialized = false;
    }

    /// Reads raw commit bytes for `sha`, returning `null` if missing or not a commit.
    fn readCommit(self: *BatchCatFile, allocator: std.mem.Allocator, sha: [40]u8) !?[]u8 {
        var req: [41]u8 = undefined;
        @memcpy(req[0..40], &sha);
        req[40] = '\n';

        const stdin_file = self.child.stdin orelse return error.GitFailed;
        stdin_file.writeStreamingAll(self.io, &req) catch return error.GitFailed;

        const header_raw = self.stdout_reader.interface.takeDelimiter('\n') catch return error.GitFailed;
        const header = std.mem.trimEnd(u8, header_raw orelse return error.GitFailed, "\r");
        if (std.mem.endsWith(u8, header, " missing")) return null;

        const sp1 = std.mem.indexOfScalar(u8, header, ' ') orelse return error.GitFailed;
        const sp2 = std.mem.indexOfScalarPos(u8, header, sp1 + 1, ' ') orelse return error.GitFailed;
        const obj_type = header[sp1 + 1 .. sp2];
        const size_str = header[sp2 + 1 ..];
        const size = std.fmt.parseUnsigned(usize, size_str, 10) catch return error.GitFailed;
        if (size > max_batch_object_bytes) return error.GitFailed;

        const is_commit = std.mem.eql(u8, obj_type, "commit");
        if (!is_commit) {
            self.stdout_reader.interface.discardAll(size) catch return error.GitFailed;
            var lf: [1]u8 = undefined;
            self.stdout_reader.interface.readSliceAll(&lf) catch return error.GitFailed;
            return null;
        }

        const body = try allocator.alloc(u8, size);
        errdefer allocator.free(body);
        self.stdout_reader.interface.readSliceAll(body) catch return error.GitFailed;

        var lf: [1]u8 = undefined;
        self.stdout_reader.interface.readSliceAll(&lf) catch return error.GitFailed;
        return body;
    }
};

// ---------------------------------------------------------------------------
// Git-SoT `sys doctor --rebuild-cache` traversal (RFC §2.6)
// ---------------------------------------------------------------------------

pub const RebuiltSnapshot = struct {
    seq: u64,
    sha: [40]u8,
    kind: core.SnapshotKind,
    parent_sha: ?[40]u8,
    message: []u8,
    born_dirty: bool,
    created_at_ms: i64,
};

pub const RebuildResult = struct {
    base_sha: ?[40]u8,
    snapshots: []RebuiltSnapshot,
    warnings: [][]u8,
    missing_base: bool,
    has_stale_cursor_next: bool,
    duplicate_seq_conflict: bool,
    legacy_preserved_shas: [][40]u8 = &.{},

    pub fn deinit(self: *RebuildResult, allocator: std.mem.Allocator) void {
        for (self.snapshots) |s| allocator.free(s.message);
        if (self.snapshots.len > 0) allocator.free(self.snapshots);
        for (self.warnings) |w| allocator.free(w);
        if (self.warnings.len > 0) allocator.free(self.warnings);
        if (self.legacy_preserved_shas.len > 0) allocator.free(self.legacy_preserved_shas);
        self.* = undefined;
    }
};

fn lessThanBySeq(_: void, a: RebuiltSnapshot, b: RebuiltSnapshot) bool {
    return a.seq < b.seq;
}

/// Implements RFC_V2_DOMAIN_MODEL.md §2.6 traversal rules exactly:
/// - Walks ONLY from `head` and `branch/*` (never `cursor` or `cursor-next`).
/// - Stop Rule 1: `sha == base_sha` -> recorded as `seq = 0, kind = .base`, inclusive stop.
/// - Stop Rule 2: commit with NO `MetaFS-Node` trailer -> stop branch silently (no error/warning).
/// - Skip Rule: commit with valid `MetaFS-Node != node_id` -> skip silently, keep walking parents.
/// - Owned validation: `MetaFS-Node == node_id` requires valid `MetaFS-Seq >= 1` and
///   `MetaFS-Kind == snap`, otherwise emits `CACHE_TRAILER_MISMATCH` warning and skips.
///   Duplicate `seq` with distinct SHAs sets `duplicate_seq_conflict = true` and emits
///   `DUPLICATE_SEQ_CONFLICT` warning without silently overwriting.
pub fn walkOwnedCommitsForRebuild(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    node_id: []const u8,
    base_environ: ?*const std.process.Environ.Map,
) !RebuildResult {
    return walkOwnedCommitsForRebuildWithLegacy(allocator, io, git_dir, node_id, &.{}, base_environ);
}

/// Same traversal as `walkOwnedCommitsForRebuild`, except untagged commits listed in
/// `legacy_preserve_shas` (e.g. `v0.3.0` `ckpt-N` commits lacking `MetaFS-Node` trailers)
/// are recorded in `RebuildResult.legacy_preserved_shas` and their parents continue to be
/// walked. Stop Rule 2 remains enforced for every untagged commit NOT in `legacy_preserve_shas`.
pub fn walkOwnedCommitsForRebuildWithLegacy(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    node_id: []const u8,
    legacy_preserve_shas: []const [40]u8,
    base_environ: ?*const std.process.Environ.Map,
) !RebuildResult {
    try runner.validateNodeId(node_id);

    var legacy_set: std.AutoHashMapUnmanaged([40]u8, void) = .empty;
    defer legacy_set.deinit(allocator);
    for (legacy_preserve_shas) |lsha| {
        try legacy_set.put(allocator, lsha, {});
    }

    const prefix = try std.fmt.allocPrint(allocator, "refs/metafs/nodes/{s}/", .{node_id});
    defer allocator.free(prefix);

    const entries = try listMetafsRefs(allocator, io, git_dir, prefix, base_environ);
    defer freeRefEntries(allocator, entries);

    var base_sha: ?[40]u8 = null;
    var has_stale_cursor_next = false;
    var duplicate_seq_conflict = false;
    var start_shas: std.ArrayList([40]u8) = .empty;
    defer start_shas.deinit(allocator);

    for (entries) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        const suffix = entry.name[prefix.len..];
        if (std.mem.eql(u8, suffix, "base")) {
            base_sha = entry.sha;
        } else if (std.mem.eql(u8, suffix, "head") or std.mem.startsWith(u8, suffix, "branch/")) {
            try start_shas.append(allocator, entry.sha);
        } else if (std.mem.eql(u8, suffix, "cursor-next")) {
            has_stale_cursor_next = true;
        }
        // `cursor` is intentionally ignored per RFC §2.6.
    }

    var snapshots: std.ArrayList(RebuiltSnapshot) = .empty;
    errdefer {
        for (snapshots.items) |s| allocator.free(s.message);
        snapshots.deinit(allocator);
    }

    var warnings: std.ArrayList([]u8) = .empty;
    errdefer {
        for (warnings.items) |w| allocator.free(w);
        warnings.deinit(allocator);
    }

    var legacy_preserved: std.ArrayList([40]u8) = .empty;
    errdefer legacy_preserved.deinit(allocator);

    var visited: std.AutoHashMapUnmanaged([40]u8, void) = .empty;
    defer visited.deinit(allocator);

    var seq_to_sha: std.AutoHashMapUnmanaged(u64, [40]u8) = .empty;
    defer seq_to_sha.deinit(allocator);

    if (has_stale_cursor_next) {
        const w = try std.fmt.allocPrint(
            allocator,
            "STALE_CURSOR_NEXT: transient cursor-next ref present for {s}; run sys doctor --repair",
            .{node_id},
        );
        errdefer allocator.free(w);
        try warnings.append(allocator, w);
    }

    var missing_base = (base_sha == null);
    if (missing_base) {
        const w = try std.fmt.allocPrint(allocator, "MISSING_BASE: missing refs/metafs/nodes/{s}/base", .{node_id});
        errdefer allocator.free(w);
        try warnings.append(allocator, w);
    }

    var batch: BatchCatFile = undefined;
    batch.initialized = false;
    try batch.spawn(allocator, io, git_dir, base_environ);
    defer batch.deinit();

    // Stop Rule 1 setup: record `base_sha` as `seq = 0, kind = .base` even when no head/branch/*
    // exists yet, and mark it visited so traversal stops inclusively upon reaching `base_sha`.
    if (base_sha) |bsha| {
        try visited.put(allocator, bsha, {});
        if (try batch.readCommit(allocator, bsha)) |raw_base| {
            defer allocator.free(raw_base);
            var meta = try parseRawCommitObject(allocator, bsha, raw_base);
            defer meta.deinit(allocator);

            const msg_dup = try allocator.dupe(u8, meta.message);
            errdefer allocator.free(msg_dup);
            try snapshots.append(allocator, .{
                .seq = 0,
                .sha = bsha,
                .kind = .base,
                .parent_sha = if (meta.parent_shas.len > 0) meta.parent_shas[0] else null,
                .message = msg_dup,
                .born_dirty = meta.born_dirty,
                .created_at_ms = meta.created_at_ms,
            });
            try seq_to_sha.put(allocator, 0, bsha);
        } else {
            missing_base = true;
            const w = try std.fmt.allocPrint(allocator, "MISSING_BASE: base commit {s} missing or unreadable", .{bsha});
            errdefer allocator.free(w);
            try warnings.append(allocator, w);
        }
    }

    var queue: std.ArrayList([40]u8) = .empty;
    defer queue.deinit(allocator);

    for (start_shas.items) |sha| {
        if (!visited.contains(sha)) {
            try visited.put(allocator, sha, {});
            try queue.append(allocator, sha);
        }
    }

    var q_head: usize = 0;
    while (q_head < queue.items.len) : (q_head += 1) {
        const sha = queue.items[q_head];

        const raw_opt = try batch.readCommit(allocator, sha);
        if (raw_opt == null) {
            const w = try std.fmt.allocPrint(allocator, "CACHE_TRAILER_MISMATCH: commit {s} missing or not a commit", .{sha});
            errdefer allocator.free(w);
            try warnings.append(allocator, w);
            continue;
        }
        const raw = raw_opt.?;
        defer allocator.free(raw);

        var meta = try parseRawCommitObject(allocator, sha, raw);
        defer meta.deinit(allocator);

        // Stop Rule 2: commit with NO MetaFS-Node trailer -> stop branch silently,
        // unless explicitly listed in `legacy_preserve_shas` (v0.3.0 untagged ckpt-N).
        if (!meta.has_metafs_node_trailer) {
            if (legacy_set.contains(sha)) {
                try legacy_preserved.append(allocator, sha);
                for (meta.parent_shas) |psha| {
                    if (!visited.contains(psha)) {
                        try visited.put(allocator, psha, {});
                        try queue.append(allocator, psha);
                    }
                }
            }
            continue;
        }

        // If MetaFS-Node trailer appeared with empty/invalid value, warn and stop branch.
        const commit_node = meta.node_id orelse {
            const w = try std.fmt.allocPrint(
                allocator,
                "CACHE_TRAILER_MISMATCH: commit {s} has invalid MetaFS-Node trailer",
                .{sha},
            );
            errdefer allocator.free(w);
            try warnings.append(allocator, w);
            continue;
        };

        // Skip Rule: foreign valid MetaFS-Node != node_id -> skip silently, keep walking parents.
        if (!std.mem.eql(u8, commit_node, node_id)) {
            for (meta.parent_shas) |psha| {
                if (!visited.contains(psha)) {
                    try visited.put(allocator, psha, {});
                    try queue.append(allocator, psha);
                }
            }
            continue;
        }

        // Owned commit validation: require non-malformed trailers, MetaFS-Seq >= 1, MetaFS-Kind == snap.
        const valid_kind = if (meta.kind) |k| std.mem.eql(u8, k, "snap") else false;
        const valid_seq = if (meta.seq) |s| s >= 1 else false;
        if (meta.trailer_malformed or !valid_kind or !valid_seq) {
            const reason = meta.malformed_reason orelse if (!valid_seq)
                "missing or invalid MetaFS-Seq (expected >= 1)"
            else
                "missing or invalid MetaFS-Kind (expected snap)";
            const w = try std.fmt.allocPrint(
                allocator,
                "CACHE_TRAILER_MISMATCH: commit {s} owned by {s} invalid ({s})",
                .{ sha, node_id, reason },
            );
            errdefer allocator.free(w);
            try warnings.append(allocator, w);
        } else {
            const seq = meta.seq.?;
            if (seq_to_sha.get(seq)) |existing_sha| {
                if (!std.mem.eql(u8, &existing_sha, &sha)) {
                    duplicate_seq_conflict = true;
                    const w = try std.fmt.allocPrint(
                        allocator,
                        "DUPLICATE_SEQ_CONFLICT: seq {d} claimed by both {s} and {s}",
                        .{ seq, existing_sha, sha },
                    );
                    errdefer allocator.free(w);
                    try warnings.append(allocator, w);
                }
            } else {
                try seq_to_sha.put(allocator, seq, sha);
                const msg_dup = try allocator.dupe(u8, meta.message);
                errdefer allocator.free(msg_dup);
                try snapshots.append(allocator, .{
                    .seq = seq,
                    .sha = sha,
                    .kind = .snap,
                    .parent_sha = if (meta.parent_shas.len > 0) meta.parent_shas[0] else null,
                    .message = msg_dup,
                    .born_dirty = meta.born_dirty,
                    .created_at_ms = meta.created_at_ms,
                });
            }
        }

        for (meta.parent_shas) |psha| {
            if (!visited.contains(psha)) {
                try visited.put(allocator, psha, {});
                try queue.append(allocator, psha);
            }
        }
    }

    std.mem.sort(RebuiltSnapshot, snapshots.items, {}, lessThanBySeq);

    return .{
        .base_sha = base_sha,
        .snapshots = try snapshots.toOwnedSlice(allocator),
        .warnings = try warnings.toOwnedSlice(allocator),
        .missing_base = missing_base,
        .has_stale_cursor_next = has_stale_cursor_next,
        .duplicate_seq_conflict = duplicate_seq_conflict,
        .legacy_preserved_shas = try legacy_preserved.toOwnedSlice(allocator),
    };
}
