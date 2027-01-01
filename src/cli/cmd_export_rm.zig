//! CLI v2 `export`, `rm`, `pin`, and `unpin` command handlers plus shared export-freshness guard.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const git = @import("git");
const args_mod = @import("args.zig");
const json_mod = @import("json.zig");
const commands = @import("commands.zig");

const Io = std.Io;
const cmd_ctx = @import("cmd_ctx.zig");
const cmd_fs = @import("cmd_fs.zig");
const cmd_create = @import("cmd_create.zig");
const cmd_step_log = @import("cmd_step_log.zig");

const ExecEnv = cmd_ctx.ExecEnv;
const RepoCtx = cmd_ctx.RepoCtx;
const currentPid = cmd_ctx.currentPid;
const emitDeletedHintOrNotFound = cmd_ctx.emitDeletedHintOrNotFound;
const freeOwnedStrs = cmd_ctx.freeOwnedStrs;
const hydrateWs = cmd_ctx.hydrateWs;
const loadNodeEphemeralExcludes = cmd_ctx.loadNodeEphemeralExcludes;
const makeGitEnv = cmd_ctx.makeGitEnv;
const nowMs = cmd_ctx.nowMs;
const openRepoContextOrErr = cmd_ctx.openRepoContextOrErr;
const openRepoContextWithMode = cmd_ctx.openRepoContextWithMode;
const hasActiveBuildLeasesComposite = cmd_ctx.hasActiveBuildLeasesComposite;
const ownStr = cmd_ctx.ownStr;
const resolveParsedSnapshotOrErr = cmd_ctx.resolveParsedSnapshotOrErr;
const resolveParsedTargetPreferWs = cmd_ctx.resolveParsedTargetPreferWs;
const resolveParsedTreeOrErr = cmd_ctx.resolveParsedTreeOrErr;
const resolveSnapshotTargetOrErr = cmd_ctx.resolveSnapshotTargetOrErr;
const resolveWorkspaceTargetOrErr = cmd_ctx.resolveWorkspaceTargetOrErr;
const serializeExportBranch = cmd_ctx.serializeExportBranch;
const serializeExportSnapshot = cmd_ctx.serializeExportSnapshot;
const serializeRmDeleting = cmd_ctx.serializeRmDeleting;
const removeWorkspaceDirs = cmd_fs.removeWorkspaceDirs;
const walkNonPrivateOriginSha = cmd_create.walkNonPrivateOriginSha;

const DirtyBaseResolution = union(enum) {
    ok: [40]u8,
    fork_forbidden,
    missing,
};

fn resolveDirtySnapshotBaseSha(
    a: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    start_sha: [40]u8,
    start_meta: *const git.CommitMeta,
    environ_map: *const std.process.Environ.Map,
) DirtyBaseResolution {
    if (start_meta.parent_shas.len == 0) return .missing;
    var visited: [64][40]u8 = undefined;
    var visited_len: usize = 1;
    visited[0] = start_sha;
    var cur_opt: ?[40]u8 = start_meta.parent_shas[0];

    while (cur_opt) |cur| {
        if (visited_len >= visited.len) return .missing;
        for (visited[0..visited_len]) |v| {
            if (std.mem.eql(u8, &v, &cur)) return .missing;
        }
        visited[visited_len] = cur;
        visited_len += 1;

        var pmeta = git.readCommitTrailers(a, io, git_dir, cur, environ_map) catch return .missing;
        defer pmeta.deinit(a);
        if (!pmeta.has_metafs_node_trailer) {
            return .{ .ok = cur };
        }
        if (pmeta.node_id != null and start_meta.node_id != null and !std.mem.eql(u8, pmeta.node_id.?, start_meta.node_id.?)) {
            return .fork_forbidden;
        }
        if (pmeta.kind != null and std.mem.eql(u8, pmeta.kind.?, "base")) {
            return .{ .ok = cur };
        }
        cur_opt = if (pmeta.parent_shas.len > 0) pmeta.parent_shas[0] else null;
    }
    return .missing;
}

// ---------------------------------------------------------------------------
// Command: export (live `<ws>` OR immutable `<snapshot>`)
// ---------------------------------------------------------------------------

