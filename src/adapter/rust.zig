//! Rust language adapter (DESIGN.md §6.2, calibrated by M0 + CoW mini-bench).
//! - Keeps `target/` `in_work_tree` (100% fresh vs 23% external on offline bench).
//! - Forces `CARGO_INCREMENTAL=0` (sccache 0.15.0 hard-fails rc=101 if 1).
//! - Only injects `RUSTC_WRAPPER=sccache` when `!cfg.rust.warm_target_cow` and `sccache` exists,
//!   with an honest warning about 0%/low cross-path reuse.
//! - Computes SHA-256 warm-base key over `(b0_tree_sha, Cargo.lock, rustc_version)`.

const std = @import("std");
const core = @import("core");
const types = @import("env_types.zig");
const discovery = @import("tool_discovery.zig");

pub const adapter_id: []const u8 = "rust";
pub const encoded_rustflags_sep: u8 = 0x1f;
pub const sccache_low_reuse_warning: []const u8 =
    "rust warm_target_cow=false: per-workspace CARGO_TARGET_DIR yields low/0% cross-path sccache reuse";
pub const sccache_missing_warning: []const u8 =
    "rust warm_target_cow=false and sccache not found in PATH: Rust builds will not share a cross-path cache";

const marker_files = [_][]const u8{"Cargo.toml"};

const rules_empty = [_]core.PolicyRule{
    .{
        .rel_pattern = "target/",
        .policy = .ephemeral,
        .source_rule = "adapter:rust",
        .placement = .in_work_tree,
        .seed_mode = .empty,
    },
};

const rules_warm_cow = [_]core.PolicyRule{
    .{
        .rel_pattern = "target/",
        .policy = .ephemeral,
        .source_rule = "adapter:rust",
        .placement = .in_work_tree,
        .seed_mode = .cow_from_warm_base,
    },
};

pub fn detect(io: std.Io, repo_root: []const u8) bool {
    return discovery.hasAnyMarkerFile(io, repo_root, &marker_files);
}

pub fn policyRules(cfg: *const core.AdapterConfig) []const core.PolicyRule {
    return if (cfg.rust.warm_target_cow) &rules_warm_cow else &rules_empty;
}

pub fn buildEnv(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    ctx: *const types.AdapterContext,
    base_environ_opt: ?*const std.process.Environ.Map,
) std.mem.Allocator.Error!types.OwnedAdapterEnv {
    const env_map = base_environ_opt orelse ctx.environ_map;

    var builder: types.EnvListBuilder = .{};
    errdefer builder.deinit(allocator);

    const cargo_home = try std.Io.Dir.path.join(allocator, &.{ ctx.cache_root, "cargo-home" });
    try builder.putOwnedValue(allocator, "CARGO_HOME", cargo_home);
    try builder.putDupe(allocator, "CARGO_INCREMENTAL", "0");

    const cargo_target = try std.Io.Dir.path.join(allocator, &.{ ctx.work_dir, "target" });
    try builder.putOwnedValue(allocator, "CARGO_TARGET_DIR", cargo_target);

    const jobs_str = try std.fmt.allocPrint(allocator, "{d}", .{@max(1, ctx.build_jobs)});
    try builder.putOwnedValue(allocator, "CARGO_BUILD_JOBS", jobs_str);

    const remap_flag = try std.fmt.allocPrint(allocator, "--remap-path-prefix={s}=/metafs/ws", .{ctx.work_dir});
    defer allocator.free(remap_flag);
    const merged_flags = try mergeEncodedRustflags(allocator, env_map, remap_flag);
    try builder.putOwnedValue(allocator, "CARGO_ENCODED_RUSTFLAGS", merged_flags);

    if (!ctx.config.rust.warm_target_cow) {
        const sccache_path = if (io) |i| try discovery.findToolInPath(allocator, i, env_map, "sccache") else null;
        defer if (sccache_path) |p| allocator.free(p);

        if (sccache_path != null) {
            const sccache_dir = try std.Io.Dir.path.join(allocator, &.{ ctx.cache_root, "sccache" });
            try builder.putOwnedValue(allocator, "SCCACHE_DIR", sccache_dir);
            try builder.putDupe(allocator, "RUSTC_WRAPPER", "sccache");
            try builder.addWarningDupe(allocator, sccache_low_reuse_warning);
        } else {
            try builder.addWarningDupe(allocator, sccache_missing_warning);
        }
    }

    return builder.toOwnedAdapterEnv(allocator, false);
}

