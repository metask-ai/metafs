//! Linux `FICLONE` backend with direct syscalls (zero C header dependency).
//! Cross-compiles cleanly for `x86_64-linux-musl` and `aarch64-linux-musl`.

const builtin = @import("builtin");
const std = @import("std");
const core = @import("core");
const policy_mod = @import("policy.zig");
const posix = @import("posix_fs.zig");

pub const CowError = posix.CowError;
pub const CowCapability = core.CowCapability;
pub const BackendUsed = core.BackendUsed;
pub const CompiledPolicy = core.CompiledPolicy;

/// Verified per ZIG_CONVENTIONS.md §4: `IOCTL.IOW(0x94, 9, c_int)` == `0x40049409` on x86_64/aarch64.
pub const FICLONE: u32 = std.os.linux.IOCTL.IOW(0x94, 9, c_int);

comptime {
    if (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64) {
        if (FICLONE != 0x40049409) {
            @compileError("FICLONE ioctl constant mismatch for x86_64/aarch64");
        }
    }
}

pub const BTRFS_SUPER_MAGIC: u64 = 0x9123683e;
pub const XFS_SUPER_MAGIC: u64 = 0x58465342;
pub const BCACHEFS_SUPER_MAGIC: u64 = 0xca451a4e;
pub const EXT4_SUPER_MAGIC: u64 = 0xef53;

/// Kernel `struct statfs` places `f_type` (`__kernel_long_t`) at offset 0 on 64-bit Linux.
/// Reserve extra trailing space so the kernel write fits across Linux architectures.
const StatFsBuf = extern struct {
    f_type: isize,
    _pad: [256 - @sizeOf(isize)]u8,
};

pub fn queryFsMagic(fd: posix.Fd) CowError!u64 {
    var buf: StatFsBuf = std.mem.zeroes(StatFsBuf);
    const rc = std.os.linux.syscall2(
        .fstatfs,
        @as(usize, @bitCast(@as(isize, fd))),
        @intFromPtr(&buf),
    );
    const err = std.os.linux.errno(rc);
    if (err != .SUCCESS) return posix.linuxErrnoToCowError(err);
    return @as(u64, @bitCast(@as(i64, buf.f_type)));
}

pub fn fsInfoFromMagic(magic: u64) struct { fs_type: []const u8, cow_capability: CowCapability } {
    return switch (magic) {
        BTRFS_SUPER_MAGIC => .{ .fs_type = "btrfs", .cow_capability = .linux_ficlone },
        XFS_SUPER_MAGIC => .{ .fs_type = "xfs", .cow_capability = .linux_ficlone },
        BCACHEFS_SUPER_MAGIC => .{ .fs_type = "bcachefs", .cow_capability = .linux_ficlone },
        EXT4_SUPER_MAGIC => .{ .fs_type = "ext4", .cow_capability = .copy_fallback },
        else => .{ .fs_type = "other", .cow_capability = .copy_fallback },
    };
}

pub fn selectBackendUsed(fallback_copies: u64, dst_cap: CowCapability) BackendUsed {
    return if (fallback_copies > 0 or dst_cap == .copy_fallback) .copy_fallback else .linux_ficlone;
}

pub fn ficlone(dst_fd: std.os.linux.fd_t, src_fd: std.os.linux.fd_t) std.os.linux.E {
    const rc = std.os.linux.ioctl(dst_fd, FICLONE, @intCast(src_fd));
    return std.os.linux.errno(rc);
}

pub fn probeFs(src: []const u8, dst_parent: []const u8) CowError!struct {
    same_fs: bool,
    fs_type: []const u8,
    cow_capability: CowCapability,
} {
    const src_st = try posix.statPathFollow(src);
    const dst_fd = try posix.openDirPathNoFollow(dst_parent);
    defer posix.closeFd(dst_fd);
    const dst_st = try posix.statFd(dst_fd);
    const magic = try queryFsMagic(dst_fd);
    const info = fsInfoFromMagic(magic);
    return .{
        .same_fs = (src_st.dev == dst_st.dev),
        .fs_type = info.fs_type,
        .cow_capability = info.cow_capability,
    };
}

pub const LinuxCloneStats = struct {
    entries_cloned: u64 = 0,
    entries_excluded: u64 = 0,
    bytes_logical: u64 = 0,
    fallback_copies: u64 = 0,
};

