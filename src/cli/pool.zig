//! `metafs pool init`: Linux btrfs/xfs loopback CoW pool planner and initializer.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const args_mod = @import("args.zig");
const commands = @import("commands.zig");
const json_mod = @import("json.zig");

const Io = std.Io;
const Dir = Io.Dir;

pub const PoolInitData = struct {
    pool_dir: []const u8,
    image_path: []const u8,
    fs_type: []const u8,
    size_str: []const u8,
    size_bytes: u64,
    parent_fs_type: []const u8,
    parent_cow_capability: []const u8,
    dry_run: bool,
    mounted: bool,
    commands: []const []const u8,
    next_steps: []const []const u8,
};

pub fn cmdPoolInit(env: commands.ExecEnv, args: args_mod.PoolInitArgs) core.ExitCode {
    const t_cmd = "pool";
    if (builtin.os.tag != .linux) {
        return json_mod.emitError(
            env.stdout,
            env.stderr,
            env.json,
            .usage_or_config,
            t_cmd,
            "POOL_LINUX_ONLY",
            "metafs pool init is only supported on Linux (btrfs/xfs loopback image)",
            false,
            "on macOS, MetaFS uses native APFS clonefile directly without a loopback pool",
        );
    }

    return cmdPoolInitLinux(env, args);
}

