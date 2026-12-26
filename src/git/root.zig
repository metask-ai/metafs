//! External Git plumbing engine interface (DESIGN.md §5).
//! Dependency rule (DESIGN.md §2.2): depends ONLY on `core`.

const std = @import("std");
const core = @import("core");

pub const GitEnv = struct {
    git_dir: []const u8,
    work_tree: []const u8,
    index_file: []const u8,
    check_stat_minimal: bool = true,
};

pub const DiffSummary = struct {
    files_changed: u64 = 0,
    state: core.NodeState = .ready,
};

pub fn formatHiddenCheckpointRef(
    allocator: std.mem.Allocator,
    node_id: []const u8,
    seq: u64,
) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "refs/metafs/nodes/{s}/ckpt-{d}", .{ node_id, seq });
}

test "formatHiddenCheckpointRef matches DESIGN.md ref layout" {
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
}
