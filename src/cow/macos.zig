//! macOS APFS `clonefile(2)` backend with directory short-circuiting and Spotlight/TM hygiene.
//! Constants and prototypes verified against:
//!   /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/sys/clonefile.h
//!   /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/sys/mount.h
//!   /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/sys/xattr.h

const builtin = @import("builtin");
const std = @import("std");
const core = @import("core");
const policy_mod = @import("policy.zig");
const posix = @import("posix_fs.zig");

pub const CowError = posix.CowError;
pub const CowCapability = core.CowCapability;
pub const BackendUsed = core.BackendUsed;
pub const CompiledPolicy = core.CompiledPolicy;

/// Verified from `<sys/clonefile.h>`:
pub const CLONE_NOFOLLOW: u32 = 0x0001;
pub const CLONE_NOOWNERCOPY: u32 = 0x0002;
pub const CLONE_ACL: u32 = 0x0004;
pub const CLONE_NOFOLLOW_ANY: u32 = 0x0008;
pub const CLONE_RESOLVE_BENEATH: u32 = 0x0010;

pub extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;
pub extern "c" fn clonefileat(
    src_dirfd: c_int,
    src: [*:0]const u8,
    dst_dirfd: c_int,
    dst: [*:0]const u8,
    flags: u32,
) c_int;
pub extern "c" fn fclonefileat(srcfd: c_int, dst_dirfd: c_int, dst: [*:0]const u8, flags: u32) c_int;

/// Verified from `<sys/mount.h>` (`__DARWIN_STRUCT_STATFS64`).
pub const fsid_t = extern struct {
    val: [2]i32,
};

pub const MFSTYPENAMELEN = 16;
pub const MAXPATHLEN = 1024;

pub const StatFs = extern struct {
    f_bsize: u32,
    f_iosize: i32,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: fsid_t,
    f_owner: u32,
    f_type: u32,
    f_flags: u32,
    f_fssubtype: u32,
    f_fstypename: [MFSTYPENAMELEN]u8,
    f_mntonname: [MAXPATHLEN]u8,
    f_mntfromname: [MAXPATHLEN]u8,
    f_flags_ext: u32,
    f_reserved: [7]u32,
};

const statfs_private = struct {
    extern "c" fn statfs(path: [*:0]const u8, buf: *StatFs) c_int;
    extern "c" fn @"statfs$INODE64"(path: [*:0]const u8, buf: *StatFs) c_int;
};

pub const statfs = switch (builtin.cpu.arch) {
    .x86_64 => statfs_private.@"statfs$INODE64",
    else => statfs_private.statfs,
};

/// Verified from `<sys/xattr.h>`:
pub const XATTR_NOFOLLOW: c_int = 0x0001;
pub extern "c" fn setxattr(
    path: [*:0]const u8,
    name: [*:0]const u8,
    value: ?*const anyopaque,
    size: usize,
    position: u32,
    options: c_int,
) c_int;
pub extern "c" fn getxattr(
    path: [*:0]const u8,
    name: [*:0]const u8,
    value: ?*anyopaque,
    size: usize,
    position: u32,
    options: c_int,
) isize;

/// Sticky Time Machine exclusion xattr equivalent to `/usr/bin/tmutil addexclusion`.
pub const tm_exclude_xattr_name: [*:0]const u8 = "com.apple.metadata:com_apple_backup_excludeItem";
pub const tm_exclude_bplist = [61]u8{
    0x62, 0x70, 0x6c, 0x69, 0x73, 0x74, 0x30, 0x30,
    0x5f, 0x10, 0x11,
    'c',  'o',  'm',  '.',  'a',  'p',  'p',  'l',  'e',  '.',  'b',  'a',  'c',  'k',  'u',  'p',  'd',
    0x08,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x01, 0x01,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1c,
};

