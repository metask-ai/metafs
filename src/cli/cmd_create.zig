//! CLI v2 `create` and `fork` command handlers with live-tree clone, snapshot checkout, seeds, and slot/binding materialization.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const args_mod = @import("args.zig");
const json_mod = @import("json.zig");
const exec_env = @import("exec_env.zig");
const warm_cache = @import("warm_cache.zig");
const git_shim = @import("git_shim.zig");
const bindings_cli = @import("bindings.zig");
const commands = @import("commands.zig");

const Io = std.Io;
const Dir = Io.Dir;
const cmd_ctx = @import("cmd_ctx.zig");
const cmd_fs = @import("cmd_fs.zig");
const cmd_snap_restore = @import("cmd_snap_restore.zig");
const cmd_step_log = @import("cmd_step_log.zig");

const ExecEnv = cmd_ctx.ExecEnv;
const RepoCtx = cmd_ctx.RepoCtx;
const ResultOrExit = cmd_ctx.ResultOrExit;
const SnapshotResolution = cmd_ctx.SnapshotResolution;
const copyIndexViaCow = cmd_ctx.copyIndexViaCow;
const currentPid = cmd_ctx.currentPid;
const emitDeletedHintOrNotFound = cmd_ctx.emitDeletedHintOrNotFound;
const flattenPoolItemToSlots = cmd_ctx.flattenPoolItemToSlots;
const freeOwnedStrs = cmd_ctx.freeOwnedStrs;
const hydrateWs = cmd_ctx.hydrateWs;
const loadNodeEphemeralExcludes = cmd_ctx.loadNodeEphemeralExcludes;
const loadOptionalHostResourcesConfig = cmd_ctx.loadOptionalHostResourcesConfig;
const makeGitEnv = cmd_ctx.makeGitEnv;
const nowMs = cmd_ctx.nowMs;
const openRepoContextOrErr = cmd_ctx.openRepoContextOrErr;
const ownStr = cmd_ctx.ownStr;
const realPathOwned = cmd_ctx.realPathOwned;
const refreshRoGitDirLocked = cmd_ctx.refreshRoGitDirLocked;
const resolveParsedSnapshotOrErr = cmd_ctx.resolveParsedSnapshotOrErr;
const resolveParsedTargetPreferWs = cmd_ctx.resolveParsedTargetPreferWs;
const resolveParsedTreeOrErr = cmd_ctx.resolveParsedTreeOrErr;
const resolveTreeTargetOrErr = cmd_ctx.resolveTreeTargetOrErr;
const serializeCreateBaseFrozen = cmd_ctx.serializeCreateBaseFrozen;
const serializeCreateCloneTree = cmd_ctx.serializeCreateCloneTree;
const serializeSlotsKvJson = cmd_ctx.serializeSlotsKvJson;
const LoadedPolicy = cmd_fs.LoadedPolicy;
const PolicySkipCtx = cmd_fs.PolicySkipCtx;
const checkMinFreeDiskSpace = cmd_fs.checkMinFreeDiskSpace;
const cleanupPartialNodeDir = cmd_fs.cleanupPartialNodeDir;
const computeTempTreeShaOfHost = cmd_fs.computeTempTreeShaOfHost;
const convertSeedInputs = cmd_fs.convertSeedInputs;
const copySymlinkNoFollow = cmd_fs.copySymlinkNoFollow;
const ensureSafeSubdirParentNoFollow = cmd_fs.ensureSafeSubdirParentNoFollow;
const formatNestedGitHint = cmd_fs.formatNestedGitHint;
const freeResolvedDirs = cmd_fs.freeResolvedDirs;
const hasActiveEphemeralRule = cmd_fs.hasActiveEphemeralRule;
const isPathSameOrInside = cmd_fs.isPathSameOrInside;
const loadComposedPolicy = cmd_fs.loadComposedPolicy;
const openOrCreateParentDirNoFollow = cmd_fs.openOrCreateParentDirNoFollow;
const openSubdirNoFollow = cmd_fs.openSubdirNoFollow;
const optStrEql = cmd_fs.optStrEql;
const probeHostDirtyViaStatus = cmd_fs.probeHostDirtyViaStatus;
const reconcilePolicyRulesForOrigin = cmd_fs.reconcilePolicyRulesForOrigin;
const reconcilePolicyWithTrackedFiles = cmd_fs.reconcilePolicyWithTrackedFiles;
const resolveEphemeralDirs = cmd_fs.resolveEphemeralDirs;
const setPolicySeedMode = cmd_fs.setPolicySeedMode;
const skipDirByPolicy = cmd_fs.skipDirByPolicy;
const validateSafeRelPath = cmd_fs.validateSafeRelPath;
const writeMetadataNeverIndex = cmd_fs.writeMetadataNeverIndex;
const snapWorkspaceLocked = cmd_snap_restore.snapWorkspaceLocked;

fn listWorkspaceIgnoredDirs(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    work_path: []const u8,
    index_path: []const u8,
    environ_map: *const std.process.Environ.Map,
) ![][]u8 {
    if (index_path.len == 0) {
        return git.listIgnoredDirs(allocator, io, work_path, git_dir, environ_map);
    }
    const g_env = makeGitEnv(git_dir, work_path, index_path, environ_map, &.{});
    var res = try git.runExtGit(
        allocator,
        io,
        g_env,
        &.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z" },
        true,
    );
    defer res.deinit(allocator);
    if (res.exit_code != 0) return error.GitFailed;

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    var it = std.mem.splitScalar(u8, res.stdout, 0);
    while (it.next()) |raw| {
        if (raw.len == 0 or raw[raw.len - 1] != '/') continue;
        const normalized = git.runner.normalizeRelPath(raw);
        if (normalized.len == 0) continue;
        const copy = try allocator.dupe(u8, normalized);
        errdefer allocator.free(copy);
        try out.append(allocator, copy);
    }
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Command: create & fork sugar
// ---------------------------------------------------------------------------

const CreateData = struct {
    node_id: []const u8,
    name: []const u8,
    state: []const u8,
    backend_used: []const u8,
    work_path: []const u8,
    base_commit_sha: []const u8,
    cursor_commit_sha: []const u8,
    public_base_sha: ?[]const u8,
    origin_commit_sha: ?[]const u8,
    origin_kind: []const u8,
    origin_source_node_id: ?[]const u8,
    origin_source_name: ?[]const u8,
    next_seq: i64,
    born_dirty: bool,
    host_dirty_state: []const u8,
    seed_source: ?[]const u8,
    seed_files_count: usize,
    copied_build_dirs: []const []const u8,
    warm_cache: []const warm_cache.WarmDirSeedStatus = &.{},
    bindings: bindings_cli.BindingsJsonView,
    duration_ms: i64,
};

pub fn cmdFork(env: ExecEnv, args: args_mod.ForkArgs) core.ExitCode {
    return cmdCreateWithLabel(env, .{
        .name = args.new_name,
        .from = args.src,
        .seeds = args.seeds,
        .no_snap_source = args.no_snap_source,
        .require_clean = args.require_clean,
        .copy_build_cache = args.copy_build_cache,
        .config_path = args.config_path,
        .excludes = args.excludes,
        .allow_cross_fs_copy = args.allow_cross_fs_copy,
    }, "fork");
}

pub fn cmdCreate(env: ExecEnv, args: args_mod.CreateArgs) core.ExitCode {
    return cmdCreateWithLabel(env, args, "create");
}

const CreateOriginKind = enum {
    host_tree,
    ws_tree,
    snapshot,
};

const ResolvedSeedSpec = union(enum) {
    none,
    host,
    workspace: store.WorkspaceRecord,

    fn deinit(self: *ResolvedSeedSpec, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .workspace => |*ws| ws.deinit(allocator),
            else => {},
        }
    }

    fn label(self: *const ResolvedSeedSpec) []const u8 {
        return switch (self.*) {
            .none => "none",
            .host => "host",
            .workspace => |*ws| ws.name,
        };
    }
};

