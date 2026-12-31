//! Low-level C bindings to vendored `vendor/sqlite3/sqlite3.c`, typed
//! parameterized statement / transaction wrappers, schema v5 DDL
//! (`PRAGMA user_version = 5`), and host resource ledger DDL (`PRAGMA user_version = 1`).

const std = @import("std");

pub const sqlite3 = opaque {};
pub const sqlite3_stmt = opaque {};
const sqlite3_mutex = opaque {};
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
const SQLITE_MUTEX_STATIC_VFS3: c_int = 13;

const sqlite3_file = extern struct {
    pMethods: ?*const sqlite3_io_methods,
};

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
/// `(sqlite3_destructor_type)-1` passed as `usize` because aarch64 function pointers require alignment > 1.
pub const SQLITE_TRANSIENT: sqlite3_destructor_type = std.math.maxInt(usize);

extern "c" fn sqlite3_initialize() c_int;
extern "c" fn sqlite3_malloc64(n: u64) ?*anyopaque;
extern "c" fn sqlite3_realloc64(ptr: ?*anyopaque, n: u64) ?*anyopaque;
extern "c" fn sqlite3_mutex_alloc(id: c_int) ?*sqlite3_mutex;
extern "c" fn sqlite3_mutex_enter(p: ?*sqlite3_mutex) void;
extern "c" fn sqlite3_mutex_leave(p: ?*sqlite3_mutex) void;
extern "c" fn sqlite3_vfs_find(zVfsName: ?[*:0]const u8) ?*sqlite3_vfs;
extern "c" fn sqlite3_vfs_register(pVfs: *sqlite3_vfs, makeDflt: c_int) c_int;
extern "c" fn sqlite3_uri_boolean(zFilename: ?[*:0]const u8, zParam: [*:0]const u8, bDflt: c_int) c_int;
extern "c" fn sqlite3_db_config(db: *sqlite3, op: c_int, ...) c_int;
extern "c" fn sqlite3_libversion() [*:0]const u8;
extern "c" fn sqlite3_compileoption_used(zOptName: [*:0]const u8) c_int;
extern "c" fn sqlite3_open_v2(
    filename: [*:0]const u8,
    ppDb: *?*sqlite3,
    flags: c_int,
    zVfs: ?[*:0]const u8,
) c_int;
extern "c" fn sqlite3_close_v2(db: *sqlite3) c_int;
extern "c" fn sqlite3_exec(
    db: *sqlite3,
    sql: [*:0]const u8,
    callback: ?*const anyopaque,
    arg: ?*anyopaque,
    errmsg: ?*?[*:0]u8,
) c_int;
extern "c" fn sqlite3_free(ptr: ?*anyopaque) void;
extern "c" fn sqlite3_errmsg(db: *sqlite3) [*:0]const u8;
extern "c" fn sqlite3_errcode(db: *sqlite3) c_int;
extern "c" fn sqlite3_extended_errcode(db: *sqlite3) c_int;
extern "c" fn sqlite3_changes(db: *sqlite3) c_int;
extern "c" fn sqlite3_last_insert_rowid(db: *sqlite3) i64;
extern "c" fn sqlite3_prepare_v2(
    db: *sqlite3,
    zSql: [*]const u8,
    nByte: c_int,
    ppStmt: *?*sqlite3_stmt,
    pzTail: ?*?[*:0]const u8,
) c_int;
extern "c" fn sqlite3_step(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_reset(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_clear_bindings(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_finalize(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_bind_text(
    stmt: *sqlite3_stmt,
    idx: c_int,
    value: [*]const u8,
    nBytes: c_int,
    destructor: sqlite3_destructor_type,
) c_int;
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

/// Complete schema v2 DDL (`PRAGMA user_version = 5`, 11 tables, zero tombstones,
/// zero cross-node FKs, `snapshot_cache` zero inbound FKs, `op_journal` / `build_slot_leases`
/// without `node_id` FKs). Includes ratified additions: `workspaces.{public_base_sha,next_seq,host_alloc_token,slot_values_json}`,
/// dynamic `common_git_dir_path` (absent from `repos`), `project_slot_allocations`, `host_resource_allocations`, `global_config`, and `build_slot_leases.owner_token`.
pub const schema_v2_sql: [:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS repos (
    \\    repo_id          TEXT PRIMARY KEY,
    \\    host_root_path   TEXT NOT NULL UNIQUE,
    \\    git_dir_path     TEXT NOT NULL,
    \\    ws_root_path     TEXT NOT NULL,
    \\    fs_type          TEXT NOT NULL CHECK (fs_type IN ('apfs', 'btrfs', 'xfs_reflink', 'bcachefs', 'ext4_fallback', 'loopback_btrfs', 'loopback_xfs')),
    \\    cow_capability   TEXT NOT NULL CHECK (cow_capability IN ('clonefile', 'ficlone', 'btrfs_subvol', 'copy_fallback')),
    \\    default_adapters TEXT NOT NULL DEFAULT '[]',
    \\    default_excludes TEXT NOT NULL DEFAULT '[]',
    \\    created_at_ms    INTEGER NOT NULL,
    \\    updated_at_ms    INTEGER NOT NULL
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS workspaces (
    \\    node_id               TEXT PRIMARY KEY,
    \\    repo_id               TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
    \\    name                  TEXT NOT NULL,
    \\    state                 TEXT NOT NULL CHECK (state IN ('creating', 'ready', 'deleting', 'corrupted')),
    \\    backend_used          TEXT NOT NULL CHECK (backend_used IN ('clonefile', 'ficlone', 'btrfs_subvol', 'copy_fallback')),
    \\    work_path             TEXT NOT NULL,
    \\    ephemeral_root_path   TEXT,
    \\    index_path            TEXT NOT NULL,
    \\    base_commit_sha       TEXT NOT NULL,
    \\    cursor_commit_sha     TEXT NOT NULL,
    \\    public_base_sha       TEXT,
    \\    next_seq              INTEGER NOT NULL DEFAULT 1 CHECK (next_seq >= 1),
    \\    origin_commit_sha     TEXT,
    \\    origin_kind           TEXT NOT NULL CHECK (origin_kind IN ('host', 'workspace', 'snapshot', 'pin')),
    \\    origin_source_node_id TEXT,
    \\    origin_source_name    TEXT,
    \\    born_dirty            INTEGER NOT NULL DEFAULT 0 CHECK (born_dirty IN (0, 1)),
    \\    host_dirty_state      TEXT NOT NULL DEFAULT 'clean' CHECK (host_dirty_state IN ('clean', 'dirty', 'merging', 'rebasing')),
    \\    last_export_ref       TEXT,
    \\    last_export_sha       TEXT,
    \\    last_export_tree_sha  TEXT,
    \\    build_generation      INTEGER NOT NULL DEFAULT 0 CHECK (build_generation >= 0),
    \\    slot                  INTEGER CHECK (slot IS NULL OR slot >= 0),
    \\    host_alloc_token      TEXT,
    \\    slot_values_json      TEXT NOT NULL DEFAULT '{}',
    \\    created_at_ms         INTEGER NOT NULL,
    \\    updated_at_ms         INTEGER NOT NULL,
    \\    metadata_json         TEXT NOT NULL DEFAULT '{}'
    \\);
    \\
    \\CREATE UNIQUE INDEX IF NOT EXISTS idx_workspaces_repo_name
    \\    ON workspaces(repo_id, name);
    \\
    \\CREATE UNIQUE INDEX IF NOT EXISTS idx_workspaces_repo_slot
    \\    ON workspaces(repo_id, slot)
    \\    WHERE slot IS NOT NULL;
    \\
    \\CREATE INDEX IF NOT EXISTS idx_workspaces_repo_state
    \\    ON workspaces(repo_id, state);
    \\
    \\CREATE TABLE IF NOT EXISTS snapshot_cache (
    \\    node_id           TEXT NOT NULL REFERENCES workspaces(node_id) ON DELETE CASCADE,
    \\    seq               INTEGER NOT NULL CHECK (seq >= 0),
    \\    git_commit_sha    TEXT NOT NULL,
    \\    kind              TEXT NOT NULL CHECK (kind IN ('base', 'snap')),
    \\    parent_commit_sha TEXT,
    \\    message           TEXT NOT NULL DEFAULT '',
    \\    files_changed     INTEGER NOT NULL DEFAULT 0 CHECK (files_changed >= 0),
    \\    born_dirty        INTEGER NOT NULL DEFAULT 0 CHECK (born_dirty IN (0, 1)),
    \\    created_at_ms     INTEGER NOT NULL,
    \\    PRIMARY KEY (node_id, seq)
    \\);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_snapshot_cache_sha
    \\    ON snapshot_cache(node_id, git_commit_sha);
    \\
    \\CREATE TABLE IF NOT EXISTS node_policy_map (
    \\    node_id     TEXT NOT NULL REFERENCES workspaces(node_id) ON DELETE CASCADE,
    \\    rel_path    TEXT NOT NULL,
    \\    entry_kind  TEXT NOT NULL CHECK (entry_kind IN ('dir', 'file', 'symlink', 'pattern')),
    \\    policy      TEXT NOT NULL CHECK (policy IN ('cow', 'excluded_git', 'ephemeral', 'fallback_copy', 'shared_cache')),
    \\    placement   TEXT NOT NULL DEFAULT 'in_work_tree' CHECK (placement IN ('in_work_tree', 'external_dir')),
    \\    seed_mode   TEXT NOT NULL DEFAULT 'empty' CHECK (seed_mode IN ('empty', 'cow_from_parent', 'cow_from_warm_base')),
    \\    source_rule TEXT NOT NULL,
    \\    bytes_hint  INTEGER NOT NULL DEFAULT 0 CHECK (bytes_hint >= 0),
    \\    PRIMARY KEY (node_id, rel_path)
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS node_seed_entries (
    \\    node_id    TEXT NOT NULL REFERENCES workspaces(node_id) ON DELETE CASCADE,
    \\    rel_path   TEXT NOT NULL,
    \\    origin     TEXT NOT NULL CHECK (origin IN ('host_ignored', 'parent_inherited')),
    \\    entry_kind TEXT NOT NULL CHECK (entry_kind IN ('file', 'symlink', 'dir')),
    \\    size_bytes INTEGER CHECK (size_bytes IS NULL OR size_bytes >= 0),
    \\    mtime_ns   INTEGER NOT NULL,
    \\    mode       INTEGER NOT NULL,
    \\    sha256     TEXT,
    \\    PRIMARY KEY (node_id, rel_path)
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS project_slot_allocations (
    \\    pool_name       TEXT NOT NULL,
    \\    item_key        TEXT NOT NULL,
    \\    value_json      TEXT NOT NULL,
    \\    node_id         TEXT NOT NULL,
    \\    slot_key        TEXT NOT NULL DEFAULT '',
    \\    allocated_at_ms INTEGER NOT NULL,
    \\    PRIMARY KEY (pool_name, item_key)
    \\);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_proj_slot_alloc_node
    \\    ON project_slot_allocations(node_id);
    \\
    \\CREATE TABLE IF NOT EXISTS host_resource_allocations (
    \\    pool_name       TEXT NOT NULL,
    \\    item_key        TEXT NOT NULL,
    \\    value_json      TEXT NOT NULL,
    \\    owner_token     TEXT NOT NULL,
    \\    slot_key        TEXT NOT NULL DEFAULT '',
    \\    allocated_at_ms INTEGER NOT NULL,
    \\    PRIMARY KEY (pool_name, item_key)
    \\);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_host_res_owner
    \\    ON host_resource_allocations(owner_token);
    \\
    \\CREATE TABLE IF NOT EXISTS global_config (
    \\    key        TEXT PRIMARY KEY,
    \\    value_json TEXT NOT NULL
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS build_slot_leases (
    \\    slot_id            INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    owner_token        TEXT,
    \\    holder_pid         INTEGER NOT NULL,
    \\    pid_start_time_ms  INTEGER NOT NULL,
    \\    holder_pgid        INTEGER NOT NULL DEFAULT 0,
    \\    pgid_start_time_ms INTEGER NOT NULL DEFAULT 0,
    \\    jobs_granted       INTEGER NOT NULL CHECK (jobs_granted > 0),
    \\    mem_budget_mb      INTEGER NOT NULL CHECK (mem_budget_mb >= 0),
    \\    acquired_at_ms     INTEGER NOT NULL,
    \\    heartbeat_at_ms    INTEGER NOT NULL,
    \\    lease_mode         TEXT NOT NULL DEFAULT 'pooled' CHECK (lease_mode IN ('pooled', 'unpooled'))
    \\);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_build_slots_pid
    \\    ON build_slot_leases(holder_pid, pid_start_time_ms);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_build_slots_owner
    \\    ON build_slot_leases(owner_token)
    \\    WHERE owner_token IS NOT NULL;
    \\
    \\CREATE TABLE IF NOT EXISTS resource_locks (
    \\    lock_id            INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    resource_name      TEXT NOT NULL,
    \\    count_granted      INTEGER NOT NULL CHECK (count_granted > 0),
    \\    capacity_hint      INTEGER NOT NULL CHECK (capacity_hint > 0),
    \\    owner_token        TEXT,
    \\    holder_pid         INTEGER NOT NULL,
    \\    pid_start_time_ms  INTEGER NOT NULL,
    \\    holder_pgid        INTEGER NOT NULL DEFAULT 0,
    \\    pgid_start_time_ms INTEGER NOT NULL DEFAULT 0,
    \\    acquired_at_ms     INTEGER NOT NULL,
    \\    heartbeat_at_ms    INTEGER NOT NULL
    \\);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_resource_locks_name
    \\    ON resource_locks(resource_name);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_resource_locks_pid
    \\    ON resource_locks(holder_pid, pid_start_time_ms);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_resource_locks_owner
    \\    ON resource_locks(owner_token)
    \\    WHERE owner_token IS NOT NULL;
    \\
    \\CREATE TABLE IF NOT EXISTS op_journal (
    \\    op_id             TEXT PRIMARY KEY,
    \\    repo_id           TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
    \\    node_id           TEXT,
    \\    op_type           TEXT NOT NULL CHECK (op_type IN ('init', 'create', 'snap', 'restore', 'export', 'rm', 'gc', 'warm', 'doctor', 'pool')),
    \\    step              TEXT NOT NULL,
    \\    status            TEXT NOT NULL CHECK (status IN ('pending', 'committed', 'aborted', 'needs_doctor')),
    \\    payload_json      TEXT NOT NULL DEFAULT '{}',
    \\    pid               INTEGER NOT NULL,
    \\    pid_start_time_ms INTEGER NOT NULL DEFAULT 0,
    \\    started_at_ms     INTEGER NOT NULL,
    \\    updated_at_ms     INTEGER NOT NULL,
    \\    error_message     TEXT
    \\);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_op_journal_status
    \\    ON op_journal(status, updated_at_ms);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_op_journal_node
    \\    ON op_journal(node_id, started_at_ms DESC)
    \\    WHERE node_id IS NOT NULL;
    \\
    \\CREATE UNIQUE INDEX IF NOT EXISTS idx_op_journal_node_pending
    \\    ON op_journal(node_id)
    \\    WHERE status = 'pending' AND node_id IS NOT NULL;
    \\
    \\CREATE TABLE IF NOT EXISTS deleted_workspaces (
    \\    node_id                TEXT PRIMARY KEY,
    \\    repo_id                TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
    \\    name                   TEXT NOT NULL,
    \\    origin_commit_sha      TEXT,
    \\    origin_kind            TEXT NOT NULL CHECK (origin_kind IN ('host', 'workspace', 'snapshot', 'pin')),
    \\    origin_source_node_id  TEXT,
    \\    origin_source_name     TEXT,
    \\    base_commit_sha        TEXT NOT NULL,
    \\    last_cursor_commit_sha TEXT,
    \\    last_export_ref        TEXT,
    \\    last_export_sha        TEXT,
    \\    born_dirty             INTEGER NOT NULL DEFAULT 0 CHECK (born_dirty IN (0, 1)),
    \\    discarded_unexported   INTEGER NOT NULL DEFAULT 0 CHECK (discarded_unexported IN (0, 1)),
    \\    slot_released          INTEGER,
    \\    created_at_ms          INTEGER NOT NULL,
    \\    deleted_at_ms          INTEGER NOT NULL,
    \\    deleted_by_op_id       TEXT
    \\);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_deleted_workspaces_repo_name
    \\    ON deleted_workspaces(repo_id, name, deleted_at_ms DESC);
;

fn mapStepError(rc: c_int) Error {
    return switch (rc & 0xff) {
        SQLITE_BUSY, SQLITE_LOCKED => error.Busy,
        SQLITE_CONSTRAINT => error.ConstraintViolation,
        else => error.StepFailed,
    };
}

/// Prepared statement wrapper with strict parameter binding (1-indexed) and
/// typed column accessors (0-indexed).
pub const Stmt = struct {
    handle: *sqlite3_stmt,

    pub fn prepare(db: *Db, sql: [:0]const u8) Error!Stmt {
        var handle: ?*sqlite3_stmt = null;
        const len_c: c_int = @intCast(sql.len);
        const rc = sqlite3_prepare_v2(db.handle, sql.ptr, len_c, &handle, null);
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
        if (sqlite3_bind_text(self.handle, col, ptr, len_c, SQLITE_TRANSIENT) != SQLITE_OK) {
            return error.BindFailed;
        }
    }

    pub fn bindOptText(self: *Stmt, col: c_int, value: ?[]const u8) Error!void {
        if (value) |v| {
            try self.bindText(col, v);
        } else {
            try self.bindNull(col);
        }
    }

    pub fn bindInt64(self: *Stmt, col: c_int, value: i64) Error!void {
        if (sqlite3_bind_int64(self.handle, col, value) != SQLITE_OK) {
            return error.BindFailed;
        }
    }

    pub fn bindOptInt64(self: *Stmt, col: c_int, value: ?i64) Error!void {
        if (value) |v| {
            try self.bindInt64(col, v);
        } else {
            try self.bindNull(col);
        }
    }

    pub fn bindNull(self: *Stmt, col: c_int) Error!void {
        if (sqlite3_bind_null(self.handle, col) != SQLITE_OK) {
            return error.BindFailed;
        }
    }

    /// Returns `true` when a row is ready (`SQLITE_ROW`), `false` on `SQLITE_DONE`.
    pub fn step(self: *Stmt) Error!bool {
        const rc = sqlite3_step(self.handle);
        if (rc == SQLITE_ROW) return true;
        if (rc == SQLITE_DONE) return false;
        return mapStepError(rc);
    }

    /// Executes a statement expecting completion (`SQLITE_DONE`) with no result rows.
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
        if (self.columnIsNull(col)) return null;
        return sqlite3_column_int64(self.handle, col);
    }

    /// Borrowed view valid until the next `step`, `reset`, or `deinit`.
    pub fn columnText(self: *const Stmt, col: c_int) []const u8 {
        if (self.columnIsNull(col)) return "";
        const ptr = sqlite3_column_text(self.handle, col) orelse return "";
        const nbytes: usize = @intCast(sqlite3_column_bytes(self.handle, col));
        return ptr[0..nbytes];
    }

    pub fn columnTextDupe(self: *const Stmt, allocator: std.mem.Allocator, col: c_int) Error![]u8 {
        if (self.columnIsNull(col)) return error.InvalidInput;
        const ptr = sqlite3_column_text(self.handle, col) orelse return try allocator.dupe(u8, "");
        const nbytes: usize = @intCast(sqlite3_column_bytes(self.handle, col));
        return try allocator.dupe(u8, ptr[0..nbytes]);
    }

    pub fn columnOptTextDupe(self: *const Stmt, allocator: std.mem.Allocator, col: c_int) Error!?[]u8 {
        if (self.columnIsNull(col)) return null;
        const ptr = sqlite3_column_text(self.handle, col) orelse return null;
        const nbytes: usize = @intCast(sqlite3_column_bytes(self.handle, col));
        return try allocator.dupe(u8, ptr[0..nbytes]);
    }
};

fn isRootEuid() bool {
    if (@import("builtin").os.tag == .windows) return false;
    return if (@hasDecl(std.c, "geteuid")) std.c.geteuid() == 0 else false;
}

/// Returns `true` iff `path_z` is confirmed absent on disk (`ENOENT` without following symlinks).
/// Returns `false` for symlinks (including dangling symlinks and symlink loops rejected by
/// `unixOpen`'s `O_NOFOLLOW`), unreadable `0o000` files, and `EACCES`/`ENOTDIR` errors.
fn isConfirmedAbsentNoFollow(path_z: [*:0]const u8) bool {
    const os_tag = @import("builtin").os.tag;
    if (comptime os_tag == .linux) {
        var sx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(
            std.os.linux.AT.FDCWD,
            path_z,
            std.os.linux.AT.SYMLINK_NOFOLLOW,
            .{ .TYPE = true },
            &sx,
        );
        return std.os.linux.errno(rc) == .NOENT;
    }
    if (comptime os_tag != .windows) {
        var cst: std.c.Stat = undefined;
        std.c._errno().* = 0;
        if (std.c.fstatat(std.c.AT.FDCWD, path_z, &cst, std.c.AT.SYMLINK_NOFOLLOW) == 0) {
            return false;
        }
        return std.c._errno().* == @intFromEnum(std.c.E.NOENT);
    }
    return true;
}

// ---------------------------------------------------------------------------
// Zero-disk-write read-only WAL VFS ("metafs-ro-wal")
// Coordinates with live checkpointers via read-only parent SHM (`F_RDLCK`) when
// `<db>-shm` exists, and falls back to an immutable heap WAL snapshot guarded by
// main-DB change-counter validation when `<db>-shm` is absent/0-byte or `euid == 0`.
// ---------------------------------------------------------------------------

const ro_wal_vfs_name: [:0]const u8 = "metafs-ro-wal";

const ro_file_kind_other: u8 = 0;
const ro_file_kind_main_db: u8 = 1;
const ro_file_kind_wal: u8 = 2;

const ro_shm_uninit: u8 = 0;
const ro_shm_parent: u8 = 1;
const ro_shm_heap: u8 = 2;

const ShmCkptGuardState = extern struct {
    has_136: u8,
    hdr0_init: u8,
    hdr1_init: u8,
    hdr_torn: u8,
    n_backfill: u32,
    n_backfill_attempted: u32,
    hdr0_salt: [8]u8,
    hdr1_salt: [8]u8,

    fn zeroed() ShmCkptGuardState {
        return .{
            .has_136 = 0,
            .hdr0_init = 0,
            .hdr1_init = 0,
            .hdr_torn = 0,
            .n_backfill = 0,
            .n_backfill_attempted = 0,
            .hdr0_salt = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
            .hdr1_salt = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
        };
    }
};

fn shmGuardSnapshotsMatch(a: *const ShmCkptGuardState, b: *const ShmCkptGuardState) bool {
    if (a.has_136 != b.has_136) return false;
    if (a.has_136 == 0) return true;
    return a.hdr0_init == b.hdr0_init and
        a.hdr1_init == b.hdr1_init and
        a.n_backfill == b.n_backfill and
        a.n_backfill_attempted == b.n_backfill_attempted and
        std.mem.eql(u8, &a.hdr0_salt, &b.hdr0_salt) and
        std.mem.eql(u8, &a.hdr1_salt, &b.hdr1_salt);
}

fn isShmGuardStillValidForRead(recorded: *const ShmCkptGuardState, now: *const ShmCkptGuardState) bool {
    if (recorded.has_136 == 0) {
        if (now.has_136 == 0) return true;
        return now.hdr0_init == 0 and
            now.hdr1_init == 0 and
            now.n_backfill == 0 and
            now.n_backfill_attempted == 0;
    }
    if (now.has_136 == 0) return false;
    return recorded.hdr0_init == now.hdr0_init and
        recorded.hdr1_init == now.hdr1_init and
        recorded.n_backfill == now.n_backfill and
        recorded.n_backfill_attempted == now.n_backfill_attempted and
        std.mem.eql(u8, &recorded.hdr0_salt, &now.hdr0_salt) and
        std.mem.eql(u8, &recorded.hdr1_salt, &now.hdr1_salt);
}

const ShmProbeCacheEntry = struct {
    dev: u64,
    ino: u64,
    fd: c_int,
};

var inproc_shm_holders_ptr: ?[*]usize = null;
var inproc_shm_holders_len: usize = 0;
var inproc_shm_holders_cap: usize = 0;
var shm_probe_cache_ptr: ?[*]ShmProbeCacheEntry = null;
var shm_probe_cache_len: usize = 0;
var shm_probe_cache_cap: usize = 0;

inline fn shmProbeLock() ?*sqlite3_mutex {
    const m = sqlite3_mutex_alloc(SQLITE_MUTEX_STATIC_VFS3);
    sqlite3_mutex_enter(m);
    return m;
}

inline fn shmProbeUnlock(m: ?*sqlite3_mutex) void {
    sqlite3_mutex_leave(m);
}

fn closeRawPosixFd(fd: c_int) void {
    if (fd < 0) return;
    const os_tag = @import("builtin").os.tag;
    if (comptime os_tag == .linux) {
        _ = std.os.linux.close(fd);
    } else if (comptime os_tag != .windows) {
        _ = std.c.close(fd);
    }
}

fn drainShmProbeCacheLocked() void {
    if (shm_probe_cache_ptr) |arr| {
        for (0..shm_probe_cache_len) |idx| {
            closeRawPosixFd(arr[idx].fd);
        }
        sqlite3_free(@ptrCast(arr));
        shm_probe_cache_ptr = null;
    }
    shm_probe_cache_len = 0;
    shm_probe_cache_cap = 0;
}

fn ensureShmProbeCacheSpareSlotLocked() bool {
    if (shm_probe_cache_len < shm_probe_cache_cap) return true;
    const new_cap: usize = if (shm_probe_cache_cap == 0) 8 else shm_probe_cache_cap * 2;
    const raw = sqlite3_realloc64(@ptrCast(shm_probe_cache_ptr), @intCast(new_cap * @sizeOf(ShmProbeCacheEntry))) orelse return false;
    shm_probe_cache_ptr = @ptrCast(@alignCast(raw));
    shm_probe_cache_cap = new_cap;
    return true;
}

fn registerInprocShmHolder(token: usize) bool {
    if (token == 0) return false;
    const mtx = shmProbeLock();
    defer shmProbeUnlock(mtx);
    if (inproc_shm_holders_ptr) |arr| {
        for (0..inproc_shm_holders_len) |idx| {
            if (arr[idx] == token) return true;
        }
    }
    if (inproc_shm_holders_len == inproc_shm_holders_cap) {
        const new_cap: usize = if (inproc_shm_holders_cap == 0) 8 else inproc_shm_holders_cap * 2;
        const raw = sqlite3_realloc64(@ptrCast(inproc_shm_holders_ptr), @intCast(new_cap * @sizeOf(usize))) orelse return false;
        inproc_shm_holders_ptr = @ptrCast(@alignCast(raw));
        inproc_shm_holders_cap = new_cap;
    }
    inproc_shm_holders_ptr.?[inproc_shm_holders_len] = token;
    inproc_shm_holders_len += 1;
    return true;
}

fn unregisterInprocShmHolder(token: usize) void {
    if (token == 0) return;
    const mtx = shmProbeLock();
    defer shmProbeUnlock(mtx);
    if (inproc_shm_holders_ptr) |arr| {
        var idx: usize = 0;
        while (idx < inproc_shm_holders_len) : (idx += 1) {
            if (arr[idx] == token) {
                inproc_shm_holders_len -= 1;
                arr[idx] = arr[inproc_shm_holders_len];
                break;
            }
        }
    }
    if (inproc_shm_holders_len == 0) {
        if (inproc_shm_holders_ptr) |arr| {
            sqlite3_free(@ptrCast(arr));
            inproc_shm_holders_ptr = null;
            inproc_shm_holders_cap = 0;
        }
        drainShmProbeCacheLocked();
    }
}

const ShmStatMeta = struct {
    exists: bool,
    dev: u64,
    ino: u64,
    size: u64,
};

fn statShmPathNoFollow(path_z: [*:0]const u8, out: *ShmStatMeta) c_int {
    const os_tag = @import("builtin").os.tag;
    if (comptime os_tag == .linux) {
        var sx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(
            std.os.linux.AT.FDCWD,
            path_z,
            std.os.linux.AT.SYMLINK_NOFOLLOW,
            .{ .TYPE = true, .INO = true, .SIZE = true },
            &sx,
        );
        const err = std.os.linux.errno(rc);
        if (err == .NOENT) {
            out.* = .{ .exists = false, .dev = 0, .ino = 0, .size = 0 };
            return SQLITE_OK;
        }
        if (err != .SUCCESS) return SQLITE_IOERR;
        if ((@as(u32, sx.mode) & std.os.linux.S.IFMT) != std.os.linux.S.IFREG) return SQLITE_CANTOPEN;
        out.* = .{
            .exists = true,
            .dev = (@as(u64, sx.dev_major) << 32) | @as(u64, sx.dev_minor),
            .ino = sx.ino,
            .size = sx.size,
        };
        return SQLITE_OK;
    }
    if (comptime os_tag != .windows) {
        var cst: std.c.Stat = undefined;
        std.c._errno().* = 0;
        if (std.c.fstatat(std.c.AT.FDCWD, path_z, &cst, std.c.AT.SYMLINK_NOFOLLOW) != 0) {
            if (std.c._errno().* == @intFromEnum(std.c.E.NOENT)) {
                out.* = .{ .exists = false, .dev = 0, .ino = 0, .size = 0 };
                return SQLITE_OK;
            }
            return SQLITE_IOERR;
        }
        if ((cst.mode & std.c.S.IFMT) != std.c.S.IFREG) return SQLITE_CANTOPEN;
        const dev_u64: u64 = if (@typeInfo(@TypeOf(cst.dev)).int.signedness == .signed)
            @bitCast(@as(i64, cst.dev))
        else
            @intCast(cst.dev);
        out.* = .{
            .exists = true,
            .dev = dev_u64,
            .ino = @intCast(cst.ino),
            .size = if (cst.size > 0) @intCast(cst.size) else 0,
        };
        return SQLITE_OK;
    }
    out.* = .{ .exists = false, .dev = 0, .ino = 0, .size = 0 };
    return SQLITE_OK;
}

const OpenedShmProbeFd = union(enum) {
    regular: struct {
        fd: c_int,
        dev: u64,
        ino: u64,
    },
    non_regular,
    open_failed,
};

fn openRawShmReadOnlyNoFollow(path_z: [*:0]const u8) OpenedShmProbeFd {
    const os_tag = @import("builtin").os.tag;
    if (comptime os_tag == .linux) {
        const flags: std.os.linux.O = .{
            .ACCMODE = .RDONLY,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.os.linux.openat(std.os.linux.AT.FDCWD, path_z, flags, 0);
        if (std.os.linux.errno(rc) != .SUCCESS) return .open_failed;
        const fd: c_int = @intCast(rc);
        var sx: std.os.linux.Statx = undefined;
        const sr = std.os.linux.statx(
            fd,
            "",
            std.os.linux.AT.EMPTY_PATH,
            .{ .TYPE = true, .INO = true },
            &sx,
        );
        if (std.os.linux.errno(sr) != .SUCCESS) {
            closeRawPosixFd(fd);
            return .open_failed;
        }
        if ((@as(u32, sx.mode) & std.os.linux.S.IFMT) != std.os.linux.S.IFREG) {
            closeRawPosixFd(fd);
            return .non_regular;
        }
        return .{ .regular = .{
            .fd = fd,
            .dev = (@as(u64, sx.dev_major) << 32) | @as(u64, sx.dev_minor),
            .ino = sx.ino,
        } };
    }
    if (comptime os_tag != .windows) {
        const flags: std.c.O = .{
            .ACCMODE = .RDONLY,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const fd = std.c.openat(std.c.AT.FDCWD, path_z, flags);
        if (fd < 0) return .open_failed;
        var cst: std.c.Stat = undefined;
        if (std.c.fstat(fd, &cst) != 0) {
            closeRawPosixFd(fd);
            return .open_failed;
        }
        if ((cst.mode & std.c.S.IFMT) != std.c.S.IFREG) {
            closeRawPosixFd(fd);
            return .non_regular;
        }
        const dev_u64: u64 = if (@typeInfo(@TypeOf(cst.dev)).int.signedness == .signed)
            @bitCast(@as(i64, cst.dev))
        else
            @intCast(cst.dev);
        return .{ .regular = .{
            .fd = fd,
            .dev = dev_u64,
            .ino = @intCast(cst.ino),
        } };
    }
    return .open_failed;
}

fn preadExact136(fd: c_int, out_buf: *[136]u8) ?usize {
    const os_tag = @import("builtin").os.tag;
    var off: usize = 0;
    while (off < 136) {
        if (comptime os_tag == .linux) {
            const rc = std.os.linux.pread(fd, out_buf[off..].ptr, 136 - off, @intCast(off));
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return null;
            if (rc == 0) break;
            off += rc;
        } else if (comptime os_tag != .windows) {
            const n = std.c.pread(fd, out_buf[off..].ptr, 136 - off, @intCast(off));
            if (n < 0) {
                if (std.c._errno().* == @intFromEnum(std.c.E.INTR)) continue;
                return null;
            }
            if (n == 0) break;
            off += @intCast(n);
        } else {
            return 0;
        }
    }
    return off;
}

/// Probes `<db>-shm` bytes `0..136` strictly read-only (`O_RDONLY | O_NOFOLLOW | O_CLOEXEC`,
/// zero writes, zero `fchown` even when `euid == 0`). Holds SQLite's static blocking mutex
/// `SQLITE_MUTEX_STATIC_VFS3` across cache lookup + `openat` + `pread` so `drainShmProbeCacheLocked`
/// can never close a cached fd mid-`pread`, and caches every opened regular `<db>-shm` fd
/// whenever `inproc_shm_holders_len > 0` (even on `(dev, ino)` race replacement) so `close(2)`
/// never drops sibling in-process POSIX `fcntl` record locks.
fn probeMainDbShmGuard(main_db: *RoWalFile, out: *ShmCkptGuardState) c_int {
    out.* = ShmCkptGuardState.zeroed();
    const os_tag = @import("builtin").os.tag;
    if (comptime os_tag == .windows) return SQLITE_OK;
    const shm_path_z = main_db.shm_path orelse return SQLITE_OK;

    var meta: ShmStatMeta = undefined;
    const st_rc = statShmPathNoFollow(shm_path_z, &meta);
    if (st_rc != SQLITE_OK) return st_rc;
    if (!meta.exists or meta.size < 136) return SQLITE_OK;

    var raw: [136]u8 = @splat(0);
    var nread_opt: ?usize = null;

    {
        const mtx = shmProbeLock();
        defer shmProbeUnlock(mtx);

        const keep_open = inproc_shm_holders_len > 0;
        var cached_fd: c_int = -1;
        if (keep_open) {
            if (shm_probe_cache_ptr) |arr| {
                for (0..shm_probe_cache_len) |idx| {
                    if (arr[idx].dev == meta.dev and arr[idx].ino == meta.ino) {
                        cached_fd = arr[idx].fd;
                        break;
                    }
                }
            }
        }

        if (cached_fd >= 0) {
            nread_opt = preadExact136(cached_fd, &raw);
        } else {
            if (keep_open and !ensureShmProbeCacheSpareSlotLocked()) {
                return SQLITE_NOMEM;
            }
            switch (openRawShmReadOnlyNoFollow(shm_path_z)) {
                .non_regular => return SQLITE_CANTOPEN,
                .open_failed => {
                    var meta2: ShmStatMeta = undefined;
                    const st2_rc = statShmPathNoFollow(shm_path_z, &meta2);
                    if (st2_rc != SQLITE_OK) return st2_rc;
                    if (!meta2.exists or meta2.size < 136) return SQLITE_OK;
                    return SQLITE_BUSY;
                },
                .regular => |opened| {
                    if (keep_open) {
                        // Cache `(opened.dev, opened.ino, opened.fd)` BEFORE checking against
                        // `meta` so `close(2)` is never called on a regular `<db>-shm` file
                        // while any in-process SHM holder is active.
                        shm_probe_cache_ptr.?[shm_probe_cache_len] = .{
                            .dev = opened.dev,
                            .ino = opened.ino,
                            .fd = opened.fd,
                        };
                        shm_probe_cache_len += 1;
                        if (opened.dev != meta.dev or opened.ino != meta.ino) {
                            return SQLITE_BUSY;
                        }
                        nread_opt = preadExact136(opened.fd, &raw);
                    } else {
                        defer closeRawPosixFd(opened.fd);
                        if (opened.dev != meta.dev or opened.ino != meta.ino) {
                            return SQLITE_BUSY;
                        }
                        nread_opt = preadExact136(opened.fd, &raw);
                    }
                },
            }
        }
    }

    const nread = nread_opt orelse return SQLITE_IOERR;
    if (nread < 136) return SQLITE_OK;

    const native_endian = @import("builtin").cpu.arch.endian();
    const hdr0_init = raw[12];
    const hdr1_init = raw[60];
    const hdr_torn: u8 = if ((hdr0_init != 0 or hdr1_init != 0) and !std.mem.eql(u8, raw[0..48], raw[48..96])) 1 else 0;
    out.* = .{
        .has_136 = 1,
        .hdr0_init = hdr0_init,
        .hdr1_init = hdr1_init,
        .hdr_torn = hdr_torn,
        .n_backfill = std.mem.readInt(u32, raw[96..100], native_endian),
        .n_backfill_attempted = std.mem.readInt(u32, raw[128..132], native_endian),
        .hdr0_salt = raw[32..40].*,
        .hdr1_salt = raw[80..88].*,
    };
    return SQLITE_OK;
}

const RoWalFile = extern struct {
    base: sqlite3_file,
    shm_regions: ?[*]?[*]u8,
    shm_region_count: c_int,
    shm_region_size: c_int,
    lock_level: c_int,
    shm_shared_mask: u16,
    shm_excl_mask: u16,
    file_kind: u8,
    shm_mode: u8,
    virtual_empty_wal: u8,
    force_heap_shm: u8,
    snap_captured: u8,
    snap_cc_armed: u8,
    in_open_list: u8,
    _pad: u8,
    snap_change_counter: u32,
    _pad2: u32,
    snap_shm_guard: ShmCkptGuardState,
    snap_len: i64,
    snap_db_size: i64,
    snap_buf: ?[*]u8,
    db_path: ?[*:0]u8,
    shm_path: ?[*:0]u8,
    db_path_len: usize,
    main_peer: ?*RoWalFile,
    wal_peer: ?*RoWalFile,
    prev_main: ?*RoWalFile,
    next_main: ?*RoWalFile,

    const parent_offset: usize = std.mem.alignForward(usize, @sizeOf(RoWalFile), 16);

    inline fn fromBase(pFile: *sqlite3_file) *RoWalFile {
        return @ptrCast(@alignCast(pFile));
    }

    inline fn parentFile(self: *RoWalFile) *sqlite3_file {
        return @ptrFromInt(@intFromPtr(self) + parent_offset);
    }

    fn freeHeapShm(self: *RoWalFile) void {
        if (self.shm_regions) |regions| {
            const count: usize = if (self.shm_region_count > 0) @intCast(self.shm_region_count) else 0;
            for (0..count) |idx| {
                if (regions[idx]) |page| {
                    sqlite3_free(page);
                    regions[idx] = null;
                }
            }
            sqlite3_free(@ptrCast(regions));
            self.shm_regions = null;
        }
        self.shm_region_count = 0;
        self.shm_region_size = 0;
        self.shm_shared_mask = 0;
        self.shm_excl_mask = 0;
    }

    fn freeWalSnapshot(self: *RoWalFile) void {
        if (self.snap_buf) |buf| {
            sqlite3_free(buf);
            self.snap_buf = null;
        }
        self.snap_len = 0;
        self.snap_captured = 0;
    }
};

var ro_wal_link_spin: std.atomic.Value(u8) = .init(0);
var ro_wal_open_mains_head: ?*RoWalFile = null;
threadlocal var tls_last_main_db_addr: usize = 0;

inline fn roWalLinkLock() void {
    while (ro_wal_link_spin.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

inline fn roWalLinkUnlock() void {
    ro_wal_link_spin.store(0, .release);
}

fn registerMainRoWalFile(self: *RoWalFile) void {
    roWalLinkLock();
    defer roWalLinkUnlock();
    self.prev_main = null;
    self.next_main = ro_wal_open_mains_head;
    if (ro_wal_open_mains_head) |head| {
        head.prev_main = self;
    }
    ro_wal_open_mains_head = self;
    self.in_open_list = 1;
    tls_last_main_db_addr = @intFromPtr(self);
}

fn pairWalWithMainRoWalFile(wal_file: *RoWalFile, wal_name: []const u8) ?*RoWalFile {
    if (!std.mem.endsWith(u8, wal_name, "-wal") or wal_name.len <= 4) return null;
    const base_path = wal_name[0 .. wal_name.len - 4];
    const prefer_addr = tls_last_main_db_addr;

    roWalLinkLock();
    defer roWalLinkUnlock();

    var fallback: ?*RoWalFile = null;
    var cur = ro_wal_open_mains_head;
    while (cur) |cand| : (cur = cand.next_main) {
        if (cand.wal_peer != null) continue;
        const cptr = cand.db_path orelse continue;
        const cslice = cptr[0..cand.db_path_len];
        if (!std.mem.eql(u8, cslice, base_path)) continue;
        if (@intFromPtr(cand) == prefer_addr) {
            cand.wal_peer = wal_file;
            wal_file.main_peer = cand;
            return cand;
        }
        if (fallback == null) fallback = cand;
    }
    if (fallback) |cand| {
        cand.wal_peer = wal_file;
        wal_file.main_peer = cand;
        return cand;
    }
    return null;
}

fn unlinkRoWalPeersOnClose(self: *RoWalFile) void {
    if (tls_last_main_db_addr == @intFromPtr(self)) {
        tls_last_main_db_addr = 0;
    }
    roWalLinkLock();
    defer roWalLinkUnlock();
    if (self.in_open_list != 0) {
        if (self.prev_main) |p| {
            p.next_main = self.next_main;
        } else if (ro_wal_open_mains_head == self) {
            ro_wal_open_mains_head = self.next_main;
        }
        if (self.next_main) |n| {
            n.prev_main = self.prev_main;
        }
        self.prev_main = null;
        self.next_main = null;
        self.in_open_list = 0;
    }
    if (self.wal_peer) |w| {
        w.main_peer = null;
        self.wal_peer = null;
    }
    if (self.main_peer) |m| {
        if (m.wal_peer == self) m.wal_peer = null;
        self.main_peer = null;
    }
}

fn readMainDbChangeCounterAndSize(main_db: *RoWalFile, out_cc: *u32, out_size: *i64) c_int {
    const pMainSub = main_db.parentFile();
    const pm = pMainSub.pMethods orelse return SQLITE_IOERR;
    const size_fn = pm.xFileSize orelse return SQLITE_IOERR;
    const read_fn = pm.xRead orelse return SQLITE_IOERR;

    var db_sz: i64 = 0;
    const sz_rc = size_fn(pMainSub, &db_sz);
    if (sz_rc != SQLITE_OK) return sz_rc;
    out_size.* = db_sz;
    if (db_sz < 28) {
        out_cc.* = 0;
        return SQLITE_OK;
    }
    var cc_bytes: [4]u8 = .{ 0, 0, 0, 0 };
    const rd_rc = read_fn(pMainSub, &cc_bytes, 4, 24);
    if (rd_rc != SQLITE_OK and rd_rc != SQLITE_IOERR_SHORT_READ) return rd_rc;
    out_cc.* = std.mem.readInt(u32, &cc_bytes, .big);
    return SQLITE_OK;
}

fn armMainDbEmptyWalSnapshotGuard(main_db: *RoWalFile) c_int {
    var attempt: usize = 0;
    while (attempt < 8) : (attempt += 1) {
        var cc1: u32 = 0;
        var db_sz1: i64 = 0;
        const rc1 = readMainDbChangeCounterAndSize(main_db, &cc1, &db_sz1);
        if (rc1 != SQLITE_OK) return rc1;

        var shm1: ShmCkptGuardState = ShmCkptGuardState.zeroed();
        const src1 = probeMainDbShmGuard(main_db, &shm1);
        if (src1 == SQLITE_BUSY) continue;
        if (src1 != SQLITE_OK) return src1;
        if (shm1.hdr_torn != 0) continue;

        var cc2: u32 = 0;
        var db_sz2: i64 = 0;
        const rc2 = readMainDbChangeCounterAndSize(main_db, &cc2, &db_sz2);
        if (rc2 != SQLITE_OK) return rc2;

        var shm2: ShmCkptGuardState = ShmCkptGuardState.zeroed();
        const src2 = probeMainDbShmGuard(main_db, &shm2);
        if (src2 == SQLITE_BUSY) continue;
        if (src2 != SQLITE_OK) return src2;
        if (shm2.hdr_torn != 0 or cc1 != cc2 or db_sz1 != db_sz2 or !shmGuardSnapshotsMatch(&shm1, &shm2)) {
            continue;
        }

        main_db.snap_change_counter = cc2;
        main_db.snap_db_size = db_sz2;
        main_db.snap_shm_guard = shm2;
        main_db.snap_cc_armed = 1;
        return SQLITE_OK;
    }
    return SQLITE_BUSY;
}

/// Captures an immutable heap snapshot of `<db>-wal` bracketed by reading `MAIN_DB` header
/// change counter (`bytes 24..28`, big-endian `u32`), `<db>-shm` checkpoint/header guard
/// (`bytes 0..136`: `isInit`, `aSalt`, `nBackfill`, `nBackfillAttempted`), and WAL header
/// (`bytes 0..32`, including salt `bytes 16..24`). Retries up to 8 times if a concurrent
/// writer/checkpointer mutates `MAIN_DB`, checkpoints pages `pgno >= 2`, or wraps/truncates
/// `<db>-wal` mid-slurp; returns `SQLITE_BUSY` if still unstable.
fn ensureHeapWalSnapshot(wal_file: *RoWalFile, main_db_opt: ?*RoWalFile) c_int {
    if (wal_file.snap_captured != 0) return SQLITE_OK;
    if (wal_file.virtual_empty_wal != 0) {
        if (main_db_opt) |main_db| {
            const rc = armMainDbEmptyWalSnapshotGuard(main_db);
            if (rc != SQLITE_OK) return rc;
        }
        wal_file.snap_buf = null;
        wal_file.snap_len = 0;
        wal_file.snap_captured = 1;
        return SQLITE_OK;
    }

    const pWalSub = wal_file.parentFile();
    const wpm = pWalSub.pMethods orelse return SQLITE_IOERR;
    const wsize_fn = wpm.xFileSize orelse return SQLITE_IOERR;
    const wread_fn = wpm.xRead orelse return SQLITE_IOERR;

    var attempt: usize = 0;
    while (attempt < 8) : (attempt += 1) {
        var cc1: u32 = 0;
        var db_sz1: i64 = 0;
        var shm1: ShmCkptGuardState = ShmCkptGuardState.zeroed();
        if (main_db_opt) |main_db| {
            const rc1 = readMainDbChangeCounterAndSize(main_db, &cc1, &db_sz1);
            if (rc1 != SQLITE_OK) return rc1;
            const src1 = probeMainDbShmGuard(main_db, &shm1);
            if (src1 == SQLITE_BUSY) continue;
            if (src1 != SQLITE_OK) return src1;
            if (shm1.hdr_torn != 0) continue;
        }

        var wal_sz1: i64 = 0;
        const wsz1_rc = wsize_fn(pWalSub, &wal_sz1);
        if (wsz1_rc != SQLITE_OK) return wsz1_rc;
        if (wal_sz1 < 0) return SQLITE_IOERR;

        var hdr1: [32]u8 = undefined;
        if (wal_sz1 >= 32) {
            const h1_rc = wread_fn(pWalSub, &hdr1, 32, 0);
            if (h1_rc == SQLITE_IOERR_SHORT_READ) continue;
            if (h1_rc != SQLITE_OK) return h1_rc;
        }

        var buf_ptr: ?[*]u8 = null;
        if (wal_sz1 > 0) {
            const alloc_bytes = std.math.cast(u64, wal_sz1) orelse return SQLITE_NOMEM;
            const raw = sqlite3_malloc64(alloc_bytes) orelse return SQLITE_NOMEM;
            buf_ptr = @ptrCast(raw);

            var off: i64 = 0;
            var short_or_err: c_int = SQLITE_OK;
            while (off < wal_sz1) {
                const rem = wal_sz1 - off;
                const chunk: c_int = @intCast(@min(rem, @as(i64, 1 << 20)));
                const dst: *anyopaque = @ptrCast(buf_ptr.? + @as(usize, @intCast(off)));
                const rrc = wread_fn(pWalSub, dst, chunk, off);
                if (rrc != SQLITE_OK) {
                    short_or_err = rrc;
                    break;
                }
                off += @as(i64, chunk);
            }
            if (short_or_err != SQLITE_OK) {
                sqlite3_free(raw);
                if (short_or_err == SQLITE_IOERR_SHORT_READ) continue;
                return short_or_err;
            }
        }

        var wal_sz2: i64 = 0;
        const wsz2_rc = wsize_fn(pWalSub, &wal_sz2);
        if (wsz2_rc != SQLITE_OK) {
            if (buf_ptr) |b| sqlite3_free(b);
            return wsz2_rc;
        }

        var unstable = (wal_sz2 < wal_sz1) or ((wal_sz1 >= 32) != (wal_sz2 >= 32));
        if (!unstable and wal_sz1 >= 32) {
            var hdr2: [32]u8 = undefined;
            const h2_rc = wread_fn(pWalSub, &hdr2, 32, 0);
            if (h2_rc == SQLITE_IOERR_SHORT_READ) {
                unstable = true;
            } else if (h2_rc != SQLITE_OK) {
                if (buf_ptr) |b| sqlite3_free(b);
                return h2_rc;
            } else {
                const snap_hdr = buf_ptr.?[0..32];
                if (!std.mem.eql(u8, hdr1[0..32], snap_hdr) or
                    !std.mem.eql(u8, hdr1[0..32], hdr2[0..32]))
                {
                    unstable = true;
                }
            }
        }

        var cc2: u32 = 0;
        var db_sz2: i64 = 0;
        var shm2: ShmCkptGuardState = ShmCkptGuardState.zeroed();
        if (!unstable) {
            if (main_db_opt) |main_db| {
                const rc2 = readMainDbChangeCounterAndSize(main_db, &cc2, &db_sz2);
                if (rc2 != SQLITE_OK) {
                    if (buf_ptr) |b| sqlite3_free(b);
                    return rc2;
                }
                const src2 = probeMainDbShmGuard(main_db, &shm2);
                if (src2 == SQLITE_BUSY) {
                    unstable = true;
                } else if (src2 != SQLITE_OK) {
                    if (buf_ptr) |b| sqlite3_free(b);
                    return src2;
                } else if (shm2.hdr_torn != 0 or cc1 != cc2 or db_sz1 != db_sz2 or !shmGuardSnapshotsMatch(&shm1, &shm2)) {
                    unstable = true;
                }
            }
        }

        if (unstable) {
            if (buf_ptr) |b| sqlite3_free(b);
            continue;
        }

        wal_file.snap_buf = buf_ptr;
        wal_file.snap_len = wal_sz1;
        wal_file.snap_captured = 1;
        if (main_db_opt) |main_db| {
            main_db.snap_change_counter = cc2;
            main_db.snap_db_size = db_sz2;
            main_db.snap_shm_guard = shm2;
            main_db.snap_cc_armed = 1;
        }
        return SQLITE_OK;
    }
    return SQLITE_BUSY;
}

fn roWalIoClose(pFile: *sqlite3_file) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    unlinkRoWalPeersOnClose(self);
    const pSub = self.parentFile();
    if (self.shm_mode == ro_shm_parent) {
        if (pSub.pMethods) |pm| {
            if (pm.xShmUnmap) |unmap_fn| _ = unmap_fn(pSub, 0);
        }
        self.shm_mode = ro_shm_uninit;
        unregisterInprocShmHolder(@intFromPtr(self));
    }
    self.freeHeapShm();
    self.freeWalSnapshot();
    if (self.db_path) |dp| {
        sqlite3_free(@ptrCast(@constCast(dp)));
        self.db_path = null;
        self.db_path_len = 0;
    }
    if (self.shm_path) |sp| {
        sqlite3_free(@ptrCast(@constCast(sp)));
        self.shm_path = null;
    }
    if (self.virtual_empty_wal != 0) {
        return SQLITE_OK;
    }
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
    const amt: usize = @intCast(iAmt);
    const dst: [*]u8 = @ptrCast(zBuf);

    if (self.file_kind == ro_file_kind_wal) {
        if (self.virtual_empty_wal != 0) {
            @memset(dst[0..amt], 0);
            return SQLITE_IOERR_SHORT_READ;
        }
        if (self.snap_captured == 0) {
            if (self.main_peer) |m| {
                if (m.shm_mode == ro_shm_heap) {
                    const snap_rc = ensureHeapWalSnapshot(self, m);
                    if (snap_rc != SQLITE_OK) return snap_rc;
                }
            }
        }
        if (self.snap_captured != 0) {
            if (iOfst >= self.snap_len) {
                @memset(dst[0..amt], 0);
                return SQLITE_IOERR_SHORT_READ;
            }
            const start: usize = @intCast(iOfst);
            const avail: usize = @intCast(self.snap_len - iOfst);
            if (avail < amt) {
                if (self.snap_buf) |b| @memcpy(dst[0..avail], b[start .. start + avail]);
                @memset(dst[avail..amt], 0);
                return SQLITE_IOERR_SHORT_READ;
            }
            @memcpy(dst[0..amt], self.snap_buf.?[start .. start + amt]);
            return SQLITE_OK;
        }
    }

    if (self.file_kind == ro_file_kind_main_db) {
        tls_last_main_db_addr = @intFromPtr(self);
    }

    const pSub = self.parentFile();
    const pm = pSub.pMethods orelse return SQLITE_IOERR;
    const read_fn = pm.xRead orelse return SQLITE_IOERR;
    const rc = read_fn(pSub, zBuf, iAmt, iOfst);
    if ((rc == SQLITE_OK or rc == SQLITE_IOERR_SHORT_READ) and
        self.file_kind == ro_file_kind_main_db and
        self.shm_mode == ro_shm_heap and
        self.snap_cc_armed != 0)
    {
        var cc_now: u32 = 0;
        var db_sz_now: i64 = 0;
        const cc_rc = readMainDbChangeCounterAndSize(self, &cc_now, &db_sz_now);
        if (cc_rc != SQLITE_OK) return cc_rc;
        if (iOfst <= 24 and iOfst + @as(i64, iAmt) >= 28) {
            const rel: usize = @intCast(24 - iOfst);
            const buf_cc = std.mem.readInt(u32, dst[rel..][0..4], .big);
            if (buf_cc != self.snap_change_counter) return SQLITE_BUSY;
        }
        if (cc_now != self.snap_change_counter or db_sz_now != self.snap_db_size) {
            return SQLITE_BUSY;
        }
        var shm_now: ShmCkptGuardState = ShmCkptGuardState.zeroed();
        const shm_rc = probeMainDbShmGuard(self, &shm_now);
        if (shm_rc != SQLITE_OK) return shm_rc;
        if (!isShmGuardStillValidForRead(&self.snap_shm_guard, &shm_now)) {
            return SQLITE_BUSY;
        }
    }
    return rc;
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
    if (self.file_kind == ro_file_kind_wal) {
        if (self.virtual_empty_wal != 0) {
            pSize.* = 0;
            return SQLITE_OK;
        }
        if (self.snap_captured == 0) {
            if (self.main_peer) |m| {
                if (m.shm_mode == ro_shm_heap) {
                    const snap_rc = ensureHeapWalSnapshot(self, m);
                    if (snap_rc != SQLITE_OK) return snap_rc;
                }
            }
        }
        if (self.snap_captured != 0) {
            pSize.* = self.snap_len;
            return SQLITE_OK;
        }
    }
    if (self.file_kind == ro_file_kind_main_db) {
        tls_last_main_db_addr = @intFromPtr(self);
    }
    const pSub = self.parentFile();
    const pm = pSub.pMethods orelse return SQLITE_IOERR;
    const size_fn = pm.xFileSize orelse return SQLITE_IOERR;
    return size_fn(pSub, pSize);
}

fn roWalIoLock(pFile: *sqlite3_file, eLock: c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (eLock > SQLITE_LOCK_SHARED) return SQLITE_BUSY;
    if (self.file_kind == ro_file_kind_main_db) {
        tls_last_main_db_addr = @intFromPtr(self);
    }
    if (self.virtual_empty_wal == 0) {
        const pSub = self.parentFile();
        if (pSub.pMethods) |pm| {
            if (pm.xLock) |lock_fn| {
                const rc = lock_fn(pSub, eLock);
                if (rc != SQLITE_OK) return rc;
            }
        }
    }
    if (eLock > self.lock_level) {
        const prev_level = self.lock_level;
        self.lock_level = eLock;
        if (self.file_kind == ro_file_kind_main_db and self.shm_mode == ro_shm_heap and self.snap_cc_armed == 0) {
            if (self.wal_peer) |w| {
                if (w.virtual_empty_wal != 0) {
                    const arm_rc = armMainDbEmptyWalSnapshotGuard(self);
                    if (arm_rc != SQLITE_OK) {
                        self.lock_level = prev_level;
                        if (self.virtual_empty_wal == 0) {
                            const pSub = self.parentFile();
                            if (pSub.pMethods) |pm| {
                                if (pm.xUnlock) |unlock_fn| _ = unlock_fn(pSub, prev_level);
                            }
                        }
                        return arm_rc;
                    }
                }
            }
        }
    }
    return SQLITE_OK;
}

fn roWalIoUnlock(pFile: *sqlite3_file, eLock: c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.virtual_empty_wal == 0) {
        const pSub = self.parentFile();
        if (pSub.pMethods) |pm| {
            if (pm.xUnlock) |unlock_fn| {
                const rc = unlock_fn(pSub, eLock);
                if (rc != SQLITE_OK) return rc;
            }
        }
    }
    if (eLock < self.lock_level) {
        self.lock_level = @max(eLock, SQLITE_LOCK_NONE);
        if (self.lock_level == SQLITE_LOCK_NONE and self.file_kind == ro_file_kind_main_db) {
            if (self.wal_peer) |w| {
                if (w.virtual_empty_wal != 0) {
                    self.snap_cc_armed = 0;
                }
            }
        }
    }
    return SQLITE_OK;
}

fn roWalIoCheckReservedLock(pFile: *sqlite3_file, pResOut: *c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.virtual_empty_wal == 0) {
        const pSub = self.parentFile();
        if (pSub.pMethods) |pm| {
            if (pm.xCheckReservedLock) |chk_fn| return chk_fn(pSub, pResOut);
        }
    }
    pResOut.* = 0;
    return SQLITE_OK;
}

fn roWalIoFileControl(pFile: *sqlite3_file, op: c_int, pArg: ?*anyopaque) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    switch (op) {
        SQLITE_FCNTL_LOCKSTATE => {
            if (pArg) |arg| {
                const out: *c_int = @ptrCast(@alignCast(arg));
                out.* = self.lock_level;
                return SQLITE_OK;
            }
            return SQLITE_NOTFOUND;
        },
        SQLITE_FCNTL_PERSIST_WAL => {
            if (pArg) |arg| {
                const val: *c_int = @ptrCast(@alignCast(arg));
                if (val.* < 0) val.* = 1;
            }
            return SQLITE_OK;
        },
        SQLITE_FCNTL_HAS_MOVED => {
            if (pArg) |arg| {
                const out: *c_int = @ptrCast(@alignCast(arg));
                out.* = 0;
                return SQLITE_OK;
            }
            return SQLITE_NOTFOUND;
        },
        SQLITE_FCNTL_LAST_ERRNO, SQLITE_FCNTL_NULL_IO => {
            if (self.virtual_empty_wal == 0) {
                const pSub = self.parentFile();
                if (pSub.pMethods) |pm| {
                    if (pm.xFileControl) |fc_fn| return fc_fn(pSub, op, pArg);
                }
            }
            return SQLITE_NOTFOUND;
        },
        else => return SQLITE_NOTFOUND,
    }
}

fn roWalIoSectorSize(pFile: *sqlite3_file) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.virtual_empty_wal == 0) {
        const pSub = self.parentFile();
        if (pSub.pMethods) |pm| {
            if (pm.xSectorSize) |ss_fn| return ss_fn(pSub);
        }
    }
    return 4096;
}

fn roWalIoDeviceCharacteristics(pFile: *sqlite3_file) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.virtual_empty_wal == 0) {
        const pSub = self.parentFile();
        if (pSub.pMethods) |pm| {
            if (pm.xDeviceCharacteristics) |dc_fn| {
                return dc_fn(pSub) & ~SQLITE_IOCAP_IMMUTABLE;
            }
        }
    }
    return 0;
}

fn roWalIoShmMap(
    pFile: *sqlite3_file,
    iRegion: c_int,
    szRegion: c_int,
    bExtend: c_int,
    pp: *?*volatile anyopaque,
) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    pp.* = null;
    if (iRegion < 0 or szRegion <= 0) return SQLITE_IOERR;

    if (self.shm_mode == ro_shm_uninit) {
        if (self.force_heap_shm == 0 and !isRootEuid()) {
            const pSub = self.parentFile();
            if (pSub.pMethods) |pm| {
                if (pm.xShmMap) |sub_map| {
                    if (!registerInprocShmHolder(@intFromPtr(self))) return SQLITE_NOMEM;
                    const sub_rc = sub_map(pSub, iRegion, szRegion, 0, pp);
                    if (sub_rc == SQLITE_OK or sub_rc == SQLITE_READONLY) {
                        if (pp.* != null) {
                            self.shm_mode = ro_shm_parent;
                            return SQLITE_READONLY;
                        }
                        if (pm.xShmUnmap) |unmap_fn| _ = unmap_fn(pSub, 0);
                        unregisterInprocShmHolder(@intFromPtr(self));
                    } else if ((sub_rc & 0xff) == SQLITE_BUSY or (sub_rc & 0xff) == SQLITE_NOMEM) {
                        unregisterInprocShmHolder(@intFromPtr(self));
                        return sub_rc;
                    } else {
                        // Includes `SQLITE_READONLY_CANTINIT` (no writer holds `DMS`) and
                        // `SQLITE_CANTOPEN` (missing `-shm`): unmap immediately so `"unix"` VFS
                        // never retains an `isReadonly = 1` `unixShmNode` on `pInode` that would
                        // poison a later in-process read-write connection, and use `.heap_shm`
                        // with a change-counter-guarded WAL snapshot.
                        if (pm.xShmUnmap) |unmap_fn| _ = unmap_fn(pSub, 0);
                        unregisterInprocShmHolder(@intFromPtr(self));
                    }
                }
            }
        }
        self.shm_mode = ro_shm_heap;
        if (self.wal_peer) |w| {
            const snap_rc = ensureHeapWalSnapshot(w, self);
            if (snap_rc != SQLITE_OK) {
                self.shm_mode = ro_shm_uninit;
                pp.* = null;
                return snap_rc;
            }
        }
    } else if (self.shm_mode == ro_shm_parent) {
        const pSub = self.parentFile();
        const pm = pSub.pMethods orelse return SQLITE_IOERR;
        const sub_map = pm.xShmMap orelse return SQLITE_IOERR;
        const sub_rc = sub_map(pSub, iRegion, szRegion, 0, pp);
        if (sub_rc == SQLITE_READONLY_CANTINIT) return SQLITE_READONLY_CANTINIT;
        if (sub_rc == SQLITE_OK or sub_rc == SQLITE_READONLY) {
            if (pp.* == null) {
                return if (iRegion == 0) SQLITE_BUSY else SQLITE_IOERR_SHMSIZE;
            }
            return SQLITE_READONLY;
        }
        return sub_rc;
    }

    if (self.shm_region_size == 0) {
        self.shm_region_size = szRegion;
    } else if (self.shm_region_size != szRegion) {
        pp.* = null;
        return SQLITE_IOERR;
    }

    if (iRegion >= self.shm_region_count) {
        if (bExtend == 0) {
            pp.* = null;
            return SQLITE_OK;
        }
        const old_count: usize = if (self.shm_region_count > 0) @intCast(self.shm_region_count) else 0;
        const new_count: usize = @as(usize, @intCast(iRegion)) + 1;
        const table_bytes: u64 = @intCast(new_count * @sizeOf(?[*]u8));
        const raw_arr = sqlite3_realloc64(@ptrCast(self.shm_regions), table_bytes) orelse {
            pp.* = null;
            return SQLITE_NOMEM;
        };
        const arr: [*]?[*]u8 = @ptrCast(@alignCast(raw_arr));
        for (old_count..new_count) |idx| arr[idx] = null;
        self.shm_regions = arr;

        const page_bytes: usize = @intCast(szRegion);
        var allocated_up_to: usize = old_count;
        while (allocated_up_to < new_count) : (allocated_up_to += 1) {
            const raw_page = sqlite3_malloc64(@intCast(page_bytes)) orelse {
                for (old_count..allocated_up_to) |cleanup_idx| {
                    if (arr[cleanup_idx]) |pg| {
                        sqlite3_free(pg);
                        arr[cleanup_idx] = null;
                    }
                }
                pp.* = null;
                return SQLITE_NOMEM;
            };
            const page_ptr: [*]u8 = @ptrCast(raw_page);
            @memset(page_ptr[0..page_bytes], 0);
            arr[allocated_up_to] = page_ptr;
        }
        self.shm_region_count = @intCast(new_count);
    }

    const regions = self.shm_regions orelse {
        pp.* = null;
        return SQLITE_IOERR;
    };
    const region_ptr = regions[@intCast(iRegion)] orelse {
        pp.* = null;
        return SQLITE_IOERR;
    };
    pp.* = @ptrCast(region_ptr);
    return SQLITE_OK;
}

fn roWalIoShmLock(pFile: *sqlite3_file, offset: c_int, n: c_int, flags: c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.shm_mode == ro_shm_parent) {
        if ((flags & SQLITE_SHM_EXCLUSIVE) != 0) {
            return if ((flags & SQLITE_SHM_LOCK) != 0) SQLITE_BUSY else SQLITE_OK;
        }
        const pSub = self.parentFile();
        const pm = pSub.pMethods orelse return SQLITE_IOERR;
        const lock_fn = pm.xShmLock orelse return SQLITE_IOERR;
        return lock_fn(pSub, offset, n, flags);
    }
    if (offset < 0 or n <= 0 or offset + n > SQLITE_SHM_NLOCK) return SQLITE_IOERR;
    const shift: u4 = @intCast(offset);
    const width: u5 = @intCast(n);
    const mask: u16 = ((@as(u16, 1) << @intCast(width)) - 1) << shift;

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

var ro_wal_shm_barrier_seq: std.atomic.Value(u32) = .init(0);

fn roWalIoShmBarrier(pFile: *sqlite3_file) callconv(.c) void {
    const self = RoWalFile.fromBase(pFile);
    if (self.shm_mode == ro_shm_parent) {
        const pSub = self.parentFile();
        if (pSub.pMethods) |pm| {
            if (pm.xShmBarrier) |bar_fn| {
                bar_fn(pSub);
                return;
            }
        }
    }
    _ = ro_wal_shm_barrier_seq.fetchAdd(1, .seq_cst);
}

fn roWalIoShmUnmap(pFile: *sqlite3_file, _: c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.shm_mode == ro_shm_parent) {
        const pSub = self.parentFile();
        self.shm_mode = ro_shm_uninit;
        self.freeHeapShm();
        var rc: c_int = SQLITE_OK;
        if (pSub.pMethods) |pm| {
            if (pm.xShmUnmap) |unmap_fn| rc = unmap_fn(pSub, 0);
        }
        unregisterInprocShmHolder(@intFromPtr(self));
        return rc;
    }
    self.freeHeapShm();
    if (self.shm_mode == ro_shm_heap) {
        self.shm_mode = ro_shm_uninit;
    }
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

fn roWalVfsOpen(
    pVfs: *sqlite3_vfs,
    zName: ?[*:0]const u8,
    pFile: *sqlite3_file,
    flags: c_int,
    pOutFlags: ?*c_int,
) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    self.* = .{
        .base = .{ .pMethods = null },
        .shm_regions = null,
        .shm_region_count = 0,
        .shm_region_size = 0,
        .lock_level = SQLITE_LOCK_NONE,
        .shm_shared_mask = 0,
        .shm_excl_mask = 0,
        .file_kind = ro_file_kind_other,
        .shm_mode = ro_shm_uninit,
        .virtual_empty_wal = 0,
        .force_heap_shm = 0,
        .snap_captured = 0,
        .snap_cc_armed = 0,
        .in_open_list = 0,
        ._pad = 0,
        .snap_change_counter = 0,
        ._pad2 = 0,
        .snap_shm_guard = ShmCkptGuardState.zeroed(),
        .snap_len = 0,
        .snap_db_size = 0,
        .snap_buf = null,
        .db_path = null,
        .shm_path = null,
        .db_path_len = 0,
        .main_peer = null,
        .wal_peer = null,
        .prev_main = null,
        .next_main = null,
    };
    const pSub = self.parentFile();
    pSub.pMethods = null;

    const name_z = zName orelse return SQLITE_CANTOPEN;
    const allowed_types = SQLITE_OPEN_MAIN_DB | SQLITE_OPEN_WAL | SQLITE_OPEN_MAIN_JOURNAL;
    if ((flags & allowed_types) == 0) return SQLITE_CANTOPEN;

    const is_main_db = (flags & SQLITE_OPEN_MAIN_DB) != 0;
    const is_wal = (flags & SQLITE_OPEN_WAL) != 0;
    self.file_kind = if (is_main_db) ro_file_kind_main_db else if (is_wal) ro_file_kind_wal else ro_file_kind_other;

    if (is_main_db) {
        if ((flags & SQLITE_OPEN_URI) != 0 and sqlite3_uri_boolean(name_z, "metafs_heap_shm", 0) != 0) {
            self.force_heap_shm = 1;
        }
        const plain = std.mem.span(name_z);
        const raw_dp = sqlite3_malloc64(@intCast(plain.len + 1)) orelse return SQLITE_NOMEM;
        const raw_sp = sqlite3_malloc64(@intCast(plain.len + 5)) orelse {
            sqlite3_free(raw_dp);
            return SQLITE_NOMEM;
        };
        const dp: [*]u8 = @ptrCast(raw_dp);
        @memcpy(dp[0..plain.len], plain);
        dp[plain.len] = 0;
        const sp: [*]u8 = @ptrCast(raw_sp);
        @memcpy(sp[0..plain.len], plain);
        @memcpy(sp[plain.len .. plain.len + 4], "-shm");
        sp[plain.len + 4] = 0;
        self.db_path = @ptrCast(dp);
        self.shm_path = @ptrCast(sp);
        self.db_path_len = plain.len;
    }

    const parent = roWalParentVfs(pVfs);
    const open_fn = parent.xOpen orelse {
        if (self.db_path) |dp| {
            sqlite3_free(@ptrCast(@constCast(dp)));
            self.db_path = null;
            self.db_path_len = 0;
        }
        if (self.shm_path) |sp| {
            sqlite3_free(@ptrCast(@constCast(sp)));
            self.shm_path = null;
        }
        return SQLITE_CANTOPEN;
    };
    const ro_flags = (flags & ~(SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_EXCLUSIVE | SQLITE_OPEN_DELETEONCLOSE)) | SQLITE_OPEN_READONLY;
    // Avoid `unixOpen`'s `robustFchown` on WAL/journal fds when running as root (`euid == 0`).
    const sub_flags = if (!is_main_db and isRootEuid())
        (ro_flags & ~(SQLITE_OPEN_WAL | SQLITE_OPEN_MAIN_JOURNAL)) | SQLITE_OPEN_TEMP_JOURNAL
    else
        ro_flags;

    var sub_out: c_int = 0;
    var rc = open_fn(parent, name_z, pSub, sub_flags, &sub_out);
    if (rc == SQLITE_CANTOPEN and is_wal) {
        if (parent.xAccess) |access_fn| {
            var exists: c_int = 1;
            const access_rc = access_fn(parent, name_z, SQLITE_ACCESS_EXISTS, &exists);
            if (access_rc == SQLITE_OK and exists == 0 and isConfirmedAbsentNoFollow(name_z)) {
                if (pSub.pMethods) |pm| {
                    if (pm.xClose) |close_fn| _ = close_fn(pSub);
                    pSub.pMethods = null;
                }
                self.virtual_empty_wal = 1;
                const paired = pairWalWithMainRoWalFile(self, std.mem.span(name_z));
                if (paired) |main_db| {
                    main_db.force_heap_shm = 1;
                    const snap_rc = ensureHeapWalSnapshot(self, main_db);
                    if (snap_rc != SQLITE_OK) {
                        unlinkRoWalPeersOnClose(self);
                        return snap_rc;
                    }
                }
                if (pOutFlags) |out| out.* = ro_flags;
                self.base.pMethods = &ro_wal_io_methods;
                return SQLITE_OK;
            }
            if (access_rc == SQLITE_OK and exists != 0) {
                // Retry once in case a concurrent writer created `<db>-wal` right after `open_fn`;
                // an unreadable `0o000` `-wal` or symlink will still fail closed.
                if (pSub.pMethods) |pm| {
                    if (pm.xClose) |close_fn| _ = close_fn(pSub);
                    pSub.pMethods = null;
                }
                sub_out = 0;
                rc = open_fn(parent, name_z, pSub, sub_flags, &sub_out);
            }
        }
    }
    if (rc != SQLITE_OK) {
        if (pSub.pMethods) |pm| {
            if (pm.xClose) |close_fn| _ = close_fn(pSub);
            pSub.pMethods = null;
        }
        if (self.db_path) |dp| {
            sqlite3_free(@ptrCast(@constCast(dp)));
            self.db_path = null;
            self.db_path_len = 0;
        }
        if (self.shm_path) |sp| {
            sqlite3_free(@ptrCast(@constCast(sp)));
            self.shm_path = null;
        }
        return rc;
    }

    if (is_main_db) {
        registerMainRoWalFile(self);
    } else if (is_wal) {
        const paired = pairWalWithMainRoWalFile(self, std.mem.span(name_z));
        if (paired) |main_db| {
            if (main_db.shm_mode == ro_shm_heap or main_db.force_heap_shm != 0 or isRootEuid()) {
                const snap_rc = ensureHeapWalSnapshot(self, main_db);
                if (snap_rc != SQLITE_OK) {
                    unlinkRoWalPeersOnClose(self);
                    if (pSub.pMethods) |pm| {
                        if (pm.xClose) |close_fn| _ = close_fn(pSub);
                        pSub.pMethods = null;
                    }
                    return snap_rc;
                }
            }
        }
    }

    if (pOutFlags) |out| {
        out.* = ((sub_out & ~(SQLITE_OPEN_READWRITE | SQLITE_OPEN_TEMP_JOURNAL)) |
            (flags & (SQLITE_OPEN_WAL | SQLITE_OPEN_MAIN_JOURNAL)) |
            SQLITE_OPEN_READONLY);
    }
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
    const parent = roWalParentVfs(pVfs);
    const access_fn = parent.xAccess orelse return SQLITE_IOERR;
    return access_fn(parent, zName, flags, pResOut);
}

fn roWalVfsFullPathname(pVfs: *sqlite3_vfs, zName: [*:0]const u8, nOut: c_int, zOut: [*]u8) callconv(.c) c_int {
    const parent = roWalParentVfs(pVfs);
    const fp_fn = parent.xFullPathname orelse return SQLITE_CANTOPEN;
    return fp_fn(parent, zName, nOut, zOut);
}

fn roWalVfsDlOpen(pVfs: *sqlite3_vfs, zFilename: [*:0]const u8) callconv(.c) ?*anyopaque {
    const parent = roWalParentVfs(pVfs);
    return if (parent.xDlOpen) |fn_ptr| fn_ptr(parent, zFilename) else null;
}

fn roWalVfsDlError(pVfs: *sqlite3_vfs, nByte: c_int, zErrMsg: [*]u8) callconv(.c) void {
    const parent = roWalParentVfs(pVfs);
    if (parent.xDlError) |fn_ptr| fn_ptr(parent, nByte, zErrMsg);
}

fn roWalVfsDlSym(pVfs: *sqlite3_vfs, pHandle: ?*anyopaque, zSymbol: [*:0]const u8) callconv(.c) ?sqlite3_dl_sym_ptr {
    const parent = roWalParentVfs(pVfs);
    return if (parent.xDlSym) |fn_ptr| fn_ptr(parent, pHandle, zSymbol) else null;
}

fn roWalVfsDlClose(pVfs: *sqlite3_vfs, pHandle: ?*anyopaque) callconv(.c) void {
    const parent = roWalParentVfs(pVfs);
    if (parent.xDlClose) |fn_ptr| fn_ptr(parent, pHandle);
}

fn roWalVfsRandomness(pVfs: *sqlite3_vfs, nByte: c_int, zOut: [*]u8) callconv(.c) c_int {
    const parent = roWalParentVfs(pVfs);
    return if (parent.xRandomness) |fn_ptr| fn_ptr(parent, nByte, zOut) else 0;
}

fn roWalVfsSleep(pVfs: *sqlite3_vfs, microseconds: c_int) callconv(.c) c_int {
    const parent = roWalParentVfs(pVfs);
    return if (parent.xSleep) |fn_ptr| fn_ptr(parent, microseconds) else 0;
}

fn roWalVfsCurrentTime(pVfs: *sqlite3_vfs, pTimeOut: *f64) callconv(.c) c_int {
    const parent = roWalParentVfs(pVfs);
    return if (parent.xCurrentTime) |fn_ptr| fn_ptr(parent, pTimeOut) else SQLITE_ERROR;
}

fn roWalVfsGetLastError(pVfs: *sqlite3_vfs, nByte: c_int, zErrMsg: [*]u8) callconv(.c) c_int {
    const parent = roWalParentVfs(pVfs);
    return if (parent.xGetLastError) |fn_ptr| fn_ptr(parent, nByte, zErrMsg) else 0;
}

fn roWalVfsCurrentTimeInt64(pVfs: *sqlite3_vfs, pTimeOut: *i64) callconv(.c) c_int {
    const parent = roWalParentVfs(pVfs);
    if (parent.iVersion >= 2) {
        if (parent.xCurrentTimeInt64) |fn_ptr| return fn_ptr(parent, pTimeOut);
    }
    return SQLITE_ERROR;
}

var ro_wal_vfs_instance: sqlite3_vfs = undefined;
var ro_wal_vfs_state: std.atomic.Value(u8) = .init(0); // 0 = uninit, 1 = registering, 2 = registered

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
                .xDlOpen = roWalVfsDlOpen,
                .xDlError = roWalVfsDlError,
                .xDlSym = roWalVfsDlSym,
                .xDlClose = roWalVfsDlClose,
                .xRandomness = roWalVfsRandomness,
                .xSleep = roWalVfsSleep,
                .xCurrentTime = roWalVfsCurrentTime,
                .xGetLastError = roWalVfsGetLastError,
                .xCurrentTimeInt64 = if (has_time64) roWalVfsCurrentTimeInt64 else null,
            };
            if (sqlite3_vfs_register(&ro_wal_vfs_instance, 0) != SQLITE_OK) return error.OpenFailed;
            ro_wal_vfs_state.store(2, .release);
            return;
        }
        std.atomic.spinLoopHint();
    }
}

