//! Consolidated E2E exec, build-slot lease, PGID survival, try signal recovery, disk floor, and WAL concurrency tests.
//! Consolidates legacy E2E 4, 5 (ACTIVE_LEASE), 10, 16, 18, 38, 40, 47 (try), 59 (try + needs_doctor).

const std = @import("std");
const core = @import("core");
const store = @import("store");
const cli = @import("cli");
const hmod = @import("harness.zig");
const Harness = hmod.Harness;
const parseJsonTree = hmod.parseJsonTree;
const assertEffectsObjectKeys = hmod.assertEffectsObjectKeys;
const expectCliErrorCode = hmod.expectCliErrorCode;
const runMetafsSubproc = hmod.runMetafsSubproc;
const Io = std.Io;
const Dir = Io.Dir;

test "E2E Exec & Lease 1: subprocess pooled/--no-slot leases, SIGKILL PGID survival, revoke, try signals, and needs_doctor guard" {
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    // 1. `metafs leases` before init is read-only and creates neither METAFS_HOME nor state.db (E2E 38).
    const base_dir = Dir.path.dirname(h.metafs_home).?;
    const missing_home = try Dir.path.join(gpa, &.{ base_dir, "nonexistent-metafs-home" });
    defer gpa.free(missing_home);
    {
        var ro_env = try h.env_map.clone(gpa);
        defer ro_env.deinit();
        try ro_env.put("METAFS_HOME", missing_home);
        var out_buf: [4096]u8 = undefined;
        var err_buf: [1024]u8 = undefined;
        var out_w: Io.Writer = .fixed(&out_buf);
        var err_w: Io.Writer = .fixed(&err_buf);
        const code = cli.runWithEnv(gpa, h.io, &ro_env, h.repo_root, &.{ "metafs", "leases", "--json" }, &out_w, &err_w);
        try std.testing.expectEqual(core.ExitCode.ok, code);
        var j = try parseJsonTree(gpa, out_w.buffered());
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("global_max_jobs").?.integer >= 1);
        try std.testing.expectEqual(@as(i64, 0), data.get("used_pooled_jobs").?.integer);
        try std.testing.expectEqual(@as(usize, 0), data.get("leases").?.array.items.len);
        try std.testing.expect(!h.fileExists(missing_home, "state.db"));
    }
    {
        var out_buf: [1024]u8 = undefined;
        var err_buf: [1024]u8 = undefined;
        var out_w: Io.Writer = .fixed(&out_buf);
        var err_w: Io.Writer = .fixed(&err_buf);
        const code = cli.runWithEnv(gpa, h.io, &h.env_map, h.repo_root, &.{ "metafs", "leases" }, &out_w, &err_w);
        try std.testing.expectEqual(core.ExitCode.ok, code);
        try std.testing.expectEqualStrings("(no active or zombie leases)\n", out_w.buffered());
        try std.testing.expect(!h.fileExists(h.metafs_home, "state.db"));
    }

    // Initialize repo and workspace.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var ws_id: []u8 = undefined;
    var ws_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "exec-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        ws_id = try gpa.dupe(u8, d.get("node_id").?.string);
        ws_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(ws_id);
    defer gpa.free(ws_work);

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    const locks_dir = try h.projectLocksDir(gpa);
    defer gpa.free(locks_dir);
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    const rlocks_dir = try h.resourcesLocksDir(gpa);
    defer gpa.free(rlocks_dir);
    var rdb = try store.Db.openFile(rdb_z);
    defer rdb.close();
    try rdb.initHostResourcesSchema();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);
    var ws_rec = (try h.getHydratedWs(gpa, &db, ws_id)).?;
    defer ws_rec.deinit(gpa);
    const ws_tok = ws_rec.host_alloc_token orelse ws_id;

    // 2. Real exec METAFS_* env, exit 42 passthrough, METAFS_LEASE_MODE/ID, nested pooled guard (E2E 10, 38).
    {
        var out_w: Io.Writer.Allocating = .init(gpa);
        defer out_w.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        const code = cli.runWithEnvCode(gpa, h.io, &h.env_map, h.repo_root, &.{
            "metafs",                                                                                                                    "exec", "exec-ws", "--jobs", "2", "--", "sh", "-c",
            "printf '%s|%s|%s|%s' \"$METAFS_NODE_ID\" \"$METAFS_BUILD_JOBS\" \"$METAFS_LEASE_MODE\" \"$METAFS_LEASE_ID\" > env_out.txt",
        }, &out_w.writer, &err_w.writer);
        try std.testing.expectEqual(@as(u8, 0), code);
        const env_out = try h.readFile(ws_work, "env_out.txt");
        defer gpa.free(env_out);
        const prefix = try std.fmt.allocPrint(gpa, "{s}|2|pooled|", .{ws_id});
        defer gpa.free(prefix);
        try std.testing.expect(std.mem.startsWith(u8, env_out, prefix));
        try std.testing.expect(env_out.len > prefix.len);
    }
    {
        var out_w: Io.Writer.Allocating = .init(gpa);
        defer out_w.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        const code = cli.runWithEnvCode(gpa, h.io, &h.env_map, h.repo_root, &.{
            "metafs",                                                                              "exec", "exec-ws", "--no-slot", "--", "sh", "-c",
            "printf '%s|%s' \"$METAFS_LEASE_MODE\" \"$METAFS_LEASE_ID\" > env_unp.txt && exit 42",
        }, &out_w.writer, &err_w.writer);
        try std.testing.expectEqual(@as(u8, 42), code);
        const body = try h.readFile(ws_work, "env_unp.txt");
        defer gpa.free(body);
        try std.testing.expect(std.mem.startsWith(u8, body, "unpooled|"));
    }
    {
        const active = try store.listActiveBuildSlots(gpa, &rdb);
        defer store.freeRecords(store.BuildSlotLeaseRecord, gpa, active);
        try std.testing.expectEqual(@as(usize, 0), active.len);
    }
    {
        var pooled_env = try h.env_map.clone(gpa);
        defer pooled_env.deinit();
        try pooled_env.put("METAFS_LEASE_MODE", "pooled");
        for (&[_]bool{ false, true }) |dry| {
            var out_buf: [2048]u8 = undefined;
            var err_buf: [1024]u8 = undefined;
            var out_w: Io.Writer = .fixed(&out_buf);
            var err_w: Io.Writer = .fixed(&err_buf);
            const argv_real = [_][:0]const u8{ "metafs", "exec", "exec-ws", "--json", "--", "true" };
            const argv_dry = [_][:0]const u8{ "metafs", "exec", "exec-ws", "--dry-run", "--json", "--", "true" };
            const code = cli.runWithEnvCode(gpa, h.io, &pooled_env, h.repo_root, if (dry) &argv_dry else &argv_real, &out_w, &err_w);
            try std.testing.expectEqual(@as(u8, 3), code);
            var j = try parseJsonTree(gpa, out_w.buffered());
            defer j.deinit();
            try std.testing.expectEqualStrings("NESTED_POOLED_EXEC", j.value.object.get("error").?.object.get("code").?.string);
        }
        var out_buf: [1024]u8 = undefined;
        var err_buf: [1024]u8 = undefined;
        var out_w: Io.Writer = .fixed(&out_buf);
        var err_w: Io.Writer = .fixed(&err_buf);
        try std.testing.expectEqual(@as(u8, 0), cli.runWithEnvCode(gpa, h.io, &pooled_env, h.repo_root, &.{ "metafs", "exec", "exec-ws", "--no-slot", "--dry-run", "--json", "--", "true" }, &out_w, &err_w));
    }

    // 3. Real subprocess pooled (holder_pgid) & --no-slot block restore/rm, and SIGKILL wrapper retains grandchild lease (E2E 16, 18).
    {
        var child = try std.process.spawn(h.io, .{
            .argv = &.{ test_bin, "exec", "exec-ws", "--jobs", "1", "--", "sh", "-c", "echo $$ > pg.pid; while [ ! -f release.gate ]; do sleep 0.05; done" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        var waited = false;
        defer if (!waited) {
            h.writeFile(ws_work, "release.gate", "1") catch {};
            _ = child.wait(h.io) catch {};
        };
        var tries: usize = 0;
        while (tries < 150 and !h.fileExists(ws_work, "pg.pid")) : (tries += 1) {
            try h.io.sleep(Io.Duration.fromMilliseconds(20), .awake);
        }
        try std.testing.expect(h.fileExists(ws_work, "pg.pid"));
        const active = try store.listActiveBuildSlots(gpa, &rdb);
        defer store.freeRecords(store.BuildSlotLeaseRecord, gpa, active);
        try std.testing.expectEqual(@as(usize, 1), active.len);
        try std.testing.expect(active[0].holder_pgid > 0 and active[0].pgid_start_time_ms > 0);
        try std.testing.expectEqual(store.LeaseMode.pooled, active[0].lease_mode);

        var rb_res = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "restore", "exec-ws", "exec-ws@base", "--json" });
        defer rb_res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 3), rb_res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, rb_res.stdout, "ACTIVE_LEASE") != null);
        var rm_res = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "rm", "exec-ws", "--discard-unexported", "--json" });
        defer rm_res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 3), rm_res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, rm_res.stdout, "ACTIVE_LEASE") != null);
        try h.writeFile(ws_work, "release.gate", "1");
        try std.testing.expectEqual(@as(u8, 0), (try child.wait(h.io)).exited);
        waited = true;
    }
    {
        var child = try std.process.spawn(h.io, .{
            .argv = &.{ test_bin, "exec", "exec-ws", "--no-slot", "--", "sh", "-c", "sleep 10 & gc=$!; echo $$ > sh.pid; echo $gc > gc.pid; wait $gc" },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        var tries: usize = 0;
        while (tries < 150 and (!h.fileExists(ws_work, "gc.pid") or !h.fileExists(ws_work, "sh.pid"))) : (tries += 1) {
            try h.io.sleep(Io.Duration.fromMilliseconds(20), .awake);
        }
        try std.testing.expect(h.fileExists(ws_work, "gc.pid") and h.fileExists(ws_work, "sh.pid"));
        const sh_pid_raw = try h.readFile(ws_work, "sh.pid");
        defer gpa.free(sh_pid_raw);
        const sh_pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, sh_pid_raw, " \t\r\n"), 10);
        const gc_pid_raw = try h.readFile(ws_work, "gc.pid");
        defer gpa.free(gc_pid_raw);
        const gc_pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, gc_pid_raw, " \t\r\n"), 10);
        defer _ = std.c.kill(-sh_pid, std.posix.SIG.KILL);

        // First verify live --no-slot blocks restore/rm before SIGKILLing wrapper.
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "exec-ws", "exec-ws@base", "--json" }, .state_conflict, "ACTIVE_LEASE");
        _ = std.c.kill(child.id.?, std.posix.SIG.KILL);
        _ = try child.wait(h.io);

        {
            const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expectEqual(@as(i64, 0), j.value.object.get("data").?.object.get("zombie_slots_found").?.integer);
        }
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "exec-ws", "--discard-unexported", "--json" }, .state_conflict, "ACTIVE_LEASE");
        _ = std.c.kill(gc_pid, std.posix.SIG.KILL);
        var wait_i: usize = 0;
        while (wait_i < 150 and std.c.kill(-sh_pid, @enumFromInt(0)) == 0) : (wait_i += 1) {
            try h.io.sleep(Io.Duration.fromMilliseconds(20), .awake);
        }
        {
            const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("zombie_slots_reclaimed").?.integer);
        }
    }

    // 4. Saturating lease (SLOT_TIMEOUT), 9-field leases schema, sys lease revoke --ack-unsafe, reused-PID op doctor, zombie & Spotlight (E2E 10, 38, 40).
    const my_pid = store.currentPid();
    const my_start = store.getProcessStartTimeMs(my_pid) orelse return error.TestUnexpectedResult;
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "lease", "revoke", "0", "--ack-unsafe", "--json" }, .usage_or_config, "INVALID_ARGUMENT");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "lease", "revoke", "1", "--json" }, .usage_or_config, "ACK_UNSAFE_REQUIRED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "lease", "revoke", "99999", "--ack-unsafe", "--json" }, .state_conflict, "LEASE_NOT_FOUND");
    {
        var ins = try rdb.prepare("INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms) VALUES (?, ?, ?, 999, 1024, 1, 1);");
        defer ins.deinit();
        try ins.bindInt64(1, my_pid);
        try ins.bindInt64(2, my_start);
        try ins.bindText(3, ws_tok);
        try ins.execDone();
    }
    {
        const r = try h.runCli(&.{ "metafs", "exec", "exec-ws", "--slot-wait-timeout", "0", "--json", "--", "true" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.slot_timeout, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const err_obj = j.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("SLOT_TIMEOUT", err_obj.get("code").?.string);
        const msg = err_obj.get("message").?.string;
        const hint = err_obj.get("hint").?.string;
        try std.testing.expect(std.mem.indexOf(u8, msg, "active pooled lease") != null);
        try std.testing.expect(std.mem.indexOf(u8, hint, "metafs leases") != null);
        try std.testing.expect(std.mem.indexOf(u8, hint, "--jobs") != null);
        try std.testing.expect(!std.mem.eql(u8, hint, "retry or pass --no-slot"));
    }
    try rdb.exec("DELETE FROM build_slot_leases;");
    // Subprocess E2E: multi-call zig_shim injects -j3 inside `sh -c`, preserves explicit -j1 & non-build args,
    // coexists with git_shim=readonly in PATH, and degrades cleanly when `zig` is absent from PATH.
    {
        const fake_zig_dir = try Dir.path.join(gpa, &.{ base_dir, "fake-zig-bin" });
        defer gpa.free(fake_zig_dir);
        try Dir.cwd().createDirPath(h.io, fake_zig_dir);
        const fake_zig_path = try Dir.path.join(gpa, &.{ fake_zig_dir, "zig" });
        defer gpa.free(fake_zig_path);
        {
            var f = try Dir.cwd().createFile(h.io, fake_zig_path, .{ .truncate = true, .permissions = .fromMode(0o755) });
            defer f.close(h.io);
            try f.writeStreamingAll(h.io, "#!/bin/sh\nprintf 'ZIG:%s\\n' \"$*\"\n");
        }
        var shim_env = try h.env_map.clone(gpa);
        defer shim_env.deinit();
        const orig_path = h.env_map.get("PATH") orelse "/usr/bin:/bin";
        const zig_path_env = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ fake_zig_dir, orig_path });
        defer gpa.free(zig_path_env);
        try shim_env.put("PATH", zig_path_env);

        var r = try runMetafsSubproc(
            gpa,
            h.io,
            test_bin,
            h.repo_root,
            &shim_env,
            &.{ "exec", "exec-ws", "--jobs", "3", "--git-shim=readonly", "--", "sh", "-c", "zig build test:a && zig build -j1 test:b && zig version && git rev-parse HEAD && out=$(env -i PATH=\"$PATH\" zig version) && printf 'SCRUBBED:%s\\n' \"$out\"" },
        );
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "ZIG:build -j3 test:a\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "ZIG:build -j1 test:b\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "ZIG:build -j3 -j1 test:b\n") == null);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "ZIG:version\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "SCRUBBED:ZIG:version\n") != null);
        var saw_sha = false;
        var lines = std.mem.splitScalar(u8, r.stdout, '\n');
        while (lines.next()) |line| {
            if (core.isFullHexSha(line)) saw_sha = true;
        }
        try std.testing.expect(saw_sha);

        const empty_zig_dir = try Dir.path.join(gpa, &.{ base_dir, "empty-zig-bin" });
        defer gpa.free(empty_zig_dir);
        try Dir.cwd().createDirPath(h.io, empty_zig_dir);
        try shim_env.put("PATH", empty_zig_dir);
        var r_no_zig = try runMetafsSubproc(
            gpa,
            h.io,
            test_bin,
            h.repo_root,
            &shim_env,
            &.{ "exec", "exec-ws", "--no-slot", "--", "/bin/sh", "-c", "exit 0" },
        );
        defer r_no_zig.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_no_zig.exit_code);
    }
    const live_slot = try store.acquireBuildSlot(gpa, h.io, &rdb, rlocks_dir, .{
        .owner_token = ws_tok,
        .repo_db = &db,
        .repo_node_id = ws_id,
        .repo_locks_dir = locks_dir,
        .requested_jobs = 1,
        .global_max_jobs_override = 4,
        .lease_mode = .pooled,
    });
    try rdb.exec("INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode) VALUES (999999999, 1000, 0, 0, NULL, 2, 1800, 5, 5, 'pooled');");
    const dead_slot_id = rdb.lastInsertRowId();
    {
        const r = try h.runCli(&.{ "metafs", "leases", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqual(@as(i64, 3), data.get("used_pooled_jobs").?.integer);
        const leases = data.get("leases").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), leases.len);
        const item = leases[0].object;
        for ([_][]const u8{ "slot_id", "owner_token", "workspace_name", "holder_pid", "holder_pgid", "jobs_granted", "lease_mode", "acquired_at_ms", "alive_status" }) |k| {
            try std.testing.expect(item.get(k) != null);
        }
        try std.testing.expectEqualStrings("alive", item.get("alive_status").?.string);
        try std.testing.expectEqual(dead_slot_id, leases[1].object.get("slot_id").?.integer);
        try std.testing.expectEqualStrings("dead", leases[1].object.get("alive_status").?.string);
    }
    var live_id_buf: [32]u8 = undefined;
    const live_id_z = try std.fmt.bufPrintZ(&live_id_buf, "{d}", .{live_slot.slot_id});
    {
        const r = try h.runCli(&.{ "metafs", "sys", "lease", "revoke", live_id_z, "--ack-unsafe", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("data").?.object.get("lease_revoked").?.bool);
        try std.testing.expect(std.mem.indexOf(u8, j.value.object.get("warnings").?.array.items[0].string, "AUDIT") != null);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "lease", "revoke", live_id_z, "--ack-unsafe" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "AUDIT: force-revoked build slot lease") != null);
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "lease", "revoke", live_id_z, "--ack-unsafe", "--json" }, .state_conflict, "LEASE_NOT_FOUND");
    // Reused-PID op + dead lease + missing Spotlight marker repaired by doctor --repair.
    try store.beginOpWithStartTime(&db, "op_reused_pid01", repo_rec.repo_id, ws_id, .snap, .write_snap, "{}", my_pid, my_start + 60_000, 100);
    if (@import("builtin").os.tag == .macos) {
        const ws_marker = try Dir.path.join(gpa, &.{ repo_rec.ws_root_path, ".metadata_never_index" });
        defer gpa.free(ws_marker);
        Dir.cwd().deleteFile(h.io, ws_marker) catch {};
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expect(data.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), data.get("ops_reconciled").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("zombie_slots_reclaimed").?.integer);
        if (@import("builtin").os.tag == .macos) {
            try std.testing.expectEqual(@as(i64, 1), data.get("spotlight_markers_repaired").?.integer);
        }
    }

    // Pre-v2 leases DB read-only compat (E2E 40).
    {
        const legacy_home = try Dir.path.join(gpa, &.{ base_dir, "legacy-home" });
        defer gpa.free(legacy_home);
        try Dir.cwd().createDirPath(h.io, legacy_home);
        const ldb_plain = try store.hostResourcesDbPath(gpa, legacy_home);
        defer gpa.free(ldb_plain);
        const ldb_z = try gpa.dupeZ(u8, ldb_plain);
        defer gpa.free(ldb_z);
        {
            var ldb = try store.Db.openFile(ldb_z);
            defer ldb.close();
            try ldb.exec("CREATE TABLE build_slot_leases (slot_id INTEGER PRIMARY KEY AUTOINCREMENT, holder_pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL, node_id TEXT, adapter TEXT NOT NULL, jobs_granted INTEGER NOT NULL, mem_budget_mb INTEGER NOT NULL, acquired_at_ms INTEGER NOT NULL, heartbeat_at_ms INTEGER NOT NULL, command TEXT NOT NULL DEFAULT ''); INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, node_id, adapter, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, command) VALUES (999999999, 1000, NULL, 'rust', 2, 1800, 10, 10, 'pre-v2-cmd');");
        }
        var ro_env = try h.env_map.clone(gpa);
        defer ro_env.deinit();
        try ro_env.put("METAFS_HOME", legacy_home);
        var out_buf: [4096]u8 = undefined;
        var err_buf: [1024]u8 = undefined;
        var out_w: Io.Writer = .fixed(&out_buf);
        var err_w: Io.Writer = .fixed(&err_buf);
        try std.testing.expectEqual(core.ExitCode.ok, cli.runWithEnv(gpa, h.io, &ro_env, h.repo_root, &.{ "metafs", "leases", "--json" }, &out_w, &err_w));
        var j = try parseJsonTree(gpa, out_w.buffered());
        defer j.deinit();
        const item = j.value.object.get("data").?.object.get("leases").?.array.items[0].object;
        try std.testing.expectEqual(@as(i64, 0), item.get("holder_pgid").?.integer);
        try std.testing.expectEqualStrings("pooled", item.get("lease_mode").?.string);
        try std.testing.expectEqualStrings("dead", item.get("alive_status").?.string);
        try std.testing.expect(item.get("owner_token").? == .null);
        var ldb_ro = try store.Db.openFileReadOnly(ldb_z);
        defer ldb_ro.close();
        try std.testing.expect(!(try ldb_ro.hasColumn("PRAGMA table_info(build_slot_leases);", "holder_pgid")));
    }

    // 5. `try` batch: dry-run, exit 0, exit 7, SIGINT/SIGTERM, failed auto-restore single JSON line, and exec needs_doctor NODE_BUSY (E2E 47, 59).
    try h.writeFile(ws_work, "src.txt", "before-try\n");
    {
        const r = try h.runCli(&.{ "metafs", "try", "exec-ws", "--dry-run", "--json", "--", "true" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const eff = try assertEffectsObjectKeys(j.value.object.get("effects").?);
        try std.testing.expect(eff.get("snapshots_created").?.array.items.len >= 1);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "try", "exec-ws", "--json", "--", "sh", "-c", "printf 'kept\\n' > src.txt" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        const got = try h.readFile(ws_work, "src.txt");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("kept\n", got);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "try", "exec-ws", "--json", "--", "sh", "-c", "printf 'reverted\\n' > src.txt; exit 7" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 7), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("auto_restored").?.bool);
        const got = try h.readFile(ws_work, "src.txt");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("kept\n", got);
    }
    for ([_]std.posix.SIG{ std.posix.SIG.INT, std.posix.SIG.TERM }) |sig| {
        const marker_rel = if (sig == std.posix.SIG.INT) "sigint.ready" else "sigterm.ready";
        const cmd_str = try std.fmt.allocPrint(gpa, "printf 'mid-sig\\n' > src.txt; touch {s}; sleep 10", .{marker_rel});
        defer gpa.free(cmd_str);
        var child = try std.process.spawn(h.io, .{
            .argv = &.{ test_bin, "try", "exec-ws", "--", "sh", "-c", cmd_str },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        var tries: usize = 0;
        while (tries < 150 and !h.fileExists(ws_work, marker_rel)) : (tries += 1) {
            try h.io.sleep(Io.Duration.fromMilliseconds(20), .awake);
        }
        try std.testing.expect(h.fileExists(ws_work, marker_rel));
        _ = std.c.kill(child.id.?, sig);
        _ = try child.wait(h.io);
        const got = try h.readFile(ws_work, "src.txt");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("kept\n", got);
    }
    // Issue 3C: caught SIGINT that gracefully saves work and exits 0 MUST NOT be clobbered with 130 or rolled back;
    // caught SIGINT that exits non-zero (exit 9) MUST honor exit 9 and auto-restore!
    {
        const ppid0_file = try Dir.path.join(gpa, &.{ h.metafs_home, "try_trap0.ppid" });
        defer gpa.free(ppid0_file);
        Dir.cwd().deleteFile(h.io, ppid0_file) catch {};
        const killer0_cmd = try std.fmt.allocPrint(
            gpa,
            "i=0; while [ $i -lt 300 ] && [ ! -s '{s}' ]; do sleep 0.01; i=$((i+1)); done; kill -INT \"$(cat '{s}')\"",
            .{ ppid0_file, ppid0_file },
        );
        defer gpa.free(killer0_cmd);
        var killer0 = try std.process.spawn(h.io, .{
            .argv = &.{ "/bin/sh", "-c", killer0_cmd },
            .environ_map = &h.env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer _ = killer0.wait(h.io) catch {};

        const trap0_cmd = try std.fmt.allocPrint(
            gpa,
            "trap 'printf \"graceful-sigint-save\\n\" > src.txt; exit 0' INT; printf '%s\\n' \"$PPID\" > '{s}'; i=0; while [ $i -lt 300 ]; do sleep 0.02; i=$((i+1)); done; exit 99",
            .{ppid0_file},
        );
        defer gpa.free(trap0_cmd);
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "try", "exec-ws", "--no-slot", "--json", "--", "sh", "-c", trap0_cmd });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);

        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqual(@as(i64, 0), data.get("exit_code").?.integer);
        try std.testing.expect(data.get("signal").? == .null);
        try std.testing.expect(!data.get("auto_restored").?.bool);

        const got = try h.readFile(ws_work, "src.txt");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("graceful-sigint-save\n", got);
    }
    {
        const ppid9_file = try Dir.path.join(gpa, &.{ h.metafs_home, "try_trap9.ppid" });
        defer gpa.free(ppid9_file);
        Dir.cwd().deleteFile(h.io, ppid9_file) catch {};
        const killer9_cmd = try std.fmt.allocPrint(
            gpa,
            "i=0; while [ $i -lt 300 ] && [ ! -s '{s}' ]; do sleep 0.01; i=$((i+1)); done; kill -INT \"$(cat '{s}')\"",
            .{ ppid9_file, ppid9_file },
        );
        defer gpa.free(killer9_cmd);
        var killer9 = try std.process.spawn(h.io, .{
            .argv = &.{ "/bin/sh", "-c", killer9_cmd },
            .environ_map = &h.env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer _ = killer9.wait(h.io) catch {};

        const trap9_cmd = try std.fmt.allocPrint(
            gpa,
            "trap 'printf \"aborted-sigint\\n\" > src.txt; exit 9' INT; printf '%s\\n' \"$PPID\" > '{s}'; i=0; while [ $i -lt 300 ]; do sleep 0.02; i=$((i+1)); done; exit 99",
            .{ppid9_file},
        );
        defer gpa.free(trap9_cmd);
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "try", "exec-ws", "--no-slot", "--json", "--", "sh", "-c", trap9_cmd });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 9), r.exit_code);

        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqual(@as(i64, 9), data.get("exit_code").?.integer);
        try std.testing.expect(data.get("signal").? == .null);
        try std.testing.expect(data.get("auto_restored").?.bool);

        const got = try h.readFile(ws_work, "src.txt");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("graceful-sigint-save\n", got);
    }
    // Failed auto-restore emits strictly ONE JSON line + warning (E2E 59 / B.11).
    {
        const cmd_str = try std.fmt.allocPrint(gpa, "rm -f '{s}'; mkdir '{s}'; exit 7", .{ ws_rec.index_path, ws_rec.index_path });
        defer gpa.free(cmd_str);
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "try", "exec-ws", "--no-slot", "--json", "--", "sh", "-c", cmd_str });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 7), r.exit_code);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.stdout, "\n"));
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("data").?.object.get("auto_restored").?.bool);
        try std.testing.expect(j.value.object.get("warnings").?.array.items.len >= 1);
    }
    // exec rejects needs_doctor op with NODE_BUSY.
    try store.beginOp(&db, "op_nd_exec_b11", repo_rec.repo_id, ws_id, .snap, .write_snap, "{}", 999_999_999, 1);
    try store.updateOpStep(&db, "op_nd_exec_b11", .ref_written, "{}", 1);
    try store.markOpStatus(&db, "op_nd_exec_b11", .needs_doctor, "stuck", 2);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "exec", "exec-ws", "--no-slot", "--json", "--", "true" }, .state_conflict, "NODE_BUSY");
}

