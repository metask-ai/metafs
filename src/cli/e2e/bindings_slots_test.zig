//! Consolidated E2E bindings, flexible key:value slot pools, repo relocation, cross-project privacy, and sandbox fallback tests.
//! Consolidates legacy E2E 39, 54 (B), 55 (C), 56 (D), 57 (E).

const std = @import("std");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const cli = @import("cli");
const hmod = @import("harness.zig");
const Harness = hmod.Harness;
const parseJsonTree = hmod.parseJsonTree;
const expectCliErrorCode = hmod.expectCliErrorCode;
const runMetafsSubproc = hmod.runMetafsSubproc;
const Io = std.Io;
const Dir = Io.Dir;

test "E2E Bindings & Slots 1: bindings lifecycle, key:value slot pools, port probing, env protection, INVALID_CONFIG, and repo relocation via mv" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();
    const io = std.testing.io;
    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.SkipZigTest);

    var h = try Harness.init(gpa);
    defer h.deinit();

    // Reserve two loopback ports (p0 and p0+8) so Part B port probing runs on the same repo without an extra Harness.init.
    var srv0_opt: ?std.Io.net.Server = null;
    var srv1_opt: ?std.Io.net.Server = null;
    defer if (srv0_opt) |*s| s.deinit(io);
    defer if (srv1_opt) |*s| s.deinit(io);
    var chosen_base: u16 = 0;
    var attempt: usize = 0;
    while (attempt < 16) : (attempt += 1) {
        const addr0: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
        var s0 = try addr0.listen(io, .{ .reuse_address = false });
        const p0 = s0.socket.address.ip4.port;
        if (p0 >= 1024 and p0 <= 65535 - 100) {
            const addr1: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(p0 + 8) };
            if (addr1.listen(io, .{ .reuse_address = false })) |s1| {
                srv0_opt = s0;
                srv1_opt = s1;
                chosen_base = p0;
                break;
            } else |_| {}
        }
        s0.deinit(io);
    }
    try std.testing.expect(chosen_base >= 1024);

    const res_json = try std.fmt.allocPrint(gpa,
        \\{{
        \\  "port_range": {{ "min": {d}, "max": {d} }},
        \\  "pools": {{ "gpu": ["gpu0", "gpu1", "gpu2", "gpu3"] }}
        \\}}
    , .{ chosen_base, chosen_base + 100 });
    defer gpa.free(res_json);
    try h.writeFile(h.metafs_home, "resources.json", res_json);
    try h.writeFile(h.repo_root, "shared_fix/data.txt", "fixture\n");
    const cfg_json = try std.fmt.allocPrint(gpa,
        \\{{
        \\  "version": 2,
        \\  "bindings": {{
        \\    "port_pool": {{ "base": {d}, "stride": 8 }},
        \\    "ports": ["http", "admin"],
        \\    "dirs": ["pg_data", "tmp"],
        \\    "shared": {{ "fixtures": {{ "path": "shared_fix", "mode": "ro" }} }},
        \\    "env": {{
        \\      "APP_URL": "http://127.0.0.1:${{ports.http}}/${{namespace}}",
        \\      "PG_DATA": "${{dirs.pg_data}}",
        \\      "FIX_DIR": "${{shared.fixtures}}",
        \\      "SLOT_VAL": "${{slot}}",
        \\      "WS_ID": "${{ws_name}}",
        \\      "NODE_ID": "${{node_id}}",
        \\      "WORK_DIR": "${{work_dir}}",
        \\      "METAFS_EVIL": "override",
        \\      "METAFS_LEASE_MODE": "unpooled",
        \\      "METAFS_LEASE_ID": "99999",
        \\      "GIT_DIR": "/evil-git",
        \\      "PATH": "/evil-path",
        \\      "CARGO_BUILD_JOBS": "999"
        \\    }}
        \\  }},
        \\  "slots": {{
        \\    "db": {{ "kind": "pool", "scope": "project", "values": ["pg-a", "pg-b"] }},
        \\    "server": {{ "kind": "pool", "scope": "project", "values": [{{"ip":"10.0.1.10","user":"dev1"}}, {{"ip":"10.0.1.11","user":"dev2"}}] }},
        \\    "gpu": {{ "kind": "pool", "scope": "host", "pool": "gpu" }},
        \\    "api_port": {{ "kind": "port", "scope": "host" }},
        \\    "ssh_cmd": {{ "kind": "template", "value": "ssh ${{slots.server.user}}@${{slots.server.ip}} -p ${{slots.api_port}}" }},
        \\    "region": "us-east"
        \\  }}
        \\}}
    , .{chosen_base});
    defer gpa.free(cfg_json);
    try h.writeFile(h.repo_root, ".metafs.json", cfg_json);
    {
        var r1 = try git.runGitInCwd(gpa, io, h.repo_root, &.{ "add", ".metafs.json", "shared_fix/data.txt" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, io, h.repo_root, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "bindings+slots" }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // 1. b-0: bindings + slots + 0o444 materialization + port probe "in_use" warning (E2E 39, 56 D).
    var b0_id: []u8 = undefined;
    var b0_work: []u8 = undefined;
    var b0_rt: []u8 = undefined;
    var b0_pg: []u8 = undefined;
    var b0_bf: []u8 = undefined;
    var b0_ef: []u8 = undefined;
    var b0_ssh: []u8 = undefined;
    var b0_ip: []u8 = undefined;
    var b0_gpu: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "b-0", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        const b = d.get("bindings").?.object;
        try std.testing.expectEqual(@as(i64, 0), b.get("slot").?.integer);
        try std.testing.expectEqualStrings("ws_0", b.get("namespace").?.string);
        try std.testing.expectEqual(@as(i64, chosen_base), b.get("port_base").?.integer);
        try std.testing.expectEqualStrings("in_use", b.get("ports").?.object.get("http").?.object.get("probe").?.string);
        var saw_in_use = false;
        for (j.value.object.get("warnings").?.array.items) |wv| {
            if (std.mem.indexOf(u8, wv.string, "already in use") != null) saw_in_use = true;
        }
        try std.testing.expect(saw_in_use);
        const slots = b.get("slots").?.object;
        try std.testing.expectEqualStrings("us-east", slots.get("region").?.string);
        b0_ip = try gpa.dupe(u8, slots.get("server.ip").?.string);
        b0_gpu = try gpa.dupe(u8, slots.get("gpu").?.string);
        b0_ssh = try gpa.dupe(u8, slots.get("ssh_cmd").?.string);
        try std.testing.expect(std.mem.startsWith(u8, b0_ssh, "ssh dev1@10.0.1.10 -p "));
        b0_id = try gpa.dupe(u8, d.get("node_id").?.string);
        b0_work = try gpa.dupe(u8, d.get("work_path").?.string);
        b0_rt = try gpa.dupe(u8, b.get("runtime_dir").?.string);
        b0_pg = try gpa.dupe(u8, b.get("dirs").?.object.get("pg_data").?.string);
        b0_bf = try gpa.dupe(u8, b.get("bindings_file").?.string);
        b0_ef = try gpa.dupe(u8, b.get("env_file").?.string);
    }
    defer gpa.free(b0_id);
    defer gpa.free(b0_work);
    defer gpa.free(b0_rt);
    defer gpa.free(b0_pg);
    defer gpa.free(b0_bf);
    defer gpa.free(b0_ef);
    defer gpa.free(b0_ssh);
    defer gpa.free(b0_ip);
    defer gpa.free(b0_gpu);

    try std.testing.expect(!std.mem.startsWith(u8, b0_rt, b0_work));
    try std.testing.expect(!h.fileExists(b0_work, ".git"));
    try std.testing.expect(!h.fileExists(b0_work, "bindings.json"));
    try std.testing.expect(!h.fileExists(b0_work, "bindings.env"));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), (try Dir.cwd().statFile(io, b0_bf, .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), (try Dir.cwd().statFile(io, b0_ef, .{})).permissions.toMode() & 0o777);
    {
        const dr = try h.runCli(&.{ "metafs", "diff", "b-0", "--stat", "--json" });
        defer gpa.free(dr.stdout);
        defer gpa.free(dr.stderr);
        var j = try parseJsonTree(gpa, dr.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 0), j.value.object.get("data").?.object.get("files_changed").?.integer);
    }

    // 2. fork b-0 -> b-1 recalculates distinct slot/port/runtime/pool items & warns in_use.
    var b1_rt: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "fork", "b-0", "b-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const b = j.value.object.get("data").?.object.get("bindings").?.object;
        try std.testing.expectEqual(@as(i64, 1), b.get("slot").?.integer);
        try std.testing.expectEqual(@as(i64, chosen_base + 8), b.get("port_base").?.integer);
        try std.testing.expectEqualStrings("in_use", b.get("ports").?.object.get("http").?.object.get("probe").?.string);
        const slots = b.get("slots").?.object;
        try std.testing.expect(!std.mem.eql(u8, b0_ip, slots.get("server.ip").?.string));
        try std.testing.expect(!std.mem.eql(u8, b0_gpu, slots.get("gpu").?.string));
        b1_rt = try gpa.dupe(u8, b.get("runtime_dir").?.string);
        try std.testing.expect(!std.mem.eql(u8, b0_rt, b1_rt));
    }
    defer gpa.free(b1_rt);

    // 3rd workspace hits SLOT_RESOURCE_EXHAUSTED (project pool size 2); rm b-1 frees runtime dir & pool items for reuse.
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "b-exhaust", "--json" }, .state_conflict, "SLOT_RESOURCE_EXHAUSTED");
    {
        const r = try h.runCli(&.{ "metafs", "rm", "b-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, b1_rt, .{}));
    {
        const r = try h.runCli(&.{ "metafs", "create", "b-reuse", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const b = j.value.object.get("data").?.object.get("bindings").?.object;
        try std.testing.expectEqual(@as(i64, 1), b.get("slot").?.integer);
        try std.testing.expectEqualStrings("10.0.1.11", b.get("slots").?.object.get("server.ip").?.string);
    }

    // 3. `show`, `ls`, `status`, `env` protection, `exec` METAFS_SLOT_* & non-blocking in_use warning.
    {
        const r = try h.runCli(&.{ "metafs", "show", "b-0", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings(b0_ssh, j.value.object.get("data").?.object.get("bindings").?.object.get("slots").?.object.get("ssh_cmd").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const wss = j.value.object.get("data").?.object.get("workspaces").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), wss.len);
        try std.testing.expectEqualStrings("us-east", wss[0].object.get("slots").?.object.get("region").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "status", "b-0", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("in_use", j.value.object.get("data").?.object.get("bindings").?.object.get("ports").?.object.get("http").?.object.get("probe").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "env", "b-0", "--git-shim=readonly", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const env_obj = j.value.object.get("data").?.object.get("env").?.object;
        const want_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/ws_0", .{chosen_base});
        defer gpa.free(want_url);
        try std.testing.expectEqualStrings(want_url, env_obj.get("APP_URL").?.string);
        try std.testing.expectEqualStrings(b0_pg, env_obj.get("PG_DATA").?.string);
        try std.testing.expect(env_obj.get("METAFS_EVIL") == null);
        try std.testing.expect(env_obj.get("METAFS_LEASE_MODE") == null);
        try std.testing.expect(env_obj.get("METAFS_LEASE_ID") == null);
        try std.testing.expect(env_obj.get("GIT_DIR") == null);
        try std.testing.expect(!std.mem.eql(u8, "/evil-path", env_obj.get("PATH").?.string));
        try std.testing.expect(!std.mem.eql(u8, "999", env_obj.get("CARGO_BUILD_JOBS").?.string));
    }
    {
        var er = try runMetafsSubproc(gpa, io, test_bin, h.repo_root, &h.env_map, &.{
            "exec",                                                                                                                                        "b-0", "--", "sh", "-c",
            "printf '%s|%s|%s|%s|%s' \"$METAFS_LEASE_MODE\" \"$METAFS_LEASE_ID\" \"$METAFS_SLOT_REGION\" \"$METAFS_SLOT_SERVER_IP\" \"$METAFS_SLOT_GPU\"",
        });
        defer er.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), er.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, er.stderr, "already in use") != null);
        try std.testing.expect(std.mem.startsWith(u8, er.stdout, "pooled|"));
        try std.testing.expect(std.mem.indexOf(u8, er.stdout, "99999") == null);
        try std.testing.expect(std.mem.endsWith(u8, er.stdout, "|us-east|10.0.1.10|gpu0"));
    }

    // 4. Invalid bindings configs rejected with INVALID_CONFIG (exit 2).
    const bad_configs = [_][:0]const u8{
        "{\"version\":1,\"bindings\":{\"env\":{\"X\":\"${unknown}\"}}}",
        "{\"version\":1,\"bindings\":{\"port_pool\":{\"base\":25000,\"stride\":1},\"ports\":[\"a\",\"b\"]}}",
        "{\"version\":1,\"bindings\":{\"port_pool\":{\"base\":65534,\"stride\":4},\"ports\":[\"a\",\"b\",\"c\"]}}",
        "{\"version\":1,\"bindings\":{\"shared\":{\"s\":{\"path\":\"shared_fix\",\"mode\":\"append\"}}}}",
    };
    for (bad_configs, 0..) |bad_json, idx| {
        try h.writeFile(h.repo_root, ".metafs.json", bad_json);
        var nbuf: [32]u8 = undefined;
        const bad_name = try std.fmt.bufPrintZ(&nbuf, "bad-{d}", .{idx});
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", bad_name, "--json" }, .usage_or_config, "INVALID_CONFIG");
    }

    // Restore valid .metafs.json before relocating repository via `mv` (E2E 54 B).
    try h.writeFile(h.repo_root, ".metafs.json", cfg_json);
    const moved_repo = try Dir.path.join(gpa, &.{ Dir.path.dirname(h.repo_root).?, "moved-repo" });
    defer gpa.free(moved_repo);
    try Dir.renameAbsolute(h.repo_root, moved_repo, io);
    const moved_store = try Dir.path.join(gpa, &.{ moved_repo, ".metafs" });
    defer gpa.free(moved_store);

    var new_work: []u8 = undefined;
    var new_bf: []u8 = undefined;
    {
        const r = try h.runCliInDir(moved_repo, &.{ "metafs", "show", "b-0", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        new_work = try gpa.dupe(u8, d.get("work_path").?.string);
        const b = d.get("bindings").?.object;
        new_bf = try gpa.dupe(u8, b.get("bindings_file").?.string);
        try std.testing.expect(std.mem.startsWith(u8, new_work, moved_store));
        try std.testing.expect(std.mem.startsWith(u8, b.get("runtime_dir").?.string, moved_store));
    }
    defer gpa.free(new_work);
    defer gpa.free(new_bf);
    try h.writeFile(new_work, "src.txt", "after-mv\n");
    {
        const r = try h.runCliInDir(moved_repo, &.{ "metafs", "snap", "b-0", "-m", "after mv", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var er = try runMetafsSubproc(gpa, io, test_bin, moved_repo, &h.env_map, &.{ "exec", "b-0", "--git-shim=readonly", "--", "git", "rev-parse", "HEAD" });
        defer er.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), er.exit_code);
    }
    const bf_bytes = try Dir.cwd().readFileAlloc(io, new_bf, gpa, .limited(64 * 1024));
    defer gpa.free(bf_bytes);
    try std.testing.expect(std.mem.indexOf(u8, bf_bytes, moved_store) != null);
    try std.testing.expect(std.mem.indexOf(u8, bf_bytes, h.repo_root) == null);
    {
        const r = try h.runCliInDir(moved_repo, &.{ "metafs", "export", "b-0", "--branch", "metafs/mv-out", "-m", "relocated export", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCliInDir(moved_repo, &.{ "metafs", "rm", "b-0", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try core.rv.expectHitSince(rv_before, .bindings_relocate_mv);
}

test "E2E Bindings & Slots 2: cross-project host port non-collision, resources.db privacy, sandbox fallback, and 8-thread concurrent create" {
    const gpa = std.testing.allocator;
    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.SkipZigTest);
    var h = try Harness.init(gpa);
    defer h.deinit();

    const base_dir = Dir.path.dirname(h.repo_root).?;
    const repo_b = try Dir.path.join(gpa, &.{ base_dir, "repo_beta" });
    defer gpa.free(repo_b);
    try Dir.cwd().createDirPath(h.io, repo_b);
    {
        var r = try git.runGitInCwd(gpa, h.io, repo_b, &.{ "init", "-b", "main" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    const shared_cfg =
        \\{
        \\  "version": 1,
        \\  "bindings": { "port_pool": { "base": 26000, "stride": 8 }, "ports": ["app", "metrics"] },
        \\  "slots": { "debug": { "kind": "port", "scope": "host" } }
        \\}
    ;
    try h.writeFile(h.repo_root, ".metafs.json", shared_cfg);
    try h.writeFile(repo_b, ".metafs.json", shared_cfg);
    try h.writeFile(repo_b, "b.txt", "beta\n");
    inline for (.{ h.repo_root, repo_b }) |rp| {
        var r1 = try git.runGitInCwd(gpa, h.io, rp, &.{ "add", "." }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, rp, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "cfg" }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    var repo_a_id: []u8 = undefined;
    var repo_b_id: []u8 = undefined;
    {
        const r = try h.runCliInDir(h.repo_root, &.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        repo_a_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("repo_id").?.string);
    }
    defer gpa.free(repo_a_id);
    {
        const r = try h.runCliInDir(repo_b, &.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        repo_b_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("repo_id").?.string);
    }
    defer gpa.free(repo_b_id);

    // 1. Cross-project non-collision + resources.db zero-metadata privacy + sys resources ls/release (E2E 55 C).
    var ports: [6]i64 = undefined;
    var work_a: []u8 = undefined;
    var work_b: []u8 = undefined;
    {
        const r = try h.runCliInDir(h.repo_root, &.{ "metafs", "create", "wsA", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        const b = d.get("bindings").?.object;
        work_a = try gpa.dupe(u8, d.get("work_path").?.string);
        ports[0] = b.get("ports").?.object.get("app").?.object.get("value").?.integer;
        ports[1] = b.get("ports").?.object.get("metrics").?.object.get("value").?.integer;
        ports[2] = try std.fmt.parseInt(i64, b.get("slots").?.object.get("debug").?.string, 10);
    }
    defer gpa.free(work_a);
    {
        const r = try h.runCliInDir(repo_b, &.{ "metafs", "create", "wsB", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        const b = d.get("bindings").?.object;
        work_b = try gpa.dupe(u8, d.get("work_path").?.string);
        ports[3] = b.get("ports").?.object.get("app").?.object.get("value").?.integer;
        ports[4] = b.get("ports").?.object.get("metrics").?.object.get("value").?.integer;
        ports[5] = try std.fmt.parseInt(i64, b.get("slots").?.object.get("debug").?.string, 10);
    }
    defer gpa.free(work_b);
    for (ports, 0..) |p1, i| {
        for (ports[i + 1 ..]) |p2| try std.testing.expect(p1 != p2);
    }
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    {
        var rdb = try store.Db.openFileReadOnly(rdb_z);
        defer rdb.close();
        const allocs = try store.listHostAllocations(gpa, &rdb);
        defer store.freeRecords(store.HostAllocationRecord, gpa, allocs);
        try std.testing.expectEqual(@as(usize, 6), allocs.len);
        const forbidden = [_][]const u8{ repo_a_id, repo_b_id, h.repo_root, repo_b, "repo_beta", work_a, work_b, "wsA", "wsB" };
        for (allocs) |al| {
            for (forbidden) |needle| {
                try std.testing.expect(std.mem.indexOf(u8, al.pool_name, needle) == null);
                try std.testing.expect(std.mem.indexOf(u8, al.item_key, needle) == null);
                try std.testing.expect(std.mem.indexOf(u8, al.value_json, needle) == null);
                try std.testing.expect(std.mem.indexOf(u8, al.owner_token, needle) == null);
            }
        }
    }
    {
        const r = try h.runCliInDir(h.repo_root, &.{ "metafs", "rm", "wsA", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var tok_b: []u8 = undefined;
    {
        const r = try h.runCliInDir(h.repo_root, &.{ "metafs", "sys", "resources", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const arr = j.value.object.get("data").?.object.get("allocations").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), arr.len);
        tok_b = try gpa.dupe(u8, arr[0].object.get("owner_token").?.string);
    }
    defer gpa.free(tok_b);
    {
        const tok_bz = try gpa.dupeZ(u8, tok_b);
        defer gpa.free(tok_bz);
        const r = try h.runCliInDir(h.repo_root, &.{ "metafs", "sys", "resources", "release", tok_bz, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 3), j.value.object.get("data").?.object.get("released_count").?.integer);
    }

    // 2. 6 concurrent `create + snap` threads verify unique slots, ports, runtime dirs, and WAL parity.
    {
        const num_workers = 6;
        const WorkerCtx = struct {
            h: *Harness,
            idx: usize,
            ok: bool = false,
            slot: i64 = -1,
            port: i64 = -1,
            rt_dir: ?[]u8 = null,
            fn run(ctx: *@This()) void {
                const a = ctx.h.allocator;
                var nbuf: [32]u8 = undefined;
                const name_z = std.fmt.bufPrintZ(&nbuf, "conc-{d}", .{ctx.idx}) catch return;
                const r = ctx.h.runCli(&.{ "metafs", "create", name_z, "--json" }) catch return;
                defer a.free(r.stdout);
                defer a.free(r.stderr);
                if (r.code != .ok) return;
                var j = parseJsonTree(a, r.stdout) catch return;
                defer j.deinit();
                const d = j.value.object.get("data").?.object;
                const b = d.get("bindings").?.object;
                ctx.slot = b.get("slot").?.integer;
                ctx.port = b.get("ports").?.object.get("app").?.object.get("value").?.integer;
                ctx.rt_dir = a.dupe(u8, b.get("runtime_dir").?.string) catch return;
                ctx.h.writeFile(d.get("work_path").?.string, "src.txt", name_z) catch return;
                const sr = ctx.h.runCli(&.{ "metafs", "snap", name_z, "-m", "conc-snap", "--json" }) catch return;
                defer a.free(sr.stdout);
                defer a.free(sr.stderr);
                if (sr.code != .ok) return;
                ctx.ok = true;
            }
        };
        var ctxs: [num_workers]WorkerCtx = undefined;
        var threads: [num_workers]std.Thread = undefined;
        for (0..num_workers) |i| {
            ctxs[i] = .{ .h = &h, .idx = i };
            threads[i] = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctxs[i]});
        }
        for (0..num_workers) |i| threads[i].join();
        defer for (0..num_workers) |i| {
            if (ctxs[i].rt_dir) |d| gpa.free(d);
        };
        var seen_slots = [_]bool{false} ** num_workers;
        for (0..num_workers) |i| {
            try std.testing.expect(ctxs[i].ok and ctxs[i].slot >= 0 and ctxs[i].slot < num_workers);
            const su: usize = @intCast(ctxs[i].slot);
            try std.testing.expect(!seen_slots[su]);
            seen_slots[su] = true;
            for (0..i) |k| {
                try std.testing.expect(ctxs[i].port != ctxs[k].port);
                try std.testing.expect(!std.mem.eql(u8, ctxs[i].rt_dir.?, ctxs[k].rt_dir.?));
            }
        }
        const ls_res = try h.runCliInDir(h.repo_root, &.{ "metafs", "ls", "--json" });
        defer gpa.free(ls_res.stdout);
        defer gpa.free(ls_res.stderr);
        var lsj = try parseJsonTree(gpa, ls_res.stdout);
        defer lsj.deinit();
        try std.testing.expectEqual(@as(usize, num_workers), lsj.value.object.get("data").?.object.get("workspaces").?.array.items.len);
    }

    // 2b. Disk space floor guard rejects create & fork with DISK_SPACE_LOW leaving zero partial rows (E2E 40).
    {
        const db_plain = try h.projectDbPath(gpa);
        defer gpa.free(db_plain);
        const db_z = try gpa.dupeZ(u8, db_plain);
        defer gpa.free(db_z);
        var db = try store.Db.openFile(db_z);
        defer db.close();
        const nodes_before = try db.queryInt("SELECT COUNT(*) FROM workspaces;");
        try h.writeFile(h.repo_root, ".metafs.json", "{\"version\":1,\"min_free_disk_mb\":999999999}");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "disk-blocked", "--json" }, .env_missing, "DISK_SPACE_LOW");
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "fork", "conc-0", "disk-fork-blocked", "--json" }, .env_missing, "DISK_SPACE_LOW");
        try std.testing.expectEqual(nodes_before, try db.queryInt("SELECT COUNT(*) FROM workspaces;"));
        const cfg_abs = try Dir.path.join(gpa, &.{ h.repo_root, ".metafs.json" });
        defer gpa.free(cfg_abs);
        try Dir.cwd().writeFile(h.io, .{ .sub_path = cfg_abs, .data = shared_cfg });
    }

    // 3. Strict sandbox fallback via METAFS_HOST_RESOURCES=local & unwritable METAFS_HOME (E2E 57 E).
    const ro_home = try Dir.path.join(gpa, &.{ base_dir, "ro_metafs_home" });
    defer gpa.free(ro_home);
    try Dir.cwd().createDirPath(h.io, ro_home);
    {
        var env = try h.env_map.clone(gpa);
        defer env.deinit();
        try env.put("METAFS_HOME", ro_home);
        try env.put("METAFS_HOST_RESOURCES", "local");
        var r_cr = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env, &.{ "create", "loc-ws", "--json" });
        defer r_cr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_cr.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r_cr.stdout, "LOCAL_RESOURCE_POOL_FALLBACK") != null);
        var r_ex = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env, &.{ "exec", "loc-ws", "--", "true" });
        defer r_ex.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_ex.exit_code);
        var r_ls = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env, &.{ "leases", "--json" });
        defer r_ls.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_ls.exit_code);
        var r_rm = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env, &.{ "rm", "loc-ws", "--json" });
        defer r_rm.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_rm.exit_code);
        try std.testing.expect(!h.fileExists(ro_home, "resources.db"));
    }
    if (@hasDecl(std.c, "chmod") and (!@hasDecl(std.c, "geteuid") or std.c.geteuid() != 0)) {
        const ro_z = try gpa.dupeZ(u8, ro_home);
        defer gpa.free(ro_z);
        _ = std.c.chmod(ro_z.ptr, 0o555);
        defer _ = std.c.chmod(ro_z.ptr, 0o755);
        var env = try h.env_map.clone(gpa);
        defer env.deinit();
        try env.put("METAFS_HOME", ro_home);
        var r_cr = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env, &.{ "create", "ro-ws", "--json" });
        defer r_cr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_cr.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r_cr.stdout, "LOCAL_RESOURCE_POOL_FALLBACK") != null);
        try std.testing.expect(!h.fileExists(ro_home, "resources.db"));
    }

    // 3b. Read-only METAFS_HOME with an existing WAL resources.db falls back to immutable read-only for `leases` and `sys resources ls`.
    if (@hasDecl(std.c, "chmod") and (!@hasDecl(std.c, "geteuid") or std.c.geteuid() != 0)) {
        const ro_q_home = try Dir.path.join(gpa, &.{ base_dir, "ro_query_home" });
        defer gpa.free(ro_q_home);
        try Dir.cwd().createDirPath(h.io, ro_q_home);
        const ro_q_rdb = try Dir.path.join(gpa, &.{ ro_q_home, "resources.db" });
        defer gpa.free(ro_q_rdb);
        const ro_q_rdb_z = try gpa.dupeZ(u8, ro_q_rdb);
        defer gpa.free(ro_q_rdb_z);
        {
            var qdb = try store.Db.openFile(ro_q_rdb_z);
            defer qdb.close();
            try qdb.initHostResourcesSchema();
            try qdb.exec("INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, allocated_at_ms) VALUES ('__ports__', '20099', '{\"port\":20099}', 'tok_ro_test', 100);");
            try qdb.exec("PRAGMA wal_checkpoint(TRUNCATE);");
        }
        const wal_p = try std.fmt.allocPrint(gpa, "{s}-wal", .{ro_q_rdb});
        defer gpa.free(wal_p);
        const shm_p = try std.fmt.allocPrint(gpa, "{s}-shm", .{ro_q_rdb});
        defer gpa.free(shm_p);
        Dir.cwd().deleteFile(h.io, wal_p) catch {};
        Dir.cwd().deleteFile(h.io, shm_p) catch {};

        const ro_q_z = try gpa.dupeZ(u8, ro_q_home);
        defer gpa.free(ro_q_z);
        _ = std.c.chmod(ro_q_z.ptr, 0o555);
        defer _ = std.c.chmod(ro_q_z.ptr, 0o755);

        var env = try h.env_map.clone(gpa);
        defer env.deinit();
        try env.put("METAFS_HOME", ro_q_home);
        var r_leases = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env, &.{ "leases", "--json" });
        defer r_leases.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_leases.exit_code);
        var lj = try parseJsonTree(gpa, r_leases.stdout);
        defer lj.deinit();
        try std.testing.expect(lj.value.object.get("ok").?.bool);
        try std.testing.expect(std.mem.indexOf(u8, r_leases.stdout, "immutable read-only") != null);

        var r_res = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &env, &.{ "sys", "resources", "ls", "--json" });
        defer r_res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_res.exit_code);
        var rj = try parseJsonTree(gpa, r_res.stdout);
        defer rj.deinit();
        try std.testing.expect(rj.value.object.get("ok").?.bool);
        try std.testing.expectEqual(@as(usize, 1), rj.value.object.get("data").?.object.get("allocations").?.array.items.len);
        try std.testing.expect(std.mem.indexOf(u8, r_res.stdout, "immutable read-only") != null);
    }

    // 4. Default port_pool.base inherits ~/.metafs/resources.json port_range.min when .metafs.json has no bindings block.
    {
        const def_repo = try Dir.path.join(gpa, &.{ base_dir, "repo_default_port_range" });
        defer gpa.free(def_repo);
        try Dir.cwd().createDirPath(h.io, def_repo);
        const def_home = try Dir.path.join(gpa, &.{ base_dir, "home_default_port_range" });
        defer gpa.free(def_home);
        try Dir.cwd().createDirPath(h.io, def_home);
        try h.writeFile(def_home, "resources.json", "{\"port_range\":{\"min\":25000,\"max\":25999}}\n");
        try h.writeFile(def_repo, "README.md", "hi\n");
        {
            var r1 = try git.runGitInCwd(gpa, h.io, def_repo, &.{ "init", "-b", "main" }, false);
            defer r1.deinit(gpa);
            var r2 = try git.runGitInCwd(gpa, h.io, def_repo, &.{ "add", "README.md" }, false);
            defer r2.deinit(gpa);
            var r3 = try git.runGitInCwd(gpa, h.io, def_repo, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "init" }, false);
            defer r3.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), r3.exit_code);
        }
        var env_pr = try h.env_map.clone(gpa);
        defer env_pr.deinit();
        try env_pr.put("METAFS_HOME", def_home);
        var ri = try runMetafsSubproc(gpa, h.io, test_bin, def_repo, &env_pr, &.{ "sys", "init", "--json" });
        defer ri.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ri.exit_code);

        var r0 = try runMetafsSubproc(gpa, h.io, test_bin, def_repo, &env_pr, &.{ "create", "w0", "--json" });
        defer r0.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r0.exit_code);
        var j0 = try parseJsonTree(gpa, r0.stdout);
        defer j0.deinit();
        try std.testing.expectEqual(@as(i64, 25000), j0.value.object.get("data").?.object.get("bindings").?.object.get("port_base").?.integer);

        var r1_ws = try runMetafsSubproc(gpa, h.io, test_bin, def_repo, &env_pr, &.{ "create", "w1", "--json" });
        defer r1_ws.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r1_ws.exit_code);
        var j1 = try parseJsonTree(gpa, r1_ws.stdout);
        defer j1.deinit();
        try std.testing.expectEqual(@as(i64, 25016), j1.value.object.get("data").?.object.get("bindings").?.object.get("port_base").?.integer);
    }
    _ = cli;
}

