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

const rules_empty = [_]core.PolicyRule{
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

const rules_warm_cow = [_]core.PolicyRule{
    .{
        .rel_pattern = ".zig-cache/",
        .policy = .ephemeral,
        .source_rule = "adapter:zig",
        .placement = .in_work_tree,
        .seed_mode = .cow_from_warm_base,
    },
    .{
        .rel_pattern = "zig-out/",
        .policy = .ephemeral,
        .source_rule = "adapter:zig",
        .placement = .in_work_tree,
        .seed_mode = .empty,
    },
};

pub const ZigWarmKeyInput = struct {
    b0_tree_sha: []const u8,
    zig_version: []const u8,
    step: []const u8 = "",
    optimize: []const u8 = "",
    target_triple: ?[]const u8 = null,
};

fn updateLenPrefixed(hasher: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, @intCast(bytes.len), .little);
    hasher.update(&len_buf);
    hasher.update(bytes);
}

pub const ZigWarmAbiKeyInput = struct {
    zig_version: []const u8,
    optimize: []const u8 = "",
    target_triple: ?[]const u8 = null,
};

fn updateOptionalNonEmpty(hasher: *std.crypto.hash.sha2.Sha256, opt: ?[]const u8) void {
    if (opt) |val| {
        if (val.len > 0) {
            hasher.update(&.{1});
            updateLenPrefixed(hasher, val);
            return;
        }
    }
    hasher.update(&.{0});
}