test "E2E Composite Ledger: zero HOME touch for --no-slot/readonly and split-brain lease accounting/guards/doctor" {
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    var ws_id: []u8 = undefined;
    var ws_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "comp-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        ws_id = try gpa.dupe(u8, d.get("node_id").?.string);
        ws_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(ws_id);
    defer gpa.free(ws_work);

    // 1. With unreadable/unwritable METAFS_HOME (0o000), `--no-slot` and read-only commands succeed without touching HOME.
    if (@hasDecl(std.c, "chmod") and (!@hasDecl(std.c, "geteuid") or std.c.geteuid() != 0)) {
        const base_dir = Dir.path.dirname(h.metafs_home).?;
        const locked_home = try Dir.path.join(gpa, &.{ base_dir, "locked_home_000" });
        defer gpa.free(locked_home);
        try Dir.cwd().createDirPath(h.io, locked_home);
        const locked_z = try gpa.dupeZ(u8, locked_home);
        defer gpa.free(locked_z);
        _ = std.c.chmod(locked_z.ptr, 0o000);
        defer _ = std.c.chmod(locked_z.ptr, 0o755);

        var env_000 = try h.env_map.clone(gpa);
        defer env_000.deinit();
        try env_000.put("METAFS_HOME", locked_home);

        try h.writeFile(ws_work, "src.txt", "offline-edit\n");
        const cmds = [_][]const []const u8{
            &.{ "exec", "comp-ws", "--no-slot", "--", "true" },
            &.{ "ls", "--json" },
            &.{ "status", "comp-ws", "--json" },
            &.{ "snap", "comp-ws", "-m", "s1", "--json" },
        };
        for (cmds) |argv| {
            var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env_000, argv);
            defer r.deinit(gpa);
            if (r.exit_code != 0) {
                std.debug.print("locked-home cmd failed ({any}): {s}\n{s}\n", .{ argv, r.stdout, r.stderr });
            }
            try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        }
    }

    // 2. Simulate split-brain: live pooled lease in repo-local state.db + live pooled lease in global resources.db.
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    var rdb = try store.Db.openFile(rdb_z);
    defer rdb.close();
    try rdb.initHostResourcesSchema();

    var ws_rec = (try h.getHydratedWs(gpa, &db, ws_id)).?;
    defer ws_rec.deinit(gpa);
    const ws_tok = ws_rec.host_alloc_token orelse ws_id;

    // Spawn two distinct live child processes so cross-DB dedup keeps both leases.
    var child_local = try std.process.spawn(h.io, .{ .argv = &.{ "sleep", "30" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer {
        _ = std.c.kill(child_local.id.?, std.posix.SIG.KILL);
        _ = child_local.wait(h.io) catch {};
    }
    var child_global = try std.process.spawn(h.io, .{ .argv = &.{ "sleep", "30" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer {
        _ = std.c.kill(child_global.id.?, std.posix.SIG.KILL);
        _ = child_global.wait(h.io) catch {};
    }
    const local_pid: i64 = @intCast(child_local.id.?);
    const local_start = store.getProcessStartTimeMs(local_pid) orelse return error.TestUnexpectedResult;
    const global_pid: i64 = @intCast(child_global.id.?);
    const global_start = store.getProcessStartTimeMs(global_pid) orelse return error.TestUnexpectedResult;

    {
        var ins = try db.prepare("INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode) VALUES (?, ?, ?, 500, 1024, 1, 1, 'pooled');");
        defer ins.deinit();
        try ins.bindInt64(1, local_pid);
        try ins.bindInt64(2, local_start);
        try ins.bindText(3, ws_tok);
        try ins.execDone();
    }
    // Check ACTIVE_LEASE blocks unsandboxed `rm` and `restore` even while global resources.db is empty!
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "comp-ws", "--discard-unexported", "--json" }, .state_conflict, "ACTIVE_LEASE");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "comp-ws", "comp-ws@base", "--json" }, .state_conflict, "ACTIVE_LEASE");
    // Check write-side acquireBuildSlot rejects oversubscription from peer local lease!
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "exec", "comp-ws", "--slot-wait-timeout", "0", "--json", "--", "true" }, .slot_timeout, "SLOT_TIMEOUT");

    // Add live lease to global resources.db -> `leases --json` reports composite scope with sum of both.
    {
        var ins = try rdb.prepare("INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode) VALUES (?, ?, 'tok_other_ws', 3, 1024, 2, 2, 'pooled');");
        defer ins.deinit();
        try ins.bindInt64(1, global_pid);
        try ins.bindInt64(2, global_start);
        try ins.execDone();
    }
    {
        const r = try h.runCli(&.{ "metafs", "leases", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("composite", data.get("ledger_scope").?.string);
        try std.testing.expectEqual(@as(i64, 503), data.get("used_pooled_jobs").?.integer);
        const leases = data.get("leases").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), leases.len);
        try std.testing.expectEqualStrings("global", leases[0].object.get("ledger").?.string);
        try std.testing.expectEqualStrings("repo_local", leases[1].object.get("ledger").?.string);
    }
    {
        var local_env = try h.env_map.clone(gpa);
        defer local_env.deinit();
        try local_env.put("METAFS_HOST_RESOURCES", "local");
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &local_env, &.{ "leases", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("repo_fallback", data.get("ledger_scope").?.string);
        try std.testing.expectEqual(@as(i64, 500), data.get("used_pooled_jobs").?.integer);
    }

    // Add zombie lease in repo-local state.db -> `sys doctor --repair` detects and reclaims it even with global primary!
    try db.exec("INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode) VALUES (999999998, 1000, 0, 0, NULL, 1, 900, 3, 3, 'pooled');");
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqual(@as(i64, 1), data.get("zombie_slots_found").?.integer);
        try std.testing.expectEqual(@as(i64, 1), data.get("zombie_slots_reclaimed").?.integer);
    }
    try rdb.exec("DELETE FROM build_slot_leases;");
    try db.exec("DELETE FROM build_slot_leases;");
}

