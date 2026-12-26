//! Zig language adapter (DESIGN.md §6.2, calibrated by M0 + CoW mini-bench).

const std = @import("std");
const core = @import("core");
const types = @import("env_types.zig");
const discovery = @import("tool_discovery.zig");

pub const adapter_id: []const u8 = "zig";

const marker_files = [_][]const u8{
    "build.zig",
    "build.zig.zon",
};

const static_rules = [_]core.PolicyRule{
    .{
        .rel_pattern = ".zig-cache/",
        .policy = .ephemeral,
        .source_rule = "adapter:zig",
        .placement = .in_work_tree,
        .seed_mode = .empty,
    },
    .{
        .rel_pattern = "zig-out/",
        .policy = .ephemeral,
        .source_rule = "adapter:zig",
        .placement = .in_work_tree,
        .seed_mode = .empty,
    },
};

pub fn detect(io: std.Io, repo_root: []const u8) bool {
    return discovery.hasAnyMarkerFile(io, repo_root, &marker_files);
}

pub fn policyRules() []const core.PolicyRule {
    return &static_rules;
}

pub fn buildEnv(
    allocator: std.mem.Allocator,
    ctx: *const types.AdapterContext,
) std.mem.Allocator.Error!types.OwnedAdapterEnv {
    var builder: types.EnvListBuilder = .{};
    errdefer builder.deinit(allocator);

    const global_cache = try std.Io.Dir.path.join(allocator, &.{ ctx.cache_root, "zig-global" });
    try builder.putOwnedValue(allocator, "ZIG_GLOBAL_CACHE_DIR", global_cache);

    const local_cache = try std.Io.Dir.path.join(allocator, &.{ ctx.work_dir, ".zig-cache" });
    try builder.putOwnedValue(allocator, "ZIG_LOCAL_CACHE_DIR", local_cache);

    return builder.toOwnedAdapterEnv(allocator, false);
}

pub fn healthCheck(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_environ_opt: ?*const std.process.Environ.Map,
) std.mem.Allocator.Error!types.AdapterHealthReport {
    const zig_path = try discovery.findToolInPath(allocator, io, base_environ_opt, "zig");
    defer if (zig_path) |p| allocator.free(p);

    const owned_id = try allocator.dupe(u8, adapter_id);
    errdefer allocator.free(owned_id);

    if (zig_path) |zp| {
        const summary = try std.fmt.allocPrint(allocator, "zig={s}", .{zp});
        return .{ .adapter_id = owned_id, .ok = true, .summary = summary, .missing_cache_tool = false };
    }
    const summary = try allocator.dupe(u8, "zig not found in PATH");
    return .{ .adapter_id = owned_id, .ok = false, .summary = summary, .missing_cache_tool = false };
}

test "zig detect, policyRules, and in-work-tree cache env" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const markers = [_][]const u8{ "build.zig", "build.zig.zon" };
    for (markers) |marker| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_abs = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
        defer gpa.free(root_abs);

        try std.testing.expect(!detect(io, root_abs));
        try tmp.dir.writeFile(io, .{ .sub_path = marker, .data = "" });
        try std.testing.expect(detect(io, root_abs));
    }

    const rules = policyRules();
    try std.testing.expectEqual(@as(usize, 2), rules.len);
    try std.testing.expectEqualStrings(".zig-cache/", rules[0].rel_pattern);
    try std.testing.expectEqualStrings("zig-out/", rules[1].rel_pattern);
    for (rules) |rule| {
        try std.testing.expectEqual(core.PolicyKind.ephemeral, rule.policy);
        try std.testing.expectEqual(core.Placement.in_work_tree, rule.placement);
        try std.testing.expectEqual(core.SeedMode.empty, rule.seed_mode);
        try std.testing.expectEqualStrings("adapter:zig", rule.source_rule);
    }

    const cfg: core.AdapterConfig = .{};
    const ctx: types.AdapterContext = .{
        .repo_root = "/repo",
        .work_dir = "/ws/z1/work",
        .ephemeral_dir = "/ws/z1/eph",
        .cache_root = "/cache",
        .build_jobs = 4,
        .config = &cfg,
    };
    var out = try buildEnv(gpa, &ctx);
    defer out.deinit(gpa);

    try std.testing.expect(!out.missing_cache_tool);
    try std.testing.expectEqualStrings("/cache/zig-global", out.get("ZIG_GLOBAL_CACHE_DIR").?);
    try std.testing.expectEqualStrings("/ws/z1/work/.zig-cache", out.get("ZIG_LOCAL_CACHE_DIR").?);
}
