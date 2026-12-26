//! Crash recovery diagnostics and idempotent repair (`metafs doctor [--repair] [--dry-run] [--json]`).
//! Reconciles dead-PID `pending`/`needs_doctor` journal ops, stuck `creating`/`pruning` nodes,
//! orphaned published checkpoint/base Git refs, and stray `.work.tmp.*` staging directories.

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
const exec_env = @import("exec_env.zig");

const Io = std.Io;
const Dir = Io.Dir;

const DoctorOpPayload = struct {
    seq: ?i64 = null,
    git_ref: ?[]const u8 = null,
    expected_old_sha: ?[]const u8 = null,
    proposed_sha: ?[]const u8 = null,
    parent_checkpoint_id: ?[]const u8 = null,
    checkpoint_id: ?[]const u8 = null,
    old_sha: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

fn resolveRefIfExists(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    ref_name: []const u8,
    base_env: *const std.process.Environ.Map,
) ?[40]u8 {
    var res = git.runBareGit(allocator, io, git_dir, &.{ "rev-parse", "--verify", "-q", ref_name }, true, base_env) catch return null;
    defer res.deinit(allocator);
    if (res.exit_code != 0) return null;
    return git.parseShaHex(res.stdout);
}

fn hasCheckpointWithRef(
    allocator: std.mem.Allocator,
    db: *store.Db,
    node_id: []const u8,
    git_ref: []const u8,
) bool {
    const ckpts = store.listCheckpoints(allocator, db, node_id) catch return false;
    defer store.freeRecords(store.CheckpointRecord, allocator, ckpts);
    for (ckpts) |c| {
        if (std.mem.eql(u8, c.git_ref, git_ref)) return true;
    }
    return false;
}

fn scanAndRepairTempDirs(
    allocator: std.mem.Allocator,
    io: Io,
    canon_ws_root: []const u8,
    repair: bool,
    issues: *std.ArrayList([]u8),
) struct { found: usize, removed: usize } {
    var found: usize = 0;
    var removed: usize = 0;

    var root_dir = Dir.cwd().openDir(io, canon_ws_root, .{ .iterate = true, .follow_symlinks = false }) catch return .{ .found = 0, .removed = 0 };
    defer root_dir.close(io);

    var root_it = root_dir.iterate();
    while (root_it.next(io) catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".work.tmp.")) {
            found += 1;
            if (issues.append(allocator, std.fmt.allocPrint(allocator, "orphan temp dir: {s}", .{entry.name}) catch continue)) |_| {} else |_| {}
            if (repair) {
                cow.removeSubtree(canon_ws_root, entry.name) catch continue;
                removed += 1;
            }
            continue;
        }
        if (entry.kind != .directory) continue;
        // Also inspect `<ws_root>/<node_id>/.work.tmp.*`.
        var sub_dir = root_dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer sub_dir.close(io);
        var sub_it = sub_dir.iterate();
        while (sub_it.next(io) catch null) |sub_entry| {
            if (!std.mem.startsWith(u8, sub_entry.name, ".work.tmp.")) continue;
            const rel = std.fmt.allocPrint(allocator, "{s}/{s}", .{ entry.name, sub_entry.name }) catch continue;
            defer allocator.free(rel);
            found += 1;
            if (issues.append(allocator, std.fmt.allocPrint(allocator, "orphan temp dir: {s}", .{rel}) catch continue)) |_| {} else |_| {}
            if (repair) {
                cow.removeSubtree(canon_ws_root, rel) catch continue;
                removed += 1;
            }
        }
    }

    return .{ .found = found, .removed = removed };
}

