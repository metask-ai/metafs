//! FD-anchored, bounded-concurrency BFS directory and file tree cloner.
//! Safe across Linux and macOS; zero symlink following and strict FD bounds (`<= 4*W + 2`).

const std = @import("std");
const core = @import("core");
const policy_mod = @import("policy.zig");
const posix = @import("posix_fs.zig");

pub const CowError = posix.CowError;
pub const CompiledPolicy = core.CompiledPolicy;

/// Minimal thread-safe `std.mem.Allocator` wrapper backed by a spinlock.
/// Keeps caller-supplied non-thread-safe allocators (e.g. `ArenaAllocator` in `main.zig`)
/// safe across worker threads while preserving leak tracking under `std.testing.allocator`.
pub const SpinLockedAllocator = struct {
    child: std.mem.Allocator,
    locked: std.atomic.Value(u8) = .init(0),

    pub fn init(child: std.mem.Allocator) SpinLockedAllocator {
        return .{ .child = child, .locked = .init(0) };
    }

    fn lock(self: *SpinLockedAllocator) void {
        while (self.locked.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *SpinLockedAllocator) void {
        self.locked.store(0, .release);
    }

    pub fn allocator(self: *SpinLockedAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = allocImpl,
        .resize = resizeImpl,
        .remap = remapImpl,
        .free = freeImpl,
    };

    fn allocImpl(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *SpinLockedAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        return self.child.vtable.alloc(self.child.ptr, len, alignment, ret_addr);
    }

    fn resizeImpl(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *SpinLockedAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        return self.child.vtable.resize(self.child.ptr, memory, alignment, new_len, ret_addr);
    }

    fn remapImpl(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *SpinLockedAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        return self.child.vtable.remap(self.child.ptr, memory, alignment, new_len, ret_addr);
    }

    fn freeImpl(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *SpinLockedAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        self.child.vtable.free(self.child.ptr, memory, alignment, ret_addr);
    }
};

pub const OpenedRelDir = struct {
    fd: posix.Fd,
    owned: bool,
};

/// Zero-allocation, strictly FD-anchored relative directory opener.
/// Rejects NUL bytes, leading `/`, empty components, `.`, `..`, and any symlink component.
/// Closes every intermediate FD on both success and error.
pub fn openRelDirNoFollow(root_fd: posix.Fd, rel_dir: []const u8) CowError!OpenedRelDir {
    if (rel_dir.len == 0) return .{ .fd = root_fd, .owned = false };
    try posix.validateNoNul(rel_dir);
    if (rel_dir[0] == '/') return CowError.SymlinkEscape;

    var check_it = std.mem.splitScalar(u8, rel_dir, '/');
    while (check_it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) {
            return CowError.SymlinkEscape;
        }
    }

    var cur_fd: posix.Fd = root_fd;
    var owns_cur = false;
    errdefer if (owns_cur) posix.closeFd(cur_fd);

    var comp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var walk_it = std.mem.splitScalar(u8, rel_dir, '/');
    while (walk_it.next()) |comp| {
        const comp_z = try posix.toCStr(&comp_buf, comp);
        const next_fd = try posix.openDirNoFollow(cur_fd, comp_z);
        if (owns_cur) posix.closeFd(cur_fd);
        cur_fd = next_fd;
        owns_cur = true;
    }
    return .{ .fd = cur_fd, .owned = owns_cur };
}

pub const FileCloneOutcome = struct {
    bytes_logical: u64,
    was_fallback: bool,
};

pub const CloneFileFn = *const fn (
    src_dir_fd: posix.Fd,
    dst_dir_fd: posix.Fd,
    name_z: [*:0]const u8,
) CowError!FileCloneOutcome;

pub const CloneStats = struct {
    entries_cloned: u64 = 0,
    entries_excluded: u64 = 0,
    bytes_logical: u64 = 0,
    fallback_copies: u64 = 0,

    pub fn merge(self: *CloneStats, other: CloneStats) void {
        self.entries_cloned += other.entries_cloned;
        self.entries_excluded += other.entries_excluded;
        self.bytes_logical += other.bytes_logical;
        self.fallback_copies += other.fallback_copies;
    }
};

const single_dir_parallel_threshold: usize = 64;
const single_dir_items_per_worker: usize = 32;
const default_max_workers: usize = 8;

const WorkItem = struct {
    name_z: [*:0]const u8,
    kind: posix.FileKind,
};

const FileWorkerSlot = struct {
    stats: CloneStats = .{},
    err: ?CowError = null,
};

const FileFanoutCtx = struct {
    safe_alloc: std.mem.Allocator,
    src_dir_fd: posix.Fd,
    dst_dir_fd: posix.Fd,
    items: []const WorkItem,
    clone_file_fn: CloneFileFn,
    next_idx: std.atomic.Value(usize) = .init(0),
    cancelled: std.atomic.Value(bool) = .init(false),
};

const DirModeRestore = struct {
    rel_path: []u8,
    mode: u32,
};

fn freeModeRestores(safe_alloc: std.mem.Allocator, list: *std.ArrayList(DirModeRestore)) void {
    for (list.items) |item| safe_alloc.free(item.rel_path);
    list.deinit(safe_alloc);
}

fn mergeModeRestoresMove(
    safe_alloc: std.mem.Allocator,
    dst: *std.ArrayList(DirModeRestore),
    src: *std.ArrayList(DirModeRestore),
) CowError!void {
    if (src.items.len == 0) return;
    dst.ensureUnusedCapacity(safe_alloc, src.items.len) catch return CowError.OutOfMemory;
    dst.appendSliceAssumeCapacity(src.items);
    src.clearRetainingCapacity();
}

