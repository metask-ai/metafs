//! CLI v2 handlers for `env`, `exec`, `try`, `sys warm`, and `leases`,
//! plus shared adapter, effective-config, and Rust warm-manifest helpers.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const adapter = @import("adapter");
const args_mod = @import("args.zig");
const json_mod = @import("json.zig");
const commands = @import("commands.zig");
const git_shim = @import("git_shim.zig");
const zig_shim = @import("zig_shim.zig");
const bindings_cli = @import("bindings.zig");

const Io = std.Io;
const Dir = Io.Dir;

var active_child_pgid: std.atomic.Value(std.posix.pid_t) = .init(0);
var last_forwarded_sig: std.atomic.Value(c_int) = .init(0);

fn forwardSignalHandler(sig: std.posix.SIG) callconv(.c) void {
    last_forwarded_sig.store(@intCast(@intFromEnum(sig)), .release);
    const pgid = active_child_pgid.load(.acquire);
    if (pgid > 0) {
        _ = std.c.kill(-pgid, sig);
    }
}

pub const NodeEffectiveConfig = struct {
    schema_version: u32 = 2,
    git_shim: []const u8 = "off",
    adapters: ?[]const []const u8 = null,
    rust: core.RustAdapterConfig = .{},
    zig: core.ZigAdapterConfig = .{},
    build: core.BuildConfig = .{},
    seed_include: []const []const u8 = &.{},
    ephemeral_exclude: []const []const u8 = &.{},
    bindings_spec: ?core.BindingsConfig = null,
    bindings_frozen: ?core.FrozenBindings = null,
};

pub const warm_provenance: []const u8 = "metafs_warm_clean_b0_build";

pub const WarmManifest = struct {
    schema_version: u32 = 2,
    provenance: []const u8 = "",
    warm_key: []const u8,
    b0_tree_sha: []const u8,
    rustc_vv: []const u8,
    profile: []const u8,
    target_triple: ?[]const u8 = null,
    features: []const u8,
    effective_rustflags: []const u8,
    created_at_ms: i64,
};

pub const ZigWarmManifest = struct {
    schema_version: u32 = 2,
    adapter: []const u8 = "zig",
    provenance: []const u8 = "",
    warm_key: []const u8,
    b0_tree_sha: []const u8,
    zig_version: []const u8,
    step: []const u8 = "",
    optimize: []const u8 = "",
    target_triple: ?[]const u8 = null,
    created_at_ms: i64,
};

pub const BindChildFn = *const fn (ctx: ?*anyopaque, child_pgid: i64, pgid_start_ms: i64) anyerror!void;

pub const BarrierSpawnOptions = struct {
    argv: []const []const u8,
    cwd: []const u8,
    env_map: *const std.process.Environ.Map,
    install_signals: bool = false,
    bind_ctx: ?*anyopaque = null,
    bind_cb: ?BindChildFn = null,
    diag_errno: ?*c_int = null,
};

pub const BarrierSpawnResult = struct {
    exit_code: u8,
    child_pgid: i64,
    term_signal: ?c_int = null,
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

fn waitpidRetry(pid: std.c.pid_t) ?c_int {
    var status: c_int = 0;
    while (true) {
        const w = std.c.waitpid(pid, &status, 0);
        if (w < 0) {
            if (std.c.errno(w) == .INTR) continue;
            return null;
        }
        return status;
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

fn spawnWithLaunchBarrier(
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
        _ = waitpidRetry(pid);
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
            _ = waitpidRetry(pid);
            return error.SlotBindFailed;
        };
    }

    var prev_int: std.posix.Sigaction = undefined;
    var prev_term: std.posix.Sigaction = undefined;
    if (opts.install_signals) {
        last_forwarded_sig.store(0, .release);
        const sa: std.posix.Sigaction = .{
            .handler = .{ .handler = forwardSignalHandler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.INT, &sa, &prev_int);
        std.posix.sigaction(std.posix.SIG.TERM, &sa, &prev_term);
        std.debug.assert(active_child_pgid.load(.acquire) == 0);
        active_child_pgid.store(pid, .release);
    }
    defer if (opts.install_signals) {
        active_child_pgid.store(0, .release);
        std.posix.sigaction(std.posix.SIG.INT, &prev_int, null);
        std.posix.sigaction(std.posix.SIG.TERM, &prev_term, null);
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
        _ = waitpidRetry(pid);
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
        _ = waitpidRetry(pid);
        return error.ExecFailed;
    }

    const status = waitpidRetry(pid) orelse return error.WaitFailed;
    const dec = decodeWaitStatus(status);
    const fwd_sig = last_forwarded_sig.load(.acquire);
    const eff_sig: ?c_int = dec.sig orelse if (fwd_sig != 0) fwd_sig else null;
    const eff_code: u8 = if (dec.sig == null and fwd_sig != 0)
        @intCast(@min(@as(c_int, 255), 128 + fwd_sig))
    else
        dec.code;
    return .{
        .exit_code = eff_code,
        .child_pgid = pgid,
        .term_signal = eff_sig,
    };
}

const SlotBindCtx = struct {
    io: Io,
    db: *store.Db,
    locks_dir: []const u8,
    slot_id: i64,
    out_child_pgid: *i64,
};

fn bindSlotCb(raw_ctx: ?*anyopaque, pgid: i64, pgid_start_ms: i64) anyerror!void {
    const bctx: *SlotBindCtx = @ptrCast(@alignCast(raw_ctx.?));
    try store.bindBuildSlotToChildPgid(bctx.io, bctx.db, bctx.locks_dir, bctx.slot_id, pgid, pgid_start_ms);
    bctx.out_child_pgid.* = pgid;
}

fn isCargoNetOffline(env_map: *const std.process.Environ.Map) bool {
    const val = env_map.get("CARGO_NET_OFFLINE") orelse return false;
    return std.mem.eql(u8, val, "true");
}

fn buildWarmCargoArgv(
    allocator: std.mem.Allocator,
    profile: []const u8,
    target_triple: ?[]const u8,
    features_csv: []const u8,
    offline: bool,
    env_map: *const std.process.Environ.Map,
) ![][]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(allocator);
    try argv.append(allocator, "cargo");
    try argv.append(allocator, "build");
    if (!std.mem.eql(u8, profile, "dev")) {
        try argv.append(allocator, "--profile");
        try argv.append(allocator, profile);
    }
    if (target_triple) |triple| {
        try argv.append(allocator, "--target");
        try argv.append(allocator, triple);
    }
    if (features_csv.len > 0) {
        try argv.append(allocator, "--features");
        try argv.append(allocator, features_csv);
    }
    if (offline or isCargoNetOffline(env_map)) {
        try argv.append(allocator, "--offline");
    }
    return argv.toOwnedSlice(allocator);
}

const OwnedArgv = struct {
    argv: [][]const u8,
    owned: [][]u8,

    fn deinit(self: *OwnedArgv, allocator: std.mem.Allocator) void {
        for (self.owned) |s| allocator.free(s);
        allocator.free(self.owned);
        allocator.free(self.argv);
        self.* = undefined;
    }
};

fn buildWarmZigArgv(
    allocator: std.mem.Allocator,
    step: []const u8,
    optimize: []const u8,
    target_triple: ?[]const u8,
    jobs_opt: ?u32,
) !OwnedArgv {
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(allocator);
    var owned: std.ArrayList([]u8) = .empty;
    errdefer {
        for (owned.items) |s| allocator.free(s);
        owned.deinit(allocator);
    }

    try argv.append(allocator, "zig");
    try argv.append(allocator, "build");
    if (jobs_opt) |j| {
        if (j > 0) {
            const jflag = try std.fmt.allocPrint(allocator, "-j{d}", .{j});
            errdefer allocator.free(jflag);
            try owned.append(allocator, jflag);
            try argv.append(allocator, jflag);
        }
    }
    if (step.len > 0) {
        try argv.append(allocator, step);
    }
    if (optimize.len > 0) {
        const oflag = try std.fmt.allocPrint(allocator, "-Doptimize={s}", .{optimize});
        errdefer allocator.free(oflag);
        try owned.append(allocator, oflag);
        try argv.append(allocator, oflag);
    }
    if (target_triple) |triple| {
        const tflag = try std.fmt.allocPrint(allocator, "-Dtarget={s}", .{triple});
        errdefer allocator.free(tflag);
        try owned.append(allocator, tflag);
        try argv.append(allocator, tflag);
    }
    return .{
        .argv = try argv.toOwnedSlice(allocator),
        .owned = try owned.toOwnedSlice(allocator),
    };
}

pub fn parseAdaptersCsv(allocator: std.mem.Allocator, csv: []const u8) ![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |s| allocator.free(s);
        list.deinit(allocator);
    }
    const trimmed = std.mem.trim(u8, csv, " \t\r\n");
    if (trimmed.len == 0) return list.toOwnedSlice(allocator);

    var it = std.mem.splitScalar(u8, trimmed, ',');
    while (it.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t\r\n");
        if (part.len == 0) continue;
        const dup = try allocator.dupe(u8, part);
        errdefer allocator.free(dup);
        try list.append(allocator, dup);
    }
    return list.toOwnedSlice(allocator);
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

pub fn decodeDefaultAdaptersJson(allocator: std.mem.Allocator, raw_json: []const u8) ![][]u8 {
    return decodeStringListJson(allocator, raw_json);
}

pub fn encodeAdaptersJson(allocator: std.mem.Allocator, ids: []const []const u8) ![]u8 {
    return encodeStringListJson(allocator, ids);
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
    var parsed = std.json.parseFromSlice(NodeEffectiveConfig, allocator, trimmed, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch return null;
    if (parsed.value.adapters == null) {
        parsed.deinit();
        return null;
    }
    return parsed;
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
        var parsed = core.parseConfig(allocator, bytes) catch return error.InvalidConfig;
        if (core.GitShimMode.fromString(parsed.value.git_shim) == null or
            !core.isValidZigOptimize(parsed.value.adapters.zig.warm_optimize) or
            std.mem.startsWith(u8, parsed.value.adapters.zig.warm_step, "-"))
        {
            parsed.deinit();
            return error.InvalidConfig;
        }
        return parsed;
    }
    const default_path = try Dir.path.join(allocator, &.{ host_root, ".metafs.json" });
    defer allocator.free(default_path);
    const bytes = Dir.cwd().readFileAlloc(io, default_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(bytes);
    var parsed = core.parseConfig(allocator, bytes) catch return error.InvalidConfig;
    if (core.GitShimMode.fromString(parsed.value.git_shim) == null or
        !core.isValidZigOptimize(parsed.value.adapters.zig.warm_optimize) or
        std.mem.startsWith(u8, parsed.value.adapters.zig.warm_step, "-"))
    {
        parsed.deinit();
        return error.InvalidConfig;
    }
    return parsed;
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

pub fn resolveAdaptersForRepo(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    default_adapters_json: []const u8,
    cfg: *const core.MetafsConfig,
) ![][]u8 {
    if (cfg.adapters.enabled) |enabled| {
        return adapter.resolveAdapters(allocator, io, host_root, enabled, null);
    }
    if (std.json.parseFromSlice([]const []const u8, allocator, default_adapters_json, .{ .allocate = .alloc_always })) |parsed_val| {
        var parsed = parsed_val;
        defer parsed.deinit();
        return adapter.resolveAdapters(allocator, io, host_root, parsed.value, null);
    } else |_| {}
    return adapter.resolveAdapters(allocator, io, host_root, null, null);
}

const EffectiveNodeState = struct {
    parsed_node_cfg: ?std.json.Parsed(NodeEffectiveConfig) = null,
    parsed_host_cfg: ?std.json.Parsed(core.MetafsConfig) = null,
    cfg: core.MetafsConfig = .{},
    enabled: [][]u8,
    bindings_frozen: ?core.FrozenBindings = null,

    fn deinit(self: *EffectiveNodeState, allocator: std.mem.Allocator) void {
        adapter.deinitAdapterIds(allocator, self.enabled);
        if (self.parsed_node_cfg) |*p| p.deinit();
        if (self.parsed_host_cfg) |*p| p.deinit();
    }
};

fn loadEffectiveNodeState(
    allocator: std.mem.Allocator,
    io: Io,
    repo: *const store.RepoRecord,
    ws: *const store.WorkspaceRecord,
) !EffectiveNodeState {
    var parsed_node = try decodeNodeEffectiveConfig(allocator, ws.metadata_json);
    errdefer if (parsed_node) |*p| p.deinit();

    if (parsed_node) |pn| {
        const eff_adapters = pn.value.adapters.?;
        const enabled = try adapter.resolveAdapters(allocator, io, repo.host_root_path, eff_adapters, null);
        return .{
            .parsed_node_cfg = parsed_node,
            .parsed_host_cfg = null,
            .cfg = .{
                .version = pn.value.schema_version,
                .git_shim = pn.value.git_shim,
                .adapters = .{
                    .enabled = eff_adapters,
                    .rust = pn.value.rust,
                    .zig = pn.value.zig,
                },
                .paths = .{
                    .seed_include = pn.value.seed_include,
                    .ephemeral_exclude = pn.value.ephemeral_exclude,
                },
                .build = pn.value.build,
                .bindings = pn.value.bindings_spec,
            },
            .enabled = enabled,
            .bindings_frozen = pn.value.bindings_frozen,
        };
    }

    var parsed_host = try loadMetafsConfig(allocator, io, repo.host_root_path, null);
    errdefer if (parsed_host) |*p| p.deinit();
    const cfg: core.MetafsConfig = if (parsed_host) |p| p.value else .{};
    const enabled = try resolveAdaptersForRepo(allocator, io, repo.host_root_path, repo.default_adapters_json, &cfg);
    return .{
        .parsed_node_cfg = null,
        .parsed_host_cfg = parsed_host,
        .cfg = cfg,
        .enabled = enabled,
    };
}

pub fn probeRustcVerboseVersion(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
) ?[]u8 {
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "rustc", "-vV" },
        .environ_map = environ_map,
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(4096),
    }) catch return null;
    defer {
        allocator.free(res.stdout);
        allocator.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) return null;
    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (trimmed.len == 0) return null;
    return allocator.dupe(u8, trimmed) catch null;
}

