//! Domain Suite 4: JSON Schema v2 Contracts, Zero-Sidecar `--dry-run` Purity & Readonly Git Barrier/Shim Matrix.
//!
//! Covers:
//! - Table-driven `JSON_SCHEMA_V2` envelopes across mutating & read-only commands, nested CWD discovery,
//!   `NOT_A_GIT_REPO`, `CLI_V1_REMOVED`, `FORCE_FLAG_REMOVED`, `zig_shim` removal, `sys pool init` guards,
//!   and `+120s` future-dated ephemeral artifact mtime clamp on `restore`.
//! - Strict zero-sidecar `--dry-run` purity matrix (`sys init`, `create`, `fork`, `snap`, `restore`,
//!   `export`, `pin`, `unpin`, `exec`, `try`, `rm`, `sys gc`, `sys warm`, `sys doctor`, `sys resources release`):
//!   verifies zero `-wal`/`-shm` creations, zero `locks/` directories, zero phantom `Step` rows, and unchanged Git state.
//! - Two-layer `.metafs/.git` + `nodes/.git` barrier surviving `git clean -fdx`, `ro-gitdir` `0o444` & index
//!   byte/mtime immutability, `--git-shim=off` `GIT_DIR` scrub, and declarative `--git-shim=readonly`
//!   allowlist (exit `0`) / denylist (exit `126`) capability matrix.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const cli = @import("cli");
const oracle = @import("oracle.zig");
const Harness = oracle.Harness;
const HostGitSnapshot = oracle.HostGitSnapshot;
const parseJsonTree = oracle.parseJsonTree;
const assertV2OkEnvelope = oracle.assertV2OkEnvelope;
const assertEffectsObjectKeys = oracle.assertEffectsObjectKeys;
const expectCliErrorCode = oracle.expectCliErrorCode;
const runMetafsSubproc = oracle.runMetafsSubproc;
const snapshotFileBytesAndMtime = oracle.snapshotFileBytesAndMtime;
const Io = std.Io;
const Dir = Io.Dir;

