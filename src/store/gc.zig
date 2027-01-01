//! Pure SQLite hygiene operations for `sys gc` (schema v4).
//! Correctness, liveness, and namespace reuse never depend on running GC.

const sqlite = @import("sqlite.zig");

pub const Error = sqlite.Error;
pub const Db = sqlite.Db;

/// Deletes finished (`committed` or `aborted`) `op_journal` rows whose `updated_at_ms`
/// is strictly less than `older_than_ms`. Never touches `pending`, `needs_doctor`,
/// or live `workspaces`. Returns the number of deleted rows.
pub fn purgeOldFinishedOps(db: *Db, older_than_ms: i64) Error!u64 {
    var stmt = try db.prepare(
        \\DELETE FROM op_journal
        \\WHERE status IN ('committed', 'aborted')
        \\  AND updated_at_ms < ?;
    );
    defer stmt.deinit();
    try stmt.bindInt64(1, older_than_ms);
    try stmt.execDone();
    const changed = db.changes();
    return @intCast(@max(@as(i64, 0), changed));
}

/// Deletes `steps` rows whose `node_id` is no longer present in `workspaces`,
/// whose `started_at_ms` is strictly less than `older_than_ms`, and which are
/// neither causal `origin_step_id` ancestors of retained steps nor green
/// verification proofs (or `snap` bridges) for retained clean tree digests.
pub fn purgeOrphanSteps(db: *Db, older_than_ms: i64) Error!u64 {
    if (!(try db.hasTable("steps"))) return 0;
    var stmt = try db.prepare(
        \\WITH RECURSIVE live_trees(tree_d) AS (
        \\    SELECT DISTINCT after_digest FROM steps
        \\    WHERE (node_id IN (SELECT node_id FROM workspaces) OR started_at_ms >= ?1)
        \\      AND after_digest IS NOT NULL AND after_digest NOT LIKE 'dirty:%'
        \\),
        \\kept_lineage(sid, nid, depth) AS (
        \\    SELECT origin_step_id, node_id, 0 FROM steps
        \\    WHERE node_id IN (SELECT node_id FROM workspaces)
        \\       OR started_at_ms >= ?1
        \\       OR (act = 'exec' AND status = 'done' AND exit_code = 0 AND term_signal IS NULL
        \\           AND before_digest = after_digest
        \\           AND (after_digest IN (SELECT tree_d FROM live_trees)
        \\                OR EXISTS (SELECT 1 FROM steps sp WHERE sp.node_id = steps.node_id AND sp.act = 'snap'
        \\                           AND sp.before_digest = steps.after_digest
        \\                           AND sp.after_digest IN (SELECT tree_d FROM live_trees))))
        \\    UNION
        \\    SELECT p.origin_step_id, p.node_id, k.depth + 1
        \\    FROM steps p JOIN kept_lineage k ON p.step_id = k.sid
        \\    WHERE k.sid IS NOT NULL AND k.depth < 32
        \\)
        \\DELETE FROM steps
        \\WHERE started_at_ms < ?1
        \\  AND NOT EXISTS (SELECT 1 FROM workspaces w WHERE w.node_id = steps.node_id)
        \\  AND node_id NOT IN (SELECT nid FROM kept_lineage);
    );
    defer stmt.deinit();
    try stmt.bindInt64(1, older_than_ms);
    try stmt.execDone();
    const changed = db.changes();
    return @intCast(@max(@as(i64, 0), changed));
}
