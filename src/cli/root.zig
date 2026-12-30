//! Stateless CLI v2 entrypoint and JSON Schema v2 response envelope (`docs/JSON_SCHEMA_V2.md`).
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
pub const warm_cache = @import("warm_cache.zig");
pub const doctor = @import("doctor.zig");
pub const pool = @import("pool.zig");
pub const git_shim = @import("git_shim.zig");
pub const zig_shim = @import("zig_shim.zig");
pub const bindings = @import("bindings.zig");
pub const cmd_update = @import("cmd_update.zig");

pub const VersionData = struct {
    version: []const u8,
    git_commit: []const u8,
    zig_version: []const u8,
    sqlite_version: []const u8,
};

pub const ErrorPayload = json_mod.ErrorPayload;
pub const VersionEnvelope = json_mod.SuccessEnvelope;
pub const ErrorEnvelope = json_mod.ErrorEnvelope;

fn stripUsagePrefix(comptime s: []const u8) []const u8 {
    const prefix = "usage: ";
    return if (std.mem.startsWith(u8, s, prefix)) s[prefix.len..] else s;
}

const usage_text =
    "metafs - CoW multi-workspace orchestrator for compiled-language AI agents (CLI v2)\n\n" ++
    "Usage:\n" ++
    "  metafs version [--json]\n" ++
    "  metafs --version [--json]\n" ++
    "  metafs --help\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.update) ++ "\n\n" ++
    "Mutating:\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.create) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.snap) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.restore) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.export_cmd) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.rm) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.pin) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.unpin) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.exec) ++ "\n\n" ++
    "Read-only:\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.ls) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.show) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.diff) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.refs) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.leases) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.ops) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.env) ++ "\n\n" ++
    "Sugar:\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.fork) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.try_cmd) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.status) ++ "\n\n" ++
    "Operations (sys):\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_init) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_doctor) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_gc) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_pool_init) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_warm) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_lease_revoke) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_resources_ls) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_resources_release) ++ "\n\n" ++
    "Warning: `metafs sys lease revoke <slot_id> --ack-unsafe` force-removes a lease and may race with live build processes.\n";

pub fn zigVersionString() []const u8 {
    return comptime std.fmt.comptimePrint(
        "{d}.{d}.{d}",
        .{ builtin.zig_version.major, builtin.zig_version.minor, builtin.zig_version.patch },
    );
}

fn hasJsonFlagBeforeDoubleDash(argv: []const [:0]const u8) bool {
    for (argv[1..]) |a| {
        if (std.mem.eql(u8, a, "--")) break;
        if (std.mem.eql(u8, a, "--json")) return true;
    }
    return false;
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
            const json_flag = hasJsonFlagBeforeDoubleDash(argv);
            return json_mod.emitError(stdout, stderr, json_flag, .usage_or_config, pe.command, pe.error_code, pe.message, false, pe.hint);
        },
        .ok => |parsed| switch (parsed.command) {
            .version => return writeVersion(stdout, parsed.json),
            .help => |h| return writeHelp(stdout, parsed.json, h),
            else => return json_mod.emitError(stdout, stderr, parsed.json, .general_error, args_mod.commandName(parsed.command), "ENV_REQUIRED", "command requires Io and environment context", false, "call runWithEnv"),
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
            args_mod.commandName(parsed.command),
            "INTERNAL_ERROR",
            "command failed without emitting structured error",
            false,
            "",
        );
    }
}

/// Lossless CLI dispatcher returning exact `u8` exit code (preserves child exit codes from `exec` and `try`).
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
            const json_flag = hasJsonFlagBeforeDoubleDash(argv);
            return @intFromEnum(json_mod.emitError(stdout, stderr, json_flag, .usage_or_config, pe.command, pe.error_code, pe.message, false, pe.hint));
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
                .help => |h| @intFromEnum(writeHelp(&cw.writer, parsed.json, h)),
                .update => |a| @intFromEnum(cmd_update.cmdUpdate(env, a)),
                // Mutating (8)
                .create => |a| @intFromEnum(commands.cmdCreate(env, a)),
                .snap => |a| @intFromEnum(commands.cmdSnap(env, a)),
                .restore => |a| @intFromEnum(commands.cmdRestore(env, a)),
                .@"export" => |a| @intFromEnum(commands.cmdExport(env, a)),
                .rm => |a| @intFromEnum(commands.cmdRm(env, a)),
                .pin => |a| @intFromEnum(commands.cmdPin(env, a)),
                .unpin => |a| @intFromEnum(commands.cmdUnpin(env, a)),
                .exec => |a| exec_env.cmdExec(env, a),
                // Read-only (7)
                .ls => |a| @intFromEnum(commands.cmdLs(env, a)),
                .show => |a| @intFromEnum(commands.cmdShow(env, a)),
                .diff => |a| @intFromEnum(commands.cmdDiff(env, a)),
                .refs => |a| @intFromEnum(commands.cmdRefs(env, a)),
                .leases => |a| @intFromEnum(exec_env.cmdLeases(env, a)),
                .ops => |a| @intFromEnum(commands.cmdOps(env, a)),
                .env => |a| @intFromEnum(exec_env.cmdEnv(env, a)),
                // Sugar (3)
                .fork => |a| @intFromEnum(commands.cmdFork(env, a)),
                .@"try" => |a| exec_env.cmdTry(env, a),
                .status => |a| @intFromEnum(commands.cmdStatus(env, a)),
                // Ops sys (8)
                .sys_init => |a| @intFromEnum(commands.cmdInit(env, a)),
                .sys_doctor => |a| @intFromEnum(doctor.cmdDoctor(env, a)),
                .sys_gc => |a| @intFromEnum(commands.cmdGc(env, a)),
                .sys_pool_init => |a| @intFromEnum(pool.cmdPoolInit(env, a)),
                .sys_warm => |a| @intFromEnum(warm_cache.cmdWarm(env, a)),
                .sys_lease_revoke => |a| @intFromEnum(doctor.cmdLeaseRevoke(env, a)),
                .sys_resources_ls => @intFromEnum(commands.cmdSysResourcesLs(env)),
                .sys_resources_release => |a| @intFromEnum(commands.cmdSysResourcesRelease(env, a)),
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

