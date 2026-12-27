//! M2/W3D CLI handlers for `metafs env`, `metafs exec`, and `metafs warm`,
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
const bindings_cli = @import("bindings.zig");

const Io = std.Io;
const Dir = Io.Dir;

var active_child_pgid: std.atomic.Value(std.posix.pid_t) = .init(0);

fn forwardSignalHandler(sig: std.posix.SIG) callconv(.c) void {
    const pgid = active_child_pgid.load(.acquire);
    if (pgid > 0) {
        _ = std.c.kill(-pgid, sig);
    }
}

pub const NodeEffectiveConfig = struct {
    schema_version: u32 = 1,
    git_shim: []const u8 = "off",
    adapters: ?[]const []const u8 = null,
    rust: core.RustAdapterConfig = .{},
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

fn decodeWaitStatus(status: c_int) u8 {
    const st_u32: u32 = @bitCast(status);
    if (std.posix.W.IFEXITED(st_u32)) {
        return std.posix.W.EXITSTATUS(st_u32);
    }
    if (std.posix.W.IFSIGNALED(st_u32)) {
        return @intCast(@min(@as(u32, 255), 128 + @as(u32, @intCast(@intFromEnum(std.posix.W.TERMSIG(st_u32))))));
    }
    return 1;
}

/// Spawns a child process in its own process group (`setpgid`) behind a POSIX pipe launch barrier.
/// Zero heap allocations occur between `fork()` and `execve()`. The child blocks reading `'G'` from
/// `go_pipe[0]` until the parent calls `setpgid(pid, pid)` and `bind_cb` succeeds; because only the
/// parent calls `setpgid` while the child is paused at the barrier (pre-`execve`), this eliminates
/// the Darwin/XNU concurrent parent+child `setpgid` `EPERM` race by construction.
fn spawnWithLaunchBarrier(
    allocator: std.mem.Allocator,
    io: Io,
    opts: BarrierSpawnOptions,
) BarrierSpawnError!BarrierSpawnResult {
    if (opts.argv.len == 0 or opts.argv[0].len == 0) return error.InvalidArgument;

    // Pre-fork: resolve executable, materialize null-terminated cwd, argv, and envp.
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
        // Child: strictly zero heap allocations and only async-signal-safe C/POSIX calls.
        // Do NOT call `setpgid(0, 0)` here: the parent calls `setpgid(pid, pid)` synchronously
        // while we are blocked on `go_pipe[0]` (guaranteed pre-execve and race-free on Darwin/Linux).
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

    // Parent: close child ends and place the paused child into its own process group before bind_cb.
    closeFd(&go_pipe[0]);
    closeFd(&exec_err_pipe[1]);
    const p_sp_rc = std.c.setpgid(pid, pid);
    if (p_sp_rc != 0) {
        closeFd(&go_pipe[1]);
        closeFd(&exec_err_pipe[0]);
        if (std.c.kill(-pid, std.posix.SIG.KILL) != 0) {
            _ = std.c.kill(pid, std.posix.SIG.KILL);
        }
        _ = waitpidRetry(pid);
        return error.SetpgidFailed;
    }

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
        const sa: std.posix.Sigaction = .{
            .handler = .{ .handler = forwardSignalHandler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.INT, &sa, &prev_int);
        std.posix.sigaction(std.posix.SIG.TERM, &sa, &prev_term);
        active_child_pgid.store(pid, .release);
    }
    defer if (opts.install_signals) {
        active_child_pgid.store(0, .release);
        std.posix.sigaction(std.posix.SIG.INT, &prev_int, null);
        std.posix.sigaction(std.posix.SIG.TERM, &prev_term, null);
    };

    // Release the launch barrier with 'G'.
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

    // Wait for FD_CLOEXEC EOF (execve success) or c_int errno (chdir/execve failure).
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
    return .{
        .exit_code = decodeWaitStatus(status),
        .child_pgid = pgid,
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
        if (core.GitShimMode.fromString(parsed.value.git_shim) == null) {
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
    if (core.GitShimMode.fromString(parsed.value.git_shim) == null) {
        parsed.deinit();
        return error.InvalidConfig;
    }
    return parsed;
}

pub fn ensureCacheRoot(allocator: std.mem.Allocator, io: Io, metafs_home: []const u8) ![]u8 {
    const cache_dir = try Dir.path.join(allocator, &.{ metafs_home, "cache" });
    errdefer allocator.free(cache_dir);
    try Dir.cwd().createDirPath(io, cache_dir);
    return cache_dir;
}

pub fn nodeEphemeralDir(
    allocator: std.mem.Allocator,
    metafs_home: []const u8,
    repo_id: []const u8,
    node_id: []const u8,
) ![]u8 {
    return Dir.path.join(allocator, &.{ metafs_home, "repos", repo_id, "ephemeral", node_id });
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
        // Respect valid JSON arrays including explicit empty "[]".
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
    node: *const store.CloneNodeRecord,
) !EffectiveNodeState {
    var parsed_node = try decodeNodeEffectiveConfig(allocator, node.metadata_json);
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

    // Legacy M1 nodes with empty metadata_json fall back to host `.metafs.json`.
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

pub fn probeRustcVersionForCreate(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
) ?[]u8 {
    return probeRustcVerboseVersion(allocator, io, environ_map);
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

/// Builds child argv, injecting `-j<granted_jobs>` right after `"build"` for `zig build`
/// (before `--`) when no `-h`/`--help`/`-j*` flag is already present.
fn buildExecArgv(
    allocator: std.mem.Allocator,
    cmd: []const [:0]const u8,
    granted_jobs: u32,
) !struct { argv: [][]const u8, injected_flag: ?[]u8 } {
    var should_inject = false;
    if (cmd.len >= 2) {
        const base0 = Dir.path.basename(cmd[0]);
        if (std.mem.eql(u8, base0, "zig") and std.mem.eql(u8, cmd[1], "build")) {
            should_inject = true;
            for (cmd[2..]) |tok| {
                if (std.mem.eql(u8, tok, "--")) break;
                if (std.mem.eql(u8, tok, "-h") or
                    std.mem.eql(u8, tok, "--help") or
                    std.mem.eql(u8, tok, "-j") or
                    std.mem.startsWith(u8, tok, "-j"))
                {
                    should_inject = false;
                    break;
                }
            }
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

pub fn cmdEnv(env: commands.ExecEnv, args: args_mod.EnvArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "env";
    var ctx = switch (commands.openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var node = (commands.findNodeByRefPub(a, &ctx.db, ctx.repo.repo_id, args.ws, true) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to query workspace", false, "");
    }) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "workspace not found", false, "");
    };
    defer node.deinit(a);

    if (node.state != .ready or node.node_kind == .host_root) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "env requires a ready workspace node", false, "");
    }

    var eff = loadEffectiveNodeState(a, env.io, &ctx.repo, &node) catch |err| switch (err) {
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json", false, ""),
        error.UnknownAdapter => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter configured for repository", false, ""),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to read effective workspace config", false, ""),
    };
    defer eff.deinit(a);

    const cache_root = ensureCacheRoot(a, env.io, ctx.metafs_home) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CACHE_DIR_FAILED", "failed to create METAFS_HOME/cache", false, "");
    };
    defer a.free(cache_root);

    const eph_dir = nodeEphemeralDir(a, ctx.metafs_home, ctx.repo.repo_id, node.node_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "out of memory", false, "");
    };
    defer a.free(eph_dir);

    const default_jobs = store.computeGlobalMaxJobs(store.probeHostResources(), eff.cfg.build.mem_per_job_mb);
    const eff_jobs: u32 = args.jobs orelse if (eff.cfg.build.max_jobs_per_ws > 0) @min(default_jobs, eff.cfg.build.max_jobs_per_ws) else default_jobs;

    const actx: adapter.AdapterContext = .{
        .repo_root = ctx.repo.host_root_path,
        .work_dir = node.work_path,
        .ephemeral_dir = eph_dir,
        .cache_root = cache_root,
        .build_jobs = eff_jobs,
        .config = &eff.cfg.adapters,
        .io = env.io,
        .environ_map = env.environ_map,
    };

    var plan = adapter.composeEnvPlan(a, env.io, &actx, eff.enabled, env.environ_map, .{
        .node_id = node.node_id,
        .node_name = node.name,
        .work_dir = node.work_path,
        .base_commit = node.base_commit_sha,
        .git_head = node.host_head_sha,
        .ephemeral_dir = eph_dir,
        .build_jobs = eff_jobs,
    }) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "ENV_PLAN_FAILED", "failed to compute adapter env plan", false, "");
    };
    defer plan.deinit(a);

    if (args.strict_cache and plan.missing_required_tools) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "CACHE_TOOL_MISSING", "required compiler cache tool is missing in PATH (--strict-cache)", false, "install ccache or sccache");
    }

    const eff_git_shim: core.GitShimMode = args.git_shim orelse (core.GitShimMode.fromString(eff.cfg.git_shim) orelse .off);
    var shim_plan_opt: ?git_shim.ReadonlyEnvPlan = null;
    defer if (shim_plan_opt) |*sp| sp.deinit(a);
    if (eff_git_shim == .readonly) {
        if (node.index_path == null) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "workspace node lacks external index_path required for --git-shim=readonly", false, "");
        }
        shim_plan_opt = git_shim.prepareReadonlyEnv(a, env.io, ctx.metafs_home, env.environ_map, &ctx.repo, &node) catch |err| {
            const msg = std.fmt.allocPrint(a, "failed to prepare read-only git shim: {s}", .{@errorName(err)}) catch "failed to prepare read-only git shim";
            defer if (!std.mem.eql(u8, msg, "failed to prepare read-only git shim")) a.free(msg);
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "GIT_SHIM_FAILED", msg, false, "ensure real git is installed and present in PATH");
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
            if (!overridden) {
                merged_entries.append(a, entry) catch return .general_error;
            }
        }
        merged_entries.appendSlice(a, sp.entries) catch return .general_error;
        break :blk merged_entries.items;
    } else plan.entries;

    var binding_env_opt: ?bindings_cli.MergedBindingsEnv = null;
    defer if (binding_env_opt) |*be| be.deinit(a);
    var combined_warnings: std.ArrayList([]const u8) = .empty;
    defer combined_warnings.deinit(a);
    combined_warnings.appendSlice(a, plan.warnings) catch return .general_error;

    const out_entries: []const core.EnvEntry = if (eff.bindings_frozen) |*frozen| blk: {
        const merged = bindings_cli.mergeBindingsEnv(a, base_entries, frozen) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "ENV_BINDINGS_FAILED", "failed to merge workspace binding environment", false, "");
        };
        binding_env_opt = merged;
        combined_warnings.appendSlice(a, binding_env_opt.?.warnings) catch return .general_error;
        break :blk binding_env_opt.?.entries;
    } else base_entries;

    const eff_fmt: adapter.EnvFormat = if (env.json) .json else args.format;
    const formatted = adapter.formatEnv(a, out_entries, eff_fmt) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "ENV_FORMAT_FAILED", "failed to format environment entries", false, "");
    };
    defer a.free(formatted);

    if (env.json) {
        var parsed_map = std.json.parseFromSlice(std.json.Value, a, formatted, .{}) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "ENV_JSON_FAILED", "failed to encode env JSON", false, "");
        };
        defer parsed_map.deinit();
        json_mod.writeOk(env.stdout, t_cmd, .{
            .node_id = node.node_id,
            .name = node.name,
            .adapters = eff.enabled,
            .build_jobs = eff_jobs,
            .missing_required_tools = plan.missing_required_tools,
            .git_shim = eff_git_shim.asString(),
            .env = parsed_map.value,
        }, combined_warnings.items) catch return .general_error;
    } else {
        env.stdout.writeAll(formatted) catch return .general_error;
        for (combined_warnings.items) |w| {
            env.stderr.print("warning: {s}\n", .{w}) catch {};
        }
    }
    return .ok;
}

