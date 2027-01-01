//! CLI v2 handlers for `env`, `exec`, `try`, and `leases`,
//! plus universal concurrency env, dual-layer config, dynamic lock, and warm-command runners.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const args_mod = @import("args.zig");
const json_mod = @import("json.zig");
const commands = @import("commands.zig");
const warm_cache = @import("warm_cache.zig");
const git_shim = @import("git_shim.zig");
const zig_shim = @import("zig_shim.zig");
const bindings_cli = @import("bindings.zig");

const Io = std.Io;
const Dir = Io.Dir;

var active_child_pgid: std.atomic.Value(std.posix.pid_t) = .init(0);
var active_forwarded_sig: std.atomic.Value(c_int) = .init(0);

fn forwardSignalHandler(sig: std.posix.SIG) callconv(.c) void {
    active_forwarded_sig.store(@intCast(@intFromEnum(sig)), .release);
    const pgid = active_child_pgid.load(.acquire);
    if (pgid > 0) {
        _ = std.c.kill(-pgid, sig);
    }
}

pub const NodeEffectiveConfig = struct {
    schema_version: u32 = 2,
    git_shim: []const u8 = "off",
    build: core.BuildConfig = .{},
    seed_include: []const []const u8 = &.{},
    ephemeral_exclude: []const []const u8 = &.{},
    exclude_dirs: []const []const u8 = &.{},
    warm_dirs: []const core.WarmDirConfig = &.{},
    resources: ?core.ResourcesConfig = null,
    bindings_spec: ?core.BindingsConfig = null,
    bindings_frozen: ?core.FrozenBindings = null,
};

pub const BindChildFn = *const fn (ctx: ?*anyopaque, child_pgid: i64, pgid_start_ms: i64) anyerror!void;

pub const BarrierSpawnOptions = struct {
    argv: []const []const u8,
    cwd: []const u8,
    env_map: *const std.process.Environ.Map,
    install_signals: bool = false,
    redirect_stdout_to_stderr: bool = false,
    bind_ctx: ?*anyopaque = null,
    bind_cb: ?BindChildFn = null,
    diag_errno: ?*c_int = null,
};

pub const BarrierSpawnResult = struct {
    exit_code: u8,
    child_pgid: i64,
    /// Non-null ONLY when the direct child terminated due to a signal (`WIFSIGNALED`).
    term_signal: ?c_int = null,
    /// Non-null when `metafs` caught and forwarded `SIGINT`/`SIGTERM` to `-child_pgid`,
    /// even if the direct child trapped the signal and exited normally (`WIFEXITED`).
    forwarded_signal: ?c_int = null,
    cpu_ms: ?i64 = null,
    max_proc_rss_mb: ?i64 = null,
};

pub const BarrierSpawnError = error{
    ExecutableNotFound,
    InvalidArgument,
    PipeFailed,
    ForkFailed,
    SetpgidFailed,
    SlotBindFailed,
    ExecFailed,
    WaitFailed,
    OutOfMemory,
};

fn closeFd(fd: *std.c.fd_t) void {
    if (fd.* >= 0) {
        _ = std.c.close(fd.*);
        fd.* = -1;
    }
}

fn setCloexec(fd: std.c.fd_t) bool {
    return std.c.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) == 0;
}

fn isExecutableFile(io: Io, path_z: [:0]const u8) bool {
    const st = Dir.cwd().statFile(io, path_z, .{ .follow_symlinks = true }) catch return false;
    if (st.kind == .directory) return false;
    return std.c.access(path_z.ptr, std.c.X_OK) == 0;
}

fn resolveExecutablePath(
    allocator: std.mem.Allocator,
    io: Io,
    argv0: []const u8,
    cwd: []const u8,
    env_map: *const std.process.Environ.Map,
) BarrierSpawnError![:0]u8 {
    if (argv0.len == 0) return error.InvalidArgument;

    if (std.mem.indexOfScalar(u8, argv0, '/') != null) {
        if (Dir.path.isAbsolute(argv0)) {
            const path_z = try allocator.dupeZ(u8, argv0);
            errdefer allocator.free(path_z);
            if (!isExecutableFile(io, path_z)) return error.ExecutableNotFound;
            return path_z;
        }
        const abs_cwd = commands.realPathOwned(allocator, io, cwd) catch return error.ExecutableNotFound;
        defer allocator.free(abs_cwd);
        const joined = try Dir.path.join(allocator, &.{ abs_cwd, argv0 });
        defer allocator.free(joined);
        const path_z = try allocator.dupeZ(u8, joined);
        errdefer allocator.free(path_z);
        if (!isExecutableFile(io, path_z)) return error.ExecutableNotFound;
        return path_z;
    }

    const path_env = env_map.get("PATH") orelse return error.ExecutableNotFound;
    var abs_cwd_opt: ?[]u8 = null;
    defer if (abs_cwd_opt) |c| allocator.free(c);

    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |raw_dir| {
        const dir_part = if (raw_dir.len == 0) "." else raw_dir;
        const cand = if (Dir.path.isAbsolute(dir_part))
            try Dir.path.join(allocator, &.{ dir_part, argv0 })
        else blk: {
            if (abs_cwd_opt == null) {
                abs_cwd_opt = commands.realPathOwned(allocator, io, cwd) catch return error.ExecutableNotFound;
            }
            break :blk try Dir.path.join(allocator, &.{ abs_cwd_opt.?, dir_part, argv0 });
        };
        defer allocator.free(cand);
        const cand_z = try allocator.dupeZ(u8, cand);
        if (isExecutableFile(io, cand_z)) return cand_z;
        allocator.free(cand_z);
    }
    return error.ExecutableNotFound;
}

fn writeExecErrno(fd: std.c.fd_t, err_code: c_int) void {
    const bytes: [*]const u8 = std.mem.asBytes(&err_code).ptr;
    var written: usize = 0;
    while (written < @sizeOf(c_int)) {
        const n = std.c.write(fd, bytes + written, @sizeOf(c_int) - written);
        if (n < 0) {
            if (std.c.errno(n) == .INTR) continue;
            return;
        }
        if (n == 0) return;
        written += @intCast(n);
    }
}

extern "c" fn wait4(pid: std.c.pid_t, status: *c_int, options: c_int, ru: *std.c.rusage) std.c.pid_t;

const Wait4Outcome = struct {
    status: c_int,
    cpu_ms: i64,
    max_proc_rss_mb: i64,
};

fn tvToMicros(tv: anytype) i64 {
    const sec: i64 = @intCast(if (@hasField(@TypeOf(tv), "sec")) tv.sec else tv.tv_sec);
    const usec: i64 = @intCast(if (@hasField(@TypeOf(tv), "usec")) tv.usec else tv.tv_usec);
    return sec *| 1_000_000 +| usec;
}

fn extractRusageTelemetry(ru: std.c.rusage) struct { cpu_ms: i64, max_proc_rss_mb: i64 } {
    const ut = if (@hasField(std.c.rusage, "utime")) ru.utime else ru.ru_utime;
    const st = if (@hasField(std.c.rusage, "stime")) ru.stime else ru.ru_stime;
    const raw_rss: i64 = @intCast(if (@hasField(std.c.rusage, "maxrss")) ru.maxrss else ru.ru_maxrss);
    const total_us = tvToMicros(ut) +| tvToMicros(st);
    const cpu_ms: i64 = @max(@as(i64, 0), @divTrunc(total_us, 1000));
    // Platform unit guardrail: macOS ru_maxrss is Bytes; Linux/POSIX ru_maxrss is KiB.
    const rss_div: i64 = if (builtin.os.tag == .macos) 1024 * 1024 else 1024;
    const max_rss_mb: i64 = if (raw_rss > 0) @divTrunc(raw_rss, rss_div) else 0;
    return .{ .cpu_ms = cpu_ms, .max_proc_rss_mb = max_rss_mb };
}

fn wait4Retry(pid: std.c.pid_t) ?Wait4Outcome {
    var status: c_int = 0;
    var ru: std.c.rusage = std.mem.zeroes(std.c.rusage);
    while (true) {
        const w = wait4(pid, &status, 0, &ru);
        if (w < 0) {
            if (std.c.errno(w) == .INTR) continue;
            return null;
        }
        const tel = extractRusageTelemetry(ru);
        return .{
            .status = status,
            .cpu_ms = tel.cpu_ms,
            .max_proc_rss_mb = tel.max_proc_rss_mb,
        };
    }
}

fn decodeWaitStatus(status: c_int) struct { code: u8, sig: ?c_int } {
    const st_u32: u32 = @bitCast(status);
    if (std.posix.W.IFEXITED(st_u32)) {
        return .{ .code = std.posix.W.EXITSTATUS(st_u32), .sig = null };
    }
    if (std.posix.W.IFSIGNALED(st_u32)) {
        const sig: c_int = @intCast(@intFromEnum(std.posix.W.TERMSIG(st_u32)));
        return .{ .code = @intCast(@min(@as(u32, 255), 128 + @as(u32, @intCast(sig)))), .sig = sig };
    }
    return .{ .code = 1, .sig = null };
}

fn signalName(sig: c_int) []const u8 {
    return if (sig == @intFromEnum(std.posix.SIG.INT))
        "SIGINT"
    else if (sig == @intFromEnum(std.posix.SIG.TERM))
        "SIGTERM"
    else if (sig == @intFromEnum(std.posix.SIG.KILL))
        "SIGKILL"
    else
        "SIGNAL";
}

pub fn spawnWithLaunchBarrier(
    allocator: std.mem.Allocator,
    io: Io,
    opts: BarrierSpawnOptions,
) BarrierSpawnError!BarrierSpawnResult {
    if (opts.argv.len == 0 or opts.argv[0].len == 0) return error.InvalidArgument;
    core.rv.require(opts.cwd.len > 0, "exec_barrier_cwd_non_empty") catch return error.InvalidArgument;

    const exe_z = try resolveExecutablePath(allocator, io, opts.argv[0], opts.cwd, opts.env_map);
    defer allocator.free(exe_z);

    const cwd_z = try allocator.dupeZ(u8, opts.cwd);
    defer allocator.free(cwd_z);

    var argv_z = try allocator.alloc([:0]u8, opts.argv.len);
    var argv_built: usize = 0;
    defer {
        for (argv_z[0..argv_built]) |s| allocator.free(s);
        allocator.free(argv_z);
    }
    const argv_ptrs = try allocator.allocSentinel(?[*:0]const u8, opts.argv.len, null);
    defer allocator.free(argv_ptrs);
    for (opts.argv, 0..) |arg, i| {
        argv_z[i] = try allocator.dupeZ(u8, arg);
        argv_built += 1;
        argv_ptrs[i] = argv_z[i].ptr;
    }

    var envp_z: std.ArrayList([:0]u8) = .empty;
    defer {
        for (envp_z.items) |s| allocator.free(s);
        envp_z.deinit(allocator);
    }
    var env_it = opts.env_map.iterator();
    while (env_it.next()) |kv| {
        const pair_z = try std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ kv.key_ptr.*, kv.value_ptr.* }, 0);
        errdefer allocator.free(pair_z);
        try envp_z.append(allocator, pair_z);
    }
    const envp_ptrs = try allocator.allocSentinel(?[*:0]const u8, envp_z.items.len, null);
    defer allocator.free(envp_ptrs);
    for (envp_z.items, 0..) |entry, i| {
        envp_ptrs[i] = entry.ptr;
    }

    var go_pipe: [2]std.c.fd_t = .{ -1, -1 };
    var exec_err_pipe: [2]std.c.fd_t = .{ -1, -1 };
    defer {
        closeFd(&go_pipe[0]);
        closeFd(&go_pipe[1]);
        closeFd(&exec_err_pipe[0]);
        closeFd(&exec_err_pipe[1]);
    }
    if (std.c.pipe(&go_pipe) != 0) return error.PipeFailed;
    if (std.c.pipe(&exec_err_pipe) != 0) return error.PipeFailed;
    if (!setCloexec(go_pipe[0]) or !setCloexec(go_pipe[1]) or
        !setCloexec(exec_err_pipe[0]) or !setCloexec(exec_err_pipe[1]))
    {
        return error.PipeFailed;
    }

    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;

    if (pid == 0) {
        _ = std.c.close(go_pipe[1]);
        _ = std.c.close(exec_err_pipe[0]);

        var go_byte: [1]u8 = undefined;
        while (true) {
            const n = std.c.read(go_pipe[0], &go_byte, 1);
            if (n < 0) {
                if (std.c.errno(n) == .INTR) continue;
                _ = std.c.close(go_pipe[0]);
                _ = std.c.close(exec_err_pipe[1]);
                std.c._exit(126);
            }
            if (n != 1 or go_byte[0] != 'G') {
                _ = std.c.close(go_pipe[0]);
                _ = std.c.close(exec_err_pipe[1]);
                std.c._exit(126);
            }
            break;
        }
        _ = std.c.close(go_pipe[0]);

        if (opts.redirect_stdout_to_stderr) {
            const dup_rc = std.c.dup2(std.posix.STDERR_FILENO, std.posix.STDOUT_FILENO);
            if (dup_rc < 0) {
                writeExecErrno(exec_err_pipe[1], @intFromEnum(std.c.errno(dup_rc)));
                _ = std.c.close(exec_err_pipe[1]);
                std.c._exit(127);
            }
        }

        const chdir_rc = std.c.chdir(cwd_z.ptr);
        if (chdir_rc != 0) {
            writeExecErrno(exec_err_pipe[1], @intFromEnum(std.c.errno(chdir_rc)));
            _ = std.c.close(exec_err_pipe[1]);
            std.c._exit(127);
        }
        const exec_rc = std.c.execve(exe_z.ptr, argv_ptrs.ptr, envp_ptrs.ptr);
        writeExecErrno(exec_err_pipe[1], @intFromEnum(std.c.errno(exec_rc)));
        _ = std.c.close(exec_err_pipe[1]);
        std.c._exit(127);
    }

    closeFd(&go_pipe[0]);
    closeFd(&exec_err_pipe[1]);
    if (std.c.setpgid(pid, pid) != 0) {
        closeFd(&go_pipe[1]);
        closeFd(&exec_err_pipe[0]);
        if (std.c.kill(-pid, std.posix.SIG.KILL) != 0) {
            _ = std.c.kill(pid, std.posix.SIG.KILL);
        }
        _ = wait4Retry(pid);
        return error.SetpgidFailed;
    }

    std.debug.assert(pid > 0);
    const pgid: i64 = @intCast(pid);
    if (opts.bind_cb) |cb| {
        const pgid_start_ms = store.getProcessStartTimeMs(pgid) orelse 0;
        cb(opts.bind_ctx, pgid, pgid_start_ms) catch {
            closeFd(&go_pipe[1]);
            closeFd(&exec_err_pipe[0]);
            if (std.c.kill(-pid, std.posix.SIG.KILL) != 0) {
                _ = std.c.kill(pid, std.posix.SIG.KILL);
            }
            _ = wait4Retry(pid);
            return error.SlotBindFailed;
        };
    }

    var prev_int: std.posix.Sigaction = undefined;
    var prev_term: std.posix.Sigaction = undefined;
    if (opts.install_signals) {
        std.debug.assert(active_child_pgid.load(.acquire) == 0);
        active_forwarded_sig.store(0, .release);
        active_child_pgid.store(pid, .release);
        const sa: std.posix.Sigaction = .{
            .handler = .{ .handler = forwardSignalHandler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.INT, &sa, &prev_int);
        std.posix.sigaction(std.posix.SIG.TERM, &sa, &prev_term);
    }
    defer if (opts.install_signals) {
        std.posix.sigaction(std.posix.SIG.INT, &prev_int, null);
        std.posix.sigaction(std.posix.SIG.TERM, &prev_term, null);
        active_child_pgid.store(0, .release);
        active_forwarded_sig.store(0, .release);
    };

    const go_tok = [1]u8{'G'};
    var go_ok = false;
    while (true) {
        const wn = std.c.write(go_pipe[1], &go_tok, 1);
        if (wn < 0) {
            if (std.c.errno(wn) == .INTR) continue;
            break;
        }
        go_ok = wn == 1;
        break;
    }
    closeFd(&go_pipe[1]);
    if (!go_ok) {
        if (opts.diag_errno) |p| p.* = -1;
        closeFd(&exec_err_pipe[0]);
        _ = wait4Retry(pid);
        return error.ExecFailed;
    }

    var exec_errno: c_int = 0;
    const err_bytes: [*]u8 = std.mem.asBytes(&exec_errno).ptr;
    var err_read: usize = 0;
    while (err_read < @sizeOf(c_int)) {
        const rn = std.c.read(exec_err_pipe[0], err_bytes + err_read, @sizeOf(c_int) - err_read);
        if (rn < 0) {
            if (std.c.errno(rn) == .INTR) continue;
            break;
        }
        if (rn == 0) break;
        err_read += @intCast(rn);
    }
    closeFd(&exec_err_pipe[0]);
    if (err_read > 0) {
        if (opts.diag_errno) |p| p.* = exec_errno;
        _ = wait4Retry(pid);
        return error.ExecFailed;
    }

    const w4 = wait4Retry(pid) orelse return error.WaitFailed;
    const fwd_raw: c_int = if (opts.install_signals) active_forwarded_sig.swap(0, .acq_rel) else 0;
    const dec = decodeWaitStatus(w4.status);
    return .{
        .exit_code = dec.code,
        .child_pgid = pgid,
        .term_signal = dec.sig,
        .forwarded_signal = if (fwd_raw != 0) fwd_raw else null,
        .cpu_ms = w4.cpu_ms,
        .max_proc_rss_mb = w4.max_proc_rss_mb,
    };
}

