//! High-leverage synthesis E2E suite:
//! 1. Feature-interaction storm chain (dirty host x tracked build/ x seeds x bindings/shared x slots x git-shim x fork x mv relocate x gc).
//! 2. Real production failpoint crash recovery via `sys doctor --repair` (zero hand-crafted DB rows).
//! 3. Deterministic 35-step stateful model-based test against an in-memory reference oracle.

const std = @import("std");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const cli = @import("cli");
const commands = cli.commands;
const hmod = @import("harness.zig");
const Harness = hmod.Harness;
const HostGitSnapshot = hmod.HostGitSnapshot;
const parseJsonTree = hmod.parseJsonTree;
const countRefsUnder = hmod.countRefsUnder;
const runMetafsSubproc = hmod.runMetafsSubproc;
const snapshotFileBytesAndMtime = hmod.snapshotFileBytesAndMtime;
const Dir = std.Io.Dir;

test "E2E Synthesis 1: feature-interaction storm chain (dirty host x slots x fork x mv relocate x git-shim x gc) with per-step global invariants" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();
    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin);

    var h = try Harness.init(gpa);
    defer h.deinit();

    // Adversarial fixture: spaced filename, tracked build/keep.txt, ignored build/cache.o, symlink,
    // shared in-repo fixture, bindings + key:value slots (project pool + host port + template).
    try h.writeFile(h.repo_root, "my file.txt", "space-content\n");
    try h.writeFile(h.repo_root, "build/keep.txt", "tracked-build\n");
    try h.writeFile(h.repo_root, "build/cache.o", "ignored-cache\n");
    try h.writeFile(h.repo_root, "shared_fix/data.txt", "fixture\n");
    {
        const link_path = try Dir.path.join(gpa, &.{ h.repo_root, "link.txt" });
        defer gpa.free(link_path);
        try Dir.cwd().symLink(h.io, "src.txt", link_path, .{});
    }
    try h.writeFile(h.repo_root, ".metafs.json",
        \\{
        \\  "version": 1,
        \\  "paths": { "ephemeral_exclude": ["eph_cache/"] },
        \\  "bindings": {
        \\    "port_pool": { "base": 28000, "stride": 8 },
        \\    "ports": ["web"],
        \\    "dirs": ["data"],
        \\    "shared": { "fixtures": { "path": "shared_fix", "mode": "ro" } },
        \\    "env": { "FIX_DIR": "${shared.fixtures}", "DATA_DIR": "${dirs.data}", "WEB_PORT": "${ports.web}" }
        \\  },
        \\  "slots": {
        \\    "db": { "kind": "pool", "scope": "project", "values": ["pg-1", "pg-2"] },
        \\    "api_port": { "kind": "port", "scope": "host" },
        \\    "url": { "kind": "template", "value": "http://127.0.0.1:${slots.api_port}/${slots.db}" }
        \\  }
        \\}
    );
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "-f", "my file.txt", "build/keep.txt", "shared_fix/data.txt", "link.txt", ".metafs.json" }, false);
        defer r1.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r1.exit_code);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "storm fixture" }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }
    // Leave host dirty BEFORE baseline capture so dirty-host invariants hold throughout.
    try h.writeFile(h.repo_root, "src.txt", "host-dirty-storm\n");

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

    var baseline = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer baseline.deinit(gpa);
    const host_head = std.mem.trim(u8, baseline.head, " \t\r\n");

    // Step 1: create 7-char hex workspace `deadbee` on dirty host with slots + bindings.
    var dead_work: []u8 = undefined;
    var dead_port: i64 = 0;
    {
        const r = try h.runCli(&.{ "metafs", "create", "deadbee", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("dirty", d.get("host_dirty_state").?.string);
        dead_work = try gpa.dupe(u8, d.get("work_path").?.string);
        dead_port = d.get("bindings").?.object.get("ports").?.object.get("web").?.object.get("value").?.integer;
    }
    defer gpa.free(dead_work);
    try h.assertGlobalInvariants(baseline, .{ .repo_id = repo_id });

    // Step 2: exec with readonly git-shim, mutate src.txt, snap deadbee.
    {
        var er = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "deadbee", "--git-shim=readonly", "--", "sh", "-c", "git status --short && echo li > build/local_ignored.tmp && mkdir -p eph_cache && echo eph > eph_cache/artifact.tmp",
        });
        defer er.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), er.exit_code);
    }
    try h.writeFile(dead_work, "src.txt", "deadbee-v1\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "deadbee", "-m", "d1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.assertGlobalInvariants(baseline, .{ .repo_id = repo_id });

    // Dirty deadbee after d1 so Step 3 `create ws2 --from deadbee` triggers auto_snap_source (deadbee@ckpt-2).
    try h.writeFile(dead_work, "src.txt", "deadbee-dirty-v2\n");

    // Step 3: create ws2 --from deadbee (verifies hex name priority, dirty+public_base inheritance,
    // fresh non-colliding ports/slots, zero .metafs/ leak, tracked build/keep.txt & space file preserved).
    var ws2_id: []u8 = undefined;
    var ws2_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "ws2", "--from", "deadbee", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("workspace", d.get("origin_kind").?.string);
        try std.testing.expectEqualStrings("deadbee", d.get("origin_source_name").?.string);
        try std.testing.expectEqualStrings("dirty", d.get("host_dirty_state").?.string);
        try std.testing.expectEqualStrings(host_head, d.get("public_base_sha").?.string);
        ws2_id = try gpa.dupe(u8, d.get("node_id").?.string);
        ws2_work = try gpa.dupe(u8, d.get("work_path").?.string);
        const ws2_port = d.get("bindings").?.object.get("ports").?.object.get("web").?.object.get("value").?.integer;
        try std.testing.expect(ws2_port != dead_port);
    }
    defer gpa.free(ws2_id);
    defer gpa.free(ws2_work);
    try std.testing.expect(h.fileExists(ws2_work, "build/keep.txt"));
    try std.testing.expect(h.fileExists(ws2_work, "build/local_ignored.tmp"));
    try std.testing.expect(h.fileExists(ws2_work, "my file.txt"));
    try std.testing.expect(h.fileExists(ws2_work, "link.txt"));
    try std.testing.expect(!h.fileExists(ws2_work, "eph_cache/artifact.tmp"));
    try h.assertGlobalInvariants(baseline, .{ .repo_id = repo_id });

    // Step 4: create two post-fork snapshots (genuinely external to ws2), pin both, rm deadbee, host git gc --prune=now.
    try h.writeFile(dead_work, "src.txt", "deadbee-ext-1\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "deadbee", "-m", "d3", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "pin", "deadbee@ckpt-3", "keep-snap", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.writeFile(dead_work, "src.txt", "deadbee-ext-2\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "deadbee", "-m", "d4", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "pin", "deadbee@ckpt-4", "keep-snap-2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "deadbee", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var gcr = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer gcr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gcr.exit_code);
    }
    try h.assertGlobalInvariants(baseline, .{ .repo_id = repo_id });

    // Step 5: relocate repository via `mv` with live ws2 + pin:keep-snap + bindings/shared + slots.
    const orig_repo_root = h.repo_root;
    const moved_repo = try Dir.path.join(gpa, &.{ Dir.path.dirname(orig_repo_root).?, "storm-moved" });
    defer gpa.free(moved_repo);
    try Dir.renameAbsolute(orig_repo_root, moved_repo, h.io);
    h.repo_root = moved_repo;
    defer h.repo_root = orig_repo_root;

    const moved_store = try Dir.path.join(gpa, &.{ moved_repo, ".metafs" });
    defer gpa.free(moved_store);
    const ws2_bf = blk: {
        const r = try h.runCli(&.{ "metafs", "show", "ws2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const b = j.value.object.get("data").?.object.get("bindings").?.object;
        try std.testing.expect(std.mem.startsWith(u8, b.get("runtime_dir").?.string, moved_store));
        break :blk try gpa.dupe(u8, b.get("bindings_file").?.string);
    };
    defer gpa.free(ws2_bf);

    // Step 6: post-move readonly git-shim verifies index immutability AND refreshed bindings.json (incl. shared!).
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    {
        var db = try store.Db.openFileReadOnly(db_z);
        defer db.close();
        var ws2_rec = (try h.getHydratedWs(gpa, &db, ws2_id)).?;
        defer ws2_rec.deinit(gpa);
        const idx_before = try snapshotFileBytesAndMtime(gpa, h.io, ws2_rec.index_path);
        defer gpa.free(idx_before.bytes);
        var er = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "ws2", "--git-shim=readonly", "--", "git", "diff", "--stat" });
        defer er.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), er.exit_code);
        const idx_after = try snapshotFileBytesAndMtime(gpa, h.io, ws2_rec.index_path);
        defer gpa.free(idx_after.bytes);
        try std.testing.expectEqualSlices(u8, idx_before.bytes, idx_after.bytes);
        try std.testing.expectEqual(idx_before.mtime_ns, idx_after.mtime_ns);
    }
    const bf_bytes = try Dir.cwd().readFileAlloc(h.io, ws2_bf, gpa, .limited(64 * 1024));
    defer gpa.free(bf_bytes);
    try std.testing.expect(std.mem.indexOf(u8, bf_bytes, moved_store) != null);
    try std.testing.expect(std.mem.indexOf(u8, bf_bytes, orig_repo_root) == null);
    try h.assertGlobalInvariants(baseline, .{ .repo_id = repo_id });

    // Step 7: back-to-back external restores (direct cursor pin -> cursor-next A->B promote), export --onto head, unpin both, rm ws2 -> 0 refs, 0 allocations, strict fsck!
    {
        const r = try h.runCli(&.{ "metafs", "restore", "ws2", "pin:keep-snap", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "ws2", "pin:keep-snap-2", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "export", "ws2", "--branch", "metafs/storm-out", "--onto", "head", "-m", "storm", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    for ([_][:0]const u8{ "keep-snap", "keep-snap-2" }) |pn| {
        const r = try h.runCli(&.{ "metafs", "unpin", pn, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "ws2", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(git_dir);
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, git_dir, "refs/metafs", &h.env_map));
    {
        var db = try store.Db.openFileReadOnly(db_z);
        defer db.close();
        try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM project_slot_allocations;"));
    }
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    {
        var rdb = try store.Db.openFileReadOnly(rdb_z);
        defer rdb.close();
        try std.testing.expectEqual(@as(i64, 0), try rdb.queryInt("SELECT COUNT(*) FROM host_resource_allocations;"));
    }
    try h.assertGlobalInvariants(baseline, .{ .repo_id = repo_id, .run_fsck = true });
    try core.rv.expectAllHitSince(rv_before, &.{
        .create_from_host,
        .create_from_ws_auto_snap,
        .snap_linear_advance,
        .restore_external_direct_cursor,
        .restore_external_cursor_next_promote,
        .pin_create_or_overwrite,
        .unpin_delete,
        .export_workspace,
        .bindings_relocate_mv,
        .rm_complete_o1,
    });
}

test "E2E Synthesis 2: real production failpoint crash recovery via sys doctor --repair (create, snap, restore cursor-next, rm)" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();
    defer commands.test_failpoint = .none;

    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".metafs.json",
        \\{
        \\  "version": 1,
        \\  "bindings": { "port_pool": { "base": 29000, "stride": 8 }, "ports": ["app"] },
        \\  "slots": { "db": { "kind": "pool", "scope": "project", "values": ["db-a", "db-b", "db-c"] }, "dbg": { "kind": "port", "scope": "host" } }
        \\}
    );
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", ".metafs.json" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "failpoint cfg" }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    var rdb = try store.Db.openFile(rdb_z);
    defer rdb.close();
    try rdb.initHostResourcesSchema();

    // 1. Real `create` aborted after `base_frozen` -> doctor marks corrupted, deletes base ref, frees both DBs.
    commands.test_failpoint = .create_after_base_frozen;
    {
        const r = try h.runCli(&.{ "metafs", "create", "fp-c", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expect(r.code != .ok);
    }
    try db.exec("UPDATE op_journal SET pid = 999999999 WHERE status = 'pending';");
    {
        var fp_c = (try store.getWorkspaceByName(gpa, &db, repo_rec.repo_id, "fp-c")).?;
        defer fp_c.deinit(gpa);
        try std.testing.expectEqual(core.NodeState.creating, fp_c.state);
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("healthy").?.bool);
        var fp_c_after = (try h.getHydratedWs(gpa, &db, fp_c.node_id)).?;
        defer fp_c_after.deinit(gpa);
        try std.testing.expectEqual(core.NodeState.corrupted, fp_c_after.state);
        const base_ref = try git.formatBaseRef(gpa, fp_c.node_id);
        defer gpa.free(base_ref);
        try std.testing.expect((try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, base_ref, &h.env_map)) == null);
    }
    try std.testing.expectEqual(@as(i64, 0), try rdb.queryInt("SELECT COUNT(*) FROM host_resource_allocations;"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM project_slot_allocations;"));
    {
        const r = try h.runCli(&.{ "metafs", "rm", "fp-c", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // 2. Real `snap` aborted after `ref_written` -> doctor adopts ckpt-1 into snapshot_cache matching head ref.
    var fps_id: []u8 = undefined;
    var fps_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "fp-s", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        fps_id = try gpa.dupe(u8, d.get("node_id").?.string);
        fps_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(fps_id);
    defer gpa.free(fps_work);
    try h.writeFile(fps_work, "src.txt", "fp-snap-1\n");
    commands.test_failpoint = .snap_after_ref_written;
    {
        const r = try h.runCli(&.{ "metafs", "snap", "fp-s", "-m", "fp-s1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expect(r.code != .ok);
    }
    try db.exec("UPDATE op_journal SET pid = 999999999 WHERE status = 'pending';");
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("healthy").?.bool);
    }
    const fps_head_ref = try git.formatHeadRef(gpa, fps_id);
    defer gpa.free(fps_head_ref);
    const fps_head_sha = (try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, fps_head_ref, &h.env_map)).?;
    {
        var adopted = (try store.getSnapshotCacheBySeq(gpa, &db, fps_id, 1)).?;
        defer adopted.deinit(gpa);
        try std.testing.expectEqualStrings(&fps_head_sha, adopted.git_commit_sha);
    }

    // 3. Real external `restore` A->B aborted after `cursor_next_pinned` -> doctor reclaims cursor-next, keeps cursor->A surviving gc.
    var ext_a_sha: [40]u8 = undefined;
    var ext_b_sha: [40]u8 = undefined;
    for ([_]struct { ws: [:0]const u8, pin: [:0]const u8, txt: []const u8 }{
        .{ .ws = "ext-a", .pin = "fp-ext-a", .txt = "EXT_A\n" },
        .{ .ws = "ext-b", .pin = "fp-ext-b", .txt = "EXT_B\n" },
    }) |spec| {
        const cr = try h.runCli(&.{ "metafs", "create", spec.ws, "--json" });
        defer gpa.free(cr.stdout);
        defer gpa.free(cr.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, cr.code);
        var cj = try parseJsonTree(gpa, cr.stdout);
        defer cj.deinit();
        try h.writeFile(cj.value.object.get("data").?.object.get("work_path").?.string, "src.txt", spec.txt);
        const sr = try h.runCli(&.{ "metafs", "snap", spec.ws, "-m", spec.pin, "--json" });
        defer gpa.free(sr.stdout);
        defer gpa.free(sr.stderr);
        var sj = try parseJsonTree(gpa, sr.stdout);
        defer sj.deinit();
        if (std.mem.eql(u8, spec.ws, "ext-a")) {
            ext_a_sha = git.parseShaHex(sj.value.object.get("data").?.object.get("git_commit_sha").?.string).?;
        } else {
            ext_b_sha = git.parseShaHex(sj.value.object.get("data").?.object.get("git_commit_sha").?.string).?;
        }
        const sel = try std.fmt.allocPrintSentinel(gpa, "{s}@ckpt-1", .{spec.ws}, 0);
        defer gpa.free(sel);
        const pr = try h.runCli(&.{ "metafs", "pin", sel, spec.pin, "--json" });
        defer gpa.free(pr.stdout);
        defer gpa.free(pr.stderr);
        const rr = try h.runCli(&.{ "metafs", "rm", spec.ws, "--discard-unexported", "--json" });
        defer gpa.free(rr.stdout);
        defer gpa.free(rr.stderr);
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "fp-s", "pin:fp-ext-a", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    commands.test_failpoint = .restore_after_cursor_next_pinned;
    {
        const r = try h.runCli(&.{ "metafs", "restore", "fp-s", "pin:fp-ext-b", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expect(r.code != .ok);
    }
    try db.exec("UPDATE op_journal SET pid = 999999999 WHERE status = 'pending';");
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("healthy").?.bool);
        try std.testing.expect(j.value.object.get("data").?.object.get("cursor_next_reclaimed").?.integer >= 1);
    }
    // Only unpin fp-ext-a in #3 so fp-ext-b stays live for #3b's post-Step-3 crash recovery.
    {
        const r = try h.runCli(&.{ "metafs", "unpin", "fp-ext-a", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var gcr = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer gcr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gcr.exit_code);
    }
    const fps_cur = try git.formatCursorRef(gpa, fps_id);
    defer gpa.free(fps_cur);
    const fps_cn = try git.formatCursorNextRef(gpa, fps_id);
    defer gpa.free(fps_cn);
    try std.testing.expectEqualStrings(&ext_a_sha, &(try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, fps_cur, &h.env_map)).?);
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, fps_cn, &h.env_map)) == null);
    var cat_a = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "cat-file", "-e", &ext_a_sha }, true, &h.env_map);
    defer cat_a.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), cat_a.exit_code);

    // 3b. Real external `restore` A->B aborted after `cursor_committed` -> doctor promotes cursor A->B and deletes cursor-next!
    commands.test_failpoint = .restore_after_cursor_committed;
    {
        const r = try h.runCli(&.{ "metafs", "restore", "fp-s", "pin:fp-ext-b", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expect(r.code != .ok);
    }
    try db.exec("UPDATE op_journal SET pid = 999999999 WHERE status = 'pending';");
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("healthy").?.bool);
        try std.testing.expect(j.value.object.get("data").?.object.get("cursor_next_promoted").?.integer >= 1);
    }
    {
        const r = try h.runCli(&.{ "metafs", "unpin", "fp-ext-b", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var gcr = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer gcr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gcr.exit_code);
    }
    try std.testing.expectEqualStrings(&ext_b_sha, &(try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, fps_cur, &h.env_map)).?);
    try std.testing.expect((try git.readRefIfExists(gpa, h.io, repo_rec.git_dir_path, fps_cn, &h.env_map)) == null);
    {
        var cat_b = try git.runBareGit(gpa, h.io, repo_rec.git_dir_path, &.{ "cat-file", "-e", &ext_b_sha }, true, &h.env_map);
        defer cat_b.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), cat_b.exit_code);
    }

    // 4. Real `rm` aborted after committing `deleting` -> doctor finishes deletion to absent + deleted_workspaces + 0 refs + 0 allocs!
    commands.test_failpoint = .rm_after_deleting_committed;
    {
        const r = try h.runCli(&.{ "metafs", "rm", "fp-s", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expect(r.code != .ok);
    }
    try db.exec("UPDATE op_journal SET pid = 999999999 WHERE status = 'pending';");
    {
        const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("healthy").?.bool);
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("deleting_nodes_finished").?.integer);
    }
    try std.testing.expect((try h.getHydratedWs(gpa, &db, fps_id)) == null);
    const del_sql = try std.fmt.allocPrintSentinel(gpa, "SELECT COUNT(*) FROM deleted_workspaces WHERE node_id = '{s}';", .{fps_id}, 0);
    defer gpa.free(del_sql);
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(del_sql));
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, repo_rec.git_dir_path, "refs/metafs", &h.env_map));
    try std.testing.expectEqual(@as(i64, 0), try rdb.queryInt("SELECT COUNT(*) FROM host_resource_allocations;"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM project_slot_allocations;"));
    // 5. Deterministic clone-window drift (`create_host_clone_window_drift`) covers `--require-clean` BORN_DIRTY rejection and `born_dirty: true` creation.
    commands.test_failpoint = .create_host_clone_window_drift;
    {
        const r = try h.runCli(&.{ "metafs", "create", "bd-rej", "--require-clean", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "BORN_DIRTY") != null);
    }
    try std.testing.expectEqual(@as(i64, 0), try rdb.queryInt("SELECT COUNT(*) FROM host_resource_allocations;"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM project_slot_allocations;"));
    commands.test_failpoint = .create_host_clone_window_drift;
    {
        const r = try h.runCli(&.{ "metafs", "create", "bd-ok", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("born_dirty").?.bool);
        var saw_bd = false;
        for (j.value.object.get("effects").?.object.get("degradations").?.array.items) |deg| {
            if (std.mem.eql(u8, deg.object.get("code").?.string, "BORN_DIRTY")) saw_bd = true;
        }
        try std.testing.expect(saw_bd);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "bd-ok", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, repo_rec.git_dir_path, "refs/metafs", &h.env_map));
    try std.testing.expectEqual(@as(i64, 0), try rdb.queryInt("SELECT COUNT(*) FROM host_resource_allocations;"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM project_slot_allocations;"));
    try core.rv.expectAllHitSince(rv_before, &.{
        .create_born_dirty,
        .doctor_repair_create_release_host,
        .doctor_repair_snap_adopt,
        .doctor_repair_restore_reclaim_cursor_next,
        .doctor_repair_restore_promote_cursor_next,
        .doctor_repair_rm_finish_deleting,
    });
}

test "E2E Synthesis 3: deterministic 40-step stateful model-based test against in-memory reference oracle" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();
    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, "my file.txt", "space-ok\n");
    try h.writeFile(h.repo_root, "build/keep.txt", "tracked-ok\n");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "-f", "my file.txt", "build/keep.txt" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "model fixture" }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }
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

    var baseline = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer baseline.deinit(gpa);

    const ModelSnap = struct {
        seq: i64,
        content: []u8,
    };
    const ModelWs = struct {
        name: [:0]u8,
        node_id: []u8,
        work_path: []u8,
        src_content: []u8,
        last_snapped_content: []u8,
        snaps: std.ArrayList(ModelSnap),

        fn deinit(self: *@This(), a: std.mem.Allocator) void {
            a.free(self.name);
            a.free(self.node_id);
            a.free(self.work_path);
            a.free(self.src_content);
            a.free(self.last_snapped_content);
            for (self.snaps.items) |s| a.free(s.content);
            self.snaps.deinit(a);
        }
    };
    const ModelPin = struct {
        name: [:0]u8,
        src_content: []u8,
        fn deinit(self: *@This(), a: std.mem.Allocator) void {
            a.free(self.name);
            a.free(self.src_content);
        }
    };

    var workspaces: std.ArrayList(ModelWs) = .empty;
    defer {
        for (workspaces.items) |*w| w.deinit(gpa);
        workspaces.deinit(gpa);
    }
    var pins: std.ArrayList(ModelPin) = .empty;
    defer {
        for (pins.items) |*p| p.deinit(gpa);
        pins.deinit(gpa);
    }

    var prng = std.Random.DefaultPrng.init(0x5EED_1234_C0DE_2026);
    const rng = prng.random();
    var ws_counter: usize = 0;
    var pin_counter: usize = 0;

    var step: usize = 0;
    while (step < 40) : (step += 1) {
        var mutated_metafs = true;
        const choice = rng.intRangeLessThan(usize, 0, 100);
        if (workspaces.items.len == 0 or (choice < 20 and workspaces.items.len < 4)) {
            // Create from host, live ws, or pin (with coverage-guided steering for unhit modes).
            ws_counter += 1;
            const name = try std.fmt.allocPrintSentinel(gpa, "mws-{d}", .{ws_counter}, 0);
            errdefer gpa.free(name);

            const need_pin = pins.items.len > 0 and
                core.rv.count(.create_from_pin_or_snap) == rv_before[@intFromEnum(core.rv.Probe.create_from_pin_or_snap)];
            var dirty_src_idx: ?usize = null;
            if (core.rv.count(.create_from_ws_auto_snap) == rv_before[@intFromEnum(core.rv.Probe.create_from_ws_auto_snap)]) {
                for (workspaces.items, 0..) |w, wi| {
                    if (!std.mem.eql(u8, w.src_content, w.last_snapped_content)) {
                        dirty_src_idx = wi;
                        break;
                    }
                }
            }
            const from_mode: usize = if (need_pin)
                2
            else if (dirty_src_idx != null)
                1
            else if (workspaces.items.len > 0 and pins.items.len > 0)
                rng.intRangeLessThan(usize, 0, 3)
            else if (workspaces.items.len > 0)
                rng.intRangeLessThan(usize, 0, 2)
            else if (pins.items.len > 0)
                @as(usize, if (rng.boolean()) 2 else 0)
            else
                0;

            var src_content_owned: []u8 = undefined;
            var res: Harness.CliResult = undefined;
            if (from_mode == 0) {
                src_content_owned = try gpa.dupe(u8, "v0\n");
                res = try h.runCli(&.{ "metafs", "create", name, "--json" });
            } else if (from_mode == 1) {
                const sidx = dirty_src_idx orelse rng.intRangeLessThan(usize, 0, workspaces.items.len);
                const src_ws = &workspaces.items[sidx];
                src_content_owned = try gpa.dupe(u8, src_ws.src_content);
                const from_z = try gpa.dupeZ(u8, src_ws.name);
                defer gpa.free(from_z);
                const prev_dirty = !std.mem.eql(u8, src_ws.src_content, src_ws.last_snapped_content);
                res = try h.runCli(&.{ "metafs", "create", name, "--from", from_z, "--json" });
                if (res.code == .ok and prev_dirty) {
                    var j = try parseJsonTree(gpa, res.stdout);
                    defer j.deinit();
                    const snaps_arr = j.value.object.get("effects").?.object.get("snapshots_created").?.array.items;
                    for (snaps_arr) |sc| {
                        if (std.mem.eql(u8, sc.object.get("reason").?.string, "auto_snap_source")) {
                            const seq_i = sc.object.get("seq").?.integer;
                            try src_ws.snaps.append(gpa, .{ .seq = seq_i, .content = try gpa.dupe(u8, src_ws.src_content) });
                            gpa.free(src_ws.last_snapped_content);
                            src_ws.last_snapped_content = try gpa.dupe(u8, src_ws.src_content);
                        }
                    }
                }
            } else {
                const pidx = rng.intRangeLessThan(usize, 0, pins.items.len);
                const pin = pins.items[pidx];
                src_content_owned = try gpa.dupe(u8, pin.src_content);
                const from_z = try std.fmt.allocPrintSentinel(gpa, "pin:{s}", .{pin.name}, 0);
                defer gpa.free(from_z);
                const seed_arg: [:0]const u8 = if (rng.boolean()) "host" else "none";
                res = try h.runCli(&.{ "metafs", "create", name, "--from", from_z, "--seeds", seed_arg, "--json" });
            }
            defer gpa.free(res.stdout);
            defer gpa.free(res.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, res.code);
            var j = try parseJsonTree(gpa, res.stdout);
            defer j.deinit();
            const d = j.value.object.get("data").?.object;
            var snaps: std.ArrayList(ModelSnap) = .empty;
            errdefer {
                for (snaps.items) |s| gpa.free(s.content);
                snaps.deinit(gpa);
            }
            try snaps.append(gpa, .{ .seq = 0, .content = try gpa.dupe(u8, src_content_owned) });
            try workspaces.append(gpa, .{
                .name = name,
                .node_id = try gpa.dupe(u8, d.get("node_id").?.string),
                .work_path = try gpa.dupe(u8, d.get("work_path").?.string),
                .src_content = src_content_owned,
                .last_snapped_content = try gpa.dupe(u8, src_content_owned),
                .snaps = snaps,
            });
        } else if (choice < 40) {
            mutated_metafs = false;
            // Edit src.txt (+ optional untracked scratch file).
            const idx = rng.intRangeLessThan(usize, 0, workspaces.items.len);
            const ws = &workspaces.items[idx];
            const next_txt = try std.fmt.allocPrint(gpa, "step-{d}-ws-{s}\n", .{ step, ws.name });
            try h.writeFile(ws.work_path, "src.txt", next_txt);
            gpa.free(ws.src_content);
            ws.src_content = next_txt;
            if (rng.boolean()) try h.writeFile(ws.work_path, "scratch.tmp", "tmp\n");
        } else if (choice < 56) {
            // Snap workspace.
            const idx = rng.intRangeLessThan(usize, 0, workspaces.items.len);
            const ws = &workspaces.items[idx];
            const nm_z = try gpa.dupeZ(u8, ws.name);
            defer gpa.free(nm_z);
            const msg_z = try std.fmt.allocPrintSentinel(gpa, "s-{d}", .{step}, 0);
            defer gpa.free(msg_z);
            const r = try h.runCli(&.{ "metafs", "snap", nm_z, "-m", msg_z, "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const d = j.value.object.get("data").?.object;
            if (!d.get("unchanged").?.bool) {
                const seq_i = d.get("seq").?.integer;
                try ws.snaps.append(gpa, .{ .seq = seq_i, .content = try gpa.dupe(u8, ws.src_content) });
                gpa.free(ws.last_snapped_content);
                ws.last_snapped_content = try gpa.dupe(u8, ws.src_content);
            }
        } else if (choice < 70) {
            // Restore workspace to own snap/base OR external pin (with --discard-changes or --snap-first).
            const idx = rng.intRangeLessThan(usize, 0, workspaces.items.len);
            const ws = &workspaces.items[idx];
            const nm_z = try gpa.dupeZ(u8, ws.name);
            defer gpa.free(nm_z);
            var target_z: [:0]u8 = undefined;
            var expected_content: []const u8 = undefined;
            if (pins.items.len > 0 and rng.boolean()) {
                const pidx = rng.intRangeLessThan(usize, 0, pins.items.len);
                target_z = try std.fmt.allocPrintSentinel(gpa, "pin:{s}", .{pins.items[pidx].name}, 0);
                expected_content = pins.items[pidx].src_content;
            } else {
                const sidx = rng.intRangeLessThan(usize, 0, ws.snaps.items.len);
                const ms = ws.snaps.items[sidx];
                if (ms.seq == 0) {
                    target_z = try std.fmt.allocPrintSentinel(gpa, "{s}@base", .{ws.name}, 0);
                } else {
                    target_z = try std.fmt.allocPrintSentinel(gpa, "{s}@ckpt-{d}", .{ ws.name, ms.seq }, 0);
                }
                expected_content = ms.content;
            }
            defer gpa.free(target_z);
            const use_snap_first = rng.boolean();
            const flag_z: [:0]const u8 = if (use_snap_first) "--snap-first" else "--discard-changes";
            const r = try h.runCli(&.{ "metafs", "restore", nm_z, target_z, flag_z, "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const d = j.value.object.get("data").?.object;
            if (use_snap_first) {
                if (d.get("pre_snap_seq")) |ps| {
                    if (ps == .integer and ps.integer > 0) {
                        try ws.snaps.append(gpa, .{ .seq = ps.integer, .content = try gpa.dupe(u8, ws.src_content) });
                    }
                }
            }
            const next_src = try gpa.dupe(u8, expected_content);
            const next_snap = try gpa.dupe(u8, expected_content);
            gpa.free(ws.src_content);
            gpa.free(ws.last_snapped_content);
            ws.src_content = next_src;
            ws.last_snapped_content = next_snap;
        } else if (choice < 80 and pins.items.len < 4) {
            // Pin a snapshot.
            const idx = rng.intRangeLessThan(usize, 0, workspaces.items.len);
            const ws = &workspaces.items[idx];
            const sidx = rng.intRangeLessThan(usize, 0, ws.snaps.items.len);
            const ms = ws.snaps.items[sidx];
            const sel_z = if (ms.seq == 0)
                try std.fmt.allocPrintSentinel(gpa, "{s}@base", .{ws.name}, 0)
            else
                try std.fmt.allocPrintSentinel(gpa, "{s}@ckpt-{d}", .{ ws.name, ms.seq }, 0);
            defer gpa.free(sel_z);
            pin_counter += 1;
            const pname = try std.fmt.allocPrintSentinel(gpa, "mpin-{d}", .{pin_counter}, 0);
            errdefer gpa.free(pname);
            const r = try h.runCli(&.{ "metafs", "pin", sel_z, pname, "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            try pins.append(gpa, .{ .name = pname, .src_content = try gpa.dupe(u8, ms.content) });
        } else if (choice < 84 and pins.items.len > 0) {
            // Unpin.
            const pidx = rng.intRangeLessThan(usize, 0, pins.items.len);
            const pname_z = try gpa.dupeZ(u8, pins.items[pidx].name);
            defer gpa.free(pname_z);
            const r = try h.runCli(&.{ "metafs", "unpin", pname_z, "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var removed = pins.orderedRemove(pidx);
            removed.deinit(gpa);
        } else if (choice < 88) {
            // Export.
            const idx = rng.intRangeLessThan(usize, 0, workspaces.items.len);
            const ws = &workspaces.items[idx];
            const nm_z = try gpa.dupeZ(u8, ws.name);
            defer gpa.free(nm_z);
            const br_z = try std.fmt.allocPrintSentinel(gpa, "metafs/model-{d}", .{step}, 0);
            defer gpa.free(br_z);
            const r = try h.runCli(&.{ "metafs", "export", nm_z, "--branch", br_z, "-m", "model-exp", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        } else if (choice < 96 and workspaces.items.len > 1) {
            // Remove a workspace.
            const idx = rng.intRangeLessThan(usize, 0, workspaces.items.len);
            const nm_z = try gpa.dupeZ(u8, workspaces.items[idx].name);
            defer gpa.free(nm_z);
            const r = try h.runCli(&.{ "metafs", "rm", nm_z, "--discard-unexported", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var removed = workspaces.orderedRemove(idx);
            removed.deinit(gpa);
        } else if (choice < 98) {
            // Host git gc --prune=now.
            var gcr = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
            defer gcr.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), gcr.exit_code);
        } else {
            // sys doctor --repair.
            const r = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expect(j.value.object.get("data").?.object.get("healthy").?.bool);
        }

        // Per-step oracle verification: file checks every step; ls + global invariants on MetaFS-mutating steps.
        if (mutated_metafs) {
            const r = try h.runCli(&.{ "metafs", "ls", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expectEqual(workspaces.items.len, j.value.object.get("data").?.object.get("workspaces").?.array.items.len);
        }
        for (workspaces.items) |ws| {
            const got = try h.readFile(ws.work_path, "src.txt");
            defer gpa.free(got);
            try std.testing.expectEqualStrings(ws.src_content, got);
            try std.testing.expect(h.fileExists(ws.work_path, "my file.txt"));
            try std.testing.expect(h.fileExists(ws.work_path, "build/keep.txt"));
        }
        if (mutated_metafs) {
            try h.assertGlobalInvariants(baseline, .{ .expect_zero_leases = true, .run_fsck = (step % 15 == 0), .repo_id = repo_id });
        }
    }

    // Teardown: remove all remaining workspaces & unpin all pins -> 0 refs/metafs/* & strict fsck == 0.
    while (workspaces.items.len > 0) {
        var ws = workspaces.pop().?;
        defer ws.deinit(gpa);
        const nm_z = try gpa.dupeZ(u8, ws.name);
        defer gpa.free(nm_z);
        const r = try h.runCli(&.{ "metafs", "rm", nm_z, "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    while (pins.items.len > 0) {
        var p = pins.pop().?;
        defer p.deinit(gpa);
        const pn_z = try gpa.dupeZ(u8, p.name);
        defer gpa.free(pn_z);
        const r = try h.runCli(&.{ "metafs", "unpin", pn_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(git_dir);
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, git_dir, "refs/metafs", &h.env_map));
    {
        var fsck = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "fsck", "--strict", "--full" }, true);
        defer fsck.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), fsck.exit_code);
    }
    try h.assertGlobalInvariants(baseline, .{ .expect_zero_leases = true, .run_fsck = true, .repo_id = repo_id });
    try core.rv.expectAllHitSince(rv_before, &.{
        .create_from_host,
        .create_from_ws_auto_snap,
        .create_from_pin_or_snap,
        .snap_linear_advance,
        .restore_internal,
        .pin_create_or_overwrite,
        .unpin_delete,
        .export_workspace,
        .rm_complete_o1,
    });
}

test "E2E Synthesis 4: two-repo MetaFSResourceLedger ground-truth delta trace (all 12 TLA+ actions)" {
    const gpa = std.testing.allocator;
    defer commands.test_failpoint = .none;
    defer store.ledger_trace.test_trace_path = null;

    var h1 = try Harness.init(gpa);
    defer h1.deinit();
    var h2 = try Harness.init(gpa);
    defer h2.deinit();
    try h2.env_map.put("METAFS_HOME", h1.metafs_home);
    try h2.env_map.put("HOME", h1.metafs_home);

    const local_trace_path = try Dir.path.join(gpa, &.{ h1.metafs_home, "ledger_trace_local.jsonl" });
    defer gpa.free(local_trace_path);
    const trace_path: []const u8 = if (std.c.getenv("METAFS_LEDGER_TRACE")) |env_p| blk: {
        const s = std.mem.span(env_p);
        break :blk if (s.len > 0) s else local_trace_path;
    } else blk: {
        store.ledger_trace.test_trace_path = local_trace_path;
        break :blk local_trace_path;
    };

    const cfg_json =
        \\{
        \\  "version": 1,
        \\  "bindings": { "port_pool": { "base": 29400, "stride": 8 }, "ports": ["api"] },
        \\  "slots": { "db": { "kind": "pool", "scope": "project", "values": ["db-1", "db-2"] } }
        \\}
    ;
    for ([_]*Harness{ &h1, &h2 }) |hh| {
        try hh.writeFile(hh.repo_root, ".metafs.json", cfg_json);
        var r1 = try git.runGitInCwd(gpa, hh.io, hh.repo_root, &.{ "add", ".metafs.json" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, hh.io, hh.repo_root, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "ledger trace cfg" }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
        const ri = try hh.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(ri.stdout);
        defer gpa.free(ri.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, ri.code);
    }

    const db1_plain = try h1.projectDbPath(gpa);
    defer gpa.free(db1_plain);
    const db1_z = try gpa.dupeZ(u8, db1_plain);
    defer gpa.free(db1_z);
    var db1 = try store.Db.openFile(db1_z);
    defer db1.close();

    const db2_plain = try h2.projectDbPath(gpa);
    defer gpa.free(db2_plain);
    const db2_z = try gpa.dupeZ(u8, db2_plain);
    defer gpa.free(db2_z);
    var db2 = try store.Db.openFile(db2_z);
    defer db2.close();

    const rdb_plain = try h1.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    var rdb = try store.Db.openFile(rdb_z);
    defer rdb.close();

    const h1_locks = try h1.projectLocksDir(gpa);
    defer gpa.free(h1_locks);
    const res_locks = try h1.resourcesLocksDir(gpa);
    defer gpa.free(res_locks);

    // 1. h1 create w1 (CreateStep1_Begin, CreateStep2_ClaimHost, CreateStep3_Ready)
    var w1_id: []u8 = undefined;
    var w1_port: i64 = 0;
    {
        const r = try h1.runCli(&.{ "metafs", "create", "w1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        w1_id = try gpa.dupe(u8, d.get("node_id").?.string);
        w1_port = d.get("bindings").?.object.get("ports").?.object.get("api").?.object.get("value").?.integer;
    }
    defer gpa.free(w1_id);
    var w1_rec = (try h1.getHydratedWs(gpa, &db1, w1_id)).?;
    defer w1_rec.deinit(gpa);
    const w1_tok = w1_rec.host_alloc_token.?;

    // 2. h2 create w2 (distinct host port)
    var w2_port: i64 = 0;
    {
        const r = try h2.runCli(&.{ "metafs", "create", "w2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        w2_port = d.get("bindings").?.object.get("ports").?.object.get("api").?.object.get("value").?.integer;
    }
    try std.testing.expect(w1_port != w2_port);

    // 3. h1 ExecAcquireLease + ExecReleaseLease
    const slot = try store.acquireBuildSlot(gpa, h1.io, &rdb, res_locks, .{
        .owner_token = w1_tok,
        .repo_db = &db1,
        .repo_node_id = w1_id,
        .repo_locks_dir = h1_locks,
        .requested_jobs = 1,
        .timeout_ms = 500,
        .global_max_jobs_override = 2,
        .validate_node_ready = true,
    });
    try store.releaseBuildSlot(h1.io, &rdb, res_locks, slot.slot_id);

    // 4. h1 rm w1 (RmStep1_Begin, RmStep2_ReleaseHost, RmStep3_Commit)
    {
        const r = try h1.runCli(&.{ "metafs", "rm", "w1", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // 5. h2 rm w2 crashes after deleting -> CrashPendingRm + DoctorRepairRm
    commands.test_failpoint = .rm_after_deleting_committed;
    {
        const r = try h2.runCli(&.{ "metafs", "rm", "w2", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expect(r.code != .ok);
    }
    try db2.exec("UPDATE op_journal SET pid = 999999999 WHERE status = 'pending';");
    {
        const r = try h2.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("healthy").?.bool);
    }

    // 6. h1 create w3 crashes after base_frozen -> CrashPendingCreate + DoctorRepairCreate
    commands.test_failpoint = .create_after_base_frozen;
    {
        const r = try h1.runCli(&.{ "metafs", "create", "w3", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expect(r.code != .ok);
    }
    try db1.exec("UPDATE op_journal SET pid = 999999999 WHERE status = 'pending';");
    {
        const r = try h1.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("healthy").?.bool);
    }

    // 7. Cleanup corrupted w3 (emits zero ledger events) and verify all tables clean.
    {
        const r = try h1.runCli(&.{ "metafs", "rm", "w3", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expectEqual(@as(i64, 0), try rdb.queryInt("SELECT COUNT(*) FROM host_resource_allocations;"));
    try std.testing.expectEqual(@as(i64, 0), try rdb.queryInt("SELECT COUNT(*) FROM build_slot_leases;"));
    try std.testing.expectEqual(@as(i64, 0), try db1.queryInt("SELECT COUNT(*) FROM project_slot_allocations;"));
    try std.testing.expectEqual(@as(i64, 0), try db2.queryInt("SELECT COUNT(*) FROM project_slot_allocations;"));

    const trace_bytes = try Dir.cwd().readFileAlloc(h1.io, trace_path, gpa, .limited(256 * 1024));
    defer gpa.free(trace_bytes);
    var repo1_rec = (try h1.getHydratedRepo(gpa, &db1)).?;
    defer repo1_rec.deinit(gpa);
    var repo2_rec = (try h2.getHydratedRepo(gpa, &db2)).?;
    defer repo2_rec.deinit(gpa);

    const expected_events = [_][]const u8{
        "\"event\":\"CreateStep1_Begin\"",
        "\"event\":\"CreateStep2_ClaimHost\"",
        "\"event\":\"CreateStep3_Ready\"",
        "\"event\":\"ExecAcquireLease\"",
        "\"event\":\"ExecReleaseLease\"",
        "\"event\":\"RmStep1_Begin\"",
        "\"event\":\"RmStep2_ReleaseHost\"",
        "\"event\":\"RmStep3_Commit\"",
        "\"event\":\"CrashPendingCreate\"",
        "\"event\":\"CrashPendingRm\"",
        "\"event\":\"DoctorRepairCreate\"",
        "\"event\":\"DoctorRepairRm\"",
    };
    for (expected_events) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, trace_bytes, needle) != null);
    }
    // Privacy invariant: lease-only trace lines must never carry repo_id or node_id.
    var line_it = std.mem.tokenizeScalar(u8, trace_bytes, '\n');
    while (line_it.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"ExecAcquireLease\"") != null or
            std.mem.indexOf(u8, line, "\"ExecReleaseLease\"") != null)
        {
            try std.testing.expect(std.mem.indexOf(u8, line, "repo_id") == null);
            try std.testing.expect(std.mem.indexOf(u8, line, "node_id") == null);
            try std.testing.expect(std.mem.indexOf(u8, line, repo1_rec.repo_id) == null);
            try std.testing.expect(std.mem.indexOf(u8, line, repo2_rec.repo_id) == null);
        }
    }
}
