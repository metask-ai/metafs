//! Block-level CoW storage engine vtable interface and platform backends (DESIGN.md §4.1–§4.3).
//! Dependency rule (DESIGN.md §2.2): depends ONLY on `core`.

const builtin = @import("builtin");
const std = @import("std");
const core = @import("core");

pub const policy = @import("policy.zig");
pub const parallel_walk = @import("parallel_walk.zig");
const posix = @import("posix_fs.zig");
const fallback = @import("fallback.zig");
pub const macos = if (builtin.os.tag == .macos) @import("macos.zig") else struct {};
pub const linux = if (builtin.os.tag == .linux) @import("linux.zig") else struct {};

pub const CowCapability = core.CowCapability;
pub const BackendUsed = core.BackendUsed;
pub const CompiledPolicy = core.CompiledPolicy;
pub const Fd = posix.Fd;

/// Distinct storage errors: `CrossDeviceExdev` (e.g. ext4 -> Btrfs loopback pool)
/// must NEVER be conflated with `UnsupportedCapability` or symlink escape errors.
pub const CowError = posix.CowError;

pub const CloneReport = struct {
    backend: BackendUsed,
    entries_cloned: u64,
    entries_excluded: u64,
    bytes_logical: u64,
    fallback_copies: u64,
    duration_ms: u64,
};

pub const FsProbe = struct {
    same_fs: bool,
    fs_type: []const u8,
    cow_capability: CowCapability,
};

pub const CowBackend = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        capability: *const fn (ptr: *anyopaque) CowCapability,
        probeSameFs: *const fn (ptr: *anyopaque, src: []const u8, dst_parent: []const u8) anyerror!FsProbe,
        /// Clone src -> dst according to compiled policy, short-circuiting excluded dirs before cloning.
        cloneTree: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            src: []const u8,
            dst: []const u8,
            policy: *const CompiledPolicy,
        ) anyerror!CloneReport,
        /// FD-anchored clone: clones already-opened `src_fd` into `dst_parent_fd/dst_base`
        /// without pathname re-resolution.
        cloneTreeAt: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            src_fd: Fd,
            dst_parent_fd: Fd,
            dst_base: []const u8,
            policy: *const CompiledPolicy,
        ) anyerror!CloneReport,
        /// FD-anchored subtree deletion: implementations open `allowed_root_path`
        /// as a trusted directory FD and traverse `rel_subpath` component-by-component with
        /// `openat(..., O_NOFOLLOW)` + `unlinkat` — never canonicalize-then-delete-by-absolute-path.
        removeSubtree: *const fn (
            ptr: *anyopaque,
            allowed_root_path: []const u8,
            rel_subpath: []const u8,
        ) anyerror!void,
    };

    pub fn capability(self: CowBackend) CowCapability {
        return self.vtable.capability(self.ptr);
    }

    pub fn probeSameFs(self: CowBackend, src: []const u8, dst_parent: []const u8) anyerror!FsProbe {
        return self.vtable.probeSameFs(self.ptr, src, dst_parent);
    }

    pub fn cloneTree(
        self: CowBackend,
        allocator: std.mem.Allocator,
        src: []const u8,
        dst: []const u8,
        compiled_policy: *const CompiledPolicy,
    ) anyerror!CloneReport {
        return self.vtable.cloneTree(self.ptr, allocator, src, dst, compiled_policy);
    }

    pub fn cloneTreeAt(
        self: CowBackend,
        allocator: std.mem.Allocator,
        src_fd: Fd,
        dst_parent_fd: Fd,
        dst_base: []const u8,
        compiled_policy: *const CompiledPolicy,
    ) anyerror!CloneReport {
        return self.vtable.cloneTreeAt(self.ptr, allocator, src_fd, dst_parent_fd, dst_base, compiled_policy);
    }

    pub fn removeSubtree(
        self: CowBackend,
        allowed_root_path: []const u8,
        rel_subpath: []const u8,
    ) anyerror!void {
        return self.vtable.removeSubtree(self.ptr, allowed_root_path, rel_subpath);
    }
};

/// Shared FD-anchored safe deletion (TOCTOU symlink escape defense).
pub const removeSubtree = posix.removeSubtree;

/// Fast single-file CoW clone preserving exact nanosecond `mtime` with cross-fs copy fallback
/// (explicitly intended for single-file cross-fs index copy).
pub const cloneFilePreserveMtime = fallback.cloneFilePreserveMtime;

/// Strict single-file CoW clone preserving exact nanosecond `mtime`; preserves
/// `CowError.CrossDeviceExdev` instead of falling back to byte copy.
pub const cloneFileStrict = fallback.cloneFileStrict;

/// Optional macOS Time Machine exclusion helper (best-effort, non-fatal).
pub fn excludeFromTimeMachine(dst: []const u8) void {
    if (builtin.os.tag == .macos) {
        macos.excludeFromTimeMachine(dst);
    }
}

