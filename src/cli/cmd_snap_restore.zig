//! CLI v2 `snap` and `restore` command handlers and shared locked snapshot/restore engines.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const args_mod = @import("args.zig");
const json_mod = @import("json.zig");
const commands = @import("commands.zig");

const Io = std.Io;
const Dir = Io.Dir;
const cmd_ctx = @import("cmd_ctx.zig");
const cmd_fs = @import("cmd_fs.zig");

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
const realPathOwned = cmd_ctx.realPathOwned;
const refreshRoGitDirLocked = cmd_ctx.refreshRoGitDirLocked;
const resolveSnapshotTargetOrErr = cmd_ctx.resolveSnapshotTargetOrErr;
const resolveWorkspaceTargetOrErr = cmd_ctx.resolveWorkspaceTargetOrErr;
const serializeRestoreOp = cmd_ctx.serializeRestoreOp;
const serializeSnapRefWritten = cmd_ctx.serializeSnapRefWritten;
const serializeSnapWrite = cmd_ctx.serializeSnapWrite;
const clampFutureArtifactMtimes = cmd_fs.clampFutureArtifactMtimes;
const relPathMatchesAnyTreeFile = cmd_fs.relPathMatchesAnyTreeFile;
const scanMaxArtifactMtimeNs = cmd_fs.scanMaxArtifactMtimeNs;

pub const SnapOutcome = struct {
    seq: u64,
    sha: [40]u8,
    unchanged: bool,
    git_ref: []u8,
    branch_ref_written: ?[]u8 = null,
    files_changed: u64 = 0,
    tier: git.CheckpointTier = .tier0_clean,

    pub fn deinit(self: *SnapOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.git_ref);
        if (self.branch_ref_written) |b| allocator.free(b);
        self.* = undefined;
    }
};

fn findSeqForSha(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *RepoCtx,
    node_id: []const u8,
    sha: [40]u8,
    env_map: *const std.process.Environ.Map,
) u64 {
    if (store.getSnapshotCacheBySha(allocator, &ctx.db, node_id, &sha) catch null) |rec_val| {
        var rec = rec_val;
        defer rec.deinit(allocator);
        return @intCast(@max(@as(i64, 0), rec.seq));
    }
    if (git.readCommitTrailers(allocator, io, ctx.repo.git_dir_path, sha, env_map) catch null) |meta_val| {
        var meta = meta_val;
        defer meta.deinit(allocator);
        if (meta.seq) |s| return s;
    }
    return 0;
}

pub const SnapResult = union(enum) {
    ok: SnapOutcome,
    exit_code: core.ExitCode,
};

