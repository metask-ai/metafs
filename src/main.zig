const std = @import("std");
const Io = std.Io;
const core = @import("core");
const cli = @import("cli");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;
    const cwd = try std.process.currentPathAlloc(io, arena);

    var stdout_buf: [8192]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buf);
    const stdout = &stdout_file_writer.interface;

    var stderr_buf: [4096]u8 = undefined;
    var stderr_file_writer: Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buf);
    const stderr = &stderr_file_writer.interface;

    const code = cli.runWithEnv(arena, io, init.environ_map, cwd, args, stdout, stderr);
    try stdout_file_writer.flush();
    try stderr_file_writer.flush();

    if (code != .ok) {
        std.process.exit(@intFromEnum(code));
    }
}

test "main module wires core and cli" {
    try std.testing.expectEqual(@as(u8, 0), @intFromEnum(core.ExitCode.ok));
    try std.testing.expectEqualStrings("0.16.0", cli.zigVersionString());
}
