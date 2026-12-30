//! Fast E2E adapter config, env formats, --strict-cache, and doctor adapters tests (no external compiler builds).
//! Real `zig build` and offline Rust `cargo build` warm-target tests live in `toolchain_heavy_test.zig` (`zig build test-toolchains`).

const std = @import("std");
const core = @import("core");
const git = @import("git");
const hmod = @import("harness.zig");
const Harness = hmod.Harness;
const parseJsonTree = hmod.parseJsonTree;
const expectCliErrorCode = hmod.expectCliErrorCode;
const Dir = std.Io.Dir;

test "E2E Adapters & Env: config, env formats, --strict-cache, and doctor adapters" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".claude/secret.txt", "ignore-me\n");
    try h.writeFile(h.repo_root, "CMakeLists.txt", "cmake_minimum_required(VERSION 3.20)\n");
    try h.writeFile(h.repo_root, "build.zig", "");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "CMakeLists.txt", "build.zig" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "adapter markers",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "init", "--adapters", "bogus", "--json" }, .usage_or_config, "UNKNOWN_ADAPTER");
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "zig,cpp", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const arr = j.value.object.get("data").?.object.get("default_adapters").?.array;
        try std.testing.expectEqual(@as(usize, 2), arr.items.len);
        try std.testing.expectEqualStrings("cpp", arr.items[0].string);
        try std.testing.expectEqualStrings("zig", arr.items[1].string);
    }

    const ext_cfg_path = try Dir.path.join(gpa, &.{ h.metafs_home, "ext.metafs.json" });
    defer gpa.free(ext_cfg_path);
    try Dir.cwd().writeFile(h.io, .{
        .sub_path = ext_cfg_path,
        .data = "{\"version\":1,\"paths\":{\"seed_include\":[\".env.local\"],\"ephemeral_exclude\":[]}}",
    });
    const ext_cfg_z = try gpa.dupeZ(u8, ext_cfg_path);
    defer gpa.free(ext_cfg_z);
    var ws_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "zws", "--config", ext_cfg_z, "--exclude", ".claude", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        ws_path = try gpa.dupe(u8, data.get("work_path").?.string);
        try std.testing.expectEqual(@as(i64, 1), data.get("seed_files_count").?.integer);
    }
    defer gpa.free(ws_path);
    try std.testing.expect(!h.fileExists(h.repo_root, ".metafs.json"));
    try std.testing.expect(!h.fileExists(ws_path, ".claude"));
    try std.testing.expect(h.fileExists(ws_path, ".env.local"));

    {
        const r = try h.runCli(&.{ "metafs", "env", "zws", "--format", "dotenv", "--jobs", "2" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "METAFS_BUILD_JOBS=2") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "ZIG_LOCAL_CACHE_DIR=") != null);
    }
    {
        const r = try h.runCli(&.{ "metafs", "env", "zws", "--format", "sh", "--jobs", "3" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "export METAFS_BUILD_JOBS='3'") != null);
    }
    {
        const r = try h.runCli(&.{ "metafs", "env", "zws", "--format", "json", "--jobs", "4" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("4", j.value.object.get("METAFS_BUILD_JOBS").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "env", "zws", "--json", "--jobs", "2" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("2", j.value.object.get("data").?.object.get("env").?.object.get("METAFS_BUILD_JOBS").?.string);
    }

    const empty_bin = try Dir.path.join(gpa, &.{ h.metafs_home, "empty_bin" });
    defer gpa.free(empty_bin);
    try Dir.cwd().createDirPath(h.io, empty_bin);
    const old_path = try gpa.dupe(u8, h.env_map.get("PATH").?);
    defer gpa.free(old_path);
    try h.env_map.put("PATH", empty_bin);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "env", "zws", "--strict-cache", "--json" }, .env_missing, "CACHE_TOOL_MISSING");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "exec", "zws", "--strict-cache", "--json", "--", "true" }, .env_missing, "CACHE_TOOL_MISSING");
    try h.env_map.put("PATH", old_path);

    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const adapters = j.value.object.get("data").?.object.get("adapters").?.array;
        try std.testing.expectEqual(@as(usize, 2), adapters.items.len);
        try std.testing.expectEqualStrings("cpp", adapters.items[0].object.get("adapter_id").?.string);
        try std.testing.expectEqualStrings("zig", adapters.items[1].object.get("adapter_id").?.string);
    }

    // Dual-layer config: `.metafs/config.json` overrides `.metafs.json` without dirtying host git status.
    try h.writeFile(h.repo_root, ".metafs.json", "{\"version\":1,\"adapters\":{\"enabled\":[\"zig\"],\"zig\":{\"warm_cache_cow\":true}}}");
    {
        var r_add = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", ".metafs.json" }, false);
        defer r_add.deinit(gpa);
        var r_ci = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "add shared metafs config",
        }, false);
        defer r_ci.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_ci.exit_code);
    }
    try h.writeFile(h.repo_root, ".metafs/config.json", "{\"adapters\":{\"zig\":{\"warm_cache_cow\":false}}}");
    {
        const r = try h.runCli(&.{ "metafs", "create", "local-override", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const wc = j.value.object.get("data").?.object.get("warm_cache").?.object;
        try std.testing.expectEqualStrings("disabled", wc.get("zig").?.object.get("status").?.string);
        try std.testing.expectEqualStrings("config_disabled", wc.get("zig").?.object.get("reason").?.string);
    }
    {
        var gs = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "status", "--porcelain" }, false);
        defer gs.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gs.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, gs.stdout, ".metafs") == null);
    }
}
