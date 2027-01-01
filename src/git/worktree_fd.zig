//! Strictly FD-anchored (`O_NOFOLLOW`) worktree traversal, stat, timestamp mutation,
//! recursive deletion, and empty/special directory pruning primitives.
//!
//! Dependency rule (DESIGN.md §2.2): depends ONLY on Zig `std` and `builtin` (uses
//! `std.os.linux.statx` on Linux so musl targets build without libc `fstat`/`fstatat`).

const builtin = @import("builtin");
const std = @import("std");
const core = @import("core");
const Io = std.Io;
const Dir = Io.Dir;

pub const max_dir_walk_depth: usize = 128;

pub const InodeType = @TypeOf(@as(Io.File.Stat, undefined).inode);

pub const DevIno = struct {
    dev: u64,
    ino: u64,
};

pub const StatDevIno = struct {
    dev_ino: DevIno,
    nlink: u64,
    kind: Io.File.Kind,
};

pub const DevInoStat = StatDevIno;

pub const ParentHandle = struct {
    dir: Dir,
    owned: bool,
    leaf: []const u8,

    pub fn deinit(self: *ParentHandle, io: Io) void {
        if (self.owned) {
            self.dir.close(io);
        }
        self.* = undefined;
    }
};

pub fn ensureDirOwnerWritable(io: Io, dir: Dir) void {
    if (comptime builtin.os.tag == .windows) return;
    const st = dir.stat(io) catch return;
    const mode = st.permissions.toMode();
    if ((mode & 0o700) != 0o700) {
        dir.setPermissions(io, .fromMode((mode & 0o7777) | 0o700)) catch {};
    }
}

pub fn isEphemeralSpecialKind(kind: Io.File.Kind) bool {
    return kind == .named_pipe or kind == .unix_domain_socket;
}

pub fn validateRelPathStrict(raw_path: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, raw_path, "./")) return error.SymlinkEscape;
    return core.policy_match.validateSafeRelPath(raw_path) orelse error.SymlinkEscape;
}

pub fn openSubDirAtRootNoFollow(io: Io, root_dir: Dir, rel_dir: []const u8) !Dir {
    const trimmed = try validateRelPathStrict(rel_dir);
    var cur = root_dir;
    var cur_owned = false;
    errdefer if (cur_owned) cur.close(io);

    var it = std.mem.splitScalar(u8, trimmed, '/');
    while (it.next()) |comp| {
        const next = try openChildDirNoFollow(io, cur, comp);
        if (cur_owned) cur.close(io);
        cur = next;
        cur_owned = true;
    }
    if (!cur_owned) return error.FileNotFound;
    return cur;
}

pub fn openRootDirNoFollow(io: Io, work_tree: []const u8) !Dir {
    return Dir.cwd().openDir(io, work_tree, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.SymLinkLoop => return error.SymlinkEscape,
        error.NotDir => {
            const st = Dir.cwd().statFile(io, work_tree, .{ .follow_symlinks = false }) catch return err;
            if (st.kind == .sym_link) return error.SymlinkEscape;
            return err;
        },
        else => return err,
    };
}

pub fn openChildDirNoFollow(io: Io, parent: Dir, comp: []const u8) !Dir {
    return parent.openDir(io, comp, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.SymLinkLoop => return error.SymlinkEscape,
        error.NotDir => {
            const st = parent.statFile(io, comp, .{ .follow_symlinks = false }) catch return err;
            if (st.kind == .sym_link) return error.SymlinkEscape;
            return err;
        },
        else => return err,
    };
}

/// Traverses `rel_path` strictly component-by-component anchored at `root_dir` using
/// `openat(O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` via `std.Io.Dir`.
pub fn openParentDirNoFollow(io: Io, root_dir: Dir, raw_rel_path: []const u8) !ParentHandle {
    const trimmed = try validateRelPathStrict(raw_rel_path);

    var comp_count: usize = 0;
    var count_it = std.mem.splitScalar(u8, trimmed, '/');
    while (count_it.next()) |_| comp_count += 1;

    var cur = root_dir;
    var cur_owned = false;
    errdefer if (cur_owned) cur.close(io);

    var it = std.mem.splitScalar(u8, trimmed, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        if (idx + 1 < comp_count) {
            const next = try openChildDirNoFollow(io, cur, comp);
            if (cur_owned) cur.close(io);
            cur = next;
            cur_owned = true;
        } else {
            return .{
                .dir = cur,
                .owned = cur_owned,
                .leaf = comp,
            };
        }
    }
    return error.SymlinkEscape;
}

