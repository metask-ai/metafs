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

    /// Opens an existing file-backed SQLite connection read-only with `immutable=1`,
    /// allowing reads in sandboxed / read-only directories where WAL `-shm` cannot be created or written.
    /// Note: uncheckpointed WAL frames may not be visible when opened immutable.
    pub fn openFileReadOnlyImmutable(allocator: std.mem.Allocator, path: []const u8) Error!Db {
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
        uri_buf.appendSlice(allocator, "?immutable=1") catch return error.OpenFailed;
        const uri_z = uri_buf.toOwnedSliceSentinel(allocator, 0) catch return error.OpenFailed;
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

    pub const ReadOnlyOpenResult = struct {
        db: Db,
        /// `true` iff standard WAL read-only open failed (e.g. `0o555` / Seatbelt dir where
        /// `-shm` cannot be created) and we fell back to `immutable=1`.
        degraded_immutable: bool,
    };

    /// Opens an existing SQLite DB strictly read-only without mutating schema or data.
    /// - When `prefer_immutable_when_no_wal` is true and `<path_plain>-wal` is absent on disk,
    ///   opens with `immutable=1` directly so `--dry-run` / read-only queries create ZERO
    ///   `-shm`/`-wal` sidecar files while reading 100% of committed pages.
    /// - Otherwise tries `openFileReadOnly` and probes page 1 (`getUserVersion()`) before
    ///   returning; if WAL `-shm` creation is blocked (read-only directory / sandbox), closes
    ///   the handle and falls back to `openFileReadOnlyImmutable` + page-1 probe.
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
        var wal_absent = false;
        if (prefer_immutable_when_no_wal) {
            if (std.fmt.allocPrint(allocator, "{s}-wal", .{path_plain})) |wal_path| {
                defer allocator.free(wal_path);
                if (std.Io.Dir.cwd().statFile(io, wal_path, .{ .follow_symlinks = true })) |_| {
                    wal_absent = false;
                } else |err| switch (err) {
                    error.FileNotFound => wal_absent = true,
                    else => wal_absent = false,
                }
            } else |_| {}
        }

        if (dir_writable and (!prefer_immutable_when_no_wal or !wal_absent)) {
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
        const planned_immutable = prefer_immutable_when_no_wal and wal_absent and dir_writable;
        return .{ .db = imm_db, .degraded_immutable = !planned_immutable };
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
            (try self.hasTable("host_resource_allocations")))
        {
            const has_rl = try self.hasTable("resource_locks");
            const has_sk = try self.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key");
            if (has_rl and has_sk) return;
            // Additive v2.0.0+ schema migration on existing user_version=1 ledger DBs.
            try self.beginImmediate();
            var committed = false;
            defer if (!committed) self.rollback();
            if (!has_rl) try self.exec(resource_locks_schema_sql);
            if (!has_sk) try self.exec("ALTER TABLE host_resource_allocations ADD COLUMN slot_key TEXT NOT NULL DEFAULT '';");
            try self.commit();
            committed = true;
            return;
        }
        try self.beginImmediate();
        var committed = false;
        defer if (!committed) self.rollback();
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
        if (uv == 5 and
            (try self.hasTable("workspaces")) and
            (try self.hasTable("snapshot_cache")) and
            (try self.hasTable("deleted_workspaces")) and
            (try self.hasTable("project_slot_allocations")) and
            (try self.hasTable("host_resource_allocations")))
        {
            const has_rl = try self.hasTable("resource_locks");
            const has_proj_sk = try self.hasColumn("PRAGMA table_info(project_slot_allocations);", "slot_key");
            const has_host_sk = try self.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key");
            if (has_rl and has_proj_sk and has_host_sk) return;
            // Additive v2.0.0+ schema migration on existing user_version=5 project DBs.
            try self.beginImmediate();
            var committed = false;
            defer if (!committed) self.rollback();
            if (!has_rl) try self.exec(resource_locks_schema_sql);
            if (!has_proj_sk) try self.exec("ALTER TABLE project_slot_allocations ADD COLUMN slot_key TEXT NOT NULL DEFAULT '';");
            if (!has_host_sk) try self.exec("ALTER TABLE host_resource_allocations ADD COLUMN slot_key TEXT NOT NULL DEFAULT '';");
            try self.commit();
            committed = true;
            return;
        }
        if (uv != 0 or
            (try self.hasTable("clone_nodes")) or
            (try self.hasTable("checkpoints")) or
            (try self.hasTable("node_git_refs")) or
            (try self.hasTable("workspaces")) or
            (try self.hasTable("repos")))
        {
            return error.UnsupportedLegacySchema;
        }

        try self.beginImmediate();
        var committed = false;
        defer if (!committed) self.rollback();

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
