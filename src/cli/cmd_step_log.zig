//! Step ledger JSON projections, high-SNR `status` (`snapshots`/`here`/`trail`) builders,
//! best-effort lifecycle step recorder, and read-only `metafs log <ws>` causal lineage handler.

const std = @import("std");
const core = @import("core");
const store = @import("store");
const git = @import("git");
const args_mod = @import("args.zig");
const json_mod = @import("json.zig");
const cmd_ctx = @import("cmd_ctx.zig");

const Io = std.Io;
const ExecEnv = cmd_ctx.ExecEnv;

pub const LifecycleStepOpts = struct {
    origin_step_id: ?[]const u8 = null,
    before_digest: ?[]const u8 = null,
    after_digest: ?[]const u8 = null,
    snapshot_sha: ?[]const u8 = null,
    seed_ms: ?i64 = null,
    seed_json: ?[]const u8 = null,
    started_at_ms: ?i64 = null,
};

pub fn recordLifecycleStepBestEffort(
    allocator: std.mem.Allocator,
    io: Io,
    db: *store.Db,
    repo_id: []const u8,
    node_id: []const u8,
    act: store.StepAct,
    opts: LifecycleStepOpts,
) void {
    const step_id = store.generateId(allocator, "step", io) catch return;
    defer allocator.free(step_id);
    const ended_ts = cmd_ctx.nowMs(io);
    const started_ts = if (opts.started_at_ms) |s| @min(s, ended_ts) else ended_ts;
    const run_ms: i64 = @max(@as(i64, 0), ended_ts - started_ts);
    const pid = cmd_ctx.currentPid();
    const pstart = store.getProcessStartTimeMs(pid) orelse 0;
    store.recordCompletedStep(db, .{
        .step_id = step_id,
        .repo_id = repo_id,
        .node_id = node_id,
        .origin_step_id = opts.origin_step_id,
        .act = act,
        .holder_pid = pid,
        .pid_start_time_ms = pstart,
        .before_digest = opts.before_digest,
        .after_digest = opts.after_digest,
        .snapshot_sha = opts.snapshot_sha,
        .seed_ms = opts.seed_ms,
        .run_ms = run_ms,
        .seed_json = opts.seed_json,
        .started_at_ms = started_ts,
        .ended_at_ms = ended_ts,
    }) catch {};
}

pub fn isStepMutated(before_digest: ?[]const u8, after_digest: ?[]const u8) bool {
    const ad = after_digest orelse return false;
    const bd = before_digest orelse return true;
    return !std.mem.eql(u8, bd, ad);
}

pub const StatusSnapshotJson = struct {
    seq: i64,
    commit_sha: []const u8,
    parent_commit_sha: ?[]const u8,
    parent_seq: ?i64,
    kind: []const u8,
    message: []const u8,
    files_changed: i64,
    on_cursor_lineage: bool,
};

pub const ObservedStepJson = struct {
    step_id: []const u8,
    cmd_preview: ?[]const u8,
    status: []const u8,
    exit_code: ?i64,
    term_signal: ?i64,
    ended_at_ms: ?i64,
    elapsed_ms: ?i64 = null,
};

pub const StatusHereJson = struct {
    state_digest: []const u8,
    cursor_tree_sha: []const u8,
    changed_since_cursor: u32,
    is_clean_at_cursor: bool,
    restorable: bool,
    verified: bool,
    observed: []const ObservedStepJson,
};

pub const TrailStepJson = struct {
    step_id: []const u8,
    act: []const u8,
    status: []const u8,
    cmd_preview: ?[]const u8,
    exit_code: ?i64,
    term_signal: ?i64,
    snapshot_sha: ?[]const u8,
    wait_ms: ?i64,
    run_ms: ?i64,
    elapsed_ms: ?i64 = null,
    started_at_ms: i64,
};

