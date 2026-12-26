//! Stateless CLI entrypoint and JSON response envelope (DESIGN.md §7).
//! Dependency rule (DESIGN.md §2.2): depends on all 5 internal modules.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const adapter = @import("adapter");

pub const args_mod = @import("args.zig");
pub const json_mod = @import("json.zig");
pub const commands = @import("commands.zig");
pub const exec_env = @import("exec_env.zig");
pub const doctor = @import("doctor.zig");
pub const pool = @import("pool.zig");

pub const VersionData = struct {
    version: []const u8,
    zig_version: []const u8,
    sqlite_version: []const u8,
};

pub const ErrorPayload = json_mod.ErrorPayload;
pub const VersionEnvelope = json_mod.SuccessEnvelope;
pub const ErrorEnvelope = json_mod.ErrorEnvelope;

const usage_text =
    \\metafs - CoW multi-workspace orchestrator for compiled-language AI agents
    \\
    \\Usage:
    \\  metafs --version [--json]
    \\  metafs --help
    \\  metafs init [--ws-root <path>] [--adapters cpp,rust,zig] [--exclude <pattern>] [--allow-cross-fs-copy] [--json]
    \\  metafs create <name> [--from <path>] [--exclude <pattern>] [--config <path>] [--allow-cross-fs-copy] [--json]
    \\  metafs fork <parent> <child> [--at <base|ckpt-N>] [--copy-build-cache] [--json]
    \\  metafs tree [--all] [--detail] [--json]
    \\  metafs list [--all] [--json]
    \\  metafs status <ws> [--json]
    \\  metafs diff <ws> [--against base|head|ckpt-N] [--stat] [--json]
    \\  metafs env <ws> [--format dotenv|sh|json] [--jobs N] [--strict-cache]
    \\  metafs exec <ws> [--jobs N] [--no-slot] [--strict-cache] [--slot-wait-timeout S] -- <cmd...>
    \\  metafs warm <ws> [--profile <dev|release>] [--target <triple>] [--features <csv>] [--offline] [--jobs N] [--no-slot] [--dry-run] [--json]
    \\  metafs checkpoint <ws> -m <message> [--json]
    \\  metafs rollback <ws> --to <base|ckpt-N> [--clean-build] [--dry-run] [--json]
    \\  metafs commit <ws> --branch <name> -m <msg> [--onto head|base] [--force] [--allow-non-metafs-branch] [--dry-run] [--json]
    \\  metafs rm <ws> [--force] [--dry-run] [--json]
    \\  metafs gc [--purge-tombstones] [--dry-run] [--json]
    \\  metafs doctor [--repair] [--dry-run] [--json]
    \\  metafs pool init [--size <40G|512M|...>] [--fs <btrfs|xfs>] [--path <dir>] [--dry-run] [--json]
    \\
;

pub fn zigVersionString() []const u8 {
    return comptime std.fmt.comptimePrint(
        "{d}.{d}.{d}",
        .{ builtin.zig_version.major, builtin.zig_version.minor, builtin.zig_version.patch },
    );
}

/// Pure runner for `--version`, `--help`, and argument validation tests (no FS/process access).
pub fn run(
    argv: []const [:0]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) core.ExitCode {
    _ = cow.CowBackend;
    _ = git.GitEnv;
    _ = adapter.LanguageAdapter;

    switch (args_mod.parse(argv)) {
        .err => |pe| {
            const json_flag = blk: {
                for (argv[1..]) |a| {
                    if (std.mem.eql(u8, a, "--json")) break :blk true;
                }
                break :blk false;
            };
            return json_mod.emitError(stdout, stderr, json_flag, .usage_or_config, pe.command, "INVALID_ARGUMENT", pe.message, false, pe.hint);
        },
        .ok => |parsed| switch (parsed.command) {
            .version => return writeVersion(stdout, parsed.json),
            .help => {
                stdout.writeAll(usage_text) catch return .general_error;
                return .ok;
            },
            else => return json_mod.emitError(stdout, stderr, parsed.json, .general_error, "cli", "ENV_REQUIRED", "command requires Io and environment context", false, "call runWithEnv"),
        },
    }
}