fn countPathDepth(rel_path: []const u8) usize {
    if (rel_path.len == 0) return 0;
    var depth: usize = 1;
    for (rel_path) |ch| {
        if (ch == '/') depth += 1;
    }
    return depth;
}

fn recordModeRestore(
    safe_alloc: std.mem.Allocator,
    list: *std.ArrayList(DirModeRestore),
    rel_path: []const u8,
    src_mode: u32,
) CowError!void {
    if ((src_mode & 0o700) == 0o700) return;
    const copy = safe_alloc.dupe(u8, rel_path) catch return CowError.OutOfMemory;
    list.append(safe_alloc, .{ .rel_path = copy, .mode = src_mode & 0o777 }) catch {
        safe_alloc.free(copy);
        return CowError.OutOfMemory;
    };
}

const DirWorkerSlot = struct {
    stats: CloneStats = .{},
    next_dirs: std.ArrayList([]u8) = .empty,
    mode_restores: std.ArrayList(DirModeRestore) = .empty,
    err: ?CowError = null,
};

const DirFanoutCtx = struct {
    safe_alloc: std.mem.Allocator,
    src_root_fd: posix.Fd,
    dst_root_fd: posix.Fd,
    dst_dev: u64,
    dst_ino: u64,
    dirs: []const []u8,
    policy: *const CompiledPolicy,
    clone_file_fn: CloneFileFn,
    next_idx: std.atomic.Value(usize) = .init(0),
    cancelled: std.atomic.Value(bool) = .init(false),
};

fn errorPriority(err: CowError) u8 {
    return switch (err) {
        CowError.CrossDeviceExdev => 3,
        CowError.SymlinkEscape => 2,
        else => 1,
    };
}

fn recordBestError(best: *?CowError, err: CowError) void {
    if (best.*) |prev| {
        if (errorPriority(err) > errorPriority(prev)) {
            best.* = err;
        }
    } else {
        best.* = err;
    }
}

fn recordWorkerError(cancelled: *std.atomic.Value(bool), slot_err: *?CowError, err: CowError) void {
    slot_err.* = err;
    cancelled.store(true, .release);
}

fn freeStringList(allocator: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |s| allocator.free(s);
    list.deinit(allocator);
}

fn cloneWorkItem(
    safe_alloc: std.mem.Allocator,
    src_dir_fd: posix.Fd,
    dst_dir_fd: posix.Fd,
    item: WorkItem,
    clone_file_fn: CloneFileFn,
    stats: *CloneStats,
) CowError!void {
    switch (item.kind) {
        .file => {
            const outcome = try clone_file_fn(src_dir_fd, dst_dir_fd, item.name_z);
            stats.entries_cloned += 1;
            stats.bytes_logical += outcome.bytes_logical;
            if (outcome.was_fallback) stats.fallback_copies += 1;
        },
        .symlink => {
            try posix.copySymlinkAt(safe_alloc, src_dir_fd, dst_dir_fd, item.name_z);
            stats.entries_cloned += 1;
        },
        else => unreachable,
    }
}

fn drainFileItems(ctx: *FileFanoutCtx, slot: *FileWorkerSlot) void {
    while (true) {
        if (ctx.cancelled.load(.acquire)) break;
        const idx = ctx.next_idx.fetchAdd(1, .monotonic);
        if (idx >= ctx.items.len) break;
        cloneWorkItem(
            ctx.safe_alloc,
            ctx.src_dir_fd,
            ctx.dst_dir_fd,
            ctx.items[idx],
            ctx.clone_file_fn,
            &slot.stats,
        ) catch |err| {
            recordWorkerError(&ctx.cancelled, &slot.err, err);
            break;
        };
    }
}

fn fileWorkerMain(ctx: *FileFanoutCtx, slot: *FileWorkerSlot) void {
    drainFileItems(ctx, slot);
}

