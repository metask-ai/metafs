//! Historical checkout (`fork --at <ckpt>`) and 4-class diff-only rollback with
//! FD-anchored deletions/timestamp updates and anti-stale timestamp bump
//! (DESIGN.md §5.3, §5.4).

const builtin = @import("builtin");
const std = @import("std");
const core = @import("core");
const runner = @import("runner.zig");
const seeds = @import("seeds.zig");
const Io = std.Io;
const Dir = Io.Dir;

const max_dir_walk_depth: usize = 128;

fn ensureDirOwnerWritable(io: Io, dir: Dir) void {
    if (comptime builtin.os.tag == .windows) return;
    const st = dir.stat(io) catch return;
    const mode = st.permissions.toMode();
    if ((mode & 0o700) != 0o700) {
        dir.setPermissions(io, .fromMode((mode & 0o7777) | 0o700)) catch {};
    }
}

fn isEphemeralSpecialKind(kind: Io.File.Kind) bool {
    return kind == .named_pipe or kind == .unix_domain_socket;
}

pub const RollbackOptions = struct {
    target_commit_sha: []const u8,
    clean_build: bool = false,
    /// When true, deletes `post_clone_ignored` entries while still preserving
    /// `inherited_seed` entries (and `ephemeral` unless `clean_build == true`).
    clean_ignored: bool = false,
    dry_run: bool = false,
    /// Optional highest artifact mtime observed before rollback (anti-stale mtime bump).
    artifact_max_mtime_ns: ?i128 = null,
    /// Optional full ephemeral policy patterns (used when `ephemeral_rel_paths` omits subtrees
    /// containing target-tracked files under `--clean-build`). Defaults to `ephemeral_rel_paths`.
    ephemeral_policy_paths: []const []const u8 = &.{},
    /// Set to `false` on entry and flipped to `true` immediately before any index or worktree write.
    out_mutated: ?*bool = null,
};

pub const RollbackFileAction = enum {
    restore,
    delete,
    preserve,
};

pub const RollbackFileEntry = struct {
    rel_path: []u8,
    class: core.RollbackFileClass,
    action: RollbackFileAction,
};

pub const RollbackReport = struct {
    target_commit_sha: [40]u8,
    dry_run: bool,
    tracked_restored: u64 = 0,
    tracked_deleted: u64 = 0,
    seeds_preserved: u64 = 0,
    post_clone_ignored_preserved: u64 = 0,
    post_clone_ignored_deleted: u64 = 0,
    ephemeral_preserved: u64 = 0,
    ephemeral_deleted: u64 = 0,
    untracked_deleted: u64 = 0,
    bumped_mtime_ns: i128 = 0,
    files: []RollbackFileEntry = &.{},

    pub fn deinit(self: *RollbackReport, allocator: std.mem.Allocator) void {
        for (self.files) |entry| {
            allocator.free(entry.rel_path);
        }
        if (self.files.len > 0) {
            allocator.free(self.files);
        }
        self.* = undefined;
    }
};

pub const TrackedModeMap = std.StringHashMapUnmanaged(bool); // value: true if gitlink/dir (160000/040000)

pub const TargetEntry = struct {
    mode: []const u8,
    obj_type: []const u8,
    sha: [40]u8,

    fn isDirLike(self: TargetEntry) bool {
        return std.mem.eql(u8, self.mode, "160000") or std.mem.eql(u8, self.mode, "040000");
    }
};

const ParentHandle = struct {
    dir: Dir,
    owned: bool,
    leaf: []const u8,

    fn deinit(self: *ParentHandle, io: Io) void {
        if (self.owned) {
            self.dir.close(io);
        }
        self.* = undefined;
    }
};

fn validateRelPathStrict(raw_path: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw_path, 0) != null) return error.SymlinkEscape;
    var trimmed = raw_path;
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    if (trimmed.len == 0 or trimmed[0] == '/') return error.SymlinkEscape;

    var it = std.mem.splitScalar(u8, trimmed, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) {
            return error.SymlinkEscape;
        }
    }
    return trimmed;
}

