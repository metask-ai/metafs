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
