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
pub const Error = sqlite.Error || error{ SlotTimeout, LockTimeout, LockExceedsCapacity, NodeNotReady, NodeBusy };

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
const default_mem_per_job_mb: u32 = 900;

pub const HostResources = struct {
    total_cpus: u32,
    total_ram_mb: u64,
    avail_ram_mb: u64,
};

pub const EnvelopeSource = enum {
    cgroup_v2,
    host_os,
};

pub const HostEnvelope = struct {
    source: EnvelopeSource,
    effective_cpus: u32,
    max_ram_mb: u64,
    avail_ram_mb: u64,
    low_mem_throttled: bool,
    cpu_pressure_avg10: ?f32 = null,
    mem_pressure_avg10: ?f32 = null,
    oom_kill_count: ?u64 = null,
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
    domain_id: []u8,

    pub fn deinit(self: *BuildSlotLeaseRecord, allocator: std.mem.Allocator) void {
        if (self.owner_token) |s| allocator.free(s);
        allocator.free(self.domain_id);
    }
};

pub const LockSpec = struct {
    name: []const u8,
    count: u32 = 1,
    capacity: u32 = 1,
};

pub const ResourceLockRecord = struct {
    lock_id: i64,
    resource_name: []u8,
    count_granted: u32,
    capacity_hint: u32,
    owner_token: ?[]u8,
    holder_pid: i64,
    pid_start_time_ms: i64,
    holder_pgid: i64,
    pgid_start_time_ms: i64,
    acquired_at_ms: i64,
    heartbeat_at_ms: i64,
    domain_id: []u8,

    pub fn deinit(self: *ResourceLockRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.resource_name);
        if (self.owner_token) |s| allocator.free(s);
        allocator.free(self.domain_id);
    }
};

pub const AcquiredResources = struct {
    slot: ?AcquiredSlot = null,
    lock_ids: []i64 = &.{},
    reclaimed_zombie_locks: u64 = 0,

    pub fn deinit(self: *AcquiredResources, allocator: std.mem.Allocator) void {
        if (self.lock_ids.len > 0) allocator.free(self.lock_ids);
        self.lock_ids = &.{};
    }
};

pub const SlotRequest = struct {
    /// Opaque token recorded in pure host `resources.db` (`build_slot_leases.owner_token`).
    owner_token: ?[]const u8 = null,
    /// Optional project-plane DB + node_id for pre-lease readiness check (never stored in `resources.db`).
    repo_db: ?*Db = null,
    repo_node_id: ?[]const u8 = null,
    repo_locks_dir: ?[]const u8 = null,
    /// Optional peer ledger DB consulted read-only before opening primary tx so split-brain pooled leases/locks never oversubscribe.
    peer_db: ?*Db = null,
    acquire_slot: bool = true,
    locks: []const LockSpec = &.{},
    lock_timeout_ms: u64 = 300_000,
    requested_jobs: ?u32 = null,
    mem_per_job_mb: u32 = 900,
    max_jobs_per_ws: u32 = 0,
    timeout_ms: u64 = 300_000,
    /// Deterministic override used by tests and explicit pool caps.
    global_max_jobs_override: ?u32 = null,
    lease_mode: LeaseMode = .pooled,
    validate_node_ready: bool = false,
};

pub const PlannedJobs = struct {
    /// Guaranteed base share recorded in `build_slot_leases.jobs_granted`.
    reserved: u32,
    /// Work-conserving parallelism exported to child build tools & `steps.jobs_granted`.
    effective: u32,
};

pub const AcquiredSlot = struct {
    slot_id: i64,
    jobs_granted: u32,
    effective_jobs: u32,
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
    fn probeKernelDomainId(out: *[96]u8) []const u8 {
        var boot_buf: [128]u8 = undefined;
        const boot_raw = liveness.linux.readAllFixed("/proc/sys/kernel/random/boot_id", &boot_buf) orelse "";
        const boot_trim = std.mem.trim(u8, boot_raw, " \t\r\n");
        const boot_id = if (boot_trim.len > 0) boot_trim[0..@min(boot_trim.len, 64)] else "linux";
        var sx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, "/proc/self/ns/pid", 0, .{ .INO = true }, &sx);
        const ns_ino: u64 = if (std.os.linux.errno(rc) == .SUCCESS) sx.ino else 0;
        return std.fmt.bufPrint(out, "{s}:{d}", .{ boot_id, ns_ino }) catch "linux:0";
    }

    fn readLeafBytes(dir_path: []const u8, file_name: []const u8, buf: []u8) ?[]const u8 {
        var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const pz = std.fmt.bufPrintZ(&pbuf, "{s}/{s}", .{ dir_path, file_name }) catch return null;
        return liveness.linux.readAllFixed(pz.ptr, buf);
    }

    fn levelAvailBytes(cur_dir: []const u8, limit_bytes: u64, fbuf: []u8) ?u64 {
        const cur_raw = readLeafBytes(cur_dir, "memory.current", fbuf) orelse return null;
        const m_cur = parseCgroupMemoryMax(cur_raw) orelse return null;
        const inact = if (readLeafBytes(cur_dir, "memory.stat", fbuf)) |st_raw| (parseCgroupInactiveFileBytes(st_raw) orelse 0) else 0;
        return limit_bytes -| (m_cur -| inact);
    }

    fn probeContainerOomKills() ?u64 {
        var cg_buf: [1024]u8 = undefined;
        const rel = parseCgroupSelfRelPath(liveness.linux.readAllFixed("/proc/self/cgroup", &cg_buf) orelse return null) orelse return null;
        var leaf_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const leaf = if (rel.len == 0) "/sys/fs/cgroup" else (std.fmt.bufPrint(&leaf_buf, "/sys/fs/cgroup/{s}", .{rel}) catch return null);
        var ev_buf: [2048]u8 = undefined;
        return parseCgroupOomKills(readLeafBytes(leaf, "memory.events", &ev_buf) orelse return null);
    }

    fn probeHostEnvelope() HostEnvelope {
        const cpu_raw = std.Thread.getCpuCount() catch 1;
        var effective_cpus: u32 = @max(@as(u32, 1), @as(u32, @intCast(@min(cpu_raw, std.math.maxInt(u32)))));
        var host_total_mb: u64 = 1024;
        var host_avail_mb: u64 = 512;
        var mem_buf: [8192]u8 = undefined;
        if (liveness.linux.readAllFixed("/proc/meminfo", &mem_buf)) |content| {
            const parsed = parseProcMeminfo(content);
            host_total_mb = if (parsed.total_mb) |t| @max(@as(u64, 1), t) else 1024;
            host_avail_mb = @min(parsed.avail_mb orelse parsed.free_mb orelse (host_total_mb / 2), host_total_mb);
        }
        var saw_cg_v2 = false;
        var tightest_mem_max_bytes: ?u64 = null;
        var tightest_cg_avail_bytes: ?u64 = null;
        var cpu_psi: ?f32 = null;
        var mem_psi: ?f32 = null;
        var oom_kills: ?u64 = null;

        var cg_buf: [1024]u8 = undefined;
        if (liveness.linux.readAllFixed("/proc/self/cgroup", &cg_buf)) |cg_raw| if (parseCgroupSelfRelPath(cg_raw)) |rel| {
            var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_prefix = "/sys/fs/cgroup";
            @memcpy(dir_buf[0..root_prefix.len], root_prefix);
            var dir_len: usize = root_prefix.len;
            var seg_it = std.mem.tokenizeScalar(u8, rel, '/');
            var fbuf: [4096]u8 = undefined;
            while (true) {
                const cur_dir = dir_buf[0..dir_len];
                if (readLeafBytes(cur_dir, "cgroup.controllers", &fbuf) != null) saw_cg_v2 = true;
                if (readLeafBytes(cur_dir, "cpu.max", &fbuf)) |c_raw| {
                    saw_cg_v2 = true;
                    if (parseCgroupCpuMax(c_raw)) |c_cap| effective_cpus = @min(effective_cpus, c_cap);
                }
                if (readLeafBytes(cur_dir, "memory.max", &fbuf)) |m_raw| {
                    saw_cg_v2 = true;
                    if (parseCgroupMemoryMax(m_raw)) |m_max| {
                        tightest_mem_max_bytes = if (tightest_mem_max_bytes) |p| @min(p, m_max) else m_max;
                        if (levelAvailBytes(cur_dir, m_max, &fbuf)) |la| {
                            tightest_cg_avail_bytes = if (tightest_cg_avail_bytes) |p| @min(p, la) else la;
                        }
                    }
                }
                const seg = seg_it.next() orelse {
                    if (tightest_mem_max_bytes) |tmax| if (levelAvailBytes(cur_dir, tmax, &fbuf)) |la| {
                        tightest_cg_avail_bytes = if (tightest_cg_avail_bytes) |p| @min(p, la) else la;
                    };
                    if (readLeafBytes(cur_dir, "memory.events", &fbuf)) |ev| oom_kills = parseCgroupOomKills(ev);
                    if (readLeafBytes(cur_dir, "cpu.pressure", &fbuf)) |cp| cpu_psi = parsePsiSomeAvg10(cp);
                    if (readLeafBytes(cur_dir, "memory.pressure", &fbuf)) |mp| mem_psi = parsePsiSomeAvg10(mp);
                    break;
                };
                if (dir_len + 1 + seg.len >= dir_buf.len) break;
                dir_buf[dir_len] = '/';
                @memcpy(dir_buf[dir_len + 1 .. dir_len + 1 + seg.len], seg);
                dir_len += 1 + seg.len;
            }
        };

        const max_ram_mb: u64 = if (tightest_mem_max_bytes) |b| @min(host_total_mb, @max(@as(u64, 1), b / mib_bytes)) else host_total_mb;
        var avail_ram_mb: u64 = @min(host_avail_mb, max_ram_mb);
        if (tightest_cg_avail_bytes) |ab| avail_ram_mb = @min(avail_ram_mb, ab / mib_bytes);
        return .{
            .source = if (saw_cg_v2) .cgroup_v2 else .host_os,
            .effective_cpus = effective_cpus,
            .max_ram_mb = max_ram_mb,
            .avail_ram_mb = avail_ram_mb,
            .low_mem_throttled = isLowMemThrottled(max_ram_mb, avail_ram_mb, default_mem_per_job_mb),
            .cpu_pressure_avg10 = cpu_psi,
            .mem_pressure_avg10 = mem_psi,
            .oom_kill_count = oom_kills,
        };
    }
} else struct {};

