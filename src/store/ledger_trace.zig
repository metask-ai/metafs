//! Opt-in ground-truth delta trace emitter for `specs/tla/MetaFSResourceLedgerTrace.tla`.
//! Zero overhead when disabled (`METAFS_LEDGER_TRACE` unset and `test_trace_path == null`).
//!
//! Anti-self-deception contract: every emitted line queries **real committed SQLite rows**
//! (`workspaces`, `op_journal`, `project_slot_allocations`, `host_resource_allocations`,
//! `build_slot_leases`) AFTER commit — never pre-write or self-reported in-memory state.
//! Privacy contract: lease-only events (`ExecAcquireLease`, `ExecReleaseLease`) omit
//! `repo_id` and `node_id` so the host-ledger trace never leaks project metadata.

const std = @import("std");
const builtin = @import("builtin");
const sqlite = @import("sqlite.zig");
const liveness = @import("liveness.zig");

pub const Db = sqlite.Db;

pub const EventKind = enum {
    CreateStep1_Begin,
    CreateStep2_ClaimHost,
    CreateStep3_Ready,
    ExecAcquireLease,
    ExecReleaseLease,
    RmStep1_Begin,
    RmStep2_ReleaseHost,
    RmStep3_Commit,
    CrashPendingCreate,
    CrashPendingRm,
    DoctorRepairCreate,
    DoctorRepairRm,

    pub fn name(self: EventKind) []const u8 {
        return @tagName(self);
    }
};

/// Test-only trace destination (overrides `METAFS_LEDGER_TRACE` when set).
/// Compiled away to `void` outside test builds.
pub var test_trace_path: if (builtin.is_test) ?[]const u8 else void =
    if (builtin.is_test) null else {};

// Non-test one-time atomic cache so disabled checks compile down to a single atomic load
// (0 = uninitialized, 1 = disabled, otherwise non-null `[*:0]const u8` pointer address).
var env_cached_word: std.atomic.Value(usize) = .init(0);

pub fn activeTracePath() ?[]const u8 {
    if (comptime builtin.is_test) {
        if (test_trace_path) |p| {
            if (p.len > 0) return p;
        }
        const raw = std.c.getenv("METAFS_LEDGER_TRACE") orelse return null;
        const s = std.mem.span(raw);
        if (s.len == 0) return null;
        return s;
    }
    const w = env_cached_word.load(.acquire);
    if (w == 1) return null;
    if (w != 0) return std.mem.span(@as([*:0]const u8, @ptrFromInt(w)));
    const next_w: usize = if (std.c.getenv("METAFS_LEDGER_TRACE")) |raw|
        (if (std.mem.span(raw).len > 0) @intFromPtr(raw) else 1)
    else
        1;
    env_cached_word.store(next_w, .release);
    if (next_w == 1) return null;
    return std.mem.span(@as([*:0]const u8, @ptrFromInt(next_w)));
}

pub inline fn isEnabled() bool {
    return activeTracePath() != null;
}