pub fn cmdExport(env: ExecEnv, args: args_mod.ExportArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "export";
    var ctx = switch (openRepoContextWithMode(env, t_cmd, .local_only)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const parsed_target_raw = core.parseTarget(args.target) catch |err| switch (err) {
        error.InvalidSelector => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_SELECTOR", "invalid export target selector", false, "use <ws>, <ws>@<base|cursor|tip|ckpt-N>, host@<rev>, pin:<name>, or <sha>"),
        error.InvalidPath => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_PATH", "invalid export target path", false, "pass an existing workspace directory path via path:<dir>"),
        else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_REF", "invalid export target reference", false, "use <ws>, <ws>@<sel>, host@<rev>, pin:<name>, or <sha>"),
    };
    const parsed_target = resolveParsedTargetPreferWs(a, &ctx, args.target, parsed_target_raw) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to resolve export target workspace", false, "");
    };

    const norm_branch_ref = if (std.mem.startsWith(u8, args.branch, "refs/heads/"))
        a.dupe(u8, args.branch) catch return .general_error
    else
        std.fmt.allocPrint(a, "refs/heads/{s}", .{args.branch}) catch return .general_error;
    defer a.free(norm_branch_ref);

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer freeOwnedStrs(a, &owned_strs);

    const existing_branch_sha = git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, norm_branch_ref, env.environ_map) catch null;

    switch (parsed_target) {
        .snapshot => |sref| {
            // Immutable snapshot export: ZERO NodeLock, ZERO workspace mutation!
            var sr = switch (resolveParsedSnapshotOrErr(a, env, &ctx, t_cmd, sref)) {
                .ok => |s| s,
                .exit_code => |code| return code,
            };
            defer sr.deinit(a);
            const eff_onto: core.ExportOnto = args.onto orelse .head;
            const host_head = git.readHeadSha(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, env.environ_map) catch {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to read host git HEAD", false, "");
            };
            var meta = git.readCommitTrailers(a, env.io, ctx.repo.git_dir_path, sr.sha, env.environ_map) catch {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to inspect snapshot commit trailers", false, "");
            };
            defer meta.deinit(a);

            var src_ws_opt: ?store.WorkspaceRecord = null;
            defer if (src_ws_opt) |*w| w.deinit(a);
            if (sr.source_node_id) |sid| {
                src_ws_opt = store.getWorkspaceById(a, &ctx.db, sid) catch {
                    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to query snapshot source workspace", false, "");
                };
            }

            const snap_is_dirty = if (src_ws_opt) |*sw| sw.host_dirty_state != .clean else meta.host_dirty;
            var resolved_base_sha: [40]u8 = git.zero_sha;
            var pub_base: [40]u8 = host_head orelse git.zero_sha;
            if (eff_onto == .base) {
                const base_cand_opt: ?[40]u8 = if (src_ws_opt) |*sw|
                    git.parseShaHex(sw.base_commit_sha)
                else if (meta.origin_sha) |o|
                    o
                else if (meta.host_dirty) switch (resolveDirtySnapshotBaseSha(a, env.io, ctx.repo.git_dir_path, sr.sha, &meta, env.environ_map)) {
                    .ok => |sha| sha,
                    .fork_forbidden => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "FORK_ONTO_BASE_FORBIDDEN", "forked snapshots must flatten onto public_base_sha; --onto base is forbidden", false, "pass --onto head"),
                    .missing => null,
                } else meta.public_base_sha;
                const base_cand = base_cand_opt orelse {
                    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "MISSING_BASE", "cannot determine base commit for snapshot export", false, "use --onto head or export from live workspace");
                };
                if (std.mem.eql(u8, &base_cand, &sr.sha)) {
                    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "MISSING_BASE", "snapshot cannot use itself as --onto base parent", false, "use --onto head or export from live workspace");
                }
                _ = git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, base_cand, env.environ_map) catch {
                    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "MISSING_BASE", "resolved base commit does not exist in repository", false, "use --onto head or export from live workspace");
                };
                resolved_base_sha = base_cand;
            } else {
                const known_pub_opt: ?[40]u8 = blk: {
                    if (src_ws_opt) |*sw| {
                        if (sw.public_base_sha) |pbs| {
                            break :blk git.parseShaHex(pbs) orelse return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "invalid public_base_sha on source workspace", false, "");
                        }
                    }
                    if (meta.has_metafs_node_trailer) {
                        break :blk walkNonPrivateOriginSha(a, env.io, ctx.repo.git_dir_path, &meta, env.environ_map).public_base_sha;
                    }
                    break :blk null;
                };
                if (known_pub_opt) |kp| {
                    _ = git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, kp, env.environ_map) catch {
                        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "OBJECT_PRUNED", "source public_base_sha is missing or unreachable", false, "pin commits before host git gc");
                    };
                    pub_base = kp;
                }
            }

            if (env.dry_run) {
                effects.addRefWritten(a, .{
                    .ref = ownStr(a, &owned_strs, norm_branch_ref) catch "",
                    .old_sha = if (existing_branch_sha) |ebs| (ownStr(a, &owned_strs, &ebs) catch null) else null,
                    .new_sha = ownStr(a, &owned_strs, &sr.sha) catch "",
                }) catch {};
                effects.addFacet(a, .git_refs) catch {};
                if (env.json) {
                    return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                        .source_kind = "snapshot",
                        .node_id = sr.source_node_id,
                        .source_commit_sha = sr.sha[0..],
                        .branch_ref = norm_branch_ref,
                        .onto = eff_onto.asString(),
                        .commit_sha = @as(?[]const u8, null),
                        .tree_sha = @as(?[]const u8, null),
                        .parent_sha = @as(?[]const u8, null),
                        .flattened_fork = false,
                        .includes_host_dirty = snap_is_dirty and eff_onto == .head,
                        .overwrote_ref = existing_branch_sha != null and args.overwrite_ref,
                    }, effects.build(), &.{});
                }
                env.stdout.print("dry-run export snapshot {s} -> {s}\n", .{ sr.sha[0..12], norm_branch_ref }) catch return .general_error;
                return .ok;
            }

            const op_id = store.generateId(a, "op", env.io) catch {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "failed to generate op id", false, "");
            };
            defer a.free(op_id);
            const payload = serializeExportSnapshot(a, .{ .git_ref = norm_branch_ref, .proposed_sha = &sr.sha, .message = args.message }) catch |err| switch (err) {
                error.InvariantViolation => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "INTERNAL_INVARIANT_VIOLATION", "export snapshot payload violated runtime invariant", false, ""),
                else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "failed to serialize export op payload", false, ""),
            };
            defer a.free(payload);
            store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, null, .@"export", .export_snapshot, payload, currentPid(), nowMs(env.io)) catch |err| switch (err) {
                error.PendingOpExists => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "NODE_BUSY", "another export op is pending", true, "retry"),
                else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "JOURNAL_FAILED", "failed to record snapshot export op", true, "retry"),
            };
            var op_done = false;
            defer if (!op_done) store.finishOp(&ctx.db, op_id, .aborted, "export failed", nowMs(env.io)) catch {};

            const g_env: git.GitEnv = .{
                .git_dir = ctx.repo.git_dir_path,
                .work_tree = ctx.repo.host_root_path,
                .index_file = "",
                .base_environ = env.environ_map,
            };
            var res = git.exportBranch(a, env.io, g_env, .{
                .onto = eff_onto,
                .branch = args.branch,
                .message = args.message,
                .overwrite_ref = args.overwrite_ref,
                .allow_branch_namespace = args.allow_branch_namespace,
                .source_commit_sha = sr.sha,
            }, 1, pub_base, resolved_base_sha) catch |err| {
                return emitExportError(env, t_cmd, err);
            };
            defer res.deinit(a);
            store.finishOp(&ctx.db, op_id, .committed, null, nowMs(env.io)) catch {};
            op_done = true;
            core.rv.hit(.export_snapshot);

            effects.addRefWritten(a, .{
                .ref = ownStr(a, &owned_strs, res.branch_ref) catch "",
                .old_sha = if (res.previous_sha) |ps| (ownStr(a, &owned_strs, &ps) catch null) else null,
                .new_sha = ownStr(a, &owned_strs, &res.commit_sha) catch "",
            }) catch {};
            effects.addFacet(a, .git_refs) catch {};

            if (env.json) {
                return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id, false, .{
                    .source_kind = "snapshot",
                    .node_id = sr.source_node_id,
                    .source_commit_sha = sr.sha[0..],
                    .branch_ref = res.branch_ref,
                    .onto = eff_onto.asString(),
                    .commit_sha = res.commit_sha[0..],
                    .tree_sha = res.tree_sha[0..],
                    .parent_sha = res.parent_sha[0..],
                    .flattened_fork = res.flattened_fork,
                    .includes_host_dirty = snap_is_dirty and eff_onto == .head,
                    .overwrote_ref = res.previous_sha != null,
                }, effects.build(), &.{});
            }
            env.stdout.print("exported snapshot {s} -> {s} ({s})\n", .{ sr.sha[0..12], res.branch_ref, res.commit_sha[0..] }) catch return .general_error;
            return .ok;
        },
        .tree => |tref| {
            var resolved = switch (resolveParsedTreeOrErr(a, env, &ctx, t_cmd, tref, false)) {
                .ok => |r| r,
                .exit_code => |code| return code,
            };
            defer resolved.deinit(a);
            if (resolved == .host) {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_NAME", "cannot export live host tree directly; use a workspace or host@<rev>", false, "pass a workspace name (`metafs export <ws> ...`) or snapshot (`metafs export host@HEAD ...`)");
            }
            var ws = resolved.workspace;
            var nlock_opt: ?store.NodeLock = null;
            defer if (nlock_opt) |*l| l.release();
            if (!env.dry_run) {
                nlock_opt = store.NodeLock.acquire(env.io, ctx.locks_dir, ws.node_id) catch {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire node lock", true, "retry");
                };
                const reloaded = (store.getWorkspaceById(a, &ctx.db, ws.node_id) catch return .general_error) orelse {
                    return emitDeletedHintOrNotFound(a, env, &ctx, t_cmd, "TARGET_NOT_FOUND", ws.name, false);
                };
                ws.deinit(a);
                ws = reloaded;
                hydrateWs(a, ctx.repo_store, &ws);
                resolved = .{ .workspace = ws };
            }
            if (ws.state != .ready) {
                return cmd_ctx.emitWorkspaceNotReadyError(a, env, t_cmd, env.dry_run, "workspace", ws.name, ws.state);
            }

            const is_private_origin = (ws.origin_kind == .snapshot or ws.origin_kind == .pin) and
                (ws.public_base_sha == null or !std.mem.eql(u8, ws.public_base_sha.?, ws.base_commit_sha));
            if (is_private_origin and ws.public_base_sha == null) {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "MISSING_BASE", "workspace derived from a private snapshot has no known public_base_sha", false, "export cannot use a private MetaFS commit as parent");
            }
            const is_forked = ws.origin_kind == .workspace or is_private_origin;
            if (ws.host_dirty_state != .clean and args.onto == null) {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "DIRTY_HOST_ONTO_REQUIRED", "workspace was created from a dirty host; pass --onto head or --onto base explicitly", false, "pass `--onto head` to export full snapshot onto host HEAD, or `--onto base` to export only workspace delta");
            }
            if (is_forked and args.onto == .base) {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "FORK_ONTO_BASE_FORBIDDEN", "forked workspaces must flatten onto public_base_sha; --onto base is forbidden", false, "pass --onto head");
            }

            const eff_onto: core.ExportOnto = args.onto orelse .head;
            const includes_host_dirty = ws.host_dirty_state != .clean and (is_forked or eff_onto == .head);
            const public_base_sha: [40]u8 = if (ws.public_base_sha) |s|
                (git.parseShaHex(s) orelse return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "invalid public_base_sha", false, ""))
            else
                git.zero_sha;
            const base_commit_sha: [40]u8 = git.parseShaHex(ws.base_commit_sha) orelse {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "MISSING_BASE", "workspace lacks valid base_commit_sha", false, "");
            };

            if (env.dry_run) {
                effects.addRefWritten(a, .{
                    .ref = ownStr(a, &owned_strs, norm_branch_ref) catch "",
                    .old_sha = if (existing_branch_sha) |ebs| (ownStr(a, &owned_strs, &ebs) catch null) else null,
                    .new_sha = ownStr(a, &owned_strs, ws.cursor_commit_sha) catch "",
                }) catch {};
                effects.addWorkspaceMutated(a, .{
                    .node_id = ownStr(a, &owned_strs, ws.node_id) catch "",
                    .name = ownStr(a, &owned_strs, ws.name) catch "",
                    .action = .exported,
                }) catch {};
                effects.addFacet(a, .git_refs) catch {};
                if (env.json) {
                    return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                        .source_kind = "workspace",
                        .node_id = ws.node_id,
                        .source_commit_sha = ws.cursor_commit_sha,
                        .branch_ref = norm_branch_ref,
                        .onto = eff_onto.asString(),
                        .commit_sha = @as(?[]const u8, null),
                        .tree_sha = @as(?[]const u8, null),
                        .parent_sha = @as(?[]const u8, null),
                        .flattened_fork = is_forked,
                        .includes_host_dirty = includes_host_dirty,
                        .overwrote_ref = existing_branch_sha != null and args.overwrite_ref,
                    }, effects.build(), &.{});
                }
                env.stdout.print("dry-run export {s} -> {s} (onto={s}, flattened_fork={})\n", .{ ws.name, norm_branch_ref, eff_onto.asString(), is_forked }) catch return .general_error;
                return .ok;
            }

            if (store.hasRecoverableOpForNode(&ctx.db, ws.node_id) catch return .general_error) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "workspace has a pending or needs_doctor op", true, "run `metafs sys doctor --repair`");
            }
            const op_id = store.generateId(a, "op", env.io) catch return .general_error;
            defer a.free(op_id);
            const payload = serializeExportBranch(a, .{
                .git_ref = norm_branch_ref,
                .expected_old_sha = ws.last_export_sha orelse &git.zero_sha,
                .message = args.message,
            }) catch |err| switch (err) {
                error.InvariantViolation => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INTERNAL_INVARIANT_VIOLATION", "export branch payload violated runtime invariant", false, ""),
                else => return .general_error,
            };
            defer a.free(payload);
            store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, ws.node_id, .@"export", .export_branch, payload, currentPid(), nowMs(env.io)) catch |err| switch (err) {
                error.PendingOpExists => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "another op is pending on this workspace", true, "retry"),
                else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to record export op", true, "retry"),
            };
            var op_done = false;
            var ref_published = false;
            defer if (!op_done) {
                store.finishOp(&ctx.db, op_id, if (ref_published) .needs_doctor else .aborted, if (ref_published) "export ref published but DB finalize failed" else "export failed", nowMs(env.io)) catch {};
            };

            var eph = loadNodeEphemeralExcludes(a, &ctx.db, ws.node_id) catch return .general_error;
            defer eph.deinit(a);
            const g_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, eph.patterns);
            var res = git.exportBranch(a, env.io, g_env, .{
                .onto = eff_onto,
                .branch = args.branch,
                .message = args.message,
                .overwrite_ref = args.overwrite_ref,
                .allow_branch_namespace = args.allow_branch_namespace,
                .expected_last_export_sha = ws.last_export_sha,
            }, if (is_forked) 2 else 1, public_base_sha, base_commit_sha) catch |err| {
                return emitExportError(env, t_cmd, err);
            };
            defer res.deinit(a);
            ref_published = true;

            const now = nowMs(env.io);
            store.updateWorkspaceExport(&ctx.db, ws.node_id, res.branch_ref, &res.commit_sha, &res.tree_sha, now) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to update export metadata", false, "");
            };
            store.finishOp(&ctx.db, op_id, .committed, null, now) catch {};
            op_done = true;
            cmd_step_log.recordLifecycleStepBestEffort(a, env.io, &ctx.db, ctx.repo.repo_id, ws.node_id, .@"export", .{
                .before_digest = &res.tree_sha,
                .after_digest = &res.tree_sha,
                .snapshot_sha = &res.commit_sha,
            });
            core.rv.hit(.export_workspace);

            effects.addRefWritten(a, .{
                .ref = ownStr(a, &owned_strs, res.branch_ref) catch "",
                .old_sha = if (res.previous_sha) |ps| (ownStr(a, &owned_strs, &ps) catch null) else null,
                .new_sha = ownStr(a, &owned_strs, &res.commit_sha) catch "",
            }) catch {};
            effects.addWorkspaceMutated(a, .{
                .node_id = ownStr(a, &owned_strs, ws.node_id) catch "",
                .name = ownStr(a, &owned_strs, ws.name) catch "",
                .action = .exported,
            }) catch {};
            effects.addFacet(a, .git_refs) catch {};

            if (env.json) {
                return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id, false, .{
                    .source_kind = "workspace",
                    .node_id = ws.node_id,
                    .source_commit_sha = ws.cursor_commit_sha,
                    .branch_ref = res.branch_ref,
                    .onto = eff_onto.asString(),
                    .commit_sha = res.commit_sha[0..],
                    .tree_sha = res.tree_sha[0..],
                    .parent_sha = res.parent_sha[0..],
                    .flattened_fork = res.flattened_fork,
                    .includes_host_dirty = includes_host_dirty,
                    .overwrote_ref = res.previous_sha != null,
                }, effects.build(), &.{});
            }
            env.stdout.print("exported {s} -> {s} ({s}) [flattened_fork={}, includes_host_dirty={}]\n", .{
                ws.name, res.branch_ref, res.commit_sha[0..], res.flattened_fork, includes_host_dirty,
            }) catch return .general_error;
            return .ok;
        },
    }
}

