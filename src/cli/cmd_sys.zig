//! CLI v2 system maintenance handlers: `sys init`, `sys gc`, `sys resources ls`, and `sys resources release`.

const std = @import("std");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const args_mod = @import("args.zig");
const json_mod = @import("json.zig");
const exec_env = @import("exec_env.zig");
const warm_cache = @import("warm_cache.zig");
const barrier = @import("barrier.zig");

const Io = std.Io;
const Dir = Io.Dir;
const cmd_ctx = @import("cmd_ctx.zig");
const cmd_fs = @import("cmd_fs.zig");

const ExecEnv = cmd_ctx.ExecEnv;
const currentPid = cmd_ctx.currentPid;
const emitOpenHomeDbError = cmd_ctx.emitOpenHomeDbError;
const freeOwnedStrs = cmd_ctx.freeOwnedStrs;
const fsTypeFromProbe = cmd_ctx.fsTypeFromProbe;
const nowMs = cmd_ctx.nowMs;
const openHostResourceLedger = cmd_ctx.openHostResourceLedger;
const openProjectStoreAndDb = cmd_ctx.openProjectStoreAndDb;
const openRepoContextOrErr = cmd_ctx.openRepoContextOrErr;
const realPathOwned = cmd_ctx.realPathOwned;
const isPathSameOrInside = cmd_fs.isPathSameOrInside;
const resolveProposedPathCanonical = cmd_fs.resolveProposedPathCanonical;

const InitData = struct {
    repo_id: []const u8,
    host_root_path: []const u8,
    git_dir_path: []const u8,
    ws_root_path: []const u8,
    fs_type: []const u8,
    cow_capability: []const u8,
    default_excludes: []const []const u8,
    already_initialized: bool,
};

const InitWsRootResult = union(enum) {
    ok: []u8,
    exit_code: core.ExitCode,
};

fn resolveAndValidateInitWsRoot(
    a: std.mem.Allocator,
    env: ExecEnv,
    t_cmd: []const u8,
    host_root: []const u8,
    raw_repo_store: []const u8,
    cwd_canon: []const u8,
    ws_root_opt: ?[]const u8,
) InitWsRootResult {
    const raw_target = if (ws_root_opt) |ws|
        a.dupe(u8, ws) catch return .{ .exit_code = .general_error }
    else
        store.projectNodesDir(a, raw_repo_store) catch return .{ .exit_code = .general_error };
    defer a.free(raw_target);

    const ws_base = if (isPathSameOrInside(cwd_canon, raw_repo_store)) host_root else cwd_canon;
    const proposed = resolveProposedPathCanonical(a, env.io, ws_base, raw_target) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "failed to resolve --ws-root path", false, "check --ws-root path") };
    };
    if (isPathSameOrInside(proposed, host_root) and !isPathSameOrInside(proposed, raw_repo_store)) {
        a.free(proposed);
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "ws_root inside the repository must live under <repo>/.metafs/", false, "omit --ws-root (defaults to <repo>/.metafs/nodes) or choose an external volume path") };
    }
    return .{ .ok = proposed };
}