fn processDirInline(
    safe_alloc: std.mem.Allocator,
    src_root_fd: posix.Fd,
    dst_root_fd: posix.Fd,
    dst_dev: u64,
    dst_ino: u64,
    rel_dir: []const u8,
    policy: *const CompiledPolicy,
    clone_file_fn: CloneFileFn,
    cancelled: *const std.atomic.Value(bool),
    out_next_dirs: *std.ArrayList([]u8),
    out_mode_restores: *std.ArrayList(DirModeRestore),
    out_stats: *CloneStats,
) CowError!void {
    const src_dir = try openRelDirNoFollow(src_root_fd, rel_dir);
    defer if (src_dir.owned) posix.closeFd(src_dir.fd);
    const dst_dir = try openRelDirNoFollow(dst_root_fd, rel_dir);
    defer if (dst_dir.owned) posix.closeFd(dst_dir.fd);

    const entries = try posix.readDirEntriesAlloc(safe_alloc, src_dir.fd);
    defer posix.freeDirEntries(safe_alloc, entries);

    for (entries) |entry| {
        if (cancelled.load(.acquire)) break;

        const name_slice = entry.name[0..entry.name.len];
        const rel_path = try posix.joinRelPath(safe_alloc, rel_dir, name_slice);
        var rel_path_owned = true;
        errdefer if (rel_path_owned) safe_alloc.free(rel_path);

        if (policy_mod.isExcluded(rel_path, policy)) {
            out_stats.entries_excluded += 1;
            safe_alloc.free(rel_path);
            rel_path_owned = false;
            continue;
        }

        const kind = entry.kind orelse (try posix.statAtNoFollow(src_dir.fd, entry.name.ptr)).kind;
        switch (kind) {
            .dir => {
                const src_meta = try posix.statAtNoFollow(src_dir.fd, entry.name.ptr);
                if (src_meta.kind != .dir) return CowError.SymlinkEscape;
                if (src_meta.dev == dst_dev and src_meta.ino == dst_ino) return CowError.SymlinkEscape;
                try posix.mkdirAt(dst_dir.fd, entry.name.ptr, src_meta.mode | 0o700);
                try recordModeRestore(safe_alloc, out_mode_restores, rel_path, src_meta.mode);
                out_next_dirs.append(safe_alloc, rel_path) catch return CowError.OutOfMemory;
                rel_path_owned = false;
                out_stats.entries_cloned += 1;
            },
            .file, .symlink => {
                safe_alloc.free(rel_path);
                rel_path_owned = false;
                try cloneWorkItem(
                    safe_alloc,
                    src_dir.fd,
                    dst_dir.fd,
                    .{ .name_z = entry.name.ptr, .kind = kind },
                    clone_file_fn,
                    out_stats,
                );
            },
            .other => {
                safe_alloc.free(rel_path);
                rel_path_owned = false;
            },
        }
    }
}

fn drainDirs(ctx: *DirFanoutCtx, slot: *DirWorkerSlot) void {
    while (true) {
        if (ctx.cancelled.load(.acquire)) break;
        const dir_idx = ctx.next_idx.fetchAdd(1, .monotonic);
        if (dir_idx >= ctx.dirs.len) break;
        processDirInline(
            ctx.safe_alloc,
            ctx.src_root_fd,
            ctx.dst_root_fd,
            ctx.dst_dev,
            ctx.dst_ino,
            ctx.dirs[dir_idx],
            ctx.policy,
            ctx.clone_file_fn,
            &ctx.cancelled,
            &slot.next_dirs,
            &slot.mode_restores,
            &slot.stats,
        ) catch |err| {
            recordWorkerError(&ctx.cancelled, &slot.err, err);
            break;
        };
    }
}

fn dirWorkerMain(ctx: *DirFanoutCtx, slot: *DirWorkerSlot) void {
    drainDirs(ctx, slot);
}

fn processSingleDirWave(
    safe_alloc: std.mem.Allocator,
    src_root_fd: posix.Fd,
    dst_root_fd: posix.Fd,
    dst_dev: u64,
    dst_ino: u64,
    rel_dir: []const u8,
    policy: *const CompiledPolicy,
    clone_file_fn: CloneFileFn,
    max_workers: usize,
    next_dirs: *std.ArrayList([]u8),
    mode_restores: *std.ArrayList(DirModeRestore),
    stats: *CloneStats,
) CowError!void {
    const src_dir = try openRelDirNoFollow(src_root_fd, rel_dir);
    defer if (src_dir.owned) posix.closeFd(src_dir.fd);
    const dst_dir = try openRelDirNoFollow(dst_root_fd, rel_dir);
    defer if (dst_dir.owned) posix.closeFd(dst_dir.fd);

    // Read directory entries exactly once on the main thread (never concurrently on one dir_fd).
    const entries = try posix.readDirEntriesAlloc(safe_alloc, src_dir.fd);
    defer posix.freeDirEntries(safe_alloc, entries);

    var file_items: std.ArrayList(WorkItem) = .empty;
    defer file_items.deinit(safe_alloc);

    for (entries) |entry| {
        const name_slice = entry.name[0..entry.name.len];
        const rel_path = try posix.joinRelPath(safe_alloc, rel_dir, name_slice);
        var rel_path_owned = true;
        errdefer if (rel_path_owned) safe_alloc.free(rel_path);

        if (policy_mod.isExcluded(rel_path, policy)) {
            stats.entries_excluded += 1;
            safe_alloc.free(rel_path);
            rel_path_owned = false;
            continue;
        }

        const kind = entry.kind orelse (try posix.statAtNoFollow(src_dir.fd, entry.name.ptr)).kind;
        switch (kind) {
            .dir => {
                const src_meta = try posix.statAtNoFollow(src_dir.fd, entry.name.ptr);
                if (src_meta.kind != .dir) return CowError.SymlinkEscape;
                if (src_meta.dev == dst_dev and src_meta.ino == dst_ino) return CowError.SymlinkEscape;
                try posix.mkdirAt(dst_dir.fd, entry.name.ptr, src_meta.mode | 0o700);
                try recordModeRestore(safe_alloc, mode_restores, rel_path, src_meta.mode);
                next_dirs.append(safe_alloc, rel_path) catch return CowError.OutOfMemory;
                rel_path_owned = false;
                stats.entries_cloned += 1;
            },
            .file, .symlink => {
                safe_alloc.free(rel_path);
                rel_path_owned = false;
                file_items.append(safe_alloc, .{ .name_z = entry.name.ptr, .kind = kind }) catch return CowError.OutOfMemory;
            },
            .other => {
                safe_alloc.free(rel_path);
                rel_path_owned = false;
            },
        }
    }

    if (file_items.items.len >= single_dir_parallel_threshold and max_workers > 1) {
        const worker_count: usize = @max(@as(usize, 1), @min(max_workers, file_items.items.len / single_dir_items_per_worker));
        if (worker_count > 1) {
            const slots = safe_alloc.alloc(FileWorkerSlot, worker_count) catch return CowError.OutOfMemory;
            defer safe_alloc.free(slots);
            for (slots) |*s| s.* = .{};

            const threads = safe_alloc.alloc(std.Thread, worker_count) catch return CowError.OutOfMemory;
            defer safe_alloc.free(threads);

            var fctx: FileFanoutCtx = .{
                .safe_alloc = safe_alloc,
                .src_dir_fd = src_dir.fd,
                .dst_dir_fd = dst_dir.fd,
                .items = file_items.items,
                .clone_file_fn = clone_file_fn,
            };

            var spawned: usize = 0;
            while (spawned < worker_count) : (spawned += 1) {
                threads[spawned] = std.Thread.spawn(.{}, fileWorkerMain, .{ &fctx, &slots[spawned] }) catch break;
            }
            for (threads[0..spawned]) |t| t.join();

            var inline_slot: FileWorkerSlot = .{};
            if (spawned < worker_count and !fctx.cancelled.load(.acquire)) {
                drainFileItems(&fctx, &inline_slot);
            }

            var best_err: ?CowError = null;
            for (slots[0..spawned]) |s| {
                if (s.err) |e| recordBestError(&best_err, e);
            }
            if (inline_slot.err) |e| recordBestError(&best_err, e);
            if (best_err) |e| return e;

            for (slots[0..spawned]) |s| stats.merge(s.stats);
            stats.merge(inline_slot.stats);
            return;
        }
    }

    for (file_items.items) |item| {
        try cloneWorkItem(safe_alloc, src_dir.fd, dst_dir.fd, item, clone_file_fn, stats);
    }
}

