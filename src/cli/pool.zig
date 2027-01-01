//! `metafs sys pool init`: Linux btrfs/xfs loopback CoW pool planner and initializer.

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
const is_linux = builtin.os.tag == .linux;

pub const PoolInitData = struct {
    pool_dir: []const u8,
    image_path: []const u8,
    fs_type: []const u8,
    size_str: []const u8,
    size_bytes: u64,
    parent_fs_type: []const u8,
    parent_cow_capability: []const u8,
    mounted: bool,
    commands: []const []const u8,
    next_steps: []const []const u8,
};

fn emitPoolErr(env: commands.ExecEnv, exit_code: core.ExitCode, code: []const u8, message: []const u8, retryable: bool, hint: []const u8) core.ExitCode {
    return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, exit_code, "sys pool init", null, env.dry_run, code, message, retryable, hint, &.{});
}

pub fn cmdPoolInit(env: commands.ExecEnv, args: args_mod.PoolInitArgs) core.ExitCode {
    if (builtin.os.tag != .linux) {
        return emitPoolErr(
            env,
            .usage_or_config,
            "POOL_LINUX_ONLY",
            "metafs sys pool init is only supported on Linux (btrfs/xfs loopback image)",
            false,
            "on macOS, MetaFS uses native APFS clonefile directly without a loopback pool",
        );
    }
    return cmdPoolInitLinux(env, args);
}

