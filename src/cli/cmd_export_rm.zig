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
        if (!pmeta.has_metafs_node_trailer) return .{ .ok = cur };
        if (pmeta.node_id != null and start_meta.node_id != null and !std.mem.eql(u8, pmeta.node_id.?, start_meta.node_id.?)) {
            return .fork_forbidden;
        }
        if (pmeta.kind != null and std.mem.eql(u8, pmeta.kind.?, "base")) return .{ .ok = cur };
        cur_opt = if (pmeta.parent_shas.len > 0) pmeta.parent_shas[0] else null;
    }
    return .missing;
}

fn findOriginExportSha(
    a: std.mem.Allocator,
    db: *store.Db,
    repo_id: []const u8,
    origin_node_id_opt: ?[]const u8,
) ?[40]u8 {
    const orig_nid = origin_node_id_opt orelse return null;
    if (store.getWorkspaceById(a, db, orig_nid) catch null) |orig_val| {
        var orig = orig_val;
        defer orig.deinit(a);
        if (orig.last_export_sha) |esha| return git.parseShaHex(esha);
        return null;
    }
    if (store.listDeletedWorkspaces(a, db, repo_id) catch null) |del_list| {
        defer store.freeRecords(store.DeletedWorkspaceRecord, a, del_list);
        for (del_list) |dw| {
            if (std.mem.eql(u8, dw.node_id, orig_nid)) {
                if (dw.last_export_sha) |esha| return git.parseShaHex(esha);
                break;
            }
        }
    }
    return null;
}

fn isCommitAncestor(
    a: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    anc_sha: [40]u8,
    desc_sha: [40]u8,
    env_map: *const std.process.Environ.Map,
) bool {
    if (git.isZeroSha(anc_sha) or git.isZeroSha(desc_sha)) return false;
    if (std.mem.eql(u8, &anc_sha, &desc_sha)) return true;
    var mb = git.runBareGit(a, io, git_dir, &.{ "merge-base", "--is-ancestor", &anc_sha, &desc_sha }, true, env_map) catch return false;
    defer mb.deinit(a);
    return mb.exit_code == 0;
}

fn isWorkspaceForked(ws: *const store.WorkspaceRecord) bool {
    const is_private_origin = (ws.origin_kind == .snapshot or ws.origin_kind == .pin) and
        (ws.public_base_sha == null or !std.mem.eql(u8, ws.public_base_sha.?, ws.base_commit_sha));
    return ws.origin_kind == .workspace or is_private_origin;
}

fn emitExportMergeConflictError(
    a: std.mem.Allocator,
    env: ExecEnv,
    t_cmd: []const u8,
    target: []const u8,
    branch: []const u8,
    detail: []const u8,
    is_forked: bool,
    dirty_requires_onto: bool,
) core.ExitCode {
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(a);
    var lines = std.mem.splitScalar(u8, detail, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "CONFLICT ")) continue;
        const cand: ?[]const u8 = if (std.mem.indexOf(u8, line, "Merge conflict in ")) |idx|
            std.mem.trim(u8, line[idx + "Merge conflict in ".len ..], " \t\r")
        else if (std.mem.indexOf(u8, line, "): ")) |idx| blk: {
            const after = line[idx + 3 ..];
            if (std.mem.indexOf(u8, after, " deleted in ")) |d_idx| break :blk std.mem.trim(u8, after[0..d_idx], " \t\r");
            break :blk std.mem.trim(u8, after, " \t\r");
        } else null;
        if (cand) |p| {
            if (p.len == 0) continue;
            var dup = false;
            for (paths.items) |existing| {
                if (std.mem.eql(u8, existing, p)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) paths.append(a, p) catch {};
        }
    }

    var msg_aw: Io.Writer.Allocating = .init(a);
    defer msg_aw.deinit();
    if (paths.items.len > 0) {
        msg_aw.writer.writeAll("3-way merge onto live HEAD conflicted in: ") catch {};
        for (paths.items, 0..) |p, idx| {
            if (idx > 0) msg_aw.writer.writeAll(", ") catch {};
            msg_aw.writer.writeAll(p) catch {};
        }
    } else {
        msg_aw.writer.print("3-way merge onto live HEAD conflicted: {s}", .{detail}) catch {};
    }
    const msg_owned = msg_aw.toOwnedSlice() catch null;
    defer if (msg_owned) |m| a.free(m);

    const hint_owned = if (dirty_requires_onto)
        std.fmt.allocPrint(a, "run 'metafs export {s} --branch {s} --onto base -m ...' to export workspace delta without merging onto live HEAD, or resolve conflicting paths first", .{ target, branch }) catch null
    else if (!is_forked)
        std.fmt.allocPrint(a, "run 'metafs export {s} --branch {s} --onto base -m ...' (or omit '--onto head') to export onto birth base commit without merging onto live HEAD, or resolve conflicting paths first", .{ target, branch }) catch null
    else
        std.fmt.allocPrint(a, "run 'metafs export {s} --branch {s} -m ...' without '--onto head' to export onto birth public_base_sha, or resolve conflicting paths first", .{ target, branch }) catch null;
    defer if (hint_owned) |h| a.free(h);

    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "EXPORT_MERGE_CONFLICT", msg_owned orelse "3-way merge onto live HEAD conflicted", false, hint_owned orelse "pass `--onto base` or omit `--onto head` to export onto birth base commit");
}

