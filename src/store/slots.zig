//! Global host build concurrency slot pool (`build_slot_leases`) serialized by
//! `<locks_dir>/build_slots.lock` (`flock(LOCK_EX)`) and SQLite `BEGIN IMMEDIATE`
//! transactions, with OS PID + process start-time liveness checking to resist PID reuse.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const sqlite = @import("sqlite.zig");
const lock = @import("lock.zig");
const liveness = @import("liveness.zig");
const ledger_trace = @import("ledger_trace.zig");

pub const Db = sqlite.Db;
pub const Error = sqlite.Error || error{ SlotTimeout, NodeNotReady, NodeBusy };

pub const start_time_tolerance_ms = liveness.start_time_tolerance_ms;
pub const LeaseAliveStatus = liveness.LeaseAliveStatus;
pub const currentPid = liveness.currentPid;
pub const isPidAlive = liveness.isPidAlive;
pub const isProcessGroupAlive = liveness.isProcessGroupAlive;
pub const getProcessStartTimeMs = liveness.getProcessStartTimeMs;
pub const startTimeMatches = liveness.startTimeMatches;
pub const isProcessAlive = liveness.isProcessAlive;
pub const isHolderPgidAlive = liveness.isHolderPgidAlive;
pub const classifyLeaseLiveness = liveness.classifyLeaseLiveness;
pub const isLeaseRecordAlive = liveness.isLeaseRecordAlive;
pub const isLeaseHolderAlive = liveness.isLeaseHolderAlive;
pub const isOpHolderAlive = liveness.isOpHolderAlive;
pub const parseProcStatStateAndPgrp = liveness.parseProcStatStateAndPgrp;
pub const parseProcStatStartTicks = liveness.parseProcStatStartTicks;
pub const parseProcStatBtimeLine = liveness.parseProcStatBtimeLine;
pub const aggregateProcScan = liveness.aggregateProcScan;
pub const isPidZombie = liveness.isPidZombie;
pub const hasLiveNonZombieInPgid = liveness.hasLiveNonZombieInPgid;

pub const LeaseMode = enum {
    pooled,
    unpooled,

    pub fn dbName(self: LeaseMode) []const u8 {
        return @tagName(self);
    }

    pub fn fromDbName(raw: []const u8) sqlite.Error!LeaseMode {
        return std.meta.stringToEnum(LeaseMode, raw) orelse error.InvalidEnum;
    }
};

const backoff_schedule_ms = [_]u64{ 20, 50, 100, 250 };
const mib_bytes: u64 = 1024 * 1024;

pub const HostResources = struct {
    total_cpus: u32,
    total_ram_mb: u64,
    avail_ram_mb: u64,
};

pub const BuildSlotLeaseRecord = struct {
    slot_id: i64,
    holder_pid: i64,
    pid_start_time_ms: i64,
    holder_pgid: i64,
    pgid_start_time_ms: i64,
    /// Opaque host allocation token (zero project metadata stored in `resources.db`).
    owner_token: ?[]u8,
    jobs_granted: u32,
    mem_budget_mb: u64,
    acquired_at_ms: i64,
    heartbeat_at_ms: i64,
    lease_mode: LeaseMode,

    pub fn deinit(self: *BuildSlotLeaseRecord, allocator: std.mem.Allocator) void {
        if (self.owner_token) |s| allocator.free(s);
    }
};

pub const SlotRequest = struct {
    /// Opaque token recorded in pure host `resources.db` (`build_slot_leases.owner_token`).
    owner_token: ?[]const u8 = null,
    /// Optional project-plane DB + node_id for pre-lease readiness check (never stored in `resources.db`).
    repo_db: ?*Db = null,
    repo_node_id: ?[]const u8 = null,
    repo_locks_dir: ?[]const u8 = null,
    /// Optional peer ledger DB consulted read-only before opening primary tx so split-brain pooled leases never oversubscribe.
    peer_db: ?*Db = null,
    requested_jobs: ?u32 = null,
    mem_per_job_mb: u32 = 900,
    max_jobs_per_ws: u32 = 0,
    timeout_ms: u64 = 300_000,
    /// Deterministic override used by tests and explicit pool caps.
    global_max_jobs_override: ?u32 = null,
    lease_mode: LeaseMode = .pooled,
    validate_node_ready: bool = false,
};

pub const AcquiredSlot = struct {
    slot_id: i64,
    jobs_granted: u32,
    mem_budget_mb: u64,
    global_max_jobs: u32,
    reclaimed_zombies: u64,
};

/// Exclusive OS `flock(LOCK_EX)` guard on `<locks_dir>/build_slots.lock`.
/// Separate open file descriptions contend across both threads and processes on POSIX.
pub const BuildSlotsLock = struct {
    file: std.Io.File,
    io: std.Io,
    locked: bool,

    pub fn acquire(io: std.Io, locks_dir: []const u8) sqlite.Error!BuildSlotsLock {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const lock_path = std.fmt.bufPrint(&path_buf, "{s}/build_slots.lock", .{locks_dir}) catch {
            return error.InvalidInput;
        };

        std.Io.Dir.cwd().createDirPath(io, locks_dir) catch return error.IoFailed;
        const file = std.Io.Dir.cwd().createFile(io, lock_path, .{
            .truncate = false,
            .read = true,
        }) catch return error.IoFailed;
        errdefer file.close(io);

        file.lock(io, .exclusive) catch return error.LockFailed;
        return .{ .file = file, .io = io, .locked = true };
    }

    pub fn release(self: *BuildSlotsLock) void {
        if (!self.locked) return;
        self.file.unlock(self.io);
        self.file.close(self.io);
        self.locked = false;
    }
};

// ---------------------------------------------------------------------------
// Platform bindings & resource / process-start probes
// ---------------------------------------------------------------------------

