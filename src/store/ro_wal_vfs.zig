//! Custom read-only SQLite WAL VFS (`metafs-ro-wal`) supporting uncheckpointed WAL
//! reads on `0o555` directories without creating `-shm`/`-wal` sidecars, falling
//! back from parent mmap SHM (`ro_shm_parent`) to private heap SHM (`ro_shm_heap`),
//! and failing closed on symlinked or unreadable `-wal` files.

const std = @import("std");
const builtin = @import("builtin");
const sqlite = @import("sqlite.zig");

const sqlite3_file = sqlite.sqlite3_file;
const sqlite3_io_methods = sqlite.sqlite3_io_methods;
const sqlite3_vfs = sqlite.sqlite3_vfs;

pub const vfs_name: [:0]const u8 = "metafs-ro-wal";

const ro_shm_uninit: u8 = 0;
const ro_shm_parent: u8 = 1;
const ro_shm_heap: u8 = 2;

pub fn isRootEuid() bool {
    if (comptime builtin.os.tag == .linux) return std.os.linux.geteuid() == 0;
    if (comptime builtin.os.tag == .windows) return false;
    return if (@hasDecl(std.c, "geteuid")) std.c.geteuid() == 0 else false;
}

const StatNoFollowResult = enum { regular_file, absent, invalid_or_error };

fn statNoFollow(path_z: [*:0]const u8) StatNoFollowResult {
    if (comptime builtin.os.tag == .linux) {
        var sx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, path_z, std.os.linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &sx);
        return switch (std.os.linux.errno(rc)) {
            .SUCCESS => if ((@as(u32, sx.mode) & std.os.linux.S.IFMT) == std.os.linux.S.IFREG) .regular_file else .invalid_or_error,
            .NOENT => .absent,
            else => .invalid_or_error,
        };
    }
    if (comptime builtin.os.tag != .windows) {
        var cst: std.c.Stat = undefined;
        std.c._errno().* = 0;
        if (std.c.fstatat(std.c.AT.FDCWD, path_z, &cst, std.c.AT.SYMLINK_NOFOLLOW) == 0) {
            return if ((cst.mode & std.c.S.IFMT) == std.c.S.IFREG) .regular_file else .invalid_or_error;
        }
        return if (std.c._errno().* == @intFromEnum(std.c.E.NOENT)) .absent else .invalid_or_error;
    }
    return .regular_file;
}

const RoWalFile = extern struct {
    base: sqlite3_file,
    shm_regions: ?[*]?[*]u8,
    shm_region_count: c_int,
    shm_region_size: c_int,
    lock_level: c_int,
    shm_shared_mask: u16,
    shm_excl_mask: u16,
    shm_mode: u8,
    virtual_empty_wal: u8,

    const parent_offset: usize = std.mem.alignForward(usize, @sizeOf(RoWalFile), 16);

    inline fn fromBase(pFile: *sqlite3_file) *RoWalFile {
        return @ptrCast(@alignCast(pFile));
    }

    inline fn parentFile(self: *RoWalFile) *sqlite3_file {
        return @ptrFromInt(@intFromPtr(self) + parent_offset);
    }

    inline fn subMethods(self: *RoWalFile) ?*const sqlite3_io_methods {
        return if (self.virtual_empty_wal == 0) self.parentFile().pMethods else null;
    }

    fn freeHeapShm(self: *RoWalFile) void {
        if (self.shm_regions) |regions| {
            const count: usize = if (self.shm_region_count > 0) @intCast(self.shm_region_count) else 0;
            for (0..count) |idx| if (regions[idx]) |page| sqlite.sqlite3_free(page);
            sqlite.sqlite3_free(@ptrCast(regions));
            self.shm_regions = null;
        }
        self.shm_region_count = 0;
        self.shm_region_size = 0;
        self.shm_shared_mask = 0;
        self.shm_excl_mask = 0;
    }
};

