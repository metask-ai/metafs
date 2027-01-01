//! First-class `Step` execution & lifecycle ledger (`steps` table).
//! Tracks causal workspace lineage (`origin_step_id`), content-addressed Markov
//! `snap` digest bridges, command fingerprints, telemetry, and fork-safe pruning.

const std = @import("std");
const core = @import("core");
const sqlite = @import("sqlite.zig");
const liveness = @import("liveness.zig");

pub const Error = sqlite.Error;
pub const Db = sqlite.Db;

pub const default_exec_keep_limit: u32 = 500;
pub const max_cmd_preview_bytes: usize = 240;
pub const max_lineage_depth: usize = 32;

pub const StepAct = enum {
    create,
    snap,
    restore,
    exec,
    @"export",
    pub fn dbName(self: StepAct) []const u8 {
        return @tagName(self);
    }
    pub fn fromDbName(raw: []const u8) Error!StepAct {
        return std.meta.stringToEnum(StepAct, raw) orelse error.InvalidEnum;
    }
};

pub const StepStatus = enum {
    running,
    done,
    lost,
    pub fn dbName(self: StepStatus) []const u8 {
        return @tagName(self);
    }
    pub fn fromDbName(raw: []const u8) Error!StepStatus {
        return std.meta.stringToEnum(StepStatus, raw) orelse error.InvalidEnum;
    }
};

inline fn freeOpt(allocator: std.mem.Allocator, opt: ?[]u8) void {
    if (opt) |s| allocator.free(s);
}

fn isAllHex(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

pub fn isValidHex40(s: []const u8) bool {
    return s.len == 40 and isAllHex(s);
}

/// Validates a 40-byte `FastStateDigest` string: either a 40-hex Git tree SHA
/// or `"dirty:"` followed by 34 hex chars.
pub fn isValidStepDigest(d: []const u8) bool {
    if (d.len != 40) return false;
    if (std.mem.startsWith(u8, d, "dirty:")) return isAllHex(d[6..]);
    return isAllHex(d);
}

pub const StepRecord = struct {
    step_id: []u8,
    repo_id: []u8,
    node_id: []u8,
    origin_step_id: ?[]u8,
    act: StepAct,
    status: StepStatus,
    holder_pid: i64,
    pid_start_time_ms: i64,
    before_digest: ?[]u8,
    after_digest: ?[]u8,
    snapshot_sha: ?[]u8,
    cmd_preview: ?[]u8,
    cmd_id: ?[]u8,
    exit_code: ?i64,
    term_signal: ?i64,
    jobs_granted: ?i64,
    wait_ms: ?i64,
    seed_ms: ?i64,
    run_ms: ?i64,
    cpu_ms: ?i64,
    max_proc_rss_mb: ?i64,
    oom_kills_during: ?i64,
    seed_json: ?[]u8,
    started_at_ms: i64,
    ended_at_ms: ?i64,
    verify_key: ?[]u8 = null,

    pub fn deinit(self: *StepRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.step_id);
        allocator.free(self.repo_id);
        allocator.free(self.node_id);
        freeOpt(allocator, self.origin_step_id);
        freeOpt(allocator, self.before_digest);
        freeOpt(allocator, self.after_digest);
        freeOpt(allocator, self.snapshot_sha);
        freeOpt(allocator, self.cmd_preview);
        freeOpt(allocator, self.cmd_id);
        freeOpt(allocator, self.seed_json);
        freeOpt(allocator, self.verify_key);
    }
};

pub const StepInput = struct {
    step_id: []const u8,
    repo_id: []const u8,
    node_id: []const u8,
    origin_step_id: ?[]const u8 = null,
    act: StepAct = .exec,
    holder_pid: i64 = 0,
    pid_start_time_ms: i64 = 0,
    before_digest: ?[]const u8 = null,
    after_digest: ?[]const u8 = null,
    snapshot_sha: ?[]const u8 = null,
    cmd_preview: ?[]const u8 = null,
    cmd_id: ?[]const u8 = null,
    exit_code: ?i64 = null,
    term_signal: ?i64 = null,
    jobs_granted: ?i64 = null,
    wait_ms: ?i64 = null,
    seed_ms: ?i64 = null,
    run_ms: ?i64 = null,
    cpu_ms: ?i64 = null,
    max_proc_rss_mb: ?i64 = null,
    oom_kills_during: ?i64 = null,
    seed_json: ?[]const u8 = null,
    started_at_ms: i64,
    ended_at_ms: ?i64 = null,
    verify_key: ?[]const u8 = null,
};

pub const CompletedStepInput = StepInput;
pub const BeginExecStepInput = StepInput;

pub const FinishExecStepInput = struct {
    step_id: []const u8,
    status: StepStatus = .done,
    after_digest: ?[]const u8 = null,
    snapshot_sha: ?[]const u8 = null,
    exit_code: ?i64 = null,
    term_signal: ?i64 = null,
    run_ms: ?i64 = null,
    cpu_ms: ?i64 = null,
    max_proc_rss_mb: ?i64 = null,
    oom_kills_during: ?i64 = null,
    ended_at_ms: i64,
    verify_key: ?[]const u8 = null,
};