const macos = if (builtin.os.tag == .macos) struct {
    const mach_port_t = u32;
    const HOST_VM_INFO64: c_int = 4;
    const HOST_VM_INFO64_REV1_COUNT: u32 = 38;

    // Matches macOS SDK `struct vm_statistics64` rev1 layout (152 bytes = 38 * u32).
    const VmStatistics64Rev1 = extern struct {
        free_count: u32,
        active_count: u32,
        inactive_count: u32,
        wire_count: u32,
        zero_fill_count: u64,
        reactivations: u64,
        pageins: u64,
        pageouts: u64,
        faults: u64,
        cow_faults: u64,
        lookups: u64,
        hits: u64,
        purges: u64,
        purgeable_count: u32,
        speculative_count: u32,
        decompressions: u64,
        compressions: u64,
        swapins: u64,
        swapouts: u64,
        compressor_page_count: u32,
        throttled_count: u32,
        external_page_count: u32,
        internal_page_count: u32,
        total_uncompressed_pages_in_compressor: u64,
    };

    comptime {
        std.debug.assert(@sizeOf(VmStatistics64Rev1) == HOST_VM_INFO64_REV1_COUNT * 4);
        std.debug.assert(@offsetOf(VmStatistics64Rev1, "free_count") == 0);
        std.debug.assert(@offsetOf(VmStatistics64Rev1, "inactive_count") == 8);
        std.debug.assert(@offsetOf(VmStatistics64Rev1, "purgeable_count") == 88);
        std.debug.assert(@offsetOf(VmStatistics64Rev1, "speculative_count") == 92);
        std.debug.assert(@offsetOf(VmStatistics64Rev1, "external_page_count") == 136);
    }

    extern "c" fn sysctlbyname(
        name: [*:0]const u8,
        oldp: ?*anyopaque,
        oldlenp: *usize,
        newp: ?*anyopaque,
        newlen: usize,
    ) c_int;
    extern "c" fn mach_host_self() mach_port_t;
    extern "c" var mach_task_self_: mach_port_t;
    extern "c" fn mach_port_deallocate(task: mach_port_t, name: mach_port_t) c_int;
    extern "c" fn host_statistics64(
        host_priv: mach_port_t,
        flavor: c_int,
        host_info64_out: [*]u32,
        host_info64_out_cnt: *u32,
    ) c_int;

    fn sysctlValue(comptime T: type, name: [*:0]const u8) ?T {
        var val: T = undefined;
        var len: usize = @sizeOf(T);
        if (sysctlbyname(name, &val, &len, null, 0) != 0) return null;
        if (len != @sizeOf(T)) return null;
        return val;
    }

    fn probeHostResources() HostResources {
        const cpus: u32 = blk: {
            if (sysctlValue(c_int, "hw.ncpu")) |raw| {
                if (raw > 0) break :blk @intCast(raw);
            }
            const fallback = std.Thread.getCpuCount() catch 1;
            break :blk @max(@as(u32, 1), @as(u32, @intCast(@min(fallback, std.math.maxInt(u32)))));
        };

        const total_ram_mb: u64 = blk: {
            if (sysctlValue(u64, "hw.memsize")) |bytes| {
                const mb = bytes / mib_bytes;
                if (mb > 0) break :blk mb;
            }
            break :blk 1024;
        };

        const page_size: u64 = blk: {
            if (sysctlValue(c_int, "hw.pagesize")) |ps| {
                if (ps > 0) break :blk @intCast(ps);
            }
            if (sysctlValue(u64, "hw.pagesize")) |ps64| {
                if (ps64 > 0) break :blk ps64;
            }
            break :blk 0;
        };

        var avail_ram_mb: u64 = total_ram_mb / 2;
        if (page_size > 0) {
            const host = mach_host_self();
            defer _ = mach_port_deallocate(mach_task_self_, host);

            var vm: VmStatistics64Rev1 = undefined;
            var count: u32 = HOST_VM_INFO64_REV1_COUNT;
            const kr = host_statistics64(host, HOST_VM_INFO64, @ptrCast(&vm), &count);
            if (kr == 0 and count >= HOST_VM_INFO64_REV1_COUNT) {
                // `speculative_count` is already included in `free_count` per SDK header.
                const avail_pages: u64 =
                    @as(u64, vm.free_count) +
                    @as(u64, vm.inactive_count) +
                    @as(u64, vm.purgeable_count);
                const avail_bytes: u128 = @as(u128, avail_pages) * @as(u128, page_size);
                if (avail_bytes > 0) {
                    const mb_u128 = avail_bytes / mib_bytes;
                    avail_ram_mb = @intCast(@min(mb_u128, total_ram_mb));
                }
            }
        }

        return .{
            .total_cpus = cpus,
            .total_ram_mb = total_ram_mb,
            .avail_ram_mb = @min(avail_ram_mb, total_ram_mb),
        };
    }
} else struct {};

const linux = if (builtin.os.tag == .linux) struct {
    fn probeHostResources() HostResources {
        const cpu_raw = std.Thread.getCpuCount() catch 1;
        const cpus: u32 = @max(@as(u32, 1), @as(u32, @intCast(@min(cpu_raw, std.math.maxInt(u32)))));

        var buf: [8192]u8 = undefined;
        if (liveness.linux.readAllFixed("/proc/meminfo", &buf)) |content| {
            const parsed = parseProcMeminfo(content);
            const total_mb = if (parsed.total_mb) |t| @max(@as(u64, 1), t) else 1024;
            const avail_raw = parsed.avail_mb orelse parsed.free_mb orelse (total_mb / 2);
            return .{
                .total_cpus = cpus,
                .total_ram_mb = total_mb,
                .avail_ram_mb = @min(avail_raw, total_mb),
            };
        }
        return .{
            .total_cpus = cpus,
            .total_ram_mb = 1024,
            .avail_ram_mb = 512,
        };
    }
} else struct {};

const ProcMeminfo = struct {
    total_mb: ?u64 = null,
    avail_mb: ?u64 = null,
    free_mb: ?u64 = null,
};

fn parseMeminfoKiB(line: []const u8, prefix: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const rest = std.mem.trimStart(u8, line[prefix.len..], " \t");
    var it = std.mem.tokenizeAny(u8, rest, " \t\r");
    const num = it.next() orelse return null;
    return std.fmt.parseInt(u64, num, 10) catch null;
}

fn parseProcMeminfo(content: []const u8) ProcMeminfo {
    var out: ProcMeminfo = .{};
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (out.total_mb == null) {
            if (parseMeminfoKiB(line, "MemTotal:")) |kib| out.total_mb = kib / 1024;
        }
        if (out.avail_mb == null) {
            if (parseMeminfoKiB(line, "MemAvailable:")) |kib| out.avail_mb = kib / 1024;
        }
        if (out.free_mb == null) {
            if (parseMeminfoKiB(line, "MemFree:")) |kib| out.free_mb = kib / 1024;
        }
    }
    return out;
}

pub fn probeHostResources() HostResources {
    return switch (builtin.os.tag) {
        .macos => macos.probeHostResources(),
        .linux => linux.probeHostResources(),
        else => blk: {
            const raw = std.Thread.getCpuCount() catch 1;
            break :blk .{
                .total_cpus = @max(@as(u32, 1), @as(u32, @intCast(@min(raw, std.math.maxInt(u32))))),
                .total_ram_mb = 4096,
                .avail_ram_mb = 2048,
            };
        },
    };
}

/// Global concurrency budget per DESIGN.md §6.3.
pub fn computeGlobalMaxJobs(res: HostResources, mem_per_job_mb: u32) u32 {
    const cpu_budget: u32 = @max(@as(u32, 1), res.total_cpus -| 1);
    const mem_cap: u64 = @min(
        (res.total_ram_mb *| 70) / 100,
        (res.avail_ram_mb *| 85) / 100,
    );
    const denom: u64 = @max(@as(u64, 1), @as(u64, mem_per_job_mb));
    const mem_jobs_u64: u64 = @max(@as(u64, 1), mem_cap / denom);
    const mem_jobs: u32 = @intCast(@min(mem_jobs_u64, std.math.maxInt(u32)));
    return @max(@as(u32, 1), @min(cpu_budget, mem_jobs));
}

/// Default per-invocation cap for pooled builds when neither `--jobs` nor
/// `build.max_jobs_per_ws` is explicitly specified: `max(1, global_max / 2)`.
/// Leaves headroom for concurrent builds and lightweight pooled checks across repos.
pub fn defaultPooledJobsCap(global_max: u32, max_jobs_per_ws: u32) u32 {
    if (max_jobs_per_ws > 0) {
        return @max(@as(u32, 1), @min(global_max, max_jobs_per_ws));
    }
    return @max(@as(u32, 1), global_max / 2);
}

/// Shared job-grant calculation used by both `acquireBuildSlot` and `exec --dry-run`.
pub fn computeGrantedJobs(
    lease_mode: LeaseMode,
    global_max: u32,
    free: u32,
    requested_jobs: ?u32,
    max_jobs_per_ws: u32,
) u32 {
    if (lease_mode == .unpooled) {
        if (requested_jobs) |r| return @max(@as(u32, 1), r);
        if (max_jobs_per_ws > 0) return @max(@as(u32, 1), @min(global_max, max_jobs_per_ws));
        return @max(@as(u32, 1), global_max);
    }
    if (requested_jobs) |r| {
        const cap: u32 = if (max_jobs_per_ws > 0) @min(free, max_jobs_per_ws) else free;
        return @max(@as(u32, 1), @min(r, cap));
    }
    const default_cap = defaultPooledJobsCap(global_max, max_jobs_per_ws);
    return @max(@as(u32, 1), @min(free, default_cap));
}

// ---------------------------------------------------------------------------
// Slot lease CRUD & serialized acquisition
// ---------------------------------------------------------------------------