fn cmdPoolInitLinux(env: commands.ExecEnv, args: args_mod.PoolInitArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "sys pool init";

    const pool_dir = resolvePoolDir(a, env.environ_map, env.cwd, args.path) catch |err| switch (err) {
        error.InvalidPath => return emitPoolErr(env, .usage_or_config, "INVALID_PATH", "invalid pool directory path", false, "pass an absolute or relative non-root path without '.' or '..' components via --path <dir>"),
        else => return emitPoolErr(env, .general_error, "PATH_FAILED", "failed to resolve pool directory path", false, ""),
    };
    defer a.free(pool_dir);

    verifyNoSymlinkPrefix(env.io, pool_dir) catch |err| switch (err) {
        error.SymlinkInPath, error.InvalidPath => return emitPoolErr(env, .usage_or_config, "INVALID_PATH", "pool directory path contains a symlink or invalid component", false, "pass a real non-symlink path via --path <dir>"),
        else => return emitPoolErr(env, .general_error, "PATH_FAILED", "failed to verify pool directory path", false, ""),
    };

    const img_path = std.fmt.allocPrint(a, "{s}.img", .{pool_dir}) catch return .general_error;
    defer a.free(img_path);

    const parent_info = probeNearestExistingFs(env.io, pool_dir);
    const fs_name = args.fs.asString();
    const mkfs_bin = std.fmt.allocPrint(a, "mkfs.{s}", .{fs_name}) catch return .general_error;
    defer a.free(mkfs_bin);

    const cmd_truncate = std.fmt.allocPrint(a, "truncate -s {s} {s}", .{ args.size_str, img_path }) catch return .general_error;
    defer a.free(cmd_truncate);
    const cmd_mkfs = formatMkfsCmd(a, args.fs, mkfs_bin, img_path) catch return .general_error;
    defer a.free(cmd_mkfs);
    const cmd_mount = std.fmt.allocPrint(a, "mount -o loop {s} {s}", .{ img_path, pool_dir }) catch return .general_error;
    defer a.free(cmd_mount);
    const sudo_mount = std.fmt.allocPrint(a, "sudo mount -o loop {s} {s}", .{ img_path, pool_dir }) catch return .general_error;
    defer a.free(sudo_mount);
    const next_init = std.fmt.allocPrint(a, "metafs sys init --ws-root {s}", .{pool_dir}) catch return .general_error;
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
            .mounted = false,
            .commands = &cmds,
            .next_steps = &next_steps,
        };
        if (env.json) return json_mod.emitSuccess(env.stdout, true, t_cmd, null, true, data, .{}, &.{});
        env.stdout.print("dry-run sys pool init: fs={s} size={s} img={s} mount={s} (parent_fs={s}, cow={s})\n", .{
            fs_name, args.size_str, img_path, pool_dir, parent_info.fs_type, parent_info.cow_capability.dbName(),
        }) catch return .general_error;
        for (cmds) |c| env.stdout.print("  plan: {s}\n", .{c}) catch return .general_error;
        return .ok;
    }

    const mkfs_exe = resolveExecutableInPathOrSbin(a, env.io, env.environ_map, mkfs_bin) orelse {
        const pkg_hint = switch (args.fs) {
            .btrfs => "install btrfs-progs so mkfs.btrfs is available in PATH or /usr/sbin:/sbin",
            .xfs => "install xfsprogs so mkfs.xfs is available in PATH or /usr/sbin:/sbin",
        };
        const msg = std.fmt.allocPrint(a, "required tool '{s}' not found in PATH or /usr/sbin:/sbin", .{mkfs_bin}) catch return .general_error;
        defer a.free(msg);
        return emitPoolErr(env, .env_missing, "MKFS_TOOL_MISSING", msg, false, pkg_hint);
    };
    defer a.free(mkfs_exe);

    const parent_path = Dir.path.dirname(pool_dir) orelse return emitPoolErr(env, .usage_or_config, "INVALID_PATH", "invalid pool directory path", false, "pass a non-root directory path via --path <dir>");
    const base_name = Dir.path.basename(pool_dir);
    if (base_name.len == 0) return emitPoolErr(env, .usage_or_config, "INVALID_PATH", "invalid pool directory path", false, "pass a non-root directory path via --path <dir>");

    const base_z = a.dupeZ(u8, base_name) catch return .general_error;
    defer a.free(base_z);
    const img_base_z = std.fmt.allocPrintSentinel(a, "{s}.img", .{base_name}, 0) catch return .general_error;
    defer a.free(img_base_z);
    const rel_img_arg = std.fmt.allocPrint(a, "./{s}.img", .{base_name}) catch return .general_error;
    defer a.free(rel_img_arg);
    const rel_dir_arg = std.fmt.allocPrint(a, "./{s}", .{base_name}) catch return .general_error;
    defer a.free(rel_dir_arg);

    var parent_dir = openOrCreateParentDirNoFollow(env.io, parent_path) catch |err| switch (err) {
        error.UntrustedParentDir => return emitPoolErr(env, .usage_or_config, "UNTRUSTED_PARENT_DIR", "pool parent directory is not owned by root/current user or is group/world-writable without sticky bit", false, "choose a private directory owned by you (mode 0700/0755) via --path <dir>"),
        error.SymlinkInPath, error.InvalidPath => return emitPoolErr(env, .usage_or_config, "INVALID_PATH", "pool parent path contains a symlink or invalid component", false, "pass a real non-symlink path via --path <dir>"),
        else => return emitPoolErr(env, .general_error, "MKDIR_FAILED", "failed to create parent directory for pool image", false, "check permissions or --path"),
    };
    defer parent_dir.close(env.io);

    if (parent_dir.statFile(env.io, img_base_z, .{ .follow_symlinks = false })) |_| {
        return emitPoolErr(env, .state_conflict, "POOL_IMAGE_EXISTS", "pool image file already exists", false, "remove the existing image or pass a different --path");
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return emitPoolErr(env, .general_error, "IMAGE_CREATE_FAILED", "failed to inspect destination pool image path", false, "check parent directory permissions"),
    }

    var mount = openOrCreateEmptyMountDirAt(env.io, parent_dir, base_z) catch |err| switch (err) {
        error.DirNotEmpty => return emitPoolErr(env, .state_conflict, "POOL_DIR_NOT_EMPTY", "pool mount directory already exists and is not empty", false, "choose an empty or non-existent directory via --path <dir>"),
        error.UntrustedParentDir => return emitPoolErr(env, .usage_or_config, "UNTRUSTED_PARENT_DIR", "pool mount directory is not owned by root or current user", false, "choose a directory owned by you via --path <dir>"),
        error.SymlinkInPath, error.InvalidPath => return emitPoolErr(env, .usage_or_config, "INVALID_PATH", "pool mount path is a symlink or not a directory", false, "pass a real non-symlink directory via --path <dir>"),
        else => return emitPoolErr(env, .general_error, "MKDIR_FAILED", "failed to create pool mount directory", false, "check permissions or --path"),
    };
    defer mount.dir.close(env.io);

    var stage = createPrivateStagingDirAt(a, env.io, parent_dir) catch {
        return emitPoolErr(env, .general_error, "MKDIR_FAILED", "failed to create private 0700 staging directory for pool image", false, "check parent directory permissions");
    };
    defer a.free(stage.name_z);
    var stage_active = true;
    defer if (stage_active) {
        stage.dir.deleteFile(env.io, "image.img") catch {};
        stage.dir.close(env.io);
        parent_dir.deleteDir(env.io, stage.name_z) catch {};
    };

    const img = createPoolImageAt(stage.dir.handle, "image.img", args.size_bytes) catch |err| switch (err) {
        error.PathAlreadyExists => return emitPoolErr(env, .state_conflict, "POOL_IMAGE_EXISTS", "pool staging image already exists", false, "retry with a clean pool directory"),
        error.SymlinkInPath => return emitPoolErr(env, .usage_or_config, "INVALID_PATH", "pool staging image path is a symlink", false, "pass a different --path"),
        else => return emitPoolErr(env, .general_error, "IMAGE_CREATE_FAILED", "failed to create sparse pool image", false, "check disk permissions and free space"),
    };
    defer closeFd(img.fd);
    if (img.truncate_failed) return emitPoolErr(env, .general_error, "TRUNCATE_FAILED", "failed to size sparse pool image", false, "check filesystem limits and free space");
    if (!verifyImageIdentity(stage.dir.handle, "image.img", img.dev, img.ino)) {
        return emitPoolErr(env, .state_conflict, "POOL_IMAGE_TAMPERED", "staged pool image identity changed before mkfs", false, "inspect the pool directory and retry with a clean path");
    }

    var mkfs_argv_buf: MkfsArgvBuf = undefined;
    const mkfs_res = std.process.run(a, env.io, .{
        .argv = mkfsArgv(args.fs, mkfs_exe, "./image.img", &mkfs_argv_buf),
        .cwd = .{ .dir = stage.dir },
        .environ_map = env.environ_map,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return emitPoolErr(env, .env_missing, "MKFS_TOOL_MISSING", "mkfs tool not found when spawning", false, "install btrfs-progs or xfsprogs"),
        else => return emitPoolErr(env, .general_error, "MKFS_FAILED", "failed to execute mkfs", false, ""),
    };
    defer a.free(mkfs_res.stdout);
    defer a.free(mkfs_res.stderr);
    switch (mkfs_res.term) {
        .exited => |code| if (code != 0) return emitPoolErr(env, .general_error, "MKFS_FAILED", "mkfs exited with non-zero status", false, "inspect pool path permissions and size"),
        else => return emitPoolErr(env, .general_error, "MKFS_FAILED", "mkfs terminated abnormally", false, ""),
    }

    if (!verifyImageIdentity(stage.dir.handle, "image.img", img.dev, img.ino)) {
        return emitPoolErr(env, .state_conflict, "POOL_IMAGE_TAMPERED", "staged pool image identity changed before publish", false, "inspect the pool directory and retry with a clean path");
    }

    linkImageAt(stage.dir.handle, "image.img", parent_dir.handle, img_base_z) catch |err| switch (err) {
        error.PathAlreadyExists => return emitPoolErr(env, .state_conflict, "POOL_IMAGE_EXISTS", "pool image file appeared concurrently before publish", false, "remove the existing image or pass a different --path"),
        else => return emitPoolErr(env, .general_error, "IMAGE_PUBLISH_FAILED", "failed to publish formatted pool image", false, "check parent directory permissions"),
    };
    stage.dir.deleteFile(env.io, "image.img") catch {};
    stage.dir.close(env.io);
    parent_dir.deleteDir(env.io, stage.name_z) catch {};
    stage_active = false;

    if (!verifyImageIdentity(parent_dir.handle, img_base_z, img.dev, img.ino)) {
        return emitPoolErr(env, .state_conflict, "POOL_IMAGE_TAMPERED", "pool image file was replaced or altered before mount", false, "inspect the pool directory and retry with a clean path");
    }
    verifyMountDirIdentityAndEmpty(env.io, parent_dir, base_z, mount.dev, mount.ino) catch |err| switch (err) {
        error.DirNotEmpty => return emitPoolErr(env, .state_conflict, "POOL_DIR_NOT_EMPTY", "pool mount directory is no longer empty before mount", false, "inspect the pool mount directory before mounting"),
        error.SymlinkInPath, error.InvalidPath, error.UntrustedParentDir => return emitPoolErr(env, .usage_or_config, "INVALID_PATH", "pool mount directory identity changed before mount", false, "pass a real non-symlink directory via --path <dir>"),
        else => return emitPoolErr(env, .general_error, "MKDIR_FAILED", "failed to re-verify pool mount directory before mount", false, "check permissions or --path"),
    };

    const mount_res = std.process.run(a, env.io, .{
        .argv = &.{ "mount", "-o", "loop", rel_img_arg, rel_dir_arg },
        .cwd = .{ .dir = parent_dir },
        .environ_map = env.environ_map,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch {
        return emitPoolErr(env, .env_missing, "MOUNT_PERMISSION_REQUIRED", "formatted pool image created, but mounting requires elevated privileges or loop device support", false, sudo_mount);
    };
    defer a.free(mount_res.stdout);
    defer a.free(mount_res.stderr);

    const mounted = switch (mount_res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!mounted) {
        return emitPoolErr(env, .env_missing, "MOUNT_PERMISSION_REQUIRED", "formatted pool image created, but mount -o loop failed (likely requires CAP_SYS_ADMIN / root)", false, sudo_mount);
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
        .mounted = true,
        .commands = &cmds,
        .next_steps = &done_steps,
    };
    if (env.json) {
        var effects_builder: core.EffectsBuilder = .empty;
        defer effects_builder.deinit(a);
        effects_builder.addFacet(a, .runtime) catch return .general_error;
        effects_builder.addRuntimePath(a, pool_dir) catch return .general_error;
        effects_builder.addRuntimePath(a, img_path) catch return .general_error;
        return json_mod.emitSuccess(env.stdout, true, t_cmd, null, false, data, effects_builder.build(), &.{});
    }
    env.stdout.print("pool initialized and mounted: fs={s} size={s} img={s} mount={s}\n", .{ fs_name, args.size_str, img_path, pool_dir }) catch return .general_error;
    return .ok;
}

// ---------------------------------------------------------------------------
// Safe O_NOFOLLOW Dir traversal & FD-identity primitives
// ---------------------------------------------------------------------------

fn validatePoolPathComponents(raw: []const u8) !void {
    if (raw.len == 0 or std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidPath;
    const trimmed = std.mem.trimEnd(u8, raw, "/");
    if (trimmed.len == 0) return error.InvalidPath;
    var it = std.mem.splitScalar(u8, trimmed, '/');
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return error.InvalidPath;
    }
}

fn resolvePoolDir(allocator: std.mem.Allocator, environ_map: *const std.process.Environ.Map, cwd: []const u8, override_path: ?[]const u8) ![]u8 {
    const resolved = if (override_path) |raw| blk: {
        try validatePoolPathComponents(raw);
        const trimmed = std.mem.trimEnd(u8, raw, "/");
        break :blk if (Dir.path.isAbsolute(trimmed)) try allocator.dupe(u8, trimmed) else try Dir.path.join(allocator, &.{ cwd, trimmed });
    } else blk: {
        const home = try store.resolveMetafsHome(allocator, environ_map);
        defer allocator.free(home);
        break :blk try Dir.path.join(allocator, &.{ home, "pool" });
    };
    errdefer allocator.free(resolved);
    try validatePoolPathComponents(resolved);
    if (!Dir.path.isAbsolute(resolved) or Dir.path.dirname(resolved) == null or Dir.path.basename(resolved).len == 0) {
        return error.InvalidPath;
    }
    return resolved;
}

const TrustStat = struct { dev: u64, ino: u64, uid: u32, mode: u32, is_dir: bool, is_reg: bool };
const MountDirHandle = struct { dir: Dir, dev: u64, ino: u64 };
const StagingDirHandle = struct { dir: Dir, name_z: [:0]u8 };
const CreatedImage = struct { fd: std.posix.fd_t, dev: u64, ino: u64, truncate_failed: bool };

fn currentEuid() u32 {
    return if (is_linux) std.os.linux.geteuid() else std.c.geteuid();
}

fn closeFd(fd: std.posix.fd_t) void {
    if (fd >= 0) _ = if (is_linux) std.os.linux.close(fd) else std.c.close(fd);
}

const linux_statx_mask: std.os.linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true, .INO = true };

fn statFdOrAtNoFollow(fd: std.posix.fd_t, name_opt: ?[:0]const u8) !TrustStat {
    if (is_linux) {
        var sx: std.os.linux.Statx = undefined;
        const path_p: [*:0]const u8 = if (name_opt) |n| n.ptr else "";
        const flags: u32 = if (name_opt != null) std.os.linux.AT.SYMLINK_NOFOLLOW else std.os.linux.AT.EMPTY_PATH;
        const err = std.os.linux.errno(std.os.linux.statx(fd, path_p, flags, linux_statx_mask, &sx));
        if (err != .SUCCESS) return if (err == .NOENT) error.NotFound else error.IoFailed;
        return .{
            .dev = (@as(u64, sx.dev_major) << 32) | @as(u64, sx.dev_minor),
            .ino = sx.ino,
            .uid = sx.uid,
            .mode = @intCast(sx.mode),
            .is_dir = std.os.linux.S.ISDIR(@intCast(sx.mode)),
            .is_reg = std.os.linux.S.ISREG(@intCast(sx.mode)),
        };
    } else {
        var st: std.c.Stat = undefined;
        const rc = if (name_opt) |n| std.c.fstatat(fd, n.ptr, &st, std.c.AT.SYMLINK_NOFOLLOW) else std.c.fstat(fd, &st);
        if (rc != 0) return if (std.c.errno(-1) == .NOENT) error.NotFound else error.IoFailed;
        return .{
            .dev = @as(u64, @bitCast(@as(i64, st.dev))),
            .ino = @intCast(st.ino),
            .uid = @intCast(st.uid),
            .mode = @intCast(st.mode),
            .is_dir = std.c.S.ISDIR(@intCast(st.mode)),
            .is_reg = std.c.S.ISREG(@intCast(st.mode)),
        };
    }
}

fn validateDirTrust(fd: std.posix.fd_t) !void {
    const tr = try statFdOrAtNoFollow(fd, null);
    if (!tr.is_dir) return error.SymlinkInPath;
    const euid = currentEuid();
    if (tr.uid != 0 and tr.uid != euid) return error.UntrustedParentDir;
    if ((tr.mode & 0o022) != 0 and (tr.mode & 0o1000) == 0) return error.UntrustedParentDir;
}

fn openSubdirNoFollow(io: Io, parent: Dir, comp: []const u8) !Dir {
    return parent.openDir(io, comp, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => error.NotFound,
        error.SymLinkLoop, error.NotDir => error.SymlinkInPath,
        else => error.IoFailed,
    };
}

fn verifyNoSymlinkPrefix(io: Io, abs_path: []const u8) !void {
    try validatePoolPathComponents(abs_path);
    if (abs_path[0] != '/') return error.InvalidPath;
    var cur = try Dir.openDirAbsolute(io, "/", .{ .iterate = true, .follow_symlinks = false });
    defer cur.close(io);
    var it = std.mem.splitScalar(u8, abs_path[1..], '/');
    while (it.next()) |comp| {
        if (comp.len == 0) continue;
        const next = openSubdirNoFollow(io, cur, comp) catch |err| switch (err) {
            error.NotFound => return,
            else => return err,
        };
        cur.close(io);
        cur = next;
    }
}

fn openOrCreateParentDirNoFollow(io: Io, parent_abs: []const u8) !Dir {
    if (parent_abs.len == 0 or parent_abs[0] != '/' or std.mem.indexOfScalar(u8, parent_abs, 0) != null) return error.InvalidPath;
    var check_it = std.mem.splitScalar(u8, parent_abs[1..], '/');
    while (check_it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return error.InvalidPath;
    }

    var cur = try Dir.openDirAbsolute(io, "/", .{ .iterate = true, .follow_symlinks = false });
    errdefer cur.close(io);
    try validateDirTrust(cur.handle);

    var it = std.mem.splitScalar(u8, parent_abs[1..], '/');
    while (it.next()) |comp| {
        if (comp.len == 0) continue;
        const next = openSubdirNoFollow(io, cur, comp) catch |err| switch (err) {
            error.NotFound => blk: {
                cur.createDir(io, comp, .fromMode(0o700)) catch |ce| switch (ce) {
                    error.PathAlreadyExists => {},
                    else => return error.IoFailed,
                };
                break :blk try openSubdirNoFollow(io, cur, comp);
            },
            else => return err,
        };
        cur.close(io);
        cur = next;
        try validateDirTrust(cur.handle);
    }
    return cur;
}

fn checkDirEmpty(io: Io, dir: Dir) !void {
    var it = dir.iterate();
    if ((it.next(io) catch return error.IoFailed) != null) return error.DirNotEmpty;
}

fn openOrCreateEmptyMountDirAt(io: Io, parent_dir: Dir, base_z: [:0]const u8) !MountDirHandle {
    if (base_z.len == 0 or std.mem.eql(u8, base_z, ".") or std.mem.eql(u8, base_z, "..") or std.mem.indexOfScalar(u8, base_z, '/') != null) {
        return error.InvalidPath;
    }
    parent_dir.createDir(io, base_z, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.IoFailed,
    };
    var dir = try openSubdirNoFollow(io, parent_dir, base_z);
    errdefer dir.close(io);

    const tr = try statFdOrAtNoFollow(dir.handle, null);
    if (!tr.is_dir) return error.SymlinkInPath;
    const euid = currentEuid();
    if (tr.uid != 0 and tr.uid != euid) return error.UntrustedParentDir;
    try checkDirEmpty(io, dir);
    return .{ .dir = dir, .dev = tr.dev, .ino = tr.ino };
}

fn verifyMountDirIdentityAndEmpty(io: Io, parent_dir: Dir, base_z: [:0]const u8, expected_dev: u64, expected_ino: u64) !void {
    var dir = try openSubdirNoFollow(io, parent_dir, base_z);
    defer dir.close(io);
    const tr = try statFdOrAtNoFollow(dir.handle, null);
    if (!tr.is_dir) return error.SymlinkInPath;
    if (tr.dev != expected_dev or tr.ino != expected_ino) return error.InvalidPath;
    const euid = currentEuid();
    if (tr.uid != 0 and tr.uid != euid) return error.UntrustedParentDir;
    try checkDirEmpty(io, dir);
}

fn createPrivateStagingDirAt(allocator: std.mem.Allocator, io: Io, parent_dir: Dir) !StagingDirHandle {
    const pid: u64 = @intCast(std.c.getpid());
    const ts: u64 = @truncate(@as(u128, @bitCast(@as(i128, Io.Clock.real.now(io).toNanoseconds()))));
    const euid = currentEuid();

    var attempt: u64 = 0;
    while (attempt < 16) : (attempt += 1) {
        const name_z = try std.fmt.allocPrintSentinel(allocator, ".metafs-pool-stage-{x}-{x}-{x}", .{ pid, ts, attempt }, 0);
        errdefer allocator.free(name_z);
        parent_dir.createDir(io, name_z, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(name_z);
                continue;
            },
            else => return error.IoFailed,
        };
        var stage_dir = openSubdirNoFollow(io, parent_dir, name_z) catch |err| {
            parent_dir.deleteDir(io, name_z) catch {};
            return err;
        };
        errdefer {
            stage_dir.close(io);
            parent_dir.deleteDir(io, name_z) catch {};
        }
        const tr = try statFdOrAtNoFollow(stage_dir.handle, null);
        if (!tr.is_dir or tr.uid != euid or (tr.mode & 0o077) != 0) return error.UntrustedParentDir;
        return .{ .dir = stage_dir, .name_z = name_z };
    }
    return error.IoFailed;
}