/// Returns unprivileged available bytes on the volume containing `path`.
pub fn availableDiskBytes(path: []const u8) CowError!u64 {
    return switch (builtin.os.tag) {
        .macos => macos.availableDiskBytes(path),
        .linux => linux.availableDiskBytes(path),
        else => CowError.UnsupportedCapability,
    };
}

/// Explicit FD-anchored byte-copy tree clone (e.g. cross-FS seeding into a Linux loopback pool).
pub fn cloneTreeCopyFallback(
    allocator: std.mem.Allocator,
    src: []const u8,
    dst: []const u8,
    compiled_policy: *const CompiledPolicy,
) CowError!CloneReport {
    const res = try fallback.cloneTreeFallback(allocator, src, dst, compiled_policy);
    return .{
        .backend = res.backend,
        .entries_cloned = res.entries_cloned,
        .entries_excluded = res.entries_excluded,
        .bytes_logical = res.bytes_logical,
        .fallback_copies = res.fallback_copies,
        .duration_ms = res.duration_ms,
    };
}

/// Cross-platform FD-anchored copy fallback backend.
pub const CopyFallbackBackend = struct {
    var instance_token: u8 = 0;

    fn capabilityImpl(_: *anyopaque) CowCapability {
        return .copy_fallback;
    }

    fn probeSameFsImpl(_: *anyopaque, src: []const u8, dst_parent: []const u8) anyerror!FsProbe {
        const res = try fallback.probeSameFsFallback(src, dst_parent);
        return .{
            .same_fs = res.same_fs,
            .fs_type = res.fs_type,
            .cow_capability = res.cow_capability,
        };
    }

    fn cloneTreeImpl(
        _: *anyopaque,
        allocator: std.mem.Allocator,
        src: []const u8,
        dst: []const u8,
        compiled_policy: *const CompiledPolicy,
    ) anyerror!CloneReport {
        return cloneTreeCopyFallback(allocator, src, dst, compiled_policy);
    }

    fn cloneTreeAtImpl(
        _: *anyopaque,
        allocator: std.mem.Allocator,
        src_fd: Fd,
        dst_parent_fd: Fd,
        dst_base: []const u8,
        compiled_policy: *const CompiledPolicy,
    ) anyerror!CloneReport {
        const res = try fallback.cloneTreeFallbackAt(allocator, src_fd, dst_parent_fd, dst_base, compiled_policy);
        return .{
            .backend = res.backend,
            .entries_cloned = res.entries_cloned,
            .entries_excluded = res.entries_excluded,
            .bytes_logical = res.bytes_logical,
            .fallback_copies = res.fallback_copies,
            .duration_ms = res.duration_ms,
        };
    }

    fn removeSubtreeImpl(_: *anyopaque, allowed_root_path: []const u8, rel_subpath: []const u8) anyerror!void {
        return posix.removeSubtree(allowed_root_path, rel_subpath);
    }

    pub const vtable: CowBackend.VTable = .{
        .capability = capabilityImpl,
        .probeSameFs = probeSameFsImpl,
        .cloneTree = cloneTreeImpl,
        .cloneTreeAt = cloneTreeAtImpl,
        .removeSubtree = removeSubtreeImpl,
    };

    pub fn backend() CowBackend {
        return .{ .ptr = @ptrCast(&instance_token), .vtable = &vtable };
    }
};

/// macOS APFS `clonefileat` backend.
pub const ApfsBackend = if (builtin.os.tag == .macos) struct {
    var instance_token: u8 = 0;

    fn capabilityImpl(_: *anyopaque) CowCapability {
        return .apfs_clonefile;
    }

    fn probeSameFsImpl(_: *anyopaque, src: []const u8, dst_parent: []const u8) anyerror!FsProbe {
        const res = try macos.probeFs(src, dst_parent);
        return .{
            .same_fs = res.same_fs,
            .fs_type = res.fs_type,
            .cow_capability = res.cow_capability,
        };
    }

    fn cloneTreeImpl(
        _: *anyopaque,
        allocator: std.mem.Allocator,
        src: []const u8,
        dst: []const u8,
        compiled_policy: *const CompiledPolicy,
    ) anyerror!CloneReport {
        const res = try macos.cloneTree(allocator, src, dst, compiled_policy);
        return .{
            .backend = res.backend,
            .entries_cloned = res.entries_cloned,
            .entries_excluded = res.entries_excluded,
            .bytes_logical = res.bytes_logical,
            .fallback_copies = res.fallback_copies,
            .duration_ms = res.duration_ms,
        };
    }

    fn cloneTreeAtImpl(
        _: *anyopaque,
        allocator: std.mem.Allocator,
        src_fd: Fd,
        dst_parent_fd: Fd,
        dst_base: []const u8,
        compiled_policy: *const CompiledPolicy,
    ) anyerror!CloneReport {
        const res = try macos.cloneTreeAt(allocator, src_fd, dst_parent_fd, dst_base, compiled_policy);
        return .{
            .backend = res.backend,
            .entries_cloned = res.entries_cloned,
            .entries_excluded = res.entries_excluded,
            .bytes_logical = res.bytes_logical,
            .fallback_copies = res.fallback_copies,
            .duration_ms = res.duration_ms,
        };
    }

    fn removeSubtreeImpl(_: *anyopaque, allowed_root_path: []const u8, rel_subpath: []const u8) anyerror!void {
        return posix.removeSubtree(allowed_root_path, rel_subpath);
    }

    pub const vtable: CowBackend.VTable = .{
        .capability = capabilityImpl,
        .probeSameFs = probeSameFsImpl,
        .cloneTree = cloneTreeImpl,
        .cloneTreeAt = cloneTreeAtImpl,
        .removeSubtree = removeSubtreeImpl,
    };

    pub fn backend() CowBackend {
        return .{ .ptr = @ptrCast(&instance_token), .vtable = &vtable };
    }
} else struct {};

