//! Low-level C bindings to vendored `vendor/sqlite3/sqlite3.c`, typed
//! parameterized statement / transaction wrappers, schema v5 DDL
//! (`PRAGMA user_version = 5`), and host resource ledger DDL (`PRAGMA user_version = 1`).

const std = @import("std");

pub const sqlite3 = opaque {};
pub const sqlite3_stmt = opaque {};
pub const sqlite3_destructor_type = usize;

pub const SQLITE_OK: c_int = 0;
pub const SQLITE_ERROR: c_int = 1;
pub const SQLITE_BUSY: c_int = 5;
pub const SQLITE_LOCKED: c_int = 6;
pub const SQLITE_NOMEM: c_int = 7;
pub const SQLITE_READONLY: c_int = 8;
pub const SQLITE_IOERR: c_int = 10;
pub const SQLITE_NOTFOUND: c_int = 12;
pub const SQLITE_CANTOPEN: c_int = 14;
pub const SQLITE_CONSTRAINT: c_int = 19;
pub const SQLITE_ROW: c_int = 100;
pub const SQLITE_DONE: c_int = 101;

pub const SQLITE_IOERR_SHORT_READ: c_int = SQLITE_IOERR | (2 << 8);
pub const SQLITE_IOERR_DELETE: c_int = SQLITE_IOERR | (10 << 8);
pub const SQLITE_IOERR_SHMSIZE: c_int = SQLITE_IOERR | (19 << 8);
pub const SQLITE_READONLY_CANTINIT: c_int = SQLITE_READONLY | (5 << 8);
pub const SQLITE_CONSTRAINT_CHECK: c_int = SQLITE_CONSTRAINT | (1 << 8);
pub const SQLITE_CONSTRAINT_FOREIGNKEY: c_int = SQLITE_CONSTRAINT | (3 << 8);
pub const SQLITE_CONSTRAINT_NOTNULL: c_int = SQLITE_CONSTRAINT | (5 << 8);
pub const SQLITE_CONSTRAINT_PRIMARYKEY: c_int = SQLITE_CONSTRAINT | (6 << 8);
pub const SQLITE_CONSTRAINT_UNIQUE: c_int = SQLITE_CONSTRAINT | (8 << 8);

pub const SQLITE_INTEGER: c_int = 1;
pub const SQLITE_FLOAT: c_int = 2;
pub const SQLITE_TEXT: c_int = 3;
pub const SQLITE_BLOB: c_int = 4;
pub const SQLITE_NULL: c_int = 5;

pub const SQLITE_OPEN_READONLY: c_int = 0x00000001;
pub const SQLITE_OPEN_READWRITE: c_int = 0x00000002;
pub const SQLITE_OPEN_CREATE: c_int = 0x00000004;
pub const SQLITE_OPEN_DELETEONCLOSE: c_int = 0x00000008;
pub const SQLITE_OPEN_EXCLUSIVE: c_int = 0x00000010;
pub const SQLITE_OPEN_URI: c_int = 0x00000040;
pub const SQLITE_OPEN_MEMORY: c_int = 0x00000080;
pub const SQLITE_OPEN_MAIN_DB: c_int = 0x00000100;
pub const SQLITE_OPEN_MAIN_JOURNAL: c_int = 0x00000800;
pub const SQLITE_OPEN_TEMP_JOURNAL: c_int = 0x00001000;
pub const SQLITE_OPEN_WAL: c_int = 0x00080000;

const SQLITE_LOCK_NONE: c_int = 0;
const SQLITE_LOCK_SHARED: c_int = 1;
const SQLITE_ACCESS_EXISTS: c_int = 0;
const SQLITE_ACCESS_READWRITE: c_int = 1;
const SQLITE_SHM_UNLOCK: c_int = 1;
const SQLITE_SHM_LOCK: c_int = 2;
const SQLITE_SHM_SHARED: c_int = 4;
const SQLITE_SHM_EXCLUSIVE: c_int = 8;
const SQLITE_SHM_NLOCK: c_int = 8;
const SQLITE_FCNTL_LOCKSTATE: c_int = 1;
const SQLITE_FCNTL_LAST_ERRNO: c_int = 4;
const SQLITE_FCNTL_PERSIST_WAL: c_int = 10;
const SQLITE_FCNTL_HAS_MOVED: c_int = 20;
const SQLITE_FCNTL_NULL_IO: c_int = 43;
const SQLITE_IOCAP_IMMUTABLE: c_int = 0x00002000;
const SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE: c_int = 1006;

const sqlite3_file = extern struct { pMethods: ?*const sqlite3_io_methods };

const sqlite3_io_methods = extern struct {
    iVersion: c_int,
    xClose: ?*const fn (*sqlite3_file) callconv(.c) c_int,
    xRead: ?*const fn (*sqlite3_file, *anyopaque, c_int, i64) callconv(.c) c_int,
    xWrite: ?*const fn (*sqlite3_file, *const anyopaque, c_int, i64) callconv(.c) c_int,
    xTruncate: ?*const fn (*sqlite3_file, i64) callconv(.c) c_int,
    xSync: ?*const fn (*sqlite3_file, c_int) callconv(.c) c_int,
    xFileSize: ?*const fn (*sqlite3_file, *i64) callconv(.c) c_int,
    xLock: ?*const fn (*sqlite3_file, c_int) callconv(.c) c_int,
    xUnlock: ?*const fn (*sqlite3_file, c_int) callconv(.c) c_int,
    xCheckReservedLock: ?*const fn (*sqlite3_file, *c_int) callconv(.c) c_int,
    xFileControl: ?*const fn (*sqlite3_file, c_int, ?*anyopaque) callconv(.c) c_int,
    xSectorSize: ?*const fn (*sqlite3_file) callconv(.c) c_int,
    xDeviceCharacteristics: ?*const fn (*sqlite3_file) callconv(.c) c_int,
    xShmMap: ?*const fn (*sqlite3_file, c_int, c_int, c_int, *?*volatile anyopaque) callconv(.c) c_int,
    xShmLock: ?*const fn (*sqlite3_file, c_int, c_int, c_int) callconv(.c) c_int,
    xShmBarrier: ?*const fn (*sqlite3_file) callconv(.c) void,
    xShmUnmap: ?*const fn (*sqlite3_file, c_int) callconv(.c) c_int,
    xFetch: ?*const fn (*sqlite3_file, i64, c_int, *?*anyopaque) callconv(.c) c_int = null,
    xUnfetch: ?*const fn (*sqlite3_file, i64, ?*anyopaque) callconv(.c) c_int = null,
};

const sqlite3_syscall_ptr = *const fn () callconv(.c) void;
const sqlite3_dl_sym_ptr = *const fn () callconv(.c) void;

const sqlite3_vfs = extern struct {
    iVersion: c_int,
    szOsFile: c_int,
    mxPathname: c_int,
    pNext: ?*sqlite3_vfs,
    zName: [*:0]const u8,
    pAppData: ?*anyopaque,
    xOpen: ?*const fn (*sqlite3_vfs, ?[*:0]const u8, *sqlite3_file, c_int, ?*c_int) callconv(.c) c_int,
    xDelete: ?*const fn (*sqlite3_vfs, [*:0]const u8, c_int) callconv(.c) c_int,
    xAccess: ?*const fn (*sqlite3_vfs, [*:0]const u8, c_int, *c_int) callconv(.c) c_int,
    xFullPathname: ?*const fn (*sqlite3_vfs, [*:0]const u8, c_int, [*]u8) callconv(.c) c_int,
    xDlOpen: ?*const fn (*sqlite3_vfs, [*:0]const u8) callconv(.c) ?*anyopaque,
    xDlError: ?*const fn (*sqlite3_vfs, c_int, [*]u8) callconv(.c) void,
    xDlSym: ?*const fn (*sqlite3_vfs, ?*anyopaque, [*:0]const u8) callconv(.c) ?sqlite3_dl_sym_ptr,
    xDlClose: ?*const fn (*sqlite3_vfs, ?*anyopaque) callconv(.c) void,
    xRandomness: ?*const fn (*sqlite3_vfs, c_int, [*]u8) callconv(.c) c_int,
    xSleep: ?*const fn (*sqlite3_vfs, c_int) callconv(.c) c_int,
    xCurrentTime: ?*const fn (*sqlite3_vfs, *f64) callconv(.c) c_int,
    xGetLastError: ?*const fn (*sqlite3_vfs, c_int, [*]u8) callconv(.c) c_int,
    xCurrentTimeInt64: ?*const fn (*sqlite3_vfs, *i64) callconv(.c) c_int,
    xSetSystemCall: ?*const fn (*sqlite3_vfs, ?[*:0]const u8, ?sqlite3_syscall_ptr) callconv(.c) c_int = null,
    xGetSystemCall: ?*const fn (*sqlite3_vfs, [*:0]const u8) callconv(.c) ?sqlite3_syscall_ptr = null,
    xNextSystemCall: ?*const fn (*sqlite3_vfs, ?[*:0]const u8) callconv(.c) ?[*:0]const u8 = null,
};

pub const SQLITE_STATIC: sqlite3_destructor_type = 0;
pub const SQLITE_TRANSIENT: sqlite3_destructor_type = std.math.maxInt(usize);

