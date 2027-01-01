//! External compiler E2E tests using declarative `warm_dirs` (language-agnostic v2.0.0).
//! Executed via `zig build test-toolchains` (kept outside default `zig build test` so routine test runs stay fast).

const std = @import("std");
const core = @import("core");
const git = @import("git");
const hmod = @import("harness.zig");
const Harness = hmod.Harness;
const parseJsonTree = hmod.parseJsonTree;
const runMetafsSubproc = hmod.runMetafsSubproc;
const Dir = std.Io.Dir;

test "E2E Toolchain Zig: declarative warm_dirs, sys warm, lazy CoW seed, anti-stale rebuild/restore, and gc purge" {
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();
    if (std.c.getenv("PATH")) |p| try h.env_map.put("PATH", std.mem.span(p));
    if (std.c.getenv("HOME")) |home_ptr| try h.env_map.put("HOME", std.mem.span(home_ptr));

    const build_zig =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const exe = b.addExecutable(.{
        \\        .name = "demo",
        \\        .root_module = b.createModule(.{
        \\            .root_source_file = b.path("src/main.zig"),
        \\            .target = target,
        \\        }),
        \\    });
        \\    b.installArtifact(exe);
        \\}
        \\
    ;
    const main_v1 =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    var buf: [64]u8 = undefined;
        \\    var w: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buf);
        \\    try w.interface.writeAll("BUILD_V1\n");
        \\    try w.flush();
        \\}
        \\
    ;
    const main_v2 =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    var buf: [64]u8 = undefined;
        \\    var w: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buf);
        \\    try w.interface.writeAll("BUILD_V2\n");
        \\    try w.flush();
        \\}
        \\
    ;

    try h.writeFile(h.repo_root, "build.zig", build_zig);
    try h.writeFile(h.repo_root, "src/main.zig", main_v1);
    try h.writeFile(h.repo_root, ".metafs.json", "{\"version\":2,\"warm_dirs\":[{\"path\":\".zig-cache\",\"exclude\":[\"tmp/\"]}],\"exclude_dirs\":[\"zig-out/\"]}");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "build.zig", "src/main.zig", ".metafs.json" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "zig v2 warm demo",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "sys", "warm", "--json", "--", "zig", "build",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    var ws_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "zws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        ws_path = try gpa.dupe(u8, d.get("work_path").?.string);
        try std.testing.expectEqualStrings("hit", d.get("warm_cache").?.array.items[0].object.get("status").?.string);
    }
    defer gpa.free(ws_path);

    const bin_path = try Dir.path.join(gpa, &.{ ws_path, "zig-out/bin/demo" });
    defer gpa.free(bin_path);
    for ([_]struct { src: ?[]const u8, restore: bool, expected: []const u8 }{
        .{ .src = null, .restore = false, .expected = "BUILD_V1\n" },
        .{ .src = main_v2, .restore = false, .expected = "BUILD_V2\n" },
        .{ .src = null, .restore = true, .expected = "BUILD_V1\n" },
    }) |step| {
        if (step.src) |code| try h.writeFile(ws_path, "src/main.zig", code);
        if (step.restore) {
            const rr = try h.runCli(&.{ "metafs", "restore", "zws", "zws@base", "--discard-changes", "--json" });
            defer gpa.free(rr.stdout);
            defer gpa.free(rr.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, rr.code);
        }
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "zws", "--", "zig", "build" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        const run_res = try std.process.run(gpa, h.io, .{ .argv = &.{bin_path} });
        defer gpa.free(run_res.stdout);
        defer gpa.free(run_res.stderr);
        try std.testing.expectEqualStrings(step.expected, run_res.stdout);
    }

    // Purge warm cache succeeds cleanly.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--purge-warm-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
}

test "E2E Toolchain Rust: declarative warm_dirs, offline cargo build/test, lazy CoW seed, and gc purge" {
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();
    if (std.c.getenv("PATH")) |p| try h.env_map.put("PATH", std.mem.span(p));
    if (std.c.getenv("HOME")) |home_ptr| try h.env_map.put("HOME", std.mem.span(home_ptr));

    try h.writeFile(h.repo_root, "Cargo.toml",
        \\[package]
        \\name = "warmv2"
        \\version = "0.1.0"
        \\edition = "2021"
    );
    try h.writeFile(h.repo_root, "src/lib.rs", "pub fn val() -> u32 { 7 }\n#[test] fn t() { assert_eq!(val(), 7); }\n");
    try h.writeFile(h.repo_root, ".metafs.json", "{\"version\":2,\"warm_dirs\":[{\"path\":\"target\",\"exclude\":[\"debug/incremental/\"]}]}");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "Cargo.toml", "src/lib.rs", ".metafs.json" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "rust v2 warm demo",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "sys", "warm", "--json", "--", "cargo", "test", "--offline", "--no-run",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    var rws_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "rws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        rws_path = try gpa.dupe(u8, d.get("work_path").?.string);
        try std.testing.expectEqualStrings("hit", d.get("warm_cache").?.array.items[0].object.get("status").?.string);
    }
    defer gpa.free(rws_path);
    try std.testing.expect(h.fileExists(rws_path, "target/debug"));
    try std.testing.expect(!h.fileExists(rws_path, "target/debug/incremental"));

    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "rws", "--git-shim=readonly", "--", "cargo", "test", "--offline",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--purge-warm-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
}