/// Linux `FICLONE` backend (cross-compiles cleanly on x86_64/aarch64 musl).
pub const LinuxFicloneBackend = if (builtin.os.tag == .linux) struct {
    var instance_token: u8 = 0;

    fn capabilityImpl(_: *anyopaque) CowCapability {
        return .linux_ficlone;
    }

    fn probeSameFsImpl(_: *anyopaque, src: []const u8, dst_parent: []const u8) anyerror!FsProbe {
        const res = try linux.probeFs(src, dst_parent);
        return .{
            .same_fs = res.same_fs,
            .fs_type = res.fs_type,
            .cow_capability = res.cow_capability,
        };
    }

    fn cloneTreeImpl(
        _: *anyopaque,
        allocator: std.mem.Allocator,
        src: []const u8,
        dst: []const u8,
        compiled_policy: *const CompiledPolicy,
    ) anyerror!CloneReport {
        const res = try linux.cloneTree(allocator, src, dst, compiled_policy);
        return .{
            .backend = res.backend,
            .entries_cloned = res.entries_cloned,
            .entries_excluded = res.entries_excluded,
            .bytes_logical = res.bytes_logical,
            .fallback_copies = res.fallback_copies,
            .duration_ms = res.duration_ms,
        };
    }

    fn cloneTreeAtImpl(
        _: *anyopaque,
        allocator: std.mem.Allocator,
        src_fd: Fd,
        dst_parent_fd: Fd,
        dst_base: []const u8,
        compiled_policy: *const CompiledPolicy,
    ) anyerror!CloneReport {
        const res = try linux.cloneTreeAt(allocator, src_fd, dst_parent_fd, dst_base, compiled_policy);
        return .{
            .backend = res.backend,
            .entries_cloned = res.entries_cloned,
            .entries_excluded = res.entries_excluded,
            .bytes_logical = res.bytes_logical,
            .fallback_copies = res.fallback_copies,
            .duration_ms = res.duration_ms,
        };
    }

    fn removeSubtreeImpl(_: *anyopaque, allowed_root_path: []const u8, rel_subpath: []const u8) anyerror!void {
        return posix.removeSubtree(allowed_root_path, rel_subpath);
    }

    pub const vtable: CowBackend.VTable = .{
        .capability = capabilityImpl,
        .probeSameFs = probeSameFsImpl,
        .cloneTree = cloneTreeImpl,
        .cloneTreeAt = cloneTreeAtImpl,
        .removeSubtree = removeSubtreeImpl,
    };

    pub fn backend() CowBackend {
        return .{ .ptr = @ptrCast(&instance_token), .vtable = &vtable };
    }
} else struct {};

/// Return the default `CowBackend` for the host operating system.
pub fn nativeBackend() CowBackend {
    return switch (builtin.os.tag) {
        .macos => ApfsBackend.backend(),
        .linux => LinuxFicloneBackend.backend(),
        else => CopyFallbackBackend.backend(),
    };
}

test {
    _ = policy;
    _ = parallel_walk;
    std.testing.refAllDecls(@This());
    if (builtin.os.tag == .macos) {
        std.testing.refAllDecls(macos);
        std.testing.refAllDecls(ApfsBackend);
    } else if (builtin.os.tag == .linux) {
        std.testing.refAllDecls(linux);
        std.testing.refAllDecls(LinuxFicloneBackend);
    }
    std.testing.refAllDecls(CopyFallbackBackend);
}