fn cmdPoolInitLinux(env: commands.ExecEnv, args: args_mod.PoolInitArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "pool";

    const pool_dir = resolvePoolDir(a, env.environ_map, env.cwd, args.path) catch |err| switch (err) {
        error.InvalidPath => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "invalid pool directory path", false, "pass an absolute or relative non-root path without '.' or '..' components via --path <dir>"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "PATH_FAILED", "failed to resolve pool directory path", false, ""),
    };
    defer a.free(pool_dir);

    verifyNoSymlinkPrefix(pool_dir) catch |err| switch (err) {
        error.SymlinkInPath, error.InvalidPath => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "pool directory path contains a symlink or invalid component", false, "pass a real non-symlink path via --path <dir>"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "PATH_FAILED", "failed to verify pool directory path", false, ""),
    };

    const img_path = std.fmt.allocPrint(a, "{s}.img", .{pool_dir}) catch return .general_error;
    defer a.free(img_path);

    const parent_info = probeNearestExistingFs(env.io, pool_dir);
    const fs_name = args.fs.asString();
    const mkfs_bin = std.fmt.allocPrint(a, "mkfs.{s}", .{fs_name}) catch return .general_error;
    defer a.free(mkfs_bin);

    const cmd_truncate = std.fmt.allocPrint(a, "truncate -s {s} {s}", .{ args.size_str, img_path }) catch return .general_error;
    defer a.free(cmd_truncate);
    const cmd_mkfs = std.fmt.allocPrint(a, "{s} -f {s}", .{ mkfs_bin, img_path }) catch return .general_error;
    defer a.free(cmd_mkfs);
    const cmd_mount = std.fmt.allocPrint(a, "mount -o loop {s} {s}", .{ img_path, pool_dir }) catch return .general_error;
    defer a.free(cmd_mount);
    const sudo_mount = std.fmt.allocPrint(a, "sudo mount -o loop {s} {s}", .{ img_path, pool_dir }) catch return .general_error;
    defer a.free(sudo_mount);
    const next_init = std.fmt.allocPrint(a, "metafs init --ws-root {s}", .{pool_dir}) catch return .general_error;
    defer a.free(next_init);

    const cmds = [_][]const u8{ cmd_truncate, cmd_mkfs, cmd_mount };
    const next_steps = [_][]const u8{ sudo_mount, next_init };

    if (env.dry_run) {
        const data: PoolInitData = .{
            .pool_dir = pool_dir,
            .image_path = img_path,
            .fs_type = fs_name,
            .size_str = args.size_str,
            .size_bytes = args.size_bytes,
            .parent_fs_type = parent_info.fs_type,
            .parent_cow_capability = parent_info.cow_capability.dbName(),
            .dry_run = true,
            .mounted = false,
            .commands = &cmds,
            .next_steps = &next_steps,
        };
        if (env.json) {
            json_mod.writeOk(env.stdout, t_cmd, data, &.{}) catch return .general_error;
        } else {
            env.stdout.print("dry-run pool init: fs={s} size={s} img={s} mount={s} (parent_fs={s}, cow={s})\n", .{
                fs_name, args.size_str, img_path, pool_dir, parent_info.fs_type, parent_info.cow_capability.dbName(),
            }) catch return .general_error;
            for (cmds) |c| {
                env.stdout.print("  plan: {s}\n", .{c}) catch return .general_error;
            }
        }
        return .ok;
    }

    if (!hasExecutableInPath(a, env.io, env.environ_map, mkfs_bin)) {
        const pkg_hint = switch (args.fs) {
            .btrfs => "install btrfs-progs so mkfs.btrfs is available in PATH",
            .xfs => "install xfsprogs so mkfs.xfs is available in PATH",
        };
        const msg = std.fmt.allocPrint(a, "required tool '{s}' not found in PATH", .{mkfs_bin}) catch return .general_error;
        defer a.free(msg);
        return json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "MKFS_TOOL_MISSING", msg, false, pkg_hint);
    }

    const parent_dir = Dir.path.dirname(pool_dir) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "invalid pool directory path", false, "pass a non-root directory path via --path <dir>");
    };
    const base_name = Dir.path.basename(pool_dir);
    if (base_name.len == 0) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "invalid pool directory path", false, "pass a non-root directory path via --path <dir>");
    }
    const base_z = a.dupeZ(u8, base_name) catch return .general_error;
    defer a.free(base_z);
    const img_base_z = std.fmt.allocPrintSentinel(a, "{s}.img", .{base_name}, 0) catch return .general_error;
    defer a.free(img_base_z);

    const parent_fd = openOrCreateParentDirNoFollow(parent_dir) catch |err| switch (err) {
        error.SymlinkInPath, error.InvalidPath => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "pool parent path contains a symlink or invalid component", false, "pass a real non-symlink path via --path <dir>"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create parent directory for pool image", false, "check permissions or --path"),
    };
    defer closeFd(parent_fd);

    ensureEmptyMountDirAt(parent_fd, base_z) catch |err| switch (err) {
        error.DirNotEmpty => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "POOL_DIR_NOT_EMPTY", "pool mount directory already exists and is not empty", false, "choose an empty or non-existent directory via --path <dir>"),
        error.SymlinkInPath, error.InvalidPath => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "pool mount path is a symlink or not a directory", false, "pass a real non-symlink directory via --path <dir>"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create pool mount directory", false, "check permissions or --path"),
    };

    const img_info = createPoolImageAt(parent_fd, img_base_z, args.size_bytes) catch |err| switch (err) {
        error.PathAlreadyExists => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "POOL_IMAGE_EXISTS", "pool image file already exists", false, "remove the existing image or pass a different --path"),
        error.SymlinkInPath => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "pool image path is a symlink", false, "pass a different --path"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "IMAGE_CREATE_FAILED", "failed to create sparse pool image", false, "check disk permissions and free space"),
    };
    var img_created_ok = false;
    defer if (!img_created_ok) {
        if (verifyImageIdentity(parent_fd, img_base_z, img_info.dev, img_info.ino)) {
            unlinkFileAt(parent_fd, img_base_z);
        }
    };
    if (img_info.truncate_failed) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "TRUNCATE_FAILED", "failed to size sparse pool image", false, "check filesystem limits and free space");
    }

    if (!verifyImageIdentity(parent_fd, img_base_z, img_info.dev, img_info.ino)) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "POOL_IMAGE_TAMPERED", "pool image file was replaced or altered before mkfs", false, "inspect the pool directory and retry with a clean path");
    }

    const mkfs_res = std.process.run(a, env.io, .{
        .argv = &.{ mkfs_bin, "-f", img_path },
        .environ_map = env.environ_map,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "MKFS_TOOL_MISSING", "mkfs tool not found when spawning", false, "install btrfs-progs or xfsprogs"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKFS_FAILED", "failed to execute mkfs", false, ""),
    };
    defer a.free(mkfs_res.stdout);
    defer a.free(mkfs_res.stderr);
    switch (mkfs_res.term) {
        .exited => |code| if (code != 0) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKFS_FAILED", "mkfs exited with non-zero status", false, "inspect pool path permissions and size");
        },
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKFS_FAILED", "mkfs terminated abnormally", false, ""),
    }
    img_created_ok = true;

    if (!verifyImageIdentity(parent_fd, img_base_z, img_info.dev, img_info.ino)) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "POOL_IMAGE_TAMPERED", "pool image file was replaced or altered before mount", false, "inspect the pool directory and retry with a clean path");
    }
    ensureEmptyMountDirAt(parent_fd, base_z) catch |err| switch (err) {
        error.DirNotEmpty => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "POOL_DIR_NOT_EMPTY", "pool mount directory is no longer empty before mount", false, "inspect the pool mount directory before mounting"),
        error.SymlinkInPath, error.InvalidPath => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "pool mount path became a symlink or non-directory before mount", false, "pass a real non-symlink directory via --path <dir>"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to re-verify pool mount directory before mount", false, "check permissions or --path"),
    };

    const mount_res = std.process.run(a, env.io, .{
        .argv = &.{ "mount", "-o", "loop", img_path, pool_dir },
        .environ_map = env.environ_map,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch {
        return json_mod.emitError(
            env.stdout,
            env.stderr,
            env.json,
            .env_missing,
            t_cmd,
            "MOUNT_PERMISSION_REQUIRED",
            "formatted pool image created, but mounting requires elevated privileges or loop device support",
            false,
            sudo_mount,
        );
    };
    defer a.free(mount_res.stdout);
    defer a.free(mount_res.stderr);

    const mounted = switch (mount_res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!mounted) {
        return json_mod.emitError(
            env.stdout,
            env.stderr,
            env.json,
            .env_missing,
            t_cmd,
            "MOUNT_PERMISSION_REQUIRED",
            "formatted pool image created, but mount -o loop failed (likely requires CAP_SYS_ADMIN / root)",
            false,
            sudo_mount,
        );
    }

    const done_steps = [_][]const u8{next_init};
    const data: PoolInitData = .{
        .pool_dir = pool_dir,
        .image_path = img_path,
        .fs_type = fs_name,
        .size_str = args.size_str,
        .size_bytes = args.size_bytes,
        .parent_fs_type = parent_info.fs_type,
        .parent_cow_capability = parent_info.cow_capability.dbName(),
        .dry_run = false,
        .mounted = true,
        .commands = &cmds,
        .next_steps = &done_steps,
    };
    if (env.json) {
        json_mod.writeOk(env.stdout, t_cmd, data, &.{}) catch return .general_error;
    } else {
        env.stdout.print("pool initialized and mounted: fs={s} size={s} img={s} mount={s}\n", .{
            fs_name, args.size_str, img_path, pool_dir,
        }) catch return .general_error;
    }
    return .ok;
}

fn validatePoolPathComponents(raw: []const u8) !void {
    if (raw.len == 0) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidPath;
    const trimmed = std.mem.trimEnd(u8, raw, "/");
    if (trimmed.len == 0) return error.InvalidPath;
    var it = std.mem.splitScalar(u8, trimmed, '/');
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) {
            return error.InvalidPath;
        }
    }
}

