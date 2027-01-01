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

pub fn shortStateDigest(dig: []const u8) []const u8 {
    if (std.mem.startsWith(u8, dig, "dirty:")) return dig[0..@min(dig.len, 18)];
    return dig[0..@min(dig.len, 12)];
}

fn isNonMutatingDoneExec(r: store.StepRecord) bool {
    if (r.act != .exec or r.status != .done) return false;
    const bd = r.before_digest orelse return false;
    const ad = r.after_digest orelse return false;
    return std.mem.eql(u8, bd, ad);
}

pub fn isStepDeterministicGreen(r: store.StepRecord) bool {
    return isNonMutatingDoneExec(r) and r.exit_code != null and r.exit_code.? == 0 and r.term_signal == null;
}

pub fn isStepDeterministicFailure(r: store.StepRecord) bool {
    return isNonMutatingDoneExec(r) and ((r.exit_code != null and r.exit_code.? != 0) or r.term_signal != null);
}

fn isObsRowNewer(rows: []const store.StepRecord, a_idx: usize, b_idx: usize) bool {
    const a = rows[a_idx];
    const b = rows[b_idx];
    if (a.started_at_ms != b.started_at_ms) return a.started_at_ms > b.started_at_ms;
    const a_end = a.ended_at_ms orelse a.started_at_ms;
    const b_end = b.ended_at_ms orelse b.started_at_ms;
    if (a_end != b_end) return a_end > b_end;
    return a_idx < b_idx;
}

