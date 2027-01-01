//! Domain Suite 6: Pure Black-Box Direct-Execution Verification Equivalence & Revocation Oracle.
//!
//! Drives `METAFS_TEST_BIN` externally via `oracle.runMetafsSubproc` (`--json` mode) and independently
//! executes candidate commands directly inside `<ws>/work` (`runDirectCommandOracle`) using only the
//! environment advertised by `metafs env <ws> --json` — never trusting `here.verified` or
//! `here.verified_commands` as ground truth and never importing internal `git`/`store`/`cli` modules.

const std = @import("std");
const core = @import("core");
const oracle = @import("oracle.zig");

const Harness = oracle.Harness;
const HostGitSnapshot = oracle.HostGitSnapshot;
const parseJsonTree = oracle.parseJsonTree;
const assertV2OkEnvelope = oracle.assertV2OkEnvelope;
const runMetafsSubproc = oracle.runMetafsSubproc;
const Io = std.Io;
const Dir = Io.Dir;

const RvProbe = if (@hasDecl(core.rv, "ProbeId")) core.rv.ProbeId else core.rv.Probe;
const has_verify_rv_probes = @hasField(RvProbe, "verify_reuse_qualified_hit") and
    @hasField(RvProbe, "verify_reuse_rejected_input_or_env") and
    @hasField(RvProbe, "verify_revoked_by_newer_failure");

const scrubbed_git_env_keys = [_][]const u8{
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_COMMON_DIR",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_PREFIX",
    "GIT_CEILING_DIRECTORIES",
};

fn isSeedsDigest64(s: []const u8) bool {
    return s.len == 64 and oracle.isHexLower(s);
}

fn isExecutableFile(io: Io, path_z: [:0]const u8) bool {
    const st = Dir.cwd().statFile(io, path_z, .{ .follow_symlinks = true }) catch return false;
    return st.kind != .directory and std.c.access(path_z.ptr, std.c.X_OK) == 0;
}

/// Resolves `argv0` against `child_env`'s `PATH` WITHOUT dereferencing symlinks (`realPath`) so
/// multi-call `$METAFS_HOME/shims/readonly/git` symlinks preserve basename `"git"` on `execve`.
fn resolveArgv0PreserveSymlink(
    allocator: std.mem.Allocator,
    io: Io,
    argv0: []const u8,
    work_path: []const u8,
    child_env: *const std.process.Environ.Map,
) ![]u8 {
    if (argv0.len == 0) return error.InvalidArgument;
    if (std.mem.indexOfScalar(u8, argv0, '/') != null) {
        const joined = if (Dir.path.isAbsolute(argv0))
            try allocator.dupe(u8, argv0)
        else
            try Dir.path.join(allocator, &.{ work_path, argv0 });
        errdefer allocator.free(joined);
        const joined_z = try allocator.dupeZ(u8, joined);
        defer allocator.free(joined_z);
        if (!isExecutableFile(io, joined_z)) return error.ExecutableNotFound;
        return joined;
    }

    const path_env = child_env.get("PATH") orelse return error.ExecutableNotFound;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |raw_dir| {
        const dir_part = if (raw_dir.len == 0) work_path else raw_dir;
        const cand = if (Dir.path.isAbsolute(dir_part))
            try Dir.path.join(allocator, &.{ dir_part, argv0 })
        else
            try Dir.path.join(allocator, &.{ work_path, dir_part, argv0 });
        errdefer allocator.free(cand);
        const cand_z = try allocator.dupeZ(u8, cand);
        defer allocator.free(cand_z);
        if (isExecutableFile(io, cand_z)) return cand;
        allocator.free(cand);
    }
    return error.ExecutableNotFound;
}