fn validateAbsoluteParentPath(parent_abs: []const u8) !void {
    if (parent_abs.len == 0 or parent_abs[0] != '/') return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, parent_abs, 0) != null) return error.InvalidPath;
    var it = std.mem.splitScalar(u8, parent_abs[1..], '/');
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) {
            return error.InvalidPath;
        }
    }
}

fn resolvePoolDir(
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    cwd: []const u8,
    override_path: ?[]const u8,
) ![]u8 {
    const resolved = if (override_path) |raw| blk: {
        try validatePoolPathComponents(raw);
        const trimmed = std.mem.trimEnd(u8, raw, "/");
        if (trimmed.len == 0) return error.InvalidPath;
        break :blk if (Dir.path.isAbsolute(trimmed))
            try allocator.dupe(u8, trimmed)
        else
            try Dir.path.join(allocator, &.{ cwd, trimmed });
    } else blk: {
        const home = try store.resolveMetafsHome(allocator, environ_map);
        defer allocator.free(home);
        break :blk try Dir.path.join(allocator, &.{ home, "pool" });
    };
    errdefer allocator.free(resolved);

    try validatePoolPathComponents(resolved);
    if (!Dir.path.isAbsolute(resolved)) return error.InvalidPath;
    if (Dir.path.dirname(resolved) == null) return error.InvalidPath;
    if (Dir.path.basename(resolved).len == 0) return error.InvalidPath;
    return resolved;
}