fn writeHelp(stdout: *std.Io.Writer, json_mode: bool, h: args_mod.HelpArgs) core.ExitCode {
    const topic = h.topic orelse "metafs";
    const usage = h.usage orelse usage_text;
    if (json_mode) {
        return json_mod.emitReadOnly(stdout, true, h.topic orelse "help", .{
            .topic = topic,
            .usage = usage,
        }, &.{});
    }
    if (h.usage) |u| {
        stdout.print("{s}\n", .{u}) catch return .general_error;
    } else {
        stdout.writeAll(usage_text) catch return .general_error;
    }
    return .ok;
}

fn writeVersion(stdout: *std.Io.Writer, json_mode: bool) core.ExitCode {
    const sqlite_ver = store.sqliteVersion();
    const zig_ver = zigVersionString();
    if (json_mode) {
        return json_mod.emitReadOnly(stdout, true, "version", VersionData{
            .version = core.app_version,
            .git_commit = core.git_commit,
            .zig_version = zig_ver,
            .sqlite_version = sqlite_ver,
        }, &.{});
    }
    stdout.print("metafs {s} ({s}, zig {s}, sqlite {s})\n", .{
        core.app_version,
        core.git_commit,
        zig_ver,
        sqlite_ver,
    }) catch return .general_error;
    return .ok;
}

test "version --json produces valid JSON_SCHEMA_V2 envelope" {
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
    try std.testing.expectEqual(@as(u32, 2), parsed.value.schema_version);
    try std.testing.expectEqualStrings("version", parsed.value.command);
    try std.testing.expect(parsed.value.op_id == null);
    try std.testing.expect(!parsed.value.dry_run);
    try std.testing.expect(parsed.value.effects == null);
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
        maybeEmitSilentJsonError(.{ .command = .{ .ls = .{} }, .json = true, .dry_run = false }, 1, 0, &out_w, &err_w);
        const trimmed = std.mem.trimEnd(u8, out_w.buffered(), "\n");
        var parsed = try std.json.parseFromSlice(ErrorEnvelope, gpa, trimmed, .{});
        defer parsed.deinit();
        try std.testing.expect(!parsed.value.ok);
        try std.testing.expectEqual(@as(u32, 2), parsed.value.schema_version);
        try std.testing.expectEqualStrings("ls", parsed.value.command);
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
        maybeEmitSilentJsonError(.{ .command = .{ .ls = .{} }, .json = true, .dry_run = false }, 1, 10, &out_w, &err_w);
        try std.testing.expectEqual(@as(usize, 0), out_w.buffered().len);
    }
}

test "v1 command emits CLI_V1_REMOVED with JSON v2 error envelope" {
    const gpa = std.testing.allocator;
    var out_buf: [512]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&out_buf);
    var err_w: std.Io.Writer = .fixed(&err_buf);

    const argv = [_][:0]const u8{ "metafs", "rollback", "--json" };
    const code = run(&argv, &out_w, &err_w);
    try std.testing.expectEqual(core.ExitCode.usage_or_config, code);

    const trimmed = std.mem.trimEnd(u8, out_w.buffered(), "\n");
    var parsed = try std.json.parseFromSlice(ErrorEnvelope, gpa, trimmed, .{});
    defer parsed.deinit();

    try std.testing.expect(!parsed.value.ok);
    try std.testing.expectEqual(@as(u32, 2), parsed.value.schema_version);
    try std.testing.expectEqualStrings("CLI_V1_REMOVED", parsed.value.@"error".code);
}

test {
    _ = pool;
    _ = git_shim;
    _ = zig_shim;
    _ = bindings;
    _ = commands.cmd_create;
    _ = cmd_update;
    _ = warm_cache;
}
