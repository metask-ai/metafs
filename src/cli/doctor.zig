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
const exec_env = @import("exec_env.zig");
const warm_cache = @import("warm_cache.zig");

const Io = std.Io;
const Dir = Io.Dir;

const DoctorOpPayload = struct {
    seq: ?u64 = null,
    git_ref: ?[]const u8 = null,
    expected_old_sha: ?[]const u8 = null,
    proposed_sha: ?[]const u8 = null,
    parent_sha: ?[]const u8 = null,
    pin_ref: ?[]const u8 = null,
    pin_sha: ?[]const u8 = null,
    cursor_ref: ?[]const u8 = null,
    cursor_next_ref: ?[]const u8 = null,
    old_sha: ?[]const u8 = null,
    new_sha: ?[]const u8 = null,
    external: ?bool = null,
    message: ?[]const u8 = null,
    discard_unexported: ?bool = null,
    host_alloc_token: ?[]const u8 = null,
};

fn appendFmt(
    allocator: std.mem.Allocator,
    list: *std.ArrayList([]u8),
    comptime fmt: []const u8,
    args: anytype,
) void {
    const msg = std.fmt.allocPrint(allocator, fmt, args) catch return;
    list.append(allocator, msg) catch allocator.free(msg);
}

fn isValidMetafsRef(ref_name: []const u8) bool {
    return ref_name.len > "refs/metafs/".len and
        std.mem.startsWith(u8, ref_name, "refs/metafs/") and
        !std.mem.startsWith(u8, ref_name, "-") and
        std.mem.indexOfScalar(u8, ref_name, 0) == null;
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

fn scanAndRepairTempDirs(
    allocator: std.mem.Allocator,
    io: Io,
    canon_ws_root: []const u8,
    locks_dir: []const u8,
    now_ms: i64,
    repair: bool,
    issues: *std.ArrayList([]u8),
    warnings: *std.ArrayList([]u8),
) struct { found: usize, removed: usize } {
    var found: usize = 0;
    var removed: usize = 0;
    const root_temp_min_age_ms: i64 = 3_600_000;

    var root_dir = Dir.cwd().openDir(io, canon_ws_root, .{ .iterate = true, .follow_symlinks = false }) catch return .{ .found = 0, .removed = 0 };
    defer root_dir.close(io);

    var root_it = root_dir.iterate();
    while (root_it.next(io) catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".work.tmp.")) {
            const st = root_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            const mtime_ms: i64 = st.mtime.toMilliseconds();
            const age_ms = std.math.sub(i64, now_ms, mtime_ms) catch continue;
            if (age_ms < root_temp_min_age_ms) continue;
            found += 1;
            appendFmt(allocator, issues, "orphan temp dir: {s}", .{entry.name});
            if (repair) {
                cow.removeSubtree(canon_ws_root, entry.name) catch continue;
                removed += 1;
            }
            continue;
        }
        if (entry.kind != .directory) continue;
        var sub_dir = root_dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer sub_dir.close(io);

        var temp_names: std.ArrayList([]u8) = .empty;
        defer {
            for (temp_names.items) |nm| allocator.free(nm);
            temp_names.deinit(allocator);
        }
        var sub_it = sub_dir.iterate();
        while (sub_it.next(io) catch null) |sub_entry| {
            if (!std.mem.startsWith(u8, sub_entry.name, ".work.tmp.")) continue;
            const dup = allocator.dupe(u8, sub_entry.name) catch continue;
            temp_names.append(allocator, dup) catch allocator.free(dup);
        }
        if (temp_names.items.len == 0) continue;

        var nlock_opt: ?store.NodeLock = null;
        defer if (nlock_opt) |*l| l.release();

        if (!repair) {
            if (store.NodeLock.isLockedByAnotherReadOnly(io, locks_dir, entry.name)) {
                appendFmt(allocator, warnings, "skipped temp dir scan for locked workspace {s}", .{entry.name});
                continue;
            }
        } else {
            nlock_opt = (store.NodeLock.tryAcquire(io, locks_dir, entry.name) catch {
                appendFmt(allocator, warnings, "skipped temp dir scan for locked workspace {s}", .{entry.name});
                continue;
            }) orelse {
                appendFmt(allocator, warnings, "skipped temp dir scan for locked workspace {s}", .{entry.name});
                continue;
            };
        }

        for (temp_names.items) |tname| {
            const rel = std.fmt.allocPrint(allocator, "{s}/{s}", .{ entry.name, tname }) catch continue;
            defer allocator.free(rel);
            found += 1;
            appendFmt(allocator, issues, "orphan temp dir: {s}", .{rel});
            if (repair) {
                cow.removeSubtree(canon_ws_root, rel) catch continue;
                removed += 1;
            }
        }
    }

    return .{ .found = found, .removed = removed };
}

