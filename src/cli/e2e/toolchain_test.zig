//! Fast E2E tests for v2.0.0 3-primitive config, universal concurrency env vars,
//! declarative `warm_dirs` (seed/lazy-seed/auto-harvest/LRU/no-resurrect), `sys warm -- <cmd>`,
//! and legacy v1.x `state.db` / `metadata_json` backward compatibility.

const std = @import("std");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const hmod = @import("harness.zig");
const Harness = hmod.Harness;
const parseJsonTree = hmod.parseJsonTree;
const expectCliErrorCode = hmod.expectCliErrorCode;
const runMetafsSubproc = hmod.runMetafsSubproc;
const Dir = std.Io.Dir;

test "E2E v2 Primitives: declarative warm_dirs, universal env, dual-layer config, sys warm, and v1.x metadata compat" {
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".claude/secret.txt", "ignore-me\n");
    try h.writeFile(h.repo_root, ".metafs.json",
        \\{
        \\  "version": 2,
        \\  "exclude_dirs": ["dist/"],
        \\  "warm_dirs": [{ "path": "build-cache", "exclude": ["tmp/"] }],
        \\  "resources": { "gpu": 2 },
        \\  "paths": { "seed_include": [".env.local"] }
        \\}
    );
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", ".metafs.json" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "v2 metafs config",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    // Legacy --adapters rejected on sys init.
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "init", "--adapters", "zig", "--json" }, .usage_or_config, "INVALID_ARGUMENT");
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--exclude", ".claude", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Warm via host staging without touching host tree:
    // - noisy stdout must NOT corrupt `--json` single-line envelope (redirected to stderr)
    // - repo default_excludes (`.claude`) must NOT be cloned into staging dir
    // - read-only git (e.g. `git rev-parse --short HEAD`) works via temporary ro-gitdir + shim
    // - mutating git (e.g. `git commit`) fails closed with exit 126 and never changes host HEAD
    var host_short_rev: []u8 = undefined;
    var host_head_before: []u8 = undefined;
    {
        var gr_short = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "--short", "HEAD" }, false);
        defer gr_short.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gr_short.exit_code);
        host_short_rev = try gpa.dupe(u8, std.mem.trim(u8, gr_short.stdout, " \t\r\n"));
        var gr_head = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, false);
        defer gr_head.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gr_head.exit_code);
        host_head_before = try gpa.dupe(u8, std.mem.trim(u8, gr_head.stdout, " \t\r\n"));
    }
    defer gpa.free(host_short_rev);
    defer gpa.free(host_head_before);
    {
        const warm_script = try std.fmt.allocPrint(
            gpa,
            "test ! -e .claude/secret.txt && test \"$(git rev-parse --short HEAD)\" = \"{s}\" && (git commit --allow-empty -m nope; test $? -eq 126) && echo NOISY_STDOUT && mkdir -p build-cache/tmp && printf warm-v1 > build-cache/art.bin && printf junk > build-cache/tmp/junk.tmp",
            .{host_short_rev},
        );
        defer gpa.free(warm_script);
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "sys", "warm", "--json", "--", "sh", "-c", warm_script,
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "NOISY_STDOUT") != null);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(usize, 1), j.value.object.get("data").?.object.get("harvested").?.array.items.len);
    }
    try std.testing.expect(!h.fileExists(h.repo_root, "build-cache"));
    {
        var gr_after = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "HEAD" }, false);
        defer gr_after.deinit(gpa);
        try std.testing.expectEqualStrings(host_head_before, std.mem.trim(u8, gr_after.stdout, " \t\r\n"));
    }

    // Create workspace -> seeded from warm cache (exclude `tmp/` applied, `.claude` excluded, `.env.local` seeded).
    var ws1_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "w1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        ws1_path = try gpa.dupe(u8, data.get("work_path").?.string);
        const wc = data.get("warm_cache").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), wc.len);
        try std.testing.expectEqualStrings("hit", wc[0].object.get("status").?.string);
        try std.testing.expectEqualStrings("seeded_from_warm", wc[0].object.get("reason").?.string);
    }
    defer gpa.free(ws1_path);
    try std.testing.expect(!h.fileExists(ws1_path, ".claude"));
    try std.testing.expect(h.fileExists(ws1_path, ".env.local"));
    try std.testing.expect(h.fileExists(ws1_path, "build-cache/art.bin"));
    try std.testing.expect(!h.fileExists(ws1_path, "build-cache/tmp/junk.tmp"));

    // Universal concurrency env vars across json.
    {
        const r = try h.runCli(&.{ "metafs", "env", "w1", "--format", "json", "--jobs", "4" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("4", j.value.object.get("METAFS_BUILD_JOBS").?.string);
        try std.testing.expectEqualStrings("4", j.value.object.get("CARGO_BUILD_JOBS").?.string);
        try std.testing.expectEqualStrings("4", j.value.object.get("CMAKE_BUILD_PARALLEL_LEVEL").?.string);
        try std.testing.expectEqualStrings("-j4", j.value.object.get("MAKEFLAGS").?.string);
    }

    // Delete `build-cache` inside w1 -> next pooled `exec` lazy-seeds it atomically!
    const w1_cache = try Dir.path.join(gpa, &.{ ws1_path, "build-cache" });
    defer gpa.free(w1_cache);
    try Dir.cwd().deleteTree(h.io, w1_cache);
    try std.testing.expect(!h.fileExists(ws1_path, "build-cache"));
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "w1", "--", "sh", "-c", "test \"$(cat build-cache/art.bin)\" = warm-v1",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    try std.testing.expect(h.fileExists(ws1_path, "build-cache/art.bin"));

    // `gc --purge-warm-cache` removes warm cache; running an unrelated exec does NOT resurrect it.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--purge-warm-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "w1", "--", "true" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "w2", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const wc = j.value.object.get("data").?.object.get("warm_cache").?.array.items;
        try std.testing.expectEqualStrings("miss", wc[0].object.get("status").?.string);
    }

    // Legacy v1.x `metadata_json` containing `adapters`/`rust`/`zig` still decodes cleanly!
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try db.exec("UPDATE workspaces SET metadata_json = '{\"schema_version\":2,\"git_shim\":\"off\",\"adapters\":[\"zig\"],\"zig\":{\"warm_cache_cow\":true},\"build\":{\"mem_per_job_mb\":900,\"max_jobs_per_ws\":2}}' WHERE name = 'w1';");
    }
    {
        const r = try h.runCli(&.{ "metafs", "env", "w1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("2", j.value.object.get("data").?.object.get("env").?.object.get("METAFS_BUILD_JOBS").?.string);
    }

    // Symlinked host `.git/index` (pointing at a valid index file so repo discovery succeeds)
    // genuinely exercises `warm_cache.zig`'s `st.kind != .file` guard and fails closed with CLONE_FAILED.
    {
        const git_index = try std.Io.Dir.path.join(gpa, &.{ h.repo_root, ".git", "index" });
        defer gpa.free(git_index);
        const git_index_real = try std.Io.Dir.path.join(gpa, &.{ h.repo_root, ".git", "index.real" });
        defer gpa.free(git_index_real);
        try std.Io.Dir.renameAbsolute(git_index, git_index_real, h.io);
        var restored = false;
        defer if (!restored) {
            std.Io.Dir.cwd().deleteFile(h.io, git_index) catch {};
            std.Io.Dir.renameAbsolute(git_index_real, git_index, h.io) catch {};
        };
        try std.Io.Dir.cwd().symLink(h.io, "index.real", git_index, .{});
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "sys", "warm", "--json", "--", "true",
        });
        defer r.deinit(gpa);
        try std.testing.expect(r.exit_code != 0);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("CLONE_FAILED", j.value.object.get("error").?.object.get("code").?.string);
        try std.Io.Dir.cwd().deleteFile(h.io, git_index);
        try std.Io.Dir.renameAbsolute(git_index_real, git_index, h.io);
        restored = true;
    }

    // Verify local `.metafs/config.json` rejects legacy `adapters` cleanly (fail-closed across create/env/exec).
    try h.writeFile(h.repo_root, ".metafs/config.json", "{\"adapters\":{\"enabled\":[\"zig\"]}}");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "bad-cfg", "--dry-run", "--json" }, .usage_or_config, "CONFIG_V1_ADAPTERS_REMOVED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "env", "w1", "--json" }, .usage_or_config, "CONFIG_V1_ADAPTERS_REMOVED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "exec", "w1", "--no-slot", "--json", "--", "true" }, .usage_or_config, "CONFIG_V1_ADAPTERS_REMOVED");
}