fn mergeStringListMove(
    safe_alloc: std.mem.Allocator,
    dst: *std.ArrayList([]u8),
    src: *std.ArrayList([]u8),
) CowError!void {
    if (src.items.len == 0) return;
    dst.ensureUnusedCapacity(safe_alloc, src.items.len) catch return CowError.OutOfMemory;
    dst.appendSliceAssumeCapacity(src.items);
    src.clearRetainingCapacity();
}

fn processMultiDirWave(
    safe_alloc: std.mem.Allocator,
    src_root_fd: posix.Fd,
    dst_root_fd: posix.Fd,
    dst_dev: u64,
    dst_ino: u64,
    current_dirs: []const []u8,
    policy: *const CompiledPolicy,
    clone_file_fn: CloneFileFn,
    max_workers: usize,
    next_dirs: *std.ArrayList([]u8),
    mode_restores: *std.ArrayList(DirModeRestore),
    stats: *CloneStats,
) CowError!void {
    const worker_count: usize = @min(max_workers, current_dirs.len);
    const slots = safe_alloc.alloc(DirWorkerSlot, worker_count) catch return CowError.OutOfMemory;
    defer safe_alloc.free(slots);
    for (slots) |*s| s.* = .{};
    defer {
        for (slots) |*s| {
            freeStringList(safe_alloc, &s.next_dirs);
            freeModeRestores(safe_alloc, &s.mode_restores);
        }
    }

    const threads = safe_alloc.alloc(std.Thread, worker_count) catch return CowError.OutOfMemory;
    defer safe_alloc.free(threads);

    var dctx: DirFanoutCtx = .{
        .safe_alloc = safe_alloc,
        .src_root_fd = src_root_fd,
        .dst_root_fd = dst_root_fd,
        .dst_dev = dst_dev,
        .dst_ino = dst_ino,
        .dirs = current_dirs,
        .policy = policy,
        .clone_file_fn = clone_file_fn,
    };

    var spawned: usize = 0;
    while (spawned < worker_count) : (spawned += 1) {
        threads[spawned] = std.Thread.spawn(.{}, dirWorkerMain, .{ &dctx, &slots[spawned] }) catch break;
    }
    for (threads[0..spawned]) |t| t.join();

    var inline_slot: DirWorkerSlot = .{};
    defer {
        freeStringList(safe_alloc, &inline_slot.next_dirs);
        freeModeRestores(safe_alloc, &inline_slot.mode_restores);
    }
    if (spawned < worker_count and !dctx.cancelled.load(.acquire)) {
        drainDirs(&dctx, &inline_slot);
    }

    var best_err: ?CowError = null;
    for (slots[0..spawned]) |s| {
        if (s.err) |e| recordBestError(&best_err, e);
    }
    if (inline_slot.err) |e| recordBestError(&best_err, e);
    if (best_err) |e| return e;

    for (slots[0..spawned]) |*s| {
        try mergeStringListMove(safe_alloc, next_dirs, &s.next_dirs);
        try mergeModeRestoresMove(safe_alloc, mode_restores, &s.mode_restores);
        stats.merge(s.stats);
    }
    try mergeStringListMove(safe_alloc, next_dirs, &inline_slot.next_dirs);
    try mergeModeRestoresMove(safe_alloc, mode_restores, &inline_slot.mode_restores);
    stats.merge(inline_slot.stats);
}

