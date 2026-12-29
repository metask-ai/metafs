//! External compiler E2E tests (`zig build` anti-stale incremental build and offline Rust `warm_target_cow`).
//! Executed via `zig build test-toolchains` (kept outside default `zig build test` so routine test runs stay fast).

const std = @import("std");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const cli = @import("cli");
const hmod = @import("harness.zig");
const Harness = hmod.Harness;
const parseJsonTree = hmod.parseJsonTree;
const assertV2OkEnvelope = hmod.assertV2OkEnvelope;
const countFilesInDir = hmod.countFilesInDir;
const expectCliErrorCode = hmod.expectCliErrorCode;
const Dir = std.Io.Dir;
const Io = std.Io;

test "E2E Toolchain Zig: real zig build -> edit -> rebuild -> restore -> rebuild anti-stale binary" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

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
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "build.zig", "src/main.zig" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "zig demo v1",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "zig", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ws_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "zws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_path = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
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
        const r = try h.runCli(&.{ "metafs", "exec", "zws", "--", "zig", "build" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const run_res = try std.process.run(gpa, h.io, .{ .argv = &.{bin_path} });
        defer gpa.free(run_res.stdout);
        defer gpa.free(run_res.stderr);
        try std.testing.expectEqualStrings(step.expected, run_res.stdout);
    }
}