/// Compute a collision-free SHA-256 hex key for Rust `warm_target_cow` base validation.
/// Uses length-prefixed framing with an explicit presence tag for `Cargo.lock` so distinct
/// `(b0_tree_sha, cargo_lock_bytes_opt, rustc_version)` tuples never collide.
pub fn computeRustWarmKey(
    allocator: std.mem.Allocator,
    b0_tree_sha: []const u8,
    cargo_lock_bytes_opt: ?[]const u8,
    rustc_version: []const u8,
) [64]u8 {
    _ = allocator;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("metafs:rust-warm-key:v1\x00");
    updateLenPrefixed(&hasher, b0_tree_sha);
    if (cargo_lock_bytes_opt) |lock_bytes| {
        hasher.update(&.{1});
        updateLenPrefixed(&hasher, lock_bytes);
    } else {
        hasher.update(&.{0});
    }
    updateLenPrefixed(&hasher, rustc_version);

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn updateLenPrefixed(hasher: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, @intCast(bytes.len), .little);
    hasher.update(&len_buf);
    hasher.update(bytes);
}

fn mergeEncodedRustflags(
    allocator: std.mem.Allocator,
    env_map_opt: ?*const std.process.Environ.Map,
    remap_flag: []const u8,
) std.mem.Allocator.Error![]u8 {
    var tokens: std.ArrayList([]const u8) = .empty;
    defer tokens.deinit(allocator);

    var already_present = false;
    if (env_map_opt) |env_map| {
        if (env_map.get("CARGO_ENCODED_RUSTFLAGS")) |enc| {
            var it = std.mem.splitScalar(u8, enc, encoded_rustflags_sep);
            while (it.next()) |tok| {
                if (tok.len == 0) continue;
                if (std.mem.eql(u8, tok, remap_flag)) already_present = true;
                try tokens.append(allocator, tok);
            }
        } else if (env_map.get("RUSTFLAGS")) |rf| {
            var it = std.mem.tokenizeAny(u8, rf, " \t\r\n");
            while (it.next()) |tok| {
                if (std.mem.eql(u8, tok, remap_flag)) already_present = true;
                try tokens.append(allocator, tok);
            }
        }
    }

    if (!already_present) {
        try tokens.append(allocator, remap_flag);
    }

    var total_len: usize = 0;
    for (tokens.items, 0..) |tok, idx| {
        if (idx > 0) total_len += 1;
        total_len += tok.len;
    }

    const out = try allocator.alloc(u8, total_len);
    var pos: usize = 0;
    for (tokens.items, 0..) |tok, idx| {
        if (idx > 0) {
            out[pos] = encoded_rustflags_sep;
            pos += 1;
        }
        @memcpy(out[pos .. pos + tok.len], tok);
        pos += tok.len;
    }
    return out;
}

pub fn healthCheck(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_environ_opt: ?*const std.process.Environ.Map,
) std.mem.Allocator.Error!types.AdapterHealthReport {
    const cargo_path = try discovery.findToolInPath(allocator, io, base_environ_opt, "cargo");
    defer if (cargo_path) |p| allocator.free(p);
    const rustc_path = try discovery.findToolInPath(allocator, io, base_environ_opt, "rustc");
    defer if (rustc_path) |p| allocator.free(p);
    const sccache_path = try discovery.findToolInPath(allocator, io, base_environ_opt, "sccache");
    defer if (sccache_path) |p| allocator.free(p);

    const owned_id = try allocator.dupe(u8, adapter_id);
    errdefer allocator.free(owned_id);

    const ok = cargo_path != null and rustc_path != null;
    const summary = try std.fmt.allocPrint(
        allocator,
        "cargo={s}; rustc={s}; sccache={s}",
        .{ cargo_path orelse "missing", rustc_path orelse "missing", sccache_path orelse "missing" },
    );
    return .{ .adapter_id = owned_id, .ok = ok, .summary = summary, .missing_cache_tool = false };
}

