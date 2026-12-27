//! Crash-safe GC eligibility queries and reference-guarded deletes (DESIGN.md §3.4).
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
const checkpoint = @import("checkpoint.zig");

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
        \\      SELECT 1 FROM node_git_refs r WHERE r.node_id = n.node_id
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
        \\      SELECT 1 FROM node_git_refs r WHERE r.node_id = clone_nodes.node_id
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

fn freeOwnedStringList(allocator: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |s| allocator.free(s);
    list.deinit(allocator);
}

fn buildNodeGcAction(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
) Error!?types.GcRefAction {
    const ckpts = try checkpoint.listCheckpoints(allocator, db, node_id);
    defer types.freeRecords(types.CheckpointRecord, allocator, ckpts);

    const refs = try checkpoint.listNodeGitRefs(allocator, db, node_id);
    defer types.freeRecords(types.NodeGitRefRecord, allocator, refs);

    if (ckpts.len == 0 and refs.len == 0) return null;

    var ckpt_map: std.StringHashMapUnmanaged(*const types.CheckpointRecord) = .empty;
    defer ckpt_map.deinit(allocator);
    for (ckpts) |*c| {
        try ckpt_map.put(allocator, c.checkpoint_id, c);
    }

    // Count intra-node child edges so we know which checkpoints are leaves / branch points.
    var child_counts: std.StringHashMapUnmanaged(usize) = .empty;
    defer child_counts.deinit(allocator);
    for (ckpts) |c| {
        const pid = c.parent_checkpoint_id orelse continue;
        if (!ckpt_map.contains(pid)) continue;
        const gop = try child_counts.getOrPut(allocator, pid);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }

    // Directly pinned checkpoints (matching `deleteCheckpointRow` guards so finalization never conflicts).
    var pinned: std.StringHashMapUnmanaged(void) = .empty;
    defer pinned.deinit(allocator);
    {
        var p_stmt = try db.prepare(
            \\SELECT c.checkpoint_id
            \\FROM checkpoints c
            \\WHERE c.node_id = ?
            \\  AND (
            \\      EXISTS (SELECT 1 FROM clone_nodes cn WHERE cn.origin_checkpoint_id = c.checkpoint_id)
            \\      OR EXISTS (SELECT 1 FROM checkpoints ch WHERE ch.parent_checkpoint_id = c.checkpoint_id AND ch.node_id != c.node_id)
            \\      OR EXISTS (SELECT 1 FROM clone_nodes cn WHERE cn.active_checkpoint_id = c.checkpoint_id)
            \\  );
        );
        defer p_stmt.deinit();
        try p_stmt.bindText(1, node_id);
        while (try p_stmt.step()) {
            const cid = p_stmt.columnText(0);
            if (ckpt_map.get(cid)) |rec| {
                try pinned.put(allocator, rec.checkpoint_id, {});
            }
        }
    }

    const max_steps = ckpts.len + 1;

    // 1. Check `node_git_refs` rows (prefer non-base refs first so `head`/`pin` collapse cleanly before `base`).
    for (0..2) |pass| {
        for (refs, 0..) |r, r_idx| {
            const is_base = r.ref_kind == .base;
            if ((pass == 0 and is_base) or (pass == 1 and !is_base)) continue;

            if (r.tip_checkpoint_id == null or !ckpt_map.contains(r.tip_checkpoint_id.?)) {
                const nid = try allocator.dupe(u8, node_id);
                errdefer allocator.free(nid);
                const g_ref = try allocator.dupe(u8, r.ref_name);
                errdefer allocator.free(g_ref);
                const o_sha = try allocator.dupe(u8, r.tip_commit_sha);
                errdefer allocator.free(o_sha);
                const empty_ids = try allocator.alloc([]u8, 0);
                return .{
                    .node_id = nid,
                    .action = .delete_ref,
                    .git_ref = g_ref,
                    .old_sha = o_sha,
                    .new_sha = null,
                    .new_tip_checkpoint_id = null,
                    .checkpoint_ids = empty_ids,
                };
            }

            const tip_id = r.tip_checkpoint_id.?;
            if (pinned.contains(tip_id)) continue;
            if ((child_counts.get(tip_id) orelse 0) != 0) continue;

            // Compute checkpoints covered by ANY other `node_git_refs` row on this node.
            var other_covered: std.StringHashMapUnmanaged(void) = .empty;
            defer other_covered.deinit(allocator);
            for (refs, 0..) |r2, r2_idx| {
                if (r2_idx == r_idx) continue;
                var cur2_opt: ?[]const u8 = r2.tip_checkpoint_id;
                var steps: usize = 0;
                while (cur2_opt) |cur2| : (steps += 1) {
                    if (steps > max_steps) break;
                    if (other_covered.contains(cur2)) break;
                    try other_covered.put(allocator, cur2, {});
                    const c2 = ckpt_map.get(cur2) orelse break;
                    cur2_opt = c2.parent_checkpoint_id;
                }
            }

            var dead_chain: std.ArrayList([]u8) = .empty;
            errdefer freeOwnedStringList(allocator, &dead_chain);

            var action_kind: types.GcRefActionKind = .delete_ref;
            var new_tip_id_opt: ?[]const u8 = null;
            var new_sha_opt: ?[]const u8 = null;

            if (!other_covered.contains(tip_id)) {
                var cur_id: []const u8 = tip_id;
                var steps: usize = 0;
                while (steps <= max_steps) : (steps += 1) {
                    const owned_cid = try allocator.dupe(u8, cur_id);
                    errdefer allocator.free(owned_cid);
                    try dead_chain.append(allocator, owned_cid);

                    const cur_rec = ckpt_map.get(cur_id) orelse break;
                    const parent_id = cur_rec.parent_checkpoint_id orelse break;
                    const parent_rec = ckpt_map.get(parent_id) orelse break;

                    // (b) Parent is already covered by another ref R2 != R -> delete R + dead_chain.
                    if (other_covered.contains(parent_id)) {
                        action_kind = .delete_ref;
                        break;
                    }
                    // (c) Parent is directly pinned OR has another child checkpoint != cur -> rewind R to parent.
                    const parent_children = child_counts.get(parent_id) orelse 0;
                    if (pinned.contains(parent_id) or parent_children > 1) {
                        action_kind = .rewind_ref;
                        new_tip_id_opt = parent_rec.checkpoint_id;
                        new_sha_opt = parent_rec.git_commit_sha;
                        break;
                    }
                    cur_id = parent_id;
                }
            }

            const nid = try allocator.dupe(u8, node_id);
            errdefer allocator.free(nid);
            const g_ref = try allocator.dupe(u8, r.ref_name);
            errdefer allocator.free(g_ref);
            const o_sha = try allocator.dupe(u8, r.tip_commit_sha);
            errdefer allocator.free(o_sha);
            const n_sha: ?[]u8 = if (new_sha_opt) |s| try allocator.dupe(u8, s) else null;
            errdefer if (n_sha) |s| allocator.free(s);
            const n_tip: ?[]u8 = if (new_tip_id_opt) |s| try allocator.dupe(u8, s) else null;
            errdefer if (n_tip) |s| allocator.free(s);
            const ids_owned = try dead_chain.toOwnedSlice(allocator);
            return .{
                .node_id = nid,
                .action = action_kind,
                .git_ref = g_ref,
                .old_sha = o_sha,
                .new_sha = n_sha,
                .new_tip_checkpoint_id = n_tip,
                .checkpoint_ids = ids_owned,
            };
        }
    }

    // 2. Unpinned leaf checkpoints NOT referenced as tip of any `node_git_refs` row.
    var tip_set: std.StringHashMapUnmanaged(void) = .empty;
    defer tip_set.deinit(allocator);
    for (refs) |r| {
        if (r.tip_checkpoint_id) |tid| {
            try tip_set.put(allocator, tid, {});
        }
    }

    var i: usize = ckpts.len;
    while (i > 0) {
        i -= 1;
        const c = ckpts[i];
        if (pinned.contains(c.checkpoint_id)) continue;
        if ((child_counts.get(c.checkpoint_id) orelse 0) != 0) continue;
        if (tip_set.contains(c.checkpoint_id)) continue;

        const nid = try allocator.dupe(u8, node_id);
        errdefer allocator.free(nid);
        const ids = try allocator.alloc([]u8, 1);
        errdefer allocator.free(ids);
        ids[0] = try allocator.dupe(u8, c.checkpoint_id);
        errdefer allocator.free(ids[0]);

        if (refs.len == 0) {
            const g_ref = try allocator.dupe(u8, c.git_ref);
            errdefer allocator.free(g_ref);
            const o_sha = try allocator.dupe(u8, c.git_commit_sha);
            errdefer allocator.free(o_sha);
            return .{
                .node_id = nid,
                .action = .delete_ref,
                .git_ref = g_ref,
                .old_sha = o_sha,
                .new_sha = null,
                .new_tip_checkpoint_id = null,
                .checkpoint_ids = ids,
            };
        }
        return .{
            .node_id = nid,
            .action = .delete_orphan_ckpt,
            .git_ref = null,
            .old_sha = null,
            .new_sha = null,
            .new_tip_checkpoint_id = null,
            .checkpoint_ids = ids,
        };
    }

    return null;
}

