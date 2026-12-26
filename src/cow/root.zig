//! Block-level CoW storage engine vtable interface (DESIGN.md §4.1, Gate 0 v1.1).
//! Dependency rule (DESIGN.md §2.2): depends ONLY on `core`.

const std = @import("std");
const core = @import("core");

pub const CowCapability = core.CowCapability;
pub const BackendUsed = core.BackendUsed;
pub const CompiledPolicy = core.CompiledPolicy;

/// Distinct storage errors (Astra #2): `CrossDeviceExdev` (e.g. ext4 -> Btrfs loopback pool)
/// must NEVER be conflated with `UnsupportedCapability` or symlink escape errors.
pub const CowError = error{
    CrossDeviceExdev,
    UnsupportedCapability,
    SymlinkEscape,
    NotFound,
    IoFailed,
    OutOfMemory,
};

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
        /// FD-anchored subtree deletion (Astra #2): implementations open `allowed_root_path`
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
        policy: *const CompiledPolicy,
    ) anyerror!CloneReport {
        return self.vtable.cloneTree(self.ptr, allocator, src, dst, policy);
    }

    pub fn removeSubtree(
        self: CowBackend,
        allowed_root_path: []const u8,
        rel_subpath: []const u8,
    ) anyerror!void {
        return self.vtable.removeSubtree(self.ptr, allowed_root_path, rel_subpath);
    }
};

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
        fn removeSub(_: *anyopaque, _: []const u8, rel_subpath: []const u8) anyerror!void {
            if (std.mem.indexOf(u8, rel_subpath, "..") != null) return CowError.SymlinkEscape;
        }

        const vtable: CowBackend.VTable = .{
            .capability = capability,
            .probeSameFs = probe,
            .cloneTree = clone,
            .removeSubtree = removeSub,
        };
    };

    var dummy: u8 = 0;
    const backend: CowBackend = .{ .ptr = @ptrCast(&dummy), .vtable = &Dummy.vtable };
    const policy: CompiledPolicy = .{};

    try std.testing.expectEqual(CowCapability.apfs_clonefile, backend.capability());
    const fs_probe = try backend.probeSameFs("/a", "/b");
    try std.testing.expect(fs_probe.same_fs);
    const report = try backend.cloneTree(std.testing.allocator, "/a", "/b", &policy);
    try std.testing.expectEqual(BackendUsed.apfs_clonefile, report.backend);
    try std.testing.expectEqual(@as(u64, 10), report.entries_cloned);
    try backend.removeSubtree("/allowed", "nodes/n_1/work");
    try std.testing.expectError(CowError.SymlinkEscape, backend.removeSubtree("/allowed", "../escape"));
    try std.testing.expect(CowError.CrossDeviceExdev != CowError.UnsupportedCapability);
}
