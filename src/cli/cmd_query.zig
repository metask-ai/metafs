//! CLI v2 read-only observation handlers: `ls`, `show`, `status`, `diff`, `refs`, and `ops`.

const std = @import("std");
const core = @import("core");
const store = @import("store");
const git = @import("git");
const args_mod = @import("args.zig");
const json_mod = @import("json.zig");
const exec_env = @import("exec_env.zig");
const bindings_cli = @import("bindings.zig");
const git_shim = @import("git_shim.zig");
const commands = @import("commands.zig");

const Io = std.Io;
const Dir = Io.Dir;
const cmd_ctx = @import("cmd_ctx.zig");
const cmd_export_rm = @import("cmd_export_rm.zig");
const cmd_step_log = @import("cmd_step_log.zig");

const ExecEnv = cmd_ctx.ExecEnv;
const NodeEphemeralExcludes = cmd_ctx.NodeEphemeralExcludes;
const RepoCtx = cmd_ctx.RepoCtx;
const ResultOrExit = cmd_ctx.ResultOrExit;
const hydrateWsSlice = cmd_ctx.hydrateWsSlice;
const loadNodeEphemeralExcludes = cmd_ctx.loadNodeEphemeralExcludes;
const makeGitEnv = cmd_ctx.makeGitEnv;
const openRepoContextWithMode = cmd_ctx.openRepoContextWithMode;
const resolveParsedSnapshotOrErr = cmd_ctx.resolveParsedSnapshotOrErr;
const resolveParsedTargetPreferWs = cmd_ctx.resolveParsedTargetPreferWs;
const resolveParsedTreeOrErr = cmd_ctx.resolveParsedTreeOrErr;
const resolveWorkspaceTargetOrErr = cmd_ctx.resolveWorkspaceTargetOrErr;
const computeWorkspaceExportFresh = cmd_export_rm.computeWorkspaceExportFresh;

fn roGitDirNeedsHeal(
    allocator: std.mem.Allocator,
    io: Io,
    ws: *const store.WorkspaceRecord,
    common_git_dir: []const u8,
) bool {
    if (ws.state != .ready or !core.isFullHexSha(ws.cursor_commit_sha)) return false;
    const node_dir = Dir.path.dirname(ws.work_path) orelse return false;
    const ro_dir = Dir.path.join(allocator, &.{ node_dir, "ro-gitdir" }) catch return false;
    defer allocator.free(ro_dir);
    const st = Dir.cwd().statFile(io, ro_dir, .{ .follow_symlinks = false }) catch return false;
    if (st.kind != .directory) return false;

    const head_path = Dir.path.join(allocator, &.{ ro_dir, "HEAD" }) catch return true;
    defer allocator.free(head_path);
    const head_raw = Dir.cwd().readFileAlloc(io, head_path, allocator, .limited(128)) catch return true;
    defer allocator.free(head_raw);
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, head_raw, "\r\n"), ws.cursor_commit_sha)) return true;

    const cd_path = Dir.path.join(allocator, &.{ ro_dir, "commondir" }) catch return true;
    defer allocator.free(cd_path);
    const cd_raw = Dir.cwd().readFileAlloc(io, cd_path, allocator, .limited(Dir.max_path_bytes + 4)) catch return true;
    defer allocator.free(cd_raw);
    return !std.mem.eql(u8, std.mem.trimEnd(u8, cd_raw, "\r\n"), common_git_dir);
}

