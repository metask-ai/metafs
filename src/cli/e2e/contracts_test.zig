//! Consolidated E2E JSON_SCHEMA_V2 envelopes, --dry-run effects parity, sys pool validation, and future-mtime clamp tests.
//! Consolidates legacy E2E 22, 25, 48.

const std = @import("std");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const cli = @import("cli");
const hmod = @import("harness.zig");
const Harness = hmod.Harness;
const parseJsonTree = hmod.parseJsonTree;
const assertV2OkEnvelope = hmod.assertV2OkEnvelope;
const assertEffectsObjectKeys = hmod.assertEffectsObjectKeys;
const expectCliErrorCode = hmod.expectCliErrorCode;
const Io = std.Io;
const Dir = Io.Dir;

test "E2E Contracts: frozen JSON_SCHEMA_V2 envelopes, --dry-run effects parity, sys pool init validation/Linux guard, and future-mtime clamp" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // 1. Representative CLI_V1_REMOVED / FORCE_FLAG_REMOVED exit 2 checks (full matrix lives in src/cli/args.zig).
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rollback", "--json" }, .usage_or_config, "CLI_V1_REMOVED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "ws", "--force", "--json" }, .usage_or_config, "FORCE_FLAG_REMOVED");

    // 2. Version envelope incl. git_commit format and sqlite_version (E2E 22, 25).
    {
        const r = try h.runCli(&.{ "metafs", "--version", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "version");
        try std.testing.expect(data.get("sqlite_version") != null);
        const commit = data.get("git_commit").?.string;
        try std.testing.expect(commit.len > 0);
        if (!std.mem.eql(u8, commit, "unknown")) {
            try std.testing.expectEqual(@as(usize, 12), commit.len);
            for (commit) |ch| try std.testing.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'));
        }
    }

    // 3. sys pool init validation errors & macOS POOL_LINUX_ONLY guard (E2E 22, 25, 48).
    for ([_][]const [:0]const u8{
        &.{ "metafs", "sys", "pool", "init", "--size", "512K", "--json" },
        &.{ "metafs", "sys", "pool", "init", "--size", "512", "--json" },
        &.{ "metafs", "sys", "pool", "init", "--size", "0G", "--json" },
        &.{ "metafs", "sys", "pool", "init", "--size", "255M", "--fs", "btrfs", "--json" },
        &.{ "metafs", "sys", "pool", "init", "--fs", "xfs", "--size", "299M", "--json" },
    }) |argv| {
        try expectCliErrorCode(gpa, &h, h.repo_root, argv, .usage_or_config, "INVALID_ARGUMENT");
    }
    if (@import("builtin").os.tag != .linux) {
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "pool", "init", "--size", "512M", "--fs", "btrfs", "--json" }, .usage_or_config, "POOL_LINUX_ONLY");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "pool", "init", "--size", "512M", "--fs", "btrfs", "--dry-run", "--json" }, .usage_or_config, "POOL_LINUX_ONLY");
    } else {
        const r = try h.runCli(&.{ "metafs", "sys", "pool", "init", "--size", "512M", "--fs", "btrfs", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        _ = try assertEffectsObjectKeys(j.value.object.get("effects").?);
    }

    // 4. --dry-run effects structural parity across mutating commands & frozen v2 envelopes across subdir discovery (E2E 22, 48).
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        _ = try assertEffectsObjectKeys(j.value.object.get("effects").?);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "sys init");
    }
    try h.writeFile(h.repo_root, ".metafs/config.json", "{\"version\":2,\"exclude_dirs\":[\"build\"],\"warm_dirs\":[{\"path\":\"build-cache\"}]}");
    {
        const r = try h.runCli(&.{ "metafs", "create", "eff-dry", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertEffectsObjectKeys(j.value.object.get("effects").?);
    }
    const sub_dir = try Dir.path.join(gpa, &.{ h.repo_root, "nested_cwd" });
    defer gpa.free(sub_dir);
    try Dir.cwd().createDirPath(h.io, sub_dir);
    var ws_work_path: []u8 = undefined;
    var create_backend: []u8 = undefined;
    {
        const r = try h.runCliInDir(sub_dir, &.{ "metafs", "create", "skew-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "create");
        ws_work_path = try gpa.dupe(u8, data.get("work_path").?.string);
        create_backend = try gpa.dupe(u8, data.get("backend_used").?.string);
    }
    defer gpa.free(ws_work_path);
    defer gpa.free(create_backend);
    {
        const r = try h.runCliInDir(sub_dir, &.{ "metafs", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const wss = (try assertV2OkEnvelope(j.value, "ls")).get("workspaces").?.array.items;
        try std.testing.expectEqualStrings(create_backend, wss[0].object.get("backend_used").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "pin", "skew-ws@base", "eff-pin", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    inline for (.{
        .{ "refs", &[_][:0]const u8{ "metafs", "refs", "--json" } },
        .{ "status", &[_][:0]const u8{ "metafs", "status", "skew-ws", "--json" } },
        .{ "diff", &[_][:0]const u8{ "metafs", "diff", "skew-ws", "--stat", "--json" } },
        .{ "env", &[_][:0]const u8{ "metafs", "env", "skew-ws", "--json" } },
        .{ "sys doctor", &[_][:0]const u8{ "metafs", "sys", "doctor", "--json" } },
    }) |tc| {
        const r = try h.runCli(tc[1]);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, tc[0]);
    }

    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    const rlocks_dir = try h.resourcesLocksDir(gpa);
    defer gpa.free(rlocks_dir);
    var rdb = try store.Db.openFile(rdb_z);
    defer rdb.close();
    try rdb.initHostResourcesSchema();
    const slot = try store.acquireBuildSlot(gpa, h.io, &rdb, rlocks_dir, .{
        .owner_token = null,
        .requested_jobs = 1,
        .global_max_jobs_override = 4,
        .lease_mode = .pooled,
    });
    defer store.releaseBuildSlot(h.io, &rdb, rlocks_dir, slot.slot_id) catch {};
    var slot_buf: [32]u8 = undefined;
    const slot_z = try std.fmt.bufPrintZ(&slot_buf, "{d}", .{slot.slot_id});

    const dry_cmds = [_][]const [:0]const u8{
        &.{ "metafs", "snap", "skew-ws", "-m", "m", "--dry-run", "--json" },
        &.{ "metafs", "restore", "skew-ws", "skew-ws@base", "--dry-run", "--json" },
        &.{ "metafs", "export", "skew-ws", "--branch", "metafs/dry", "-m", "m", "--dry-run", "--json" },
        &.{ "metafs", "rm", "skew-ws", "--dry-run", "--json" },
        &.{ "metafs", "pin", "skew-ws@base", "eff-pin2", "--dry-run", "--json" },
        &.{ "metafs", "unpin", "eff-pin", "--dry-run", "--json" },
        &.{ "metafs", "exec", "skew-ws", "--no-slot", "--dry-run", "--json", "--", "true" },
        &.{ "metafs", "try", "skew-ws", "--no-slot", "--dry-run", "--json", "--", "true" },
        &.{ "metafs", "sys", "gc", "--dry-run", "--json" },
        &.{ "metafs", "sys", "warm", "skew-ws", "--dry-run", "--json", "--", "true" },
        &.{ "metafs", "sys", "lease", "revoke", slot_z, "--ack-unsafe", "--dry-run", "--json" },
    };
    for (dry_cmds) |argv| {
        const r = try h.runCli(argv);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        try std.testing.expect(j.value.object.get("op_id").? == .null);
        _ = try assertEffectsObjectKeys(j.value.object.get("effects").?);
    }

    // 5. +120s future-dated ephemeral artifact mtime clamp on real restore (E2E 22).
    try h.writeFile(ws_work_path, "build/out.ninja", "phony\n");
    const artifact_abs = try Dir.path.join(gpa, &.{ ws_work_path, "build/out.ninja" });
    defer gpa.free(artifact_abs);
    const future_ns: i128 = @as(i128, @intCast(Io.Clock.real.now(h.io).toNanoseconds())) + 120_000_000_000;
    try Dir.cwd().setTimestamps(h.io, artifact_abs, .{
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(future_ns)) },
    });
    try h.writeFile(ws_work_path, "src.txt", "v2\n");
    {
        const r = try h.runCli(&.{ "metafs", "restore", "skew-ws", "skew-ws@base", "--discard-changes", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const st = try Dir.cwd().statFile(h.io, artifact_abs, .{ .follow_symlinks = false });
        try std.testing.expect(st.mtime.toNanoseconds() > @as(i96, @intCast(future_ns - 5_000_000_000)));
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "skew-ws", "skew-ws@base", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const after_ns: i128 = @intCast(Io.Clock.real.now(h.io).toNanoseconds());
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "restore");
        const bumped_ns: i128 = @intCast(data.get("bumped_mtime_ns").?.integer);
        var saw_clamp_warn = false;
        for (j.value.object.get("warnings").?.array.items) |w| {
            if (std.mem.indexOf(u8, w.string, "clamped 1 future-dated ephemeral artifact(s)") != null) saw_clamp_warn = true;
        }
        try std.testing.expect(saw_clamp_warn);
        const art_ns: i128 = @intCast((try Dir.cwd().statFile(h.io, artifact_abs, .{ .follow_symlinks = false })).mtime.toNanoseconds());
        const src_abs = try Dir.path.join(gpa, &.{ ws_work_path, "src.txt" });
        defer gpa.free(src_abs);
        const src_ns: i128 = @intCast((try Dir.cwd().statFile(h.io, src_abs, .{ .follow_symlinks = false })).mtime.toNanoseconds());
        try std.testing.expect(art_ns <= after_ns and bumped_ns <= after_ns and bumped_ns > art_ns and src_ns <= after_ns and src_ns > art_ns);
        const src_txt = try Dir.cwd().readFileAlloc(h.io, src_abs, gpa, .limited(1024));
        defer gpa.free(src_txt);
        try std.testing.expectEqualStrings("v0\n", src_txt);
    }

    // 6. rm & sys gc envelopes.
    {
        const r = try h.runCli(&.{ "metafs", "rm", "skew-ws", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "rm");
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "sys gc");
    }
}

test "E2E Schema Guard: CLI rejects legacy uv<5 and future uv>5 cleanly" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    try Dir.cwd().createDirPath(h.io, Dir.path.dirname(db_plain).?);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);

    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try db.exec("PRAGMA user_version = 3;");
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "ls", "--json" }, .state_conflict, "UNSUPPORTED_LEGACY_SCHEMA");

    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        try db.exec("PRAGMA user_version = 99;");
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "ls", "--json" }, .state_conflict, "UNSUPPORTED_FUTURE_SCHEMA");
}