/// Computes at most ONE crash-safe GC ref action per `pruned` node in `repo_id`.
/// Collapses entire unpinned linear chains under `head`/`pin`/`base` into a single
/// `delete_ref` or `rewind_ref` Git operation. Caller must hold `BEGIN IMMEDIATE`.
pub fn findGcRefActions(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id: []const u8,
) Error![]types.GcRefAction {
    var node_ids: std.ArrayList([]u8) = .empty;
    defer freeOwnedStringList(allocator, &node_ids);

    {
        var stmt = try db.prepare(
            \\SELECT DISTINCT n.node_id
            \\FROM clone_nodes n
            \\WHERE n.repo_id = ?
            \\  AND n.state = 'pruned'
            \\  AND (
            \\      EXISTS (SELECT 1 FROM checkpoints c WHERE c.node_id = n.node_id)
            \\      OR EXISTS (SELECT 1 FROM node_git_refs r WHERE r.node_id = n.node_id)
            \\  )
            \\ORDER BY n.depth DESC, n.node_id ASC;
        );
        defer stmt.deinit();
        try stmt.bindText(1, repo_id);
        while (try stmt.step()) {
            const nid = try stmt.columnTextDupe(allocator, 0);
            errdefer allocator.free(nid);
            try node_ids.append(allocator, nid);
        }
    }

    var out: std.ArrayList(types.GcRefAction) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }

    for (node_ids.items) |nid| {
        if (try buildNodeGcAction(allocator, db, nid)) |action_val| {
            var action = action_val;
            errdefer action.deinit(allocator);
            try out.append(allocator, action);
        }
    }
    return try out.toOwnedSlice(allocator);
}

