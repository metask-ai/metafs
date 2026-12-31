//! Shared CLI v2 execution context, RepoCtx, typed op payloads, target/snapshot resolution, and Git env helpers.

const std = @import("std");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const json_mod = @import("json.zig");
const git_shim = @import("git_shim.zig");
const cmd_fs = @import("cmd_fs.zig");
const barrier = @import("barrier.zig");

const Io = std.Io;
const Dir = Io.Dir;

pub const TestFailpoint = enum {
    none,
    create_after_base_frozen,
    create_host_clone_window_drift,
    snap_after_ref_written,
    restore_after_cursor_next_pinned,
    restore_after_cursor_committed,
    rm_after_deleting_committed,
};

pub const ExecEnv = struct {
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cwd: []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    json: bool,
    dry_run: bool,
};

pub fn nowMs(io: Io) i64 {
    return @intCast(@divTrunc(Io.Clock.real.now(io).toNanoseconds(), 1_000_000));
}

pub fn currentPid() i64 {
    return @intCast(std.c.getpid());
}

pub fn copyIndexViaCow(_: Io, src: []const u8, dst: []const u8) anyerror!void {
    try cow.cloneFilePreserveMtime(src, dst);
}

pub fn fsTypeFromProbe(probe: cow.FsProbe) store.FsType {
    if (std.mem.eql(u8, probe.fs_type, "apfs")) return .apfs;
    if (std.mem.eql(u8, probe.fs_type, "btrfs")) return .btrfs;
    if (std.mem.eql(u8, probe.fs_type, "xfs")) return .xfs_reflink;
    if (std.mem.eql(u8, probe.fs_type, "bcachefs")) return .bcachefs;
    return .ext4_fallback;
}

pub fn realPathOwned(allocator: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    const z = try Dir.cwd().realPathFileAlloc(io, path, allocator);
    defer allocator.free(z);
    return try allocator.dupe(u8, z);
}

pub fn ownStr(
    allocator: std.mem.Allocator,
    owned: *std.ArrayList([]u8),
    s: []const u8,
) ![]const u8 {
    const dup = try allocator.dupe(u8, s);
    errdefer allocator.free(dup);
    try owned.append(allocator, dup);
    return dup;
}

pub fn freeOwnedStrs(allocator: std.mem.Allocator, owned: *std.ArrayList([]u8)) void {
    for (owned.items) |s| allocator.free(s);
    owned.deinit(allocator);
}

pub const LedgerOpenMode = enum {
    auto,
    local_only,
    auto_read_only,
};

pub const RepoCtx = struct {
    /// `<repo>/.metafs` (self-contained project plane)
    repo_store: []u8,
    /// Host resource home (`METAFS_HOME` / `~/.metafs`), or `repo_store` during local fallback
    metafs_home: []u8,
    /// `<repo>/.metafs/locks` (NodeLocks, store lock)
    locks_dir: []u8,
    db_path: [:0]u8,
    db: store.Db,
    repo: store.RepoRecord,
    /// Pure host resource plane (`~/.metafs/locks` & `resources.db`, or project plane during fallback)
    res_locks_dir: []u8,
    res_db_path: [:0]u8,
    /// `null` when `res_fallback_local == true` so `resDb()` reuses `&self.db` (zero dual-handle deadlock!).
    res_db_opt: ?store.Db = null,
    /// Read-only view of host `resources.db` when falling back to repo-local `state.db` under a sandbox.
    peer_ro_res_db_opt: ?store.Db = null,
    res_fallback_local: bool = false,

    pub fn resDb(self: *RepoCtx) *store.Db {
        if (self.res_db_opt) |*rdb| return rdb;
        return &self.db;
    }

    pub fn hasDistinctLocalPeer(self: *const RepoCtx) bool {
        return !self.res_fallback_local and
            self.res_db_opt != null and
            !std.mem.eql(u8, self.metafs_home, self.repo_store);
    }

    pub fn peerLeaseDb(self: *RepoCtx) ?*store.Db {
        if (self.hasDistinctLocalPeer()) return &self.db;
        if (self.res_fallback_local) {
            if (self.peer_ro_res_db_opt) |*pdb| return pdb;
        }
        return null;
    }

    pub fn deinit(self: *RepoCtx, allocator: std.mem.Allocator) void {
        if (self.peer_ro_res_db_opt) |*pdb| pdb.close();
        if (self.res_db_opt) |*rdb| rdb.close();
        self.db.close();
        self.repo.deinit(allocator);
        allocator.free(self.res_db_path);
        allocator.free(self.res_locks_dir);
        allocator.free(self.db_path);
        allocator.free(self.locks_dir);
        allocator.free(self.metafs_home);
        allocator.free(self.repo_store);
    }
};

pub const RepoCtxResult = union(enum) {
    ok: RepoCtx,
    exit_code: core.ExitCode,
};

pub fn hydrateWs(allocator: std.mem.Allocator, repo_store: []const u8, ws: *store.WorkspaceRecord) void {
    store.hydrateWorkspacePaths(allocator, repo_store, ws) catch {};
}

pub fn hydrateWsSlice(allocator: std.mem.Allocator, repo_store: []const u8, wss: []store.WorkspaceRecord) void {
    for (wss) |*w| hydrateWs(allocator, repo_store, w);
}

pub const CreateCloneTreePayload = struct {
    seq: u64 = 0,
    git_ref: []const u8,
    expected_old_sha: []const u8,
    host_alloc_token: []const u8,
};

pub const CreateBaseFrozenPayload = struct {
    seq: u64 = 0,
    git_ref: []const u8,
    expected_old_sha: []const u8,
    proposed_sha: []const u8,
    host_alloc_token: []const u8,
};

pub const SnapWritePayload = struct {
    seq: u64,
    git_ref: []const u8,
    expected_old_sha: []const u8,
    parent_sha: []const u8,
    pin_ref: ?[]const u8 = null,
    pin_sha: ?[]const u8 = null,
    message: []const u8,
};

pub const SnapRefWrittenPayload = struct {
    seq: u64,
    git_ref: []const u8,
    expected_old_sha: []const u8,
    proposed_sha: []const u8,
    parent_sha: []const u8,
    pin_ref: ?[]const u8 = null,
    pin_sha: ?[]const u8 = null,
    message: []const u8,
};

pub const RestoreOpPayload = struct {
    cursor_ref: []const u8,
    cursor_next_ref: []const u8,
    old_sha: []const u8,
    new_sha: []const u8,
    external: bool,
};

pub const ExportSnapshotPayload = struct {
    git_ref: []const u8,
    proposed_sha: []const u8,
    message: []const u8,
};

pub const ExportBranchPayload = struct {
    git_ref: []const u8,
    expected_old_sha: []const u8,
    message: []const u8,
};

pub const RmDeletingPayload = struct {
    discard_unexported: bool,
    host_alloc_token: ?[]const u8 = null,
};

fn isMetafsRefPrefix(ref_name: []const u8) bool {
    return ref_name.len > "refs/metafs/".len and std.mem.startsWith(u8, ref_name, "refs/metafs/");
}

fn isRefsPrefix(ref_name: []const u8) bool {
    return ref_name.len > "refs/".len and std.mem.startsWith(u8, ref_name, "refs/");
}

fn serializeTypedPayload(allocator: std.mem.Allocator, payload: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, payload, .{ .emit_null_optional_fields = false });
}

pub fn serializeCreateCloneTree(allocator: std.mem.Allocator, payload: CreateCloneTreePayload) ![]u8 {
    try core.rv.require(payload.host_alloc_token.len > 0, "create_payload_requires_host_token");
    try core.rv.require(isMetafsRefPrefix(payload.git_ref), "create_payload_requires_metafs_ref");
    try core.rv.require(core.isFullHexSha(payload.expected_old_sha), "create_payload_requires_40hex_old_sha");
    return serializeTypedPayload(allocator, payload);
}

pub fn serializeCreateBaseFrozen(allocator: std.mem.Allocator, payload: CreateBaseFrozenPayload) ![]u8 {
    try core.rv.require(payload.host_alloc_token.len > 0, "create_frozen_requires_host_token");
    try core.rv.require(isMetafsRefPrefix(payload.git_ref), "create_frozen_requires_metafs_ref");
    try core.rv.require(core.isFullHexSha(payload.expected_old_sha), "create_frozen_requires_40hex_old_sha");
    try core.rv.require(core.isFullHexSha(payload.proposed_sha), "create_frozen_requires_40hex_proposed_sha");
    return serializeTypedPayload(allocator, payload);
}