var kernel_domain_buf: [96]u8 = undefined;
var kernel_domain_len: usize = 0;
var kernel_domain_state: std.atomic.Value(u8) = .init(0);

pub fn currentKernelDomainId() []const u8 {
    while (true) {
        const st = kernel_domain_state.load(.acquire);
        if (st == 2) return kernel_domain_buf[0..kernel_domain_len];
        if (st == 0 and kernel_domain_state.cmpxchgWeak(0, 1, .acq_rel, .acquire) == null) {
            const probed: []const u8 = switch (builtin.os.tag) {
                .linux => linux.probeKernelDomainId(&kernel_domain_buf),
                .macos => blk: {
                    var raw: [96]u8 = undefined;
                    var len: usize = raw.len;
                    if (macos.sysctlbyname("kern.bootsessionuuid", &raw, &len, null, 0) == 0 and len > 0) {
                        const slice = raw[0..@min(len, raw.len)];
                        const nul_cut = if (std.mem.indexOfScalar(u8, slice, 0)) |z| slice[0..z] else slice;
                        const trimmed = std.mem.trim(u8, nul_cut, " \t\r\n");
                        if (trimmed.len > 0 and trimmed.len <= kernel_domain_buf.len) {
                            @memcpy(kernel_domain_buf[0..trimmed.len], trimmed);
                            break :blk kernel_domain_buf[0..trimmed.len];
                        }
                    }
                    break :blk "darwin-local";
                },
                else => "local-domain",
            };
            if (probed.ptr != &kernel_domain_buf) @memcpy(kernel_domain_buf[0..probed.len], probed);
            kernel_domain_len = probed.len;
            kernel_domain_state.store(2, .release);
            return kernel_domain_buf[0..kernel_domain_len];
        }
        std.atomic.spinLoopHint();
    }
}

pub fn parseCgroupSelfRelPath(content: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (!std.mem.startsWith(u8, line, "0::")) continue;
        const after = line[3..];
        if (after.len == 0 or after[0] != '/') return null;
        const rel = std.mem.trim(u8, after, "/");
        var it = std.mem.tokenizeScalar(u8, rel, '/');
        while (it.next()) |seg| {
            if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return null;
        }
        return rel;
    }
    return null;
}

pub fn parseCgroupCpuMax(content: []const u8) ?u32 {
    var it = std.mem.tokenizeAny(u8, content, " \t\r\n");
    const quota_tok = it.next() orelse return null;
    if (std.mem.eql(u8, quota_tok, "max")) return null;
    const period_tok = it.next() orelse return null;
    const quota = std.fmt.parseInt(u64, quota_tok, 10) catch return null;
    const period = std.fmt.parseInt(u64, period_tok, 10) catch return null;
    if (quota == 0 or period == 0) return null;
    const ceil_cpus = (quota +| (period - 1)) / period;
    return @intCast(@max(@as(u64, 1), @min(ceil_cpus, std.math.maxInt(u32))));
}

pub fn parseCgroupMemoryMax(content: []const u8) ?u64 {
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "max")) return null;
    const bytes = std.fmt.parseInt(u64, trimmed, 10) catch return null;
    if (bytes >= (@as(u64, 1) << 56)) return null;
    return bytes;
}

fn parseCgroupKvU64(content: []const u8, want_key: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeAny(u8, line, " \t\r");
        const k = it.next() orelse continue;
        if (!std.mem.eql(u8, k, want_key)) continue;
        const v = it.next() orelse return null;
        return std.fmt.parseInt(u64, v, 10) catch null;
    }
    return null;
}

pub fn parseCgroupInactiveFileBytes(content: []const u8) ?u64 {
    return parseCgroupKvU64(content, "inactive_file");
}

pub fn parseCgroupOomKills(content: []const u8) ?u64 {
    return parseCgroupKvU64(content, "oom_kill");
}

pub fn parsePsiSomeAvg10(content: []const u8) ?f32 {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeAny(u8, line, " \t\r");
        const kind = it.next() orelse continue;
        if (!std.mem.eql(u8, kind, "some")) continue;
        while (it.next()) |tok| {
            if (std.mem.startsWith(u8, tok, "avg10=")) {
                const v = std.fmt.parseFloat(f32, tok["avg10=".len..]) catch return null;
                return if (std.math.isFinite(v) and v >= 0) v else null;
            }
        }
    }
    return null;
}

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

pub fn probeContainerOomKills() ?u64 {
    return if (builtin.os.tag == .linux) linux.probeContainerOomKills() else null;
}

pub fn probeHostEnvelope() HostEnvelope {
    return switch (builtin.os.tag) {
        .linux => linux.probeHostEnvelope(),
        .macos => blk: {
            const res = macos.probeHostResources();
            break :blk .{
                .source = .host_os,
                .effective_cpus = res.total_cpus,
                .max_ram_mb = res.total_ram_mb,
                .avail_ram_mb = res.avail_ram_mb,
                .low_mem_throttled = isLowMemThrottled(res.total_ram_mb, res.avail_ram_mb, default_mem_per_job_mb),
            };
        },
        else => blk: {
            const raw = std.Thread.getCpuCount() catch 1;
            const cpus: u32 = @max(@as(u32, 1), @as(u32, @intCast(@min(raw, std.math.maxInt(u32)))));
            break :blk .{
                .source = .host_os,
                .effective_cpus = cpus,
                .max_ram_mb = 4096,
                .avail_ram_mb = 2048,
                .low_mem_throttled = false,
            };
        },
    };
}

pub fn probeHostResources() HostResources {
    const env = probeHostEnvelope();
    return .{
        .total_cpus = env.effective_cpus,
        .total_ram_mb = env.max_ram_mb,
        .avail_ram_mb = env.avail_ram_mb,
    };
}

pub fn isLowMemThrottled(total_ram_mb: u64, avail_ram_mb: u64, mem_per_job_mb: u32) bool {
    const min_job_mb: u64 = @max(@as(u32, 1), mem_per_job_mb);
    return avail_ram_mb < @max(min_job_mb, (total_ram_mb *| 15) / 100);
}