pub const StatusStepView = struct {
    fd: git.FastStateDigest,
    obs_rows: []store.StepRecord = &.{},
    trail_rows: []store.StepRecord = &.{},
    snapshots: []StatusSnapshotJson = &.{},
    observed: []ObservedStepJson = &.{},
    trail: []TrailStepJson = &.{},
    verified: bool = false,

    pub fn hereJson(self: *const StatusStepView) StatusHereJson {
        return .{
            .state_digest = self.fd.state_digest[0..],
            .cursor_tree_sha = self.fd.cursor_tree_sha[0..],
            .changed_since_cursor = self.fd.changed_since_cursor,
            .is_clean_at_cursor = self.fd.is_clean_at_cursor,
            .restorable = self.fd.is_clean_at_cursor,
            .verified = self.verified,
            .observed = self.observed,
        };
    }

    pub fn deinit(self: *StatusStepView, allocator: std.mem.Allocator) void {
        if (self.snapshots.len > 0) allocator.free(self.snapshots);
        if (self.observed.len > 0) allocator.free(self.observed);
        if (self.trail.len > 0) allocator.free(self.trail);
        if (self.obs_rows.len > 0) store.freeRecords(store.StepRecord, allocator, self.obs_rows);
        if (self.trail_rows.len > 0) store.freeRecords(store.StepRecord, allocator, self.trail_rows);
        self.* = undefined;
    }
};

pub fn buildStatusSnapshots(
    allocator: std.mem.Allocator,
    snaps: []const store.SnapshotCacheRecord,
    cursor_commit_sha: []const u8,
) ![]StatusSnapshotJson {
    if (snaps.len == 0) return &.{};
    var sha_to_idx: std.StringHashMapUnmanaged(usize) = .empty;
    defer sha_to_idx.deinit(allocator);
    for (snaps, 0..) |s, i| try sha_to_idx.put(allocator, s.git_commit_sha, i);

    const on_lineage = try allocator.alloc(bool, snaps.len);
    defer allocator.free(on_lineage);
    @memset(on_lineage, false);

    var cur_opt: ?[]const u8 = if (cursor_commit_sha.len > 0) cursor_commit_sha else null;
    while (cur_opt) |cur_sha| {
        const idx = sha_to_idx.get(cur_sha) orelse break;
        if (on_lineage[idx]) break;
        on_lineage[idx] = true;
        if (snaps[idx].kind == .base) break;
        cur_opt = snaps[idx].parent_commit_sha;
    }

    const out = try allocator.alloc(StatusSnapshotJson, snaps.len);
    for (snaps, 0..) |s, i| {
        const parent_seq: ?i64 = if (s.kind != .base)
            if (s.parent_commit_sha) |psha|
                if (sha_to_idx.get(psha)) |pidx| (if (pidx != i) snaps[pidx].seq else null) else null
            else
                null
        else
            null;
        out[i] = .{
            .seq = s.seq,
            .commit_sha = s.git_commit_sha,
            .parent_commit_sha = s.parent_commit_sha,
            .parent_seq = parent_seq,
            .kind = s.kind.dbName(),
            .message = s.message,
            .files_changed = s.files_changed,
            .on_cursor_lineage = on_lineage[i],
        };
    }
    return out;
}