pub fn serializeSnapWrite(allocator: std.mem.Allocator, payload: SnapWritePayload) ![]u8 {
    try core.rv.require(isMetafsRefPrefix(payload.git_ref), "snap_payload_requires_metafs_ref");
    try core.rv.require(core.isFullHexSha(payload.expected_old_sha), "snap_payload_requires_40hex_old_sha");
    try core.rv.require(core.isFullHexSha(payload.parent_sha), "snap_payload_requires_40hex_parent_sha");
    try core.rv.require((payload.pin_ref != null) == (payload.pin_sha != null), "snap_pin_ref_sha_paired");
    if (payload.pin_ref) |pr| {
        try core.rv.require(isMetafsRefPrefix(pr), "snap_pin_ref_requires_metafs_ref");
        try core.rv.require(core.isFullHexSha(payload.pin_sha.?), "snap_pin_sha_requires_40hex");
    }
    return serializeTypedPayload(allocator, payload);
}

pub fn serializeSnapRefWritten(allocator: std.mem.Allocator, payload: SnapRefWrittenPayload) ![]u8 {
    try core.rv.require(isMetafsRefPrefix(payload.git_ref), "snap_written_requires_metafs_ref");
    try core.rv.require(core.isFullHexSha(payload.expected_old_sha), "snap_written_requires_40hex_old_sha");
    try core.rv.require(core.isFullHexSha(payload.proposed_sha), "snap_written_requires_40hex_proposed_sha");
    try core.rv.require(core.isFullHexSha(payload.parent_sha), "snap_written_requires_40hex_parent_sha");
    try core.rv.require((payload.pin_ref != null) == (payload.pin_sha != null), "snap_written_pin_ref_sha_paired");
    if (payload.pin_ref) |pr| {
        try core.rv.require(isMetafsRefPrefix(pr), "snap_written_pin_ref_requires_metafs_ref");
        try core.rv.require(core.isFullHexSha(payload.pin_sha.?), "snap_written_pin_sha_requires_40hex");
    }
    return serializeTypedPayload(allocator, payload);
}

pub fn serializeRestoreOp(allocator: std.mem.Allocator, payload: RestoreOpPayload) ![]u8 {
    try core.rv.require(isMetafsRefPrefix(payload.cursor_ref), "restore_cursor_ref_requires_metafs_ref");
    try core.rv.require(isMetafsRefPrefix(payload.cursor_next_ref), "restore_cursor_next_ref_requires_metafs_ref");
    try core.rv.require(core.isFullHexSha(payload.old_sha), "restore_old_sha_requires_40hex");
    try core.rv.require(core.isFullHexSha(payload.new_sha), "restore_new_sha_requires_40hex");
    return serializeTypedPayload(allocator, payload);
}

pub fn serializeExportSnapshot(allocator: std.mem.Allocator, payload: ExportSnapshotPayload) ![]u8 {
    try core.rv.require(isRefsPrefix(payload.git_ref), "export_snap_requires_refs_prefix");
    try core.rv.require(core.isFullHexSha(payload.proposed_sha), "export_snap_requires_40hex_sha");
    return serializeTypedPayload(allocator, payload);
}

pub fn serializeExportBranch(allocator: std.mem.Allocator, payload: ExportBranchPayload) ![]u8 {
    try core.rv.require(isRefsPrefix(payload.git_ref), "export_branch_requires_refs_prefix");
    try core.rv.require(core.isFullHexSha(payload.expected_old_sha), "export_branch_requires_40hex_old_sha");
    return serializeTypedPayload(allocator, payload);
}

pub fn serializeRmDeleting(allocator: std.mem.Allocator, payload: RmDeletingPayload) ![]u8 {
    if (payload.host_alloc_token) |tok| {
        try core.rv.require(tok.len > 0, "rm_host_token_non_empty");
    }
    return serializeTypedPayload(allocator, payload);
}

pub const HostLedgerOpen = struct {
    host_home: []u8,
    res_locks_dir: []u8,
    res_db_path: [:0]u8,
    res_db_opt: ?store.Db,
    peer_ro_res_db_opt: ?store.Db = null,
    fallback_local: bool,
};

fn tryOpenHostDbReadOnlyPeer(
    allocator: std.mem.Allocator,
    io: Io,
    raw_home: []const u8,
    repo_store: []const u8,
    prefer_immutable_when_no_wal: bool,
) ?store.Db {
    if (std.mem.eql(u8, raw_home, repo_store)) return null;
    const db_plain = store.hostResourcesDbPath(allocator, raw_home) catch return null;
    defer allocator.free(db_plain);
    if (std.mem.startsWith(u8, db_plain, repo_store) and
        (db_plain.len == repo_store.len or db_plain[repo_store.len] == '/'))
    {
        return null;
    }
    _ = Dir.cwd().statFile(io, db_plain, .{ .follow_symlinks = true }) catch return null;
    const db_z = allocator.dupeZ(u8, db_plain) catch return null;
    defer allocator.free(db_z);
    if (store.Db.openFileReadOnlyAuto(allocator, io, db_z, db_plain, prefer_immutable_when_no_wal)) |ro_val| {
        var ro = ro_val;
        if (ro.db.hasTable("build_slot_leases") catch false) {
            return ro.db;
        }
        ro.db.close();
    } else |_| {}
    return null;
}

fn isProjectDbReadOnlyCmd(cmd: []const u8) bool {
    return std.mem.eql(u8, cmd, "ls") or
        std.mem.eql(u8, cmd, "show") or
        std.mem.eql(u8, cmd, "status") or
        std.mem.eql(u8, cmd, "diff") or
        std.mem.eql(u8, cmd, "refs") or
        std.mem.eql(u8, cmd, "ops") or
        std.mem.eql(u8, cmd, "env") or
        std.mem.eql(u8, cmd, "leases");
}

fn isHostLedgerWriteCmd(cmd: []const u8) bool {
    return std.mem.eql(u8, cmd, "create") or
        std.mem.eql(u8, cmd, "fork") or
        std.mem.eql(u8, cmd, "rm") or
        std.mem.eql(u8, cmd, "exec") or
        std.mem.eql(u8, cmd, "try") or
        std.mem.eql(u8, cmd, "sys warm") or
        std.mem.eql(u8, cmd, "sys doctor") or
        std.mem.eql(u8, cmd, "sys gc");
}

pub fn canCreatePathWithoutMutating(io: Io, raw_path: []const u8) bool {
    var cur: []const u8 = raw_path;
    while (true) {
        if (Dir.cwd().statFile(io, cur, .{ .follow_symlinks = true })) |st| {
            if (st.kind != .directory) return false;
            Dir.cwd().access(io, cur, .{ .write = true }) catch return false;
            return true;
        } else |_| {}
        const parent = Dir.path.dirname(cur) orelse return false;
        if (std.mem.eql(u8, parent, cur)) return false;
        cur = parent;
    }
}

/// Read-only probe of whether the host resource ledger (`$METAFS_HOME/resources.db`)
/// is writable/creatable without creating any directories or SQLite files on disk.
pub fn isHostResourceLedgerAvailableReadOnly(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
) bool {
    const mode = environ_map.get("METAFS_HOST_RESOURCES") orelse "";
    if (std.mem.eql(u8, mode, "local")) return false;
    const raw_home = store.resolveMetafsHome(allocator, environ_map) catch return false;
    defer allocator.free(raw_home);
    if (!canCreatePathWithoutMutating(io, raw_home)) return false;
    const locks_cand = store.hostResourcesLocksDir(allocator, raw_home) catch return false;
    defer allocator.free(locks_cand);
    if (!canCreatePathWithoutMutating(io, locks_cand)) return false;
    const rdb_plain = store.hostResourcesDbPath(allocator, raw_home) catch return false;
    defer allocator.free(rdb_plain);
    if (Dir.cwd().statFile(io, rdb_plain, .{ .follow_symlinks = true })) |st| {
        if (st.kind != .file) return false;
        Dir.cwd().access(io, rdb_plain, .{ .write = true }) catch return false;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return false,
    }
    return true;
}