fn roWalIoClose(pFile: *sqlite3_file) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    const pSub = self.parentFile();
    if (self.shm_mode == ro_shm_parent) {
        if (pSub.pMethods) |pm| if (pm.xShmUnmap) |unmap_fn| {
            _ = unmap_fn(pSub, 0);
        };
        self.shm_mode = ro_shm_uninit;
    }
    self.freeHeapShm();
    if (self.virtual_empty_wal != 0) return sqlite.SQLITE_OK;
    var rc: c_int = sqlite.SQLITE_OK;
    if (pSub.pMethods) |pm| {
        if (pm.xClose) |close_fn| rc = close_fn(pSub);
        pSub.pMethods = null;
    }
    return rc;
}

fn roWalIoRead(pFile: *sqlite3_file, zBuf: *anyopaque, iAmt: c_int, iOfst: i64) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (iAmt <= 0) return sqlite.SQLITE_OK;
    if (iOfst < 0) return sqlite.SQLITE_IOERR;
    if (self.virtual_empty_wal != 0) {
        @memset(@as([*]u8, @ptrCast(zBuf))[0..@intCast(iAmt)], 0);
        return sqlite.SQLITE_IOERR_SHORT_READ;
    }
    const pm = self.subMethods() orelse return sqlite.SQLITE_IOERR;
    return (pm.xRead orelse return sqlite.SQLITE_IOERR)(self.parentFile(), zBuf, iAmt, iOfst);
}

fn roWalIoWrite(_: *sqlite3_file, _: *const anyopaque, _: c_int, _: i64) callconv(.c) c_int {
    return sqlite.SQLITE_READONLY;
}

fn roWalIoTruncate(_: *sqlite3_file, _: i64) callconv(.c) c_int {
    return sqlite.SQLITE_READONLY;
}

fn roWalIoSync(_: *sqlite3_file, _: c_int) callconv(.c) c_int {
    return sqlite.SQLITE_OK;
}

fn roWalIoFileSize(pFile: *sqlite3_file, pSize: *i64) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.virtual_empty_wal != 0) {
        pSize.* = 0;
        return sqlite.SQLITE_OK;
    }
    const pm = self.subMethods() orelse return sqlite.SQLITE_IOERR;
    return (pm.xFileSize orelse return sqlite.SQLITE_IOERR)(self.parentFile(), pSize);
}

fn roWalIoLock(pFile: *sqlite3_file, eLock: c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (eLock > sqlite.SQLITE_LOCK_SHARED) return sqlite.SQLITE_BUSY;
    if (self.subMethods()) |pm| if (pm.xLock) |lock_fn| {
        const rc = lock_fn(self.parentFile(), eLock);
        if (rc != sqlite.SQLITE_OK) return rc;
    };
    if (eLock > self.lock_level) self.lock_level = eLock;
    return sqlite.SQLITE_OK;
}

fn roWalIoUnlock(pFile: *sqlite3_file, eLock: c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.subMethods()) |pm| if (pm.xUnlock) |unlock_fn| {
        const rc = unlock_fn(self.parentFile(), eLock);
        if (rc != sqlite.SQLITE_OK) return rc;
    };
    if (eLock < self.lock_level) self.lock_level = @max(eLock, sqlite.SQLITE_LOCK_NONE);
    return sqlite.SQLITE_OK;
}

fn roWalIoCheckReservedLock(pFile: *sqlite3_file, pResOut: *c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.subMethods()) |pm| if (pm.xCheckReservedLock) |chk_fn| return chk_fn(self.parentFile(), pResOut);
    pResOut.* = 0;
    return sqlite.SQLITE_OK;
}

