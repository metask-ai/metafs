//! C / C++ language adapter (DESIGN.md §6.2, calibrated by M0 ccache 4.14.4 / sccache 0.15.0 proof).
//! - Primary: `ccache` with `build/` strictly `in_work_tree` (100% direct hit vs 0% external).
//! - Fallback: `sccache` with `SCCACHE_DIRECT=false` and NO `-ffile-prefix-map` (M0 proved
//!   `-ffile-prefix-map` drops sccache 0.15.0 to 0%).
//! - Missing both: emit `CACHE_TOOL_MISSING` warning and mark `missing_cache_tool = true`.

const std = @import("std");
const core = @import("core");
const types = @import("env_types.zig");
const discovery = @import("tool_discovery.zig");

pub const adapter_id: []const u8 = "cpp";
pub const sccache_fallback_warning: []const u8 =
    "ccache missing; falling back to sccache with SCCACHE_DIRECT=false and without -ffile-prefix-map";
pub const missing_cache_tool_warning: []const u8 =
    "CACHE_TOOL_MISSING: neither ccache nor sccache found in PATH";

const marker_files = [_][]const u8{
    "CMakeLists.txt",
    "meson.build",
    "Makefile",
    "compile_commands.json",
};

const static_rules = [_]core.PolicyRule{
    .{
        .rel_pattern = "build/",
        .policy = .ephemeral,
        .source_rule = "adapter:cpp",
        .placement = .in_work_tree,
        .seed_mode = .empty,
    },
    .{
        .rel_pattern = "cmake-build-*",
        .policy = .ephemeral,
        .source_rule = "adapter:cpp",
        .placement = .in_work_tree,
        .seed_mode = .empty,
    },
    .{
        .rel_pattern = "out/build/",
        .policy = .ephemeral,
        .source_rule = "adapter:cpp",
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
    io: ?std.Io,
    ctx: *const types.AdapterContext,
    base_environ_opt: ?*const std.process.Environ.Map,
) std.mem.Allocator.Error!types.OwnedAdapterEnv {
    const env_map = base_environ_opt orelse ctx.environ_map;
    const ccache_path = if (io) |i| try discovery.findToolInPath(allocator, i, env_map, "ccache") else null;
    defer if (ccache_path) |p| allocator.free(p);

    const sccache_path = if (ccache_path == null and io != null)
        try discovery.findToolInPath(allocator, io.?, env_map, "sccache")
    else
        null;
    defer if (sccache_path) |p| allocator.free(p);

    var builder: types.EnvListBuilder = .{};
    errdefer builder.deinit(allocator);

    if (ccache_path != null) {
        try builder.putOwnedValue(
            allocator,
            "CCACHE_DIR",
            try std.Io.Dir.path.join(allocator, &.{ ctx.cache_root, "ccache" }),
        );
        try builder.putDupe(allocator, "CCACHE_BASEDIR", ctx.work_dir);
        try builder.putDupe(allocator, "CCACHE_NOHASHDIR", "true");
        try builder.putDupe(allocator, "CCACHE_SLOPPINESS", "pch_defines,time_macros,locale");
        try builder.putDupe(allocator, "CMAKE_C_COMPILER_LAUNCHER", "ccache");
        try builder.putDupe(allocator, "CMAKE_CXX_COMPILER_LAUNCHER", "ccache");
        try builder.putOwnedValue(
            allocator,
            "CMAKE_BUILD_PARALLEL_LEVEL",
            try std.fmt.allocPrint(allocator, "{d}", .{@max(1, ctx.build_jobs)}),
        );

        const prefix_flag = try std.fmt.allocPrint(allocator, "-ffile-prefix-map={s}=/metafs/ws", .{ctx.work_dir});
        defer allocator.free(prefix_flag);

        const existing_cflags = if (env_map) |m| m.get("CFLAGS") else null;
        const existing_cxxflags = if (env_map) |m| m.get("CXXFLAGS") else null;
        try builder.putOwnedValue(allocator, "CFLAGS", try appendSpaceFlag(allocator, existing_cflags, prefix_flag));
        try builder.putOwnedValue(allocator, "CXXFLAGS", try appendSpaceFlag(allocator, existing_cxxflags, prefix_flag));

        return builder.toOwnedAdapterEnv(allocator, false);
    }

    if (sccache_path != null) {
        try builder.putOwnedValue(
            allocator,
            "SCCACHE_DIR",
            try std.Io.Dir.path.join(allocator, &.{ ctx.cache_root, "sccache" }),
        );
        try builder.putDupe(allocator, "SCCACHE_DIRECT", "false");
        try builder.putDupe(allocator, "CMAKE_C_COMPILER_LAUNCHER", "sccache");
        try builder.putDupe(allocator, "CMAKE_CXX_COMPILER_LAUNCHER", "sccache");
        try builder.putOwnedValue(
            allocator,
            "CMAKE_BUILD_PARALLEL_LEVEL",
            try std.fmt.allocPrint(allocator, "{d}", .{@max(1, ctx.build_jobs)}),
        );
        try builder.addWarningDupe(allocator, sccache_fallback_warning);

        return builder.toOwnedAdapterEnv(allocator, false);
    }

    try builder.putOwnedValue(
        allocator,
        "CMAKE_BUILD_PARALLEL_LEVEL",
        try std.fmt.allocPrint(allocator, "{d}", .{@max(1, ctx.build_jobs)}),
    );
    try builder.addWarningDupe(allocator, missing_cache_tool_warning);
    return builder.toOwnedAdapterEnv(allocator, true);
}

pub fn healthCheck(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_environ_opt: ?*const std.process.Environ.Map,
) std.mem.Allocator.Error!types.AdapterHealthReport {
    const ccache_path = try discovery.findToolInPath(allocator, io, base_environ_opt, "ccache");
    defer if (ccache_path) |p| allocator.free(p);
    const sccache_path = try discovery.findToolInPath(allocator, io, base_environ_opt, "sccache");
    defer if (sccache_path) |p| allocator.free(p);
    const cmake_path = try discovery.findToolInPath(allocator, io, base_environ_opt, "cmake");
    defer if (cmake_path) |p| allocator.free(p);
    const ninja_path = try discovery.findToolInPath(allocator, io, base_environ_opt, "ninja");
    defer if (ninja_path) |p| allocator.free(p);

    const owned_id = try allocator.dupe(u8, adapter_id);
    errdefer allocator.free(owned_id);

    const cmake_label = cmake_path orelse "missing";
    const ninja_label = ninja_path orelse "missing";

    if (ccache_path) |cc| {
        const summary = try std.fmt.allocPrint(
            allocator,
            "ccache={s} (primary); cmake={s}; ninja={s}",
            .{ cc, cmake_label, ninja_label },
        );
        return .{ .adapter_id = owned_id, .ok = true, .summary = summary, .missing_cache_tool = false };
    }
    if (sccache_path) |sc| {
        const summary = try std.fmt.allocPrint(
            allocator,
            "sccache={s} (fallback; install ccache for direct mode + -ffile-prefix-map); cmake={s}; ninja={s}",
            .{ sc, cmake_label, ninja_label },
        );
        return .{ .adapter_id = owned_id, .ok = true, .summary = summary, .missing_cache_tool = false };
    }
    const summary = try std.fmt.allocPrint(
        allocator,
        "{s}; cmake={s}; ninja={s}",
        .{ missing_cache_tool_warning, cmake_label, ninja_label },
    );
    return .{ .adapter_id = owned_id, .ok = false, .summary = summary, .missing_cache_tool = true };
}

fn appendSpaceFlag(
    allocator: std.mem.Allocator,
    existing_opt: ?[]const u8,
    flag: []const u8,
) std.mem.Allocator.Error![]u8 {
    const existing = std.mem.trim(u8, existing_opt orelse "", " \t\r\n");
    if (existing.len == 0) {
        return allocator.dupe(u8, flag);
    }
    var it = std.mem.tokenizeAny(u8, existing, " \t\r\n");
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, flag)) {
            return allocator.dupe(u8, existing);
        }
    }
    return std.fmt.allocPrint(allocator, "{s} {s}", .{ existing, flag });
}