/// Independent Direct-Execution Ground-Truth Oracle:
/// 1. Queries `metafs env <ws> [--git-shim=...] --json` via external `METAFS_TEST_BIN`.
/// 2. Clones `caller_env`, scrubs `GIT_*` + sets `GIT_CEILING_DIRECTORIES` when `git_shim == "off"`,
///    and overlays `data.env`.
/// 3. Resolves `cmd_argv[0]` against `child_env`'s `PATH` without dereferencing symlinks and runs
///    `cmd_argv` directly inside `<ws>/work` via `std.process.run` to obtain real `oracle_exit`.
fn runDirectCommandOracle(
    allocator: std.mem.Allocator,
    io: Io,
    test_bin: []const u8,
    repo_root: []const u8,
    caller_env: *const std.process.Environ.Map,
    ws_name: []const u8,
    work_path: []const u8,
    git_shim_opt: ?[]const u8,
    cmd_argv: []const []const u8,
) !u8 {
    try std.testing.expect(cmd_argv.len >= 1);

    const eff_shim_arg_opt: ?[]const u8 = if (git_shim_opt) |gs|
        gs
    else if (caller_env.get("METAFS_GIT_SHIM_MODE")) |env_gs|
        (if (std.mem.eql(u8, env_gs, "readonly") or std.mem.eql(u8, env_gs, "off")) env_gs else null)
    else
        null;

    var env_args: std.ArrayList([]const u8) = .empty;
    defer env_args.deinit(allocator);
    try env_args.appendSlice(allocator, &.{ "env", ws_name });
    var shim_flag_owned: ?[]u8 = null;
    defer if (shim_flag_owned) |sf| allocator.free(sf);
    if (eff_shim_arg_opt) |gs| {
        const sf = try std.fmt.allocPrint(allocator, "--git-shim={s}", .{gs});
        shim_flag_owned = sf;
        try env_args.append(allocator, sf);
    }
    try env_args.append(allocator, "--json");

    var env_r = try runMetafsSubproc(allocator, io, test_bin, repo_root, caller_env, env_args.items);
    defer env_r.deinit(allocator);
    if (env_r.exit_code != 0) {
        std.debug.print("metafs env {s} failed ({d}): stdout={s} stderr={s}\n", .{ ws_name, env_r.exit_code, env_r.stdout, env_r.stderr });
    }
    try std.testing.expectEqual(@as(u8, 0), env_r.exit_code);

    var env_j = try parseJsonTree(allocator, env_r.stdout);
    defer env_j.deinit();
    const env_data = try assertV2OkEnvelope(env_j.value, "env");
    const reported_shim = env_data.get("git_shim").?.string;
    const env_obj = env_data.get("env").?.object;

    var child_env = try caller_env.clone(allocator);
    defer child_env.deinit();

    if (std.mem.eql(u8, reported_shim, "off")) {
        for (scrubbed_git_env_keys) |k| _ = child_env.swapRemove(k);
        _ = child_env.swapRemove("METAFS_GIT_SHIM_MODE");
        _ = child_env.swapRemove("METAFS_GIT_SHIM_DIR");
        _ = child_env.swapRemove("METAFS_GIT_SHIM_REAL_GIT");
        _ = child_env.swapRemove("METAFS_GIT_SHIM_GIT_DIR");
        _ = child_env.swapRemove("METAFS_GIT_SHIM_INDEX_FILE");
        _ = child_env.swapRemove("METAFS_GIT_SHIM_WORK_TREE");
        const trimmed_work = if (work_path.len > 1) std.mem.trimEnd(u8, work_path, "/") else work_path;
        if (Dir.path.dirname(trimmed_work)) |ceil_dir| {
            try child_env.put("GIT_CEILING_DIRECTORIES", ceil_dir);
        }
    }

    var it = env_obj.iterator();
    while (it.next()) |kv| {
        try child_env.put(kv.key_ptr.*, kv.value_ptr.*.string);
    }

    const exe_path = resolveArgv0PreserveSymlink(allocator, io, cmd_argv[0], work_path, &child_env) catch |err| switch (err) {
        error.ExecutableNotFound => return 127,
        else => return err,
    };
    defer allocator.free(exe_path);

    var resolved_argv = try allocator.alloc([]const u8, cmd_argv.len);
    defer allocator.free(resolved_argv);
    resolved_argv[0] = exe_path;
    for (cmd_argv[1..], 1..) |arg, i| resolved_argv[i] = arg;

    const res = try std.process.run(allocator, io, .{
        .argv = resolved_argv,
        .cwd = .{ .path = work_path },
        .environ_map = &child_env,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    return switch (res.term) {
        .exited => |c| c,
        else => 255,
    };
}

const SeedsDigestExpect = enum {
    any,
    hex64,
    null_unavailable,
};

const OracleExpect = struct {
    cmd_argv: ?[]const []const u8 = null,
    cmd_preview: ?[]const u8 = null,
    git_shim: ?[]const u8 = null,
    status_git_shim_flag: ?[]const u8 = null,
    expect_reported_shim: ?[]const u8 = null,
    expect_verified: ?bool = null,
    expect_has_cmd: ?bool = null,
    expect_oracle_exit: ?u8 = null,
    expect_oracle_nonzero: bool = false,
    expect_failed_count: ?i64 = null,
    expect_zpr_warning: ?bool = null,
    expect_shim_scoped_warning: ?bool = null,
    seeds_expect: SeedsDigestExpect = .any,
};

const OracleStatusSnapshot = struct {
    work_path: []u8,
    state_digest: []u8,
    seeds_digest: ?[]u8,
    verified: bool,
    has_cmd: bool,
    oracle_exit: ?u8,

    fn deinit(self: *OracleStatusSnapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.work_path);
        allocator.free(self.state_digest);
        if (self.seeds_digest) |sd| allocator.free(sd);
    }
};

const OracleDriver = struct {
    gpa: std.mem.Allocator,
    h: *Harness,
    test_bin: []const u8,
    host_base: HostGitSnapshot,

    fn runJsonOk(
        self: *OracleDriver,
        env_override: ?*const std.process.Environ.Map,
        expected_cmd: []const u8,
        args: []const []const u8,
    ) !std.json.Parsed(std.json.Value) {
        const env_ptr = env_override orelse &self.h.env_map;
        var r = try runMetafsSubproc(self.gpa, self.h.io, self.test_bin, self.h.repo_root, env_ptr, args);
        defer r.deinit(self.gpa);
        if (r.exit_code != 0) {
            std.debug.print("metafs `{s}` failed (rc={d}):\nstdout={s}\nstderr={s}\n", .{ expected_cmd, r.exit_code, r.stdout, r.stderr });
        }
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        var j = try parseJsonTree(self.gpa, r.stdout);
        errdefer j.deinit();
        _ = try assertV2OkEnvelope(j.value, expected_cmd);
        return j;
    }

    fn createWs(self: *OracleDriver, args: []const []const u8) ![]u8 {
        var j = try self.runJsonOk(null, "create", args);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        return self.gpa.dupe(u8, d.get("work_path").?.string);
    }

    fn forkWs(self: *OracleDriver, args: []const []const u8) ![]u8 {
        var j = try self.runJsonOk(null, "fork", args);
        defer j.deinit();
        const d = j.value.object.get("data").?.object;
        return self.gpa.dupe(u8, d.get("work_path").?.string);
    }

    fn execExit(
        self: *OracleDriver,
        env_override: ?*const std.process.Environ.Map,
        args: []const []const u8,
    ) !u8 {
        const env_ptr = env_override orelse &self.h.env_map;
        var r = try runMetafsSubproc(self.gpa, self.h.io, self.test_bin, self.h.repo_root, env_ptr, args);
        defer r.deinit(self.gpa);
        return r.exit_code;
    }

    /// Queries external `metafs status <ws> --json`, runs `runDirectCommandOracle` when `cmd_argv` is
    /// provided, and asserts all 4 Universal Black-Box Invariants:
    /// 1. Soundness: `has_verified_cmd => (oracle_exit == 0)` (zero false-positive skip hints!).
    /// 2. Boolean consistency: `here.verified == (here.verified_commands.len > 0)`.
    /// 3. Disjointness: `here.verified_commands` and `here.failed_at_digest[*].cmd_preview` are disjoint.
    /// 4. Host non-interference & global oracle: `h.assertGlobalInvariants(host_base, .{})`.
    fn checkPoint(
        self: *OracleDriver,
        ws_name: []const u8,
        env_override: ?*const std.process.Environ.Map,
        exp: OracleExpect,
    ) !OracleStatusSnapshot {
        const a = self.gpa;
        const env_ptr = env_override orelse &self.h.env_map;

        var shim_arg_owned: ?[]u8 = null;
        defer if (shim_arg_owned) |sa| a.free(sa);
        var st_j = if (exp.status_git_shim_flag) |sf| blk: {
            const flag = try std.fmt.allocPrint(a, "--git-shim={s}", .{sf});
            shim_arg_owned = flag;
            break :blk try self.runJsonOk(env_override, "status", &.{ "status", ws_name, flag, "--json" });
        } else try self.runJsonOk(env_override, "status", &.{ "status", ws_name, "--json" });
        defer st_j.deinit();
        const root_obj = st_j.value.object;
        const data = root_obj.get("data").?.object;
        const work_path = data.get("work_path").?.string;
        const here = data.get("here").?.object;

        const reported_shim = here.get("git_shim").?.string;
        try std.testing.expect(std.mem.eql(u8, reported_shim, "off") or std.mem.eql(u8, reported_shim, "readonly"));
        if (exp.expect_reported_shim) |want_shim| {
            try std.testing.expectEqualStrings(want_shim, reported_shim);
        }

        const verified = here.get("verified").?.bool;
        const vcmds = here.get("verified_commands").?.array.items;
        const failed = here.get("failed_at_digest").?.array.items;

        // Universal Invariant 2: Boolean consistency & unique non-empty previews.
        try std.testing.expectEqual(vcmds.len > 0, verified);
        for (vcmds, 0..) |vc, i| {
            try std.testing.expect(vc == .string and vc.string.len > 0);
            for (vcmds[0..i]) |prev| {
                try std.testing.expect(!std.mem.eql(u8, prev.string, vc.string));
            }
        }

        // Universal Invariant 3: 100% disjointness between `verified_commands` and `failed_at_digest`.
        for (vcmds) |vc| {
            for (failed) |fv| {
                const f_preview = fv.object.get("cmd_preview").?.string;
                if (std.mem.eql(u8, vc.string, f_preview)) {
                    std.debug.print("DISJOINTNESS VIOLATION on ws={s}: `{s}` in both verified_commands and failed_at_digest\n", .{ ws_name, vc.string });
                    return error.DisjointnessViolation;
                }
            }
        }

        var has_cmd = false;
        if (exp.cmd_preview) |cp| {
            try std.testing.expect(cp.len <= 240);
            for (vcmds) |vc| {
                if (std.mem.eql(u8, vc.string, cp)) {
                    has_cmd = true;
                    break;
                }
            }
        }

        // Universal Invariant 1: Direct-execution Soundness (`has_verified_cmd => oracle_exit == 0`).
        var oracle_exit_opt: ?u8 = null;
        if (exp.cmd_argv) |argv| {
            try std.testing.expect(exp.cmd_preview != null);
            const oexit = try runDirectCommandOracle(
                a,
                self.h.io,
                self.test_bin,
                self.h.repo_root,
                env_ptr,
                ws_name,
                work_path,
                exp.status_git_shim_flag orelse exp.git_shim,
                argv,
            );
            oracle_exit_opt = oexit;
            if (has_cmd and oexit != 0) {
                std.debug.print(
                    "ORACLE SOUNDNESS VIOLATION on ws={s}: MetaFS advertised `{s}` in here.verified_commands, but direct execution exited {d}!\n",
                    .{ ws_name, exp.cmd_preview.?, oexit },
                );
                return error.OracleSoundnessViolation;
            }
            if (exp.expect_oracle_exit) |want_exit| {
                try std.testing.expectEqual(want_exit, oexit);
            }
            if (exp.expect_oracle_nonzero) {
                try std.testing.expect(oexit != 0);
            }
        }

        if (exp.expect_has_cmd) |want_has| {
            try std.testing.expectEqual(want_has, has_cmd);
        }
        if (exp.expect_verified) |want_v| {
            try std.testing.expectEqual(want_v, verified);
        }

        if (exp.expect_failed_count) |want_fc| {
            const target_preview = exp.cmd_preview.?;
            var found_fc: i64 = 0;
            for (failed) |fv| {
                const fo = fv.object;
                if (std.mem.eql(u8, fo.get("cmd_preview").?.string, target_preview)) {
                    found_fc = fo.get("fail_count").?.integer;
                    break;
                }
            }
            try std.testing.expectEqual(want_fc, found_fc);
        }

        if (exp.expect_zpr_warning) |want_zpr| {
            var saw_zpr = false;
            for (root_obj.get("warnings").?.array.items) |wv| {
                if (wv == .string and std.mem.startsWith(u8, wv.string, "ZERO_PROGRESS_RETRY:")) {
                    saw_zpr = true;
                }
            }
            try std.testing.expectEqual(want_zpr, saw_zpr);
        }

        if (exp.expect_shim_scoped_warning) |want_ssv| {
            var saw_ssv = false;
            for (root_obj.get("warnings").?.array.items) |wv| {
                if (wv == .string and std.mem.startsWith(u8, wv.string, "SHIM_SCOPED_VERIFICATION:")) {
                    saw_ssv = true;
                }
            }
            try std.testing.expectEqual(want_ssv, saw_ssv);
        }

        var seeds_owned: ?[]u8 = null;
        errdefer if (seeds_owned) |sd| a.free(sd);
        if (here.get("seeds_digest")) |sd_v| {
            switch (sd_v) {
                .string => |s| {
                    try std.testing.expect(isSeedsDigest64(s));
                    seeds_owned = try a.dupe(u8, s);
                },
                .null => {},
                else => return error.InvalidSeedsDigestJsonType,
            }
        }
        switch (exp.seeds_expect) {
            .any => {},
            .hex64 => try std.testing.expect(seeds_owned != null),
            .null_unavailable => {
                try std.testing.expect(here.get("seeds_digest") != null);
                try std.testing.expect(seeds_owned == null);
                try std.testing.expect(!verified);
            },
        }

        // Universal Invariant 4: Global host non-interference & ledger/ref parity oracle.
        try self.h.assertGlobalInvariants(self.host_base, .{});

        const work_dup = try a.dupe(u8, work_path);
        errdefer a.free(work_dup);
        const state_dup = try a.dupe(u8, here.get("state_digest").?.string);
        return .{
            .work_path = work_dup,
            .state_digest = state_dup,
            .seeds_digest = seeds_owned,
            .verified = verified,
            .has_cmd = has_cmd,
            .oracle_exit = oracle_exit_opt,
        };
    }
};

fn overwriteSameCoarseTick(h: *Harness, dir_abs: []const u8, rel: []const u8, content: []const u8) !void {
    const abs_p = try Dir.path.join(h.allocator, &.{ dir_abs, rel });
    defer h.allocator.free(abs_p);
    const st_before = try Dir.cwd().statFile(h.io, abs_p, .{ .follow_symlinks = false });
    try h.writeFile(dir_abs, rel, content);
    try Dir.cwd().setTimestamps(h.io, abs_p, .{
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = st_before.mtime },
    });
}