test "E2E v2.0.1: partial --copy-build-cache warm backfill and live-PID purgeWarmCaches safety" {
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".metafs.json",
        \\{
        \\  "version": 2,
        \\  "warm_dirs": [{ "path": "cache-a" }, { "path": "cache-b" }]
        \\}
    );
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", ".metafs.json" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "two warm dirs",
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
            "sys", "warm", "--json", "--", "sh", "-c", "mkdir -p cache-a cache-b && printf wa > cache-a/a.bin && printf wb > cache-b/b.bin",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    // Only `cache-a` exists on host; `--copy-build-cache` should skip `cache-a` (copied from host)
    // and still seed absent `cache-b` from warm cache!
    try h.writeFile(h.repo_root, "cache-a/host.bin", "from-host");
    {
        const r = try h.runCli(&.{ "metafs", "create", "w-partial", "--copy-build-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        const wc = data.get("warm_cache").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), wc.len);
        try std.testing.expectEqualStrings("skipped", wc[0].object.get("status").?.string);
        try std.testing.expectEqualStrings("copy_build_cache", wc[0].object.get("reason").?.string);
        try std.testing.expectEqualStrings("hit", wc[1].object.get("status").?.string);
        try std.testing.expectEqualStrings("seeded_from_warm", wc[1].object.get("reason").?.string);
        const wp = data.get("work_path").?.string;
        try std.testing.expect(h.fileExists(wp, "cache-a/host.bin"));
        try std.testing.expect(h.fileExists(wp, "cache-b/b.bin"));
    }

    // purgeWarmCaches preserves live-PID `.tmp-*` / `.tmp-stage-*` and deletes dead-PID ones.
    const repo_store = try h.repoStorePath(gpa);
    defer gpa.free(repo_store);
    const my_pid = std.c.getpid();
    const live_stage = try std.fmt.allocPrint(gpa, ".tmp-stage-{d}-0", .{my_pid});
    defer gpa.free(live_stage);
    const dead_stage = ".tmp-stage-99999999-0";
    const live_dir_tmp = try std.fmt.allocPrint(gpa, ".tmp-cache-a-000000000000-{d}-0", .{my_pid});
    defer gpa.free(live_dir_tmp);
    const dead_dir_tmp = ".tmp-cache-a-000000000000-99999999-0";

    const p1 = try std.fmt.allocPrint(gpa, "warm/{s}/x", .{live_stage});
    defer gpa.free(p1);
    const p2 = try std.fmt.allocPrint(gpa, "warm/{s}/x", .{dead_stage});
    defer gpa.free(p2);
    const p3 = try std.fmt.allocPrint(gpa, "warm/dirs/{s}/x", .{live_dir_tmp});
    defer gpa.free(p3);
    const p4 = try std.fmt.allocPrint(gpa, "warm/dirs/{s}/x", .{dead_dir_tmp});
    defer gpa.free(p4);
    try h.writeFile(repo_store, p1, "live");
    try h.writeFile(repo_store, p2, "dead");
    try h.writeFile(repo_store, p3, "live");
    try h.writeFile(repo_store, p4, "dead");

    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--purge-warm-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expect(h.fileExists(repo_store, p1));
    try std.testing.expect(!h.fileExists(repo_store, p2));
    try std.testing.expect(h.fileExists(repo_store, p3));
    try std.testing.expect(!h.fileExists(repo_store, p4));
}