fn subPolicyForPrefix(
    allocator: std.mem.Allocator,
    parent: *const core.CompiledPolicy,
    prefix: []const u8,
) ![]core.PolicyRule {
    const norm_prefix = git.runner.normalizeRelPath(prefix);
    if (norm_prefix.len == 0) {
        return try allocator.dupe(core.PolicyRule, parent.rules);
    }
    var out: std.ArrayList(core.PolicyRule) = .empty;
    errdefer out.deinit(allocator);
    for (parent.rules) |r| {
        const norm_pat = git.runner.normalizeRelPath(r.rel_pattern);
        if (std.mem.startsWith(u8, norm_pat, "**/")) {
            try out.append(allocator, r);
        } else if (norm_pat.len > norm_prefix.len + 1 and
            std.mem.startsWith(u8, norm_pat, norm_prefix) and
            norm_pat[norm_prefix.len] == '/')
        {
            var sub_rule = r;
            sub_rule.rel_pattern = norm_pat[norm_prefix.len + 1 ..];
            try out.append(allocator, sub_rule);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn collectWsNestedGitExcludes(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    work_path: []const u8,
    index_path: []const u8,
    environ_map: *const std.process.Environ.Map,
    out: *std.ArrayList([]u8),
) void {
    const ws_ign = listWorkspaceIgnoredDirs(allocator, io, git_dir, work_path, index_path, environ_map) catch return;
    defer git.freeStringSlice(allocator, ws_ign);
    if (ws_ign.len == 0) return;
    const auto_excl = git.collectIgnoredNestedGitPaths(allocator, io, work_path, git_dir, ws_ign, environ_map) catch return;
    defer git.freeStringSlice(allocator, auto_excl);
    for (auto_excl) |p| {
        const dup = allocator.dupe(u8, p) catch continue;
        out.append(allocator, dup) catch allocator.free(dup);
    }
}

fn copySeedsFromLiveTree(
    allocator: std.mem.Allocator,
    io: Io,
    backend: cow.CowBackend,
    compiled: *const core.CompiledPolicy,
    src_work_path: []const u8,
    dst_work_path: []const u8,
    src_seeds: []const store.SeedEntryRecord,
    seed_label: []const u8,
    actual_backend_used: *core.BackendUsed,
    seed_records_out: *std.ArrayList(store.SeedEntryInput),
    warnings: *std.ArrayList([]u8),
) !void {
    var dst_work_dir = try Dir.cwd().openDir(io, dst_work_path, .{ .follow_symlinks = false });
    defer dst_work_dir.close(io);

    for (src_seeds) |ps| {
        if (git.isBuiltinReservedSeedPath(git.runner.normalizeRelPath(ps.rel_path))) {
            continue;
        }
        if (cow.policy.isExcluded(ps.rel_path, compiled)) {
            continue;
        }
        if (!validateSafeRelPath(ps.rel_path)) {
            const msg = std.fmt.allocPrint(allocator, "seed copy skipped unsafe rel_path '{s}'", .{ps.rel_path}) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        }
        const src_item = Dir.path.join(allocator, &.{ src_work_path, ps.rel_path }) catch continue;
        defer allocator.free(src_item);
        const dst_item = Dir.path.join(allocator, &.{ dst_work_path, ps.rel_path }) catch continue;
        defer allocator.free(dst_item);

        const st = Dir.cwd().statFile(io, src_item, .{ .follow_symlinks = false }) catch |err| {
            const msg = std.fmt.allocPrint(allocator, "seed '{s}' unavailable in {s}: {s}", .{ ps.rel_path, seed_label, @errorName(err) }) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        };
        var dparent_h = openOrCreateParentDirNoFollow(io, dst_work_dir, ps.rel_path) catch |err| {
            const msg = std.fmt.allocPrint(allocator, "seed parent dir unsafe/failed for '{s}': {s}", .{ ps.rel_path, @errorName(err) }) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        };
        defer if (dparent_h.owned) dparent_h.dir.close(io);
        const copy_res: anyerror!void = switch (st.kind) {
            .file => cow.cloneFilePreserveMtime(src_item, dst_item),
            .sym_link => copySymlinkNoFollow(allocator, io, src_item, dst_item),
            .directory => blk: {
                const sub_rules = subPolicyForPrefix(allocator, compiled, ps.rel_path) catch |e| break :blk e;
                defer allocator.free(sub_rules);
                const sub_compiled: core.CompiledPolicy = .{ .rules = sub_rules };
                const seed_report = backend.cloneTree(allocator, src_item, dst_item, &sub_compiled) catch |e| break :blk e;
                if (seed_report.backend == .copy_fallback) {
                    actual_backend_used.* = .copy_fallback;
                }
                break :blk {};
            },
            else => error.UnsupportedSeedKind,
        };
        copy_res catch |err| {
            const msg = std.fmt.allocPrint(allocator, "seed copy failed for '{s}': {s}", .{ ps.rel_path, @errorName(err) }) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        };
        try seed_records_out.append(allocator, .{
            .rel_path = ps.rel_path,
            .origin = .parent_inherited,
            .entry_kind = ps.entry_kind,
            .size_bytes = ps.size_bytes,
            .mtime_ns = ps.mtime_ns,
            .mode = ps.mode,
            .sha256 = ps.sha256,
        });
    }
}

fn copySeedsFromWorkspace(
    allocator: std.mem.Allocator,
    io: Io,
    backend: cow.CowBackend,
    base_rules: []const core.PolicyRule,
    git_dir: []const u8,
    seed_ws: *const store.WorkspaceRecord,
    dst_work_path: []const u8,
    src_seeds: []const store.SeedEntryRecord,
    environ_map: *const std.process.Environ.Map,
    actual_backend_used: *core.BackendUsed,
    seed_records_out: *std.ArrayList(store.SeedEntryInput),
    warnings: *std.ArrayList([]u8),
) !void {
    var ws_nested_excl: std.ArrayList([]u8) = .empty;
    defer {
        for (ws_nested_excl.items) |p| allocator.free(p);
        ws_nested_excl.deinit(allocator);
    }
    collectWsNestedGitExcludes(allocator, io, git_dir, seed_ws.work_path, seed_ws.index_path, environ_map, &ws_nested_excl);

    var seed_rules: std.ArrayList(core.PolicyRule) = .empty;
    defer seed_rules.deinit(allocator);
    try seed_rules.appendSlice(allocator, base_rules);
    for (ws_nested_excl.items) |p| {
        try seed_rules.append(allocator, .{
            .rel_pattern = p,
            .policy = .excluded_git,
            .source_rule = "builtin:nested_git",
            .placement = .in_work_tree,
            .seed_mode = .empty,
        });
    }
    const seed_compiled: core.CompiledPolicy = .{ .rules = seed_rules.items };
    try copySeedsFromLiveTree(allocator, io, backend, &seed_compiled, seed_ws.work_path, dst_work_path, src_seeds, seed_ws.name, actual_backend_used, seed_records_out, warnings);
}

fn copyBuildCacheDirs(
    allocator: std.mem.Allocator,
    io: Io,
    backend: cow.CowBackend,
    src_work_path: []const u8,
    dst_work_path: []const u8,
    policy_entries: []store.PolicyEntryInput,
    warm_dirs: []const core.WarmDirConfig,
    actual_backend_used: *core.BackendUsed,
    copied_build_dirs: *std.ArrayList([]u8),
    warnings: *std.ArrayList([]u8),
) void {
    var src_work_dir = Dir.cwd().openDir(io, src_work_path, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer src_work_dir.close(io);
    var dst_work_dir = Dir.cwd().openDir(io, dst_work_path, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dst_work_dir.close(io);

    for (policy_entries) |*pe| {
        if (pe.policy != .ephemeral or pe.placement != .in_work_tree) continue;
        const resolved = resolveEphemeralDirs(allocator, io, src_work_dir, pe.rel_path, warnings) catch continue;
        defer freeResolvedDirs(allocator, resolved);
        var cloned_any = false;
        for (resolved) |rel| {
            var src_dir_handle = openSubdirNoFollow(io, src_work_dir, rel) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => {
                    const msg = std.fmt.allocPrint(allocator, "copy-build-cache skipped '{s}': {s}", .{ rel, @errorName(err) }) catch continue;
                    warnings.append(allocator, msg) catch allocator.free(msg);
                    continue;
                },
            };
            defer src_dir_handle.close(io);
            var dst_parent_h = ensureSafeSubdirParentNoFollow(io, dst_work_dir, rel) catch |err| {
                const msg = std.fmt.allocPrint(allocator, "copy-build-cache skipped '{s}': unsafe target parent ({s})", .{ rel, @errorName(err) }) catch continue;
                warnings.append(allocator, msg) catch allocator.free(msg);
                continue;
            };
            defer if (dst_parent_h.owned) dst_parent_h.dir.close(io);
            var ex_rules: std.ArrayList(core.PolicyRule) = .empty;
            defer ex_rules.deinit(allocator);
            const rel_norm = core.normalizeConfigRelPath(rel);
            for (warm_dirs) |wd| {
                if (std.mem.eql(u8, core.normalizeConfigRelPath(wd.path), rel_norm)) {
                    for (wd.exclude) |ex| {
                        const ex_norm = core.normalizeConfigRelPath(ex);
                        if (ex_norm.len == 0) continue;
                        ex_rules.append(allocator, .{
                            .rel_pattern = ex_norm,
                            .policy = .ephemeral,
                            .source_rule = "config:warm_dirs.exclude",
                        }) catch {};
                    }
                    break;
                }
            }
            const dir_pol: core.CompiledPolicy = .{ .rules = ex_rules.items };
            const cache_report = backend.cloneTreeAt(allocator, src_dir_handle.handle, dst_parent_h.dir.handle, Dir.path.basename(rel), &dir_pol) catch |err| {
                const msg = std.fmt.allocPrint(allocator, "copy-build-cache skipped '{s}': {s}", .{ rel, @errorName(err) }) catch continue;
                warnings.append(allocator, msg) catch allocator.free(msg);
                continue;
            };
            if (cache_report.backend == .copy_fallback) {
                actual_backend_used.* = .copy_fallback;
            }
            cloned_any = true;
            if (allocator.dupe(u8, rel)) |d| {
                copied_build_dirs.append(allocator, d) catch allocator.free(d);
            } else |_| {}
        }
        if (cloned_any) pe.seed_mode = .cow_from_parent;
    }
}

fn removeClonedIgnoredEntries(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    work_path: []const u8,
    index_path: []const u8,
    ephemeral_patterns: []const []const u8,
    environ_map: *const std.process.Environ.Map,
    canon_ws_root: []const u8,
    node_id: []const u8,
    warnings: *std.ArrayList([]u8),
) !void {
    const g_env = makeGitEnv(git_dir, work_path, index_path, environ_map, &.{});
    var res = try git.runExtGit(
        allocator,
        io,
        g_env,
        &.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z" },
        true,
    );
    defer res.deinit(allocator);
    if (res.exit_code != 0) return error.GitFailed;

    var it = std.mem.splitScalar(u8, res.stdout, 0);
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        const norm = git.runner.normalizeRelPath(raw);
        if (!validateSafeRelPath(norm)) continue;
        if (git.isBuiltinReservedSeedPath(norm)) continue;
        if (git.matchesAnyPattern(norm, ephemeral_patterns)) continue;
        const rel = std.fmt.allocPrint(allocator, "{s}/work/{s}", .{ node_id, norm }) catch continue;
        defer allocator.free(rel);
        cow.removeSubtree(canon_ws_root, rel) catch |err| switch (err) {
            error.NotFound => {},
            else => {
                const msg = std.fmt.allocPrint(allocator, "failed to remove inherited ignored entry '{s}': {s}", .{ norm, @errorName(err) }) catch continue;
                warnings.append(allocator, msg) catch allocator.free(msg);
            },
        };
    }
}

fn copyHostIgnoredSeeds(
    allocator: std.mem.Allocator,
    io: Io,
    clone_backend: cow.CowBackend,
    compiled: *const core.CompiledPolicy,
    host_root: []const u8,
    git_dir: []const u8,
    work_path: []const u8,
    seed_include: []const []const u8,
    ephemeral_patterns: []const []const u8,
    environ_map: *const std.process.Environ.Map,
    actual_backend_used: *core.BackendUsed,
    seed_inputs_owned: *std.ArrayList(store.SeedEntryInput),
    host_seeds_out: *?[]git.SeedEntry,
    warnings: *std.ArrayList([]u8),
) !void {
    const host_idx = try Dir.path.join(allocator, &.{ git_dir, "index" });
    defer allocator.free(host_idx);
    const host_env = makeGitEnv(git_dir, host_root, host_idx, environ_map, ephemeral_patterns);
    const entries = try git.scanIgnoredSeeds(allocator, io, host_env, seed_include, ephemeral_patterns);
    host_seeds_out.* = entries;

    var dwd = try Dir.cwd().openDir(io, work_path, .{ .follow_symlinks = false });
    defer dwd.close(io);

    for (entries) |*e| {
        if (git.isBuiltinReservedSeedPath(git.runner.normalizeRelPath(e.rel_path))) {
            continue;
        }
        if (!validateSafeRelPath(e.rel_path)) {
            const msg = std.fmt.allocPrint(allocator, "seed copy skipped unsafe rel_path '{s}'", .{e.rel_path}) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        }
        const si = Dir.path.join(allocator, &.{ host_root, e.rel_path }) catch continue;
        defer allocator.free(si);
        const di = Dir.path.join(allocator, &.{ work_path, e.rel_path }) catch continue;
        defer allocator.free(di);
        var dph = openOrCreateParentDirNoFollow(io, dwd, e.rel_path) catch |err| {
            const msg = std.fmt.allocPrint(allocator, "seed parent dir unsafe/failed for '{s}': {s}", .{ e.rel_path, @errorName(err) }) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        };
        defer if (dph.owned) dph.dir.close(io);
        const copy_res: anyerror!void = switch (e.entry_kind) {
            .file => cow.cloneFilePreserveMtime(si, di),
            .symlink => copySymlinkNoFollow(allocator, io, si, di),
            .dir => blk: {
                const sub_rules = subPolicyForPrefix(allocator, compiled, e.rel_path) catch |ce| break :blk ce;
                defer allocator.free(sub_rules);
                const sub_compiled: core.CompiledPolicy = .{ .rules = sub_rules };
                const seed_report = clone_backend.cloneTree(allocator, si, di, &sub_compiled) catch |ce| break :blk ce;
                if (seed_report.backend == .copy_fallback) {
                    actual_backend_used.* = .copy_fallback;
                }
                break :blk {};
            },
        };
        copy_res catch |err| {
            const msg = std.fmt.allocPrint(allocator, "seed copy failed for '{s}': {s}", .{ e.rel_path, @errorName(err) }) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        };
        const mtime_clamped: i64 = @intCast(std.math.clamp(e.mtime_ns, std.math.minInt(i64), std.math.maxInt(i64)));
        try seed_inputs_owned.append(allocator, .{
            .rel_path = e.rel_path,
            .origin = .host_ignored,
            .entry_kind = e.entry_kind,
            .size_bytes = if (e.size_bytes) |sz| @intCast(sz) else null,
            .mtime_ns = mtime_clamped,
            .mode = @intCast(e.mode),
            .sha256 = if (e.sha256) |*h| h[0..] else null,
        });
    }
}

pub const OriginWalkResult = struct {
    public_base_sha: ?[40]u8 = null,
    saw_dirty_base: bool = false,
};

fn isDirtyMeta(meta: *const git.CommitMeta) bool {
    return meta.host_dirty or
        meta.born_dirty or
        (meta.kind != null and std.mem.eql(u8, meta.kind.?, "base"));
}

fn nextOriginOrParent(meta: *const git.CommitMeta) ?[40]u8 {
    if (meta.origin_sha) |o| return o;
    if (meta.parent_shas.len > 0) return meta.parent_shas[0];
    return null;
}

pub fn walkNonPrivateOriginSha(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    start_meta: *const git.CommitMeta,
    environ_map: *const std.process.Environ.Map,
) OriginWalkResult {
    var result: OriginWalkResult = .{
        .saw_dirty_base = isDirtyMeta(start_meta),
    };
    // O(1) fast path: commits written with MetaFS-Public-Base need zero history walks.
    if (start_meta.public_base_sha) |pbs| {
        result.public_base_sha = pbs;
        return result;
    }
    var cur_opt: ?[40]u8 = nextOriginOrParent(start_meta);
    var visited: [64][40]u8 = undefined;
    var visited_len: usize = 0;

    while (cur_opt) |cur| {
        if (visited_len >= visited.len) break;
        var seen = false;
        for (visited[0..visited_len]) |v| {
            if (std.mem.eql(u8, &v, &cur)) {
                seen = true;
                break;
            }
        }
        if (seen) break;
        visited[visited_len] = cur;
        visited_len += 1;

        var meta = git.readCommitTrailers(allocator, io, git_dir, cur, environ_map) catch break;
        defer meta.deinit(allocator);
        if (!meta.has_metafs_node_trailer) {
            result.public_base_sha = cur;
            break;
        }
        if (isDirtyMeta(&meta)) {
            result.saw_dirty_base = true;
        }
        if (meta.public_base_sha) |pbs| {
            result.public_base_sha = pbs;
            break;
        }
        cur_opt = nextOriginOrParent(&meta);
    }
    return result;
}

const SnapshotInheritance = struct {
    public_base_sha: ?[40]u8,
    host_dirty_state: core.HostDirtyState,
    is_private_snapshot: bool,
};

fn resolveSnapshotInheritance(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *RepoCtx,
    sr: *const SnapshotResolution,
    environ_map: *const std.process.Environ.Map,
) !SnapshotInheritance {
    var meta = try git.readCommitTrailers(allocator, io, ctx.repo.git_dir_path, sr.sha, environ_map);
    defer meta.deinit(allocator);

    const is_private = meta.has_metafs_node_trailer;
    const lookup_nid: ?[]const u8 = sr.source_node_id orelse meta.node_id;
    if (lookup_nid) |sid| {
        if (try store.getWorkspaceById(allocator, &ctx.db, sid)) |ws_val| {
            var src_ws = ws_val;
            defer src_ws.deinit(allocator);
            var pub_base: ?[40]u8 = if (src_ws.public_base_sha) |pbs| git.parseShaHex(pbs) else null;
            if (pub_base == null) {
                if (git.parseShaHex(src_ws.base_commit_sha)) |bsha| {
                    if (!is_private or !std.mem.eql(u8, &bsha, &sr.sha)) {
                        pub_base = bsha;
                    }
                }
            }
            if (pub_base == null and is_private) {
                pub_base = walkNonPrivateOriginSha(allocator, io, ctx.repo.git_dir_path, &meta, environ_map).public_base_sha;
            }
            // Never set public_base_sha to a private MetaFS snapshot commit itself.
            if (is_private and pub_base != null and std.mem.eql(u8, &pub_base.?, &sr.sha)) {
                pub_base = walkNonPrivateOriginSha(allocator, io, ctx.repo.git_dir_path, &meta, environ_map).public_base_sha;
            }
            return .{
                .public_base_sha = pub_base,
                .host_dirty_state = src_ws.host_dirty_state,
                .is_private_snapshot = is_private,
            };
        }
    }

    if (!is_private) {
        return .{
            .public_base_sha = sr.sha,
            .host_dirty_state = .clean,
            .is_private_snapshot = false,
        };
    }

    const walk = walkNonPrivateOriginSha(allocator, io, ctx.repo.git_dir_path, &meta, environ_map);
    return .{
        .public_base_sha = walk.public_base_sha,
        .host_dirty_state = if (walk.saw_dirty_base) .dirty else .clean,
        .is_private_snapshot = true,
    };
}

fn resolveCreateSeedSpec(
    a: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    args: args_mod.CreateArgs,
    t_cmd: []const u8,
    origin_kind_internal: CreateOriginKind,
    src_ws_opt: *const ?store.WorkspaceRecord,
    snap_res_opt: *const ?SnapshotResolution,
) ResultOrExit(ResolvedSeedSpec) {
    // Strict --seeds policy (Path B; zero silent ancestor/host fallback!).
    var seed_spec: ResolvedSeedSpec = .none;
    var returned_ok = false;
    defer if (!returned_ok) seed_spec.deinit(a);
    if (origin_kind_internal == .snapshot) {
        const sr = &snap_res_opt.*.?;
        if (args.seeds) |raw_seeds| {
            if (std.mem.eql(u8, raw_seeds, "none")) {
                seed_spec = .none;
            } else {
                const rt = switch (resolveTreeTargetOrErr(a, env, ctx, t_cmd, raw_seeds, true)) {
                    .ok => |r| r,
                    .exit_code => |code| return .{ .exit_code = code },
                };
                switch (rt) {
                    .host => seed_spec = .host,
                    .workspace => |ws| seed_spec = .{ .workspace = ws },
                }
            }
        } else if (sr.requires_explicit_seeds) {
            return .{ .exit_code = json_mod.emitError(
                env.stdout,
                env.stderr,
                env.json,
                .usage_or_config,
                t_cmd,
                "SEEDS_FLAG_REQUIRED",
                "creating from pin:<name> or <sha> requires explicit --seeds <tree>|none",
                false,
                "pass --seeds host, --seeds <ws>, or --seeds none",
            ) };
        } else if (sr.is_host_rev) {
            seed_spec = .host;
        } else if (sr.source_node_id) |sid| {
            const ws_opt = store.getWorkspaceById(a, &ctx.db, sid) catch {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to resolve default seed source workspace", false, "") };
            };
            if (ws_opt) |ws_val| {
                var ws = ws_val;
                hydrateWs(a, ctx.repo_store, &ws);
                seed_spec = .{ .workspace = ws };
            } else {
                return .{ .exit_code = emitDeletedHintOrNotFound(a, env, ctx, t_cmd, "SEED_SOURCE_DELETED", sr.source_name orelse sid, true) };
            }
        } else {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "SEEDS_FLAG_REQUIRED", "explicit --seeds <tree>|none required", false, "pass --seeds host, --seeds <ws>, or --seeds none") };
        }
    } else if (args.seeds) |raw_seeds| {
        if (std.mem.eql(u8, raw_seeds, "none")) {
            seed_spec = .none;
        } else {
            const rt = switch (resolveTreeTargetOrErr(a, env, ctx, t_cmd, raw_seeds, true)) {
                .ok => |r| r,
                .exit_code => |code| return .{ .exit_code = code },
            };
            switch (rt) {
                .host => seed_spec = .host,
                .workspace => |ws| seed_spec = .{ .workspace = ws },
            }
        }
    } else if (origin_kind_internal == .host_tree) {
        seed_spec = .host;
    } else {
        // Default seed source for live <ws> is that <ws>.
        const ws_copy = store.getWorkspaceById(a, &ctx.db, src_ws_opt.*.?.node_id) catch {
            return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to resolve default seed source workspace", false, "") };
        };
        var ws_hydrated = ws_copy orelse return .{ .exit_code = emitDeletedHintOrNotFound(a, env, ctx, t_cmd, "SEED_SOURCE_DELETED", src_ws_opt.*.?.name, true) };
        hydrateWs(a, ctx.repo_store, &ws_hydrated);
        seed_spec = .{ .workspace = ws_hydrated };
    }
    if (seed_spec == .workspace and seed_spec.workspace.state != .ready) {
        return .{ .exit_code = cmd_ctx.emitWorkspaceNotReadyError(a, env, t_cmd, env.dry_run, "seed source workspace", seed_spec.workspace.name, seed_spec.workspace.state) };
    }

    returned_ok = true;
    return .{ .ok = seed_spec };
}

fn checkSourceNestedGit(
    a: std.mem.Allocator,
    env: ExecEnv,
    ctx: *const RepoCtx,
    t_cmd: []const u8,
    origin_kind_internal: CreateOriginKind,
    probe_src: []const u8,
    src_ws_opt: *const ?store.WorkspaceRecord,
    policy: *const LoadedPolicy,
    src_nested_git_excludes: *std.ArrayList([]u8),
) ?core.ExitCode {
    // Pre-clone nested `.git` check for live tree sources.
    if (origin_kind_internal != .snapshot) {
        var ignored_dirs_opt: ?[][]u8 = null;
        defer if (ignored_dirs_opt) |list| git.freeStringSlice(a, list);
        var skip_exact: std.ArrayList([]const u8) = .empty;
        defer skip_exact.deinit(a);
        if (origin_kind_internal == .host_tree) {
            ignored_dirs_opt = git.listIgnoredDirs(a, env.io, probe_src, ctx.repo.git_dir_path, env.environ_map) catch null;
            if (ignored_dirs_opt) |list| {
                for (list) |d| skip_exact.append(a, d) catch {};
            }
        } else if (origin_kind_internal == .ws_tree) {
            const sw = &src_ws_opt.*.?;
            ignored_dirs_opt = listWorkspaceIgnoredDirs(a, env.io, ctx.repo.git_dir_path, sw.work_path, sw.index_path, env.environ_map) catch null;
            if (ignored_dirs_opt) |list| {
                for (list) |d| skip_exact.append(a, d) catch {};
            }
        }
        const pre_compiled: core.CompiledPolicy = .{ .rules = policy.rules };
        const skip_ctx: PolicySkipCtx = .{ .compiled = &pre_compiled };
        const nested_git = git.detectNestedGitDirsFiltered(a, env.io, probe_src, skipDirByPolicy, &skip_ctx, skip_exact.items) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to scan source directory for nested .git entries", false, "");
        };
        defer git.freeNestedGitDirs(a, nested_git);
        if (nested_git.len > 0) {
            const msg = formatNestedGitHint(a, nested_git) catch null;
            defer if (msg) |m| a.free(m);
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "NESTED_GIT_UNSUPPORTED", msg orelse "nested .git directory detected inside workspace", false, "remove or pass --exclude <dir> for nested .git directories");
        }
        if (skip_exact.items.len > 0) {
            if (git.collectIgnoredNestedGitPaths(a, env.io, probe_src, ctx.repo.git_dir_path, skip_exact.items, env.environ_map)) |auto_excl| {
                defer git.freeStringSlice(a, auto_excl);
                for (auto_excl) |p| {
                    const dup = a.dupe(u8, p) catch continue;
                    src_nested_git_excludes.append(a, dup) catch a.free(dup);
                }
            } else |_| {}
        }
    }

    return null;
}

fn loadUsedPoolSetReadOnly(
    allocator: std.mem.Allocator,
    db_opt: ?*store.Db,
    table_name: []const u8,
    select_sql: [:0]const u8,
    pool_name: []const u8,
    used_keys: *std.StringHashMap(void),
    used_vals: *std.StringHashMap(void),
) !void {
    const db = db_opt orelse return;
    if (!(try db.hasTable(table_name))) return;
    var stmt = try db.prepare(select_sql);
    defer stmt.deinit();
    try stmt.bindText(1, pool_name);
    while (try stmt.step()) {
        if (!used_keys.contains(stmt.columnText(0))) {
            const k = try stmt.columnTextDupe(allocator, 0);
            errdefer allocator.free(k);
            try used_keys.put(k, {});
        }
        if (!used_vals.contains(stmt.columnText(1))) {
            const v = try stmt.columnTextDupe(allocator, 1);
            errdefer allocator.free(v);
            try used_vals.put(v, {});
        }
    }
}

fn loadUsedPortsReadOnly(
    db_opt: ?*store.Db,
    table_name: []const u8,
    select_sql: [:0]const u8,
    pool_name: []const u8,
    used_ports: *std.AutoHashMap(u16, void),
) !void {
    const db = db_opt orelse return;
    if (!(try db.hasTable(table_name))) return;
    var stmt = try db.prepare(select_sql);
    defer stmt.deinit();
    try stmt.bindText(1, pool_name);
    while (try stmt.step()) {
        const p = std.fmt.parseInt(u16, stmt.columnText(0), 10) catch continue;
        try used_ports.put(p, {});
    }
}

