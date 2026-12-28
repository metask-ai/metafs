//! CLI v2 command handlers integrating `core`, `store`, `cow`, `git`, and `adapter`
//! (`docs/RFC_V2_DOMAIN_MODEL.md`, `docs/JSON_SCHEMA_V2.md`).
//! Every allocation is explicitly freed via `defer`/`errdefer` so tests pass under
//! `std.testing.allocator` with zero leaks.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const adapter = @import("adapter");
const args_mod = @import("args.zig");
const json_mod = @import("json.zig");
const exec_env = @import("exec_env.zig");
const git_shim = @import("git_shim.zig");
const bindings_cli = @import("bindings.zig");
const barrier = @import("barrier.zig");

const Io = std.Io;
const Dir = Io.Dir;

/// Test-only one-shot crash points for real production failpoint recovery testing.
/// Compiled away to `void` in non-test builds (zero runtime overhead).
pub const TestFailpoint = enum {
    none,
    create_after_base_frozen,
    create_host_clone_window_drift,
    snap_after_ref_written,
    restore_after_cursor_next_pinned,
    restore_after_cursor_committed,
    rm_after_deleting_committed,
};
pub var test_failpoint: if (builtin.is_test) TestFailpoint else void = if (builtin.is_test) .none else {};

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

fn copyIndexViaCow(_: Io, src: []const u8, dst: []const u8) anyerror!void {
    try cow.cloneFilePreserveMtime(src, dst);
}

fn fsTypeFromProbe(probe: cow.FsProbe) store.FsType {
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
    res_fallback_local: bool = false,

    pub fn resDb(self: *RepoCtx) *store.Db {
        if (self.res_db_opt) |*rdb| return rdb;
        return &self.db;
    }

    pub fn deinit(self: *RepoCtx, allocator: std.mem.Allocator) void {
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

const CreateCloneTreePayload = struct {
    seq: u64 = 0,
    git_ref: []const u8,
    expected_old_sha: []const u8,
    host_alloc_token: []const u8,
};

const CreateBaseFrozenPayload = struct {
    seq: u64 = 0,
    git_ref: []const u8,
    expected_old_sha: []const u8,
    proposed_sha: []const u8,
    host_alloc_token: []const u8,
};

const SnapWritePayload = struct {
    seq: u64,
    git_ref: []const u8,
    expected_old_sha: []const u8,
    parent_sha: []const u8,
    pin_ref: ?[]const u8 = null,
    pin_sha: ?[]const u8 = null,
    message: []const u8,
};

const SnapRefWrittenPayload = struct {
    seq: u64,
    git_ref: []const u8,
    expected_old_sha: []const u8,
    proposed_sha: []const u8,
    parent_sha: []const u8,
    pin_ref: ?[]const u8 = null,
    pin_sha: ?[]const u8 = null,
    message: []const u8,
};

const RestoreOpPayload = struct {
    cursor_ref: []const u8,
    cursor_next_ref: []const u8,
    old_sha: []const u8,
    new_sha: []const u8,
    external: bool,
};

const ExportSnapshotPayload = struct {
    git_ref: []const u8,
    proposed_sha: []const u8,
    message: []const u8,
};

const ExportBranchPayload = struct {
    git_ref: []const u8,
    expected_old_sha: []const u8,
    message: []const u8,
};

const RmDeletingPayload = struct {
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

fn serializeCreateCloneTree(allocator: std.mem.Allocator, payload: CreateCloneTreePayload) ![]u8 {
    try core.rv.require(payload.host_alloc_token.len > 0, "create_payload_requires_host_token");
    try core.rv.require(isMetafsRefPrefix(payload.git_ref), "create_payload_requires_metafs_ref");
    try core.rv.require(core.isFullHexSha(payload.expected_old_sha), "create_payload_requires_40hex_old_sha");
    return serializeTypedPayload(allocator, payload);
}

fn serializeCreateBaseFrozen(allocator: std.mem.Allocator, payload: CreateBaseFrozenPayload) ![]u8 {
    try core.rv.require(payload.host_alloc_token.len > 0, "create_frozen_requires_host_token");
    try core.rv.require(isMetafsRefPrefix(payload.git_ref), "create_frozen_requires_metafs_ref");
    try core.rv.require(core.isFullHexSha(payload.expected_old_sha), "create_frozen_requires_40hex_old_sha");
    try core.rv.require(core.isFullHexSha(payload.proposed_sha), "create_frozen_requires_40hex_proposed_sha");
    return serializeTypedPayload(allocator, payload);
}

fn serializeSnapWrite(allocator: std.mem.Allocator, payload: SnapWritePayload) ![]u8 {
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

fn serializeSnapRefWritten(allocator: std.mem.Allocator, payload: SnapRefWrittenPayload) ![]u8 {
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

fn serializeRestoreOp(allocator: std.mem.Allocator, payload: RestoreOpPayload) ![]u8 {
    try core.rv.require(isMetafsRefPrefix(payload.cursor_ref), "restore_cursor_ref_requires_metafs_ref");
    try core.rv.require(isMetafsRefPrefix(payload.cursor_next_ref), "restore_cursor_next_ref_requires_metafs_ref");
    try core.rv.require(core.isFullHexSha(payload.old_sha), "restore_old_sha_requires_40hex");
    try core.rv.require(core.isFullHexSha(payload.new_sha), "restore_new_sha_requires_40hex");
    return serializeTypedPayload(allocator, payload);
}

fn serializeExportSnapshot(allocator: std.mem.Allocator, payload: ExportSnapshotPayload) ![]u8 {
    try core.rv.require(isRefsPrefix(payload.git_ref), "export_snap_requires_refs_prefix");
    try core.rv.require(core.isFullHexSha(payload.proposed_sha), "export_snap_requires_40hex_sha");
    return serializeTypedPayload(allocator, payload);
}

fn serializeExportBranch(allocator: std.mem.Allocator, payload: ExportBranchPayload) ![]u8 {
    try core.rv.require(isRefsPrefix(payload.git_ref), "export_branch_requires_refs_prefix");
    try core.rv.require(core.isFullHexSha(payload.expected_old_sha), "export_branch_requires_40hex_old_sha");
    return serializeTypedPayload(allocator, payload);
}

fn serializeRmDeleting(allocator: std.mem.Allocator, payload: RmDeletingPayload) ![]u8 {
    if (payload.host_alloc_token) |tok| {
        try core.rv.require(tok.len > 0, "rm_host_token_non_empty");
    }
    return serializeTypedPayload(allocator, payload);
}

const HostLedgerOpen = struct {
    host_home: []u8,
    res_locks_dir: []u8,
    res_db_path: [:0]u8,
    res_db_opt: ?store.Db,
    fallback_local: bool,
};

fn openHostResourceLedger(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    repo_store: []const u8,
    repo_locks_dir: []const u8,
    repo_db_path: [:0]const u8,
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
        .fallback_local = true,
    };
}

fn openProjectStoreAndDb(
    allocator: std.mem.Allocator,
    io: Io,
    raw_repo_store: []const u8,
) !struct {
    repo_store: []u8,
    locks: []u8,
    db_path: [:0]u8,
    db: store.Db,
} {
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

fn loadOptionalHostResourcesConfig(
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

fn flattenPoolItemToSlots(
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

fn serializeSlotsKvJson(allocator: std.mem.Allocator, items: []const core.SlotKv) ![]u8 {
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

fn emitOpenHomeDbError(env: ExecEnv, cmd: []const u8, err: anyerror) core.ExitCode {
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

pub fn openRepoContextOrErr(env: ExecEnv, cmd: []const u8) RepoCtxResult {
    const a = env.allocator;
    var info = git.discoverRepoWithEnv(a, env.io, env.cwd, env.environ_map) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd, "NOT_A_GIT_REPO", "current directory is not inside a git repository", false, "cd into a git repository and retry") };
    };
    defer info.deinit(a);

    const canonical_root = realPathOwned(a, env.io, info.host_root) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd, "REALPATH_FAILED", "failed to resolve repository root path", false, "") };
    };
    defer a.free(canonical_root);

    const canonical_git_dir = realPathOwned(a, env.io, info.git_dir) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd, "REALPATH_FAILED", "failed to resolve git directory path", false, "") };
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
        const legacy_hint: []const u8 = blk: {
            const mh = store.resolveMetafsHome(a, env.environ_map) catch break :blk "run `metafs sys init` first";
            defer a.free(mh);
            const ldb = store.stateDbPath(a, mh) catch break :blk "run `metafs sys init` first";
            defer a.free(ldb);
            if (Dir.cwd().statFile(env.io, ldb, .{ .follow_symlinks = false })) |_| {
                break :blk "legacy ~/.metafs/state.db detected; run `metafs sys init` to initialize project-local <repo>/.metafs/";
            } else |_| break :blk "run `metafs sys init` first";
        };
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd, "REPO_NOT_INITIALIZED", "repository has not been initialized with project-local .metafs/", false, legacy_hint) };
    }

    var p = openProjectStoreAndDb(a, env.io, raw_repo_store) catch |err| {
        return .{ .exit_code = emitOpenHomeDbError(env, cmd, err) };
    };
    errdefer {
        p.db.close();
        a.free(p.db_path);
        a.free(p.locks);
        a.free(p.repo_store);
    }

    var repo = (store.getPrimaryRepo(a, &p.db) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd, "DB_QUERY_FAILED", "failed to query repository record", false, "") };
    }) orelse {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd, "REPO_NOT_INITIALIZED", "project-local .metafs/state.db lacks repository metadata", false, "run `metafs sys init` first") };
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

    const hl = openHostResourceLedger(a, env.io, env.environ_map, p.repo_store, p.locks, p.db_path) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd, "DB_OPEN_FAILED", "failed to open host resource ledger", false, "") };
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
        .res_fallback_local = hl.fallback_local,
    } };
}

// ---------------------------------------------------------------------------
// Target & snapshot resolution (core.address + Git SoT)
// ---------------------------------------------------------------------------

fn emitDeletedHintOrNotFound(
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

fn resolveParsedTargetPreferWs(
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

fn resolveParsedTreeOrErr(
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

fn resolveParsedSnapshotOrErr(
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

fn hasActiveEphemeralRule(rules: []const core.PolicyRule, norm_target: []const u8) bool {
    for (rules) |r| {
        if (r.policy == .ephemeral and std.mem.eql(u8, normalizeRuleKey(r.rel_pattern), norm_target)) {
            return true;
        }
    }
    return false;
}

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

const LoadedPolicy = struct {
    parsed_cfg: ?std.json.Parsed(core.MetafsConfig),
    enabled_adapters: [][]u8,
    repo_excludes: [][]u8,
    composed: adapter.OwnedCompiledPolicy,
    rules: []core.PolicyRule,
    policy_entries: []store.PolicyEntryInput,
    ephemeral_patterns: [][]const u8,
    seed_include: []const []const u8,
    warnings: std.ArrayList([]u8) = .empty,

    fn deinit(self: *LoadedPolicy, allocator: std.mem.Allocator) void {
        for (self.warnings.items) |w| allocator.free(w);
        self.warnings.deinit(allocator);
        allocator.free(self.ephemeral_patterns);
        allocator.free(self.policy_entries);
        allocator.free(self.rules);
        self.composed.deinit(allocator);
        adapter.deinitAdapterIds(allocator, self.repo_excludes);
        adapter.deinitAdapterIds(allocator, self.enabled_adapters);
        if (self.parsed_cfg) |*p| p.deinit();
    }

    fn cfgValue(self: *const LoadedPolicy) core.MetafsConfig {
        return if (self.parsed_cfg) |p| p.value else .{};
    }
};

fn normalizeRuleKey(raw: []const u8) []const u8 {
    var p = raw;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    while (p.len > 0 and p[0] == '/') p = p[1..];
    while (p.len > 0 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    return p;
}

fn upsertRuleCopy(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(core.PolicyRule),
    rule: core.PolicyRule,
) !void {
    const key = normalizeRuleKey(rule.rel_pattern);
    if (key.len == 0 or std.mem.eql(u8, key, ".")) return;
    if (std.mem.eql(u8, key, ".git") and list.items.len > 0) return;
    for (list.items) |*existing| {
        if (std.mem.eql(u8, normalizeRuleKey(existing.rel_pattern), key)) {
            existing.* = rule;
            return;
        }
    }
    try list.append(allocator, rule);
}

fn rebuildPolicyDerivedSlices(allocator: std.mem.Allocator, lp: *LoadedPolicy) !void {
    var entries: std.ArrayList(store.PolicyEntryInput) = .empty;
    errdefer entries.deinit(allocator);
    var eph_list: std.ArrayList([]const u8) = .empty;
    errdefer eph_list.deinit(allocator);

    for (lp.rules) |r| {
        const norm = normalizeRuleKey(r.rel_pattern);
        if (norm.len == 0) continue;
        const kind: store.PolicyEntryKind = if (std.mem.indexOfAny(u8, norm, "*?") != null)
            .pattern
        else if (std.mem.endsWith(u8, r.rel_pattern, "/"))
            .dir
        else
            .pattern;
        try entries.append(allocator, .{
            .rel_path = norm,
            .entry_kind = kind,
            .policy = r.policy,
            .placement = r.placement,
            .seed_mode = r.seed_mode,
            .source_rule = r.source_rule,
        });
        if (r.policy == .ephemeral) {
            try eph_list.append(allocator, r.rel_pattern);
        }
    }

    allocator.free(lp.policy_entries);
    allocator.free(lp.ephemeral_patterns);
    lp.policy_entries = try entries.toOwnedSlice(allocator);
    lp.ephemeral_patterns = try eph_list.toOwnedSlice(allocator);
}

fn loadComposedPolicy(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    default_adapters_json: []const u8,
    default_excludes_json: []const u8,
    explicit_config_opt: ?[]const u8,
    extra_excludes: []const []const u8,
) !LoadedPolicy {
    var parsed_cfg = try exec_env.loadMetafsConfig(allocator, io, host_root, explicit_config_opt);
    errdefer if (parsed_cfg) |*p| p.deinit();
    const cfg: core.MetafsConfig = if (parsed_cfg) |p| p.value else .{};

    const enabled_adapters = try exec_env.resolveAdaptersForRepo(allocator, io, host_root, default_adapters_json, &cfg);
    errdefer adapter.deinitAdapterIds(allocator, enabled_adapters);

    const repo_excludes = try exec_env.decodeStringListJson(allocator, default_excludes_json);
    errdefer adapter.deinitAdapterIds(allocator, repo_excludes);

    const empty_cfg: core.MetafsConfig = .{ .adapters = cfg.adapters };
    var composed = try adapter.composePolicyRules(allocator, enabled_adapters, &empty_cfg, &.{});
    errdefer composed.deinit(allocator);

    var rules: std.ArrayList(core.PolicyRule) = .empty;
    errdefer rules.deinit(allocator);
    for (composed.rules) |r| {
        try upsertRuleCopy(allocator, &rules, r);
    }
    for (repo_excludes) |pat| {
        try upsertRuleCopy(allocator, &rules, .{
            .rel_pattern = pat,
            .policy = .ephemeral,
            .source_rule = "repo:default_exclude",
            .placement = .in_work_tree,
            .seed_mode = .empty,
        });
    }
    for (cfg.paths.seed_include) |pat| {
        try upsertRuleCopy(allocator, &rules, .{
            .rel_pattern = pat,
            .policy = .cow,
            .source_rule = "config:.metafs.json",
            .placement = .in_work_tree,
            .seed_mode = .cow_from_parent,
        });
    }
    for (cfg.paths.ephemeral_exclude) |pat| {
        try upsertRuleCopy(allocator, &rules, .{
            .rel_pattern = pat,
            .policy = .ephemeral,
            .source_rule = "config:.metafs.json",
            .placement = .in_work_tree,
            .seed_mode = .empty,
        });
    }
    for (extra_excludes) |pat| {
        try upsertRuleCopy(allocator, &rules, .{
            .rel_pattern = pat,
            .policy = .ephemeral,
            .source_rule = "cli:--exclude",
            .placement = .in_work_tree,
            .seed_mode = .empty,
        });
    }

    var lp: LoadedPolicy = .{
        .parsed_cfg = parsed_cfg,
        .enabled_adapters = enabled_adapters,
        .repo_excludes = repo_excludes,
        .composed = composed,
        .rules = try rules.toOwnedSlice(allocator),
        .policy_entries = &.{},
        .ephemeral_patterns = &.{},
        .seed_include = cfg.paths.seed_include,
    };
    errdefer {
        allocator.free(lp.ephemeral_patterns);
        allocator.free(lp.policy_entries);
        allocator.free(lp.rules);
    }
    try rebuildPolicyDerivedSlices(allocator, &lp);
    return lp;
}

const ReconcileError = error{TrackedPathExcluded} || std.mem.Allocator.Error;

fn reconcilePolicyWithTrackedFiles(
    allocator: std.mem.Allocator,
    lp: *LoadedPolicy,
    tracked_files: []const []u8,
    conflict_msg_out: *?[]u8,
) ReconcileError!void {
    if (tracked_files.len == 0) return;

    var kept: std.ArrayList(core.PolicyRule) = .empty;
    errdefer kept.deinit(allocator);
    var changed = false;

    for (lp.rules) |r| {
        if (r.policy != .ephemeral or r.seed_mode == .cow_from_parent) {
            try kept.append(allocator, r);
            continue;
        }
        const one = [_]core.PolicyRule{r};
        const one_pol: core.CompiledPolicy = .{ .rules = &one };
        var hit: ?[]const u8 = null;
        for (tracked_files) |tp| {
            if (cow.policy.isExcluded(tp, &one_pol)) {
                hit = tp;
                break;
            }
        }
        if (hit) |tp| {
            if (std.mem.startsWith(u8, r.source_rule, "adapter:")) {
                changed = true;
                if (std.fmt.allocPrint(allocator, "dropped adapter ephemeral rule '{s}' ({s}) colliding with tracked file '{s}'", .{ r.rel_pattern, r.source_rule, tp })) |w| {
                    lp.warnings.append(allocator, w) catch allocator.free(w);
                } else |_| {}
                continue;
            }
            conflict_msg_out.* = std.fmt.allocPrint(allocator, "explicit exclude rule '{s}' ({s}) collides with tracked file '{s}'", .{ r.rel_pattern, r.source_rule, tp }) catch null;
            return error.TrackedPathExcluded;
        }
        try kept.append(allocator, r);
    }

    if (changed) {
        allocator.free(lp.rules);
        lp.rules = try kept.toOwnedSlice(allocator);
        try rebuildPolicyDerivedSlices(allocator, lp);
    } else {
        kept.deinit(allocator);
    }
}

fn validateSafeRelPath(raw_rel: []const u8) bool {
    if (raw_rel.len == 0 or raw_rel[0] == '/') return false;
    if (std.mem.indexOfScalar(u8, raw_rel, 0) != null) return false;
    var it = std.mem.splitScalar(u8, raw_rel, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return false;
    }
    return true;
}

fn openOrCreateParentDirNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) !struct { dir: Dir, owned: bool, leaf: []const u8 } {
    if (!validateSafeRelPath(rel_path)) return error.InvalidPath;
    var count: usize = 0;
    var cit = std.mem.splitScalar(u8, rel_path, '/');
    while (cit.next()) |_| count += 1;

    var cur = root_dir;
    var owned = false;
    errdefer if (owned) cur.close(io);

    var it = std.mem.splitScalar(u8, rel_path, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        if (idx + 1 < count) {
            cur.createDir(io, comp, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
            const next = try cur.openDir(io, comp, .{ .follow_symlinks = false });
            if (owned) cur.close(io);
            cur = next;
            owned = true;
        } else {
            return .{ .dir = cur, .owned = owned, .leaf = comp };
        }
    }
    return error.InvalidPath;
}

fn relPathMatchesAnyTreeFile(rel_dir: []const u8, tree_files: []const []u8) bool {
    const norm = normalizeRuleKey(rel_dir);
    if (norm.len == 0) return false;
    for (tree_files) |tf| {
        if (std.mem.eql(u8, tf, norm)) return true;
        if (tf.len > norm.len and std.mem.startsWith(u8, tf, norm) and tf[norm.len] == '/') return true;
        if (norm.len > tf.len and std.mem.startsWith(u8, norm, tf) and norm[tf.len] == '/') return true;
    }
    return false;
}

fn formatNestedGitHint(allocator: std.mem.Allocator, paths: [][]u8) ![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try aw.writer.writeAll("nested .git detected inside workspace: ");
    const shown = @min(paths.len, 5);
    for (paths[0..shown], 0..) |p, i| {
        if (i > 0) try aw.writer.writeAll(", ");
        try aw.writer.writeAll(p);
    }
    if (paths.len > shown) {
        try aw.writer.print(" (+{d} more)", .{paths.len - shown});
    }
    return aw.toOwnedSlice();
}

const PolicySkipCtx = struct {
    compiled: *const core.CompiledPolicy,
};

fn skipDirByPolicy(raw_ctx: *const anyopaque, rel_dir: []const u8) bool {
    const ctx: *const PolicySkipCtx = @ptrCast(@alignCast(raw_ctx));
    return cow.policy.isExcluded(rel_dir, ctx.compiled);
}

fn isAdapterEnabled(enabled: []const []u8, target: []const u8) bool {
    for (enabled) |id| {
        if (std.mem.eql(u8, id, target)) return true;
    }
    return false;
}

fn setPolicySeedMode(entries: []store.PolicyEntryInput, norm_path: []const u8, mode: core.SeedMode) void {
    for (entries) |*e| {
        if (std.mem.eql(u8, normalizeRuleKey(e.rel_path), norm_path)) {
            e.seed_mode = mode;
        }
    }
}

fn refreshFileMtimeNoFollow(io: Io, root_dir: Dir, rel_path: []const u8, mtime_ns: i128) void {
    if (rel_path.len == 0 or rel_path[0] == '/') return;
    if (std.mem.indexOfScalar(u8, rel_path, 0) != null) return;

    var comp_count: usize = 0;
    var cit = std.mem.splitScalar(u8, rel_path, '/');
    while (cit.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return;
        comp_count += 1;
    }
    if (comp_count == 0) return;

    var cur = root_dir;
    var cur_owned = false;
    defer if (cur_owned) cur.close(io);

    var it = std.mem.splitScalar(u8, rel_path, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        if (idx + 1 < comp_count) {
            const next = cur.openDir(io, comp, .{ .follow_symlinks = false }) catch return;
            if (cur_owned) cur.close(io);
            cur = next;
            cur_owned = true;
        } else {
            const f = cur.openFile(io, comp, .{
                .mode = .read_only,
                .follow_symlinks = false,
                .allow_directory = false,
            }) catch return;
            defer f.close(io);
            const st = f.stat(io) catch return;
            if (st.kind != .file) return;
            const ts: Io.Timestamp = .fromNanoseconds(@intCast(mtime_ns));
            f.setTimestamps(io, .{
                .access_timestamp = .unchanged,
                .modify_timestamp = .{ .new = ts },
            }) catch {};
        }
    }
}

const max_walk_depth: usize = 128;

const WalkFrame = struct {
    dir: Dir,
    owned: bool,
    rel: []u8,
    iter: Dir.Iterator,
    depth: usize,
};

fn walkDirNoFollow(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    ctx: anytype,
    comptime onEntry: fn (ctx: @TypeOf(ctx), parent_dir: Dir, name: []const u8, rel_path: []const u8, kind: Io.File.Kind) bool,
    warnings: ?*std.ArrayList([]u8),
    label: []const u8,
) void {
    var stack: std.ArrayList(WalkFrame) = .empty;
    defer {
        for (stack.items) |*f| {
            if (f.owned) f.dir.close(io);
            allocator.free(f.rel);
        }
        stack.deinit(allocator);
    }

    const root_rel = allocator.dupe(u8, "") catch return;
    stack.append(allocator, .{
        .dir = root_dir,
        .owned = false,
        .rel = root_rel,
        .iter = root_dir.iterate(),
        .depth = 0,
    }) catch {
        allocator.free(root_rel);
        return;
    };

    while (stack.items.len > 0) {
        const idx = stack.items.len - 1;
        const entry_opt = stack.items[idx].iter.next(io) catch |err| {
            if (warnings) |wl| {
                const msg = std.fmt.allocPrint(allocator, "traversal error under '{s}': {s}", .{ label, @errorName(err) }) catch null;
                if (msg) |m| wl.append(allocator, m) catch allocator.free(m);
            }
            var popped = stack.pop().?;
            if (popped.owned) popped.dir.close(io);
            allocator.free(popped.rel);
            continue;
        };
        const entry = entry_opt orelse {
            var popped = stack.pop().?;
            if (popped.owned) popped.dir.close(io);
            allocator.free(popped.rel);
            continue;
        };
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;

        const parent_dir = stack.items[idx].dir;
        const cur_depth = stack.items[idx].depth;
        const rel = if (stack.items[idx].rel.len == 0)
            allocator.dupe(u8, entry.name) catch continue
        else
            std.fmt.allocPrint(allocator, "{s}/{s}", .{ stack.items[idx].rel, entry.name }) catch continue;
        defer allocator.free(rel);

        var kind = entry.kind;
        if (kind == .unknown) {
            const st = parent_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            kind = st.kind;
        }
        if (kind == .sym_link) continue;

        const descend = onEntry(ctx, parent_dir, entry.name, rel, kind);
        if (kind != .directory or !descend) continue;

        if (cur_depth >= max_walk_depth) {
            if (warnings) |wl| {
                const msg = std.fmt.allocPrint(allocator, "max walk depth {d} reached under '{s}/{s}'", .{ max_walk_depth, label, rel }) catch null;
                if (msg) |m| wl.append(allocator, m) catch allocator.free(m);
            }
            continue;
        }
        const child_dir = parent_dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
            if (warnings) |wl| {
                if (err == error.SymLinkLoop or err == error.NotDir) {
                    const msg = std.fmt.allocPrint(allocator, "skipped non-directory or symlink '{s}/{s}': {s}", .{ label, rel, @errorName(err) }) catch null;
                    if (msg) |m| wl.append(allocator, m) catch allocator.free(m);
                }
            }
            continue;
        };
        const child_rel = allocator.dupe(u8, rel) catch {
            var cd = child_dir;
            cd.close(io);
            continue;
        };
        stack.append(allocator, .{
            .dir = child_dir,
            .owned = true,
            .rel = child_rel,
            .iter = child_dir.iterate(),
            .depth = cur_depth + 1,
        }) catch {
            var cd = child_dir;
            cd.close(io);
            allocator.free(child_rel);
            continue;
        };
    }
}

pub fn stripIncrementalDirsUnderAbsPath(
    allocator: std.mem.Allocator,
    io: Io,
    canon_root: []const u8,
    target_rel: []const u8,
) void {
    var root_dir = Dir.cwd().openDir(io, canon_root, .{ .follow_symlinks = false }) catch return;
    defer root_dir.close(io);
    var dir = openSubdirNoFollow(io, root_dir, target_rel) catch return;
    defer dir.close(io);

    var matches: std.ArrayList([]u8) = .empty;
    defer {
        for (matches.items) |m| allocator.free(m);
        matches.deinit(allocator);
    }

    const StripCtx = struct {
        allocator: std.mem.Allocator,
        matches: *std.ArrayList([]u8),

        fn visit(c: *@This(), _: Dir, name: []const u8, rel_path: []const u8, kind: Io.File.Kind) bool {
            if (kind != .directory) return false;
            if (!std.mem.eql(u8, name, "incremental")) return true;
            const dup = c.allocator.dupe(u8, rel_path) catch return false;
            c.matches.append(c.allocator, dup) catch c.allocator.free(dup);
            return false;
        }
    };
    var sctx: StripCtx = .{ .allocator = allocator, .matches = &matches };
    walkDirNoFollow(allocator, io, dir, &sctx, StripCtx.visit, null, target_rel);

    for (matches.items) |sub_rel| {
        const ws_rel = std.fmt.allocPrint(allocator, "{s}/{s}", .{ target_rel, sub_rel }) catch continue;
        defer allocator.free(ws_rel);
        cow.removeSubtree(canon_root, ws_rel) catch {};
    }
}

fn stripIncrementalDirsUnderTarget(
    allocator: std.mem.Allocator,
    io: Io,
    canon_ws_root: []const u8,
    node_id: []const u8,
    target_rel: []const u8,
) void {
    const ws_target_rel = std.fmt.allocPrint(allocator, "{s}/work/{s}", .{ node_id, target_rel }) catch return;
    defer allocator.free(ws_target_rel);
    stripIncrementalDirsUnderAbsPath(allocator, io, canon_ws_root, ws_target_rel);
}

fn convertSeedInputs(
    allocator: std.mem.Allocator,
    entries: []const git.SeedEntry,
    origin: store.SeedOrigin,
) ![]store.SeedEntryInput {
    const out = try allocator.alloc(store.SeedEntryInput, entries.len);
    for (entries, 0..) |*e, i| {
        const mtime_clamped: i64 = @intCast(std.math.clamp(e.mtime_ns, std.math.minInt(i64), std.math.maxInt(i64)));
        out[i] = .{
            .rel_path = e.rel_path,
            .origin = origin,
            .entry_kind = e.entry_kind,
            .size_bytes = if (e.size_bytes) |sz| @intCast(sz) else null,
            .mtime_ns = mtime_clamped,
            .mode = @intCast(e.mode),
            .sha256 = if (e.sha256) |*h| h[0..] else null,
        };
    }
    return out;
}

pub fn writeMetadataNeverIndex(allocator: std.mem.Allocator, io: Io, parent_dir: []const u8) void {
    if (builtin.os.tag != .macos) return;
    const p = Dir.path.join(allocator, &.{ parent_dir, ".metadata_never_index" }) catch return;
    defer allocator.free(p);
    var f = Dir.cwd().createFile(io, p, .{ .truncate = false }) catch return;
    f.close(io);
}

fn copySymlinkNoFollow(_: std.mem.Allocator, io: Io, src: []const u8, dst: []const u8) !void {
    var target_buf: [Dir.max_path_bytes]u8 = undefined;
    const n = try Dir.cwd().readLink(io, src, &target_buf);
    const target = target_buf[0..n];
    Dir.cwd().deleteFile(io, dst) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    if (Dir.path.dirname(dst)) |parent| {
        if (parent.len > 0) try Dir.cwd().createDirPath(io, parent);
    }
    try Dir.cwd().symLink(io, target, dst, .{});
}

pub fn cleanupPartialNodeDir(allocator: std.mem.Allocator, ws_root: []const u8, node_id: []const u8) void {
    const work_rel = std.fmt.allocPrint(allocator, "{s}/work", .{node_id}) catch return;
    defer allocator.free(work_rel);
    cow.removeSubtree(ws_root, work_rel) catch {};

    const idx_rel = std.fmt.allocPrint(allocator, "{s}/index", .{node_id}) catch return;
    defer allocator.free(idx_rel);
    cow.removeSubtree(ws_root, idx_rel) catch {};

    const ro_rel = std.fmt.allocPrint(allocator, "{s}/ro-gitdir", .{node_id}) catch return;
    defer allocator.free(ro_rel);
    cow.removeSubtree(ws_root, ro_rel) catch {};

    cow.removeSubtree(ws_root, node_id) catch {};
}

/// Removes `work/`, `index`, `ro-gitdir/`, entire `nodes/<id>/`, `ephemeral/<id>/`, and `runtime/<id>/`.
pub fn removeWorkspaceDirs(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *const RepoCtx,
    node_id: []const u8,
    effects: ?*core.EffectsBuilder,
    owned_strings: ?*std.ArrayList([]u8),
) !void {
    const canon_ws_root = try realPathOwned(allocator, io, ctx.repo.ws_root_path);
    defer allocator.free(canon_ws_root);

    const work_rel = try std.fmt.allocPrint(allocator, "{s}/work", .{node_id});
    defer allocator.free(work_rel);
    cow.removeSubtree(canon_ws_root, work_rel) catch |err| switch (err) {
        error.NotFound => {},
        else => return err,
    };

    const idx_rel = try std.fmt.allocPrint(allocator, "{s}/index", .{node_id});
    defer allocator.free(idx_rel);
    cow.removeSubtree(canon_ws_root, idx_rel) catch |err| switch (err) {
        error.NotFound => {},
        else => return err,
    };

    const ro_rel = try std.fmt.allocPrint(allocator, "{s}/ro-gitdir", .{node_id});
    defer allocator.free(ro_rel);
    cow.removeSubtree(canon_ws_root, ro_rel) catch |err| switch (err) {
        error.NotFound => {},
        else => return err,
    };

    cow.removeSubtree(canon_ws_root, node_id) catch |err| switch (err) {
        error.NotFound => {},
        else => {},
    };

    if (effects) |ef| {
        if (owned_strings) |os| {
            const ndir = try Dir.path.join(allocator, &.{ canon_ws_root, node_id });
            os.append(allocator, ndir) catch allocator.free(ndir);
            ef.addRuntimePath(allocator, ndir) catch {};
        }
    }

    // Ephemeral root (`<repo>/.metafs/ephemeral/<node_id>`).
    const eph_root = try Dir.path.join(allocator, &.{ ctx.repo_store, "ephemeral" });
    defer allocator.free(eph_root);
    const canon_eph_opt: ?[]u8 = realPathOwned(allocator, io, eph_root) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (canon_eph_opt) |p| allocator.free(p);
    if (canon_eph_opt) |canon_eph| {
        cow.removeSubtree(canon_eph, node_id) catch |err| switch (err) {
            error.NotFound => {},
            else => return err,
        };
        if (effects) |ef| {
            if (owned_strings) |os| {
                const ep = try Dir.path.join(allocator, &.{ canon_eph, node_id });
                os.append(allocator, ep) catch allocator.free(ep);
                ef.addRuntimePath(allocator, ep) catch {};
            }
        }
    }

    // Runtime root (`<repo>/.metafs/runtime/<node_id>`).
    const rt_root = try store.projectRuntimeRoot(allocator, ctx.repo_store);
    defer allocator.free(rt_root);
    const canon_rt_opt: ?[]u8 = realPathOwned(allocator, io, rt_root) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (canon_rt_opt) |p| allocator.free(p);
    if (canon_rt_opt) |canon_rt| {
        cow.removeSubtree(canon_rt, node_id) catch |err| switch (err) {
            error.NotFound => {},
            else => return err,
        };
        if (effects) |ef| {
            if (owned_strings) |os| {
                const rp = try Dir.path.join(allocator, &.{ canon_rt, node_id });
                os.append(allocator, rp) catch allocator.free(rp);
                ef.addRuntimePath(allocator, rp) catch {};
            }
        }
    }
}

const ArtifactScanResult = struct {
    max_mtime_ns: ?i128 = null,
    warnings: std.ArrayList([]u8) = .empty,

    fn deinit(self: *ArtifactScanResult, allocator: std.mem.Allocator) void {
        for (self.warnings.items) |w| allocator.free(w);
        self.warnings.deinit(allocator);
    }
};

fn openSubdirNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) !Dir {
    if (!validateSafeRelPath(rel_path)) return error.InvalidPath;
    var count: usize = 0;
    var cit = std.mem.splitScalar(u8, rel_path, '/');
    while (cit.next()) |_| count += 1;

    var cur = root_dir;
    var owned = false;
    errdefer if (owned) cur.close(io);

    var it = std.mem.splitScalar(u8, rel_path, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        const next = cur.openDir(io, comp, .{
            .iterate = (idx + 1 == count),
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.SymLinkLoop => return error.SymLinkLoop,
            else => return err,
        };
        if (owned) cur.close(io);
        cur = next;
        owned = true;
    }
    if (!owned) return error.InvalidPath;
    return cur;
}

fn ensureSafeSubdirParentNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) !struct { dir: Dir, owned: bool } {
    if (!validateSafeRelPath(rel_path)) return error.InvalidPath;
    var count: usize = 0;
    var cit = std.mem.splitScalar(u8, rel_path, '/');
    while (cit.next()) |_| count += 1;
    if (count <= 1) return .{ .dir = root_dir, .owned = false };

    var cur = root_dir;
    var owned = false;
    errdefer if (owned) cur.close(io);

    var it = std.mem.splitScalar(u8, rel_path, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        if (idx + 1 >= count) break;
        cur.createDir(io, comp, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const next = try cur.openDir(io, comp, .{ .follow_symlinks = false });
        if (owned) cur.close(io);
        cur = next;
        owned = true;
    }
    return .{ .dir = cur, .owned = owned };
}

fn normalizeEphemeralPattern(raw_pat: []const u8) []const u8 {
    var p = raw_pat;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    while (std.mem.startsWith(u8, p, "/")) p = p[1..];
    while (p.len > 0 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    return p;
}

fn freeResolvedDirs(allocator: std.mem.Allocator, dirs: [][]u8) void {
    for (dirs) |d| allocator.free(d);
    allocator.free(dirs);
}

fn resolveEphemeralDirs(
    allocator: std.mem.Allocator,
    io: Io,
    work_root: Dir,
    raw_pat: []const u8,
    warnings: ?*std.ArrayList([]u8),
) ![][]u8 {
    const clean = normalizeEphemeralPattern(raw_pat);
    if (clean.len == 0) return try allocator.alloc([]u8, 0);

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |d| allocator.free(d);
        out.deinit(allocator);
    }

    if (std.mem.indexOfAny(u8, clean, "*?") == null) {
        const dup = try allocator.dupe(u8, clean);
        errdefer allocator.free(dup);
        try out.append(allocator, dup);
        return try out.toOwnedSlice(allocator);
    }

    if (std.mem.indexOfScalar(u8, clean, '/') != null) {
        if (warnings) |wlist| {
            const msg = std.fmt.allocPrint(allocator, "skipped nested wildcard ephemeral pattern '{s}'", .{raw_pat}) catch null;
            if (msg) |m| wlist.append(allocator, m) catch allocator.free(m);
        }
        return try out.toOwnedSlice(allocator);
    }

    var it = work_root.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (!git.runner.matchGlob(clean, entry.name)) continue;
        const dup = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(dup);
        try out.append(allocator, dup);
    }
    return try out.toOwnedSlice(allocator);
}

fn scanMaxArtifactMtimeNs(
    allocator: std.mem.Allocator,
    io: Io,
    work_dir: []const u8,
    eph_patterns: []const []const u8,
) ArtifactScanResult {
    var result: ArtifactScanResult = .{};
    var work_root = Dir.cwd().openDir(io, work_dir, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        const msg = std.fmt.allocPrint(allocator, "artifact mtime scan failed to open work_dir: {s}", .{@errorName(err)}) catch return result;
        result.warnings.append(allocator, msg) catch allocator.free(msg);
        return result;
    };
    defer work_root.close(io);

    const ScanCtx = struct {
        allocator: std.mem.Allocator,
        io: Io,
        label: []const u8,
        result: *ArtifactScanResult,

        fn visit(c: *@This(), parent_dir: Dir, name: []const u8, rel_path: []const u8, kind: Io.File.Kind) bool {
            if (kind == .directory) return true;
            if (kind != .file) return false;
            const st = parent_dir.statFile(c.io, name, .{ .follow_symlinks = false }) catch |err| {
                const msg = std.fmt.allocPrint(c.allocator, "artifact stat failed on '{s}/{s}': {s}", .{ c.label, rel_path, @errorName(err) }) catch return false;
                c.result.warnings.append(c.allocator, msg) catch c.allocator.free(msg);
                return false;
            };
            if (st.kind != .file) return false;
            const ns: i128 = @intCast(st.mtime.toNanoseconds());
            if (c.result.max_mtime_ns == null or ns > c.result.max_mtime_ns.?) c.result.max_mtime_ns = ns;
            return false;
        }
    };

    for (eph_patterns) |raw_pat| {
        const resolved = resolveEphemeralDirs(allocator, io, work_root, raw_pat, &result.warnings) catch continue;
        defer freeResolvedDirs(allocator, resolved);

        for (resolved) |clean| {
            var dir = openSubdirNoFollow(io, work_root, clean) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => {
                    const msg = std.fmt.allocPrint(allocator, "artifact mtime scan skipped '{s}': {s}", .{ clean, @errorName(err) }) catch continue;
                    result.warnings.append(allocator, msg) catch allocator.free(msg);
                    continue;
                },
            };
            defer dir.close(io);
            var sctx: ScanCtx = .{ .allocator = allocator, .io = io, .label = clean, .result = &result };
            walkDirNoFollow(allocator, io, dir, &sctx, ScanCtx.visit, &result.warnings, clean);
        }
    }
    return result;
}

const ClampArtifactsResult = struct {
    clamped: usize = 0,
    max_remaining_ns: ?i128 = null,
};

fn clampFutureArtifactMtimes(
    allocator: std.mem.Allocator,
    io: Io,
    work_dir: []const u8,
    eph_patterns: []const []const u8,
    now_ns: i128,
    clamp_target_ns: i128,
    warnings: *std.ArrayList([]u8),
) ClampArtifactsResult {
    var result: ClampArtifactsResult = .{};
    const ts: Io.Timestamp = .fromNanoseconds(@intCast(clamp_target_ns));
    var work_root = Dir.cwd().openDir(io, work_dir, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        const msg = std.fmt.allocPrint(allocator, "artifact mtime clamp failed to open work_dir: {s}", .{@errorName(err)}) catch return result;
        warnings.append(allocator, msg) catch allocator.free(msg);
        return result;
    };
    defer work_root.close(io);

    const ClampCtx = struct {
        allocator: std.mem.Allocator,
        io: Io,
        label: []const u8,
        now_ns: i128,
        ts: Io.Timestamp,
        warnings: *std.ArrayList([]u8),
        result: *ClampArtifactsResult,

        fn visit(c: *@This(), parent_dir: Dir, name: []const u8, rel_path: []const u8, kind: Io.File.Kind) bool {
            if (kind == .directory) return true;
            if (kind != .file) return false;
            const st = parent_dir.statFile(c.io, name, .{ .follow_symlinks = false }) catch return false;
            if (st.kind != .file) return false;
            const ns: i128 = @intCast(st.mtime.toNanoseconds());
            if (ns <= c.now_ns) return false;

            const f = parent_dir.openFile(c.io, name, .{
                .mode = .read_only,
                .follow_symlinks = false,
                .allow_directory = false,
            }) catch |err| {
                if (c.result.max_remaining_ns == null or ns > c.result.max_remaining_ns.?) c.result.max_remaining_ns = ns;
                const msg = std.fmt.allocPrint(c.allocator, "artifact mtime clamp failed to open '{s}/{s}': {s}", .{ c.label, rel_path, @errorName(err) }) catch return false;
                c.warnings.append(c.allocator, msg) catch c.allocator.free(msg);
                return false;
            };
            defer f.close(c.io);
            const fst = f.stat(c.io) catch return false;
            if (fst.kind != .file) return false;
            f.setTimestamps(c.io, .{
                .access_timestamp = .unchanged,
                .modify_timestamp = .{ .new = c.ts },
            }) catch |err| {
                if (c.result.max_remaining_ns == null or ns > c.result.max_remaining_ns.?) c.result.max_remaining_ns = ns;
                const msg = std.fmt.allocPrint(c.allocator, "artifact mtime clamp failed on '{s}/{s}': {s}", .{ c.label, rel_path, @errorName(err) }) catch return false;
                c.warnings.append(c.allocator, msg) catch c.allocator.free(msg);
                return false;
            };
            c.result.clamped += 1;
            return false;
        }
    };

    for (eph_patterns) |raw_pat| {
        const resolved = resolveEphemeralDirs(allocator, io, work_root, raw_pat, null) catch continue;
        defer freeResolvedDirs(allocator, resolved);

        for (resolved) |clean| {
            var dir = openSubdirNoFollow(io, work_root, clean) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => {
                    const msg = std.fmt.allocPrint(allocator, "artifact mtime clamp skipped '{s}': {s}", .{ clean, @errorName(err) }) catch continue;
                    warnings.append(allocator, msg) catch allocator.free(msg);
                    continue;
                },
            };
            defer dir.close(io);
            var cctx: ClampCtx = .{
                .allocator = allocator,
                .io = io,
                .label = clean,
                .now_ns = now_ns,
                .ts = ts,
                .warnings = warnings,
                .result = &result,
            };
            walkDirNoFollow(allocator, io, dir, &cctx, ClampCtx.visit, warnings, clean);
        }
    }
    return result;
}

fn trimTrailingSlashesExceptRoot(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') : (end -= 1) {}
    return p[0..end];
}

pub fn isPathSameOrInside(candidate_canon: []const u8, container_canon: []const u8) bool {
    if (candidate_canon.len == 0 or container_canon.len == 0) return false;
    const cand = trimTrailingSlashesExceptRoot(candidate_canon);
    const cont = trimTrailingSlashesExceptRoot(container_canon);
    if (std.mem.eql(u8, cont, "/")) return cand[0] == '/';
    if (std.mem.eql(u8, cand, cont)) return true;
    return cand.len > cont.len and std.mem.startsWith(u8, cand, cont) and cand[cont.len] == '/';
}

fn resolveProposedPathCanonical(
    allocator: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    raw_path: []const u8,
) ![]u8 {
    const joined = if (Dir.path.isAbsolute(raw_path))
        try allocator.dupe(u8, raw_path)
    else
        try Dir.path.join(allocator, &.{ cwd, raw_path });
    defer allocator.free(joined);

    var comps: std.ArrayList([]const u8) = .empty;
    defer comps.deinit(allocator);
    var it = std.mem.splitScalar(u8, joined, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (comps.items.len > 0) _ = comps.pop();
            continue;
        }
        try comps.append(allocator, seg);
    }

    var split: usize = comps.items.len;
    while (true) {
        const prefix = if (split == 0)
            try allocator.dupe(u8, "/")
        else blk: {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(allocator);
            for (comps.items[0..split]) |c| {
                try buf.append(allocator, '/');
                try buf.appendSlice(allocator, c);
            }
            break :blk try buf.toOwnedSlice(allocator);
        };
        defer allocator.free(prefix);

        if (realPathOwned(allocator, io, prefix)) |canon_anc| {
            defer allocator.free(canon_anc);
            if (split == comps.items.len) return allocator.dupe(u8, canon_anc);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.appendSlice(allocator, trimTrailingSlashesExceptRoot(canon_anc));
            for (comps.items[split..]) |c| {
                if (out.items.len == 0 or out.items[out.items.len - 1] != '/') {
                    try out.append(allocator, '/');
                }
                try out.appendSlice(allocator, c);
            }
            return out.toOwnedSlice(allocator);
        } else |_| {}

        if (split == 0) return error.FileNotFound;
        split -= 1;
    }
}