pub const Db = struct {
    handle: *sqlite3,

    /// Opens an in-memory SQLite connection with mandatory PRAGMAs initialized and verified.
    pub fn openMemory() Error!Db {
        var handle: ?*sqlite3 = null;
        const rc = sqlite3_open_v2(
            ":memory:",
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_MEMORY,
            null,
        );
        if (rc != SQLITE_OK or handle == null) {
            if (handle) |h| _ = sqlite3_close_v2(h);
            return error.OpenFailed;
        }
        var db: Db = .{ .handle = handle.? };
        errdefer db.close();
        try db.initConnectionPragmas(false);
        return db;
    }

    /// Opens a file-backed SQLite connection with mandatory WAL/FK/busy_timeout PRAGMAs
    /// executed and verified before returning (foreign-key & WAL enforcement).
    pub fn openFile(path: [:0]const u8) Error!Db {
        var handle: ?*sqlite3 = null;
        const rc = sqlite3_open_v2(
            path.ptr,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
            null,
        );
        if (rc != SQLITE_OK or handle == null) {
            if (handle) |h| _ = sqlite3_close_v2(h);
            return error.OpenFailed;
        }
        if (!registerInprocShmHolder(@intFromPtr(handle.?))) {
            _ = sqlite3_close_v2(handle.?);
            return error.OutOfMemory;
        }
        var db: Db = .{ .handle = handle.? };
        errdefer db.close();
        try db.initConnectionPragmas(true);
        return db;
    }

    /// Opens an existing file-backed SQLite connection read-only without creating files,
    /// modifying journal mode, or running schema migrations.
    pub fn openFileReadOnly(path: [:0]const u8) Error!Db {
        var handle: ?*sqlite3 = null;
        const rc = sqlite3_open_v2(
            path.ptr,
            &handle,
            SQLITE_OPEN_READONLY,
            null,
        );
        if (rc != SQLITE_OK or handle == null) {
            if (handle) |h| _ = sqlite3_close_v2(h);
            return error.OpenFailed;
        }
        if (!registerInprocShmHolder(@intFromPtr(handle.?))) {
            _ = sqlite3_close_v2(handle.?);
            return error.OutOfMemory;
        }
        var db: Db = .{ .handle = handle.? };
        errdefer db.close();
        db.exec("PRAGMA busy_timeout = 5000;") catch return error.PragmaInitFailed;
        const timeout = db.queryInt("PRAGMA busy_timeout;") catch return error.PragmaInitFailed;
        if (timeout != 5000) return error.PragmaInitFailed;
        db.exec("PRAGMA query_only = ON;") catch return error.PragmaInitFailed;
        const qo = db.queryInt("PRAGMA query_only;") catch return error.PragmaInitFailed;
        if (qo != 1) return error.PragmaInitFailed;
        return db;
    }

    fn buildSqliteFileUriZ(
        allocator: std.mem.Allocator,
        path: []const u8,
        query_suffix: []const u8,
    ) Error![:0]u8 {
        var uri_buf: std.ArrayList(u8) = .empty;
        defer uri_buf.deinit(allocator);
        uri_buf.appendSlice(allocator, "file:") catch return error.OpenFailed;
        for (path) |ch| {
            switch (ch) {
                '%' => uri_buf.appendSlice(allocator, "%25") catch return error.OpenFailed,
                '?' => uri_buf.appendSlice(allocator, "%3F") catch return error.OpenFailed,
                '#' => uri_buf.appendSlice(allocator, "%23") catch return error.OpenFailed,
                ' ' => uri_buf.appendSlice(allocator, "%20") catch return error.OpenFailed,
                else => uri_buf.append(allocator, ch) catch return error.OpenFailed,
            }
        }
        uri_buf.appendSlice(allocator, query_suffix) catch return error.OpenFailed;
        return uri_buf.toOwnedSliceSentinel(allocator, 0) catch return error.OpenFailed;
    }

    /// Opens an existing file-backed SQLite connection read-only with `immutable=1`,
    /// allowing reads in sandboxed / read-only directories where WAL `-shm` cannot be created or written.
    /// Note: uncheckpointed WAL frames may not be visible when opened immutable.
    pub fn openFileReadOnlyImmutable(allocator: std.mem.Allocator, path: []const u8) Error!Db {
        const uri_z = try buildSqliteFileUriZ(allocator, path, "?immutable=1");
        defer allocator.free(uri_z);

        var handle: ?*sqlite3 = null;
        const rc = sqlite3_open_v2(
            uri_z.ptr,
            &handle,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_URI,
            null,
        );
        if (rc != SQLITE_OK or handle == null) {
            if (handle) |h| _ = sqlite3_close_v2(h);
            return error.OpenFailed;
        }
        var db: Db = .{ .handle = handle.? };
        errdefer db.close();
        db.exec("PRAGMA query_only = ON;") catch return error.PragmaInitFailed;
        const qo = db.queryInt("PRAGMA query_only;") catch return error.PragmaInitFailed;
        if (qo != 1) return error.PragmaInitFailed;
        return db;
    }

    fn openRoWalUriZ(uri_ptr: [*:0]const u8) Error!Db {
        try ensureRoWalVfsRegistered();

        var handle: ?*sqlite3 = null;
        const rc = sqlite3_open_v2(
            uri_ptr,
            &handle,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_URI,
            ro_wal_vfs_name.ptr,
        );
        if (rc != SQLITE_OK or handle == null) {
            if (handle) |h| _ = sqlite3_close_v2(h);
            return error.OpenFailed;
        }
        _ = sqlite3_db_config(handle.?, SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
        var db: Db = .{ .handle = handle.? };
        errdefer db.close();
        db.exec("PRAGMA busy_timeout = 5000;") catch return error.PragmaInitFailed;
        const timeout = db.queryInt("PRAGMA busy_timeout;") catch return error.PragmaInitFailed;
        if (timeout != 5000) return error.PragmaInitFailed;
        db.exec("PRAGMA temp_store = MEMORY;") catch return error.PragmaInitFailed;
        db.exec("PRAGMA query_only = ON;") catch return error.PragmaInitFailed;
        const qo = db.queryInt("PRAGMA query_only;") catch return error.PragmaInitFailed;
        if (qo != 1) return error.PragmaInitFailed;
        return db;
    }

    /// Opens an existing WAL database strictly read-only via `"metafs-ro-wal"` with
    /// `?readonly_shm=1`, coordinating via read-only `F_RDLCK` on `<path>-shm` when present
    /// (non-root) and falling back to private heap SHM + immutable WAL snapshot when `<path>-shm`
    /// is absent/0-byte or `euid == 0`. Guarantees ZERO disk writes anywhere (never creates or
    /// extends `<path>-wal` or `<path>-shm`, works inside `0o555` directories and `/tmp`-less sandboxes).
    pub fn openFileReadOnlyHeapWal(path_z: [:0]const u8) Error!Db {
        const suffix = "?readonly_shm=1";
        var needed: usize = "file:".len + suffix.len + 1;
        for (path_z) |ch| {
            needed += switch (ch) {
                '%', '?', '#', ' ' => 3,
                else => 1,
            };
        }
        const raw = sqlite3_malloc64(@intCast(needed)) orelse return error.OutOfMemory;
        defer sqlite3_free(raw);
        const buf: [*]u8 = @ptrCast(raw);
        var pos: usize = 0;
        @memcpy(buf[pos .. pos + 5], "file:");
        pos += 5;
        for (path_z) |ch| {
            switch (ch) {
                '%' => {
                    @memcpy(buf[pos .. pos + 3], "%25");
                    pos += 3;
                },
                '?' => {
                    @memcpy(buf[pos .. pos + 3], "%3F");
                    pos += 3;
                },
                '#' => {
                    @memcpy(buf[pos .. pos + 3], "%23");
                    pos += 3;
                },
                ' ' => {
                    @memcpy(buf[pos .. pos + 3], "%20");
                    pos += 3;
                },
                else => {
                    buf[pos] = ch;
                    pos += 1;
                },
            }
        }
        @memcpy(buf[pos .. pos + suffix.len], suffix);
        pos += suffix.len;
        buf[pos] = 0;
        return openRoWalUriZ(@ptrCast(buf));
    }

    /// Returns `true` when `<path_plain>-wal` exists on disk with `size > 0`, or when its state
    /// cannot be proven absent/empty (fail-closed: callers must never fall back to `immutable=1`
    /// when this returns `true`).
    pub fn walFileHasFramesOrUncertain(
        allocator: std.mem.Allocator,
        io: std.Io,
        path_plain: []const u8,
    ) Error!bool {
        const wal_path = std.fmt.allocPrint(allocator, "{s}-wal", .{path_plain}) catch return error.OutOfMemory;
        defer allocator.free(wal_path);
        return if (std.Io.Dir.cwd().statFile(io, wal_path, .{ .follow_symlinks = true })) |wal_st|
            wal_st.size > 0
        else |err| switch (err) {
            error.FileNotFound => false,
            else => true,
        };
    }

    pub const ReadOnlyOpenResult = struct {
        db: Db,
        /// `true` iff standard WAL read-only open could not run in a read-only directory AND
        /// `<path_plain>-wal` was confirmed absent or 0-byte so we safely opened `immutable=1`.
        degraded_immutable: bool,
    };

    /// Opens an existing SQLite DB strictly read-only without mutating schema or data.
    /// - Enforces fail-closed WAL consistency: whenever `<path_plain>-wal` exists on disk with
    ///   `size > 0`, `immutable=1` is NEVER used (preventing silent stale pre-WAL reads).
    /// - Routes 100% of zero-write WAL opens through `"metafs-ro-wal"` (`?readonly_shm=1`),
    ///   never creating `<db>-wal` or `<db>-shm` even if a writer checkpoints and unlinks them
    ///   mid-open, while taking real `F_RDLCK` reader locks when `<db>-shm` exists.
    fn openFileReadOnlyWithWalRequired(
        allocator: std.mem.Allocator,
        _: std.Io,
        _: [:0]const u8,
        path_plain: []const u8,
    ) Error!ReadOnlyOpenResult {
        {
            const uri_z = try buildSqliteFileUriZ(allocator, path_plain, "?readonly_shm=1");
            defer allocator.free(uri_z);
            if (openRoWalUriZ(uri_z.ptr)) |db_val| {
                var db = db_val;
                if (db.getUserVersion()) |_| {
                    return .{ .db = db, .degraded_immutable = false };
                } else |err| {
                    db.close();
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                }
            } else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
            }
        }
        const heap_uri_z = try buildSqliteFileUriZ(allocator, path_plain, "?readonly_shm=1&metafs_heap_shm=1");
        defer allocator.free(heap_uri_z);
        var heap_db = try openRoWalUriZ(heap_uri_z.ptr);
        errdefer heap_db.close();
        _ = heap_db.getUserVersion() catch |err| {
            return if (err == error.OutOfMemory or err == error.Busy) err else error.OpenFailed;
        };
        return .{ .db = heap_db, .degraded_immutable = false };
    }

    pub fn openFileReadOnlyAuto(
        allocator: std.mem.Allocator,
        io: std.Io,
        path_z: [:0]const u8,
        path_plain: []const u8,
        prefer_immutable_when_no_wal: bool,
    ) Error!ReadOnlyOpenResult {
        const parent_dir = std.Io.Dir.path.dirname(path_plain) orelse ".";
        const dir_writable = blk_w: {
            std.Io.Dir.cwd().access(io, parent_dir, .{ .write = true }) catch break :blk_w false;
            break :blk_w true;
        };
        const wal_has_frames = try walFileHasFramesOrUncertain(allocator, io, path_plain);

        if (prefer_immutable_when_no_wal) {
            if (wal_has_frames) {
                return openFileReadOnlyWithWalRequired(allocator, io, path_z, path_plain);
            }
            const shm_exists = blk_shm: {
                const shm_path = std.fmt.allocPrint(allocator, "{s}-shm", .{path_plain}) catch break :blk_shm false;
                defer allocator.free(shm_path);
                _ = std.Io.Dir.cwd().statFile(io, shm_path, .{ .follow_symlinks = true }) catch break :blk_shm false;
                break :blk_shm true;
            };
            if (dir_writable or shm_exists) {
                if (openFileReadOnlyWithWalRequired(allocator, io, path_z, path_plain)) |ro_res| {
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
                } else |_| {
                    db.close();
                }
            } else |_| {}
        }

        if (wal_has_frames) {
            return openFileReadOnlyWithWalRequired(allocator, io, path_z, path_plain);
        }

        var imm_db = try openFileReadOnlyImmutable(allocator, path_plain);
        errdefer imm_db.close();
        _ = try imm_db.getUserVersion();
        return .{ .db = imm_db, .degraded_immutable = true };
    }

    fn initConnectionPragmas(self: *Db, file_backed: bool) Error!void {
        // busy_timeout MUST be installed first so WAL negotiation waits rather than failing fast.
        self.exec("PRAGMA busy_timeout = 5000;") catch return error.PragmaInitFailed;
        const timeout = self.queryInt("PRAGMA busy_timeout;") catch return error.PragmaInitFailed;
        if (timeout != 5000) return error.PragmaInitFailed;

        const expected_mode: []const u8 = if (file_backed) "wal" else "memory";
        if (!self.queryTextEquals("PRAGMA journal_mode = WAL;", expected_mode)) {
            return error.PragmaInitFailed;
        }

        self.exec("PRAGMA synchronous = NORMAL;") catch return error.PragmaInitFailed;
        self.exec("PRAGMA foreign_keys = ON;") catch return error.PragmaInitFailed;
        const fk = self.queryInt("PRAGMA foreign_keys;") catch return error.PragmaInitFailed;
        if (fk != 1) return error.PragmaInitFailed;
    }

    pub fn close(self: *Db) void {
        const tok = @intFromPtr(self.handle);
        _ = sqlite3_close_v2(self.handle);
        unregisterInprocShmHolder(tok);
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

    pub fn beginImmediate(self: *Db) Error!void {
        var stmt = try self.prepare("BEGIN IMMEDIATE;");
        defer stmt.deinit();
        try stmt.execDone();
    }

    pub fn commit(self: *Db) Error!void {
        var stmt = try self.prepare("COMMIT;");
        defer stmt.deinit();
        try stmt.execDone();
    }

    /// Best-effort rollback for `errdefer db.rollback();`. Safe if SQLite already
    /// auto-rolled back the transaction on a fatal error.
    pub fn rollback(self: *Db) void {
        var stmt = self.prepare("ROLLBACK;") catch return;
        defer stmt.deinit();
        stmt.execDone() catch {};
    }

    pub fn savepoint(self: *Db, sql: [:0]const u8) Error!void {
        var stmt = try self.prepare(sql);
        defer stmt.deinit();
        try stmt.execDone();
    }

    pub fn releaseSavepoint(self: *Db, sql: [:0]const u8) Error!void {
        var stmt = try self.prepare(sql);
        defer stmt.deinit();
        try stmt.execDone();
    }

    pub fn rollbackSavepoint(self: *Db, rollback_sql: [:0]const u8, release_sql: [:0]const u8) void {
        if (self.prepare(rollback_sql)) |s_val| {
            var s = s_val;
            defer s.deinit();
            s.execDone() catch {};
        } else |_| {}
        if (self.prepare(release_sql)) |s_val| {
            var s = s_val;
            defer s.deinit();
            s.execDone() catch {};
        } else |_| {}
    }

    pub fn exec(self: *Db, sql: [:0]const u8) Error!void {
        var errmsg: ?[*:0]u8 = null;
        defer if (errmsg) |msg| sqlite3_free(msg);
        const rc = sqlite3_exec(self.handle, sql.ptr, null, null, &errmsg);
        if (rc != SQLITE_OK) return error.ExecFailed;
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

    pub fn queryTextAlloc(
        self: *Db,
        allocator: std.mem.Allocator,
        sql: [:0]const u8,
    ) Error!?[]u8 {
        var stmt = try self.prepare(sql);
        defer stmt.deinit();
        if (!try stmt.step()) return null;
        return try stmt.columnOptTextDupe(allocator, 0);
    }

    pub fn hasColumn(self: *Db, pragma_sql: [:0]const u8, col_name: []const u8) Error!bool {
        var stmt = try self.prepare(pragma_sql);
        defer stmt.deinit();
        while (try stmt.step()) {
            // PRAGMA table_info columns: cid(0), name(1), type(2), notnull(3), dflt_value(4), pk(5).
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

    /// Pure host-global resource ledger DDL (`~/.metafs/resources.db`, `PRAGMA user_version = 1`).
    /// ZERO project metadata (`repo_id`, `host_root_path`, `node_id`, `adapter`, `command`).
    pub const resource_locks_schema_sql: [:0]const u8 =
        \\CREATE TABLE IF NOT EXISTS resource_locks (
        \\    lock_id            INTEGER PRIMARY KEY AUTOINCREMENT,
        \\    resource_name      TEXT NOT NULL,
        \\    count_granted      INTEGER NOT NULL CHECK (count_granted > 0),
        \\    capacity_hint      INTEGER NOT NULL CHECK (capacity_hint > 0),
        \\    owner_token        TEXT,
        \\    holder_pid         INTEGER NOT NULL,
        \\    pid_start_time_ms  INTEGER NOT NULL,
        \\    holder_pgid        INTEGER NOT NULL DEFAULT 0,
        \\    pgid_start_time_ms INTEGER NOT NULL DEFAULT 0,
        \\    acquired_at_ms     INTEGER NOT NULL,
        \\    heartbeat_at_ms    INTEGER NOT NULL
        \\);
        \\CREATE INDEX IF NOT EXISTS idx_resource_locks_name
        \\    ON resource_locks(resource_name);
        \\CREATE INDEX IF NOT EXISTS idx_resource_locks_pid
        \\    ON resource_locks(holder_pid, pid_start_time_ms);
        \\CREATE INDEX IF NOT EXISTS idx_resource_locks_owner
        \\    ON resource_locks(owner_token)
        \\    WHERE owner_token IS NOT NULL;
    ;

    pub const host_resources_schema_sql: [:0]const u8 =
        \\CREATE TABLE IF NOT EXISTS build_slot_leases (
        \\    slot_id            INTEGER PRIMARY KEY AUTOINCREMENT,
        \\    owner_token        TEXT,
        \\    holder_pid         INTEGER NOT NULL,
        \\    pid_start_time_ms  INTEGER NOT NULL,
        \\    holder_pgid        INTEGER NOT NULL DEFAULT 0,
        \\    pgid_start_time_ms INTEGER NOT NULL DEFAULT 0,
        \\    jobs_granted       INTEGER NOT NULL CHECK (jobs_granted > 0),
        \\    mem_budget_mb      INTEGER NOT NULL CHECK (mem_budget_mb >= 0),
        \\    acquired_at_ms     INTEGER NOT NULL,
        \\    heartbeat_at_ms    INTEGER NOT NULL,
        \\    lease_mode         TEXT NOT NULL DEFAULT 'pooled' CHECK (lease_mode IN ('pooled', 'unpooled'))
        \\);
        \\CREATE INDEX IF NOT EXISTS idx_build_slots_pid
        \\    ON build_slot_leases(holder_pid, pid_start_time_ms);
        \\CREATE INDEX IF NOT EXISTS idx_build_slots_owner
        \\    ON build_slot_leases(owner_token)
        \\    WHERE owner_token IS NOT NULL;
        \\CREATE TABLE IF NOT EXISTS resource_locks (
        \\    lock_id            INTEGER PRIMARY KEY AUTOINCREMENT,
        \\    resource_name      TEXT NOT NULL,
        \\    count_granted      INTEGER NOT NULL CHECK (count_granted > 0),
        \\    capacity_hint      INTEGER NOT NULL CHECK (capacity_hint > 0),
        \\    owner_token        TEXT,
        \\    holder_pid         INTEGER NOT NULL,
        \\    pid_start_time_ms  INTEGER NOT NULL,
        \\    holder_pgid        INTEGER NOT NULL DEFAULT 0,
        \\    pgid_start_time_ms INTEGER NOT NULL DEFAULT 0,
        \\    acquired_at_ms     INTEGER NOT NULL,
        \\    heartbeat_at_ms    INTEGER NOT NULL
        \\);
        \\CREATE INDEX IF NOT EXISTS idx_resource_locks_name
        \\    ON resource_locks(resource_name);
        \\CREATE INDEX IF NOT EXISTS idx_resource_locks_pid
        \\    ON resource_locks(holder_pid, pid_start_time_ms);
        \\CREATE INDEX IF NOT EXISTS idx_resource_locks_owner
        \\    ON resource_locks(owner_token)
        \\    WHERE owner_token IS NOT NULL;
        \\CREATE TABLE IF NOT EXISTS host_resource_allocations (
        \\    pool_name       TEXT NOT NULL,
        \\    item_key        TEXT NOT NULL,
        \\    value_json      TEXT NOT NULL,
        \\    owner_token     TEXT NOT NULL,
        \\    slot_key        TEXT NOT NULL DEFAULT '',
        \\    allocated_at_ms INTEGER NOT NULL,
        \\    PRIMARY KEY (pool_name, item_key)
        \\);
        \\CREATE INDEX IF NOT EXISTS idx_host_res_owner
        \\    ON host_resource_allocations(owner_token);
        \\CREATE TABLE IF NOT EXISTS global_config (
        \\    key        TEXT PRIMARY KEY,
        \\    value_json TEXT NOT NULL
        \\);
    ;

    pub fn initHostResourcesSchema(self: *Db) Error!void {
        const uv = try self.getUserVersion();
        if (uv > 1) return error.UnsupportedFutureSchema;
        if (uv == 1 and
            (try self.hasTable("build_slot_leases")) and
            (try self.hasTable("host_resource_allocations")) and
            (try self.hasTable("resource_locks")) and
            (try self.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key")))
        {
            return;
        }

        try self.beginImmediate();
        var committed = false;
        defer if (!committed) self.rollback();

        const tx_uv = try self.getUserVersion();
        if (tx_uv > 1) return error.UnsupportedFutureSchema;
        if (tx_uv == 1 and
            (try self.hasTable("build_slot_leases")) and
            (try self.hasTable("host_resource_allocations")))
        {
            // Re-check migration predicates inside BEGIN IMMEDIATE so concurrent v2.0.2 upgrades serialize cleanly.
            if (!(try self.hasTable("resource_locks"))) {
                try self.exec(resource_locks_schema_sql);
            }
            if (!(try self.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key"))) {
                try self.exec("ALTER TABLE host_resource_allocations ADD COLUMN slot_key TEXT NOT NULL DEFAULT '';");
            }
            try self.commit();
            committed = true;
            return;
        }

        try self.exec(host_resources_schema_sql);
        if (!(try self.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key"))) {
            try self.exec("ALTER TABLE host_resource_allocations ADD COLUMN slot_key TEXT NOT NULL DEFAULT '';");
        }
        try self.exec("PRAGMA user_version = 1;");
        try self.commit();
        committed = true;
    }

    /// Read-only schema validation for existing project `state.db` (`PRAGMA user_version = 5`).
    /// Accepts pre-migration v2.0.0..v2.0.2 DBs (before additive `resource_locks` / `slot_key`
    /// migrations) without executing DDL or mutating the database on `--dry-run` / read-only commands.
    pub fn validateSchemaV2ReadOnly(self: *Db) Error!void {
        const uv = try self.getUserVersion();
        if (uv > 5) return error.UnsupportedFutureSchema;
        if (uv == 5 and
            (try self.hasTable("repos")) and
            (try self.hasTable("workspaces")) and
            (try self.hasTable("snapshot_cache")) and
            (try self.hasTable("deleted_workspaces")))
        {
            return;
        }
        return error.UnsupportedLegacySchema;
    }

    /// Ensures the project database is initialized to schema v5 (`PRAGMA user_version = 5`).
    pub fn initSchemaV2(self: *Db) Error!void {
        const uv = try self.getUserVersion();
        if (uv > 5) return error.UnsupportedFutureSchema;
        if (uv != 0 and uv != 5) return error.UnsupportedLegacySchema;
        if (uv == 5 and
            (try self.hasTable("workspaces")) and
            (try self.hasTable("snapshot_cache")) and
            (try self.hasTable("deleted_workspaces")) and
            (try self.hasTable("project_slot_allocations")) and
            (try self.hasTable("host_resource_allocations")) and
            (try self.hasTable("resource_locks")) and
            (try self.hasColumn("PRAGMA table_info(project_slot_allocations);", "slot_key")) and
            (try self.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key")))
        {
            return;
        }

        try self.beginImmediate();
        var committed = false;
        defer if (!committed) self.rollback();

        const tx_uv = try self.getUserVersion();
        if (tx_uv > 5) return error.UnsupportedFutureSchema;
        if (tx_uv == 5 and
            (try self.hasTable("workspaces")) and
            (try self.hasTable("snapshot_cache")) and
            (try self.hasTable("deleted_workspaces")) and
            (try self.hasTable("project_slot_allocations")) and
            (try self.hasTable("host_resource_allocations")))
        {
            // Re-check migration predicates inside BEGIN IMMEDIATE so concurrent v2.0.2 upgrades serialize cleanly.
            if (!(try self.hasTable("resource_locks"))) {
                try self.exec(resource_locks_schema_sql);
            }
            if (!(try self.hasColumn("PRAGMA table_info(project_slot_allocations);", "slot_key"))) {
                try self.exec("ALTER TABLE project_slot_allocations ADD COLUMN slot_key TEXT NOT NULL DEFAULT '';");
            }
            if (!(try self.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key"))) {
                try self.exec("ALTER TABLE host_resource_allocations ADD COLUMN slot_key TEXT NOT NULL DEFAULT '';");
            }
            try self.commit();
            committed = true;
            return;
        }
        if (tx_uv != 0 or
            (try self.hasTable("clone_nodes")) or
            (try self.hasTable("checkpoints")) or
            (try self.hasTable("node_git_refs")) or
            (try self.hasTable("workspaces")) or
            (try self.hasTable("repos")))
        {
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

test "openFileReadOnlyAuto reads uncheckpointed WAL without -shm via heap-SHM VFS in 0o555 dir with TMPDIR=/nonexistent_ro_dir and fails closed on unreadable non-empty WAL" {
    const builtin = @import("builtin");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const c_env = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const src_dir = try std.Io.Dir.path.join(gpa, &.{ root, "src_wal" });
    defer gpa.free(src_dir);
    const crashed_dir = try std.Io.Dir.path.join(gpa, &.{ root, "crashed_wal_no_shm" });
    defer gpa.free(crashed_dir);
    const empty_wal_dir = try std.Io.Dir.path.join(gpa, &.{ root, "empty_wal_no_shm" });
    defer gpa.free(empty_wal_dir);
    const broken_wal_dir = try std.Io.Dir.path.join(gpa, &.{ root, "broken_wal_no_shm" });
    defer gpa.free(broken_wal_dir);
    try std.Io.Dir.cwd().createDirPath(io, src_dir);
    try std.Io.Dir.cwd().createDirPath(io, crashed_dir);
    try std.Io.Dir.cwd().createDirPath(io, empty_wal_dir);
    try std.Io.Dir.cwd().createDirPath(io, broken_wal_dir);

    const src_db_z = try std.fmt.allocPrintSentinel(gpa, "{s}/state.db", .{src_dir}, 0);
    defer gpa.free(src_db_z);
    const src_wal = try std.fmt.allocPrint(gpa, "{s}/state.db-wal", .{src_dir});
    defer gpa.free(src_wal);

    const crashed_db_plain = try std.Io.Dir.path.join(gpa, &.{ crashed_dir, "state.db" });
    defer gpa.free(crashed_db_plain);
    const crashed_db_z = try gpa.dupeZ(u8, crashed_db_plain);
    defer gpa.free(crashed_db_z);
    const crashed_wal = try std.fmt.allocPrint(gpa, "{s}-wal", .{crashed_db_plain});
    defer gpa.free(crashed_wal);
    const crashed_shm = try std.fmt.allocPrint(gpa, "{s}-shm", .{crashed_db_plain});
    defer gpa.free(crashed_shm);

    {
        var wdb = try Db.openFile(src_db_z);
        defer wdb.close();
        try wdb.initSchemaV2();
        try wdb.exec("PRAGMA wal_checkpoint(TRUNCATE);");
        try wdb.exec("PRAGMA wal_autocheckpoint = 0;");
        try wdb.exec("INSERT INTO global_config (key, value_json) VALUES ('wal_only_key', '\"from_wal\"');");
        try wdb.exec("INSERT INTO global_config (key, value_json) VALUES ('wal_only_key_2', '\"from_wal_2\"');");

        // Copy `state.db` + uncheckpointed `state.db-wal` WITHOUT `state.db-shm` while `wdb` is open.
        try std.Io.Dir.copyFile(std.Io.Dir.cwd(), src_db_z, std.Io.Dir.cwd(), crashed_db_plain, io, .{ .replace = true });
        try std.Io.Dir.copyFile(std.Io.Dir.cwd(), src_wal, std.Io.Dir.cwd(), crashed_wal, io, .{ .replace = true });
    }

    // Confirm rows genuinely live ONLY in `state.db-wal` (not yet checkpointed into `state.db`) and `-shm` is absent.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, crashed_shm, .{}));
    {
        var imm = try Db.openFileReadOnlyImmutable(gpa, crashed_db_plain);
        defer imm.close();
        try std.testing.expectEqual(@as(i64, 0), try imm.queryInt("SELECT COUNT(*) FROM global_config WHERE key LIKE 'wal_only_%';"));
    }

    // Poison TMPDIR=/nonexistent_ro_dir AND lock down `crashed_dir` to `0o555` read-only!
    const saved_tmpdir: ?[:0]u8 = if (builtin.os.tag != .windows) blk: {
        if (std.c.getenv("TMPDIR")) |p| break :blk try gpa.dupeZ(u8, std.mem.span(p));
        break :blk null;
    } else null;
    defer if (builtin.os.tag != .windows) {
        if (saved_tmpdir) |s| {
            _ = c_env.setenv("TMPDIR", s.ptr, 1);
            gpa.free(s);
        } else {
            _ = c_env.unsetenv("TMPDIR");
        }
    };
    if (builtin.os.tag != .windows) {
        _ = c_env.setenv("TMPDIR", "/nonexistent_ro_dir", 1);
    }

    const crashed_dir_z = try gpa.dupeZ(u8, crashed_dir);
    defer gpa.free(crashed_dir_z);
    if (@hasDecl(std.c, "chmod")) {
        try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(crashed_dir_z.ptr, 0o555));
    }
    defer if (@hasDecl(std.c, "chmod")) {
        _ = std.c.chmod(crashed_dir_z.ptr, 0o755);
    };

    const dir_st_before = try std.Io.Dir.cwd().statFile(io, crashed_dir, .{});
    const db_st_before = try std.Io.Dir.cwd().statFile(io, crashed_db_plain, .{});
    const wal_st_before = try std.Io.Dir.cwd().statFile(io, crashed_wal, .{});
    try std.testing.expect(wal_st_before.size > 0);

    // Both `--dry-run` (`true`) and live read-only (`false`) must read 100% of committed WAL rows in `0o555` dir with 0 disk writes!
    for ([_]bool{ true, false }) |prefer_imm| {
        var ro = try Db.openFileReadOnlyAuto(gpa, io, crashed_db_z, crashed_db_plain, prefer_imm);
        defer ro.db.close();
        try std.testing.expect(!ro.degraded_immutable);
        try std.testing.expectEqual(
            @as(i64, 2),
            try ro.db.queryInt("SELECT COUNT(*) FROM (SELECT key FROM global_config WHERE key LIKE 'wal_only_%' ORDER BY key DESC);"),
        );
    }

    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, "/nonexistent_ro_dir", .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, crashed_shm, .{}));
    const dir_st_after = try std.Io.Dir.cwd().statFile(io, crashed_dir, .{});
    const db_st_after = try std.Io.Dir.cwd().statFile(io, crashed_db_plain, .{});
    const wal_st_after = try std.Io.Dir.cwd().statFile(io, crashed_wal, .{});
    try std.testing.expectEqual(dir_st_before.mtime.toNanoseconds(), dir_st_after.mtime.toNanoseconds());
    try std.testing.expectEqual(db_st_before.size, db_st_after.size);
    try std.testing.expectEqual(db_st_before.mtime.toNanoseconds(), db_st_after.mtime.toNanoseconds());
    try std.testing.expectEqual(wal_st_before.size, wal_st_after.size);
    try std.testing.expectEqual(wal_st_before.mtime.toNanoseconds(), wal_st_after.mtime.toNanoseconds());

    // Fail-closed WAL consistency: when `-wal` is non-empty/unopenable (e.g. `0o000` permissions or symlink loop),
    // `openFileReadOnlyAuto` MUST return `error.OpenFailed` and NEVER silently fall back to stale `immutable=1`!
    const broken_db_plain = try std.Io.Dir.path.join(gpa, &.{ broken_wal_dir, "state.db" });
    defer gpa.free(broken_db_plain);
    const broken_db_z = try gpa.dupeZ(u8, broken_db_plain);
    defer gpa.free(broken_db_z);
    const broken_wal = try std.fmt.allocPrint(gpa, "{s}-wal", .{broken_db_plain});
    defer gpa.free(broken_wal);
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), crashed_db_plain, std.Io.Dir.cwd(), broken_db_plain, io, .{ .replace = true });

    if (builtin.os.tag != .windows) {
        try std.Io.Dir.cwd().symLink(io, "state.db-wal", broken_wal, .{});
        for ([_]bool{ true, false }) |prefer_imm| {
            try std.testing.expectError(
                error.OpenFailed,
                Db.openFileReadOnlyAuto(gpa, io, broken_db_z, broken_db_plain, prefer_imm),
            );
        }
        try std.Io.Dir.cwd().deleteFile(io, broken_wal);

        if (@hasDecl(std.c, "chmod") and !isRootEuid()) {
            try std.Io.Dir.copyFile(std.Io.Dir.cwd(), crashed_wal, std.Io.Dir.cwd(), broken_wal, io, .{ .replace = true });
            const broken_wal_z = try gpa.dupeZ(u8, broken_wal);
            defer gpa.free(broken_wal_z);
            try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(broken_wal_z.ptr, 0o000));
            defer _ = std.c.chmod(broken_wal_z.ptr, 0o644);

            for ([_]bool{ true, false }) |prefer_imm| {
                try std.testing.expectError(
                    error.OpenFailed,
                    Db.openFileReadOnlyAuto(gpa, io, broken_db_z, broken_db_plain, prefer_imm),
                );
            }
        }
    }

    // 0-byte `state.db-wal` uses `immutable=1` directly without creating `-shm`.
    const empty_db_plain = try std.Io.Dir.path.join(gpa, &.{ empty_wal_dir, "state.db" });
    defer gpa.free(empty_db_plain);
    const empty_db_z = try gpa.dupeZ(u8, empty_db_plain);
    defer gpa.free(empty_db_z);
    const empty_wal = try std.fmt.allocPrint(gpa, "{s}-wal", .{empty_db_plain});
    defer gpa.free(empty_wal);
    const empty_shm = try std.fmt.allocPrint(gpa, "{s}-shm", .{empty_db_plain});
    defer gpa.free(empty_shm);
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), crashed_db_plain, std.Io.Dir.cwd(), empty_db_plain, io, .{ .replace = true });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = empty_wal, .data = "" });
    {
        var ro_empty = try Db.openFileReadOnlyAuto(gpa, io, empty_db_z, empty_db_plain, true);
        defer ro_empty.db.close();
        try std.testing.expect(!ro_empty.degraded_immutable);
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, empty_shm, .{}));
}

test "concurrent v2.0.2 schema migrations serialize inside BEGIN IMMEDIATE without duplicate column errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const sdb_z = try std.fmt.allocPrintSentinel(gpa, "{s}/v202_state.db", .{root}, 0);
    defer gpa.free(sdb_z);
    const rdb_z = try std.fmt.allocPrintSentinel(gpa, "{s}/v202_resources.db", .{root}, 0);
    defer gpa.free(rdb_z);

    {
        var sdb = try Db.openFile(sdb_z);
        defer sdb.close();
        try sdb.initSchemaV2();
        try sdb.exec(
            \\DROP TABLE resource_locks;
            \\DROP TABLE project_slot_allocations;
            \\CREATE TABLE project_slot_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, node_id TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
            \\DROP TABLE host_resource_allocations;
            \\CREATE TABLE host_resource_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, owner_token TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
        );
    }
    {
        var rdb = try Db.openFile(rdb_z);
        defer rdb.close();
        try rdb.initHostResourcesSchema();
        try rdb.exec(
            \\DROP TABLE resource_locks;
            \\DROP TABLE host_resource_allocations;
            \\CREATE TABLE host_resource_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, owner_token TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
        );
    }

    const num_threads = 8;
    var ready_count: std.atomic.Value(usize) = .init(0);
    var go: std.atomic.Value(bool) = .init(false);

    const UpgradeWorker = struct {
        sdb_z: [:0]const u8,
        rdb_z: [:0]const u8,
        ready: *std.atomic.Value(usize),
        go: *std.atomic.Value(bool),
        err: ?Error = null,

        fn run(ctx: *@This()) void {
            var sdb = Db.openFile(ctx.sdb_z) catch |e| {
                ctx.err = e;
                _ = ctx.ready.fetchAdd(1, .acq_rel);
                return;
            };
            defer sdb.close();
            var rdb = Db.openFile(ctx.rdb_z) catch |e| {
                ctx.err = e;
                _ = ctx.ready.fetchAdd(1, .acq_rel);
                return;
            };
            defer rdb.close();

            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (!ctx.go.load(.acquire)) std.atomic.spinLoopHint();

            sdb.initSchemaV2() catch |e| {
                ctx.err = e;
                return;
            };
            rdb.initHostResourcesSchema() catch |e| {
                ctx.err = e;
                return;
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

    for (&workers) |w| {
        if (w.err) |e| return e;
    }

    var sdb = try Db.openFile(sdb_z);
    defer sdb.close();
    try std.testing.expect(try sdb.hasTable("resource_locks"));
    try std.testing.expect(try sdb.hasColumn("PRAGMA table_info(project_slot_allocations);", "slot_key"));
    try std.testing.expect(try sdb.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key"));

    var rdb = try Db.openFile(rdb_z);
    defer rdb.close();
    try std.testing.expect(try rdb.hasTable("resource_locks"));
    try std.testing.expect(try rdb.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key"));
}

test "openFileReadOnlyWithWalRequired and openFileReadOnlyHeapWal survive mid-open WAL checkpoint/unlink race and 0-byte -shm with zero disk writes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    // 1. Mid-open race: `walFileHasFramesOrUncertain` sees non-empty `-wal`, then writer checkpoints & closes
    //    (unlinking `-wal` and `-shm`) right before `openFileReadOnlyWithWalRequired` / `openFileReadOnlyHeapWal`.
    const race_dir = try std.Io.Dir.path.join(gpa, &.{ root, "mid_open_race" });
    defer gpa.free(race_dir);
    try std.Io.Dir.cwd().createDirPath(io, race_dir);
    const race_db_plain = try std.Io.Dir.path.join(gpa, &.{ race_dir, "state.db" });
    defer gpa.free(race_db_plain);
    const race_db_z = try gpa.dupeZ(u8, race_db_plain);
    defer gpa.free(race_db_z);
    const race_wal = try std.fmt.allocPrint(gpa, "{s}-wal", .{race_db_plain});
    defer gpa.free(race_wal);
    const race_shm = try std.fmt.allocPrint(gpa, "{s}-shm", .{race_db_plain});
    defer gpa.free(race_shm);

    {
        var wdb = try Db.openFile(race_db_z);
        var wdb_open = true;
        defer if (wdb_open) wdb.close();
        try wdb.initSchemaV2();
        try wdb.exec("PRAGMA wal_autocheckpoint = 0;");
        try wdb.exec(
            \\INSERT INTO global_config (key, value_json) VALUES ('race_k1', '"v1"');
            \\INSERT INTO global_config (key, value_json) VALUES ('race_k2', '"v2"');
            \\INSERT INTO global_config (key, value_json) VALUES ('race_k3', '"v3"');
        );
        // Reader stats `-wal` right here and sees `wal_has_frames == true`.
        try std.testing.expect(try Db.walFileHasFramesOrUncertain(gpa, io, race_db_plain));

        // Writer now checkpoints and closes BEFORE reader calls `openFileReadOnlyWithWalRequired`!
        wdb.close();
        wdb_open = false;
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, race_wal, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, race_shm, .{}));

    {
        var ro_req = try Db.openFileReadOnlyWithWalRequired(gpa, io, race_db_z, race_db_plain);
        defer ro_req.db.close();
        try std.testing.expect(!ro_req.degraded_immutable);
        try std.testing.expectEqual(
            @as(i64, 3),
            try ro_req.db.queryInt("SELECT COUNT(*) FROM global_config WHERE key LIKE 'race_k%';"),
        );
        // Even WHILE `ro_req` is open, ZERO `-wal` or `-shm` files exist on disk!
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, race_wal, .{}));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, race_shm, .{}));
    }
    {
        var ro_heap = try Db.openFileReadOnlyHeapWal(race_db_z);
        defer ro_heap.close();
        try std.testing.expectEqual(
            @as(i64, 3),
            try ro_heap.queryInt("SELECT COUNT(*) FROM global_config WHERE key LIKE 'race_k%';"),
        );
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, race_wal, .{}));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, race_shm, .{}));
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, race_wal, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, race_shm, .{}));

    // 2. 0-byte `<db>-shm` alongside uncheckpointed `<db>-wal` (both standalone and in `0o555` dir,
    //    plus in-process writer sharing `unixInodeInfo` before extending `-shm`):
    //    must read 100% of WAL rows and leave `<db>-shm` untouched at 0 bytes!
    const zshm_src_dir = try std.Io.Dir.path.join(gpa, &.{ root, "zshm_src" });
    defer gpa.free(zshm_src_dir);
    const zshm_dir = try std.Io.Dir.path.join(gpa, &.{ root, "zshm_target" });
    defer gpa.free(zshm_dir);
    try std.Io.Dir.cwd().createDirPath(io, zshm_src_dir);
    try std.Io.Dir.cwd().createDirPath(io, zshm_dir);

    const zshm_src_z = try std.fmt.allocPrintSentinel(gpa, "{s}/state.db", .{zshm_src_dir}, 0);
    defer gpa.free(zshm_src_z);
    const zshm_src_wal = try std.fmt.allocPrint(gpa, "{s}/state.db-wal", .{zshm_src_dir});
    defer gpa.free(zshm_src_wal);

    const zshm_db_plain = try std.Io.Dir.path.join(gpa, &.{ zshm_dir, "state.db" });
    defer gpa.free(zshm_db_plain);
    const zshm_db_z = try gpa.dupeZ(u8, zshm_db_plain);
    defer gpa.free(zshm_db_z);
    const zshm_wal = try std.fmt.allocPrint(gpa, "{s}-wal", .{zshm_db_plain});
    defer gpa.free(zshm_wal);
    const zshm_shm = try std.fmt.allocPrint(gpa, "{s}-shm", .{zshm_db_plain});
    defer gpa.free(zshm_shm);

    {
        var wdb = try Db.openFile(zshm_src_z);
        defer wdb.close();
        try wdb.initSchemaV2();
        try wdb.exec("PRAGMA wal_checkpoint(TRUNCATE);");
        try wdb.exec("PRAGMA wal_autocheckpoint = 0;");
        try wdb.exec("INSERT INTO global_config (key, value_json) VALUES ('zshm_1', '\"one\"');");
        try wdb.exec("INSERT INTO global_config (key, value_json) VALUES ('zshm_2', '\"two\"');");
        try std.Io.Dir.copyFile(std.Io.Dir.cwd(), zshm_src_z, std.Io.Dir.cwd(), zshm_db_plain, io, .{ .replace = true });
        try std.Io.Dir.copyFile(std.Io.Dir.cwd(), zshm_src_wal, std.Io.Dir.cwd(), zshm_wal, io, .{ .replace = true });
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = zshm_shm, .data = "" });

    const zshm_dir_z = try gpa.dupeZ(u8, zshm_dir);
    defer gpa.free(zshm_dir_z);
    if (@hasDecl(std.c, "chmod")) {
        try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(zshm_dir_z.ptr, 0o555));
    }
    defer if (@hasDecl(std.c, "chmod")) {
        _ = std.c.chmod(zshm_dir_z.ptr, 0o755);
    };

    for ([_]bool{ true, false }) |prefer_imm| {
        var ro = try Db.openFileReadOnlyAuto(gpa, io, zshm_db_z, zshm_db_plain, prefer_imm);
        defer ro.db.close();
        try std.testing.expect(!ro.degraded_immutable);
        try std.testing.expectEqual(
            @as(i64, 2),
            try ro.db.queryInt("SELECT COUNT(*) FROM global_config WHERE key LIKE 'zshm_%';"),
        );
        const shm_st = try std.Io.Dir.cwd().statFile(io, zshm_shm, .{});
        try std.testing.expectEqual(@as(u64, 0), shm_st.size);
    }

    // White-box verification of `roWalIoShmMap` fallback when `pSub.xShmMap` returns `SQLITE_OK` or `SQLITE_READONLY`
    // with `pp.* == null` (0-byte `-shm` while a writer holds `DMS`): must unmap parent and switch cleanly to `.heap_shm`!
    for ([_]c_int{ SQLITE_OK, SQLITE_READONLY }) |sim_sub_rc| {
        const MockParent = struct {
            var return_rc: c_int = SQLITE_OK;
            var unmap_calls: usize = 0;

            fn mockShmMap(_: *sqlite3_file, _: c_int, _: c_int, bExtend: c_int, pp: *?*volatile anyopaque) callconv(.c) c_int {
                std.debug.assert(bExtend == 0);
                pp.* = null;
                return return_rc;
            }
            fn mockShmUnmap(_: *sqlite3_file, deleteFlag: c_int) callconv(.c) c_int {
                std.debug.assert(deleteFlag == 0);
                unmap_calls += 1;
                return SQLITE_OK;
            }
            const methods: sqlite3_io_methods = .{
                .iVersion = 2,
                .xClose = null,
                .xRead = null,
                .xWrite = null,
                .xTruncate = null,
                .xSync = null,
                .xFileSize = null,
                .xLock = null,
                .xUnlock = null,
                .xCheckReservedLock = null,
                .xFileControl = null,
                .xSectorSize = null,
                .xDeviceCharacteristics = null,
                .xShmMap = mockShmMap,
                .xShmLock = null,
                .xShmBarrier = null,
                .xShmUnmap = mockShmUnmap,
            };
        };
        MockParent.return_rc = sim_sub_rc;
        MockParent.unmap_calls = 0;

        var raw_buf: [RoWalFile.parent_offset + @sizeOf(sqlite3_file)]u8 align(16) = @splat(0);
        const ro_file: *RoWalFile = @ptrCast(&raw_buf);
        ro_file.base.pMethods = &ro_wal_io_methods;
        ro_file.file_kind = ro_file_kind_main_db;
        ro_file.parentFile().pMethods = &MockParent.methods;
        defer ro_file.freeHeapShm();

        var mapped: ?*volatile anyopaque = null;
        try std.testing.expectEqual(SQLITE_OK, roWalIoShmMap(&ro_file.base, 0, 32768, 0, &mapped));
        try std.testing.expect(mapped == null);
        try std.testing.expectEqual(@as(usize, 1), MockParent.unmap_calls);
        try std.testing.expectEqual(ro_shm_heap, ro_file.shm_mode);

        try std.testing.expectEqual(SQLITE_OK, roWalIoShmMap(&ro_file.base, 0, 32768, 1, &mapped));
        try std.testing.expect(mapped != null);
    }
}