test "cpp detect checks CMakeLists.txt, meson.build, Makefile, compile_commands.json" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const markers = [_][]const u8{ "CMakeLists.txt", "meson.build", "Makefile", "compile_commands.json" };
    for (markers) |marker| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_abs = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
        defer gpa.free(root_abs);

        try std.testing.expect(!detect(io, root_abs));
        try tmp.dir.writeFile(io, .{ .sub_path = marker, .data = "" });
        try std.testing.expect(detect(io, root_abs));
    }
}

test "cpp policyRules keep build dirs ephemeral in_work_tree with empty seed_mode" {
    const rules = policyRules();
    try std.testing.expectEqual(@as(usize, 3), rules.len);
    const expected = [_][]const u8{ "build/", "cmake-build-*", "out/build/" };
    for (rules, expected) |rule, pat| {
        try std.testing.expectEqualStrings(pat, rule.rel_pattern);
        try std.testing.expectEqual(core.PolicyKind.ephemeral, rule.policy);
        try std.testing.expectEqual(core.Placement.in_work_tree, rule.placement);
        try std.testing.expectEqual(core.SeedMode.empty, rule.seed_mode);
        try std.testing.expectEqualStrings("adapter:cpp", rule.source_rule);
    }
}

fn makeMockExecutable(tmp_dir: std.Io.Dir, io: std.Io, rel_path: []const u8) !void {
    var f = try tmp_dir.createFile(io, rel_path, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, "#!/bin/sh\nexit 0\n");
    if (std.Io.File.Permissions.has_executable_bit) {
        try f.setPermissions(io, .fromMode(0o755));
    }
}

