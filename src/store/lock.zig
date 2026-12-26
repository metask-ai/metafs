//! Per-node OS `flock(LOCK_EX)` mutual exclusion, `op_journal` persistence, and
//! `build_slot_leases` active-lease checks (F5).

const std = @import("std");
const sqlite = @import("sqlite.zig");
const layout = @import("layout.zig");
const types = @import("types.zig");

pub const Error = sqlite.Error;
pub const Db = sqlite.Db;

/// Advisory exclusive file lock backed by POSIX `flock(LOCK_EX)` via `std.Io.File`.
/// Contends across both separate processes and separate open handles in one process.
pub const NodeLock = struct {
    file: std.Io.File,
    io: std.Io,
    locked: bool,

    fn openLockFile(io: std.Io, locks_dir: []const u8, node_id: []const u8) Error!std.Io.File {
        try layout.validateIdSegment(node_id);

        // Build paths using a stack/heap scratch allocator via page_allocator? No, use a fixed
        // buffer when it fits (covers almost all paths without heap allocation) and fall back
        // cleanly to heap via std.heap.c_allocator if longer.
        var nodes_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var file_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const nodes_dir = std.fmt.bufPrint(&nodes_buf, "{s}/nodes", .{locks_dir}) catch return error.InvalidInput;
        const lock_path = std.fmt.bufPrint(&file_buf, "{s}/nodes/{s}.lock", .{ locks_dir, node_id }) catch return error.InvalidInput;

        std.Io.Dir.cwd().createDirPath(io, nodes_dir) catch return error.IoFailed;
        return std.Io.Dir.cwd().createFile(io, lock_path, .{
            .truncate = false,
            .read = true,
        }) catch return error.IoFailed;
    }

    pub fn acquire(io: std.Io, locks_dir: []const u8, node_id: []const u8) Error!NodeLock {
        const file = try openLockFile(io, locks_dir, node_id);
        errdefer file.close(io);
        file.lock(io, .exclusive) catch return error.LockFailed;
        return .{ .file = file, .io = io, .locked = true };
    }

    /// Non-blocking exclusive lock attempt; returns `null` if another holder owns the lock.
    pub fn tryAcquire(io: std.Io, locks_dir: []const u8, node_id: []const u8) Error!?NodeLock {
        const file = try openLockFile(io, locks_dir, node_id);
        errdefer file.close(io);
        const got = file.tryLock(io, .exclusive) catch return error.LockFailed;
        if (!got) {
            file.close(io);
            return null;
        }
        return .{ .file = file, .io = io, .locked = true };
    }

    pub fn release(self: *NodeLock) void {
        if (!self.locked) return;
        self.file.unlock(self.io);
        self.file.close(self.io);
        self.locked = false;
    }
};

const op_select_cols =
    "op_id, repo_id, node_id, op_type, step, status, payload_json, " ++
    "pid, started_at_ms, updated_at_ms, error_message";

fn readOpRow(allocator: std.mem.Allocator, stmt: *const sqlite.Stmt) Error!types.OpJournalRecord {
    const op_id = try stmt.columnTextDupe(allocator, 0);
    errdefer allocator.free(op_id);
    const repo_id = try stmt.columnTextDupe(allocator, 1);
    errdefer allocator.free(repo_id);
    const node_id = try stmt.columnOptTextDupe(allocator, 2);
    errdefer if (node_id) |s| allocator.free(s);
    const op_type = try types.OpType.fromDbName(stmt.columnText(3));
    const step = try stmt.columnTextDupe(allocator, 4);
    errdefer allocator.free(step);
    const status = try types.OpStatus.fromDbName(stmt.columnText(5));
    const payload_json = try stmt.columnTextDupe(allocator, 6);
    errdefer allocator.free(payload_json);
    const error_message = try stmt.columnOptTextDupe(allocator, 10);
    errdefer if (error_message) |s| allocator.free(s);

    return .{
        .op_id = op_id,
        .repo_id = repo_id,
        .node_id = node_id,
        .op_type = op_type,
        .step = step,
        .status = status,
        .payload_json = payload_json,
        .pid = stmt.columnInt64(7),
        .started_at_ms = stmt.columnInt64(8),
        .updated_at_ms = stmt.columnInt64(9),
        .error_message = error_message,
    };
}