fn linkImageAt(stage_fd: std.posix.fd_t, old_name_z: [:0]const u8, dst_parent_fd: std.posix.fd_t, new_name_z: [:0]const u8) !void {
    if (is_linux) {
        const err = std.os.linux.errno(std.os.linux.linkat(stage_fd, old_name_z.ptr, dst_parent_fd, new_name_z.ptr, 0));
        if (err == .SUCCESS) return;
        return if (err == .EXIST) error.PathAlreadyExists else error.LinkFailed;
    } else {
        if (std.c.linkat(stage_fd, old_name_z.ptr, dst_parent_fd, new_name_z.ptr, 0) == 0) return;
        return if (std.c.errno(-1) == .EXIST) error.PathAlreadyExists else error.LinkFailed;
    }
}

fn createPoolImageAt(parent_fd: std.posix.fd_t, img_base_z: [:0]const u8, size_bytes: u64) !CreatedImage {
    const img_fd: std.posix.fd_t = if (is_linux) blk: {
        const flags: std.os.linux.O = .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true };
        const rc = std.os.linux.openat(parent_fd, img_base_z.ptr, flags, 0o600);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return switch (err) {
            .EXIST => error.PathAlreadyExists,
            .LOOP => error.SymlinkInPath,
            else => error.ImageCreateFailed,
        };
        break :blk @intCast(rc);
    } else blk: {
        const flags: std.c.O = .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true };
        const rc = std.c.openat(parent_fd, img_base_z.ptr, flags, @as(std.c.mode_t, 0o600));
        if (rc < 0) return switch (std.c.errno(rc)) {
            .EXIST => error.PathAlreadyExists,
            .LOOP => error.SymlinkInPath,
            else => error.ImageCreateFailed,
        };
        break :blk rc;
    };
    errdefer closeFd(img_fd);

    const id = try statFdOrAtNoFollow(img_fd, null);
    const off_len = std.math.cast(std.c.off_t, size_bytes);
    const truncate_failed = if (off_len) |ol| blk: {
        while (true) {
            if (is_linux) {
                const err = std.os.linux.errno(std.os.linux.ftruncate(img_fd, @intCast(ol)));
                if (err == .INTR) continue;
                break :blk err != .SUCCESS;
            } else {
                if (std.c.ftruncate(img_fd, ol) == 0) break :blk false;
                if (std.c.errno(-1) == .INTR) continue;
                break :blk true;
            }
        }
    } else true;
    return .{ .fd = img_fd, .dev = id.dev, .ino = id.ino, .truncate_failed = truncate_failed };
}