pub fn openHostResourceLedger(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    repo_store: []const u8,
    repo_locks_dir: []const u8,
    repo_db_path: [:0]const u8,
    create_if_missing: bool,
) !HostLedgerOpen {
    return openHostResourceLedgerWithOptions(
        allocator,
        io,
        environ_map,
        repo_store,
        repo_locks_dir,
        repo_db_path,
        create_if_missing,
        false,
        false,
    );
}

pub fn openHostResourceLedgerWithOptions(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    repo_store: []const u8,
    repo_locks_dir: []const u8,
    repo_db_path: [:0]const u8,
    create_if_missing: bool,
    read_only_existing: bool,
    prefer_immutable_when_no_wal: bool,
) !HostLedgerOpen {
    const mode = environ_map.get("METAFS_HOST_RESOURCES") orelse "";
    if (std.mem.eql(u8, mode, "local")) {
        return .{
            .host_home = try allocator.dupe(u8, repo_store),
            .res_locks_dir = try allocator.dupe(u8, repo_locks_dir),
            .res_db_path = try allocator.dupeZ(u8, repo_db_path),
            .res_db_opt = null,
            .fallback_local = true,
        };
    }

    const raw_home = store.resolveMetafsHome(allocator, environ_map) catch {
        return .{
            .host_home = try allocator.dupe(u8, repo_store),
            .res_locks_dir = try allocator.dupe(u8, repo_locks_dir),
            .res_db_path = try allocator.dupeZ(u8, repo_db_path),
            .res_db_opt = null,
            .fallback_local = true,
        };
    };
    defer allocator.free(raw_home);

    if (!create_if_missing) {
        const existing_rdb = store.hostResourcesDbPath(allocator, raw_home) catch null;
        defer if (existing_rdb) |p| allocator.free(p);
        const locks_cand = store.hostResourcesLocksDir(allocator, raw_home) catch null;
        defer if (locks_cand) |p| allocator.free(p);

        const rdb_exists = if (existing_rdb) |p| blk: {
            _ = Dir.cwd().statFile(io, p, .{ .follow_symlinks = true }) catch break :blk false;
            break :blk true;
        } else false;

        const home_writable = canCreatePathWithoutMutating(io, raw_home) and
            (if (locks_cand) |lc| canCreatePathWithoutMutating(io, lc) else false);

        if (!rdb_exists) {
            if (home_writable) {
                return .{
                    .host_home = try allocator.dupe(u8, raw_home),
                    .res_locks_dir = try allocator.dupe(u8, repo_locks_dir),
                    .res_db_path = try allocator.dupeZ(u8, repo_db_path),
                    .res_db_opt = null,
                    .fallback_local = false,
                };
            }
            return .{
                .host_home = try allocator.dupe(u8, repo_store),
                .res_locks_dir = try allocator.dupe(u8, repo_locks_dir),
                .res_db_path = try allocator.dupeZ(u8, repo_db_path),
                .res_db_opt = null,
                .fallback_local = true,
            };
        }

        if (read_only_existing) {
            const rdb_plain = existing_rdb.?;
            const rdb_writable = home_writable and blk_w: {
                Dir.cwd().access(io, rdb_plain, .{ .write = true }) catch break :blk_w false;
                break :blk_w true;
            };
            if (rdb_writable) {
                if (blk_ro: {
                    const host_home = realPathOwned(allocator, io, raw_home) catch break :blk_ro null;
                    errdefer allocator.free(host_home);
                    const locks = store.hostResourcesLocksDir(allocator, host_home) catch {
                        allocator.free(host_home);
                        break :blk_ro null;
                    };
                    errdefer allocator.free(locks);
                    const rdb_path = allocator.dupeZ(u8, rdb_plain) catch {
                        allocator.free(locks);
                        allocator.free(host_home);
                        break :blk_ro null;
                    };
                    errdefer allocator.free(rdb_path);
                    const ro = store.Db.openFileReadOnlyAuto(allocator, io, rdb_path, rdb_plain, prefer_immutable_when_no_wal) catch {
                        allocator.free(rdb_path);
                        allocator.free(locks);
                        allocator.free(host_home);
                        break :blk_ro null;
                    };
                    break :blk_ro @as(?HostLedgerOpen, .{
                        .host_home = host_home,
                        .res_locks_dir = locks,
                        .res_db_path = rdb_path,
                        .res_db_opt = ro.db,
                        .fallback_local = false,
                    });
                }) |hl_ro| return hl_ro;
            }

            return .{
                .host_home = try allocator.dupe(u8, repo_store),
                .res_locks_dir = try allocator.dupe(u8, repo_locks_dir),
                .res_db_path = try allocator.dupeZ(u8, repo_db_path),
                .res_db_opt = null,
                .peer_ro_res_db_opt = tryOpenHostDbReadOnlyPeer(allocator, io, raw_home, repo_store, prefer_immutable_when_no_wal),
                .fallback_local = true,
            };
        }
    }

    const ok_res: ?HostLedgerOpen = blk: {
        Dir.cwd().createDirPath(io, raw_home) catch break :blk null;
        const host_home = realPathOwned(allocator, io, raw_home) catch break :blk null;
        errdefer allocator.free(host_home);
        const locks = store.hostResourcesLocksDir(allocator, host_home) catch {
            allocator.free(host_home);
            break :blk null;
        };
        errdefer allocator.free(locks);
        Dir.cwd().createDirPath(io, locks) catch {
            allocator.free(locks);
            allocator.free(host_home);
            break :blk null;
        };
        const rdb_plain = store.hostResourcesDbPath(allocator, host_home) catch {
            allocator.free(locks);
            allocator.free(host_home);
            break :blk null;
        };
        defer allocator.free(rdb_plain);
        const rdb_path = allocator.dupeZ(u8, rdb_plain) catch {
            allocator.free(locks);
            allocator.free(host_home);
            break :blk null;
        };
        errdefer allocator.free(rdb_path);
        var rdb = store.Db.openFile(rdb_path) catch {
            allocator.free(rdb_path);
            allocator.free(locks);
            allocator.free(host_home);
            break :blk null;
        };
        rdb.initHostResourcesSchema() catch {
            rdb.close();
            allocator.free(rdb_path);
            allocator.free(locks);
            allocator.free(host_home);
            break :blk null;
        };
        break :blk .{
            .host_home = host_home,
            .res_locks_dir = locks,
            .res_db_path = rdb_path,
            .res_db_opt = rdb,
            .fallback_local = false,
        };
    };

    if (ok_res) |hl| return hl;

    return .{
        .host_home = try allocator.dupe(u8, repo_store),
        .res_locks_dir = try allocator.dupe(u8, repo_locks_dir),
        .res_db_path = try allocator.dupeZ(u8, repo_db_path),
        .res_db_opt = null,
        .peer_ro_res_db_opt = tryOpenHostDbReadOnlyPeer(allocator, io, raw_home, repo_store, prefer_immutable_when_no_wal),
        .fallback_local = true,
    };
}

pub const ProjectStoreAndDb = struct {
    repo_store: []u8,
    locks: []u8,
    db_path: [:0]u8,
    db: store.Db,
};

pub fn openProjectStoreAndDbReadOnly(
    allocator: std.mem.Allocator,
    io: Io,
    raw_repo_store: []const u8,
    prefer_immutable_when_no_wal: bool,
) !ProjectStoreAndDb {
    const repo_store = try realPathOwned(allocator, io, raw_repo_store);
    errdefer allocator.free(repo_store);

    const locks = try store.projectLocksDir(allocator, repo_store);
    errdefer allocator.free(locks);

    const db_plain = try store.projectStateDbPath(allocator, repo_store);
    defer allocator.free(db_plain);
    const db_path = try allocator.dupeZ(u8, db_plain);
    errdefer allocator.free(db_path);

    var ro = try store.Db.openFileReadOnlyAuto(allocator, io, db_path, db_plain, prefer_immutable_when_no_wal);
    errdefer ro.db.close();
    try ro.db.validateSchemaV2ReadOnly();

    return .{ .repo_store = repo_store, .locks = locks, .db_path = db_path, .db = ro.db };
}