/// Global static concurrency ceiling (eliminates live `avail_ram_mb` double-deduction).
pub fn computeGlobalMaxJobs(res: HostResources, mem_per_job_mb: u32) u32 {
    const cpu_budget: u32 = @max(@as(u32, 1), res.total_cpus -| 1);
    const mem_cap: u64 = (res.total_ram_mb *| 70) / 100;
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

/// Computes `{ reserved, effective }` jobs for pooled/unpooled launches (`exec`, `exec --dry-run`, `sys warm`).
/// Idle burst (`effective > reserved`) is opportunistic CPU overcommit, NOT a hard sum-of-effective-jobs cap:
/// when the domain pool is idle (`used_pooled == 0`), `!low_mem_throttled`, and no explicit `--jobs` or
/// `build.max_jobs_per_ws` cap is set, the sole builder reserves `defaultPooledJobsCap` in `build_slot_leases`
/// (so arriving peers never starve, transiently permitting up to `global_max + peer_reserve` effective threads)
/// while subtracting `peer_reserve` from BOTH static `70%` RAM and live `avail_ram_mb` so memory-tight hosts do not burst.
pub fn computePlannedJobs(
    lease_mode: LeaseMode,
    global_max: u32,
    used_pooled: u32,
    free: u32,
    requested_jobs: ?u32,
    max_jobs_per_ws: u32,
    mem_per_job_mb: u32,
    host_res_opt: ?HostResources,
    low_mem_throttled: bool,
) PlannedJobs {
    const reserved = computeGrantedJobs(lease_mode, global_max, free, requested_jobs, max_jobs_per_ws);
    if (lease_mode != .pooled or used_pooled != 0 or low_mem_throttled or
        requested_jobs != null or max_jobs_per_ws > 0 or free <= reserved)
    {
        return .{ .reserved = reserved, .effective = reserved };
    }
    const effective: u32 = if (host_res_opt) |res| blk: {
        const denom: u64 = @max(@as(u64, 1), @as(u64, mem_per_job_mb));
        const static_mem_cap: u64 = (res.total_ram_mb *| 70) / 100;
        const static_mem_jobs: u32 = @intCast(@min(@max(@as(u64, 1), static_mem_cap / denom), std.math.maxInt(u32)));
        const peer_reserve: u32 = global_max -| reserved;
        const static_burst_cap: u32 = static_mem_jobs -| peer_reserve;
        const live_avail_jobs: u32 = @intCast(@min(res.avail_ram_mb / denom, std.math.maxInt(u32)));
        const live_burst_cap: u32 = live_avail_jobs -| peer_reserve;
        const ram_safe_cap: u32 = @min(static_burst_cap, live_burst_cap);
        break :blk @max(reserved, @min(free, ram_safe_cap));
    } else free;
    return .{ .reserved = reserved, .effective = effective };
}

// ---------------------------------------------------------------------------
// Slot lease CRUD & serialized acquisition
// ---------------------------------------------------------------------------

fn reclaimDeadDomainRows(allocator: std.mem.Allocator, db: *Db, select_sql: [:0]const u8, delete_sql: [:0]const u8) Error!u64 {
    const cur_dom = currentKernelDomainId();
    var dead_ids: std.ArrayList(i64) = .empty;
    defer dead_ids.deinit(allocator);
    {
        var stmt = try db.prepare(select_sql);
        defer stmt.deinit();
        while (try stmt.step()) {
            const row_dom = stmt.columnText(5);
            if (row_dom.len > 0 and !std.mem.eql(u8, row_dom, cur_dom)) {
                core.rv.hit(.slot_foreign_domain_isolated);
                continue;
            }
            if (!isLeaseRecordAlive(stmt.columnInt64(1), stmt.columnInt64(2), stmt.columnInt64(3), stmt.columnInt64(4))) {
                try dead_ids.append(allocator, stmt.columnInt64(0));
            }
        }
    }
    if (dead_ids.items.len == 0) return 0;
    var del = try db.prepare(delete_sql);
    defer del.deinit();
    var reclaimed: u64 = 0;
    for (dead_ids.items) |row_id| {
        try del.reset();
        try del.clearBindings();
        try del.bindInt64(1, row_id);
        try del.execDone();
        const changed = db.changes();
        if (changed > 0) reclaimed += @intCast(changed);
    }
    return reclaimed;
}

/// Deletes all `build_slot_leases` rows in the current kernel domain whose holder PID/PGID is dead or recycled.
pub fn reclaimDeadBuildSlots(allocator: std.mem.Allocator, db: *Db) Error!u64 {
    const reclaimed = try reclaimDeadDomainRows(
        allocator,
        db,
        "SELECT slot_id, holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms, domain_id FROM build_slot_leases;",
        "DELETE FROM build_slot_leases WHERE slot_id = ?;",
    );
    if (reclaimed > 0) core.rv.hit(.slot_reclaim_dead_lease);
    return reclaimed;
}

/// Serialized zombie slot cleanup intended for `metafs doctor --repair`.
pub fn reclaimDeadBuildSlotsLocked(allocator: std.mem.Allocator, io: std.Io, db: *Db, locks_dir: []const u8) Error!u64 {
    var guard = try BuildSlotsLock.acquire(io, locks_dir);
    defer guard.release();
    try db.beginImmediate();
    errdefer db.rollback();
    const reclaimed = try reclaimDeadBuildSlots(allocator, db);
    try db.commit();
    return reclaimed;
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
        \\    jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode, domain_id
        \\) VALUES (?, ?, ?, 0, 0, ?, ?, ?, ?, ?, ?);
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
    try ins.bindText(9, currentKernelDomainId());
    try ins.execDone();

    return db.lastInsertRowId();
}

pub fn acquireBuildSlot(
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *Db,
    locks_dir: []const u8,
    req: SlotRequest,
) Error!AcquiredSlot {
    var single_req = req;
    single_req.acquire_slot = true;
    single_req.locks = &.{};
    var res = try acquireBuildSlotAndLocks(allocator, io, db, locks_dir, single_req);
    defer res.deinit(allocator);
    return res.slot.?;
}

fn lockSpecLessThan(_: void, a_item: LockSpec, b_item: LockSpec) bool {
    return std.mem.order(u8, a_item.name, b_item.name) == .lt;
}

fn insertResourceLockRow(
    db: *Db,
    spec: LockSpec,
    owner_token: ?[]const u8,
    holder_pid: i64,
    pid_start_ms: i64,
    now_ms: i64,
) Error!i64 {
    var ins = try db.prepare(
        \\INSERT INTO resource_locks (
        \\    resource_name, count_granted, capacity_hint, owner_token,
        \\    holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms,
        \\    acquired_at_ms, heartbeat_at_ms, domain_id
        \\) VALUES (?, ?, ?, ?, ?, ?, 0, 0, ?, ?, ?);
    );
    defer ins.deinit();
    try ins.bindText(1, spec.name);
    try ins.bindInt64(2, @intCast(spec.count));
    try ins.bindInt64(3, @intCast(spec.capacity));
    try ins.bindOptText(4, owner_token);
    try ins.bindInt64(5, holder_pid);
    try ins.bindInt64(6, pid_start_ms);
    try ins.bindInt64(7, now_ms);
    try ins.bindInt64(8, now_ms);
    try ins.bindText(9, currentKernelDomainId());
    try ins.execDone();
    return db.lastInsertRowId();
}

/// Deletes all `resource_locks` rows in the current kernel domain whose holder PID/PGID is dead or recycled.
pub fn reclaimDeadResourceLocks(allocator: std.mem.Allocator, db: *Db) Error!u64 {
    if (!try db.hasTable("resource_locks")) return 0;
    const reclaimed = try reclaimDeadDomainRows(
        allocator,
        db,
        "SELECT lock_id, holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms, domain_id FROM resource_locks;",
        "DELETE FROM resource_locks WHERE lock_id = ?;",
    );
    if (reclaimed > 0) core.rv.hit(.resource_lock_contended_or_reclaimed);
    return reclaimed;
}

pub fn reclaimDeadResourceLocksLocked(
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *Db,
    locks_dir: []const u8,
) Error!u64 {
    var guard = try BuildSlotsLock.acquire(io, locks_dir);
    defer guard.release();
    try db.beginImmediate();
    errdefer db.rollback();
    const reclaimed = try reclaimDeadResourceLocks(allocator, db);
    try db.commit();
    return reclaimed;
}

