//! External Git plumbing engine interface (DESIGN.md §5, Gate 0 v1.1).
//! Dependency rule (DESIGN.md §2.2): depends ONLY on `core`.

const std = @import("std");
const core = @import("core");

pub const GitEnv = struct {
    git_dir: []const u8,
    work_tree: []const u8,
    index_file: []const u8,
    check_stat_minimal: bool = true,
};

/// Pure Git diff output (no store/lifecycle `NodeState` leak per Gate 0 F5).
pub const DiffSummary = struct {
    files_changed: u64 = 0,
    additions: u64 = 0,
    deletions: u64 = 0,
    has_unmerged: bool = false,
};

/// Guard result determining whether Method B (clone host index + checkStat=minimal) is safe
/// or must fall back to Method A (`read-tree` + `add -A`) (Astra #1, Fable F2).
pub const MethodBEligibility = struct {
    eligible: bool = false,
    has_assume_unchanged: bool = false,
    has_skip_worktree: bool = false,
    has_unmerged: bool = false,
    has_split_index: bool = false,
    has_sparse_index: bool = false,
    host_dirty_state: core.HostDirtyState = .clean,
    reason: []const u8 = "",
};

pub const FreezeBaseResult = struct {
    base_commit_sha: [40]u8,
    base_tree_sha: [40]u8,
    host_head_sha: [40]u8,
    public_base_sha: [40]u8,
    host_dirty_state: core.HostDirtyState,
    used_method_b: bool,
};

pub const ExportOptions = struct {
    onto: core.ExportOnto,
    branch: []const u8,
    message: []const u8,
    force: bool = false,
};

pub const RollbackOptions = struct {
    target_commit_sha: []const u8,
    clean_build: bool = false,
    dry_run: bool = false,
    /// Optional highest artifact mtime observed before rollback (Astra #4).
    artifact_max_mtime_ns: ?i128 = null,
};

pub fn formatHiddenCheckpointRef(
    allocator: std.mem.Allocator,
    node_id: []const u8,
    seq: u64,
) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "refs/metafs/nodes/{s}/ckpt-{d}", .{ node_id, seq });
}

test "formatHiddenCheckpointRef and Gate 0 git contract structs" {
    const gpa = std.testing.allocator;
    const ref = try formatHiddenCheckpointRef(gpa, "n_01j", 3);
    defer gpa.free(ref);
    try std.testing.expectEqualStrings("refs/metafs/nodes/n_01j/ckpt-3", ref);

    const env: GitEnv = .{
        .git_dir = "/repo/.git",
        .work_tree = "/ws/work",
        .index_file = "/ws/index",
    };
    try std.testing.expect(env.check_stat_minimal);

    const diff: DiffSummary = .{ .files_changed = 2 };
    try std.testing.expectEqual(@as(u64, 2), diff.files_changed);
    try std.testing.expect(!diff.has_unmerged);

    const elig: MethodBEligibility = .{};
    try std.testing.expect(!elig.eligible);
    try std.testing.expectEqual(core.HostDirtyState.clean, elig.host_dirty_state);

    const exp: ExportOptions = .{
        .onto = .head,
        .branch = "refs/heads/metafs/task-1",
        .message = "export",
    };
    try std.testing.expectEqual(core.ExportOnto.head, exp.onto);

    const rb: RollbackOptions = .{ .target_commit_sha = "0" ** 40 };
    try std.testing.expect(!rb.clean_build);
    try std.testing.expect(rb.artifact_max_mtime_ns == null);
}