/// Captures a snapshot commit for `ws` while the caller holds `NodeLock(ws.node_id)`.
/// On failure emits the structured error itself and returns its exact `ExitCode`.
pub fn snapWorkspaceLocked(
    allocator: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    ws: *store.WorkspaceRecord,
    message: []const u8,
    reason: core.SnapshotReason,
    cmd_label: []const u8,
    op_id_out: ?*?[]u8,
    effects: *core.EffectsBuilder,
    owned_strings: *std.ArrayList([]u8),
    warnings: *std.ArrayList([]u8),
) SnapResult {
    if (ws.state != .ready) {
        return .{ .exit_code = cmd_ctx.emitWorkspaceNotReadyError(allocator, env, cmd_label, env.dry_run, "workspace", ws.name, ws.state) };
    }
    if (store.hasRecoverableOpForNode(&ctx.db, ws.node_id) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to inspect op_journal", false, "run `metafs sys doctor` to inspect state.db health") };
    }) {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "NODE_BUSY", "workspace has a pending or needs_doctor operation", true, "run `metafs sys doctor --repair` first") };
    }

    const parent_sha = git.parseShaHex(ws.cursor_commit_sha) orelse {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "INVALID_STATE", "workspace lacks valid cursor_commit_sha", false, "run `metafs sys doctor`") };
    };
    const head_ref = git.formatHeadRef(allocator, ws.node_id) catch return .{ .exit_code = .general_error };
    defer allocator.free(head_ref);
    const cursor_ref = git.formatCursorRef(allocator, ws.node_id) catch return .{ .exit_code = .general_error };
    defer allocator.free(cursor_ref);

    const head_sha_opt = git.readRefIfExists(allocator, env.io, ctx.repo.git_dir_path, head_ref, env.environ_map) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, "GIT_FAILED", "failed to inspect workspace head ref", false, "") };
    };
    const expected_old_sha: [40]u8 = head_sha_opt orelse git.zero_sha;

    var branch_ref_owned: ?[]u8 = null;
    defer if (branch_ref_owned) |b| allocator.free(b);
    var pin_sha_opt: ?[40]u8 = null;
    if (head_sha_opt) |hsha| {
        if (!std.mem.eql(u8, &hsha, &parent_sha)) {
            const old_seq = findSeqForSha(allocator, env.io, ctx, ws.node_id, hsha, env.environ_map);
            branch_ref_owned = git.formatBranchRef(allocator, ws.node_id, old_seq) catch return .{ .exit_code = .general_error };
            pin_sha_opt = hsha;
        }
    }

    const next_seq_u64: u64 = @intCast(@max(@as(i64, 1), ws.next_seq));
    const oid = store.generateId(allocator, "op", env.io) catch return .{ .exit_code = .general_error };
    var oid_transferred = false;
    defer if (!oid_transferred) allocator.free(oid);

    const pin_sha_slice: ?[]const u8 = if (pin_sha_opt) |*ps| ps[0..] else null;
    const payload = serializeSnapWrite(allocator, .{
        .seq = next_seq_u64,
        .git_ref = head_ref,
        .expected_old_sha = &expected_old_sha,
        .parent_sha = &parent_sha,
        .pin_ref = branch_ref_owned,
        .pin_sha = pin_sha_slice,
        .message = message,
    }) catch |err| switch (err) {
        error.InvariantViolation => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "INTERNAL_INVARIANT_VIOLATION", "snap op payload violated runtime invariant", false, "") },
        else => return .{ .exit_code = .general_error },
    };
    defer allocator.free(payload);

    store.beginOp(&ctx.db, oid, ctx.repo.repo_id, ws.node_id, .snap, .write_snap, payload, currentPid(), nowMs(env.io)) catch |err| switch (err) {
        error.PendingOpExists => {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "NODE_BUSY", "another operation is pending on this workspace", true, "retry shortly") };
        },
        error.InvalidStateTransition, error.InvariantViolation => {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "INTERNAL_INVARIANT_VIOLATION", "snap op state machine rejected beginOp", false, "") };
        },
        else => {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "JOURNAL_FAILED", "failed to record snap op", true, "retry") };
        },
    };
    var op_done = false;
    var ref_published = false;
    defer if (!op_done) {
        store.finishOp(
            &ctx.db,
            oid,
            if (ref_published) .needs_doctor else .aborted,
            if (ref_published) "snap ref published but DB finalize failed; run sys doctor --repair" else "snap failed",
            nowMs(env.io),
        ) catch {};
    };

    var eph = loadNodeEphemeralExcludes(allocator, &ctx.db, ws.node_id) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to load ephemeral excludes", false, "") };
    };
    defer eph.deinit(allocator);

    const g_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, eph.patterns);
    var res = git.createCheckpointAtRef(allocator, env.io, g_env, ws.node_id, .{
        .git_ref = head_ref,
        .expected_old_sha = expected_old_sha,
        .pin_ref = branch_ref_owned,
        .pin_sha = pin_sha_opt,
        .out_ref_published = &ref_published,
        .seq = next_seq_u64,
        .node_id = ws.node_id,
        .public_base_sha = if (ws.public_base_sha) |pbs| git.parseShaHex(pbs) else null,
        .host_dirty = ws.host_dirty_state != .clean,
    }, &parent_sha, message) catch |err| {
        const msg = std.fmt.allocPrint(allocator, "failed to create snapshot ({s})", .{@errorName(err)}) catch "failed to create snapshot";
        defer if (!std.mem.eql(u8, msg, "failed to create snapshot")) allocator.free(msg);
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, "GIT_FAILED", msg, false, "run `metafs status <ws>` and verify no nested `.git` directory or unreadable file blocks snapshot") };
    };
    defer res.deinit(allocator);

    const now = nowMs(env.io);
    if (res.unchanged) {
        store.finishOp(&ctx.db, oid, .committed, null, now) catch {};
        op_done = true;
        core.rv.hit(.snap_unchanged_noop);
        if (op_id_out) |out| {
            out.* = oid;
            oid_transferred = true;
        }
        const cur_seq = findSeqForSha(allocator, env.io, ctx, ws.node_id, parent_sha, env.environ_map);
        const ro_opt = refreshRoGitDirLocked(allocator, env.io, ctx, ws, env.environ_map, effects, owned_strings, warnings);
        if (ro_opt) |ro| allocator.free(ro);
        const ref_dup = allocator.dupe(u8, head_ref) catch return .{ .exit_code = .general_error };
        return .{ .ok = .{
            .seq = cur_seq,
            .sha = parent_sha,
            .unchanged = true,
            .git_ref = ref_dup,
            .files_changed = 0,
            .tier = res.tier,
        } };
    }

    ref_published = true;
    const rp = serializeSnapRefWritten(allocator, .{
        .seq = next_seq_u64,
        .git_ref = res.git_ref,
        .expected_old_sha = &expected_old_sha,
        .proposed_sha = &res.commit_sha,
        .parent_sha = &parent_sha,
        .pin_ref = branch_ref_owned,
        .pin_sha = pin_sha_slice,
        .message = message,
    }) catch |err| switch (err) {
        error.InvariantViolation => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "INTERNAL_INVARIANT_VIOLATION", "snap ref_written payload violated runtime invariant", false, "") },
        else => return .{ .exit_code = .general_error },
    };
    defer allocator.free(rp);
    store.updateOpStep(&ctx.db, oid, .ref_written, rp, now) catch |err| switch (err) {
        error.InvalidStateTransition, error.InvariantViolation => {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "INTERNAL_INVARIANT_VIOLATION", "snap op state machine rejected ref_written step", false, "") };
        },
        else => {},
    };
    if (comptime builtin.is_test) {
        if (commands.test_failpoint == .snap_after_ref_written) {
            commands.test_failpoint = .none;
            op_done = true;
            return .{ .exit_code = .general_error };
        }
    }

    ctx.db.beginImmediate() catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_TX_FAILED", "failed to begin snap finalize tx", true, "retry") };
    };
    var committed = false;
    defer if (!committed) ctx.db.rollback();

    const reserved_seq = store.incrementWorkspaceNextSeq(&ctx.db, ws.node_id, now) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to increment workspace next_seq", false, "") };
    };
    store.insertSnapshotCache(&ctx.db, .{
        .node_id = ws.node_id,
        .seq = @intCast(next_seq_u64),
        .git_commit_sha = &res.commit_sha,
        .kind = .snap,
        .parent_commit_sha = &parent_sha,
        .message = message,
        .files_changed = @intCast(res.files_changed),
        .born_dirty = false,
        .created_at_ms = now,
    }) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to update snapshot_cache", false, "") };
    };
    store.updateWorkspaceCursor(&ctx.db, ws.node_id, &res.commit_sha, false, now) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to update workspace cursor", false, "") };
    };
    store.finishOp(&ctx.db, oid, .committed, null, now) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "JOURNAL_FAILED", "failed to finalize snap op", false, "") };
    };
    ctx.db.commit() catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_COMMIT_FAILED", "failed to commit snap tx", true, "retry") };
    };
    committed = true;
    op_done = true;
    if (branch_ref_owned != null) {
        core.rv.hit(.snap_divergent_branch_ref);
    } else {
        core.rv.hit(.snap_linear_advance);
    }
    if (op_id_out) |out| {
        out.* = oid;
        oid_transferred = true;
    }

    // Update in-memory workspace cursor & next_seq.
    allocator.free(ws.cursor_commit_sha);
    ws.cursor_commit_sha = allocator.dupe(u8, &res.commit_sha) catch return .{ .exit_code = .general_error };
    ws.next_seq = @max(ws.next_seq, reserved_seq + 1);

    // Clear redundant cursor ref now that head covers the new snap commit.
    if (git.readRefIfExists(allocator, env.io, ctx.repo.git_dir_path, cursor_ref, env.environ_map) catch null) |csha| {
        if (git.deleteRefCas(allocator, env.io, ctx.repo.git_dir_path, cursor_ref, csha, env.environ_map)) |_| {
            const cr_s = ownStr(allocator, owned_strings, cursor_ref) catch cursor_ref;
            const cs_s = ownStr(allocator, owned_strings, &csha) catch "";
            effects.addRefDeleted(allocator, .{ .ref = cr_s, .old_sha = cs_s }) catch {};
        } else |_| {}
    }

    // Record Effects.
    const sha_s = ownStr(allocator, owned_strings, &res.commit_sha) catch "";
    const nid_s = ownStr(allocator, owned_strings, ws.node_id) catch ws.node_id;
    const name_s = ownStr(allocator, owned_strings, ws.name) catch ws.name;
    const hr_s = ownStr(allocator, owned_strings, head_ref) catch head_ref;
    const old_head_s: ?[]const u8 = if (head_sha_opt) |hs| (ownStr(allocator, owned_strings, &hs) catch null) else null;

    effects.addSnapshotCreated(allocator, .{
        .sha = sha_s,
        .node_id = nid_s,
        .seq = next_seq_u64,
        .kind = .snap,
        .reason = reason,
    }) catch {};
    if (branch_ref_owned) |br| {
        const br_s = ownStr(allocator, owned_strings, br) catch br;
        const ps_s = ownStr(allocator, owned_strings, &pin_sha_opt.?) catch "";
        effects.addRefWritten(allocator, .{ .ref = br_s, .old_sha = null, .new_sha = ps_s }) catch {};
    }
    effects.addRefWritten(allocator, .{ .ref = hr_s, .old_sha = old_head_s, .new_sha = sha_s }) catch {};
    effects.addWorkspaceMutated(allocator, .{ .node_id = nid_s, .name = name_s, .action = .snapped }) catch {};
    effects.addFacet(allocator, .git_refs) catch {};

    const ro_opt = refreshRoGitDirLocked(allocator, env.io, ctx, ws, env.environ_map, effects, owned_strings, warnings);
    if (ro_opt) |ro| allocator.free(ro);

    const ref_dup = allocator.dupe(u8, head_ref) catch return .{ .exit_code = .general_error };
    errdefer allocator.free(ref_dup);
    const br_dup: ?[]u8 = if (branch_ref_owned) |b| (allocator.dupe(u8, b) catch null) else null;
    return .{ .ok = .{
        .seq = next_seq_u64,
        .sha = res.commit_sha,
        .unchanged = false,
        .git_ref = ref_dup,
        .branch_ref_written = br_dup,
        .files_changed = res.files_changed,
        .tier = res.tier,
    } };
}

// ---------------------------------------------------------------------------
// Command: snap
// ---------------------------------------------------------------------------

