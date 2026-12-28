//! Low-level C bindings to vendored `vendor/sqlite3/sqlite3.c`, typed
//! parameterized statement / transaction wrappers, schema v4 DDL, and
//! atomic idempotent v3 -> v4 migration helpers.

const std = @import("std");
const liveness = @import("liveness.zig");
const types = @import("types.zig");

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
    MigrationRequiresQuiescent,
    UnsupportedFutureSchema,
    MixedSchemaState,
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
    \\
    \\CREATE VIEW IF NOT EXISTS clone_nodes AS SELECT 1 WHERE 0;
;

/// Legacy schema v1/v3 DDL retained solely to upgrade pre-v3 databases through v3 before v3 -> v4.
const legacy_schema_v1_sql: [:0]const u8 =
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
    \\    node_id    TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE CASCADE,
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
    \\CREATE TABLE IF NOT EXISTS build_slot_leases (
    \\    slot_id            INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    holder_pid         INTEGER NOT NULL,
    \\    pid_start_time_ms  INTEGER NOT NULL,
    \\    holder_pgid        INTEGER NOT NULL DEFAULT 0,
    \\    pgid_start_time_ms INTEGER NOT NULL DEFAULT 0,
    \\    node_id            TEXT REFERENCES clone_nodes(node_id) ON DELETE SET NULL,
    \\    adapter            TEXT NOT NULL,
    \\    jobs_granted       INTEGER NOT NULL CHECK (jobs_granted > 0),
    \\    mem_budget_mb      INTEGER NOT NULL CHECK (mem_budget_mb >= 0),
    \\    acquired_at_ms     INTEGER NOT NULL,
    \\    heartbeat_at_ms    INTEGER NOT NULL,
    \\    command            TEXT NOT NULL DEFAULT '',
    \\    lease_mode         TEXT NOT NULL DEFAULT 'pooled' CHECK (lease_mode IN ('pooled', 'unpooled'))
    \\);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_build_slots_pid
    \\    ON build_slot_leases(holder_pid, pid_start_time_ms);
    \\
    \\CREATE TABLE IF NOT EXISTS op_journal (
    \\    op_id             TEXT PRIMARY KEY,
    \\    repo_id           TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
    \\    node_id           TEXT REFERENCES clone_nodes(node_id) ON DELETE SET NULL,
    \\    op_type           TEXT NOT NULL CHECK (op_type IN ('init', 'create', 'fork', 'checkpoint', 'rollback', 'commit', 'rm', 'gc')),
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
    \\CREATE UNIQUE INDEX IF NOT EXISTS idx_op_journal_node_pending
    \\    ON op_journal(node_id)
    \\    WHERE status = 'pending' AND node_id IS NOT NULL;
;

const legacy_active_slot_index_sql: [:0]const u8 =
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

fn freeOwnedStringList(allocator: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |s| allocator.free(s);
    list.deinit(allocator);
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

    pub fn hasObject(self: *Db, name: []const u8) Error!bool {
        var stmt = try self.prepare("SELECT 1 FROM sqlite_master WHERE name = ? LIMIT 1;");
        defer stmt.deinit();
        try stmt.bindText(1, name);
        return try stmt.step();
    }

    fn tableIsEmpty(self: *Db, comptime table_name: []const u8) Error!bool {
        if (!try self.hasTable(table_name)) return true;
        return (try self.queryInt("SELECT EXISTS(SELECT 1 FROM " ++ table_name ++ ");")) == 0;
    }

    pub fn getUserVersion(self: *Db) Error!i64 {
        return try self.queryInt("PRAGMA user_version;");
    }

    /// Pure host-global resource ledger DDL (`~/.metafs/resources.db`, `PRAGMA user_version = 1`).
    /// ZERO project metadata (`repo_id`, `host_root_path`, `node_id`, `adapter`, `command`).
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
        \\CREATE TABLE IF NOT EXISTS host_resource_allocations (
        \\    pool_name       TEXT NOT NULL,
        \\    item_key        TEXT NOT NULL,
        \\    value_json      TEXT NOT NULL,
        \\    owner_token     TEXT NOT NULL,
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
            return;
        }
        try self.beginImmediate();
        var committed = false;
        defer if (!committed) self.rollback();
        try self.exec(host_resources_schema_sql);
        try self.exec("PRAGMA user_version = 1;");
        try self.commit();
        committed = true;
    }

    pub fn isV3OrOlder(self: *Db) Error!bool {
        const uv = try self.getUserVersion();
        if (uv > 5) return error.UnsupportedFutureSchema;
        if (uv == 5 or uv == 4) return false;
        if (try self.hasTable("workspaces")) return false;
        if (uv > 0) return true;
        if ((try self.hasTable("clone_nodes")) or
            (try self.hasTable("checkpoints")) or
            (try self.hasTable("node_git_refs")))
        {
            return true;
        }
        return (try self.hasTable("repos")) or
            (try self.hasTable("build_slot_leases")) or
            (try self.hasTable("op_journal"));
    }

    /// Verifies that no in-flight operations, live/indeterminate build leases, or
    /// `clone_nodes.state = 'pruning'` rows exist before migrating to schema v4.
    pub fn checkQuiescentForV4Migration(self: *Db) Error!void {
        if (try self.hasTable("op_journal")) {
            const busy = try self.queryInt(
                "SELECT EXISTS(SELECT 1 FROM op_journal WHERE status IN ('pending', 'needs_doctor'));",
            );
            if (busy != 0) return error.MigrationRequiresQuiescent;
        }

        if (try self.hasTable("build_slot_leases")) {
            const has_pgid = try self.hasColumn("PRAGMA table_info(build_slot_leases);", "holder_pgid");
            const has_pgid_start = try self.hasColumn("PRAGMA table_info(build_slot_leases);", "pgid_start_time_ms");
            const pgid_expr: []const u8 = if (has_pgid) "holder_pgid" else "0";
            const pgid_start_expr: []const u8 = if (has_pgid_start) "pgid_start_time_ms" else "0";

            var sql_buf: [256]u8 = undefined;
            const sql = std.fmt.bufPrintZ(
                &sql_buf,
                "SELECT holder_pid, pid_start_time_ms, {s}, {s} FROM build_slot_leases;",
                .{ pgid_expr, pgid_start_expr },
            ) catch return error.PrepareFailed;

            var stmt = try self.prepare(sql);
            defer stmt.deinit();
            while (try stmt.step()) {
                const holder_pid = stmt.columnInt64(0);
                const pid_start_ms = stmt.columnInt64(1);
                const holder_pgid = stmt.columnInt64(2);
                const pgid_start_ms = stmt.columnInt64(3);
                if (liveness.isLeaseRecordAlive(holder_pid, pid_start_ms, holder_pgid, pgid_start_ms)) {
                    return error.MigrationRequiresQuiescent;
                }
            }
        }

        if (try self.hasTable("clone_nodes")) {
            const pruning = try self.queryInt(
                "SELECT EXISTS(SELECT 1 FROM clone_nodes WHERE state = 'pruning');",
            );
            if (pruning != 0) return error.MigrationRequiresQuiescent;
        }
    }

    /// Creates an atomic consistent backup of the database using SQLite `VACUUM INTO ?`.
    pub fn backupDbToFile(self: *Db, path: []const u8) Error!void {
        if (path.len == 0) return error.InvalidInput;
        var stmt = try self.prepare("VACUUM INTO ?;");
        defer stmt.deinit();
        try stmt.bindText(1, path);
        try stmt.execDone();
    }

    /// Collects Git ref migration actions needed BEFORE `migrateV3ToV4InTx`:
    /// (a) `refs/metafs/nodes/<id>/pin-<seq>` -> `refs/metafs/nodes/<id>/branch/<seq>` for active workspaces;
    /// (b) `refs/metafs/pins/migrated-<pruned_id>-ckpt-<seq>` for pruned-node checkpoints referenced by
    ///     a live workspace's `origin_checkpoint_id`;
    /// (c) `pruned_node_ids` whose private `refs/metafs/nodes/<id>/*` can be removed afterwards.
    pub fn collectV3GitMigrationPlan(
        self: *Db,
        allocator: std.mem.Allocator,
    ) Error!types.V3GitMigrationPlan {
        var renames: std.ArrayList(types.V3PinRename) = .empty;
        errdefer {
            for (renames.items) |*item| item.deinit(allocator);
            renames.deinit(allocator);
        }
        var migrated_pins: std.ArrayList(types.V3MigratedPin) = .empty;
        errdefer {
            for (migrated_pins.items) |*item| item.deinit(allocator);
            migrated_pins.deinit(allocator);
        }
        var pruned_ids: std.ArrayList([]u8) = .empty;
        errdefer freeOwnedStringList(allocator, &pruned_ids);

        if (!try self.hasTable("clone_nodes")) {
            return .{
                .pin_renames = try renames.toOwnedSlice(allocator),
                .migrated_pins = try migrated_pins.toOwnedSlice(allocator),
                .pruned_node_ids = try pruned_ids.toOwnedSlice(allocator),
            };
        }

        // (a) Active workspace pin-<seq> -> branch/<seq> renames.
        if (try self.hasTable("node_git_refs")) {
            var stmt = try self.prepare(
                \\SELECT r.node_id, r.ref_name, r.tip_commit_sha
                \\FROM node_git_refs r
                \\JOIN clone_nodes cn ON cn.node_id = r.node_id
                \\WHERE cn.node_kind = 'workspace'
                \\  AND cn.state != 'pruned'
                \\  AND r.ref_name LIKE 'refs/metafs/nodes/%/pin-%'
                \\ORDER BY r.node_id ASC, r.ref_name ASC;
            );
            defer stmt.deinit();
            while (try stmt.step()) {
                try appendPinRenameIfValid(
                    allocator,
                    &renames,
                    stmt.columnText(0),
                    stmt.columnText(1),
                    stmt.columnText(2),
                );
            }
        } else if (try self.hasTable("checkpoints")) {
            var seen_refs: std.StringHashMapUnmanaged(void) = .empty;
            defer {
                var it = seen_refs.keyIterator();
                while (it.next()) |k| allocator.free(k.*);
                seen_refs.deinit(allocator);
            }
            var stmt = try self.prepare(
                \\SELECT c.node_id, c.git_ref, c.git_commit_sha
                \\FROM checkpoints c
                \\JOIN clone_nodes cn ON cn.node_id = c.node_id
                \\WHERE cn.node_kind = 'workspace'
                \\  AND cn.state != 'pruned'
                \\  AND c.git_ref LIKE 'refs/metafs/nodes/%/pin-%'
                \\ORDER BY c.node_id ASC, c.git_ref ASC, c.seq DESC;
            );
            defer stmt.deinit();
            while (try stmt.step()) {
                const ref_name = stmt.columnText(1);
                if (seen_refs.contains(ref_name)) continue;
                const key = try allocator.dupe(u8, ref_name);
                errdefer allocator.free(key);
                try seen_refs.put(allocator, key, {});
                try appendPinRenameIfValid(
                    allocator,
                    &renames,
                    stmt.columnText(0),
                    ref_name,
                    stmt.columnText(2),
                );
            }
        }

        // (b) Pruned-node checkpoints still referenced by live workspace origin_checkpoint_id.
        if (try self.hasTable("checkpoints")) {
            var stmt = try self.prepare(
                \\SELECT DISTINCT c.node_id, c.seq, c.git_commit_sha
                \\FROM checkpoints c
                \\JOIN clone_nodes pruned ON pruned.node_id = c.node_id
                \\WHERE pruned.node_kind = 'workspace'
                \\  AND pruned.state = 'pruned'
                \\  AND c.git_commit_sha != ''
                \\  AND EXISTS (
                \\      SELECT 1 FROM clone_nodes live
                \\      WHERE live.node_kind = 'workspace'
                \\        AND live.state != 'pruned'
                \\        AND live.origin_checkpoint_id = c.checkpoint_id
                \\  )
                \\ORDER BY c.node_id ASC, c.seq ASC;
            );
            defer stmt.deinit();
            while (try stmt.step()) {
                const pruned_raw = stmt.columnText(0);
                const seq = stmt.columnInt64(1);
                const sha_raw = stmt.columnText(2);
                if (pruned_raw.len == 0 or sha_raw.len == 0 or seq < 0) continue;

                const pruned_node_id = try allocator.dupe(u8, pruned_raw);
                errdefer allocator.free(pruned_node_id);
                const pin_name = try std.fmt.allocPrint(allocator, "migrated-{s}-ckpt-{d}", .{ pruned_raw, seq });
                errdefer allocator.free(pin_name);
                const pin_ref_name = try std.fmt.allocPrint(allocator, "refs/metafs/pins/{s}", .{pin_name});
                errdefer allocator.free(pin_ref_name);
                const git_commit_sha = try allocator.dupe(u8, sha_raw);
                errdefer allocator.free(git_commit_sha);

                try migrated_pins.append(allocator, .{
                    .pruned_node_id = pruned_node_id,
                    .seq = seq,
                    .pin_name = pin_name,
                    .pin_ref_name = pin_ref_name,
                    .git_commit_sha = git_commit_sha,
                });
            }
        }

        // (c) All pruned workspace node_ids for post-pin Git ref cleanup.
        {
            var stmt = try self.prepare(
                \\SELECT node_id FROM clone_nodes
                \\WHERE node_kind = 'workspace' AND state = 'pruned'
                \\ORDER BY node_id ASC;
            );
            defer stmt.deinit();
            while (try stmt.step()) {
                const nid = try stmt.columnTextDupe(allocator, 0);
                errdefer allocator.free(nid);
                try pruned_ids.append(allocator, nid);
            }
        }

        return .{
            .pin_renames = try renames.toOwnedSlice(allocator),
            .migrated_pins = try migrated_pins.toOwnedSlice(allocator),
            .pruned_node_ids = try pruned_ids.toOwnedSlice(allocator),
        };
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

    fn upgradeLegacyToV3(self: *Db) Error!void {
        const uv = try self.getUserVersion();
        const has_checkpoints = try self.hasTable("checkpoints");
        const has_legacy_unique = has_checkpoints and (try self.hasUniqueGitRefIndex());
        const has_node_git_refs = try self.hasTable("node_git_refs");
        const has_clone_nodes = try self.hasTable("clone_nodes");
        const has_slot_col = !has_clone_nodes or (try self.hasColumn("PRAGMA table_info(clone_nodes);", "slot"));
        const has_op_journal = try self.hasTable("op_journal");
        const has_op_start_col = !has_op_journal or (try self.hasColumn("PRAGMA table_info(op_journal);", "pid_start_time_ms"));

        if (uv >= 3 and !has_legacy_unique and has_node_git_refs and has_slot_col and has_op_start_col) {
            try self.exec(legacy_schema_v1_sql);
            try self.exec(legacy_active_slot_index_sql);
            return;
        }

        try self.exec("PRAGMA foreign_keys = OFF;");
        defer _ = self.exec("PRAGMA foreign_keys = ON;") catch {};

        try self.beginImmediate();
        var committed = false;
        defer if (!committed) self.rollback();

        try self.exec(legacy_schema_v1_sql);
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

        if (uv < 2 or has_legacy_unique or !has_node_git_refs) {
            if (has_checkpoints and has_legacy_unique) {
                try self.rebuildCheckpointsDropGitRefUniqueSql();
            }
            try self.ensureNodeGitRefsAndBackfill();
        }
        if (!try self.hasColumn("PRAGMA table_info(clone_nodes);", "slot")) {
            try self.exec("ALTER TABLE clone_nodes ADD COLUMN slot INTEGER CHECK (slot IS NULL OR slot >= 0);");
        }
        try self.exec(legacy_active_slot_index_sql);
        try self.exec("PRAGMA user_version = 3;");

        try self.commit();
        committed = true;

        try self.exec("PRAGMA foreign_keys = ON;");
        var fk_stmt = try self.prepare("PRAGMA foreign_key_check;");
        defer fk_stmt.deinit();
        if (try fk_stmt.step()) return error.ConstraintViolation;
    }

    fn healV4SchemaWithWorkspaces(self: *Db) Error!void {
        try self.beginImmediate();
        var committed = false;
        defer if (!committed) self.rollback();

        if (!(try self.tableIsEmpty("clone_nodes")) or
            !(try self.tableIsEmpty("checkpoints")) or
            !(try self.tableIsEmpty("node_git_refs")))
        {
            return error.MixedSchemaState;
        }

        if (try self.hasTable("node_git_refs")) try self.exec("DROP TABLE node_git_refs;");
        if (try self.hasTable("checkpoints")) try self.exec("DROP TABLE checkpoints;");
        if (try self.hasTable("clone_nodes")) try self.exec("DROP TABLE clone_nodes;");

        try self.exec(schema_v2_sql);
        try self.exec("PRAGMA user_version = 4;");

        {
            var fk_stmt = try self.prepare("PRAGMA foreign_key_check;");
            defer fk_stmt.deinit();
            if (try fk_stmt.step()) return error.ConstraintViolation;
        }

        try self.commit();
        committed = true;
    }

    /// Atomically migrates a quiescent v0/v1/v2/v3 database to schema v4 in a single transaction.
    /// Idempotent when `PRAGMA user_version == 4`. Rejects `user_version > 4` with
    /// `error.UnsupportedFutureSchema`, and routes `user_version < 4` databases containing
    /// `workspaces` through `healV4SchemaWithWorkspaces()` (returning `error.MixedSchemaState`
    /// if any legacy table holds rows).
    pub fn migrateV3ToV4InTx(self: *Db) Error!void {
        const uv = try self.getUserVersion();
        if (uv > 4) return error.UnsupportedFutureSchema;
        if (uv == 4) return;
        if (try self.hasTable("workspaces")) {
            try self.healV4SchemaWithWorkspaces();
            return;
        }
        try self.checkQuiescentForV4Migration();

        if ((try self.getUserVersion()) < 3) {
            try self.upgradeLegacyToV3();
        }

        try self.exec("PRAGMA foreign_keys = OFF;");
        defer _ = self.exec("PRAGMA foreign_keys = ON;") catch {};

        try self.beginImmediate();
        var committed = false;
        defer if (!committed) self.rollback();

        // Create v4 target tables (suffix `_v4` for tables replaced in-place).
        try self.exec(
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
            \\CREATE TABLE workspaces (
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
            \\    created_at_ms         INTEGER NOT NULL,
            \\    updated_at_ms         INTEGER NOT NULL,
            \\    metadata_json         TEXT NOT NULL DEFAULT '{}'
            \\);
            \\
            \\CREATE TABLE snapshot_cache (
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
            \\CREATE TABLE node_policy_map_v4 (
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
            \\CREATE TABLE node_seed_entries_v4 (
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
            \\CREATE TABLE build_slot_leases_v4 (
            \\    slot_id            INTEGER PRIMARY KEY AUTOINCREMENT,
            \\    holder_pid         INTEGER NOT NULL,
            \\    pid_start_time_ms  INTEGER NOT NULL,
            \\    holder_pgid        INTEGER NOT NULL DEFAULT 0,
            \\    pgid_start_time_ms INTEGER NOT NULL DEFAULT 0,
            \\    node_id            TEXT,
            \\    adapter            TEXT NOT NULL,
            \\    jobs_granted       INTEGER NOT NULL CHECK (jobs_granted > 0),
            \\    mem_budget_mb      INTEGER NOT NULL CHECK (mem_budget_mb >= 0),
            \\    acquired_at_ms     INTEGER NOT NULL,
            \\    heartbeat_at_ms    INTEGER NOT NULL,
            \\    command            TEXT NOT NULL DEFAULT '',
            \\    lease_mode         TEXT NOT NULL DEFAULT 'pooled' CHECK (lease_mode IN ('pooled', 'unpooled'))
            \\);
            \\
            \\CREATE TABLE op_journal_v4 (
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
            \\CREATE TABLE deleted_workspaces (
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
        );

        // Migrate pruned workspace tombstones -> deleted_workspaces.
        if (try self.hasTable("clone_nodes")) {
            try self.exec(
                \\INSERT INTO deleted_workspaces (
                \\    node_id, repo_id, name, origin_commit_sha, origin_kind,
                \\    origin_source_node_id, origin_source_name, base_commit_sha,
                \\    last_cursor_commit_sha, last_export_ref, last_export_sha,
                \\    born_dirty, discarded_unexported, slot_released,
                \\    created_at_ms, deleted_at_ms, deleted_by_op_id
                \\)
                \\SELECT
                \\    cn.node_id,
                \\    cn.repo_id,
                \\    cn.name,
                \\    COALESCE(
                \\        (SELECT c.git_commit_sha FROM checkpoints c WHERE c.checkpoint_id = cn.origin_checkpoint_id),
                \\        cn.host_head_sha,
                \\        cn.base_commit_sha
                \\    ),
                \\    CASE WHEN parent.node_kind = 'host_root' OR cn.parent_node_id IS NULL THEN 'host' ELSE 'workspace' END,
                \\    CASE WHEN parent.node_kind = 'workspace' THEN cn.parent_node_id ELSE NULL END,
                \\    CASE WHEN parent.node_kind = 'workspace' THEN parent.name ELSE 'host' END,
                \\    COALESCE(cn.base_commit_sha, ''),
                \\    COALESCE(
                \\        (SELECT c.git_commit_sha FROM checkpoints c WHERE c.checkpoint_id = cn.active_checkpoint_id),
                \\        cn.base_commit_sha
                \\    ),
                \\    cn.last_export_ref,
                \\    cn.last_export_sha,
                \\    CASE WHEN json_valid(cn.metadata_json) AND json_extract(cn.metadata_json, '$.born_dirty') = 1 THEN 1 ELSE 0 END,
                \\    0,
                \\    cn.slot,
                \\    cn.created_at_ms,
                \\    COALESCE(cn.pruned_at_ms, cn.updated_at_ms),
                \\    NULL
                \\FROM clone_nodes cn
                \\LEFT JOIN clone_nodes parent ON parent.node_id = cn.parent_node_id
                \\WHERE cn.node_kind = 'workspace' AND cn.state = 'pruned';
                \\
                \\INSERT INTO workspaces (
                \\    node_id, repo_id, name, state, backend_used, work_path,
                \\    ephemeral_root_path, index_path, base_commit_sha, cursor_commit_sha,
                \\    public_base_sha, next_seq, origin_commit_sha, origin_kind,
                \\    origin_source_node_id, origin_source_name, born_dirty, host_dirty_state,
                \\    last_export_ref, last_export_sha, last_export_tree_sha,
                \\    build_generation, slot, created_at_ms, updated_at_ms, metadata_json
                \\)
                \\SELECT
                \\    cn.node_id,
                \\    cn.repo_id,
                \\    cn.name,
                \\    cn.state,
                \\    cn.backend_used,
                \\    cn.work_path,
                \\    cn.ephemeral_root_path,
                \\    COALESCE(cn.index_path, ''),
                \\    COALESCE(cn.base_commit_sha, ''),
                \\    COALESCE(
                \\        (SELECT c.git_commit_sha FROM checkpoints c WHERE c.checkpoint_id = cn.active_checkpoint_id),
                \\        cn.base_commit_sha,
                \\        ''
                \\    ),
                \\    cn.public_base_sha,
                \\    COALESCE(
                \\        (SELECT MAX(c.seq) + 1 FROM checkpoints c WHERE c.node_id = cn.node_id),
                \\        1
                \\    ),
                \\    COALESCE(
                \\        (SELECT c.git_commit_sha FROM checkpoints c WHERE c.checkpoint_id = cn.origin_checkpoint_id),
                \\        cn.host_head_sha,
                \\        cn.base_commit_sha
                \\    ),
                \\    CASE WHEN parent.node_kind = 'host_root' OR cn.parent_node_id IS NULL THEN 'host' ELSE 'workspace' END,
                \\    CASE WHEN parent.node_kind = 'workspace' THEN cn.parent_node_id ELSE NULL END,
                \\    CASE WHEN parent.node_kind = 'workspace' THEN parent.name ELSE 'host' END,
                \\    CASE WHEN json_valid(cn.metadata_json) AND json_extract(cn.metadata_json, '$.born_dirty') = 1 THEN 1 ELSE 0 END,
                \\    cn.host_dirty_state,
                \\    cn.last_export_ref,
                \\    cn.last_export_sha,
                \\    cn.last_export_tree_sha,
                \\    cn.build_generation,
                \\    cn.slot,
                \\    cn.created_at_ms,
                \\    cn.updated_at_ms,
                \\    cn.metadata_json
                \\FROM clone_nodes cn
                \\LEFT JOIN clone_nodes parent ON parent.node_id = cn.parent_node_id
                \\WHERE cn.node_kind = 'workspace' AND cn.state != 'pruned';
            );
        }

        // Migrate checkpoints -> snapshot_cache (active workspaces only; 'checkpoint' -> 'snap').
        if (try self.hasTable("checkpoints")) {
            try self.exec(
                \\INSERT INTO snapshot_cache (
                \\    node_id, seq, git_commit_sha, kind, parent_commit_sha,
                \\    message, files_changed, born_dirty, created_at_ms
                \\)
                \\SELECT
                \\    c.node_id,
                \\    c.seq,
                \\    c.git_commit_sha,
                \\    CASE WHEN c.kind = 'base' THEN 'base' ELSE 'snap' END,
                \\    (SELECT p.git_commit_sha FROM checkpoints p WHERE p.checkpoint_id = c.parent_checkpoint_id),
                \\    c.message,
                \\    c.files_changed,
                \\    0,
                \\    c.created_at_ms
                \\FROM checkpoints c
                \\JOIN workspaces w ON w.node_id = c.node_id
                \\WHERE c.kind IN ('base', 'checkpoint');
            );
        }

        // Migrate node_policy_map & node_seed_entries for active workspaces only.
        if (try self.hasTable("node_policy_map")) {
            try self.exec(
                \\INSERT INTO node_policy_map_v4 (
                \\    node_id, rel_path, entry_kind, policy, placement, seed_mode, source_rule, bytes_hint
                \\)
                \\SELECT
                \\    m.node_id, m.rel_path, m.entry_kind, m.policy, m.placement, m.seed_mode, m.source_rule, m.bytes_hint
                \\FROM node_policy_map m
                \\JOIN workspaces w ON w.node_id = m.node_id;
            );
        }

        if (try self.hasTable("node_seed_entries")) {
            try self.exec(
                \\INSERT INTO node_seed_entries_v4 (
                \\    node_id, rel_path, origin, entry_kind, size_bytes, mtime_ns, mode, sha256
                \\)
                \\SELECT
                \\    s.node_id, s.rel_path, s.origin, s.entry_kind, s.size_bytes, s.mtime_ns, s.mode, s.sha256
                \\FROM node_seed_entries s
                \\JOIN workspaces w ON w.node_id = s.node_id;
            );
        }

        // Preserve build_slot_leases & op_journal audit rows (neither carries a node_id FK in v4).
        if (try self.hasTable("build_slot_leases")) {
            try self.exec(
                \\INSERT INTO build_slot_leases_v4 (
                \\    slot_id, holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms,
                \\    node_id, adapter, jobs_granted, mem_budget_mb, acquired_at_ms,
                \\    heartbeat_at_ms, command, lease_mode
                \\)
                \\SELECT
                \\    slot_id, holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms,
                \\    node_id, adapter, jobs_granted, mem_budget_mb, acquired_at_ms,
                \\    heartbeat_at_ms, command, lease_mode
                \\FROM build_slot_leases;
            );
        }

        if (try self.hasTable("op_journal")) {
            try self.exec(
                \\INSERT INTO op_journal_v4 (
                \\    op_id, repo_id, node_id, op_type, step, status, payload_json,
                \\    pid, pid_start_time_ms, started_at_ms, updated_at_ms, error_message
                \\)
                \\SELECT
                \\    op_id,
                \\    repo_id,
                \\    node_id,
                \\    CASE op_type
                \\        WHEN 'checkpoint' THEN 'snap'
                \\        WHEN 'rollback' THEN 'restore'
                \\        WHEN 'commit' THEN 'export'
                \\        WHEN 'fork' THEN 'create'
                \\        ELSE op_type
                \\    END,
                \\    step,
                \\    status,
                \\    payload_json,
                \\    pid,
                \\    pid_start_time_ms,
                \\    started_at_ms,
                \\    updated_at_ms,
                \\    error_message
                \\FROM op_journal;
            );
        }

        // Drop old tables (including `node_git_refs`, `checkpoints`, `clone_nodes`, and all `host_root` fake rows).
        try self.exec(
            \\DROP TABLE IF EXISTS node_git_refs;
            \\DROP TABLE IF EXISTS node_policy_map;
            \\DROP TABLE IF EXISTS node_seed_entries;
            \\DROP TABLE IF EXISTS build_slot_leases;
            \\DROP TABLE IF EXISTS op_journal;
            \\DROP TABLE IF EXISTS checkpoints;
            \\DROP TABLE IF EXISTS clone_nodes;
            \\
            \\ALTER TABLE node_policy_map_v4 RENAME TO node_policy_map;
            \\ALTER TABLE node_seed_entries_v4 RENAME TO node_seed_entries;
            \\ALTER TABLE build_slot_leases_v4 RENAME TO build_slot_leases;
            \\ALTER TABLE op_journal_v4 RENAME TO op_journal;
            \\
            \\CREATE UNIQUE INDEX idx_workspaces_repo_name
            \\    ON workspaces(repo_id, name);
            \\CREATE UNIQUE INDEX idx_workspaces_repo_slot
            \\    ON workspaces(repo_id, slot)
            \\    WHERE slot IS NOT NULL;
            \\CREATE INDEX idx_workspaces_repo_state
            \\    ON workspaces(repo_id, state);
            \\CREATE INDEX idx_snapshot_cache_sha
            \\    ON snapshot_cache(node_id, git_commit_sha);
            \\CREATE INDEX idx_build_slots_pid
            \\    ON build_slot_leases(holder_pid, pid_start_time_ms);
            \\CREATE INDEX idx_build_slots_node
            \\    ON build_slot_leases(node_id)
            \\    WHERE node_id IS NOT NULL;
            \\CREATE INDEX idx_op_journal_status
            \\    ON op_journal(status, updated_at_ms);
            \\CREATE INDEX idx_op_journal_node
            \\    ON op_journal(node_id, started_at_ms DESC)
            \\    WHERE node_id IS NOT NULL;
            \\CREATE UNIQUE INDEX idx_op_journal_node_pending
            \\    ON op_journal(node_id)
            \\    WHERE status = 'pending' AND node_id IS NOT NULL;
            \\CREATE INDEX idx_deleted_workspaces_repo_name
            \\    ON deleted_workspaces(repo_id, name, deleted_at_ms DESC);
            \\
            \\CREATE VIEW IF NOT EXISTS clone_nodes AS SELECT 1 WHERE 0;
            \\
            \\PRAGMA user_version = 4;
        );

        // Verify FK integrity BEFORE committing so violations roll back cleanly
        // (SQLite evaluates `PRAGMA foreign_key_check` even with `foreign_keys = OFF`).
        {
            var fk_stmt = try self.prepare("PRAGMA foreign_key_check;");
            defer fk_stmt.deinit();
            if (try fk_stmt.step()) return error.ConstraintViolation;
        }

        try self.commit();
        committed = true;

        try self.exec("PRAGMA foreign_keys = ON;");
    }

    pub fn migrateV4ToV5InTx(self: *Db) Error!void {
        const has_token = try self.hasColumn("PRAGMA table_info(workspaces);", "host_alloc_token");
        const has_slots_json = try self.hasColumn("PRAGMA table_info(workspaces);", "slot_values_json");
        const has_legacy_lease_node = (try self.hasTable("build_slot_leases")) and
            (try self.hasColumn("PRAGMA table_info(build_slot_leases);", "node_id"));

        try self.beginImmediate();
        var committed = false;
        defer if (!committed) self.rollback();

        if (!has_token) {
            try self.exec("ALTER TABLE workspaces ADD COLUMN host_alloc_token TEXT;");
        }
        if (!has_slots_json) {
            try self.exec("ALTER TABLE workspaces ADD COLUMN slot_values_json TEXT NOT NULL DEFAULT '{}';");
        }
        try self.exec(
            \\CREATE TABLE IF NOT EXISTS project_slot_allocations (
            \\    pool_name       TEXT NOT NULL,
            \\    item_key        TEXT NOT NULL,
            \\    value_json      TEXT NOT NULL,
            \\    node_id         TEXT NOT NULL,
            \\    allocated_at_ms INTEGER NOT NULL,
            \\    PRIMARY KEY (pool_name, item_key)
            \\);
            \\CREATE INDEX IF NOT EXISTS idx_proj_slot_alloc_node
            \\    ON project_slot_allocations(node_id);
            \\CREATE TABLE IF NOT EXISTS host_resource_allocations (
            \\    pool_name       TEXT NOT NULL,
            \\    item_key        TEXT NOT NULL,
            \\    value_json      TEXT NOT NULL,
            \\    owner_token     TEXT NOT NULL,
            \\    allocated_at_ms INTEGER NOT NULL,
            \\    PRIMARY KEY (pool_name, item_key)
            \\);
            \\CREATE INDEX IF NOT EXISTS idx_host_res_owner
            \\    ON host_resource_allocations(owner_token);
            \\CREATE TABLE IF NOT EXISTS global_config (
            \\    key        TEXT PRIMARY KEY,
            \\    value_json TEXT NOT NULL
            \\);
        );
        if (has_legacy_lease_node) {
            try self.exec(
                \\CREATE TABLE build_slot_leases_v5 (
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
                \\INSERT INTO build_slot_leases_v5 (
                \\    slot_id, owner_token, holder_pid, pid_start_time_ms, holder_pgid,
                \\    pgid_start_time_ms, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode
                \\)
                \\SELECT
                \\    slot_id, node_id, holder_pid, pid_start_time_ms, holder_pgid,
                \\    pgid_start_time_ms, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode
                \\FROM build_slot_leases;
                \\DROP TABLE build_slot_leases;
                \\ALTER TABLE build_slot_leases_v5 RENAME TO build_slot_leases;
                \\CREATE INDEX IF NOT EXISTS idx_build_slots_pid
                \\    ON build_slot_leases(holder_pid, pid_start_time_ms);
                \\CREATE INDEX IF NOT EXISTS idx_build_slots_owner
                \\    ON build_slot_leases(owner_token)
                \\    WHERE owner_token IS NOT NULL;
            );
        }
        try self.exec("CREATE VIEW IF NOT EXISTS clone_nodes AS SELECT 1 WHERE 0;");
        try self.exec("PRAGMA user_version = 5;");

        {
            var fk_stmt = try self.prepare("PRAGMA foreign_key_check;");
            defer fk_stmt.deinit();
            if (try fk_stmt.step()) return error.ConstraintViolation;
        }

        try self.commit();
        committed = true;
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
            if (!try self.hasObject("clone_nodes")) {
                try self.exec("CREATE VIEW IF NOT EXISTS clone_nodes AS SELECT 1 WHERE 0;");
            }
            return;
        }
        if (uv == 4 and (try self.hasTable("workspaces"))) {
            try self.migrateV4ToV5InTx();
            return;
        }
        if (uv == 5) {
            try self.exec(schema_v2_sql);
            return;
        }
        if (try self.hasTable("workspaces")) {
            try self.healV4SchemaWithWorkspaces();
            try self.migrateV4ToV5InTx();
            return;
        }
        if (try self.isV3OrOlder()) {
            try self.migrateV3ToV4InTx();
            try self.migrateV4ToV5InTx();
            return;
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

fn isAsciiDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return false;
    }
    return true;
}

fn appendPinRenameIfValid(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(types.V3PinRename),
    node_id_raw: []const u8,
    ref_name_raw: []const u8,
    tip_sha_raw: []const u8,
) Error!void {
    const marker = "/pin-";
    const idx = std.mem.lastIndexOf(u8, ref_name_raw, marker) orelse return;
    const seq_str = ref_name_raw[idx + marker.len ..];
    if (!isAsciiDigits(seq_str)) return;
    const prefix = ref_name_raw[0..idx];

    const node_id = try allocator.dupe(u8, node_id_raw);
    errdefer allocator.free(node_id);
    const old_ref_name = try allocator.dupe(u8, ref_name_raw);
    errdefer allocator.free(old_ref_name);
    const new_ref_name = try std.fmt.allocPrint(allocator, "{s}/branch/{s}", .{ prefix, seq_str });
    errdefer allocator.free(new_ref_name);
    const tip_commit_sha = try allocator.dupe(u8, tip_sha_raw);
    errdefer allocator.free(tip_commit_sha);

    try out.append(allocator, .{
        .node_id = node_id,
        .old_ref_name = old_ref_name,
        .new_ref_name = new_ref_name,
        .tip_commit_sha = tip_commit_sha,
    });
}