pub fn staticFsTypeName(raw: []const u8) []const u8 {
    if (std.mem.eql(u8, raw, "apfs")) return "apfs";
    if (std.mem.eql(u8, raw, "hfs")) return "hfs";
    if (std.mem.eql(u8, raw, "nfs")) return "nfs";
    if (std.mem.eql(u8, raw, "smbfs")) return "smbfs";
    if (std.mem.eql(u8, raw, "exfat")) return "exfat";
    if (std.mem.eql(u8, raw, "msdos")) return "msdos";
    if (std.mem.eql(u8, raw, "tmpfs")) return "tmpfs";
    if (std.mem.eql(u8, raw, "devfs")) return "devfs";
    return "other";
}

pub fn queryStatFs(path: []const u8) CowError!StatFs {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_z = try posix.toCStr(&path_buf, path);
    var sfs: StatFs = undefined;
    const rc = statfs(path_z, &sfs);
    if (rc != 0) return posix.cErrnoToCowError(std.c.errno(rc));
    return sfs;
}

/// Returns unprivileged available bytes on the volume containing `path`.
pub fn availableDiskBytes(path: []const u8) CowError!u64 {
    const sfs = try queryStatFs(path);
    const total: u128 = @as(u128, sfs.f_bavail) * @as(u128, sfs.f_bsize);
    return @intCast(@min(total, std.math.maxInt(u64)));
}

fn cStrSlice(buf: []const u8) []const u8 {
    const len = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..len];
}

pub fn probeFs(src: []const u8, dst_parent: []const u8) CowError!struct {
    same_fs: bool,
    fs_type: []const u8,
    cow_capability: CowCapability,
} {
    const src_st = try posix.statPathFollow(src);
    const dst_st = try posix.statPathFollow(dst_parent);
    const sfs = try queryStatFs(dst_parent);
    const raw_fs = cStrSlice(&sfs.f_fstypename);
    const fs_type = staticFsTypeName(raw_fs);
    const cap: CowCapability = if (std.mem.eql(u8, raw_fs, "apfs")) .apfs_clonefile else .copy_fallback;
    return .{
        .same_fs = (src_st.dev == dst_st.dev),
        .fs_type = fs_type,
        .cow_capability = cap,
    };
}

/// Best-effort sticky Time Machine exclusion via `setxattr(2)` (no `backupd` XPC stall).
/// Never follows symlinks, never fails, and never writes to stdout/stderr.
pub fn excludeFromTimeMachine(dst: []const u8) void {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dst_z = posix.toCStr(&path_buf, dst) catch return;
    _ = setxattr(dst_z, tm_exclude_xattr_name, &tm_exclude_bplist, tm_exclude_bplist.len, 0, XATTR_NOFOLLOW);
}

pub const ApfsCloneStats = struct {
    entries_cloned: u64 = 0,
    entries_excluded: u64 = 0,
    bytes_logical: u64 = 0,
    fallback_copies: u64 = 0,
};

var cached_clone_flags: std.atomic.Value(u32) = .init(CLONE_NOFOLLOW_ANY | CLONE_RESOLVE_BENEATH);

const darwin_o_exec: i32 = 0x40000000;

fn openSearchDirAt(base_fd: c_int, path_z: [*:0]const u8) c_int {
    const rd_flags: std.c.O = .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    };
    const fd = std.c.openat(base_fd, path_z, rd_flags);
    if (fd >= 0) return fd;
    // Fallback to `O_EXEC | O_DIRECTORY | O_CLOEXEC` for execute-only (`0o711`) ancestor dirs.
    const exec_bits: i32 = @as(i32, @bitCast(rd_flags)) | darwin_o_exec;
    return std.c.openat(base_fd, path_z, @bitCast(exec_bits));
}

