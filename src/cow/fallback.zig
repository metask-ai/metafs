//! Cross-platform copy fallback backend and single-file `cloneFilePreserveMtime`.

const builtin = @import("builtin");
const std = @import("std");
const core = @import("core");
const parallel_walk = @import("parallel_walk.zig");
const posix = @import("posix_fs.zig");
const macos = if (builtin.os.tag == .macos) @import("macos.zig") else struct {};
const linux = if (builtin.os.tag == .linux) @import("linux.zig") else struct {};

pub const CowError = posix.CowError;
pub const CowCapability = core.CowCapability;
pub const BackendUsed = core.BackendUsed;
pub const CompiledPolicy = core.CompiledPolicy;

fn fallbackCopyFileAt(
    src_dir_fd: posix.Fd,
    dst_dir_fd: posix.Fd,
    name_z: [*:0]const u8,
) CowError!parallel_walk.FileCloneOutcome {
    const copied = try posix.copyFileFallbackAt(src_dir_fd, dst_dir_fd, name_z);
    return .{ .bytes_logical = copied, .was_fallback = true };
}

pub fn probeSameFsFallback(src: []const u8, dst_parent: []const u8) CowError!struct {
    same_fs: bool,
    fs_type: []const u8,
    cow_capability: CowCapability,
} {
    if (builtin.os.tag == .macos) {
        const res = try macos.probeFs(src, dst_parent);
        return .{ .same_fs = res.same_fs, .fs_type = res.fs_type, .cow_capability = .copy_fallback };
    } else if (builtin.os.tag == .linux) {
        const res = try linux.probeFs(src, dst_parent);
        return .{ .same_fs = res.same_fs, .fs_type = res.fs_type, .cow_capability = .copy_fallback };
    } else {
        const src_st = try posix.statPathFollow(src);
        const dst_st = try posix.statPathFollow(dst_parent);
        return .{
            .same_fs = (src_st.dev == dst_st.dev),
            .fs_type = "other",
            .cow_capability = .copy_fallback,
        };
    }
}

fn populateFallbackStaging(
    policy: *const CompiledPolicy,
    allocator: std.mem.Allocator,
    src_fd: posix.Fd,
    staging_fd: posix.Fd,
    _: posix.Fd,
) CowError!posix.StagedCloneReport {
    const stats = try parallel_walk.cloneTreeParallel(
        allocator,
        src_fd,
        staging_fd,
        policy,
        fallbackCopyFileAt,
        null,
    );
    return .{
        .backend = .copy_fallback,
        .entries_cloned = stats.entries_cloned,
        .entries_excluded = stats.entries_excluded,
        .bytes_logical = stats.bytes_logical,
        .fallback_copies = stats.fallback_copies,
        .duration_ms = 0,
    };
}

pub fn cloneTreeFallbackAt(
    allocator: std.mem.Allocator,
    src_fd: posix.Fd,
    dst_parent_fd: posix.Fd,
    dst_base: []const u8,
    policy: *const CompiledPolicy,
) CowError!posix.StagedCloneReport {
    return posix.stageAndRenameTreeCloneAt(allocator, src_fd, dst_parent_fd, dst_base, false, policy, populateFallbackStaging);
}

pub fn cloneTreeFallback(
    allocator: std.mem.Allocator,
    src: []const u8,
    dst: []const u8,
    policy: *const CompiledPolicy,
) CowError!posix.StagedCloneReport {
    return posix.stageAndRenameTreeClonePaths(allocator, src, dst, false, policy, populateFallbackStaging);
}

/// Fast single-file CoW clone (`clonefile` with `CLONE_NOFOLLOW_ANY` on macOS, `FICLONE` on Linux)
/// with automatic byte-copy fallback when crossing filesystems or when CoW ioctl is unsupported.
/// Explicitly preserves exact nanosecond `mtime` via `futimens` / `utimensat` (critical for Git
/// Method B single-file index copy fallback across filesystems, e.g., host `.git/index` -> workspace
/// index). Atomic via sibling temp file + `renameat`; refuses symlink `src_path` (`SymlinkEscape`).
/// For callers that must reject cross-filesystem fallback, use `cloneFileStrict`.
pub fn cloneFilePreserveMtime(src_path: []const u8, dst_path: []const u8) CowError!void {
    return cloneFilePreserveMtimeImpl(src_path, dst_path, false);
}