pub const ExecStepBeginCtx = struct {
    repo_db: *store.Db,
    input: store.BeginExecStepInput,
    step_begun: *bool,
    run_t0_ms: *i64,
};

pub const SlotBindCtx = struct {
    io: Io,
    db: *store.Db,
    locks_dir: []const u8,
    slot_id: ?i64,
    lock_ids: []const i64,
    out_child_pgid: *i64,
    exec_step_begin: ?*ExecStepBeginCtx = null,
};

pub fn bindSlotCb(raw_ctx: ?*anyopaque, pgid: i64, pgid_start_ms: i64) anyerror!void {
    const bctx: *SlotBindCtx = @ptrCast(@alignCast(raw_ctx.?));
    if (bctx.slot_id) |sid| {
        try store.bindBuildSlotToChildPgid(bctx.io, bctx.db, bctx.locks_dir, sid, pgid, pgid_start_ms);
    }
    if (bctx.lock_ids.len > 0) {
        try store.bindChildPgidToLocks(bctx.io, bctx.db, bctx.locks_dir, bctx.lock_ids, pgid, pgid_start_ms);
    }
    bctx.out_child_pgid.* = pgid;
    if (bctx.exec_step_begin) |esb| {
        const t_now = commands.nowMs(bctx.io);
        esb.run_t0_ms.* = t_now;
        var in = esb.input;
        in.started_at_ms = t_now;
        if (store.beginExecStep(esb.repo_db, in)) |_| {
            esb.step_begun.* = true;
        } else |_| {}
    }
}

pub fn freeStringList(allocator: std.mem.Allocator, list: [][]u8) void {
    for (list) |s| allocator.free(s);
    allocator.free(list);
}

pub fn decodeStringListJson(allocator: std.mem.Allocator, raw_json: []const u8) ![][]u8 {
    var parsed = std.json.parseFromSlice([]const []const u8, allocator, raw_json, .{ .allocate = .alloc_always }) catch {
        return try allocator.alloc([]u8, 0);
    };
    defer parsed.deinit();
    var out = try allocator.alloc([]u8, parsed.value.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |s| allocator.free(s);
        allocator.free(out);
    }
    for (parsed.value, 0..) |s, i| {
        out[i] = try allocator.dupe(u8, s);
        built += 1;
    }
    return out;
}

pub fn encodeStringListJson(allocator: std.mem.Allocator, items: []const []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, items, .{});
}

pub fn encodeNodeEffectiveConfig(allocator: std.mem.Allocator, cfg: NodeEffectiveConfig) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, cfg, .{});
}

pub fn decodeNodeEffectiveConfig(
    allocator: std.mem.Allocator,
    raw_json: []const u8,
) !?std.json.Parsed(NodeEffectiveConfig) {
    const trimmed = std.mem.trim(u8, raw_json, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "{}")) return null;
    // Ignore unknown fields so legacy v1.x `metadata_json` (`adapters`/`rust`/`zig`) decodes cleanly.
    return std.json.parseFromSlice(NodeEffectiveConfig, allocator, trimmed, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch null;
}

fn checkNoLegacyAdaptersKey(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var val_parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always }) catch return error.InvalidConfig;
    defer val_parsed.deinit();
    if (val_parsed.value != .object) return error.InvalidConfig;
    if (val_parsed.value.object.contains("adapters")) return error.LegacyAdaptersRemoved;
}

fn parseAndValidateConfig(
    allocator: std.mem.Allocator,
    bytes: []const u8,
) !std.json.Parsed(core.MetafsConfig) {
    try checkNoLegacyAdaptersKey(allocator, bytes);
    var parsed = core.parseConfig(allocator, bytes) catch return error.InvalidConfig;
    errdefer parsed.deinit();
    if (parsed.value.version != 1 and parsed.value.version != 2) return error.InvalidConfig;
    if (core.GitShimMode.fromString(parsed.value.git_shim) == null) return error.InvalidConfig;
    try core.validateWarmDirsConfig(allocator, parsed.value.warm_dirs);
    if (parsed.value.resources) |*res| {
        if (!core.validateResourcesConfig(res)) return error.InvalidConfig;
    }
    return parsed;
}

fn readOptionalFileAlloc(
    allocator: std.mem.Allocator,
    io: Io,
    path: []const u8,
    limit: usize,
) !?[]u8 {
    return Dir.cwd().readFileAlloc(io, path, allocator, .limited(limit)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

fn mergeJsonObjectKeys(
    arena: std.mem.Allocator,
    dst: *std.json.ObjectMap,
    src: *const std.json.ObjectMap,
    deep_keys: []const []const u8,
) !void {
    var it = src.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const src_val = kv.value_ptr.*;
        var should_deep = false;
        for (deep_keys) |dk| {
            if (std.mem.eql(u8, key, dk)) {
                should_deep = true;
                break;
            }
        }
        if (should_deep and src_val == .object) {
            if (dst.getPtr(key)) |dst_ptr| {
                if (dst_ptr.* == .object) {
                    if (std.mem.eql(u8, key, "bindings")) {
                        try mergeJsonObjectKeys(arena, &dst_ptr.object, &src_val.object, &.{ "port_pool", "shared", "env" });
                    } else {
                        try mergeJsonObjectKeys(arena, &dst_ptr.object, &src_val.object, &.{});
                    }
                    continue;
                }
            }
        }
        try dst.put(arena, key, src_val);
    }
}

pub fn loadMetafsConfig(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    explicit_path_opt: ?[]const u8,
) !?std.json.Parsed(core.MetafsConfig) {
    if (explicit_path_opt) |cfg_path| {
        const bytes = try Dir.cwd().readFileAlloc(io, cfg_path, allocator, .limited(1024 * 1024));
        defer allocator.free(bytes);
        return try parseAndValidateConfig(allocator, bytes);
    }

    const shared_path = try Dir.path.join(allocator, &.{ host_root, ".metafs.json" });
    defer allocator.free(shared_path);
    const local_path = try Dir.path.join(allocator, &.{ host_root, ".metafs", "config.json" });
    defer allocator.free(local_path);

    const shared_bytes = try readOptionalFileAlloc(allocator, io, shared_path, 1024 * 1024);
    defer if (shared_bytes) |b| allocator.free(b);
    const local_bytes = try readOptionalFileAlloc(allocator, io, local_path, 1024 * 1024);
    defer if (local_bytes) |b| allocator.free(b);

    if (shared_bytes == null and local_bytes == null) return null;
    if (shared_bytes != null and local_bytes == null) {
        return try parseAndValidateConfig(allocator, shared_bytes.?);
    }
    if (shared_bytes == null and local_bytes != null) {
        return try parseAndValidateConfig(allocator, local_bytes.?);
    }

    // Validate both layers strictly so typos in either file fail closed.
    {
        var v_shared = try parseAndValidateConfig(allocator, shared_bytes.?);
        v_shared.deinit();
        var v_local = try parseAndValidateConfig(allocator, local_bytes.?);
        v_local.deinit();
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base_val = std.json.parseFromSliceLeaky(std.json.Value, arena, shared_bytes.?, .{ .allocate = .alloc_always }) catch return error.InvalidConfig;
    const local_val = std.json.parseFromSliceLeaky(std.json.Value, arena, local_bytes.?, .{ .allocate = .alloc_always }) catch return error.InvalidConfig;
    if (base_val != .object or local_val != .object) return error.InvalidConfig;

    var merged_obj = base_val.object;
    try mergeJsonObjectKeys(arena, &merged_obj, &local_val.object, &.{ "paths", "build", "resources", "bindings", "slots" });

    const merged_bytes = try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = merged_obj }, .{});
    defer allocator.free(merged_bytes);
    return try parseAndValidateConfig(allocator, merged_bytes);
}

pub fn ensureCacheRoot(allocator: std.mem.Allocator, io: Io, repo_store: []const u8) ![]u8 {
    const cache_dir = try Dir.path.join(allocator, &.{ repo_store, "cache" });
    errdefer allocator.free(cache_dir);
    try Dir.cwd().createDirPath(io, cache_dir);
    return cache_dir;
}

pub fn nodeEphemeralDir(
    allocator: std.mem.Allocator,
    repo_store: []const u8,
    node_id: []const u8,
) ![]u8 {
    return store.projectNodeEphemeralPath(allocator, repo_store, node_id);
}

pub const EffectiveNodeState = struct {
    parsed_node_cfg: ?std.json.Parsed(NodeEffectiveConfig) = null,
    parsed_host_cfg: ?std.json.Parsed(core.MetafsConfig) = null,
    cfg: core.MetafsConfig = .{},
    bindings_frozen: ?core.FrozenBindings = null,

    pub fn deinit(self: *EffectiveNodeState, _: std.mem.Allocator) void {
        if (self.parsed_node_cfg) |*p| p.deinit();
        if (self.parsed_host_cfg) |*p| p.deinit();
    }
};

pub fn loadEffectiveNodeState(
    allocator: std.mem.Allocator,
    io: Io,
    repo: *const store.RepoRecord,
    ws: *const store.WorkspaceRecord,
) !EffectiveNodeState {
    var parsed_node = try decodeNodeEffectiveConfig(allocator, ws.metadata_json);
    errdefer if (parsed_node) |*p| p.deinit();

    var parsed_host: ?std.json.Parsed(core.MetafsConfig) = loadMetafsConfig(allocator, io, repo.host_root_path, null) catch |err| switch (err) {
        error.LegacyAdaptersRemoved, error.InvalidConfig => return err,
        else => null,
    };
    errdefer if (parsed_host) |*p| p.deinit();

    if (parsed_node) |pn| {
        var eff_cfg: core.MetafsConfig = .{
            .version = pn.value.schema_version,
            .git_shim = pn.value.git_shim,
            .paths = .{
                .seed_include = pn.value.seed_include,
                .ephemeral_exclude = pn.value.ephemeral_exclude,
            },
            .exclude_dirs = pn.value.exclude_dirs,
            .warm_dirs = pn.value.warm_dirs,
            .build = pn.value.build,
            .resources = pn.value.resources,
            .bindings = pn.value.bindings_spec,
        };
        if (parsed_host) |ph| {
            if (ph.value.warm_dirs.len > 0) eff_cfg.warm_dirs = ph.value.warm_dirs;
            if (ph.value.resources != null) eff_cfg.resources = ph.value.resources;
            eff_cfg.build.warm_max_mb = ph.value.build.warm_max_mb;
        }
        return .{
            .parsed_node_cfg = parsed_node,
            .parsed_host_cfg = parsed_host,
            .cfg = eff_cfg,
            .bindings_frozen = pn.value.bindings_frozen,
        };
    }

    const cfg: core.MetafsConfig = if (parsed_host) |p| p.value else .{};
    return .{
        .parsed_node_cfg = null,
        .parsed_host_cfg = parsed_host,
        .cfg = cfg,
    };
}

pub const OwnedEnvList = struct {
    entries: []core.EnvEntry = &.{},

    pub fn deinit(self: *OwnedEnvList, allocator: std.mem.Allocator) void {
        for (self.entries) |e| {
            allocator.free(e.key);
            allocator.free(e.value);
        }
        allocator.free(self.entries);
        self.* = .{};
    }
};

fn putOwnedEnv(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(core.EnvEntry),
    key: []const u8,
    val: []const u8,
) !void {
    const k = try allocator.dupe(u8, key);
    errdefer allocator.free(k);
    const v = try allocator.dupe(u8, val);
    errdefer allocator.free(v);
    try list.append(allocator, .{ .key = k, .value = v });
}

fn isMakeJobsFlag(tok: []const u8) bool {
    if (std.mem.eql(u8, tok, "-j") or std.mem.eql(u8, tok, "--jobs")) return true;
    if (std.mem.startsWith(u8, tok, "--jobs=") or std.mem.startsWith(u8, tok, "--jobserver-")) return true;
    if (tok.len > 2 and tok[0] == '-' and tok[1] == 'j') {
        for (tok[2..]) |ch| {
            if (ch < '0' or ch > '9') return false;
        }
        return true;
    }
    return false;
}

fn buildMakeflagsWithJobs(
    allocator: std.mem.Allocator,
    caller_makeflags: ?[]const u8,
    jobs: u32,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var saw_j = false;
    if (caller_makeflags) |raw| {
        var it = std.mem.tokenizeAny(u8, raw, " \t");
        while (it.next()) |tok| {
            if (isMakeJobsFlag(tok)) {
                saw_j = true;
            }
            if (out.items.len > 0) try out.append(allocator, ' ');
            try out.appendSlice(allocator, tok);
        }
    }
    if (!saw_j) {
        if (out.items.len > 0) try out.append(allocator, ' ');
        var jbuf: [24]u8 = undefined;
        const jflag = try std.fmt.bufPrint(&jbuf, "-j{d}", .{@max(@as(u32, 1), jobs)});
        try out.appendSlice(allocator, jflag);
    }
    return out.toOwnedSlice(allocator);
}

pub const BaseEnvMeta = struct {
    node_id: ?[]const u8 = null,
    node_name: ?[]const u8 = null,
    work_dir: []const u8,
    base_commit: ?[]const u8 = null,
    git_head: ?[]const u8 = null,
    ephemeral_dir: ?[]const u8 = null,
    build_jobs: u32,
    locks_csv: ?[]const u8 = null,
};

pub fn composeBaseEnvPlan(
    allocator: std.mem.Allocator,
    caller_env: *const std.process.Environ.Map,
    meta: BaseEnvMeta,
) !OwnedEnvList {
    var list: std.ArrayList(core.EnvEntry) = .empty;
    errdefer {
        for (list.items) |e| {
            allocator.free(e.key);
            allocator.free(e.value);
        }
        list.deinit(allocator);
    }

    if (meta.node_id) |nid| try putOwnedEnv(allocator, &list, "METAFS_NODE_ID", nid);
    if (meta.node_name) |nm| try putOwnedEnv(allocator, &list, "METAFS_NODE_NAME", nm);
    try putOwnedEnv(allocator, &list, "METAFS_WORK_DIR", meta.work_dir);
    if (meta.base_commit) |bc| {
        if (bc.len > 0) try putOwnedEnv(allocator, &list, "METAFS_BASE_COMMIT", bc);
    }
    if (meta.git_head) |gh| {
        if (gh.len > 0) try putOwnedEnv(allocator, &list, "METAFS_GIT_HEAD", gh);
    }
    if (meta.ephemeral_dir) |ed| try putOwnedEnv(allocator, &list, "METAFS_EPHEMERAL_DIR", ed);

    const eff_jobs: u32 = @max(@as(u32, 1), meta.build_jobs);
    var jobs_buf: [24]u8 = undefined;
    const jobs_str = try std.fmt.bufPrint(&jobs_buf, "{d}", .{eff_jobs});
    try putOwnedEnv(allocator, &list, "METAFS_BUILD_JOBS", jobs_str);
    try putOwnedEnv(allocator, &list, "CARGO_BUILD_JOBS", jobs_str);
    try putOwnedEnv(allocator, &list, "CMAKE_BUILD_PARALLEL_LEVEL", jobs_str);

    const mf = try buildMakeflagsWithJobs(allocator, caller_env.get("MAKEFLAGS"), eff_jobs);
    defer allocator.free(mf);
    try putOwnedEnv(allocator, &list, "MAKEFLAGS", mf);

    if (meta.locks_csv) |lc| {
        if (lc.len > 0) try putOwnedEnv(allocator, &list, "METAFS_LOCKS", lc);
    }

    return .{ .entries = try list.toOwnedSlice(allocator) };
}

fn needsDotenvQuote(val: []const u8) bool {
    if (val.len == 0) return true;
    for (val) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or
            ch == '"' or ch == '\'' or ch == '\\' or ch == '$' or ch == '#')
        {
            return true;
        }
    }
    return false;
}

pub fn formatEnv(
    allocator: std.mem.Allocator,
    entries: []const core.EnvEntry,
    format: core.EnvFormat,
) ![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    switch (format) {
        .dotenv => {
            for (entries) |e| {
                try w.writeAll(e.key);
                try w.writeByte('=');
                if (needsDotenvQuote(e.value)) {
                    try w.writeByte('"');
                    for (e.value) |ch| {
                        switch (ch) {
                            '"' => try w.writeAll("\\\""),
                            '\\' => try w.writeAll("\\\\"),
                            '\n' => try w.writeAll("\\n"),
                            '\r' => try w.writeAll("\\r"),
                            else => try w.writeByte(ch),
                        }
                    }
                    try w.writeByte('"');
                } else {
                    try w.writeAll(e.value);
                }
                try w.writeByte('\n');
            }
        },
        .sh => {
            for (entries) |e| {
                try w.print("export {s}='", .{e.key});
                for (e.value) |ch| {
                    if (ch == '\'') {
                        try w.writeAll("'\\''");
                    } else {
                        try w.writeByte(ch);
                    }
                }
                try w.writeAll("'\n");
            }
        },
        .json => {
            try w.writeByte('{');
            for (entries, 0..) |e, idx| {
                if (idx > 0) try w.writeByte(',');
                try std.json.Stringify.value(e.key, .{}, w);
                try w.writeByte(':');
                try std.json.Stringify.value(e.value, .{}, w);
            }
            try w.writeByte('}');
        },
    }
    return aw.toOwnedSlice();
}

fn joinCommandPreview(allocator: std.mem.Allocator, cmd: []const []const u8) ![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    for (cmd, 0..) |part, i| {
        if (i > 0) try aw.writer.writeByte(' ');
        try aw.writer.writeAll(part);
    }
    return aw.toOwnedSlice();
}