/// Atomically acquires optional build slot lease AND all requested dynamic resource locks
/// in one `BuildSlotsLock -> BEGIN IMMEDIATE` transaction (locks sorted alphabetically;
/// all-or-nothing prevents AB-BA deadlocks and partial acquisition).
pub fn acquireBuildSlotAndLocks(
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *Db,
    locks_dir: []const u8,
    req: SlotRequest,
) Error!AcquiredResources {
    const domain_id = currentKernelDomainId();
    try core.rv.require(domain_id.len > 0, "lease_requires_domain_id");
    if (req.owner_token) |tok| {
        try core.rv.require(
            std.mem.indexOfScalar(u8, tok, '/') == null and
                std.mem.indexOfScalar(u8, tok, '\\') == null,
            "slot_lease_opaque_owner_token",
        );
    }

    // Canonical alphabetical lock order + eager validation (zero DB traffic on bad requests).
    const sorted_locks = try allocator.alloc(LockSpec, req.locks.len);
    defer allocator.free(sorted_locks);
    if (req.locks.len > 0) {
        @memcpy(sorted_locks, req.locks);
        std.mem.sort(LockSpec, sorted_locks, {}, lockSpecLessThan);
        for (sorted_locks, 0..) |spec, i| {
            if (!core.validateLockName(spec.name) or spec.count == 0 or spec.capacity == 0) {
                return error.InvalidInput;
            }
            if (spec.count > spec.capacity) return error.LockExceedsCapacity;
            if (i > 0 and std.mem.eql(u8, sorted_locks[i - 1].name, spec.name)) {
                return error.InvalidInput;
            }
        }
    }

    if (!req.acquire_slot and sorted_locks.len == 0) {
        return .{};
    }

    const start_mono_ms: i64 = std.Io.Clock.awake.now(io).toMilliseconds();
    const my_pid = currentPid();
    const my_start_opt = getProcessStartTimeMs(my_pid);
    var total_reclaimed_slots: u64 = 0;
    var total_reclaimed_locks: u64 = 0;
    var backoff_idx: usize = 0;

    while (true) {
        const env_opt: ?HostEnvelope = if (req.global_max_jobs_override == null) probeHostEnvelope() else null;
        const host_res_opt: ?HostResources = if (env_opt) |env| .{
            .total_cpus = env.effective_cpus,
            .total_ram_mb = env.max_ram_mb,
            .avail_ram_mb = env.avail_ram_mb,
        } else null;
        const global_max: u32 = if (req.global_max_jobs_override) |ov|
            @max(@as(u32, 1), ov)
        else
            computeGlobalMaxJobs(host_res_opt.?, req.mem_per_job_mb);
        const low_mem_throttled = if (env_opt) |env|
            (env.low_mem_throttled or isLowMemThrottled(env.max_ram_mb, env.avail_ram_mb, req.mem_per_job_mb))
        else
            false;
        var slot_blocked = false;
        var lock_blocked = false;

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

            const PeerPooled = struct { pid: i64, start_ms: i64, jobs: i64 };
            var peer_slots: std.ArrayList(PeerPooled) = .empty;
            defer peer_slots.deinit(allocator);
            const PeerLock = struct { name: []u8, pid: i64, start_ms: i64, count: i64 };
            var peer_locks: std.ArrayList(PeerLock) = .empty;
            defer {
                for (peer_locks.items) |pl| allocator.free(pl.name);
                peer_locks.deinit(allocator);
            }

            if (req.peer_db) |pdb| {
                if (pdb != db) {
                    if (req.acquire_slot and req.lease_mode == .pooled) {
                        if (listActiveBuildSlotsReadOnly(allocator, pdb) catch null) |prows| {
                            defer {
                                for (prows) |*pr| pr.deinit(allocator);
                                allocator.free(prows);
                            }
                            for (prows) |pr| {
                                if (pr.lease_mode == .pooled and
                                    isLeaseRecordAlive(pr.holder_pid, pr.pid_start_time_ms, pr.holder_pgid, pr.pgid_start_time_ms))
                                {
                                    peer_slots.append(allocator, .{
                                        .pid = pr.holder_pid,
                                        .start_ms = pr.pid_start_time_ms,
                                        .jobs = @intCast(pr.jobs_granted),
                                    }) catch {};
                                }
                            }
                        }
                    }
                    if (sorted_locks.len > 0) {
                        if (listActiveResourceLocksReadOnly(allocator, pdb) catch null) |plrows| {
                            defer {
                                for (plrows) |*lr| lr.deinit(allocator);
                                allocator.free(plrows);
                            }
                            for (plrows) |lr| {
                                if (isLeaseRecordAlive(lr.holder_pid, lr.pid_start_time_ms, lr.holder_pgid, lr.pgid_start_time_ms)) {
                                    const nm = allocator.dupe(u8, lr.resource_name) catch continue;
                                    peer_locks.append(allocator, .{
                                        .name = nm,
                                        .pid = lr.holder_pid,
                                        .start_ms = lr.pid_start_time_ms,
                                        .count = @intCast(lr.count_granted),
                                    }) catch allocator.free(nm);
                                }
                            }
                        }
                    }
                }
            }

            try db.beginImmediate();
            var tx_open = true;
            errdefer if (tx_open) db.rollback();

            const reclaimed_slots_iter = if (req.acquire_slot) try reclaimDeadBuildSlots(allocator, db) else 0;
            const reclaimed_locks_iter = try reclaimDeadResourceLocks(allocator, db);
            total_reclaimed_slots += reclaimed_slots_iter;
            total_reclaimed_locks += reclaimed_locks_iter;

            var slot_fits = true;
            var free_jobs: u32 = global_max;
            var used_pooled_val: u32 = 0;
            if (req.acquire_slot and req.lease_mode == .pooled) {
                const PrimaryKey = struct { pid: i64, start_ms: i64 };
                var primary_keys: std.ArrayList(PrimaryKey) = .empty;
                defer primary_keys.deinit(allocator);
                var used: i64 = 0;
                {
                    var p_stmt = try db.prepare(
                        "SELECT holder_pid, pid_start_time_ms, jobs_granted FROM build_slot_leases WHERE lease_mode = 'pooled' AND (domain_id = '' OR domain_id = ?);",
                    );
                    defer p_stmt.deinit();
                    try p_stmt.bindText(1, currentKernelDomainId());
                    while (try p_stmt.step()) {
                        const pid_v = p_stmt.columnInt64(0);
                        const start_v = p_stmt.columnInt64(1);
                        const jobs_v = @max(@as(i64, 0), p_stmt.columnInt64(2));
                        used += jobs_v;
                        if (peer_slots.items.len > 0 and start_v > 0) {
                            primary_keys.append(allocator, .{ .pid = pid_v, .start_ms = start_v }) catch {};
                        }
                    }
                }
                for (peer_slots.items) |pe| {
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
                const used_pooled: u32 = @intCast(@min(@max(@as(i64, 0), used), @as(i64, std.math.maxInt(u32))));
                used_pooled_val = used_pooled;
                free_jobs = global_max -| used_pooled;
                if (req.global_max_jobs_override == null and low_mem_throttled) {
                    free_jobs = if (used_pooled == 0) @min(free_jobs, 1) else 0;
                }
                if (free_jobs == 0) {
                    slot_fits = false;
                    slot_blocked = true;
                }
            }

            var locks_fit = true;
            if (sorted_locks.len > 0) {
                const has_tbl = try db.hasTable("resource_locks");
                if (!has_tbl) return error.PrepareFailed;

                for (sorted_locks) |spec| {
                    const LockKey = struct { pid: i64, start_ms: i64 };
                    var pkeys: std.ArrayList(LockKey) = .empty;
                    defer pkeys.deinit(allocator);
                    var used_lock: i64 = 0;
                    {
                        var lstmt = try db.prepare(
                            "SELECT holder_pid, pid_start_time_ms, count_granted FROM resource_locks WHERE resource_name = ? AND (domain_id = '' OR domain_id = ?);",
                        );
                        defer lstmt.deinit();
                        try lstmt.bindText(1, spec.name);
                        try lstmt.bindText(2, currentKernelDomainId());
                        while (try lstmt.step()) {
                            const pid_v = lstmt.columnInt64(0);
                            const start_v = lstmt.columnInt64(1);
                            used_lock += @max(@as(i64, 0), lstmt.columnInt64(2));
                            if (peer_locks.items.len > 0 and start_v > 0) {
                                pkeys.append(allocator, .{ .pid = pid_v, .start_ms = start_v }) catch {};
                            }
                        }
                    }
                    for (peer_locks.items) |pl| {
                        if (!std.mem.eql(u8, pl.name, spec.name)) continue;
                        var dup = false;
                        if (pl.start_ms > 0) {
                            for (pkeys.items) |pk| {
                                if (pk.pid == pl.pid and pk.start_ms == pl.start_ms) {
                                    dup = true;
                                    break;
                                }
                            }
                        }
                        if (!dup) used_lock += pl.count;
                    }
                    if (used_lock + @as(i64, spec.count) > @as(i64, spec.capacity)) {
                        locks_fit = false;
                        lock_blocked = true;
                        core.rv.hit(.resource_lock_contended_or_reclaimed);
                        break;
                    }
                }
            }

            if (slot_fits and locks_fit) {
                const now_ms: i64 = std.Io.Clock.real.now(io).toMilliseconds();
                const pid_start_ms: i64 = my_start_opt orelse 0;

                var acq_slot: ?AcquiredSlot = null;
                if (req.acquire_slot) {
                    const planned = computePlannedJobs(
                        req.lease_mode,
                        global_max,
                        used_pooled_val,
                        free_jobs,
                        req.requested_jobs,
                        req.max_jobs_per_ws,
                        req.mem_per_job_mb,
                        host_res_opt,
                        low_mem_throttled,
                    );
                    const granted = planned.reserved;
                    const mem_budget_mb: u64 = @as(u64, granted) * @as(u64, req.mem_per_job_mb);
                    const slot_id = try insertBuildSlotRow(db, my_pid, pid_start_ms, req, granted, mem_budget_mb, now_ms);
                    acq_slot = .{
                        .slot_id = slot_id,
                        .jobs_granted = granted,
                        .effective_jobs = planned.effective,
                        .mem_budget_mb = mem_budget_mb,
                        .global_max_jobs = global_max,
                        .reclaimed_zombies = total_reclaimed_slots,
                    };
                }

                const lock_ids: []i64 = if (sorted_locks.len > 0) try allocator.alloc(i64, sorted_locks.len) else &.{};
                errdefer if (lock_ids.len > 0) allocator.free(lock_ids);
                for (sorted_locks, 0..) |spec, i| {
                    lock_ids[i] = try insertResourceLockRow(db, spec, req.owner_token, my_pid, pid_start_ms, now_ms);
                }

                try db.commit();
                tx_open = false;
                if (acq_slot != null) {
                    if (req.lease_mode == .unpooled) {
                        core.rv.hit(.slot_acquire_unpooled);
                    } else {
                        core.rv.hit(.slot_acquire_pooled);
                    }
                    if (req.owner_token) |tok| ledger_trace.emitLeaseEvent(.ExecAcquireLease, tok, db);
                }
                return .{
                    .slot = acq_slot,
                    .lock_ids = lock_ids,
                    .reclaimed_zombie_locks = total_reclaimed_locks,
                };
            }

            // Persist any zombie reclaims from this iteration only (avoid needless commits on blocked retries).
            if (reclaimed_slots_iter > 0 or reclaimed_locks_iter > 0) {
                try db.commit();
            } else {
                db.rollback();
            }
            tx_open = false;
        }

        const now_mono_ms: i64 = std.Io.Clock.awake.now(io).toMilliseconds();
        const elapsed_i128: i128 = @as(i128, now_mono_ms) - @as(i128, start_mono_ms);
        const elapsed_ms: u64 = if (elapsed_i128 <= 0)
            0
        else
            @intCast(@min(elapsed_i128, std.math.maxInt(u64)));

        if (slot_blocked and elapsed_ms >= req.timeout_ms) return error.SlotTimeout;
        if (lock_blocked and elapsed_ms >= req.lock_timeout_ms) return error.LockTimeout;

        var remaining_ms: u64 = std.math.maxInt(u64);
        if (slot_blocked) remaining_ms = @min(remaining_ms, req.timeout_ms - elapsed_ms);
        if (lock_blocked) remaining_ms = @min(remaining_ms, req.lock_timeout_ms - elapsed_ms);
        if (remaining_ms == std.math.maxInt(u64)) return error.LockTimeout;
        const sleep_ms = @min(backoff_schedule_ms[backoff_idx], remaining_ms);
        if (backoff_idx + 1 < backoff_schedule_ms.len) backoff_idx += 1;

        io.sleep(std.Io.Duration.fromMilliseconds(@intCast(sleep_ms)), .awake) catch {
            return error.LockFailed;
        };
    }
}

