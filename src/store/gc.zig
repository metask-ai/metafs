//! Crash-safe GC eligibility queries and reference-guarded deletes (DESIGN.md §3.4 / Astra #3).
//!
//! Protocol:
//! 1. Caller starts `BEGIN IMMEDIATE`.
//! 2. Caller runs `findGcEligibleCheckpoints` / `findPurgeableTombstones` and records
//!    `beginOp(..., .gc, "delete_ref_pending", ...)` in the same transaction, then `commit()`.
//! 3. Caller executes CAS `git update-ref -d <git_ref> <git_commit_sha>`.
//! 4. In a new `BEGIN IMMEDIATE`, caller runs `deleteCheckpointRow` / `deleteTombstoneNodeRow`
//!    and `finishOp(..., .committed, ...)`.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const types = @import("types.zig");

pub const Error = sqlite.Error;
pub const Db = sqlite.Db;

/// Returns checkpoints belonging to `pruned` nodes in `repo_id` that have NO inbound
/// reference from `clone_nodes.origin_checkpoint_id`, `checkpoints.parent_checkpoint_id`,
/// or `clone_nodes.active_checkpoint_id`. Caller must hold `BEGIN IMMEDIATE`.
pub fn findGcEligibleCheckpoints(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id: []const u8,
) Error![]types.GcCheckpointCandidate {
    var stmt = try db.prepare(
        \\SELECT c.checkpoint_id, c.node_id, c.git_ref, c.git_commit_sha
        \\FROM checkpoints c
        \\JOIN clone_nodes n ON n.node_id = c.node_id
        \\WHERE n.repo_id = ?
        \\  AND n.state = 'pruned'
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM clone_nodes cn WHERE cn.origin_checkpoint_id = c.checkpoint_id
        \\  )
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM checkpoints ch WHERE ch.parent_checkpoint_id = c.checkpoint_id
        \\  )
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM clone_nodes cn WHERE cn.active_checkpoint_id = c.checkpoint_id
        \\  )
        \\ORDER BY c.seq DESC;
    );
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);

    var out: std.ArrayList(types.GcCheckpointCandidate) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        const checkpoint_id = try stmt.columnTextDupe(allocator, 0);
        errdefer allocator.free(checkpoint_id);
        const node_id = try stmt.columnTextDupe(allocator, 1);
        errdefer allocator.free(node_id);
        const git_ref = try stmt.columnTextDupe(allocator, 2);
        errdefer allocator.free(git_ref);
        const git_commit_sha = try stmt.columnTextDupe(allocator, 3);
        errdefer allocator.free(git_commit_sha);

        try out.append(allocator, .{
            .checkpoint_id = checkpoint_id,
            .node_id = node_id,
            .git_ref = git_ref,
            .git_commit_sha = git_commit_sha,
        });
    }
    return try out.toOwnedSlice(allocator);
}

/// Returns `pruned` nodes in `repo_id` with no child nodes, no remaining checkpoints,
/// and no `pending`/`needs_doctor` `op_journal` records. Caller must hold `BEGIN IMMEDIATE`.
pub fn findPurgeableTombstones(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id: []const u8,
) Error![]types.PurgeableTombstone {
    var stmt = try db.prepare(
        \\SELECT n.node_id, n.repo_id, n.name
        \\FROM clone_nodes n
        \\WHERE n.repo_id = ?
        \\  AND n.state = 'pruned'
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM clone_nodes child WHERE child.parent_node_id = n.node_id
        \\  )
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM checkpoints c WHERE c.node_id = n.node_id
        \\  )
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM op_journal o
        \\      WHERE o.node_id = n.node_id AND o.status IN ('pending', 'needs_doctor')
        \\  )
        \\ORDER BY n.depth DESC, n.pruned_at_ms ASC;
    );
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);

    var out: std.ArrayList(types.PurgeableTombstone) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        const node_id = try stmt.columnTextDupe(allocator, 0);
        errdefer allocator.free(node_id);
        const rid = try stmt.columnTextDupe(allocator, 1);
        errdefer allocator.free(rid);
        const name = try stmt.columnTextDupe(allocator, 2);
        errdefer allocator.free(name);

        try out.append(allocator, .{
            .node_id = node_id,
            .repo_id = rid,
            .name = name,
        });
    }
    return try out.toOwnedSlice(allocator);
}

/// Deletes a checkpoint row only after caller's CAS `git update-ref -d` succeeds.
/// Re-verifies all 3 reference guards directly in SQL (`error.StateConflict` if blocked or missing).
pub fn deleteCheckpointRow(db: *Db, checkpoint_id: []const u8) Error!void {
    var stmt = try db.prepare(
        \\DELETE FROM checkpoints
        \\WHERE checkpoint_id = ?
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM clone_nodes cn WHERE cn.origin_checkpoint_id = checkpoints.checkpoint_id
        \\  )
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM checkpoints ch WHERE ch.parent_checkpoint_id = checkpoints.checkpoint_id
        \\  )
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM clone_nodes cn WHERE cn.active_checkpoint_id = checkpoints.checkpoint_id
        \\  );
    );
    defer stmt.deinit();
    try stmt.bindText(1, checkpoint_id);
    try stmt.execDone();

    if (db.changes() != 1) return error.StateConflict;
}

/// Deletes a `pruned` tombstone row only when all child, checkpoint, and op_journal
/// guards remain clear (`error.StateConflict` if blocked or missing).
pub fn deleteTombstoneNodeRow(db: *Db, node_id: []const u8) Error!void {
    var stmt = try db.prepare(
        \\DELETE FROM clone_nodes
        \\WHERE node_id = ?
        \\  AND state = 'pruned'
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM clone_nodes child WHERE child.parent_node_id = clone_nodes.node_id
        \\  )
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM checkpoints c WHERE c.node_id = clone_nodes.node_id
        \\  )
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM op_journal o
        \\      WHERE o.node_id = clone_nodes.node_id AND o.status IN ('pending', 'needs_doctor')
        \\  );
    );
    defer stmt.deinit();
    try stmt.bindText(1, node_id);
    try stmt.execDone();

    if (db.changes() != 1) return error.StateConflict;
}