fn checkMinFreeDiskSpace(
    env: ExecEnv,
    t_cmd: []const u8,
    canon_ws_root: []const u8,
    min_free_disk_mb: u64,
) ?core.ExitCode {
    if (min_free_disk_mb == 0) return null;
    const mib: u64 = 1024 * 1024;
    const required_bytes: u64 = min_free_disk_mb *| mib;
    const avail_bytes = cow.availableDiskBytes(canon_ws_root) catch return null;
    if (avail_bytes < required_bytes) {
        var msg_buf: [160]u8 = undefined;
        const avail_mb = avail_bytes / mib;
        const msg = std.fmt.bufPrint(
            &msg_buf,
            "insufficient free disk space on ws_root volume: {d} MiB available, {d} MiB required",
            .{ avail_mb, min_free_disk_mb },
        ) catch "insufficient free disk space on ws_root volume";
        return json_mod.emitError(
            env.stdout,
            env.stderr,
            env.json,
            .env_missing,
            t_cmd,
            "DISK_SPACE_LOW",
            msg,
            false,
            "free disk space on ws_root volume or lower min_free_disk_mb in .metafs.json",
        );
    }
    return null;
}

fn probeHostDirtyViaStatus(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    git_dir: []const u8,
    ephemeral_excludes: []const []const u8,
    base_env: *const std.process.Environ.Map,
) !bool {
    var res = try git.runner.runHostGitWithEnv(
        allocator,
        io,
        host_root,
        git_dir,
        &.{ "-c", "diff.autoRefreshIndex=false", "status", "--porcelain", "-z", "--untracked-files=normal" },
        true,
        base_env,
    );
    defer res.deinit(allocator);
    if (res.exit_code != 0) return error.GitFailed;
    var it = std.mem.splitScalar(u8, res.stdout, 0);
    while (it.next()) |rec| {
        if (rec.len < 4) continue;
        const rel = rec[3..];
        if (!git.runner.matchesAnyExcludePattern(rel, ephemeral_excludes)) return true;
    }
    return false;
}

fn computeTempTreeShaOfHost(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    git_dir: []const u8,
    tmp_idx_path: []const u8,
    head_sha_opt: ?[40]u8,
    ephemeral_excludes: []const []const u8,
    base_env: *const std.process.Environ.Map,
) ?[40]u8 {
    defer Dir.cwd().deleteFile(io, tmp_idx_path) catch {};
    const g_env = makeGitEnv(git_dir, host_root, tmp_idx_path, base_env, ephemeral_excludes);
    if (head_sha_opt) |hsha| {
        var rt = git.runExtGit(allocator, io, g_env, &.{ "read-tree", &hsha }, false) catch return null;
        defer rt.deinit(allocator);
        if (rt.exit_code != 0) return null;
    }
    var add = git.runGitAddAll(allocator, io, g_env) catch return null;
    defer add.deinit(allocator);
    if (add.exit_code != 0) return null;
    var wt = git.runExtGit(allocator, io, g_env, &.{"write-tree"}, false) catch return null;
    defer wt.deinit(allocator);
    if (wt.exit_code != 0) return null;
    return git.parseShaHex(wt.stdout);
}

fn reconcilePolicyRulesForOrigin(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    env_map: *const std.process.Environ.Map,
    lp: *LoadedPolicy,
    origin_sha: [40]u8,
    conflict_msg_out: *?[]u8,
) !void {
    const tracked = try git.listTreeFiles(allocator, io, git_dir, &origin_sha, env_map);
    defer git.freeStringSlice(allocator, tracked);
    try reconcilePolicyWithTrackedFiles(allocator, lp, tracked, conflict_msg_out);
}

// ---------------------------------------------------------------------------
// Command: sys init
// ---------------------------------------------------------------------------

const InitData = struct {
    repo_id: []const u8,
    host_root_path: []const u8,
    git_dir_path: []const u8,
    ws_root_path: []const u8,
    fs_type: []const u8,
    cow_capability: []const u8,
    default_adapters: []const []const u8,
    default_excludes: []const []const u8,
    already_initialized: bool,
};

pub fn cmdInit(env: ExecEnv, args: args_mod.InitArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys init";

    var info = git.discoverRepoWithEnv(a, env.io, env.cwd, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "NOT_A_GIT_REPO", "current directory is not inside a git repository", false, "run inside a git working tree");
    };
    defer info.deinit(a);

    const host_root = realPathOwned(a, env.io, info.host_root) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve host repo path", false, "");
    };
    defer a.free(host_root);

    const git_dir = realPathOwned(a, env.io, info.git_dir) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve git dir path", false, "");
    };
    defer a.free(git_dir);

    const raw_repo_store = store.projectStoreDir(a, host_root) catch return .general_error;
    defer a.free(raw_repo_store);
    const common_git_dir = git.resolveCommonGitDir(a, env.io, git_dir, env.environ_map) catch (a.dupe(u8, git_dir) catch return .general_error);
    defer a.free(common_git_dir);

    if (args.ws_root) |ws| {
        const pre_ws_root = resolveProposedPathCanonical(a, env.io, env.cwd, ws) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "failed to resolve --ws-root path", false, "check --ws-root path");
        };
        defer a.free(pre_ws_root);
        if (isPathSameOrInside(pre_ws_root, host_root) and !isPathSameOrInside(pre_ws_root, raw_repo_store)) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "ws_root inside the repository must live under <repo>/.metafs/", false, "omit --ws-root (defaults to <repo>/.metafs/nodes) or choose an external volume path");
        }
    }

    var p = openProjectStoreAndDb(a, env.io, raw_repo_store) catch |err| {
        return emitOpenHomeDbError(env, t_cmd, err);
    };
    defer {
        p.db.close();
        a.free(p.db_path);
        a.free(p.locks);
        a.free(p.repo_store);
    }

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer freeOwnedStrs(a, &owned_strs);

    if (store.getPrimaryRepo(a, &p.db) catch null) |existing_val| {
        var existing = existing_val;
        defer existing.deinit(a);
        const resolved_ws_root = store.resolveProjectPath(a, p.repo_store, existing.ws_root_path) catch return .general_error;
        defer a.free(resolved_ws_root);
        if (!env.dry_run) {
            barrier.ensureLocalMetafsBarrierAndHygiene(a, env.io, common_git_dir, p.repo_store, resolved_ws_root) catch {};
        }
        const stored_adapters = exec_env.decodeDefaultAdaptersJson(a, existing.default_adapters_json) catch return .general_error;
        defer adapter.deinitAdapterIds(a, stored_adapters);
        const stored_excludes = exec_env.decodeStringListJson(a, existing.default_excludes_json) catch return .general_error;
        defer adapter.deinitAdapterIds(a, stored_excludes);
        const data: InitData = .{
            .repo_id = existing.repo_id,
            .host_root_path = host_root,
            .git_dir_path = git_dir,
            .ws_root_path = resolved_ws_root,
            .fs_type = existing.fs_type.dbName(),
            .cow_capability = existing.cow_capability.dbName(),
            .default_adapters = stored_adapters,
            .default_excludes = stored_excludes,
            .already_initialized = true,
        };
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, env.dry_run, data, effects.build(), &.{});
        }
        env.stdout.print("already initialized: repo_id={s} ws_root={s} backend={s}\n", .{
            data.repo_id, data.ws_root_path, data.cow_capability,
        }) catch return .general_error;
        return .ok;
    }

    var parsed_cfg = exec_env.loadMetafsConfig(a, env.io, host_root, null) catch |err| switch (err) {
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json configuration", false, "fix syntax or unknown fields in .metafs.json"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to read .metafs.json", false, ""),
    };
    defer if (parsed_cfg) |*pc| pc.deinit();
    const cfg_enabled: ?[]const []const u8 = if (parsed_cfg) |pc| pc.value.adapters.enabled else null;

    var cli_adapters_owned: ?[][]u8 = null;
    defer if (cli_adapters_owned) |list| adapter.deinitAdapterIds(a, list);
    const cli_adapters_opt: ?[]const []const u8 = if (args.adapters_csv) |csv| blk: {
        const parsed = exec_env.parseAdaptersCsv(a, csv) catch return .general_error;
        cli_adapters_owned = parsed;
        break :blk parsed;
    } else null;

    const resolved_adapters = adapter.resolveAdapters(a, env.io, host_root, cfg_enabled, cli_adapters_opt) catch |err| switch (err) {
        error.UnknownAdapter => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter id in --adapters or .metafs.json", false, "supported adapters: cpp, rust, zig"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to resolve adapters", false, ""),
    };
    defer adapter.deinitAdapterIds(a, resolved_adapters);

    const adapters_json = exec_env.encodeAdaptersJson(a, resolved_adapters) catch return .general_error;
    defer a.free(adapters_json);
    const excludes_json = exec_env.encodeStringListJson(a, args.excludes.slice()) catch return .general_error;
    defer a.free(excludes_json);

    // Random stable repo_id (decoupled from absolute host_root_path for `mv <repo>`!).
    const repo_id_owned = store.generateId(a, "repo", env.io) catch return .general_error;
    defer a.free(repo_id_owned);

    const raw_ws_root = if (args.ws_root) |ws|
        a.dupe(u8, ws) catch return .general_error
    else
        store.projectNodesDir(a, p.repo_store) catch return .general_error;
    defer a.free(raw_ws_root);

    const proposed_ws_root = resolveProposedPathCanonical(a, env.io, env.cwd, raw_ws_root) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "failed to resolve --ws-root path", false, "check --ws-root path");
    };
    defer a.free(proposed_ws_root);
    if (isPathSameOrInside(proposed_ws_root, host_root) and !isPathSameOrInside(proposed_ws_root, p.repo_store)) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "ws_root inside the repository must live under <repo>/.metafs/", false, "omit --ws-root (defaults to <repo>/.metafs/nodes) or choose an external volume path");
    }

    const backend = cow.nativeBackend();
    const probe_target = if (env.dry_run) blk: {
        var cur: []const u8 = proposed_ws_root;
        while (true) {
            if (Dir.cwd().statFile(env.io, cur, .{ .follow_symlinks = true })) |_| break :blk cur else |_| {}
            cur = Dir.path.dirname(cur) orelse break :blk "/";
        }
    } else blk: {
        Dir.cwd().createDirPath(env.io, raw_ws_root) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create ws_root directory", false, "check permissions or --ws-root path");
        };
        break :blk raw_ws_root;
    };

    const ws_root = if (env.dry_run)
        a.dupe(u8, proposed_ws_root) catch return .general_error
    else
        realPathOwned(a, env.io, raw_ws_root) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve ws_root path", false, "");
        };
    defer a.free(ws_root);
    if (isPathSameOrInside(ws_root, host_root) and !isPathSameOrInside(ws_root, p.repo_store)) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "ws_root inside the repository must live under <repo>/.metafs/", false, "omit --ws-root (defaults to <repo>/.metafs/nodes) or choose an external volume path");
    }

    const stored_ws_root = store.toRelProjectPath(a, p.repo_store, ws_root) catch return .general_error;
    defer a.free(stored_ws_root);

    const probe = backend.probeSameFs(host_root, probe_target) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "FS_PROBE_FAILED", "failed to probe filesystem capabilities", false, "");
    };
    var cross_fs_copy = false;
    if (!probe.same_fs) {
        if (!args.allow_cross_fs_copy) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "EXDEV_CROSS_FS", "ws_root and repository are on different filesystems", false, "omit --ws-root to use <repo>/.metafs/nodes, or pass --allow-cross-fs-copy to opt into full copy fallback");
        }
        cross_fs_copy = true;
    }

    const effective_cow_cap: core.CowCapability = if (cross_fs_copy) .copy_fallback else probe.cow_capability;
    const fs_type = fsTypeFromProbe(probe);

    var hl_init = openHostResourceLedger(a, env.io, env.environ_map, p.repo_store, p.locks, p.db_path) catch null;
    defer if (hl_init) |*hli| {
        if (hli.res_db_opt) |*rdb| rdb.close();
        a.free(hli.res_db_path);
        a.free(hli.res_locks_dir);
        a.free(hli.host_home);
    };

    var warnings: std.ArrayList([]const u8) = .empty;
    defer warnings.deinit(a);
    if (cross_fs_copy) {
        warnings.append(a, "cross-fs copy fallback enabled: ws_root is on a different volume than repository; workspaces will use full copy instead of CoW") catch {};
        effects.addDegradation(a, .{ .code = "COPY_FALLBACK", .message = "cross-fs copy fallback enabled" }) catch {};
    } else if (effective_cow_cap == .copy_fallback) {
        warnings.append(a, "copy_fallback active: filesystem does not support native block-level CoW") catch {};
        effects.addDegradation(a, .{ .code = "COPY_FALLBACK", .message = "filesystem lacks native block-level CoW" }) catch {};
    }
    if (hl_init == null or hl_init.?.fallback_local) {
        warnings.append(a, "host resource ledger unavailable; using project-local <repo>/.metafs/state.db fallback (LOCAL_RESOURCE_POOL_FALLBACK)") catch {};
        effects.addDegradation(a, .{ .code = "LOCAL_RESOURCE_POOL_FALLBACK", .message = "using project-local resource pool fallback" }) catch {};
    }
    warnings.append(a, "note: tools that ignore .git/info/exclude (vitest/jest default excludes, broad tsconfig.json include, docker build without .dockerignore, Linux IDE inotify watchers) should explicitly ignore .metafs/") catch {};
    effects.addFacet(a, .runtime) catch {};
    effects.addRuntimePath(a, ws_root) catch {};

    var op_id_owned: ?[]u8 = null;
    defer if (op_id_owned) |o| a.free(o);

    if (!env.dry_run) {
        barrier.ensureLocalMetafsBarrierAndHygiene(a, env.io, common_git_dir, p.repo_store, ws_root) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "BARRIER_FAILED", "failed to install two-layer Git barrier under <repo>/.metafs/", false, "check permissions on repository and .git/info/exclude");
        };
        const now = nowMs(env.io);
        const oid = store.generateId(a, "op", env.io) catch return .general_error;
        op_id_owned = oid;

        p.db.beginImmediate() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to start database transaction", true, "retry");
        };
        errdefer p.db.rollback();

        store.insertRepo(&p.db, .{
            .repo_id = repo_id_owned,
            .host_root_path = host_root,
            .git_dir_path = git_dir,
            .ws_root_path = stored_ws_root,
            .fs_type = fs_type,
            .cow_capability = effective_cow_cap,
            .default_adapters_json = adapters_json,
            .default_excludes_json = excludes_json,
            .created_at_ms = now,
            .updated_at_ms = now,
        }) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_INSERT_FAILED", "failed to insert repo record", false, "");
        };
        store.beginOp(&p.db, oid, repo_id_owned, null, .init, .register_repo, "{}", currentPid(), now) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to record init op", true, "retry");
        };
        store.finishOp(&p.db, oid, .committed, null, now) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to finalize init op", true, "retry");
        };
        p.db.commit() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit init transaction", true, "retry");
        };
    }

    const data: InitData = .{
        .repo_id = repo_id_owned,
        .host_root_path = host_root,
        .git_dir_path = git_dir,
        .ws_root_path = ws_root,
        .fs_type = fs_type.dbName(),
        .cow_capability = effective_cow_cap.dbName(),
        .default_adapters = resolved_adapters,
        .default_excludes = args.excludes.slice(),
        .already_initialized = false,
    };
    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id_owned, env.dry_run, data, effects.build(), warnings.items);
    }
    env.stdout.print("{s}repo_id={s} ws_root={s} fs={s} cow={s} adapters={s}\n", .{
        if (env.dry_run) "dry-run sys init: " else "initialized: ",
        data.repo_id,
        data.ws_root_path,
        data.fs_type,
        data.cow_capability,
        adapters_json,
    }) catch return .general_error;
    for (warnings.items) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Internal shared snap primitive (used by `snap`, `create`, `restore`, `try`)
// ---------------------------------------------------------------------------

pub const SnapOutcome = struct {
    seq: u64,
    sha: [40]u8,
    unchanged: bool,
    git_ref: []u8,
    branch_ref_written: ?[]u8 = null,
    files_changed: u64 = 0,
    tier: git.CheckpointTier = .tier0_clean,

    pub fn deinit(self: *SnapOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.git_ref);
        if (self.branch_ref_written) |b| allocator.free(b);
        self.* = undefined;
    }
};

fn findSeqForSha(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *RepoCtx,
    node_id: []const u8,
    sha: [40]u8,
    env_map: *const std.process.Environ.Map,
) u64 {
    if (store.getSnapshotCacheBySha(allocator, &ctx.db, node_id, &sha) catch null) |rec_val| {
        var rec = rec_val;
        defer rec.deinit(allocator);
        return @intCast(@max(@as(i64, 0), rec.seq));
    }
    if (git.readCommitTrailers(allocator, io, ctx.repo.git_dir_path, sha, env_map) catch null) |meta_val| {
        var meta = meta_val;
        defer meta.deinit(allocator);
        if (meta.seq) |s| return s;
    }
    return 0;
}

pub const SnapResult = union(enum) {
    ok: SnapOutcome,
    exit_code: core.ExitCode,
};

/// Captures a snapshot commit for `ws` while the caller holds `NodeLock(ws.node_id)`.
/// On failure emits the structured error itself and returns its exact `ExitCode`.
pub fn snapWorkspaceLocked(
    allocator: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    ws: *store.WorkspaceRecord,
    message: []const u8,
    reason: core.SnapshotReason,
    cmd_label: []const u8,
    op_id_out: ?*?[]u8,
    effects: *core.EffectsBuilder,
    owned_strings: *std.ArrayList([]u8),
    warnings: *std.ArrayList([]u8),
) SnapResult {
    if (ws.state != .ready) {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "INVALID_STATE", "snap requires a ready workspace", false, "") };
    }
    if (store.hasRecoverableOpForNode(&ctx.db, ws.node_id) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to inspect op_journal", false, "") };
    }) {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "NODE_BUSY", "workspace has a pending or needs_doctor operation", true, "run `metafs sys doctor --repair` first") };
    }

    const parent_sha = git.parseShaHex(ws.cursor_commit_sha) orelse {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "INVALID_STATE", "workspace lacks valid cursor_commit_sha", false, "run `metafs sys doctor`") };
    };
    const head_ref = git.formatHeadRef(allocator, ws.node_id) catch return .{ .exit_code = .general_error };
    defer allocator.free(head_ref);
    const cursor_ref = git.formatCursorRef(allocator, ws.node_id) catch return .{ .exit_code = .general_error };
    defer allocator.free(cursor_ref);

    const head_sha_opt = git.readRefIfExists(allocator, env.io, ctx.repo.git_dir_path, head_ref, env.environ_map) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, "GIT_FAILED", "failed to inspect workspace head ref", false, "") };
    };
    const expected_old_sha: [40]u8 = head_sha_opt orelse git.zero_sha;

    var branch_ref_owned: ?[]u8 = null;
    defer if (branch_ref_owned) |b| allocator.free(b);
    var pin_sha_opt: ?[40]u8 = null;
    if (head_sha_opt) |hsha| {
        if (!std.mem.eql(u8, &hsha, &parent_sha)) {
            const old_seq = findSeqForSha(allocator, env.io, ctx, ws.node_id, hsha, env.environ_map);
            branch_ref_owned = git.formatBranchRef(allocator, ws.node_id, old_seq) catch return .{ .exit_code = .general_error };
            pin_sha_opt = hsha;
        }
    }

    const next_seq_u64: u64 = @intCast(@max(@as(i64, 1), ws.next_seq));
    const oid = store.generateId(allocator, "op", env.io) catch return .{ .exit_code = .general_error };
    var oid_transferred = false;
    defer if (!oid_transferred) allocator.free(oid);

    const pin_sha_slice: ?[]const u8 = if (pin_sha_opt) |*ps| ps[0..] else null;
    const payload = serializeSnapWrite(allocator, .{
        .seq = next_seq_u64,
        .git_ref = head_ref,
        .expected_old_sha = &expected_old_sha,
        .parent_sha = &parent_sha,
        .pin_ref = branch_ref_owned,
        .pin_sha = pin_sha_slice,
        .message = message,
    }) catch |err| switch (err) {
        error.InvariantViolation => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "INTERNAL_INVARIANT_VIOLATION", "snap op payload violated runtime invariant", false, "") },
        else => return .{ .exit_code = .general_error },
    };
    defer allocator.free(payload);

    store.beginOp(&ctx.db, oid, ctx.repo.repo_id, ws.node_id, .snap, .write_snap, payload, currentPid(), nowMs(env.io)) catch |err| switch (err) {
        error.PendingOpExists => {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "NODE_BUSY", "another operation is pending on this workspace", true, "retry shortly") };
        },
        error.InvalidStateTransition, error.InvariantViolation => {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "INTERNAL_INVARIANT_VIOLATION", "snap op state machine rejected beginOp", false, "") };
        },
        else => {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "JOURNAL_FAILED", "failed to record snap op", true, "retry") };
        },
    };
    var op_done = false;
    var ref_published = false;
    defer if (!op_done) {
        store.finishOp(
            &ctx.db,
            oid,
            if (ref_published) .needs_doctor else .aborted,
            if (ref_published) "snap ref published but DB finalize failed; run sys doctor --repair" else "snap failed",
            nowMs(env.io),
        ) catch {};
    };

    var eph = loadNodeEphemeralExcludes(allocator, &ctx.db, ws.node_id) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to load ephemeral excludes", false, "") };
    };
    defer eph.deinit(allocator);

    const g_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, eph.patterns);
    var res = git.createCheckpointAtRef(allocator, env.io, g_env, ws.node_id, .{
        .git_ref = head_ref,
        .expected_old_sha = expected_old_sha,
        .pin_ref = branch_ref_owned,
        .pin_sha = pin_sha_opt,
        .out_ref_published = &ref_published,
        .seq = next_seq_u64,
        .node_id = ws.node_id,
    }, &parent_sha, message) catch |err| {
        const msg = std.fmt.allocPrint(allocator, "failed to create snapshot ({s})", .{@errorName(err)}) catch "failed to create snapshot";
        defer if (!std.mem.eql(u8, msg, "failed to create snapshot")) allocator.free(msg);
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, "GIT_FAILED", msg, false, "") };
    };
    defer res.deinit(allocator);

    const now = nowMs(env.io);
    if (res.unchanged) {
        store.finishOp(&ctx.db, oid, .committed, null, now) catch {};
        op_done = true;
        core.rv.hit(.snap_unchanged_noop);
        if (op_id_out) |out| {
            out.* = oid;
            oid_transferred = true;
        }
        const cur_seq = findSeqForSha(allocator, env.io, ctx, ws.node_id, parent_sha, env.environ_map);
        const ro_opt = refreshRoGitDirLocked(allocator, env.io, ctx, ws, env.environ_map, effects, owned_strings, warnings);
        if (ro_opt) |ro| allocator.free(ro);
        const ref_dup = allocator.dupe(u8, head_ref) catch return .{ .exit_code = .general_error };
        return .{ .ok = .{
            .seq = cur_seq,
            .sha = parent_sha,
            .unchanged = true,
            .git_ref = ref_dup,
            .files_changed = 0,
            .tier = res.tier,
        } };
    }

    ref_published = true;
    const rp = serializeSnapRefWritten(allocator, .{
        .seq = next_seq_u64,
        .git_ref = res.git_ref,
        .expected_old_sha = &expected_old_sha,
        .proposed_sha = &res.commit_sha,
        .parent_sha = &parent_sha,
        .pin_ref = branch_ref_owned,
        .pin_sha = pin_sha_slice,
        .message = message,
    }) catch |err| switch (err) {
        error.InvariantViolation => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "INTERNAL_INVARIANT_VIOLATION", "snap ref_written payload violated runtime invariant", false, "") },
        else => return .{ .exit_code = .general_error },
    };
    defer allocator.free(rp);
    store.updateOpStep(&ctx.db, oid, .ref_written, rp, now) catch |err| switch (err) {
        error.InvalidStateTransition, error.InvariantViolation => {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "INTERNAL_INVARIANT_VIOLATION", "snap op state machine rejected ref_written step", false, "") };
        },
        else => {},
    };
    if (comptime builtin.is_test) {
        if (test_failpoint == .snap_after_ref_written) {
            test_failpoint = .none;
            op_done = true;
            return .{ .exit_code = .general_error };
        }
    }

    ctx.db.beginImmediate() catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_TX_FAILED", "failed to begin snap finalize tx", true, "retry") };
    };
    var committed = false;
    defer if (!committed) ctx.db.rollback();

    const reserved_seq = store.incrementWorkspaceNextSeq(&ctx.db, ws.node_id, now) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to increment workspace next_seq", false, "") };
    };
    store.insertSnapshotCache(&ctx.db, .{
        .node_id = ws.node_id,
        .seq = @intCast(next_seq_u64),
        .git_commit_sha = &res.commit_sha,
        .kind = .snap,
        .parent_commit_sha = &parent_sha,
        .message = message,
        .files_changed = @intCast(res.files_changed),
        .born_dirty = false,
        .created_at_ms = now,
    }) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to update snapshot_cache", false, "") };
    };
    store.updateWorkspaceCursor(&ctx.db, ws.node_id, &res.commit_sha, false, now) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to update workspace cursor", false, "") };
    };
    store.finishOp(&ctx.db, oid, .committed, null, now) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "JOURNAL_FAILED", "failed to finalize snap op", false, "") };
    };
    ctx.db.commit() catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_COMMIT_FAILED", "failed to commit snap tx", true, "retry") };
    };
    committed = true;
    op_done = true;
    if (branch_ref_owned != null) {
        core.rv.hit(.snap_divergent_branch_ref);
    } else {
        core.rv.hit(.snap_linear_advance);
    }
    if (op_id_out) |out| {
        out.* = oid;
        oid_transferred = true;
    }

    // Update in-memory workspace cursor & next_seq.
    allocator.free(ws.cursor_commit_sha);
    ws.cursor_commit_sha = allocator.dupe(u8, &res.commit_sha) catch return .{ .exit_code = .general_error };
    ws.next_seq = @max(ws.next_seq, reserved_seq + 1);

    // Clear redundant cursor ref now that head covers the new snap commit.
    if (git.readRefIfExists(allocator, env.io, ctx.repo.git_dir_path, cursor_ref, env.environ_map) catch null) |csha| {
        if (git.deleteRefCas(allocator, env.io, ctx.repo.git_dir_path, cursor_ref, csha, env.environ_map)) |_| {
            const cr_s = ownStr(allocator, owned_strings, cursor_ref) catch cursor_ref;
            const cs_s = ownStr(allocator, owned_strings, &csha) catch "";
            effects.addRefDeleted(allocator, .{ .ref = cr_s, .old_sha = cs_s }) catch {};
        } else |_| {}
    }

    // Record Effects.
    const sha_s = ownStr(allocator, owned_strings, &res.commit_sha) catch "";
    const nid_s = ownStr(allocator, owned_strings, ws.node_id) catch ws.node_id;
    const name_s = ownStr(allocator, owned_strings, ws.name) catch ws.name;
    const hr_s = ownStr(allocator, owned_strings, head_ref) catch head_ref;
    const old_head_s: ?[]const u8 = if (head_sha_opt) |hs| (ownStr(allocator, owned_strings, &hs) catch null) else null;

    effects.addSnapshotCreated(allocator, .{
        .sha = sha_s,
        .node_id = nid_s,
        .seq = next_seq_u64,
        .kind = .snap,
        .reason = reason,
    }) catch {};
    if (branch_ref_owned) |br| {
        const br_s = ownStr(allocator, owned_strings, br) catch br;
        const ps_s = ownStr(allocator, owned_strings, &pin_sha_opt.?) catch "";
        effects.addRefWritten(allocator, .{ .ref = br_s, .old_sha = null, .new_sha = ps_s }) catch {};
    }
    effects.addRefWritten(allocator, .{ .ref = hr_s, .old_sha = old_head_s, .new_sha = sha_s }) catch {};
    effects.addWorkspaceMutated(allocator, .{ .node_id = nid_s, .name = name_s, .action = .snapped }) catch {};
    effects.addFacet(allocator, .git_refs) catch {};

    const ro_opt = refreshRoGitDirLocked(allocator, env.io, ctx, ws, env.environ_map, effects, owned_strings, warnings);
    if (ro_opt) |ro| allocator.free(ro);

    const ref_dup = allocator.dupe(u8, head_ref) catch return .{ .exit_code = .general_error };
    errdefer allocator.free(ref_dup);
    const br_dup: ?[]u8 = if (branch_ref_owned) |b| (allocator.dupe(u8, b) catch null) else null;
    return .{ .ok = .{
        .seq = next_seq_u64,
        .sha = res.commit_sha,
        .unchanged = false,
        .git_ref = ref_dup,
        .branch_ref_written = br_dup,
        .files_changed = res.files_changed,
        .tier = res.tier,
    } };
}