test "E2E Contracts & Dry-Run Purity: table-driven JSON_SCHEMA_V2 envelopes, zero-sidecar --dry-run matrix, sys pool init guards, and future-mtime clamp" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    // 1. Non-git cwd returns `NOT_A_GIT_REPO`, tombstones return exit 2, and Wave 3 `zig_shim` dispatch is removed.
    {
        const nongit = try std.fmt.allocPrint(gpa, "/tmp/metafs-nongit-{s}", .{&h.tmp.sub_path});
        defer gpa.free(nongit);
        Dir.cwd().deleteTree(h.io, nongit) catch {};
        try Dir.cwd().createDirPath(h.io, nongit);
        defer Dir.cwd().deleteTree(h.io, nongit) catch {};
        try expectCliErrorCode(gpa, &h, nongit, &.{ "metafs", "status", "foo", "--json" }, .git_conflict, "NOT_A_GIT_REPO");
    }
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rollback", "--json" }, .usage_or_config, "CLI_V1_REMOVED");
    try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "rm", "ws", "--force", "--json" }, .usage_or_config, "FORCE_FLAG_REMOVED");
    if (oracle.enforce_wave3_cli_contracts) {
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "__zig-shim", "--json" }, .usage_or_config, "INVALID_ARGUMENT");
    }

    // 2. Version envelope & `sys pool init` validation / Linux guard (`--dry-run` included).
    {
        const r = try h.runCli(&.{ "metafs", "--version", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "version");
        try std.testing.expect(d.get("sqlite_version") != null);
        try std.testing.expect(d.get("git_commit").?.string.len > 0);
    }
    for ([_][]const [:0]const u8{
        &.{ "metafs", "sys", "pool", "init", "--size", "512K", "--json" },
        &.{ "metafs", "sys", "pool", "init", "--size", "0G", "--json" },
        &.{ "metafs", "sys", "pool", "init", "--size", "255M", "--fs", "btrfs", "--json" },
        &.{ "metafs", "sys", "pool", "init", "--fs", "xfs", "--size", "299M", "--json" },
    }) |argv| {
        try expectCliErrorCode(gpa, &h, h.repo_root, argv, .usage_or_config, "INVALID_ARGUMENT");
    }
    if (builtin.os.tag != .linux) {
        try expectCliErrorCode(gpa, &h, h.repo_root, &.{ "metafs", "sys", "pool", "init", "--size", "512M", "--fs", "btrfs", "--dry-run", "--json" }, .usage_or_config, "POOL_LINUX_ONLY");
    } else {
        const r = try h.runCli(&.{ "metafs", "sys", "pool", "init", "--size", "512M", "--fs", "btrfs", "--dry-run", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        _ = try assertEffectsObjectKeys(j.value.object.get("effects").?);
    }

    // Pre-init `sys init --dry-run` creates ZERO `.metafs` directory on disk!
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--dry-run", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        _ = try assertEffectsObjectKeys(j.value.object.get("effects").?);
        try std.testing.expect(!h.fileExists(h.repo_root, ".metafs"));
    }

    // 3. Initialize repo, configure `exclude_dirs`/`warm_dirs` + host port slot (creating `resources.db`),
    //    discover from nested subdirectory, and verify `JSON_SCHEMA_V2` envelopes across read-only commands.
    try h.runCliOk(&.{ "metafs", "sys", "init", "--json" });
    try h.writeFile(
        h.repo_root,
        ".metafs/config.json",
        "{\"version\":2,\"exclude_dirs\":[\"build\"],\"warm_dirs\":[{\"path\":\"wcache\"}],\"slots\":{\"p\":{\"kind\":\"port\",\"scope\":\"host\"}}}",
    );
    const sub_dir = try Dir.path.join(gpa, &.{ h.repo_root, "nested", "cwd" });
    defer gpa.free(sub_dir);
    try Dir.cwd().createDirPath(h.io, sub_dir);

    var ws_work: []u8 = undefined;
    {
        const r = try h.runCliInDir(sub_dir, &.{ "metafs", "create", "cws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "create");
        ws_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(ws_work);
    try h.runCliOk(&.{ "metafs", "pin", "cws@base", "cpin", "--json" });

    const ReadOnlyCase = struct { cmd_name: []const u8, argv: []const [:0]const u8 };
    const ro_table = [_]ReadOnlyCase{
        .{ .cmd_name = "ls", .argv = &.{ "metafs", "ls", "--json" } },
        .{ .cmd_name = "show", .argv = &.{ "metafs", "show", "cws", "--json" } },
        .{ .cmd_name = "status", .argv = &.{ "metafs", "status", "cws", "--json" } },
        .{ .cmd_name = "log", .argv = &.{ "metafs", "log", "cws", "--json" } },
        .{ .cmd_name = "diff", .argv = &.{ "metafs", "diff", "cws", "--stat", "--json" } },
        .{ .cmd_name = "refs", .argv = &.{ "metafs", "refs", "--json" } },
        .{ .cmd_name = "ops", .argv = &.{ "metafs", "ops", "--json" } },
        .{ .cmd_name = "env", .argv = &.{ "metafs", "env", "cws", "--json" } },
        .{ .cmd_name = "leases", .argv = &.{ "metafs", "leases", "--json" } },
        .{ .cmd_name = "sys resources ls", .argv = &.{ "metafs", "sys", "resources", "ls", "--json" } },
        .{ .cmd_name = "sys doctor", .argv = &.{ "metafs", "sys", "doctor", "--json" } },
    };
    for (ro_table) |tc| {
        const r = try h.runCliInDir(sub_dir, tc.argv);
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        _ = try assertV2OkEnvelope(j.value, tc.cmd_name);
    }

    // 4. Strict Zero-Sidecar `--dry-run` Purity Matrix:
    //    Checkpoint `state.db` & `resources.db` (`TRUNCATE`), strip `-wal`/`-shm` & `locks/`, run every `--dry-run`
    //    command, and verify ZERO `-wal`/`-shm` sidecars, ZERO `locks/` dirs, ZERO phantom steps, and unchanged Git!
    const sdb_plain = try h.projectDbPath(gpa);
    defer gpa.free(sdb_plain);
    const sdb_z = try gpa.dupeZ(u8, sdb_plain);
    defer gpa.free(sdb_z);
    const rdb_plain = try h.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);

    var owner_tok: [:0]u8 = undefined;
    {
        const r_res = try h.runCli(&.{ "metafs", "sys", "resources", "ls", "--json" });
        defer r_res.deinit(gpa);
        var jr = try parseJsonTree(gpa, r_res.stdout);
        defer jr.deinit();
        const allocs = jr.value.object.get("data").?.object.get("allocations").?.array.items;
        owner_tok = try gpa.dupeZ(u8, allocs[0].object.get("owner_token").?.string);
    }
    defer gpa.free(owner_tok);

    var log_before_dry: usize = 0;
    {
        const rl = try h.runCli(&.{ "metafs", "log", "cws", "--limit", "100", "--json" });
        defer rl.deinit(gpa);
        var jl = try parseJsonTree(gpa, rl.stdout);
        defer jl.deinit();
        log_before_dry = jl.value.object.get("data").?.object.get("steps").?.array.items.len;
    }

    inline for (.{ sdb_z, rdb_z }, .{ sdb_plain, rdb_plain }) |dbz, dbp| {
        {
            var db = try store.Db.openFile(dbz);
            defer db.close();
            try db.exec("PRAGMA wal_checkpoint(TRUNCATE);");
        }
        const wp = try std.fmt.allocPrint(gpa, "{s}-wal", .{dbp});
        defer gpa.free(wp);
        const sp = try std.fmt.allocPrint(gpa, "{s}-shm", .{dbp});
        defer gpa.free(sp);
        Dir.cwd().deleteFile(h.io, wp) catch {};
        Dir.cwd().deleteFile(h.io, sp) catch {};
    }
    const repo_locks = try h.projectLocksDir(gpa);
    defer gpa.free(repo_locks);
    const host_locks = try h.resourcesLocksDir(gpa);
    defer gpa.free(host_locks);
    Dir.cwd().deleteTree(h.io, repo_locks) catch {};
    Dir.cwd().deleteTree(h.io, host_locks) catch {};

    var git_before_dry = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer git_before_dry.deinit(gpa);

    const dry_matrix = [_][]const [:0]const u8{
        &.{ "metafs", "sys", "init", "--dry-run", "--json" },
        &.{ "metafs", "create", "dry-new", "--dry-run", "--json" },
        &.{ "metafs", "fork", "cws", "dry-fork", "--dry-run", "--json" },
        &.{ "metafs", "snap", "cws", "-m", "dry", "--dry-run", "--json" },
        &.{ "metafs", "restore", "cws", "cws@base", "--dry-run", "--json" },
        &.{ "metafs", "export", "cws", "--branch", "metafs/dry", "-m", "dry", "--dry-run", "--json" },
        &.{ "metafs", "pin", "cws@base", "dry-pin", "--dry-run", "--json" },
        &.{ "metafs", "unpin", "cpin", "--dry-run", "--json" },
        &.{ "metafs", "exec", "cws", "--no-slot", "--dry-run", "--json", "--", "true" },
        &.{ "metafs", "try", "cws", "--no-slot", "--dry-run", "--json", "--", "true" },
        &.{ "metafs", "rm", "cws", "--dry-run", "--json" },
        &.{ "metafs", "sys", "gc", "--purge-warm-cache", "--dry-run", "--json" },
        &.{ "metafs", "sys", "warm", "cws", "--dry-run", "--json", "--", "true" },
        &.{ "metafs", "sys", "doctor", "--dry-run", "--json" },
        &.{ "metafs", "sys", "resources", "release", owner_tok, "--dry-run", "--json" },
    };
    for (dry_matrix) |argv| {
        const r = try h.runCli(argv);
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        try std.testing.expect(j.value.object.get("op_id").? == .null);
        _ = try assertEffectsObjectKeys(j.value.object.get("effects").?);
    }

    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, repo_locks, .{}));
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, host_locks, .{}));
    inline for (.{ sdb_plain, rdb_plain }) |dbp| {
        const wp = try std.fmt.allocPrint(gpa, "{s}-wal", .{dbp});
        defer gpa.free(wp);
        const sp = try std.fmt.allocPrint(gpa, "{s}-shm", .{dbp});
        defer gpa.free(sp);
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, wp, .{}));
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, sp, .{}));
    }
    {
        var git_after_dry = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
        defer git_after_dry.deinit(gpa);
        try git_before_dry.expectEqual(git_after_dry);

        const rl = try h.runCli(&.{ "metafs", "log", "cws", "--limit", "100", "--json" });
        defer rl.deinit(gpa);
        var jl = try parseJsonTree(gpa, rl.stdout);
        defer jl.deinit();
        try std.testing.expectEqual(log_before_dry, jl.value.object.get("data").?.object.get("steps").?.array.items.len);
    }

    // 5. `+120s` future-dated ephemeral artifact mtime clamp on real `restore --discard-changes`.
    try h.writeFile(ws_work, "build/out.ninja", "phony\n");
    const artifact_abs = try Dir.path.join(gpa, &.{ ws_work, "build/out.ninja" });
    defer gpa.free(artifact_abs);
    const future_ns: i128 = @as(i128, @intCast(Io.Clock.real.now(h.io).toNanoseconds())) + 120_000_000_000;
    try Dir.cwd().setTimestamps(h.io, artifact_abs, .{
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(future_ns)) },
    });
    try h.writeFile(ws_work, "src.txt", "v2-skew\n");
    try h.runCliOk(&.{ "metafs", "restore", "cws", "cws@base", "--discard-changes", "--json" });
    const st_art = try Dir.cwd().statFile(h.io, artifact_abs, .{ .follow_symlinks = false });
    try std.testing.expect(@as(i128, @intCast(st_art.mtime.toNanoseconds())) < future_ns - 30_000_000_000);

    try h.runCliOk(&.{ "metafs", "unpin", "cpin", "--json" });
    try h.runCliOk(&.{ "metafs", "rm", "cws", "--discard-unexported", "--json" });
    var final_host = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer final_host.deinit(gpa);
    try h.assertGlobalInvariants(final_host, .{});
}

