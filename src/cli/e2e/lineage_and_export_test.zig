//! Domain Suite 1: Workspace Lineage, 4-Facet Isolation, Markov `Step` Continuity, Stacked/3-Way Export & APFS Equivalences.
//!
//! Covers:
//! - `create`/`fork`/`snap`/`restore` (incl. `--snap-first` Markov chain, zero-diff restore, & divergent `branch/<seq>`).
//! - Stacked-fork `parent -> export + FF -> export child --onto head` fast-forward promotion & diverged sibling
//!   `--onto head` 3-way non-revert merge + conflict detection (`EXPORT_MERGE_CONFLICT`).
//! - `pin -> rm -> git gc --prune=now -> create --from pin:<name>` (`origin_step_id` + `here.verified` inheritance).
//! - APFS NFC/NFD + ASCII case-folding deduplication + `file <-> dir <-> symlink` transitions.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const git = @import("git");
const oracle = @import("oracle.zig");
const Harness = oracle.Harness;
const HostGitSnapshot = oracle.HostGitSnapshot;
const parseJsonTree = oracle.parseJsonTree;
const assertV2OkEnvelope = oracle.assertV2OkEnvelope;
const countRefsUnder = oracle.countRefsUnder;
const runMetafsSubproc = oracle.runMetafsSubproc;
const Dir = std.Io.Dir;