pub fn cmdInit(env: ExecEnv, args: args_mod.InitArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys init";

    var info = cmd_ctx.discoverHostRepoWithEnv(a, env.io, env.cwd, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "NOT_A_GIT_REPO", "current directory is not inside a git repository", false, "run inside a git working tree");
    };
    defer info.deinit(a);

    const host_root = realPathOwned(a, env.io, info.host_root) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve host repo path", false, "");
    };
    defer a.free(host_root);

    const git_dir = realPathOwned(a, env.io, info.git_dir) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve git dir path", false, "");
    };
    defer a.free(git_dir);

    const raw_repo_store = store.projectStoreDir(a, host_root) catch return .general_error;
    defer a.free(raw_repo_store);
    const common_git_dir = git.resolveCommonGitDir(a, env.io, git_dir, env.environ_map) catch (a.dupe(u8, git_dir) catch return .general_error);
    defer a.free(common_git_dir);

    const cwd_canon_owned = realPathOwned(a, env.io, env.cwd) catch null;
    defer if (cwd_canon_owned) |c| a.free(c);
    const cwd_canon: []const u8 = cwd_canon_owned orelse env.cwd;

    const db_plain_probe = store.projectStateDbPath(a, raw_repo_store) catch return .general_error;
    defer a.free(db_plain_probe);
    const store_db_exists = blk: {
        _ = Dir.cwd().statFile(env.io, db_plain_probe, .{ .follow_symlinks = false }) catch break :blk false;
        break :blk true;
    };
    if (!store_db_exists and args.ws_root != null) {
        switch (resolveAndValidateInitWsRoot(a, env, t_cmd, host_root, raw_repo_store, cwd_canon, args.ws_root)) {
            .ok => |p_ws| a.free(p_ws),
            .exit_code => |code| return code,
        }
    }

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer freeOwnedStrs(a, &owned_strs);

    // Pure dry-run path: never create <repo>/.metafs/, state.db, $METAFS_HOME, or resources.db!
    if (env.dry_run) {
        if (store_db_exists) {
            const ro_db_z = a.dupeZ(u8, db_plain_probe) catch return .general_error;
            defer a.free(ro_db_z);
            var ro_db = (store.Db.openFileReadOnly(ro_db_z) catch null) orelse
                (store.Db.openFileReadOnlyImmutable(a, db_plain_probe) catch |err| {
                    return emitOpenHomeDbError(env, t_cmd, err);
                });
            defer ro_db.close();
            const uv = ro_db.getUserVersion() catch |err| return emitOpenHomeDbError(env, t_cmd, err);
            if (uv > 5) return emitOpenHomeDbError(env, t_cmd, error.UnsupportedFutureSchema);
            if (uv != 5) return emitOpenHomeDbError(env, t_cmd, error.UnsupportedLegacySchema);
            if (store.getPrimaryRepo(a, &ro_db) catch null) |existing_val| {
                var existing = existing_val;
                defer existing.deinit(a);
                const resolved_ws_root = store.resolveProjectPath(a, raw_repo_store, existing.ws_root_path) catch return .general_error;
                defer a.free(resolved_ws_root);
                const stored_excludes = exec_env.decodeStringListJson(a, existing.default_excludes_json) catch return .general_error;
                defer exec_env.freeStringList(a, stored_excludes);
                const data: InitData = .{
                    .repo_id = existing.repo_id,
                    .host_root_path = host_root,
                    .git_dir_path = git_dir,
                    .ws_root_path = resolved_ws_root,
                    .fs_type = existing.fs_type.dbName(),
                    .cow_capability = existing.cow_capability.dbName(),
                    .default_excludes = stored_excludes,
                    .already_initialized = true,
                };
                if (env.json) {
                    return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, data, effects.build(), &.{});
                }
                env.stdout.print("already initialized: repo_id={s} ws_root={s} backend={s}\n", .{
                    data.repo_id, data.ws_root_path, data.cow_capability,
                }) catch return .general_error;
                return .ok;
            }
        }

        var parsed_cfg_dry = exec_env.loadMetafsConfig(a, env.io, host_root, null) catch |err| switch (err) {
            error.LegacyAdaptersRemoved => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, true, "CONFIG_V1_ADAPTERS_REMOVED", "adapters were removed in v2.0.0; declare warm_dirs / exclude_dirs instead", false, "update .metafs.json to version 2"),
            error.InvalidConfig => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, true, "INVALID_CONFIG", "invalid .metafs.json / .metafs/config.json configuration", false, "fix syntax or unknown fields in .metafs.json or .metafs/config.json"),
            else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, true, "CONFIG_READ_FAILED", "failed to read .metafs.json / .metafs/config.json", false, ""),
        };
        defer if (parsed_cfg_dry) |*pc| pc.deinit();

        const repo_id_dry = store.generateId(a, "repo", env.io) catch return .general_error;
        defer a.free(repo_id_dry);

        const ws_root_dry = switch (resolveAndValidateInitWsRoot(a, env, t_cmd, host_root, raw_repo_store, cwd_canon, args.ws_root)) {
            .ok => |p_ws| p_ws,
            .exit_code => |code| return code,
        };
        defer a.free(ws_root_dry);
        if (isPathSameOrInside(ws_root_dry, host_root) and !isPathSameOrInside(ws_root_dry, raw_repo_store)) {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, true, "INVALID_PATH", "ws_root inside the repository must live under <repo>/.metafs/", false, "omit --ws-root (defaults to <repo>/.metafs/nodes) or choose an external volume path");
        }

        const backend_dry = cow.nativeBackend();
        const probe_target_dry = blk: {
            var cur: []const u8 = ws_root_dry;
            while (true) {
                if (Dir.cwd().statFile(env.io, cur, .{ .follow_symlinks = true })) |_| break :blk cur else |_| {}
                cur = Dir.path.dirname(cur) orelse break :blk "/";
            }
        };
        const probe_dry = backend_dry.probeSameFs(host_root, probe_target_dry) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, true, "FS_PROBE_FAILED", "failed to probe filesystem capabilities", false, "");
        };
        var cross_fs_dry = false;
        if (!probe_dry.same_fs) {
            if (!args.allow_cross_fs_copy) {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .env_missing, t_cmd, true, "EXDEV_CROSS_FS", "ws_root and repository are on different filesystems", false, "omit --ws-root to use <repo>/.metafs/nodes, or pass --allow-cross-fs-copy to opt into full copy fallback");
            }
            cross_fs_dry = true;
        }
        const eff_cow_dry: core.CowCapability = if (cross_fs_dry) .copy_fallback else probe_dry.cow_capability;
        const fs_type_dry = fsTypeFromProbe(probe_dry);
        const host_ledger_avail = cmd_ctx.isHostResourceLedgerAvailableReadOnly(a, env.io, env.environ_map);

        var warnings_dry: std.ArrayList([]const u8) = .empty;
        defer warnings_dry.deinit(a);
        if (cross_fs_dry) {
            warnings_dry.append(a, "cross-fs copy fallback enabled: ws_root is on a different volume than repository; workspaces will use full copy instead of CoW") catch {};
            effects.addDegradation(a, .{ .code = "COPY_FALLBACK", .message = "cross-fs copy fallback enabled" }) catch {};
        } else if (eff_cow_dry == .copy_fallback) {
            warnings_dry.append(a, "copy_fallback active: filesystem does not support native block-level CoW") catch {};
            effects.addDegradation(a, .{ .code = "COPY_FALLBACK", .message = "filesystem lacks native block-level CoW" }) catch {};
        }
        if (!host_ledger_avail) {
            warnings_dry.append(a, "host resource ledger unavailable; using project-local <repo>/.metafs/state.db fallback (LOCAL_RESOURCE_POOL_FALLBACK)") catch {};
            effects.addDegradation(a, .{ .code = "LOCAL_RESOURCE_POOL_FALLBACK", .message = "using project-local resource pool fallback" }) catch {};
        }
        warnings_dry.append(a, "note: tools that ignore .git/info/exclude (vitest/jest default excludes, broad tsconfig.json include, docker build without .dockerignore, Linux IDE inotify watchers) should explicitly ignore .metafs/") catch {};
        effects.addFacet(a, .runtime) catch {};
        effects.addRuntimePath(a, ws_root_dry) catch {};

        const data_dry: InitData = .{
            .repo_id = repo_id_dry,
            .host_root_path = host_root,
            .git_dir_path = git_dir,
            .ws_root_path = ws_root_dry,
            .fs_type = fs_type_dry.dbName(),
            .cow_capability = eff_cow_dry.dbName(),
            .default_excludes = args.excludes.slice(),
            .already_initialized = false,
        };
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, data_dry, effects.build(), warnings_dry.items);
        }
        env.stdout.print("dry-run sys init: repo_id={s} ws_root={s} fs={s} cow={s}\n", .{
            data_dry.repo_id,
            data_dry.ws_root_path,
            data_dry.fs_type,
            data_dry.cow_capability,
        }) catch return .general_error;
        for (warnings_dry.items) |w| {
            env.stderr.print("warning: {s}\n", .{w}) catch {};
        }
        return .ok;
    }

    var p = openProjectStoreAndDb(a, env.io, raw_repo_store) catch |err| {
        return emitOpenHomeDbError(env, t_cmd, err);
    };
    defer {
        p.db.close();
        a.free(p.db_path);
        a.free(p.locks);
        a.free(p.repo_store);
    }

    if (store.getPrimaryRepo(a, &p.db) catch null) |existing_val| {
        var existing = existing_val;
        defer existing.deinit(a);
        const resolved_ws_root = store.resolveProjectPath(a, p.repo_store, existing.ws_root_path) catch return .general_error;
        defer a.free(resolved_ws_root);
        if (!env.dry_run) {
            barrier.ensureLocalMetafsBarrierAndHygiene(a, env.io, common_git_dir, p.repo_store, resolved_ws_root) catch {};
        }
        const stored_excludes = exec_env.decodeStringListJson(a, existing.default_excludes_json) catch return .general_error;
        defer exec_env.freeStringList(a, stored_excludes);
        const data: InitData = .{
            .repo_id = existing.repo_id,
            .host_root_path = host_root,
            .git_dir_path = git_dir,
            .ws_root_path = resolved_ws_root,
            .fs_type = existing.fs_type.dbName(),
            .cow_capability = existing.cow_capability.dbName(),
            .default_excludes = stored_excludes,
            .already_initialized = true,
        };
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, env.dry_run, data, effects.build(), &.{});
        }
        env.stdout.print("already initialized: repo_id={s} ws_root={s} backend={s}\n", .{
            data.repo_id, data.ws_root_path, data.cow_capability,
        }) catch return .general_error;
        return .ok;
    }

    var parsed_cfg = exec_env.loadMetafsConfig(a, env.io, host_root, null) catch |err| switch (err) {
        error.LegacyAdaptersRemoved => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "CONFIG_V1_ADAPTERS_REMOVED", "adapters were removed in v2.0.0; declare warm_dirs / exclude_dirs instead", false, "update .metafs.json to version 2"),
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json / .metafs/config.json configuration", false, "fix syntax or unknown fields in .metafs.json or .metafs/config.json"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to read .metafs.json / .metafs/config.json", false, ""),
    };
    defer if (parsed_cfg) |*pc| pc.deinit();

    const excludes_json = exec_env.encodeStringListJson(a, args.excludes.slice()) catch return .general_error;
    defer a.free(excludes_json);

    // Random stable repo_id (decoupled from absolute host_root_path for `mv <repo>`!).
    const repo_id_owned = store.generateId(a, "repo", env.io) catch return .general_error;
    defer a.free(repo_id_owned);

    const proposed_ws_root = switch (resolveAndValidateInitWsRoot(a, env, t_cmd, host_root, p.repo_store, cwd_canon, args.ws_root)) {
        .ok => |p_ws| p_ws,
        .exit_code => |code| return code,
    };
    defer a.free(proposed_ws_root);

    const backend = cow.nativeBackend();
    const probe_target = if (env.dry_run) blk: {
        var cur: []const u8 = proposed_ws_root;
        while (true) {
            if (Dir.cwd().statFile(env.io, cur, .{ .follow_symlinks = true })) |_| break :blk cur else |_| {}
            cur = Dir.path.dirname(cur) orelse break :blk "/";
        }
    } else blk: {
        Dir.cwd().createDirPath(env.io, proposed_ws_root) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create ws_root directory", false, "check permissions or --ws-root path");
        };
        break :blk proposed_ws_root;
    };

    const ws_root = if (env.dry_run)
        a.dupe(u8, proposed_ws_root) catch return .general_error
    else
        realPathOwned(a, env.io, proposed_ws_root) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve ws_root path", false, "");
        };
    defer a.free(ws_root);
    if (isPathSameOrInside(ws_root, host_root) and !isPathSameOrInside(ws_root, p.repo_store)) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "ws_root inside the repository must live under <repo>/.metafs/", false, "omit --ws-root (defaults to <repo>/.metafs/nodes) or choose an external volume path");
    }

    const stored_ws_root = store.toRelProjectPath(a, p.repo_store, ws_root) catch return .general_error;
    defer a.free(stored_ws_root);

    const probe = backend.probeSameFs(host_root, probe_target) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "FS_PROBE_FAILED", "failed to probe filesystem capabilities", false, "");
    };
    var cross_fs_copy = false;
    if (!probe.same_fs) {
        if (!args.allow_cross_fs_copy) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "EXDEV_CROSS_FS", "ws_root and repository are on different filesystems", false, "omit --ws-root to use <repo>/.metafs/nodes, or pass --allow-cross-fs-copy to opt into full copy fallback");
        }
        cross_fs_copy = true;
    }

    const effective_cow_cap: core.CowCapability = if (cross_fs_copy) .copy_fallback else probe.cow_capability;
    const fs_type = fsTypeFromProbe(probe);

    var hl_init = openHostResourceLedger(a, env.io, env.environ_map, p.repo_store, p.locks, p.db_path, false) catch null;
    defer if (hl_init) |*hli| {
        if (hli.peer_ro_res_db_opt) |*pdb| pdb.close();
        if (hli.res_db_opt) |*rdb| rdb.close();
        a.free(hli.res_db_path);
        a.free(hli.res_locks_dir);
        a.free(hli.host_home);
    };

    var warnings: std.ArrayList([]const u8) = .empty;
    defer warnings.deinit(a);
    if (cross_fs_copy) {
        warnings.append(a, "cross-fs copy fallback enabled: ws_root is on a different volume than repository; workspaces will use full copy instead of CoW") catch {};
        effects.addDegradation(a, .{ .code = "COPY_FALLBACK", .message = "cross-fs copy fallback enabled" }) catch {};
    } else if (effective_cow_cap == .copy_fallback) {
        warnings.append(a, "copy_fallback active: filesystem does not support native block-level CoW") catch {};
        effects.addDegradation(a, .{ .code = "COPY_FALLBACK", .message = "filesystem lacks native block-level CoW" }) catch {};
    }
    if (hl_init == null or hl_init.?.fallback_local) {
        warnings.append(a, "host resource ledger unavailable; using project-local <repo>/.metafs/state.db fallback (LOCAL_RESOURCE_POOL_FALLBACK)") catch {};
        effects.addDegradation(a, .{ .code = "LOCAL_RESOURCE_POOL_FALLBACK", .message = "using project-local resource pool fallback" }) catch {};
    }
    warnings.append(a, "note: tools that ignore .git/info/exclude (vitest/jest default excludes, broad tsconfig.json include, docker build without .dockerignore, Linux IDE inotify watchers) should explicitly ignore .metafs/") catch {};
    effects.addFacet(a, .runtime) catch {};
    effects.addRuntimePath(a, ws_root) catch {};

    var op_id_owned: ?[]u8 = null;
    defer if (op_id_owned) |o| a.free(o);

    if (!env.dry_run) {
        barrier.ensureLocalMetafsBarrierAndHygiene(a, env.io, common_git_dir, p.repo_store, ws_root) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "BARRIER_FAILED", "failed to install two-layer Git barrier under <repo>/.metafs/", false, "check permissions on repository and .git/info/exclude");
        };
        const now = nowMs(env.io);
        const oid = store.generateId(a, "op", env.io) catch return .general_error;
        op_id_owned = oid;

        p.db.beginImmediate() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to start database transaction", true, "retry");
        };
        errdefer p.db.rollback();

        store.insertRepo(&p.db, .{
            .repo_id = repo_id_owned,
            .host_root_path = host_root,
            .git_dir_path = git_dir,
            .ws_root_path = stored_ws_root,
            .fs_type = fs_type,
            .cow_capability = effective_cow_cap,
            .default_adapters_json = "[]",
            .default_excludes_json = excludes_json,
            .created_at_ms = now,
            .updated_at_ms = now,
        }) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_INSERT_FAILED", "failed to insert repo record", false, "");
        };
        store.beginOp(&p.db, oid, repo_id_owned, null, .init, .register_repo, "{}", currentPid(), now) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to record init op", true, "retry");
        };
        store.finishOp(&p.db, oid, .committed, null, now) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to finalize init op", true, "retry");
        };
        p.db.commit() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit init transaction", true, "retry");
        };
    }

    const data: InitData = .{
        .repo_id = repo_id_owned,
        .host_root_path = host_root,
        .git_dir_path = git_dir,
        .ws_root_path = ws_root,
        .fs_type = fs_type.dbName(),
        .cow_capability = effective_cow_cap.dbName(),
        .default_excludes = args.excludes.slice(),
        .already_initialized = false,
    };
    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id_owned, env.dry_run, data, effects.build(), warnings.items);
    }
    env.stdout.print("{s}repo_id={s} ws_root={s} fs={s} cow={s}\n", .{
        if (env.dry_run) "dry-run sys init: " else "initialized: ",
        data.repo_id,
        data.ws_root_path,
        data.fs_type,
        data.cow_capability,
    }) catch return .general_error;
    for (warnings.items) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Internal shared snap primitive (used by `snap`, `create`, `restore`, `try`)
