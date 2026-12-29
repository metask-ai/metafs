//! Consolidated E2E JSON_SCHEMA_V2 envelopes, --dry-run effects parity, sys pool validation, and future-mtime clamp tests.
//! Consolidates legacy E2E 22, 25, 48.

const std = @import("std");
const core = @import("core");
const store = @import("store");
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
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "cpp,zig", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "sys init");
    }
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
        .owner_token = null, .requested_jobs = 1, .global_max_jobs_override = 4, .lease_mode = .pooled,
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
        &.{ "metafs", "sys", "warm", "skew-ws", "--dry-run", "--json" },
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

test "E2E Warm Dispatch: polyglot rust+zig requires explicit --adapter and rejects cross-adapter flags" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--adapters", "rust,zig", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "sys init");
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "poly", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, "create");
    }

    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "warm", "poly", "--dry-run", "--json" }, .usage_or_config, "INVALID_ARGUMENT");

    {
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "poly", "--adapter", "zig", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys warm");
        try std.testing.expectEqualStrings("zig", data.get("adapter").?.string);
        try std.testing.expectEqualStrings("", data.get("optimize").?.string);
        try std.testing.expectEqualStrings("", data.get("step").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "warm", "poly", "--adapter", "rust", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys warm");
        try std.testing.expectEqualStrings("rust", data.get("adapter").?.string);
    }

    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "warm", "poly", "--adapter", "zig", "--profile", "release", "--dry-run", "--json" }, .usage_or_config, "INVALID_ARGUMENT");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "warm", "poly", "--adapter", "rust", "--optimize", "ReleaseSafe", "--dry-run", "--json" }, .usage_or_config, "INVALID_ARGUMENT");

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