/// Deletes all `build_slot_leases` rows whose holder PID/PGID is dead or recycled.
/// Caller is responsible for holding `BuildSlotsLock` and an active transaction when atomicity
/// with subsequent queries is required.
pub fn reclaimDeadBuildSlots(allocator: std.mem.Allocator, db: *Db) Error!u64 {
    var dead_ids: std.ArrayList(i64) = .empty;
    defer dead_ids.deinit(allocator);

    {
        var stmt = try db.prepare(
            "SELECT slot_id, holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms FROM build_slot_leases;",
        );
        defer stmt.deinit();
        while (try stmt.step()) {
            const slot_id = stmt.columnInt64(0);
            const holder_pid = stmt.columnInt64(1);
            const start_time_ms = stmt.columnInt64(2);
            const holder_pgid = stmt.columnInt64(3);
            const pgid_start_time_ms = stmt.columnInt64(4);
            if (!isLeaseRecordAlive(holder_pid, start_time_ms, holder_pgid, pgid_start_time_ms)) {
                try dead_ids.append(allocator, slot_id);
            }
        }
    }

    if (dead_ids.items.len == 0) return 0;

    var del = try db.prepare("DELETE FROM build_slot_leases WHERE slot_id = ?;");
    defer del.deinit();

    var reclaimed: u64 = 0;
    for (dead_ids.items) |slot_id| {
        try del.reset();
        try del.clearBindings();
        try del.bindInt64(1, slot_id);
        try del.execDone();
        const changed = db.changes();
        if (changed > 0) reclaimed += @intCast(changed);
    }
    if (reclaimed > 0) core.rv.hit(.slot_reclaim_dead_lease);
    return reclaimed;
}

/// Serialized zombie slot cleanup intended for `metafs doctor --repair`.
pub fn reclaimDeadBuildSlotsLocked(
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *Db,
    locks_dir: []const u8,
) Error!u64 {
    var guard = try BuildSlotsLock.acquire(io, locks_dir);
    defer guard.release();

    try db.beginImmediate();
    errdefer db.rollback();

    const reclaimed = try reclaimDeadBuildSlots(allocator, db);
    try db.commit();
    return reclaimed;
}

fn resolveGlobalMaxJobs(req: SlotRequest) u32 {
    if (req.global_max_jobs_override) |override| {
        return @max(@as(u32, 1), override);
    }
    return computeGlobalMaxJobs(probeHostResources(), req.mem_per_job_mb);
}

