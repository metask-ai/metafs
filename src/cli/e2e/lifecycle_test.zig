//! Consolidated E2E lifecycle, lineage, pin/seeds, four-facet staging/restore, and ref-convergence tests.
//! Consolidates legacy E2E 1, 2, 5 (op_journal), 7, 11, 13, 14, 19, 23, 30 (branch/<seq>), 42, 43, 46, 54, 57, 58.

const std = @import("std");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const hmod = @import("harness.zig");
const Harness = hmod.Harness;
const parseJsonTree = hmod.parseJsonTree;
const assertV2OkEnvelope = hmod.assertV2OkEnvelope;
const assertEffectsObjectKeys = hmod.assertEffectsObjectKeys;
const expectCliErrorCode = hmod.expectCliErrorCode;
const countRefsUnder = hmod.countRefsUnder;
const snapshotFileBytesAndMtime = hmod.snapshotFileBytesAndMtime;
const Io = std.Io;
const Dir = Io.Dir;

test "E2E Lifecycle 1: core workflow, four-facet staging/restore, symlink/wildcard guards, and unexported rm guard" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();
    var h = try Harness.init(gpa);
    defer h.deinit();

    // Seed repo markers for tracked build/target authority, keep.txt (inode/mtime), and .claude exclusion.
    try h.writeFile(h.repo_root, "CMakeLists.txt", "cmake_minimum_required(VERSION 3.20)\n");
    try h.writeFile(h.repo_root, "Cargo.toml", "[package]\nname = \"demo\"\nversion = \"0.1.0\"\n");
    try h.writeFile(h.repo_root, "build.zig", "");
    try h.writeFile(h.repo_root, "build/eval.zig", "pub const ok = true;\n");
    try h.writeFile(h.repo_root, "keep.txt", "unchanged\n");
    try h.writeFile(h.repo_root, ".claude/local.json", "{}\n");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "add", "-f", "CMakeLists.txt", "Cargo.toml", "build.zig", "build/eval.zig", "keep.txt",
        }, false);
        defer r1.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r1.exit_code);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "lifecycle markers",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    // Outside directory sibling to repo_root for symlink escape checks.
    const base_parent = Dir.path.dirname(h.repo_root).?;
    const outside_dir = try Dir.path.join(gpa, &.{ base_parent, "outside_dir" });
    defer gpa.free(outside_dir);
    try h.writeFile(outside_dir, "future.o", "ext1\n");
    try h.writeFile(outside_dir, "cache/future2.o", "ext2\n");
    const ext_future1 = try Dir.path.join(gpa, &.{ outside_dir, "future.o" });
    defer gpa.free(ext_future1);
    const ext_future2 = try Dir.path.join(gpa, &.{ outside_dir, "cache/future2.o" });
    defer gpa.free(ext_future2);
    const future_ns: i128 = @as(i128, @intCast(Io.Clock.real.now(h.io).toNanoseconds())) + 3_600_000_000_000;
    for ([_][]const u8{ ext_future1, ext_future2 }) |p| {
        try Dir.cwd().setTimestamps(h.io, p, .{
            .access_timestamp = .unchanged,
            .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(future_ns)) },
        });
    }

    // sys init --exclude .claude (persisted, no warning about non-persistence) + idempotent re-init.
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--exclude", ".claude", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = try assertV2OkEnvelope(j.value, "sys init");
        const exc = data.get("default_excludes").?.array;
        try std.testing.expectEqual(@as(usize, 1), exc.items.len);
        try std.testing.expectEqualStrings(".claude", exc.items[0].string);
        const cap = data.get("cow_capability").?.string;
        const warnings = j.value.object.get("warnings").?.array.items;
        for (warnings) |w| {
            try std.testing.expect(std.mem.indexOf(u8, w.string, "--exclude") == null);
            try std.testing.expect(std.mem.indexOf(u8, w.string, "not persisted") == null);
            if (!std.mem.eql(u8, cap, "copy_fallback")) {
                try std.testing.expect(std.mem.startsWith(u8, w.string, "note: tools that ignore .git/info/exclude"));
            }
        }
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("already_initialized").?.bool);
    }

    try h.writeFile(h.repo_root, ".metafs/config.json", "{\"version\":2,\"exclude_dirs\":[\".zig-cache\",\"cmake-build-*\"],\"warm_dirs\":[{\"path\":\"target\",\"exclude\":[\"debug/incremental\"]}],\"paths\":{\"ephemeral_exclude\":[\"out/cache/\"]}}");

    // External config sets max_jobs_per_ws=1 and ephemeral_exclude out/cache/ (persisted in metadata_json).
    const ext_cfg = try Dir.path.join(gpa, &.{ h.metafs_home, "lc1.json" });
    defer gpa.free(ext_cfg);
    try Dir.cwd().writeFile(h.io, .{
        .sub_path = ext_cfg,
        .data = "{\"version\":2,\"exclude_dirs\":[\".zig-cache\",\"cmake-build-*\"],\"warm_dirs\":[{\"path\":\"target\",\"exclude\":[\"debug/incremental\"]}],\"build\":{\"max_jobs_per_ws\":1},\"paths\":{\"ephemeral_exclude\":[\"out/cache/\"]}}",
    });
    const ext_cfg_z = try gpa.dupeZ(u8, ext_cfg);
    defer gpa.free(ext_cfg_z);

    // Primary workspace uses 7-char lowercase hex name `deadbee` to continuously exercise hex-name-over-SHA priority (E2E 57).
    var ws_id: []u8 = undefined;
    var ws_path: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "deadbee", "--config", ext_cfg_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        ws_id = try gpa.dupe(u8, data.get("node_id").?.string);
        errdefer gpa.free(ws_id);
        ws_path = try gpa.dupe(u8, data.get("work_path").?.string);
        errdefer gpa.free(ws_path);
        try std.testing.expectEqual(@as(i64, 1), data.get("seed_files_count").?.integer);
        try std.testing.expectEqualStrings("clean", data.get("host_dirty_state").?.string);
    }
    defer gpa.free(ws_id);
    defer gpa.free(ws_path);

    // Isolation, tracked build/target survival, excluded .claude, Spotlight marker placement, duplicate name exit 3.
    try std.testing.expect(!h.fileExists(ws_path, ".git"));
    try std.testing.expect(!h.fileExists(ws_path, ".metadata_never_index"));
    try std.testing.expect(!h.fileExists(ws_path, ".metafs"));
    try std.testing.expect(h.fileExists(ws_path, ".env.local"));
    try std.testing.expect(h.fileExists(ws_path, "build/eval.zig"));
    try std.testing.expect(!h.fileExists(ws_path, ".claude"));
    if (@import("builtin").os.tag == .macos) {
        try std.testing.expect(h.fileExists(Dir.path.dirname(ws_path).?, ".metadata_never_index"));
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "deadbee", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
    }

    // Persisted metadata_json max_jobs_per_ws=1 honored by env & exec --dry-run.
    {
        const r = try h.runCli(&.{ "metafs", "env", "deadbee", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("build_jobs").?.integer);
    }
    {
        const r = try h.runCli(&.{ "metafs", "exec", "deadbee", "--no-slot", "--dry-run", "--json", "--", "true" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("build_jobs").?.integer);
    }

    // Explicit --exclude colliding with tracked path fails exit 2 INVALID_CONFIG.
    {
        const r = try h.runCli(&.{ "metafs", "create", "bad-excl", "--exclude", "build/eval.zig", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.usage_or_config, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const err_obj = j.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("INVALID_CONFIG", err_obj.get("code").?.string);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("message").?.string, "collides with tracked file") != null);
    }

    // Edit + show/status/diff/snap verifying hex workspace name resolves before SHA.
    try h.writeFile(ws_path, "src.txt", "v1\n");
    {
        const r = try h.runCli(&.{ "metafs", "show", "deadbee", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("workspace", j.value.object.get("data").?.object.get("target_kind").?.string);
        try std.testing.expectEqualStrings("deadbee", j.value.object.get("data").?.object.get("name").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "status", "deadbee", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("files_changed").?.integer);
    }
    {
        const r = try h.runCli(&.{ "metafs", "diff", "deadbee", "--stat", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("files_changed").?.integer);
    }
    {
        const r = try h.runCli(&.{ "metafs", "snap", "deadbee", "-m", "v1 edit", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 1), j.value.object.get("data").?.object.get("seq").?.integer);
        try std.testing.expect(!j.value.object.get("data").?.object.get("unchanged").?.bool);
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "deadbee", "deadbee@base", "--discard-changes", "--snap-first", "--json" }, .usage_or_config, "MUTUALLY_EXCLUSIVE_FLAGS");

    // Symlink escape defense + build cache copy (incl. target/debug/incremental strip) + non-inheritance (E2E 11, 19, 23).
    try h.writeFile(ws_path, ".zig-cache/dummy.o", "obj-bytes");
    try h.writeFile(ws_path, "target/debug/libkeep.rlib", "keep-me");
    try h.writeFile(ws_path, "target/debug/incremental/stale.bin", "drop-me");
    const link_abs = try Dir.path.join(gpa, &.{ ws_path, "out" });
    defer gpa.free(link_abs);
    try Dir.cwd().symLink(h.io, outside_dir, link_abs, .{ .is_directory = true });

    var cpy_id: []u8 = undefined;
    var cpy_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "from-hex", "--from", "deadbee", "--copy-build-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("workspace", d.get("origin_kind").?.string);
        try std.testing.expectEqualStrings("deadbee", d.get("origin_source_name").?.string);
        cpy_id = try gpa.dupe(u8, d.get("node_id").?.string);
        errdefer gpa.free(cpy_id);
        cpy_work = try gpa.dupe(u8, d.get("work_path").?.string);
        errdefer gpa.free(cpy_work);
        const copied = d.get("copied_build_dirs").?.array.items;
        try std.testing.expect(copied.len >= 2);
        for (copied) |item| {
            try std.testing.expect(!std.mem.eql(u8, item.string, "out/cache"));
            try std.testing.expect(!std.mem.eql(u8, item.string, "out/cache/"));
        }
    }
    defer gpa.free(cpy_id);
    defer gpa.free(cpy_work);
    try std.testing.expect(h.fileExists(cpy_work, ".zig-cache/dummy.o"));
    try std.testing.expect(h.fileExists(cpy_work, "target/debug/libkeep.rlib"));
    try std.testing.expect(!h.fileExists(cpy_work, "target/debug/incremental"));
    try std.testing.expect(h.fileExists(ws_path, "target/debug/incremental/stale.bin"));

    // Ordinary fork from `from-hex` does NOT inherit copied build cache.
    {
        const r = try h.runCli(&.{ "metafs", "fork", "from-hex", "no-inherit", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const wp = j.value.object.get("data").?.object.get("work_path").?.string;
        try std.testing.expect(!h.fileExists(wp, ".zig-cache/dummy.o"));
    }

    // Tracked dirty -> DIRTY_WORKTREE -> --snap-first; untracked dirty -> DIRTY_WORKTREE;
    // nested subdir symlink escape + cmake-build-* wildcard clamp + unchanged keep.txt inode/mtime + --clean-ignored + --clean-build.
    try h.writeFile(ws_path, "build/nested/placeholder.o", "ok\n");
    const nested_link = try Dir.path.join(gpa, &.{ ws_path, "build/nested/escape" });
    defer gpa.free(nested_link);
    try Dir.cwd().symLink(h.io, outside_dir, nested_link, .{ .is_directory = true });
    try h.writeFile(ws_path, "cmake-build-debug/future.o", "cmake-obj\n");
    const cmake_art = try Dir.path.join(gpa, &.{ ws_path, "cmake-build-debug/future.o" });
    defer gpa.free(cmake_art);
    try Dir.cwd().setTimestamps(h.io, cmake_art, .{
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(future_ns)) },
    });

    const keep_abs = try Dir.path.join(gpa, &.{ ws_path, "keep.txt" });
    defer gpa.free(keep_abs);
    const st_before = try Dir.cwd().statFile(h.io, keep_abs, .{ .follow_symlinks = false });

    try h.writeFile(ws_path, "src.txt", "v2-dirty\n");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "deadbee", "deadbee@ckpt-1", "--json" }, .state_conflict, "DIRTY_WORKTREE");
    {
        const r = try h.runCli(&.{ "metafs", "restore", "deadbee", "deadbee@ckpt-1", "--snap-first", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        const after_ns: i128 = @intCast(Io.Clock.real.now(h.io).toNanoseconds());
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expect(d.get("pre_snap_seq").?.integer >= 1);
        const bumped_ns: i128 = @intCast(d.get("bumped_mtime_ns").?.integer);
        const art_st = try Dir.cwd().statFile(h.io, cmake_art, .{ .follow_symlinks = false });
        const art_ns: i128 = @intCast(art_st.mtime.toNanoseconds());
        try std.testing.expect(art_ns <= after_ns and bumped_ns <= after_ns and bumped_ns > art_ns);
        var saw_clamp = false;
        for (j.value.object.get("warnings").?.array.items) |w| {
            if (std.mem.indexOf(u8, w.string, "clamped 1 future-dated ephemeral artifact(s)") != null) saw_clamp = true;
        }
        try std.testing.expect(saw_clamp);
    }
    for ([_][]const u8{ ext_future1, ext_future2 }) |p| {
        const st = try Dir.cwd().statFile(h.io, p, .{ .follow_symlinks = false });
        try std.testing.expect(@as(i128, @intCast(st.mtime.toNanoseconds())) > future_ns - 5_000_000_000);
    }
    const st_after = try Dir.cwd().statFile(h.io, keep_abs, .{ .follow_symlinks = false });
    try std.testing.expectEqual(st_before.inode, st_after.inode);
    try std.testing.expectEqual(st_before.mtime.toNanoseconds(), st_after.mtime.toNanoseconds());

    try h.writeFile(ws_path, "temp.txt", "untracked\n");
    try h.writeFile(ws_path, "post.ignored", "drop-me\n");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "restore", "deadbee", "deadbee@ckpt-1", "--json" }, .state_conflict, "DIRTY_WORKTREE");
    {
        const r = try h.runCli(&.{ "metafs", "restore", "deadbee", "deadbee@ckpt-1", "--discard-changes", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expect(h.fileExists(ws_path, "temp.txt"));
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "deadbee", "deadbee@ckpt-1", "--discard-changes", "--clean-ignored", "--clean-build", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expect(d.get("untracked_deleted").?.integer >= 1);
        try std.testing.expect(d.get("local_ignored_deleted").?.integer >= 1);
    }
    try std.testing.expect(!h.fileExists(ws_path, "temp.txt"));
    try std.testing.expect(!h.fileExists(ws_path, "post.ignored"));
    try std.testing.expect(h.fileExists(ws_path, ".env.local"));
    try std.testing.expect(h.fileExists(ws_path, "build/eval.zig"));

    // Export deadbee (proves hex name resolves before SHA) + refs + ls + unexported guard on branch-only commit (E2E 54 / B.6).
    {
        const r = try h.runCli(&.{ "metafs", "export", "deadbee", "--branch", "metafs/hex", "-m", "ship v1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("workspace", j.value.object.get("data").?.object.get("source_kind").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "deadbee", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("absent", j.value.object.get("data").?.object.get("state").?.string);
    }
    {
        const r = try h.runCli(&.{ "metafs", "ls", "--deleted", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        var saw_hex = false;
        for (j.value.object.get("data").?.object.get("deleted_workspaces").?.array.items) |it| {
            if (std.mem.eql(u8, it.object.get("name").?.string, "deadbee")) saw_hex = true;
        }
        try std.testing.expect(saw_hex);
    }

    // op_journal survives O(1) rm with original node_id (E2E 5).
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);
    {
        const q = try std.fmt.allocPrintSentinel(gpa, "SELECT op_type FROM op_journal WHERE node_id = '{s}' AND op_type = 'rm' AND status = 'committed' LIMIT 1;", .{ws_id}, 0);
        defer gpa.free(q);
        const op_t = (try db.queryTextAlloc(gpa, q)).?;
        defer gpa.free(op_t);
        try std.testing.expectEqualStrings("rm", op_t);
    }

    const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(git_dir);

    // Unexported guard on branch-only commit matches `ls export_fresh` on BOTH ready and corrupted nodes (E2E 54 / B.6).
    try h.writeFile(cpy_work, "src.txt", "branch-only-change\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "from-hex", "-m", "c1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "from-hex", "from-hex@base", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        var checked = false;
        for (j.value.object.get("data").?.object.get("workspaces").?.array.items) |w| {
            if (std.mem.eql(u8, w.object.get("name").?.string, "from-hex")) {
                try std.testing.expect(!w.object.get("export_fresh").?.bool);
                checked = true;
            }
        }
        try std.testing.expect(checked);
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "from-hex", "--json" }, .state_conflict, "UNEXPORTED_CHANGES");
    try store.transitionWorkspaceState(&db, cpy_id, .ready, .corrupted, 100);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "from-hex", "--json" }, .state_conflict, "UNEXPORTED_CHANGES");

    // No-.gitignore ephemeral staging isolation & post-create tracked build/new_src.cpp live-fork reconcile (E2E 19).
    // Remove `.claude` (so it doesn't collide with persisted default_excludes) and `build/eval.zig` (so `build/` is purely ephemeral).
    const gi = try Dir.path.join(gpa, &.{ h.repo_root, ".gitignore" });
    defer gpa.free(gi);
    Dir.cwd().deleteFile(h.io, gi) catch {};
    const claude_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".claude" });
    defer gpa.free(claude_dir);
    Dir.cwd().deleteTree(h.io, claude_dir) catch {};
    const build_eval = try Dir.path.join(gpa, &.{ h.repo_root, "build/eval.zig" });
    defer gpa.free(build_eval);
    Dir.cwd().deleteFile(h.io, build_eval) catch {};
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "-A" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "drop gitignore",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }
    var n_id: []u8 = undefined;
    var n_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "nogi-a", "--exclude", "build", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        n_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
        n_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(n_id);
    defer gpa.free(n_work);
    try h.writeFile(n_work, "build/out.o", "obj");
    {
        const r = try h.runCli(&.{ "metafs", "diff", "nogi-a", "--stat", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 0), j.value.object.get("data").?.object.get("files_changed").?.integer);
    }
    {
        const r = try h.runCli(&.{ "metafs", "snap", "nogi-a", "-m", "noop", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("unchanged").?.bool);
    }
    try h.writeFile(n_work, "build/new_src.cpp", "int ok() { return 1; }\n");
    {
        var del = try db.prepare("DELETE FROM node_policy_map WHERE node_id = ?;");
        defer del.deinit();
        try del.bindText(1, n_id);
        try del.execDone();
    }
    {
        const r = try h.runCli(&.{ "metafs", "snap", "nogi-a", "-m", "track-build-src", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try store.putPolicyEntries(&db, n_id, &.{
        .{ .rel_path = "build", .entry_kind = .dir, .policy = .ephemeral, .placement = .in_work_tree, .seed_mode = .empty, .source_rule = "config:exclude_dirs" },
    });
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "fork", "nogi-a", "nogi-d", "--exclude", "build", "--json" }, .usage_or_config, "INVALID_CONFIG");
    var d_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "fork", "nogi-a", "nogi-d", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        d_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(d_work);
    try std.testing.expect(h.fileExists(d_work, "build/new_src.cpp"));
    {
        var d_node = (try store.getWorkspaceByName(gpa, &db, repo_rec.repo_id, "nogi-d")).?;
        defer d_node.deinit(gpa);
        try store.putPolicyEntries(&db, d_node.node_id, &.{
            .{ .rel_path = "build", .entry_kind = .dir, .policy = .ephemeral, .placement = .in_work_tree, .seed_mode = .empty, .source_rule = "config:exclude_dirs" },
        });
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "nogi-d", "nogi-d@base", "--clean-build", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expect(h.fileExists(d_work, "build/new_src.cpp"));

    // Clean up all remaining nodes + sys gc leaves 0 refs.
    for ([_][:0]const u8{ "no-inherit", "from-hex", "nogi-d", "nogi-a" }) |nm| {
        const r = try h.runCli(&.{ "metafs", "rm", nm, "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "sys", "gc", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(i64, 0), j.value.object.get("data").?.object.get("orphan_temp_dirs_removed").?.integer);
    }
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, git_dir, "refs/metafs", &h.env_map));
    try core.rv.expectAllHitSince(rv_before, &.{ .snap_unchanged_noop, .restore_internal, .export_workspace, .rm_complete_o1 });
}

test "E2E Lifecycle 2: 3-level lineage, O(1) tombstone-free rm, pin/unpin, seeds matrix, addressing, and export guards" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();
    var h = try Harness.init(gpa);
    defer h.deinit();

    // Ignored nested `.git` directory must pass pre-clone scan (E2E 14).
    try h.writeFile(h.repo_root, ".gitignore", ".env.local\nbuild/\ntarget/\n.zig-cache/\nzig-out/\n*.ignored\nignored_sub/\n");
    try h.writeFile(h.repo_root, "ignored_sub/.git/HEAD", "ref: refs/heads/main\n");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", ".gitignore" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "ignore sub",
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

    // host -> A -> B -> C lineage + A@ckpt-1 pin (0 NodeLock, op_id null, --overwrite-ref, REF_CAS_CONFLICT, PIN_NOT_FOUND).
    var a_id: []u8 = undefined;
    var path_a: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "A", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        a_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
        path_a = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(a_id);
    defer gpa.free(path_a);
    try std.testing.expect(!h.fileExists(path_a, "ignored_sub"));

    try h.writeFile(path_a, "src.txt", "from-A\n");
    var a_c1_sha: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "snap", "A", "-m", "A-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        a_c1_sha = try gpa.dupe(u8, j.value.object.get("data").?.object.get("git_commit_sha").?.string);
    }
    defer gpa.free(a_c1_sha);
    try h.writeFile(path_a, "src.txt", "from-A2\n");
    {
        const r = try h.runCli(&.{ "metafs", "snap", "A", "-m", "A-2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Hold exclusive NodeLock on A while running pin, unpin, and immutable snapshot export (0 NodeLock).
    const locks_dir = try h.projectLocksDir(gpa);
    defer gpa.free(locks_dir);
    {
        var held = try store.NodeLock.acquire(h.io, locks_dir, a_id);
        defer held.release();

        {
            const r = try h.runCli(&.{ "metafs", "pin", "A@ckpt-1", "a-keep", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expect(j.value.object.get("op_id").? == .null);
            _ = try assertEffectsObjectKeys(j.value.object.get("effects").?);
        }
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "pin", "A@ckpt-2", "a-keep", "--json" }, .git_conflict, "REF_CAS_CONFLICT");
        {
            const r = try h.runCli(&.{ "metafs", "pin", "A@ckpt-2", "a-keep", "--overwrite-ref", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expect(j.value.object.get("data").?.object.get("overwrote_ref").?.bool);
        }
        {
            const r = try h.runCli(&.{ "metafs", "pin", "A@ckpt-1", "keep-tmp", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }
        {
            const r = try h.runCli(&.{ "metafs", "unpin", "keep-tmp", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expect(j.value.object.get("op_id").? == .null);
            try std.testing.expectEqual(@as(usize, 1), j.value.object.get("effects").?.object.get("refs_deleted").?.array.items.len);
        }
        {
            const r = try h.runCli(&.{ "metafs", "pin", "A@ckpt-1", "a-keep", "--overwrite-ref", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        }
        {
            const r = try h.runCli(&.{ "metafs", "export", "pin:a-keep", "--branch", "metafs/snap-exp", "-m", "from pin", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            try std.testing.expectEqualStrings("snapshot", j.value.object.get("data").?.object.get("source_kind").?.string);
        }
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "unpin", "keep-tmp", "--json" }, .state_conflict, "PIN_NOT_FOUND");
    {
        const r = try h.runCli(&.{ "metafs", "refs", "--pins", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const refs = j.value.object.get("data").?.object.get("refs").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), refs.len);
        try std.testing.expectEqualStrings("pin", refs[0].object.get("kind").?.string);
    }

    // 4-quadrant diff <range> + bare diff <ws> (zero index mutation), show, ops (E2E 46).
    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    try h.writeFile(path_a, "src.txt", "a-live\n");
    {
        var ws_rec = (try h.getHydratedWs(gpa, &db, a_id)).?;
        defer ws_rec.deinit(gpa);
        const idx_before = try snapshotFileBytesAndMtime(gpa, h.io, ws_rec.index_path);
        defer gpa.free(idx_before.bytes);

        for ([_]struct { arg: [:0]const u8, quad: []const u8 }{
            .{ .arg = "A@base..A@ckpt-1", .quad = "snap..snap" },
            .{ .arg = "A@base..A", .quad = "snap..tree" },
            .{ .arg = "A..A@base", .quad = "tree..snap" },
            .{ .arg = "host..A", .quad = "tree..tree" },
            .{ .arg = "A", .quad = "snap..tree" },
        }) |tc| {
            const r = try h.runCli(&.{ "metafs", "diff", tc.arg, "--stat", "--json" });
            defer gpa.free(r.stdout);
            defer gpa.free(r.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const d = try assertV2OkEnvelope(j.value, "diff");
            try std.testing.expectEqualStrings(tc.quad, d.get("quadrant").?.string);
            try std.testing.expectEqual(@as(i64, 1), d.get("files_changed").?.integer);
        }
        const idx_after = try snapshotFileBytesAndMtime(gpa, h.io, ws_rec.index_path);
        defer gpa.free(idx_after.bytes);
        try std.testing.expectEqualSlices(u8, idx_before.bytes, idx_after.bytes);
        try std.testing.expectEqual(idx_before.mtime_ns, idx_after.mtime_ns);
    }
    {
        const r = try h.runCli(&.{ "metafs", "show", "pin:a-keep", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("snapshot", d.get("target_kind").?.string);
        try std.testing.expect(d.get("roots").?.array.items.len >= 1);
    }
    {
        const r = try h.runCli(&.{ "metafs", "ops", "--all", "--node", "A", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("ops").?.array.items.len >= 2);
    }

    // Export guards: re-export without --overwrite-ref, namespace guard, forked --onto base reject (E2E 7).
    {
        const r = try h.runCli(&.{ "metafs", "export", "A", "--branch", "metafs/reexport", "-m", "first", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try h.writeFile(path_a, "src.txt", "a-live-2\n");
    {
        const r = try h.runCli(&.{ "metafs", "export", "A", "--branch", "metafs/reexport", "-m", "second", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", "A", "--branch", "feature/custom", "-m", "ns-nope", "--json" }, .git_conflict, "INVALID_EXPORT_NAMESPACE");
    {
        const r = try h.runCli(&.{ "metafs", "export", "A", "--branch", "feature/custom", "-m", "ns-ok", "--allow-branch-namespace", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Fork A -> B -> C; forked --onto base forbidden; dirty --no-snap-source vs auto_snap_source (E2E 43).
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "c-nosnap", "--from", "A", "--no-snap-source", "--json" }, .state_conflict, "SOURCE_DIRTY");
    var path_b: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "fork", "A", "B", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        path_b = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
        try std.testing.expectEqualStrings("workspace", j.value.object.get("data").?.object.get("origin_kind").?.string);
        try std.testing.expectEqualStrings("A", j.value.object.get("data").?.object.get("origin_source_name").?.string);
        const eff = try assertEffectsObjectKeys(j.value.object.get("effects").?);
        var saw_auto = false;
        for (eff.get("snapshots_created").?.array.items) |sc| {
            if (std.mem.eql(u8, sc.object.get("reason").?.string, "auto_snap_source")) saw_auto = true;
        }
        try std.testing.expect(saw_auto);
    }
    defer gpa.free(path_b);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "export", "B", "--branch", "metafs/bad-onto", "-m", "nope", "--onto", "base", "--json" }, .usage_or_config, "FORK_ONTO_BASE_FORBIDDEN");

    // Distinct seeds + full --seeds matrix + path:<dir> mapping (E2E 43, 58).
    try h.writeFile(h.repo_root, ".env.local", "FROM_HOST=1\n");
    try h.writeFile(path_b, ".env.local", "FROM_WS=1\n");
    {
        const r = try h.runCli(&.{ "metafs", "create", "s-none", "--from", "B", "--seeds", "none", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!h.fileExists(j.value.object.get("data").?.object.get("work_path").?.string, ".env.local"));
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "s-host", "--from", "B", "--seeds", "host", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const got = try h.readFile(j.value.object.get("data").?.object.get("work_path").?.string, ".env.local");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("FROM_HOST=1\n", got);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "s-ws", "--from", "host", "--seeds", "B", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const got = try h.readFile(j.value.object.get("data").?.object.get("work_path").?.string, ".env.local");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("FROM_WS=1\n", got);
    }
    const host_path_z = try std.fmt.allocPrintSentinel(gpa, "path:{s}", .{h.repo_root}, 0);
    defer gpa.free(host_path_z);
    const b_path_z = try std.fmt.allocPrintSentinel(gpa, "path:{s}", .{path_b}, 0);
    defer gpa.free(b_path_z);
    {
        const r = try h.runCli(&.{ "metafs", "create", "p-host", "--from", host_path_z, "--require-clean", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("host", j.value.object.get("data").?.object.get("origin_kind").?.string);
        try std.testing.expect(!j.value.object.get("data").?.object.get("born_dirty").?.bool);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "p-ws", "--from", b_path_z, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("workspace", j.value.object.get("data").?.object.get("origin_kind").?.string);
    }

    // Complete 3-level chain C from B; O(1) rm A + host git gc -> B, C, and pin:a-keep survive!
    try h.writeFile(path_b, "src.txt", "from-B\n");
    {
        const r = try h.runCli(&.{ "metafs", "fork", "B", "C", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "A", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "ls", "--deleted", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        for (data.get("workspaces").?.array.items) |n| {
            try std.testing.expect(!std.mem.eql(u8, n.object.get("name").?.string, "A"));
        }
        var found_a = false;
        for (data.get("deleted_workspaces").?.array.items) |n| {
            if (std.mem.eql(u8, n.object.get("name").?.string, "A")) found_a = true;
        }
        try std.testing.expect(found_a);
    }
    {
        var gcr = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer gcr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gcr.exit_code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "status", "B", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "C", "C@base", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // Post-rm pin & SHA --seeds guards: SEEDS_FLAG_REQUIRED, SEED_SOURCE_DELETED, --seeds host, --seeds none.
    const a_c1_sha_z = try gpa.dupeZ(u8, a_c1_sha);
    defer gpa.free(a_c1_sha_z);
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "D-noseeds", "--from", "pin:a-keep", "--json" }, .usage_or_config, "SEEDS_FLAG_REQUIRED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "D-sha-noseeds", "--from", a_c1_sha_z, "--json" }, .usage_or_config, "SEEDS_FLAG_REQUIRED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "D-badseed", "--from", "pin:a-keep", "--seeds", "A", "--json" }, .state_conflict, "SEED_SOURCE_DELETED");
    {
        const r = try h.runCli(&.{ "metafs", "create", "D-host", "--from", "pin:a-keep", "--seeds", "host", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const data = j.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("host", data.get("seed_source").?.string);
        const wd = data.get("work_path").?.string;
        try std.testing.expect(h.fileExists(wd, ".env.local"));
        const d_src = try h.readFile(wd, "src.txt");
        defer gpa.free(d_src);
        try std.testing.expectEqualStrings("from-A\n", d_src);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "D-none", "--from", "pin:a-keep", "--seeds", "none", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(!h.fileExists(j.value.object.get("data").?.object.get("work_path").?.string, ".env.local"));
    }

    // Creating from ready P2@ckpt-1 defaults seeds to P2; after P2 rm, fails TARGET_NOT_FOUND; non-ready --seeds <ws> -> INVALID_STATE.
    {
        const r = try h.runCli(&.{ "metafs", "snap", "B", "-m", "B-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "create", "B-ready", "--from", "B@ckpt-1", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("B", j.value.object.get("data").?.object.get("seed_source").?.string);
    }
    var repo_rec = (try h.getHydratedRepo(gpa, &db)).?;
    defer repo_rec.deinit(gpa);
    {
        var b_rec = (try store.getWorkspaceByName(gpa, &db, repo_rec.repo_id, "B")).?;
        defer b_rec.deinit(gpa);
        try store.transitionWorkspaceState(&db, b_rec.node_id, .ready, .corrupted, 100);
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "s-bad", "--from", "host", "--seeds", "B", "--json" }, .state_conflict, "INVALID_STATE");
    }
    {
        const r = try h.runCli(&.{ "metafs", "rm", "B", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "B-gone", "--from", "B@ckpt-1", "--json" }, .state_conflict, "TARGET_NOT_FOUND");

    // Remove remaining workspaces + unpin -> 0 refs immediately without GC!
    for ([_][:0]const u8{ "C", "s-none", "s-host", "s-ws", "p-host", "p-ws", "D-host", "D-none", "B-ready" }) |nm| {
        const r = try h.runCli(&.{ "metafs", "rm", nm, "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "unpin", "a-keep", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(git_dir);
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, git_dir, "refs/metafs", &h.env_map));

    // Dirty host + --no-snap-source -> SOURCE_DIRTY; unignored nested .git fails pre-clone leaving 0 workspace rows (E2E 14, 43).
    try h.writeFile(h.repo_root, "src.txt", "host-dirty-lc2\n");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "create", "host-ns", "--no-snap-source", "--json" }, .state_conflict, "SOURCE_DIRTY");
    try h.writeFile(h.repo_root, "bad_vendor/sub/.git/HEAD", "ref: refs/heads/main\n");
    {
        const r = try h.runCli(&.{ "metafs", "create", "bad-nested", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.git_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const err_obj = j.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("NESTED_GIT_UNSUPPORTED", err_obj.get("code").?.string);
        try std.testing.expect(std.mem.indexOf(u8, err_obj.get("message").?.string, "bad_vendor/sub") != null);
    }
    const remaining = try store.listWorkspaces(gpa, &db, repo_rec.repo_id);
    defer store.freeRecords(store.WorkspaceRecord, gpa, remaining);
    try std.testing.expectEqual(@as(usize, 0), remaining.len);

    // Divergent branch/<seq> root creation, fork survival across rm + git gc --prune=now (folded from Lifecycle 3).
    const bad_vendor_abs = try Dir.path.join(gpa, &.{ h.repo_root, "bad_vendor" });
    defer gpa.free(bad_vendor_abs);
    Dir.cwd().deleteTree(h.io, bad_vendor_abs) catch {};
    var p_id: []u8 = undefined;
    var p_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "div-p", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        p_id = try gpa.dupe(u8, d.get("node_id").?.string);
        p_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(p_id);
    defer gpa.free(p_work);
    for ([_]struct { text: []const u8, msg: [:0]const u8 }{
        .{ .text = "v1\n", .msg = "c1" },
        .{ .text = "v2\n", .msg = "c2" },
    }) |st| {
        try h.writeFile(p_work, "src.txt", st.text);
        const r = try h.runCli(&.{ "metafs", "snap", "div-p", "-m", st.msg, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        const r = try h.runCli(&.{ "metafs", "restore", "div-p", "div-p@ckpt-1", "--discard-changes", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    var branch_ref_written: ?[]u8 = null;
    defer if (branch_ref_written) |b| gpa.free(b);
    for ([_]struct { text: []const u8, msg: [:0]const u8 }{
        .{ .text = "v3-branch\n", .msg = "c3" },
        .{ .text = "v4-branch\n", .msg = "c4" },
    }) |st| {
        try h.writeFile(p_work, "src.txt", st.text);
        const r = try h.runCli(&.{ "metafs", "snap", "div-p", "-m", st.msg, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        if (j.value.object.get("data").?.object.get("branch_ref_written")) |br| {
            if (br == .string) branch_ref_written = try gpa.dupe(u8, br.string);
        }
    }
    try std.testing.expect(branch_ref_written != null and std.mem.indexOf(u8, branch_ref_written.?, "/branch/2") != null);
    const p_prefix = try std.fmt.allocPrint(gpa, "refs/metafs/nodes/{s}", .{p_id});
    defer gpa.free(p_prefix);
    try std.testing.expectEqual(@as(usize, 3), try countRefsUnder(gpa, h.io, git_dir, p_prefix, &h.env_map));
    var kid2_work: []u8 = undefined;
    var kid3_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "kid2", "--from", "div-p@ckpt-2", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        kid2_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(kid2_work);
    {
        const r = try h.runCli(&.{ "metafs", "create", "kid3", "--from", "div-p@ckpt-3", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        kid3_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(kid3_work);
    {
        const r = try h.runCli(&.{ "metafs", "rm", "div-p", "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    {
        var gcr = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
        defer gcr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gcr.exit_code);
    }
    const k2 = try h.readFile(kid2_work, "src.txt");
    defer gpa.free(k2);
    try std.testing.expectEqualStrings("v2\n", k2);
    const k3 = try h.readFile(kid3_work, "src.txt");
    defer gpa.free(k3);
    try std.testing.expectEqualStrings("v3-branch\n", k3);
    for ([_][:0]const u8{ "kid2", "kid3" }) |nm| {
        const r = try h.runCli(&.{ "metafs", "rm", nm, "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, git_dir, "refs/metafs", &h.env_map));
    try core.rv.expectAllHitSince(rv_before, &.{
        .snap_divergent_branch_ref,
        .export_snapshot,
        .create_from_pin_or_snap,
        .pin_create_or_overwrite,
        .unpin_delete,
    });
}

test "E2E Lifecycle 4: ignored nested .git and linked worktrees never clone into work/ or seeds" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(git_dir);

    // Put `.claude/worktrees/` in info/exclude (matching real Claude Code repos) and `scratch/` in .gitignore.
    const exclude_path = try Dir.path.join(gpa, &.{ git_dir, "info", "exclude" });
    defer gpa.free(exclude_path);
    const old_excl = Dir.cwd().readFileAlloc(h.io, exclude_path, gpa, .limited(64 * 1024)) catch try gpa.dupe(u8, "");
    defer gpa.free(old_excl);
    const new_excl = try std.fmt.allocPrint(gpa, "{s}\n.claude/worktrees/\n", .{old_excl});
    defer gpa.free(new_excl);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = exclude_path, .data = new_excl });

    try h.writeFile(h.repo_root, ".gitignore", "scratch/\n.zig-cache/\nzig-out/\n");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", ".gitignore" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "ignore scratch",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    // Real linked worktree under `.claude/worktrees/old-wt` + mixed ignored dir `scratch/`.
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "worktree", "add", ".claude/worktrees/old-wt", "-b", "tmp-old-wt" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    defer {
        if (git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "worktree", "remove", "--force", ".claude/worktrees/old-wt" }, false)) |rv| {
            var mrv = rv;
            mrv.deinit(gpa);
        } else |_| {}
        if (git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "branch", "-D", "tmp-old-wt" }, false)) |rb| {
            var mrb = rb;
            mrb.deinit(gpa);
        } else |_| {}
    }
    try h.writeFile(h.repo_root, ".claude/worktrees/old-wt/wt_only.txt", "old worktree file\n");
    try h.writeFile(h.repo_root, "scratch/keep.txt", "legit ignored seed\n");
    try h.writeFile(h.repo_root, "scratch/nested_clone/.git/HEAD", "ref: refs/heads/main\n");

    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // 1. Live host create excludes `.claude/worktrees` and `scratch/nested_clone` while keeping `scratch/keep.txt`.
    var ws_no_wt_id: []u8 = undefined;
    var ws_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "ws-no-wt", "--from", "host", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        ws_no_wt_id = try gpa.dupe(u8, d.get("node_id").?.string);
        ws_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(ws_no_wt_id);
    defer gpa.free(ws_work);
    try std.testing.expect(!h.fileExists(ws_work, ".claude/worktrees"));
    try std.testing.expect(h.fileExists(ws_work, "scratch/keep.txt"));
    try std.testing.expect(!h.fileExists(ws_work, "scratch/nested_clone"));
    {
        const nested = try git.detectNestedGitDirs(gpa, h.io, ws_work);
        defer git.freeNestedGitDirs(gpa, nested);
        try std.testing.expectEqual(@as(usize, 0), nested.len);
    }

    // 2. Snapshot create with `--seeds host` also excludes nested `.git`/worktrees and preserves `scratch/keep.txt`.
    var snap_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "ws-snap-seed", "--from", "ws-no-wt@base", "--seeds", "host", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        snap_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(snap_work);
    try std.testing.expect(!h.fileExists(snap_work, ".claude/worktrees"));
    try std.testing.expect(h.fileExists(snap_work, "scratch/keep.txt"));
    try std.testing.expect(!h.fileExists(snap_work, "scratch/nested_clone"));
    {
        const nested = try git.detectNestedGitDirs(gpa, h.io, snap_work);
        defer git.freeNestedGitDirs(gpa, nested);
        try std.testing.expectEqual(@as(usize, 0), nested.len);
    }

    // 3. `--copy-build-cache` never copies excluded `.claude/worktrees`.
    var cc_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "ws-copy-cache", "--from", "host", "--copy-build-cache", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        cc_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(cc_work);
    try std.testing.expect(!h.fileExists(cc_work, ".claude/worktrees"));
    {
        const nested = try git.detectNestedGitDirs(gpa, h.io, cc_work);
        defer git.freeNestedGitDirs(gpa, nested);
        try std.testing.expectEqual(@as(usize, 0), nested.len);
    }

    // 4. Legacy workspace `--seeds ws-no-wt` whose node_seed_entries recorded `.claude/worktrees`
    //    must still exclude nested `.git`/worktrees while preserving `scratch/keep.txt`.
    try h.writeFile(ws_work, ".claude/worktrees/legacy-wt/.git/HEAD", "ref: refs/heads/legacy\n");
    try h.writeFile(ws_work, "scratch/nested_clone/.git/HEAD", "ref: refs/heads/legacy-clone\n");
    {
        const db_plain = try h.projectDbPath(gpa);
        defer gpa.free(db_plain);
        const db_z = try gpa.dupeZ(u8, db_plain);
        defer gpa.free(db_z);
        var db = try store.Db.openFile(db_z);
        defer db.close();
        var ins = try db.prepare(
            "INSERT OR REPLACE INTO node_seed_entries (node_id, rel_path, origin, entry_kind, size_bytes, mtime_ns, mode, sha256) VALUES (?, '.claude/worktrees', 'host_ignored', 'dir', NULL, 0, 16877, NULL);",
        );
        defer ins.deinit();
        try ins.bindText(1, ws_no_wt_id);
        try ins.execDone();
    }
    var ws_seed_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "ws-ws-seed", "--from", "ws-no-wt@base", "--seeds", "ws-no-wt", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_seed_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(ws_seed_work);
    try std.testing.expect(!h.fileExists(ws_seed_work, ".claude/worktrees"));
    try std.testing.expect(h.fileExists(ws_seed_work, "scratch/keep.txt"));
    try std.testing.expect(!h.fileExists(ws_seed_work, "scratch/nested_clone"));
    {
        const nested = try git.detectNestedGitDirs(gpa, h.io, ws_seed_work);
        defer git.freeNestedGitDirs(gpa, nested);
        try std.testing.expectEqual(@as(usize, 0), nested.len);
    }

    for ([_][:0]const u8{ "ws-no-wt", "ws-snap-seed", "ws-copy-cache", "ws-ws-seed" }) |nm| {
        const r = try h.runCli(&.{ "metafs", "rm", nm, "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
}

test "E2E Lifecycle 5: repo mv relocates URI-prefixed template slots, ls --json, and 0444 $METAFS_BINDINGS_FILE without corrupting sibling prefix" {
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);
    const rv_before = core.rv.snapshot();

    var h = try Harness.init(gpa);
    defer h.deinit();

    const parent_dir = Dir.path.dirname(h.repo_root).?;
    const repo_orig = try Dir.path.join(gpa, &.{ parent_dir, "repo_orig" });
    defer gpa.free(repo_orig);
    const repo_orig_other = try Dir.path.join(gpa, &.{ parent_dir, "repo_orig_other" });
    defer gpa.free(repo_orig_other);
    const repo_moved = try Dir.path.join(gpa, &.{ parent_dir, "repo_moved" });
    defer gpa.free(repo_moved);

    // Move Harness repo to `repo_orig` and create sibling `repo_orig_other` to guard prefix boundary!
    try Dir.renameAbsolute(h.repo_root, repo_orig, h.io);
    const saved_repo_root = h.repo_root;
    h.repo_root = repo_orig;
    defer h.repo_root = saved_repo_root;

    try h.writeFile(repo_orig_other, "keep.txt", "external-sibling\n");
    try h.writeFile(repo_orig, "shared_fix/seed.txt", "in-repo-shared\n");
    const sib_keep = try Dir.path.join(gpa, &.{ repo_orig_other, "keep.txt" });
    defer gpa.free(sib_keep);

    const cfg_json = try std.fmt.allocPrint(
        gpa,
        \\{{
        \\  "version": 2,
        \\  "slots": {{
        \\    "sock": {{ "kind": "template", "template": "unix://${{work_dir}}/app.sock" }},
        \\    "flags": {{ "kind": "template", "template": "--sock=${{slots.sock}} --rt=${{runtime_dir}} --sib={s}" }},
        \\    "sibling": "{s}"
        \\  }},
        \\  "bindings": {{
        \\    "dirs": ["state"],
        \\    "shared": {{
        \\      "in_repo": {{ "path": "shared_fix", "mode": "ro" }},
        \\      "ext_sib": {{ "path": "{s}", "mode": "ro" }}
        \\    }},
        \\    "env": {{
        \\      "APP_SOCK": "unix://${{work_dir}}/app.sock",
        \\      "APP_FLAGS": "--sock=${{slots.sock}} --sib={s}"
        \\    }}
        \\  }}
        \\}}
    ,
        .{ sib_keep, sib_keep, repo_orig_other, sib_keep },
    );
    defer gpa.free(cfg_json);
    try h.writeFile(repo_orig, ".metafs.json", cfg_json);
    {
        var r1 = try git.runGitInCwd(gpa, h.io, repo_orig, &.{ "add", ".metafs.json", "shared_fix/seed.txt" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, repo_orig, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "uri slots + bindings",
        }, false);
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

    // Dirty host edit before create for realistic dirty-world workspace fixture.
    try h.writeFile(repo_orig, "src.txt", "dirty-before-mv\n");

    var node_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "mv-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        node_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("node_id").?.string);
    }
    defer gpa.free(node_id);

    // Also create a pin (`pin:p1`), a forked child workspace (`child-ws`), a pin-origin workspace (`pin-ws`),
    // and materialize `ro-gitdir/commondir` on `mv-ws` BEFORE moving `repo_orig -> repo_moved`!
    {
        const rp = try h.runCli(&.{ "metafs", "pin", "mv-ws@base", "p1", "--json" });
        defer gpa.free(rp.stdout);
        defer gpa.free(rp.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rp.code);

        const rf = try h.runCli(&.{ "metafs", "fork", "mv-ws", "child-ws", "--json" });
        defer gpa.free(rf.stdout);
        defer gpa.free(rf.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rf.code);

        const rpin = try h.runCli(&.{ "metafs", "create", "pin-ws", "--from", "pin:p1", "--seeds", "host", "--json" });
        defer gpa.free(rpin.stdout);
        defer gpa.free(rpin.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rpin.code);

        var er0 = try hmod.runMetafsSubproc(gpa, h.io, test_bin, repo_orig, &h.env_map, &.{
            "exec", "mv-ws", "--no-slot", "--git-shim=readonly", "--", "git", "status", "-sb",
        });
        defer er0.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), er0.exit_code);
    }

    // Move repository: `mv repo_orig repo_moved`.
    try Dir.renameAbsolute(repo_orig, repo_moved, h.io);
    h.repo_root = repo_moved;
    var baseline = try hmod.HostGitSnapshot.capture(gpa, h.io, repo_moved, &h.env_map);
    defer baseline.deinit(gpa);

    const orig_slash = try std.fmt.allocPrint(gpa, "{s}/", .{repo_orig});
    defer gpa.free(orig_slash);
    const moved_work = try Dir.path.join(gpa, &.{ repo_moved, ".metafs", "nodes", node_id, "work" });
    defer gpa.free(moved_work);
    const moved_ro_commondir = try Dir.path.join(gpa, &.{ repo_moved, ".metafs", "nodes", node_id, "ro-gitdir", "commondir" });
    defer gpa.free(moved_ro_commondir);
    const moved_rt = try Dir.path.join(gpa, &.{ repo_moved, ".metafs", "runtime", node_id });
    defer gpa.free(moved_rt);
    const moved_bf = try Dir.path.join(gpa, &.{ moved_rt, "bindings.json" });
    defer gpa.free(moved_bf);
    const moved_ef = try Dir.path.join(gpa, &.{ moved_rt, "bindings.env" });
    defer gpa.free(moved_ef);
    const want_sock = try std.fmt.allocPrint(gpa, "unix://{s}/app.sock", .{moved_work});
    defer gpa.free(want_sock);
    const want_flags = try std.fmt.allocPrint(gpa, "--sock={s} --rt={s} --sib={s}", .{ want_sock, moved_rt, sib_keep });
    defer gpa.free(want_flags);

    // 0. Post-`mv` `--dry-run` ZERO-MUTATION invariant:
    //    `exec --dry-run`, `try --dry-run`, `env --git-shim=readonly --dry-run`, `ls --dry-run`,
    //    `show --dry-run`, `status --dry-run`, and `rm --dry-run` MUST leave `bindings.json`,
    //    `bindings.env`, and `ro-gitdir/commondir` 100% untouched on disk (same inode & bytes)!
    const pre_bf_st = try Dir.cwd().statFile(h.io, moved_bf, .{ .follow_symlinks = false });
    const pre_ef_st = try Dir.cwd().statFile(h.io, moved_ef, .{ .follow_symlinks = false });
    const pre_cd_st = try Dir.cwd().statFile(h.io, moved_ro_commondir, .{ .follow_symlinks = false });
    const pre_bf_bytes = try Dir.cwd().readFileAlloc(h.io, moved_bf, gpa, .limited(64 * 1024));
    defer gpa.free(pre_bf_bytes);
    const pre_ef_bytes = try Dir.cwd().readFileAlloc(h.io, moved_ef, gpa, .limited(64 * 1024));
    defer gpa.free(pre_ef_bytes);
    const pre_cd_bytes = try Dir.cwd().readFileAlloc(h.io, moved_ro_commondir, gpa, .limited(4096));
    defer gpa.free(pre_cd_bytes);
    try std.testing.expect(std.mem.indexOf(u8, pre_bf_bytes, orig_slash) != null);
    try std.testing.expect(std.mem.indexOf(u8, pre_cd_bytes, orig_slash) != null);

    for ([_][]const [:0]const u8{
        &.{ "metafs", "exec", "mv-ws", "--no-slot", "--git-shim=readonly", "--dry-run", "--json", "--", "true" },
        &.{ "metafs", "try", "mv-ws", "--no-slot", "--git-shim=readonly", "--dry-run", "--json", "--", "true" },
        &.{ "metafs", "env", "mv-ws", "--git-shim=readonly", "--dry-run", "--json" },
        &.{ "metafs", "ls", "--dry-run", "--json" },
        &.{ "metafs", "show", "mv-ws", "--dry-run", "--json" },
        &.{ "metafs", "show", "child-ws", "--dry-run", "--json" },
        &.{ "metafs", "show", "pin-ws", "--dry-run", "--json" },
        &.{ "metafs", "status", "mv-ws", "--dry-run", "--json" },
        &.{ "metafs", "rm", "pin-ws", "--dry-run", "--json" },
    }) |argv| {
        const rd = try h.runCli(argv);
        defer gpa.free(rd.stdout);
        defer gpa.free(rd.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, rd.code);
        try std.testing.expect(std.mem.indexOf(u8, rd.stdout, orig_slash) == null);
    }

    const post_dry_bf_st = try Dir.cwd().statFile(h.io, moved_bf, .{ .follow_symlinks = false });
    const post_dry_ef_st = try Dir.cwd().statFile(h.io, moved_ef, .{ .follow_symlinks = false });
    const post_dry_cd_st = try Dir.cwd().statFile(h.io, moved_ro_commondir, .{ .follow_symlinks = false });
    try std.testing.expectEqual(pre_bf_st.inode, post_dry_bf_st.inode);
    try std.testing.expectEqual(pre_ef_st.inode, post_dry_ef_st.inode);
    try std.testing.expectEqual(pre_cd_st.inode, post_dry_cd_st.inode);
    const post_dry_bf_bytes = try Dir.cwd().readFileAlloc(h.io, moved_bf, gpa, .limited(64 * 1024));
    defer gpa.free(post_dry_bf_bytes);
    const post_dry_ef_bytes = try Dir.cwd().readFileAlloc(h.io, moved_ef, gpa, .limited(64 * 1024));
    defer gpa.free(post_dry_ef_bytes);
    const post_dry_cd_bytes = try Dir.cwd().readFileAlloc(h.io, moved_ro_commondir, gpa, .limited(4096));
    defer gpa.free(post_dry_cd_bytes);
    try std.testing.expectEqualStrings(pre_bf_bytes, post_dry_bf_bytes);
    try std.testing.expectEqualStrings(pre_ef_bytes, post_dry_ef_bytes);
    try std.testing.expectEqualStrings(pre_cd_bytes, post_dry_cd_bytes);

    // 0b. Locked TOCTOU guard: while `NodeLock` on `mv-ws` is held by a concurrent writer,
    //     live `ls`, `show`, and `status` still return relocated JSON paths without racing
    //     on-disk `bindings.{json,env}` or `ro-gitdir/{HEAD,commondir}`!
    const moved_locks_dir = try h.projectLocksDir(gpa);
    defer gpa.free(moved_locks_dir);
    {
        var held_mv = try store.NodeLock.acquire(h.io, moved_locks_dir, node_id);
        defer held_mv.release();
        for ([_][]const [:0]const u8{
            &.{ "metafs", "ls", "--json" },
            &.{ "metafs", "show", "mv-ws", "--json" },
            &.{ "metafs", "status", "mv-ws", "--json" },
        }) |argv| {
            const rl = try h.runCli(argv);
            defer gpa.free(rl.stdout);
            defer gpa.free(rl.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, rl.code);
            try std.testing.expect(std.mem.indexOf(u8, rl.stdout, orig_slash) == null);
        }
        try std.testing.expectEqual(pre_bf_st.inode, (try Dir.cwd().statFile(h.io, moved_bf, .{ .follow_symlinks = false })).inode);
        try std.testing.expectEqual(pre_cd_st.inode, (try Dir.cwd().statFile(h.io, moved_ro_commondir, .{ .follow_symlinks = false })).inode);
    }

    // 1. `metafs ls --json` immediately after `mv` (once unlocked) emits relocated URI slots across host, fork, and pin workspaces, preserves sibling path, and heals existing `ro-gitdir/commondir` under `NodeLock`!
    {
        const r = try h.runCli(&.{ "metafs", "ls", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, orig_slash) == null);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const wss = j.value.object.get("data").?.object.get("workspaces").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), wss.len);
        var found_mv = false;
        for (wss) |item| {
            const wobj = item.object;
            if (std.mem.eql(u8, wobj.get("name").?.string, "mv-ws")) {
                found_mv = true;
                const slots_obj = wobj.get("slots").?.object;
                try std.testing.expectEqualStrings(want_sock, slots_obj.get("sock").?.string);
                try std.testing.expectEqualStrings(want_flags, slots_obj.get("flags").?.string);
                try std.testing.expectEqualStrings(sib_keep, slots_obj.get("sibling").?.string);
            }
        }
        try std.testing.expect(found_mv);
    }
    {
        const healed_cd = try Dir.cwd().readFileAlloc(h.io, moved_ro_commondir, gpa, .limited(4096));
        defer gpa.free(healed_cd);
        try std.testing.expect(std.mem.indexOf(u8, healed_cd, orig_slash) == null);
        try std.testing.expect(std.mem.indexOf(u8, healed_cd, repo_moved) != null);
    }

    // 2. `show --json` and `status --json` also emit relocated URI slots & env with zero stale `repo_orig/`.
    for ([_][:0]const u8{ "show", "status" }) |sub| {
        const r = try h.runCli(&.{ "metafs", sub, "mv-ws", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, orig_slash) == null);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const b = j.value.object.get("data").?.object.get("bindings").?.object;
        try std.testing.expectEqualStrings(want_sock, b.get("slots").?.object.get("sock").?.string);
        try std.testing.expectEqualStrings(want_sock, b.get("env").?.object.get("APP_SOCK").?.string);
        try std.testing.expectEqualStrings(repo_orig_other, b.get("shared").?.object.get("ext_sib").?.object.get("path").?.string);
    }

    // 3. `exec` child reading `$METAFS_BINDINGS_FILE` (mode 0444) and `$METAFS_SLOT_SOCK` sees relocated URI paths and intact sibling path.
    {
        var er = try hmod.runMetafsSubproc(gpa, h.io, test_bin, repo_moved, &h.env_map, &.{
            "exec",                                                                                                                                              "mv-ws", "--no-slot", "--git-shim=readonly", "--", "sh", "-c",
            "git status -sb >/dev/null && cat \"$METAFS_BINDINGS_FILE\" && printf '\\n===ENV===\\n%s|%s|%s' \"$METAFS_SLOT_SOCK\" \"$APP_SOCK\" \"$APP_FLAGS\"",
        });
        defer er.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), er.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, er.stdout, orig_slash) == null);
        try std.testing.expect(std.mem.indexOf(u8, er.stdout, want_sock) != null);
        try std.testing.expect(std.mem.indexOf(u8, er.stdout, sib_keep) != null);
    }
    const bf_stat = try Dir.cwd().statFile(h.io, moved_bf, .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), bf_stat.permissions.toMode() & 0o777);
    const ef_stat = try Dir.cwd().statFile(h.io, moved_ef, .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), ef_stat.permissions.toMode() & 0o777);
    const ef_bytes = try Dir.cwd().readFileAlloc(h.io, moved_ef, gpa, .limited(64 * 1024));
    defer gpa.free(ef_bytes);
    try std.testing.expect(std.mem.indexOf(u8, ef_bytes, orig_slash) == null);
    try std.testing.expect(std.mem.indexOf(u8, ef_bytes, want_sock) != null);

    // 4. Pruned `last_export_sha` commit (`git branch -D ... && git gc --prune=now`) + dirty worktree:
    //    `rm --dry-run`, `ls`, and `show` MUST write ZERO loose objects into `<repo_moved>/.git/objects/`!
    {
        var pin_work: []u8 = undefined;
        {
            const rs = try h.runCli(&.{ "metafs", "show", "pin-ws", "--json" });
            defer gpa.free(rs.stdout);
            defer gpa.free(rs.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, rs.code);
            var js = try parseJsonTree(gpa, rs.stdout);
            defer js.deinit();
            pin_work = try gpa.dupe(u8, js.value.object.get("data").?.object.get("work_path").?.string);
        }
        defer gpa.free(pin_work);

        const re = try h.runCli(&.{ "metafs", "export", "pin-ws", "--branch", "metafs/pin-pruned", "-m", "exp-pin", "--onto", "head", "--json" });
        defer gpa.free(re.stdout);
        defer gpa.free(re.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, re.code);

        {
            var gd = try git.runGitInCwd(gpa, h.io, repo_moved, &.{ "branch", "-D", "metafs/pin-pruned" }, false);
            defer gd.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), gd.exit_code);
            var gg = try git.runGitInCwd(gpa, h.io, repo_moved, &.{ "gc", "--prune=now", "--quiet" }, false);
            defer gg.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), gg.exit_code);
        }

        // Dirty `pin-ws` after `last_export_sha` commit was pruned.
        try h.writeFile(pin_work, "src.txt", "dirty-after-pruned-export-unique-payload\n");

        const countLooseGitObjects = struct {
            fn call(a_arg: std.mem.Allocator, io_arg: Io, repo_dir: []const u8) !usize {
                const obj_root = try Dir.path.join(a_arg, &.{ repo_dir, ".git", "objects" });
                defer a_arg.free(obj_root);
                var od = try Dir.cwd().openDir(io_arg, obj_root, .{ .iterate = true, .follow_symlinks = false });
                defer od.close(io_arg);
                var count: usize = 0;
                var oit = od.iterate();
                while (try oit.next(io_arg)) |e| {
                    if (e.kind != .directory or e.name.len != 2) continue;
                    var sd = try od.openDir(io_arg, e.name, .{ .iterate = true, .follow_symlinks = false });
                    defer sd.close(io_arg);
                    var sit = sd.iterate();
                    while (try sit.next(io_arg)) |se| {
                        if (se.kind == .file) count += 1;
                    }
                }
                return count;
            }
        }.call;

        const loose_before = try countLooseGitObjects(gpa, h.io, repo_moved);
        try expectCliErrorCode(gpa, &h, repo_moved, &.{ "metafs", "rm", "pin-ws", "--dry-run", "--json" }, .state_conflict, "UNEXPORTED_CHANGES");
        for ([_][]const [:0]const u8{
            &.{ "metafs", "rm", "pin-ws", "--discard-unexported", "--dry-run", "--json" },
            &.{ "metafs", "ls", "--json" },
            &.{ "metafs", "show", "pin-ws", "--json" },
        }) |argv| {
            const rp = try h.runCli(argv);
            defer gpa.free(rp.stdout);
            defer gpa.free(rp.stderr);
            try std.testing.expectEqual(core.ExitCode.ok, rp.code);
        }
        const loose_after = try countLooseGitObjects(gpa, h.io, repo_moved);
        try std.testing.expectEqual(loose_before, loose_after);
    }

    try core.rv.expectHitSince(rv_before, .bindings_relocate_mv);
    // Re-capture host git snapshot after intentional `git branch -D` + `git gc --prune=now` above so host parity checks pass cleanly.
    var post_gc_baseline = try hmod.HostGitSnapshot.capture(gpa, h.io, repo_moved, &h.env_map);
    defer post_gc_baseline.deinit(gpa);
    try h.assertGlobalInvariants(post_gc_baseline, .{ .repo_id = repo_id });

    for ([_][:0]const u8{ "child-ws", "pin-ws", "mv-ws" }) |nm| {
        const r = try h.runCli(&.{ "metafs", "rm", nm, "--discard-unexported", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
}