pub fn openProjectStoreAndDb(
    allocator: std.mem.Allocator,
    io: Io,
    raw_repo_store: []const u8,
) !ProjectStoreAndDb {
    try Dir.cwd().createDirPath(io, raw_repo_store);
    const repo_store = try realPathOwned(allocator, io, raw_repo_store);
    errdefer allocator.free(repo_store);

    const locks = try store.projectLocksDir(allocator, repo_store);
    errdefer allocator.free(locks);
    try Dir.cwd().createDirPath(io, locks);

    const db_plain = try store.projectStateDbPath(allocator, repo_store);
    defer allocator.free(db_plain);
    const db_path = try allocator.dupeZ(u8, db_plain);
    errdefer allocator.free(db_path);

    var db = try store.Db.openFile(db_path);
    errdefer db.close();
    try db.initSchemaV2();

    return .{ .repo_store = repo_store, .locks = locks, .db_path = db_path, .db = db };
}

pub fn loadOptionalHostResourcesConfig(
    allocator: std.mem.Allocator,
    io: Io,
    host_home: []const u8,
    fallback_local: bool,
) !?std.json.Parsed(store.HostResourcesConfig) {
    if (fallback_local) return null;
    const cfg_path = try store.hostResourcesConfigPath(allocator, host_home);
    defer allocator.free(cfg_path);
    const bytes = Dir.cwd().readFileAlloc(io, cfg_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied => return null,
        else => return err,
    };
    defer allocator.free(bytes);
    return try store.parseHostResourcesConfig(allocator, bytes);
}

pub fn flattenPoolItemToSlots(
    allocator: std.mem.Allocator,
    slot_name: []const u8,
    item: core.SlotPoolItem,
    out: *std.ArrayList(core.SlotKv),
) !void {
    switch (item) {
        .scalar => |s| {
            const k = try allocator.dupe(u8, slot_name);
            errdefer allocator.free(k);
            const v = try allocator.dupe(u8, s);
            errdefer allocator.free(v);
            try out.append(allocator, .{ .key = k, .value = v });
        },
        .map => |kvs| {
            for (kvs) |kv| {
                const k = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ slot_name, kv.key });
                errdefer allocator.free(k);
                const v = try allocator.dupe(u8, kv.value);
                errdefer allocator.free(v);
                try out.append(allocator, .{ .key = k, .value = v });
            }
        },
    }
}

pub fn serializeSlotsKvJson(allocator: std.mem.Allocator, items: []const core.SlotKv) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '{');
    for (items, 0..) |kv, idx| {
        if (idx > 0) try out.append(allocator, ',');
        const k_json = try std.json.Stringify.valueAlloc(allocator, kv.key, .{});
        defer allocator.free(k_json);
        const v_json = try std.json.Stringify.valueAlloc(allocator, kv.value, .{});
        defer allocator.free(v_json);
        try out.appendSlice(allocator, k_json);
        try out.append(allocator, ':');
        try out.appendSlice(allocator, v_json);
    }
    try out.append(allocator, '}');
    return try out.toOwnedSlice(allocator);
}

pub fn emitOpenHomeDbError(env: ExecEnv, cmd: []const u8, err: anyerror) core.ExitCode {
    return switch (err) {
        error.UnsupportedFutureSchema => json_mod.emitErrorDry(
            env.stdout,
            env.stderr,
            env.json,
            .state_conflict,
            cmd,
            env.dry_run,
            "UNSUPPORTED_FUTURE_SCHEMA",
            "state.db schema version is newer than this metafs binary supports",
            false,
            "upgrade the metafs binary to a version that supports this schema",
        ),
        error.UnsupportedLegacySchema => json_mod.emitErrorDry(
            env.stdout,
            env.stderr,
            env.json,
            .state_conflict,
            cmd,
            env.dry_run,
            "UNSUPPORTED_LEGACY_SCHEMA",
            "pre-v1.0 state.db schema is unsupported",
            false,
            "remove <repo>/.metafs/state.db and re-run metafs sys init",
        ),
        else => json_mod.emitErrorDry(
            env.stdout,
            env.stderr,
            env.json,
            .general_error,
            cmd,
            env.dry_run,
            "DB_OPEN_FAILED",
            "failed to open <repo>/.metafs/state.db",
            false,
            "check <repo>/.metafs permissions",
        ),
    };
}

fn hasValidLayer2Barrier(
    allocator: std.mem.Allocator,
    io: Io,
    ws_root_cand: []const u8,
) bool {
    const l2_path = Dir.path.join(allocator, &.{ ws_root_cand, ".git" }) catch return false;
    defer allocator.free(l2_path);
    const st = Dir.cwd().statFile(io, l2_path, .{ .follow_symlinks = false }) catch return false;
    if (st.kind != .file) return false;
    const content = Dir.cwd().readFileAlloc(io, l2_path, allocator, .limited(4096)) catch return false;
    defer allocator.free(content);
    return std.mem.eql(u8, content, barrier.barrier_gitfile_content);
}

fn tryDiscoverHostFromMetafsDir(
    allocator: std.mem.Allocator,
    io: Io,
    metafs_dir: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) ?git.RepoInfo {
    const candidate_host = Dir.path.dirname(metafs_dir) orelse return null;
    if (candidate_host.len == 0) return null;
    const db_path = store.projectStateDbPath(allocator, metafs_dir) catch return null;
    defer allocator.free(db_path);
    const st = Dir.cwd().statFile(io, db_path, .{ .follow_symlinks = false }) catch return null;
    if (st.kind != .file) return null;
    return git.discoverRepoWithEnv(allocator, io, candidate_host, environ_map) catch null;
}

fn isLayer1BarrierRepo(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    git_dir: []const u8,
) bool {
    if (!std.mem.eql(u8, Dir.path.basename(host_root), ".metafs")) return false;
    const head_p = Dir.path.join(allocator, &.{ git_dir, "HEAD" }) catch return false;
    defer allocator.free(head_p);
    const h = Dir.cwd().readFileAlloc(io, head_p, allocator, .limited(256)) catch return false;
    defer allocator.free(h);
    return std.mem.eql(u8, h, barrier.barrier_head_content);
}

/// Discovers the host git repository from `start_path`, falling back when invoked
/// from inside an initialized workspace `work/` directory (without weakening raw
/// `git`'s Layer-2 `.git` barrier).
pub fn discoverHostRepoWithEnv(
    allocator: std.mem.Allocator,
    io: Io,
    start_path: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) !git.RepoInfo {
    if (git.discoverRepoWithEnv(allocator, io, start_path, environ_map)) |info_val| {
        var info = info_val;
        if (!isLayer1BarrierRepo(allocator, io, info.host_root, info.git_dir)) {
            return info;
        }
        // Never treat the dummy non-bare `.metafs/.git` clean-shield barrier as a real host repo.
        info.deinit(allocator);
    } else |err| switch (err) {
        error.NotAGitRepo => {},
        else => return err,
    }

    const canon_cwd = realPathOwned(allocator, io, start_path) catch return error.NotAGitRepo;
    defer allocator.free(canon_cwd);

    // Strategy A: project-local structural walk `<host>/.metafs/.../<node_id>/work[/...]`.
    var cur: []const u8 = canon_cwd;
    while (cur.len > 0) {
        if (std.mem.eql(u8, Dir.path.basename(cur), ".metafs")) break;
        if (std.mem.eql(u8, Dir.path.basename(cur), "work")) {
            if (Dir.path.dirname(cur)) |node_dir| {
                const node_base = Dir.path.basename(node_dir);
                if (node_base.len > 0 and !std.mem.eql(u8, node_base, ".") and !std.mem.eql(u8, node_base, "..")) {
                    if (Dir.path.dirname(node_dir)) |ws_root_cand| {
                        if (hasValidLayer2Barrier(allocator, io, ws_root_cand)) {
                            var p: []const u8 = ws_root_cand;
                            while (p.len > 0) {
                                if (std.mem.eql(u8, Dir.path.basename(p), ".metafs")) {
                                    if (tryDiscoverHostFromMetafsDir(allocator, io, p, environ_map)) |info| {
                                        return info;
                                    }
                                    break;
                                }
                                const parent = Dir.path.dirname(p) orelse break;
                                if (std.mem.eql(u8, parent, p)) break;
                                p = parent;
                            }
                        }
                    }
                }
            }
        }
        const parent = Dir.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        cur = parent;
    }

    // Strategy B: external `--ws-root` env-assisted fallback (strictly cwd-verified).
    if (environ_map) |em| {
        const env_work = em.get("METAFS_WORK_DIR") orelse "";
        const env_bf = em.get("METAFS_BINDINGS_FILE") orelse "";
        if (env_work.len > 0 and env_bf.len > 0) {
            const canon_work = realPathOwned(allocator, io, env_work) catch return error.NotAGitRepo;
            defer allocator.free(canon_work);
            if (cmd_fs.isPathSameOrInside(canon_cwd, canon_work)) {
                const canon_bf = realPathOwned(allocator, io, env_bf) catch return error.NotAGitRepo;
                defer allocator.free(canon_bf);
                var p: []const u8 = canon_bf;
                while (p.len > 0) {
                    if (std.mem.eql(u8, Dir.path.basename(p), ".metafs")) {
                        if (tryDiscoverHostFromMetafsDir(allocator, io, p, environ_map)) |info| {
                            return info;
                        }
                        break;
                    }
                    const parent = Dir.path.dirname(p) orelse break;
                    if (std.mem.eql(u8, parent, p)) break;
                    p = parent;
                }
            }
        }
    }

    return error.NotAGitRepo;
}