fn validateNodeReadyForBuild(db: *Db, node_id: []const u8) Error!void {
    {
        var stmt = try db.prepare("SELECT state FROM workspaces WHERE node_id = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, node_id);
        if (!try stmt.step()) return error.NodeNotReady;
        if (!std.mem.eql(u8, stmt.columnText(0), "ready")) return error.NodeNotReady;
    }

    // Pending (live or dead PID) and `needs_doctor` ops must all block execution until `doctor --repair` reconciles them.
    if (try lock.hasRecoverableOpForNode(db, node_id)) {
        return error.NodeBusy;
    }
}

fn insertBuildSlotRow(
    db: *Db,
    holder_pid: i64,
    pid_start_ms: i64,
    req: SlotRequest,
    granted: u32,
    mem_budget_mb: u64,
    now_ms: i64,
) Error!i64 {
    var ins = try db.prepare(
        \\INSERT INTO build_slot_leases (
        \\    owner_token, holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms,
        \\    jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode
        \\) VALUES (?, ?, ?, 0, 0, ?, ?, ?, ?, ?);
    );
    defer ins.deinit();

    try ins.bindOptText(1, req.owner_token);
    try ins.bindInt64(2, holder_pid);
    try ins.bindInt64(3, pid_start_ms);
    try ins.bindInt64(4, @intCast(granted));
    try ins.bindInt64(5, std.math.cast(i64, mem_budget_mb) orelse std.math.maxInt(i64));
    try ins.bindInt64(6, now_ms);
    try ins.bindInt64(7, now_ms);
    try ins.bindText(8, req.lease_mode.dbName());
    try ins.execDone();

    return db.lastInsertRowId();
}

/// Acquires a global build slot lease under the deadlock-free lock hierarchy:
/// `RepoNodeLock(repo_node_id)` -> validate on `repo_db` (closed before touching `db`) ->
/// `BuildSlotsLock(locks_dir)` -> `BEGIN IMMEDIATE` on `db`.
/// Releases all locks and rolls back before exponential backoff (`20ms -> 50ms -> 100ms -> 250ms`).
pub fn acquireBuildSlot(
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *Db,
    locks_dir: []const u8,
    req: SlotRequest,
) Error!AcquiredSlot {
    if (req.owner_token) |tok| {
        try core.rv.require(
            std.mem.indexOfScalar(u8, tok, '/') == null and
                std.mem.indexOfScalar(u8, tok, '\\') == null,
            "slot_lease_opaque_owner_token",
        );
    }
    const start_mono_ms: i64 = std.Io.Clock.awake.now(io).toMilliseconds();
    const my_pid = currentPid();
    const my_start_opt = getProcessStartTimeMs(my_pid);
    var total_reclaimed: u64 = 0;
    var backoff_idx: usize = 0;

    while (true) {
        const global_max = resolveGlobalMaxJobs(req);

        {
            const node_locks_dir = req.repo_locks_dir orelse locks_dir;
            var node_guard: ?lock.NodeLock = if (req.repo_node_id) |nid|
                try lock.NodeLock.acquire(io, node_locks_dir, nid)
            else
                null;
            defer if (node_guard) |*ng| ng.release();

            // Strictly validate readiness on project plane BEFORE opening any tx on `db` (never dual-tx!).
            if (req.validate_node_ready) {
                if (req.repo_node_id) |nid| {
                    const rdb = req.repo_db orelse db;
                    try validateNodeReadyForBuild(rdb, nid);
                }
            }

            var guard = try BuildSlotsLock.acquire(io, locks_dir);
            defer guard.release();

            const PeerPooled = struct {
                pid: i64,
                start_ms: i64,
                jobs: i64,
            };
            var peer_entries: std.ArrayList(PeerPooled) = .empty;
            defer peer_entries.deinit(allocator);
            if (req.lease_mode == .pooled) {
                if (req.peer_db) |pdb| {
                    if (pdb != db) {
                        if (listActiveBuildSlotsReadOnly(allocator, pdb) catch null) |prows| {
                            defer {
                                for (prows) |*pr| pr.deinit(allocator);
                                allocator.free(prows);
                            }
                            for (prows) |pr| {
                                if (pr.lease_mode == .pooled and
                                    isLeaseRecordAlive(pr.holder_pid, pr.pid_start_time_ms, pr.holder_pgid, pr.pgid_start_time_ms))
                                {
                                    peer_entries.append(allocator, .{
                                        .pid = pr.holder_pid,
                                        .start_ms = pr.pid_start_time_ms,
                                        .jobs = @intCast(pr.jobs_granted),
                                    }) catch {};
                                }
                            }
                        }
                    }
                }
            }

            try db.beginImmediate();
            var tx_open = true;
            errdefer if (tx_open) db.rollback();

            total_reclaimed += try reclaimDeadBuildSlots(allocator, db);

            const PrimaryKey = struct { pid: i64, start_ms: i64 };
            var primary_keys: std.ArrayList(PrimaryKey) = .empty;
            defer primary_keys.deinit(allocator);
            var used: i64 = 0;
            {
                var p_stmt = try db.prepare(
                    "SELECT holder_pid, pid_start_time_ms, jobs_granted FROM build_slot_leases WHERE lease_mode = 'pooled';",
                );
                defer p_stmt.deinit();
                while (try p_stmt.step()) {
                    const pid_v = p_stmt.columnInt64(0);
                    const start_v = p_stmt.columnInt64(1);
                    const jobs_v = @max(@as(i64, 0), p_stmt.columnInt64(2));
                    used += jobs_v;
                    if (peer_entries.items.len > 0 and start_v > 0) {
                        primary_keys.append(allocator, .{ .pid = pid_v, .start_ms = start_v }) catch {};
                    }
                }
            }
            for (peer_entries.items) |pe| {
                var dup = false;
                if (pe.start_ms > 0) {
                    for (primary_keys.items) |pk| {
                        if (pk.pid == pe.pid and pk.start_ms == pe.start_ms) {
                            dup = true;
                            break;
                        }
                    }
                }
                if (!dup) used += pe.jobs;
            }

            if (req.lease_mode == .unpooled) {
                const granted = computeGrantedJobs(.unpooled, global_max, global_max, req.requested_jobs, req.max_jobs_per_ws);
                const mem_budget_mb: u64 = @as(u64, granted) * @as(u64, req.mem_per_job_mb);
                const now_ms: i64 = std.Io.Clock.real.now(io).toMilliseconds();
                const pid_start_ms: i64 = my_start_opt orelse 0;

                const slot_id = try insertBuildSlotRow(db, my_pid, pid_start_ms, req, granted, mem_budget_mb, now_ms);
                try db.commit();
                tx_open = false;
                core.rv.hit(.slot_acquire_unpooled);
                if (req.owner_token) |tok| ledger_trace.emitLeaseEvent(.ExecAcquireLease, tok, db);

                return .{
                    .slot_id = slot_id,
                    .jobs_granted = granted,
                    .mem_budget_mb = mem_budget_mb,
                    .global_max_jobs = global_max,
                    .reclaimed_zombies = total_reclaimed,
                };
            }

            if (used < @as(i64, global_max)) {
                const free: u32 = @intCast(@as(i64, global_max) - used);
                const granted = computeGrantedJobs(.pooled, global_max, free, req.requested_jobs, req.max_jobs_per_ws);
                const mem_budget_mb: u64 = @as(u64, granted) * @as(u64, req.mem_per_job_mb);
                const now_ms: i64 = std.Io.Clock.real.now(io).toMilliseconds();
                const pid_start_ms: i64 = my_start_opt orelse 0;

                const slot_id = try insertBuildSlotRow(db, my_pid, pid_start_ms, req, granted, mem_budget_mb, now_ms);
                try db.commit();
                tx_open = false;
                core.rv.hit(.slot_acquire_pooled);
                if (req.owner_token) |tok| ledger_trace.emitLeaseEvent(.ExecAcquireLease, tok, db);

                return .{
                    .slot_id = slot_id,
                    .jobs_granted = granted,
                    .mem_budget_mb = mem_budget_mb,
                    .global_max_jobs = global_max,
                    .reclaimed_zombies = total_reclaimed,
                };
            }

            db.rollback();
            tx_open = false;
        }

        const now_mono_ms: i64 = std.Io.Clock.awake.now(io).toMilliseconds();
        const elapsed_i128: i128 = @as(i128, now_mono_ms) - @as(i128, start_mono_ms);
        const elapsed_ms: u64 = if (elapsed_i128 <= 0)
            0
        else
            @intCast(@min(elapsed_i128, std.math.maxInt(u64)));

        if (elapsed_ms >= req.timeout_ms) return error.SlotTimeout;

        const remaining_ms = req.timeout_ms - elapsed_ms;
        const sleep_ms = @min(backoff_schedule_ms[backoff_idx], remaining_ms);
        if (backoff_idx + 1 < backoff_schedule_ms.len) backoff_idx += 1;

        io.sleep(std.Io.Duration.fromMilliseconds(@intCast(sleep_ms)), .awake) catch {
            return error.LockFailed;
        };
    }
}

/// Binds an acquired build slot lease to a spawned child process group so lease liveness
/// tracks the child group even if the parent CLI exits or crashes.
pub fn bindBuildSlotToChildPgid(
    io: std.Io,
    db: *Db,
    locks_dir: []const u8,
    slot_id: i64,
    child_pgid: i64,
    pgid_start_time_ms: i64,
) Error!void {
    if (child_pgid <= 0 or child_pgid > std.math.maxInt(std.c.pid_t)) {
        return error.InvalidInput;
    }
    var guard = try BuildSlotsLock.acquire(io, locks_dir);
    defer guard.release();

    try db.beginImmediate();
    errdefer db.rollback();

    const now_ms: i64 = std.Io.Clock.real.now(io).toMilliseconds();
    var stmt = try db.prepare(
        \\UPDATE build_slot_leases
        \\SET holder_pgid = ?, pgid_start_time_ms = ?, heartbeat_at_ms = ?
        \\WHERE slot_id = ?;
    );
    defer stmt.deinit();
    try stmt.bindInt64(1, child_pgid);
    try stmt.bindInt64(2, pgid_start_time_ms);
    try stmt.bindInt64(3, now_ms);
    try stmt.bindInt64(4, slot_id);
    try stmt.execDone();

    if (db.changes() != 1) return error.NotFound;

    try db.commit();
}

/// Releases a previously acquired build slot lease. Idempotent if already reclaimed or deleted.
pub fn releaseBuildSlot(
    io: std.Io,
    db: *Db,
    locks_dir: []const u8,
    slot_id: i64,
) Error!void {
    var guard = try BuildSlotsLock.acquire(io, locks_dir);
    defer guard.release();

    try db.beginImmediate();
    errdefer db.rollback();

    var tok_buf: [128]u8 = undefined;
    const owner_tok_opt = ledger_trace.captureLeaseOwnerToken(db, slot_id, &tok_buf);

    var del = try db.prepare("DELETE FROM build_slot_leases WHERE slot_id = ?;");
    defer del.deinit();
    try del.bindInt64(1, slot_id);
    try del.execDone();

    try db.commit();
    if (owner_tok_opt) |tok| ledger_trace.emitLeaseEvent(.ExecReleaseLease, tok, db);
}

fn readBuildSlotRow(allocator: std.mem.Allocator, stmt: *const sqlite.Stmt) Error!BuildSlotLeaseRecord {
    const lease_mode = try LeaseMode.fromDbName(stmt.columnText(10));
    const owner_token = try stmt.columnOptTextDupe(allocator, 5);
    errdefer if (owner_token) |s| allocator.free(s);

    const jobs_raw = stmt.columnInt64(6);
    const mem_raw = stmt.columnInt64(7);

    return .{
        .slot_id = stmt.columnInt64(0),
        .holder_pid = stmt.columnInt64(1),
        .pid_start_time_ms = stmt.columnInt64(2),
        .holder_pgid = stmt.columnInt64(3),
        .pgid_start_time_ms = stmt.columnInt64(4),
        .owner_token = owner_token,
        .jobs_granted = @intCast(@max(@as(i64, 1), @min(jobs_raw, std.math.maxInt(u32)))),
        .mem_budget_mb = @intCast(@max(@as(i64, 0), mem_raw)),
        .acquired_at_ms = stmt.columnInt64(8),
        .heartbeat_at_ms = stmt.columnInt64(9),
        .lease_mode = lease_mode,
    };
}

/// Explicitly revokes a build slot lease under `BuildSlotsLock -> BEGIN IMMEDIATE`.
/// Returns the deleted record if present, or `null` if no lease matched `slot_id`.
pub fn revokeBuildSlotLocked(
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *Db,
    locks_dir: []const u8,
    slot_id: i64,
) Error!?BuildSlotLeaseRecord {
    var guard = try BuildSlotsLock.acquire(io, locks_dir);
    defer guard.release();

    try db.beginImmediate();
    var tx_open = true;
    errdefer if (tx_open) db.rollback();

    var rec = blk: {
        var sel = try db.prepare(
            \\SELECT slot_id, holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms,
            \\       owner_token, jobs_granted, mem_budget_mb, acquired_at_ms,
            \\       heartbeat_at_ms, lease_mode
            \\FROM build_slot_leases
            \\WHERE slot_id = ?;
        );
        defer sel.deinit();
        try sel.bindInt64(1, slot_id);
        if (!try sel.step()) {
            db.rollback();
            tx_open = false;
            return null;
        }
        break :blk try readBuildSlotRow(allocator, &sel);
    };
    errdefer rec.deinit(allocator);

    var del = try db.prepare("DELETE FROM build_slot_leases WHERE slot_id = ?;");
    defer del.deinit();
    try del.bindInt64(1, slot_id);
    try del.execDone();

    try db.commit();
    tx_open = false;
    return rec;
}

/// Lists all currently stored `build_slot_leases` rows ordered by `slot_id ASC`.
pub fn listActiveBuildSlots(
    allocator: std.mem.Allocator,
    db: *Db,
) Error![]BuildSlotLeaseRecord {
    var stmt = try db.prepare(
        \\SELECT slot_id, holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms,
        \\       owner_token, jobs_granted, mem_budget_mb, acquired_at_ms,
        \\       heartbeat_at_ms, lease_mode
        \\FROM build_slot_leases
        \\ORDER BY slot_id ASC;
    );
    defer stmt.deinit();

    var out: std.ArrayList(BuildSlotLeaseRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }

    while (try stmt.step()) {
        var rec = try readBuildSlotRow(allocator, &stmt);
        errdefer rec.deinit(allocator);
        try out.append(allocator, rec);
    }

    return try out.toOwnedSlice(allocator);
}

/// Read-only listing compatible with pure `owner_token` schema and legacy `node_id` schema.
pub fn listActiveBuildSlotsReadOnly(
    allocator: std.mem.Allocator,
    db: *Db,
) Error![]BuildSlotLeaseRecord {
    if (!try db.hasTable("build_slot_leases")) {
        return try allocator.alloc(BuildSlotLeaseRecord, 0);
    }

    const has_pgid = try db.hasColumn("PRAGMA table_info(build_slot_leases);", "holder_pgid");
    const has_pgid_start = try db.hasColumn("PRAGMA table_info(build_slot_leases);", "pgid_start_time_ms");
    const has_owner = try db.hasColumn("PRAGMA table_info(build_slot_leases);", "owner_token");
    const has_mode = try db.hasColumn("PRAGMA table_info(build_slot_leases);", "lease_mode");

    const pgid_expr: []const u8 = if (has_pgid) "holder_pgid" else "0";
    const pgid_start_expr: []const u8 = if (has_pgid_start) "pgid_start_time_ms" else "0";
    const owner_expr: []const u8 = if (has_owner) "owner_token" else "node_id";
    const mode_expr: []const u8 = if (has_mode) "lease_mode" else "'pooled'";

    var sql_buf: [512]u8 = undefined;
    const sql = std.fmt.bufPrintZ(
        &sql_buf,
        "SELECT slot_id, holder_pid, pid_start_time_ms, {s}, {s}, " ++
            "{s}, jobs_granted, mem_budget_mb, acquired_at_ms, " ++
            "heartbeat_at_ms, {s} " ++
            "FROM build_slot_leases ORDER BY slot_id ASC;",
        .{ pgid_expr, pgid_start_expr, owner_expr, mode_expr },
    ) catch return error.PrepareFailed;

    var stmt = try db.prepare(sql);
    defer stmt.deinit();

    var out: std.ArrayList(BuildSlotLeaseRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }

    while (try stmt.step()) {
        var rec = try readBuildSlotRow(allocator, &stmt);
        errdefer rec.deinit(allocator);
        try out.append(allocator, rec);
    }

    return try out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Unit & concurrency tests (0 leaks under std.testing.allocator)
// ---------------------------------------------------------------------------

test "probeHostResources and computeGlobalMaxJobs bounds" {
    const res = probeHostResources();
    try std.testing.expect(res.total_cpus >= 1);
    try std.testing.expect(res.total_ram_mb >= 512);
    try std.testing.expect(res.avail_ram_mb > 0);
    try std.testing.expect(res.avail_ram_mb <= res.total_ram_mb);

    // CPU-1 bound dominates when RAM is plentiful.
    try std.testing.expectEqual(@as(u32, 7), computeGlobalMaxJobs(.{
        .total_cpus = 8,
        .total_ram_mb = 65_536,
        .avail_ram_mb = 49_152,
    }, 900));

    // Single CPU still yields minimum 1 job.
    try std.testing.expectEqual(@as(u32, 1), computeGlobalMaxJobs(.{
        .total_cpus = 1,
        .total_ram_mb = 65_536,
        .avail_ram_mb = 49_152,
    }, 900));

    // Available RAM 85% bound dominates: floor(3000 * 0.85) = 2550 -> 2550 / 900 = 2.
    try std.testing.expectEqual(@as(u32, 2), computeGlobalMaxJobs(.{
        .total_cpus = 16,
        .total_ram_mb = 32_768,
        .avail_ram_mb = 3_000,
    }, 900));

    // Total RAM 70% bound dominates: floor(4000 * 0.70) = 2800 -> 2800 / 1000 = 2.
    try std.testing.expectEqual(@as(u32, 2), computeGlobalMaxJobs(.{
        .total_cpus = 16,
        .total_ram_mb = 4_000,
        .avail_ram_mb = 4_000,
    }, 1000));

    // Pure Linux parser helpers work on all host platforms.
    const meminfo =
        \\MemTotal:       16384000 kB
        \\MemFree:         2048000 kB
        \\MemAvailable:    8192000 kB
    ;
    const parsed = parseProcMeminfo(meminfo);
    try std.testing.expectEqual(@as(?u64, 16_000), parsed.total_mb);
    try std.testing.expectEqual(@as(?u64, 8_000), parsed.avail_mb);
    try std.testing.expectEqual(@as(?u64, 2_000), parsed.free_mb);

    // Comm field containing spaces and nested ')' must use the LAST ')'.
    const stat_line = "4242 (my weird (cmd)) R 1 4242 4242 0 -1 4194304 1 0 0 0 0 0 0 0 20 0 1 0 123456 0 0\n";
    try std.testing.expectEqual(@as(?u64, 123456), parseProcStatStartTicks(stat_line));
    try std.testing.expectEqual(@as(?u64, 1_700_000_000), parseProcStatBtimeLine("btime 1700000000"));
    try std.testing.expect(parseProcStatBtimeLine("cpu 1 2 3") == null);
}

test "parseProcStatStateAndPgrp parses states, pgrp, and nested comm parens" {
    const running = parseProcStatStateAndPgrp("100 (worker) R 1 100 100 0 -1").?;
    try std.testing.expectEqual(@as(u8, 'R'), running.state);
    try std.testing.expectEqual(@as(i64, 100), running.pgrp);

    const sleeping = parseProcStatStateAndPgrp("200 (sleep) S 10 200 10 0 -1").?;
    try std.testing.expectEqual(@as(u8, 'S'), sleeping.state);
    try std.testing.expectEqual(@as(i64, 200), sleeping.pgrp);

    const zombie = parseProcStatStateAndPgrp("4242 (my (weird) proc) Z 1 4242 4242 0 -1").?;
    try std.testing.expectEqual(@as(u8, 'Z'), zombie.state);
    try std.testing.expectEqual(@as(i64, 4242), zombie.pgrp);

    const dead = parseProcStatStateAndPgrp("500 (exited (child)) X 1 4242 4242 0 -1").?;
    try std.testing.expectEqual(@as(u8, 'X'), dead.state);
    try std.testing.expectEqual(@as(i64, 4242), dead.pgrp);

    try std.testing.expect(parseProcStatStateAndPgrp("no-parens Z 1 2") == null);
    try std.testing.expect(parseProcStatStateAndPgrp("123 (only-state) Z") == null);
    try std.testing.expect(parseProcStatStateAndPgrp("123 (bad-pgrp) Z 1 notanint") == null);
    try std.testing.expect(parseProcStatStateAndPgrp("123 (empty)") == null);
}

test "aggregateProcScan preserves tri-state semantics" {
    try std.testing.expectEqual(@as(?bool, true), aggregateProcScan(true, false));
    try std.testing.expectEqual(@as(?bool, true), aggregateProcScan(true, true));
    try std.testing.expectEqual(@as(?bool, false), aggregateProcScan(false, false));
    try std.testing.expectEqual(@as(?bool, null), aggregateProcScan(false, true));
}

test "getProcessStartTimeMs and isLeaseHolderAlive detect PID reuse" {
    const pid = currentPid();
    const ts1 = getProcessStartTimeMs(pid) orelse return error.TestUnexpectedResult;
    const ts2 = getProcessStartTimeMs(pid) orelse return error.TestUnexpectedResult;
    try std.testing.expect(ts1 > 0);
    try std.testing.expectEqual(ts1, ts2);

    try std.testing.expect(isLeaseHolderAlive(pid, ts1));
    try std.testing.expect(isLeaseHolderAlive(pid, ts1 + 1500));
    try std.testing.expect(isLeaseHolderAlive(pid, 0));
    try std.testing.expect(!isLeaseHolderAlive(pid, ts1 + 60_000));
    try std.testing.expect(!isLeaseHolderAlive(pid, std.math.maxInt(i64)));
    try std.testing.expect(!isLeaseHolderAlive(999_999_999, 1));
    try std.testing.expect(getProcessStartTimeMs(999_999_999) == null);
}

test "reclaimDeadBuildSlots removes dead PID and mismatched start_time rows only" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var locks_buf: [128]u8 = undefined;
    const locks_path = try std.fmt.bufPrint(&locks_buf, ".zig-cache/tmp/{s}/locks", .{&tmp.sub_path});

    var db = try Db.openMemory();
    defer db.close();
    try db.initSchemaV2();

    const pid = currentPid();
    const ts = getProcessStartTimeMs(pid) orelse return error.TestUnexpectedResult;
    const rv_before = core.rv.snapshot();

    var ins = try db.prepare(
        \\INSERT INTO build_slot_leases (
        \\    holder_pid, pid_start_time_ms, owner_token, jobs_granted,
        \\    mem_budget_mb, acquired_at_ms, heartbeat_at_ms
        \\) VALUES (?, ?, ?, ?, 900, 1, 1);
    );
    defer ins.deinit();

    // Row 1: dead PID.
    try ins.bindInt64(1, 999_999_999);
    try ins.bindInt64(2, 1000);
    try ins.bindText(3, "tok-dead");
    try ins.bindInt64(4, 1);
    try ins.execDone();

    // Row 2: live PID with stale start time (PID reuse).
    try ins.reset();
    try ins.clearBindings();
    try ins.bindInt64(1, pid);
    try ins.bindInt64(2, ts + 60_000);
    try ins.bindText(3, "tok-reused");
    try ins.bindInt64(4, 2);
    try ins.execDone();

    // Row 3: live PID with matching start time (must be preserved).
    try ins.reset();
    try ins.clearBindings();
    try ins.bindInt64(1, pid);
    try ins.bindInt64(2, ts);
    try ins.bindText(3, "tok-live");
    try ins.bindInt64(4, 1);
    try ins.execDone();

    const reclaimed = try reclaimDeadBuildSlotsLocked(gpa, io, &db, locks_path);
    try std.testing.expectEqual(@as(u64, 2), reclaimed);
    try core.rv.expectHitSince(rv_before, .slot_reclaim_dead_lease);

    const remaining = try listActiveBuildSlots(gpa, &db);
    defer {
        for (remaining) |*r| r.deinit(gpa);
        gpa.free(remaining);
    }
    try std.testing.expectEqual(@as(usize, 1), remaining.len);
    try std.testing.expectEqualStrings("tok-live", remaining[0].owner_token.?);
    try std.testing.expectEqual(@as(u32, 1), remaining[0].jobs_granted);
}

test "acquireBuildSlot saturation returns SlotTimeout and releases cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var locks_buf: [128]u8 = undefined;
    const locks_path = try std.fmt.bufPrint(&locks_buf, ".zig-cache/tmp/{s}/locks", .{&tmp.sub_path});

    var db = try Db.openMemory();
    defer db.close();
    try db.initSchemaV2();

    const s1 = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-1",
        .requested_jobs = 2,
        .global_max_jobs_override = 4,
    });
    defer releaseBuildSlot(io, &db, locks_path, s1.slot_id) catch {};
    try std.testing.expectEqual(@as(u32, 2), s1.jobs_granted);
    try std.testing.expectEqual(@as(u32, 4), s1.global_max_jobs);
    try std.testing.expectEqual(@as(u64, 1800), s1.mem_budget_mb);

    const s2 = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-2",
        .requested_jobs = 2,
        .global_max_jobs_override = 4,
    });
    defer releaseBuildSlot(io, &db, locks_path, s2.slot_id) catch {};
    try std.testing.expectEqual(@as(u32, 2), s2.jobs_granted);
    try std.testing.expect(s2.slot_id != s1.slot_id);

    try std.testing.expectError(error.SlotTimeout, acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-3",
        .requested_jobs = 1,
        .timeout_ms = 80,
        .global_max_jobs_override = 4,
    }));

    // Releasing s1 opens 2 jobs; requesting 4 clamps to free=2 and max_jobs_per_ws=1 clamps to 1.
    try releaseBuildSlot(io, &db, locks_path, s1.slot_id);
    const s3 = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-3-retry",
        .requested_jobs = 4,
        .max_jobs_per_ws = 1,
        .timeout_ms = 100,
        .global_max_jobs_override = 4,
    });
    defer releaseBuildSlot(io, &db, locks_path, s3.slot_id) catch {};
    try std.testing.expectEqual(@as(u32, 1), s3.jobs_granted);
}