fn buildExecArgv(
    allocator: std.mem.Allocator,
    cmd: []const [:0]const u8,
    granted_jobs: u32,
) !struct { argv: [][]const u8, injected_flag: ?[]u8 } {
    var should_inject = false;
    if (cmd.len >= 2) {
        const base0 = Dir.path.basename(cmd[0]);
        if (std.mem.eql(u8, base0, "zig") and std.mem.eql(u8, cmd[1], "build")) {
            var rest: std.ArrayList([]const u8) = .empty;
            defer rest.deinit(allocator);
            for (cmd[2..]) |tok| try rest.append(allocator, tok);
            should_inject = zig_shim.shouldInjectBuildJobs(rest.items);
        }
    }

    if (!should_inject) {
        const out = try allocator.alloc([]const u8, cmd.len);
        for (cmd, 0..) |c, i| out[i] = c;
        return .{ .argv = out, .injected_flag = null };
    }

    const flag = try std.fmt.allocPrint(allocator, "-j{d}", .{@max(@as(u32, 1), granted_jobs)});
    errdefer allocator.free(flag);
    const out = try allocator.alloc([]const u8, cmd.len + 1);
    out[0] = cmd[0];
    out[1] = cmd[1];
    out[2] = flag;
    for (cmd[2..], 0..) |c, i| out[3 + i] = c;
    return .{ .argv = out, .injected_flag = flag };
}

fn resolveLockSpecs(
    allocator: std.mem.Allocator,
    locks: args_mod.LockArgList,
    cfg_resources: ?*const core.ResourcesConfig,
) ![]store.LockSpec {
    const slice = locks.slice();
    if (slice.len == 0) return &.{};
    const out = try allocator.alloc(store.LockSpec, slice.len);
    for (slice, 0..) |la, i| {
        const cap: u32 = if (cfg_resources) |res|
            (res.map.get(la.name) orelse 1)
        else
            1;
        out[i] = .{
            .name = la.name,
            .count = la.count,
            .capacity = cap,
        };
    }
    std.mem.sort(store.LockSpec, out, {}, struct {
        fn lessThan(_: void, a: store.LockSpec, b: store.LockSpec) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);
    return out;
}

fn formatLocksCsv(allocator: std.mem.Allocator, specs: []const store.LockSpec) !?[]u8 {
    if (specs.len == 0) return null;
    var aw: Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    for (specs, 0..) |s, i| {
        if (i > 0) try aw.writer.writeByte(',');
        try aw.writer.print("{s}:{d}", .{ s.name, s.count });
    }
    return try aw.toOwnedSlice();
}

fn emitLockTimeoutError(
    allocator: std.mem.Allocator,
    env: commands.ExecEnv,
    ctx: *commands.RepoCtx,
    t_cmd: []const u8,
) core.ExitCode {
    const LockKey = struct { name: []u8, pid: i64, start_ms: i64 };
    var seen: std.ArrayList(LockKey) = .empty;
    defer {
        for (seen.items) |k| allocator.free(k.name);
        seen.deinit(allocator);
    }
    var active_count: usize = 0;
    if (store.listActiveResourceLocksReadOnly(allocator, ctx.resDb()) catch null) |rows| {
        defer store.freeRecords(store.ResourceLockRecord, allocator, rows);
        for (rows) |lr| {
            if (store.isLeaseRecordAlive(lr.holder_pid, lr.pid_start_time_ms, lr.holder_pgid, lr.pgid_start_time_ms)) {
                active_count += 1;
                if (lr.pid_start_time_ms > 0) {
                    if (allocator.dupe(u8, lr.resource_name) catch null) |nm| {
                        seen.append(allocator, .{ .name = nm, .pid = lr.holder_pid, .start_ms = lr.pid_start_time_ms }) catch allocator.free(nm);
                    }
                }
            }
        }
    }
    if (ctx.peerLeaseDb()) |pdb| {
        if (store.listActiveResourceLocksReadOnly(allocator, pdb) catch null) |prows| {
            defer store.freeRecords(store.ResourceLockRecord, allocator, prows);
            for (prows) |lr| {
                if (!store.isLeaseRecordAlive(lr.holder_pid, lr.pid_start_time_ms, lr.holder_pgid, lr.pgid_start_time_ms)) continue;
                var dup = false;
                if (lr.pid_start_time_ms > 0) {
                    for (seen.items) |sk| {
                        if (sk.pid == lr.holder_pid and sk.start_ms == lr.pid_start_time_ms and std.mem.eql(u8, sk.name, lr.resource_name)) {
                            dup = true;
                            break;
                        }
                    }
                }
                if (!dup) active_count += 1;
            }
        }
    }
    const hint = "run 'metafs leases --json' to inspect active resource locks or retry with '--lock-wait-timeout <S>'";
    const msg = std.fmt.allocPrint(allocator, "timed out waiting for dynamic resource lock ({d} active lock holder(s))", .{active_count}) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .slot_timeout, t_cmd, "LOCK_TIMEOUT", "timed out waiting for dynamic resource lock", true, hint);
    };
    defer allocator.free(msg);
    return json_mod.emitError(env.stdout, env.stderr, env.json, .slot_timeout, t_cmd, "LOCK_TIMEOUT", msg, true, hint);
}

pub fn emitSlotTimeoutError(
    allocator: std.mem.Allocator,
    env: commands.ExecEnv,
    ctx: *commands.RepoCtx,
    t_cmd: []const u8,
    global_max: u32,
) core.ExitCode {
    const PidStart = struct { pid: i64, start_ms: i64 };
    var seen: std.ArrayList(PidStart) = .empty;
    defer seen.deinit(allocator);
    var pooled_count: usize = 0;
    var used_pooled_jobs: u64 = 0;
    var oldest_acq_ms: ?i64 = null;
    var oldest_owner_tok: ?[]u8 = null;
    defer if (oldest_owner_tok) |t| allocator.free(t);

    if (store.listActiveBuildSlotsReadOnly(allocator, ctx.resDb())) |rows| {
        defer store.freeRecords(store.BuildSlotLeaseRecord, allocator, rows);
        for (rows) |s| {
            if (s.lease_mode == .pooled and
                store.isLeaseRecordAlive(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms))
            {
                pooled_count += 1;
                used_pooled_jobs += s.jobs_granted;
                if (oldest_acq_ms == null or s.acquired_at_ms < oldest_acq_ms.?) {
                    oldest_acq_ms = s.acquired_at_ms;
                    if (oldest_owner_tok) |t| allocator.free(t);
                    oldest_owner_tok = if (s.owner_token) |ot| (allocator.dupe(u8, ot) catch null) else null;
                }
                if (s.pid_start_time_ms > 0) {
                    seen.append(allocator, .{ .pid = s.holder_pid, .start_ms = s.pid_start_time_ms }) catch {};
                }
            }
        }
    } else |_| {}
    if (ctx.peerLeaseDb()) |pdb| {
        if (store.listActiveBuildSlotsReadOnly(allocator, pdb)) |prows| {
            defer store.freeRecords(store.BuildSlotLeaseRecord, allocator, prows);
            for (prows) |s| {
                if (s.lease_mode != .pooled or
                    !store.isLeaseRecordAlive(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms))
                {
                    continue;
                }
                var dup = false;
                if (s.pid_start_time_ms > 0) {
                    for (seen.items) |pk| {
                        if (pk.pid == s.holder_pid and pk.start_ms == s.pid_start_time_ms) {
                            dup = true;
                            break;
                        }
                    }
                }
                if (!dup) {
                    pooled_count += 1;
                    used_pooled_jobs += s.jobs_granted;
                    if (oldest_acq_ms == null or s.acquired_at_ms < oldest_acq_ms.?) {
                        oldest_acq_ms = s.acquired_at_ms;
                        if (oldest_owner_tok) |t| allocator.free(t);
                        oldest_owner_tok = if (s.owner_token) |ot| (allocator.dupe(u8, ot) catch null) else null;
                    }
                }
            }
        } else |_| {}
    }

    const host_env = store.probeHostEnvelope();
    const env_src = @tagName(host_env.source);
    const hint = "run 'metafs leases --json' to inspect active/hung holders, retry with '--jobs <N>' to share slots, or use '--no-slot' only for lightweight non-build commands";
    if (pooled_count > 0) {
        const now_ms = commands.nowMs(env.io);
        const acq_ms = oldest_acq_ms orelse now_ms;
        const age_ms: i64 = if (acq_ms > 0 and now_ms > acq_ms) now_ms - acq_ms else 0;
        var is_same_repo = false;
        if (oldest_owner_tok) |tok| {
            if (store.listWorkspaces(allocator, &ctx.db, ctx.repo.repo_id) catch null) |wss| {
                defer store.freeRecords(store.WorkspaceRecord, allocator, wss);
                for (wss) |w| {
                    if (std.mem.eql(u8, tok, w.node_id) or
                        (w.host_alloc_token != null and std.mem.eql(u8, tok, w.host_alloc_token.?)))
                    {
                        is_same_repo = true;
                        break;
                    }
                }
            }
        }
        const scope_str: []const u8 = if (is_same_repo) "same_repo" else "foreign";
        const msg = std.fmt.allocPrint(
            allocator,
            "timed out waiting for global build slot ({d}/{d} jobs held across {d} active pooled lease(s)); envelope={s}(cpus={d},avail_mb={d}/{d},low_mem_throttled={}) oldest_holder=(age_ms={d},scope={s})",
            .{
                used_pooled_jobs,
                global_max,
                pooled_count,
                env_src,
                host_env.effective_cpus,
                host_env.avail_ram_mb,
                host_env.max_ram_mb,
                host_env.low_mem_throttled,
                age_ms,
                scope_str,
            },
        ) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .slot_timeout, t_cmd, "SLOT_TIMEOUT", "timed out waiting for global build slot", true, hint);
        defer allocator.free(msg);
        return json_mod.emitError(env.stdout, env.stderr, env.json, .slot_timeout, t_cmd, "SLOT_TIMEOUT", msg, true, hint);
    }
    const bare_msg = std.fmt.allocPrint(
        allocator,
        "timed out waiting for global build slot; envelope={s}(cpus={d},avail_mb={d}/{d},low_mem_throttled={})",
        .{ env_src, host_env.effective_cpus, host_env.avail_ram_mb, host_env.max_ram_mb, host_env.low_mem_throttled },
    ) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .slot_timeout, t_cmd, "SLOT_TIMEOUT", "timed out waiting for global build slot", true, hint);
    defer allocator.free(bare_msg);
    return json_mod.emitError(env.stdout, env.stderr, env.json, .slot_timeout, t_cmd, "SLOT_TIMEOUT", bare_msg, true, hint);
}

fn refreshRoGitDirForReadonlyShim(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *commands.RepoCtx,
    ws: *const store.WorkspaceRecord,
    environ_map: *const std.process.Environ.Map,
    warnings_out: ?*std.ArrayList([]u8),
) ?[]u8 {
    // Acquire + release NodeLock(ws) strictly before BuildSlotsLock (in exec).
    var nlock = store.NodeLock.acquire(io, ctx.locks_dir, ws.node_id) catch return null;
    defer nlock.release();
    var fresh_ws = (store.getWorkspaceById(allocator, &ctx.db, ws.node_id) catch return null) orelse return null;
    defer fresh_ws.deinit(allocator);
    commands.hydrateWs(allocator, ctx.repo_store, &fresh_ws);
    if (fresh_ws.state != .ready) return null;
    return commands.refreshRoGitDirLocked(allocator, io, ctx, &fresh_ws, environ_map, null, null, warnings_out);
}

fn finalizeResources(
    io: Io,
    stderr: *Io.Writer,
    db: *store.Db,
    locks_dir: []const u8,
    slot_id_opt: ?i64,
    lock_ids: []const i64,
    child_pgid: i64,
    forwarded_sig: ?c_int,
) bool {
    if (child_pgid > 0 and store.isProcessGroupAlive(child_pgid)) {
        const neg_pgid: std.posix.pid_t = -@as(std.posix.pid_t, @intCast(child_pgid));
        if (forwarded_sig) |sig| {
            if (sig == @intFromEnum(std.posix.SIG.INT)) {
                _ = std.c.kill(neg_pgid, std.posix.SIG.INT);
            } else if (sig == @intFromEnum(std.posix.SIG.TERM)) {
                _ = std.c.kill(neg_pgid, std.posix.SIG.TERM);
            }
        }
        var waited_ms: u32 = 0;
        var escalated_term = false;
        while (waited_ms < 500 and store.isProcessGroupAlive(child_pgid)) {
            // POSIX non-interactive shells (`sh -c`) start background `cmd &` jobs with
            // `SIGINT=SIG_IGN`. If an interrupted session (`SIGINT`) still has lingering
            // grandchildren after 150ms, escalate to `SIGTERM` to sweep them cleanly.
            if (!escalated_term and waited_ms >= 150) {
                if (forwarded_sig) |sig| {
                    if (sig == @intFromEnum(std.posix.SIG.INT)) {
                        _ = std.c.kill(neg_pgid, std.posix.SIG.TERM);
                        escalated_term = true;
                    }
                }
            }
            io.sleep(Io.Duration.fromMilliseconds(25), .awake) catch break;
            waited_ms += 25;
        }
        if (store.isProcessGroupAlive(child_pgid)) {
            stderr.print("warning: child process group {d} still alive after wrapper exit; retaining lease/locks\n", .{child_pgid}) catch {};
            return true;
        }
    }
    var retained = false;
    if (slot_id_opt) |sid| {
        store.releaseBuildSlot(io, db, locks_dir, sid) catch |err| {
            stderr.print("warning: failed to release build slot lease {d} ({s}); retaining lease\n", .{ sid, @errorName(err) }) catch {};
            retained = true;
        };
    }
    if (lock_ids.len > 0) {
        store.releaseResourceLocks(io, db, locks_dir, lock_ids) catch |err| {
            stderr.print("warning: failed to release resource locks ({s}); retaining locks\n", .{@errorName(err)}) catch {};
            retained = true;
        };
    }
    return retained;
}

// ---------------------------------------------------------------------------
// Command: env (read-only)
// ---------------------------------------------------------------------------

