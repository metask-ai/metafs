//! Crash recovery diagnostics, Git-SoT cache rebuild, and unsafe lease revocation
//! (`metafs sys doctor [--repair] [--rebuild-cache] [--dry-run] [--json]`,
//!  `metafs sys lease revoke <slot_id> --ack-unsafe [--dry-run] [--json]`).

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const args_mod = @import("args.zig");
const json_mod = @import("json.zig");
const barrier = @import("barrier.zig");
const bindings_cli = @import("bindings.zig");
const commands = @import("commands.zig");
const cmd_ctx = @import("cmd_ctx.zig");
const cmd_fs = @import("cmd_fs.zig");
const exec_env = @import("exec_env.zig");
const warm_cache = @import("warm_cache.zig");

const Io = std.Io;
const Dir = Io.Dir;

fn appendFmt(
    allocator: std.mem.Allocator,
    list: *std.ArrayList([]u8),
    comptime fmt: []const u8,
    args: anytype,
) void {
    const msg = std.fmt.allocPrint(allocator, fmt, args) catch return;
    list.append(allocator, msg) catch allocator.free(msg);
}

fn putStrSet(a: std.mem.Allocator, set: *std.StringHashMap(void), s: []const u8) void {
    if (s.len == 0 or set.contains(s)) return;
    if (a.dupe(u8, s)) |d| set.put(d, {}) catch a.free(d) else |_| {}
}

fn recordRefDeleted(a: std.mem.Allocator, effects: *core.EffectsBuilder, owned_strs: *std.ArrayList([]u8), ref_name: []const u8, old_sha: []const u8, add_facet: bool) void {
    effects.addRefDeleted(a, .{ .ref = commands.ownStr(a, owned_strs, ref_name) catch "", .old_sha = commands.ownStr(a, owned_strs, old_sha) catch "" }) catch {};
    if (add_facet) effects.addFacet(a, .git_refs) catch {};
}

fn recordRefWritten(a: std.mem.Allocator, effects: *core.EffectsBuilder, owned_strs: *std.ArrayList([]u8), ref_name: []const u8, old_sha: ?[]const u8, new_sha: []const u8, add_facet: bool) void {
    effects.addRefWritten(a, .{ .ref = commands.ownStr(a, owned_strs, ref_name) catch "", .old_sha = if (old_sha) |os| (commands.ownStr(a, owned_strs, os) catch null) else null, .new_sha = commands.ownStr(a, owned_strs, new_sha) catch "" }) catch {};
    if (add_facet) effects.addFacet(a, .git_refs) catch {};
}

fn deleteRefIfMatches(
    a: std.mem.Allocator,
    env: commands.ExecEnv,
    ctx: *const commands.RepoCtx,
    ref_name: []const u8,
    expected_opt: ?[40]u8,
    effects: ?*core.EffectsBuilder,
    owned_strs: ?*std.ArrayList([]u8),
    add_facet: bool,
) !bool {
    const cur = (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, ref_name, env.environ_map) catch null) orelse return false;
    if (expected_opt) |exp| if (!std.mem.eql(u8, &cur, &exp)) return false;
    try git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, ref_name, cur, env.environ_map);
    if (effects) |ef| recordRefDeleted(a, ef, owned_strs.?, ref_name, &cur, add_facet);
    return true;
}

fn appendWarmDirsParents(a: std.mem.Allocator, canon_work: []const u8, warm_dirs: []const core.WarmDirConfig, parents: *std.ArrayList([]u8)) void {
    for (warm_dirs) |wd| {
        if (Dir.path.dirname(core.normalizeConfigRelPath(wd.path))) |rel_p| {
            if (Dir.path.join(a, &.{ canon_work, rel_p })) |ap| parents.append(a, ap) catch a.free(ap) else |_| {}
        }
    }
}

fn isValidMetafsRef(ref_name: []const u8) bool {
    return ref_name.len > "refs/metafs/".len and
        std.mem.startsWith(u8, ref_name, "refs/metafs/") and
        !std.mem.startsWith(u8, ref_name, "-") and
        std.mem.indexOfScalar(u8, ref_name, 0) == null;
}

fn isEmptyJsonObject(raw: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, raw, " \t\r\n"), "{}");
}

fn reloadRecoverableOpById(
    allocator: std.mem.Allocator,
    db: *store.Db,
    repo_id: []const u8,
    op_id: []const u8,
) ?store.OpJournalRecord {
    const ops = store.listRecoverableOps(allocator, db, repo_id) catch return null;
    var match_idx: ?usize = null;
    for (ops, 0..) |op, i| {
        if (std.mem.eql(u8, op.op_id, op_id)) {
            match_idx = i;
            break;
        }
    }
    const idx = match_idx orelse {
        store.freeRecords(store.OpJournalRecord, allocator, ops);
        return null;
    };
    const found = ops[idx];
    for (ops, 0..) |*op, i| {
        if (i != idx) op.deinit(allocator);
    }
    allocator.free(ops);
    return found;
}

fn releaseHostAllocationsTx(io: Io, ctx: *commands.RepoCtx, token_opt: ?[]const u8) bool {
    const tok = token_opt orelse return true;
    if (tok.len == 0) return true;
    var hlock = store.HostResourceLock.acquire(io, ctx.res_locks_dir) catch return false;
    defer hlock.release();
    const rdb = ctx.resDb();
    rdb.beginImmediate() catch return false;
    var ok = false;
    defer if (!ok) rdb.rollback();
    _ = store.releaseAllHostAllocations(rdb, tok) catch return false;
    rdb.commit() catch return false;
    ok = true;
    return true;
}

fn releaseNodeResourcesBestEffort(io: Io, ctx: *commands.RepoCtx, node_id: []const u8, token_opt: ?[]const u8) bool {
    const host_ok = releaseHostAllocationsTx(io, ctx, token_opt);
    _ = store.releaseProjectAllocationsForNode(&ctx.db, node_id) catch return false;
    return host_ok;
}

fn hasAnyNodeRefs(
    a: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    node_id: []const u8,
    env_map: *const std.process.Environ.Map,
) bool {
    const prefix = std.fmt.allocPrint(a, "refs/metafs/nodes/{s}/", .{node_id}) catch return true;
    defer a.free(prefix);
    const refs_list = git.refs.listMetafsRefs(a, io, git_dir, prefix, env_map) catch return true;
    defer git.freeRefEntries(a, refs_list);
    return refs_list.len > 0;
}

fn checkOrRepairSpotlightMarker(
    a: std.mem.Allocator,
    io: Io,
    parent_dir: []const u8,
    do_repair: bool,
    issues: *std.ArrayList([]u8),
    missing: *usize,
    repaired: *usize,
) void {
    const mp = Dir.path.join(a, &.{ parent_dir, ".metadata_never_index" }) catch return;
    defer a.free(mp);
    if ((Dir.cwd().statFile(io, mp, .{ .follow_symlinks = false }) catch null) != null) return;
    missing.* += 1;
    appendFmt(a, issues, "missing Spotlight marker: {s}", .{mp});
    if (do_repair) {
        if (Dir.cwd().createFile(io, mp, .{ .truncate = false })) |fv| {
            var f = fv;
            f.close(io);
            repaired.* += 1;
        } else |_| {}
    }
}

fn finishDeletingWithEnv(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *commands.RepoCtx,
    environ_map: *const std.process.Environ.Map,
    ws: *const store.WorkspaceRecord,
    op_id_opt: ?[]const u8,
    token_override: ?[]const u8,
    discarded_unexported: bool,
    effects: *core.EffectsBuilder,
    owned_strs: *std.ArrayList([]u8),
) bool {
    const tok = token_override orelse ws.host_alloc_token;
    if (!releaseHostAllocationsTx(io, ctx, tok)) return false;
    commands.removeWorkspaceDirs(allocator, io, ctx, ws.node_id, effects, owned_strs) catch return false;
    const deleted_refs = git.deleteNodeRefsAtomic(allocator, io, ctx.repo.git_dir_path, ws.node_id, environ_map) catch return false;
    defer git.freeRefEntries(allocator, deleted_refs);
    for (deleted_refs) |r| {
        const rs = commands.ownStr(allocator, owned_strs, r.name) catch "";
        const ss = commands.ownStr(allocator, owned_strs, &r.sha) catch "";
        effects.addRefDeleted(allocator, .{ .ref = rs, .old_sha = ss }) catch {};
    }
    const now = commands.nowMs(io);
    ctx.db.beginImmediate() catch return false;
    var ok = false;
    defer if (!ok) ctx.db.rollback();
    cmd_ctx.completeWorkspaceDeletionFromRecord(&ctx.db, ws, ctx.repo.repo_id, discarded_unexported, now, op_id_opt) catch return false;
    _ = store.releaseProjectAllocationsForNode(&ctx.db, ws.node_id) catch return false;
    if (op_id_opt) |oid| store.finishOp(&ctx.db, oid, .committed, null, now) catch {};
    ctx.db.commit() catch return false;
    ok = true;
    const nid_s = commands.ownStr(allocator, owned_strs, ws.node_id) catch "";
    const name_s = commands.ownStr(allocator, owned_strs, ws.name) catch "";
    effects.addWorkspaceMutated(allocator, .{ .node_id = nid_s, .name = name_s, .action = .deleted }) catch {};
    effects.addFacet(allocator, .versioned) catch {};
    effects.addFacet(allocator, .runtime) catch {};
    effects.addFacet(allocator, .git_refs) catch {};
    return true;
}

const OpReconcileOutcome = struct {
    status: store.OpStatus = .aborted,
    msg: ?[]const u8 = "reconciled by sys doctor --repair",
    already_finished: bool = false,
};