test "rust detect and policyRules reflect warm_target_cow" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_abs = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(root_abs);

    try std.testing.expect(!detect(io, root_abs));
    try tmp.dir.writeFile(io, .{ .sub_path = "Cargo.toml", .data = "[package]\nname = \"demo\"\n" });
    try std.testing.expect(detect(io, root_abs));

    const cfg_empty: core.AdapterConfig = .{ .rust = .{ .warm_target_cow = false } };
    const r_empty = policyRules(&cfg_empty);
    try std.testing.expectEqual(@as(usize, 1), r_empty.len);
    try std.testing.expectEqualStrings("target/", r_empty[0].rel_pattern);
    try std.testing.expectEqual(core.Placement.in_work_tree, r_empty[0].placement);
    try std.testing.expectEqual(core.SeedMode.empty, r_empty[0].seed_mode);

    const cfg_warm: core.AdapterConfig = .{ .rust = .{ .warm_target_cow = true } };
    const r_warm = policyRules(&cfg_warm);
    try std.testing.expectEqual(@as(usize, 1), r_warm.len);
    try std.testing.expectEqual(core.Placement.in_work_tree, r_warm[0].placement);
    try std.testing.expectEqual(core.SeedMode.cow_from_warm_base, r_warm[0].seed_mode);
}