pub fn cmdEnv(env: commands.ExecEnv, args: args_mod.EnvArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "env";
    var ctx = switch (commands.openRepoContextWithMode(env, t_cmd, .local_only)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var ws = switch (commands.resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, args.ws)) {
        .ok => |w| w,
        .exit_code => |code| return code,
    };
    defer ws.deinit(a);

    if (ws.state != .ready) {
        return commands.emitWorkspaceNotReadyError(a, env, t_cmd, env.dry_run, "workspace", ws.name, ws.state);
    }

    var eff = loadEffectiveNodeState(a, env.io, &ctx.repo, &ws) catch |err| switch (err) {
        error.LegacyAdaptersRemoved => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "CONFIG_V1_ADAPTERS_REMOVED", "adapters were removed in v2.0.0; declare warm_dirs / exclude_dirs instead", false, "update .metafs.json to version 2"),
        error.InvalidConfig => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_CONFIG", "invalid .metafs.json / .metafs/config.json", false, "run `metafs help config` and fix JSON syntax or unknown fields"),
        else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "CONFIG_READ_FAILED", "failed to read effective workspace config", false, "check permissions on .metafs.json / .metafs/config.json"),
    };
    defer eff.deinit(a);

    const eph_dir = nodeEphemeralDir(a, ctx.repo_store, ws.node_id) catch return .general_error;
    defer a.free(eph_dir);

    const default_jobs = store.computeGlobalMaxJobs(store.probeHostResources(), eff.cfg.build.mem_per_job_mb);
    const eff_jobs: u32 = args.jobs orelse store.defaultPooledJobsCap(default_jobs, eff.cfg.build.max_jobs_per_ws);

    var plan = composeBaseEnvPlan(a, env.environ_map, .{
        .node_id = ws.node_id,
        .node_name = ws.name,
        .work_dir = ws.work_path,
        .base_commit = if (ws.base_commit_sha.len > 0) ws.base_commit_sha else null,
        .git_head = ws.public_base_sha,
        .ephemeral_dir = eph_dir,
        .build_jobs = eff_jobs,
    }) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "INTERNAL_ERROR", "failed to compute environment plan", false, "retry command");
    };
    defer plan.deinit(a);

    const eff_git_shim: core.GitShimMode = args.git_shim orelse (core.GitShimMode.fromString(eff.cfg.git_shim) orelse .off);
    var ro_gitdir_owned: ?[]u8 = null;
    defer if (ro_gitdir_owned) |p| a.free(p);
    var shim_warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (shim_warnings.items) |w| a.free(w);
        shim_warnings.deinit(a);
    }
    var shim_plan_opt: ?git_shim.ReadonlyEnvPlan = null;
    defer if (shim_plan_opt) |*sp| sp.deinit(a);
    if (eff_git_shim == .readonly) {
        if (ws.index_path.len == 0) {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "MISSING_INDEX", "workspace lacks index_path required for --git-shim=readonly", false, "run `metafs sys doctor` or recreate the workspace");
        }
        if (env.dry_run) {
            const nd = Dir.path.dirname(ws.work_path) orelse ctx.repo.ws_root_path;
            const ro_dir = Dir.path.join(a, &.{ nd, "ro-gitdir" }) catch return .general_error;
            ro_gitdir_owned = ro_dir;
            shim_plan_opt = git_shim.planReadonlyEnvDryRun(a, env.io, ctx.repo_store, env.environ_map, &ws, ro_dir) catch |err| {
                const msg = std.fmt.allocPrint(a, "failed to preview read-only git shim: {s}", .{@errorName(err)}) catch "failed to preview read-only git shim";
                defer if (!std.mem.eql(u8, msg, "failed to preview read-only git shim")) a.free(msg);
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, true, "INTERNAL_ERROR", msg, false, "ensure real git is installed and present in PATH");
            };
        } else {
            const ro_dir = refreshRoGitDirForReadonlyShim(a, env.io, &ctx, &ws, env.environ_map, &shim_warnings) orelse {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "ro-gitdir unavailable for --git-shim=readonly (fail closed; never falls back to host .git)", false, "run `metafs sys doctor` or verify repository git_dir");
            };
            ro_gitdir_owned = ro_dir;
            shim_plan_opt = git_shim.prepareReadonlyEnv(a, env.io, ctx.repo_store, env.environ_map, &ctx.repo, &ws, ro_dir) catch |err| {
                const msg = std.fmt.allocPrint(a, "failed to prepare read-only git shim: {s}", .{@errorName(err)}) catch "failed to prepare read-only git shim";
                defer if (!std.mem.eql(u8, msg, "failed to prepare read-only git shim")) a.free(msg);
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", msg, false, "ensure real git is installed and present in PATH");
            };
        }
    }

    var merged_entries: std.ArrayList(core.EnvEntry) = .empty;
    defer merged_entries.deinit(a);
    const base_entries: []const core.EnvEntry = if (shim_plan_opt) |sp| blk: {
        for (plan.entries) |entry| {
            var overridden = false;
            for (sp.entries) |se| {
                if (std.mem.eql(u8, entry.key, se.key)) {
                    overridden = true;
                    break;
                }
            }
            if (!overridden) merged_entries.append(a, entry) catch return .general_error;
        }
        merged_entries.appendSlice(a, sp.entries) catch return .general_error;
        break :blk merged_entries.items;
    } else plan.entries;

    var rebound_opt: ?bindings_cli.ReboundFrozenBindings = null;
    defer if (rebound_opt) |*rb| rb.deinit(a);
    var binding_env_opt: ?bindings_cli.MergedBindingsEnv = null;
    defer if (binding_env_opt) |*be| be.deinit(a);
    var combined_warnings: std.ArrayList([]const u8) = .empty;
    defer combined_warnings.deinit(a);
    for (shim_warnings.items) |sw| combined_warnings.append(a, sw) catch {};

    const out_entries: []const core.EnvEntry = if (eff.bindings_frozen) |*frozen| blk: {
        const rb = (if (env.dry_run)
            bindings_cli.rebindFrozenBindingsForRepoStore(a, ctx.repo_store, ws.node_id, frozen)
        else
            bindings_cli.refreshBindingsForRelocatedRepo(a, env.io, ctx.repo_store, ws.node_id, frozen)) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "INTERNAL_ERROR", "failed to refresh relocated workspace bindings", false, "check permissions on <repo>/.metafs/runtime");
        };
        rebound_opt = rb;
        const merged = bindings_cli.mergeBindingsEnv(a, base_entries, &rebound_opt.?.frozen) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "INTERNAL_ERROR", "failed to merge workspace binding environment", false, "check bindings.env configuration in .metafs.json");
        };
        binding_env_opt = merged;
        combined_warnings.appendSlice(a, binding_env_opt.?.warnings) catch return .general_error;
        break :blk binding_env_opt.?.entries;
    } else base_entries;

    const eff_fmt: core.EnvFormat = if (env.json) .json else args.format;
    const formatted = formatEnv(a, out_entries, eff_fmt) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "failed to format environment entries", false, "");
    };
    defer a.free(formatted);

    if (env.json) {
        var parsed_map = std.json.parseFromSlice(std.json.Value, a, formatted, .{}) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "failed to encode env JSON", false, "");
        };
        defer parsed_map.deinit();
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .node_id = ws.node_id,
            .name = ws.name,
            .build_jobs = eff_jobs,
            .git_shim = eff_git_shim.asString(),
            .ro_gitdir = ro_gitdir_owned,
            .env = parsed_map.value,
        }, combined_warnings.items);
    }
    env.stdout.writeAll(formatted) catch return .general_error;
    for (combined_warnings.items) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Internal shared exec runner (reused by `exec` and `try`)
// ---------------------------------------------------------------------------

pub const ExecOutcome = struct {
    exit_code: u8,
    term_signal: ?c_int = null,
    forwarded_signal: ?c_int = null,
    lease_retained: bool = false,
};

const RunExecCoreResult = union(enum) {
    ok: ExecOutcome,
    err_exit: u8,
};

fn runExecCore(
    env: commands.ExecEnv,
    ctx: *commands.RepoCtx,
    ws: *const store.WorkspaceRecord,
    jobs_opt: ?u32,
    no_slot: bool,
    locks: args_mod.LockArgList,
    slot_wait_timeout_s: u64,
    lock_wait_timeout_s: u64,
    git_shim_override: ?core.GitShimMode,
    cmd: []const [:0]const u8,
    t_cmd: []const u8,
    dry_run_only: bool,
    skip_auto_harvest: bool,
    redirect_stdout_to_stderr: bool,
    record_step: bool,
) RunExecCoreResult {
    const a = env.allocator;

    const lease_mode: store.LeaseMode = if (no_slot) .unpooled else .pooled;
    const track_step = !dry_run_only and lease_mode == .pooled and record_step;
    if (lease_mode == .pooled) {
        if (env.environ_map.get("METAFS_LEASE_MODE")) |parent_mode| {
            if (std.mem.eql(u8, parent_mode, "pooled")) {
                return .{ .err_exit = @intFromEnum(json_mod.emitError(
                    env.stdout,
                    env.stderr,
                    env.json,
                    .state_conflict,
                    t_cmd,
                    "NESTED_POOLED_EXEC",
                    "refusing nested pooled `metafs exec` inside an active pooled lease",
                    false,
                    "use `metafs exec --no-slot` for outer long-lived sessions",
                )) };
            }
        }
    }

    var eff = loadEffectiveNodeState(a, env.io, &ctx.repo, ws) catch |err| switch (err) {
        error.LegacyAdaptersRemoved => {
            return .{ .err_exit = @intFromEnum(json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, dry_run_only, "CONFIG_V1_ADAPTERS_REMOVED", "adapters were removed in v2.0.0; declare warm_dirs / exclude_dirs instead", false, "update .metafs.json to version 2")) };
        },
        error.InvalidConfig => {
            return .{ .err_exit = @intFromEnum(json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, dry_run_only, "INVALID_CONFIG", "invalid .metafs.json / .metafs/config.json", false, "run `metafs help config` and fix JSON syntax or unknown fields")) };
        },
        else => {
            return .{ .err_exit = @intFromEnum(json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, dry_run_only, "CONFIG_READ_FAILED", "failed to read effective workspace config", false, "check permissions on .metafs.json / .metafs/config.json")) };
        },
    };
    defer eff.deinit(a);

    const eph_dir = nodeEphemeralDir(a, ctx.repo_store, ws.node_id) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
    defer a.free(eph_dir);

    const res_cfg_ptr: ?*const core.ResourcesConfig = if (eff.cfg.resources) |*rc| rc else null;
    const lock_specs = resolveLockSpecs(a, locks, res_cfg_ptr) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
    defer if (lock_specs.len > 0) a.free(lock_specs);
    for (lock_specs) |lspec| {
        if (lspec.count > lspec.capacity) {
            const msg = std.fmt.allocPrint(
                a,
                "requested --lock {s}:{d} exceeds configured capacity {d}",
                .{ lspec.name, lspec.count, lspec.capacity },
            ) catch "requested --lock count exceeds configured resource capacity";
            defer if (!std.mem.eql(u8, msg, "requested --lock count exceeds configured resource capacity")) a.free(msg);
            const hint = std.fmt.allocPrint(
                a,
                "pass `--lock {s}:{d}` (<= {d}) or raise `\"resources\": {{ \"{s}\": {d} }}` in .metafs.json / .metafs/config.json",
                .{ lspec.name, lspec.capacity, lspec.capacity, lspec.name, lspec.count },
            ) catch "lower --lock count or raise capacity in .metafs.json `resources`";
            defer if (!std.mem.eql(u8, hint, "lower --lock count or raise capacity in .metafs.json `resources`")) a.free(hint);
            return .{ .err_exit = @intFromEnum(json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, dry_run_only, "LOCK_EXCEEDS_CAPACITY", msg, false, hint)) };
        }
    }
    const locks_csv_opt = formatLocksCsv(a, lock_specs) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
    defer if (locks_csv_opt) |s| a.free(s);

    // Lock hierarchy: acquire+release NodeLock(ws) for ro-gitdir refresh strictly BEFORE BuildSlotsLock!
    const eff_git_shim: core.GitShimMode = git_shim_override orelse (core.GitShimMode.fromString(eff.cfg.git_shim) orelse .off);
    var ro_gitdir_owned: ?[]u8 = null;
    defer if (ro_gitdir_owned) |p| a.free(p);
    var shim_warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (shim_warnings.items) |w| a.free(w);
        shim_warnings.deinit(a);
    }
    var shim_plan_opt: ?git_shim.ReadonlyEnvPlan = null;
    defer if (shim_plan_opt) |*sp| sp.deinit(a);
    if (eff_git_shim == .readonly) {
        if (ws.index_path.len == 0) {
            return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "workspace lacks index_path required for --git-shim=readonly", false, "")) };
        }
        if (!dry_run_only) {
            const ro_dir = refreshRoGitDirForReadonlyShim(a, env.io, ctx, ws, env.environ_map, &shim_warnings) orelse {
                return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "ro-gitdir unavailable for --git-shim=readonly (fail closed; never falls back to host .git)", false, "run `metafs sys doctor`")) };
            };
            ro_gitdir_owned = ro_dir;
            shim_plan_opt = git_shim.prepareReadonlyEnv(a, env.io, ctx.repo_store, env.environ_map, &ctx.repo, ws, ro_dir) catch |err| {
                const msg = std.fmt.allocPrint(a, "failed to prepare read-only git shim: {s}", .{@errorName(err)}) catch "failed to prepare read-only git shim";
                defer if (!std.mem.eql(u8, msg, "failed to prepare read-only git shim")) a.free(msg);
                return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", msg, false, "ensure real git is installed and present in PATH")) };
            };
        } else {
            const nd = Dir.path.dirname(ws.work_path) orelse ctx.repo.ws_root_path;
            ro_gitdir_owned = Dir.path.join(a, &.{ nd, "ro-gitdir" }) catch null;
        }
    }

    const host_max_jobs = store.computeGlobalMaxJobs(store.probeHostResources(), eff.cfg.build.mem_per_job_mb);
    var granted_jobs: u32 = store.computeGrantedJobs(lease_mode, host_max_jobs, host_max_jobs, jobs_opt, eff.cfg.build.max_jobs_per_ws);

    const ws_token: []const u8 = ws.host_alloc_token orelse ws.node_id;
    var acquired_res_opt: ?store.AcquiredResources = null;
    var child_pgid: i64 = 0;
    defer if (acquired_res_opt) |*ar| {
        const sid: ?i64 = if (ar.slot) |s| s.slot_id else null;
        _ = finalizeResources(env.io, env.stderr, ctx.resDb(), ctx.res_locks_dir, sid, ar.lock_ids, child_pgid, null);
        ar.deinit(a);
    };

    var slot_wait_ms: i64 = 0;
    if (!dry_run_only) {
        const wait_t0: i64 = if (track_step) commands.nowMs(env.io) else 0;
        const timeout_ms = std.math.mul(u64, slot_wait_timeout_s, 1000) catch std.math.maxInt(u64);
        const lock_timeout_ms = std.math.mul(u64, lock_wait_timeout_s, 1000) catch std.math.maxInt(u64);
        const acq = store.acquireBuildSlotAndLocks(a, env.io, ctx.resDb(), ctx.res_locks_dir, .{
            .owner_token = ws_token,
            .repo_db = &ctx.db,
            .repo_node_id = ws.node_id,
            .repo_locks_dir = ctx.locks_dir,
            .peer_db = ctx.peerLeaseDb(),
            .acquire_slot = true,
            .locks = lock_specs,
            .lock_timeout_ms = lock_timeout_ms,
            .requested_jobs = jobs_opt,
            .mem_per_job_mb = eff.cfg.build.mem_per_job_mb,
            .max_jobs_per_ws = eff.cfg.build.max_jobs_per_ws,
            .timeout_ms = timeout_ms,
            .lease_mode = lease_mode,
            .validate_node_ready = true,
        }) catch |err| switch (err) {
            error.NodeNotReady => {
                return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "workspace is no longer in ready state", false, "run `metafs sys doctor --repair` or inspect `metafs ls`")) };
            },
            error.NodeBusy => {
                return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "another operation is pending on this workspace", true, "retry or run `metafs sys doctor --repair`")) };
            },
            error.LockExceedsCapacity => {
                return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "LOCK_EXCEEDS_CAPACITY", "requested --lock count exceeds configured resource capacity", false, "lower --lock count or raise capacity in .metafs.json `resources`")) };
            },
            error.LockTimeout => {
                return .{ .err_exit = @intFromEnum(emitLockTimeoutError(a, env, ctx, t_cmd)) };
            },
            error.SlotTimeout => {
                return .{ .err_exit = @intFromEnum(emitSlotTimeoutError(a, env, ctx, t_cmd, host_max_jobs)) };
            },
            else => {
                return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "failed to acquire build slot lease or resource lock", true, "run `metafs sys doctor --repair`")) };
            },
        };
        if (track_step) slot_wait_ms = @max(@as(i64, 0), commands.nowMs(env.io) - wait_t0);
        acquired_res_opt = acq;
        if (acq.slot) |slot| granted_jobs = slot.jobs_granted;
    }

    const built_argv = buildExecArgv(a, cmd, granted_jobs) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
    defer {
        a.free(built_argv.argv);
        if (built_argv.injected_flag) |f| a.free(f);
    }
    const cmd_preview = joinCommandPreview(a, built_argv.argv) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
    defer a.free(cmd_preview);

    var plan = composeBaseEnvPlan(a, env.environ_map, .{
        .node_id = ws.node_id,
        .node_name = ws.name,
        .work_dir = ws.work_path,
        .base_commit = if (ws.base_commit_sha.len > 0) ws.base_commit_sha else null,
        .git_head = ws.public_base_sha,
        .ephemeral_dir = eph_dir,
        .build_jobs = granted_jobs,
        .locks_csv = locks_csv_opt,
    }) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
    defer plan.deinit(a);

    var merged_base: std.ArrayList(core.EnvEntry) = .empty;
    defer merged_base.deinit(a);
    const exec_base_entries: []const core.EnvEntry = if (shim_plan_opt) |sp| blk: {
        for (plan.entries) |entry| {
            var overridden = false;
            for (sp.entries) |se| {
                if (std.mem.eql(u8, entry.key, se.key)) {
                    overridden = true;
                    break;
                }
            }
            if (!overridden) merged_base.append(a, entry) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
        }
        merged_base.appendSlice(a, sp.entries) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
        break :blk merged_base.items;
    } else plan.entries;

    var zig_shim_plan_opt: ?zig_shim.ZigShimEnvPlan = null;
    defer if (zig_shim_plan_opt) |*zp| zp.deinit(a);
    var merged_with_zig: std.ArrayList(core.EnvEntry) = .empty;
    defer merged_with_zig.deinit(a);
    const exec_env_entries: []const core.EnvEntry = if (!dry_run_only and !builtin.is_test and lease_mode == .pooled) blk: {
        var current_path: []const u8 = env.environ_map.get("PATH") orelse "";
        for (exec_base_entries) |entry| {
            if (std.mem.eql(u8, entry.key, "PATH")) {
                current_path = entry.value;
                break;
            }
        }
        const zp_opt = zig_shim.prepareEnv(a, env.io, ctx.repo_store, env.environ_map, current_path) catch null;
        if (zp_opt) |zp| {
            zig_shim_plan_opt = zp;
            for (exec_base_entries) |entry| {
                var overridden = false;
                for (zp.entries) |ze| {
                    if (std.mem.eql(u8, entry.key, ze.key)) {
                        overridden = true;
                        break;
                    }
                }
                if (!overridden) merged_with_zig.append(a, entry) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
            }
            merged_with_zig.appendSlice(a, zp.entries) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
            break :blk merged_with_zig.items;
        }
        break :blk exec_base_entries;
    } else exec_base_entries;

    var rebound_opt: ?bindings_cli.ReboundFrozenBindings = null;
    defer if (rebound_opt) |*rb| rb.deinit(a);
    var binding_env_opt: ?bindings_cli.MergedBindingsEnv = null;
    defer if (binding_env_opt) |*be| be.deinit(a);
    var binding_probes_opt: ?bindings_cli.ProbedPorts = null;
    defer if (binding_probes_opt) |*bp| bp.deinit(a);
    var exec_warnings: std.ArrayList([]const u8) = .empty;
    defer exec_warnings.deinit(a);
    for (shim_warnings.items) |sw| exec_warnings.append(a, sw) catch {};

    const final_entries: []const core.EnvEntry = if (eff.bindings_frozen) |*frozen| blk: {
        const rb = if (dry_run_only)
            bindings_cli.rebindFrozenBindingsForRepoStore(a, ctx.repo_store, ws.node_id, frozen) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) }
        else
            bindings_cli.refreshBindingsForRelocatedRepo(a, env.io, ctx.repo_store, ws.node_id, frozen) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
        rebound_opt = rb;
        const merged = bindings_cli.mergeBindingsEnv(a, exec_env_entries, &rebound_opt.?.frozen) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
        binding_env_opt = merged;
        exec_warnings.appendSlice(a, binding_env_opt.?.warnings) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
        const probed = bindings_cli.probePorts(a, env.io, rebound_opt.?.frozen.ports) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
        binding_probes_opt = probed;
        exec_warnings.appendSlice(a, binding_probes_opt.?.warnings) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
        break :blk binding_env_opt.?.entries;
    } else exec_env_entries;

    if (dry_run_only) {
        if (std.mem.eql(u8, t_cmd, "exec")) {
            if (env.json) {
                _ = json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                    .node_id = ws.node_id,
                    .name = ws.name,
                    .build_jobs = granted_jobs,
                    .no_slot = no_slot,
                    .lease_mode = lease_mode.dbName(),
                    .git_shim = eff_git_shim.asString(),
                    .ro_gitdir = ro_gitdir_owned,
                    .command = cmd_preview,
                    .argv = built_argv.argv,
                }, .{}, exec_warnings.items);
            } else {
                env.stdout.print("dry-run exec {s} [jobs={d}, mode={s}]: {s}\n", .{
                    ws.name, granted_jobs, lease_mode.dbName(), cmd_preview,
                }) catch {};
            }
        }
        return .{ .ok = .{ .exit_code = 0 } };
    }

    for (exec_warnings.items) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }

    var child_env = env.environ_map.clone(a) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
    defer child_env.deinit();
    if (eff_git_shim == .off) {
        const trimmed_work = if (ws.work_path.len > 1) std.mem.trimEnd(u8, ws.work_path, "/") else ws.work_path;
        scrubGitEnvAndSetCeiling(&child_env, Dir.path.dirname(trimmed_work)) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
    }
    for (final_entries) |entry| {
        child_env.put(entry.key, entry.value) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
    }
    if (acquired_res_opt) |ar| {
        child_env.put("METAFS_LEASE_MODE", lease_mode.dbName()) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
        if (ar.slot) |slot| {
            var slot_id_buf: [32]u8 = undefined;
            const slot_id_str = std.fmt.bufPrint(&slot_id_buf, "{d}", .{slot.slot_id}) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
            child_env.put("METAFS_LEASE_ID", slot_id_str) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
        }
    }

    var bind_ctx: SlotBindCtx = undefined;
    var bind_cb: ?BindChildFn = null;
    if (acquired_res_opt) |ar| {
        bind_ctx = .{
            .io = env.io,
            .db = ctx.resDb(),
            .locks_dir = ctx.res_locks_dir,
            .slot_id = if (ar.slot) |s| s.slot_id else null,
            .lock_ids = ar.lock_ids,
            .out_child_pgid = &child_pgid,
        };
        bind_cb = bindSlotCb;
    }

    const warm_enabled = !dry_run_only and lease_mode == .pooled and eff.cfg.warm_dirs.len > 0;
    const cow_backend = cow.nativeBackend();
    var warm_seed_rep: warm_cache.WarmSeedReport = .{};
    defer warm_seed_rep.deinit(a);
    if (warm_enabled) {
        if (track_step) {
            warm_seed_rep = warm_cache.lazySeedWarmDirsWithReport(a, env.io, ctx.repo_store, ws.work_path, eff.cfg.warm_dirs, cow_backend);
        } else {
            warm_cache.lazySeedWarmDirs(a, env.io, ctx.repo_store, ws.work_path, eff.cfg.warm_dirs, cow_backend);
        }
    }
    const pre_warm_fps: []warm_cache.WarmDirFingerprint = if (warm_enabled and !skip_auto_harvest)
        (warm_cache.captureWarmDirFingerprints(a, env.io, ws.work_path, eff.cfg.warm_dirs) catch &.{})
    else
        &.{};
    defer if (pre_warm_fps.len > 0) a.free(pre_warm_fps);

    var step_eph_opt: ?commands.NodeEphemeralExcludes = if (track_step)
        (commands.loadNodeEphemeralExcludes(a, &ctx.db, ws.node_id) catch null)
    else
        null;
    defer if (step_eph_opt) |*se| se.deinit(a);
    const step_g_env: git.GitEnv = if (track_step)
        commands.makeGitEnv(
            ctx.repo.git_dir_path,
            ws.work_path,
            ws.index_path,
            env.environ_map,
            if (step_eph_opt) |se| se.patterns else &.{},
        )
    else
        undefined;
    const before_fd_opt: ?git.FastStateDigest = if (track_step)
        (git.computeFastStateDigest(a, env.io, step_g_env, ws.cursor_commit_sha) catch null)
    else
        null;
    const oom_before: ?u64 = if (track_step) store.probeContainerOomKills() else null;
    const step_id_opt: ?[]u8 = if (track_step) (store.generateId(a, "step", env.io) catch null) else null;
    defer if (step_id_opt) |sid| a.free(sid);
    const raw_user_argv: ?[][]const u8 = if (track_step) blk_raw: {
        const buf = a.alloc([]const u8, cmd.len) catch break :blk_raw null;
        for (cmd, 0..) |c, idx| buf[idx] = c;
        break :blk_raw buf;
    } else null;
    defer if (raw_user_argv) |ra| a.free(ra);
    const step_cmd_preview: ?[]u8 = if (raw_user_argv) |ra|
        (store.sanitizeCommandPreview(a, ra) catch null)
    else
        null;
    defer if (step_cmd_preview) |sp| a.free(sp);
    const step_cmd_id: [16]u8 = if (raw_user_argv) |ra| store.computeCommandId(ra) else undefined;
    var step_begun = false;
    var run_t0_ms: i64 = commands.nowMs(env.io);
    var step_begin_ctx: ExecStepBeginCtx = undefined;
    if (track_step) {
        if (step_id_opt) |sid| {
            const my_pid = commands.currentPid();
            const my_pstart = store.getProcessStartTimeMs(my_pid) orelse 0;
            step_begin_ctx = .{
                .repo_db = &ctx.db,
                .input = .{
                    .step_id = sid,
                    .repo_id = ctx.repo.repo_id,
                    .node_id = ws.node_id,
                    .act = .exec,
                    .holder_pid = my_pid,
                    .pid_start_time_ms = my_pstart,
                    .before_digest = if (before_fd_opt) |*bfd| bfd.state_digest[0..] else null,
                    .cmd_preview = step_cmd_preview orelse cmd_preview,
                    .cmd_id = if (raw_user_argv != null) step_cmd_id[0..] else null,
                    .jobs_granted = @intCast(granted_jobs),
                    .wait_ms = slot_wait_ms,
                    .seed_ms = warm_seed_rep.seed_ms,
                    .seed_json = warm_seed_rep.seed_json,
                    .started_at_ms = run_t0_ms,
                },
                .step_begun = &step_begun,
                .run_t0_ms = &run_t0_ms,
            };
            if (bind_cb != null) bind_ctx.exec_step_begin = &step_begin_ctx;
        }
    }

    var diag_errno: c_int = 0;
    const res = spawnWithLaunchBarrier(a, env.io, .{
        .argv = built_argv.argv,
        .cwd = ws.work_path,
        .env_map = &child_env,
        .install_signals = !builtin.is_test,
        .redirect_stdout_to_stderr = redirect_stdout_to_stderr,
        .bind_ctx = if (bind_cb != null) &bind_ctx else null,
        .bind_cb = bind_cb,
        .diag_errno = &diag_errno,
    }) catch |err| {
        if (step_begun) {
            if (step_id_opt) |sid| {
                store.finishExecStep(&ctx.db, .{
                    .step_id = sid,
                    .status = .lost,
                    .ended_at_ms = commands.nowMs(env.io),
                }) catch {};
            }
        }
        const msg = if (diag_errno != 0)
            std.fmt.allocPrint(a, "failed to spawn '{s}': {s} (errno={d})", .{ built_argv.argv[0], @errorName(err), diag_errno }) catch "failed to spawn child command"
        else
            std.fmt.allocPrint(a, "failed to spawn '{s}': {s}", .{ built_argv.argv[0], @errorName(err) }) catch "failed to spawn child command";
        defer if (!std.mem.eql(u8, msg, "failed to spawn child command")) a.free(msg);
        return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", msg, false, "check that command exists in PATH")) };
    };
    const ended_ms: i64 = if (track_step) commands.nowMs(env.io) else 0;
    const oom_after: ?u64 = if (track_step) store.probeContainerOomKills() else null;
    child_pgid = res.child_pgid;
    var lease_retained = false;
    const sweep_sig = res.term_signal orelse res.forwarded_signal;
    if (acquired_res_opt) |*ar| {
        const sid: ?i64 = if (ar.slot) |s| s.slot_id else null;
        lease_retained = finalizeResources(env.io, env.stderr, ctx.resDb(), ctx.res_locks_dir, sid, ar.lock_ids, child_pgid, sweep_sig);
        ar.deinit(a);
        acquired_res_opt = null;
    }
    if (track_step and step_begun) {
        if (step_id_opt) |sid| {
            const after_fd_opt: ?git.FastStateDigest = git.computeFastStateDigest(a, env.io, step_g_env, ws.cursor_commit_sha) catch null;
            const oom_kills_during: ?i64 = if (oom_before != null and oom_after != null)
                @as(i64, @intCast(oom_after.? -| oom_before.?))
            else
                null;
            store.finishExecStep(&ctx.db, .{
                .step_id = sid,
                .status = .done,
                .after_digest = if (after_fd_opt) |*afd| afd.state_digest[0..] else null,
                .exit_code = if (res.term_signal != null) null else @as(i64, res.exit_code),
                .term_signal = if (res.term_signal) |sig| @as(i64, sig) else null,
                .run_ms = @max(@as(i64, 0), ended_ms - run_t0_ms),
                .cpu_ms = res.cpu_ms,
                .max_proc_rss_mb = res.max_proc_rss_mb,
                .oom_kills_during = oom_kills_during,
                .ended_at_ms = ended_ms,
            }) catch {};
        }
    }
    if (warm_enabled and !skip_auto_harvest and res.exit_code == 0 and res.term_signal == null and res.forwarded_signal == null and !lease_retained) {
        warm_cache.autoHarvestWarmDirs(
            a,
            env.io,
            ctx.repo_store,
            ctx.locks_dir,
            ws.work_path,
            if (ws.cursor_commit_sha.len > 0) ws.cursor_commit_sha else null,
            eff.cfg.warm_dirs,
            pre_warm_fps,
            eff.cfg.build.warm_max_mb,
            cow_backend,
        );
    }
    return .{ .ok = .{
        .exit_code = res.exit_code,
        .term_signal = res.term_signal,
        .forwarded_signal = res.forwarded_signal,
        .lease_retained = lease_retained,
    } };
}

