//! Unified OS process, build-slot lease, and `op_journal` liveness classification.
//! Zero internal store dependencies so `lock.zig`, `slots.zig`, and `root.zig`
//! can share a single source of truth without cycles.

const std = @import("std");
const builtin = @import("builtin");

/// Tolerance when comparing recorded `pid_start_time_ms` against OS-reported process start time.
pub const start_time_tolerance_ms: i64 = 2000;

const default_linux_clk_tck: u64 = 100;
const linux_sc_clk_tck: c_int = 2; // Verified in musl generic-musl/unistd.h.

pub const LeaseAliveStatus = enum {
    alive,
    dead,
    indeterminate,

    pub fn asString(self: LeaseAliveStatus) []const u8 {
        return @tagName(self);
    }
};

pub const ProcStatStateAndPgrp = struct {
    state: u8,
    pgrp: i64,
};

const macos = if (builtin.os.tag == .macos) struct {
    const PROC_PIDTBSDINFO: c_int = 3;
    const MAXCOMLEN: usize = 16;

    // Matches macOS SDK `struct proc_bsdinfo` layout (136 bytes).
    const ProcBsdInfo = extern struct {
        pbi_flags: u32,
        pbi_status: u32,
        pbi_xstatus: u32,
        pbi_pid: u32,
        pbi_ppid: u32,
        pbi_uid: u32,
        pbi_gid: u32,
        pbi_ruid: u32,
        pbi_rgid: u32,
        pbi_svuid: u32,
        pbi_svgid: u32,
        rfu_1: u32,
        pbi_comm: [MAXCOMLEN]u8,
        pbi_name: [2 * MAXCOMLEN]u8,
        pbi_nfiles: u32,
        pbi_pgid: u32,
        pbi_pjobc: u32,
        e_tdev: u32,
        e_tpgid: u32,
        pbi_nice: i32,
        pbi_start_tvsec: u64,
        pbi_start_tvusec: u64,
    };

    comptime {
        std.debug.assert(@sizeOf(ProcBsdInfo) == 136);
        std.debug.assert(@offsetOf(ProcBsdInfo, "pbi_start_tvsec") == 120);
        std.debug.assert(@offsetOf(ProcBsdInfo, "pbi_start_tvusec") == 128);
    }

    extern "c" fn proc_pidinfo(
        pid: c_int,
        flavor: c_int,
        arg: u64,
        buffer: ?*anyopaque,
        buffersize: c_int,
    ) c_int;

    fn getProcessStartTimeMs(pid: i64) ?i64 {
        if (pid <= 0 or pid > std.math.maxInt(c_int)) return null;
        var info: ProcBsdInfo = undefined;
        const rc = proc_pidinfo(
            @intCast(pid),
            PROC_PIDTBSDINFO,
            0,
            &info,
            @sizeOf(ProcBsdInfo),
        );
        if (rc < @as(c_int, @sizeOf(ProcBsdInfo))) return null;
        const ms_u128: u128 =
            @as(u128, info.pbi_start_tvsec) * 1000 +
            @as(u128, info.pbi_start_tvusec) / 1000;
        return std.math.cast(i64, ms_u128);
    }
} else struct {};