test "8-thread contention test honors global_max_jobs=4 and leaves 0 leases" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var db_buf: [128]u8 = undefined;
    var locks_buf: [128]u8 = undefined;
    const db_path = try std.fmt.bufPrintZ(&db_buf, ".zig-cache/tmp/{s}/slots.db", .{&tmp.sub_path});
    const locks_path = try std.fmt.bufPrint(&locks_buf, ".zig-cache/tmp/{s}/locks", .{&tmp.sub_path});

    var main_db = try Db.openFile(db_path);
    defer main_db.close();
    try main_db.initSchemaV2();

    var active_jobs = std.atomic.Value(u32).init(0);
    var max_observed = std.atomic.Value(u32).init(0);

    const WorkerCtx = struct {
        allocator: std.mem.Allocator,
        db_path: [:0]const u8,
        locks_path: []const u8,
        io: std.Io,
        active_jobs: *std.atomic.Value(u32),
        max_observed: *std.atomic.Value(u32),
        tid: usize,
        err: ?anyerror = null,

        fn run(ctx: *@This()) void {
            ctx.work() catch |e| {
                ctx.err = e;
            };
        }

        fn work(ctx: *@This()) Error!void {
            var db = try Db.openFile(ctx.db_path);
            defer db.close();

            var tok_buf: [32]u8 = undefined;
            const tok = std.fmt.bufPrint(&tok_buf, "tok-worker-{d}", .{ctx.tid}) catch return error.InvalidInput;

            const acquired = try acquireBuildSlot(ctx.allocator, ctx.io, &db, ctx.locks_path, .{
                .owner_token = tok,
                .requested_jobs = 1,
                .timeout_ms = 10_000,
                .global_max_jobs_override = 4,
            });
            defer releaseBuildSlot(ctx.io, &db, ctx.locks_path, acquired.slot_id) catch {};

            const cur = ctx.active_jobs.fetchAdd(acquired.jobs_granted, .seq_cst) + acquired.jobs_granted;
            var prev = ctx.max_observed.load(.seq_cst);
            while (cur > prev) {
                if (ctx.max_observed.cmpxchgWeak(prev, cur, .seq_cst, .seq_cst)) |actual| {
                    prev = actual;
                } else break;
            }

            ctx.io.sleep(std.Io.Duration.fromMilliseconds(30), .awake) catch {};
            _ = ctx.active_jobs.fetchSub(acquired.jobs_granted, .seq_cst);
        }
    };

    const num_threads = 8;
    var ctxs: [num_threads]WorkerCtx = undefined;
    var threads: [num_threads]std.Thread = undefined;
    for (0..num_threads) |tid| {
        ctxs[tid] = .{
            .allocator = gpa,
            .db_path = db_path,
            .locks_path = locks_path,
            .io = io,
            .active_jobs = &active_jobs,
            .max_observed = &max_observed,
            .tid = tid,
        };
        threads[tid] = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctxs[tid]});
    }
    for (&threads) |*t| t.join();

    for (&ctxs) |*ctx| {
        if (ctx.err) |e| return e;
    }

    try std.testing.expect(max_observed.load(.seq_cst) <= 4);
    try std.testing.expect(max_observed.load(.seq_cst) >= 1);

    const remaining = try listActiveBuildSlots(gpa, &main_db);
    defer {
        for (remaining) |*r| r.deinit(gpa);
        gpa.free(remaining);
    }
    try std.testing.expectEqual(@as(usize, 0), remaining.len);
}