pub const RunWarmCmdOpts = struct {
    jobs: ?u32 = null,
    no_slot: bool = false,
    locks: args_mod.LockArgList = .{},
    slot_wait_timeout_s: u64 = 300,
    lock_wait_timeout_s: u64 = 300,
    git_shim_override: ?core.GitShimMode = null,
    redirect_stdout_to_stderr: bool = false,
    ro_gitdir: ?[]const u8 = null,
    index_path: ?[]const u8 = null,
    cmd: []const [:0]const u8,
    t_cmd: []const u8,
};

pub fn runCommandInWorkspace(
    env: commands.ExecEnv,
    ctx: *commands.RepoCtx,
    ws: *const store.WorkspaceRecord,
    opts: RunWarmCmdOpts,
) ExecOutcome {
    return switch (runExecCore(
        env,
        ctx,
        ws,
        opts.jobs,
        opts.no_slot,
        opts.locks,
        opts.slot_wait_timeout_s,
        opts.lock_wait_timeout_s,
        opts.git_shim_override,
        opts.cmd,
        opts.t_cmd,
        false,
        true,
        opts.redirect_stdout_to_stderr,
        false,
    )) {
        .ok => |o| o,
        .err_exit => |code| .{ .exit_code = code },
    };
}

pub fn runCommandInStagingDir(
    env: commands.ExecEnv,
    ctx: *commands.RepoCtx,
    stage_dir: []const u8,
    cfg: *const core.MetafsConfig,
    opts: RunWarmCmdOpts,
) ExecOutcome {
    const a = env.allocator;
    const lease_mode: store.LeaseMode = if (opts.no_slot) .unpooled else .pooled;
    if (lease_mode == .pooled) {
        if (env.environ_map.get("METAFS_LEASE_MODE")) |parent_mode| {
            if (std.mem.eql(u8, parent_mode, "pooled")) {
                return .{ .exit_code = @intFromEnum(json_mod.emitError(
                    env.stdout,
                    env.stderr,
                    env.json,
                    .state_conflict,
                    opts.t_cmd,
                    "NESTED_POOLED_EXEC",
                    "refusing nested pooled `metafs sys warm` inside an active pooled lease",
                    false,
                    "use `metafs exec --no-slot` for outer long-lived sessions",
                )) };
            }
        }
    }
    const res_cfg_ptr: ?*const core.ResourcesConfig = if (cfg.resources) |*rc| rc else null;
    const lock_specs = resolveLockSpecs(a, opts.locks, res_cfg_ptr) catch return .{ .exit_code = @intFromEnum(core.ExitCode.general_error) };
    defer if (lock_specs.len > 0) a.free(lock_specs);
    for (lock_specs) |lspec| {
        if (lspec.count > lspec.capacity) {
            const msg = std.fmt.allocPrint(
                a,
                "requested --lock {s}:{d} exceeds configured capacity {d}",
                .{ lspec.name, lspec.count, lspec.capacity },
            ) catch "requested --lock count exceeds configured resource capacity";
            defer if (!std.mem.eql(u8, msg, "requested --lock count exceeds configured resource capacity")) a.free(msg);
            const hint = std.fmt.allocPrint(
                a,
                "pass `--lock {s}:{d}` (<= {d}) or raise `\"resources\": {{ \"{s}\": {d} }}` in .metafs.json / .metafs/config.json",
                .{ lspec.name, lspec.capacity, lspec.capacity, lspec.name, lspec.count },
            ) catch "lower --lock count or raise capacity in .metafs.json `resources`";
            defer if (!std.mem.eql(u8, hint, "lower --lock count or raise capacity in .metafs.json `resources`")) a.free(hint);
            return .{ .exit_code = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, opts.t_cmd, "LOCK_EXCEEDS_CAPACITY", msg, false, hint)) };
        }
    }
    const locks_csv_opt = formatLocksCsv(a, lock_specs) catch return .{ .exit_code = @intFromEnum(core.ExitCode.general_error) };
    defer if (locks_csv_opt) |s| a.free(s);

    const host_max_jobs = store.computeGlobalMaxJobs(store.probeHostResources(), cfg.build.mem_per_job_mb);
    var granted_jobs: u32 = store.computeGrantedJobs(lease_mode, host_max_jobs, host_max_jobs, opts.jobs, cfg.build.max_jobs_per_ws);

    var acquired_res_opt: ?store.AcquiredResources = null;
    var child_pgid: i64 = 0;
    defer if (acquired_res_opt) |*ar| {
        const sid: ?i64 = if (ar.slot) |s| s.slot_id else null;
        _ = finalizeResources(env.io, env.stderr, ctx.resDb(), ctx.res_locks_dir, sid, ar.lock_ids, child_pgid, null);
        ar.deinit(a);
    };

    const timeout_ms = std.math.mul(u64, opts.slot_wait_timeout_s, 1000) catch std.math.maxInt(u64);
    const lock_timeout_ms = std.math.mul(u64, opts.lock_wait_timeout_s, 1000) catch std.math.maxInt(u64);
    const acq = store.acquireBuildSlotAndLocks(a, env.io, ctx.resDb(), ctx.res_locks_dir, .{
        .owner_token = "sys-warm-host",
        .peer_db = ctx.peerLeaseDb(),
        .acquire_slot = true,
        .locks = lock_specs,
        .lock_timeout_ms = lock_timeout_ms,
        .requested_jobs = opts.jobs,
        .mem_per_job_mb = cfg.build.mem_per_job_mb,
        .max_jobs_per_ws = cfg.build.max_jobs_per_ws,
        .timeout_ms = timeout_ms,
        .lease_mode = lease_mode,
        .validate_node_ready = false,
    }) catch |err| switch (err) {
        error.LockExceedsCapacity => return .{ .exit_code = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, opts.t_cmd, "LOCK_EXCEEDS_CAPACITY", "requested --lock count exceeds configured resource capacity", false, "")) },
        error.LockTimeout => return .{ .exit_code = @intFromEnum(emitLockTimeoutError(a, env, ctx, opts.t_cmd)) },
        error.SlotTimeout => return .{ .exit_code = @intFromEnum(emitSlotTimeoutError(a, env, ctx, opts.t_cmd, host_max_jobs)) },
        else => return .{ .exit_code = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, opts.t_cmd, "INTERNAL_ERROR", "failed to acquire warm build lease", true, "run `metafs sys doctor --repair`")) },
    };
    acquired_res_opt = acq;
    if (acq.slot) |slot| granted_jobs = slot.jobs_granted;

    const built_argv = buildExecArgv(a, opts.cmd, granted_jobs) catch return .{ .exit_code = @intFromEnum(core.ExitCode.general_error) };
    defer {
        a.free(built_argv.argv);
        if (built_argv.injected_flag) |f| a.free(f);
    }

    var plan = composeBaseEnvPlan(a, env.environ_map, .{
        .work_dir = stage_dir,
        .build_jobs = granted_jobs,
        .locks_csv = locks_csv_opt,
    }) catch return .{ .exit_code = @intFromEnum(core.ExitCode.general_error) };
    defer plan.deinit(a);

    var shim_plan_opt: ?git_shim.ReadonlyEnvPlan = null;
    defer if (shim_plan_opt) |*sp| sp.deinit(a);
    if ((opts.ro_gitdir != null) != (opts.index_path != null)) {
        return .{ .exit_code = @intFromEnum(json_mod.emitError(
            env.stdout,
            env.stderr,
            env.json,
            .general_error,
            opts.t_cmd,
            "INTERNAL_ERROR",
            "host warm staging requires both ro_gitdir and index_path together (fail closed)",
            false,
            "",
        )) };
    }
    if (opts.ro_gitdir) |ro_dir| {
        const idx_path = opts.index_path.?;
        shim_plan_opt = git_shim.prepareReadonlyEnvForPaths(
            a,
            env.io,
            ctx.repo_store,
            env.environ_map,
            stage_dir,
            idx_path,
            ro_dir,
            "sys-warm-host",
            "host",
        ) catch |err| {
            const msg = std.fmt.allocPrint(a, "failed to prepare read-only git shim: {s}", .{@errorName(err)}) catch "failed to prepare read-only git shim";
            defer if (!std.mem.eql(u8, msg, "failed to prepare read-only git shim")) a.free(msg);
            return .{ .exit_code = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, opts.t_cmd, "INTERNAL_ERROR", msg, false, "ensure real git is installed and present in PATH")) };
        };
    }

    var child_env = env.environ_map.clone(a) catch return .{ .exit_code = @intFromEnum(core.ExitCode.general_error) };
    defer child_env.deinit();
    const trimmed_stage = if (stage_dir.len > 1) std.mem.trimEnd(u8, stage_dir, "/") else stage_dir;
    scrubGitEnvAndSetCeiling(&child_env, Dir.path.dirname(trimmed_stage)) catch return .{ .exit_code = @intFromEnum(core.ExitCode.general_error) };
    for (plan.entries) |entry| child_env.put(entry.key, entry.value) catch return .{ .exit_code = @intFromEnum(core.ExitCode.general_error) };
    if (shim_plan_opt) |sp| {
        for (sp.entries) |se| child_env.put(se.key, se.value) catch return .{ .exit_code = @intFromEnum(core.ExitCode.general_error) };
    }

    var zig_shim_plan_opt: ?zig_shim.ZigShimEnvPlan = null;
    defer if (zig_shim_plan_opt) |*zp| zp.deinit(a);
    if (!builtin.is_test and lease_mode == .pooled) {
        const cur_path = child_env.get("PATH") orelse "";
        if (zig_shim.prepareEnv(a, env.io, ctx.repo_store, env.environ_map, cur_path) catch null) |zp| {
            zig_shim_plan_opt = zp;
            for (zp.entries) |ze| child_env.put(ze.key, ze.value) catch {};
        }
    }
    child_env.put("METAFS_LEASE_MODE", lease_mode.dbName()) catch {};
    if (acq.slot) |slot| {
        var slot_id_buf: [32]u8 = undefined;
        if (std.fmt.bufPrint(&slot_id_buf, "{d}", .{slot.slot_id})) |slot_id_str| {
            child_env.put("METAFS_LEASE_ID", slot_id_str) catch {};
        } else |_| {}
    }

    var bind_ctx: SlotBindCtx = .{
        .io = env.io,
        .db = ctx.resDb(),
        .locks_dir = ctx.res_locks_dir,
        .slot_id = if (acq.slot) |s| s.slot_id else null,
        .lock_ids = acq.lock_ids,
        .out_child_pgid = &child_pgid,
    };
    const res = spawnWithLaunchBarrier(a, env.io, .{
        .argv = built_argv.argv,
        .cwd = stage_dir,
        .env_map = &child_env,
        .install_signals = !builtin.is_test,
        .redirect_stdout_to_stderr = opts.redirect_stdout_to_stderr,
        .bind_ctx = &bind_ctx,
        .bind_cb = bindSlotCb,
    }) catch {
        return .{ .exit_code = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, opts.t_cmd, "INTERNAL_ERROR", "failed to spawn warm command", false, "check command exists in PATH")) };
    };
    child_pgid = res.child_pgid;
    var retained = false;
    const sweep_sig = res.term_signal orelse res.forwarded_signal;
    if (acquired_res_opt) |*ar| {
        const sid: ?i64 = if (ar.slot) |s| s.slot_id else null;
        retained = finalizeResources(env.io, env.stderr, ctx.resDb(), ctx.res_locks_dir, sid, ar.lock_ids, child_pgid, sweep_sig);
        ar.deinit(a);
        acquired_res_opt = null;
    }
    return .{
        .exit_code = res.exit_code,
        .term_signal = res.term_signal,
        .forwarded_signal = res.forwarded_signal,
        .lease_retained = retained,
    };
}

