//! Runtime verification primitives (`Layer 1` fail-closed invariants &
//! `Layer 2` Antithesis-style `sometimes` semantic coverage probes).
//! Dependency rule: depends ONLY on Zig `std` and `builtin`.

const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{
    InvariantViolation,
};

threadlocal var last_violation_tag_tls: ?[]const u8 = null;
var violation_count_atomic: std.atomic.Value(u64) = .init(0);

/// Fail-closed runtime invariant check.
/// Returns `error.InvariantViolation` cleanly without panicking so callers
/// preserve `defer` cleanup and emit structured CLI error envelopes.
pub fn require(cond: bool, comptime tag: []const u8) Error!void {
    if (cond) return;
    if (comptime builtin.is_test) {
        last_violation_tag_tls = tag;
        _ = violation_count_atomic.fetchAdd(1, .monotonic);
    }
    return error.InvariantViolation;
}

/// Implication assertion (`premise => conclusion`).
pub fn requireImplies(premise: bool, conclusion: bool, comptime tag: []const u8) Error!void {
    return require(!premise or conclusion, tag);
}

/// Returns the tag of the most recent failed `require` on the current thread (tests only).
pub fn lastViolationTag() ?[]const u8 {
    if (comptime builtin.is_test) return last_violation_tag_tls;
    return null;
}

/// Clears the thread-local last violation tag (tests only).
pub fn clearLastViolationTag() void {
    if (comptime builtin.is_test) last_violation_tag_tls = null;
}

/// Total failed `require` checks observed in the current test process (tests only).
pub fn violationCount() u64 {
    if (comptime builtin.is_test) return violation_count_atomic.load(.monotonic);
    return 0;
}

/// Semantic protocol coverage points (Antithesis-style `sometimes` assertions).
/// Zero-cost no-op outside test builds (`comptime !builtin.is_test`).
pub const Probe = enum {
    create_from_host,
    create_from_ws_auto_snap,
    create_from_pin_or_snap,
    create_born_dirty,
    snap_linear_advance,
    snap_divergent_branch_ref,
    snap_unchanged_noop,
    restore_internal,
    restore_external_direct_cursor,
    restore_external_cursor_next_promote,
    restore_zero_diff_write_tree,
    pin_create_or_overwrite,
    unpin_delete,
    export_workspace,
    export_snapshot,
    rm_complete_o1,
    doctor_repair_create_release_host,
    doctor_repair_snap_adopt,
    doctor_repair_snap_revert,
    doctor_repair_restore_promote_cursor_next,
    doctor_repair_restore_reclaim_cursor_next,
    doctor_repair_rm_finish_deleting,
    doctor_rebuild_cache_from_git,
    bindings_relocate_mv,
    slot_acquire_pooled,
    slot_acquire_unpooled,
    slot_reclaim_dead_lease,
    step_snap_verified_bridge,
    step_lineage_cross_fork,
    step_prune_preserves_green_and_origin,
    step_zero_progress_retry,
    slot_foreign_domain_isolated,
    resource_lock_contended_or_reclaimed,
    verify_reuse_qualified_hit,
    verify_reuse_rejected_input_or_env,
    verify_revoked_by_newer_failure,
};

pub const probe_count: usize = std.meta.fields(Probe).len;
pub const Snapshot = [probe_count]u64;

var probe_counters: if (builtin.is_test) [probe_count]std.atomic.Value(u64) else void =
    if (builtin.is_test) blk: {
        var init_arr: [probe_count]std.atomic.Value(u64) = undefined;
        for (&init_arr) |*v| v.* = .init(0);
        break :blk init_arr;
    } else {};

/// Records that semantic protocol point `p` executed. Compiles to nothing in non-test builds.
pub inline fn hit(comptime p: Probe) void {
    if (comptime builtin.is_test) {
        _ = probe_counters[@intFromEnum(p)].fetchAdd(1, .monotonic);
    }
}

/// Returns the cumulative hit count for probe `p` (0 in non-test builds).
pub fn count(p: Probe) u64 {
    if (comptime builtin.is_test) {
        return probe_counters[@intFromEnum(p)].load(.monotonic);
    }
    return 0;
}

/// Captures a point-in-time snapshot of all probe counters.
pub fn snapshot() Snapshot {
    var out: Snapshot = [_]u64{0} ** probe_count;
    if (comptime builtin.is_test) {
        for (&out, 0..) |*slot, i| {
            slot.* = probe_counters[i].load(.monotonic);
        }
    }
    return out;
}

/// Asserts that semantic probe `p` fired at least once since `before`.
pub fn expectHitSince(before: Snapshot, p: Probe) !void {
    if (comptime !builtin.is_test) return;
    const idx = @intFromEnum(p);
    if (probe_counters[idx].load(.monotonic) > before[idx]) return;
    std.debug.print("RV sometimes-probe missed: {s}\n", .{@tagName(p)});
    return error.ExpectedSemanticProbeHit;
}

/// Asserts that every probe in `expected` fired at least once since `before`.
pub fn expectAllHitSince(before: Snapshot, expected: []const Probe) !void {
    if (comptime !builtin.is_test) return;
    var missing: usize = 0;
    for (expected) |p| {
        const idx = @intFromEnum(p);
        if (probe_counters[idx].load(.monotonic) <= before[idx]) {
            std.debug.print("RV sometimes-probe missed: {s}\n", .{@tagName(p)});
            missing += 1;
        }
    }
    if (missing > 0) return error.ExpectedSemanticProbeHit;
}

test "rv require and requireImplies record violation tag without panicking" {
    clearLastViolationTag();
    const before_count = violationCount();

    try require(true, "ok_case");
    try requireImplies(false, false, "vacuous_implication");
    try requireImplies(true, true, "satisfied_implication");
    try std.testing.expectEqual(@as(?[]const u8, null), lastViolationTag());
    try std.testing.expectEqual(before_count, violationCount());

    try std.testing.expectError(error.InvariantViolation, require(false, "boom_tag"));
    try std.testing.expectEqualStrings("boom_tag", lastViolationTag().?);
    try std.testing.expectEqual(before_count + 1, violationCount());

    try std.testing.expectError(error.InvariantViolation, requireImplies(true, false, "impl_boom"));
    try std.testing.expectEqualStrings("impl_boom", lastViolationTag().?);
    try std.testing.expectEqual(before_count + 2, violationCount());
}

test "rv sometimes probes snapshot and assert delta hits" {
    const before = snapshot();
    try std.testing.expectError(error.ExpectedSemanticProbeHit, expectHitSince(before, .create_born_dirty));
    try std.testing.expectError(error.ExpectedSemanticProbeHit, expectAllHitSince(before, &.{.create_born_dirty}));

    hit(.create_born_dirty);
    hit(.snap_divergent_branch_ref);

    try std.testing.expect(count(.create_born_dirty) >= 1);
    try expectHitSince(before, .create_born_dirty);
    try expectAllHitSince(before, &.{ .create_born_dirty, .snap_divergent_branch_ref });
    try std.testing.expectError(
        error.ExpectedSemanticProbeHit,
        expectAllHitSince(before, &.{ .create_born_dirty, .rm_complete_o1 }),
    );
}