pub fn setFileMtimeNsAtRoot(io: Io, root_dir: Dir, rel_path: []const u8, mtime_ns: i128) !void {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer ph.deinit(io);

    const file = ph.dir.openFile(io, ph.leaf, .{
        .mode = .read_only,
        .follow_symlinks = false,
        .allow_directory = false,
    }) catch |err| switch (err) {
        error.FileNotFound, error.IsDir, error.SymLinkLoop => return,
        else => return err,
    };
    defer file.close(io);

    const st = try file.stat(io);
    if (st.kind != .file) return;

    const ts: Io.Timestamp = .fromNanoseconds(@intCast(mtime_ns));
    try file.setTimestamps(io, .{
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = ts },
    });
}

pub fn removeDirRecursiveAt(allocator: std.mem.Allocator, io: Io, parent: Dir, name: []const u8, depth: usize) !void {
    if (depth > max_dir_walk_depth) return error.UnexpectedDirectory;
    var child = openChildDirNoFollow(io, parent, name) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    var child_open = true;
    defer if (child_open) child.close(io);
    ensureDirOwnerWritable(io, child);

    const EntryItem = struct {
        name: []u8,
        is_dir: bool,
    };
    var items: std.ArrayList(EntryItem) = .empty;
    defer {
        for (items.items) |it| allocator.free(it.name);
        items.deinit(allocator);
    }

    var iter = child.iterate();
    while (try iter.next(io)) |entry| {
        const is_dir = switch (entry.kind) {
            .directory => true,
            .unknown => blk: {
                const st = child.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                break :blk st.kind == .directory;
            },
            else => false,
        };
        const name_copy = try allocator.dupe(u8, entry.name);
        {
            errdefer allocator.free(name_copy);
            try items.append(allocator, .{ .name = name_copy, .is_dir = is_dir });
        }
    }

    for (items.items) |it| {
        if (it.is_dir) {
            try removeDirRecursiveAt(allocator, io, child, it.name, depth + 1);
        } else {
            child.deleteFile(io, it.name) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
    }

    child.close(io);
    child_open = false;

    parent.deleteDir(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Strictly FD-anchored deletion rooted at `root_dir`. Rejects symlink-replaced intermediate
/// directories with `error.SymlinkEscape`, and rejects unexpected directories when `allow_dir`
/// is `false` with `error.UnexpectedDirectory` instead of recursively deleting their contents.
pub fn deleteEntryAtRoot(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    allow_dir: bool,
) !void {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer ph.deinit(io);

    const st = ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (st.kind == .directory) {
        if (!allow_dir) return error.UnexpectedDirectory;
        if (ph.owned) ensureDirOwnerWritable(io, ph.dir);
        try removeDirRecursiveAt(allocator, io, ph.dir, ph.leaf, 0);
    } else {
        ph.dir.deleteFile(io, ph.leaf) catch |err| switch (err) {
            error.FileNotFound => {},
            error.AccessDenied => {
                if (!ph.owned) return err;
                ensureDirOwnerWritable(io, ph.dir);
                ph.dir.deleteFile(io, ph.leaf) catch |retry_err| switch (retry_err) {
                    error.FileNotFound => {},
                    else => return retry_err,
                };
            },
            else => return err,
        };
    }
}

pub fn statRelAtRootNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) ?Io.File.Stat {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch return null;
    defer ph.deinit(io);
    return ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch null;
}

pub fn statDirDevIno(io: Io, dir: Dir) ?DevIno {
    if (comptime builtin.os.tag == .linux) {
        var sx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(
            dir.handle,
            "",
            std.os.linux.AT.EMPTY_PATH,
            .{ .TYPE = true, .INO = true },
            &sx,
        );
        if (std.os.linux.errno(rc) != .SUCCESS) return null;
        return .{
            .dev = (@as(u64, sx.dev_major) << 32) | @as(u64, sx.dev_minor),
            .ino = sx.ino,
        };
    }
    if (comptime builtin.os.tag != .windows) {
        var cst: std.c.Stat = undefined;
        if (std.c.fstat(dir.handle, &cst) != 0) return null;
        const dev_u64: u64 = if (@typeInfo(@TypeOf(cst.dev)).int.signedness == .signed)
            @bitCast(@as(i64, cst.dev))
        else
            @intCast(cst.dev);
        return .{ .dev = dev_u64, .ino = @intCast(cst.ino) };
    }
    const st = dir.stat(io) catch return null;
    return .{ .dev = 0, .ino = @intCast(st.inode) };
}

pub fn fstatatLeafNoFollow(io: Io, dir: Dir, leaf: []const u8) ?StatDevIno {
    if (comptime builtin.os.tag == .linux) {
        var leaf_buf: [Dir.max_path_bytes + 1]u8 = undefined;
        if (leaf.len >= leaf_buf.len) return null;
        @memcpy(leaf_buf[0..leaf.len], leaf);
        leaf_buf[leaf.len] = 0;
        var sx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(
            dir.handle,
            @ptrCast(&leaf_buf),
            std.os.linux.AT.SYMLINK_NOFOLLOW,
            .{ .TYPE = true, .MODE = true, .NLINK = true, .INO = true },
            &sx,
        );
        if (std.os.linux.errno(rc) != .SUCCESS) return null;
        const kind: Io.File.Kind = switch (@as(u32, sx.mode) & std.os.linux.S.IFMT) {
            std.os.linux.S.IFREG => .file,
            std.os.linux.S.IFLNK => .sym_link,
            std.os.linux.S.IFDIR => .directory,
            std.os.linux.S.IFIFO => .named_pipe,
            std.os.linux.S.IFSOCK => .unix_domain_socket,
            else => .unknown,
        };
        return .{
            .dev_ino = .{
                .dev = (@as(u64, sx.dev_major) << 32) | @as(u64, sx.dev_minor),
                .ino = sx.ino,
            },
            .nlink = @intCast(sx.nlink),
            .kind = kind,
        };
    }
    if (comptime builtin.os.tag != .windows) {
        var leaf_buf: [Dir.max_path_bytes + 1]u8 = undefined;
        if (leaf.len >= leaf_buf.len) return null;
        @memcpy(leaf_buf[0..leaf.len], leaf);
        leaf_buf[leaf.len] = 0;
        var cst: std.c.Stat = undefined;
        if (std.c.fstatat(dir.handle, @ptrCast(&leaf_buf), &cst, std.c.AT.SYMLINK_NOFOLLOW) != 0) return null;
        const dev_u64: u64 = if (@typeInfo(@TypeOf(cst.dev)).int.signedness == .signed)
            @bitCast(@as(i64, cst.dev))
        else
            @intCast(cst.dev);
        const kind: Io.File.Kind = switch (cst.mode & std.c.S.IFMT) {
            std.c.S.IFREG => .file,
            std.c.S.IFLNK => .sym_link,
            std.c.S.IFDIR => .directory,
            std.c.S.IFIFO => .named_pipe,
            std.c.S.IFSOCK => .unix_domain_socket,
            else => .unknown,
        };
        return .{
            .dev_ino = .{ .dev = dev_u64, .ino = @intCast(cst.ino) },
            .nlink = @intCast(cst.nlink),
            .kind = kind,
        };
    }
    const st = dir.statFile(io, leaf, .{ .follow_symlinks = false }) catch return null;
    return .{
        .dev_ino = .{ .dev = 0, .ino = @intCast(st.inode) },
        .nlink = @intCast(st.nlink),
        .kind = st.kind,
    };
}

pub fn statDevInoAtRootNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) ?StatDevIno {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch return null;
    defer ph.deinit(io);
    return fstatatLeafNoFollow(io, ph.dir, ph.leaf);
}

pub fn pruneEmptyDirTreeAt(allocator: std.mem.Allocator, io: Io, parent: Dir, name: []const u8, depth: usize) !void {
    if (depth > max_dir_walk_depth) return error.UnexpectedDirectory;
    var child = openChildDirNoFollow(io, parent, name) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    var child_open = true;
    defer if (child_open) child.close(io);
    ensureDirOwnerWritable(io, child);

    var subdirs: std.ArrayList([]u8) = .empty;
    defer {
        for (subdirs.items) |s| allocator.free(s);
        subdirs.deinit(allocator);
    }
    var specials: std.ArrayList([]u8) = .empty;
    defer {
        for (specials.items) |s| allocator.free(s);
        specials.deinit(allocator);
    }

    var iter = child.iterate();
    while (try iter.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        const kind: Io.File.Kind = switch (entry.kind) {
            .unknown => blk: {
                const st = child.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                break :blk st.kind;
            },
            else => entry.kind,
        };
        if (kind == .directory) {
            const dup = try allocator.dupe(u8, entry.name);
            {
                errdefer allocator.free(dup);
                try subdirs.append(allocator, dup);
            }
        } else if (isEphemeralSpecialKind(kind)) {
            const dup = try allocator.dupe(u8, entry.name);
            {
                errdefer allocator.free(dup);
                try specials.append(allocator, dup);
            }
        } else {
            return error.UnexpectedDirectory;
        }
    }

    for (specials.items) |sp_name| {
        child.deleteFile(io, sp_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
    for (subdirs.items) |sub_name| {
        try pruneEmptyDirTreeAt(allocator, io, child, sub_name, depth + 1);
    }

    child.close(io);
    child_open = false;

    parent.deleteDir(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        error.DirNotEmpty => return error.UnexpectedDirectory,
        else => return err,
    };
}

pub fn pruneOutgoingDirShellAtRoot(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
) !void {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer ph.deinit(io);

    const st = ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    if (st.kind != .directory) return;
    if (ph.owned) ensureDirOwnerWritable(io, ph.dir);
    try pruneEmptyDirTreeAt(allocator, io, ph.dir, ph.leaf, 0);
}

pub fn pruneUnusedOutgoingGitlinkAtRoot(
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    ctx: anytype,
) !void {
    if (ctx.target_map.contains(rel_path)) return;
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch return;
    defer ph.deinit(io);
    const st = fstatatLeafNoFollow(io, ph.dir, ph.leaf) orelse return;
    if (st.kind != .directory) return;

    const is_target_anc = try ctx.isTargetAncestor(io, root_dir, rel_path, st.dev_ino);
    if (!is_target_anc and
        !ctx.fs_matcher.isSeedPathOrParent(ctx.allocator, rel_path) and
        (ctx.clean_build or !ctx.fs_matcher.isEphemeralPathOrParent(ctx.allocator, rel_path)) and
        !ctx.seed_inodes.contains(st.dev_ino) and
        (ctx.clean_build or !ctx.ephemeral_inodes.contains(st.dev_ino)) and
        isDirTreeOnlyEmptyOrSpecial(ctx.allocator, io, ph.dir, ph.leaf, rel_path, ctx.fs_matcher, ctx.clean_build, 0))
    {
        if (ph.owned) ensureDirOwnerWritable(io, ph.dir);
        pruneEmptyDirTreeAt(ctx.allocator, io, ph.dir, ph.leaf, 0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }
}

pub fn prepareTargetNonDirLeafAtRoot(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    target_is_symlink: bool,
) !void {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer ph.deinit(io);
    if (ph.owned) ensureDirOwnerWritable(io, ph.dir);

    const st = ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    switch (st.kind) {
        .directory => try pruneEmptyDirTreeAt(allocator, io, ph.dir, ph.leaf, 0),
        .sym_link => {
            ph.dir.deleteFile(io, ph.leaf) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        },
        .file => {
            if (target_is_symlink) {
                ph.dir.deleteFile(io, ph.leaf) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
            }
        },
        else => {
            ph.dir.deleteFile(io, ph.leaf) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        },
    }
}

pub fn isDirTreeOnlyEmptyOrSpecial(
    allocator: std.mem.Allocator,
    io: Io,
    parent: Dir,
    name: []const u8,
    dir_rel: []const u8,
    fs_matcher: anytype,
    clean_build: bool,
    depth: usize,
) bool {
    if (depth > max_dir_walk_depth) return false;
    if (fs_matcher.isSeedPathOrParent(allocator, dir_rel)) return false;
    if (!clean_build and fs_matcher.isEphemeralPathOrParent(allocator, dir_rel)) return false;

    var child = openChildDirNoFollow(io, parent, name) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return false,
    };
    defer child.close(io);

    var iter = child.iterate();
    while (iter.next(io) catch return false) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (std.ascii.eqlIgnoreCase(entry.name, ".git")) return false;

        const child_rel = std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_rel, entry.name }) catch return false;
        defer allocator.free(child_rel);

        if (fs_matcher.isSeedPathOrParent(allocator, child_rel)) return false;
        if (!clean_build and fs_matcher.matchesEphemeral(allocator, child_rel)) return false;

        const kind: Io.File.Kind = switch (entry.kind) {
            .unknown => blk: {
                const st = child.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return false,
                };
                break :blk st.kind;
            },
            else => entry.kind,
        };

        if (kind == .directory) {
            if (!isDirTreeOnlyEmptyOrSpecial(
                allocator,
                io,
                child,
                entry.name,
                child_rel,
                fs_matcher,
                clean_build,
                depth + 1,
            )) return false;
        } else if (!isEphemeralSpecialKind(kind)) {
            return false;
        }
    }
    return true;
}