pub fn computeRecommendedMaxJobs(host_env: store.HostEnvelope, max_proc_rss_mb: i64) u32 {
    const global_max_jobs = @max(@as(u32, 1), store.computeGlobalMaxJobs(.{
        .total_cpus = host_env.effective_cpus,
        .total_ram_mb = host_env.max_ram_mb,
        .avail_ram_mb = host_env.avail_ram_mb,
    }, (core.BuildConfig{}).mem_per_job_mb));
    if (max_proc_rss_mb <= 900) return global_max_jobs;
    const mem_budget_mb: u64 = (host_env.max_ram_mb *| 70) / 100;
    const denom: u64 = @intCast(@max(@as(i64, 1), max_proc_rss_mb));
    const raw_jobs_u64: u64 = mem_budget_mb / denom;
    const clamped_u64: u64 = @max(@as(u64, 1), @min(raw_jobs_u64, @as(u64, global_max_jobs)));
    return @intCast(clamped_u64);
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

pub const FailedDigestCmdJson = struct {
    cmd_id: []const u8,
    cmd_preview: []const u8,
    fail_count: u32,
    last_exit_code: ?i64,
    last_term_signal: ?i64,
    last_step_id: []const u8,
};

pub const CostPriorJson = struct {
    cmd_id: []const u8,
    cmd_preview: []const u8,
    runs: u32,
    max_proc_rss_mb: i64,
    max_run_ms: ?i64,
    recommended_max_jobs: u32,
};

pub const StatusHereJson = struct {
    state_digest: []const u8,
    cursor_tree_sha: []const u8,
    changed_since_cursor: u32,
    is_clean_at_cursor: bool,
    restorable: bool,
    verified: bool,
    verified_commands: []const []const u8,
    failed_at_digest: []const FailedDigestCmdJson,
    cost_priors: []const CostPriorJson,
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

pub const DerivedDigestSignals = struct {
    verified: bool = false,
    verified_commands: []const []const u8 = &.{},
    failed_at_digest: []FailedDigestCmdJson = &.{},
    warnings: [][]u8 = &.{},

    pub fn deinit(self: *DerivedDigestSignals, allocator: std.mem.Allocator) void {
        if (self.verified_commands.len > 0) allocator.free(self.verified_commands);
        if (self.failed_at_digest.len > 0) allocator.free(self.failed_at_digest);
        for (self.warnings) |w| allocator.free(w);
        if (self.warnings.len > 0) allocator.free(self.warnings);
        self.* = .{};
    }
};

pub fn deriveObservedDigestSignals(
    allocator: std.mem.Allocator,
    obs_rows: []const store.StepRecord,
    ws_name: []const u8,
    state_digest: []const u8,
) !DerivedDigestSignals {
    var out: DerivedDigestSignals = .{};
    errdefer out.deinit(allocator);
    if (obs_rows.len == 0) return out;

    var seen_verified_cmds: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_verified_cmds.deinit(allocator);
    var vcmds: std.ArrayList([]const u8) = .empty;
    errdefer vcmds.deinit(allocator);

    var newest_green_by_cid: std.StringHashMapUnmanaged(usize) = .empty;
    defer newest_green_by_cid.deinit(allocator);

    for (obs_rows, 0..) |r, idx| {
        if (!isStepDeterministicGreen(r)) continue;
        out.verified = true;
        if (r.cmd_preview) |cp| {
            if (cp.len > 0 and !seen_verified_cmds.contains(cp)) {
                try seen_verified_cmds.put(allocator, cp, {});
                try vcmds.append(allocator, cp);
            }
        }
        if (r.cmd_id) |cid| {
            if (cid.len > 0) {
                if (newest_green_by_cid.get(cid)) |prev_idx| {
                    if (isObsRowNewer(obs_rows, idx, prev_idx)) {
                        try newest_green_by_cid.put(allocator, cid, idx);
                    }
                } else {
                    try newest_green_by_cid.put(allocator, cid, idx);
                }
            }
        }
    }

    var failed_idx_by_cid: std.StringHashMapUnmanaged(usize) = .empty;
    defer failed_idx_by_cid.deinit(allocator);
    var failed_best_row_idx: std.ArrayList(usize) = .empty;
    defer failed_best_row_idx.deinit(allocator);
    var failed_list: std.ArrayList(FailedDigestCmdJson) = .empty;
    errdefer failed_list.deinit(allocator);

    for (obs_rows, 0..) |r, idx| {
        if (!isStepDeterministicFailure(r)) continue;
        const cid = r.cmd_id orelse continue;
        if (cid.len == 0) continue;
        if (newest_green_by_cid.get(cid)) |g_idx| {
            // Skip any failure that has a newer (or tie-newer) green execution at this digest.
            if (!isObsRowNewer(obs_rows, idx, g_idx)) continue;
        }
        if (failed_idx_by_cid.get(cid)) |f_pos| {
            failed_list.items[f_pos].fail_count +|= 1;
            if (isObsRowNewer(obs_rows, idx, failed_best_row_idx.items[f_pos])) {
                failed_list.items[f_pos].cmd_preview = r.cmd_preview orelse "";
                failed_list.items[f_pos].last_exit_code = r.exit_code;
                failed_list.items[f_pos].last_term_signal = r.term_signal;
                failed_list.items[f_pos].last_step_id = r.step_id;
                failed_best_row_idx.items[f_pos] = idx;
            }
        } else {
            const f_pos = failed_list.items.len;
            try failed_idx_by_cid.put(allocator, cid, f_pos);
            try failed_best_row_idx.append(allocator, idx);
            try failed_list.append(allocator, .{
                .cmd_id = cid,
                .cmd_preview = r.cmd_preview orelse "",
                .fail_count = 1,
                .last_exit_code = r.exit_code,
                .last_term_signal = r.term_signal,
                .last_step_id = r.step_id,
            });
        }
    }

    var warn_list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (warn_list.items) |w| allocator.free(w);
        warn_list.deinit(allocator);
    }
    const short_dig = shortStateDigest(state_digest);
    for (failed_list.items) |fc| {
        if (fc.fail_count >= 2) {
            core.rv.hit(.step_zero_progress_retry);
            const w = try std.fmt.allocPrint(
                allocator,
                "ZERO_PROGRESS_RETRY: command '{s}' failed {d}x at unchanged state_digest {s}; mutate files/flags or inspect 'metafs log {s}' before retrying",
                .{ fc.cmd_preview, fc.fail_count, short_dig, ws_name },
            );
            errdefer allocator.free(w);
            try warn_list.append(allocator, w);
        }
    }

    if (vcmds.items.len > 0) out.verified_commands = try vcmds.toOwnedSlice(allocator);
    if (failed_list.items.len > 0) out.failed_at_digest = try failed_list.toOwnedSlice(allocator);
    if (warn_list.items.len > 0) out.warnings = try warn_list.toOwnedSlice(allocator);
    return out;
}

pub const StatusStepView = struct {
    fd: git.FastStateDigest,
    obs_rows: []store.StepRecord = &.{},
    trail_rows: []store.StepRecord = &.{},
    cost_rows: []store.WorkloadCostRow = &.{},
    snapshots: []StatusSnapshotJson = &.{},
    observed: []ObservedStepJson = &.{},
    verified_commands: []const []const u8 = &.{},
    failed_at_digest: []FailedDigestCmdJson = &.{},
    cost_priors: []CostPriorJson = &.{},
    warnings: [][]u8 = &.{},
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
            .verified_commands = self.verified_commands,
            .failed_at_digest = self.failed_at_digest,
            .cost_priors = self.cost_priors,
            .observed = self.observed,
        };
    }

    pub fn deinit(self: *StatusStepView, allocator: std.mem.Allocator) void {
        if (self.snapshots.len > 0) allocator.free(self.snapshots);
        if (self.observed.len > 0) allocator.free(self.observed);
        if (self.verified_commands.len > 0) allocator.free(self.verified_commands);
        if (self.failed_at_digest.len > 0) allocator.free(self.failed_at_digest);
        if (self.cost_priors.len > 0) allocator.free(self.cost_priors);
        for (self.warnings) |w| allocator.free(w);
        if (self.warnings.len > 0) allocator.free(self.warnings);
        if (self.trail.len > 0) allocator.free(self.trail);
        if (self.cost_rows.len > 0) store.freeRecords(store.WorkloadCostRow, allocator, self.cost_rows);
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
    var signals = try deriveObservedDigestSignals(allocator, obs_rows, ws.name, &fd.state_digest);
    errdefer signals.deinit(allocator);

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

    const cost_rows: []store.WorkloadCostRow = store.listTopRepoWorkloadCosts(allocator, db, ws.repo_id, 5) catch &.{};
    errdefer if (cost_rows.len > 0) store.freeRecords(store.WorkloadCostRow, allocator, cost_rows);
    const cost_priors: []CostPriorJson = if (cost_rows.len > 0) try allocator.alloc(CostPriorJson, cost_rows.len) else &.{};
    errdefer if (cost_priors.len > 0) allocator.free(cost_priors);
    if (cost_rows.len > 0) {
        const host_env = store.probeHostEnvelope();
        for (cost_rows, 0..) |cr, i| {
            cost_priors[i] = .{
                .cmd_id = cr.cmd_id,
                .cmd_preview = cr.cmd_preview,
                .runs = cr.runs,
                .max_proc_rss_mb = cr.max_proc_rss_mb,
                .max_run_ms = cr.max_run_ms,
                .recommended_max_jobs = computeRecommendedMaxJobs(host_env, cr.max_proc_rss_mb),
            };
        }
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
        .cost_rows = cost_rows,
        .snapshots = snapshots,
        .observed = observed,
        .verified_commands = signals.verified_commands,
        .failed_at_digest = signals.failed_at_digest,
        .cost_priors = cost_priors,
        .warnings = signals.warnings,
        .trail = trail,
        .verified = signals.verified,
    };
}