test "multi-threaded stress: concurrent writer + RESTART/TRUNCATE checkpointer vs openFileReadOnlyAuto(--dry-run) reader" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const db_plain = try std.Io.Dir.path.join(gpa, &.{ root, "stress.db" });
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    const wal_plain = try std.fmt.allocPrint(gpa, "{s}-wal", .{db_plain});
    defer gpa.free(wal_plain);
    const shm_plain = try std.fmt.allocPrint(gpa, "{s}-shm", .{db_plain});
    defer gpa.free(shm_plain);

    {
        var init_db = try Db.openFile(db_z);
        defer init_db.close();
        try init_db.exec(
            \\CREATE TABLE ledger_items (
            \\    id          INTEGER PRIMARY KEY,
            \\    val         INTEGER NOT NULL,
            \\    running_sum INTEGER NOT NULL,
            \\    pad_blob    TEXT NOT NULL
            \\);
            \\PRAGMA user_version = 5;
        );
    }

    const total_batches: i64 = 100;
    const rows_per_batch: i64 = 3;
    const expected_final_rows: i64 = total_batches * rows_per_batch;

    var writer_done: std.atomic.Value(bool) = .init(false);
    var writer_err: ?Error = null;

    const WriterCtx = struct {
        db_z: [:0]const u8,
        io: std.Io,
        done: *std.atomic.Value(bool),
        err_out: *?Error,

        fn run(ctx: *@This()) void {
            defer ctx.done.store(true, .release);
            var wdb = Db.openFile(ctx.db_z) catch |e| {
                ctx.err_out.* = e;
                return;
            };
            var wdb_open = true;
            defer if (wdb_open) wdb.close();
            wdb.exec("PRAGMA wal_autocheckpoint = 0;") catch |e| {
                ctx.err_out.* = e;
                return;
            };

            const pad_text = "x" ** 512;
            var next_id: i64 = 1;
            var b: i64 = 1;
            while (b <= total_batches) : (b += 1) {
                wdb.beginImmediate() catch |e| {
                    ctx.err_out.* = e;
                    return;
                };
                var ins = wdb.prepare("INSERT INTO ledger_items (id, val, running_sum, pad_blob) VALUES (?, ?, ?, ?);") catch |e| {
                    wdb.rollback();
                    ctx.err_out.* = e;
                    return;
                };
                var r: i64 = 0;
                while (r < rows_per_batch) : (r += 1) {
                    const cur = next_id;
                    const expected_sum = @divExact(cur * (cur + 1), 2);
                    ins.bindInt64(1, cur) catch |e| {
                        ins.deinit();
                        wdb.rollback();
                        ctx.err_out.* = e;
                        return;
                    };
                    ins.bindInt64(2, cur) catch |e| {
                        ins.deinit();
                        wdb.rollback();
                        ctx.err_out.* = e;
                        return;
                    };
                    ins.bindInt64(3, expected_sum) catch |e| {
                        ins.deinit();
                        wdb.rollback();
                        ctx.err_out.* = e;
                        return;
                    };
                    ins.bindText(4, pad_text) catch |e| {
                        ins.deinit();
                        wdb.rollback();
                        ctx.err_out.* = e;
                        return;
                    };
                    ins.execDone() catch |e| {
                        ins.deinit();
                        wdb.rollback();
                        ctx.err_out.* = e;
                        return;
                    };
                    ins.reset() catch |e| {
                        ins.deinit();
                        wdb.rollback();
                        ctx.err_out.* = e;
                        return;
                    };
                    next_id += 1;
                }
                ins.deinit();
                wdb.commit() catch |e| {
                    wdb.rollback();
                    ctx.err_out.* = e;
                    return;
                };

                if (@rem(b, 17) == 0) {
                    // Close & reopen to exercise `-wal`/`-shm` unlink + recreation races mid-read!
                    wdb.close();
                    wdb_open = false;
                    wdb = Db.openFile(ctx.db_z) catch |e| {
                        ctx.err_out.* = e;
                        return;
                    };
                    wdb_open = true;
                    wdb.exec("PRAGMA wal_autocheckpoint = 0;") catch |e| {
                        ctx.err_out.* = e;
                        return;
                    };
                } else if (@rem(b, 9) == 0) {
                    wdb.exec("PRAGMA wal_checkpoint(TRUNCATE);") catch {};
                } else if (@rem(b, 5) == 0) {
                    wdb.exec("PRAGMA wal_checkpoint(RESTART);") catch {};
                } else if (@rem(b, 3) == 0) {
                    wdb.exec("PRAGMA wal_checkpoint(PASSIVE);") catch {};
                }
            }
        }
    };

    const ReaderCtx = struct {
        alloc: std.mem.Allocator,
        io: std.Io,
        db_z: [:0]const u8,
        db_plain: []const u8,
        done: *std.atomic.Value(bool),
        reads_ok: usize = 0,
        invariant_failed: bool = false,
        err: ?Error = null,

        fn queryOnce(self: *@This(), max_seen: *i64) Error!void {
            var retry: usize = 0;
            while (true) : (retry += 1) {
                var ro = Db.openFileReadOnlyAuto(self.alloc, self.io, self.db_z, self.db_plain, true) catch |e| {
                    if (e == error.Busy and retry < 32) {
                        self.io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch {};
                        continue;
                    }
                    return e;
                };
                defer ro.db.close();

                var stmt = ro.db.prepare(
                    \\SELECT COUNT(*),
                    \\       COALESCE(MAX(id), 0),
                    \\       COALESCE(SUM(val), 0),
                    \\       COALESCE((SELECT running_sum FROM ledger_items ORDER BY id DESC LIMIT 1), 0)
                    \\FROM ledger_items;
                ) catch |e| {
                    if (e == error.Busy and retry < 32) {
                        self.io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch {};
                        continue;
                    }
                    return e;
                };
                defer stmt.deinit();

                const has_row = stmt.step() catch |e| {
                    if (e == error.Busy and retry < 32) {
                        self.io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch {};
                        continue;
                    }
                    return e;
                };
                if (!has_row) {
                    self.invariant_failed = true;
                    return error.InvariantViolation;
                }
                const cnt = stmt.columnInt64(0);
                const max_id = stmt.columnInt64(1);
                const sum_val = stmt.columnInt64(2);
                const last_sum = stmt.columnInt64(3);
                const expected_sum = @divExact(cnt * (cnt + 1), 2);
                if (cnt != max_id or
                    @rem(cnt, rows_per_batch) != 0 or
                    sum_val != expected_sum or
                    last_sum != expected_sum or
                    cnt < max_seen.*)
                {
                    self.invariant_failed = true;
                    return error.InvariantViolation;
                }
                max_seen.* = cnt;
                self.reads_ok += 1;
                return;
            }
        }

        fn run(self: *@This()) void {
            var max_seen: i64 = 0;
            while (!self.done.load(.acquire)) {
                self.queryOnce(&max_seen) catch |e| {
                    self.err = e;
                    return;
                };
            }
            // Final post-writer pass.
            self.queryOnce(&max_seen) catch |e| {
                self.err = e;
                return;
            };
        }
    };

    var w_ctx: WriterCtx = .{
        .db_z = db_z,
        .io = io,
        .done = &writer_done,
        .err_out = &writer_err,
    };
    var r_ctxs: [2]ReaderCtx = .{
        .{ .alloc = gpa, .io = io, .db_z = db_z, .db_plain = db_plain, .done = &writer_done },
        .{ .alloc = gpa, .io = io, .db_z = db_z, .db_plain = db_plain, .done = &writer_done },
    };

    var w_thread = try std.Thread.spawn(.{}, WriterCtx.run, .{&w_ctx});
    var r_threads: [2]std.Thread = .{
        try std.Thread.spawn(.{}, ReaderCtx.run, .{&r_ctxs[0]}),
        try std.Thread.spawn(.{}, ReaderCtx.run, .{&r_ctxs[1]}),
    };
    w_thread.join();
    for (&r_threads) |*t| t.join();

    if (writer_err) |e| return e;
    for (&r_ctxs) |rc| {
        if (rc.err) |e| return e;
        try std.testing.expect(!rc.invariant_failed);
        try std.testing.expect(rc.reads_ok >= 1);
    }

    // Force clean writer close so `-wal` and `-shm` are unlinked on disk, then confirm `--dry-run`
    // reader observes all 300 rows and recreates ZERO `-wal` or `-shm` files on disk!
    {
        var clean_w = try Db.openFile(db_z);
        try clean_w.exec("PRAGMA wal_checkpoint(TRUNCATE);");
        clean_w.close();
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, wal_plain, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, shm_plain, .{}));
    {
        var final_ro = try Db.openFileReadOnlyAuto(gpa, io, db_z, db_plain, true);
        defer final_ro.db.close();
        try std.testing.expect(!final_ro.degraded_immutable);
        try std.testing.expectEqual(expected_final_rows, try final_ro.db.queryInt("SELECT COUNT(*) FROM ledger_items;"));
        try std.testing.expectEqual(
            @divExact(expected_final_rows * (expected_final_rows + 1), 2),
            try final_ro.db.queryInt("SELECT SUM(val) FROM ledger_items;"),
        );
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, wal_plain, .{}));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, shm_plain, .{}));
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, wal_plain, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, shm_plain, .{}));
}