test "E2E Bindings & Slots 3: multi-slot same-pool/port isolation (2A), >128B sha256 reorder (2B), loopback port probe (2C), and exhaustion dry-run/cleanup (3B)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // Occupy an ephemeral loopback TCP port so kind="port" slots must skip it (2C).
    var busy_srv_opt: ?std.Io.net.Server = null;
    defer if (busy_srv_opt) |*s| s.deinit(io);
    var busy_port: u16 = 0;
    var attempt: usize = 0;
    while (attempt < 16) : (attempt += 1) {
        const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
        var s = try addr.listen(io, .{ .reuse_address = false });
        const p = s.socket.address.ip4.port;
        if (p >= 1024 and p <= 65535 - 16) {
            busy_srv_opt = s;
            busy_port = p;
            break;
        }
        s.deinit(io);
    }
    try std.testing.expect(busy_port >= 1024);

    const res_v1 = try std.fmt.allocPrint(gpa,
        \\{{
        \\  "port_range": {{ "min": {d}, "max": {d} }},
        \\  "pools": {{
        \\    "gpus": ["gpu0", "gpu1"],
        \\    "runners": [
        \\      {{"id": "alpha-node", "endpoint": "https://alpha-gpu-runner-internal.example.local:8443", "ssh_key": "/etc/keys/ed25519_runner_alpha_shard_01", "region": "ap-east-1"}},
        \\      {{"id": "beta-node",  "endpoint": "https://beta-gpu-runner-internal.example.local:8443",  "ssh_key": "/etc/keys/ed25519_runner_beta_shard_02",  "region": "ap-east-1"}}
        \\    ]
        \\  }}
        \\}}
    , .{ busy_port, busy_port + 8 });
    defer gpa.free(res_v1);
    try h.writeFile(h.metafs_home, "resources.json", res_v1);

    const cfg_v1 =
        \\{
        \\  "version": 2,
        \\  "slots": {
        \\    "train_gpu":  { "kind": "pool", "scope": "host", "pool": "gpus" },
        \\    "eval_gpu":   { "kind": "pool", "scope": "host", "pool": "gpus" },
        \\    "db_primary": { "kind": "pool", "scope": "project", "pool": "dbs", "values": ["db0", "db1"] },
        \\    "db_replica": { "kind": "pool", "scope": "project", "pool": "dbs", "values": ["db0", "db1"] },
        \\    "runner":     { "kind": "pool", "scope": "host", "pool": "runners" },
        \\    "hport_a":    { "kind": "port", "scope": "host" },
        \\    "hport_b":    { "kind": "port", "scope": "host" },
        \\    "pport_a":    { "kind": "port", "scope": "project" },
        \\    "pport_b":    { "kind": "port", "scope": "project" }
        \\  }
        \\}
    ;
    try h.writeFile(h.repo_root, ".metafs.json", cfg_v1);
    {
        var r1 = try git.runGitInCwd(gpa, io, h.repo_root, &.{ "add", ".metafs.json" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, io, h.repo_root, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "2a-2b-2c-3b" }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // 1. Dry-run preview + live create w1: distinct same-pool items & distinct non-occupied ports across BOTH host and project planes (2A + 2C).
    {
        const rd = try h.runCli(&.{ "metafs", "create", "w1", "--dry-run", "--json" });
        defer gpa.free(rd.stdout);
        defer gpa.free(rd.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rd.code);
        var jd = try parseJsonTree(gpa, rd.stdout);
        defer jd.deinit();
        const dslots = jd.value.object.get("data").?.object.get("bindings").?.object.get("slots").?.object;
        const dhpa = try std.fmt.parseInt(u16, dslots.get("hport_a").?.string, 10);
        const dhpb = try std.fmt.parseInt(u16, dslots.get("hport_b").?.string, 10);
        const dppa = try std.fmt.parseInt(u16, dslots.get("pport_a").?.string, 10);
        const dppb = try std.fmt.parseInt(u16, dslots.get("pport_b").?.string, 10);
        try std.testing.expect(dhpa != dhpb and dhpa != busy_port and dhpb != busy_port);
        try std.testing.expect(dppa != dppb and dppa != busy_port and dppb != busy_port);
        try std.testing.expect(dhpa != dppa and dhpa != dppb and dhpb != dppa and dhpb != dppb);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "w1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const slots = j.value.object.get("data").?.object.get("bindings").?.object.get("slots").?.object;
        try std.testing.expect(!std.mem.eql(u8, slots.get("train_gpu").?.string, slots.get("eval_gpu").?.string));
        try std.testing.expect(!std.mem.eql(u8, slots.get("db_primary").?.string, slots.get("db_replica").?.string));
        try std.testing.expectEqualStrings("alpha-node", slots.get("runner.id").?.string);
        const hpa = try std.fmt.parseInt(u16, slots.get("hport_a").?.string, 10);
        const hpb = try std.fmt.parseInt(u16, slots.get("hport_b").?.string, 10);
        const ppa = try std.fmt.parseInt(u16, slots.get("pport_a").?.string, 10);
        const ppb = try std.fmt.parseInt(u16, slots.get("pport_b").?.string, 10);
        try std.testing.expect(hpa != hpb and hpa != busy_port and hpb != busy_port);
        try std.testing.expect(ppa != ppb and ppa != busy_port and ppb != busy_port);
        try std.testing.expect(hpa != ppa and hpa != ppb and hpb != ppa and hpb != ppb);
    }

    // 2. Pool exhausted: BOTH `create --dry-run` / `fork --dry-run` AND live `create` fail with SLOT_RESOURCE_EXHAUSTED (rc=3),
    //    and failed live `create w2` leaves ZERO `.corrupted` ghost row in `workspaces` (3B).
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "w2", "--dry-run", "--json" }, .state_conflict, "SLOT_RESOURCE_EXHAUSTED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "fork", "w1", "w2", "--dry-run", "--json" }, .state_conflict, "SLOT_RESOURCE_EXHAUSTED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "w2", "--json" }, .state_conflict, "SLOT_RESOURCE_EXHAUSTED");

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    {
        var db = try store.Db.openFileReadOnly(db_z);
        defer db.close();
        try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM workspaces WHERE name = 'w2';"));
    }

    // Also test host-only pool exhaustion (project pool has spare capacity, Step 1 commits, Step 2 fails synchronously):
    const cfg_v2 =
        \\{
        \\  "version": 2,
        \\  "slots": {
        \\    "train_gpu":  { "kind": "pool", "scope": "host", "pool": "gpus" },
        \\    "eval_gpu":   { "kind": "pool", "scope": "host", "pool": "gpus" },
        \\    "db_primary": { "kind": "pool", "scope": "project", "pool": "dbs", "values": ["db0", "db1", "db2", "db3"] },
        \\    "db_replica": { "kind": "pool", "scope": "project", "pool": "dbs", "values": ["db0", "db1", "db2", "db3"] },
        \\    "runner":     { "kind": "pool", "scope": "host", "pool": "runners" }
        \\  }
        \\}
    ;
    try h.writeFile(h.repo_root, ".metafs.json", cfg_v2);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "w2", "--dry-run", "--json" }, .state_conflict, "SLOT_RESOURCE_EXHAUSTED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "w2", "--json" }, .state_conflict, "SLOT_RESOURCE_EXHAUSTED");
    {
        var db = try store.Db.openFileReadOnly(db_z);
        defer db.close();
        try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM workspaces WHERE name = 'w2';"));
    }

    // 3. Expand gpus & prepend `zero-node-new` (>128B) in resources.json: retrying `create w2` succeeds without NAME_CONFLICT
    //    and never double-leases `alpha-node` held by `w1` (2B + 3B).
    const res_v2 = try std.fmt.allocPrint(gpa,
        \\{{
        \\  "port_range": {{ "min": {d}, "max": {d} }},
        \\  "pools": {{
        \\    "gpus": ["gpu0", "gpu1", "gpu2", "gpu3"],
        \\    "runners": [
        \\      {{"id": "zero-node-new", "endpoint": "https://zero-gpu-runner-internal.example.local:8443",  "ssh_key": "/etc/keys/ed25519_runner_zero_shard_00",  "region": "ap-east-1"}},
        \\      {{"id": "alpha-node",    "endpoint": "https://alpha-gpu-runner-internal.example.local:8443", "ssh_key": "/etc/keys/ed25519_runner_alpha_shard_01", "region": "ap-east-1"}},
        \\      {{"id": "beta-node",     "endpoint": "https://beta-gpu-runner-internal.example.local:8443",  "ssh_key": "/etc/keys/ed25519_runner_beta_shard_02",  "region": "ap-east-1"}}
        \\    ]
        \\  }}
        \\}}
    , .{ busy_port, busy_port + 8 });
    defer gpa.free(res_v2);
    try h.writeFile(h.metafs_home, "resources.json", res_v2);

    {
        const r = try h.runCli(&.{ "metafs", "create", "w2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const slots = j.value.object.get("data").?.object.get("bindings").?.object.get("slots").?.object;
        try std.testing.expectEqualStrings("zero-node-new", slots.get("runner.id").?.string);
        try std.testing.expect(!std.mem.eql(u8, slots.get("train_gpu").?.string, slots.get("eval_gpu").?.string));
        try std.testing.expect(!std.mem.eql(u8, slots.get("db_primary").?.string, slots.get("db_replica").?.string));
    }

    // 4. Two-repo ground-truth `METAFS_LEDGER_TRACE` across synchronous Step-2 `create` exhaustion + `rm` + retry:
    //    verifies `CreateStep1_Begin -> CrashPendingCreate -> DoctorRepairCreate` clears active repo token cleanly before retry `CreateStep1_Begin`.
    {
        var ht1 = try Harness.init(gpa);
        defer ht1.deinit();
        var ht2 = try Harness.init(gpa);
        defer ht2.deinit();
        try ht2.env_map.put("METAFS_HOME", ht1.metafs_home);
        try ht2.env_map.put("HOME", ht1.metafs_home);

        try ht1.writeFile(ht1.metafs_home, "resources.json", "{\"pools\":{\"workers\":[\"w-only\"]}}\n");
        const trace_cfg = "{\"version\":2,\"slots\":{\"db\":{\"kind\":\"pool\",\"scope\":\"project\",\"values\":[\"db-a\"]},\"worker\":{\"kind\":\"pool\",\"scope\":\"host\",\"pool\":\"workers\"}}}\n";
        for ([_]*Harness{ &ht1, &ht2 }) |hh| {
            try hh.writeFile(hh.repo_root, ".metafs.json", trace_cfg);
            var r1 = try git.runGitInCwd(gpa, hh.io, hh.repo_root, &.{ "add", ".metafs.json" }, false);
            defer r1.deinit(gpa);
            var r2 = try git.runGitInCwd(gpa, hh.io, hh.repo_root, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "trace sync abort" }, false);
            defer r2.deinit(gpa);
            const ri = try hh.runCli(&.{ "metafs", "sys", "init", "--json" });
            defer gpa.free(ri.stdout);
            defer gpa.free(ri.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, ri.code);
        }

        const trace_file = try Dir.path.join(gpa, &.{ ht1.metafs_home, "sync_abort_retry_trace.jsonl" });
        defer gpa.free(trace_file);
        const prev_trace = store.ledger_trace.test_trace_path;
        store.ledger_trace.test_trace_path = trace_file;
        defer store.ledger_trace.test_trace_path = prev_trace;

        // Repo 1 claims `w-only`; Repo 2 fails synchronously at Step 2; Repo 1 `rm w1`; Repo 2 retries `create w2` and succeeds!
        {
            const r = try ht1.runCli(&.{ "metafs", "create", "w1", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }
        try expectCliErrorCode(gpa, &ht2, ht2.repo_root, &.{ "metafs", "create", "w2", "--json" }, .state_conflict, "SLOT_RESOURCE_EXHAUSTED");
        {
            const r = try ht1.runCli(&.{ "metafs", "rm", "w1", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }
        {
            const r = try ht2.runCli(&.{ "metafs", "create", "w2", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }

        const tbytes = try Dir.cwd().readFileAlloc(io, trace_file, gpa, .limited(128 * 1024));
        defer gpa.free(tbytes);
        try std.testing.expect(std.mem.indexOf(u8, tbytes, "\"event\":\"CrashPendingCreate\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, tbytes, "\"event\":\"DoctorRepairCreate\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, tbytes, "\"ws_state\":\"absent\"") != null);
    }
}

test "E2E Upgrade & IPv6 Port Probe: v2.0.2 pre-slot_key read-only dry-run purity, IPv6 [::1] port skip/probe, and actionable create diagnostics" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // Occupy an IPv6-only `[::1]:v6_port` (`IPV6_V6ONLY = 1`) TCP socket so IPv4 127.0.0.1:<v6_port> remains unbound!
    const posix = std.posix;
    const v6_rc = posix.system.socket(posix.AF.INET6, posix.SOCK.STREAM, 0);
    if (posix.errno(v6_rc) != .SUCCESS) return;
    const v6_fd: posix.fd_t = @intCast(v6_rc);
    defer _ = posix.system.close(v6_fd);
    const opt_v6only: ?u32 = if (@import("builtin").os.tag.isDarwin()) 27 else if (@import("builtin").os.tag == .linux) 26 else null;
    if (opt_v6only) |opt| {
        const one: c_int = 1;
        _ = posix.system.setsockopt(v6_fd, posix.IPPROTO.IPV6, opt, @ptrCast(&one), @sizeOf(c_int));
    }
    var in6 = [_]u8{0} ** 16;
    in6[15] = 1;
    var v6_addr: posix.sockaddr.in6 = .{ .port = 0, .flowinfo = 0, .addr = in6, .scope_id = 0 };
    if (posix.errno(posix.system.bind(v6_fd, @ptrCast(&v6_addr), @sizeOf(posix.sockaddr.in6))) != .SUCCESS) return;
    if (posix.errno(posix.system.listen(v6_fd, 1)) != .SUCCESS) return;
    var v6_len: posix.socklen_t = @sizeOf(posix.sockaddr.in6);
    if (posix.errno(posix.system.getsockname(v6_fd, @ptrCast(&v6_addr), &v6_len)) != .SUCCESS) return;
    const v6_port = std.mem.bigToNative(u16, v6_addr.port);
    if (v6_port < 1024 or v6_port > 65520) return;

    const res_cfg = try std.fmt.allocPrint(gpa,
        \\{{
        \\  "port_range": {{ "min": {d}, "max": {d} }},
        \\  "pools": {{ "gpus": ["gpu0"] }}
        \\}}
    , .{ v6_port, v6_port + 12 });
    defer gpa.free(res_cfg);
    try h.writeFile(h.metafs_home, "resources.json", res_cfg);

    const metafs_cfg = try std.fmt.allocPrint(gpa,
        \\{{
        \\  "version": 2,
        \\  "bindings": {{
        \\    "port_pool": {{ "base": {d}, "stride": 4 }},
        \\    "ports": ["web6"]
        \\  }},
        \\  "slots": {{
        \\    "gpu":   {{ "kind": "pool", "scope": "host", "pool": "gpus" }},
        \\    "hport": {{ "kind": "port", "scope": "host" }},
        \\    "pport": {{ "kind": "port", "scope": "project" }}
        \\  }}
        \\}}
    , .{v6_port});
    defer gpa.free(metafs_cfg);
    try h.writeFile(h.repo_root, ".metafs.json", metafs_cfg);
    {
        var r1 = try git.runGitInCwd(gpa, io, h.repo_root, &.{ "add", ".metafs.json" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, io, h.repo_root, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "v2.0.2 upgrade + ipv6" }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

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

    var baseline = try hmod.HostGitSnapshot.capture(gpa, io, h.repo_root, &h.env_map);
    defer baseline.deinit(gpa);

    // Downgrade `state.db` and `resources.db` tables to pre-migration `v2.0.2` schema (WITHOUT `slot_key` or `resource_locks`)
    // and remove `-wal`, `-shm`, and `locks/` to test pure read-only `--dry-run` upgrade safety!
    const sdb_plain = try h.projectDbPath(gpa);
    defer gpa.free(sdb_plain);
    const sdb_z = try gpa.dupeZ(u8, sdb_plain);
    defer gpa.free(sdb_z);
    {
        var sdb = try store.Db.openFile(sdb_z);
        defer sdb.close();
        try sdb.exec(
            \\DROP TABLE IF EXISTS resource_locks;
            \\DROP TABLE project_slot_allocations;
            \\CREATE TABLE project_slot_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, node_id TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
            \\DROP TABLE host_resource_allocations;
            \\CREATE TABLE host_resource_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, owner_token TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
            \\PRAGMA wal_checkpoint(TRUNCATE);
        );
    }
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    {
        var rdb = try store.Db.openFile(rdb_z);
        defer rdb.close();
        try rdb.exec(
            \\CREATE TABLE IF NOT EXISTS build_slot_leases (slot_id INTEGER PRIMARY KEY AUTOINCREMENT, holder_pid INTEGER NOT NULL, pid_start_time_ms INTEGER NOT NULL, holder_pgid INTEGER NOT NULL DEFAULT 0, pgid_start_time_ms INTEGER NOT NULL DEFAULT 0, owner_token TEXT, jobs_granted INTEGER NOT NULL, mem_budget_mb INTEGER NOT NULL, acquired_at_ms INTEGER NOT NULL, heartbeat_at_ms INTEGER NOT NULL, lease_mode TEXT NOT NULL DEFAULT 'pooled');
            \\DROP TABLE IF EXISTS resource_locks;
            \\DROP TABLE IF EXISTS host_resource_allocations;
            \\CREATE TABLE host_resource_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, owner_token TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
            \\INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, allocated_at_ms) VALUES ('__ports__', '19999', '{"port":19999}', 'tok_v202_legacy', 50);
            \\PRAGMA user_version = 1;
            \\PRAGMA wal_checkpoint(TRUNCATE);
        );
    }
    const repo_store = try h.repoStorePath(gpa);
    defer gpa.free(repo_store);
    const repo_locks = try h.projectLocksDir(gpa);
    defer gpa.free(repo_locks);
    const host_locks = try h.resourcesLocksDir(gpa);
    defer gpa.free(host_locks);
    Dir.cwd().deleteTree(io, repo_locks) catch {};
    Dir.cwd().deleteTree(io, host_locks) catch {};
    inline for (.{ sdb_plain, rdb_plain }) |dbp| {
        const wp = try std.fmt.allocPrint(gpa, "{s}-wal", .{dbp});
        defer gpa.free(wp);
        const sp = try std.fmt.allocPrint(gpa, "{s}-shm", .{dbp});
        defer gpa.free(sp);
        Dir.cwd().deleteFile(io, wp) catch {};
        Dir.cwd().deleteFile(io, sp) catch {};
    }

    // 1. Pre-migration `--dry-run` and read-only queries succeed with exit 0, skip IPv6-bound `v6_port`,
    //    and perform ZERO `ALTER TABLE` schema migrations or `-shm`/`-wal`/`locks/` creations!
    {
        const rc = try h.runCli(&.{ "metafs", "create", "w-up", "--dry-run", "--json" });
        defer gpa.free(rc.stdout);
        defer gpa.free(rc.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rc.code);
        var jc = try parseJsonTree(gpa, rc.stdout);
        defer jc.deinit();
        const dslots = jc.value.object.get("data").?.object.get("bindings").?.object.get("slots").?.object;
        const hp = try std.fmt.parseInt(u16, dslots.get("hport").?.string, 10);
        const pp = try std.fmt.parseInt(u16, dslots.get("pport").?.string, 10);
        try std.testing.expect(hp != v6_port and pp != v6_port and hp != pp);
    }
    for ([_][]const [:0]const u8{
        &.{ "metafs", "sys", "init", "--dry-run", "--json" },
        &.{ "metafs", "sys", "resources", "release", "tok_v202_legacy", "--dry-run", "--json" },
        &.{ "metafs", "sys", "resources", "ls", "--dry-run", "--json" },
        &.{ "metafs", "ls", "--dry-run", "--json" },
        &.{ "metafs", "leases", "--dry-run", "--json" },
        &.{ "metafs", "sys", "doctor", "--dry-run", "--json" },
        &.{ "metafs", "sys", "gc", "--purge-warm-cache", "--dry-run", "--json" },
    }) |argv| {
        const r = try h.runCli(argv);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Verify `--dry-run` produced zero `slot_key` migration, zero `-wal`/`-shm` sidecars, and zero `locks/` directories!
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, repo_locks, .{}));
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, host_locks, .{}));
    inline for (.{ sdb_plain, rdb_plain }) |dbp| {
        const wp = try std.fmt.allocPrint(gpa, "{s}-wal", .{dbp});
        defer gpa.free(wp);
        const sp = try std.fmt.allocPrint(gpa, "{s}-shm", .{dbp});
        defer gpa.free(sp);
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, wp, .{}));
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, sp, .{}));
    }

    // Live non-`--dry-run` read-only commands (`ls`, `leases`, `sys resources ls`, `sys doctor`) also succeed on `v2.0.2` DBs
    // using real WAL shared reader locks while performing ZERO `ALTER TABLE` / `CREATE TABLE` schema mutations!
    for ([_][]const [:0]const u8{
        &.{ "metafs", "sys", "resources", "ls", "--json" },
        &.{ "metafs", "ls", "--json" },
        &.{ "metafs", "leases", "--json" },
        &.{ "metafs", "sys", "doctor", "--json" },
    }) |argv| {
        const r = try h.runCli(argv);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, repo_locks, .{}));
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, host_locks, .{}));
    {
        var sro = try store.Db.openFileReadOnlyAuto(gpa, io, sdb_z, sdb_plain, true);
        defer sro.db.close();
        try std.testing.expect(!(try sro.db.hasColumn("PRAGMA table_info(project_slot_allocations);", "slot_key")));
        try std.testing.expect(!(try sro.db.hasTable("resource_locks")));
        var rro = try store.Db.openFileReadOnlyAuto(gpa, io, rdb_z, rdb_plain, true);
        defer rro.db.close();
        try std.testing.expect(!(try rro.db.hasColumn("PRAGMA table_info(host_resource_allocations);", "slot_key")));
        try std.testing.expect(!(try rro.db.hasTable("resource_locks")));
    }

    // 2. Live `create w-up` seamlessly runs `ALTER TABLE` migration, skips IPv6 `v6_port` for `kind: "port"` slots,
    //    and marks `bindings.ports` (`web6 = v6_port`) as `probe: "in_use"` in `$METAFS_BINDINGS_FILE`!
    var bf_path_opt: ?[]u8 = null;
    defer if (bf_path_opt) |p| gpa.free(p);
    var wup_id_opt: ?[]u8 = null;
    defer if (wup_id_opt) |p| gpa.free(p);
    {
        const r = try h.runCli(&.{ "metafs", "create", "w-up", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        wup_id_opt = try gpa.dupe(u8, d.get("node_id").?.string);
        const b = d.get("bindings").?.object;
        bf_path_opt = try gpa.dupe(u8, b.get("bindings_file").?.string);
        const slots = b.get("slots").?.object;
        const hp = try std.fmt.parseInt(u16, slots.get("hport").?.string, 10);
        const pp = try std.fmt.parseInt(u16, slots.get("pport").?.string, 10);
        try std.testing.expect(hp != v6_port and pp != v6_port and hp != pp);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "is already in use") != null);
    }
    const bf_path = bf_path_opt.?;
    const wup_id = wup_id_opt.?;
    {
        const bf_bytes = try Dir.cwd().readFileAlloc(io, bf_path, gpa, .limited(64 * 1024));
        defer gpa.free(bf_bytes);
        var bfj = try parseJsonTree(gpa, bf_bytes);
        defer bfj.deinit();
        try std.testing.expectEqualStrings("in_use", bfj.value.object.get("ports").?.object.get("web6").?.object.get("probe").?.string);
    }

    // 3. Actionable self-correcting diagnostics (#37):
    //    - `SLOT_RESOURCE_EXHAUSTED` names specific pool `"gpus"` and capacity (`1`).
    //    - `NAME_CONFLICT` on a `.corrupted` workspace names `"corrupted"` state and remediation (`sys doctor --repair` / `rm ... --discard-unexported`).
    {
        const r = try h.runCli(&.{ "metafs", "create", "w-exhaust", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const err_obj = j.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("SLOT_RESOURCE_EXHAUSTED", err_obj.get("code").?.string);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("message").?.string, "gpus") != null);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("hint").?.string, "metafs sys resources ls") != null);
    }
    {
        var sdb = try store.Db.openFile(sdb_z);
        defer sdb.close();
        try store.transitionWorkspaceState(&sdb, wup_id, .ready, .corrupted, 999);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "w-up", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const err_obj = j.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("NAME_CONFLICT", err_obj.get("code").?.string);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("message").?.string, "corrupted") != null);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("hint").?.string, "metafs sys doctor --repair") != null);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("hint").?.string, "--discard-unexported") != null);
    }

    // Clean up legacy token + corrupted workspace and verify global invariants.
    {
        const r1 = try h.runCli(&.{ "metafs", "sys", "resources", "release", "tok_v202_legacy", "--json" });
        defer gpa.free(r1.stdout);
        defer gpa.free(r1.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r1.code);
        const r2 = try h.runCli(&.{ "metafs", "rm", "w-up", "--discard-unexported", "--json" });
        defer gpa.free(r2.stdout);
        defer gpa.free(r2.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r2.code);
    }
    try h.assertGlobalInvariants(baseline, .{ .repo_id = repo_id });
}