pub fn cmdExec(env: commands.ExecEnv, args: args_mod.ExecArgs) u8 {
    const a = env.allocator;
    const t_cmd = "exec";
    var ctx = switch (commands.openRepoContextWithMode(env, t_cmd, if (args.no_slot and args.locks.len == 0) .local_only else .auto)) {
        .ok => |c| c,
        .exit_code => |code| return @intFromEnum(code),
    };
    defer ctx.deinit(a);

    var ws = switch (commands.resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, args.ws)) {
        .ok => |w| w,
        .exit_code => |code| return @intFromEnum(code),
    };
    defer ws.deinit(a);

    if (ws.state != .ready) {
        return @intFromEnum(commands.emitWorkspaceNotReadyError(a, env, t_cmd, env.dry_run, "workspace", ws.name, ws.state));
    }

    const out = switch (runExecCore(
        env,
        &ctx,
        &ws,
        args.jobs,
        args.no_slot,
        args.locks,
        args.slot_wait_timeout_s,
        args.lock_wait_timeout_s,
        args.git_shim,
        args.cmd,
        t_cmd,
        env.dry_run,
        false,
        false,
        true,
    )) {
        .ok => |o| o,
        .err_exit => |code| return code,
    };
    return out.exit_code;
}

// ---------------------------------------------------------------------------
// Command: try (non-interactive batch sugar: snap -> exec -> auto-restore)
// ---------------------------------------------------------------------------

pub fn cmdTry(env: commands.ExecEnv, args: args_mod.TryArgs) u8 {
    const a = env.allocator;
    const t_cmd = "try";
    var ctx = switch (commands.openRepoContextWithMode(env, t_cmd, if (args.no_slot and args.locks.len == 0) .local_only else .auto)) {
        .ok => |c| c,
        .exit_code => |code| return @intFromEnum(code),
    };
    defer ctx.deinit(a);

    var ws = switch (commands.resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, args.ws)) {
        .ok => |w| w,
        .exit_code => |code| return @intFromEnum(code),
    };
    defer ws.deinit(a);

    if (ws.state != .ready) {
        return @intFromEnum(commands.emitWorkspaceNotReadyError(a, env, t_cmd, env.dry_run, "workspace", ws.name, ws.state));
    }

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer commands.freeOwnedStrs(a, &owned_strs);
    var warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (warnings.items) |w| a.free(w);
        warnings.deinit(a);
    }

    const cmd_preview = joinCommandPreview(a, args.cmd) catch return @intFromEnum(core.ExitCode.general_error);
    defer a.free(cmd_preview);

    const argv_slice = a.alloc([]const u8, args.cmd.len) catch return @intFromEnum(core.ExitCode.general_error);
    defer a.free(argv_slice);
    for (args.cmd, 0..) |c, i| argv_slice[i] = c;

    if (env.dry_run) {
        if (git.parseShaHex(ws.cursor_commit_sha)) |cur_sha| {
            var eph = commands.loadNodeEphemeralExcludes(a, &ctx.db, ws.node_id) catch return @intFromEnum(core.ExitCode.general_error);
            defer eph.deinit(a);
            const g_env = commands.makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, eph.patterns);
            const clean = git.isWorkTreeCleanAgainst(a, env.io, g_env, &cur_sha) catch true;
            if (!clean) {
                const pred_seq: u64 = @intCast(@max(@as(i64, 1), ws.next_seq));
                effects.addSnapshotCreated(a, .{
                    .sha = commands.ownStr(a, &owned_strs, &cur_sha) catch "",
                    .node_id = commands.ownStr(a, &owned_strs, ws.node_id) catch "",
                    .seq = pred_seq,
                    .kind = .snap,
                    .reason = .try_pre_snap,
                }) catch {};
                effects.addWorkspaceMutated(a, .{
                    .node_id = commands.ownStr(a, &owned_strs, ws.node_id) catch "",
                    .name = commands.ownStr(a, &owned_strs, ws.name) catch "",
                    .action = .snapped,
                }) catch {};
                effects.addFacet(a, .git_refs) catch {};
            }
        }
        if (env.json) {
            _ = json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                .node_id = ws.node_id,
                .name = ws.name,
                .pre_snap_sha = @as(?[]const u8, null),
                .pre_snap_seq = @as(?u64, null),
                .exit_code = @as(?u8, null),
                .signal = @as(?[]const u8, null),
                .auto_restored = false,
                .restore_hint = @as(?[]const u8, null),
                .command = cmd_preview,
                .argv = argv_slice,
            }, effects.build(), warnings.items);
        } else {
            env.stdout.print("dry-run try {s}: {s}\n", .{ ws.name, cmd_preview }) catch {};
        }
        return 0;
    }

    // Step 1: pre-snap under NodeLock(ws), then release NodeLock before exec!
    var snap_op_id: ?[]u8 = null;
    defer if (snap_op_id) |o| a.free(o);
    var pre_snap_sha: [40]u8 = undefined;
    var pre_snap_seq: u64 = 0;
    {
        var nlock = store.NodeLock.acquire(env.io, ctx.locks_dir, ws.node_id) catch {
            return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire workspace lock", true, "retry"));
        };
        defer nlock.release();

        const reloaded = (store.getWorkspaceById(a, &ctx.db, ws.node_id) catch return @intFromEnum(core.ExitCode.general_error)) orelse {
            return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "TARGET_NOT_FOUND", "workspace removed concurrently", false, ""));
        };
        ws.deinit(a);
        ws = reloaded;
        commands.hydrateWs(a, ctx.repo_store, &ws);

        const msg = args.message orelse "try pre-snapshot";
        var snap_out = switch (commands.snapWorkspaceLocked(a, env, &ctx, &ws, msg, .try_pre_snap, t_cmd, &snap_op_id, &effects, &owned_strs, &warnings)) {
            .ok => |s| s,
            .exit_code => |code| return @intFromEnum(code),
        };
        defer snap_out.deinit(a);
        pre_snap_sha = snap_out.sha;
        pre_snap_seq = snap_out.seq;
    }

    // Step 2: run child (waits strictly for child PGID exit & lease release inside runExecCore).
    const exec_out = switch (runExecCore(
        env,
        &ctx,
        &ws,
        args.jobs,
        args.no_slot,
        args.locks,
        args.slot_wait_timeout_s,
        args.lock_wait_timeout_s,
        args.git_shim,
        args.cmd,
        t_cmd,
        false,
        false,
        false,
        true,
    )) {
        .ok => |o| o,
        .err_exit => |code| return code,
    };

    // Step 3: if exit != 0 or signal received, auto-restore unless lease retained.
    var auto_restored = false;
    var restore_hint_owned: ?[]u8 = null;
    defer if (restore_hint_owned) |h| a.free(h);
    var restore_op_id: ?[]u8 = null;
    defer if (restore_op_id) |o| a.free(o);

    if (exec_out.exit_code != 0 or exec_out.term_signal != null) {
        if (exec_out.lease_retained) {
            restore_hint_owned = std.fmt.allocPrint(a, "metafs restore {s} {s} --discard-changes", .{ ws.name, pre_snap_sha }) catch null;
        } else {
            var restore_stdout: std.Io.Writer.Allocating = .init(a);
            defer restore_stdout.deinit();
            var restore_stderr: std.Io.Writer.Allocating = .init(a);
            defer restore_stderr.deinit();
            var restore_env = env;
            if (env.json) {
                restore_env.stdout = &restore_stdout.writer;
                restore_env.stderr = &restore_stderr.writer;
            }
            switch (commands.restoreWorkspaceInternal(
                a,
                restore_env,
                &ctx,
                &ws,
                pre_snap_sha,
                true,
                false,
                false,
                false,
                t_cmd,
                false,
                &restore_op_id,
                &effects,
                &owned_strs,
                &warnings,
            )) {
                .ok => |rb_val| {
                    var rb = rb_val;
                    rb.deinit(a);
                    auto_restored = true;
                },
                .exit_code => {
                    restore_hint_owned = std.fmt.allocPrint(a, "metafs restore {s} {s} --discard-changes", .{ ws.name, pre_snap_sha }) catch null;
                    if (env.json) {
                        const raw_out = std.mem.trim(u8, restore_stdout.written(), " \t\r\n");
                        const RestoreErrEnv = struct {
                            @"error": ?struct {
                                code: ?[]const u8 = null,
                                message: ?[]const u8 = null,
                            } = null,
                        };
                        var warn_msg: ?[]u8 = null;
                        if (raw_out.len > 0) {
                            if (std.json.parseFromSlice(RestoreErrEnv, a, raw_out, .{ .ignore_unknown_fields = true })) |parsed_val| {
                                var parsed = parsed_val;
                                defer parsed.deinit();
                                if (parsed.value.@"error") |eobj| {
                                    warn_msg = std.fmt.allocPrint(a, "auto-restore failed: [{s}] {s}", .{
                                        eobj.code orelse "ERROR",
                                        eobj.message orelse "restore failed",
                                    }) catch null;
                                }
                            } else |_| {
                                warn_msg = std.fmt.allocPrint(a, "auto-restore failed: {s}", .{raw_out}) catch null;
                            }
                        }
                        if (warn_msg == null) {
                            warn_msg = a.dupe(u8, "auto-restore failed") catch null;
                        }
                        if (warn_msg) |wm| {
                            warnings.append(a, wm) catch a.free(wm);
                        }
                    }
                },
            }
        }
    }

    const sig_name: ?[]const u8 = if (exec_out.term_signal) |s| signalName(s) else null;
    const final_op_id: ?[]const u8 = restore_op_id orelse snap_op_id;
    const exit_code_opt: ?u8 = if (exec_out.term_signal != null) null else exec_out.exit_code;

    if (env.json) {
        _ = json_mod.emitSuccess(env.stdout, true, t_cmd, final_op_id, false, .{
            .node_id = ws.node_id,
            .name = ws.name,
            .pre_snap_sha = pre_snap_sha[0..],
            .pre_snap_seq = pre_snap_seq,
            .exit_code = exit_code_opt,
            .signal = sig_name,
            .auto_restored = auto_restored,
            .restore_hint = restore_hint_owned,
            .command = cmd_preview,
            .argv = argv_slice,
        }, effects.build(), warnings.items);
    } else if (auto_restored) {
        env.stderr.print("metafs try: command exited {d}; auto-restored {s} -> {s}\n", .{ exec_out.exit_code, ws.name, pre_snap_sha[0..12] }) catch {};
    } else if (restore_hint_owned) |h| {
        env.stderr.print("metafs try: auto-restore skipped; run: {s}\n", .{h}) catch {};
    }
    return exec_out.exit_code;
}

// ---------------------------------------------------------------------------
// Command: leases (read-only; works on empty/pre-v4/v4 DBs)
// ---------------------------------------------------------------------------

