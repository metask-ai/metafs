//! Shared FD-anchored POSIX filesystem helpers for macOS (libc) and Linux (syscalls).
//! All path traversal and deletion operations anchor in directory FDs with `O_NOFOLLOW`
//! to eliminate TOCTOU symlink escape races.

const builtin = @import("builtin");
const std = @import("std");
const core = @import("core");

pub const CowError = error{
    CrossDeviceExdev,
    UnsupportedCapability,
    SymlinkEscape,
    NotFound,
    IoFailed,
    OutOfMemory,
};

pub const is_linux = builtin.os.tag == .linux;
pub const is_macos = builtin.os.tag == .macos;

pub const Fd = if (is_linux) std.os.linux.fd_t else std.c.fd_t;
pub const invalid_fd: Fd = -1;

pub const FileKind = enum {
    file,
    dir,
    symlink,
    other,
};

pub const FileMeta = struct {
    dev: u64,
    ino: u64,
    mode: u32,
    size: u64,
    atime_sec: i64,
    atime_nsec: i64,
    mtime_sec: i64,
    mtime_nsec: i64,
    kind: FileKind,
};

pub const ParentAndBase = struct {
    parent: []const u8,
    base: []const u8,
};

pub const TempDir = struct {
    name: [:0]u8,
    fd: Fd,
};

pub const StagedCloneReport = struct {
    backend: core.BackendUsed,
    entries_cloned: u64,
    entries_excluded: u64,
    bytes_logical: u64,
    fallback_copies: u64,
    duration_ms: u64,
};

fn errnoVal() std.c.E {
    return std.c.errno(-1);
}

pub fn cErrnoToCowError(err: std.c.E) CowError {
    return switch (err) {
        .XDEV => CowError.CrossDeviceExdev,
        .OPNOTSUPP => CowError.UnsupportedCapability,
        .LOOP, .NOTDIR => CowError.SymlinkEscape,
        .NOENT => CowError.NotFound,
        .NOMEM => CowError.OutOfMemory,
        else => CowError.IoFailed,
    };
}

pub fn linuxErrnoToCowError(err: std.os.linux.E) CowError {
    return switch (err) {
        .XDEV => CowError.CrossDeviceExdev,
        .OPNOTSUPP => CowError.UnsupportedCapability,
        .LOOP, .NOTDIR => CowError.SymlinkEscape,
        .NOENT => CowError.NotFound,
        .NOMEM => CowError.OutOfMemory,
        else => CowError.IoFailed,
    };
}

pub fn closeFd(fd: Fd) void {
    if (fd == invalid_fd) return;
    if (is_linux) {
        _ = std.os.linux.close(fd);
    } else {
        _ = std.c.close(fd);
    }
}

pub fn validateNoNul(s: []const u8) CowError!void {
    if (std.mem.indexOfScalar(u8, s, 0) != null) return CowError.SymlinkEscape;
}

pub fn toCStr(buf: []u8, s: []const u8) CowError![*:0]const u8 {
    try validateNoNul(s);
    if (s.len + 1 > buf.len) return CowError.IoFailed;
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0].ptr;
}

pub fn splitParentAndBase(path: []const u8) CowError!ParentAndBase {
    var trimmed = path;
    while (trimmed.len > 1 and trimmed[trimmed.len - 1] == '/') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "/")) return CowError.IoFailed;
    try validateNoNul(trimmed);

    if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |idx| {
        const parent = if (idx == 0) "/" else trimmed[0..idx];
        const base = trimmed[idx + 1 ..];
        if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) {
            return CowError.IoFailed;
        }
        return .{ .parent = parent, .base = base };
    }
    if (std.mem.eql(u8, trimmed, ".") or std.mem.eql(u8, trimmed, "..")) {
        return CowError.IoFailed;
    }
    return .{ .parent = ".", .base = trimmed };
}

pub fn joinRelPath(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) CowError![]u8 {
    if (prefix.len == 0) {
        return allocator.dupe(u8, name) catch return CowError.OutOfMemory;
    }
    const out = allocator.alloc(u8, prefix.len + 1 + name.len) catch return CowError.OutOfMemory;
    @memcpy(out[0..prefix.len], prefix);
    out[prefix.len] = '/';
    @memcpy(out[prefix.len + 1 ..], name);
    return out;
}