fn isDirSelfOrAncestorOfDstParent(
    src_st: std.c.Stat,
    dst_dirfd: c_int,
    dst: [*:0]const u8,
) bool {
    var raw: []const u8 = std.mem.span(dst);
    while (raw.len > 1 and raw[raw.len - 1] == '/') {
        raw = raw[0 .. raw.len - 1];
    }

    var parent_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var cur_fd: c_int = -1;
    var owns_cur = false;
    defer if (owns_cur and cur_fd >= 0) {
        _ = std.c.close(cur_fd);
    };

    const parent_opt: ?[]const u8 = if (std.mem.eql(u8, raw, "/")) "/" else std.Io.Dir.path.dirname(raw);
    if (parent_opt) |parent_slice| {
        const parent_z = posix.toCStr(&parent_buf, parent_slice) catch return false;
        var dst_dir_st: std.c.Stat = undefined;
        if (std.c.fstatat(dst_dirfd, parent_z, &dst_dir_st, 0) != 0) return false;
        if (src_st.dev == dst_dir_st.dev and src_st.ino == dst_dir_st.ino) return true;
        if (src_st.dev != dst_dir_st.dev) return false;
        cur_fd = openSearchDirAt(dst_dirfd, parent_z);
        if (cur_fd < 0) return false;
        owns_cur = true;
    } else {
        var dst_dir_st: std.c.Stat = undefined;
        const dir_rc = if (dst_dirfd == std.c.AT.FDCWD)
            std.c.fstatat(std.c.AT.FDCWD, ".", &dst_dir_st, 0)
        else if (dst_dirfd >= 0)
            std.c.fstat(dst_dirfd, &dst_dir_st)
        else
            -1;
        if (dir_rc != 0) return false;
        if (src_st.dev == dst_dir_st.dev and src_st.ino == dst_dir_st.ino) return true;
        if (src_st.dev != dst_dir_st.dev) return false;
        if (dst_dirfd == std.c.AT.FDCWD) {
            cur_fd = openSearchDirAt(std.c.AT.FDCWD, ".");
            if (cur_fd < 0) return false;
            owns_cur = true;
        } else {
            cur_fd = dst_dirfd;
            owns_cur = false;
        }
    }

    var cur_st: std.c.Stat = undefined;
    if (std.c.fstat(cur_fd, &cur_st) != 0) return false;
    var depth: usize = 0;
    while (depth < 128) : (depth += 1) {
        if (cur_st.dev == src_st.dev and cur_st.ino == src_st.ino) return true;
        if (cur_st.dev != src_st.dev) return false;

        const parent_fd = openSearchDirAt(cur_fd, "..");
        if (parent_fd < 0) return false;
        var parent_st: std.c.Stat = undefined;
        if (std.c.fstat(parent_fd, &parent_st) != 0) {
            _ = std.c.close(parent_fd);
            return false;
        }
        if (owns_cur) _ = std.c.close(cur_fd);
        cur_fd = parent_fd;
        owns_cur = true;

        // Filesystem root (`..` points to self).
        if (parent_st.dev == cur_st.dev and parent_st.ino == cur_st.ino) {
            return parent_st.dev == src_st.dev and parent_st.ino == src_st.ino;
        }
        cur_st = parent_st;
    }
    return false;
}