/// Level-by-level FD-anchored BFS directory and file tree cloner with bounded worker concurrency.
/// Never holds directory FDs across BFS waves; peak open FDs remain strictly bounded `<= 4*W + 2`.
pub fn cloneTreeParallel(
    allocator: std.mem.Allocator,
    src_root_fd: posix.Fd,
    dst_root_fd: posix.Fd,
    policy: *const CompiledPolicy,
    clone_file_fn: CloneFileFn,
    max_workers_override: ?usize,
) CowError!CloneStats {
    const max_workers: usize = blk: {
        if (max_workers_override) |ovr| {
            break :blk if (ovr == 0) 1 else ovr;
        }
        break :blk @min(@max(std.Thread.getCpuCount() catch 1, 1), default_max_workers);
    };

    var locked_alloc = SpinLockedAllocator.init(allocator);
    const safe_alloc = locked_alloc.allocator();

    const src_root_meta = try posix.statFd(src_root_fd);
    const dst_root_meta = try posix.statFd(dst_root_fd);
    if (src_root_meta.dev == dst_root_meta.dev and src_root_meta.ino == dst_root_meta.ino) {
        return CowError.SymlinkEscape;
    }
    const dst_dev = dst_root_meta.dev;
    const dst_ino = dst_root_meta.ino;

    var current_dirs: std.ArrayList([]u8) = .empty;
    defer freeStringList(safe_alloc, &current_dirs);

    const root_rel = safe_alloc.dupe(u8, "") catch return CowError.OutOfMemory;
    current_dirs.append(safe_alloc, root_rel) catch {
        safe_alloc.free(root_rel);
        return CowError.OutOfMemory;
    };

    var stats: CloneStats = .{};
    var mode_restores: std.ArrayList(DirModeRestore) = .empty;
    defer freeModeRestores(safe_alloc, &mode_restores);
    const never_cancelled: std.atomic.Value(bool) = .init(false);

    while (current_dirs.items.len > 0) {
        var next_dirs: std.ArrayList([]u8) = .empty;
        errdefer freeStringList(safe_alloc, &next_dirs);

        if (current_dirs.items.len == 1) {
            try processSingleDirWave(
                safe_alloc,
                src_root_fd,
                dst_root_fd,
                dst_dev,
                dst_ino,
                current_dirs.items[0],
                policy,
                clone_file_fn,
                max_workers,
                &next_dirs,
                &mode_restores,
                &stats,
            );
        } else if (max_workers > 1) {
            try processMultiDirWave(
                safe_alloc,
                src_root_fd,
                dst_root_fd,
                dst_dev,
                dst_ino,
                current_dirs.items,
                policy,
                clone_file_fn,
                max_workers,
                &next_dirs,
                &mode_restores,
                &stats,
            );
        } else {
            for (current_dirs.items) |rel_dir| {
                try processDirInline(
                    safe_alloc,
                    src_root_fd,
                    dst_root_fd,
                    dst_dev,
                    dst_ino,
                    rel_dir,
                    policy,
                    clone_file_fn,
                    &never_cancelled,
                    &next_dirs,
                    &mode_restores,
                    &stats,
                );
            }
        }

        freeStringList(safe_alloc, &current_dirs);
        current_dirs = next_dirs;
    }

    // Restore original directory modes deepest-first so parent dirs remain writable while children are fchmod'd.
    if (mode_restores.items.len > 0) {
        const SortCtx = struct {
            fn lessThan(_: void, a: DirModeRestore, b: DirModeRestore) bool {
                const da = countPathDepth(a.rel_path);
                const db = countPathDepth(b.rel_path);
                if (da != db) return da > db;
                return std.mem.order(u8, a.rel_path, b.rel_path) == .lt;
            }
        };
        std.mem.sortUnstable(DirModeRestore, mode_restores.items, {}, SortCtx.lessThan);
        for (mode_restores.items) |item| {
            const d = try openRelDirNoFollow(dst_root_fd, item.rel_path);
            defer if (d.owned) posix.closeFd(d.fd);
            try posix.fchmodFd(d.fd, item.mode);
        }
    }

    return stats;
}

// ============================================================================
// Unit Tests
// ============================================================================

fn countOpenFds() usize {
    var count: usize = 0;
    var fd: posix.Fd = 0;
    while (fd < 1024) : (fd += 1) {
        if (posix.is_linux) {
            const rc = std.os.linux.fcntl(fd, std.os.linux.F.GETFD, 0);
            if (std.os.linux.errno(rc) == .SUCCESS) count += 1;
        } else {
            if (std.c.fcntl(fd, std.c.F.GETFD, @as(c_int, 0)) != -1) count += 1;
        }
    }
    return count;
}

fn testCopyFileClone(src_dir_fd: posix.Fd, dst_dir_fd: posix.Fd, name_z: [*:0]const u8) CowError!FileCloneOutcome {
    const src_fd = try posix.openFileReadNoFollow(src_dir_fd, name_z);
    defer posix.closeFd(src_fd);

    const meta = try posix.statFd(src_fd);
    if (meta.kind != .file) return CowError.SymlinkEscape;

    const dst_fd = try posix.createFileExclNoFollow(dst_dir_fd, name_z, meta.mode);
    defer posix.closeFd(dst_fd);
    errdefer posix.unlinkAt(dst_dir_fd, name_z, false) catch {};

    try posix.copyFileFallbackFromFds(src_fd, dst_fd, meta);
    return .{ .bytes_logical = meta.size, .was_fallback = false };
}

var test_cancel_counter: std.atomic.Value(usize) = .init(0);