test "E2E Warm Dispatch: declarative warm_dirs sys warm, NO_WARM_DIRS_CONFIGURED, and legacy adapters rejection" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "sys init");
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "warm", "--dry-run", "--json", "--", "true" }, .usage_or_config, "NO_WARM_DIRS_CONFIGURED");

    try h.writeFile(h.repo_root, ".metafs/config.json", "{\"adapters\":{\"enabled\":[\"zig\"]}}");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "warm", "--dry-run", "--json", "--", "true" }, .usage_or_config, "CONFIG_V1_ADAPTERS_REMOVED");

    try h.writeFile(h.repo_root, ".metafs/config.json", "{\"version\":2,\"warm_dirs\":[{\"path\":\"cache-a\"}]}");
    {
        const r = try h.runCli(&.{ "metafs", "create", "poly", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "create");
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "poly", "--dry-run", "--json", "--", "echo", "ok" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys warm");
        try std.testing.expectEqualStrings("poly", data.get("target").?.string);
        try std.testing.expectEqual(@as(usize, 1), data.get("warm_dirs").?.array.items.len);
        try std.testing.expectEqualStrings("cache-a", data.get("warm_dirs").?.array.items[0].string);
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "warm", "poly", "--adapter", "zig", "--json", "--", "true" }, .usage_or_config, "INVALID_ARGUMENT");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "warm", "poly", "--profile", "release", "--json", "--", "true" }, .usage_or_config, "INVALID_ARGUMENT");

    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--purge-warm-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys gc");
        try std.testing.expectEqual(@as(i64, 0), data.get("warm_caches_purged").?.integer);
    }
}

