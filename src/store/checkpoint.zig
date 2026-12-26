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

const node_git_ref_select_cols =
    "ref_name, node_id, ref_kind, tip_checkpoint_id, tip_commit_sha, created_at_ms, updated_at_ms";

fn readNodeGitRefRow(allocator: std.mem.Allocator, stmt: *const sqlite.Stmt) Error!types.NodeGitRefRecord {
    const ref_name = try stmt.columnTextDupe(allocator, 0);
    errdefer allocator.free(ref_name);
    const node_id = try stmt.columnTextDupe(allocator, 1);
    errdefer allocator.free(node_id);
    const ref_kind = try types.NodeGitRefKind.fromDbName(stmt.columnText(2));
    const tip_checkpoint_id = try stmt.columnOptTextDupe(allocator, 3);
    errdefer if (tip_checkpoint_id) |s| allocator.free(s);
    const tip_commit_sha = try stmt.columnTextDupe(allocator, 4);
    errdefer allocator.free(tip_commit_sha);

    return .{
        .ref_name = ref_name,
        .node_id = node_id,
        .ref_kind = ref_kind,
        .tip_checkpoint_id = tip_checkpoint_id,
        .tip_commit_sha = tip_commit_sha,
        .created_at_ms = stmt.columnInt64(5),
        .updated_at_ms = stmt.columnInt64(6),
    };
}

pub fn upsertNodeGitRef(db: *Db, input: types.NodeGitRefInsert) Error!void {
    if (input.ref_name.len == 0 or input.node_id.len == 0 or input.tip_commit_sha.len == 0) {
        return error.InvalidInput;
    }
    var stmt = try db.prepare(
        \\INSERT INTO node_git_refs (
        \\    ref_name, node_id, ref_kind, tip_checkpoint_id, tip_commit_sha, created_at_ms, updated_at_ms
        \\) VALUES (?, ?, ?, ?, ?, ?, ?)
        \\ON CONFLICT(ref_name) DO UPDATE SET
        \\    ref_kind = excluded.ref_kind,
        \\    tip_checkpoint_id = excluded.tip_checkpoint_id,
        \\    tip_commit_sha = excluded.tip_commit_sha,
        \\    updated_at_ms = excluded.updated_at_ms;
    );
    defer stmt.deinit();

    try stmt.bindText(1, input.ref_name);
    try stmt.bindText(2, input.node_id);
    try stmt.bindText(3, input.ref_kind.dbName());
    try stmt.bindOptText(4, input.tip_checkpoint_id);
    try stmt.bindText(5, input.tip_commit_sha);
    try stmt.bindInt64(6, input.created_at_ms);
    try stmt.bindInt64(7, input.updated_at_ms);
    try stmt.execDone();
}

pub fn getNodeHeadRef(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
) Error!?types.NodeGitRefRecord {
    var stmt = try db.prepare(
        "SELECT " ++ node_git_ref_select_cols ++
            " FROM node_git_refs WHERE node_id = ? AND ref_kind = 'head' LIMIT 1;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, node_id);
    if (!try stmt.step()) return null;
    return try readNodeGitRefRow(allocator, &stmt);
}

pub fn listNodeGitRefs(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
) Error![]types.NodeGitRefRecord {
    var stmt = try db.prepare(
        "SELECT " ++ node_git_ref_select_cols ++
            " FROM node_git_refs WHERE node_id = ? ORDER BY ref_kind ASC, ref_name ASC;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, node_id);

    var out: std.ArrayList(types.NodeGitRefRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        var rec = try readNodeGitRefRow(allocator, &stmt);
        errdefer rec.deinit(allocator);
        try out.append(allocator, rec);
    }
    return try out.toOwnedSlice(allocator);
}

pub fn deleteNodeGitRef(db: *Db, ref_name: []const u8) Error!void {
    var stmt = try db.prepare("DELETE FROM node_git_refs WHERE ref_name = ?;");
    defer stmt.deinit();
    try stmt.bindText(1, ref_name);
    try stmt.execDone();
    if (db.changes() != 1) return error.NotFound;
}

/// Returns an owned hidden Git ref name on `node_id` whose `AncestorsOrSelf(tip)` covers
/// `checkpoint_id`. When `node_git_refs` has NO rows for `node_id`, falls back to matching
/// `ckpt.git_ref` for legacy/synthetic tests.
pub fn findCoveringRefForCheckpoint(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
    checkpoint_id: []const u8,
) Error!?[]u8 {
    const ckpts = try listCheckpoints(allocator, db, node_id);
    defer types.freeRecords(types.CheckpointRecord, allocator, ckpts);

    const refs = try listNodeGitRefs(allocator, db, node_id);
    defer types.freeRecords(types.NodeGitRefRecord, allocator, refs);

    var ckpt_map: std.StringHashMapUnmanaged(*const types.CheckpointRecord) = .empty;
    defer ckpt_map.deinit(allocator);
    for (ckpts) |*c| {
        try ckpt_map.put(allocator, c.checkpoint_id, c);
    }

    if (refs.len == 0) {
        if (ckpt_map.get(checkpoint_id)) |c| {
            return try allocator.dupe(u8, c.git_ref);
        }
        return null;
    }

    // Prefer exact tip matches first.
    for (refs) |r| {
        const tip = r.tip_checkpoint_id orelse continue;
        if (std.mem.eql(u8, tip, checkpoint_id)) {
            return try allocator.dupe(u8, r.ref_name);
        }
    }

    const max_steps = ckpts.len + 1;
    for (refs) |r| {
        var cur_opt: ?[]const u8 = r.tip_checkpoint_id;
        var steps: usize = 0;
        while (cur_opt) |cur| : (steps += 1) {
            if (steps > max_steps) break;
            if (std.mem.eql(u8, cur, checkpoint_id)) {
                return try allocator.dupe(u8, r.ref_name);
            }
            const c = ckpt_map.get(cur) orelse break;
            cur_opt = c.parent_checkpoint_id;
        }
    }

    return null;
}