fn testCancelExdevClone(src_dir_fd: posix.Fd, dst_dir_fd: posix.Fd, name_z: [*:0]const u8) CowError!FileCloneOutcome {
    const n = test_cancel_counter.fetchAdd(1, .monotonic);
    if (n >= 24) return CowError.CrossDeviceExdev;
    return testCopyFileClone(src_dir_fd, dst_dir_fd, name_z);
}

fn testSymlinkEscapeClone(_: posix.Fd, _: posix.Fd, _: [*:0]const u8) CowError!FileCloneOutcome {
    return CowError.SymlinkEscape;
}

var test_fallback_counter: std.atomic.Value(usize) = .init(0);

fn testMixedFallbackClone(src_dir_fd: posix.Fd, dst_dir_fd: posix.Fd, name_z: [*:0]const u8) CowError!FileCloneOutcome {
    const outcome = try testCopyFileClone(src_dir_fd, dst_dir_fd, name_z);
    const n = test_fallback_counter.fetchAdd(1, .monotonic);
    return .{ .bytes_logical = outcome.bytes_logical, .was_fallback = (n % 2 == 1) };
}

test "parallel_walk 1: multi-dir nested tree preserves contents, modes, mtimes, symlinks, excludes, and FD parity" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.createDirPath(io, "src/build");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/build/artifact.o", .data = "binary" });
    try tmp.dir.createDirPath(io, "dst");

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root_abs);
    const src_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "src" });
    defer allocator.free(src_abs);
    const dst_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "dst" });
    defer allocator.free(dst_abs);

    const src_root_fd = try posix.openDirPathNoFollow(src_abs);
    defer posix.closeFd(src_root_fd);
    const dst_root_fd = try posix.openDirPathNoFollow(dst_abs);
    defer posix.closeFd(dst_root_fd);

    const pinned_mtime_sec: i64 = 1_700_000_456;
    const pinned_mtime_nsec: i64 = 987_654_321;
    var expected_bytes: u64 = 0;

    for (0..16) |d| {
        var dir_buf: [64]u8 = undefined;
        const dir_rel = try std.fmt.bufPrint(&dir_buf, "src/sub_{d:0>2}", .{d});
        try tmp.dir.createDirPath(io, dir_rel);

        var sub_dir = try tmp.dir.openDir(io, dir_rel, .{ .follow_symlinks = false });
        defer sub_dir.close(io);

        for (0..16) |f| {
            var file_buf: [32]u8 = undefined;
            const file_name = try std.fmt.bufPrint(&file_buf, "f_{d:0>2}.txt", .{f});
            var payload_buf: [64]u8 = undefined;
            const payload = try std.fmt.bufPrint(&payload_buf, "dir={d:0>2},file={d:0>2}\n", .{ d, f });
            try sub_dir.writeFile(io, .{ .sub_path = file_name, .data = payload });
            expected_bytes += payload.len;

            var name_z_buf: [64]u8 = undefined;
            const name_z = try posix.toCStr(&name_z_buf, file_name);
            const target_mode: u32 = if (f % 3 == 0) 0o755 else if (f % 3 == 1) 0o640 else 0o644;
            const ffd = try posix.openFileReadNoFollow(sub_dir.handle, name_z);
            defer posix.closeFd(ffd);
            try posix.fchmodFd(ffd, target_mode);
            const meta: posix.FileMeta = .{
                .dev = 0,
                .ino = 0,
                .mode = target_mode,
                .size = 0,
                .atime_sec = 1_700_000_123,
                .atime_nsec = 456_789_012,
                .mtime_sec = pinned_mtime_sec,
                .mtime_nsec = pinned_mtime_nsec + @as(i64, @intCast(d * 100 + f)),
                .kind = .file,
            };
            try posix.setFdTimes(ffd, meta);
        }

        // One dangling symlink per subdir.
        try sub_dir.symLink(io, "nonexistent_target", "dangling_link", .{});
    }
    var src_dir = try tmp.dir.openDir(io, "src", .{ .follow_symlinks = false });
    defer src_dir.close(io);
    try src_dir.symLink(io, "sub_00/f_00.txt", "root_link", .{});

    const rules = [_]core.PolicyRule{
        .{ .rel_pattern = "build", .policy = .ephemeral, .source_rule = "test" },
    };
    const compiled_policy: CompiledPolicy = .{ .rules = &rules };

    const fds_before = countOpenFds();
    const stats = try cloneTreeParallel(allocator, src_root_fd, dst_root_fd, &compiled_policy, testCopyFileClone, 4);
    const fds_after = countOpenFds();

    try std.testing.expectEqual(fds_before, fds_after);
    try std.testing.expectEqual(@as(u64, 16 + 256 + 16 + 1), stats.entries_cloned);
    try std.testing.expectEqual(@as(u64, 2), stats.entries_excluded);
    try std.testing.expectEqual(expected_bytes, stats.bytes_logical);
    try std.testing.expectEqual(@as(u64, 0), stats.fallback_copies);

    var dst_dir = try tmp.dir.openDir(io, "dst", .{ .follow_symlinks = false });
    defer dst_dir.close(io);
    try std.testing.expectError(error.FileNotFound, dst_dir.statFile(io, ".git", .{ .follow_symlinks = false }));
    try std.testing.expectError(error.FileNotFound, dst_dir.statFile(io, "build", .{ .follow_symlinks = false }));

    var link_buf: [256]u8 = undefined;
    const root_link_len = try dst_dir.readLink(io, "root_link", &link_buf);
    try std.testing.expectEqualStrings("sub_00/f_00.txt", link_buf[0..root_link_len]);

    for (0..16) |d| {
        var dir_buf: [64]u8 = undefined;
        const dir_rel = try std.fmt.bufPrint(&dir_buf, "sub_{d:0>2}", .{d});
        var dsub = try dst_dir.openDir(io, dir_rel, .{ .follow_symlinks = false });
        defer dsub.close(io);

        const dl_len = try dsub.readLink(io, "dangling_link", &link_buf);
        try std.testing.expectEqualStrings("nonexistent_target", link_buf[0..dl_len]);

        for (0..16) |f| {
            var file_buf: [32]u8 = undefined;
            const file_name = try std.fmt.bufPrint(&file_buf, "f_{d:0>2}.txt", .{f});
            var payload_buf: [64]u8 = undefined;
            const expected_payload = try std.fmt.bufPrint(&payload_buf, "dir={d:0>2},file={d:0>2}\n", .{ d, f });

            const got = try dsub.readFileAlloc(io, file_name, allocator, .limited(256));
            defer allocator.free(got);
            try std.testing.expectEqualStrings(expected_payload, got);

            var name_z_buf: [64]u8 = undefined;
            const name_z = try posix.toCStr(&name_z_buf, file_name);
            const st = try posix.statAtNoFollow(dsub.handle, name_z);
            const expected_mode: u32 = if (f % 3 == 0) 0o755 else if (f % 3 == 1) 0o640 else 0o644;
            try std.testing.expectEqual(expected_mode, st.mode & 0o777);
            try std.testing.expectEqual(pinned_mtime_sec, st.mtime_sec);
            try std.testing.expectEqual(pinned_mtime_nsec + @as(i64, @intCast(d * 100 + f)), st.mtime_nsec);
        }
    }
}