fn listWorkspaceIgnoredDirs(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    work_path: []const u8,
    index_path: []const u8,
    environ_map: *const std.process.Environ.Map,
) ![][]u8 {
    if (index_path.len == 0) {
        return git.listIgnoredDirs(allocator, io, work_path, git_dir, environ_map);
    }
    const g_env = makeGitEnv(git_dir, work_path, index_path, environ_map, &.{});
    var res = try git.runExtGit(
        allocator,
        io,
        g_env,
        &.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z" },
        true,
    );
    defer res.deinit(allocator);
    if (res.exit_code != 0) return error.GitFailed;

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    var it = std.mem.splitScalar(u8, res.stdout, 0);
    while (it.next()) |raw| {
        if (raw.len == 0 or raw[raw.len - 1] != '/') continue;
        const normalized = git.runner.normalizeRelPath(raw);
        if (normalized.len == 0) continue;
        const copy = try allocator.dupe(u8, normalized);
        errdefer allocator.free(copy);
        try out.append(allocator, copy);
    }
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Command: create & fork sugar
// ---------------------------------------------------------------------------

const CreateData = struct {
    node_id: []const u8,
    name: []const u8,
    state: []const u8,
    backend_used: []const u8,
    work_path: []const u8,
    base_commit_sha: []const u8,
    cursor_commit_sha: []const u8,
    public_base_sha: ?[]const u8,
    origin_commit_sha: ?[]const u8,
    origin_kind: []const u8,
    origin_source_node_id: ?[]const u8,
    origin_source_name: ?[]const u8,
    next_seq: i64,
    born_dirty: bool,
    host_dirty_state: []const u8,
    seed_source: ?[]const u8,
    seed_files_count: usize,
    copied_build_dirs: []const []const u8,
    adapters: []const []const u8,
    rust_warm_seeded: bool,
    bindings: bindings_cli.BindingsJsonView,
    duration_ms: i64,
};

pub fn cmdFork(env: ExecEnv, args: args_mod.ForkArgs) core.ExitCode {
    return cmdCreateWithLabel(env, .{
        .name = args.new_name,
        .from = args.src,
        .seeds = args.seeds,
        .no_snap_source = args.no_snap_source,
        .require_clean = args.require_clean,
        .copy_build_cache = args.copy_build_cache,
        .config_path = args.config_path,
        .excludes = args.excludes,
        .allow_cross_fs_copy = args.allow_cross_fs_copy,
    }, "fork");
}

pub fn cmdCreate(env: ExecEnv, args: args_mod.CreateArgs) core.ExitCode {
    return cmdCreateWithLabel(env, args, "create");
}

const CreateOriginKind = enum {
    host_tree,
    ws_tree,
    snapshot,
};

const ResolvedSeedSpec = union(enum) {
    none,
    host,
    workspace: store.WorkspaceRecord,

    fn deinit(self: *ResolvedSeedSpec, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .workspace => |*ws| ws.deinit(allocator),
            else => {},
        }
    }

    fn label(self: *const ResolvedSeedSpec) []const u8 {
        return switch (self.*) {
            .none => "none",
            .host => "host",
            .workspace => |*ws| ws.name,
        };
    }
};

fn copySeedsFromLiveTree(
    allocator: std.mem.Allocator,
    io: Io,
    backend: cow.CowBackend,
    compiled: *const core.CompiledPolicy,
    src_work_path: []const u8,
    dst_work_path: []const u8,
    src_seeds: []const store.SeedEntryRecord,
    seed_label: []const u8,
    actual_backend_used: *core.BackendUsed,
    seed_records_out: *std.ArrayList(store.SeedEntryInput),
    warnings: *std.ArrayList([]u8),
) !void {
    var dst_work_dir = try Dir.cwd().openDir(io, dst_work_path, .{ .follow_symlinks = false });
    defer dst_work_dir.close(io);

    for (src_seeds) |ps| {
        if (git.isBuiltinReservedSeedPath(git.runner.normalizeRelPath(ps.rel_path))) {
            continue;
        }
        if (!validateSafeRelPath(ps.rel_path)) {
            const msg = std.fmt.allocPrint(allocator, "seed copy skipped unsafe rel_path '{s}'", .{ps.rel_path}) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        }
        const src_item = Dir.path.join(allocator, &.{ src_work_path, ps.rel_path }) catch continue;
        defer allocator.free(src_item);
        const dst_item = Dir.path.join(allocator, &.{ dst_work_path, ps.rel_path }) catch continue;
        defer allocator.free(dst_item);

        const st = Dir.cwd().statFile(io, src_item, .{ .follow_symlinks = false }) catch |err| {
            const msg = std.fmt.allocPrint(allocator, "seed '{s}' unavailable in {s}: {s}", .{ ps.rel_path, seed_label, @errorName(err) }) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        };
        var dparent_h = openOrCreateParentDirNoFollow(io, dst_work_dir, ps.rel_path) catch |err| {
            const msg = std.fmt.allocPrint(allocator, "seed parent dir unsafe/failed for '{s}': {s}", .{ ps.rel_path, @errorName(err) }) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        };
        defer if (dparent_h.owned) dparent_h.dir.close(io);
        const copy_res: anyerror!void = switch (st.kind) {
            .file => cow.cloneFilePreserveMtime(src_item, dst_item),
            .sym_link => copySymlinkNoFollow(allocator, io, src_item, dst_item),
            .directory => blk: {
                const seed_report = backend.cloneTree(allocator, src_item, dst_item, compiled) catch |e| break :blk e;
                if (seed_report.backend == .copy_fallback) {
                    actual_backend_used.* = .copy_fallback;
                }
                break :blk {};
            },
            else => error.UnsupportedSeedKind,
        };
        copy_res catch |err| {
            const msg = std.fmt.allocPrint(allocator, "seed copy failed for '{s}': {s}", .{ ps.rel_path, @errorName(err) }) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        };
        try seed_records_out.append(allocator, .{
            .rel_path = ps.rel_path,
            .origin = .parent_inherited,
            .entry_kind = ps.entry_kind,
            .size_bytes = ps.size_bytes,
            .mtime_ns = ps.mtime_ns,
            .mode = ps.mode,
            .sha256 = ps.sha256,
        });
    }
}

fn copyBuildCacheDirs(
    allocator: std.mem.Allocator,
    io: Io,
    backend: cow.CowBackend,
    src_work_path: []const u8,
    dst_work_path: []const u8,
    canon_ws_opt: ?[]const u8,
    dst_node_id: []const u8,
    policy_entries: []store.PolicyEntryInput,
    actual_backend_used: *core.BackendUsed,
    copied_build_dirs: *std.ArrayList([]u8),
    warnings: *std.ArrayList([]u8),
) void {
    const empty_pol: core.CompiledPolicy = .{};
    var src_work_dir = Dir.cwd().openDir(io, src_work_path, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer src_work_dir.close(io);
    var dst_work_dir = Dir.cwd().openDir(io, dst_work_path, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dst_work_dir.close(io);

    for (policy_entries) |*pe| {
        if (pe.policy != .ephemeral or pe.placement != .in_work_tree) continue;
        const resolved = resolveEphemeralDirs(allocator, io, src_work_dir, pe.rel_path, warnings) catch continue;
        defer freeResolvedDirs(allocator, resolved);
        var cloned_any = false;
        for (resolved) |rel| {
            var src_dir_handle = openSubdirNoFollow(io, src_work_dir, rel) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => {
                    const msg = std.fmt.allocPrint(allocator, "copy-build-cache skipped '{s}': {s}", .{ rel, @errorName(err) }) catch continue;
                    warnings.append(allocator, msg) catch allocator.free(msg);
                    continue;
                },
            };
            defer src_dir_handle.close(io);
            var dst_parent_h = ensureSafeSubdirParentNoFollow(io, dst_work_dir, rel) catch |err| {
                const msg = std.fmt.allocPrint(allocator, "copy-build-cache skipped '{s}': unsafe target parent ({s})", .{ rel, @errorName(err) }) catch continue;
                warnings.append(allocator, msg) catch allocator.free(msg);
                continue;
            };
            defer if (dst_parent_h.owned) dst_parent_h.dir.close(io);
            const cache_report = backend.cloneTreeAt(allocator, src_dir_handle.handle, dst_parent_h.dir.handle, Dir.path.basename(rel), &empty_pol) catch |err| {
                const msg = std.fmt.allocPrint(allocator, "copy-build-cache skipped '{s}': {s}", .{ rel, @errorName(err) }) catch continue;
                warnings.append(allocator, msg) catch allocator.free(msg);
                continue;
            };
            if (cache_report.backend == .copy_fallback) {
                actual_backend_used.* = .copy_fallback;
            }
            if (std.mem.eql(u8, Dir.path.basename(rel), "target")) {
                if (canon_ws_opt) |canon_ws| {
                    stripIncrementalDirsUnderTarget(allocator, io, canon_ws, dst_node_id, rel);
                }
            }
            cloned_any = true;
            if (allocator.dupe(u8, rel)) |d| {
                copied_build_dirs.append(allocator, d) catch allocator.free(d);
            } else |_| {}
        }
        if (cloned_any) pe.seed_mode = .cow_from_parent;
    }
}

fn removeClonedIgnoredEntries(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    work_path: []const u8,
    index_path: []const u8,
    ephemeral_patterns: []const []const u8,
    environ_map: *const std.process.Environ.Map,
    canon_ws_root: []const u8,
    node_id: []const u8,
    warnings: *std.ArrayList([]u8),
) !void {
    const g_env = makeGitEnv(git_dir, work_path, index_path, environ_map, &.{});
    var res = try git.runExtGit(
        allocator,
        io,
        g_env,
        &.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z" },
        true,
    );
    defer res.deinit(allocator);
    if (res.exit_code != 0) return error.GitFailed;

    var it = std.mem.splitScalar(u8, res.stdout, 0);
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        const norm = git.runner.normalizeRelPath(raw);
        if (!validateSafeRelPath(norm)) continue;
        if (git.isBuiltinReservedSeedPath(norm)) continue;
        if (git.matchesAnyPattern(norm, ephemeral_patterns)) continue;
        const rel = std.fmt.allocPrint(allocator, "{s}/work/{s}", .{ node_id, norm }) catch continue;
        defer allocator.free(rel);
        cow.removeSubtree(canon_ws_root, rel) catch |err| switch (err) {
            error.NotFound => {},
            else => {
                const msg = std.fmt.allocPrint(allocator, "failed to remove inherited ignored entry '{s}': {s}", .{ norm, @errorName(err) }) catch continue;
                warnings.append(allocator, msg) catch allocator.free(msg);
            },
        };
    }
}

fn copyHostIgnoredSeeds(
    allocator: std.mem.Allocator,
    io: Io,
    clone_backend: cow.CowBackend,
    compiled: *const core.CompiledPolicy,
    host_root: []const u8,
    git_dir: []const u8,
    work_path: []const u8,
    seed_include: []const []const u8,
    ephemeral_patterns: []const []const u8,
    environ_map: *const std.process.Environ.Map,
    actual_backend_used: *core.BackendUsed,
    seed_inputs_owned: *std.ArrayList(store.SeedEntryInput),
    host_seeds_out: *?[]git.SeedEntry,
    warnings: *std.ArrayList([]u8),
) !void {
    const host_idx = try Dir.path.join(allocator, &.{ git_dir, "index" });
    defer allocator.free(host_idx);
    const host_env = makeGitEnv(git_dir, host_root, host_idx, environ_map, ephemeral_patterns);
    const entries = try git.scanIgnoredSeeds(allocator, io, host_env, seed_include, ephemeral_patterns);
    host_seeds_out.* = entries;

    var dwd = try Dir.cwd().openDir(io, work_path, .{ .follow_symlinks = false });
    defer dwd.close(io);

    for (entries) |*e| {
        if (git.isBuiltinReservedSeedPath(git.runner.normalizeRelPath(e.rel_path))) {
            continue;
        }
        if (!validateSafeRelPath(e.rel_path)) {
            const msg = std.fmt.allocPrint(allocator, "seed copy skipped unsafe rel_path '{s}'", .{e.rel_path}) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        }
        const si = Dir.path.join(allocator, &.{ host_root, e.rel_path }) catch continue;
        defer allocator.free(si);
        const di = Dir.path.join(allocator, &.{ work_path, e.rel_path }) catch continue;
        defer allocator.free(di);
        var dph = openOrCreateParentDirNoFollow(io, dwd, e.rel_path) catch |err| {
            const msg = std.fmt.allocPrint(allocator, "seed parent dir unsafe/failed for '{s}': {s}", .{ e.rel_path, @errorName(err) }) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        };
        defer if (dph.owned) dph.dir.close(io);
        const copy_res: anyerror!void = switch (e.entry_kind) {
            .file => cow.cloneFilePreserveMtime(si, di),
            .symlink => copySymlinkNoFollow(allocator, io, si, di),
            .dir => blk: {
                const seed_report = clone_backend.cloneTree(allocator, si, di, compiled) catch |ce| break :blk ce;
                if (seed_report.backend == .copy_fallback) {
                    actual_backend_used.* = .copy_fallback;
                }
                break :blk {};
            },
        };
        copy_res catch |err| {
            const msg = std.fmt.allocPrint(allocator, "seed copy failed for '{s}': {s}", .{ e.rel_path, @errorName(err) }) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        };
        const mtime_clamped: i64 = @intCast(std.math.clamp(e.mtime_ns, std.math.minInt(i64), std.math.maxInt(i64)));
        try seed_inputs_owned.append(allocator, .{
            .rel_path = e.rel_path,
            .origin = .host_ignored,
            .entry_kind = e.entry_kind,
            .size_bytes = if (e.size_bytes) |sz| @intCast(sz) else null,
            .mtime_ns = mtime_clamped,
            .mode = @intCast(e.mode),
            .sha256 = if (e.sha256) |*h| h[0..] else null,
        });
    }
}

const OriginWalkResult = struct {
    public_base_sha: ?[40]u8 = null,
    saw_dirty_base: bool = false,
};

fn walkNonPrivateOriginSha(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    start_meta: *const git.CommitMeta,
    environ_map: *const std.process.Environ.Map,
) OriginWalkResult {
    var result: OriginWalkResult = .{
        .saw_dirty_base = start_meta.born_dirty or
            (start_meta.kind != null and std.mem.eql(u8, start_meta.kind.?, "base") and start_meta.origin_sha != null),
    };
    var cur_opt: ?[40]u8 = start_meta.origin_sha;
    var visited: [16][40]u8 = undefined;
    var visited_len: usize = 0;

    while (cur_opt) |cur| {
        if (visited_len >= visited.len) break;
        var seen = false;
        for (visited[0..visited_len]) |v| {
            if (std.mem.eql(u8, &v, &cur)) {
                seen = true;
                break;
            }
        }
        if (seen) break;
        visited[visited_len] = cur;
        visited_len += 1;

        var meta = git.readCommitTrailers(allocator, io, git_dir, cur, environ_map) catch break;
        defer meta.deinit(allocator);
        if (!meta.has_metafs_node_trailer) {
            result.public_base_sha = cur;
            break;
        }
        if (meta.born_dirty or (meta.kind != null and std.mem.eql(u8, meta.kind.?, "base") and meta.origin_sha != null)) {
            result.saw_dirty_base = true;
        }
        cur_opt = meta.origin_sha;
    }
    return result;
}

const SnapshotInheritance = struct {
    public_base_sha: ?[40]u8,
    host_dirty_state: core.HostDirtyState,
    is_private_snapshot: bool,
};

fn resolveSnapshotInheritance(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *RepoCtx,
    sr: *const SnapshotResolution,
    environ_map: *const std.process.Environ.Map,
) !SnapshotInheritance {
    var meta = try git.readCommitTrailers(allocator, io, ctx.repo.git_dir_path, sr.sha, environ_map);
    defer meta.deinit(allocator);

    const is_private = meta.has_metafs_node_trailer;
    const lookup_nid: ?[]const u8 = sr.source_node_id orelse meta.node_id;
    if (lookup_nid) |sid| {
        if (try store.getWorkspaceById(allocator, &ctx.db, sid)) |ws_val| {
            var src_ws = ws_val;
            defer src_ws.deinit(allocator);
            var pub_base: ?[40]u8 = if (src_ws.public_base_sha) |pbs| git.parseShaHex(pbs) else null;
            if (pub_base == null) {
                if (git.parseShaHex(src_ws.base_commit_sha)) |bsha| {
                    if (!is_private or !std.mem.eql(u8, &bsha, &sr.sha)) {
                        pub_base = bsha;
                    }
                }
            }
            if (pub_base == null and is_private) {
                pub_base = walkNonPrivateOriginSha(allocator, io, ctx.repo.git_dir_path, &meta, environ_map).public_base_sha;
            }
            // Never set public_base_sha to a private MetaFS snapshot commit itself.
            if (is_private and pub_base != null and std.mem.eql(u8, &pub_base.?, &sr.sha)) {
                pub_base = walkNonPrivateOriginSha(allocator, io, ctx.repo.git_dir_path, &meta, environ_map).public_base_sha;
            }
            return .{
                .public_base_sha = pub_base,
                .host_dirty_state = src_ws.host_dirty_state,
                .is_private_snapshot = is_private,
            };
        }
    }

    if (!is_private) {
        return .{
            .public_base_sha = sr.sha,
            .host_dirty_state = .clean,
            .is_private_snapshot = false,
        };
    }

    const walk = walkNonPrivateOriginSha(allocator, io, ctx.repo.git_dir_path, &meta, environ_map);
    return .{
        .public_base_sha = walk.public_base_sha,
        .host_dirty_state = if (walk.saw_dirty_base) .dirty else .clean,
        .is_private_snapshot = true,
    };
}