fn openRootDirNoFollow(io: Io, work_tree: []const u8) !Dir {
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

fn openChildDirNoFollow(io: Io, parent: Dir, comp: []const u8) !Dir {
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
fn openParentDirNoFollow(io: Io, root_dir: Dir, raw_rel_path: []const u8) !ParentHandle {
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

fn setFileMtimeNsAtRoot(io: Io, root_dir: Dir, rel_path: []const u8, mtime_ns: i128) !void {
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

fn removeDirRecursiveAt(allocator: std.mem.Allocator, io: Io, parent: Dir, name: []const u8, depth: usize) !void {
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
fn deleteEntryAtRoot(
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

pub const AsciiIgnoreCaseContext = struct {
    pub fn hash(_: @This(), s: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        var buf: [64]u8 = undefined;
        var i: usize = 0;
        while (i < s.len) {
            const n = @min(buf.len, s.len - i);
            for (s[i .. i + n], 0..) |c, j| {
                buf[j] = std.ascii.toLower(c);
            }
            h.update(buf[0..n]);
            i += n;
        }
        return h.final();
    }

    pub fn eql(_: @This(), a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

pub const ICaseStringSet = std.HashMapUnmanaged(
    []const u8,
    void,
    AsciiIgnoreCaseContext,
    std.hash_map.default_max_load_percentage,
);

const ICaseStringMap = std.HashMapUnmanaged(
    []const u8,
    []const u8,
    AsciiIgnoreCaseContext,
    std.hash_map.default_max_load_percentage,
);

fn sliceHasNonAscii(s: []const u8) bool {
    for (s) |b| {
        if (b >= 0x80) return true;
    }
    return false;
}

/// Builds an $O(1)$ set of every proper ancestor directory prefix (`"a"`, `"a/b"`) of keys in `map`.
/// Borrows subslices of `map`'s keys (zero string allocations) and exits early when an ancestor
/// prefix is already present so building 40,000 entries runs in $O(N)$ (~1-2 ms).
pub fn buildAncestorDirSet(
    comptime V: type,
    allocator: std.mem.Allocator,
    map: *const std.StringHashMapUnmanaged(V),
) !std.StringHashMapUnmanaged(void) {
    var ancestors: std.StringHashMapUnmanaged(void) = .empty;
    errdefer ancestors.deinit(allocator);

    var it = map.keyIterator();
    while (it.next()) |k_ptr| {
        var anc = Dir.path.dirname(k_ptr.*);
        while (anc) |a| : (anc = Dir.path.dirname(a)) {
            if (a.len == 0 or std.mem.eql(u8, a, ".")) break;
            const gop = try ancestors.getOrPut(allocator, a);
            if (gop.found_existing) break;
        }
    }
    return ancestors;
}

pub const ICaseDirIndex = struct {
    set: ICaseStringSet = .empty,
    has_non_ascii: bool = false,

    pub fn deinit(self: *ICaseDirIndex, allocator: std.mem.Allocator) void {
        self.set.deinit(allocator);
        self.* = undefined;
    }
};

pub fn buildTargetICaseDirIndex(
    allocator: std.mem.Allocator,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    target_ancestors: *const std.StringHashMapUnmanaged(void),
    build_icase_set: bool,
) !ICaseDirIndex {
    var out: ICaseDirIndex = .{};
    errdefer out.deinit(allocator);

    if (build_icase_set) {
        try out.set.ensureTotalCapacity(allocator, @intCast(target_ancestors.count()));
    }

    var anc_it = target_ancestors.keyIterator();
    while (anc_it.next()) |a_ptr| {
        const a = a_ptr.*;
        if (sliceHasNonAscii(a)) out.has_non_ascii = true;
        if (build_icase_set) try out.set.put(allocator, a, {});
    }

    var t_it = target_map.iterator();
    while (t_it.next()) |kv| {
        if (!kv.value_ptr.isDirLike()) continue;
        const k = kv.key_ptr.*;
        if (sliceHasNonAscii(k)) out.has_non_ascii = true;
        if (build_icase_set) try out.set.put(allocator, k, {});
    }
    return out;
}

fn buildICaseSetFromStringSet(
    allocator: std.mem.Allocator,
    src: *const std.StringHashMapUnmanaged(void),
) !ICaseStringSet {
    var out: ICaseStringSet = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, @intCast(src.count()));
    var it = src.keyIterator();
    while (it.next()) |k_ptr| {
        try out.put(allocator, k_ptr.*, {});
    }
    return out;
}

// ---------------------------------------------------------------------------
// Pure-Zig Unicode BMP NFD + Canonical Caseless Folding (Unicode D145)
// ---------------------------------------------------------------------------

const bmp_nfd_packed = [_]u64{
    0x3000008200300, 0x3040008200301, 0x3080008200302, 0x30c0008200303, 0x3100008200308, 0x314000820030a,
    0x31c0008600327, 0x3200008a00300, 0x3240008a00301, 0x3280008a00302, 0x32c0008a00308, 0x3300009200300,
    0x3340009200301, 0x3380009200302, 0x33c0009200308, 0x3440009c00303, 0x3480009e00300, 0x34c0009e00301,
    0x3500009e00302, 0x3540009e00303, 0x3580009e00308, 0x364000aa00300, 0x368000aa00301, 0x36c000aa00302,
    0x370000aa00308, 0x374000b200301, 0x380000c200300, 0x384000c200301, 0x388000c200302, 0x38c000c200303,
    0x390000c200308, 0x394000c20030a, 0x39c000c600327, 0x3a0000ca00300, 0x3a4000ca00301, 0x3a8000ca00302,
    0x3ac000ca00308, 0x3b0000d200300, 0x3b4000d200301, 0x3b8000d200302, 0x3bc000d200308, 0x3c4000dc00303,
    0x3c8000de00300, 0x3cc000de00301, 0x3d0000de00302, 0x3d4000de00303, 0x3d8000de00308, 0x3e4000ea00300,
    0x3e8000ea00301, 0x3ec000ea00302, 0x3f0000ea00308, 0x3f4000f200301, 0x3fc000f200308, 0x4000008200304,
    0x404000c200304, 0x4080008200306, 0x40c000c200306, 0x4100008200328, 0x414000c200328, 0x4180008600301,
    0x41c000c600301, 0x4200008600302, 0x424000c600302, 0x4280008600307, 0x42c000c600307, 0x430000860030c,
    0x434000c60030c, 0x438000880030c, 0x43c000c80030c, 0x4480008a00304, 0x44c000ca00304, 0x4500008a00306,
    0x454000ca00306, 0x4580008a00307, 0x45c000ca00307, 0x4600008a00328, 0x464000ca00328, 0x4680008a0030c,
    0x46c000ca0030c, 0x4700008e00302, 0x474000ce00302, 0x4780008e00306, 0x47c000ce00306, 0x4800008e00307,
    0x484000ce00307, 0x4880008e00327, 0x48c000ce00327, 0x4900009000302, 0x494000d000302, 0x4a00009200303,
    0x4a4000d200303, 0x4a80009200304, 0x4ac000d200304, 0x4b00009200306, 0x4b4000d200306, 0x4b80009200328,
    0x4bc000d200328, 0x4c00009200307, 0x4d00009400302, 0x4d4000d400302, 0x4d80009600327, 0x4dc000d600327,
    0x4e40009800301, 0x4e8000d800301, 0x4ec0009800327, 0x4f0000d800327, 0x4f4000980030c, 0x4f8000d80030c,
    0x50c0009c00301, 0x510000dc00301, 0x5140009c00327, 0x518000dc00327, 0x51c0009c0030c, 0x520000dc0030c,
    0x5300009e00304, 0x534000de00304, 0x5380009e00306, 0x53c000de00306, 0x5400009e0030b, 0x544000de0030b,
    0x550000a400301, 0x554000e400301, 0x558000a400327, 0x55c000e400327, 0x560000a40030c, 0x564000e40030c,
    0x568000a600301, 0x56c000e600301, 0x570000a600302, 0x574000e600302, 0x578000a600327, 0x57c000e600327,
    0x580000a60030c, 0x584000e60030c, 0x588000a800327, 0x58c000e800327, 0x590000a80030c, 0x594000e80030c,
    0x5a0000aa00303, 0x5a4000ea00303, 0x5a8000aa00304, 0x5ac000ea00304, 0x5b0000aa00306, 0x5b4000ea00306,
    0x5b8000aa0030a, 0x5bc000ea0030a, 0x5c0000aa0030b, 0x5c4000ea0030b, 0x5c8000aa00328, 0x5cc000ea00328,
    0x5d0000ae00302, 0x5d4000ee00302, 0x5d8000b200302, 0x5dc000f200302, 0x5e0000b200308, 0x5e4000b400301,
    0x5e8000f400301, 0x5ec000b400307, 0x5f0000f400307, 0x5f4000b40030c, 0x5f8000f40030c, 0x6800009e0031b,
    0x684000de0031b, 0x6bc000aa0031b, 0x6c0000ea0031b, 0x734000820030c, 0x738000c20030c, 0x73c000920030c,
    0x740000d20030c, 0x7440009e0030c, 0x748000de0030c, 0x74c000aa0030c, 0x750000ea0030c, 0x754001b800304,
    0x758001f800304, 0x75c001b800301, 0x760001f800301, 0x764001b80030c, 0x768001f80030c, 0x76c001b800300,
    0x770001f800300, 0x7780018800304, 0x77c001c800304, 0x7800044c00304, 0x7840044e00304, 0x7880018c00304,
    0x78c001cc00304, 0x7980008e0030c, 0x79c000ce0030c, 0x7a0000960030c, 0x7a4000d60030c, 0x7a80009e00328,
    0x7ac000de00328, 0x7b0003d400304, 0x7b4003d600304, 0x7b80036e0030c, 0x7bc005240030c, 0x7c0000d40030c,
    0x7d00008e00301, 0x7d4000ce00301, 0x7e00009c00300, 0x7e4000dc00300, 0x7e80018a00301, 0x7ec001ca00301,
    0x7f00018c00301, 0x7f4001cc00301, 0x7f8001b000301, 0x7fc001f000301, 0x800000820030f, 0x804000c20030f,
    0x8080008200311, 0x80c000c200311, 0x8100008a0030f, 0x814000ca0030f, 0x8180008a00311, 0x81c000ca00311,
    0x820000920030f, 0x824000d20030f, 0x8280009200311, 0x82c000d200311, 0x8300009e0030f, 0x834000de0030f,
    0x8380009e00311, 0x83c000de00311, 0x840000a40030f, 0x844000e40030f, 0x848000a400311, 0x84c000e400311,
    0x850000aa0030f, 0x854000ea0030f, 0x858000aa00311, 0x85c000ea00311, 0x860000a600326, 0x864000e600326,
    0x868000a800326, 0x86c000e800326, 0x878000900030c, 0x87c000d00030c, 0x8980008200307, 0x89c000c200307,
    0x8a00008a00327, 0x8a4000ca00327, 0x8a8001ac00304, 0x8ac001ec00304, 0x8b0001aa00304, 0x8b4001ea00304,
    0x8b80009e00307, 0x8bc000de00307, 0x8c00045c00304, 0x8c40045e00304, 0x8c8000b200304, 0x8cc000f200304,
    0xd000060000000, 0xd040060200000, 0xd0c0062600000, 0xd100061000301, 0xdd00057200000, 0xdf80007600000,
    0xe140015000301, 0xe180072200301, 0xe1c0016e00000, 0xe200072a00301, 0xe240072e00301, 0xe280073200301,
    0xe300073e00301, 0xe380074a00301, 0xe3c0075200301, 0xe400079400301, 0xea80073200308, 0xeac0074a00308,
    0xeb00076200301, 0xeb40076a00301, 0xeb80076e00301, 0xebc0077200301, 0xec00079600301, 0xf280077200308,
    0xf2c0078a00308, 0xf300077e00301, 0xf340078a00301, 0xf380079200301, 0xf4c007a400301, 0xf50007a400308,
    0x10000082a00300, 0x10040082a00308, 0x100c0082600301, 0x101c0080c00308, 0x10300083400301, 0x10340083000300,
    0x10380084600306, 0x10640083000306, 0x10e40087000306, 0x11400086a00300, 0x11440086a00308, 0x114c0086600301,
    0x115c008ac00308, 0x11700087400301, 0x11740087000300, 0x11780088600306, 0x11d8008e80030f, 0x11dc008ea0030f,
    0x13040082c00306, 0x13080086c00306, 0x13400082000306, 0x13440086000306, 0x13480082000308, 0x134c0086000308,
    0x13580082a00306, 0x135c0086a00306, 0x1368009b000308, 0x136c009b200308, 0x13700082c00308, 0x13740086c00308,
    0x13780082e00308, 0x137c0086e00308, 0x13880083000304, 0x138c0087000304, 0x13900083000308, 0x13940087000308,
    0x13980083c00308, 0x139c0087c00308, 0x13a8009d000308, 0x13ac009d200308, 0x13b00085a00308, 0x13b40089a00308,
    0x13b80084600304, 0x13bc0088600304, 0x13c00084600308, 0x13c40088600308, 0x13c8008460030b, 0x13cc008860030b,
    0x13d00084e00308, 0x13d40088e00308, 0x13e00085600308, 0x13e40089600308, 0x188800c4e00653, 0x188c00c4e00654,
    0x189000c9000654, 0x189400c4e00655, 0x189800c9400654, 0x1b0000daa00654, 0x1b0800d8200654, 0x1b4c00da400654,
    0x24a4012500093c, 0x24c4012600093c, 0x24d0012660093c, 0x25600122a0093c, 0x25640122c0093c, 0x25680122e0093c,
    0x256c012380093c, 0x2570012420093c, 0x2574012440093c, 0x2578012560093c, 0x257c0125e0093c, 0x272c0138e009be,
    0x27300138e009d7, 0x277001342009bc, 0x277401344009bc, 0x277c0135e009bc, 0x28cc0146400a3c, 0x28d80147000a3c,
    0x29640142c00a3c, 0x29680142e00a3c, 0x296c0143800a3c, 0x29780145600a3c, 0x2d200168e00b56, 0x2d2c0168e00b3e,
    0x2d300168e00b57, 0x2d700164200b3c, 0x2d740164400b3c, 0x2e500172400bd7, 0x2f280178c00bbe, 0x2f2c0178e00bbe,
    0x2f300178c00bd7, 0x31200188c00c56, 0x33000197e00cd5, 0x331c0198c00cd5, 0x33200198c00cd6, 0x33280198c00cc2,
    0x332c0199400cd5, 0x352801a8c00d3e, 0x352c01a8e00d3e, 0x353001a8c00d57, 0x376801bb200dca, 0x377001bb200dcf,
    0x377401bb800dca, 0x377801bb200ddf, 0x3d0c01e8400fb7, 0x3d3401e9800fb7, 0x3d4801ea200fb7, 0x3d5c01eac00fb7,
    0x3d7001eb600fb7, 0x3da401e8000fb5, 0x3dcc01ee200f72, 0x3dd401ee200f74, 0x3dd801f6400f80, 0x3de001f6600f80,
    0x3e0401ee200f80, 0x3e4c01f2400fb7, 0x3e7401f3800fb7, 0x3e8801f4200fb7, 0x3e9c01f4c00fb7, 0x3eb001f5600fb7,
    0x3ee401f2000fb5, 0x40980204a0102e, 0x6c180360a01b35, 0x6c200360e01b35, 0x6c280361201b35, 0x6c300361601b35,
    0x6c380361a01b35, 0x6c480362201b35, 0x6cec0367401b35, 0x6cf40367801b35, 0x6d000367c01b35, 0x6d040367e01b35,
    0x6d0c0368401b35, 0x78000008200325, 0x7804000c200325, 0x78080008400307, 0x780c000c400307, 0x78100008400323,
    0x7814000c400323, 0x78180008400331, 0x781c000c400331, 0x78200018e00301, 0x7824001ce00301, 0x78280008800307,
    0x782c000c800307, 0x78300008800323, 0x7834000c800323, 0x78380008800331, 0x783c000c800331, 0x78400008800327,
    0x7844000c800327, 0x7848000880032d, 0x784c000c80032d, 0x78500022400300, 0x78540022600300, 0x78580022400301,
    0x785c0022600301, 0x78600008a0032d, 0x7864000ca0032d, 0x78680008a00330, 0x786c000ca00330, 0x78700045000306,
    0x78740045200306, 0x78780008c00307, 0x787c000cc00307, 0x78800008e00304, 0x7884000ce00304, 0x78880009000307,
    0x788c000d000307, 0x78900009000323, 0x7894000d000323, 0x78980009000308, 0x789c000d000308, 0x78a00009000327,
    0x78a4000d000327, 0x78a8000900032e, 0x78ac000d00032e, 0x78b00009200330, 0x78b4000d200330, 0x78b80019e00301,
    0x78bc001de00301, 0x78c00009600301, 0x78c4000d600301, 0x78c80009600323, 0x78cc000d600323, 0x78d00009600331,
    0x78d4000d600331, 0x78d80009800323, 0x78dc000d800323, 0x78e003c6c00304, 0x78e403c6e00304, 0x78e80009800331,
    0x78ec000d800331, 0x78f0000980032d, 0x78f4000d80032d, 0x78f80009a00301, 0x78fc000da00301, 0x79000009a00307,
    0x7904000da00307, 0x79080009a00323, 0x790c000da00323, 0x79100009c00307, 0x7914000dc00307, 0x79180009c00323,
    0x791c000dc00323, 0x79200009c00331, 0x7924000dc00331, 0x79280009c0032d, 0x792c000dc0032d, 0x7930001aa00301,
    0x7934001ea00301, 0x7938001aa00308, 0x793c001ea00308, 0x79400029800300, 0x79440029a00300, 0x79480029800301,
    0x794c0029a00301, 0x7950000a000301, 0x7954000e000301, 0x7958000a000307, 0x795c000e000307, 0x7960000a400307,
    0x7964000e400307, 0x7968000a400323, 0x796c000e400323, 0x797003cb400304, 0x797403cb600304, 0x7978000a400331,
    0x797c000e400331, 0x7980000a600307, 0x7984000e600307, 0x7988000a600323, 0x798c000e600323, 0x7990002b400307,
    0x7994002b600307, 0x7998002c000307, 0x799c002c200307, 0x79a003cc400307,
    0x79a403cc600307, 0x79a8000a800307, 0x79ac000e800307, 0x79b0000a800323, 0x79b4000e800323, 0x79b8000a800331,
    0x79bc000e800331, 0x79c0000a80032d, 0x79c4000e80032d, 0x79c8000aa00324, 0x79cc000ea00324, 0x79d0000aa00330,
    0x79d4000ea00330, 0x79d8000aa0032d, 0x79dc000ea0032d, 0x79e0002d000301, 0x79e4002d200301, 0x79e8002d400308,
    0x79ec002d600308, 0x79f0000ac00303, 0x79f4000ec00303, 0x79f8000ac00323, 0x79fc000ec00323, 0x7a00000ae00300,
    0x7a04000ee00300, 0x7a08000ae00301, 0x7a0c000ee00301, 0x7a10000ae00308, 0x7a14000ee00308, 0x7a18000ae00307,
    0x7a1c000ee00307, 0x7a20000ae00323, 0x7a24000ee00323, 0x7a28000b000307, 0x7a2c000f000307, 0x7a30000b000308,
    0x7a34000f000308, 0x7a38000b200307, 0x7a3c000f200307, 0x7a40000b400302, 0x7a44000f400302, 0x7a48000b400323,
    0x7a4c000f400323, 0x7a50000b400331, 0x7a54000f400331, 0x7a58000d000331, 0x7a5c000e800308, 0x7a60000ee0030a,
    0x7a64000f20030a, 0x7a6c002fe00307, 0x7a800008200323, 0x7a84000c200323, 0x7a880008200309, 0x7a8c000c200309,
    0x7a900018400301, 0x7a94001c400301, 0x7a980018400300, 0x7a9c001c400300, 0x7aa00018400309, 0x7aa4001c400309,
    0x7aa80018400303, 0x7aac001c400303, 0x7ab003d4000302, 0x7ab403d4200302, 0x7ab80020400301, 0x7abc0020600301,
    0x7ac00020400300, 0x7ac40020600300, 0x7ac80020400309, 0x7acc0020600309, 0x7ad00020400303, 0x7ad40020600303,
    0x7ad803d4000306, 0x7adc03d4200306, 0x7ae00008a00323, 0x7ae4000ca00323, 0x7ae80008a00309, 0x7aec000ca00309,
    0x7af00008a00303, 0x7af4000ca00303, 0x7af80019400301, 0x7afc001d400301, 0x7b000019400300, 0x7b04001d400300,
    0x7b080019400309, 0x7b0c001d400309, 0x7b100019400303, 0x7b14001d400303, 0x7b1803d7000302, 0x7b1c03d7200302,
    0x7b200009200309, 0x7b24000d200309, 0x7b280009200323, 0x7b2c000d200323, 0x7b300009e00323, 0x7b34000de00323,
    0x7b380009e00309, 0x7b3c000de00309, 0x7b40001a800301, 0x7b44001e800301, 0x7b48001a800300, 0x7b4c001e800300,
    0x7b50001a800309, 0x7b54001e800309, 0x7b58001a800303, 0x7b5c001e800303, 0x7b6003d9800302, 0x7b6403d9a00302,
    0x7b680034000301, 0x7b6c0034200301, 0x7b700034000300, 0x7b740034200300, 0x7b780034000309, 0x7b7c0034200309,
    0x7b800034000303, 0x7b840034200303, 0x7b880034000323, 0x7b8c0034200323, 0x7b90000aa00323, 0x7b94000ea00323,
    0x7b98000aa00309, 0x7b9c000ea00309, 0x7ba00035e00301, 0x7ba40036000301, 0x7ba80035e00300, 0x7bac0036000300,
    0x7bb00035e00309, 0x7bb40036000309, 0x7bb80035e00303, 0x7bbc0036000303, 0x7bc00035e00323, 0x7bc40036000323,
    0x7bc8000b200300, 0x7bcc000f200300, 0x7bd0000b200323, 0x7bd4000f200323, 0x7bd8000b200309, 0x7bdc000f200309,
    0x7be0000b200303, 0x7be4000f200303, 0x7c000076200313, 0x7c040076200314, 0x7c0803e0000300, 0x7c0c03e0200300,
    0x7c1003e0000301, 0x7c1403e0200301, 0x7c1803e0000342, 0x7c1c03e0200342, 0x7c200072200313, 0x7c240072200314,
    0x7c2803e1000300, 0x7c2c03e1200300, 0x7c3003e1000301, 0x7c3403e1200301, 0x7c3803e1000342, 0x7c3c03e1200342,
    0x7c400076a00313, 0x7c440076a00314, 0x7c4803e2000300, 0x7c4c03e2200300, 0x7c5003e2000301, 0x7c5403e2200301,
    0x7c600072a00313, 0x7c640072a00314, 0x7c6803e3000300, 0x7c6c03e3200300, 0x7c7003e3000301, 0x7c7403e3200301,
    0x7c800076e00313, 0x7c840076e00314, 0x7c8803e4000300, 0x7c8c03e4200300, 0x7c9003e4000301, 0x7c9403e4200301,
    0x7c9803e4000342, 0x7c9c03e4200342, 0x7ca00072e00313, 0x7ca40072e00314, 0x7ca803e5000300, 0x7cac03e5200300,
    0x7cb003e5000301, 0x7cb403e5200301, 0x7cb803e5000342, 0x7cbc03e5200342, 0x7cc00077200313, 0x7cc40077200314,
    0x7cc803e6000300, 0x7ccc03e6200300, 0x7cd003e6000301, 0x7cd403e6200301, 0x7cd803e6000342, 0x7cdc03e6200342,
    0x7ce00073200313, 0x7ce40073200314, 0x7ce803e7000300, 0x7cec03e7200300, 0x7cf003e7000301, 0x7cf403e7200301,
    0x7cf803e7000342, 0x7cfc03e7200342, 0x7d000077e00313, 0x7d040077e00314, 0x7d0803e8000300, 0x7d0c03e8200300,
    0x7d1003e8000301, 0x7d1403e8200301, 0x7d200073e00313, 0x7d240073e00314, 0x7d2803e9000300, 0x7d2c03e9200300,
    0x7d3003e9000301, 0x7d3403e9200301, 0x7d400078a00313, 0x7d440078a00314, 0x7d4803ea000300, 0x7d4c03ea200300,
    0x7d5003ea000301, 0x7d5403ea200301, 0x7d5803ea000342, 0x7d5c03ea200342, 0x7d640074a00314, 0x7d6c03eb200300,
    0x7d7403eb200301, 0x7d7c03eb200342, 0x7d800079200313, 0x7d840079200314, 0x7d8803ec000300, 0x7d8c03ec200300,
    0x7d9003ec000301, 0x7d9403ec200301, 0x7d9803ec000342, 0x7d9c03ec200342, 0x7da00075200313, 0x7da40075200314,
    0x7da803ed000300, 0x7dac03ed200300, 0x7db003ed000301, 0x7db403ed200301, 0x7db803ed000342, 0x7dbc03ed200342,
    0x7dc00076200300, 0x7dc40075800000, 0x7dc80076a00300, 0x7dcc0075a00000, 0x7dd00076e00300, 0x7dd40075c00000,
    0x7dd80077200300, 0x7ddc0075e00000, 0x7de00077e00300, 0x7de40079800000, 0x7de80078a00300, 0x7dec0079a00000,
    0x7df00079200300, 0x7df40079c00000, 0x7e0003e0000345, 0x7e0403e0200345, 0x7e0803e0400345, 0x7e0c03e0600345,
    0x7e1003e0800345, 0x7e1403e0a00345, 0x7e1803e0c00345, 0x7e1c03e0e00345, 0x7e2003e1000345, 0x7e2403e1200345,
    0x7e2803e1400345, 0x7e2c03e1600345, 0x7e3003e1800345, 0x7e3403e1a00345, 0x7e3803e1c00345, 0x7e3c03e1e00345,
    0x7e4003e4000345, 0x7e4403e4200345, 0x7e4803e4400345, 0x7e4c03e4600345, 0x7e5003e4800345, 0x7e5403e4a00345,
    0x7e5803e4c00345, 0x7e5c03e4e00345, 0x7e6003e5000345, 0x7e6403e5200345, 0x7e6803e5400345, 0x7e6c03e5600345,
    0x7e7003e5800345, 0x7e7403e5a00345, 0x7e7803e5c00345, 0x7e7c03e5e00345, 0x7e8003ec000345, 0x7e8403ec200345,
    0x7e8803ec400345, 0x7e8c03ec600345, 0x7e9003ec800345, 0x7e9403eca00345, 0x7e9803ecc00345, 0x7e9c03ece00345,
    0x7ea003ed000345, 0x7ea403ed200345, 0x7ea803ed400345, 0x7eac03ed600345, 0x7eb003ed800345, 0x7eb403eda00345,
    0x7eb803edc00345, 0x7ebc03ede00345, 0x7ec00076200306, 0x7ec40076200304, 0x7ec803ee000345, 0x7ecc0076200345,
    0x7ed00075800345, 0x7ed80076200342, 0x7edc03f6c00345, 0x7ee00072200306, 0x7ee40072200304, 0x7ee80072200300,
    0x7eec0070c00000, 0x7ef00072200345, 0x7ef80077200000, 0x7f040015000342, 0x7f0803ee800345, 0x7f0c0076e00345,
    0x7f100075c00345, 0x7f180076e00342, 0x7f1c03f8c00345, 0x7f200072a00300, 0x7f240071000000, 0x7f280072e00300,
    0x7f2c0071200000, 0x7f300072e00345, 0x7f3403f7e00300, 0x7f3803f7e00301, 0x7f3c03f7e00342, 0x7f400077200306,
    0x7f440077200304, 0x7f480079400300, 0x7f4c0072000000, 0x7f580077200342, 0x7f5c0079400342, 0x7f600073200306,
    0x7f640073200304, 0x7f680073200300, 0x7f6c0071400000, 0x7f7403ffc00300, 0x7f7803ffc00301, 0x7f7c03ffc00342,
    0x7f800078a00306, 0x7f840078a00304, 0x7f880079600300, 0x7f8c0076000000, 0x7f900078200313, 0x7f940078200314,
    0x7f980078a00342, 0x7f9c0079600342, 0x7fa00074a00306, 0x7fa40074a00304, 0x7fa80074a00300, 0x7fac0071c00000,
    0x7fb00074200314, 0x7fb40015000300, 0x7fb80070a00000, 0x7fbc000c000000, 0x7fc803ef800345, 0x7fcc0079200345,
    0x7fd00079c00345, 0x7fd80079200342, 0x7fdc03fec00345, 0x7fe00073e00300, 0x7fe40071800000, 0x7fe80075200300,
    0x7fec0071e00000, 0x7ff00075200345, 0x7ff40016800000, 0x80000400400000, 0x80040400600000, 0x84980075200000,
    0x84a80009600000, 0x84ac0018a00000, 0x86680432000338, 0x866c0432400338, 0x86b80432800338, 0x8734043a000338,
    0x8738043a800338, 0x873c043a400338, 0x88100440600338, 0x88240441000338, 0x88300441600338, 0x88900444600338,
    0x88980444a00338, 0x89040447800338, 0x89100448600338, 0x891c0448a00338, 0x89240449000338, 0x89800007a00338,
    0x8988044c200338, 0x89b40449a00338, 0x89b80007800338, 0x89bc0007c00338, 0x89c0044c800338, 0x89c4044ca00338,
    0x89d0044e400338, 0x89d4044e600338, 0x89e0044ec00338, 0x89e4044ee00338, 0x8a00044f400338, 0x8a04044f600338,
    0x8a100450400338, 0x8a140450600338, 0x8a200450c00338, 0x8a240450e00338, 0x8ab00454400338, 0x8ab40455000338,
    0x8ab80455200338, 0x8abc0455600338, 0x8b80044f800338, 0x8b84044fa00338, 0x8b880452200338, 0x8b8c0452400338,
    0x8ba80456400338, 0x8bac0456600338, 0x8bb00456800338, 0x8bb40456a00338, 0x8ca40601000000, 0x8ca80601200000,
    0xab70055ba00338, 0xc1300609603099, 0xc1380609a03099, 0xc1400609e03099, 0xc148060a203099, 0xc150060a603099,
    0xc158060aa03099, 0xc160060ae03099, 0xc168060b203099, 0xc170060b603099, 0xc178060ba03099, 0xc180060be03099,
    0xc188060c203099, 0xc194060c803099, 0xc19c060cc03099, 0xc1a4060d003099, 0xc1c0060de03099, 0xc1c4060de0309a,
    0xc1cc060e403099, 0xc1d0060e40309a, 0xc1d8060ea03099, 0xc1dc060ea0309a, 0xc1e4060f003099, 0xc1e8060f00309a,
    0xc1f0060f603099, 0xc1f4060f60309a, 0xc2500608c03099, 0xc2780613a03099, 0xc2b00615603099, 0xc2b80615a03099,
    0xc2c00615e03099, 0xc2c80616203099, 0xc2d00616603099, 0xc2d80616a03099, 0xc2e00616e03099, 0xc2e80617203099,
    0xc2f00617603099, 0xc2f80617a03099, 0xc3000617e03099, 0xc3080618203099, 0xc3140618803099, 0xc31c0618c03099,
    0xc3240619003099, 0xc3400619e03099, 0xc3440619e0309a, 0xc34c061a403099, 0xc350061a40309a, 0xc358061aa03099,
    0xc35c061aa0309a, 0xc364061b003099, 0xc368061b00309a, 0xc370061b603099, 0xc374061b60309a, 0xc3d00614c03099,
    0xc3dc061de03099, 0xc3e0061e003099, 0xc3e4061e203099, 0xc3e8061e403099, 0xc3f8061fa03099, 0x3ec7400bb2005b4,
    0x3ec7c00be4005b7, 0x3eca800bd2005c1, 0x3ecac00bd2005c2, 0x3ecb01f692005c1, 0x3ecb41f692005c2,
    0x3ecb800ba0005b7, 0x3ecbc00ba0005b8, 0x3ecc000ba0005bc, 0x3ecc400ba2005bc, 0x3ecc800ba4005bc,
    0x3eccc00ba6005bc, 0x3ecd000ba8005bc, 0x3ecd400baa005bc, 0x3ecd800bac005bc, 0x3ece000bb0005bc,
    0x3ece400bb2005bc, 0x3ece800bb4005bc, 0x3ecec00bb6005bc, 0x3ecf000bb8005bc, 0x3ecf800bbc005bc,
    0x3ed0000bc0005bc, 0x3ed0400bc2005bc, 0x3ed0c00bc6005bc, 0x3ed1000bc8005bc, 0x3ed1800bcc005bc,
    0x3ed1c00bce005bc, 0x3ed2000bd0005bc, 0x3ed2400bd2005bc, 0x3ed2800bd4005bc, 0x3ed2c00baa005b9,
    0x3ed3000ba2005bf, 0x3ed3400bb6005bf, 0x3ed3800bc8005bf,
};

const bmp_cjk_compat_nfd = [_]u21{
    0x8c48, 0x66f4, 0x8eca, 0x8cc8, 0x6ed1, 0x4e32, 0x53e5, 0x9f9c, 0x9f9c, 0x5951, 0x91d1, 0x5587, 0x5948, 0x61f6,
    0x7669, 0x7f85, 0x863f, 0x87ba, 0x88f8, 0x908f, 0x6a02, 0x6d1b, 0x70d9, 0x73de, 0x843d, 0x916a, 0x99f1, 0x4e82,
    0x5375, 0x6b04, 0x721b, 0x862d, 0x9e1e, 0x5d50, 0x6feb, 0x85cd, 0x8964, 0x62c9, 0x81d8, 0x881f, 0x5eca, 0x6717,
    0x6d6a, 0x72fc, 0x90ce, 0x4f86, 0x51b7, 0x52de, 0x64c4, 0x6ad3, 0x7210, 0x76e7, 0x8001, 0x8606, 0x865c, 0x8def,
    0x9732, 0x9b6f, 0x9dfa, 0x788c, 0x797f, 0x7da0, 0x83c9, 0x9304, 0x9e7f, 0x8ad6, 0x58df, 0x5f04, 0x7c60, 0x807e,
    0x7262, 0x78ca, 0x8cc2, 0x96f7, 0x58d8, 0x5c62, 0x6a13, 0x6dda, 0x6f0f, 0x7d2f, 0x7e37, 0x964b, 0x52d2, 0x808b,
    0x51dc, 0x51cc, 0x7a1c, 0x7dbe, 0x83f1, 0x9675, 0x8b80, 0x62cf, 0x6a02, 0x8afe, 0x4e39, 0x5be7, 0x6012, 0x7387,
    0x7570, 0x5317, 0x78fb, 0x4fbf, 0x5fa9, 0x4e0d, 0x6ccc, 0x6578, 0x7d22, 0x53c3, 0x585e, 0x7701, 0x8449, 0x8aaa,
    0x6bba, 0x8fb0, 0x6c88, 0x62fe, 0x82e5, 0x63a0, 0x7565, 0x4eae, 0x5169, 0x51c9, 0x6881, 0x7ce7, 0x826f, 0x8ad2,
    0x91cf, 0x52f5, 0x5442, 0x5973, 0x5eec, 0x65c5, 0x6ffe, 0x792a, 0x95ad, 0x9a6a, 0x9e97, 0x9ece, 0x529b, 0x66c6,
    0x6b77, 0x8f62, 0x5e74, 0x6190, 0x6200, 0x649a, 0x6f23, 0x7149, 0x7489, 0x79ca, 0x7df4, 0x806f, 0x8f26, 0x84ee,
    0x9023, 0x934a, 0x5217, 0x52a3, 0x54bd, 0x70c8, 0x88c2, 0x8aaa, 0x5ec9, 0x5ff5, 0x637b, 0x6bae, 0x7c3e, 0x7375,
    0x4ee4, 0x56f9, 0x5be7, 0x5dba, 0x601c, 0x73b2, 0x7469, 0x7f9a, 0x8046, 0x9234, 0x96f6, 0x9748, 0x9818, 0x4f8b,
    0x79ae, 0x91b4, 0x96b8, 0x60e1, 0x4e86, 0x50da, 0x5bee, 0x5c3f, 0x6599, 0x6a02, 0x71ce, 0x7642, 0x84fc, 0x907c,
    0x9f8d, 0x6688, 0x962e, 0x5289, 0x677b, 0x67f3, 0x6d41, 0x6e9c, 0x7409, 0x7559, 0x786b, 0x7d10, 0x985e, 0x516d,
    0x622e, 0x9678, 0x502b, 0x5d19, 0x6dea, 0x8f2a, 0x5f8b, 0x6144, 0x6817, 0x7387, 0x9686, 0x5229, 0x540f, 0x5c65,
    0x6613, 0x674e, 0x68a8, 0x6ce5, 0x7406, 0x75e2, 0x7f79, 0x88cf, 0x88e1, 0x91cc, 0x96e2, 0x533f, 0x6eba, 0x541d,
    0x71d0, 0x7498, 0x85fa, 0x96a3, 0x9c57, 0x9e9f, 0x6797, 0x6dcb, 0x81e8, 0x7acb, 0x7b20, 0x7c92, 0x72c0, 0x7099,
    0x8b58, 0x4ec0, 0x8336, 0x523a, 0x5207, 0x5ea6, 0x62d3, 0x7cd6, 0x5b85, 0x6d1e, 0x66b4, 0x8f3b, 0x884c, 0x964d,
    0x898b, 0x5ed3, 0x5140, 0x55c0, 0, 0, 0x585a, 0, 0x6674, 0, 0, 0x51de, 0x732a, 0x76ca, 0x793c, 0x795e, 0x7965,
    0x798f, 0x9756, 0x7cbe, 0x7fbd, 0, 0x8612, 0, 0x8af8, 0, 0, 0x9038, 0x90fd, 0, 0, 0, 0x98ef, 0x98fc, 0x9928,
    0x9db4, 0x90de, 0x96b7, 0x4fae, 0x50e7, 0x514d, 0x52c9, 0x52e4, 0x5351, 0x559d, 0x5606, 0x5668, 0x5840, 0x58a8,
    0x5c64, 0x5c6e, 0x6094, 0x6168, 0x618e, 0x61f2, 0x654f, 0x65e2, 0x6691, 0x6885, 0x6d77, 0x6e1a, 0x6f22, 0x716e,
    0x722b, 0x7422, 0x7891, 0x793e, 0x7949, 0x7948, 0x7950, 0x7956, 0x795d, 0x798d, 0x798e, 0x7a40, 0x7a81, 0x7bc0,
    0x7df4, 0x7e09, 0x7e41, 0x7f72, 0x8005, 0x81ed, 0x8279, 0x8279, 0x8457, 0x8910, 0x8996, 0x8b01, 0x8b39, 0x8cd3,
    0x8d08, 0x8fb6, 0x9038, 0x96e3, 0x97ff, 0x983b, 0x6075, 0x242ee, 0x8218, 0, 0, 0x4e26, 0x51b5, 0x5168, 0x4f80,
    0x5145, 0x5180, 0x52c7, 0x52fa, 0x559d, 0x5555, 0x5599, 0x55e2, 0x585a, 0x58b3, 0x5944, 0x5954, 0x5a62, 0x5b28,
    0x5ed2, 0x5ed9, 0x5f69, 0x5fad, 0x60d8, 0x614e, 0x6108, 0x618e, 0x6160, 0x61f2, 0x6234, 0x63c4, 0x641c, 0x6452,
    0x6556, 0x6674, 0x6717, 0x671b, 0x6756, 0x6b79, 0x6bba, 0x6d41, 0x6edb, 0x6ecb, 0x6f22, 0x701e, 0x716e, 0x77a7,
    0x7235, 0x72af, 0x732a, 0x7471, 0x7506, 0x753b, 0x761d, 0x761f, 0x76ca, 0x76db, 0x76f4, 0x774a, 0x7740, 0x78cc,
    0x7ab1, 0x7bc0, 0x7c7b, 0x7d5b, 0x7df4, 0x7f3e, 0x8005, 0x8352, 0x83ef, 0x8779, 0x8941, 0x8986, 0x8996, 0x8abf,
    0x8af8, 0x8acb, 0x8b01, 0x8afe, 0x8aed, 0x8b39, 0x8b8a, 0x8d08, 0x8f38, 0x9072, 0x9199, 0x9276, 0x967c, 0x96e3,
    0x9756, 0x97db, 0x97ff, 0x980b, 0x983b, 0x9b12, 0x9f9c, 0x2284a, 0x22844, 0x233d5, 0x3b9d, 0x4018, 0x4039,
    0x25249, 0x25cd0, 0x27ed3, 0x9f43, 0x9f8e,
};

const bmp_ccc_packed = [_]u64{
    0x3000314e6, 0x3150315e8, 0x3160319dc, 0x31a031ae8, 0x31b031bd8, 0x31c0320dc, 0x3210322ca, 0x3230326dc,
    0x3270328ca, 0x3290333dc, 0x334033801, 0x339033cdc, 0x33d0344e6, 0x3450345f0, 0x3460346e6, 0x3470349dc,
    0x34a034ce6, 0x34d034edc, 0x3500352e6, 0x3530356dc, 0x3570357e6, 0x3580358e8, 0x359035adc, 0x35b035be6,
    0x35c035ce9, 0x35d035eea, 0x35f035fe9, 0x3600361ea, 0x3620362e9, 0x363036fe6, 0x4830487e6, 0x5910591dc,
    0x5920595e6, 0x5960596dc, 0x5970599e6, 0x59a059ade, 0x59b059bdc, 0x59c05a1e6, 0x5a205a7dc, 0x5a805a9e6,
    0x5aa05aadc, 0x5ab05ace6, 0x5ad05adde, 0x5ae05aee4, 0x5af05afe6, 0x5b005b00a, 0x5b105b10b, 0x5b205b20c,
    0x5b305b30d, 0x5b405b40e, 0x5b505b50f, 0x5b605b610, 0x5b705b711, 0x5b805b812, 0x5b905ba13, 0x5bb05bb14,
    0x5bc05bc15, 0x5bd05bd16, 0x5bf05bf17, 0x5c105c118, 0x5c205c219, 0x5c405c4e6, 0x5c505c5dc, 0x5c705c712,
    0x6100617e6, 0x61806181e, 0x61906191f, 0x61a061a20, 0x64b064b1b, 0x64c064c1c, 0x64d064d1d, 0x64e064e1e,
    0x64f064f1f, 0x650065020, 0x651065121, 0x652065222, 0x6530654e6, 0x6550656dc, 0x657065be6, 0x65c065cdc,
    0x65d065ee6, 0x65f065fdc, 0x670067023, 0x6d606dce6, 0x6df06e2e6, 0x6e306e3dc, 0x6e406e4e6, 0x6e706e8e6,
    0x6ea06eadc, 0x6eb06ece6, 0x6ed06eddc, 0x711071124, 0x7300730e6, 0x7310731dc, 0x7320733e6, 0x7340734dc,
    0x7350736e6, 0x7370739dc, 0x73a073ae6, 0x73b073cdc, 0x73d073de6, 0x73e073edc, 0x73f0741e6, 0x7420742dc,
    0x7430743e6, 0x7440744dc, 0x7450745e6, 0x7460746dc, 0x7470747e6, 0x7480748dc, 0x749074ae6, 0x7eb07f1e6,
    0x7f207f2dc, 0x7f307f3e6, 0x7fd07fddc, 0x8160819e6, 0x81b0823e6, 0x8250827e6, 0x829082de6, 0x859085bdc,
    0x8d308d3dc, 0x8d408e1e6, 0x8e308e3dc, 0x8e408e5e6, 0x8e608e6dc, 0x8e708e8e6, 0x8e908e9dc, 0x8ea08ece6,
    0x8ed08efdc, 0x8f008f01b, 0x8f108f11c, 0x8f208f21d, 0x8f308f5e6, 0x8f608f6dc, 0x8f708f8e6, 0x8f908fadc,
    0x8fb08ffe6, 0x93c093c07, 0x94d094d09, 0x9510951e6, 0x9520952dc, 0x9530954e6, 0x9bc09bc07, 0x9cd09cd09,
    0x9fe09fee6, 0xa3c0a3c07, 0xa4d0a4d09, 0xabc0abc07, 0xacd0acd09, 0xb3c0b3c07, 0xb4d0b4d09, 0xbcd0bcd09,
    0xc4d0c4d09, 0xc550c5554, 0xc560c565b, 0xcbc0cbc07, 0xccd0ccd09, 0xd3b0d3c09, 0xd4d0d4d09, 0xdca0dca09,
    0xe380e3967, 0xe3a0e3a09, 0xe480e4b6b, 0xeb80eb976, 0xeba0eba09, 0xec80ecb7a, 0xf180f19dc, 0xf350f35dc,
    0xf370f37dc, 0xf390f39d8, 0xf710f7181, 0xf720f7282, 0xf740f7484, 0xf7a0f7d82, 0xf800f8082, 0xf820f83e6,
    0xf840f8409, 0xf860f87e6, 0xfc60fc6dc, 0x1037103707, 0x1039103a09, 0x108d108ddc, 0x135d135fe6, 0x1714171409,
    0x1734173409, 0x17d217d209, 0x17dd17dde6, 0x18a918a9e4, 0x19391939de, 0x193a193ae6, 0x193b193bdc, 0x1a171a17e6,
    0x1a181a18dc, 0x1a601a6009, 0x1a751a7ce6, 0x1a7f1a7fdc, 0x1ab01ab4e6, 0x1ab51abadc, 0x1abb1abce6, 0x1abd1abddc,
    0x1abf1ac0dc, 0x1b341b3407, 0x1b441b4409, 0x1b6b1b6be6, 0x1b6c1b6cdc, 0x1b6d1b73e6, 0x1baa1bab09, 0x1be61be607,
    0x1bf21bf309, 0x1c371c3707, 0x1cd01cd2e6, 0x1cd41cd401, 0x1cd51cd9dc, 0x1cda1cdbe6, 0x1cdc1cdfdc, 0x1ce01ce0e6,
    0x1ce21ce801, 0x1ced1ceddc, 0x1cf41cf4e6, 0x1cf81cf9e6, 0x1dc01dc1e6, 0x1dc21dc2dc, 0x1dc31dc9e6, 0x1dca1dcadc,
    0x1dcb1dcce6, 0x1dcd1dcdea, 0x1dce1dced6, 0x1dcf1dcfdc, 0x1dd01dd0ca, 0x1dd11df5e6, 0x1df61df6e8, 0x1df71df8e4,
    0x1df91df9dc, 0x1dfb1dfbe6, 0x1dfc1dfce9, 0x1dfd1dfddc, 0x1dfe1dfee6, 0x1dff1dffdc, 0x20d020d1e6, 0x20d220d301,
    0x20d420d7e6, 0x20d820da01, 0x20db20dce6, 0x20e120e1e6, 0x20e520e601, 0x20e720e7e6, 0x20e820e8dc, 0x20e920e9e6,
    0x20ea20eb01, 0x20ec20efdc, 0x20f020f0e6, 0x2cef2cf1e6, 0x2d7f2d7f09, 0x2de02dffe6, 0x302a302ada, 0x302b302be4,
    0x302c302ce8, 0x302d302dde, 0x302e302fe0, 0x3099309a08, 0xa66fa66fe6, 0xa674a67de6, 0xa69ea69fe6, 0xa6f0a6f1e6,
    0xa806a80609, 0xa82ca82c09, 0xa8c4a8c409, 0xa8e0a8f1e6, 0xa92ba92ddc, 0xa953a95309, 0xa9b3a9b307, 0xa9c0a9c009,
    0xaab0aab0e6, 0xaab2aab3e6, 0xaab4aab4dc, 0xaab7aab8e6, 0xaabeaabfe6, 0xaac1aac1e6, 0xaaf6aaf609, 0xabedabed09,
    0xfb1efb1e1a, 0xfe20fe26e6, 0xfe27fe2ddc, 0xfe2efe2fe6,
};

const bmp_cf_runs_packed = [_]u64{
    0x41005a01000020, 0xb500b501000307, 0xc600c601000020, 0xd000d001000020, 0xd800d801000020, 0xde00de01000020,
    0x110011001000001, 0x126012601000001, 0x132013201000001, 0x13f014102000001, 0x14a014a01000001,
    0x152015201000001, 0x166016601000001, 0x17f017f01fffef4, 0x1810181010000d2, 0x182018402000001,
    0x1860186010000ce, 0x187018701000001, 0x189018a010000cd, 0x18b018b01000001, 0x18e018e0100004f,
    0x18f018f010000ca, 0x1900190010000cb, 0x191019101000001, 0x1930193010000cd, 0x1940194010000cf,
    0x1960196010000d3, 0x1970197010000d1, 0x198019801000001, 0x19c019c010000d3, 0x19d019d010000d5,
    0x19f019f010000d6, 0x1a201a402000001, 0x1a601a6010000da, 0x1a701a701000001, 0x1a901a9010000da,
    0x1ac01ac01000001, 0x1ae01ae010000da, 0x1b101b2010000d9, 0x1b301b502000001, 0x1b701b7010000db,
    0x1b801b801000001, 0x1bc01bc01000001, 0x1c401c401000002, 0x1c501c501000001, 0x1c701c701000002,
    0x1c801c801000001, 0x1ca01ca01000002, 0x1cb01cb01000001, 0x1e401e401000001, 0x1f101f101000002,
    0x1f201f201000001, 0x1f601f601ffff9f, 0x1f701f701ffffc8, 0x21c021c01000001, 0x220022001ffff7e,
    0x222022402000001, 0x23a023a01002a2b, 0x23b023b01000001, 0x23d023d01ffff5d, 0x23e023e01002a28,
    0x241024101000001, 0x243024301ffff3d, 0x244024401000045, 0x245024501000047, 0x246024e02000001,
    0x345034501000074, 0x370037202000001, 0x376037601000001, 0x37f037f01000074, 0x39103a101000020,
    0x3a303a901000020, 0x3c203c201000001, 0x3cf03cf01000008, 0x3d003d001ffffe2, 0x3d103d101ffffe7,
    0x3d503d501fffff1, 0x3d603d601ffffea, 0x3d803ee02000001, 0x3f003f001ffffca, 0x3f103f101ffffd0,
    0x3f403f401ffffc4, 0x3f503f501ffffc0, 0x3f703f701000001, 0x3f903f901fffff9, 0x3fa03fa01000001,
    0x3fd03ff01ffff7e, 0x402040402000050, 0x405040601000050, 0x408040b01000050, 0x40f040f01000050,
    0x410041801000020, 0x41a042f01000020, 0x460047402000001, 0x478048002000001, 0x48a04be02000001,
    0x4c004c00100000f, 0x4c304cd02000001, 0x4d404d401000001, 0x4d804d801000001, 0x4e004e001000001,
    0x4e804e801000001, 0x4f604f601000001, 0x4fa052e02000001, 0x531055601000030, 0x10a010c501001c60,
    0x10c710c701001c60, 0x10cd10cd01001c60, 0x13f813fd01fffff8, 0x1c801c8001ffe7b2, 0x1c811c8101ffe7b3,
    0x1c821c8201ffe7bc, 0x1c831c8401ffe7be, 0x1c851c8501ffe7bd, 0x1c861c8601ffe7c4, 0x1c871c8701ffe7dc,
    0x1c881c88010089c3, 0x1c901cba01fff440, 0x1cbd1cbf01fff440, 0x1efa1efe02000001, 0x213221320100001c,
    0x2160216f01000010, 0x2183218301000001, 0x24b624cf0100001a, 0x2c002c2e01000030, 0x2c602c6001000001,
    0x2c622c6201ffd609, 0x2c632c6301fff11a, 0x2c642c6401ffd619, 0x2c672c6b02000001, 0x2c6d2c6d01ffd5e4,
    0x2c6e2c6e01ffd603, 0x2c6f2c6f01ffd5e1, 0x2c702c7001ffd5e2, 0x2c722c7201000001, 0x2c752c7501000001,
    0x2c7e2c7f01ffd5c1, 0x2c802ce202000001, 0x2ceb2ced02000001, 0x2cf22cf201000001, 0xa640a66c02000001,
    0xa680a69a02000001, 0xa722a72e02000001, 0xa732a76e02000001, 0xa779a77b02000001, 0xa77da77d01ff75fc,
    0xa77ea78602000001, 0xa78ba78b01000001, 0xa78da78d01ff5ad8, 0xa790a79202000001, 0xa796a7a802000001,
    0xa7aaa7aa01ff5abc, 0xa7aba7ab01ff5ab1, 0xa7aca7ac01ff5ab5, 0xa7ada7ad01ff5abf, 0xa7aea7ae01ff5abc,
    0xa7b0a7b001ff5aee, 0xa7b1a7b101ff5ad6, 0xa7b2a7b201ff5aeb, 0xa7b3a7b3010003a0, 0xa7b4a7be02000001,
    0xa7c2a7c201000001, 0xa7c4a7c401ffffd0, 0xa7c5a7c501ff5abd, 0xa7c6a7c601ff75c8, 0xa7c7a7c902000001,
    0xa7f5a7f501000001, 0xab70abbf01ff6830, 0xff21ff3a01000020,
};

const CfMulti = struct { cp: u16, len: u8, seq: [3]u16 };
const bmp_cf_multi = [_]CfMulti{
    .{ .cp = 0x00df, .len = 2, .seq = .{ 0x0073, 0x0073, 0x0000 } },
    .{ .cp = 0x0149, .len = 2, .seq = .{ 0x02bc, 0x006e, 0x0000 } },
    .{ .cp = 0x0587, .len = 2, .seq = .{ 0x0565, 0x0582, 0x0000 } },
    .{ .cp = 0x1e9a, .len = 2, .seq = .{ 0x0061, 0x02be, 0x0000 } },
    .{ .cp = 0x1e9e, .len = 2, .seq = .{ 0x0073, 0x0073, 0x0000 } },
    .{ .cp = 0xfb00, .len = 2, .seq = .{ 0x0066, 0x0066, 0x0000 } },
    .{ .cp = 0xfb01, .len = 2, .seq = .{ 0x0066, 0x0069, 0x0000 } },
    .{ .cp = 0xfb02, .len = 2, .seq = .{ 0x0066, 0x006c, 0x0000 } },
    .{ .cp = 0xfb03, .len = 3, .seq = .{ 0x0066, 0x0066, 0x0069 } },
    .{ .cp = 0xfb04, .len = 3, .seq = .{ 0x0066, 0x0066, 0x006c } },
    .{ .cp = 0xfb05, .len = 2, .seq = .{ 0x0073, 0x0074, 0x0000 } },
    .{ .cp = 0xfb06, .len = 2, .seq = .{ 0x0073, 0x0074, 0x0000 } },
    .{ .cp = 0xfb13, .len = 2, .seq = .{ 0x0574, 0x0576, 0x0000 } },
    .{ .cp = 0xfb14, .len = 2, .seq = .{ 0x0574, 0x0565, 0x0000 } },
    .{ .cp = 0xfb15, .len = 2, .seq = .{ 0x0574, 0x056b, 0x0000 } },
    .{ .cp = 0xfb16, .len = 2, .seq = .{ 0x057e, 0x0576, 0x0000 } },
    .{ .cp = 0xfb17, .len = 2, .seq = .{ 0x0574, 0x056d, 0x0000 } },
};

const smp_nfd_packed = [_]u64{
    0x4426822132110ba, 0x4427022136110ba, 0x442ac2214a110ba, 0x444b82226211127, 0x444bc2226411127, 0x44d2c2268e1133e,
    0x44d302268e11357, 0x44e0c22704113c9, 0x44e1422708113bb, 0x44e3822716113c2, 0x44e4422720113c9, 0x44f1422784113c2,
    0x44f1c22784113b8, 0x44f2022784113c9, 0x452ec22972114ba, 0x452f022972114b0, 0x452f822972114bd, 0x456e822b70115af,
    0x456ec22b72115af, 0x464e02326a11930, 0x584842c23c1611e, 0x584882c23c16129, 0x5848c2c23c1611f, 0x584902c2521611f,
    0x584942c23c16120, 0x584982c2421611f, 0x5849c2c2441611f, 0x584a02c24216120, 0x5b5a02dace16d67, 0x5b5a42dac616d67,
    0x5b5a82dad216d67, 0x745783a2ae1d165, 0x7457c3a2b01d165, 0x745803a2be1d16e, 0x745843a2be1d16f, 0x745883a2be1d170,
    0x7458c3a2be1d171, 0x745903a2be1d172, 0x746ec3a3721d165, 0x746f03a3741d165, 0x746f43a3761d16e, 0x746f83a3781d16e,
    0x746fc3a3761d16f, 0x747003a3781d16f,
};

const smp_cjk_compat_nfd = [_]u21{
    0x4e3d, 0x4e38, 0x4e41, 0x20122, 0x4f60, 0x4fae, 0x4fbb, 0x5002, 0x507a, 0x5099, 0x50e7, 0x50cf,
    0x349e, 0x2063a, 0x514d, 0x5154, 0x5164, 0x5177, 0x2051c, 0x34b9, 0x5167, 0x518d, 0x2054b, 0x5197,
    0x51a4, 0x4ecc, 0x51ac, 0x51b5, 0x291df, 0x51f5, 0x5203, 0x34df, 0x523b, 0x5246, 0x5272, 0x5277,
    0x3515, 0x52c7, 0x52c9, 0x52e4, 0x52fa, 0x5305, 0x5306, 0x5317, 0x5349, 0x5351, 0x535a, 0x5373,
    0x537d, 0x537f, 0x537f, 0x537f, 0x20a2c, 0x7070, 0x53ca, 0x53df, 0x20b63, 0x53eb, 0x53f1, 0x5406,
    0x549e, 0x5438, 0x5448, 0x5468, 0x54a2, 0x54f6, 0x5510, 0x5553, 0x5563, 0x5584, 0x5584, 0x5599,
    0x55ab, 0x55b3, 0x55c2, 0x5716, 0x5606, 0x5717, 0x5651, 0x5674, 0x5207, 0x58ee, 0x57ce, 0x57f4,
    0x580d, 0x578b, 0x5832, 0x5831, 0x58ac, 0x214e4, 0x58f2, 0x58f7, 0x5906, 0x591a, 0x5922, 0x5962,
    0x216a8, 0x216ea, 0x59ec, 0x5a1b, 0x5a27, 0x59d8, 0x5a66, 0x36ee, 0x36fc, 0x5b08, 0x5b3e, 0x5b3e,
    0x219c8, 0x5bc3, 0x5bd8, 0x5be7, 0x5bf3, 0x21b18, 0x5bff, 0x5c06, 0x5f53, 0x5c22, 0x3781, 0x5c60,
    0x5c6e, 0x5cc0, 0x5c8d, 0x21de4, 0x5d43, 0x21de6, 0x5d6e, 0x5d6b, 0x5d7c, 0x5de1, 0x5de2, 0x382f,
    0x5dfd, 0x5e28, 0x5e3d, 0x5e69, 0x3862, 0x22183, 0x387c, 0x5eb0, 0x5eb3, 0x5eb6, 0x5eca, 0x2a392,
    0x5efe, 0x22331, 0x22331, 0x8201, 0x5f22, 0x5f22, 0x38c7, 0x232b8, 0x261da, 0x5f62, 0x5f6b, 0x38e3,
    0x5f9a, 0x5fcd, 0x5fd7, 0x5ff9, 0x6081, 0x393a, 0x391c, 0x6094, 0x226d4, 0x60c7, 0x6148, 0x614c,
    0x614e, 0x614c, 0x617a, 0x618e, 0x61b2, 0x61a4, 0x61af, 0x61de, 0x61f2, 0x61f6, 0x6210, 0x621b,
    0x625d, 0x62b1, 0x62d4, 0x6350, 0x22b0c, 0x633d, 0x62fc, 0x6368, 0x6383, 0x63e4, 0x22bf1, 0x6422,
    0x63c5, 0x63a9, 0x3a2e, 0x6469, 0x647e, 0x649d, 0x6477, 0x3a6c, 0x654f, 0x656c, 0x2300a, 0x65e3,
    0x66f8, 0x6649, 0x3b19, 0x6691, 0x3b08, 0x3ae4, 0x5192, 0x5195, 0x6700, 0x669c, 0x80ad, 0x43d9,
    0x6717, 0x671b, 0x6721, 0x675e, 0x6753, 0x233c3, 0x3b49, 0x67fa, 0x6785, 0x6852, 0x6885, 0x2346d,
    0x688e, 0x681f, 0x6914, 0x3b9d, 0x6942, 0x69a3, 0x69ea, 0x6aa8, 0x236a3, 0x6adb, 0x3c18, 0x6b21,
    0x238a7, 0x6b54, 0x3c4e, 0x6b72, 0x6b9f, 0x6bba, 0x6bbb, 0x23a8d, 0x21d0b, 0x23afa, 0x6c4e, 0x23cbc,
    0x6cbf, 0x6ccd, 0x6c67, 0x6d16, 0x6d3e, 0x6d77, 0x6d41, 0x6d69, 0x6d78, 0x6d85, 0x23d1e, 0x6d34,
    0x6e2f, 0x6e6e, 0x3d33, 0x6ecb, 0x6ec7, 0x23ed1, 0x6df9, 0x6f6e, 0x23f5e, 0x23f8e, 0x6fc6, 0x7039,
    0x701e, 0x701b, 0x3d96, 0x704a, 0x707d, 0x7077, 0x70ad, 0x20525, 0x7145, 0x24263, 0x719c, 0x243ab,
    0x7228, 0x7235, 0x7250, 0x24608, 0x7280, 0x7295, 0x24735, 0x24814, 0x737a, 0x738b, 0x3eac, 0x73a5,
    0x3eb8, 0x3eb8, 0x7447, 0x745c, 0x7471, 0x7485, 0x74ca, 0x3f1b, 0x7524, 0x24c36, 0x753e, 0x24c92,
    0x7570, 0x2219f, 0x7610, 0x24fa1, 0x24fb8, 0x25044, 0x3ffc, 0x4008, 0x76f4, 0x250f3, 0x250f2, 0x25119,
    0x25133, 0x771e, 0x771f, 0x771f, 0x774a, 0x4039, 0x778b, 0x4046, 0x4096, 0x2541d, 0x784e, 0x788c,
    0x78cc, 0x40e3, 0x25626, 0x7956, 0x2569a, 0x256c5, 0x798f, 0x79eb, 0x412f, 0x7a40, 0x7a4a, 0x7a4f,
    0x2597c, 0x25aa7, 0x25aa7, 0x7aee, 0x4202, 0x25bab, 0x7bc6, 0x7bc9, 0x4227, 0x25c80, 0x7cd2, 0x42a0,
    0x7ce8, 0x7ce3, 0x7d00, 0x25f86, 0x7d63, 0x4301, 0x7dc7, 0x7e02, 0x7e45, 0x4334, 0x26228, 0x26247,
    0x4359, 0x262d9, 0x7f7a, 0x2633e, 0x7f95, 0x7ffa, 0x8005, 0x264da, 0x26523, 0x8060, 0x265a8, 0x8070,
    0x2335f, 0x43d5, 0x80b2, 0x8103, 0x440b, 0x813e, 0x5ab5, 0x267a7, 0x267b5, 0x23393, 0x2339c, 0x8201,
    0x8204, 0x8f9e, 0x446b, 0x8291, 0x828b, 0x829d, 0x52b3, 0x82b1, 0x82b3, 0x82bd, 0x82e6, 0x26b3c,
    0x82e5, 0x831d, 0x8363, 0x83ad, 0x8323, 0x83bd, 0x83e7, 0x8457, 0x8353, 0x83ca, 0x83cc, 0x83dc,
    0x26c36, 0x26d6b, 0x26cd5, 0x452b, 0x84f1, 0x84f3, 0x8516, 0x273ca, 0x8564, 0x26f2c, 0x455d, 0x4561,
    0x26fb1, 0x270d2, 0x456b, 0x8650, 0x865c, 0x8667, 0x8669, 0x86a9, 0x8688, 0x870e, 0x86e2, 0x8779,
    0x8728, 0x876b, 0x8786, 0x45d7, 0x87e1, 0x8801, 0x45f9, 0x8860, 0x8863, 0x27667, 0x88d7, 0x88de,
    0x4635, 0x88fa, 0x34bb, 0x278ae, 0x27966, 0x46be, 0x46c7, 0x8aa0, 0x8aed, 0x8b8a, 0x8c55, 0x27ca8,
    0x8cab, 0x8cc1, 0x8d1b, 0x8d77, 0x27f2f, 0x20804, 0x8dcb, 0x8dbc, 0x8df0, 0x208de, 0x8ed4, 0x8f38,
    0x285d2, 0x285ed, 0x9094, 0x90f1, 0x9111, 0x2872e, 0x911b, 0x9238, 0x92d7, 0x92d8, 0x927c, 0x93f9,
    0x9415, 0x28bfa, 0x958b, 0x4995, 0x95b7, 0x28d77, 0x49e6, 0x96c3, 0x5db2, 0x9723, 0x29145, 0x2921a,
    0x4a6e, 0x4a76, 0x97e0, 0x2940a, 0x4ab2, 0x29496, 0x980b, 0x980b, 0x9829, 0x295b6, 0x98e2, 0x4b33,
    0x9929, 0x99a7, 0x99c2, 0x99fe, 0x4bce, 0x29b30, 0x9b12, 0x9c40, 0x9cfd, 0x4cce, 0x4ced, 0x9d67,
    0x2a0ce, 0x4cf8, 0x2a105, 0x2a20e, 0x2a291, 0x9ebb, 0x4d56, 0x9ef9, 0x9efe, 0x9f05, 0x9f0f, 0x9f16,
    0x9f3b, 0x2a600,
};

const smp_ccc_packed = [_]u64{
    0x203fa101fddc, 0x205c0102e0dc, 0x206ec1037ae6, 0x2141a10a0ddc, 0x2141e10a0fe6, 0x2147010a38e6,
    0x2147210a3901, 0x2147410a3adc, 0x2147e10a3f09, 0x215ca10ae5e6, 0x215cc10ae6dc, 0x21a4810d27e6,
    0x21ad210d6de6, 0x21d5610eace6, 0x21df410efbdc, 0x21dfa10effdc, 0x21e8c10f47dc, 0x21e9010f4ae6,
    0x21e9610f4bdc, 0x21e9810f4ce6, 0x21e9a10f50dc, 0x21f0410f82e6, 0x21f0610f83dc, 0x21f0810f84e6,
    0x21f0a10f85dc, 0x2208c1104609, 0x220e01107009, 0x220fe1107f09, 0x22172110b909, 0x22174110ba07,
    0x2220011102e6, 0x222661113409, 0x222e61117307, 0x22380111c009, 0x22394111ca07, 0x2246a1123509,
    0x2246c1123607, 0x225d2112e907, 0x225d4112ea09, 0x226761133c07, 0x2269a1134d09, 0x226cc1136ce6,
    0x226e011374e6, 0x2279c113d009, 0x228841144209, 0x2288c1144607, 0x228bc1145ee6, 0x22984114c209,
    0x22986114c307, 0x22b7e115bf09, 0x22b80115c007, 0x22c7e1163f09, 0x22d6c116b609, 0x22d6e116b707,
    0x22e561172b09, 0x230721183909, 0x230741183a07, 0x2327a1193e09, 0x232861194307, 0x233c0119e009,
    0x2346811a3409, 0x2348e11a4709, 0x2353211a9909, 0x2387e11c3f09, 0x23a8411d4207, 0x23a8811d4509,
    0x23b2e11d9709, 0x23e8211f4209, 0x2c25e1612f09, 0x2d5e016af401, 0x2d66016b36e6, 0x2dfe016ff106,
    0x3793c1bc9e01, 0x3a2ca1d166d8, 0x3a2ce1d16901, 0x3a2da1d16de2, 0x3a2dc1d172d8, 0x3a2f61d182dc,
    0x3a30a1d189e6, 0x3a3141d18bdc, 0x3a3541d1ade6, 0x3a4841d244e6, 0x3c0001e006e6, 0x3c0101e018e6,
    0x3c0361e021e6, 0x3c0461e024e6, 0x3c04c1e02ae6, 0x3c11e1e08fe6, 0x3c2601e136e6, 0x3c55c1e2aee6,
    0x3c5d81e2efe6, 0x3c9d81e4ede8, 0x3c9dc1e4eedc, 0x3c9de1e4efe6, 0x3cbdc1e5eee6, 0x3cbde1e5efdc,
    0x3cdc61e6e3e6, 0x3cdcc1e6e6e6, 0x3cddc1e6efe6, 0x3cdea1e6f5e6, 0x3d1a01e8d6dc, 0x3d2881e949e6,
    0x3d2941e94a07,
};

const SmpCfRun = struct { start: u21, end: u21, delta: i21 };
const smp_cf_runs = [_]SmpCfRun{
    .{ .start = 0x10400, .end = 0x10427, .delta = 40 },
    .{ .start = 0x104b0, .end = 0x104d3, .delta = 40 },
    .{ .start = 0x10570, .end = 0x1057a, .delta = 39 },
    .{ .start = 0x1057c, .end = 0x1058a, .delta = 39 },
    .{ .start = 0x1058c, .end = 0x10592, .delta = 39 },
    .{ .start = 0x10594, .end = 0x10595, .delta = 39 },
    .{ .start = 0x10c80, .end = 0x10cb2, .delta = 64 },
    .{ .start = 0x10d50, .end = 0x10d65, .delta = 32 },
    .{ .start = 0x118a0, .end = 0x118bf, .delta = 32 },
    .{ .start = 0x16e40, .end = 0x16e5f, .delta = 32 },
    .{ .start = 0x16ea0, .end = 0x16eb8, .delta = 27 },
    .{ .start = 0x1e900, .end = 0x1e921, .delta = 34 },
};

fn lookupNfd1Step(cp: u21) ?[2]u21 {
    if (cp < 0x00c0 or cp > 0x10ffff) return null;
    if (cp < 0x10000) {
        if (cp >= 0xf900 and cp <= 0xfad9) {
            const mapped = bmp_cjk_compat_nfd[cp - 0xf900];
            return if (mapped != 0) .{ mapped, 0 } else null;
        }
        var lo: usize = 0;
        var hi: usize = bmp_nfd_packed.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const e = bmp_nfd_packed[mid];
            const k: u21 = @intCast(e >> 42);
            if (k == cp) {
                return .{
                    @intCast((e >> 21) & 0x1fffff),
                    @intCast(e & 0x1fffff),
                };
            }
            if (k < cp) lo = mid + 1 else hi = mid;
        }
        return null;
    }
    if (cp >= 0x2f800 and cp <= 0x2fa1d) {
        const mapped = smp_cjk_compat_nfd[cp - 0x2f800];
        return if (mapped != 0) .{ mapped, 0 } else null;
    }
    var lo: usize = 0;
    var hi: usize = smp_nfd_packed.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = smp_nfd_packed[mid];
        const k: u21 = @intCast(e >> 42);
        if (k == cp) {
            return .{
                @intCast((e >> 21) & 0x1fffff),
                @intCast(e & 0x1fffff),
            };
        }
        if (k < cp) lo = mid + 1 else hi = mid;
    }
    return null;
}

fn decomposeCpRecursive(
    allocator: std.mem.Allocator,
    cp: u21,
    out: *std.ArrayList(u21),
) std.mem.Allocator.Error!void {
    if (cp >= 0xac00 and cp <= 0xd7a3) {
        const s_idx: u21 = cp - 0xac00;
        try out.append(allocator, 0x1100 + s_idx / 588);
        try out.append(allocator, 0x1161 + (s_idx % 588) / 28);
        const t: u21 = s_idx % 28;
        if (t != 0) try out.append(allocator, 0x11a7 + t);
        return;
    }
    if (lookupNfd1Step(cp)) |pair| {
        try decomposeCpRecursive(allocator, pair[0], out);
        if (pair[1] != 0) try decomposeCpRecursive(allocator, pair[1], out);
        return;
    }
    try out.append(allocator, cp);
}

fn lookupCcc(cp: u21) u8 {
    if (cp < 0x0300 or cp > 0x10ffff) return 0;
    if (cp < 0x10000) {
        var lo: usize = 0;
        var hi: usize = bmp_ccc_packed.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const e = bmp_ccc_packed[mid];
            const start: u21 = @intCast(e >> 24);
            const end: u21 = @intCast((e >> 8) & 0xffff);
            if (cp < start) {
                hi = mid;
            } else if (cp > end) {
                lo = mid + 1;
            } else {
                return @intCast(e & 0xff);
            }
        }
        return 0;
    }
    var lo: usize = 0;
    var hi: usize = smp_ccc_packed.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = smp_ccc_packed[mid];
        const start: u21 = @intCast(e >> 29);
        const end: u21 = @intCast((e >> 8) & 0x1fffff);
        if (cp < start) {
            hi = mid;
        } else if (cp > end) {
            lo = mid + 1;
        } else {
            return @intCast(e & 0xff);
        }
    }
    return 0;
}

fn sortCanonicalCombining(cps: []u21) void {
    var idx: usize = 1;
    while (idx < cps.len) : (idx += 1) {
        const c = lookupCcc(cps[idx]);
        if (c == 0) continue;
        var k = idx;
        while (k > 0) {
            const prev_c = lookupCcc(cps[k - 1]);
            if (prev_c == 0 or prev_c <= c) break;
            const tmp = cps[k];
            cps[k] = cps[k - 1];
            cps[k - 1] = tmp;
            k -= 1;
        }
    }
}

fn casefoldSingle(cp: u21) ?u21 {
    if (cp < 0x80) return if (cp >= 'A' and cp <= 'Z') cp + 32 else null;
    if (cp > 0x10ffff) return null;
    if (cp < 0x10000) {
        var lo: usize = 0;
        var hi: usize = bmp_cf_runs_packed.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const e = bmp_cf_runs_packed[mid];
            const start: u21 = @intCast(e >> 48);
            const end: u21 = @intCast((e >> 32) & 0xffff);
            if (cp < start) {
                hi = mid;
            } else if (cp > end) {
                lo = mid + 1;
            } else {
                const stride: u21 = @intCast((e >> 24) & 0xff);
                if (stride == 2 and ((cp - start) & 1) != 0) return null;
                const raw_d: u24 = @intCast(e & 0xffffff);
                const delta: i32 = @as(i24, @bitCast(raw_d));
                return @intCast(@as(i32, @intCast(cp)) + delta);
            }
        }
        return null;
    }
    for (smp_cf_runs) |run| {
        if (cp < run.start) break;
        if (cp <= run.end) {
            return @intCast(@as(i32, @intCast(cp)) + @as(i32, run.delta));
        }
    }
    return null;
}

fn casefoldMultiBmp(cp: u21) ?CfMulti {
    if (cp < 0x00df or cp >= 0x10000) return null;
    for (bmp_cf_multi) |m| {
        if (m.cp == cp) return m;
        if (m.cp > cp) break;
    }
    return null;
}

/// Normalizes a single filename component to canonical NFD (`ignore_case == false`) or
/// Unicode D145 canonical caseless form `toNFD(toCasefold(toNFD(comp)))` (`ignore_case == true`).
/// Preserves invalid UTF-8 bytes losslessly via `[2]u8{ 0, raw_byte }` so distinct invalid byte
/// sequences never falsely collide on U+FFFD.
pub fn foldUnicodeComponent(
    allocator: std.mem.Allocator,
    comp: []const u8,
    ignore_case: bool,
) std.mem.Allocator.Error![]u8 {
    var nfd_cps: std.ArrayList(u21) = .empty;
    defer nfd_cps.deinit(allocator);

    var i: usize = 0;
    while (i < comp.len) {
        const b0 = comp[i];
        if (b0 < 0x80) {
            try nfd_cps.append(allocator, b0);
            i += 1;
            continue;
        }
        if (std.unicode.utf8ByteSequenceLength(b0)) |seq_len| {
            if (i + seq_len <= comp.len) {
                if (std.unicode.utf8Decode(comp[i .. i + seq_len])) |cp| {
                    try decomposeCpRecursive(allocator, cp, &nfd_cps);
                    i += seq_len;
                    continue;
                } else |_| {}
            }
        } else |_| {}
        try nfd_cps.append(allocator, 0x110000 + @as(u21, b0));
        i += 1;
    }
    sortCanonicalCombining(nfd_cps.items);

    var folded_cps: std.ArrayList(u21) = .empty;
    defer folded_cps.deinit(allocator);

    const active_cps: []const u21 = if (!ignore_case)
        nfd_cps.items
    else blk: {
        for (nfd_cps.items) |cp| {
            if (cp <= 0x10ffff) {
                if (casefoldSingle(cp)) |mapped| {
                    try decomposeCpRecursive(allocator, mapped, &folded_cps);
                    continue;
                }
                if (casefoldMultiBmp(cp)) |m| {
                    for (m.seq[0..m.len]) |s_cp| {
                        try decomposeCpRecursive(allocator, s_cp, &folded_cps);
                    }
                    continue;
                }
            }
            try folded_cps.append(allocator, cp);
        }
        sortCanonicalCombining(folded_cps.items);
        break :blk folded_cps.items;
    };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (active_cps) |cp| {
        if (cp >= 0x110000) {
            try out.appendSlice(allocator, &.{ 0, @intCast(cp - 0x110000) });
        } else {
            var ubuf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &ubuf) catch unreachable;
            try out.appendSlice(allocator, ubuf[0..n]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn pathsAliasUnderUnicodeFold(
    allocator: std.mem.Allocator,
    path_a: []const u8,
    path_b: []const u8,
    ignore_case: bool,
) !bool {
    var it_a = std.mem.splitScalar(u8, path_a, '/');
    var it_b = std.mem.splitScalar(u8, path_b, '/');
    while (true) {
        const ca = it_a.next();
        const cb = it_b.next();
        if (ca == null and cb == null) return true;
        if (ca == null or cb == null) return false;
        const a = ca.?;
        const b = cb.?;
        if (std.mem.eql(u8, a, b)) continue;
        if (!sliceHasNonAscii(a) and !sliceHasNonAscii(b)) {
            if (!ignore_case or !std.ascii.eqlIgnoreCase(a, b)) return false;
            continue;
        }
        const fa = try foldUnicodeComponent(allocator, a, ignore_case);
        defer allocator.free(fa);
        const fb = try foldUnicodeComponent(allocator, b, ignore_case);
        defer allocator.free(fb);
        if (!std.mem.eql(u8, fa, fb)) return false;
    }
}

const ParentCompICaseKey = struct {
    parent: []const u8,
    comp: []const u8,
};

const ParentCompICaseCtx = struct {
    pub fn hash(_: @This(), k: ParentCompICaseKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(k.parent);
        h.update(&.{0});
        var buf: [64]u8 = undefined;
        var i: usize = 0;
        while (i < k.comp.len) {
            const n = @min(buf.len, k.comp.len - i);
            for (k.comp[i .. i + n], 0..) |c, j| {
                buf[j] = std.ascii.toLower(c);
            }
            h.update(buf[0..n]);
            i += n;
        }
        return h.final();
    }

    pub fn eql(_: @This(), a: ParentCompICaseKey, b: ParentCompICaseKey) bool {
        return std.mem.eql(u8, a.parent, b.parent) and std.ascii.eqlIgnoreCase(a.comp, b.comp);
    }
};

const ParentFoldedKey = struct {
    parent: []const u8,
    folded: []const u8,
};

const ParentFoldedCtx = struct {
    pub fn hash(_: @This(), k: ParentFoldedKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(k.parent);
        h.update(&.{0xff});
        h.update(k.folded);
        return h.final();
    }

    pub fn eql(_: @This(), a: ParentFoldedKey, b: ParentFoldedKey) bool {
        return std.mem.eql(u8, a.parent, b.parent) and std.mem.eql(u8, a.folded, b.folded);
    }
};

/// Rejects target trees containing sibling or file-vs-directory paths that collide on the
/// destination filesystem (`Foo` + `foo`, `bar` + `BAR/x`, or `NFC` + `NFD` on APFS) with
/// `error.UnrepresentableTargetTree` before any index or worktree mutation.
pub fn checkTargetTreeRepresentable(
    allocator: std.mem.Allocator,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    target_ancestors: *const std.StringHashMapUnmanaged(void),
    ignore_case: bool,
    ignore_unicode_norm: bool,
) !void {
    // 1. Exact file-vs-directory D/F collision check (always enforced).
    {
        var anc_it = target_ancestors.keyIterator();
        while (anc_it.next()) |a_ptr| {
            if (target_map.get(a_ptr.*)) |te| {
                if (!te.isDirLike()) return error.UnrepresentableTargetTree;
            }
        }
    }

    if (!ignore_case and !ignore_unicode_norm) return;

    const total_nodes = target_ancestors.count() + target_map.count();
    if (total_nodes <= 1) return;

    const ParentCompSet = std.HashMapUnmanaged(
        ParentCompICaseKey,
        void,
        ParentCompICaseCtx,
        std.hash_map.default_max_load_percentage,
    );
    var icase_seen: ParentCompSet = .empty;
    defer icase_seen.deinit(allocator);
    if (ignore_case) {
        try icase_seen.ensureTotalCapacity(allocator, @intCast(total_nodes));
    }

    var any_non_ascii = false;

    const Visit = struct {
        fn node(
            node_path: []const u8,
            icase: bool,
            seen: *ParentCompSet,
            saw_non_ascii: *bool,
        ) !void {
            const parent = Dir.path.dirname(node_path) orelse "";
            const comp = Dir.path.basename(node_path);
            if (sliceHasNonAscii(comp)) saw_non_ascii.* = true;
            if (icase) {
                const gop = seen.getOrPutAssumeCapacity(.{ .parent = parent, .comp = comp });
                if (gop.found_existing and !std.mem.eql(u8, gop.key_ptr.comp, comp)) {
                    return error.UnrepresentableTargetTree;
                }
            }
        }
    };

    var anc_it = target_ancestors.keyIterator();
    while (anc_it.next()) |a_ptr| {
        try Visit.node(a_ptr.*, ignore_case, &icase_seen, &any_non_ascii);
    }
    var t_it = target_map.keyIterator();
    while (t_it.next()) |k_ptr| {
        const k = k_ptr.*;
        if (target_ancestors.contains(k)) continue;
        try Visit.node(k, ignore_case, &icase_seen, &any_non_ascii);
    }

    if (!any_non_ascii) return;

    // Slow path: run full Unicode NFD (+ CaseFold when `ignore_case`) ONLY on directories
    // that contain at least one non-ASCII child component.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var non_ascii_parents: std.StringHashMapUnmanaged(void) = .empty;
    {
        var a2 = target_ancestors.keyIterator();
        while (a2.next()) |a_ptr| {
            const p = a_ptr.*;
            if (sliceHasNonAscii(Dir.path.basename(p))) {
                try non_ascii_parents.put(arena, Dir.path.dirname(p) orelse "", {});
            }
        }
        var t2 = target_map.keyIterator();
        while (t2.next()) |k_ptr| {
            const k = k_ptr.*;
            if (target_ancestors.contains(k)) continue;
            if (sliceHasNonAscii(Dir.path.basename(k))) {
                try non_ascii_parents.put(arena, Dir.path.dirname(k) orelse "", {});
            }
        }
    }

    const FoldedMap = std.HashMapUnmanaged(
        ParentFoldedKey,
        []const u8,
        ParentFoldedCtx,
        std.hash_map.default_max_load_percentage,
    );
    var folded_seen: FoldedMap = .empty;

    const CheckFold = struct {
        fn run(
            ar: std.mem.Allocator,
            node_path: []const u8,
            icase: bool,
            na_parents: *const std.StringHashMapUnmanaged(void),
            fmap: *FoldedMap,
        ) !void {
            const parent = Dir.path.dirname(node_path) orelse "";
            if (!na_parents.contains(parent)) return;
            const comp = Dir.path.basename(node_path);
            const folded = try foldUnicodeComponent(ar, comp, icase);
            const gop = try fmap.getOrPut(ar, .{ .parent = parent, .folded = folded });
            if (!gop.found_existing) {
                gop.value_ptr.* = comp;
            } else if (!std.mem.eql(u8, gop.value_ptr.*, comp)) {
                return error.UnrepresentableTargetTree;
            }
        }
    };

    var a3 = target_ancestors.keyIterator();
    while (a3.next()) |a_ptr| {
        try CheckFold.run(arena, a_ptr.*, ignore_case, &non_ascii_parents, &folded_seen);
    }
    var t3 = target_map.keyIterator();
    while (t3.next()) |k_ptr| {
        const k = k_ptr.*;
        if (target_ancestors.contains(k)) continue;
        try CheckFold.run(arena, k, ignore_case, &non_ascii_parents, &folded_seen);
    }
}

const PruneParentCtx = struct {
    allocator: std.mem.Allocator,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    target_ancestors: *const std.StringHashMapUnmanaged(void),
    target_icase_dirs: *const ICaseDirIndex,
    target_ancestor_inodes: *std.AutoHashMapUnmanaged(InodeType, void),
    target_ancestors_loaded: *bool,
    non_prunable_dirs: *std.StringHashMapUnmanaged(void),
    fs_matcher: *const FsMatcher,
    seed_inodes: *const std.AutoHashMapUnmanaged(InodeType, void),
    ephemeral_inodes: *const std.AutoHashMapUnmanaged(InodeType, void),
    clean_build: bool,
    ignore_case: bool,
};

fn isDirTreeOnlyEmptyOrSpecial(
    allocator: std.mem.Allocator,
    io: Io,
    parent: Dir,
    name: []const u8,
    dir_rel: []const u8,
    fs_matcher: *const FsMatcher,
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

fn pruneEmptyParentsAtRoot(
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    ctx: *const PruneParentCtx,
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
                const st = ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch break :blk false;
                if (st.kind != .directory) break :blk false;
                const is_target_anc = isTargetAncestorDir(
                    ctx.allocator,
                    io,
                    root_dir,
                    ctx.target_map,
                    ctx.target_ancestors,
                    ctx.target_icase_dirs,
                    ctx.target_ancestor_inodes,
                    ctx.target_ancestors_loaded,
                    ctx.ignore_case,
                    dir_rel,
                    st.inode,
                ) catch break :blk false;
                if (!is_target_anc and
                    !ctx.seed_inodes.contains(st.inode) and
                    (ctx.clean_build or !ctx.ephemeral_inodes.contains(st.inode)) and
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

pub fn freeStringSet(allocator: std.mem.Allocator, set: *std.StringHashMapUnmanaged(void)) void {
    var it = set.keyIterator();
    while (it.next()) |k| allocator.free(k.*);
    set.deinit(allocator);
}

pub fn freeTrackedModeMap(allocator: std.mem.Allocator, map: *TrackedModeMap) void {
    var it = map.keyIterator();
    while (it.next()) |k| allocator.free(k.*);
    map.deinit(allocator);
}

pub fn freeTargetMap(allocator: std.mem.Allocator, map: *std.StringHashMapUnmanaged(TargetEntry)) void {
    var it = map.iterator();
    while (it.next()) |kv| {
        allocator.free(kv.key_ptr.*);
        allocator.free(kv.value_ptr.mode);
        allocator.free(kv.value_ptr.obj_type);
    }
    map.deinit(allocator);
}

pub fn collectNullSeparatedSet(
    allocator: std.mem.Allocator,
    raw: []const u8,
) !std.StringHashMapUnmanaged(void) {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    errdefer freeStringSet(allocator, &set);

    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        const norm = runner.normalizeRelPath(rec);
        if (norm.len == 0 or set.contains(norm)) continue;
        const dup = try allocator.dupe(u8, norm);
        {
            errdefer allocator.free(dup);
            try set.put(allocator, dup, {});
        }
    }
    return set;
}

pub fn parseLsFilesStageZ(allocator: std.mem.Allocator, raw: []const u8) !TrackedModeMap {
    var map: TrackedModeMap = .empty;
    errdefer freeTrackedModeMap(allocator, &map);

    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        const tab_idx = std.mem.indexOfScalar(u8, rec, '\t') orelse continue;
        const meta = rec[0..tab_idx];
        const norm = runner.normalizeRelPath(rec[tab_idx + 1 ..]);
        if (norm.len == 0) continue;
        const sp_idx = std.mem.indexOfScalar(u8, meta, ' ') orelse continue;
        const mode = meta[0..sp_idx];
        const is_dir_like = std.mem.eql(u8, mode, "160000") or std.mem.eql(u8, mode, "040000");

        if (map.getPtr(norm)) |existing| {
            if (is_dir_like) existing.* = true;
            continue;
        }
        const dup = try allocator.dupe(u8, norm);
        {
            errdefer allocator.free(dup);
            try map.put(allocator, dup, is_dir_like);
        }
    }
    return map;
}

pub fn parseLsTreeZ(allocator: std.mem.Allocator, raw: []const u8) !std.StringHashMapUnmanaged(TargetEntry) {
    var map: std.StringHashMapUnmanaged(TargetEntry) = .empty;
    errdefer freeTargetMap(allocator, &map);

    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        const tab_idx = std.mem.indexOfScalar(u8, rec, '\t') orelse continue;
        const meta = rec[0..tab_idx];
        const norm = runner.normalizeRelPath(rec[tab_idx + 1 ..]);
        if (norm.len == 0) continue;

        const sp1 = std.mem.indexOfScalar(u8, meta, ' ') orelse continue;
        const sp2 = std.mem.indexOfScalarPos(u8, meta, sp1 + 1, ' ') orelse continue;
        const mode_str = meta[0..sp1];
        const type_str = meta[sp1 + 1 .. sp2];
        const sha_str = meta[sp2 + 1 ..];
        const sha = runner.parseShaHex(sha_str) orelse return error.InvalidSha;

        if (map.contains(norm)) continue;
        try map.ensureUnusedCapacity(allocator, 1);
        {
            const key_dup = try allocator.dupe(u8, norm);
            errdefer allocator.free(key_dup);
            const mode_dup = try allocator.dupe(u8, mode_str);
            errdefer allocator.free(mode_dup);
            const type_dup = try allocator.dupe(u8, type_str);

            map.putAssumeCapacityNoClobber(key_dup, .{
                .mode = mode_dup,
                .obj_type = type_dup,
                .sha = sha,
            });
        }
    }
    return map;
}

fn isPathOrParentOfAny(rel_path: []const u8, candidates: []const []const u8) bool {
    const norm = runner.normalizeRelPath(rel_path);
    for (candidates) |raw_cand| {
        const cand = runner.normalizeRelPath(raw_cand);
        if (cand.len == 0) continue;
        if (seeds.matchesPathPattern(norm, cand)) return true;
        // Also protect parent directories that contain a seed/ephemeral path.
        if (cand.len > norm.len and
            std.mem.startsWith(u8, cand, norm) and
            cand[norm.len] == '/')
        {
            return true;
        }
    }
    return false;
}

fn foldRelPathOwned(
    allocator: std.mem.Allocator,
    raw_path: []const u8,
    ignore_case: bool,
    ignore_unicode_norm: bool,
) std.mem.Allocator.Error![]u8 {
    const norm = runner.normalizeRelPath(raw_path);
    if (norm.len == 0 or (!ignore_case and !ignore_unicode_norm)) {
        return allocator.dupe(u8, norm);
    }
    if (!sliceHasNonAscii(norm)) {
        if (!ignore_case) return allocator.dupe(u8, norm);
        const out = try allocator.alloc(u8, norm.len);
        for (norm, 0..) |c, idx| out[idx] = std.ascii.toLower(c);
        return out;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var it = std.mem.splitScalar(u8, norm, '/');
    var first = true;
    while (it.next()) |comp| {
        if (!first) try out.append(allocator, '/');
        first = false;
        if (!sliceHasNonAscii(comp)) {
            if (ignore_case) {
                for (comp) |c| try out.append(allocator, std.ascii.toLower(c));
            } else {
                try out.appendSlice(allocator, comp);
            }
        } else {
            const folded_comp = try foldUnicodeComponent(allocator, comp, ignore_case);
            defer allocator.free(folded_comp);
            try out.appendSlice(allocator, folded_comp);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn prefoldPatternSlice(
    arena: std.mem.Allocator,
    raw_list: []const []const u8,
    ignore_case: bool,
    ignore_unicode_norm: bool,
) std.mem.Allocator.Error![]const []const u8 {
    if (raw_list.len == 0 or (!ignore_case and !ignore_unicode_norm)) return &.{};
    const out = try arena.alloc([]const u8, raw_list.len);
    for (raw_list, 0..) |p, idx| {
        out[idx] = try foldRelPathOwned(arena, p, ignore_case, ignore_unicode_norm);
    }
    return out;
}

/// Pre-folded pattern matcher unifying case-insensitive and Unicode-canonical-equivalent
/// (`NFD` + Planes 0–16 case folding) matching for inherited seeds and ephemeral policies.
const FsMatcher = struct {
    ignore_case: bool,
    ignore_unicode_norm: bool,
    raw_seeds: []const []const u8,
    raw_ephemeral: []const []const u8,
    raw_ephemeral_policy: []const []const u8,
    folded_seeds: []const []const u8 = &.{},
    folded_ephemeral: []const []const u8 = &.{},
    folded_ephemeral_policy: []const []const u8 = &.{},

    fn init(
        arena: std.mem.Allocator,
        ignore_case: bool,
        ignore_unicode_norm: bool,
        seed_rel_paths: []const []const u8,
        ephemeral_rel_paths: []const []const u8,
        ephemeral_policy_paths: []const []const u8,
    ) std.mem.Allocator.Error!FsMatcher {
        return .{
            .ignore_case = ignore_case,
            .ignore_unicode_norm = ignore_unicode_norm,
            .raw_seeds = seed_rel_paths,
            .raw_ephemeral = ephemeral_rel_paths,
            .raw_ephemeral_policy = ephemeral_policy_paths,
            .folded_seeds = try prefoldPatternSlice(arena, seed_rel_paths, ignore_case, ignore_unicode_norm),
            .folded_ephemeral = try prefoldPatternSlice(arena, ephemeral_rel_paths, ignore_case, ignore_unicode_norm),
            .folded_ephemeral_policy = try prefoldPatternSlice(arena, ephemeral_policy_paths, ignore_case, ignore_unicode_norm),
        };
    }

    fn isSeedPathOrParent(self: *const FsMatcher, fallback_allocator: std.mem.Allocator, rel_path: []const u8) bool {
        if (isPathOrParentOfAny(rel_path, self.raw_seeds)) return true;
        if (self.folded_seeds.len == 0) return false;
        var sfb = std.heap.stackFallback(512, fallback_allocator);
        const alloc = sfb.get();
        const folded = foldRelPathOwned(alloc, rel_path, self.ignore_case, self.ignore_unicode_norm) catch return false;
        defer alloc.free(folded);
        return isPathOrParentOfAny(folded, self.folded_seeds);
    }

    fn isEphemeralPathOrParent(self: *const FsMatcher, fallback_allocator: std.mem.Allocator, rel_path: []const u8) bool {
        if (isPathOrParentOfAny(rel_path, self.raw_ephemeral)) return true;
        if (self.folded_ephemeral.len == 0) return false;
        var sfb = std.heap.stackFallback(512, fallback_allocator);
        const alloc = sfb.get();
        const folded = foldRelPathOwned(alloc, rel_path, self.ignore_case, self.ignore_unicode_norm) catch return false;
        defer alloc.free(folded);
        return isPathOrParentOfAny(folded, self.folded_ephemeral);
    }

    fn matchesEphemeral(self: *const FsMatcher, fallback_allocator: std.mem.Allocator, rel_path: []const u8) bool {
        if (seeds.matchesAnyPattern(rel_path, self.raw_ephemeral)) return true;
        if (self.folded_ephemeral.len == 0) return false;
        var sfb = std.heap.stackFallback(512, fallback_allocator);
        const alloc = sfb.get();
        const folded = foldRelPathOwned(alloc, rel_path, self.ignore_case, self.ignore_unicode_norm) catch return false;
        defer alloc.free(folded);
        return seeds.matchesAnyPattern(folded, self.folded_ephemeral);
    }

    fn matchesEphemeralPolicy(self: *const FsMatcher, fallback_allocator: std.mem.Allocator, rel_path: []const u8) bool {
        if (seeds.matchesAnyPattern(rel_path, self.raw_ephemeral_policy)) return true;
        if (self.folded_ephemeral_policy.len == 0) return false;
        var sfb = std.heap.stackFallback(512, fallback_allocator);
        const alloc = sfb.get();
        const folded = foldRelPathOwned(alloc, rel_path, self.ignore_case, self.ignore_unicode_norm) catch return false;
        defer alloc.free(folded);
        return seeds.matchesAnyPattern(folded, self.folded_ephemeral_policy);
    }
};

const PreservedLookupCache = struct {
    tracked_icase_loaded: bool = false,
    tracked_icase_file: ICaseStringMap = .empty,
    tracked_icase_dir: ICaseStringMap = .empty,
    tracked_non_ascii_checked: bool = false,
    tracked_has_non_ascii: bool = false,
    tracked_non_ascii_inodes: std.AutoHashMapUnmanaged(InodeType, []const u8) = .empty,
    untracked_inodes_loaded: bool = false,
    untracked_inodes: std.AutoHashMapUnmanaged(InodeType, void) = .empty,
    eph_inodes_loaded: bool = false,
    eph_inodes: std.AutoHashMapUnmanaged(InodeType, void) = .empty,

    fn deinit(self: *PreservedLookupCache, allocator: std.mem.Allocator) void {
        self.tracked_icase_file.deinit(allocator);
        self.tracked_icase_dir.deinit(allocator);
        self.tracked_non_ascii_inodes.deinit(allocator);
        self.untracked_inodes.deinit(allocator);
        self.eph_inodes.deinit(allocator);
        self.* = undefined;
    }
};

const DeletableCtx = struct {
    allocator: std.mem.Allocator,
    current_tracked: *const TrackedModeMap,
    current_tracked_ancestors: *const std.StringHashMapUnmanaged(void),
    current_tracked_icase_ancestors: *const ICaseStringSet,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    untracked_set: *const std.StringHashMapUnmanaged(void),
    deletable_ignored: []const []const u8,
    fs_matcher: *const FsMatcher,
    seed_rel_paths: []const []const u8,
    ephemeral_policy_paths: []const []const u8,
    seed_inodes: *const std.AutoHashMapUnmanaged(InodeType, void),
    ephemeral_inodes: *const std.AutoHashMapUnmanaged(InodeType, void),
    deletable_ignored_inodes: *const std.AutoHashMapUnmanaged(InodeType, void),
    clean_build: bool,
    clean_ignored: bool,
    ignore_case: bool,
    cache: *PreservedLookupCache,
};

fn isPathCoveredByAnyDirOrExact(rel_path: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |p| {
        if (p.len == 0) continue;
        if (std.mem.eql(u8, rel_path, p)) return true;
        if (rel_path.len > p.len and
            std.mem.startsWith(u8, rel_path, p) and
            rel_path[p.len] == '/')
        {
            return true;
        }
    }
    return false;
}

fn isNonDirScheduledForDelete(ctx: DeletableCtx, rel_path: []const u8) bool {
    if (ctx.target_map.contains(rel_path)) return false;
    if (ctx.current_tracked.get(rel_path)) |is_dir_like| {
        if (!is_dir_like) return true;
        return !ctx.fs_matcher.isSeedPathOrParent(ctx.allocator, rel_path);
    }
    if (ctx.untracked_set.contains(rel_path)) {
        if (ctx.fs_matcher.matchesEphemeralPolicy(ctx.allocator, rel_path)) {
            return ctx.clean_build;
        }
        if (ctx.fs_matcher.isSeedPathOrParent(ctx.allocator, rel_path)) {
            return false;
        }
        return true;
    }
    if (isPathCoveredByAnyDirOrExact(rel_path, ctx.deletable_ignored)) {
        return true;
    }
    if (ctx.clean_build and ctx.fs_matcher.matchesEphemeralPolicy(ctx.allocator, rel_path) and
        !ctx.fs_matcher.isSeedPathOrParent(ctx.allocator, rel_path))
    {
        return true;
    }
    return false;
}

const InodeType = @TypeOf(@as(Io.File.Stat, undefined).inode);

fn statRelAtRootNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) ?Io.File.Stat {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch return null;
    defer ph.deinit(io);
    return ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch null;
}

/// Fallback for case-insensitive and/or normalization-insensitive filesystems (e.g. macOS APFS):
/// `readdir` yields raw on-disk case/NFD bytes while Git (`core.precomposeUnicode`, `ls-tree`,
/// `ls-files`) may carry NFC or canonical index casing (`bar` vs `BAR`, `café` NFC vs NFD).
/// Comparing FD-anchored `O_NOFOLLOW` inode identity bridges both ASCII/Unicode case aliases and
/// NFC<->NFD without Unicode tables while failing closed on preserved seeds/ephemerals/targets.
fn isNonDirScheduledForDeleteByInode(
    io: Io,
    root_dir: Dir,
    ctx: DeletableCtx,
    rel_path: []const u8,
    known_inode: ?InodeType,
) bool {
    const want_inode = known_inode orelse blk: {
        const st = statRelAtRootNoFollow(io, root_dir, rel_path) orelse return false;
        break :blk st.inode;
    };

    if (ctx.seed_inodes.contains(want_inode)) return false;
    if (!ctx.clean_build and ctx.ephemeral_inodes.contains(want_inode)) {
        return false;
    }

    var ct_it = ctx.current_tracked.iterator();
    while (ct_it.next()) |kv| {
        const k = kv.key_ptr.*;
        if (kv.value_ptr.* or ctx.target_map.contains(k)) continue;
        if (statRelAtRootNoFollow(io, root_dir, k)) |st| {
            if (st.inode == want_inode) return true;
        }
    }

    var ut_it = ctx.untracked_set.keyIterator();
    while (ut_it.next()) |k_ptr| {
        const k = k_ptr.*;
        if (!isNonDirScheduledForDelete(ctx, k)) continue;
        if (statRelAtRootNoFollow(io, root_dir, k)) |st| {
            if (st.inode == want_inode) return true;
        }
    }

    for (ctx.deletable_ignored) |p| {
        if (statRelAtRootNoFollow(io, root_dir, p)) |st| {
            if (st.inode == want_inode) return true;
        }
    }
    return false;
}

const ResolvedDiskPath = struct {
    disk_rel: []u8,
    inodes: []InodeType,

    fn deinit(self: *ResolvedDiskPath, allocator: std.mem.Allocator) void {
        allocator.free(self.disk_rel);
        allocator.free(self.inodes);
        self.* = undefined;
    }
};

fn resolveOnDiskRelPathAndInodes(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    ignore_case: bool,
) std.mem.Allocator.Error!?ResolvedDiskPath {
    const trimmed = validateRelPathStrict(rel_path) catch return null;
    var comp_count: usize = 0;
    var count_it = std.mem.splitScalar(u8, trimmed, '/');
    while (count_it.next()) |_| comp_count += 1;

    var out_path: std.ArrayList(u8) = .empty;
    errdefer out_path.deinit(allocator);
    var inodes: std.ArrayList(InodeType) = .empty;
    errdefer inodes.deinit(allocator);

    var cur = root_dir;
    var cur_owned = false;
    defer if (cur_owned) cur.close(io);

    const may_alias = ignore_case or (comptime builtin.os.tag == .macos);
    var it = std.mem.splitScalar(u8, trimmed, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        const st = cur.statFile(io, comp, .{ .follow_symlinks = false }) catch return null;
        try inodes.append(allocator, st.inode);

        if (idx > 0) try out_path.append(allocator, '/');
        if (!may_alias) {
            try out_path.appendSlice(allocator, comp);
        } else {
            var matched_name: ?[]u8 = null;
            defer if (matched_name) |m| allocator.free(m);

            const comp_non_ascii = sliceHasNonAscii(comp);
            var iter = cur.iterate();
            while (iter.next(io) catch null) |entry| {
                if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
                if (std.mem.eql(u8, entry.name, comp)) {
                    if (matched_name) |m| allocator.free(m);
                    matched_name = try allocator.dupe(u8, comp);
                    break;
                }
                if (matched_name != null) continue;
                if (!comp_non_ascii and !sliceHasNonAscii(entry.name)) {
                    if (!ignore_case or !std.ascii.eqlIgnoreCase(entry.name, comp)) continue;
                }
                const est = cur.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
                if (est.inode == st.inode) {
                    matched_name = try allocator.dupe(u8, entry.name);
                }
            }
            try out_path.appendSlice(allocator, matched_name orelse comp);
        }

        if (idx + 1 < comp_count) {
            const next = cur.openDir(io, comp, .{
                .iterate = true,
                .follow_symlinks = false,
            }) catch return null;
            if (cur_owned) cur.close(io);
            cur = next;
            cur_owned = true;
        }
    }

    const disk_rel = try out_path.toOwnedSlice(allocator);
    errdefer allocator.free(disk_rel);
    const inodes_slice = try inodes.toOwnedSlice(allocator);
    return .{
        .disk_rel = disk_rel,
        .inodes = inodes_slice,
    };
}

fn matchesAnyPatternForFs(
    allocator: std.mem.Allocator,
    rel_path: []const u8,
    patterns: []const []const u8,
    ignore_case: bool,
) !bool {
    if (seeds.matchesAnyPattern(rel_path, patterns)) return true;
    const ignore_unicode_norm = ignore_case or (comptime builtin.os.tag == .macos);
    if ((!ignore_case and !ignore_unicode_norm) or patterns.len == 0) return false;

    const folded_path = try foldRelPathOwned(allocator, rel_path, ignore_case, ignore_unicode_norm);
    defer allocator.free(folded_path);
    for (patterns) |pat| {
        const folded_pat = try foldRelPathOwned(allocator, pat, ignore_case, ignore_unicode_norm);
        defer allocator.free(folded_pat);
        if (seeds.matchesPathPattern(folded_path, folded_pat)) return true;
    }
    return false;
}

fn populateLiteralCandidateInodes(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    candidates: []const []const u8,
    out_set: *std.AutoHashMapUnmanaged(InodeType, void),
) !void {
    for (candidates) |raw_cand| {
        const cand = runner.normalizeRelPath(raw_cand);
        if (cand.len == 0 or std.mem.indexOfAny(u8, cand, "*?[") != null) continue;
        if (statRelAtRootNoFollow(io, root_dir, cand)) |st| {
            try out_set.put(allocator, st.inode, {});
        }
    }
}

fn isCurrentlyTrackedOrAlias(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    ctx: DeletableCtx,
    rel_path: []const u8,
    want_inode: InodeType,
    want_dir_like: bool,
) !bool {
    if (ctx.current_tracked.get(rel_path)) |is_dir_like| {
        if (is_dir_like == want_dir_like or !ctx.fs_matcher.isSeedPathOrParent(allocator, rel_path)) return true;
    }
    if (!ctx.ignore_case and (comptime builtin.os.tag != .macos)) return false;

    if (ctx.ignore_case) {
        if (!ctx.cache.tracked_icase_loaded) {
            var it = ctx.current_tracked.iterator();
            while (it.next()) |kv| {
                const map_ptr = if (kv.value_ptr.*) &ctx.cache.tracked_icase_dir else &ctx.cache.tracked_icase_file;
                if (!map_ptr.contains(kv.key_ptr.*)) {
                    try map_ptr.put(allocator, kv.key_ptr.*, kv.key_ptr.*);
                }
            }
            ctx.cache.tracked_icase_loaded = true;
        }
        const map_ptr = if (want_dir_like) &ctx.cache.tracked_icase_dir else &ctx.cache.tracked_icase_file;
        if (map_ptr.get(rel_path)) |tracked_key| {
            if (statRelAtRootNoFollow(io, root_dir, tracked_key)) |st_t| {
                if (st_t.inode == want_inode) return true;
            }
        }
    }

    if (!ctx.cache.tracked_non_ascii_checked) {
        var has_na = false;
        var it = ctx.current_tracked.keyIterator();
        while (it.next()) |k_ptr| {
            if (sliceHasNonAscii(k_ptr.*)) {
                has_na = true;
                break;
            }
        }
        ctx.cache.tracked_has_non_ascii = has_na;
        if (has_na) {
            var it2 = ctx.current_tracked.iterator();
            while (it2.next()) |kv| {
                if (statRelAtRootNoFollow(io, root_dir, kv.key_ptr.*)) |st_t| {
                    try ctx.cache.tracked_non_ascii_inodes.put(allocator, st_t.inode, kv.key_ptr.*);
                }
            }
        }
        ctx.cache.tracked_non_ascii_checked = true;
    }

    if (ctx.cache.tracked_has_non_ascii or sliceHasNonAscii(rel_path)) {
        if (ctx.cache.tracked_non_ascii_inodes.get(want_inode)) |tracked_key| {
            if (ctx.current_tracked.get(tracked_key)) |is_dir_like| {
                if (is_dir_like == want_dir_like and
                    try pathsAliasUnderUnicodeFold(allocator, rel_path, tracked_key, ctx.ignore_case))
                {
                    return true;
                }
            }
        }
    }
    return false;
}

fn isUntrackedNonIgnoredOrAlias(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    ctx: DeletableCtx,
    rel_path: []const u8,
    disk_rel: []const u8,
    want_inode: InodeType,
) !bool {
    if (ctx.untracked_set.contains(rel_path) or ctx.untracked_set.contains(disk_rel)) return true;
    if (!ctx.ignore_case and (comptime builtin.os.tag != .macos)) return false;

    if (!ctx.cache.untracked_inodes_loaded) {
        var it = ctx.untracked_set.keyIterator();
        while (it.next()) |k_ptr| {
            if (statRelAtRootNoFollow(io, root_dir, k_ptr.*)) |st_u| {
                try ctx.cache.untracked_inodes.put(allocator, st_u.inode, {});
            }
        }
        ctx.cache.untracked_inodes_loaded = true;
    }
    return ctx.cache.untracked_inodes.contains(want_inode);
}

const PreservedConflictError = error{
    PreservedSeedConflict,
    PreservedIgnoredConflict,
    PreservedBuildConflict,
};

/// Classifies an existing on-disk non-tracked entry at `rel_path` (`want_inode`) that would be
/// overwritten or replaced by checking out a target commit entry or creating a target parent dir.
/// Returns a distinct conflict error when the entry is a preserved seed, preserved post-clone
/// gitignored entry (`!ctx.clean_ignored`), or preserved ephemeral entry (`!ctx.clean_build`).
fn classifyPreservedCollision(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    ctx: DeletableCtx,
    rel_path: []const u8,
    want_inode: InodeType,
    kind: Io.File.Kind,
) (std.mem.Allocator.Error || PreservedConflictError)!?PreservedConflictError {
    var resolved_opt = try resolveOnDiskRelPathAndInodes(allocator, io, root_dir, rel_path, ctx.ignore_case);
    defer if (resolved_opt) |*r| r.deinit(allocator);
    const disk_rel = if (resolved_opt) |r| r.disk_rel else rel_path;
    const chain_inodes: []const InodeType = if (resolved_opt) |r| r.inodes else &.{want_inode};

    // 1. Ephemeral policy (`exclude_dirs` / `warm_dirs`): preserved when `!clean_build`, replaceable when `clean_build`.
    var is_ephemeral = try matchesAnyPatternForFs(allocator, rel_path, ctx.ephemeral_policy_paths, ctx.ignore_case);
    if (!is_ephemeral and !std.mem.eql(u8, disk_rel, rel_path)) {
        is_ephemeral = try matchesAnyPatternForFs(allocator, disk_rel, ctx.ephemeral_policy_paths, ctx.ignore_case);
    }
    if (!is_ephemeral and (ctx.ignore_case or (comptime builtin.os.tag == .macos)) and ctx.ephemeral_policy_paths.len > 0) {
        if (!ctx.cache.eph_inodes_loaded) {
            try populateLiteralCandidateInodes(allocator, io, root_dir, ctx.ephemeral_policy_paths, &ctx.cache.eph_inodes);
            ctx.cache.eph_inodes_loaded = true;
        }
        for (chain_inodes) |ino| {
            if (ctx.cache.eph_inodes.contains(ino)) {
                is_ephemeral = true;
                break;
            }
        }
    }
    if (is_ephemeral) {
        return if (!ctx.clean_build) error.PreservedBuildConflict else null;
    }

    // 2. Inherited workspace seeds: ALWAYS survive restore (even under `--clean-ignored` / `--clean-build`).
    if (ctx.seed_rel_paths.len > 0) {
        var is_seed = try matchesAnyPatternForFs(allocator, rel_path, ctx.seed_rel_paths, ctx.ignore_case);
        if (!is_seed and !std.mem.eql(u8, disk_rel, rel_path)) {
            is_seed = try matchesAnyPatternForFs(allocator, disk_rel, ctx.seed_rel_paths, ctx.ignore_case);
        }
        if (!is_seed and (ctx.ignore_case or (comptime builtin.os.tag == .macos))) {
            for (chain_inodes) |ino| {
                if (ctx.seed_inodes.contains(ino)) {
                    is_seed = true;
                    break;
                }
            }
        }
        if (is_seed) return error.PreservedSeedConflict;
    }

    // 3. Post-clone gitignored files/symlinks: any on-disk `.file`/`.sym_link` that is neither
    //    currently tracked nor listed in `ls-files --others --exclude-standard` (`untracked_set`)
    //    is excluded by `.gitignore` / `.git/info/exclude` / global excludes.
    if (kind == .file or kind == .sym_link) {
        const is_untracked_non_ignored = try isUntrackedNonIgnoredOrAlias(
            allocator,
            io,
            root_dir,
            ctx,
            rel_path,
            disk_rel,
            want_inode,
        );
        if (!is_untracked_non_ignored) {
            return if (!ctx.clean_ignored) error.PreservedIgnoredConflict else null;
        }
    }

    return null;
}

/// Validates every parent component of `rel_path` with `O_NOFOLLOW`.
/// Returns `true` when every parent directory currently exists on disk as a real directory,
/// or `false` when an ancestor does not exist yet or is an allowed outgoing non-directory entry
/// (`file -> dir` / `symlink -> dir` transition).
fn checkParentDirSafe(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    checked_dirs: *std.StringHashMapUnmanaged(void),
    ctx: DeletableCtx,
    for_target_checkout: bool,
) !bool {
    const trimmed = try validateRelPathStrict(rel_path);
    const parent_rel = Dir.path.dirname(trimmed) orelse return true;
    if (parent_rel.len == 0 or std.mem.eql(u8, parent_rel, ".")) return true;
    if (checked_dirs.contains(parent_rel)) return true;

    var cur = root_dir;
    var cur_owned = false;
    defer if (cur_owned) cur.close(io);

    var prefix_end: usize = 0;
    var it = std.mem.splitScalar(u8, parent_rel, '/');
    while (it.next()) |comp| {
        prefix_end = if (prefix_end == 0) comp.len else prefix_end + 1 + comp.len;
        const prefix_rel = parent_rel[0..prefix_end];

        const next = cur.openDir(io, comp, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => return false,
            error.SymLinkLoop, error.NotDir => {
                const st = cur.statFile(io, comp, .{ .follow_symlinks = false }) catch |st_err| switch (st_err) {
                    error.FileNotFound => return false,
                    else => return st_err,
                };
                if (st.kind == .sym_link) {
                    // Reject any symlink replacing a directory that currently tracks descendants.
                    if (ctx.current_tracked_ancestors.contains(prefix_rel) or
                        (ctx.ignore_case and ctx.current_tracked_icase_ancestors.contains(prefix_rel)))
                    {
                        return error.SymlinkEscape;
                    }
                    if (for_target_checkout) {
                        if (isNonDirScheduledForDelete(ctx, prefix_rel) or
                            isNonDirScheduledForDeleteByInode(io, root_dir, ctx, prefix_rel, st.inode))
                        {
                            return false;
                        }
                        if (try classifyPreservedCollision(allocator, io, root_dir, ctx, prefix_rel, st.inode, st.kind)) |conflict_err| {
                            return conflict_err;
                        }
                    }
                    return error.SymlinkEscape;
                }
                if (for_target_checkout) {
                    // Allow `file -> dir` transition iff the blocking non-dir entry will be deleted.
                    if (isNonDirScheduledForDelete(ctx, prefix_rel) or
                        isNonDirScheduledForDeleteByInode(io, root_dir, ctx, prefix_rel, st.inode))
                    {
                        return false;
                    }
                    if (try classifyPreservedCollision(allocator, io, root_dir, ctx, prefix_rel, st.inode, st.kind)) |conflict_err| {
                        return conflict_err;
                    }
                    return error.NotDir;
                }
                // For outgoing tracked/untracked checks, a non-symlink file that already replaced
                // an ancestor directory on disk is not a symlink escape.
                return false;
            },
            else => return err,
        };
        if (cur_owned) cur.close(io);
        cur = next;
        cur_owned = true;
    }

    const dup = try allocator.dupe(u8, parent_rel);
    {
        errdefer allocator.free(dup);
        try checked_dirs.put(allocator, dup, {});
    }
    return true;
}

fn populateTargetAncestorInodes(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    target_ancestors: *const std.StringHashMapUnmanaged(void),
    out_inodes: *std.AutoHashMapUnmanaged(InodeType, void),
) !void {
    var anc_it = target_ancestors.keyIterator();
    while (anc_it.next()) |a_ptr| {
        if (statRelAtRootNoFollow(io, root_dir, a_ptr.*)) |st| {
            if (st.kind == .directory) try out_inodes.put(allocator, st.inode, {});
        }
    }
    var it = target_map.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.isDirLike()) {
            if (statRelAtRootNoFollow(io, root_dir, kv.key_ptr.*)) |st| {
                if (st.kind == .directory) try out_inodes.put(allocator, st.inode, {});
            }
        }
    }
}

fn isTargetAncestorDir(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    target_ancestors: *const std.StringHashMapUnmanaged(void),
    target_icase_dirs: *const ICaseDirIndex,
    target_ancestor_inodes: *std.AutoHashMapUnmanaged(InodeType, void),
    target_ancestors_loaded: *bool,
    ignore_case: bool,
    dir_rel: []const u8,
    dir_inode: ?InodeType,
) !bool {
    if (target_map.get(dir_rel)) |te| {
        if (te.isDirLike()) return true;
    }
    if (target_ancestors.contains(dir_rel)) return true;
    if (ignore_case and target_icase_dirs.set.contains(dir_rel)) return true;

    if (!ignore_case and (comptime builtin.os.tag != .macos)) return false;
    if (!target_icase_dirs.has_non_ascii and !sliceHasNonAscii(dir_rel)) return false;

    const inode = dir_inode orelse blk: {
        const st = statRelAtRootNoFollow(io, root_dir, dir_rel) orelse return false;
        if (st.kind != .directory) return false;
        break :blk st.inode;
    };
    if (!target_ancestors_loaded.*) {
        try populateTargetAncestorInodes(allocator, io, root_dir, target_map, target_ancestors, target_ancestor_inodes);
        target_ancestors_loaded.* = true;
    }
    return target_ancestor_inodes.contains(inode);
}

fn classifyOutgoingTrackedNonDirLeaf(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    ctx: DeletableCtx,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    target_ancestors: *const std.StringHashMapUnmanaged(void),
    target_icase_dirs: *const ICaseDirIndex,
    target_ancestor_inodes: *std.AutoHashMapUnmanaged(InodeType, void),
    target_ancestors_loaded: *bool,
) !bool {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    defer ph.deinit(io);

    const st = ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    if (st.kind != .directory) return false;

    if (try isTargetAncestorDir(
        allocator,
        io,
        root_dir,
        target_map,
        target_ancestors,
        target_icase_dirs,
        target_ancestor_inodes,
        target_ancestors_loaded,
        ctx.ignore_case,
        rel_path,
        st.inode,
    )) {
        return false;
    }

    var leaf_dir = try openChildDirNoFollow(io, ph.dir, ph.leaf);
    defer leaf_dir.close(io);
    try verifyDirTreeAllDeletable(allocator, io, root_dir, leaf_dir, rel_path, ctx, false, 0);
    return true;
}

fn pruneOutgoingDirShellAtRoot(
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

/// Pure-Zig, zero-write verification of whether `rel_path` in `root_dir` currently matches
/// `te` (both file mode and Git `"blob <len>\x00<bytes>"` SHA-1). Used by `opts.dry_run` so
/// stat-dirty tracked files and recreated untracked files are classified accurately without
/// running `git add -A` or writing loose blobs into `<git_dir>/objects/`.
fn worktreeEntryMatchesTarget(
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    te: TargetEntry,
) bool {
    const Sha1 = std.crypto.hash.Sha1;
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch return false;
    defer ph.deinit(io);

    const st = ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false }) catch return false;
    if (std.mem.eql(u8, te.mode, "120000")) {
        if (st.kind != .sym_link) return false;
        var link_buf: [Dir.max_path_bytes]u8 = undefined;
        const link_n = ph.dir.readLink(io, ph.leaf, &link_buf) catch return false;
        var hdr_buf: [64]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hdr_buf, "blob {d}\x00", .{link_n}) catch return false;
        var hasher = Sha1.init(.{});
        hasher.update(hdr);
        hasher.update(link_buf[0..link_n]);
        var digest: [20]u8 = undefined;
        hasher.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);
        return std.mem.eql(u8, &hex, &te.sha);
    }

    const want_exec = if (std.mem.eql(u8, te.mode, "100755"))
        true
    else if (std.mem.eql(u8, te.mode, "100644"))
        false
    else
        return false;

    if (st.kind != .file) return false;
    if (comptime builtin.os.tag != .windows) {
        const is_exec = (st.permissions.toMode() & 0o100) != 0;
        if (is_exec != want_exec) return false;
    }

    const file = ph.dir.openFile(io, ph.leaf, .{
        .mode = .read_only,
        .follow_symlinks = false,
        .allow_directory = false,
    }) catch return false;
    defer file.close(io);

    const fst = file.stat(io) catch return false;
    if (fst.kind != .file) return false;

    var hdr_buf: [64]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "blob {d}\x00", .{fst.size}) catch return false;
    var hasher = Sha1.init(.{});
    hasher.update(hdr);

    var read_buf: [8192]u8 = undefined;
    var fr = file.reader(io, &read_buf);
    var chunk: [8192]u8 = undefined;
    var total_read: u64 = 0;
    while (true) {
        const n = fr.interface.readSliceShort(&chunk) catch return false;
        if (n == 0) break;
        total_read += n;
        if (total_read > fst.size) return false;
        hasher.update(chunk[0..n]);
    }
    if (total_read != fst.size) return false;

    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.mem.eql(u8, &hex, &te.sha);
}

fn verifyDirTreeAllDeletable(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    dir: Dir,
    dir_rel: []const u8,
    ctx: DeletableCtx,
    ancestor_covered_by_deletable_ignored: bool,
    depth: usize,
) !void {
    if (depth > max_dir_walk_depth) return error.UnexpectedDirectory;
    if (ctx.fs_matcher.isSeedPathOrParent(allocator, dir_rel)) return error.UnexpectedDirectory;
    if (!ctx.clean_build and ctx.fs_matcher.isEphemeralPathOrParent(allocator, dir_rel)) {
        return error.UnexpectedDirectory;
    }
    var covered_by_deletable_ignored = ancestor_covered_by_deletable_ignored or
        isPathCoveredByAnyDirOrExact(dir_rel, ctx.deletable_ignored);
    if (statRelAtRootNoFollow(io, root_dir, dir_rel)) |dir_st| {
        if (ctx.seed_inodes.contains(dir_st.inode)) {
            return error.UnexpectedDirectory;
        }
        if (!ctx.clean_build and ctx.ephemeral_inodes.contains(dir_st.inode)) {
            return error.UnexpectedDirectory;
        }
        if (!covered_by_deletable_ignored and ctx.deletable_ignored_inodes.contains(dir_st.inode)) {
            covered_by_deletable_ignored = true;
        }
    }

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (std.ascii.eqlIgnoreCase(entry.name, ".git")) return error.UnexpectedDirectory;

        const child_rel = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_rel, entry.name });
        defer allocator.free(child_rel);

        var child_inode: ?InodeType = null;
        const kind: Io.File.Kind = switch (entry.kind) {
            .unknown => blk: {
                const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                child_inode = st.inode;
                break :blk st.kind;
            },
            else => entry.kind,
        };

        if (kind == .directory) {
            var sub = try openChildDirNoFollow(io, dir, entry.name);
            defer sub.close(io);
            try verifyDirTreeAllDeletable(allocator, io, root_dir, sub, child_rel, ctx, covered_by_deletable_ignored, depth + 1);
        } else if (kind == .file or kind == .sym_link) {
            if (ctx.fs_matcher.isSeedPathOrParent(allocator, child_rel)) return error.UnexpectedDirectory;
            if (!ctx.clean_build and ctx.fs_matcher.matchesEphemeral(allocator, child_rel)) {
                return error.UnexpectedDirectory;
            }
            if (!covered_by_deletable_ignored and !isNonDirScheduledForDelete(ctx, child_rel)) {
                if (child_inode == null) {
                    const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => return err,
                    };
                    child_inode = st.inode;
                }
                if (isNonDirScheduledForDeleteByInode(io, root_dir, ctx, child_rel, child_inode)) {
                    continue;
                }
                return error.UnexpectedDirectory;
            }
        } else if (isEphemeralSpecialKind(kind)) {
            if (ctx.fs_matcher.isSeedPathOrParent(allocator, child_rel)) return error.UnexpectedDirectory;
            if (!ctx.clean_build and ctx.fs_matcher.matchesEphemeral(allocator, child_rel)) {
                return error.UnexpectedDirectory;
            }
        } else {
            return error.UnexpectedDirectory;
        }
    }
}