test "CowBackend vtable dispatch and distinct CowError variants" {
    const Dummy = struct {
        fn capability(_: *anyopaque) CowCapability {
            return .apfs_clonefile;
        }
        fn probe(_: *anyopaque, _: []const u8, _: []const u8) anyerror!FsProbe {
            return .{ .same_fs = true, .fs_type = "apfs", .cow_capability = .apfs_clonefile };
        }
        fn clone(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
            _: []const u8,
            _: *const CompiledPolicy,
        ) anyerror!CloneReport {
            return .{
                .backend = .apfs_clonefile,
                .entries_cloned = 10,
                .entries_excluded = 2,
                .bytes_logical = 4096,
                .fallback_copies = 0,
                .duration_ms = 1,
            };
        }
        fn cloneAt(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: Fd,
            _: Fd,
            _: []const u8,
            _: *const CompiledPolicy,
        ) anyerror!CloneReport {
            return .{
                .backend = .apfs_clonefile,
                .entries_cloned = 10,
                .entries_excluded = 2,
                .bytes_logical = 4096,
                .fallback_copies = 0,
                .duration_ms = 1,
            };
        }
        fn removeSub(_: *anyopaque, _: []const u8, rel_subpath: []const u8) anyerror!void {
            if (std.mem.indexOf(u8, rel_subpath, "..") != null) return CowError.SymlinkEscape;
        }

        const vtable: CowBackend.VTable = .{
            .capability = capability,
            .probeSameFs = probe,
            .cloneTree = clone,
            .cloneTreeAt = cloneAt,
            .removeSubtree = removeSub,
        };
    };

    var dummy: u8 = 0;
    const backend: CowBackend = .{ .ptr = @ptrCast(&dummy), .vtable = &Dummy.vtable };
    const compiled_policy: CompiledPolicy = .{};

    try std.testing.expectEqual(CowCapability.apfs_clonefile, backend.capability());
    const fs_probe = try backend.probeSameFs("/a", "/b");
    try std.testing.expect(fs_probe.same_fs);
    const report = try backend.cloneTree(std.testing.allocator, "/a", "/b", &compiled_policy);
    try std.testing.expectEqual(BackendUsed.apfs_clonefile, report.backend);
    try std.testing.expectEqual(@as(u64, 10), report.entries_cloned);
    try backend.removeSubtree("/allowed", "nodes/n_1/work");
    try std.testing.expectError(CowError.SymlinkEscape, backend.removeSubtree("/allowed", "../escape"));
    try std.testing.expect(CowError.CrossDeviceExdev != CowError.UnsupportedCapability);
}

fn createTestSourceTree(dir: std.Io.Dir, io: std.Io, outside_secret_abs: []const u8) !void {
    try dir.createDirPath(io, "src/nested");
    try dir.createDirPath(io, ".git");
    try dir.createDirPath(io, "build");
    try dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "pub fn main() void {}\n" });
    try dir.writeFile(io, .{ .sub_path = "src/nested/helper.zig", .data = "pub const x = 42;\n" });
    try dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    try dir.writeFile(io, .{ .sub_path = "build/cache.txt", .data = "cached\n" });
    try dir.symLink(io, "does-not-exist-target", "src/dangling_link", .{});
    try dir.symLink(io, outside_secret_abs, "src/outside_link", .{});
    try dir.symLink(io, "nested/helper.zig", "top_link", .{});
}

fn assertClonedTreeInvariants(
    allocator: std.mem.Allocator,
    io: std.Io,
    src_abs: []const u8,
    dst_abs: []const u8,
    outside_secret_abs: []const u8,
    expect_spotlight_marker: bool,
) !void {
    var dst_dir = try std.Io.Dir.openDirAbsolute(io, dst_abs, .{ .iterate = true, .follow_symlinks = false });
    defer dst_dir.close(io);

    // Excluded directories must not exist.
    try std.testing.expectError(error.FileNotFound, dst_dir.statFile(io, ".git", .{ .follow_symlinks = false }));
    try std.testing.expectError(error.FileNotFound, dst_dir.statFile(io, "build", .{ .follow_symlinks = false }));

    // Pure tree clone: must not inject `.metadata_never_index` inside the cloned Git worktree
    // (CLI places Spotlight exclusion in `<ws_root>/` and `<node_id>/` above `work/`).
    _ = expect_spotlight_marker;
    try std.testing.expectError(error.FileNotFound, dst_dir.statFile(io, ".metadata_never_index", .{ .follow_symlinks = false }));

    // Source files exist with distinct inode and identical contents.
    const src_main_path = try std.Io.Dir.path.join(allocator, &.{ src_abs, "src/main.zig" });
    defer allocator.free(src_main_path);
    const dst_main_path = try std.Io.Dir.path.join(allocator, &.{ dst_abs, "src/main.zig" });
    defer allocator.free(dst_main_path);

    const src_meta = try posix.statPathFollow(src_main_path);
    const dst_meta = try posix.statPathFollow(dst_main_path);
    try std.testing.expect(src_meta.ino != dst_meta.ino);

    const content = try dst_dir.readFileAlloc(io, "src/main.zig", allocator, .limited(4096));
    defer allocator.free(content);
    try std.testing.expectEqualStrings("pub fn main() void {}\n", content);

    const nested = try dst_dir.readFileAlloc(io, "src/nested/helper.zig", allocator, .limited(4096));
    defer allocator.free(nested);
    try std.testing.expectEqualStrings("pub const x = 42;\n", nested);

    // Symlinks must be preserved verbatim, never dereferenced.
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dangling_len = try dst_dir.readLink(io, "src/dangling_link", &link_buf);
    try std.testing.expectEqualStrings("does-not-exist-target", link_buf[0..dangling_len]);

    const outside_len = try dst_dir.readLink(io, "src/outside_link", &link_buf);
    try std.testing.expectEqualStrings(outside_secret_abs, link_buf[0..outside_len]);
    const outside_stat = try dst_dir.statFile(io, "src/outside_link", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, outside_stat.kind);

    const top_len = try dst_dir.readLink(io, "top_link", &link_buf);
    try std.testing.expectEqualStrings("nested/helper.zig", link_buf[0..top_len]);
}