fn emitExportError(env: ExecEnv, t_cmd: []const u8, err: anyerror) core.ExitCode {
    return switch (err) {
        error.ForkOntoBaseForbidden => json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "FORK_ONTO_BASE_FORBIDDEN", "forked workspaces must flatten onto public_base_sha", false, "pass --onto head"),
        error.InvalidExportNamespace => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "INVALID_EXPORT_NAMESPACE", "export branch must be under refs/heads/metafs/*", false, "use metafs/<task> or pass --allow-branch-namespace"),
        error.SymbolicRefForbidden => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "SYMBOLIC_REF_FORBIDDEN", "target ref is a symbolic ref and cannot be overwritten", false, "choose a regular branch name"),
        error.CannotOverwriteCheckedOutBranch => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "CHECKED_OUT_BRANCH_CONFLICT", "target branch is checked out in a linked git worktree", false, "choose a different branch name"),
        error.CannotOverwriteHostHead => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "CANNOT_OVERWRITE_HOST_HEAD", "cannot export onto the host repository's checked-out branch", false, "choose a different branch name"),
        error.RefNotFastForward => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "REF_NOT_FAST_FORWARD", "target branch already exists with divergent history", false, "choose a new branch name or pass --overwrite-ref"),
        error.CasMismatch => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "REF_CAS_CONFLICT", "target branch moved concurrently during export", true, "retry or pass --overwrite-ref"),
        error.InvalidRef => json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_REF", "invalid branch ref name", false, ""),
        error.NoHostHead => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "NO_HOST_HEAD", "repository has no HEAD commit", false, "create an initial commit first"),
        else => json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to export branch", false, ""),
    };
}