pub fn randomBytes(buf: []u8) void {
    if (is_linux) {
        var filled: usize = 0;
        while (filled < buf.len) {
            const rc = std.os.linux.getrandom(buf[filled..].ptr, buf.len - filled, 0);
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) {
                var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
                _ = std.os.linux.clock_gettime(.REALTIME, &ts);
                const seed: u64 = @bitCast(@as(i64, @intCast(ts.sec)) ^ @as(i64, @intCast(ts.nsec)));
                var prng = std.Random.DefaultPrng.init(seed);
                prng.fill(buf[filled..]);
                return;
            }
            filled += rc;
        }
    } else {
        std.c.arc4random_buf(buf.ptr, buf.len);
    }
}

pub fn nowMs() u64 {
    if (is_linux) {
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        if (std.os.linux.errno(std.os.linux.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) return 0;
        const sec_ms: u64 = if (ts.sec > 0) @intCast(@as(i64, @intCast(ts.sec)) * 1000) else 0;
        const nsec_ms: u64 = if (ts.nsec > 0) @intCast(@divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000)) else 0;
        return sec_ms + nsec_ms;
    } else {
        var ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
        if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
        const sec_ms: u64 = if (ts.sec > 0) @intCast(@as(i64, ts.sec) * 1000) else 0;
        const nsec_ms: u64 = if (ts.nsec > 0) @intCast(@divTrunc(@as(i64, ts.nsec), 1_000_000)) else 0;
        return sec_ms + nsec_ms;
    }
}

pub fn openDirPathNoFollow(path: []const u8) CowError!Fd {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_z = try toCStr(&path_buf, path);
    if (is_linux) {
        const flags: std.os.linux.O = .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.os.linux.openat(std.os.linux.AT.FDCWD, path_z, flags, 0);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return linuxErrnoToCowError(err);
        return @intCast(rc);
    } else {
        const flags: std.c.O = .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.c.openat(std.c.AT.FDCWD, path_z, flags);
        if (rc < 0) return cErrnoToCowError(std.c.errno(rc));
        return rc;
    }
}

/// Enforces that FD-anchored `*At` operations receive strictly a single relative path
/// component (non-empty, not `.` or `..`, zero `/`).
fn validateSingleComponentName(name_z: [*:0]const u8) CowError!void {
    const name = std.mem.span(name_z);
    if (name.len == 0 or
        std.mem.eql(u8, name, ".") or
        std.mem.eql(u8, name, "..") or
        std.mem.indexOfScalar(u8, name, '/') != null)
    {
        return CowError.SymlinkEscape;
    }
}

pub fn openDirNoFollow(parent_fd: Fd, name_z: [*:0]const u8) CowError!Fd {
    try validateSingleComponentName(name_z);
    std.debug.assert(parent_fd >= 0);
    if (is_linux) {
        const flags: std.os.linux.O = .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.os.linux.openat(parent_fd, name_z, flags, 0);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return linuxErrnoToCowError(err);
        return @intCast(rc);
    } else {
        const flags: std.c.O = .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.c.openat(parent_fd, name_z, flags);
        if (rc < 0) return cErrnoToCowError(std.c.errno(rc));
        return rc;
    }
}