pub fn cmdSnap(env: ExecEnv, args: args_mod.SnapArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "snap";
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

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer freeOwnedStrs(a, &owned_strs);
    var warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (warnings.items) |w| a.free(w);
        warnings.deinit(a);
    }

    if (env.dry_run) {
        if (ws.state != .ready) {
            return cmd_ctx.emitWorkspaceNotReadyError(a, env, t_cmd, true, "workspace", ws.name, ws.state);
        }
        const cur_sha = git.parseShaHex(ws.cursor_commit_sha) orelse {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, env.dry_run, "INVALID_STATE", "workspace lacks valid cursor_commit_sha", false, "run `metafs sys doctor`");
        };
        var eph = loadNodeEphemeralExcludes(a, &ctx.db, ws.node_id) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DB_QUERY_FAILED", "failed to load ephemeral excludes", false, "");
        };
        defer eph.deinit(a);
        const g_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, eph.patterns);
        const clean = git.isWorkTreeCleanAgainst(a, env.io, g_env, &cur_sha) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, env.dry_run, "GIT_FAILED", "failed to check workspace cleanliness", false, "");
        };
        const head_ref = git.formatHeadRef(a, ws.node_id) catch return .general_error;
        defer a.free(head_ref);
        const pred_seq: u64 = if (clean)
            findSeqForSha(a, env.io, &ctx, ws.node_id, cur_sha, env.environ_map)
        else
            @intCast(@max(@as(i64, 1), ws.next_seq));
        var branch_ref_pred: ?[]u8 = null;
        defer if (branch_ref_pred) |b| a.free(b);
        if (!clean) {
            const head_sha_opt = git.readRefIfExists(a, env.io, ctx.repo.git_dir_path, head_ref, env.environ_map) catch null;
            if (head_sha_opt) |hsha| {
                if (!std.mem.eql(u8, &hsha, &cur_sha)) {
                    const old_seq = findSeqForSha(a, env.io, &ctx, ws.node_id, hsha, env.environ_map);
                    branch_ref_pred = git.formatBranchRef(a, ws.node_id, old_seq) catch null;
                    if (branch_ref_pred) |br| {
                        effects.addRefWritten(a, .{ .ref = ownStr(a, &owned_strs, br) catch "", .old_sha = null, .new_sha = ownStr(a, &owned_strs, &hsha) catch "" }) catch {};
                    }
                }
            }
            effects.addSnapshotCreated(a, .{
                .sha = ownStr(a, &owned_strs, &cur_sha) catch "",
                .node_id = ownStr(a, &owned_strs, ws.node_id) catch "",
                .seq = pred_seq,
                .kind = .snap,
                .reason = .explicit,
            }) catch {};
            effects.addRefWritten(a, .{
                .ref = ownStr(a, &owned_strs, head_ref) catch "",
                .old_sha = if (head_sha_opt) |hs| (ownStr(a, &owned_strs, &hs) catch null) else null,
                .new_sha = ownStr(a, &owned_strs, &cur_sha) catch "",
            }) catch {};
            effects.addWorkspaceMutated(a, .{
                .node_id = ownStr(a, &owned_strs, ws.node_id) catch "",
                .name = ownStr(a, &owned_strs, ws.name) catch "",
                .action = .snapped,
            }) catch {};
            effects.addFacet(a, .git_refs) catch {};
        }
        const node_dir = Dir.path.dirname(ws.work_path) orelse ctx.repo.ws_root_path;
        const ro_pred = Dir.path.join(a, &.{ node_dir, "ro-gitdir" }) catch "";
        if (ro_pred.len > 0) {
            effects.addRuntimePath(a, ownStr(a, &owned_strs, ro_pred) catch "") catch {};
            effects.addFacet(a, .runtime) catch {};
            a.free(ro_pred);
        }
        const next_seq_pred: i64 = if (clean) ws.next_seq else @max(ws.next_seq, @as(i64, @intCast(pred_seq + 1)));
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, .{
                .node_id = ws.node_id,
                .name = ws.name,
                .seq = pred_seq,
                .git_commit_sha = cur_sha[0..],
                .git_ref = head_ref,
                .branch_ref_written = branch_ref_pred,
                .files_changed = @as(u64, 0),
                .unchanged = clean,
                .next_seq = next_seq_pred,
                .tier = "tier0_clean",
            }, effects.build(), warnings.items);
        }
        env.stdout.print("dry-run snap {s}: unchanged={} seq={d}\n", .{ ws.name, clean, pred_seq }) catch return .general_error;
        return .ok;
    }

    var nlock = store.NodeLock.acquire(env.io, ctx.locks_dir, ws.node_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire node lock", true, "retry");
    };
    defer nlock.release();

    const reloaded = (store.getWorkspaceById(a, &ctx.db, ws.node_id) catch return .general_error) orelse {
        return emitDeletedHintOrNotFound(a, env, &ctx, t_cmd, "TARGET_NOT_FOUND", ws.name, false);
    };
    ws.deinit(a);
    ws = reloaded;
    hydrateWs(a, ctx.repo_store, &ws);

    var op_id_owned: ?[]u8 = null;
    defer if (op_id_owned) |o| a.free(o);
    var out = switch (snapWorkspaceLocked(a, env, &ctx, &ws, args.message, .explicit, t_cmd, &op_id_owned, &effects, &owned_strs, &warnings)) {
        .ok => |s| s,
        .exit_code => |code| return code,
    };
    defer out.deinit(a);

    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id_owned, false, .{
            .node_id = ws.node_id,
            .name = ws.name,
            .seq = out.seq,
            .git_commit_sha = out.sha[0..],
            .git_ref = out.git_ref,
            .branch_ref_written = out.branch_ref_written,
            .files_changed = out.files_changed,
            .unchanged = out.unchanged,
            .next_seq = ws.next_seq,
            .tier = @tagName(out.tier),
        }, effects.build(), warnings.items);
    }
    if (out.unchanged) {
        env.stdout.print("unchanged (cursor={s})\n", .{out.sha[0..]}) catch return .general_error;
    } else {
        env.stdout.print("snap ckpt-{d} ({s}) files_changed={d}\n", .{ out.seq, out.sha[0..], out.files_changed }) catch return .general_error;
    }
    for (warnings.items) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: restore (incl. 6-step external `cursor-next` protocol, RFC §5.2.1)
// ---------------------------------------------------------------------------

fn isCommitCoveredByNodeRefs(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *RepoCtx,
    node_id: []const u8,
    base_sha_str: []const u8,
    target_sha: [40]u8,
    env_map: *const std.process.Environ.Map,
) bool {
    if (git.parseShaHex(base_sha_str)) |bsha| {
        if (std.mem.eql(u8, &bsha, &target_sha)) return true;
    }
    if (store.getSnapshotCacheBySha(allocator, &ctx.db, node_id, &target_sha) catch null) |rec_val| {
        var rec = rec_val;
        rec.deinit(allocator);
        return true;
    }
    const prefix = std.fmt.allocPrint(allocator, "refs/metafs/nodes/{s}/", .{node_id}) catch return false;
    defer allocator.free(prefix);
    const refs = git.listMetafsRefs(allocator, io, ctx.repo.git_dir_path, prefix, env_map) catch return false;
    defer git.freeRefEntries(allocator, refs);
    for (refs) |r| {
        if (std.mem.endsWith(u8, r.name, "/cursor") or std.mem.endsWith(u8, r.name, "/cursor-next")) continue;
        if (std.mem.eql(u8, &r.sha, &target_sha)) return true;
        var mb = git.runBareGit(allocator, io, ctx.repo.git_dir_path, &.{ "merge-base", "--is-ancestor", &target_sha, &r.sha }, true, env_map) catch continue;
        defer mb.deinit(allocator);
        if (mb.exit_code == 0) return true;
    }
    return false;
}