fn reconcileCreateOp(
    a: std.mem.Allocator,
    env: commands.ExecEnv,
    ctx: *commands.RepoCtx,
    fresh_op: *const store.OpJournalRecord,
    git_ref_opt: ?[]const u8,
    payload_tok_opt: ?[]const u8,
    stuck_nodes_marked_corrupted: *usize,
    just_marked_corrupted: *std.StringHashMap(void),
    issues: *std.ArrayList([]u8),
    effects: *core.EffectsBuilder,
    owned_strs: *std.ArrayList([]u8),
) OpReconcileOutcome {
    const nid = fresh_op.node_id orelse return .{};
    var ws_opt = store.getWorkspaceById(a, &ctx.db, nid) catch null;
    defer if (ws_opt) |*w| w.deinit(a);
    if (ws_opt) |*w| commands.hydrateWs(a, ctx.repo_store, w);

    if (ws_opt == null or ws_opt.?.state != .ready) {
        const tok_opt: ?[]const u8 = payload_tok_opt orelse (if (ws_opt) |w| w.host_alloc_token else null);
        if (!releaseNodeResourcesBestEffort(env.io, ctx, nid, tok_opt)) {
            return .{ .status = .needs_doctor, .msg = "failed to release host/project slot allocations for crashed create" };
        }
        core.rv.hit(.doctor_repair_create_release_host);
    }

    if (ws_opt) |ws| {
        if (ws.state != .ready) {
            if (git_ref_opt) |br| {
                if (!isValidMetafsRef(br)) {
                    appendFmt(a, issues, "refused non-refs/metafs/ ref '{s}' in op {s}", .{ br, fresh_op.op_id });
                    return .{ .status = .needs_doctor, .msg = "invalid non-refs/metafs/ git_ref in create op payload" };
                }
                _ = deleteRefIfMatches(a, env, ctx, br, null, effects, owned_strs, true) catch {
                    return .{ .status = .needs_doctor, .msg = "orphan base ref deletion failed" };
                };
            }
            if (ws.state == .creating) {
                if (store.transitionWorkspaceState(&ctx.db, nid, .creating, .corrupted, commands.nowMs(env.io))) |_| {
                    stuck_nodes_marked_corrupted.* += 1;
                    putStrSet(a, just_marked_corrupted, nid);
                } else |_| {}
            }
        }
    }
    return .{};
}

fn reconcileSnapOp(
    a: std.mem.Allocator,
    env: commands.ExecEnv,
    ctx: *commands.RepoCtx,
    fresh_op: *const store.OpJournalRecord,
    seq: u64,
    head_ref: []const u8,
    expected_old_raw: []const u8,
    proposed_sha_opt: ?[]const u8,
    parent_sha_opt: ?[]const u8,
    pin_ref_opt: ?[]const u8,
    pin_sha_opt: ?[]const u8,
    message: []const u8,
    issues: *std.ArrayList([]u8),
    effects: *core.EffectsBuilder,
    owned_strs: *std.ArrayList([]u8),
) OpReconcileOutcome {
    const nid = fresh_op.node_id orelse return .{};

    if (!isValidMetafsRef(head_ref)) {
        appendFmt(a, issues, "refused non-refs/metafs/ ref '{s}' in op {s}", .{ head_ref, fresh_op.op_id });
        return .{ .status = .needs_doctor, .msg = "invalid non-refs/metafs/ git_ref in snap op payload" };
    }
    if (pin_ref_opt) |pr| {
        if (pr.len > 0 and !isValidMetafsRef(pr)) {
            appendFmt(a, issues, "refused non-refs/metafs/ ref '{s}' in op {s}", .{ pr, fresh_op.op_id });
            return .{ .status = .needs_doctor, .msg = "invalid non-refs/metafs/ pin_ref in snap op payload" };
        }
    }

    const expected_old: [40]u8 = git.parseShaHex(expected_old_raw) orelse git.zero_sha;
    const cur_head = git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, head_ref, env.environ_map) catch null;
    const unchanged = (git.isZeroSha(expected_old) and cur_head == null) or
        (!git.isZeroSha(expected_old) and cur_head != null and std.mem.eql(u8, &cur_head.?, &expected_old));

    if (unchanged) {
        if (pin_ref_opt) |pr| if (pin_sha_opt) |ps| if (git.parseShaHex(ps)) |p_arr| {
            _ = deleteRefIfMatches(a, env, ctx, pr, p_arr, effects, owned_strs, true) catch {
                return .{ .status = .needs_doctor, .msg = "orphan branch ref cleanup failed" };
            };
        };
        return .{};
    }

    const hsha = cur_head orelse return .{};
    var ws_opt = store.getWorkspaceById(a, &ctx.db, nid) catch null;
    defer if (ws_opt) |*w| w.deinit(a);
    const proposed_ok = if (proposed_sha_opt) |ps| blk: {
        const p = git.parseShaHex(ps) orelse break :blk false;
        break :blk std.mem.eql(u8, &p, &hsha);
    } else true;

    if (ws_opt != null and ws_opt.?.state == .ready and proposed_ok) {
        const now = commands.nowMs(env.io);
        const seq_i64: i64 = @intCast(seq);
        const adopt_ok = blk: {
            ctx.db.beginImmediate() catch break :blk false;
            var tx_ok = false;
            defer if (!tx_ok) ctx.db.rollback();
            if (store.getSnapshotCacheBySeq(a, &ctx.db, nid, seq_i64) catch null) |ev| {
                var e = ev;
                e.deinit(a);
            } else {
                store.insertSnapshotCache(&ctx.db, .{
                    .node_id = nid,
                    .seq = seq_i64,
                    .git_commit_sha = &hsha,
                    .kind = .snap,
                    .parent_commit_sha = parent_sha_opt,
                    .message = if (message.len > 0) message else "recovered by sys doctor",
                    .files_changed = 0,
                    .born_dirty = false,
                    .created_at_ms = now,
                }) catch break :blk false;
            }
            store.updateWorkspaceCursor(&ctx.db, nid, &hsha, false, now) catch break :blk false;
            if (ws_opt.?.next_seq <= seq_i64) _ = store.incrementWorkspaceNextSeq(&ctx.db, nid, now) catch {};
            ctx.db.commit() catch break :blk false;
            tx_ok = true;
            break :blk true;
        };
        if (adopt_ok) {
            core.rv.hit(.doctor_repair_snap_adopt);
            if (git.formatCursorRef(a, nid)) |cref| {
                defer a.free(cref);
                _ = deleteRefIfMatches(a, env, ctx, cref, null, null, null, false) catch {};
            } else |_| {}
            return .{ .status = .committed, .msg = null };
        }
        return .{ .status = .needs_doctor, .msg = "snap adoption failed" };
    }

    const rev_ok = if (git.isZeroSha(expected_old)) blk: {
        git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, head_ref, hsha, env.environ_map) catch break :blk false;
        recordRefDeleted(a, effects, owned_strs, head_ref, &hsha, false);
        break :blk true;
    } else blk: {
        git.updateRefCas(a, env.io, ctx.repo.git_dir_path, head_ref, expected_old, hsha, env.environ_map) catch break :blk false;
        recordRefWritten(a, effects, owned_strs, head_ref, &hsha, &expected_old, false);
        break :blk true;
    };
    if (!rev_ok) return .{ .status = .needs_doctor, .msg = "snap head ref revert failed" };

    core.rv.hit(.doctor_repair_snap_revert);
    if (pin_ref_opt) |pr| if (pin_sha_opt) |ps| if (git.parseShaHex(ps)) |p_arr| {
        _ = deleteRefIfMatches(a, env, ctx, pr, p_arr, null, null, false) catch {};
    };
    return .{};
}

fn reconcileRestoreOp(
    a: std.mem.Allocator,
    env: commands.ExecEnv,
    ctx: *commands.RepoCtx,
    fresh_op: *const store.OpJournalRecord,
    p: cmd_ctx.RestoreOpPayload,
    cursor_next_promoted: *usize,
    cursor_next_reclaimed: *usize,
    issues: *std.ArrayList([]u8),
    effects: *core.EffectsBuilder,
    owned_strs: *std.ArrayList([]u8),
) OpReconcileOutcome {
    if (!p.external) return .{};
    if (p.cursor_ref.len > 0 and !isValidMetafsRef(p.cursor_ref)) {
        appendFmt(a, issues, "refused non-refs/metafs/ ref '{s}' in op {s}", .{ p.cursor_ref, fresh_op.op_id });
        return .{ .status = .needs_doctor, .msg = "invalid non-refs/metafs/ cursor_ref in restore op payload" };
    }
    if (p.cursor_next_ref.len > 0 and !isValidMetafsRef(p.cursor_next_ref)) {
        appendFmt(a, issues, "refused non-refs/metafs/ ref '{s}' in op {s}", .{ p.cursor_next_ref, fresh_op.op_id });
        return .{ .status = .needs_doctor, .msg = "invalid non-refs/metafs/ cursor_next_ref in restore op payload" };
    }

    const old_sha_arr = git.parseShaHex(p.old_sha) orelse git.zero_sha;
    const new_sha_opt = git.parseShaHex(p.new_sha);
    const parsed_step = store.OpStep.fromDbName(fresh_op.step) catch null;

    if (parsed_step == .cursor_committed) {
        if (new_sha_opt) |b_sha| {
            if (p.cursor_ref.len > 0 and !git.isZeroSha(old_sha_arr) and !std.mem.eql(u8, &old_sha_arr, &b_sha)) {
                if (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, p.cursor_ref, env.environ_map) catch null) |cur_c| {
                    if (std.mem.eql(u8, &cur_c, &old_sha_arr)) {
                        git.updateRefCas(a, env.io, ctx.repo.git_dir_path, p.cursor_ref, b_sha, old_sha_arr, env.environ_map) catch return .{ .status = .needs_doctor, .msg = "failed to promote cursor A -> B" };
                        cursor_next_promoted.* += 1;
                        core.rv.hit(.doctor_repair_restore_promote_cursor_next);
                        recordRefWritten(a, effects, owned_strs, p.cursor_ref, &old_sha_arr, &b_sha, true);
                    }
                }
            }
            if (p.cursor_next_ref.len > 0) {
                _ = deleteRefIfMatches(a, env, ctx, p.cursor_next_ref, b_sha, effects, owned_strs, true) catch {
                    return .{ .status = .needs_doctor, .msg = "failed to delete cursor-next" };
                };
            }
        }
        return .{ .status = .committed, .msg = null };
    }

    if (p.cursor_next_ref.len > 0) {
        if (deleteRefIfMatches(a, env, ctx, p.cursor_next_ref, null, effects, owned_strs, true) catch return .{ .status = .needs_doctor, .msg = "failed to reclaim orphan cursor-next" }) {
            cursor_next_reclaimed.* += 1;
            core.rv.hit(.doctor_repair_restore_reclaim_cursor_next);
        }
    }
    if (git.isZeroSha(old_sha_arr) and p.cursor_ref.len > 0 and new_sha_opt != null) {
        if (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, p.cursor_ref, env.environ_map) catch null) |cur_c| {
            if (std.mem.eql(u8, &cur_c, &new_sha_opt.?)) {
                var db_matches = false;
                if (fresh_op.node_id) |nid| if (store.getWorkspaceById(a, &ctx.db, nid) catch null) |wv| {
                    var w = wv;
                    defer w.deinit(a);
                    db_matches = std.mem.eql(u8, w.cursor_commit_sha, &new_sha_opt.?);
                };
                if (!db_matches) {
                    git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, p.cursor_ref, cur_c, env.environ_map) catch return .{ .status = .needs_doctor, .msg = "failed to delete uncommitted cursor ref" };
                    cursor_next_reclaimed.* += 1;
                    core.rv.hit(.doctor_repair_restore_reclaim_cursor_next);
                    recordRefDeleted(a, effects, owned_strs, p.cursor_ref, &cur_c, false);
                }
            }
        }
    }
    return .{};
}