extern "c" fn sqlite3_initialize() c_int;
extern "c" fn sqlite3_malloc64(n: u64) ?*anyopaque;
extern "c" fn sqlite3_realloc64(ptr: ?*anyopaque, n: u64) ?*anyopaque;
extern "c" fn sqlite3_vfs_find(zVfsName: ?[*:0]const u8) ?*sqlite3_vfs;
extern "c" fn sqlite3_vfs_register(pVfs: *sqlite3_vfs, makeDflt: c_int) c_int;
extern "c" fn sqlite3_db_config(db: *sqlite3, op: c_int, ...) c_int;
extern "c" fn sqlite3_libversion() [*:0]const u8;
extern "c" fn sqlite3_compileoption_used(zOptName: [*:0]const u8) c_int;
extern "c" fn sqlite3_open_v2(filename: [*:0]const u8, ppDb: *?*sqlite3, flags: c_int, zVfs: ?[*:0]const u8) c_int;
extern "c" fn sqlite3_close_v2(db: *sqlite3) c_int;
extern "c" fn sqlite3_exec(db: *sqlite3, sql: [*:0]const u8, cb: ?*const anyopaque, arg: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;
extern "c" fn sqlite3_free(ptr: ?*anyopaque) void;
extern "c" fn sqlite3_errmsg(db: *sqlite3) [*:0]const u8;
extern "c" fn sqlite3_errcode(db: *sqlite3) c_int;
extern "c" fn sqlite3_extended_errcode(db: *sqlite3) c_int;
extern "c" fn sqlite3_changes(db: *sqlite3) c_int;
extern "c" fn sqlite3_last_insert_rowid(db: *sqlite3) i64;
extern "c" fn sqlite3_prepare_v2(db: *sqlite3, zSql: [*]const u8, nByte: c_int, ppStmt: *?*sqlite3_stmt, pzTail: ?*?[*:0]const u8) c_int;
extern "c" fn sqlite3_step(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_reset(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_clear_bindings(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_finalize(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_bind_text(stmt: *sqlite3_stmt, idx: c_int, value: [*]const u8, nBytes: c_int, dtor: sqlite3_destructor_type) c_int;
extern "c" fn sqlite3_bind_int64(stmt: *sqlite3_stmt, idx: c_int, value: i64) c_int;
extern "c" fn sqlite3_bind_null(stmt: *sqlite3_stmt, idx: c_int) c_int;
extern "c" fn sqlite3_column_type(stmt: *sqlite3_stmt, iCol: c_int) c_int;
extern "c" fn sqlite3_column_int64(stmt: *sqlite3_stmt, iCol: c_int) i64;
extern "c" fn sqlite3_column_text(stmt: *sqlite3_stmt, iCol: c_int) ?[*]const u8;
extern "c" fn sqlite3_column_bytes(stmt: *sqlite3_stmt, iCol: c_int) c_int;

pub const Error = error{
    OpenFailed,
    PragmaInitFailed,
    ExecFailed,
    PrepareFailed,
    BindFailed,
    StepFailed,
    Busy,
    ConstraintViolation,
    StateConflict,
    NotFound,
    InvalidEnum,
    InvalidStateTransition,
    InvalidInput,
    ActiveBuildLease,
    PendingOpExists,
    UnsupportedLegacySchema,
    UnsupportedFutureSchema,
    InvariantViolation,
    IoFailed,
    LockFailed,
    OutOfMemory,
};

pub fn sqliteVersion() []const u8 {
    return std.mem.span(sqlite3_libversion());
}

pub fn isThreadsafe() bool {
    return sqlite3_compileoption_used("THREADSAFE=1") != 0;
}

pub fn isLoadExtensionOmitted() bool {
    return sqlite3_compileoption_used("OMIT_LOAD_EXTENSION") != 0;
}

pub fn isFts5Enabled() bool {
    return sqlite3_compileoption_used("ENABLE_FTS5") != 0;
}

const resource_locks_ddl: [:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS resource_locks (
    \\    lock_id INTEGER PRIMARY KEY AUTOINCREMENT, resource_name TEXT NOT NULL,
    \\    count_granted INTEGER NOT NULL CHECK (count_granted > 0), capacity_hint INTEGER NOT NULL CHECK (capacity_hint > 0),
    \\    owner_token TEXT, holder_pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL,
    \\    holder_pgid INTEGER NOT NULL DEFAULT 0, pgid_start_time_ms INTEGER NOT NULL DEFAULT 0,
    \\    acquired_at_ms INTEGER NOT NULL, heartbeat_at_ms INTEGER NOT NULL,
    \\    domain_id TEXT NOT NULL DEFAULT ''
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_resource_locks_name ON resource_locks(resource_name);
    \\CREATE INDEX IF NOT EXISTS idx_resource_locks_pid ON resource_locks(holder_pid, pid_start_time_ms);
    \\CREATE INDEX IF NOT EXISTS idx_resource_locks_owner ON resource_locks(owner_token) WHERE owner_token IS NOT NULL;
;

const host_resources_ddl: [:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS build_slot_leases (
    \\    slot_id INTEGER PRIMARY KEY AUTOINCREMENT, owner_token TEXT,
    \\    holder_pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL,
    \\    holder_pgid INTEGER NOT NULL DEFAULT 0, pgid_start_time_ms INTEGER NOT NULL DEFAULT 0,
    \\    jobs_granted INTEGER NOT NULL CHECK (jobs_granted > 0), mem_budget_mb INTEGER NOT NULL CHECK (mem_budget_mb >= 0),
    \\    acquired_at_ms INTEGER NOT NULL, heartbeat_at_ms INTEGER NOT NULL,
    \\    lease_mode TEXT NOT NULL DEFAULT 'pooled' CHECK (lease_mode IN ('pooled', 'unpooled')),
    \\    domain_id TEXT NOT NULL DEFAULT ''
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_build_slots_pid ON build_slot_leases(holder_pid, pid_start_time_ms);
    \\CREATE INDEX IF NOT EXISTS idx_build_slots_owner ON build_slot_leases(owner_token) WHERE owner_token IS NOT NULL;
++ "\n" ++ resource_locks_ddl ++ "\n" ++
    \\CREATE TABLE IF NOT EXISTS host_resource_allocations (
    \\    pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL,
    \\    owner_token TEXT NOT NULL, slot_key TEXT NOT NULL DEFAULT '', allocated_at_ms INTEGER NOT NULL,
    \\    PRIMARY KEY (pool_name, item_key)
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_host_res_owner ON host_resource_allocations(owner_token);
    \\CREATE TABLE IF NOT EXISTS global_config (key TEXT PRIMARY KEY, value_json TEXT NOT NULL);
;

const steps_ddl: [:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS steps (
    \\    step_id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, node_id TEXT NOT NULL,
    \\    origin_step_id TEXT,
    \\    act TEXT NOT NULL CHECK (act IN ('create', 'snap', 'restore', 'exec', 'export')),
    \\    status TEXT NOT NULL CHECK (status IN ('running', 'done', 'lost')),
    \\    holder_pid INTEGER NOT NULL DEFAULT 0, pid_start_time_ms INTEGER NOT NULL DEFAULT 0,
    \\    before_digest TEXT, after_digest TEXT, snapshot_sha TEXT,
    \\    cmd_preview TEXT, cmd_id TEXT,
    \\    exit_code INTEGER, term_signal INTEGER, jobs_granted INTEGER,
    \\    wait_ms INTEGER, seed_ms INTEGER, run_ms INTEGER, cpu_ms INTEGER,
    \\    max_proc_rss_mb INTEGER, oom_kills_during INTEGER,
    \\    seed_json TEXT, started_at_ms INTEGER NOT NULL, ended_at_ms INTEGER
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_steps_node_time ON steps(node_id, started_at_ms DESC);
    \\CREATE INDEX IF NOT EXISTS idx_steps_node_after ON steps(node_id, act, after_digest);
;

/// Complete schema v2 DDL (`PRAGMA user_version = 5`, 13 tables).
pub const schema_v2_sql: [:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS repos (
    \\    repo_id TEXT PRIMARY KEY, host_root_path TEXT NOT NULL UNIQUE,
    \\    git_dir_path TEXT NOT NULL, ws_root_path TEXT NOT NULL,
    \\    fs_type TEXT NOT NULL CHECK (fs_type IN ('apfs', 'btrfs', 'xfs_reflink', 'bcachefs', 'ext4_fallback', 'loopback_btrfs', 'loopback_xfs')),
    \\    cow_capability TEXT NOT NULL CHECK (cow_capability IN ('clonefile', 'ficlone', 'btrfs_subvol', 'copy_fallback')),
    \\    default_adapters TEXT NOT NULL DEFAULT '[]', default_excludes TEXT NOT NULL DEFAULT '[]',
    \\    created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS workspaces (
    \\    node_id TEXT PRIMARY KEY, repo_id TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
    \\    name TEXT NOT NULL, state TEXT NOT NULL CHECK (state IN ('creating', 'ready', 'deleting', 'corrupted')),
    \\    backend_used TEXT NOT NULL CHECK (backend_used IN ('clonefile', 'ficlone', 'btrfs_subvol', 'copy_fallback')),
    \\    work_path TEXT NOT NULL, ephemeral_root_path TEXT, index_path TEXT NOT NULL,
    \\    base_commit_sha TEXT NOT NULL, cursor_commit_sha TEXT NOT NULL, public_base_sha TEXT,
    \\    next_seq INTEGER NOT NULL DEFAULT 1 CHECK (next_seq >= 1),
    \\    origin_commit_sha TEXT, origin_kind TEXT NOT NULL CHECK (origin_kind IN ('host', 'workspace', 'snapshot', 'pin')),
    \\    origin_source_node_id TEXT, origin_source_name TEXT,
    \\    born_dirty INTEGER NOT NULL DEFAULT 0 CHECK (born_dirty IN (0, 1)),
    \\    host_dirty_state TEXT NOT NULL DEFAULT 'clean' CHECK (host_dirty_state IN ('clean', 'dirty', 'merging', 'rebasing')),
    \\    last_export_ref TEXT, last_export_sha TEXT, last_export_tree_sha TEXT,
    \\    build_generation INTEGER NOT NULL DEFAULT 0 CHECK (build_generation >= 0),
    \\    slot INTEGER CHECK (slot IS NULL OR slot >= 0), host_alloc_token TEXT,
    \\    slot_values_json TEXT NOT NULL DEFAULT '{}',
    \\    created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL,
    \\    metadata_json TEXT NOT NULL DEFAULT '{}'
    \\);
    \\CREATE UNIQUE INDEX IF NOT EXISTS idx_workspaces_repo_name ON workspaces(repo_id, name);
    \\CREATE UNIQUE INDEX IF NOT EXISTS idx_workspaces_repo_slot ON workspaces(repo_id, slot) WHERE slot IS NOT NULL;
    \\CREATE INDEX IF NOT EXISTS idx_workspaces_repo_state ON workspaces(repo_id, state);
    \\CREATE TABLE IF NOT EXISTS snapshot_cache (
    \\    node_id TEXT NOT NULL REFERENCES workspaces(node_id) ON DELETE CASCADE,
    \\    seq INTEGER NOT NULL CHECK (seq >= 0), git_commit_sha TEXT NOT NULL,
    \\    kind TEXT NOT NULL CHECK (kind IN ('base', 'snap')), parent_commit_sha TEXT,
    \\    message TEXT NOT NULL DEFAULT '', files_changed INTEGER NOT NULL DEFAULT 0 CHECK (files_changed >= 0),
    \\    born_dirty INTEGER NOT NULL DEFAULT 0 CHECK (born_dirty IN (0, 1)),
    \\    created_at_ms INTEGER NOT NULL, PRIMARY KEY (node_id, seq)
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_snapshot_cache_sha ON snapshot_cache(node_id, git_commit_sha);
    \\CREATE TABLE IF NOT EXISTS node_policy_map (
    \\    node_id TEXT NOT NULL REFERENCES workspaces(node_id) ON DELETE CASCADE, rel_path TEXT NOT NULL,
    \\    entry_kind TEXT NOT NULL CHECK (entry_kind IN ('dir', 'file', 'symlink', 'pattern')),
    \\    policy TEXT NOT NULL CHECK (policy IN ('cow', 'excluded_git', 'ephemeral', 'fallback_copy', 'shared_cache')),
    \\    placement TEXT NOT NULL DEFAULT 'in_work_tree' CHECK (placement IN ('in_work_tree', 'external_dir')),
    \\    seed_mode TEXT NOT NULL DEFAULT 'empty' CHECK (seed_mode IN ('empty', 'cow_from_parent', 'cow_from_warm_base')),
    \\    source_rule TEXT NOT NULL, bytes_hint INTEGER NOT NULL DEFAULT 0 CHECK (bytes_hint >= 0),
    \\    PRIMARY KEY (node_id, rel_path)
    \\);
    \\CREATE TABLE IF NOT EXISTS node_seed_entries (
    \\    node_id TEXT NOT NULL REFERENCES workspaces(node_id) ON DELETE CASCADE, rel_path TEXT NOT NULL,
    \\    origin TEXT NOT NULL CHECK (origin IN ('host_ignored', 'parent_inherited')),
    \\    entry_kind TEXT NOT NULL CHECK (entry_kind IN ('file', 'symlink', 'dir')),
    \\    size_bytes INTEGER CHECK (size_bytes IS NULL OR size_bytes >= 0),
    \\    mtime_ns INTEGER NOT NULL, mode INTEGER NOT NULL, sha256 TEXT,
    \\    PRIMARY KEY (node_id, rel_path)
    \\);
    \\CREATE TABLE IF NOT EXISTS project_slot_allocations (
    \\    pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL,
    \\    node_id TEXT NOT NULL, slot_key TEXT NOT NULL DEFAULT '', allocated_at_ms INTEGER NOT NULL,
    \\    PRIMARY KEY (pool_name, item_key)
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_proj_slot_alloc_node ON project_slot_allocations(node_id);
++ "\n" ++ host_resources_ddl ++ "\n" ++
    \\CREATE TABLE IF NOT EXISTS op_journal (
    \\    op_id TEXT PRIMARY KEY, repo_id TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
    \\    node_id TEXT, op_type TEXT NOT NULL CHECK (op_type IN ('init', 'create', 'snap', 'restore', 'export', 'rm', 'gc', 'warm', 'doctor', 'pool')),
    \\    step TEXT NOT NULL, status TEXT NOT NULL CHECK (status IN ('pending', 'committed', 'aborted', 'needs_doctor')),
    \\    payload_json TEXT NOT NULL DEFAULT '{}', pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL DEFAULT 0,
    \\    started_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, error_message TEXT
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_op_journal_status ON op_journal(status, updated_at_ms);
    \\CREATE INDEX IF NOT EXISTS idx_op_journal_node ON op_journal(node_id, started_at_ms DESC) WHERE node_id IS NOT NULL;
    \\CREATE UNIQUE INDEX IF NOT EXISTS idx_op_journal_node_pending ON op_journal(node_id) WHERE status = 'pending' AND node_id IS NOT NULL;
    \\CREATE TABLE IF NOT EXISTS deleted_workspaces (
    \\    node_id TEXT PRIMARY KEY, repo_id TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
    \\    name TEXT NOT NULL, origin_commit_sha TEXT,
    \\    origin_kind TEXT NOT NULL CHECK (origin_kind IN ('host', 'workspace', 'snapshot', 'pin')),
    \\    origin_source_node_id TEXT, origin_source_name TEXT, base_commit_sha TEXT NOT NULL,
    \\    last_cursor_commit_sha TEXT, last_export_ref TEXT, last_export_sha TEXT,
    \\    born_dirty INTEGER NOT NULL DEFAULT 0 CHECK (born_dirty IN (0, 1)),
    \\    discarded_unexported INTEGER NOT NULL DEFAULT 0 CHECK (discarded_unexported IN (0, 1)),
    \\    slot_released INTEGER, created_at_ms INTEGER NOT NULL, deleted_at_ms INTEGER NOT NULL, deleted_by_op_id TEXT
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_deleted_workspaces_repo_name ON deleted_workspaces(repo_id, name, deleted_at_ms DESC);
++ "\n" ++ steps_ddl;

fn mapStepError(rc: c_int) Error {
    return switch (rc & 0xff) {
        SQLITE_BUSY, SQLITE_LOCKED => error.Busy,
        SQLITE_CONSTRAINT => error.ConstraintViolation,
        else => error.StepFailed,
    };
}

/// Prepared statement wrapper with strict parameter binding (1-indexed) and typed column accessors (0-indexed).
pub const Stmt = struct {
    handle: *sqlite3_stmt,

    pub fn prepare(db: *Db, sql: [:0]const u8) Error!Stmt {
        var handle: ?*sqlite3_stmt = null;
        const rc = sqlite3_prepare_v2(db.handle, sql.ptr, @intCast(sql.len), &handle, null);
        if (rc != SQLITE_OK or handle == null) {
            return switch (rc & 0xff) {
                SQLITE_BUSY, SQLITE_LOCKED => error.Busy,
                else => error.PrepareFailed,
            };
        }
        return .{ .handle = handle.? };
    }

    pub fn deinit(self: *Stmt) void {
        _ = sqlite3_finalize(self.handle);
    }

    pub fn reset(self: *Stmt) Error!void {
        if (sqlite3_reset(self.handle) != SQLITE_OK) return error.StepFailed;
    }

    pub fn clearBindings(self: *Stmt) Error!void {
        if (sqlite3_clear_bindings(self.handle) != SQLITE_OK) return error.BindFailed;
    }

    pub fn bindText(self: *Stmt, col: c_int, value: []const u8) Error!void {
        const len_c = std.math.cast(c_int, value.len) orelse return error.InvalidInput;
        const ptr: [*]const u8 = if (value.len == 0) "" else value.ptr;
        if (sqlite3_bind_text(self.handle, col, ptr, len_c, SQLITE_TRANSIENT) != SQLITE_OK) return error.BindFailed;
    }

    pub fn bindOptText(self: *Stmt, col: c_int, value: ?[]const u8) Error!void {
        return if (value) |v| self.bindText(col, v) else self.bindNull(col);
    }

    pub fn bindInt64(self: *Stmt, col: c_int, value: i64) Error!void {
        if (sqlite3_bind_int64(self.handle, col, value) != SQLITE_OK) return error.BindFailed;
    }

    pub fn bindOptInt64(self: *Stmt, col: c_int, value: ?i64) Error!void {
        return if (value) |v| self.bindInt64(col, v) else self.bindNull(col);
    }

    pub fn bindNull(self: *Stmt, col: c_int) Error!void {
        if (sqlite3_bind_null(self.handle, col) != SQLITE_OK) return error.BindFailed;
    }

    pub fn step(self: *Stmt) Error!bool {
        const rc = sqlite3_step(self.handle);
        if (rc == SQLITE_ROW) return true;
        if (rc == SQLITE_DONE) return false;
        return mapStepError(rc);
    }

    pub fn execDone(self: *Stmt) Error!void {
        if (try self.step()) return error.StepFailed;
    }

    pub fn columnType(self: *const Stmt, col: c_int) c_int {
        return sqlite3_column_type(self.handle, col);
    }

    pub fn columnIsNull(self: *const Stmt, col: c_int) bool {
        return self.columnType(col) == SQLITE_NULL;
    }

    pub fn columnInt64(self: *const Stmt, col: c_int) i64 {
        return sqlite3_column_int64(self.handle, col);
    }

    pub fn columnOptInt64(self: *const Stmt, col: c_int) ?i64 {
        return if (self.columnIsNull(col)) null else sqlite3_column_int64(self.handle, col);
    }

    pub fn columnText(self: *const Stmt, col: c_int) []const u8 {
        if (self.columnIsNull(col)) return "";
        const ptr = sqlite3_column_text(self.handle, col) orelse return "";
        return ptr[0..@intCast(sqlite3_column_bytes(self.handle, col))];
    }

    pub fn columnTextDupe(self: *const Stmt, allocator: std.mem.Allocator, col: c_int) Error![]u8 {
        if (self.columnIsNull(col)) return error.InvalidInput;
        const ptr = sqlite3_column_text(self.handle, col) orelse return try allocator.dupe(u8, "");
        return try allocator.dupe(u8, ptr[0..@intCast(sqlite3_column_bytes(self.handle, col))]);
    }

    pub fn columnOptTextDupe(self: *const Stmt, allocator: std.mem.Allocator, col: c_int) Error!?[]u8 {
        if (self.columnIsNull(col)) return null;
        const ptr = sqlite3_column_text(self.handle, col) orelse return null;
        return try allocator.dupe(u8, ptr[0..@intCast(sqlite3_column_bytes(self.handle, col))]);
    }
};

// ---------------------------------------------------------------------------
// Zero-disk-write read-only WAL VFS ("metafs-ro-wal")
// Coordinates via parent read-only SHM (`?readonly_shm=1` + `F_RDLCK`) when a
// live writer holds `<db>-shm`, and falls back to private 32KB heap SHM pages
// for offline / `0o555` / missing-`-shm` / `euid == 0` DBs with zero writes.
// ---------------------------------------------------------------------------

fn isRootEuid() bool {
    const os_tag = @import("builtin").os.tag;
    if (comptime os_tag == .linux) return std.os.linux.geteuid() == 0;
    if (comptime os_tag == .windows) return false;
    return if (@hasDecl(std.c, "geteuid")) std.c.geteuid() == 0 else false;
}

const StatNoFollowResult = enum { regular_file, absent, invalid_or_error };

fn statNoFollow(path_z: [*:0]const u8) StatNoFollowResult {
    const os_tag = @import("builtin").os.tag;
    if (comptime os_tag == .linux) {
        var sx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, path_z, std.os.linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &sx);
        return switch (std.os.linux.errno(rc)) {
            .SUCCESS => if ((@as(u32, sx.mode) & std.os.linux.S.IFMT) == std.os.linux.S.IFREG) .regular_file else .invalid_or_error,
            .NOENT => .absent,
            else => .invalid_or_error,
        };
    }
    if (comptime os_tag != .windows) {
        var cst: std.c.Stat = undefined;
        std.c._errno().* = 0;
        if (std.c.fstatat(std.c.AT.FDCWD, path_z, &cst, std.c.AT.SYMLINK_NOFOLLOW) == 0) {
            return if ((cst.mode & std.c.S.IFMT) == std.c.S.IFREG) .regular_file else .invalid_or_error;
        }
        return if (std.c._errno().* == @intFromEnum(std.c.E.NOENT)) .absent else .invalid_or_error;
    }
    return .regular_file;
}

const ro_wal_vfs_name: [:0]const u8 = "metafs-ro-wal";
const ro_shm_uninit: u8 = 0;
const ro_shm_parent: u8 = 1;
const ro_shm_heap: u8 = 2;

const RoWalFile = extern struct {
    base: sqlite3_file,
    shm_regions: ?[*]?[*]u8,
    shm_region_count: c_int,
    shm_region_size: c_int,
    lock_level: c_int,
    shm_shared_mask: u16,
    shm_excl_mask: u16,
    shm_mode: u8,
    virtual_empty_wal: u8,

    const parent_offset: usize = std.mem.alignForward(usize, @sizeOf(RoWalFile), 16);

    inline fn fromBase(pFile: *sqlite3_file) *RoWalFile {
        return @ptrCast(@alignCast(pFile));
    }

    inline fn parentFile(self: *RoWalFile) *sqlite3_file {
        return @ptrFromInt(@intFromPtr(self) + parent_offset);
    }

    inline fn subMethods(self: *RoWalFile) ?*const sqlite3_io_methods {
        return if (self.virtual_empty_wal == 0) self.parentFile().pMethods else null;
    }

    fn freeHeapShm(self: *RoWalFile) void {
        if (self.shm_regions) |regions| {
            const count: usize = if (self.shm_region_count > 0) @intCast(self.shm_region_count) else 0;
            for (0..count) |idx| if (regions[idx]) |page| sqlite3_free(page);
            sqlite3_free(@ptrCast(regions));
            self.shm_regions = null;
        }
        self.shm_region_count = 0;
        self.shm_region_size = 0;
        self.shm_shared_mask = 0;
        self.shm_excl_mask = 0;
    }
};

fn roWalIoClose(pFile: *sqlite3_file) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    const pSub = self.parentFile();
    if (self.shm_mode == ro_shm_parent) {
        if (pSub.pMethods) |pm| if (pm.xShmUnmap) |unmap_fn| {
            _ = unmap_fn(pSub, 0);
        };
        self.shm_mode = ro_shm_uninit;
    }
    self.freeHeapShm();
    if (self.virtual_empty_wal != 0) return SQLITE_OK;
    var rc: c_int = SQLITE_OK;
    if (pSub.pMethods) |pm| {
        if (pm.xClose) |close_fn| rc = close_fn(pSub);
        pSub.pMethods = null;
    }
    return rc;
}

fn roWalIoRead(pFile: *sqlite3_file, zBuf: *anyopaque, iAmt: c_int, iOfst: i64) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (iAmt <= 0) return SQLITE_OK;
    if (iOfst < 0) return SQLITE_IOERR;
    if (self.virtual_empty_wal != 0) {
        @memset(@as([*]u8, @ptrCast(zBuf))[0..@intCast(iAmt)], 0);
        return SQLITE_IOERR_SHORT_READ;
    }
    const pm = self.subMethods() orelse return SQLITE_IOERR;
    return (pm.xRead orelse return SQLITE_IOERR)(self.parentFile(), zBuf, iAmt, iOfst);
}

fn roWalIoWrite(_: *sqlite3_file, _: *const anyopaque, _: c_int, _: i64) callconv(.c) c_int {
    return SQLITE_READONLY;
}

fn roWalIoTruncate(_: *sqlite3_file, _: i64) callconv(.c) c_int {
    return SQLITE_READONLY;
}

fn roWalIoSync(_: *sqlite3_file, _: c_int) callconv(.c) c_int {
    return SQLITE_OK;
}

fn roWalIoFileSize(pFile: *sqlite3_file, pSize: *i64) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.virtual_empty_wal != 0) {
        pSize.* = 0;
        return SQLITE_OK;
    }
    const pm = self.subMethods() orelse return SQLITE_IOERR;
    return (pm.xFileSize orelse return SQLITE_IOERR)(self.parentFile(), pSize);
}

fn roWalIoLock(pFile: *sqlite3_file, eLock: c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (eLock > SQLITE_LOCK_SHARED) return SQLITE_BUSY;
    if (self.subMethods()) |pm| if (pm.xLock) |lock_fn| {
        const rc = lock_fn(self.parentFile(), eLock);
        if (rc != SQLITE_OK) return rc;
    };
    if (eLock > self.lock_level) self.lock_level = eLock;
    return SQLITE_OK;
}

fn roWalIoUnlock(pFile: *sqlite3_file, eLock: c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.subMethods()) |pm| if (pm.xUnlock) |unlock_fn| {
        const rc = unlock_fn(self.parentFile(), eLock);
        if (rc != SQLITE_OK) return rc;
    };
    if (eLock < self.lock_level) self.lock_level = @max(eLock, SQLITE_LOCK_NONE);
    return SQLITE_OK;
}

fn roWalIoCheckReservedLock(pFile: *sqlite3_file, pResOut: *c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.subMethods()) |pm| if (pm.xCheckReservedLock) |chk_fn| return chk_fn(self.parentFile(), pResOut);
    pResOut.* = 0;
    return SQLITE_OK;
}

fn roWalIoFileControl(pFile: *sqlite3_file, op: c_int, pArg: ?*anyopaque) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    switch (op) {
        SQLITE_FCNTL_LOCKSTATE => if (pArg) |arg| {
            @as(*c_int, @ptrCast(@alignCast(arg))).* = self.lock_level;
            return SQLITE_OK;
        },
        SQLITE_FCNTL_PERSIST_WAL => {
            if (pArg) |arg| {
                const val: *c_int = @ptrCast(@alignCast(arg));
                if (val.* < 0) val.* = 1;
            }
            return SQLITE_OK;
        },
        SQLITE_FCNTL_HAS_MOVED => if (pArg) |arg| {
            @as(*c_int, @ptrCast(@alignCast(arg))).* = 0;
            return SQLITE_OK;
        },
        SQLITE_FCNTL_LAST_ERRNO, SQLITE_FCNTL_NULL_IO => {
            if (self.subMethods()) |pm| if (pm.xFileControl) |fc_fn| return fc_fn(self.parentFile(), op, pArg);
        },
        else => {},
    }
    return SQLITE_NOTFOUND;
}

fn roWalIoSectorSize(pFile: *sqlite3_file) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.subMethods()) |pm| if (pm.xSectorSize) |ss_fn| return ss_fn(self.parentFile());
    return 4096;
}

fn roWalIoDeviceCharacteristics(pFile: *sqlite3_file) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.subMethods()) |pm| if (pm.xDeviceCharacteristics) |dc_fn| {
        return dc_fn(self.parentFile()) & ~SQLITE_IOCAP_IMMUTABLE;
    };
    return 0;
}

fn roWalIoShmMap(pFile: *sqlite3_file, iRegion: c_int, szRegion: c_int, bExtend: c_int, pp: *?*volatile anyopaque) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    pp.* = null;
    if (iRegion < 0 or szRegion <= 0) return SQLITE_IOERR;

    if (self.shm_mode == ro_shm_uninit) {
        if (self.virtual_empty_wal == 0 and !isRootEuid()) {
            const pSub = self.parentFile();
            if (pSub.pMethods) |pm| if (pm.xShmMap) |sub_map| {
                const rc = sub_map(pSub, iRegion, szRegion, 0, pp);
                if ((rc == SQLITE_OK or rc == SQLITE_READONLY) and pp.* != null) {
                    self.shm_mode = ro_shm_parent;
                    return SQLITE_READONLY;
                }
                if (pm.xShmUnmap) |unmap_fn| _ = unmap_fn(pSub, 0);
                if ((rc & 0xff) == SQLITE_BUSY or (rc & 0xff) == SQLITE_NOMEM) return rc;
            };
        }
        self.shm_mode = ro_shm_heap;
    } else if (self.shm_mode == ro_shm_parent) {
        const pm = self.subMethods() orelse return SQLITE_IOERR;
        const rc = (pm.xShmMap orelse return SQLITE_IOERR)(self.parentFile(), iRegion, szRegion, 0, pp);
        if (rc == SQLITE_OK or rc == SQLITE_READONLY) {
            return if (pp.* != null) SQLITE_READONLY else if (iRegion == 0) SQLITE_BUSY else SQLITE_IOERR_SHMSIZE;
        }
        return rc;
    }

    if (self.shm_region_size == 0) self.shm_region_size = szRegion else if (self.shm_region_size != szRegion) return SQLITE_IOERR;
    if (iRegion >= self.shm_region_count) {
        if (bExtend == 0) return SQLITE_OK;
        const old_count: usize = if (self.shm_region_count > 0) @intCast(self.shm_region_count) else 0;
        const new_count: usize = @as(usize, @intCast(iRegion)) + 1;
        const raw_arr = sqlite3_realloc64(@ptrCast(self.shm_regions), @intCast(new_count * @sizeOf(?[*]u8))) orelse return SQLITE_NOMEM;
        const arr: [*]?[*]u8 = @ptrCast(@alignCast(raw_arr));
        for (old_count..new_count) |idx| arr[idx] = null;
        self.shm_regions = arr;

        const page_bytes: usize = @intCast(szRegion);
        for (old_count..new_count) |idx| {
            const raw_page = sqlite3_malloc64(@intCast(page_bytes)) orelse {
                for (old_count..idx) |c_idx| if (arr[c_idx]) |pg| {
                    sqlite3_free(pg);
                    arr[c_idx] = null;
                };
                return SQLITE_NOMEM;
            };
            const page_ptr: [*]u8 = @ptrCast(raw_page);
            @memset(page_ptr[0..page_bytes], 0);
            arr[idx] = page_ptr;
        }
        self.shm_region_count = @intCast(new_count);
    }

    const regions = self.shm_regions orelse return SQLITE_IOERR;
    pp.* = @ptrCast(regions[@intCast(iRegion)] orelse return SQLITE_IOERR);
    return SQLITE_OK;
}

fn roWalIoShmLock(pFile: *sqlite3_file, offset: c_int, n: c_int, flags: c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.shm_mode == ro_shm_parent) {
        if ((flags & SQLITE_SHM_EXCLUSIVE) != 0) return if ((flags & SQLITE_SHM_LOCK) != 0) SQLITE_BUSY else SQLITE_OK;
        const pm = self.subMethods() orelse return SQLITE_IOERR;
        return (pm.xShmLock orelse return SQLITE_IOERR)(self.parentFile(), offset, n, flags);
    }
    if (offset < 0 or n <= 0 or offset + n > SQLITE_SHM_NLOCK) return SQLITE_IOERR;
    const mask: u16 = ((@as(u16, 1) << @intCast(@as(u5, @intCast(n)))) - 1) << @as(u4, @intCast(offset));
    if ((flags & SQLITE_SHM_UNLOCK) != 0) {
        if ((flags & SQLITE_SHM_EXCLUSIVE) != 0) self.shm_excl_mask &= ~mask;
        if ((flags & SQLITE_SHM_SHARED) != 0) self.shm_shared_mask &= ~mask;
        return SQLITE_OK;
    }
    if ((flags & SQLITE_SHM_LOCK) != 0) {
        if ((flags & SQLITE_SHM_EXCLUSIVE) != 0) {
            if (((self.shm_excl_mask | self.shm_shared_mask) & mask) != 0) return SQLITE_BUSY;
            self.shm_excl_mask |= mask;
            return SQLITE_OK;
        }
        if ((flags & SQLITE_SHM_SHARED) != 0) {
            if ((self.shm_excl_mask & mask) != 0) return SQLITE_BUSY;
            self.shm_shared_mask |= mask;
            return SQLITE_OK;
        }
    }
    return SQLITE_IOERR;
}

fn roWalIoShmBarrier(pFile: *sqlite3_file) callconv(.c) void {
    const self = RoWalFile.fromBase(pFile);
    if (self.shm_mode == ro_shm_parent) {
        if (self.subMethods()) |pm| if (pm.xShmBarrier) |bar_fn| return bar_fn(self.parentFile());
    }
    var fence_word: u8 = 0;
    _ = @atomicRmw(u8, &fence_word, .Xchg, 1, .seq_cst);
}

fn roWalIoShmUnmap(pFile: *sqlite3_file, _: c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.shm_mode == ro_shm_parent) {
        const pSub = self.parentFile();
        self.shm_mode = ro_shm_uninit;
        self.freeHeapShm();
        if (pSub.pMethods) |pm| if (pm.xShmUnmap) |unmap_fn| return unmap_fn(pSub, 0);
        return SQLITE_OK;
    }
    self.freeHeapShm();
    if (self.shm_mode == ro_shm_heap) self.shm_mode = ro_shm_uninit;
    return SQLITE_OK;
}

const ro_wal_io_methods: sqlite3_io_methods = .{
    .iVersion = 2,
    .xClose = roWalIoClose,
    .xRead = roWalIoRead,
    .xWrite = roWalIoWrite,
    .xTruncate = roWalIoTruncate,
    .xSync = roWalIoSync,
    .xFileSize = roWalIoFileSize,
    .xLock = roWalIoLock,
    .xUnlock = roWalIoUnlock,
    .xCheckReservedLock = roWalIoCheckReservedLock,
    .xFileControl = roWalIoFileControl,
    .xSectorSize = roWalIoSectorSize,
    .xDeviceCharacteristics = roWalIoDeviceCharacteristics,
    .xShmMap = roWalIoShmMap,
    .xShmLock = roWalIoShmLock,
    .xShmBarrier = roWalIoShmBarrier,
    .xShmUnmap = roWalIoShmUnmap,
};

inline fn roWalParentVfs(pVfs: *sqlite3_vfs) *sqlite3_vfs {
    return @ptrCast(@alignCast(pVfs.pAppData.?));
}

fn finishVirtualEmptyWalOpen(self: *RoWalFile, ro_flags: c_int, pOutFlags: ?*c_int) c_int {
    self.virtual_empty_wal = 1;
    if (pOutFlags) |out| out.* = ro_flags;
    self.base.pMethods = &ro_wal_io_methods;
    return SQLITE_OK;
}

fn roWalVfsOpen(pVfs: *sqlite3_vfs, zName: ?[*:0]const u8, pFile: *sqlite3_file, flags: c_int, pOutFlags: ?*c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    self.* = std.mem.zeroes(RoWalFile);
    const pSub = self.parentFile();
    pSub.pMethods = null;

    const name_z = zName orelse return SQLITE_CANTOPEN;
    if ((flags & (SQLITE_OPEN_MAIN_DB | SQLITE_OPEN_WAL | SQLITE_OPEN_MAIN_JOURNAL)) == 0) return SQLITE_CANTOPEN;

    const is_wal = (flags & SQLITE_OPEN_WAL) != 0;
    const ro_flags = (flags & ~(SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_EXCLUSIVE | SQLITE_OPEN_DELETEONCLOSE)) | SQLITE_OPEN_READONLY;

    switch (statNoFollow(name_z)) {
        .regular_file => {},
        .absent => return if (is_wal) finishVirtualEmptyWalOpen(self, ro_flags, pOutFlags) else SQLITE_CANTOPEN,
        .invalid_or_error => return SQLITE_CANTOPEN,
    }

    const parent = roWalParentVfs(pVfs);
    const open_fn = parent.xOpen orelse return SQLITE_CANTOPEN;
    var sub_out: c_int = 0;
    var rc = open_fn(parent, name_z, pSub, ro_flags, &sub_out);
    if (rc == SQLITE_CANTOPEN and is_wal) {
        if (pSub.pMethods) |pm| {
            if (pm.xClose) |close_fn| _ = close_fn(pSub);
            pSub.pMethods = null;
        }
        switch (statNoFollow(name_z)) {
            .absent => return finishVirtualEmptyWalOpen(self, ro_flags, pOutFlags),
            .regular_file => rc = open_fn(parent, name_z, pSub, ro_flags, &sub_out),
            .invalid_or_error => return SQLITE_CANTOPEN,
        }
    }
    if (rc != SQLITE_OK) {
        if (pSub.pMethods) |pm| {
            if (pm.xClose) |close_fn| _ = close_fn(pSub);
            pSub.pMethods = null;
        }
        return rc;
    }

    if (pOutFlags) |out| out.* = (sub_out & ~SQLITE_OPEN_READWRITE) | SQLITE_OPEN_READONLY;
    self.base.pMethods = &ro_wal_io_methods;
    return SQLITE_OK;
}

fn roWalVfsDelete(_: *sqlite3_vfs, _: [*:0]const u8, _: c_int) callconv(.c) c_int {
    return SQLITE_IOERR_DELETE;
}

fn roWalVfsAccess(pVfs: *sqlite3_vfs, zName: [*:0]const u8, flags: c_int, pResOut: *c_int) callconv(.c) c_int {
    if (flags == SQLITE_ACCESS_READWRITE) {
        pResOut.* = 0;
        return SQLITE_OK;
    }
    if (flags == SQLITE_ACCESS_EXISTS) {
        pResOut.* = if (statNoFollow(zName) == .absent) 0 else 1;
        return SQLITE_OK;
    }
    const parent = roWalParentVfs(pVfs);
    return (parent.xAccess orelse return SQLITE_IOERR)(parent, zName, flags, pResOut);
}

fn roWalVfsFullPathname(pVfs: *sqlite3_vfs, zName: [*:0]const u8, nOut: c_int, zOut: [*]u8) callconv(.c) c_int {
    const parent = roWalParentVfs(pVfs);
    return (parent.xFullPathname orelse return SQLITE_CANTOPEN)(parent, zName, nOut, zOut);
}

var ro_wal_vfs_instance: sqlite3_vfs = undefined;
var ro_wal_vfs_state: std.atomic.Value(u8) = .init(0);

fn ensureRoWalVfsRegistered() Error!void {
    while (true) {
        const st = ro_wal_vfs_state.load(.acquire);
        if (st == 2) return;
        if (st == 0 and ro_wal_vfs_state.cmpxchgWeak(0, 1, .acq_rel, .acquire) == null) {
            errdefer ro_wal_vfs_state.store(0, .release);
            if (sqlite3_initialize() != SQLITE_OK) return error.OpenFailed;
            const parent = sqlite3_vfs_find("unix") orelse sqlite3_vfs_find(null) orelse return error.OpenFailed;
            const has_time64 = parent.iVersion >= 2 and parent.xCurrentTimeInt64 != null;
            ro_wal_vfs_instance = .{
                .iVersion = if (has_time64) 2 else 1,
                .szOsFile = @intCast(RoWalFile.parent_offset + @as(usize, @intCast(parent.szOsFile))),
                .mxPathname = parent.mxPathname,
                .pNext = null,
                .zName = ro_wal_vfs_name.ptr,
                .pAppData = parent,
                .xOpen = roWalVfsOpen,
                .xDelete = roWalVfsDelete,
                .xAccess = roWalVfsAccess,
                .xFullPathname = roWalVfsFullPathname,
                .xDlOpen = parent.xDlOpen,
                .xDlError = parent.xDlError,
                .xDlSym = parent.xDlSym,
                .xDlClose = parent.xDlClose,
                .xRandomness = parent.xRandomness,
                .xSleep = parent.xSleep,
                .xCurrentTime = parent.xCurrentTime,
                .xGetLastError = parent.xGetLastError,
                .xCurrentTimeInt64 = if (has_time64) parent.xCurrentTimeInt64 else null,
            };
            if (sqlite3_vfs_register(&ro_wal_vfs_instance, 0) != SQLITE_OK) return error.OpenFailed;
            ro_wal_vfs_state.store(2, .release);
            return;
        }
        std.atomic.spinLoopHint();
    }
}

fn sqliteUriEncodedLen(path: []const u8, query_suffix: []const u8) usize {
    var needed: usize = "file:".len + query_suffix.len + 1;
    for (path) |ch| needed += switch (ch) {
        '%', '?', '#', ' ' => 3,
        else => 1,
    };
    return needed;
}

fn writeSqliteFileUriZ(dst: [*]u8, path: []const u8, query_suffix: []const u8) void {
    var pos: usize = 0;
    @memcpy(dst[pos .. pos + 5], "file:");
    pos += 5;
    for (path) |ch| {
        const esc: []const u8 = switch (ch) {
            '%' => "%25",
            '?' => "%3F",
            '#' => "%23",
            ' ' => "%20",
            else => {
                dst[pos] = ch;
                pos += 1;
                continue;
            },
        };
        @memcpy(dst[pos .. pos + 3], esc);
        pos += 3;
    }
    @memcpy(dst[pos .. pos + query_suffix.len], query_suffix);
    dst[pos + query_suffix.len] = 0;
}

pub const Db = struct {
    handle: *sqlite3,

    pub const resource_locks_schema_sql: [:0]const u8 = resource_locks_ddl;
    pub const host_resources_schema_sql: [:0]const u8 = host_resources_ddl;
    pub const steps_schema_sql: [:0]const u8 = steps_ddl;

    fn openRaw(filename: [*:0]const u8, flags: c_int, vfs: ?[*:0]const u8) Error!Db {
        var handle: ?*sqlite3 = null;
        const rc = sqlite3_open_v2(filename, &handle, flags, vfs);
        if (rc != SQLITE_OK or handle == null) {
            if (handle) |h| _ = sqlite3_close_v2(h);
            return error.OpenFailed;
        }
        return .{ .handle = handle.? };
    }

    fn verifyBusyTimeoutAndQueryOnly(self: *Db, with_busy_timeout: bool, mem_temp_store: bool) Error!void {
        if (with_busy_timeout) {
            self.exec("PRAGMA busy_timeout = 5000;") catch return error.PragmaInitFailed;
            if ((self.queryInt("PRAGMA busy_timeout;") catch return error.PragmaInitFailed) != 5000) return error.PragmaInitFailed;
        }
        if (mem_temp_store) self.exec("PRAGMA temp_store = MEMORY;") catch return error.PragmaInitFailed;
        self.exec("PRAGMA query_only = ON;") catch return error.PragmaInitFailed;
        if ((self.queryInt("PRAGMA query_only;") catch return error.PragmaInitFailed) != 1) return error.PragmaInitFailed;
    }

    pub fn openMemory() Error!Db {
        var db = try openRaw(":memory:", SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_MEMORY, null);
        errdefer db.close();
        try db.initConnectionPragmas(false);
        return db;
    }

    pub fn openFile(path: [:0]const u8) Error!Db {
        var db = try openRaw(path.ptr, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, null);
        errdefer db.close();
        try db.initConnectionPragmas(true);
        return db;
    }

    pub fn openFileReadOnly(path: [:0]const u8) Error!Db {
        var db = try openRaw(path.ptr, SQLITE_OPEN_READONLY, null);
        errdefer db.close();
        try db.verifyBusyTimeoutAndQueryOnly(true, false);
        return db;
    }

    fn buildSqliteFileUriZ(allocator: std.mem.Allocator, path: []const u8, query_suffix: []const u8) Error![:0]u8 {
        const buf = allocator.allocSentinel(u8, sqliteUriEncodedLen(path, query_suffix) - 1, 0) catch return error.OpenFailed;
        writeSqliteFileUriZ(buf.ptr, path, query_suffix);
        return buf;
    }

    pub fn openFileReadOnlyImmutable(allocator: std.mem.Allocator, path: []const u8) Error!Db {
        const uri_z = try buildSqliteFileUriZ(allocator, path, "?immutable=1");
        defer allocator.free(uri_z);
        var db = try openRaw(uri_z.ptr, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, null);
        errdefer db.close();
        try db.verifyBusyTimeoutAndQueryOnly(false, false);
        return db;
    }

    fn openRoWalUriZ(uri_ptr: [*:0]const u8) Error!Db {
        try ensureRoWalVfsRegistered();
        var db = try openRaw(uri_ptr, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, ro_wal_vfs_name.ptr);
        errdefer db.close();
        _ = sqlite3_db_config(db.handle, SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
        try db.verifyBusyTimeoutAndQueryOnly(true, true);
        return db;
    }

    pub fn openFileReadOnlyHeapWal(path_z: [:0]const u8) Error!Db {
        const suffix = "?readonly_shm=1";
        const raw = sqlite3_malloc64(@intCast(sqliteUriEncodedLen(path_z, suffix))) orelse return error.OutOfMemory;
        defer sqlite3_free(raw);
        const buf: [*]u8 = @ptrCast(raw);
        writeSqliteFileUriZ(buf, path_z, suffix);
        return openRoWalUriZ(@ptrCast(buf));
    }

    pub fn walFileHasFramesOrUncertain(allocator: std.mem.Allocator, io: std.Io, path_plain: []const u8) Error!bool {
        const wal_path = std.fmt.allocPrint(allocator, "{s}-wal", .{path_plain}) catch return error.OutOfMemory;
        defer allocator.free(wal_path);
        return if (std.Io.Dir.cwd().statFile(io, wal_path, .{ .follow_symlinks = false })) |wal_st|
            wal_st.kind != .file or wal_st.size > 0
        else |err| switch (err) {
            error.FileNotFound => false,
            else => true,
        };
    }

    pub const ReadOnlyOpenResult = struct {
        db: Db,
        degraded_immutable: bool,
    };

    fn openFileReadOnlyWithWalRequired(allocator: std.mem.Allocator, path_plain: []const u8) Error!ReadOnlyOpenResult {
        const uri_z = try buildSqliteFileUriZ(allocator, path_plain, "?readonly_shm=1");
        defer allocator.free(uri_z);
        var db = try openRoWalUriZ(uri_z.ptr);
        errdefer db.close();
        _ = db.getUserVersion() catch |err| {
            return if (err == error.OutOfMemory or err == error.Busy) err else error.OpenFailed;
        };
        return .{ .db = db, .degraded_immutable = false };
    }

    pub fn openFileReadOnlyAuto(
        allocator: std.mem.Allocator,
        io: std.Io,
        path_z: [:0]const u8,
        path_plain: []const u8,
        prefer_immutable_when_no_wal: bool,
    ) Error!ReadOnlyOpenResult {
        const wal_path = std.fmt.allocPrint(allocator, "{s}-wal", .{path_plain}) catch return error.OutOfMemory;
        defer allocator.free(wal_path);
        var wal_non_regular = false;
        const wal_has_frames = if (std.Io.Dir.cwd().statFile(io, wal_path, .{ .follow_symlinks = false })) |wal_st| blk: {
            if (wal_st.kind != .file) wal_non_regular = true;
            break :blk wal_st.kind != .file or wal_st.size > 0;
        } else |err| switch (err) {
            error.FileNotFound => false,
            else => true,
        };
        if (wal_non_regular) return error.OpenFailed;

        const parent_dir = std.Io.Dir.path.dirname(path_plain) orelse ".";
        const dir_writable = if (std.Io.Dir.cwd().access(io, parent_dir, .{ .write = true })) |_| true else |_| false;

        if (prefer_immutable_when_no_wal) {
            if (wal_has_frames) return openFileReadOnlyWithWalRequired(allocator, path_plain);
            const shm_exists = blk_shm: {
                const shm_path = std.fmt.allocPrint(allocator, "{s}-shm", .{path_plain}) catch break :blk_shm false;
                defer allocator.free(shm_path);
                _ = std.Io.Dir.cwd().statFile(io, shm_path, .{ .follow_symlinks = false }) catch break :blk_shm false;
                break :blk_shm true;
            };
            if (dir_writable or shm_exists) {
                if (openFileReadOnlyWithWalRequired(allocator, path_plain)) |ro_res| {
                    return ro_res;
                } else |err| {
                    if (err == error.OutOfMemory or err == error.Busy or shm_exists) return err;
                }
            }
            var imm_db = try openFileReadOnlyImmutable(allocator, path_plain);
            errdefer imm_db.close();
            _ = try imm_db.getUserVersion();
            return .{ .db = imm_db, .degraded_immutable = !dir_writable };
        }

        if (dir_writable) {
            if (openFileReadOnly(path_z)) |db_val| {
                var db = db_val;
                if (db.getUserVersion()) |_| {
                    return .{ .db = db, .degraded_immutable = false };
                } else |_| db.close();
            } else |_| {}
        }
        if (wal_has_frames) return openFileReadOnlyWithWalRequired(allocator, path_plain);

        var imm_db = try openFileReadOnlyImmutable(allocator, path_plain);
        errdefer imm_db.close();
        _ = try imm_db.getUserVersion();
        return .{ .db = imm_db, .degraded_immutable = true };
    }

    fn initConnectionPragmas(self: *Db, file_backed: bool) Error!void {
        self.exec("PRAGMA busy_timeout = 5000;") catch return error.PragmaInitFailed;
        if ((self.queryInt("PRAGMA busy_timeout;") catch return error.PragmaInitFailed) != 5000) return error.PragmaInitFailed;
        if (!self.queryTextEquals("PRAGMA journal_mode = WAL;", if (file_backed) "wal" else "memory")) return error.PragmaInitFailed;
        self.exec("PRAGMA synchronous = NORMAL;") catch return error.PragmaInitFailed;
        self.exec("PRAGMA foreign_keys = ON;") catch return error.PragmaInitFailed;
        if ((self.queryInt("PRAGMA foreign_keys;") catch return error.PragmaInitFailed) != 1) return error.PragmaInitFailed;
    }

    pub fn close(self: *Db) void {
        _ = sqlite3_close_v2(self.handle);
    }

    pub fn lastError(self: *const Db) []const u8 {
        return std.mem.span(sqlite3_errmsg(self.handle));
    }

    pub fn errCode(self: *const Db) c_int {
        return sqlite3_errcode(self.handle);
    }

    pub fn extendedErrCode(self: *const Db) c_int {
        return sqlite3_extended_errcode(self.handle);
    }

    pub fn changes(self: *const Db) i64 {
        return sqlite3_changes(self.handle);
    }

    pub fn lastInsertRowId(self: *const Db) i64 {
        return sqlite3_last_insert_rowid(self.handle);
    }

    pub fn prepare(self: *Db, sql: [:0]const u8) Error!Stmt {
        return Stmt.prepare(self, sql);
    }

    fn execStmtDone(self: *Db, sql: [:0]const u8) Error!void {
        var stmt = try self.prepare(sql);
        defer stmt.deinit();
        try stmt.execDone();
    }

    pub fn beginImmediate(self: *Db) Error!void {
        try self.execStmtDone("BEGIN IMMEDIATE;");
    }

    pub fn commit(self: *Db) Error!void {
        try self.execStmtDone("COMMIT;");
    }

    pub fn rollback(self: *Db) void {
        self.execStmtDone("ROLLBACK;") catch {};
    }

    pub fn savepoint(self: *Db, sql: [:0]const u8) Error!void {
        try self.execStmtDone(sql);
    }

    pub fn releaseSavepoint(self: *Db, sql: [:0]const u8) Error!void {
        try self.execStmtDone(sql);
    }

    pub fn rollbackSavepoint(self: *Db, rollback_sql: [:0]const u8, release_sql: [:0]const u8) void {
        self.execStmtDone(rollback_sql) catch {};
        self.execStmtDone(release_sql) catch {};
    }

    pub fn exec(self: *Db, sql: [:0]const u8) Error!void {
        var errmsg: ?[*:0]u8 = null;
        defer if (errmsg) |msg| sqlite3_free(msg);
        if (sqlite3_exec(self.handle, sql.ptr, null, null, &errmsg) != SQLITE_OK) return error.ExecFailed;
    }

    pub fn queryInt(self: *Db, sql: [:0]const u8) Error!i64 {
        var stmt = try self.prepare(sql);
        defer stmt.deinit();
        if (!try stmt.step()) return error.StepFailed;
        return stmt.columnInt64(0);
    }

    fn queryTextEquals(self: *Db, sql: [:0]const u8, expected: []const u8) bool {
        var stmt = self.prepare(sql) catch return false;
        defer stmt.deinit();
        const has_row = stmt.step() catch return false;
        if (!has_row or stmt.columnIsNull(0)) return false;
        return std.ascii.eqlIgnoreCase(stmt.columnText(0), expected);
    }

    pub fn queryTextAlloc(self: *Db, allocator: std.mem.Allocator, sql: [:0]const u8) Error!?[]u8 {
        var stmt = try self.prepare(sql);
        defer stmt.deinit();
        if (!try stmt.step()) return null;
        return try stmt.columnOptTextDupe(allocator, 0);
    }

    pub fn hasColumn(self: *Db, pragma_sql: [:0]const u8, col_name: []const u8) Error!bool {
        var stmt = try self.prepare(pragma_sql);
        defer stmt.deinit();
        while (try stmt.step()) {
            if (std.mem.eql(u8, stmt.columnText(1), col_name)) return true;
        }
        return false;
    }

    pub fn hasTable(self: *Db, table_name: []const u8) Error!bool {
        var stmt = try self.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1;");
        defer stmt.deinit();
        try stmt.bindText(1, table_name);
        return try stmt.step();
    }

    pub fn getUserVersion(self: *Db) Error!i64 {
        return try self.queryInt("PRAGMA user_version;");
    }

    fn hasAllTables(self: *Db, names: []const []const u8) Error!bool {
        for (names) |name| if (!(try self.hasTable(name))) return false;
        return true;
    }

    fn hasAnyTable(self: *Db, names: []const []const u8) Error!bool {
        for (names) |name| if (try self.hasTable(name)) return true;
        return false;
    }

    pub fn initHostResourcesSchema(self: *Db) Error!void {
        const core_tables = &[_][]const u8{ "build_slot_leases", "host_resource_allocations" };
        const uv = try self.getUserVersion();
        if (uv > 1) return error.UnsupportedFutureSchema;
        if (uv == 1 and (try self.hasAllTables(core_tables)) and (try self.hasTable("resource_locks")) and
            (try self.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key")) and
            (try self.hasColumn("PRAGMA table_info(build_slot_leases);", "domain_id")) and
            (try self.hasColumn("PRAGMA table_info(resource_locks);", "domain_id"))) return;

        try self.beginImmediate();
        var committed = false;
        defer if (!committed) self.rollback();

        const tx_uv = try self.getUserVersion();
        if (tx_uv > 1) return error.UnsupportedFutureSchema;
        if (tx_uv == 1 and (try self.hasAllTables(core_tables))) {
            if (!(try self.hasTable("resource_locks"))) try self.exec(resource_locks_schema_sql);
            if (!(try self.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key"))) {
                try self.exec("ALTER TABLE host_resource_allocations ADD COLUMN slot_key TEXT NOT NULL DEFAULT '';");
            }
            if (!(try self.hasColumn("PRAGMA table_info(build_slot_leases);", "domain_id"))) {
                try self.exec("ALTER TABLE build_slot_leases ADD COLUMN domain_id TEXT NOT NULL DEFAULT '';");
            }
            if (!(try self.hasColumn("PRAGMA table_info(resource_locks);", "domain_id"))) {
                try self.exec("ALTER TABLE resource_locks ADD COLUMN domain_id TEXT NOT NULL DEFAULT '';");
            }
            try self.commit();
            committed = true;
            return;
        }

        try self.exec(host_resources_schema_sql);
        if (!(try self.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key"))) {
            try self.exec("ALTER TABLE host_resource_allocations ADD COLUMN slot_key TEXT NOT NULL DEFAULT '';");
        }
        if (!(try self.hasColumn("PRAGMA table_info(build_slot_leases);", "domain_id"))) {
            try self.exec("ALTER TABLE build_slot_leases ADD COLUMN domain_id TEXT NOT NULL DEFAULT '';");
        }
        if (!(try self.hasColumn("PRAGMA table_info(resource_locks);", "domain_id"))) {
            try self.exec("ALTER TABLE resource_locks ADD COLUMN domain_id TEXT NOT NULL DEFAULT '';");
        }
        try self.exec("PRAGMA user_version = 1;");
        try self.commit();
        committed = true;
    }

    pub fn validateSchemaV2ReadOnly(self: *Db) Error!void {
        const uv = try self.getUserVersion();
        if (uv > 5) return error.UnsupportedFutureSchema;
        if (uv == 5 and (try self.hasAllTables(&.{ "repos", "workspaces", "snapshot_cache", "deleted_workspaces" }))) return;
        return error.UnsupportedLegacySchema;
    }

    pub fn initSchemaV2(self: *Db) Error!void {
        const v202_tables = &[_][]const u8{ "workspaces", "snapshot_cache", "deleted_workspaces", "project_slot_allocations", "host_resource_allocations" };
        const uv = try self.getUserVersion();
        if (uv > 5) return error.UnsupportedFutureSchema;
        if (uv != 0 and uv != 5) return error.UnsupportedLegacySchema;
        if (uv == 5 and (try self.hasAllTables(v202_tables)) and (try self.hasTable("resource_locks")) and
            (try self.hasTable("steps")) and
            (try self.hasColumn("PRAGMA table_info(project_slot_allocations);", "slot_key")) and
            (try self.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key")) and
            (try self.hasColumn("PRAGMA table_info(build_slot_leases);", "domain_id")) and
            (try self.hasColumn("PRAGMA table_info(resource_locks);", "domain_id"))) return;

        try self.beginImmediate();
        var committed = false;
        defer if (!committed) self.rollback();

        const tx_uv = try self.getUserVersion();
        if (tx_uv > 5) return error.UnsupportedFutureSchema;
        if (tx_uv == 5 and (try self.hasAllTables(v202_tables))) {
            if (!(try self.hasTable("resource_locks"))) try self.exec(resource_locks_schema_sql);
            if (!(try self.hasTable("steps"))) try self.exec(steps_schema_sql);
            if (!(try self.hasColumn("PRAGMA table_info(project_slot_allocations);", "slot_key"))) {
                try self.exec("ALTER TABLE project_slot_allocations ADD COLUMN slot_key TEXT NOT NULL DEFAULT '';");
            }
            if (!(try self.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key"))) {
                try self.exec("ALTER TABLE host_resource_allocations ADD COLUMN slot_key TEXT NOT NULL DEFAULT '';");
            }
            if (!(try self.hasColumn("PRAGMA table_info(build_slot_leases);", "domain_id"))) {
                try self.exec("ALTER TABLE build_slot_leases ADD COLUMN domain_id TEXT NOT NULL DEFAULT '';");
            }
            if (!(try self.hasColumn("PRAGMA table_info(resource_locks);", "domain_id"))) {
                try self.exec("ALTER TABLE resource_locks ADD COLUMN domain_id TEXT NOT NULL DEFAULT '';");
            }
            try self.commit();
            committed = true;
            return;
        }
        if (tx_uv != 0 or (try self.hasAnyTable(&.{ "clone_nodes", "checkpoints", "node_git_refs", "workspaces", "repos" }))) {
            return error.UnsupportedLegacySchema;
        }

        try self.exec(schema_v2_sql);
        try self.exec("PRAGMA user_version = 5;");
        {
            var fk_stmt = try self.prepare("PRAGMA foreign_key_check;");
            defer fk_stmt.deinit();
            if (try fk_stmt.step()) return error.ConstraintViolation;
        }
        try self.commit();
        committed = true;
    }
};

test "v2.0.2 read-only schema validation and serialized BEGIN IMMEDIATE migrations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const sdb_plain = try std.Io.Dir.path.join(a, &.{ root, "v202_state.db" });
    const sdb_z = try a.dupeZ(u8, sdb_plain);
    const rdb_z = try std.fmt.allocPrintSentinel(a, "{s}/v202_resources.db", .{root}, 0);

    {
        var sdb = try Db.openFile(sdb_z);
        defer sdb.close();
        try sdb.initSchemaV2();
        try sdb.exec(
            \\DROP TABLE steps;
            \\DROP TABLE resource_locks;
            \\DROP TABLE build_slot_leases;
            \\CREATE TABLE build_slot_leases (slot_id INTEGER PRIMARY KEY AUTOINCREMENT, owner_token TEXT, holder_pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL, holder_pgid INTEGER NOT NULL DEFAULT 0, pgid_start_time_ms INTEGER NOT NULL DEFAULT 0, jobs_granted INTEGER NOT NULL, mem_budget_mb INTEGER NOT NULL, acquired_at_ms INTEGER NOT NULL, heartbeat_at_ms INTEGER NOT NULL, lease_mode TEXT NOT NULL DEFAULT 'pooled');
            \\DROP TABLE project_slot_allocations;
            \\CREATE TABLE project_slot_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, node_id TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
            \\DROP TABLE host_resource_allocations;
            \\CREATE TABLE host_resource_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, owner_token TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
            \\PRAGMA wal_checkpoint(TRUNCATE);
        );
    }
    {
        var ro = try Db.openFileReadOnlyAuto(std.testing.allocator, io, sdb_z, sdb_plain, true);
        defer ro.db.close();
        try ro.db.validateSchemaV2ReadOnly();
        try std.testing.expect(!(try ro.db.hasTable("resource_locks")));
        try std.testing.expect(!(try ro.db.hasTable("steps")));
        try std.testing.expect(!(try ro.db.hasColumn("PRAGMA table_info(build_slot_leases);", "domain_id")));
        try std.testing.expect(!(try ro.db.hasColumn("PRAGMA table_info(project_slot_allocations);", "slot_key")));
    }
    {
        var rdb = try Db.openFile(rdb_z);
        defer rdb.close();
        try rdb.initHostResourcesSchema();
        try rdb.exec(
            \\DROP TABLE resource_locks;
            \\DROP TABLE build_slot_leases;
            \\CREATE TABLE build_slot_leases (slot_id INTEGER PRIMARY KEY AUTOINCREMENT, owner_token TEXT, holder_pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL, holder_pgid INTEGER NOT NULL DEFAULT 0, pgid_start_time_ms INTEGER NOT NULL DEFAULT 0, jobs_granted INTEGER NOT NULL, mem_budget_mb INTEGER NOT NULL, acquired_at_ms INTEGER NOT NULL, heartbeat_at_ms INTEGER NOT NULL, lease_mode TEXT NOT NULL DEFAULT 'pooled');
            \\DROP TABLE host_resource_allocations;
            \\CREATE TABLE host_resource_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, owner_token TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
        );
    }

    const num_threads = 6;
    var ready_count: std.atomic.Value(usize) = .init(0);
    var go: std.atomic.Value(bool) = .init(false);
    const UpgradeWorker = struct {
        sdb_z: [:0]const u8,
        rdb_z: [:0]const u8,
        ready: *std.atomic.Value(usize),
        go: *std.atomic.Value(bool),
        err: ?Error = null,
        fn runErr(ctx: *@This()) Error!void {
            var marked = false;
            defer if (!marked) {
                _ = ctx.ready.fetchAdd(1, .acq_rel);
            };
            var sdb = try Db.openFile(ctx.sdb_z);
            defer sdb.close();
            var rdb = try Db.openFile(ctx.rdb_z);
            defer rdb.close();
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            marked = true;
            while (!ctx.go.load(.acquire)) std.atomic.spinLoopHint();
            try sdb.initSchemaV2();
            try rdb.initHostResourcesSchema();
        }
        fn run(ctx: *@This()) void {
            ctx.runErr() catch |e| {
                ctx.err = e;
            };
        }
    };

    var workers: [num_threads]UpgradeWorker = undefined;
    var threads: [num_threads]std.Thread = undefined;
    for (0..num_threads) |i| {
        workers[i] = .{ .sdb_z = sdb_z, .rdb_z = rdb_z, .ready = &ready_count, .go = &go };
        threads[i] = try std.Thread.spawn(.{}, UpgradeWorker.run, .{&workers[i]});
    }
    while (ready_count.load(.acquire) < num_threads) std.atomic.spinLoopHint();
    go.store(true, .release);
    for (&threads) |*t| t.join();
    for (&workers) |w| if (w.err) |e| return e;

    var sdb = try Db.openFile(sdb_z);
    defer sdb.close();
    try std.testing.expect(try sdb.hasTable("resource_locks"));
    try std.testing.expect(try sdb.hasTable("steps"));
    try std.testing.expect(try sdb.hasColumn("PRAGMA table_info(build_slot_leases);", "domain_id"));
    try std.testing.expect(try sdb.hasColumn("PRAGMA table_info(resource_locks);", "domain_id"));
    try std.testing.expect(try sdb.hasColumn("PRAGMA table_info(project_slot_allocations);", "slot_key"));
    try std.testing.expect(try sdb.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key"));
    var rdb2 = try Db.openFile(rdb_z);
    defer rdb2.close();
    try std.testing.expect(try rdb2.hasColumn("PRAGMA table_info(build_slot_leases);", "domain_id"));
    try std.testing.expect(try rdb2.hasColumn("PRAGMA table_info(resource_locks);", "domain_id"));
}

test "metafs-ro-wal: 0o555 uncheckpointed WAL without -shm, mid-open WAL unlink ENOENT, and fail-closed WAL symlinks / 0o000" {
    const builtin = @import("builtin");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const c_env = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const src_dir = try std.Io.Dir.path.join(a, &.{ root, "src wal" });
    const ro_dir = try std.Io.Dir.path.join(a, &.{ root, "ro 0555" });
    const zshm_dir = try std.Io.Dir.path.join(a, &.{ root, "ro zero_shm" });
    try std.Io.Dir.cwd().createDirPath(io, src_dir);
    try std.Io.Dir.cwd().createDirPath(io, ro_dir);
    try std.Io.Dir.cwd().createDirPath(io, zshm_dir);

    const src_plain = try std.Io.Dir.path.join(a, &.{ src_dir, "state.db" });
    const src_z = try a.dupeZ(u8, src_plain);
    const src_wal = try std.fmt.allocPrint(a, "{s}-wal", .{src_plain});
    const src_shm = try std.fmt.allocPrint(a, "{s}-shm", .{src_plain});
    const saved_wal = try std.Io.Dir.path.join(a, &.{ root, "saved.wal" });

    const ro_plain = try std.Io.Dir.path.join(a, &.{ ro_dir, "state.db" });
    const ro_z = try a.dupeZ(u8, ro_plain);
    const ro_wal = try std.fmt.allocPrint(a, "{s}-wal", .{ro_plain});
    const ro_shm = try std.fmt.allocPrint(a, "{s}-shm", .{ro_plain});

    const z_plain = try std.Io.Dir.path.join(a, &.{ zshm_dir, "state.db" });
    const z_z = try a.dupeZ(u8, z_plain);
    const z_wal = try std.fmt.allocPrint(a, "{s}-wal", .{z_plain});
    const z_shm = try std.fmt.allocPrint(a, "{s}-shm", .{z_plain});

    {
        var wdb = try Db.openFile(src_z);
        try wdb.initSchemaV2();
        try wdb.exec("PRAGMA wal_checkpoint(TRUNCATE); PRAGMA wal_autocheckpoint = 0;");
        try wdb.exec("INSERT INTO global_config (key, value_json) VALUES ('wal_only_1', '\"v1\"'), ('wal_only_2', '\"v2\"');");
        try std.Io.Dir.copyFile(std.Io.Dir.cwd(), src_plain, std.Io.Dir.cwd(), ro_plain, io, .{ .replace = true });
        try std.Io.Dir.copyFile(std.Io.Dir.cwd(), src_wal, std.Io.Dir.cwd(), ro_wal, io, .{ .replace = true });
        try std.Io.Dir.copyFile(std.Io.Dir.cwd(), src_plain, std.Io.Dir.cwd(), z_plain, io, .{ .replace = true });
        try std.Io.Dir.copyFile(std.Io.Dir.cwd(), src_wal, std.Io.Dir.cwd(), z_wal, io, .{ .replace = true });
        try std.Io.Dir.copyFile(std.Io.Dir.cwd(), src_wal, std.Io.Dir.cwd(), saved_wal, io, .{ .replace = true });
        try std.testing.expect(try Db.walFileHasFramesOrUncertain(std.testing.allocator, io, src_plain));
        wdb.close();
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = z_shm, .data = "" });

    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, src_wal, .{}));
    {
        var ro_req = try Db.openFileReadOnlyWithWalRequired(std.testing.allocator, src_plain);
        defer ro_req.db.close();
        try std.testing.expectEqual(@as(i64, 2), try ro_req.db.queryInt("SELECT COUNT(*) FROM global_config WHERE key LIKE 'wal_only_%';"));
        var ro_heap = try Db.openFileReadOnlyHeapWal(src_z);
        defer ro_heap.close();
        try std.testing.expectEqual(@as(i64, 2), try ro_heap.queryInt("SELECT COUNT(*) FROM global_config WHERE key LIKE 'wal_only_%';"));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, src_wal, .{}));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, src_shm, .{}));
    }

    const saved_tmpdir: ?[:0]u8 = if (builtin.os.tag != .windows and std.c.getenv("TMPDIR") != null)
        try a.dupeZ(u8, std.mem.span(std.c.getenv("TMPDIR").?))
    else
        null;
    defer if (builtin.os.tag != .windows) {
        if (saved_tmpdir) |s| _ = c_env.setenv("TMPDIR", s.ptr, 1) else _ = c_env.unsetenv("TMPDIR");
    };
    if (builtin.os.tag != .windows) _ = c_env.setenv("TMPDIR", "/nonexistent_ro_dir", 1);

    const ro_dir_z = try a.dupeZ(u8, ro_dir);
    const zshm_dir_z = try a.dupeZ(u8, zshm_dir);
    if (@hasDecl(std.c, "chmod")) {
        try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(ro_dir_z.ptr, 0o555));
        try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(zshm_dir_z.ptr, 0o555));
    }
    defer if (@hasDecl(std.c, "chmod")) {
        _ = std.c.chmod(ro_dir_z.ptr, 0o755);
        _ = std.c.chmod(zshm_dir_z.ptr, 0o755);
    };

    const dir_st_before = try std.Io.Dir.cwd().statFile(io, ro_dir, .{});
    const db_st_before = try std.Io.Dir.cwd().statFile(io, ro_plain, .{});
    const wal_st_before = try std.Io.Dir.cwd().statFile(io, ro_wal, .{});

    for ([_]bool{ true, false }) |prefer_imm| {
        var r1 = try Db.openFileReadOnlyAuto(std.testing.allocator, io, ro_z, ro_plain, prefer_imm);
        defer r1.db.close();
        try std.testing.expect(!r1.degraded_immutable);
        try std.testing.expectEqual(@as(i64, 2), try r1.db.queryInt("SELECT COUNT(*) FROM (SELECT key FROM global_config WHERE key LIKE 'wal_only_%' ORDER BY key DESC);"));

        var r2 = try Db.openFileReadOnlyAuto(std.testing.allocator, io, z_z, z_plain, prefer_imm);
        defer r2.db.close();
        try std.testing.expect(!r2.degraded_immutable);
        try std.testing.expectEqual(@as(i64, 2), try r2.db.queryInt("SELECT COUNT(*) FROM global_config WHERE key LIKE 'wal_only_%';"));
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, "/nonexistent_ro_dir", .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, ro_shm, .{}));
    try std.testing.expectEqual(@as(u64, 0), (try std.Io.Dir.cwd().statFile(io, z_shm, .{})).size);
    try std.testing.expectEqual(dir_st_before.mtime.toNanoseconds(), (try std.Io.Dir.cwd().statFile(io, ro_dir, .{})).mtime.toNanoseconds());
    try std.testing.expectEqual(db_st_before.mtime.toNanoseconds(), (try std.Io.Dir.cwd().statFile(io, ro_plain, .{})).mtime.toNanoseconds());
    try std.testing.expectEqual(wal_st_before.mtime.toNanoseconds(), (try std.Io.Dir.cwd().statFile(io, ro_wal, .{})).mtime.toNanoseconds());

    if (builtin.os.tag != .windows) {
        for ([_][]const u8{ "nonexistent_wal_target", saved_wal }) |sym_target| {
            try std.Io.Dir.cwd().symLink(io, sym_target, src_wal, .{});
            try std.testing.expect(try Db.walFileHasFramesOrUncertain(std.testing.allocator, io, src_plain));
            for ([_]bool{ true, false }) |prefer_imm| {
                try std.testing.expectError(error.OpenFailed, Db.openFileReadOnlyAuto(std.testing.allocator, io, src_z, src_plain, prefer_imm));
            }
            try std.Io.Dir.cwd().deleteFile(io, src_wal);
        }
        if (@hasDecl(std.c, "chmod") and !isRootEuid()) {
            try std.Io.Dir.copyFile(std.Io.Dir.cwd(), saved_wal, std.Io.Dir.cwd(), src_wal, io, .{ .replace = true });
            const src_wal_z = try a.dupeZ(u8, src_wal);
            try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(src_wal_z.ptr, 0o000));
            defer _ = std.c.chmod(src_wal_z.ptr, 0o644);
            for ([_]bool{ true, false }) |prefer_imm| {
                try std.testing.expectError(error.OpenFailed, Db.openFileReadOnlyAuto(std.testing.allocator, io, src_z, src_plain, prefer_imm));
            }
        }
    }
}