// ---------------------------------------------------------------------------

const default_op_retention_ms: i64 = 30 * 24 * 60 * 60 * 1000;
const orphan_root_tmp_min_age_ms: i64 = 3_600_000;

fn scanAndCleanTempDirs(
    allocator: std.mem.Allocator,
    io: Io,
    canon_ws_root: []const u8,
    locks_dir: []const u8,
    now_ms: i64,
    dry_run: bool,
) usize {
    var removed: usize = 0;
    var root_dir = Dir.cwd().openDir(io, canon_ws_root, .{ .iterate = true, .follow_symlinks = false }) catch return 0;
    defer root_dir.close(io);

    var root_it = root_dir.iterate();
    while (root_it.next(io) catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".work.tmp.")) {
            const st = root_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            const mtime_ms = st.mtime.toMilliseconds();
            // Skip unknown/future mtimes or staging dirs younger than 1 hour.
            if (mtime_ms > now_ms or (now_ms -| mtime_ms) < orphan_root_tmp_min_age_ms) continue;
            if (!dry_run) cow.removeSubtree(canon_ws_root, entry.name) catch continue;
            removed += 1;
            continue;
        }
        if (entry.kind != .directory) continue;
        var sub_dir = root_dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer sub_dir.close(io);
        var node_lock_opt: ?store.NodeLock = null;
        defer if (node_lock_opt) |*l| l.release();
        var sub_it = sub_dir.iterate();
        while (sub_it.next(io) catch null) |sub_entry| {
            if (!std.mem.startsWith(u8, sub_entry.name, ".work.tmp.")) continue;
            if (node_lock_opt == null) {
                const locked = (store.NodeLock.tryAcquire(io, locks_dir, entry.name) catch break) orelse break;
                node_lock_opt = locked;
            }
            const rel = std.fmt.allocPrint(allocator, "{s}/{s}", .{ entry.name, sub_entry.name }) catch continue;
            defer allocator.free(rel);
            if (!dry_run) cow.removeSubtree(canon_ws_root, rel) catch continue;
            removed += 1;
        }
    }
    return removed;
}

