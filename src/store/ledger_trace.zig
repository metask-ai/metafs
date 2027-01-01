//! Opt-in ground-truth delta trace emitter for `specs/tla/MetaFSResourcePlaneTrace.tla`.
//! Zero overhead when disabled (`METAFS_LEDGER_TRACE` unset and `test_trace_path == null`).
//!
//! Anti-self-deception contract: every emitted line queries **real committed SQLite rows**
//! (`workspaces`, `op_journal`, `project_slot_allocations`, `host_resource_allocations`,
//! `build_slot_leases`, `resource_locks`) AFTER commit — never pre-write in-memory state.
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

pub var test_trace_path: if (builtin.is_test) ?[]const u8 else void =
    if (builtin.is_test) null else {};

var env_cached_word: std.atomic.Value(usize) = .init(0);

pub fn activeTracePath() ?[]const u8 {
    if (comptime builtin.is_test) {
        if (test_trace_path) |p| if (p.len > 0) return p;
        const raw = std.c.getenv("METAFS_LEDGER_TRACE") orelse return null;
        const s = std.mem.span(raw);
        return if (s.len == 0) null else s;
    }
    const w = env_cached_word.load(.acquire);
    if (w == 1) return null;
    if (w != 0) return std.mem.span(@as([*:0]const u8, @ptrFromInt(w)));
    const next_w: usize = if (std.c.getenv("METAFS_LEDGER_TRACE")) |raw|
        (if (std.mem.span(raw).len > 0) @intFromPtr(raw) else 1)
    else
        1;
    env_cached_word.store(next_w, .release);
    return if (next_w == 1) null else std.mem.span(@as([*:0]const u8, @ptrFromInt(next_w)));
}

pub inline fn isEnabled() bool {
    return activeTracePath() != null;
}

fn appendLine(path: []const u8, line: []const u8) void {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (path.len >= path_buf.len) return;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;

    const flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true };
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
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

fn queryCount1(db: *Db, sql: [:0]const u8, arg: []const u8) i64 {
    var stmt = db.prepare(sql) catch return 0;
    defer stmt.deinit();
    stmt.bindText(1, arg) catch return 0;
    return if (stmt.step() catch false) stmt.columnInt64(0) else 0;
}

/// Copies the `owner_token` associated with `slot_id` into `out_buf` before deletion.
pub fn captureLeaseOwnerToken(db: *Db, slot_id: i64, out_buf: []u8) ?[]const u8 {
    if (!isEnabled()) return null;
    var stmt = db.prepare("SELECT owner_token FROM build_slot_leases WHERE slot_id = ? LIMIT 1;") catch return null;
    defer stmt.deinit();
    stmt.bindInt64(1, slot_id) catch return null;
    if (!(stmt.step() catch return null) or stmt.columnIsNull(0)) return null;
    const raw = stmt.columnText(0);
    if (raw.len == 0 or raw.len > out_buf.len) return null;
    @memcpy(out_buf[0..raw.len], raw);
    return out_buf[0..raw.len];
}