pub fn probeZigVersion(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
) ?[]u8 {
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "zig", "version" },
        .environ_map = environ_map,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return null;
    defer {
        allocator.free(res.stdout);
        allocator.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) return null;
    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (trimmed.len == 0) return null;
    return allocator.dupe(u8, trimmed) catch null;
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

fn isAdapterEnabled(enabled: []const []const u8, target: []const u8) bool {
    for (enabled) |id| {
        if (std.mem.eql(u8, id, target)) return true;
    }
    return false;
}

fn emitSlotTimeoutError(
    allocator: std.mem.Allocator,
    env: commands.ExecEnv,
    ctx: *commands.RepoCtx,
    t_cmd: []const u8,
    global_max: u32,
) core.ExitCode {
    var pooled_count: usize = 0;
    var used_pooled_jobs: u64 = 0;
    if (store.listActiveBuildSlots(allocator, ctx.resDb())) |rows| {
        defer store.freeRecords(store.BuildSlotLeaseRecord, allocator, rows);
        for (rows) |s| {
            if (s.lease_mode == .pooled and
                store.isLeaseRecordAlive(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms))
            {
                pooled_count += 1;
                used_pooled_jobs += s.jobs_granted;
            }
        }
    } else |_| {}

    const hint = "run 'metafs leases --json' to inspect active/hung holders, retry with '--jobs <N>' to share slots, or use '--no-slot' only for lightweight non-build commands";
    if (pooled_count > 0) {
        const msg = std.fmt.allocPrint(
            allocator,
            "timed out waiting for global build slot ({d}/{d} jobs held across {d} active pooled lease(s))",
            .{ used_pooled_jobs, global_max, pooled_count },
        ) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .slot_timeout, t_cmd, "SLOT_TIMEOUT", "timed out waiting for global build slot", true, hint);
        defer allocator.free(msg);
        return json_mod.emitError(env.stdout, env.stderr, env.json, .slot_timeout, t_cmd, "SLOT_TIMEOUT", msg, true, hint);
    }
    return json_mod.emitError(env.stdout, env.stderr, env.json, .slot_timeout, t_cmd, "SLOT_TIMEOUT", "timed out waiting for global build slot", true, hint);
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

fn finalizeBuildSlot(
    io: Io,
    stderr: *Io.Writer,
    db: *store.Db,
    locks_dir: []const u8,
    slot_id: i64,
    child_pgid: i64,
    forwarded_sig: ?c_int,
) bool {
    if (child_pgid > 0 and store.isProcessGroupAlive(child_pgid)) {
        // If the wrapper exited due to a forwarded SIGINT/SIGTERM, re-deliver
        // once to close the POSIX fork()-vs-kill(-pgid) window where a
        // grandchild spawned just as the group leader received the first signal.
        if (forwarded_sig) |sig| {
            if (sig == @intFromEnum(std.posix.SIG.INT)) {
                _ = std.c.kill(-@as(std.posix.pid_t, @intCast(child_pgid)), std.posix.SIG.INT);
            } else if (sig == @intFromEnum(std.posix.SIG.TERM)) {
                _ = std.c.kill(-@as(std.posix.pid_t, @intCast(child_pgid)), std.posix.SIG.TERM);
            }
        }
        // Bounded poll up to 500ms so exiting grandchildren settle before deciding retention.
        var waited_ms: u32 = 0;
        while (waited_ms < 500 and store.isProcessGroupAlive(child_pgid)) {
            io.sleep(Io.Duration.fromMilliseconds(25), .awake) catch break;
            waited_ms += 25;
        }
        if (store.isProcessGroupAlive(child_pgid)) {
            stderr.print("warning: child process group {d} still alive after wrapper exit; retaining build slot lease {d}\n", .{ child_pgid, slot_id }) catch {};
            return true;
        }
    }
    store.releaseBuildSlot(io, db, locks_dir, slot_id) catch |err| {
        stderr.print("warning: failed to release build slot lease {d} ({s}); retaining lease\n", .{ slot_id, @errorName(err) }) catch {};
        return true;
    };
    return false;
}

// ---------------------------------------------------------------------------
// Command: env (read-only)
// ---------------------------------------------------------------------------