fn appendLine(path: []const u8, line: []const u8) void {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (path.len >= path_buf.len) return;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;

    const flags: std.c.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .CLOEXEC = true,
    };
    const fd = std.c.openat(std.c.AT.FDCWD, @ptrCast(&path_buf), flags, @as(std.c.mode_t, 0o600));
    if (fd < 0) return;
    defer _ = std.c.close(fd);

    var off: usize = 0;
    while (off < line.len) {
        const n = std.c.write(fd, line[off..].ptr, line.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

fn writeJsonStr(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

/// Copies the `owner_token` associated with `slot_id` into `out_buf` before deletion.
/// Returns `null` when tracing is disabled or the row is absent/NULL.
pub fn captureLeaseOwnerToken(db: *Db, slot_id: i64, out_buf: []u8) ?[]const u8 {
    if (!isEnabled()) return null;
    var stmt = db.prepare("SELECT owner_token FROM build_slot_leases WHERE slot_id = ? LIMIT 1;") catch return null;
    defer stmt.deinit();
    stmt.bindInt64(1, slot_id) catch return null;
    if (!(stmt.step() catch return null)) return null;
    if (stmt.columnIsNull(0)) return null;
    const raw = stmt.columnText(0);
    if (raw.len == 0 or raw.len > out_buf.len) return null;
    @memcpy(out_buf[0..raw.len], raw);
    return out_buf[0..raw.len];
}

/// Emits a privacy-preserving lease-only NDJSON line (zero `repo_id` / `node_id`)
/// using zero heap allocations, querying real committed `build_slot_leases` count.
pub fn emitLeaseEvent(kind: EventKind, owner_token: []const u8, res_db: *Db) void {
    const path = activeTracePath() orelse return;
    if (owner_token.len == 0) return;

    var lease_count: i64 = 0;
    {
        var stmt = res_db.prepare("SELECT COUNT(*) FROM build_slot_leases WHERE owner_token = ?;") catch return;
        defer stmt.deinit();
        stmt.bindText(1, owner_token) catch return;
        if (stmt.step() catch return) {
            lease_count = stmt.columnInt64(0);
        }
    }

    var buf: [512]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    fbs.writeAll("{\"event\":") catch return;
    writeJsonStr(&fbs, kind.name()) catch return;
    fbs.writeAll(",\"owner_token\":") catch return;
    writeJsonStr(&fbs, owner_token) catch return;
    fbs.print(",\"lease_count\":{d}}}\n", .{lease_count}) catch return;
    appendLine(path, fbs.buffered());
}

const ProjectPlaneSnapshot = struct {
    ws_state: []u8,
    op_type: []u8,
    op_status: []u8,
    proj_alloc_count: i64,
    fallback_token: ?[]u8,

    fn deinit(self: *ProjectPlaneSnapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.ws_state);
        allocator.free(self.op_type);
        allocator.free(self.op_status);
        if (self.fallback_token) |t| allocator.free(t);
    }
};

fn queryProjectPlaneState(
    allocator: std.mem.Allocator,
    state_db: *Db,
    node_id: []const u8,
) !ProjectPlaneSnapshot {
    var ws_state: []u8 = try allocator.dupe(u8, "absent");
    errdefer allocator.free(ws_state);
    var fallback_token: ?[]u8 = null;
    errdefer if (fallback_token) |t| allocator.free(t);

    {
        var stmt = try state_db.prepare(
            "SELECT state, host_alloc_token FROM workspaces WHERE node_id = ? LIMIT 1;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, node_id);
        if (try stmt.step()) {
            const st = try stmt.columnTextDupe(allocator, 0);
            allocator.free(ws_state);
            ws_state = st;
            fallback_token = try stmt.columnOptTextDupe(allocator, 1);
        }
    }

    var op_type: []u8 = try allocator.dupe(u8, "none");
    errdefer allocator.free(op_type);
    var op_status: []u8 = try allocator.dupe(u8, "none");
    errdefer allocator.free(op_status);

    {
        var stmt = try state_db.prepare(
            \\SELECT op_type, status, pid, pid_start_time_ms
            \\FROM op_journal
            \\WHERE node_id = ? AND status IN ('pending', 'needs_doctor')
            \\ORDER BY updated_at_ms DESC LIMIT 1;
        );
        defer stmt.deinit();
        try stmt.bindText(1, node_id);
        if (try stmt.step()) {
            const ot = try stmt.columnTextDupe(allocator, 0);
            allocator.free(op_type);
            op_type = ot;
            const raw_st = stmt.columnText(1);
            const resolved_st: []const u8 = if (std.mem.eql(u8, raw_st, "pending")) blk: {
                const pid = stmt.columnInt64(2);
                const start_ms = stmt.columnInt64(3);
                break :blk if (liveness.isOpHolderAlive(pid, start_ms)) "pending_alive" else "pending_dead";
            } else raw_st;
            const os = try allocator.dupe(u8, resolved_st);
            allocator.free(op_status);
            op_status = os;
        }
    }

    var proj_alloc_count: i64 = 0;
    if (state_db.hasTable("project_slot_allocations") catch false) {
        var stmt = try state_db.prepare("SELECT COUNT(*) FROM project_slot_allocations WHERE node_id = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, node_id);
        if (try stmt.step()) {
            proj_alloc_count = stmt.columnInt64(0);
        }
    }

    return .{
        .ws_state = ws_state,
        .op_type = op_type,
        .op_status = op_status,
        .proj_alloc_count = proj_alloc_count,
        .fallback_token = fallback_token,
    };
}

const HostPlaneSnapshot = struct {
    host_alloc_count: i64,
    host_item: ?[]u8,
    host_item_owners: i64,
    lease_count: i64,

    fn deinit(self: *HostPlaneSnapshot, allocator: std.mem.Allocator) void {
        if (self.host_item) |h| allocator.free(h);
    }
};

fn queryHostPlaneState(
    allocator: std.mem.Allocator,
    res_db: *Db,
    owner_token: ?[]const u8,
) !HostPlaneSnapshot {
    const tok = owner_token orelse return .{
        .host_alloc_count = 0,
        .host_item = null,
        .host_item_owners = 0,
        .lease_count = 0,
    };
    if (tok.len == 0) return .{
        .host_alloc_count = 0,
        .host_item = null,
        .host_item_owners = 0,
        .lease_count = 0,
    };

    var host_alloc_count: i64 = 0;
    var host_item: ?[]u8 = null;
    errdefer if (host_item) |h| allocator.free(h);
    var host_item_owners: i64 = 0;

    if (res_db.hasTable("host_resource_allocations") catch false) {
        {
            var stmt = try res_db.prepare("SELECT COUNT(*) FROM host_resource_allocations WHERE owner_token = ?;");
            defer stmt.deinit();
            try stmt.bindText(1, tok);
            if (try stmt.step()) host_alloc_count = stmt.columnInt64(0);
        }
        {
            var stmt = try res_db.prepare(
                "SELECT item_key FROM host_resource_allocations WHERE owner_token = ? ORDER BY item_key ASC LIMIT 1;",
            );
            defer stmt.deinit();
            try stmt.bindText(1, tok);
            if (try stmt.step()) host_item = try stmt.columnTextDupe(allocator, 0);
        }
        if (host_item) |item| {
            var stmt = try res_db.prepare(
                "SELECT COUNT(*) FROM host_resource_allocations WHERE item_key = ?;",
            );
            defer stmt.deinit();
            try stmt.bindText(1, item);
            if (try stmt.step()) host_item_owners = stmt.columnInt64(0);
        }
    }

    var lease_count: i64 = 0;
    if (res_db.hasTable("build_slot_leases") catch false) {
        var stmt = try res_db.prepare("SELECT COUNT(*) FROM build_slot_leases WHERE owner_token = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, tok);
        if (try stmt.step()) lease_count = stmt.columnInt64(0);
    }

    return .{
        .host_alloc_count = host_alloc_count,
        .host_item = host_item,
        .host_item_owners = host_item_owners,
        .lease_count = lease_count,
    };
}

/// Emits a ground-truth NDJSON snapshot line for project+host ledger transitions
/// (`Create*`, `Rm*`, `Crash*`, `DoctorRepair*`) strictly after DB commit.
pub fn emitRepoPlaneEvent(
    allocator: std.mem.Allocator,
    kind: EventKind,
    repo_id: []const u8,
    node_id: []const u8,
    token_opt: ?[]const u8,
    state_db: *Db,
    res_db: *Db,
) void {
    const path = activeTracePath() orelse return;
    if (repo_id.len == 0 or node_id.len == 0) return;

    var proj = queryProjectPlaneState(allocator, state_db, node_id) catch return;
    defer proj.deinit(allocator);

    const eff_token: ?[]const u8 = if (token_opt) |t|
        (if (t.len > 0) t else proj.fallback_token)
    else
        proj.fallback_token;

    var host = queryHostPlaneState(allocator, res_db, eff_token) catch return;
    defer host.deinit(allocator);

    var line_buf: std.Io.Writer.Allocating = .init(allocator);
    defer line_buf.deinit();
    const w = &line_buf.writer;
    w.writeAll("{\"event\":") catch return;
    writeJsonStr(w, kind.name()) catch return;
    w.writeAll(",\"repo_id\":") catch return;
    writeJsonStr(w, repo_id) catch return;
    w.writeAll(",\"node_id\":") catch return;
    writeJsonStr(w, node_id) catch return;
    w.writeAll(",\"owner_token\":") catch return;
    if (eff_token) |t| {
        writeJsonStr(w, t) catch return;
    } else {
        w.writeAll("null") catch return;
    }
    w.writeAll(",\"ws_state\":") catch return;
    writeJsonStr(w, proj.ws_state) catch return;
    w.writeAll(",\"op_type\":") catch return;
    writeJsonStr(w, proj.op_type) catch return;
    w.writeAll(",\"op_status\":") catch return;
    writeJsonStr(w, proj.op_status) catch return;
    w.print(",\"proj_alloc_count\":{d},\"host_alloc_count\":{d},\"host_item\":", .{
        proj.proj_alloc_count,
        host.host_alloc_count,
    }) catch return;
    if (host.host_item) |item| {
        writeJsonStr(w, item) catch return;
    } else {
        w.writeAll("null") catch return;
    }
    w.print(",\"host_item_owners\":{d},\"lease_count\":{d}}}\n", .{
        host.host_item_owners,
        host.lease_count,
    }) catch return;
    appendLine(path, line_buf.written());
}

test "ledger_trace is disabled by default and emits ground-truth JSONL when enabled" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    defer test_trace_path = null;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rel_buf: [128]u8 = undefined;
    const rel = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel, gpa);
    defer gpa.free(base_z);
    const trace_path = try std.Io.Dir.path.join(gpa, &.{ base_z, "trace.jsonl" });
    defer gpa.free(trace_path);

    if (std.c.getenv("METAFS_LEDGER_TRACE") == null) {
        try std.testing.expect(!isEnabled());
    }

    var state_db = try Db.openMemory();
    defer state_db.close();
    try state_db.initSchemaV2();
    try state_db.exec(
        "INSERT INTO repos (repo_id, host_root_path, git_dir_path, ws_root_path, fs_type, cow_capability, created_at_ms, updated_at_ms) " ++
            "VALUES ('repo_a', '/r', '/r/.git', '/ws', 'apfs', 'clonefile', 1, 1);",
    );
    try state_db.exec(
        "INSERT INTO workspaces (node_id, repo_id, name, state, backend_used, work_path, index_path, base_commit_sha, cursor_commit_sha, origin_kind, host_alloc_token, created_at_ms, updated_at_ms) " ++
            "VALUES ('ws_1', 'repo_a', 'w1', 'creating', 'clonefile', '/w', '/i', '0000000000000000000000000000000000000000', '0000000000000000000000000000000000000000', 'host', 'tok_1', 1, 1);",
    );

    var res_db = try Db.openMemory();
    defer res_db.close();
    try res_db.initHostResourcesSchema();
    try res_db.exec(
        "INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, allocated_at_ms) " ++
            "VALUES ('__ports__', '29400', '{\"port\":29400}', 'tok_1', 1);",
    );
    try res_db.exec(
        "INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms) " ++
            "VALUES (123, 1, 'tok_1', 1, 512, 1, 1);",
    );

    test_trace_path = trace_path;
    try std.testing.expect(isEnabled());

    emitRepoPlaneEvent(gpa, .CreateStep2_ClaimHost, "repo_a", "ws_1", null, &state_db, &res_db);
    emitLeaseEvent(.ExecAcquireLease, "tok_1", &res_db);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, trace_path, gpa, .limited(64 * 1024));
    defer gpa.free(bytes);

    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    const l1 = lines.next().?;
    const l2 = lines.next().?;
    try std.testing.expect(lines.next() == null);
    try std.testing.expect(std.mem.indexOf(u8, l1, "\"event\":\"CreateStep2_ClaimHost\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, l1, "\"owner_token\":\"tok_1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, l1, "\"host_item\":\"29400\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, l1, "\"host_item_owners\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, l2, "\"event\":\"ExecAcquireLease\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, l2, "repo_a") == null);
    try std.testing.expect(std.mem.indexOf(u8, l2, "ws_1") == null);
}