/// Executes a child command inside `<ws>/work` with adapter + `METAFS_*` env and
/// global build-slot governance, returning the exact child exit code (`0..255`).
pub fn cmdExec(env: commands.ExecEnv, args: args_mod.ExecArgs) u8 {
    const a = env.allocator;
    const t_cmd = "exec";
    var ctx = switch (commands.openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return @intFromEnum(code),
    };
    defer ctx.deinit(a);

    var node = (commands.findNodeByRefPub(a, &ctx.db, ctx.repo.repo_id, args.ws, true) catch {
        return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to query workspace", false, ""));
    }) orelse {
        return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "workspace not found", false, ""));
    };
    defer node.deinit(a);

    if (node.state != .ready or node.node_kind == .host_root) {
        return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "exec requires a ready workspace node", false, ""));
    }

    const lease_mode: store.LeaseMode = if (args.no_slot) .unpooled else .pooled;
    if (lease_mode == .pooled) {
        if (env.environ_map.get("METAFS_LEASE_MODE")) |parent_mode| {
            if (std.mem.eql(u8, parent_mode, "pooled")) {
                return @intFromEnum(json_mod.emitError(
                    env.stdout,
                    env.stderr,
                    env.json,
                    .state_conflict,
                    t_cmd,
                    "NESTED_POOLED_EXEC",
                    "refusing nested pooled `metafs exec` inside an active pooled lease",
                    false,
                    "use `metafs exec --no-slot` for outer long-lived sessions and reserve pooled leases for leaf build/test commands",
                ));
            }
        }
    }

    var eff = loadEffectiveNodeState(a, env.io, &ctx.repo, &node) catch |err| switch (err) {
        error.InvalidConfig => return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json", false, "")),
        error.UnknownAdapter => return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter configured for repository", false, "")),
        else => return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to read effective workspace config", false, "")),
    };
    defer eff.deinit(a);

    const cache_root = ensureCacheRoot(a, env.io, ctx.metafs_home) catch {
        return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CACHE_DIR_FAILED", "failed to create METAFS_HOME/cache", false, ""));
    };
    defer a.free(cache_root);

    const eph_dir = nodeEphemeralDir(a, ctx.metafs_home, ctx.repo.repo_id, node.node_id) catch {
        return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "out of memory", false, ""));
    };
    defer a.free(eph_dir);

    // Pre-check --strict-cache BEFORE waiting for or acquiring a build slot.
    if (args.strict_cache) {
        const probe_ctx: adapter.AdapterContext = .{
            .repo_root = ctx.repo.host_root_path,
            .work_dir = node.work_path,
            .ephemeral_dir = eph_dir,
            .cache_root = cache_root,
            .build_jobs = 1,
            .config = &eff.cfg.adapters,
            .io = env.io,
            .environ_map = env.environ_map,
        };
        var probe_plan = adapter.composeEnvPlan(a, env.io, &probe_ctx, eff.enabled, env.environ_map, .{
            .node_id = node.node_id,
            .node_name = node.name,
            .work_dir = node.work_path,
            .base_commit = node.base_commit_sha,
            .git_head = node.host_head_sha,
            .ephemeral_dir = eph_dir,
            .build_jobs = 1,
        }) catch {
            return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "ENV_PLAN_FAILED", "failed to compute env plan", false, ""));
        };
        defer probe_plan.deinit(a);
        if (probe_plan.missing_required_tools) {
            return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "CACHE_TOOL_MISSING", "required compiler cache tool is missing in PATH (--strict-cache)", false, "install ccache or sccache"));
        }
    }

    const eff_git_shim: core.GitShimMode = args.git_shim orelse (core.GitShimMode.fromString(eff.cfg.git_shim) orelse .off);
    var shim_plan_opt: ?git_shim.ReadonlyEnvPlan = null;
    defer if (shim_plan_opt) |*sp| sp.deinit(a);
    if (eff_git_shim == .readonly) {
        if (node.index_path == null) {
            return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "workspace node lacks external index_path required for --git-shim=readonly", false, ""));
        }
        if (!env.dry_run) {
            shim_plan_opt = git_shim.prepareReadonlyEnv(a, env.io, ctx.metafs_home, env.environ_map, &ctx.repo, &node) catch |err| {
                const msg = std.fmt.allocPrint(a, "failed to prepare read-only git shim: {s}", .{@errorName(err)}) catch "failed to prepare read-only git shim";
                defer if (!std.mem.eql(u8, msg, "failed to prepare read-only git shim")) a.free(msg);
                return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "GIT_SHIM_FAILED", msg, false, "ensure real git is installed and present in PATH"));
            };
        }
    }

    const host_max_jobs = store.computeGlobalMaxJobs(store.probeHostResources(), eff.cfg.build.mem_per_job_mb);
    const cap_jobs: u32 = if (eff.cfg.build.max_jobs_per_ws > 0) @min(host_max_jobs, eff.cfg.build.max_jobs_per_ws) else host_max_jobs;
    var granted_jobs: u32 = args.jobs orelse cap_jobs;

    const raw_preview = joinCommandPreview(a, args.cmd) catch return @intFromEnum(core.ExitCode.general_error);
    defer a.free(raw_preview);

    // Acquire build slot lease for ALL non-dry-run executions (pooled or unpooled)
    // so workspace lifecycle commands (`rm`/`rollback`/`fork --copy-build-cache`/`warm`) exclude live builds.
    var acquired_opt: ?store.AcquiredSlot = null;
    var child_pgid: i64 = 0;
    defer if (acquired_opt) |slot| {
        var retain_lease = false;
        if (child_pgid > 0 and store.isProcessGroupAlive(child_pgid)) {
            env.io.sleep(Io.Duration.fromMilliseconds(50), .awake) catch {};
            if (store.isProcessGroupAlive(child_pgid)) {
                env.stderr.print("warning: child process group {d} still alive after wrapper exit; retaining build slot lease {d}\n", .{ child_pgid, slot.slot_id }) catch {};
                retain_lease = true;
            }
        }
        if (!retain_lease) {
            store.releaseBuildSlot(env.io, &ctx.db, ctx.locks_dir, slot.slot_id) catch {};
        }
    };

    if (!env.dry_run) {
        const primary_adapter: []const u8 = if (eff.enabled.len > 0) eff.enabled[0] else "generic";
        const timeout_ms = std.math.mul(u64, args.slot_wait_timeout_s, 1000) catch std.math.maxInt(u64);
        const slot = store.acquireBuildSlot(a, env.io, &ctx.db, ctx.locks_dir, .{
            .node_id = node.node_id,
            .adapter = primary_adapter,
            .requested_jobs = args.jobs,
            .mem_per_job_mb = eff.cfg.build.mem_per_job_mb,
            .max_jobs_per_ws = eff.cfg.build.max_jobs_per_ws,
            .timeout_ms = timeout_ms,
            .command = raw_preview,
            .lease_mode = lease_mode,
            .validate_node_ready = true,
        }) catch |err| switch (err) {
            error.NodeNotReady => return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "workspace is no longer in ready state", false, "check `metafs list --all`")),
            error.NodeBusy => return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "another operation is pending on this workspace", true, "retry or run `metafs doctor --repair`")),
            error.SlotTimeout => return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .slot_timeout, t_cmd, "SLOT_TIMEOUT", "timed out waiting for global build slot", true, "retry or pass --slot-wait-timeout / --no-slot")),
            else => return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "SLOT_ACQUIRE_FAILED", "failed to acquire build slot lease", true, "run `metafs doctor --repair`")),
        };
        acquired_opt = slot;
        granted_jobs = slot.jobs_granted;
    }

    const built_argv = buildExecArgv(a, args.cmd, granted_jobs) catch return @intFromEnum(core.ExitCode.general_error);
    defer {
        a.free(built_argv.argv);
        if (built_argv.injected_flag) |f| a.free(f);
    }
    const cmd_preview = joinCommandPreview(a, built_argv.argv) catch return @intFromEnum(core.ExitCode.general_error);
    defer a.free(cmd_preview);

    const actx: adapter.AdapterContext = .{
        .repo_root = ctx.repo.host_root_path,
        .work_dir = node.work_path,
        .ephemeral_dir = eph_dir,
        .cache_root = cache_root,
        .build_jobs = granted_jobs,
        .config = &eff.cfg.adapters,
        .io = env.io,
        .environ_map = env.environ_map,
    };
    var plan = adapter.composeEnvPlan(a, env.io, &actx, eff.enabled, env.environ_map, .{
        .node_id = node.node_id,
        .node_name = node.name,
        .work_dir = node.work_path,
        .base_commit = node.base_commit_sha,
        .git_head = node.host_head_sha,
        .ephemeral_dir = eph_dir,
        .build_jobs = granted_jobs,
    }) catch {
        return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "ENV_PLAN_FAILED", "failed to compute env plan", false, ""));
    };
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
            if (!overridden) {
                merged_base.append(a, entry) catch return @intFromEnum(core.ExitCode.general_error);
            }
        }
        merged_base.appendSlice(a, sp.entries) catch return @intFromEnum(core.ExitCode.general_error);
        break :blk merged_base.items;
    } else plan.entries;

    var binding_env_opt: ?bindings_cli.MergedBindingsEnv = null;
    defer if (binding_env_opt) |*be| be.deinit(a);
    var binding_probes_opt: ?bindings_cli.ProbedPorts = null;
    defer if (binding_probes_opt) |*bp| bp.deinit(a);
    var exec_warnings: std.ArrayList([]const u8) = .empty;
    defer exec_warnings.deinit(a);
    exec_warnings.appendSlice(a, plan.warnings) catch return @intFromEnum(core.ExitCode.general_error);

    const final_entries: []const core.EnvEntry = if (eff.bindings_frozen) |*frozen| blk: {
        const merged = bindings_cli.mergeBindingsEnv(a, exec_base_entries, frozen) catch {
            return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "ENV_BINDINGS_FAILED", "failed to merge workspace binding environment", false, ""));
        };
        binding_env_opt = merged;
        exec_warnings.appendSlice(a, binding_env_opt.?.warnings) catch return @intFromEnum(core.ExitCode.general_error);
        const probed = bindings_cli.probePorts(a, env.io, frozen.ports) catch {
            return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "PORT_PROBE_FAILED", "failed to probe workspace binding ports", false, ""));
        };
        binding_probes_opt = probed;
        exec_warnings.appendSlice(a, binding_probes_opt.?.warnings) catch return @intFromEnum(core.ExitCode.general_error);
        break :blk binding_env_opt.?.entries;
    } else exec_base_entries;

    if (env.dry_run) {
        if (env.json) {
            json_mod.writeOk(env.stdout, t_cmd, .{
                .node_id = node.node_id,
                .dry_run = true,
                .build_jobs = granted_jobs,
                .no_slot = args.no_slot,
                .git_shim = eff_git_shim.asString(),
                .command = cmd_preview,
            }, exec_warnings.items) catch return @intFromEnum(core.ExitCode.general_error);
        } else {
            env.stdout.print("dry-run exec {s} [jobs={d}, no_slot={}]: {s}\n", .{
                node.name, granted_jobs, args.no_slot, cmd_preview,
            }) catch return @intFromEnum(core.ExitCode.general_error);
            for (exec_warnings.items) |w| {
                env.stderr.print("warning: {s}\n", .{w}) catch {};
            }
        }
        return 0;
    }

    for (exec_warnings.items) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }

    var child_env = env.environ_map.clone(a) catch return @intFromEnum(core.ExitCode.general_error);
    defer child_env.deinit();
    for (final_entries) |entry| {
        child_env.put(entry.key, entry.value) catch return @intFromEnum(core.ExitCode.general_error);
    }
    if (acquired_opt) |slot| {
        var slot_id_buf: [32]u8 = undefined;
        const slot_id_str = std.fmt.bufPrint(&slot_id_buf, "{d}", .{slot.slot_id}) catch return @intFromEnum(core.ExitCode.general_error);
        child_env.put("METAFS_LEASE_MODE", lease_mode.dbName()) catch return @intFromEnum(core.ExitCode.general_error);
        child_env.put("METAFS_LEASE_ID", slot_id_str) catch return @intFromEnum(core.ExitCode.general_error);
    }

    const install_signals = !builtin.is_test;
    var bind_ctx: SlotBindCtx = undefined;
    var bind_cb: ?BindChildFn = null;
    if (acquired_opt) |slot| {
        bind_ctx = .{
            .io = env.io,
            .db = &ctx.db,
            .locks_dir = ctx.locks_dir,
            .slot_id = slot.slot_id,
            .out_child_pgid = &child_pgid,
        };
        bind_cb = bindSlotCb;
    }

    var diag_errno: c_int = 0;
    const res = spawnWithLaunchBarrier(a, env.io, .{
        .argv = built_argv.argv,
        .cwd = node.work_path,
        .env_map = &child_env,
        .install_signals = install_signals,
        .bind_ctx = if (bind_cb != null) &bind_ctx else null,
        .bind_cb = bind_cb,
        .diag_errno = &diag_errno,
    }) catch |err| switch (err) {
        error.SlotBindFailed => {
            return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "SLOT_BIND_FAILED", "failed to bind build slot to child process group; child was terminated before exec", true, "retry or run `metafs doctor --repair`"));
        },
        error.WaitFailed => {
            return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "WAIT_FAILED", "failed waiting for child process", false, ""));
        },
        else => {
            const msg = if (diag_errno != 0)
                std.fmt.allocPrint(a, "failed to spawn '{s}': {s} (errno={d})", .{ built_argv.argv[0], @errorName(err), diag_errno }) catch "failed to spawn child command"
            else
                std.fmt.allocPrint(a, "failed to spawn '{s}': {s}", .{ built_argv.argv[0], @errorName(err) }) catch "failed to spawn child command";
            defer if (!std.mem.eql(u8, msg, "failed to spawn child command")) a.free(msg);
            return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "SPAWN_FAILED", msg, false, "check that command exists in PATH"));
        },
    };
    child_pgid = res.child_pgid;
    return res.exit_code;
}

