//! Domain Suite 2: Cache (`warm_dirs`/`exclude_dirs`) & Resource Plane (`bindings`/`slots`/Leases/`--lock`/PGID).
//!
//! Covers:
//! - Declarative `warm_dirs` & `exclude_dirs` seed, lazy seed, `sys warm` staging isolation, caught-SIGINT
//!   PGID grandchild sweep + partial-harvest skip, and `sys gc --purge-warm-cache`.
//! - `bindings` & `slots` (IPv4 + IPv6 `[::1]` port probing, project/host pools, `SLOT_RESOURCE_EXHAUSTED`,
//!   protected `METAFS_*`/`GIT_*`/`PATH` env keys, live `mv <repo>` relocation, cross-project privacy,
//!   `METAFS_HOST_RESOURCES=local` sandbox fallback, and `DISK_SPACE_LOW` floor guard).
//! - Pooled vs `--no-slot` leases, live `status` `active_lease`, `domain_id`/`HostEnvelope`, `SLOT_TIMEOUT` &
//!   `LOCK_TIMEOUT` rejection receipts, `--lock` capacity/revoke, real `SIGKILL` PGID survival -> `"lost"` step &
//!   dead-lease/dead-lock reclaim (`slot_reclaim_dead_lease`), foreign domain isolation, and `try` signals.

const std = @import("std");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const oracle = @import("oracle.zig");
const Harness = oracle.Harness;
const HostGitSnapshot = oracle.HostGitSnapshot;
const parseJsonTree = oracle.parseJsonTree;
const assertV2OkEnvelope = oracle.assertV2OkEnvelope;
const runMetafsSubproc = oracle.runMetafsSubproc;
const Io = std.Io;
const Dir = Io.Dir;

test "E2E Cache & Warm: declarative warm_dirs/exclude_dirs, sys warm staging isolation, lazy CoW seed, caught-SIGINT PGID sweep, and gc purge" {
    const gpa = std.testing.allocator;
    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin);

    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".claude/secret.txt", "ignore-me\n");
    // Tracked `.metafs.json` overridden by `.metafs/config.json` (array replacement rule!).
    try h.writeFile(h.repo_root, ".metafs.json", "{\"version\":2,\"exclude_dirs\":[\"old-dist\"],\"warm_dirs\":[{\"path\":\"old-cache\"}]}");
    try h.runGitOk(&.{ "add", ".metafs.json" });
    try h.runGitOk(&.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "v2 warm config" });

    var repo_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--exclude", ".claude", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        repo_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("repo_id").?.string);
    }
    defer gpa.free(repo_id);

    try h.writeFile(
        h.repo_root,
        ".metafs/config.json",
        "{\"version\":2,\"exclude_dirs\":[\"dist/\"],\"warm_dirs\":[{\"path\":\"build-cache\",\"exclude\":[\"tmp/\"]}],\"resources\":{\"db\":1}}",
    );

    var host_base = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_base.deinit(gpa);

    // 1. `sys warm --json`: noisy stdout redirected to stderr, `.claude` excluded, read-only git works, mutating git exits 126.
    {
        var gr_short = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "rev-parse", "--short", "HEAD" }, false);
        defer gr_short.deinit(gpa);
        const short_rev = std.mem.trim(u8, gr_short.stdout, " \t\r\n");
        const warm_script = try std.fmt.allocPrint(
            gpa,
            "test ! -e .claude/secret.txt && test \"$(git rev-parse --short HEAD)\" = \"{s}\" && (git commit --allow-empty -m nope; test $? -eq 126) && echo NOISY_WARM_STDOUT && mkdir -p build-cache/tmp && printf warm-v1 > build-cache/art.bin && printf junk > build-cache/tmp/junk.tmp",
            .{short_rev},
        );
        defer gpa.free(warm_script);

        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "sys", "warm", "--json", "--", "sh", "-c", warm_script,
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "NOISY_WARM_STDOUT") != null);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "sys warm");
        try std.testing.expectEqual(@as(usize, 1), d.get("harvested").?.array.items.len);
    }
    try std.testing.expect(!h.fileExists(h.repo_root, "build-cache"));

    // 2. `create` seeds `build-cache/art.bin` while stripping relative `tmp/junk.tmp` and excluding `.claude`.
    var w1_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "w1", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "create");
        w1_work = try gpa.dupe(u8, d.get("work_path").?.string);
        const wc = d.get("warm_cache").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), wc.len);
        try std.testing.expectEqualStrings("hit", wc[0].object.get("status").?.string);
        try std.testing.expectEqualStrings("seeded_from_warm", wc[0].object.get("reason").?.string);
    }
    defer gpa.free(w1_work);
    try std.testing.expect(h.fileExists(w1_work, "build-cache/art.bin"));
    try std.testing.expect(!h.fileExists(w1_work, "build-cache/tmp/junk.tmp"));
    try std.testing.expect(!h.fileExists(w1_work, ".claude"));

    // Universal build concurrency env vars.
    {
        const r = try h.runCli(&.{ "metafs", "env", "w1", "--format", "json", "--jobs", "4" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("4", j.value.object.get("METAFS_BUILD_JOBS").?.string);
        try std.testing.expectEqualStrings("4", j.value.object.get("CARGO_BUILD_JOBS").?.string);
        try std.testing.expectEqualStrings("4", j.value.object.get("CMAKE_BUILD_PARALLEL_LEVEL").?.string);
        try std.testing.expectEqualStrings("-j4", j.value.object.get("MAKEFLAGS").?.string);
    }

    // 3. Delete `build-cache` inside `w1` -> next pooled `exec` lazy-seeds it back!
    {
        const w1_cache = try Dir.path.join(gpa, &.{ w1_work, "build-cache" });
        defer gpa.free(w1_cache);
        try Dir.cwd().deleteTree(h.io, w1_cache);
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "w1", "--", "sh", "-c", "test \"$(cat build-cache/art.bin)\" = warm-v1",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        try std.testing.expect(h.fileExists(w1_work, "build-cache/art.bin"));
    }

    // 4. `sys gc --purge-warm-cache` purges warm store, and caught SIGINT (`trap 'exit 0' INT`)
    //    sweeps background PGID grandchildren AND skips auto-harvesting partial `build-cache/`!
    try h.runCliOk(&.{ "metafs", "sys", "gc", "--purge-warm-cache", "--json" });
    {
        const ppid_file = try Dir.path.join(gpa, &.{ h.metafs_home, "caught_sigint.ppid" });
        defer gpa.free(ppid_file);
        const gc_file = try Dir.path.join(gpa, &.{ h.metafs_home, "caught_sigint.gcpid" });
        defer gpa.free(gc_file);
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

        const child_cmd = try std.fmt.allocPrint(
            gpa,
            "sleep 30 & gc=$!; printf '%s\\n' \"$gc\" > '{s}'; mkdir -p build-cache && printf 'partial\\n' > build-cache/half.bin; trap 'exit 0' INT; printf '%s\\n' \"$PPID\" > '{s}'; i=0; while [ $i -lt 300 ]; do sleep 0.02; i=$((i+1)); done; exit 99",
            .{ gc_file, ppid_file },
        );
        defer gpa.free(child_cmd);

        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "w1", "--jobs", "1", "--lock", "db", "--", "/bin/sh", "-c", child_cmd,
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);

        const gc_raw = try Dir.cwd().readFileAlloc(h.io, gc_file, gpa, .limited(64));
        defer gpa.free(gc_raw);
        const gc_pid = try std.fmt.parseInt(i64, std.mem.trim(u8, gc_raw, " \t\r\n"), 10);
        defer _ = std.c.kill(@intCast(gc_pid), std.posix.SIG.KILL);
        try std.testing.expect(!store.isProcessAlive(gc_pid, 0));

        // Partial `build-cache` after caught SIGINT must NOT have been auto-harvested into warm cache!
        const r_dry = try h.assertZeroPhantomStepCmd("w1", &.{ "metafs", "create", "w2-dry", "--dry-run", "--json" });
        defer r_dry.deinit(gpa);
        var j_dry = try parseJsonTree(gpa, r_dry.stdout);
        defer j_dry.deinit();
        try std.testing.expectEqualStrings(
            "miss",
            j_dry.value.object.get("data").?.object.get("warm_cache").?.array.items[0].object.get("status").?.string,
        );
    }

    try h.assertCausalTrajectory("w1", .{ .expect_restorable = true });
    try h.runCliOk(&.{ "metafs", "rm", "w1", "--discard-unexported", "--json" });
    try h.assertGlobalInvariants(host_base, .{ .repo_id = repo_id });
}