test "deterministic .heap_shm and virtual_empty_wal return error.Busy (never torn read) when concurrent writer checkpoints pgno >= 2 without changing MAIN_DB bytes 24..28" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const db_plain = try std.Io.Dir.path.join(gpa, &.{ root, "heap_ckpt_guard.db" });
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    const wal_plain = try std.fmt.allocPrint(gpa, "{s}-wal", .{db_plain});
    defer gpa.free(wal_plain);
    const shm_plain = try std.fmt.allocPrint(gpa, "{s}-shm", .{db_plain});
    defer gpa.free(shm_plain);

    const ReadDiskCc = struct {
        fn get(io_h: std.Io, path: []const u8) !u32 {
            const f = try std.Io.Dir.cwd().openFile(io_h, path, .{ .mode = .read_only });
            defer f.close(io_h);
            var hdr: [32]u8 = undefined;
            var rbuf: [64]u8 = undefined;
            var fr = f.reader(io_h, &rbuf);
            const n = try fr.interface.readSliceShort(&hdr);
            try std.testing.expect(n >= 28);
            return std.mem.readInt(u32, hdr[24..28], .big);
        }
    };

    const row_count: i64 = 48;
    const pad_3k = "p" ** 3000;
    {
        var init_db = try Db.openFile(db_z);
        defer init_db.close();
        try init_db.exec(
            \\CREATE TABLE pages_items (
            \\    id  INTEGER PRIMARY KEY,
            \\    val INTEGER NOT NULL,
            \\    pad TEXT NOT NULL
            \\);
            \\PRAGMA user_version = 5;
        );
        try init_db.beginImmediate();
        var ins = try init_db.prepare("INSERT INTO pages_items (id, val, pad) VALUES (?, ?, ?);");
        var id: i64 = 1;
        while (id <= row_count) : (id += 1) {
            try ins.bindInt64(1, id);
            try ins.bindInt64(2, id * 10);
            try ins.bindText(3, pad_3k);
            try ins.execDone();
            try ins.reset();
        }
        ins.deinit();
        try init_db.commit();
        try init_db.exec("PRAGMA wal_checkpoint(TRUNCATE);");
    }

    // 1. `.heap_shm` (`?readonly_shm=1&metafs_heap_shm=1`) vs mid-query `UPDATE (pgno >= 2)` + `PRAGMA wal_checkpoint(PASSIVE)`.
    {
        var wdb = try Db.openFile(db_z);
        defer wdb.close();
        try wdb.exec("PRAGMA wal_autocheckpoint = 0;");
        try wdb.exec("UPDATE pages_items SET val = 101 WHERE id = 1;");

        const cc_before = try ReadDiskCc.get(io, db_plain);

        const heap_uri_z = try Db.buildSqliteFileUriZ(gpa, db_plain, "?readonly_shm=1&metafs_heap_shm=1");
        defer gpa.free(heap_uri_z);
        var ro_heap = try Db.openRoWalUriZ(heap_uri_z.ptr);
        defer ro_heap.close();
        try ro_heap.exec("PRAGMA cache_size = 1;");

        var stmt = try ro_heap.prepare("SELECT id, val FROM pages_items ORDER BY id ASC;");
        defer stmt.deinit();
        try std.testing.expect(try stmt.step());
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 101), stmt.columnInt64(1));

        // Pure WAL tail append on `pgno >= 2` WITHOUT checkpointing does NOT touch `MAIN_DB`,
        // so `.heap_shm` finishes its point-in-time MVCC snapshot scan with 0 false-positive `Busy`
        // and observes pre-update `val = 480` on `id = 48`!
        try wdb.exec("UPDATE pages_items SET val = 999999 WHERE id = 48;");
        var last_id: i64 = 1;
        var last_val: i64 = 101;
        while (try stmt.step()) {
            last_id = stmt.columnInt64(0);
            last_val = stmt.columnInt64(1);
        }
        try std.testing.expectEqual(row_count, last_id);
        try std.testing.expectEqual(row_count * 10, last_val);
        try stmt.reset();

        // Now begin a new scan on `ro_heap` (still bound to its initial WAL snapshot where `id = 48` is `480`),
        // and run `PRAGMA wal_checkpoint(PASSIVE)` mid-query to backfill `id = 48` (`999999`, `pgno >= 2`) into `MAIN_DB`.
        try std.testing.expect(try stmt.step());
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));
        try wdb.exec("PRAGMA wal_checkpoint(PASSIVE);");

        // Confirm `MAIN_DB` header bytes `24..28` did NOT change on disk!
        const cc_after = try ReadDiskCc.get(io, db_plain);
        try std.testing.expectEqual(cc_before, cc_after);

        // Stepping `ro_heap` across remaining leaf pages MUST fail closed with `error.Busy` (`SQLITE_BUSY`), never returning torn row 48!
        var got_busy = false;
        while (true) {
            const has_more = stmt.step() catch |err| {
                try std.testing.expectEqual(error.Busy, err);
                got_busy = true;
                break;
            };
            if (!has_more) break;
        }
        try std.testing.expect(got_busy);
    }

    // 2. `virtual_empty_wal = 1` (after prior writer unlinked `-wal`/`-shm`) vs mid-query `UPDATE (pgno >= 2)` + `PRAGMA wal_checkpoint(TRUNCATE)`.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, wal_plain, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, shm_plain, .{}));
    {
        const cc_before = try ReadDiskCc.get(io, db_plain);

        var ro_vempty = try Db.openFileReadOnlyWithWalRequired(gpa, io, db_z, db_plain);
        defer ro_vempty.db.close();
        try ro_vempty.db.exec("PRAGMA cache_size = 1;");

        var stmt = try ro_vempty.db.prepare("SELECT id, val FROM pages_items ORDER BY id ASC;");
        defer stmt.deinit();
        try std.testing.expect(try stmt.step());
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, wal_plain, .{}));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, shm_plain, .{}));

        // Concurrent writer attaches mid-read, updates leaf page `id = 48` (`pgno >= 2`), and runs `TRUNCATE` checkpoint!
        var wdb2 = try Db.openFile(db_z);
        defer wdb2.close();
        try wdb2.exec("UPDATE pages_items SET val = 777777 WHERE id = 48;");
        try wdb2.exec("PRAGMA wal_checkpoint(TRUNCATE);");

        // Confirm `MAIN_DB` header bytes `24..28` STILL did NOT change on disk!
        const cc_after = try ReadDiskCc.get(io, db_plain);
        try std.testing.expectEqual(cc_before, cc_after);

        var got_busy = false;
        while (true) {
            const has_more = stmt.step() catch |err| {
                try std.testing.expectEqual(error.Busy, err);
                got_busy = true;
                break;
            };
            if (!has_more) break;
        }
        try std.testing.expect(got_busy);
    }
}