/// Validates a target entry (`file`, `symlink`, or `gitlink`/`tree`):
/// - If `rel_path` is currently a directory on disk where target expects a non-dir leaf
///   (`dir -> file` / `dir -> symlink` rollback), permits it iff every entry under that directory
///   is scheduled to be deleted by this rollback.
/// - If `rel_path` (or a case/NFC-NFD alias on APFS) currently exists on disk as a non-tracked
///   preserved seed, preserved gitignored entry (`!clean_ignored`), or preserved ephemeral build
///   entry (`!clean_build`), fails closed before any disk or index mutation.
fn checkTargetEntrySafe(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    rel_path: []const u8,
    target_is_dir_like: bool,
    ctx: DeletableCtx,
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

    if (st.kind == .directory) {
        if (!target_is_dir_like) {
            var leaf_dir = try openChildDirNoFollow(io, ph.dir, ph.leaf);
            defer leaf_dir.close(io);
            try verifyDirTreeAllDeletable(allocator, io, root_dir, leaf_dir, rel_path, ctx, false, 0);
        }
        return;
    }

    if (try isCurrentlyTrackedOrAlias(allocator, io, root_dir, ctx, rel_path, st.inode, false)) {
        return;
    }
    if (try classifyPreservedCollision(allocator, io, root_dir, ctx, rel_path, st.inode, st.kind)) |conflict_err| {
        return conflict_err;
    }
}

