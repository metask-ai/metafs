//! Dual Black-Box E2E Test Harness & Oracles (`assertGlobalInvariants` + `assertCausalTrajectory`).

const std = @import("std");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const cli = @import("cli");
const Io = std.Io;
const Dir = Io.Dir;

/// Controls strict enforcement of the 4 concurrent sibling Wave 3 CLI patches
/// (`zig_shim` removal, stacked-fork & 3-way `export --onto head`, clean `status.export_fresh`
/// + `active_lease`, and `<ws>@ckpt`/`pin` `origin_step_id` + `--snap-first` `before_digest`
/// + lifecycle `run_ms`). Left `true` in final Wave 3 snapshot.
pub var enforce_wave3_cli_contracts: bool = true;

pub fn isHexLower(s: []const u8) bool {
    for (s) |ch| {
        if (!((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'))) return false;
    }
    return true;
}

pub fn isHexSha40(s: []const u8) bool {
    return s.len == 40 and isHexLower(s);
}

pub fn isStateDigest40(s: []const u8) bool {
    if (isHexSha40(s)) return true;
    return s.len == 40 and std.mem.startsWith(u8, s, "dirty:") and isHexLower(s[6..]);
}

pub const InvariantOpts = struct {
    expect_zero_leases: bool = true,
    expect_quiescent_refs: bool = true,
    run_fsck: bool = false,
    repo_id: ?[]const u8 = null,
};

pub const TrajectoryOpts = struct {
    ws_is_live: bool = true,
    expect_verified: ?bool = null,
    expect_restorable: ?bool = null,
    require_cross_node_origin: bool = false,
    strict_same_node_chain: bool = false,
};

pub const Harness = struct {
    allocator: std.mem.Allocator,
    io: Io,
    tmp: std.testing.TmpDir,
    metafs_home: []u8,
    repo_root: []u8,
    env_map: std.process.Environ.Map,

    pub fn init(allocator: std.mem.Allocator) !Harness {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        var rel_buf: [128]u8 = undefined;
        const rel = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        const base_z = try Dir.cwd().realPathFileAlloc(io, rel, allocator);
        defer allocator.free(base_z);

        const home = try Dir.path.join(allocator, &.{ base_z, "metafs_home" });
        errdefer allocator.free(home);
        const repo = try Dir.path.join(allocator, &.{ base_z, "repo" });
        errdefer allocator.free(repo);

        try Dir.cwd().createDirPath(io, home);
        try Dir.cwd().createDirPath(io, repo);

        var env_map = std.process.Environ.Map.init(allocator);
        errdefer env_map.deinit();
        try env_map.put("METAFS_HOME", home);
        try env_map.put("HOME", home);
        if (std.c.getenv("RUSTUP_HOME")) |rh| {
            const rh_slice = std.mem.span(rh);
            if (rh_slice.len > 0) try env_map.put("RUSTUP_HOME", rh_slice);
        } else if (std.c.getenv("HOME")) |host_home| {
            const hh_slice = std.mem.span(host_home);
            if (hh_slice.len > 0) {
                const rustup_home = try Dir.path.join(allocator, &.{ hh_slice, ".rustup" });
                defer allocator.free(rustup_home);
                try env_map.put("RUSTUP_HOME", rustup_home);
            }
        }
        try env_map.put("GIT_AUTHOR_NAME", "Test");
        try env_map.put("GIT_AUTHOR_EMAIL", "test@localhost");
        try env_map.put("GIT_COMMITTER_NAME", "Test");
        try env_map.put("GIT_COMMITTER_EMAIL", "test@localhost");
        const inherited_path: []const u8 = if (std.c.getenv("PATH")) |p| std.mem.span(p) else "";
        const full_path = if (inherited_path.len > 0)
            try std.fmt.allocPrint(allocator, "{s}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", .{inherited_path})
        else
            try allocator.dupe(u8, "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin");
        defer allocator.free(full_path);
        try env_map.put("PATH", full_path);

        var h: Harness = .{
            .allocator = allocator,
            .io = io,
            .tmp = tmp,
            .metafs_home = home,
            .repo_root = repo,
            .env_map = env_map,
        };
        try h.initGitRepo();
        return h;
    }

    pub fn deinit(self: *Harness) void {
        if (Dir.path.join(self.allocator, &.{ self.repo_root, ".metafs", "locks" }) catch null) |locks_dir| {
            defer self.allocator.free(locks_dir);
            if (Dir.cwd().openDir(self.io, locks_dir, .{ .iterate = true, .follow_symlinks = false }) catch null) |ld_val| {
                var ld = ld_val;
                defer ld.close(self.io);
                var it = ld.iterate();
                while (it.next(self.io) catch null) |entry| {
                    if (std.mem.startsWith(u8, entry.name, "warm-dir-") and std.mem.endsWith(u8, entry.name, ".lock")) {
                        const stem = entry.name[0 .. entry.name.len - ".lock".len];
                        if (store.NodeLock.acquire(self.io, locks_dir, stem) catch null) |lk_val| {
                            var lk = lk_val;
                            lk.release();
                        }
                    }
                }
            }
        }
        self.env_map.deinit();
        self.allocator.free(self.repo_root);
        self.allocator.free(self.metafs_home);
        self.tmp.cleanup();
    }

    pub fn repoStorePath(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        return Dir.path.join(allocator, &.{ self.repo_root, ".metafs" });
    }

    pub fn projectDbPath(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        const rs = try self.repoStorePath(allocator);
        defer allocator.free(rs);
        return store.projectStateDbPath(allocator, rs);
    }

    pub fn projectLocksDir(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        const rs = try self.repoStorePath(allocator);
        defer allocator.free(rs);
        return store.projectLocksDir(allocator, rs);
    }

    pub fn resourcesDbPath(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        return store.hostResourcesDbPath(allocator, self.metafs_home);
    }

    pub fn resourcesLocksDir(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        return store.hostResourcesLocksDir(allocator, self.metafs_home);
    }

    pub fn initGitRepo(self: *Harness) !void {
        try self.runGitOk(&.{ "init", "-b", "main" });
        try self.writeFile(self.repo_root, ".gitignore", ".env.local\nbuild/\ntarget/\n.zig-cache/\nzig-out/\n*.ignored\n");
        try self.writeFile(self.repo_root, "src.txt", "v0\n");
        try self.writeFile(self.repo_root, ".env.local", "SECRET=42\n");
        try self.runGitOk(&.{ "add", ".gitignore", "src.txt" });
        try self.runGitOk(&.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "initial" });
    }

    pub fn writeFile(self: *Harness, dir_abs: []const u8, rel: []const u8, content: []const u8) !void {
        const p = try Dir.path.join(self.allocator, &.{ dir_abs, rel });
        defer self.allocator.free(p);
        if (Dir.path.dirname(p)) |parent| {
            try Dir.cwd().createDirPath(self.io, parent);
        }
        try Dir.cwd().writeFile(self.io, .{ .sub_path = p, .data = content });
    }

    pub fn readFile(self: *Harness, dir_abs: []const u8, rel: []const u8) ![]u8 {
        const p = try Dir.path.join(self.allocator, &.{ dir_abs, rel });
        defer self.allocator.free(p);
        return try Dir.cwd().readFileAlloc(self.io, p, self.allocator, .limited(1024 * 1024));
    }

    pub fn fileExists(self: *const Harness, dir_abs: []const u8, rel: []const u8) bool {
        const p = Dir.path.join(self.allocator, &.{ dir_abs, rel }) catch return false;
        defer self.allocator.free(p);
        _ = Dir.cwd().statFile(self.io, p, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    pub const CliResult = struct {
        code: core.ExitCode,
        stdout: []u8,
        stderr: []u8,

        pub fn deinit(self: *const CliResult, allocator: std.mem.Allocator) void {
            allocator.free(self.stdout);
            allocator.free(self.stderr);
        }
    };

    pub const CliCodeResult = struct {
        code: u8,
        stdout: []u8,
        stderr: []u8,

        pub fn deinit(self: *const CliCodeResult, allocator: std.mem.Allocator) void {
            allocator.free(self.stdout);
            allocator.free(self.stderr);
        }
    };

    pub fn runCli(self: *Harness, argv: []const [:0]const u8) !CliResult {
        return self.runCliInDir(self.repo_root, argv);
    }

    pub fn runCliOk(self: *Harness, argv: []const [:0]const u8) !void {
        const r = try self.runCli(argv);
        defer r.deinit(self.allocator);
        if (r.code != .ok) {
            std.debug.print("runCliOk failed ({s}): stdout={s} stderr={s}\n", .{ @tagName(r.code), r.stdout, r.stderr });
        }
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    pub fn runGitOk(self: *Harness, args: []const []const u8) !void {
        var r = try git.runGitInCwd(self.allocator, self.io, self.repo_root, args, false);
        defer r.deinit(self.allocator);
        if (r.exit_code != 0) {
            std.debug.print("runGitOk failed ({d}): stdout={s} stderr={s}\n", .{ r.exit_code, r.stdout, r.stderr });
        }
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    pub fn runCliInDir(self: *Harness, cwd: []const u8, argv: []const [:0]const u8) !CliResult {
        var out_w: Io.Writer.Allocating = .init(self.allocator);
        errdefer out_w.deinit();
        var err_w: Io.Writer.Allocating = .init(self.allocator);
        errdefer err_w.deinit();

        const code = cli.runWithEnv(self.allocator, self.io, &self.env_map, cwd, argv, &out_w.writer, &err_w.writer);
        const out = try out_w.toOwnedSlice();
        errdefer self.allocator.free(out);
        const err_out = try err_w.toOwnedSlice();
        return .{ .code = code, .stdout = out, .stderr = err_out };
    }

    pub fn runCliCode(self: *Harness, argv: []const [:0]const u8) !CliCodeResult {
        var out_w: Io.Writer.Allocating = .init(self.allocator);
        errdefer out_w.deinit();
        var err_w: Io.Writer.Allocating = .init(self.allocator);
        errdefer err_w.deinit();
        const code = cli.runWithEnvCode(self.allocator, self.io, &self.env_map, self.repo_root, argv, &out_w.writer, &err_w.writer);
        const out = try out_w.toOwnedSlice();
        errdefer self.allocator.free(out);
        return .{ .code = code, .stdout = out, .stderr = try err_w.toOwnedSlice() };
    }

    pub fn assertGlobalInvariants(self: *Harness, baseline: HostGitSnapshot, opts: InvariantOpts) !void {
        const a = self.allocator;

        // 1. Host zero-mutation check.
        var cur_host = try HostGitSnapshot.capture(a, self.io, self.repo_root, &self.env_map);
        defer cur_host.deinit(a);
        try baseline.expectHostUntouched(cur_host);

        // 2. Query `metafs ls --json` & `metafs refs --json`.
        const ls_r = try self.runCli(&.{ "metafs", "ls", "--json" });
        defer ls_r.deinit(a);
        try std.testing.expectEqual(core.ExitCode.ok, ls_r.code);
        var ls_j = try parseJsonTree(a, ls_r.stdout);
        defer ls_j.deinit();
        const ls_data = try assertV2OkEnvelope(ls_j.value, "ls");
        const wss = ls_data.get("workspaces").?.array.items;

        const refs_r = try self.runCli(&.{ "metafs", "refs", "--json" });
        defer refs_r.deinit(a);
        try std.testing.expectEqual(core.ExitCode.ok, refs_r.code);
        var refs_j = try parseJsonTree(a, refs_r.stdout);
        defer refs_j.deinit();
        const refs_data = try assertV2OkEnvelope(refs_j.value, "refs");
        const cli_refs = refs_data.get("refs").?.array.items;

        var live_ids: std.StringHashMap([]const u8) = .init(a);
        defer live_ids.deinit();
        var base_ref_by_id: std.StringHashMap([]const u8) = .init(a);
        defer base_ref_by_id.deinit();

        for (wss) |wv| {
            const wo = wv.object;
            const nid = wo.get("node_id").?.string;
            const st = wo.get("state").?.string;
            try live_ids.put(nid, st);
        }

        for (cli_refs) |rv_item| {
            const ro = rv_item.object;
            const kind = ro.get("kind").?.string;
            const sha = ro.get("sha").?.string;
            try std.testing.expect(isHexSha40(sha));
            if (opts.expect_quiescent_refs) {
                try std.testing.expect(!ro.get("transient").?.bool);
            }
            if (ro.get("node_id")) |nid_v| {
                if (nid_v == .string) {
                    if (!live_ids.contains(nid_v.string)) {
                        std.debug.print("INVARIANT VIOLATION: orphan CLI ref `{s}` for absent node `{s}`\n", .{ ro.get("ref").?.string, nid_v.string });
                        return error.TestUnexpectedResult;
                    }
                    if (std.mem.eql(u8, kind, "base")) {
                        try base_ref_by_id.put(nid_v.string, sha);
                    }
                }
            }
        }

        // Cross-check raw Git `show-ref` against live `workspaces` and `metafs refs --json`.
        var raw_metafs_ref_count: usize = 0;
        {
            var it = std.mem.splitScalar(u8, cur_host.refs, '\n');
            while (it.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " \t\r");
                if (trimmed.len == 0) continue;
                const sp = std.mem.indexOfScalar(u8, trimmed, ' ') orelse continue;
                const refname = trimmed[sp + 1 ..];
                if (std.mem.startsWith(u8, refname, "refs/metafs/")) {
                    raw_metafs_ref_count += 1;
                }
                const prefix = "refs/metafs/nodes/";
                if (std.mem.startsWith(u8, refname, prefix)) {
                    const rest = refname[prefix.len..];
                    const nid = std.mem.sliceTo(rest, '/');
                    if (!live_ids.contains(nid)) {
                        std.debug.print("INVARIANT VIOLATION: orphan raw Git ref `{s}` (node_id `{s}` absent)\n", .{ refname, nid });
                        return error.TestUnexpectedResult;
                    }
                }
            }
        }
        try std.testing.expectEqual(raw_metafs_ref_count, cli_refs.len);

        // 3. Ready workspace isolation + 3-way `ls <-> status <-> log` parity.
        for (wss) |wv| {
            const wo = wv.object;
            const nid = wo.get("node_id").?.string;
            const wname = wo.get("name").?.string;
            const st = wo.get("state").?.string;
            const wpath = wo.get("work_path").?.string;
            const base_sha = wo.get("base_commit_sha").?.string;
            const cur_sha = wo.get("cursor_commit_sha").?.string;

            if (!std.mem.eql(u8, st, "ready")) continue;

            try std.testing.expect(!self.fileExists(wpath, ".metafs"));
            try std.testing.expect(!self.fileExists(wpath, ".git"));
            const git_base = base_ref_by_id.get(nid) orelse {
                std.debug.print("INVARIANT VIOLATION: ready workspace `{s}` (`{s}`) missing refs/metafs/nodes/<id>/base\n", .{ wname, nid });
                return error.TestUnexpectedResult;
            };
            try std.testing.expectEqualStrings(base_sha, git_base);

            const id_sel = try std.fmt.allocPrintSentinel(a, "id:{s}", .{nid}, 0);
            defer a.free(id_sel);
            const st_r = try self.runCli(&.{ "metafs", "status", id_sel, "--json" });
            defer st_r.deinit(a);
            try std.testing.expectEqual(core.ExitCode.ok, st_r.code);
            var st_j = try parseJsonTree(a, st_r.stdout);
            defer st_j.deinit();
            const st_data = try assertV2OkEnvelope(st_j.value, "status");
            try std.testing.expectEqualStrings(nid, st_data.get("node_id").?.string);
            try std.testing.expectEqualStrings(wpath, st_data.get("work_path").?.string);
            try std.testing.expectEqualStrings(base_sha, st_data.get("base_commit_sha").?.string);
            try std.testing.expectEqualStrings(cur_sha, st_data.get("cursor_commit_sha").?.string);

            if (enforce_wave3_cli_contracts) {
                try std.testing.expectEqual(wo.get("export_fresh").?.bool, st_data.get("export_fresh").?.bool);
                try std.testing.expect(st_data.get("active_lease") != null);
                if (opts.expect_zero_leases) {
                    try std.testing.expect(st_data.get("active_lease").? == .null);
                }
            }

            const here = st_data.get("here").?.object;
            const is_clean = here.get("is_clean_at_cursor").?.bool;
            try std.testing.expectEqual(is_clean, here.get("restorable").?.bool);
            const state_digest = here.get("state_digest").?.string;
            if (is_clean) {
                try std.testing.expect(isHexSha40(state_digest));
                try std.testing.expectEqualStrings(here.get("cursor_tree_sha").?.string, state_digest);
            } else {
                try std.testing.expect(std.mem.startsWith(u8, state_digest, "dirty:"));
            }

            // Wave 4 active Markov push invariants on `here.{seeds_digest, verified_commands, failed_at_digest, cost_priors}` & `warnings[]`.
            if (here.get("seeds_digest")) |sd_v| {
                if (sd_v == .string) {
                    try std.testing.expect(sd_v.string.len == 64 and isHexLower(sd_v.string));
                } else {
                    try std.testing.expect(sd_v == .null);
                }
            }
            const vcmds = here.get("verified_commands").?.array.items;
            try std.testing.expectEqual(vcmds.len > 0, here.get("verified").?.bool);
            for (vcmds) |vc| try std.testing.expect(vc == .string and vc.string.len > 0);

            const failed_cmds = here.get("failed_at_digest").?.array.items;
            var expect_zpr_warn = false;
            for (failed_cmds) |fv| {
                const fo = fv.object;
                try std.testing.expect(fo.get("cmd_id").?.string.len > 0);
                _ = fo.get("cmd_preview").?.string;
                const fcnt = fo.get("fail_count").?.integer;
                try std.testing.expect(fcnt >= 1);
                if (fcnt >= 2) expect_zpr_warn = true;
                try std.testing.expect(fo.get("last_step_id").?.string.len > 0);
            }
            var saw_zpr_warn = false;
            for (st_j.value.object.get("warnings").?.array.items) |warn_v| {
                if (warn_v == .string and std.mem.startsWith(u8, warn_v.string, "ZERO_PROGRESS_RETRY:")) {
                    saw_zpr_warn = true;
                }
            }
            try std.testing.expectEqual(expect_zpr_warn, saw_zpr_warn);

            const priors = here.get("cost_priors").?.array.items;
            try std.testing.expect(priors.len <= 5);
            for (priors) |pv| {
                const po = pv.object;
                try std.testing.expect(po.get("cmd_id").?.string.len > 0);
                _ = po.get("cmd_preview").?.string;
                try std.testing.expect(po.get("runs").?.integer >= 1);
                try std.testing.expect(po.get("max_proc_rss_mb").?.integer >= 0);
                try std.testing.expect(po.get("recommended_max_jobs").?.integer >= 1);
            }

            const log_r = try self.runCli(&.{ "metafs", "log", id_sel, "--limit", "100", "--json" });
            defer log_r.deinit(a);
            try std.testing.expectEqual(core.ExitCode.ok, log_r.code);
            var log_j = try parseJsonTree(a, log_r.stdout);
            defer log_j.deinit();
            const log_data = try assertV2OkEnvelope(log_j.value, "log");
            const steps = log_data.get("steps").?.array.items;
            try std.testing.expect(steps.len >= 1);
            for (steps) |sv| {
                const so = sv.object;
                const zpr = so.get("zero_progress_retry").?.bool;
                if (zpr) {
                    try std.testing.expectEqualStrings("exec", so.get("act").?.string);
                    try std.testing.expectEqualStrings("done", so.get("status").?.string);
                    try std.testing.expectEqualStrings(so.get("before_digest").?.string, so.get("after_digest").?.string);
                }
            }

            const trail = st_data.get("trail").?.array.items;
            if (trail.len > 0) {
                try std.testing.expectEqualStrings(steps[0].object.get("step_id").?.string, trail[0].object.get("step_id").?.string);
            }

            // When clean at cursor, latest state-establishing step on `nid` must agree with `here.state_digest`.
            if (is_clean) {
                for (steps) |sv| {
                    const so = sv.object;
                    if (!std.mem.eql(u8, so.get("node_id").?.string, nid)) break;
                    const act = so.get("act").?.string;
                    if (std.mem.eql(u8, act, "create") or std.mem.eql(u8, act, "snap") or std.mem.eql(u8, act, "restore")) {
                        if (so.get("after_digest")) |ad| {
                            if (ad == .string) try std.testing.expectEqualStrings(state_digest, ad.string);
                        }
                        break;
                    }
                }
            }

            // Verify non-dangling `origin_step_id` across causal lineage (within non-truncated window).
            if (steps.len < 100) {
                for (steps, 0..) |sv, idx| {
                    const so = sv.object;
                    if (so.get("origin_step_id")) |oid_v| {
                        if (oid_v == .string and oid_v.string.len > 0) {
                            try std.testing.expect(idx + 1 < steps.len);
                            try std.testing.expectEqualStrings(oid_v.string, steps[idx + 1].object.get("step_id").?.string);
                        }
                    }
                }
            }
        }

        // 4. Host resource ledger zero-metadata privacy check via `metafs sys resources ls --json`.
        {
            const res_r = try self.runCli(&.{ "metafs", "sys", "resources", "ls", "--json" });
            defer res_r.deinit(a);
            try std.testing.expectEqual(core.ExitCode.ok, res_r.code);
            var res_j = try parseJsonTree(a, res_r.stdout);
            defer res_j.deinit();
            const allocs = (try assertV2OkEnvelope(res_j.value, "sys resources ls")).get("allocations").?.array.items;
            for (allocs) |av| {
                const ao = av.object;
                const haystacks = [_][]const u8{
                    ao.get("pool_name").?.string,
                    ao.get("item_key").?.string,
                    ao.get("value_json").?.string,
                    ao.get("owner_token").?.string,
                };
                for (haystacks) |hs| {
                    try std.testing.expect(std.mem.indexOf(u8, hs, self.repo_root) == null);
                    try std.testing.expect(std.mem.indexOfScalar(u8, ao.get("owner_token").?.string, '/') == null);
                    if (opts.repo_id) |rid| try std.testing.expect(std.mem.indexOf(u8, hs, rid) == null);
                    for (wss) |wv| {
                        const wname = wv.object.get("name").?.string;
                        const wnid = wv.object.get("node_id").?.string;
                        try std.testing.expect(std.mem.indexOf(u8, hs, wnid) == null);
                        if (wname.len >= 3) try std.testing.expect(std.mem.indexOf(u8, hs, wname) == null);
                    }
                }
            }
        }

        // 5. Lease & resource-lock hygiene via `metafs leases --json`.
        if (opts.expect_zero_leases) {
            const lr = try self.runCli(&.{ "metafs", "leases", "--json" });
            defer lr.deinit(a);
            try std.testing.expectEqual(core.ExitCode.ok, lr.code);
            var lj = try parseJsonTree(a, lr.stdout);
            defer lj.deinit();
            const ld = try assertV2OkEnvelope(lj.value, "leases");
            for (ld.get("leases").?.array.items) |lv| {
                try std.testing.expect(!std.mem.eql(u8, lv.object.get("alive_status").?.string, "alive"));
            }
            if (ld.get("resource_locks")) |rl_v| {
                for (rl_v.array.items) |lkv| {
                    try std.testing.expect(!std.mem.eql(u8, lkv.object.get("alive_status").?.string, "alive"));
                }
            }
        }

        // 6. Zero stray `.lock` files under `<repo>/.git/refs/metafs` + optional `git fsck`.
        const metafs_refs_dir = try Dir.path.join(a, &.{ self.repo_root, ".git", "refs", "metafs" });
        defer a.free(metafs_refs_dir);
        if (Dir.cwd().openDir(self.io, metafs_refs_dir, .{ .iterate = true, .follow_symlinks = false })) |dir_val| {
            var dir = dir_val;
            defer dir.close(self.io);
            var walker = try dir.walk(a);
            defer walker.deinit();
            while (try walker.next(self.io)) |entry| {
                if (std.mem.endsWith(u8, entry.basename, ".lock")) {
                    std.debug.print("INVARIANT VIOLATION: stray ref lock `{s}`\n", .{entry.path});
                    return error.TestUnexpectedResult;
                }
            }
        } else |_| {}

        if (opts.run_fsck) {
            var fsck = try git.runGitInCwd(a, self.io, self.repo_root, &.{ "fsck", "--strict", "--no-dangling" }, true);
            defer fsck.deinit(a);
            try std.testing.expectEqual(@as(u8, 0), fsck.exit_code);
        }
    }

    /// Strictly black-box Agent Self-Recovery & Causal Trajectory Oracle.
    /// Inspects ONLY `metafs log <ws> --json` and `metafs status <ws> --json` (zero raw SQL / `store.*`):
    /// - Unbroken Markov `Step` digest chains (`before_digest -> after_digest`), prohibiting unlogged
    ///   clean-tree jumps (`T1 != T2` without intervening `snap`/`restore`) and verifying cross-fork
    ///   `origin_step_id` + birth-tree equality.
    /// - Live `status.here.verified` / `status.here.restorable` parity against `observed` & `trail`.
    pub fn assertCausalTrajectory(self: *Harness, ws_name: [:0]const u8, opts: TrajectoryOpts) !void {
        const a = self.allocator;

        const rl = try self.runCli(&.{ "metafs", "log", ws_name, "--limit", "100", "--json" });
        defer rl.deinit(a);
        try std.testing.expectEqual(core.ExitCode.ok, rl.code);
        var jl = try parseJsonTree(a, rl.stdout);
        defer jl.deinit();
        const ldata = try assertV2OkEnvelope(jl.value, "log");
        const steps = ldata.get("steps").?.array.items;
        try std.testing.expect(steps.len >= 1);

        // Chronological reverse-walk (`steps.len - 1` is root `create`, `0` is newest).
        const root = steps[steps.len - 1].object;
        if (steps.len < 100) {
            try std.testing.expectEqualStrings("create", root.get("act").?.string);
            try std.testing.expect(isHexSha40(root.get("after_digest").?.string));
        }

        var prev_node_id: []const u8 = root.get("node_id").?.string;
        var prev_after_opt: ?[]const u8 = if (root.get("after_digest")) |ad| (if (ad == .string) ad.string else null) else null;

        var idx: usize = steps.len;
        while (idx > 0) {
            idx -= 1;
            const cur = steps[idx].object;
            const act = cur.get("act").?.string;
            const st = cur.get("status").?.string;
            const cur_nid = cur.get("node_id").?.string;
            const before_opt: ?[]const u8 = if (cur.get("before_digest")) |bd| (if (bd == .string) bd.string else null) else null;
            const after_opt: ?[]const u8 = if (cur.get("after_digest")) |ad| (if (ad == .string) ad.string else null) else null;

            if (enforce_wave3_cli_contracts and std.mem.eql(u8, st, "done")) {
                if (std.mem.eql(u8, act, "create") or std.mem.eql(u8, act, "snap") or
                    std.mem.eql(u8, act, "restore") or std.mem.eql(u8, act, "export"))
                {
                    const cost = cur.get("cost").?.object;
                    try std.testing.expect(cost.get("run_ms").? == .integer);
                    try std.testing.expect(cost.get("run_ms").?.integer >= 0);
                }
            }

            if (idx == steps.len - 1) continue;

            if (!std.mem.eql(u8, cur_nid, prev_node_id)) {
                // Cross-workspace fork transition: child entry MUST be `create` linked via `origin_step_id`.
                try std.testing.expectEqualStrings("create", act);
                const oid_v = cur.get("origin_step_id") orelse return error.TestUnexpectedResult;
                if (opts.require_cross_node_origin or oid_v == .string) {
                    try std.testing.expect(oid_v == .string);
                    try std.testing.expectEqualStrings(steps[idx + 1].object.get("step_id").?.string, oid_v.string);
                }
                if (prev_after_opt) |pa| {
                    if (after_opt) |ca| {
                        try std.testing.expectEqualStrings(pa, ca);
                    }
                }
            } else if (std.mem.eql(u8, st, "done")) {
                if (std.mem.eql(u8, act, "export")) {
                    // `export` snapshots the live working tree to a branch without mutating `cursor_commit_sha`,
                    // preserving the workspace's exact `FastStateDigest` (`40-hex` clean tree or `dirty:<34hex>`).
                    try std.testing.expect(before_opt != null and after_opt != null);
                    try std.testing.expect(isStateDigest40(after_opt.?));
                    try std.testing.expectEqualStrings(before_opt.?, after_opt.?);
                    try std.testing.expect(isHexSha40(cur.get("snapshot_sha").?.string));
                }
                if (std.mem.eql(u8, act, "snap") or std.mem.eql(u8, act, "restore")) {
                    try std.testing.expect(before_opt != null and after_opt != null);
                    try std.testing.expect(isStateDigest40(before_opt.?));
                    try std.testing.expect(isHexSha40(after_opt.?));
                    try std.testing.expect(isHexSha40(cur.get("snapshot_sha").?.string));
                }
                if (prev_after_opt) |pa| {
                    if (before_opt) |cb| {
                        // Universal Markov law: two consecutive cursor/exec steps on the same workspace
                        // can NEVER jump between distinct 40-hex clean tree SHAs without an intervening snap/restore!
                        if (isHexSha40(pa) and isHexSha40(cb)) {
                            try std.testing.expectEqualStrings(pa, cb);
                        }
                        if (opts.strict_same_node_chain and enforce_wave3_cli_contracts) {
                            try std.testing.expectEqualStrings(pa, cb);
                        }
                    }
                }
            }

            prev_node_id = cur_nid;
            if (after_opt) |ca| prev_after_opt = ca;
        }

        if (!opts.ws_is_live) return;

        const rs = try self.runCli(&.{ "metafs", "status", ws_name, "--json" });
        defer rs.deinit(a);
        try std.testing.expectEqual(core.ExitCode.ok, rs.code);
        var js = try parseJsonTree(a, rs.stdout);
        defer js.deinit();
        const sdata = try assertV2OkEnvelope(js.value, "status");
        const here = sdata.get("here").?.object;
        const trail = sdata.get("trail").?.array.items;
        try std.testing.expect(trail.len >= 1);
        try std.testing.expectEqualStrings(steps[0].object.get("step_id").?.string, trail[0].object.get("step_id").?.string);

        const verified = here.get("verified").?.bool;
        const restorable = here.get("restorable").?.bool;
        if (opts.expect_verified) |want_v| {
            try std.testing.expectEqual(want_v, verified);
            if (want_v) {
                var saw_green = false;
                for (here.get("observed").?.array.items) |ov| {
                    const oo = ov.object;
                    if (std.mem.eql(u8, oo.get("status").?.string, "done")) {
                        if (oo.get("exit_code")) |ec| {
                            if (ec == .integer and ec.integer == 0) saw_green = true;
                        }
                    }
                }
                try std.testing.expect(saw_green);
            }
        }
        if (opts.expect_restorable) |want_r| {
            try std.testing.expectEqual(want_r, restorable);
        }
    }

    fn snapshotLogHead(self: *Harness, ws_name: [:0]const u8) !?struct { count: usize, top_id: []u8 } {
        const a = self.allocator;
        const r = try self.runCli(&.{ "metafs", "log", ws_name, "--limit", "100", "--json" });
        defer r.deinit(a);
        if (r.code != .ok) return null;
        var j = try parseJsonTree(a, r.stdout);
        defer j.deinit();
        const steps = j.value.object.get("data").?.object.get("steps").?.array.items;
        const top = if (steps.len > 0) try a.dupe(u8, steps[0].object.get("step_id").?.string) else try a.dupe(u8, "");
        return .{ .count = steps.len, .top_id = top };
    }

    /// Verifies that a `--dry-run` or `--no-slot` command succeeds (`ExitCode.ok`) while appending
    /// ZERO phantom `Step` rows to `metafs log <ws> --json`.
    pub fn assertZeroPhantomStepCmd(self: *Harness, ws_name: [:0]const u8, argv: []const [:0]const u8) !CliResult {
        const a = self.allocator;
        const before = (try self.snapshotLogHead(ws_name)).?;
        defer a.free(before.top_id);

        const res = try self.runCli(argv);
        errdefer res.deinit(a);
        try std.testing.expectEqual(core.ExitCode.ok, res.code);

        const after = (try self.snapshotLogHead(ws_name)).?;
        defer a.free(after.top_id);
        try std.testing.expectEqual(before.count, after.count);
        try std.testing.expectEqualStrings(before.top_id, after.top_id);
        return res;
    }

    /// Closed-loop Agent Self-Recovery check:
    /// 1. Runs rejected `argv` -> verifies `expected_exit`, JSON v2 `error.code`, non-empty `error.message`,
    ///    and non-empty actionable `error.hint` containing `hint_substr`.
    /// 2. Confirms ZERO phantom `Step` rows were recorded on `ws_opt` (if loggable).
    /// 3. Optionally executes `recovery_argv_opt` (closed-loop hinted recovery!) and asserts `ExitCode.ok`.
    pub fn assertRejectedNoPhantomStep(
        self: *Harness,
        cwd: []const u8,
        ws_opt: ?[:0]const u8,
        argv: []const [:0]const u8,
        expected_exit: core.ExitCode,
        expected_err_code: []const u8,
        hint_substr: []const u8,
        recovery_argv_opt: ?[]const [:0]const u8,
    ) !void {
        const a = self.allocator;
        const before_opt = if (ws_opt) |ws| try self.snapshotLogHead(ws) else null;
        defer if (before_opt) |b| a.free(b.top_id);

        const r = try self.runCliInDir(cwd, argv);
        defer r.deinit(a);
        if (r.code != expected_exit) {
            std.debug.print("expected exit {s}, got {s}; stdout={s} stderr={s}\n", .{ @tagName(expected_exit), @tagName(r.code), r.stdout, r.stderr });
        }
        try std.testing.expectEqual(expected_exit, r.code);
        var j = try parseJsonTree(a, r.stdout);
        defer j.deinit();
        const err_obj = try assertV2ErrEnvelope(j.value, expected_err_code);
        const hint = err_obj.get("hint").?.string;
        try std.testing.expect(hint.len > 0);
        if (hint_substr.len > 0 and std.mem.indexOf(u8, hint, hint_substr) == null) {
            std.debug.print("HINT MISMATCH for `{s}`: expected substring `{s}` inside `{s}`\n", .{ expected_err_code, hint_substr, hint });
            return error.TestUnexpectedResult;
        }

        if (before_opt) |before| {
            const after = (try self.snapshotLogHead(ws_opt.?)).?;
            defer a.free(after.top_id);
            try std.testing.expectEqual(before.count, after.count);
            try std.testing.expectEqualStrings(before.top_id, after.top_id);
        }

        if (recovery_argv_opt) |rec_argv| {
            const rec = try self.runCliInDir(cwd, rec_argv);
            defer rec.deinit(a);
            if (rec.code != .ok) {
                std.debug.print("RECOVERY FAILED ({s}): stdout={s} stderr={s}\n", .{ @tagName(rec.code), rec.stdout, rec.stderr });
            }
            try std.testing.expectEqual(core.ExitCode.ok, rec.code);
        }
    }
};

pub fn parseJsonTree(allocator: std.mem.Allocator, raw: []const u8) !std.json.Parsed(std.json.Value) {
    const trimmed = std.mem.trimEnd(u8, raw, "\n");
    return try std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{});
}

pub fn assertV2OkEnvelope(val: std.json.Value, expected_cmd: []const u8) !std.json.ObjectMap {
    const obj = val.object;
    try std.testing.expect(obj.get("ok").?.bool);
    try std.testing.expectEqual(@as(i64, 2), obj.get("schema_version").?.integer);
    try std.testing.expectEqualStrings(expected_cmd, obj.get("command").?.string);
    try std.testing.expect(obj.get("warnings").? == .array);
    return obj.get("data").?.object;
}

pub fn assertV2ErrEnvelope(val: std.json.Value, expected_err_code: []const u8) !std.json.ObjectMap {
    const obj = val.object;
    try std.testing.expect(!obj.get("ok").?.bool);
    try std.testing.expectEqual(@as(i64, 2), obj.get("schema_version").?.integer);
    const err_obj = obj.get("error").?.object;
    try std.testing.expectEqualStrings(expected_err_code, err_obj.get("code").?.string);
    try std.testing.expect(err_obj.get("message").?.string.len > 0);
    return err_obj;
}

pub fn assertEffectsObjectKeys(effects_val: std.json.Value) !std.json.ObjectMap {
    try std.testing.expect(effects_val == .object);
    const eff = effects_val.object;
    const keys = [_][]const u8{
        "snapshots_created",
        "refs_written",
        "refs_deleted",
        "workspaces_mutated",
        "facets_touched",
        "runtime_paths",
        "degradations",
    };
    for (keys) |k| {
        const v = eff.get(k) orelse return error.TestUnexpectedResult;
        try std.testing.expect(v == .array);
    }
    return eff;
}

pub fn expectCliErrorCode(
    gpa: std.mem.Allocator,
    h: *Harness,
    cwd: []const u8,
    argv: []const [:0]const u8,
    expected_exit: core.ExitCode,
    expected_err_code: []const u8,
) !void {
    const r = try h.runCliInDir(cwd, argv);
    defer r.deinit(gpa);
    try std.testing.expectEqual(expected_exit, r.code);
    var j = try parseJsonTree(gpa, r.stdout);
    defer j.deinit();
    _ = try assertV2ErrEnvelope(j.value, expected_err_code);
}

pub fn countRefsUnder(allocator: std.mem.Allocator, io: Io, git_dir: []const u8, prefix: []const u8, env_map: *const std.process.Environ.Map) !usize {
    var r = try git.runBareGit(allocator, io, git_dir, &.{ "for-each-ref", "--format=%(refname)", prefix }, true, env_map);
    defer r.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, r.stdout, '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len > 0) count += 1;
    }
    return count;
}

pub fn runMetafsSubproc(
    allocator: std.mem.Allocator,
    io: Io,
    test_bin: []const u8,
    cwd: []const u8,
    env_map: *const std.process.Environ.Map,
    args: []const []const u8,
) !git.RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, test_bin);
    try argv.appendSlice(allocator, args);

    const res = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .environ_map = env_map,
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    });
    const code: u8 = switch (res.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ .stdout = res.stdout, .stderr = res.stderr, .exit_code = code };
}