fn roWalIoFileControl(pFile: *sqlite3_file, op: c_int, pArg: ?*anyopaque) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    switch (op) {
        sqlite.SQLITE_FCNTL_LOCKSTATE => if (pArg) |arg| {
            @as(*c_int, @ptrCast(@alignCast(arg))).* = self.lock_level;
            return sqlite.SQLITE_OK;
        },
        sqlite.SQLITE_FCNTL_PERSIST_WAL => {
            if (pArg) |arg| {
                const val: *c_int = @ptrCast(@alignCast(arg));
                if (val.* < 0) val.* = 1;
            }
            return sqlite.SQLITE_OK;
        },
        sqlite.SQLITE_FCNTL_HAS_MOVED => if (pArg) |arg| {
            @as(*c_int, @ptrCast(@alignCast(arg))).* = 0;
            return sqlite.SQLITE_OK;
        },
        sqlite.SQLITE_FCNTL_LAST_ERRNO, sqlite.SQLITE_FCNTL_NULL_IO => {
            if (self.subMethods()) |pm| if (pm.xFileControl) |fc_fn| return fc_fn(self.parentFile(), op, pArg);
        },
        else => {},
    }
    return sqlite.SQLITE_NOTFOUND;
}

fn roWalIoSectorSize(pFile: *sqlite3_file) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.subMethods()) |pm| if (pm.xSectorSize) |ss_fn| return ss_fn(self.parentFile());
    return 4096;
}

fn roWalIoDeviceCharacteristics(pFile: *sqlite3_file) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.subMethods()) |pm| if (pm.xDeviceCharacteristics) |dc_fn| {
        return dc_fn(self.parentFile()) & ~sqlite.SQLITE_IOCAP_IMMUTABLE;
    };
    return 0;
}

fn roWalIoShmMap(pFile: *sqlite3_file, iRegion: c_int, szRegion: c_int, bExtend: c_int, pp: *?*volatile anyopaque) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    pp.* = null;
    if (iRegion < 0 or szRegion <= 0) return sqlite.SQLITE_IOERR;

    if (self.shm_mode == ro_shm_uninit) {
        if (self.virtual_empty_wal == 0 and !isRootEuid()) {
            const pSub = self.parentFile();
            if (pSub.pMethods) |pm| if (pm.xShmMap) |sub_map| {
                const rc = sub_map(pSub, iRegion, szRegion, 0, pp);
                if ((rc == sqlite.SQLITE_OK or rc == sqlite.SQLITE_READONLY) and pp.* != null) {
                    self.shm_mode = ro_shm_parent;
                    return sqlite.SQLITE_READONLY;
                }
                if (pm.xShmUnmap) |unmap_fn| _ = unmap_fn(pSub, 0);
                if ((rc & 0xff) == sqlite.SQLITE_BUSY or (rc & 0xff) == sqlite.SQLITE_NOMEM) return rc;
            };
        }
        self.shm_mode = ro_shm_heap;
    } else if (self.shm_mode == ro_shm_parent) {
        const pm = self.subMethods() orelse return sqlite.SQLITE_IOERR;
        const rc = (pm.xShmMap orelse return sqlite.SQLITE_IOERR)(self.parentFile(), iRegion, szRegion, 0, pp);
        if (rc == sqlite.SQLITE_OK or rc == sqlite.SQLITE_READONLY) {
            return if (pp.* != null) sqlite.SQLITE_READONLY else if (iRegion == 0) sqlite.SQLITE_BUSY else sqlite.SQLITE_IOERR_SHMSIZE;
        }
        return rc;
    }

    if (self.shm_region_size == 0) self.shm_region_size = szRegion else if (self.shm_region_size != szRegion) return sqlite.SQLITE_IOERR;
    if (iRegion >= self.shm_region_count) {
        if (bExtend == 0) return sqlite.SQLITE_OK;
        const old_count: usize = if (self.shm_region_count > 0) @intCast(self.shm_region_count) else 0;
        const new_count: usize = @as(usize, @intCast(iRegion)) + 1;
        const raw_arr = sqlite.sqlite3_realloc64(@ptrCast(self.shm_regions), @intCast(new_count * @sizeOf(?[*]u8))) orelse return sqlite.SQLITE_NOMEM;
        const arr: [*]?[*]u8 = @ptrCast(@alignCast(raw_arr));
        for (old_count..new_count) |idx| arr[idx] = null;
        self.shm_regions = arr;

        const page_bytes: usize = @intCast(szRegion);
        for (old_count..new_count) |idx| {
            const raw_page = sqlite.sqlite3_malloc64(@intCast(page_bytes)) orelse {
                for (old_count..idx) |c_idx| if (arr[c_idx]) |pg| {
                    sqlite.sqlite3_free(pg);
                    arr[c_idx] = null;
                };
                return sqlite.SQLITE_NOMEM;
            };
            const page_ptr: [*]u8 = @ptrCast(raw_page);
            @memset(page_ptr[0..page_bytes], 0);
            arr[idx] = page_ptr;
        }
        self.shm_region_count = @intCast(new_count);
    }

    const regions = self.shm_regions orelse return sqlite.SQLITE_IOERR;
    pp.* = @ptrCast(regions[@intCast(iRegion)] orelse return sqlite.SQLITE_IOERR);
    return sqlite.SQLITE_OK;
}