test "E2E Update: check, dry-run, SHA-256 verified update, binary-only, already-latest, tamper reject, and dev-build guard" {
    const gpa = std.testing.allocator;
    const target_triple = cli.cmd_update.detectReleaseTarget() orelse return error.SkipZigTest;

    var h = try Harness.init(gpa);
    defer h.deinit();

    const base_dir = Dir.path.dirname(h.metafs_home).?;
    const cdn_dir = try Dir.path.join(gpa, &.{ base_dir, "cdn" });
    defer gpa.free(cdn_dir);
    const ver_dir = try Dir.path.join(gpa, &.{ cdn_dir, "latest" });
    defer gpa.free(ver_dir);
    const rel_dir = try Dir.path.join(gpa, &.{ cdn_dir, "v9.9.9" });
    defer gpa.free(rel_dir);
    const stage_root = try Dir.path.join(gpa, &.{ base_dir, "stage" });
    defer gpa.free(stage_root);
    const pkg_name = try std.fmt.allocPrint(gpa, "metafs-9.9.9-{s}", .{target_triple});
    defer gpa.free(pkg_name);
    const pkg_dir = try Dir.path.join(gpa, &.{ stage_root, pkg_name });
    defer gpa.free(pkg_dir);

    try Dir.cwd().createDirPath(h.io, ver_dir);
    try Dir.cwd().createDirPath(h.io, rel_dir);
    try Dir.cwd().createDirPath(h.io, pkg_dir);

    try h.writeFile(ver_dir, "VERSION", "9.9.9\n");
    try h.writeFile(pkg_dir, "metafs", "#!/bin/sh\necho \"metafs 9.9.9 (test)\"\n");
    const fake_bin = try Dir.path.join(gpa, &.{ pkg_dir, "metafs" });
    defer gpa.free(fake_bin);
    {
        const f = try Dir.cwd().openFile(h.io, fake_bin, .{ .mode = .read_only });
        defer f.close(h.io);
        try f.setPermissions(h.io, .fromMode(0o755));
    }
    try h.writeFile(pkg_dir, "skills/metafs/SKILL.md", "# Fake Skill 9.9.9\n");
    try h.writeFile(pkg_dir, "plugins/metafs/plugin.json", "{\"name\":\"metafs\",\"version\":\"9.9.9\"}\n");

    const archive_name = try std.fmt.allocPrint(gpa, "{s}.tar.gz", .{pkg_name});
    defer gpa.free(archive_name);
    const archive_abs = try Dir.path.join(gpa, &.{ rel_dir, archive_name });
    defer gpa.free(archive_abs);
    {
        const tar_res = try std.process.run(gpa, h.io, .{
            .argv = &.{ "tar", "-czf", archive_abs, "-C", stage_root, pkg_name },
            .environ_map = &h.env_map,
        });
        defer gpa.free(tar_res.stdout);
        defer gpa.free(tar_res.stderr);
        try std.testing.expect(tar_res.term == .exited and tar_res.term.exited == 0);
    }

    const digest = try cli.cmd_update.computeFileSha256Hex(h.io, archive_abs);
    const sums_txt = try std.fmt.allocPrint(gpa, "{s}  {s}\n", .{ &digest, archive_name });
    defer gpa.free(sums_txt);
    try h.writeFile(rel_dir, "SHA256SUMS.txt", sums_txt);

    const home1 = try Dir.path.join(gpa, &.{ base_dir, "home1" });
    defer gpa.free(home1);
    const home1_gemini = try Dir.path.join(gpa, &.{ home1, ".gemini" });
    defer gpa.free(home1_gemini);
    const bin1 = try Dir.path.join(gpa, &.{ base_dir, "bin1" });
    defer gpa.free(bin1);
    const bin1_exe = try Dir.path.join(gpa, &.{ bin1, "metafs" });
    defer gpa.free(bin1_exe);
    try Dir.cwd().createDirPath(h.io, home1_gemini);

    const base_url = try std.fmt.allocPrint(gpa, "file://{s}", .{cdn_dir});
    defer gpa.free(base_url);
    try h.env_map.put("METAFS_BASE_URL", base_url);
    try h.env_map.put("METAFS_INSTALL_DIR", bin1);
    try h.env_map.put("HOME", home1);
    try h.env_map.put("PATH", "/usr/bin:/bin");

    // 1. --check is read-only and leaves install dir absent.
    {
        const r = try h.runCli(&.{ "metafs", "update", "--check", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("dry_run").?.bool);
        try std.testing.expect(j.value.object.get("op_id").? == .null);
        try std.testing.expect(j.value.object.get("effects").? == .null);
        const data = try assertV2OkEnvelope(j.value, "update");
        try std.testing.expect(data.get("update_available").?.bool);
        try std.testing.expect(!data.get("updated").?.bool);
        try std.testing.expect(!data.get("already_latest").?.bool);
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, bin1_exe, .{ .follow_symlinks = false }));
    }

    // 2. --dry-run emits valid effects and leaves install dir absent.
    {
        const r = try h.runCli(&.{ "metafs", "update", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        _ = try assertEffectsObjectKeys(j.value.object.get("effects").?);
        const data = try assertV2OkEnvelope(j.value, "update");
        try std.testing.expect(data.get("update_available").?.bool);
        try std.testing.expect(!data.get("updated").?.bool);
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, bin1_exe, .{ .follow_symlinks = false }));
    }

    // 3. Live update verifies SHA-256 and syncs binary + skill + Antigravity plugin.
    {
        const r = try h.runCli(&.{ "metafs", "update", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "update");
        try std.testing.expect(data.get("updated").?.bool);
        try std.testing.expect(!data.get("already_latest").?.bool);
        try std.testing.expectEqualStrings("metafs 9.9.9 (test)", data.get("verified_version").?.string);
        try std.testing.expectEqualStrings(&digest, data.get("sha256").?.string);

        const synced = data.get("synced_components").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), synced.len);
        try std.testing.expectEqualStrings("binary", synced[0].string);
        try std.testing.expectEqualStrings("skill", synced[1].string);
        try std.testing.expectEqualStrings("antigravity", synced[2].string);

        const skill_dst = try Dir.path.join(gpa, &.{ home1, ".agents/skills/metafs/SKILL.md" });
        defer gpa.free(skill_dst);
        const skill_bytes = try Dir.cwd().readFileAlloc(h.io, skill_dst, gpa, .limited(1024 * 1024));
        defer gpa.free(skill_bytes);
        try std.testing.expectEqualStrings("# Fake Skill 9.9.9\n", skill_bytes);

        const plug_dst = try Dir.path.join(gpa, &.{ home1, ".gemini/config/plugins/metafs/plugin.json" });
        defer gpa.free(plug_dst);
        const plug_bytes = try Dir.cwd().readFileAlloc(h.io, plug_dst, gpa, .limited(1024 * 1024));
        defer gpa.free(plug_bytes);
        try std.testing.expectEqualStrings("{\"name\":\"metafs\",\"version\":\"9.9.9\"}\n", plug_bytes);
    }

    // 4. --binary-only skips skill and plugin directories.
    const home2 = try Dir.path.join(gpa, &.{ base_dir, "home2" });
    defer gpa.free(home2);
    const home2_gemini = try Dir.path.join(gpa, &.{ home2, ".gemini" });
    defer gpa.free(home2_gemini);
    const bin2 = try Dir.path.join(gpa, &.{ base_dir, "bin2" });
    defer gpa.free(bin2);
    const bin2_exe = try Dir.path.join(gpa, &.{ bin2, "metafs" });
    defer gpa.free(bin2_exe);
    try Dir.cwd().createDirPath(h.io, home2_gemini);
    try h.env_map.put("HOME", home2);
    try h.env_map.put("METAFS_INSTALL_DIR", bin2);
    {
        const r = try h.runCli(&.{ "metafs", "update", "--binary-only", "--version", "9.9.9", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "update");
        try std.testing.expect(data.get("updated").?.bool);
        try std.testing.expect(data.get("binary_only").?.bool);
        try std.testing.expectEqual(@as(usize, 1), data.get("synced_components").?.array.items.len);
        const h2_agents = try Dir.path.join(gpa, &.{ home2, ".agents" });
        defer gpa.free(h2_agents);
        const h2_cfg = try Dir.path.join(gpa, &.{ home2, ".gemini/config" });
        defer gpa.free(h2_cfg);
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, h2_agents, .{ .follow_symlinks = false }));
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, h2_cfg, .{ .follow_symlinks = false }));
    }

    // 5. already_latest succeeds without fetching any archive.
    const cur_ver_line = try std.fmt.allocPrint(gpa, "{s}\n", .{core.app_version});
    defer gpa.free(cur_ver_line);
    try h.writeFile(ver_dir, "VERSION", cur_ver_line);
    {
        const r = try h.runCli(&.{ "metafs", "update", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "update");
        try std.testing.expect(data.get("already_latest").?.bool);
        try std.testing.expect(!data.get("updated").?.bool);
        try std.testing.expect(!data.get("update_available").?.bool);
    }

    // 6. Corrupted archive fails with CHECKSUM_MISMATCH and leaves existing binary untouched.
    try h.writeFile(bin2, "metafs", "SENTINEL\n");
    {
        const orig = try Dir.cwd().readFileAlloc(h.io, archive_abs, gpa, .limited(4 * 1024 * 1024));
        defer gpa.free(orig);
        orig[0] ^= 0xff;
        try Dir.cwd().writeFile(h.io, .{ .sub_path = archive_abs, .data = orig });
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "update", "--version", "9.9.9", "--json" }, .general_error, "CHECKSUM_MISMATCH");
    {
        const after_bytes = try Dir.cwd().readFileAlloc(h.io, bin2_exe, gpa, .limited(4096));
        defer gpa.free(after_bytes);
        try std.testing.expectEqualStrings("SENTINEL\n", after_bytes);
    }

    // 7. Dev-build guard refuses overwriting zig-out/bin/metafs when METAFS_INSTALL_DIR is unset.
    if (std.c.getenv("METAFS_TEST_BIN")) |tb_ptr| {
        const test_bin = std.mem.span(tb_ptr);
        if (std.mem.endsWith(u8, test_bin, "/zig-out/bin/metafs")) {
            _ = h.env_map.swapRemove("METAFS_INSTALL_DIR");
            var sr = try hmod.runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "update", "--version", "9.9.9", "--json" });
            defer sr.deinit(gpa);
            try std.testing.expectEqual(@as(u8, @intFromEnum(core.ExitCode.state_conflict)), sr.exit_code);
            var j = try parseJsonTree(gpa, sr.stdout);
            defer j.deinit();
            try std.testing.expectEqualStrings("DEV_BUILD_SELF_UPDATE", j.value.object.get("error").?.object.get("code").?.string);
        }
    }

    // 8. Pre-swap verification: a broken staged binary (exit 1 on --version) rejects with VERIFY_FAILED and keeps existing binary intact.
    try h.env_map.put("METAFS_INSTALL_DIR", bin2);
    {
        const cur_ver_z = try gpa.dupeZ(u8, core.app_version);
        defer gpa.free(cur_ver_z);
        const r = try h.runCli(&.{ "metafs", "update", "--version", cur_ver_z, "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "update");
        try std.testing.expect(!data.get("update_available").?.bool);
        try std.testing.expect(!data.get("already_latest").?.bool);
    }
    const rel_bad_dir = try Dir.path.join(gpa, &.{ cdn_dir, "v9.9.8" });
    defer gpa.free(rel_bad_dir);
    const bad_pkg_name = try std.fmt.allocPrint(gpa, "metafs-9.9.8-{s}", .{target_triple});
    defer gpa.free(bad_pkg_name);
    const bad_pkg_dir = try Dir.path.join(gpa, &.{ stage_root, bad_pkg_name });
    defer gpa.free(bad_pkg_dir);
    try Dir.cwd().createDirPath(h.io, rel_bad_dir);
    try Dir.cwd().createDirPath(h.io, bad_pkg_dir);
    try h.writeFile(bad_pkg_dir, "metafs", "#!/bin/sh\nexit 1\n");
    const bad_bin = try Dir.path.join(gpa, &.{ bad_pkg_dir, "metafs" });
    defer gpa.free(bad_bin);
    {
        const f = try Dir.cwd().openFile(h.io, bad_bin, .{ .mode = .read_only });
        defer f.close(h.io);
        try f.setPermissions(h.io, .fromMode(0o755));
    }
    const bad_archive_name = try std.fmt.allocPrint(gpa, "{s}.tar.gz", .{bad_pkg_name});
    defer gpa.free(bad_archive_name);
    const bad_archive_abs = try Dir.path.join(gpa, &.{ rel_bad_dir, bad_archive_name });
    defer gpa.free(bad_archive_abs);
    {
        const tar_res = try std.process.run(gpa, h.io, .{
            .argv = &.{ "tar", "-czf", bad_archive_abs, "-C", stage_root, bad_pkg_name },
            .environ_map = &h.env_map,
        });
        defer gpa.free(tar_res.stdout);
        defer gpa.free(tar_res.stderr);
        try std.testing.expect(tar_res.term == .exited and tar_res.term.exited == 0);
    }
    const bad_digest = try cli.cmd_update.computeFileSha256Hex(h.io, bad_archive_abs);
    const bad_sums_txt = try std.fmt.allocPrint(gpa, "{s}  {s}\n", .{ &bad_digest, bad_archive_name });
    defer gpa.free(bad_sums_txt);
    try h.writeFile(rel_bad_dir, "SHA256SUMS.txt", bad_sums_txt);

    try h.writeFile(bin2, "metafs", "SENTINEL_KEEP\n");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "update", "--version", "9.9.8", "--json" }, .general_error, "VERIFY_FAILED");
    {
        const after_bad = try Dir.cwd().readFileAlloc(h.io, bin2_exe, gpa, .limited(4096));
        defer gpa.free(after_bad);
        try std.testing.expectEqualStrings("SENTINEL_KEEP\n", after_bad);
    }
}