pub const linux = if (builtin.os.tag == .linux) struct {
    pub fn openReadOnly(path: [*:0]const u8) ?std.os.linux.fd_t {
        const rc = std.os.linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (std.os.linux.errno(rc) != .SUCCESS) return null;
        return @intCast(rc);
    }

    pub fn readAllFixed(path: [*:0]const u8, buf: []u8) ?[]const u8 {
        const fd = openReadOnly(path) orelse return null;
        defer _ = std.os.linux.close(fd);

        var total: usize = 0;
        while (total < buf.len) {
            const rc = std.os.linux.read(fd, buf[total..].ptr, buf.len - total);
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return null;
            if (rc == 0) break;
            total += rc;
        }
        return buf[0..total];
    }

    fn readBootTimeSec() ?u64 {
        const fd = openReadOnly("/proc/stat") orelse return null;
        defer _ = std.os.linux.close(fd);

        var buf: [4096]u8 = undefined;
        var carry: usize = 0;
        while (true) {
            const rc = std.os.linux.read(fd, buf[carry..].ptr, buf.len - carry);
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return null;
            const n = rc;
            const valid_len = carry + n;
            const slice = buf[0..valid_len];

            var start: usize = 0;
            while (std.mem.indexOfScalarPos(u8, slice, start, '\n')) |nl| {
                if (parseProcStatBtimeLine(slice[start..nl])) |btime| return btime;
                start = nl + 1;
            }
            if (n == 0) {
                if (start < valid_len) return parseProcStatBtimeLine(slice[start..valid_len]);
                return null;
            }
            const rem = valid_len - start;
            if (rem == buf.len) {
                // Overlong single line cannot be `btime`; discard it.
                carry = 0;
            } else {
                std.mem.copyForwards(u8, buf[0..rem], slice[start..valid_len]);
                carry = rem;
            }
        }
    }

    fn getClkTck() u64 {
        const raw = std.c.sysconf(linux_sc_clk_tck);
        if (raw > 0) return @intCast(raw);
        return default_linux_clk_tck;
    }

    const ReadStatResult = union(enum) {
        ok: []const u8,
        not_found,
        failed,
    };

    fn readStatFile(path: [*:0]const u8, buf: []u8) ReadStatResult {
        const open_rc = std.os.linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        const open_err = std.os.linux.errno(open_rc);
        if (open_err == .NOENT) return .not_found;
        if (open_err != .SUCCESS) return .failed;
        const fd: std.os.linux.fd_t = @intCast(open_rc);
        defer _ = std.os.linux.close(fd);

        var total: usize = 0;
        while (total < buf.len) {
            const rc = std.os.linux.read(fd, buf[total..].ptr, buf.len - total);
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            if (err == .NOENT or err == .SRCH) return .not_found;
            if (err != .SUCCESS) return .failed;
            if (rc == 0) break;
            total += rc;
        }
        return .{ .ok = buf[0..total] };
    }

    fn isAllAsciiDigits(name: []const u8) bool {
        if (name.len == 0) return false;
        for (name) |c| {
            if (c < '0' or c > '9') return false;
        }
        return true;
    }

    pub fn isPidZombie(pid: i64) bool {
        if (pid <= 0 or pid > std.math.maxInt(i32)) return false;
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/stat", .{pid}) catch return false;
        var stat_buf: [4096]u8 = undefined;
        const content = readAllFixed(path.ptr, &stat_buf) orelse return false;
        const parsed = parseProcStatStateAndPgrp(content) orelse return false;
        return parsed.state == 'Z' or parsed.state == 'X';
    }

    pub fn hasLiveNonZombieInPgid(pgid: i64) ?bool {
        if (pgid <= 0 or pgid > std.math.maxInt(i32)) return false;
        var path_buf: [64]u8 = undefined;
        var stat_buf: [4096]u8 = undefined;
        var saw_indeterminate = false;

        // Fast path: inspect the process-group leader first.
        const leader_path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/stat", .{pgid}) catch return null;
        switch (readStatFile(leader_path.ptr, &stat_buf)) {
            .ok => |content| {
                if (parseProcStatStateAndPgrp(content)) |parsed| {
                    if (parsed.pgrp == pgid and parsed.state != 'Z' and parsed.state != 'X') {
                        return aggregateProcScan(true, saw_indeterminate);
                    }
                } else {
                    saw_indeterminate = true;
                }
            },
            .not_found => {},
            .failed => return null,
        }

        // Slow path: leader is zombie/dead/missing or moved groups; scan numeric /proc entries via getdents64
        // so directory-read errors are distinguishable from EOF and fail closed (return null).
        const open_rc = std.os.linux.open("/proc", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (std.os.linux.errno(open_rc) != .SUCCESS) return null;
        const dir_fd: std.os.linux.fd_t = @intCast(open_rc);
        defer _ = std.os.linux.close(dir_fd);

        var dents_buf: [4096]u8 align(8) = undefined;
        while (true) {
            const rc = std.os.linux.getdents64(dir_fd, &dents_buf, dents_buf.len);
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return null;
            if (rc == 0) break;

            var pos: usize = 0;
            while (pos < rc) {
                const d: *const std.os.linux.dirent64 = @ptrCast(@alignCast(&dents_buf[pos]));
                const name_ptr: [*:0]const u8 = @ptrCast(&d.name);
                const name = std.mem.span(name_ptr);
                pos += d.reclen;
                if (!isAllAsciiDigits(name)) continue;
                const entry_path = std.fmt.bufPrintZ(&path_buf, "/proc/{s}/stat", .{name}) catch {
                    saw_indeterminate = true;
                    continue;
                };
                const content = switch (readStatFile(entry_path.ptr, &stat_buf)) {
                    .ok => |c| c,
                    .not_found => continue,
                    .failed => {
                        saw_indeterminate = true;
                        continue;
                    },
                };
                const parsed = parseProcStatStateAndPgrp(content) orelse {
                    saw_indeterminate = true;
                    continue;
                };
                if (parsed.pgrp == pgid and parsed.state != 'Z' and parsed.state != 'X') {
                    return aggregateProcScan(true, saw_indeterminate);
                }
            }
        }
        return aggregateProcScan(false, saw_indeterminate);
    }

    fn getProcessStartTimeMs(pid: i64) ?i64 {
        if (pid <= 0 or pid > std.math.maxInt(i32)) return null;
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/stat", .{pid}) catch return null;
        var stat_buf: [4096]u8 = undefined;
        const content = readAllFixed(path.ptr, &stat_buf) orelse return null;
        const start_ticks = parseProcStatStartTicks(content) orelse return null;
        const btime_sec = readBootTimeSec() orelse return null;
        const clk_tck = getClkTck();
        const ms_u128: u128 =
            @as(u128, btime_sec) * 1000 +
            (@as(u128, start_ticks) * 1000) / @as(u128, clk_tck);
        return std.math.cast(i64, ms_u128);
    }
} else struct {};

pub fn aggregateProcScan(saw_live: bool, saw_indeterminate: bool) ?bool {
    if (saw_live) return true;
    if (saw_indeterminate) return null;
    return false;
}

pub fn parseProcStatStateAndPgrp(content: []const u8) ?ProcStatStateAndPgrp {
    const close_idx = std.mem.lastIndexOfScalar(u8, content, ')') orelse return null;
    if (close_idx + 1 >= content.len) return null;
    var it = std.mem.tokenizeAny(u8, content[close_idx + 1 ..], " \t\r\n");
    // Field 3 (`state`) is token 0; field 4 (`ppid`) is token 1; field 5 (`pgrp`) is token 2.
    const state_tok = it.next() orelse return null;
    if (state_tok.len == 0) return null;
    _ = it.next() orelse return null;
    const pgrp_tok = it.next() orelse return null;
    const pgrp = std.fmt.parseInt(i64, pgrp_tok, 10) catch return null;
    return .{ .state = state_tok[0], .pgrp = pgrp };
}

pub fn parseProcStatStartTicks(content: []const u8) ?u64 {
    const close_idx = std.mem.lastIndexOfScalar(u8, content, ')') orelse return null;
    if (close_idx + 1 >= content.len) return null;
    var it = std.mem.tokenizeAny(u8, content[close_idx + 1 ..], " \t\r\n");
    // Field 3 (`state`) is token 0; field 22 (`starttime`) is token 19.
    var idx: usize = 0;
    while (it.next()) |tok| : (idx += 1) {
        if (idx == 19) return std.fmt.parseInt(u64, tok, 10) catch null;
    }
    return null;
}

pub fn parseProcStatBtimeLine(line: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, line, "btime ")) return null;
    var it = std.mem.tokenizeAny(u8, line[6..], " \t\r");
    const num = it.next() orelse return null;
    return std.fmt.parseInt(u64, num, 10) catch null;
}