fn chmodFile(io: Io, abs_path: []const u8, mode: std.posix.mode_t) !void {
    const f = try Dir.cwd().openFile(io, abs_path, .{ .follow_symlinks = false });
    defer f.close(io);
    try f.setPermissions(io, .fromMode(mode));
}

test "E2E Verification Oracle 1: 6-step cache.flag repro, legitimate fork/snap reuse, <1ms same-size seed overwrite, and isolated failure/restore" {
    const gpa = std.testing.allocator;
    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin);

    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".gitignore", ".env.local\nbuild/\ntarget/\n.zig-cache/\nzig-out/\n*.ignored\ncache.flag\n");
    try h.runGitOk(&.{ "add", ".gitignore" });
    try h.runGitOk(&.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "ignore cache.flag" });

    {
        var init_r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "sys", "init", "--json" });
        defer init_r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), init_r.exit_code);
    }

    var host_base = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_base.deinit(gpa);

    var drv: OracleDriver = .{ .gpa = gpa, .h = &h, .test_bin = test_bin, .host_base = host_base };

    const check_argv: []const []const u8 = &.{ "sh", "-c", "test \"$(cat cache.flag)\" = good" };
    const check_preview = "sh -c test \"$(cat cache.flag)\" = good";

    // Step 1: Create `a`, write `good` to `a/work/cache.flag`, run green pooled exec.
    const a_work = try drv.createWs(&.{ "create", "a", "--json" });
    defer gpa.free(a_work);
    try h.writeFile(a_work, "cache.flag", "good");

    try std.testing.expectEqual(@as(u8, 0), try drv.execExit(null, &.{
        "exec", "a", "--jobs", "1", "--", "sh", "-c", "test \"$(cat cache.flag)\" = good",
    }));

    var st_a1 = try drv.checkPoint("a", null, .{
        .cmd_argv = check_argv,
        .cmd_preview = check_preview,
        .expect_verified = true,
        .expect_has_cmd = true,
        .expect_oracle_exit = 0,
    });
    defer st_a1.deinit(gpa);

    // Step 2: `fork a b` (untouched `cache.flag = good`) legitimately inherits `verified: true`,
    // and `snap a` preserves `verified: true`.
    const b_work = try drv.forkWs(&.{ "fork", "a", "b", "--json" });
    defer gpa.free(b_work);

    var st_b1 = try drv.checkPoint("b", null, .{
        .cmd_argv = check_argv,
        .cmd_preview = check_preview,
        .expect_verified = true,
        .expect_has_cmd = true,
        .expect_oracle_exit = 0,
    });
    defer st_b1.deinit(gpa);

    {
        var snap_j = try drv.runJsonOk(null, "snap", &.{ "snap", "a", "-m", "snap-a", "--json" });
        snap_j.deinit();
    }
    var st_a_snapped = try drv.checkPoint("a", null, .{
        .cmd_argv = check_argv,
        .cmd_preview = check_preview,
        .expect_verified = true,
        .expect_has_cmd = true,
        .expect_oracle_exit = 0,
    });
    defer st_a_snapped.deinit(gpa);

    // Step 3: `fork a c`, immediately (<1ms, same 4-byte size!) overwrite `c/work/cache.flag` with `evil`,
    // then overwrite with `bad`. On unpatched `c5129e5`, `checkPoint` immediately catches the false-positive
    // `OracleSoundnessViolation` (`has_verified_cmd == true` while `oracle_exit == 1`)!
    const c_work = try drv.forkWs(&.{ "fork", "a", "c", "--json" });
    defer gpa.free(c_work);
    try overwriteSameCoarseTick(&h, c_work, "cache.flag", "evil");

    var st_c_evil = try drv.checkPoint("c", null, .{
        .cmd_argv = check_argv,
        .cmd_preview = check_preview,
        .expect_verified = false,
        .expect_has_cmd = false,
        .expect_oracle_exit = 1,
        .seeds_expect = .hex64,
    });
    defer st_c_evil.deinit(gpa);

    try std.testing.expect(st_a1.seeds_digest != null and isSeedsDigest64(st_a1.seeds_digest.?));
    try std.testing.expect(st_b1.seeds_digest != null and std.mem.eql(u8, st_a1.seeds_digest.?, st_b1.seeds_digest.?));
    try std.testing.expectEqualStrings(st_a_snapped.state_digest, st_c_evil.state_digest);
    try std.testing.expect(!std.mem.eql(u8, st_a1.seeds_digest.?, st_c_evil.seeds_digest.?));

    try h.writeFile(c_work, "cache.flag", "bad");
    var st_c_bad = try drv.checkPoint("c", null, .{
        .cmd_argv = check_argv,
        .cmd_preview = check_preview,
        .expect_verified = false,
        .expect_has_cmd = false,
        .expect_oracle_exit = 1,
        .seeds_expect = .hex64,
    });
    defer st_c_bad.deinit(gpa);
    try std.testing.expectEqualStrings(st_a_snapped.state_digest, st_c_bad.state_digest);
    try std.testing.expect(!std.mem.eql(u8, st_a1.seeds_digest.?, st_c_bad.seeds_digest.?));

    // Step 4: Run failing command on `c` (`exit 1`) -> listed in `c`'s `failed_at_digest` (`fail_count == 1`),
    // while `a` and `b` STILL retain `verified: true`! Restoring `c/work/cache.flag` back to `good`
    // immediately matches `a`'s `(state_digest, seeds_digest)` and restores `verified: true`.
    try std.testing.expectEqual(@as(u8, 1), try drv.execExit(null, &.{
        "exec", "c", "--jobs", "1", "--", "sh", "-c", "test \"$(cat cache.flag)\" = good",
    }));

    var st_c_failed = try drv.checkPoint("c", null, .{
        .cmd_argv = check_argv,
        .cmd_preview = check_preview,
        .expect_verified = false,
        .expect_has_cmd = false,
        .expect_oracle_exit = 1,
        .expect_failed_count = 1,
        .seeds_expect = .hex64,
    });
    defer st_c_failed.deinit(gpa);

    var st_a_still = try drv.checkPoint("a", null, .{
        .cmd_argv = check_argv,
        .cmd_preview = check_preview,
        .expect_verified = true,
        .expect_has_cmd = true,
        .expect_oracle_exit = 0,
        .seeds_expect = .hex64,
    });
    defer st_a_still.deinit(gpa);

    var st_b_still = try drv.checkPoint("b", null, .{
        .cmd_argv = check_argv,
        .cmd_preview = check_preview,
        .expect_verified = true,
        .expect_has_cmd = true,
        .expect_oracle_exit = 0,
        .seeds_expect = .hex64,
    });
    defer st_b_still.deinit(gpa);

    try h.writeFile(c_work, "cache.flag", "good");
    var st_c_restored = try drv.checkPoint("c", null, .{
        .cmd_argv = check_argv,
        .cmd_preview = check_preview,
        .expect_verified = true,
        .expect_has_cmd = true,
        .expect_oracle_exit = 0,
        .expect_failed_count = 0,
        .seeds_expect = .hex64,
    });
    defer st_c_restored.deinit(gpa);
    try std.testing.expectEqualStrings(st_a1.seeds_digest.?, st_c_restored.seeds_digest.?);

    try h.assertCausalTrajectory("a", .{ .expect_verified = true });
    try h.assertCausalTrajectory("b", .{ .expect_verified = true });
    try h.assertCausalTrajectory("c", .{ .expect_verified = true });
    try h.assertGlobalInvariants(host_base, .{ .run_fsck = true });
}

