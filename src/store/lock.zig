//! Per-node OS `flock(LOCK_EX)` mutual exclusion, `op_journal` persistence, and
//! `build_slot_leases` active-lease checks (schema v4).

const std = @import("std");
const core = @import("core");
const sqlite = @import("sqlite.zig");
const layout = @import("layout.zig");
const types = @import("types.zig");
const liveness = @import("liveness.zig");

pub const Error = sqlite.Error;
pub const Db = sqlite.Db;

pub const start_time_tolerance_ms = liveness.start_time_tolerance_ms;
pub const LeaseAliveStatus = liveness.LeaseAliveStatus;
pub const currentPid = liveness.currentPid;
pub const isPidAlive = liveness.isPidAlive;
pub const isProcessGroupAlive = liveness.isProcessGroupAlive;
pub const getProcessStartTimeMs = liveness.getProcessStartTimeMs;
pub const startTimeMatches = liveness.startTimeMatches;
pub const isProcessAlive = liveness.isProcessAlive;
pub const isHolderPgidAlive = liveness.isHolderPgidAlive;
pub const classifyLeaseLiveness = liveness.classifyLeaseLiveness;
pub const isLeaseRecordAlive = liveness.isLeaseRecordAlive;
pub const isLeaseHolderAlive = liveness.isLeaseHolderAlive;
pub const isOpHolderAlive = liveness.isOpHolderAlive;

pub const NodeOpStatus = enum {
    clear,
    live_pending,
    dead_pending,
    needs_doctor,
};

