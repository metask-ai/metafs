//! Pure-Zig executable discovery and repo marker checks (no libc, no shell `which`).

const std = @import("std");

/// Scan `PATH` from `environ_map_opt` for an executable regular file named `tool_name`.
/// Follows symlinks so package-manager shims (e.g. Homebrew `/opt/homebrew/bin/ccache`)
/// resolve cleanly, while rejecting directories that happen to carry the execute bit.
/// Caller owns the returned slice and must free it with `allocator`.
pub fn findToolInPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map_opt: ?*const std.process.Environ.Map,
    tool_name: []const u8,
) std.mem.Allocator.Error!?[]u8 {
    if (tool_name.len == 0) return null;
    if (std.mem.indexOfAny(u8, tool_name, "/\\") != null) return null;

    const env_map = environ_map_opt orelse return null;
    const path_val = env_map.get("PATH") orelse return null;
    if (path_val.len == 0) return null;

    var it = std.mem.splitScalar(u8, path_val, std.Io.Dir.path.delimiter);
    while (it.next()) |dir_path| {
        if (dir_path.len == 0) continue;

        const candidate = try std.Io.Dir.path.join(allocator, &.{ dir_path, tool_name });
        errdefer allocator.free(candidate);

        if (isExecutableFile(io, candidate)) {
            return candidate;
        }
        allocator.free(candidate);
    }
    return null;
}

fn isExecutableFile(io: std.Io, candidate_path: []const u8) bool {
    const cwd = std.Io.Dir.cwd();
    const st = cwd.statFile(io, candidate_path, .{}) catch return false;
    if (st.kind != .file) return false;
    if (!std.Io.File.Permissions.has_executable_bit) return true;
    cwd.access(io, candidate_path, .{ .execute = true }) catch return false;
    return true;
}

/// Return true if any relative marker file exists (as a regular file or symlink to one)
/// directly inside `repo_root`.
pub fn hasAnyMarkerFile(io: std.Io, repo_root: []const u8, markers: []const []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, repo_root, .{}) catch return false;
    defer dir.close(io);

    for (markers) |marker| {
        const st = dir.statFile(io, marker, .{}) catch continue;
        if (st.kind == .file) return true;
    }
    return false;
}

test "findToolInPath finds executable file, skips non-exec file and directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "bin1/fake_tool");
    try tmp.dir.createDirPath(io, "bin2");

    // Non-executable file in bin1 should be skipped.
    {
        var f = try tmp.dir.createFile(io, "bin1/mytool", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/bin/sh\nexit 0\n");
        if (std.Io.File.Permissions.has_executable_bit) {
            try f.setPermissions(io, .fromMode(0o644));
        }
    }

    // Executable file in bin2 should be matched.
    {
        var f = try tmp.dir.createFile(io, "bin2/mytool", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/bin/sh\nexit 0\n");
        if (std.Io.File.Permissions.has_executable_bit) {
            try f.setPermissions(io, .fromMode(0o755));
        }
    }

    const root_abs = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(root_abs);
    const bin1 = try std.Io.Dir.path.join(gpa, &.{ root_abs, "bin1" });
    defer gpa.free(bin1);
    const bin2 = try std.Io.Dir.path.join(gpa, &.{ root_abs, "bin2" });
    defer gpa.free(bin2);
    const path_env = try std.fmt.allocPrint(gpa, "{s}{c}{s}", .{ bin1, std.Io.Dir.path.delimiter, bin2 });
    defer gpa.free(path_env);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", path_env);

    // Directory named `fake_tool` must NOT match.
    const dir_match = try findToolInPath(gpa, io, &env, "fake_tool");
    defer if (dir_match) |p| gpa.free(p);
    try std.testing.expect(dir_match == null);

    // Executable in bin2 wins over non-exec in bin1.
    const found = (try findToolInPath(gpa, io, &env, "mytool")).?;
    defer gpa.free(found);
    const expected = try std.Io.Dir.path.join(gpa, &.{ bin2, "mytool" });
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, found);

    // Missing tool / null env / path separator return null cleanly.
    try std.testing.expect((try findToolInPath(gpa, io, &env, "missing_tool")) == null);
    try std.testing.expect((try findToolInPath(gpa, io, null, "mytool")) == null);
    try std.testing.expect((try findToolInPath(gpa, io, &env, "sub/mytool")) == null);
}