/// Emits a privacy-preserving lease-only NDJSON line (zero `repo_id` / `node_id`).
pub fn emitLeaseEvent(kind: EventKind, owner_token: []const u8, res_db: *Db) void {
    const path = activeTracePath() orelse return;
    if (owner_token.len == 0) return;

    const lease_count = queryCount1(res_db, "SELECT COUNT(*) FROM build_slot_leases WHERE owner_token = ?;", owner_token);
    const lock_count = if (res_db.hasTable("resource_locks") catch false)
        queryCount1(res_db, "SELECT COUNT(*) FROM resource_locks WHERE owner_token = ?;", owner_token)
    else
        0;
    var dom_buf: [96]u8 = undefined;
    var dom_slice: []const u8 = "";
    if (res_db.hasColumn("PRAGMA table_info(build_slot_leases);", "domain_id") catch false) {
        if (res_db.prepare("SELECT domain_id FROM build_slot_leases WHERE owner_token = ? ORDER BY slot_id DESC LIMIT 1;") catch null) |stmt_val| {
            var stmt = stmt_val;
            defer stmt.deinit();
            stmt.bindText(1, owner_token) catch {};
            if (stmt.step() catch false) {
                const raw = stmt.columnText(0);
                const n = @min(raw.len, dom_buf.len);
                @memcpy(dom_buf[0..n], raw[0..n]);
                dom_slice = dom_buf[0..n];
            }
        }
    }

    var buf: [640]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    fbs.writeAll("{\"event\":") catch return;
    writeJsonStr(&fbs, kind.name()) catch return;
    fbs.writeAll(",\"owner_token\":") catch return;
    writeJsonStr(&fbs, owner_token) catch return;
    fbs.writeAll(",\"domain_id\":") catch return;
    writeJsonStr(&fbs, dom_slice) catch return;
    fbs.print(",\"lease_count\":{d},\"resource_lock_count\":{d}}}\n", .{ lease_count, lock_count }) catch return;
    appendLine(path, fbs.buffered());
}

/// Emits a ground-truth NDJSON snapshot line for project+host ledger transitions strictly after DB commit.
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

    var ws_state: []u8 = allocator.dupe(u8, "absent") catch return;
    defer allocator.free(ws_state);
    var fallback_token: ?[]u8 = null;
    defer if (fallback_token) |t| allocator.free(t);
    {
        var stmt = state_db.prepare("SELECT state, host_alloc_token FROM workspaces WHERE node_id = ? LIMIT 1;") catch return;
        defer stmt.deinit();
        stmt.bindText(1, node_id) catch return;
        if (stmt.step() catch return) {
            const st = stmt.columnTextDupe(allocator, 0) catch return;
            allocator.free(ws_state);
            ws_state = st;
            fallback_token = stmt.columnOptTextDupe(allocator, 1) catch return;
        }
    }

    var op_type: []u8 = allocator.dupe(u8, "none") catch return;
    defer allocator.free(op_type);
    var op_status: []u8 = allocator.dupe(u8, "none") catch return;
    defer allocator.free(op_status);
    {
        var stmt = state_db.prepare(
            "SELECT op_type, status, pid, pid_start_time_ms FROM op_journal WHERE node_id = ? AND status IN ('pending', 'needs_doctor') ORDER BY updated_at_ms DESC LIMIT 1;",
        ) catch return;
        defer stmt.deinit();
        stmt.bindText(1, node_id) catch return;
        if (stmt.step() catch return) {
            const ot = stmt.columnTextDupe(allocator, 0) catch return;
            allocator.free(op_type);
            op_type = ot;
            const raw_st = stmt.columnText(1);
            const resolved_st: []const u8 = if (std.mem.eql(u8, raw_st, "pending"))
                (if (liveness.isOpHolderAlive(stmt.columnInt64(2), stmt.columnInt64(3))) "pending_alive" else "pending_dead")
            else
                raw_st;
            const os = allocator.dupe(u8, resolved_st) catch return;
            allocator.free(op_status);
            op_status = os;
        }
    }

    const proj_alloc_count = if (state_db.hasTable("project_slot_allocations") catch false)
        queryCount1(state_db, "SELECT COUNT(*) FROM project_slot_allocations WHERE node_id = ?;", node_id)
    else
        0;

    const eff_token: ?[]const u8 = if (token_opt) |t| (if (t.len > 0) t else fallback_token) else fallback_token;
    var host_alloc_count: i64 = 0;
    var host_item: ?[]u8 = null;
    defer if (host_item) |h| allocator.free(h);
    var host_item_owners: i64 = 0;
    var lease_count: i64 = 0;
    var lock_count: i64 = 0;

    if (eff_token) |tok| if (tok.len > 0) {
        if (res_db.hasTable("host_resource_allocations") catch false) {
            host_alloc_count = queryCount1(res_db, "SELECT COUNT(*) FROM host_resource_allocations WHERE owner_token = ?;", tok);
            if (res_db.prepare("SELECT item_key FROM host_resource_allocations WHERE owner_token = ? ORDER BY item_key ASC LIMIT 1;") catch null) |stmt_val| {
                var stmt = stmt_val;
                defer stmt.deinit();
                stmt.bindText(1, tok) catch {};
                if (stmt.step() catch false) host_item = stmt.columnTextDupe(allocator, 0) catch null;
            }
            if (host_item) |item| {
                host_item_owners = queryCount1(res_db, "SELECT COUNT(*) FROM host_resource_allocations WHERE item_key = ?;", item);
            }
        }
        if (res_db.hasTable("build_slot_leases") catch false) {
            lease_count = queryCount1(res_db, "SELECT COUNT(*) FROM build_slot_leases WHERE owner_token = ?;", tok);
        }
        if (res_db.hasTable("resource_locks") catch false) {
            lock_count = queryCount1(res_db, "SELECT COUNT(*) FROM resource_locks WHERE owner_token = ?;", tok);
        }
    };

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
    if (eff_token) |t| writeJsonStr(w, t) catch return else w.writeAll("null") catch return;
    w.writeAll(",\"ws_state\":") catch return;
    writeJsonStr(w, ws_state) catch return;
    w.writeAll(",\"op_type\":") catch return;
    writeJsonStr(w, op_type) catch return;
    w.writeAll(",\"op_status\":") catch return;
    writeJsonStr(w, op_status) catch return;
    w.print(",\"proj_alloc_count\":{d},\"host_alloc_count\":{d},\"host_item\":", .{ proj_alloc_count, host_alloc_count }) catch return;
    if (host_item) |item| writeJsonStr(w, item) catch return else w.writeAll("null") catch return;
    w.print(",\"host_item_owners\":{d},\"lease_count\":{d},\"resource_lock_count\":{d}}}\n", .{ host_item_owners, lease_count, lock_count }) catch return;
    appendLine(path, line_buf.written());
}

