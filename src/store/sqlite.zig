//! Low-level C bindings to vendored `vendor/sqlite3/sqlite3.c`, typed
//! parameterized statement / transaction wrappers, schema v5 DDL
//! (`PRAGMA user_version = 5`), and host resource ledger DDL (`PRAGMA user_version = 1`).

const std = @import("std");

pub const sqlite3 = opaque {};
pub const sqlite3_stmt = opaque {};
pub const sqlite3_destructor_type = usize;

pub const SQLITE_OK: c_int = 0;
pub const SQLITE_BUSY: c_int = 5;
pub const SQLITE_LOCKED: c_int = 6;
pub const SQLITE_CONSTRAINT: c_int = 19;
pub const SQLITE_ROW: c_int = 100;
pub const SQLITE_DONE: c_int = 101;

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
pub const SQLITE_OPEN_URI: c_int = 0x00000040;
pub const SQLITE_OPEN_MEMORY: c_int = 0x00000080;

pub const SQLITE_STATIC: sqlite3_destructor_type = 0;
/// `(sqlite3_destructor_type)-1` passed as `usize` because aarch64 function pointers require alignment > 1.
pub const SQLITE_TRANSIENT: sqlite3_destructor_type = std.math.maxInt(usize);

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

pub const EphemeralSnapshot = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []u8,
};