test "native APFS cloneTree and CopyFallbackBackend satisfy full invariants" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "untouched" });
    try tmp.dir.createDirPath(io, "src");

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root_abs);
    const outside_secret_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "outside/secret.txt" });
    defer allocator.free(outside_secret_abs);
    const src_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "src" });
    defer allocator.free(src_abs);

    var src_dir = try tmp.dir.openDir(io, "src", .{ .follow_symlinks = false });
    defer src_dir.close(io);
    try createTestSourceTree(src_dir, io, outside_secret_abs);

    const rules = [_]core.PolicyRule{
        .{ .rel_pattern = "build", .policy = .ephemeral, .source_rule = "adapter:cpp" },
    };
    const compiled_policy: CompiledPolicy = .{ .rules = &rules };

    // 1. CopyFallbackBackend test (always runs on every OS).
    const fb_dst_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "dst_fallback" });
    defer allocator.free(fb_dst_abs);
    const fb = CopyFallbackBackend.backend();
    const fb_probe = try fb.probeSameFs(src_abs, root_abs);
    try std.testing.expect(fb_probe.same_fs);
    try std.testing.expectEqual(CowCapability.copy_fallback, fb_probe.cow_capability);

    const fb_report = try fb.cloneTree(allocator, src_abs, fb_dst_abs, &compiled_policy);
    try std.testing.expectEqual(BackendUsed.copy_fallback, fb_report.backend);
    try std.testing.expectEqual(@as(u64, 2), fb_report.entries_excluded);
    try std.testing.expect(fb_report.fallback_copies >= 2);
    try assertClonedTreeInvariants(allocator, io, src_abs, fb_dst_abs, outside_secret_abs, false);

    // Direct cloneTreeCopyFallback helper matches CopyFallbackBackend behavior.
    const helper_dst_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "dst_fallback_helper" });
    defer allocator.free(helper_dst_abs);
    const helper_report = try cloneTreeCopyFallback(allocator, src_abs, helper_dst_abs, &compiled_policy);
    try std.testing.expectEqual(BackendUsed.copy_fallback, helper_report.backend);
    try std.testing.expectEqual(@as(u64, 2), helper_report.entries_excluded);
    try std.testing.expect(helper_report.fallback_copies >= 2);
    try assertClonedTreeInvariants(allocator, io, src_abs, helper_dst_abs, outside_secret_abs, false);

    // 2. Native backend test (macOS APFS clonefileat).
    if (builtin.os.tag == .macos) {
        const native_dst_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "dst_apfs" });
        defer allocator.free(native_dst_abs);
        const nb = nativeBackend();
        const probe = try nb.probeSameFs(src_abs, root_abs);
        try std.testing.expect(probe.same_fs);
        try std.testing.expectEqualStrings("apfs", probe.fs_type);
        try std.testing.expectEqual(CowCapability.apfs_clonefile, probe.cow_capability);

        const report = try nb.cloneTree(allocator, src_abs, native_dst_abs, &compiled_policy);
        try std.testing.expectEqual(BackendUsed.apfs_clonefile, report.backend);
        try std.testing.expectEqual(@as(u64, 2), report.entries_excluded);
        try std.testing.expectEqual(@as(u64, 0), report.fallback_copies);
        try assertClonedTreeInvariants(allocator, io, src_abs, native_dst_abs, outside_secret_abs, true);

        // FD-anchored cloneTreeAt matches cloneTree invariants without pathname re-resolution.
        var src_open = try tmp.dir.openDir(io, "src", .{ .follow_symlinks = false });
        defer src_open.close(io);
        var dst_parent_open = try tmp.dir.openDir(io, ".", .{ .follow_symlinks = false });
        defer dst_parent_open.close(io);
        const at_report = try nb.cloneTreeAt(allocator, src_open.handle, dst_parent_open.handle, "dst_apfs_at", &compiled_policy);
        try std.testing.expectEqual(BackendUsed.apfs_clonefile, at_report.backend);
        const at_dst_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "dst_apfs_at" });
        defer allocator.free(at_dst_abs);
        try assertClonedTreeInvariants(allocator, io, src_abs, at_dst_abs, outside_secret_abs, true);

        // Verify staging temp dir was cleaned up.
        var root_iter = try tmp.dir.openDir(io, ".", .{ .iterate = true });
        defer root_iter.close(io);
        var it = root_iter.iterate();
        while (try it.next(io)) |e| {
            try std.testing.expect(!std.mem.startsWith(u8, e.name, ".work.tmp."));
        }
    }
}

