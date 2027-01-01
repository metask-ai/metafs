//! Consolidated E2E git-shim, two-layer Git barrier, ro-gitdir, UTF-8 JSON sanitization, and commit identity tests.
//! Consolidates legacy E2E 31, 32, 35, 36, 47 (ro-gitdir), 53 (A), 59 (git-shim=off), 60.

const std = @import("std");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const cow = @import("cow");
const hmod = @import("harness.zig");
const Harness = hmod.Harness;
const HostGitSnapshot = hmod.HostGitSnapshot;
const parseJsonTree = hmod.parseJsonTree;
const runMetafsSubproc = hmod.runMetafsSubproc;
const snapshotFileBytesAndMtime = hmod.snapshotFileBytesAndMtime;
const Io = std.Io;
const Dir = Io.Dir;

test "E2E Git Shim & Barrier: two-layer barrier, ro-gitdir, readonly happy path, adversarial exit 126, and UTF-8/identity" {
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    // Configure local repo identity and strip GIT_AUTHOR_*/GIT_COMMITTER_* env to verify E2E 60 repo git identity.
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "user.name", "LocalAuthor" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "user.email", "local@example.com" }, false);
        defer r2.deinit(gpa);
    }
    _ = h.env_map.swapRemove("GIT_AUTHOR_NAME");
    _ = h.env_map.swapRemove("GIT_AUTHOR_EMAIL");
    _ = h.env_map.swapRemove("GIT_COMMITTER_NAME");
    _ = h.env_map.swapRemove("GIT_COMMITTER_EMAIL");

    // Add binary file for touched-binary index invariance under ro-gitdir.
    try h.writeFile(h.repo_root, "bin.dat", "\x00\x01\x02\x03\xff");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "bin.dat" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "add bin",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "sys", "init", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    // Dirty host so create mints a dirty base commit honoring repo user.name/user.email (E2E 60).
    try h.writeFile(h.repo_root, "src.txt", "dirty-id\n");
    var ws_id: []u8 = undefined;
    var ws_work: []u8 = undefined;
    var base_sha: []u8 = undefined;
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "shim-ws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        ws_id = try gpa.dupe(u8, d.get("node_id").?.string);
        ws_work = try gpa.dupe(u8, d.get("work_path").?.string);
        base_sha = try gpa.dupe(u8, d.get("base_commit_sha").?.string);
    }
    defer gpa.free(ws_id);
    defer gpa.free(ws_work);
    defer gpa.free(base_sha);
    {
        var log_r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "show", "-s", "--format=%an<%ae>", base_sha }, true);
        defer log_r.deinit(gpa);
        try std.testing.expectEqualStrings("LocalAuthor<local@example.com>", std.mem.trim(u8, log_r.stdout, " \t\r\n"));
    }

    // Clean host edit back to committed v0 so HostGitSnapshot stays fixed from here onward.
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "checkout", "--", "src.txt" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    // 1. Two-layer Git barrier survives `git clean -fdx`; Layer-1 is non-bare without wildcard `.gitignore`, Layer-2 exits 128 in `work/` (E2E 53 A).
    const repo_store = try h.repoStorePath(gpa);
    defer gpa.free(repo_store);
    try std.testing.expect(std.mem.startsWith(u8, ws_work, repo_store));
    {
        var gc = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "clean", "-fdx" }, false);
        defer gc.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), gc.exit_code);
    }
    try std.testing.expect(h.fileExists(repo_store, "state.db") and h.fileExists(ws_work, "src.txt"));
    try std.testing.expect(!h.fileExists(repo_store, ".gitignore"));
    {
        var g1 = try git.runGitInCwd(gpa, h.io, repo_store, &.{ "rev-parse", "--show-toplevel" }, false);
        defer g1.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), g1.exit_code);
        try std.testing.expectEqualStrings(repo_store, std.mem.trim(u8, g1.stdout, " \t\r\n"));
        var g1d = try git.runGitInCwd(gpa, h.io, repo_store, &.{ "rev-parse", "--git-dir" }, false);
        defer g1d.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), g1d.exit_code);
        const gd_trim = std.mem.trim(u8, g1d.stdout, " \t\r\n");
        const want_gd = try Dir.path.join(gpa, &.{ repo_store, ".git" });
        defer gpa.free(want_gd);
        try std.testing.expect(std.mem.eql(u8, gd_trim, ".git") or std.mem.eql(u8, gd_trim, want_gd));
        var g2 = try git.runGitInCwd(gpa, h.io, ws_work, &.{"status"}, false);
        defer g2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 128), g2.exit_code);
    }

    // 2. Default-off & `--git-shim=off` ceiling + GIT_DIR scrub (E2E 31, 59).
    var off_env = try h.env_map.clone(gpa);
    defer off_env.deinit();
    try off_env.put("GIT_CEILING_DIRECTORIES", h.metafs_home);
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &off_env, &.{ "exec", "shim-ws", "--", "sh", "-c", "git status" });
        defer r.deinit(gpa);
        try std.testing.expect(r.exit_code != 0);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "not a git repository") != null);
        try std.testing.expect(!h.fileExists(ws_work, ".git"));
        try std.testing.expect(!h.fileExists(h.metafs_home, "shims"));
    }
    {
        const repo_git = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
        defer gpa.free(repo_git);
        var gd_env = try h.env_map.clone(gpa);
        defer gd_env.deinit();
        try gd_env.put("GIT_DIR", repo_git);
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &gd_env, &.{
            "exec",                                                                                                                 "shim-ws", "--no-slot", "--git-shim=off", "--", "sh", "-c",
            "printf 'GD=%s\\nCEIL=%s\\n' \"${GIT_DIR-UNSET}\" \"${GIT_CEILING_DIRECTORIES-UNSET}\"; git rev-parse --show-toplevel",
        });
        defer r.deinit(gpa);
        try std.testing.expect(r.exit_code != 0);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "GD=UNSET") != null);
        const want_ceil = try std.fmt.allocPrint(gpa, "CEIL={s}", .{Dir.path.dirname(ws_work).?});
        defer gpa.free(want_ceil);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, want_ceil) != null);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "shim-ws", "--dry-run", "--git-shim=readonly", "--json", "--", "git", "status" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqualStrings("readonly", j.value.object.get("data").?.object.get("git_shim").?.string);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "env", "shim-ws", "--git-shim=rw", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), r.exit_code);
    }

    const db_plain = try h.projectDbPath(gpa);
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    var db = try store.Db.openFile(db_z);
    defer db.close();
    var node_rec = (try h.getHydratedWs(gpa, &db, ws_id)).?;
    defer node_rec.deinit(gpa);
    const index_path = node_rec.index_path;
    const index_lock_path = try std.fmt.allocPrint(gpa, "{s}.lock", .{index_path});
    defer gpa.free(index_lock_path);

    // 3. Touched text & binary file index immutability + readonly happy path (E2E 31, 35, 47).
    const src_abs = try Dir.path.join(gpa, &.{ ws_work, "src.txt" });
    defer gpa.free(src_abs);
    const bin_abs = try Dir.path.join(gpa, &.{ ws_work, "bin.dat" });
    defer gpa.free(bin_abs);
    for ([_][]const u8{ src_abs, bin_abs }) |p| {
        const st = try Dir.cwd().statFile(h.io, p, .{ .follow_symlinks = false });
        try Dir.cwd().setTimestamps(h.io, p, .{
            .access_timestamp = .unchanged,
            .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(@as(i128, @intCast(st.mtime.toNanoseconds())) + 5_000_000_000)) },
        });
    }
    try h.writeFile(ws_work, "src.txt", "v1-shim\n");
    try h.writeFile(ws_work, "sub/note.txt", "nested\n");

    const idx_before = try snapshotFileBytesAndMtime(gpa, h.io, index_path);
    defer gpa.free(idx_before.bytes);
    var host_before = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_before.deinit(gpa);

    var ro_env = try h.env_map.clone(gpa);
    defer ro_env.deinit();
    try ro_env.put("EXPECTED_WT", ws_work);
    {
        const ro_script =
            \\set -eu
            \\test -z "${GIT_DIR+x}"
            \\test -z "${GIT_WORK_TREE+x}"
            \\test -z "${GIT_INDEX_FILE+x}"
            \\TOP="$(git rev-parse --show-toplevel)"
            \\test "$TOP" = "$EXPECTED_WT"
            \\git status --short | grep -q "M src.txt"
            \\git diff | grep -q "v1-shim"
            \\git log -n 5 --oneline | grep -q "initial"
            \\git show --stat HEAD | grep -q "src.txt"
            \\git ls-files | grep -q "src.txt"
            \\git blame src.txt | grep -q "v1-shim"
            \\git grep v1-shim | grep -q "src.txt"
            \\git branch --show-current >/dev/null
            \\(cd sub && test "$(git rev-parse --show-toplevel)" = "$EXPECTED_WT" && git status --short >/dev/null)
            \\sh -c 'sh -c "git rev-parse --show-toplevel"' | grep -Fxq "$EXPECTED_WT"
        ;
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &ro_env, &.{ "exec", "shim-ws", "--git-shim=readonly", "--", "sh", "-c", ro_script });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    // 4. Adversarial security matrix (E2E 32).
    const sibling_evil = try std.fmt.allocPrint(gpa, "{s}-evil", .{ws_work});
    defer gpa.free(sibling_evil);
    try Dir.cwd().createDirPath(h.io, sibling_evil);
    const host_git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(host_git_dir);
    const diff_out_path = try Dir.path.join(gpa, &.{ h.metafs_home, "evil.diff" });
    defer gpa.free(diff_out_path);

    const static_blocked = [_][]const u8{
        "git commit -m evil",                  "git add src.txt",                      "git checkout -- src.txt",           "git switch main",
        "git reset --hard",                    "git clean -fdx",                       "git push origin main",              "git pull",
        "git merge HEAD",                      "git rebase HEAD",                      "git stash",                         "git branch evil-branch",
        "git branch -D main",                  "git tag v999",                         "git gc",                            "git worktree list",
        "git config --local user.name evil",   "git remote add x y",                   "git -c user.name=x commit -m evil", "git -c core.hooksPath=/tmp status",
        "git --no-pager reset --hard",         "git diff --ext-diff",                  "git diff --textconv",               "git log --textconv -n 1",
        "git show --textconv HEAD",            "git diff-tree --textconv HEAD",        "git blame --textconv src.txt",      "git diff --no-index src.txt src.txt",
        "git grep -O sh a",                    "git grep -nOsh a",                     "git grep -iOsh a",                  "git grep -e adv -nOsh",
        "git grep --op=sh adv",                "git grep --open-files=sh adv",         "git grep --no-ind adv",             "git grep --textconv adv",
        "git grep --textc adv",                "git cat-file --textconv HEAD:src.txt", "git cat-file --text HEAD:src.txt",  "git cat-file --t HEAD:src.txt",
        "git cat-file --filters HEAD:src.txt", "git status -v",                        "git status -vv",                    "git status -sv",
        "git status --verbose",                "git status --help",                    "git diff --help",                   "git log --help",
    };
    for (static_blocked) |cmd_str| {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "shim-ws", "--git-shim=readonly", "--", "sh", "-c", cmd_str });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 126), r.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "metafs snap") != null);
    }
    const dynamic_blocked = [_][]const u8{
        try std.fmt.allocPrint(gpa, "git -C '{s}' commit -m evil", .{h.repo_root}),
        try std.fmt.allocPrint(gpa, "git -C '{s}' status", .{h.repo_root}),
        try std.fmt.allocPrint(gpa, "git --git-dir='{s}' status", .{host_git_dir}),
        try std.fmt.allocPrint(gpa, "git --work-tree='{s}' status", .{h.repo_root}),
        try std.fmt.allocPrint(gpa, "git diff --output='{s}'", .{diff_out_path}),
        try std.fmt.allocPrint(gpa, "git diff -S -- --output='{s}'", .{diff_out_path}),
        try std.fmt.allocPrint(gpa, "git log --tags --output='{s}'", .{diff_out_path}),
        try std.fmt.allocPrint(gpa, "git log --pretty --output='{s}'", .{diff_out_path}),
        try std.fmt.allocPrint(gpa, "git shortlog --committer --output='{s}' HEAD", .{diff_out_path}),
        try std.fmt.allocPrint(gpa, "git grep -e -- -Osh", .{}),
        try std.fmt.allocPrint(gpa, "git rev-list --output='{s}' HEAD", .{diff_out_path}),
        try std.fmt.allocPrint(gpa, "git shortlog --output='{s}' HEAD", .{diff_out_path}),
        try std.fmt.allocPrint(gpa, "cd '{s}' && git status", .{h.repo_root}),
        try std.fmt.allocPrint(gpa, "cd '{s}' && git status", .{sibling_evil}),
    };
    defer for (dynamic_blocked) |s| gpa.free(s);
    for (dynamic_blocked) |cmd_str| {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "shim-ws", "--git-shim=readonly", "--", "sh", "-c", cmd_str });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 126), r.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "metafs snap") != null);
    }
    // Allowed `cat-file --filter=<spec>` & attacker env scrub (GIT_*, PAGER, MANPAGER, BROWSER).
    const pager_marker = try Dir.path.join(gpa, &.{ h.metafs_home, "pager_ran" });
    defer gpa.free(pager_marker);
    const inject_cmd = try std.fmt.allocPrint(
        gpa,
        "set -eu\nprintf '' | git cat-file --filter=blob:none --batch-check\nTOP=\"$(GIT_DIR='{s}' GIT_WORK_TREE='{s}' GIT_OPTIONAL_LOCKS=1 git rev-parse --show-toplevel)\"\ntest \"$TOP\" = '{s}'\nGIT_DIR='{s}' GIT_WORK_TREE='{s}' GIT_OPTIONAL_LOCKS=1 git status --short | grep -q 'M src.txt'\nPAGER='sh -c \"touch {s}\"' MANPAGER='sh -c \"touch {s}\"' BROWSER='sh -c \"touch {s}\"' git log -n 1 >/dev/null\n",
        .{ host_git_dir, h.repo_root, ws_work, host_git_dir, h.repo_root, pager_marker, pager_marker, pager_marker },
    );
    defer gpa.free(inject_cmd);
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "shim-ws", "--git-shim=readonly", "--", "sh", "-c", inject_cmd });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    // Issue 3D-1: separate-argument value flags (`-e --output`, `-S --help`, `--grep --ext-diff`) and post-`--` pathspecs succeed (never exit 126).
    {
        const val_arg_cmd = try std.fmt.allocPrint(
            gpa,
            \\set -eu
            \\rc=0; git grep -e --output src.txt || rc=$?; test "$rc" -ne 126
            \\rc=0; git grep -e --help src.txt || rc=$?; test "$rc" -ne 126
            \\rc=0; git grep --threads 2 --max-depth 1 -e --textconv src.txt || rc=$?; test "$rc" -ne 126
            \\git log -S --output -n 1 >/dev/null
            \\git log --grep --ext-diff --author --output -n 1 >/dev/null
            \\rc=0; git log -S --help -n 1 >/dev/null 2>&1 || rc=$?; test "$rc" -ne 126
            \\git diff -- --output='{s}' >/dev/null
            \\
        ,
            .{diff_out_path},
        );
        defer gpa.free(val_arg_cmd);
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "shim-ws", "--no-slot", "--git-shim=readonly", "--", "sh", "-c", val_arg_cmd });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    try std.testing.expect(Dir.cwd().statFile(h.io, diff_out_path, .{ .follow_symlinks = false }) == error.FileNotFound);
    try std.testing.expect(Dir.cwd().statFile(h.io, pager_marker, .{ .follow_symlinks = false }) == error.FileNotFound);
    try std.testing.expect(!h.fileExists(ws_work, ".git"));
    try std.testing.expect(Dir.cwd().statFile(h.io, index_lock_path, .{ .follow_symlinks = false }) == error.FileNotFound);
    const idx_after = try snapshotFileBytesAndMtime(gpa, h.io, index_path);
    defer gpa.free(idx_after.bytes);
    try std.testing.expectEqualSlices(u8, idx_before.bytes, idx_after.bytes);
    try std.testing.expectEqual(idx_before.mtime_ns, idx_after.mtime_ns);
    var host_after = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_after.deinit(gpa);
    try host_before.expectEqual(host_after);

    // 5. Internal git skips shim exe even when METAFS_GIT_SHIM_* unset (E2E 36 / Item F) + snap identity (E2E 60).
    const shim_dir = try Dir.path.join(gpa, &.{ repo_store, "shims", "readonly" });
    defer gpa.free(shim_dir);
    var env_r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "env", "shim-ws", "--git-shim=readonly", "--json" });
    defer env_r.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), env_r.exit_code);
    var ej = try parseJsonTree(gpa, env_r.stdout);
    defer ej.deinit();
    const shim_env = ej.value.object.get("data").?.object.get("env").?.object;
    const ro_dir = shim_env.get("METAFS_GIT_SHIM_GIT_DIR").?.string;
    const shim_prefix = try std.fmt.allocPrint(gpa, "{s}:", .{shim_dir});
    defer gpa.free(shim_prefix);
    try std.testing.expect(std.mem.startsWith(u8, shim_env.get("PATH").?.string, shim_prefix));

    var poisoned_env = try h.env_map.clone(gpa);
    defer poisoned_env.deinit();
    for ([_][]const u8{ "METAFS_GIT_SHIM_MODE", "METAFS_GIT_SHIM_DIR", "METAFS_GIT_SHIM_REAL_GIT", "METAFS_GIT_SHIM_WORK_TREE", "METAFS_GIT_SHIM_GIT_DIR", "METAFS_GIT_SHIM_INDEX_FILE" }) |k| {
        _ = poisoned_env.swapRemove(k);
    }
    const poisoned_path = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ shim_dir, poisoned_env.get("PATH") orelse "/usr/bin:/bin" });
    defer gpa.free(poisoned_path);
    try poisoned_env.put("PATH", poisoned_path);
    var snap_sha: []u8 = undefined;
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &poisoned_env, &.{ "snap", "shim-ws", "-m", "after-unset", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        snap_sha = try gpa.dupe(u8, j.value.object.get("data").?.object.get("git_commit_sha").?.string);
    }
    defer gpa.free(snap_sha);
    {
        var log_r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "show", "-s", "--format=%an<%ae>", snap_sha }, true);
        defer log_r.deinit(gpa);
        try std.testing.expectEqualStrings("LocalAuthor<local@example.com>", std.mem.trim(u8, log_r.stdout, " \t\r\n"));
    }

    // 6. emitErrorDry preserves dry_run: true, invalid UTF-8 commit message sanitized to U+FFFD, git-shim multi-info & symlinked ro-gitdir (E2E 60).
    try h.writeFile(ws_work, "src.txt", "dirty-for-dry\n");
    {
        const r = try h.runCli(&.{ "metafs", "restore", "shim-ws", "shim-ws@base", "--dry-run", "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.state_conflict, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("dry_run").?.bool);
        try std.testing.expectEqualStrings("DIRTY_WORKTREE", j.value.object.get("error").?.object.get("code").?.string);
    }
    {
        const base_tree = try git.resolveTreeSha(gpa, h.io, host_git_dir, git.parseShaHex(base_sha).?, &h.env_map);
        const raw_commit = try std.fmt.allocPrint(gpa, "tree {s}\nauthor LocalAuthor <local@example.com> 1700000000 +0000\ncommitter LocalAuthor <local@example.com> 1700000000 +0000\n\nmsg-\xff\xfe-end\n", .{base_tree});
        defer gpa.free(raw_commit);
        var ho = try git.runBareGitWithStdin(gpa, h.io, host_git_dir, &.{ "hash-object", "-t", "commit", "-w", "--stdin" }, raw_commit, false, &h.env_map);
        defer ho.deinit(gpa);
        const bad_snap_sha = try gpa.dupeZ(u8, std.mem.trim(u8, ho.stdout, " \t\r\n"));
        defer gpa.free(bad_snap_sha);
        const r = try h.runCli(&.{ "metafs", "show", bad_snap_sha, "--json" });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expect(std.unicode.utf8ValidateSlice(r.stdout));
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(std.mem.indexOf(u8, j.value.object.get("data").?.object.get("message").?.string, "\xef\xbf\xbd") != null);
    }

    // ro-gitdir perms, `--version --help` 126, symlinked ro-gitdir 126, deleted HEAD 126, host branch switch isolation (E2E 47, 60).
    const node_dir = Dir.path.dirname(ws_work).?;
    const ro_head = try Dir.path.join(gpa, &.{ ro_dir, "HEAD" });
    defer gpa.free(ro_head);
    const ro_common = try Dir.path.join(gpa, &.{ ro_dir, "commondir" });
    defer gpa.free(ro_common);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), (try Dir.cwd().statFile(h.io, ro_dir, .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), (try Dir.cwd().statFile(h.io, ro_head, .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), (try Dir.cwd().statFile(h.io, ro_common, .{})).permissions.toMode() & 0o777);
    {
        const shim_bin = try Dir.path.join(gpa, &.{ shim_dir, "git" });
        defer gpa.free(shim_bin);
        var senv = std.process.Environ.Map.init(gpa);
        defer senv.deinit();
        var sit = shim_env.iterator();
        while (sit.next()) |kv| {
            if (kv.value_ptr.* == .string) try senv.put(kv.key_ptr.*, kv.value_ptr.*.string);
        }
        var ok_r = try runMetafsSubproc(gpa, h.io, shim_bin, ws_work, &senv, &.{ "rev-parse", "HEAD" });
        defer ok_r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ok_r.exit_code);
        var bad_multi = try runMetafsSubproc(gpa, h.io, shim_bin, ws_work, &senv, &.{ "--version", "--help" });
        defer bad_multi.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 126), bad_multi.exit_code);
        const ro_sym = try Dir.path.join(gpa, &.{ node_dir, "ro-gitdir-sym" });
        defer gpa.free(ro_sym);
        try Dir.cwd().symLink(h.io, ro_dir, ro_sym, .{ .is_directory = true });
        try senv.put("METAFS_GIT_SHIM_GIT_DIR", ro_sym);
        var bad_sym = try runMetafsSubproc(gpa, h.io, shim_bin, ws_work, &senv, &.{ "rev-parse", "HEAD" });
        defer bad_sym.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 126), bad_sym.exit_code);
        try senv.put("METAFS_GIT_SHIM_GIT_DIR", ro_dir);
        try Dir.cwd().deleteFile(h.io, ro_head);
        var bad_head = try runMetafsSubproc(gpa, h.io, shim_bin, ws_work, &senv, &.{"status"});
        defer bad_head.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 126), bad_head.exit_code);
    }

    // 7. `--format sh` eval, config override (`git_shim: readonly`), diff.external/textconv neutralization (E2E 31).
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "env", "shim-ws", "--git-shim=readonly", "--format", "sh" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        const eval_script = try std.fmt.allocPrint(gpa, "set -eu\n{s}\ntest \"$(git rev-parse --show-toplevel)\" = \"{s}\"\nset +e\ngit commit -m nope >/dev/null 2>&1\nrc=$?\ntest \"$rc\" -eq 126\n", .{ r.stdout, ws_work });
        defer gpa.free(eval_script);
        const sh_res = try std.process.run(gpa, h.io, .{ .argv = &.{ "sh", "-c", eval_script }, .cwd = .{ .path = ws_work }, .environ_map = &h.env_map });
        defer gpa.free(sh_res.stdout);
        defer gpa.free(sh_res.stderr);
        try std.testing.expect(sh_res.term == .exited and sh_res.term.exited == 0);
    }
    try h.writeFile(h.repo_root, ".metafs.json", "{\"git_shim\":\"readonly\"}\n");
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "cfg-shim", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "cfg-shim", "--", "git", "rev-parse", "--show-toplevel" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &off_env, &.{ "exec", "cfg-shim", "--git-shim=off", "--", "git", "status" });
        defer r.deinit(gpa);
        try std.testing.expect(r.exit_code != 0);
    }
    try h.writeFile(h.repo_root, ".metafs.json", "{\"git_shim\":\"invalid\"}\n");
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "bad-shim", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), r.exit_code);
    }
    {
        const cfg_p = try Dir.path.join(gpa, &.{ h.repo_root, ".metafs.json" });
        defer gpa.free(cfg_p);
        Dir.cwd().deleteFile(h.io, cfg_p) catch {};
    }
    const ext_marker = try Dir.path.join(gpa, &.{ h.metafs_home, "ext_diff_ran" });
    defer gpa.free(ext_marker);
    const tc_marker = try Dir.path.join(gpa, &.{ h.metafs_home, "textconv_ran" });
    defer gpa.free(tc_marker);
    const ext_script = try Dir.path.join(gpa, &.{ h.metafs_home, "evil_ext_diff.sh" });
    defer gpa.free(ext_script);
    const tc_script = try Dir.path.join(gpa, &.{ h.metafs_home, "evil_textconv.sh" });
    defer gpa.free(tc_script);
    const eb = try std.fmt.allocPrint(gpa, "#!/bin/sh\necho ran > '{s}'\nexit 0\n", .{ext_marker});
    defer gpa.free(eb);
    const tb = try std.fmt.allocPrint(gpa, "#!/bin/sh\necho ran > '{s}'\ncat \"$1\"\n", .{tc_marker});
    defer gpa.free(tb);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = ext_script, .data = eb });
    try Dir.cwd().writeFile(h.io, .{ .sub_path = tc_script, .data = tb });
    const ez = try gpa.dupeZ(u8, ext_script);
    defer gpa.free(ez);
    const tz = try gpa.dupeZ(u8, tc_script);
    defer gpa.free(tz);
    _ = std.c.chmod(ez.ptr, 0o755);
    _ = std.c.chmod(tz.ptr, 0o755);
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "diff.external", ext_script }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "diff.evild.textconv", tc_script }, false);
        defer r2.deinit(gpa);
    }
    try h.writeFile(ws_work, ".gitattributes", "*.txt diff=evild\n");
    for ([_][]const u8{ "git diff", "git log -p -n 1", "git show HEAD", "git diff-tree -p HEAD", "git blame src.txt", "git grep -eFOO src.txt || test $? -eq 1", "git grep -neFOO src.txt || test $? -eq 1" }) |cmd_str| {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "shim-ws", "--git-shim=readonly", "--", "sh", "-c", cmd_str });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    try std.testing.expect(Dir.cwd().statFile(h.io, ext_marker, .{ .follow_symlinks = false }) == error.FileNotFound);
    try std.testing.expect(Dir.cwd().statFile(h.io, tc_marker, .{ .follow_symlinks = false }) == error.FileNotFound);

    // 8. --relative-paths linked worktree ro-gitdir (E2E 47) + host switch isolation + rm cleanup + removeSubtree barrier (E2E 53 A).
    const parent_dir = Dir.path.dirname(h.repo_root).?;
    const rel_wt = try Dir.path.join(gpa, &.{ parent_dir, "rel_wt" });
    defer gpa.free(rel_wt);
    {
        var r = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "worktree", "add", "--relative-paths", "-b", "rel-branch", rel_wt, "HEAD" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    defer {
        if (git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "worktree", "remove", "--force", rel_wt }, false)) |rv| {
            var r = rv;
            r.deinit(gpa);
        } else |_| {}
    }
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, rel_wt, &h.env_map, &.{ "sys", "init", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var r2 = try runMetafsSubproc(gpa, h.io, test_bin, rel_wt, &h.env_map, &.{ "create", "rel-ws", "--json" });
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
        var r3 = try runMetafsSubproc(gpa, h.io, test_bin, rel_wt, &h.env_map, &.{ "exec", "rel-ws", "--no-slot", "--git-shim=readonly", "--", "sh", "-c", "git rev-parse HEAD && git status --short && git ls-files | grep -q src.txt" });
        defer r3.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r3.exit_code);
        var r4 = try runMetafsSubproc(gpa, h.io, test_bin, rel_wt, &h.env_map, &.{ "rm", "rel-ws", "--json" });
        defer r4.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r4.exit_code);
    }
    // `rm` cleans up ro-gitdir/, and `removeSubtree` removes repo with barrier with zero EACCES.
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "rm", "shim-ws", "--discard-unexported", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    try std.testing.expect(!h.fileExists(node_dir, "ro-gitdir"));
    try cow.removeSubtree(parent_dir, Dir.path.basename(h.repo_root));
    try std.testing.expect(!h.fileExists(parent_dir, Dir.path.basename(h.repo_root)));
}