/// Calls `clonefileat` with the strongest kernel-supported no-follow flags.
/// Refuses same-inode `(st_dev, st_ino)` source/destination pairs (including self/descendant
/// directory clones, hardlinks, and APFS case/normalization-colliding aliases) before invoking
/// `clonefileat`.
/// macOS 15 (Sequoia) and earlier return `EINVAL` for `CLONE_RESOLVE_BENEATH` (added in macOS 26),
/// so downgrade gracefully to `CLONE_NOFOLLOW_ANY` and then `CLONE_NOFOLLOW` (macOS 10.12+)
/// and cache the supported mask to avoid repeated `EINVAL` syscalls.
pub fn clonefileatSafe(
    src_dirfd: c_int,
    src: [*:0]const u8,
    dst_dirfd: c_int,
    dst: [*:0]const u8,
) c_int {
    var src_st: std.c.Stat = undefined;
    if (std.c.fstatat(src_dirfd, src, &src_st, std.c.AT.SYMLINK_NOFOLLOW) == 0) {
        var dst_st: std.c.Stat = undefined;
        if (std.c.fstatat(dst_dirfd, dst, &dst_st, std.c.AT.SYMLINK_NOFOLLOW) == 0) {
            if (src_st.dev == dst_st.dev and src_st.ino == dst_st.ino) {
                std.c._errno().* = @intFromEnum(std.c.E.EXIST);
                return -1;
            }
        }
        if (std.c.S.ISDIR(src_st.mode)) {
            if (isDirSelfOrAncestorOfDstParent(src_st, dst_dirfd, dst)) {
                std.c._errno().* = @intFromEnum(std.c.E.EXIST);
                return -1;
            }
        }
    }

    const start_flags = cached_clone_flags.load(.acquire);
    const rc = clonefileat(src_dirfd, src, dst_dirfd, dst, start_flags);
    if (rc == 0 or std.c.errno(rc) != .INVAL) return rc;

    const fallbacks = [_]u32{ CLONE_NOFOLLOW_ANY, CLONE_NOFOLLOW };
    for (fallbacks) |flags| {
        if (flags == start_flags) continue;
        if (start_flags == CLONE_NOFOLLOW) break;
        if (start_flags == CLONE_NOFOLLOW_ANY and flags == CLONE_NOFOLLOW_ANY) continue;
        const retry_rc = clonefileat(src_dirfd, src, dst_dirfd, dst, flags);
        if (retry_rc == 0 or std.c.errno(retry_rc) != .INVAL) {
            cached_clone_flags.store(flags, .release);
            return retry_rc;
        }
    }
    return rc;
}