pub fn openRepoContextOrErr(env: ExecEnv, cmd: []const u8) RepoCtxResult {
    return openRepoContextWithMode(env, cmd, .auto);
}

pub fn openRepoContextWithMode(env: ExecEnv, cmd: []const u8, mode: LedgerOpenMode) RepoCtxResult {
    const a = env.allocator;
    var info = discoverHostRepoWithEnv(a, env.io, env.cwd, env.environ_map) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd, "NOT_A_GIT_REPO", "current directory is not inside a git repository", false, "cd into a git repository and retry") };
    };
    defer info.deinit(a);

    const canonical_root = realPathOwned(a, env.io, info.host_root) catch {
        return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, cmd, env.dry_run, "REALPATH_FAILED", "failed to resolve repository root path", false, "verify repository directory permissions and parent path accessibility") };
    };
    defer a.free(canonical_root);

    const canonical_git_dir = realPathOwned(a, env.io, info.git_dir) catch {
        return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, cmd, env.dry_run, "REALPATH_FAILED", "failed to resolve git directory path", false, "verify .git directory or gitfile target exists and is accessible") };
    };
    defer a.free(canonical_git_dir);

    const raw_repo_store = store.projectStoreDir(a, canonical_root) catch return .{ .exit_code = .general_error };
    defer a.free(raw_repo_store);
    const local_db_plain = store.projectStateDbPath(a, raw_repo_store) catch return .{ .exit_code = .general_error };
    defer a.free(local_db_plain);

    const local_exists = blk: {
        _ = Dir.cwd().statFile(env.io, local_db_plain, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => break :blk false,
        };
        break :blk true;
    };
    if (!local_exists) {
        const legacy_hint: []const u8 = if (mode == .local_only)
            "run `metafs sys init` first"
        else blk: {
            const mh = store.resolveMetafsHome(a, env.environ_map) catch break :blk "run `metafs sys init` first";
            defer a.free(mh);
            const ldb = store.stateDbPath(a, mh) catch break :blk "run `metafs sys init` first";
            defer a.free(ldb);
            if (Dir.cwd().statFile(env.io, ldb, .{ .follow_symlinks = false })) |_| {
                break :blk "legacy ~/.metafs/state.db detected; run `metafs sys init` to initialize project-local <repo>/.metafs/";
            } else |_| break :blk "run `metafs sys init` first";
        };
        return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, cmd, env.dry_run, "REPO_NOT_INITIALIZED", "repository has not been initialized with project-local .metafs/", false, legacy_hint) };
    }

    const read_only_open = env.dry_run or mode == .auto_read_only or isProjectDbReadOnlyCmd(cmd);
    var p = (if (read_only_open)
        openProjectStoreAndDbReadOnly(a, env.io, raw_repo_store, env.dry_run)
    else
        openProjectStoreAndDb(a, env.io, raw_repo_store)) catch |err| {
        return .{ .exit_code = emitOpenHomeDbError(env, cmd, err) };
    };
    errdefer {
        p.db.close();
        a.free(p.db_path);
        a.free(p.locks);
        a.free(p.repo_store);
    }

    var repo = (store.getPrimaryRepo(a, &p.db) catch {
        return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, cmd, env.dry_run, "DB_QUERY_FAILED", "failed to query repository record from state.db", false, "run `metafs sys doctor` or verify <repo>/.metafs/state.db integrity") };
    }) orelse {
        return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, cmd, env.dry_run, "REPO_NOT_INITIALIZED", "project-local .metafs/state.db lacks repository metadata", false, "run `metafs sys init` first") };
    };
    errdefer repo.deinit(a);

    // Dynamically bind live canonical paths so `mv /a/repo /b/repo` needs zero migration!
    const new_host = a.dupe(u8, canonical_root) catch return .{ .exit_code = .general_error };
    a.free(repo.host_root_path);
    repo.host_root_path = new_host;

    const new_git = a.dupe(u8, canonical_git_dir) catch return .{ .exit_code = .general_error };
    a.free(repo.git_dir_path);
    repo.git_dir_path = new_git;

    const resolved_ws_root = store.resolveProjectPath(a, p.repo_store, repo.ws_root_path) catch return .{ .exit_code = .general_error };
    a.free(repo.ws_root_path);
    repo.ws_root_path = resolved_ws_root;

    const hl: HostLedgerOpen = if (mode == .local_only) .{
        .host_home = a.dupe(u8, p.repo_store) catch return .{ .exit_code = .general_error },
        .res_locks_dir = a.dupe(u8, p.locks) catch return .{ .exit_code = .general_error },
        .res_db_path = a.dupeZ(u8, p.db_path) catch return .{ .exit_code = .general_error },
        .res_db_opt = null,
        .peer_ro_res_db_opt = null,
        .fallback_local = true,
    } else blk: {
        const create_host_ledger = !read_only_open and isHostLedgerWriteCmd(cmd);
        break :blk openHostResourceLedgerWithOptions(a, env.io, env.environ_map, p.repo_store, p.locks, p.db_path, create_host_ledger, read_only_open, env.dry_run) catch {
            return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, cmd, env.dry_run, "DB_OPEN_FAILED", "failed to open host resource ledger", false, "check permissions on $METAFS_HOME / ~/.metafs") };
        };
    };

    return .{ .ok = .{
        .repo_store = p.repo_store,
        .metafs_home = hl.host_home,
        .locks_dir = p.locks,
        .db_path = p.db_path,
        .db = p.db,
        .repo = repo,
        .res_locks_dir = hl.res_locks_dir,
        .res_db_path = hl.res_db_path,
        .res_db_opt = hl.res_db_opt,
        .peer_ro_res_db_opt = hl.peer_ro_res_db_opt,
        .res_fallback_local = hl.fallback_local,
    } };
}

// ---------------------------------------------------------------------------
// Target & snapshot resolution (core.address + Git SoT)
// ---------------------------------------------------------------------------

pub fn emitDeletedHintOrNotFound(
    allocator: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    cmd: []const u8,
    err_code: []const u8,
    name_or_id: []const u8,
    is_seed_source: bool,
) core.ExitCode {
    var deleted_opt = store.findLatestDeletedByName(allocator, &ctx.db, ctx.repo.repo_id, name_or_id) catch null;
    defer if (deleted_opt) |*d| d.deinit(allocator);

    if (deleted_opt) |d| {
        const msg = std.fmt.allocPrint(allocator, "{s} '{s}' was deleted (former id={s}, deleted_at_ms={d})", .{
            if (is_seed_source) "seed source workspace" else "workspace",
            d.name,
            d.node_id,
            d.deleted_at_ms,
        }) catch "target workspace was deleted";
        defer if (!std.mem.eql(u8, msg, "target workspace was deleted")) allocator.free(msg);
        const hint = if (is_seed_source)
            "pass --seeds <live_tree> or --seeds none explicitly (no silent fallback)"
        else if (d.last_export_ref) |er|
            std.fmt.allocPrint(allocator, "workspace was deleted; last exported ref was {s}", .{er}) catch "run `metafs ls --deleted` to inspect deleted workspace history"
        else
            "run `metafs ls --deleted` to inspect deleted workspace history";
        defer if (!is_seed_source and d.last_export_ref != null and !std.mem.eql(u8, hint, "run `metafs ls --deleted` to inspect deleted workspace history")) allocator.free(hint);
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd, err_code, msg, false, hint);
    }

    const msg = std.fmt.allocPrint(allocator, "{s} '{s}' not found", .{
        if (is_seed_source) "seed source workspace" else "workspace",
        name_or_id,
    }) catch "target not found";
    defer if (!std.mem.eql(u8, msg, "target not found")) allocator.free(msg);
    return json_mod.emitError(
        env.stdout,
        env.stderr,
        env.json,
        .state_conflict,
        cmd,
        err_code,
        msg,
        false,
        if (is_seed_source) "pass --seeds <live_tree> or --seeds none" else "run `metafs ls --deleted` to check active and deleted workspaces",
    );
}