fn purgeWarmCaches(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *cmd_ctx.RepoCtx,
    dry_run: bool,
    warnings: *std.ArrayList([]u8),
) !usize {
    const repo_store = ctx.repo_store;
    const repo_locks_dir = ctx.locks_dir;
    const buckets = [_][]const u8{ "dirs", "rust-warm-target", "zig-warm-cache" };

    var any_exists = false;
    const warm_top = try Dir.path.join(allocator, &.{ repo_store, "warm" });
    defer allocator.free(warm_top);
    if (Dir.cwd().statFile(io, warm_top, .{ .follow_symlinks = false })) |_| {
        any_exists = true;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    if (!any_exists) return 0;

    // Check peer ledger before holding primary BuildSlotsLock (zero lock nesting),
    // and release BuildSlotsLock BEFORE scanning/deleting any directories.
    const peer_active = try cmd_ctx.hasActivePeerBuildLeases(allocator, io, ctx, null, !dry_run);
    var has_active_lease = peer_active;
    if (dry_run) {
        const db = ctx.resDb();
        if (store.listActiveBuildSlotsReadOnly(allocator, db) catch null) |leases| {
            defer store.freeRecords(store.BuildSlotLeaseRecord, allocator, leases);
            for (leases) |s| {
                if (store.isLeaseRecordAlive(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms)) {
                    has_active_lease = true;
                    break;
                }
            }
        }
        if (!has_active_lease) {
            if (store.listActiveResourceLocksReadOnly(allocator, db) catch null) |lrows| {
                defer store.freeRecords(store.ResourceLockRecord, allocator, lrows);
                for (lrows) |lr| {
                    if (store.isLeaseRecordAlive(lr.holder_pid, lr.pid_start_time_ms, lr.holder_pgid, lr.pgid_start_time_ms)) {
                        has_active_lease = true;
                        break;
                    }
                }
            }
        }
    } else {
        var slock = try store.BuildSlotsLock.acquire(io, ctx.res_locks_dir);
        defer slock.release();
        const db = ctx.resDb();
        try db.beginImmediate();
        var tx_done = false;
        defer if (!tx_done) db.rollback();
        _ = store.reclaimDeadBuildSlots(allocator, db) catch {};
        _ = store.reclaimDeadResourceLocks(allocator, db) catch {};
        const leases = try store.listActiveBuildSlots(allocator, db);
        defer store.freeRecords(store.BuildSlotLeaseRecord, allocator, leases);
        if (leases.len > 0) {
            has_active_lease = true;
        } else if (store.listActiveResourceLocks(allocator, db) catch null) |lrows| {
            defer store.freeRecords(store.ResourceLockRecord, allocator, lrows);
            if (lrows.len > 0) has_active_lease = true;
        }
        try db.commit();
        tx_done = true;
    }

    var purged: usize = 0;

    // Clean top-level `.metafs/warm/.tmp-stage-*` entries (skip live embedded PIDs).
    if (Dir.cwd().openDir(io, warm_top, .{ .iterate = true, .follow_symlinks = false })) |top_dir_val| {
        var top_dir = top_dir_val;
        defer top_dir.close(io);
        const canon_top = try realPathOwned(allocator, io, warm_top);
        defer allocator.free(canon_top);

        var stage_names: std.ArrayList([]u8) = .empty;
        defer {
            for (stage_names.items) |n| allocator.free(n);
            stage_names.deinit(allocator);
        }
        var tit = top_dir.iterate();
        while (try tit.next(io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, ".tmp-stage-")) continue;
            const skip = if (warm_cache.extractEmbeddedPid(entry.name)) |pid|
                store.isProcessAlive(pid, 0)
            else
                has_active_lease;
            if (skip) {
                const msg = std.fmt.allocPrint(allocator, "skipped active warm staging entry '{s}'", .{entry.name}) catch continue;
                warnings.append(allocator, msg) catch allocator.free(msg);
                continue;
            }
            const dup = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(dup);
            try stage_names.append(allocator, dup);
        }
        for (stage_names.items) |sname| {
            if (!dry_run) {
                cow.removeSubtree(canon_top, sname) catch |err| {
                    const msg = std.fmt.allocPrint(allocator, "failed to purge warm staging entry '{s}': {s}", .{ sname, @errorName(err) }) catch continue;
                    warnings.append(allocator, msg) catch allocator.free(msg);
                    continue;
                };
            }
            purged += 1;
        }
    } else |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    }

    for (buckets) |bucket| {
        const is_dirs_bucket = std.mem.eql(u8, bucket, "dirs");
        const warm_root = try Dir.path.join(allocator, &.{ repo_store, "warm", bucket });
        defer allocator.free(warm_root);

        var warm_dir = Dir.cwd().openDir(io, warm_root, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer warm_dir.close(io);

        const canon_warm_root = try realPathOwned(allocator, io, warm_root);
        defer allocator.free(canon_warm_root);

        var legacy_lock_opt: ?store.NodeLock = if (!is_dirs_bucket)
            (store.NodeLock.tryAcquire(io, repo_locks_dir, warm_cache.warmLockName(bucket)) catch null)
        else
            null;
        defer if (legacy_lock_opt) |*pl| pl.release();

        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| allocator.free(n);
            names.deinit(allocator);
        }
        var it = warm_dir.iterate();
        while (try it.next(io)) |entry| {
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
            const is_tmp = std.mem.startsWith(u8, entry.name, ".tmp-") or std.mem.startsWith(u8, entry.name, ".old-");
            if (is_tmp) {
                const skip = if (warm_cache.extractEmbeddedPid(entry.name)) |pid|
                    store.isProcessAlive(pid, 0)
                else
                    (has_active_lease or (!is_dirs_bucket and legacy_lock_opt == null));
                if (skip) {
                    const msg = std.fmt.allocPrint(allocator, "skipped warm cache staging entry '{s}/{s}' while build lease or warm promote is active", .{ bucket, entry.name }) catch continue;
                    warnings.append(allocator, msg) catch allocator.free(msg);
                    continue;
                }
            } else if (!is_dirs_bucket and legacy_lock_opt == null) {
                const msg = std.fmt.allocPrint(allocator, "skipped warm cache entry '{s}/{s}' while legacy warm lock is active", .{ bucket, entry.name }) catch continue;
                warnings.append(allocator, msg) catch allocator.free(msg);
                continue;
            }
            const dup = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(dup);
            try names.append(allocator, dup);
        }

        for (names.items) |name| {
            const is_tmp = std.mem.startsWith(u8, name, ".tmp-") or std.mem.startsWith(u8, name, ".old-");
            if (is_dirs_bucket and !is_tmp) {
                const slug_lock_name = try warm_cache.warmDirLockName(allocator, name);
                defer allocator.free(slug_lock_name);
                var slug_lock_opt = (store.NodeLock.tryAcquire(io, repo_locks_dir, slug_lock_name) catch null) orelse {
                    const msg = std.fmt.allocPrint(allocator, "skipped warm cache entry 'dirs/{s}' while harvest/promote is active", .{name}) catch continue;
                    warnings.append(allocator, msg) catch allocator.free(msg);
                    continue;
                };
                defer slug_lock_opt.release();
                if (!dry_run) {
                    cow.removeSubtree(canon_warm_root, name) catch |err| {
                        const msg = std.fmt.allocPrint(allocator, "failed to purge warm cache entry '{s}/{s}': {s}", .{ bucket, name, @errorName(err) }) catch continue;
                        warnings.append(allocator, msg) catch allocator.free(msg);
                        continue;
                    };
                }
                purged += 1;
                continue;
            }

            if (!dry_run) {
                cow.removeSubtree(canon_warm_root, name) catch |err| {
                    const msg = std.fmt.allocPrint(allocator, "failed to purge warm cache entry '{s}/{s}': {s}", .{ bucket, name, @errorName(err) }) catch continue;
                    warnings.append(allocator, msg) catch allocator.free(msg);
                    continue;
                };
            }
            purged += 1;
        }
    }
    return purged;
}