pub fn cmdEnv(env: commands.ExecEnv, args: args_mod.EnvArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "env";
    var ctx = switch (commands.openRepoContextOrErr(env, t_cmd)) {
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
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "env requires a ready workspace", false, "");
    }

    var eff = loadEffectiveNodeState(a, env.io, &ctx.repo, &ws) catch |err| switch (err) {
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json", false, ""),
        error.UnknownAdapter => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter configured for repository", false, ""),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to read effective workspace config", false, ""),
    };
    defer eff.deinit(a);

    const cache_root = ensureCacheRoot(a, env.io, ctx.repo_store) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create .metafs/cache", false, "");
    };
    defer a.free(cache_root);

    const eph_dir = nodeEphemeralDir(a, ctx.repo_store, ws.node_id) catch return .general_error;
    defer a.free(eph_dir);

    const default_jobs = store.computeGlobalMaxJobs(store.probeHostResources(), eff.cfg.build.mem_per_job_mb);
    const eff_jobs: u32 = args.jobs orelse store.defaultPooledJobsCap(default_jobs, eff.cfg.build.max_jobs_per_ws);

    const actx: adapter.AdapterContext = .{
        .repo_root = ctx.repo.host_root_path,
        .work_dir = ws.work_path,
        .ephemeral_dir = eph_dir,
        .cache_root = cache_root,
        .build_jobs = eff_jobs,
        .config = &eff.cfg.adapters,
        .io = env.io,
        .environ_map = env.environ_map,
    };

    var plan = adapter.composeEnvPlan(a, env.io, &actx, eff.enabled, env.environ_map, .{
        .node_id = ws.node_id,
        .node_name = ws.name,
        .work_dir = ws.work_path,
        .base_commit = if (ws.base_commit_sha.len > 0) ws.base_commit_sha else null,
        .git_head = ws.public_base_sha,
        .ephemeral_dir = eph_dir,
        .build_jobs = eff_jobs,
    }) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "failed to compute adapter env plan", false, "");
    };
    defer plan.deinit(a);

    if (args.strict_cache and plan.missing_required_tools) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "CACHE_TOOL_MISSING", "required compiler cache tool is missing in PATH (--strict-cache)", false, "install ccache or sccache");
    }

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
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "workspace lacks index_path required for --git-shim=readonly", false, "");
        }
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
    combined_warnings.appendSlice(a, plan.warnings) catch return .general_error;
    for (shim_warnings.items) |sw| combined_warnings.append(a, sw) catch {};

    const out_entries: []const core.EnvEntry = if (eff.bindings_frozen) |*frozen| blk: {
        const rb = bindings_cli.refreshBindingsForRelocatedRepo(a, env.io, ctx.repo_store, ws.node_id, frozen) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "failed to refresh relocated workspace bindings", false, "");
        };
        rebound_opt = rb;
        const merged = bindings_cli.mergeBindingsEnv(a, base_entries, &rebound_opt.?.frozen) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "failed to merge workspace binding environment", false, "");
        };
        binding_env_opt = merged;
        combined_warnings.appendSlice(a, binding_env_opt.?.warnings) catch return .general_error;
        break :blk binding_env_opt.?.entries;
    } else base_entries;

    const eff_fmt: adapter.EnvFormat = if (env.json) .json else args.format;
    const formatted = adapter.formatEnv(a, out_entries, eff_fmt) catch {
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
            .adapters = eff.enabled,
            .build_jobs = eff_jobs,
            .missing_required_tools = plan.missing_required_tools,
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

const ExecOutcome = struct {
    exit_code: u8,
    term_signal: ?c_int = null,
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
    strict_cache: bool,
    slot_wait_timeout_s: u64,
    git_shim_override: ?core.GitShimMode,
    cmd: []const [:0]const u8,
    t_cmd: []const u8,
    dry_run_only: bool,
) RunExecCoreResult {
    const a = env.allocator;

    const lease_mode: store.LeaseMode = if (no_slot) .unpooled else .pooled;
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
        error.InvalidConfig => {
            return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json", false, "")) };
        },
        error.UnknownAdapter => {
            return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter configured for repository", false, "")) };
        },
        else => {
            return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to read effective workspace config", false, "")) };
        },
    };
    defer eff.deinit(a);

    const cache_root = ensureCacheRoot(a, env.io, ctx.repo_store) catch {
        return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create .metafs/cache", false, "")) };
    };
    defer a.free(cache_root);

    const eph_dir = nodeEphemeralDir(a, ctx.repo_store, ws.node_id) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
    defer a.free(eph_dir);

    if (strict_cache) {
        const probe_ctx: adapter.AdapterContext = .{
            .repo_root = ctx.repo.host_root_path,
            .work_dir = ws.work_path,
            .ephemeral_dir = eph_dir,
            .cache_root = cache_root,
            .build_jobs = 1,
            .config = &eff.cfg.adapters,
            .io = env.io,
            .environ_map = env.environ_map,
        };
        var probe_plan = adapter.composeEnvPlan(a, env.io, &probe_ctx, eff.enabled, env.environ_map, .{
            .node_id = ws.node_id,
            .node_name = ws.name,
            .work_dir = ws.work_path,
            .base_commit = if (ws.base_commit_sha.len > 0) ws.base_commit_sha else null,
            .git_head = ws.public_base_sha,
            .ephemeral_dir = eph_dir,
            .build_jobs = 1,
        }) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
        defer probe_plan.deinit(a);
        if (probe_plan.missing_required_tools) {
            return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "CACHE_TOOL_MISSING", "required compiler cache tool is missing in PATH (--strict-cache)", false, "install ccache or sccache")) };
        }
    }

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
    var acquired_opt: ?store.AcquiredSlot = null;
    var child_pgid: i64 = 0;
    // Normal completion clears `acquired_opt` via `finalizeBuildSlot` before returning
    // so `ExecOutcome.lease_retained` matches the exact release outcome. This `defer`
    // handles early error exits only.
    defer if (acquired_opt) |slot| {
        _ = finalizeBuildSlot(env.io, env.stderr, ctx.resDb(), ctx.res_locks_dir, slot.slot_id, child_pgid, null);
    };

    if (!dry_run_only) {
        const timeout_ms = std.math.mul(u64, slot_wait_timeout_s, 1000) catch std.math.maxInt(u64);
        const slot = store.acquireBuildSlot(a, env.io, ctx.resDb(), ctx.res_locks_dir, .{
            .owner_token = ws_token,
            .repo_db = &ctx.db,
            .repo_node_id = ws.node_id,
            .repo_locks_dir = ctx.locks_dir,
            .requested_jobs = jobs_opt,
            .mem_per_job_mb = eff.cfg.build.mem_per_job_mb,
            .max_jobs_per_ws = eff.cfg.build.max_jobs_per_ws,
            .timeout_ms = timeout_ms,
            .lease_mode = lease_mode,
            .validate_node_ready = true,
        }) catch |err| switch (err) {
            error.NodeNotReady => {
                return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "workspace is no longer ready", false, "")) };
            },
            error.NodeBusy => {
                return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "another operation is pending on this workspace", true, "retry or run `metafs sys doctor --repair`")) };
            },
            error.SlotTimeout => {
                return .{ .err_exit = @intFromEnum(emitSlotTimeoutError(a, env, ctx, t_cmd, host_max_jobs)) };
            },
            else => {
                return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "failed to acquire build slot lease", true, "run `metafs sys doctor --repair`")) };
            },
        };
        acquired_opt = slot;
        granted_jobs = slot.jobs_granted;
    }

    const built_argv = buildExecArgv(a, cmd, granted_jobs) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
    defer {
        a.free(built_argv.argv);
        if (built_argv.injected_flag) |f| a.free(f);
    }
    const cmd_preview = joinCommandPreview(a, built_argv.argv) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
    defer a.free(cmd_preview);

    const actx: adapter.AdapterContext = .{
        .repo_root = ctx.repo.host_root_path,
        .work_dir = ws.work_path,
        .ephemeral_dir = eph_dir,
        .cache_root = cache_root,
        .build_jobs = granted_jobs,
        .config = &eff.cfg.adapters,
        .io = env.io,
        .environ_map = env.environ_map,
    };
    var plan = adapter.composeEnvPlan(a, env.io, &actx, eff.enabled, env.environ_map, .{
        .node_id = ws.node_id,
        .node_name = ws.name,
        .work_dir = ws.work_path,
        .base_commit = if (ws.base_commit_sha.len > 0) ws.base_commit_sha else null,
        .git_head = ws.public_base_sha,
        .ephemeral_dir = eph_dir,
        .build_jobs = granted_jobs,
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
    const exec_env_entries: []const core.EnvEntry = if (!dry_run_only and !builtin.is_test and isAdapterEnabled(eff.enabled, "zig")) blk: {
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
    exec_warnings.appendSlice(a, plan.warnings) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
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
    if (acquired_opt) |slot| {
        var slot_id_buf: [32]u8 = undefined;
        const slot_id_str = std.fmt.bufPrint(&slot_id_buf, "{d}", .{slot.slot_id}) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
        child_env.put("METAFS_LEASE_MODE", lease_mode.dbName()) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
        child_env.put("METAFS_LEASE_ID", slot_id_str) catch return .{ .err_exit = @intFromEnum(core.ExitCode.general_error) };
    }

    var bind_ctx: SlotBindCtx = undefined;
    var bind_cb: ?BindChildFn = null;
    if (acquired_opt) |slot| {
        bind_ctx = .{
            .io = env.io,
            .db = ctx.resDb(),
            .locks_dir = ctx.res_locks_dir,
            .slot_id = slot.slot_id,
            .out_child_pgid = &child_pgid,
        };
        bind_cb = bindSlotCb;
    }

    var diag_errno: c_int = 0;
    const res = spawnWithLaunchBarrier(a, env.io, .{
        .argv = built_argv.argv,
        .cwd = ws.work_path,
        .env_map = &child_env,
        .install_signals = !builtin.is_test,
        .bind_ctx = if (bind_cb != null) &bind_ctx else null,
        .bind_cb = bind_cb,
        .diag_errno = &diag_errno,
    }) catch |err| {
        const msg = if (diag_errno != 0)
            std.fmt.allocPrint(a, "failed to spawn '{s}': {s} (errno={d})", .{ built_argv.argv[0], @errorName(err), diag_errno }) catch "failed to spawn child command"
        else
            std.fmt.allocPrint(a, "failed to spawn '{s}': {s}", .{ built_argv.argv[0], @errorName(err) }) catch "failed to spawn child command";
        defer if (!std.mem.eql(u8, msg, "failed to spawn child command")) a.free(msg);
        return .{ .err_exit = @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", msg, false, "check that command exists in PATH")) };
    };
    child_pgid = res.child_pgid;
    var lease_retained = false;
    if (acquired_opt) |slot| {
        acquired_opt = null;
        lease_retained = finalizeBuildSlot(env.io, env.stderr, ctx.resDb(), ctx.res_locks_dir, slot.slot_id, child_pgid, res.term_signal);
    }
    return .{ .ok = .{
        .exit_code = res.exit_code,
        .term_signal = res.term_signal,
        .lease_retained = lease_retained,
    } };
}

pub fn cmdExec(env: commands.ExecEnv, args: args_mod.ExecArgs) u8 {
    const a = env.allocator;
    const t_cmd = "exec";
    var ctx = switch (commands.openRepoContextOrErr(env, t_cmd)) {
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
        return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "exec requires a ready workspace", false, ""));
    }

    const out = switch (runExecCore(
        env,
        &ctx,
        &ws,
        args.jobs,
        args.no_slot,
        args.strict_cache,
        args.slot_wait_timeout_s,
        args.git_shim,
        args.cmd,
        t_cmd,
        env.dry_run,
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
    var ctx = switch (commands.openRepoContextOrErr(env, t_cmd)) {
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
        return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "try requires a ready workspace", false, ""));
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
        args.strict_cache,
        args.slot_wait_timeout_s,
        args.git_shim,
        args.cmd,
        t_cmd,
        false,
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

    const LeaseJson = struct {
        slot_id: i64,
        owner_token: ?[]const u8,
        workspace_name: ?[]const u8,
        holder_pid: i64,
        holder_pgid: i64,
        jobs_granted: u32,
        lease_mode: []const u8,
        acquired_at_ms: i64,
        alive_status: []const u8,
    };

    const force_local = std.mem.eql(u8, env.environ_map.get("METAFS_HOST_RESOURCES") orelse "", "local");
    const global_max_jobs = store.computeGlobalMaxJobs(store.probeHostResources(), (core.BuildConfig{}).mem_per_job_mb);

    var local_db_opt: ?store.Db = null;
    defer if (local_db_opt) |*ldb| ldb.close();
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
                    defer a.free(lp);
                    if (a.dupeZ(u8, lp) catch null) |lpz| {
                        defer a.free(lpz);
                        if (store.Db.openFileReadOnly(lpz) catch null) |ldb_val| {
                            var ldb = ldb_val;
                            if (store.getPrimaryRepo(a, &ldb) catch null) |r_val| {
                                var r = r_val;
                                local_repo_id_opt = a.dupe(u8, r.repo_id) catch null;
                                r.deinit(a);
                                local_db_opt = ldb;
                            } else {
                                ldb.close();
                            }
                        }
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
                    host_db_opt = store.Db.openFileReadOnly(db_path) catch null;
                    if (host_db_opt == null) {
                        host_db_opt = store.Db.openFileReadOnlyImmutable(a, db_plain) catch {
                            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_OPEN_FAILED", "failed to open METAFS_HOME/resources.db read-only", false, "");
                        };
                        immutable_warning = true;
                    }
                } else {
                    a.free(db_plain);
                }
            }
        }
    }

    const query_db_opt: ?*store.Db = if (host_db_opt != null)
        &host_db_opt.?
    else if (local_db_opt != null)
        &local_db_opt.?
    else
        null;

    const imm_warn_msg = "host resource ledger opened immutable read-only (sandbox/read-only METAFS_HOME); uncheckpointed WAL entries may not be visible";

    if (query_db_opt == null) {
        if (env.json) {
            return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
                .global_max_jobs = global_max_jobs,
                .used_pooled_jobs = @as(u64, 0),
                .leases = &[_]LeaseJson{},
            }, &.{});
        }
        env.stdout.writeAll("(no active or zombie leases)\n") catch return .general_error;
        return .ok;
    }

    const rows = store.listActiveBuildSlotsReadOnly(a, query_db_opt.?) catch blk: {
        if (host_db_opt != null and !immutable_warning and host_db_plain != null) {
            host_db_opt.?.close();
            host_db_opt = null;
            host_db_opt = store.Db.openFileReadOnlyImmutable(a, host_db_plain.?) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list build slot leases", false, "");
            };
            immutable_warning = true;
            break :blk store.listActiveBuildSlotsReadOnly(a, &host_db_opt.?) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list build slot leases", false, "");
            };
        }
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list build slot leases", false, "");
    };
    defer store.freeRecords(store.BuildSlotLeaseRecord, a, rows);

    const warn_slice: []const []const u8 = if (immutable_warning) &.{imm_warn_msg} else &.{};

    var items: std.ArrayList(LeaseJson) = .empty;
    defer items.deinit(a);
    var used_pooled_jobs: u64 = 0;

    for (rows) |s| {
        const status = store.classifyLeaseLiveness(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms);
        if (s.lease_mode == .pooled) used_pooled_jobs += s.jobs_granted;
        const local_ws_name: ?[]const u8 = if (s.owner_token) |tok| local_token_to_name.get(tok) else null;
        items.append(a, .{
            .slot_id = s.slot_id,
            .owner_token = s.owner_token,
            .workspace_name = local_ws_name,
            .holder_pid = s.holder_pid,
            .holder_pgid = s.holder_pgid,
            .jobs_granted = s.jobs_granted,
            .lease_mode = s.lease_mode.dbName(),
            .acquired_at_ms = s.acquired_at_ms,
            .alive_status = status.asString(),
        }) catch return .general_error;
    }

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .global_max_jobs = global_max_jobs,
            .used_pooled_jobs = used_pooled_jobs,
            .leases = items.items,
        }, warn_slice);
    }
    if (immutable_warning) {
        env.stderr.print("warning: {s}\n", .{imm_warn_msg}) catch return .general_error;
    }
    if (items.items.len == 0) {
        env.stdout.writeAll("(no active or zombie leases)\n") catch return .general_error;
        return .ok;
    }
    env.stdout.print("global_max_jobs={d} used_pooled_jobs={d}\n", .{ global_max_jobs, used_pooled_jobs }) catch return .general_error;
    env.stdout.writeAll("SLOT\tOWNER\tWORKSPACE\tPID\tPGID\tJOBS\tMODE\tSTATUS\tACQUIRED_MS\n") catch return .general_error;
    for (items.items) |it| {
        env.stdout.print("{d}\t{s}\t{s}\t{d}\t{d}\t{d}\t{s}\t{s}\t{d}\n", .{
            it.slot_id, it.owner_token orelse "-", it.workspace_name orelse "external", it.holder_pid, it.holder_pgid, it.jobs_granted, it.lease_mode, it.alive_status, it.acquired_at_ms,
        }) catch return .general_error;
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: sys warm
// ---------------------------------------------------------------------------

fn scrubGitEnvAndSetCeiling(env_map: *std.process.Environ.Map, ceiling_dir: ?[]const u8) !void {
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

fn verifyWarmReadyAndNoActiveLeases(
    a: std.mem.Allocator,
    env: commands.ExecEnv,
    ctx: *commands.RepoCtx,
    ws: *store.WorkspaceRecord,
    t_cmd: []const u8,
) ?core.ExitCode {
    var nlock = store.NodeLock.acquire(env.io, ctx.locks_dir, ws.node_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to lock workspace", true, "retry");
    };
    defer nlock.release();

    const reloaded = (store.getWorkspaceById(a, &ctx.db, ws.node_id) catch return .general_error) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "TARGET_NOT_FOUND", "workspace removed concurrently", false, "");
    };
    ws.deinit(a);
    ws.* = reloaded;
    commands.hydrateWs(a, ctx.repo_store, ws);
    if (ws.state != .ready) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "sys warm requires a ready workspace", false, "");
    }
    if (store.hasRecoverableOpForNode(&ctx.db, ws.node_id) catch false) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "workspace has a pending or needs_doctor op", true, "run `metafs sys doctor --repair`");
    }

    const rtok: []const u8 = ws.host_alloc_token orelse ws.node_id;
    var slock = store.BuildSlotsLock.acquire(env.io, ctx.res_locks_dir) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire build_slots lock", true, "retry");
    };
    defer slock.release();
    const rdb = ctx.resDb();
    rdb.beginImmediate() catch return .general_error;
    var tx_done = false;
    defer if (!tx_done) rdb.rollback();
    _ = store.reclaimDeadBuildSlots(a, rdb) catch {};
    if (store.hasActiveBuildLeases(rdb, rtok) catch false) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before warming cache");
    }
    rdb.commit() catch return .general_error;
    tx_done = true;
    return null;
}

