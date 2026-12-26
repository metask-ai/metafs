//! SQLite WAL persistence layer wrapping vendored `vendor/sqlite3/sqlite3.c`.
//! Dependency rule (DESIGN.md §2.2): depends on `core` and vendored `sqlite3.c`.

const std = @import("std");
const core = @import("core");

pub const sqlite3 = opaque {};
pub const sqlite3_stmt = opaque {};

pub const SQLITE_OK: c_int = 0;
pub const SQLITE_ROW: c_int = 100;
pub const SQLITE_DONE: c_int = 101;
pub const SQLITE_OPEN_READWRITE: c_int = 0x00000002;
pub const SQLITE_OPEN_CREATE: c_int = 0x00000004;
pub const SQLITE_OPEN_MEMORY: c_int = 0x00000080;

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
extern "c" fn sqlite3_prepare_v2(
    db: *sqlite3,
    zSql: [*]const u8,
    nByte: c_int,
    ppStmt: *?*sqlite3_stmt,
    pzTail: ?*?[*:0]const u8,
) c_int;
extern "c" fn sqlite3_step(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_finalize(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_column_int64(stmt: *sqlite3_stmt, iCol: c_int) i64;
extern "c" fn sqlite3_column_text(stmt: *sqlite3_stmt, iCol: c_int) ?[*]const u8;
extern "c" fn sqlite3_column_bytes(stmt: *sqlite3_stmt, iCol: c_int) c_int;

pub const Error = error{
    OpenFailed,
    PragmaInitFailed,
    ExecFailed,
    PrepareFailed,
    StepFailed,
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

/// Complete Gate 0 v1.1 DDL (7 tables + indexes) per DESIGN.md §3.3.
pub const schema_v1_sql: [:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS repos (
    \\    repo_id          TEXT PRIMARY KEY,
    \\    host_root_path   TEXT NOT NULL UNIQUE,
    \\    git_dir_path     TEXT NOT NULL,
    \\    ws_root_path     TEXT NOT NULL,
    \\    fs_type          TEXT NOT NULL CHECK (fs_type IN ('apfs', 'btrfs', 'xfs_reflink', 'bcachefs', 'ext4_fallback', 'loopback_btrfs', 'loopback_xfs')),
    \\    cow_capability   TEXT NOT NULL CHECK (cow_capability IN ('clonefile', 'ficlone', 'btrfs_subvol', 'copy_fallback')),
    \\    default_adapters TEXT NOT NULL DEFAULT '[]',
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
    \\    git_ref              TEXT NOT NULL UNIQUE,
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
    \\    node_id           TEXT REFERENCES clone_nodes(node_id) ON DELETE SET NULL,
    \\    adapter           TEXT NOT NULL,
    \\    jobs_granted      INTEGER NOT NULL CHECK (jobs_granted > 0),
    \\    mem_budget_mb     INTEGER NOT NULL CHECK (mem_budget_mb >= 0),
    \\    acquired_at_ms    INTEGER NOT NULL,
    \\    heartbeat_at_ms   INTEGER NOT NULL,
    \\    command           TEXT NOT NULL DEFAULT ''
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
    \\    payload_json  TEXT NOT NULL DEFAULT '{}',
    \\    pid           INTEGER NOT NULL,
    \\    started_at_ms INTEGER NOT NULL,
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
    /// executed and verified before returning (Astra #3).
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

    pub fn exec(self: *Db, sql: [:0]const u8) Error!void {
        var errmsg: ?[*:0]u8 = null;
        defer if (errmsg) |msg| sqlite3_free(msg);
        const rc = sqlite3_exec(self.handle, sql.ptr, null, null, &errmsg);
        if (rc != SQLITE_OK) return error.ExecFailed;
    }

    pub fn queryInt(self: *Db, sql: [:0]const u8) Error!i64 {
        var stmt: ?*sqlite3_stmt = null;
        const len_c: c_int = @intCast(sql.len);
        if (sqlite3_prepare_v2(self.handle, sql.ptr, len_c, &stmt, null) != SQLITE_OK or stmt == null) {
            return error.PrepareFailed;
        }
        defer _ = sqlite3_finalize(stmt.?);

        const rc = sqlite3_step(stmt.?);
        if (rc != SQLITE_ROW) return error.StepFailed;
        return sqlite3_column_int64(stmt.?, 0);
    }

    fn queryTextEquals(self: *Db, sql: [:0]const u8, expected: []const u8) bool {
        var stmt: ?*sqlite3_stmt = null;
        const len_c: c_int = @intCast(sql.len);
        if (sqlite3_prepare_v2(self.handle, sql.ptr, len_c, &stmt, null) != SQLITE_OK or stmt == null) {
            return false;
        }
        defer _ = sqlite3_finalize(stmt.?);

        if (sqlite3_step(stmt.?) != SQLITE_ROW) return false;
        const ptr = sqlite3_column_text(stmt.?, 0) orelse return false;
        const nbytes: usize = @intCast(sqlite3_column_bytes(stmt.?, 0));
        return std.ascii.eqlIgnoreCase(ptr[0..nbytes], expected);
    }

    pub fn queryTextAlloc(
        self: *Db,
        allocator: std.mem.Allocator,
        sql: [:0]const u8,
    ) Error!?[]u8 {
        var stmt: ?*sqlite3_stmt = null;
        const len_c: c_int = @intCast(sql.len);
        if (sqlite3_prepare_v2(self.handle, sql.ptr, len_c, &stmt, null) != SQLITE_OK or stmt == null) {
            return error.PrepareFailed;
        }
        defer _ = sqlite3_finalize(stmt.?);

        const rc = sqlite3_step(stmt.?);
        if (rc == SQLITE_DONE) return null;
        if (rc != SQLITE_ROW) return error.StepFailed;

        const ptr = sqlite3_column_text(stmt.?, 0) orelse return null;
        const nbytes: usize = @intCast(sqlite3_column_bytes(stmt.?, 0));
        return try allocator.dupe(u8, ptr[0..nbytes]);
    }

    pub fn initSchemaV1(self: *Db) Error!void {
        try self.exec(schema_v1_sql);
    }
};

test "sqlite compile options and version" {
    try std.testing.expect(sqliteVersion().len > 0);
    try std.testing.expectEqualStrings("3.55.0", sqliteVersion());
    try std.testing.expect(isThreadsafe());
    try std.testing.expect(isLoadExtensionOmitted());
    try std.testing.expect(!isFts5Enabled());
    try std.testing.expectEqual(@as(u32, 1), core.schema_version);
}

test "Db.openFile enforces WAL, foreign_keys, and busy_timeout without initSchemaV1" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [128]u8 = undefined;
    const db_path = try std.fmt.bufPrintZ(&path_buf, ".zig-cache/tmp/{s}/state.db", .{&tmp.sub_path});

    var db = try Db.openFile(db_path);
    defer db.close();

    const mode = (try db.queryTextAlloc(gpa, "PRAGMA journal_mode;")).?;
    defer gpa.free(mode);
    try std.testing.expectEqualStrings("wal", mode);
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("PRAGMA foreign_keys;"));
    try std.testing.expectEqual(@as(i64, 5000), try db.queryInt("PRAGMA busy_timeout;"));
}

test "schema v1 enforces 5-state check, FK, pending op uniqueness, and v1.1 columns" {
    const gpa = std.testing.allocator;
    var db = try Db.openMemory();
    defer db.close();

    try std.testing.expectEqual(@as(i64, 1), try db.queryInt("PRAGMA foreign_keys;"));
    try std.testing.expectEqual(@as(i64, 5000), try db.queryInt("PRAGMA busy_timeout;"));
    const mode = (try db.queryTextAlloc(gpa, "PRAGMA journal_mode;")).?;
    defer gpa.free(mode);
    try std.testing.expectEqualStrings("memory", mode);

    try db.initSchemaV1();

    const table_count = try db.queryInt(
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN (" ++
            "'repos','clone_nodes','checkpoints','node_policy_map'," ++
            "'node_seed_entries','build_slot_leases','op_journal');",
    );
    try std.testing.expectEqual(@as(i64, 7), table_count);

    // Foreign key violation must be rejected immediately.
    try std.testing.expectError(error.ExecFailed, db.exec(
        "INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, depth, state, backend_used, work_path, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_bad', 'missing_repo', 'ws', 'host_root', 0, 'ready', 'host_direct', '/tmp', 0, 0);",
    ));

    try db.exec(
        "INSERT INTO repos (repo_id, host_root_path, git_dir_path, ws_root_path, fs_type, cow_capability, created_at_ms, updated_at_ms) " ++
            "VALUES ('r_1', '/repo', '/repo/.git', '/ws', 'apfs', 'clonefile', 1, 1);",
    );

    // Removed 'committed' state must be rejected by clone_nodes.state CHECK.
    try std.testing.expectError(error.ExecFailed, db.exec(
        "INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, depth, state, backend_used, work_path, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_root', 'r_1', 'host', 'host_root', 0, 'committed', 'host_direct', '/repo', 1, 1);",
    ));

    // Valid host_root with new v1.1 columns.
    try db.exec(
        "INSERT INTO clone_nodes (node_id, repo_id, name, node_kind, depth, state, backend_used, work_path, host_dirty_state, public_base_sha, last_export_tree_sha, build_generation, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_root', 'r_1', 'host', 'host_root', 0, 'ready', 'host_direct', '/repo', 'merging', NULL, NULL, 0, 1, 1);",
    );

    // Orthogonal node_policy_map placement + seed_mode and nullable dir seed entries.
    try db.exec(
        "INSERT INTO node_policy_map (node_id, rel_path, entry_kind, policy, placement, seed_mode, source_rule) " ++
            "VALUES ('n_root', 'target', 'dir', 'ephemeral', 'external_dir', 'cow_from_warm_base', 'adapter:rust');",
    );
    try db.exec(
        "INSERT INTO node_seed_entries (node_id, rel_path, origin, entry_kind, size_bytes, mtime_ns, mode, sha256) " ++
            "VALUES ('n_root', 'config/local', 'host_ignored', 'dir', NULL, 100, 493, NULL);",
    );

    // Partial unique index idx_op_journal_node_pending rejects duplicate pending ops for same node_id.
    try db.exec(
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) " ++
            "VALUES ('op_1', 'r_1', 'n_root', 'checkpoint', 'init', 'pending', 123, 1, 1);",
    );
    try std.testing.expectError(error.ExecFailed, db.exec(
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) " ++
            "VALUES ('op_2', 'r_1', 'n_root', 'rm', 'init', 'pending', 124, 2, 2);",
    ));
    // Non-pending rows and NULL node_id pending rows remain allowed.
    try db.exec(
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) " ++
            "VALUES ('op_3', 'r_1', 'n_root', 'checkpoint', 'done', 'committed', 123, 1, 3);",
    );
    try db.exec(
        "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, pid, started_at_ms, updated_at_ms) " ++
            "VALUES ('op_4', 'r_1', NULL, 'gc', 'scan', 'pending', 125, 4, 4);",
    );
}