fn reconcileRmOp(
    a: std.mem.Allocator,
    env: commands.ExecEnv,
    ctx: *commands.RepoCtx,
    fresh_op: *const store.OpJournalRecord,
    tok_opt: ?[]const u8,
    discard_unexported: bool,
    deleting_nodes_finished: *usize,
    effects: *core.EffectsBuilder,
    owned_strs: *std.ArrayList([]u8),
) OpReconcileOutcome {
    const nid = fresh_op.node_id orelse return .{};
    var ws_opt = store.getWorkspaceById(a, &ctx.db, nid) catch null;
    defer if (ws_opt) |*w| w.deinit(a);
    if (ws_opt) |*ws| {
        commands.hydrateWs(a, ctx.repo_store, ws);
        if (ws.state == .deleting) {
            if (finishDeletingWithEnv(a, env.io, ctx, env.environ_map, ws, fresh_op.op_id, tok_opt, discard_unexported, effects, owned_strs)) {
                deleting_nodes_finished.* += 1;
                core.rv.hit(.doctor_repair_rm_finish_deleting);
                store.ledger_trace.emitRepoPlaneEvent(a, .DoctorRepairRm, ctx.repo.repo_id, nid, tok_opt, &ctx.db, ctx.resDb());
                return .{ .status = .committed, .msg = null, .already_finished = true };
            }
            return .{ .status = .needs_doctor, .msg = "failed finishing crashed rm deletion" };
        }
        if (ws.state == .corrupted) {
            return .{ .status = .aborted, .msg = "cleared failed rm op so rm can be retried" };
        }
        return .{};
    }
    if (releaseNodeResourcesBestEffort(env.io, ctx, nid, tok_opt)) {
        return .{ .status = .committed, .msg = null };
    }
    return .{ .status = .needs_doctor, .msg = "failed releasing host allocations for deleted workspace" };
}

/// Minimal fallback decoder for legacy/partial test snap payloads missing optional/required v2 fields.
const PartialSnapFallback = struct {
    seq: u64 = 0,
    git_ref: []const u8,
    expected_old_sha: []const u8,
    proposed_sha: ?[]const u8 = null,
    parent_sha: ?[]const u8 = null,
    pin_ref: ?[]const u8 = null,
    pin_sha: ?[]const u8 = null,
    message: []const u8 = "",
};