const WarmSlotGuard = struct {
    slot_id: i64,
    jobs_granted: u32,
    child_pgid: i64 = 0,
    retain_lease: bool = false,
    released: bool = false,

    const AcquireResult = union(enum) {
        ok: WarmSlotGuard,
        exit_code: core.ExitCode,
    };

    fn acquire(
        a: std.mem.Allocator,
        env: commands.ExecEnv,
        ctx: *commands.RepoCtx,
        ws: *const store.WorkspaceRecord,
        eff: *const EffectiveNodeState,
        args: args_mod.WarmArgs,
        t_cmd: []const u8,
        warm_global_max: u32,
        lease_mode: store.LeaseMode,
    ) AcquireResult {
        const warm_owner_tok: []const u8 = ws.host_alloc_token orelse ws.node_id;
        const slot = store.acquireBuildSlot(a, env.io, ctx.resDb(), ctx.res_locks_dir, .{
            .owner_token = warm_owner_tok,
            .repo_db = &ctx.db,
            .repo_node_id = ws.node_id,
            .repo_locks_dir = ctx.locks_dir,
            .requested_jobs = args.jobs,
            .mem_per_job_mb = eff.cfg.build.mem_per_job_mb,
            .max_jobs_per_ws = eff.cfg.build.max_jobs_per_ws,
            .timeout_ms = 300_000,
            .lease_mode = lease_mode,
            .validate_node_ready = true,
        }) catch |err| switch (err) {
            error.NodeNotReady => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "workspace is no longer ready", false, "") },
            error.NodeBusy => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "another op is pending on this workspace", true, "retry") },
            error.SlotTimeout => return .{ .exit_code = emitSlotTimeoutError(a, env, ctx, t_cmd, warm_global_max) },
            else => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "failed to acquire build slot lease", true, "run `metafs sys doctor --repair`") },
        };
        return .{ .ok = .{
            .slot_id = slot.slot_id,
            .jobs_granted = slot.jobs_granted,
        } };
    }

    fn finalize(self: *WarmSlotGuard, env: commands.ExecEnv, ctx: *commands.RepoCtx) void {
        if (self.released) return;
        self.released = true;
        if (self.child_pgid > 0 and store.isProcessGroupAlive(self.child_pgid)) {
            env.io.sleep(Io.Duration.fromMilliseconds(50), .awake) catch {};
            if (store.isProcessGroupAlive(self.child_pgid)) {
                env.stderr.print("warning: child process group {d} still alive after warm exit; retaining build slot lease {d}\n", .{ self.child_pgid, self.slot_id }) catch {};
                self.retain_lease = true;
            }
        }
        if (!self.retain_lease) {
            store.releaseBuildSlot(env.io, ctx.resDb(), ctx.res_locks_dir, self.slot_id) catch {};
        }
    }
};