pub const VerifyStatus = enum { ok, lossy, ineligible, revoked };
pub const ParsedVerifyKey = struct { git_shim: []const u8, status: VerifyStatus, seeds_digest: []const u8 };

pub fn formatVerifyKeyBuf(buf: *[96]u8, git_shim: []const u8, st: VerifyStatus, seeds_hex: *const [64]u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}:{s}:{s}", .{ git_shim, @tagName(st), seeds_hex }) catch unreachable;
}

pub fn parseVerifyKey(raw: []const u8) ?ParsedVerifyKey {
    const c1 = std.mem.indexOfScalar(u8, raw, ':') orelse return null;
    const rest = raw[c1 + 1 ..];
    const c2 = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
    if (c1 == 0 or rest[c2 + 1 ..].len != 64 or !isAllHex(rest[c2 + 1 ..])) return null;
    return .{ .git_shim = raw[0..c1], .status = std.meta.stringToEnum(VerifyStatus, rest[0..c2]) orelse return null, .seeds_digest = rest[c2 + 1 ..] };
}

fn envAssignmentKeyLen(arg: []const u8) ?usize {
    const eq = std.mem.indexOfScalar(u8, arg, '=') orelse return null;
    if (eq == 0 or (!std.ascii.isAlphabetic(arg[0]) and arg[0] != '_')) return null;
    for (arg[1..eq]) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return null;
    return eq;
}

fn utf8TruncateLen(bytes: []const u8, max_len: usize) usize {
    if (bytes.len <= max_len) return bytes.len;
    var cut = max_len;
    var back: usize = 0;
    while (cut > 0 and back < 3 and (bytes[cut] & 0xC0) == 0x80) : (back += 1) cut -= 1;
    if ((bytes[cut] & 0x80) != 0) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bytes[cut]) catch return max_len;
        if (cut + seq_len > max_len) return cut;
    }
    return max_len;
}

/// Redacts leading `KEY=VAL` environment assignments as `KEY=***`, joins `argv`, and truncates to <= 240 bytes.
pub fn sanitizeCommandPreview(allocator: std.mem.Allocator, argv: []const []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var in_leading_env = true;
    for (argv, 0..) |arg, idx| {
        if (idx > 0) out.append(allocator, ' ') catch return error.OutOfMemory;
        if (in_leading_env and (std.mem.eql(u8, arg, "env") or std.mem.eql(u8, arg, "/usr/bin/env"))) {
            out.appendSlice(allocator, arg) catch return error.OutOfMemory;
        } else if (in_leading_env and envAssignmentKeyLen(arg) != null) {
            const klen = envAssignmentKeyLen(arg).?;
            out.appendSlice(allocator, arg[0 .. klen + 1]) catch return error.OutOfMemory;
            out.appendSlice(allocator, "***") catch return error.OutOfMemory;
        } else {
            in_leading_env = false;
            out.appendSlice(allocator, arg) catch return error.OutOfMemory;
        }
        if (out.items.len >= max_cmd_preview_bytes + 4) break;
    }
    out.shrinkRetainingCapacity(utf8TruncateLen(out.items, max_cmd_preview_bytes));
    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

pub fn isCommandPreviewLossy(argv: []const []const u8) bool {
    var in_env = true;
    var total_len: usize = 0;
    for (argv, 0..) |arg, idx| {
        if (idx > 0) total_len += 1;
        if (in_env and !std.mem.eql(u8, arg, "env") and !std.mem.eql(u8, arg, "/usr/bin/env")) {
            if (envAssignmentKeyLen(arg) != null) return true;
            in_env = false;
        }
        for (arg) |b| if (b < 0x20 or b == 0x7f) return true;
        total_len += arg.len;
        if (total_len > max_cmd_preview_bytes) return true;
    }
    return total_len == 0;
}

fn hashLenU64Slice(hasher: *std.crypto.hash.sha2.Sha256, s: []const u8) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, @intCast(s.len), .little);
    hasher.update(&buf);
    hasher.update(s);
}

fn hashArgvAndFinish16(hasher: *std.crypto.hash.sha2.Sha256, argv: []const []const u8) [16]u8 {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, @intCast(argv.len), .little);
    hasher.update(&buf);
    for (argv) |arg| hashLenU64Slice(hasher, arg);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest[0..8], .lower);
}

/// Deterministic 16-hex SHA-256 fingerprint of length-prefixed `(git_shim, argv[])`.
pub fn computeScopedCommandId(git_shim: []const u8, argv: []const []const u8) [16]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("metafs-cmd-v2");
    hashLenU64Slice(&hasher, git_shim);
    return hashArgvAndFinish16(&hasher, argv);
}

/// Deterministic 16-hex SHA-256 fingerprint of length-prefixed full `argv`.
pub fn computeCommandId(argv: []const []const u8) [16]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    return hashArgvAndFinish16(&hasher, argv);
}