/// Strict single-file CoW clone preserving exact nanosecond `mtime`: returns
/// `CowError.CrossDeviceExdev` when source and destination reside on different filesystems
/// instead of silently falling back to byte copy.
pub fn cloneFileStrict(src_path: []const u8, dst_path: []const u8) CowError!void {
    return cloneFilePreserveMtimeImpl(src_path, dst_path, true);
}

fn cloneFilePreserveMtimeImpl(src_path: []const u8, dst_path: []const u8, strict_same_fs: bool) CowError!void {
    const src_parts = try posix.splitParentAndBase(src_path);
    const dst_parts = try posix.splitParentAndBase(dst_path);

    var src_base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var dst_base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const src_base_z = try posix.toCStr(&src_base_buf, src_parts.base);
    const dst_base_z = try posix.toCStr(&dst_base_buf, dst_parts.base);

    const src_parent_fd = try posix.openDirPathNoFollow(src_parts.parent);
    defer posix.closeFd(src_parent_fd);

    const dst_parent_fd = try posix.openDirPathNoFollow(dst_parts.parent);
    defer posix.closeFd(dst_parent_fd);

    // Verify source is a regular file (never follow symlinks).
    const src_fd = try posix.openFileReadNoFollow(src_parent_fd, src_base_z);
    defer posix.closeFd(src_fd);
    const src_meta = try posix.statFd(src_fd);
    if (src_meta.kind != .file) return CowError.SymlinkEscape;

    if (strict_same_fs) {
        const dst_parent_meta = try posix.statFd(dst_parent_fd);
        if (src_meta.dev != dst_parent_meta.dev) return CowError.CrossDeviceExdev;
    }

    // Generate unique sibling temp name with zero heap allocation.
    var rnd: [8]u8 = undefined;
    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        posix.randomBytes(&rnd);
        const hex = std.fmt.bytesToHex(rnd, .lower);
        var tmp_buf: [64]u8 = undefined;
        const prefix = ".file.tmp.";
        @memcpy(tmp_buf[0..prefix.len], prefix);
        @memcpy(tmp_buf[prefix.len .. prefix.len + hex.len], &hex);
        tmp_buf[prefix.len + hex.len] = 0;
        const tmp_z: [*:0]const u8 = tmp_buf[0 .. prefix.len + hex.len :0].ptr;

        var tmp_active = false;
        errdefer if (tmp_active) {
            posix.unlinkAt(dst_parent_fd, tmp_z, false) catch {};
        };

        if (builtin.os.tag == .macos) {
            const rc = macos.clonefileatSafe(
                src_parent_fd,
                src_base_z,
                dst_parent_fd,
                tmp_z,
            );
            if (rc == 0) {
                tmp_active = true;
                // Re-apply exact nanosecond mtime explicitly to guarantee Method B racy-git safety.
                try posix.setPathTimesNoFollow(dst_parent_fd, tmp_z, src_meta);
                try posix.renameAt(dst_parent_fd, tmp_z, dst_parent_fd, dst_base_z);
                tmp_active = false;
                return;
            }
            const err = std.c.errno(rc);
            switch (err) {
                .EXIST => continue,
                .LOOP => return CowError.SymlinkEscape,
                .XDEV => if (strict_same_fs) return CowError.CrossDeviceExdev,
                .OPNOTSUPP, .INVAL => {},
                else => return posix.cErrnoToCowError(err),
            }
        }

        const dst_fd = posix.createFileExclNoFollow(dst_parent_fd, tmp_z, src_meta.mode) catch |err| {
            if (err == CowError.IoFailed) continue;
            return err;
        };
        tmp_active = true;
        var dst_open = true;
        defer if (dst_open) posix.closeFd(dst_fd);

        var cloned = false;
        if (builtin.os.tag == .linux) {
            const ferr = linux.ficlone(dst_fd, src_fd);
            switch (ferr) {
                .SUCCESS => {
                    try posix.fchmodFd(dst_fd, src_meta.mode);
                    try posix.setFdTimes(dst_fd, src_meta);
                    cloned = true;
                },
                .XDEV => if (strict_same_fs) return CowError.CrossDeviceExdev,
                .OPNOTSUPP, .INVAL => {},
                else => return posix.linuxErrnoToCowError(ferr),
            }
        }

        if (!cloned) {
            try posix.copyFileFallbackFromFds(src_fd, dst_fd, src_meta);
        }

        posix.closeFd(dst_fd);
        dst_open = false;

        try posix.renameAt(dst_parent_fd, tmp_z, dst_parent_fd, dst_base_z);
        tmp_active = false;
        return;
    }

    return CowError.IoFailed;
}