// ---------------------------------------------------------------------------
// Command: rm (O(1) single-lock deletion -> absent + deleted_workspaces audit)
// ---------------------------------------------------------------------------

pub fn cmdRm(env: ExecEnv, args: args_mod.RmArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "rm";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var ws = switch (resolveWorkspaceTargetOrErr(a, env, &ctx, t_cmd, args.ws)) {
        .ok => |w| w,
        .exit_code => |code| return code,
    };
    defer ws.deinit(a);

    var nlock_opt: ?store.NodeLock = null;
    defer if (nlock_opt) |*l| l.release();
    if (!env.dry_run) {
        nlock_opt = store.NodeLock.acquire(env.io, ctx.locks_dir, ws.node_id) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "LOCK_FAILED", "failed to lock workspace", true, "retry");
        };
        const reloaded = (store.getWorkspaceById(a, &ctx.db, ws.node_id) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to reload workspace", false, "");
        }) orelse {
            return emitDeletedHintOrNotFound(a, env, &ctx, t_cmd, "TARGET_NOT_FOUND", ws.name, false);
        };
        ws.deinit(a);
        ws = reloaded;
        hydrateWs(a, ctx.repo_store, &ws);
    }

    const ws_token: []const u8 = ws.host_alloc_token orelse ws.node_id;

    if (env.dry_run) {
        if (hasActiveBuildLeasesComposite(a, env.io, &ctx, ws_token, false) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to check active build slot leases", false, "");
        }) {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before removing");
        }
    }

    var discarded_unexported = false;
    if (ws.state == .ready or ws.state == .corrupted) {
        const export_fresh = computeWorkspaceExportFresh(a, env.io, &ctx, &ws, env.environ_map, !env.dry_run) catch |err| blk: {
            if (isDbQueryError(err)) {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to query metadata while checking unexported changes", false, "");
            }
            if (args.discard_unexported) break :blk false;
            return emitExportFreshProbeError(env, t_cmd, err);
        };
        if (!export_fresh) {
            if (!args.discard_unexported) {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "UNEXPORTED_CHANGES", "workspace has unexported changes", false, "export with `metafs export` or pass --discard-unexported");
            }
            discarded_unexported = true;
        }
    }

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer freeOwnedStrs(a, &owned_strs);

    const ref_prefix = std.fmt.allocPrint(a, "refs/metafs/nodes/{s}/", .{ws.node_id}) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "out of memory", false, "");
    };
    defer a.free(ref_prefix);

    if (env.dry_run) {
        const refs_opt: ?[]git.RefEntry = git.listMetafsRefs(a, env.io, ctx.repo.git_dir_path, ref_prefix, env.environ_map) catch null;
        defer if (refs_opt) |rs| git.freeRefEntries(a, rs);
        const refs: []const git.RefEntry = refs_opt orelse &.{};
        for (refs) |r| {
            effects.addRefDeleted(a, .{
                .ref = ownStr(a, &owned_strs, r.name) catch "",
                .old_sha = ownStr(a, &owned_strs, &r.sha) catch "",
            }) catch {};
        }
        effects.addWorkspaceMutated(a, .{
            .node_id = ownStr(a, &owned_strs, ws.node_id) catch "",
            .name = ownStr(a, &owned_strs, ws.name) catch "",
            .action = .deleted,
        }) catch {};
        effects.addFacet(a, .versioned) catch {};
        effects.addFacet(a, .runtime) catch {};
        effects.addFacet(a, .git_refs) catch {};
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                .node_id = ws.node_id,
                .name = ws.name,
                .state = "absent",
                .discarded_unexported = discarded_unexported,
                .slot_released = ws.slot,
                .refs_deleted_count = refs.len,
                .deleted_at_ms = @as(?i64, null),
            }, effects.build(), &.{});
        }
        env.stdout.print("dry-run rm {s} ({s}) [refs_deleted={d}]\n", .{ ws.name, ws.node_id, refs.len }) catch return .general_error;
        return .ok;
    }

    const start_state = ws.state;
    const op_id = store.generateId(a, "op", env.io) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "failed to generate op id", false, "");
    };
    defer a.free(op_id);
    const rm_payload = serializeRmDeleting(a, .{ .discard_unexported = discarded_unexported, .host_alloc_token = ws.host_alloc_token }) catch |err| switch (err) {
        error.InvariantViolation => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "INTERNAL_INVARIANT_VIOLATION", "rm op payload violated runtime invariant", false, ""),
        else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "failed to serialize rm op payload", false, ""),
    };
    defer a.free(rm_payload);

    // Pre-check zero live build leases across primary + peer ledgers (never dual-tx!).
    if (hasActiveBuildLeasesComposite(a, env.io, &ctx, ws_token, true) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to check active build slot leases", false, "");
    }) {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before removing");
    }

    // Step 1 (`state.db` tx): mark deleting + record pending rm op with opaque host_alloc_token.
    {
        const now = nowMs(env.io);
        ctx.db.beginImmediate() catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_TX_FAILED", "failed to begin rm transaction", true, "retry");
        };
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        if (store.hasRecoverableOpForNode(&ctx.db, ws.node_id) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to check recoverable ops", false, "");
        }) {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "NODE_BUSY", "workspace has a pending or needs_doctor operation", true, "run `metafs sys doctor --repair` first");
        }
        store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, ws.node_id, .rm, .deleting, rm_payload, currentPid(), now) catch |err| switch (err) {
            error.PendingOpExists => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "NODE_BUSY", "another op is pending on this workspace", true, "retry"),
            else => return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "JOURNAL_FAILED", "failed to record rm op", true, "retry"),
        };
        if (start_state != .deleting) {
            store.transitionWorkspaceState(&ctx.db, ws.node_id, start_state, .deleting, now) catch {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "INVALID_STATE", "workspace state does not permit deletion", false, "run `metafs sys doctor --repair`");
            };
        }
        ctx.db.commit() catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_COMMIT_FAILED", "failed to commit rm reservation", true, "retry");
        };
        committed = true;
        if (start_state == .ready) {
            store.ledger_trace.emitRepoPlaneEvent(a, .RmStep1_Begin, ctx.repo.repo_id, ws.node_id, ws.host_alloc_token, &ctx.db, ctx.resDb());
        }
    }
    if (comptime builtin.is_test) {
        if (commands.test_failpoint == .rm_after_deleting_committed) {
            commands.test_failpoint = .none;
            return .general_error;
        }
    }

    // Step 2a: check distinct peer ledger before acquiring host locks (zero lock/tx nesting!).
    if (ctx.hasDistinctLocalPeer() or ctx.peerLeaseDb() != null) {
        const peer_busy = commands.hasActivePeerBuildLeases(a, env.io, &ctx, ws_token, true) catch |err| switch (err) {
            error.OpenFailed, error.PragmaInitFailed, error.ExecFailed, error.PrepareFailed, error.BindFailed, error.StepFailed, error.Busy => {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to check local peer lease ledger", true, "run `metafs sys doctor --repair`");
            },
            else => {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire local build_slots lock", true, "run `metafs sys doctor --repair`");
            },
        };
        if (peer_busy) {
            store.transitionWorkspaceState(&ctx.db, ws.node_id, .deleting, .corrupted, nowMs(env.io)) catch {};
            store.finishOp(&ctx.db, op_id, .needs_doctor, "live build lease detected during rm step 2 (peer ledger)", nowMs(env.io)) catch {};
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for builds and run `metafs sys doctor --repair`");
        }
    }

    // Step 2 (`resources.db` tx under HostResourceLock): re-verify zero live leases & release host allocations.
    {
        var hlock = store.HostResourceLock.acquire(env.io, ctx.res_locks_dir) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire host resource lock", true, "run `metafs sys doctor --repair`");
        };
        defer hlock.release();
        var slock = store.BuildSlotsLock.acquire(env.io, ctx.res_locks_dir) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire build_slots lock", true, "run `metafs sys doctor --repair`");
        };
        defer slock.release();
        const rdb = ctx.resDb();
        rdb.beginImmediate() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin host release tx", true, "run `metafs sys doctor --repair`");
        };
        var r_committed = false;
        defer if (!r_committed) rdb.rollback();
        _ = store.reclaimDeadBuildSlots(a, rdb) catch {};
        _ = store.reclaimDeadResourceLocks(a, rdb) catch {};
        if ((store.hasActiveBuildLeases(rdb, ws_token) catch false) or (store.hasActiveResourceLocks(rdb, ws_token) catch false)) {
            store.transitionWorkspaceState(&ctx.db, ws.node_id, .deleting, .corrupted, nowMs(env.io)) catch {};
            store.finishOp(&ctx.db, op_id, .needs_doctor, "live build lease or resource lock detected during rm step 2", nowMs(env.io)) catch {};
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_LEASE", "workspace has active build slot leases or resource locks", true, "wait for builds and run `metafs sys doctor --repair`");
        }
        if (ws.host_alloc_token) |tok| {
            _ = store.releaseAllHostAllocations(rdb, tok) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to release host allocations", true, "run `metafs sys doctor --repair`");
            };
        }
        rdb.commit() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit host release", true, "run `metafs sys doctor --repair`");
        };
        r_committed = true;
        if (start_state == .ready) {
            store.ledger_trace.emitRepoPlaneEvent(a, .RmStep2_ReleaseHost, ctx.repo.repo_id, ws.node_id, ws.host_alloc_token, &ctx.db, rdb);
        }
    }

    // Remove directories (`work/`, `ephemeral/<id>/`, `runtime/<id>/`, `index`, `ro-gitdir/`, `nodes/<id>/`).
    removeWorkspaceDirs(a, env.io, &ctx, ws.node_id, &effects, &owned_strs) catch {
        store.transitionWorkspaceState(&ctx.db, ws.node_id, .deleting, .corrupted, nowMs(env.io)) catch {};
        store.finishOp(&ctx.db, op_id, .needs_doctor, "failed to remove workspace directories", nowMs(env.io)) catch {};
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REMOVE_FAILED", "failed to safely delete workspace directories", true, "run `metafs sys doctor --repair`");
    };

    // Atomically delete ALL private refs (`base`, `head`, `branch/*`, `cursor`, `cursor-next`).
    const deleted_refs = git.deleteNodeRefsAtomic(a, env.io, ctx.repo.git_dir_path, ws.node_id, env.environ_map) catch {
        store.transitionWorkspaceState(&ctx.db, ws.node_id, .deleting, .corrupted, nowMs(env.io)) catch {};
        store.finishOp(&ctx.db, op_id, .needs_doctor, "failed to atomically delete node git refs", nowMs(env.io)) catch {};
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to delete workspace refs", true, "run `metafs sys doctor --repair`");
    };
    defer git.freeRefEntries(a, deleted_refs);

    for (deleted_refs) |r| {
        effects.addRefDeleted(a, .{
            .ref = ownStr(a, &owned_strs, r.name) catch "",
            .old_sha = ownStr(a, &owned_strs, &r.sha) catch "",
        }) catch {};
    }

    const deleted_at = nowMs(env.io);
    {
        ctx.db.beginImmediate() catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_TX_FAILED", "failed to begin deletion completion transaction", true, "run `metafs sys doctor --repair`");
        };
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        store.completeWorkspaceDeletion(&ctx.db, .{
            .node_id = ws.node_id,
            .repo_id = ctx.repo.repo_id,
            .name = ws.name,
            .origin_commit_sha = ws.origin_commit_sha,
            .origin_kind = ws.origin_kind,
            .origin_source_node_id = ws.origin_source_node_id,
            .origin_source_name = ws.origin_source_name,
            .base_commit_sha = ws.base_commit_sha,
            .last_cursor_commit_sha = if (ws.cursor_commit_sha.len > 0) ws.cursor_commit_sha else null,
            .last_export_ref = ws.last_export_ref,
            .last_export_sha = ws.last_export_sha,
            .born_dirty = ws.born_dirty,
            .discarded_unexported = discarded_unexported,
            .slot_released = ws.slot,
            .created_at_ms = ws.created_at_ms,
            .deleted_at_ms = deleted_at,
            .deleted_by_op_id = op_id,
        }) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to complete workspace deletion", false, "");
        };
        _ = store.releaseProjectAllocationsForNode(&ctx.db, ws.node_id) catch {};
        store.finishOp(&ctx.db, op_id, .committed, null, deleted_at) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "JOURNAL_FAILED", "failed to finalize rm op", false, "run `metafs sys doctor --repair`");
        };
        ctx.db.commit() catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_COMMIT_FAILED", "failed to commit deletion completion", true, "run `metafs sys doctor --repair`");
        };
        committed = true;
        if (start_state == .ready) {
            store.ledger_trace.emitRepoPlaneEvent(a, .RmStep3_Commit, ctx.repo.repo_id, ws.node_id, ws.host_alloc_token, &ctx.db, ctx.resDb());
        }
    }
    core.rv.hit(.rm_complete_o1);

    effects.addWorkspaceMutated(a, .{
        .node_id = ownStr(a, &owned_strs, ws.node_id) catch "",
        .name = ownStr(a, &owned_strs, ws.name) catch "",
        .action = .deleted,
    }) catch {};
    effects.addFacet(a, .versioned) catch {};
    effects.addFacet(a, .runtime) catch {};
    effects.addFacet(a, .git_refs) catch {};

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id, false, .{
            .node_id = ws.node_id,
            .name = ws.name,
            .state = "absent",
            .discarded_unexported = discarded_unexported,
            .slot_released = ws.slot,
            .refs_deleted_count = deleted_refs.len,
            .deleted_at_ms = deleted_at,
        }, effects.build(), &.{});
    }
    env.stdout.print("removed {s} ({s}) [refs_deleted={d}]\n", .{ ws.name, ws.node_id, deleted_refs.len }) catch return .general_error;
    return .ok;
}