/// Read-only inspection of global `build_slot_leases` rows across `$METAFS_HOME/state.db`.
/// Never creates directories, never creates `state.db`, and never mutates or reclaims leases.
pub fn cmdLeases(env: commands.ExecEnv, args: args_mod.LeasesArgs) core.ExitCode {
    _ = args;
    const a = env.allocator;
    const t_cmd = "leases";

    const LeaseJson = struct {
        slot_id: i64,
        node_id: ?[]const u8,
        holder_pid: i64,
        holder_pgid: i64,
        jobs_granted: u32,
        lease_mode: []const u8,
        acquired_at_ms: i64,
        alive_status: []const u8,
        command: []const u8,
    };

    const metafs_home = store.resolveMetafsHome(a, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "METAFS_HOME_MISSING", "could not resolve METAFS_HOME or HOME", false, "set METAFS_HOME or HOME");
    };
    defer a.free(metafs_home);

    const db_plain = store.stateDbPath(a, metafs_home) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "out of memory", false, "");
    };
    defer a.free(db_plain);

    const global_max_jobs = store.computeGlobalMaxJobs(store.probeHostResources(), (core.BuildConfig{}).mem_per_job_mb);

    const exists = blk: {
        _ = Dir.cwd().statFile(env.io, db_plain, .{ .follow_symlinks = true }) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_OPEN_FAILED", "failed to stat METAFS_HOME/state.db", false, "check METAFS_HOME permissions");
            },
        };
        break :blk true;
    };

    if (!exists) {
        if (env.json) {
            json_mod.writeOk(env.stdout, t_cmd, .{
                .global_max_jobs = global_max_jobs,
                .used_pooled_jobs = @as(u64, 0),
                .leases = &[_]LeaseJson{},
            }, &.{}) catch return .general_error;
        } else {
            env.stdout.writeAll("(no active or zombie leases)\n") catch return .general_error;
        }
        return .ok;
    }

    const db_path = a.dupeZ(u8, db_plain) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "out of memory", false, "");
    };
    defer a.free(db_path);

    var db = store.Db.openFileReadOnly(db_path) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_OPEN_FAILED", "failed to open METAFS_HOME/state.db", false, "check METAFS_HOME permissions");
    };
    defer db.close();

    const rows = store.listActiveBuildSlotsReadOnly(a, &db) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list build slot leases", false, "");
    };
    defer store.freeRecords(store.BuildSlotLeaseRecord, a, rows);

    var items: std.ArrayList(LeaseJson) = .empty;
    defer items.deinit(a);
    var used_pooled_jobs: u64 = 0;

    for (rows) |s| {
        const status = store.classifyLeaseLiveness(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms);
        if (s.lease_mode == .pooled) used_pooled_jobs += s.jobs_granted;
        items.append(a, .{
            .slot_id = s.slot_id,
            .node_id = s.node_id,
            .holder_pid = s.holder_pid,
            .holder_pgid = s.holder_pgid,
            .jobs_granted = s.jobs_granted,
            .lease_mode = s.lease_mode.dbName(),
            .acquired_at_ms = s.acquired_at_ms,
            .alive_status = status.asString(),
            .command = s.command,
        }) catch return .general_error;
    }

    if (env.json) {
        json_mod.writeOk(env.stdout, t_cmd, .{
            .global_max_jobs = global_max_jobs,
            .used_pooled_jobs = used_pooled_jobs,
            .leases = items.items,
        }, &.{}) catch return .general_error;
    } else if (items.items.len == 0) {
        env.stdout.writeAll("(no active or zombie leases)\n") catch return .general_error;
    } else {
        env.stdout.print("global_max_jobs={d} used_pooled_jobs={d}\n", .{ global_max_jobs, used_pooled_jobs }) catch return .general_error;
        env.stdout.writeAll("SLOT\tNODE\tPID\tPGID\tJOBS\tMODE\tSTATUS\tACQUIRED_MS\tCOMMAND\n") catch return .general_error;
        for (items.items) |it| {
            env.stdout.print("{d}\t{s}\t{d}\t{d}\t{d}\t{s}\t{s}\t{d}\t{s}\n", .{
                it.slot_id,
                it.node_id orelse "-",
                it.holder_pid,
                it.holder_pgid,
                it.jobs_granted,
                it.lease_mode,
                it.alive_status,
                it.acquired_at_ms,
                it.command,
            }) catch return .general_error;
        }
    }
    return .ok;
}