pub fn bindChildPgidToLocks(
    io: std.Io,
    db: *Db,
    locks_dir: []const u8,
    lock_ids: []const i64,
    child_pgid: i64,
    pgid_start_time_ms: i64,
) Error!void {
    if (lock_ids.len == 0) return;
    if (child_pgid <= 0 or child_pgid > std.math.maxInt(std.c.pid_t)) {
        return error.InvalidInput;
    }
    var guard = try BuildSlotsLock.acquire(io, locks_dir);
    defer guard.release();
    try db.beginImmediate();
    errdefer db.rollback();
    const now_ms: i64 = std.Io.Clock.real.now(io).toMilliseconds();
    var stmt = try db.prepare(
        \\UPDATE resource_locks
        \\SET holder_pgid = ?, pgid_start_time_ms = ?, heartbeat_at_ms = ?
        \\WHERE lock_id = ?;
    );
    defer stmt.deinit();
    for (lock_ids) |lid| {
        try stmt.reset();
        try stmt.clearBindings();
        try stmt.bindInt64(1, child_pgid);
        try stmt.bindInt64(2, pgid_start_time_ms);
        try stmt.bindInt64(3, now_ms);
        try stmt.bindInt64(4, lid);
        try stmt.execDone();
    }
    try db.commit();
}

pub fn releaseResourceLocks(
    io: std.Io,
    db: *Db,
    locks_dir: []const u8,
    lock_ids: []const i64,
) Error!void {
    if (lock_ids.len == 0) return;
    var guard = try BuildSlotsLock.acquire(io, locks_dir);
    defer guard.release();
    try db.beginImmediate();
    errdefer db.rollback();
    var del = try db.prepare("DELETE FROM resource_locks WHERE lock_id = ?;");
    defer del.deinit();
    for (lock_ids) |lid| {
        try del.reset();
        try del.clearBindings();
        try del.bindInt64(1, lid);
        try del.execDone();
    }
    try db.commit();
}

fn readResourceLockRow(allocator: std.mem.Allocator, stmt: *const sqlite.Stmt) Error!ResourceLockRecord {
    const resource_name = try stmt.columnTextDupe(allocator, 1);
    errdefer allocator.free(resource_name);
    const owner_token = try stmt.columnOptTextDupe(allocator, 4);
    errdefer if (owner_token) |s| allocator.free(s);
    const domain_id = try stmt.columnTextDupe(allocator, 11);
    errdefer allocator.free(domain_id);
    const count_raw = stmt.columnInt64(2);
    const cap_raw = stmt.columnInt64(3);
    return .{
        .lock_id = stmt.columnInt64(0),
        .resource_name = resource_name,
        .count_granted = @intCast(@max(@as(i64, 1), @min(count_raw, std.math.maxInt(u32)))),
        .capacity_hint = @intCast(@max(@as(i64, 1), @min(cap_raw, std.math.maxInt(u32)))),
        .owner_token = owner_token,
        .holder_pid = stmt.columnInt64(5),
        .pid_start_time_ms = stmt.columnInt64(6),
        .holder_pgid = stmt.columnInt64(7),
        .pgid_start_time_ms = stmt.columnInt64(8),
        .acquired_at_ms = stmt.columnInt64(9),
        .heartbeat_at_ms = stmt.columnInt64(10),
        .domain_id = domain_id,
    };
}

const resource_lock_base_cols =
    "lock_id, resource_name, count_granted, capacity_hint, owner_token, " ++
    "holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms, acquired_at_ms, heartbeat_at_ms";

pub fn listActiveResourceLocks(allocator: std.mem.Allocator, db: *Db) Error![]ResourceLockRecord {
    if (!try db.hasTable("resource_locks")) return try allocator.alloc(ResourceLockRecord, 0);
    const has_dom = try db.hasColumn("PRAGMA table_info(resource_locks);", "domain_id");
    var stmt = try db.prepare(if (has_dom)
        "SELECT " ++ resource_lock_base_cols ++ ", domain_id FROM resource_locks WHERE (domain_id = '' OR domain_id = ?) ORDER BY lock_id ASC;"
    else
        "SELECT " ++ resource_lock_base_cols ++ ", '' FROM resource_locks ORDER BY lock_id ASC;");
    defer stmt.deinit();
    if (has_dom) try stmt.bindText(1, currentKernelDomainId());
    var out: std.ArrayList(ResourceLockRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        var rec = try readResourceLockRow(allocator, &stmt);
        errdefer rec.deinit(allocator);
        try out.append(allocator, rec);
    }
    return try out.toOwnedSlice(allocator);
}

pub fn listActiveResourceLocksReadOnly(allocator: std.mem.Allocator, db: *Db) Error![]ResourceLockRecord {
    return listActiveResourceLocks(allocator, db);
}

pub fn hasActiveResourceLocks(db: *Db, owner_token: []const u8) Error!bool {
    if (!try db.hasTable("resource_locks")) return false;
    const has_dom = try db.hasColumn("PRAGMA table_info(resource_locks);", "domain_id");
    var stmt = try db.prepare(if (has_dom)
        "SELECT holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms FROM resource_locks WHERE owner_token = ? AND (domain_id = '' OR domain_id = ?);"
    else
        "SELECT holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms FROM resource_locks WHERE owner_token = ?;");
    defer stmt.deinit();
    try stmt.bindText(1, owner_token);
    if (has_dom) try stmt.bindText(2, currentKernelDomainId());
    while (try stmt.step()) {
        if (isLeaseRecordAlive(stmt.columnInt64(0), stmt.columnInt64(1), stmt.columnInt64(2), stmt.columnInt64(3))) return true;
    }
    return false;
}

pub fn revokeResourceLock(allocator: std.mem.Allocator, io: std.Io, db: *Db, locks_dir: []const u8, lock_id: i64) Error!?ResourceLockRecord {
    var guard = try BuildSlotsLock.acquire(io, locks_dir);
    defer guard.release();
    try db.beginImmediate();
    var tx_open = true;
    errdefer if (tx_open) db.rollback();
    if (!try db.hasTable("resource_locks")) {
        db.rollback();
        tx_open = false;
        return null;
    }
    var rec = blk: {
        var sel = try db.prepare("SELECT " ++ resource_lock_base_cols ++ ", domain_id FROM resource_locks WHERE lock_id = ?;");
        defer sel.deinit();
        try sel.bindInt64(1, lock_id);
        if (!try sel.step()) {
            db.rollback();
            tx_open = false;
            return null;
        }
        break :blk try readResourceLockRow(allocator, &sel);
    };
    errdefer rec.deinit(allocator);
    var del = try db.prepare("DELETE FROM resource_locks WHERE lock_id = ?;");
    defer del.deinit();
    try del.bindInt64(1, lock_id);
    try del.execDone();
    try db.commit();
    tx_open = false;
    return rec;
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
    const domain_id = try stmt.columnTextDupe(allocator, 11);
    errdefer allocator.free(domain_id);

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
        .domain_id = domain_id,
    };
}

const build_slot_cols =
    "slot_id, holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms, " ++
    "owner_token, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode, domain_id";