fn maybeMergeOntoLiveHead(
    a: std.mem.Allocator,
    env: ExecEnv,
    git_dir: []const u8,
    t_cmd: []const u8,
    target_label: []const u8,
    branch: []const u8,
    explicit_onto: ?core.ExportOnto,
    has_known_pub: bool,
    is_forked: bool,
    includes_dirty_or_snap_dirty: bool,
    dirty_non_fork: bool,
    host_head: ?[40]u8,
    parent_preview_sha: [40]u8,
    origin_export_sha: ?[40]u8,
    raw_tree_sha: [40]u8,
    export_tree_sha: *[40]u8,
    export_pub_base: *[40]u8,
    export_base_sha: *[40]u8,
    export_depth: *u32,
) ?core.ExitCode {
    if (explicit_onto != .head or !has_known_pub or host_head == null or git.isZeroSha(host_head.?) or
        git.isZeroSha(export_pub_base.*) or std.mem.eql(u8, &parent_preview_sha, &host_head.?)) return null;

    var merge_base = export_pub_base.*;
    var merged_flattens_fork = is_forked;
    if (is_forked) {
        if (origin_export_sha) |oexp| {
            const bt = git.readCommitTreeSha(a, env.io, git_dir, export_base_sha.*, env.environ_map) catch null;
            const ot = git.readCommitTreeSha(a, env.io, git_dir, oexp, env.environ_map) catch null;
            if (bt != null and ot != null and std.mem.eql(u8, &bt.?, &ot.?) and
                isCommitAncestor(a, env.io, git_dir, oexp, host_head.?, env.environ_map))
            {
                merge_base = oexp;
                merged_flattens_fork = false;
            }
        }
    } else if (!includes_dirty_or_snap_dirty and !git.isZeroSha(export_base_sha.*)) {
        merge_base = export_base_sha.*;
    }
    var outcome = git.mergeTreeOntoParent(a, env.io, git_dir, merge_base, host_head.?, raw_tree_sha, env.environ_map) catch |err| {
        return emitExportError(env, t_cmd, err);
    };
    defer outcome.deinit(a);
    switch (outcome) {
        .clean => |merged_tree| {
            export_tree_sha.* = merged_tree;
            export_pub_base.* = host_head.?;
            export_base_sha.* = host_head.?;
            export_depth.* = if (merged_flattens_fork) 2 else 1;
            return null;
        },
        .conflict => |detail| return emitExportMergeConflictError(a, env, t_cmd, target_label, branch, detail, is_forked, dirty_non_fork),
    }
}