fn pruneEmptyDirTreeAt(allocator: std.mem.Allocator, io: Io, parent: Dir, name: []const u8, depth: usize) !void {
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

fn prepareTargetNonDirLeafAtRoot(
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

/// Checks out `commit_sha` into `env.work_tree` using the external index (`fork --at <ckpt>`),
/// bumping mtime of all checked-out regular files to `now()` via FD-anchored handles.
pub fn checkoutCommitToWorkTree(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    commit_sha: []const u8,
) !void {
    const sha = runner.parseShaHex(commit_sha) orelse return error.InvalidSha;

    if (Dir.path.dirname(env.index_file)) |parent| {
        if (parent.len > 0) try Dir.cwd().createDirPath(io, parent);
    }
    try Dir.cwd().createDirPath(io, env.work_tree);

    var root_dir = try openRootDirNoFollow(io, env.work_tree);
    defer root_dir.close(io);

    {
        var rt_res = try runner.runExtGit(allocator, io, env, &.{ "read-tree", &sha }, false);
        defer rt_res.deinit(allocator);
        if (rt_res.exit_code != 0) return error.GitFailed;
    }

    {
        var co_res = try runner.runExtGit(allocator, io, env, &.{ "checkout-index", "-a", "-f" }, false);
        defer co_res.deinit(allocator);
        if (co_res.exit_code != 0) return error.GitFailed;
    }

    const now_ns: i128 = @intCast(Io.Clock.real.now(io).toNanoseconds());
    var ls_res = try runner.runExtGit(allocator, io, env, &.{ "ls-files", "-z" }, true);
    defer ls_res.deinit(allocator);
    if (ls_res.exit_code != 0) return error.GitFailed;

    var it = std.mem.splitScalar(u8, ls_res.stdout, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        try setFileMtimeNsAtRoot(io, root_dir, rec, now_ns);
    }
}

const DevIno = struct {
    dev: u64,
    ino: u64,
};

const DevInoStat = struct {
    dev_ino: DevIno,
    nlink: u64,
    kind: Io.File.Kind,
};

fn expectedKindForTargetEntry(te: TargetEntry) Io.File.Kind {
    if (te.isDirLike()) return .directory;
    if (std.mem.eql(u8, te.mode, "120000")) return .sym_link;
    return .file;
}

fn statDirDevIno(io: Io, dir: Dir) ?DevIno {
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

fn fstatatLeafNoFollow(io: Io, dir: Dir, leaf: []const u8) ?DevInoStat {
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

fn statDevInoAtRootNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) ?DevInoStat {
    var ph = openParentDirNoFollow(io, root_dir, rel_path) catch return null;
    defer ph.deinit(io);
    return fstatatLeafNoFollow(io, ph.dir, ph.leaf);
}

fn dirHasAtLeastKDistinctDirentsForDevIno(io: Io, dir: Dir, want: DevIno, min_count: usize) bool {
    var count: usize = 0;
    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (fstatatLeafNoFollow(io, dir, entry.name)) |est| {
            if (est.dev_ino.dev == want.dev and est.dev_ino.ino == want.ino) {
                count += 1;
                if (count >= min_count) return true;
            }
        }
    }
    return false;
}

/// Runs `git write-tree` on `env` and verifies the resulting 40-hex tree SHA matches `expected_tree_sha`.
pub fn verifyIndexWriteTreeMatches(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    expected_tree_sha: [40]u8,
) !void {
    var wt_res = try runner.runExtGit(allocator, io, env, &.{"write-tree"}, true);
    defer wt_res.deinit(allocator);
    if (wt_res.exit_code != 0) return error.GitFailed;
    const actual_tree_sha = runner.parseShaHex(wt_res.stdout) orelse return error.RestoreTreeMismatch;
    if (!std.mem.eql(u8, &actual_tree_sha, &expected_tree_sha)) {
        return error.RestoreTreeMismatch;
    }
}

/// Verifies on disk after `checkout-index` that:
/// 1. Every entry in `restore_paths` exists (`O_NOFOLLOW`) with its expected `Io.File.Kind`.
/// 2. Every non-dir entry in `target_map` exists with expected kind, and no two distinct
///    `target_map` paths share the same `(dev, ino)` unless they are pre-existing hardlinks
///    (neither restored by `checkout-index`, non-directory, `nlink >= count`, and backed by
///    distinct physical directory entries rather than case/Unicode filesystem aliases).
fn verifyPostCheckoutWorktree(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    target_map: *const std.StringHashMapUnmanaged(TargetEntry),
    restore_paths: []const []const u8,
) !void {
    var restore_set: std.StringHashMapUnmanaged(void) = .empty;
    defer restore_set.deinit(allocator);
    try restore_set.ensureTotalCapacity(allocator, @intCast(restore_paths.len));
    for (restore_paths) |rel| {
        restore_set.putAssumeCapacity(rel, {});
        const te = target_map.get(rel) orelse return error.RestoreWorktreeMismatch;
        const st = statDevInoAtRootNoFollow(io, root_dir, rel) orelse return error.RestoreWorktreeMismatch;
        if (st.kind != expectedKindForTargetEntry(te)) return error.RestoreWorktreeMismatch;
    }

    const SeenRecord = struct {
        first_rel: []const u8,
        any_restored: bool,
        count: u64,
    };
    var seen_inodes: std.AutoHashMapUnmanaged(DevIno, SeenRecord) = .empty;
    defer seen_inodes.deinit(allocator);
    try seen_inodes.ensureTotalCapacity(allocator, @intCast(target_map.count()));

    var dup_paths: std.AutoHashMapUnmanaged(DevIno, std.ArrayList([]const u8)) = .empty;
    defer {
        var dp_cleanup = dup_paths.valueIterator();
        while (dp_cleanup.next()) |list_ptr| {
            list_ptr.deinit(allocator);
        }
        dup_paths.deinit(allocator);
    }

    var t_it = target_map.iterator();
    while (t_it.next()) |kv| {
        const rel = kv.key_ptr.*;
        const te = kv.value_ptr.*;
        const was_restored = restore_set.contains(rel);
        const st = statDevInoAtRootNoFollow(io, root_dir, rel) orelse {
            if (te.isDirLike() and !was_restored) continue;
            return error.RestoreWorktreeMismatch;
        };
        if (st.kind != expectedKindForTargetEntry(te)) return error.RestoreWorktreeMismatch;

        const gop = seen_inodes.getOrPutAssumeCapacity(st.dev_ino);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{
                .first_rel = rel,
                .any_restored = was_restored,
                .count = 1,
            };
        } else {
            gop.value_ptr.count += 1;
            if (was_restored) gop.value_ptr.any_restored = true;
            if (te.isDirLike() or st.kind == .directory) return error.RestoreWorktreeMismatch;
            if (gop.value_ptr.any_restored) return error.RestoreWorktreeMismatch;
            if (st.nlink < gop.value_ptr.count) return error.RestoreWorktreeMismatch;
            const dgop = try dup_paths.getOrPut(allocator, st.dev_ino);
            if (!dgop.found_existing) {
                dgop.value_ptr.* = .empty;
                try dgop.value_ptr.append(allocator, gop.value_ptr.first_rel);
            }
            try dgop.value_ptr.append(allocator, rel);
        }
    }

    // Rare slow path ($O(N)$ total across recorded duplicate paths only): runs only when >= 2
    // untouched non-dir target paths shared `(dev, ino)` with `nlink >= count`. Verify each
    // duplicate `(dev, ino)` is backed by genuinely distinct physical directory entries rather
    // than case/Unicode aliases of a single directory entry that happened to have an external hardlink.
    const ParentDupCount = struct {
        sample_rel: []const u8,
        count: usize,
    };
    var dp_it = dup_paths.iterator();
    while (dp_it.next()) |dup_entry| {
        const want_di = dup_entry.key_ptr.*;
        const paths = dup_entry.value_ptr.items;

        var per_parent_counts: std.AutoHashMapUnmanaged(DevIno, ParentDupCount) = .empty;
        defer per_parent_counts.deinit(allocator);

        for (paths) |rel| {
            var ph = openParentDirNoFollow(io, root_dir, rel) catch return error.RestoreWorktreeMismatch;
            defer ph.deinit(io);
            const st = fstatatLeafNoFollow(io, ph.dir, ph.leaf) orelse return error.RestoreWorktreeMismatch;
            if (st.dev_ino.dev != want_di.dev or st.dev_ino.ino != want_di.ino) {
                return error.RestoreWorktreeMismatch;
            }
            const p_di = statDirDevIno(io, ph.dir) orelse return error.RestoreWorktreeMismatch;
            const pgop = try per_parent_counts.getOrPut(allocator, p_di);
            if (pgop.found_existing) {
                pgop.value_ptr.count += 1;
            } else {
                pgop.value_ptr.* = .{ .sample_rel = rel, .count = 1 };
            }
        }

        var pp_it = per_parent_counts.valueIterator();
        while (pp_it.next()) |pinfo| {
            if (pinfo.count < 2) continue;
            var ph = openParentDirNoFollow(io, root_dir, pinfo.sample_rel) catch return error.RestoreWorktreeMismatch;
            defer ph.deinit(io);
            if (!dirHasAtLeastKDistinctDirentsForDevIno(io, ph.dir, want_di, pinfo.count)) {
                return error.RestoreWorktreeMismatch;
            }
        }
    }
}

/// Rolls `env.work_tree` back to `opts.target_commit_sha` using diff-only index/worktree updates
/// and strictly FD-anchored deletions/timestamp bumps so unchanged tracked files preserve their
/// exact CoW inode, original mtime, and warm index stat cache entry.
pub fn rollbackWorkspace(
    allocator: std.mem.Allocator,
    io: Io,
    env: runner.GitEnv,
    opts: RollbackOptions,
    seed_rel_paths: []const []const u8,
    ephemeral_rel_paths: []const []const u8,
) !RollbackReport {
    if (opts.out_mutated) |m| m.* = false;
    const target_sha = runner.parseShaHex(opts.target_commit_sha) orelse return error.InvalidSha;
    std.debug.assert(core.isFullHexSha(&target_sha));

    const effective_eph_policy: []const []const u8 = if (opts.ephemeral_policy_paths.len > 0)
        opts.ephemeral_policy_paths
    else
        ephemeral_rel_paths;

    const now_ns: i128 = @intCast(Io.Clock.real.now(io).toNanoseconds());
    const artifact_floor_ns: i128 = if (opts.artifact_max_mtime_ns) |am|
        am + 1_000_000_000
    else
        0;
    const bumped_mtime_ns: i128 = @max(now_ns, artifact_floor_ns);

    var root_dir = try openRootDirNoFollow(io, env.work_tree);
    defer root_dir.close(io);

    const ignore_case = runner.probeWorkTreeIgnoreCase(io, env.work_tree);
    const ignore_unicode_norm = ignore_case or (comptime builtin.os.tag == .macos);

    var fs_match_arena = std.heap.ArenaAllocator.init(allocator);
    defer fs_match_arena.deinit();
    const fs_matcher = try FsMatcher.init(
        fs_match_arena.allocator(),
        ignore_case,
        ignore_unicode_norm,
        seed_rel_paths,
        ephemeral_rel_paths,
        effective_eph_policy,
    );

    // 1. Resolve target commit's expected root tree SHA (`<target_sha>^{tree}`) and read entries.
    var tree_spec_buf: [47]u8 = undefined;
    const tree_spec = std.fmt.bufPrint(&tree_spec_buf, "{s}^{{tree}}", .{&target_sha}) catch unreachable;
    var tree_rev_res = try runner.runBareGit(
        allocator,
        io,
        env.git_dir,
        &.{ "rev-parse", "--verify", tree_spec },
        true,
        env.base_environ,
    );
    defer tree_rev_res.deinit(allocator);
    if (tree_rev_res.exit_code != 0) return error.GitFailed;
    const expected_tree_sha = runner.parseShaHex(tree_rev_res.stdout) orelse return error.InvalidSha;

    var target_res = try runner.runBareGit(
        allocator,
        io,
        env.git_dir,
        &.{ "ls-tree", "-r", "-z", &target_sha },
        true,
        env.base_environ,
    );
    defer target_res.deinit(allocator);
    if (target_res.exit_code != 0) return error.GitFailed;

    var target_map = try parseLsTreeZ(allocator, target_res.stdout);
    defer freeTargetMap(allocator, &target_map);

    var target_ancestors = try buildAncestorDirSet(TargetEntry, allocator, &target_map);
    defer target_ancestors.deinit(allocator);

    try checkTargetTreeRepresentable(
        allocator,
        &target_map,
        &target_ancestors,
        ignore_case,
        ignore_unicode_norm,
    );

    var target_icase_dirs = try buildTargetICaseDirIndex(allocator, &target_map, &target_ancestors, ignore_case);
    defer target_icase_dirs.deinit(allocator);

    // 2. Read currently tracked paths + modes before staging.
    var tracked_res = try runner.runExtGit(allocator, io, env, &.{ "ls-files", "-s", "-z" }, true);
    defer tracked_res.deinit(allocator);
    if (tracked_res.exit_code != 0) return error.GitFailed;

    var current_tracked_map = try parseLsFilesStageZ(allocator, tracked_res.stdout);
    defer freeTrackedModeMap(allocator, &current_tracked_map);

    var current_tracked_ancestors = try buildAncestorDirSet(bool, allocator, &current_tracked_map);
    defer current_tracked_ancestors.deinit(allocator);

    var current_tracked_icase_ancestors: ICaseStringSet = if (ignore_case)
        try buildICaseSetFromStringSet(allocator, &current_tracked_ancestors)
    else
        .empty;
    defer current_tracked_icase_ancestors.deinit(allocator);

    // 3. Read untracked non-ignored files before staging (so unignored seeds/ephemerals stay protected).
    var untracked_res = try runner.runExtGit(
        allocator,
        io,
        env,
        &.{ "ls-files", "--others", "--exclude-standard", "-z" },
        true,
    );
    defer untracked_res.deinit(allocator);
    if (untracked_res.exit_code != 0) return error.GitFailed;

    var untracked_set = try collectNullSeparatedSet(allocator, untracked_res.stdout);
    defer freeStringSet(allocator, &untracked_set);
    try runner.filterPhantomUntrackedSet(allocator, io, root_dir, &current_tracked_map, &untracked_set);

    // 4. Read ignored files/dirs (collapsed via --directory).
    var ignored_res = try runner.runExtGit(
        allocator,
        io,
        env,
        &.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z" },
        true,
    );
    defer ignored_res.deinit(allocator);
    if (ignored_res.exit_code != 0) return error.GitFailed;

    // Pre-collect ignored paths that will be deleted so Step 5 can accurately determine
    // whether blocking files/directories will be cleared before checkout-index runs.
    var deletable_ignored_pre: std.ArrayList([]const u8) = .empty;
    defer deletable_ignored_pre.deinit(allocator);
    if (opts.clean_build or opts.clean_ignored) {
        var pre_it = std.mem.splitScalar(u8, ignored_res.stdout, 0);
        while (pre_it.next()) |raw| {
            const rel = runner.normalizeRelPath(raw);
            if (rel.len == 0) continue;
            if (fs_matcher.matchesEphemeral(allocator, rel)) {
                if (opts.clean_build) try deletable_ignored_pre.append(allocator, rel);
            } else if (fs_matcher.matchesEphemeralPolicy(allocator, rel)) {
                // Ephemeral directory skipped from whole-dir deletion because target tracks files inside it.
            } else if (!fs_matcher.isSeedPathOrParent(allocator, rel)) {
                if (opts.clean_ignored) try deletable_ignored_pre.append(allocator, rel);
            }
        }
    }

    var seed_inodes: std.AutoHashMapUnmanaged(InodeType, void) = .empty;
    defer seed_inodes.deinit(allocator);
    if (seed_rel_paths.len > 0) {
        try populateLiteralCandidateInodes(allocator, io, root_dir, seed_rel_paths, &seed_inodes);
    }

    var ephemeral_inodes: std.AutoHashMapUnmanaged(InodeType, void) = .empty;
    defer ephemeral_inodes.deinit(allocator);
    if (!opts.clean_build and ephemeral_rel_paths.len > 0) {
        try populateLiteralCandidateInodes(allocator, io, root_dir, ephemeral_rel_paths, &ephemeral_inodes);
    }

    var deletable_ignored_inodes: std.AutoHashMapUnmanaged(InodeType, void) = .empty;
    defer deletable_ignored_inodes.deinit(allocator);
    if (deletable_ignored_pre.items.len > 0) {
        try populateLiteralCandidateInodes(allocator, io, root_dir, deletable_ignored_pre.items, &deletable_ignored_inodes);
    }

    var target_ancestor_inodes: std.AutoHashMapUnmanaged(InodeType, void) = .empty;
    defer target_ancestor_inodes.deinit(allocator);
    var target_ancestors_loaded = false;

    var outgoing_dir_shells: std.ArrayList([]const u8) = .empty;
    defer outgoing_dir_shells.deinit(allocator);

    // 5. Pre-validate symlink containment, preserved seed/ignored/build collisions, and unexpected
    //    file-to-dir transitions BEFORE `git add -A` or any mutation.
    {
        var checked_dirs: std.StringHashMapUnmanaged(void) = .empty;
        defer freeStringSet(allocator, &checked_dirs);
        var preserved_cache: PreservedLookupCache = .{};
        defer preserved_cache.deinit(allocator);

        const del_ctx: DeletableCtx = .{
            .allocator = allocator,
            .current_tracked = &current_tracked_map,
            .current_tracked_ancestors = &current_tracked_ancestors,
            .current_tracked_icase_ancestors = &current_tracked_icase_ancestors,
            .target_map = &target_map,
            .untracked_set = &untracked_set,
            .deletable_ignored = deletable_ignored_pre.items,
            .fs_matcher = &fs_matcher,
            .seed_rel_paths = seed_rel_paths,
            .ephemeral_policy_paths = effective_eph_policy,
            .seed_inodes = &seed_inodes,
            .ephemeral_inodes = &ephemeral_inodes,
            .deletable_ignored_inodes = &deletable_ignored_inodes,
            .clean_build = opts.clean_build,
            .clean_ignored = opts.clean_ignored,
            .ignore_case = ignore_case,
            .cache = &preserved_cache,
        };

        var t_it = target_map.iterator();
        while (t_it.next()) |kv| {
            const rel = kv.key_ptr.*;
            const parent_is_dir = try checkParentDirSafe(allocator, io, root_dir, rel, &checked_dirs, del_ctx, true);
            if (parent_is_dir) {
                try checkTargetEntrySafe(allocator, io, root_dir, rel, kv.value_ptr.isDirLike(), del_ctx);
            }
        }

        var c_it = current_tracked_map.iterator();
        while (c_it.next()) |kv| {
            const rel = kv.key_ptr.*;
            const is_dir_like = kv.value_ptr.*;
            const parent_is_dir = try checkParentDirSafe(allocator, io, root_dir, rel, &checked_dirs, del_ctx, false);
            if (parent_is_dir and !is_dir_like and !target_map.contains(rel) and !target_ancestors.contains(rel)) {
                if (try classifyOutgoingTrackedNonDirLeaf(
                    allocator,
                    io,
                    root_dir,
                    rel,
                    del_ctx,
                    &target_map,
                    &target_ancestors,
                    &target_icase_dirs,
                    &target_ancestor_inodes,
                    &target_ancestors_loaded,
                )) {
                    try outgoing_dir_shells.append(allocator, rel);
                }
            }
        }

        var u_it = untracked_set.keyIterator();
        while (u_it.next()) |key| {
            _ = try checkParentDirSafe(allocator, io, root_dir, key.*, &checked_dirs, del_ctx, false);
        }
    }

    var report: RollbackReport = .{
        .target_commit_sha = target_sha,
        .dry_run = opts.dry_run,
        .bumped_mtime_ns = bumped_mtime_ns,
    };

    var entries: std.ArrayList(RollbackFileEntry) = .empty;
    errdefer {
        for (entries.items) |entry| allocator.free(entry.rel_path);
        entries.deinit(allocator);
    }

    var restore_paths: std.ArrayList([]const u8) = .empty;
    defer restore_paths.deinit(allocator);
    var typechange_paths: std.ArrayList([]const u8) = .empty;
    defer typechange_paths.deinit(allocator);
    var to_delete_tracked: std.ArrayList([]const u8) = .empty;
    defer to_delete_tracked.deinit(allocator);
    var to_delete_untracked: std.ArrayList([]const u8) = .empty;
    defer to_delete_untracked.deinit(allocator);
    var to_delete_ephemeral: std.ArrayList([]const u8) = .empty;
    defer to_delete_ephemeral.deinit(allocator);
    var to_delete_ignored: std.ArrayList([]const u8) = .empty;
    defer to_delete_ignored.deinit(allocator);
    var remove_from_index: std.ArrayList([]const u8) = .empty;
    defer remove_from_index.deinit(allocator);
    var remove_from_index_set: std.StringHashMapUnmanaged(void) = .empty;
    defer remove_from_index_set.deinit(allocator);

    // 6-7. Compute diff against target commit with `--no-renames` (`<status>\0<path>\0`).
    //      - `opts.dry_run == true` is strictly zero-write (zero temp index file in `nodes/<id>/`,
    //        zero `git add -A`, zero loose blob writes into `<git_dir>/objects/`, `0o555`-safe).
    //      - `opts.dry_run == false` stages into `env.index_file` so unchanged tracked entries
    //        retain their warm stat cache across `diff-index` and `checkout-index`.
    var diff_res = if (opts.dry_run) blk: {
        var dr = try runner.runExtGit(
            allocator,
            io,
            env,
            &.{ "-c", "diff.autoRefreshIndex=false", "diff", "--name-status", "--no-renames", "-z", &target_sha, "--" },
            true,
        );
        errdefer dr.deinit(allocator);
        if (dr.exit_code != 0) return error.GitFailed;
        break :blk dr;
    } else blk: {
        if (opts.out_mutated) |m| m.* = true;
        var add_res = try runner.runExtGit(allocator, io, env, &.{ "add", "-A" }, false);
        defer add_res.deinit(allocator);
        if (add_res.exit_code != 0) return error.GitFailed;
        try runner.deduplicateIndexAliases(allocator, io, env);

        var di = try runner.runExtGit(
            allocator,
            io,
            env,
            &.{ "diff-index", "--cached", "--name-status", "--no-renames", "-z", &target_sha },
            true,
        );
        errdefer di.deinit(allocator);
        if (di.exit_code != 0) return error.GitFailed;
        break :blk di;
    };
    defer diff_res.deinit(allocator);

    var diff_pos: usize = 0;
    while (diff_pos < diff_res.stdout.len) {
        const status_nul = std.mem.indexOfScalarPos(u8, diff_res.stdout, diff_pos, 0) orelse break;
        const status_str = diff_res.stdout[diff_pos..status_nul];
        if (status_str.len == 0) break;

        const path_start = status_nul + 1;
        if (path_start >= diff_res.stdout.len) break;
        const path_nul = std.mem.indexOfScalarPos(u8, diff_res.stdout, path_start, 0) orelse diff_res.stdout.len;
        const raw_path = diff_res.stdout[path_start..path_nul];
        diff_pos = @min(path_nul + 1, diff_res.stdout.len);

        const norm = runner.normalizeRelPath(raw_path);
        if (norm.len == 0) continue;

        switch (status_str[0]) {
            'M', 'D', 'T' => {
                if (target_map.getPtr(norm)) |te_ptr| {
                    if (opts.dry_run) {
                        const check_disk = (status_str[0] != 'D') or untracked_set.contains(norm);
                        if (check_disk and worktreeEntryMatchesTarget(io, root_dir, norm, te_ptr.*)) {
                            continue;
                        }
                    }
                    const key = target_map.getKey(norm).?;
                    report.tracked_restored += 1;
                    try restore_paths.append(allocator, key);
                    if (status_str[0] == 'T') {
                        try typechange_paths.append(allocator, key);
                    }
                    const dup = try allocator.dupe(u8, key);
                    {
                        errdefer allocator.free(dup);
                        try entries.append(allocator, .{
                            .rel_path = dup,
                            .class = .tracked,
                            .action = .restore,
                        });
                    }
                }
            },
            'A' => {
                if (untracked_set.getKey(norm)) |ukey| {
                    // Untracked non-ignored file staged by `add -A`: remove from index after
                    // classification below (do not double-count as tracked_deleted).
                    if (!remove_from_index_set.contains(ukey)) {
                        try remove_from_index_set.put(allocator, ukey, {});
                        try remove_from_index.append(allocator, ukey);
                    }
                } else {
                    const dup = try allocator.dupe(u8, norm);
                    {
                        errdefer allocator.free(dup);
                        try entries.append(allocator, .{
                            .rel_path = dup,
                            .class = .tracked,
                            .action = .delete,
                        });
                    }
                    report.tracked_deleted += 1;
                    try to_delete_tracked.append(allocator, dup);
                    if (!remove_from_index_set.contains(dup)) {
                        try remove_from_index_set.put(allocator, dup, {});
                        try remove_from_index.append(allocator, dup);
                    }
                }
            },
            else => {},
        }
    }

    // 8. Classify untracked non-ignored files (preserve seeds / ephemeral unless clean_build).
    {
        var u_it = untracked_set.keyIterator();
        while (u_it.next()) |key| {
            const rel = key.*;
            if (target_map.contains(rel)) continue;
            if (fs_matcher.matchesEphemeral(allocator, rel)) {
                if (opts.clean_build) {
                    report.ephemeral_deleted += 1;
                    try to_delete_ephemeral.append(allocator, rel);
                } else {
                    report.ephemeral_preserved += 1;
                }
                continue;
            }
            if (fs_matcher.matchesEphemeralPolicy(allocator, rel)) {
                report.ephemeral_preserved += 1;
                continue;
            }
            const is_seed_alias = fs_matcher.isSeedPathOrParent(allocator, rel) or blk_ino: {
                if ((!ignore_case and !ignore_unicode_norm) or seed_inodes.count() == 0) break :blk_ino false;
                const st_u = statRelAtRootNoFollow(io, root_dir, rel) orelse break :blk_ino false;
                break :blk_ino seed_inodes.contains(st_u.inode);
            };
            if (is_seed_alias) {
                report.seeds_preserved += 1;
                const dup = try allocator.dupe(u8, rel);
                {
                    errdefer allocator.free(dup);
                    try entries.append(allocator, .{
                        .rel_path = dup,
                        .class = .inherited_seed,
                        .action = .preserve,
                    });
                }
                continue;
            }

            report.untracked_deleted += 1;
            try to_delete_untracked.append(allocator, rel);
            const dup = try allocator.dupe(u8, rel);
            {
                errdefer allocator.free(dup);
                try entries.append(allocator, .{
                    .rel_path = dup,
                    .class = .untracked,
                    .action = .delete,
                });
            }
        }
    }

    // 9. Classify ignored entries (ephemeral / inherited_seed / post_clone_ignored).
    {
        var seen_ignored: std.StringHashMapUnmanaged(void) = .empty;
        defer seen_ignored.deinit(allocator);

        var it = std.mem.splitScalar(u8, ignored_res.stdout, 0);
        while (it.next()) |raw| {
            const rel = runner.normalizeRelPath(raw);
            if (rel.len == 0 or seen_ignored.contains(rel)) continue;
            try seen_ignored.put(allocator, rel, {});

            if (fs_matcher.matchesEphemeral(allocator, rel)) {
                if (opts.clean_build) {
                    report.ephemeral_deleted += 1;
                    try to_delete_ephemeral.append(allocator, rel);
                } else {
                    report.ephemeral_preserved += 1;
                }
                continue;
            }
            if (fs_matcher.matchesEphemeralPolicy(allocator, rel)) {
                report.ephemeral_preserved += 1;
                continue;
            }
            const is_seed_alias = fs_matcher.isSeedPathOrParent(allocator, rel) or blk_ino: {
                if ((!ignore_case and !ignore_unicode_norm) or seed_inodes.count() == 0) break :blk_ino false;
                const st_i = statRelAtRootNoFollow(io, root_dir, rel) orelse break :blk_ino false;
                break :blk_ino seed_inodes.contains(st_i.inode);
            };
            if (is_seed_alias) {
                report.seeds_preserved += 1;
                const dup = try allocator.dupe(u8, rel);
                {
                    errdefer allocator.free(dup);
                    try entries.append(allocator, .{
                        .rel_path = dup,
                        .class = .inherited_seed,
                        .action = .preserve,
                    });
                }
                continue;
            }

            const dup = try allocator.dupe(u8, rel);
            {
                errdefer allocator.free(dup);
                try entries.append(allocator, .{
                    .rel_path = dup,
                    .class = .post_clone_ignored,
                    .action = if (opts.clean_ignored) .delete else .preserve,
                });
            }
            if (opts.clean_ignored) {
                report.post_clone_ignored_deleted += 1;
                try to_delete_ignored.append(allocator, dup);
            } else {
                report.post_clone_ignored_preserved += 1;
            }
        }
    }

    if (!opts.dry_run) {
        var outgoing_gitlink_dirs: std.ArrayList([]const u8) = .empty;
        defer outgoing_gitlink_dirs.deinit(allocator);

        // Delete removed tracked entries (files/symlinks only — outgoing 160000 gitlink directories
        // stay intact when target tracks descendants under them, or best-effort prune below).
        for (to_delete_tracked.items) |rel| {
            if (current_tracked_map.get(rel) orelse false) {
                if (statRelAtRootNoFollow(io, root_dir, rel)) |st| {
                    if (st.kind == .directory) {
                        try outgoing_gitlink_dirs.append(allocator, rel);
                        continue;
                    }
                }
            }
            try deleteEntryAtRoot(allocator, io, root_dir, rel, false);
        }
        // Delete untracked non-ignored entries (files/symlinks only).
        for (to_delete_untracked.items) |rel| {
            try deleteEntryAtRoot(allocator, io, root_dir, rel, false);
        }
        // Delete ephemeral entries (may be directories like `build/` or `target/`).
        if (opts.clean_build) {
            for (to_delete_ephemeral.items) |rel| {
                try deleteEntryAtRoot(allocator, io, root_dir, rel, true);
            }
        }
        // Delete post-clone local-ignored entries (may be directories; seeds/ephemeral already filtered out).
        if (opts.clean_ignored) {
            for (to_delete_ignored.items) |rel| {
                try deleteEntryAtRoot(allocator, io, root_dir, rel, true);
            }
        }
        // Unlink existing non-dir leaves for typechanges (file <-> symlink); dir -> file/symlink shells
        // (e.g. outgoing 160000 gitlink dir -> file) are pruned below by `prepareTargetNonDirLeafAtRoot`.
        for (typechange_paths.items) |rel| {
            if (statRelAtRootNoFollow(io, root_dir, rel)) |st| {
                if (st.kind == .directory) continue;
            }
            try deleteEntryAtRoot(allocator, io, root_dir, rel, false);
        }

        // Prune leaf outgoing directory shells before upward parent pruning so `non_prunable_dirs`
        // sees the post-leaf-deletion directory state.
        for (outgoing_dir_shells.items) |rel| {
            try pruneOutgoingDirShellAtRoot(allocator, io, root_dir, rel);
        }
        for (outgoing_gitlink_dirs.items) |rel| {
            if (!target_map.contains(rel)) {
                if (openParentDirNoFollow(io, root_dir, rel)) |ph_val| {
                    var ph = ph_val;
                    defer ph.deinit(io);
                    if (ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false })) |st| {
                        if (st.kind == .directory) {
                            const is_target_anc = try isTargetAncestorDir(
                                allocator,
                                io,
                                root_dir,
                                &target_map,
                                &target_ancestors,
                                &target_icase_dirs,
                                &target_ancestor_inodes,
                                &target_ancestors_loaded,
                                ignore_case,
                                rel,
                                st.inode,
                            );
                            if (!is_target_anc and
                                !fs_matcher.isSeedPathOrParent(allocator, rel) and
                                (opts.clean_build or !fs_matcher.isEphemeralPathOrParent(allocator, rel)) and
                                !seed_inodes.contains(st.inode) and
                                (opts.clean_build or !ephemeral_inodes.contains(st.inode)) and
                                isDirTreeOnlyEmptyOrSpecial(
                                    allocator,
                                    io,
                                    ph.dir,
                                    ph.leaf,
                                    rel,
                                    &fs_matcher,
                                    opts.clean_build,
                                    0,
                                ))
                            {
                                if (ph.owned) ensureDirOwnerWritable(io, ph.dir);
                                pruneEmptyDirTreeAt(allocator, io, ph.dir, ph.leaf, 0) catch |err| switch (err) {
                                    error.OutOfMemory => return error.OutOfMemory,
                                    else => {},
                                };
                            }
                        }
                    } else |_| {}
                } else |_| {}
            }
        }

        var non_prunable_dirs: std.StringHashMapUnmanaged(void) = .empty;
        defer non_prunable_dirs.deinit(allocator);

        const prune_ctx: PruneParentCtx = .{
            .allocator = allocator,
            .target_map = &target_map,
            .target_ancestors = &target_ancestors,
            .target_icase_dirs = &target_icase_dirs,
            .target_ancestor_inodes = &target_ancestor_inodes,
            .target_ancestors_loaded = &target_ancestors_loaded,
            .non_prunable_dirs = &non_prunable_dirs,
            .fs_matcher = &fs_matcher,
            .seed_inodes = &seed_inodes,
            .ephemeral_inodes = &ephemeral_inodes,
            .clean_build = opts.clean_build,
            .ignore_case = ignore_case,
        };

        // Prune empty parent directories BEFORE checkout so dir->file transitions succeed cleanly.
        for (to_delete_tracked.items) |rel| {
            pruneEmptyParentsAtRoot(io, root_dir, rel, &prune_ctx);
        }
        for (to_delete_untracked.items) |rel| {
            pruneEmptyParentsAtRoot(io, root_dir, rel, &prune_ctx);
        }
        if (opts.clean_build) {
            for (to_delete_ephemeral.items) |rel| {
                pruneEmptyParentsAtRoot(io, root_dir, rel, &prune_ctx);
            }
        }
        if (opts.clean_ignored) {
            for (to_delete_ignored.items) |rel| {
                pruneEmptyParentsAtRoot(io, root_dir, rel, &prune_ctx);
            }
        }
        for (outgoing_dir_shells.items) |rel| {
            pruneEmptyParentsAtRoot(io, root_dir, rel, &prune_ctx);
        }

        // Remove any remaining empty directory shells (or conflicting symlink/file leaves) at
        // target non-dir paths; fails closed with `error.UnexpectedDirectory` if non-empty.
        // For target dir-like paths (160000 gitlinks), unlink any remaining verified non-dir leaf.
        for (restore_paths.items) |rel| {
            const te = target_map.get(rel) orelse continue;
            if (te.isDirLike()) {
                if (statRelAtRootNoFollow(io, root_dir, rel)) |st| {
                    if (st.kind != .directory) {
                        try deleteEntryAtRoot(allocator, io, root_dir, rel, false);
                    }
                }
                continue;
            }
            try prepareTargetNonDirLeafAtRoot(allocator, io, root_dir, rel, std.mem.eql(u8, te.mode, "120000"));
        }

        // Remove outgoing entries from the real index strictly BEFORE adding/updating restored
        // entries so `dir <-> file` / `symlink <-> dir` transitions never hit D/F index conflicts.
        if (remove_from_index.items.len > 0) {
            var rm_buf: std.ArrayList(u8) = .empty;
            defer rm_buf.deinit(allocator);
            for (remove_from_index.items) |rel| {
                try rm_buf.appendSlice(allocator, rel);
                try rm_buf.append(allocator, 0);
            }
            var rm_res = try runner.runExtGitWithStdin(
                allocator,
                io,
                env,
                &.{ "update-index", "-z", "--force-remove", "--stdin" },
                rm_buf.items,
                false,
            );
            defer rm_res.deinit(allocator);
            if (rm_res.exit_code != 0) return error.GitFailed;
        }

        // Update ONLY changed/added entries in the real index.
        if (restore_paths.items.len > 0) {
            var info_buf: std.ArrayList(u8) = .empty;
            defer info_buf.deinit(allocator);
            for (restore_paths.items) |rel| {
                const te = target_map.get(rel) orelse continue;
                try info_buf.print(allocator, "{s} {s} {s}\t{s}", .{ te.mode, te.obj_type, &te.sha, rel });
                try info_buf.append(allocator, 0);
            }
            var ui_res = try runner.runExtGitWithStdin(
                allocator,
                io,
                env,
                &.{ "update-index", "-z", "--index-info" },
                info_buf.items,
                false,
            );
            defer ui_res.deinit(allocator);
            if (ui_res.exit_code != 0) return error.GitFailed;
        }

        // Verify the real index's tree SHA matches `<target_sha>^{tree}` immediately after
        // `--force-remove` + `--index-info` (before `checkout-index` writes to the worktree).
        if (restore_paths.items.len == 0 and remove_from_index.items.len == 0) {
            core.rv.hit(.restore_zero_diff_write_tree);
        }
        try verifyIndexWriteTreeMatches(allocator, io, env, expected_tree_sha);

        // Ensure any existing read-only ancestor directories of restored paths are owner-writable
        // before `git checkout-index` writes/unlinks leaves inside them.
        for (restore_paths.items) |rel| {
            var ph = openParentDirNoFollow(io, root_dir, rel) catch continue;
            if (ph.owned) ensureDirOwnerWritable(io, ph.dir);
            ph.deinit(io);
        }

        // Check out ONLY the changed/added tracked paths (unchanged files stay CoW/untouched).
        if (restore_paths.items.len > 0) {
            var co_buf: std.ArrayList(u8) = .empty;
            defer co_buf.deinit(allocator);
            for (restore_paths.items) |rel| {
                try co_buf.appendSlice(allocator, rel);
                try co_buf.append(allocator, 0);
            }
            var co_res = try runner.runExtGitWithStdin(
                allocator,
                io,
                env,
                &.{ "checkout-index", "-f", "-z", "--stdin" },
                co_buf.items,
                false,
            );
            defer co_res.deinit(allocator);
            if (co_res.exit_code != 0) return error.GitFailed;
        }

        // Bump mtime ONLY on restored/modified tracked regular files via FD-anchored handles.
        for (restore_paths.items) |rel| {
            const te = target_map.get(rel) orelse continue;
            if (te.isDirLike()) continue;
            try setFileMtimeNsAtRoot(io, root_dir, rel, bumped_mtime_ns);
        }

        // Verify on-disk `restore_paths` existence/kind and `(dev, ino)` uniqueness across `target_map`.
        try verifyPostCheckoutWorktree(allocator, io, root_dir, &target_map, restore_paths.items);

        // Refresh index stat cache for restored non-dir entries and rebuild valid `TREE`
        // cache-tree so subsequent `diff`/`checkpoint` hit the fast path even on zero-diff
        // rollbacks (line 671's `git add -A` may have invalidated `TREE` on touched mtimes).
        if (restore_paths.items.len > 0) {
            var refresh_buf: std.ArrayList(u8) = .empty;
            defer refresh_buf.deinit(allocator);
            for (restore_paths.items) |rel| {
                const te = target_map.get(rel) orelse continue;
                if (te.isDirLike()) continue;
                try refresh_buf.appendSlice(allocator, rel);
                try refresh_buf.append(allocator, 0);
            }
            if (refresh_buf.items.len > 0) {
                var rf_res = runner.runExtGitWithStdin(
                    allocator,
                    io,
                    env,
                    &.{ "update-index", "-z", "--stdin" },
                    refresh_buf.items,
                    false,
                ) catch null;
                if (rf_res) |*r| r.deinit(allocator);
            }
            try verifyIndexWriteTreeMatches(allocator, io, env, expected_tree_sha);
        }
    }

    report.files = try entries.toOwnedSlice(allocator);
    return report;
}