pub fn isPidZombie(pid: i64) bool {
    return if (builtin.os.tag == .linux) linux.isPidZombie(pid) else false;
}

pub fn hasLiveNonZombieInPgid(pgid: i64) ?bool {
    return if (builtin.os.tag == .linux) linux.hasLiveNonZombieInPgid(pgid) else null;
}

pub fn currentPid() i64 {
    return @intCast(std.c.getpid());
}

/// Cross-platform POSIX PID liveness check via `kill(pid, 0)`.
/// Returns `false` for invalid PIDs (`<= 0` or exceeding `pid_t`) or `ESRCH`.
/// Returns `true` on `0` or `EPERM` (process exists, owned by another user).
/// Fails safe (`true`) on unexpected errno so live holders are not stolen.
pub fn isPidAlive(pid: i64) bool {
    if (pid <= 0) return false;
    if (pid > std.math.maxInt(std.c.pid_t)) return false;
    const target: std.c.pid_t = @intCast(pid);
    return switch (std.c.errno(std.c.kill(target, @enumFromInt(0)))) {
        .SUCCESS, .PERM => true,
        .SRCH => false,
        else => true,
    };
}

/// Cross-platform POSIX process-group liveness check via `kill(-pgid, 0)`.
/// Returns `false` for invalid PGIDs (`<= 0` or exceeding `pid_t`) or `ESRCH`.
/// Returns `true` on `0` or `EPERM` (at least one process in the group exists).
/// Fails safe (`true`) on unexpected errno so live groups are not reclaimed.
pub fn isProcessGroupAlive(pgid: i64) bool {
    if (pgid <= 0) return false;
    if (pgid > std.math.maxInt(std.c.pid_t)) return false;
    const target: std.c.pid_t = -@as(std.c.pid_t, @intCast(pgid));
    return switch (std.c.errno(std.c.kill(target, @enumFromInt(0)))) {
        .SUCCESS, .PERM => true,
        .SRCH => false,
        else => true,
    };
}