test "cloneFilePreserveMtime preserves exact nanosecond mtime and distinct inode" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "index.src", .data = "DIRCfake-index-payload" });
    try tmp.dir.symLink(io, "index.src", "index.link", .{});
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root_abs);
    const src_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "index.src" });
    defer allocator.free(src_abs);
    const dst_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "index.dst" });
    defer allocator.free(dst_abs);
    const link_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "index.link" });
    defer allocator.free(link_abs);

    // Pin an explicit historical nanosecond timestamp to detect any rounding or clobbering.
    const target_meta: posix.FileMeta = .{
        .dev = 0,
        .ino = 0,
        .mode = 0o644,
        .size = 0,
        .atime_sec = 1_700_000_123,
        .atime_nsec = 456_789_012,
        .mtime_sec = 1_700_000_456,
        .mtime_nsec = 987_654_321,
        .kind = .file,
    };
    const root_fd = try posix.openDirPathNoFollow(root_abs);
    defer posix.closeFd(root_fd);
    try posix.setPathTimesNoFollow(root_fd, "index.src", target_meta);

    const before = try posix.statPathFollow(src_abs);
    try cloneFilePreserveMtime(src_abs, dst_abs);
    const after = try posix.statPathFollow(dst_abs);

    try std.testing.expect(before.ino != after.ino);
    try std.testing.expectEqual(before.mtime_sec, after.mtime_sec);
    try std.testing.expectEqual(before.mtime_nsec, after.mtime_nsec);

    const copied = try tmp.dir.readFileAlloc(io, "index.dst", allocator, .limited(1024));
    defer allocator.free(copied);
    try std.testing.expectEqualStrings("DIRCfake-index-payload", copied);

    // Overwriting an existing destination should succeed atomically and still preserve mtime.
    try cloneFilePreserveMtime(src_abs, dst_abs);
    const overwritten = try posix.statPathFollow(dst_abs);
    try std.testing.expectEqual(before.mtime_sec, overwritten.mtime_sec);
    try std.testing.expectEqual(before.mtime_nsec, overwritten.mtime_nsec);

    // Symlink source must be rejected without dereferencing.
    try std.testing.expectError(CowError.SymlinkEscape, cloneFilePreserveMtime(link_abs, dst_abs));

    // Strict variant preserves exact mtime on same-fs and rejects symlink source.
    const strict_dst_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "index.strict.dst" });
    defer allocator.free(strict_dst_abs);
    try cloneFileStrict(src_abs, strict_dst_abs);
    const strict_after = try posix.statPathFollow(strict_dst_abs);
    try std.testing.expectEqual(before.mtime_sec, strict_after.mtime_sec);
    try std.testing.expectEqual(before.mtime_nsec, strict_after.mtime_nsec);
    try std.testing.expectError(CowError.SymlinkEscape, cloneFileStrict(link_abs, strict_dst_abs));
}

test "removeSubtree resists traversal, absolute paths, and symlink escapes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "allowed/nodes/n1");
    try tmp.dir.createDirPath(io, "victim");
    try tmp.dir.writeFile(io, .{ .sub_path = "victim/keep.txt", .data = "MUST_SURVIVE" });
    try tmp.dir.writeFile(io, .{ .sub_path = "allowed/nodes/n1/inside.txt", .data = "ok" });

    const base_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base_abs);
    const allowed_abs = try std.Io.Dir.path.join(allocator, &.{ base_abs, "allowed" });
    defer allocator.free(allowed_abs);
    const victim_abs = try std.Io.Dir.path.join(allocator, &.{ base_abs, "victim" });
    defer allocator.free(victim_abs);

    // 1. Traversal and absolute path rejections.
    try std.testing.expectError(CowError.SymlinkEscape, removeSubtree(allowed_abs, "../escape"));
    try std.testing.expectError(CowError.SymlinkEscape, removeSubtree(allowed_abs, "nodes/../../victim"));
    try std.testing.expectError(CowError.SymlinkEscape, removeSubtree(allowed_abs, "/abs"));
    try std.testing.expectError(CowError.SymlinkEscape, removeSubtree(allowed_abs, ""));
    try std.testing.expectError(CowError.SymlinkEscape, removeSubtree(allowed_abs, "."));
    try std.testing.expectError(CowError.SymlinkEscape, removeSubtree(allowed_abs, "nodes/./n1"));

    // 2. Intermediate directory replaced by symlink pointing to outside victim dir.
    var allowed_dir = try tmp.dir.openDir(io, "allowed", .{ .follow_symlinks = false });
    defer allowed_dir.close(io);
    try allowed_dir.symLink(io, victim_abs, "sym_mid", .{});

    try std.testing.expectError(CowError.SymlinkEscape, removeSubtree(allowed_abs, "sym_mid/keep.txt"));
    const victim_after_mid = try tmp.dir.readFileAlloc(io, "victim/keep.txt", allocator, .limited(64));
    defer allocator.free(victim_after_mid);
    try std.testing.expectEqualStrings("MUST_SURVIVE", victim_after_mid);

    // 3. Symlink inside target subtree pointing to outside victim dir: delete ONLY the symlink.
    try allowed_dir.symLink(io, victim_abs, "nodes/n1/escape_link", .{});
    try removeSubtree(allowed_abs, "nodes/n1");

    try std.testing.expectError(error.FileNotFound, allowed_dir.statFile(io, "nodes/n1", .{ .follow_symlinks = false }));
    const victim_after_sub = try tmp.dir.readFileAlloc(io, "victim/keep.txt", allocator, .limited(64));
    defer allocator.free(victim_after_sub);
    try std.testing.expectEqualStrings("MUST_SURVIVE", victim_after_sub);
}