test "reverse split-brain: 0o555 METAFS_HOME falls back to immutable peer DB and blocks exec/rm/restore" {
    if (!@hasDecl(std.c, "chmod") or (@hasDecl(std.c, "geteuid") and std.c.geteuid() == 0)) {
        return error.SkipZigTest;
    }
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    var repo_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        repo_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("repo_id").?.string);
    }
    defer gpa.free(repo_id);

    var baseline = try hmod.HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer baseline.deinit(gpa);

    var ws_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "rev-ws", "--from", "host", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
    }
    defer gpa.free(ws_id);

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var ws_tok: []u8 = undefined;
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        var ws_rec = (try h.getHydratedWs(gpa, &db, ws_id)).?;
        defer ws_rec.deinit(gpa);
        ws_tok = try gpa.dupe(u8, ws_rec.host_alloc_token orelse ws_id);
    }
    defer gpa.free(ws_tok);

    var child_global = try std.process.spawn(h.io, .{ .argv = &.{ "sleep", "30" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer {
        _ = std.c.kill(child_global.id.?, std.posix.SIG.KILL);
        _ = child_global.wait(h.io) catch {};
    }
    const global_pid: i64 = @intCast(child_global.id.?);
    const global_start = store.getProcessStartTimeMs(global_pid) orelse return error.TestUnexpectedResult;

    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    {
        var rdb = try store.Db.openFile(rdb_z);
        defer rdb.close();
        try rdb.initHostResourcesSchema();
        var ins = try rdb.prepare("INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode) VALUES (?, ?, ?, 500, 1024, 1, 1, 'pooled');");
        defer ins.deinit();
        try ins.bindInt64(1, global_pid);
        try ins.bindInt64(2, global_start);
        try ins.bindText(3, ws_tok);
        try ins.execDone();
        try rdb.exec("PRAGMA wal_checkpoint(TRUNCATE);");
    }

    const metafs_home_z = try gpa.dupeZ(u8, h.metafs_home);
    defer gpa.free(metafs_home_z);
    const locks_dir = try Dir.path.join(gpa, &.{ h.metafs_home, "locks" });
    defer gpa.free(locks_dir);
    const locks_dir_z = try gpa.dupeZ(u8, locks_dir);
    defer gpa.free(locks_dir_z);

    var locks_chmodded = false;
    if (std.c.chmod(locks_dir_z.ptr, 0o555) == 0) locks_chmodded = true;
    const home_rc = std.c.chmod(metafs_home_z.ptr, 0o555);
    try std.testing.expectEqual(@as(c_int, 0), home_rc);
    defer {
        _ = std.c.chmod(metafs_home_z.ptr, 0o755);
        if (locks_chmodded) _ = std.c.chmod(locks_dir_z.ptr, 0o755);
    }

    // Write-side exec falls back to local primary + immutable global peer DB and hits SLOT_TIMEOUT.
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "rev-ws", "--slot-wait-timeout", "0", "--json", "--", "true" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@intFromEnum(core.ExitCode.slot_timeout), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("SLOT_TIMEOUT", j.value.object.get("error").?.object.get("code").?.string);
    }
    // rm and restore also see the checkpointed live lease in immutable global resources.db.
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "rm", "rev-ws", "--discard-unexported", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@intFromEnum(core.ExitCode.state_conflict), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("ACTIVE_LEASE", j.value.object.get("error").?.object.get("code").?.string);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "restore", "rev-ws", "rev-ws@base", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@intFromEnum(core.ExitCode.state_conflict), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("ACTIVE_LEASE", j.value.object.get("error").?.object.get("code").?.string);
    }
    // leases --json succeeds via immutable fallback, shows used_pooled_jobs == 500, and warns.
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "leases", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqual(@as(i64, 500), data.get("used_pooled_jobs").?.integer);
        try std.testing.expect(j.value.object.get("warnings").?.array.items.len >= 1);
    }

    // Restore permissions and clear lease row before assertGlobalInvariants.
    _ = std.c.chmod(metafs_home_z.ptr, 0o755);
    if (locks_chmodded) {
        _ = std.c.chmod(locks_dir_z.ptr, 0o755);
        locks_chmodded = false;
    }
    {
        var rdb = try store.Db.openFile(rdb_z);
        defer rdb.close();
        try rdb.exec("DELETE FROM build_slot_leases;");
    }
    try h.assertGlobalInvariants(baseline, .{ .repo_id = repo_id });
}