pub fn cmdGc(env: ExecEnv, args: args_mod.GcArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys gc";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var gc_warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (gc_warnings.items) |w| a.free(w);
        gc_warnings.deinit(a);
    }
    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);

    const now_gc = nowMs(env.io);
    var tmp_removed: usize = 0;
    if (realPathOwned(a, env.io, ctx.repo.ws_root_path)) |canon_ws| {
        defer a.free(canon_ws);
        tmp_removed = scanAndCleanTempDirs(a, env.io, canon_ws, ctx.locks_dir, now_gc, env.dry_run);
    } else |_| {}

    const cutoff_ms = now_gc - default_op_retention_ms;
    var old_ops_pruned: u64 = 0;
    var op_id_owned: ?[]u8 = null;
    defer if (op_id_owned) |o| a.free(o);
    if (!env.dry_run) {
        const oid = store.generateId(a, "op", env.io) catch return .general_error;
        op_id_owned = oid;
        const now = nowMs(env.io);
        store.beginOp(&ctx.db, oid, ctx.repo.repo_id, null, .gc, .hygiene, "{}", currentPid(), now) catch {};
        old_ops_pruned = store.purgeOldFinishedOps(&ctx.db, cutoff_ms) catch 0;
        store.finishOp(&ctx.db, oid, .committed, null, nowMs(env.io)) catch {};
    }

    var warm_caches_purged: usize = 0;
    if (args.purge_warm_cache) {
        warm_caches_purged = purgeWarmCaches(a, env.io, &ctx, env.dry_run, &gc_warnings) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REMOVE_FAILED", "failed to purge warm build caches", false, "");
        };
        if (warm_caches_purged > 0) effects.addFacet(a, .ephemeral) catch {};
    }
    if (tmp_removed > 0) effects.addFacet(a, .runtime) catch {};

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id_owned, env.dry_run, .{
            .purge_warm_cache = args.purge_warm_cache,
            .orphan_temp_dirs_removed = tmp_removed,
            .stale_lock_files_removed = @as(usize, 0),
            .old_ops_pruned = old_ops_pruned,
            .warm_caches_purged = warm_caches_purged,
        }, effects.build(), gc_warnings.items);
    }
    env.stdout.print("sys gc (dry_run={}): tmp_removed={d} old_ops_pruned={d} warm_caches_purged={d}\n", .{
        env.dry_run, tmp_removed, old_ops_pruned, warm_caches_purged,
    }) catch return .general_error;
    for (gc_warnings.items) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Commands: sys resources ls / release (pure host resource ledger)