pub fn snapshotFileBytesAndMtime(
    allocator: std.mem.Allocator,
    io: Io,
    abs_path: []const u8,
) !struct { bytes: []u8, mtime_ns: i96 } {
    const f = try Dir.cwd().openFile(io, abs_path, .{ .follow_symlinks = false });
    defer f.close(io);
    const st = try f.stat(io);
    const bytes = try Dir.cwd().readFileAlloc(io, abs_path, allocator, .limited(8 * 1024 * 1024));
    return .{ .bytes = bytes, .mtime_ns = st.mtime.toNanoseconds() };
}

pub const HostGitSnapshot = struct {
    head: []u8,
    status: []u8,
    refs: []u8,
    non_metafs_refs: []u8,
    config: []u8,
    index_bytes: []u8,

    fn filterNonMetafsRefs(allocator: std.mem.Allocator, raw_refs: []const u8) ![]u8 {
        var aw: Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        var it = std.mem.splitScalar(u8, raw_refs, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trimEnd(u8, line, "\r");
            if (trimmed.len == 0) continue;
            if (std.mem.indexOfScalar(u8, trimmed, ' ')) |sp| {
                const refname = trimmed[sp + 1 ..];
                if (std.mem.startsWith(u8, refname, "refs/metafs/") or
                    std.mem.startsWith(u8, refname, "refs/heads/metafs/"))
                {
                    continue;
                }
            }
            try aw.writer.writeAll(trimmed);
            try aw.writer.writeByte('\n');
        }
        return aw.toOwnedSlice();
    }

    pub fn capture(allocator: std.mem.Allocator, io: Io, repo_root: []const u8, env_map: *const std.process.Environ.Map) !HostGitSnapshot {
        const git_dir = try Dir.path.join(allocator, &.{ repo_root, ".git" });
        defer allocator.free(git_dir);

        var r_refs = try git.runBareGit(allocator, io, git_dir, &.{ "show-ref", "--head" }, true, env_map);
        defer r_refs.deinit(allocator);
        try std.testing.expectEqual(@as(u8, 0), r_refs.exit_code);

        var head_sha_slice: []const u8 = "";
        var all_refs_buf: Io.Writer.Allocating = .init(allocator);
        errdefer all_refs_buf.deinit();
        {
            var it = std.mem.splitScalar(u8, r_refs.stdout, '\n');
            while (it.next()) |line| {
                const trimmed = std.mem.trimEnd(u8, line, "\r");
                if (trimmed.len == 0) continue;
                if (std.mem.indexOfScalar(u8, trimmed, ' ')) |sp| {
                    const refname = trimmed[sp + 1 ..];
                    if (std.mem.eql(u8, refname, "HEAD")) {
                        head_sha_slice = trimmed[0..sp];
                        continue;
                    }
                }
                try all_refs_buf.writer.writeAll(trimmed);
                try all_refs_buf.writer.writeByte('\n');
            }
        }
        const refs_only = try all_refs_buf.toOwnedSlice();
        errdefer allocator.free(refs_only);

        var r_status = try git.runGitInCwd(allocator, io, repo_root, &.{ "status", "--porcelain=v1" }, true);
        defer r_status.deinit(allocator);
        try std.testing.expectEqual(@as(u8, 0), r_status.exit_code);

        const cfg_path = try Dir.path.join(allocator, &.{ git_dir, "config" });
        defer allocator.free(cfg_path);
        const cfg = try Dir.cwd().readFileAlloc(io, cfg_path, allocator, .limited(1024 * 1024));
        errdefer allocator.free(cfg);

        const idx_path = try Dir.path.join(allocator, &.{ git_dir, "index" });
        defer allocator.free(idx_path);
        const idx_bytes = Dir.cwd().readFileAlloc(io, idx_path, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => try allocator.dupe(u8, ""),
            else => return err,
        };
        errdefer allocator.free(idx_bytes);

        const non_metafs = try filterNonMetafsRefs(allocator, refs_only);
        errdefer allocator.free(non_metafs);

        return .{
            .head = try std.fmt.allocPrint(allocator, "{s}\n", .{head_sha_slice}),
            .status = try allocator.dupe(u8, r_status.stdout),
            .refs = refs_only,
            .non_metafs_refs = non_metafs,
            .config = cfg,
            .index_bytes = idx_bytes,
        };
    }

    pub fn deinit(self: *HostGitSnapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.head);
        allocator.free(self.status);
        allocator.free(self.refs);
        allocator.free(self.non_metafs_refs);
        allocator.free(self.config);
        allocator.free(self.index_bytes);
    }

    pub fn expectEqual(expected: HostGitSnapshot, actual: HostGitSnapshot) !void {
        try std.testing.expectEqualStrings(expected.head, actual.head);
        try std.testing.expectEqualStrings(expected.status, actual.status);
        try std.testing.expectEqualStrings(expected.refs, actual.refs);
        try std.testing.expectEqualStrings(expected.config, actual.config);
        try std.testing.expectEqualSlices(u8, expected.index_bytes, actual.index_bytes);
    }

    pub fn expectHostUntouched(expected: HostGitSnapshot, actual: HostGitSnapshot) !void {
        try std.testing.expectEqualStrings(expected.head, actual.head);
        try std.testing.expectEqualStrings(expected.status, actual.status);
        try std.testing.expectEqualStrings(expected.non_metafs_refs, actual.non_metafs_refs);
        try std.testing.expectEqualStrings(expected.config, actual.config);
        try std.testing.expectEqualSlices(u8, expected.index_bytes, actual.index_bytes);
    }
};