/// Inserts a `pending` row into `op_journal`. Enforces `idx_op_journal_node_pending`,
/// returning `error.PendingOpExists` if another pending op already holds `node_id_opt`.
pub fn beginOp(
    db: *Db,
    op_id: []const u8,
    repo_id: []const u8,
    node_id_opt: ?[]const u8,
    op_type: types.OpType,
    step: []const u8,
    payload_json: []const u8,
    pid: i64,
    now_ms: i64,
) Error!void {
    if (op_id.len == 0 or repo_id.len == 0 or step.len == 0) return error.InvalidInput;
    var stmt = try db.prepare(
        \\INSERT INTO op_journal (
        \\    op_id, repo_id, node_id, op_type, step, status, payload_json,
        \\    pid, started_at_ms, updated_at_ms, error_message
        \\) VALUES (?, ?, ?, ?, ?, 'pending', ?, ?, ?, ?, NULL);
    );
    defer stmt.deinit();

    try stmt.bindText(1, op_id);
    try stmt.bindText(2, repo_id);
    try stmt.bindOptText(3, node_id_opt);
    try stmt.bindText(4, op_type.dbName());
    try stmt.bindText(5, step);
    try stmt.bindText(6, payload_json);
    try stmt.bindInt64(7, pid);
    try stmt.bindInt64(8, now_ms);
    try stmt.bindInt64(9, now_ms);
    stmt.execDone() catch |err| {
        if (err == error.ConstraintViolation and db.extendedErrCode() == sqlite.SQLITE_CONSTRAINT_UNIQUE) {
            return error.PendingOpExists;
        }
        return err;
    };
}

pub fn updateOpStep(
    db: *Db,
    op_id: []const u8,
    step: []const u8,
    payload_json_opt: ?[]const u8,
    now_ms: i64,
) Error!void {
    if (op_id.len == 0 or step.len == 0) return error.InvalidInput;
    if (payload_json_opt) |payload_json| {
        var stmt = try db.prepare(
            \\UPDATE op_journal
            \\SET step = ?, payload_json = ?, updated_at_ms = ?
            \\WHERE op_id = ?;
        );
        defer stmt.deinit();
        try stmt.bindText(1, step);
        try stmt.bindText(2, payload_json);
        try stmt.bindInt64(3, now_ms);
        try stmt.bindText(4, op_id);
        try stmt.execDone();
    } else {
        var stmt = try db.prepare(
            \\UPDATE op_journal
            \\SET step = ?, updated_at_ms = ?
            \\WHERE op_id = ?;
        );
        defer stmt.deinit();
        try stmt.bindText(1, step);
        try stmt.bindInt64(2, now_ms);
        try stmt.bindText(3, op_id);
        try stmt.execDone();
    }
    if (db.changes() != 1) return error.NotFound;
}

pub fn finishOp(
    db: *Db,
    op_id: []const u8,
    status: types.OpStatus,
    err_msg_opt: ?[]const u8,
    now_ms: i64,
) Error!void {
    if (op_id.len == 0 or status == .pending) return error.InvalidInput;
    var stmt = try db.prepare(
        \\UPDATE op_journal
        \\SET status = ?, error_message = ?, updated_at_ms = ?
        \\WHERE op_id = ?;
    );
    defer stmt.deinit();

    try stmt.bindText(1, status.dbName());
    try stmt.bindOptText(2, err_msg_opt);
    try stmt.bindInt64(3, now_ms);
    try stmt.bindText(4, op_id);
    try stmt.execDone();

    if (db.changes() != 1) return error.NotFound;
}

fn queryOps(
    allocator: std.mem.Allocator,
    db: *Db,
    sql_all: [:0]const u8,
    sql_by_repo: [:0]const u8,
    repo_id_opt: ?[]const u8,
) Error![]types.OpJournalRecord {
    var stmt = try db.prepare(if (repo_id_opt != null) sql_by_repo else sql_all);
    defer stmt.deinit();
    if (repo_id_opt) |repo_id| try stmt.bindText(1, repo_id);

    var out: std.ArrayList(types.OpJournalRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        var rec = try readOpRow(allocator, &stmt);
        errdefer rec.deinit(allocator);
        try out.append(allocator, rec);
    }
    return try out.toOwnedSlice(allocator);
}

pub fn listPendingOps(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id_opt: ?[]const u8,
) Error![]types.OpJournalRecord {
    return queryOps(
        allocator,
        db,
        "SELECT " ++ op_select_cols ++ " FROM op_journal WHERE status = 'pending' ORDER BY started_at_ms ASC;",
        "SELECT " ++ op_select_cols ++ " FROM op_journal WHERE status = 'pending' AND repo_id = ? ORDER BY started_at_ms ASC;",
        repo_id_opt,
    );
}

pub fn listRecoverableOps(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id_opt: ?[]const u8,
) Error![]types.OpJournalRecord {
    return queryOps(
        allocator,
        db,
        "SELECT " ++ op_select_cols ++ " FROM op_journal WHERE status IN ('pending', 'needs_doctor') ORDER BY started_at_ms ASC;",
        "SELECT " ++ op_select_cols ++ " FROM op_journal WHERE status IN ('pending', 'needs_doctor') AND repo_id = ? ORDER BY started_at_ms ASC;",
        repo_id_opt,
    );
}

/// Returns `true` if `build_slot_leases` holds any active lease referencing `node_id`.
/// `metafs rm` and `metafs rollback` must refuse nodes with active leases.
pub fn hasActiveBuildLeases(db: *Db, node_id: []const u8) Error!bool {
    var stmt = try db.prepare("SELECT EXISTS(SELECT 1 FROM build_slot_leases WHERE node_id = ?);");
    defer stmt.deinit();
    try stmt.bindText(1, node_id);
    if (!try stmt.step()) return error.StepFailed;
    return stmt.columnInt64(0) != 0;
}