/// Acquires and holds `NodeLock.tryAcquireExisting` (zero `.lock` creation; skips on contention),
/// reloads the authoritative workspace row from `ctx.db` under lock, re-stats existing `ro-gitdir`
/// and `runtime/<id>/bindings.{json,env}`, and heals stale post-`mv` paths without ever overwriting
/// concurrent `snap`/`restore` commits or resurrecting deleted `rm` directories.
fn healExistingRuntimeLockedBestEffort(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *RepoCtx,
    ws: *const store.WorkspaceRecord,
    bindings_relocated: bool,
    pre_probes_opt: ?[]const bindings_cli.PortProbeStatus,
    environ_map: *const std.process.Environ.Map,
) void {
    if (ws.state != .ready) return;
    const common_git_dir = git.resolveCommonGitDir(allocator, io, ctx.repo.git_dir_path, environ_map) catch return;
    defer allocator.free(common_git_dir);

    if (!bindings_relocated and !roGitDirNeedsHeal(allocator, io, ws, common_git_dir)) return;

    var nlock = switch (store.NodeLock.tryAcquireExisting(io, ctx.locks_dir, ws.node_id) catch return) {
        .acquired => |lk| lk,
        .contended, .missing_unlocked => return,
    };
    defer nlock.release();

    var fresh_ws = (store.getWorkspaceById(allocator, &ctx.db, ws.node_id) catch return) orelse return;
    defer fresh_ws.deinit(allocator);
    if (fresh_ws.state != .ready) return;
    cmd_ctx.hydrateWs(allocator, ctx.repo_store, &fresh_ws);

    if (core.isFullHexSha(fresh_ws.cursor_commit_sha)) {
        if (Dir.path.dirname(fresh_ws.work_path)) |fresh_node_dir| {
            if (Dir.path.join(allocator, &.{ fresh_node_dir, "ro-gitdir" }) catch null) |ro_dir| {
                defer allocator.free(ro_dir);
                if (Dir.cwd().statFile(io, ro_dir, .{ .follow_symlinks = false })) |st| {
                    if (st.kind == .directory) {
                        switch (git_shim.ensureRoGitDir(allocator, io, fresh_node_dir, fresh_ws.cursor_commit_sha, common_git_dir)) {
                            .ok => |canon| allocator.free(canon),
                            .stale, .unavailable => {},
                        }
                    }
                } else |_| {}
            }
        }
    }

    if (bindings_relocated and fresh_ws.slot != null) {
        var fresh_meta = exec_env.decodeNodeEffectiveConfig(allocator, fresh_ws.metadata_json) catch null;
        defer if (fresh_meta) |*fm| fm.deinit();
        if (fresh_meta) |*fm| {
            if (fm.value.bindings_frozen) |*fresh_frozen| {
                var rb = bindings_cli.rebindFrozenBindingsForRepoStore(allocator, ctx.repo_store, fresh_ws.node_id, fresh_frozen) catch return;
                defer rb.deinit(allocator);
                if (!rb.relocated) return;
                if (pre_probes_opt) |probes| {
                    if (probes.len == rb.frozen.ports.len) {
                        bindings_cli.refreshExistingReboundBindingsBestEffort(allocator, io, &rb.frozen, probes);
                        return;
                    }
                }
                var probed = bindings_cli.probePorts(allocator, io, rb.frozen.ports) catch return;
                defer probed.deinit(allocator);
                bindings_cli.refreshExistingReboundBindingsBestEffort(allocator, io, &rb.frozen, probed.statuses);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Read-only commands: ls, show, status, diff, refs, ops
// ---------------------------------------------------------------------------

const LsWorkspaceJson = struct {
    node_id: []const u8,
    name: []const u8,
    state: []const u8,
    slot: ?i64,
    backend_used: []const u8,
    work_path: []const u8,
    base_commit_sha: []const u8,
    cursor_commit_sha: []const u8,
    public_base_sha: ?[]const u8,
    next_seq: i64,
    origin_kind: []const u8,
    origin_commit_sha: ?[]const u8,
    origin_source_node_id: ?[]const u8,
    origin_source_name: ?[]const u8,
    export_fresh: bool,
    last_export_ref: ?[]const u8,
    born_dirty: bool,
    host_dirty_state: []const u8,
    build_generation: i64,
    slots: std.json.Value,
};

const LsDeletedJson = struct {
    node_id: []const u8,
    name: []const u8,
    origin_kind: []const u8,
    origin_commit_sha: ?[]const u8,
    origin_source_node_id: ?[]const u8,
    origin_source_name: ?[]const u8,
    base_commit_sha: []const u8,
    last_cursor_commit_sha: ?[]const u8,
    last_export_ref: ?[]const u8,
    last_export_sha: ?[]const u8,
    born_dirty: bool,
    discarded_unexported: bool,
    slot_released: ?i64,
    created_at_ms: i64,
    deleted_at_ms: i64,
    deleted_by_op_id: ?[]const u8,
};

pub fn cmdLs(env: ExecEnv, args: args_mod.LsArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "ls";
    var ctx = switch (openRepoContextWithMode(env, t_cmd, .local_only)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const wss = store.listWorkspaces(a, &ctx.db, ctx.repo.repo_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list workspaces", false, "");
    };
    defer store.freeRecords(store.WorkspaceRecord, a, wss);
    hydrateWsSlice(a, ctx.repo_store, wss);

    const deleted_rows: []store.DeletedWorkspaceRecord = if (args.deleted)
        store.listDeletedWorkspaces(a, &ctx.db, ctx.repo.repo_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list deleted workspaces", false, "");
        }
    else
        &.{};
    defer if (args.deleted) store.freeRecords(store.DeletedWorkspaceRecord, a, deleted_rows);

    var slots_arena = std.heap.ArenaAllocator.init(a);
    defer slots_arena.deinit();
    const s_alloc = slots_arena.allocator();
    const empty_slots_obj: std.json.Value = .{ .object = .empty };

    var db_repo_opt = store.getPrimaryRepo(a, &ctx.db) catch null;
    defer if (db_repo_opt) |*dr| dr.deinit(a);
    const fallback_old_host: []const u8 = if (db_repo_opt) |dr| dr.host_root_path else "";
    const fallback_old_store: []const u8 = if (fallback_old_host.len > 0)
        (store.projectStoreDir(s_alloc, fallback_old_host) catch "")
    else
        "";

    const ws_items = a.alloc(LsWorkspaceJson, wss.len) catch return .general_error;
    defer a.free(ws_items);
    for (wss, 0..) |*w, i| {
        var parsed_meta = exec_env.decodeNodeEffectiveConfig(a, w.metadata_json) catch null;
        defer if (parsed_meta) |*pm| pm.deinit();

        var old_repo_store: []const u8 = fallback_old_store;
        var old_host_root: []const u8 = fallback_old_host;
        var bindings_relocated = false;
        if (parsed_meta) |*pm| {
            if (pm.value.bindings_frozen) |*frozen| {
                if (bindings_cli.deriveOldRepoPrefixes(s_alloc, w.node_id, frozen.runtime_dir) catch null) |derived| {
                    if (derived.old_repo_store.len > 0) old_repo_store = derived.old_repo_store;
                    if (derived.old_host_root.len > 0) old_host_root = derived.old_host_root;
                }
                bindings_relocated = (old_repo_store.len > 0 and !std.mem.eql(u8, old_repo_store, ctx.repo_store)) or
                    (old_host_root.len > 0 and !std.mem.eql(u8, old_host_root, ctx.repo.host_root_path));
            }
        }
        if (w.state == .ready and !env.dry_run) {
            healExistingRuntimeLockedBestEffort(a, env.io, &ctx, w, bindings_relocated, null, env.environ_map);
        }

        const parsed_slots: std.json.Value = blk: {
            if (w.slot_values_json.len == 0) break :blk empty_slots_obj;
            var pv = std.json.parseFromSliceLeaky(std.json.Value, s_alloc, w.slot_values_json, .{}) catch break :blk empty_slots_obj;
            if (pv != .object) break :blk empty_slots_obj;
            const store_moved = old_repo_store.len > 0 and !std.mem.eql(u8, old_repo_store, ctx.repo_store);
            const host_moved = old_host_root.len > 0 and !std.mem.eql(u8, old_host_root, ctx.repo.host_root_path);
            if (store_moved or host_moved) {
                const changed = bindings_cli.relocateJsonValueStrings(
                    s_alloc,
                    &pv,
                    old_repo_store,
                    ctx.repo_store,
                    old_host_root,
                    ctx.repo.host_root_path,
                ) catch false;
                if (changed) core.rv.hit(.bindings_relocate_mv);
            }
            break :blk pv;
        };
        ws_items[i] = .{
            .node_id = w.node_id,
            .name = w.name,
            .state = w.state.asString(),
            .slot = w.slot,
            .backend_used = w.backend_used.dbName(),
            .work_path = w.work_path,
            .base_commit_sha = w.base_commit_sha,
            .cursor_commit_sha = w.cursor_commit_sha,
            .public_base_sha = w.public_base_sha,
            .next_seq = w.next_seq,
            .origin_kind = w.origin_kind.asString(),
            .origin_commit_sha = w.origin_commit_sha,
            .origin_source_node_id = w.origin_source_node_id,
            .origin_source_name = w.origin_source_name,
            .export_fresh = computeWorkspaceExportFresh(a, env.io, &ctx, w, env.environ_map, false) catch false,
            .last_export_ref = w.last_export_ref,
            .born_dirty = w.born_dirty,
            .host_dirty_state = w.host_dirty_state.asString(),
            .build_generation = w.build_generation,
            .slots = parsed_slots,
        };
    }

    const del_items = a.alloc(LsDeletedJson, deleted_rows.len) catch return .general_error;
    defer a.free(del_items);
    for (deleted_rows, 0..) |*d, i| {
        del_items[i] = .{
            .node_id = d.node_id,
            .name = d.name,
            .origin_kind = d.origin_kind.asString(),
            .origin_commit_sha = d.origin_commit_sha,
            .origin_source_node_id = d.origin_source_node_id,
            .origin_source_name = d.origin_source_name,
            .base_commit_sha = d.base_commit_sha,
            .last_cursor_commit_sha = d.last_cursor_commit_sha,
            .last_export_ref = d.last_export_ref,
            .last_export_sha = d.last_export_sha,
            .born_dirty = d.born_dirty,
            .discarded_unexported = d.discarded_unexported,
            .slot_released = d.slot_released,
            .created_at_ms = d.created_at_ms,
            .deleted_at_ms = d.deleted_at_ms,
            .deleted_by_op_id = d.deleted_by_op_id,
        };
    }

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .repo_id = ctx.repo.repo_id,
            .include_deleted = args.deleted,
            .workspaces = ws_items,
            .deleted_workspaces = del_items,
        }, &.{});
    }
    for (ws_items) |w| {
        env.stdout.print("{s}\t{s}\t{s}\torigin={s}\t{s}\n", .{
            w.name, w.state, w.node_id, w.origin_kind, w.last_export_ref orelse "-",
        }) catch return .general_error;
    }
    if (args.deleted) {
        for (del_items) |d| {
            env.stdout.print("{s}\tabsent\t{s}\tdeleted_at={d}\t{s}\n", .{
                d.name, d.node_id, d.deleted_at_ms, d.last_export_ref orelse "-",
            }) catch return .general_error;
        }
    }
    return .ok;
}

const ShowWorkspaceFields = struct {
    target_kind: []const u8 = "workspace",
    node_id: []const u8,
    name: []const u8,
    state: []const u8,
    backend_used: []const u8,
    work_path: []const u8,
    index_path: []const u8,
    ephemeral_root_path: ?[]const u8,
    ro_gitdir_path: []const u8,
    base_commit_sha: []const u8,
    cursor_commit_sha: []const u8,
    public_base_sha: ?[]const u8,
    next_seq: i64,
    build_generation: i64,
    origin_kind: []const u8,
    origin_commit_sha: ?[]const u8,
    origin_source_node_id: ?[]const u8,
    origin_source_name: ?[]const u8,
    born_dirty: bool,
    host_dirty_state: []const u8,
    export_fresh: bool,
    last_export_ref: ?[]const u8,
    last_export_sha: ?[]const u8,
    seed_files_count: usize,
    snapshots_count: usize,
    bindings: ?bindings_cli.BindingsJsonView,
    created_at_ms: i64,
    updated_at_ms: i64,
};

pub fn cmdShow(env: ExecEnv, args: args_mod.ShowArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "show";
    var ctx = switch (openRepoContextWithMode(env, t_cmd, .local_only)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const parsed_raw = core.parseTarget(args.target) catch |err| switch (err) {
        error.InvalidSelector => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_SELECTOR", "invalid show target selector", false, "use <ws>, <ws>@<base|cursor|tip|ckpt-N>, host@<rev>, pin:<name>, or <sha>"),
        error.InvalidPath => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "invalid show target path", false, "pass an existing workspace directory path via path:<dir>"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_REF", "invalid show target reference", false, "use <ws>, <ws>@<sel>, host@<rev>, pin:<name>, or <sha>"),
    };
    const parsed = resolveParsedTargetPreferWs(a, &ctx, args.target, parsed_raw) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to resolve show target workspace", false, "run `metafs sys doctor` to check state.db integrity");
    };

    switch (parsed) {
        .tree => |tref| {
            var resolved = switch (resolveParsedTreeOrErr(a, env, &ctx, t_cmd, tref, false)) {
                .ok => |r| r,
                .exit_code => |code| return code,
            };
            defer resolved.deinit(a);
            if (resolved == .host) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_NAME", "cannot inspect live host tree directly with show", false, "pass a workspace name (`metafs show <ws>`) or a host commit (`metafs show host@HEAD`)");
            }
            const ws = &resolved.workspace;
            const node_dir = Dir.path.dirname(ws.work_path) orelse ctx.repo.ws_root_path;
            const ro_gitdir = Dir.path.join(a, &.{ node_dir, "ro-gitdir" }) catch return .general_error;
            defer a.free(ro_gitdir);
            const seeds = store.listSeedEntries(a, &ctx.db, ws.node_id) catch return .general_error;
            defer store.freeRecords(store.SeedEntryRecord, a, seeds);
            const snaps = store.listSnapshotCache(a, &ctx.db, ws.node_id) catch return .general_error;
            defer store.freeRecords(store.SnapshotCacheRecord, a, snaps);
            const export_fresh = computeWorkspaceExportFresh(a, env.io, &ctx, ws, env.environ_map, false) catch false;

            var parsed_meta = exec_env.decodeNodeEffectiveConfig(a, ws.metadata_json) catch null;
            defer if (parsed_meta) |*pm| pm.deinit();
            var rebound_opt: ?bindings_cli.ReboundFrozenBindings = null;
            defer if (rebound_opt) |*rb| rb.deinit(a);
            var probed_opt: ?bindings_cli.ProbedPorts = null;
            defer if (probed_opt) |*p| p.deinit(a);
            var view: ?bindings_cli.BindingsJsonView = null;
            var warnings: []const []const u8 = &.{};
            if (ws.slot != null) {
                if (parsed_meta) |*pm| {
                    if (pm.value.bindings_frozen) |*frozen| {
                        const rb = bindings_cli.rebindFrozenBindingsForRepoStore(a, ctx.repo_store, ws.node_id, frozen) catch return .general_error;
                        rebound_opt = rb;
                        const probed = bindings_cli.probePorts(a, env.io, rebound_opt.?.frozen.ports) catch return .general_error;
                        probed_opt = probed;
                        view = .{ .frozen = &rebound_opt.?.frozen, .probes = probed_opt.?.statuses };
                        warnings = probed_opt.?.warnings;
                    }
                }
            }
            if (!env.dry_run and ws.state == .ready) {
                healExistingRuntimeLockedBestEffort(
                    a,
                    env.io,
                    &ctx,
                    ws,
                    if (rebound_opt) |rb| rb.relocated else false,
                    if (probed_opt) |p| p.statuses else null,
                    env.environ_map,
                );
            }

            const data: ShowWorkspaceFields = .{
                .node_id = ws.node_id,
                .name = ws.name,
                .state = ws.state.asString(),
                .backend_used = ws.backend_used.dbName(),
                .work_path = ws.work_path,
                .index_path = ws.index_path,
                .ephemeral_root_path = ws.ephemeral_root_path,
                .ro_gitdir_path = ro_gitdir,
                .base_commit_sha = ws.base_commit_sha,
                .cursor_commit_sha = ws.cursor_commit_sha,
                .public_base_sha = ws.public_base_sha,
                .next_seq = ws.next_seq,
                .build_generation = ws.build_generation,
                .origin_kind = ws.origin_kind.asString(),
                .origin_commit_sha = ws.origin_commit_sha,
                .origin_source_node_id = ws.origin_source_node_id,
                .origin_source_name = ws.origin_source_name,
                .born_dirty = ws.born_dirty,
                .host_dirty_state = ws.host_dirty_state.asString(),
                .export_fresh = export_fresh,
                .last_export_ref = ws.last_export_ref,
                .last_export_sha = ws.last_export_sha,
                .seed_files_count = seeds.len,
                .snapshots_count = snaps.len,
                .bindings = view,
                .created_at_ms = ws.created_at_ms,
                .updated_at_ms = ws.updated_at_ms,
            };
            if (env.json) {
                return json_mod.emitReadOnly(env.stdout, true, t_cmd, data, warnings);
            }
            env.stdout.print("{s} ({s}) [{s}] cursor={s} base={s} snaps={d} seeds={d}\n", .{
                data.name, data.node_id, data.state, data.cursor_commit_sha, data.base_commit_sha, data.snapshots_count, data.seed_files_count,
            }) catch return .general_error;
            return .ok;
        },
        .snapshot => |sref| {
            var sr = switch (resolveParsedSnapshotOrErr(a, env, &ctx, t_cmd, sref)) {
                .ok => |s| s,
                .exit_code => |code| return code,
            };
            defer sr.deinit(a);
            const tree_sha = git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, sr.sha, env.environ_map) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to resolve snapshot tree SHA", false, "");
            };
            var meta = git.readCommitTrailers(a, env.io, ctx.repo.git_dir_path, sr.sha, env.environ_map) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to read snapshot commit trailers", false, "");
            };
            defer meta.deinit(a);

            const parents = a.alloc([]const u8, meta.parent_shas.len) catch return .general_error;
            defer a.free(parents);
            for (meta.parent_shas, 0..) |*ps, i| parents[i] = ps[0..];

            var roots: std.ArrayList([]const u8) = .empty;
            defer roots.deinit(a);
            const all_refs_opt: ?[]git.RefEntry = git.listMetafsRefs(a, env.io, ctx.repo.git_dir_path, null, env.environ_map) catch null;
            defer if (all_refs_opt) |ars| git.freeRefEntries(a, ars);
            const all_refs: []const git.RefEntry = all_refs_opt orelse &.{};
            for (all_refs) |r| {
                if (std.mem.eql(u8, &r.sha, &sr.sha)) {
                    roots.append(a, r.name) catch {};
                }
            }

            const origin_hex: ?[]const u8 = if (meta.origin_sha) |*o| o[0..] else null;
            if (env.json) {
                return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
                    .target_kind = "snapshot",
                    .commit_sha = sr.sha[0..],
                    .tree_sha = tree_sha[0..],
                    .parent_shas = parents,
                    .message = meta.message,
                    .created_at_ms = meta.created_at_ms,
                    .trailers = .{
                        .node_id = meta.node_id,
                        .seq = meta.seq,
                        .kind = meta.kind,
                        .origin = origin_hex,
                        .born_dirty = meta.born_dirty,
                    },
                    .roots = roots.items,
                }, &.{});
            }
            env.stdout.print("snapshot {s} tree={s} message={s}\n", .{ sr.sha[0..], tree_sha[0..], meta.message }) catch return .general_error;
            return .ok;
        },
    }
}