pub fn buildStatusStepView(
    allocator: std.mem.Allocator,
    io: Io,
    db: *store.Db,
    ws: *const store.WorkspaceRecord,
    g_env: git.GitEnv,
    snaps: []const store.SnapshotCacheRecord,
) !StatusStepView {
    const fd = try git.computeFastStateDigest(allocator, io, g_env, ws.cursor_commit_sha);
    const now_ms = cmd_ctx.nowMs(io);
    const snapshots = try buildStatusSnapshots(allocator, snaps, ws.cursor_commit_sha);
    errdefer if (snapshots.len > 0) allocator.free(snapshots);

    const obs_rows: []store.StepRecord = store.listObservedStepsForDigest(allocator, db, ws.node_id, &fd.state_digest) catch &.{};
    errdefer if (obs_rows.len > 0) store.freeRecords(store.StepRecord, allocator, obs_rows);
    var verified = false;
    for (obs_rows) |r| {
        if (r.status == .done and r.exit_code != null and r.exit_code.? == 0) {
            verified = true;
            break;
        }
    }
    const obs_cap = @min(obs_rows.len, 5);
    const observed: []ObservedStepJson = if (obs_cap > 0) try allocator.alloc(ObservedStepJson, obs_cap) else &.{};
    errdefer if (observed.len > 0) allocator.free(observed);
    for (obs_rows[0..obs_cap], 0..) |r, i| {
        observed[i] = .{
            .step_id = r.step_id,
            .cmd_preview = r.cmd_preview,
            .status = r.status.dbName(),
            .exit_code = r.exit_code,
            .term_signal = r.term_signal,
            .ended_at_ms = r.ended_at_ms,
            .elapsed_ms = if (r.status == .running) @max(@as(i64, 0), now_ms - r.started_at_ms) else null,
        };
    }

    const trail_rows: []store.StepRecord = store.listRecentSteps(allocator, db, ws.node_id, 5) catch &.{};
    errdefer if (trail_rows.len > 0) store.freeRecords(store.StepRecord, allocator, trail_rows);
    const trail: []TrailStepJson = if (trail_rows.len > 0) try allocator.alloc(TrailStepJson, trail_rows.len) else &.{};
    for (trail_rows, 0..) |r, i| {
        trail[i] = .{
            .step_id = r.step_id,
            .act = r.act.dbName(),
            .status = r.status.dbName(),
            .cmd_preview = r.cmd_preview,
            .exit_code = r.exit_code,
            .term_signal = r.term_signal,
            .snapshot_sha = r.snapshot_sha,
            .wait_ms = r.wait_ms,
            .run_ms = r.run_ms,
            .elapsed_ms = if (r.status == .running) @max(@as(i64, 0), now_ms - r.started_at_ms) else null,
            .started_at_ms = r.started_at_ms,
        };
    }
    return .{
        .fd = fd,
        .obs_rows = obs_rows,
        .trail_rows = trail_rows,
        .snapshots = snapshots,
        .observed = observed,
        .trail = trail,
        .verified = verified,
    };
}

pub fn printHumanStatusExtras(stdout: *Io.Writer, view: *const StatusStepView) !void {
    const dig = view.fd.state_digest[0..];
    const dig_short = if (std.mem.startsWith(u8, dig, "dirty:")) dig[0..18] else dig[0..12];
    try stdout.print("here: digest={s} restorable={} verified={} changed_since_cursor={d}\n", .{
        dig_short, view.fd.is_clean_at_cursor, view.verified, view.fd.changed_since_cursor,
    });
    if (view.trail.len > 0) {
        const last = view.trail[0];
        try stdout.print("last_step: act={s} status={s}", .{ last.act, last.status });
        if (last.exit_code) |ec| try stdout.print(" exit={d}", .{ec});
        if (last.term_signal) |sig| try stdout.print(" sig={d}", .{sig});
        if (last.run_ms) |rm| try stdout.print(" run_ms={d}", .{rm});
        if (last.elapsed_ms) |em| try stdout.print(" elapsed_ms={d}", .{em});
        if (last.cmd_preview) |cp| try stdout.print(" cmd=\"{s}\"", .{cp[0..@min(cp.len, 72)]});
        try stdout.writeByte('\n');
    }
}

pub const SeedEntryJson = struct { path: []const u8, status: []const u8, reason: []const u8 };
pub const StepCostJson = struct {
    jobs_granted: ?i64,
    wait_ms: ?i64,
    seed_ms: ?i64,
    run_ms: ?i64,
    cpu_ms: ?i64,
    max_proc_rss_mb: ?i64,
    oom_kills_during: ?i64,
};