test "E2E Git Barrier & Readonly Shim Matrix: two-layer .metafs barrier, ro-gitdir index immutability, and declarative allowlist/denylist capability matrix" {
    const gpa = std.testing.allocator;
    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin);

    var h = try Harness.init(gpa);
    defer h.deinit();

    // Local repo identity (without GIT_AUTHOR_*/GIT_COMMITTER_* env) honored on dirty-host `create`.
    try h.runGitOk(&.{ "config", "user.name", "RepoAuthor" });
    try h.runGitOk(&.{ "config", "user.email", "repo@example.com" });
    _ = h.env_map.swapRemove("GIT_AUTHOR_NAME");
    _ = h.env_map.swapRemove("GIT_AUTHOR_EMAIL");
    _ = h.env_map.swapRemove("GIT_COMMITTER_NAME");
    _ = h.env_map.swapRemove("GIT_COMMITTER_EMAIL");

    try h.writeFile(h.repo_root, "bin.dat", "\x00\x01\x02\x03\xff");
    try h.runGitOk(&.{ "add", "bin.dat" });
    try h.runGitOk(&.{ "commit", "-m", "add binary" });

    try h.runCliOk(&.{ "metafs", "sys", "init", "--json" });

    try h.writeFile(h.repo_root, "src.txt", "dirty-identity\n");
    var ws_work: []u8 = undefined;
    var index_path: []u8 = undefined;
    var ro_gitdir_path: []u8 = undefined;
    var base_sha: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "shim-ws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "create");
        ws_work = try gpa.dupe(u8, d.get("work_path").?.string);
        base_sha = try gpa.dupe(u8, d.get("base_commit_sha").?.string);

        const rs = try h.runCli(&.{ "metafs", "status", "shim-ws", "--json" });
        defer rs.deinit(gpa);
        var js = try parseJsonTree(gpa, rs.stdout);
        defer js.deinit();
        const sd = try assertV2OkEnvelope(js.value, "status");
        index_path = try gpa.dupe(u8, sd.get("index_path").?.string);
        ro_gitdir_path = try gpa.dupe(u8, sd.get("ro_gitdir_path").?.string);
    }
    defer gpa.free(ws_work);
    defer gpa.free(index_path);
    defer gpa.free(ro_gitdir_path);
    defer gpa.free(base_sha);

    {
        var log_r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "show", "-s", "--format=%an<%ae>", base_sha }, true);
        defer log_r.deinit(gpa);
        try std.testing.expectEqualStrings("RepoAuthor<repo@example.com>", std.mem.trim(u8, log_r.stdout, " \t\r\n"));
        try h.runGitOk(&.{ "checkout", "--", "src.txt" });
    }

    // 1. Two-layer Git barrier survives host `git clean -fdx`, `ro-gitdir/HEAD` is `0o444`, and raw `git` in `work/` exits 128.
    const repo_store = try h.repoStorePath(gpa);
    defer gpa.free(repo_store);
    {
        try h.runGitOk(&.{ "clean", "-fdx" });
        try std.testing.expect(h.fileExists(repo_store, "state.db") and h.fileExists(ws_work, "src.txt"));
        var g2 = try git.runGitInCwd(gpa, h.io, ws_work, &.{"status"}, false);
        defer g2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 128), g2.exit_code);

        const ro_head = try Dir.path.join(gpa, &.{ ro_gitdir_path, "HEAD" });
        defer gpa.free(ro_head);
        const st = try Dir.cwd().statFile(h.io, ro_head, .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(u32, 0o444), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    }

    // 2. `--git-shim=off` scrubs `GIT_DIR`, sets `GIT_CEILING_DIRECTORIES`, and (under Wave 3) injects zero `METAFS_ZIG_SHIM_*` vars.
    {
        const repo_git = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
        defer gpa.free(repo_git);
        var gd_env = try h.env_map.clone(gpa);
        defer gd_env.deinit();
        try gd_env.put("GIT_DIR", repo_git);
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &gd_env, &.{
            "exec",                                                                                                                                    "shim-ws", "--no-slot", "--git-shim=off", "--", "sh", "-c",
            "printf 'GD=%s\\nZSHIM=%s\\n' \"${GIT_DIR-UNSET}\" \"${METAFS_ZIG_SHIM_DIR-UNSET}\"; git rev-parse --show-toplevel 2>/dev/null || exit 0",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "GD=UNSET") != null);
        if (oracle.enforce_wave3_cli_contracts) {
            try std.testing.expect(std.mem.indexOf(u8, r.stdout, "ZSHIM=UNSET") != null);
        }
    }

    // 3. Touch text & binary files, snapshot external `index` bytes+mtime, and run the full declarative
    //    `--git-shim=readonly` Allowlist (exit 0) / Denylist (exit 126 + stderr message) matrix!
    try h.writeFile(ws_work, "src.txt", "v1-shim-edit\n");
    try h.writeFile(ws_work, "sub/nested.txt", "sub-file\n");
    const bin_abs = try Dir.path.join(gpa, &.{ ws_work, "bin.dat" });
    defer gpa.free(bin_abs);
    {
        const st = try Dir.cwd().statFile(h.io, bin_abs, .{ .follow_symlinks = false });
        try Dir.cwd().setTimestamps(h.io, bin_abs, .{
            .access_timestamp = .unchanged,
            .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(@as(i128, @intCast(st.mtime.toNanoseconds())) + 5_000_000_000)) },
        });
    }

    const idx_before = try snapshotFileBytesAndMtime(gpa, h.io, index_path);
    defer gpa.free(idx_before.bytes);
    var host_base = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_base.deinit(gpa);

    const deny_out_file = try Dir.path.join(gpa, &.{ h.metafs_home, "shim_should_not_exist.patch" });
    defer gpa.free(deny_out_file);

    const matrix_script = try std.fmt.allocPrint(gpa,
        \\set -eu
        \\test -z "${{GIT_DIR+x}}"
        \\test -z "${{GIT_WORK_TREE+x}}"
        \\test -z "${{GIT_INDEX_FILE+x}}"
        \\expect_ok() {{
        \\  "$@" >/dev/null
        \\}}
        \\expect_126() {{
        \\  set +e
        \\  err_out="$("$@" 2>&1 >/dev/null)"
        \\  rc=$?
        \\  set -e
        \\  if [ "$rc" -ne 126 ] || [ -z "$err_out" ]; then
        \\    printf 'EXPECTED_126_FAILED rc=%d cmd=%s err=%s\n' "$rc" "$*" "$err_out" >&2
        \\    exit 1
        \\  fi
        \\}}
        \\# Read-only allowlist (exit 0)
        \\expect_ok git --version
        \\expect_ok git status --short
        \\expect_ok git diff --stat
        \\expect_ok git --no-pager diff
        \\expect_ok git log -n 1 --oneline
        \\expect_ok git show -s --oneline HEAD
        \\expect_ok git rev-parse --show-toplevel
        \\expect_ok git ls-files
        \\expect_ok git ls-tree HEAD
        \\expect_ok git cat-file -t HEAD
        \\expect_ok git for-each-ref
        \\expect_ok git grep v1-shim-edit
        \\expect_ok git blame bin.dat
        \\expect_ok git check-ignore .env.local
        \\expect_ok git rev-list -n 1 HEAD
        \\expect_ok git diff-tree --no-commit-id --name-only -r HEAD
        \\expect_ok git -C sub rev-parse --show-prefix
        \\# Mutating subcommands & dangerous flags denylist (exit 126)
        \\expect_126 git add src.txt
        \\expect_126 git commit --allow-empty -m nope
        \\expect_126 git checkout -b evil
        \\expect_126 git reset --hard
        \\expect_126 git clean -fd
        \\expect_126 git branch evil
        \\expect_126 git tag evil
        \\expect_126 git update-ref refs/heads/evil HEAD
        \\expect_126 git gc
        \\expect_126 git stash
        \\expect_126 git diff --output='{s}'
        \\expect_126 git diff --ext-diff
        \\expect_126 git show --output='{s}' HEAD
        \\expect_126 git log -n 1 --output='{s}'
        \\expect_126 git diff --no-index bin.dat src.txt
        \\expect_126 git --git-dir=.git status
        \\expect_126 git --work-tree=. status
        \\expect_126 git -c alias.st=!true status
    , .{ deny_out_file, deny_out_file, deny_out_file });
    defer gpa.free(matrix_script);

    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
            "exec", "shim-ws", "--no-slot", "--git-shim=readonly", "--", "/bin/sh", "-c", matrix_script,
        });
        defer r.deinit(gpa);
        if (r.exit_code != 0) {
            std.debug.print("SHIM MATRIX FAILED (rc={d}):\nstdout={s}\nstderr={s}\n", .{ r.exit_code, r.stdout, r.stderr });
        }
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, deny_out_file, .{}));

    // External workspace `index` bytes & mtime MUST remain 100% untouched after all readonly git calls!
    const idx_after = try snapshotFileBytesAndMtime(gpa, h.io, index_path);
    defer gpa.free(idx_after.bytes);
    try std.testing.expectEqualSlices(u8, idx_before.bytes, idx_after.bytes);
    try std.testing.expectEqual(idx_before.mtime_ns, idx_after.mtime_ns);
    try std.testing.expect(!h.fileExists(ws_work, ".git"));

    try h.runCliOk(&.{ "metafs", "rm", "shim-ws", "--discard-unexported", "--json" });
    try h.assertGlobalInvariants(host_base, .{});
    _ = cli;
}