test "dynamic --lock: capacity, timeout, ACTIVE_LEASE, leases JSON, zombie reclaim, and 0o555 reverse split-brain" {
    if (!@hasDecl(std.c, "chmod") or (@hasDecl(std.c, "geteuid") and std.c.geteuid() == 0)) {
        return error.SkipZigTest;
    }
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".metafs/config.json", "{\"version\":2,\"resources\":{\"gpu\":2,\"db\":1}}");
    var repo_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        repo_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("repo_id").?.string);
    }
    defer gpa.free(repo_id);

    var baseline = try hmod.HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer baseline.deinit(gpa);

    var ws_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "lock-ws", "--from", "host", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
    }
    defer gpa.free(ws_id);

    // 1. Happy path `--lock` sets METAFS_LOCKS and `--no-slot --lock` runs cleanly.
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "lock-ws", "--no-slot", "--lock", "gpu:2", "--lock", "db", "--", "sh", "-c", "test \"$METAFS_LOCKS\" = \"db:1,gpu:2\"",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    // 2. Requesting count > capacity fails immediately with LOCK_EXCEEDS_CAPACITY.
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "exec", "lock-ws", "--no-slot", "--lock", "gpu:3", "--json", "--", "true" }, .usage_or_config, "LOCK_EXCEEDS_CAPACITY");

    // 3. Live lock in global resources.db blocks LOCK_TIMEOUT, rm, restore, and appears in leases --json.
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var ws_tok: []u8 = undefined;
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        var ws_rec = (try h.getHydratedWs(gpa, &db, ws_id)).?;
        defer ws_rec.deinit(gpa);
        ws_tok = try gpa.dupe(u8, ws_rec.host_alloc_token orelse ws_id);
    }
    defer gpa.free(ws_tok);

    var sleeper = try std.process.spawn(h.io, .{ .argv = &.{ "sleep", "30" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer {
        _ = std.c.kill(sleeper.id.?, std.posix.SIG.KILL);
        _ = sleeper.wait(h.io) catch {};
    }
    const spid: i64 = @intCast(sleeper.id.?);
    const sstart = store.getProcessStartTimeMs(spid) orelse return error.TestUnexpectedResult;

    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    {
        var rdb = try store.Db.openFile(rdb_z);
        defer rdb.close();
        try rdb.initHostResourcesSchema();
        var ins = try rdb.prepare("INSERT INTO resource_locks (resource_name, count_granted, capacity_hint, owner_token, holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms, acquired_at_ms, heartbeat_at_ms) VALUES ('db', 1, 1, ?, ?, ?, 0, 0, 1, 1);");
        defer ins.deinit();
        try ins.bindText(1, ws_tok);
        try ins.bindInt64(2, spid);
        try ins.bindInt64(3, sstart);
        try ins.execDone();
        try rdb.exec("PRAGMA wal_checkpoint(TRUNCATE);");
    }

    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "exec", "lock-ws", "--no-slot", "--lock", "db", "--lock-wait-timeout", "0", "--json", "--", "true" }, .slot_timeout, "LOCK_TIMEOUT");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "lock-ws", "--discard-unexported", "--json" }, .state_conflict, "ACTIVE_LEASE");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "lock-ws", "lock-ws@base", "--json" }, .state_conflict, "ACTIVE_LEASE");

    var live_lock_id: i64 = 0;
    {
        const r = try h.runCli(&.{ "metafs", "leases", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const rl = j.value.object.get("data").?.object.get("resource_locks").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), rl.len);
        try std.testing.expectEqualStrings("db", rl[0].object.get("resource_name").?.string);
        try std.testing.expectEqualStrings("global", rl[0].object.get("ledger").?.string);
        live_lock_id = rl[0].object.get("lock_id").?.integer;
    }
    var lock_arg_buf: [40]u8 = undefined;
    const lock_arg_z = try std.fmt.bufPrintZ(&lock_arg_buf, "lock:{d}", .{live_lock_id});
    {
        const r = try h.runCli(&.{ "metafs", "sys", "lease", "revoke", lock_arg_z, "--ack-unsafe", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!j.value.object.get("data").?.object.get("lease_revoked").?.bool);
        try std.testing.expectEqual(live_lock_id, j.value.object.get("data").?.object.get("lock_id").?.integer);
    }

    // 4. Reverse split-brain: 0o555 METAFS_HOME still blocks --lock db via immutable peer DB.
    const home_z = try gpa.dupeZ(u8, h.metafs_home);
    defer gpa.free(home_z);
    const locks_dir = try Dir.path.join(gpa, &.{ h.metafs_home, "locks" });
    defer gpa.free(locks_dir);
    const locks_z = try gpa.dupeZ(u8, locks_dir);
    defer gpa.free(locks_z);
    const locks_ok = std.c.chmod(locks_z.ptr, 0o555) == 0;
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(home_z.ptr, 0o555));
    defer {
        _ = std.c.chmod(home_z.ptr, 0o755);
        if (locks_ok) _ = std.c.chmod(locks_z.ptr, 0o755);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "lock-ws", "--no-slot", "--lock", "db", "--lock-wait-timeout", "0", "--json", "--", "true",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@intFromEnum(core.ExitCode.slot_timeout), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("LOCK_TIMEOUT", j.value.object.get("error").?.object.get("code").?.string);
    }

    _ = std.c.chmod(home_z.ptr, 0o755);
    if (locks_ok) _ = std.c.chmod(locks_z.ptr, 0o755);

    // 4b. Live `sys lease revoke lock:<id> --ack-unsafe` removes the active lock cleanly.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "lease", "revoke", lock_arg_z, "--ack-unsafe", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expect(d.get("lease_revoked").?.bool);
        try std.testing.expectEqual(live_lock_id, d.get("lock_id").?.integer);
    }
    {
        const r = try h.runCli(&.{ "metafs", "leases", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(usize, 0), j.value.object.get("data").?.object.get("resource_locks").?.array.items.len);
    }

    // 5. Zombie resource_lock is reclaimed by `sys doctor --repair`.
    {
        var rdb = try store.Db.openFile(rdb_z);
        defer rdb.close();
        try rdb.exec("DELETE FROM resource_locks;");
        try rdb.exec("INSERT INTO resource_locks (resource_name, count_granted, capacity_hint, owner_token, holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms, acquired_at_ms, heartbeat_at_ms) VALUES ('gpu', 1, 2, NULL, 999999996, 1000, 0, 0, 1, 1);");
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expectEqual(@as(i64, 1), d.get("zombie_locks_found").?.integer);
        try std.testing.expectEqual(@as(i64, 1), d.get("zombie_locks_reclaimed").?.integer);
    }

    // 6. Actionable LOCK_EXCEEDS_CAPACITY error message & hint (#37).
    {
        const r = try h.runCli(&.{ "metafs", "exec", "lock-ws", "--no-slot", "--lock", "gpu:5", "--json", "--", "true" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const err_obj = j.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("LOCK_EXCEEDS_CAPACITY", err_obj.get("code").?.string);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("message").?.string, "gpu:5") != null);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("message").?.string, "capacity 2") != null);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("hint").?.string, "--lock gpu:2") != null);
    }
    try h.assertGlobalInvariants(baseline, .{ .repo_id = repo_id });
}