fn cmdCreateWithLabel(env: ExecEnv, args: args_mod.CreateArgs, t_cmd: []const u8) core.ExitCode {
    const a = env.allocator;
    const t_start = nowMs(env.io);

    core.validateWorkspaceName(args.name) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_NAME", "workspace name violates v2 naming rules", false, "use 1..128 chars; forbid host, none, ., .., @, :, /, \\, whitespace/controls, and 40-hex SHAs");
    };

    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    // Check name uniqueness early (and re-check inside BEGIN IMMEDIATE).
    if (store.getWorkspaceByName(a, &ctx.db, ctx.repo.repo_id, args.name) catch null) |dup_val| {
        var dup = dup_val;
        dup.deinit(a);
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "NAME_CONFLICT", "an active workspace with this name already exists", false, "choose another name or remove the existing workspace");
    }

    const from_raw = args.from orelse "host";
    const parsed_from_raw = core.parseTarget(from_raw) catch |err| switch (err) {
        error.InvalidSelector => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_SELECTOR", "invalid --from snapshot selector", false, "use host, <ws>, id:<id>, path:<dir>, <tree>@<sel>, pin:<name>, or <sha>"),
        error.InvalidPath => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_PATH", "invalid --from path:<dir>", false, ""),
        else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_REF", "invalid --from target reference", false, "use host, <ws>, id:<id>, path:<dir>, <tree>@<sel>, pin:<name>, or <sha>"),
    };
    const parsed_from = resolveParsedTargetPreferWs(a, &ctx, from_raw, parsed_from_raw) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to resolve --from target workspace", false, "");
    };

    var origin_kind_internal: CreateOriginKind = .host_tree;
    var src_ws_opt: ?store.WorkspaceRecord = null;
    defer if (src_ws_opt) |*w| w.deinit(a);
    var snap_res_opt: ?SnapshotResolution = null;
    defer if (snap_res_opt) |*sr| sr.deinit(a);

    switch (parsed_from) {
        .tree => |tref| {
            const resolved = switch (resolveParsedTreeOrErr(a, env, &ctx, t_cmd, tref, false)) {
                .ok => |r| r,
                .exit_code => |code| return code,
            };
            switch (resolved) {
                .host => origin_kind_internal = .host_tree,
                .workspace => |ws| {
                    origin_kind_internal = .ws_tree;
                    src_ws_opt = ws;
                },
            }
        },
        .snapshot => |sref| {
            origin_kind_internal = .snapshot;
            snap_res_opt = switch (resolveParsedSnapshotOrErr(a, env, &ctx, t_cmd, sref)) {
                .ok => |sr| sr,
                .exit_code => |code| return code,
            };
        },
    }

    if (origin_kind_internal == .ws_tree and src_ws_opt.?.state != .ready) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "source workspace is not ready", false, "");
    }

    // Strict --seeds policy (Path B; zero silent ancestor/host fallback!).
    var seed_spec: ResolvedSeedSpec = .none;
    defer seed_spec.deinit(a);
    if (origin_kind_internal == .snapshot) {
        const sr = &snap_res_opt.?;
        if (args.seeds) |raw_seeds| {
            if (std.mem.eql(u8, raw_seeds, "none")) {
                seed_spec = .none;
            } else {
                const rt = switch (resolveTreeTargetOrErr(a, env, &ctx, t_cmd, raw_seeds, true)) {
                .ok => |r| r,
                .exit_code => |code| return code,
            };
                switch (rt) {
                    .host => seed_spec = .host,
                    .workspace => |ws| seed_spec = .{ .workspace = ws },
                }
            }
        } else if (sr.requires_explicit_seeds) {
            return json_mod.emitError(
                env.stdout,
                env.stderr,
                env.json,
                .usage_or_config,
                t_cmd,
                "SEEDS_FLAG_REQUIRED",
                "creating from pin:<name> or <sha> requires explicit --seeds <tree>|none",
                false,
                "pass --seeds host, --seeds <ws>, or --seeds none",
            );
        } else if (sr.is_host_rev) {
            seed_spec = .host;
        } else if (sr.source_node_id) |sid| {
            const ws_opt = store.getWorkspaceById(a, &ctx.db, sid) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to resolve default seed source workspace", false, "");
            };
            if (ws_opt) |ws_val| {
                var ws = ws_val;
                hydrateWs(a, ctx.repo_store, &ws);
                seed_spec = .{ .workspace = ws };
            } else {
                return emitDeletedHintOrNotFound(a, env, &ctx, t_cmd, "SEED_SOURCE_DELETED", sr.source_name orelse sid, true);
            }
        } else {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "SEEDS_FLAG_REQUIRED", "explicit --seeds <tree>|none required", false, "pass --seeds host, --seeds <ws>, or --seeds none");
        }
    } else if (args.seeds) |raw_seeds| {
        if (std.mem.eql(u8, raw_seeds, "none")) {
            seed_spec = .none;
        } else {
            const rt = switch (resolveTreeTargetOrErr(a, env, &ctx, t_cmd, raw_seeds, true)) {
                .ok => |r| r,
                .exit_code => |code| return code,
            };
            switch (rt) {
                .host => seed_spec = .host,
                .workspace => |ws| seed_spec = .{ .workspace = ws },
            }
        }
    } else if (origin_kind_internal == .host_tree) {
        seed_spec = .host;
    } else {
        // Default seed source for live <ws> is that <ws>.
        const ws_copy = store.getWorkspaceById(a, &ctx.db, src_ws_opt.?.node_id) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to resolve default seed source workspace", false, "");
        };
        var ws_hydrated = ws_copy orelse return emitDeletedHintOrNotFound(a, env, &ctx, t_cmd, "SEED_SOURCE_DELETED", src_ws_opt.?.name, true);
        hydrateWs(a, ctx.repo_store, &ws_hydrated);
        seed_spec = .{ .workspace = ws_hydrated };
    }
    if (seed_spec == .workspace and seed_spec.workspace.state != .ready) {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "INVALID_STATE", "seed source workspace is not ready", false, "");
    }

    const canon_ws_root = realPathOwned(a, env.io, ctx.repo.ws_root_path) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve ws_root path", false, "");
    };
    defer a.free(canon_ws_root);

    const probe_src: []const u8 = switch (origin_kind_internal) {
        .host_tree => ctx.repo.host_root_path,
        .ws_tree => src_ws_opt.?.work_path,
        .snapshot => ctx.repo.ws_root_path,
    };
    if (origin_kind_internal == .host_tree and isPathSameOrInside(canon_ws_root, probe_src) and !isPathSameOrInside(canon_ws_root, ctx.repo_store)) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "source directory must not contain ws_root outside <repo>/.metafs/", false, "");
    }

    const backend = cow.nativeBackend();
    const probe = backend.probeSameFs(probe_src, canon_ws_root) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "FS_PROBE_FAILED", "failed to probe filesystem", false, "");
    };
    const cross_fs_copy = !probe.same_fs;
    if (cross_fs_copy and !args.allow_cross_fs_copy) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "EXDEV_CROSS_FS", "source and ws_root are on different filesystems", false, "pass --ws-root on the same volume during sys init, or --allow-cross-fs-copy to opt into full copy fallback");
    }
    const clone_backend = if (cross_fs_copy) cow.CopyFallbackBackend.backend() else backend;
    var actual_backend_used: core.BackendUsed = if (cross_fs_copy) .copy_fallback else switch (probe.cow_capability) {
        .apfs_clonefile => .apfs_clonefile,
        .linux_ficlone => .linux_ficlone,
        .linux_btrfs_subvol => .linux_btrfs_subvol,
        .copy_fallback => .copy_fallback,
    };

    var policy = loadComposedPolicy(a, env.io, ctx.repo.host_root_path, ctx.repo.default_adapters_json, ctx.repo.default_excludes_json, args.config_path, args.excludes.slice()) catch |err| switch (err) {
        error.FileNotFound => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "--config file does not exist", false, "pass a valid --config <path>"),
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json configuration", false, "fix syntax or unknown fields in config JSON"),
        error.UnknownAdapter => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter id configured for repository", false, "supported adapters: cpp, rust, zig"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "POLICY_LOAD_FAILED", "failed to load repository policy", false, ""),
    };
    defer policy.deinit(a);

    const cfg_val = policy.cfgValue();
    if (cfg_val.bindings) |*bcfg| {
        core.validateBindingsConfig(bcfg) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid bindings configuration in .metafs.json", false, "check bindings port_pool, ports, dirs, shared, and env templates");
        };
    }
    if (cfg_val.slots) |*scfg| {
        core.validateSlotsConfig(scfg) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid slots configuration in .metafs.json", false, "check slots kind, scope, values, pool, and template syntax");
        };
    }
    var host_res_cfg_opt = loadOptionalHostResourcesConfig(a, env.io, ctx.metafs_home, ctx.res_fallback_local) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid ~/.metafs/resources.json configuration", false, "check port_range and pools syntax in resources.json");
    };
    defer if (host_res_cfg_opt) |*hc| hc.deinit();
    if (checkMinFreeDiskSpace(env, t_cmd, canon_ws_root, cfg_val.min_free_disk_mb)) |code| return code;

    // Pre-clone nested `.git` check for live tree sources.
    if (origin_kind_internal != .snapshot) {
        var ignored_dirs_opt: ?[][]u8 = null;
        defer if (ignored_dirs_opt) |list| git.freeStringSlice(a, list);
        var skip_exact: std.ArrayList([]const u8) = .empty;
        defer skip_exact.deinit(a);
        if (origin_kind_internal == .host_tree) {
            ignored_dirs_opt = git.listIgnoredDirs(a, env.io, probe_src, ctx.repo.git_dir_path, env.environ_map) catch null;
            if (ignored_dirs_opt) |list| {
                for (list) |d| skip_exact.append(a, d) catch {};
            }
        } else if (origin_kind_internal == .ws_tree) {
            const sw = &src_ws_opt.?;
            ignored_dirs_opt = listWorkspaceIgnoredDirs(a, env.io, ctx.repo.git_dir_path, sw.work_path, sw.index_path, env.environ_map) catch null;
            if (ignored_dirs_opt) |list| {
                for (list) |d| skip_exact.append(a, d) catch {};
            }
        }
        const pre_compiled: core.CompiledPolicy = .{ .rules = policy.rules };
        const skip_ctx: PolicySkipCtx = .{ .compiled = &pre_compiled };
        const nested_git = git.detectNestedGitDirsFiltered(a, env.io, probe_src, skipDirByPolicy, &skip_ctx, skip_exact.items) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to scan source directory for nested .git entries", false, "");
        };
        defer git.freeNestedGitDirs(a, nested_git);
        if (nested_git.len > 0) {
            const msg = formatNestedGitHint(a, nested_git) catch null;
            defer if (msg) |m| a.free(m);
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "NESTED_GIT_UNSUPPORTED", msg orelse "nested .git directory detected inside workspace", false, "remove or pass --exclude <dir> for nested .git directories");
        }
    }

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer freeOwnedStrs(a, &owned_strs);
    var create_warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (create_warnings.items) |w| a.free(w);
        create_warnings.deinit(a);
    }

    const new_node_id = store.generateId(a, "ws", env.io) catch return .general_error;
    defer a.free(new_node_id);
    const node_dir = Dir.path.join(a, &.{ canon_ws_root, new_node_id }) catch return .general_error;
    defer a.free(node_dir);
    const work_path = Dir.path.join(a, &.{ node_dir, "work" }) catch return .general_error;
    defer a.free(work_path);
    const index_path = Dir.path.join(a, &.{ node_dir, "index" }) catch return .general_error;
    defer a.free(index_path);
    const base_ref = git.formatBaseRef(a, new_node_id) catch return .general_error;
    defer a.free(base_ref);

    // Strictly <= 2 NodeLocks: lock live source/seed workspace FIRST (if any), then new_node!
    var src_lock_opt: ?store.NodeLock = null;
    defer if (src_lock_opt) |*l| l.release();
    const lock_src_id: ?[]const u8 = if (origin_kind_internal == .ws_tree)
        src_ws_opt.?.node_id
    else switch (seed_spec) {
        .workspace => |*sw| sw.node_id,
        else => null,
    };

    if (!env.dry_run) {
        if (lock_src_id) |sid| {
            src_lock_opt = store.NodeLock.acquire(env.io, ctx.locks_dir, sid) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire source workspace lock", true, "retry");
            };
        }
    }

    // Reload live source workspace (and seed workspace when locked via src_lock_opt) under lock.
    if (origin_kind_internal == .ws_tree) {
        const sid = src_ws_opt.?.node_id;
        const fresh_src = (store.getWorkspaceById(a, &ctx.db, sid) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to reload source workspace", false, "");
        }) orelse {
            return emitDeletedHintOrNotFound(a, env, &ctx, t_cmd, "TARGET_NOT_FOUND", src_ws_opt.?.name, false);
        };
        src_ws_opt.?.deinit(a);
        src_ws_opt = fresh_src;
        hydrateWs(a, ctx.repo_store, &src_ws_opt.?);
        if (src_ws_opt.?.state != .ready) {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "INVALID_STATE", "source workspace is not ready", false, "");
        }
        if (store.hasRecoverableOpForNode(&ctx.db, sid) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to check source workspace ops", false, "");
        }) {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "NODE_BUSY", "source workspace has a pending or needs_doctor operation", true, "run `metafs sys doctor --repair` first");
        }
    } else if (seed_spec == .workspace) {
        const seed_id = seed_spec.workspace.node_id;
        const seed_name = a.dupe(u8, seed_spec.workspace.name) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "out of memory", false, "");
        };
        defer a.free(seed_name);
        const fresh_seed = (store.getWorkspaceById(a, &ctx.db, seed_id) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to reload seed workspace", false, "");
        }) orelse {
            return emitDeletedHintOrNotFound(a, env, &ctx, t_cmd, "SEED_SOURCE_DELETED", seed_name, true);
        };
        seed_spec.workspace.deinit(a);
        seed_spec.workspace = fresh_seed;
        hydrateWs(a, ctx.repo_store, &seed_spec.workspace);
        if (seed_spec.workspace.state != .ready) {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "INVALID_STATE", "seed source workspace is not ready", false, "");
        }
        if (!env.dry_run and (store.hasRecoverableOpForNode(&ctx.db, seed_id) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to check seed workspace ops", false, "");
        })) {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "NODE_BUSY", "seed source workspace has a pending or needs_doctor operation", true, "run `metafs sys doctor --repair` first");
        }
    }

    // Check source dirtiness and perform pre-flight policy reconciliation BEFORE creating dirs.
    var pre_host_head_sha: ?[40]u8 = null;
    var pre_host_dirty = false;
    var origin_commit_sha_opt: ?[40]u8 = null;
    var origin_public_base_opt: ?[40]u8 = null;
    var origin_source_node_id: ?[]const u8 = null;
    var origin_source_name: ?[]const u8 = null;
    var db_origin_kind: core.OriginKind = .host;
    var inherited_host_dirty_state: core.HostDirtyState = .clean;

    switch (origin_kind_internal) {
        .host_tree => {
            db_origin_kind = .host;
            origin_source_name = "host";
            pre_host_head_sha = git.readHeadSha(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, env.environ_map) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to inspect host git HEAD", false, "");
            };
            pre_host_dirty = probeHostDirtyViaStatus(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, policy.ephemeral_patterns, env.environ_map) catch false;
            if (pre_host_dirty and args.no_snap_source) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SOURCE_DIRTY", "host repository has uncommitted changes and --no-snap-source was specified", false, "commit host changes or omit --no-snap-source");
            }
            const tracked = git.listTrackedFiles(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, env.environ_map) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to list host tracked files", false, "");
            };
            defer git.freeStringSlice(a, tracked);
            var conflict_msg: ?[]u8 = null;
            defer if (conflict_msg) |m| a.free(m);
            reconcilePolicyWithTrackedFiles(a, &policy, tracked, &conflict_msg) catch |err| switch (err) {
                error.TrackedPathExcluded => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", conflict_msg orelse "explicit exclude rule collides with tracked file", false, "remove conflicting exclude rule"),
                else => return .general_error,
            };
            if (pre_host_head_sha) |hsha| {
                origin_commit_sha_opt = hsha;
                origin_public_base_opt = hsha;
            }
        },
        .ws_tree => {
            const sw = &src_ws_opt.?;
            db_origin_kind = .workspace;
            origin_source_node_id = sw.node_id;
            origin_source_name = sw.name;
            const cur_sha = git.parseShaHex(sw.cursor_commit_sha) orelse {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "source workspace lacks valid cursor_commit_sha", false, "");
            };
            var sw_eph = loadNodeEphemeralExcludes(a, &ctx.db, sw.node_id) catch return .general_error;
            defer sw_eph.deinit(a);
            const sw_env = makeGitEnv(ctx.repo.git_dir_path, sw.work_path, sw.index_path, env.environ_map, sw_eph.patterns);
            const clean = git.isWorkTreeCleanAgainst(a, env.io, sw_env, &cur_sha) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to inspect source workspace cleanliness", false, "");
            };
            if (!clean) {
                if (args.no_snap_source) {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SOURCE_DIRTY", "source workspace is dirty and --no-snap-source was specified", false, "run `metafs snap` on the source workspace or omit --no-snap-source");
                }
                if (env.dry_run) {
                    const pred_seq: u64 = @intCast(@max(@as(i64, 1), sw.next_seq));
                    const pred_hr = git.formatHeadRef(a, sw.node_id) catch return .general_error;
                    defer a.free(pred_hr);
                    effects.addSnapshotCreated(a, .{
                        .sha = ownStr(a, &owned_strs, &cur_sha) catch "",
                        .node_id = ownStr(a, &owned_strs, sw.node_id) catch "",
                        .seq = pred_seq,
                        .kind = .snap,
                        .reason = .auto_snap_source,
                    }) catch {};
                    effects.addRefWritten(a, .{
                        .ref = ownStr(a, &owned_strs, pred_hr) catch "",
                        .old_sha = ownStr(a, &owned_strs, &cur_sha) catch null,
                        .new_sha = ownStr(a, &owned_strs, &cur_sha) catch "",
                    }) catch {};
                    effects.addWorkspaceMutated(a, .{
                        .node_id = ownStr(a, &owned_strs, sw.node_id) catch "",
                        .name = ownStr(a, &owned_strs, sw.name) catch "",
                        .action = .snapped,
                    }) catch {};
                    origin_commit_sha_opt = cur_sha;
                } else {
                    const auto_msg = std.fmt.allocPrint(a, "auto-snap before create {s}", .{args.name}) catch return .general_error;
                    defer a.free(auto_msg);
                    var snap_out = switch (snapWorkspaceLocked(a, env, &ctx, sw, auto_msg, .auto_snap_source, t_cmd, null, &effects, &owned_strs, &create_warnings)) {
                        .ok => |s| s,
                        .exit_code => |code| return code,
                    };
                    defer snap_out.deinit(a);
                    core.rv.hit(.create_from_ws_auto_snap);
                    origin_commit_sha_opt = snap_out.sha;
                }
            } else {
                origin_commit_sha_opt = cur_sha;
            }
            if (sw.public_base_sha) |pbs| {
                origin_public_base_opt = git.parseShaHex(pbs);
            }
            if (origin_public_base_opt == null) {
                origin_public_base_opt = git.parseShaHex(sw.base_commit_sha);
            }
            inherited_host_dirty_state = sw.host_dirty_state;
            var conflict_msg: ?[]u8 = null;
            defer if (conflict_msg) |m| a.free(m);
            reconcilePolicyRulesForOrigin(a, env.io, ctx.repo.git_dir_path, env.environ_map, &policy, origin_commit_sha_opt.?, &conflict_msg) catch |err| switch (err) {
                error.TrackedPathExcluded => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_CONFIG", conflict_msg orelse "exclude rule collides with tracked file", false, ""),
                else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to inspect tracked files at origin commit", false, ""),
            };
        },
        .snapshot => {
            const sr = &snap_res_opt.?;
            db_origin_kind = sr.origin_kind;
            origin_commit_sha_opt = sr.sha;
            origin_source_node_id = sr.source_node_id;
            origin_source_name = sr.source_name;
            const inh = resolveSnapshotInheritance(a, env.io, &ctx, sr, env.environ_map) catch |err| switch (err) {
                error.PrepareFailed, error.StepFailed, error.ExecFailed, error.Busy, error.OpenFailed, error.InvalidEnum, error.InvalidInput => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to resolve snapshot source inheritance", false, ""),
                else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to inspect snapshot commit trailers", false, ""),
            };
            origin_public_base_opt = inh.public_base_sha;
            inherited_host_dirty_state = inh.host_dirty_state;
            var conflict_msg: ?[]u8 = null;
            defer if (conflict_msg) |m| a.free(m);
            reconcilePolicyRulesForOrigin(a, env.io, ctx.repo.git_dir_path, env.environ_map, &policy, sr.sha, &conflict_msg) catch |err| switch (err) {
                error.TrackedPathExcluded => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_CONFIG", conflict_msg orelse "exclude rule collides with tracked file", false, ""),
                else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to inspect tracked files at snapshot commit", false, ""),
            };
        },
    }

    // Copy policy warnings AFTER origin reconciliation so dropped adapter rules are included.
    for (policy.warnings.items) |pw| {
        if (a.dupe(u8, pw)) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
    }

    // Dry-run path: allocate predicted slot/bindings, emit isomorphic Effects, zero writes!
    if (env.dry_run) {
        const pred_slot = store.allocateSmallestFreeSlot(&ctx.db, ctx.repo.repo_id) catch 0;
        const rt_dir = store.projectNodeRuntimeDir(a, ctx.repo_store, new_node_id) catch return .general_error;
        defer a.free(rt_dir);
        const bindings_file = store.projectNodeBindingsJsonPath(a, ctx.repo_store, new_node_id) catch return .general_error;
        defer a.free(bindings_file);
        const env_file = store.projectNodeBindingsEnvPath(a, ctx.repo_store, new_node_id) catch return .general_error;
        defer a.free(env_file);
        const bindings_spec_eff: core.BindingsConfig = cfg_val.bindings orelse .{};
        var norm_shared = bindings_cli.normalizeSharedBindings(a, env.io, ctx.repo.host_root_path, &bindings_spec_eff) catch return .general_error;
        defer norm_shared.deinit(a);
        var eval_b = core.evaluateBindings(a, &bindings_spec_eff, .{
            .slot = pred_slot,
            .ws_name = args.name,
            .node_id = new_node_id,
            .work_dir = work_path,
            .runtime_dir = rt_dir,
            .bindings_file = bindings_file,
            .env_file = env_file,
            .resolved_shared = norm_shared.items,
        }) catch return .general_error;
        defer eval_b.deinit(a);
        var probes = bindings_cli.probePorts(a, env.io, eval_b.frozen.ports) catch return .general_error;
        defer probes.deinit(a);
        if (ctx.res_fallback_local) {
            effects.addDegradation(a, .{ .code = "LOCAL_RESOURCE_POOL_FALLBACK", .message = "using project-local resource pool fallback" }) catch {};
        }

        const pred_sha_str: []const u8 = if (origin_commit_sha_opt) |*s| (ownStr(a, &owned_strs, s) catch &git.zero_sha) else &git.zero_sha;
        const pred_pub_str: ?[]const u8 = if (origin_public_base_opt) |*s| (ownStr(a, &owned_strs, s) catch null) else null;

        if (origin_kind_internal == .host_tree and (pre_host_dirty or pre_host_head_sha == null)) {
            effects.addSnapshotCreated(a, .{
                .sha = pred_sha_str,
                .node_id = ownStr(a, &owned_strs, new_node_id) catch "",
                .seq = 0,
                .kind = .base,
                .reason = .dirty_host_base,
            }) catch {};
        }
        effects.addRefWritten(a, .{
            .ref = ownStr(a, &owned_strs, base_ref) catch "",
            .old_sha = null,
            .new_sha = pred_sha_str,
        }) catch {};
        effects.addWorkspaceMutated(a, .{
            .node_id = ownStr(a, &owned_strs, new_node_id) catch "",
            .name = ownStr(a, &owned_strs, args.name) catch "",
            .action = .created,
        }) catch {};
        effects.addFacet(a, .versioned) catch {};
        if (seed_spec != .none) effects.addFacet(a, .seed) catch {};
        if (args.copy_build_cache or (isAdapterEnabled(policy.enabled_adapters, "rust") and cfg_val.adapters.rust.warm_target_cow)) {
            effects.addFacet(a, .ephemeral) catch {};
        }
        effects.addFacet(a, .runtime) catch {};
        effects.addFacet(a, .binding_files) catch {};
        effects.addFacet(a, .git_refs) catch {};
        effects.addRuntimePath(a, ownStr(a, &owned_strs, work_path) catch "") catch {};
        effects.addRuntimePath(a, ownStr(a, &owned_strs, index_path) catch "") catch {};
        effects.addRuntimePath(a, ownStr(a, &owned_strs, rt_dir) catch "") catch {};
        const ro_pred = Dir.path.join(a, &.{ node_dir, "ro-gitdir" }) catch "";
        if (ro_pred.len > 0) {
            effects.addRuntimePath(a, ownStr(a, &owned_strs, ro_pred) catch "") catch {};
            a.free(ro_pred);
        }
        if (cross_fs_copy or actual_backend_used == .copy_fallback) {
            effects.addDegradation(a, .{ .code = "COPY_FALLBACK", .message = "copy_fallback active" }) catch {};
        }

        const data: CreateData = .{
            .node_id = new_node_id,
            .name = args.name,
            .state = "ready",
            .backend_used = actual_backend_used.dbName(),
            .work_path = work_path,
            .base_commit_sha = pred_sha_str,
            .cursor_commit_sha = pred_sha_str,
            .public_base_sha = pred_pub_str,
            .origin_commit_sha = if (origin_commit_sha_opt != null) pred_sha_str else null,
            .origin_kind = db_origin_kind.asString(),
            .origin_source_node_id = origin_source_node_id,
            .origin_source_name = origin_source_name,
            .next_seq = 1,
            .born_dirty = false,
            .host_dirty_state = if (origin_kind_internal == .host_tree) (if (pre_host_dirty) "dirty" else "clean") else inherited_host_dirty_state.asString(),
            .seed_source = seed_spec.label(),
            .seed_files_count = 0,
            .copied_build_dirs = &.{},
            .adapters = policy.enabled_adapters,
            .rust_warm_seeded = false,
            .bindings = .{ .frozen = &eval_b.frozen, .probes = probes.statuses },
            .duration_ms = nowMs(env.io) - t_start,
        };
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, data, effects.build(), create_warnings.items);
        }
        env.stdout.print("dry-run {s} {s} ({s}) from {s} [backend={s}, seeds={s}]\n", .{
            t_cmd, args.name, new_node_id, from_raw, data.backend_used, seed_spec.label(),
        }) catch return .general_error;
        return .ok;
    }

    // Acquire NodeLock(new_node) strictly after src_lock_opt.
    var new_lock = store.NodeLock.acquire(env.io, ctx.locks_dir, new_node_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire new workspace lock", true, "retry");
    };
    defer new_lock.release();

    const op_id = store.generateId(a, "op", env.io) catch return .general_error;
    defer a.free(op_id);
    const host_alloc_token = store.generateId(a, "tok", env.io) catch return .general_error;
    defer a.free(host_alloc_token);
    const stored_work_path = store.toRelProjectPath(a, ctx.repo_store, work_path) catch return .general_error;
    defer a.free(stored_work_path);
    const stored_index_path = store.toRelProjectPath(a, ctx.repo_store, index_path) catch return .general_error;
    defer a.free(stored_index_path);

    var slot_kvs: std.ArrayList(core.SlotKv) = .empty;
    defer {
        for (slot_kvs.items) |kv| {
            a.free(kv.key);
            a.free(kv.value);
        }
        slot_kvs.deinit(a);
    }
    var host_ports_override: ?[]core.FrozenPort = null;
    defer if (host_ports_override) |hp| {
        for (hp) |p| a.free(p.name);
        a.free(hp);
    };

    const port_range: store.PortRangeConfig = if (host_res_cfg_opt) |hc| hc.value.port_range else .{};
    var allocated_slot: i64 = 0;

    // Step 1 (`state.db` tx): reserve workspace + pending op_journal + claim project-scoped slot pools.
    {
        ctx.db.beginImmediate() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin create reservation", true, "retry");
        };
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        if (store.getWorkspaceByName(a, &ctx.db, ctx.repo.repo_id, args.name) catch null) |dup_val| {
            var dup = dup_val;
            dup.deinit(a);
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NAME_CONFLICT", "an active workspace with this name already exists", false, "choose another name");
        }
        allocated_slot = store.allocateSmallestFreeSlot(&ctx.db, ctx.repo.repo_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to allocate workspace slot", true, "retry");
        };
        const now = nowMs(env.io);
        store.insertWorkspace(&ctx.db, .{
            .node_id = new_node_id,
            .repo_id = ctx.repo.repo_id,
            .name = args.name,
            .state = .creating,
            .backend_used = actual_backend_used,
            .work_path = stored_work_path,
            .index_path = stored_index_path,
            .origin_commit_sha = if (origin_commit_sha_opt) |*s| s[0..] else null,
            .origin_kind = db_origin_kind,
            .origin_source_node_id = origin_source_node_id,
            .origin_source_name = origin_source_name,
            .created_at_ms = now,
            .updated_at_ms = now,
            .slot = allocated_slot,
            .host_alloc_token = host_alloc_token,
        }) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NAME_CONFLICT", "failed to reserve workspace row", false, "retry with a unique name");
        };
        if (cfg_val.slots) |*scfg| {
            const skeys = scfg.map.keys();
            const svals = scfg.map.values();
            for (skeys, svals) |sname, sdef| {
                if (sdef.effectiveScope() != .project) continue;
                switch (sdef.kind) {
                    .pool => {
                        const item = store.claimProjectPoolItem(a, &ctx.db, sname, sdef.values, new_node_id, now) catch |err| switch (err) {
                            error.SlotResourceExhausted => {
                                const msg = std.fmt.allocPrint(a, "project slot pool '{s}' is exhausted", .{sname}) catch "project slot pool exhausted";
                                defer if (!std.mem.eql(u8, msg, "project slot pool exhausted")) a.free(msg);
                                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SLOT_RESOURCE_EXHAUSTED", msg, false, "remove an unused workspace with `metafs rm` or expand values in .metafs.json");
                            },
                            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to claim project slot pool", false, ""),
                        };
                        defer store.freePoolItem(a, item);
                        flattenPoolItemToSlots(a, sname, item, &slot_kvs) catch return .general_error;
                    },
                    .port => {
                        const port = store.claimProjectPort(a, &ctx.db, "__ports__", new_node_id, port_range.min, port_range.max, now) catch |err| switch (err) {
                            error.SlotResourceExhausted => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SLOT_RESOURCE_EXHAUSTED", "project port range is exhausted", false, ""),
                            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to claim project port", false, ""),
                        };
                        const k = a.dupe(u8, sname) catch return .general_error;
                        errdefer a.free(k);
                        const v = std.fmt.allocPrint(a, "{d}", .{port}) catch return .general_error;
                        errdefer a.free(v);
                        slot_kvs.append(a, .{ .key = k, .value = v }) catch return .general_error;
                    },
                    .@"const", .template => {},
                }
            }
        }
        const op_payload = serializeCreateCloneTree(a, .{
            .seq = 0,
            .git_ref = base_ref,
            .expected_old_sha = &git.zero_sha,
            .host_alloc_token = host_alloc_token,
        }) catch |err| switch (err) {
            error.InvariantViolation => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_INVARIANT_VIOLATION", "create clone_tree payload violated runtime invariant", false, ""),
            else => return .general_error,
        };
        defer a.free(op_payload);
        store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, new_node_id, .create, .clone_tree, op_payload, currentPid(), now) catch |err| switch (err) {
            error.InvalidStateTransition, error.InvariantViolation => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_INVARIANT_VIOLATION", "create op state machine rejected beginOp", false, ""),
            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to record op_journal", true, "retry"),
        };
        ctx.db.commit() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit create reservation", true, "retry");
        };
        committed = true;
        store.ledger_trace.emitRepoPlaneEvent(a, .CreateStep1_Begin, ctx.repo.repo_id, new_node_id, host_alloc_token, &ctx.db, ctx.resDb());
    }

    var finalized = false;
    var base_ref_sha_written: ?[40]u8 = null;
    defer if (!finalized) {
        {
            var hlock = store.HostResourceLock.acquire(env.io, ctx.res_locks_dir) catch null;
            defer if (hlock) |*hl| hl.release();
            const rdb = ctx.resDb();
            rdb.beginImmediate() catch {};
            _ = store.releaseAllHostAllocations(rdb, host_alloc_token) catch {};
            rdb.commit() catch rdb.rollback();
        }
        var ref_cleanup_failed = false;
        if (base_ref_sha_written) |bsha| {
            git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, base_ref, bsha, env.environ_map) catch {
                const still = git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, base_ref, env.environ_map) catch null;
                if (still != null) ref_cleanup_failed = true;
            };
        }
        const fail_ts = nowMs(env.io);
        _ = store.releaseProjectAllocationsForNode(&ctx.db, new_node_id) catch {};
        store.transitionWorkspaceState(&ctx.db, new_node_id, .creating, .corrupted, fail_ts) catch {};
        store.finishOp(
            &ctx.db,
            op_id,
            if (ref_cleanup_failed) .needs_doctor else .aborted,
            if (ref_cleanup_failed) "create failed; orphan base ref cleanup failed" else "create failed",
            fail_ts,
        ) catch {};
        cleanupPartialNodeDir(a, canon_ws_root, new_node_id);
        bindings_cli.cleanupRuntimeNodeDir(a, env.io, ctx.repo_store, new_node_id);
    };

    // Step 2 (`resources.db` tx under HostResourceLock): claim host-scoped ports & pools by opaque token.
    {
        const bports_len: usize = if (cfg_val.bindings) |b| b.ports.len else 0;
        var host_slot_port_count: usize = 0;
        var needs_host_tx = bports_len > 0;
        if (cfg_val.slots) |*scfg| {
            for (scfg.map.values()) |sdef| {
                if (sdef.effectiveScope() == .host) {
                    if (sdef.kind == .port) {
                        host_slot_port_count += 1;
                        needs_host_tx = true;
                    } else if (sdef.kind == .pool) {
                        needs_host_tx = true;
                    }
                }
            }
        }
        if (needs_host_tx) {
            var hlock = store.HostResourceLock.acquire(env.io, ctx.res_locks_dir) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire host resource lock", true, "retry");
            };
            defer hlock.release();

            const rdb = ctx.resDb();
            rdb.beginImmediate() catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin host resource transaction", true, "retry");
            };
            var r_committed = false;
            defer if (!r_committed) rdb.rollback();
            const now_r = nowMs(env.io);

            const total_host_ports = bports_len + host_slot_port_count;
            var claimed_all_ports: []u16 = &.{};
            defer if (claimed_all_ports.len > 0) a.free(claimed_all_ports);
            if (total_host_ports > 0) {
                const eff_max: u16 = if (bports_len > 0 and host_res_cfg_opt == null and cfg_val.bindings.?.port_pool.base > port_range.max)
                    65535
                else
                    port_range.max;
                const eff_min: u16 = blk: {
                    if (bports_len > 0) {
                        const bcfg = cfg_val.bindings.?;
                        const slot_u64: u64 = @intCast(@max(@as(i64, 0), allocated_slot));
                        const off = std.math.mul(u64, slot_u64, @as(u64, bcfg.port_pool.stride)) catch break :blk port_range.min;
                        const cand = std.math.add(u64, @as(u64, bcfg.port_pool.base), off) catch break :blk port_range.min;
                        if (cand <= eff_max) break :blk @intCast(cand);
                    }
                    break :blk port_range.min;
                };
                claimed_all_ports = store.claimHostPorts(a, rdb, host_alloc_token, "__ports__", "ports", total_host_ports, eff_min, eff_max, now_r) catch |err| switch (err) {
                    error.SlotResourceExhausted => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SLOT_RESOURCE_EXHAUSTED", "host port range is exhausted", false, "remove unused workspaces or widen port_range in ~/.metafs/resources.json"),
                    else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to claim host ports", false, ""),
                };
            }

            if (bports_len > 0) {
                const bcfg = cfg_val.bindings.?;
                const fp = a.alloc(core.FrozenPort, bports_len) catch return .general_error;
                var filled: usize = 0;
                errdefer {
                    for (fp[0..filled]) |p| a.free(p.name);
                    a.free(fp);
                }
                for (bcfg.ports, 0..) |pname, pidx| {
                    fp[pidx] = .{ .name = a.dupe(u8, pname) catch return .general_error, .value = claimed_all_ports[pidx] };
                    filled += 1;
                }
                host_ports_override = fp;
            }

            if (cfg_val.slots) |*scfg| {
                const skeys = scfg.map.keys();
                const svals = scfg.map.values();
                const claimed_slot_ports: []u16 = claimed_all_ports[bports_len..];
                var sp_idx: usize = 0;
                for (skeys, svals) |sname, sdef| {
                    if (sdef.effectiveScope() != .host) continue;
                    switch (sdef.kind) {
                        .port => {
                            const k = a.dupe(u8, sname) catch return .general_error;
                            errdefer a.free(k);
                            const v = std.fmt.allocPrint(a, "{d}", .{claimed_slot_ports[sp_idx]}) catch return .general_error;
                            errdefer a.free(v);
                            slot_kvs.append(a, .{ .key = k, .value = v }) catch return .general_error;
                            sp_idx += 1;
                        },
                        .pool => {
                            const pool_name = sdef.pool orelse sname;
                            const pool_items: []const core.SlotPoolItem = if (sdef.pool) |pn| blk: {
                                if (host_res_cfg_opt) |hc| {
                                    if (hc.value.pools.map.get(pn)) |items| break :blk items;
                                }
                                return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "host slot pool not defined in ~/.metafs/resources.json", false, "define the pool in ~/.metafs/resources.json or provide inline values");
                            } else sdef.values;
                            const item = store.claimHostPoolItem(a, rdb, pool_name, pool_items, host_alloc_token, now_r) catch |err| switch (err) {
                                error.SlotResourceExhausted => {
                                    const msg = std.fmt.allocPrint(a, "host slot pool '{s}' is exhausted", .{pool_name}) catch "host slot pool exhausted";
                                    defer if (!std.mem.eql(u8, msg, "host slot pool exhausted")) a.free(msg);
                                    return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SLOT_RESOURCE_EXHAUSTED", msg, false, "release unused resources via `metafs rm` or `metafs sys resources release`");
                                },
                                else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to claim host slot pool", false, ""),
                            };
                            defer store.freePoolItem(a, item);
                            flattenPoolItemToSlots(a, sname, item, &slot_kvs) catch return .general_error;
                        },
                        .@"const", .template => {},
                    }
                }
            }

            rdb.commit() catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit host resource allocations", true, "retry");
            };
            r_committed = true;
            store.ledger_trace.emitRepoPlaneEvent(a, .CreateStep2_ClaimHost, ctx.repo.repo_id, new_node_id, host_alloc_token, &ctx.db, rdb);
        }
    }

    Dir.cwd().createDirPath(env.io, node_dir) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create node directory", false, "");
    };
    writeMetadataNeverIndex(a, env.io, node_dir);

    var base_commit_sha: [40]u8 = undefined;
    var public_base_opt: ?[40]u8 = origin_public_base_opt;
    var host_dirty_state: core.HostDirtyState = inherited_host_dirty_state;
    var born_dirty = false;
    var seed_inputs_owned: std.ArrayList(store.SeedEntryInput) = .empty;
    defer seed_inputs_owned.deinit(a);
    var host_seeds_opt: ?[]git.SeedEntry = null;
    defer if (host_seeds_opt) |hs| git.freeSeedEntries(a, hs);
    var src_seeds_opt: ?[]store.SeedEntryRecord = null;
    defer if (src_seeds_opt) |ss| store.freeRecords(store.SeedEntryRecord, a, ss);
    var copied_build_dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (copied_build_dirs.items) |d| a.free(d);
        copied_build_dirs.deinit(a);
    }

    const compiled: core.CompiledPolicy = .{ .rules = policy.rules };

    switch (origin_kind_internal) {
        .host_tree => {
            var pre_host_tree_sha: ?[40]u8 = null;
            if (pre_host_dirty) {
                const pre_tmp_idx = std.fmt.allocPrint(a, "{s}/pre_host.index", .{node_dir}) catch return .general_error;
                defer a.free(pre_tmp_idx);
                pre_host_tree_sha = computeTempTreeShaOfHost(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, pre_tmp_idx, pre_host_head_sha, policy.ephemeral_patterns, env.environ_map);
            } else if (pre_host_head_sha) |hsha| {
                pre_host_tree_sha = git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, hsha, env.environ_map) catch null;
            }

            const report = clone_backend.cloneTree(a, ctx.repo.host_root_path, work_path, &compiled) catch |err| switch (err) {
                error.CrossDeviceExdev => return json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "EXDEV_CROSS_FS", "cross-device clone failed (EXDEV)", false, "pass --allow-cross-fs-copy"),
                else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to clone host tree", false, ""),
            };
            if (report.backend == .copy_fallback) actual_backend_used = .copy_fallback;
            if (comptime builtin.is_test) {
                if (test_failpoint == .create_host_clone_window_drift) {
                    test_failpoint = .none;
                    const drift_path = Dir.path.join(a, &.{ work_path, "src.txt" }) catch return .general_error;
                    defer a.free(drift_path);
                    Dir.cwd().writeFile(env.io, .{ .sub_path = drift_path, .data = "clone-window-drift\n" }) catch return .general_error;
                }
            }

            const post_host_head_sha = git.readHeadSha(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, env.environ_map) catch pre_host_head_sha;
            const head_changed = !std.mem.eql(u8, if (pre_host_head_sha) |*s| s[0..] else "", if (post_host_head_sha) |*s| s[0..] else "");

            const g_env = makeGitEnv(ctx.repo.git_dir_path, work_path, index_path, env.environ_map, policy.ephemeral_patterns);
            const freeze = git.freezeBaseWithOptions(
                a,
                env.io,
                g_env,
                new_node_id,
                ctx.repo.host_root_path,
                pre_host_head_sha,
                copyIndexViaCow,
                .{ .allow_method_b = true, .node_id = new_node_id, .origin_sha = pre_host_head_sha, .born_dirty = head_changed },
            ) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to freeze baseline commit B0", false, "");
            };
            base_ref_sha_written = freeze.base_commit_sha;
            base_commit_sha = freeze.base_commit_sha;
            host_dirty_state = freeze.host_dirty_state;
            if (!git.isZeroSha(freeze.public_base_sha)) public_base_opt = freeze.public_base_sha;

            if (freeze.has_gitlink) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "SUBMODULE_GITLINK_UNSUPPORTED", "gitlink (160000 submodule) detected in index; unsupported", false, "");
            }

            // Detect clone-window concurrent drift.
            const tree_drifted = if (pre_host_tree_sha) |pt|
                !std.mem.eql(u8, &freeze.base_tree_sha, &pt)
            else
                false;
            if (head_changed or tree_drifted) {
                if (args.require_clean) {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "BORN_DIRTY", "host mutated during clone window (--require-clean)", true, "retry when host repository is quiescent");
                }
                born_dirty = true;
                effects.addDegradation(a, .{ .code = "BORN_DIRTY", .message = "host mutated during clone window; workspace marked born_dirty" }) catch {};
                if (a.dupe(u8, "BORN_DIRTY: host mutated during clone window")) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
                // If we reused clean HEAD, base_commit_sha equals HEAD so keep it; otherwise base already got trailer if head_changed.
                if (tree_drifted and !head_changed and pre_host_head_sha != null and std.mem.eql(u8, &base_commit_sha, &pre_host_head_sha.?)) {
                    // unreachable since tree differed from head_tree
                } else if (tree_drifted and !head_changed) {
                    // Rebuild dirty base commit with MetaFS-Born-Dirty: true trailer.
                    const subj = std.fmt.allocPrint(a, "metafs:base:{s}", .{new_node_id}) catch return .general_error;
                    defer a.free(subj);
                    const msg = git.formatCommitWithTrailers(a, subj, new_node_id, 0, .base, pre_host_head_sha, true) catch return .general_error;
                    defer a.free(msg);
                    var ct = if (pre_host_head_sha) |hs|
                        git.runBareGit(a, env.io, ctx.repo.git_dir_path, &.{ "commit-tree", &freeze.base_tree_sha, "-p", &hs, "-m", msg }, false, env.environ_map) catch return .general_error
                    else
                        git.runBareGit(a, env.io, ctx.repo.git_dir_path, &.{ "commit-tree", &freeze.base_tree_sha, "-m", msg }, false, env.environ_map) catch return .general_error;
                    defer ct.deinit(a);
                    if (ct.exit_code == 0) {
                        if (git.parseShaHex(ct.stdout)) |new_b0| {
                            if (git.updateRefCas(a, env.io, ctx.repo.git_dir_path, base_ref, new_b0, base_commit_sha, env.environ_map)) |_| {
                                base_commit_sha = new_b0;
                                base_ref_sha_written = new_b0;
                            } else |_| {}
                        }
                    }
                }
            }

            if (pre_host_head_sha == null or !std.mem.eql(u8, &base_commit_sha, &pre_host_head_sha.?)) {
                effects.addSnapshotCreated(a, .{
                    .sha = ownStr(a, &owned_strs, &base_commit_sha) catch "",
                    .node_id = ownStr(a, &owned_strs, new_node_id) catch "",
                    .seq = 0,
                    .kind = .base,
                    .reason = .dirty_host_base,
                }) catch {};
            }

            if (args.copy_build_cache) {
                copyBuildCacheDirs(a, env.io, clone_backend, ctx.repo.host_root_path, work_path, canon_ws_root, new_node_id, policy.policy_entries, &actual_backend_used, &copied_build_dirs, &create_warnings);
            }

            switch (seed_spec) {
                .none => {
                    removeClonedIgnoredEntries(a, env.io, ctx.repo.git_dir_path, work_path, index_path, policy.ephemeral_patterns, env.environ_map, canon_ws_root, new_node_id, &create_warnings) catch {
                        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to strip ignored seeds for --seeds none", false, "");
                    };
                },
                .host => {
                    const entries = git.scanIgnoredSeeds(a, env.io, g_env, policy.seed_include, policy.ephemeral_patterns) catch {
                        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to scan ignored seed entries", false, "");
                    };
                    host_seeds_opt = entries;
                    const converted = convertSeedInputs(a, entries, .host_ignored) catch return .general_error;
                    defer a.free(converted);
                    seed_inputs_owned.appendSlice(a, converted) catch return .general_error;
                },
                .workspace => |*seed_ws| {
                    removeClonedIgnoredEntries(a, env.io, ctx.repo.git_dir_path, work_path, index_path, policy.ephemeral_patterns, env.environ_map, canon_ws_root, new_node_id, &create_warnings) catch {
                        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to strip host ignored seeds before copying --seeds workspace", false, "");
                    };
                    const srows = store.listSeedEntries(a, &ctx.db, seed_ws.node_id) catch {
                        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list seed entries from seed workspace", false, "");
                    };
                    src_seeds_opt = srows;
                    copySeedsFromLiveTree(a, env.io, clone_backend, &compiled, seed_ws.work_path, work_path, srows, seed_ws.name, &actual_backend_used, &seed_inputs_owned, &create_warnings) catch {};
                },
            }
        },
        .ws_tree => {
            const sw = &src_ws_opt.?;
            const origin_sha = origin_commit_sha_opt.?;
            const origin_tree_sha = git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, origin_sha, env.environ_map) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to resolve source origin tree SHA", false, "");
            };
            const report = clone_backend.cloneTree(a, sw.work_path, work_path, &compiled) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to clone source workspace tree", false, "");
            };
            if (report.backend == .copy_fallback) actual_backend_used = .copy_fallback;

            cow.cloneFilePreserveMtime(sw.index_path, index_path) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to copy source workspace index", false, "");
            };
            const new_env = makeGitEnv(ctx.repo.git_dir_path, work_path, index_path, env.environ_map, policy.ephemeral_patterns);
            const new_b0_tree = git.currentWorkTreeSha(a, env.io, new_env) catch origin_tree_sha;

            if (!std.mem.eql(u8, &new_b0_tree, &origin_tree_sha)) {
                if (args.require_clean) {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "BORN_DIRTY", "source workspace mutated during clone window (--require-clean)", true, "retry when source workspace is quiescent");
                }
                born_dirty = true;
                effects.addDegradation(a, .{ .code = "BORN_DIRTY", .message = "source workspace mutated during clone window; workspace marked born_dirty" }) catch {};
                if (a.dupe(u8, "BORN_DIRTY: source workspace mutated during clone window")) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
                const subj = std.fmt.allocPrint(a, "metafs:base:{s}", .{new_node_id}) catch return .general_error;
                defer a.free(subj);
                const msg = git.formatCommitWithTrailers(a, subj, new_node_id, 0, .base, origin_sha, true) catch return .general_error;
                defer a.free(msg);
                var ct = git.runBareGit(a, env.io, ctx.repo.git_dir_path, &.{ "commit-tree", &new_b0_tree, "-p", &origin_sha, "-m", msg }, false, env.environ_map) catch {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to synthesize born-dirty base commit", false, "");
                };
                defer ct.deinit(a);
                if (ct.exit_code != 0) return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to synthesize born-dirty base commit", false, "");
                base_commit_sha = git.parseShaHex(ct.stdout) orelse return .general_error;
                // Refresh index to match synthesized B0 cleanly.
                var add_res = git.runGitAddAll(a, env.io, new_env) catch return .general_error;
                add_res.deinit(a);
            } else {
                base_commit_sha = origin_sha;
            }
            git.updateRefCas(a, env.io, ctx.repo.git_dir_path, base_ref, base_commit_sha, git.zero_sha, env.environ_map) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to publish base ref", false, "");
            };
            base_ref_sha_written = base_commit_sha;

            if (args.copy_build_cache) {
                copyBuildCacheDirs(a, env.io, clone_backend, sw.work_path, work_path, canon_ws_root, new_node_id, policy.policy_entries, &actual_backend_used, &copied_build_dirs, &create_warnings);
            }

            switch (seed_spec) {
                .none => {
                    removeClonedIgnoredEntries(a, env.io, ctx.repo.git_dir_path, work_path, index_path, policy.ephemeral_patterns, env.environ_map, canon_ws_root, new_node_id, &create_warnings) catch {
                        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to strip inherited ignored seeds for --seeds none", false, "");
                    };
                },
                .host => {
                    removeClonedIgnoredEntries(a, env.io, ctx.repo.git_dir_path, work_path, index_path, policy.ephemeral_patterns, env.environ_map, canon_ws_root, new_node_id, &create_warnings) catch {
                        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to strip inherited ignored seeds before copying host seeds", false, "");
                    };
                    copyHostIgnoredSeeds(a, env.io, clone_backend, &compiled, ctx.repo.host_root_path, ctx.repo.git_dir_path, work_path, policy.seed_include, policy.ephemeral_patterns, env.environ_map, &actual_backend_used, &seed_inputs_owned, &host_seeds_opt, &create_warnings) catch {
                        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to copy host ignored seeds", false, "");
                    };
                },
                .workspace => |*seed_ws| {
                    if (std.mem.eql(u8, seed_ws.node_id, sw.node_id)) {
                        // Already cloned with cloneTree! Just copy seed metadata records.
                        const srows = store.listSeedEntries(a, &ctx.db, sw.node_id) catch {
                            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list source workspace seed entries", false, "");
                        };
                        src_seeds_opt = srows;
                        for (srows) |ps| {
                            seed_inputs_owned.append(a, .{
                                .rel_path = ps.rel_path,
                                .origin = .parent_inherited,
                                .entry_kind = ps.entry_kind,
                                .size_bytes = ps.size_bytes,
                                .mtime_ns = ps.mtime_ns,
                                .mode = ps.mode,
                                .sha256 = ps.sha256,
                            }) catch return .general_error;
                        }
                    } else {
                        // Release source lock before locking distinct seed workspace (strictly <= 2 NodeLocks held).
                        if (src_lock_opt) |*l| {
                            l.release();
                            src_lock_opt = null;
                        }
                        var seed_lock = store.NodeLock.acquire(env.io, ctx.locks_dir, seed_ws.node_id) catch {
                            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire seed workspace lock", true, "retry");
                        };
                        defer seed_lock.release();
                        const seed_id = a.dupe(u8, seed_ws.node_id) catch return .general_error;
                        defer a.free(seed_id);
                        const seed_name = a.dupe(u8, seed_ws.name) catch return .general_error;
                        defer a.free(seed_name);
                        const fresh_seed = (store.getWorkspaceById(a, &ctx.db, seed_id) catch {
                            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to reload seed workspace", false, "");
                        }) orelse {
                            return emitDeletedHintOrNotFound(a, env, &ctx, t_cmd, "SEED_SOURCE_DELETED", seed_name, true);
                        };
                        seed_ws.deinit(a);
                        seed_ws.* = fresh_seed;
                        hydrateWs(a, ctx.repo_store, seed_ws);
                        if (seed_ws.state != .ready) {
                            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "seed source workspace is not ready", false, "");
                        }
                        if (store.hasRecoverableOpForNode(&ctx.db, seed_ws.node_id) catch {
                            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to check seed workspace ops", false, "");
                        }) {
                            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "seed source workspace has a pending or needs_doctor operation", true, "run `metafs sys doctor --repair` first");
                        }
                        removeClonedIgnoredEntries(a, env.io, ctx.repo.git_dir_path, work_path, index_path, policy.ephemeral_patterns, env.environ_map, canon_ws_root, new_node_id, &create_warnings) catch {
                            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to strip inherited ignored seeds before copying --seeds workspace", false, "");
                        };
                        const srows = store.listSeedEntries(a, &ctx.db, seed_ws.node_id) catch {
                            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list seed workspace entries", false, "");
                        };
                        src_seeds_opt = srows;
                        copySeedsFromLiveTree(a, env.io, clone_backend, &compiled, seed_ws.work_path, work_path, srows, seed_ws.name, &actual_backend_used, &seed_inputs_owned, &create_warnings) catch {};
                    }
                },
            }
        },
        .snapshot => {
            const origin_sha = origin_commit_sha_opt.?;
            Dir.cwd().createDirPath(env.io, work_path) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create workspace work directory", false, "");
            };
            const new_env = makeGitEnv(ctx.repo.git_dir_path, work_path, index_path, env.environ_map, &.{});
            git.checkoutCommitToWorkTree(a, env.io, new_env, &origin_sha) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to checkout snapshot commit into workspace", false, "");
            };
            base_commit_sha = origin_sha;
            git.updateRefCas(a, env.io, ctx.repo.git_dir_path, base_ref, base_commit_sha, git.zero_sha, env.environ_map) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to publish base ref", false, "");
            };
            base_ref_sha_written = base_commit_sha;

            switch (seed_spec) {
                .none => {},
                .host => {
                    copyHostIgnoredSeeds(a, env.io, clone_backend, &compiled, ctx.repo.host_root_path, ctx.repo.git_dir_path, work_path, policy.seed_include, policy.ephemeral_patterns, env.environ_map, &actual_backend_used, &seed_inputs_owned, &host_seeds_opt, &create_warnings) catch {
                        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to scan host ignored seeds", false, "");
                    };
                },
                .workspace => |*sw| {
                    const srows = store.listSeedEntries(a, &ctx.db, sw.node_id) catch return .general_error;
                    src_seeds_opt = srows;
                    copySeedsFromLiveTree(a, env.io, clone_backend, &compiled, sw.work_path, work_path, srows, sw.name, &actual_backend_used, &seed_inputs_owned, &create_warnings) catch {};
                },
            }
        },
    }

    const fp = serializeCreateBaseFrozen(a, .{
        .seq = 0,
        .git_ref = base_ref,
        .expected_old_sha = &git.zero_sha,
        .proposed_sha = &base_commit_sha,
        .host_alloc_token = host_alloc_token,
    }) catch |err| switch (err) {
        error.InvariantViolation => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_INVARIANT_VIOLATION", "create base_frozen payload violated runtime invariant", false, ""),
        else => return .general_error,
    };
    defer a.free(fp);
    store.updateOpStep(&ctx.db, op_id, .base_frozen, fp, nowMs(env.io)) catch |err| switch (err) {
        error.InvalidStateTransition, error.InvariantViolation => {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_INVARIANT_VIOLATION", "create op state machine rejected base_frozen step", false, "");
        },
        else => {},
    };
    if (comptime builtin.is_test) {
        if (test_failpoint == .create_after_base_frozen) {
            test_failpoint = .none;
            finalized = true;
            return .general_error;
        }
    }

    if (cross_fs_copy) {
        if (a.dupe(u8, "cross-fs copy fallback used: source and ws_root are on different filesystems")) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
        effects.addDegradation(a, .{ .code = "COPY_FALLBACK", .message = "cross-fs copy fallback used" }) catch {};
    } else if (actual_backend_used == .copy_fallback) {
        if (a.dupe(u8, "copy_fallback used")) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
        effects.addDegradation(a, .{ .code = "COPY_FALLBACK", .message = "copy_fallback used" }) catch {};
    }

    // Opt-in Rust warm_target_cow seeding.
    var rust_warm_seeded = false;
    if (isAdapterEnabled(policy.enabled_adapters, "rust") and cfg_val.adapters.rust.warm_target_cow) {
        if (!hasActiveEphemeralRule(policy.rules, "target")) {
            if (a.dupe(u8, "rust warm_target_cow skipped: target/ contains tracked files")) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
        } else if (git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, base_commit_sha, env.environ_map) catch null) |b0_tree_sha| {
            const cargo_lock_path = Dir.path.join(a, &.{ work_path, "Cargo.lock" }) catch null;
            defer if (cargo_lock_path) |p| a.free(p);
            const cargo_lock_bytes: ?[]u8 = if (cargo_lock_path) |p|
                Dir.cwd().readFileAlloc(env.io, p, a, .limited(16 * 1024 * 1024)) catch null
            else
                null;
            defer if (cargo_lock_bytes) |b| a.free(b);
            const rustc_vv_owned = exec_env.probeRustcVerboseVersion(a, env.io, env.environ_map);
            defer if (rustc_vv_owned) |v| a.free(v);
            const rustc_vv: []const u8 = rustc_vv_owned orelse "unknown";
            const eff_rf_owned = adapter.extractEffectiveRustflags(a, env.environ_map) catch null;
            defer if (eff_rf_owned) |rf| a.free(rf);
            const warm_key = adapter.computeRustWarmKeyV2(.{
                .b0_tree_sha = &b0_tree_sha,
                .cargo_lock_bytes = cargo_lock_bytes,
                .rustc_vv = rustc_vv,
                .profile = cfg_val.adapters.rust.warm_profile,
                .target_triple = cfg_val.adapters.rust.warm_target,
                .features = cfg_val.adapters.rust.warm_features,
                .effective_rustflags = eff_rf_owned orelse "",
            });
            const warm_dir = Dir.path.join(a, &.{ ctx.repo_store, "warm", "rust-warm-target", &warm_key }) catch null;
            defer if (warm_dir) |p| a.free(p);
            const warm_target = if (warm_dir) |wd| Dir.path.join(a, &.{ wd, "target" }) catch null else null;
            defer if (warm_target) |p| a.free(p);
            const mp_opt = if (warm_dir) |wd| Dir.path.join(a, &.{ wd, "manifest.json" }) catch null else null;
            defer if (mp_opt) |p| a.free(p);
            const manifest_ok = blk: {
                const mp = mp_opt orelse break :blk false;
                const mbytes = Dir.cwd().readFileAlloc(env.io, mp, a, .limited(1024 * 1024)) catch break :blk false;
                defer a.free(mbytes);
                var mparsed = std.json.parseFromSlice(exec_env.WarmManifest, a, mbytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch break :blk false;
                defer mparsed.deinit();
                const m = mparsed.value;
                break :blk m.schema_version == 2 and
                    std.mem.eql(u8, m.provenance, exec_env.warm_provenance) and
                    std.mem.eql(u8, m.warm_key, &warm_key) and
                    std.mem.eql(u8, m.b0_tree_sha, &b0_tree_sha) and
                    std.mem.eql(u8, m.profile, cfg_val.adapters.rust.warm_profile) and
                    optStrEql(m.target_triple, cfg_val.adapters.rust.warm_target) and
                    std.mem.eql(u8, m.features, cfg_val.adapters.rust.warm_features);
            };
            if (warm_target) |wt| {
                const st_opt = Dir.cwd().statFile(env.io, wt, .{ .follow_symlinks = false }) catch null;
                if (manifest_ok and st_opt != null and st_opt.?.kind == .directory) {
                    const dst_target = Dir.path.join(a, &.{ work_path, "target" }) catch null;
                    defer if (dst_target) |p| a.free(p);
                    if (dst_target) |dt| {
                        const empty_pol: core.CompiledPolicy = .{};
                        if (backend.cloneTree(a, wt, dt, &empty_pol)) |_| {
                            stripIncrementalDirsUnderAbsPath(a, env.io, work_path, "target");
                            rust_warm_seeded = true;
                            setPolicySeedMode(policy.policy_entries, "target", .cow_from_warm_base);
                        } else |_| {}
                    }
                }
            }
        }
    }

    // Materialize runtime bindings & resolve `const`/`template` slots.
    const runtime_root = store.projectRuntimeRoot(a, ctx.repo_store) catch return .general_error;
    defer a.free(runtime_root);
    const runtime_dir = store.projectNodeRuntimeDir(a, ctx.repo_store, new_node_id) catch return .general_error;
    defer a.free(runtime_dir);
    const bindings_file = store.projectNodeBindingsJsonPath(a, ctx.repo_store, new_node_id) catch return .general_error;
    defer a.free(bindings_file);
    const env_file = store.projectNodeBindingsEnvPath(a, ctx.repo_store, new_node_id) catch return .general_error;
    defer a.free(env_file);

    if (cfg_val.slots) |*scfg| {
        const skeys = scfg.map.keys();
        const svals = scfg.map.values();
        for (skeys, svals) |sname, sdef| {
            if (sdef.kind == .@"const") {
                const k = a.dupe(u8, sname) catch return .general_error;
                errdefer a.free(k);
                const v = a.dupe(u8, sdef.value.?) catch return .general_error;
                errdefer a.free(v);
                slot_kvs.append(a, .{ .key = k, .value = v }) catch return .general_error;
            }
        }
        const slot_str = std.fmt.allocPrint(a, "{d}", .{allocated_slot}) catch return .general_error;
        defer a.free(slot_str);
        const ns_str = std.fmt.allocPrint(a, "ws_{d}", .{allocated_slot}) catch return .general_error;
        defer a.free(ns_str);
        for (skeys, svals) |sname, sdef| {
            if (sdef.kind == .template) {
                const k = a.dupe(u8, sname) catch return .general_error;
                errdefer a.free(k);
                const v = core.expandSlotTemplate(a, sdef.effectiveTemplate().?, slot_str, ns_str, args.name, new_node_id, work_path, runtime_dir, slot_kvs.items) catch {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "failed to expand slot template", false, "check ${slots.<key>} references in .metafs.json");
                };
                errdefer a.free(v);
                slot_kvs.append(a, .{ .key = k, .value = v }) catch return .general_error;
            }
        }
    }
    const slot_values_json = serializeSlotsKvJson(a, slot_kvs.items) catch return .general_error;
    defer a.free(slot_values_json);

    const bindings_spec_eff: core.BindingsConfig = cfg_val.bindings orelse .{};
    var norm_shared = bindings_cli.normalizeSharedBindings(a, env.io, ctx.repo.host_root_path, &bindings_spec_eff) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "BINDINGS_FAILED", "failed to normalize shared binding paths", false, "");
    };
    defer norm_shared.deinit(a);
    for (norm_shared.warnings) |sw| {
        if (a.dupe(u8, sw)) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
    }

    var eval_bindings = core.evaluateBindings(a, &bindings_spec_eff, .{
        .slot = allocated_slot,
        .ws_name = args.name,
        .node_id = new_node_id,
        .work_dir = work_path,
        .runtime_dir = runtime_dir,
        .bindings_file = bindings_file,
        .env_file = env_file,
        .resolved_shared = norm_shared.items,
        .allocated_ports = host_ports_override,
        .allocated_slots = slot_kvs.items,
    }) catch |err| switch (err) {
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid bindings configuration for allocated slot", false, "adjust bindings port_pool base/stride"),
        else => return .general_error,
    };
    defer eval_bindings.deinit(a);
    for (eval_bindings.warnings) |bw| {
        if (a.dupe(u8, bw)) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
    }

    var mat_bindings = bindings_cli.materializeRuntimeBindings(a, env.io, runtime_root, &eval_bindings.frozen) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "BINDINGS_MATERIALIZE_FAILED", "failed to materialize runtime bindings", false, "");
    };
    defer mat_bindings.deinit(a);
    for (mat_bindings.warnings) |mw| {
        if (a.dupe(u8, mw)) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
    }

    const node_eff_cfg_json = exec_env.encodeNodeEffectiveConfig(a, .{
        .schema_version = 2,
        .git_shim = cfg_val.git_shim,
        .adapters = policy.enabled_adapters,
        .rust = cfg_val.adapters.rust,
        .build = cfg_val.build,
        .seed_include = cfg_val.paths.seed_include,
        .ephemeral_exclude = cfg_val.paths.ephemeral_exclude,
        .bindings_spec = cfg_val.bindings,
        .bindings_frozen = eval_bindings.frozen,
    }) catch return .general_error;
    defer a.free(node_eff_cfg_json);

    const public_base_str: ?[]const u8 = if (public_base_opt) |*s| s[0..] else null;
    const origin_commit_str: ?[]const u8 = if (origin_commit_sha_opt) |*s| s[0..] else null;
    const now = nowMs(env.io);

    {
        ctx.db.beginImmediate() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to commit ready state", true, "retry");
        };
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        store.insertSnapshotCache(&ctx.db, .{
            .node_id = new_node_id,
            .seq = 0,
            .git_commit_sha = &base_commit_sha,
            .kind = .base,
            .parent_commit_sha = origin_commit_str,
            .message = "base",
            .files_changed = 0,
            .born_dirty = born_dirty,
            .created_at_ms = now,
        }) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to insert base snapshot_cache row", false, "");
        };
        store.putPolicyEntries(&ctx.db, new_node_id, policy.policy_entries) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to save policy map", false, "");
        };
        store.putSeedEntries(&ctx.db, new_node_id, seed_inputs_owned.items) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to save seed entries", false, "");
        };
        store.updateWorkspaceReady(
            &ctx.db,
            new_node_id,
            &base_commit_sha,
            &base_commit_sha,
            public_base_str,
            origin_commit_str,
            born_dirty,
            host_dirty_state,
            now,
        ) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "failed to transition workspace to ready", false, "");
        };
        if (actual_backend_used != .copy_fallback or probe.cow_capability == .copy_fallback) {
            store.updateWorkspaceBackendUsed(&ctx.db, new_node_id, actual_backend_used, now) catch {};
        } else {
            store.updateWorkspaceBackendUsed(&ctx.db, new_node_id, .copy_fallback, now) catch {};
        }
        store.updateWorkspaceMetadata(&ctx.db, new_node_id, node_eff_cfg_json, now) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to persist workspace metadata", false, "");
        };
        store.updateWorkspaceSlotValues(&ctx.db, new_node_id, slot_values_json, now) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to persist workspace slot values", false, "");
        };
        store.finishOp(&ctx.db, op_id, .committed, null, now) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to finalize create op", false, "");
        };
        ctx.db.commit() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit create tx", true, "retry");
        };
        committed = true;
        store.ledger_trace.emitRepoPlaneEvent(a, .CreateStep3_Ready, ctx.repo.repo_id, new_node_id, host_alloc_token, &ctx.db, ctx.resDb());
    }
    finalized = true;
    if (born_dirty) core.rv.hit(.create_born_dirty);
    switch (db_origin_kind) {
        .host => core.rv.hit(.create_from_host),
        .pin, .snapshot => core.rv.hit(.create_from_pin_or_snap),
        .workspace => {},
    }
    if (ctx.res_fallback_local) {
        effects.addDegradation(a, .{ .code = "LOCAL_RESOURCE_POOL_FALLBACK", .message = "using project-local resource pool fallback" }) catch {};
    }

    // Populate Effects + refresh ro-gitdir/.
    effects.addRefWritten(a, .{
        .ref = ownStr(a, &owned_strs, base_ref) catch "",
        .old_sha = null,
        .new_sha = ownStr(a, &owned_strs, &base_commit_sha) catch "",
    }) catch {};
    effects.addWorkspaceMutated(a, .{
        .node_id = ownStr(a, &owned_strs, new_node_id) catch "",
        .name = ownStr(a, &owned_strs, args.name) catch "",
        .action = .created,
    }) catch {};
    effects.addFacet(a, .versioned) catch {};
    if (seed_spec != .none) effects.addFacet(a, .seed) catch {};
    if (copied_build_dirs.items.len > 0 or rust_warm_seeded) effects.addFacet(a, .ephemeral) catch {};
    effects.addFacet(a, .runtime) catch {};
    effects.addFacet(a, .binding_files) catch {};
    effects.addFacet(a, .git_refs) catch {};
    effects.addRuntimePath(a, ownStr(a, &owned_strs, work_path) catch "") catch {};
    effects.addRuntimePath(a, ownStr(a, &owned_strs, index_path) catch "") catch {};
    effects.addRuntimePath(a, ownStr(a, &owned_strs, runtime_dir) catch "") catch {};

    if (store.getWorkspaceById(a, &ctx.db, new_node_id) catch null) |ws_val| {
        var fresh_ws = ws_val;
        defer fresh_ws.deinit(a);
        hydrateWs(a, ctx.repo_store, &fresh_ws);
        const ro_opt = refreshRoGitDirLocked(a, env.io, &ctx, &fresh_ws, env.environ_map, &effects, &owned_strs, &create_warnings);
        if (ro_opt) |ro| a.free(ro);
    }

    const data: CreateData = .{
        .node_id = new_node_id,
        .name = args.name,
        .state = "ready",
        .backend_used = actual_backend_used.dbName(),
        .work_path = work_path,
        .base_commit_sha = &base_commit_sha,
        .cursor_commit_sha = &base_commit_sha,
        .public_base_sha = public_base_str,
        .origin_commit_sha = origin_commit_str,
        .origin_kind = db_origin_kind.asString(),
        .origin_source_node_id = origin_source_node_id,
        .origin_source_name = origin_source_name,
        .next_seq = 1,
        .born_dirty = born_dirty,
        .host_dirty_state = host_dirty_state.asString(),
        .seed_source = seed_spec.label(),
        .seed_files_count = seed_inputs_owned.items.len,
        .copied_build_dirs = copied_build_dirs.items,
        .adapters = policy.enabled_adapters,
        .rust_warm_seeded = rust_warm_seeded,
        .bindings = .{ .frozen = &eval_bindings.frozen, .probes = mat_bindings.probes },
        .duration_ms = nowMs(env.io) - t_start,
    };
    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id, false, data, effects.build(), create_warnings.items);
    }
    env.stdout.print("created {s} ({s}) at {s} [backend={s}, born_dirty={}, seeds={d}, {d}ms]\n", .{
        data.name, data.node_id, data.work_path, data.backend_used, data.born_dirty, data.seed_files_count, data.duration_ms,
    }) catch return .general_error;
    for (create_warnings.items) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: snap