test "linux fsInfoFromMagic and selectBackendUsed report fallback accurately" {
    const linux_mod = @import("linux.zig");

    const btrfs = linux_mod.fsInfoFromMagic(linux_mod.BTRFS_SUPER_MAGIC);
    try std.testing.expectEqualStrings("btrfs", btrfs.fs_type);
    try std.testing.expectEqual(CowCapability.linux_ficlone, btrfs.cow_capability);

    const xfs = linux_mod.fsInfoFromMagic(linux_mod.XFS_SUPER_MAGIC);
    try std.testing.expectEqualStrings("xfs", xfs.fs_type);
    try std.testing.expectEqual(CowCapability.linux_ficlone, xfs.cow_capability);

    const bcachefs = linux_mod.fsInfoFromMagic(linux_mod.BCACHEFS_SUPER_MAGIC);
    try std.testing.expectEqualStrings("bcachefs", bcachefs.fs_type);
    try std.testing.expectEqual(CowCapability.linux_ficlone, bcachefs.cow_capability);

    const ext4 = linux_mod.fsInfoFromMagic(linux_mod.EXT4_SUPER_MAGIC);
    try std.testing.expectEqualStrings("ext4", ext4.fs_type);
    try std.testing.expectEqual(CowCapability.copy_fallback, ext4.cow_capability);

    const other = linux_mod.fsInfoFromMagic(0);
    try std.testing.expectEqualStrings("other", other.fs_type);
    try std.testing.expectEqual(CowCapability.copy_fallback, other.cow_capability);

    try std.testing.expectEqual(BackendUsed.linux_ficlone, linux_mod.selectBackendUsed(0, .linux_ficlone));
    try std.testing.expectEqual(BackendUsed.copy_fallback, linux_mod.selectBackendUsed(1, .linux_ficlone));
    try std.testing.expectEqual(BackendUsed.copy_fallback, linux_mod.selectBackendUsed(0, .copy_fallback));
    try std.testing.expectEqual(BackendUsed.copy_fallback, linux_mod.selectBackendUsed(2, .copy_fallback));
}