/// Explicitly revokes a build slot lease under `BuildSlotsLock -> BEGIN IMMEDIATE`.
pub fn revokeBuildSlotLocked(allocator: std.mem.Allocator, io: std.Io, db: *Db, locks_dir: []const u8, slot_id: i64) Error!?BuildSlotLeaseRecord {
    var guard = try BuildSlotsLock.acquire(io, locks_dir);
    defer guard.release();
    try db.beginImmediate();
    var tx_open = true;
    errdefer if (tx_open) db.rollback();

    var rec = blk: {
        var sel = try db.prepare("SELECT " ++ build_slot_cols ++ " FROM build_slot_leases WHERE slot_id = ?;");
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

/// Lists all currently stored `build_slot_leases` rows in the current kernel domain ordered by `slot_id ASC`.
pub fn listActiveBuildSlots(allocator: std.mem.Allocator, db: *Db) Error![]BuildSlotLeaseRecord {
    var stmt = try db.prepare("SELECT " ++ build_slot_cols ++ " FROM build_slot_leases WHERE (domain_id = '' OR domain_id = ?) ORDER BY slot_id ASC;");
    defer stmt.deinit();
    try stmt.bindText(1, currentKernelDomainId());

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

/// Read-only listing compatible with pure `owner_token`, unmigrated `v2.0.2`, and legacy `node_id` schemas.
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
    const has_dom = try db.hasColumn("PRAGMA table_info(build_slot_leases);", "domain_id");

    const pgid_expr: []const u8 = if (has_pgid) "holder_pgid" else "0";
    const pgid_start_expr: []const u8 = if (has_pgid_start) "pgid_start_time_ms" else "0";
    const owner_expr: []const u8 = if (has_owner) "owner_token" else "node_id";
    const mode_expr: []const u8 = if (has_mode) "lease_mode" else "'pooled'";
    const dom_expr: []const u8 = if (has_dom) "domain_id" else "''";
    const where_clause: []const u8 = if (has_dom) " WHERE (domain_id = '' OR domain_id = ?)" else "";

    var sql_buf: [640]u8 = undefined;
    const sql = std.fmt.bufPrintZ(
        &sql_buf,
        "SELECT slot_id, holder_pid, pid_start_time_ms, {s}, {s}, " ++
            "{s}, jobs_granted, mem_budget_mb, acquired_at_ms, " ++
            "heartbeat_at_ms, {s}, {s} " ++
            "FROM build_slot_leases{s} ORDER BY slot_id ASC;",
        .{ pgid_expr, pgid_start_expr, owner_expr, mode_expr, dom_expr, where_clause },
    ) catch return error.PrepareFailed;

    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    if (has_dom) try stmt.bindText(1, currentKernelDomainId());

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

pub const LedgerOrigin = enum {
    global,
    repo_local,

    pub fn asString(self: LedgerOrigin) []const u8 {
        return @tagName(self);
    }
};

pub const CompositeLeaseEntry = struct {
    record: BuildSlotLeaseRecord,
    alive_status: LeaseAliveStatus,
    ledger: LedgerOrigin,

    pub fn deinit(self: *CompositeLeaseEntry, allocator: std.mem.Allocator) void {
        self.record.deinit(allocator);
    }
};

pub const CompositeLockEntry = struct {
    record: ResourceLockRecord,
    alive_status: LeaseAliveStatus,
    ledger: LedgerOrigin,

    pub fn deinit(self: *CompositeLockEntry, allocator: std.mem.Allocator) void {
        self.record.deinit(allocator);
    }
};

/// Unified read-only composite projection merging host-global (`resources.db`) and
/// project-local fallback (`state.db`) build slot leases & resource locks in the current
/// kernel domain, deduplicating `(holder_pid, pid_start_time_ms)` across handles.
pub const CompositeLeaseView = struct {
    ledger_scope: []const u8,
    used_pooled_jobs: u64,
    live_used_pooled_jobs: u64,
    leases: []CompositeLeaseEntry,
    resource_locks: []CompositeLockEntry,

    pub fn deinit(self: *CompositeLeaseView, allocator: std.mem.Allocator) void {
        for (self.leases) |*e| e.deinit(allocator);
        allocator.free(self.leases);
        for (self.resource_locks) |*e| e.deinit(allocator);
        allocator.free(self.resource_locks);
        self.* = undefined;
    }

    pub fn queryReadOnly(
        allocator: std.mem.Allocator,
        host_db_opt: ?*Db,
        local_db_opt: ?*Db,
        force_local: bool,
    ) Error!CompositeLeaseView {
        const distinct_local: ?*Db = if (local_db_opt) |ldb|
            (if (host_db_opt != null and host_db_opt.? == ldb) null else ldb)
        else
            null;

        var host_rows: []BuildSlotLeaseRecord = &.{};
        var host_rows_owned = false;
        defer if (host_rows_owned) allocator.free(host_rows);
        if (host_db_opt) |hdb| {
            host_rows = try listActiveBuildSlotsReadOnly(allocator, hdb);
            host_rows_owned = true;
        }
        errdefer if (host_rows_owned) for (host_rows) |*r| r.deinit(allocator);

        var local_rows: []BuildSlotLeaseRecord = &.{};
        var local_rows_owned = false;
        defer if (local_rows_owned) allocator.free(local_rows);
        if (distinct_local) |ldb| {
            if (listActiveBuildSlotsReadOnly(allocator, ldb)) |lr| {
                local_rows = lr;
                local_rows_owned = true;
            } else |err| {
                if (host_db_opt == null) return err;
            }
        }
        errdefer if (local_rows_owned) for (local_rows) |*r| r.deinit(allocator);

        var host_locks: []ResourceLockRecord = &.{};
        var host_locks_owned = false;
        defer if (host_locks_owned) allocator.free(host_locks);
        if (host_db_opt) |hdb| {
            if (listActiveResourceLocksReadOnly(allocator, hdb) catch null) |hl| {
                host_locks = hl;
                host_locks_owned = true;
            }
        }
        errdefer if (host_locks_owned) for (host_locks) |*r| r.deinit(allocator);

        var local_locks: []ResourceLockRecord = &.{};
        var local_locks_owned = false;
        defer if (local_locks_owned) allocator.free(local_locks);
        if (distinct_local) |ldb| {
            if (listActiveResourceLocksReadOnly(allocator, ldb) catch null) |ll| {
                local_locks = ll;
                local_locks_owned = true;
            }
        }
        errdefer if (local_locks_owned) for (local_locks) |*r| r.deinit(allocator);

        const ledger_scope: []const u8 = if (force_local or (host_db_opt == null and local_db_opt != null))
            "repo_fallback"
        else if (host_db_opt != null and (local_rows.len > 0 or local_locks.len > 0))
            "composite"
        else
            "global";

        var leases_out: std.ArrayList(CompositeLeaseEntry) = .empty;
        errdefer {
            for (leases_out.items) |*e| e.deinit(allocator);
            leases_out.deinit(allocator);
        }
        var locks_out: std.ArrayList(CompositeLockEntry) = .empty;
        errdefer {
            for (locks_out.items) |*e| e.deinit(allocator);
            locks_out.deinit(allocator);
        }

        var used_pooled: u64 = 0;
        var live_used_pooled: u64 = 0;

        for (host_rows, 0..) |*s, idx| {
            const st = classifyLeaseLiveness(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms);
            if (s.lease_mode == .pooled) {
                used_pooled += s.jobs_granted;
                if (st != .dead) live_used_pooled += s.jobs_granted;
            }
            leases_out.append(allocator, .{ .record = s.*, .alive_status = st, .ledger = .global }) catch |err| {
                for (host_rows[idx..]) |*rem| rem.deinit(allocator);
                host_rows_owned = false;
                allocator.free(host_rows);
                return err;
            };
        }
        if (host_rows_owned) {
            allocator.free(host_rows);
            host_rows_owned = false;
        }

        const host_lease_count = leases_out.items.len;
        for (local_rows, 0..) |*s, idx| {
            var dup = false;
            if (host_db_opt != null and s.pid_start_time_ms > 0) {
                for (leases_out.items[0..host_lease_count]) |he| {
                    if (he.record.holder_pid == s.holder_pid and he.record.pid_start_time_ms == s.pid_start_time_ms) {
                        dup = true;
                        break;
                    }
                }
            }
            if (dup) {
                s.deinit(allocator);
                continue;
            }
            const st = classifyLeaseLiveness(s.holder_pid, s.pid_start_time_ms, s.holder_pgid, s.pgid_start_time_ms);
            if (s.lease_mode == .pooled) {
                used_pooled += s.jobs_granted;
                if (st != .dead) live_used_pooled += s.jobs_granted;
            }
            leases_out.append(allocator, .{ .record = s.*, .alive_status = st, .ledger = .repo_local }) catch |err| {
                for (local_rows[idx..]) |*rem| rem.deinit(allocator);
                local_rows_owned = false;
                allocator.free(local_rows);
                return err;
            };
        }
        if (local_rows_owned) {
            allocator.free(local_rows);
            local_rows_owned = false;
        }

        for (host_locks, 0..) |*lr, idx| {
            const st = classifyLeaseLiveness(lr.holder_pid, lr.pid_start_time_ms, lr.holder_pgid, lr.pgid_start_time_ms);
            locks_out.append(allocator, .{ .record = lr.*, .alive_status = st, .ledger = .global }) catch |err| {
                for (host_locks[idx..]) |*rem| rem.deinit(allocator);
                host_locks_owned = false;
                allocator.free(host_locks);
                return err;
            };
        }
        if (host_locks_owned) {
            allocator.free(host_locks);
            host_locks_owned = false;
        }

        const host_lock_count = locks_out.items.len;
        for (local_locks, 0..) |*lr, idx| {
            var dup = false;
            if (host_db_opt != null and lr.pid_start_time_ms > 0) {
                for (locks_out.items[0..host_lock_count]) |he| {
                    if (he.record.holder_pid == lr.holder_pid and
                        he.record.pid_start_time_ms == lr.pid_start_time_ms and
                        std.mem.eql(u8, he.record.resource_name, lr.resource_name))
                    {
                        dup = true;
                        break;
                    }
                }
            }
            if (dup) {
                lr.deinit(allocator);
                continue;
            }
            const st = classifyLeaseLiveness(lr.holder_pid, lr.pid_start_time_ms, lr.holder_pgid, lr.pgid_start_time_ms);
            locks_out.append(allocator, .{ .record = lr.*, .alive_status = st, .ledger = .repo_local }) catch |err| {
                for (local_locks[idx..]) |*rem| rem.deinit(allocator);
                local_locks_owned = false;
                allocator.free(local_locks);
                return err;
            };
        }
        if (local_locks_owned) {
            allocator.free(local_locks);
            local_locks_owned = false;
        }

        const final_leases = try leases_out.toOwnedSlice(allocator);
        errdefer {
            for (final_leases) |*e| e.deinit(allocator);
            allocator.free(final_leases);
        }
        const final_locks = try locks_out.toOwnedSlice(allocator);

        return .{
            .ledger_scope = ledger_scope,
            .used_pooled_jobs = used_pooled,
            .live_used_pooled_jobs = live_used_pooled,
            .leases = final_leases,
            .resource_locks = final_locks,
        };
    }
};

// ---------------------------------------------------------------------------
// Unit & concurrency tests (0 leaks under std.testing.allocator)
// ---------------------------------------------------------------------------

test "cgroup v2 pure string parsers and CompositeLeaseView dedup/scope merging" {
    const gpa = std.testing.allocator;

    try std.testing.expectEqualStrings("kubepods.slice/pod123/ctr_abc", parseCgroupSelfRelPath("1:name=systemd:/\n0::/kubepods.slice/pod123/ctr_abc\n").?);
    try std.testing.expectEqualStrings("", parseCgroupSelfRelPath("0::/\r\n").?);
    try std.testing.expect(parseCgroupSelfRelPath("1:cpu:/docker/abc\n") == null);
    try std.testing.expect(parseCgroupSelfRelPath("0::/kubepods/../escape\n") == null);
    try std.testing.expect(parseCgroupCpuMax("max 100000\n") == null);
    try std.testing.expectEqual(@as(?u32, 3), parseCgroupCpuMax("250000 100000\n"));
    try std.testing.expectEqual(@as(?u64, 4_294_967_296), parseCgroupMemoryMax("4294967296\n"));
    try std.testing.expect(parseCgroupMemoryMax("9223372036854771712\n") == null);
    try std.testing.expectEqual(@as(?u64, 419_430_400), parseCgroupInactiveFileBytes("anon 1\ninactive_file 419430400\n"));
    try std.testing.expectEqual(@as(?u64, 7), parseCgroupOomKills("oom 12\noom_kill 7\n"));
    try std.testing.expectApproxEqAbs(@as(f32, 14.25), parsePsiSomeAvg10("some avg10=14.25 avg60=3.10\n").?, 0.001);

    var hdb = try Db.openMemory();
    defer hdb.close();
    try hdb.initHostResourcesSchema();
    var ldb = try Db.openMemory();
    defer ldb.close();
    try ldb.initSchemaV2();

    const my_pid = currentPid();
    const my_start = getProcessStartTimeMs(my_pid) orelse 1;
    var ins_h = try hdb.prepare("INSERT INTO build_slot_leases (owner_token, holder_pid, pid_start_time_ms, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode) VALUES ('tok_g', ?, ?, 3, 2700, 1, 1, 'pooled');");
    defer ins_h.deinit();
    try ins_h.bindInt64(1, my_pid);
    try ins_h.bindInt64(2, my_start);
    try ins_h.execDone();

    // Duplicate (my_pid, my_start) in local DB is deduped, while distinct dead local lease + unpooled local lease are merged.
    var ins_l = try ldb.prepare("INSERT INTO build_slot_leases (owner_token, holder_pid, pid_start_time_ms, jobs_granted, mem_budget_mb, acquired_at_ms, heartbeat_at_ms, lease_mode) VALUES ('tok_dup', ?, ?, 3, 2700, 1, 1, 'pooled'), ('tok_dead_l', 999999991, 1000, 2, 1800, 2, 2, 'pooled'), ('tok_unp_l', ?, 0, 9, 8100, 3, 3, 'unpooled');");
    defer ins_l.deinit();
    try ins_l.bindInt64(1, my_pid);
    try ins_l.bindInt64(2, my_start);
    try ins_l.bindInt64(3, my_pid);
    try ins_l.execDone();

    var view = try CompositeLeaseView.queryReadOnly(gpa, &hdb, &ldb, false);
    defer view.deinit(gpa);
    try std.testing.expectEqualStrings("composite", view.ledger_scope);
    try std.testing.expectEqual(@as(usize, 3), view.leases.len);
    try std.testing.expectEqual(@as(u64, 5), view.used_pooled_jobs);
    try std.testing.expectEqual(@as(u64, 3), view.live_used_pooled_jobs);
    try std.testing.expectEqual(LedgerOrigin.global, view.leases[0].ledger);
    try std.testing.expectEqual(LedgerOrigin.repo_local, view.leases[1].ledger);
}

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

    // Static ceiling ignores live avail_ram_mb (no double deduction), while low-RAM circuit breaker triggers below max(mem_per_job, 15% total).
    try std.testing.expectEqual(@as(u32, 15), computeGlobalMaxJobs(.{
        .total_cpus = 16,
        .total_ram_mb = 32_768,
        .avail_ram_mb = 3_000,
    }, 900));
    try std.testing.expect(isLowMemThrottled(32_768, 3_000, 900));
    try std.testing.expect(!isLowMemThrottled(32_768, 5_000, 900));
    try std.testing.expect(isLowMemThrottled(4_000, 899, 900));
    try std.testing.expect(!isLowMemThrottled(4_000, 900, 900));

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
    try std.testing.expectEqual(@as(u32, 9), a1.effective_jobs);

    const a2 = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-def-2",
        .global_max_jobs_override = 9,
    });
    defer releaseBuildSlot(io, &db, locks_path, a2.slot_id) catch {};
    try std.testing.expectEqual(@as(u32, 4), a2.jobs_granted);
    try std.testing.expectEqual(@as(u32, 4), a2.effective_jobs);

    const a3 = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-def-3",
        .global_max_jobs_override = 9,
    });
    defer releaseBuildSlot(io, &db, locks_path, a3.slot_id) catch {};
    try std.testing.expectEqual(@as(u32, 1), a3.jobs_granted);
    try std.testing.expectEqual(@as(u32, 1), a3.effective_jobs);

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

    // Explicit max_jobs_per_ws=6 overrides the global_max/2 default and never bursts past 6.
    const capped = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-cap-6",
        .max_jobs_per_ws = 6,
        .global_max_jobs_override = 9,
    });
    try std.testing.expectEqual(@as(u32, 6), capped.jobs_granted);
    try std.testing.expectEqual(@as(u32, 6), capped.effective_jobs);
    try releaseBuildSlot(io, &db, locks_path, capped.slot_id);

    // RAM-safe burst envelope checks (reserving `peer_reserve` in BOTH static 70% RAM and live `avail_ram_mb`):
    // 1a) 10-core, 32 GiB host with ample 14 GiB free (15 live jobs - 5 peer_reserve = 10 -> clamped to 9).
    const p_32g_ample = computePlannedJobs(.pooled, 9, 0, 9, null, 0, 900, .{ .total_cpus = 10, .total_ram_mb = 32768, .avail_ram_mb = 14000 }, false);
    try std.testing.expectEqual(@as(u32, 4), p_32g_ample.reserved);
    try std.testing.expectEqual(@as(u32, 9), p_32g_ample.effective);
    // 1b) 10-core, 32 GiB host with 11.9 GiB free (13 live jobs - 5 peer_reserve = 8 -> bursts to 8, keeping peer RAM safe).
    const p_32g = computePlannedJobs(.pooled, 9, 0, 9, null, 0, 900, .{ .total_cpus = 10, .total_ram_mb = 32768, .avail_ram_mb = 11901 }, false);
    try std.testing.expectEqual(@as(u32, 4), p_32g.reserved);
    try std.testing.expectEqual(@as(u32, 8), p_32g.effective);
    // 2) 10-core, 8 GiB RAM-constrained container -> global_max=6, reserved=3, static_burst_cap=3 (zero OOM overcommit).
    const p_8g = computePlannedJobs(.pooled, 6, 0, 6, null, 0, 900, .{ .total_cpus = 10, .total_ram_mb = 8192, .avail_ram_mb = 7000 }, false);
    try std.testing.expectEqual(@as(u32, 3), p_8g.reserved);
    try std.testing.expectEqual(@as(u32, 3), p_8g.effective);
    // 3) 32 GiB host under live memory pressure (avail 8,000 or 5,000 MiB <= 9 * 900 MiB) -> NO burst (effective == reserved == 4).
    const p_tight_8k = computePlannedJobs(.pooled, 9, 0, 9, null, 0, 900, .{ .total_cpus = 10, .total_ram_mb = 32768, .avail_ram_mb = 8000 }, false);
    try std.testing.expectEqual(@as(u32, 4), p_tight_8k.reserved);
    try std.testing.expectEqual(@as(u32, 4), p_tight_8k.effective);
    const p_tight = computePlannedJobs(.pooled, 9, 0, 9, null, 0, 900, .{ .total_cpus = 10, .total_ram_mb = 32768, .avail_ram_mb = 5000 }, false);
    try std.testing.expectEqual(@as(u32, 4), p_tight.reserved);
    try std.testing.expectEqual(@as(u32, 4), p_tight.effective);
    // 4) Low-memory throttle disables burst completely.
    const p_low = computePlannedJobs(.pooled, 9, 0, 1, null, 0, 900, .{ .total_cpus = 10, .total_ram_mb = 32768, .avail_ram_mb = 2000 }, true);
    try std.testing.expectEqual(@as(u32, 1), p_low.reserved);
    try std.testing.expectEqual(@as(u32, 1), p_low.effective);

    // Degenerate global_max=1 still grants 1.
    const single = try acquireBuildSlot(gpa, io, &db, locks_path, .{
        .owner_token = "tok-single-1",
        .global_max_jobs_override = 1,
    });
    try std.testing.expectEqual(@as(u32, 1), single.jobs_granted);
    try releaseBuildSlot(io, &db, locks_path, single.slot_id);
}