/// Advisory exclusive file lock backed by POSIX `flock(LOCK_EX)` via `std.Io.File`.
/// Contends across both separate processes and separate open handles in one process.
pub const NodeLock = struct {
    file: std.Io.File,
    io: std.Io,
    locked: bool,

    fn openLockFile(io: std.Io, locks_dir: []const u8, node_id: []const u8) Error!std.Io.File {
        try layout.validateIdSegment(node_id);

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

    pub fn acquireShared(io: std.Io, locks_dir: []const u8, node_id: []const u8) Error!NodeLock {
        const file = try openLockFile(io, locks_dir, node_id);
        errdefer file.close(io);
        file.lock(io, .shared) catch return error.LockFailed;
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

    pub const ExistingLockProbe = union(enum) {
        /// Lockfile does not exist on disk (no process can hold an active flock on it,
        /// because MetaFS never unlinks per-node lockfiles).
        missing_unlocked,
        /// Lockfile exists and another open file description currently holds an exclusive flock.
        contended,
        /// Lockfile existed on disk and we acquired its exclusive flock without creating dirs/files.
        acquired: NodeLock,
    };

    /// Probes/acquires an existing `<locks_dir>/nodes/<node_id>.lock` WITHOUT creating
    /// directories or lockfiles on disk (safe for `--dry-run` and read-only `doctor`).
    pub fn tryAcquireExisting(io: std.Io, locks_dir: []const u8, node_id: []const u8) Error!ExistingLockProbe {
        try layout.validateIdSegment(node_id);
        var file_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const lock_path = std.fmt.bufPrint(&file_buf, "{s}/nodes/{s}.lock", .{ locks_dir, node_id }) catch return error.InvalidInput;
        const file = std.Io.Dir.cwd().openFile(io, lock_path, .{ .mode = .read_only }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return .missing_unlocked,
            else => return error.IoFailed,
        };
        errdefer file.close(io);
        const got = file.tryLock(io, .exclusive) catch return error.LockFailed;
        if (!got) {
            file.close(io);
            return .contended;
        }
        return .{ .acquired = .{ .file = file, .io = io, .locked = true } };
    }

    /// Pure read-only check returning `true` iff `<locks_dir>/nodes/<node_id>.lock` exists
    /// and is currently held by another open file description (zero disk writes).
    pub fn isLockedByAnotherReadOnly(io: std.Io, locks_dir: []const u8, node_id: []const u8) bool {
        return switch (tryAcquireExisting(io, locks_dir, node_id) catch return false) {
            .missing_unlocked => false,
            .contended => true,
            .acquired => |lock_val| blk: {
                var l = lock_val;
                l.release();
                break :blk false;
            },
        };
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
    "pid, pid_start_time_ms, started_at_ms, updated_at_ms, error_message";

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
    const error_message = try stmt.columnOptTextDupe(allocator, 11);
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
        .pid_start_time_ms = stmt.columnInt64(8),
        .started_at_ms = stmt.columnInt64(9),
        .updated_at_ms = stmt.columnInt64(10),
        .error_message = error_message,
    };
}

pub const dead_holder_error_message: []const u8 = "holder pid died before completion";

/// Returns the active `pending` `op_journal` row for `node_id`, if any.
pub fn getPendingOpForNode(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
) Error!?types.OpJournalRecord {
    if (node_id.len == 0) return error.InvalidInput;
    var stmt = try db.prepare(
        "SELECT " ++ op_select_cols ++
            " FROM op_journal WHERE node_id = ? AND status = 'pending' LIMIT 1;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, node_id);
    if (!try stmt.step()) return null;
    return try readOpRow(allocator, &stmt);
}

/// Updates an `op_journal` row's status, optional error message, and timestamp.
/// Unlike `finishOp`, this also supports recovery/reconciliation transitions to any `OpStatus`.
pub fn markOpStatus(
    db: *Db,
    op_id: []const u8,
    status: types.OpStatus,
    error_message_opt: ?[]const u8,
    now_ms: i64,
) Error!void {
    if (op_id.len == 0) return error.InvalidInput;
    const cur_status = blk: {
        var sel = try db.prepare("SELECT status FROM op_journal WHERE op_id = ? LIMIT 1;");
        defer sel.deinit();
        try sel.bindText(1, op_id);
        if (!try sel.step()) return error.NotFound;
        break :blk try types.OpStatus.fromDbName(sel.columnText(0));
    };
    if (!cur_status.canTransitionTo(status)) return error.InvalidStateTransition;

    var stmt = try db.prepare(
        \\UPDATE op_journal
        \\SET status = ?, error_message = ?, updated_at_ms = ?
        \\WHERE op_id = ? AND status = ?;
    );
    defer stmt.deinit();

    try stmt.bindText(1, status.dbName());
    try stmt.bindOptText(2, error_message_opt);
    try stmt.bindInt64(3, now_ms);
    try stmt.bindText(4, op_id);
    try stmt.bindText(5, cur_status.dbName());
    stmt.execDone() catch |err| {
        if (err == error.ConstraintViolation and db.extendedErrCode() == sqlite.SQLITE_CONSTRAINT_UNIQUE) {
            return error.PendingOpExists;
        }
        return err;
    };

    if (db.changes() != 1) return error.StateConflict;
}

/// Inspects any `pending` `op_journal` row holding `node_id`. If
/// `!liveness.isOpHolderAlive(existing.pid, existing.pid_start_time_ms)`,
/// atomically marks that row `needs_doctor` (`dead_holder_error_message`) using a single
/// conditional `UPDATE` and returns the updated record.
pub fn reclaimDeadPendingOp(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
    now_ms: i64,
) Error!?types.OpJournalRecord {
    var existing = (try getPendingOpForNode(allocator, db, node_id)) orelse return null;
    errdefer existing.deinit(allocator);

    if (liveness.isOpHolderAlive(existing.pid, existing.pid_start_time_ms)) {
        existing.deinit(allocator);
        return null;
    }

    const new_err_msg = try allocator.dupe(u8, dead_holder_error_message);
    errdefer allocator.free(new_err_msg);

    var stmt = try db.prepare(
        \\UPDATE op_journal
        \\SET status = 'needs_doctor', error_message = ?, updated_at_ms = ?
        \\WHERE op_id = ? AND status = 'pending' AND pid = ? AND pid_start_time_ms = ?;
    );
    defer stmt.deinit();

    try stmt.bindText(1, dead_holder_error_message);
    try stmt.bindInt64(2, now_ms);
    try stmt.bindText(3, existing.op_id);
    try stmt.bindInt64(4, existing.pid);
    try stmt.bindInt64(5, existing.pid_start_time_ms);
    try stmt.execDone();

    if (db.changes() != 1) {
        allocator.free(new_err_msg);
        existing.deinit(allocator);
        return null;
    }

    if (existing.error_message) |old_msg| allocator.free(old_msg);
    existing.error_message = new_err_msg;
    existing.status = .needs_doctor;
    existing.updated_at_ms = now_ms;
    return existing;
}

/// Inserts a `pending` row into `op_journal`. Auto-populates `pid_start_time_ms` when
/// `pid == currentPid()` so crash/PID-reuse checks share liveness semantics with leases.
pub fn beginOp(
    db: *Db,
    op_id: []const u8,
    repo_id: []const u8,
    node_id_opt: ?[]const u8,
    op_type: types.OpType,
    step: types.OpStep,
    payload_json: []const u8,
    pid: i64,
    now_ms: i64,
) Error!void {
    const pid_start_time_ms: i64 = if (pid == liveness.currentPid())
        (liveness.getProcessStartTimeMs(pid) orelse 0)
    else
        0;
    return beginOpWithStartTime(
        db,
        op_id,
        repo_id,
        node_id_opt,
        op_type,
        step,
        payload_json,
        pid,
        pid_start_time_ms,
        now_ms,
    );
}

/// Inserts a `pending` row into `op_journal` with an explicit `pid_start_time_ms`.
/// Enforces `idx_op_journal_node_pending`, returning `error.PendingOpExists` on conflict.
pub fn beginOpWithStartTime(
    db: *Db,
    op_id: []const u8,
    repo_id: []const u8,
    node_id_opt: ?[]const u8,
    op_type: types.OpType,
    step: types.OpStep,
    payload_json: []const u8,
    pid: i64,
    pid_start_time_ms: i64,
    now_ms: i64,
) Error!void {
    if (op_id.len == 0 or repo_id.len == 0) return error.InvalidInput;
    if (!step.isValidStartFor(op_type)) return error.InvalidStateTransition;
    try core.rv.requireImplies(
        op_type == .create or op_type == .snap or op_type == .rm,
        node_id_opt != null and node_id_opt.?.len > 0,
        "op_requires_node_id",
    );
    var stmt = try db.prepare(
        \\INSERT INTO op_journal (
        \\    op_id, repo_id, node_id, op_type, step, status, payload_json,
        \\    pid, pid_start_time_ms, started_at_ms, updated_at_ms, error_message
        \\) VALUES (?, ?, ?, ?, ?, 'pending', ?, ?, ?, ?, ?, NULL);
    );
    defer stmt.deinit();

    try stmt.bindText(1, op_id);
    try stmt.bindText(2, repo_id);
    try stmt.bindOptText(3, node_id_opt);
    try stmt.bindText(4, op_type.dbName());
    try stmt.bindText(5, step.dbName());
    try stmt.bindText(6, payload_json);
    try stmt.bindInt64(7, pid);
    try stmt.bindInt64(8, pid_start_time_ms);
    try stmt.bindInt64(9, now_ms);
    try stmt.bindInt64(10, now_ms);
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
    step: types.OpStep,
    payload_json_opt: ?[]const u8,
    now_ms: i64,
) Error!void {
    if (op_id.len == 0) return error.InvalidInput;
    const cur = blk: {
        var sel = try db.prepare("SELECT op_type, step, status FROM op_journal WHERE op_id = ? LIMIT 1;");
        defer sel.deinit();
        try sel.bindText(1, op_id);
        if (!try sel.step()) return error.NotFound;
        break :blk .{
            .op_type = try types.OpType.fromDbName(sel.columnText(0)),
            .step = try types.OpStep.fromDbName(sel.columnText(1)),
            .status = try types.OpStatus.fromDbName(sel.columnText(2)),
        };
    };
    if (cur.status != .pending or !cur.step.canTransitionTo(cur.op_type, step)) {
        return error.InvalidStateTransition;
    }

    if (payload_json_opt) |payload_json| {
        var stmt = try db.prepare(
            \\UPDATE op_journal
            \\SET step = ?, payload_json = ?, updated_at_ms = ?
            \\WHERE op_id = ? AND status = 'pending';
        );
        defer stmt.deinit();
        try stmt.bindText(1, step.dbName());
        try stmt.bindText(2, payload_json);
        try stmt.bindInt64(3, now_ms);
        try stmt.bindText(4, op_id);
        try stmt.execDone();
    } else {
        var stmt = try db.prepare(
            \\UPDATE op_journal
            \\SET step = ?, updated_at_ms = ?
            \\WHERE op_id = ? AND status = 'pending';
        );
        defer stmt.deinit();
        try stmt.bindText(1, step.dbName());
        try stmt.bindInt64(2, now_ms);
        try stmt.bindText(3, op_id);
        try stmt.execDone();
    }
    if (db.changes() != 1) return error.StateConflict;
}

pub fn finishOp(
    db: *Db,
    op_id: []const u8,
    status: types.OpStatus,
    err_msg_opt: ?[]const u8,
    now_ms: i64,
) Error!void {
    if (op_id.len == 0 or status == .pending) return error.InvalidInput;
    const cur_status = blk: {
        var sel = try db.prepare("SELECT status FROM op_journal WHERE op_id = ? LIMIT 1;");
        defer sel.deinit();
        try sel.bindText(1, op_id);
        if (!try sel.step()) return error.NotFound;
        break :blk try types.OpStatus.fromDbName(sel.columnText(0));
    };
    if (!cur_status.canTransitionTo(status)) return error.InvalidStateTransition;

    var stmt = try db.prepare(
        \\UPDATE op_journal
        \\SET status = ?, error_message = ?, updated_at_ms = ?
        \\WHERE op_id = ? AND status = ?;
    );
    defer stmt.deinit();

    try stmt.bindText(1, status.dbName());
    try stmt.bindOptText(2, err_msg_opt);
    try stmt.bindInt64(3, now_ms);
    try stmt.bindText(4, op_id);
    try stmt.bindText(5, cur_status.dbName());
    try stmt.execDone();

    if (db.changes() != 1) return error.StateConflict;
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

/// Lists `op_journal` rows optionally filtered by `repo_id` and/or `node_id`.
/// When `include_finished == false`, returns only `pending` and `needs_doctor` rows.
/// Ordered newest-first (`started_at_ms DESC, op_id ASC`).
pub fn listOps(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id_opt: ?[]const u8,
    node_id_opt: ?[]const u8,
    include_finished: bool,
) Error![]types.OpJournalRecord {
    const sql: [:0]const u8 = if (include_finished) blk: {
        if (repo_id_opt != null and node_id_opt != null) {
            break :blk "SELECT " ++ op_select_cols ++ " FROM op_journal WHERE repo_id = ? AND node_id = ? ORDER BY started_at_ms DESC, op_id ASC;";
        } else if (repo_id_opt != null) {
            break :blk "SELECT " ++ op_select_cols ++ " FROM op_journal WHERE repo_id = ? ORDER BY started_at_ms DESC, op_id ASC;";
        } else if (node_id_opt != null) {
            break :blk "SELECT " ++ op_select_cols ++ " FROM op_journal WHERE node_id = ? ORDER BY started_at_ms DESC, op_id ASC;";
        } else {
            break :blk "SELECT " ++ op_select_cols ++ " FROM op_journal ORDER BY started_at_ms DESC, op_id ASC;";
        }
    } else blk: {
        if (repo_id_opt != null and node_id_opt != null) {
            break :blk "SELECT " ++ op_select_cols ++ " FROM op_journal WHERE status IN ('pending', 'needs_doctor') AND repo_id = ? AND node_id = ? ORDER BY started_at_ms DESC, op_id ASC;";
        } else if (repo_id_opt != null) {
            break :blk "SELECT " ++ op_select_cols ++ " FROM op_journal WHERE status IN ('pending', 'needs_doctor') AND repo_id = ? ORDER BY started_at_ms DESC, op_id ASC;";
        } else if (node_id_opt != null) {
            break :blk "SELECT " ++ op_select_cols ++ " FROM op_journal WHERE status IN ('pending', 'needs_doctor') AND node_id = ? ORDER BY started_at_ms DESC, op_id ASC;";
        } else {
            break :blk "SELECT " ++ op_select_cols ++ " FROM op_journal WHERE status IN ('pending', 'needs_doctor') ORDER BY started_at_ms DESC, op_id ASC;";
        }
    };

    var stmt = try db.prepare(sql);
    defer stmt.deinit();

    var bind_idx: c_int = 1;
    if (repo_id_opt) |repo_id| {
        try stmt.bindText(bind_idx, repo_id);
        bind_idx += 1;
    }
    if (node_id_opt) |node_id| {
        try stmt.bindText(bind_idx, node_id);
    }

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

/// Returns `true` if `build_slot_leases` holds any active lease referencing `owner_token`.
pub fn hasActiveBuildLeases(db: *Db, owner_token: []const u8) Error!bool {
    var stmt = try db.prepare("SELECT EXISTS(SELECT 1 FROM build_slot_leases WHERE owner_token = ?);");
    defer stmt.deinit();
    try stmt.bindText(1, owner_token);
    if (!try stmt.step()) return error.StepFailed;
    return stmt.columnInt64(0) != 0;
}

/// Inspects `pending` and `needs_doctor` rows for `node_id` using unified op-holder liveness.
/// Precedence: `needs_doctor` > `live_pending` > `dead_pending` > `clear`.
pub fn inspectRecoverableOpForNode(db: *Db, node_id: []const u8) Error!NodeOpStatus {
    if (node_id.len == 0) return error.InvalidInput;
    var stmt = try db.prepare(
        "SELECT status, pid, pid_start_time_ms FROM op_journal " ++
            "WHERE node_id = ? AND status IN ('pending', 'needs_doctor');",
    );
    defer stmt.deinit();
    try stmt.bindText(1, node_id);

    var saw_live_pending = false;
    var saw_dead_pending = false;
    while (try stmt.step()) {
        const status = try types.OpStatus.fromDbName(stmt.columnText(0));
        switch (status) {
            .needs_doctor => return .needs_doctor,
            .pending => {
                const pid = stmt.columnInt64(1);
                const start_ms = stmt.columnInt64(2);
                if (liveness.isOpHolderAlive(pid, start_ms)) {
                    saw_live_pending = true;
                } else {
                    saw_dead_pending = true;
                }
            },
            .committed, .aborted => {},
        }
    }
    if (saw_live_pending) return .live_pending;
    if (saw_dead_pending) return .dead_pending;
    return .clear;
}

/// Returns `true` if `op_journal` has any `pending` (live OR dead) or `needs_doctor` row
/// for `node_id`, keeping writes fail-closed (`NODE_BUSY`) until `doctor --repair` reconciles it.
pub fn hasRecoverableOpForNode(db: *Db, node_id: []const u8) Error!bool {
    return (try inspectRecoverableOpForNode(db, node_id)) != .clear;
}

test "NodeLock read-only probes never create directories or lock files and detect contention" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const ghost_locks = try std.Io.Dir.path.join(gpa, &.{ root, "ghost_locks" });
    defer gpa.free(ghost_locks);
    try std.testing.expect(!NodeLock.isLockedByAnotherReadOnly(io, ghost_locks, "ws_absent"));
    try std.testing.expect((try NodeLock.tryAcquireExisting(io, ghost_locks, "ws_absent")) == .missing_unlocked);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, ghost_locks, .{}));

    const real_locks = try std.Io.Dir.path.join(gpa, &.{ root, "real_locks" });
    defer gpa.free(real_locks);
    {
        var held = try NodeLock.acquire(io, real_locks, "ws_busy");
        defer held.release();
        try std.testing.expect(NodeLock.isLockedByAnotherReadOnly(io, real_locks, "ws_busy"));
        try std.testing.expect((try NodeLock.tryAcquireExisting(io, real_locks, "ws_busy")) == .contended);
    }
    try std.testing.expect(!NodeLock.isLockedByAnotherReadOnly(io, real_locks, "ws_busy"));
}