test "unpooled lease bypasses pooled budget and counts as active node lease" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var locks_buf: [128]u8 = undefined;
    const locks_path = try std.fmt.bufPrint(&locks_buf, ".zig-cache/tmp/{s}/locks", .{&tmp.sub_path});

    var db = try Db.openMemory();
    defer db.close();
    try db.initSchemaV2();
    try db.exec(
        "INSERT INTO repos (repo_id, host_root_path, git_dir_path, ws_root_path, fs_type, cow_capability, created_at_ms, updated_at_ms) " ++
            "VALUES ('r_unpooled', '/r', '/r/.git', '/ws', 'apfs', 'clonefile', 1, 1);",
    );
    try db.exec(
        "INSERT INTO workspaces (node_id, repo_id, name, state, backend_used, work_path, index_path, base_commit_sha, cursor_commit_sha, origin_kind, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_unpooled', 'r_unpooled', 'ws-unpooled', 'ready', 'clonefile', '/ws/u/work', '/ws/u/index', '0000000000000000000000000000000000000000', '0000000000000000000000000000000000000000', 'host', 1, 1);",
    );
    const rv_before = core.rv.snapshot();

    const pooled = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-pooled-fill",
        .requested_jobs = 2,
        .global_max_jobs_override = 2,
    });
    defer releaseBuildSlot(io, &db, locks_path, pooled.slot_id) catch {};
    try std.testing.expectEqual(@as(u32, 2), pooled.jobs_granted);

    // Pooled pool is full (2/2).
    try std.testing.expectError(error.SlotTimeout, acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-pooled-blocked",
        .requested_jobs = 1,
        .timeout_ms = 40,
        .global_max_jobs_override = 2,
    }));

    // Unpooled lease bypasses pooled budget immediately and marks node as leased.
    try std.testing.expect(!try lock.hasActiveBuildLeases(&db, "n_unpooled"));
    const unpooled = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "n_unpooled",
        .repo_db = &db,
        .repo_node_id = "n_unpooled",
        .repo_locks_dir = locks_path,
        .requested_jobs = 3,
        .timeout_ms = 0,
        .global_max_jobs_override = 2,
        .lease_mode = .unpooled,
        .validate_node_ready = true,
    });
    defer releaseBuildSlot(io, &db, locks_path, unpooled.slot_id) catch {};
    try std.testing.expectEqual(@as(u32, 3), unpooled.jobs_granted);
    try std.testing.expect(try lock.hasActiveBuildLeases(&db, "n_unpooled"));

    // Unpooled lease without requested_jobs respects max_jobs_per_ws bounded by global_max.
    const unpooled_default = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-unpooled-cap",
        .max_jobs_per_ws = 1,
        .timeout_ms = 0,
        .global_max_jobs_override = 2,
        .lease_mode = .unpooled,
    });
    defer releaseBuildSlot(io, &db, locks_path, unpooled_default.slot_id) catch {};
    try std.testing.expectEqual(@as(u32, 1), unpooled_default.jobs_granted);

    // Releasing the pooled slot frees the pooled budget even while unpooled leases exist.
    try releaseBuildSlot(io, &db, locks_path, pooled.slot_id);
    const pooled2 = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-pooled-again",
        .requested_jobs = 2,
        .timeout_ms = 40,
        .global_max_jobs_override = 2,
    });
    defer releaseBuildSlot(io, &db, locks_path, pooled2.slot_id) catch {};
    try std.testing.expectEqual(@as(u32, 2), pooled2.jobs_granted);

    const active = try listActiveBuildSlots(gpa, &db);
    defer {
        for (active) |*r| r.deinit(gpa);
        gpa.free(active);
    }
    try std.testing.expectEqual(@as(usize, 3), active.len);
    try std.testing.expectEqual(LeaseMode.unpooled, active[0].lease_mode);
    try std.testing.expectEqual(LeaseMode.unpooled, active[1].lease_mode);
    try std.testing.expectEqual(LeaseMode.pooled, active[2].lease_mode);
    try core.rv.expectAllHitSince(rv_before, &.{ .slot_acquire_pooled, .slot_acquire_unpooled });
}