test "E2E Caught SIGINT (exit 0): sweeps background PGID grandchildren and skips auto-harvesting partial warm_dirs" {
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".metafs/config.json", "{\"version\":2,\"warm_dirs\":[{\"path\":\"bcache\"}],\"resources\":{\"db\":1}}\n");
    var repo_id: []u8 = undefined;
    {
        const ri = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(ri.stdout);
        defer gpa.free(ri.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, ri.code);
        var ji = try parseJsonTree(gpa, ri.stdout);
        defer ji.deinit();
        repo_id = try gpa.dupe(u8, ji.value.object.get("data").?.object.get("repo_id").?.string);
    }
    defer gpa.free(repo_id);

    var baseline = try hmod.HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer baseline.deinit(gpa);

    var ws_work: []u8 = undefined;
    {
        const rc = try h.runCli(&.{ "metafs", "create", "sig-warm-ws", "--json" });
        defer gpa.free(rc.stdout);
        defer gpa.free(rc.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rc.code);
        var jc = try parseJsonTree(gpa, rc.stdout);
        defer jc.deinit();
        ws_work = try gpa.dupe(u8, jc.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(ws_work);

    const ppid_file = try Dir.path.join(gpa, &.{ h.metafs_home, "caught_sigint_exec.ppid" });
    defer gpa.free(ppid_file);
    const gc_file = try Dir.path.join(gpa, &.{ h.metafs_home, "caught_sigint_exec.gcpid" });
    defer gpa.free(gc_file);
    Dir.cwd().deleteFile(h.io, ppid_file) catch {};
    Dir.cwd().deleteFile(h.io, gc_file) catch {};

    const killer_cmd = try std.fmt.allocPrint(
        gpa,
        "i=0; while [ $i -lt 300 ] && [ ! -s '{s}' ]; do sleep 0.01; i=$((i+1)); done; kill -INT \"$(cat '{s}')\"",
        .{ ppid_file, ppid_file },
    );
    defer gpa.free(killer_cmd);
    var killer = try std.process.spawn(h.io, .{
        .argv = &.{ "/bin/sh", "-c", killer_cmd },
        .environ_map = &h.env_map,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer _ = killer.wait(h.io) catch {};

    // Child starts a background grandchild (`sleep 30 &`, which POSIX `/bin/sh` launches with `SIGINT=SIG_IGN`),
    // writes a partial `bcache/partial.bin`, traps `INT` to `exit 0`, and lets `metafs` parent forward `SIGINT`.
    const child_cmd = try std.fmt.allocPrint(
        gpa,
        "sleep 30 & gc=$!; printf '%s\\n' \"$gc\" > '{s}'; mkdir -p bcache && printf 'half-built\\n' > bcache/partial.bin; trap 'exit 0' INT; printf '%s\\n' \"$PPID\" > '{s}'; i=0; while [ $i -lt 300 ]; do sleep 0.02; i=$((i+1)); done; exit 99",
        .{ gc_file, ppid_file },
    );
    defer gpa.free(child_cmd);

    var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
        "exec", "sig-warm-ws", "--jobs", "1", "--lock", "db", "--", "/bin/sh", "-c", child_cmd,
    });
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r.exit_code);

    const gc_raw = try Dir.cwd().readFileAlloc(h.io, gc_file, gpa, .limited(64));
    defer gpa.free(gc_raw);
    const gc_pid = try std.fmt.parseInt(i64, std.mem.trim(u8, gc_raw, " \t\r\n"), 10);
    defer _ = std.c.kill(@intCast(gc_pid), std.posix.SIG.KILL);
    try std.testing.expect(!store.isProcessAlive(gc_pid, 0));

    // Zero retained pooled slot or resource lock in `leases --json`!
    {
        const rl = try h.runCli(&.{ "metafs", "leases", "--json" });
        defer gpa.free(rl.stdout);
        defer gpa.free(rl.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rl.code);
        var jl = try parseJsonTree(gpa, rl.stdout);
        defer jl.deinit();
        const ld = jl.value.object.get("data").?.object;
        try std.testing.expectEqual(@as(usize, 0), ld.get("leases").?.array.items.len);
        try std.testing.expectEqual(@as(usize, 0), ld.get("resource_locks").?.array.items.len);
    }

    // Partial `bcache/` MUST NOT have been auto-harvested into `<repo>/.metafs/warm/dirs`!
    const repo_store = try h.repoStorePath(gpa);
    defer gpa.free(repo_store);
    const warm_dirs_root = try Dir.path.join(gpa, &.{ repo_store, "warm", "dirs" });
    defer gpa.free(warm_dirs_root);
    if (Dir.cwd().openDir(h.io, warm_dirs_root, .{ .iterate = true, .follow_symlinks = false })) |wd_val| {
        var wd = wd_val;
        defer wd.close(h.io);
        var it = wd.iterate();
        while (try it.next(h.io)) |entry| {
            std.debug.print("unexpected harvested warm dir after caught SIGINT: {s}\n", .{entry.name});
            return error.TestUnexpectedResult;
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    try h.assertGlobalInvariants(baseline, .{ .repo_id = repo_id });
}