pub fn getProcessStartTimeMs(pid: i64) ?i64 {
    return switch (builtin.os.tag) {
        .macos => macos.getProcessStartTimeMs(pid),
        .linux => linux.getProcessStartTimeMs(pid),
        else => null,
    };
}

pub fn startTimeMatches(actual_ms: i64, expected_ms: i64) bool {
    const diff: i128 = @as(i128, actual_ms) - @as(i128, expected_ms);
    const abs_diff: i128 = if (diff < 0) -diff else diff;
    return abs_diff <= start_time_tolerance_ms;
}

/// Pure single-holder (`holder_pid` or `holder_pgid`) liveness decision function.
/// `start_matches == null` models transient start-time probe failure (`indeterminate`);
/// `proc_has_live == null` models Linux `/proc` scan failure (`indeterminate`), while
/// `proc_has_live == false` models Linux zombie PID / empty non-zombie PGID (`dead`).
pub fn evalSingleHolderLiveness(
    kill_status: LeaseAliveStatus,
    has_expected_start: bool,
    start_matches: ?bool,
    is_pid: bool,
    proc_has_live: ?bool,
) LeaseAliveStatus {
    if (kill_status != .alive) return kill_status;
    var start_probe_failed = false;
    if (has_expected_start) {
        if (start_matches) |matched| {
            if (!matched) return .dead;
        } else if (is_pid) {
            return .indeterminate;
        } else {
            start_probe_failed = true;
        }
    }
    const live_ok = proc_has_live orelse return .indeterminate;
    if (!live_ok) return .dead;
    return if (start_probe_failed) .indeterminate else .alive;
}

/// Pure dual-holder (`holder_pid` OR bound `holder_pgid`) lease liveness combiner.
pub fn evalLeaseLiveness(
    pid_status: LeaseAliveStatus,
    has_pgid: bool,
    pgid_status: LeaseAliveStatus,
) LeaseAliveStatus {
    if (pid_status == .alive) return .alive;
    if (has_pgid) {
        if (pgid_status == .alive) return .alive;
        if (pid_status == .indeterminate or pgid_status == .indeterminate) return .indeterminate;
        return .dead;
    }
    return pid_status;
}

fn classifyPidLiveness(holder_pid: i64, expected_start_ms: i64) LeaseAliveStatus {
    if (holder_pid <= 0 or holder_pid > std.math.maxInt(std.c.pid_t)) return .dead;
    const target: std.c.pid_t = @intCast(holder_pid);
    const kill_st: LeaseAliveStatus = switch (std.c.errno(std.c.kill(target, @enumFromInt(0)))) {
        .SUCCESS, .PERM => .alive,
        .SRCH => .dead,
        else => .indeterminate,
    };
    if (kill_st != .alive) return kill_st;
    const start_matches: ?bool = if (expected_start_ms > 0)
        if (getProcessStartTimeMs(holder_pid)) |actual_ms| startTimeMatches(actual_ms, expected_start_ms) else null
    else
        true;
    const proc_has_live: ?bool = if (builtin.os.tag == .linux) !linux.isPidZombie(holder_pid) else true;
    return evalSingleHolderLiveness(kill_st, expected_start_ms > 0, start_matches, true, proc_has_live);
}

