//! Block-level CoW storage engine vtable interface (DESIGN.md §4.1).
//! Dependency rule (DESIGN.md §2.2): depends ONLY on `core`.

const std = @import("std");
const core = @import("core");

pub const BackendKind = core.BackendKind;
pub const CompiledPolicy = core.CompiledPolicy;

pub const CloneReport = struct {
    backend: BackendKind,
    entries_cloned: u64,
    entries_excluded: u64,
    bytes_logical: u64,
    fallback_copies: u64,
    duration_ms: u64,
};

pub const FsProbe = struct {
    same_fs: bool,
    fs_type: []const u8,
    cow_capability: BackendKind,
};

pub const CowBackend = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        kind: *const fn (ptr: *anyopaque) BackendKind,
        probeSameFs: *const fn (ptr: *anyopaque, src: []const u8, dst_parent: []const u8) anyerror!FsProbe,
        /// Clone src -> dst according to compiled policy, short-circuiting excluded dirs before cloning.
        cloneTree: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            src: []const u8,
            dst: []const u8,
            policy: *const CompiledPolicy,
        ) anyerror!CloneReport,
        /// Safely delete target strictly inside allowed_root (no symlink escape).
        removeTree: *const fn (ptr: *anyopaque, target: []const u8, allowed_root: []const u8) anyerror!void,
    };

    pub fn kind(self: CowBackend) BackendKind {
        return self.vtable.kind(self.ptr);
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

    pub fn removeTree(self: CowBackend, target: []const u8, allowed_root: []const u8) anyerror!void {
        return self.vtable.removeTree(self.ptr, target, allowed_root);
    }
};

test "CowBackend vtable dispatch smoke test" {
    const Dummy = struct {
        fn kind(_: *anyopaque) BackendKind {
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
        fn remove(_: *anyopaque, _: []const u8, _: []const u8) anyerror!void {}

        const vtable: CowBackend.VTable = .{
            .kind = kind,
            .probeSameFs = probe,
            .cloneTree = clone,
            .removeTree = remove,
        };
    };

    var dummy: u8 = 0;
    const backend: CowBackend = .{ .ptr = @ptrCast(&dummy), .vtable = &Dummy.vtable };
    const policy: CompiledPolicy = .{};

    try std.testing.expectEqual(BackendKind.apfs_clonefile, backend.kind());
    const fs_probe = try backend.probeSameFs("/a", "/b");
    try std.testing.expect(fs_probe.same_fs);
    const report = try backend.cloneTree(std.testing.allocator, "/a", "/b", &policy);
    try std.testing.expectEqual(@as(u64, 10), report.entries_cloned);
    try backend.removeTree("/b/work", "/b");
}
