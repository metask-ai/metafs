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
pub const git_shim = @import("git_shim.zig");
pub const bindings = @import("bindings.zig");

pub const VersionData = struct {
    version: []const u8,
    git_commit: []const u8,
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
    \\  metafs env <ws> [--format dotenv|sh|json] [--jobs N] [--strict-cache] [--git-shim=readonly|off]
    \\  metafs exec <ws> [--jobs N] [--no-slot] [--strict-cache] [--slot-wait-timeout S] [--git-shim=readonly|off] -- <cmd...>
    \\  metafs warm <ws> [--profile <dev|release>] [--target <triple>] [--features <csv>] [--offline] [--jobs N] [--no-slot] [--dry-run] [--json]
    \\  metafs checkpoint <ws> -m <message> [--json]
    \\  metafs rollback <ws> --to <base|ckpt-N> [--clean-build] [--dry-run] [--json]
    \\  metafs commit <ws> --branch <name> -m <msg> [--onto head|base] [--force] [--allow-non-metafs-branch] [--dry-run] [--json]
    \\  metafs rm <ws> [--force] [--dry-run] [--json]
    \\  metafs gc [--purge-tombstones] [--purge-warm-cache] [--dry-run] [--json]
    \\  metafs leases [--json]
    \\  metafs doctor [--repair] [--revoke-lease <slot_id> --ack-unsafe] [--dry-run] [--json]
    \\  metafs pool init [--size <40G|512M|...>] [--fs <btrfs|xfs>] [--path <dir>] [--dry-run] [--json]
    \\
    \\Warning: `metafs doctor --revoke-lease <slot_id> --ack-unsafe` force-removes a lease and may race with live build processes.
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

const CountingWriter = struct {
    inner: *std.Io.Writer,
    bytes_written: usize = 0,
    writer: std.Io.Writer,

    fn init(inner: *std.Io.Writer, buf: []u8) CountingWriter {
        return .{
            .inner = inner,
            .writer = .{
                .vtable = &.{ .drain = drain },
                .buffer = buf,
            },
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *CountingWriter = @alignCast(@fieldParentPtr("writer", w));
        if (w.end > 0) {
            try self.inner.writeAll(w.buffer[0..w.end]);
            self.bytes_written += w.end;
            w.end = 0;
        }
        var consumed: usize = 0;
        if (data.len > 0) {
            for (data[0 .. data.len - 1]) |chunk| {
                try self.inner.writeAll(chunk);
                self.bytes_written += chunk.len;
                consumed += chunk.len;
            }
            const last = data[data.len - 1];
            var r: usize = 0;
            while (r < splat) : (r += 1) {
                try self.inner.writeAll(last);
                self.bytes_written += last.len;
                consumed += last.len;
            }
        }
        return consumed;
    }
};

fn commandName(cmd: args_mod.Command) []const u8 {
    return switch (cmd) {
        .pool_init => "pool",
        else => @tagName(cmd),
    };
}

fn maybeEmitSilentJsonError(
    parsed: args_mod.ParsedCli,
    code: u8,
    bytes_written: usize,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) void {
    if (parsed.json and code != 0 and bytes_written == 0 and !(parsed.command == .exec and !parsed.dry_run)) {
        _ = json_mod.emitError(
            stdout,
            stderr,
            true,
            .general_error,
            commandName(parsed.command),
            "INTERNAL_ERROR",
            "command failed without emitting structured error",
            false,
            "",
        );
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
            var cw_buf: [64]u8 = undefined;
            var cw = CountingWriter.init(stdout, &cw_buf);
            const env: commands.ExecEnv = .{
                .allocator = allocator,
                .io = io,
                .environ_map = environ_map,
                .cwd = cwd,
                .stdout = &cw.writer,
                .stderr = stderr,
                .json = parsed.json,
                .dry_run = parsed.dry_run,
            };
            const code: u8 = switch (parsed.command) {
                .version => @intFromEnum(writeVersion(&cw.writer, parsed.json)),
                .help => blk: {
                    cw.writer.writeAll(usage_text) catch break :blk @intFromEnum(core.ExitCode.general_error);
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
                .leases => |a| @intFromEnum(exec_env.cmdLeases(env, a)),
                .env => |a| @intFromEnum(exec_env.cmdEnv(env, a)),
                .exec => |a| exec_env.cmdExec(env, a),
                .warm => |a| @intFromEnum(exec_env.cmdWarm(env, a)),
                .pool_init => |a| @intFromEnum(pool.cmdPoolInit(env, a)),
            };
            cw.writer.flush() catch {};
            maybeEmitSilentJsonError(parsed, code, cw.bytes_written, stdout, stderr);
            return code;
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
            .git_commit = core.git_commit,
            .zig_version = zig_ver,
            .sqlite_version = sqlite_ver,
        }, &.{}) catch return .general_error;
    } else {
        stdout.print("metafs {s} ({s}, zig {s}, sqlite {s})\n", .{
            core.app_version,
            core.git_commit,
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
    try std.testing.expectEqualStrings(core.git_commit, parsed.value.data.git_commit);
    try std.testing.expectEqualStrings("0.16.0", parsed.value.data.zig_version);
    try std.testing.expectEqualStrings("3.55.0", parsed.value.data.sqlite_version);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.warnings.len);
}

test "maybeEmitSilentJsonError fires on silent error and skips exec non-dry-run" {
    const gpa = std.testing.allocator;
    {
        var out_buf: [512]u8 = undefined;
        var err_buf: [128]u8 = undefined;
        var out_w: std.Io.Writer = .fixed(&out_buf);
        var err_w: std.Io.Writer = .fixed(&err_buf);
        maybeEmitSilentJsonError(.{ .command = .{ .list = .{} }, .json = true, .dry_run = false }, 1, 0, &out_w, &err_w);
        const trimmed = std.mem.trimEnd(u8, out_w.buffered(), "\n");
        var parsed = try std.json.parseFromSlice(ErrorEnvelope, gpa, trimmed, .{});
        defer parsed.deinit();
        try std.testing.expect(!parsed.value.ok);
        try std.testing.expectEqualStrings("list", parsed.value.command);
        try std.testing.expectEqualStrings("INTERNAL_ERROR", parsed.value.@"error".code);
    }
    {
        var out_buf: [128]u8 = undefined;
        var err_buf: [128]u8 = undefined;
        var out_w: std.Io.Writer = .fixed(&out_buf);
        var err_w: std.Io.Writer = .fixed(&err_buf);
        const dummy_cmd = [_][:0]const u8{"false"};
        maybeEmitSilentJsonError(.{ .command = .{ .exec = .{ .ws = "w1", .cmd = &dummy_cmd } }, .json = true, .dry_run = false }, 42, 0, &out_w, &err_w);
        try std.testing.expectEqual(@as(usize, 0), out_w.buffered().len);
    }
    {
        var out_buf: [128]u8 = undefined;
        var err_buf: [128]u8 = undefined;
        var out_w: std.Io.Writer = .fixed(&out_buf);
        var err_w: std.Io.Writer = .fixed(&err_buf);
        maybeEmitSilentJsonError(.{ .command = .{ .list = .{} }, .json = true, .dry_run = false }, 1, 10, &out_w, &err_w);
        try std.testing.expectEqual(@as(usize, 0), out_w.buffered().len);
    }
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
    _ = git_shim;
    _ = bindings;
    _ = @import("e2e_tests.zig");
}