fn releaseHostAllocationsTx(
    io: Io,
    ctx: *commands.RepoCtx,
    token_opt: ?[]const u8,
) bool {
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

fn releaseNodeResourcesBestEffort(
    io: Io,
    ctx: *commands.RepoCtx,
    node_id: []const u8,
    token_opt: ?[]const u8,
) bool {
    const host_ok = releaseHostAllocationsTx(io, ctx, token_opt);
    _ = store.releaseProjectAllocationsForNode(&ctx.db, node_id) catch return false;
    return host_ok;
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
        .deleted_at_ms = now,
        .deleted_by_op_id = op_id_opt,
    }) catch return false;
    _ = store.releaseProjectAllocationsForNode(&ctx.db, ws.node_id) catch return false;
    if (op_id_opt) |oid| {
        store.finishOp(&ctx.db, oid, .committed, null, now) catch {};
    }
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
    defer {
        for (issues.items) |s| a.free(s);
        issues.deinit(a);
    }
    var warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (warnings.items) |s| a.free(s);
        warnings.deinit(a);
    }
    var cache_trailer_mismatches: std.ArrayList([]u8) = .empty;
    defer {
        for (cache_trailer_mismatches.items) |s| a.free(s);
        cache_trailer_mismatches.deinit(a);
    }
    var duplicate_seq_conflicts: std.ArrayList([]u8) = .empty;
    defer {
        for (duplicate_seq_conflicts.items) |s| a.free(s);
        duplicate_seq_conflicts.deinit(a);
    }
    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer commands.freeOwnedStrs(a, &owned_strs);
    var just_marked_corrupted = std.StringHashMap(void).init(a);
    defer {
        var it = just_marked_corrupted.keyIterator();
        while (it.next()) |k| a.free(k.*);
        just_marked_corrupted.deinit();
    }

    var doctor_op_id: ?[]u8 = null;
    defer if (doctor_op_id) |o| a.free(o);
    if ((do_repair or (args.rebuild_cache and !env.dry_run))) {
        const oid = store.generateId(a, "op", env.io) catch return .general_error;
        doctor_op_id = oid;
        store.beginOp(&ctx.db, oid, ctx.repo.repo_id, null, .doctor, .reconcile, "{}", commands.currentPid(), commands.nowMs(env.io)) catch {};
    }
    defer if (doctor_op_id) |oid| {
        store.finishOp(&ctx.db, oid, .committed, null, commands.nowMs(env.io)) catch {};
    };

    // 1. Reconcile recoverable (`pending` + `needs_doctor`) op_journal entries.
    const ops = store.listRecoverableOps(a, &ctx.db, ctx.repo.repo_id) catch {
        return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to list recoverable op_journal entries", false, "");
    };
    defer store.freeRecords(store.OpJournalRecord, a, ops);

    var ops_found: usize = 0;
    for (ops) |op| {
        if (doctor_op_id) |did| {
            if (std.mem.eql(u8, op.op_id, did)) continue;
        }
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
                if (store.isOpHolderAlive(op.pid, op.pid_start_time_ms)) {
                    live_pending_ops += 1;
                }
                continue;
            };
        }
        defer if (nlock_opt) |*l| l.release();

        // Reload op strictly under NodeLock to avoid acting on a stale snapshot.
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

        var parsed_opt: ?std.json.Parsed(DoctorOpPayload) = std.json.parseFromSlice(
            DoctorOpPayload,
            a,
            fresh_op.payload_json,
            .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
        ) catch null;
        defer if (parsed_opt) |*p| p.deinit();

        var final_status: store.OpStatus = .aborted;
        var final_msg: ?[]const u8 = "reconciled by sys doctor --repair";

        const pl: DoctorOpPayload = if (parsed_opt) |p| p.value else .{};
        switch (fresh_op.op_type) {
            .create => {
                if (fresh_op.node_id) |nid| {
                    var ws_opt = store.getWorkspaceById(a, &ctx.db, nid) catch null;
                    defer if (ws_opt) |*w| w.deinit(a);
                    if (ws_opt) |*w| commands.hydrateWs(a, ctx.repo_store, w);
                    if (ws_opt == null or ws_opt.?.state != .ready) {
                        const tok_opt: ?[]const u8 = pl.host_alloc_token orelse (if (ws_opt) |w| w.host_alloc_token else null);
                        if (!releaseNodeResourcesBestEffort(env.io, &ctx, nid, tok_opt)) {
                            final_status = .needs_doctor;
                            final_msg = "failed to release host/project slot allocations for crashed create";
                        } else {
                            core.rv.hit(.doctor_repair_create_release_host);
                        }
                    }
                    if (ws_opt) |ws| {
                        if (ws.state != .ready and final_status != .needs_doctor) {
                            if (pl.git_ref) |br| {
                                if (!isValidMetafsRef(br)) {
                                    final_status = .needs_doctor;
                                    final_msg = "invalid non-refs/metafs/ git_ref in create op payload";
                                    appendFmt(a, &issues, "refused non-refs/metafs/ ref '{s}' in op {s}", .{ br, fresh_op.op_id });
                                } else if (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, br, env.environ_map) catch null) |sha| {
                                    if (git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, br, sha, env.environ_map)) |_| {
                                        effects.addRefDeleted(a, .{
                                            .ref = commands.ownStr(a, &owned_strs, br) catch "",
                                            .old_sha = commands.ownStr(a, &owned_strs, &sha) catch "",
                                        }) catch {};
                                        effects.addFacet(a, .git_refs) catch {};
                                    } else |_| {
                                        final_status = .needs_doctor;
                                        final_msg = "orphan base ref deletion failed";
                                    }
                                }
                            }
                            if (final_status != .needs_doctor and ws.state == .creating) {
                                if (store.transitionWorkspaceState(&ctx.db, nid, .creating, .corrupted, commands.nowMs(env.io))) |_| {
                                    stuck_nodes_marked_corrupted += 1;
                                    if (!just_marked_corrupted.contains(nid)) {
                                        if (a.dupe(u8, nid)) |nid_dup| {
                                            just_marked_corrupted.put(nid_dup, {}) catch a.free(nid_dup);
                                        } else |_| {}
                                    }
                                } else |_| {}
                            }
                        }
                    }
                }
            },
            .snap => {
                if (fresh_op.node_id) |nid| {
                    const head_ref_opt = pl.git_ref;
                    const bad_pin_ref = if (pl.pin_ref) |pr| (pr.len > 0 and !isValidMetafsRef(pr)) else false;
                    if (head_ref_opt != null and !isValidMetafsRef(head_ref_opt.?)) {
                        final_status = .needs_doctor;
                        final_msg = "invalid non-refs/metafs/ git_ref in snap op payload";
                        appendFmt(a, &issues, "refused non-refs/metafs/ ref '{s}' in op {s}", .{ head_ref_opt.?, fresh_op.op_id });
                    } else if (bad_pin_ref) {
                        final_status = .needs_doctor;
                        final_msg = "invalid non-refs/metafs/ pin_ref in snap op payload";
                        appendFmt(a, &issues, "refused non-refs/metafs/ ref '{s}' in op {s}", .{ pl.pin_ref.?, fresh_op.op_id });
                    } else if (head_ref_opt) |head_ref| {
                        const expected_old: [40]u8 = if (pl.expected_old_sha) |s| (git.parseShaHex(s) orelse git.zero_sha) else git.zero_sha;
                        const cur_head = git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, head_ref, env.environ_map) catch null;
                        const unchanged = (git.isZeroSha(expected_old) and cur_head == null) or
                            (!git.isZeroSha(expected_old) and cur_head != null and std.mem.eql(u8, &cur_head.?, &expected_old));

                        if (unchanged) {
                            if (pl.pin_ref) |pr| {
                                if (pl.pin_sha) |ps| {
                                    if (git.parseShaHex(ps)) |p_arr| {
                                        if (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, pr, env.environ_map) catch null) |cur_p| {
                                            if (std.mem.eql(u8, &cur_p, &p_arr)) {
                                                if (git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, pr, p_arr, env.environ_map)) |_| {
                                                    effects.addRefDeleted(a, .{
                                                        .ref = commands.ownStr(a, &owned_strs, pr) catch "",
                                                        .old_sha = commands.ownStr(a, &owned_strs, &p_arr) catch "",
                                                    }) catch {};
                                                    effects.addFacet(a, .git_refs) catch {};
                                                } else |_| {
                                                    final_status = .needs_doctor;
                                                    final_msg = "orphan branch ref cleanup failed";
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        } else if (cur_head) |hsha| {
                            var ws_opt = store.getWorkspaceById(a, &ctx.db, nid) catch null;
                            defer if (ws_opt) |*w| w.deinit(a);
                            const proposed_ok = if (pl.proposed_sha) |ps| blk: {
                                const p = git.parseShaHex(ps) orelse break :blk false;
                                break :blk std.mem.eql(u8, &p, &hsha);
                            } else true;

                            if (ws_opt != null and ws_opt.?.state == .ready and proposed_ok and pl.seq != null) {
                                const now = commands.nowMs(env.io);
                                const seq_i64: i64 = @intCast(pl.seq.?);
                                const adopt_ok = blk: {
                                    ctx.db.beginImmediate() catch break :blk false;
                                    var tx_ok = false;
                                    defer if (!tx_ok) ctx.db.rollback();
                                    const existing = store.getSnapshotCacheBySeq(a, &ctx.db, nid, seq_i64) catch null;
                                    if (existing) |ev| {
                                        var e = ev;
                                        e.deinit(a);
                                    } else {
                                        store.insertSnapshotCache(&ctx.db, .{
                                            .node_id = nid,
                                            .seq = seq_i64,
                                            .git_commit_sha = &hsha,
                                            .kind = .snap,
                                            .parent_commit_sha = pl.parent_sha,
                                            .message = pl.message orelse "recovered by sys doctor",
                                            .files_changed = 0,
                                            .born_dirty = false,
                                            .created_at_ms = now,
                                        }) catch break :blk false;
                                    }
                                    store.updateWorkspaceCursor(&ctx.db, nid, &hsha, false, now) catch break :blk false;
                                    if (ws_opt.?.next_seq <= seq_i64) {
                                        _ = store.incrementWorkspaceNextSeq(&ctx.db, nid, now) catch {};
                                    }
                                    ctx.db.commit() catch break :blk false;
                                    tx_ok = true;
                                    break :blk true;
                                };
                                if (adopt_ok) {
                                    core.rv.hit(.doctor_repair_snap_adopt);
                                    // Clear redundant cursor ref if covered by head.
                                    if (git.formatCursorRef(a, nid)) |cref| {
                                        defer a.free(cref);
                                        if (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, cref, env.environ_map) catch null) |csha| {
                                            git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, cref, csha, env.environ_map) catch {};
                                        }
                                    } else |_| {}
                                    final_status = .committed;
                                    final_msg = null;
                                } else {
                                    final_status = .needs_doctor;
                                    final_msg = "snap adoption failed";
                                }
                            } else {
                                // Revert non-ready or mismatched head ref.
                                const rev_ok = if (git.isZeroSha(expected_old))
                                    blk: {
                                        git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, head_ref, hsha, env.environ_map) catch break :blk false;
                                        effects.addRefDeleted(a, .{
                                            .ref = commands.ownStr(a, &owned_strs, head_ref) catch "",
                                            .old_sha = commands.ownStr(a, &owned_strs, &hsha) catch "",
                                        }) catch {};
                                        break :blk true;
                                    }
                                else
                                    blk: {
                                        git.updateRefCas(a, env.io, ctx.repo.git_dir_path, head_ref, expected_old, hsha, env.environ_map) catch break :blk false;
                                        effects.addRefWritten(a, .{
                                            .ref = commands.ownStr(a, &owned_strs, head_ref) catch "",
                                            .old_sha = commands.ownStr(a, &owned_strs, &hsha) catch null,
                                            .new_sha = commands.ownStr(a, &owned_strs, &expected_old) catch "",
                                        }) catch {};
                                        break :blk true;
                                    };
                                if (rev_ok) {
                                    core.rv.hit(.doctor_repair_snap_revert);
                                    if (pl.pin_ref) |pr| {
                                        if (pl.pin_sha) |ps| {
                                            if (git.parseShaHex(ps)) |p_arr| {
                                                if (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, pr, env.environ_map) catch null) |cur_p| {
                                                    if (std.mem.eql(u8, &cur_p, &p_arr)) {
                                                        git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, pr, p_arr, env.environ_map) catch {};
                                                    }
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    final_status = .needs_doctor;
                                    final_msg = "snap head ref revert failed";
                                }
                            }
                        }
                    }
                }
            },
            .restore => {
                if (pl.external orelse false) {
                    const cref = pl.cursor_ref orelse "";
                    const cnref = pl.cursor_next_ref orelse "";
                    if (cref.len > 0 and !isValidMetafsRef(cref)) {
                        final_status = .needs_doctor;
                        final_msg = "invalid non-refs/metafs/ cursor_ref in restore op payload";
                        appendFmt(a, &issues, "refused non-refs/metafs/ ref '{s}' in op {s}", .{ cref, fresh_op.op_id });
                    } else if (cnref.len > 0 and !isValidMetafsRef(cnref)) {
                        final_status = .needs_doctor;
                        final_msg = "invalid non-refs/metafs/ cursor_next_ref in restore op payload";
                        appendFmt(a, &issues, "refused non-refs/metafs/ ref '{s}' in op {s}", .{ cnref, fresh_op.op_id });
                    } else {
                        const old_sha_arr = if (pl.old_sha) |s| (git.parseShaHex(s) orelse git.zero_sha) else git.zero_sha;
                        const new_sha_opt = if (pl.new_sha) |s| git.parseShaHex(s) else null;

                        const parsed_step = store.OpStep.fromDbName(fresh_op.step) catch null;
                        if (parsed_step == .cursor_committed) {
                            // Post-Step-3: promote cursor A -> B and CAS-delete cursor-next: B!
                            if (new_sha_opt) |b_sha| {
                                if (cref.len > 0 and !git.isZeroSha(old_sha_arr) and !std.mem.eql(u8, &old_sha_arr, &b_sha)) {
                                    if (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, cref, env.environ_map) catch null) |cur_c| {
                                        if (std.mem.eql(u8, &cur_c, &old_sha_arr)) {
                                            if (git.updateRefCas(a, env.io, ctx.repo.git_dir_path, cref, b_sha, old_sha_arr, env.environ_map)) |_| {
                                                cursor_next_promoted += 1;
                                                core.rv.hit(.doctor_repair_restore_promote_cursor_next);
                                                effects.addRefWritten(a, .{
                                                    .ref = commands.ownStr(a, &owned_strs, cref) catch "",
                                                    .old_sha = commands.ownStr(a, &owned_strs, &old_sha_arr) catch null,
                                                    .new_sha = commands.ownStr(a, &owned_strs, &b_sha) catch "",
                                                }) catch {};
                                                effects.addFacet(a, .git_refs) catch {};
                                            } else |_| {
                                                final_status = .needs_doctor;
                                                final_msg = "failed to promote cursor A -> B";
                                            }
                                        }
                                    }
                                }
                                if (final_status != .needs_doctor and cnref.len > 0) {
                                    if (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, cnref, env.environ_map) catch null) |cur_cn| {
                                        if (std.mem.eql(u8, &cur_cn, &b_sha)) {
                                            if (git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, cnref, b_sha, env.environ_map)) |_| {
                                                effects.addRefDeleted(a, .{
                                                    .ref = commands.ownStr(a, &owned_strs, cnref) catch "",
                                                    .old_sha = commands.ownStr(a, &owned_strs, &b_sha) catch "",
                                                }) catch {};
                                                effects.addFacet(a, .git_refs) catch {};
                                            } else |_| {
                                                final_status = .needs_doctor;
                                                final_msg = "failed to delete cursor-next";
                                            }
                                        }
                                    }
                                }
                            }
                            if (final_status != .needs_doctor) {
                                final_status = .committed;
                                final_msg = null;
                            }
                        } else {
                            // Pre-Step-3: abort cleanly, CAS-delete orphan cursor-next (and direct cursor if DB unchanged).
                            if (cnref.len > 0) {
                                if (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, cnref, env.environ_map) catch null) |cur_cn| {
                                    if (git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, cnref, cur_cn, env.environ_map)) |_| {
                                        cursor_next_reclaimed += 1;
                                        core.rv.hit(.doctor_repair_restore_reclaim_cursor_next);
                                        effects.addRefDeleted(a, .{
                                            .ref = commands.ownStr(a, &owned_strs, cnref) catch "",
                                            .old_sha = commands.ownStr(a, &owned_strs, &cur_cn) catch "",
                                        }) catch {};
                                        effects.addFacet(a, .git_refs) catch {};
                                    } else |_| {
                                        final_status = .needs_doctor;
                                        final_msg = "failed to reclaim orphan cursor-next";
                                    }
                                }
                            }
                            if (final_status != .needs_doctor and git.isZeroSha(old_sha_arr) and cref.len > 0 and new_sha_opt != null) {
                                if (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, cref, env.environ_map) catch null) |cur_c| {
                                    if (std.mem.eql(u8, &cur_c, &new_sha_opt.?)) {
                                        var db_matches = false;
                                        if (fresh_op.node_id) |nid| {
                                            if (store.getWorkspaceById(a, &ctx.db, nid) catch null) |wv| {
                                                var w = wv;
                                                defer w.deinit(a);
                                                db_matches = std.mem.eql(u8, w.cursor_commit_sha, &new_sha_opt.?);
                                            }
                                        }
                                        if (!db_matches) {
                                            if (git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, cref, cur_c, env.environ_map)) |_| {
                                                cursor_next_reclaimed += 1;
                                                core.rv.hit(.doctor_repair_restore_reclaim_cursor_next);
                                                effects.addRefDeleted(a, .{
                                                    .ref = commands.ownStr(a, &owned_strs, cref) catch "",
                                                    .old_sha = commands.ownStr(a, &owned_strs, &cur_c) catch "",
                                                }) catch {};
                                            } else |_| {
                                                final_status = .needs_doctor;
                                                final_msg = "failed to delete uncommitted cursor ref";
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            },
            .rm => {
                if (fresh_op.node_id) |nid| {
                    var ws_opt = store.getWorkspaceById(a, &ctx.db, nid) catch null;
                    defer if (ws_opt) |*w| w.deinit(a);
                    if (ws_opt) |*ws| {
                        commands.hydrateWs(a, ctx.repo_store, ws);
                        if (ws.state == .deleting) {
                            if (finishDeletingWithEnv(a, env.io, &ctx, env.environ_map, ws, fresh_op.op_id, pl.host_alloc_token, pl.discard_unexported orelse false, &effects, &owned_strs)) {
                                deleting_nodes_finished += 1;
                                core.rv.hit(.doctor_repair_rm_finish_deleting);
                                store.ledger_trace.emitRepoPlaneEvent(a, .DoctorRepairRm, ctx.repo.repo_id, nid, pl.host_alloc_token, &ctx.db, ctx.resDb());
                                ops_reconciled += 1;
                                continue;
                            }
                            final_status = .needs_doctor;
                            final_msg = "failed finishing crashed rm deletion";
                        } else if (ws.state == .corrupted) {
                            // Clear needs_doctor so retry of `rm` succeeds cleanly.
                            final_status = .aborted;
                            final_msg = "cleared failed rm op so rm can be retried";
                        }
                    } else {
                        if (releaseNodeResourcesBestEffort(env.io, &ctx, nid, pl.host_alloc_token)) {
                            final_status = .committed;
                            final_msg = null;
                        } else {
                            final_status = .needs_doctor;
                            final_msg = "failed releasing host allocations for deleted workspace";
                        }
                    }
                }
            },
            else => {},
        }

        store.markOpStatus(&ctx.db, fresh_op.op_id, final_status, final_msg, commands.nowMs(env.io)) catch {
            unrepaired_issues += 1;
            continue;
        };
        if (fresh_op.op_type == .create and final_status != .needs_doctor) {
            if (fresh_op.node_id) |nid| {
                store.ledger_trace.emitRepoPlaneEvent(a, .DoctorRepairCreate, ctx.repo.repo_id, nid, pl.host_alloc_token, &ctx.db, ctx.resDb());
            }
        }
        if (final_status != .needs_doctor) {
            ops_reconciled += 1;
        } else {
            unrepaired_issues += 1;
        }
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
                if (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, br, env.environ_map) catch null) |sha| {
                    if (git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, br, sha, env.environ_map)) |_| {
                        effects.addRefDeleted(a, .{
                            .ref = commands.ownStr(a, &owned_strs, br) catch "",
                            .old_sha = commands.ownStr(a, &owned_strs, &sha) catch "",
                        }) catch {};
                        effects.addFacet(a, .git_refs) catch {};
                    } else |_| {}
                }
            } else |_| {}
            store.transitionWorkspaceState(&ctx.db, fresh_sn.node_id, .creating, .corrupted, commands.nowMs(env.io)) catch continue;
            stuck_nodes_marked_corrupted += 1;
            stuck_step2_resolved += 1;
            if (!just_marked_corrupted.contains(fresh_sn.node_id)) {
                if (a.dupe(u8, fresh_sn.node_id)) |nid_dup| {
                    just_marked_corrupted.put(nid_dup, {}) catch a.free(nid_dup);
                } else |_| {}
            }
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
            const cn_sha = (git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, cnref, env.environ_map) catch null) orelse continue;
            _ = cn_sha;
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
            const matches_db = if (git.parseShaHex(fresh_ws.cursor_commit_sha)) |db_sha|
                std.mem.eql(u8, &cur_cn, &db_sha)
            else
                false;

            var promoted_ok = true;
            if (matches_db) {
                const cref = git.formatCursorRef(a, fresh_ws.node_id) catch {
                    unrepaired_issues += 1;
                    continue;
                };
                defer a.free(cref);
                const cur_c_opt = git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, cref, env.environ_map) catch null;
                const needs_write = if (cur_c_opt) |cur_c| !std.mem.eql(u8, &cur_c, &cur_cn) else true;
                if (needs_write) {
                    const expected_old = cur_c_opt orelse git.zero_sha;
                    if (git.updateRefCas(a, env.io, ctx.repo.git_dir_path, cref, cur_cn, expected_old, env.environ_map)) |_| {
                        cursor_next_promoted += 1;
                        effects.addRefWritten(a, .{
                            .ref = commands.ownStr(a, &owned_strs, cref) catch "",
                            .old_sha = if (cur_c_opt) |oc| (commands.ownStr(a, &owned_strs, &oc) catch null) else null,
                            .new_sha = commands.ownStr(a, &owned_strs, &cur_cn) catch "",
                        }) catch {};
                        effects.addFacet(a, .git_refs) catch {};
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
                    effects.addRefDeleted(a, .{
                        .ref = commands.ownStr(a, &owned_strs, cnref) catch "",
                        .old_sha = commands.ownStr(a, &owned_strs, &cur_cn) catch "",
                    }) catch {};
                    effects.addFacet(a, .git_refs) catch {};
                } else |_| {
                    unrepaired_issues += 1;
                    appendFmt(a, &issues, "failed to delete orphan cursor-next on {s} ({s})", .{ fresh_ws.name, fresh_ws.node_id });
                }
            }
        }
    } else |_| {}

    // 2c. Surface pre-existing `.corrupted` workspaces, clean up `.corrupted` ghost rows
    // (no on-disk `work/` tree and no live Git refs), and release leaked `host_alloc_token`s
    // belonging strictly to `this` repo's corrupted/aborted rows (never touching other repos!).
    {
        var active_non_corrupted_tokens = std.StringHashMap(void).init(a);
        defer {
            var it = active_non_corrupted_tokens.keyIterator();
            while (it.next()) |k| a.free(k.*);
            active_non_corrupted_tokens.deinit();
        }
        var remaining_corrupted_tokens = std.StringHashMap(void).init(a);
        defer {
            var it = remaining_corrupted_tokens.keyIterator();
            while (it.next()) |k| a.free(k.*);
            remaining_corrupted_tokens.deinit();
        }

        if (store.listWorkspaces(a, &ctx.db, ctx.repo.repo_id)) |wss| {
            defer store.freeRecords(store.WorkspaceRecord, a, wss);
            commands.hydrateWsSlice(a, ctx.repo_store, wss);
            for (wss) |w| {
                if (w.state != .corrupted) {
                    if (w.host_alloc_token) |tok| {
                        if (tok.len > 0 and !active_non_corrupted_tokens.contains(tok)) {
                            if (a.dupe(u8, tok)) |td| active_non_corrupted_tokens.put(td, {}) catch a.free(td) else |_| {}
                        }
                    }
                }
            }

            for (wss) |w| {
                if (w.state != .corrupted) continue;
                if (just_marked_corrupted.contains(w.node_id)) continue;
                if (store.NodeLock.isLockedByAnotherReadOnly(env.io, ctx.locks_dir, w.node_id)) {
                    appendFmt(a, &warnings, "skipped corrupted workspace check for locked workspace {s} ({s})", .{ w.name, w.node_id });
                    continue;
                }

                const w_tok: []const u8 = w.host_alloc_token orelse w.node_id;
                const w_has_live_lease = commands.hasActiveBuildLeasesComposite(a, env.io, &ctx, w_tok, false) catch true;

                const work_exists = (Dir.cwd().statFile(env.io, w.work_path, .{ .follow_symlinks = false }) catch null) != null;
                const has_live_refs = blk_refs: {
                    const prefix = std.fmt.allocPrint(a, "refs/metafs/nodes/{s}/", .{w.node_id}) catch break :blk_refs true;
                    defer a.free(prefix);
                    const refs_list = git.refs.listMetafsRefs(a, env.io, ctx.repo.git_dir_path, prefix, env.environ_map) catch break :blk_refs true;
                    defer git.freeRefEntries(a, refs_list);
                    break :blk_refs refs_list.len > 0;
                };

                if (!work_exists and !has_live_refs) {
                    appendFmt(a, &issues, "corrupted ghost workspace {s} ({s})", .{ w.name, w.node_id });
                    if (!do_repair) {
                        unrepaired_issues += 1;
                        if (!w_has_live_lease) {
                            if (w.host_alloc_token) |tok| {
                                if (tok.len > 0 and !active_non_corrupted_tokens.contains(tok) and !remaining_corrupted_tokens.contains(tok)) {
                                    if (a.dupe(u8, tok)) |td| remaining_corrupted_tokens.put(td, {}) catch a.free(td) else |_| {}
                                }
                            }
                        }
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

                    const fresh_work_exists = (Dir.cwd().statFile(env.io, fresh_w.work_path, .{ .follow_symlinks = false }) catch null) != null;
                    const fresh_has_refs = blk_frefs: {
                        const prefix = std.fmt.allocPrint(a, "refs/metafs/nodes/{s}/", .{fresh_w.node_id}) catch break :blk_frefs true;
                        defer a.free(prefix);
                        const refs_list = git.refs.listMetafsRefs(a, env.io, ctx.repo.git_dir_path, prefix, env.environ_map) catch break :blk_frefs true;
                        defer git.freeRefEntries(a, refs_list);
                        break :blk_frefs refs_list.len > 0;
                    };
                    if (fresh_work_exists or fresh_has_refs) {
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
                    if (!w_has_live_lease) {
                        if (w.host_alloc_token) |tok| {
                            if (tok.len > 0 and !active_non_corrupted_tokens.contains(tok) and !remaining_corrupted_tokens.contains(tok)) {
                                if (a.dupe(u8, tok)) |td| remaining_corrupted_tokens.put(td, {}) catch a.free(td) else |_| {}
                            }
                        }
                    }
                }
            }
        } else |_| {}

        // Check if any host_alloc_token from this repo's remaining corrupted rows or aborted
        // create ops still holds leaked rows in `host_resource_allocations`.
        if (store.listHostAllocations(a, ctx.resDb()) catch null) |host_rows| {
            defer store.freeRecords(store.HostAllocationRecord, a, host_rows);
            if (host_rows.len > 0) {
                var live_host_tokens = std.StringHashMap(void).init(a);
                defer live_host_tokens.deinit();
                for (host_rows) |hr| {
                    live_host_tokens.put(hr.owner_token, {}) catch {};
                }

                var leaked_repo_tokens = std.StringHashMap(void).init(a);
                defer {
                    var it = leaked_repo_tokens.keyIterator();
                    while (it.next()) |k| a.free(k.*);
                    leaked_repo_tokens.deinit();
                }

                var rem_it = remaining_corrupted_tokens.keyIterator();
                while (rem_it.next()) |tk_ptr| {
                    const tok = tk_ptr.*;
                    if (live_host_tokens.contains(tok) and !active_non_corrupted_tokens.contains(tok) and !leaked_repo_tokens.contains(tok)) {
                        if (a.dupe(u8, tok)) |td| leaked_repo_tokens.put(td, {}) catch a.free(td) else |_| {}
                    }
                }

                if (ctx.db.prepare("SELECT payload_json FROM op_journal WHERE repo_id = ? AND op_type = 'create' AND status = 'aborted';")) |stmt_val| {
                    var stmt = stmt_val;
                    defer stmt.deinit();
                    if (stmt.bindText(1, ctx.repo.repo_id)) |_| {
                        while (stmt.step() catch false) {
                            var parsed_ab = std.json.parseFromSlice(
                                DoctorOpPayload,
                                a,
                                stmt.columnText(0),
                                .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
                            ) catch continue;
                            defer parsed_ab.deinit();
                            if (parsed_ab.value.host_alloc_token) |tok| {
                                if (tok.len > 0 and live_host_tokens.contains(tok) and !active_non_corrupted_tokens.contains(tok) and !leaked_repo_tokens.contains(tok)) {
                                    if (a.dupe(u8, tok)) |td| leaked_repo_tokens.put(td, {}) catch a.free(td) else |_| {}
                                }
                            }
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
                        // Re-verify under live DB read that no concurrent non-corrupted workspace owns `tok`,
                        // and hold NodeLock if a corrupted workspace row still references `tok`.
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
        const tr = scanAndRepairTempDirs(a, env.io, canon_ws, ctx.locks_dir, commands.nowMs(env.io), do_repair, &issues, &warnings);
        temp_found = tr.found;
        temp_removed = tr.removed;
    } else |_| {}

    // 4. Detect & reclaim zombie `build_slot_leases` AND `resource_locks` in host resource ledger AND distinct repo-local fallback ledger.
    var zombie_slots_found: usize = 0;
    var zombie_slots_reclaimed: usize = 0;
    var zombie_locks_found: usize = 0;
    var zombie_locks_reclaimed: usize = 0;
    if (store.listActiveBuildSlotsReadOnly(a, ctx.resDb())) |slots_list| {
        defer {
            for (slots_list) |*s| s.deinit(a);
            a.free(slots_list);
        }
        for (slots_list) |s| {
            if (!store.isLeaseRecordAlive(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms)) {
                zombie_slots_found += 1;
                appendFmt(a, &issues, "zombie build slot {d} (ledger=primary, pid={d}, pgid={d}, owner_token={s})", .{ s.slot_id, s.holder_pid, s.holder_pgid, s.owner_token orelse "-" });
            }
        }
        if (do_repair and zombie_slots_found > 0) {
            if (store.reclaimDeadBuildSlotsLocked(a, env.io, ctx.resDb(), ctx.res_locks_dir)) |rec| {
                zombie_slots_reclaimed += @intCast(rec);
            } else |_| {}
        }
    } else |_| {}
    if (store.listActiveResourceLocksReadOnly(a, ctx.resDb())) |locks_list| {
        defer store.freeRecords(store.ResourceLockRecord, a, locks_list);
        for (locks_list) |lr| {
            if (!store.isLeaseRecordAlive(lr.holder_pid, lr.pid_start_time_ms, lr.holder_pgid, lr.pgid_start_time_ms)) {
                zombie_locks_found += 1;
                appendFmt(a, &issues, "zombie resource lock {d} '{s}' (ledger=primary, pid={d}, pgid={d}, owner_token={s})", .{ lr.lock_id, lr.resource_name, lr.holder_pid, lr.holder_pgid, lr.owner_token orelse "-" });
            }
        }
        if (do_repair and zombie_locks_found > 0) {
            if (store.reclaimDeadResourceLocksLocked(a, env.io, ctx.resDb(), ctx.res_locks_dir)) |rec| {
                zombie_locks_reclaimed += @intCast(rec);
            } else |_| {}
        }
    } else |_| {}
    if (ctx.hasDistinctLocalPeer()) {
        var local_zombies: usize = 0;
        if (store.listActiveBuildSlotsReadOnly(a, &ctx.db)) |local_slots| {
            defer {
                for (local_slots) |*s| s.deinit(a);
                a.free(local_slots);
            }
            for (local_slots) |s| {
                if (!store.isLeaseRecordAlive(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms)) {
                    local_zombies += 1;
                    zombie_slots_found += 1;
                    appendFmt(a, &issues, "zombie build slot {d} (ledger=repo_local, pid={d}, pgid={d}, owner_token={s})", .{ s.slot_id, s.holder_pid, s.holder_pgid, s.owner_token orelse "-" });
                }
            }
            if (do_repair and local_zombies > 0) {
                if (store.reclaimDeadBuildSlotsLocked(a, env.io, &ctx.db, ctx.locks_dir)) |rec| {
                    zombie_slots_reclaimed += @intCast(rec);
                } else |_| {}
            }
        } else |_| {}
        var local_lock_zombies: usize = 0;
        if (store.listActiveResourceLocksReadOnly(a, &ctx.db)) |local_locks| {
            defer store.freeRecords(store.ResourceLockRecord, a, local_locks);
            for (local_locks) |lr| {
                if (!store.isLeaseRecordAlive(lr.holder_pid, lr.pid_start_time_ms, lr.holder_pgid, lr.pgid_start_time_ms)) {
                    local_lock_zombies += 1;
                    zombie_locks_found += 1;
                    appendFmt(a, &issues, "zombie resource lock {d} '{s}' (ledger=repo_local, pid={d}, pgid={d}, owner_token={s})", .{ lr.lock_id, lr.resource_name, lr.holder_pid, lr.holder_pgid, lr.owner_token orelse "-" });
                }
            }
            if (do_repair and local_lock_zombies > 0) {
                if (store.reclaimDeadResourceLocksLocked(a, env.io, &ctx.db, ctx.locks_dir)) |rec| {
                    zombie_locks_reclaimed += @intCast(rec);
                } else |_| {}
            }
        } else |_| {}
    }

    // 4b. Scan & clean orphan `.metafs/warm/` staging dirs and `*.metafs-seed.*` dirs.
    // Skip any dir carrying a live embedded PID; fall back to `!any_live_res` when no PID is encoded.
    {
        const any_live_res = (commands.hasActivePeerBuildLeases(a, env.io, &ctx, null, false) catch false) or blk_live: {
            if (store.listActiveBuildSlotsReadOnly(a, ctx.resDb()) catch null) |rows| {
                defer store.freeRecords(store.BuildSlotLeaseRecord, a, rows);
                for (rows) |s| {
                    if (store.isLeaseRecordAlive(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms)) break :blk_live true;
                }
            }
            if (store.listActiveResourceLocksReadOnly(a, ctx.resDb()) catch null) |lrows| {
                defer store.freeRecords(store.ResourceLockRecord, a, lrows);
                for (lrows) |lr| {
                    if (store.isLeaseRecordAlive(lr.holder_pid, lr.pid_start_time_ms, lr.holder_pgid, lr.pgid_start_time_ms)) break :blk_live true;
                }
            }
            break :blk_live false;
        };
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
                } else if (any_live_res) {
                    continue;
                }
                temp_found += 1;
                appendFmt(a, &issues, "orphan warm staging dir: {s}/{s}", .{ spec.sub, entry.name });
                if (do_repair) {
                    if (cow.removeSubtree(canon_scan, entry.name)) |_| {
                        temp_removed += 1;
                    } else |_| {}
                }
            }
        }
        // Scan top-level and configured warm_dir parents (host + workspace metadata, deduped) for `*.metafs-seed.*`.
        var host_cfg_opt = exec_env.loadMetafsConfig(a, env.io, ctx.repo.host_root_path, null) catch null;
        defer if (host_cfg_opt) |*hc| hc.deinit();

        // Non-fatal v1->v2 migration warnings (do not affect `healthy`).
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
                defer {
                    for (parents.items) |pp| a.free(pp);
                    parents.deinit(a);
                }
                if (a.dupe(u8, canon_work)) |wp| parents.append(a, wp) catch a.free(wp) else |_| {}
                if (host_cfg_opt) |hc| {
                    for (hc.value.warm_dirs) |wd| {
                        const norm = core.normalizeConfigRelPath(wd.path);
                        if (Dir.path.dirname(norm)) |rel_p| {
                            if (Dir.path.join(a, &.{ canon_work, rel_p })) |ap| {
                                parents.append(a, ap) catch a.free(ap);
                            } else |_| {}
                        }
                    }
                }
                if (exec_env.decodeNodeEffectiveConfig(a, w.metadata_json) catch null) |node_cfg_val| {
                    var node_cfg = node_cfg_val;
                    defer node_cfg.deinit();
                    for (node_cfg.value.warm_dirs) |wd| {
                        const norm = core.normalizeConfigRelPath(wd.path);
                        if (Dir.path.dirname(norm)) |rel_p| {
                            if (Dir.path.join(a, &.{ canon_work, rel_p })) |ap| {
                                parents.append(a, ap) catch a.free(ap);
                            } else |_| {}
                        }
                    }
                }
                var seen_parents: std.ArrayList([]u8) = .empty;
                defer {
                    for (seen_parents.items) |sp| a.free(sp);
                    seen_parents.deinit(a);
                }
                for (parents.items) |pdir| {
                    const canon_pdir = commands.realPathOwned(a, env.io, pdir) catch continue;
                    defer a.free(canon_pdir);
                    const inside_work = std.mem.eql(u8, canon_pdir, canon_work) or
                        (canon_pdir.len > canon_work.len and canon_pdir[canon_work.len] == '/' and std.mem.startsWith(u8, canon_pdir, canon_work));
                    if (!inside_work) continue;
                    var dup_parent = false;
                    for (seen_parents.items) |sp| {
                        if (std.mem.eql(u8, sp, canon_pdir)) {
                            dup_parent = true;
                            break;
                        }
                    }
                    if (dup_parent) continue;
                    if (a.dupe(u8, canon_pdir)) |sp_dup| {
                        seen_parents.append(a, sp_dup) catch a.free(sp_dup);
                    } else |_| {}
                    var pd = Dir.cwd().openDir(env.io, canon_pdir, .{ .iterate = true, .follow_symlinks = false }) catch continue;
                    defer pd.close(env.io);
                    var pit = pd.iterate();
                    while (pit.next(env.io) catch null) |pe| {
                        if (std.mem.indexOf(u8, pe.name, ".metafs-seed.") == null) continue;
                        if (warm_cache.extractEmbeddedPid(pe.name)) |pid| {
                            if (store.isProcessAlive(pid, 0)) continue;
                        } else if (any_live_res) {
                            continue;
                        }
                        temp_found += 1;
                        appendFmt(a, &issues, "orphan warm seed temp dir: {s}/{s}", .{ canon_pdir, pe.name });
                        if (do_repair) {
                            if (cow.removeSubtree(canon_pdir, pe.name)) |_| {
                                temp_removed += 1;
                            } else |_| {}
                        }
                    }
                }
            }
        }
    }

    // 5. Check & repair macOS Spotlight `.metadata_never_index`.
    var spotlight_missing: usize = 0;
    var spotlight_repaired: usize = 0;
    if (builtin.os.tag == .macos) {
        const ws_marker = Dir.path.join(a, &.{ ctx.repo.ws_root_path, ".metadata_never_index" }) catch null;
        defer if (ws_marker) |p| a.free(p);
        if (ws_marker) |mp| {
            if ((Dir.cwd().statFile(env.io, mp, .{ .follow_symlinks = false }) catch null) == null) {
                spotlight_missing += 1;
                appendFmt(a, &issues, "missing Spotlight marker: {s}", .{mp});
                if (do_repair) {
                    if (Dir.cwd().createFile(env.io, mp, .{ .truncate = false })) |fv| {
                        var f = fv;
                        f.close(env.io);
                        spotlight_repaired += 1;
                    } else |_| {}
                }
            }
        }
        if (store.listWorkspaces(a, &ctx.db, ctx.repo.repo_id)) |wss| {
            defer store.freeRecords(store.WorkspaceRecord, a, wss);
            commands.hydrateWsSlice(a, ctx.repo_store, wss);
            for (wss) |w| {
                if (w.state != .ready) continue;
                const nd = Dir.path.dirname(w.work_path) orelse continue;
                const mp = Dir.path.join(a, &.{ nd, ".metadata_never_index" }) catch continue;
                defer a.free(mp);
                if ((Dir.cwd().statFile(env.io, mp, .{ .follow_symlinks = false }) catch null) == null) {
                    spotlight_missing += 1;
                    appendFmt(a, &issues, "missing Spotlight marker: {s}", .{mp});
                    if (do_repair) {
                        if (Dir.cwd().createFile(env.io, mp, .{ .truncate = false })) |fv| {
                            var f = fv;
                            f.close(env.io);
                            spotlight_repaired += 1;
                        } else |_| {}
                    }
                }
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
        if (common_git_dir.len > 0) {
            if (!barrier.verifyLocalMetafsBarrier(a, env.io, common_git_dir, ctx.repo_store, ctx.repo.ws_root_path)) {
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
        }
        if (do_repair) {
            if (store.listWorkspaces(a, &ctx.db, ctx.repo.repo_id)) |wss| {
                defer store.freeRecords(store.WorkspaceRecord, a, wss);
                commands.hydrateWsSlice(a, ctx.repo_store, wss);
                for (wss) |*w| {
                    if (w.state != .ready) continue;
                    var nlock_opt = (store.NodeLock.tryAcquire(env.io, ctx.locks_dir, w.node_id) catch null) orelse continue;
                    defer nlock_opt.release();
                    if (commands.refreshRoGitDirLocked(a, env.io, &ctx, w, env.environ_map, &effects, &owned_strs, &warnings)) |ro| {
                        a.free(ro);
                    }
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
                    if (git.parseShaHex(row.git_commit_sha)) |sha| {
                        legacy_shas.append(a, sha) catch {};
                    }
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
                    if (std.mem.indexOf(u8, rw, "CACHE_TRAILER_MISMATCH") != null) {
                        appendFmt(a, &cache_trailer_mismatches, "{s}: {s}", .{ w.node_id, rw });
                    }
                    if (std.mem.indexOf(u8, rw, "DUPLICATE_SEQ_CONFLICT") != null) {
                        appendFmt(a, &duplicate_seq_conflicts, "{s}: {s}", .{ w.node_id, rw });
                    }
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

                for (rebuilt.snapshots) |*s| {
                    const seq_i64: i64 = @intCast(s.seq);
                    inserts.append(a, .{
                        .node_id = w.node_id,
                        .seq = seq_i64,
                        .git_commit_sha = &s.sha,
                        .kind = if (s.kind == .base) .base else .snap,
                        .parent_commit_sha = if (s.parent_sha) |*ps| ps[0..] else null,
                        .message = s.message,
                        .files_changed = 0,
                        .born_dirty = s.born_dirty,
                        .created_at_ms = s.created_at_ms,
                    }) catch {
                        build_failed = true;
                        break;
                    };
                    seen_shas.put(a, s.sha, {}) catch {
                        build_failed = true;
                        break;
                    };
                    seen_seqs.put(a, seq_i64, {}) catch {
                        build_failed = true;
                        break;
                    };
                }

                var legacy_seq_conflict = false;
                if (!build_failed) {
                    for (rebuilt.legacy_preserved_shas) |lsha| {
                        if (seen_shas.contains(lsha)) continue;
                        var matched_row: ?*const store.SnapshotCacheRecord = null;
                        for (existing_cache) |*row| {
                            if (git.parseShaHex(row.git_commit_sha)) |rsha| {
                                if (std.mem.eql(u8, &rsha, &lsha)) {
                                    matched_row = row;
                                    break;
                                }
                            }
                        }
                        const row = matched_row orelse continue;
                        if (seen_seqs.contains(row.seq)) {
                            legacy_seq_conflict = true;
                            appendFmt(a, &duplicate_seq_conflicts, "{s}: DUPLICATE_SEQ_CONFLICT legacy seq {d} sha {s}", .{ w.node_id, row.seq, row.git_commit_sha });
                            appendFmt(a, &issues, "DUPLICATE_SEQ_CONFLICT for workspace {s} ({s}); skipping cache overwrite", .{ w.name, w.node_id });
                            break;
                        }
                        inserts.append(a, .{
                            .node_id = w.node_id,
                            .seq = row.seq,
                            .git_commit_sha = row.git_commit_sha,
                            .kind = row.kind,
                            .parent_commit_sha = row.parent_commit_sha,
                            .message = row.message,
                            .files_changed = row.files_changed,
                            .born_dirty = row.born_dirty,
                            .created_at_ms = row.created_at_ms,
                        }) catch {
                            build_failed = true;
                            break;
                        };
                        seen_shas.put(a, lsha, {}) catch {
                            build_failed = true;
                            break;
                        };
                        seen_seqs.put(a, row.seq, {}) catch {
                            build_failed = true;
                            break;
                        };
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
        return json_mod.emitSuccess(env.stdout, true, t_cmd, doctor_op_id, env.dry_run, .{
            .healthy = healthy,
            .repair = args.repair,
            .rebuild_cache = args.rebuild_cache,
            .live_pending_ops = live_pending_ops,
            .ops_found = ops_found,
            .ops_reconciled = ops_reconciled,
            .cursor_next_reclaimed = cursor_next_reclaimed,
            .cursor_next_promoted = cursor_next_promoted,
            .stuck_nodes_found = stuck.len,
            .stuck_nodes_marked_corrupted = stuck_nodes_marked_corrupted,
            .deleting_nodes_finished = deleting_nodes_finished,
            .orphan_temp_dirs_found = temp_found,
            .orphan_temp_dirs_removed = temp_removed,
            .zombie_slots_found = zombie_slots_found,
            .zombie_slots_reclaimed = zombie_slots_reclaimed,
            .zombie_locks_found = zombie_locks_found,
            .zombie_locks_reclaimed = zombie_locks_reclaimed,
            .spotlight_markers_missing = spotlight_missing,
            .spotlight_markers_repaired = spotlight_repaired,
            .cache_nodes_rebuilt = cache_nodes_rebuilt,
            .cache_rows_rebuilt = cache_rows_rebuilt,
            .cache_trailer_mismatches = cache_trailer_mismatches.items,
            .duplicate_seq_conflicts = duplicate_seq_conflicts.items,
            .issues = issues.items,
        }, effects.build(), warnings.items);
    }

    for (warnings.items) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }
    env.stdout.print("sys doctor (repair={}, rebuild_cache={}, dry_run={}): healthy={} ops={d}/{d} stuck={d} deleting_done={d} cache_rebuilt={d}({d})\n", .{
        args.repair, args.rebuild_cache, env.dry_run, healthy, ops_reconciled, ops.len, stuck.len, deleting_nodes_finished, cache_nodes_rebuilt, cache_rows_rebuilt,
    }) catch return .general_error;
    for (issues.items) |msg| {
        env.stdout.print("  - {s}\n", .{msg}) catch return .general_error;
    }
    return .ok;
}

pub fn cmdLeaseRevoke(env: commands.ExecEnv, args: args_mod.LeaseRevokeArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys lease revoke";

    if (!args.ack_unsafe) {
        return json_mod.emitErrorWithOp(
            env.stdout,
            env.stderr,
            env.json,
            .usage_or_config,
            t_cmd,
            null,
            env.dry_run,
            "ACK_UNSAFE_REQUIRED",
            "refusing `sys lease revoke` without --ack-unsafe",
            false,
            "inspect `metafs leases` first, then pass --ack-unsafe",
            &.{},
        );
    }

    var ctx = switch (commands.openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (warnings.items) |w| a.free(w);
        warnings.deinit(a);
    }
    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);

    if (args.is_resource_lock) {
        if (env.dry_run) {
            const locks_list = store.listActiveResourceLocksReadOnly(a, ctx.resDb()) catch {
                return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to list resource locks", false, "run `metafs leases`");
            };
            defer store.freeRecords(store.ResourceLockRecord, a, locks_list);
            var matched: ?store.ResourceLockRecord = null;
            for (locks_list) |lr| {
                if (lr.lock_id == args.slot_id) {
                    matched = lr;
                    break;
                }
            }
            var local_locks_opt: ?[]store.ResourceLockRecord = null;
            defer if (local_locks_opt) |ll| store.freeRecords(store.ResourceLockRecord, a, ll);
            if (matched == null and ctx.hasDistinctLocalPeer()) {
                if (store.listActiveResourceLocksReadOnly(a, &ctx.db) catch null) |ll| {
                    local_locks_opt = ll;
                    for (ll) |lr| {
                        if (lr.lock_id == args.slot_id) {
                            matched = lr;
                            break;
                        }
                    }
                }
            }
            const rec = matched orelse {
                return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, null, true, "LOCK_NOT_FOUND", "resource lock not found", false, "run `metafs leases`", &.{});
            };
            const alive_status = store.classifyLeaseLiveness(rec.holder_pid, rec.pid_start_time_ms, rec.holder_pgid, rec.pgid_start_time_ms);
            appendFmt(a, &warnings, "AUDIT (dry-run): would force-revoke resource lock {d} '{s}' (owner_token={s}, pid={d}, pgid={d}, alive_status={s}, ack_unsafe=true)", .{
                rec.lock_id, rec.resource_name, rec.owner_token orelse "-", rec.holder_pid, rec.holder_pgid, alive_status.asString(),
            });
            effects.addFacet(a, .runtime) catch {};
            if (env.json) {
                return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                    .lock_id = rec.lock_id,
                    .resource_name = rec.resource_name,
                    .owner_token = rec.owner_token,
                    .holder_pid = rec.holder_pid,
                    .holder_pgid = rec.holder_pgid,
                    .alive_status = alive_status.asString(),
                    .lease_revoked = false,
                }, effects.build(), warnings.items);
            }
            env.stdout.print("dry-run sys lease revoke lock:{d} (resource={s}, alive_status={s})\n", .{ rec.lock_id, rec.resource_name, alive_status.asString() }) catch return .general_error;
            return .ok;
        }

        const op_id = store.generateId(a, "op", env.io) catch return .general_error;
        defer a.free(op_id);
        store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, null, .doctor, .revoke_lease, "{}", commands.currentPid(), commands.nowMs(env.io)) catch {};
        var op_done = false;
        defer if (!op_done) store.finishOp(&ctx.db, op_id, .aborted, "resource lock revoke failed", commands.nowMs(env.io)) catch {};

        var revoked_opt = store.revokeResourceLock(a, env.io, ctx.resDb(), ctx.res_locks_dir, args.slot_id) catch {
            return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, op_id, false, "DB_QUERY_FAILED", "failed to revoke resource lock", true, "retry", &.{});
        };
        if (revoked_opt == null and ctx.hasDistinctLocalPeer()) {
            revoked_opt = store.revokeResourceLock(a, env.io, &ctx.db, ctx.locks_dir, args.slot_id) catch {
                return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, op_id, false, "DB_QUERY_FAILED", "failed to revoke resource lock", true, "retry", &.{});
            };
        }
        var rec = revoked_opt orelse {
            return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, op_id, false, "LOCK_NOT_FOUND", "resource lock not found", false, "run `metafs leases`", &.{});
        };
        defer rec.deinit(a);

        store.finishOp(&ctx.db, op_id, .committed, null, commands.nowMs(env.io)) catch {};
        op_done = true;

        const alive_status = store.classifyLeaseLiveness(rec.holder_pid, rec.pid_start_time_ms, rec.holder_pgid, rec.pgid_start_time_ms);
        appendFmt(a, &warnings, "AUDIT: force-revoked resource lock {d} '{s}' (owner_token={s}, pid={d}, pgid={d}, alive_status={s}, ack_unsafe=true); revoking a live lock may race with running commands", .{
            rec.lock_id, rec.resource_name, rec.owner_token orelse "-", rec.holder_pid, rec.holder_pgid, alive_status.asString(),
        });
        effects.addFacet(a, .runtime) catch {};
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id, false, .{
                .lock_id = rec.lock_id,
                .resource_name = rec.resource_name,
                .owner_token = rec.owner_token,
                .holder_pid = rec.holder_pid,
                .holder_pgid = rec.holder_pgid,
                .alive_status = alive_status.asString(),
                .lease_revoked = true,
            }, effects.build(), warnings.items);
        }
        for (warnings.items) |w| env.stderr.print("warning: {s}\n", .{w}) catch {};
        env.stdout.print("revoked lock:{d} (resource={s}, alive_status={s})\n", .{ rec.lock_id, rec.resource_name, alive_status.asString() }) catch return .general_error;
        return .ok;
    }

    if (env.dry_run) {
        const slots_list = store.listActiveBuildSlotsReadOnly(a, ctx.resDb()) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to list build slot leases", false, "run `metafs leases`");
        };
        defer store.freeRecords(store.BuildSlotLeaseRecord, a, slots_list);
        var matched: ?store.BuildSlotLeaseRecord = null;
        for (slots_list) |s| {
            if (s.slot_id == args.slot_id) {
                matched = s;
                break;
            }
        }
        var local_slots_opt: ?[]store.BuildSlotLeaseRecord = null;
        defer if (local_slots_opt) |ls| store.freeRecords(store.BuildSlotLeaseRecord, a, ls);
        if (matched == null and ctx.hasDistinctLocalPeer()) {
            if (store.listActiveBuildSlotsReadOnly(a, &ctx.db) catch null) |ls| {
                local_slots_opt = ls;
                for (ls) |s| {
                    if (s.slot_id == args.slot_id) {
                        matched = s;
                        break;
                    }
                }
            }
        }
        const rec = matched orelse {
            return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, null, true, "LEASE_NOT_FOUND", "build slot lease not found", false, "run `metafs leases`", &.{});
        };
        const alive_status = store.classifyLeaseLiveness(rec.holder_pid, rec.pid_start_time_ms, rec.holder_pgid, rec.pgid_start_time_ms);
        appendFmt(a, &warnings, "AUDIT (dry-run): would force-revoke build slot lease {d} (owner_token={s}, pid={d}, pgid={d}, alive_status={s}, ack_unsafe=true)", .{
            rec.slot_id, rec.owner_token orelse "-", rec.holder_pid, rec.holder_pgid, alive_status.asString(),
        });
        effects.addFacet(a, .runtime) catch {};
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                .slot_id = rec.slot_id,
                .owner_token = rec.owner_token,
                .holder_pid = rec.holder_pid,
                .holder_pgid = rec.holder_pgid,
                .alive_status = alive_status.asString(),
                .lease_revoked = false,
            }, effects.build(), warnings.items);
        }
        env.stdout.print("dry-run sys lease revoke {d} (alive_status={s})\n", .{ rec.slot_id, alive_status.asString() }) catch return .general_error;
        return .ok;
    }

    const op_id = store.generateId(a, "op", env.io) catch return .general_error;
    defer a.free(op_id);
    store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, null, .doctor, .revoke_lease, "{}", commands.currentPid(), commands.nowMs(env.io)) catch {};
    var op_done = false;
    defer if (!op_done) store.finishOp(&ctx.db, op_id, .aborted, "lease revoke failed", commands.nowMs(env.io)) catch {};

    var revoked_opt = store.revokeBuildSlotLocked(a, env.io, ctx.resDb(), ctx.res_locks_dir, args.slot_id) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, op_id, false, "DB_QUERY_FAILED", "failed to revoke build slot lease", true, "retry", &.{});
    };
    if (revoked_opt == null and ctx.hasDistinctLocalPeer()) {
        revoked_opt = store.revokeBuildSlotLocked(a, env.io, &ctx.db, ctx.locks_dir, args.slot_id) catch {
            return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, op_id, false, "DB_QUERY_FAILED", "failed to revoke build slot lease", true, "retry", &.{});
        };
    }
    var rec = revoked_opt orelse {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, op_id, false, "LEASE_NOT_FOUND", "build slot lease not found", false, "run `metafs leases`", &.{});
    };
    defer rec.deinit(a);

    store.finishOp(&ctx.db, op_id, .committed, null, commands.nowMs(env.io)) catch {};
    op_done = true;

    const alive_status = store.classifyLeaseLiveness(rec.holder_pid, rec.pid_start_time_ms, rec.holder_pgid, rec.pgid_start_time_ms);
    appendFmt(a, &warnings, "AUDIT: force-revoked build slot lease {d} (owner_token={s}, pid={d}, pgid={d}, alive_status={s}, ack_unsafe=true); revoking a live lease may race with running builds", .{
        rec.slot_id, rec.owner_token orelse "-", rec.holder_pid, rec.holder_pgid, alive_status.asString(),
    });
    effects.addFacet(a, .runtime) catch {};

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id, false, .{
            .slot_id = rec.slot_id,
            .owner_token = rec.owner_token,
            .holder_pid = rec.holder_pid,
            .holder_pgid = rec.holder_pgid,
            .alive_status = alive_status.asString(),
            .lease_revoked = true,
        }, effects.build(), warnings.items);
    }
    for (warnings.items) |w| env.stderr.print("warning: {s}\n", .{w}) catch {};
    env.stdout.print("revoked lease {d} (alive_status={s})\n", .{ rec.slot_id, alive_status.asString() }) catch return .general_error;
    return .ok;
}