const WarmStaging = struct {
    canon_warm_root: []u8,
    op_id: []u8,
    tmp_name: []u8,
    tmp_dir: []u8,
    build_work: []u8,
    op_begun: bool = false,
    op_done: bool = false,
    promoted: bool = false,

    const InitResult = union(enum) {
        ok: WarmStaging,
        exit_code: core.ExitCode,
    };

    fn initAndCheckoutB0(
        a: std.mem.Allocator,
        env: commands.ExecEnv,
        ctx: *commands.RepoCtx,
        ws_node_id: []const u8,
        bucket_name: []const u8,
        base_sha: [40]u8,
        t_cmd: []const u8,
    ) InitResult {
        const warm_root = Dir.path.join(a, &.{ ctx.repo_store, "warm", bucket_name }) catch return .{ .exit_code = .general_error };
        defer a.free(warm_root);
        Dir.cwd().createDirPath(env.io, warm_root) catch return .{ .exit_code = .general_error };
        const canon_warm_root = commands.realPathOwned(a, env.io, warm_root) catch return .{ .exit_code = .general_error };
        var ok = false;
        defer if (!ok) a.free(canon_warm_root);

        const op_id = store.generateId(a, "op", env.io) catch return .{ .exit_code = .general_error };
        defer if (!ok) a.free(op_id);
        const op_begun = if (store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, ws_node_id, .warm, .build_warm, "{}", commands.currentPid(), commands.nowMs(env.io))) |_| true else |_| false;
        defer if (!ok and op_begun) store.finishOp(&ctx.db, op_id, .aborted, "warm failed", commands.nowMs(env.io)) catch {};

        const tmp_name = std.fmt.allocPrint(a, ".tmp-{s}", .{op_id}) catch return .{ .exit_code = .general_error };
        defer if (!ok) a.free(tmp_name);
        const tmp_dir = Dir.path.join(a, &.{ canon_warm_root, tmp_name }) catch return .{ .exit_code = .general_error };
        defer if (!ok) a.free(tmp_dir);
        const build_work = Dir.path.join(a, &.{ tmp_dir, "build_work" }) catch return .{ .exit_code = .general_error };
        defer if (!ok) a.free(build_work);
        const warm_index = Dir.path.join(a, &.{ tmp_dir, "warm.index" }) catch return .{ .exit_code = .general_error };
        defer a.free(warm_index);

        var tmp_created = false;
        defer if (!ok and tmp_created) {
            cow.removeSubtree(canon_warm_root, tmp_name) catch {};
        };

        Dir.cwd().createDirPath(env.io, tmp_dir) catch return .{ .exit_code = .general_error };
        tmp_created = true;
        Dir.cwd().createDirPath(env.io, build_work) catch return .{ .exit_code = .general_error };

        const warm_git_env: git.GitEnv = .{
            .git_dir = ctx.repo.git_dir_path,
            .work_tree = build_work,
            .index_file = warm_index,
            .check_stat_minimal = false,
            .base_environ = env.environ_map,
            .ephemeral_excludes = &.{},
        };
        git.checkoutCommitToWorkTree(a, env.io, warm_git_env, &base_sha) catch {
            return .{ .exit_code = json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, op_id, false, "GIT_FAILED", "failed to materialize immutable B0 commit for warm build", false, "", &.{}) };
        };
        Dir.cwd().deleteFile(env.io, warm_index) catch {};

        ok = true;
        return .{ .ok = .{
            .canon_warm_root = canon_warm_root,
            .op_id = op_id,
            .tmp_name = tmp_name,
            .tmp_dir = tmp_dir,
            .build_work = build_work,
            .op_begun = op_begun,
        } };
    }

    fn promoteAtomic(
        self: *WarmStaging,
        a: std.mem.Allocator,
        env: commands.ExecEnv,
        ctx: *commands.RepoCtx,
        warm_key: []const u8,
        manifest_json: []const u8,
    ) ![]u8 {
        const manifest_path = try Dir.path.join(a, &.{ self.tmp_dir, "manifest.json" });
        defer a.free(manifest_path);
        try Dir.cwd().writeFile(env.io, .{ .sub_path = manifest_path, .data = manifest_json });

        const final_dir = try Dir.path.join(a, &.{ self.canon_warm_root, warm_key });
        errdefer a.free(final_dir);

        const old_name = try std.fmt.allocPrint(a, ".old-{s}", .{self.op_id});
        defer a.free(old_name);
        const old_dir = try Dir.path.join(a, &.{ self.canon_warm_root, old_name });
        defer a.free(old_dir);

        const had_existing = (Dir.cwd().statFile(env.io, final_dir, .{ .follow_symlinks = false }) catch null) != null;
        if (had_existing) {
            try Dir.renameAbsolute(final_dir, old_dir, env.io);
        }
        Dir.renameAbsolute(self.tmp_dir, final_dir, env.io) catch |err| {
            if (had_existing) Dir.renameAbsolute(old_dir, final_dir, env.io) catch {};
            return err;
        };
        self.promoted = true;
        if (had_existing) cow.removeSubtree(self.canon_warm_root, old_name) catch {};

        if (self.op_begun) {
            store.finishOp(&ctx.db, self.op_id, .committed, null, commands.nowMs(env.io)) catch {};
        }
        self.op_done = true;
        return final_dir;
    }

    fn deinit(
        self: *WarmStaging,
        a: std.mem.Allocator,
        env: commands.ExecEnv,
        ctx: *commands.RepoCtx,
        slot_guard: *WarmSlotGuard,
    ) void {
        slot_guard.finalize(env, ctx);
        if (self.op_begun and !self.op_done) {
            store.finishOp(&ctx.db, self.op_id, .aborted, "warm failed", commands.nowMs(env.io)) catch {};
        }
        if (!self.promoted and !slot_guard.retain_lease) {
            cow.removeSubtree(self.canon_warm_root, self.tmp_name) catch {};
        }
        a.free(self.canon_warm_root);
        a.free(self.op_id);
        a.free(self.tmp_name);
        a.free(self.tmp_dir);
        a.free(self.build_work);
    }
};