fn verifyImageIdentity(parent_fd: std.posix.fd_t, img_base_z: [:0]const u8, expected_dev: u64, expected_ino: u64) bool {
    const id = statFdOrAtNoFollow(parent_fd, img_base_z) catch return false;
    return id.is_reg and id.dev == expected_dev and id.ino == expected_ino;
}

fn probeNearestExistingFs(io: Io, path: []const u8) struct { fs_type: []const u8, cow_capability: core.CowCapability } {
    if (builtin.os.tag != .linux) return .{ .fs_type = "other", .cow_capability = .copy_fallback };
    var cur: []const u8 = path;
    while (true) {
        if (Dir.cwd().openDir(io, cur, .{ .follow_symlinks = false })) |dir_val| {
            var dir = dir_val;
            defer dir.close(io);
            const magic = cow.linux.queryFsMagic(dir.handle) catch return .{ .fs_type = "other", .cow_capability = .copy_fallback };
            const info = cow.linux.fsInfoFromMagic(magic);
            return .{ .fs_type = info.fs_type, .cow_capability = info.cow_capability };
        } else |_| {
            const parent = Dir.path.dirname(cur) orelse return .{ .fs_type = "other", .cow_capability = .copy_fallback };
            if (std.mem.eql(u8, parent, cur)) return .{ .fs_type = "other", .cow_capability = .copy_fallback };
            cur = parent;
        }
    }
}