pub const LogStepJson = struct {
    step_id: []const u8,
    node_id: []const u8,
    workspace_name: ?[]const u8,
    origin_step_id: ?[]const u8,
    act: []const u8,
    status: []const u8,
    before_digest: ?[]const u8,
    after_digest: ?[]const u8,
    snapshot_sha: ?[]const u8,
    cmd_preview: ?[]const u8,
    cmd_id: ?[]const u8,
    exit_code: ?i64,
    term_signal: ?i64,
    started_at_ms: i64,
    ended_at_ms: ?i64,
    cost: StepCostJson,
    seed: ?[]const SeedEntryJson,
};

pub fn formatHumanLogLine(stdout: *Io.Writer, it: LogStepJson) !void {
    const mutated = isStepMutated(it.before_digest, it.after_digest);
    try stdout.print("{s}\t{s}\t{s}\t{s}", .{ it.step_id, it.workspace_name orelse it.node_id, it.act, it.status });
    if (it.exit_code) |ec| try stdout.print("\texit={d}", .{ec});
    if (it.term_signal) |sig| try stdout.print("\tsig={d}", .{sig});
    if (it.snapshot_sha) |sha| try stdout.print("\tsnap={s}", .{sha[0..@min(sha.len, 12)]});
    if (it.cost.jobs_granted) |jg| try stdout.print("\tjobs={d}", .{jg});
    if (it.cost.wait_ms) |wm| try stdout.print("\twait_ms={d}", .{wm});
    if (it.cost.run_ms) |rm| try stdout.print("\trun_ms={d}", .{rm});
    if (it.cost.cpu_ms) |cm| try stdout.print("\tcpu_ms={d}", .{cm});
    if (it.cost.max_proc_rss_mb) |rss| try stdout.print("\tpeak_proc_rss_mb={d}", .{rss});
    try stdout.print("\tmutated={}", .{mutated});
    if (it.cost.oom_kills_during) |oom| {
        if (oom > 0) try stdout.print("\tcontainer_oom_window={d}", .{oom});
    }
    if (it.cmd_preview) |cp| try stdout.print("\tcmd=\"{s}\"", .{cp});
    try stdout.writeByte('\n');
}

fn findWsMatch(comptime T: type, rows: []const T, key: []const u8, by_name: bool) ?struct { id: []const u8, name: []const u8 } {
    for (rows) |r| {
        const cand = if (by_name) r.name else r.node_id;
        if (std.mem.eql(u8, cand, key)) return .{ .id = r.node_id, .name = r.name };
    }
    return null;
}