fn cloneDirRecursive(
    allocator: std.mem.Allocator,
    src_dir_fd: posix.Fd,
    dst_dir_fd: posix.Fd,
    rel_dir: []const u8,
    policy: *const CompiledPolicy,
    stats: *LinuxCloneStats,
) CowError!void {
    const entries = try posix.readDirEntriesAlloc(allocator, src_dir_fd);
    defer posix.freeDirEntries(allocator, entries);

    for (entries) |entry| {
        const name_slice = entry.name[0..entry.name.len];
        const rel_path = try posix.joinRelPath(allocator, rel_dir, name_slice);
        defer allocator.free(rel_path);

        if (policy_mod.isExcluded(rel_path, policy)) {
            stats.entries_excluded += 1;
            continue;
        }

        const kind = entry.kind orelse (try posix.statAtNoFollow(src_dir_fd, entry.name.ptr)).kind;
        switch (kind) {
            .symlink => {
                try posix.copySymlinkAt(allocator, src_dir_fd, dst_dir_fd, entry.name.ptr);
                stats.entries_cloned += 1;
            },
            .dir => {
                const src_meta = try posix.statAtNoFollow(src_dir_fd, entry.name.ptr);
                if (src_meta.kind != .dir) return CowError.SymlinkEscape;

                try posix.mkdirAt(dst_dir_fd, entry.name.ptr, src_meta.mode);
                const src_sub_fd = try posix.openDirNoFollow(src_dir_fd, entry.name.ptr);
                defer posix.closeFd(src_sub_fd);
                const dst_sub_fd = try posix.openDirNoFollow(dst_dir_fd, entry.name.ptr);
                defer posix.closeFd(dst_sub_fd);

                try cloneDirRecursive(allocator, src_sub_fd, dst_sub_fd, rel_path, policy, stats);
                stats.entries_cloned += 1;
            },
            .file => {
                const src_fd = try posix.openFileReadNoFollow(src_dir_fd, entry.name.ptr);
                defer posix.closeFd(src_fd);

                const src_meta = try posix.statFd(src_fd);
                if (src_meta.kind != .file) return CowError.SymlinkEscape;

                const dst_fd = try posix.createFileExclNoFollow(dst_dir_fd, entry.name.ptr, src_meta.mode);
                defer posix.closeFd(dst_fd);
                errdefer posix.unlinkAt(dst_dir_fd, entry.name.ptr, false) catch {};

                const err = ficlone(dst_fd, src_fd);
                switch (err) {
                    .SUCCESS => {
                        try posix.fchmodFd(dst_fd, src_meta.mode);
                        try posix.setFdTimes(dst_fd, src_meta);
                        stats.entries_cloned += 1;
                        stats.bytes_logical += src_meta.size;
                    },
                    .XDEV => return CowError.CrossDeviceExdev,
                    .OPNOTSUPP, .INVAL => {
                        try posix.copyFileFallbackFromFds(src_fd, dst_fd, src_meta);
                        stats.entries_cloned += 1;
                        stats.fallback_copies += 1;
                        stats.bytes_logical += src_meta.size;
                    },
                    else => return posix.linuxErrnoToCowError(err),
                }
            },
            .other => continue,
        }
    }
}

pub fn cloneTreeAt(
    allocator: std.mem.Allocator,
    src_fd: posix.Fd,
    dst_parent_fd: posix.Fd,
    dst_base: []const u8,
    policy: *const CompiledPolicy,
) CowError!struct {
    backend: BackendUsed,
    entries_cloned: u64,
    entries_excluded: u64,
    bytes_logical: u64,
    fallback_copies: u64,
    duration_ms: u64,
} {
    const start_ms = posix.nowMs();
    var dst_base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dst_base_z = try posix.toCStr(&dst_base_buf, dst_base);

    const src_meta = try posix.statFd(src_fd);
    const dst_parent_meta = try posix.statFd(dst_parent_fd);
    if (src_meta.dev != dst_parent_meta.dev) return CowError.CrossDeviceExdev;

    if (try posix.existsAtNoFollow(dst_parent_fd, dst_base_z)) return CowError.IoFailed;

    const staging = try posix.createTempStagingDir(allocator, dst_parent_fd, ".work.tmp.");
    defer allocator.free(staging.name);
    var staging_active = true;
    var staging_fd_open = true;
    defer if (staging_fd_open) posix.closeFd(staging.fd);
    errdefer if (staging_active) {
        if (staging_fd_open) {
            posix.closeFd(staging.fd);
            staging_fd_open = false;
        }
        posix.removeEntryAt(dst_parent_fd, staging.name.ptr) catch {};
    };

    var stats: LinuxCloneStats = .{};
    try cloneDirRecursive(allocator, src_fd, staging.fd, "", policy, &stats);

    posix.closeFd(staging.fd);
    staging_fd_open = false;

    try posix.renameAt(dst_parent_fd, staging.name.ptr, dst_parent_fd, dst_base_z);
    staging_active = false;

    const dst_magic = queryFsMagic(dst_parent_fd) catch 0;
    const dst_cap = fsInfoFromMagic(dst_magic).cow_capability;
    const actual_backend = selectBackendUsed(stats.fallback_copies, dst_cap);

    const end_ms = posix.nowMs();
    return .{
        .backend = actual_backend,
        .entries_cloned = stats.entries_cloned,
        .entries_excluded = stats.entries_excluded,
        .bytes_logical = stats.bytes_logical,
        .fallback_copies = stats.fallback_copies,
        .duration_ms = end_ms -| start_ms,
    };
}

pub fn cloneTree(
    allocator: std.mem.Allocator,
    src: []const u8,
    dst: []const u8,
    policy: *const CompiledPolicy,
) CowError!struct {
    backend: BackendUsed,
    entries_cloned: u64,
    entries_excluded: u64,
    bytes_logical: u64,
    fallback_copies: u64,
    duration_ms: u64,
} {
    const parts = try posix.splitParentAndBase(dst);
    const src_fd = try posix.openDirPathNoFollow(src);
    defer posix.closeFd(src_fd);
    const dst_parent_fd = try posix.openDirPathNoFollow(parts.parent);
    defer posix.closeFd(dst_parent_fd);
    const res = try cloneTreeAt(allocator, src_fd, dst_parent_fd, parts.base, policy);
    return .{
        .backend = res.backend,
        .entries_cloned = res.entries_cloned,
        .entries_excluded = res.entries_excluded,
        .bytes_logical = res.bytes_logical,
        .fallback_copies = res.fallback_copies,
        .duration_ms = res.duration_ms,
    };
}