pub const RestoreOutcome = struct {
    node_id: []u8,
    name: []u8,
    target_commit_sha: [40]u8,
    external_snapshot: bool,
    build_generation: i64,
    pre_snap_sha: ?[40]u8 = null,
    pre_snap_seq: ?u64 = null,
    tracked_restored: u64,
    tracked_deleted: u64,
    seeds_preserved: u64,
    local_ignored_preserved: u64,
    local_ignored_deleted: u64,
    ephemeral_preserved: u64,
    ephemeral_deleted: u64,
    untracked_deleted: u64,
    bumped_mtime_ns: i128,

    pub fn deinit(self: *RestoreOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.node_id);
        allocator.free(self.name);
        self.* = undefined;
    }
};

pub const RestoreResult = union(enum) {
    ok: RestoreOutcome,
    exit_code: core.ExitCode,
};

pub fn restoreWorkspaceInternal(
    allocator: std.mem.Allocator,
    env: ExecEnv,
    ctx: *RepoCtx,
    ws_in: *store.WorkspaceRecord,
    target_sha: [40]u8,
    discard_changes: bool,
    snap_first: bool,
    clean_ignored: bool,
    clean_build: bool,
    cmd_label: []const u8,
    dry_run: bool,
    op_id_out: *?[]u8,
    effects: *core.EffectsBuilder,
    owned_strings: *std.ArrayList([]u8),
    warnings: *std.ArrayList([]u8),
) RestoreResult {
    var ws_local: ?store.WorkspaceRecord = null;
    defer if (ws_local) |*w| w.deinit(allocator);
    var ws: *store.WorkspaceRecord = ws_in;

    var nlock_opt: ?store.NodeLock = null;
    defer if (nlock_opt) |*l| l.release();

    if (!dry_run) {
        nlock_opt = store.NodeLock.acquire(env.io, ctx.locks_dir, ws.node_id) catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "LOCK_FAILED", "failed to acquire node lock", true, "retry") };
        };
        const reloaded = (store.getWorkspaceById(allocator, &ctx.db, ws.node_id) catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to reload workspace", false, "") };
        }) orelse {
            return .{ .exit_code = emitDeletedHintOrNotFound(allocator, env, ctx, cmd_label, "TARGET_NOT_FOUND", ws.name, false) };
        };
        ws_local = reloaded;
        hydrateWs(allocator, ctx.repo_store, &ws_local.?);
        ws = &ws_local.?;
    }

    if (ws.state != .ready) {
        return .{ .exit_code = cmd_ctx.emitWorkspaceNotReadyError(allocator, env, cmd_label, dry_run, "workspace", ws.name, ws.state) };
    }

    const ws_token: []const u8 = ws.host_alloc_token orelse ws.node_id;
    // Lock hierarchy check for active leases (pure host ledger) / pending ops (project DB).
    if (!dry_run) {
        if (store.hasRecoverableOpForNode(&ctx.db, ws.node_id) catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to check recoverable ops", false, "") };
        }) {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "NODE_BUSY", "workspace has a pending or needs_doctor operation", true, "run `metafs sys doctor --repair` first") };
        }
        if (hasActiveBuildLeasesComposite(allocator, env.io, ctx, ws_token, true) catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to check active build leases", false, "") };
        }) {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before restoring") };
        }
    } else if (hasActiveBuildLeasesComposite(allocator, env.io, ctx, ws_token, false) catch false) {
        return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, dry_run, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before restoring") };
    }

    // Dirty worktree gate (tracked + index + untracked non-ephemeral).
    var eph_excl = loadNodeEphemeralExcludes(allocator, &ctx.db, ws.node_id) catch {
        return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, cmd_label, dry_run, "DB_QUERY_FAILED", "failed to load ephemeral excludes", false, "") };
    };
    defer eph_excl.deinit(allocator);
    const clean_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, eph_excl.patterns);
    const cur_sha = git.parseShaHex(ws.cursor_commit_sha) orelse {
        return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, dry_run, "INVALID_STATE", "workspace lacks valid cursor_commit_sha", false, "") };
    };
    const is_clean = git.isWorkTreeCleanAgainst(allocator, env.io, clean_env, &cur_sha) catch {
        return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, dry_run, "GIT_FAILED", "failed to inspect workspace cleanliness", false, "") };
    };

    var pre_snap_sha: ?[40]u8 = null;
    var pre_snap_seq: ?u64 = null;
    if (!is_clean) {
        if (!discard_changes and !snap_first) {
            return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, dry_run, "DIRTY_WORKTREE", "workspace has uncommitted or untracked changes", false, "pass --snap-first to save them or --discard-changes to discard them") };
        }
        if (snap_first) {
            if (dry_run) {
                const pred_seq: u64 = @intCast(@max(@as(i64, 1), ws.next_seq));
                pre_snap_sha = cur_sha;
                pre_snap_seq = pred_seq;
                const hr = git.formatHeadRef(allocator, ws.node_id) catch return .{ .exit_code = .general_error };
                defer allocator.free(hr);
                effects.addSnapshotCreated(allocator, .{
                    .sha = ownStr(allocator, owned_strings, &cur_sha) catch "",
                    .node_id = ownStr(allocator, owned_strings, ws.node_id) catch "",
                    .seq = pred_seq,
                    .kind = .snap,
                    .reason = .snap_first,
                }) catch {};
                effects.addRefWritten(allocator, .{
                    .ref = ownStr(allocator, owned_strings, hr) catch "",
                    .old_sha = null,
                    .new_sha = ownStr(allocator, owned_strings, &cur_sha) catch "",
                }) catch {};
            } else {
                const msg = std.fmt.allocPrint(allocator, "pre-restore snapshot for {s}", .{ws.name}) catch return .{ .exit_code = .general_error };
                defer allocator.free(msg);
                var snap_out = switch (snapWorkspaceLocked(allocator, env, ctx, ws, msg, .snap_first, cmd_label, null, effects, owned_strings, warnings)) {
                    .ok => |s| s,
                    .exit_code => |code| return .{ .exit_code = code },
                };
                defer snap_out.deinit(allocator);
                pre_snap_sha = snap_out.sha;
                pre_snap_seq = snap_out.seq;
            }
        }
    }

    const external_snapshot = !isCommitCoveredByNodeRefs(allocator, env.io, ctx, ws.node_id, ws.base_commit_sha, target_sha, env.environ_map);
    const cursor_ref = git.formatCursorRef(allocator, ws.node_id) catch return .{ .exit_code = .general_error };
    defer allocator.free(cursor_ref);
    const cursor_next_ref = git.formatCursorNextRef(allocator, ws.node_id) catch return .{ .exit_code = .general_error };
    defer allocator.free(cursor_next_ref);

    // Re-verify external target reachability & closure before touching anything.
    if (external_snapshot) {
        const ok_reach = git.verifyCommitReachableAndClosed(allocator, env.io, ctx.repo.git_dir_path, target_sha, env.environ_map) catch false;
        if (!ok_reach) {
            return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, dry_run, "OBJECT_PRUNED", "external target commit is missing, corrupt, or unreachable", false, "pin commits before host git gc") };
        }
    }

    const existing_cursor = git.readRefIfExists(allocator, env.io, ctx.repo.git_dir_path, cursor_ref, env.environ_map) catch null;

    var op_id_owned: ?[]u8 = null;
    var op_transferred = false;
    defer if (!op_transferred) {
        if (op_id_owned) |o| allocator.free(o);
    };
    var op_done = false;
    var step3_committed = false;
    var pinned_direct = false;
    var pinned_next = false;
    var work_mutated = false;
    defer if (!dry_run and !op_done and op_id_owned != null) {
        if (!step3_committed and !work_mutated and (pinned_direct or pinned_next)) {
            const ref_to_unpin = if (pinned_next) cursor_next_ref else cursor_ref;
            if (git.deleteRefCas(allocator, env.io, ctx.repo.git_dir_path, ref_to_unpin, target_sha, env.environ_map)) |_| {
                if (pinned_next) pinned_next = false else pinned_direct = false;
            } else |_| {}
        }
        const status: store.OpStatus = if (step3_committed or pinned_direct or pinned_next) .needs_doctor else .aborted;
        const msg = if (step3_committed) "restore committed in DB; cursor promotion pending sys doctor --repair" else "restore failed before cursor commit";
        store.finishOp(&ctx.db, op_id_owned.?, status, msg, nowMs(env.io)) catch {};
    };

    if (!dry_run) {
        const oid = store.generateId(allocator, "op", env.io) catch return .{ .exit_code = .general_error };
        op_id_owned = oid;
        const old_sha_s: ?[]const u8 = if (existing_cursor) |*ec| ec[0..] else &git.zero_sha;
        const payload = serializeRestoreOp(allocator, .{
            .cursor_ref = cursor_ref,
            .cursor_next_ref = cursor_next_ref,
            .old_sha = old_sha_s.?,
            .new_sha = &target_sha,
            .external = external_snapshot,
        }) catch |err| switch (err) {
            error.InvariantViolation => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "INTERNAL_INVARIANT_VIOLATION", "restore op payload violated runtime invariant", false, "") },
            else => return .{ .exit_code = .general_error },
        };
        defer allocator.free(payload);

        if (hasActiveBuildLeasesComposite(allocator, env.io, ctx, ws_token, true) catch false) {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "ACTIVE_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit") };
        }
        ctx.db.beginImmediate() catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_TX_FAILED", "failed to begin restore tx", true, "retry") };
        };
        var tx_ok = false;
        defer if (!tx_ok) ctx.db.rollback();
        if (store.hasRecoverableOpForNode(&ctx.db, ws.node_id) catch false) {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "NODE_BUSY", "workspace has a pending or needs_doctor op", true, "run `metafs sys doctor --repair`") };
        }
        store.beginOp(&ctx.db, oid, ctx.repo.repo_id, ws.node_id, .restore, if (external_snapshot) .pin_cursor else .checkout, payload, currentPid(), nowMs(env.io)) catch |err| switch (err) {
            error.PendingOpExists => {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd_label, "NODE_BUSY", "another op is pending on this workspace", true, "retry") };
            },
            error.InvalidStateTransition, error.InvariantViolation => {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "INTERNAL_INVARIANT_VIOLATION", "restore op state machine rejected beginOp", false, "") };
            },
            else => {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "JOURNAL_FAILED", "failed to record restore op", true, "retry") };
            },
        };
        ctx.db.commit() catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_COMMIT_FAILED", "failed to commit restore reservation", true, "retry") };
        };
        tx_ok = true;

        // Step 1 (external): pin cursor (when absent) or cursor-next (when cursor exists), then re-verify reachability.
        if (external_snapshot) {
            const ref_written = if (existing_cursor == null) cursor_ref else cursor_next_ref;
            if (existing_cursor == null) {
                git.updateRefCas(allocator, env.io, ctx.repo.git_dir_path, cursor_ref, target_sha, git.zero_sha, env.environ_map) catch {
                    return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, dry_run, "REF_CAS_CONFLICT", "failed to pin cursor ref for external restore", true, "retry") };
                };
                pinned_direct = true;
            } else {
                git.updateRefCas(allocator, env.io, ctx.repo.git_dir_path, cursor_next_ref, target_sha, git.zero_sha, env.environ_map) catch {
                    return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, dry_run, "REF_CAS_CONFLICT", "failed to pin cursor-next ref for external restore", true, "retry or run `metafs sys doctor --repair`") };
                };
                pinned_next = true;
            }
            const post_pin_ok = git.verifyCommitReachableAndClosed(allocator, env.io, ctx.repo.git_dir_path, target_sha, env.environ_map) catch false;
            if (!post_pin_ok) {
                var cas_del_ok = true;
                git.deleteRefCas(allocator, env.io, ctx.repo.git_dir_path, ref_written, target_sha, env.environ_map) catch {
                    cas_del_ok = false;
                };
                if (cas_del_ok) {
                    if (pinned_next) pinned_next = false else pinned_direct = false;
                }
                return .{ .exit_code = json_mod.emitErrorDry(
                    env.stdout,
                    env.stderr,
                    env.json,
                    .git_conflict,
                    cmd_label,
                    dry_run,
                    "OBJECT_PRUNED",
                    if (cas_del_ok) "external target commit vanished after restore pin; rolled back ref" else "external target commit vanished after restore pin and ref rollback failed",
                    false,
                    if (cas_del_ok) "pin commits before host git gc" else "run `metafs sys doctor --repair`",
                ) };
            }
            effects.addRefWritten(allocator, .{
                .ref = ownStr(allocator, owned_strings, ref_written) catch "",
                .old_sha = null,
                .new_sha = ownStr(allocator, owned_strings, &target_sha) catch "",
            }) catch {};
            store.updateOpStep(&ctx.db, oid, if (pinned_next) .cursor_next_pinned else .cursor_pinned_direct, payload, nowMs(env.io)) catch |err| switch (err) {
                error.InvalidStateTransition, error.InvariantViolation => {
                    return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, cmd_label, dry_run, "INTERNAL_INVARIANT_VIOLATION", "restore op state machine rejected cursor pin step", false, "") };
                },
                else => {
                    return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, cmd_label, dry_run, "JOURNAL_FAILED", "failed to update restore op step after pinning ref", true, "run `metafs sys doctor --repair`") };
                },
            };
            if (comptime builtin.is_test) {
                if (commands.test_failpoint == .restore_after_cursor_next_pinned) {
                    commands.test_failpoint = .none;
                    op_done = true;
                    return .{ .exit_code = .general_error };
                }
            }
        }
    } else if (external_snapshot) {
        if (existing_cursor == null) {
            effects.addRefWritten(allocator, .{
                .ref = ownStr(allocator, owned_strings, cursor_ref) catch "",
                .old_sha = null,
                .new_sha = ownStr(allocator, owned_strings, &target_sha) catch "",
            }) catch {};
        } else {
            effects.addRefWritten(allocator, .{
                .ref = ownStr(allocator, owned_strings, cursor_next_ref) catch "",
                .old_sha = null,
                .new_sha = ownStr(allocator, owned_strings, &target_sha) catch "",
            }) catch {};
            effects.addRefWritten(allocator, .{
                .ref = ownStr(allocator, owned_strings, cursor_ref) catch "",
                .old_sha = ownStr(allocator, owned_strings, &existing_cursor.?) catch null,
                .new_sha = ownStr(allocator, owned_strings, &target_sha) catch "",
            }) catch {};
            effects.addRefDeleted(allocator, .{
                .ref = ownStr(allocator, owned_strings, cursor_next_ref) catch "",
                .old_sha = ownStr(allocator, owned_strings, &target_sha) catch "",
            }) catch {};
        }
    } else if (existing_cursor) |ec| {
        effects.addRefDeleted(allocator, .{
            .ref = ownStr(allocator, owned_strings, cursor_ref) catch "",
            .old_sha = ownStr(allocator, owned_strings, &ec) catch "",
        }) catch {};
    }

    // Prepare seeds & ephemeral list for rollbackWorkspace.
    const seeds = store.listSeedEntries(allocator, &ctx.db, ws.node_id) catch return .{ .exit_code = .general_error };
    defer store.freeRecords(store.SeedEntryRecord, allocator, seeds);
    const pols = store.listPolicyEntries(allocator, &ctx.db, ws.node_id) catch return .{ .exit_code = .general_error };
    defer store.freeRecords(store.PolicyEntryRecord, allocator, pols);

    const seed_paths = allocator.alloc([]const u8, seeds.len) catch return .{ .exit_code = .general_error };
    defer allocator.free(seed_paths);
    for (seeds, 0..) |s, i| seed_paths[i] = s.rel_path;

    var eph_list: std.ArrayList([]const u8) = .empty;
    defer eph_list.deinit(allocator);
    for (pols) |p| {
        if (p.policy == .ephemeral) eph_list.append(allocator, p.rel_path) catch return .{ .exit_code = .general_error };
    }

    var scan_res = scanMaxArtifactMtimeNs(allocator, env.io, ws.work_path, eph_list.items);
    defer scan_res.deinit(allocator);
    for (scan_res.warnings.items) |sw| {
        if (allocator.dupe(u8, sw)) |w| warnings.append(allocator, w) catch allocator.free(w) else |_| {}
    }

    var cleanable_eph_list: std.ArrayList([]const u8) = .empty;
    defer cleanable_eph_list.deinit(allocator);
    if (clean_build) {
        const target_tree_files = git.listTreeFiles(allocator, env.io, ctx.repo.git_dir_path, &target_sha, env.environ_map) catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, "GIT_FAILED", "failed to list tracked files in restore target for --clean-build", false, "") };
        };
        defer git.freeStringSlice(allocator, target_tree_files);
        for (eph_list.items) |rel| {
            if (relPathMatchesAnyTreeFile(rel, target_tree_files)) {
                const msg = std.fmt.allocPrint(allocator, "clean-build skipped '{s}' because it contains tracked files in target snapshot", .{rel}) catch continue;
                warnings.append(allocator, msg) catch allocator.free(msg);
                continue;
            }
            cleanable_eph_list.append(allocator, rel) catch return .{ .exit_code = .general_error };
        }
    } else {
        cleanable_eph_list.appendSlice(allocator, eph_list.items) catch return .{ .exit_code = .general_error };
    }

    var effective_artifact_max_mtime_ns = scan_res.max_mtime_ns;
    if (!dry_run and !clean_build) {
        const now_ns: i128 = @intCast(Io.Clock.real.now(env.io).toNanoseconds());
        if (scan_res.max_mtime_ns) |max_ns| {
            if (max_ns > now_ns + 1_000_000_000) {
                const clamp_target_ns = now_ns - 2_000_000_000;
                const clamp_res = clampFutureArtifactMtimes(allocator, env.io, ws.work_path, eph_list.items, now_ns, clamp_target_ns, warnings);
                if (clamp_res.clamped > 0) {
                    const msg = std.fmt.allocPrint(allocator, "clamped {d} future-dated ephemeral artifact(s) to current clock window", .{clamp_res.clamped}) catch null;
                    if (msg) |m| warnings.append(allocator, m) catch allocator.free(m);
                }
                effective_artifact_max_mtime_ns = if (clamp_res.max_remaining_ns) |rem| @max(clamp_target_ns, rem) else clamp_target_ns;
            }
        }
    }

    // Step 2: rollbackWorkspace checkout (never pass ephemeral_excludes; rollback classifies directly).
    const g_env = makeGitEnv(ctx.repo.git_dir_path, ws.work_path, ws.index_path, env.environ_map, &.{});
    var rb_report = git.rollbackWorkspace(
        allocator,
        env.io,
        g_env,
        .{
            .target_commit_sha = &target_sha,
            .clean_build = clean_build,
            .clean_ignored = clean_ignored,
            .dry_run = dry_run,
            .artifact_max_mtime_ns = effective_artifact_max_mtime_ns,
            .ephemeral_policy_paths = eph_list.items,
            .out_mutated = &work_mutated,
        },
        seed_paths,
        cleanable_eph_list.items,
    ) catch |err| switch (err) {
        error.SymlinkEscape => {
            return .{ .exit_code = json_mod.emitErrorDry(
                env.stdout,
                env.stderr,
                env.json,
                .usage_or_config,
                cmd_label,
                dry_run,
                "SYMLINK_ESCAPE",
                "restore aborted: a symlink inside work/ replaces an expected directory or escapes workspace root",
                false,
                "remove or replace unexpected symlinks inside the workspace work/ tree before retrying restore",
            ) };
        },
        error.PreservedSeedConflict => {
            return .{ .exit_code = json_mod.emitErrorDry(
                env.stdout,
                env.stderr,
                env.json,
                .git_conflict,
                cmd_label,
                dry_run,
                "GIT_FAILED",
                "restore refused: target snapshot tracks a path that would overwrite a preserved workspace seed file",
                false,
                "move or back up the conflicting seed file (e.g. .env) out of work/ before restoring to a snapshot that tracks that path",
            ) };
        },
        error.PreservedIgnoredConflict => {
            return .{ .exit_code = json_mod.emitErrorDry(
                env.stdout,
                env.stderr,
                env.json,
                .git_conflict,
                cmd_label,
                dry_run,
                "GIT_FAILED",
                "restore refused: target snapshot tracks a path that would overwrite a preserved gitignored file",
                false,
                "pass --clean-ignored to allow replacing post-clone gitignored files, or move the conflicting file out of work/",
            ) };
        },
        error.PreservedBuildConflict => {
            return .{ .exit_code = json_mod.emitErrorDry(
                env.stdout,
                env.stderr,
                env.json,
                .git_conflict,
                cmd_label,
                dry_run,
                "GIT_FAILED",
                "restore refused: target snapshot tracks a path that would overwrite a preserved ephemeral build file",
                false,
                "pass --clean-build to allow replacing ephemeral build files, or move the conflicting file out of work/",
            ) };
        },
        error.UnrepresentableTargetTree => {
            return .{ .exit_code = json_mod.emitErrorDry(
                env.stdout,
                env.stderr,
                env.json,
                .git_conflict,
                cmd_label,
                dry_run,
                "GIT_FAILED",
                "restore refused: target snapshot contains case- or Unicode-colliding paths that cannot coexist on this filesystem",
                false,
                "rename the colliding paths on a case-sensitive filesystem before restoring on case-insensitive or APFS volumes",
            ) };
        },
        error.UnexpectedDirectory => {
            return .{ .exit_code = json_mod.emitErrorDry(
                env.stdout,
                env.stderr,
                env.json,
                .git_conflict,
                cmd_label,
                dry_run,
                "GIT_FAILED",
                "restore blocked by an on-disk directory where target snapshot expects a file (directory contains preserved seed, gitignored, or build-cache files)",
                false,
                "pass --clean-ignored (for gitignored files) or --clean-build (for excluded build dirs), or move preserved seed files out of the blocking directory",
            ) };
        },
        error.NotDir => {
            return .{ .exit_code = json_mod.emitErrorDry(
                env.stdout,
                env.stderr,
                env.json,
                .git_conflict,
                cmd_label,
                dry_run,
                "GIT_FAILED",
                "restore blocked by a preserved non-directory file where target snapshot expects a parent directory",
                false,
                "pass --clean-ignored or --clean-build if a gitignored/build file blocks the directory path, or remove the conflicting seed file",
            ) };
        },
        error.InvalidSha => {
            return .{ .exit_code = json_mod.emitErrorDry(
                env.stdout,
                env.stderr,
                env.json,
                .git_conflict,
                cmd_label,
                dry_run,
                "OBJECT_PRUNED",
                "restore target commit or tree object is missing from git object store",
                false,
                "verify snapshot refs with `metafs refs` and pin external commits with `metafs pin` before running host `git gc`",
            ) };
        },
        error.RestoreTreeMismatch => {
            return .{ .exit_code = json_mod.emitErrorDry(
                env.stdout,
                env.stderr,
                env.json,
                .git_conflict,
                cmd_label,
                dry_run,
                "GIT_FAILED",
                "restore invariant failed: post-update index tree SHA did not match target snapshot tree",
                true,
                "ensure no background process is modifying work/, then run `metafs status <ws>` and `metafs sys doctor --repair` before retrying restore",
            ) };
        },
        error.RestoreWorktreeMismatch => {
            return .{ .exit_code = json_mod.emitErrorDry(
                env.stdout,
                env.stderr,
                env.json,
                .git_conflict,
                cmd_label,
                dry_run,
                "GIT_FAILED",
                "restore invariant failed: checked-out worktree entries or inode links did not match target snapshot tree",
                true,
                "ensure no background process is modifying work/, then run `metafs status <ws>` and `metafs sys doctor --repair` before retrying restore",
            ) };
        },
        else => {
            const msg = std.fmt.allocPrint(allocator, "failed to restore workspace to {s} ({s})", .{ target_sha[0..12], @errorName(err) }) catch "failed to restore workspace";
            defer if (!std.mem.eql(u8, msg, "failed to restore workspace")) allocator.free(msg);
            return .{ .exit_code = json_mod.emitErrorDry(
                env.stdout,
                env.stderr,
                env.json,
                .git_conflict,
                cmd_label,
                dry_run,
                "GIT_FAILED",
                msg,
                false,
                "run `metafs status <ws>` and `metafs sys doctor` to inspect workspace and repository health",
            ) };
        },
    };
    defer rb_report.deinit(allocator);

    var new_gen = ws.build_generation + 1;
    if (!dry_run) {
        if (clean_build) {
            const canon_ws_root = realPathOwned(allocator, env.io, ctx.repo.ws_root_path) catch {
                return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "REALPATH_FAILED", "failed to resolve ws_root for --clean-build", false, "") };
            };
            defer allocator.free(canon_ws_root);
            for (cleanable_eph_list.items) |rel| {
                const full_rel = std.fmt.allocPrint(allocator, "{s}/work/{s}", .{ ws.node_id, std.mem.trimEnd(u8, rel, "/") }) catch continue;
                defer allocator.free(full_rel);
                cow.removeSubtree(canon_ws_root, full_rel) catch |err| switch (err) {
                    error.NotFound => {},
                    else => {},
                };
            }
        }

        // Step 3: Commit SQLite cursor_commit_sha = B, build_generation += 1, op step = "cursor_committed".
        const now = nowMs(env.io);
        const old_sha_s: ?[]const u8 = if (existing_cursor) |*ec| ec[0..] else &git.zero_sha;
        const step3_payload = serializeRestoreOp(allocator, .{
            .cursor_ref = cursor_ref,
            .cursor_next_ref = cursor_next_ref,
            .old_sha = old_sha_s.?,
            .new_sha = &target_sha,
            .external = external_snapshot,
        }) catch |err| switch (err) {
            error.InvariantViolation => return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "INTERNAL_INVARIANT_VIOLATION", "restore cursor_committed payload violated runtime invariant", false, "") },
            else => return .{ .exit_code = .general_error },
        };
        defer allocator.free(step3_payload);

        ctx.db.beginImmediate() catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_TX_FAILED", "failed to commit restore cursor", true, "retry") };
        };
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        store.updateWorkspaceCursor(&ctx.db, ws.node_id, &target_sha, true, now) catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_QUERY_FAILED", "failed to update cursor_commit_sha", false, "") };
        };
        store.updateOpStep(&ctx.db, op_id_owned.?, .cursor_committed, step3_payload, now) catch |err| switch (err) {
            error.InvalidStateTransition, error.InvariantViolation => {
                return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, cmd_label, dry_run, "INTERNAL_INVARIANT_VIOLATION", "restore op state machine rejected cursor_committed step", false, "") };
            },
            else => {
                return .{ .exit_code = json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, cmd_label, dry_run, "JOURNAL_FAILED", "failed to update restore op step to cursor_committed", true, "run `metafs sys doctor --repair`") };
            },
        };
        ctx.db.commit() catch {
            return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd_label, "DB_COMMIT_FAILED", "failed to commit restore tx", true, "retry") };
        };
        committed = true;
        step3_committed = true;
        if (comptime builtin.is_test) {
            if (commands.test_failpoint == .restore_after_cursor_committed) {
                commands.test_failpoint = .none;
                op_done = true;
                return .{ .exit_code = .general_error };
            }
        }
        new_gen = ws.build_generation + 1;

        allocator.free(ws.cursor_commit_sha);
        ws.cursor_commit_sha = allocator.dupe(u8, &target_sha) catch return .{ .exit_code = .general_error };
        ws.build_generation = new_gen;

        // Step 4: CAS promote cursor: A -> B (when cursor existed and differed).
        if (external_snapshot and pinned_next) {
            const old_a = existing_cursor.?;
            if (!std.mem.eql(u8, &old_a, &target_sha)) {
                git.updateRefCas(allocator, env.io, ctx.repo.git_dir_path, cursor_ref, target_sha, old_a, env.environ_map) catch |err| {
                    const msg = std.fmt.allocPrint(allocator, "failed to promote cursor ref ({s}); run sys doctor --repair", .{@errorName(err)}) catch "cursor promotion failed";
                    defer if (!std.mem.eql(u8, msg, "cursor promotion failed")) allocator.free(msg);
                    return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd_label, "REF_CAS_CONFLICT", msg, true, "run `metafs sys doctor --repair`") };
                };
                effects.addRefWritten(allocator, .{
                    .ref = ownStr(allocator, owned_strings, cursor_ref) catch "",
                    .old_sha = ownStr(allocator, owned_strings, &old_a) catch null,
                    .new_sha = ownStr(allocator, owned_strings, &target_sha) catch "",
                }) catch {};
                core.rv.hit(.restore_external_cursor_next_promote);
            }
            // Step 5: CAS delete cursor-next: B.
            if (git.deleteRefCas(allocator, env.io, ctx.repo.git_dir_path, cursor_next_ref, target_sha, env.environ_map)) |_| {
                effects.addRefDeleted(allocator, .{
                    .ref = ownStr(allocator, owned_strings, cursor_next_ref) catch "",
                    .old_sha = ownStr(allocator, owned_strings, &target_sha) catch "",
                }) catch {};
            } else |err| {
                const msg = std.fmt.allocPrint(allocator, "failed to delete cursor-next ref ({s}); run `metafs sys doctor --repair`", .{@errorName(err)}) catch null;
                if (msg) |m| warnings.append(allocator, m) catch allocator.free(m);
                const deg_msg = ownStr(allocator, owned_strings, if (warnings.items.len > 0) warnings.items[warnings.items.len - 1] else "failed to delete cursor-next ref; run `metafs sys doctor --repair`") catch "failed to delete cursor-next ref";
                effects.addDegradation(allocator, .{ .code = "CURSOR_NEXT_CLEANUP_FAILED", .message = deg_msg }) catch {};
            }
        } else if (!external_snapshot) {
            // Internal restore clears redundant cursor and any stale cursor-next.
            if (existing_cursor) |ec| {
                if (git.deleteRefCas(allocator, env.io, ctx.repo.git_dir_path, cursor_ref, ec, env.environ_map)) |_| {
                    effects.addRefDeleted(allocator, .{
                        .ref = ownStr(allocator, owned_strings, cursor_ref) catch "",
                        .old_sha = ownStr(allocator, owned_strings, &ec) catch "",
                    }) catch {};
                } else |err| {
                    const msg = std.fmt.allocPrint(allocator, "failed to delete redundant cursor ref ({s}); run `metafs sys doctor --repair`", .{@errorName(err)}) catch null;
                    if (msg) |m| warnings.append(allocator, m) catch allocator.free(m);
                    const deg_msg = ownStr(allocator, owned_strings, if (warnings.items.len > 0) warnings.items[warnings.items.len - 1] else "failed to delete redundant cursor ref; run `metafs sys doctor --repair`") catch "failed to delete redundant cursor ref";
                    effects.addDegradation(allocator, .{ .code = "CURSOR_CLEANUP_FAILED", .message = deg_msg }) catch {};
                }
            }
            if (git.readRefIfExists(allocator, env.io, ctx.repo.git_dir_path, cursor_next_ref, env.environ_map) catch null) |cn| {
                if (git.deleteRefCas(allocator, env.io, ctx.repo.git_dir_path, cursor_next_ref, cn, env.environ_map)) |_| {
                    effects.addRefDeleted(allocator, .{
                        .ref = ownStr(allocator, owned_strings, cursor_next_ref) catch "",
                        .old_sha = ownStr(allocator, owned_strings, &cn) catch "",
                    }) catch {};
                } else |err| {
                    const msg = std.fmt.allocPrint(allocator, "failed to delete stale cursor-next ref ({s}); run `metafs sys doctor --repair`", .{@errorName(err)}) catch null;
                    if (msg) |m| warnings.append(allocator, m) catch allocator.free(m);
                    const deg_msg = ownStr(allocator, owned_strings, if (warnings.items.len > 0) warnings.items[warnings.items.len - 1] else "failed to delete stale cursor-next ref; run `metafs sys doctor --repair`") catch "failed to delete stale cursor-next ref";
                    effects.addDegradation(allocator, .{ .code = "CURSOR_NEXT_CLEANUP_FAILED", .message = deg_msg }) catch {};
                }
            }
        }

        // Step 6: finishOp committed.
        store.finishOp(&ctx.db, op_id_owned.?, .committed, null, nowMs(env.io)) catch {};
        op_done = true;
        if (!external_snapshot) {
            core.rv.hit(.restore_internal);
        } else if (pinned_direct) {
            core.rv.hit(.restore_external_direct_cursor);
        }
        op_id_out.* = op_id_owned;
        op_transferred = true;

        const ro_opt = refreshRoGitDirLocked(allocator, env.io, ctx, ws, env.environ_map, effects, owned_strings, warnings);
        if (ro_opt) |ro| allocator.free(ro);
    } else {
        const node_dir = Dir.path.dirname(ws.work_path) orelse ctx.repo.ws_root_path;
        const ro_pred = Dir.path.join(allocator, &.{ node_dir, "ro-gitdir" }) catch "";
        if (ro_pred.len > 0) {
            effects.addRuntimePath(allocator, ownStr(allocator, owned_strings, ro_pred) catch "") catch {};
            effects.addFacet(allocator, .runtime) catch {};
            allocator.free(ro_pred);
        }
    }

    effects.addWorkspaceMutated(allocator, .{
        .node_id = ownStr(allocator, owned_strings, ws.node_id) catch "",
        .name = ownStr(allocator, owned_strings, ws.name) catch "",
        .action = .restored,
    }) catch {};
    effects.addFacet(allocator, .versioned) catch {};
    if (clean_ignored) effects.addFacet(allocator, .local_ignored) catch {};
    if (clean_build) effects.addFacet(allocator, .ephemeral) catch {};
    if (external_snapshot or existing_cursor != null) effects.addFacet(allocator, .git_refs) catch {};

    const nid_dup = allocator.dupe(u8, ws.node_id) catch return .{ .exit_code = .general_error };
    errdefer allocator.free(nid_dup);
    const name_dup = allocator.dupe(u8, ws.name) catch return .{ .exit_code = .general_error };
    return .{ .ok = .{
        .node_id = nid_dup,
        .name = name_dup,
        .target_commit_sha = rb_report.target_commit_sha,
        .external_snapshot = external_snapshot,
        .build_generation = new_gen,
        .pre_snap_sha = pre_snap_sha,
        .pre_snap_seq = pre_snap_seq,
        .tracked_restored = rb_report.tracked_restored,
        .tracked_deleted = rb_report.tracked_deleted,
        .seeds_preserved = rb_report.seeds_preserved,
        .local_ignored_preserved = rb_report.post_clone_ignored_preserved,
        .local_ignored_deleted = rb_report.post_clone_ignored_deleted,
        .ephemeral_preserved = rb_report.ephemeral_preserved,
        .ephemeral_deleted = rb_report.ephemeral_deleted,
        .untracked_deleted = rb_report.untracked_deleted,
        .bumped_mtime_ns = rb_report.bumped_mtime_ns,
    } };
}