fn emitExportOutcome(
    a: std.mem.Allocator,
    env: ExecEnv,
    t_cmd: []const u8,
    op_id: ?[]const u8,
    dry_run: bool,
    source_kind: []const u8,
    node_id: ?[]const u8,
    ws_name_opt: ?[]const u8,
    source_commit_sha: []const u8,
    branch_ref: []const u8,
    old_ref_sha: ?[40]u8,
    effect_new_sha: []const u8,
    eff_onto: core.ExportOnto,
    res_opt: ?*const git.ExportResult,
    flattened_fork: bool,
    includes_host_dirty: bool,
    overwrote_ref: bool,
    effects: *core.EffectsBuilder,
    owned_strs: *std.ArrayList([]u8),
) core.ExitCode {
    effects.addRefWritten(a, .{
        .ref = ownStr(a, owned_strs, branch_ref) catch "",
        .old_sha = if (old_ref_sha) |ps| (ownStr(a, owned_strs, &ps) catch null) else null,
        .new_sha = ownStr(a, owned_strs, effect_new_sha) catch "",
    }) catch {};
    if (ws_name_opt) |wname| {
        effects.addWorkspaceMutated(a, .{ .node_id = ownStr(a, owned_strs, node_id.?) catch "", .name = ownStr(a, owned_strs, wname) catch "", .action = .exported }) catch {};
    }
    effects.addFacet(a, .git_refs) catch {};
    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id, dry_run, .{
            .source_kind = source_kind,
            .node_id = node_id,
            .source_commit_sha = source_commit_sha,
            .branch_ref = branch_ref,
            .onto = eff_onto.asString(),
            .commit_sha = if (res_opt) |r| @as(?[]const u8, r.commit_sha[0..]) else null,
            .tree_sha = if (res_opt) |r| @as(?[]const u8, r.tree_sha[0..]) else null,
            .parent_sha = if (res_opt) |r| @as(?[]const u8, r.parent_sha[0..]) else null,
            .flattened_fork = flattened_fork,
            .includes_host_dirty = includes_host_dirty,
            .overwrote_ref = overwrote_ref,
        }, effects.build(), &.{});
    }
    if (ws_name_opt) |wname| {
        if (dry_run) {
            env.stdout.print("dry-run export {s} -> {s} (onto={s}, flattened_fork={})\n", .{ wname, branch_ref, eff_onto.asString(), flattened_fork }) catch return .general_error;
        } else {
            env.stdout.print("exported {s} -> {s} ({s}) [flattened_fork={}, includes_host_dirty={}]\n", .{ wname, branch_ref, res_opt.?.commit_sha[0..], flattened_fork, includes_host_dirty }) catch return .general_error;
        }
    } else if (dry_run) {
        env.stdout.print("dry-run export snapshot {s} -> {s}\n", .{ source_commit_sha[0..12], branch_ref }) catch return .general_error;
    } else {
        env.stdout.print("exported snapshot {s} -> {s} ({s})\n", .{ source_commit_sha[0..12], branch_ref, res_opt.?.commit_sha[0..] }) catch return .general_error;
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: export (live `<ws>` OR immutable `<snapshot>`)
// ---------------------------------------------------------------------------

pub fn cmdExport(env: ExecEnv, args: args_mod.ExportArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "export";
    const t_start = nowMs(env.io);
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
            const base_cand_opt: ?[40]u8 = if (src_ws_opt) |*sw|
                git.parseShaHex(sw.base_commit_sha)
            else if (meta.origin_sha) |o|
                o
            else if (meta.host_dirty) switch (resolveDirtySnapshotBaseSha(a, env.io, ctx.repo.git_dir_path, sr.sha, &meta, env.environ_map)) {
                .ok => |sha| sha,
                .fork_forbidden => if (eff_onto == .base)
                    return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "FORK_ONTO_BASE_FORBIDDEN", "forked snapshots must flatten onto public_base_sha; --onto base is forbidden", false, "pass --onto head")
                else
                    null,
                .missing => null,
            } else meta.public_base_sha;

            var resolved_base_sha: [40]u8 = git.zero_sha;
            var pub_base: [40]u8 = host_head orelse git.zero_sha;
            var has_known_pub = false;

            if (eff_onto == .base) {
                if (src_ws_opt) |*sw| {
                    if (isWorkspaceForked(sw)) {
                        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "FORK_ONTO_BASE_FORBIDDEN", "forked snapshots must flatten onto public_base_sha; --onto base is forbidden", false, "pass --onto head");
                    }
                }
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
                    has_known_pub = true;
                }
                resolved_base_sha = base_cand_opt orelse pub_base;
            }

            const snap_is_forked = if (src_ws_opt) |*sw|
                isWorkspaceForked(sw)
            else
                has_known_pub and !git.isZeroSha(resolved_base_sha) and !std.mem.eql(u8, &pub_base, &resolved_base_sha) and !snap_is_dirty;
            const node_depth: u32 = if (snap_is_forked) 2 else 1;
            const origin_export_sha = findOriginExportSha(a, &ctx.db, ctx.repo.repo_id, if (src_ws_opt) |*sw| sw.origin_source_node_id else null);
            const parent_preview = git.resolveExportParent(a, env.io, ctx.repo.git_dir_path, .{
                .onto = eff_onto,
                .node_depth = node_depth,
                .public_base_sha = pub_base,
                .base_commit_sha = resolved_base_sha,
                .live_head_sha = host_head,
                .origin_export_sha = origin_export_sha,
            }, env.environ_map) catch |err| return emitExportError(env, t_cmd, err);

            if (env.dry_run) {
                return emitExportOutcome(a, env, t_cmd, null, true, "snapshot", sr.source_node_id, null, sr.sha[0..], norm_branch_ref, existing_branch_sha, &sr.sha, eff_onto, null, parent_preview.flattened_fork, snap_is_dirty and eff_onto == .head, existing_branch_sha != null and args.overwrite_ref, &effects, &owned_strs);
            }

            const raw_snap_tree = git.readCommitTreeSha(a, env.io, ctx.repo.git_dir_path, sr.sha, env.environ_map) catch |err| return emitExportError(env, t_cmd, err);
            var export_tree_sha = raw_snap_tree;
            var export_pub_base = pub_base;
            var export_base_sha = resolved_base_sha;
            var export_depth = node_depth;
            if (maybeMergeOntoLiveHead(a, env, ctx.repo.git_dir_path, t_cmd, args.target, args.branch, args.onto, has_known_pub, snap_is_forked, snap_is_dirty, snap_is_dirty and !snap_is_forked, host_head, parent_preview.parent_sha, origin_export_sha, raw_snap_tree, &export_tree_sha, &export_pub_base, &export_base_sha, &export_depth)) |code| return code;

            const op_id = store.generateId(a, "op", env.io) catch return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "OOM", "failed to generate op id", false, "");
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

            const g_env: git.GitEnv = .{ .git_dir = ctx.repo.git_dir_path, .work_tree = ctx.repo.host_root_path, .index_file = "", .base_environ = env.environ_map };
            var res = git.exportBranch(a, env.io, g_env, .{ .onto = eff_onto, .branch = args.branch, .message = args.message, .overwrite_ref = args.overwrite_ref, .allow_branch_namespace = args.allow_branch_namespace, .source_tree_sha = export_tree_sha, .live_head_sha = host_head, .origin_export_sha = origin_export_sha }, export_depth, export_pub_base, export_base_sha) catch |err| return emitExportError(env, t_cmd, err);
            defer res.deinit(a);
            store.finishOp(&ctx.db, op_id, .committed, null, nowMs(env.io)) catch {};
            op_done = true;
            core.rv.hit(.export_snapshot);
            return emitExportOutcome(a, env, t_cmd, op_id, false, "snapshot", sr.source_node_id, null, sr.sha[0..], res.branch_ref, res.previous_sha, &res.commit_sha, eff_onto, &res, res.flattened_fork, snap_is_dirty and eff_onto == .head, res.previous_sha != null, &effects, &owned_strs);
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

            const host_head = git.readHeadSha(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, env.environ_map) catch {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to read host git HEAD", false, "");
            };
            const eff_onto: core.ExportOnto = args.onto orelse .head;
            const includes_host_dirty = ws.host_dirty_state != .clean and (is_forked or eff_onto == .head);
            const public_base_sha: [40]u8 = if (ws.public_base_sha) |s|
                (git.parseShaHex(s) orelse return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "invalid public_base_sha", false, ""))
            else
                (host_head orelse git.zero_sha);
            const base_commit_sha: [40]u8 = git.parseShaHex(ws.base_commit_sha) orelse {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "MISSING_BASE", "workspace lacks valid base_commit_sha", false, "");
            };
            const node_depth: u32 = if (is_forked) 2 else 1;
            const origin_export_sha = findOriginExportSha(a, &ctx.db, ctx.repo.repo_id, ws.origin_source_node_id);
            const parent_preview = git.resolveExportParent(a, env.io, ctx.repo.git_dir_path, .{
                .onto = eff_onto,
                .node_depth = node_depth,
                .public_base_sha = public_base_sha,
                .base_commit_sha = base_commit_sha,
                .live_head_sha = host_head,
                .origin_export_sha = origin_export_sha,
            }, env.environ_map) catch |err| return emitExportError(env, t_cmd, err);

            if (env.dry_run) {
                return emitExportOutcome(a, env, t_cmd, null, true, "workspace", ws.node_id, ws.name, ws.cursor_commit_sha, norm_branch_ref, existing_branch_sha, ws.cursor_commit_sha, eff_onto, null, parent_preview.flattened_fork, includes_host_dirty, existing_branch_sha != null and args.overwrite_ref, &effects, &owned_strs);
            }

            if (store.hasRecoverableOpForNode(&ctx.db, ws.node_id) catch return .general_error) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "workspace has a pending or needs_doctor op", true, "run `metafs sys doctor --repair`");
            }

            var eph = loadNodeEphemeralExcludes(a, &ctx.db, ws.node_id) catch return .general_error;
            defer eph.deinit(a);
            const g_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, eph.patterns);
            const raw_ws_tree_sha = git.currentWorkTreeSha(a, env.io, g_env) catch |err| return emitExportError(env, t_cmd, err);
            var export_tree_sha = raw_ws_tree_sha;
            var export_pub_base = public_base_sha;
            var export_base_sha = base_commit_sha;
            var export_depth = node_depth;
            if (maybeMergeOntoLiveHead(a, env, ctx.repo.git_dir_path, t_cmd, ws.name, args.branch, args.onto, true, is_forked, includes_host_dirty, ws.host_dirty_state != .clean and !is_forked, host_head, parent_preview.parent_sha, origin_export_sha, raw_ws_tree_sha, &export_tree_sha, &export_pub_base, &export_base_sha, &export_depth)) |code| return code;

            const op_id = store.generateId(a, "op", env.io) catch return .general_error;
            defer a.free(op_id);
            const payload = serializeExportBranch(a, .{ .git_ref = norm_branch_ref, .expected_old_sha = ws.last_export_sha orelse &git.zero_sha, .message = args.message }) catch |err| switch (err) {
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

            var res = git.exportBranch(a, env.io, g_env, .{ .onto = eff_onto, .branch = args.branch, .message = args.message, .overwrite_ref = args.overwrite_ref, .allow_branch_namespace = args.allow_branch_namespace, .expected_last_export_sha = ws.last_export_sha, .source_tree_sha = export_tree_sha, .live_head_sha = host_head, .origin_export_sha = origin_export_sha }, export_depth, export_pub_base, export_base_sha) catch |err| return emitExportError(env, t_cmd, err);
            defer res.deinit(a);
            ref_published = true;

            const now = nowMs(env.io);
            store.updateWorkspaceExport(&ctx.db, ws.node_id, res.branch_ref, &res.commit_sha, &raw_ws_tree_sha, now) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to update export metadata", false, "");
            };
            store.finishOp(&ctx.db, op_id, .committed, null, now) catch {};
            op_done = true;
            const cur_fd_opt: ?git.FastStateDigest = git.computeFastStateDigest(a, env.io, g_env, ws.cursor_commit_sha) catch null;
            const step_digest: []const u8 = if (cur_fd_opt) |*fd| fd.state_digest[0..] else &raw_ws_tree_sha;
            cmd_step_log.recordLifecycleStepBestEffort(a, env.io, &ctx.db, ctx.repo.repo_id, ws.node_id, .@"export", .{ .before_digest = step_digest, .after_digest = step_digest, .snapshot_sha = &res.commit_sha, .started_at_ms = t_start });
            core.rv.hit(.export_workspace);
            return emitExportOutcome(a, env, t_cmd, op_id, false, "workspace", ws.node_id, ws.name, ws.cursor_commit_sha, res.branch_ref, res.previous_sha, &res.commit_sha, eff_onto, &res, res.flattened_fork, includes_host_dirty, res.previous_sha != null, &effects, &owned_strs);
        },
    }
}