pub fn cmdWarm(env: commands.ExecEnv, args: args_mod.WarmArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys warm";
    var ctx = switch (commands.openRepoContextOrErr(env, t_cmd)) {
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
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "sys warm requires a ready workspace", false, "");
    }

    var eff = loadEffectiveNodeState(a, env.io, &ctx.repo, &ws) catch |err| switch (err) {
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json", false, ""),
        error.UnknownAdapter => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter configured", false, ""),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to read effective workspace config", false, ""),
    };
    defer eff.deinit(a);

    const has_rust_flags = (args.profile != null or args.features_csv != null or args.offline);
    const has_zig_flags = (args.optimize != null or args.step != null);
    const rust_enabled = isAdapterEnabled(eff.enabled, "rust");
    const zig_enabled = isAdapterEnabled(eff.enabled, "zig");

    const WarmAdapter = enum { rust, zig };
    const selected: WarmAdapter = if (args.adapter) |ad| blk: {
        if (std.mem.eql(u8, ad, "rust")) {
            if (!rust_enabled) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNSUPPORTED_ADAPTER", "rust adapter is not enabled for this workspace", false, "enable rust in .metafs.json or pass --adapter zig");
            }
            break :blk .rust;
        }
        if (!zig_enabled) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNSUPPORTED_ADAPTER", "zig adapter is not enabled for this workspace", false, "enable zig in .metafs.json or pass --adapter rust");
        }
        break :blk .zig;
    } else if (rust_enabled and !zig_enabled) blk: {
        if (has_zig_flags) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_ARGUMENT", "zig-only flag passed for rust workspace", false, "use --profile, --features, --offline, and --target");
        }
        break :blk .rust;
    } else if (zig_enabled and !rust_enabled) blk: {
        if (has_rust_flags) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_ARGUMENT", "rust-only flag passed for zig workspace", false, "use --optimize, --step, and --target");
        }
        break :blk .zig;
    } else if (rust_enabled and zig_enabled) blk: {
        if (has_rust_flags) break :blk .rust;
        if (has_zig_flags) break :blk .zig;
        if (eff.cfg.adapters.rust.warm_target_cow and !eff.cfg.adapters.zig.warm_cache_cow) break :blk .rust;
        if (eff.cfg.adapters.zig.warm_cache_cow and !eff.cfg.adapters.rust.warm_target_cow) break :blk .zig;
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_ARGUMENT", "both rust and zig adapters are enabled; pass --adapter rust or --adapter zig", false, "pass --adapter rust or --adapter zig explicitly");
    } else {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNSUPPORTED_ADAPTER", "sys warm requires an enabled rust or zig adapter", false, "enable rust or zig in .metafs.json");
    };

    var warm_eph = commands.loadNodeEphemeralExcludes(a, &ctx.db, ws.node_id) catch return .general_error;
    defer warm_eph.deinit(a);

    const base_sha = git.parseShaHex(ws.base_commit_sha) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_BASE", "workspace lacks valid base_commit_sha", false, "");
    };
    const b0_tree_sha = git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, base_sha, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to resolve B0 tree SHA", false, "");
    };
    if (ws.index_path.len == 0) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "workspace lacks index_path", false, "");
    }
    const g_env = commands.makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, warm_eph.patterns);
    const clean_pre = git.isWorkTreeCleanAgainst(a, env.io, g_env, &b0_tree_sha) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to verify cleanliness against B0", false, "");
    };
    if (!clean_pre) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "DIRTY_WORKTREE", "workspace tracked tree differs from B0; sys warm requires a clean baseline workspace", false, "create a clean workspace or restore to base first");
    }

    if (selected == .zig) {
        return cmdWarmZig(env, args, t_cmd, &ctx, &ws, &eff, base_sha, b0_tree_sha);
    }

    const eff_profile: []const u8 = args.profile orelse eff.cfg.adapters.rust.warm_profile;
    const eff_target: ?[]const u8 = args.target_triple orelse eff.cfg.adapters.rust.warm_target;
    const eff_features: []const u8 = args.features_csv orelse eff.cfg.adapters.rust.warm_features;

    const cargo_lock_spec = std.fmt.allocPrint(a, "{s}:Cargo.lock", .{b0_tree_sha[0..]}) catch return .general_error;
    defer a.free(cargo_lock_spec);
    var cargo_lock_bytes: ?[]u8 = blk: {
        var cat_res = git.runBareGit(a, env.io, ctx.repo.git_dir_path, &.{ "cat-file", "-p", cargo_lock_spec }, true, env.environ_map) catch break :blk null;
        defer cat_res.deinit(a);
        if (cat_res.exit_code != 0) break :blk null;
        break :blk a.dupe(u8, cat_res.stdout) catch null;
    };
    defer if (cargo_lock_bytes) |b| a.free(b);

    const rustc_vv_owned = probeRustcVerboseVersion(a, env.io, env.environ_map);
    defer if (rustc_vv_owned) |v| a.free(v);
    const rustc_vv: []const u8 = rustc_vv_owned orelse "unknown";

    const effective_rustflags = adapter.extractEffectiveRustflags(a, env.environ_map) catch return .general_error;
    defer a.free(effective_rustflags);

    var warm_key = adapter.computeRustWarmKeyV2(.{
        .b0_tree_sha = &b0_tree_sha,
        .cargo_lock_bytes = cargo_lock_bytes,
        .rustc_vv = rustc_vv,
        .profile = eff_profile,
        .target_triple = eff_target,
        .features = eff_features,
        .effective_rustflags = effective_rustflags,
    });

    const preview_final_dir = Dir.path.join(a, &.{ ctx.repo_store, "warm", "rust-warm-target", &warm_key }) catch return .general_error;
    defer a.free(preview_final_dir);

    const cargo_argv = buildWarmCargoArgv(a, eff_profile, eff_target, eff_features, args.offline, env.environ_map) catch return .general_error;
    defer a.free(cargo_argv);

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    effects.addFacet(a, .ephemeral) catch {};
    effects.addRuntimePath(a, preview_final_dir) catch {};

    const ws_token: []const u8 = ws.host_alloc_token orelse ws.node_id;
    if (env.dry_run) {
        if (store.hasActiveBuildLeases(ctx.resDb(), ws_token) catch false) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before warming cache");
        }
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                .adapter = "rust",
                .node_id = ws.node_id,
                .warm_key = &warm_key,
                .b0_tree_sha = &b0_tree_sha,
                .cache_dir = preview_final_dir,
                .profile = eff_profile,
                .target_triple = eff_target,
                .features = eff_features,
                .provenance = warm_provenance,
                .rustc_vv = @as(?[]const u8, null),
                .effective_rustflags = @as(?[]const u8, null),
                .cargo_argv = cargo_argv,
            }, effects.build(), &.{});
        }
        env.stdout.print("dry-run sys warm {s} -> {s}\n", .{ ws.name, preview_final_dir }) catch return .general_error;
        return .ok;
    }

    if (verifyWarmReadyAndNoActiveLeases(a, env, &ctx, &ws, t_cmd)) |code| return code;

    const warm_global_max = store.computeGlobalMaxJobs(store.probeHostResources(), eff.cfg.build.mem_per_job_mb);
    const lease_mode: store.LeaseMode = if (args.no_slot) .unpooled else .pooled;
    var slot_guard = switch (WarmSlotGuard.acquire(a, env, &ctx, &ws, &eff, args, t_cmd, warm_global_max, lease_mode)) {
        .ok => |g| g,
        .exit_code => |code| return code,
    };
    defer slot_guard.finalize(env, &ctx);

    var staging = switch (WarmStaging.initAndCheckoutB0(a, env, &ctx, ws.node_id, "rust-warm-target", base_sha, t_cmd)) {
        .ok => |s| s,
        .exit_code => |code| return code,
    };
    defer staging.deinit(a, env, &ctx, &slot_guard);

    const fresh_target = Dir.path.join(a, &.{ staging.tmp_dir, "fresh_target" }) catch return .general_error;
    defer a.free(fresh_target);
    Dir.cwd().createDirPath(env.io, fresh_target) catch return .general_error;

    const locked_lock_path = Dir.path.join(a, &.{ staging.build_work, "Cargo.lock" }) catch return .general_error;
    defer a.free(locked_lock_path);
    const locked_lock_bytes: ?[]u8 = Dir.cwd().readFileAlloc(env.io, locked_lock_path, a, .limited(16 * 1024 * 1024)) catch null;
    if (cargo_lock_bytes) |b| a.free(b);
    cargo_lock_bytes = locked_lock_bytes;
    warm_key = adapter.computeRustWarmKeyV2(.{
        .b0_tree_sha = &b0_tree_sha,
        .cargo_lock_bytes = cargo_lock_bytes,
        .rustc_vv = rustc_vv,
        .profile = eff_profile,
        .target_triple = eff_target,
        .features = eff_features,
        .effective_rustflags = effective_rustflags,
    });

    const tmp_target = Dir.path.join(a, &.{ staging.tmp_dir, "target" }) catch return .general_error;
    defer a.free(tmp_target);

    var warm_env = env.environ_map.clone(a) catch return .general_error;
    defer warm_env.deinit();
    scrubGitEnvAndSetCeiling(&warm_env, staging.tmp_dir) catch return .general_error;
    const jobs_str = std.fmt.allocPrint(a, "{d}", .{@max(@as(u32, 1), slot_guard.jobs_granted)}) catch return .general_error;
    defer a.free(jobs_str);
    warm_env.put("CARGO_INCREMENTAL", "0") catch return .general_error;
    warm_env.put("CARGO_TARGET_DIR", fresh_target) catch return .general_error;
    warm_env.put("CARGO_BUILD_JOBS", jobs_str) catch return .general_error;
    _ = warm_env.swapRemove("RUSTC_WRAPPER");

    var bind_ctx: SlotBindCtx = .{
        .io = env.io,
        .db = ctx.resDb(),
        .locks_dir = ctx.res_locks_dir,
        .slot_id = slot_guard.slot_id,
        .out_child_pgid = &slot_guard.child_pgid,
    };
    const build_res = spawnWithLaunchBarrier(a, env.io, .{
        .argv = cargo_argv,
        .cwd = staging.build_work,
        .env_map = &warm_env,
        .install_signals = !builtin.is_test,
        .bind_ctx = &bind_ctx,
        .bind_cb = bindSlotCb,
    }) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "warm cargo build failed to launch", false, "ensure cargo is installed", &.{});
    };
    slot_guard.child_pgid = build_res.child_pgid;
    if (build_res.exit_code != 0) {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "clean-B0 cargo build failed", false, "fix build errors or pass --offline", &.{});
    }

    Dir.renameAbsolute(fresh_target, tmp_target, env.io) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "failed to stage warm cargo target directory", false, "", &.{});
    };
    cow.removeSubtree(staging.tmp_dir, "build_work") catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "failed to remove temporary warm build_work directory", false, "", &.{});
    };
    commands.stripIncrementalDirsUnderAbsPath(a, env.io, staging.tmp_dir, "target");

    const now = commands.nowMs(env.io);
    const manifest: WarmManifest = .{
        .schema_version = 2,
        .provenance = warm_provenance,
        .warm_key = &warm_key,
        .b0_tree_sha = &b0_tree_sha,
        .rustc_vv = rustc_vv,
        .profile = eff_profile,
        .target_triple = eff_target,
        .features = eff_features,
        .effective_rustflags = effective_rustflags,
        .created_at_ms = now,
    };
    const manifest_json = std.json.Stringify.valueAlloc(a, manifest, .{}) catch return .general_error;
    defer a.free(manifest_json);

    const final_dir = staging.promoteAtomic(a, env, &ctx, &warm_key, manifest_json) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "failed to promote warm cargo cache atomically", false, "", &.{});
    };
    defer a.free(final_dir);

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, staging.op_id, false, .{
            .adapter = "rust",
            .node_id = ws.node_id,
            .warm_key = &warm_key,
            .b0_tree_sha = &b0_tree_sha,
            .cache_dir = final_dir,
            .profile = eff_profile,
            .target_triple = eff_target,
            .features = eff_features,
            .provenance = warm_provenance,
            .rustc_vv = rustc_vv,
            .effective_rustflags = effective_rustflags,
            .cargo_argv = cargo_argv,
        }, effects.build(), &.{});
    }
    env.stdout.print("warmed {s} -> {s} [key={s}]\n", .{ ws.name, final_dir, warm_key[0..12] }) catch return .general_error;
    return .ok;
}