const MkfsArgvBuf = [5][]const u8;

fn mkfsArgv(fs: args_mod.PoolFs, mkfs_exe: []const u8, img_arg: []const u8, buf: *MkfsArgvBuf) []const []const u8 {
    return switch (fs) {
        .xfs => blk: {
            buf.* = .{ mkfs_exe, "-m", "reflink=1", "-f", img_arg };
            break :blk buf[0..5];
        },
        .btrfs => blk: {
            buf[0..3].* = .{ mkfs_exe, "-f", img_arg };
            break :blk buf[0..3];
        },
    };
}

fn formatMkfsCmd(allocator: std.mem.Allocator, fs: args_mod.PoolFs, mkfs_bin: []const u8, img_path: []const u8) ![]u8 {
    var argv_buf: MkfsArgvBuf = undefined;
    return std.mem.join(allocator, " ", mkfsArgv(fs, mkfs_bin, img_path, &argv_buf));
}

fn isExecutableFile(io: Io, path: []const u8) bool {
    const st = Dir.cwd().statFile(io, path, .{ .follow_symlinks = true }) catch return false;
    return st.kind == .file and (st.permissions.toMode() & 0o111) != 0;
}

fn resolveExecutableInPathOrFallback(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    exe_name: []const u8,
    fallback_dirs: []const []const u8,
) ?[]u8 {
    if (environ_map.get("PATH")) |path_env| {
        var it = std.mem.splitScalar(u8, path_env, ':');
        while (it.next()) |dir_path| {
            if (dir_path.len == 0) continue;
            const cand = Dir.path.join(allocator, &.{ dir_path, exe_name }) catch continue;
            if (isExecutableFile(io, cand)) return cand;
            allocator.free(cand);
        }
    }
    for (fallback_dirs) |dir_path| {
        const cand = Dir.path.join(allocator, &.{ dir_path, exe_name }) catch continue;
        if (isExecutableFile(io, cand)) return cand;
        allocator.free(cand);
    }
    return null;
}