fn appendUsedPortsSliceReadOnly(
    allocator: std.mem.Allocator,
    db_opt: ?*store.Db,
    table_name: []const u8,
    select_sql: [:0]const u8,
    pool_name: []const u8,
    out: *std.ArrayList(u16),
) !void {
    const db = db_opt orelse return;
    if (!(try db.hasTable(table_name))) return;
    var stmt = try db.prepare(select_sql);
    defer stmt.deinit();
    try stmt.bindText(1, pool_name);
    while (try stmt.step()) {
        const p = std.fmt.parseInt(u16, stmt.columnText(0), 10) catch continue;
        try out.append(allocator, p);
    }
}

fn previewDryRunResources(
    a: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    t_cmd: []const u8,
    ws_name: []const u8,
    new_node_id: []const u8,
    work_path: []const u8,
    rt_dir: []const u8,
    cfg_val: core.MetafsConfig,
    host_res_cfg_opt: ?std.json.Parsed(store.HostResourcesConfig),
    port_range: store.PortRangeConfig,
    pred_slot: i64,
    host_ports_override: *?[]core.FrozenPort,
    slot_kvs: *std.ArrayList(core.SlotKv),
) ?core.ExitCode {
    const host_ro_db: ?*store.Db = if (ctx.res_fallback_local)
        &ctx.db
    else if (ctx.res_db_opt != null)
        &ctx.res_db_opt.?
    else
        null;

    // 1. Pre-load existing host & project port allocations + simulate deterministic `bindings.ports`
    //    so `bindings.ports`, project-scoped `kind: "port"`, and host-scoped `kind: "port"` slots all cross-exclude cleanly.
    const bports_len: usize = if (cfg_val.bindings) |b| b.ports.len else 0;
    var all_used_ports = std.AutoHashMap(u16, void).init(a);
    defer all_used_ports.deinit();
    loadUsedPortsReadOnly(host_ro_db, "host_resource_allocations", "SELECT item_key FROM host_resource_allocations WHERE pool_name = ?;", "__ports__", &all_used_ports) catch return .general_error;
    loadUsedPortsReadOnly(&ctx.db, "project_slot_allocations", "SELECT item_key FROM project_slot_allocations WHERE pool_name = ?;", "__ports__", &all_used_ports) catch return .general_error;

    if (bports_len > 0) {
        const bcfg = cfg_val.bindings.?;
        const eff_max: u16 = if (host_res_cfg_opt == null and bcfg.port_pool.base > port_range.max)
            65535
        else
            port_range.max;
        const eff_min: u16 = blk: {
            const slot_u64: u64 = @intCast(@max(@as(i64, 0), pred_slot));
            const off = std.math.mul(u64, slot_u64, @as(u64, bcfg.port_pool.stride)) catch break :blk port_range.min;
            const cand = std.math.add(u64, @as(u64, bcfg.port_pool.base), off) catch break :blk port_range.min;
            if (cand <= eff_max) break :blk @intCast(cand);
            break :blk port_range.min;
        };
        const fp = a.alloc(core.FrozenPort, bports_len) catch return .general_error;
        var filled: usize = 0;
        errdefer {
            for (fp[0..filled]) |p| a.free(p.name);
            a.free(fp);
        }
        var cur: u32 = eff_min;
        while (filled < bports_len and cur <= eff_max) : (cur += 1) {
            const port: u16 = @intCast(cur);
            if (all_used_ports.contains(port)) continue;
            all_used_ports.put(port, {}) catch return .general_error;
            fp[filled] = .{ .name = a.dupe(u8, bcfg.ports[filled]) catch return .general_error, .value = port };
            filled += 1;
        }
        if (filled < bports_len) {
            for (fp[0..filled]) |p| a.free(p.name);
            a.free(fp);
            const msg = std.fmt.allocPrint(a, "host port range [{d}..{d}] is exhausted while allocating {d} binding port(s)", .{ eff_min, eff_max, bports_len }) catch "host port range is exhausted";
            defer if (!std.mem.eql(u8, msg, "host port range is exhausted")) a.free(msg);
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, true, "SLOT_RESOURCE_EXHAUSTED", msg, false, "remove unused workspaces with `metafs rm <ws>`, inspect `metafs sys resources ls`, or widen port_range in ~/.metafs/resources.json");
        }
        host_ports_override.* = fp;
    }

    // 2. Project-scoped pools & ports (against state.db read-only + cross-plane port exclusion).
    if (cfg_val.slots) |*scfg| {
        var sim_proj_pool_keys = std.StringHashMap(void).init(a);
        defer {
            var it = sim_proj_pool_keys.keyIterator();
            while (it.next()) |k| a.free(k.*);
            sim_proj_pool_keys.deinit();
        }

        const skeys = scfg.map.keys();
        const svals = scfg.map.values();
        for (skeys, svals) |sname, sdef| {
            if (sdef.effectiveScope() != .project) continue;
            switch (sdef.kind) {
                .pool => {
                    const pool_name = if (sdef.pool) |p| (if (p.len > 0) p else sname) else sname;
                    var used_keys = std.StringHashMap(void).init(a);
                    defer {
                        var it = used_keys.keyIterator();
                        while (it.next()) |k| a.free(k.*);
                        used_keys.deinit();
                    }
                    var used_vals = std.StringHashMap(void).init(a);
                    defer {
                        var it = used_vals.keyIterator();
                        while (it.next()) |v| a.free(v.*);
                        used_vals.deinit();
                    }
                    loadUsedPoolSetReadOnly(a, &ctx.db, "project_slot_allocations", "SELECT item_key, value_json FROM project_slot_allocations WHERE pool_name = ?;", pool_name, &used_keys, &used_vals) catch return .general_error;

                    var matched_item: ?core.SlotPoolItem = null;
                    for (sdef.values) |item| {
                        const val_json = store.serializePoolItem(a, item) catch return .general_error;
                        defer a.free(val_json);
                        var sha_buf: [71]u8 = undefined;
                        const item_key = store.computePoolItemKey(val_json, &sha_buf);
                        if (used_keys.contains(item_key) or used_vals.contains(val_json)) continue;
                        const sim_tag = std.fmt.allocPrint(a, "{s}\x00{s}", .{ pool_name, item_key }) catch return .general_error;
                        if (sim_proj_pool_keys.contains(sim_tag)) {
                            a.free(sim_tag);
                            continue;
                        }
                        sim_proj_pool_keys.put(sim_tag, {}) catch {
                            a.free(sim_tag);
                            return .general_error;
                        };
                        matched_item = item;
                        break;
                    }
                    const chosen = matched_item orelse {
                        const msg = std.fmt.allocPrint(a, "project slot pool '{s}' (slot '{s}', capacity={d}) is exhausted", .{ pool_name, sname, sdef.values.len }) catch "project slot pool exhausted";
                        defer if (!std.mem.eql(u8, msg, "project slot pool exhausted")) a.free(msg);
                        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, true, "SLOT_RESOURCE_EXHAUSTED", msg, false, "remove an unused workspace with `metafs rm <ws>` or expand `slots.<name>.values` in .metafs.json / .metafs/config.json");
                    };
                    flattenPoolItemToSlots(a, sname, chosen, slot_kvs) catch return .general_error;
                },
                .port => {
                    var chosen_port: ?u16 = null;
                    var cur: u32 = port_range.min;
                    while (cur <= port_range.max) : (cur += 1) {
                        const port: u16 = @intCast(cur);
                        if (all_used_ports.contains(port)) continue;
                        if (!store.isLoopbackPortFree(port)) continue;
                        all_used_ports.put(port, {}) catch return .general_error;
                        chosen_port = port;
                        break;
                    }
                    const port = chosen_port orelse {
                        const msg = std.fmt.allocPrint(a, "project port range [{d}..{d}] is exhausted for slot '{s}'", .{ port_range.min, port_range.max, sname }) catch "project port range is exhausted";
                        defer if (!std.mem.eql(u8, msg, "project port range is exhausted")) a.free(msg);
                        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, true, "SLOT_RESOURCE_EXHAUSTED", msg, false, "remove an unused workspace with `metafs rm <ws>` or widen port_range in ~/.metafs/resources.json");
                    };
                    const k = a.dupe(u8, sname) catch return .general_error;
                    errdefer a.free(k);
                    const v = std.fmt.allocPrint(a, "{d}", .{port}) catch return .general_error;
                    errdefer a.free(v);
                    slot_kvs.append(a, .{ .key = k, .value = v }) catch return .general_error;
                },
                .@"const", .template => {},
            }
        }
    }

    // 3. Host-scoped slots (read-only against resources.db if present, cross-excluding project ports, zero DB creation!).
    if (cfg_val.slots) |*scfg| {
        var sim_host_pool_keys = std.StringHashMap(void).init(a);
        defer {
            var it = sim_host_pool_keys.keyIterator();
            while (it.next()) |k| a.free(k.*);
            sim_host_pool_keys.deinit();
        }
        const skeys = scfg.map.keys();
        const svals = scfg.map.values();
        for (skeys, svals) |sname, sdef| {
            if (sdef.effectiveScope() != .host) continue;
            switch (sdef.kind) {
                .port => {
                    var chosen_port: ?u16 = null;
                    var cur: u32 = port_range.min;
                    while (cur <= port_range.max) : (cur += 1) {
                        const port: u16 = @intCast(cur);
                        if (all_used_ports.contains(port)) continue;
                        if (!store.isLoopbackPortFree(port)) continue;
                        all_used_ports.put(port, {}) catch return .general_error;
                        chosen_port = port;
                        break;
                    }
                    const port = chosen_port orelse {
                        const msg = std.fmt.allocPrint(a, "host port range [{d}..{d}] is exhausted for slot '{s}'", .{ port_range.min, port_range.max, sname }) catch "host port range is exhausted";
                        defer if (!std.mem.eql(u8, msg, "host port range is exhausted")) a.free(msg);
                        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, true, "SLOT_RESOURCE_EXHAUSTED", msg, false, "remove unused workspaces with `metafs rm <ws>`, inspect `metafs sys resources ls`, or widen port_range in ~/.metafs/resources.json");
                    };
                    const k = a.dupe(u8, sname) catch return .general_error;
                    errdefer a.free(k);
                    const v = std.fmt.allocPrint(a, "{d}", .{port}) catch return .general_error;
                    errdefer a.free(v);
                    slot_kvs.append(a, .{ .key = k, .value = v }) catch return .general_error;
                },
                .pool => {
                    const pool_name = if (sdef.pool) |p| (if (p.len > 0) p else sname) else sname;
                    const pool_items: []const core.SlotPoolItem = if (sdef.pool) |pn| blk: {
                        if (pn.len == 0) break :blk sdef.values;
                        if (host_res_cfg_opt) |hc| {
                            if (hc.value.pools.map.get(pn)) |items| break :blk items;
                        }
                        if (sdef.values.len > 0) break :blk sdef.values;
                        const msg = std.fmt.allocPrint(a, "host slot pool '{s}' (referenced by slot '{s}') is not defined in ~/.metafs/resources.json", .{ pn, sname }) catch "host slot pool not defined in ~/.metafs/resources.json";
                        defer if (!std.mem.eql(u8, msg, "host slot pool not defined in ~/.metafs/resources.json")) a.free(msg);
                        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, true, "INVALID_CONFIG", msg, false, "define the pool under `pools` in ~/.metafs/resources.json or provide inline `values` in .metafs.json");
                    } else sdef.values;

                    var used_keys = std.StringHashMap(void).init(a);
                    defer {
                        var it = used_keys.keyIterator();
                        while (it.next()) |k| a.free(k.*);
                        used_keys.deinit();
                    }
                    var used_vals = std.StringHashMap(void).init(a);
                    defer {
                        var it = used_vals.keyIterator();
                        while (it.next()) |v| a.free(v.*);
                        used_vals.deinit();
                    }
                    loadUsedPoolSetReadOnly(a, host_ro_db, "host_resource_allocations", "SELECT item_key, value_json FROM host_resource_allocations WHERE pool_name = ?;", pool_name, &used_keys, &used_vals) catch return .general_error;

                    var matched_item: ?core.SlotPoolItem = null;
                    for (pool_items) |item| {
                        const val_json = store.serializePoolItem(a, item) catch return .general_error;
                        defer a.free(val_json);
                        var sha_buf: [71]u8 = undefined;
                        const item_key = store.computePoolItemKey(val_json, &sha_buf);
                        if (used_keys.contains(item_key) or used_vals.contains(val_json)) continue;
                        const sim_tag = std.fmt.allocPrint(a, "{s}\x00{s}", .{ pool_name, item_key }) catch return .general_error;
                        if (sim_host_pool_keys.contains(sim_tag)) {
                            a.free(sim_tag);
                            continue;
                        }
                        sim_host_pool_keys.put(sim_tag, {}) catch {
                            a.free(sim_tag);
                            return .general_error;
                        };
                        matched_item = item;
                        break;
                    }
                    const chosen = matched_item orelse {
                        const msg = std.fmt.allocPrint(a, "host slot pool '{s}' (slot '{s}', capacity={d}) is exhausted", .{ pool_name, sname, pool_items.len }) catch "host slot pool exhausted";
                        defer if (!std.mem.eql(u8, msg, "host slot pool exhausted")) a.free(msg);
                        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, true, "SLOT_RESOURCE_EXHAUSTED", msg, false, "release unused resources via `metafs rm <ws>`, inspect `metafs sys resources ls`, or expand `pools` in ~/.metafs/resources.json");
                    };
                    flattenPoolItemToSlots(a, sname, chosen, slot_kvs) catch return .general_error;
                },
                .@"const", .template => {},
            }
        }
    }

    // 3. Expand const & template slots for accurate dry-run validation & preview.
    if (cfg_val.slots) |*scfg| {
        const skeys = scfg.map.keys();
        const svals = scfg.map.values();
        for (skeys, svals) |sname, sdef| {
            if (sdef.kind == .@"const") {
                const v = a.dupe(u8, sdef.value.?) catch return .general_error;
                appendOwnedSlotKv(a, slot_kvs, sname, v) catch return .general_error;
            }
        }
        const slot_str = std.fmt.allocPrint(a, "{d}", .{pred_slot}) catch return .general_error;
        defer a.free(slot_str);
        const ns_str = std.fmt.allocPrint(a, "ws_{d}", .{pred_slot}) catch return .general_error;
        defer a.free(ns_str);
        for (skeys, svals) |sname, sdef| {
            if (sdef.kind == .template) {
                const v = core.expandSlotTemplate(a, sdef.effectiveTemplate().?, slot_str, ns_str, ws_name, new_node_id, work_path, rt_dir, slot_kvs.items) catch {
                    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, true, "INVALID_CONFIG", "failed to expand slot template", false, "check ${slots.<key>} references in .metafs.json");
                };
                appendOwnedSlotKv(a, slot_kvs, sname, v) catch return .general_error;
            }
        }
    }

    return null;
}

fn appendOwnedSlotKv(
    a: std.mem.Allocator,
    slot_kvs: *std.ArrayList(core.SlotKv),
    key_raw: []const u8,
    owned_val: []u8,
) !void {
    errdefer a.free(owned_val);
    const k = try a.dupe(u8, key_raw);
    slot_kvs.append(a, .{ .key = k, .value = owned_val }) catch |err| {
        a.free(k);
        return err;
    };
}