pub fn openFileReadNoFollow(parent_fd: Fd, name_z: [*:0]const u8) CowError!Fd {
    try validateSingleComponentName(name_z);
    std.debug.assert(parent_fd >= 0);
    if (is_linux) {
        const flags: std.os.linux.O = .{
            .ACCMODE = .RDONLY,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.os.linux.openat(parent_fd, name_z, flags, 0);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return linuxErrnoToCowError(err);
        return @intCast(rc);
    } else {
        const flags: std.c.O = .{
            .ACCMODE = .RDONLY,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.c.openat(parent_fd, name_z, flags);
        if (rc < 0) return cErrnoToCowError(std.c.errno(rc));
        return rc;
    }
}

pub fn createFileExclNoFollow(parent_fd: Fd, name_z: [*:0]const u8, mode: u32) CowError!Fd {
    try validateSingleComponentName(name_z);
    std.debug.assert(parent_fd >= 0);
    // Strip setuid/setgid bits matching APFS clonefile(2) hygiene.
    const safe_mode: u32 = mode & 0o1777;
    if (is_linux) {
        const flags: std.os.linux.O = .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.os.linux.openat(parent_fd, name_z, flags, safe_mode);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return linuxErrnoToCowError(err);
        return @intCast(rc);
    } else {
        const flags: std.c.O = .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.c.openat(parent_fd, name_z, flags, @as(std.c.mode_t, @intCast(safe_mode)));
        if (rc < 0) return cErrnoToCowError(std.c.errno(rc));
        return rc;
    }
}

fn kindFromMode(mode: u32) FileKind {
    if (is_linux) {
        if (std.os.linux.S.ISDIR(mode)) return .dir;
        if (std.os.linux.S.ISLNK(mode)) return .symlink;
        if (std.os.linux.S.ISREG(mode)) return .file;
        return .other;
    } else {
        if (std.c.S.ISDIR(@intCast(mode))) return .dir;
        if (std.c.S.ISLNK(@intCast(mode))) return .symlink;
        if (std.c.S.ISREG(@intCast(mode))) return .file;
        return .other;
    }
}

fn kindFromDirentType(dt: u8) ?FileKind {
    if (is_linux) {
        return switch (dt) {
            std.os.linux.DT.DIR => .dir,
            std.os.linux.DT.LNK => .symlink,
            std.os.linux.DT.REG => .file,
            std.os.linux.DT.UNKNOWN => null,
            else => .other,
        };
    } else {
        return switch (dt) {
            std.c.DT.DIR => .dir,
            std.c.DT.LNK => .symlink,
            std.c.DT.REG => .file,
            std.c.DT.UNKNOWN => null,
            else => .other,
        };
    }
}

fn metaFromDarwinStat(st: std.c.Stat) FileMeta {
    const mode: u32 = @intCast(st.mode);
    const at = st.atime();
    const mt = st.mtime();
    return .{
        .dev = @as(u64, @bitCast(@as(i64, st.dev))),
        .ino = @intCast(st.ino),
        .mode = mode,
        .size = if (st.size > 0) @intCast(st.size) else 0,
        .atime_sec = @intCast(at.sec),
        .atime_nsec = @intCast(at.nsec),
        .mtime_sec = @intCast(mt.sec),
        .mtime_nsec = @intCast(mt.nsec),
        .kind = kindFromMode(mode),
    };
}

fn metaFromLinuxStatx(sx: std.os.linux.Statx) FileMeta {
    const mode: u32 = @intCast(sx.mode);
    const dev: u64 = (@as(u64, sx.dev_major) << 32) | @as(u64, sx.dev_minor);
    return .{
        .dev = dev,
        .ino = sx.ino,
        .mode = mode,
        .size = sx.size,
        .atime_sec = sx.atime.sec,
        .atime_nsec = @intCast(sx.atime.nsec),
        .mtime_sec = sx.mtime.sec,
        .mtime_nsec = @intCast(sx.mtime.nsec),
        .kind = kindFromMode(mode),
    };
}

const linux_basic_statx_mask: std.os.linux.STATX = .{
    .TYPE = true,
    .MODE = true,
    .INO = true,
    .SIZE = true,
    .ATIME = true,
    .MTIME = true,
};

pub fn statAtNoFollow(dir_fd: Fd, name_z: [*:0]const u8) CowError!FileMeta {
    if (is_linux) {
        var sx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(dir_fd, name_z, std.os.linux.AT.SYMLINK_NOFOLLOW, linux_basic_statx_mask, &sx);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return linuxErrnoToCowError(err);
        return metaFromLinuxStatx(sx);
    } else {
        var st: std.c.Stat = undefined;
        const rc = std.c.fstatat(dir_fd, name_z, &st, std.c.AT.SYMLINK_NOFOLLOW);
        if (rc != 0) return cErrnoToCowError(std.c.errno(rc));
        return metaFromDarwinStat(st);
    }
}

pub fn statFd(fd: Fd) CowError!FileMeta {
    if (is_linux) {
        var sx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, linux_basic_statx_mask, &sx);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return linuxErrnoToCowError(err);
        return metaFromLinuxStatx(sx);
    } else {
        var st: std.c.Stat = undefined;
        const rc = std.c.fstat(fd, &st);
        if (rc != 0) return cErrnoToCowError(std.c.errno(rc));
        return metaFromDarwinStat(st);
    }
}

pub fn statPathFollow(path: []const u8) CowError!FileMeta {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_z = try toCStr(&path_buf, path);
    if (is_linux) {
        var sx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, path_z, 0, linux_basic_statx_mask, &sx);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return linuxErrnoToCowError(err);
        return metaFromLinuxStatx(sx);
    } else {
        var st: std.c.Stat = undefined;
        const rc = std.c.fstatat(std.c.AT.FDCWD, path_z, &st, 0);
        if (rc != 0) return cErrnoToCowError(std.c.errno(rc));
        return metaFromDarwinStat(st);
    }
}