/// Finalizes a GC ref action inside caller's `BEGIN IMMEDIATE` transaction after Git CAS
/// succeeded. Always updates/deletes `node_git_refs` BEFORE deleting `checkpoint_ids`
/// (leaf-to-root order) to satisfy `ON DELETE RESTRICT` on `tip_checkpoint_id`.
pub fn finalizeGcRefAction(
    db: *Db,
    action: types.GcRefActionKind,
    git_ref: ?[]const u8,
    new_tip_checkpoint_id: ?[]const u8,
    new_sha: ?[]const u8,
    checkpoint_ids: []const []const u8,
    now_ms: i64,
) Error!void {
    switch (action) {
        .delete_ref => {
            if (git_ref) |ref_name| {
                var stmt = try db.prepare("DELETE FROM node_git_refs WHERE ref_name = ?;");
                defer stmt.deinit();
                try stmt.bindText(1, ref_name);
                try stmt.execDone();
            }
        },
        .rewind_ref => {
            const ref_name = git_ref orelse return error.InvalidInput;
            const new_tip = new_tip_checkpoint_id orelse return error.InvalidInput;
            const sha = new_sha orelse return error.InvalidInput;
            var stmt = try db.prepare(
                \\UPDATE node_git_refs
                \\SET tip_checkpoint_id = ?, tip_commit_sha = ?, updated_at_ms = ?
                \\WHERE ref_name = ?;
            );
            defer stmt.deinit();
            try stmt.bindText(1, new_tip);
            try stmt.bindText(2, sha);
            try stmt.bindInt64(3, now_ms);
            try stmt.bindText(4, ref_name);
            try stmt.execDone();
            if (db.changes() != 1) return error.StateConflict;
        },
        .delete_orphan_ckpt => {},
    }

    for (checkpoint_ids) |cid| {
        try deleteCheckpointRow(db, cid);
    }
}