// ---------------------------------------------------------------------------

pub fn cmdSnap(env: ExecEnv, args: args_mod.SnapArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "snap";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var ws = switch (resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, args.ws)) {
        .ok => |w| w,
        .exit_code => |code| return code,
    };
    defer ws.deinit(a);

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer freeOwnedStrs(a, &owned_strs);
    var warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (warnings.items) |w| a.free(w);
        warnings.deinit(a);
    }

    if (env.dry_run) {
        if (ws.state != .ready) {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "INVALID_STATE", "snap requires a ready workspace", false, "");
        }
        const cur_sha = git.parseShaHex(ws.cursor_commit_sha) orelse {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "INVALID_STATE", "workspace lacks valid cursor_commit_sha", false, "");
        };
        var eph = loadNodeEphemeralExcludes(a, &ctx.db, ws.node_id) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to load ephemeral excludes", false, "");
        };
        defer eph.deinit(a);
        const g_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, eph.patterns);
        const clean = git.isWorkTreeCleanAgainst(a, env.io, g_env, &cur_sha) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to check workspace cleanliness", false, "");
        };
        const head_ref = git.formatHeadRef(a, ws.node_id) catch return .general_error;
        defer a.free(head_ref);
        const pred_seq: u64 = if (clean)
            findSeqForSha(a, env.io, &ctx, ws.node_id, cur_sha, env.environ_map)
        else
            @intCast(@max(@as(i64, 1), ws.next_seq));
        var branch_ref_pred: ?[]u8 = null;
        defer if (branch_ref_pred) |b| a.free(b);
        if (!clean) {
            const head_sha_opt = git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, head_ref, env.environ_map) catch null;
            if (head_sha_opt) |hsha| {
                if (!std.mem.eql(u8, &hsha, &cur_sha)) {
                    const old_seq = findSeqForSha(a, env.io, &ctx, ws.node_id, hsha, env.environ_map);
                    branch_ref_pred = git.formatBranchRef(a, ws.node_id, old_seq) catch null;
                    if (branch_ref_pred) |br| {
                        effects.addRefWritten(a, .{ .ref = ownStr(a, &owned_strs, br) catch "", .old_sha = null, .new_sha = ownStr(a, &owned_strs, &hsha) catch "" }) catch {};
                    }
                }
            }
            effects.addSnapshotCreated(a, .{
                .sha = ownStr(a, &owned_strs, &cur_sha) catch "",
                .node_id = ownStr(a, &owned_strs, ws.node_id) catch "",
                .seq = pred_seq,
                .kind = .snap,
                .reason = .explicit,
            }) catch {};
            effects.addRefWritten(a, .{
                .ref = ownStr(a, &owned_strs, head_ref) catch "",
                .old_sha = if (head_sha_opt) |hs| (ownStr(a, &owned_strs, &hs) catch null) else null,
                .new_sha = ownStr(a, &owned_strs, &cur_sha) catch "",
            }) catch {};
            effects.addWorkspaceMutated(a, .{
                .node_id = ownStr(a, &owned_strs, ws.node_id) catch "",
                .name = ownStr(a, &owned_strs, ws.name) catch "",
                .action = .snapped,
            }) catch {};
            effects.addFacet(a, .git_refs) catch {};
        }
        const node_dir = Dir.path.dirname(ws.work_path) orelse ctx.repo.ws_root_path;
        const ro_pred = Dir.path.join(a, &.{ node_dir, "ro-gitdir" }) catch "";
        if (ro_pred.len > 0) {
            effects.addRuntimePath(a, ownStr(a, &owned_strs, ro_pred) catch "") catch {};
            effects.addFacet(a, .runtime) catch {};
            a.free(ro_pred);
        }
        const next_seq_pred: i64 = if (clean) ws.next_seq else @max(ws.next_seq, @as(i64, @intCast(pred_seq + 1)));
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                .node_id = ws.node_id,
                .name = ws.name,
                .seq = pred_seq,
                .git_commit_sha = cur_sha[0..],
                .git_ref = head_ref,
                .branch_ref_written = branch_ref_pred,
                .files_changed = @as(u64, 0),
                .unchanged = clean,
                .next_seq = next_seq_pred,
                .tier = "tier0_clean",
            }, effects.build(), warnings.items);
        }
        env.stdout.print("dry-run snap {s}: unchanged={} seq={d}\n", .{ ws.name, clean, pred_seq }) catch return .general_error;
        return .ok;
    }

    var nlock = store.NodeLock.acquire(env.io, ctx.locks_dir, ws.node_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire node lock", true, "retry");
    };
    defer nlock.release();

    const reloaded = (store.getWorkspaceById(a, &ctx.db, ws.node_id) catch return .general_error) orelse {
        return emitDeletedHintOrNotFound(a, env, &ctx, t_cmd, "TARGET_NOT_FOUND", ws.name, false);
    };
    ws.deinit(a);
    ws = reloaded;
    hydrateWs(a, ctx.repo_store, &ws);

    var op_id_owned: ?[]u8 = null;
    defer if (op_id_owned) |o| a.free(o);
    var out = switch (snapWorkspaceLocked(a, env, &ctx, &ws, args.message, .explicit, t_cmd, &op_id_owned, &effects, &owned_strs, &warnings)) {
        .ok => |s| s,
        .exit_code => |code| return code,
    };
    defer out.deinit(a);

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id_owned, false, .{
            .node_id = ws.node_id,
            .name = ws.name,
            .seq = out.seq,
            .git_commit_sha = out.sha[0..],
            .git_ref = out.git_ref,
            .branch_ref_written = out.branch_ref_written,
            .files_changed = out.files_changed,
            .unchanged = out.unchanged,
            .next_seq = ws.next_seq,
            .tier = @tagName(out.tier),
        }, effects.build(), warnings.items);
    }
    if (out.unchanged) {
        env.stdout.print("unchanged (cursor={s})\n", .{out.sha[0..]}) catch return .general_error;
    } else {
        env.stdout.print("snap ckpt-{d} ({s}) files_changed={d}\n", .{ out.seq, out.sha[0..], out.files_changed }) catch return .general_error;
    }
    for (warnings.items) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: restore (incl. 6-step external `cursor-next` protocol, RFC §5.2.1)
// ---------------------------------------------------------------------------

fn isCommitCoveredByNodeRefs(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *RepoCtx,
    node_id: []const u8,
    base_sha_str: []const u8,
    target_sha: [40]u8,
    env_map: *const std.process.Environ.Map,
) bool {
    if (git.parseShaHex(base_sha_str)) |bsha| {
        if (std.mem.eql(u8, &bsha, &target_sha)) return true;
    }
    if (store.getSnapshotCacheBySha(allocator, &ctx.db, node_id, &target_sha) catch null) |rec_val| {
        var rec = rec_val;
        rec.deinit(allocator);
        return true;
    }
    const prefix = std.fmt.allocPrint(allocator, "refs/metafs/nodes/{s}/", .{node_id}) catch return false;
    defer allocator.free(prefix);
    const refs = git.listMetafsRefs(allocator, io, ctx.repo.git_dir_path, prefix, env_map) catch return false;
    defer git.freeRefEntries(allocator, refs);
    for (refs) |r| {
        if (std.mem.endsWith(u8, r.name, "/cursor") or std.mem.endsWith(u8, r.name, "/cursor-next")) continue;
        if (std.mem.eql(u8, &r.sha, &target_sha)) return true;
        var mb = git.runBareGit(allocator, io, ctx.repo.git_dir_path, &.{ "merge-base", "--is-ancestor", &target_sha, &r.sha }, true, env_map) catch continue;
        defer mb.deinit(allocator);
        if (mb.exit_code == 0) return true;
    }
    return false;
}

pub const RestoreOutcome = struct {
    node_id: []u8,
    name: []u8,
    target_commit_sha: [40]u8,
    external_snapshot: bool,
    build_generation: i64,
    pre_snap_sha: ?[40]u8 = null,
    pre_snap_seq: ?u64 = null,
    tracked_restored: u64,
    tracked_deleted: u64,
    seeds_preserved: u64,
    local_ignored_preserved: u64,
    local_ignored_deleted: u64,
    ephemeral_preserved: u64,
    ephemeral_deleted: u64,
    untracked_deleted: u64,
    bumped_mtime_ns: i128,

    pub fn deinit(self: *RestoreOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.node_id);
        allocator.free(self.name);
        self.* = undefined;
    }
};

pub const RestoreResult = union(enum) {
    ok: RestoreOutcome,
    exit_code: core.ExitCode,
};