pub const ResolvedTree = union(enum) {
    host,
    workspace: store.WorkspaceRecord,

    pub fn deinit(self: *ResolvedTree, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .host => {},
            .workspace => |*ws| ws.deinit(allocator),
        }
    }
};

pub fn ResultOrExit(comptime T: type) type {
    return union(enum) {
        ok: T,
        exit_code: core.ExitCode,
    };
}

pub fn resolveParsedTargetPreferWs(
    allocator: std.mem.Allocator,
    ctx: *RepoCtx,
    raw: []const u8,
    parsed: core.TargetRef,
) !core.TargetRef {
    if (parsed == .snapshot and parsed.snapshot == .sha and core.address.couldBeWorkspaceName(raw)) {
        if (try store.getWorkspaceByName(allocator, &ctx.db, ctx.repo.repo_id, raw)) |ws_val| {
            var ws = ws_val;
            ws.deinit(allocator);
            return .{ .tree = .{ .ws = raw } };
        }
    }
    return parsed;
}

pub fn resolveTreeTargetOrErr(
    allocator: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    cmd: []const u8,
    raw: []const u8,
    is_seed_source: bool,
) ResultOrExit(ResolvedTree) {
    const tref = core.parseTree(raw) catch |err| switch (err) {
        error.InvalidPath => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, cmd, "INVALID_PATH", "invalid path: target", false, "pass an existing directory path") },
        else => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, cmd, "INVALID_NAME", "invalid workspace or tree reference", false, "use host, <ws>, id:<node_id>, or path:<dir>") },
    };
    return resolveParsedTreeOrErr(allocator, env, ctx, cmd, tref, is_seed_source);
}

pub fn resolveParsedTreeOrErr(
    allocator: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    cmd: []const u8,
    tref: core.TreeRef,
    is_seed_source: bool,
) ResultOrExit(ResolvedTree) {
    const missing_code: []const u8 = if (is_seed_source) "SEED_SOURCE_DELETED" else "TARGET_NOT_FOUND";
    switch (tref) {
        .host => return .{ .ok = .host },
        .ws => |name| {
            const ws_opt = store.getWorkspaceByName(allocator, &ctx.db, ctx.repo.repo_id, name) catch {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd, "DB_QUERY_FAILED", "failed to query workspace", false, "") };
            };
            if (ws_opt) |ws_val| {
                var ws = ws_val;
                hydrateWs(allocator, ctx.repo_store, &ws);
                return .{ .ok = .{ .workspace = ws } };
            }
            return .{ .exit_code = emitDeletedHintOrNotFound(allocator, env, ctx, cmd, missing_code, name, is_seed_source) };
        },
        .id => |id| {
            const ws_opt = store.getWorkspaceById(allocator, &ctx.db, id) catch {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd, "DB_QUERY_FAILED", "failed to query workspace by id", false, "") };
            };
            if (ws_opt) |ws_val| {
                var ws = ws_val;
                if (std.mem.eql(u8, ws.repo_id, ctx.repo.repo_id)) {
                    hydrateWs(allocator, ctx.repo_store, &ws);
                    return .{ .ok = .{ .workspace = ws } };
                }
                ws.deinit(allocator);
            }
            return .{ .exit_code = emitDeletedHintOrNotFound(allocator, env, ctx, cmd, missing_code, id, is_seed_source) };
        },
        .path => |raw_dir| {
            const abs_dir = if (Dir.path.isAbsolute(raw_dir))
                allocator.dupe(u8, raw_dir) catch {
                    return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd, "OOM", "out of memory", false, "") };
                }
            else
                Dir.path.join(allocator, &.{ env.cwd, raw_dir }) catch {
                    return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd, "OOM", "out of memory", false, "") };
                };
            defer allocator.free(abs_dir);

            const canon = realPathOwned(allocator, env.io, abs_dir) catch {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, cmd, "INVALID_PATH", "path:<dir> does not exist or cannot be canonicalized", false, "pass an existing workspace or host repository directory") };
            };
            defer allocator.free(canon);

            const st = Dir.cwd().statFile(env.io, canon, .{ .follow_symlinks = false }) catch {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, cmd, "INVALID_PATH", "path:<dir> is not accessible", false, "") };
            };
            if (st.kind != .directory) {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, cmd, "INVALID_PATH", "path:<dir> must be a directory", false, "") };
            }

            if (std.mem.eql(u8, canon, ctx.repo.host_root_path)) {
                return .{ .ok = .host };
            }
            const rel_canon = store.toRelProjectPath(allocator, ctx.repo_store, canon) catch null;
            defer if (rel_canon) |rc| allocator.free(rc);
            const ws_found = (if (rel_canon) |rc| (store.getWorkspaceByWorkPath(allocator, &ctx.db, rc) catch null) else null) orelse
                (store.getWorkspaceByWorkPath(allocator, &ctx.db, canon) catch null);
            if (ws_found) |ws_val| {
                var ws = ws_val;
                if (std.mem.eql(u8, ws.repo_id, ctx.repo.repo_id)) {
                    hydrateWs(allocator, ctx.repo_store, &ws);
                    return .{ .ok = .{ .workspace = ws } };
                }
                ws.deinit(allocator);
            }
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd, missing_code, "path:<dir> does not match host root or any active workspace work_path", false, "check `metafs ls` for active workspace paths") };
        },
    }
}

pub fn emitWorkspaceNotReadyError(
    allocator: std.mem.Allocator,
    env: ExecEnv,
    cmd: []const u8,
    dry_run: bool,
    role_label: []const u8,
    ws_name: []const u8,
    ws_state: core.NodeState,
) core.ExitCode {
    const msg = std.fmt.allocPrint(
        allocator,
        "{s} '{s}' is in '{s}' state (expected 'ready')",
        .{ role_label, ws_name, ws_state.asString() },
    ) catch "workspace is not in ready state";
    defer if (!std.mem.eql(u8, msg, "workspace is not in ready state")) allocator.free(msg);

    const hint_owned: ?[]u8 = switch (ws_state) {
        .corrupted => std.fmt.allocPrint(
            allocator,
            "run 'metafs sys doctor --repair' to clean up ghost state, or 'metafs rm {s} --discard-unexported' to remove it",
            .{ws_name},
        ) catch null,
        .creating, .deleting => std.fmt.allocPrint(
            allocator,
            "wait for concurrent create/rm on '{s}' to finish, or run 'metafs sys doctor --repair' if the prior process crashed",
            .{ws_name},
        ) catch null,
        .ready => null,
    };
    defer if (hint_owned) |h| allocator.free(h);
    const hint = hint_owned orelse "run 'metafs sys doctor --repair' or inspect 'metafs ls'";
    const retryable = ws_state == .creating or ws_state == .deleting;
    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, cmd, dry_run, "INVALID_STATE", msg, retryable, hint);
}

pub fn resolveWorkspaceTargetOrErr(
    allocator: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    cmd: []const u8,
    raw: []const u8,
) ResultOrExit(store.WorkspaceRecord) {
    const tree = switch (resolveTreeTargetOrErr(allocator, env, ctx, cmd, raw, false)) {
        .ok => |t| t,
        .exit_code => |code| return .{ .exit_code = code },
    };
    switch (tree) {
        .workspace => |ws| return .{ .ok = ws },
        .host => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, cmd, "INVALID_NAME", "command requires an active workspace, not host", false, "pass a workspace name or id:<node_id>") },
    }
}