// ---------------------------------------------------------------------------
// Commands: pin / unpin (0 NodeLocks, 0 op_journal writes, op_id: null)
// ---------------------------------------------------------------------------

pub fn cmdPin(env: ExecEnv, args: args_mod.PinArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "pin";

    core.validatePinName(args.name) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_NAME", "invalid pin name", false, "use valid git ref suffix without @, :, .., or .lock");
    };

    var ctx = switch (openRepoContextWithMode(env, t_cmd, .local_only)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var sr = switch (resolveSnapshotTargetOrErr(a, env, &ctx, t_cmd, args.snapshot)) {
        .ok => |s| s,
        .exit_code => |code| return code,
    };
    defer sr.deinit(a);

    const pin_ref = git.formatUserPinRef(a, args.name) catch return .general_error;
    defer a.free(pin_ref);

    const existing_opt = git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, pin_ref, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to inspect existing pin ref", false, "");
    };
    if (existing_opt != null and !args.overwrite_ref) {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "REF_CAS_CONFLICT", "pin already exists; pass --overwrite-ref to move it", false, "pass --overwrite-ref or choose another pin name");
    }

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    const old_s: ?[]const u8 = if (existing_opt) |*e| e[0..] else null;
    effects.addRefWritten(a, .{ .ref = pin_ref, .old_sha = old_s, .new_sha = &sr.sha }) catch {};
    effects.addFacet(a, .git_refs) catch {};

    if (!env.dry_run) {
        git.pinRefCas(a, env.io, ctx.repo.git_dir_path, args.name, sr.sha, existing_opt orelse git.zero_sha, env.environ_map) catch |err| switch (err) {
            error.CasMismatch => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "REF_CAS_CONFLICT", "pin ref changed concurrently", true, "retry"),
            error.InvalidRef => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_REF", "invalid pin ref name", false, ""),
            error.SnapshotNotFound => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SNAPSHOT_NOT_FOUND", "target commit not found", false, ""),
            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to write pin ref", false, ""),
        };
        core.rv.hit(.pin_create_or_overwrite);
    }

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, null, env.dry_run, .{
            .pin_name = args.name,
            .pin_ref = pin_ref,
            .target_commit_sha = sr.sha[0..],
            .old_commit_sha = old_s,
            .overwrote_ref = existing_opt != null,
        }, effects.build(), &.{});
    }
    env.stdout.print("{s}pin {s} -> {s}\n", .{ if (env.dry_run) "dry-run " else "", pin_ref, sr.sha[0..] }) catch return .general_error;
    return .ok;
}