test "E2E Toolchain Rust: unified offline Rust warm_target_cow, release anti-poisoning, read-only dry-run, RUSTFLAGS mismatch, and concurrent gc --purge-warm-cache" {
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();
    if (std.c.getenv("PATH")) |p| try h.env_map.put("PATH", std.mem.span(p));
    if (std.c.getenv("HOME")) |home_ptr| try h.env_map.put("HOME", std.mem.span(home_ptr));

    try h.writeFile(h.repo_root, "Cargo.toml",
        \\[package]
        \\name = "warmunified"
        \\version = "0.1.0"
        \\edition = "2021"
        \\
    );
    try h.writeFile(h.repo_root, "src/main.rs", "fn main() { println!(\"V1_CLEAN\"); }\n");
    {
        const lock_res = try std.process.run(gpa, h.io, .{
            .argv = &.{ "cargo", "generate-lockfile", "--offline" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
        });
        defer gpa.free(lock_res.stdout);
        defer gpa.free(lock_res.stderr);
        try std.testing.expectEqual(@as(u8, 0), lock_res.term.exited);
    }
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "Cargo.toml", "Cargo.lock", "src/main.rs" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "unified rust warm crate",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "rust", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const cfg_path = try Dir.path.join(gpa, &.{ h.metafs_home, "rust-warm-unified.json" });
    defer gpa.free(cfg_path);
    try Dir.cwd().writeFile(h.io, .{
        .sub_path = cfg_path,
        .data = "{\"version\":1,\"adapters\":{\"enabled\":[\"rust\"],\"rust\":{\"warm_target_cow\":true,\"warm_profile\":\"release\"}}}",
    });
    const cfg_z = try gpa.dupeZ(u8, cfg_path);
    defer gpa.free(cfg_z);

    var w1_id: []u8 = undefined;
    var w1_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "w1", "--config", cfg_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        w1_id = try gpa.dupe(u8, d.get("node_id").?.string);
        w1_path = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(w1_id);
    defer gpa.free(w1_path);

    {
        const r = try h.runCli(&.{ "metafs", "env", "w1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const env_obj = j.value.object.get("data").?.object.get("env").?.object;
        try std.testing.expect(env_obj.get("CARGO_HOME") == null);
        try std.testing.expect(env_obj.get("CARGO_ENCODED_RUSTFLAGS") == null);
        try std.testing.expect(env_obj.get("RUSTC_WRAPPER") == null);
    }

    const obj_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git", "objects" });
    defer gpa.free(obj_dir);
    try h.writeFile(w1_path, "src/main.rs", "fn main() { println!(\"V2_POISON\"); }\n");
    {
        const r = try h.runCli(&.{ "metafs", "exec", "w1", "--", "cargo", "build", "--offline", "--profile", "release" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const objs_before_dirty = try countFilesInDir(gpa, h.io, obj_dir);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "warm", "w1", "--offline", "--dry-run", "--json" }, .state_conflict, "DIRTY_WORKTREE");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "warm", "w1", "--json" }, .state_conflict, "DIRTY_WORKTREE");
    try std.testing.expectEqual(objs_before_dirty, try countFilesInDir(gpa, h.io, obj_dir));

    {
        const r = try h.runCli(&.{ "metafs", "restore", "w1", "w1@base", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.writeFile(w1_path, "target/POISONED.txt", "stale\n");
    const objs_before_clean = try countFilesInDir(gpa, h.io, obj_dir);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "w1", "--offline", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        try std.testing.expectEqualStrings("release", j.value.object.get("data").?.object.get("profile").?.string);
    }
    try std.testing.expectEqual(objs_before_clean, try countFilesInDir(gpa, h.io, obj_dir));
    const repo_store = try h.repoStorePath(gpa);
    defer gpa.free(repo_store);
    try std.testing.expect(!h.fileExists(repo_store, "warm/rust-warm-target"));

    var cache_dir: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "w1", "--offline", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys warm");
        try std.testing.expectEqualStrings("metafs_warm_clean_b0_build", data.get("provenance").?.string);
        try std.testing.expectEqualStrings("release", data.get("profile").?.string);
        cache_dir = try gpa.dupe(u8, data.get("cache_dir").?.string);
    }
    defer gpa.free(cache_dir);
    try std.testing.expect(!h.fileExists(cache_dir, "target/POISONED.txt"));
    {
        const manifest_raw = try h.readFile(cache_dir, "manifest.json");
        defer gpa.free(manifest_raw);
        var mj = try parseJsonTree(gpa, manifest_raw);
        defer mj.deinit();
        try std.testing.expectEqualStrings("metafs_warm_clean_b0_build", mj.value.object.get("provenance").?.string);
    }
    var w2_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "w2", "--config", cfg_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("rust_warm_seeded").?.bool);
        w2_path = try gpa.dupe(u8, data.get("work_path").?.string);
    }
    defer gpa.free(w2_path);
    {
        const cargo_res = try std.process.run(gpa, h.io, .{
            .argv = &.{ test_bin, "exec", "w2", "--", "cargo", "build", "--offline", "--profile", "release" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
        });
        defer gpa.free(cargo_res.stdout);
        defer gpa.free(cargo_res.stderr);
        try std.testing.expectEqual(@as(u8, 0), cargo_res.term.exited);
        try std.testing.expect(std.mem.indexOf(u8, cargo_res.stderr, "Compiling warmunified") == null);
    }
    {
        const bin_path = try Dir.path.join(gpa, &.{ w2_path, "target/release/warmunified" });
        defer gpa.free(bin_path);
        const run_res = try std.process.run(gpa, h.io, .{ .argv = &.{bin_path} });
        defer gpa.free(run_res.stdout);
        defer gpa.free(run_res.stderr);
        try std.testing.expectEqual(@as(u8, 0), run_res.term.exited);
        try std.testing.expectEqualStrings("V1_CLEAN\n", run_res.stdout);
    }
    {
        var rf_env = try h.env_map.clone(gpa);
        defer rf_env.deinit();
        try rf_env.put("RUSTFLAGS", "-C opt-level=1");
        const r = try std.process.run(gpa, h.io, .{
            .argv = &.{ test_bin, "create", "w3", "--config", cfg_z, "--json" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &rf_env,
        });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(@as(u8, 0), r.term.exited);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("data").?.object.get("rust_warm_seeded").?.bool);
    }

    const tmp_sentinel_rel = "warm/rust-warm-target/.tmp-active-test/sentinel.txt";
    try h.writeFile(repo_store, tmp_sentinel_rel, "live-warm\n");
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    const locks_dir = try h.projectLocksDir(gpa);
    defer gpa.free(locks_dir);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    const rlocks_dir = try h.resourcesLocksDir(gpa);
    defer gpa.free(rlocks_dir);
    var rdb = try store.Db.openFile(rdb_z);
    defer rdb.close();
    try rdb.initHostResourcesSchema();
    var w_rec = (try h.getHydratedWs(gpa, &db, w1_id)).?;
    defer w_rec.deinit(gpa);
    const active_slot = try store.acquireBuildSlot(gpa, h.io, &rdb, rlocks_dir, .{
        .owner_token = w_rec.host_alloc_token orelse w1_id,
        .repo_db = &db,
        .repo_node_id = w1_id,
        .repo_locks_dir = locks_dir,
        .requested_jobs = 1,
        .mem_per_job_mb = 256,
        .max_jobs_per_ws = 4,
        .timeout_ms = 5000,
        .lease_mode = .unpooled,
        .validate_node_ready = false,
    });
    var dead_child = try std.process.spawn(h.io, .{ .argv = &.{ "sleep", "0.1" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
    const dead_pgid: i64 = @intCast(dead_child.id orelse return error.TestUnexpectedResult);
    const dead_start_ms = store.getProcessStartTimeMs(dead_pgid) orelse 0;
    _ = try dead_child.wait(h.io);
    try store.bindBuildSlotToChildPgid(h.io, &rdb, rlocks_dir, active_slot.slot_id, dead_pgid, dead_start_ms);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--purge-warm-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect((try assertV2OkEnvelope(j.value, "sys gc")).get("warm_caches_purged").?.integer >= 1);
    }
    try std.testing.expect(!h.fileExists(cache_dir, "manifest.json"));
    try std.testing.expect(h.fileExists(repo_store, tmp_sentinel_rel));
    try store.releaseBuildSlot(h.io, &rdb, rlocks_dir, active_slot.slot_id);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--purge-warm-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), (try assertV2OkEnvelope(j.value, "sys gc")).get("warm_caches_purged").?.integer);
    }
    try std.testing.expect(!h.fileExists(repo_store, tmp_sentinel_rel));

    var stop_gc = std.atomic.Value(bool).init(false);
    var gc_runs = std.atomic.Value(usize).init(0);
    var gc_purged = std.atomic.Value(usize).init(0);
    const GcWorker = struct {
        fn run(io: Io, env_map: *const std.process.Environ.Map, repo_root: []const u8, stop: *std.atomic.Value(bool), runs: *std.atomic.Value(usize), purged: *std.atomic.Value(usize)) void {
            const alloc = std.heap.page_allocator;
            while (!stop.load(.acquire)) {
                var out_w: Io.Writer.Allocating = .init(alloc);
                defer out_w.deinit();
                var err_w: Io.Writer.Allocating = .init(alloc);
                defer err_w.deinit();
                const rc = cli.runWithEnv(alloc, io, env_map, repo_root, &.{ "metafs", "sys", "gc", "--purge-warm-cache", "--json" }, &out_w.writer, &err_w.writer);
                _ = runs.fetchAdd(1, .monotonic);
                if (rc == .ok) {
                    if (std.json.parseFromSlice(std.json.Value, alloc, std.mem.trimEnd(u8, out_w.written(), "\n"), .{})) |pv| {
                        var pj = pv;
                        defer pj.deinit();
                        if (pj.value.object.get("data")) |dv| {
                            if (dv.object.get("warm_caches_purged")) |wv| {
                                if (wv.integer > 0) _ = purged.fetchAdd(@intCast(wv.integer), .release);
                            }
                        }
                    } else |_| {}
                }
                io.sleep(Io.Duration.fromMilliseconds(10), .awake) catch {};
            }
        }
    };
    const gc_thread = try std.Thread.spawn(.{}, GcWorker.run, .{ h.io, &h.env_map, h.repo_root, &stop_gc, &gc_runs, &gc_purged });
    var gc_joined = false;
    defer if (!gc_joined) {
        stop_gc.store(true, .release);
        gc_thread.join();
    };
    var race_cache_dir: []u8 = &.{};
    defer if (race_cache_dir.len > 0) gpa.free(race_cache_dir);
    {
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "w1", "--offline", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        stop_gc.store(true, .release);
        gc_thread.join();
        gc_joined = true;
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys warm");
        try std.testing.expectEqualStrings("metafs_warm_clean_b0_build", data.get("provenance").?.string);
        race_cache_dir = try gpa.dupe(u8, data.get("cache_dir").?.string);
    }
    try std.testing.expect(gc_runs.load(.acquire) >= 1);
    if (h.readFile(race_cache_dir, "manifest.json")) |rm| {
        defer gpa.free(rm);
        var rmj = try parseJsonTree(gpa, rm);
        defer rmj.deinit();
        try std.testing.expectEqualStrings("metafs_warm_clean_b0_build", rmj.value.object.get("provenance").?.string);
    } else |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        try std.testing.expect(gc_purged.load(.acquire) >= 1);
    }
}