pub fn cmdDoctor(env: commands.ExecEnv, args: args_mod.DoctorArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "doctor";
    var ctx = switch (commands.openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const do_repair = args.repair and !env.dry_run;
    var ops_reconciled: usize = 0;
    var dead_ops_found: usize = 0;
    var orphan_refs_deleted: usize = 0;
    var checkpoints_adopted: usize = 0;
    var stuck_nodes_marked: usize = 0;
    var dead_stuck_found: usize = 0;
    var live_pending_ops: usize = 0;

    var issues: std.ArrayList([]u8) = .empty;
    defer {
        for (issues.items) |s| a.free(s);
        issues.deinit(a);
    }

    // 1. Reconcile recoverable (`pending` + `needs_doctor`) op_journal entries.
    const ops = store.listRecoverableOps(a, &ctx.db, ctx.repo.repo_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list recoverable op_journal entries", false, "");
    };
    defer store.freeRecords(store.OpJournalRecord, a, ops);

    for (ops) |op| {
        if (op.status == .pending and store.isPidAlive(op.pid)) {
            live_pending_ops += 1;
            continue;
        }
        dead_ops_found += 1;

        if (issues.append(a, std.fmt.allocPrint(a, "recoverable op {s} ({s}, status={s}, pid={d})", .{
            op.op_id, op.op_type.dbName(), op.status.dbName(), op.pid,
        }) catch continue)) |_| {} else |_| {}

        if (!do_repair) continue;

        var nlock_opt: ?store.NodeLock = null;
        if (op.node_id) |nid| {
            nlock_opt = (store.NodeLock.tryAcquire(env.io, ctx.locks_dir, nid) catch null) orelse {
                continue;
            };
        }
        defer if (nlock_opt) |*l| l.release();

        // Transition dead-PID pending op -> needs_doctor first.
        if (op.status == .pending) {
            if (op.node_id) |nid| {
                const reclaimed = (store.reclaimDeadPendingOp(a, &ctx.db, nid, commands.nowMs(env.io)) catch null);
                if (reclaimed) |rec_val| {
                    var rec = rec_val;
                    rec.deinit(a);
                } else continue;
            } else {
                store.markOpStatus(&ctx.db, op.op_id, .needs_doctor, "holder pid died before completion", commands.nowMs(env.io)) catch continue;
            }
        }

        var parsed_opt: ?std.json.Parsed(DoctorOpPayload) = std.json.parseFromSlice(
            DoctorOpPayload,
            a,
            op.payload_json,
            .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
        ) catch null;
        defer if (parsed_opt) |*p| p.deinit();

        var final_status: store.OpStatus = .aborted;
        var final_msg: ?[]const u8 = "reconciled by doctor --repair";

        if (parsed_opt) |parsed| {
            const pl = parsed.value;
            if (pl.git_ref) |git_ref| {
                if (op.op_type == .gc) {
                    if (pl.old_sha) |old_sha_str| {
                        if (git.parseShaHex(old_sha_str)) |old_sha| {
                            const ref_gone = blk: {
                                git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, git_ref, old_sha) catch |err| switch (err) {
                                    error.CasMismatch => break :blk resolveRefIfExists(a, env.io, ctx.repo.git_dir_path, git_ref, env.environ_map) == null,
                                    else => break :blk false,
                                };
                                orphan_refs_deleted += 1;
                                break :blk true;
                            };
                            if (ref_gone) {
                                if (pl.checkpoint_id) |cid| {
                                    if (store.deleteCheckpointRow(&ctx.db, cid)) |_| {
                                        final_status = .committed;
                                        final_msg = null;
                                    } else |_| {
                                        if (store.getCheckpointById(a, &ctx.db, cid)) |maybe_ckpt| {
                                            if (maybe_ckpt) |existing_val| {
                                                var existing = existing_val;
                                                existing.deinit(a);
                                                final_status = .needs_doctor;
                                                final_msg = "gc checkpoint row delete failed; retry doctor --repair";
                                            } else {
                                                final_status = .committed;
                                                final_msg = null;
                                            }
                                        } else |_| {
                                            final_status = .needs_doctor;
                                            final_msg = "gc checkpoint row delete failed; retry doctor --repair";
                                        }
                                    }
                                } else {
                                    final_status = .committed;
                                    final_msg = null;
                                }
                            } else {
                                final_status = .needs_doctor;
                                final_msg = "gc ref deletion failed; retry doctor --repair";
                            }
                        } else {
                            final_status = .needs_doctor;
                            final_msg = "gc payload has invalid old_sha";
                        }
                    } else {
                        final_status = .needs_doctor;
                        final_msg = "gc payload missing old_sha";
                    }
                } else if (op.op_type == .checkpoint) {
                    if (resolveRefIfExists(a, env.io, ctx.repo.git_dir_path, git_ref, env.environ_map)) |ref_sha| {
                        if (op.node_id) |nid| {
                            const already_in_db = hasCheckpointWithRef(a, &ctx.db, nid, git_ref);
                            if (already_in_db) {
                                final_status = .committed;
                                final_msg = null;
                            } else {
                                var node_opt = store.getNodeById(a, &ctx.db, nid) catch null;
                                defer if (node_opt) |*n| n.deinit(a);
                                const can_adopt = node_opt != null and node_opt.?.state == .ready and pl.seq != null;
                                if (can_adopt) {
                                    var adopted = false;
                                    const ckpt_id = store.generateId(a, "ckpt", env.io) catch null;
                                    if (ckpt_id) |cid| {
                                        defer a.free(cid);
                                        const now = commands.nowMs(env.io);
                                        adopted = adopt: {
                                            ctx.db.beginImmediate() catch break :adopt false;
                                            var ok_tx = false;
                                            defer if (!ok_tx) ctx.db.rollback();
                                            store.insertCheckpoint(&ctx.db, .{
                                                .checkpoint_id = cid,
                                                .node_id = nid,
                                                .seq = pl.seq.?,
                                                .kind = .checkpoint,
                                                .git_commit_sha = &ref_sha,
                                                .git_ref = git_ref,
                                                .parent_checkpoint_id = pl.parent_checkpoint_id,
                                                .message = pl.message orelse "recovered by doctor",
                                                .files_changed = 0,
                                                .created_at_ms = now,
                                            }) catch break :adopt false;
                                            store.updateNodeActiveCheckpoint(&ctx.db, nid, cid, false, now) catch break :adopt false;
                                            ctx.db.commit() catch break :adopt false;
                                            ok_tx = true;
                                            break :adopt true;
                                        };
                                    }
                                    if (adopted) {
                                        checkpoints_adopted += 1;
                                        final_status = .committed;
                                        final_msg = null;
                                    } else {
                                        final_status = .needs_doctor;
                                        final_msg = "checkpoint adoption failed; retry doctor --repair";
                                    }
                                } else {
                                    if (git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, git_ref, ref_sha)) |_| {
                                        orphan_refs_deleted += 1;
                                    } else |_| {
                                        final_status = .needs_doctor;
                                        final_msg = "checkpoint orphan ref deletion failed; retry doctor --repair";
                                    }
                                }
                            }
                        }
                    }
                } else if (op.op_type == .create or op.op_type == .fork) {
                    if (resolveRefIfExists(a, env.io, ctx.repo.git_dir_path, git_ref, env.environ_map)) |ref_sha| {
                        const in_db = if (op.node_id) |nid| hasCheckpointWithRef(a, &ctx.db, nid, git_ref) else false;
                        if (!in_db) {
                            if (git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, git_ref, ref_sha)) |_| {
                                orphan_refs_deleted += 1;
                            } else |_| {
                                final_status = .needs_doctor;
                                final_msg = "orphan base ref deletion failed; retry doctor --repair";
                            }
                        }
                    }
                }
            }
        }

        store.markOpStatus(&ctx.db, op.op_id, final_status, final_msg, commands.nowMs(env.io)) catch continue;
        if (final_status != .needs_doctor) {
            ops_reconciled += 1;
        }
    }

    // 2. Scan stuck (`creating` / `pruning`) nodes and mark them `corrupted` when no live PID holds them.
    const stuck = store.listStuckNodes(a, &ctx.db, ctx.repo.repo_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list stuck nodes", false, "");
    };
    defer store.freeRecords(store.CloneNodeRecord, a, stuck);

    for (stuck) |sn| {
        const pending_opt = store.getPendingOpForNode(a, &ctx.db, sn.node_id) catch null;
        if (pending_opt) |p_val| {
            var p = p_val;
            defer p.deinit(a);
            if (store.isPidAlive(p.pid)) continue;
        }
        dead_stuck_found += 1;
        if (issues.append(a, std.fmt.allocPrint(a, "stuck node {s} ({s}, state={s})", .{
            sn.name, sn.node_id, sn.state.asString(),
        }) catch continue)) |_| {} else |_| {}

        if (!do_repair) continue;

        var nlock_opt = (store.NodeLock.tryAcquire(env.io, ctx.locks_dir, sn.node_id) catch null) orelse continue;
        defer nlock_opt.release();

        // Check if node also has an orphaned base ref not registered in checkpoints.
        const base_ref = git.formatHiddenBaseRef(a, sn.node_id) catch null;
        if (base_ref) |br| {
            defer a.free(br);
            if (sn.state == .creating and !hasCheckpointWithRef(a, &ctx.db, sn.node_id, br)) {
                if (resolveRefIfExists(a, env.io, ctx.repo.git_dir_path, br, env.environ_map)) |sha| {
                    git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, br, sha) catch {};
                    orphan_refs_deleted += 1;
                }
            }
        }

        store.transitionNodeState(&ctx.db, sn.node_id, sn.state, .corrupted, null, commands.nowMs(env.io)) catch continue;
        stuck_nodes_marked += 1;
    }

    // 3. Scan & clean orphan `.work.tmp.*` directories inside canonical `ws_root`.
    var temp_found: usize = 0;
    var temp_removed: usize = 0;
    if (commands.realPathOwned(a, env.io, ctx.repo.ws_root_path)) |canon_ws| {
        defer a.free(canon_ws);
        const tr = scanAndRepairTempDirs(a, env.io, canon_ws, do_repair, &issues);
        temp_found = tr.found;
        temp_removed = tr.removed;
    } else |_| {}

    // 4. Detect & reclaim zombie `build_slot_leases` (dead PID or mismatched PID start time).
    var zombie_slots_found: usize = 0;
    var zombie_slots_reclaimed: usize = 0;
    if (store.listActiveBuildSlots(a, &ctx.db)) |slots_list| {
        defer {
            for (slots_list) |*s| s.deinit(a);
            a.free(slots_list);
        }
        for (slots_list) |s| {
            if (!store.isLeaseRecordAlive(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms)) {
                zombie_slots_found += 1;
                if (issues.append(a, std.fmt.allocPrint(a, "zombie build slot {d} (pid={d}, pgid={d}, adapter={s})", .{
                    s.slot_id, s.holder_pid, s.holder_pgid, s.adapter,
                }) catch continue)) |_| {} else |_| {}
            }
        }
        if (do_repair and zombie_slots_found > 0) {
            if (store.reclaimDeadBuildSlotsLocked(a, env.io, &ctx.db, ctx.locks_dir)) |rec| {
                zombie_slots_reclaimed = @intCast(rec);
            } else |_| {}
        }
    } else |_| {}

    // 5. Check & repair macOS Spotlight `.metadata_never_index` in `<ws_root>/` and each ready `<node_id>/`.
    var spotlight_missing: usize = 0;
    var spotlight_repaired: usize = 0;
    if (builtin.os.tag == .macos) {
        const ws_marker = Dir.path.join(a, &.{ ctx.repo.ws_root_path, ".metadata_never_index" }) catch null;
        defer if (ws_marker) |p| a.free(p);
        if (ws_marker) |mp| {
            const exists = (Dir.cwd().statFile(env.io, mp, .{ .follow_symlinks = false }) catch null) != null;
            if (!exists) {
                spotlight_missing += 1;
                if (std.fmt.allocPrint(a, "missing Spotlight marker: {s}", .{mp})) |msg| {
                    issues.append(a, msg) catch a.free(msg);
                } else |_| {}
                if (do_repair) {
                    if (Dir.cwd().createFile(env.io, mp, .{ .truncate = false })) |f_val| {
                        var f = f_val;
                        f.close(env.io);
                        spotlight_repaired += 1;
                    } else |_| {}
                }
            }
        }
        if (store.listNodes(a, &ctx.db, ctx.repo.repo_id, false)) |nodes_list| {
            defer store.freeRecords(store.CloneNodeRecord, a, nodes_list);
            for (nodes_list) |n| {
                if (n.node_kind != .workspace or n.state != .ready) continue;
                const node_dir = Dir.path.dirname(n.work_path) orelse continue;
                const mp = Dir.path.join(a, &.{ node_dir, ".metadata_never_index" }) catch continue;
                defer a.free(mp);
                const exists = (Dir.cwd().statFile(env.io, mp, .{ .follow_symlinks = false }) catch null) != null;
                if (!exists) {
                    spotlight_missing += 1;
                    if (issues.append(a, std.fmt.allocPrint(a, "missing Spotlight marker: {s}", .{mp}) catch continue)) |_| {} else |_| {}
                    if (do_repair) {
                        if (Dir.cwd().createFile(env.io, mp, .{ .truncate = false })) |f_val| {
                            var f = f_val;
                            f.close(env.io);
                            spotlight_repaired += 1;
                        } else |_| {}
                    }
                }
            }
        } else |_| {}
    }

    // 6. Report health of active language adapters.
    const AdapterHealthJson = struct {
        adapter_id: []const u8,
        ok: bool,
        summary: []const u8,
        missing_cache_tool: bool,
    };
    var adapter_json_list: std.ArrayList(AdapterHealthJson) = .empty;
    defer adapter_json_list.deinit(a);
    var parsed_cfg_opt: ?std.json.Parsed(core.MetafsConfig) = exec_env.loadMetafsConfig(a, env.io, ctx.repo.host_root_path, null) catch null;
    defer if (parsed_cfg_opt) |*p| p.deinit();
    const cfg: core.MetafsConfig = if (parsed_cfg_opt) |p| p.value else .{};
    const enabled_adapters_opt: ?[][]u8 = exec_env.resolveAdaptersForRepo(a, env.io, ctx.repo.host_root_path, ctx.repo.default_adapters_json, &cfg) catch null;
    defer if (enabled_adapters_opt) |list| adapter.deinitAdapterIds(a, list);
    const health_reports_opt: ?[]adapter.AdapterHealthReport = if (enabled_adapters_opt) |enabled|
        adapter.checkAllHealth(a, env.io, enabled, env.environ_map) catch null
    else
        null;
    defer if (health_reports_opt) |reps| adapter.deinitHealthReports(a, reps);
    if (health_reports_opt) |reps| {
        for (reps) |r| {
            adapter_json_list.append(a, .{
                .adapter_id = r.adapter_id,
                .ok = r.ok,
                .summary = r.summary,
                .missing_cache_tool = r.missing_cache_tool,
            }) catch {};
        }
    }

    const healthy = issues.items.len == 0 or (do_repair and
        ops_reconciled == dead_ops_found and
        stuck_nodes_marked == dead_stuck_found and
        temp_removed == temp_found and
        zombie_slots_reclaimed == zombie_slots_found and
        spotlight_repaired == spotlight_missing);

    if (env.json) {
        json_mod.writeOk(env.stdout, t_cmd, .{
            .healthy = healthy,
            .repair = args.repair,
            .dry_run = env.dry_run,
            .live_pending_ops = live_pending_ops,
            .ops_found = ops.len,
            .ops_reconciled = ops_reconciled,
            .orphan_refs_deleted = orphan_refs_deleted,
            .checkpoints_adopted = checkpoints_adopted,
            .stuck_nodes_found = stuck.len,
            .stuck_nodes_marked_corrupted = stuck_nodes_marked,
            .orphan_temp_dirs_found = temp_found,
            .orphan_temp_dirs_removed = temp_removed,
            .zombie_slots_found = zombie_slots_found,
            .zombie_slots_reclaimed = zombie_slots_reclaimed,
            .spotlight_markers_missing = spotlight_missing,
            .spotlight_markers_repaired = spotlight_repaired,
            .adapters = adapter_json_list.items,
            .issues = issues.items,
        }, &.{}) catch return .general_error;
    } else {
        env.stdout.print("doctor (repair={}, dry_run={}): healthy={} ops={d}/{d} refs_deleted={d} adopted={d} stuck={d}/{d} tmp={d}/{d} zombie_slots={d}/{d} spotlight={d}/{d}\n", .{
            args.repair, env.dry_run, healthy, ops_reconciled, ops.len, orphan_refs_deleted, checkpoints_adopted, stuck_nodes_marked, stuck.len, temp_removed, temp_found, zombie_slots_reclaimed, zombie_slots_found, spotlight_repaired, spotlight_missing,
        }) catch return .general_error;
        for (adapter_json_list.items) |ah| {
            env.stdout.print("  adapter {s}: ok={} ({s})\n", .{ ah.adapter_id, ah.ok, ah.summary }) catch return .general_error;
        }
        for (issues.items) |msg| {
            env.stdout.print("  - {s}\n", .{msg}) catch return .general_error;
        }
    }
    return .ok;
}
