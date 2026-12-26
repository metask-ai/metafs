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
    adapters: ?[]const []const u8 = null,
    rust: core.RustAdapterConfig = .{},
    build: core.BuildConfig = .{},
    seed_include: []const []const u8 = &.{},
    ephemeral_exclude: []const []const u8 = &.{},
};

pub const WarmManifest = struct {
    schema_version: u32 = 2,
    warm_key: []const u8,
    b0_tree_sha: []const u8,
    rustc_vv: []const u8,
    profile: []const u8,
    target_triple: ?[]const u8 = null,
    features: []const u8,
    effective_rustflags: []const u8,
    created_at_ms: i64,
};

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
                .adapters = .{
                    .enabled = eff_adapters,
                    .rust = pn.value.rust,
                },
                .paths = .{
                    .seed_include = pn.value.seed_include,
                    .ephemeral_exclude = pn.value.ephemeral_exclude,
                },
                .build = pn.value.build,
            },
            .enabled = enabled,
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
            .adapters = eff.enabled,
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
        const lease_mode: store.LeaseMode = if (args.no_slot) .unpooled else .pooled;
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
        active_child_pgid.store(0, .release);
        std.posix.sigaction(std.posix.SIG.INT, &prev_int, null);
        std.posix.sigaction(std.posix.SIG.TERM, &prev_term, null);
    };

    var child = std.process.spawn(env.io, .{
        .argv = built_argv.argv,
        .cwd = .{ .path = node.work_path },
        .environ_map = &child_env,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
        .pgid = 0,
    }) catch |err| {
        const msg = std.fmt.allocPrint(a, "failed to spawn '{s}': {s}", .{ built_argv.argv[0], @errorName(err) }) catch "failed to spawn child command";
        defer if (!std.mem.eql(u8, msg, "failed to spawn child command")) a.free(msg);
        return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "SPAWN_FAILED", msg, false, "check that command exists in PATH"));
    };

    if (child.id) |pid| {
        child_pgid = @intCast(pid);
        if (install_signals) {
            active_child_pgid.store(pid, .release);
        }
        if (acquired_opt) |slot| {
            const pgid_start_ms = store.getProcessStartTimeMs(child_pgid) orelse commands.nowMs(env.io);
            store.bindBuildSlotToChildPgid(env.io, &ctx.db, ctx.locks_dir, slot.slot_id, child_pgid, pgid_start_ms) catch {
                env.stderr.print("warning: failed to bind build slot {d} to child pgid {d}\n", .{ slot.slot_id, child_pgid }) catch {};
            };
        }
    }

    const term = child.wait(env.io) catch {
        return @intFromEnum(json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "WAIT_FAILED", "failed waiting for child process", false, ""));
    };
    if (install_signals) {
        active_child_pgid.store(0, .release);
    }

    return switch (term) {
        .exited => |c| c,
        .signal => |s| @intCast(@min(@as(u32, 255), 128 + @as(u32, @intCast(@intFromEnum(s))))),
        else => 1,
    };
}

/// Promotes a clean workspace's compiled Rust `target/` into the content-addressed
/// warm cache keyed by `adapter.computeRustWarmKeyV2` with `manifest.json`.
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

    const src_target = Dir.path.join(a, &.{ node.work_path, "target" }) catch return .general_error;
    defer a.free(src_target);
    const tgt_st = Dir.cwd().statFile(env.io, src_target, .{ .follow_symlinks = false }) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "TARGET_DIR_MISSING", "workspace target/ directory does not exist", false, "build the Rust workspace first with `metafs exec`");
    };
    if (tgt_st.kind != .directory) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "TARGET_DIR_MISSING", "workspace target path is not a directory", false, "");
    }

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
    };
    const cur_tree_sha = git.currentWorkTreeSha(a, env.io, g_env) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to compute workspace tree SHA", false, "");
    };
    if (!std.mem.eql(u8, &cur_tree_sha, &b0_tree_sha)) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "WARM_DIRTY_WORKSPACE", "workspace tracked tree differs from B0; warm cache requires a clean baseline workspace", false, "rollback to base or create a fresh workspace before running `metafs warm`");
    }

    const cargo_lock_path = Dir.path.join(a, &.{ node.work_path, "Cargo.lock" }) catch return .general_error;
    defer a.free(cargo_lock_path);
    const cargo_lock_bytes: ?[]u8 = Dir.cwd().readFileAlloc(env.io, cargo_lock_path, a, .limited(16 * 1024 * 1024)) catch null;
    defer if (cargo_lock_bytes) |b| a.free(b);

    const rustc_vv_owned = probeRustcVerboseVersion(a, env.io, env.environ_map);
    defer if (rustc_vv_owned) |v| a.free(v);
    const rustc_vv: []const u8 = rustc_vv_owned orelse "unknown";

    const effective_rustflags = adapter.extractEffectiveRustflags(a, env.environ_map) catch return .general_error;
    defer a.free(effective_rustflags);

    const warm_key = adapter.computeRustWarmKeyV2(.{
        .b0_tree_sha = &b0_tree_sha,
        .cargo_lock_bytes = cargo_lock_bytes,
        .rustc_vv = rustc_vv,
        .profile = args.profile,
        .target_triple = args.target_triple,
        .features = args.features_csv,
        .effective_rustflags = effective_rustflags,
    });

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
    const tmp_target = Dir.path.join(a, &.{ tmp_dir, "target" }) catch return .general_error;
    defer a.free(tmp_target);
    const final_dir = Dir.path.join(a, &.{ canon_warm_root, &warm_key }) catch return .general_error;
    defer a.free(final_dir);

    var promoted = false;
    defer if (!promoted) {
        cow.removeSubtree(canon_warm_root, tmp_name) catch {};
    };

    Dir.cwd().createDirPath(env.io, tmp_dir) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create temporary warm cache dir", false, "");
    };
    const empty_pol: core.CompiledPolicy = .{};
    const backend = cow.nativeBackend();
    _ = backend.cloneTree(a, src_target, tmp_target, &empty_pol) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to clone target/ into warm cache", false, "");
    };
    commands.stripIncrementalDirsUnderAbsPath(a, env.io, tmp_dir, "target");

    const now = commands.nowMs(env.io);
    const manifest: WarmManifest = .{
        .schema_version = 2,
        .warm_key = &warm_key,
        .b0_tree_sha = &b0_tree_sha,
        .rustc_vv = rustc_vv,
        .profile = args.profile,
        .target_triple = args.target_triple,
        .features = args.features_csv,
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
            .profile = args.profile,
            .target_triple = args.target_triple,
            .features = args.features_csv,
            .rustc_vv = rustc_vv,
            .effective_rustflags = effective_rustflags,
        }, &.{}) catch return .general_error;
    } else {
        env.stdout.print("warmed {s} -> {s} [key={s}]\n", .{ node.name, final_dir, warm_key[0..12] }) catch return .general_error;
    }
    return .ok;
}