/// Builds a clean-B0 Rust `target/` inside an isolated CoW snapshot of `<ws>/work`
/// (with all `.ephemeral` dirs excluded) and atomically promotes it into the
/// content-addressed warm cache keyed by `adapter.computeRustWarmKeyV2`.
pub fn cmdWarm(env: commands.ExecEnv, args: args_mod.WarmArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "warm";
    var ctx = switch (commands.openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var node = (commands.findNodeByRefPub(a, &ctx.db, ctx.repo.repo_id, args.ws, true) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to query workspace", false, "");
    }) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "workspace not found", false, "");
    };
    defer node.deinit(a);

    if (node.state != .ready or node.node_kind == .host_root) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "warm requires a ready workspace node", false, "");
    }

    var eff = loadEffectiveNodeState(a, env.io, &ctx.repo, &node) catch |err| switch (err) {
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json", false, ""),
        error.UnknownAdapter => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter configured for repository", false, ""),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to read effective workspace config", false, ""),
    };
    defer eff.deinit(a);

    const eff_profile: []const u8 = args.profile orelse eff.cfg.adapters.rust.warm_profile;
    const eff_target: ?[]const u8 = args.target_triple orelse eff.cfg.adapters.rust.warm_target;
    const eff_features: []const u8 = args.features_csv orelse eff.cfg.adapters.rust.warm_features;

    var warm_eph = commands.loadNodeEphemeralExcludes(a, &ctx.db, node.node_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to load workspace policy entries", false, "");
    };
    defer warm_eph.deinit(a);

    // Step 1: Read-only validation FIRST (both normal and --dry-run).
    const base_sha_str = node.base_commit_sha orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_BASE", "workspace node lacks base_commit_sha", false, "");
    };
    const base_sha = git.parseShaHex(base_sha_str) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "INVALID_SHA", "invalid base_commit_sha", false, "");
    };
    const b0_tree_sha = git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, base_sha, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to resolve B0 tree SHA", false, "");
    };
    const idx_path = node.index_path orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "workspace node lacks external index_path", false, "");
    };
    const g_env: git.GitEnv = .{
        .git_dir = ctx.repo.git_dir_path,
        .work_tree = node.work_path,
        .index_file = idx_path,
        .check_stat_minimal = true,
        .base_environ = env.environ_map,
        .ephemeral_excludes = warm_eph.patterns,
    };
    const clean_pre = git.isWorkTreeCleanAgainst(a, env.io, g_env, &b0_tree_sha) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to verify workspace cleanliness against B0", false, "");
    };
    if (!clean_pre) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "WARM_DIRTY_WORKSPACE", "workspace tracked tree differs from B0; warm cache requires a clean baseline workspace", false, "create a clean workspace or revert and commit baseline before running metafs warm");
    }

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

    const preview_final_dir = Dir.path.join(a, &.{ ctx.metafs_home, "cache", "rust-warm-target", &warm_key }) catch return .general_error;
    defer a.free(preview_final_dir);

    const cargo_argv = buildWarmCargoArgv(a, eff_profile, eff_target, eff_features, args.offline, env.environ_map) catch return .general_error;
    defer a.free(cargo_argv);

    // Step 2: Pure read-only --dry-run (no reclaim, no mkdir, no clone, no rename, no DB writes).
    if (env.dry_run) {
        const busy = store.hasActiveBuildLeases(&ctx.db, node.node_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to check active build leases", false, "");
        };
        if (busy) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_BUILD_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before warming cache");
        }
        if (env.json) {
            json_mod.writeOk(env.stdout, t_cmd, .{
                .node_id = node.node_id,
                .dry_run = true,
                .warm_key = &warm_key,
                .b0_tree_sha = &b0_tree_sha,
                .cache_dir = preview_final_dir,
                .profile = eff_profile,
                .target_triple = eff_target,
                .features = eff_features,
                .provenance = warm_provenance,
                .cargo_argv = cargo_argv,
            }, &.{}) catch return .general_error;
        } else {
            const cmd_preview = joinCommandPreview(a, cargo_argv) catch return .general_error;
            defer a.free(cmd_preview);
            env.stdout.print("dry-run warm {s} -> {s} [key={s}, provenance={s}]: {s}\n", .{
                node.name, preview_final_dir, warm_key[0..12], warm_provenance, cmd_preview,
            }) catch return .general_error;
        }
        return .ok;
    }

    // Step 3: Validate under NodeLock, acquire build slot FIRST, then checkout immutable B0 into external .tmp-<op_id>.
    {
        // Lock hierarchy: NodeLock -> BuildSlotsLock -> BEGIN IMMEDIATE.
        var nlock = store.NodeLock.acquire(env.io, ctx.locks_dir, node.node_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to lock node", true, "retry");
        };
        defer nlock.release();

        const reloaded = (store.getNodeById(a, &ctx.db, node.node_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to reload workspace node", false, "");
        }) orelse {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "workspace was removed concurrently", false, "");
        };
        node.deinit(a);
        node = reloaded;
        if (node.state != .ready or node.node_kind == .host_root) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "warm requires a ready workspace node", false, "");
        }

        {
            var slock = store.BuildSlotsLock.acquire(env.io, ctx.locks_dir) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire build_slots lock", true, "retry");
            };
            defer slock.release();
            ctx.db.beginImmediate() catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin lease check transaction", true, "retry");
            };
            var tx_done = false;
            defer if (!tx_done) ctx.db.rollback();

            _ = store.reclaimDeadBuildSlots(a, &ctx.db) catch {};
            const busy = store.hasActiveBuildLeases(&ctx.db, node.node_id) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to check active build leases", false, "");
            };
            if (busy) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_BUILD_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before warming cache");
            }
            ctx.db.commit() catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to finalize lease check transaction", true, "retry");
            };
            tx_done = true;
        }

        // Re-verify clean B0 under NodeLock (read-only).
        const locked_idx = node.index_path orelse {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "workspace node lacks external index_path", false, "");
        };
        const locked_g_env: git.GitEnv = .{
            .git_dir = ctx.repo.git_dir_path,
            .work_tree = node.work_path,
            .index_file = locked_idx,
            .check_stat_minimal = true,
            .base_environ = env.environ_map,
            .ephemeral_excludes = warm_eph.patterns,
        };
        const clean_locked = git.isWorkTreeCleanAgainst(a, env.io, locked_g_env, &b0_tree_sha) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to verify workspace cleanliness against B0", false, "");
        };
        if (!clean_locked) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "WARM_DIRTY_WORKSPACE", "workspace tracked tree differs from B0; warm cache requires a clean baseline workspace", false, "create a clean workspace or revert and commit baseline before running metafs warm");
        }
    } // NodeLock released.

    // Acquire build slot BEFORE creating .tmp-<op_id> so gc --purge-warm-cache sees an active lease.
    const cmd_preview = joinCommandPreview(a, cargo_argv) catch return .general_error;
    defer a.free(cmd_preview);
    const lease_mode: store.LeaseMode = if (args.no_slot) .unpooled else .pooled;
    const slot = store.acquireBuildSlot(a, env.io, &ctx.db, ctx.locks_dir, .{
        .node_id = node.node_id,
        .adapter = "rust",
        .requested_jobs = args.jobs,
        .mem_per_job_mb = eff.cfg.build.mem_per_job_mb,
        .max_jobs_per_ws = eff.cfg.build.max_jobs_per_ws,
        .timeout_ms = 300_000,
        .command = cmd_preview,
        .lease_mode = lease_mode,
        .validate_node_ready = true,
    }) catch |err| switch (err) {
        error.NodeNotReady => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "workspace is no longer in ready state", false, "check `metafs list --all`"),
        error.NodeBusy => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "another operation is pending on this workspace", true, "retry or run `metafs doctor --repair`"),
        error.SlotTimeout => return json_mod.emitError(env.stdout, env.stderr, env.json, .slot_timeout, t_cmd, "SLOT_TIMEOUT", "timed out waiting for global build slot", true, "retry or pass --no-slot"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "SLOT_ACQUIRE_FAILED", "failed to acquire build slot lease for warm build", true, "run `metafs doctor --repair`"),
    };
    var child_pgid: i64 = 0;
    var retain_lease = false;
    defer {
        if (child_pgid > 0 and store.isProcessGroupAlive(child_pgid)) {
            env.io.sleep(Io.Duration.fromMilliseconds(50), .awake) catch {};
            if (store.isProcessGroupAlive(child_pgid)) {
                env.stderr.print("warning: child process group {d} still alive after warm exit; retaining build slot lease {d}\n", .{ child_pgid, slot.slot_id }) catch {};
                retain_lease = true;
            }
        }
        if (!retain_lease) {
            store.releaseBuildSlot(env.io, &ctx.db, ctx.locks_dir, slot.slot_id) catch {};
        }
    }

    const cache_root = ensureCacheRoot(a, env.io, ctx.metafs_home) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CACHE_DIR_FAILED", "failed to create METAFS_HOME/cache", false, "");
    };
    defer a.free(cache_root);
    const warm_root = Dir.path.join(a, &.{ cache_root, "rust-warm-target" }) catch return .general_error;
    defer a.free(warm_root);
    Dir.cwd().createDirPath(env.io, warm_root) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create rust-warm-target directory", false, "");
    };
    const canon_warm_root = commands.realPathOwned(a, env.io, warm_root) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve rust-warm-target path", false, "");
    };
    defer a.free(canon_warm_root);

    const op_id = store.generateId(a, "op", env.io) catch return .general_error;
    defer a.free(op_id);
    const tmp_name = std.fmt.allocPrint(a, ".tmp-{s}", .{op_id}) catch return .general_error;
    defer a.free(tmp_name);
    const tmp_dir = Dir.path.join(a, &.{ canon_warm_root, tmp_name }) catch return .general_error;
    defer a.free(tmp_dir);
    const build_work = Dir.path.join(a, &.{ tmp_dir, "build_work" }) catch return .general_error;
    defer a.free(build_work);
    const fresh_target = Dir.path.join(a, &.{ tmp_dir, "fresh_target" }) catch return .general_error;
    defer a.free(fresh_target);
    const warm_index = Dir.path.join(a, &.{ tmp_dir, "warm.index" }) catch return .general_error;
    defer a.free(warm_index);

    var tmp_created = false;
    var promoted = false;
    // LIFO: runs BEFORE build slot release defer above.
    defer if (tmp_created and !promoted and !retain_lease) {
        cow.removeSubtree(canon_warm_root, tmp_name) catch {};
    };

    Dir.cwd().createDirPath(env.io, tmp_dir) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create temporary warm cache dir", false, "");
    };
    tmp_created = true;
    Dir.cwd().createDirPath(env.io, build_work) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create temporary warm build_work directory", false, "");
    };
    Dir.cwd().createDirPath(env.io, fresh_target) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create temporary warm target directory", false, "");
    };

    // Materialize build_work directly from immutable B0 commit (zero cloning of mutable node.work_path).
    const warm_git_env: git.GitEnv = .{
        .git_dir = ctx.repo.git_dir_path,
        .work_tree = build_work,
        .index_file = warm_index,
        .check_stat_minimal = false,
        .base_environ = env.environ_map,
        .ephemeral_excludes = &.{},
    };
    git.checkoutCommitToWorkTree(a, env.io, warm_git_env, &base_sha) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "CHECKOUT_FAILED", "failed to materialize immutable B0 commit for warm build", false, "");
    };
    Dir.cwd().deleteFile(env.io, warm_index) catch {};

    // Read Cargo.lock from the immutable B0 checkout and recompute warm_key from it.
    const locked_lock_path = Dir.path.join(a, &.{ build_work, "Cargo.lock" }) catch return .general_error;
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

    const tmp_target = Dir.path.join(a, &.{ tmp_dir, "target" }) catch return .general_error;
    defer a.free(tmp_target);
    const final_dir = Dir.path.join(a, &.{ canon_warm_root, &warm_key }) catch return .general_error;
    defer a.free(final_dir);

    // Clean warm env: no --remap-path-prefix, no RUSTC_WRAPPER; preserve caller CARGO_HOME & RUSTFLAGS.
    var warm_env = env.environ_map.clone(a) catch return .general_error;
    defer warm_env.deinit();
    const jobs_str = std.fmt.allocPrint(a, "{d}", .{@max(@as(u32, 1), slot.jobs_granted)}) catch return .general_error;
    defer a.free(jobs_str);
    warm_env.put("CARGO_INCREMENTAL", "0") catch return .general_error;
    warm_env.put("CARGO_TARGET_DIR", fresh_target) catch return .general_error;
    warm_env.put("CARGO_BUILD_JOBS", jobs_str) catch return .general_error;
    _ = warm_env.swapRemove("RUSTC_WRAPPER");

    var bind_ctx: SlotBindCtx = .{
        .io = env.io,
        .db = &ctx.db,
        .locks_dir = ctx.locks_dir,
        .slot_id = slot.slot_id,
        .out_child_pgid = &child_pgid,
    };
    const build_res = spawnWithLaunchBarrier(a, env.io, .{
        .argv = cargo_argv,
        .cwd = build_work,
        .env_map = &warm_env,
        .install_signals = !builtin.is_test,
        .bind_ctx = &bind_ctx,
        .bind_cb = bindSlotCb,
    }) catch |err| switch (err) {
        error.SlotBindFailed => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "SLOT_BIND_FAILED", "failed to bind build slot to warm cargo process group; child was terminated before exec", true, "retry or run `metafs doctor --repair`"),
        else => {
            const msg = std.fmt.allocPrint(a, "warm cargo build failed to launch: {s}", .{@errorName(err)}) catch "warm cargo build failed to launch";
            defer if (!std.mem.eql(u8, msg, "warm cargo build failed to launch")) a.free(msg);
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "WARM_BUILD_FAILED", msg, false, "ensure cargo is installed and retry");
        },
    };
    child_pgid = build_res.child_pgid;
    if (build_res.exit_code != 0) {
        const msg = std.fmt.allocPrint(a, "clean-B0 cargo build failed with exit code {d}", .{build_res.exit_code}) catch "clean-B0 cargo build failed";
        defer if (!std.mem.eql(u8, msg, "clean-B0 cargo build failed")) a.free(msg);
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "WARM_BUILD_FAILED", msg, false, "fix build errors or pass --offline when offline");
    }

    Dir.renameAbsolute(fresh_target, tmp_target, env.io) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "WARM_BUILD_FAILED", "warm cargo build did not produce a target/ directory", false, "");
    };
    cow.removeSubtree(tmp_dir, "build_work") catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLEANUP_FAILED", "failed to remove temporary warm build_work directory", false, "");
    };
    commands.stripIncrementalDirsUnderAbsPath(a, env.io, tmp_dir, "target");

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
    const manifest_path = Dir.path.join(a, &.{ tmp_dir, "manifest.json" }) catch return .general_error;
    defer a.free(manifest_path);
    Dir.cwd().writeFile(env.io, .{ .sub_path = manifest_path, .data = manifest_json }) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "WRITE_FAILED", "failed to write warm manifest.json", false, "");
    };

    // Atomic swap: move existing final_dir (if any) to .old-<op_id>, rename tmp_dir -> final_dir, clean .old.
    const old_name = std.fmt.allocPrint(a, ".old-{s}", .{op_id}) catch return .general_error;
    defer a.free(old_name);
    const old_dir = Dir.path.join(a, &.{ canon_warm_root, old_name }) catch return .general_error;
    defer a.free(old_dir);

    const had_existing = (Dir.cwd().statFile(env.io, final_dir, .{ .follow_symlinks = false }) catch null) != null;
    if (had_existing) {
        Dir.renameAbsolute(final_dir, old_dir, env.io) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "RENAME_FAILED", "failed to replace existing warm cache entry", false, "");
        };
    }
    Dir.renameAbsolute(tmp_dir, final_dir, env.io) catch {
        if (had_existing) {
            Dir.renameAbsolute(old_dir, final_dir, env.io) catch {};
        }
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "RENAME_FAILED", "failed to atomically promote warm cache entry", false, "");
    };
    promoted = true;
    if (had_existing) {
        cow.removeSubtree(canon_warm_root, old_name) catch {};
    }

    if (env.json) {
        json_mod.writeOk(env.stdout, t_cmd, .{
            .node_id = node.node_id,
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
        }, &.{}) catch return .general_error;
    } else {
        env.stdout.print("warmed {s} -> {s} [key={s}, provenance={s}]\n", .{ node.name, final_dir, warm_key[0..12], warm_provenance }) catch return .general_error;
    }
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

    // Assert zero leaked barrier FDs in parent.
    for (0..pre_open.len) |i| {
        try std.testing.expectEqual(pre_open[i], isFdOpen(@intCast(i)));
    }

    const got = try Dir.cwd().readFileAlloc(io, out_path, gpa, .limited(4096));
    defer gpa.free(got);
    const expected = try std.fmt.allocPrint(gpa, "{s}|ok_value_42", .{tmp_abs});
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, got);
}

test "spawnWithLaunchBarrier rapid stress puts every child in its own pgrp with zero setpgid race" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("PATH", "/usr/bin:/bin");

    for (0..64) |_| {
        var diag: c_int = 0;
        const res = try spawnWithLaunchBarrier(gpa, io, .{
            .argv = &.{ "sh", "-c", "test \"$(ps -o pgid= -p $$ | tr -d ' ')\" = \"$$\"" },
            .cwd = tmp_abs,
            .env_map = &env_map,
            .install_signals = false,
            .diag_errno = &diag,
        });
        try std.testing.expectEqual(@as(c_int, 0), diag);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expect(res.child_pgid > 0);
    }
}