const step_select_cols =
    "step_id, repo_id, node_id, origin_step_id, act, status, holder_pid, pid_start_time_ms, " ++
    "before_digest, after_digest, snapshot_sha, cmd_preview, cmd_id, exit_code, term_signal, " ++
    "jobs_granted, wait_ms, seed_ms, run_ms, cpu_ms, max_proc_rss_mb, oom_kills_during, " ++
    "seed_json, started_at_ms, ended_at_ms";

fn hasVerifyKeyCol(db: *Db) Error!bool {
    return db.hasColumn("PRAGMA table_info(steps);", "verify_key");
}

fn prepareStepSelect(db: *Db, suffix: []const u8) Error!sqlite.Stmt {
    const vk_col: []const u8 = if (try hasVerifyKeyCol(db)) ", verify_key " else ", NULL ";
    var buf: [1536]u8 = undefined;
    const sql = std.fmt.bufPrintSentinel(&buf, "SELECT " ++ step_select_cols ++ "{s}{s}", .{ vk_col, suffix }, 0) catch return error.InvalidInput;
    return db.prepare(sql);
}

fn readStepRow(allocator: std.mem.Allocator, stmt: *const sqlite.Stmt) Error!StepRecord {
    const act = try StepAct.fromDbName(stmt.columnText(4));
    const raw_st = try StepStatus.fromDbName(stmt.columnText(5));
    const pid = stmt.columnInt64(6);
    const pstart = stmt.columnInt64(7);
    const st: StepStatus = if (raw_st == .running and !liveness.isOpHolderAlive(pid, pstart)) .lost else raw_st;
    var rec: StepRecord = .{
        .step_id = &.{},
        .repo_id = &.{},
        .node_id = &.{},
        .origin_step_id = null,
        .act = act,
        .status = st,
        .holder_pid = pid,
        .pid_start_time_ms = pstart,
        .before_digest = null,
        .after_digest = null,
        .snapshot_sha = null,
        .cmd_preview = null,
        .cmd_id = null,
        .exit_code = stmt.columnOptInt64(13),
        .term_signal = stmt.columnOptInt64(14),
        .jobs_granted = stmt.columnOptInt64(15),
        .wait_ms = stmt.columnOptInt64(16),
        .seed_ms = stmt.columnOptInt64(17),
        .run_ms = stmt.columnOptInt64(18),
        .cpu_ms = stmt.columnOptInt64(19),
        .max_proc_rss_mb = stmt.columnOptInt64(20),
        .oom_kills_during = stmt.columnOptInt64(21),
        .seed_json = null,
        .started_at_ms = stmt.columnInt64(23),
        .ended_at_ms = stmt.columnOptInt64(24),
    };
    errdefer rec.deinit(allocator);
    rec.step_id = try stmt.columnTextDupe(allocator, 0);
    rec.repo_id = try stmt.columnTextDupe(allocator, 1);
    rec.node_id = try stmt.columnTextDupe(allocator, 2);
    rec.origin_step_id = try stmt.columnOptTextDupe(allocator, 3);
    rec.before_digest = try stmt.columnOptTextDupe(allocator, 8);
    rec.after_digest = try stmt.columnOptTextDupe(allocator, 9);
    rec.snapshot_sha = try stmt.columnOptTextDupe(allocator, 10);
    rec.cmd_preview = try stmt.columnOptTextDupe(allocator, 11);
    rec.cmd_id = try stmt.columnOptTextDupe(allocator, 12);
    rec.seed_json = try stmt.columnOptTextDupe(allocator, 22);
    rec.verify_key = try stmt.columnOptTextDupe(allocator, 25);
    return rec;
}