/// Lossless CLI dispatcher returning exact `u8` exit code (preserves child exit codes from `exec`).
pub fn runWithEnvCode(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    cwd: []const u8,
    argv: []const [:0]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) u8 {
    switch (args_mod.parse(argv)) {
        .err => |pe| {
            const json_flag = blk: {
                for (argv[1..]) |a| {
                    if (std.mem.eql(u8, a, "--")) break;
                    if (std.mem.eql(u8, a, "--json")) break :blk true;
                }
                break :blk false;
            };
            return @intFromEnum(json_mod.emitError(stdout, stderr, json_flag, .usage_or_config, pe.command, "INVALID_ARGUMENT", pe.message, false, pe.hint));
        },
        .ok => |parsed| {
            const env: commands.ExecEnv = .{
                .allocator = allocator,
                .io = io,
                .environ_map = environ_map,
                .cwd = cwd,
                .stdout = stdout,
                .stderr = stderr,
                .json = parsed.json,
                .dry_run = parsed.dry_run,
            };
            return switch (parsed.command) {
                .version => @intFromEnum(writeVersion(stdout, parsed.json)),
                .help => blk: {
                    stdout.writeAll(usage_text) catch break :blk @intFromEnum(core.ExitCode.general_error);
                    break :blk 0;
                },
                .init => |a| @intFromEnum(commands.cmdInit(env, a)),
                .create => |a| @intFromEnum(commands.cmdCreate(env, a)),
                .fork => |a| @intFromEnum(commands.cmdFork(env, a)),
                .tree => |a| @intFromEnum(commands.cmdTree(env, a)),
                .list => |a| @intFromEnum(commands.cmdList(env, a)),
                .status => |a| @intFromEnum(commands.cmdStatus(env, a)),
                .diff => |a| @intFromEnum(commands.cmdDiff(env, a)),
                .checkpoint => |a| @intFromEnum(commands.cmdCheckpoint(env, a)),
                .rollback => |a| @intFromEnum(commands.cmdRollback(env, a)),
                .commit => |a| @intFromEnum(commands.cmdCommit(env, a)),
                .rm => |a| @intFromEnum(commands.cmdRm(env, a)),
                .gc => |a| @intFromEnum(commands.cmdGc(env, a)),
                .doctor => |a| @intFromEnum(doctor.cmdDoctor(env, a)),
                .env => |a| @intFromEnum(exec_env.cmdEnv(env, a)),
                .exec => |a| exec_env.cmdExec(env, a),
                .warm => |a| @intFromEnum(exec_env.cmdWarm(env, a)),
                .pool_init => |a| @intFromEnum(pool.cmdPoolInit(env, a)),
            };
        },
    }
}

/// Full CLI dispatcher returning `core.ExitCode` (clamps non-0..6 child exit codes to `.general_error`).
pub fn runWithEnv(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    cwd: []const u8,
    argv: []const [:0]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) core.ExitCode {
    const raw = runWithEnvCode(allocator, io, environ_map, cwd, argv, stdout, stderr);
    return switch (raw) {
        0 => .ok,
        1 => .general_error,
        2 => .usage_or_config,
        3 => .state_conflict,
        4 => .git_conflict,
        5 => .env_missing,
        6 => .slot_timeout,
        else => .general_error,
    };
}

fn writeVersion(stdout: *std.Io.Writer, json_mode: bool) core.ExitCode {
    const sqlite_ver = store.sqliteVersion();
    const zig_ver = zigVersionString();
    if (json_mode) {
        json_mod.writeOk(stdout, "version", VersionData{
            .version = core.app_version,
            .zig_version = zig_ver,
            .sqlite_version = sqlite_ver,
        }, &.{}) catch return .general_error;
    } else {
        stdout.print("metafs {s} (zig {s}, sqlite {s})\n", .{
            core.app_version,
            zig_ver,
            sqlite_ver,
        }) catch return .general_error;
    }
    return .ok;
}

test "version --json produces valid DESIGN.md §7.2 envelope" {
    const gpa = std.testing.allocator;
    var out_buf: [512]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&out_buf);
    var err_w: std.Io.Writer = .fixed(&err_buf);

    const argv = [_][:0]const u8{ "metafs", "--version", "--json" };
    const code = run(&argv, &out_w, &err_w);
    try std.testing.expectEqual(core.ExitCode.ok, code);
    try std.testing.expectEqual(@as(usize, 0), err_w.buffered().len);

    const trimmed = std.mem.trimEnd(u8, out_w.buffered(), "\n");
    var parsed = try std.json.parseFromSlice(VersionEnvelope(VersionData), gpa, trimmed, .{});
    defer parsed.deinit();

    try std.testing.expect(parsed.value.ok);
    try std.testing.expectEqual(@as(u32, 1), parsed.value.schema_version);
    try std.testing.expectEqualStrings("version", parsed.value.command);
    try std.testing.expectEqualStrings(core.app_version, parsed.value.data.version);
    try std.testing.expectEqualStrings("0.16.0", parsed.value.data.zig_version);
    try std.testing.expectEqualStrings("3.55.0", parsed.value.data.sqlite_version);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.warnings.len);
}

test "unknown flag returns usage_or_config with JSON error envelope" {
    const gpa = std.testing.allocator;
    var out_buf: [512]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&out_buf);
    var err_w: std.Io.Writer = .fixed(&err_buf);

    const argv = [_][:0]const u8{ "metafs", "--bogus", "--json" };
    const code = run(&argv, &out_w, &err_w);
    try std.testing.expectEqual(core.ExitCode.usage_or_config, code);

    const trimmed = std.mem.trimEnd(u8, out_w.buffered(), "\n");
    var parsed = try std.json.parseFromSlice(ErrorEnvelope, gpa, trimmed, .{});
    defer parsed.deinit();

    try std.testing.expect(!parsed.value.ok);
    try std.testing.expectEqualStrings("INVALID_ARGUMENT", parsed.value.@"error".code);
}

test {
    _ = pool;
    _ = @import("e2e_tests.zig");
}