pub fn cmdStatus(env: ExecEnv, args: args_mod.StatusArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "status";
    var ctx = switch (openRepoContextWithMode(env, t_cmd, .local_only)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var ws = switch (resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, args.ws)) {
        .ok => |w| w,
        .exit_code => |code| return code,
    };
    defer ws.deinit(a);

    if (ws.state != .ready) {
        return cmd_ctx.emitWorkspaceNotReadyError(a, env, t_cmd, env.dry_run, "workspace", ws.name, ws.state);
    }

    var eph = loadNodeEphemeralExcludes(a, &ctx.db, ws.node_id) catch return .general_error;
    defer eph.deinit(a);
    const g_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, eph.patterns);
    const cur_tree_sha = git.currentWorkTreeSha(a, env.io, g_env) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to inspect workspace tree", false, "");
    };
    var diff_res = git.diffWorkspace(a, env.io, g_env, ws.base_commit_sha, true) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to diff workspace against base", false, "");
    };
    defer diff_res.deinit(a);

    const seeds = store.listSeedEntries(a, &ctx.db, ws.node_id) catch return .general_error;
    defer store.freeRecords(store.SeedEntryRecord, a, seeds);
    const snaps = store.listSnapshotCache(a, &ctx.db, ws.node_id) catch return .general_error;
    defer store.freeRecords(store.SnapshotCacheRecord, a, snaps);
    var step_view = cmd_step_log.buildStatusStepView(a, env.io, &ctx.db, &ws, g_env, snaps) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to compute workspace state digest", false, "");
    };
    defer step_view.deinit(a);
    const node_dir = Dir.path.dirname(ws.work_path) orelse ctx.repo.ws_root_path;
    const ro_gitdir = Dir.path.join(a, &.{ node_dir, "ro-gitdir" }) catch return .general_error;
    defer a.free(ro_gitdir);
    const export_fresh = if (ws.last_export_tree_sha) |et| std.mem.eql(u8, et, &cur_tree_sha) else false;

    var parsed_meta = exec_env.decodeNodeEffectiveConfig(a, ws.metadata_json) catch null;
    defer if (parsed_meta) |*pm| pm.deinit();
    var rebound_opt: ?bindings_cli.ReboundFrozenBindings = null;
    defer if (rebound_opt) |*rb| rb.deinit(a);
    var probed_opt: ?bindings_cli.ProbedPorts = null;
    defer if (probed_opt) |*p| p.deinit(a);
    var view: ?bindings_cli.BindingsJsonView = null;
    var warnings: []const []const u8 = &.{};
    if (ws.slot != null) {
        if (parsed_meta) |*pm| {
            if (pm.value.bindings_frozen) |*frozen| {
                const rb = bindings_cli.rebindFrozenBindingsForRepoStore(a, ctx.repo_store, ws.node_id, frozen) catch return .general_error;
                rebound_opt = rb;
                const probed = bindings_cli.probePorts(a, env.io, rebound_opt.?.frozen.ports) catch return .general_error;
                probed_opt = probed;
                view = .{ .frozen = &rebound_opt.?.frozen, .probes = probed_opt.?.statuses };
                warnings = probed_opt.?.warnings;
            }
        }
    }
    if (!env.dry_run and ws.state == .ready) {
        healExistingRuntimeLockedBestEffort(
            a,
            env.io,
            &ctx,
            &ws,
            if (rebound_opt) |rb| rb.relocated else false,
            if (probed_opt) |p| p.statuses else null,
            env.environ_map,
        );
    }

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .target_kind = "workspace",
            .node_id = ws.node_id,
            .name = ws.name,
            .state = ws.state.asString(),
            .backend_used = ws.backend_used.dbName(),
            .work_path = ws.work_path,
            .index_path = ws.index_path,
            .ephemeral_root_path = ws.ephemeral_root_path,
            .ro_gitdir_path = ro_gitdir,
            .base_commit_sha = ws.base_commit_sha,
            .cursor_commit_sha = ws.cursor_commit_sha,
            .public_base_sha = ws.public_base_sha,
            .next_seq = ws.next_seq,
            .build_generation = ws.build_generation,
            .origin_kind = ws.origin_kind.asString(),
            .origin_commit_sha = ws.origin_commit_sha,
            .origin_source_node_id = ws.origin_source_node_id,
            .origin_source_name = ws.origin_source_name,
            .born_dirty = ws.born_dirty,
            .host_dirty_state = ws.host_dirty_state.asString(),
            .export_fresh = export_fresh,
            .last_export_ref = ws.last_export_ref,
            .last_export_sha = ws.last_export_sha,
            .seed_files_count = seeds.len,
            .snapshots_count = snaps.len,
            .bindings = view,
            .created_at_ms = ws.created_at_ms,
            .updated_at_ms = ws.updated_at_ms,
            .current_tree_sha = cur_tree_sha[0..],
            .files_changed = diff_res.summary.files_changed,
            .additions = diff_res.summary.additions,
            .deletions = diff_res.summary.deletions,
            .snapshots = step_view.snapshots,
            .here = step_view.hereJson(),
            .trail = step_view.trail,
        }, warnings);
    }
    env.stdout.print("{s} [{s}] changed={d} (+{d}/-{d}) export_fresh={} seeds={d}\n", .{
        ws.name, ws.state.asString(), diff_res.summary.files_changed, diff_res.summary.additions, diff_res.summary.deletions, export_fresh, seeds.len,
    }) catch return .general_error;
    cmd_step_log.printHumanStatusExtras(env.stdout, &step_view) catch return .general_error;
    for (warnings) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }
    return .ok;
}