const is_linux = builtin.os.tag == .linux;

const FileIdentity = struct {
    dev: u64,
    ino: u64,
    is_reg: bool,
};

const CreatedImage = struct {
    dev: u64,
    ino: u64,
    truncate_failed: bool,
};

fn closeFd(fd: std.posix.fd_t) void {
    if (fd < 0) return;
    if (is_linux) {
        _ = std.os.linux.close(fd);
    } else {
        _ = std.c.close(fd);
    }
}

fn copyComponentZ(buf: []u8, comp: []const u8) ![:0]const u8 {
    if (comp.len == 0 or comp.len >= buf.len) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, comp, 0) != null) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, comp, '/') != null) return error.InvalidPath;
    @memcpy(buf[0..comp.len], comp);
    buf[comp.len] = 0;
    return buf[0..comp.len :0];
}

fn openRootDirNoFollow() !std.posix.fd_t {
    if (is_linux) {
        const flags: std.os.linux.O = .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.os.linux.openat(std.os.linux.AT.FDCWD, "/", flags, 0);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.IoFailed;
        return @intCast(rc);
    } else {
        const flags: std.c.O = .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.c.openat(std.c.AT.FDCWD, "/", flags);
        if (rc < 0) return error.IoFailed;
        return rc;
    }
}

fn openDirNoFollowAt(dir_fd: std.posix.fd_t, name_z: [:0]const u8) !std.posix.fd_t {
    if (is_linux) {
        const flags: std.os.linux.O = .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.os.linux.openat(dir_fd, name_z.ptr, flags, 0);
        const err = std.os.linux.errno(rc);
        if (err == .SUCCESS) return @intCast(rc);
        return switch (err) {
            .NOENT => error.NotFound,
            .LOOP, .NOTDIR => error.SymlinkInPath,
            else => error.IoFailed,
        };
    } else {
        const flags: std.c.O = .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.c.openat(dir_fd, name_z.ptr, flags);
        if (rc >= 0) return rc;
        return switch (std.c.errno(rc)) {
            .NOENT => error.NotFound,
            .LOOP, .NOTDIR => error.SymlinkInPath,
            else => error.IoFailed,
        };
    }
}

fn mkdirAt(parent_fd: std.posix.fd_t, name_z: [:0]const u8, mode: u32) !void {
    if (is_linux) {
        const rc = std.os.linux.mkdirat(parent_fd, name_z.ptr, mode);
        const err = std.os.linux.errno(rc);
        if (err == .SUCCESS or err == .EXIST) return;
        return error.IoFailed;
    } else {
        const rc = std.c.mkdirat(parent_fd, name_z.ptr, @intCast(mode));
        if (rc == 0 or std.c.errno(rc) == .EXIST) return;
        return error.IoFailed;
    }
}

fn unlinkFileAt(parent_fd: std.posix.fd_t, name_z: [:0]const u8) void {
    if (is_linux) {
        _ = std.os.linux.unlinkat(parent_fd, name_z.ptr, 0);
    } else {
        _ = std.c.unlinkat(parent_fd, name_z.ptr, 0);
    }
}

const linux_id_statx_mask: std.os.linux.STATX = .{
    .TYPE = true,
    .MODE = true,
    .INO = true,
};