pub fn cmdDoctor(env: commands.ExecEnv, args: args_mod.DoctorArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys doctor";

    const do_repair = args.repair and !env.dry_run;
    const do_write = do_repair or (args.rebuild_cache and !env.dry_run);
    var ctx = switch (commands.openRepoContextWithMode(env, t_cmd, if (do_write) .auto else .auto_read_only)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);
    var live_pending_ops: usize = 0;
    var ops_reconciled: usize = 0;
    var cursor_next_reclaimed: usize = 0;
    var cursor_next_promoted: usize = 0;
    var stuck_nodes_marked_corrupted: usize = 0;
    var deleting_nodes_finished: usize = 0;
    var cache_nodes_rebuilt: usize = 0;
    var cache_rows_rebuilt: usize = 0;
    var unrepaired_issues: usize = 0;

    var issues: std.ArrayList([]u8) = .empty;
    defer commands.freeOwnedStrs(a, &issues);
    var warnings: std.ArrayList([]u8) = .empty;
    defer commands.freeOwnedStrs(a, &warnings);
    var cache_trailer_mismatches: std.ArrayList([]u8) = .empty;
    defer commands.freeOwnedStrs(a, &cache_trailer_mismatches);
    var duplicate_seq_conflicts: std.ArrayList([]u8) = .empty;
    defer commands.freeOwnedStrs(a, &duplicate_seq_conflicts);
    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer commands.freeOwnedStrs(a, &owned_strs);
    var just_marked_corrupted = std.StringHashMap(void).init(a);
    defer cmd_ctx.freeStrSet(a, &just_marked_corrupted);

    var doctor_op_id: ?[]u8 = null;
    defer if (doctor_op_id) |o| a.free(o);
    if (do_write) {
        const oid = store.generateId(a, "op", env.io) catch return .general_error;
        doctor_op_id = oid;
        store.beginOp(&ctx.db, oid, ctx.repo.repo_id, null, .doctor, .reconcile, "{}", commands.currentPid(), commands.nowMs(env.io)) catch {};
    }
    defer if (doctor_op_id) |oid| store.finishOp(&ctx.db, oid, .committed, null, commands.nowMs(env.io)) catch {};

    // 1. Reconcile recoverable (`pending` + `needs_doctor`) op_journal entries via typed per-OpType decoders.
    const ops = store.listRecoverableOps(a, &ctx.db, ctx.repo.repo_id) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to list recoverable op_journal entries", false, "");
    };
    defer store.freeRecords(store.OpJournalRecord, a, ops);

    var ops_found: usize = 0;
    for (ops) |op| {
        if (doctor_op_id) |did| if (std.mem.eql(u8, op.op_id, did)) continue;
        ops_found += 1;
        if (op.status == .pending and store.isOpHolderAlive(op.pid, op.pid_start_time_ms)) {
            live_pending_ops += 1;
            continue;
        }
        if (op.status == .needs_doctor and op.node_id != null and
            store.isOpHolderAlive(op.pid, op.pid_start_time_ms) and
            store.NodeLock.isLockedByAnotherReadOnly(env.io, ctx.locks_dir, op.node_id.?))
        {
            live_pending_ops += 1;
            continue;
        }
        appendFmt(a, &issues, "recoverable op {s} ({s}, step={s}, status={s}, pid={d})", .{
            op.op_id, op.op_type.dbName(), op.step, op.status.dbName(), op.pid,
        });
        if (!do_repair) continue;

        var nlock_opt: ?store.NodeLock = null;
        if (op.node_id) |nid| {
            nlock_opt = (store.NodeLock.tryAcquire(env.io, ctx.locks_dir, nid) catch null) orelse {
                if (store.isOpHolderAlive(op.pid, op.pid_start_time_ms)) live_pending_ops += 1;
                continue;
            };
        }
        defer if (nlock_opt) |*l| l.release();

        var fresh_op = reloadRecoverableOpById(a, &ctx.db, ctx.repo.repo_id, op.op_id) orelse {
            ops_found -= 1;
            continue;
        };
        defer fresh_op.deinit(a);
        if (fresh_op.status == .pending and store.isOpHolderAlive(fresh_op.pid, fresh_op.pid_start_time_ms)) {
            live_pending_ops += 1;
            continue;
        }

        if (fresh_op.status == .pending) {
            if (fresh_op.node_id) |nid| {
                const reclaimed = store.reclaimDeadPendingOp(a, &ctx.db, nid, commands.nowMs(env.io)) catch null;
                if (reclaimed) |rv| {
                    var r = rv;
                    r.deinit(a);
                    if (fresh_op.op_type == .create) {
                        store.ledger_trace.emitRepoPlaneEvent(a, .CrashPendingCreate, ctx.repo.repo_id, nid, null, &ctx.db, ctx.resDb());
                    } else if (fresh_op.op_type == .rm) {
                        store.ledger_trace.emitRepoPlaneEvent(a, .CrashPendingRm, ctx.repo.repo_id, nid, null, &ctx.db, ctx.resDb());
                    }
                } else continue;
            } else {
                store.markOpStatus(&ctx.db, fresh_op.op_id, .needs_doctor, "holder pid died before completion", commands.nowMs(env.io)) catch continue;
            }
        }

        var decoded_opt = cmd_ctx.decodeTypedOpPayload(a, fresh_op.op_type, fresh_op.step, fresh_op.payload_json);
        defer if (decoded_opt) |*d| d.deinit();

        var create_tok_opt: ?[]const u8 = null;
        const outcome: OpReconcileOutcome = if (decoded_opt) |*d| switch (d.value) {
            .create_clone_tree => |p| blk: {
                create_tok_opt = p.host_alloc_token;
                break :blk reconcileCreateOp(a, env, &ctx, &fresh_op, p.git_ref, p.host_alloc_token, &stuck_nodes_marked_corrupted, &just_marked_corrupted, &issues, &effects, &owned_strs);
            },
            .create_base_frozen => |p| blk: {
                create_tok_opt = p.host_alloc_token;
                break :blk reconcileCreateOp(a, env, &ctx, &fresh_op, p.git_ref, p.host_alloc_token, &stuck_nodes_marked_corrupted, &just_marked_corrupted, &issues, &effects, &owned_strs);
            },
            .snap_write => |p| reconcileSnapOp(a, env, &ctx, &fresh_op, p.seq, p.git_ref, p.expected_old_sha, null, p.parent_sha, p.pin_ref, p.pin_sha, p.message, &issues, &effects, &owned_strs),
            .snap_ref_written => |p| reconcileSnapOp(a, env, &ctx, &fresh_op, p.seq, p.git_ref, p.expected_old_sha, p.proposed_sha, p.parent_sha, p.pin_ref, p.pin_sha, p.message, &issues, &effects, &owned_strs),
            .restore => |p| reconcileRestoreOp(a, env, &ctx, &fresh_op, p, &cursor_next_promoted, &cursor_next_reclaimed, &issues, &effects, &owned_strs),
            .rm_deleting => |p| reconcileRmOp(a, env, &ctx, &fresh_op, p.host_alloc_token, p.discard_unexported, &deleting_nodes_finished, &effects, &owned_strs),
            .export_snapshot, .export_branch, .empty => .{},
        } else switch (fresh_op.op_type) {
            .create => reconcileCreateOp(a, env, &ctx, &fresh_op, null, null, &stuck_nodes_marked_corrupted, &just_marked_corrupted, &issues, &effects, &owned_strs),
            .rm => reconcileRmOp(a, env, &ctx, &fresh_op, null, false, &deleting_nodes_finished, &effects, &owned_strs),
            .snap => if (std.json.parseFromSlice(PartialSnapFallback, a, fresh_op.payload_json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null) |ps_val| blk: {
                var ps = ps_val;
                defer ps.deinit();
                break :blk reconcileSnapOp(a, env, &ctx, &fresh_op, ps.value.seq, ps.value.git_ref, ps.value.expected_old_sha, ps.value.proposed_sha, ps.value.parent_sha, ps.value.pin_ref, ps.value.pin_sha, ps.value.message, &issues, &effects, &owned_strs);
            } else if (isEmptyJsonObject(fresh_op.payload_json)) .{} else .{ .status = .needs_doctor, .msg = "malformed snap op payload" },
            else => if (isEmptyJsonObject(fresh_op.payload_json)) .{} else .{ .status = .needs_doctor, .msg = "malformed op payload" },
        };

        if (outcome.already_finished) {
            ops_reconciled += 1;
            continue;
        }
        store.markOpStatus(&ctx.db, fresh_op.op_id, outcome.status, outcome.msg, commands.nowMs(env.io)) catch {
            unrepaired_issues += 1;
            continue;
        };
        if (fresh_op.op_type == .create and outcome.status != .needs_doctor) {
            if (fresh_op.node_id) |nid| {
                store.ledger_trace.emitRepoPlaneEvent(a, .DoctorRepairCreate, ctx.repo.repo_id, nid, create_tok_opt, &ctx.db, ctx.resDb());
            }
        }
        if (outcome.status != .needs_doctor) ops_reconciled += 1 else unrepaired_issues += 1;
    }

    // 2. Scan stuck (`creating` / `deleting`) workspaces.
    const stuck = store.listStuckWorkspaces(a, &ctx.db, ctx.repo.repo_id) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to list stuck workspaces", false, "");
    };
    defer store.freeRecords(store.WorkspaceRecord, a, stuck);

    var stuck_step2_resolved: usize = 0;
    var live_stuck_nodes: usize = 0;
    for (stuck) |*sn| {
        if (store.getPendingOpForNode(a, &ctx.db, sn.node_id) catch null) |pv| {
            var p = pv;
            defer p.deinit(a);
            if (store.isOpHolderAlive(p.pid, p.pid_start_time_ms)) {
                live_stuck_nodes += 1;
                continue;
            }
        } else if (store.NodeLock.isLockedByAnotherReadOnly(env.io, ctx.locks_dir, sn.node_id)) {
            live_stuck_nodes += 1;
            continue;
        }
        appendFmt(a, &issues, "stuck workspace {s} ({s}, state={s})", .{ sn.name, sn.node_id, sn.state.asString() });
        if (!do_repair) continue;

        var nlock_opt = (store.NodeLock.tryAcquire(env.io, ctx.locks_dir, sn.node_id) catch null) orelse continue;
        defer nlock_opt.release();

        if (store.getPendingOpForNode(a, &ctx.db, sn.node_id) catch null) |pv| {
            var p = pv;
            defer p.deinit(a);
            if (store.isOpHolderAlive(p.pid, p.pid_start_time_ms)) {
                live_stuck_nodes += 1;
                continue;
            }
        }
        var fresh_sn = (store.getWorkspaceById(a, &ctx.db, sn.node_id) catch null) orelse {
            stuck_step2_resolved += 1;
            continue;
        };
        defer fresh_sn.deinit(a);
        commands.hydrateWs(a, ctx.repo_store, &fresh_sn);

        if (fresh_sn.state == .creating) {
            if (!releaseNodeResourcesBestEffort(env.io, &ctx, fresh_sn.node_id, fresh_sn.host_alloc_token)) {
                unrepaired_issues += 1;
                appendFmt(a, &issues, "failed releasing allocations for stuck creating workspace {s}", .{fresh_sn.name});
                continue;
            }
            if (git.formatBaseRef(a, fresh_sn.node_id)) |br| {
                defer a.free(br);
                _ = deleteRefIfMatches(a, env, &ctx, br, null, &effects, &owned_strs, true) catch {};
            } else |_| {}
            store.transitionWorkspaceState(&ctx.db, fresh_sn.node_id, .creating, .corrupted, commands.nowMs(env.io)) catch continue;
            stuck_nodes_marked_corrupted += 1;
            stuck_step2_resolved += 1;
            putStrSet(a, &just_marked_corrupted, fresh_sn.node_id);
        } else if (fresh_sn.state == .deleting) {
            if (finishDeletingWithEnv(a, env.io, &ctx, env.environ_map, &fresh_sn, null, null, false, &effects, &owned_strs)) {
                deleting_nodes_finished += 1;
                stuck_step2_resolved += 1;
            }
        } else {
            stuck_step2_resolved += 1;
        }
    }

    // 2b. Scan & clean orphan `cursor-next` refs on quiescent workspaces.
    if (store.listWorkspaces(a, &ctx.db, ctx.repo.repo_id)) |wss| {
        defer store.freeRecords(store.WorkspaceRecord, a, wss);
        for (wss) |w| {
            if (w.state != .ready) continue;
            const cnref = git.formatCursorNextRef(a, w.node_id) catch continue;
            defer a.free(cnref);
            if ((git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, cnref, env.environ_map) catch null) == null) continue;
            if (store.hasRecoverableOpForNode(&ctx.db, w.node_id) catch true) continue;

            appendFmt(a, &issues, "orphan cursor-next ref on workspace {s} ({s})", .{ w.name, w.node_id });
            if (!do_repair) {
                unrepaired_issues += 1;
                continue;
            }

            var nlock_opt = (store.NodeLock.tryAcquire(env.io, ctx.locks_dir, w.node_id) catch null) orelse {
                appendFmt(a, &warnings, "skipped orphan cursor-next cleanup for locked workspace {s} ({s})", .{ w.name, w.node_id });
                unrepaired_issues += 1;
                continue;
            };
            defer nlock_opt.release();

            if (store.hasRecoverableOpForNode(&ctx.db, w.node_id) catch true) {
                unrepaired_issues += 1;
                continue;
            }
            var fresh_ws = (store.getWorkspaceById(a, &ctx.db, w.node_id) catch null) orelse continue;
            defer fresh_ws.deinit(a);
            if (fresh_ws.state != .ready) continue;

            const cur_cn = (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, cnref, env.environ_map) catch null) orelse continue;
            const matches_db = if (git.parseShaHex(fresh_ws.cursor_commit_sha)) |db_sha| std.mem.eql(u8, &cur_cn, &db_sha) else false;

            var promoted_ok = true;
            if (matches_db) {
                const cref = git.formatCursorRef(a, fresh_ws.node_id) catch {
                    unrepaired_issues += 1;
                    continue;
                };
                defer a.free(cref);
                const cur_c_opt = git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, cref, env.environ_map) catch null;
                if (if (cur_c_opt) |cur_c| !std.mem.eql(u8, &cur_c, &cur_cn) else true) {
                    if (git.updateRefCas(a, env.io, ctx.repo.git_dir_path, cref, cur_cn, cur_c_opt orelse git.zero_sha, env.environ_map)) |_| {
                        cursor_next_promoted += 1;
                        recordRefWritten(a, &effects, &owned_strs, cref, if (cur_c_opt) |*oc| oc[0..] else null, &cur_cn, true);
                    } else |_| {
                        promoted_ok = false;
                        unrepaired_issues += 1;
                        appendFmt(a, &issues, "failed to promote cursor for orphan cursor-next on {s} ({s})", .{ fresh_ws.name, fresh_ws.node_id });
                    }
                }
            }
            if (promoted_ok) {
                if (git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, cnref, cur_cn, env.environ_map)) |_| {
                    cursor_next_reclaimed += 1;
                    recordRefDeleted(a, &effects, &owned_strs, cnref, &cur_cn, true);
                } else |_| {
                    unrepaired_issues += 1;
                    appendFmt(a, &issues, "failed to delete orphan cursor-next on {s} ({s})", .{ fresh_ws.name, fresh_ws.node_id });
                }
            }
        }
    } else |_| {}

    // 2c. Surface pre-existing `.corrupted` workspaces, clean up `.corrupted` ghost rows,
    // and release leaked `host_alloc_token`s belonging strictly to this repo's corrupted/aborted rows.
    {
        var active_non_corrupted_tokens = std.StringHashMap(void).init(a);
        defer cmd_ctx.freeStrSet(a, &active_non_corrupted_tokens);
        var remaining_corrupted_tokens = std.StringHashMap(void).init(a);
        defer cmd_ctx.freeStrSet(a, &remaining_corrupted_tokens);

        if (store.listWorkspaces(a, &ctx.db, ctx.repo.repo_id)) |wss| {
            defer store.freeRecords(store.WorkspaceRecord, a, wss);
            commands.hydrateWsSlice(a, ctx.repo_store, wss);
            for (wss) |w| {
                if (w.state != .corrupted) if (w.host_alloc_token) |tok| putStrSet(a, &active_non_corrupted_tokens, tok);
            }

            for (wss) |w| {
                if (w.state != .corrupted or just_marked_corrupted.contains(w.node_id)) continue;
                if (store.NodeLock.isLockedByAnotherReadOnly(env.io, ctx.locks_dir, w.node_id)) {
                    appendFmt(a, &warnings, "skipped corrupted workspace check for locked workspace {s} ({s})", .{ w.name, w.node_id });
                    continue;
                }

                const w_tok: []const u8 = w.host_alloc_token orelse w.node_id;
                const w_has_live_lease = commands.hasActiveBuildLeasesComposite(a, env.io, &ctx, w_tok, false) catch true;
                const work_exists = (Dir.cwd().statFile(env.io, w.work_path, .{ .follow_symlinks = false }) catch null) != null;
                const has_live_refs = hasAnyNodeRefs(a, env.io, ctx.repo.git_dir_path, w.node_id, env.environ_map);

                if (!work_exists and !has_live_refs) {
                    appendFmt(a, &issues, "corrupted ghost workspace {s} ({s})", .{ w.name, w.node_id });
                    if (!do_repair) {
                        unrepaired_issues += 1;
                        if (!w_has_live_lease) if (w.host_alloc_token) |tok| if (!active_non_corrupted_tokens.contains(tok)) putStrSet(a, &remaining_corrupted_tokens, tok);
                        continue;
                    }

                    var nlock_opt = (store.NodeLock.tryAcquire(env.io, ctx.locks_dir, w.node_id) catch null) orelse {
                        appendFmt(a, &warnings, "skipped corrupted ghost cleanup for locked workspace {s} ({s})", .{ w.name, w.node_id });
                        unrepaired_issues += 1;
                        continue;
                    };
                    defer nlock_opt.release();

                    if (store.hasRecoverableOpForNode(&ctx.db, w.node_id) catch true) {
                        unrepaired_issues += 1;
                        continue;
                    }
                    var fresh_w = (store.getWorkspaceById(a, &ctx.db, w.node_id) catch null) orelse continue;
                    defer fresh_w.deinit(a);
                    if (fresh_w.state != .corrupted) continue;
                    commands.hydrateWs(a, ctx.repo_store, &fresh_w);

                    const fresh_tok: []const u8 = fresh_w.host_alloc_token orelse fresh_w.node_id;
                    if (commands.hasActiveBuildLeasesComposite(a, env.io, &ctx, fresh_tok, true) catch true) {
                        appendFmt(a, &warnings, "skipped corrupted ghost cleanup for workspace {s} ({s}) with active build lease/lock", .{ fresh_w.name, fresh_w.node_id });
                        unrepaired_issues += 1;
                        continue;
                    }
                    if ((Dir.cwd().statFile(env.io, fresh_w.work_path, .{ .follow_symlinks = false }) catch null) != null or
                        hasAnyNodeRefs(a, env.io, ctx.repo.git_dir_path, fresh_w.node_id, env.environ_map))
                    {
                        unrepaired_issues += 1;
                        continue;
                    }
                    if (!releaseNodeResourcesBestEffort(env.io, &ctx, fresh_w.node_id, fresh_w.host_alloc_token)) {
                        unrepaired_issues += 1;
                        appendFmt(a, &issues, "failed releasing allocations for corrupted ghost workspace {s}", .{fresh_w.name});
                        continue;
                    }
                    commands.removeWorkspaceDirs(a, env.io, &ctx, fresh_w.node_id, &effects, &owned_strs) catch {};
                    bindings_cli.cleanupRuntimeNodeDir(a, env.io, ctx.repo_store, fresh_w.node_id);

                    const ghost_deleted = blk_del: {
                        ctx.db.beginImmediate() catch break :blk_del false;
                        var tx_ok = false;
                        defer if (!tx_ok) ctx.db.rollback();
                        store.deleteCorruptedGhostWorkspace(&ctx.db, fresh_w.node_id) catch break :blk_del false;
                        _ = store.releaseProjectAllocationsForNode(&ctx.db, fresh_w.node_id) catch break :blk_del false;
                        ctx.db.commit() catch break :blk_del false;
                        tx_ok = true;
                        break :blk_del true;
                    };
                    if (!ghost_deleted) {
                        unrepaired_issues += 1;
                        continue;
                    }
                    const nid_s = commands.ownStr(a, &owned_strs, fresh_w.node_id) catch "";
                    const name_s = commands.ownStr(a, &owned_strs, fresh_w.name) catch "";
                    effects.addWorkspaceMutated(a, .{ .node_id = nid_s, .name = name_s, .action = .deleted }) catch {};
                    effects.addFacet(a, .versioned) catch {};
                    effects.addFacet(a, .runtime) catch {};
                } else {
                    appendFmt(a, &issues, "corrupted workspace {s} ({s}); inspect and run `metafs rm`", .{ w.name, w.node_id });
                    unrepaired_issues += 1;
                    if (!w_has_live_lease) if (w.host_alloc_token) |tok| if (!active_non_corrupted_tokens.contains(tok)) putStrSet(a, &remaining_corrupted_tokens, tok);
                }
            }
        } else |_| {}

        if (store.listHostAllocations(a, ctx.resDb()) catch null) |host_rows| {
            defer store.freeRecords(store.HostAllocationRecord, a, host_rows);
            if (host_rows.len > 0) {
                var live_host_tokens = std.StringHashMap(void).init(a);
                defer live_host_tokens.deinit();
                for (host_rows) |hr| live_host_tokens.put(hr.owner_token, {}) catch {};

                var leaked_repo_tokens = std.StringHashMap(void).init(a);
                defer cmd_ctx.freeStrSet(a, &leaked_repo_tokens);

                var rem_it = remaining_corrupted_tokens.keyIterator();
                while (rem_it.next()) |tk_ptr| {
                    const tok = tk_ptr.*;
                    if (live_host_tokens.contains(tok) and !active_non_corrupted_tokens.contains(tok)) putStrSet(a, &leaked_repo_tokens, tok);
                }

                if (ctx.db.prepare("SELECT step, payload_json FROM op_journal WHERE repo_id = ? AND op_type = 'create' AND status = 'aborted';")) |stmt_val| {
                    var stmt = stmt_val;
                    defer stmt.deinit();
                    if (stmt.bindText(1, ctx.repo.repo_id)) |_| {
                        while (stmt.step() catch false) {
                            var dec = cmd_ctx.decodeTypedOpPayload(a, .create, stmt.columnText(0), stmt.columnText(1)) orelse continue;
                            defer dec.deinit();
                            const tok = switch (dec.value) {
                                .create_clone_tree => |p| p.host_alloc_token,
                                .create_base_frozen => |p| p.host_alloc_token,
                                else => continue,
                            };
                            if (live_host_tokens.contains(tok) and !active_non_corrupted_tokens.contains(tok)) putStrSet(a, &leaked_repo_tokens, tok);
                        }
                    } else |_| {}
                } else |_| {}

                var leak_it = leaked_repo_tokens.keyIterator();
                while (leak_it.next()) |tk_ptr| {
                    const tok = tk_ptr.*;
                    if (commands.hasActiveBuildLeasesComposite(a, env.io, &ctx, tok, do_repair) catch true) {
                        appendFmt(a, &warnings, "skipped leaked host resource release for owner_token={s} while build lease/lock is active", .{tok});
                        continue;
                    }
                    appendFmt(a, &issues, "leaked host resource allocation for corrupted/aborted create (owner_token={s})", .{tok});
                    if (!do_repair) {
                        unrepaired_issues += 1;
                    } else {
                        var tok_blocked = false;
                        var tok_lock_opt: ?store.NodeLock = null;
                        defer if (tok_lock_opt) |*tl| tl.release();
                        if (store.listWorkspaces(a, &ctx.db, ctx.repo.repo_id) catch null) |cur_wss| {
                            defer store.freeRecords(store.WorkspaceRecord, a, cur_wss);
                            for (cur_wss) |cw| {
                                const cwt = cw.host_alloc_token orelse continue;
                                if (!std.mem.eql(u8, cwt, tok)) continue;
                                if (cw.state != .corrupted) {
                                    tok_blocked = true;
                                    break;
                                }
                                if (tok_lock_opt == null) {
                                    tok_lock_opt = (store.NodeLock.tryAcquire(env.io, ctx.locks_dir, cw.node_id) catch null) orelse {
                                        tok_blocked = true;
                                        break;
                                    };
                                }
                            }
                        }
                        if (tok_blocked) {
                            unrepaired_issues += 1;
                        } else if (releaseHostAllocationsTx(env.io, &ctx, tok)) {
                            effects.addFacet(a, .runtime) catch {};
                        } else {
                            unrepaired_issues += 1;
                        }
                    }
                }
            }
        }
    }

    // 3. Scan & clean orphan `.work.tmp.*` dirs inside canonical `ws_root`.
    var temp_found: usize = 0;
    var temp_removed: usize = 0;
    if (commands.realPathOwned(a, env.io, ctx.repo.ws_root_path)) |canon_ws| {
        defer a.free(canon_ws);
        const tr = cmd_fs.scanOrCleanWorkTempDirs(a, env.io, canon_ws, ctx.locks_dir, commands.nowMs(env.io), do_repair, &issues, &warnings);
        temp_found = tr.found;
        temp_removed = tr.removed;
    } else |_| {}

    // 4. Detect & reclaim zombie `build_slot_leases` AND `resource_locks` across primary + repo-local ledgers via CompositeLeaseView.
    var zombie_slots_found: usize = 0;
    var zombie_slots_reclaimed: usize = 0;
    var zombie_locks_found: usize = 0;
    var zombie_locks_reclaimed: usize = 0;
    var any_live_res = false;
    {
        var host_zombie_slots = false;
        var local_zombie_slots = false;
        var host_zombie_locks = false;
        var local_zombie_locks = false;

        if (ctx.queryCompositeLeasesReadOnly(a) catch null) |view_val| {
            var view = view_val;
            defer view.deinit(a);
            for (view.leases) |s| {
                if (s.alive_status != .dead) {
                    any_live_res = true;
                } else {
                    zombie_slots_found += 1;
                    const is_local = s.ledger == .repo_local and ctx.hasDistinctLocalPeer();
                    if (is_local) local_zombie_slots = true else host_zombie_slots = true;
                    appendFmt(a, &issues, "zombie build slot {d} (ledger={s}, pid={d}, pgid={d}, owner_token={s})", .{
                        s.record.slot_id, if (is_local) "repo_local" else "primary", s.record.holder_pid, s.record.holder_pgid, s.record.owner_token orelse "-",
                    });
                }
            }
            for (view.resource_locks) |lr| {
                if (lr.alive_status != .dead) {
                    any_live_res = true;
                } else {
                    zombie_locks_found += 1;
                    const is_local = lr.ledger == .repo_local and ctx.hasDistinctLocalPeer();
                    if (is_local) local_zombie_locks = true else host_zombie_locks = true;
                    appendFmt(a, &issues, "zombie resource lock {d} '{s}' (ledger={s}, pid={d}, pgid={d}, owner_token={s})", .{
                        lr.record.lock_id, lr.record.resource_name, if (is_local) "repo_local" else "primary", lr.record.holder_pid, lr.record.holder_pgid, lr.record.owner_token orelse "-",
                    });
                }
            }
        }
        if (do_repair) {
            if (host_zombie_slots) {
                zombie_slots_reclaimed += @intCast(store.reclaimDeadBuildSlotsLocked(a, env.io, ctx.resDb(), ctx.res_locks_dir) catch 0);
            }
            if (local_zombie_slots) {
                zombie_slots_reclaimed += @intCast(store.reclaimDeadBuildSlotsLocked(a, env.io, &ctx.db, ctx.locks_dir) catch 0);
            }
            if (host_zombie_locks) {
                zombie_locks_reclaimed += @intCast(store.reclaimDeadResourceLocksLocked(a, env.io, ctx.resDb(), ctx.res_locks_dir) catch 0);
            }
            if (local_zombie_locks) {
                zombie_locks_reclaimed += @intCast(store.reclaimDeadResourceLocksLocked(a, env.io, &ctx.db, ctx.locks_dir) catch 0);
            }
        }
    }

    // 4b. Scan & clean orphan `.metafs/warm/` staging dirs and `*.metafs-seed.*` dirs.
    {
        const warm_dir_specs = [_]struct { sub: []const u8, p1: []const u8, p2: []const u8 }{
            .{ .sub = "warm", .p1 = ".tmp-stage-", .p2 = ".tmp-stage-" },
            .{ .sub = "warm/dirs", .p1 = ".tmp-", .p2 = ".old-" },
        };
        for (warm_dir_specs) |spec| {
            const scan_path = Dir.path.join(a, &.{ ctx.repo_store, spec.sub }) catch continue;
            defer a.free(scan_path);
            var sd = Dir.cwd().openDir(env.io, scan_path, .{ .iterate = true, .follow_symlinks = false }) catch continue;
            defer sd.close(env.io);
            const canon_scan = commands.realPathOwned(a, env.io, scan_path) catch continue;
            defer a.free(canon_scan);
            var it = sd.iterate();
            while (it.next(env.io) catch null) |entry| {
                if (!std.mem.startsWith(u8, entry.name, spec.p1) and !std.mem.startsWith(u8, entry.name, spec.p2)) continue;
                if (warm_cache.extractEmbeddedPid(entry.name)) |pid| {
                    if (store.isProcessAlive(pid, 0)) continue;
                } else if (any_live_res) continue;
                temp_found += 1;
                appendFmt(a, &issues, "orphan warm staging dir: {s}/{s}", .{ spec.sub, entry.name });
                if (do_repair) if (cow.removeSubtree(canon_scan, entry.name)) |_| {
                    temp_removed += 1;
                } else |_| {};
            }
        }

        var host_cfg_opt = exec_env.loadMetafsConfig(a, env.io, ctx.repo.host_root_path, null) catch null;
        defer if (host_cfg_opt) |*hc| hc.deinit();

        for ([_][]const u8{ "zig-warm-cache", "rust-warm-target" }) |legacy_name| {
            const legacy_p = Dir.path.join(a, &.{ ctx.repo_store, "warm", legacy_name }) catch continue;
            defer a.free(legacy_p);
            if (Dir.cwd().statFile(env.io, legacy_p, .{ .follow_symlinks = false })) |_| {
                appendFmt(a, &warnings, "legacy v1 warm cache '{s}' found; run `metafs sys gc --purge-warm-cache` to reclaim disk space", .{legacy_name});
            } else |_| {}
        }
        if (host_cfg_opt == null) {
            if (exec_env.decodeStringListJson(a, ctx.repo.default_adapters_json) catch null) |legacy_adapters| {
                defer exec_env.freeStringList(a, legacy_adapters);
                if (legacy_adapters.len > 0) {
                    appendFmt(a, &warnings, "legacy v1 repo default_adapters are ignored in v2; declare exclude_dirs / warm_dirs in .metafs.json or .metafs/config.json", .{});
                }
            }
        }

        if (store.listWorkspaces(a, &ctx.db, ctx.repo.repo_id) catch null) |wss| {
            defer store.freeRecords(store.WorkspaceRecord, a, wss);
            for (wss) |*w| {
                commands.hydrateWs(a, ctx.repo_store, w);
                const canon_work = commands.realPathOwned(a, env.io, w.work_path) catch continue;
                defer a.free(canon_work);
                var parents: std.ArrayList([]u8) = .empty;
                defer commands.freeOwnedStrs(a, &parents);
                if (a.dupe(u8, canon_work)) |wp| parents.append(a, wp) catch a.free(wp) else |_| {}
                if (host_cfg_opt) |hc| appendWarmDirsParents(a, canon_work, hc.value.warm_dirs, &parents);
                if (exec_env.decodeNodeEffectiveConfig(a, w.metadata_json) catch null) |node_cfg_val| {
                    var node_cfg = node_cfg_val;
                    defer node_cfg.deinit();
                    appendWarmDirsParents(a, canon_work, node_cfg.value.warm_dirs, &parents);
                }
                var seen_parents: std.ArrayList([]u8) = .empty;
                defer commands.freeOwnedStrs(a, &seen_parents);
                for (parents.items) |pdir| {
                    const canon_pdir = commands.realPathOwned(a, env.io, pdir) catch continue;
                    defer a.free(canon_pdir);
                    if (!cmd_fs.isPathSameOrInside(canon_pdir, canon_work)) continue;
                    var dup_parent = false;
                    for (seen_parents.items) |sp| if (std.mem.eql(u8, sp, canon_pdir)) {
                        dup_parent = true;
                        break;
                    };
                    if (dup_parent) continue;
                    if (a.dupe(u8, canon_pdir)) |sp_dup| seen_parents.append(a, sp_dup) catch a.free(sp_dup) else |_| {}
                    var pd = Dir.cwd().openDir(env.io, canon_pdir, .{ .iterate = true, .follow_symlinks = false }) catch continue;
                    defer pd.close(env.io);
                    var pit = pd.iterate();
                    while (pit.next(env.io) catch null) |pe| {
                        if (std.mem.indexOf(u8, pe.name, ".metafs-seed.") == null) continue;
                        if (warm_cache.extractEmbeddedPid(pe.name)) |pid| {
                            if (store.isProcessAlive(pid, 0)) continue;
                        } else if (any_live_res) continue;
                        temp_found += 1;
                        appendFmt(a, &issues, "orphan warm seed temp dir: {s}/{s}", .{ canon_pdir, pe.name });
                        if (do_repair) if (cow.removeSubtree(canon_pdir, pe.name)) |_| {
                            temp_removed += 1;
                        } else |_| {};
                    }
                }
            }
        }
    }

    // 5. Check & repair macOS Spotlight `.metadata_never_index`.
    var spotlight_missing: usize = 0;
    var spotlight_repaired: usize = 0;
    if (builtin.os.tag == .macos) {
        checkOrRepairSpotlightMarker(a, env.io, ctx.repo.ws_root_path, do_repair, &issues, &spotlight_missing, &spotlight_repaired);
        if (store.listWorkspaces(a, &ctx.db, ctx.repo.repo_id)) |wss| {
            defer store.freeRecords(store.WorkspaceRecord, a, wss);
            commands.hydrateWsSlice(a, ctx.repo_store, wss);
            for (wss) |w| {
                if (w.state != .ready) continue;
                const nd = Dir.path.dirname(w.work_path) orelse continue;
                checkOrRepairSpotlightMarker(a, env.io, nd, do_repair, &issues, &spotlight_missing, &spotlight_repaired);
            }
        } else |_| {}
    }

    // 5b. Verify & repair local `.metafs/` two-layer Git barrier + `<common_git_dir>/info/exclude`,
    // and refresh `ro-gitdir` / relocated `bindings.{json,env}` on ready workspaces.
    var barrier_missing: usize = 0;
    var barrier_repaired: usize = 0;
    {
        const common_git_dir = git.resolveCommonGitDir(a, env.io, ctx.repo.git_dir_path, env.environ_map) catch (a.dupe(u8, ctx.repo.git_dir_path) catch "");
        defer if (common_git_dir.len > 0) a.free(common_git_dir);
        if (common_git_dir.len > 0 and !barrier.verifyLocalMetafsBarrier(a, env.io, common_git_dir, ctx.repo_store, ctx.repo.ws_root_path)) {
            barrier_missing += 1;
            appendFmt(a, &issues, "local .metafs Git barrier or info/exclude incomplete", .{});
            if (do_repair) {
                if (barrier.ensureLocalMetafsBarrierAndHygiene(a, env.io, common_git_dir, ctx.repo_store, ctx.repo.ws_root_path)) |_| {
                    barrier_repaired += 1;
                    effects.addFacet(a, .runtime) catch {};
                } else |err| {
                    unrepaired_issues += 1;
                    appendFmt(a, &issues, "failed to repair local .metafs Git barrier: {s}", .{@errorName(err)});
                }
            }
        }
        if (do_repair) {
            if (store.listWorkspaces(a, &ctx.db, ctx.repo.repo_id)) |wss| {
                defer store.freeRecords(store.WorkspaceRecord, a, wss);
                commands.hydrateWsSlice(a, ctx.repo_store, wss);
                for (wss) |*w| {
                    if (w.state != .ready) continue;
                    var nlock_opt = (store.NodeLock.tryAcquire(env.io, ctx.locks_dir, w.node_id) catch null) orelse continue;
                    defer nlock_opt.release();
                    if (commands.refreshRoGitDirLocked(a, env.io, &ctx, w, env.environ_map, &effects, &owned_strs, &warnings)) |ro| a.free(ro);
                    if (exec_env.decodeNodeEffectiveConfig(a, w.metadata_json) catch null) |pm_val| {
                        var pm = pm_val;
                        defer pm.deinit();
                        if (pm.value.bindings_frozen) |*frozen| {
                            if (bindings_cli.refreshBindingsForRelocatedRepo(a, env.io, ctx.repo_store, w.node_id, frozen)) |rb_val| {
                                var rb = rb_val;
                                defer rb.deinit(a);
                                if (rb.relocated) effects.addFacet(a, .binding_files) catch {};
                            } else |_| {}
                        }
                    }
                }
            } else |_| {}
        }
    }

    // 6. Git-SoT `--rebuild-cache` (one NodeLock at a time; RFC §2.6).
    if (args.rebuild_cache) {
        if (store.listWorkspaces(a, &ctx.db, ctx.repo.repo_id)) |wss| {
            defer store.freeRecords(store.WorkspaceRecord, a, wss);
            for (wss) |w| {
                var nlock_opt: ?store.NodeLock = null;
                defer if (nlock_opt) |*l| l.release();
                if (env.dry_run) {
                    if (store.NodeLock.isLockedByAnotherReadOnly(env.io, ctx.locks_dir, w.node_id)) {
                        appendFmt(a, &warnings, "skipped --rebuild-cache for locked workspace {s} ({s})", .{ w.name, w.node_id });
                        continue;
                    }
                } else {
                    nlock_opt = (store.NodeLock.tryAcquire(env.io, ctx.locks_dir, w.node_id) catch null) orelse {
                        appendFmt(a, &warnings, "skipped --rebuild-cache for locked workspace {s} ({s})", .{ w.name, w.node_id });
                        continue;
                    };
                }

                const existing_cache = store.listSnapshotCache(a, &ctx.db, w.node_id) catch |err| {
                    appendFmt(a, &issues, "failed to load existing snapshot_cache for {s}: {s}", .{ w.node_id, @errorName(err) });
                    unrepaired_issues += 1;
                    continue;
                };
                defer store.freeRecords(store.SnapshotCacheRecord, a, existing_cache);

                var legacy_shas: std.ArrayList([40]u8) = .empty;
                defer legacy_shas.deinit(a);
                for (existing_cache) |row| {
                    if (git.parseShaHex(row.git_commit_sha)) |sha| legacy_shas.append(a, sha) catch {};
                }

                var rebuilt = git.refs.walkOwnedCommitsForRebuildWithLegacy(a, env.io, ctx.repo.git_dir_path, w.node_id, legacy_shas.items, env.environ_map) catch |err| {
                    appendFmt(a, &issues, "cache rebuild failed for {s}: {s}", .{ w.node_id, @errorName(err) });
                    unrepaired_issues += 1;
                    continue;
                };
                defer rebuilt.deinit(a);

                if (rebuilt.missing_base) {
                    appendFmt(a, &issues, "MISSING_BASE for workspace {s} ({s})", .{ w.name, w.node_id });
                    unrepaired_issues += 1;
                    if (!env.dry_run and w.state == .ready) {
                        if (store.transitionWorkspaceState(&ctx.db, w.node_id, .ready, .corrupted, commands.nowMs(env.io))) |_| {
                            stuck_nodes_marked_corrupted += 1;
                        } else |_| {}
                    }
                }
                if (rebuilt.has_stale_cursor_next) {
                    appendFmt(a, &issues, "stale cursor-next ref on workspace {s} ({s})", .{ w.name, w.node_id });
                    unrepaired_issues += 1;
                }
                for (rebuilt.warnings) |rw| {
                    if (std.mem.indexOf(u8, rw, "CACHE_TRAILER_MISMATCH") != null) appendFmt(a, &cache_trailer_mismatches, "{s}: {s}", .{ w.node_id, rw });
                    if (std.mem.indexOf(u8, rw, "DUPLICATE_SEQ_CONFLICT") != null) appendFmt(a, &duplicate_seq_conflicts, "{s}: {s}", .{ w.node_id, rw });
                    appendFmt(a, &warnings, "{s}: {s}", .{ w.node_id, rw });
                }
                if (rebuilt.duplicate_seq_conflict) {
                    appendFmt(a, &issues, "DUPLICATE_SEQ_CONFLICT for workspace {s} ({s}); skipping cache overwrite", .{ w.name, w.node_id });
                    unrepaired_issues += 1;
                    continue;
                }

                var inserts: std.ArrayList(store.SnapshotCacheInsert) = .empty;
                defer inserts.deinit(a);
                var seen_shas: std.AutoHashMapUnmanaged([40]u8, void) = .empty;
                defer seen_shas.deinit(a);
                var seen_seqs: std.AutoHashMapUnmanaged(i64, void) = .empty;
                defer seen_seqs.deinit(a);
                var build_failed = false;

                const pushIns = struct {
                    fn add(alloc: std.mem.Allocator, list: *std.ArrayList(store.SnapshotCacheInsert), shas: *std.AutoHashMapUnmanaged([40]u8, void), seqs: *std.AutoHashMapUnmanaged(i64, void), sha: [40]u8, row: store.SnapshotCacheInsert) bool {
                        list.append(alloc, row) catch return false;
                        shas.put(alloc, sha, {}) catch return false;
                        seqs.put(alloc, row.seq, {}) catch return false;
                        return true;
                    }
                }.add;

                for (rebuilt.snapshots) |*s| {
                    if (!pushIns(a, &inserts, &seen_shas, &seen_seqs, s.sha, .{ .node_id = w.node_id, .seq = @intCast(s.seq), .git_commit_sha = &s.sha, .kind = if (s.kind == .base) .base else .snap, .parent_commit_sha = if (s.parent_sha) |*ps| ps[0..] else null, .message = s.message, .files_changed = 0, .born_dirty = s.born_dirty, .created_at_ms = s.created_at_ms })) {
                        build_failed = true;
                        break;
                    }
                }

                var legacy_seq_conflict = false;
                if (!build_failed) {
                    for (rebuilt.legacy_preserved_shas) |lsha| {
                        if (seen_shas.contains(lsha)) continue;
                        var matched_row: ?*const store.SnapshotCacheRecord = null;
                        for (existing_cache) |*row| if (git.parseShaHex(row.git_commit_sha)) |rsha| if (std.mem.eql(u8, &rsha, &lsha)) {
                            matched_row = row;
                            break;
                        };
                        const row = matched_row orelse continue;
                        if (seen_seqs.contains(row.seq)) {
                            legacy_seq_conflict = true;
                            appendFmt(a, &duplicate_seq_conflicts, "{s}: DUPLICATE_SEQ_CONFLICT legacy seq {d} sha {s}", .{ w.node_id, row.seq, row.git_commit_sha });
                            appendFmt(a, &issues, "DUPLICATE_SEQ_CONFLICT for workspace {s} ({s}); skipping cache overwrite", .{ w.name, w.node_id });
                            break;
                        }
                        if (!pushIns(a, &inserts, &seen_shas, &seen_seqs, lsha, .{ .node_id = w.node_id, .seq = row.seq, .git_commit_sha = row.git_commit_sha, .kind = row.kind, .parent_commit_sha = row.parent_commit_sha, .message = row.message, .files_changed = row.files_changed, .born_dirty = row.born_dirty, .created_at_ms = row.created_at_ms })) {
                            build_failed = true;
                            break;
                        }
                    }
                }
                if (legacy_seq_conflict) {
                    unrepaired_issues += 1;
                    continue;
                }
                if (build_failed) {
                    appendFmt(a, &issues, "out of memory rebuilding snapshot_cache for {s}", .{w.node_id});
                    unrepaired_issues += 1;
                    continue;
                }

                if (!env.dry_run) {
                    store.replaceSnapshotCacheForNode(&ctx.db, w.node_id, inserts.items) catch |err| {
                        appendFmt(a, &issues, "replaceSnapshotCacheForNode failed for {s}: {s}", .{ w.node_id, @errorName(err) });
                        unrepaired_issues += 1;
                        continue;
                    };
                    core.rv.hit(.doctor_rebuild_cache_from_git);
                }
                cache_nodes_rebuilt += 1;
                cache_rows_rebuilt += inserts.items.len;
            }
        } else |_| {}
    }

    const healthy = unrepaired_issues == 0 and
        duplicate_seq_conflicts.items.len == 0 and
        cache_trailer_mismatches.items.len == 0 and
        ((!do_repair and issues.items.len == 0) or (do_repair and
            ops_reconciled + live_pending_ops == ops_found and
            stuck_step2_resolved + live_stuck_nodes == stuck.len and
            temp_removed == temp_found and
            zombie_slots_reclaimed == zombie_slots_found and
            zombie_locks_reclaimed == zombie_locks_found and
            spotlight_repaired == spotlight_missing and
            barrier_repaired == barrier_missing));

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, doctor_op_id, env.dry_run, .{ .healthy = healthy, .repair = args.repair, .rebuild_cache = args.rebuild_cache, .live_pending_ops = live_pending_ops, .ops_found = ops_found, .ops_reconciled = ops_reconciled, .cursor_next_reclaimed = cursor_next_reclaimed, .cursor_next_promoted = cursor_next_promoted, .stuck_nodes_found = stuck.len, .stuck_nodes_marked_corrupted = stuck_nodes_marked_corrupted, .deleting_nodes_finished = deleting_nodes_finished, .orphan_temp_dirs_found = temp_found, .orphan_temp_dirs_removed = temp_removed, .zombie_slots_found = zombie_slots_found, .zombie_slots_reclaimed = zombie_slots_reclaimed, .zombie_locks_found = zombie_locks_found, .zombie_locks_reclaimed = zombie_locks_reclaimed, .spotlight_markers_missing = spotlight_missing, .spotlight_markers_repaired = spotlight_repaired, .cache_nodes_rebuilt = cache_nodes_rebuilt, .cache_rows_rebuilt = cache_rows_rebuilt, .cache_trailer_mismatches = cache_trailer_mismatches.items, .duplicate_seq_conflicts = duplicate_seq_conflicts.items, .issues = issues.items }, effects.build(), warnings.items);
    }

    for (warnings.items) |w| env.stderr.print("warning: {s}\n", .{w}) catch {};
    env.stdout.print("sys doctor (repair={}, rebuild_cache={}, dry_run={}): healthy={} ops={d}/{d} stuck={d} deleting_done={d} cache_rebuilt={d}({d})\n", .{
        args.repair, args.rebuild_cache, env.dry_run, healthy, ops_reconciled, ops.len, stuck.len, deleting_nodes_finished, cache_nodes_rebuilt, cache_rows_rebuilt,
    }) catch return .general_error;
    for (issues.items) |msg| env.stdout.print("  - {s}\n", .{msg}) catch return .general_error;
    return .ok;
}