fn roWalIoShmLock(pFile: *sqlite3_file, offset: c_int, n: c_int, flags: c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.shm_mode == ro_shm_parent) {
        if ((flags & sqlite.SQLITE_SHM_EXCLUSIVE) != 0) return if ((flags & sqlite.SQLITE_SHM_LOCK) != 0) sqlite.SQLITE_BUSY else sqlite.SQLITE_OK;
        const pm = self.subMethods() orelse return sqlite.SQLITE_IOERR;
        return (pm.xShmLock orelse return sqlite.SQLITE_IOERR)(self.parentFile(), offset, n, flags);
    }
    if (offset < 0 or n <= 0 or offset + n > sqlite.SQLITE_SHM_NLOCK) return sqlite.SQLITE_IOERR;
    const mask: u16 = ((@as(u16, 1) << @intCast(@as(u5, @intCast(n)))) - 1) << @as(u4, @intCast(offset));
    if ((flags & sqlite.SQLITE_SHM_UNLOCK) != 0) {
        if ((flags & sqlite.SQLITE_SHM_EXCLUSIVE) != 0) self.shm_excl_mask &= ~mask;
        if ((flags & sqlite.SQLITE_SHM_SHARED) != 0) self.shm_shared_mask &= ~mask;
        return sqlite.SQLITE_OK;
    }
    if ((flags & sqlite.SQLITE_SHM_LOCK) != 0) {
        if ((flags & sqlite.SQLITE_SHM_EXCLUSIVE) != 0) {
            if (((self.shm_excl_mask | self.shm_shared_mask) & mask) != 0) return sqlite.SQLITE_BUSY;
            self.shm_excl_mask |= mask;
            return sqlite.SQLITE_OK;
        }
        if ((flags & sqlite.SQLITE_SHM_SHARED) != 0) {
            if ((self.shm_excl_mask & mask) != 0) return sqlite.SQLITE_BUSY;
            self.shm_shared_mask |= mask;
            return sqlite.SQLITE_OK;
        }
    }
    return sqlite.SQLITE_IOERR;
}

fn roWalIoShmBarrier(pFile: *sqlite3_file) callconv(.c) void {
    const self = RoWalFile.fromBase(pFile);
    if (self.shm_mode == ro_shm_parent) {
        if (self.subMethods()) |pm| if (pm.xShmBarrier) |bar_fn| return bar_fn(self.parentFile());
    }
    var fence_word: u8 = 0;
    _ = @atomicRmw(u8, &fence_word, .Xchg, 1, .seq_cst);
}

fn roWalIoShmUnmap(pFile: *sqlite3_file, _: c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    if (self.shm_mode == ro_shm_parent) {
        const pSub = self.parentFile();
        self.shm_mode = ro_shm_uninit;
        self.freeHeapShm();
        if (pSub.pMethods) |pm| if (pm.xShmUnmap) |unmap_fn| return unmap_fn(pSub, 0);
        return sqlite.SQLITE_OK;
    }
    self.freeHeapShm();
    if (self.shm_mode == ro_shm_heap) self.shm_mode = ro_shm_uninit;
    return sqlite.SQLITE_OK;
}