pub fn cmdUnpin(env: ExecEnv, args: args_mod.UnpinArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "unpin";

    core.validatePinName(args.name) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_NAME", "invalid pin name", false, "");
    };

    var ctx = switch (openRepoContextWithMode(env, t_cmd, .local_only)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const pin_ref = git.formatUserPinRef(a, args.name) catch return .general_error;
    defer a.free(pin_ref);

    const existing = (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, pin_ref, env.environ_map) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to read pin ref", false, "");
    }) orelse {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "PIN_NOT_FOUND", "pin ref does not exist", false, "run `metafs refs --pins`");
    };

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    effects.addRefDeleted(a, .{ .ref = pin_ref, .old_sha = &existing }) catch {};
    effects.addFacet(a, .git_refs) catch {};

    if (!env.dry_run) {
        git.unpinRefCas(a, env.io, ctx.repo.git_dir_path, args.name, existing, env.environ_map) catch |err| switch (err) {
            error.CasMismatch => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "REF_CAS_CONFLICT", "pin ref changed concurrently", true, "retry"),
            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to delete pin ref", false, ""),
        };
        core.rv.hit(.unpin_delete);
    }

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, null, env.dry_run, .{
            .pin_name = args.name,
            .pin_ref = pin_ref,
            .deleted_commit_sha = existing[0..],
        }, effects.build(), &.{});
    }
    env.stdout.print("{s}unpin {s} ({s})\n", .{ if (env.dry_run) "dry-run " else "", pin_ref, existing[0..] }) catch return .general_error;
    return .ok;
}