pub fn existsAtNoFollow(dir_fd: Fd, name_z: [*:0]const u8) CowError!bool {
    _ = statAtNoFollow(dir_fd, name_z) catch |err| switch (err) {
        CowError.NotFound => return false,
        else => return err,
    };
    return true;
}

pub fn mkdirAt(parent_fd: Fd, name_z: [*:0]const u8, mode: u32) CowError!void {
    try validateSingleComponentName(name_z);
    std.debug.assert(parent_fd >= 0);
    const safe_mode: u32 = mode & 0o1777;
    if (is_linux) {
        const rc = std.os.linux.mkdirat(parent_fd, name_z, safe_mode);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return linuxErrnoToCowError(err);
    } else {
        const rc = std.c.mkdirat(parent_fd, name_z, @intCast(safe_mode));
        if (rc != 0) return cErrnoToCowError(std.c.errno(rc));
    }
}

pub fn renameAt(old_dir_fd: Fd, old_name_z: [*:0]const u8, new_dir_fd: Fd, new_name_z: [*:0]const u8) CowError!void {
    if (is_linux) {
        const rc = std.os.linux.renameat(old_dir_fd, old_name_z, new_dir_fd, new_name_z);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return linuxErrnoToCowError(err);
    } else {
        const rc = std.c.renameat(old_dir_fd, old_name_z, new_dir_fd, new_name_z);
        if (rc != 0) return cErrnoToCowError(std.c.errno(rc));
    }
}

pub fn unlinkAt(dir_fd: Fd, name_z: [*:0]const u8, is_dir: bool) CowError!void {
    try validateSingleComponentName(name_z);
    std.debug.assert(dir_fd >= 0);
    if (is_linux) {
        const flags: u32 = if (is_dir) std.os.linux.AT.REMOVEDIR else 0;
        const rc = std.os.linux.unlinkat(dir_fd, name_z, flags);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return linuxErrnoToCowError(err);
    } else {
        const flags: c_uint = if (is_dir) std.c.AT.REMOVEDIR else 0;
        const rc = std.c.unlinkat(dir_fd, name_z, flags);
        if (rc != 0) return cErrnoToCowError(std.c.errno(rc));
    }
}

pub fn symLinkAt(target_z: [*:0]const u8, dst_dir_fd: Fd, name_z: [*:0]const u8) CowError!void {
    try validateSingleComponentName(name_z);
    std.debug.assert(dst_dir_fd >= 0);
    if (is_linux) {
        const rc = std.os.linux.symlinkat(target_z, dst_dir_fd, name_z);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return linuxErrnoToCowError(err);
    } else {
        const rc = std.c.symlinkat(target_z, dst_dir_fd, name_z);
        if (rc != 0) return cErrnoToCowError(std.c.errno(rc));
    }
}

pub fn readLinkAtAlloc(allocator: std.mem.Allocator, dir_fd: Fd, name_z: [*:0]const u8) CowError![:0]u8 {
    var cap: usize = 1024;
    while (cap <= 64 * 1024) : (cap *= 2) {
        const buf = allocator.alloc(u8, cap) catch return CowError.OutOfMemory;
        errdefer allocator.free(buf);

        const len: usize = if (is_linux) blk: {
            const rc = std.os.linux.readlinkat(dir_fd, name_z, buf.ptr, cap - 1);
            const err = std.os.linux.errno(rc);
            if (err != .SUCCESS) return linuxErrnoToCowError(err);
            break :blk rc;
        } else blk: {
            const rc = std.c.readlinkat(dir_fd, name_z, buf.ptr, cap - 1);
            if (rc < 0) return cErrnoToCowError(std.c.errno(rc));
            break :blk @intCast(rc);
        };

        if (len < cap - 1) {
            const out = allocator.allocSentinel(u8, len, 0) catch return CowError.OutOfMemory;
            @memcpy(out[0..len], buf[0..len]);
            allocator.free(buf);
            return out;
        }
        allocator.free(buf);
    }
    return CowError.IoFailed;
}

pub fn copySymlinkAt(allocator: std.mem.Allocator, src_dir_fd: Fd, dst_dir_fd: Fd, name_z: [*:0]const u8) CowError!void {
    const target_z = try readLinkAtAlloc(allocator, src_dir_fd, name_z);
    defer allocator.free(target_z);
    try symLinkAt(target_z.ptr, dst_dir_fd, name_z);
}