pub fn restoreWorkspaceInternal(
    allocator: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    ws_in: *store.WorkspaceRecord,
    target_sha: [40]u8,
    discard_changes: bool,
    snap_first: bool,
    clean_ignored: bool,
    clean_build: bool,
    cmd_label: []const u8,
    dry_run: bool,
    op_id_out: *?[]u8,
    effects: *core.EffectsBuilder,
    owned_strings: *std.ArrayList([]u8),
    warnings: *std.ArrayList([]u8),
) RestoreResult {
    var ws_local: ?store.WorkspaceRecord = null;
    defer if (ws_local) |*w| w.deinit(allocator);
    var ws: *store.WorkspaceRecord = ws_in;

    var nlock_opt: ?store.NodeLock = null;
    defer if (nlock_opt) |*l| l.release();

    if (!dry_run) {
        nlock_opt = store.NodeLock.acquire(env.io, ctx.locks_dir, ws.node_id) catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "LOCK_FAILED", "failed to acquire node lock", true, "retry") };
        };
        const reloaded = (store.getWorkspaceById(allocator, &ctx.db, ws.node_id) catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to reload workspace", false, "") };
        }) orelse {
            return .{ .exit_code = emitDeletedHintOrNotFound(allocator, env, ctx, cmd_label, "TARGET_NOT_FOUND", ws.name, false) };
        };
        ws_local = reloaded;
        hydrateWs(allocator, ctx.repo_store, &ws_local.?);
        ws = &ws_local.?;
    }

    if (ws.state != .ready) {
        return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, dry_run, "INVALID_STATE", "restore requires a ready workspace", false, "") };
    }

    const ws_token: []const u8 = ws.host_alloc_token orelse ws.node_id;
    // Lock hierarchy check for active leases (pure host ledger) / pending ops (project DB).
    if (!dry_run) {
        if (store.hasRecoverableOpForNode(&ctx.db, ws.node_id) catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to check recoverable ops", false, "") };
        }) {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "NODE_BUSY", "workspace has a pending or needs_doctor operation", true, "run `metafs sys doctor --repair` first") };
        }
        var slock = store.BuildSlotsLock.acquire(env.io, ctx.res_locks_dir) catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "LOCK_FAILED", "failed to acquire build_slots lock", true, "retry") };
        };
        defer slock.release();
        const rdb = ctx.resDb();
        rdb.beginImmediate() catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_TX_FAILED", "failed to begin lease check tx", true, "retry") };
        };
        var tx_ok = false;
        defer if (!tx_ok) rdb.rollback();
        _ = store.reclaimDeadBuildSlots(allocator, rdb) catch {};
        if (store.hasActiveBuildLeases(rdb, ws_token) catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to check active build leases", false, "") };
        }) {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before restoring") };
        }
        rdb.commit() catch {};
        tx_ok = true;
    } else if (store.hasActiveBuildLeases(ctx.resDb(), ws_token) catch false) {
        return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, dry_run, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before restoring") };
    }

    // Dirty worktree gate (tracked + index + untracked non-ephemeral).
    var eph_excl = loadNodeEphemeralExcludes(allocator, &ctx.db, ws.node_id) catch {
        return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, cmd_label, dry_run, "DB_QUERY_FAILED", "failed to load ephemeral excludes", false, "") };
    };
    defer eph_excl.deinit(allocator);
    const clean_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, eph_excl.patterns);
    const cur_sha = git.parseShaHex(ws.cursor_commit_sha) orelse {
        return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, dry_run, "INVALID_STATE", "workspace lacks valid cursor_commit_sha", false, "") };
    };
    const is_clean = git.isWorkTreeCleanAgainst(allocator, env.io, clean_env, &cur_sha) catch {
        return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, dry_run, "GIT_FAILED", "failed to inspect workspace cleanliness", false, "") };
    };

    var pre_snap_sha: ?[40]u8 = null;
    var pre_snap_seq: ?u64 = null;
    if (!is_clean) {
        if (!discard_changes and !snap_first) {
            return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, dry_run, "DIRTY_WORKTREE", "workspace has uncommitted or untracked changes", false, "pass --snap-first to save them or --discard-changes to discard them") };
        }
        if (snap_first) {
            if (dry_run) {
                const pred_seq: u64 = @intCast(@max(@as(i64, 1), ws.next_seq));
                pre_snap_sha = cur_sha;
                pre_snap_seq = pred_seq;
                const hr = git.formatHeadRef(allocator, ws.node_id) catch return .{ .exit_code = .general_error };
                defer allocator.free(hr);
                effects.addSnapshotCreated(allocator, .{
                    .sha = ownStr(allocator, owned_strings, &cur_sha) catch "",
                    .node_id = ownStr(allocator, owned_strings, ws.node_id) catch "",
                    .seq = pred_seq,
                    .kind = .snap,
                    .reason = .snap_first,
                }) catch {};
                effects.addRefWritten(allocator, .{
                    .ref = ownStr(allocator, owned_strings, hr) catch "",
                    .old_sha = null,
                    .new_sha = ownStr(allocator, owned_strings, &cur_sha) catch "",
                }) catch {};
            } else {
                const msg = std.fmt.allocPrint(allocator, "pre-restore snapshot for {s}", .{ws.name}) catch return .{ .exit_code = .general_error };
                defer allocator.free(msg);
                var snap_out = switch (snapWorkspaceLocked(allocator, env, ctx, ws, msg, .snap_first, cmd_label, null, effects, owned_strings, warnings)) {
                    .ok => |s| s,
                    .exit_code => |code| return .{ .exit_code = code },
                };
                defer snap_out.deinit(allocator);
                pre_snap_sha = snap_out.sha;
                pre_snap_seq = snap_out.seq;
            }
        }
    }

    const external_snapshot = !isCommitCoveredByNodeRefs(allocator, env.io, ctx, ws.node_id, ws.base_commit_sha, target_sha, env.environ_map);
    const cursor_ref = git.formatCursorRef(allocator, ws.node_id) catch return .{ .exit_code = .general_error };
    defer allocator.free(cursor_ref);
    const cursor_next_ref = git.formatCursorNextRef(allocator, ws.node_id) catch return .{ .exit_code = .general_error };
    defer allocator.free(cursor_next_ref);

    // Re-verify external target reachability & closure before touching anything.
    if (external_snapshot) {
        const ok_reach = git.verifyCommitReachableAndClosed(allocator, env.io, ctx.repo.git_dir_path, target_sha, env.environ_map) catch false;
        if (!ok_reach) {
            return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, dry_run, "OBJECT_PRUNED", "external target commit is missing, corrupt, or unreachable", false, "pin commits before host git gc") };
        }
    }

    const existing_cursor = git.readRefIfExists(allocator, env.io, ctx.repo.git_dir_path, cursor_ref, env.environ_map) catch null;

    var op_id_owned: ?[]u8 = null;
    var op_transferred = false;
    defer if (!op_transferred) {
        if (op_id_owned) |o| allocator.free(o);
    };
    var op_done = false;
    var step3_committed = false;
    var pinned_direct = false;
    var pinned_next = false;
    defer if (!dry_run and !op_done and op_id_owned != null) {
        const status: store.OpStatus = if (step3_committed or pinned_direct or pinned_next) .needs_doctor else .aborted;
        const msg = if (step3_committed) "restore committed in DB; cursor promotion pending sys doctor --repair" else "restore failed before cursor commit";
        store.finishOp(&ctx.db, op_id_owned.?, status, msg, nowMs(env.io)) catch {};
    };

    if (!dry_run) {
        const oid = store.generateId(allocator, "op", env.io) catch return .{ .exit_code = .general_error };
        op_id_owned = oid;
        const old_sha_s: ?[]const u8 = if (existing_cursor) |*ec| ec[0..] else &git.zero_sha;
        const payload = serializeRestoreOp(allocator, .{
            .cursor_ref = cursor_ref,
            .cursor_next_ref = cursor_next_ref,
            .old_sha = old_sha_s.?,
            .new_sha = &target_sha,
            .external = external_snapshot,
        }) catch |err| switch (err) {
            error.InvariantViolation => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "INTERNAL_INVARIANT_VIOLATION", "restore op payload violated runtime invariant", false, "") },
            else => return .{ .exit_code = .general_error },
        };
        defer allocator.free(payload);

        {
            var slock = store.BuildSlotsLock.acquire(env.io, ctx.res_locks_dir) catch {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "LOCK_FAILED", "failed to acquire build_slots lock", true, "retry") };
            };
            defer slock.release();
            const rdb = ctx.resDb();
            rdb.beginImmediate() catch {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_TX_FAILED", "failed to begin lease check tx", true, "retry") };
            };
            var ltx_ok = false;
            defer if (!ltx_ok) rdb.rollback();
            _ = store.reclaimDeadBuildSlots(allocator, rdb) catch {};
            if (store.hasActiveBuildLeases(rdb, ws_token) catch false) {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit") };
            }
            rdb.commit() catch {};
            ltx_ok = true;
        }
        ctx.db.beginImmediate() catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_TX_FAILED", "failed to begin restore tx", true, "retry") };
        };
        var tx_ok = false;
        defer if (!tx_ok) ctx.db.rollback();
        if (store.hasRecoverableOpForNode(&ctx.db, ws.node_id) catch false) {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "NODE_BUSY", "workspace has a pending or needs_doctor op", true, "run `metafs sys doctor --repair`") };
        }
        store.beginOp(&ctx.db, oid, ctx.repo.repo_id, ws.node_id, .restore, if (external_snapshot) .pin_cursor else .checkout, payload, currentPid(), nowMs(env.io)) catch |err| switch (err) {
            error.PendingOpExists => {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "NODE_BUSY", "another op is pending on this workspace", true, "retry") };
            },
            error.InvalidStateTransition, error.InvariantViolation => {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "INTERNAL_INVARIANT_VIOLATION", "restore op state machine rejected beginOp", false, "") };
            },
            else => {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "JOURNAL_FAILED", "failed to record restore op", true, "retry") };
            },
        };
        ctx.db.commit() catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_COMMIT_FAILED", "failed to commit restore reservation", true, "retry") };
        };
        tx_ok = true;

        // Step 1 (external): pin cursor (when absent) or cursor-next (when cursor exists), then re-verify reachability.
        if (external_snapshot) {
            const ref_written = if (existing_cursor == null) cursor_ref else cursor_next_ref;
            if (existing_cursor == null) {
                git.updateRefCas(allocator, env.io, ctx.repo.git_dir_path, cursor_ref, target_sha, git.zero_sha, env.environ_map) catch {
                    return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, dry_run, "REF_CAS_CONFLICT", "failed to pin cursor ref for external restore", true, "retry") };
                };
                pinned_direct = true;
            } else {
                git.updateRefCas(allocator, env.io, ctx.repo.git_dir_path, cursor_next_ref, target_sha, git.zero_sha, env.environ_map) catch {
                    return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, dry_run, "REF_CAS_CONFLICT", "failed to pin cursor-next ref for external restore", true, "retry or run `metafs sys doctor --repair`") };
                };
                pinned_next = true;
            }
            const post_pin_ok = git.verifyCommitReachableAndClosed(allocator, env.io, ctx.repo.git_dir_path, target_sha, env.environ_map) catch false;
            if (!post_pin_ok) {
                var cas_del_ok = true;
                git.deleteRefCas(allocator, env.io, ctx.repo.git_dir_path, ref_written, target_sha, env.environ_map) catch {
                    cas_del_ok = false;
                };
                if (cas_del_ok) {
                    if (pinned_next) pinned_next = false else pinned_direct = false;
                }
                return .{ .exit_code = json_mod.emitErrorDry(
                    env.stdout,
                    env.stderr,
                    env.json,
                    .git_conflict,
                    cmd_label,
                    dry_run,
                    "OBJECT_PRUNED",
                    if (cas_del_ok) "external target commit vanished after restore pin; rolled back ref" else "external target commit vanished after restore pin and ref rollback failed",
                    false,
                    if (cas_del_ok) "pin commits before host git gc" else "run `metafs sys doctor --repair`",
                ) };
            }
            effects.addRefWritten(allocator, .{
                .ref = ownStr(allocator, owned_strings, ref_written) catch "",
                .old_sha = null,
                .new_sha = ownStr(allocator, owned_strings, &target_sha) catch "",
            }) catch {};
            store.updateOpStep(&ctx.db, oid, if (pinned_next) .cursor_next_pinned else .cursor_pinned_direct, payload, nowMs(env.io)) catch |err| switch (err) {
                error.InvalidStateTransition, error.InvariantViolation => {
                    return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, cmd_label, dry_run, "INTERNAL_INVARIANT_VIOLATION", "restore op state machine rejected cursor pin step", false, "") };
                },
                else => {
                    return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, cmd_label, dry_run, "JOURNAL_FAILED", "failed to update restore op step after pinning ref", true, "run `metafs sys doctor --repair`") };
                },
            };
            if (comptime builtin.is_test) {
                if (test_failpoint == .restore_after_cursor_next_pinned) {
                    test_failpoint = .none;
                    op_done = true;
                    return .{ .exit_code = .general_error };
                }
            }
        }
    } else if (external_snapshot) {
        if (existing_cursor == null) {
            effects.addRefWritten(allocator, .{
                .ref = ownStr(allocator, owned_strings, cursor_ref) catch "",
                .old_sha = null,
                .new_sha = ownStr(allocator, owned_strings, &target_sha) catch "",
            }) catch {};
        } else {
            effects.addRefWritten(allocator, .{
                .ref = ownStr(allocator, owned_strings, cursor_next_ref) catch "",
                .old_sha = null,
                .new_sha = ownStr(allocator, owned_strings, &target_sha) catch "",
            }) catch {};
            effects.addRefWritten(allocator, .{
                .ref = ownStr(allocator, owned_strings, cursor_ref) catch "",
                .old_sha = ownStr(allocator, owned_strings, &existing_cursor.?) catch null,
                .new_sha = ownStr(allocator, owned_strings, &target_sha) catch "",
            }) catch {};
            effects.addRefDeleted(allocator, .{
                .ref = ownStr(allocator, owned_strings, cursor_next_ref) catch "",
                .old_sha = ownStr(allocator, owned_strings, &target_sha) catch "",
            }) catch {};
        }
    } else if (existing_cursor) |ec| {
        effects.addRefDeleted(allocator, .{
            .ref = ownStr(allocator, owned_strings, cursor_ref) catch "",
            .old_sha = ownStr(allocator, owned_strings, &ec) catch "",
        }) catch {};
    }

    // Prepare seeds & ephemeral list for rollbackWorkspace.
    const seeds = store.listSeedEntries(allocator, &ctx.db, ws.node_id) catch return .{ .exit_code = .general_error };
    defer store.freeRecords(store.SeedEntryRecord, allocator, seeds);
    const pols = store.listPolicyEntries(allocator, &ctx.db, ws.node_id) catch return .{ .exit_code = .general_error };
    defer store.freeRecords(store.PolicyEntryRecord, allocator, pols);

    const seed_paths = allocator.alloc([]const u8, seeds.len) catch return .{ .exit_code = .general_error };
    defer allocator.free(seed_paths);
    for (seeds, 0..) |s, i| seed_paths[i] = s.rel_path;

    var eph_list: std.ArrayList([]const u8) = .empty;
    defer eph_list.deinit(allocator);
    for (pols) |p| {
        if (p.policy == .ephemeral) eph_list.append(allocator, p.rel_path) catch return .{ .exit_code = .general_error };
    }

    var scan_res = scanMaxArtifactMtimeNs(allocator, env.io, ws.work_path, eph_list.items);
    defer scan_res.deinit(allocator);
    for (scan_res.warnings.items) |sw| {
        if (allocator.dupe(u8, sw)) |w| warnings.append(allocator, w) catch allocator.free(w) else |_| {}
    }

    var cleanable_eph_list: std.ArrayList([]const u8) = .empty;
    defer cleanable_eph_list.deinit(allocator);
    if (clean_build) {
        const target_tree_files = git.listTreeFiles(allocator, env.io, ctx.repo.git_dir_path, &target_sha, env.environ_map) catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, "GIT_FAILED", "failed to list tracked files in restore target for --clean-build", false, "") };
        };
        defer git.freeStringSlice(allocator, target_tree_files);
        for (eph_list.items) |rel| {
            if (relPathMatchesAnyTreeFile(rel, target_tree_files)) {
                const msg = std.fmt.allocPrint(allocator, "clean-build skipped '{s}' because it contains tracked files in target snapshot", .{rel}) catch continue;
                warnings.append(allocator, msg) catch allocator.free(msg);
                continue;
            }
            cleanable_eph_list.append(allocator, rel) catch return .{ .exit_code = .general_error };
        }
    } else {
        cleanable_eph_list.appendSlice(allocator, eph_list.items) catch return .{ .exit_code = .general_error };
    }

    var effective_artifact_max_mtime_ns = scan_res.max_mtime_ns;
    if (!dry_run and !clean_build) {
        const now_ns: i128 = @intCast(Io.Clock.real.now(env.io).toNanoseconds());
        if (scan_res.max_mtime_ns) |max_ns| {
            if (max_ns > now_ns + 1_000_000_000) {
                const clamp_target_ns = now_ns - 2_000_000_000;
                const clamp_res = clampFutureArtifactMtimes(allocator, env.io, ws.work_path, eph_list.items, now_ns, clamp_target_ns, warnings);
                if (clamp_res.clamped > 0) {
                    const msg = std.fmt.allocPrint(allocator, "clamped {d} future-dated ephemeral artifact(s) to current clock window", .{clamp_res.clamped}) catch null;
                    if (msg) |m| warnings.append(allocator, m) catch allocator.free(m);
                }
                effective_artifact_max_mtime_ns = if (clamp_res.max_remaining_ns) |rem| @max(clamp_target_ns, rem) else clamp_target_ns;
            }
        }
    }

    // Step 2: rollbackWorkspace checkout (never pass ephemeral_excludes; rollback classifies directly).
    const g_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, &.{});
    var rb_report = git.rollbackWorkspace(
        allocator,
        env.io,
        g_env,
        .{
            .target_commit_sha = &target_sha,
            .clean_build = clean_build,
            .clean_ignored = clean_ignored,
            .dry_run = dry_run,
            .artifact_max_mtime_ns = effective_artifact_max_mtime_ns,
        },
        seed_paths,
        cleanable_eph_list.items,
    ) catch |err| switch (err) {
        error.SymlinkEscape => {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, cmd_label, "SYMLINK_ESCAPE", "restore aborted due to symlink replacement inside workspace", false, "inspect workspace symlinks before retrying") };
        },
        else => {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, "GIT_FAILED", "failed to restore workspace", false, "") };
        },
    };
    defer rb_report.deinit(allocator);

    var new_gen = ws.build_generation + 1;
    if (!dry_run) {
        if (clean_build) {
            const canon_ws_root = realPathOwned(allocator, env.io, ctx.repo.ws_root_path) catch {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "REALPATH_FAILED", "failed to resolve ws_root for --clean-build", false, "") };
            };
            defer allocator.free(canon_ws_root);
            for (cleanable_eph_list.items) |rel| {
                const full_rel = std.fmt.allocPrint(allocator, "{s}/work/{s}", .{ ws.node_id, std.mem.trimEnd(u8, rel, "/") }) catch continue;
                defer allocator.free(full_rel);
                cow.removeSubtree(canon_ws_root, full_rel) catch |err| switch (err) {
                    error.NotFound => {},
                    else => {},
                };
            }
        }

        // Step 3: Commit SQLite cursor_commit_sha = B, build_generation += 1, op step = "cursor_committed".
        const now = nowMs(env.io);
        const old_sha_s: ?[]const u8 = if (existing_cursor) |*ec| ec[0..] else &git.zero_sha;
        const step3_payload = serializeRestoreOp(allocator, .{
            .cursor_ref = cursor_ref,
            .cursor_next_ref = cursor_next_ref,
            .old_sha = old_sha_s.?,
            .new_sha = &target_sha,
            .external = external_snapshot,
        }) catch |err| switch (err) {
            error.InvariantViolation => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "INTERNAL_INVARIANT_VIOLATION", "restore cursor_committed payload violated runtime invariant", false, "") },
            else => return .{ .exit_code = .general_error },
        };
        defer allocator.free(step3_payload);

        ctx.db.beginImmediate() catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_TX_FAILED", "failed to commit restore cursor", true, "retry") };
        };
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        store.updateWorkspaceCursor(&ctx.db, ws.node_id, &target_sha, true, now) catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to update cursor_commit_sha", false, "") };
        };
        store.updateOpStep(&ctx.db, op_id_owned.?, .cursor_committed, step3_payload, now) catch |err| switch (err) {
            error.InvalidStateTransition, error.InvariantViolation => {
                return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, cmd_label, dry_run, "INTERNAL_INVARIANT_VIOLATION", "restore op state machine rejected cursor_committed step", false, "") };
            },
            else => {
                return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, cmd_label, dry_run, "JOURNAL_FAILED", "failed to update restore op step to cursor_committed", true, "run `metafs sys doctor --repair`") };
            },
        };
        ctx.db.commit() catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_COMMIT_FAILED", "failed to commit restore tx", true, "retry") };
        };
        committed = true;
        step3_committed = true;
        if (comptime builtin.is_test) {
            if (test_failpoint == .restore_after_cursor_committed) {
                test_failpoint = .none;
                op_done = true;
                return .{ .exit_code = .general_error };
            }
        }
        new_gen = ws.build_generation + 1;

        allocator.free(ws.cursor_commit_sha);
        ws.cursor_commit_sha = allocator.dupe(u8, &target_sha) catch return .{ .exit_code = .general_error };
        ws.build_generation = new_gen;

        // Step 4: CAS promote cursor: A -> B (when cursor existed and differed).
        if (external_snapshot and pinned_next) {
            const old_a = existing_cursor.?;
            if (!std.mem.eql(u8, &old_a, &target_sha)) {
                git.updateRefCas(allocator, env.io, ctx.repo.git_dir_path, cursor_ref, target_sha, old_a, env.environ_map) catch |err| {
                    const msg = std.fmt.allocPrint(allocator, "failed to promote cursor ref ({s}); run sys doctor --repair", .{@errorName(err)}) catch "cursor promotion failed";
                    defer if (!std.mem.eql(u8, msg, "cursor promotion failed")) allocator.free(msg);
                    return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, "REF_CAS_CONFLICT", msg, true, "run `metafs sys doctor --repair`") };
                };
                effects.addRefWritten(allocator, .{
                    .ref = ownStr(allocator, owned_strings, cursor_ref) catch "",
                    .old_sha = ownStr(allocator, owned_strings, &old_a) catch null,
                    .new_sha = ownStr(allocator, owned_strings, &target_sha) catch "",
                }) catch {};
                core.rv.hit(.restore_external_cursor_next_promote);
            }
            // Step 5: CAS delete cursor-next: B.
            if (git.deleteRefCas(allocator, env.io, ctx.repo.git_dir_path, cursor_next_ref, target_sha, env.environ_map)) |_| {
                effects.addRefDeleted(allocator, .{
                    .ref = ownStr(allocator, owned_strings, cursor_next_ref) catch "",
                    .old_sha = ownStr(allocator, owned_strings, &target_sha) catch "",
                }) catch {};
            } else |err| {
                const msg = std.fmt.allocPrint(allocator, "failed to delete cursor-next ref ({s}); run `metafs sys doctor --repair`", .{@errorName(err)}) catch null;
                if (msg) |m| warnings.append(allocator, m) catch allocator.free(m);
                const deg_msg = ownStr(allocator, owned_strings, if (warnings.items.len > 0) warnings.items[warnings.items.len - 1] else "failed to delete cursor-next ref; run `metafs sys doctor --repair`") catch "failed to delete cursor-next ref";
                effects.addDegradation(allocator, .{ .code = "CURSOR_NEXT_CLEANUP_FAILED", .message = deg_msg }) catch {};
            }
        } else if (!external_snapshot) {
            // Internal restore clears redundant cursor and any stale cursor-next.
            if (existing_cursor) |ec| {
                if (git.deleteRefCas(allocator, env.io, ctx.repo.git_dir_path, cursor_ref, ec, env.environ_map)) |_| {
                    effects.addRefDeleted(allocator, .{
                        .ref = ownStr(allocator, owned_strings, cursor_ref) catch "",
                        .old_sha = ownStr(allocator, owned_strings, &ec) catch "",
                    }) catch {};
                } else |err| {
                    const msg = std.fmt.allocPrint(allocator, "failed to delete redundant cursor ref ({s}); run `metafs sys doctor --repair`", .{@errorName(err)}) catch null;
                    if (msg) |m| warnings.append(allocator, m) catch allocator.free(m);
                    const deg_msg = ownStr(allocator, owned_strings, if (warnings.items.len > 0) warnings.items[warnings.items.len - 1] else "failed to delete redundant cursor ref; run `metafs sys doctor --repair`") catch "failed to delete redundant cursor ref";
                    effects.addDegradation(allocator, .{ .code = "CURSOR_CLEANUP_FAILED", .message = deg_msg }) catch {};
                }
            }
            if (git.readRefIfExists(allocator, env.io, ctx.repo.git_dir_path, cursor_next_ref, env.environ_map) catch null) |cn| {
                if (git.deleteRefCas(allocator, env.io, ctx.repo.git_dir_path, cursor_next_ref, cn, env.environ_map)) |_| {
                    effects.addRefDeleted(allocator, .{
                        .ref = ownStr(allocator, owned_strings, cursor_next_ref) catch "",
                        .old_sha = ownStr(allocator, owned_strings, &cn) catch "",
                    }) catch {};
                } else |err| {
                    const msg = std.fmt.allocPrint(allocator, "failed to delete stale cursor-next ref ({s}); run `metafs sys doctor --repair`", .{@errorName(err)}) catch null;
                    if (msg) |m| warnings.append(allocator, m) catch allocator.free(m);
                    const deg_msg = ownStr(allocator, owned_strings, if (warnings.items.len > 0) warnings.items[warnings.items.len - 1] else "failed to delete stale cursor-next ref; run `metafs sys doctor --repair`") catch "failed to delete stale cursor-next ref";
                    effects.addDegradation(allocator, .{ .code = "CURSOR_NEXT_CLEANUP_FAILED", .message = deg_msg }) catch {};
                }
            }
        }

        // Step 6: finishOp committed.
        store.finishOp(&ctx.db, op_id_owned.?, .committed, null, nowMs(env.io)) catch {};
        op_done = true;
        if (!external_snapshot) {
            core.rv.hit(.restore_internal);
        } else if (pinned_direct) {
            core.rv.hit(.restore_external_direct_cursor);
        }
        op_id_out.* = op_id_owned;
        op_transferred = true;

        const ro_opt = refreshRoGitDirLocked(allocator, env.io, ctx, ws, env.environ_map, effects, owned_strings, warnings);
        if (ro_opt) |ro| allocator.free(ro);
    } else {
        const node_dir = Dir.path.dirname(ws.work_path) orelse ctx.repo.ws_root_path;
        const ro_pred = Dir.path.join(allocator, &.{ node_dir, "ro-gitdir" }) catch "";
        if (ro_pred.len > 0) {
            effects.addRuntimePath(allocator, ownStr(allocator, owned_strings, ro_pred) catch "") catch {};
            effects.addFacet(allocator, .runtime) catch {};
            allocator.free(ro_pred);
        }
    }

    effects.addWorkspaceMutated(allocator, .{
        .node_id = ownStr(allocator, owned_strings, ws.node_id) catch "",
        .name = ownStr(allocator, owned_strings, ws.name) catch "",
        .action = .restored,
    }) catch {};
    effects.addFacet(allocator, .versioned) catch {};
    if (clean_ignored) effects.addFacet(allocator, .local_ignored) catch {};
    if (clean_build) effects.addFacet(allocator, .ephemeral) catch {};
    if (external_snapshot or existing_cursor != null) effects.addFacet(allocator, .git_refs) catch {};

    const nid_dup = allocator.dupe(u8, ws.node_id) catch return .{ .exit_code = .general_error };
    errdefer allocator.free(nid_dup);
    const name_dup = allocator.dupe(u8, ws.name) catch return .{ .exit_code = .general_error };
    return .{ .ok = .{
        .node_id = nid_dup,
        .name = name_dup,
        .target_commit_sha = rb_report.target_commit_sha,
        .external_snapshot = external_snapshot,
        .build_generation = new_gen,
        .pre_snap_sha = pre_snap_sha,
        .pre_snap_seq = pre_snap_seq,
        .tracked_restored = rb_report.tracked_restored,
        .tracked_deleted = rb_report.tracked_deleted,
        .seeds_preserved = rb_report.seeds_preserved,
        .local_ignored_preserved = rb_report.post_clone_ignored_preserved,
        .local_ignored_deleted = rb_report.post_clone_ignored_deleted,
        .ephemeral_preserved = rb_report.ephemeral_preserved,
        .ephemeral_deleted = rb_report.ephemeral_deleted,
        .untracked_deleted = rb_report.untracked_deleted,
        .bumped_mtime_ns = rb_report.bumped_mtime_ns,
    } };
}

pub fn cmdRestore(env: ExecEnv, args: args_mod.RestoreArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "restore";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var ws = switch (resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, args.ws)) {
        .ok => |w| w,
        .exit_code => |code| return code,
    };
    defer ws.deinit(a);

    var snap_res = switch (resolveSnapshotTargetOrErr(a, env, &ctx, t_cmd, args.snapshot)) {
        .ok => |s| s,
        .exit_code => |code| return code,
    };
    defer snap_res.deinit(a);

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer freeOwnedStrs(a, &owned_strs);
    var warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (warnings.items) |w| a.free(w);
        warnings.deinit(a);
    }
    var op_id_owned: ?[]u8 = null;
    defer if (op_id_owned) |o| a.free(o);

    var out = switch (restoreWorkspaceInternal(
        a,
        env,
        &ctx,
        &ws,
        snap_res.sha,
        args.discard_changes,
        args.snap_first,
        args.clean_ignored,
        args.clean_build,
        t_cmd,
        env.dry_run,
        &op_id_owned,
        &effects,
        &owned_strs,
        &warnings,
    )) {
        .ok => |r| r,
        .exit_code => |code| return code,
    };
    defer out.deinit(a);

    const pre_sha_s: ?[]const u8 = if (out.pre_snap_sha) |*s| s[0..] else null;
    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id_owned, env.dry_run, .{
            .node_id = out.node_id,
            .name = out.name,
            .target_commit_sha = out.target_commit_sha[0..],
            .external_snapshot = out.external_snapshot,
            .build_generation = out.build_generation,
            .pre_snap_sha = pre_sha_s,
            .pre_snap_seq = out.pre_snap_seq,
            .tracked_restored = out.tracked_restored,
            .tracked_deleted = out.tracked_deleted,
            .seeds_preserved = out.seeds_preserved,
            .local_ignored_preserved = out.local_ignored_preserved,
            .local_ignored_deleted = out.local_ignored_deleted,
            .ephemeral_preserved = out.ephemeral_preserved,
            .ephemeral_deleted = out.ephemeral_deleted,
            .untracked_deleted = out.untracked_deleted,
            .bumped_mtime_ns = out.bumped_mtime_ns,
        }, effects.build(), warnings.items);
    }
    env.stdout.print("restore {s} -> {s} (external={}, dry_run={}, gen={d}, restored={d}, deleted={d})\n", .{
        out.name, out.target_commit_sha[0..12], out.external_snapshot, env.dry_run, out.build_generation, out.tracked_restored, out.untracked_deleted,
    }) catch return .general_error;
    for (warnings.items) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: export (live `<ws>` OR immutable `<snapshot>`)
// ---------------------------------------------------------------------------