fn statFdIdentity(fd: std.posix.fd_t) !FileIdentity {
    if (is_linux) {
        var sx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, linux_id_statx_mask, &sx);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.IoFailed;
        const dev: u64 = (@as(u64, sx.dev_major) << 32) | @as(u64, sx.dev_minor);
        return .{
            .dev = dev,
            .ino = sx.ino,
            .is_reg = std.os.linux.S.ISREG(@intCast(sx.mode)),
        };
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.fstat(fd, &st) != 0) return error.IoFailed;
        return .{
            .dev = @as(u64, @bitCast(@as(i64, st.dev))),
            .ino = @intCast(st.ino),
            .is_reg = std.c.S.ISREG(@intCast(st.mode)),
        };
    }
}

fn statAtNoFollowIdentity(parent_fd: std.posix.fd_t, name_z: [:0]const u8) !FileIdentity {
    if (is_linux) {
        var sx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(parent_fd, name_z.ptr, std.os.linux.AT.SYMLINK_NOFOLLOW, linux_id_statx_mask, &sx);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.IoFailed;
        const dev: u64 = (@as(u64, sx.dev_major) << 32) | @as(u64, sx.dev_minor);
        return .{
            .dev = dev,
            .ino = sx.ino,
            .is_reg = std.os.linux.S.ISREG(@intCast(sx.mode)),
        };
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.fstatat(parent_fd, name_z.ptr, &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) return error.IoFailed;
        return .{
            .dev = @as(u64, @bitCast(@as(i64, st.dev))),
            .ino = @intCast(st.ino),
            .is_reg = std.c.S.ISREG(@intCast(st.mode)),
        };
    }
}

fn ftruncateFd(fd: std.posix.fd_t, size_bytes: u64) !void {
    const off_len = std.math.cast(std.c.off_t, size_bytes) orelse return error.TruncateFailed;
    while (true) {
        if (is_linux) {
            const rc = std.os.linux.ftruncate(fd, @intCast(off_len));
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return error.TruncateFailed;
            return;
        } else {
            const rc = std.c.ftruncate(fd, off_len);
            if (rc == 0) return;
            if (std.c.errno(rc) == .INTR) continue;
            return error.TruncateFailed;
        }
    }
}

fn verifyNoSymlinkPrefix(abs_path: []const u8) !void {
    try validatePoolPathComponents(abs_path);
    if (abs_path[0] != '/') return error.InvalidPath;

    var cur_fd = try openRootDirNoFollow();
    defer closeFd(cur_fd);

    var comp_buf: [Dir.max_path_bytes]u8 = undefined;
    var it = std.mem.splitScalar(u8, abs_path[1..], '/');
    while (it.next()) |comp| {
        if (comp.len == 0) continue;
        const comp_z = try copyComponentZ(&comp_buf, comp);
        const next_fd = openDirNoFollowAt(cur_fd, comp_z) catch |err| switch (err) {
            error.NotFound => return,
            else => return err,
        };
        closeFd(cur_fd);
        cur_fd = next_fd;
    }
}

fn openOrCreateParentDirNoFollow(parent_abs: []const u8) !std.posix.fd_t {
    try validateAbsoluteParentPath(parent_abs);

    var cur_fd = try openRootDirNoFollow();
    errdefer closeFd(cur_fd);

    var comp_buf: [Dir.max_path_bytes]u8 = undefined;
    var it = std.mem.splitScalar(u8, parent_abs[1..], '/');
    while (it.next()) |comp| {
        if (comp.len == 0) continue;
        const comp_z = try copyComponentZ(&comp_buf, comp);
        const next_fd = openDirNoFollowAt(cur_fd, comp_z) catch |err| switch (err) {
            error.NotFound => blk: {
                try mkdirAt(cur_fd, comp_z, 0o755);
                break :blk try openDirNoFollowAt(cur_fd, comp_z);
            },
            else => return err,
        };
        closeFd(cur_fd);
        cur_fd = next_fd;
    }
    return cur_fd;
}

fn isDotOrDotDot(name: []const u8) bool {
    return std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
}