fn emitCreateDryRun(
    a: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    args: args_mod.CreateArgs,
    t_cmd: []const u8,
    t_start: i64,
    from_raw: []const u8,
    dry_run_copy_src: ?[]const u8,
    origin_kind_internal: CreateOriginKind,
    db_origin_kind: core.OriginKind,
    origin_commit_sha_opt: ?[40]u8,
    origin_public_base_opt: ?[40]u8,
    origin_source_node_id: ?[]const u8,
    origin_source_name: ?[]const u8,
    pre_host_head_sha: ?[40]u8,
    pre_host_dirty: bool,
    inherited_host_dirty_state: core.HostDirtyState,
    seed_spec: *const ResolvedSeedSpec,
    _: *const LoadedPolicy,
    cfg_val: core.MetafsConfig,
    host_res_cfg_opt: ?std.json.Parsed(store.HostResourcesConfig),
    port_range: store.PortRangeConfig,
    new_node_id: []const u8,
    node_dir: []const u8,
    work_path: []const u8,
    index_path: []const u8,
    base_ref: []const u8,
    cross_fs_copy: bool,
    actual_backend_used: core.BackendUsed,
    effects: *core.EffectsBuilder,
    owned_strs: *std.ArrayList([]u8),
    create_warnings: *std.ArrayList([]u8),
) core.ExitCode {
    const pred_slot = store.allocateSmallestFreeSlot(&ctx.db, ctx.repo.repo_id) catch 0;
    const rt_dir = store.projectNodeRuntimeDir(a, ctx.repo_store, new_node_id) catch return .general_error;
    defer a.free(rt_dir);
    const bindings_file = store.projectNodeBindingsJsonPath(a, ctx.repo_store, new_node_id) catch return .general_error;
    defer a.free(bindings_file);
    const env_file = store.projectNodeBindingsEnvPath(a, ctx.repo_store, new_node_id) catch return .general_error;
    defer a.free(env_file);

    var dry_slot_kvs: std.ArrayList(core.SlotKv) = .empty;
    defer {
        for (dry_slot_kvs.items) |kv| {
            a.free(kv.key);
            a.free(kv.value);
        }
        dry_slot_kvs.deinit(a);
    }
    var dry_host_ports_override: ?[]core.FrozenPort = null;
    defer if (dry_host_ports_override) |hp| {
        for (hp) |p| a.free(p.name);
        a.free(hp);
    };
    if (previewDryRunResources(
        a,
        env,
        ctx,
        t_cmd,
        args.name,
        new_node_id,
        work_path,
        rt_dir,
        cfg_val,
        host_res_cfg_opt,
        port_range,
        pred_slot,
        &dry_host_ports_override,
        &dry_slot_kvs,
    )) |code| return code;

    var bindings_spec_eff: core.BindingsConfig = cfg_val.bindings orelse .{};
    if (cfg_val.bindings == null and host_res_cfg_opt != null) {
        bindings_spec_eff.port_pool.base = port_range.min;
    }
    var norm_shared = bindings_cli.normalizeSharedBindings(a, env.io, ctx.repo.host_root_path, &bindings_spec_eff) catch return .general_error;
    defer norm_shared.deinit(a);
    var eval_b = core.evaluateBindings(a, &bindings_spec_eff, .{
        .slot = pred_slot,
        .ws_name = args.name,
        .node_id = new_node_id,
        .work_dir = work_path,
        .runtime_dir = rt_dir,
        .bindings_file = bindings_file,
        .env_file = env_file,
        .resolved_shared = norm_shared.items,
        .allocated_ports = dry_host_ports_override,
        .allocated_slots = dry_slot_kvs.items,
    }) catch |err| switch (err) {
        error.InvalidConfig => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, true, "INVALID_CONFIG", "invalid bindings configuration for allocated slot", false, "adjust bindings port_pool base/stride"),
        else => return .general_error,
    };
    defer eval_b.deinit(a);
    var probes = bindings_cli.probePorts(a, env.io, eval_b.frozen.ports) catch return .general_error;
    defer probes.deinit(a);
    if (ctx.res_fallback_local) {
        effects.addDegradation(a, .{ .code = "LOCAL_RESOURCE_POOL_FALLBACK", .message = "using project-local resource pool fallback" }) catch {};
    }

    const pred_sha_str: []const u8 = if (origin_commit_sha_opt) |*s| (ownStr(a, owned_strs, s) catch &git.zero_sha) else &git.zero_sha;
    const pred_pub_str: ?[]const u8 = if (origin_public_base_opt) |*s| (ownStr(a, owned_strs, s) catch null) else null;

    if (origin_kind_internal == .host_tree and (pre_host_dirty or pre_host_head_sha == null)) {
        effects.addSnapshotCreated(a, .{
            .sha = pred_sha_str,
            .node_id = ownStr(a, owned_strs, new_node_id) catch "",
            .seq = 0,
            .kind = .base,
            .reason = .dirty_host_base,
        }) catch {};
    }
    effects.addRefWritten(a, .{
        .ref = ownStr(a, owned_strs, base_ref) catch "",
        .old_sha = null,
        .new_sha = pred_sha_str,
    }) catch {};
    effects.addWorkspaceMutated(a, .{
        .node_id = ownStr(a, owned_strs, new_node_id) catch "",
        .name = ownStr(a, owned_strs, args.name) catch "",
        .action = .created,
    }) catch {};
    const warm_cache_dry = warm_cache.probeAndSeedWarmDirs(
        a,
        env.io,
        ctx.repo_store,
        work_path,
        cfg_val.warm_dirs,
        cow.nativeBackend(),
        true,
        &.{},
        if (args.copy_build_cache) dry_run_copy_src else null,
        owned_strs,
    ) catch &.{};
    defer if (warm_cache_dry.len > 0) a.free(warm_cache_dry);
    var any_warm_hit = false;
    for (warm_cache_dry) |ws_item| {
        if (std.mem.eql(u8, ws_item.status, "hit")) {
            any_warm_hit = true;
            break;
        }
    }

    effects.addFacet(a, .versioned) catch {};
    if (seed_spec.* != .none) effects.addFacet(a, .seed) catch {};
    if (args.copy_build_cache or any_warm_hit) {
        effects.addFacet(a, .ephemeral) catch {};
    }
    effects.addFacet(a, .runtime) catch {};
    effects.addFacet(a, .binding_files) catch {};
    effects.addFacet(a, .git_refs) catch {};
    effects.addRuntimePath(a, ownStr(a, owned_strs, work_path) catch "") catch {};
    effects.addRuntimePath(a, ownStr(a, owned_strs, index_path) catch "") catch {};
    effects.addRuntimePath(a, ownStr(a, owned_strs, rt_dir) catch "") catch {};
    const ro_pred = Dir.path.join(a, &.{ node_dir, "ro-gitdir" }) catch "";
    if (ro_pred.len > 0) {
        effects.addRuntimePath(a, ownStr(a, owned_strs, ro_pred) catch "") catch {};
        a.free(ro_pred);
    }
    if (cross_fs_copy or actual_backend_used == .copy_fallback) {
        effects.addDegradation(a, .{ .code = "COPY_FALLBACK", .message = "copy_fallback active" }) catch {};
    }

    const data: CreateData = .{
        .node_id = new_node_id,
        .name = args.name,
        .state = "ready",
        .backend_used = actual_backend_used.dbName(),
        .work_path = work_path,
        .base_commit_sha = pred_sha_str,
        .cursor_commit_sha = pred_sha_str,
        .public_base_sha = pred_pub_str,
        .origin_commit_sha = if (origin_commit_sha_opt != null) pred_sha_str else null,
        .origin_kind = db_origin_kind.asString(),
        .origin_source_node_id = origin_source_node_id,
        .origin_source_name = origin_source_name,
        .next_seq = 1,
        .born_dirty = false,
        .host_dirty_state = if (origin_kind_internal == .host_tree) (if (pre_host_dirty) "dirty" else "clean") else inherited_host_dirty_state.asString(),
        .seed_source = seed_spec.label(),
        .seed_files_count = 0,
        .copied_build_dirs = &.{},
        .warm_cache = warm_cache_dry,
        .bindings = .{ .frozen = &eval_b.frozen, .probes = probes.statuses },
        .duration_ms = nowMs(env.io) - t_start,
    };
    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, data, effects.build(), create_warnings.items);
    }
    env.stdout.print("dry-run {s} {s} ({s}) from {s} [backend={s}, seeds={s}]\n", .{
        t_cmd, args.name, new_node_id, from_raw, data.backend_used, seed_spec.label(),
    }) catch return .general_error;
    return .ok;
}

fn claimCreateHostResources(
    a: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    t_cmd: []const u8,
    cfg_val: core.MetafsConfig,
    host_res_cfg_opt: ?std.json.Parsed(store.HostResourcesConfig),
    port_range: store.PortRangeConfig,
    allocated_slot: i64,
    new_node_id: []const u8,
    host_alloc_token: []const u8,
    already_holding_host_lock: bool,
    host_ports_override: *?[]core.FrozenPort,
    slot_kvs: *std.ArrayList(core.SlotKv),
) ?core.ExitCode {
    // Step 2 (`resources.db` tx under HostResourceLock): claim host-scoped ports & pools by opaque token.
    {
        const bports_len: usize = if (cfg_val.bindings) |b| b.ports.len else 0;
        var host_slot_port_count: usize = 0;
        var needs_host_tx = bports_len > 0;
        if (cfg_val.slots) |*scfg| {
            for (scfg.map.values()) |sdef| {
                if (sdef.effectiveScope() == .host) {
                    if (sdef.kind == .port) {
                        host_slot_port_count += 1;
                        needs_host_tx = true;
                    } else if (sdef.kind == .pool) {
                        needs_host_tx = true;
                    }
                }
            }
        }
        if (needs_host_tx) {
            // Collect project-scoped ports from `state.db` outside any `resources.db` transaction
            // (zero dual-DB tx nesting, zero project metadata written to `resources.db`!).
            var proj_used_ports: std.ArrayList(u16) = .empty;
            defer proj_used_ports.deinit(a);
            if (bports_len > 0 or host_slot_port_count > 0) {
                appendUsedPortsSliceReadOnly(a, &ctx.db, "project_slot_allocations", "SELECT item_key FROM project_slot_allocations WHERE pool_name = ?;", "__ports__", &proj_used_ports) catch return .general_error;
            }

            var local_hlock_opt: ?store.HostResourceLock = null;
            defer if (local_hlock_opt) |*hl| hl.release();
            if (!already_holding_host_lock) {
                local_hlock_opt = store.HostResourceLock.acquire(env.io, ctx.res_locks_dir) catch {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire host resource lock", true, "retry");
                };
            }

            const rdb = ctx.resDb();
            rdb.beginImmediate() catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin host resource transaction", true, "retry");
            };
            var r_committed = false;
            defer if (!r_committed) rdb.rollback();
            const now_r = nowMs(env.io);

            if (bports_len > 0) {
                const bcfg = cfg_val.bindings.?;
                const eff_max: u16 = if (host_res_cfg_opt == null and bcfg.port_pool.base > port_range.max)
                    65535
                else
                    port_range.max;
                const eff_min: u16 = blk: {
                    const slot_u64: u64 = @intCast(@max(@as(i64, 0), allocated_slot));
                    const off = std.math.mul(u64, slot_u64, @as(u64, bcfg.port_pool.stride)) catch break :blk port_range.min;
                    const cand = std.math.add(u64, @as(u64, bcfg.port_pool.base), off) catch break :blk port_range.min;
                    if (cand <= eff_max) break :blk @intCast(cand);
                    break :blk port_range.min;
                };
                const claimed_bports = store.resources.claimHostPortsUnprobedExcluding(
                    a,
                    rdb,
                    host_alloc_token,
                    "__ports__",
                    store.resources.bindings_ports_slot_key,
                    bports_len,
                    eff_min,
                    eff_max,
                    now_r,
                    proj_used_ports.items,
                ) catch |err| switch (err) {
                    error.SlotResourceExhausted => {
                        const msg = std.fmt.allocPrint(a, "host port range [{d}..{d}] is exhausted while claiming {d} binding port(s)", .{ eff_min, eff_max, bports_len }) catch "host port range is exhausted";
                        defer if (!std.mem.eql(u8, msg, "host port range is exhausted")) a.free(msg);
                        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SLOT_RESOURCE_EXHAUSTED", msg, false, "remove unused workspaces with `metafs rm <ws>`, inspect `metafs sys resources ls`, or widen port_range in ~/.metafs/resources.json");
                    },
                    else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to claim host ports", false, "verify $METAFS_HOME/resources.db permissions and integrity"),
                };
                defer a.free(claimed_bports);

                const fp = a.alloc(core.FrozenPort, bports_len) catch return .general_error;
                var filled: usize = 0;
                for (bcfg.ports, 0..) |pname, pidx| {
                    const pname_dup = a.dupe(u8, pname) catch {
                        for (fp[0..filled]) |p| a.free(p.name);
                        a.free(fp);
                        return .general_error;
                    };
                    fp[pidx] = .{ .name = pname_dup, .value = claimed_bports[pidx] };
                    filled += 1;
                }
                host_ports_override.* = fp;
            }

            if (cfg_val.slots) |*scfg| {
                const skeys = scfg.map.keys();
                const svals = scfg.map.values();
                for (skeys, svals) |sname, sdef| {
                    if (sdef.effectiveScope() != .host) continue;
                    switch (sdef.kind) {
                        .port => {
                            const claimed_sp = store.claimHostPortsExcluding(a, rdb, host_alloc_token, "__ports__", sname, 1, port_range.min, port_range.max, now_r, proj_used_ports.items) catch |err| switch (err) {
                                error.SlotResourceExhausted => {
                                    const msg = std.fmt.allocPrint(a, "host port range [{d}..{d}] is exhausted for slot '{s}'", .{ port_range.min, port_range.max, sname }) catch "host port range is exhausted";
                                    defer if (!std.mem.eql(u8, msg, "host port range is exhausted")) a.free(msg);
                                    return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SLOT_RESOURCE_EXHAUSTED", msg, false, "remove unused workspaces with `metafs rm <ws>`, inspect `metafs sys resources ls`, or widen port_range in ~/.metafs/resources.json");
                                },
                                else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to claim host port slot", false, "verify $METAFS_HOME/resources.db permissions and integrity"),
                            };
                            defer a.free(claimed_sp);
                            const v = std.fmt.allocPrint(a, "{d}", .{claimed_sp[0]}) catch return .general_error;
                            appendOwnedSlotKv(a, slot_kvs, sname, v) catch return .general_error;
                        },
                        .pool => {
                            const pool_name = if (sdef.pool) |p| (if (p.len > 0) p else sname) else sname;
                            const pool_items: []const core.SlotPoolItem = if (sdef.pool) |pn| blk: {
                                if (pn.len == 0) break :blk sdef.values;
                                if (host_res_cfg_opt) |hc| {
                                    if (hc.value.pools.map.get(pn)) |items| break :blk items;
                                }
                                if (sdef.values.len > 0) break :blk sdef.values;
                                const msg = std.fmt.allocPrint(a, "host slot pool '{s}' (referenced by slot '{s}') is not defined in ~/.metafs/resources.json", .{ pn, sname }) catch "host slot pool not defined in ~/.metafs/resources.json";
                                defer if (!std.mem.eql(u8, msg, "host slot pool not defined in ~/.metafs/resources.json")) a.free(msg);
                                return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", msg, false, "define the pool under `pools` in ~/.metafs/resources.json or provide inline `values` in .metafs.json");
                            } else sdef.values;
                            const item = store.claimHostPoolItem(a, rdb, pool_name, sname, pool_items, host_alloc_token, now_r) catch |err| switch (err) {
                                error.SlotResourceExhausted => {
                                    const msg = std.fmt.allocPrint(a, "host slot pool '{s}' (slot '{s}', capacity={d}) is exhausted", .{ pool_name, sname, pool_items.len }) catch "host slot pool exhausted";
                                    defer if (!std.mem.eql(u8, msg, "host slot pool exhausted")) a.free(msg);
                                    return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SLOT_RESOURCE_EXHAUSTED", msg, false, "release unused resources via `metafs rm <ws>`, inspect `metafs sys resources ls`, or expand `pools` in ~/.metafs/resources.json");
                                },
                                else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to claim host slot pool", false, "verify $METAFS_HOME/resources.db permissions and integrity"),
                            };
                            defer store.freePoolItem(a, item);
                            flattenPoolItemToSlots(a, sname, item, slot_kvs) catch return .general_error;
                        },
                        .@"const", .template => {},
                    }
                }
            }

            rdb.commit() catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit host resource allocations", true, "retry");
            };
            r_committed = true;
            store.ledger_trace.emitRepoPlaneEvent(a, .CreateStep2_ClaimHost, ctx.repo.repo_id, new_node_id, host_alloc_token, &ctx.db, rdb);
        }
    }

    return null;
}

const CreateMaterializeState = struct {
    a: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    args: args_mod.CreateArgs,
    t_cmd: []const u8,
    canon_ws_root: []const u8,
    new_node_id: []const u8,
    node_dir: []const u8,
    work_path: []const u8,
    index_path: []const u8,
    base_ref: []const u8,
    clone_backend: cow.CowBackend,
    compiled: *const core.CompiledPolicy,
    host_compiled: *const core.CompiledPolicy,
    src_seed_excludes: []const []const u8,
    host_seed_excludes: []const []const u8,
    policy: *const LoadedPolicy,
    seed_spec: *ResolvedSeedSpec,
    pre_host_head_sha: ?[40]u8,
    pre_host_dirty: bool,
    origin_commit_sha_opt: ?[40]u8,
    src_ws_opt: *?store.WorkspaceRecord,
    src_lock_opt: *?store.NodeLock,
    actual_backend_used: *core.BackendUsed,
    base_ref_sha_written: *?[40]u8,
    base_commit_sha: *[40]u8,
    public_base_opt: *?[40]u8,
    host_dirty_state: *core.HostDirtyState,
    born_dirty: *bool,
    seed_inputs_owned: *std.ArrayList(store.SeedEntryInput),
    host_seeds_opt: *?[]git.SeedEntry,
    src_seeds_opt: *?[]store.SeedEntryRecord,
    copied_build_dirs: *std.ArrayList([]u8),
    effects: *core.EffectsBuilder,
    owned_strs: *std.ArrayList([]u8),
    create_warnings: *std.ArrayList([]u8),
};