/// Contract (Zig 0.16.0 `std/Build/Cache.zig:84-103,700-825`):
/// `Cache.findPrefixResolved` skips prefix 0 (`cwd`), so post-discovered files under
/// `build_work` are recorded as `0 <abs_build_work>/<rel>`. Because `Cache.Manifest.hit()`
/// hashes each entry's `bin_digest` sequentially and ignores `file_path`, rewriting those
/// entries to `0 <rel>` before deleting `build_work` enables cross-workspace reuse and
/// binds validation to each workspace's own files. Never deduplicate or reorder lines, and
/// only touch manifest format version `"0"` so future Zig format changes degrade safely.
fn relativizeZigCacheManifests(
    allocator: std.mem.Allocator,
    io: Io,
    zig_cache_dir: []const u8,
    build_work_dir: []const u8,
) !void {
    const canon_build_work = try commands.realPathOwned(allocator, io, build_work_dir);
    defer allocator.free(canon_build_work);
    const trimmed_root = std.mem.trimEnd(u8, canon_build_work, "/");
    if (trimmed_root.len == 0) return;

    const prefix_slash = try std.fmt.allocPrint(allocator, "{s}/", .{trimmed_root});
    defer allocator.free(prefix_slash);

    const h_dir = try Dir.path.join(allocator, &.{ zig_cache_dir, "h" });
    defer allocator.free(h_dir);

    var h_handle = Dir.cwd().openDir(io, h_dir, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer h_handle.close(io);

    var it = h_handle.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".txt")) continue;

        const bytes = try h_handle.readFileAlloc(io, entry.name, allocator, .limited(64 * 1024 * 1024));
        defer allocator.free(bytes);

        var lines = std.mem.splitScalar(u8, bytes, '\n');
        const first_raw = lines.next() orelse continue;
        const first = std.mem.trimEnd(u8, first_raw, "\r");
        if (!std.mem.eql(u8, first, "0")) continue;

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try out.appendSlice(allocator, "0\n");

        var changed = false;
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) {
                if (lines.index == null) break;
                try out.append(allocator, '\n');
                continue;
            }
            var tok = std.mem.tokenizeScalar(u8, line, ' ');
            const size_s = tok.next();
            const inode_s = tok.next();
            const mtime_s = tok.next();
            const digest_s = tok.next();
            const prefix_s = tok.next();
            const file_path = tok.rest();
            if (size_s != null and inode_s != null and mtime_s != null and
                digest_s != null and digest_s.?.len == 32 and
                prefix_s != null and std.mem.eql(u8, prefix_s.?, "0") and
                std.mem.startsWith(u8, file_path, prefix_slash))
            {
                const rel = file_path[prefix_slash.len..];
                if (rel.len > 0 and rel[0] != '/') {
                    const rewritten = try std.fmt.allocPrint(allocator, "{s} {s} {s} {s} 0 {s}\n", .{
                        size_s.?, inode_s.?, mtime_s.?, digest_s.?, rel,
                    });
                    defer allocator.free(rewritten);
                    try out.appendSlice(allocator, rewritten);
                    changed = true;
                    continue;
                }
            }
            try out.appendSlice(allocator, line);
            try out.append(allocator, '\n');
        }

        if (changed) {
            try h_handle.writeFile(io, .{ .sub_path = entry.name, .data = out.items });
        }
    }
}

