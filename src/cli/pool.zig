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
        error.InvalidPath => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_PATH", "invalid pool directory path", false, "pass a non-root directory path via --path <dir>"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "PATH_FAILED", "failed to resolve pool directory path", false, ""),
    };
    defer a.free(pool_dir);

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

    if (Dir.path.dirname(img_path)) |parent| {
        Dir.cwd().createDirPath(env.io, parent) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create parent directory for pool image", false, "check permissions or --path");
        };
    }
    Dir.cwd().createDirPath(env.io, pool_dir) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create pool mount directory", false, "check permissions or --path");
    };

    var img_file = Dir.cwd().createFile(env.io, img_path, .{
        .read = true,
        .truncate = false,
        .exclusive = true,
    }) catch |err| switch (err) {
        error.PathAlreadyExists => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "POOL_IMAGE_EXISTS", "pool image file already exists", false, "remove the existing image or pass a different --path"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "IMAGE_CREATE_FAILED", "failed to create sparse pool image", false, "check disk permissions and free space"),
    };
    var img_created_ok = false;
    defer if (!img_created_ok) {
        Dir.cwd().deleteFile(env.io, img_path) catch {};
    };
    img_file.setLength(env.io, args.size_bytes) catch {
        img_file.close(env.io);
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "TRUNCATE_FAILED", "failed to size sparse pool image", false, "check filesystem limits and free space");
    };
    img_file.close(env.io);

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

fn resolvePoolDir(
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    cwd: []const u8,
    override_path: ?[]const u8,
) ![]u8 {
    if (override_path) |raw| {
        const trimmed = std.mem.trimEnd(u8, raw, "/");
        if (trimmed.len == 0) return error.InvalidPath;
        if (Dir.path.isAbsolute(trimmed)) return allocator.dupe(u8, trimmed);
        return Dir.path.join(allocator, &.{ cwd, trimmed });
    }
    const home = try store.resolveMetafsHome(allocator, environ_map);
    defer allocator.free(home);
    return Dir.path.join(allocator, &.{ home, "pool" });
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