fn classifyPgidLiveness(holder_pgid: i64, pgid_start_ms: i64) LeaseAliveStatus {
    if (holder_pgid <= 0 or holder_pgid > std.math.maxInt(std.c.pid_t)) return .dead;
    const target: std.c.pid_t = -@as(std.c.pid_t, @intCast(holder_pgid));
    const kill_st: LeaseAliveStatus = switch (std.c.errno(std.c.kill(target, @enumFromInt(0)))) {
        .SUCCESS, .PERM => .alive,
        .SRCH => .dead,
        else => .indeterminate,
    };
    if (kill_st != .alive) return kill_st;
    const check_start = pgid_start_ms > 0 and isPidAlive(holder_pgid);
    const start_matches: ?bool = if (check_start)
        if (getProcessStartTimeMs(holder_pgid)) |actual_ms| startTimeMatches(actual_ms, pgid_start_ms) else null
    else
        true;
    const proc_has_live: ?bool = if (builtin.os.tag == .linux) linux.hasLiveNonZombieInPgid(holder_pgid) else true;
    return evalSingleHolderLiveness(kill_st, check_start, start_matches, false, proc_has_live);
}

/// Checks whether a single process is still alive (or indeterminate on transient probe failure)
/// using PID existence, optional start-time verification, and Linux zombie detection.
pub fn isProcessAlive(pid: i64, expected_start_ms: i64) bool {
    return classifyPidLiveness(pid, expected_start_ms) != .dead;
}

/// Checks whether a process group is still alive (or indeterminate on transient probe failure).
pub fn isHolderPgidAlive(holder_pgid: i64, pgid_start_ms: i64) bool {
    return classifyPgidLiveness(holder_pgid, pgid_start_ms) != .dead;
}

/// Classifies a `build_slot_leases` record as `alive`, `dead`, or `indeterminate`.
/// Either a live wrapper PID or a live bound child PGID keeps the lease `alive`.
pub fn classifyLeaseLiveness(
    holder_pid: i64,
    expected_start_ms: i64,
    holder_pgid: i64,
    pgid_start_ms: i64,
) LeaseAliveStatus {
    const pid_status = classifyPidLiveness(holder_pid, expected_start_ms);
    if (pid_status == .alive) return .alive;
    const pgid_status: LeaseAliveStatus = if (holder_pgid > 0) classifyPgidLiveness(holder_pgid, pgid_start_ms) else .dead;
    return evalLeaseLiveness(pid_status, holder_pgid > 0, pgid_status);
}

/// Checks whether a `build_slot_leases` row is still live, returning `true` while
/// EITHER the wrapper `holder_pid` OR the child `holder_pgid` (when bound) is alive
/// or indeterminate (fail-safe so transient probe failures do not steal live leases).
pub fn isLeaseRecordAlive(
    holder_pid: i64,
    expected_start_ms: i64,
    holder_pgid: i64,
    pgid_start_ms: i64,
) bool {
    return classifyLeaseLiveness(holder_pid, expected_start_ms, holder_pgid, pgid_start_ms) != .dead;
}

/// Verifies both OS PID existence and process start time (2s tolerance) to defeat PID reuse.
pub fn isLeaseHolderAlive(pid: i64, expected_start_time_ms: i64) bool {
    return isLeaseRecordAlive(pid, expected_start_time_ms, 0, 0);
}

/// Checks whether an `op_journal` holder process is still alive (or indeterminate).
pub fn isOpHolderAlive(pid: i64, pid_start_time_ms: i64) bool {
    return isProcessAlive(pid, pid_start_time_ms);
}

test "OS PGID liveness smoke check with spawn and immediate kill" {
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const pgid: i64 = @intCast(child.id orelse return error.TestUnexpectedResult);
    const pgid_start = getProcessStartTimeMs(pgid) orelse return error.TestUnexpectedResult;
    try std.testing.expect(isLeaseRecordAlive(999_999_999, 1000, pgid, pgid_start));
    try std.testing.expect(!isLeaseRecordAlive(999_999_999, 1000, pgid, pgid_start + 60_000));
    child.kill(io);
    try std.testing.expect(!isProcessGroupAlive(pgid));
    try std.testing.expect(!isLeaseRecordAlive(999_999_999, 1000, pgid, pgid_start));
}