fn cmdWarmZig(
    env: commands.ExecEnv,
    args: args_mod.WarmArgs,
    t_cmd: []const u8,
    ctx: *commands.RepoCtx,
    ws: *store.WorkspaceRecord,
    eff: *const EffectiveNodeState,
    base_sha: [40]u8,
    b0_tree_sha: [40]u8,
) core.ExitCode {
    const a = env.allocator;
    const eff_step: []const u8 = args.step orelse eff.cfg.adapters.zig.warm_step;
    const eff_optimize: []const u8 = args.optimize orelse eff.cfg.adapters.zig.warm_optimize;
    const eff_target: ?[]const u8 = args.target_triple orelse eff.cfg.adapters.zig.warm_target;

    const zig_ver_owned = probeZigVersion(a, env.io, env.environ_map);
    defer if (zig_ver_owned) |v| a.free(v);
    if (!env.dry_run and zig_ver_owned == null) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_ERROR", "zig not found in PATH", false, "install zig and retry");
    }
    const zig_version: []const u8 = zig_ver_owned orelse "unknown";

    const warm_key = adapter.computeZigWarmKeyV1(.{
        .b0_tree_sha = &b0_tree_sha,
        .zig_version = zig_version,
        .step = eff_step,
        .optimize = eff_optimize,
        .target_triple = eff_target,
    });

    const preview_final_dir = Dir.path.join(a, &.{ ctx.repo_store, "warm", "zig-warm-cache", &warm_key }) catch return .general_error;
    defer a.free(preview_final_dir);

    const warm_global_max = store.computeGlobalMaxJobs(store.probeHostResources(), eff.cfg.build.mem_per_job_mb);
    const lease_mode: store.LeaseMode = if (args.no_slot) .unpooled else .pooled;

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    effects.addFacet(a, .ephemeral) catch {};
    effects.addRuntimePath(a, preview_final_dir) catch {};

    const ws_token: []const u8 = ws.host_alloc_token orelse ws.node_id;
    if (env.dry_run) {
        if (store.hasActiveBuildLeases(ctx.resDb(), ws_token) catch false) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before warming cache");
        }
        const preview_jobs = store.computeGrantedJobs(lease_mode, warm_global_max, warm_global_max, args.jobs, eff.cfg.build.max_jobs_per_ws);
        var preview_argv = buildWarmZigArgv(a, eff_step, eff_optimize, eff_target, preview_jobs) catch return .general_error;
        defer preview_argv.deinit(a);
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                .adapter = "zig",
                .node_id = ws.node_id,
                .warm_key = &warm_key,
                .b0_tree_sha = &b0_tree_sha,
                .cache_dir = preview_final_dir,
                .step = eff_step,
                .optimize = eff_optimize,
                .target_triple = eff_target,
                .provenance = warm_provenance,
                .zig_version = @as(?[]const u8, null),
                .zig_argv = preview_argv.argv,
            }, effects.build(), &.{});
        }
        env.stdout.print("dry-run sys warm {s} -> {s}\n", .{ ws.name, preview_final_dir }) catch return .general_error;
        return .ok;
    }

    if (verifyWarmReadyAndNoActiveLeases(a, env, ctx, ws, t_cmd)) |code| return code;

    var slot_guard = switch (WarmSlotGuard.acquire(a, env, ctx, ws, eff, args, t_cmd, warm_global_max, lease_mode)) {
        .ok => |g| g,
        .exit_code => |code| return code,
    };
    defer slot_guard.finalize(env, ctx);

    var staging = switch (WarmStaging.initAndCheckoutB0(a, env, ctx, ws.node_id, "zig-warm-cache", base_sha, t_cmd)) {
        .ok => |s| s,
        .exit_code => |code| return code,
    };
    defer staging.deinit(a, env, ctx, &slot_guard);

    const fresh_cache = Dir.path.join(a, &.{ staging.build_work, ".zig-cache" }) catch return .general_error;
    defer a.free(fresh_cache);

    const cache_root = ensureCacheRoot(a, env.io, ctx.repo_store) catch return .general_error;
    defer a.free(cache_root);
    const zig_global = Dir.path.join(a, &.{ cache_root, "zig-global" }) catch return .general_error;
    defer a.free(zig_global);
    Dir.cwd().createDirPath(env.io, zig_global) catch return .general_error;

    var zig_argv = buildWarmZigArgv(a, eff_step, eff_optimize, eff_target, @max(@as(u32, 1), slot_guard.jobs_granted)) catch return .general_error;
    defer zig_argv.deinit(a);

    var warm_env = env.environ_map.clone(a) catch return .general_error;
    defer warm_env.deinit();
    scrubGitEnvAndSetCeiling(&warm_env, staging.tmp_dir) catch return .general_error;
    warm_env.put("ZIG_GLOBAL_CACHE_DIR", zig_global) catch return .general_error;
    warm_env.put("ZIG_LOCAL_CACHE_DIR", fresh_cache) catch return .general_error;

    var bind_ctx: SlotBindCtx = .{
        .io = env.io,
        .db = ctx.resDb(),
        .locks_dir = ctx.res_locks_dir,
        .slot_id = slot_guard.slot_id,
        .out_child_pgid = &slot_guard.child_pgid,
    };
    const build_res = spawnWithLaunchBarrier(a, env.io, .{
        .argv = zig_argv.argv,
        .cwd = staging.build_work,
        .env_map = &warm_env,
        .install_signals = !builtin.is_test,
        .bind_ctx = &bind_ctx,
        .bind_cb = bindSlotCb,
    }) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "warm zig build failed to launch", false, "ensure zig is installed", &.{});
    };
    slot_guard.child_pgid = build_res.child_pgid;
    if (build_res.exit_code != 0) {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "clean-B0 zig build failed", false, "fix build errors and retry", &.{});
    }

    const fc_stat = Dir.cwd().statFile(env.io, fresh_cache, .{ .follow_symlinks = false }) catch null;
    if (fc_stat == null or fc_stat.?.kind != .directory) {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "clean-B0 zig build produced no .zig-cache directory", false, "", &.{});
    }
    cow.removeSubtree(fresh_cache, "tmp") catch {};
    relativizeZigCacheManifests(a, env.io, fresh_cache, staging.build_work) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "failed to relativize warm zig cache manifests", false, "", &.{});
    };

    const tmp_cache = Dir.path.join(a, &.{ staging.tmp_dir, ".zig-cache" }) catch return .general_error;
    defer a.free(tmp_cache);

    Dir.renameAbsolute(fresh_cache, tmp_cache, env.io) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "failed to stage warm zig cache directory", false, "", &.{});
    };
    cow.removeSubtree(staging.tmp_dir, "build_work") catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "failed to remove temporary warm build_work directory", false, "", &.{});
    };

    const now = commands.nowMs(env.io);
    const manifest: ZigWarmManifest = .{
        .schema_version = 2,
        .adapter = "zig",
        .provenance = warm_provenance,
        .warm_key = &warm_key,
        .b0_tree_sha = &b0_tree_sha,
        .zig_version = zig_version,
        .step = eff_step,
        .optimize = eff_optimize,
        .target_triple = eff_target,
        .created_at_ms = now,
    };
    const manifest_json = std.json.Stringify.valueAlloc(a, manifest, .{}) catch return .general_error;
    defer a.free(manifest_json);

    const final_dir = staging.promoteAtomic(a, env, ctx, &warm_key, manifest_json) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, staging.op_id, false, "INTERNAL_ERROR", "failed to promote warm zig cache atomically", false, "", &.{});
    };
    defer a.free(final_dir);

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, staging.op_id, false, .{
            .adapter = "zig",
            .node_id = ws.node_id,
            .warm_key = &warm_key,
            .b0_tree_sha = &b0_tree_sha,
            .cache_dir = final_dir,
            .step = eff_step,
            .optimize = eff_optimize,
            .target_triple = eff_target,
            .provenance = warm_provenance,
            .zig_version = zig_version,
            .zig_argv = zig_argv.argv,
        }, effects.build(), &.{});
    }
    env.stdout.print("warmed {s} -> {s} [key={s}]\n", .{ ws.name, final_dir, warm_key[0..12] }) catch return .general_error;
    return .ok;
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

test "relativizeZigCacheManifests rewrites only v0 prefix-0 build_work paths idempotently" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const build_work = try Dir.path.join(gpa, &.{ tmp_abs, "build work" });
    defer gpa.free(build_work);
    const cache_dir = try Dir.path.join(gpa, &.{ tmp_abs, ".zig-cache" });
    defer gpa.free(cache_dir);
    const h_dir = try Dir.path.join(gpa, &.{ cache_dir, "h" });
    defer gpa.free(h_dir);
    try Dir.cwd().createDirPath(io, build_work);
    try Dir.cwd().createDirPath(io, h_dir);

    const d = "0123456789abcdef0123456789abcdef";
    const v0_in = try std.fmt.allocPrint(gpa,
        \\0
        \\10 1 100 {s} 0 {s}/src/my file.zig
        \\20 2 200 {s} 0 src/main.zig
        \\30 3 300 {s} 0 /usr/include/stdio.h
        \\40 4 400 {s} 1 std/std.zig
        \\50 5 500 {s} 2 o/abc/dependencies.zig
        \\
    , .{ d, build_work, d, d, d, d });
    defer gpa.free(v0_in);
    const v0_expected = try std.fmt.allocPrint(gpa,
        \\0
        \\10 1 100 {s} 0 src/my file.zig
        \\20 2 200 {s} 0 src/main.zig
        \\30 3 300 {s} 0 /usr/include/stdio.h
        \\40 4 400 {s} 1 std/std.zig
        \\50 5 500 {s} 2 o/abc/dependencies.zig
        \\
    , .{ d, d, d, d, d });
    defer gpa.free(v0_expected);
    const v1_in = try std.fmt.allocPrint(gpa,
        \\1
        \\10 1 100 {s} 0 {s}/src/main.zig
        \\
    , .{ d, build_work });
    defer gpa.free(v1_in);

    const v0_path = try Dir.path.join(gpa, &.{ h_dir, "v0.txt" });
    defer gpa.free(v0_path);
    const v1_path = try Dir.path.join(gpa, &.{ h_dir, "v1.txt" });
    defer gpa.free(v1_path);
    try Dir.cwd().writeFile(io, .{ .sub_path = v0_path, .data = v0_in });
    try Dir.cwd().writeFile(io, .{ .sub_path = v1_path, .data = v1_in });

    try relativizeZigCacheManifests(gpa, io, cache_dir, build_work);
    const v0_after1 = try Dir.cwd().readFileAlloc(io, v0_path, gpa, .limited(1024 * 1024));
    defer gpa.free(v0_after1);
    const v1_after1 = try Dir.cwd().readFileAlloc(io, v1_path, gpa, .limited(1024 * 1024));
    defer gpa.free(v1_after1);
    try std.testing.expectEqualStrings(v0_expected, v0_after1);
    try std.testing.expectEqualStrings(v1_in, v1_after1);

    // Idempotency check.
    try relativizeZigCacheManifests(gpa, io, cache_dir, build_work);
    const v0_after2 = try Dir.cwd().readFileAlloc(io, v0_path, gpa, .limited(1024 * 1024));
    defer gpa.free(v0_after2);
    try std.testing.expectEqualStrings(v0_expected, v0_after2);
}