pub fn cmdExport(env: ExecEnv, args: args_mod.ExportArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "export";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const parsed_target_raw = core.parseTarget(args.target) catch |err| switch (err) {
        error.InvalidSelector => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_SELECTOR", "invalid export target selector", false, ""),
        error.InvalidPath => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_PATH", "invalid export target path", false, ""),
        else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_REF", "invalid export target reference", false, ""),
    };
    const parsed_target = resolveParsedTargetPreferWs(a, &ctx, args.target, parsed_target_raw) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to resolve export target workspace", false, "");
    };

    const norm_branch_ref = if (std.mem.startsWith(u8, args.branch, "refs/heads/"))
        a.dupe(u8, args.branch) catch return .general_error
    else
        std.fmt.allocPrint(a, "refs/heads/{s}", .{args.branch}) catch return .general_error;
    defer a.free(norm_branch_ref);

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer freeOwnedStrs(a, &owned_strs);

    const existing_branch_sha = git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, norm_branch_ref, env.environ_map) catch null;

    switch (parsed_target) {
        .snapshot => |sref| {
            // Immutable snapshot export: ZERO NodeLock, ZERO workspace mutation!
            var sr = switch (resolveParsedSnapshotOrErr(a, env, &ctx, t_cmd, sref)) {
                .ok => |s| s,
                .exit_code => |code| return code,
            };
            defer sr.deinit(a);
            const eff_onto: core.ExportOnto = args.onto orelse .head;
            const host_head = git.readHeadSha(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, env.environ_map) catch {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to read host git HEAD", false, "");
            };
            var meta = git.readCommitTrailers(a, env.io, ctx.repo.git_dir_path, sr.sha, env.environ_map) catch {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to inspect snapshot commit trailers", false, "");
            };
            defer meta.deinit(a);

            var src_ws_opt: ?store.WorkspaceRecord = null;
            defer if (src_ws_opt) |*w| w.deinit(a);
            if (sr.source_node_id) |sid| {
                src_ws_opt = store.getWorkspaceById(a, &ctx.db, sid) catch {
                    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to query snapshot source workspace", false, "");
                };
            }

            var resolved_base_sha: [40]u8 = git.zero_sha;
            var pub_base: [40]u8 = host_head orelse git.zero_sha;
            if (eff_onto == .base) {
                const base_cand_opt: ?[40]u8 = if (src_ws_opt) |*sw|
                    git.parseShaHex(sw.base_commit_sha)
                else
                    meta.origin_sha;
                const base_cand = base_cand_opt orelse {
                    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "MISSING_BASE", "cannot determine base commit for snapshot export", false, "use --onto head or export from live workspace");
                };
                if (std.mem.eql(u8, &base_cand, &sr.sha)) {
                    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "MISSING_BASE", "snapshot cannot use itself as --onto base parent", false, "use --onto head or export from live workspace");
                }
                _ = git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, base_cand, env.environ_map) catch {
                    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "MISSING_BASE", "resolved base commit does not exist in repository", false, "use --onto head or export from live workspace");
                };
                resolved_base_sha = base_cand;
            } else {
                const known_pub_opt: ?[40]u8 = blk: {
                    if (src_ws_opt) |*sw| {
                        if (sw.public_base_sha) |pbs| {
                            break :blk git.parseShaHex(pbs) orelse return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "invalid public_base_sha on source workspace", false, "");
                        }
                    }
                    if (meta.has_metafs_node_trailer) {
                        break :blk walkNonPrivateOriginSha(a, env.io, ctx.repo.git_dir_path, &meta, env.environ_map).public_base_sha;
                    }
                    break :blk null;
                };
                if (known_pub_opt) |kp| {
                    _ = git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, kp, env.environ_map) catch {
                        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "OBJECT_PRUNED", "source public_base_sha is missing or unreachable", false, "pin commits before host git gc");
                    };
                    pub_base = kp;
                }
            }

            if (env.dry_run) {
                effects.addRefWritten(a, .{
                    .ref = ownStr(a, &owned_strs, norm_branch_ref) catch "",
                    .old_sha = if (existing_branch_sha) |ebs| (ownStr(a, &owned_strs, &ebs) catch null) else null,
                    .new_sha = ownStr(a, &owned_strs, &sr.sha) catch "",
                }) catch {};
                effects.addFacet(a, .git_refs) catch {};
                if (env.json) {
                    return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                        .source_kind = "snapshot",
                        .node_id = sr.source_node_id,
                        .source_commit_sha = sr.sha[0..],
                        .branch_ref = norm_branch_ref,
                        .onto = eff_onto.asString(),
                        .commit_sha = @as(?[]const u8, null),
                        .tree_sha = @as(?[]const u8, null),
                        .parent_sha = @as(?[]const u8, null),
                        .flattened_fork = false,
                        .includes_host_dirty = false,
                        .overwrote_ref = existing_branch_sha != null and args.overwrite_ref,
                    }, effects.build(), &.{});
                }
                env.stdout.print("dry-run export snapshot {s} -> {s}\n", .{ sr.sha[0..12], norm_branch_ref }) catch return .general_error;
                return .ok;
            }

            const op_id = store.generateId(a, "op", env.io) catch {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "failed to generate op id", false, "");
            };
            defer a.free(op_id);
            const payload = serializeExportSnapshot(a, .{ .git_ref = norm_branch_ref, .proposed_sha = &sr.sha, .message = args.message }) catch |err| switch (err) {
                error.InvariantViolation => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "INTERNAL_INVARIANT_VIOLATION", "export snapshot payload violated runtime invariant", false, ""),
                else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "failed to serialize export op payload", false, ""),
            };
            defer a.free(payload);
            store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, null, .@"export", .export_snapshot, payload, currentPid(), nowMs(env.io)) catch |err| switch (err) {
                error.PendingOpExists => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "NODE_BUSY", "another export op is pending", true, "retry"),
                else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "JOURNAL_FAILED", "failed to record snapshot export op", true, "retry"),
            };
            var op_done = false;
            defer if (!op_done) store.finishOp(&ctx.db, op_id, .aborted, "export failed", nowMs(env.io)) catch {};

            const g_env: git.GitEnv = .{
                .git_dir = ctx.repo.git_dir_path,
                .work_tree = ctx.repo.host_root_path,
                .index_file = "",
                .base_environ = env.environ_map,
            };
            var res = git.exportBranch(a, env.io, g_env, .{
                .onto = eff_onto,
                .branch = args.branch,
                .message = args.message,
                .overwrite_ref = args.overwrite_ref,
                .allow_branch_namespace = args.allow_branch_namespace,
                .source_commit_sha = sr.sha,
            }, 1, pub_base, resolved_base_sha) catch |err| {
                return emitExportError(env, t_cmd, err);
            };
            defer res.deinit(a);
            store.finishOp(&ctx.db, op_id, .committed, null, nowMs(env.io)) catch {};
            op_done = true;
            core.rv.hit(.export_snapshot);

            effects.addRefWritten(a, .{
                .ref = ownStr(a, &owned_strs, res.branch_ref) catch "",
                .old_sha = if (res.previous_sha) |ps| (ownStr(a, &owned_strs, &ps) catch null) else null,
                .new_sha = ownStr(a, &owned_strs, &res.commit_sha) catch "",
            }) catch {};
            effects.addFacet(a, .git_refs) catch {};

            if (env.json) {
                return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id, false, .{
                    .source_kind = "snapshot",
                    .node_id = sr.source_node_id,
                    .source_commit_sha = sr.sha[0..],
                    .branch_ref = res.branch_ref,
                    .onto = eff_onto.asString(),
                    .commit_sha = res.commit_sha[0..],
                    .tree_sha = res.tree_sha[0..],
                    .parent_sha = res.parent_sha[0..],
                    .flattened_fork = res.flattened_fork,
                    .includes_host_dirty = false,
                    .overwrote_ref = res.previous_sha != null,
                }, effects.build(), &.{});
            }
            env.stdout.print("exported snapshot {s} -> {s} ({s})\n", .{ sr.sha[0..12], res.branch_ref, res.commit_sha[0..] }) catch return .general_error;
            return .ok;
        },
        .tree => |tref| {
            var resolved = switch (resolveParsedTreeOrErr(a, env, &ctx, t_cmd, tref, false)) {
                .ok => |r| r,
                .exit_code => |code| return code,
            };
            defer resolved.deinit(a);
            if (resolved == .host) {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_NAME", "cannot export live host tree directly; use a workspace or host@<rev>", false, "");
            }
            var ws = resolved.workspace;
            var nlock_opt: ?store.NodeLock = null;
            defer if (nlock_opt) |*l| l.release();
            if (!env.dry_run) {
                nlock_opt = store.NodeLock.acquire(env.io, ctx.locks_dir, ws.node_id) catch {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire node lock", true, "retry");
                };
                const reloaded = (store.getWorkspaceById(a, &ctx.db, ws.node_id) catch return .general_error) orelse {
                    return emitDeletedHintOrNotFound(a, env, &ctx, t_cmd, "TARGET_NOT_FOUND", ws.name, false);
                };
                ws.deinit(a);
                ws = reloaded;
                hydrateWs(a, ctx.repo_store, &ws);
                resolved = .{ .workspace = ws };
            }
            if (ws.state != .ready) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "export requires a ready workspace", false, "");
            }

            const is_private_origin = (ws.origin_kind == .snapshot or ws.origin_kind == .pin) and
                (ws.public_base_sha == null or !std.mem.eql(u8, ws.public_base_sha.?, ws.base_commit_sha));
            if (is_private_origin and ws.public_base_sha == null) {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "MISSING_BASE", "workspace derived from a private snapshot has no known public_base_sha", false, "export cannot use a private MetaFS commit as parent");
            }
            const is_forked = ws.origin_kind == .workspace or is_private_origin;
            if (ws.host_dirty_state != .clean and args.onto == null) {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "DIRTY_HOST_ONTO_REQUIRED", "workspace was created from a dirty host; pass --onto head or --onto base explicitly", false, "");
            }
            if (is_forked and args.onto == .base) {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "FORK_ONTO_BASE_FORBIDDEN", "forked workspaces must flatten onto public_base_sha; --onto base is forbidden", false, "pass --onto head");
            }

            const eff_onto: core.ExportOnto = args.onto orelse .head;
            const includes_host_dirty = ws.host_dirty_state != .clean and (is_forked or eff_onto == .head);
            const public_base_sha: [40]u8 = if (ws.public_base_sha) |s|
                (git.parseShaHex(s) orelse return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "invalid public_base_sha", false, ""))
            else
                git.zero_sha;
            const base_commit_sha: [40]u8 = git.parseShaHex(ws.base_commit_sha) orelse {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "MISSING_BASE", "workspace lacks valid base_commit_sha", false, "");
            };

            if (env.dry_run) {
                effects.addRefWritten(a, .{
                    .ref = ownStr(a, &owned_strs, norm_branch_ref) catch "",
                    .old_sha = if (existing_branch_sha) |ebs| (ownStr(a, &owned_strs, &ebs) catch null) else null,
                    .new_sha = ownStr(a, &owned_strs, ws.cursor_commit_sha) catch "",
                }) catch {};
                effects.addWorkspaceMutated(a, .{
                    .node_id = ownStr(a, &owned_strs, ws.node_id) catch "",
                    .name = ownStr(a, &owned_strs, ws.name) catch "",
                    .action = .exported,
                }) catch {};
                effects.addFacet(a, .git_refs) catch {};
                if (env.json) {
                    return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                        .source_kind = "workspace",
                        .node_id = ws.node_id,
                        .source_commit_sha = ws.cursor_commit_sha,
                        .branch_ref = norm_branch_ref,
                        .onto = eff_onto.asString(),
                        .commit_sha = @as(?[]const u8, null),
                        .tree_sha = @as(?[]const u8, null),
                        .parent_sha = @as(?[]const u8, null),
                        .flattened_fork = is_forked,
                        .includes_host_dirty = includes_host_dirty,
                        .overwrote_ref = existing_branch_sha != null and args.overwrite_ref,
                    }, effects.build(), &.{});
                }
                env.stdout.print("dry-run export {s} -> {s} (onto={s}, flattened_fork={})\n", .{ ws.name, norm_branch_ref, eff_onto.asString(), is_forked }) catch return .general_error;
                return .ok;
            }

            if (store.hasRecoverableOpForNode(&ctx.db, ws.node_id) catch return .general_error) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "workspace has a pending or needs_doctor op", true, "run `metafs sys doctor --repair`");
            }
            const op_id = store.generateId(a, "op", env.io) catch return .general_error;
            defer a.free(op_id);
            const payload = serializeExportBranch(a, .{
                .git_ref = norm_branch_ref,
                .expected_old_sha = ws.last_export_sha orelse &git.zero_sha,
                .message = args.message,
            }) catch |err| switch (err) {
                error.InvariantViolation => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_INVARIANT_VIOLATION", "export branch payload violated runtime invariant", false, ""),
                else => return .general_error,
            };
            defer a.free(payload);
            store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, ws.node_id, .@"export", .export_branch, payload, currentPid(), nowMs(env.io)) catch |err| switch (err) {
                error.PendingOpExists => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "another op is pending on this workspace", true, "retry"),
                else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to record export op", true, "retry"),
            };
            var op_done = false;
            var ref_published = false;
            defer if (!op_done) {
                store.finishOp(&ctx.db, op_id, if (ref_published) .needs_doctor else .aborted, if (ref_published) "export ref published but DB finalize failed" else "export failed", nowMs(env.io)) catch {};
            };

            var eph = loadNodeEphemeralExcludes(a, &ctx.db, ws.node_id) catch return .general_error;
            defer eph.deinit(a);
            const g_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, eph.patterns);
            var res = git.exportBranch(a, env.io, g_env, .{
                .onto = eff_onto,
                .branch = args.branch,
                .message = args.message,
                .overwrite_ref = args.overwrite_ref,
                .allow_branch_namespace = args.allow_branch_namespace,
                .expected_last_export_sha = ws.last_export_sha,
            }, if (is_forked) 2 else 1, public_base_sha, base_commit_sha) catch |err| {
                return emitExportError(env, t_cmd, err);
            };
            defer res.deinit(a);
            ref_published = true;

            const now = nowMs(env.io);
            store.updateWorkspaceExport(&ctx.db, ws.node_id, res.branch_ref, &res.commit_sha, &res.tree_sha, now) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to update export metadata", false, "");
            };
            store.finishOp(&ctx.db, op_id, .committed, null, now) catch {};
            op_done = true;
            core.rv.hit(.export_workspace);

            effects.addRefWritten(a, .{
                .ref = ownStr(a, &owned_strs, res.branch_ref) catch "",
                .old_sha = if (res.previous_sha) |ps| (ownStr(a, &owned_strs, &ps) catch null) else null,
                .new_sha = ownStr(a, &owned_strs, &res.commit_sha) catch "",
            }) catch {};
            effects.addWorkspaceMutated(a, .{
                .node_id = ownStr(a, &owned_strs, ws.node_id) catch "",
                .name = ownStr(a, &owned_strs, ws.name) catch "",
                .action = .exported,
            }) catch {};
            effects.addFacet(a, .git_refs) catch {};

            if (env.json) {
                return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id, false, .{
                    .source_kind = "workspace",
                    .node_id = ws.node_id,
                    .source_commit_sha = ws.cursor_commit_sha,
                    .branch_ref = res.branch_ref,
                    .onto = eff_onto.asString(),
                    .commit_sha = res.commit_sha[0..],
                    .tree_sha = res.tree_sha[0..],
                    .parent_sha = res.parent_sha[0..],
                    .flattened_fork = res.flattened_fork,
                    .includes_host_dirty = includes_host_dirty,
                    .overwrote_ref = res.previous_sha != null,
                }, effects.build(), &.{});
            }
            env.stdout.print("exported {s} -> {s} ({s}) [flattened_fork={}, includes_host_dirty={}]\n", .{
                ws.name, res.branch_ref, res.commit_sha[0..], res.flattened_fork, includes_host_dirty,
            }) catch return .general_error;
            return .ok;
        },
    }
}

fn emitExportError(env: ExecEnv, t_cmd: []const u8, err: anyerror) core.ExitCode {
    return switch (err) {
        error.ForkOntoBaseForbidden => json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "FORK_ONTO_BASE_FORBIDDEN", "forked workspaces must flatten onto public_base_sha", false, "pass --onto head"),
        error.InvalidExportNamespace => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "INVALID_EXPORT_NAMESPACE", "export branch must be under refs/heads/metafs/*", false, "use metafs/<task> or pass --allow-branch-namespace"),
        error.SymbolicRefForbidden => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "SYMBOLIC_REF_FORBIDDEN", "target ref is a symbolic ref and cannot be overwritten", false, "choose a regular branch name"),
        error.CannotOverwriteCheckedOutBranch => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "CHECKED_OUT_BRANCH_CONFLICT", "target branch is checked out in a linked git worktree", false, "choose a different branch name"),
        error.CannotOverwriteHostHead => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "CANNOT_OVERWRITE_HOST_HEAD", "cannot export onto the host repository's checked-out branch", false, "choose a different branch name"),
        error.RefNotFastForward => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "REF_NOT_FAST_FORWARD", "target branch already exists with divergent history", false, "choose a new branch name or pass --overwrite-ref"),
        error.CasMismatch => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "REF_CAS_CONFLICT", "target branch moved concurrently during export", true, "retry or pass --overwrite-ref"),
        error.InvalidRef => json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_REF", "invalid branch ref name", false, ""),
        error.NoHostHead => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "NO_HOST_HEAD", "repository has no HEAD commit", false, "create an initial commit first"),
        else => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to export branch", false, ""),
    };
}

// ---------------------------------------------------------------------------
// Command: rm (O(1) single-lock deletion -> absent + deleted_workspaces audit)
// ---------------------------------------------------------------------------

pub fn cmdRm(env: ExecEnv, args: args_mod.RmArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "rm";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var ws = switch (resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, args.ws)) {
        .ok => |w| w,
        .exit_code => |code| return code,
    };
    defer ws.deinit(a);

    var nlock_opt: ?store.NodeLock = null;
    defer if (nlock_opt) |*l| l.release();
    if (!env.dry_run) {
        nlock_opt = store.NodeLock.acquire(env.io, ctx.locks_dir, ws.node_id) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "LOCK_FAILED", "failed to lock workspace", true, "retry");
        };
        const reloaded = (store.getWorkspaceById(a, &ctx.db, ws.node_id) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to reload workspace", false, "");
        }) orelse {
            return emitDeletedHintOrNotFound(a, env, &ctx, t_cmd, "TARGET_NOT_FOUND", ws.name, false);
        };
        ws.deinit(a);
        ws = reloaded;
        hydrateWs(a, ctx.repo_store, &ws);
    }

    const ws_token: []const u8 = ws.host_alloc_token orelse ws.node_id;

    if (env.dry_run) {
        if (store.hasActiveBuildLeases(ctx.resDb(), ws_token) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to check active build slot leases", false, "");
        }) {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before removing");
        }
    }

    var discarded_unexported = false;
    if (ws.state == .ready or ws.state == .corrupted) {
        const export_fresh = computeWorkspaceExportFresh(a, env.io, &ctx, &ws, env.environ_map) catch |err| blk: {
            if (isDbQueryError(err)) {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to query metadata while checking unexported changes", false, "");
            }
            if (args.discard_unexported) break :blk false;
            return emitExportFreshProbeError(env, t_cmd, err);
        };
        if (!export_fresh) {
            if (!args.discard_unexported) {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "UNEXPORTED_CHANGES", "workspace has unexported changes", false, "export with `metafs export` or pass --discard-unexported");
            }
            discarded_unexported = true;
        }
    }

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer freeOwnedStrs(a, &owned_strs);

    const ref_prefix = std.fmt.allocPrint(a, "refs/metafs/nodes/{s}/", .{ws.node_id}) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "out of memory", false, "");
    };
    defer a.free(ref_prefix);

    if (env.dry_run) {
        const refs_opt: ?[]git.RefEntry = git.listMetafsRefs(a, env.io, ctx.repo.git_dir_path, ref_prefix, env.environ_map) catch null;
        defer if (refs_opt) |rs| git.freeRefEntries(a, rs);
        const refs: []const git.RefEntry = refs_opt orelse &.{};
        for (refs) |r| {
            effects.addRefDeleted(a, .{
                .ref = ownStr(a, &owned_strs, r.name) catch "",
                .old_sha = ownStr(a, &owned_strs, &r.sha) catch "",
            }) catch {};
        }
        effects.addWorkspaceMutated(a, .{
            .node_id = ownStr(a, &owned_strs, ws.node_id) catch "",
            .name = ownStr(a, &owned_strs, ws.name) catch "",
            .action = .deleted,
        }) catch {};
        effects.addFacet(a, .versioned) catch {};
        effects.addFacet(a, .runtime) catch {};
        effects.addFacet(a, .git_refs) catch {};
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                .node_id = ws.node_id,
                .name = ws.name,
                .state = "absent",
                .discarded_unexported = discarded_unexported,
                .slot_released = ws.slot,
                .refs_deleted_count = refs.len,
                .deleted_at_ms = @as(?i64, null),
            }, effects.build(), &.{});
        }
        env.stdout.print("dry-run rm {s} ({s}) [refs_deleted={d}]\n", .{ ws.name, ws.node_id, refs.len }) catch return .general_error;
        return .ok;
    }

    const start_state = ws.state;
    const op_id = store.generateId(a, "op", env.io) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "failed to generate op id", false, "");
    };
    defer a.free(op_id);
    const rm_payload = serializeRmDeleting(a, .{ .discard_unexported = discarded_unexported, .host_alloc_token = ws.host_alloc_token }) catch |err| switch (err) {
        error.InvariantViolation => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "INTERNAL_INVARIANT_VIOLATION", "rm op payload violated runtime invariant", false, ""),
        else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "failed to serialize rm op payload", false, ""),
    };
    defer a.free(rm_payload);

    // Pre-check zero live build leases on host resource ledger (never dual-tx!).
    {
        var slock = store.BuildSlotsLock.acquire(env.io, ctx.res_locks_dir) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "LOCK_FAILED", "failed to acquire build_slots lock", true, "retry");
        };
        defer slock.release();
        const rdb = ctx.resDb();
        rdb.beginImmediate() catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_TX_FAILED", "failed to begin lease check tx", true, "retry");
        };
        var ltx_ok = false;
        defer if (!ltx_ok) rdb.rollback();
        _ = store.reclaimDeadBuildSlots(a, rdb) catch {};
        if (store.hasActiveBuildLeases(rdb, ws_token) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to check active build slot leases", false, "");
        }) {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before removing");
        }
        rdb.commit() catch {};
        ltx_ok = true;
    }

    // Step 1 (`state.db` tx): mark deleting + record pending rm op with opaque host_alloc_token.
    {
        const now = nowMs(env.io);
        ctx.db.beginImmediate() catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_TX_FAILED", "failed to begin rm transaction", true, "retry");
        };
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        if (store.hasRecoverableOpForNode(&ctx.db, ws.node_id) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to check recoverable ops", false, "");
        }) {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "NODE_BUSY", "workspace has a pending or needs_doctor operation", true, "run `metafs sys doctor --repair` first");
        }
        store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, ws.node_id, .rm, .deleting, rm_payload, currentPid(), now) catch |err| switch (err) {
            error.PendingOpExists => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "NODE_BUSY", "another op is pending on this workspace", true, "retry"),
            else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "JOURNAL_FAILED", "failed to record rm op", true, "retry"),
        };
        if (start_state != .deleting) {
            store.transitionWorkspaceState(&ctx.db, ws.node_id, start_state, .deleting, now) catch {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "INVALID_STATE", "workspace state does not permit deletion", false, "run `metafs sys doctor --repair`");
            };
        }
        ctx.db.commit() catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_COMMIT_FAILED", "failed to commit rm reservation", true, "retry");
        };
        committed = true;
        if (start_state == .ready) {
            store.ledger_trace.emitRepoPlaneEvent(a, .RmStep1_Begin, ctx.repo.repo_id, ws.node_id, ws.host_alloc_token, &ctx.db, ctx.resDb());
        }
    }
    if (comptime builtin.is_test) {
        if (test_failpoint == .rm_after_deleting_committed) {
            test_failpoint = .none;
            return .general_error;
        }
    }

    // Step 2 (`resources.db` tx under HostResourceLock): re-verify zero live leases & release host allocations.
    {
        var hlock = store.HostResourceLock.acquire(env.io, ctx.res_locks_dir) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire host resource lock", true, "run `metafs sys doctor --repair`");
        };
        defer hlock.release();
        var slock = store.BuildSlotsLock.acquire(env.io, ctx.res_locks_dir) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire build_slots lock", true, "run `metafs sys doctor --repair`");
        };
        defer slock.release();
        const rdb = ctx.resDb();
        rdb.beginImmediate() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin host release tx", true, "run `metafs sys doctor --repair`");
        };
        var r_committed = false;
        defer if (!r_committed) rdb.rollback();
        _ = store.reclaimDeadBuildSlots(a, rdb) catch {};
        if (store.hasActiveBuildLeases(rdb, ws_token) catch false) {
            store.transitionWorkspaceState(&ctx.db, ws.node_id, .deleting, .corrupted, nowMs(env.io)) catch {};
            store.finishOp(&ctx.db, op_id, .needs_doctor, "live build lease detected during rm step 2", nowMs(env.io)) catch {};
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for builds and run `metafs sys doctor --repair`");
        }
        if (ws.host_alloc_token) |tok| {
            _ = store.releaseAllHostAllocations(rdb, tok) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to release host allocations", true, "run `metafs sys doctor --repair`");
            };
        }
        rdb.commit() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit host release", true, "run `metafs sys doctor --repair`");
        };
        r_committed = true;
        if (start_state == .ready) {
            store.ledger_trace.emitRepoPlaneEvent(a, .RmStep2_ReleaseHost, ctx.repo.repo_id, ws.node_id, ws.host_alloc_token, &ctx.db, rdb);
        }
    }

    // Remove directories (`work/`, `ephemeral/<id>/`, `runtime/<id>/`, `index`, `ro-gitdir/`, `nodes/<id>/`).
    removeWorkspaceDirs(a, env.io, &ctx, ws.node_id, &effects, &owned_strs) catch {
        store.transitionWorkspaceState(&ctx.db, ws.node_id, .deleting, .corrupted, nowMs(env.io)) catch {};
        store.finishOp(&ctx.db, op_id, .needs_doctor, "failed to remove workspace directories", nowMs(env.io)) catch {};
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REMOVE_FAILED", "failed to safely delete workspace directories", true, "run `metafs sys doctor --repair`");
    };

    // Atomically delete ALL private refs (`base`, `head`, `branch/*`, `cursor`, `cursor-next`).
    const deleted_refs = git.deleteNodeRefsAtomic(a, env.io, ctx.repo.git_dir_path, ws.node_id, env.environ_map) catch {
        store.transitionWorkspaceState(&ctx.db, ws.node_id, .deleting, .corrupted, nowMs(env.io)) catch {};
        store.finishOp(&ctx.db, op_id, .needs_doctor, "failed to atomically delete node git refs", nowMs(env.io)) catch {};
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to delete workspace refs", true, "run `metafs sys doctor --repair`");
    };
    defer git.freeRefEntries(a, deleted_refs);

    for (deleted_refs) |r| {
        effects.addRefDeleted(a, .{
            .ref = ownStr(a, &owned_strs, r.name) catch "",
            .old_sha = ownStr(a, &owned_strs, &r.sha) catch "",
        }) catch {};
    }

    const deleted_at = nowMs(env.io);
    {
        ctx.db.beginImmediate() catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_TX_FAILED", "failed to begin deletion completion transaction", true, "run `metafs sys doctor --repair`");
        };
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        store.completeWorkspaceDeletion(&ctx.db, .{
            .node_id = ws.node_id,
            .repo_id = ctx.repo.repo_id,
            .name = ws.name,
            .origin_commit_sha = ws.origin_commit_sha,
            .origin_kind = ws.origin_kind,
            .origin_source_node_id = ws.origin_source_node_id,
            .origin_source_name = ws.origin_source_name,
            .base_commit_sha = ws.base_commit_sha,
            .last_cursor_commit_sha = if (ws.cursor_commit_sha.len > 0) ws.cursor_commit_sha else null,
            .last_export_ref = ws.last_export_ref,
            .last_export_sha = ws.last_export_sha,
            .born_dirty = ws.born_dirty,
            .discarded_unexported = discarded_unexported,
            .slot_released = ws.slot,
            .created_at_ms = ws.created_at_ms,
            .deleted_at_ms = deleted_at,
            .deleted_by_op_id = op_id,
        }) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to complete workspace deletion", false, "");
        };
        _ = store.releaseProjectAllocationsForNode(&ctx.db, ws.node_id) catch {};
        store.finishOp(&ctx.db, op_id, .committed, null, deleted_at) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "JOURNAL_FAILED", "failed to finalize rm op", false, "run `metafs sys doctor --repair`");
        };
        ctx.db.commit() catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_COMMIT_FAILED", "failed to commit deletion completion", true, "run `metafs sys doctor --repair`");
        };
        committed = true;
        if (start_state == .ready) {
            store.ledger_trace.emitRepoPlaneEvent(a, .RmStep3_Commit, ctx.repo.repo_id, ws.node_id, ws.host_alloc_token, &ctx.db, ctx.resDb());
        }
    }
    core.rv.hit(.rm_complete_o1);

    effects.addWorkspaceMutated(a, .{
        .node_id = ownStr(a, &owned_strs, ws.node_id) catch "",
        .name = ownStr(a, &owned_strs, ws.name) catch "",
        .action = .deleted,
    }) catch {};
    effects.addFacet(a, .versioned) catch {};
    effects.addFacet(a, .runtime) catch {};
    effects.addFacet(a, .git_refs) catch {};

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id, false, .{
            .node_id = ws.node_id,
            .name = ws.name,
            .state = "absent",
            .discarded_unexported = discarded_unexported,
            .slot_released = ws.slot,
            .refs_deleted_count = deleted_refs.len,
            .deleted_at_ms = deleted_at,
        }, effects.build(), &.{});
    }
    env.stdout.print("removed {s} ({s}) [refs_deleted={d}]\n", .{ ws.name, ws.node_id, deleted_refs.len }) catch return .general_error;
    return .ok;
}

// ---------------------------------------------------------------------------
// Commands: pin / unpin (0 NodeLocks, 0 op_journal writes, op_id: null)
// ---------------------------------------------------------------------------

pub fn cmdPin(env: ExecEnv, args: args_mod.PinArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "pin";

    core.validatePinName(args.name) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_NAME", "invalid pin name", false, "use valid git ref suffix without @, :, .., or .lock");
    };

    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var sr = switch (resolveSnapshotTargetOrErr(a, env, &ctx, t_cmd, args.snapshot)) {
        .ok => |s| s,
        .exit_code => |code| return code,
    };
    defer sr.deinit(a);

    const pin_ref = git.formatUserPinRef(a, args.name) catch return .general_error;
    defer a.free(pin_ref);

    const existing_opt = git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, pin_ref, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to inspect existing pin ref", false, "");
    };
    if (existing_opt != null and !args.overwrite_ref) {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "REF_CAS_CONFLICT", "pin already exists; pass --overwrite-ref to move it", false, "pass --overwrite-ref or choose another pin name");
    }

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    const old_s: ?[]const u8 = if (existing_opt) |*e| e[0..] else null;
    effects.addRefWritten(a, .{ .ref = pin_ref, .old_sha = old_s, .new_sha = &sr.sha }) catch {};
    effects.addFacet(a, .git_refs) catch {};

    if (!env.dry_run) {
        git.pinRefCas(a, env.io, ctx.repo.git_dir_path, args.name, sr.sha, existing_opt orelse git.zero_sha, env.environ_map) catch |err| switch (err) {
            error.CasMismatch => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "REF_CAS_CONFLICT", "pin ref changed concurrently", true, "retry"),
            error.InvalidRef => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_REF", "invalid pin ref name", false, ""),
            error.SnapshotNotFound => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SNAPSHOT_NOT_FOUND", "target commit not found", false, ""),
            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to write pin ref", false, ""),
        };
        core.rv.hit(.pin_create_or_overwrite);
    }

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, null, env.dry_run, .{
            .pin_name = args.name,
            .pin_ref = pin_ref,
            .target_commit_sha = sr.sha[0..],
            .old_commit_sha = old_s,
            .overwrote_ref = existing_opt != null,
        }, effects.build(), &.{});
    }
    env.stdout.print("{s}pin {s} -> {s}\n", .{ if (env.dry_run) "dry-run " else "", pin_ref, sr.sha[0..] }) catch return .general_error;
    return .ok;
}

pub fn cmdUnpin(env: ExecEnv, args: args_mod.UnpinArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "unpin";

    core.validatePinName(args.name) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_NAME", "invalid pin name", false, "");
    };

    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const pin_ref = git.formatUserPinRef(a, args.name) catch return .general_error;
    defer a.free(pin_ref);

    const existing = (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, pin_ref, env.environ_map) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to read pin ref", false, "");
    }) orelse {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "PIN_NOT_FOUND", "pin ref does not exist", false, "run `metafs refs --pins`");
    };

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    effects.addRefDeleted(a, .{ .ref = pin_ref, .old_sha = &existing }) catch {};
    effects.addFacet(a, .git_refs) catch {};

    if (!env.dry_run) {
        git.unpinRefCas(a, env.io, ctx.repo.git_dir_path, args.name, existing, env.environ_map) catch |err| switch (err) {
            error.CasMismatch => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "REF_CAS_CONFLICT", "pin ref changed concurrently", true, "retry"),
            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to delete pin ref", false, ""),
        };
        core.rv.hit(.unpin_delete);
    }

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, null, env.dry_run, .{
            .pin_name = args.name,
            .pin_ref = pin_ref,
            .deleted_commit_sha = existing[0..],
        }, effects.build(), &.{});
    }
    env.stdout.print("{s}unpin {s} ({s})\n", .{ if (env.dry_run) "dry-run " else "", pin_ref, existing[0..] }) catch return .general_error;
    return .ok;
}

// ---------------------------------------------------------------------------
// Read-only commands: ls, show, status, diff, refs, ops
// ---------------------------------------------------------------------------

const LsWorkspaceJson = struct {
    node_id: []const u8,
    name: []const u8,
    state: []const u8,
    slot: ?i64,
    backend_used: []const u8,
    work_path: []const u8,
    base_commit_sha: []const u8,
    cursor_commit_sha: []const u8,
    public_base_sha: ?[]const u8,
    next_seq: i64,
    origin_kind: []const u8,
    origin_commit_sha: ?[]const u8,
    origin_source_node_id: ?[]const u8,
    origin_source_name: ?[]const u8,
    export_fresh: bool,
    last_export_ref: ?[]const u8,
    born_dirty: bool,
    host_dirty_state: []const u8,
    build_generation: i64,
    slots: std.json.Value,
};

const LsDeletedJson = struct {
    node_id: []const u8,
    name: []const u8,
    origin_kind: []const u8,
    origin_commit_sha: ?[]const u8,
    origin_source_node_id: ?[]const u8,
    origin_source_name: ?[]const u8,
    base_commit_sha: []const u8,
    last_cursor_commit_sha: ?[]const u8,
    last_export_ref: ?[]const u8,
    last_export_sha: ?[]const u8,
    born_dirty: bool,
    discarded_unexported: bool,
    slot_released: ?i64,
    created_at_ms: i64,
    deleted_at_ms: i64,
    deleted_by_op_id: ?[]const u8,
};

fn treeMatchesBaseOrExport(
    tree_sha: [40]u8,
    base_tree_opt: ?[40]u8,
    export_tree_opt: ?[40]u8,
) bool {
    if (base_tree_opt) |bt| {
        if (std.mem.eql(u8, &tree_sha, &bt)) return true;
    }
    if (export_tree_opt) |et| {
        if (std.mem.eql(u8, &tree_sha, &et)) return true;
    }
    return false;
}

fn isDbQueryError(err: anyerror) bool {
    return switch (err) {
        error.OpenFailed,
        error.PragmaInitFailed,
        error.ExecFailed,
        error.PrepareFailed,
        error.BindFailed,
        error.StepFailed,
        error.Busy,
        error.ConstraintViolation,
        error.StateConflict,
        error.NotFound,
        error.InvalidEnum,
        error.InvalidStateTransition,
        error.InvalidInput,
        => true,
        else => false,
    };
}

fn emitExportFreshProbeError(env: ExecEnv, t_cmd: []const u8, err: anyerror) core.ExitCode {
    if (isDbQueryError(err)) {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to query workspace metadata while checking unexported changes", false, "");
    }
    if (err == error.OutOfMemory) {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "out of memory while checking unexported changes", false, "");
    }
    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to verify whether workspace has unexported changes", false, "inspect workspace git state or pass --discard-unexported");
}

fn computeWorkspaceExportFresh(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *RepoCtx,
    ws: *const store.WorkspaceRecord,
    env_map: *const std.process.Environ.Map,
) !bool {
    if (ws.state != .ready and ws.state != .corrupted) return false;

    const base_tree_opt: ?[40]u8 = if (ws.base_commit_sha.len > 0) blk: {
        const bsha = git.parseShaHex(ws.base_commit_sha) orelse return error.InvalidSha;
        break :blk try git.resolveTreeSha(allocator, io, ctx.repo.git_dir_path, bsha, env_map);
    } else null;

    const export_tree_opt: ?[40]u8 = if (ws.last_export_tree_sha) |et|
        (git.parseShaHex(et) orelse return error.InvalidSha)
    else
        null;

    // 1. Check live worktree for ready nodes.
    if (ws.state == .ready and ws.index_path.len > 0 and ws.base_commit_sha.len > 0) {
        var eph = try loadNodeEphemeralExcludes(allocator, &ctx.db, ws.node_id);
        defer eph.deinit(allocator);
        const g_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env_map, eph.patterns);
        const cur_tree = try git.currentWorkTreeSha(allocator, io, g_env);
        if (!treeMatchesBaseOrExport(cur_tree, base_tree_opt, export_tree_opt)) return false;
    }

    // 2. Check all head and branch/* private refs for both ready and corrupted nodes.
    const ref_prefix = try std.fmt.allocPrint(allocator, "refs/metafs/nodes/{s}/", .{ws.node_id});
    defer allocator.free(ref_prefix);
    const refs = try git.listMetafsRefs(allocator, io, ctx.repo.git_dir_path, ref_prefix, env_map);
    defer git.freeRefEntries(allocator, refs);
    for (refs) |r| {
        if (r.name.len <= ref_prefix.len) continue;
        const suffix = r.name[ref_prefix.len..];
        if (!std.mem.eql(u8, suffix, "head") and !std.mem.startsWith(u8, suffix, "branch/")) continue;
        const ref_tree = try git.resolveTreeSha(allocator, io, ctx.repo.git_dir_path, r.sha, env_map);
        if (!treeMatchesBaseOrExport(ref_tree, base_tree_opt, export_tree_opt)) return false;
    }

    return true;
}

pub fn cmdLs(env: ExecEnv, args: args_mod.LsArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "ls";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const wss = store.listWorkspaces(a, &ctx.db, ctx.repo.repo_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list workspaces", false, "");
    };
    defer store.freeRecords(store.WorkspaceRecord, a, wss);
    hydrateWsSlice(a, ctx.repo_store, wss);

    const deleted_rows: []store.DeletedWorkspaceRecord = if (args.deleted)
        store.listDeletedWorkspaces(a, &ctx.db, ctx.repo.repo_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list deleted workspaces", false, "");
        }
    else
        &.{};
    defer if (args.deleted) store.freeRecords(store.DeletedWorkspaceRecord, a, deleted_rows);

    var slots_arena = std.heap.ArenaAllocator.init(a);
    defer slots_arena.deinit();
    const s_alloc = slots_arena.allocator();
    const empty_slots_obj: std.json.Value = .{ .object = .empty };

    const ws_items = a.alloc(LsWorkspaceJson, wss.len) catch return .general_error;
    defer a.free(ws_items);
    for (wss, 0..) |*w, i| {
        const parsed_slots: std.json.Value = blk: {
            if (w.slot_values_json.len == 0) break :blk empty_slots_obj;
            const pv = std.json.parseFromSliceLeaky(std.json.Value, s_alloc, w.slot_values_json, .{}) catch break :blk empty_slots_obj;
            if (pv != .object) break :blk empty_slots_obj;
            break :blk pv;
        };
        ws_items[i] = .{
            .node_id = w.node_id,
            .name = w.name,
            .state = w.state.asString(),
            .slot = w.slot,
            .backend_used = w.backend_used.dbName(),
            .work_path = w.work_path,
            .base_commit_sha = w.base_commit_sha,
            .cursor_commit_sha = w.cursor_commit_sha,
            .public_base_sha = w.public_base_sha,
            .next_seq = w.next_seq,
            .origin_kind = w.origin_kind.asString(),
            .origin_commit_sha = w.origin_commit_sha,
            .origin_source_node_id = w.origin_source_node_id,
            .origin_source_name = w.origin_source_name,
            .export_fresh = computeWorkspaceExportFresh(a, env.io, &ctx, w, env.environ_map) catch false,
            .last_export_ref = w.last_export_ref,
            .born_dirty = w.born_dirty,
            .host_dirty_state = w.host_dirty_state.asString(),
            .build_generation = w.build_generation,
            .slots = parsed_slots,
        };
    }

    const del_items = a.alloc(LsDeletedJson, deleted_rows.len) catch return .general_error;
    defer a.free(del_items);
    for (deleted_rows, 0..) |*d, i| {
        del_items[i] = .{
            .node_id = d.node_id,
            .name = d.name,
            .origin_kind = d.origin_kind.asString(),
            .origin_commit_sha = d.origin_commit_sha,
            .origin_source_node_id = d.origin_source_node_id,
            .origin_source_name = d.origin_source_name,
            .base_commit_sha = d.base_commit_sha,
            .last_cursor_commit_sha = d.last_cursor_commit_sha,
            .last_export_ref = d.last_export_ref,
            .last_export_sha = d.last_export_sha,
            .born_dirty = d.born_dirty,
            .discarded_unexported = d.discarded_unexported,
            .slot_released = d.slot_released,
            .created_at_ms = d.created_at_ms,
            .deleted_at_ms = d.deleted_at_ms,
            .deleted_by_op_id = d.deleted_by_op_id,
        };
    }

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .repo_id = ctx.repo.repo_id,
            .include_deleted = args.deleted,
            .workspaces = ws_items,
            .deleted_workspaces = del_items,
        }, &.{});
    }
    for (ws_items) |w| {
        env.stdout.print("{s}\t{s}\t{s}\torigin={s}\t{s}\n", .{
            w.name, w.state, w.node_id, w.origin_kind, w.last_export_ref orelse "-",
        }) catch return .general_error;
    }
    if (args.deleted) {
        for (del_items) |d| {
            env.stdout.print("{s}\tabsent\t{s}\tdeleted_at={d}\t{s}\n", .{
                d.name, d.node_id, d.deleted_at_ms, d.last_export_ref orelse "-",
            }) catch return .general_error;
        }
    }
    return .ok;
}

