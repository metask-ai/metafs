//! Pure rebuildable CRUD operations for `snapshot_cache` (schema v4).
//! Git objects and `refs/metafs/*` are the authoritative source of truth.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const types = @import("types.zig");

pub const Error = sqlite.Error;
pub const Db = sqlite.Db;

const snapshot_cache_select_cols =
    "node_id, seq, git_commit_sha, kind, parent_commit_sha, " ++
    "message, files_changed, born_dirty, created_at_ms";

fn readSnapshotCacheRow(
    allocator: std.mem.Allocator,
    stmt: *const sqlite.Stmt,
) Error!types.SnapshotCacheRecord {
    const node_id = try stmt.columnTextDupe(allocator, 0);
    errdefer allocator.free(node_id);
    const seq = stmt.columnInt64(1);
    const git_commit_sha = try stmt.columnTextDupe(allocator, 2);
    errdefer allocator.free(git_commit_sha);
    const kind = try types.SnapshotKind.fromDbName(stmt.columnText(3));
    const parent_commit_sha = try stmt.columnOptTextDupe(allocator, 4);
    errdefer if (parent_commit_sha) |s| allocator.free(s);
    const message = try stmt.columnTextDupe(allocator, 5);
    errdefer allocator.free(message);

    return .{
        .node_id = node_id,
        .seq = seq,
        .git_commit_sha = git_commit_sha,
        .kind = kind,
        .parent_commit_sha = parent_commit_sha,
        .message = message,
        .files_changed = stmt.columnInt64(6),
        .born_dirty = stmt.columnInt64(7) != 0,
        .created_at_ms = stmt.columnInt64(8),
    };
}

fn bindSnapshotCacheInsert(stmt: *sqlite.Stmt, input: types.SnapshotCacheInsert) Error!void {
    if (input.node_id.len == 0 or input.git_commit_sha.len == 0) return error.InvalidInput;
    if (input.seq < 0 or input.files_changed < 0) return error.InvalidInput;

    try stmt.bindText(1, input.node_id);
    try stmt.bindInt64(2, input.seq);
    try stmt.bindText(3, input.git_commit_sha);
    try stmt.bindText(4, input.kind.dbName());
    try stmt.bindOptText(5, input.parent_commit_sha);
    try stmt.bindText(6, input.message);
    try stmt.bindInt64(7, input.files_changed);
    try stmt.bindInt64(8, if (input.born_dirty) 1 else 0);
    try stmt.bindInt64(9, input.created_at_ms);
}

pub fn insertSnapshotCache(db: *Db, input: types.SnapshotCacheInsert) Error!void {
    var stmt = try db.prepare(
        \\INSERT INTO snapshot_cache (
        \\    node_id, seq, git_commit_sha, kind, parent_commit_sha,
        \\    message, files_changed, born_dirty, created_at_ms
        \\) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
    );
    defer stmt.deinit();

    try bindSnapshotCacheInsert(&stmt, input);
    try stmt.execDone();
}

pub fn getSnapshotCacheBySeq(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
    seq: i64,
) Error!?types.SnapshotCacheRecord {
    var stmt = try db.prepare(
        "SELECT " ++ snapshot_cache_select_cols ++
            " FROM snapshot_cache WHERE node_id = ? AND seq = ?;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, node_id);
    try stmt.bindInt64(2, seq);
    if (!try stmt.step()) return null;
    return try readSnapshotCacheRow(allocator, &stmt);
}

pub fn getSnapshotCacheBySha(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
    git_commit_sha: []const u8,
) Error!?types.SnapshotCacheRecord {
    var stmt = try db.prepare(
        "SELECT " ++ snapshot_cache_select_cols ++
            " FROM snapshot_cache WHERE node_id = ? AND git_commit_sha = ? " ++
            "ORDER BY seq DESC LIMIT 1;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, node_id);
    try stmt.bindText(2, git_commit_sha);
    if (!try stmt.step()) return null;
    return try readSnapshotCacheRow(allocator, &stmt);
}

pub fn listSnapshotCache(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
) Error![]types.SnapshotCacheRecord {
    var stmt = try db.prepare(
        "SELECT " ++ snapshot_cache_select_cols ++
            " FROM snapshot_cache WHERE node_id = ? ORDER BY seq ASC;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, node_id);

    var out: std.ArrayList(types.SnapshotCacheRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        var rec = try readSnapshotCacheRow(allocator, &stmt);
        errdefer rec.deinit(allocator);
        try out.append(allocator, rec);
    }
    return try out.toOwnedSlice(allocator);
}

/// Atomically replaces all `snapshot_cache` entries for `node_id` inside a single
/// `BEGIN IMMEDIATE` transaction and advances `workspaces.next_seq` monotonically
/// (never moves `next_seq` backwards). Caller must not hold an already-open transaction.
pub fn replaceSnapshotCacheForNode(
    db: *Db,
    node_id: []const u8,
    entries: []const types.SnapshotCacheInsert,
) Error!void {
    if (node_id.len == 0) return error.InvalidInput;
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.node_id, node_id)) return error.InvalidInput;
        if (entry.git_commit_sha.len == 0 or entry.seq < 0 or entry.files_changed < 0) {
            return error.InvalidInput;
        }
    }

    try db.beginImmediate();
    errdefer db.rollback();

    {
        var del = try db.prepare("DELETE FROM snapshot_cache WHERE node_id = ?;");
        defer del.deinit();
        try del.bindText(1, node_id);
        try del.execDone();
    }

    if (entries.len > 0) {
        var ins = try db.prepare(
            \\INSERT INTO snapshot_cache (
            \\    node_id, seq, git_commit_sha, kind, parent_commit_sha,
            \\    message, files_changed, born_dirty, created_at_ms
            \\) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
        );
        defer ins.deinit();

        for (entries) |entry| {
            try ins.reset();
            try ins.clearBindings();
            try bindSnapshotCacheInsert(&ins, entry);
            try ins.execDone();
        }
    }

    {
        var bump = try db.prepare(
            \\UPDATE workspaces
            \\SET next_seq = MAX(
            \\    next_seq,
            \\    COALESCE((SELECT MAX(seq) + 1 FROM snapshot_cache WHERE node_id = ?), 1)
            \\)
            \\WHERE node_id = ?;
        );
        defer bump.deinit();
        try bump.bindText(1, node_id);
        try bump.bindText(2, node_id);
        try bump.execDone();
    }

    try db.commit();
}