fn emitRevokeOutcome(
    a: std.mem.Allocator,
    env: commands.ExecEnv,
    t_cmd: []const u8,
    op_id: ?[]const u8,
    dry_run: bool,
    id: i64,
    res_name_opt: ?[]const u8,
    owner_token: ?[]const u8,
    holder_pid: i64,
    holder_pgid: i64,
    alive_str: []const u8,
    effects: *core.EffectsBuilder,
    warnings: *std.ArrayList([]u8),
) core.ExitCode {
    if (res_name_opt) |rname| {
        if (dry_run) {
            appendFmt(a, warnings, "AUDIT (dry-run): would force-revoke resource lock {d} '{s}' (owner_token={s}, pid={d}, pgid={d}, alive_status={s}, ack_unsafe=true)", .{ id, rname, owner_token orelse "-", holder_pid, holder_pgid, alive_str });
        } else {
            appendFmt(a, warnings, "AUDIT: force-revoked resource lock {d} '{s}' (owner_token={s}, pid={d}, pgid={d}, alive_status={s}, ack_unsafe=true); revoking a live lock may race with running commands", .{ id, rname, owner_token orelse "-", holder_pid, holder_pgid, alive_str });
        }
        effects.addFacet(a, .runtime) catch {};
        if (env.json) return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id, dry_run, .{ .lock_id = id, .resource_name = rname, .owner_token = owner_token, .holder_pid = holder_pid, .holder_pgid = holder_pgid, .alive_status = alive_str, .lease_revoked = !dry_run }, effects.build(), warnings.items);
        if (!dry_run) for (warnings.items) |w| env.stderr.print("warning: {s}\n", .{w}) catch {};
        env.stdout.print("{s} lock:{d} (resource={s}, alive_status={s})\n", .{ if (dry_run) "dry-run sys lease revoke" else "revoked", id, rname, alive_str }) catch return .general_error;
        return .ok;
    }
    if (dry_run) {
        appendFmt(a, warnings, "AUDIT (dry-run): would force-revoke build slot lease {d} (owner_token={s}, pid={d}, pgid={d}, alive_status={s}, ack_unsafe=true)", .{ id, owner_token orelse "-", holder_pid, holder_pgid, alive_str });
    } else {
        appendFmt(a, warnings, "AUDIT: force-revoked build slot lease {d} (owner_token={s}, pid={d}, pgid={d}, alive_status={s}, ack_unsafe=true); revoking a live lease may race with running builds", .{ id, owner_token orelse "-", holder_pid, holder_pgid, alive_str });
    }
    effects.addFacet(a, .runtime) catch {};
    if (env.json) return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id, dry_run, .{ .slot_id = id, .owner_token = owner_token, .holder_pid = holder_pid, .holder_pgid = holder_pgid, .alive_status = alive_str, .lease_revoked = !dry_run }, effects.build(), warnings.items);
    if (!dry_run) for (warnings.items) |w| env.stderr.print("warning: {s}\n", .{w}) catch {};
    env.stdout.print("{s} {d} (alive_status={s})\n", .{ if (dry_run) "dry-run sys lease revoke" else "revoked lease", id, alive_str }) catch return .general_error;
    return .ok;
}