pub fn printHumanStatusExtras(stdout: *Io.Writer, view: *const StatusStepView) !void {
    const dig = view.fd.state_digest[0..];
    const dig_short = shortStateDigest(dig);
    try stdout.print("here: digest={s} restorable={} verified={} changed_since_cursor={d}\n", .{
        dig_short, view.fd.is_clean_at_cursor, view.verified, view.fd.changed_since_cursor,
    });
    if (view.verified_commands.len > 0) {
        try stdout.writeAll("verified_cmds: ");
        for (view.verified_commands, 0..) |vc, i| {
            if (i > 0) try stdout.writeAll(", ");
            try stdout.print("\"{s}\"", .{vc[0..@min(vc.len, 72)]});
        }
        try stdout.writeByte('\n');
    }
    if (view.failed_at_digest.len > 0) {
        try stdout.writeAll("failed_at_digest: ");
        for (view.failed_at_digest, 0..) |fc, i| {
            if (i > 0) try stdout.writeAll(", ");
            try stdout.print("\"{s}\" ({d}x", .{ fc.cmd_preview[0..@min(fc.cmd_preview.len, 72)], fc.fail_count });
            if (fc.last_exit_code) |ec| try stdout.print(", exit={d}", .{ec});
            if (fc.last_term_signal) |sig| try stdout.print(", sig={d}", .{sig});
            try stdout.writeByte(')');
        }
        try stdout.writeByte('\n');
    }
    var printed_prior_hdr = false;
    for (view.cost_priors) |cp| {
        if (cp.max_proc_rss_mb <= 900) continue;
        if (!printed_prior_hdr) {
            try stdout.writeAll("cost_priors: ");
            printed_prior_hdr = true;
        } else {
            try stdout.writeAll(", ");
        }
        try stdout.print("\"{s}\" (peak_rss={d}MB -> recommend --jobs <={d})", .{
            cp.cmd_preview[0..@min(cp.cmd_preview.len, 72)],
            cp.max_proc_rss_mb,
            cp.recommended_max_jobs,
        });
    }
    if (printed_prior_hdr) try stdout.writeByte('\n');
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

const DigestCmdKey = struct {
    digest: []const u8,
    cmd_id: []const u8,
};

const DigestCmdKeyCtx = struct {
    pub fn hash(_: DigestCmdKeyCtx, k: DigestCmdKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(k.digest);
        h.update(&.{0});
        h.update(k.cmd_id);
        return h.final();
    }

    pub fn eql(_: DigestCmdKeyCtx, a: DigestCmdKey, b: DigestCmdKey) bool {
        return std.mem.eql(u8, a.digest, b.digest) and std.mem.eql(u8, a.cmd_id, b.cmd_id);
    }
};

/// Computes `zero_progress_retry` flags across reverse-chronological `steps` (`steps[0]` = newest).
pub fn computeZeroProgressRetries(allocator: std.mem.Allocator, steps: []const store.StepRecord) ![]bool {
    const flags = try allocator.alloc(bool, steps.len);
    errdefer allocator.free(flags);
    @memset(flags, false);
    if (steps.len <= 1) return flags;

    var fail_state: std.HashMapUnmanaged(DigestCmdKey, bool, DigestCmdKeyCtx, std.hash_map.default_max_load_percentage) = .empty;
    defer fail_state.deinit(allocator);

    var bridged: std.ArrayList(struct { key: DigestCmdKey, val: bool }) = .empty;
    defer bridged.deinit(allocator);

    var idx = steps.len;
    while (idx > 0) {
        idx -= 1;
        const r = steps[idx];
        if (r.act == .snap and r.status == .done) {
            const bd = r.before_digest orelse continue;
            const ad = r.after_digest orelse continue;
            if (!std.mem.eql(u8, bd, ad)) {
                bridged.clearRetainingCapacity();
                var it = fail_state.iterator();
                while (it.next()) |entry| {
                    if (std.mem.eql(u8, entry.key_ptr.digest, bd)) {
                        try bridged.append(allocator, .{
                            .key = .{ .digest = ad, .cmd_id = entry.key_ptr.cmd_id },
                            .val = entry.value_ptr.*,
                        });
                    }
                }
                for (bridged.items) |b| {
                    if (!fail_state.contains(b.key)) {
                        try fail_state.put(allocator, b.key, b.val);
                    }
                }
            }
            continue;
        }
        const cid = r.cmd_id orelse continue;
        if (cid.len == 0) continue;
        if (isStepDeterministicFailure(r)) {
            const key: DigestCmdKey = .{ .digest = r.before_digest.?, .cmd_id = cid };
            if (fail_state.get(key) orelse false) {
                flags[idx] = true;
                core.rv.hit(.step_zero_progress_retry);
            } else {
                try fail_state.put(allocator, key, true);
            }
        } else if (isStepDeterministicGreen(r)) {
            const key: DigestCmdKey = .{ .digest = r.before_digest.?, .cmd_id = cid };
            try fail_state.put(allocator, key, false);
        }
    }
    return flags;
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
    zero_progress_retry: bool = false,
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
    if (it.zero_progress_retry) try stdout.writeAll(" zero_progress_retry=true");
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
    const zpr_flags = computeZeroProgressRetries(a, steps) catch return .general_error;
    defer a.free(zpr_flags);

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
            .zero_progress_retry = zpr_flags[idx],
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
    try std.testing.expect(std.mem.indexOf(u8, line, "zero_progress_retry=true") == null);

    var buf2: [512]u8 = undefined;
    var w2: Io.Writer = .fixed(&buf2);
    try formatHumanLogLine(&w2, .{
        .step_id = "step_2",
        .node_id = "ws_1",
        .workspace_name = "alpha",
        .origin_step_id = null,
        .act = "exec",
        .status = "done",
        .before_digest = "a" ** 40,
        .after_digest = "a" ** 40,
        .snapshot_sha = null,
        .cmd_preview = "cargo test",
        .cmd_id = "1" ** 16,
        .exit_code = 101,
        .term_signal = null,
        .zero_progress_retry = true,
        .started_at_ms = 300,
        .ended_at_ms = 350,
        .cost = .{ .jobs_granted = 2, .wait_ms = 0, .seed_ms = 0, .run_ms = 50, .cpu_ms = 40, .max_proc_rss_mb = 128, .oom_kills_during = null },
        .seed = null,
    });
    try std.testing.expect(std.mem.indexOf(u8, w2.buffered(), " zero_progress_retry=true\n") != null);
}

test "computeRecommendedMaxJobs, deriveObservedDigestSignals, computeZeroProgressRetries, and printHumanStatusExtras" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();

    const env_16g: store.HostEnvelope = .{
        .source = .host_os,
        .effective_cpus = 8,
        .max_ram_mb = 16384, // 70% = 11468 MB; global_max_jobs = min(7, 11468/900=12) = 7
        .avail_ram_mb = 12000,
        .low_mem_throttled = false,
    };
    try std.testing.expectEqual(@as(u32, 7), computeRecommendedMaxJobs(env_16g, 450));
    try std.testing.expectEqual(@as(u32, 7), computeRecommendedMaxJobs(env_16g, 900));
    try std.testing.expectEqual(@as(u32, 3), computeRecommendedMaxJobs(env_16g, 3500));
    try std.testing.expectEqual(@as(u32, 1), computeRecommendedMaxJobs(env_16g, 20000));

    const dig = "dirty:0123456789abcdef0123456789abcdef01";
    const tree_dig = "b" ** 40;
    const dummy = struct {
        fn step(
            id: []const u8,
            act: store.StepAct,
            bd: ?[]const u8,
            ad: ?[]const u8,
            cp: ?[]const u8,
            cid: ?[]const u8,
            ec: ?i64,
            sig: ?i64,
            t0: i64,
        ) store.StepRecord {
            return .{
                .step_id = @constCast(id),
                .repo_id = @constCast("r1"),
                .node_id = @constCast("ws_1"),
                .origin_step_id = null,
                .act = act,
                .status = .done,
                .holder_pid = 1,
                .pid_start_time_ms = 1,
                .before_digest = if (bd) |s| @constCast(s) else null,
                .after_digest = if (ad) |s| @constCast(s) else null,
                .snapshot_sha = if (act == .snap) @constCast("c" ** 40) else null,
                .cmd_preview = if (cp) |s| @constCast(s) else null,
                .cmd_id = if (cid) |s| @constCast(s) else null,
                .exit_code = ec,
                .term_signal = sig,
                .jobs_granted = 2,
                .wait_ms = 0,
                .seed_ms = 0,
                .run_ms = 10,
                .cpu_ms = 5,
                .max_proc_rss_mb = 500,
                .oom_kills_during = null,
                .seed_json = null,
                .started_at_ms = t0,
                .ended_at_ms = t0 + 10,
            };
        }
    };

    // Reverse-chronological obs_rows:
    // - cid_fail failed twice (t=200, t=300) without newer green -> fail_count=2 + ZERO_PROGRESS_RETRY warning!
    // - cid_fixed failed at t=100 then passed at t=250 -> cleared from failed_at_digest and included in verified_commands!
    // - cid_fmt passed twice (t=150, t=160) -> deduplicated in verified_commands!
    const obs_rows = [_]store.StepRecord{
        dummy.step("s_fail2", .exec, dig, dig, "cargo test", "cid_fail", 101, null, 300),
        dummy.step("s_fixed_ok", .exec, dig, dig, "zig build", "cid_fixed", 0, null, 250),
        dummy.step("s_fail1", .exec, dig, dig, "cargo test", "cid_fail", 101, null, 200),
        dummy.step("s_fmt2", .exec, dig, dig, "zig fmt --check src/", "cid_fmt", 0, null, 160),
        dummy.step("s_fmt1", .exec, dig, dig, "zig fmt --check src/", "cid_fmt", 0, null, 150),
        dummy.step("s_fixed_old_fail", .exec, dig, dig, "zig build", "cid_fixed", 1, null, 100),
    };
    var sigs = try deriveObservedDigestSignals(gpa, &obs_rows, "my-ws", dig);
    defer sigs.deinit(gpa);

    try std.testing.expect(sigs.verified);
    try std.testing.expectEqual(@as(usize, 2), sigs.verified_commands.len);
    try std.testing.expectEqualStrings("zig build", sigs.verified_commands[0]);
    try std.testing.expectEqualStrings("zig fmt --check src/", sigs.verified_commands[1]);
    try std.testing.expectEqual(@as(usize, 1), sigs.failed_at_digest.len);
    try std.testing.expectEqualStrings("cid_fail", sigs.failed_at_digest[0].cmd_id);
    try std.testing.expectEqual(@as(u32, 2), sigs.failed_at_digest[0].fail_count);
    try std.testing.expectEqualStrings("s_fail2", sigs.failed_at_digest[0].last_step_id);
    try std.testing.expectEqual(@as(usize, 1), sigs.warnings.len);
    try std.testing.expectEqualStrings(
        "ZERO_PROGRESS_RETRY: command 'cargo test' failed 2x at unchanged state_digest dirty:0123456789ab; mutate files/flags or inspect 'metafs log my-ws' before retrying",
        sigs.warnings[0],
    );
    try core.rv.expectHitSince(rv_before, .step_zero_progress_retry);

    // Reverse-chronological log trail: fail1(dirty) -> snap(dirty->tree) -> fail2(tree, ZPR=true!) -> green(tree) -> fail3(tree, ZPR=false after green!).
    const log_steps = [_]store.StepRecord{
        dummy.step("l_fail3_post_green", .exec, tree_dig, tree_dig, "cargo test", "cid_fail", 1, null, 500),
        dummy.step("l_green_reset", .exec, tree_dig, tree_dig, "cargo test", "cid_fail", 0, null, 400),
        dummy.step("l_fail2_bridged", .exec, tree_dig, tree_dig, "cargo test", "cid_fail", 1, null, 300),
        dummy.step("l_snap", .snap, dig, tree_dig, null, null, null, null, 200),
        dummy.step("l_fail1", .exec, dig, dig, "cargo test", "cid_fail", 1, null, 100),
    };
    const zpr = try computeZeroProgressRetries(gpa, &log_steps);
    defer gpa.free(zpr);
    try std.testing.expectEqualSlices(bool, &.{ false, false, true, false, false }, zpr);

    // Human status extras print verified_cmds, failed_at_digest, and heavy (>900MB) cost_priors only.
    const priors = [_]CostPriorJson{
        .{ .cmd_id = "c_heavy", .cmd_preview = "zig build -Doptimize=ReleaseSafe", .runs = 3, .max_proc_rss_mb = 2400, .max_run_ms = 9000, .recommended_max_jobs = 4 },
        .{ .cmd_id = "c_light", .cmd_preview = "zig fmt --check src/", .runs = 5, .max_proc_rss_mb = 120, .max_run_ms = 50, .recommended_max_jobs = 7 },
    };
    var fd_val: git.FastStateDigest = .{
        .state_digest = undefined,
        .cursor_tree_sha = [_]u8{'b'} ** 40,
        .changed_since_cursor = 1,
        .is_clean_at_cursor = false,
    };
    @memcpy(&fd_val.state_digest, dig);
    const view: StatusStepView = .{
        .fd = fd_val,
        .verified = true,
        .verified_commands = sigs.verified_commands,
        .failed_at_digest = sigs.failed_at_digest,
        .cost_priors = @constCast(&priors),
    };
    var hbuf: [1024]u8 = undefined;
    var hw: Io.Writer = .fixed(&hbuf);
    try printHumanStatusExtras(&hw, &view);
    const htxt = hw.buffered();
    try std.testing.expect(std.mem.indexOf(u8, htxt, "verified_cmds: \"zig build\", \"zig fmt --check src/\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, htxt, "failed_at_digest: \"cargo test\" (2x, exit=101)") != null);
    try std.testing.expect(std.mem.indexOf(u8, htxt, "peak_rss=2400MB -> recommend --jobs <=4") != null);
    try std.testing.expect(std.mem.indexOf(u8, htxt, "peak_rss=120MB") == null);
}