fn materializeFromHostTree(m: *CreateMaterializeState) ?core.ExitCode {
    const a = m.a;
    const env = m.env;
    const ctx = m.ctx;
    const t_cmd = m.t_cmd;
    const new_node_id = m.new_node_id;
    const work_path = m.work_path;
    const index_path = m.index_path;
    const base_ref = m.base_ref;
    const clone_backend = m.clone_backend;
    const policy = m.policy;
    const args = m.args;
    const canon_ws_root = m.canon_ws_root;
    const node_dir = m.node_dir;
    const pre_host_head_sha = m.pre_host_head_sha;
    const pre_host_dirty = m.pre_host_dirty;
    var pre_host_tree_sha: ?[40]u8 = null;
    if (pre_host_dirty) {
        const pre_tmp_idx = std.fmt.allocPrint(a, "{s}/pre_host.index", .{node_dir}) catch return .general_error;
        defer a.free(pre_tmp_idx);
        pre_host_tree_sha = computeTempTreeShaOfHost(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, pre_tmp_idx, pre_host_head_sha, policy.ephemeral_patterns, env.environ_map);
    } else if (pre_host_head_sha) |hsha| {
        pre_host_tree_sha = git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, hsha, env.environ_map) catch null;
    }

    const report = clone_backend.cloneTree(a, ctx.repo.host_root_path, work_path, m.compiled) catch |err| switch (err) {
        error.CrossDeviceExdev => return json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "EXDEV_CROSS_FS", "cross-device clone failed (EXDEV)", false, "pass --allow-cross-fs-copy"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to clone host tree", false, ""),
    };
    if (report.backend == .copy_fallback) m.actual_backend_used.* = .copy_fallback;
    if (comptime builtin.is_test) {
        if (commands.test_failpoint == .create_host_clone_window_drift) {
            commands.test_failpoint = .none;
            const drift_path = Dir.path.join(a, &.{ work_path, "src.txt" }) catch return .general_error;
            defer a.free(drift_path);
            Dir.cwd().writeFile(env.io, .{ .sub_path = drift_path, .data = "clone-window-drift\n" }) catch return .general_error;
        }
    }

    const post_host_head_sha = git.readHeadSha(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, env.environ_map) catch pre_host_head_sha;
    const head_changed = !std.mem.eql(u8, if (pre_host_head_sha) |*s| s[0..] else "", if (post_host_head_sha) |*s| s[0..] else "");

    const g_env = makeGitEnv(ctx.repo.git_dir_path, work_path, index_path, env.environ_map, policy.ephemeral_patterns);
    const freeze = git.freezeBaseWithOptions(
        a,
        env.io,
        g_env,
        new_node_id,
        ctx.repo.host_root_path,
        pre_host_head_sha,
        copyIndexViaCow,
        .{ .allow_method_b = true, .node_id = new_node_id, .origin_sha = pre_host_head_sha, .born_dirty = head_changed },
    ) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to freeze baseline commit B0", false, "");
    };
    m.base_ref_sha_written.* = freeze.base_commit_sha;
    m.base_commit_sha.* = freeze.base_commit_sha;
    m.host_dirty_state.* = freeze.host_dirty_state;
    if (!git.isZeroSha(freeze.public_base_sha)) m.public_base_opt.* = freeze.public_base_sha;

    if (freeze.has_gitlink) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "SUBMODULE_GITLINK_UNSUPPORTED", "gitlink (160000 submodule) detected in index; unsupported", false, "");
    }

    // Detect clone-window concurrent drift.
    const tree_drifted = if (pre_host_tree_sha) |pt|
        !std.mem.eql(u8, &freeze.base_tree_sha, &pt)
    else
        false;
    if (head_changed or tree_drifted) {
        if (args.require_clean) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "BORN_DIRTY", "host mutated during clone window (--require-clean)", true, "retry when host repository is quiescent");
        }
        m.born_dirty.* = true;
        m.effects.addDegradation(a, .{ .code = "BORN_DIRTY", .message = "host mutated during clone window; workspace marked m.born_dirty.*" }) catch {};
        if (a.dupe(u8, "BORN_DIRTY: host mutated during clone window")) |w| m.create_warnings.append(a, w) catch a.free(w) else |_| {}
        // If we reused clean HEAD, m.base_commit_sha.* equals HEAD so keep it; otherwise base already got trailer if head_changed.
        if (tree_drifted and !head_changed and pre_host_head_sha != null and std.mem.eql(u8, m.base_commit_sha, &pre_host_head_sha.?)) {
            // unreachable since tree differed from head_tree
        } else if (tree_drifted and !head_changed) {
            // Rebuild dirty base commit with MetaFS-Born-Dirty: true trailer.
            const subj = std.fmt.allocPrint(a, "metafs:base:{s}", .{new_node_id}) catch return .general_error;
            defer a.free(subj);
            const msg = git.formatCommitWithTrailers(a, subj, new_node_id, 0, .base, pre_host_head_sha, true) catch return .general_error;
            defer a.free(msg);
            var ct = if (pre_host_head_sha) |hs|
                git.runBareGit(a, env.io, ctx.repo.git_dir_path, &.{ "commit-tree", &freeze.base_tree_sha, "-p", &hs, "-m", msg }, false, env.environ_map) catch return .general_error
            else
                git.runBareGit(a, env.io, ctx.repo.git_dir_path, &.{ "commit-tree", &freeze.base_tree_sha, "-m", msg }, false, env.environ_map) catch return .general_error;
            defer ct.deinit(a);
            if (ct.exit_code == 0) {
                if (git.parseShaHex(ct.stdout)) |new_b0| {
                    if (git.updateRefCas(a, env.io, ctx.repo.git_dir_path, base_ref, new_b0, m.base_commit_sha.*, env.environ_map)) |_| {
                        m.base_commit_sha.* = new_b0;
                        m.base_ref_sha_written.* = new_b0;
                    } else |_| {}
                }
            }
        }
    }

    if (pre_host_head_sha == null or !std.mem.eql(u8, m.base_commit_sha, &pre_host_head_sha.?)) {
        m.effects.addSnapshotCreated(a, .{
            .sha = ownStr(a, m.owned_strs, m.base_commit_sha) catch "",
            .node_id = ownStr(a, m.owned_strs, new_node_id) catch "",
            .seq = 0,
            .kind = .base,
            .reason = .dirty_host_base,
        }) catch {};
    }

    if (args.copy_build_cache) {
        const wds: []const core.WarmDirConfig = if (policy.parsed_cfg) |pc| pc.value.warm_dirs else &.{};
        copyBuildCacheDirs(a, env.io, clone_backend, ctx.repo.host_root_path, work_path, policy.policy_entries, wds, m.actual_backend_used, m.copied_build_dirs, m.create_warnings);
    }

    switch (m.seed_spec.*) {
        .none => {
            removeClonedIgnoredEntries(a, env.io, ctx.repo.git_dir_path, work_path, index_path, m.src_seed_excludes, env.environ_map, canon_ws_root, new_node_id, m.create_warnings) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to strip ignored seeds for --seeds none", false, "");
            };
        },
        .host => {
            const entries = git.scanIgnoredSeeds(a, env.io, g_env, policy.seed_include, m.src_seed_excludes) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to scan ignored seed entries", false, "");
            };
            m.host_seeds_opt.* = entries;
            const converted = convertSeedInputs(a, entries, .host_ignored) catch return .general_error;
            defer a.free(converted);
            m.seed_inputs_owned.appendSlice(a, converted) catch return .general_error;
        },
        .workspace => |*seed_ws| {
            removeClonedIgnoredEntries(a, env.io, ctx.repo.git_dir_path, work_path, index_path, m.src_seed_excludes, env.environ_map, canon_ws_root, new_node_id, m.create_warnings) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to strip host ignored seeds before copying --seeds workspace", false, "");
            };
            const srows = store.listSeedEntries(a, &ctx.db, seed_ws.node_id) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list seed entries from seed workspace", false, "");
            };
            m.src_seeds_opt.* = srows;
            copySeedsFromWorkspace(a, env.io, clone_backend, policy.rules, ctx.repo.git_dir_path, seed_ws, work_path, srows, env.environ_map, m.actual_backend_used, m.seed_inputs_owned, m.create_warnings) catch {};
        },
    }
    return null;
}

fn materializeFromWsTree(m: *CreateMaterializeState) ?core.ExitCode {
    const a = m.a;
    const env = m.env;
    const ctx = m.ctx;
    const t_cmd = m.t_cmd;
    const new_node_id = m.new_node_id;
    const work_path = m.work_path;
    const index_path = m.index_path;
    const base_ref = m.base_ref;
    const clone_backend = m.clone_backend;
    const policy = m.policy;
    const args = m.args;
    const canon_ws_root = m.canon_ws_root;
    const origin_commit_sha_opt = m.origin_commit_sha_opt;
    const sw = &m.src_ws_opt.*.?;
    const origin_sha = origin_commit_sha_opt.?;
    const origin_tree_sha = git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, origin_sha, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to resolve source origin tree SHA", false, "");
    };
    const report = clone_backend.cloneTree(a, sw.work_path, work_path, m.compiled) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to clone source workspace tree", false, "");
    };
    if (report.backend == .copy_fallback) m.actual_backend_used.* = .copy_fallback;

    cow.cloneFilePreserveMtime(sw.index_path, index_path) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to copy source workspace index", false, "");
    };
    const new_env = makeGitEnv(ctx.repo.git_dir_path, work_path, index_path, env.environ_map, policy.ephemeral_patterns);
    const new_b0_tree = git.currentWorkTreeSha(a, env.io, new_env) catch origin_tree_sha;

    if (!std.mem.eql(u8, &new_b0_tree, &origin_tree_sha)) {
        if (args.require_clean) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "BORN_DIRTY", "source workspace mutated during clone window (--require-clean)", true, "retry when source workspace is quiescent");
        }
        m.born_dirty.* = true;
        m.effects.addDegradation(a, .{ .code = "BORN_DIRTY", .message = "source workspace mutated during clone window; workspace marked m.born_dirty.*" }) catch {};
        if (a.dupe(u8, "BORN_DIRTY: source workspace mutated during clone window")) |w| m.create_warnings.append(a, w) catch a.free(w) else |_| {}
        const subj = std.fmt.allocPrint(a, "metafs:base:{s}", .{new_node_id}) catch return .general_error;
        defer a.free(subj);
        const msg = git.formatCommitWithTrailers(a, subj, new_node_id, 0, .base, origin_sha, true) catch return .general_error;
        defer a.free(msg);
        var ct = git.runBareGit(a, env.io, ctx.repo.git_dir_path, &.{ "commit-tree", &new_b0_tree, "-p", &origin_sha, "-m", msg }, false, env.environ_map) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to synthesize born-dirty base commit", false, "");
        };
        defer ct.deinit(a);
        if (ct.exit_code != 0) return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to synthesize born-dirty base commit", false, "");
        m.base_commit_sha.* = git.parseShaHex(ct.stdout) orelse return .general_error;
        // Refresh index to match synthesized B0 cleanly.
        var add_res = git.runGitAddAll(a, env.io, new_env) catch return .general_error;
        add_res.deinit(a);
    } else {
        m.base_commit_sha.* = origin_sha;
    }
    git.updateRefCas(a, env.io, ctx.repo.git_dir_path, base_ref, m.base_commit_sha.*, git.zero_sha, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to publish base ref", false, "");
    };
    m.base_ref_sha_written.* = m.base_commit_sha.*;

    if (args.copy_build_cache) {
        const wds: []const core.WarmDirConfig = if (policy.parsed_cfg) |pc| pc.value.warm_dirs else &.{};
        copyBuildCacheDirs(a, env.io, clone_backend, sw.work_path, work_path, policy.policy_entries, wds, m.actual_backend_used, m.copied_build_dirs, m.create_warnings);
    }

    switch (m.seed_spec.*) {
        .none => {
            removeClonedIgnoredEntries(a, env.io, ctx.repo.git_dir_path, work_path, index_path, m.src_seed_excludes, env.environ_map, canon_ws_root, new_node_id, m.create_warnings) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to strip inherited ignored seeds for --seeds none", false, "");
            };
        },
        .host => {
            removeClonedIgnoredEntries(a, env.io, ctx.repo.git_dir_path, work_path, index_path, m.src_seed_excludes, env.environ_map, canon_ws_root, new_node_id, m.create_warnings) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to strip inherited ignored seeds before copying host seeds", false, "");
            };
            copyHostIgnoredSeeds(a, env.io, clone_backend, m.host_compiled, ctx.repo.host_root_path, ctx.repo.git_dir_path, work_path, policy.seed_include, m.host_seed_excludes, env.environ_map, m.actual_backend_used, m.seed_inputs_owned, m.host_seeds_opt, m.create_warnings) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to copy host ignored seeds", false, "");
            };
        },
        .workspace => |*seed_ws| {
            if (std.mem.eql(u8, seed_ws.node_id, sw.node_id)) {
                // Already cloned with cloneTree! Just copy seed metadata records.
                const srows = store.listSeedEntries(a, &ctx.db, sw.node_id) catch {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list source workspace seed entries", false, "");
                };
                m.src_seeds_opt.* = srows;
                for (srows) |ps| {
                    if (cow.policy.isExcluded(ps.rel_path, m.compiled)) continue;
                    m.seed_inputs_owned.append(a, .{
                        .rel_path = ps.rel_path,
                        .origin = .parent_inherited,
                        .entry_kind = ps.entry_kind,
                        .size_bytes = ps.size_bytes,
                        .mtime_ns = ps.mtime_ns,
                        .mode = ps.mode,
                        .sha256 = ps.sha256,
                    }) catch return .general_error;
                }
            } else {
                // Release source lock before locking distinct seed workspace (strictly <= 2 NodeLocks held).
                if (m.src_lock_opt.*) |*l| {
                    l.release();
                    m.src_lock_opt.* = null;
                }
                var seed_lock = store.NodeLock.acquire(env.io, ctx.locks_dir, seed_ws.node_id) catch {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire seed workspace lock", true, "retry");
                };
                defer seed_lock.release();
                const seed_id = a.dupe(u8, seed_ws.node_id) catch return .general_error;
                defer a.free(seed_id);
                const seed_name = a.dupe(u8, seed_ws.name) catch return .general_error;
                defer a.free(seed_name);
                const fresh_seed = (store.getWorkspaceById(a, &ctx.db, seed_id) catch {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to reload seed workspace", false, "");
                }) orelse {
                    return emitDeletedHintOrNotFound(a, env, ctx, t_cmd, "SEED_SOURCE_DELETED", seed_name, true);
                };
                seed_ws.deinit(a);
                seed_ws.* = fresh_seed;
                hydrateWs(a, ctx.repo_store, seed_ws);
                if (seed_ws.state != .ready) {
                    return cmd_ctx.emitWorkspaceNotReadyError(a, env, t_cmd, false, "seed source workspace", seed_ws.name, seed_ws.state);
                }
                if (store.hasRecoverableOpForNode(&ctx.db, seed_ws.node_id) catch {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to check seed workspace ops", false, "");
                }) {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "seed source workspace has a pending or needs_doctor operation", true, "run `metafs sys doctor --repair` first");
                }
                removeClonedIgnoredEntries(a, env.io, ctx.repo.git_dir_path, work_path, index_path, m.src_seed_excludes, env.environ_map, canon_ws_root, new_node_id, m.create_warnings) catch {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to strip inherited ignored seeds before copying --seeds workspace", false, "");
                };
                const srows = store.listSeedEntries(a, &ctx.db, seed_ws.node_id) catch {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list seed workspace entries", false, "");
                };
                m.src_seeds_opt.* = srows;
                copySeedsFromWorkspace(a, env.io, clone_backend, policy.rules, ctx.repo.git_dir_path, seed_ws, work_path, srows, env.environ_map, m.actual_backend_used, m.seed_inputs_owned, m.create_warnings) catch {};
            }
        },
    }
    return null;
}

fn materializeFromSnapshot(m: *CreateMaterializeState) ?core.ExitCode {
    const a = m.a;
    const env = m.env;
    const ctx = m.ctx;
    const t_cmd = m.t_cmd;
    const work_path = m.work_path;
    const index_path = m.index_path;
    const base_ref = m.base_ref;
    const clone_backend = m.clone_backend;
    const policy = m.policy;
    const origin_commit_sha_opt = m.origin_commit_sha_opt;
    const origin_sha = origin_commit_sha_opt.?;
    Dir.cwd().createDirPath(env.io, work_path) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create workspace work directory", false, "");
    };
    const new_env = makeGitEnv(ctx.repo.git_dir_path, work_path, index_path, env.environ_map, &.{});
    git.checkoutCommitToWorkTree(a, env.io, new_env, &origin_sha) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to checkout snapshot commit into workspace", false, "");
    };
    m.base_commit_sha.* = origin_sha;
    git.updateRefCas(a, env.io, ctx.repo.git_dir_path, base_ref, m.base_commit_sha.*, git.zero_sha, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to publish base ref", false, "");
    };
    m.base_ref_sha_written.* = m.base_commit_sha.*;

    switch (m.seed_spec.*) {
        .none => {},
        .host => {
            copyHostIgnoredSeeds(a, env.io, clone_backend, m.host_compiled, ctx.repo.host_root_path, ctx.repo.git_dir_path, work_path, policy.seed_include, m.host_seed_excludes, env.environ_map, m.actual_backend_used, m.seed_inputs_owned, m.host_seeds_opt, m.create_warnings) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to scan host ignored seeds", false, "");
            };
        },
        .workspace => |*sw| {
            const srows = store.listSeedEntries(a, &ctx.db, sw.node_id) catch return .general_error;
            m.src_seeds_opt.* = srows;
            copySeedsFromWorkspace(a, env.io, clone_backend, policy.rules, ctx.repo.git_dir_path, sw, work_path, srows, env.environ_map, m.actual_backend_used, m.seed_inputs_owned, m.create_warnings) catch {};
        },
    }
    return null;
}

fn emitCreateNameConflictError(
    a: std.mem.Allocator,
    env: ExecEnv,
    t_cmd: []const u8,
    ws_name: []const u8,
    existing_node_id: []const u8,
    existing_state: core.NodeState,
) core.ExitCode {
    const msg = switch (existing_state) {
        .corrupted => std.fmt.allocPrint(a, "workspace '{s}' ({s}) already exists in corrupted state", .{ ws_name, existing_node_id }) catch "workspace already exists in corrupted state",
        .creating, .deleting => std.fmt.allocPrint(a, "workspace '{s}' ({s}) already exists in '{s}' state", .{ ws_name, existing_node_id, existing_state.asString() }) catch "workspace already exists in transitional state",
        .ready => std.fmt.allocPrint(a, "workspace '{s}' ({s}) already exists", .{ ws_name, existing_node_id }) catch "an active workspace with this name already exists",
    };
    defer if (!std.mem.eql(u8, msg, "workspace already exists in corrupted state") and
        !std.mem.eql(u8, msg, "workspace already exists in transitional state") and
        !std.mem.eql(u8, msg, "an active workspace with this name already exists")) a.free(msg);

    const hint = switch (existing_state) {
        .corrupted => std.fmt.allocPrint(a, "run 'metafs sys doctor --repair' or 'metafs rm {s} --discard-unexported' before recreating", .{ws_name}) catch "run 'metafs sys doctor --repair' or 'metafs rm <name> --discard-unexported'",
        .creating, .deleting => std.fmt.allocPrint(a, "wait for concurrent create/rm on '{s}' to finish, or run 'metafs sys doctor --repair' if crashed", .{ws_name}) catch "wait for concurrent create/rm to finish or run 'metafs sys doctor --repair'",
        .ready => std.fmt.allocPrint(a, "choose another name, reuse '{s}', or remove it with 'metafs rm {s} [--discard-unexported]'", .{ ws_name, ws_name }) catch "choose another name or remove the existing workspace",
    };
    defer if (!std.mem.eql(u8, hint, "run 'metafs sys doctor --repair' or 'metafs rm <name> --discard-unexported'") and
        !std.mem.eql(u8, hint, "wait for concurrent create/rm to finish or run 'metafs sys doctor --repair'") and
        !std.mem.eql(u8, hint, "choose another name or remove the existing workspace")) a.free(hint);

    return json_mod.emitErrorDry(
        env.stdout,
        env.stderr,
        env.json,
        .state_conflict,
        t_cmd,
        env.dry_run,
        "NAME_CONFLICT",
        msg,
        existing_state == .creating or existing_state == .deleting,
        hint,
    );
}