test "E2E Dry-Run Purity (3A): sys init, sys resources release/ls, create, and sys gc --dry-run create zero SQLite DBs or directories" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    const base_dir = Dir.path.dirname(h.metafs_home).?;
    const ghost_home = try Dir.path.join(gpa, &.{ base_dir, "dry_run_nonexistent_home" });
    defer gpa.free(ghost_home);
    try h.env_map.put("METAFS_HOME", ghost_home);

    const repo_metafs = try h.repoStorePath(gpa);
    defer gpa.free(repo_metafs);

    // 1. `sys init --dry-run` on uninitialized repo creates neither `<repo>/.metafs` nor `$METAFS_HOME` and leaves `git status --porcelain` empty.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        const data = try assertV2OkEnvelope(j.value, "sys init");
        try std.testing.expect(!data.get("already_initialized").?.bool);
    }
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, repo_metafs, .{ .follow_symlinks = false }));
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, ghost_home, .{ .follow_symlinks = false }));
    {
        var gs = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "status", "--porcelain" }, true);
        defer gs.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gs.exit_code);
        try std.testing.expectEqual(@as(usize, 0), gs.stdout.len);
    }

    // 2. `sys resources release <tok> --dry-run` and `sys resources ls` create neither `$METAFS_HOME` nor `resources.db`.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "resources", "release", "tok_nonexistent", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        const data = try assertV2OkEnvelope(j.value, "sys resources release");
        try std.testing.expectEqual(@as(i64, 0), data.get("released_count").?.integer);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "resources", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, ghost_home, .{ .follow_symlinks = false }));

    // 3. After live `sys init`, point `METAFS_HOME` to a fresh non-existent dir and verify `sys init --dry-run`,
    //    `create --dry-run`, and `sys gc [--purge-warm-cache] --dry-run` never create `$METAFS_HOME` or `resources.db`.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const ghost_home_2 = try Dir.path.join(gpa, &.{ base_dir, "dry_run_nonexistent_home_2" });
    defer gpa.free(ghost_home_2);
    try h.env_map.put("METAFS_HOME", ghost_home_2);
    try h.writeFile(repo_metafs, "warm/dirs/.tmp-stage-99999999/junk", "x");

    for ([_][]const [:0]const u8{
        &.{ "metafs", "sys", "init", "--dry-run", "--json" },
        &.{ "metafs", "create", "w-dry", "--dry-run", "--json" },
        &.{ "metafs", "sys", "gc", "--dry-run", "--json" },
        &.{ "metafs", "sys", "gc", "--purge-warm-cache", "--dry-run", "--json" },
    }) |argv| {
        const r = try h.runCli(argv);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, ghost_home_2, .{ .follow_symlinks = false }));
}