test "cloneTree and removeSubtree handle read-only 0o555 directories and 0o444 files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/ro_outer/ro_inner");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/ro_outer/ro_inner/readonly.txt", .data = "immutable-data\n" });

    const base_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base_abs);
    const src_abs = try std.Io.Dir.path.join(allocator, &.{ base_abs, "src" });
    defer allocator.free(src_abs);
    const dst_native_abs = try std.Io.Dir.path.join(allocator, &.{ base_abs, "dst_native" });
    defer allocator.free(dst_native_abs);
    const dst_fallback_abs = try std.Io.Dir.path.join(allocator, &.{ base_abs, "dst_fallback" });
    defer allocator.free(dst_fallback_abs);

    // Lock down permissions on file and nested dirs to 0o444 / 0o555, and restore on defer so tmp.cleanup() succeeds.
    const ro_outer_path = try std.Io.Dir.path.join(allocator, &.{ src_abs, "ro_outer" });
    defer allocator.free(ro_outer_path);
    const ro_inner_path = try std.Io.Dir.path.join(allocator, &.{ ro_outer_path, "ro_inner" });
    defer allocator.free(ro_inner_path);

    const outer_fd = try posix.openDirPathNoFollow(ro_outer_path);
    defer {
        posix.fchmodFd(outer_fd, 0o755) catch {};
        posix.closeFd(outer_fd);
    }
    const sub_fd = try posix.openDirPathNoFollow(ro_inner_path);
    defer {
        posix.fchmodFd(sub_fd, 0o755) catch {};
        posix.closeFd(sub_fd);
    }
    const file_fd = try posix.openFileReadNoFollow(sub_fd, "readonly.txt");
    defer posix.closeFd(file_fd);
    try posix.fchmodFd(file_fd, 0o444);
    try posix.fchmodFd(sub_fd, 0o555);
    try posix.fchmodFd(outer_fd, 0o555);

    const empty_policy: CompiledPolicy = .{ .rules = &.{} };
    const walk_rules = [_]core.PolicyRule{
        .{ .rel_pattern = "ro_outer/ignored_ephemeral", .policy = .ephemeral, .source_rule = "test" },
    };
    const walk_policy: CompiledPolicy = .{ .rules = &walk_rules };

    const dst_native_walk_abs = try std.Io.Dir.path.join(allocator, &.{ base_abs, "dst_native_walk" });
    defer allocator.free(dst_native_walk_abs);

    const native = nativeBackend();
    const native_report = try native.cloneTree(allocator, src_abs, dst_native_abs, &empty_policy);
    try std.testing.expect(native_report.entries_cloned >= 1);

    const native_walk_report = try native.cloneTree(allocator, src_abs, dst_native_walk_abs, &walk_policy);
    try std.testing.expect(native_walk_report.entries_cloned >= 1);

    const fb = CopyFallbackBackend.backend();
    const fb_report = try fb.cloneTree(allocator, src_abs, dst_fallback_abs, &empty_policy);
    try std.testing.expect(fb_report.entries_cloned >= 1);

    const content_native = try tmp.dir.readFileAlloc(io, "dst_native/ro_outer/ro_inner/readonly.txt", allocator, .limited(64));
    defer allocator.free(content_native);
    try std.testing.expectEqualStrings("immutable-data\n", content_native);

    const content_walk = try tmp.dir.readFileAlloc(io, "dst_native_walk/ro_outer/ro_inner/readonly.txt", allocator, .limited(64));
    defer allocator.free(content_walk);
    try std.testing.expectEqualStrings("immutable-data\n", content_walk);

    const content_fb = try tmp.dir.readFileAlloc(io, "dst_fallback/ro_outer/ro_inner/readonly.txt", allocator, .limited(64));
    defer allocator.free(content_fb);
    try std.testing.expectEqualStrings("immutable-data\n", content_fb);

    // Verify original 0o555 directory permissions are restored on both walk-cloned and fallback-cloned trees.
    for ([_][]const u8{
        "dst_native_walk/ro_outer",
        "dst_native_walk/ro_outer/ro_inner",
        "dst_fallback/ro_outer",
        "dst_fallback/ro_outer/ro_inner",
    }) |rel| {
        const st = try tmp.dir.statFile(io, rel, .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(u32, 0o555), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    }

    // All cloned trees (even with restored 0o555 dirs) must delete cleanly via removeSubtree.
    try removeSubtree(base_abs, "dst_native");
    try removeSubtree(base_abs, "dst_native_walk");
    try removeSubtree(base_abs, "dst_fallback");
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "dst_native", .{ .follow_symlinks = false }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "dst_native_walk", .{ .follow_symlinks = false }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "dst_fallback", .{ .follow_symlinks = false }));
}

test "availableDiskBytes returns positive bytes for current directory" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const avail = try availableDiskBytes(".");
    try std.testing.expect(avail > 0);
}

test "excludeFromTimeMachine sets sticky xattr quickly without following symlinks" {
    if (builtin.os.tag != .macos) return;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "real_dir");
    try tmp.dir.createDirPath(io, "target_dir");
    try tmp.dir.symLink(io, "target_dir", "dir_link", .{});

    const base_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base_abs);
    const real_abs = try std.Io.Dir.path.join(allocator, &.{ base_abs, "real_dir" });
    defer allocator.free(real_abs);
    const target_abs = try std.Io.Dir.path.join(allocator, &.{ base_abs, "target_dir" });
    defer allocator.free(target_abs);
    const link_abs = try std.Io.Dir.path.join(allocator, &.{ base_abs, "dir_link" });
    defer allocator.free(link_abs);

    const t0 = posix.nowMs();
    excludeFromTimeMachine(real_abs);
    const elapsed_ms = posix.nowMs() -| t0;
    try std.testing.expect(elapsed_ms < 500);

    const real_z = try allocator.dupeZ(u8, real_abs);
    defer allocator.free(real_z);
    var buf: [128]u8 = undefined;
    const got_len = macos.getxattr(real_z, macos.tm_exclude_xattr_name, &buf, buf.len, 0, macos.XATTR_NOFOLLOW);
    try std.testing.expectEqual(@as(isize, macos.tm_exclude_bplist.len), got_len);
    try std.testing.expectEqualSlices(u8, &macos.tm_exclude_bplist, buf[0..@intCast(got_len)]);

    // Calling on a symlink must not propagate the xattr to its target directory.
    excludeFromTimeMachine(link_abs);
    const target_z = try allocator.dupeZ(u8, target_abs);
    defer allocator.free(target_z);
    const target_len = macos.getxattr(target_z, macos.tm_exclude_xattr_name, &buf, buf.len, 0, macos.XATTR_NOFOLLOW);
    try std.testing.expect(target_len < 0);
}