fn ensureEmptyMountDirAt(parent_fd: std.posix.fd_t, base_z: [:0]const u8) !void {
    if (base_z.len == 0 or isDotOrDotDot(base_z) or std.mem.indexOfScalar(u8, base_z, '/') != null) {
        return error.InvalidPath;
    }
    try mkdirAt(parent_fd, base_z, 0o755);
    const dir_fd = try openDirNoFollowAt(parent_fd, base_z);
    defer closeFd(dir_fd);

    if (is_linux) {
        var buf: [4096]u8 align(8) = undefined;
        while (true) {
            const rc = std.os.linux.getdents64(dir_fd, &buf, buf.len);
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return error.IoFailed;
            if (rc == 0) break;

            var pos: usize = 0;
            while (pos < rc) {
                const d: *const std.os.linux.dirent64 = @ptrCast(@alignCast(&buf[pos]));
                const name_ptr: [*:0]const u8 = @ptrCast(&d.name);
                if (!isDotOrDotDot(std.mem.span(name_ptr))) return error.DirNotEmpty;
                pos += d.reclen;
            }
        }
    } else {
        const dup_fd = std.c.fcntl(dir_fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
        if (dup_fd < 0) return error.IoFailed;
        const dp = std.c.fdopendir(dup_fd) orelse {
            closeFd(dup_fd);
            return error.IoFailed;
        };
        defer _ = std.c.closedir(dp);

        while (std.c.readdir(dp)) |entry| {
            const name_len: usize = @intCast(entry.namlen);
            if (!isDotOrDotDot(entry.name[0..name_len])) return error.DirNotEmpty;
        }
    }
}

fn createPoolImageAt(parent_fd: std.posix.fd_t, img_base_z: [:0]const u8, size_bytes: u64) !CreatedImage {
    const img_fd: std.posix.fd_t = if (is_linux) blk: {
        const flags: std.os.linux.O = .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.os.linux.openat(parent_fd, img_base_z.ptr, flags, 0o600);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) {
            return switch (err) {
                .EXIST => error.PathAlreadyExists,
                .LOOP => error.SymlinkInPath,
                else => error.ImageCreateFailed,
            };
        }
        break :blk @intCast(rc);
    } else blk: {
        const flags: std.c.O = .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const rc = std.c.openat(parent_fd, img_base_z.ptr, flags, @as(std.c.mode_t, 0o600));
        if (rc < 0) {
            return switch (std.c.errno(rc)) {
                .EXIST => error.PathAlreadyExists,
                .LOOP => error.SymlinkInPath,
                else => error.ImageCreateFailed,
            };
        }
        break :blk rc;
    };
    defer closeFd(img_fd);

    const id = try statFdIdentity(img_fd);
    var truncate_failed = false;
    ftruncateFd(img_fd, size_bytes) catch {
        truncate_failed = true;
    };
    return .{
        .dev = id.dev,
        .ino = id.ino,
        .truncate_failed = truncate_failed,
    };
}

fn verifyImageIdentity(parent_fd: std.posix.fd_t, img_base_z: [:0]const u8, expected_dev: u64, expected_ino: u64) bool {
    const id = statAtNoFollowIdentity(parent_fd, img_base_z) catch return false;
    return id.is_reg and id.dev == expected_dev and id.ino == expected_ino;
}

fn probeNearestExistingFs(io: Io, path: []const u8) struct {
    fs_type: []const u8,
    cow_capability: core.CowCapability,
} {
    if (builtin.os.tag != .linux) {
        return .{ .fs_type = "other", .cow_capability = .copy_fallback };
    }
    var cur: []const u8 = path;
    while (true) {
        if (Dir.cwd().openDir(io, cur, .{ .follow_symlinks = false })) |dir_val| {
            var dir = dir_val;
            defer dir.close(io);
            const magic = cow.linux.queryFsMagic(dir.handle) catch {
                return .{ .fs_type = "other", .cow_capability = .copy_fallback };
            };
            const info = cow.linux.fsInfoFromMagic(magic);
            return .{ .fs_type = info.fs_type, .cow_capability = info.cow_capability };
        } else |_| {
            const parent = Dir.path.dirname(cur) orelse {
                return .{ .fs_type = "other", .cow_capability = .copy_fallback };
            };
            if (std.mem.eql(u8, parent, cur)) {
                return .{ .fs_type = "other", .cow_capability = .copy_fallback };
            }
            cur = parent;
        }
    }
}