const ro_wal_io_methods: sqlite3_io_methods = .{
    .iVersion = 2,
    .xClose = roWalIoClose,
    .xRead = roWalIoRead,
    .xWrite = roWalIoWrite,
    .xTruncate = roWalIoTruncate,
    .xSync = roWalIoSync,
    .xFileSize = roWalIoFileSize,
    .xLock = roWalIoLock,
    .xUnlock = roWalIoUnlock,
    .xCheckReservedLock = roWalIoCheckReservedLock,
    .xFileControl = roWalIoFileControl,
    .xSectorSize = roWalIoSectorSize,
    .xDeviceCharacteristics = roWalIoDeviceCharacteristics,
    .xShmMap = roWalIoShmMap,
    .xShmLock = roWalIoShmLock,
    .xShmBarrier = roWalIoShmBarrier,
    .xShmUnmap = roWalIoShmUnmap,
};

inline fn roWalParentVfs(pVfs: *sqlite3_vfs) *sqlite3_vfs {
    return @ptrCast(@alignCast(pVfs.pAppData.?));
}

fn finishVirtualEmptyWalOpen(self: *RoWalFile, ro_flags: c_int, pOutFlags: ?*c_int) c_int {
    self.virtual_empty_wal = 1;
    if (pOutFlags) |out| out.* = ro_flags;
    self.base.pMethods = &ro_wal_io_methods;
    return sqlite.SQLITE_OK;
}

fn roWalVfsOpen(pVfs: *sqlite3_vfs, zName: ?[*:0]const u8, pFile: *sqlite3_file, flags: c_int, pOutFlags: ?*c_int) callconv(.c) c_int {
    const self = RoWalFile.fromBase(pFile);
    self.* = std.mem.zeroes(RoWalFile);
    const pSub = self.parentFile();
    pSub.pMethods = null;

    const name_z = zName orelse return sqlite.SQLITE_CANTOPEN;
    if ((flags & (sqlite.SQLITE_OPEN_MAIN_DB | sqlite.SQLITE_OPEN_WAL | sqlite.SQLITE_OPEN_MAIN_JOURNAL)) == 0) return sqlite.SQLITE_CANTOPEN;

    const is_wal = (flags & sqlite.SQLITE_OPEN_WAL) != 0;
    const ro_flags = (flags & ~(sqlite.SQLITE_OPEN_READWRITE | sqlite.SQLITE_OPEN_CREATE | sqlite.SQLITE_OPEN_EXCLUSIVE | sqlite.SQLITE_OPEN_DELETEONCLOSE)) | sqlite.SQLITE_OPEN_READONLY;

    switch (statNoFollow(name_z)) {
        .regular_file => {},
        .absent => return if (is_wal) finishVirtualEmptyWalOpen(self, ro_flags, pOutFlags) else sqlite.SQLITE_CANTOPEN,
        .invalid_or_error => return sqlite.SQLITE_CANTOPEN,
    }

    const parent = roWalParentVfs(pVfs);
    const open_fn = parent.xOpen orelse return sqlite.SQLITE_CANTOPEN;
    var sub_out: c_int = 0;
    var rc = open_fn(parent, name_z, pSub, ro_flags, &sub_out);
    if (rc == sqlite.SQLITE_CANTOPEN and is_wal) {
        if (pSub.pMethods) |pm| {
            if (pm.xClose) |close_fn| _ = close_fn(pSub);
            pSub.pMethods = null;
        }
        switch (statNoFollow(name_z)) {
            .absent => return finishVirtualEmptyWalOpen(self, ro_flags, pOutFlags),
            .regular_file => rc = open_fn(parent, name_z, pSub, ro_flags, &sub_out),
            .invalid_or_error => return sqlite.SQLITE_CANTOPEN,
        }
    }
    if (rc != sqlite.SQLITE_OK) {
        if (pSub.pMethods) |pm| {
            if (pm.xClose) |close_fn| _ = close_fn(pSub);
            pSub.pMethods = null;
        }
        return rc;
    }

    if (pOutFlags) |out| out.* = (sub_out & ~sqlite.SQLITE_OPEN_READWRITE) | sqlite.SQLITE_OPEN_READONLY;
    self.base.pMethods = &ro_wal_io_methods;
    return sqlite.SQLITE_OK;
}