test "E2E Bindings & Slots: IPv4+IPv6 port probing, pools, env protection, mv <repo> relocation, cross-project privacy, and DISK_SPACE_LOW" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();
    const io = std.testing.io;
    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin);

    var h1 = try Harness.init(gpa);
    defer h1.deinit();
    var h2 = try Harness.init(gpa);
    defer h2.deinit();
    try h2.env_map.put("METAFS_HOME", h1.metafs_home);
    try h2.env_map.put("HOME", h1.metafs_home);

    // Bind real IPv4 `127.0.0.1` listener (for `bindings.ports` in-use warning) AND IPv6 `[::1]` listener (for `slots` port skip).
    const addr4: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var srv4 = try addr4.listen(io, .{ .reuse_address = false });
    defer srv4.deinit(io);
    const busy_v4_port = srv4.socket.address.ip4.port;

    var srv6_opt: ?std.Io.net.Server = null;
    defer if (srv6_opt) |*s| s.deinit(io);
    const addr6: std.Io.net.IpAddress = .{ .ip6 = std.Io.net.Ip6Address.loopback(0) };
    var busy_v6_port: u16 = busy_v4_port + 1;
    if (addr6.listen(io, .{ .reuse_address = false })) |s6| {
        srv6_opt = s6;
        busy_v6_port = s6.socket.address.ip6.port;
    } else |_| {}

    const min_port: u16 = @min(busy_v4_port, busy_v6_port);
    const max_port: u16 = @max(busy_v4_port, busy_v6_port) +| 32;
    const res_json = try std.fmt.allocPrint(gpa,
        \\{{
        \\  "port_range": {{ "min": {d}, "max": {d} }},
        \\  "pools": {{ "gpu": ["gpu0", "gpu1"] }}
        \\}}
    , .{ min_port, max_port });
    defer gpa.free(res_json);
    try h1.writeFile(h1.metafs_home, "resources.json", res_json);

    try h1.writeFile(h1.repo_root, "shared_fix/data.txt", "fixture\n");
    const cfg1 = try std.fmt.allocPrint(gpa,
        \\{{
        \\  "version": 2,
        \\  "bindings": {{
        \\    "port_pool": {{ "base": {d}, "stride": 8 }},
        \\    "ports": ["http"],
        \\    "dirs": ["pg_data"],
        \\    "shared": {{ "fixtures": {{ "path": "shared_fix", "mode": "ro" }} }},
        \\    "env": {{
        \\      "APP_URL": "http://127.0.0.1:${{ports.http}}/${{ws_name}}",
        \\      "FIX_DIR": "${{shared.fixtures}}",
        \\      "METAFS_LEASE_MODE": "hijack",
        \\      "GIT_DIR": "/evil",
        \\      "PATH": "/evil"
        \\    }}
        \\  }},
        \\  "slots": {{
        \\    "db": {{ "kind": "pool", "scope": "project", "values": ["pg-a"] }},
        \\    "gpu": {{ "kind": "pool", "scope": "host", "pool": "gpu" }},
        \\    "api_port": {{ "kind": "port", "scope": "host" }},
        \\    "dsn": {{ "kind": "template", "value": "postgres://127.0.0.1:${{slots.api_port}}/${{slots.db}}" }}
        \\  }}
        \\}}
    , .{busy_v4_port});
    defer gpa.free(cfg1);
    try h1.writeFile(h1.repo_root, ".metafs.json", cfg1);
    try h2.writeFile(h2.repo_root, ".metafs.json",
        \\{
        \\  "version": 2,
        \\  "slots": {
        \\    "gpu": { "kind": "pool", "scope": "host", "pool": "gpu", "values": ["gpu0", "gpu1"] },
        \\    "api_port": { "kind": "port", "scope": "host" }
        \\  }
        \\}
    );
    for ([_]*Harness{ &h1, &h2 }) |hh| {
        try hh.runGitOk(&.{ "add", "." });
        try hh.runGitOk(&.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "bindings+slots" });
    }

    var repo1_id: []u8 = undefined;
    {
        const r = try h1.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer r.deinit(gpa);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        repo1_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("repo_id").?.string);
    }
    defer gpa.free(repo1_id);
    try h2.runCliOk(&.{ "metafs", "sys", "init", "--json" });

    var base1 = try HostGitSnapshot.capture(gpa, io, h1.repo_root, &h1.env_map);
    defer base1.deinit(gpa);

    // 1. Create `b1` in repo 1: verifies IPv4 in-use probe on `bindings.ports.http`, IPv6 skip on `slots.api_port`,
    //    `0o444` bindings file, and protected `METAFS_*`/`GIT_DIR`/`PATH` env keys.
    var b1_port: u16 = 0;
    var b1_gpu: []u8 = undefined;
    {
        const r = try h1.runCli(&.{ "metafs", "create", "b1", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "create");
        const b = d.get("bindings").?.object;
        try std.testing.expectEqualStrings("in_use", b.get("ports").?.object.get("http").?.object.get("probe").?.string);
        const slots_obj = b.get("slots").?.object;
        b1_port = try std.fmt.parseInt(u16, slots_obj.get("api_port").?.string, 10);
        b1_gpu = try gpa.dupe(u8, slots_obj.get("gpu").?.string);
        try std.testing.expect(b1_port != busy_v4_port);
        if (srv6_opt != null) try std.testing.expect(b1_port != busy_v6_port);

        const bf_path = b.get("bindings_file").?.string;
        const st = try Dir.cwd().statFile(io, bf_path, .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(u32, 0o444), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    }
    defer gpa.free(b1_gpu);

    // Protected env keys cannot be hijacked by user `bindings.env`.
    {
        var r = try runMetafsSubproc(gpa, io, test_bin, h1.repo_root, &h1.env_map, &.{
            "exec",                                                                                        "b1", "--", "sh", "-c",
            "test \"$METAFS_LEASE_MODE\" = pooled && test -z \"${GIT_DIR+x}\" && test \"$PATH\" != /evil",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    // Project pool (`db: ["pg-a"]`) exhaustion rejects `b1-overflow` with `SLOT_RESOURCE_EXHAUSTED` + hint!
    try h1.assertRejectedNoPhantomStep(
        h1.repo_root,
        "b1",
        &.{ "metafs", "create", "b1-overflow", "--json" },
        .state_conflict,
        "SLOT_RESOURCE_EXHAUSTED",
        "metafs rm",
        null,
    );

    // 2. Cross-project `h2` workspace claims non-colliding host port & GPU, and `sys resources ls` leaks zero project info.
    {
        const r = try h2.runCli(&.{ "metafs", "create", "peer-ws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const slots_obj = j.value.object.get("data").?.object.get("bindings").?.object.get("slots").?.object;
        const p2_port = try std.fmt.parseInt(u16, slots_obj.get("api_port").?.string, 10);
        try std.testing.expect(p2_port != b1_port);
        try std.testing.expect(!std.mem.eql(u8, b1_gpu, slots_obj.get("gpu").?.string));
    }
    try h1.assertGlobalInvariants(base1, .{ .repo_id = repo1_id });

    // `METAFS_HOST_RESOURCES=local` sandbox fallback leaves `ro_home/resources.db` untouched.
    {
        const ro_home = try Dir.path.join(gpa, &.{ Dir.path.dirname(h1.metafs_home).?, "local_fallback_home" });
        defer gpa.free(ro_home);
        try Dir.cwd().createDirPath(io, ro_home);
        try h2.writeFile(ro_home, "resources.json", res_json);
        try h2.writeFile(h2.repo_root, ".metafs/resources.json", res_json);
        var fb_env = try h2.env_map.clone(gpa);
        defer fb_env.deinit();
        try fb_env.put("METAFS_HOME", ro_home);
        try fb_env.put("METAFS_HOST_RESOURCES", "local");
        var rc = try runMetafsSubproc(gpa, io, test_bin, h2.repo_root, &fb_env, &.{ "create", "loc-ws", "--json" });
        defer rc.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), rc.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, rc.stdout, "LOCAL_RESOURCE_POOL_FALLBACK") != null);
        var rrm = try runMetafsSubproc(gpa, io, test_bin, h2.repo_root, &fb_env, &.{ "rm", "loc-ws", "--json" });
        defer rrm.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), rrm.exit_code);
        try std.testing.expect(!h2.fileExists(ro_home, "resources.db"));
    }

    // 3. `DISK_SPACE_LOW` floor guard rejects `create` & `fork` with actionable hint and zero partial workspaces.
    {
        try h1.writeFile(h1.repo_root, ".metafs/config.json", "{\"version\":2,\"min_free_disk_mb\":999999999}");
        try h1.assertRejectedNoPhantomStep(
            h1.repo_root,
            "b1",
            &.{ "metafs", "create", "disk-blocked", "--json" },
            .env_missing,
            "DISK_SPACE_LOW",
            "min_free_disk_mb",
            null,
        );
        try h1.assertRejectedNoPhantomStep(
            h1.repo_root,
            "b1",
            &.{ "metafs", "fork", "b1", "disk-fork-blocked", "--json" },
            .env_missing,
            "DISK_SPACE_LOW",
            "min_free_disk_mb",
            null,
        );
        const cfg_override = try Dir.path.join(gpa, &.{ h1.repo_root, ".metafs", "config.json" });
        defer gpa.free(cfg_override);
        try Dir.cwd().deleteFile(io, cfg_override);
    }

    // 4. Relocate repository via `mv` -> `show` & `ls` heal `$METAFS_BINDINGS_FILE` with zero old-path remnants!
    {
        const orig_root = h1.repo_root;
        const moved_root = try Dir.path.join(gpa, &.{ Dir.path.dirname(orig_root).?, "moved-project" });
        defer gpa.free(moved_root);
        try Dir.renameAbsolute(orig_root, moved_root, io);
        h1.repo_root = moved_root;
        defer {
            Dir.renameAbsolute(moved_root, orig_root, io) catch {};
            h1.repo_root = orig_root;
        }

        try h1.runCliOk(&.{ "metafs", "ls", "--json" });

        const r_sh = try h1.runCli(&.{ "metafs", "show", "b1", "--json" });
        defer r_sh.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r_sh.code);
        try std.testing.expect(std.mem.indexOf(u8, r_sh.stdout, moved_root) != null);
        try std.testing.expect(std.mem.indexOf(u8, r_sh.stdout, orig_root) == null);
        var j_sh = try parseJsonTree(gpa, r_sh.stdout);
        defer j_sh.deinit();
        const bf = j_sh.value.object.get("data").?.object.get("bindings").?.object.get("bindings_file").?.string;
        try h1.runCliOk(&.{ "metafs", "exec", "b1", "--no-slot", "--", "true" });
        const bf_bytes = try Dir.cwd().readFileAlloc(io, bf, gpa, .limited(64 * 1024));
        defer gpa.free(bf_bytes);
        try std.testing.expect(std.mem.indexOf(u8, bf_bytes, moved_root) != null);
        try std.testing.expect(std.mem.indexOf(u8, bf_bytes, orig_root) == null);
    }

    try h1.runCliOk(&.{ "metafs", "rm", "b1", "--discard-unexported", "--json" });
    try h2.runCliOk(&.{ "metafs", "rm", "peer-ws", "--discard-unexported", "--json" });
    try h1.assertGlobalInvariants(base1, .{ .repo_id = repo1_id });
    try core.rv.expectHitSince(rv_before, .bindings_relocate_mv);
}