fn hasExecutableInPath(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    exe_name: []const u8,
) bool {
    const path_env = environ_map.get("PATH") orelse return false;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir_path| {
        if (dir_path.len == 0) continue;
        const candidate = Dir.path.join(allocator, &.{ dir_path, exe_name }) catch continue;
        defer allocator.free(candidate);
        const st = Dir.cwd().statFile(io, candidate, .{ .follow_symlinks = true }) catch continue;
        if (st.kind == .file and (st.permissions.toMode() & 0o111) != 0) return true;
    }
    return false;
}

test "parsePoolSizeBytes validates M/G/T suffixes and minimums" {
    try std.testing.expectEqual(@as(?u64, 512 * 1024 * 1024), args_mod.parsePoolSizeBytes("512M"));
    try std.testing.expectEqual(@as(?u64, 40 * 1024 * 1024 * 1024), args_mod.parsePoolSizeBytes("40G"));
    try std.testing.expectEqual(@as(?u64, 1 * 1024 * 1024 * 1024 * 1024), args_mod.parsePoolSizeBytes("1t"));
    try std.testing.expectEqual(@as(?u64, null), args_mod.parsePoolSizeBytes("0G"));
    try std.testing.expectEqual(@as(?u64, null), args_mod.parsePoolSizeBytes("512K"));
    try std.testing.expectEqual(@as(?u64, null), args_mod.parsePoolSizeBytes("512"));
    try std.testing.expectEqual(@as(?u64, null), args_mod.parsePoolSizeBytes("9999999999T"));

    // Order-independent minimum checks.
    const bad_btrfs = args_mod.parse(&.{ "metafs", "pool", "init", "--size", "255M", "--fs", "btrfs" });
    try std.testing.expect(bad_btrfs == .err);
    const bad_xfs_1 = args_mod.parse(&.{ "metafs", "pool", "init", "--size", "299M", "--fs", "xfs" });
    try std.testing.expect(bad_xfs_1 == .err);
    const bad_xfs_2 = args_mod.parse(&.{ "metafs", "pool", "init", "--fs", "xfs", "--size", "256M" });
    try std.testing.expect(bad_xfs_2 == .err);
    const ok_xfs = args_mod.parse(&.{ "metafs", "pool", "init", "--fs", "xfs", "--size", "300M", "--dry-run", "--json" });
    try std.testing.expect(ok_xfs == .ok);
    try std.testing.expect(ok_xfs.ok.dry_run);
    try std.testing.expect(ok_xfs.ok.json);
}

test "resolvePoolDir and validatePoolPathComponents reject unsafe paths" {
    const gpa = std.testing.allocator;
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();

    const bad_cases = [_][]const u8{
        "",
        "/",
        "///",
        ".",
        "..",
        "/tmp/..",
        "/tmp/a/../b",
        "a/./b",
        "../pool",
        "/tmp/a\x00b",
    };
    for (bad_cases) |bad| {
        try std.testing.expectError(error.InvalidPath, validatePoolPathComponents(bad));
        try std.testing.expectError(error.InvalidPath, resolvePoolDir(gpa, &env_map, "/tmp/work", bad));
    }

    const abs_ok = try resolvePoolDir(gpa, &env_map, "/tmp/work", "/tmp/metafs-pool/");
    defer gpa.free(abs_ok);
    try std.testing.expectEqualStrings("/tmp/metafs-pool", abs_ok);

    const rel_ok = try resolvePoolDir(gpa, &env_map, "/tmp/work", "sub/pool");
    defer gpa.free(rel_ok);
    try std.testing.expectEqualStrings("/tmp/work/sub/pool", rel_ok);

    // Relative cwd that produces a relative resolved path must be rejected.
    try std.testing.expectError(error.InvalidPath, resolvePoolDir(gpa, &env_map, "relcwd", "pool"));
}