test "cpp buildEnv selects ccache primary, sccache fallback without prefix-map, or missing tool" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const cfg: core.AdapterConfig = .{};
    const ctx: types.AdapterContext = .{
        .repo_root = "/repo",
        .work_dir = "/ws/agent-1/work",
        .ephemeral_dir = "/ws/agent-1/eph",
        .cache_root = "/home/.metafs/cache",
        .build_jobs = 6,
        .config = &cfg,
    };

    // Case 1: ccache present (plus existing CFLAGS/CXXFLAGS preserved).
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try makeMockExecutable(tmp.dir, io, "ccache");
        try makeMockExecutable(tmp.dir, io, "sccache");
        const bin_abs = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
        defer gpa.free(bin_abs);

        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("PATH", bin_abs);
        try env.put("CFLAGS", "-O2 -Wall");
        try env.put("CXXFLAGS", "-std=c++20 -ffile-prefix-map=/ws/agent-1/work=/metafs/ws");

        var out = try buildEnv(gpa, io, &ctx, &env);
        defer out.deinit(gpa);

        try std.testing.expect(!out.missing_cache_tool);
        try std.testing.expectEqual(@as(usize, 0), out.warnings.len);
        try std.testing.expectEqualStrings("/home/.metafs/cache/ccache", out.get("CCACHE_DIR").?);
        try std.testing.expectEqualStrings("/ws/agent-1/work", out.get("CCACHE_BASEDIR").?);
        try std.testing.expectEqualStrings("true", out.get("CCACHE_NOHASHDIR").?);
        try std.testing.expectEqualStrings("pch_defines,time_macros,locale", out.get("CCACHE_SLOPPINESS").?);
        try std.testing.expectEqualStrings("ccache", out.get("CMAKE_C_COMPILER_LAUNCHER").?);
        try std.testing.expectEqualStrings("ccache", out.get("CMAKE_CXX_COMPILER_LAUNCHER").?);
        try std.testing.expectEqualStrings("6", out.get("CMAKE_BUILD_PARALLEL_LEVEL").?);
        try std.testing.expectEqualStrings("-O2 -Wall -ffile-prefix-map=/ws/agent-1/work=/metafs/ws", out.get("CFLAGS").?);
        // Existing identical prefix-map flag must not be duplicated.
        try std.testing.expectEqualStrings("-std=c++20 -ffile-prefix-map=/ws/agent-1/work=/metafs/ws", out.get("CXXFLAGS").?);
        try std.testing.expect(out.get("SCCACHE_DIR") == null);
    }

    // Case 2: only sccache present -> SCCACHE_DIRECT=false, NO -ffile-prefix-map.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try makeMockExecutable(tmp.dir, io, "sccache");
        const bin_abs = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
        defer gpa.free(bin_abs);

        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("PATH", bin_abs);
        try env.put("CFLAGS", "-O2");

        var out = try buildEnv(gpa, io, &ctx, &env);
        defer out.deinit(gpa);

        try std.testing.expect(!out.missing_cache_tool);
        try std.testing.expectEqual(@as(usize, 1), out.warnings.len);
        try std.testing.expectEqualStrings(sccache_fallback_warning, out.warnings[0]);
        try std.testing.expectEqualStrings("/home/.metafs/cache/sccache", out.get("SCCACHE_DIR").?);
        try std.testing.expectEqualStrings("false", out.get("SCCACHE_DIRECT").?);
        try std.testing.expectEqualStrings("sccache", out.get("CMAKE_C_COMPILER_LAUNCHER").?);
        try std.testing.expectEqualStrings("sccache", out.get("CMAKE_CXX_COMPILER_LAUNCHER").?);
        try std.testing.expectEqualStrings("6", out.get("CMAKE_BUILD_PARALLEL_LEVEL").?);
        try std.testing.expect(out.get("CFLAGS") == null);
        try std.testing.expect(out.get("CXXFLAGS") == null);
    }

    // Case 3: neither ccache nor sccache present -> missing_cache_tool = true.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const bin_abs = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
        defer gpa.free(bin_abs);

        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("PATH", bin_abs);

        var out = try buildEnv(gpa, io, &ctx, &env);
        defer out.deinit(gpa);

        try std.testing.expect(out.missing_cache_tool);
        try std.testing.expectEqual(@as(usize, 1), out.warnings.len);
        try std.testing.expectEqualStrings(missing_cache_tool_warning, out.warnings[0]);
        try std.testing.expectEqualStrings("6", out.get("CMAKE_BUILD_PARALLEL_LEVEL").?);
        try std.testing.expect(out.get("CMAKE_C_COMPILER_LAUNCHER") == null);
        try std.testing.expect(out.get("CFLAGS") == null);
    }
}