pub fn treeMatchesBaseOrExport(
    tree_sha: [40]u8,
    base_tree_opt: ?[40]u8,
    export_tree_opt: ?[40]u8,
) bool {
    if (base_tree_opt) |bt| {
        if (std.mem.eql(u8, &tree_sha, &bt)) return true;
    }
    if (export_tree_opt) |et| {
        if (std.mem.eql(u8, &tree_sha, &et)) return true;
    }
    return false;
}

pub fn isDbQueryError(err: anyerror) bool {
    return switch (err) {
        error.OpenFailed,
        error.PragmaInitFailed,
        error.ExecFailed,
        error.PrepareFailed,
        error.BindFailed,
        error.StepFailed,
        error.Busy,
        error.ConstraintViolation,
        error.StateConflict,
        error.NotFound,
        error.InvalidEnum,
        error.InvalidStateTransition,
        error.InvalidInput,
        => true,
        else => false,
    };
}

pub fn emitExportFreshProbeError(env: ExecEnv, t_cmd: []const u8, err: anyerror) core.ExitCode {
    if (isDbQueryError(err)) {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to query workspace metadata while checking unexported changes", false, "");
    }
    if (err == error.OutOfMemory) {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "out of memory while checking unexported changes", false, "");
    }
    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to verify whether workspace has unexported changes", false, "inspect workspace git state or pass --discard-unexported");
}