fn cmdCreateWithLabel(env: ExecEnv, args: args_mod.CreateArgs, t_cmd: []const u8) core.ExitCode {
    const a = env.allocator;
    const t_start = nowMs(env.io);

    core.validateWorkspaceName(args.name) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_NAME", "workspace name violates v2 naming rules", false, "use 1..128 chars; forbid host, none, ., .., @, :, /, \\, whitespace/controls, and 40-hex SHAs");
    };

    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    // Check name uniqueness early (and re-check inside BEGIN IMMEDIATE).
    if (store.getWorkspaceByName(a, &ctx.db, ctx.repo.repo_id, args.name) catch null) |dup_val| {
        var dup = dup_val;
        defer dup.deinit(a);
        return emitCreateNameConflictError(a, env, t_cmd, args.name, dup.node_id, dup.state);
    }

    const from_raw = args.from orelse "host";
    const parsed_from_raw = core.parseTarget(from_raw) catch |err| switch (err) {
        error.InvalidSelector => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_SELECTOR", "invalid --from snapshot selector", false, "use host, <ws>, id:<id>, path:<dir>, <tree>@<sel>, pin:<name>, or <sha>"),
        error.InvalidPath => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_PATH", "invalid --from path:<dir>", false, ""),
        else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_REF", "invalid --from target reference", false, "use host, <ws>, id:<id>, path:<dir>, <tree>@<sel>, pin:<name>, or <sha>"),
    };
    const parsed_from = resolveParsedTargetPreferWs(a, &ctx, from_raw, parsed_from_raw) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to resolve --from target workspace", false, "");
    };

    var origin_kind_internal: CreateOriginKind = .host_tree;
    var src_ws_opt: ?store.WorkspaceRecord = null;
    defer if (src_ws_opt) |*w| w.deinit(a);
    var snap_res_opt: ?SnapshotResolution = null;
    defer if (snap_res_opt) |*sr| sr.deinit(a);

    switch (parsed_from) {
        .tree => |tref| {
            const resolved = switch (resolveParsedTreeOrErr(a, env, &ctx, t_cmd, tref, false)) {
                .ok => |r| r,
                .exit_code => |code| return code,
            };
            switch (resolved) {
                .host => origin_kind_internal = .host_tree,
                .workspace => |ws| {
                    origin_kind_internal = .ws_tree;
                    src_ws_opt = ws;
                },
            }
        },
        .snapshot => |sref| {
            origin_kind_internal = .snapshot;
            snap_res_opt = switch (resolveParsedSnapshotOrErr(a, env, &ctx, t_cmd, sref)) {
                .ok => |sr| sr,
                .exit_code => |code| return code,
            };
        },
    }

    if (origin_kind_internal == .ws_tree and src_ws_opt.?.state != .ready) {
        return cmd_ctx.emitWorkspaceNotReadyError(a, env, t_cmd, env.dry_run, "source workspace", src_ws_opt.?.name, src_ws_opt.?.state);
    }

    // Strict --seeds policy (Path B; zero silent ancestor/host fallback!).
    var seed_spec = switch (resolveCreateSeedSpec(a, env, &ctx, args, t_cmd, origin_kind_internal, &src_ws_opt, &snap_res_opt)) {
        .ok => |s| s,
        .exit_code => |code| return code,
    };
    defer seed_spec.deinit(a);

    const canon_ws_root = realPathOwned(a, env.io, ctx.repo.ws_root_path) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve ws_root path", false, "");
    };
    defer a.free(canon_ws_root);

    const probe_src: []const u8 = switch (origin_kind_internal) {
        .host_tree => ctx.repo.host_root_path,
        .ws_tree => src_ws_opt.?.work_path,
        .snapshot => ctx.repo.ws_root_path,
    };
    if (origin_kind_internal == .host_tree and isPathSameOrInside(canon_ws_root, probe_src) and !isPathSameOrInside(canon_ws_root, ctx.repo_store)) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "source directory must not contain ws_root outside <repo>/.metafs/", false, "");
    }

    const backend = cow.nativeBackend();
    const probe = backend.probeSameFs(probe_src, canon_ws_root) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "FS_PROBE_FAILED", "failed to probe filesystem", false, "");
    };
    const cross_fs_copy = !probe.same_fs;
    if (cross_fs_copy and !args.allow_cross_fs_copy) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "EXDEV_CROSS_FS", "source and ws_root are on different filesystems", false, "pass --ws-root on the same volume during sys init, or --allow-cross-fs-copy to opt into full copy fallback");
    }
    const clone_backend = if (cross_fs_copy) cow.CopyFallbackBackend.backend() else backend;
    var actual_backend_used: core.BackendUsed = if (cross_fs_copy) .copy_fallback else switch (probe.cow_capability) {
        .apfs_clonefile => .apfs_clonefile,
        .linux_ficlone => .linux_ficlone,
        .linux_btrfs_subvol => .linux_btrfs_subvol,
        .copy_fallback => .copy_fallback,
    };

    var policy = loadComposedPolicy(a, env.io, ctx.repo.host_root_path, ctx.repo.default_adapters_json, ctx.repo.default_excludes_json, args.config_path, args.excludes.slice()) catch |err| switch (err) {
        error.FileNotFound => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "--config file does not exist", false, "pass a valid --config <path>"),
        error.LegacyAdaptersRemoved => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "CONFIG_V1_ADAPTERS_REMOVED", "adapters were removed in v2.0.0; declare warm_dirs / exclude_dirs instead", false, "update .metafs.json to version 2"),
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json / .metafs/config.json configuration", false, "fix syntax or unknown fields in config JSON"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "POLICY_LOAD_FAILED", "failed to load repository policy", false, ""),
    };
    defer policy.deinit(a);

    const cfg_val = policy.cfgValue();
    if (cfg_val.bindings) |*bcfg| {
        core.validateBindingsConfig(bcfg) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid bindings configuration in .metafs.json / .metafs/config.json", false, "check bindings port_pool, ports, dirs, shared, and env templates");
        };
    }
    if (cfg_val.slots) |*scfg| {
        core.validateSlotsConfig(scfg) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid slots configuration in .metafs.json / .metafs/config.json", false, "check slots kind, scope, values, pool, and template syntax");
        };
    }
    var host_res_cfg_opt = loadOptionalHostResourcesConfig(a, env.io, ctx.metafs_home, ctx.res_fallback_local) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid ~/.metafs/resources.json configuration", false, "check port_range and pools syntax in resources.json");
    };
    defer if (host_res_cfg_opt) |*hc| hc.deinit();
    if (checkMinFreeDiskSpace(env, t_cmd, canon_ws_root, cfg_val.min_free_disk_mb)) |code| return code;

    // Pre-clone nested `.git` check for live tree sources.
    var src_nested_git_excludes: std.ArrayList([]u8) = .empty;
    defer {
        for (src_nested_git_excludes.items) |p| a.free(p);
        src_nested_git_excludes.deinit(a);
    }
    if (checkSourceNestedGit(a, env, &ctx, t_cmd, origin_kind_internal, probe_src, &src_ws_opt, &policy, &src_nested_git_excludes)) |code| return code;
    var host_nested_git_excludes: std.ArrayList([]u8) = .empty;
    defer {
        for (host_nested_git_excludes.items) |p| a.free(p);
        host_nested_git_excludes.deinit(a);
    }
    if (seed_spec == .host and origin_kind_internal != .host_tree) {
        if (git.listIgnoredDirs(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, env.environ_map)) |h_ign| {
            defer git.freeStringSlice(a, h_ign);
            if (h_ign.len > 0) {
                if (git.collectIgnoredNestedGitPaths(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, h_ign, env.environ_map)) |auto_excl| {
                    defer git.freeStringSlice(a, auto_excl);
                    for (auto_excl) |p| {
                        const dup = a.dupe(u8, p) catch continue;
                        host_nested_git_excludes.append(a, dup) catch a.free(dup);
                    }
                } else |_| {}
            }
        } else |_| {}
    }

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer freeOwnedStrs(a, &owned_strs);
    var create_warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (create_warnings.items) |w| a.free(w);
        create_warnings.deinit(a);
    }

    const new_node_id = store.generateId(a, "ws", env.io) catch return .general_error;
    defer a.free(new_node_id);
    const node_dir = Dir.path.join(a, &.{ canon_ws_root, new_node_id }) catch return .general_error;
    defer a.free(node_dir);
    const work_path = Dir.path.join(a, &.{ node_dir, "work" }) catch return .general_error;
    defer a.free(work_path);
    const index_path = Dir.path.join(a, &.{ node_dir, "index" }) catch return .general_error;
    defer a.free(index_path);
    const base_ref = git.formatBaseRef(a, new_node_id) catch return .general_error;
    defer a.free(base_ref);

    // Strictly <= 2 NodeLocks: lock live source/seed workspace FIRST (if any), then new_node!
    var src_lock_opt: ?store.NodeLock = null;
    defer if (src_lock_opt) |*l| l.release();
    const lock_src_id: ?[]const u8 = if (origin_kind_internal == .ws_tree)
        src_ws_opt.?.node_id
    else switch (seed_spec) {
        .workspace => |*sw| sw.node_id,
        else => null,
    };

    if (!env.dry_run) {
        if (lock_src_id) |sid| {
            src_lock_opt = store.NodeLock.acquire(env.io, ctx.locks_dir, sid) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire source workspace lock", true, "retry");
            };
        }
    }

    // Reload live source workspace (and seed workspace when locked via src_lock_opt) under lock.
    if (origin_kind_internal == .ws_tree) {
        const sid = src_ws_opt.?.node_id;
        const fresh_src = (store.getWorkspaceById(a, &ctx.db, sid) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to reload source workspace", false, "");
        }) orelse {
            return emitDeletedHintOrNotFound(a, env, &ctx, t_cmd, "TARGET_NOT_FOUND", src_ws_opt.?.name, false);
        };
        src_ws_opt.?.deinit(a);
        src_ws_opt = fresh_src;
        hydrateWs(a, ctx.repo_store, &src_ws_opt.?);
        if (src_ws_opt.?.state != .ready) {
            return cmd_ctx.emitWorkspaceNotReadyError(a, env, t_cmd, env.dry_run, "source workspace", src_ws_opt.?.name, src_ws_opt.?.state);
        }
        if (store.hasRecoverableOpForNode(&ctx.db, sid) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to check source workspace ops", false, "run `metafs sys doctor`");
        }) {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "NODE_BUSY", "source workspace has a pending or needs_doctor operation", true, "run `metafs sys doctor --repair` first");
        }
    } else if (seed_spec == .workspace) {
        const seed_id = seed_spec.workspace.node_id;
        const seed_name = a.dupe(u8, seed_spec.workspace.name) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "out of memory", false, "");
        };
        defer a.free(seed_name);
        const fresh_seed = (store.getWorkspaceById(a, &ctx.db, seed_id) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to reload seed workspace", false, "run `metafs sys doctor`");
        }) orelse {
            return emitDeletedHintOrNotFound(a, env, &ctx, t_cmd, "SEED_SOURCE_DELETED", seed_name, true);
        };
        seed_spec.workspace.deinit(a);
        seed_spec.workspace = fresh_seed;
        hydrateWs(a, ctx.repo_store, &seed_spec.workspace);
        if (seed_spec.workspace.state != .ready) {
            return cmd_ctx.emitWorkspaceNotReadyError(a, env, t_cmd, env.dry_run, "seed source workspace", seed_spec.workspace.name, seed_spec.workspace.state);
        }
        if (!env.dry_run and (store.hasRecoverableOpForNode(&ctx.db, seed_id) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to check seed workspace ops", false, "");
        })) {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "NODE_BUSY", "seed source workspace has a pending or needs_doctor operation", true, "run `metafs sys doctor --repair` first");
        }
    }

    // Check source dirtiness and perform pre-flight policy reconciliation BEFORE creating dirs.
    var pre_host_head_sha: ?[40]u8 = null;
    var pre_host_dirty = false;
    var origin_commit_sha_opt: ?[40]u8 = null;
    var origin_public_base_opt: ?[40]u8 = null;
    var origin_source_node_id: ?[]const u8 = null;
    var origin_source_name: ?[]const u8 = null;
    var db_origin_kind: core.OriginKind = .host;
    var inherited_host_dirty_state: core.HostDirtyState = .clean;

    switch (origin_kind_internal) {
        .host_tree => {
            db_origin_kind = .host;
            origin_source_name = "host";
            pre_host_head_sha = git.readHeadSha(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, env.environ_map) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to inspect host git HEAD", false, "");
            };
            pre_host_dirty = probeHostDirtyViaStatus(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, policy.ephemeral_patterns, env.environ_map) catch false;
            if (pre_host_dirty and args.no_snap_source) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SOURCE_DIRTY", "host repository has uncommitted changes and --no-snap-source was specified", false, "commit host changes or omit --no-snap-source");
            }
            const tracked = git.listTrackedFiles(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, env.environ_map) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to list host tracked files", false, "");
            };
            defer git.freeStringSlice(a, tracked);
            var conflict_msg: ?[]u8 = null;
            defer if (conflict_msg) |m| a.free(m);
            reconcilePolicyWithTrackedFiles(a, &policy, tracked, &conflict_msg) catch |err| switch (err) {
                error.TrackedPathExcluded => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", conflict_msg orelse "explicit exclude rule collides with tracked file", false, "remove conflicting exclude rule"),
                else => return .general_error,
            };
            if (pre_host_head_sha) |hsha| {
                origin_commit_sha_opt = hsha;
                origin_public_base_opt = hsha;
            }
        },
        .ws_tree => {
            const sw = &src_ws_opt.?;
            db_origin_kind = .workspace;
            origin_source_node_id = sw.node_id;
            origin_source_name = sw.name;
            const cur_sha = git.parseShaHex(sw.cursor_commit_sha) orelse {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "source workspace lacks valid cursor_commit_sha", false, "");
            };
            var sw_eph = loadNodeEphemeralExcludes(a, &ctx.db, sw.node_id) catch return .general_error;
            defer sw_eph.deinit(a);
            const sw_env = makeGitEnv(ctx.repo.git_dir_path, sw.work_path, sw.index_path, env.environ_map, sw_eph.patterns);
            const clean = git.isWorkTreeCleanAgainst(a, env.io, sw_env, &cur_sha) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to inspect source workspace cleanliness", false, "");
            };
            if (!clean) {
                if (args.no_snap_source) {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SOURCE_DIRTY", "source workspace is dirty and --no-snap-source was specified", false, "run `metafs snap` on the source workspace or omit --no-snap-source");
                }
                if (env.dry_run) {
                    const pred_seq: u64 = @intCast(@max(@as(i64, 1), sw.next_seq));
                    const pred_hr = git.formatHeadRef(a, sw.node_id) catch return .general_error;
                    defer a.free(pred_hr);
                    effects.addSnapshotCreated(a, .{
                        .sha = ownStr(a, &owned_strs, &cur_sha) catch "",
                        .node_id = ownStr(a, &owned_strs, sw.node_id) catch "",
                        .seq = pred_seq,
                        .kind = .snap,
                        .reason = .auto_snap_source,
                    }) catch {};
                    effects.addRefWritten(a, .{
                        .ref = ownStr(a, &owned_strs, pred_hr) catch "",
                        .old_sha = ownStr(a, &owned_strs, &cur_sha) catch null,
                        .new_sha = ownStr(a, &owned_strs, &cur_sha) catch "",
                    }) catch {};
                    effects.addWorkspaceMutated(a, .{
                        .node_id = ownStr(a, &owned_strs, sw.node_id) catch "",
                        .name = ownStr(a, &owned_strs, sw.name) catch "",
                        .action = .snapped,
                    }) catch {};
                    origin_commit_sha_opt = cur_sha;
                } else {
                    const auto_msg = std.fmt.allocPrint(a, "auto-snap before create {s}", .{args.name}) catch return .general_error;
                    defer a.free(auto_msg);
                    var snap_out = switch (snapWorkspaceLocked(a, env, &ctx, sw, auto_msg, .auto_snap_source, t_cmd, null, &effects, &owned_strs, &create_warnings)) {
                        .ok => |s| s,
                        .exit_code => |code| return code,
                    };
                    defer snap_out.deinit(a);
                    core.rv.hit(.create_from_ws_auto_snap);
                    origin_commit_sha_opt = snap_out.sha;
                }
            } else {
                origin_commit_sha_opt = cur_sha;
            }
            if (sw.public_base_sha) |pbs| {
                origin_public_base_opt = git.parseShaHex(pbs);
            }
            if (origin_public_base_opt == null) {
                origin_public_base_opt = git.parseShaHex(sw.base_commit_sha);
            }
            inherited_host_dirty_state = sw.host_dirty_state;
            var conflict_msg: ?[]u8 = null;
            defer if (conflict_msg) |m| a.free(m);
            reconcilePolicyRulesForOrigin(a, env.io, ctx.repo.git_dir_path, env.environ_map, &policy, origin_commit_sha_opt.?, &conflict_msg) catch |err| switch (err) {
                error.TrackedPathExcluded => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_CONFIG", conflict_msg orelse "exclude rule collides with tracked file", false, ""),
                else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to inspect tracked files at origin commit", false, ""),
            };
        },
        .snapshot => {
            const sr = &snap_res_opt.?;
            db_origin_kind = sr.origin_kind;
            origin_commit_sha_opt = sr.sha;
            origin_source_node_id = sr.source_node_id;
            origin_source_name = sr.source_name;
            const inh = resolveSnapshotInheritance(a, env.io, &ctx, sr, env.environ_map) catch |err| switch (err) {
                error.PrepareFailed, error.StepFailed, error.ExecFailed, error.Busy, error.OpenFailed, error.InvalidEnum, error.InvalidInput => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to resolve snapshot source inheritance", false, ""),
                else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to inspect snapshot commit trailers", false, ""),
            };
            origin_public_base_opt = inh.public_base_sha;
            inherited_host_dirty_state = inh.host_dirty_state;
            var conflict_msg: ?[]u8 = null;
            defer if (conflict_msg) |m| a.free(m);
            reconcilePolicyRulesForOrigin(a, env.io, ctx.repo.git_dir_path, env.environ_map, &policy, sr.sha, &conflict_msg) catch |err| switch (err) {
                error.TrackedPathExcluded => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_CONFIG", conflict_msg orelse "exclude rule collides with tracked file", false, ""),
                else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to inspect tracked files at snapshot commit", false, ""),
            };
        },
    }

    // Copy policy warnings AFTER origin reconciliation.
    for (policy.warnings.items) |pw| {
        if (a.dupe(u8, pw)) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
    }
    if (policy.parsed_cfg == null) {
        if (exec_env.decodeStringListJson(a, ctx.repo.default_adapters_json) catch null) |legacy_adapters| {
            defer exec_env.freeStringList(a, legacy_adapters);
            if (legacy_adapters.len > 0) {
                if (a.dupe(u8, "legacy v1 repo default_adapters are ignored in v2; declare exclude_dirs / warm_dirs in .metafs.json or .metafs/config.json (and run `metafs sys gc --purge-warm-cache` to reclaim legacy warm caches)")) |w| {
                    create_warnings.append(a, w) catch a.free(w);
                } else |_| {}
            }
        }
    }

    const port_range: store.PortRangeConfig = if (host_res_cfg_opt) |hc| hc.value.port_range else .{};

    const origin_step_id: ?[]u8 = if (!env.dry_run and origin_kind_internal == .ws_tree)
        (store.latestStepIdForNode(a, &ctx.db, src_ws_opt.?.node_id) catch null)
    else
        null;
    defer if (origin_step_id) |oid| a.free(oid);

    // Dry-run path: validate pool/port capacity read-only, allocate predicted slot/bindings, emit isomorphic Effects, zero writes!
    if (env.dry_run) {
        return emitCreateDryRun(
            a,
            env,
            &ctx,
            args,
            t_cmd,
            t_start,
            from_raw,
            if (origin_kind_internal == .snapshot) null else probe_src,
            origin_kind_internal,
            db_origin_kind,
            origin_commit_sha_opt,
            origin_public_base_opt,
            origin_source_node_id,
            origin_source_name,
            pre_host_head_sha,
            pre_host_dirty,
            inherited_host_dirty_state,
            &seed_spec,
            &policy,
            cfg_val,
            host_res_cfg_opt,
            port_range,
            new_node_id,
            node_dir,
            work_path,
            index_path,
            base_ref,
            cross_fs_copy,
            actual_backend_used,
            &effects,
            &owned_strs,
            &create_warnings,
        );
    }

    // Acquire NodeLock(new_node) strictly after src_lock_opt.
    var new_lock = store.NodeLock.acquire(env.io, ctx.locks_dir, new_node_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire new workspace lock", true, "retry");
    };
    defer new_lock.release();

    const op_id = store.generateId(a, "op", env.io) catch return .general_error;
    defer a.free(op_id);
    const host_alloc_token = store.generateId(a, "tok", env.io) catch return .general_error;
    defer a.free(host_alloc_token);
    const stored_work_path = store.toRelProjectPath(a, ctx.repo_store, work_path) catch return .general_error;
    defer a.free(stored_work_path);
    const stored_index_path = store.toRelProjectPath(a, ctx.repo_store, index_path) catch return .general_error;
    defer a.free(stored_index_path);

    var slot_kvs: std.ArrayList(core.SlotKv) = .empty;
    defer {
        for (slot_kvs.items) |kv| {
            a.free(kv.key);
            a.free(kv.value);
        }
        slot_kvs.deinit(a);
    }
    var host_ports_override: ?[]core.FrozenPort = null;
    defer if (host_ports_override) |hp| {
        for (hp) |p| a.free(p.name);
        a.free(hp);
    };

    var allocated_slot: i64 = 0;
    var finalized = false;
    var step1_committed = false;
    var base_ref_sha_written: ?[40]u8 = null;
    defer if (step1_committed and !finalized) {
        // Only record intermediate `.needs_doctor` before synchronous rollback when
        // `METAFS_LEDGER_TRACE` is enabled (to emit TLA+ `CrashPendingCreate -> DoctorRepairCreate`);
        // otherwise keep `op` `.pending` with live PID under `new_lock` so concurrent `sys doctor`
        // never observes a transient `.needs_doctor` row.
        if (store.ledger_trace.isEnabled()) {
            const pre_fail_ts = nowMs(env.io);
            store.finishOp(&ctx.db, op_id, .needs_doctor, "create failed; rolling back", pre_fail_ts) catch {};
            store.ledger_trace.emitRepoPlaneEvent(a, .CrashPendingCreate, ctx.repo.repo_id, new_node_id, host_alloc_token, &ctx.db, ctx.resDb());
        }

        var host_release_ok = true;
        {
            if (store.HostResourceLock.acquire(env.io, ctx.res_locks_dir)) |hlock_val| {
                var hlock = hlock_val;
                defer hlock.release();
                const rdb = ctx.resDb();
                if (rdb.beginImmediate()) |_| {
                    if (store.releaseAllHostAllocations(rdb, host_alloc_token)) |_| {
                        rdb.commit() catch {
                            rdb.rollback();
                            host_release_ok = false;
                        };
                    } else |_| {
                        rdb.rollback();
                        host_release_ok = false;
                    }
                } else |_| {
                    host_release_ok = false;
                }
            } else |_| {
                host_release_ok = false;
            }
        }
        var ref_cleanup_failed = false;
        if (base_ref_sha_written) |bsha| {
            git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, base_ref, bsha, env.environ_map) catch {
                const still = git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, base_ref, env.environ_map) catch null;
                if (still != null) ref_cleanup_failed = true;
            };
        }
        const work_exists = blk_w: {
            _ = Dir.cwd().statFile(env.io, work_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => break :blk_w false,
                else => break :blk_w true,
            };
            break :blk_w true;
        };
        const fail_ts = nowMs(env.io);
        _ = store.releaseProjectAllocationsForNode(&ctx.db, new_node_id) catch {};
        if (!work_exists and !ref_cleanup_failed and host_release_ok) {
            store.deleteAbortedCreatingWorkspace(&ctx.db, new_node_id) catch {
                store.transitionWorkspaceState(&ctx.db, new_node_id, .creating, .corrupted, fail_ts) catch {};
            };
        } else {
            store.transitionWorkspaceState(&ctx.db, new_node_id, .creating, .corrupted, fail_ts) catch {};
        }
        if (!ref_cleanup_failed and host_release_ok) {
            store.finishOp(&ctx.db, op_id, .aborted, "create failed", fail_ts) catch {};
            store.ledger_trace.emitRepoPlaneEvent(a, .DoctorRepairCreate, ctx.repo.repo_id, new_node_id, host_alloc_token, &ctx.db, ctx.resDb());
        } else {
            store.markOpStatus(
                &ctx.db,
                op_id,
                .needs_doctor,
                if (ref_cleanup_failed) "create failed; orphan base ref cleanup failed" else "create failed; host resource release failed",
                fail_ts,
            ) catch {};
        }
        cleanupPartialNodeDir(a, canon_ws_root, new_node_id);
        bindings_cli.cleanupRuntimeNodeDir(a, env.io, ctx.repo_store, new_node_id);
    };

    // Step 1 (`state.db` tx) + Step 2 (`resources.db` tx):
    // When project-scoped `kind: "port"` slots exist, hold `HostResourceLock` across Step 1 and Step 2
    // (`RepoNodeLock -> HostResourceLock -> single DB BEGIN IMMEDIATE`, zero nested dual-DB transactions)
    // so concurrent creates can never assign overlapping ports across project and host planes.
    {
        var has_proj_port_slot = false;
        if (cfg_val.slots) |*scfg| {
            for (scfg.map.values()) |sdef| {
                if (sdef.effectiveScope() == .project and sdef.kind == .port) {
                    has_proj_port_slot = true;
                    break;
                }
            }
        }

        var cross_plane_hlock_opt: ?store.HostResourceLock = null;
        defer if (cross_plane_hlock_opt) |*hl| hl.release();
        if (has_proj_port_slot) {
            cross_plane_hlock_opt = store.HostResourceLock.acquire(env.io, ctx.res_locks_dir) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire host resource lock", true, "retry");
            };
        }

        {
            // Snapshot active host ports BEFORE starting `state.db` transaction (zero dual-DB tx).
            var step1_exclude_ports: std.ArrayList(u16) = .empty;
            defer step1_exclude_ports.deinit(a);
            if (has_proj_port_slot) {
                appendUsedPortsSliceReadOnly(a, ctx.resDb(), "host_resource_allocations", "SELECT item_key FROM host_resource_allocations WHERE pool_name = ?;", "__ports__", &step1_exclude_ports) catch return .general_error;
            }

            ctx.db.beginImmediate() catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin create reservation", true, "retry");
            };
            var committed = false;
            defer if (!committed) ctx.db.rollback();

            if (store.getWorkspaceByName(a, &ctx.db, ctx.repo.repo_id, args.name) catch null) |dup_val| {
                var dup = dup_val;
                defer dup.deinit(a);
                return emitCreateNameConflictError(a, env, t_cmd, args.name, dup.node_id, dup.state);
            }
            allocated_slot = store.allocateSmallestFreeSlot(&ctx.db, ctx.repo.repo_id) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to allocate workspace slot", true, "retry");
            };
            if (has_proj_port_slot) {
                // Include sibling project-scoped ports so `bindings.ports` reservation skips them accurately.
                appendUsedPortsSliceReadOnly(a, &ctx.db, "project_slot_allocations", "SELECT item_key FROM project_slot_allocations WHERE pool_name = ?;", "__ports__", &step1_exclude_ports) catch return .general_error;
                if (cfg_val.bindings) |bcfg| {
                    if (bcfg.ports.len > 0) {
                        const eff_max: u16 = if (host_res_cfg_opt == null and bcfg.port_pool.base > port_range.max) 65535 else port_range.max;
                        const eff_min: u16 = blk_bmin: {
                            const slot_u64: u64 = @intCast(@max(@as(i64, 0), allocated_slot));
                            const off = std.math.mul(u64, slot_u64, @as(u64, bcfg.port_pool.stride)) catch break :blk_bmin port_range.min;
                            const cand = std.math.add(u64, @as(u64, bcfg.port_pool.base), off) catch break :blk_bmin port_range.min;
                            if (cand <= eff_max) break :blk_bmin @intCast(cand);
                            break :blk_bmin port_range.min;
                        };
                        var cur: u32 = eff_min;
                        var reserved_bports: usize = 0;
                        while (reserved_bports < bcfg.ports.len and cur <= eff_max) : (cur += 1) {
                            const p: u16 = @intCast(cur);
                            var already = false;
                            for (step1_exclude_ports.items) |ep| {
                                if (ep == p) {
                                    already = true;
                                    break;
                                }
                            }
                            if (already) continue;
                            step1_exclude_ports.append(a, p) catch return .general_error;
                            reserved_bports += 1;
                        }
                    }
                }
            }
            const now = nowMs(env.io);
            store.insertWorkspace(&ctx.db, .{
                .node_id = new_node_id,
                .repo_id = ctx.repo.repo_id,
                .name = args.name,
                .state = .creating,
                .backend_used = actual_backend_used,
                .work_path = stored_work_path,
                .index_path = stored_index_path,
                .origin_commit_sha = if (origin_commit_sha_opt) |*s| s[0..] else null,
                .origin_kind = db_origin_kind,
                .origin_source_node_id = origin_source_node_id,
                .origin_source_name = origin_source_name,
                .created_at_ms = now,
                .updated_at_ms = now,
                .slot = allocated_slot,
                .host_alloc_token = host_alloc_token,
            }) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NAME_CONFLICT", "failed to reserve workspace row", false, "retry with a unique name");
            };
            if (cfg_val.slots) |*scfg| {
                const skeys = scfg.map.keys();
                const svals = scfg.map.values();
                for (skeys, svals) |sname, sdef| {
                    if (sdef.effectiveScope() != .project) continue;
                    switch (sdef.kind) {
                        .pool => {
                            const pool_name = if (sdef.pool) |p| (if (p.len > 0) p else sname) else sname;
                            const item = store.claimProjectPoolItem(a, &ctx.db, pool_name, sname, sdef.values, new_node_id, now) catch |err| switch (err) {
                                error.SlotResourceExhausted => {
                                    const msg = std.fmt.allocPrint(a, "project slot pool '{s}' (slot '{s}', capacity={d}) is exhausted", .{ pool_name, sname, sdef.values.len }) catch "project slot pool exhausted";
                                    defer if (!std.mem.eql(u8, msg, "project slot pool exhausted")) a.free(msg);
                                    return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SLOT_RESOURCE_EXHAUSTED", msg, false, "remove an unused workspace with `metafs rm <ws>` or expand `slots.<name>.values` in .metafs.json / .metafs/config.json");
                                },
                                else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to claim project slot pool", false, "verify <repo>/.metafs/state.db integrity"),
                            };
                            defer store.freePoolItem(a, item);
                            flattenPoolItemToSlots(a, sname, item, &slot_kvs) catch return .general_error;
                        },
                        .port => {
                            const port = store.claimProjectPortExcluding(a, &ctx.db, "__ports__", sname, new_node_id, port_range.min, port_range.max, now, step1_exclude_ports.items) catch |err| switch (err) {
                                error.SlotResourceExhausted => {
                                    const msg = std.fmt.allocPrint(a, "project port range [{d}..{d}] is exhausted for slot '{s}'", .{ port_range.min, port_range.max, sname }) catch "project port range is exhausted";
                                    defer if (!std.mem.eql(u8, msg, "project port range is exhausted")) a.free(msg);
                                    return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SLOT_RESOURCE_EXHAUSTED", msg, false, "remove an unused workspace with `metafs rm <ws>` or widen port_range in ~/.metafs/resources.json");
                                },
                                else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to claim project port", false, "verify <repo>/.metafs/state.db integrity"),
                            };
                            const v = std.fmt.allocPrint(a, "{d}", .{port}) catch return .general_error;
                            appendOwnedSlotKv(a, &slot_kvs, sname, v) catch return .general_error;
                        },
                        .@"const", .template => {},
                    }
                }
            }
            const op_payload = serializeCreateCloneTree(a, .{
                .seq = 0,
                .git_ref = base_ref,
                .expected_old_sha = &git.zero_sha,
                .host_alloc_token = host_alloc_token,
            }) catch |err| switch (err) {
                error.InvariantViolation => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_INVARIANT_VIOLATION", "create clone_tree payload violated runtime invariant", false, ""),
                else => return .general_error,
            };
            defer a.free(op_payload);
            store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, new_node_id, .create, .clone_tree, op_payload, currentPid(), now) catch |err| switch (err) {
                error.InvalidStateTransition, error.InvariantViolation => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_INVARIANT_VIOLATION", "create op state machine rejected beginOp", false, ""),
                else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to record op_journal", true, "retry"),
            };
            ctx.db.commit() catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit create reservation", true, "retry");
            };
            committed = true;
            step1_committed = true;
            store.ledger_trace.emitRepoPlaneEvent(a, .CreateStep1_Begin, ctx.repo.repo_id, new_node_id, host_alloc_token, &ctx.db, ctx.resDb());
        }

        if (claimCreateHostResources(
            a,
            env,
            &ctx,
            t_cmd,
            cfg_val,
            host_res_cfg_opt,
            port_range,
            allocated_slot,
            new_node_id,
            host_alloc_token,
            cross_plane_hlock_opt != null,
            &host_ports_override,
            &slot_kvs,
        )) |code| return code;
    }

    Dir.cwd().createDirPath(env.io, node_dir) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create node directory", false, "");
    };
    writeMetadataNeverIndex(a, env.io, node_dir);

    var base_commit_sha: [40]u8 = undefined;
    var public_base_opt: ?[40]u8 = origin_public_base_opt;
    var host_dirty_state: core.HostDirtyState = inherited_host_dirty_state;
    var born_dirty = false;
    var seed_inputs_owned: std.ArrayList(store.SeedEntryInput) = .empty;
    defer seed_inputs_owned.deinit(a);
    var host_seeds_opt: ?[]git.SeedEntry = null;
    defer if (host_seeds_opt) |hs| git.freeSeedEntries(a, hs);
    var src_seeds_opt: ?[]store.SeedEntryRecord = null;
    defer if (src_seeds_opt) |ss| store.freeRecords(store.SeedEntryRecord, a, ss);
    var copied_build_dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (copied_build_dirs.items) |d| a.free(d);
        copied_build_dirs.deinit(a);
    }

    var clone_rules: std.ArrayList(core.PolicyRule) = .empty;
    defer clone_rules.deinit(a);
    clone_rules.appendSlice(a, policy.rules) catch return .general_error;
    for (src_nested_git_excludes.items) |p| {
        clone_rules.append(a, .{
            .rel_pattern = p,
            .policy = .excluded_git,
            .source_rule = "builtin:nested_git",
            .placement = .in_work_tree,
            .seed_mode = .empty,
        }) catch return .general_error;
    }
    const compiled: core.CompiledPolicy = .{ .rules = clone_rules.items };

    var src_seed_excludes: std.ArrayList([]const u8) = .empty;
    defer src_seed_excludes.deinit(a);
    src_seed_excludes.appendSlice(a, policy.ephemeral_patterns) catch return .general_error;
    for (src_nested_git_excludes.items) |p| src_seed_excludes.append(a, p) catch return .general_error;

    var host_clone_rules: std.ArrayList(core.PolicyRule) = .empty;
    defer host_clone_rules.deinit(a);
    var host_seed_excludes_buf: std.ArrayList([]const u8) = .empty;
    defer host_seed_excludes_buf.deinit(a);
    var host_compiled_val: core.CompiledPolicy = compiled;
    const host_compiled_ptr: *const core.CompiledPolicy = if (origin_kind_internal == .host_tree) &compiled else blk: {
        host_clone_rules.appendSlice(a, policy.rules) catch return .general_error;
        for (host_nested_git_excludes.items) |p| {
            host_clone_rules.append(a, .{
                .rel_pattern = p,
                .policy = .excluded_git,
                .source_rule = "builtin:nested_git",
                .placement = .in_work_tree,
                .seed_mode = .empty,
            }) catch return .general_error;
        }
        host_compiled_val = .{ .rules = host_clone_rules.items };
        break :blk &host_compiled_val;
    };
    const host_seed_excludes_slice: []const []const u8 = if (origin_kind_internal == .host_tree) src_seed_excludes.items else blk: {
        host_seed_excludes_buf.appendSlice(a, policy.ephemeral_patterns) catch return .general_error;
        for (host_nested_git_excludes.items) |p| host_seed_excludes_buf.append(a, p) catch return .general_error;
        break :blk host_seed_excludes_buf.items;
    };

    var mat_state: CreateMaterializeState = .{
        .a = a,
        .env = env,
        .ctx = &ctx,
        .args = args,
        .t_cmd = t_cmd,
        .canon_ws_root = canon_ws_root,
        .new_node_id = new_node_id,
        .node_dir = node_dir,
        .work_path = work_path,
        .index_path = index_path,
        .base_ref = base_ref,
        .clone_backend = clone_backend,
        .compiled = &compiled,
        .host_compiled = host_compiled_ptr,
        .src_seed_excludes = src_seed_excludes.items,
        .host_seed_excludes = host_seed_excludes_slice,
        .policy = &policy,
        .seed_spec = &seed_spec,
        .pre_host_head_sha = pre_host_head_sha,
        .pre_host_dirty = pre_host_dirty,
        .origin_commit_sha_opt = origin_commit_sha_opt,
        .src_ws_opt = &src_ws_opt,
        .src_lock_opt = &src_lock_opt,
        .actual_backend_used = &actual_backend_used,
        .base_ref_sha_written = &base_ref_sha_written,
        .base_commit_sha = &base_commit_sha,
        .public_base_opt = &public_base_opt,
        .host_dirty_state = &host_dirty_state,
        .born_dirty = &born_dirty,
        .seed_inputs_owned = &seed_inputs_owned,
        .host_seeds_opt = &host_seeds_opt,
        .src_seeds_opt = &src_seeds_opt,
        .copied_build_dirs = &copied_build_dirs,
        .effects = &effects,
        .owned_strs = &owned_strs,
        .create_warnings = &create_warnings,
    };
    const mat_err: ?core.ExitCode = switch (origin_kind_internal) {
        .host_tree => materializeFromHostTree(&mat_state),
        .ws_tree => materializeFromWsTree(&mat_state),
        .snapshot => materializeFromSnapshot(&mat_state),
    };
    if (mat_err) |code| return code;

    const fp = serializeCreateBaseFrozen(a, .{
        .seq = 0,
        .git_ref = base_ref,
        .expected_old_sha = &git.zero_sha,
        .proposed_sha = &base_commit_sha,
        .host_alloc_token = host_alloc_token,
    }) catch |err| switch (err) {
        error.InvariantViolation => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_INVARIANT_VIOLATION", "create base_frozen payload violated runtime invariant", false, ""),
        else => return .general_error,
    };
    defer a.free(fp);
    store.updateOpStep(&ctx.db, op_id, .base_frozen, fp, nowMs(env.io)) catch |err| switch (err) {
        error.InvalidStateTransition, error.InvariantViolation => {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_INVARIANT_VIOLATION", "create op state machine rejected base_frozen step", false, "");
        },
        else => {},
    };
    if (comptime builtin.is_test) {
        if (commands.test_failpoint == .create_after_base_frozen) {
            commands.test_failpoint = .none;
            finalized = true;
            return .general_error;
        }
    }

    if (cross_fs_copy) {
        if (a.dupe(u8, "cross-fs copy fallback used: source and ws_root are on different filesystems")) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
        effects.addDegradation(a, .{ .code = "COPY_FALLBACK", .message = "cross-fs copy fallback used" }) catch {};
    } else if (actual_backend_used == .copy_fallback) {
        if (a.dupe(u8, "copy_fallback used")) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
        effects.addDegradation(a, .{ .code = "COPY_FALLBACK", .message = "copy_fallback used" }) catch {};
    }

    // Declarative `warm_dirs` CoW seeding (language-agnostic).
    var warm_rep = warm_cache.probeAndSeedWarmDirsWithReport(
        a,
        env.io,
        ctx.repo_store,
        work_path,
        cfg_val.warm_dirs,
        backend,
        false,
        copied_build_dirs.items,
        null,
        &owned_strs,
    ) catch warm_cache.WarmSeedReport{};
    defer warm_rep.deinit(a);
    const warm_cache_live = warm_rep.items;
    var any_warm_seeded = false;
    for (warm_cache_live) |wsi| {
        if (std.mem.eql(u8, wsi.status, "hit")) {
            any_warm_seeded = true;
            setPolicySeedMode(policy.policy_entries, wsi.path, .cow_from_warm_base);
        }
    }

    // Materialize runtime bindings & resolve `const`/`template` slots.
    const runtime_root = store.projectRuntimeRoot(a, ctx.repo_store) catch return .general_error;
    defer a.free(runtime_root);
    const runtime_dir = store.projectNodeRuntimeDir(a, ctx.repo_store, new_node_id) catch return .general_error;
    defer a.free(runtime_dir);
    const bindings_file = store.projectNodeBindingsJsonPath(a, ctx.repo_store, new_node_id) catch return .general_error;
    defer a.free(bindings_file);
    const env_file = store.projectNodeBindingsEnvPath(a, ctx.repo_store, new_node_id) catch return .general_error;
    defer a.free(env_file);

    if (cfg_val.slots) |*scfg| {
        const skeys = scfg.map.keys();
        const svals = scfg.map.values();
        for (skeys, svals) |sname, sdef| {
            if (sdef.kind == .@"const") {
                const v = a.dupe(u8, sdef.value.?) catch return .general_error;
                appendOwnedSlotKv(a, &slot_kvs, sname, v) catch return .general_error;
            }
        }
        const slot_str = std.fmt.allocPrint(a, "{d}", .{allocated_slot}) catch return .general_error;
        defer a.free(slot_str);
        const ns_str = std.fmt.allocPrint(a, "ws_{d}", .{allocated_slot}) catch return .general_error;
        defer a.free(ns_str);
        for (skeys, svals) |sname, sdef| {
            if (sdef.kind == .template) {
                const v = core.expandSlotTemplate(a, sdef.effectiveTemplate().?, slot_str, ns_str, args.name, new_node_id, work_path, runtime_dir, slot_kvs.items) catch {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "failed to expand slot template", false, "check ${slots.<key>} references in .metafs.json");
                };
                appendOwnedSlotKv(a, &slot_kvs, sname, v) catch return .general_error;
            }
        }
    }
    const slot_values_json = serializeSlotsKvJson(a, slot_kvs.items) catch return .general_error;
    defer a.free(slot_values_json);

    var bindings_spec_eff: core.BindingsConfig = cfg_val.bindings orelse .{};
    if (cfg_val.bindings == null and host_res_cfg_opt != null) {
        bindings_spec_eff.port_pool.base = port_range.min;
    }
    var norm_shared = bindings_cli.normalizeSharedBindings(a, env.io, ctx.repo.host_root_path, &bindings_spec_eff) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "BINDINGS_FAILED", "failed to normalize shared binding paths", false, "");
    };
    defer norm_shared.deinit(a);
    for (norm_shared.warnings) |sw| {
        if (a.dupe(u8, sw)) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
    }

    var eval_bindings = core.evaluateBindings(a, &bindings_spec_eff, .{
        .slot = allocated_slot,
        .ws_name = args.name,
        .node_id = new_node_id,
        .work_dir = work_path,
        .runtime_dir = runtime_dir,
        .bindings_file = bindings_file,
        .env_file = env_file,
        .resolved_shared = norm_shared.items,
        .allocated_ports = host_ports_override,
        .allocated_slots = slot_kvs.items,
    }) catch |err| switch (err) {
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid bindings configuration for allocated slot", false, "adjust bindings port_pool base/stride"),
        else => return .general_error,
    };
    defer eval_bindings.deinit(a);
    for (eval_bindings.warnings) |bw| {
        if (a.dupe(u8, bw)) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
    }

    var mat_bindings = bindings_cli.materializeRuntimeBindings(a, env.io, runtime_root, &eval_bindings.frozen) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "BINDINGS_MATERIALIZE_FAILED", "failed to materialize runtime bindings", false, "");
    };
    defer mat_bindings.deinit(a);
    for (mat_bindings.warnings) |mw| {
        if (a.dupe(u8, mw)) |w| create_warnings.append(a, w) catch a.free(w) else |_| {}
    }

    const node_eff_cfg_json = exec_env.encodeNodeEffectiveConfig(a, .{
        .schema_version = 2,
        .git_shim = cfg_val.git_shim,
        .build = cfg_val.build,
        .seed_include = cfg_val.paths.seed_include,
        .ephemeral_exclude = cfg_val.paths.ephemeral_exclude,
        .exclude_dirs = cfg_val.exclude_dirs,
        .warm_dirs = cfg_val.warm_dirs,
        .resources = cfg_val.resources,
        .bindings_spec = cfg_val.bindings,
        .bindings_frozen = eval_bindings.frozen,
    }) catch return .general_error;
    defer a.free(node_eff_cfg_json);

    const public_base_str: ?[]const u8 = if (public_base_opt) |*s| s[0..] else null;
    const origin_commit_str: ?[]const u8 = if (origin_commit_sha_opt) |*s| s[0..] else null;
    const now = nowMs(env.io);

    {
        ctx.db.beginImmediate() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to commit ready state", true, "retry");
        };
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        store.insertSnapshotCache(&ctx.db, .{
            .node_id = new_node_id,
            .seq = 0,
            .git_commit_sha = &base_commit_sha,
            .kind = .base,
            .parent_commit_sha = origin_commit_str,
            .message = "base",
            .files_changed = 0,
            .born_dirty = born_dirty,
            .created_at_ms = now,
        }) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to insert base snapshot_cache row", false, "");
        };
        store.putPolicyEntries(&ctx.db, new_node_id, policy.policy_entries) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to save policy map", false, "");
        };
        store.putSeedEntries(&ctx.db, new_node_id, seed_inputs_owned.items) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to save seed entries", false, "");
        };
        store.updateWorkspaceReady(
            &ctx.db,
            new_node_id,
            &base_commit_sha,
            &base_commit_sha,
            public_base_str,
            origin_commit_str,
            born_dirty,
            host_dirty_state,
            now,
        ) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "failed to transition workspace to ready", false, "");
        };
        if (actual_backend_used != .copy_fallback or probe.cow_capability == .copy_fallback) {
            store.updateWorkspaceBackendUsed(&ctx.db, new_node_id, actual_backend_used, now) catch {};
        } else {
            store.updateWorkspaceBackendUsed(&ctx.db, new_node_id, .copy_fallback, now) catch {};
        }
        store.updateWorkspaceMetadata(&ctx.db, new_node_id, node_eff_cfg_json, now) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to persist workspace metadata", false, "");
        };
        store.updateWorkspaceSlotValues(&ctx.db, new_node_id, slot_values_json, now) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to persist workspace slot values", false, "");
        };
        store.finishOp(&ctx.db, op_id, .committed, null, now) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to finalize create op", false, "");
        };
        ctx.db.commit() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit create tx", true, "retry");
        };
        committed = true;
        store.ledger_trace.emitRepoPlaneEvent(a, .CreateStep3_Ready, ctx.repo.repo_id, new_node_id, host_alloc_token, &ctx.db, ctx.resDb());
    }
    finalized = true;
    {
        const base_tree_opt: ?[40]u8 = git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, base_commit_sha, env.environ_map) catch null;
        cmd_step_log.recordLifecycleStepBestEffort(a, env.io, &ctx.db, ctx.repo.repo_id, new_node_id, .create, .{
            .origin_step_id = origin_step_id,
            .after_digest = if (base_tree_opt) |*bt| bt[0..] else null,
            .snapshot_sha = &base_commit_sha,
            .seed_ms = warm_rep.seed_ms,
            .seed_json = warm_rep.seed_json,
        });
    }
    if (born_dirty) core.rv.hit(.create_born_dirty);
    switch (db_origin_kind) {
        .host => core.rv.hit(.create_from_host),
        .pin, .snapshot => core.rv.hit(.create_from_pin_or_snap),
        .workspace => {},
    }
    if (ctx.res_fallback_local) {
        effects.addDegradation(a, .{ .code = "LOCAL_RESOURCE_POOL_FALLBACK", .message = "using project-local resource pool fallback" }) catch {};
    }

    // Populate Effects + refresh ro-gitdir/.
    effects.addRefWritten(a, .{
        .ref = ownStr(a, &owned_strs, base_ref) catch "",
        .old_sha = null,
        .new_sha = ownStr(a, &owned_strs, &base_commit_sha) catch "",
    }) catch {};
    effects.addWorkspaceMutated(a, .{
        .node_id = ownStr(a, &owned_strs, new_node_id) catch "",
        .name = ownStr(a, &owned_strs, args.name) catch "",
        .action = .created,
    }) catch {};
    effects.addFacet(a, .versioned) catch {};
    if (seed_spec != .none) effects.addFacet(a, .seed) catch {};
    if (copied_build_dirs.items.len > 0 or any_warm_seeded) effects.addFacet(a, .ephemeral) catch {};
    effects.addFacet(a, .runtime) catch {};
    effects.addFacet(a, .binding_files) catch {};
    effects.addFacet(a, .git_refs) catch {};
    effects.addRuntimePath(a, ownStr(a, &owned_strs, work_path) catch "") catch {};
    effects.addRuntimePath(a, ownStr(a, &owned_strs, index_path) catch "") catch {};
    effects.addRuntimePath(a, ownStr(a, &owned_strs, runtime_dir) catch "") catch {};

    if (store.getWorkspaceById(a, &ctx.db, new_node_id) catch null) |ws_val| {
        var fresh_ws = ws_val;
        defer fresh_ws.deinit(a);
        hydrateWs(a, ctx.repo_store, &fresh_ws);
        const ro_opt = refreshRoGitDirLocked(a, env.io, &ctx, &fresh_ws, env.environ_map, &effects, &owned_strs, &create_warnings);
        if (ro_opt) |ro| a.free(ro);
    }

    const data: CreateData = .{
        .node_id = new_node_id,
        .name = args.name,
        .state = "ready",
        .backend_used = actual_backend_used.dbName(),
        .work_path = work_path,
        .base_commit_sha = &base_commit_sha,
        .cursor_commit_sha = &base_commit_sha,
        .public_base_sha = public_base_str,
        .origin_commit_sha = origin_commit_str,
        .origin_kind = db_origin_kind.asString(),
        .origin_source_node_id = origin_source_node_id,
        .origin_source_name = origin_source_name,
        .next_seq = 1,
        .born_dirty = born_dirty,
        .host_dirty_state = host_dirty_state.asString(),
        .seed_source = seed_spec.label(),
        .seed_files_count = seed_inputs_owned.items.len,
        .copied_build_dirs = copied_build_dirs.items,
        .warm_cache = warm_cache_live,
        .bindings = .{ .frozen = &eval_bindings.frozen, .probes = mat_bindings.probes },
        .duration_ms = nowMs(env.io) - t_start,
    };
    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id, false, data, effects.build(), create_warnings.items);
    }
    var warm_summary: std.ArrayList(u8) = .empty;
    defer warm_summary.deinit(a);
    for (warm_cache_live) |wi| {
        if (warm_summary.items.len > 0) warm_summary.append(a, ',') catch {};
        const part = std.fmt.allocPrint(a, "{s}:{s}({s})", .{ wi.path, wi.status, wi.reason }) catch continue;
        defer a.free(part);
        warm_summary.appendSlice(a, part) catch {};
    }
    if (warm_summary.items.len > 0) {
        env.stdout.print("created {s} ({s}) at {s} [backend={s}, born_dirty={}, seeds={d}, warm={s}, {d}ms]\n", .{
            data.name, data.node_id, data.work_path, data.backend_used, data.born_dirty, data.seed_files_count, warm_summary.items, data.duration_ms,
        }) catch return .general_error;
    } else {
        env.stdout.print("created {s} ({s}) at {s} [backend={s}, born_dirty={}, seeds={d}, {d}ms]\n", .{
            data.name, data.node_id, data.work_path, data.backend_used, data.born_dirty, data.seed_files_count, data.duration_ms,
        }) catch return .general_error;
    }
    for (create_warnings.items) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }
    return .ok;
}