pub const SnapshotResolution = struct {
    sha: [40]u8,
    origin_kind: core.OriginKind,
    source_node_id: ?[]u8 = null,
    source_name: ?[]u8 = null,
    is_host_rev: bool = false,
    requires_explicit_seeds: bool = false,

    pub fn deinit(self: *SnapshotResolution, allocator: std.mem.Allocator) void {
        if (self.source_node_id) |s| allocator.free(s);
        if (self.source_name) |s| allocator.free(s);
        self.* = undefined;
    }
};

fn emitGitRevError(env: ExecEnv, cmd: []const u8, err: anyerror, raw: []const u8) core.ExitCode {
    return switch (err) {
        error.AmbiguousSha => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd, "AMBIGUOUS_SHA", "short commit SHA is ambiguous; provide more hex characters", false, raw),
        error.InvalidRef => json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, cmd, "INVALID_SELECTOR", "invalid git revision selector", false, ""),
        error.SnapshotNotFound => json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd, "SNAPSHOT_NOT_FOUND", "snapshot commit not found", false, "verify commit SHA or run `metafs refs`"),
        else => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd, "GIT_FAILED", "failed to resolve git revision", false, ""),
    };
}

fn resolveWorkspaceSelectorSha(
    allocator: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    cmd: []const u8,
    ws: *const store.WorkspaceRecord,
    sel: core.Selector,
) ResultOrExit([40]u8) {
    switch (sel) {
        .base => {
            return .{ .ok = git.parseShaHex(ws.base_commit_sha) orelse {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd, "MISSING_BASE", "workspace lacks a valid base_commit_sha", false, "run `metafs sys doctor`") };
            } };
        },
        .cursor => {
            return .{ .ok = git.parseShaHex(ws.cursor_commit_sha) orelse {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd, "INVALID_STATE", "workspace lacks a valid cursor_commit_sha", false, "run `metafs sys doctor`") };
            } };
        },
        .tip => {
            const head_ref = git.formatHeadRef(allocator, ws.node_id) catch {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd, "OOM", "out of memory", false, "") };
            };
            defer allocator.free(head_ref);
            if (git.readRefIfExists(allocator, env.io, ctx.repo.git_dir_path, head_ref, env.environ_map) catch null) |hsha| {
                return .{ .ok = hsha };
            }
            return .{ .ok = git.parseShaHex(ws.base_commit_sha) orelse {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd, "MISSING_BASE", "workspace lacks a valid base_commit_sha", false, "") };
            } };
        },
        .ckpt => |seq| {
            const seq_i64 = std.math.cast(i64, seq) orelse {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, cmd, "INVALID_SELECTOR", "checkpoint sequence overflows integer range", false, "") };
            };
            if (store.getSnapshotCacheBySeq(allocator, &ctx.db, ws.node_id, seq_i64) catch null) |rec_val| {
                var rec = rec_val;
                defer rec.deinit(allocator);
                if (git.parseShaHex(rec.git_commit_sha)) |sha| return .{ .ok = sha };
            }
            // Git-SoT fallback if snapshot_cache has not been rebuilt.
            var rebuilt = git.walkOwnedCommitsForRebuild(allocator, env.io, ctx.repo.git_dir_path, ws.node_id, env.environ_map) catch {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd, "SNAPSHOT_NOT_FOUND", "checkpoint not found in cache or Git history", false, "run `metafs sys doctor --rebuild-cache`") };
            };
            defer rebuilt.deinit(allocator);
            for (rebuilt.snapshots) |s| {
                if (s.seq == seq) return .{ .ok = s.sha };
            }
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd, "SNAPSHOT_NOT_FOUND", "checkpoint sequence not found for workspace", false, "run `metafs sys doctor --rebuild-cache` if cache is stale") };
        },
        .git_rev => {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, cmd, "INVALID_SELECTOR", "git revision selector is only allowed on host@<rev>", false, "use base, cursor, tip, or ckpt-N") };
        },
    }
}

pub fn resolveSnapshotTargetOrErr(
    allocator: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    cmd: []const u8,
    raw: []const u8,
) ResultOrExit(SnapshotResolution) {
    const sref = core.parseSnapshot(raw) catch |err| switch (err) {
        error.InvalidSelector => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, cmd, "INVALID_SELECTOR", "invalid snapshot selector", false, "use <ws>@<base|cursor|tip|ckpt-N>, host@<git-rev>, pin:<name>, or <sha>") },
        else => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, cmd, "INVALID_REF", "invalid snapshot reference", false, "use <ws>@<sel>, host@<git-rev>, pin:<name>, or 7..40 lowercase hex SHA") },
    };
    return resolveParsedSnapshotOrErr(allocator, env, ctx, cmd, sref);
}

pub fn resolveParsedSnapshotOrErr(
    allocator: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    cmd: []const u8,
    sref: core.SnapshotRef,
) ResultOrExit(SnapshotResolution) {
    switch (sref) {
        .pin => |pin_name| {
            const ref_name = git.formatUserPinRef(allocator, pin_name) catch return .{ .exit_code = .general_error };
            defer allocator.free(ref_name);
            const sha = (git.readRefIfExists(allocator, env.io, ctx.repo.git_dir_path, ref_name, env.environ_map) catch {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd, "GIT_FAILED", "failed to read pin ref", false, "") };
            }) orelse {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd, "PIN_NOT_FOUND", "pin ref does not exist", false, "run `metafs refs --pins` to inspect user pins") };
            };
            return .{ .ok = .{
                .sha = sha,
                .origin_kind = .pin,
                .requires_explicit_seeds = true,
            } };
        },
        .sha => |sha_str| {
            const sha = git.resolveGitRev(allocator, env.io, ctx.repo.git_dir_path, sha_str, env.environ_map) catch |err| {
                return .{ .exit_code = emitGitRevError(env, cmd, err, sha_str) };
            };
            return .{ .ok = .{
                .sha = sha,
                .origin_kind = .snapshot,
                .requires_explicit_seeds = true,
            } };
        },
        .at => |at| {
            switch (at.tree) {
                .host => {
                    const rev = switch (at.sel) {
                        .git_rev => |r| r,
                        else => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, cmd, "INVALID_SELECTOR", "host@ requires a git revision expression", false, "use host@HEAD, host@<branch>, or host@<sha>") },
                    };
                    const sha = git.resolveGitRev(allocator, env.io, ctx.repo.git_dir_path, rev, env.environ_map) catch |err| {
                        return .{ .exit_code = emitGitRevError(env, cmd, err, rev) };
                    };
                    const sname = allocator.dupe(u8, "host") catch return .{ .exit_code = .general_error };
                    return .{ .ok = .{
                        .sha = sha,
                        .origin_kind = .snapshot,
                        .source_name = sname,
                        .is_host_rev = true,
                        .requires_explicit_seeds = false,
                    } };
                },
                else => {
                    var tree = switch (resolveParsedTreeOrErr(allocator, env, ctx, cmd, at.tree, false)) {
                        .ok => |t| t,
                        .exit_code => |code| return .{ .exit_code = code },
                    };
                    defer tree.deinit(allocator);
                    const ws = &tree.workspace;
                    const sha = switch (resolveWorkspaceSelectorSha(allocator, env, ctx, cmd, ws, at.sel)) {
                        .ok => |s| s,
                        .exit_code => |code| return .{ .exit_code = code },
                    };
                    const nid = allocator.dupe(u8, ws.node_id) catch return .{ .exit_code = .general_error };
                    errdefer allocator.free(nid);
                    const sname = allocator.dupe(u8, ws.name) catch return .{ .exit_code = .general_error };
                    return .{ .ok = .{
                        .sha = sha,
                        .origin_kind = .snapshot,
                        .source_node_id = nid,
                        .source_name = sname,
                        .is_host_rev = false,
                        .requires_explicit_seeds = false,
                    } };
                },
            }
        },
    }
}