/// Compute a collision-free SHA-256 hex key (v2) scoped to Zig toolchain ABI.
/// Omits `b0_tree_sha` and `step` so content-addressed `.zig-cache/` entries survive across commits and steps.
pub fn computeZigWarmKeyV2(input: ZigWarmAbiKeyInput) [64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("metafs:zig-warm-key:v2\x00");
    updateLenPrefixed(&hasher, input.zig_version);
    updateLenPrefixed(&hasher, core.effectiveZigOptimize(input.optimize));
    updateOptionalNonEmpty(&hasher, input.target_triple);

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// Compute a collision-free SHA-256 hex key (v1) for Zig `warm_cache_cow` base validation.
/// Uses length-prefixed framing over every field plus an explicit presence byte for optional
/// `target_triple`.
pub fn computeZigWarmKeyV1(input: ZigWarmKeyInput) [64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("metafs:zig-warm-key:v1\x00");
    updateLenPrefixed(&hasher, input.b0_tree_sha);
    updateLenPrefixed(&hasher, input.zig_version);
    updateLenPrefixed(&hasher, input.step);
    updateLenPrefixed(&hasher, input.optimize);
    if (input.target_triple) |triple| {
        hasher.update(&.{1});
        updateLenPrefixed(&hasher, triple);
    } else {
        hasher.update(&.{0});
    }

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn detect(io: std.Io, repo_root: []const u8) bool {
    return discovery.hasAnyMarkerFile(io, repo_root, &marker_files);
}

pub fn policyRules(cfg: *const core.AdapterConfig) []const core.PolicyRule {
    return if (cfg.zig.warm_cache_cow) &rules_warm_cow else &rules_empty;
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

    const cfg_empty: core.AdapterConfig = .{ .zig = .{ .warm_cache_cow = false } };
    const r_empty = policyRules(&cfg_empty);
    try std.testing.expectEqual(@as(usize, 2), r_empty.len);
    try std.testing.expectEqualStrings(".zig-cache/", r_empty[0].rel_pattern);
    try std.testing.expectEqualStrings("zig-out/", r_empty[1].rel_pattern);
    for (r_empty) |rule| {
        try std.testing.expectEqual(core.PolicyKind.ephemeral, rule.policy);
        try std.testing.expectEqual(core.Placement.in_work_tree, rule.placement);
        try std.testing.expectEqual(core.SeedMode.empty, rule.seed_mode);
        try std.testing.expectEqualStrings("adapter:zig", rule.source_rule);
    }

    const cfg_default: core.AdapterConfig = .{};
    const r_default = policyRules(&cfg_default);
    try std.testing.expectEqual(@as(usize, 2), r_default.len);
    try std.testing.expectEqual(core.SeedMode.cow_from_warm_base, r_default[0].seed_mode);
    try std.testing.expectEqual(core.SeedMode.empty, r_default[1].seed_mode);

    const cfg_warm: core.AdapterConfig = .{ .zig = .{ .warm_cache_cow = true } };
    const r_warm = policyRules(&cfg_warm);
    try std.testing.expectEqual(@as(usize, 2), r_warm.len);
    try std.testing.expectEqual(core.SeedMode.cow_from_warm_base, r_warm[0].seed_mode);
    try std.testing.expectEqual(core.SeedMode.empty, r_warm[1].seed_mode);

    const ctx: types.AdapterContext = .{
        .repo_root = "/repo",
        .work_dir = "/ws/z1/work",
        .ephemeral_dir = "/ws/z1/eph",
        .cache_root = "/cache",
        .build_jobs = 4,
        .config = &cfg_empty,
    };
    var out = try buildEnv(gpa, &ctx);
    defer out.deinit(gpa);

    try std.testing.expect(!out.missing_cache_tool);
    try std.testing.expectEqualStrings("/cache/zig-global", out.get("ZIG_GLOBAL_CACHE_DIR").?);
    try std.testing.expectEqualStrings("/ws/z1/work/.zig-cache", out.get("ZIG_LOCAL_CACHE_DIR").?);
}

test "computeZigWarmKeyV1 is deterministic and sensitive to every field" {
    const base_in: ZigWarmKeyInput = .{
        .b0_tree_sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .zig_version = "0.16.0",
        .step = "check",
        .optimize = "Debug",
        .target_triple = null,
    };
    const k_base = computeZigWarmKeyV1(base_in);
    const k_same = computeZigWarmKeyV1(base_in);
    try std.testing.expectEqualStrings(&k_base, &k_same);

    var mod = base_in;
    mod.b0_tree_sha = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    try std.testing.expect(!std.mem.eql(u8, &k_base, &computeZigWarmKeyV1(mod)));

    mod = base_in;
    mod.zig_version = "0.16.1";
    try std.testing.expect(!std.mem.eql(u8, &k_base, &computeZigWarmKeyV1(mod)));

    mod = base_in;
    mod.step = "test";
    try std.testing.expect(!std.mem.eql(u8, &k_base, &computeZigWarmKeyV1(mod)));

    mod = base_in;
    mod.optimize = "ReleaseSafe";
    try std.testing.expect(!std.mem.eql(u8, &k_base, &computeZigWarmKeyV1(mod)));

    mod = base_in;
    mod.target_triple = "";
    try std.testing.expect(!std.mem.eql(u8, &k_base, &computeZigWarmKeyV1(mod)));

    mod = base_in;
    mod.target_triple = "x86_64-linux-musl";
    try std.testing.expect(!std.mem.eql(u8, &k_base, &computeZigWarmKeyV1(mod)));
}

test "computeZigWarmKeyV2 normalizes default Debug and null/empty target while isolating ABI axes" {
    const k_default = computeZigWarmKeyV2(.{ .zig_version = "0.16.0" });
    const k_debug = computeZigWarmKeyV2(.{ .zig_version = "0.16.0", .optimize = "Debug", .target_triple = "" });
    try std.testing.expectEqualStrings(&k_default, &k_debug);

    const k_rel = computeZigWarmKeyV2(.{ .zig_version = "0.16.0", .optimize = "ReleaseSafe" });
    try std.testing.expect(!std.mem.eql(u8, &k_default, &k_rel));

    const k_ver = computeZigWarmKeyV2(.{ .zig_version = "0.16.1", .optimize = "Debug" });
    try std.testing.expect(!std.mem.eql(u8, &k_default, &k_ver));

    const k_tgt = computeZigWarmKeyV2(.{ .zig_version = "0.16.0", .optimize = "Debug", .target_triple = "x86_64-linux-musl" });
    try std.testing.expect(!std.mem.eql(u8, &k_default, &k_tgt));
}