test "parallel_walk 2: flat single dir with 160 files fans out cleanly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.createDirPath(io, "dst");

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root_abs);
    const src_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "src" });
    defer allocator.free(src_abs);
    const dst_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "dst" });
    defer allocator.free(dst_abs);

    var src_dir = try tmp.dir.openDir(io, "src", .{ .follow_symlinks = false });
    defer src_dir.close(io);

    var expected_bytes: u64 = 0;
    for (0..160) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "file_{d:0>3}.dat", .{i});
        var body_buf: [64]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "payload-{d:0>3}", .{i});
        try src_dir.writeFile(io, .{ .sub_path = name, .data = body });
        expected_bytes += body.len;
    }

    const src_root_fd = try posix.openDirPathNoFollow(src_abs);
    defer posix.closeFd(src_root_fd);
    const dst_root_fd = try posix.openDirPathNoFollow(dst_abs);
    defer posix.closeFd(dst_root_fd);

    const compiled_policy: CompiledPolicy = .{};
    const fds_before = countOpenFds();
    const stats = try cloneTreeParallel(allocator, src_root_fd, dst_root_fd, &compiled_policy, testCopyFileClone, 4);
    const fds_after = countOpenFds();

    try std.testing.expectEqual(fds_before, fds_after);
    try std.testing.expectEqual(@as(u64, 160), stats.entries_cloned);
    try std.testing.expectEqual(@as(u64, 0), stats.entries_excluded);
    try std.testing.expectEqual(expected_bytes, stats.bytes_logical);

    var dst_dir = try tmp.dir.openDir(io, "dst", .{ .follow_symlinks = false });
    defer dst_dir.close(io);
    for (0..160) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "file_{d:0>3}.dat", .{i});
        var body_buf: [64]u8 = undefined;
        const expected = try std.fmt.bufPrint(&body_buf, "payload-{d:0>3}", .{i});
        const got = try dst_dir.readFileAlloc(io, name, allocator, .limited(256));
        defer allocator.free(got);
        try std.testing.expectEqualStrings(expected, got);
    }
}

test "parallel_walk 3: CrossDeviceExdev cancels workers cleanly with zero leaked FDs or memory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.createDirPath(io, "dst");
    for (0..16) |d| {
        var dir_buf: [64]u8 = undefined;
        const dir_rel = try std.fmt.bufPrint(&dir_buf, "src/d_{d:0>2}", .{d});
        try tmp.dir.createDirPath(io, dir_rel);
        var sub_dir = try tmp.dir.openDir(io, dir_rel, .{ .follow_symlinks = false });
        defer sub_dir.close(io);
        for (0..16) |f| {
            var name_buf: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "f_{d:0>2}.txt", .{f});
            try sub_dir.writeFile(io, .{ .sub_path = name, .data = "cancel-test" });
        }
    }

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root_abs);
    const src_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "src" });
    defer allocator.free(src_abs);
    const dst_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "dst" });
    defer allocator.free(dst_abs);

    const src_root_fd = try posix.openDirPathNoFollow(src_abs);
    defer posix.closeFd(src_root_fd);
    const dst_root_fd = try posix.openDirPathNoFollow(dst_abs);
    defer posix.closeFd(dst_root_fd);

    test_cancel_counter.store(0, .monotonic);
    const compiled_policy: CompiledPolicy = .{};
    const fds_before = countOpenFds();
    try std.testing.expectError(
        CowError.CrossDeviceExdev,
        cloneTreeParallel(allocator, src_root_fd, dst_root_fd, &compiled_policy, testCancelExdevClone, 4),
    );
    const fds_after = countOpenFds();
    try std.testing.expectEqual(fds_before, fds_after);

    // Deterministic priority check: CrossDeviceExdev > SymlinkEscape > other.
    var best: ?CowError = null;
    recordBestError(&best, CowError.IoFailed);
    recordBestError(&best, CowError.SymlinkEscape);
    recordBestError(&best, CowError.CrossDeviceExdev);
    recordBestError(&best, CowError.OutOfMemory);
    try std.testing.expectEqual(CowError.CrossDeviceExdev, best.?);
}

