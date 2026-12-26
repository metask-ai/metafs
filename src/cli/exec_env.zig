//! M2 CLI handlers for `metafs env` and `metafs exec`, plus shared adapter/config helpers.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const adapter = @import("adapter");
const args_mod = @import("args.zig");
const json_mod = @import("json.zig");
const commands = @import("commands.zig");

const Io = std.Io;
const Dir = Io.Dir;

var active_child_pid: std.atomic.Value(std.posix.pid_t) = .init(0);

fn forwardSignalHandler(sig: std.posix.SIG) callconv(.c) void {
    const pid = active_child_pid.load(.acquire);
    if (pid > 0) {
        _ = std.c.kill(pid, sig);
    }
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

pub fn decodeDefaultAdaptersJson(allocator: std.mem.Allocator, raw_json: []const u8) ![][]u8 {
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

pub fn encodeAdaptersJson(allocator: std.mem.Allocator, ids: []const []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, ids, .{});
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
        return core.parseConfig(allocator, bytes) catch return error.InvalidConfig;
    }
    const default_path = try Dir.path.join(allocator, &.{ host_root, ".metafs.json" });
    defer allocator.free(default_path);
    const bytes = Dir.cwd().readFileAlloc(io, default_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(bytes);
    return core.parseConfig(allocator, bytes) catch return error.InvalidConfig;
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
    const stored = try decodeDefaultAdaptersJson(allocator, default_adapters_json);
    defer adapter.deinitAdapterIds(allocator, stored);
    if (stored.len > 0) {
        return adapter.resolveAdapters(allocator, io, host_root, stored, null);
    }
    return adapter.resolveAdapters(allocator, io, host_root, null, null);
}

fn resolveNodeAdapters(
    allocator: std.mem.Allocator,
    io: Io,
    repo: *const store.RepoRecord,
    cfg: *const core.MetafsConfig,
) ![][]u8 {
    return resolveAdaptersForRepo(allocator, io, repo.host_root_path, repo.default_adapters_json, cfg);
}

fn probeRustcVersion(allocator: std.mem.Allocator, io: Io, environ_map: *const std.process.Environ.Map) ?[]u8 {
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "rustc", "--version" },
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

pub fn probeRustcVersionForCreate(allocator: std.mem.Allocator, io: Io, environ_map: *const std.process.Environ.Map) ?[]u8 {
    return probeRustcVersion(allocator, io, environ_map);
}

fn joinCommandPreview(allocator: std.mem.Allocator, cmd: []const [:0]const u8) ![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    for (cmd, 0..) |part, i| {
        if (i > 0) try aw.writer.writeByte(' ');
        try aw.writer.writeAll(part);
    }
    return aw.toOwnedSlice();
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

    var parsed_cfg = loadMetafsConfig(a, env.io, ctx.repo.host_root_path, null) catch |err| switch (err) {
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json", false, ""),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to read .metafs.json", false, ""),
    };
    defer if (parsed_cfg) |*p| p.deinit();
    const cfg: core.MetafsConfig = if (parsed_cfg) |p| p.value else .{};

    const enabled = resolveNodeAdapters(a, env.io, &ctx.repo, &cfg) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter configured for repository", false, "");
    };
    defer adapter.deinitAdapterIds(a, enabled);

    const cache_root = ensureCacheRoot(a, env.io, ctx.metafs_home) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CACHE_DIR_FAILED", "failed to create METAFS_HOME/cache", false, "");
    };
    defer a.free(cache_root);

    const eph_dir = nodeEphemeralDir(a, ctx.metafs_home, ctx.repo.repo_id, node.node_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "out of memory", false, "");
    };
    defer a.free(eph_dir);

    const default_jobs = store.computeGlobalMaxJobs(store.probeHostResources(), cfg.build.mem_per_job_mb);
    const eff_jobs: u32 = args.jobs orelse if (cfg.build.max_jobs_per_ws > 0) @min(default_jobs, cfg.build.max_jobs_per_ws) else default_jobs;

    const actx: adapter.AdapterContext = .{
        .repo_root = ctx.repo.host_root_path,
        .work_dir = node.work_path,
        .ephemeral_dir = eph_dir,
        .cache_root = cache_root,
        .build_jobs = eff_jobs,
        .config = &cfg.adapters,
        .io = env.io,
        .environ_map = env.environ_map,
    };

    var plan = adapter.composeEnvPlan(a, env.io, &actx, enabled, env.environ_map, .{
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

    const eff_fmt: adapter.EnvFormat = if (env.json) .json else args.format;
    const formatted = adapter.formatEnv(a, plan.entries, eff_fmt) catch {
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
            .adapters = enabled,
            .build_jobs = eff_jobs,
            .missing_required_tools = plan.missing_required_tools,
            .env = parsed_map.value,
        }, plan.warnings) catch return .general_error;
    } else {
        env.stdout.writeAll(formatted) catch return .general_error;
        for (plan.warnings) |w| {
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

    var parsed_cfg = loadMetafsConfig(a, env.io, ctx.repo.host_root_path, null) catch |err| switch (err) {
        error.InvalidConfig => return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json", false, "")),
        else => return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to read .metafs.json", false, "")),
    };
    defer if (parsed_cfg) |*p| p.deinit();
    const cfg: core.MetafsConfig = if (parsed_cfg) |p| p.value else .{};

    const enabled = resolveNodeAdapters(a, env.io, &ctx.repo, &cfg) catch {
        return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter configured for repository", false, ""));
    };
    defer adapter.deinitAdapterIds(a, enabled);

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
            .config = &cfg.adapters,
            .io = env.io,
            .environ_map = env.environ_map,
        };
        var probe_plan = adapter.composeEnvPlan(a, env.io, &probe_ctx, enabled, env.environ_map, .{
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

    const cmd_preview = joinCommandPreview(a, args.cmd) catch return @intFromEnum(core.ExitCode.general_error);
    defer a.free(cmd_preview);

    // Acquire global build slot lease (unless --no-slot or --dry-run).
    var acquired_opt: ?store.AcquiredSlot = null;
    defer if (acquired_opt) |slot| {
        store.releaseBuildSlot(env.io, &ctx.db, ctx.locks_dir, slot.slot_id) catch {};
    };

    var granted_jobs: u32 = args.jobs orelse store.computeGlobalMaxJobs(store.probeHostResources(), cfg.build.mem_per_job_mb);
    if (!args.no_slot and !env.dry_run) {
        const primary_adapter: []const u8 = if (enabled.len > 0) enabled[0] else "generic";
        const timeout_ms = std.math.mul(u64, args.slot_wait_timeout_s, 1000) catch std.math.maxInt(u64);
        const slot = store.acquireBuildSlot(a, env.io, &ctx.db, ctx.locks_dir, .{
            .node_id = node.node_id,
            .adapter = primary_adapter,
            .requested_jobs = args.jobs,
            .mem_per_job_mb = cfg.build.mem_per_job_mb,
            .max_jobs_per_ws = cfg.build.max_jobs_per_ws,
            .timeout_ms = timeout_ms,
            .command = cmd_preview,
        }) catch |err| switch (err) {
            error.SlotTimeout => return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .slot_timeout, t_cmd, "SLOT_TIMEOUT", "timed out waiting for global build slot", true, "retry or pass --slot-wait-timeout / --no-slot")),
            else => return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "SLOT_ACQUIRE_FAILED", "failed to acquire build slot lease", true, "run `metafs doctor --repair`")),
        };
        acquired_opt = slot;
        granted_jobs = slot.jobs_granted;
    }

    const actx: adapter.AdapterContext = .{
        .repo_root = ctx.repo.host_root_path,
        .work_dir = node.work_path,
        .ephemeral_dir = eph_dir,
        .cache_root = cache_root,
        .build_jobs = granted_jobs,
        .config = &cfg.adapters,
        .io = env.io,
        .environ_map = env.environ_map,
    };
    var plan = adapter.composeEnvPlan(a, env.io, &actx, enabled, env.environ_map, .{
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

    if (env.dry_run) {
        if (env.json) {
            json_mod.writeOk(env.stdout, t_cmd, .{
                .node_id = node.node_id,
                .dry_run = true,
                .build_jobs = granted_jobs,
                .no_slot = args.no_slot,
                .command = cmd_preview,
            }, plan.warnings) catch return @intFromEnum(core.ExitCode.general_error);
        } else {
            env.stdout.print("dry-run exec {s} [jobs={d}, no_slot={}]: {s}\n", .{
                node.name, granted_jobs, args.no_slot, cmd_preview,
            }) catch return @intFromEnum(core.ExitCode.general_error);
        }
        return 0;
    }

    for (plan.warnings) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }

    var child_env = env.environ_map.clone(a) catch return @intFromEnum(core.ExitCode.general_error);
    defer child_env.deinit();
    for (plan.entries) |entry| {
        child_env.put(entry.key, entry.value) catch return @intFromEnum(core.ExitCode.general_error);
    }

    var argv_buf = a.alloc([]const u8, args.cmd.len) catch return @intFromEnum(core.ExitCode.general_error);
    defer a.free(argv_buf);
    for (args.cmd, 0..) |c, i| argv_buf[i] = c;

    var prev_int: std.posix.Sigaction = undefined;
    var prev_term: std.posix.Sigaction = undefined;
    const install_signals = !builtin.is_test;
    if (install_signals) {
        const sa: std.posix.Sigaction = .{
            .handler = .{ .handler = forwardSignalHandler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.INT, &sa, &prev_int);
        std.posix.sigaction(std.posix.SIG.TERM, &sa, &prev_term);
    }
    defer if (install_signals) {
        active_child_pid.store(0, .release);
        std.posix.sigaction(std.posix.SIG.INT, &prev_int, null);
        std.posix.sigaction(std.posix.SIG.TERM, &prev_term, null);
    };

    var child = std.process.spawn(env.io, .{
        .argv = argv_buf,
        .cwd = .{ .path = node.work_path },
        .environ_map = &child_env,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| {
        const msg = std.fmt.allocPrint(a, "failed to spawn '{s}': {s}", .{ argv_buf[0], @errorName(err) }) catch "failed to spawn child command";
        defer if (!std.mem.eql(u8, msg, "failed to spawn child command")) a.free(msg);
        return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "SPAWN_FAILED", msg, false, "check that command exists in PATH"));
    };

    if (install_signals) {
        if (child.id) |pid| {
            active_child_pid.store(pid, .release);
        }
    }

    const term = child.wait(env.io) catch {
        return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "WAIT_FAILED", "failed waiting for child process", false, ""));
    };
    if (install_signals) {
        active_child_pid.store(0, .release);
    }

    return switch (term) {
        .exited => |c| c,
        .signal => |s| @intCast(@min(@as(u32, 255), 128 + @as(u32, @intCast(@intFromEnum(s))))),
        else => 1,
    };
}