fn roWalVfsDelete(_: *sqlite3_vfs, _: [*:0]const u8, _: c_int) callconv(.c) c_int {
    return sqlite.SQLITE_IOERR_DELETE;
}

fn roWalVfsAccess(pVfs: *sqlite3_vfs, zName: [*:0]const u8, flags: c_int, pResOut: *c_int) callconv(.c) c_int {
    if (flags == sqlite.SQLITE_ACCESS_READWRITE) {
        pResOut.* = 0;
        return sqlite.SQLITE_OK;
    }
    if (flags == sqlite.SQLITE_ACCESS_EXISTS) {
        pResOut.* = if (statNoFollow(zName) == .absent) 0 else 1;
        return sqlite.SQLITE_OK;
    }
    const parent = roWalParentVfs(pVfs);
    return (parent.xAccess orelse return sqlite.SQLITE_IOERR)(parent, zName, flags, pResOut);
}

fn roWalVfsFullPathname(pVfs: *sqlite3_vfs, zName: [*:0]const u8, nOut: c_int, zOut: [*]u8) callconv(.c) c_int {
    const parent = roWalParentVfs(pVfs);
    return (parent.xFullPathname orelse return sqlite.SQLITE_CANTOPEN)(parent, zName, nOut, zOut);
}

var ro_wal_vfs_instance: sqlite3_vfs = undefined;
var ro_wal_vfs_state: std.atomic.Value(u8) = .init(0);

pub fn ensureRegistered() sqlite.Error!void {
    while (true) {
        const st = ro_wal_vfs_state.load(.acquire);
        if (st == 2) return;
        if (st == 0 and ro_wal_vfs_state.cmpxchgWeak(0, 1, .acq_rel, .acquire) == null) {
            errdefer ro_wal_vfs_state.store(0, .release);
            if (sqlite.sqlite3_initialize() != sqlite.SQLITE_OK) return error.OpenFailed;
            const parent = sqlite.sqlite3_vfs_find("unix") orelse sqlite.sqlite3_vfs_find(null) orelse return error.OpenFailed;
            const has_time64 = parent.iVersion >= 2 and parent.xCurrentTimeInt64 != null;
            ro_wal_vfs_instance = .{
                .iVersion = if (has_time64) 2 else 1,
                .szOsFile = @intCast(RoWalFile.parent_offset + @as(usize, @intCast(parent.szOsFile))),
                .mxPathname = parent.mxPathname,
                .pNext = null,
                .zName = vfs_name.ptr,
                .pAppData = parent,
                .xOpen = roWalVfsOpen,
                .xDelete = roWalVfsDelete,
                .xAccess = roWalVfsAccess,
                .xFullPathname = roWalVfsFullPathname,
                .xDlOpen = parent.xDlOpen,
                .xDlError = parent.xDlError,
                .xDlSym = parent.xDlSym,
                .xDlClose = parent.xDlClose,
                .xRandomness = parent.xRandomness,
                .xSleep = parent.xSleep,
                .xCurrentTime = parent.xCurrentTime,
                .xGetLastError = parent.xGetLastError,
                .xCurrentTimeInt64 = if (has_time64) parent.xCurrentTimeInt64 else null,
            };
            if (sqlite.sqlite3_vfs_register(&ro_wal_vfs_instance, 0) != sqlite.SQLITE_OK) return error.OpenFailed;
            ro_wal_vfs_state.store(2, .release);
            return;
        }
        std.atomic.spinLoopHint();
    }
}