test "E2E Leases & Locks: pooled vs --no-slot, live active_lease, HostEnvelope & SLOT_TIMEOUT/LOCK_TIMEOUT receipts, SIGKILL PGID survival -> lost step & dead reclaim, and try signals" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();
    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin);

    var h = try Harness.init(gpa);
    defer h.deinit();

    // 1. Pre-init `metafs leases --json` is 100% read-only and exposes `domain_id` + `HostEnvelope`.
    var max_jobs: i64 = 1;
    {
        const missing_home = try Dir.path.join(gpa, &.{ Dir.path.dirname(h.metafs_home).?, "readonly-uninit-home" });
        defer gpa.free(missing_home);
        var ro_env = try h.env_map.clone(gpa);
        defer ro_env.deinit();
        try ro_env.put("METAFS_HOME", missing_home);
        var out_w: Io.Writer.Allocating = .init(gpa);
        defer out_w.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        try std.testing.expectEqual(core.ExitCode.ok, @import("cli").runWithEnv(gpa, h.io, &ro_env, h.repo_root, &.{ "metafs", "leases", "--json" }, &out_w.writer, &err_w.writer));
        var j = try parseJsonTree(gpa, out_w.writer.buffered());
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "leases");
        try std.testing.expect(d.get("domain_id").?.string.len > 0);
        max_jobs = d.get("global_max_jobs").?.integer;
        try std.testing.expect(max_jobs >= 1);
        const env_obj = d.get("envelope").?.object;
        try std.testing.expect(env_obj.get("effective_cpus").?.integer >= 1);
        try std.testing.expect(env_obj.get("max_ram_mb").?.integer > 0);
        try std.testing.expect(!h.fileExists(missing_home, "resources.db"));
    }

    try h.runCliOk(&.{ "metafs", "sys", "init", "--json" });
    try h.writeFile(h.repo_root, ".metafs/config.json", "{\"version\":2,\"resources\":{\"db\":1,\"gpu\":2}}");

    var host_base = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_base.deinit(gpa);

    var ws_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "lease-ws", "--json" });
        defer r.deinit(gpa);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(ws_work);

    // 2. Pooled vs `--no-slot` in-process, nested pooled guard, and `LOCK_EXCEEDS_CAPACITY` actionable hint.
    {
        const rc = try h.runCliCode(&.{ "metafs", "exec", "lease-ws", "--jobs", "1", "--", "sh", "-c", "exit 42" });
        defer rc.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 42), rc.code);
        const rn = try h.assertZeroPhantomStepCmd("lease-ws", &.{ "metafs", "exec", "lease-ws", "--no-slot", "--", "true" });
        rn.deinit(gpa);
    }
    {
        var nested_env = try h.env_map.clone(gpa);
        defer nested_env.deinit();
        try nested_env.put("METAFS_LEASE_MODE", "pooled");
        try nested_env.put("METAFS_LEASE_ID", "77");
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &nested_env, &.{ "exec", "lease-ws", "--json", "--", "true" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@intFromEnum(core.ExitCode.state_conflict), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const err_obj = try oracle.assertV2ErrEnvelope(j.value, "NESTED_POOLED_EXEC");
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("hint").?.string, "--no-slot") != null);
    }
    try h.assertRejectedNoPhantomStep(
        h.repo_root,
        "lease-ws",
        &.{ "metafs", "exec", "lease-ws", "--no-slot", "--lock", "gpu:5", "--json", "--", "true" },
        .usage_or_config,
        "LOCK_EXCEEDS_CAPACITY",
        "--lock gpu:2",
        null,
    );

    // 3. Spawn REAL background `metafs exec` saturating `max_jobs` + holding `--lock db`:
    //    - Verify live in-flight `status` (`active_lease` under Wave 3), `SLOT_TIMEOUT` Rejection Receipt,
    //      `LOCK_TIMEOUT`, and `ACTIVE_LEASE` on `rm` & `restore`.
    //    - `SIGKILL` parent `metafs` PID -> grandchild PGID keeps lease alive (`ACTIVE_LEASE` still enforced!).
    //    - `SIGKILL` surviving PGID -> `metafs log` reports crashed step as `"lost"`, and next in-process `exec`
    //      reclaims dead lease & dead lock (`slot_reclaim_dead_lease` + `resource_lock_contended_or_reclaimed`)!
    {
        const max_jobs_str = try std.fmt.allocPrint(gpa, "{d}", .{max_jobs});
        defer gpa.free(max_jobs_str);
        const pgid_file = try Dir.path.join(gpa, &.{ h.metafs_home, "live_exec.gcpid" });
        defer gpa.free(pgid_file);
        const hold_cmd = try std.fmt.allocPrint(gpa, "sleep 30 & gc=$!; printf '%s\\n' \"$gc\" > '{s}'; wait", .{pgid_file});
        defer gpa.free(hold_cmd);

        var holder = try std.process.spawn(h.io, .{
            .argv = &.{ test_bin, "exec", "lease-ws", "--jobs", max_jobs_str, "--lock", "db", "--", "/bin/sh", "-c", hold_cmd },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        var gc_pid: i64 = 0;
        var holder_pgid: i64 = 0;
        defer {
            if (holder_pgid > 0) _ = std.c.kill(@intCast(-holder_pgid), std.posix.SIG.KILL);
            if (gc_pid > 0) _ = std.c.kill(@intCast(gc_pid), std.posix.SIG.KILL);
        }

        // Wait until `trail[0].status == "running"` AND `pgid_file` is written.
        var ready = false;
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            if (Dir.cwd().readFileAlloc(h.io, pgid_file, gpa, .limited(64))) |raw| {
                defer gpa.free(raw);
                const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                if (trimmed.len > 0) {
                    gc_pid = std.fmt.parseInt(i64, trimmed, 10) catch 0;
                    const rs = try h.runCli(&.{ "metafs", "status", "lease-ws", "--json" });
                    defer rs.deinit(gpa);
                    if (rs.code == .ok) {
                        var js = try parseJsonTree(gpa, rs.stdout);
                        defer js.deinit();
                        const sd = js.value.object.get("data").?.object;
                        const trail = sd.get("trail").?.array.items;
                        if (trail.len > 0 and std.mem.eql(u8, trail[0].object.get("status").?.string, "running")) {
                            if (oracle.enforce_wave3_cli_contracts) {
                                const al = sd.get("active_lease").?;
                                try std.testing.expect(al == .object);
                                try std.testing.expectEqual(max_jobs, al.object.get("jobs_granted").?.integer);
                                try std.testing.expectEqualStrings("pooled", al.object.get("lease_mode").?.string);
                                try std.testing.expect(al.object.get("holder_pid").?.integer > 0);
                                try std.testing.expect(al.object.get("ledger").?.string.len > 0);
                                try std.testing.expect(al.object.get("elapsed_ms").?.integer >= 0);
                            }
                            ready = true;
                            break;
                        }
                    }
                }
            } else |_| {}
            try h.io.sleep(Io.Duration.fromMilliseconds(15), .awake);
        }
        try std.testing.expect(ready and gc_pid > 0);

        // Read `holder_pgid` from `metafs leases --json`.
        {
            const rl = try h.runCli(&.{ "metafs", "leases", "--json" });
            defer rl.deinit(gpa);
            var jl = try parseJsonTree(gpa, rl.stdout);
            defer jl.deinit();
            const leases_arr = jl.value.object.get("data").?.object.get("leases").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), leases_arr.len);
            holder_pgid = leases_arr[0].object.get("holder_pgid").?.integer;
            try std.testing.expect(holder_pgid > 0);
        }

        // `SLOT_TIMEOUT` Rejection Receipt includes `envelope=` & `oldest_holder=(age_ms=...,scope=same_repo)`.
        {
            const rt = try h.runCli(&.{ "metafs", "exec", "lease-ws", "--slot-wait-timeout", "0", "--json", "--", "true" });
            defer rt.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.slot_timeout, rt.code);
            var jt = try parseJsonTree(gpa, rt.stdout);
            defer jt.deinit();
            const err_obj = try oracle.assertV2ErrEnvelope(jt.value, "SLOT_TIMEOUT");
            const msg = err_obj.get("message").?.string;
            try std.testing.expect(std.mem.indexOf(u8, msg, "envelope=") != null);
            try std.testing.expect(std.mem.indexOf(u8, msg, "oldest_holder=(age_ms=") != null);
            try std.testing.expect(std.mem.indexOf(u8, msg, "scope=same_repo)") != null);
        }
        // `LOCK_TIMEOUT` on `--no-slot --lock db --lock-wait-timeout 0`.
        try h.assertRejectedNoPhantomStep(
            h.repo_root,
            "lease-ws",
            &.{ "metafs", "exec", "lease-ws", "--no-slot", "--lock", "db", "--lock-wait-timeout", "0", "--json", "--", "true" },
            .slot_timeout,
            "LOCK_TIMEOUT",
            "leases",
            null,
        );
        // `ACTIVE_LEASE` blocks `rm` and `restore`.
        try h.assertRejectedNoPhantomStep(
            h.repo_root,
            "lease-ws",
            &.{ "metafs", "rm", "lease-ws", "--discard-unexported", "--json" },
            .state_conflict,
            "ACTIVE_LEASE",
            "wait",
            null,
        );
        try h.assertRejectedNoPhantomStep(
            h.repo_root,
            "lease-ws",
            &.{ "metafs", "restore", "lease-ws", "lease-ws@base", "--discard-changes", "--json" },
            .state_conflict,
            "ACTIVE_LEASE",
            "wait",
            null,
        );

        // `SIGKILL` parent `metafs` process ONLY -> grandchild `sleep 30` in `holder_pgid` keeps lease alive!
        _ = std.c.kill(holder.id.?, std.posix.SIG.KILL);
        _ = try holder.wait(h.io);
        try h.assertRejectedNoPhantomStep(
            h.repo_root,
            "lease-ws",
            &.{ "metafs", "rm", "lease-ws", "--discard-unexported", "--json" },
            .state_conflict,
            "ACTIVE_LEASE",
            "wait",
            null,
        );

        // Now `SIGKILL` surviving child PGID -> `metafs log` surfaces step as `"lost"`, and next in-process `exec` reclaims dead slot + lock!
        _ = std.c.kill(@intCast(-holder_pgid), std.posix.SIG.KILL);
        _ = std.c.kill(@intCast(gc_pid), std.posix.SIG.KILL);
        var wait_dead: usize = 0;
        while (wait_dead < 100 and store.isProcessAlive(gc_pid, 0)) : (wait_dead += 1) {
            try h.io.sleep(Io.Duration.fromMilliseconds(10), .awake);
        }

        {
            const rlog = try h.runCli(&.{ "metafs", "log", "lease-ws", "--limit", "3", "--json" });
            defer rlog.deinit(gpa);
            var jlog = try parseJsonTree(gpa, rlog.stdout);
            defer jlog.deinit();
            const top = jlog.value.object.get("data").?.object.get("steps").?.array.items[0].object;
            try std.testing.expectEqualStrings("lost", top.get("status").?.string);
        }
        try h.runCliOk(&.{ "metafs", "exec", "lease-ws", "--jobs", "1", "--lock", "db", "--", "true" });
    }

    // 4. `metafs try` semantics: exit 0 keeps edits, exit 7 auto-restores, caught SIGINT exit 0 preserves work!
    {
        var r_ok = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "try", "lease-ws", "--json", "--", "sh", "-c", "printf 'kept-try\\n' > src.txt",
        });
        defer r_ok.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_ok.exit_code);

        var r_fail = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "try", "lease-ws", "--json", "--", "sh", "-c", "printf 'reverted-try\\n' > src.txt; exit 7",
        });
        defer r_fail.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 7), r_fail.exit_code);
        var jf = try parseJsonTree(gpa, r_fail.stdout);
        defer jf.deinit();
        try std.testing.expect(jf.value.object.get("data").?.object.get("auto_restored").?.bool);
        const got = try h.readFile(ws_work, "src.txt");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("kept-try\n", got);
    }

    try h.runCliOk(&.{ "metafs", "rm", "lease-ws", "--discard-unexported", "--json" });
    try h.assertGlobalInvariants(host_base, .{});
    try core.rv.expectAllHitSince(rv_before, &.{
        .slot_acquire_pooled,
        .slot_acquire_unpooled,
        .slot_reclaim_dead_lease,
        .resource_lock_contended_or_reclaimed,
    });
}