const ResolvedDiffSide = struct {
    raw: []const u8,
    kind: []const u8,
    commit_sha: ?[40]u8 = null,
    node_id: ?[]u8 = null,
    work_tree: ?[]u8 = null,
    index_file: ?[]u8 = null,
    eph: ?NodeEphemeralExcludes = null,

    fn deinit(self: *ResolvedDiffSide, allocator: std.mem.Allocator) void {
        if (self.node_id) |s| allocator.free(s);
        if (self.work_tree) |s| allocator.free(s);
        if (self.index_file) |s| allocator.free(s);
        if (self.eph) |*e| e.deinit(allocator);
    }

    fn endpoint(self: *const ResolvedDiffSide) git.DiffEndpoint {
        if (self.commit_sha) |sha| return .{ .snapshot = sha };
        return .{ .tree = .{
            .work_tree = self.work_tree.?,
            .index_file = self.index_file.?,
            .ephemeral_excludes = if (self.eph) |*e| e.patterns else &.{},
        } };
    }
};

fn resolveDiffSideOrErr(
    allocator: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    cmd: []const u8,
    raw: []const u8,
    target_in: core.TargetRef,
) ResultOrExit(ResolvedDiffSide) {
    const target = resolveParsedTargetPreferWs(allocator, ctx, raw, target_in) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd, "DB_QUERY_FAILED", "failed to resolve diff target workspace", false, "") };
    };
    switch (target) {
        .snapshot => |sref| {
            var sr = switch (resolveParsedSnapshotOrErr(allocator, env, ctx, cmd, sref)) {
                .ok => |s| s,
                .exit_code => |code| return .{ .exit_code = code },
            };
            defer sr.deinit(allocator);
            const nid = sr.source_node_id;
            sr.source_node_id = null;
            return .{ .ok = .{
                .raw = raw,
                .kind = "snapshot",
                .commit_sha = sr.sha,
                .node_id = nid,
            } };
        },
        .tree => |tref| {
            var rt = switch (resolveParsedTreeOrErr(allocator, env, ctx, cmd, tref, false)) {
                .ok => |r| r,
                .exit_code => |code| return .{ .exit_code = code },
            };
            defer rt.deinit(allocator);
            switch (rt) {
                .host => {
                    const wt = allocator.dupe(u8, ctx.repo.host_root_path) catch return .{ .exit_code = .general_error };
                    errdefer allocator.free(wt);
                    const idx = Dir.path.join(allocator, &.{ ctx.repo.git_dir_path, "index" }) catch return .{ .exit_code = .general_error };
                    return .{ .ok = .{ .raw = raw, .kind = "tree", .work_tree = wt, .index_file = idx } };
                },
                .workspace => |*ws| {
                    if (ws.state != .ready) {
                        return .{ .exit_code = cmd_ctx.emitWorkspaceNotReadyError(allocator, env, cmd, env.dry_run, "diff workspace", ws.name, ws.state) };
                    }
                    const nid = allocator.dupe(u8, ws.node_id) catch return .{ .exit_code = .general_error };
                    errdefer allocator.free(nid);
                    const wt = allocator.dupe(u8, ws.work_path) catch return .{ .exit_code = .general_error };
                    errdefer allocator.free(wt);
                    const idx = allocator.dupe(u8, ws.index_path) catch return .{ .exit_code = .general_error };
                    errdefer allocator.free(idx);
                    const eph = loadNodeEphemeralExcludes(allocator, &ctx.db, ws.node_id) catch return .{ .exit_code = .general_error };
                    return .{ .ok = .{ .raw = raw, .kind = "tree", .node_id = nid, .work_tree = wt, .index_file = idx, .eph = eph } };
                },
            }
        },
    }
}