test "ledger_trace is disabled by default and emits ground-truth JSONL when enabled" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    defer test_trace_path = null;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base_z = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base_z);
    const trace_path = try std.Io.Dir.path.join(gpa, &.{ base_z, "trace.jsonl" });
    defer gpa.free(trace_path);

    if (std.c.getenv("METAFS_LEDGER_TRACE") == null) try std.testing.expect(!isEnabled());

    var state_db = try Db.openMemory();
    defer state_db.close();
    try state_db.initSchemaV2();
    try state_db.exec(
        "INSERT INTO repos (repo_id, host_root_path, git_dir_path, ws_root_path, fs_type, cow_capability, created_at_ms, updated_at_ms) VALUES ('repo_a', '/r', '/r/.git', '/ws', 'apfs', 'clonefile', 1, 1);" ++
            "INSERT INTO workspaces (node_id, repo_id, name, state, backend_used, work_path, index_path, base_commit_sha, cursor_commit_sha, origin_kind, host_alloc_token, created_at_ms, updated_at_ms) VALUES ('ws_1', 'repo_a', 'w1', 'creating', 'clonefile', '/w', '/i', '0000000000000000000000000000000000000000', '0000000000000000000000000000000000000000', 'host', 'tok_1', 1, 1);",
    );

    var res_db = try Db.openMemory();
    defer res_db.close();
    try res_db.initHostResourcesSchema();
    try res_db.exec(
        "INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, allocated_at_ms) VALUES ('__ports__', '29400', '{\"port\":29400}', 'tok_1', 1);" ++
            "INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, domain_id) VALUES (123, 1, 'tok_1', 1, 512, 1, 1, 'dom_test');",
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
    try std.testing.expect(std.mem.indexOf(u8, l2, "\"event\":\"ExecAcquireLease\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, l2, "\"domain_id\":\"dom_test\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, l2, "repo_a") == null);
    try std.testing.expect(std.mem.indexOf(u8, l2, "ws_1") == null);
}