test "E2E Lineage 1: dirty-world create/fork/snap/restore Markov chain, --snap-first, divergent branch/<seq>, 4-facet isolation, and verified bridge" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();

    var h = try Harness.init(gpa);
    defer h.deinit();

    // Realistic dirty-world repository: spaced path, tracked file under gitignored `build/`,
    // ignored `.claude/` dir excluded via `sys init --exclude`, and dual-layer config.
    try h.writeFile(h.repo_root, "notes dir/readme.md", "spaced-v0\n");
    try h.writeFile(h.repo_root, "build/tracked.zig", "pub const tracked = true;\n");
    try h.writeFile(h.repo_root, ".claude/local.json", "{\"secret\":1}\n");
    try h.runGitOk(&.{ "add", "-f", "notes dir/readme.md", "build/tracked.zig" });
    try h.runGitOk(&.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "dirty-world lineage fixture" });

    var repo_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--exclude", ".claude", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "sys init");
        repo_id = try gpa.dupe(u8, d.get("repo_id").?.string);
    }
    defer gpa.free(repo_id);

    try h.writeFile(
        h.repo_root,
        ".metafs/config.json",
        "{\"version\":2,\"exclude_dirs\":[\"local-build-out\"],\"warm_dirs\":[{\"path\":\"warm-cache\"}],\"paths\":{\"ephemeral_exclude\":[\"eph-tmp/\"]}}",
    );

    var host_base = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_base.deinit(gpa);

    // 1. Create 7-char hex workspace `deadbee` (continuously exercises hex-name-over-SHA priority).
    var dead_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "deadbee", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "create");
        dead_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(dead_work);

    try std.testing.expect(h.fileExists(dead_work, "build/tracked.zig"));
    try std.testing.expect(h.fileExists(dead_work, "notes dir/readme.md"));
    try std.testing.expect(h.fileExists(dead_work, ".env.local"));
    try std.testing.expect(!h.fileExists(dead_work, ".claude/local.json"));
    try h.assertCausalTrajectory("deadbee", .{ .expect_restorable = true, .expect_verified = false });
    // Zero-diff restore on clean freshly-created workspace exercises `restore_zero_diff_write_tree`.
    try h.runCliOk(&.{ "metafs", "restore", "deadbee", "deadbee@base", "--json" });
    try h.assertGlobalInvariants(host_base, .{ .repo_id = repo_id });

    // Auto-discovery from inside `work_path` works while raw `git` inside `work_path` stays barred.
    {
        const r = try h.runCliInDir(dead_work, &.{ "metafs", "status", "deadbee", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var gr = try git.runGitInCwd(gpa, h.io, dead_work, &.{"status"}, false);
        defer gr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 128), gr.exit_code);
    }

    // 2. Dirty `deadbee` (tracked + spaced untracked + local-ignored + ephemeral) -> pooled `exec` verifies dirty digest!
    try h.writeFile(dead_work, "src.txt", "deadbee-v1\n");
    try h.writeFile(dead_work, "notes dir/plan.txt", "new-spaced\n");
    try h.writeFile(dead_work, "post_clone.ignored", "keep-across-restore\n");
    try h.writeFile(dead_work, "eph-tmp/scratch.bin", "ephemeral\n");
    try h.assertCausalTrajectory("deadbee", .{ .expect_restorable = false, .expect_verified = false });

    {
        const r = try h.runCli(&.{
            "metafs",                                                                                                   "exec", "deadbee", "--", "sh", "-c",
            "mkdir -p local-build-out warm-cache && printf ok > local-build-out/out.o && printf wc > warm-cache/c.bin",
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        try std.testing.expectEqual(@as(usize, 0), r.stdout.len);
    }
    try h.assertCausalTrajectory("deadbee", .{ .expect_restorable = false, .expect_verified = true });

    // Unpooled `--no-slot` appends ZERO phantom steps!
    {
        const r = try h.assertZeroPhantomStepCmd("deadbee", &.{ "metafs", "exec", "deadbee", "--no-slot", "--", "true" });
        r.deinit(gpa);
    }

    // 3. `snap` bridges `dirty:...` -> 40-hex tree SHA preserving `here.verified == true` (`step_snap_verified_bridge`),
    //    and immediate second `snap` is an unchanged no-op (`snap_unchanged_noop`).
    {
        const r = try h.runCli(&.{ "metafs", "snap", "deadbee", "-m", "s1", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "snap");
        try std.testing.expect(!d.get("unchanged").?.bool);
        try std.testing.expectEqual(@as(i64, 1), d.get("seq").?.integer);
    }
    try h.assertCausalTrajectory("deadbee", .{ .expect_restorable = true, .expect_verified = true });
    {
        const r = try h.runCli(&.{ "metafs", "snap", "deadbee", "-m", "s1-noop", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("unchanged").?.bool);
    }

    // 4. Clean `fork deadbee child-verified` inherits `here.verified == true` + `verified_commands` immediately + cross-fork `origin_step_id`!
    try h.runCliOk(&.{ "metafs", "fork", "deadbee", "child-verified", "--json" });
    try h.assertCausalTrajectory("child-verified", .{
        .expect_restorable = true,
        .expect_verified = true,
        .require_cross_node_origin = true,
    });
    {
        const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin);
        var child_ver_work: []u8 = undefined;
        {
            const rs0 = try h.runCli(&.{ "metafs", "status", "child-verified", "--json" });
            defer rs0.deinit(gpa);
            var js0 = try parseJsonTree(gpa, rs0.stdout);
            defer js0.deinit();
            const d0 = try assertV2OkEnvelope(js0.value, "status");
            child_ver_work = try gpa.dupe(u8, d0.get("work_path").?.string);
            const vcmds0 = d0.get("here").?.object.get("verified_commands").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), vcmds0.len);
            try std.testing.expect(std.mem.indexOf(u8, vcmds0[0].string, "local-build-out/out.o") != null);
            try std.testing.expectEqual(@as(usize, 0), d0.get("here").?.object.get("failed_at_digest").?.array.items.len);
        }
        defer gpa.free(child_ver_work);

        // Active Markov push & pipe-purity test:
        // Run a deterministic failing command twice at unchanged `state_digest`, verifying ZERO extra bytes on child stdout/stderr!
        const gated_script = "printf 'PURE_OUT\\n'; printf 'PURE_ERR\\n' >&2; test -f eph-tmp/pass.flag";
        inline for (.{ 1, 2 }) |attempt| {
            var rf = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
                "exec", "child-verified", "--", "sh", "-c", gated_script,
            });
            defer rf.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 1), rf.exit_code);
            try std.testing.expectEqualStrings("PURE_OUT\n", rf.stdout);
            try std.testing.expectEqualStrings("PURE_ERR\n", rf.stderr);

            const rs = try h.runCli(&.{ "metafs", "status", "child-verified", "--json" });
            defer rs.deinit(gpa);
            var js = try parseJsonTree(gpa, rs.stdout);
            defer js.deinit();
            const here_o = js.value.object.get("data").?.object.get("here").?.object;
            const fad = here_o.get("failed_at_digest").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), fad.len);
            try std.testing.expectEqual(@as(i64, attempt), fad[0].object.get("fail_count").?.integer);
            const warns = js.value.object.get("warnings").?.array.items;
            if (attempt == 1) {
                try std.testing.expectEqual(@as(usize, 0), warns.len);
            } else {
                try std.testing.expectEqual(@as(usize, 1), warns.len);
                try std.testing.expect(std.mem.startsWith(u8, warns[0].string, "ZERO_PROGRESS_RETRY:"));
                try std.testing.expect(here_o.get("cost_priors").?.array.items.len >= 1);
            }
        }
        // Human `status` & `log` surface `verified_cmds`, `failed_at_digest`, stderr warning, and ` zero_progress_retry=true`.
        {
            const rhs = try h.runCli(&.{ "metafs", "status", "child-verified" });
            defer rhs.deinit(gpa);
            try std.testing.expect(std.mem.indexOf(u8, rhs.stdout, "verified_cmds:") != null);
            try std.testing.expect(std.mem.indexOf(u8, rhs.stdout, "failed_at_digest:") != null);
            try std.testing.expect(std.mem.indexOf(u8, rhs.stderr, "warning: ZERO_PROGRESS_RETRY:") != null);

            const rlj = try h.runCli(&.{ "metafs", "log", "child-verified", "--limit", "5", "--json" });
            defer rlj.deinit(gpa);
            var jlj = try parseJsonTree(gpa, rlj.stdout);
            defer jlj.deinit();
            const lsteps = jlj.value.object.get("data").?.object.get("steps").?.array.items;
            try std.testing.expect(lsteps[0].object.get("zero_progress_retry").?.bool);
            try std.testing.expect(!lsteps[1].object.get("zero_progress_retry").?.bool);

            const rlh = try h.runCli(&.{ "metafs", "log", "child-verified", "--limit", "5" });
            defer rlh.deinit(gpa);
            try std.testing.expect(std.mem.indexOf(u8, rlh.stdout, " zero_progress_retry=true\n") != null);
        }
        // Flip ephemeral `eph-tmp/pass.flag` (leaves `state_digest` unchanged!) and re-run same command -> clears `failed_at_digest` & warning!
        try h.writeFile(child_ver_work, "eph-tmp/pass.flag", "ok\n");
        {
            var rp = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
                "exec", "child-verified", "--", "sh", "-c", gated_script,
            });
            defer rp.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), rp.exit_code);
            try std.testing.expectEqualStrings("PURE_OUT\n", rp.stdout);
            try std.testing.expectEqualStrings("PURE_ERR\n", rp.stderr);

            const rs = try h.runCli(&.{ "metafs", "status", "child-verified", "--json" });
            defer rs.deinit(gpa);
            var js = try parseJsonTree(gpa, rs.stdout);
            defer js.deinit();
            const here_o = js.value.object.get("data").?.object.get("here").?.object;
            try std.testing.expectEqual(@as(usize, 0), here_o.get("failed_at_digest").?.array.items.len);
            try std.testing.expectEqual(@as(usize, 0), js.value.object.get("warnings").?.array.items.len);
            try std.testing.expectEqual(@as(usize, 2), here_o.get("verified_commands").?.array.items.len);
        }
        // Fail another command at clean digest, then edit `src.txt` -> mutating `state_digest` clears `failed_at_digest`!
        {
            var rf2 = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{
                "exec", "child-verified", "--", "sh", "-c", "exit 7",
            });
            defer rf2.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 7), rf2.exit_code);
            try h.writeFile(child_ver_work, "src.txt", "edited-clears-failed-digest\n");
            const rs = try h.runCli(&.{ "metafs", "status", "child-verified", "--json" });
            defer rs.deinit(gpa);
            var js = try parseJsonTree(gpa, rs.stdout);
            defer js.deinit();
            try std.testing.expectEqual(@as(usize, 0), js.value.object.get("data").?.object.get("here").?.object.get("failed_at_digest").?.array.items.len);
        }
    }

    // Dirty `deadbee` and fork `child-autosnap` -> triggers `auto_snap_source` (`deadbee@ckpt-2`).
    try h.writeFile(dead_work, "src.txt", "deadbee-dirty-autosnap\n");
    {
        const r = try h.runCli(&.{ "metafs", "create", "child-autosnap", "--from", "deadbee", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expectEqual(@as(usize, 1), j.value.object.get("effects").?.object.get("snapshots_created").?.array.items.len);
    }
    try h.assertCausalTrajectory("child-autosnap", .{ .expect_restorable = true, .require_cross_node_origin = true });

    // 5. Dirty `deadbee` again -> `restore deadbee deadbee@base --snap-first` (`D_dirty -> T_snap -> T_base`)
    //    + zero-diff restore (`restore_zero_diff_write_tree`) + divergent `snap` (`branch/<seq>`).
    try h.writeFile(dead_work, "src.txt", "deadbee-pre-restore-dirty\n");
    {
        const r = try h.runCli(&.{ "metafs", "restore", "deadbee", "deadbee@base", "--snap-first", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "restore");
        try std.testing.expectEqual(@as(i64, 3), d.get("pre_snap_seq").?.integer);
    }
    // Verify 4-facet preservation: tracked reverted, untracked removed, seed & post-clone ignored preserved!
    {
        const src_got = try h.readFile(dead_work, "src.txt");
        defer gpa.free(src_got);
        try std.testing.expectEqualStrings("v0\n", src_got);
        try std.testing.expect(!h.fileExists(dead_work, "notes dir/plan.txt"));
        try std.testing.expect(h.fileExists(dead_work, ".env.local"));
        try std.testing.expect(h.fileExists(dead_work, "post_clone.ignored"));
    }
    // Verify `--snap-first` Markov chain (`D_dirty --(snap)--> T_snap --(restore)--> T_base`).
    {
        const rl = try h.runCli(&.{ "metafs", "log", "deadbee", "--limit", "5", "--json" });
        defer rl.deinit(gpa);
        var jl = try parseJsonTree(gpa, rl.stdout);
        defer jl.deinit();
        const steps = jl.value.object.get("data").?.object.get("steps").?.array.items;
        const restore_step = steps[0].object;
        const autosnap_step = steps[1].object;
        try std.testing.expectEqualStrings("restore", restore_step.get("act").?.string);
        try std.testing.expectEqualStrings("snap", autosnap_step.get("act").?.string);
        try std.testing.expect(std.mem.startsWith(u8, autosnap_step.get("before_digest").?.string, "dirty:"));
        if (oracle.enforce_wave3_cli_contracts) {
            try std.testing.expectEqualStrings(
                autosnap_step.get("after_digest").?.string,
                restore_step.get("before_digest").?.string,
            );
        }
    }
    // Zero-diff restore with `--clean-build` clears non-gitignored ephemeral staging so index diff is 0 (`restore_zero_diff_write_tree`).
    try h.runCliOk(&.{ "metafs", "restore", "deadbee", "deadbee@base", "--clean-build", "--json" });
    // Edit from `@base` and `snap` -> mints divergent `refs/metafs/nodes/<id>/branch/<seq>` (`seq=3` off-lineage, `seq=4` on-lineage).
    try h.writeFile(dead_work, "src.txt", "deadbee-divergent-branch\n");
    try h.runCliOk(&.{ "metafs", "snap", "deadbee", "-m", "divergent-s4", "--json" });
    {
        const rs = try h.runCli(&.{ "metafs", "status", "deadbee", "--json" });
        defer rs.deinit(gpa);
        var js = try parseJsonTree(gpa, rs.stdout);
        defer js.deinit();
        const snaps = js.value.object.get("data").?.object.get("snapshots").?.array.items;
        var saw_off_lineage = false;
        var saw_on_lineage_4 = false;
        for (snaps) |sv| {
            const so = sv.object;
            const seq = so.get("seq").?.integer;
            if (seq == 1 or seq == 2 or seq == 3) {
                if (!so.get("on_cursor_lineage").?.bool) saw_off_lineage = true;
            } else if (seq == 4) {
                try std.testing.expect(so.get("on_cursor_lineage").?.bool);
                saw_on_lineage_4 = true;
            }
        }
        try std.testing.expect(saw_off_lineage and saw_on_lineage_4);
    }

    // 6. Unexported `rm` rejection (`UNEXPORTED_CHANGES`) -> zero phantom steps + hinted recovery (`--discard-unexported`)!
    try h.assertRejectedNoPhantomStep(
        h.repo_root,
        "deadbee",
        &.{ "metafs", "rm", "deadbee", "--json" },
        .state_conflict,
        "UNEXPORTED_CHANGES",
        "--discard-unexported",
        &.{ "metafs", "rm", "deadbee", "--discard-unexported", "--json" },
    );
    // Post-`rm` causal trajectory remains inspectable via `metafs log deadbee --json`!
    try h.assertCausalTrajectory("deadbee", .{ .ws_is_live = false });

    for ([_][:0]const u8{ "child-verified", "child-autosnap" }) |nm| {
        try h.runCliOk(&.{ "metafs", "rm", nm, "--discard-unexported", "--json" });
    }

    try h.assertGlobalInvariants(host_base, .{ .repo_id = repo_id, .run_fsck = true });
    try core.rv.expectAllHitSince(rv_before, &.{
        .create_from_host,
        .create_from_ws_auto_snap,
        .snap_linear_advance,
        .snap_unchanged_noop,
        .snap_divergent_branch_ref,
        .restore_internal,
        .restore_zero_diff_write_tree,
        .step_snap_verified_bridge,
        .step_lineage_cross_fork,
        .step_zero_progress_retry,
        .rm_complete_o1,
    });
}

test "E2E Lineage 2: pin -> rm -> git gc -> recover (origin_step_id + verified), export guards, stacked-fork FF promotion, and 3-way sibling --onto head merge" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();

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

    // Part A: Dirty-host export guard + fork `--onto base` guard + checked-out branch & namespace guards.
    try h.writeFile(h.repo_root, "src.txt", "host-dirty-v1\n");
    var dirty_host_snap = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer dirty_host_snap.deinit(gpa);
    const initial_head = std.mem.trim(u8, dirty_host_snap.head, " \t\r\n");

    var dh_work: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "dh-parent", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "create");
        try std.testing.expectEqualStrings("dirty", d.get("host_dirty_state").?.string);
        dh_work = try gpa.dupe(u8, d.get("work_path").?.string);
    }
    defer gpa.free(dh_work);

    try h.writeFile(dh_work, "src.txt", "dh-parent-v2\n");
    // Pooled green exec before snap -> verifies dirty state!
    try h.runCliOk(&.{ "metafs", "exec", "dh-parent", "--", "true" });
    // Missing `--onto` on dirty-host workspace -> `DIRTY_HOST_ONTO_REQUIRED` -> closed-loop recovery with `--onto head`!
    try h.assertRejectedNoPhantomStep(
        h.repo_root,
        "dh-parent",
        &.{ "metafs", "export", "dh-parent", "--branch", "metafs/dh-out", "-m", "dh", "--json" },
        .git_conflict,
        "DIRTY_HOST_ONTO_REQUIRED",
        "--onto head",
        &.{ "metafs", "export", "dh-parent", "--branch", "metafs/dh-out", "--onto", "head", "-m", "dh", "--json" },
    );
    // Namespace & checked-out branch guards.
    try h.assertRejectedNoPhantomStep(
        h.repo_root,
        "dh-parent",
        &.{ "metafs", "export", "dh-parent", "--branch", "feature/not-metafs", "--onto", "head", "-m", "x", "--json" },
        .git_conflict,
        "INVALID_EXPORT_NAMESPACE",
        "--allow-branch-namespace",
        null,
    );
    try h.assertRejectedNoPhantomStep(
        h.repo_root,
        "dh-parent",
        &.{ "metafs", "export", "dh-parent", "--branch", "main", "--allow-branch-namespace", "--onto", "head", "-m", "x", "--json" },
        .git_conflict,
        "CANNOT_OVERWRITE_HOST_HEAD",
        "different branch",
        null,
    );

    // Snap `dh-parent` (ckpt-1, verified!), fork `dh-fork` -> verify `FORK_ONTO_BASE_FORBIDDEN`,
    // create `from-ckpt` from `dh-parent@ckpt-1`, pin `ckpt-1` & `ckpt-2`, `rm`, `git gc --prune=now`, and recover!
    try h.runCliOk(&.{ "metafs", "snap", "dh-parent", "-m", "pin-verified-1", "--json" });
    try h.runCliOk(&.{ "metafs", "fork", "dh-parent", "dh-fork", "--json" });
    try h.assertRejectedNoPhantomStep(
        h.repo_root,
        "dh-fork",
        &.{ "metafs", "export", "dh-fork", "--branch", "metafs/fork-base", "--onto", "base", "-m", "x", "--json" },
        .usage_or_config,
        "FORK_ONTO_BASE_FORBIDDEN",
        "--onto head",
        null,
    );

    // Create workspace directly from `<ws>@ckpt-1` (`origin_step_id` + `here.verified` inheritance).
    try h.runCliOk(&.{ "metafs", "create", "from-ckpt", "--from", "dh-parent@ckpt-1", "--json" });
    try h.assertCausalTrajectory("from-ckpt", .{
        .expect_restorable = true,
        .expect_verified = true,
        .require_cross_node_origin = oracle.enforce_wave3_cli_contracts,
    });

    try h.runCliOk(&.{ "metafs", "pin", "dh-parent@ckpt-1", "survive-1", "--json" });
    try h.writeFile(dh_work, "src.txt", "dh-parent-v3\n");
    try h.runCliOk(&.{ "metafs", "snap", "dh-parent", "-m", "pin-2", "--json" });
    try h.runCliOk(&.{ "metafs", "pin", "dh-parent@ckpt-2", "survive-2", "--json" });

    for ([_][:0]const u8{ "dh-fork", "from-ckpt", "dh-parent" }) |nm| {
        try h.runCliOk(&.{ "metafs", "rm", nm, "--discard-unexported", "--json" });
    }
    try h.runGitOk(&.{ "gc", "--prune=now" });
    // `sys gc` retains live pin/step proofs (`purgeOrphanSteps` safety!).
    try h.runCliOk(&.{ "metafs", "sys", "gc", "--json" });

    // Export snapshot directly from `pin:survive-1` (`export_snapshot`), and create `from-pin` after `rm + git gc`!
    try h.runCliOk(&.{ "metafs", "export", "pin:survive-1", "--branch", "metafs/pin-exp", "--onto", "head", "-m", "from pin", "--json" });
    {
        const r = try h.runCli(&.{ "metafs", "create", "from-pin", "--from", "pin:survive-1", "--seeds", "none", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const d = try assertV2OkEnvelope(j.value, "create");
        try std.testing.expectEqualStrings(initial_head, d.get("public_base_sha").?.string);
    }
    try h.assertCausalTrajectory("from-pin", .{
        .expect_restorable = true,
        .expect_verified = true,
        .require_cross_node_origin = oracle.enforce_wave3_cli_contracts,
    });
    // Back-to-back external restores (`pin:survive-1` then `pin:survive-2`) exercise direct cursor + cursor-next promotion!
    try h.runGitOk(&.{ "checkout", "--", "src.txt" });
    try h.runCliOk(&.{ "metafs", "create", "ext-target", "--json" });
    try h.runCliOk(&.{ "metafs", "restore", "ext-target", "pin:survive-1", "--discard-changes", "--json" });
    try h.runCliOk(&.{ "metafs", "restore", "ext-target", "pin:survive-2", "--discard-changes", "--json" });
    for ([_][:0]const u8{ "survive-1", "survive-2" }) |pn| {
        try h.runCliOk(&.{ "metafs", "unpin", pn, "--json" });
    }
    for ([_][:0]const u8{ "from-pin", "ext-target" }) |nm| {
        try h.runCliOk(&.{ "metafs", "rm", nm, "--discard-unexported", "--json" });
    }

    // Part B: Stacked-Fork `parent -> export + FF -> export child --onto head` FF promotion
    //         AND Parallel Diverged Sibling `--onto head` 3-Way Non-Revert Merge + Conflict!
    if (oracle.enforce_wave3_cli_contracts) {
        var stack_p_work: []u8 = undefined;
        {
            const r = try h.runCli(&.{ "metafs", "create", "stack-p", "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            stack_p_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
        }
        defer gpa.free(stack_p_work);

        try h.writeFile(stack_p_work, "stack_a.txt", "parent-layer\n");
        var p_export_sha: []u8 = undefined;
        {
            const r = try h.runCli(&.{ "metafs", "export", "stack-p", "--branch", "metafs/stack-p", "-m", "stack parent", "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const d = try assertV2OkEnvelope(j.value, "export");
            try std.testing.expect(!d.get("flattened_fork").?.bool);
            p_export_sha = try gpa.dupe(u8, d.get("commit_sha").?.string);
        }
        defer gpa.free(p_export_sha);

        // Fork `stack-c` from `stack-p`, edit `stack_b.txt`, then fast-forward host `main` to `metafs/stack-p`!
        var stack_c_work: []u8 = undefined;
        {
            const r = try h.runCli(&.{ "metafs", "fork", "stack-p", "stack-c", "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            stack_c_work = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
        }
        defer gpa.free(stack_c_work);
        try h.writeFile(stack_c_work, "stack_b.txt", "child-layer\n");
        try h.runGitOk(&.{ "merge", "--ff-only", "metafs/stack-p" });

        // Export `stack-c --onto head`: must promote parent to `p_export_sha` (`flattened_fork == false`) and FF cleanly!
        {
            const r = try h.runCli(&.{ "metafs", "export", "stack-c", "--branch", "metafs/stack-c", "--onto", "head", "-m", "stack child", "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const d = try assertV2OkEnvelope(j.value, "export");
            try std.testing.expectEqualStrings(p_export_sha, d.get("parent_sha").?.string);
            try std.testing.expect(!d.get("flattened_fork").?.bool);

            try h.runGitOk(&.{ "merge", "--ff-only", "metafs/stack-c" });
            try std.testing.expect(h.fileExists(h.repo_root, "stack_a.txt"));
            try std.testing.expect(h.fileExists(h.repo_root, "stack_b.txt"));
        }

        // Parallel siblings `sib-a`, `sib-b` (disjoint), and `sib-conflict` (overlapping) born at the same host HEAD:
        var siba_work: []u8 = undefined;
        var sibb_work: []u8 = undefined;
        var sibc_work: []u8 = undefined;
        inline for (.{ .{ "sib-a", &siba_work }, .{ "sib-b", &sibb_work }, .{ "sib-c", &sibc_work } }) |spec| {
            const r = try h.runCli(&.{ "metafs", "create", spec[0], "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            spec[1].* = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
        }
        defer gpa.free(siba_work);
        defer gpa.free(sibb_work);
        defer gpa.free(sibc_work);

        try h.writeFile(siba_work, "sib_a.txt", "from-sib-a\n");
        try h.writeFile(sibb_work, "sib_b.txt", "from-sib-b\n");
        try h.writeFile(sibc_work, "sib_a.txt", "conflicting-from-sib-c\n");

        // `sib-a` lands on host `HEAD` via FF.
        var siba_head_sha: []u8 = undefined;
        {
            const r = try h.runCli(&.{ "metafs", "export", "sib-a", "--branch", "metafs/sib-a", "-m", "sib-a", "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            siba_head_sha = try gpa.dupe(u8, j.value.object.get("data").?.object.get("commit_sha").?.string);
            var ff = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "merge", "--ff-only", "metafs/sib-a" }, false);
            defer ff.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), ff.exit_code);
        }
        defer gpa.free(siba_head_sha);

        // `sib-b` exports `--onto head`: 3-way object-DB merge onto `siba_head_sha` preserves `sib_a.txt` + adds `sib_b.txt`!
        {
            var pre_exp_host = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
            defer pre_exp_host.deinit(gpa);

            const r = try h.runCli(&.{ "metafs", "export", "sib-b", "--branch", "metafs/sib-b", "--onto", "head", "-m", "sib-b merged", "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const d = try assertV2OkEnvelope(j.value, "export");
            try std.testing.expectEqualStrings(siba_head_sha, d.get("parent_sha").?.string);
            const merged_commit = d.get("commit_sha").?.string;

            // Host working tree/index/HEAD untouched by 3-way merge export!
            var post_exp_host = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
            defer post_exp_host.deinit(gpa);
            try pre_exp_host.expectHostUntouched(post_exp_host);

            // Both `sib_a.txt` and `sib_b.txt` exist in `merged_commit` (zero silent revert!).
            const show_a_arg = try std.fmt.allocPrint(gpa, "{s}:sib_a.txt", .{merged_commit});
            defer gpa.free(show_a_arg);
            const show_b_arg = try std.fmt.allocPrint(gpa, "{s}:sib_b.txt", .{merged_commit});
            defer gpa.free(show_b_arg);
            var sa = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "show", show_a_arg }, true);
            defer sa.deinit(gpa);
            var sb = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "show", show_b_arg }, true);
            defer sb.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), sa.exit_code);
            try std.testing.expectEqual(@as(u8, 0), sb.exit_code);
            try std.testing.expectEqualStrings("from-sib-a\n", sa.stdout);
            try std.testing.expectEqualStrings("from-sib-b\n", sb.stdout);
        }

        // `sib-c` conflicts on `sib_a.txt` -> `EXPORT_MERGE_CONFLICT` with actionable hint & zero phantom steps!
        try h.assertRejectedNoPhantomStep(
            h.repo_root,
            "sib-c",
            &.{ "metafs", "export", "sib-c", "--branch", "metafs/sib-c", "--onto", "head", "-m", "conflict", "--json" },
            .git_conflict,
            "EXPORT_MERGE_CONFLICT",
            "",
            &.{ "metafs", "export", "sib-c", "--branch", "metafs/sib-c", "--onto", "base", "-m", "delta-ok", "--json" },
        );

        for ([_][:0]const u8{ "stack-p", "stack-c", "sib-a", "sib-b", "sib-c" }) |nm| {
            try h.runCliOk(&.{ "metafs", "rm", nm, "--discard-unexported", "--json" });
        }
    }

    var final_host = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer final_host.deinit(gpa);
    const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(git_dir);
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, git_dir, "refs/metafs", &h.env_map));
    try h.assertGlobalInvariants(final_host, .{ .repo_id = repo_id, .run_fsck = true });
    try core.rv.expectAllHitSince(rv_before, &.{
        .create_from_pin_or_snap,
        .restore_external_direct_cursor,
        .restore_external_cursor_next_promote,
        .pin_create_or_overwrite,
        .unpin_delete,
        .export_workspace,
        .export_snapshot,
        .rm_complete_o1,
    });
}

test "E2E Lineage 3: APFS NFC/NFD & ASCII case-fold deduplication + file<->dir<->symlink transitions" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa);
    defer h.deinit();

    const nfc_rel = "caf\xc3\xa9.txt";
    const nfd_rel = "cafe\xcc\x81.txt";
    const linux_nfd_rel = "linux_cafe\xcc\x81.txt";
    const linux_nfc_rel = "linux_caf\xc3\xa9.txt";

    try h.writeFile(h.repo_root, nfc_rel, "v1-nfc\n");
    try h.writeFile(h.repo_root, "docs/\xe4\xb8\xad\xe6\x96\x87.md", "cjk-v1\n");
    try h.writeFile(h.repo_root, "case_file.txt", "ascii-v1\n");
    try h.writeFile(h.repo_root, "src/case_dir/item.zig", "pub const k = 1;\n");
    {
        var r_cfg = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "core.precomposeUnicode", "true" }, false);
        defer r_cfg.deinit(gpa);
        var r_add = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "." }, false);
        defer r_add.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_add.exit_code);

        // Inject Linux-authored NFD path directly into index before initial commit.
        try h.writeFile(h.repo_root, linux_nfd_rel, "linux-nfd-v1\n");
        const linux_nfd_abs = try Dir.path.join(gpa, &.{ h.repo_root, linux_nfd_rel });
        defer gpa.free(linux_nfd_abs);
        var r_ho = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "hash-object", "-w", linux_nfd_abs }, false);
        defer r_ho.deinit(gpa);
        const nfd_blob = git.parseShaHex(r_ho.stdout).?;
        const cacheinfo_arg = try std.fmt.allocPrint(gpa, "100644,{s},{s}", .{ &nfd_blob, linux_nfd_rel });
        defer gpa.free(cacheinfo_arg);
        var r_ui = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "update-index", "--add", "--cacheinfo", cacheinfo_arg }, false);
        defer r_ui.deinit(gpa);

        var r_cm = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "unicode + case fixture",
        }, false);
        defer r_cm.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_cm.exit_code);

        // Poison `.git/config` to prove MetaFS probes filesystem truth rather than trusting poisoned git config.
        var r_ic = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "core.ignorecase", "false" }, false);
        defer r_ic.deinit(gpa);
        var r_pu = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "config", "core.precomposeUnicode", "false" }, false);
        defer r_pu.deinit(gpa);
    }

    var host_base = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_base.deinit(gpa);

    try h.runCliOk(&.{ "metafs", "sys", "init", "--json" });
    var work_dir: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "create", "apfs-ws", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        work_dir = try gpa.dupe(u8, j.value.object.get("data").?.object.get("work_path").?.string);
    }
    defer gpa.free(work_dir);

    // 1. Unlink + recreate across NFC->NFD and ASCII case changes -> `snap` emits strictly 1 tree entry per logical path!
    {
        const nfc_abs = try Dir.path.join(gpa, &.{ work_dir, nfc_rel });
        defer gpa.free(nfc_abs);
        try Dir.cwd().deleteFile(h.io, nfc_abs);
        try h.writeFile(work_dir, nfd_rel, "v2-nfd\n");

        const cf_abs = try Dir.path.join(gpa, &.{ work_dir, "case_file.txt" });
        defer gpa.free(cf_abs);
        try Dir.cwd().deleteFile(h.io, cf_abs);
        try h.writeFile(work_dir, "CASE_FILE.txt", "ascii-v2\n");

        const cd_abs = try Dir.path.join(gpa, &.{ work_dir, "src", "case_dir" });
        defer gpa.free(cd_abs);
        try Dir.cwd().deleteTree(h.io, cd_abs);
        try h.writeFile(work_dir, "src/CASE_DIR/item.zig", "pub const k = 2;\n");
        try h.writeFile(work_dir, "src/CASE_DIR/item2.zig", "pub const k2 = 3;\n");
        try h.writeFile(work_dir, linux_nfd_rel, "linux-nfd-v2\n");

        const r = try h.runCli(&.{ "metafs", "snap", "apfs-ws", "-m", "nfd-and-case", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        const snap_sha = j.value.object.get("data").?.object.get("git_commit_sha").?.string;

        var ls = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "ls-tree", "-r", "-z", snap_sha }, true);
        defer ls.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ls.exit_code);

        var cafe_entries: usize = 0;
        var linux_cafe_entries: usize = 0;
        var case_file_entries: usize = 0;
        var lower_dir_entries: usize = 0;
        var upper_dir_entries: usize = 0;
        var it = std.mem.splitScalar(u8, ls.stdout, 0);
        while (it.next()) |rec| {
            if (rec.len == 0) continue;
            const tab = std.mem.indexOfScalar(u8, rec, '\t') orelse continue;
            const path = rec[tab + 1 ..];
            if (std.mem.eql(u8, path, nfc_rel) or std.mem.eql(u8, path, nfd_rel)) {
                cafe_entries += 1;
                if (builtin.os.tag == .macos) try std.testing.expectEqualStrings(nfc_rel, path);
            }
            if (std.mem.eql(u8, path, linux_nfd_rel) or std.mem.eql(u8, path, linux_nfc_rel)) {
                linux_cafe_entries += 1;
            }
            if (std.ascii.eqlIgnoreCase(path, "case_file.txt")) case_file_entries += 1;
            if (std.mem.startsWith(u8, path, "src/case_dir/")) lower_dir_entries += 1;
            if (std.mem.startsWith(u8, path, "src/CASE_DIR/")) upper_dir_entries += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), cafe_entries);
        try std.testing.expectEqual(@as(usize, 1), linux_cafe_entries);
        try std.testing.expectEqual(@as(usize, 1), case_file_entries);
        try std.testing.expectEqual(@as(usize, 2), lower_dir_entries + upper_dir_entries);
        try std.testing.expect(lower_dir_entries == 0 or upper_dir_entries == 0);
    }

    // 2. Bidirectional `file <-> dir` and `symlink <-> dir` transitions across `snap` & `restore --discard-changes`.
    try h.writeFile(work_dir, "morph", "file-mode\n");
    const sym_abs = try Dir.path.join(gpa, &.{ work_dir, "sym_morph" });
    defer gpa.free(sym_abs);
    try Dir.cwd().symLink(h.io, "src.txt", sym_abs, .{});
    try h.runCliOk(&.{ "metafs", "snap", "apfs-ws", "-m", "file-and-symlink", "--json" });

    const morph_abs = try Dir.path.join(gpa, &.{ work_dir, "morph" });
    defer gpa.free(morph_abs);
    try Dir.cwd().deleteFile(h.io, morph_abs);
    try h.writeFile(work_dir, "morph/nested.txt", "dir-mode\n");
    try Dir.cwd().deleteFile(h.io, sym_abs);
    try h.writeFile(work_dir, "sym_morph/inner.txt", "sym-now-dir\n");
    try h.runCliOk(&.{ "metafs", "snap", "apfs-ws", "-m", "both-dirs", "--json" });

    // Restore back to `ckpt-2` (`dir -> file` & `dir -> symlink`), then forward to `ckpt-3` (`file/symlink -> dir`)!
    {
        try h.runCliOk(&.{ "metafs", "restore", "apfs-ws", "apfs-ws@ckpt-2", "--discard-changes", "--json" });
        const got = try h.readFile(work_dir, "morph");
        defer gpa.free(got);
        try std.testing.expectEqualStrings("file-mode\n", got);
        const st_sym = try Dir.cwd().statFile(h.io, sym_abs, .{ .follow_symlinks = false });
        try std.testing.expectEqual(std.Io.File.Kind.sym_link, st_sym.kind);

        try h.runCliOk(&.{ "metafs", "restore", "apfs-ws", "apfs-ws@ckpt-3", "--discard-changes", "--json" });
        try std.testing.expect(h.fileExists(work_dir, "morph/nested.txt"));
        try std.testing.expect(h.fileExists(work_dir, "sym_morph/inner.txt"));
    }

    try h.assertCausalTrajectory("apfs-ws", .{ .expect_restorable = true });
    try h.runCliOk(&.{ "metafs", "rm", "apfs-ws", "--discard-unexported", "--json" });
    try h.assertGlobalInvariants(host_base, .{ .run_fsck = true });
}