// ---------------------------------------------------------------------------

pub fn cmdSysResourcesLs(env: ExecEnv) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys resources ls";

    const host_home = store.resolveMetafsHome(a, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "could not resolve METAFS_HOME or HOME", false, "set METAFS_HOME or HOME");
    };
    defer a.free(host_home);
    const rdb_plain = store.hostResourcesDbPath(a, host_home) catch return .general_error;
    defer a.free(rdb_plain);

    const exists = blk: {
        _ = Dir.cwd().statFile(env.io, rdb_plain, .{ .follow_symlinks = true }) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_OPEN_FAILED", "failed to stat resources.db", false, ""),
        };
        break :blk true;
    };

    const AllocJson = struct {
        pool_name: []const u8,
        item_key: []const u8,
        value_json: []const u8,
        owner_token: []const u8,
        allocated_at_ms: i64,
    };

    if (!exists) {
        if (env.json) {
            return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
                .allocations = &[_]AllocJson{},
            }, &.{});
        }
        env.stdout.writeAll("(no host resource allocations)\n") catch return .general_error;
        return .ok;
    }

    const rdb_path = a.dupeZ(u8, rdb_plain) catch return .general_error;
    defer a.free(rdb_path);
    const imm_warn_msg = "host resource ledger opened immutable read-only (sandbox/read-only METAFS_HOME); uncheckpointed WAL entries may not be visible";
    var immutable_warning: bool = false;
    var rdb_opt: ?store.Db = store.Db.openFileReadOnly(rdb_path) catch null;
    defer if (rdb_opt) |*r| r.close();
    if (rdb_opt == null) {
        rdb_opt = store.Db.openFileReadOnlyImmutable(a, rdb_plain) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_OPEN_FAILED", "failed to open resources.db read-only", false, "");
        };
        immutable_warning = true;
    }

    const rows = store.listHostAllocations(a, &rdb_opt.?) catch blk: {
        if (!immutable_warning) {
            rdb_opt.?.close();
            rdb_opt = null;
            rdb_opt = store.Db.openFileReadOnlyImmutable(a, rdb_plain) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list host resource allocations", false, "");
            };
            immutable_warning = true;
            break :blk store.listHostAllocations(a, &rdb_opt.?) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list host resource allocations", false, "");
            };
        }
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list host resource allocations", false, "");
    };
    defer store.freeRecords(store.HostAllocationRecord, a, rows);
    const warn_slice: []const []const u8 = if (immutable_warning) &.{imm_warn_msg} else &.{};

    const items = a.alloc(AllocJson, rows.len) catch return .general_error;
    defer a.free(items);
    for (rows, 0..) |r, idx| {
        items[idx] = .{
            .pool_name = r.pool_name,
            .item_key = r.item_key,
            .value_json = r.value_json,
            .owner_token = r.owner_token,
            .allocated_at_ms = r.allocated_at_ms,
        };
    }

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .allocations = items,
        }, warn_slice);
    }
    if (immutable_warning) {
        env.stderr.print("warning: {s}\n", .{imm_warn_msg}) catch return .general_error;
    }
    if (items.len == 0) {
        env.stdout.writeAll("(no host resource allocations)\n") catch return .general_error;
        return .ok;
    }
    for (items) |it| {
        env.stdout.print("{s}\t{s}\t{s}\towner={s}\n", .{ it.pool_name, it.item_key, it.value_json, it.owner_token }) catch return .general_error;
    }
    return .ok;
}