pub fn cmdRestore(env: ExecEnv, args: args_mod.RestoreArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "restore";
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

    var snap_res = switch (resolveSnapshotTargetOrErr(a, env, &ctx, t_cmd, args.snapshot)) {
        .ok => |s| s,
        .exit_code => |code| return code,
    };
    defer snap_res.deinit(a);

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    var owned_strs: std.ArrayList([]u8) = .empty;
    defer freeOwnedStrs(a, &owned_strs);
    var warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (warnings.items) |w| a.free(w);
        warnings.deinit(a);
    }
    var op_id_owned: ?[]u8 = null;
    defer if (op_id_owned) |o| a.free(o);

    var out = switch (restoreWorkspaceInternal(
        a,
        env,
        &ctx,
        &ws,
        snap_res.sha,
        args.discard_changes,
        args.snap_first,
        args.clean_ignored,
        args.clean_build,
        t_cmd,
        env.dry_run,
        &op_id_owned,
        &effects,
        &owned_strs,
        &warnings,
    )) {
        .ok => |r| r,
        .exit_code => |code| return code,
    };
    defer out.deinit(a);

    const pre_sha_s: ?[]const u8 = if (out.pre_snap_sha) |*s| s[0..] else null;
    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, op_id_owned, env.dry_run, .{
            .node_id = out.node_id,
            .name = out.name,
            .target_commit_sha = out.target_commit_sha[0..],
            .external_snapshot = out.external_snapshot,
            .build_generation = out.build_generation,
            .pre_snap_sha = pre_sha_s,
            .pre_snap_seq = out.pre_snap_seq,
            .tracked_restored = out.tracked_restored,
            .tracked_deleted = out.tracked_deleted,
            .seeds_preserved = out.seeds_preserved,
            .local_ignored_preserved = out.local_ignored_preserved,
            .local_ignored_deleted = out.local_ignored_deleted,
            .ephemeral_preserved = out.ephemeral_preserved,
            .ephemeral_deleted = out.ephemeral_deleted,
            .untracked_deleted = out.untracked_deleted,
            .bumped_mtime_ns = out.bumped_mtime_ns,
        }, effects.build(), warnings.items);
    }
    env.stdout.print("restore {s} -> {s} (external={}, dry_run={}, gen={d}, restored={d}, deleted={d})\n", .{
        out.name, out.target_commit_sha[0..12], out.external_snapshot, env.dry_run, out.build_generation, out.tracked_restored, out.untracked_deleted,
    }) catch return .general_error;
    for (warnings.items) |w| {
        env.stderr.print("warning: {s}\n", .{w}) catch {};
    }
    return .ok;
}