fn resolveExecutableInPathOrSbin(allocator: std.mem.Allocator, io: Io, environ_map: *const std.process.Environ.Map, exe_name: []const u8) ?[]u8 {
    return resolveExecutableInPathOrFallback(allocator, io, environ_map, exe_name, &.{ "/usr/sbin", "/sbin" });
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "pool size validation, path/symlink guards, mount/trust checks, and atomic image publish" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqual(@as(?u64, 512 * 1024 * 1024), args_mod.parsePoolSizeBytes("512M"));
    try std.testing.expectEqual(@as(?u64, null), args_mod.parsePoolSizeBytes("0G"));
    try std.testing.expect(args_mod.parse(&.{ "metafs", "sys", "pool", "init", "--fs", "xfs", "--size", "299M" }) == .err);
    try std.testing.expect(args_mod.parse(&.{ "metafs", "sys", "pool", "init", "--fs", "xfs", "--size", "300M", "--dry-run" }) == .ok);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    for ([_][]const u8{ "", "/", "///", ".", "..", "/tmp/a/../b", "a/./b", "../pool", "/tmp/a\x00b" }) |bad| {
        try std.testing.expectError(error.InvalidPath, resolvePoolDir(gpa, &env_map, "/tmp/work", bad));
    }
    try std.testing.expectError(error.InvalidPath, resolvePoolDir(gpa, &env_map, "relcwd", "pool"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    try tmp.dir.createDirPath(io, "real_parent");
    try tmp.dir.symLink(io, "real_parent", "link_parent", .{ .is_directory = true });
    const via_link = try Dir.path.join(gpa, &.{ tmp_abs, "link_parent", "pool" });
    defer gpa.free(via_link);
    try std.testing.expectError(error.SymlinkInPath, verifyNoSymlinkPrefix(io, via_link));
    try std.testing.expectError(error.SymlinkInPath, openOrCreateParentDirNoFollow(io, via_link));

    var parent_dir = try openOrCreateParentDirNoFollow(io, tmp_abs);
    defer parent_dir.close(io);

    var mh = try openOrCreateEmptyMountDirAt(io, parent_dir, "fresh_mount");
    defer mh.dir.close(io);
    try verifyMountDirIdentityAndEmpty(io, parent_dir, "fresh_mount", mh.dev, mh.ino);

    try tmp.dir.createDirPath(io, "nonempty_mount");
    try tmp.dir.writeFile(io, .{ .sub_path = "nonempty_mount/file.txt", .data = "x" });
    try std.testing.expectError(error.DirNotEmpty, openOrCreateEmptyMountDirAt(io, parent_dir, "nonempty_mount"));

    try parent_dir.createDir(io, "open_dir", .fromMode(0o700));
    var open_dir = try openSubdirNoFollow(io, parent_dir, "open_dir");
    defer open_dir.close(io);
    open_dir.setPermissions(io, .fromMode(0o777)) catch {};
    try std.testing.expectError(error.UntrustedParentDir, validateDirTrust(open_dir.handle));

    var stage = try createPrivateStagingDirAt(gpa, io, parent_dir);
    defer gpa.free(stage.name_z);
    defer {
        stage.dir.deleteFile(io, "image.img") catch {};
        stage.dir.close(io);
        parent_dir.deleteDir(io, stage.name_z) catch {};
    }
    const img = try createPoolImageAt(stage.dir.handle, "image.img", 4096);
    defer closeFd(img.fd);
    try std.testing.expect(!img.truncate_failed and verifyImageIdentity(stage.dir.handle, "image.img", img.dev, img.ino));
    try linkImageAt(stage.dir.handle, "image.img", parent_dir.handle, "pool.img");
    try std.testing.expectError(error.PathAlreadyExists, linkImageAt(stage.dir.handle, "image.img", parent_dir.handle, "pool.img"));

    const xfs_cmd = try formatMkfsCmd(gpa, .xfs, "mkfs.xfs", "/tmp/pool.img");
    defer gpa.free(xfs_cmd);
    try std.testing.expectEqualStrings("mkfs.xfs -m reflink=1 -f /tmp/pool.img", xfs_cmd);
}