pub fn cmdLeases(env: commands.ExecEnv, args: args_mod.LeasesArgs) core.ExitCode {
    _ = args;
    const a = env.allocator;
    const t_cmd = "leases";

    const EnvelopeJson = struct {
        source: []const u8,
        effective_cpus: u32,
        max_ram_mb: u64,
        avail_ram_mb: u64,
        low_mem_throttled: bool,
        cpu_pressure_avg10: ?f32,
        mem_pressure_avg10: ?f32,
        oom_kill_count: ?u64,
    };
    const LeaseJson = struct {
        slot_id: i64,
        domain_id: []const u8,
        owner_token: ?[]const u8,
        workspace_name: ?[]const u8,
        holder_pid: i64,
        holder_pgid: i64,
        jobs_granted: u32,
        lease_mode: []const u8,
        acquired_at_ms: i64,
        alive_status: []const u8,
        ledger: []const u8,
    };
    const ResourceLockJson = struct {
        lock_id: i64,
        domain_id: []const u8,
        resource_name: []const u8,
        count_granted: u32,
        capacity_hint: u32,
        owner_token: ?[]const u8,
        workspace_name: ?[]const u8,
        holder_pid: i64,
        holder_pgid: i64,
        acquired_at_ms: i64,
        alive_status: []const u8,
        ledger: []const u8,
    };

    const force_local = std.mem.eql(u8, env.environ_map.get("METAFS_HOST_RESOURCES") orelse "", "local");
    const domain_id = store.currentKernelDomainId();
    const host_env = store.probeHostEnvelope();
    const envelope_json: EnvelopeJson = .{
        .source = @tagName(host_env.source),
        .effective_cpus = host_env.effective_cpus,
        .max_ram_mb = host_env.max_ram_mb,
        .avail_ram_mb = host_env.avail_ram_mb,
        .low_mem_throttled = host_env.low_mem_throttled,
        .cpu_pressure_avg10 = host_env.cpu_pressure_avg10,
        .mem_pressure_avg10 = host_env.mem_pressure_avg10,
        .oom_kill_count = host_env.oom_kill_count,
    };
    const global_max_jobs = store.computeGlobalMaxJobs(.{
        .total_cpus = host_env.effective_cpus,
        .total_ram_mb = host_env.max_ram_mb,
        .avail_ram_mb = host_env.avail_ram_mb,
    }, (core.BuildConfig{}).mem_per_job_mb);

    var local_db_opt: ?store.Db = null;
    defer if (local_db_opt) |*ldb| ldb.close();
    var local_db_plain_opt: ?[]u8 = null;
    defer if (local_db_plain_opt) |lp| a.free(lp);
    var local_repo_id_opt: ?[]u8 = null;
    defer if (local_repo_id_opt) |rid| a.free(rid);

    if (commands.discoverHostRepoWithEnv(a, env.io, env.cwd, env.environ_map) catch null) |disc_val| {
        var disc = disc_val;
        defer disc.deinit(a);
        if (commands.realPathOwned(a, env.io, disc.host_root) catch null) |hr| {
            defer a.free(hr);
            if (store.projectStoreDir(a, hr) catch null) |rstore| {
                defer a.free(rstore);
                if (store.projectStateDbPath(a, rstore) catch null) |lp| {
                    if (a.dupeZ(u8, lp) catch null) |lpz| {
                        defer a.free(lpz);
                        if (store.Db.openFileReadOnlyAuto(a, env.io, lpz, lp, env.dry_run)) |ro_val| {
                            var ldb = ro_val.db;
                            if (store.getPrimaryRepo(a, &ldb) catch null) |r_val| {
                                var r = r_val;
                                local_repo_id_opt = a.dupe(u8, r.repo_id) catch null;
                                r.deinit(a);
                                local_db_opt = ldb;
                                local_db_plain_opt = lp;
                            } else {
                                ldb.close();
                                a.free(lp);
                            }
                        } else |_| {
                            a.free(lp);
                        }
                    } else {
                        a.free(lp);
                    }
                }
            }
        }
    }

    var local_token_to_name = std.StringHashMap([]u8).init(a);
    defer {
        var it = local_token_to_name.iterator();
        while (it.next()) |e| {
            a.free(e.key_ptr.*);
            a.free(e.value_ptr.*);
        }
        local_token_to_name.deinit();
    }
    if (local_db_opt) |*ldb| {
        if (local_repo_id_opt) |rid| {
            if (store.listWorkspaces(a, ldb, rid) catch null) |wss| {
                defer store.freeRecords(store.WorkspaceRecord, a, wss);
                for (wss) |w| {
                    const tok_src = w.host_alloc_token orelse w.node_id;
                    const tk = a.dupe(u8, tok_src) catch continue;
                    const nm = a.dupe(u8, w.name) catch {
                        a.free(tk);
                        continue;
                    };
                    if (local_token_to_name.fetchPut(tk, nm) catch null) |old| {
                        a.free(old.key);
                        a.free(old.value);
                    }
                }
            }
        }
    }

    var host_db_opt: ?store.Db = null;
    defer if (host_db_opt) |*hdb| hdb.close();
    var host_db_plain: ?[]u8 = null;
    defer if (host_db_plain) |p| a.free(p);
    var immutable_warning: bool = false;
    if (!force_local) {
        if (store.resolveMetafsHome(a, env.environ_map) catch null) |metafs_home| {
            defer a.free(metafs_home);
            if (store.hostResourcesDbPath(a, metafs_home) catch null) |db_plain| {
                if (Dir.cwd().statFile(env.io, db_plain, .{ .follow_symlinks = true }) catch null) |_| {
                    host_db_plain = db_plain;
                    const db_path = a.dupeZ(u8, db_plain) catch return .general_error;
                    defer a.free(db_path);
                    const ro = store.Db.openFileReadOnlyAuto(a, env.io, db_path, db_plain, env.dry_run) catch {
                        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_OPEN_FAILED", "failed to open METAFS_HOME/resources.db read-only", false, "check permissions on $METAFS_HOME/resources.db");
                    };
                    host_db_opt = ro.db;
                    immutable_warning = ro.degraded_immutable;
                } else {
                    a.free(db_plain);
                }
            }
        }
    }

    const imm_warn_msg = "host resource ledger opened immutable read-only (sandbox/read-only METAFS_HOME); uncheckpointed WAL entries may not be visible";

    const host_same_as_local = if (host_db_plain != null and local_db_plain_opt != null)
        std.mem.eql(u8, host_db_plain.?, local_db_plain_opt.?)
    else
        false;

    if (host_db_opt == null and local_db_opt == null) {
        if (env.json) {
            return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
                .ledger_scope = "global",
                .domain_id = domain_id,
                .envelope = envelope_json,
                .global_max_jobs = global_max_jobs,
                .used_pooled_jobs = @as(u64, 0),
                .leases = &[_]LeaseJson{},
                .resource_locks = &[_]ResourceLockJson{},
            }, &.{});
        }
        env.stdout.writeAll("(no active or zombie leases)\n") catch return .general_error;
        return .ok;
    }

    var host_rows: []store.BuildSlotLeaseRecord = &.{};
    var host_rows_owned = false;
    defer if (host_rows_owned) store.freeRecords(store.BuildSlotLeaseRecord, a, host_rows);
    if (host_db_opt) |*hdb| {
        host_rows = store.listActiveBuildSlotsReadOnly(a, hdb) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list build slot leases", false, "");
        };
        host_rows_owned = true;
    }

    var local_rows: []store.BuildSlotLeaseRecord = &.{};
    var local_rows_owned = false;
    defer if (local_rows_owned) store.freeRecords(store.BuildSlotLeaseRecord, a, local_rows);
    var host_lock_rows: []store.ResourceLockRecord = &.{};
    var host_lock_rows_owned = false;
    defer if (host_lock_rows_owned) store.freeRecords(store.ResourceLockRecord, a, host_lock_rows);
    var local_lock_rows: []store.ResourceLockRecord = &.{};
    var local_lock_rows_owned = false;
    defer if (local_lock_rows_owned) store.freeRecords(store.ResourceLockRecord, a, local_lock_rows);

    if (host_db_opt) |*hdb| {
        if (store.listActiveResourceLocksReadOnly(a, hdb) catch null) |hlr| {
            host_lock_rows = hlr;
            host_lock_rows_owned = true;
        }
    }
    if (local_db_opt != null and !host_same_as_local) {
        if (store.listActiveBuildSlotsReadOnly(a, &local_db_opt.?)) |lr| {
            local_rows = lr;
            local_rows_owned = true;
        } else |_| {
            if (host_db_opt == null) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list build slot leases", false, "");
            }
        }
        if (store.listActiveResourceLocksReadOnly(a, &local_db_opt.?) catch null) |llr| {
            local_lock_rows = llr;
            local_lock_rows_owned = true;
        }
    }

    const ledger_scope: []const u8 = if (force_local or (host_db_opt == null and local_db_opt != null))
        "repo_fallback"
    else if (host_db_opt != null and (local_rows.len > 0 or local_lock_rows.len > 0))
        "composite"
    else
        "global";

    const warn_slice: []const []const u8 = if (immutable_warning) &.{imm_warn_msg} else &.{};

    const PidStartKey = struct { pid: i64, start_ms: i64 };
    var host_keys: std.ArrayList(PidStartKey) = .empty;
    defer host_keys.deinit(a);
    var items: std.ArrayList(LeaseJson) = .empty;
    defer items.deinit(a);
    var used_pooled_jobs: u64 = 0;

    for (host_rows) |s| {
        const status = store.classifyLeaseLiveness(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms);
        if (s.lease_mode == .pooled) used_pooled_jobs += s.jobs_granted;
        if (s.pid_start_time_ms > 0) {
            host_keys.append(a, .{ .pid = s.holder_pid, .start_ms = s.pid_start_time_ms }) catch {};
        }
        const local_ws_name: ?[]const u8 = if (s.owner_token) |tok| local_token_to_name.get(tok) else null;
        items.append(a, .{
            .slot_id = s.slot_id,
            .domain_id = s.domain_id,
            .owner_token = s.owner_token,
            .workspace_name = local_ws_name,
            .holder_pid = s.holder_pid,
            .holder_pgid = s.holder_pgid,
            .jobs_granted = s.jobs_granted,
            .lease_mode = s.lease_mode.dbName(),
            .acquired_at_ms = s.acquired_at_ms,
            .alive_status = status.asString(),
            .ledger = "global",
        }) catch return .general_error;
    }

    for (local_rows) |s| {
        var dup = false;
        if (host_db_opt != null and s.pid_start_time_ms > 0) {
            for (host_keys.items) |hk| {
                if (hk.pid == s.holder_pid and hk.start_ms == s.pid_start_time_ms) {
                    dup = true;
                    break;
                }
            }
        }
        if (dup) continue;
        const status = store.classifyLeaseLiveness(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms);
        if (s.lease_mode == .pooled) used_pooled_jobs += s.jobs_granted;
        const local_ws_name: ?[]const u8 = if (s.owner_token) |tok| local_token_to_name.get(tok) else null;
        items.append(a, .{
            .slot_id = s.slot_id,
            .domain_id = s.domain_id,
            .owner_token = s.owner_token,
            .workspace_name = local_ws_name,
            .holder_pid = s.holder_pid,
            .holder_pgid = s.holder_pgid,
            .jobs_granted = s.jobs_granted,
            .lease_mode = s.lease_mode.dbName(),
            .acquired_at_ms = s.acquired_at_ms,
            .alive_status = status.asString(),
            .ledger = "repo_local",
        }) catch return .general_error;
    }

    const LockKey = struct { name: []const u8, pid: i64, start_ms: i64 };
    var host_lock_keys: std.ArrayList(LockKey) = .empty;
    defer host_lock_keys.deinit(a);
    var lock_items: std.ArrayList(ResourceLockJson) = .empty;
    defer lock_items.deinit(a);

    for (host_lock_rows) |lr| {
        const status = store.classifyLeaseLiveness(lr.holder_pid, lr.pid_start_time_ms, lr.holder_pgid, lr.pgid_start_time_ms);
        if (lr.pid_start_time_ms > 0) {
            host_lock_keys.append(a, .{ .name = lr.resource_name, .pid = lr.holder_pid, .start_ms = lr.pid_start_time_ms }) catch {};
        }
        const local_ws_name: ?[]const u8 = if (lr.owner_token) |tok| local_token_to_name.get(tok) else null;
        lock_items.append(a, .{
            .lock_id = lr.lock_id,
            .domain_id = lr.domain_id,
            .resource_name = lr.resource_name,
            .count_granted = lr.count_granted,
            .capacity_hint = lr.capacity_hint,
            .owner_token = lr.owner_token,
            .workspace_name = local_ws_name,
            .holder_pid = lr.holder_pid,
            .holder_pgid = lr.holder_pgid,
            .acquired_at_ms = lr.acquired_at_ms,
            .alive_status = status.asString(),
            .ledger = "global",
        }) catch return .general_error;
    }
    for (local_lock_rows) |lr| {
        var dup = false;
        if (host_db_opt != null and lr.pid_start_time_ms > 0) {
            for (host_lock_keys.items) |hk| {
                if (hk.pid == lr.holder_pid and hk.start_ms == lr.pid_start_time_ms and std.mem.eql(u8, hk.name, lr.resource_name)) {
                    dup = true;
                    break;
                }
            }
        }
        if (dup) continue;
        const status = store.classifyLeaseLiveness(lr.holder_pid, lr.pid_start_time_ms, lr.holder_pgid, lr.pgid_start_time_ms);
        const local_ws_name: ?[]const u8 = if (lr.owner_token) |tok| local_token_to_name.get(tok) else null;
        lock_items.append(a, .{
            .lock_id = lr.lock_id,
            .domain_id = lr.domain_id,
            .resource_name = lr.resource_name,
            .count_granted = lr.count_granted,
            .capacity_hint = lr.capacity_hint,
            .owner_token = lr.owner_token,
            .workspace_name = local_ws_name,
            .holder_pid = lr.holder_pid,
            .holder_pgid = lr.holder_pgid,
            .acquired_at_ms = lr.acquired_at_ms,
            .alive_status = status.asString(),
            .ledger = "repo_local",
        }) catch return .general_error;
    }

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .ledger_scope = ledger_scope,
            .domain_id = domain_id,
            .envelope = envelope_json,
            .global_max_jobs = global_max_jobs,
            .used_pooled_jobs = used_pooled_jobs,
            .leases = items.items,
            .resource_locks = lock_items.items,
        }, warn_slice);
    }
    if (immutable_warning) {
        env.stderr.print("warning: {s}\n", .{imm_warn_msg}) catch return .general_error;
    }
    if (items.items.len == 0 and lock_items.items.len == 0) {
        env.stdout.writeAll("(no active or zombie leases)\n") catch return .general_error;
        return .ok;
    }
    env.stdout.print("global_max_jobs={d} used_pooled_jobs={d} ledger_scope={s}\n", .{ global_max_jobs, used_pooled_jobs, ledger_scope }) catch return .general_error;
    if (items.items.len > 0) {
        env.stdout.writeAll("SLOT\tOWNER\tWORKSPACE\tPID\tPGID\tJOBS\tMODE\tSTATUS\tACQUIRED_MS\n") catch return .general_error;
        for (items.items) |it| {
            env.stdout.print("{d}\t{s}\t{s}\t{d}\t{d}\t{d}\t{s}\t{s}\t{d}\n", .{
                it.slot_id, it.owner_token orelse "-", it.workspace_name orelse "external", it.holder_pid, it.holder_pgid, it.jobs_granted, it.lease_mode, it.alive_status, it.acquired_at_ms,
            }) catch return .general_error;
        }
    }
    if (lock_items.items.len > 0) {
        env.stdout.writeAll("LOCK\tRESOURCE\tCOUNT/CAP\tOWNER\tWORKSPACE\tPID\tPGID\tSTATUS\tLEDGER\n") catch return .general_error;
        for (lock_items.items) |li| {
            env.stdout.print("{d}\t{s}\t{d}/{d}\t{s}\t{s}\t{d}\t{d}\t{s}\t{s}\n", .{
                li.lock_id, li.resource_name, li.count_granted, li.capacity_hint, li.owner_token orelse "-", li.workspace_name orelse "external", li.holder_pid, li.holder_pgid, li.alive_status, li.ledger,
            }) catch return .general_error;
        }
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: sys warm
// ---------------------------------------------------------------------------

pub fn scrubGitEnvAndSetCeiling(env_map: *std.process.Environ.Map, ceiling_dir: ?[]const u8) !void {
    const scrubbed_git_vars = [_][]const u8{
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    };
    for (scrubbed_git_vars) |k| _ = env_map.swapRemove(k);
    if (ceiling_dir) |dir| {
        try env_map.put("GIT_CEILING_DIRECTORIES", dir);
    }
}

fn isFdOpen(fd: std.c.fd_t) bool {
    return std.c.fcntl(fd, std.posix.F.GETFD, @as(c_int, 0)) >= 0;
}

test "spawnWithLaunchBarrier failing bind_cb kills child before exec" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const marker_path = try Dir.path.join(gpa, &.{ tmp_abs, "should_not_exist.txt" });
    defer gpa.free(marker_path);

    const script = try std.fmt.allocPrint(gpa, "echo RAN > '{s}'", .{marker_path});
    defer gpa.free(script);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("PATH", "/usr/bin:/bin");

    const FailCtx = struct {
        captured_pgid: i64 = 0,
        fn cb(raw: ?*anyopaque, pgid: i64, _: i64) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.captured_pgid = pgid;
            return error.SimulatedBindFailure;
        }
    };
    var fctx: FailCtx = .{};

    const res = spawnWithLaunchBarrier(gpa, io, .{
        .argv = &.{ "sh", "-c", script },
        .cwd = tmp_abs,
        .env_map = &env_map,
        .install_signals = false,
        .bind_ctx = &fctx,
        .bind_cb = FailCtx.cb,
    });
    try std.testing.expectError(error.SlotBindFailed, res);
    try std.testing.expect(fctx.captured_pgid > 0);
    try std.testing.expect(!store.isProcessGroupAlive(fctx.captured_pgid));
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, marker_path, .{}));
}