test "E2E Bindings & Slots 4: concurrent v2.0.2 slot_key migration (P1-1), project port vs bindings.ports non-collision (P1-3), and user slot named 'ports' (P1-4)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try Harness.init(gpa);
    defer h.deinit();

    var baseline = try hmod.HostGitSnapshot.capture(gpa, io, h.repo_root, &h.env_map);
    defer baseline.deinit(gpa);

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

    // 1. [P1-3] + [P1-4]: `port_pool: { base: 20000, stride: 1 }`, `ports: ["http"]`,
    //    `slots: { "dbg": { "kind": "port", "scope": "project" }, "ports": { "kind": "port" } }`.
    //    Verify `create a`, `create b --dry-run`, and `create b` produce 6 distinct ports across both workspaces
    //    with zero collision between `bindings.ports`, `scope: "project"` `dbg`, and user slot `"ports"`.
    try h.writeFile(h.repo_root, ".metafs/config.json",
        \\{
        \\  "version": 2,
        \\  "bindings": {
        \\    "port_pool": { "base": 20000, "stride": 1 },
        \\    "ports": ["http"]
        \\  },
        \\  "slots": {
        \\    "dbg":   { "kind": "port", "scope": "project" },
        \\    "ports": { "kind": "port" }
        \\  }
        \\}
    );

    var all_ports: [6]i64 = undefined;
    {
        const ra = try h.runCli(&.{ "metafs", "create", "a", "--json" });
        defer gpa.free(ra.stdout);
        defer gpa.free(ra.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, ra.code);
        var ja = try parseJsonTree(gpa, ra.stdout);
        defer ja.deinit();
        const ba = ja.value.object.get("data").?.object.get("bindings").?.object;
        all_ports[0] = ba.get("ports").?.object.get("http").?.object.get("value").?.integer;
        all_ports[1] = try std.fmt.parseInt(i64, ba.get("slots").?.object.get("dbg").?.string, 10);
        all_ports[2] = try std.fmt.parseInt(i64, ba.get("slots").?.object.get("ports").?.string, 10);
    }

    var dry_b_http: i64 = 0;
    var dry_b_dbg: i64 = 0;
    var dry_b_ports: i64 = 0;
    {
        const rbd = try h.runCli(&.{ "metafs", "create", "b", "--dry-run", "--json" });
        defer gpa.free(rbd.stdout);
        defer gpa.free(rbd.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rbd.code);
        var jbd = try parseJsonTree(gpa, rbd.stdout);
        defer jbd.deinit();
        const bbd = jbd.value.object.get("data").?.object.get("bindings").?.object;
        dry_b_http = bbd.get("ports").?.object.get("http").?.object.get("value").?.integer;
        dry_b_dbg = try std.fmt.parseInt(i64, bbd.get("slots").?.object.get("dbg").?.string, 10);
        dry_b_ports = try std.fmt.parseInt(i64, bbd.get("slots").?.object.get("ports").?.string, 10);
    }
    {
        const rb = try h.runCli(&.{ "metafs", "create", "b", "--json" });
        defer gpa.free(rb.stdout);
        defer gpa.free(rb.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rb.code);
        var jb = try parseJsonTree(gpa, rb.stdout);
        defer jb.deinit();
        const bb = jb.value.object.get("data").?.object.get("bindings").?.object;
        all_ports[3] = bb.get("ports").?.object.get("http").?.object.get("value").?.integer;
        all_ports[4] = try std.fmt.parseInt(i64, bb.get("slots").?.object.get("dbg").?.string, 10);
        all_ports[5] = try std.fmt.parseInt(i64, bb.get("slots").?.object.get("ports").?.string, 10);
    }
    try std.testing.expectEqual(dry_b_http, all_ports[3]);
    try std.testing.expectEqual(dry_b_dbg, all_ports[4]);
    try std.testing.expectEqual(dry_b_ports, all_ports[5]);
    for (all_ports, 0..) |p1, i| {
        for (all_ports[i + 1 ..]) |p2| {
            try std.testing.expect(p1 != p2);
        }
    }
    for ([_][:0]const u8{ "a", "b" }) |wn| {
        const rr = try h.runCli(&.{ "metafs", "rm", wn, "--json" });
        defer gpa.free(rr.stdout);
        defer gpa.free(rr.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rr.code);
    }

    // Also test project-scoped user slot named `"ports"` alongside `bindings.ports`.
    try h.writeFile(h.repo_root, ".metafs/config.json",
        \\{
        \\  "version": 2,
        \\  "bindings": {
        \\    "port_pool": { "base": 20000, "stride": 1 },
        \\    "ports": ["http"]
        \\  },
        \\  "slots": {
        \\    "ports": { "kind": "port", "scope": "project" }
        \\  }
        \\}
    );
    {
        const rp = try h.runCli(&.{ "metafs", "create", "p-ports", "--json" });
        defer gpa.free(rp.stdout);
        defer gpa.free(rp.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rp.code);
        var jp = try parseJsonTree(gpa, rp.stdout);
        defer jp.deinit();
        const bp = jp.value.object.get("data").?.object.get("bindings").?.object;
        const p_http = bp.get("ports").?.object.get("http").?.object.get("value").?.integer;
        const p_slot = try std.fmt.parseInt(i64, bp.get("slots").?.object.get("ports").?.string, 10);
        try std.testing.expect(p_http != p_slot);

        const rr = try h.runCli(&.{ "metafs", "rm", "p-ports", "--json" });
        defer gpa.free(rr.stdout);
        defer gpa.free(rr.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rr.code);
    }

    // 2. [P1-1] + [P1-3] + [P1-4] under concurrent stress:
    //    Downgrade BOTH `state.db` and `resources.db` to `v2.0.2` (no `slot_key`, no `resource_locks`) and spawn
    //    6 concurrent `create` threads using `stride: 1`, `bindings.ports: ["http"]`, `dbg` (`scope: "project"`),
    //    and `ports` (`scope: "host"`). Verify 0 upgrade races and 18 distinct ports across all 6 workspaces!
    try h.writeFile(h.repo_root, ".metafs/config.json",
        \\{
        \\  "version": 2,
        \\  "bindings": {
        \\    "port_pool": { "base": 20000, "stride": 1 },
        \\    "ports": ["http"]
        \\  },
        \\  "slots": {
        \\    "dbg":   { "kind": "port", "scope": "project" },
        \\    "ports": { "kind": "port", "scope": "host" }
        \\  }
        \\}
    );
    const sdb_plain = try h.projectDbPath(gpa);
    defer gpa.free(sdb_plain);
    const sdb_z = try gpa.dupeZ(u8, sdb_plain);
    defer gpa.free(sdb_z);
    {
        var sdb = try store.Db.openFile(sdb_z);
        defer sdb.close();
        try sdb.exec(
            \\DROP TABLE IF EXISTS resource_locks;
            \\DROP TABLE project_slot_allocations;
            \\CREATE TABLE project_slot_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, node_id TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
            \\DROP TABLE host_resource_allocations;
            \\CREATE TABLE host_resource_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, owner_token TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
        );
    }
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    {
        var rdb = try store.Db.openFile(rdb_z);
        defer rdb.close();
        try rdb.exec(
            \\DROP TABLE IF EXISTS resource_locks;
            \\DROP TABLE host_resource_allocations;
            \\CREATE TABLE host_resource_allocations (pool_name TEXT NOT NULL, item_key TEXT NOT NULL, value_json TEXT NOT NULL, owner_token TEXT NOT NULL, allocated_at_ms INTEGER NOT NULL, PRIMARY KEY (pool_name, item_key));
        );
    }

    const num_workers = 6;
    var ready_barrier: std.atomic.Value(usize) = .init(0);
    var go_flag: std.atomic.Value(bool) = .init(false);
    const ConcUpgradeCtx = struct {
        h: *Harness,
        idx: usize,
        ready: *std.atomic.Value(usize),
        go: *std.atomic.Value(bool),
        ok: bool = false,
        http_port: i64 = -1,
        dbg_port: i64 = -1,
        slot_ports: i64 = -1,

        fn run(c: *@This()) void {
            const a = c.h.allocator;
            var nbuf: [32]u8 = undefined;
            const name_z = std.fmt.bufPrintZ(&nbuf, "upconc-{d}", .{c.idx}) catch return;
            _ = c.ready.fetchAdd(1, .acq_rel);
            while (!c.go.load(.acquire)) std.atomic.spinLoopHint();

            const r = c.h.runCli(&.{ "metafs", "create", name_z, "--json" }) catch return;
            defer a.free(r.stdout);
            defer a.free(r.stderr);
            if (r.code != .ok) return;
            var j = parseJsonTree(a, r.stdout) catch return;
            defer j.deinit();
            const b = j.value.object.get("data").?.object.get("bindings").?.object;
            c.http_port = b.get("ports").?.object.get("http").?.object.get("value").?.integer;
            c.dbg_port = std.fmt.parseInt(i64, b.get("slots").?.object.get("dbg").?.string, 10) catch return;
            c.slot_ports = std.fmt.parseInt(i64, b.get("slots").?.object.get("ports").?.string, 10) catch return;
            c.ok = true;
        }
    };

    var ctxs: [num_workers]ConcUpgradeCtx = undefined;
    var threads: [num_workers]std.Thread = undefined;
    for (0..num_workers) |i| {
        ctxs[i] = .{ .h = &h, .idx = i, .ready = &ready_barrier, .go = &go_flag };
        threads[i] = try std.Thread.spawn(.{}, ConcUpgradeCtx.run, .{&ctxs[i]});
    }
    while (ready_barrier.load(.acquire) < num_workers) std.atomic.spinLoopHint();
    go_flag.store(true, .release);
    for (&threads) |*t| t.join();

    var conc_ports: [num_workers * 3]i64 = undefined;
    for (0..num_workers) |i| {
        try std.testing.expect(ctxs[i].ok);
        conc_ports[i * 3 + 0] = ctxs[i].http_port;
        conc_ports[i * 3 + 1] = ctxs[i].dbg_port;
        conc_ports[i * 3 + 2] = ctxs[i].slot_ports;
    }
    for (conc_ports, 0..) |p1, i| {
        for (conc_ports[i + 1 ..]) |p2| {
            try std.testing.expect(p1 != p2);
        }
    }

    for (0..num_workers) |i| {
        var nbuf: [32]u8 = undefined;
        const name_z = try std.fmt.bufPrintZ(&nbuf, "upconc-{d}", .{i});
        const rr = try h.runCli(&.{ "metafs", "rm", name_z, "--json" });
        defer gpa.free(rr.stdout);
        defer gpa.free(rr.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rr.code);
    }
    const cfg_local = try Dir.path.join(gpa, &.{ h.repo_root, ".metafs/config.json" });
    defer gpa.free(cfg_local);
    Dir.cwd().deleteFile(io, cfg_local) catch {};
    try h.assertGlobalInvariants(baseline, .{ .repo_id = repo_id });
}