pub fn pruneEmptyParentsAtRoot(
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    ctx: anytype,
) void {
    var current = Dir.path.dirname(rel_path);
    while (current) |dir_rel| {
        if (dir_rel.len == 0 or std.mem.eql(u8, dir_rel, ".")) break;
        if (ctx.non_prunable_dirs.contains(dir_rel)) break;
        if (ctx.fs_matcher.isSeedPathOrParent(ctx.allocator, dir_rel)) break;
        if (!ctx.clean_build and ctx.fs_matcher.isEphemeralPathOrParent(ctx.allocator, dir_rel)) break;

        var ph = openParentDirNoFollow(io, root_dir, dir_rel) catch break;
        const ok = if (ph.dir.deleteDir(io, ph.leaf)) |_|
            true
        else |err| blk: {
            var last_err = err;
            if (err == error.AccessDenied and ph.owned) {
                ensureDirOwnerWritable(io, ph.dir);
                if (ph.dir.deleteDir(io, ph.leaf)) |_| {
                    break :blk true;
                } else |retry_err| {
                    last_err = retry_err;
                }
            }
            if (last_err == error.DirNotEmpty and !ctx.target_map.contains(dir_rel)) {
                const st = fstatatLeafNoFollow(io, ph.dir, ph.leaf) orelse break :blk false;
                if (st.kind != .directory) break :blk false;
                const is_target_anc = ctx.isTargetAncestor(io, root_dir, dir_rel, st.dev_ino) catch break :blk false;
                if (!is_target_anc and
                    !ctx.seed_inodes.contains(st.dev_ino) and
                    (ctx.clean_build or !ctx.ephemeral_inodes.contains(st.dev_ino)) and
                    isDirTreeOnlyEmptyOrSpecial(
                        ctx.allocator,
                        io,
                        ph.dir,
                        ph.leaf,
                        dir_rel,
                        ctx.fs_matcher,
                        ctx.clean_build,
                        0,
                    ))
                {
                    if (ph.owned) ensureDirOwnerWritable(io, ph.dir);
                    if (pruneEmptyDirTreeAt(ctx.allocator, io, ph.dir, ph.leaf, 0)) |_| {
                        break :blk true;
                    } else |_| {}
                }
            }
            if (last_err == error.DirNotEmpty) {
                ctx.non_prunable_dirs.put(ctx.allocator, dir_rel, {}) catch {};
            }
            break :blk false;
        };
        ph.deinit(io);
        if (!ok) break;
        current = Dir.path.dirname(dir_rel);
    }
}

test "validateRelPathStrict rejects traversal, absolute, empty, and NUL components" {
    try std.testing.expectEqualStrings("a/b/c.zig", try validateRelPathStrict("a/b/c.zig/"));
    for ([_][]const u8{ "", "/", "/etc/passwd", "../x", "a/../b", "a/./b", "a//b", "a\x00b" }) |bad| {
        try std.testing.expectError(error.SymlinkEscape, validateRelPathStrict(bad));
    }
}