fn emitExportError(env: ExecEnv, t_cmd: []const u8, err: anyerror) core.ExitCode {
    return switch (err) {
        error.ForkOntoBaseForbidden => json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "FORK_ONTO_BASE_FORBIDDEN", "forked workspaces must flatten onto public_base_sha", false, "pass --onto head"),
        error.InvalidExportNamespace => json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "INVALID_EXPORT_NAMESPACE", "export branch must be under refs/heads/metafs/*", false, "use metafs/<task> or pass --allow-branch-namespace"),
        error.SymbolicRefForbidden => json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "SYMBOLIC_REF_FORBIDDEN", "target ref is a symbolic ref and cannot be overwritten", false, "choose a regular branch name"),
        error.CannotOverwriteCheckedOutBranch => json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "CHECKED_OUT_BRANCH_CONFLICT", "target branch is checked out in a linked git worktree", false, "choose a different branch name"),
        error.CannotOverwriteHostHead => json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "CANNOT_OVERWRITE_HOST_HEAD", "cannot export onto the host repository's checked-out branch", false, "choose a different branch name"),
        error.RefNotFastForward => json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "REF_NOT_FAST_FORWARD", "target branch already exists with divergent history", false, "choose a new branch name or pass --overwrite-ref"),
        error.CasMismatch => json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "REF_CAS_CONFLICT", "target branch moved concurrently during export", true, "retry or pass --overwrite-ref"),
        error.InvalidRef => json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_REF", "invalid branch ref name", false, ""),
        error.NoHostHead => json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "NO_HOST_HEAD", "repository has no HEAD commit", false, "create an initial commit first"),
        error.ObjectPruned => json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "OBJECT_PRUNED", "referenced commit or tree object was pruned from git object store", false, "pin commits before host git gc"),
        error.ExportMergeConflict => json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "EXPORT_MERGE_CONFLICT", "3-way merge onto live HEAD conflicted", false, "omit `--onto head` to export onto birth base commit, or resolve conflicting paths first"),
        else => json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to export branch", false, ""),
    };
}