pub const Db = struct {
    handle: *sqlite3,
    ephemeral_snapshot: ?EphemeralSnapshot = null,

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

    /// Opens an existing WAL database read-only with `readonly_shm=1` when `<path>-shm` already
    /// exists on disk: never creates or truncates `-shm` (falls back to `WAL_HEAPMEMORY_MODE` inside
    /// SQLite if no writer holds the DMS lock, or takes a shared reader lock if a writer is active).
    fn openFileReadOnlyShmReadOnly(allocator: std.mem.Allocator, path: []const u8) Error!Db {
        const uri_z = try buildSqliteFileUriZ(allocator, path, "?readonly_shm=1");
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
        db.exec("PRAGMA busy_timeout = 5000;") catch return error.PragmaInitFailed;
        const timeout = db.queryInt("PRAGMA busy_timeout;") catch return error.PragmaInitFailed;
        if (timeout != 5000) return error.PragmaInitFailed;
        db.exec("PRAGMA query_only = ON;") catch return error.PragmaInitFailed;
        const qo = db.queryInt("PRAGMA query_only;") catch return error.PragmaInitFailed;
        if (qo != 1) return error.PragmaInitFailed;
        return db;
    }

    /// Copies `<path_plain>` and non-empty `<wal_path>` into a private ephemeral OS temp directory
    /// (deleted automatically on `Db.close()`) and opens that snapshot read-only so `--dry-run`
    /// reads 100% of committed WAL frames while creating/modifying ZERO sidecars or timestamps
    /// inside `<repo>/.metafs/` or `$METAFS_HOME` even when `<path_plain>-shm` is absent.
    fn openFileReadOnlyEphemeralWalSnapshot(
        allocator: std.mem.Allocator,
        io: std.Io,
        path_plain: []const u8,
        wal_path: []const u8,
    ) Error!Db {
        const tmp_env = if (@hasDecl(std.c, "getenv")) std.c.getenv("TMPDIR") else null;
        const tmp_raw: []const u8 = if (tmp_env) |p| blk: {
            const s = std.mem.span(p);
            break :blk if (s.len > 0) s else "/tmp";
        } else "/tmp";
        const tmp_base = if (tmp_raw.len > 1) std.mem.trimEnd(u8, tmp_raw, "/") else tmp_raw;

        var snap_dir_opt: ?[]u8 = null;
        var attempt: usize = 0;
        while (attempt < 8) : (attempt += 1) {
            var raw: [8]u8 = undefined;
            io.random(&raw);
            const hex = std.fmt.bytesToHex(raw, .lower);
            const cand = std.fmt.allocPrint(allocator, "{s}/metafs-ro-{s}", .{ tmp_base, &hex }) catch return error.OutOfMemory;
            std.Io.Dir.cwd().createDir(io, cand, .fromMode(0o700)) catch |err| {
                allocator.free(cand);
                if (err == error.PathAlreadyExists) continue;
                return error.OpenFailed;
            };
            snap_dir_opt = cand;
            break;
        }
        const snap_dir = snap_dir_opt orelse return error.OpenFailed;
        errdefer {
            std.Io.Dir.cwd().deleteTree(io, snap_dir) catch {};
            allocator.free(snap_dir);
        }

        const snap_db_z = std.fmt.allocPrintSentinel(allocator, "{s}/snapshot.db", .{snap_dir}, 0) catch return error.OutOfMemory;
        defer allocator.free(snap_db_z);
        const snap_wal = std.fmt.allocPrint(allocator, "{s}/snapshot.db-wal", .{snap_dir}) catch return error.OutOfMemory;
        defer allocator.free(snap_wal);

        std.Io.Dir.copyFile(std.Io.Dir.cwd(), path_plain, std.Io.Dir.cwd(), snap_db_z, io, .{
            .replace = true,
            .permissions = .fromMode(0o600),
        }) catch return error.OpenFailed;
        std.Io.Dir.copyFile(std.Io.Dir.cwd(), wal_path, std.Io.Dir.cwd(), snap_wal, io, .{
            .replace = true,
            .permissions = .fromMode(0o600),
        }) catch return error.OpenFailed;

        var db = try openFileReadOnly(snap_db_z);
        db.ephemeral_snapshot = .{
            .allocator = allocator,
            .io = io,
            .dir_path = snap_dir,
        };
        return db;
    }

    pub const ReadOnlyOpenResult = struct {
        db: Db,
        /// `true` iff standard WAL read-only open failed (e.g. `0o555` / Seatbelt dir where
        /// `-shm` cannot be created) and we fell back to `immutable=1`.
        degraded_immutable: bool,
    };

    /// Opens an existing SQLite DB strictly read-only without mutating schema or data.
    /// - When `prefer_immutable_when_no_wal` is true (`--dry-run` strict zero-write mode):
    ///   - If `<path_plain>-wal` is absent or 0 bytes, opens with `immutable=1` directly (zero sidecars).
    ///   - If `<path_plain>-wal` is non-empty and `<path_plain>-shm` exists (non-root), opens with
    ///     `readonly_shm=1` (zero `-shm` creation or truncation, full WAL visibility).
    ///   - Otherwise (e.g. non-empty `<path_plain>-wal` without `<path_plain>-shm`), reads from an
    ///     ephemeral temp snapshot copy cleaned on `Db.close()` so `<repo>/.metafs/` and `$METAFS_HOME`
    ///     have 100% zero file/mtime/ctime mutations while seeing every committed WAL frame.
    /// - When `prefer_immutable_when_no_wal` is false, uses standard `openFileReadOnly` when writable,
    ///   falling back to `openFileReadOnlyImmutable` (`degraded_immutable = true`) in read-only dirs.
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

        if (prefer_immutable_when_no_wal) {
            const wal_path = std.fmt.allocPrint(allocator, "{s}-wal", .{path_plain}) catch return error.OutOfMemory;
            defer allocator.free(wal_path);
            const wal_has_frames = if (std.Io.Dir.cwd().statFile(io, wal_path, .{ .follow_symlinks = true })) |wal_st|
                wal_st.size > 0
            else |err| switch (err) {
                error.FileNotFound => false,
                else => true,
            };

            if (wal_has_frames) {
                const shm_exists = blk_s: {
                    const shm_path = std.fmt.allocPrint(allocator, "{s}-shm", .{path_plain}) catch break :blk_s false;
                    defer allocator.free(shm_path);
                    _ = std.Io.Dir.cwd().statFile(io, shm_path, .{ .follow_symlinks = true }) catch break :blk_s false;
                    break :blk_s true;
                };
                if (shm_exists and !isRootEuid()) {
                    if (openFileReadOnlyShmReadOnly(allocator, path_plain)) |db_val| {
                        var db = db_val;
                        if (db.getUserVersion()) |_| {
                            return .{ .db = db, .degraded_immutable = false };
                        } else |_| {
                            db.close();
                        }
                    } else |_| {}
                }
                if (openFileReadOnlyEphemeralWalSnapshot(allocator, io, path_plain, wal_path)) |db_val| {
                    var db = db_val;
                    if (db.getUserVersion()) |_| {
                        return .{ .db = db, .degraded_immutable = false };
                    } else |_| {
                        db.close();
                    }
                } else |_| {}
            }

            var imm_db = try openFileReadOnlyImmutable(allocator, path_plain);
            errdefer imm_db.close();
            _ = try imm_db.getUserVersion();
            const planned_immutable = !wal_has_frames and dir_writable;
            return .{ .db = imm_db, .degraded_immutable = !planned_immutable };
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
        _ = sqlite3_close_v2(self.handle);
        if (self.ephemeral_snapshot) |snap| {
            std.Io.Dir.cwd().deleteTree(snap.io, snap.dir_path) catch {};
            snap.allocator.free(snap.dir_path);
            self.ephemeral_snapshot = null;
        }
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

test "openFileReadOnlyAuto reads uncheckpointed WAL without -shm with zero sidecar/mtime/ctime mutations and cleans ephemeral temp dir" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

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
    try std.Io.Dir.cwd().createDirPath(io, src_dir);
    try std.Io.Dir.cwd().createDirPath(io, crashed_dir);
    try std.Io.Dir.cwd().createDirPath(io, empty_wal_dir);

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

        // Copy `state.db` + uncheckpointed `state.db-wal` WITHOUT `state.db-shm` while `wdb` is open.
        try std.Io.Dir.copyFile(std.Io.Dir.cwd(), src_db_z, std.Io.Dir.cwd(), crashed_db_plain, io, .{ .replace = true });
        try std.Io.Dir.copyFile(std.Io.Dir.cwd(), src_wal, std.Io.Dir.cwd(), crashed_wal, io, .{ .replace = true });
    }

    // Confirm row genuinely lives ONLY in `state.db-wal` (not yet checkpointed into `state.db`) and `-shm` is absent.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, crashed_shm, .{}));
    {
        var imm = try Db.openFileReadOnlyImmutable(gpa, crashed_db_plain);
        defer imm.close();
        try std.testing.expectEqual(@as(i64, 0), try imm.queryInt("SELECT COUNT(*) FROM global_config WHERE key = 'wal_only_key';"));
    }

    const dir_st_before = try std.Io.Dir.cwd().statFile(io, crashed_dir, .{});
    const db_st_before = try std.Io.Dir.cwd().statFile(io, crashed_db_plain, .{});
    const wal_st_before = try std.Io.Dir.cwd().statFile(io, crashed_wal, .{});
    try std.testing.expect(wal_st_before.size > 0);

    var snap_tmp_copy: ?[]u8 = null;
    defer if (snap_tmp_copy) |p| gpa.free(p);
    {
        var ro = try Db.openFileReadOnlyAuto(gpa, io, crashed_db_z, crashed_db_plain, true);
        defer ro.db.close();
        try std.testing.expect(!ro.degraded_immutable);
        try std.testing.expect(ro.db.ephemeral_snapshot != null);
        snap_tmp_copy = try gpa.dupe(u8, ro.db.ephemeral_snapshot.?.dir_path);
        try std.testing.expectEqual(@as(i64, 1), try ro.db.queryInt("SELECT COUNT(*) FROM global_config WHERE key = 'wal_only_key';"));
    }

    // Ephemeral temp dir cleaned on close(), zero `-shm` created, and zero size/mtime mutations!
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, snap_tmp_copy.?, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, crashed_shm, .{}));
    const dir_st_after = try std.Io.Dir.cwd().statFile(io, crashed_dir, .{});
    const db_st_after = try std.Io.Dir.cwd().statFile(io, crashed_db_plain, .{});
    const wal_st_after = try std.Io.Dir.cwd().statFile(io, crashed_wal, .{});
    try std.testing.expectEqual(dir_st_before.mtime.toNanoseconds(), dir_st_after.mtime.toNanoseconds());
    try std.testing.expectEqual(db_st_before.size, db_st_after.size);
    try std.testing.expectEqual(db_st_before.mtime.toNanoseconds(), db_st_after.mtime.toNanoseconds());
    try std.testing.expectEqual(wal_st_before.size, wal_st_after.size);
    try std.testing.expectEqual(wal_st_before.mtime.toNanoseconds(), wal_st_after.mtime.toNanoseconds());

    // 0-byte `state.db-wal` uses `immutable=1` directly without creating `-shm` or ephemeral snapshot.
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
        try std.testing.expect(ro_empty.db.ephemeral_snapshot == null);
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