test "rust buildEnv merges CARGO_ENCODED_RUSTFLAGS with 0x1f and handles sccache vs warm_target_cow" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var f = try tmp.dir.createFile(io, "sccache", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/bin/sh\nexit 0\n");
        if (std.Io.File.Permissions.has_executable_bit) {
            try f.setPermissions(io, .fromMode(0o755));
        }
    }
    const bin_abs = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(bin_abs);

    // 1. Existing CARGO_ENCODED_RUSTFLAGS preserved + warm_target_cow=false + sccache present.
    {
        const cfg: core.AdapterConfig = .{ .rust = .{ .warm_target_cow = false } };
        const ctx: types.AdapterContext = .{
            .repo_root = "/repo",
            .work_dir = "/ws/r1/work",
            .ephemeral_dir = "/ws/r1/eph",
            .cache_root = "/cache",
            .build_jobs = 4,
            .config = &cfg,
        };
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("PATH", bin_abs);
        try env.put("CARGO_ENCODED_RUSTFLAGS", "-C\x1ftarget-cpu=native");
        try env.put("RUSTFLAGS", "-D warnings");

        var out = try buildEnv(gpa, io, &ctx, &env);
        defer out.deinit(gpa);

        try std.testing.expectEqualStrings("/cache/cargo-home", out.get("CARGO_HOME").?);
        try std.testing.expectEqualStrings("0", out.get("CARGO_INCREMENTAL").?);
        try std.testing.expectEqualStrings("/ws/r1/work/target", out.get("CARGO_TARGET_DIR").?);
        try std.testing.expectEqualStrings("4", out.get("CARGO_BUILD_JOBS").?);
        try std.testing.expectEqualStrings(
            "-C\x1ftarget-cpu=native\x1f--remap-path-prefix=/ws/r1/work=/metafs/ws",
            out.get("CARGO_ENCODED_RUSTFLAGS").?,
        );
        try std.testing.expectEqualStrings("sccache", out.get("RUSTC_WRAPPER").?);
        try std.testing.expectEqualStrings("/cache/sccache", out.get("SCCACHE_DIR").?);
        try std.testing.expectEqual(@as(usize, 1), out.warnings.len);
        try std.testing.expectEqualStrings(sccache_low_reuse_warning, out.warnings[0]);
    }

    // 2. Fallback from space-separated RUSTFLAGS + warm_target_cow=true omits RUSTC_WRAPPER.
    {
        const cfg: core.AdapterConfig = .{ .rust = .{ .warm_target_cow = true } };
        const ctx: types.AdapterContext = .{
            .repo_root = "/repo",
            .work_dir = "/ws/r2/work",
            .ephemeral_dir = "/ws/r2/eph",
            .cache_root = "/cache",
            .build_jobs = 8,
            .config = &cfg,
        };
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("PATH", bin_abs);
        try env.put("RUSTFLAGS", "-D warnings --cfg foo");

        var out = try buildEnv(gpa, io, &ctx, &env);
        defer out.deinit(gpa);

        try std.testing.expectEqualStrings("0", out.get("CARGO_INCREMENTAL").?);
        try std.testing.expectEqualStrings(
            "-D\x1fwarnings\x1f--cfg\x1ffoo\x1f--remap-path-prefix=/ws/r2/work=/metafs/ws",
            out.get("CARGO_ENCODED_RUSTFLAGS").?,
        );
        try std.testing.expect(out.get("RUSTC_WRAPPER") == null);
        try std.testing.expect(out.get("SCCACHE_DIR") == null);
        try std.testing.expectEqual(@as(usize, 0), out.warnings.len);
    }

    // 3. warm_target_cow=false with no sccache warns honestly and omits RUSTC_WRAPPER.
    {
        const cfg: core.AdapterConfig = .{ .rust = .{ .warm_target_cow = false } };
        const ctx: types.AdapterContext = .{
            .repo_root = "/repo",
            .work_dir = "/ws/r3/work",
            .ephemeral_dir = "/ws/r3/eph",
            .cache_root = "/cache",
            .build_jobs = 2,
            .config = &cfg,
        };
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("PATH", "/nonexistent-metafs-empty-bin");

        var out = try buildEnv(gpa, io, &ctx, &env);
        defer out.deinit(gpa);

        try std.testing.expect(out.get("RUSTC_WRAPPER") == null);
        try std.testing.expectEqual(@as(usize, 1), out.warnings.len);
        try std.testing.expectEqualStrings(sccache_missing_warning, out.warnings[0]);
    }
}

test "computeRustWarmKey changes on every input field and distinguishes null vs empty lock" {
    const gpa = std.testing.allocator;
    const base = computeRustWarmKey(gpa, "tree_aaa", "lock_v1", "rustc 1.95.0");
    const same = computeRustWarmKey(gpa, "tree_aaa", "lock_v1", "rustc 1.95.0");
    const diff_tree = computeRustWarmKey(gpa, "tree_bbb", "lock_v1", "rustc 1.95.0");
    const diff_lock = computeRustWarmKey(gpa, "tree_aaa", "lock_v2", "rustc 1.95.0");
    const null_lock = computeRustWarmKey(gpa, "tree_aaa", null, "rustc 1.95.0");
    const empty_lock = computeRustWarmKey(gpa, "tree_aaa", "", "rustc 1.95.0");
    const diff_rustc = computeRustWarmKey(gpa, "tree_aaa", "lock_v1", "rustc 1.96.0");

    try std.testing.expectEqualStrings(&base, &same);
    try std.testing.expect(!std.mem.eql(u8, &base, &diff_tree));
    try std.testing.expect(!std.mem.eql(u8, &base, &diff_lock));
    try std.testing.expect(!std.mem.eql(u8, &base, &null_lock));
    try std.testing.expect(!std.mem.eql(u8, &null_lock, &empty_lock));
    try std.testing.expect(!std.mem.eql(u8, &base, &diff_rustc));

    for (base) |ch| {
        try std.testing.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'));
    }
}