pub fn fchmodFd(fd: Fd, mode: u32) CowError!void {
    const safe_mode: u32 = mode & 0o1777;
    if (is_linux) {
        const rc = std.os.linux.fchmod(fd, safe_mode);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return linuxErrnoToCowError(err);
    } else {
        const rc = std.c.fchmod(fd, @intCast(safe_mode));
        if (rc != 0) return cErrnoToCowError(std.c.errno(rc));
    }
}

pub fn setFdTimes(fd: Fd, meta: FileMeta) CowError!void {
    if (is_linux) {
        const times: [2]std.os.linux.timespec = .{
            .{ .sec = @intCast(meta.atime_sec), .nsec = @intCast(meta.atime_nsec) },
            .{ .sec = @intCast(meta.mtime_sec), .nsec = @intCast(meta.mtime_nsec) },
        };
        const rc = std.os.linux.utimensat(fd, null, &times, 0);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return linuxErrnoToCowError(err);
    } else {
        const times: [2]std.c.timespec = .{
            .{ .sec = @intCast(meta.atime_sec), .nsec = @intCast(meta.atime_nsec) },
            .{ .sec = @intCast(meta.mtime_sec), .nsec = @intCast(meta.mtime_nsec) },
        };
        const rc = std.c.futimens(fd, &times);
        if (rc != 0) return cErrnoToCowError(std.c.errno(rc));
    }
}

pub fn setPathTimesNoFollow(dir_fd: Fd, name_z: [*:0]const u8, meta: FileMeta) CowError!void {
    if (is_linux) {
        const times: [2]std.os.linux.timespec = .{
            .{ .sec = @intCast(meta.atime_sec), .nsec = @intCast(meta.atime_nsec) },
            .{ .sec = @intCast(meta.mtime_sec), .nsec = @intCast(meta.mtime_nsec) },
        };
        const rc = std.os.linux.utimensat(dir_fd, name_z, &times, std.os.linux.AT.SYMLINK_NOFOLLOW);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return linuxErrnoToCowError(err);
    } else {
        const times: [2]std.c.timespec = .{
            .{ .sec = @intCast(meta.atime_sec), .nsec = @intCast(meta.atime_nsec) },
            .{ .sec = @intCast(meta.mtime_sec), .nsec = @intCast(meta.mtime_nsec) },
        };
        const rc = std.c.utimensat(dir_fd, name_z, &times, std.c.AT.SYMLINK_NOFOLLOW);
        if (rc != 0) return cErrnoToCowError(std.c.errno(rc));
    }
}

pub fn copyFileDataFd(src_fd: Fd, dst_fd: Fd) CowError!void {
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n_read: usize = if (is_linux) blk: {
            const rc = std.os.linux.read(src_fd, &buf, buf.len);
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return linuxErrnoToCowError(err);
            break :blk rc;
        } else blk: {
            const rc = std.c.read(src_fd, &buf, buf.len);
            if (rc < 0) {
                const err = std.c.errno(rc);
                if (err == .INTR) continue;
                return cErrnoToCowError(err);
            }
            break :blk @intCast(rc);
        };
        if (n_read == 0) break;

        var written: usize = 0;
        while (written < n_read) {
            const n_wr: usize = if (is_linux) blk: {
                const rc = std.os.linux.write(dst_fd, buf[written..n_read].ptr, n_read - written);
                const err = std.os.linux.errno(rc);
                if (err == .INTR) continue;
                if (err != .SUCCESS) return linuxErrnoToCowError(err);
                break :blk rc;
            } else blk: {
                const rc = std.c.write(dst_fd, buf[written..n_read].ptr, n_read - written);
                if (rc < 0) {
                    const err = std.c.errno(rc);
                    if (err == .INTR) continue;
                    return cErrnoToCowError(err);
                }
                break :blk @intCast(rc);
            };
            written += n_wr;
        }
    }
}

pub fn copyFileFallbackFromFds(src_fd: Fd, dst_fd: Fd, meta: FileMeta) CowError!void {
    try copyFileDataFd(src_fd, dst_fd);
    try fchmodFd(dst_fd, meta.mode);
    try setFdTimes(dst_fd, meta);
}