pub fn cmdLeaseRevoke(env: commands.ExecEnv, args: args_mod.LeaseRevokeArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys lease revoke";

    if (!args.ack_unsafe) {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, null, env.dry_run, "ACK_UNSAFE_REQUIRED", "refusing `sys lease revoke` without --ack-unsafe", false, "inspect `metafs leases` first, then pass --ack-unsafe", &.{});
    }

    var ctx = switch (commands.openRepoContextWithMode(env, t_cmd, if (env.dry_run) .auto_read_only else .auto)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var warnings: std.ArrayList([]u8) = .empty;
    defer commands.freeOwnedStrs(a, &warnings);
    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);

    if (env.dry_run) {
        var view = ctx.queryCompositeLeasesReadOnly(a) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, true, "DB_QUERY_FAILED", "failed to list active leases/locks", false, "run `metafs leases`");
        };
        defer view.deinit(a);
        if (args.is_resource_lock) {
            for (view.resource_locks) |item| if (item.record.lock_id == args.slot_id) {
                const r = item.record;
                return emitRevokeOutcome(a, env, t_cmd, null, true, r.lock_id, r.resource_name, r.owner_token, r.holder_pid, r.holder_pgid, item.alive_status.asString(), &effects, &warnings);
            };
            return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, null, true, "LOCK_NOT_FOUND", "resource lock not found", false, "run `metafs leases`", &.{});
        }
        for (view.leases) |item| if (item.record.slot_id == args.slot_id) {
            const r = item.record;
            return emitRevokeOutcome(a, env, t_cmd, null, true, r.slot_id, null, r.owner_token, r.holder_pid, r.holder_pgid, item.alive_status.asString(), &effects, &warnings);
        };
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, null, true, "LEASE_NOT_FOUND", "build slot lease not found", false, "run `metafs leases`", &.{});
    }

    const op_id = store.generateId(a, "op", env.io) catch return .general_error;
    defer a.free(op_id);
    store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, null, .doctor, .revoke_lease, "{}", commands.currentPid(), commands.nowMs(env.io)) catch {};
    var op_done = false;
    defer if (!op_done) store.finishOp(&ctx.db, op_id, .aborted, if (args.is_resource_lock) "resource lock revoke failed" else "lease revoke failed", commands.nowMs(env.io)) catch {};

    if (args.is_resource_lock) {
        var revoked_opt = store.revokeResourceLock(a, env.io, ctx.resDb(), ctx.res_locks_dir, args.slot_id) catch {
            return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, op_id, false, "DB_QUERY_FAILED", "failed to revoke resource lock", true, "retry", &.{});
        };
        if (revoked_opt == null and ctx.hasDistinctLocalPeer()) {
            revoked_opt = store.revokeResourceLock(a, env.io, &ctx.db, ctx.locks_dir, args.slot_id) catch {
                return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, op_id, false, "DB_QUERY_FAILED", "failed to revoke resource lock", true, "retry", &.{});
            };
        }
        var rec = revoked_opt orelse return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, op_id, false, "LOCK_NOT_FOUND", "resource lock not found", false, "run `metafs leases`", &.{});
        defer rec.deinit(a);
        store.finishOp(&ctx.db, op_id, .committed, null, commands.nowMs(env.io)) catch {};
        op_done = true;
        const alive = store.classifyLeaseLiveness(rec.holder_pid, rec.pid_start_time_ms, rec.holder_pgid, rec.pgid_start_time_ms).asString();
        return emitRevokeOutcome(a, env, t_cmd, op_id, false, rec.lock_id, rec.resource_name, rec.owner_token, rec.holder_pid, rec.holder_pgid, alive, &effects, &warnings);
    }

    var revoked_opt = store.revokeBuildSlotLocked(a, env.io, ctx.resDb(), ctx.res_locks_dir, args.slot_id) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, op_id, false, "DB_QUERY_FAILED", "failed to revoke build slot lease", true, "retry", &.{});
    };
    if (revoked_opt == null and ctx.hasDistinctLocalPeer()) {
        revoked_opt = store.revokeBuildSlotLocked(a, env.io, &ctx.db, ctx.locks_dir, args.slot_id) catch {
            return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, op_id, false, "DB_QUERY_FAILED", "failed to revoke build slot lease", true, "retry", &.{});
        };
    }
    var rec = revoked_opt orelse return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, op_id, false, "LEASE_NOT_FOUND", "build slot lease not found", false, "run `metafs leases`", &.{});
    defer rec.deinit(a);
    store.finishOp(&ctx.db, op_id, .committed, null, commands.nowMs(env.io)) catch {};
    op_done = true;
    const alive = store.classifyLeaseLiveness(rec.holder_pid, rec.pid_start_time_ms, rec.holder_pgid, rec.pgid_start_time_ms).asString();
    return emitRevokeOutcome(a, env, t_cmd, op_id, false, rec.slot_id, null, rec.owner_token, rec.holder_pid, rec.holder_pgid, alive, &effects, &warnings);
}