const ShowWorkspaceFields = struct {
    target_kind: []const u8 = "workspace",
    node_id: []const u8,
    name: []const u8,
    state: []const u8,
    backend_used: []const u8,
    work_path: []const u8,
    index_path: []const u8,
    ephemeral_root_path: ?[]const u8,
    ro_gitdir_path: []const u8,
    base_commit_sha: []const u8,
    cursor_commit_sha: []const u8,
    public_base_sha: ?[]const u8,
    next_seq: i64,
    build_generation: i64,
    origin_kind: []const u8,
    origin_commit_sha: ?[]const u8,
    origin_source_node_id: ?[]const u8,
    origin_source_name: ?[]const u8,
    born_dirty: bool,
    host_dirty_state: []const u8,
    export_fresh: bool,
    last_export_ref: ?[]const u8,
    last_export_sha: ?[]const u8,
    seed_files_count: usize,
    snapshots_count: usize,
    bindings: ?bindings_cli.BindingsJsonView,
    created_at_ms: i64,
    updated_at_ms: i64,
};

pub fn cmdShow(env: ExecEnv, args: args_mod.ShowArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "show";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const parsed_raw = core.parseTarget(args.target) catch |err| switch (err) {
        error.InvalidSelector => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_SELECTOR", "invalid show target selector", false, ""),
        error.InvalidPath => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "invalid show target path", false, ""),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_REF", "invalid show target reference", false, ""),
    };
    const parsed = resolveParsedTargetPreferWs(a, &ctx, args.target, parsed_raw) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to resolve show target workspace", false, "");
    };

    switch (parsed) {
        .tree => |tref| {
            var resolved = switch (resolveParsedTreeOrErr(a, env, &ctx, t_cmd, tref, false)) {
                .ok => |r| r,
                .exit_code => |code| return code,
            };
            defer resolved.deinit(a);
            if (resolved == .host) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_NAME", "use a workspace or host@HEAD with show", false, "");
            }
            const ws = &resolved.workspace;
            const node_dir = Dir.path.dirname(ws.work_path) orelse ctx.repo.ws_root_path;
            const ro_gitdir = Dir.path.join(a, &.{ node_dir, "ro-gitdir" }) catch return .general_error;
            defer a.free(ro_gitdir);
            const seeds = store.listSeedEntries(a, &ctx.db, ws.node_id) catch return .general_error;
            defer store.freeRecords(store.SeedEntryRecord, a, seeds);
            const snaps = store.listSnapshotCache(a, &ctx.db, ws.node_id) catch return .general_error;
            defer store.freeRecords(store.SnapshotCacheRecord, a, snaps);
            const export_fresh = computeWorkspaceExportFresh(a, env.io, &ctx, ws, env.environ_map) catch false;

            var parsed_meta = exec_env.decodeNodeEffectiveConfig(a, ws.metadata_json) catch null;
            defer if (parsed_meta) |*pm| pm.deinit();
            var rebound_opt: ?bindings_cli.ReboundFrozenBindings = null;
            defer if (rebound_opt) |*rb| rb.deinit(a);
            var probed_opt: ?bindings_cli.ProbedPorts = null;
            defer if (probed_opt) |*p| p.deinit(a);
            var view: ?bindings_cli.BindingsJsonView = null;
            var warnings: []const []const u8 = &.{};
            if (ws.slot != null) {
                if (parsed_meta) |*pm| {
                    if (pm.value.bindings_frozen) |*frozen| {
                        const rb = bindings_cli.rebindFrozenBindingsForRepoStore(a, ctx.repo_store, ws.node_id, frozen) catch return .general_error;
                        rebound_opt = rb;
                        const probed = bindings_cli.probePorts(a, env.io, rebound_opt.?.frozen.ports) catch return .general_error;
                        probed_opt = probed;
                        view = .{ .frozen = &rebound_opt.?.frozen, .probes = probed_opt.?.statuses };
                        warnings = probed_opt.?.warnings;
                    }
                }
            }

            const data: ShowWorkspaceFields = .{
                .node_id = ws.node_id,
                .name = ws.name,
                .state = ws.state.asString(),
                .backend_used = ws.backend_used.dbName(),
                .work_path = ws.work_path,
                .index_path = ws.index_path,
                .ephemeral_root_path = ws.ephemeral_root_path,
                .ro_gitdir_path = ro_gitdir,
                .base_commit_sha = ws.base_commit_sha,
                .cursor_commit_sha = ws.cursor_commit_sha,
                .public_base_sha = ws.public_base_sha,
                .next_seq = ws.next_seq,
                .build_generation = ws.build_generation,
                .origin_kind = ws.origin_kind.asString(),
                .origin_commit_sha = ws.origin_commit_sha,
                .origin_source_node_id = ws.origin_source_node_id,
                .origin_source_name = ws.origin_source_name,
                .born_dirty = ws.born_dirty,
                .host_dirty_state = ws.host_dirty_state.asString(),
                .export_fresh = export_fresh,
                .last_export_ref = ws.last_export_ref,
                .last_export_sha = ws.last_export_sha,
                .seed_files_count = seeds.len,
                .snapshots_count = snaps.len,
                .bindings = view,
                .created_at_ms = ws.created_at_ms,
                .updated_at_ms = ws.updated_at_ms,
            };
            if (env.json) {
                return json_mod.emitReadOnly(env.stdout, true, t_cmd, data, warnings);
            }
            env.stdout.print("{s} ({s}) [{s}] cursor={s} base={s} snaps={d} seeds={d}\n", .{
                data.name, data.node_id, data.state, data.cursor_commit_sha, data.base_commit_sha, data.snapshots_count, data.seed_files_count,
            }) catch return .general_error;
            return .ok;
        },
        .snapshot => |sref| {
            var sr = switch (resolveParsedSnapshotOrErr(a, env, &ctx, t_cmd, sref)) {
                .ok => |s| s,
                .exit_code => |code| return code,
            };
            defer sr.deinit(a);
            const tree_sha = git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, sr.sha, env.environ_map) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to resolve snapshot tree SHA", false, "");
            };
            var meta = git.readCommitTrailers(a, env.io, ctx.repo.git_dir_path, sr.sha, env.environ_map) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to read snapshot commit trailers", false, "");
            };
            defer meta.deinit(a);

            const parents = a.alloc([]const u8, meta.parent_shas.len) catch return .general_error;
            defer a.free(parents);
            for (meta.parent_shas, 0..) |*ps, i| parents[i] = ps[0..];

            var roots: std.ArrayList([]const u8) = .empty;
            defer roots.deinit(a);
            const all_refs_opt: ?[]git.RefEntry = git.listMetafsRefs(a, env.io, ctx.repo.git_dir_path, null, env.environ_map) catch null;
            defer if (all_refs_opt) |ars| git.freeRefEntries(a, ars);
            const all_refs: []const git.RefEntry = all_refs_opt orelse &.{};
            for (all_refs) |r| {
                if (std.mem.eql(u8, &r.sha, &sr.sha)) {
                    roots.append(a, r.name) catch {};
                }
            }

            const origin_hex: ?[]const u8 = if (meta.origin_sha) |*o| o[0..] else null;
            if (env.json) {
                return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
                    .target_kind = "snapshot",
                    .commit_sha = sr.sha[0..],
                    .tree_sha = tree_sha[0..],
                    .parent_shas = parents,
                    .message = meta.message,
                    .created_at_ms = meta.created_at_ms,
                    .trailers = .{
                        .node_id = meta.node_id,
                        .seq = meta.seq,
                        .kind = meta.kind,
                        .origin = origin_hex,
                        .born_dirty = meta.born_dirty,
                    },
                    .roots = roots.items,
                }, &.{});
            }
            env.stdout.print("snapshot {s} tree={s} message={s}\n", .{ sr.sha[0..], tree_sha[0..], meta.message }) catch return .general_error;
            return .ok;
        },
    }
}

pub fn cmdStatus(env: ExecEnv, args: args_mod.StatusArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "status";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var ws = switch (resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, args.ws)) {
        .ok => |w| w,
        .exit_code => |code| return code,
    };
    defer ws.deinit(a);

    if (ws.state != .ready) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "status requires a ready workspace", false, "");
    }

    var eph = loadNodeEphemeralExcludes(a, &ctx.db, ws.node_id) catch return .general_error;
    defer eph.deinit(a);
    const g_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, eph.patterns);
    const cur_tree_sha = git.currentWorkTreeSha(a, env.io, g_env) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to inspect workspace tree", false, "");
    };
    var diff_res = git.diffWorkspace(a, env.io, g_env, ws.base_commit_sha, true) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to diff workspace against base", false, "");
    };
    defer diff_res.deinit(a);

    const seeds = store.listSeedEntries(a, &ctx.db, ws.node_id) catch return .general_error;
    defer store.freeRecords(store.SeedEntryRecord, a, seeds);
    const snaps = store.listSnapshotCache(a, &ctx.db, ws.node_id) catch return .general_error;
    defer store.freeRecords(store.SnapshotCacheRecord, a, snaps);
    const node_dir = Dir.path.dirname(ws.work_path) orelse ctx.repo.ws_root_path;
    const ro_gitdir = Dir.path.join(a, &.{ node_dir, "ro-gitdir" }) catch return .general_error;
    defer a.free(ro_gitdir);
    const export_fresh = if (ws.last_export_tree_sha) |et| std.mem.eql(u8, et, &cur_tree_sha) else false;

    var parsed_meta = exec_env.decodeNodeEffectiveConfig(a, ws.metadata_json) catch null;
    defer if (parsed_meta) |*pm| pm.deinit();
    var rebound_opt: ?bindings_cli.ReboundFrozenBindings = null;
    defer if (rebound_opt) |*rb| rb.deinit(a);
    var probed_opt: ?bindings_cli.ProbedPorts = null;
    defer if (probed_opt) |*p| p.deinit(a);
    var view: ?bindings_cli.BindingsJsonView = null;
    var warnings: []const []const u8 = &.{};
    if (ws.slot != null) {
        if (parsed_meta) |*pm| {
            if (pm.value.bindings_frozen) |*frozen| {
                const rb = bindings_cli.rebindFrozenBindingsForRepoStore(a, ctx.repo_store, ws.node_id, frozen) catch return .general_error;
                rebound_opt = rb;
                const probed = bindings_cli.probePorts(a, env.io, rebound_opt.?.frozen.ports) catch return .general_error;
                probed_opt = probed;
                view = .{ .frozen = &rebound_opt.?.frozen, .probes = probed_opt.?.statuses };
                warnings = probed_opt.?.warnings;
            }
        }
    }

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .target_kind = "workspace",
            .node_id = ws.node_id,
            .name = ws.name,
            .state = ws.state.asString(),
            .backend_used = ws.backend_used.dbName(),
            .work_path = ws.work_path,
            .index_path = ws.index_path,
            .ephemeral_root_path = ws.ephemeral_root_path,
            .ro_gitdir_path = ro_gitdir,
            .base_commit_sha = ws.base_commit_sha,
            .cursor_commit_sha = ws.cursor_commit_sha,
            .public_base_sha = ws.public_base_sha,
            .next_seq = ws.next_seq,
            .build_generation = ws.build_generation,
            .origin_kind = ws.origin_kind.asString(),
            .origin_commit_sha = ws.origin_commit_sha,
            .origin_source_node_id = ws.origin_source_node_id,
            .origin_source_name = ws.origin_source_name,
            .born_dirty = ws.born_dirty,
            .host_dirty_state = ws.host_dirty_state.asString(),
            .export_fresh = export_fresh,
            .last_export_ref = ws.last_export_ref,
            .last_export_sha = ws.last_export_sha,
            .seed_files_count = seeds.len,
            .snapshots_count = snaps.len,
            .bindings = view,
            .created_at_ms = ws.created_at_ms,
            .updated_at_ms = ws.updated_at_ms,
            .current_tree_sha = cur_tree_sha[0..],
            .files_changed = diff_res.summary.files_changed,
            .additions = diff_res.summary.additions,
            .deletions = diff_res.summary.deletions,
        }, warnings);
    }
    env.stdout.print("{s} [{s}] changed={d} (+{d}/-{d}) export_fresh={} seeds={d}\n", .{
        ws.name, ws.state.asString(), diff_res.summary.files_changed, diff_res.summary.additions, diff_res.summary.deletions, export_fresh, seeds.len,
    }) catch return .general_error;
    for (warnings) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }
    return .ok;
}

const ResolvedDiffSide = struct {
    raw: []const u8,
    kind: []const u8,
    commit_sha: ?[40]u8 = null,
    node_id: ?[]u8 = null,
    work_tree: ?[]u8 = null,
    index_file: ?[]u8 = null,
    eph: ?NodeEphemeralExcludes = null,

    fn deinit(self: *ResolvedDiffSide, allocator: std.mem.Allocator) void {
        if (self.node_id) |s| allocator.free(s);
        if (self.work_tree) |s| allocator.free(s);
        if (self.index_file) |s| allocator.free(s);
        if (self.eph) |*e| e.deinit(allocator);
    }

    fn endpoint(self: *const ResolvedDiffSide) git.DiffEndpoint {
        if (self.commit_sha) |sha| return .{ .snapshot = sha };
        return .{ .tree = .{
            .work_tree = self.work_tree.?,
            .index_file = self.index_file.?,
            .ephemeral_excludes = if (self.eph) |*e| e.patterns else &.{},
        } };
    }
};

fn resolveDiffSideOrErr(
    allocator: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    cmd: []const u8,
    raw: []const u8,
    target_in: core.TargetRef,
) ResultOrExit(ResolvedDiffSide) {
    const target = resolveParsedTargetPreferWs(allocator, ctx, raw, target_in) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd, "DB_QUERY_FAILED", "failed to resolve diff target workspace", false, "") };
    };
    switch (target) {
        .snapshot => |sref| {
            var sr = switch (resolveParsedSnapshotOrErr(allocator, env, ctx, cmd, sref)) {
                .ok => |s| s,
                .exit_code => |code| return .{ .exit_code = code },
            };
            defer sr.deinit(allocator);
            const nid = sr.source_node_id;
            sr.source_node_id = null;
            return .{ .ok = .{
                .raw = raw,
                .kind = "snapshot",
                .commit_sha = sr.sha,
                .node_id = nid,
            } };
        },
        .tree => |tref| {
            var rt = switch (resolveParsedTreeOrErr(allocator, env, ctx, cmd, tref, false)) {
                .ok => |r| r,
                .exit_code => |code| return .{ .exit_code = code },
            };
            defer rt.deinit(allocator);
            switch (rt) {
                .host => {
                    const wt = allocator.dupe(u8, ctx.repo.host_root_path) catch return .{ .exit_code = .general_error };
                    errdefer allocator.free(wt);
                    const idx = Dir.path.join(allocator, &.{ ctx.repo.git_dir_path, "index" }) catch return .{ .exit_code = .general_error };
                    return .{ .ok = .{ .raw = raw, .kind = "tree", .work_tree = wt, .index_file = idx } };
                },
                .workspace => |*ws| {
                    if (ws.state != .ready) {
                        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd, "INVALID_STATE", "diff requires ready workspaces", false, "") };
                    }
                    const nid = allocator.dupe(u8, ws.node_id) catch return .{ .exit_code = .general_error };
                    errdefer allocator.free(nid);
                    const wt = allocator.dupe(u8, ws.work_path) catch return .{ .exit_code = .general_error };
                    errdefer allocator.free(wt);
                    const idx = allocator.dupe(u8, ws.index_path) catch return .{ .exit_code = .general_error };
                    errdefer allocator.free(idx);
                    const eph = loadNodeEphemeralExcludes(allocator, &ctx.db, ws.node_id) catch return .{ .exit_code = .general_error };
                    return .{ .ok = .{ .raw = raw, .kind = "tree", .node_id = nid, .work_tree = wt, .index_file = idx, .eph = eph } };
                },
            }
        },
    }
}

pub fn cmdDiff(env: ExecEnv, args: args_mod.DiffArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "diff";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var range_buf: ?[]u8 = null;
    defer if (range_buf) |rb| a.free(rb);

    const range_str: []const u8 = if (std.mem.indexOf(u8, args.target, "..") != null)
        args.target
    else blk: {
        // Bare `diff <ws>` ≡ `diff <ws>@base..<ws>`.
        const s = std.fmt.allocPrint(a, "{s}@base..{s}", .{ args.target, args.target }) catch return .general_error;
        range_buf = s;
        break :blk s;
    };

    const sep_idx = std.mem.indexOf(u8, range_str, "..").?;
    const left_raw = range_str[0..sep_idx];
    const right_raw = range_str[sep_idx + 2 ..];

    const range = core.parseRange(range_str) catch |err| switch (err) {
        error.InvalidSelector => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_SELECTOR", "invalid diff range selector", false, "use <a>..<b> or <ws>"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_REF", "invalid diff range", false, "use <a>..<b> or <ws>"),
    };

    var left = switch (resolveDiffSideOrErr(a, env, &ctx, t_cmd, left_raw, range.from)) {
        .ok => |l| l,
        .exit_code => |code| return code,
    };
    defer left.deinit(a);
    var right = switch (resolveDiffSideOrErr(a, env, &ctx, t_cmd, right_raw, range.to)) {
        .ok => |r| r,
        .exit_code => |code| return code,
    };
    defer right.deinit(a);

    const quadrant: []const u8 = if (left.commit_sha != null and right.commit_sha != null)
        "snap..snap"
    else if (left.commit_sha != null)
        "snap..tree"
    else if (right.commit_sha != null)
        "tree..snap"
    else
        "tree..tree";

    var res = git.diffRange(a, env.io, ctx.repo.git_dir_path, left.endpoint(), right.endpoint(), args.stat_only, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to compute diff range", false, "");
    };
    defer res.deinit(a);

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .from = .{
                .raw = left.raw,
                .kind = left.kind,
                .commit_sha = if (left.commit_sha) |*s| s[0..] else null,
                .node_id = left.node_id,
            },
            .to = .{
                .raw = right.raw,
                .kind = right.kind,
                .commit_sha = if (right.commit_sha) |*s| s[0..] else null,
                .node_id = right.node_id,
            },
            .quadrant = quadrant,
            .files_changed = res.summary.files_changed,
            .additions = res.summary.additions,
            .deletions = res.summary.deletions,
            .has_unmerged = res.summary.has_unmerged,
            .patch = res.patch,
            .tier = @tagName(res.tier),
        }, &.{});
    }
    env.stdout.writeAll(res.patch) catch return .general_error;
    return .ok;
}

const RefItemJson = struct {
    ref: []const u8,
    sha: []const u8,
    kind: []const u8,
    node_id: ?[]const u8,
    seq: ?u64,
    pin_name: ?[]const u8,
    transient: bool,
};

fn classifyMetafsRef(ref_name: []const u8) struct {
    kind: []const u8,
    node_id: ?[]const u8 = null,
    seq: ?u64 = null,
    pin_name: ?[]const u8 = null,
    transient: bool = false,
} {
    if (std.mem.startsWith(u8, ref_name, "refs/metafs/pins/")) {
        return .{ .kind = "pin", .pin_name = ref_name["refs/metafs/pins/".len..] };
    }
    if (std.mem.startsWith(u8, ref_name, "refs/metafs/nodes/")) {
        const rest = ref_name["refs/metafs/nodes/".len..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return .{ .kind = "base", .node_id = rest };
        const nid = rest[0..slash];
        const tail = rest[slash + 1 ..];
        if (std.mem.eql(u8, tail, "base")) return .{ .kind = "base", .node_id = nid };
        if (std.mem.eql(u8, tail, "head")) return .{ .kind = "head", .node_id = nid };
        if (std.mem.eql(u8, tail, "cursor")) return .{ .kind = "cursor", .node_id = nid };
        if (std.mem.eql(u8, tail, "cursor-next")) return .{ .kind = "cursor_next", .node_id = nid, .transient = true };
        if (std.mem.startsWith(u8, tail, "branch/")) {
            const seq = std.fmt.parseUnsigned(u64, tail["branch/".len..], 10) catch null;
            return .{ .kind = "branch", .node_id = nid, .seq = seq };
        }
    }
    return .{ .kind = "pin" };
}

pub fn cmdRefs(env: ExecEnv, args: args_mod.RefsArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "refs";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var prefix_owned: ?[]u8 = null;
    defer if (prefix_owned) |p| a.free(p);
    var ws_opt: ?store.WorkspaceRecord = null;
    defer if (ws_opt) |*w| w.deinit(a);

    const prefix: ?[]const u8 = if (args.pins)
        "refs/metafs/pins/"
    else if (args.node) |nraw| blk: {
        ws_opt = switch (resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, nraw)) {
            .ok => |w| w,
            .exit_code => |code| return code,
        };
        const p = std.fmt.allocPrint(a, "refs/metafs/nodes/{s}/", .{ws_opt.?.node_id}) catch return .general_error;
        prefix_owned = p;
        break :blk p;
    } else null;

    const entries = git.listMetafsRefs(a, env.io, ctx.repo.git_dir_path, prefix, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to list refs/metafs/*", false, "");
    };
    defer git.freeRefEntries(a, entries);

    const items = a.alloc(RefItemJson, entries.len) catch return .general_error;
    defer a.free(items);
    for (entries, 0..) |*e, i| {
        const info = classifyMetafsRef(e.name);
        items[i] = .{
            .ref = e.name,
            .sha = e.sha[0..],
            .kind = info.kind,
            .node_id = info.node_id,
            .seq = info.seq,
            .pin_name = info.pin_name,
            .transient = info.transient,
        };
    }

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .repo_id = ctx.repo.repo_id,
            .refs = items,
        }, &.{});
    }
    for (items) |it| {
        env.stdout.print("{s}\t{s}\t{s}\n", .{ it.ref, it.sha, it.kind }) catch return .general_error;
    }
    return .ok;
}

const OpItemJson = struct {
    op_id: []const u8,
    node_id: ?[]const u8,
    op_type: []const u8,
    step: []const u8,
    status: []const u8,
    pid: i64,
    pid_start_time_ms: i64,
    alive_status: []const u8,
    started_at_ms: i64,
    updated_at_ms: i64,
    error_message: ?[]const u8,
    payload_json: []const u8,
};

pub fn cmdOps(env: ExecEnv, args: args_mod.OpsArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "ops";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var ws_opt: ?store.WorkspaceRecord = null;
    defer if (ws_opt) |*w| w.deinit(a);
    const node_filter: ?[]const u8 = if (args.node) |nraw| blk: {
        ws_opt = switch (resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, nraw)) {
            .ok => |w| w,
            .exit_code => |code| return code,
        };
        break :blk ws_opt.?.node_id;
    } else null;

    const rows = store.listOps(a, &ctx.db, ctx.repo.repo_id, node_filter, args.all) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list op_journal rows", false, "");
    };
    defer store.freeRecords(store.OpJournalRecord, a, rows);

    const items = a.alloc(OpItemJson, rows.len) catch return .general_error;
    defer a.free(items);
    for (rows, 0..) |r, i| {
        const alive_str: []const u8 = if (store.isOpHolderAlive(r.pid, r.pid_start_time_ms)) "alive" else "dead";
        items[i] = .{
            .op_id = r.op_id,
            .node_id = r.node_id,
            .op_type = r.op_type.dbName(),
            .step = r.step,
            .status = r.status.dbName(),
            .pid = r.pid,
            .pid_start_time_ms = r.pid_start_time_ms,
            .alive_status = alive_str,
            .started_at_ms = r.started_at_ms,
            .updated_at_ms = r.updated_at_ms,
            .error_message = r.error_message,
            .payload_json = r.payload_json,
        };
    }

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .repo_id = ctx.repo.repo_id,
            .include_all = args.all,
            .ops = items,
        }, &.{});
    }
    for (items) |it| {
        env.stdout.print("{s}\t{s}\t{s}\t{s}\tpid={d}({s})\n", .{
            it.op_id, it.op_type, it.step, it.status, it.pid, it.alive_status,
        }) catch return .general_error;
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: sys gc (pure hygiene only; never deletes live refs or pins)
// ---------------------------------------------------------------------------

const default_op_retention_ms: i64 = 30 * 24 * 60 * 60 * 1000;

const orphan_root_tmp_min_age_ms: i64 = 3_600_000;

fn scanAndCleanTempDirs(
    allocator: std.mem.Allocator,
    io: Io,
    canon_ws_root: []const u8,
    locks_dir: []const u8,
    now_ms: i64,
    dry_run: bool,
) usize {
    var removed: usize = 0;
    var root_dir = Dir.cwd().openDir(io, canon_ws_root, .{ .iterate = true, .follow_symlinks = false }) catch return 0;
    defer root_dir.close(io);

    var root_it = root_dir.iterate();
    while (root_it.next(io) catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".work.tmp.")) {
            const st = root_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            const mtime_ms = st.mtime.toMilliseconds();
            // Skip unknown/future mtimes or staging dirs younger than 1 hour.
            if (mtime_ms > now_ms or (now_ms -| mtime_ms) < orphan_root_tmp_min_age_ms) continue;
            if (!dry_run) cow.removeSubtree(canon_ws_root, entry.name) catch continue;
            removed += 1;
            continue;
        }
        if (entry.kind != .directory) continue;
        var sub_dir = root_dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer sub_dir.close(io);
        var node_lock_opt: ?store.NodeLock = null;
        defer if (node_lock_opt) |*l| l.release();
        var sub_it = sub_dir.iterate();
        while (sub_it.next(io) catch null) |sub_entry| {
            if (!std.mem.startsWith(u8, sub_entry.name, ".work.tmp.")) continue;
            if (node_lock_opt == null) {
                const locked = (store.NodeLock.tryAcquire(io, locks_dir, entry.name) catch break) orelse break;
                node_lock_opt = locked;
            }
            const rel = std.fmt.allocPrint(allocator, "{s}/{s}", .{ entry.name, sub_entry.name }) catch continue;
            defer allocator.free(rel);
            if (!dry_run) cow.removeSubtree(canon_ws_root, rel) catch continue;
            removed += 1;
        }
    }
    return removed;
}

fn purgeWarmCaches(
    allocator: std.mem.Allocator,
    io: Io,
    db: *store.Db,
    repo_store: []const u8,
    locks_dir: []const u8,
    dry_run: bool,
    warnings: *std.ArrayList([]u8),
) !usize {
    const warm_root = try Dir.path.join(allocator, &.{ repo_store, "warm", "rust-warm-target" });
    defer allocator.free(warm_root);

    var warm_dir = Dir.cwd().openDir(io, warm_root, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer warm_dir.close(io);

    const canon_warm_root = try realPathOwned(allocator, io, warm_root);
    defer allocator.free(canon_warm_root);

    var slock = try store.BuildSlotsLock.acquire(io, locks_dir);
    defer slock.release();

    var has_active_lease = false;
    {
        try db.beginImmediate();
        var tx_done = false;
        defer if (!tx_done) db.rollback();
        _ = store.reclaimDeadBuildSlots(allocator, db) catch {};
        const leases = try store.listActiveBuildSlots(allocator, db);
        defer store.freeRecords(store.BuildSlotLeaseRecord, allocator, leases);
        has_active_lease = leases.len > 0;
        try db.commit();
        tx_done = true;
    }

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    var it = warm_dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (has_active_lease and (std.mem.startsWith(u8, entry.name, ".tmp-") or std.mem.startsWith(u8, entry.name, ".old-"))) {
            const msg = std.fmt.allocPrint(allocator, "skipped warm cache staging entry '{s}' while build lease is active", .{entry.name}) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        }
        const dup = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(dup);
        try names.append(allocator, dup);
    }

    var purged: usize = 0;
    for (names.items) |name| {
        if (!dry_run) {
            cow.removeSubtree(canon_warm_root, name) catch |err| {
                const msg = std.fmt.allocPrint(allocator, "failed to purge warm cache entry '{s}': {s}", .{ name, @errorName(err) }) catch continue;
                warnings.append(allocator, msg) catch allocator.free(msg);
                continue;
            };
        }
        purged += 1;
    }
    return purged;
}

pub fn cmdGc(env: ExecEnv, args: args_mod.GcArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys gc";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var gc_warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (gc_warnings.items) |w| a.free(w);
        gc_warnings.deinit(a);
    }
    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);

    const now_gc = nowMs(env.io);
    var tmp_removed: usize = 0;
    if (realPathOwned(a, env.io, ctx.repo.ws_root_path)) |canon_ws| {
        defer a.free(canon_ws);
        tmp_removed = scanAndCleanTempDirs(a, env.io, canon_ws, ctx.locks_dir, now_gc, env.dry_run);
    } else |_| {}

    const cutoff_ms = now_gc - default_op_retention_ms;
    var old_ops_pruned: u64 = 0;
    var op_id_owned: ?[]u8 = null;
    defer if (op_id_owned) |o| a.free(o);
    if (!env.dry_run) {
        const oid = store.generateId(a, "op", env.io) catch return .general_error;
        op_id_owned = oid;
        const now = nowMs(env.io);
        store.beginOp(&ctx.db, oid, ctx.repo.repo_id, null, .gc, .hygiene, "{}", currentPid(), now) catch {};
        old_ops_pruned = store.purgeOldFinishedOps(&ctx.db, cutoff_ms) catch 0;
        store.finishOp(&ctx.db, oid, .committed, null, nowMs(env.io)) catch {};
    }

    var warm_caches_purged: usize = 0;
    if (args.purge_warm_cache) {
        warm_caches_purged = purgeWarmCaches(a, env.io, ctx.resDb(), ctx.repo_store, ctx.res_locks_dir, env.dry_run, &gc_warnings) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "GIT_FAILED", "failed to purge warm build caches", false, "");
        };
        if (warm_caches_purged > 0) effects.addFacet(a, .ephemeral) catch {};
    }
    if (tmp_removed > 0) effects.addFacet(a, .runtime) catch {};

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id_owned, env.dry_run, .{
            .purge_warm_cache = args.purge_warm_cache,
            .orphan_temp_dirs_removed = tmp_removed,
            .stale_lock_files_removed = @as(usize, 0),
            .old_ops_pruned = old_ops_pruned,
            .warm_caches_purged = warm_caches_purged,
        }, effects.build(), gc_warnings.items);
    }
    env.stdout.print("sys gc (dry_run={}): tmp_removed={d} old_ops_pruned={d} warm_caches_purged={d}\n", .{
        env.dry_run, tmp_removed, old_ops_pruned, warm_caches_purged,
    }) catch return .general_error;
    for (gc_warnings.items) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Commands: sys resources ls / release (pure host resource ledger)
// ---------------------------------------------------------------------------

pub fn cmdSysResourcesLs(env: ExecEnv) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys resources ls";

    const host_home = store.resolveMetafsHome(a, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "could not resolve METAFS_HOME or HOME", false, "set METAFS_HOME or HOME");
    };
    defer a.free(host_home);
    const rdb_plain = store.hostResourcesDbPath(a, host_home) catch return .general_error;
    defer a.free(rdb_plain);

    const exists = blk: {
        _ = Dir.cwd().statFile(env.io, rdb_plain, .{ .follow_symlinks = true }) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_OPEN_FAILED", "failed to stat resources.db", false, ""),
        };
        break :blk true;
    };

    const AllocJson = struct {
        pool_name: []const u8,
        item_key: []const u8,
        value_json: []const u8,
        owner_token: []const u8,
        allocated_at_ms: i64,
    };

    if (!exists) {
        if (env.json) {
            return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
                .allocations = &[_]AllocJson{},
            }, &.{});
        }
        env.stdout.writeAll("(no host resource allocations)\n") catch return .general_error;
        return .ok;
    }

    const rdb_path = a.dupeZ(u8, rdb_plain) catch return .general_error;
    defer a.free(rdb_path);
    var rdb = store.Db.openFileReadOnly(rdb_path) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_OPEN_FAILED", "failed to open resources.db read-only", false, "");
    };
    defer rdb.close();

    const rows = store.listHostAllocations(a, &rdb) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list host resource allocations", false, "");
    };
    defer store.freeRecords(store.HostAllocationRecord, a, rows);

    const items = a.alloc(AllocJson, rows.len) catch return .general_error;
    defer a.free(items);
    for (rows, 0..) |r, idx| {
        items[idx] = .{
            .pool_name = r.pool_name,
            .item_key = r.item_key,
            .value_json = r.value_json,
            .owner_token = r.owner_token,
            .allocated_at_ms = r.allocated_at_ms,
        };
    }

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .allocations = items,
        }, &.{});
    }
    if (items.len == 0) {
        env.stdout.writeAll("(no host resource allocations)\n") catch return .general_error;
        return .ok;
    }
    for (items) |it| {
        env.stdout.print("{s}\t{s}\t{s}\towner={s}\n", .{ it.pool_name, it.item_key, it.value_json, it.owner_token }) catch return .general_error;
    }
    return .ok;
}

pub fn cmdSysResourcesRelease(env: ExecEnv, args: args_mod.ResourcesReleaseArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys resources release";

    const host_home = store.resolveMetafsHome(a, env.environ_map) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_PATH", "could not resolve METAFS_HOME or HOME", false, "set METAFS_HOME or HOME");
    };
    defer a.free(host_home);
    const locks = store.hostResourcesLocksDir(a, host_home) catch return .general_error;
    defer a.free(locks);
    Dir.cwd().createDirPath(env.io, locks) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "MKDIR_FAILED", "failed to create host locks dir", false, "");
    };
    const rdb_plain = store.hostResourcesDbPath(a, host_home) catch return .general_error;
    defer a.free(rdb_plain);
    const rdb_path = a.dupeZ(u8, rdb_plain) catch return .general_error;
    defer a.free(rdb_path);

    var rdb = store.Db.openFile(rdb_path) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_OPEN_FAILED", "failed to open resources.db", false, "");
    };
    defer rdb.close();
    rdb.initHostResourcesSchema() catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_OPEN_FAILED", "failed to initialize resources.db schema", false, "");
    };

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);

    if (env.dry_run) {
        const rows = store.listHostAllocations(a, &rdb) catch return .general_error;
        defer store.freeRecords(store.HostAllocationRecord, a, rows);
        var count: u64 = 0;
        for (rows) |r| {
            if (std.mem.eql(u8, r.owner_token, args.owner_token)) count += 1;
        }
        effects.addFacet(a, .runtime) catch {};
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                .owner_token = args.owner_token,
                .released_count = count,
            }, effects.build(), &.{});
        }
        env.stdout.print("dry-run release owner={s} count={d}\n", .{ args.owner_token, count }) catch return .general_error;
        return .ok;
    }

    var hlock = store.HostResourceLock.acquire(env.io, locks) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire host resource lock", true, "retry");
    };
    defer hlock.release();

    rdb.beginImmediate() catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin release tx", true, "retry");
    };
    var committed = false;
    defer if (!committed) rdb.rollback();

    const released = store.releaseAllHostAllocations(&rdb, args.owner_token) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to release host allocations", false, "");
    };
    rdb.commit() catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit release tx", true, "retry");
    };
    committed = true;

    effects.addFacet(a, .runtime) catch {};
    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, null, false, .{
            .owner_token = args.owner_token,
            .released_count = released,
        }, effects.build(), &.{});
    }
    env.stdout.print("released owner={s} count={d}\n", .{ args.owner_token, released }) catch return .general_error;
    return .ok;
}