fn createPosixHardLinkForTest(old_abs_z: [:0]const u8, new_abs_z: [:0]const u8) !void {
    if (comptime builtin.os.tag == .linux) {
        const rc = std.os.linux.linkat(
            std.os.linux.AT.FDCWD,
            old_abs_z.ptr,
            std.os.linux.AT.FDCWD,
            new_abs_z.ptr,
            0,
        );
        if (std.os.linux.errno(rc) != .SUCCESS) return error.LinkFailed;
        return;
    }
    if (comptime builtin.os.tag != .windows) {
        if (std.c.link(old_abs_z.ptr, new_abs_z.ptr) != 0) return error.LinkFailed;
        return;
    }
    return error.SkipZigTest;
}

test "verifyPostCheckoutWorktree and rollbackWorkspace preserve multi-hardlink files (nlink >= 3 across same & different dirs) and reject case-aliased single dirents" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(root_path);

    const git_dir = try Dir.path.join(gpa, &.{ root_path, "repo.git" });
    defer gpa.free(git_dir);
    const ws_path = try Dir.path.join(gpa, &.{ root_path, "work" });
    defer gpa.free(ws_path);
    const index_path = try Dir.path.join(gpa, &.{ root_path, "meta", "index" });
    defer gpa.free(index_path);

    try Dir.cwd().createDirPath(io, git_dir);
    try Dir.cwd().createDirPath(io, ws_path);
    const meta_dir = try Dir.path.join(gpa, &.{ root_path, "meta" });
    defer gpa.free(meta_dir);
    try Dir.cwd().createDirPath(io, meta_dir);

    {
        var r = try runner.runBareGit(gpa, io, git_dir, &.{ "init", "--bare" }, false, null);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    const env: runner.GitEnv = .{
        .git_dir = git_dir,
        .work_tree = ws_path,
        .index_file = index_path,
    };

    const same_dir = try Dir.path.join(gpa, &.{ ws_path, "same" });
    defer gpa.free(same_dir);
    const other_a_dir = try Dir.path.join(gpa, &.{ ws_path, "other_a" });
    defer gpa.free(other_a_dir);
    const other_b_dir = try Dir.path.join(gpa, &.{ ws_path, "nested", "other_b" });
    defer gpa.free(other_b_dir);
    const src_dir = try Dir.path.join(gpa, &.{ ws_path, "src" });
    defer gpa.free(src_dir);
    try Dir.cwd().createDirPath(io, same_dir);
    try Dir.cwd().createDirPath(io, other_a_dir);
    try Dir.cwd().createDirPath(io, other_b_dir);
    try Dir.cwd().createDirPath(io, src_dir);

    const h1_z = try std.fmt.allocPrintSentinel(gpa, "{s}/same/h1.txt", .{ws_path}, 0);
    defer gpa.free(h1_z);
    const h2_z = try std.fmt.allocPrintSentinel(gpa, "{s}/same/h2.txt", .{ws_path}, 0);
    defer gpa.free(h2_z);
    const h3_z = try std.fmt.allocPrintSentinel(gpa, "{s}/same/h3.txt", .{ws_path}, 0);
    defer gpa.free(h3_z);
    const h4_z = try std.fmt.allocPrintSentinel(gpa, "{s}/other_a/h4.txt", .{ws_path}, 0);
    defer gpa.free(h4_z);
    const h5_z = try std.fmt.allocPrintSentinel(gpa, "{s}/nested/other_b/h5.txt", .{ws_path}, 0);
    defer gpa.free(h5_z);
    const mod_abs = try Dir.path.join(gpa, &.{ ws_path, "src", "mod.txt" });
    defer gpa.free(mod_abs);

    try Dir.cwd().writeFile(io, .{ .sub_path = h1_z, .data = "five-way-hardlink\n" });
    try createPosixHardLinkForTest(h1_z, h2_z);
    try createPosixHardLinkForTest(h1_z, h3_z);
    try createPosixHardLinkForTest(h1_z, h4_z);
    try createPosixHardLinkForTest(h1_z, h5_z);
    try Dir.cwd().writeFile(io, .{ .sub_path = mod_abs, .data = "clean-v1\n" });

    {
        var add_r = try runner.runExtGit(gpa, io, env, &.{ "add", "-A" }, false);
        defer add_r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), add_r.exit_code);
    }
    const snap_sha: [40]u8 = blk: {
        var wt = try runner.runExtGit(gpa, io, env, &.{"write-tree"}, false);
        defer wt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), wt.exit_code);
        const tree_sha = runner.parseShaHex(wt.stdout).?;
        var ct = try runner.runBareGit(gpa, io, git_dir, &.{ "commit-tree", &tree_sha, "-m", "multi-hardlink snap" }, false, null);
        defer ct.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ct.exit_code);
        break :blk runner.parseShaHex(ct.stdout).?;
    };

    var root_dir = try openRootDirNoFollow(io, ws_path);
    defer root_dir.close(io);
    const orig_di = statDevInoAtRootNoFollow(io, root_dir, "same/h1.txt").?;
    try std.testing.expectEqual(@as(u64, 5), orig_di.nlink);

    // Dirty `src/mod.txt` + add untracked file, then rollback: all 5 hardlinks across 3 dirs must stay preserved with `nlink == 5`.
    try Dir.cwd().writeFile(io, .{ .sub_path = mod_abs, .data = "dirty-v2\n" });
    const untracked_abs = try Dir.path.join(gpa, &.{ ws_path, "scratch.tmp" });
    defer gpa.free(untracked_abs);
    try Dir.cwd().writeFile(io, .{ .sub_path = untracked_abs, .data = "temp\n" });

    var rep = try rollbackWorkspace(
        gpa,
        io,
        env,
        .{ .target_commit_sha = &snap_sha },
        &.{},
        seeds.default_ephemeral_patterns,
    );
    defer rep.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), rep.tracked_restored);
    try std.testing.expectEqual(@as(u64, 1), rep.untracked_deleted);

    for ([_][]const u8{
        "same/h1.txt",
        "same/h2.txt",
        "same/h3.txt",
        "other_a/h4.txt",
        "nested/other_b/h5.txt",
    }) |hl_rel| {
        const st = statDevInoAtRootNoFollow(io, root_dir, hl_rel).?;
        try std.testing.expectEqual(orig_di.dev_ino.dev, st.dev_ino.dev);
        try std.testing.expectEqual(orig_di.dev_ino.ino, st.dev_ino.ino);
        try std.testing.expectEqual(@as(u64, 5), st.nlink);
    }

    // If a case-insensitive filesystem aliases `other_a/h4.txt` and `other_a/H4.TXT` to the single dirent `h4.txt`
    // (even though `nlink == 5 >= 2` thanks to the links in `same/`), `verifyPostCheckoutWorktree` MUST reject it!
    if (runner.probeWorkTreeIgnoreCase(io, ws_path)) {
        var alias_map: std.StringHashMapUnmanaged(TargetEntry) = .empty;
        defer alias_map.deinit(gpa);
        const dummy_te: TargetEntry = .{
            .mode = "100644",
            .obj_type = "blob",
            .sha = "0123456789abcdef0123456789abcdef01234567".*,
        };
        try alias_map.put(gpa, "other_a/h4.txt", dummy_te);
        try alias_map.put(gpa, "other_a/H4.TXT", dummy_te);
        try std.testing.expectError(
            error.RestoreWorktreeMismatch,
            verifyPostCheckoutWorktree(gpa, io, root_dir, &alias_map, &.{}),
        );
    }
}