test "parallel_walk 4: SymlinkEscape rejected in openRelDirNoFollow and cloneTreeParallel" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/real/nested");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.createDirPath(io, "dst");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/real/nested/a.txt", .data = "ok" });

    var src_dir = try tmp.dir.openDir(io, "src", .{ .follow_symlinks = false });
    defer src_dir.close(io);
    try src_dir.symLink(io, "../outside", "sym_dir", .{ .is_directory = true });

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root_abs);
    const src_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "src" });
    defer allocator.free(src_abs);
    const dst_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "dst" });
    defer allocator.free(dst_abs);

    const src_root_fd = try posix.openDirPathNoFollow(src_abs);
    defer posix.closeFd(src_root_fd);
    const dst_root_fd = try posix.openDirPathNoFollow(dst_abs);
    defer posix.closeFd(dst_root_fd);

    const fds_before = countOpenFds();

    // Empty rel_dir borrows root_fd without taking ownership.
    const root_open = try openRelDirNoFollow(src_root_fd, "");
    try std.testing.expectEqual(src_root_fd, root_open.fd);
    try std.testing.expect(!root_open.owned);

    // Valid nested relative directory closes intermediate FD and returns owned FD.
    const nested_open = try openRelDirNoFollow(src_root_fd, "real/nested");
    try std.testing.expect(nested_open.owned);
    posix.closeFd(nested_open.fd);

    // Invalid components and symlinked dir must return SymlinkEscape.
    const bad_paths = [_][]const u8{
        "/",
        "/real",
        ".",
        "..",
        "real/../real",
        "real/./nested",
        "real//nested",
        "real/",
        "real\x00nested",
        "sym_dir",
        "sym_dir/child",
    };
    for (bad_paths) |bad| {
        try std.testing.expectError(CowError.SymlinkEscape, openRelDirNoFollow(src_root_fd, bad));
    }

    // File-level SymlinkEscape propagated cleanly from clone_file_fn.
    const compiled_policy: CompiledPolicy = .{};
    try std.testing.expectError(
        CowError.SymlinkEscape,
        cloneTreeParallel(allocator, src_root_fd, dst_root_fd, &compiled_policy, testSymlinkEscapeClone, 4),
    );

    const fds_after = countOpenFds();
    try std.testing.expectEqual(fds_before, fds_after);
}

test "parallel_walk 5: fallback_copies aggregates was_fallback accurately across workers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.createDirPath(io, "dst");

    var src_dir = try tmp.dir.openDir(io, "src", .{ .follow_symlinks = false });
    defer src_dir.close(io);

    // 80 files in root dir triggers single-dir parallel file fanout with max_workers=4.
    for (0..80) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "fb_{d:0>3}.txt", .{i});
        try src_dir.writeFile(io, .{ .sub_path = name, .data = "abcd" });
    }

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root_abs);
    const src_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "src" });
    defer allocator.free(src_abs);
    const dst_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "dst" });
    defer allocator.free(dst_abs);

    const src_root_fd = try posix.openDirPathNoFollow(src_abs);
    defer posix.closeFd(src_root_fd);
    const dst_root_fd = try posix.openDirPathNoFollow(dst_abs);
    defer posix.closeFd(dst_root_fd);

    test_fallback_counter.store(0, .monotonic);
    const compiled_policy: CompiledPolicy = .{};
    const fds_before = countOpenFds();
    const stats = try cloneTreeParallel(allocator, src_root_fd, dst_root_fd, &compiled_policy, testMixedFallbackClone, 4);
    const fds_after = countOpenFds();

    try std.testing.expectEqual(fds_before, fds_after);
    try std.testing.expectEqual(@as(u64, 80), stats.entries_cloned);
    try std.testing.expectEqual(@as(u64, 40), stats.fallback_copies);
    try std.testing.expectEqual(@as(u64, 80 * 4), stats.bytes_logical);
}

test "parallel_walk 6: rejects self-contained dst_root_fd and identical src/dst root with SymlinkEscape" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/nested_dst");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/file.txt", .data = "hello" });

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root_abs);
    const src_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "src" });
    defer allocator.free(src_abs);
    const dst_abs = try std.Io.Dir.path.join(allocator, &.{ root_abs, "src", "nested_dst" });
    defer allocator.free(dst_abs);

    const src_root_fd = try posix.openDirPathNoFollow(src_abs);
    defer posix.closeFd(src_root_fd);
    const dst_root_fd = try posix.openDirPathNoFollow(dst_abs);
    defer posix.closeFd(dst_root_fd);

    const compiled_policy: CompiledPolicy = .{};
    const fds_before = countOpenFds();
    try std.testing.expectError(
        CowError.SymlinkEscape,
        cloneTreeParallel(allocator, src_root_fd, src_root_fd, &compiled_policy, testCopyFileClone, 2),
    );
    try std.testing.expectError(
        CowError.SymlinkEscape,
        cloneTreeParallel(allocator, src_root_fd, dst_root_fd, &compiled_policy, testCopyFileClone, 2),
    );
    try std.testing.expectEqual(fds_before, countOpenFds());
}