pub fn cmdDiff(env: ExecEnv, args: args_mod.DiffArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "diff";
    var ctx = switch (openRepoContextWithMode(env, t_cmd, .local_only)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var range_buf: ?[]u8 = null;
    defer if (range_buf) |rb| a.free(rb);

    const range_str: []const u8 = if (std.mem.indexOf(u8, args.target, "..") != null)
        args.target
    else blk: {
        // Bare `diff <ws>` ≡ `diff <ws>@base..<ws>`.
        const s = std.fmt.allocPrint(a, "{s}@base..{s}", .{ args.target, args.target }) catch return .general_error;
        range_buf = s;
        break :blk s;
    };

    const sep_idx = std.mem.indexOf(u8, range_str, "..").?;
    const left_raw = range_str[0..sep_idx];
    const right_raw = range_str[sep_idx + 2 ..];

    const range = core.parseRange(range_str) catch |err| switch (err) {
        error.InvalidSelector => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_SELECTOR", "invalid diff range selector", false, "use <a>..<b> or <ws>"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_REF", "invalid diff range", false, "use <a>..<b> or <ws>"),
    };

    var left = switch (resolveDiffSideOrErr(a, env, &ctx, t_cmd, left_raw, range.from)) {
        .ok => |l| l,
        .exit_code => |code| return code,
    };
    defer left.deinit(a);
    var right = switch (resolveDiffSideOrErr(a, env, &ctx, t_cmd, right_raw, range.to)) {
        .ok => |r| r,
        .exit_code => |code| return code,
    };
    defer right.deinit(a);

    const quadrant: []const u8 = if (left.commit_sha != null and right.commit_sha != null)
        "snap..snap"
    else if (left.commit_sha != null)
        "snap..tree"
    else if (right.commit_sha != null)
        "tree..snap"
    else
        "tree..tree";

    var res = git.diffRange(a, env.io, ctx.repo.git_dir_path, left.endpoint(), right.endpoint(), args.stat_only, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to compute diff range", false, "");
    };
    defer res.deinit(a);

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .from = .{
                .raw = left.raw,
                .kind = left.kind,
                .commit_sha = if (left.commit_sha) |*s| s[0..] else null,
                .node_id = left.node_id,
            },
            .to = .{
                .raw = right.raw,
                .kind = right.kind,
                .commit_sha = if (right.commit_sha) |*s| s[0..] else null,
                .node_id = right.node_id,
            },
            .quadrant = quadrant,
            .files_changed = res.summary.files_changed,
            .additions = res.summary.additions,
            .deletions = res.summary.deletions,
            .has_unmerged = res.summary.has_unmerged,
            .patch = res.patch,
            .tier = @tagName(res.tier),
        }, &.{});
    }
    env.stdout.writeAll(res.patch) catch return .general_error;
    return .ok;
}