const ZigCacheCounts = struct {
    o_dirs: usize = 0,
    helper_objs: usize = 0,
};

fn countZigCacheArtifacts(allocator: std.mem.Allocator, io: Io, o_dir: []const u8) !ZigCacheCounts {
    var counts: ZigCacheCounts = .{};
    var d = try Dir.cwd().openDir(io, o_dir, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        counts.o_dirs += 1;
        const helper_p = try Dir.path.join(allocator, &.{ o_dir, entry.name, "helper.o" });
        defer allocator.free(helper_p);
        if (Dir.cwd().statFile(io, helper_p, .{ .follow_symlinks = false })) |_| {
            counts.helper_objs += 1;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }
    return counts;
}

test "E2E Toolchain Zig: sys warm zig-warm-cache CoW seeding, cross-path o/ reuse, anti-poisoning, and gc --purge-warm-cache" {
    const gpa = std.testing.allocator;

    var h = try Harness.init(gpa);
    defer h.deinit();
    if (std.c.getenv("PATH")) |p| try h.env_map.put("PATH", std.mem.span(p));
    if (std.c.getenv("HOME")) |home_ptr| try h.env_map.put("HOME", std.mem.span(home_ptr));

    const build_zig =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const mod = b.createModule(.{
        \\        .root_source_file = b.path("src/main.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\        .link_libc = true,
        \\    });
        \\    mod.addIncludePath(.{ .cwd_relative = "src" });
        \\    mod.addCSourceFile(.{
        \\        .file = .{ .cwd_relative = "src/helper.c" },
        \\        .flags = &.{ "-std=c11", "-include", "src/helper.h" },
        \\    });
        \\    var code: u8 = undefined;
        \\    const has_git = blk: {
        \\        _ = b.runAllowFail(&.{ "git", "rev-parse", "HEAD" }, &code, .ignore) catch break :blk false;
        \\        break :blk code == 0;
        \\    };
        \\    const opts = b.addOptions();
        \\    opts.addOption(bool, "has_git", has_git);
        \\    mod.addOptions("build_opts", opts);
        \\    const exe = b.addExecutable(.{ .name = "demo", .root_module = mod });
        \\    b.installArtifact(exe);
        \\}
        \\
    ;
    const helper_h = "int helper_value(void);\n";
    const helper_c = "int helper_value(void) { return 42; }\n";
    const msg_zig_v1 = "pub const label = \"V1_CLEAN\";\n";
    const msg_zig_v2 = "pub const label = \"V2_WARM_EDIT\";\n";
    const main_zig =
        \\const std = @import("std");
        \\const build_opts = @import("build_opts");
        \\const msg = @import("msg.zig");
        \\extern fn helper_value() c_int;
        \\pub fn main(init: std.process.Init) !void {
        \\    var buf: [64]u8 = undefined;
        \\    var w: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buf);
        \\    try w.interface.print("{s}:{d}:git={}\n", .{ msg.label, helper_value(), build_opts.has_git });
        \\    try w.flush();
        \\}
        \\
    ;

    try h.writeFile(h.repo_root, "build.zig", build_zig);
    try h.writeFile(h.repo_root, "src/helper.h", helper_h);
    try h.writeFile(h.repo_root, "src/helper.c", helper_c);
    try h.writeFile(h.repo_root, "src/msg.zig", msg_zig_v1);
    try h.writeFile(h.repo_root, "src/main.zig", main_zig);
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "build.zig", "src/helper.h", "src/helper.c", "src/msg.zig", "src/main.zig" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "zig warm demo v1",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    try h.writeFile(
        h.repo_root,
        ".metafs.json",
        "{\"version\":1,\"adapters\":{\"enabled\":[\"zig\"],\"zig\":{\"warm_cache_cow\":true,\"warm_optimize\":\"Debug\"}}}",
    );
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "zig", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Before warming, zig_warm_seeded must be false.
    {
        const r = try h.runCli(&.{ "metafs", "create", "zbase", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "create");
        try std.testing.expect(!data.get("zig_warm_seeded").?.bool);
    }

    // Dry-run must return adapter="zig", zig_version=null, and leave warm dir absent.
    var dry_cache_dir: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "zbase", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys warm");
        try std.testing.expectEqualStrings("zig", data.get("adapter").?.string);
        try std.testing.expect(data.get("zig_version").? == .null);
        dry_cache_dir = try gpa.dupe(u8, data.get("cache_dir").?.string);
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, dry_cache_dir, .{ .follow_symlinks = false }));
    }
    defer gpa.free(dry_cache_dir);

    // Live warm must populate manifest.json and .zig-cache without .zig-cache/tmp.
    var live_cache_dir: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "zbase", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys warm");
        try std.testing.expectEqualStrings("zig", data.get("adapter").?.string);
        try std.testing.expectEqualStrings("metafs_warm_clean_b0_build", data.get("provenance").?.string);
        try std.testing.expectEqualStrings("Debug", data.get("optimize").?.string);
        try std.testing.expect(data.get("zig_version").? == .string);
        live_cache_dir = try gpa.dupe(u8, data.get("cache_dir").?.string);
        try std.testing.expectEqualStrings(dry_cache_dir, live_cache_dir);

        const mp = try Dir.path.join(gpa, &.{ live_cache_dir, "manifest.json" });
        defer gpa.free(mp);
        const mb = try Dir.cwd().readFileAlloc(h.io, mp, gpa, .limited(1024 * 1024));
        defer gpa.free(mb);
        var mj = try parseJsonTree(gpa, mb);
        defer mj.deinit();
        try std.testing.expectEqualStrings("zig", mj.value.object.get("adapter").?.string);

        const tmp_sub = try Dir.path.join(gpa, &.{ live_cache_dir, ".zig-cache", "tmp" });
        defer gpa.free(tmp_sub);
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, tmp_sub, .{ .follow_symlinks = false }));
    }
    defer gpa.free(live_cache_dir);

    // New workspace z2 must receive CoW-seeded .zig-cache/o entries before building, and reuse them.
    var z2_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "z2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "create");
        try std.testing.expect(data.get("zig_warm_seeded").?.bool);
        z2_work = try gpa.dupe(u8, data.get("work_path").?.string);
    }
    defer gpa.free(z2_work);

    const z2_o_dir = try Dir.path.join(gpa, &.{ z2_work, ".zig-cache", "o" });
    defer gpa.free(z2_o_dir);
    const pre = try countZigCacheArtifacts(gpa, h.io, z2_o_dir);
    try std.testing.expect(pre.o_dirs >= 2);
    try std.testing.expectEqual(@as(usize, 1), pre.helper_objs);

    {
        const r = try h.runCli(&.{ "metafs", "exec", "z2", "--", "zig", "build" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const bin_path = try Dir.path.join(gpa, &.{ z2_work, "zig-out/bin/demo" });
        defer gpa.free(bin_path);
        const run_res = try std.process.run(gpa, h.io, .{ .argv = &.{bin_path} });
        defer gpa.free(run_res.stdout);
        defer gpa.free(run_res.stderr);
        try std.testing.expectEqualStrings("V1_CLEAN:42:git=false\n", run_res.stdout);
    }
    const post = try countZigCacheArtifacts(gpa, h.io, z2_o_dir);
    try std.testing.expectEqual(pre.o_dirs, post.o_dirs);
    try std.testing.expectEqual(@as(usize, 1), post.helper_objs);

    // Edit @imported src/msg.zig: relativized post-file entry must detect change without recompiling helper.o.
    try h.writeFile(z2_work, "src/msg.zig", msg_zig_v2);
    {
        const r = try h.runCli(&.{ "metafs", "exec", "z2", "--", "zig", "build" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const bin_path = try Dir.path.join(gpa, &.{ z2_work, "zig-out/bin/demo" });
        defer gpa.free(bin_path);
        const run_res = try std.process.run(gpa, h.io, .{ .argv = &.{bin_path} });
        defer gpa.free(run_res.stdout);
        defer gpa.free(run_res.stderr);
        try std.testing.expectEqualStrings("V2_WARM_EDIT:42:git=false\n", run_res.stdout);
    }
    const after_edit = try countZigCacheArtifacts(gpa, h.io, z2_o_dir);
    try std.testing.expectEqual(@as(usize, 1), after_edit.helper_objs);

    // Anti-poisoning: switching warm_optimize to ReleaseSafe must NOT seed the Debug cache.
    try h.writeFile(
        h.repo_root,
        ".metafs.json",
        "{\"version\":1,\"adapters\":{\"enabled\":[\"zig\"],\"zig\":{\"warm_cache_cow\":true,\"warm_optimize\":\"ReleaseSafe\"}}}",
    );
    {
        const r = try h.runCli(&.{ "metafs", "create", "z3", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "create");
        try std.testing.expect(!data.get("zig_warm_seeded").?.bool);
    }

    // sys gc --purge-warm-cache must remove zig-warm-cache entries.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--purge-warm-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys gc");
        try std.testing.expect(data.get("warm_caches_purged").?.integer >= 1);
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, live_cache_dir, .{ .follow_symlinks = false }));
    }
}