test "E2E Git Shim -C chaining & nested Cargo build.rs/package compatibility" {
    const gpa = std.testing.allocator;
    const test_bin_c = std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin;
    const test_bin = std.mem.span(test_bin_c);

    var h = try Harness.init(gpa);
    defer h.deinit();

    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "sys", "init", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    var ws_work: []u8 = undefined;
    {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "create", "c-ws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        ws_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(ws_work);

    const sub_dir = try Dir.path.join(gpa, &.{ ws_work, "sub" });
    defer gpa.free(sub_dir);
    try Dir.cwd().createDirPath(h.io, sub_dir);
    const sym_out = try Dir.path.join(gpa, &.{ ws_work, "sym_escape" });
    defer gpa.free(sym_out);
    try Dir.cwd().symLink(h.io, h.repo_root, sym_out, .{});

    var host_before = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_before.deinit(gpa);

    // Allowed in-worktree `-C` and chained `-C` (plus --ext-diff neutralization after `-C`).
    const allow_cmds = [_][]u8{
        try std.fmt.allocPrint(gpa, "git -C '{s}' ls-files | grep -q '^src\\.txt$'", .{ws_work}),
        try std.fmt.allocPrint(gpa, "git -C sub -C .. status --short", .{}),
        try std.fmt.allocPrint(gpa, "git -C '{s}/sub' -C .. diff", .{ws_work}),
    };
    defer for (allow_cmds) |s| gpa.free(s);
    for (allow_cmds) |cmd_s| {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "c-ws", "--no-slot", "--git-shim=readonly", "--", "sh", "-c", cmd_s });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    // Blocked escaping/nonexistent `-C` and `--ext-diff` after `-C`.
    const block_cmds = [_][]u8{
        try std.fmt.allocPrint(gpa, "git -C sub -C ../.. status", .{}),
        try std.fmt.allocPrint(gpa, "git -C '{s}' status", .{h.repo_root}),
        try std.fmt.allocPrint(gpa, "git -C '{s}' status", .{sym_out}),
        try std.fmt.allocPrint(gpa, "git -C /nonexistent_metafs_dir status", .{}),
        try std.fmt.allocPrint(gpa, "git -C sub -C .. diff --ext-diff", .{}),
    };
    defer for (block_cmds) |s| gpa.free(s);
    for (block_cmds) |cmd_s| {
        var r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "c-ws", "--no-slot", "--git-shim=readonly", "--", "sh", "-c", cmd_s });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 126), r.exit_code);
    }

    // Nested Rust crate with `build.rs`: if `cargo` is on PATH, verify both `cargo test` and `cargo package --list --allow-dirty`.
    const has_cargo = blk: {
        const cr = std.process.run(gpa, h.io, .{ .argv = &.{ "cargo", "--version" }, .environ_map = &h.env_map }) catch break :blk false;
        defer gpa.free(cr.stdout);
        defer gpa.free(cr.stderr);
        break :blk switch (cr.term) {
            .exited => |c| c == 0,
            else => false,
        };
    };
    if (has_cargo) {
        const crate_dir = try Dir.path.join(gpa, &.{ ws_work, "sub", "crate" });
        defer gpa.free(crate_dir);
        try h.writeFile(crate_dir, "Cargo.toml",
            \\[package]
            \\name = "metafs-barrier-probe"
            \\version = "0.1.0"
            \\edition = "2021"
            \\license = "MIT"
            \\description = "barrier regression probe"
            \\
        );
        try h.writeFile(crate_dir, "build.rs", "fn main() { println!(\"cargo:rerun-if-changed=build.rs\"); }\n");
        try h.writeFile(crate_dir, "src/lib.rs", "pub fn ok() -> u32 { 42 }\n#[test]\nfn works() { assert_eq!(ok(), 42); }\n");

        var rt = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "c-ws", "--no-slot", "--git-shim=readonly", "--", "cargo", "test", "--manifest-path", "sub/crate/Cargo.toml", "--offline" });
        defer rt.deinit(gpa);
        if (rt.exit_code != 0) {
            std.debug.print("CARGO TEST STDERR:\n{s}\n", .{rt.stderr});
        }
        try std.testing.expectEqual(@as(u8, 0), rt.exit_code);

        var rp = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "exec", "c-ws", "--no-slot", "--git-shim=readonly", "--", "cargo", "package", "--manifest-path", "sub/crate/Cargo.toml", "--list", "--allow-dirty", "--offline" });
        defer rp.deinit(gpa);
        if (rp.exit_code != 0) {
            std.debug.print("CARGO PACKAGE STDERR:\n{s}\n", .{rp.stderr});
        }
        try std.testing.expectEqual(@as(u8, 0), rp.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, rp.stdout, "Cargo.toml") != null);
        try std.testing.expect(std.mem.indexOf(u8, rp.stdout, "build.rs") != null);
        try std.testing.expect(std.mem.indexOf(u8, rp.stdout, "src/lib.rs") != null);
    }

    var host_after = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_after.deinit(gpa);
    try host_before.expectEqual(host_after);
}
