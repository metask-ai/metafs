//! CRUD operations for `checkpoints`.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const types = @import("types.zig");

pub const Error = sqlite.Error;
pub const Db = sqlite.Db;

const checkpoint_select_cols =
    "checkpoint_id, node_id, seq, kind, git_commit_sha, git_ref, " ++
    "parent_checkpoint_id, message, files_changed, pinned_for_fork, created_at_ms";

fn readCheckpointRow(allocator: std.mem.Allocator, stmt: *const sqlite.Stmt) Error!types.CheckpointRecord {
    const checkpoint_id = try stmt.columnTextDupe(allocator, 0);
    errdefer allocator.free(checkpoint_id);
    const node_id = try stmt.columnTextDupe(allocator, 1);
    errdefer allocator.free(node_id);
    const seq = stmt.columnInt64(2);
    const kind = try types.CheckpointKind.fromDbName(stmt.columnText(3));
    const git_commit_sha = try stmt.columnTextDupe(allocator, 4);
    errdefer allocator.free(git_commit_sha);
    const git_ref = try stmt.columnTextDupe(allocator, 5);
    errdefer allocator.free(git_ref);
    const parent_checkpoint_id = try stmt.columnOptTextDupe(allocator, 6);
    errdefer if (parent_checkpoint_id) |s| allocator.free(s);
    const message = try stmt.columnTextDupe(allocator, 7);
    errdefer allocator.free(message);

    return .{
        .checkpoint_id = checkpoint_id,
        .node_id = node_id,
        .seq = seq,
        .kind = kind,
        .git_commit_sha = git_commit_sha,
        .git_ref = git_ref,
        .parent_checkpoint_id = parent_checkpoint_id,
        .message = message,
        .files_changed = stmt.columnInt64(8),
        .pinned_for_fork = stmt.columnInt64(9),
        .created_at_ms = stmt.columnInt64(10),
    };
}

pub fn insertCheckpoint(db: *Db, input: types.CheckpointInsert) Error!void {
    if (input.checkpoint_id.len == 0 or input.node_id.len == 0 or input.git_commit_sha.len == 0 or input.git_ref.len == 0) {
        return error.InvalidInput;
    }
    if (input.seq < 0 or input.files_changed < 0 or input.pinned_for_fork < 0) {
        return error.InvalidInput;
    }
    var stmt = try db.prepare(
        \\INSERT INTO checkpoints (
        \\    checkpoint_id, node_id, seq, kind, git_commit_sha, git_ref,
        \\    parent_checkpoint_id, message, files_changed, pinned_for_fork, created_at_ms
        \\) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
    );
    defer stmt.deinit();

    try stmt.bindText(1, input.checkpoint_id);
    try stmt.bindText(2, input.node_id);
    try stmt.bindInt64(3, input.seq);
    try stmt.bindText(4, input.kind.dbName());
    try stmt.bindText(5, input.git_commit_sha);
    try stmt.bindText(6, input.git_ref);
    try stmt.bindOptText(7, input.parent_checkpoint_id);
    try stmt.bindText(8, input.message);
    try stmt.bindInt64(9, input.files_changed);
    try stmt.bindInt64(10, input.pinned_for_fork);
    try stmt.bindInt64(11, input.created_at_ms);
    try stmt.execDone();
}

pub fn getCheckpointById(
    allocator: std.mem.Allocator,
    db: *Db,
    checkpoint_id: []const u8,
) Error!?types.CheckpointRecord {
    var stmt = try db.prepare("SELECT " ++ checkpoint_select_cols ++ " FROM checkpoints WHERE checkpoint_id = ?;");
    defer stmt.deinit();
    try stmt.bindText(1, checkpoint_id);
    if (!try stmt.step()) return null;
    return try readCheckpointRow(allocator, &stmt);
}

pub fn getCheckpointBySeq(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
    seq: i64,
) Error!?types.CheckpointRecord {
    var stmt = try db.prepare(
        "SELECT " ++ checkpoint_select_cols ++ " FROM checkpoints WHERE node_id = ? AND seq = ?;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, node_id);
    try stmt.bindInt64(2, seq);
    if (!try stmt.step()) return null;
    return try readCheckpointRow(allocator, &stmt);
}

pub fn getLatestCheckpoint(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
) Error!?types.CheckpointRecord {
    var stmt = try db.prepare(
        "SELECT " ++ checkpoint_select_cols ++ " FROM checkpoints WHERE node_id = ? ORDER BY seq DESC LIMIT 1;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, node_id);
    if (!try stmt.step()) return null;
    return try readCheckpointRow(allocator, &stmt);
}

/// Monotonic sequence number `COALESCE(MAX(seq), -1) + 1`. Never reuses seq after rollback (F5).
pub fn nextCheckpointSeq(db: *Db, node_id: []const u8) Error!i64 {
    var stmt = try db.prepare("SELECT COALESCE(MAX(seq), -1) + 1 FROM checkpoints WHERE node_id = ?;");
    defer stmt.deinit();
    try stmt.bindText(1, node_id);
    if (!try stmt.step()) return error.StepFailed;
    return stmt.columnInt64(0);
}

pub fn listCheckpoints(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
) Error![]types.CheckpointRecord {
    var stmt = try db.prepare(
        "SELECT " ++ checkpoint_select_cols ++ " FROM checkpoints WHERE node_id = ? ORDER BY seq ASC;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, node_id);

    var out: std.ArrayList(types.CheckpointRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        var rec = try readCheckpointRow(allocator, &stmt);
        errdefer rec.deinit(allocator);
        try out.append(allocator, rec);
    }
    return try out.toOwnedSlice(allocator);
}