const RefItemJson = struct {
    ref: []const u8,
    sha: []const u8,
    kind: []const u8,
    node_id: ?[]const u8,
    seq: ?u64,
    pin_name: ?[]const u8,
    transient: bool,
};

fn classifyMetafsRef(ref_name: []const u8) struct {
    kind: []const u8,
    node_id: ?[]const u8 = null,
    seq: ?u64 = null,
    pin_name: ?[]const u8 = null,
    transient: bool = false,
} {
    if (std.mem.startsWith(u8, ref_name, "refs/metafs/pins/")) {
        return .{ .kind = "pin", .pin_name = ref_name["refs/metafs/pins/".len..] };
    }
    if (std.mem.startsWith(u8, ref_name, "refs/metafs/nodes/")) {
        const rest = ref_name["refs/metafs/nodes/".len..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return .{ .kind = "base", .node_id = rest };
        const nid = rest[0..slash];
        const tail = rest[slash + 1 ..];
        if (std.mem.eql(u8, tail, "base")) return .{ .kind = "base", .node_id = nid };
        if (std.mem.eql(u8, tail, "head")) return .{ .kind = "head", .node_id = nid };
        if (std.mem.eql(u8, tail, "cursor")) return .{ .kind = "cursor", .node_id = nid };
        if (std.mem.eql(u8, tail, "cursor-next")) return .{ .kind = "cursor_next", .node_id = nid, .transient = true };
        if (std.mem.startsWith(u8, tail, "branch/")) {
            const seq = std.fmt.parseUnsigned(u64, tail["branch/".len..], 10) catch null;
            return .{ .kind = "branch", .node_id = nid, .seq = seq };
        }
    }
    return .{ .kind = "pin" };
}

pub fn cmdRefs(env: ExecEnv, args: args_mod.RefsArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "refs";
    var ctx = switch (openRepoContextWithMode(env, t_cmd, .local_only)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var prefix_owned: ?[]u8 = null;
    defer if (prefix_owned) |p| a.free(p);
    var ws_opt: ?store.WorkspaceRecord = null;
    defer if (ws_opt) |*w| w.deinit(a);

    const prefix: ?[]const u8 = if (args.pins)
        "refs/metafs/pins/"
    else if (args.node) |nraw| blk: {
        ws_opt = switch (resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, nraw)) {
            .ok => |w| w,
            .exit_code => |code| return code,
        };
        const p = std.fmt.allocPrint(a, "refs/metafs/nodes/{s}/", .{ws_opt.?.node_id}) catch return .general_error;
        prefix_owned = p;
        break :blk p;
    } else null;

    const entries = git.listMetafsRefs(a, env.io, ctx.repo.git_dir_path, prefix, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to list refs/metafs/*", false, "");
    };
    defer git.freeRefEntries(a, entries);

    const items = a.alloc(RefItemJson, entries.len) catch return .general_error;
    defer a.free(items);
    for (entries, 0..) |*e, i| {
        const info = classifyMetafsRef(e.name);
        items[i] = .{
            .ref = e.name,
            .sha = e.sha[0..],
            .kind = info.kind,
            .node_id = info.node_id,
            .seq = info.seq,
            .pin_name = info.pin_name,
            .transient = info.transient,
        };
    }

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .repo_id = ctx.repo.repo_id,
            .refs = items,
        }, &.{});
    }
    for (items) |it| {
        env.stdout.print("{s}\t{s}\t{s}\n", .{ it.ref, it.sha, it.kind }) catch return .general_error;
    }
    return .ok;
}

const OpItemJson = struct {
    op_id: []const u8,
    node_id: ?[]const u8,
    op_type: []const u8,
    step: []const u8,
    status: []const u8,
    pid: i64,
    pid_start_time_ms: i64,
    alive_status: []const u8,
    started_at_ms: i64,
    updated_at_ms: i64,
    error_message: ?[]const u8,
    payload_json: []const u8,
};

pub fn cmdOps(env: ExecEnv, args: args_mod.OpsArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "ops";
    var ctx = switch (openRepoContextWithMode(env, t_cmd, .local_only)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var ws_opt: ?store.WorkspaceRecord = null;
    defer if (ws_opt) |*w| w.deinit(a);
    const node_filter: ?[]const u8 = if (args.node) |nraw| blk: {
        ws_opt = switch (resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, nraw)) {
            .ok => |w| w,
            .exit_code => |code| return code,
        };
        break :blk ws_opt.?.node_id;
    } else null;

    const rows = store.listOps(a, &ctx.db, ctx.repo.repo_id, node_filter, args.all) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list op_journal rows", false, "");
    };
    defer store.freeRecords(store.OpJournalRecord, a, rows);

    const items = a.alloc(OpItemJson, rows.len) catch return .general_error;
    defer a.free(items);
    for (rows, 0..) |r, i| {
        const alive_str: []const u8 = if (store.isOpHolderAlive(r.pid, r.pid_start_time_ms)) "alive" else "dead";
        items[i] = .{
            .op_id = r.op_id,
            .node_id = r.node_id,
            .op_type = r.op_type.dbName(),
            .step = r.step,
            .status = r.status.dbName(),
            .pid = r.pid,
            .pid_start_time_ms = r.pid_start_time_ms,
            .alive_status = alive_str,
            .started_at_ms = r.started_at_ms,
            .updated_at_ms = r.updated_at_ms,
            .error_message = r.error_message,
            .payload_json = r.payload_json,
        };
    }

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .repo_id = ctx.repo.repo_id,
            .include_all = args.all,
            .ops = items,
        }, &.{});
    }
    for (items) |it| {
        env.stdout.print("{s}\t{s}\t{s}\t{s}\tpid={d}({s})\n", .{
            it.op_id, it.op_type, it.step, it.status, it.pid, it.alive_status,
        }) catch return .general_error;
    }
    return .ok;
}