pub fn cmdLog(env: ExecEnv, args: args_mod.LogArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "log";
    var ctx = switch (cmd_ctx.openRepoContextWithMode(env, t_cmd, .local_only)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const id_only = std.mem.startsWith(u8, args.ws, "id:");
    const key = if (id_only) args.ws["id:".len..] else args.ws;
    if (key.len == 0) return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_REF", "empty workspace identifier", false, "pass <ws>, <node_id>, or id:<node_id>");

    const active_wss = store.listWorkspaces(a, &ctx.db, ctx.repo.repo_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to query workspaces", false, "");
    };
    defer store.freeRecords(store.WorkspaceRecord, a, active_wss);
    const deleted_wss = store.listDeletedWorkspaces(a, &ctx.db, ctx.repo.repo_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to query deleted workspaces", false, "");
    };
    defer store.freeRecords(store.DeletedWorkspaceRecord, a, deleted_wss);

    var node_to_name: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer node_to_name.deinit(a);
    for (active_wss) |w| node_to_name.put(a, w.node_id, w.name) catch return .general_error;
    for (deleted_wss) |d| if (!node_to_name.contains(d.node_id)) node_to_name.put(a, d.node_id, d.name) catch return .general_error;

    const target = (if (!id_only) findWsMatch(store.WorkspaceRecord, active_wss, key, true) else null) orelse
        findWsMatch(store.WorkspaceRecord, active_wss, key, false) orelse
        (if (!id_only) findWsMatch(store.DeletedWorkspaceRecord, deleted_wss, key, true) else null) orelse
        findWsMatch(store.DeletedWorkspaceRecord, deleted_wss, key, false) orelse {
        const msg = std.fmt.allocPrint(a, "workspace '{s}' not found", .{args.ws}) catch "workspace not found";
        defer if (!std.mem.eql(u8, msg, "workspace not found")) a.free(msg);
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "TARGET_NOT_FOUND", msg, false, "run `metafs ls --deleted` to check active and deleted workspaces");
    };

    const steps = store.traceLineageSteps(a, &ctx.db, target.id, args.limit) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to trace workspace lineage steps", false, "");
    };
    defer store.freeRecords(store.StepRecord, a, steps);

    var parsed_seeds: std.ArrayList(std.json.Parsed([]const SeedEntryJson)) = .empty;
    defer {
        for (parsed_seeds.items) |*ps| ps.deinit();
        parsed_seeds.deinit(a);
    }
    const items = a.alloc(LogStepJson, steps.len) catch return .general_error;
    defer a.free(items);

    for (steps, 0..) |r, idx| {
        var seed_slice: ?[]const SeedEntryJson = null;
        if (r.seed_json) |raw| {
            if (std.json.parseFromSlice([]const SeedEntryJson, a, raw, .{ .ignore_unknown_fields = true })) |ps| {
                parsed_seeds.append(a, ps) catch {
                    ps.deinit();
                    return .general_error;
                };
                seed_slice = parsed_seeds.items[parsed_seeds.items.len - 1].value;
            } else |_| {}
        }
        items[idx] = .{
            .step_id = r.step_id,
            .node_id = r.node_id,
            .workspace_name = node_to_name.get(r.node_id),
            .origin_step_id = r.origin_step_id,
            .act = r.act.dbName(),
            .status = r.status.dbName(),
            .before_digest = r.before_digest,
            .after_digest = r.after_digest,
            .snapshot_sha = r.snapshot_sha,
            .cmd_preview = r.cmd_preview,
            .cmd_id = r.cmd_id,
            .exit_code = r.exit_code,
            .term_signal = r.term_signal,
            .started_at_ms = r.started_at_ms,
            .ended_at_ms = r.ended_at_ms,
            .cost = .{
                .jobs_granted = r.jobs_granted,
                .wait_ms = r.wait_ms,
                .seed_ms = r.seed_ms,
                .run_ms = r.run_ms,
                .cpu_ms = r.cpu_ms,
                .max_proc_rss_mb = r.max_proc_rss_mb,
                .oom_kills_during = r.oom_kills_during,
            },
            .seed = seed_slice,
        };
    }

    if (env.json) {
        return json_mod.emitReadOnly(env.stdout, true, t_cmd, .{
            .target_kind = "workspace_log",
            .node_id = target.id,
            .name = target.name,
            .steps = items,
        }, &.{});
    }
    if (items.len == 0) {
        env.stdout.print("(no steps recorded for {s})\n", .{target.name}) catch return .general_error;
        return .ok;
    }
    for (items) |it| formatHumanLogLine(env.stdout, it) catch return .general_error;
    return .ok;
}

test "formatHumanLogLine prints telemetry cost fields and mutated flag" {
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try formatHumanLogLine(&w, .{
        .step_id = "step_1",
        .node_id = "ws_1",
        .workspace_name = "alpha",
        .origin_step_id = null,
        .act = "exec",
        .status = "done",
        .before_digest = "a" ** 40,
        .after_digest = "b" ** 40,
        .snapshot_sha = null,
        .cmd_preview = "zig build",
        .cmd_id = "0" ** 16,
        .exit_code = 0,
        .term_signal = null,
        .started_at_ms = 100,
        .ended_at_ms = 250,
        .cost = .{ .jobs_granted = 3, .wait_ms = 12, .seed_ms = 2, .run_ms = 150, .cpu_ms = 140, .max_proc_rss_mb = 256, .oom_kills_during = null },
        .seed = null,
    });
    const line = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, line, "jobs=3") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "wait_ms=12") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "run_ms=150") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "cpu_ms=140") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "peak_proc_rss_mb=256") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "mutated=true") != null);
}