test "acquireBuildSlotAndLocks: alphabetical AB-BA deadlock freedom, capacity, reclaim, and peer accounting" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const db_plain = try std.Io.Dir.path.join(gpa, &.{ root, "res.db" });
    defer gpa.free(db_plain);
    const db_z = try gpa.dupeZ(u8, db_plain);
    defer gpa.free(db_z);
    const peer_plain = try std.Io.Dir.path.join(gpa, &.{ root, "peer.db" });
    defer gpa.free(peer_plain);
    const peer_z = try gpa.dupeZ(u8, peer_plain);
    defer gpa.free(peer_z);
    const locks_path = try std.Io.Dir.path.join(gpa, &.{ root, "locks" });
    defer gpa.free(locks_path);

    var db = try Db.openFile(db_z);
    defer db.close();
    try db.initHostResourcesSchema();

    var peer_db = try Db.openFile(peer_z);
    defer peer_db.close();
    try peer_db.initHostResourcesSchema();

    // Reject count > capacity immediately and duplicate lock names.
    try std.testing.expectError(error.LockExceedsCapacity, acquireBuildSlotAndLocks(gpa, io, &db, locks_path, .{
        .acquire_slot = false,
        .locks = &.{.{ .name = "gpu", .count = 3, .capacity = 2 }},
    }));
    try std.testing.expectError(error.InvalidInput, acquireBuildSlotAndLocks(gpa, io, &db, locks_path, .{
        .acquire_slot = false,
        .locks = &.{
            .{ .name = "gpu", .count = 1, .capacity = 2 },
            .{ .name = "gpu", .count = 1, .capacity = 2 },
        },
    }));

    // Peer DB holds live lock `gpu` (count=1) -> capacity=1 times out cleanly.
    const my_pid = currentPid();
    const my_start = getProcessStartTimeMs(my_pid) orelse 1;
    // Use distinct synthetic live PID = 0? No, spawn a child or use peer with dead check bypassed? Use real self? Wait: peer dedup skips same (pid, start_ms), so spawn a tiny sleep process.
    var sleeper = try std.process.spawn(io, .{ .argv = &.{ "sleep", "30" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer {
        _ = std.c.kill(sleeper.id.?, std.posix.SIG.KILL);
        _ = sleeper.wait(io) catch {};
    }
    const spid: i64 = @intCast(sleeper.id.?);
    const sstart = getProcessStartTimeMs(spid) orelse return error.TestUnexpectedResult;
    {
        var ins = try peer_db.prepare("INSERT INTO resource_locks (resource_name, count_granted, capacity_hint, owner_token, holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms, acquired_at_ms, heartbeat_at_ms) VALUES ('gpu', 1, 1, 'tok-peer', ?, ?, 0, 0, 1, 1);");
        defer ins.deinit();
        try ins.bindInt64(1, spid);
        try ins.bindInt64(2, sstart);
        try ins.execDone();
    }
    try std.testing.expectError(error.LockTimeout, acquireBuildSlotAndLocks(gpa, io, &db, locks_path, .{
        .acquire_slot = false,
        .peer_db = &peer_db,
        .locks = &.{.{ .name = "gpu", .count = 1, .capacity = 1 }},
        .lock_timeout_ms = 30,
    }));

    // Dead PID lock is reclaimed automatically on next acquisition.
    try db.exec("INSERT INTO resource_locks (resource_name, count_granted, capacity_hint, owner_token, holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms, acquired_at_ms, heartbeat_at_ms) VALUES ('db', 1, 1, 'tok-dead', 999999997, 1000, 0, 0, 1, 1);");
    var got_reclaim = try acquireBuildSlotAndLocks(gpa, io, &db, locks_path, .{
        .acquire_slot = false,
        .owner_token = "tok-live",
        .locks = &.{.{ .name = "db", .count = 1, .capacity = 1 }},
    });
    defer got_reclaim.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), got_reclaim.reclaimed_zombie_locks);
    try std.testing.expect(try hasActiveResourceLocks(&db, "tok-live"));
    try releaseResourceLocks(io, &db, locks_path, got_reclaim.lock_ids);
    try std.testing.expect(!(try hasActiveResourceLocks(&db, "tok-live")));
    _ = my_start;

    // 4-thread AB-BA stress test: half request (alpha, beta), half request (beta, alpha).
    const WorkerCtx = struct {
        io: std.Io,
        db_z: [:0]const u8,
        locks_dir: []const u8,
        reverse: bool,
        failed: std.atomic.Value(bool),
    };
    const workerFn = struct {
        fn run(ctx: *WorkerCtx) void {
            const wa = std.heap.c_allocator;
            var wdb = Db.openFile(ctx.db_z) catch {
                ctx.failed.store(true, .release);
                return;
            };
            defer wdb.close();
            const order_a = [_]LockSpec{
                .{ .name = "alpha", .count = 1, .capacity = 1 },
                .{ .name = "beta", .count = 1, .capacity = 1 },
            };
            const order_b = [_]LockSpec{
                .{ .name = "beta", .count = 1, .capacity = 1 },
                .{ .name = "alpha", .count = 1, .capacity = 1 },
            };
            var iter: usize = 0;
            while (iter < 8) : (iter += 1) {
                var r = acquireBuildSlotAndLocks(wa, ctx.io, &wdb, ctx.locks_dir, .{
                    .acquire_slot = false,
                    .locks = if (ctx.reverse) &order_b else &order_a,
                    .lock_timeout_ms = 5_000,
                }) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                ctx.io.sleep(std.Io.Duration.fromMilliseconds(2), .awake) catch {};
                releaseResourceLocks(ctx.io, &wdb, ctx.locks_dir, r.lock_ids) catch {
                    ctx.failed.store(true, .release);
                };
                r.deinit(wa);
            }
        }
    }.run;

    var ctxs: [4]WorkerCtx = undefined;
    var threads: [4]std.Thread = undefined;
    for (0..4) |i| {
        ctxs[i] = .{ .io = io, .db_z = db_z, .locks_dir = locks_path, .reverse = (i % 2 == 1), .failed = .init(false) };
        threads[i] = try std.Thread.spawn(.{}, workerFn, .{&ctxs[i]});
    }
    for (&threads) |*t| t.join();
    for (&ctxs) |*c| try std.testing.expect(!c.failed.load(.acquire));

    const left = try listActiveResourceLocks(gpa, &db);
    defer {
        for (left) |*lr| lr.deinit(gpa);
        gpa.free(left);
    }
    try std.testing.expectEqual(@as(usize, 0), left.len);
}
