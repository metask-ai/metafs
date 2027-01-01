//! Dirty-world E2E test for Step ledger transparency, `here.restorable`/`here.verified`
//! Markov bridge across `snap`, off-lineage `snapshots`, cross-fork `metafs log`, dead-PID
//! `.lost` step detection, post-`rm` causal history, `leases` envelope, and `SLOT_TIMEOUT` receipt.

const std = @import("std");
const core = @import("core");
const store = @import("store");
const hmod = @import("harness.zig");
const Harness = hmod.Harness;
const HostGitSnapshot = hmod.HostGitSnapshot;
const parseJsonTree = hmod.parseJsonTree;
const assertV2OkEnvelope = hmod.assertV2OkEnvelope;
const Dir = std.Io.Dir;

test "E2E Step Transparency: dirty-world Markov digest bridge, causal fork/post-rm log, lost PID, and envelope receipt" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    var host_base = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_base.deinit(gpa);

    // (a) sys init + `.metafs/config.json` with non-gitignored `exclude_dirs: ["local-build-out"]` and `warm_dirs`.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.writeFile(
        h.repo_root,
        ".metafs/config.json",
        "{\"version\":2,\"exclude_dirs\":[\"local-build-out\"],\"warm_dirs\":[{\"path\":\"warm-cache\"}]}",
    );

    // (b) `create ws-a` -> `status` shows `here.restorable == true`, `here.verified == false`.
    var wsa_id: []u8 = undefined;
    var wsa_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "ws-a", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "create");
        wsa_id = try gpa.dupe(u8, data.get("node_id").?.string);
        wsa_work = try gpa.dupe(u8, data.get("work_path").?.string);
    }
    defer gpa.free(wsa_id);
    defer gpa.free(wsa_work);

    {
        const r = try h.runCli(&.{ "metafs", "status", "ws-a", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "status");
        const here = data.get("here").?.object;
        try std.testing.expect(here.get("restorable").?.bool);
        try std.testing.expect(!here.get("verified").?.bool);
        try std.testing.expectEqual(@as(i64, 0), here.get("changed_since_cursor").?.integer);
        try std.testing.expect(here.get("is_clean_at_cursor").?.bool);

        const rh = try h.runCli(&.{ "metafs", "status", "ws-a" });
        defer gpa.free(rh.stdout);
        defer gpa.free(rh.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rh.code);
        try std.testing.expect(std.mem.indexOf(u8, rh.stdout, "here: digest=") != null);
        try std.testing.expect(std.mem.indexOf(u8, rh.stdout, "restorable=true verified=false") != null);
    }

    // (c) Edit tracked file + add untracked file (with space in path) -> `here.restorable == false`, `here.changed_since_cursor == 2`.
    try h.writeFile(wsa_work, "src.txt", "v1-dirty\n");
    try h.writeFile(wsa_work, "notes dir/plan.txt", "dirty untracked\n");
    var dirty_digest: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "status", "ws-a", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const here = j.value.object.get("data").?.object.get("here").?.object;
        try std.testing.expect(!here.get("restorable").?.bool);
        try std.testing.expect(!here.get("verified").?.bool);
        try std.testing.expectEqual(@as(i64, 2), here.get("changed_since_cursor").?.integer);
        dirty_digest = try gpa.dupe(u8, here.get("state_digest").?.string);
        try std.testing.expect(std.mem.startsWith(u8, dirty_digest, "dirty:"));
    }
    defer gpa.free(dirty_digest);

    // (d) Pooled `metafs exec ws-a -- sh -c "mkdir -p local-build-out && echo x > local-build-out/a.o"`
    // -> child stdout is 100% pure/empty, and `status ws-a --json` shows `here.verified == true`
    // (proving `exclude_dirs` writes do NOT invalidate `state_digest`).
    {
        const r = try h.runCli(&.{
            "metafs",                                                                                           "exec", "ws-a", "--", "sh", "-c",
            "mkdir -p local-build-out warm-cache && echo x > local-build-out/a.o && echo w > warm-cache/c.bin",
        });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expectEqual(@as(usize, 0), r.stdout.len);
        try std.testing.expectEqual(@as(usize, 0), r.stderr.len);
    }

    var trail_len_after_pooled: usize = 0;
    var latest_trail_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "status", "ws-a", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        const here = data.get("here").?.object;
        try std.testing.expectEqualStrings(dirty_digest, here.get("state_digest").?.string);
        try std.testing.expect(!here.get("restorable").?.bool);
        try std.testing.expect(here.get("verified").?.bool);
        try std.testing.expectEqual(@as(usize, 1), here.get("observed").?.array.items.len);
        const trail = data.get("trail").?.array.items;
        trail_len_after_pooled = trail.len;
        try std.testing.expectEqual(@as(usize, 2), trail_len_after_pooled); // exec + create
        latest_trail_id = try gpa.dupe(u8, trail[0].object.get("step_id").?.string);
        try std.testing.expectEqualStrings("exec", trail[0].object.get("act").?.string);
    }
    defer gpa.free(latest_trail_id);

    // (e) `--no-slot` `metafs exec ws-a --no-slot -- true` records zero new `exec` rows in `trail`.
    {
        const r = try h.runCli(&.{ "metafs", "exec", "ws-a", "--no-slot", "--", "true" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);

        const rs = try h.runCli(&.{ "metafs", "status", "ws-a", "--json" });
        defer gpa.free(rs.stdout);
        defer gpa.free(rs.stderr);
        var j = try parseJsonTree(gpa, rs.stdout);
        defer j.deinit();
        const trail = j.value.object.get("data").?.object.get("trail").?.array.items;
        try std.testing.expectEqual(trail_len_after_pooled, trail.len);
        try std.testing.expectEqualStrings(latest_trail_id, trail[0].object.get("step_id").?.string);
    }

    // (f) `metafs snap ws-a -m "s1"` -> `status ws-a --json` shows `here.restorable == true` AND `here.verified == true`!
    {
        const r = try h.runCli(&.{ "metafs", "snap", "ws-a", "-m", "s1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);

        const rs = try h.runCli(&.{ "metafs", "status", "ws-a", "--json" });
        defer gpa.free(rs.stdout);
        defer gpa.free(rs.stderr);
        var j = try parseJsonTree(gpa, rs.stdout);
        defer j.deinit();
        const here = j.value.object.get("data").?.object.get("here").?.object;
        try std.testing.expect(here.get("restorable").?.bool);
        try std.testing.expect(here.get("verified").?.bool);
        try std.testing.expectEqual(@as(i64, 0), here.get("changed_since_cursor").?.integer);
    }

    // (g) `metafs restore ws-a ws-a@ckpt-0` + edit + `metafs snap ws-a -m "s2"`
    // -> `snapshots` shows `seq=1` has `on_cursor_lineage == false` while `seq=0,2` have `on_cursor_lineage == true`.
    {
        const rr = try h.runCli(&.{ "metafs", "restore", "ws-a", "ws-a@ckpt-0", "--json" });
        defer gpa.free(rr.stdout);
        defer gpa.free(rr.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rr.code);

        try h.writeFile(wsa_work, "src.txt", "v2-alt-branch\n");
        const rs2 = try h.runCli(&.{ "metafs", "snap", "ws-a", "-m", "s2", "--json" });
        defer gpa.free(rs2.stdout);
        defer gpa.free(rs2.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rs2.code);

        const st = try h.runCli(&.{ "metafs", "status", "ws-a", "--json" });
        defer gpa.free(st.stdout);
        defer gpa.free(st.stderr);
        var j = try parseJsonTree(gpa, st.stdout);
        defer j.deinit();
        const snaps = j.value.object.get("data").?.object.get("snapshots").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), snaps.len);
        var saw_0 = false;
        var saw_1 = false;
        var saw_2 = false;
        for (snaps) |sv| {
            const so = sv.object;
            const seq = so.get("seq").?.integer;
            const on_lin = so.get("on_cursor_lineage").?.bool;
            if (seq == 0) {
                try std.testing.expect(on_lin);
                try std.testing.expect(so.get("parent_seq").? == .null);
                saw_0 = true;
            } else if (seq == 1) {
                try std.testing.expect(!on_lin);
                try std.testing.expectEqual(@as(i64, 0), so.get("parent_seq").?.integer);
                saw_1 = true;
            } else if (seq == 2) {
                try std.testing.expect(on_lin);
                try std.testing.expectEqual(@as(i64, 0), so.get("parent_seq").?.integer);
                saw_2 = true;
            }
        }
        try std.testing.expect(saw_0 and saw_1 and saw_2);
    }

    // (h) `metafs fork ws-a ws-b` -> `metafs log ws-b --json` follows `origin_step_id` across `ws-b -> ws-a`,
    // with `cost.run_ms != null` and `cost.max_proc_rss_mb != null` and warm `seed` array populated.
    var wsb_id: []u8 = undefined;
    {
        const rf = try h.runCli(&.{ "metafs", "fork", "ws-a", "ws-b", "--json" });
        defer gpa.free(rf.stdout);
        defer gpa.free(rf.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rf.code);
        var jf = try parseJsonTree(gpa, rf.stdout);
        defer jf.deinit();
        wsb_id = try gpa.dupe(u8, jf.value.object.get("data").?.object.get("node_id").?.string);
    }
    defer gpa.free(wsb_id);

    {
        const rl = try h.runCli(&.{ "metafs", "log", "ws-b", "--json" });
        defer gpa.free(rl.stdout);
        defer gpa.free(rl.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rl.code);
        var jl = try parseJsonTree(gpa, rl.stdout);
        defer jl.deinit();
        const ldata = try assertV2OkEnvelope(jl.value, "log");
        try std.testing.expectEqualStrings("workspace_log", ldata.get("target_kind").?.string);
        try std.testing.expectEqualStrings(wsb_id, ldata.get("node_id").?.string);
        try std.testing.expectEqualStrings("ws-b", ldata.get("name").?.string);

        const steps = ldata.get("steps").?.array.items;
        try std.testing.expect(steps.len >= 5);
        const child_create = steps[0].object;
        try std.testing.expectEqualStrings("ws-b", child_create.get("workspace_name").?.string);
        try std.testing.expectEqualStrings("create", child_create.get("act").?.string);
        const origin_id = child_create.get("origin_step_id").?.string;
        try std.testing.expectEqualStrings(origin_id, steps[1].object.get("step_id").?.string);
        try std.testing.expectEqualStrings("ws-a", steps[1].object.get("workspace_name").?.string);
        try std.testing.expect(child_create.get("seed").? == .array);
        try std.testing.expectEqual(@as(usize, 1), child_create.get("seed").?.array.items.len);
        try std.testing.expectEqualStrings("hit", child_create.get("seed").?.array.items[0].object.get("status").?.string);

        var found_exec = false;
        for (steps) |st_val| {
            const st_obj = st_val.object;
            if (std.mem.eql(u8, st_obj.get("act").?.string, "exec")) {
                found_exec = true;
                try std.testing.expectEqualStrings("ws-a", st_obj.get("workspace_name").?.string);
                const cost = st_obj.get("cost").?.object;
                try std.testing.expect(cost.get("run_ms").? == .integer);
                try std.testing.expect(cost.get("max_proc_rss_mb").? == .integer);
                try std.testing.expect(cost.get("cpu_ms").? == .integer);
                try std.testing.expect(cost.get("wait_ms").? == .integer);
            }
        }
        try std.testing.expect(found_exec);
    }

    // (i) Synthetic `status='running'` row in `.metafs/state.db` with dead PID `999999` (`pid_start_time_ms = 1`)
    // surfaces as `"lost"` in `metafs log` (and verify OOM attribution guardrail in human output).
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    {
        var db = try store.Db.openFile(db_z);
        defer db.close();
        var repo_rec = (try store.getPrimaryRepo(gpa, &db)).?;
        defer repo_rec.deinit(gpa);
        try store.beginExecStep(&db, .{
            .step_id = "step_dead_999999",
            .repo_id = repo_rec.repo_id,
            .node_id = wsb_id,
            .holder_pid = 999999,
            .pid_start_time_ms = 1,
            .cmd_preview = "cargo build --release",
            .oom_kills_during = 2,
            .started_at_ms = 9_999_999_999_999,
        });
    }
    {
        const rl = try h.runCli(&.{ "metafs", "log", "ws-b", "--json" });
        defer gpa.free(rl.stdout);
        defer gpa.free(rl.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rl.code);
        var jl = try parseJsonTree(gpa, rl.stdout);
        defer jl.deinit();
        const top = jl.value.object.get("data").?.object.get("steps").?.array.items[0].object;
        try std.testing.expectEqualStrings("step_dead_999999", top.get("step_id").?.string);
        try std.testing.expectEqualStrings("lost", top.get("status").?.string);

        const rh = try h.runCli(&.{ "metafs", "log", "ws-b", "--limit", "3" });
        defer gpa.free(rh.stdout);
        defer gpa.free(rh.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rh.code);
        try std.testing.expect(std.mem.indexOf(u8, rh.stdout, "step_dead_999999") != null);
        try std.testing.expect(std.mem.indexOf(u8, rh.stdout, "lost") != null);
        try std.testing.expect(std.mem.indexOf(u8, rh.stdout, "container_oom_window=2") != null);
        try std.testing.expect(std.mem.indexOf(u8, rh.stdout, "killed by OOM") == null);
    }

    // Post-`rm` causal history remains inspectable via `metafs log ws-b` before GC!
    {
        const rrm = try h.runCli(&.{ "metafs", "rm", "ws-b", "--discard-unexported", "--json" });
        defer gpa.free(rrm.stdout);
        defer gpa.free(rrm.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rrm.code);

        const rl = try h.runCli(&.{ "metafs", "log", "ws-b", "--json" });
        defer gpa.free(rl.stdout);
        defer gpa.free(rl.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rl.code);
        var jl = try parseJsonTree(gpa, rl.stdout);
        defer jl.deinit();
        const ldata = jl.value.object.get("data").?.object;
        try std.testing.expectEqualStrings(wsb_id, ldata.get("node_id").?.string);
        try std.testing.expect(ldata.get("steps").?.array.items.len >= 6);
    }

    // (j) `metafs leases --json` includes non-empty `domain_id` and `envelope` (`effective_cpus >= 1`, `max_ram_mb > 0`),
    // plus `SLOT_TIMEOUT` Rejection Receipt facts (`envelope=...`, `oldest_holder=(age_ms=...,scope=...)`).
    {
        const rl = try h.runCli(&.{ "metafs", "leases", "--json" });
        defer gpa.free(rl.stdout);
        defer gpa.free(rl.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rl.code);
        var jl = try parseJsonTree(gpa, rl.stdout);
        defer jl.deinit();
        const ldata = try assertV2OkEnvelope(jl.value, "leases");
        try std.testing.expect(ldata.get("domain_id").?.string.len > 0);
        const env_obj = ldata.get("envelope").?.object;
        try std.testing.expect(env_obj.get("effective_cpus").?.integer >= 1);
        try std.testing.expect(env_obj.get("max_ram_mb").?.integer > 0);
        try std.testing.expect(env_obj.get("avail_ram_mb").?.integer >= 0);
        try std.testing.expect(env_obj.get("low_mem_throttled").? == .bool);

        const rdb_plain = try h.resourcesDbPath(gpa);
        defer gpa.free(rdb_plain);
        try Dir.cwd().createDirPath(h.io, h.metafs_home);
        const rdb_z = try gpa.dupeZ(u8, rdb_plain);
        defer gpa.free(rdb_z);
        var rdb = try store.Db.openFile(rdb_z);
        defer rdb.close();
        try rdb.initHostResourcesSchema();
        const my_pid = store.currentPid();
        const my_start = store.getProcessStartTimeMs(my_pid) orelse 1;
        var ins = try rdb.prepare(
            "INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, domain_id) VALUES (?, ?, ?, 999, 1024, 100, 100, ?);",
        );
        defer ins.deinit();
        try ins.bindInt64(1, my_pid);
        try ins.bindInt64(2, my_start);
        try ins.bindText(3, wsa_id);
        try ins.bindText(4, store.currentKernelDomainId());
        try ins.execDone();

        const rt = try h.runCli(&.{ "metafs", "exec", "ws-a", "--slot-wait-timeout", "0", "--json", "--", "true" });
        defer gpa.free(rt.stdout);
        defer gpa.free(rt.stderr);
        try std.testing.expectEqual(core.ExitCode.slot_timeout, rt.code);
        var jt = try parseJsonTree(gpa, rt.stdout);
        defer jt.deinit();
        const tmsg = jt.value.object.get("error").?.object.get("message").?.string;
        try std.testing.expect(std.mem.indexOf(u8, tmsg, "active pooled lease") != null);
        try std.testing.expect(std.mem.indexOf(u8, tmsg, "envelope=") != null);
        try std.testing.expect(std.mem.indexOf(u8, tmsg, "oldest_holder=(age_ms=") != null);
        try std.testing.expect(std.mem.indexOf(u8, tmsg, "scope=same_repo)") != null);

        try rdb.exec("DELETE FROM build_slot_leases;");
    }

    try h.assertGlobalInvariants(host_base, .{ .expect_zero_leases = true, .run_fsck = true });
}