fn collectSteps(allocator: std.mem.Allocator, stmt: *sqlite.Stmt) Error![]StepRecord {
    var out: std.ArrayList(StepRecord) = .empty;
    errdefer {
        for (out.items) |*r| r.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        var rec = try readStepRow(allocator, stmt);
        errdefer rec.deinit(allocator);
        out.append(allocator, rec) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

fn validateCommonStepInvariants(act: StepAct, in: StepInput) Error!void {
    try core.rv.requireImplies(act != .create, in.origin_step_id == null, "step_origin_only_on_create");
    if (in.origin_step_id) |oid| try core.rv.require(oid.len > 0, "step_nonempty_origin_step_id");
    if (in.before_digest) |d| try core.rv.require(isValidStepDigest(d), "step_valid_before_digest");
    if (in.after_digest) |d| try core.rv.require(isValidStepDigest(d), "step_valid_after_digest");
    if (in.snapshot_sha) |s| try core.rv.require(isValidHex40(s), "step_valid_snapshot_sha");
    if (in.verify_key) |vk| try core.rv.require(parseVerifyKey(vk) != null, "step_valid_verify_key");
}

fn insertStepRow(db: *Db, act: StepAct, status: StepStatus, pid: i64, start_ms: i64, ended: ?i64, in: StepInput) Error!void {
    if (in.step_id.len == 0 or in.repo_id.len == 0 or in.node_id.len == 0) return error.InvalidInput;
    try validateCommonStepInvariants(act, in);
    var s = try db.prepare("INSERT INTO steps (" ++ step_select_cols ++ ", verify_key) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);");
    defer s.deinit();
    const texts = [_]?[]const u8{ in.step_id, in.repo_id, in.node_id, in.origin_step_id, act.dbName(), status.dbName() };
    for (texts, 1..) |v, i| try s.bindOptText(@intCast(i), v);
    try s.bindInt64(7, pid);
    try s.bindInt64(8, start_ms);
    const opt_texts = [_]?[]const u8{ in.before_digest, in.after_digest, in.snapshot_sha, in.cmd_preview, in.cmd_id };
    for (opt_texts, 9..) |v, i| try s.bindOptText(@intCast(i), v);
    const opt_ints = [_]?i64{ in.exit_code, in.term_signal, in.jobs_granted, in.wait_ms, in.seed_ms, in.run_ms, in.cpu_ms, in.max_proc_rss_mb, in.oom_kills_during };
    for (opt_ints, 14..) |v, i| try s.bindOptInt64(@intCast(i), v);
    try s.bindOptText(23, in.seed_json);
    try s.bindInt64(24, in.started_at_ms);
    try s.bindOptInt64(25, ended);
    try s.bindOptText(26, in.verify_key);
    try s.execDone();
}

pub fn recordCompletedStep(db: *Db, input: CompletedStepInput) Error!void {
    const ended = input.ended_at_ms orelse input.started_at_ms;
    try core.rv.require(ended >= input.started_at_ms, "step_monotonic_timestamps");
    try core.rv.requireImplies(input.act == .exec, (input.exit_code != null) != (input.term_signal != null), "step_exit_xor_signal");
    try core.rv.requireImplies(input.act == .snap, input.before_digest != null and input.after_digest != null and input.snapshot_sha != null and isValidHex40(input.after_digest.?), "snap_step_requires_bridge_digests");
    return insertStepRow(db, input.act, .done, input.holder_pid, input.pid_start_time_ms, ended, input);
}

pub fn beginExecStep(db: *Db, input: BeginExecStepInput) Error!void {
    try core.rv.require(input.act == .exec, "begin_exec_step_act");
    try core.rv.require(input.after_digest == null and input.ended_at_ms == null and input.exit_code == null and input.term_signal == null, "begin_exec_step_pending_fields");
    const pid = if (input.holder_pid != 0) input.holder_pid else liveness.currentPid();
    const start_ms = if (input.pid_start_time_ms != 0) input.pid_start_time_ms else if (pid == liveness.currentPid()) (liveness.getProcessStartTimeMs(pid) orelse 0) else 0;
    return insertStepRow(db, .exec, .running, pid, start_ms, null, input);
}

/// Deletes excess `act = 'exec' AND status != 'running'` rows beyond newest `keep_limit`,
/// EXCEPT:
///   1. the single latest `exit_code == 0` row per distinct `after_digest`, AND
///   2. any `step_id` referenced as `origin_step_id` by another workspace's step (fork lineage).
pub fn pruneWorkspaceExecSteps(db: *Db, node_id: []const u8, keep_limit: u32) Error!u64 {
    if (node_id.len == 0) return error.InvalidInput;
    var total_finished: i64 = 0;
    {
        var cnt = try db.prepare("SELECT COUNT(*) FROM steps WHERE node_id = ? AND act = 'exec' AND status != 'running';");
        defer cnt.deinit();
        try cnt.bindText(1, node_id);
        if (try cnt.step()) total_finished = cnt.columnInt64(0);
        if (total_finished <= @as(i64, keep_limit)) return 0;
    }
    var del = try db.prepare(
        \\DELETE FROM steps WHERE node_id = ?1 AND act = 'exec' AND status != 'running'
        \\  AND rowid NOT IN (SELECT rowid FROM steps WHERE node_id = ?1 AND act = 'exec' AND status != 'running' ORDER BY started_at_ms DESC, rowid DESC LIMIT ?2)
        \\  AND rowid NOT IN (SELECT rowid FROM (
        \\      SELECT rowid, ROW_NUMBER() OVER (PARTITION BY after_digest ORDER BY COALESCE(ended_at_ms, started_at_ms) DESC, started_at_ms DESC, rowid DESC) AS rn
        \\      FROM steps WHERE node_id = ?1 AND act = 'exec' AND status != 'running' AND exit_code = 0 AND term_signal IS NULL AND (verify_key IS NULL OR verify_key LIKE '%:ok:%') AND after_digest IS NOT NULL AND after_digest != ''
        \\  ) WHERE rn = 1)
        \\  AND step_id NOT IN (SELECT origin_step_id FROM steps WHERE origin_step_id IS NOT NULL AND origin_step_id != '');
    );
    defer del.deinit();
    try del.bindText(1, node_id);
    try del.bindInt64(2, @intCast(keep_limit));
    try del.execDone();
    const deleted: u64 = @intCast(@max(@as(i64, 0), db.changes()));
    if (total_finished - @as(i64, @intCast(deleted)) > @as(i64, keep_limit)) {
        core.rv.hit(.step_prune_preserves_green_and_origin);
    }
    return deleted;
}

pub fn finishExecStep(db: *Db, input: FinishExecStepInput) Error!void {
    if (input.step_id.len == 0) return error.InvalidInput;
    if (input.status == .running) return error.InvalidStateTransition;
    var node_buf: [256]u8 = undefined;
    var started_at_ms: i64 = 0;
    const node_id: []const u8 = blk: {
        var sel = try db.prepare("SELECT node_id, status, started_at_ms FROM steps WHERE step_id = ? LIMIT 1;");
        defer sel.deinit();
        try sel.bindText(1, input.step_id);
        if (!try sel.step()) return error.NotFound;
        if ((try StepStatus.fromDbName(sel.columnText(1))) != .running) return error.StateConflict;
        started_at_ms = sel.columnInt64(2);
        const raw = sel.columnText(0);
        if (raw.len > node_buf.len) return error.InvalidInput;
        @memcpy(node_buf[0..raw.len], raw);
        break :blk node_buf[0..raw.len];
    };
    try core.rv.require(input.ended_at_ms >= started_at_ms, "step_monotonic_timestamps");
    try core.rv.require(
        (input.status == .done and ((input.exit_code != null) != (input.term_signal != null))) or
            (input.status == .lost and input.exit_code == null and input.term_signal == null),
        "step_exit_xor_signal",
    );
    if (input.after_digest) |d| try core.rv.require(isValidStepDigest(d), "step_valid_after_digest");
    if (input.snapshot_sha) |s| try core.rv.require(isValidHex40(s), "step_valid_snapshot_sha");
    if (input.verify_key) |vk| try core.rv.require(parseVerifyKey(vk) != null, "step_valid_verify_key");

    var upd = try db.prepare("UPDATE steps SET status = ?, after_digest = ?, snapshot_sha = ?, exit_code = ?, term_signal = ?, run_ms = ?, cpu_ms = ?, max_proc_rss_mb = ?, oom_kills_during = ?, ended_at_ms = ?, verify_key = COALESCE(?, verify_key) WHERE step_id = ? AND status = 'running';");
    defer upd.deinit();
    try upd.bindText(1, input.status.dbName());
    try upd.bindOptText(2, input.after_digest);
    try upd.bindOptText(3, input.snapshot_sha);
    const ints = [_]?i64{ input.exit_code, input.term_signal, input.run_ms, input.cpu_ms, input.max_proc_rss_mb, input.oom_kills_during };
    for (ints, 4..) |v, i| try upd.bindOptInt64(@intCast(i), v);
    try upd.bindInt64(10, input.ended_at_ms);
    try upd.bindOptText(11, input.verify_key);
    try upd.bindText(12, input.step_id);
    try upd.execDone();
    if (db.changes() != 1) return error.StateConflict;
    _ = try pruneWorkspaceExecSteps(db, node_id, default_exec_keep_limit);
}

pub fn latestStepIdForNode(allocator: std.mem.Allocator, db: *Db, node_id: []const u8) Error!?[]u8 {
    if (node_id.len == 0) return error.InvalidInput;
    if (!(try db.hasTable("steps"))) return null;
    var stmt = try db.prepare("SELECT step_id FROM steps WHERE node_id = ? ORDER BY started_at_ms DESC, rowid DESC LIMIT 1;");
    defer stmt.deinit();
    try stmt.bindText(1, node_id);
    return if (try stmt.step()) try stmt.columnTextDupe(allocator, 0) else null;
}

/// Resolves the causal `origin_step_id` that produced or anchored `snapshot_sha`
/// (`act IN ('snap', 'create') AND snapshot_sha = ?`) for `create --from <ws>@ckpt-N` and `pin:<name>`.
pub fn findOriginStepIdForSnapshot(allocator: std.mem.Allocator, db: *Db, src_node_id_opt: ?[]const u8, snapshot_sha: []const u8) Error!?[]u8 {
    if (snapshot_sha.len == 0) return error.InvalidInput;
    try core.rv.require(isValidHex40(snapshot_sha), "step_valid_snapshot_sha");
    if (!(try db.hasTable("steps"))) return null;
    if (src_node_id_opt) |src_nid| if (src_nid.len > 0) {
        var s_node = try db.prepare("SELECT step_id FROM steps WHERE node_id = ?1 AND act IN ('snap', 'create') AND snapshot_sha = ?2 ORDER BY CASE WHEN act = 'snap' THEN 0 ELSE 1 END, started_at_ms DESC, rowid DESC LIMIT 1;");
        defer s_node.deinit();
        try s_node.bindText(1, src_nid);
        try s_node.bindText(2, snapshot_sha);
        if (try s_node.step()) return try s_node.columnTextDupe(allocator, 0);
    };
    var s_any = try db.prepare("SELECT step_id FROM steps WHERE act IN ('snap', 'create') AND snapshot_sha = ?1 ORDER BY CASE WHEN act = 'snap' THEN 0 ELSE 1 END, started_at_ms ASC, rowid ASC LIMIT 1;");
    defer s_any.deinit();
    try s_any.bindText(1, snapshot_sha);
    return if (try s_any.step()) try s_any.columnTextDupe(allocator, 0) else null;
}

pub fn listRepoSteps(allocator: std.mem.Allocator, db: *Db, repo_id_opt: ?[]const u8, node_id_opt: ?[]const u8, limit: u32) Error![]StepRecord {
    if (limit == 0 or !(try db.hasTable("steps"))) return allocator.alloc(StepRecord, 0) catch return error.OutOfMemory;
    const suffix: []const u8 = if (repo_id_opt != null and node_id_opt != null)
        "FROM steps WHERE repo_id = ? AND node_id = ? ORDER BY started_at_ms DESC, rowid DESC LIMIT ?;"
    else if (node_id_opt != null)
        "FROM steps WHERE node_id = ? ORDER BY started_at_ms DESC, rowid DESC LIMIT ?;"
    else if (repo_id_opt != null)
        "FROM steps WHERE repo_id = ? ORDER BY started_at_ms DESC, rowid DESC LIMIT ?;"
    else
        "FROM steps ORDER BY started_at_ms DESC, rowid DESC LIMIT ?;";
    var stmt = try prepareStepSelect(db, suffix);
    defer stmt.deinit();
    var b: c_int = 1;
    if (repo_id_opt) |rid| {
        try stmt.bindText(b, rid);
        b += 1;
    }
    if (node_id_opt) |nid| {
        try stmt.bindText(b, nid);
        b += 1;
    }
    try stmt.bindInt64(b, @intCast(limit));
    return collectSteps(allocator, &stmt);
}

pub fn listRecentSteps(allocator: std.mem.Allocator, db: *Db, node_id: []const u8, limit: u32) Error![]StepRecord {
    if (node_id.len == 0) return error.InvalidInput;
    return listRepoSteps(allocator, db, null, node_id, limit);
}

/// Lists non-mutating `exec` steps that observed `digest`, content-addressed across the repo's
/// causal `snap` bridge (`before_digest -> after_digest = tree_sha`).
/// Unsnapped `"dirty:..."` digests remain scoped to `node_id`; immutable 40-hex Git tree SHAs
/// match repo-wide so forked workspaces inherit `here.verified` immediately.
pub fn listObservedStepsForDigest(allocator: std.mem.Allocator, db: *Db, node_id: []const u8, digest: []const u8) Error![]StepRecord {
    if (node_id.len == 0 or digest.len == 0) return error.InvalidInput;
    if (!(try db.hasTable("steps"))) return allocator.alloc(StepRecord, 0) catch return error.OutOfMemory;

    const is_dirty = std.mem.startsWith(u8, digest, "dirty:");
    var stmt = try prepareStepSelect(db, if (is_dirty)
        "FROM steps e WHERE e.node_id = ?1 AND e.act = 'exec' " ++
            "AND ((e.before_digest = e.after_digest AND e.after_digest = ?2) OR (e.status = 'running' AND e.after_digest IS NULL AND e.before_digest = ?2)) " ++
            "ORDER BY e.started_at_ms DESC, e.rowid DESC;"
    else
        "FROM steps e WHERE e.act = 'exec' AND (" ++
            "(e.before_digest = e.after_digest AND (e.after_digest = ?2 OR EXISTS (" ++
            "SELECT 1 FROM steps s WHERE (s.node_id = e.node_id OR e.after_digest NOT LIKE 'dirty:%') AND s.act = 'snap' AND s.after_digest = ?2 AND s.before_digest = e.after_digest))) " ++
            "OR (e.status = 'running' AND e.after_digest IS NULL AND (e.node_id = ?1 AND (e.before_digest = ?2 OR EXISTS (" ++
            "SELECT 1 FROM steps s WHERE s.node_id = e.node_id AND s.act = 'snap' AND s.after_digest = ?2 AND s.before_digest = e.before_digest))))) " ++
            "ORDER BY e.started_at_ms DESC, e.rowid DESC;");
    defer stmt.deinit();
    try stmt.bindText(1, node_id);
    try stmt.bindText(2, digest);
    const rows = try collectSteps(allocator, &stmt);
    if (!is_dirty) for (rows) |r| if (r.before_digest) |bd| if (!std.mem.eql(u8, bd, digest)) {
        core.rv.hit(.step_snap_verified_bridge);
        break;
    };
    return rows;
}

pub const WorkloadCostRow = struct {
    cmd_id: []u8,
    cmd_preview: []u8,
    runs: u32,
    max_proc_rss_mb: i64,
    max_run_ms: ?i64,
    pub fn deinit(self: *WorkloadCostRow, allocator: std.mem.Allocator) void {
        allocator.free(self.cmd_id);
        allocator.free(self.cmd_preview);
    }
};

/// Queries top-N distinct `cmd_id` completed `exec` workloads for `repo_id`, ordered by peak RSS
/// descending then most recent execution descending (`cost_priors` projection).
pub fn listTopRepoWorkloadCosts(allocator: std.mem.Allocator, db: *Db, repo_id: []const u8, limit: u32) Error![]WorkloadCostRow {
    if (repo_id.len == 0) return error.InvalidInput;
    if (limit == 0 or !(try db.hasTable("steps"))) {
        return allocator.alloc(WorkloadCostRow, 0) catch return error.OutOfMemory;
    }
    var stmt = try db.prepare(
        "SELECT cmd_id, COALESCE(MAX(cmd_preview), ''), COUNT(*), MAX(max_proc_rss_mb), MAX(run_ms) " ++
            "FROM steps WHERE repo_id = ?1 AND act = 'exec' AND status = 'done' " ++
            "AND cmd_id IS NOT NULL AND cmd_id != '' AND max_proc_rss_mb IS NOT NULL " ++
            "GROUP BY cmd_id ORDER BY MAX(max_proc_rss_mb) DESC, MAX(started_at_ms) DESC LIMIT ?2;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);
    try stmt.bindInt64(2, @intCast(limit));

    var out: std.ArrayList(WorkloadCostRow) = .empty;
    errdefer {
        for (out.items) |*r| r.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        const cid = try stmt.columnTextDupe(allocator, 0);
        errdefer allocator.free(cid);
        const cprev = try stmt.columnTextDupe(allocator, 1);
        errdefer allocator.free(cprev);
        const runs_i64 = @max(@as(i64, 0), stmt.columnInt64(2));
        const runs: u32 = @intCast(@min(runs_i64, std.math.maxInt(u32)));
        try core.rv.require(cid.len > 0 and runs >= 1, "workload_cost_row_nonempty");
        out.append(allocator, .{ .cmd_id = cid, .cmd_preview = cprev, .runs = runs, .max_proc_rss_mb = stmt.columnInt64(3), .max_run_ms = stmt.columnOptInt64(4) }) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

/// Returns reverse-chronological causal step lineage across `origin_step_id` parent workspaces (depth <= 32).
pub fn traceLineageSteps(allocator: std.mem.Allocator, db: *Db, node_id: []const u8, limit: u32) Error![]StepRecord {
    if (node_id.len == 0) return error.InvalidInput;
    if (limit == 0 or !(try db.hasTable("steps"))) return allocator.alloc(StepRecord, 0) catch return error.OutOfMemory;
    var out: std.ArrayList(StepRecord) = .empty;
    errdefer {
        for (out.items) |*r| r.deinit(allocator);
        out.deinit(allocator);
    }
    var visited: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = visited.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        visited.deinit(allocator);
    }
    var cur_node = allocator.dupe(u8, node_id) catch return error.OutOfMemory;
    var cur_owned = true;
    defer if (cur_owned) allocator.free(cur_node);

    var ceiling: ?struct { started_ms: i64, rowid: i64 } = null;
    var depth: usize = 0;
    while (depth < max_lineage_depth and out.items.len < limit) : (depth += 1) {
        if (visited.contains(cur_node)) break;
        visited.put(allocator, cur_node, {}) catch return error.OutOfMemory;
        cur_owned = false;

        var next_origin: ?[]u8 = null;
        errdefer freeOpt(allocator, next_origin);
        {
            var stmt = try prepareStepSelect(db, if (ceiling != null)
                "FROM steps WHERE node_id = ?1 AND (started_at_ms < ?2 OR (started_at_ms = ?2 AND rowid <= ?3)) ORDER BY started_at_ms DESC, rowid DESC LIMIT ?4;"
            else
                "FROM steps WHERE node_id = ?1 ORDER BY started_at_ms DESC, rowid DESC LIMIT ?2;");
            defer stmt.deinit();
            try stmt.bindText(1, cur_node);
            const rem: i64 = @intCast(limit - out.items.len);
            if (ceiling) |c| {
                try stmt.bindInt64(2, c.started_ms);
                try stmt.bindInt64(3, c.rowid);
                try stmt.bindInt64(4, rem);
            } else try stmt.bindInt64(2, rem);
            while (try stmt.step()) {
                var rec = try readStepRow(allocator, &stmt);
                errdefer rec.deinit(allocator);
                if (rec.origin_step_id) |orig| {
                    freeOpt(allocator, next_origin);
                    next_origin = allocator.dupe(u8, orig) catch return error.OutOfMemory;
                }
                out.append(allocator, rec) catch return error.OutOfMemory;
            }
        }
        if (out.items.len >= limit) {
            freeOpt(allocator, next_origin);
            break;
        }
        const orig_id = next_origin orelse break;
        defer allocator.free(orig_id);
        var psel = try db.prepare("SELECT node_id, started_at_ms, rowid FROM steps WHERE step_id = ? LIMIT 1;");
        defer psel.deinit();
        try psel.bindText(1, orig_id);
        if (!try psel.step()) break;
        cur_node = try psel.columnTextDupe(allocator, 0);
        cur_owned = true;
        ceiling = .{ .started_ms = psel.columnInt64(1), .rowid = psel.columnInt64(2) };
        core.rv.hit(.step_lineage_cross_fork);
    }
    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

const revoke_sql_prefix =
    "UPDATE steps SET verify_key = REPLACE(REPLACE(verify_key, ':ok:', ':revoked:'), ':lossy:', ':revoked:') " ++
    "WHERE repo_id = ?1 AND act = 'exec' AND cmd_id = ?2 AND exit_code = 0 AND term_signal IS NULL ";

pub fn revokeCommandVerifications(db: *Db, repo_id: []const u8, cmd_id: []const u8) Error!void {
    if (repo_id.len == 0 or cmd_id.len == 0) return error.InvalidInput;
    if (!(try db.hasTable("steps")) or !(try hasVerifyKeyCol(db))) return;
    var stmt = try db.prepare(revoke_sql_prefix ++ "AND (verify_key LIKE '%:ok:%' OR verify_key LIKE '%:lossy:%');");
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);
    try stmt.bindText(2, cmd_id);
    try stmt.execDone();
    if (db.changes() > 0) core.rv.hit(.verify_revoked_by_newer_failure);
}

pub fn revokeMatchingVerificationsOnFailure(db: *Db, repo_id: []const u8, node_id: []const u8, cmd_id: []const u8, git_shim: []const u8, before_digest_opt: ?[]const u8, before_seeds_opt: ?[]const u8) Error!void {
    if (repo_id.len == 0 or node_id.len == 0 or cmd_id.len == 0 or git_shim.len == 0) return error.InvalidInput;
    const bd = before_digest_opt orelse return revokeCommandVerifications(db, repo_id, cmd_id);
    const bs = before_seeds_opt orelse return revokeCommandVerifications(db, repo_id, cmd_id);
    if (bs.len != 64 or !isAllHex(bs)) return revokeCommandVerifications(db, repo_id, cmd_id);
    if (!(try db.hasTable("steps")) or !(try hasVerifyKeyCol(db))) return;
    var ok_buf: [96]u8 = undefined;
    var lossy_buf: [96]u8 = undefined;
    var stmt = try db.prepare(if (std.mem.startsWith(u8, bd, "dirty:"))
        revoke_sql_prefix ++ "AND (verify_key = ?3 OR verify_key = ?4) AND ((node_id = ?5 AND after_digest = ?6) OR EXISTS (SELECT 1 FROM steps s WHERE s.node_id = ?5 AND s.act = 'snap' AND s.before_digest = ?6 AND (steps.after_digest = s.after_digest OR EXISTS (SELECT 1 FROM steps s2 WHERE s2.node_id = steps.node_id AND s2.act = 'snap' AND s2.before_digest = steps.after_digest AND s2.after_digest = s.after_digest))));"
    else
        revoke_sql_prefix ++ "AND (verify_key = ?3 OR verify_key = ?4) AND (after_digest = ?6 OR EXISTS (SELECT 1 FROM steps s WHERE (s.node_id = steps.node_id OR steps.after_digest NOT LIKE 'dirty:%') AND s.act = 'snap' AND s.after_digest = ?6 AND s.before_digest = steps.after_digest));");
    defer stmt.deinit();
    for ([_][]const u8{ repo_id, cmd_id, formatVerifyKeyBuf(&ok_buf, git_shim, .ok, bs[0..64]), formatVerifyKeyBuf(&lossy_buf, git_shim, .lossy, bs[0..64]), node_id, bd }, 1..) |v, i| try stmt.bindText(@intCast(i), v);
    try stmt.execDone();
    if (db.changes() > 0) core.rv.hit(.verify_revoked_by_newer_failure);
}

pub fn listCollidingCommandPreviews(allocator: std.mem.Allocator, db: *Db, repo_id: []const u8, git_shim: []const u8) Error![][]u8 {
    if (repo_id.len == 0 or git_shim.len == 0) return error.InvalidInput;
    if (!(try db.hasTable("steps")) or !(try hasVerifyKeyCol(db))) return allocator.alloc([]u8, 0) catch return error.OutOfMemory;
    var stmt = try db.prepare("SELECT cmd_preview FROM steps WHERE repo_id = ?1 AND act = 'exec' AND cmd_preview IS NOT NULL AND cmd_preview != '' AND cmd_id IS NOT NULL AND cmd_id != '' AND verify_key LIKE (?2 || ':%') GROUP BY cmd_preview HAVING COUNT(DISTINCT cmd_id) > 1;");
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);
    try stmt.bindText(2, git_shim);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        const dup = try stmt.columnTextDupe(allocator, 0);
        errdefer allocator.free(dup);
        out.append(allocator, dup) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}