// ---------------------------------------------------------------------------
// Command: rm (O(1) single-lock deletion -> absent + deleted_workspaces audit)
// ---------------------------------------------------------------------------

fn emitRmOutcome(
    a: std.mem.Allocator,
    env: ExecEnv,
    t_cmd: []const u8,
    op_id: ?[]const u8,
    dry_run: bool,
    ws: *const store.WorkspaceRecord,
    discarded_unexported: bool,
    deleted_refs: []const git.RefEntry,
    deleted_at: ?i64,
    effects: *core.EffectsBuilder,
    owned_strs: *std.ArrayList([]u8),
) core.ExitCode {
    for (deleted_refs) |r| effects.addRefDeleted(a, .{ .ref = ownStr(a, owned_strs, r.name) catch "", .old_sha = ownStr(a, owned_strs, &r.sha) catch "" }) catch {};
    effects.addWorkspaceMutated(a, .{ .node_id = ownStr(a, owned_strs, ws.node_id) catch "", .name = ownStr(a, owned_strs, ws.name) catch "", .action = .deleted }) catch {};
    effects.addFacet(a, .versioned) catch {};
    effects.addFacet(a, .runtime) catch {};
    effects.addFacet(a, .git_refs) catch {};
    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id, dry_run, .{ .node_id = ws.node_id, .name = ws.name, .state = "absent", .discarded_unexported = discarded_unexported, .slot_released = ws.slot, .refs_deleted_count = deleted_refs.len, .deleted_at_ms = deleted_at }, effects.build(), &.{});
    }
    env.stdout.print("{s} {s} ({s}) [refs_deleted={d}]\n", .{ if (dry_run) "dry-run rm" else "removed", ws.name, ws.node_id, deleted_refs.len }) catch return .general_error;
    return .ok;
}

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
        return emitRmOutcome(a, env, t_cmd, null, true, &ws, discarded_unexported, refs_opt orelse &.{}, null, &effects, &owned_strs);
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

    removeWorkspaceDirs(a, env.io, &ctx, ws.node_id, &effects, &owned_strs) catch {
        store.transitionWorkspaceState(&ctx.db, ws.node_id, .deleting, .corrupted, nowMs(env.io)) catch {};
        store.finishOp(&ctx.db, op_id, .needs_doctor, "failed to remove workspace directories", nowMs(env.io)) catch {};
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REMOVE_FAILED", "failed to safely delete workspace directories", true, "run `metafs sys doctor --repair`");
    };

    const deleted_refs = git.deleteNodeRefsAtomic(a, env.io, ctx.repo.git_dir_path, ws.node_id, env.environ_map) catch {
        store.transitionWorkspaceState(&ctx.db, ws.node_id, .deleting, .corrupted, nowMs(env.io)) catch {};
        store.finishOp(&ctx.db, op_id, .needs_doctor, "failed to atomically delete node git refs", nowMs(env.io)) catch {};
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to delete workspace refs", true, "run `metafs sys doctor --repair`");
    };
    defer git.freeRefEntries(a, deleted_refs);

    const deleted_at = nowMs(env.io);
    {
        ctx.db.beginImmediate() catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_TX_FAILED", "failed to begin deletion completion transaction", true, "run `metafs sys doctor --repair`");
        };
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        cmd_ctx.completeWorkspaceDeletionFromRecord(&ctx.db, &ws, ctx.repo.repo_id, discarded_unexported, deleted_at, op_id) catch {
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
    return emitRmOutcome(a, env, t_cmd, op_id, false, &ws, discarded_unexported, deleted_refs, deleted_at, &effects, &owned_strs);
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

    if (env.json) return json_mod.emitSuccess(env.stdout, true, t_cmd, null, env.dry_run, .{ .pin_name = args.name, .pin_ref = pin_ref, .target_commit_sha = sr.sha[0..], .old_commit_sha = old_s, .overwrote_ref = existing_opt != null }, effects.build(), &.{});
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

    if (env.json) return json_mod.emitSuccess(env.stdout, true, t_cmd, null, env.dry_run, .{ .pin_name = args.name, .pin_ref = pin_ref, .deleted_commit_sha = existing[0..] }, effects.build(), &.{});
    env.stdout.print("{s}unpin {s} ({s})\n", .{ if (env.dry_run) "dry-run " else "", pin_ref, existing[0..] }) catch return .general_error;
    return .ok;
}