test "walkNonPrivateOriginSha uses O(1) public_base_sha fast path and flags unborn base dirty" {
    const gpa = std.testing.allocator;
    const pbs = [_]u8{'a'} ** 40;
    const sha = [_]u8{'b'} ** 40;
    const kind_base = try gpa.dupe(u8, "base");
    defer gpa.free(kind_base);
    var empty_env = std.process.Environ.Map.init(gpa);
    defer empty_env.deinit();

    // Passing a nonexistent git_dir proves zero git subprocesses are spawned.
    const fast_meta: git.CommitMeta = .{
        .sha = sha,
        .parent_shas = &.{},
        .message = @constCast(""),
        .created_at_ms = 0,
        .kind = null,
        .origin_sha = null,
        .public_base_sha = pbs,
        .host_dirty = true,
        .born_dirty = false,
        .has_metafs_node_trailer = true,
    };
    const r_fast = walkNonPrivateOriginSha(gpa, std.testing.io, "/nonexistent-git-dir-o1-proof", &fast_meta, &empty_env);
    try std.testing.expectEqual(pbs, r_fast.public_base_sha.?);
    try std.testing.expect(r_fast.saw_dirty_base);

    // Unborn base (`kind == "base"`, `origin_sha == null`, `born_dirty == false`) must set saw_dirty_base = true.
    const unborn_meta: git.CommitMeta = .{
        .sha = sha,
        .parent_shas = &.{},
        .message = @constCast(""),
        .created_at_ms = 0,
        .kind = kind_base,
        .origin_sha = null,
        .public_base_sha = null,
        .host_dirty = false,
        .born_dirty = false,
        .has_metafs_node_trailer = true,
    };
    const r_unborn = walkNonPrivateOriginSha(gpa, std.testing.io, "/nonexistent-git-dir-o1-proof", &unborn_meta, &empty_env);
    try std.testing.expect(r_unborn.public_base_sha == null);
    try std.testing.expect(r_unborn.saw_dirty_base);
}