test "live writer holding -shm is read concurrently via parent_shm with snapshot isolation and zero reader disk mutations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const db_plain = try std.Io.Dir.path.join(a, &.{ root, "live_shm.db" });
    const db_z = try a.dupeZ(u8, db_plain);
    const wal_plain = try std.fmt.allocPrint(a, "{s}-wal", .{db_plain});
    const shm_plain = try std.fmt.allocPrint(a, "{s}-shm", .{db_plain});

    var wdb = try Db.openFile(db_z);
    defer wdb.close();
    try wdb.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, val INTEGER NOT NULL); PRAGMA user_version = 5; PRAGMA wal_autocheckpoint = 0;");
    try wdb.exec("INSERT INTO items (id, val) VALUES (1, 10), (2, 20), (3, 30);");

    const db_st_before = try std.Io.Dir.cwd().statFile(io, db_plain, .{});
    const wal_st_before = try std.Io.Dir.cwd().statFile(io, wal_plain, .{});
    const shm_st_before = try std.Io.Dir.cwd().statFile(io, shm_plain, .{});
    try std.testing.expect(shm_st_before.size > 0);

    var ro = try Db.openFileReadOnlyAuto(std.testing.allocator, io, db_z, db_plain, true);
    defer ro.db.close();
    try std.testing.expect(!ro.degraded_immutable);
    try std.testing.expectEqual(@as(i64, 60), try ro.db.queryInt("SELECT SUM(val) FROM items;"));
    try std.testing.expectEqual(db_st_before.size, (try std.Io.Dir.cwd().statFile(io, db_plain, .{})).size);
    try std.testing.expectEqual(wal_st_before.size, (try std.Io.Dir.cwd().statFile(io, wal_plain, .{})).size);
    try std.testing.expectEqual(shm_st_before.size, (try std.Io.Dir.cwd().statFile(io, shm_plain, .{})).size);

    // Hold an active read cursor on `ro` (`WAL_READ_LOCK` via `.parent_shm`), commit + passive-checkpoint on `wdb`,
    // confirm `ro` finishes reading its point-in-time snapshot (`3` rows), and then sees `4` rows on a fresh query.
    var scan = try ro.db.prepare("SELECT val FROM items ORDER BY id ASC;");
    defer scan.deinit();
    try std.testing.expect(try scan.step());
    try std.testing.expectEqual(@as(i64, 10), scan.columnInt64(0));

    try wdb.exec("INSERT INTO items (id, val) VALUES (4, 40); PRAGMA wal_checkpoint(PASSIVE);");

    var snap_sum: i64 = 10;
    while (try scan.step()) snap_sum += scan.columnInt64(0);
    try std.testing.expectEqual(@as(i64, 60), snap_sum);
    try scan.reset();
    try std.testing.expectEqual(@as(i64, 100), try ro.db.queryInt("SELECT SUM(val) FROM items;"));
}
