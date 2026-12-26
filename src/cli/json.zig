//! Standard JSON response envelope helpers (DESIGN.md §7.2).

const std = @import("std");
const core = @import("core");

pub const ErrorPayload = struct {
    code: []const u8,
    message: []const u8,
    retryable: bool,
    hint: []const u8,
};

pub fn SuccessEnvelope(comptime Data: type) type {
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

pub fn writeOk(
    stdout: *std.Io.Writer,
    command: []const u8,
    data: anytype,
    warnings: []const []const u8,
) std.Io.Writer.Error!void {
    const envelope: SuccessEnvelope(@TypeOf(data)) = .{
        .command = command,
        .data = data,
        .warnings = warnings,
    };
    try stdout.print("{f}\n", .{std.json.fmt(envelope, .{})});
}

pub fn writeErr(
    stdout: *std.Io.Writer,
    command: []const u8,
    code: []const u8,
    message: []const u8,
    retryable: bool,
    hint: []const u8,
) std.Io.Writer.Error!void {
    const envelope: ErrorEnvelope = .{
        .command = command,
        .@"error" = .{
            .code = code,
            .message = message,
            .retryable = retryable,
            .hint = hint,
        },
    };
    try stdout.print("{f}\n", .{std.json.fmt(envelope, .{})});
}

pub fn emitError(
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    json_mode: bool,
    exit_code: core.ExitCode,
    command: []const u8,
    code: []const u8,
    message: []const u8,
    retryable: bool,
    hint: []const u8,
) core.ExitCode {
    if (json_mode) {
        writeErr(stdout, command, code, message, retryable, hint) catch return .general_error;
    } else {
        stderr.print("metafs {s}: [{s}] {s}\n", .{ command, code, message }) catch return .general_error;
        if (hint.len > 0) {
            stderr.print("hint: {s}\n", .{hint}) catch return .general_error;
        }
    }
    return exit_code;
}