test "acquireBuildSlot validate_node_ready rejects deleting nodes and pending ops" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var locks_buf: [128]u8 = undefined;
    const locks_path = try std.fmt.bufPrint(&locks_buf, ".zig-cache/tmp/{s}/locks", .{&tmp.sub_path});

    var db = try Db.openMemory();
    defer db.close();
    try db.initSchemaV2();
    try db.exec(
        "INSERT INTO repos (repo_id, host_root_path, git_dir_path, ws_root_path, fs_type, cow_capability, created_at_ms, updated_at_ms) " ++
            "VALUES ('r_val', '/r', '/r/.git', '/ws', 'apfs', 'clonefile', 1, 1);",
    );
    try db.exec(
        "INSERT INTO workspaces (node_id, repo_id, name, state, backend_used, work_path, index_path, base_commit_sha, cursor_commit_sha, origin_kind, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_deleting', 'r_val', 'ws-deleting', 'deleting', 'clonefile', '/ws/p/work', '/ws/p/index', '', '', 'host', 1, 1);",
    );
    try db.exec(
        "INSERT INTO workspaces (node_id, repo_id, name, state, backend_used, work_path, index_path, base_commit_sha, cursor_commit_sha, origin_kind, created_at_ms, updated_at_ms) " ++
            "VALUES ('n_busy_dead', 'r_val', 'ws-busy', 'ready', 'clonefile', '/ws/b/work', '/ws/b/index', '0000000000000000000000000000000000000000', '0000000000000000000000000000000000000000', 'host', 1, 1);",
    );

    // Missing node and deleting node both return NodeNotReady.
    try std.testing.expectError(error.NodeNotReady, acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "n_missing",
        .repo_db = &db,
        .repo_node_id = "n_missing",
        .repo_locks_dir = locks_path,
        .requested_jobs = 1,
        .timeout_ms = 0,
        .global_max_jobs_override = 2,
        .validate_node_ready = true,
    }));
    try std.testing.expectError(error.NodeNotReady, acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "n_deleting",
        .repo_db = &db,
        .repo_node_id = "n_deleting",
        .repo_locks_dir = locks_path,
        .requested_jobs = 1,
        .timeout_ms = 0,
        .global_max_jobs_override = 2,
        .validate_node_ready = true,
    }));

    // Even a dead-PID pending op must return NodeBusy so doctor --repair reconciles it first.
    try lock.beginOp(&db, "op_dead_busy", "r_val", "n_busy_dead", .snap, .write_snap, "{}", 999_999_999, 10);
    try std.testing.expectError(error.NodeBusy, acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "n_busy_dead",
        .repo_db = &db,
        .repo_node_id = "n_busy_dead",
        .repo_locks_dir = locks_path,
        .requested_jobs = 1,
        .timeout_ms = 0,
        .global_max_jobs_override = 2,
        .validate_node_ready = true,
    }));

    // `needs_doctor` ops must continue to block acquisition until `doctor --repair` finishes them.
    try lock.finishOp(&db, "op_dead_busy", .needs_doctor, "needs doctor", 11);
    try std.testing.expectError(error.NodeBusy, acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "n_busy_dead",
        .repo_db = &db,
        .repo_node_id = "n_busy_dead",
        .repo_locks_dir = locks_path,
        .requested_jobs = 1,
        .timeout_ms = 0,
        .global_max_jobs_override = 2,
        .validate_node_ready = true,
    }));

    // Reconciling the op to `aborted` unblocks acquisition on the ready node.
    try lock.finishOp(&db, "op_dead_busy", .aborted, "reconciled", 12);
    const slot = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "n_busy_dead",
        .repo_db = &db,
        .repo_node_id = "n_busy_dead",
        .repo_locks_dir = locks_path,
        .requested_jobs = 1,
        .timeout_ms = 0,
        .global_max_jobs_override = 2,
        .validate_node_ready = true,
    });
    defer releaseBuildSlot(io, &db, locks_path, slot.slot_id) catch {};
    try std.testing.expectEqual(@as(u32, 1), slot.jobs_granted);
}