test "spawnWithLaunchBarrier succeeding bind_cb runs in cwd with env, exits 42, and closes barrier FDs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const out_path = try Dir.path.join(gpa, &.{ tmp_abs, "child_check.txt" });
    defer gpa.free(out_path);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("PATH", "/usr/bin:/bin");
    try env_map.put("METAFS_BARRIER_TEST", "ok_value_42");
    try env_map.put("METAFS_CHECK_OUT", out_path);

    var pre_open = [_]bool{false} ** 256;
    for (0..pre_open.len) |i| {
        pre_open[i] = isFdOpen(@intCast(i));
    }

    const OkCtx = struct {
        pre_open: *const [256]bool,
        called: bool = false,
        captured_pgid: i64 = 0,
        barrier_fd_count: usize = 0,
        all_barrier_fds_cloexec: bool = true,
        fn cb(raw: ?*anyopaque, pgid: i64, start_ms: i64) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.called = true;
            self.captured_pgid = pgid;
            if (start_ms <= 0) return error.InvalidStartTime;
            for (0..self.pre_open.len) |i| {
                if (!self.pre_open[i] and isFdOpen(@intCast(i))) {
                    self.barrier_fd_count += 1;
                    const flags = std.c.fcntl(@intCast(i), std.posix.F.GETFD, @as(c_int, 0));
                    if (flags < 0 or (flags & std.posix.FD_CLOEXEC) == 0) {
                        self.all_barrier_fds_cloexec = false;
                    }
                }
            }
        }
    };
    var octx: OkCtx = .{ .pre_open = &pre_open };

    const res = try spawnWithLaunchBarrier(gpa, io, .{
        .argv = &.{
            "sh",
            "-c",
            "printf '%s|%s' \"$(pwd -P)\" \"$METAFS_BARRIER_TEST\" > \"$METAFS_CHECK_OUT\" && exit 42",
        },
        .cwd = tmp_abs,
        .env_map = &env_map,
        .install_signals = false,
        .bind_ctx = &octx,
        .bind_cb = OkCtx.cb,
    });
    try std.testing.expect(octx.called);
    try std.testing.expect(octx.captured_pgid > 0);
    try std.testing.expectEqual(octx.captured_pgid, res.child_pgid);
    try std.testing.expectEqual(@as(u8, 42), res.exit_code);
    try std.testing.expect(res.cpu_ms != null and res.cpu_ms.? >= 0);
    try std.testing.expect(res.max_proc_rss_mb != null and res.max_proc_rss_mb.? >= 0);
    try std.testing.expectEqual(@as(usize, 2), octx.barrier_fd_count);
    try std.testing.expect(octx.all_barrier_fds_cloexec);

    for (0..pre_open.len) |i| {
        try std.testing.expectEqual(pre_open[i], isFdOpen(@intCast(i)));
    }

    const got = try Dir.cwd().readFileAlloc(io, out_path, gpa, .limited(4096));
    defer gpa.free(got);
    const expected = try std.fmt.allocPrint(gpa, "{s}|ok_value_42", .{tmp_abs});
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, got);
}

test "buildExecArgv injects -j for zig build and skips explicit -j, help, post-separator, and non-zig commands" {
    const gpa = std.testing.allocator;

    // 1. `zig build` injects `-j2` right after `build`.
    {
        const cmd = [_][:0]const u8{ "/opt/zig/zig", "build", "--summary", "all" };
        const res = try buildExecArgv(gpa, &cmd, 2);
        defer gpa.free(res.argv);
        defer if (res.injected_flag) |f| gpa.free(f);
        try std.testing.expectEqual(@as(usize, 5), res.argv.len);
        try std.testing.expectEqualStrings("/opt/zig/zig", res.argv[0]);
        try std.testing.expectEqualStrings("build", res.argv[1]);
        try std.testing.expectEqualStrings("-j2", res.argv[2]);
        try std.testing.expectEqualStrings("--summary", res.argv[3]);
        try std.testing.expectEqualStrings("all", res.argv[4]);
        try std.testing.expect(res.injected_flag != null);
        try std.testing.expectEqualStrings("-j2", res.injected_flag.?);
    }

    // 2. `granted_jobs == 0` clamps to `-j1`.
    {
        const cmd = [_][:0]const u8{ "zig", "build" };
        const res = try buildExecArgv(gpa, &cmd, 0);
        defer gpa.free(res.argv);
        defer if (res.injected_flag) |f| gpa.free(f);
        try std.testing.expectEqualStrings("-j1", res.argv[2]);
    }

    // 3. Explicit `-j5` or `-j` skips injection.
    for ([_][]const [:0]const u8{
        &.{ "zig", "build", "-j5" },
        &.{ "zig", "build", "-j", "3" },
        &.{ "zig", "build", "--help" },
        &.{ "zig", "build", "-h" },
        &.{ "cargo", "build" },
        &.{ "zig", "test" },
    }) |cmd| {
        const res = try buildExecArgv(gpa, cmd, 2);
        defer gpa.free(res.argv);
        defer if (res.injected_flag) |f| gpa.free(f);
        try std.testing.expect(res.injected_flag == null);
        try std.testing.expectEqual(cmd.len, res.argv.len);
        for (cmd, res.argv) |want, got| {
            try std.testing.expectEqualStrings(want, got);
        }
    }

    // 4. `-j` after `--` does NOT suppress injection (belongs to child args).
    {
        const cmd = [_][:0]const u8{ "zig", "build", "run", "--", "-j4" };
        const res = try buildExecArgv(gpa, &cmd, 3);
        defer gpa.free(res.argv);
        defer if (res.injected_flag) |f| gpa.free(f);
        try std.testing.expect(res.injected_flag != null);
        try std.testing.expectEqualStrings("-j3", res.argv[2]);
    }
}

test "loadMetafsConfig merges shared .metafs.json and local .metafs/config.json safely" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const local_dir = try Dir.path.join(gpa, &.{ root, ".metafs" });
    defer gpa.free(local_dir);
    try Dir.cwd().createDirPath(io, local_dir);

    // Neither exists -> null.
    try std.testing.expect((try loadMetafsConfig(gpa, io, root, null)) == null);

    // Only shared exists.
    const shared_p = try Dir.path.join(gpa, &.{ root, ".metafs.json" });
    defer gpa.free(shared_p);
    try Dir.cwd().writeFile(io, .{
        .sub_path = shared_p,
        .data =
        \\{"version":2,"warm_dirs":[{"path":".zig-cache"}],"exclude_dirs":["dist/"],"resources":{"gpu":2,"db":1},"build":{"warm_max_mb":1024},"slots":{"a":{"kind":"const","value":"from_shared"},"b":{"kind":"const","value":"keep_shared"}}}
        ,
    });
    {
        var p = (try loadMetafsConfig(gpa, io, root, null)).?;
        defer p.deinit();
        try std.testing.expectEqual(@as(usize, 1), p.value.warm_dirs.len);
        try std.testing.expectEqualStrings(".zig-cache", p.value.warm_dirs[0].path);
        try std.testing.expectEqual(@as(u32, 2), p.value.resources.?.map.get("gpu").?);
        try std.testing.expectEqual(@as(u64, 1024), p.value.build.warm_max_mb);
    }

    // Both exist: local overrides resources.gpu and replaces slot `a` atomically while preserving `db`, `b`, and `warm_dirs`.
    const local_p = try Dir.path.join(gpa, &.{ local_dir, "config.json" });
    defer gpa.free(local_p);
    try Dir.cwd().writeFile(io, .{
        .sub_path = local_p,
        .data =
        \\{"resources":{"gpu":4},"slots":{"a":{"kind":"port"}}}
        ,
    });
    {
        var p = (try loadMetafsConfig(gpa, io, root, null)).?;
        defer p.deinit();
        try std.testing.expectEqual(@as(u32, 4), p.value.resources.?.map.get("gpu").?);
        try std.testing.expectEqual(@as(u32, 1), p.value.resources.?.map.get("db").?);
        try std.testing.expectEqualStrings(".zig-cache", p.value.warm_dirs[0].path);
        try std.testing.expectEqual(@as(u64, 1024), p.value.build.warm_max_mb);
        const sa = p.value.slots.?.map.get("a").?;
        try std.testing.expectEqual(core.SlotKind.port, sa.kind);
        try std.testing.expect(sa.value == null);
        const sb = p.value.slots.?.map.get("b").?;
        try std.testing.expectEqualStrings("keep_shared", sb.value.?);
    }

    // Explicit --config ignores both shared and local files.
    const ext_p = try Dir.path.join(gpa, &.{ root, "explicit.json" });
    defer gpa.free(ext_p);
    try Dir.cwd().writeFile(io, .{ .sub_path = ext_p, .data = "{\"version\":2,\"build\":{\"warm_max_mb\":256}}" });
    {
        var p = (try loadMetafsConfig(gpa, io, root, ext_p)).?;
        defer p.deinit();
        try std.testing.expectEqual(@as(u64, 256), p.value.build.warm_max_mb);
        try std.testing.expectEqual(@as(usize, 0), p.value.warm_dirs.len);
    }

    // Legacy v1 `adapters` key in local config fails closed with LegacyAdaptersRemoved.
    try Dir.cwd().writeFile(io, .{ .sub_path = local_p, .data = "{\"adapters\":{\"enabled\":[\"zig\"]}}" });
    try std.testing.expectError(error.LegacyAdaptersRemoved, loadMetafsConfig(gpa, io, root, null));

    // Invalid field in local .metafs/config.json fails closed.
    try Dir.cwd().writeFile(io, .{ .sub_path = local_p, .data = "{\"unknown_key\":true}" });
    try std.testing.expectError(error.InvalidConfig, loadMetafsConfig(gpa, io, root, null));
}

test "composeBaseEnvPlan and formatEnv emit universal concurrency vars and preserve MAKEFLAGS" {
    const gpa = std.testing.allocator;
    var caller = std.process.Environ.Map.init(gpa);
    defer caller.deinit();
    try caller.put("MAKEFLAGS", "--no-print-directory");

    var plan = try composeBaseEnvPlan(gpa, &caller, .{
        .node_id = "ws_1",
        .node_name = "demo",
        .work_dir = "/tmp/w",
        .base_commit = "abc",
        .build_jobs = 3,
        .locks_csv = "db:1,gpu:2",
    });
    defer plan.deinit(gpa);

    const json_out = try formatEnv(gpa, plan.entries, .json);
    defer gpa.free(json_out);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, json_out, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("3", obj.get("METAFS_BUILD_JOBS").?.string);
    try std.testing.expectEqualStrings("3", obj.get("CARGO_BUILD_JOBS").?.string);
    try std.testing.expectEqualStrings("3", obj.get("CMAKE_BUILD_PARALLEL_LEVEL").?.string);
    try std.testing.expectEqualStrings("--no-print-directory -j3", obj.get("MAKEFLAGS").?.string);
    try std.testing.expectEqualStrings("db:1,gpu:2", obj.get("METAFS_LOCKS").?.string);

    // Exact MAKEFLAGS job flag detection.
    const cases = [_]struct { in: ?[]const u8, want: []const u8 }{
        .{ .in = "-j", .want = "-j" },
        .{ .in = "-j4", .want = "-j4" },
        .{ .in = "--jobs=2", .want = "--jobs=2" },
        .{ .in = "--jobserver-auth=r,w", .want = "--jobserver-auth=r,w" },
        .{ .in = "-jfoo", .want = "-jfoo -j3" },
        .{ .in = null, .want = "-j3" },
    };
    for (cases) |c| {
        const got = try buildMakeflagsWithJobs(gpa, c.in, 3);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(c.want, got);
    }
}

test "spawnWithLaunchBarrier redirect_stdout_to_stderr keeps FD 1 clean" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    var out_pipe: [2]std.c.fd_t = .{ -1, -1 };
    var err_pipe: [2]std.c.fd_t = .{ -1, -1 };
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&out_pipe));
    defer {
        closeFd(&out_pipe[0]);
        closeFd(&out_pipe[1]);
    }
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&err_pipe));
    defer {
        closeFd(&err_pipe[0]);
        closeFd(&err_pipe[1]);
    }

    const saved_out = std.c.dup(std.posix.STDOUT_FILENO);
    const saved_err = std.c.dup(std.posix.STDERR_FILENO);
    try std.testing.expect(saved_out >= 0 and saved_err >= 0);
    defer {
        _ = std.c.dup2(saved_out, std.posix.STDOUT_FILENO);
        _ = std.c.dup2(saved_err, std.posix.STDERR_FILENO);
        _ = std.c.close(saved_out);
        _ = std.c.close(saved_err);
    }
    _ = std.c.dup2(out_pipe[1], std.posix.STDOUT_FILENO);
    _ = std.c.dup2(err_pipe[1], std.posix.STDERR_FILENO);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("PATH", "/usr/bin:/bin");

    const res = try spawnWithLaunchBarrier(gpa, io, .{
        .argv = &.{ "sh", "-c", "printf NOISY_OUT; printf NOISY_ERR >&2" },
        .cwd = tmp_abs,
        .env_map = &env_map,
        .install_signals = false,
        .redirect_stdout_to_stderr = true,
    });
    _ = std.c.dup2(saved_out, std.posix.STDOUT_FILENO);
    _ = std.c.dup2(saved_err, std.posix.STDERR_FILENO);
    closeFd(&out_pipe[1]);
    closeFd(&err_pipe[1]);

    try std.testing.expectEqual(@as(u8, 0), res.exit_code);
    var out_buf: [128]u8 = undefined;
    const out_n = std.c.read(out_pipe[0], &out_buf, out_buf.len);
    try std.testing.expectEqual(@as(isize, 0), out_n);

    var err_buf: [256]u8 = undefined;
    var err_len: usize = 0;
    while (err_len < err_buf.len) {
        const n = std.c.read(err_pipe[0], err_buf[err_len..].ptr, err_buf.len - err_len);
        if (n <= 0) break;
        err_len += @intCast(n);
    }
    try std.testing.expect(std.mem.indexOf(u8, err_buf[0..err_len], "NOISY_OUT") != null);
    try std.testing.expect(std.mem.indexOf(u8, err_buf[0..err_len], "NOISY_ERR") != null);
}

test "spawnWithLaunchBarrier honors WIFEXITED code after caught SIGINT and reports term_signal only on WIFSIGNALED" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("PATH", "/usr/bin:/bin");

    const parent_pid = std.c.getpid();

    // 1. Child traps SIGINT, saves file, and exits 0 -> exit_code == 0, term_signal == null.
    {
        const ready_p = try Dir.path.join(gpa, &.{ tmp_abs, "trap0.ready" });
        defer gpa.free(ready_p);
        const saved_p = try Dir.path.join(gpa, &.{ tmp_abs, "trap0.saved" });
        defer gpa.free(saved_p);
        const sender_cmd = try std.fmt.allocPrint(
            gpa,
            "i=0; while [ $i -lt 200 ] && [ ! -f '{s}' ]; do sleep 0.01; i=$((i+1)); done; kill -INT {d}",
            .{ ready_p, parent_pid },
        );
        defer gpa.free(sender_cmd);
        var sender = try std.process.spawn(io, .{
            .argv = &.{ "/bin/sh", "-c", sender_cmd },
            .environ_map = &env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer _ = sender.wait(io) catch {};

        const child_cmd = try std.fmt.allocPrint(
            gpa,
            "trap 'printf graceful > \"{s}\"; exit 0' INT; : > \"{s}\"; i=0; while [ $i -lt 200 ]; do sleep 0.02; i=$((i+1)); done; exit 99",
            .{ saved_p, ready_p },
        );
        defer gpa.free(child_cmd);
        const res = try spawnWithLaunchBarrier(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", child_cmd },
            .cwd = tmp_abs,
            .env_map = &env_map,
            .install_signals = true,
        });
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expectEqual(@as(?c_int, null), res.term_signal);
        const saved = try Dir.cwd().readFileAlloc(io, saved_p, gpa, .limited(64));
        defer gpa.free(saved);
        try std.testing.expectEqualStrings("graceful", saved);
    }

    // 2. Child traps SIGINT and exits 42 -> exit_code == 42, term_signal == null.
    {
        const ready_p = try Dir.path.join(gpa, &.{ tmp_abs, "trap42.ready" });
        defer gpa.free(ready_p);
        const sender_cmd = try std.fmt.allocPrint(
            gpa,
            "i=0; while [ $i -lt 200 ] && [ ! -f '{s}' ]; do sleep 0.01; i=$((i+1)); done; kill -INT {d}",
            .{ ready_p, parent_pid },
        );
        defer gpa.free(sender_cmd);
        var sender = try std.process.spawn(io, .{
            .argv = &.{ "/bin/sh", "-c", sender_cmd },
            .environ_map = &env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer _ = sender.wait(io) catch {};

        const child_cmd = try std.fmt.allocPrint(
            gpa,
            "trap 'exit 42' INT; : > \"{s}\"; i=0; while [ $i -lt 200 ]; do sleep 0.02; i=$((i+1)); done; exit 99",
            .{ready_p},
        );
        defer gpa.free(child_cmd);
        const res = try spawnWithLaunchBarrier(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", child_cmd },
            .cwd = tmp_abs,
            .env_map = &env_map,
            .install_signals = true,
        });
        try std.testing.expectEqual(@as(u8, 42), res.exit_code);
        try std.testing.expectEqual(@as(?c_int, null), res.term_signal);
    }

    // 3. Uncaught SIGTERM kills child via signal (WIFSIGNALED) -> term_signal == SIGTERM, exit_code == 143.
    {
        const ready_p = try Dir.path.join(gpa, &.{ tmp_abs, "untrapped.ready" });
        defer gpa.free(ready_p);
        const sender_cmd = try std.fmt.allocPrint(
            gpa,
            "i=0; while [ $i -lt 200 ] && [ ! -f '{s}' ]; do sleep 0.01; i=$((i+1)); done; kill -TERM {d}",
            .{ ready_p, parent_pid },
        );
        defer gpa.free(sender_cmd);
        var sender = try std.process.spawn(io, .{
            .argv = &.{ "/bin/sh", "-c", sender_cmd },
            .environ_map = &env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer _ = sender.wait(io) catch {};

        const child_cmd = try std.fmt.allocPrint(gpa, ": > \"{s}\"; exec sleep 10", .{ready_p});
        defer gpa.free(child_cmd);
        const res = try spawnWithLaunchBarrier(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", child_cmd },
            .cwd = tmp_abs,
            .env_map = &env_map,
            .install_signals = true,
        });
        try std.testing.expectEqual(@as(?c_int, @intCast(@intFromEnum(std.posix.SIG.TERM))), res.term_signal);
        try std.testing.expectEqual(@as(u8, 128 + @as(u8, @intCast(@intFromEnum(std.posix.SIG.TERM)))), res.exit_code);
    }
}