pub fn computeWorkspaceExportFresh(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *RepoCtx,
    ws: *const store.WorkspaceRecord,
    env_map: *const std.process.Environ.Map,
    allow_object_writes: bool,
) !bool {
    if (ws.state != .ready and ws.state != .corrupted) return false;

    const base_tree_opt: ?[40]u8 = if (ws.base_commit_sha.len > 0) blk: {
        const bsha = git.parseShaHex(ws.base_commit_sha) orelse return error.InvalidSha;
        break :blk try git.resolveTreeSha(allocator, io, ctx.repo.git_dir_path, bsha, env_map);
    } else null;

    const export_tree_opt: ?[40]u8 = if (ws.last_export_tree_sha) |et|
        (git.parseShaHex(et) orelse return error.InvalidSha)
    else
        null;

    // 1. Check live worktree for ready nodes using 100% read-only `isWorkTreeCleanAgainst`
    //    first (zero temp index copies, zero `git add`/`write-tree` `.git/objects` mutations!).
    if (ws.state == .ready and ws.index_path.len > 0 and ws.base_commit_sha.len > 0) {
        var eph = try loadNodeEphemeralExcludes(allocator, &ctx.db, ws.node_id);
        defer eph.deinit(allocator);
        const g_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env_map, eph.patterns);

        var live_matches = false;
        var checked_exclusively = false;
        if (ws.cursor_commit_sha.len > 0) {
            if (git.parseShaHex(ws.cursor_commit_sha)) |csha| {
                if (try git.isWorkTreeCleanAgainst(allocator, io, g_env, &csha)) {
                    const cur_tree = try git.resolveTreeSha(allocator, io, ctx.repo.git_dir_path, csha, env_map);
                    live_matches = treeMatchesBaseOrExport(cur_tree, base_tree_opt, export_tree_opt);
                    checked_exclusively = true;
                }
            }
        }
        if (!checked_exclusively) {
            if (try git.isWorkTreeCleanAgainst(allocator, io, g_env, ws.base_commit_sha)) {
                live_matches = true;
                checked_exclusively = true;
            } else {
                if (ws.last_export_sha) |esha| {
                    if (git.isWorkTreeCleanAgainst(allocator, io, g_env, esha)) |clean_exp| {
                        live_matches = clean_exp;
                        checked_exclusively = true;
                    } else |_| {}
                }
                if (!checked_exclusively) {
                    if (export_tree_opt) |et| {
                        if (git.isWorkTreeCleanAgainst(allocator, io, g_env, &et)) |clean_et| {
                            live_matches = clean_et;
                            checked_exclusively = true;
                        } else |_| {}
                    } else {
                        live_matches = false;
                        checked_exclusively = true;
                    }
                }
            }
        }
        if (!checked_exclusively) {
            if (!allow_object_writes) {
                live_matches = false;
            } else {
                const cur_tree = try git.currentWorkTreeSha(allocator, io, g_env);
                live_matches = treeMatchesBaseOrExport(cur_tree, base_tree_opt, export_tree_opt);
            }
        }
        if (!live_matches) return false;
    }

    // 2. Check all head and branch/* private refs for both ready and corrupted nodes.
    const ref_prefix = try std.fmt.allocPrint(allocator, "refs/metafs/nodes/{s}/", .{ws.node_id});
    defer allocator.free(ref_prefix);
    const refs = try git.listMetafsRefs(allocator, io, ctx.repo.git_dir_path, ref_prefix, env_map);
    defer git.freeRefEntries(allocator, refs);
    for (refs) |r| {
        if (r.name.len <= ref_prefix.len) continue;
        const suffix = r.name[ref_prefix.len..];
        if (!std.mem.eql(u8, suffix, "head") and !std.mem.startsWith(u8, suffix, "branch/")) continue;
        const ref_tree = try git.resolveTreeSha(allocator, io, ctx.repo.git_dir_path, r.sha, env_map);
        if (!treeMatchesBaseOrExport(ref_tree, base_tree_opt, export_tree_opt)) return false;
    }

    return true;
}