pub fn copyFileFallbackAt(src_dir_fd: Fd, dst_dir_fd: Fd, name_z: [*:0]const u8) CowError!u64 {
    const src_fd = try openFileReadNoFollow(src_dir_fd, name_z);
    defer closeFd(src_fd);

    const meta = try statFd(src_fd);
    if (meta.kind != .file) return CowError.SymlinkEscape;

    const dst_fd = try createFileExclNoFollow(dst_dir_fd, name_z, meta.mode);
    defer closeFd(dst_fd);
    errdefer unlinkAt(dst_dir_fd, name_z, false) catch {};

    try copyFileFallbackFromFds(src_fd, dst_fd, meta);
    return meta.size;
}

fn formatTempName(allocator: std.mem.Allocator, prefix: []const u8) CowError![:0]u8 {
    var rnd: [8]u8 = undefined;
    randomBytes(&rnd);
    const hex = std.fmt.bytesToHex(rnd, .lower);
    const name = allocator.allocSentinel(u8, prefix.len + hex.len, 0) catch return CowError.OutOfMemory;
    @memcpy(name[0..prefix.len], prefix);
    @memcpy(name[prefix.len..], &hex);
    return name;
}

pub fn createTempStagingDir(allocator: std.mem.Allocator, dst_parent_fd: Fd, prefix: []const u8) CowError!TempDir {
    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        const name = try formatTempName(allocator, prefix);
        errdefer allocator.free(name);

        mkdirAt(dst_parent_fd, name.ptr, 0o755) catch |err| {
            if (err == CowError.IoFailed) {
                allocator.free(name);
                continue;
            }
            return err;
        };
        errdefer unlinkAt(dst_parent_fd, name.ptr, true) catch {};

        const fd = try openDirNoFollow(dst_parent_fd, name.ptr);
        return .{ .name = name, .fd = fd };
    }
    return CowError.IoFailed;
}

pub fn isDotOrDotDot(name: []const u8) bool {
    return std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
}

/// Shared atomic sibling temp-dir staging + `renameAt` engine for `macos`, `linux`, and `fallback`.
/// Eliminates duplicated staging/cleanup ceremony across CoW backends.
pub fn stageAndRenameTreeCloneAt(
    allocator: std.mem.Allocator,
    src_fd: Fd,
    dst_parent_fd: Fd,
    dst_base: []const u8,
    require_same_dev: bool,
    ctx: anytype,
    comptime populate_fn: fn (@TypeOf(ctx), std.mem.Allocator, Fd, Fd, Fd) CowError!StagedCloneReport,
) CowError!StagedCloneReport {
    const start_ms = nowMs();
    var dst_base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dst_base_z = try toCStr(&dst_base_buf, dst_base);

    if (require_same_dev) {
        const src_meta = try statFd(src_fd);
        const dst_parent_meta = try statFd(dst_parent_fd);
        if (src_meta.dev != dst_parent_meta.dev) return CowError.CrossDeviceExdev;
    }

    if (try existsAtNoFollow(dst_parent_fd, dst_base_z)) return CowError.IoFailed;

    const staging = try createTempStagingDir(allocator, dst_parent_fd, ".work.tmp.");
    defer allocator.free(staging.name);
    var staging_active = true;
    var staging_fd_open = true;
    defer if (staging_fd_open) closeFd(staging.fd);
    errdefer if (staging_active) {
        if (staging_fd_open) {
            closeFd(staging.fd);
            staging_fd_open = false;
        }
        removeEntryAt(dst_parent_fd, staging.name.ptr) catch {};
    };

    var out = try populate_fn(ctx, allocator, src_fd, staging.fd, dst_parent_fd);

    closeFd(staging.fd);
    staging_fd_open = false;

    try renameAt(dst_parent_fd, staging.name.ptr, dst_parent_fd, dst_base_z);
    staging_active = false;

    out.duration_ms = nowMs() -| start_ms;
    return out;
}

pub fn stageAndRenameTreeClonePaths(
    allocator: std.mem.Allocator,
    src: []const u8,
    dst: []const u8,
    require_same_dev: bool,
    ctx: anytype,
    comptime populate_fn: fn (@TypeOf(ctx), std.mem.Allocator, Fd, Fd, Fd) CowError!StagedCloneReport,
) CowError!StagedCloneReport {
    const parts = try splitParentAndBase(dst);
    const src_fd = try openDirPathNoFollow(src);
    defer closeFd(src_fd);
    const dst_parent_fd = try openDirPathNoFollow(parts.parent);
    defer closeFd(dst_parent_fd);
    return stageAndRenameTreeCloneAt(allocator, src_fd, dst_parent_fd, parts.base, require_same_dev, ctx, populate_fn);
}