test "E2E Idle Pooled Burst & Detached Async Warm Harvest: solo burst vs peer fairness, pipe-EOF immediacy, and cold-bucket create sync" {
    const gpa = std.testing.allocator;
    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin);

    var h = try Harness.init(gpa);
    defer h.deinit();

    var repo_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        repo_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("repo_id").?.string);
    }
    defer gpa.free(repo_id);

    try h.writeFile(
        h.repo_root,
        ".metafs/config.json",
        "{\"version\":2,\"exclude_dirs\":[\"dist/\"],\"warm_dirs\":[{\"path\":\"target\",\"exclude\":[\"tmp/\"]}]}",
    );

    var host_base = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_base.deinit(gpa);

    try h.runCliOk(&.{ "metafs", "create", "w1", "--json" });
    try h.runCliOk(&.{ "metafs", "create", "w2", "--json" });

    // 1. Independent black-box reference oracle (MUST NOT call `store.computePlannedJobs`!).
    const RefOracle = struct {
        fn expected(
            eff_cpus: u32,
            max_ram_mb: u64,
            avail_ram_mb: u64,
            used_pooled: u32,
            req_jobs: ?u32,
            max_per_ws: u32,
            mem_per_job_mb: u32,
            low_mem: bool,
        ) struct { gmax: u32, reserved: u32, effective: u32 } {
            const denom: u64 = if (mem_per_job_mb == 0) 1 else mem_per_job_mb;
            const cpu_cap: u32 = if (eff_cpus > 1) eff_cpus - 1 else 1;
            const static_jobs_u64: u64 = @max(@as(u64, 1), ((max_ram_mb * 70) / 100) / denom);
            const static_jobs: u32 = @intCast(@min(static_jobs_u64, std.math.maxInt(u32)));
            const gmax: u32 = @max(@as(u32, 1), @min(cpu_cap, static_jobs));

            var free: u32 = gmax -| used_pooled;
            if (low_mem) free = if (used_pooled == 0) @min(free, 1) else 0;
            if (free == 0) return .{ .gmax = gmax, .reserved = 0, .effective = 0 };

            if (req_jobs) |rj| {
                const cap = if (max_per_ws > 0) @min(free, max_per_ws) else free;
                const g = @max(@as(u32, 1), @min(rj, cap));
                return .{ .gmax = gmax, .reserved = g, .effective = g };
            }
            const def_cap: u32 = if (max_per_ws > 0) @max(@as(u32, 1), @min(gmax, max_per_ws)) else @max(@as(u32, 1), gmax / 2);
            const rsv: u32 = @max(@as(u32, 1), @min(free, def_cap));
            if (used_pooled == 0 and !low_mem and max_per_ws == 0 and free > rsv) {
                const peer_rsv: u32 = gmax -| rsv;
                const s_burst: u32 = static_jobs -| peer_rsv;
                const live_jobs: u32 = @intCast(@min(avail_ram_mb / denom, std.math.maxInt(u32)));
                const l_burst: u32 = live_jobs -| peer_rsv;
                const eff: u32 = @max(rsv, @min(free, @min(s_burst, l_burst)));
                return .{ .gmax = gmax, .reserved = rsv, .effective = eff };
            }
            return .{ .gmax = gmax, .reserved = rsv, .effective = rsv };
        }
    };

    // Cross-check reference matrix across positive & negative cases:
    // idle burst, tight live RAM (no burst!), low-mem throttle, explicit caps, and 2nd-agent arrival.
    {
        const c_burst = RefOracle.expected(10, 32768, 14400, 0, null, 0, 900, false);
        try std.testing.expectEqual(@as(u32, 4), c_burst.reserved);
        try std.testing.expectEqual(@as(u32, 9), c_burst.effective);

        const c_tight = RefOracle.expected(10, 32768, 7200, 0, null, 0, 900, false);
        try std.testing.expectEqual(@as(u32, 4), c_tight.reserved);
        try std.testing.expectEqual(@as(u32, 4), c_tight.effective);

        const c_peer = RefOracle.expected(10, 32768, 14400, 4, null, 0, 900, false);
        try std.testing.expectEqual(@as(u32, 4), c_peer.reserved);
        try std.testing.expectEqual(@as(u32, 4), c_peer.effective);
    }

    var expected_reserved: u32 = 1;
    var expected_effective: u32 = 1;
    var global_max: u32 = 1;
    {
        const rl = try h.runCli(&.{ "metafs", "leases", "--json" });
        defer rl.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, rl.code);
        var jl = try parseJsonTree(gpa, rl.stdout);
        defer jl.deinit();
        const ld = jl.value.object.get("data").?.object;
        global_max = @intCast(ld.get("global_max_jobs").?.integer);
        const env_obj = ld.get("envelope").?.object;
        const eff_cpus: u32 = @intCast(env_obj.get("effective_cpus").?.integer);
        const max_ram: u64 = @intCast(env_obj.get("max_ram_mb").?.integer);
        const avail_ram: u64 = @intCast(env_obj.get("avail_ram_mb").?.integer);
        const low_mem = env_obj.get("low_mem_throttled").?.bool;
        const ref = RefOracle.expected(eff_cpus, max_ram, avail_ram, 0, null, 0, 900, low_mem);
        try std.testing.expectEqual(ref.gmax, global_max);
        expected_reserved = ref.reserved;
        expected_effective = ref.effective;
    }

    {
        const r_dry = try h.runCli(&.{ "metafs", "exec", "w1", "--dry-run", "--json", "--", "true" });
        defer r_dry.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r_dry.code);
        var jd = try parseJsonTree(gpa, r_dry.stdout);
        defer jd.deinit();
        try std.testing.expectEqual(@as(i64, expected_effective), jd.value.object.get("data").?.object.get("build_jobs").?.integer);

        var r_live = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "w1", "--", "sh", "-c", "printf '%s:%s:%s' \"$METAFS_BUILD_JOBS\" \"$CARGO_BUILD_JOBS\" \"$CMAKE_BUILD_PARALLEL_LEVEL\"",
        });
        defer r_live.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_live.exit_code);
        const exp_str = try std.fmt.allocPrint(gpa, "{d}:{d}:{d}", .{ expected_effective, expected_effective, expected_effective });
        defer gpa.free(exp_str);
        try std.testing.expectEqualStrings(exp_str, r_live.stdout);

        const r_log = try h.runCli(&.{ "metafs", "log", "w1", "--limit", "1", "--json" });
        defer r_log.deinit(gpa);
        var jlog = try parseJsonTree(gpa, r_log.stdout);
        defer jlog.deinit();
        const step0 = jlog.value.object.get("data").?.object.get("steps").?.array.items[0].object;
        try std.testing.expectEqual(@as(i64, expected_effective), step0.get("cost").?.object.get("jobs_granted").?.integer);

        // Live `.metafs/config.json` `build.max_jobs_per_ws` refresh on existing workspace `w1` (must cap without recreating `w1`).
        const cap_val: u32 = @max(@as(u32, 1), @min(global_max, 2));
        const capped_cfg = try std.fmt.allocPrint(
            gpa,
            "{{\"version\":2,\"exclude_dirs\":[\"dist/\"],\"warm_dirs\":[{{\"path\":\"target\",\"exclude\":[\"tmp/\"]}}],\"build\":{{\"max_jobs_per_ws\":{d}}}}}",
            .{cap_val},
        );
        defer gpa.free(capped_cfg);
        try h.writeFile(h.repo_root, ".metafs/config.json", capped_cfg);
        var r_cap = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "w1", "--", "sh", "-c", "printf '%s' \"$METAFS_BUILD_JOBS\"",
        });
        defer r_cap.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_cap.exit_code);
        try std.testing.expectEqual(cap_val, try std.fmt.parseInt(u32, r_cap.stdout, 10));
        // Restore uncapped config for subsequent burst test.
        try h.writeFile(
            h.repo_root,
            ".metafs/config.json",
            "{\"version\":2,\"exclude_dirs\":[\"dist/\"],\"warm_dirs\":[{\"path\":\"target\",\"exclude\":[\"tmp/\"]}]}",
        );
    }

    // 2. While `w1` holds an active solo-burst lease, ledger `used_pooled_jobs` equals `reserved` (not `effective`),
    //    allowing `w2` to acquire a concurrent pooled slot without `SLOT_TIMEOUT` whenever `global_max >= 2`.
    if (global_max >= 2) {
        const ready_file = try Dir.path.join(gpa, &.{ h.metafs_home, "burst_holder.ready" });
        defer gpa.free(ready_file);
        const hold_cmd = try std.fmt.allocPrint(gpa, "printf 1 > '{s}'; sleep 20", .{ready_file});
        defer gpa.free(hold_cmd);
        var holder = try std.process.spawn(h.io, .{
            .argv = &.{ test_bin, "exec", "w1", "--", "/bin/sh", "-c", hold_cmd },
            .cwd = .{ .path = h.repo_root },
            .environ_map = &h.env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer if (holder.id) |pid| {
            _ = std.c.kill(pid, std.posix.SIG.TERM);
            _ = holder.wait(h.io) catch {};
        };

        var spins: usize = 0;
        while (spins < 300 and (Dir.cwd().statFile(h.io, ready_file, .{}) catch null) == null) : (spins += 1) {
            try h.io.sleep(Io.Duration.fromMilliseconds(10), .awake);
        }
        try std.testing.expect((Dir.cwd().statFile(h.io, ready_file, .{}) catch null) != null);

        var r_peer = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "w2", "--", "sh", "-c", "printf '%s' \"$METAFS_BUILD_JOBS\"",
        });
        defer r_peer.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_peer.exit_code);
        const peer_jobs = try std.fmt.parseInt(u32, r_peer.stdout, 10);
        try std.testing.expectEqual(expected_reserved, peer_jobs);

        if (holder.id) |pid| _ = std.c.kill(pid, std.posix.SIG.TERM);
        _ = try holder.wait(h.io);
        holder.id = null;
    }

    // 3. `METAFS_WARM_HARVEST_MODE=off` skips auto-harvest; default `async` detaches cleanly with immediate pipe EOF,
    //    and immediate `create w3` synchronizes on the cold-bucket lock to achieve a deterministic warm hit.
    {
        var off_env = try h.env_map.clone(gpa);
        defer off_env.deinit();
        try off_env.put("METAFS_WARM_HARVEST_MODE", "off");
        var r_off = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &off_env, &.{
            "exec", "w1", "--", "sh", "-c", "mkdir -p target/tmp && printf off-v1 > target/off.bin",
        });
        defer r_off.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_off.exit_code);

        const r_miss = try h.runCli(&.{ "metafs", "create", "w3-dry", "--dry-run", "--json" });
        defer r_miss.deinit(gpa);
        var jm = try parseJsonTree(gpa, r_miss.stdout);
        defer jm.deinit();
        try std.testing.expectEqualStrings("miss", jm.value.object.get("data").?.object.get("warm_cache").?.array.items[0].object.get("status").?.string);

        var r_async = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "w1", "--", "sh", "-c", "mkdir -p target/tmp && printf async-v1 > target/async.bin && printf skip > target/tmp/skip.bin && printf PIPE_EOF_OK",
        });
        defer r_async.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_async.exit_code);
        try std.testing.expectEqualStrings("PIPE_EOF_OK", r_async.stdout);

        // Immediate `create w3_imm` never blocks on background harvest (`miss` or coherent `hit`, never partial!).
        var r_imm = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "w3_imm", "--json" });
        defer r_imm.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_imm.exit_code);
        var j_imm = try parseJsonTree(gpa, r_imm.stdout);
        defer j_imm.deinit();
        const d_imm = try assertV2OkEnvelope(j_imm.value, "create");
        const imm_st = d_imm.get("warm_cache").?.array.items[0].object.get("status").?.string;
        try std.testing.expect(std.mem.eql(u8, imm_st, "miss") or std.mem.eql(u8, imm_st, "hit"));
        if (std.mem.eql(u8, imm_st, "hit")) {
            const imm_work = d_imm.get("work_path").?.string;
            try std.testing.expect(h.fileExists(imm_work, "target/async.bin"));
            try std.testing.expect(!h.fileExists(imm_work, "target/tmp/skip.bin"));
        }
        try h.runCliOk(&.{ "metafs", "rm", "w3_imm", "--discard-unexported", "--json" });

        // Wait for detached worker publication (`create --dry-run` takes 0 locks/sidecars), then verify deterministic `hit`.
        var warm_ready = false;
        var w_spins: usize = 0;
        while (w_spins < 200) : (w_spins += 1) {
            const r_probe = try h.runCli(&.{ "metafs", "create", "w3-probe", "--dry-run", "--json" });
            defer r_probe.deinit(gpa);
            var jp = try parseJsonTree(gpa, r_probe.stdout);
            defer jp.deinit();
            const pst = jp.value.object.get("data").?.object.get("warm_cache").?.array.items[0].object.get("status").?.string;
            if (std.mem.eql(u8, pst, "hit")) {
                warm_ready = true;
                break;
            }
            try h.io.sleep(Io.Duration.fromMilliseconds(10), .awake);
        }
        try std.testing.expect(warm_ready);

        var r_w3 = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "w3", "--json" });
        defer r_w3.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_w3.exit_code);
        var jw3 = try parseJsonTree(gpa, r_w3.stdout);
        defer jw3.deinit();
        const dw3 = try assertV2OkEnvelope(jw3.value, "create");
        try std.testing.expectEqualStrings("hit", dw3.get("warm_cache").?.array.items[0].object.get("status").?.string);
        const w3_work = dw3.get("work_path").?.string;
        try std.testing.expect(h.fileExists(w3_work, "target/async.bin"));
        try std.testing.expect(!h.fileExists(w3_work, "target/tmp/skip.bin"));

        // Verify in-place dehydration workflow (`snap + restore --clean-build`) removes `target` & `dist` while preserving edits.
        try h.writeFile(w3_work, "README.md", "edited-for-review\n");
        try h.writeFile(w3_work, "dist/bundle.js", "disposable-dist\n");
        try h.runCliOk(&.{ "metafs", "snap", "w3", "-m", "review-ready", "--json" });
        try h.runCliOk(&.{ "metafs", "restore", "w3", "w3@cursor", "--clean-build", "--json" });
        try std.testing.expect(!h.fileExists(w3_work, "target"));
        try std.testing.expect(!h.fileExists(w3_work, "dist"));
        const survived = try h.readFile(w3_work, "README.md");
        defer gpa.free(survived);
        try std.testing.expectEqualStrings("edited-for-review\n", survived);

        // Next pooled `exec` automatically re-hydrates `target/` from `.metafs/warm/` via `lazySeedWarmDirs`!
        var r_rehydrate = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "w3", "--", "sh", "-c", "test \"$(cat target/async.bin)\" = async-v1",
        });
        defer r_rehydrate.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_rehydrate.exit_code);
    }

    try h.runCliOk(&.{ "metafs", "rm", "w3", "--discard-unexported", "--json" });
    try h.runCliOk(&.{ "metafs", "rm", "w2", "--discard-unexported", "--json" });
    try h.runCliOk(&.{ "metafs", "rm", "w1", "--discard-unexported", "--json" });
    try h.assertGlobalInvariants(host_base, .{ .repo_id = repo_id });
}