/// Refreshes `<node_dir>/ro-gitdir/` inside `NodeLock(ws)`. Never fails the caller;
/// records `ro-gitdir/` in `effects.runtime_paths` on `.ok`, or degradation + warning on error.
/// Returns owned canonical `ro_git_dir` path on `.ok`, or `null` on `.stale`/`.unavailable`.
pub fn refreshRoGitDirLocked(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *const RepoCtx,
    ws: *const store.WorkspaceRecord,
    base_environ: *const std.process.Environ.Map,
    effects: ?*core.EffectsBuilder,
    owned_strings: ?*std.ArrayList([]u8),
    warnings: ?*std.ArrayList([]u8),
) ?[]u8 {
    const node_dir = Dir.path.dirname(ws.work_path) orelse (store.projectNodeDir(allocator, ctx.repo.ws_root_path, ws.node_id) catch return null);
    const actual_node_dir = node_dir;

    const common_git_dir = git.resolveCommonGitDir(allocator, io, ctx.repo.git_dir_path, base_environ) catch |err| {
        const msg = std.fmt.allocPrint(allocator, "failed to resolve common_git_dir for ro-gitdir: {s}", .{@errorName(err)}) catch return null;
        if (owned_strings) |os| {
            os.append(allocator, msg) catch {
                allocator.free(msg);
                return null;
            };
            if (effects) |ef| ef.addDegradation(allocator, .{ .code = "RO_GITDIR_UNAVAILABLE", .message = msg }) catch {};
            if (warnings) |wl| {
                const wd = allocator.dupe(u8, msg) catch return null;
                wl.append(allocator, wd) catch allocator.free(wd);
            }
        } else {
            if (warnings) |wl| wl.append(allocator, msg) catch allocator.free(msg) else allocator.free(msg);
        }
        return null;
    };
    defer allocator.free(common_git_dir);

    switch (git_shim.ensureRoGitDir(allocator, io, actual_node_dir, ws.cursor_commit_sha, common_git_dir)) {
        .ok => |canon_ro| {
            if (effects) |ef| {
                ef.addFacet(allocator, .runtime) catch {};
                if (owned_strings) |os| {
                    if (ownStr(allocator, os, canon_ro)) |s| {
                        ef.addRuntimePath(allocator, s) catch {};
                    } else |_| {}
                }
            }
            return canon_ro;
        },
        .stale => |st| {
            if (effects) |ef| {
                if (owned_strings) |os| {
                    if (ownStr(allocator, os, st.message)) |s| {
                        ef.addDegradation(allocator, .{ .code = st.code, .message = s }) catch {};
                    } else |_| {}
                }
            }
            if (warnings) |wl| {
                const wd = allocator.dupe(u8, st.message) catch return null;
                wl.append(allocator, wd) catch allocator.free(wd);
            }
            return null;
        },
        .unavailable => |un| {
            if (effects) |ef| {
                if (owned_strings) |os| {
                    if (ownStr(allocator, os, un.message)) |s| {
                        ef.addDegradation(allocator, .{ .code = un.code, .message = s }) catch {};
                    } else |_| {}
                }
            }
            if (warnings) |wl| {
                const wd = allocator.dupe(u8, un.message) catch return null;
                wl.append(allocator, wd) catch allocator.free(wd);
            }
            return null;
        },
    }
}

pub fn makeGitEnv(
    git_dir: []const u8,
    work_tree: []const u8,
    index_file: []const u8,
    base_env: *const std.process.Environ.Map,
    ephemeral_excludes: []const []const u8,
) git.GitEnv {
    return .{
        .git_dir = git_dir,
        .work_tree = work_tree,
        .index_file = index_file,
        .check_stat_minimal = true,
        .base_environ = base_env,
        .ephemeral_excludes = ephemeral_excludes,
    };
}

pub const NodeEphemeralExcludes = struct {
    rows: []store.PolicyEntryRecord,
    patterns: [][]const u8,

    pub fn deinit(self: *NodeEphemeralExcludes, allocator: std.mem.Allocator) void {
        allocator.free(self.patterns);
        store.freeRecords(store.PolicyEntryRecord, allocator, self.rows);
    }
};

pub fn loadNodeEphemeralExcludes(
    allocator: std.mem.Allocator,
    db: *store.Db,
    node_id: []const u8,
) !NodeEphemeralExcludes {
    const rows = try store.listPolicyEntries(allocator, db, node_id);
    errdefer store.freeRecords(store.PolicyEntryRecord, allocator, rows);

    var pats: std.ArrayList([]const u8) = .empty;
    errdefer pats.deinit(allocator);
    for (rows) |r| {
        if (r.policy == .ephemeral) {
            try pats.append(allocator, r.rel_path);
        }
    }
    return .{
        .rows = rows,
        .patterns = try pats.toOwnedSlice(allocator),
    };
}

fn checkActiveBuildLeasesReadOnlyDb(
    allocator: std.mem.Allocator,
    db: *store.Db,
    owner_token_opt: ?[]const u8,
) !bool {
    const rows = try store.listActiveBuildSlotsReadOnly(allocator, db);
    defer store.freeRecords(store.BuildSlotLeaseRecord, allocator, rows);
    for (rows) |s| {
        if (owner_token_opt) |want| {
            const tok = s.owner_token orelse continue;
            if (!std.mem.eql(u8, tok, want)) continue;
        }
        if (store.isLeaseRecordAlive(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms)) {
            return true;
        }
    }
    if (store.listActiveResourceLocksReadOnly(allocator, db) catch null) |lrows| {
        defer store.freeRecords(store.ResourceLockRecord, allocator, lrows);
        for (lrows) |lr| {
            if (owner_token_opt) |want| {
                const tok = lr.owner_token orelse continue;
                if (!std.mem.eql(u8, tok, want)) continue;
            }
            if (store.isLeaseRecordAlive(lr.holder_pid, lr.pid_start_time_ms, lr.holder_pgid, lr.pgid_start_time_ms)) {
                return true;
            }
        }
    }
    return false;
}

fn checkActiveBuildLeasesLockedDb(
    allocator: std.mem.Allocator,
    io: Io,
    db: *store.Db,
    locks_dir: []const u8,
    owner_token_opt: ?[]const u8,
) !bool {
    var slock = try store.BuildSlotsLock.acquire(io, locks_dir);
    defer slock.release();
    try db.beginImmediate();
    var tx_ok = false;
    defer if (!tx_ok) db.rollback();
    _ = store.reclaimDeadBuildSlots(allocator, db) catch {};
    _ = store.reclaimDeadResourceLocks(allocator, db) catch {};
    const busy = if (owner_token_opt) |tok|
        (try store.hasActiveBuildLeases(db, tok)) or (store.hasActiveResourceLocks(db, tok) catch false)
    else blk: {
        const rows = try store.listActiveBuildSlots(allocator, db);
        defer store.freeRecords(store.BuildSlotLeaseRecord, allocator, rows);
        if (rows.len > 0) break :blk true;
        if (store.listActiveResourceLocks(allocator, db) catch null) |lrows| {
            defer store.freeRecords(store.ResourceLockRecord, allocator, lrows);
            break :blk lrows.len > 0;
        }
        break :blk false;
    };
    try db.commit();
    tx_ok = true;
    return busy;
}

/// Checks `owner_token_opt` (or any lease if null) against the peer ledger only
/// (without holding primary `BuildSlotsLock`, preventing lock/tx nesting).
pub fn hasActivePeerBuildLeases(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *RepoCtx,
    owner_token_opt: ?[]const u8,
    do_reclaim_locked: bool,
) !bool {
    if (ctx.hasDistinctLocalPeer()) {
        if (do_reclaim_locked) {
            return try checkActiveBuildLeasesLockedDb(allocator, io, &ctx.db, ctx.locks_dir, owner_token_opt);
        }
        return try checkActiveBuildLeasesReadOnlyDb(allocator, &ctx.db, owner_token_opt);
    }
    if (ctx.peer_ro_res_db_opt) |*pdb| {
        return checkActiveBuildLeasesReadOnlyDb(allocator, pdb, owner_token_opt) catch false;
    }
    return false;
}

/// Checks `owner_token` across BOTH primary `ctx.resDb()` and peer ledger (sequentially, zero lock nesting).
pub fn hasActiveBuildLeasesComposite(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *RepoCtx,
    owner_token: []const u8,
    do_reclaim_locked: bool,
) !bool {
    if (do_reclaim_locked) {
        if (try checkActiveBuildLeasesLockedDb(allocator, io, ctx.resDb(), ctx.res_locks_dir, owner_token)) return true;
    } else {
        if (try checkActiveBuildLeasesReadOnlyDb(allocator, ctx.resDb(), owner_token)) return true;
    }
    return try hasActivePeerBuildLeases(allocator, io, ctx, owner_token, do_reclaim_locked);
}