test "holder_pgid keeps lease alive across dead holder_pid and reclaims after child exits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var locks_buf: [128]u8 = undefined;
    const locks_path = try std.fmt.bufPrint(&locks_buf, ".zig-cache/tmp/{s}/locks", .{&tmp.sub_path});

    var db = try Db.openMemory();
    defer db.close();
    try db.initSchemaV2();

    try std.testing.expect(!lock.isProcessGroupAlive(0));
    try std.testing.expect(!lock.isProcessGroupAlive(-1));
    try std.testing.expect(!lock.isProcessGroupAlive(std.math.maxInt(i64)));

    var child = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    var child_reaped = false;
    defer if (!child_reaped) {
        child.kill(io);
    };

    const child_pid: i64 = @intCast(child.id orelse return error.TestUnexpectedResult);
    const child_start_ms = getProcessStartTimeMs(child_pid) orelse return error.TestUnexpectedResult;
    try std.testing.expect(lock.isProcessGroupAlive(child_pid));
    try std.testing.expect(isLeaseRecordAlive(999_999, 1000, child_pid, child_start_ms));
    try std.testing.expect(isLeaseRecordAlive(999_999, 1000, child_pid, 0));
    try std.testing.expect(!isLeaseRecordAlive(999_999, 1000, child_pid, child_start_ms + 60_000));

    // Insert a lease with a dead holder_pid (999999), then bind it to the live child PGID.
    try db.exec(
        "INSERT INTO build_slot_leases (holder_pid, pid_start_time_ms, owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms) " ++
            "VALUES (999999, 1000, NULL, 1, 900, 1, 1);",
    );
    const slot_id = db.lastInsertRowId();

    try std.testing.expectError(error.InvalidInput, bindBuildSlotToChildPgid(io, &db, locks_path, slot_id, 0, child_start_ms));
    try std.testing.expectError(error.NotFound, bindBuildSlotToChildPgid(io, &db, locks_path, slot_id + 99, child_pid, child_start_ms));
    try bindBuildSlotToChildPgid(io, &db, locks_path, slot_id, child_pid, child_start_ms);

    try std.testing.expectEqual(@as(u64, 0), try reclaimDeadBuildSlotsLocked(gpa, io, &db, locks_path));
    const mid = try listActiveBuildSlots(gpa, &db);
    defer {
        for (mid) |*r| r.deinit(gpa);
        gpa.free(mid);
    }
    try std.testing.expectEqual(@as(usize, 1), mid.len);
    try std.testing.expectEqual(child_pid, mid[0].holder_pgid);
    try std.testing.expectEqual(child_start_ms, mid[0].pgid_start_time_ms);
    try std.testing.expectEqual(LeaseMode.pooled, mid[0].lease_mode);

    // Once the child process group exits and is reaped, reclaim cleans up the lease.
    child.kill(io);
    child_reaped = true;
    try std.testing.expect(!lock.isProcessGroupAlive(child_pid));
    try std.testing.expectEqual(@as(u64, 1), try reclaimDeadBuildSlotsLocked(gpa, io, &db, locks_path));

    const after = try listActiveBuildSlots(gpa, &db);
    defer {
        for (after) |*r| r.deinit(gpa);
        gpa.free(after);
    }
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "isLeaseRecordAlive stays alive when wrapper PID is alive even after child PGID exits" {
    const io = std.testing.io;
    const my_pid: i64 = @intCast(std.c.getpid());
    const my_start_ms = getProcessStartTimeMs(my_pid) orelse 0;

    var child = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "0.1" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const child_pid: i64 = @intCast(child.id orelse return error.TestUnexpectedResult);
    const child_start_ms = getProcessStartTimeMs(child_pid) orelse 0;
    _ = try child.wait(io);
    try std.testing.expect(!lock.isProcessGroupAlive(child_pid));

    // Live wrapper PID keeps the lease alive during post-child promotion/cleanup.
    try std.testing.expect(isLeaseRecordAlive(my_pid, my_start_ms, child_pid, child_start_ms));
    // Dead wrapper PID + dead child PGID allows reclamation.
    try std.testing.expect(!isLeaseRecordAlive(999_999, 1000, child_pid, child_start_ms));
}

test "defaultPooledJobsCap prevents single default exec from monopolizing global pool" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var locks_buf: [128]u8 = undefined;
    const locks_path = try std.fmt.bufPrint(&locks_buf, ".zig-cache/tmp/{s}/locks", .{&tmp.sub_path});

    var db = try Db.openMemory();
    defer db.close();
    try db.initSchemaV2();

    // global_max=9, max_jobs_per_ws=0, omitted requested_jobs -> 4, 4, 1, then SlotTimeout.
    try std.testing.expectEqual(@as(u32, 4), defaultPooledJobsCap(9, 0));
    try std.testing.expectEqual(@as(u32, 6), defaultPooledJobsCap(9, 6));
    try std.testing.expectEqual(@as(u32, 1), defaultPooledJobsCap(1, 0));

    const a1 = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-def-1",
        .global_max_jobs_override = 9,
    });
    defer releaseBuildSlot(io, &db, locks_path, a1.slot_id) catch {};
    try std.testing.expectEqual(@as(u32, 4), a1.jobs_granted);

    const a2 = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-def-2",
        .global_max_jobs_override = 9,
    });
    defer releaseBuildSlot(io, &db, locks_path, a2.slot_id) catch {};
    try std.testing.expectEqual(@as(u32, 4), a2.jobs_granted);

    const a3 = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-def-3",
        .global_max_jobs_override = 9,
    });
    defer releaseBuildSlot(io, &db, locks_path, a3.slot_id) catch {};
    try std.testing.expectEqual(@as(u32, 1), a3.jobs_granted);

    try std.testing.expectError(error.SlotTimeout, acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-def-4",
        .timeout_ms = 30,
        .global_max_jobs_override = 9,
    }));

    try releaseBuildSlot(io, &db, locks_path, a3.slot_id);
    try releaseBuildSlot(io, &db, locks_path, a2.slot_id);
    try releaseBuildSlot(io, &db, locks_path, a1.slot_id);

    // Explicit requested_jobs=9 still claims full global_max when max_jobs_per_ws=0.
    const explicit = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-explicit-9",
        .requested_jobs = 9,
        .global_max_jobs_override = 9,
    });
    try std.testing.expectEqual(@as(u32, 9), explicit.jobs_granted);
    try releaseBuildSlot(io, &db, locks_path, explicit.slot_id);

    // Explicit max_jobs_per_ws=6 overrides the global_max/2 default.
    const capped = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-cap-6",
        .max_jobs_per_ws = 6,
        .global_max_jobs_override = 9,
    });
    try std.testing.expectEqual(@as(u32, 6), capped.jobs_granted);
    try releaseBuildSlot(io, &db, locks_path, capped.slot_id);

    // Degenerate global_max=1 still grants 1.
    const single = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-single-1",
        .global_max_jobs_override = 1,
    });
    try std.testing.expectEqual(@as(u32, 1), single.jobs_granted);
    try releaseBuildSlot(io, &db, locks_path, single.slot_id);
}
