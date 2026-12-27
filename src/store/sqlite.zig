//! Low-level C bindings to vendored `vendor/sqlite3/sqlite3.c` and typed
//! parameterized statement / transaction wrappers.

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

/// Complete schema v1 DDL (8 tables + indexes) per DESIGN.md §3.3 + Track 3 `node_git_refs`.
pub const schema_v1_sql: [:0]const u8 =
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
    \\CREATE TABLE IF NOT EXISTS clone_nodes (
    \\    node_id              TEXT PRIMARY KEY,
    \\    repo_id              TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
    \\    name                 TEXT NOT NULL,
    \\    node_kind            TEXT NOT NULL CHECK (node_kind IN ('host_root', 'workspace')),
    \\    parent_node_id       TEXT REFERENCES clone_nodes(node_id) ON DELETE RESTRICT,
    \\    origin_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE RESTRICT,
    \\    depth                INTEGER NOT NULL CHECK (depth >= 0),
    \\    state                TEXT NOT NULL CHECK (state IN ('creating', 'ready', 'pruning', 'pruned', 'corrupted')),
    \\    backend_used         TEXT NOT NULL CHECK (backend_used IN ('host_direct', 'clonefile', 'ficlone', 'btrfs_subvol', 'copy_fallback')),
    \\    work_path            TEXT NOT NULL,
    \\    ephemeral_root_path  TEXT,
    \\    index_path           TEXT,
    \\    base_commit_sha      TEXT,
    \\    host_head_sha        TEXT,
    \\    public_base_sha      TEXT,
    \\    host_dirty_state     TEXT NOT NULL DEFAULT 'clean' CHECK (host_dirty_state IN ('clean', 'dirty', 'merging', 'rebasing')),
    \\    active_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE SET NULL,
    \\    last_export_ref      TEXT,
    \\    last_export_sha      TEXT,
    \\    last_export_tree_sha TEXT,
    \\    build_generation     INTEGER NOT NULL DEFAULT 0 CHECK (build_generation >= 0),
    \\    created_at_ms        INTEGER NOT NULL,
    \\    updated_at_ms        INTEGER NOT NULL,
    \\    pruned_at_ms         INTEGER,
    \\    metadata_json        TEXT NOT NULL DEFAULT '{}',
    \\    slot                 INTEGER CHECK (slot IS NULL OR slot >= 0),
    \\    CHECK (
    \\        (node_kind = 'host_root' AND parent_node_id IS NULL AND depth = 0 AND origin_checkpoint_id IS NULL)
    \\        OR
    \\        (node_kind = 'workspace' AND parent_node_id IS NOT NULL AND depth >= 1)
    \\    ),
    \\    CHECK (
    \\        (state = 'pruned' AND pruned_at_ms IS NOT NULL)
    \\        OR
    \\        (state != 'pruned' AND pruned_at_ms IS NULL)
    \\    )
    \\);
    \\
    \\CREATE UNIQUE INDEX IF NOT EXISTS idx_clone_nodes_active_name
    \\    ON clone_nodes(repo_id, name)
    \\    WHERE state != 'pruned';
    \\
    \\CREATE UNIQUE INDEX IF NOT EXISTS idx_clone_nodes_host_root
    \\    ON clone_nodes(repo_id)
    \\    WHERE node_kind = 'host_root';
    \\
    \\CREATE INDEX IF NOT EXISTS idx_clone_nodes_parent
    \\    ON clone_nodes(parent_node_id);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_clone_nodes_repo_state
    \\    ON clone_nodes(repo_id, state);
    \\
    \\CREATE TABLE IF NOT EXISTS checkpoints (
    \\    checkpoint_id        TEXT PRIMARY KEY,
    \\    node_id              TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE RESTRICT,
    \\    seq                  INTEGER NOT NULL CHECK (seq >= 0),
    \\    kind                 TEXT NOT NULL CHECK (kind IN ('base', 'checkpoint', 'export')),
    \\    git_commit_sha       TEXT NOT NULL,
    \\    git_ref              TEXT NOT NULL,
    \\    parent_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE RESTRICT,
    \\    message              TEXT NOT NULL DEFAULT '',
    \\    files_changed        INTEGER NOT NULL DEFAULT 0 CHECK (files_changed >= 0),
    \\    pinned_for_fork      INTEGER NOT NULL DEFAULT 0 CHECK (pinned_for_fork >= 0),
    \\    created_at_ms        INTEGER NOT NULL,
    \\    UNIQUE (node_id, seq)
    \\);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_checkpoints_node_seq
    \\    ON checkpoints(node_id, seq DESC);
    \\
    \\CREATE TABLE IF NOT EXISTS node_git_refs (
    \\    ref_name          TEXT PRIMARY KEY,
    \\    node_id           TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE RESTRICT,
    \\    ref_kind          TEXT NOT NULL CHECK (ref_kind IN ('base', 'head', 'pin', 'legacy_ckpt')),
    \\    tip_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE RESTRICT,
    \\    tip_commit_sha    TEXT NOT NULL,
    \\    created_at_ms     INTEGER NOT NULL,
    \\    updated_at_ms     INTEGER NOT NULL
    \\);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_node_git_refs_node
    \\    ON node_git_refs(node_id);
    \\
    \\CREATE UNIQUE INDEX IF NOT EXISTS idx_node_git_refs_node_head
    \\    ON node_git_refs(node_id) WHERE ref_kind = 'head';
    \\
    \\CREATE TABLE IF NOT EXISTS node_policy_map (
    \\    node_id     TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE CASCADE,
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
    \\    node_id      TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE CASCADE,
    \\    rel_path     TEXT NOT NULL,
    \\    origin       TEXT NOT NULL CHECK (origin IN ('host_ignored', 'parent_inherited')),
    \\    entry_kind   TEXT NOT NULL CHECK (entry_kind IN ('file', 'symlink', 'dir')),
    \\    size_bytes   INTEGER CHECK (size_bytes IS NULL OR size_bytes >= 0),
    \\    mtime_ns     INTEGER NOT NULL,
    \\    mode         INTEGER NOT NULL,
    \\    sha256       TEXT,
    \\    PRIMARY KEY (node_id, rel_path)
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS build_slot_leases (
    \\    slot_id           INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    holder_pid        INTEGER NOT NULL,
    \\    pid_start_time_ms INTEGER NOT NULL,
    \\    holder_pgid       INTEGER NOT NULL DEFAULT 0,
    \\    pgid_start_time_ms INTEGER NOT NULL DEFAULT 0,
    \\    node_id           TEXT REFERENCES clone_nodes(node_id) ON DELETE SET NULL,
    \\    adapter           TEXT NOT NULL,
    \\    jobs_granted      INTEGER NOT NULL CHECK (jobs_granted > 0),
    \\    mem_budget_mb     INTEGER NOT NULL CHECK (mem_budget_mb >= 0),
    \\    acquired_at_ms    INTEGER NOT NULL,
    \\    heartbeat_at_ms   INTEGER NOT NULL,
    \\    command           TEXT NOT NULL DEFAULT '',
    \\    lease_mode        TEXT NOT NULL DEFAULT 'pooled' CHECK (lease_mode IN ('pooled', 'unpooled'))
    \\);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_build_slots_pid
    \\    ON build_slot_leases(holder_pid, pid_start_time_ms);
    \\
    \\CREATE TABLE IF NOT EXISTS op_journal (
    \\    op_id         TEXT PRIMARY KEY,
    \\    repo_id       TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
    \\    node_id       TEXT REFERENCES clone_nodes(node_id) ON DELETE SET NULL,
    \\    op_type       TEXT NOT NULL CHECK (op_type IN ('init', 'create', 'fork', 'checkpoint', 'rollback', 'commit', 'rm', 'gc')),
    \\    step          TEXT NOT NULL,
    \\    status        TEXT NOT NULL CHECK (status IN ('pending', 'committed', 'aborted', 'needs_doctor')),
    \\    payload_json      TEXT NOT NULL DEFAULT '{}',
    \\    pid               INTEGER NOT NULL,
    \\    pid_start_time_ms INTEGER NOT NULL DEFAULT 0,
    \\    started_at_ms     INTEGER NOT NULL,
    \\    updated_at_ms INTEGER NOT NULL,
    \\    error_message TEXT
    \\);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_op_journal_status
    \\    ON op_journal(status, updated_at_ms);
    \\
    \\CREATE UNIQUE INDEX IF NOT EXISTS idx_op_journal_node_pending
    \\    ON op_journal(node_id)
    \\    WHERE status = 'pending' AND node_id IS NOT NULL;
;

/// Partial unique index enforcing active workspace slot uniqueness per repository.
/// Executed outside `schema_v1_sql` so v2 -> v3 upgrades run `ALTER TABLE` first.
pub const active_slot_index_sql: [:0]const u8 =
    "CREATE UNIQUE INDEX IF NOT EXISTS idx_clone_nodes_active_slot " ++
    "ON clone_nodes(repo_id, slot) WHERE state != 'pruned' AND slot IS NOT NULL;";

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

    fn hasUniqueGitRefIndex(self: *Db) Error!bool {
        var idx_names: [32][128]u8 = undefined;
        var idx_lens: [32]usize = undefined;
        var count: usize = 0;

        {
            var stmt = try self.prepare("PRAGMA index_list(checkpoints);");
            defer stmt.deinit();
            while (try stmt.step()) {
                // PRAGMA index_list columns: seq(0), name(1), unique(2), origin(3), partial(4).
                const is_unique = stmt.columnInt64(2) != 0;
                const is_partial = stmt.columnInt64(4) != 0;
                if (!is_unique or is_partial) continue;
                const name = stmt.columnText(1);
                if (count < idx_names.len and name.len <= idx_names[count].len) {
                    @memcpy(idx_names[count][0..name.len], name);
                    idx_lens[count] = name.len;
                    count += 1;
                }
            }
        }

        for (0..count) |i| {
            const idx_name = idx_names[i][0..idx_lens[i]];
            var sql_buf: [320]u8 = undefined;
            var pos: usize = 0;
            const prefix = "PRAGMA index_info(\"";
            if (prefix.len + idx_name.len * 2 + 4 >= sql_buf.len) continue;
            @memcpy(sql_buf[pos .. pos + prefix.len], prefix);
            pos += prefix.len;
            for (idx_name) |ch| {
                if (ch == '"') {
                    sql_buf[pos] = '"';
                    pos += 1;
                }
                sql_buf[pos] = ch;
                pos += 1;
            }
            const suffix = "\");";
            @memcpy(sql_buf[pos .. pos + suffix.len], suffix);
            pos += suffix.len;
            sql_buf[pos] = 0;
            const pragma_sql: [:0]const u8 = sql_buf[0..pos :0];

            var info_stmt = try self.prepare(pragma_sql);
            defer info_stmt.deinit();
            var col_count: usize = 0;
            var is_git_ref = false;
            while (try info_stmt.step()) {
                // PRAGMA index_info columns: seqno(0), cid(1), name(2).
                col_count += 1;
                if (col_count == 1 and std.mem.eql(u8, info_stmt.columnText(2), "git_ref")) {
                    is_git_ref = true;
                }
            }
            if (col_count == 1 and is_git_ref) return true;
        }
        return false;
    }

    pub fn getUserVersion(self: *Db) Error!i64 {
        return try self.queryInt("PRAGMA user_version;");
    }

    fn rebuildCheckpointsDropGitRefUniqueSql(self: *Db) Error!void {
        try self.exec(
            \\CREATE TABLE checkpoints_new (
            \\    checkpoint_id        TEXT PRIMARY KEY,
            \\    node_id              TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE RESTRICT,
            \\    seq                  INTEGER NOT NULL CHECK (seq >= 0),
            \\    kind                 TEXT NOT NULL CHECK (kind IN ('base', 'checkpoint', 'export')),
            \\    git_commit_sha       TEXT NOT NULL,
            \\    git_ref              TEXT NOT NULL,
            \\    parent_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE RESTRICT,
            \\    message              TEXT NOT NULL DEFAULT '',
            \\    files_changed        INTEGER NOT NULL DEFAULT 0 CHECK (files_changed >= 0),
            \\    pinned_for_fork      INTEGER NOT NULL DEFAULT 0 CHECK (pinned_for_fork >= 0),
            \\    created_at_ms        INTEGER NOT NULL,
            \\    UNIQUE (node_id, seq)
            \\);
            \\INSERT INTO checkpoints_new (
            \\    checkpoint_id, node_id, seq, kind, git_commit_sha, git_ref,
            \\    parent_checkpoint_id, message, files_changed, pinned_for_fork, created_at_ms
            \\)
            \\SELECT
            \\    checkpoint_id, node_id, seq, kind, git_commit_sha, git_ref,
            \\    parent_checkpoint_id, message, files_changed, pinned_for_fork, created_at_ms
            \\FROM checkpoints;
            \\DROP TABLE checkpoints;
            \\ALTER TABLE checkpoints_new RENAME TO checkpoints;
            \\CREATE INDEX IF NOT EXISTS idx_checkpoints_node_seq
            \\    ON checkpoints(node_id, seq DESC);
        );
    }

    fn ensureNodeGitRefsAndBackfill(self: *Db) Error!void {
        try self.exec(
            \\CREATE TABLE IF NOT EXISTS node_git_refs (
            \\    ref_name          TEXT PRIMARY KEY,
            \\    node_id           TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE RESTRICT,
            \\    ref_kind          TEXT NOT NULL CHECK (ref_kind IN ('base', 'head', 'pin', 'legacy_ckpt')),
            \\    tip_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE RESTRICT,
            \\    tip_commit_sha    TEXT NOT NULL,
            \\    created_at_ms     INTEGER NOT NULL,
            \\    updated_at_ms     INTEGER NOT NULL
            \\);
            \\CREATE INDEX IF NOT EXISTS idx_node_git_refs_node
            \\    ON node_git_refs(node_id);
            \\CREATE UNIQUE INDEX IF NOT EXISTS idx_node_git_refs_node_head
            \\    ON node_git_refs(node_id) WHERE ref_kind = 'head';
            \\INSERT OR IGNORE INTO node_git_refs (
            \\    ref_name, node_id, ref_kind, tip_checkpoint_id, tip_commit_sha, created_at_ms, updated_at_ms
            \\)
            \\SELECT
            \\    c.git_ref,
            \\    c.node_id,
            \\    CASE
            \\        WHEN c.kind = 'base' OR c.git_ref LIKE '%/base' THEN 'base'
            \\        WHEN c.git_ref LIKE '%/head' THEN 'head'
            \\        WHEN c.git_ref LIKE '%/pin-%' THEN 'pin'
            \\        ELSE 'legacy_ckpt'
            \\    END,
            \\    c.checkpoint_id,
            \\    c.git_commit_sha,
            \\    c.created_at_ms,
            \\    c.created_at_ms
            \\FROM checkpoints c
            \\WHERE c.kind IN ('base', 'checkpoint')
            \\  AND c.git_ref LIKE 'refs/metafs/nodes/%'
            \\  AND c.git_ref NOT IN (SELECT ref_name FROM node_git_refs)
            \\  AND NOT EXISTS (
            \\      SELECT 1 FROM checkpoints c2
            \\      WHERE c2.node_id = c.node_id
            \\        AND c2.kind IN ('base', 'checkpoint')
            \\        AND c2.git_ref = c.git_ref
            \\        AND c2.seq > c.seq
            \\  )
            \\ORDER BY c.seq DESC;
        );
    }

    pub fn initSchemaV1(self: *Db) Error!void {
        const uv = try self.getUserVersion();
        const has_checkpoints = try self.hasTable("checkpoints");
        const has_legacy_unique = has_checkpoints and (try self.hasUniqueGitRefIndex());
        const has_node_git_refs = try self.hasTable("node_git_refs");
        const has_clone_nodes = try self.hasTable("clone_nodes");
        const has_slot_col = !has_clone_nodes or (try self.hasColumn("PRAGMA table_info(clone_nodes);", "slot"));
        const has_op_journal = try self.hasTable("op_journal");
        const has_op_start_col = !has_op_journal or (try self.hasColumn("PRAGMA table_info(op_journal);", "pid_start_time_ms"));

        // Already migrated to v3: do NOT backfill `node_git_refs`, or a deleted
        // `.../head` row could be resurrected while GC removes a pruned node's pins.
        if (uv >= 3 and !has_legacy_unique and has_node_git_refs and has_slot_col and has_op_start_col) {
            try self.exec(schema_v1_sql);
            try self.exec(active_slot_index_sql);
            return;
        }

        // SQLite ignores PRAGMA foreign_keys inside an active transaction, so toggle
        // it around one atomic BEGIN IMMEDIATE .. COMMIT migration transaction.
        try self.exec("PRAGMA foreign_keys = OFF;");
        defer _ = self.exec("PRAGMA foreign_keys = ON;") catch {};

        try self.beginImmediate();
        var committed = false;
        defer if (!committed) self.rollback();

        try self.exec(schema_v1_sql);
        if (!try self.hasColumn("PRAGMA table_info(repos);", "default_excludes")) {
            try self.exec("ALTER TABLE repos ADD COLUMN default_excludes TEXT NOT NULL DEFAULT '[]';");
        }
        if (!try self.hasColumn("PRAGMA table_info(build_slot_leases);", "holder_pgid")) {
            try self.exec("ALTER TABLE build_slot_leases ADD COLUMN holder_pgid INTEGER NOT NULL DEFAULT 0;");
        }
        if (!try self.hasColumn("PRAGMA table_info(build_slot_leases);", "pgid_start_time_ms")) {
            try self.exec("ALTER TABLE build_slot_leases ADD COLUMN pgid_start_time_ms INTEGER NOT NULL DEFAULT 0;");
        }
        if (!try self.hasColumn("PRAGMA table_info(build_slot_leases);", "lease_mode")) {
            try self.exec(
                "ALTER TABLE build_slot_leases ADD COLUMN lease_mode TEXT NOT NULL DEFAULT 'pooled' " ++
                    "CHECK (lease_mode IN ('pooled', 'unpooled'));",
            );
        }
        if (!try self.hasColumn("PRAGMA table_info(op_journal);", "pid_start_time_ms")) {
            try self.exec("ALTER TABLE op_journal ADD COLUMN pid_start_time_ms INTEGER NOT NULL DEFAULT 0;");
        }

        // Only run v0/v1 -> v2 checkpoint rebuild and node_git_refs backfill when not already v2.
        if (uv < 2 or has_legacy_unique or !has_node_git_refs) {
            if (has_checkpoints and has_legacy_unique) {
                try self.rebuildCheckpointsDropGitRefUniqueSql();
            }
            try self.ensureNodeGitRefsAndBackfill();
        }
        if (!try self.hasColumn("PRAGMA table_info(clone_nodes);", "slot")) {
            try self.exec("ALTER TABLE clone_nodes ADD COLUMN slot INTEGER CHECK (slot IS NULL OR slot >= 0);");
        }
        try self.exec(active_slot_index_sql);
        try self.exec("PRAGMA user_version = 3;");

        try self.commit();
        committed = true;

        try self.exec("PRAGMA foreign_keys = ON;");
        var fk_stmt = try self.prepare("PRAGMA foreign_key_check;");
        defer fk_stmt.deinit();
        if (try fk_stmt.step()) return error.ConstraintViolation;
    }
};