pub fn cmdSysResourcesRelease(env: ExecEnv, args: args_mod.ResourcesReleaseArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys resources release";

    const host_home = store.resolveMetafsHome(a, env.environ_map) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_PATH", "could not resolve METAFS_HOME or HOME", false, "set METAFS_HOME or HOME");
    };
    defer a.free(host_home);
    const rdb_plain = store.hostResourcesDbPath(a, host_home) catch return .general_error;
    defer a.free(rdb_plain);
    const rdb_path = a.dupeZ(u8, rdb_plain) catch return .general_error;
    defer a.free(rdb_path);

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);

    if (env.dry_run) {
        if (std.mem.indexOfScalar(u8, args.owner_token, '/') != null or
            std.mem.indexOfScalar(u8, args.owner_token, '\\') != null)
        {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, true, "DB_QUERY_FAILED", "failed to release host allocations", false, "");
        }
        const exists = blk: {
            _ = Dir.cwd().statFile(env.io, rdb_plain, .{ .follow_symlinks = true }) catch |err| switch (err) {
                error.FileNotFound => break :blk false,
                else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, true, "DB_OPEN_FAILED", "failed to stat resources.db", false, ""),
            };
            break :blk true;
        };
        var count: u64 = 0;
        if (exists) {
            var rdb_opt: ?store.Db = store.Db.openFileReadOnly(rdb_path) catch null;
            defer if (rdb_opt) |*r| r.close();
            var immutable_opened = false;
            if (rdb_opt == null) {
                rdb_opt = store.Db.openFileReadOnlyImmutable(a, rdb_plain) catch {
                    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, true, "DB_OPEN_FAILED", "failed to open resources.db read-only", false, "");
                };
                immutable_opened = true;
            }
            const rows = store.listHostAllocations(a, &rdb_opt.?) catch blk_rows: {
                if (!immutable_opened) {
                    rdb_opt.?.close();
                    rdb_opt = null;
                    rdb_opt = store.Db.openFileReadOnlyImmutable(a, rdb_plain) catch {
                        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, true, "DB_QUERY_FAILED", "failed to list host resource allocations", false, "");
                    };
                    break :blk_rows store.listHostAllocations(a, &rdb_opt.?) catch {
                        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, true, "DB_QUERY_FAILED", "failed to list host resource allocations", false, "");
                    };
                }
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, true, "DB_QUERY_FAILED", "failed to list host resource allocations", false, "");
            };
            defer store.freeRecords(store.HostAllocationRecord, a, rows);
            for (rows) |r| {
                if (std.mem.eql(u8, r.owner_token, args.owner_token)) count += 1;
            }
        }
        effects.addFacet(a, .runtime) catch {};
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                .owner_token = args.owner_token,
                .released_count = count,
            }, effects.build(), &.{});
        }
        env.stdout.print("dry-run release owner={s} count={d}\n", .{ args.owner_token, count }) catch return .general_error;
        return .ok;
    }

    const locks = store.hostResourcesLocksDir(a, host_home) catch return .general_error;
    defer a.free(locks);
    Dir.cwd().createDirPath(env.io, locks) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create host locks dir", false, "");
    };

    var rdb = store.Db.openFile(rdb_path) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_OPEN_FAILED", "failed to open resources.db", false, "");
    };
    defer rdb.close();
    rdb.initHostResourcesSchema() catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_OPEN_FAILED", "failed to initialize resources.db schema", false, "");
    };

    var hlock = store.HostResourceLock.acquire(env.io, locks) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire host resource lock", true, "retry");
    };
    defer hlock.release();

    rdb.beginImmediate() catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin release tx", true, "retry");
    };
    var committed = false;
    defer if (!committed) rdb.rollback();

    const released = store.releaseAllHostAllocations(&rdb, args.owner_token) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to release host allocations", false, "");
    };
    rdb.commit() catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit release tx", true, "retry");
    };
    committed = true;

    effects.addFacet(a, .runtime) catch {};
    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, null, false, .{
            .owner_token = args.owner_token,
            .released_count = released,
        }, effects.build(), &.{});
    }
    env.stdout.print("released owner={s} count={d}\n", .{ args.owner_token, released }) catch return .general_error;
    return .ok;
}