test "rollbackWorkspace pre-cached seed_inodes preserves multiple untracked and gitignored seed inode aliases in O(1)" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(root_path);

    const git_dir = try Dir.path.join(gpa, &.{ root_path, "repo.git" });
    defer gpa.free(git_dir);
    const ws_path = try Dir.path.join(gpa, &.{ root_path, "work" });
    defer gpa.free(ws_path);
    const index_path = try Dir.path.join(gpa, &.{ root_path, "meta", "index" });
    defer gpa.free(index_path);

    try Dir.cwd().createDirPath(io, git_dir);
    try Dir.cwd().createDirPath(io, ws_path);
    const meta_dir = try Dir.path.join(gpa, &.{ root_path, "meta" });
    defer gpa.free(meta_dir);
    try Dir.cwd().createDirPath(io, meta_dir);

    {
        var r = try runner.runBareGit(gpa, io, git_dir, &.{ "init", "--bare" }, false, null);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }

    const env: runner.GitEnv = .{
        .git_dir = git_dir,
        .work_tree = ws_path,
        .index_file = index_path,
    };

    const gi_abs = try Dir.path.join(gpa, &.{ ws_path, ".gitignore" });
    defer gpa.free(gi_abs);
    const keep_abs = try Dir.path.join(gpa, &.{ ws_path, "keep.txt" });
    defer gpa.free(keep_abs);
    try Dir.cwd().writeFile(io, .{ .sub_path = gi_abs, .data = "*.secret\n.env\n" });
    try Dir.cwd().writeFile(io, .{ .sub_path = keep_abs, .data = "v1\n" });

    {
        var add_r = try runner.runExtGit(gpa, io, env, &.{ "add", "-A" }, false);
        defer add_r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), add_r.exit_code);
    }
    const base_sha: [40]u8 = blk: {
        var wt = try runner.runExtGit(gpa, io, env, &.{"write-tree"}, false);
        defer wt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), wt.exit_code);
        const tree_sha = runner.parseShaHex(wt.stdout).?;
        var ct = try runner.runBareGit(gpa, io, git_dir, &.{ "commit-tree", &tree_sha, "-m", "base" }, false, null);
        defer ct.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ct.exit_code);
        break :blk runner.parseShaHex(ct.stdout).?;
    };

    const cfg_dir = try Dir.path.join(gpa, &.{ ws_path, "cfg" });
    defer gpa.free(cfg_dir);
    try Dir.cwd().createDirPath(io, cfg_dir);

    const seed_env_z = try std.fmt.allocPrintSentinel(gpa, "{s}/.env", .{ws_path}, 0);
    defer gpa.free(seed_env_z);
    const seed_tok_z = try std.fmt.allocPrintSentinel(gpa, "{s}/cfg/api.secret", .{ws_path}, 0);
    defer gpa.free(seed_tok_z);
    const seed_pub_z = try std.fmt.allocPrintSentinel(gpa, "{s}/cfg/local_seed.cfg", .{ws_path}, 0);
    defer gpa.free(seed_pub_z);
    try Dir.cwd().writeFile(io, .{ .sub_path = seed_env_z, .data = "ENV=1\n" });
    try Dir.cwd().writeFile(io, .{ .sub_path = seed_tok_z, .data = "TOK=2\n" });
    try Dir.cwd().writeFile(io, .{ .sub_path = seed_pub_z, .data = "PUB=3\n" });

    // Create distinct-named hardlink aliases to the seed inodes across BOTH untracked (Step 8) and gitignored (Step 9) classes,
    // plus non-seed untracked and non-seed gitignored files that MUST be deleted under `clean_ignored = true`.
    const untracked_alias_1_z = try std.fmt.allocPrintSentinel(gpa, "{s}/alias_one.untracked", .{ws_path}, 0);
    defer gpa.free(untracked_alias_1_z);
    const untracked_alias_2_z = try std.fmt.allocPrintSentinel(gpa, "{s}/cfg/alias_two.untracked", .{ws_path}, 0);
    defer gpa.free(untracked_alias_2_z);
    const ignored_alias_1_z = try std.fmt.allocPrintSentinel(gpa, "{s}/alias_three.secret", .{ws_path}, 0);
    defer gpa.free(ignored_alias_1_z);
    const ignored_alias_2_z = try std.fmt.allocPrintSentinel(gpa, "{s}/cfg/alias_four.secret", .{ws_path}, 0);
    defer gpa.free(ignored_alias_2_z);
    try createPosixHardLinkForTest(seed_env_z, untracked_alias_1_z);
    try createPosixHardLinkForTest(seed_pub_z, untracked_alias_2_z);
    try createPosixHardLinkForTest(seed_env_z, ignored_alias_1_z);
    try createPosixHardLinkForTest(seed_tok_z, ignored_alias_2_z);

    const del_u1 = try Dir.path.join(gpa, &.{ ws_path, "junk_u1.tmp" });
    defer gpa.free(del_u1);
    const del_u2 = try Dir.path.join(gpa, &.{ ws_path, "junk_u2.tmp" });
    defer gpa.free(del_u2);
    const del_i1 = try Dir.path.join(gpa, &.{ ws_path, "junk_i1.secret" });
    defer gpa.free(del_i1);
    const del_i2 = try Dir.path.join(gpa, &.{ ws_path, "junk_i2.secret" });
    defer gpa.free(del_i2);
    try Dir.cwd().writeFile(io, .{ .sub_path = del_u1, .data = "del\n" });
    try Dir.cwd().writeFile(io, .{ .sub_path = del_u2, .data = "del\n" });
    try Dir.cwd().writeFile(io, .{ .sub_path = del_i1, .data = "del\n" });
    try Dir.cwd().writeFile(io, .{ .sub_path = del_i2, .data = "del\n" });

    const ignore_case = runner.probeWorkTreeIgnoreCase(io, ws_path);
    const ignore_unicode_norm = ignore_case or (comptime builtin.os.tag == .macos);
    const seed_list: []const []const u8 = if (ignore_case)
        &.{ ".ENV", "CFG/API.SECRET", "CFG/LOCAL_SEED.CFG" }
    else
        &.{ ".env", "cfg/api.secret", "cfg/local_seed.cfg" };

    var rep = try rollbackWorkspace(
        gpa,
        io,
        env,
        .{ .target_commit_sha = &base_sha, .clean_ignored = true },
        seed_list,
        seeds.default_ephemeral_patterns,
    );
    defer rep.deinit(gpa);

    try std.testing.expect(runner.pathExistsNoFollow(io, seed_env_z));
    try std.testing.expect(runner.pathExistsNoFollow(io, seed_tok_z));
    try std.testing.expect(runner.pathExistsNoFollow(io, seed_pub_z));
    try std.testing.expect(!runner.pathExistsNoFollow(io, del_u1));
    try std.testing.expect(!runner.pathExistsNoFollow(io, del_u2));
    try std.testing.expect(!runner.pathExistsNoFollow(io, del_i1));
    try std.testing.expect(!runner.pathExistsNoFollow(io, del_i2));

    if (ignore_case or ignore_unicode_norm) {
        try std.testing.expectEqual(@as(u64, 7), rep.seeds_preserved);
        try std.testing.expectEqual(@as(u64, 2), rep.untracked_deleted);
        try std.testing.expectEqual(@as(u64, 2), rep.post_clone_ignored_deleted);
        try std.testing.expect(runner.pathExistsNoFollow(io, untracked_alias_1_z));
        try std.testing.expect(runner.pathExistsNoFollow(io, untracked_alias_2_z));
        try std.testing.expect(runner.pathExistsNoFollow(io, ignored_alias_1_z));
        try std.testing.expect(runner.pathExistsNoFollow(io, ignored_alias_2_z));
    } else {
        try std.testing.expectEqual(@as(u64, 3), rep.seeds_preserved);
    }
}