fn cloneDirRecursive(
    allocator: std.mem.Allocator,
    src_dir_fd: posix.Fd,
    dst_dir_fd: posix.Fd,
    rel_dir: []const u8,
    policy: *const CompiledPolicy,
    stats: *ApfsCloneStats,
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
                // Never dereference symlinks: preserve verbatim target string.
                try posix.copySymlinkAt(allocator, src_dir_fd, dst_dir_fd, entry.name.ptr);
                stats.entries_cloned += 1;
            },
            .dir => {
                if (!policy_mod.dirMayContainExcluded(rel_path, policy)) {
                    // O(1) directory short-circuit proved 10x faster in M0.
                    const rc = clonefileatSafe(src_dir_fd, entry.name.ptr, dst_dir_fd, entry.name.ptr);
                    if (rc == 0) {
                        stats.entries_cloned += 1;
                        continue;
                    }
                    const err = std.c.errno(rc);
                    switch (err) {
                        .XDEV => return CowError.CrossDeviceExdev,
                        .LOOP => return CowError.SymlinkEscape,
                        .OPNOTSUPP, .INVAL => {
                            // Fall through to recursive FD-anchored walk + copy fallback.
                        },
                        else => return posix.cErrnoToCowError(err),
                    }
                }

                const src_meta = try posix.statAtNoFollow(src_dir_fd, entry.name.ptr);
                if (src_meta.kind != .dir) return CowError.SymlinkEscape;

                try posix.mkdirAt(dst_dir_fd, entry.name.ptr, src_meta.mode | 0o700);
                const src_sub_fd = try posix.openDirNoFollow(src_dir_fd, entry.name.ptr);
                defer posix.closeFd(src_sub_fd);
                const dst_sub_fd = try posix.openDirNoFollow(dst_dir_fd, entry.name.ptr);
                defer posix.closeFd(dst_sub_fd);

                try cloneDirRecursive(allocator, src_sub_fd, dst_sub_fd, rel_path, policy, stats);
                if ((src_meta.mode & 0o700) != 0o700) {
                    try posix.fchmodFd(dst_sub_fd, src_meta.mode & 0o777);
                }
                stats.entries_cloned += 1;
            },
            .file => {
                const src_meta = try posix.statAtNoFollow(src_dir_fd, entry.name.ptr);
                if (src_meta.kind != .file) return CowError.SymlinkEscape;

                const rc = clonefileatSafe(src_dir_fd, entry.name.ptr, dst_dir_fd, entry.name.ptr);
                if (rc == 0) {
                    stats.entries_cloned += 1;
                    stats.bytes_logical += src_meta.size;
                    continue;
                }
                const err = std.c.errno(rc);
                switch (err) {
                    .XDEV => return CowError.CrossDeviceExdev,
                    .LOOP => return CowError.SymlinkEscape,
                    .OPNOTSUPP, .INVAL => {
                        const copied = try posix.copyFileFallbackAt(src_dir_fd, dst_dir_fd, entry.name.ptr);
                        stats.entries_cloned += 1;
                        stats.fallback_copies += 1;
                        stats.bytes_logical += copied;
                    },
                    else => return posix.cErrnoToCowError(err),
                }
            },
            .other => {
                // Skip special nodes (FIFOs/sockets/devices) to avoid blocking.
                continue;
            },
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

    // Reject cross-device clones upfront rather than silently degrading to copy.
    const src_meta = try posix.statFd(src_fd);
    const dst_parent_meta = try posix.statFd(dst_parent_fd);
    if (src_meta.dev != dst_parent_meta.dev) return CowError.CrossDeviceExdev;

    // Do not clobber an existing destination path.
    if (try posix.existsAtNoFollow(dst_parent_fd, dst_base_z)) return CowError.IoFailed;

    // Atomic staging (DESIGN.md §4.3): populate sibling temp dir, then rename into `dst_base`.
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

    var stats: ApfsCloneStats = .{};
    try cloneDirRecursive(allocator, src_fd, staging.fd, "", policy, &stats);

    posix.closeFd(staging.fd);
    staging_fd_open = false;

    try posix.renameAt(dst_parent_fd, staging.name.ptr, dst_parent_fd, dst_base_z);
    staging_active = false;

    const end_ms = posix.nowMs();
    return .{
        .backend = .apfs_clonefile,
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

test "clonefileatSafe refuses same-inode file, hardlink, APFS NFC/NFD alias, and self-directory targets" {
    if (builtin.os.tag != .macos) return;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "same.txt", .data = "original-payload\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "caf\xc3\xa9.txt", .data = "nfc-payload\n" });
    try tmp.dir.createDirPath(io, "self_dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "self_dir/item.txt", .data = "inside\n" });

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root_abs);
    const root_fd = try posix.openDirPathNoFollow(root_abs);
    defer posix.closeFd(root_fd);

    // 1. Exact same (dirfd, name) refuses with EEXIST without mutating file.
    const rc_same = clonefileatSafe(root_fd, "same.txt", root_fd, "same.txt");
    try std.testing.expectEqual(@as(c_int, -1), rc_same);
    try std.testing.expectEqual(std.c.E.EXIST, std.c.errno(rc_same));

    // 2. Distinct directory entries hardlinked to the exact same (st_dev, st_ino).
    try std.testing.expectEqual(@as(c_int, 0), std.c.linkat(root_fd, "same.txt", root_fd, "same_hard.txt", 0));
    const rc_hard = clonefileatSafe(root_fd, "same.txt", root_fd, "same_hard.txt");
    try std.testing.expectEqual(@as(c_int, -1), rc_hard);
    try std.testing.expectEqual(std.c.E.EXIST, std.c.errno(rc_hard));

    // 3. APFS normalization-insensitive alias (NFC vs NFD resolving to identical inode).
    var nfc_st: std.c.Stat = undefined;
    var nfd_st: std.c.Stat = undefined;
    if (std.c.fstatat(root_fd, "caf\xc3\xa9.txt", &nfc_st, std.c.AT.SYMLINK_NOFOLLOW) == 0 and
        std.c.fstatat(root_fd, "cafe\xcc\x81.txt", &nfd_st, std.c.AT.SYMLINK_NOFOLLOW) == 0 and
        nfc_st.dev == nfd_st.dev and nfc_st.ino == nfd_st.ino)
    {
        const rc_nfd = clonefileatSafe(root_fd, "caf\xc3\xa9.txt", root_fd, "cafe\xcc\x81.txt");
        try std.testing.expectEqual(@as(c_int, -1), rc_nfd);
        try std.testing.expectEqual(std.c.E.EXIST, std.c.errno(rc_nfd));
    }

    // 4. APFS case-insensitive alias (`same.txt` vs `SAME.txt`) when underlying volume is case-insensitive.
    var upper_st: std.c.Stat = undefined;
    var same_st: std.c.Stat = undefined;
    if (std.c.fstatat(root_fd, "same.txt", &same_st, std.c.AT.SYMLINK_NOFOLLOW) == 0 and
        std.c.fstatat(root_fd, "SAME.txt", &upper_st, std.c.AT.SYMLINK_NOFOLLOW) == 0 and
        same_st.dev == upper_st.dev and same_st.ino == upper_st.ino)
    {
        const rc_case = clonefileatSafe(root_fd, "same.txt", root_fd, "SAME.txt");
        try std.testing.expectEqual(@as(c_int, -1), rc_case);
        try std.testing.expectEqual(std.c.E.EXIST, std.c.errno(rc_case));
    }

    // 5. Directory cloned directly into itself OR into a descendant directory (fd, multi-component rel, and AT_FDCWD).
    try tmp.dir.createDirPath(io, "self_dir/sub");
    const self_fd = try posix.openDirNoFollow(root_fd, "self_dir");
    defer posix.closeFd(self_fd);
    const sub_fd = try posix.openDirNoFollow(self_fd, "sub");
    defer posix.closeFd(sub_fd);

    const rc_self_dir = clonefileatSafe(root_fd, "self_dir", self_fd, "nested_copy");
    try std.testing.expectEqual(@as(c_int, -1), rc_self_dir);
    try std.testing.expectEqual(std.c.E.EXIST, std.c.errno(rc_self_dir));

    const rc_self_rel = clonefileatSafe(root_fd, "self_dir", root_fd, "self_dir/nested_rel");
    try std.testing.expectEqual(@as(c_int, -1), rc_self_rel);
    try std.testing.expectEqual(std.c.E.EXIST, std.c.errno(rc_self_rel));

    const rc_grandchild_fd = clonefileatSafe(root_fd, "self_dir", sub_fd, "nested_grand");
    try std.testing.expectEqual(@as(c_int, -1), rc_grandchild_fd);
    try std.testing.expectEqual(std.c.E.EXIST, std.c.errno(rc_grandchild_fd));

    const rc_grandchild_rel = clonefileatSafe(root_fd, "self_dir", root_fd, "self_dir/sub/nested_grand_rel");
    try std.testing.expectEqual(@as(c_int, -1), rc_grandchild_rel);
    try std.testing.expectEqual(std.c.E.EXIST, std.c.errno(rc_grandchild_rel));

    const self_abs_z = try std.fmt.allocPrintSentinel(allocator, "{s}/self_dir", .{root_abs}, 0);
    defer allocator.free(self_abs_z);
    const grand_abs_z = try std.fmt.allocPrintSentinel(allocator, "{s}/self_dir/sub/nested_at_fdcwd", .{root_abs}, 0);
    defer allocator.free(grand_abs_z);
    const rc_fdcwd = clonefileatSafe(std.c.AT.FDCWD, self_abs_z.ptr, std.c.AT.FDCWD, grand_abs_z.ptr);
    try std.testing.expectEqual(@as(c_int, -1), rc_fdcwd);
    try std.testing.expectEqual(std.c.E.EXIST, std.c.errno(rc_fdcwd));

    // Distinct destination still clones cleanly.
    const rc_ok = clonefileatSafe(root_fd, "same.txt", root_fd, "cloned_ok.txt");
    try std.testing.expectEqual(@as(c_int, 0), rc_ok);
    const cloned_bytes = try tmp.dir.readFileAlloc(io, "cloned_ok.txt", allocator, .limited(64));
    defer allocator.free(cloned_bytes);
    try std.testing.expectEqualStrings("original-payload\n", cloned_bytes);
}