/// Owned snapshot of directory entries (excluding `.` and `..`).
/// Callers may safely mutate the directory after reading.
pub const OwnedDirEntry = struct {
    name: [:0]u8,
    kind: ?FileKind,
};

pub fn readDirEntriesAlloc(allocator: std.mem.Allocator, dir_fd: Fd) CowError![]OwnedDirEntry {
    var list: std.ArrayList(OwnedDirEntry) = .empty;
    errdefer {
        for (list.items) |e| allocator.free(e.name);
        list.deinit(allocator);
    }

    if (is_linux) {
        var buf: [8192]u8 align(8) = undefined;
        while (true) {
            const rc = std.os.linux.getdents64(dir_fd, &buf, buf.len);
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return linuxErrnoToCowError(err);
            if (rc == 0) break;

            var pos: usize = 0;
            while (pos < rc) {
                const d: *const std.os.linux.dirent64 = @ptrCast(@alignCast(&buf[pos]));
                const name_ptr: [*:0]const u8 = @ptrCast(&d.name);
                const name = std.mem.span(name_ptr);
                if (!isDotOrDotDot(name)) {
                    const name_copy = allocator.dupeZ(u8, name) catch return CowError.OutOfMemory;
                    list.append(allocator, .{
                        .name = name_copy,
                        .kind = kindFromDirentType(d.type),
                    }) catch |append_err| {
                        allocator.free(name_copy);
                        return switch (append_err) {
                            error.OutOfMemory => CowError.OutOfMemory,
                        };
                    };
                }
                pos += d.reclen;
            }
        }
    } else {
        // Duplicate the FD so `fdopendir` / `closedir` never closes the caller's `dir_fd`.
        const dup_fd = std.c.fcntl(dir_fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
        if (dup_fd < 0) return cErrnoToCowError(std.c.errno(dup_fd));
        const dp = std.c.fdopendir(dup_fd) orelse {
            closeFd(dup_fd);
            return cErrnoToCowError(errnoVal());
        };
        defer _ = std.c.closedir(dp);

        while (std.c.readdir(dp)) |entry| {
            const name_len: usize = @intCast(entry.namlen);
            const name = entry.name[0..name_len];
            if (isDotOrDotDot(name)) continue;

            const name_copy = allocator.dupeZ(u8, name) catch return CowError.OutOfMemory;
            list.append(allocator, .{
                .name = name_copy,
                .kind = kindFromDirentType(entry.type),
            }) catch |append_err| {
                allocator.free(name_copy);
                return switch (append_err) {
                    error.OutOfMemory => CowError.OutOfMemory,
                };
            };
        }
    }

    return list.toOwnedSlice(allocator) catch return CowError.OutOfMemory;
}

pub fn freeDirEntries(allocator: std.mem.Allocator, entries: []OwnedDirEntry) void {
    for (entries) |e| allocator.free(e.name);
    allocator.free(entries);
}

/// Zero-allocation, strictly FD-anchored recursive directory deletion.
/// Never follows symlinks; returns `CowError.SymlinkEscape` if any directory turns into a symlink.
pub fn removeDirRecursiveAt(parent_fd: Fd, name_z: [*:0]const u8) CowError!void {
    const dir_fd = try openDirNoFollow(parent_fd, name_z);
    // Ensure owner rwx on the already-opened, O_NOFOLLOW-verified directory FD so
    // read-only directories (e.g. 0o555 Go/Bazel/Nix dirs preserved by APFS clonefile)
    // can have their children unlinked without EACCES.
    if (statFd(dir_fd)) |meta| {
        if ((meta.mode & 0o700) != 0o700) {
            fchmodFd(dir_fd, (meta.mode & 0o777) | 0o700) catch {};
        }
    } else |_| {}

    if (is_linux) {
        defer closeFd(dir_fd);
        var buf: [4096]u8 align(8) = undefined;
        while (true) {
            var deleted_any = false;
            while (true) {
                const rc = std.os.linux.getdents64(dir_fd, &buf, buf.len);
                const err = std.os.linux.errno(rc);
                if (err == .INTR) continue;
                if (err != .SUCCESS) return linuxErrnoToCowError(err);
                if (rc == 0) break;

                var pos: usize = 0;
                while (pos < rc) {
                    const d: *const std.os.linux.dirent64 = @ptrCast(@alignCast(&buf[pos]));
                    const entry_ptr: [*:0]const u8 = @ptrCast(&d.name);
                    const entry_name = std.mem.span(entry_ptr);
                    if (!isDotOrDotDot(entry_name)) {
                        var is_dir = false;
                        if (kindFromDirentType(d.type)) |k| {
                            is_dir = (k == .dir);
                        } else {
                            const st = try statAtNoFollow(dir_fd, entry_ptr);
                            is_dir = (st.kind == .dir);
                        }
                        if (is_dir) {
                            try removeDirRecursiveAt(dir_fd, entry_ptr);
                        } else {
                            try unlinkAt(dir_fd, entry_ptr, false);
                        }
                        deleted_any = true;
                    }
                    pos += d.reclen;
                }
            }
            if (!deleted_any) break;
            const seek_rc = std.os.linux.lseek(dir_fd, 0, std.os.linux.SEEK.SET);
            if (std.os.linux.errno(seek_rc) != .SUCCESS) return CowError.IoFailed;
        }
    } else {
        // `fdopendir` takes ownership of `dir_fd`; `closedir` releases both DP and FD.
        const dp = std.c.fdopendir(dir_fd) orelse {
            closeFd(dir_fd);
            return cErrnoToCowError(errnoVal());
        };
        defer _ = std.c.closedir(dp);

        while (true) {
            var deleted_any = false;
            while (std.c.readdir(dp)) |entry| {
                const name_len: usize = @intCast(entry.namlen);
                const raw_name = entry.name[0..name_len];
                if (isDotOrDotDot(raw_name)) continue;

                // Copy entry name onto the stack so `readdir` buffer reuse cannot clobber it.
                var name_buf: [1025]u8 = undefined;
                if (name_len >= name_buf.len) return CowError.IoFailed;
                @memcpy(name_buf[0..name_len], raw_name);
                name_buf[name_len] = 0;
                const entry_z: [*:0]const u8 = name_buf[0..name_len :0].ptr;

                var is_dir = false;
                if (kindFromDirentType(entry.type)) |k| {
                    is_dir = (k == .dir);
                } else {
                    const st = try statAtNoFollow(dir_fd, entry_z);
                    is_dir = (st.kind == .dir);
                }
                if (is_dir) {
                    try removeDirRecursiveAt(dir_fd, entry_z);
                } else {
                    try unlinkAt(dir_fd, entry_z, false);
                }
                deleted_any = true;
            }
            if (!deleted_any) break;
            std.c.rewinddir(dp);
        }
    }

    try unlinkAt(parent_fd, name_z, true);
}

pub fn removeEntryAt(parent_fd: Fd, name_z: [*:0]const u8) CowError!void {
    const meta = try statAtNoFollow(parent_fd, name_z);
    if (meta.kind == .dir) {
        try removeDirRecursiveAt(parent_fd, name_z);
    } else {
        try unlinkAt(parent_fd, name_z, false);
    }
}

/// Strictly FD-anchored subtree deletion (TOCTOU symlink escape defense).
/// Rejects empty paths, leading `/`, `.` / `..` components, interior empty segments,
/// NUL bytes, and any symlink encountered along `allowed_root_path` or `rel_subpath`.
pub fn removeSubtree(allowed_root_path: []const u8, rel_subpath: []const u8) CowError!void {
    if (allowed_root_path.len == 0 or rel_subpath.len == 0 or std.mem.startsWith(u8, rel_subpath, "./") or rel_subpath[0] == '/') {
        return CowError.SymlinkEscape;
    }
    try validateNoNul(allowed_root_path);
    const trimmed = core.policy_match.validateSafeRelPath(rel_subpath) orelse return CowError.SymlinkEscape;

    var comp_count: usize = 0;
    var check_it = std.mem.splitScalar(u8, trimmed, '/');
    while (check_it.next()) |_| comp_count += 1;

    var cur_fd = try openDirPathNoFollow(allowed_root_path);
    defer closeFd(cur_fd);

    var walk_it = std.mem.splitScalar(u8, trimmed, '/');
    var idx: usize = 0;
    var comp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    while (walk_it.next()) |comp| : (idx += 1) {
        const comp_z = try toCStr(&comp_buf, comp);
        if (idx + 1 < comp_count) {
            const next_fd = try openDirNoFollow(cur_fd, comp_z);
            closeFd(cur_fd);
            cur_fd = next_fd;
        } else {
            try removeEntryAt(cur_fd, comp_z);
        }
    }
}