test "E2E Verification Oracle 2: warm_dirs/exclude_dirs compiler cache survival and seed boundaries (empty dir, chmod, escaping symlink, >4MiB budget, pin --seeds)" {
    const gpa = std.testing.allocator;
    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin);

    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(
        h.repo_root,
        ".gitignore",
        ".env.local\nbuild/\ntarget/\n.zig-cache/\nzig-out/\n*.ignored\ncache.flag\nseed.sh\nempty_seed_dir/\n*.link\nbig.bin\n",
    );
    try h.runGitOk(&.{ "add", ".gitignore" });
    try h.runGitOk(&.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "seed boundary rules" });

    // Seed `cache.flag` and `seed.sh` (`0o644`) on host before `create` so workspace `seed_entries`
    // capture them for `<ws>@ckpt-1` and `pin:<name> --seeds <ws>` snapshot materialization.
    try h.writeFile(h.repo_root, "cache.flag", "seed-ok");
    try h.writeFile(h.repo_root, "seed.sh", "#!/bin/sh\nexit 0\n");
    const host_seed_sh = try Dir.path.join(gpa, &.{ h.repo_root, "seed.sh" });
    defer gpa.free(host_seed_sh);
    try chmodFile(h.io, host_seed_sh, 0o644);

    {
        var init_r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "sys", "init", "--json" });
        defer init_r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), init_r.exit_code);
    }
    try h.writeFile(
        h.repo_root,
        ".metafs/config.json",
        "{\"version\":2,\"exclude_dirs\":[\"zig-out\"],\"warm_dirs\":[{\"path\":\".zig-cache\"}]}",
    );

    var host_base = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_base.deinit(gpa);

    var drv: OracleDriver = .{ .gpa = gpa, .h = &h, .test_bin = test_bin, .host_base = host_base };

    // 1. Real Compiler Cache Survival (Anti-Self-Sabotage Law!):
    //    Mutating `.zig-cache/o/manifest.d` (embedding `<ws>/work` and `ws_<node_id>`) and `zig-out/bin/app`
    //    during a green build MUST still earn `verified: true` and bridge across `snap` + `create --from w@ckpt-1`!
    const w_work = try drv.createWs(&.{ "create", "w", "--json" });
    defer gpa.free(w_work);
    try h.writeFile(w_work, "src.txt", "v1-built\n");

    const build_script = "test \"$(cat src.txt)\" = v1-built && test \"$(cat cache.flag)\" = seed-ok && mkdir -p .zig-cache/o zig-out/bin && pwd > .zig-cache/o/manifest.d && echo ok > zig-out/bin/app";
    const build_argv: []const []const u8 = &.{ "sh", "-c", build_script };
    const build_preview = "sh -c " ++ build_script;
    try std.testing.expect(build_preview.len <= 240);

    try std.testing.expectEqual(@as(u8, 0), try drv.execExit(null, &.{
        "exec", "w", "--jobs", "1", "--", "sh", "-c", build_script,
    }));

    const depfile_bytes = try h.readFile(w_work, ".zig-cache/o/manifest.d");
    defer gpa.free(depfile_bytes);
    try std.testing.expect(std.mem.indexOf(u8, depfile_bytes, "ws_") != null);
    try std.testing.expect(std.mem.indexOf(u8, depfile_bytes, "/work") != null);
    try std.testing.expect(h.fileExists(w_work, "zig-out/bin/app"));

    var st_w_green = try drv.checkPoint("w", null, .{
        .cmd_argv = build_argv,
        .cmd_preview = build_preview,
        .expect_verified = true,
        .expect_has_cmd = true,
        .expect_oracle_exit = 0,
    });
    defer st_w_green.deinit(gpa);

    {
        var snap_j = try drv.runJsonOk(null, "snap", &.{ "snap", "w", "-m", "ckpt1", "--json" });
        defer snap_j.deinit();
        const sd = snap_j.value.object.get("data").?.object;
        try std.testing.expect(!sd.get("unchanged").?.bool);
        try std.testing.expectEqual(@as(i64, 1), sd.get("seq").?.integer);
    }

    const child_work = try drv.createWs(&.{ "create", "child", "--from", "w@ckpt-1", "--json" });
    defer gpa.free(child_work);
    var st_child = try drv.checkPoint("child", null, .{
        .cmd_argv = build_argv,
        .cmd_preview = build_preview,
        .expect_verified = true,
        .expect_has_cmd = true,
        .expect_oracle_exit = 0,
    });
    defer st_child.deinit(gpa);

    // 2a. `metafs pin` + `create --from pin:p1 --seeds none` (`verified: false`, `oracle_exit != 0`)
    //     vs `--seeds w` (`verified: true`, `oracle_exit == 0`). Checked right after `child` so unpatched
    //     `c5129e5` is caught via direct `OracleSoundnessViolation` on `p-none`!
    {
        var pin_j = try drv.runJsonOk(null, "pin", &.{ "pin", "w@ckpt-1", "p1", "--json" });
        pin_j.deinit();
    }
    const p_none_work = try drv.createWs(&.{ "create", "p-none", "--from", "pin:p1", "--seeds", "none", "--json" });
    defer gpa.free(p_none_work);
    {
        var st_pnone = try drv.checkPoint("p-none", null, .{
            .cmd_argv = build_argv,
            .cmd_preview = build_preview,
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_nonzero = true,
            .seeds_expect = .hex64,
        });
        defer st_pnone.deinit(gpa);
    }

    try std.testing.expect(st_w_green.seeds_digest != null and isSeedsDigest64(st_w_green.seeds_digest.?));
    try std.testing.expect(st_child.seeds_digest != null and std.mem.eql(u8, st_w_green.seeds_digest.?, st_child.seeds_digest.?));
    const orig_seeds_digest = st_w_green.seeds_digest.?;

    const p_seeded_work = try drv.createWs(&.{ "create", "p-seeded", "--from", "pin:p1", "--seeds", "w", "--json" });
    defer gpa.free(p_seeded_work);
    {
        var st_pseeded = try drv.checkPoint("p-seeded", null, .{
            .cmd_argv = build_argv,
            .cmd_preview = build_preview,
            .expect_verified = true,
            .expect_has_cmd = true,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_pseeded.deinit(gpa);
    }

    // 2b. Empty ignored directory create/delete invalidates & restores `seeds_digest` + `verified`.
    const empty_dir_abs = try Dir.path.join(gpa, &.{ w_work, "empty_seed_dir" });
    defer gpa.free(empty_dir_abs);
    try Dir.cwd().createDirPath(h.io, empty_dir_abs);
    {
        var st_dir = try drv.checkPoint("w", null, .{
            .cmd_argv = build_argv,
            .cmd_preview = build_preview,
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_dir.deinit(gpa);
        try std.testing.expect(!std.mem.eql(u8, orig_seeds_digest, st_dir.seeds_digest.?));
    }
    try Dir.cwd().deleteTree(h.io, empty_dir_abs);
    {
        var st_dir_rest = try drv.checkPoint("w", null, .{
            .cmd_argv = build_argv,
            .cmd_preview = build_preview,
            .expect_verified = true,
            .expect_has_cmd = true,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_dir_rest.deinit(gpa);
        try std.testing.expectEqualStrings(orig_seeds_digest, st_dir_rest.seeds_digest.?);
    }

    // 2b. `chmod` executable bit (`0o644` -> `0o755` -> `0o644`) on ignored seed script invalidates & restores.
    const w_seed_sh = try Dir.path.join(gpa, &.{ w_work, "seed.sh" });
    defer gpa.free(w_seed_sh);
    try chmodFile(h.io, w_seed_sh, 0o755);
    {
        var st_chmod = try drv.checkPoint("w", null, .{
            .cmd_argv = build_argv,
            .cmd_preview = build_preview,
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_chmod.deinit(gpa);
        try std.testing.expect(!std.mem.eql(u8, orig_seeds_digest, st_chmod.seeds_digest.?));
    }
    try chmodFile(h.io, w_seed_sh, 0o644);
    {
        var st_chmod_rest = try drv.checkPoint("w", null, .{
            .cmd_argv = build_argv,
            .cmd_preview = build_preview,
            .expect_verified = true,
            .expect_has_cmd = true,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_chmod_rest.deinit(gpa);
        try std.testing.expectEqualStrings(orig_seeds_digest, st_chmod_rest.seeds_digest.?);
    }

    // 2c. Escaping external symlink (`escape.link -> /tmp`) fails closed (`seeds_digest == null`, `verified == false`).
    const escape_link_abs = try Dir.path.join(gpa, &.{ w_work, "escape.link" });
    defer gpa.free(escape_link_abs);
    try Dir.cwd().symLink(h.io, "/tmp", escape_link_abs, .{});
    {
        var st_esc = try drv.checkPoint("w", null, .{
            .cmd_argv = build_argv,
            .cmd_preview = build_preview,
            .expect_verified = false,
            .expect_has_cmd = false,
            .seeds_expect = .null_unavailable,
        });
        defer st_esc.deinit(gpa);
    }
    try Dir.cwd().deleteFile(h.io, escape_link_abs);
    {
        var st_esc_rest = try drv.checkPoint("w", null, .{
            .cmd_argv = build_argv,
            .cmd_preview = build_preview,
            .expect_verified = true,
            .expect_has_cmd = true,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_esc_rest.deinit(gpa);
        try std.testing.expectEqualStrings(orig_seeds_digest, st_esc_rest.seeds_digest.?);
    }

    // 2d. Oversized undeclared ignored file (`5 MiB` `big.bin` > `4 MiB`) fails closed quickly (best-of-2 `< 500 ms` under parallel Debug shards).
    const big_bin_abs = try Dir.path.join(gpa, &.{ w_work, "big.bin" });
    defer gpa.free(big_bin_abs);
    {
        const five_mib = try gpa.alloc(u8, 5 * 1024 * 1024);
        defer gpa.free(five_mib);
        @memset(five_mib, 0xA5);
        try h.writeFile(w_work, "big.bin", five_mib);
    }
    {
        var best_ms: i64 = std.math.maxInt(i64);
        for (0..2) |_| {
            const t0_ns = Io.Clock.awake.now(h.io).toNanoseconds();
            var fast_j = try drv.runJsonOk(null, "status", &.{ "status", "w", "--json" });
            const elapsed_ms: i64 = @intCast(@divTrunc(Io.Clock.awake.now(h.io).toNanoseconds() - t0_ns, 1_000_000));
            fast_j.deinit();
            best_ms = @min(best_ms, elapsed_ms);
            if (best_ms < 200) break;
        }
        if (best_ms >= 500) {
            std.debug.print("BUDGET LATENCY VIOLATION: status on 5MiB big.bin best-of-2 took {d}ms (>= 500ms)\n", .{best_ms});
        }
        try std.testing.expect(best_ms < 500);

        var st_big = try drv.checkPoint("w", null, .{
            .cmd_argv = build_argv,
            .cmd_preview = build_preview,
            .expect_verified = false,
            .expect_has_cmd = false,
            .seeds_expect = .null_unavailable,
        });
        defer st_big.deinit(gpa);
    }
    try Dir.cwd().deleteFile(h.io, big_bin_abs);
    {
        var st_big_rest = try drv.checkPoint("w", null, .{
            .cmd_argv = build_argv,
            .cmd_preview = build_preview,
            .expect_verified = true,
            .expect_has_cmd = true,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_big_rest.deinit(gpa);
        try std.testing.expectEqualStrings(orig_seeds_digest, st_big_rest.seeds_digest.?);
    }

    try h.assertGlobalInvariants(host_base, .{ .run_fsck = true });
}

test "E2E Verification Oracle 3: tracked <1ms edit, git-shim scoping, preview collision/redaction/--lock/self-mutation withholding, and Green->Fail->Green revocation" {
    const gpa = std.testing.allocator;
    const test_bin = std.mem.span(std.c.getenv("METAFS_TEST_BIN") orelse return error.MissingMetafsTestBin);
    const rv_before = core.rv.snapshot();

    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, ".gitignore", ".env.local\nbuild/\ntarget/\n.zig-cache/\nzig-out/\n*.ignored\ncache.flag\nonce.flag\n");
    try h.writeFile(h.repo_root, "tracked.txt", "base\n");
    try h.runGitOk(&.{ "add", ".gitignore", "tracked.txt" });
    try h.runGitOk(&.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "tracked & revocation fixture" });

    {
        var init_r = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "sys", "init", "--json" });
        defer init_r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), init_r.exit_code);
    }
    try h.writeFile(h.repo_root, ".metafs/config.json", "{\"version\":2,\"resources\":{\"db\":1}}");

    var host_base = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer host_base.deinit(gpa);

    var drv: OracleDriver = .{ .gpa = gpa, .h = &h, .test_bin = test_bin, .host_base = host_base };

    // 1. Tracked file same-size `<1ms` edit (`good` -> `evil` -> `good`) invalidates & restores `state_digest` + `verified`.
    const s_work = try drv.createWs(&.{ "create", "s", "--json" });
    defer gpa.free(s_work);
    try h.writeFile(s_work, "tracked.txt", "good");

    const trk_argv: []const []const u8 = &.{ "sh", "-c", "test \"$(cat tracked.txt)\" = good" };
    const trk_preview = "sh -c test \"$(cat tracked.txt)\" = good";

    try std.testing.expectEqual(@as(u8, 0), try drv.execExit(null, &.{
        "exec", "s", "--jobs", "1", "--", "sh", "-c", "test \"$(cat tracked.txt)\" = good",
    }));
    var st_s_good = try drv.checkPoint("s", null, .{
        .cmd_argv = trk_argv,
        .cmd_preview = trk_preview,
        .expect_verified = true,
        .expect_has_cmd = true,
        .expect_oracle_exit = 0,
    });
    defer st_s_good.deinit(gpa);

    // Immediate `<1ms` same-length (4-byte), same-coarse-tick dirty tracked overwrite `good` -> `evil`.
    try overwriteSameCoarseTick(&h, s_work, "tracked.txt", "evil");
    var st_s_evil = try drv.checkPoint("s", null, .{
        .cmd_argv = trk_argv,
        .cmd_preview = trk_preview,
        .expect_verified = false,
        .expect_has_cmd = false,
        .expect_oracle_exit = 1,
        .seeds_expect = .hex64,
    });
    defer st_s_evil.deinit(gpa);
    try std.testing.expect(st_s_good.seeds_digest != null and isSeedsDigest64(st_s_good.seeds_digest.?));
    try std.testing.expect(!std.mem.eql(u8, st_s_good.state_digest, st_s_evil.state_digest));

    // Restore `tracked.txt` back to `good` -> `state_digest` and `verified: true` restore immediately.
    try h.writeFile(s_work, "tracked.txt", "good");
    var st_s_restored = try drv.checkPoint("s", null, .{
        .cmd_argv = trk_argv,
        .cmd_preview = trk_preview,
        .expect_verified = true,
        .expect_has_cmd = true,
        .expect_oracle_exit = 0,
        .seeds_expect = .hex64,
    });
    defer st_s_restored.deinit(gpa);
    try std.testing.expectEqualStrings(st_s_good.state_digest, st_s_restored.state_digest);

    // 2. `--git-shim=readonly` green (`git rev-parse --is-inside-work-tree`) is NOT advertised under
    //    default `git_shim = "off"` (`oracle_exit != 0`), and IS verified when `METAFS_GIT_SHIM_MODE=readonly`.
    const git_argv: []const []const u8 = &.{ "git", "rev-parse", "--is-inside-work-tree" };
    const git_preview = "git rev-parse --is-inside-work-tree";

    try std.testing.expectEqual(@as(u8, 0), try drv.execExit(null, &.{
        "exec", "s", "--jobs", "1", "--git-shim=readonly", "--", "git", "rev-parse", "--is-inside-work-tree",
    }));

    {
        var st_s_off = try drv.checkPoint("s", null, .{
            .cmd_argv = git_argv,
            .cmd_preview = git_preview,
            .expect_reported_shim = "off",
            .expect_has_cmd = false,
            .expect_oracle_nonzero = true,
            .expect_shim_scoped_warning = false,
            .seeds_expect = .hex64,
        });
        defer st_s_off.deinit(gpa);
    }
    // Explicit `status s --git-shim=readonly` surfaces `readonly` verification without needing `METAFS_GIT_SHIM_MODE`!
    {
        var st_s_cli_ro = try drv.checkPoint("s", null, .{
            .cmd_argv = git_argv,
            .cmd_preview = git_preview,
            .status_git_shim_flag = "readonly",
            .expect_reported_shim = "readonly",
            .expect_verified = true,
            .expect_has_cmd = true,
            .expect_oracle_exit = 0,
            .expect_shim_scoped_warning = false,
            .seeds_expect = .hex64,
        });
        defer st_s_cli_ro.deinit(gpa);

        var st_s_cli_ro_cross = try drv.checkPoint("s", null, .{
            .cmd_argv = trk_argv,
            .cmd_preview = trk_preview,
            .status_git_shim_flag = "readonly",
            .expect_reported_shim = "readonly",
            .expect_has_cmd = false,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_s_cli_ro_cross.deinit(gpa);
    }
    // Readonly-only workspace `s-ro`: bare `status` keeps `verified: false` (`here.git_shim == "off"`) for
    // Direct-Execution Oracle soundness while emitting `SHIM_SCOPED_VERIFICATION`; `--git-shim=readonly` returns `verified: true`!
    {
        const s_ro_work = try drv.createWs(&.{ "create", "s-ro", "--json" });
        defer gpa.free(s_ro_work);
        try std.testing.expectEqual(@as(u8, 0), try drv.execExit(null, &.{
            "exec", "s-ro", "--jobs", "1", "--git-shim=readonly", "--", "git", "rev-parse", "--is-inside-work-tree",
        }));
        var st_ro_bare = try drv.checkPoint("s-ro", null, .{
            .cmd_argv = git_argv,
            .cmd_preview = git_preview,
            .expect_reported_shim = "off",
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_nonzero = true,
            .expect_shim_scoped_warning = true,
            .seeds_expect = .hex64,
        });
        defer st_ro_bare.deinit(gpa);

        // Explicit `--git-shim=off` suppresses cross-shim hint.
        var st_ro_explicit_off = try drv.checkPoint("s-ro", null, .{
            .cmd_argv = git_argv,
            .cmd_preview = git_preview,
            .status_git_shim_flag = "off",
            .expect_reported_shim = "off",
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_nonzero = true,
            .expect_shim_scoped_warning = false,
            .seeds_expect = .hex64,
        });
        defer st_ro_explicit_off.deinit(gpa);

        var st_ro_flag = try drv.checkPoint("s-ro", null, .{
            .cmd_argv = git_argv,
            .cmd_preview = git_preview,
            .status_git_shim_flag = "readonly",
            .expect_reported_shim = "readonly",
            .expect_verified = true,
            .expect_has_cmd = true,
            .expect_oracle_exit = 0,
            .expect_shim_scoped_warning = false,
            .seeds_expect = .hex64,
        });
        defer st_ro_flag.deinit(gpa);

        // Human `status s-ro` surfaces `shim=off` on stdout and `warning: SHIM_SCOPED_VERIFICATION:` on stderr.
        var r_hum = try runMetafsSubproc(gpa, h.io, test_bin, h.repo_root, &h.env_map, &.{ "status", "s-ro" });
        defer r_hum.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_hum.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r_hum.stdout, "shim=off restorable=true verified=false") != null);
        try std.testing.expect(std.mem.indexOf(u8, r_hum.stderr, "warning: SHIM_SCOPED_VERIFICATION: 1 command(s) verified under --git-shim=readonly; pass 'metafs status s-ro --git-shim=readonly' to inspect") != null);
    }
    {
        var ro_env = try h.env_map.clone(gpa);
        defer ro_env.deinit();
        try ro_env.put("METAFS_GIT_SHIM_MODE", "readonly");

        var st_s_ro = try drv.checkPoint("s", &ro_env, .{
            .cmd_argv = git_argv,
            .cmd_preview = git_preview,
            .expect_reported_shim = "readonly",
            .expect_verified = true,
            .expect_has_cmd = true,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_s_ro.deinit(gpa);

        // CLI `--git-shim=off` overrides `METAFS_GIT_SHIM_MODE=readonly`!
        var st_s_override_off = try drv.checkPoint("s", &ro_env, .{
            .cmd_argv = git_argv,
            .cmd_preview = git_preview,
            .status_git_shim_flag = "off",
            .expect_reported_shim = "off",
            .expect_has_cmd = false,
            .expect_oracle_nonzero = true,
            .expect_shim_scoped_warning = false,
            .seeds_expect = .hex64,
        });
        defer st_s_override_off.deinit(gpa);

        // And the `git_shim = "off"` command is NOT advertised while `METAFS_GIT_SHIM_MODE=readonly`!
        var st_s_ro_cross = try drv.checkPoint("s", &ro_env, .{
            .cmd_argv = trk_argv,
            .cmd_preview = trk_preview,
            .expect_has_cmd = false,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_s_ro_cross.deinit(gpa);

        // Run in-process read-only status under `METAFS_GIT_SHIM_MODE=readonly` so in-process RV probes observe both modes.
        try std.testing.expect(h.env_map.get("METAFS_GIT_SHIM_MODE") == null);
        try h.env_map.put("METAFS_GIT_SHIM_MODE", "readonly");
        defer _ = h.env_map.swapRemove("METAFS_GIT_SHIM_MODE");
        const st_inproc = try h.runCli(&.{ "metafs", "status", "s", "--json" });
        defer st_inproc.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, st_inproc.code);
    }

    // 3. Withholding from `verified_commands`: leading env redaction, `--lock`, self-mutating one-shot
    //    commands (both untracked `once.txt` and `.gitignore`d `once.flag`), and `cmd_preview` collision.
    const wh_work = try drv.createWs(&.{ "create", "wh", "--json" });
    defer gpa.free(wh_work);

    // 3a. Leading `KEY=VAL` redaction -> lossy preview withheld.
    try std.testing.expectEqual(@as(u8, 0), try drv.execExit(null, &.{
        "exec", "wh", "--jobs", "1", "--", "env", "SECRET_TOKEN=topsecret", "sh", "-c", "true",
    }));
    {
        var st_env = try drv.checkPoint("wh", null, .{
            .cmd_argv = &.{ "env", "SECRET_TOKEN=topsecret", "sh", "-c", "true" },
            .cmd_preview = "env SECRET_TOKEN=*** sh -c true",
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_env.deinit(gpa);
    }

    // 3b. `--lock` run -> resource-serialized run withheld from flat `verified_commands`.
    try std.testing.expectEqual(@as(u8, 0), try drv.execExit(null, &.{
        "exec", "wh", "--jobs", "1", "--lock", "db", "--", "sh", "-c", "true",
    }));
    {
        var st_lock = try drv.checkPoint("wh", null, .{
            .cmd_argv = &.{ "sh", "-c", "true" },
            .cmd_preview = "sh -c true",
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_lock.deinit(gpa);
    }

    // 3c. Self-mutating one-shot commands (untracked `once.txt` AND ignored `once.flag`) NEVER get `verified: true`.
    try std.testing.expectEqual(@as(u8, 0), try drv.execExit(null, &.{
        "exec", "wh", "--jobs", "1", "--", "sh", "-c", "test ! -f once.txt && touch once.txt",
    }));
    {
        var st_once = try drv.checkPoint("wh", null, .{
            .cmd_argv = &.{ "sh", "-c", "test ! -f once.txt && touch once.txt" },
            .cmd_preview = "sh -c test ! -f once.txt && touch once.txt",
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_exit = 1,
            .seeds_expect = .hex64,
        });
        defer st_once.deinit(gpa);
    }
    try std.testing.expectEqual(@as(u8, 0), try drv.execExit(null, &.{
        "exec", "wh", "--jobs", "1", "--", "sh", "-c", "test ! -f once.flag && touch once.flag",
    }));
    {
        var st_once_ign = try drv.checkPoint("wh", null, .{
            .cmd_argv = &.{ "sh", "-c", "test ! -f once.flag && touch once.flag" },
            .cmd_preview = "sh -c test ! -f once.flag && touch once.flag",
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_exit = 1,
            .seeds_expect = .hex64,
        });
        defer st_once_ign.deinit(gpa);
    }

    // 3d. Preview collision: `["sh", "-c", "echo a  b"]` vs `["sh", "-c", "echo", "a", " b"]` both format
    //     to `"sh -c echo a  b"` with distinct `cmd_id`s and MUST be withheld once colliding!
    const col_preview = "sh -c echo a  b";
    try std.testing.expectEqual(@as(u8, 0), try drv.execExit(null, &.{
        "exec", "wh", "--jobs", "1", "--", "sh", "-c", "echo a  b",
    }));
    {
        var st_pre_col = try drv.checkPoint("wh", null, .{
            .cmd_argv = &.{ "sh", "-c", "echo a  b" },
            .cmd_preview = col_preview,
            .expect_verified = true,
            .expect_has_cmd = true,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_pre_col.deinit(gpa);
    }
    try std.testing.expectEqual(@as(u8, 0), try drv.execExit(null, &.{
        "exec", "wh", "--jobs", "1", "--", "sh", "-c", "echo", "a", " b",
    }));
    {
        var st_post_col = try drv.checkPoint("wh", null, .{
            .cmd_argv = &.{ "sh", "-c", "echo a  b" },
            .cmd_preview = col_preview,
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_post_col.deinit(gpa);
    }

    // 4. Chronological `Green -> Fail -> Fail (ZERO_PROGRESS_RETRY) -> Green` on identical `(state_digest, seeds_digest)`,
    //    `--no-slot` failure revocation, and mutating failure (`rm -f cache.flag && exit 1`) revocation on pre-exec state!
    const rev_work = try drv.createWs(&.{ "create", "rev", "--json" });
    defer gpa.free(rev_work);
    try h.writeFile(rev_work, "cache.flag", "good");

    const witness_path = try std.fmt.allocPrint(gpa, "/tmp/mfs-wit-{s}", .{&h.tmp.sub_path});
    defer gpa.free(witness_path);
    defer Dir.cwd().deleteFile(h.io, witness_path) catch {};
    const writeWitness = struct {
        fn call(io_arg: Io, path: []const u8) !void {
            try Dir.cwd().writeFile(io_arg, .{ .sub_path = path, .data = "1" });
        }
    }.call;
    try writeWitness(h.io, witness_path);

    const wit_script = try std.fmt.allocPrint(gpa, "test -f '{s}'", .{witness_path});
    defer gpa.free(wit_script);
    const wit_script_z = try gpa.dupeZ(u8, wit_script);
    defer gpa.free(wit_script_z);
    const wit_argv: []const []const u8 = &.{ "sh", "-c", wit_script };
    const wit_preview = try std.fmt.allocPrint(gpa, "sh -c {s}", .{wit_script});
    defer gpa.free(wit_preview);
    try std.testing.expect(wit_preview.len <= 240);

    // 4a. Green #1 -> `verified: true`.
    try std.testing.expectEqual(@as(u8, 0), try drv.execExit(null, &.{
        "exec", "rev", "--jobs", "1", "--", "sh", "-c", wit_script,
    }));
    var st_rev_g1 = try drv.checkPoint("rev", null, .{
        .cmd_argv = wit_argv,
        .cmd_preview = wit_preview,
        .expect_verified = true,
        .expect_has_cmd = true,
        .expect_oracle_exit = 0,
        .expect_failed_count = 0,
        .expect_zpr_warning = false,
        .seeds_expect = .hex64,
    });
    defer st_rev_g1.deinit(gpa);

    // 4b. Fail #1 on identical `(state_digest, seeds_digest)` (run silent `test -f` once via `runCliCode` as well
    //     or subproc — zero stdout written! Running Fail #1 via subproc and Fail #2 via in-process `runCliCode`
    //     exercises BOTH the external binary and in-process `core.rv` revocation counter!).
    try Dir.cwd().deleteFile(h.io, witness_path);
    try std.testing.expectEqual(@as(u8, 1), try drv.execExit(null, &.{
        "exec", "rev", "--jobs", "1", "--", "sh", "-c", wit_script,
    }));
    {
        var st_rev_f1 = try drv.checkPoint("rev", null, .{
            .cmd_argv = wit_argv,
            .cmd_preview = wit_preview,
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_exit = 1,
            .expect_failed_count = 1,
            .expect_zpr_warning = false,
            .seeds_expect = .hex64,
        });
        defer st_rev_f1.deinit(gpa);
        try std.testing.expectEqualStrings(st_rev_g1.state_digest, st_rev_f1.state_digest);
        try std.testing.expectEqualStrings(st_rev_g1.seeds_digest.?, st_rev_f1.seeds_digest.?);

        // Historical green MUST still remain visible in `here.observed` and `metafs log rev --json`!
        var st_j = try drv.runJsonOk(null, "status", &.{ "status", "rev", "--json" });
        defer st_j.deinit();
        var saw_obs_green = false;
        var saw_obs_fail = false;
        for (st_j.value.object.get("data").?.object.get("here").?.object.get("observed").?.array.items) |ov| {
            if (ov.object.get("exit_code")) |ec| {
                if (ec == .integer and ec.integer == 0) saw_obs_green = true;
                if (ec == .integer and ec.integer == 1) saw_obs_fail = true;
            }
        }
        try std.testing.expect(saw_obs_green and saw_obs_fail);

        var log_j = try drv.runJsonOk(null, "log", &.{ "log", "rev", "--limit", "20", "--json" });
        defer log_j.deinit();
        var saw_log_green = false;
        var saw_log_fail = false;
        for (log_j.value.object.get("data").?.object.get("steps").?.array.items) |sv| {
            if (sv.object.get("exit_code")) |ec| {
                if (ec == .integer and ec.integer == 0) saw_log_green = true;
                if (ec == .integer and ec.integer == 1) saw_log_fail = true;
            }
        }
        try std.testing.expect(saw_log_green and saw_log_fail);
    }

    // 4c. Fail #2 -> `fail_count == 2`, `ZERO_PROGRESS_RETRY` warning emitted, `zero_progress_retry: true` in log.
    try std.testing.expectEqual(@as(u8, 1), try drv.execExit(null, &.{
        "exec", "rev", "--jobs", "1", "--", "sh", "-c", wit_script,
    }));
    {
        var st_rev_f2 = try drv.checkPoint("rev", null, .{
            .cmd_argv = wit_argv,
            .cmd_preview = wit_preview,
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_exit = 1,
            .expect_failed_count = 2,
            .expect_zpr_warning = true,
            .seeds_expect = .hex64,
        });
        defer st_rev_f2.deinit(gpa);

        var log_j = try drv.runJsonOk(null, "log", &.{ "log", "rev", "--limit", "10", "--json" });
        defer log_j.deinit();
        const steps = log_j.value.object.get("data").?.object.get("steps").?.array.items;
        try std.testing.expect(steps[0].object.get("zero_progress_retry").?.bool);
    }

    // 4d. Green #2 -> restores `verified: true` and clears `failed_at_digest` / `ZERO_PROGRESS_RETRY`.
    try writeWitness(h.io, witness_path);
    try std.testing.expectEqual(@as(u8, 0), try drv.execExit(null, &.{
        "exec", "rev", "--jobs", "1", "--", "sh", "-c", wit_script,
    }));
    {
        var st_rev_g2 = try drv.checkPoint("rev", null, .{
            .cmd_argv = wit_argv,
            .cmd_preview = wit_preview,
            .expect_verified = true,
            .expect_has_cmd = true,
            .expect_oracle_exit = 0,
            .expect_failed_count = 0,
            .expect_zpr_warning = false,
            .seeds_expect = .hex64,
        });
        defer st_rev_g2.deinit(gpa);
    }

    // 4e. `--no-slot` failure revokes prior green (executed via silent zero-stdout `runCliCode` as well as
    //     verified externally via `checkPoint` so in-process RV revocation probe is guaranteed to fire!).
    try Dir.cwd().deleteFile(h.io, witness_path);
    {
        const rc_noslot = try h.runCliCode(&.{ "metafs", "exec", "rev", "--no-slot", "--", "sh", "-c", wit_script_z });
        defer rc_noslot.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), rc_noslot.code);
    }
    {
        var st_after_noslot = try drv.checkPoint("rev", null, .{
            .cmd_argv = wit_argv,
            .cmd_preview = wit_preview,
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_exit = 1,
            .seeds_expect = .hex64,
        });
        defer st_after_noslot.deinit(gpa);
    }

    // 4f. Mutating failure (`rm -f cache.flag && exit 1` when witness absent) revokes prior green on
    //     the pre-execution `(state_digest, seeds_digest)`!
    try writeWitness(h.io, witness_path);
    const mut_script = try std.fmt.allocPrint(gpa, "test -f '{s}' || {{ rm -f cache.flag && exit 1; }}", .{witness_path});
    defer gpa.free(mut_script);
    const mut_script_z = try gpa.dupeZ(u8, mut_script);
    defer gpa.free(mut_script_z);
    const mut_argv: []const []const u8 = &.{ "sh", "-c", mut_script };
    const mut_preview = try std.fmt.allocPrint(gpa, "sh -c {s}", .{mut_script});
    defer gpa.free(mut_preview);
    try std.testing.expect(mut_preview.len <= 240);

    try std.testing.expectEqual(@as(u8, 0), try drv.execExit(null, &.{
        "exec", "rev", "--jobs", "1", "--", "sh", "-c", mut_script,
    }));
    const rev_sib_work = try drv.forkWs(&.{ "fork", "rev", "rev-sib", "--json" });
    defer gpa.free(rev_sib_work);
    {
        var st_sib_pre = try drv.checkPoint("rev-sib", null, .{
            .cmd_argv = mut_argv,
            .cmd_preview = mut_preview,
            .expect_verified = true,
            .expect_has_cmd = true,
            .expect_oracle_exit = 0,
            .seeds_expect = .hex64,
        });
        defer st_sib_pre.deinit(gpa);
    }

    try Dir.cwd().deleteFile(h.io, witness_path);
    {
        // Silent zero-stdout pooled mutating failure via `runCliCode` exercises in-process pooled revocation too.
        const rc_mut = try h.runCliCode(&.{ "metafs", "exec", "rev", "--jobs", "1", "--", "sh", "-c", mut_script_z });
        defer rc_mut.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), rc_mut.code);
    }
    try std.testing.expect(!h.fileExists(rev_work, "cache.flag"));

    // Both `rev-sib` (still sitting at pre-exec `(T_pre, S_good)`) AND `rev` once `cache.flag` is restored
    // back to `"good"` MUST have their prior green revoked (`verified == false`)!
    {
        var st_sib_post = try drv.checkPoint("rev-sib", null, .{
            .cmd_argv = mut_argv,
            .cmd_preview = mut_preview,
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_exit = 1,
            .seeds_expect = .hex64,
        });
        defer st_sib_post.deinit(gpa);
    }
    try h.writeFile(rev_work, "cache.flag", "good");
    {
        var st_rev_restored = try drv.checkPoint("rev", null, .{
            .cmd_argv = mut_argv,
            .cmd_preview = mut_preview,
            .expect_verified = false,
            .expect_has_cmd = false,
            .expect_oracle_exit = 1,
            .seeds_expect = .hex64,
        });
        defer st_rev_restored.deinit(gpa);
    }

    if (comptime has_verify_rv_probes) {
        try core.rv.expectAllHitSince(rv_before, &.{
            .verify_reuse_qualified_hit,
            .verify_reuse_rejected_input_or_env,
            .verify_revoked_by_newer_failure,
        });
    }

    try h.assertGlobalInvariants(host_base, .{ .run_fsck = true });
}