pub fn treeMatchesBaseOrExport(
    tree_sha: [40]u8,
    base_tree_opt: ?[40]u8,
    export_tree_opt: ?[40]u8,
) bool {
    if (base_tree_opt) |bt| if (std.mem.eql(u8, &tree_sha, &bt)) return true;
    if (export_tree_opt) |et| if (std.mem.eql(u8, &tree_sha, &et)) return true;
    return false;
}

pub fn isDbQueryError(err: anyerror) bool {
    return switch (err) {
        error.OpenFailed, error.PragmaInitFailed, error.ExecFailed, error.PrepareFailed, error.BindFailed, error.StepFailed, error.Busy, error.ConstraintViolation, error.StateConflict, error.NotFound, error.InvalidEnum, error.InvalidStateTransition, error.InvalidInput => true,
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

fn existsNoFollow(io: Io, root_dir: Io.Dir, rel_path: []const u8) bool {
    const leaf = Io.Dir.path.basename(rel_path);
    var pdir = root_dir;
    var owned = false;
    if (Io.Dir.path.dirname(rel_path)) |d| {
        pdir = cmd_fs.openSubdirNoFollow(io, root_dir, d) catch return false;
        owned = true;
    }
    defer if (owned) pdir.close(io);
    _ = pdir.statFile(io, leaf, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn verifyEntryOnDiskReadOnly(
    allocator: std.mem.Allocator,
    io: Io,
    g_env: git.GitEnv,
    root_dir: Io.Dir,
    rel_path: []const u8,
    mode: []const u8,
    expected_sha: [40]u8,
) bool {
    const leaf = Io.Dir.path.basename(rel_path);
    var parent_dir = root_dir;
    var parent_owned = false;
    if (Io.Dir.path.dirname(rel_path)) |d| {
        parent_dir = cmd_fs.openSubdirNoFollow(io, root_dir, d) catch return false;
        parent_owned = true;
    }
    defer if (parent_owned) parent_dir.close(io);

    const st = parent_dir.statFile(io, leaf, .{ .follow_symlinks = false }) catch return false;
    if (std.mem.eql(u8, mode, "120000")) {
        if (st.kind != .sym_link) return false;
        var lbuf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = parent_dir.readLink(io, leaf, &lbuf) catch return false;
        var h = std.crypto.hash.Sha1.init(.{});
        var hdr_buf: [32]u8 = undefined;
        h.update(std.fmt.bufPrint(&hdr_buf, "blob {d}\x00", .{n}) catch unreachable);
        h.update(lbuf[0..n]);
        var dig: [20]u8 = undefined;
        h.final(&dig);
        return std.mem.eql(u8, &std.fmt.bytesToHex(dig, .lower), &expected_sha);
    }
    if (!std.mem.eql(u8, mode, "100644") and !std.mem.eql(u8, mode, "100755")) return false;
    if (st.kind != .file) return false;
    if (comptime builtin.os.tag != .windows) {
        if (((st.permissions.toMode() & 0o100) != 0) != std.mem.eql(u8, mode, "100755")) return false;
    }
    const f = parent_dir.openFile(io, leaf, .{ .mode = .read_only, .follow_symlinks = false, .allow_directory = false }) catch return false;
    defer f.close(io);
    var h = std.crypto.hash.Sha1.init(.{});
    var hdr_buf: [32]u8 = undefined;
    h.update(std.fmt.bufPrint(&hdr_buf, "blob {d}\x00", .{st.size}) catch unreachable);
    var rbuf: [16384]u8 = undefined;
    var fr = f.reader(io, &rbuf);
    var chunk: [16384]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = fr.interface.readSliceShort(&chunk) catch return false;
        if (n == 0) break;
        total += n;
        if (total > st.size) return false;
        h.update(chunk[0..n]);
    }
    if (total == st.size) {
        var dig: [20]u8 = undefined;
        h.final(&dig);
        if (std.mem.eql(u8, &std.fmt.bytesToHex(dig, .lower), &expected_sha)) return true;
    }
    const full = Io.Dir.path.join(allocator, &.{ g_env.work_tree, rel_path }) catch return false;
    defer allocator.free(full);
    var ho = git.runExtGit(allocator, io, g_env, &.{ "--no-optional-locks", "hash-object", "--path", rel_path, "--", full }, true) catch return false;
    defer ho.deinit(allocator);
    if (ho.exit_code != 0) return false;
    const filtered_sha = git.parseShaHex(ho.stdout) orelse return false;
    return std.mem.eql(u8, &filtered_sha, &expected_sha);
}

fn isWorkTreeMatchingTreeReadOnly(
    allocator: std.mem.Allocator,
    io: Io,
    g_env: git.GitEnv,
    target_tree_sha: [40]u8,
) !bool {
    var lt = try git.runBareGit(allocator, io, g_env.git_dir, &.{ "--no-optional-locks", "ls-tree", "-r", "-z", &target_tree_sha }, true, g_env.base_environ);
    defer lt.deinit(allocator);
    if (lt.exit_code != 0) return false;

    const Spec = struct { mode: []const u8, sha: [40]u8 };
    var tree_map = std.StringHashMap(Spec).init(allocator);
    defer tree_map.deinit();

    var tit = std.mem.splitScalar(u8, lt.stdout, 0);
    while (tit.next()) |rec| {
        if (rec.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, rec, '\t') orelse return false;
        const path = rec[tab + 1 ..];
        var hdr = std.mem.splitScalar(u8, rec[0..tab], ' ');
        const mode = hdr.next() orelse return false;
        const obj_type = hdr.next() orelse return false;
        const sha_s = hdr.next() orelse return false;
        if (!std.mem.eql(u8, obj_type, "blob")) return false;
        const sha = git.parseShaHex(sha_s) orelse return false;
        try tree_map.put(path, .{ .mode = mode, .sha = sha });
    }

    var tracked = try git.runExtGit(allocator, io, g_env, &.{ "--no-optional-locks", "ls-files", "-z" }, true);
    defer tracked.deinit(allocator);
    if (tracked.exit_code != 0) return false;
    var untracked = try git.runExtGit(allocator, io, g_env, &.{ "--no-optional-locks", "ls-files", "--others", "--exclude-standard", "-z" }, true);
    defer untracked.deinit(allocator);
    if (untracked.exit_code != 0) return false;

    var root_dir = Io.Dir.cwd().openDir(io, g_env.work_tree, .{ .follow_symlinks = false }) catch return false;
    defer root_dir.close(io);

    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();

    var tr_it = std.mem.splitScalar(u8, tracked.stdout, 0);
    while (tr_it.next()) |raw_p| {
        if (raw_p.len == 0) continue;
        const norm = git.runner.normalizeRelPath(raw_p);
        if (norm.len == 0 or !existsNoFollow(io, root_dir, norm)) continue;
        const kv = tree_map.getEntry(norm) orelse return false;
        try seen.put(kv.key_ptr.*, {});
    }
    var un_it = std.mem.splitScalar(u8, untracked.stdout, 0);
    while (un_it.next()) |raw_u| {
        if (raw_u.len == 0 or git.matchesAnyPattern(raw_u, g_env.ephemeral_excludes)) continue;
        const norm = git.runner.normalizeRelPath(raw_u);
        if (norm.len == 0 or !existsNoFollow(io, root_dir, norm)) continue;
        const kv = tree_map.getEntry(norm) orelse return false;
        try seen.put(kv.key_ptr.*, {});
    }
    if (seen.count() != tree_map.count()) return false;

    var mit = tree_map.iterator();
    while (mit.next()) |entry| {
        if (!verifyEntryOnDiskReadOnly(allocator, io, g_env, root_dir, entry.key_ptr.*, entry.value_ptr.mode, entry.value_ptr.sha)) return false;
    }
    return true;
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
    else if (ws.last_export_sha) |esha|
        if (git.parseShaHex(esha)) |ep| (git.resolveTreeSha(allocator, io, ctx.repo.git_dir_path, ep, env_map) catch null) else null
    else
        null;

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
            } else if (export_tree_opt) |et| {
                if (git.isWorkTreeCleanAgainst(allocator, io, g_env, &et) catch false) {
                    live_matches = true;
                    checked_exclusively = true;
                } else if (allow_object_writes) {
                    const cur_tree = try git.currentWorkTreeSha(allocator, io, g_env);
                    live_matches = treeMatchesBaseOrExport(cur_tree, base_tree_opt, export_tree_opt);
                    checked_exclusively = true;
                } else {
                    live_matches = isWorkTreeMatchingTreeReadOnly(allocator, io, g_env, et) catch false;
                    checked_exclusively = true;
                }
            } else {
                live_matches = false;
                checked_exclusively = true;
            }
        }
        if (!live_matches) return false;
    }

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
