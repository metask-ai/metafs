//! Stateless CLI entrypoint and JSON response envelope (DESIGN.md §7).
//! Dependency rule (DESIGN.md §2.2): depends on all 5 internal modules.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const adapter = @import("adapter");

pub const VersionData = struct {
    version: []const u8,
    zig_version: []const u8,
    sqlite_version: []const u8,
};

pub const ErrorPayload = struct {
    code: []const u8,
    message: []const u8,
    retryable: bool,
    hint: []const u8,
};

pub fn VersionEnvelope(comptime Data: type) type {
    return struct {
        ok: bool = true,
        schema_version: u32 = core.schema_version,
        command: []const u8,
        data: Data,
        warnings: []const []const u8 = &.{},
    };
}

pub const ErrorEnvelope = struct {
    ok: bool = false,
    schema_version: u32 = core.schema_version,
    command: []const u8,
    @"error": ErrorPayload,
};

const usage_text =
    \\metafs - CoW multi-workspace orchestrator for compiled-language AI agents
    \\
    \\Usage:
    \\  metafs --version [--json]
    \\  metafs --help
    \\
    \\Planned commands (M1-M3):
    \\  init, create, fork, tree, list, status, diff, exec, env,
    \\  checkpoint, rollback, commit, rm, gc, doctor, pool init
    \\
;

pub fn zigVersionString() []const u8 {
    return comptime std.fmt.comptimePrint(
        "{d}.{d}.{d}",
        .{ builtin.zig_version.major, builtin.zig_version.minor, builtin.zig_version.patch },
    );
}

pub fn run(
    args: []const [:0]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) core.ExitCode {
    // Reference sibling internal modules to verify DAG wiring in M0.
    _ = cow.CowBackend;
    _ = git.GitEnv;
    _ = adapter.LanguageAdapter;

    var show_version = false;
    var show_help = false;
    var json_mode = false;
    var unknown_arg: ?[]const u8 = null;

    if (args.len <= 1) {
        show_help = true;
    } else {
        for (args[1..]) |arg| {
            if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
                show_version = true;
            } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                show_help = true;
            } else if (std.mem.eql(u8, arg, "--json")) {
                json_mode = true;
            } else if (unknown_arg == null) {
                unknown_arg = arg;
            }
        }
    }

    if (unknown_arg != null) {
        const bad = unknown_arg.?;
        if (json_mode) {
            const envelope: ErrorEnvelope = .{
                .command = "cli",
                .@"error" = .{
                    .code = "INVALID_ARGUMENT",
                    .message = bad,
                    .retryable = false,
                    .hint = "run `metafs --help` for supported flags",
                },
            };
            stdout.print("{f}\n", .{std.json.fmt(envelope, .{})}) catch return .general_error;
        } else {
            stderr.print("metafs: unknown argument '{s}'\n{s}", .{ bad, usage_text }) catch return .general_error;
        }
        return .usage_or_config;
    }

    if (show_version) {
        const sqlite_ver = store.sqliteVersion();
        const zig_ver = zigVersionString();
        if (json_mode) {
            const envelope: VersionEnvelope(VersionData) = .{
                .command = "version",
                .data = .{
                    .version = core.app_version,
                    .zig_version = zig_ver,
                    .sqlite_version = sqlite_ver,
                },
            };
            stdout.print("{f}\n", .{std.json.fmt(envelope, .{})}) catch return .general_error;
        } else {
            stdout.print("metafs {s} (zig {s}, sqlite {s})\n", .{
                core.app_version,
                zig_ver,
                sqlite_ver,
            }) catch return .general_error;
        }
        return .ok;
    }

    if (show_help or args.len <= 1) {
        stdout.writeAll(usage_text) catch return .general_error;
        return .ok;
    }

    stdout.writeAll(usage_text) catch return .general_error;
    return .ok;
}

test "version --json produces valid DESIGN.md §7.2 envelope" {
    const gpa = std.testing.allocator;
    var out_buf: [512]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&out_buf);
    var err_w: std.Io.Writer = .fixed(&err_buf);

    const args = [_][:0]const u8{ "metafs", "--version", "--json" };
    const code = run(&args, &out_w, &err_w);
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

    const args = [_][:0]const u8{ "metafs", "--bogus", "--json" };
    const code = run(&args, &out_w, &err_w);
    try std.testing.expectEqual(core.ExitCode.usage_or_config, code);

    const trimmed = std.mem.trimEnd(u8, out_w.buffered(), "\n");
    var parsed = try std.json.parseFromSlice(ErrorEnvelope, gpa, trimmed, .{});
    defer parsed.deinit();

    try std.testing.expect(!parsed.value.ok);
    try std.testing.expectEqualStrings("INVALID_ARGUMENT", parsed.value.@"error".code);
}