test "E2E Dry-Run WAL Purity (P0-2): uncheckpointed state.db-wal and resources.db-wal without -shm read committed WAL rows and create zero -shm sidecars" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".metafs.json",
        \\{
        \\  "version": 2,
        \\  "bindings": {
        \\    "port_pool": { "base": 20000, "stride": 1 },
        \\    "ports": ["http"]
        \\  }
        \\}
    );
    {
        var r1 = try git.runGitInCwd(gpa, io, h.repo_root, &.{ "add", ".metafs.json" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, io, h.repo_root, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "wal dry-run repro" }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }
    {
        const ri = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(ri.stdout);
        defer gpa.free(ri.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, ri.code);
    }

    const sdb_plain = try h.projectDbPath(gpa);
    defer gpa.free(sdb_plain);
    const sdb_z = try gpa.dupeZ(u8, sdb_plain);
    defer gpa.free(sdb_z);
    const swal_plain = try std.fmt.allocPrint(gpa, "{s}-wal", .{sdb_plain});
    defer gpa.free(swal_plain);
    const sshm_plain = try std.fmt.allocPrint(gpa, "{s}-shm", .{sdb_plain});
    defer gpa.free(sshm_plain);

    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    const rwal_plain = try std.fmt.allocPrint(gpa, "{s}-wal", .{rdb_plain});
    defer gpa.free(rwal_plain);
    const rshm_plain = try std.fmt.allocPrint(gpa, "{s}-shm", .{rdb_plain});
    defer gpa.free(rshm_plain);

    // Ensure `resources.db` exists and both DBs start checkpointed BEFORE `create wal-ws`,
    // then hold pinned connections open during `create wal-ws` so `create wal-ws`'s commits
    // remain strictly inside `state.db-wal` and `resources.db-wal`!
    {
        var init_rdb = try store.Db.openFile(rdb_z);
        defer init_rdb.close();
        try init_rdb.initHostResourcesSchema();
        try init_rdb.exec("PRAGMA wal_checkpoint(TRUNCATE);");
    }
    {
        var init_sdb = try store.Db.openFile(sdb_z);
        defer init_sdb.close();
        try init_sdb.exec("PRAGMA wal_checkpoint(TRUNCATE);");
    }

    var saved_sdb: []u8 = undefined;
    var saved_swal: []u8 = undefined;
    var saved_rdb: []u8 = undefined;
    var saved_rwal: []u8 = undefined;
    var wal_ws_http: i64 = 0;
    {
        var pin_sdb = try store.Db.openFile(sdb_z);
        defer pin_sdb.close();
        try pin_sdb.exec("PRAGMA wal_autocheckpoint = 0;");
        var pin_rdb = try store.Db.openFile(rdb_z);
        defer pin_rdb.close();
        try pin_rdb.exec("PRAGMA wal_autocheckpoint = 0;");

        const rc = try h.runCli(&.{ "metafs", "create", "wal-ws", "--json" });
        defer gpa.free(rc.stdout);
        defer gpa.free(rc.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rc.code);
        var jc = try parseJsonTree(gpa, rc.stdout);
        defer jc.deinit();
        wal_ws_http = jc.value.object.get("data").?.object.get("bindings").?.object.get("ports").?.object.get("http").?.object.get("value").?.integer;

        saved_sdb = try Dir.cwd().readFileAlloc(io, sdb_plain, gpa, .limited(8 * 1024 * 1024));
        saved_swal = try Dir.cwd().readFileAlloc(io, swal_plain, gpa, .limited(8 * 1024 * 1024));
        saved_rdb = try Dir.cwd().readFileAlloc(io, rdb_plain, gpa, .limited(8 * 1024 * 1024));
        saved_rwal = try Dir.cwd().readFileAlloc(io, rwal_plain, gpa, .limited(8 * 1024 * 1024));
    }
    defer gpa.free(saved_sdb);
    defer gpa.free(saved_swal);
    defer gpa.free(saved_rdb);
    defer gpa.free(saved_rwal);

    // Restore exact uncheckpointed `<db>` + non-empty `<db>-wal` state and unlink `<db>-shm`.
    try Dir.cwd().writeFile(io, .{ .sub_path = sdb_plain, .data = saved_sdb });
    try Dir.cwd().writeFile(io, .{ .sub_path = swal_plain, .data = saved_swal });
    try Dir.cwd().writeFile(io, .{ .sub_path = rdb_plain, .data = saved_rdb });
    try Dir.cwd().writeFile(io, .{ .sub_path = rwal_plain, .data = saved_rwal });
    Dir.cwd().deleteFile(io, sshm_plain) catch {};
    Dir.cwd().deleteFile(io, rshm_plain) catch {};

    try std.testing.expect(saved_swal.len > 0 and saved_rwal.len > 0);
    {
        var imm_s = try store.Db.openFileReadOnlyImmutable(gpa, sdb_plain);
        defer imm_s.close();
        try std.testing.expectEqual(@as(i64, 0), try imm_s.queryInt("SELECT COUNT(*) FROM workspaces WHERE name = 'wal-ws';"));
        var imm_r = try store.Db.openFileReadOnlyImmutable(gpa, rdb_plain);
        defer imm_r.close();
        try std.testing.expectEqual(@as(i64, 0), try imm_r.queryInt("SELECT COUNT(*) FROM host_resource_allocations;"));
    }

    const builtin = @import("builtin");
    const c_env = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };

    try h.env_map.put("TMPDIR", "/nonexistent_ro_dir");
    const saved_tmpdir: ?[:0]u8 = if (builtin.os.tag != .windows) blk: {
        if (std.c.getenv("TMPDIR")) |p| break :blk try gpa.dupeZ(u8, std.mem.span(p));
        break :blk null;
    } else null;
    defer if (builtin.os.tag != .windows) {
        if (saved_tmpdir) |s| {
            _ = c_env.setenv("TMPDIR", s.ptr, 1);
            gpa.free(s);
        } else {
            _ = c_env.unsetenv("TMPDIR");
        }
    };
    if (builtin.os.tag != .windows) {
        _ = c_env.setenv("TMPDIR", "/nonexistent_ro_dir", 1);
    }

    const repo_metafs = try h.repoStorePath(gpa);
    defer gpa.free(repo_metafs);
    const s_dir_before = try Dir.cwd().statFile(io, repo_metafs, .{});
    const h_dir_before = try Dir.cwd().statFile(io, h.metafs_home, .{});
    const sdb_before = try Dir.cwd().statFile(io, sdb_plain, .{});
    const swal_before = try Dir.cwd().statFile(io, swal_plain, .{});
    const rdb_before = try Dir.cwd().statFile(io, rdb_plain, .{});
    const rwal_before = try Dir.cwd().statFile(io, rwal_plain, .{});

    // Run `--dry-run` commands with TMPDIR=/nonexistent_ro_dir: MUST see `wal-ws` from `state.db-wal`
    // AND its host port from `resources.db-wal`, while creating ZERO `-shm` or `/tmp` files!
    {
        const r = try h.runCli(&.{ "metafs", "create", "dry-2", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const b = (try assertV2OkEnvelope(j.value, "create")).get("bindings").?.object;
        try std.testing.expectEqual(@as(i64, 1), b.get("slot").?.integer);
        try std.testing.expect(b.get("ports").?.object.get("http").?.object.get("value").?.integer != wal_ws_http);
    }
    for ([_][]const [:0]const u8{
        &.{ "metafs", "snap", "wal-ws", "-m", "dry", "--dry-run", "--json" },
        &.{ "metafs", "rm", "wal-ws", "--dry-run", "--json" },
        &.{ "metafs", "ls", "--dry-run", "--json" },
        &.{ "metafs", "sys", "resources", "ls", "--dry-run", "--json" },
        &.{ "metafs", "sys", "gc", "--dry-run", "--json" },
    }) |argv| {
        const r = try h.runCli(argv);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, "/nonexistent_ro_dir", .{}));
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, sshm_plain, .{}));
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, rshm_plain, .{}));
    try std.testing.expectEqual(s_dir_before.mtime.toNanoseconds(), (try Dir.cwd().statFile(io, repo_metafs, .{})).mtime.toNanoseconds());
    try std.testing.expectEqual(h_dir_before.mtime.toNanoseconds(), (try Dir.cwd().statFile(io, h.metafs_home, .{})).mtime.toNanoseconds());
    try std.testing.expectEqual(sdb_before.mtime.toNanoseconds(), (try Dir.cwd().statFile(io, sdb_plain, .{})).mtime.toNanoseconds());
    try std.testing.expectEqual(swal_before.mtime.toNanoseconds(), (try Dir.cwd().statFile(io, swal_plain, .{})).mtime.toNanoseconds());
    try std.testing.expectEqual(rdb_before.mtime.toNanoseconds(), (try Dir.cwd().statFile(io, rdb_plain, .{})).mtime.toNanoseconds());
    try std.testing.expectEqual(rwal_before.mtime.toNanoseconds(), (try Dir.cwd().statFile(io, rwal_plain, .{})).mtime.toNanoseconds());

    // Now lock BOTH `.metafs/` AND `$METAFS_HOME` to `0o555` read-only WITH `TMPDIR=/nonexistent_ro_dir`
    // and NO `-shm` sidecars: both `--dry-run` and live read-only queries MUST still see 100% of WAL rows!
    if (builtin.os.tag != .windows and @hasDecl(std.c, "chmod")) {
        const repo_metafs_z = try gpa.dupeZ(u8, repo_metafs);
        defer gpa.free(repo_metafs_z);
        const home_z = try gpa.dupeZ(u8, h.metafs_home);
        defer gpa.free(home_z);
        try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(repo_metafs_z.ptr, 0o555));
        try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(home_z.ptr, 0o555));
        defer {
            _ = std.c.chmod(repo_metafs_z.ptr, 0o755);
            _ = std.c.chmod(home_z.ptr, 0o755);
        }

        for ([_][]const [:0]const u8{
            &.{ "metafs", "ls", "--dry-run", "--json" },
            &.{ "metafs", "ls", "--json" },
        }) |ls_argv| {
            const r_ls = try h.runCli(ls_argv);
            defer gpa.free(r_ls.stdout);
            defer gpa.free(r_ls.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r_ls.code);
            var j_ls = try parseJsonTree(gpa, r_ls.stdout);
            defer j_ls.deinit();
            const wss = j_ls.value.object.get("data").?.object.get("workspaces").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), wss.len);
            try std.testing.expectEqualStrings("wal-ws", wss[0].object.get("name").?.string);
        }

        for ([_][]const [:0]const u8{
            &.{ "metafs", "sys", "resources", "ls", "--dry-run", "--json" },
            &.{ "metafs", "sys", "resources", "ls", "--json" },
        }) |res_argv| {
            const r_res = try h.runCli(res_argv);
            defer gpa.free(r_res.stdout);
            defer gpa.free(r_res.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r_res.code);
            var j_res = try parseJsonTree(gpa, r_res.stdout);
            defer j_res.deinit();
            const allocs = j_res.value.object.get("data").?.object.get("allocations").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), allocs.len);
        }

        for ([_][]const [:0]const u8{
            &.{ "metafs", "snap", "wal-ws", "-m", "dry-ro", "--dry-run", "--json" },
            &.{ "metafs", "rm", "wal-ws", "--dry-run", "--json" },
            &.{ "metafs", "create", "dry-3", "--dry-run", "--json" },
            &.{ "metafs", "sys", "gc", "--dry-run", "--json" },
        }) |ro_argv| {
            const r_ro = try h.runCli(ro_argv);
            defer gpa.free(r_ro.stdout);
            defer gpa.free(r_ro.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r_ro.code);
        }

        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, "/nonexistent_ro_dir", .{}));
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, sshm_plain, .{}));
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, rshm_plain, .{}));

        // Unlock `.metafs/` to replace `state.db-wal` with an unopenable symlink loop and confirm
        // fail-closed `DB_OPEN_FAILED` (NEVER silent fallback to stale 0-workspace `immutable=1`!).
        try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(repo_metafs_z.ptr, 0o755));
        try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(home_z.ptr, 0o755));
        try Dir.cwd().deleteFile(io, swal_plain);
        try Dir.cwd().symLink(io, "state.db-wal", swal_plain, .{});
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "ls", "--dry-run", "--json" }, .general_error, "DB_OPEN_FAILED");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "ls", "--json" }, .general_error, "DB_OPEN_FAILED");
        try Dir.cwd().deleteFile(io, swal_plain);
        try Dir.cwd().writeFile(io, .{ .sub_path = swal_plain, .data = saved_swal });
    }
}