test "verifyNoSymlinkPrefix and openOrCreateParentDirNoFollow block symlink traversal" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    try tmp.dir.createDirPath(io, "real_parent");
    try tmp.dir.symLink(io, "real_parent", "link_parent", .{ .is_directory = true });

    const via_real = try Dir.path.join(gpa, &.{ tmp_abs, "real_parent", "nested", "pool" });
    defer gpa.free(via_real);
    try verifyNoSymlinkPrefix(via_real);

    const via_link = try Dir.path.join(gpa, &.{ tmp_abs, "link_parent", "pool" });
    defer gpa.free(via_link);
    try std.testing.expectError(error.SymlinkInPath, verifyNoSymlinkPrefix(via_link));

    const at_link = try Dir.path.join(gpa, &.{ tmp_abs, "link_parent" });
    defer gpa.free(at_link);
    try std.testing.expectError(error.SymlinkInPath, verifyNoSymlinkPrefix(at_link));

    const link_parent_nested = try Dir.path.join(gpa, &.{ tmp_abs, "link_parent", "sub" });
    defer gpa.free(link_parent_nested);
    try std.testing.expectError(error.SymlinkInPath, openOrCreateParentDirNoFollow(link_parent_nested));

    const new_parent = try Dir.path.join(gpa, &.{ tmp_abs, "created_parent", "deep" });
    defer gpa.free(new_parent);
    const parent_fd = try openOrCreateParentDirNoFollow(new_parent);
    closeFd(parent_fd);
}

test "ensureEmptyMountDirAt enforces empty non-symlink directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const parent_fd = try openOrCreateParentDirNoFollow(tmp_abs);
    defer closeFd(parent_fd);

    // Creates new directory safely.
    try ensureEmptyMountDirAt(parent_fd, "fresh_mount");
    // Accepts existing empty non-symlink directory.
    try ensureEmptyMountDirAt(parent_fd, "fresh_mount");

    // Rejects non-empty directory.
    try tmp.dir.createDirPath(io, "nonempty_mount");
    try tmp.dir.writeFile(io, .{ .sub_path = "nonempty_mount/file.txt", .data = "x" });
    try std.testing.expectError(error.DirNotEmpty, ensureEmptyMountDirAt(parent_fd, "nonempty_mount"));

    // Rejects symlink at mount path.
    try tmp.dir.symLink(io, "fresh_mount", "sym_mount", .{ .is_directory = true });
    try std.testing.expectError(error.SymlinkInPath, ensureEmptyMountDirAt(parent_fd, "sym_mount"));
}

test "verifyImageIdentity pins regular file dev and ino against replacement and symlink" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const parent_fd = try openOrCreateParentDirNoFollow(tmp_abs);
    defer closeFd(parent_fd);

    const created = try createPoolImageAt(parent_fd, "pool.img", 4096);
    try std.testing.expect(!created.truncate_failed);
    try std.testing.expect(verifyImageIdentity(parent_fd, "pool.img", created.dev, created.ino));

    // O_EXCL rejects creating over an existing image.
    try std.testing.expectError(error.PathAlreadyExists, createPoolImageAt(parent_fd, "pool.img", 4096));

    // Move original aside (keeping inode alive) and replace with a different regular file.
    try tmp.dir.rename("pool.img", tmp.dir, "pool.img.orig", io);
    try tmp.dir.writeFile(io, .{ .sub_path = "pool.img", .data = "replaced" });
    try std.testing.expect(!verifyImageIdentity(parent_fd, "pool.img", created.dev, created.ino));

    // Replace with a symlink to the original file (even matching target inode must fail).
    try tmp.dir.deleteFile(io, "pool.img");
    try tmp.dir.symLink(io, "pool.img.orig", "pool.img", .{});
    try std.testing.expect(!verifyImageIdentity(parent_fd, "pool.img", created.dev, created.ino));
}
