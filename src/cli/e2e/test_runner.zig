//! Runtime-filtered `std.zig.Server` test runner enabling ONE single-linked E2E binary
//! (`suite_all.zig`) to execute domain shards in parallel (`METAFS_E2E_FILTER=<substr>`)
//! and power `zig build test-ledger-trace` with zero duplicate LLVM compilations.

const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const panic = std.debug.panic;

pub const std_options: std.Options = .{ .logFn = log };

var log_err_count: usize = 0;
var fba_buffer: [8192]u8 = undefined;
var fba: std.heap.FixedBufferAllocator = .init(&fba_buffer);
var stdin_buffer: [4096]u8 = undefined;
var stdout_buffer: [4096]u8 = undefined;
var stdin_reader: Io.File.Reader = undefined;
var stdout_writer: Io.File.Writer = undefined;
const runner_io: Io = Io.Threaded.global_single_threaded.io();

fn collectSelectedIndices(buf: []usize) []const usize {
    const raw = std.c.getenv("METAFS_E2E_FILTER");
    const filter: ?[]const u8 = if (raw) |p| blk: {
        const s = std.mem.span(p);
        break :blk if (s.len > 0) s else null;
    } else null;
    var n: usize = 0;
    for (builtin.test_functions, 0..) |tf, idx| {
        if (filter == null or std.mem.indexOf(u8, tf.name, filter.?) != null) {
            buf[n] = idx;
            n += 1;
        }
    }
    return buf[0..n];
}

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();
    const args = init.args.toSlice(fba.allocator()) catch |err| panic("args: {t}", .{err});
    for (args[1..]) |arg| {
        if (std.mem.startsWith(u8, arg, "--seed=")) {
            testing.random_seed = std.fmt.parseUnsigned(u32, arg["--seed=".len..], 0) catch @panic("bad --seed");
        }
    }
    mainServer(init) catch |err| panic("internal test runner failure: {t}", .{err});
}

fn mainServer(init: std.process.Init.Minimal) !void {
    @disableInstrumentation();
    const idx_storage = try fba.allocator().alloc(usize, builtin.test_functions.len);
    const selected = collectSelectedIndices(idx_storage);

    stdin_reader = .initStreaming(.stdin(), runner_io, &stdin_buffer);
    stdout_writer = .initStreaming(.stdout(), runner_io, &stdout_buffer);
    var server = try std.zig.Server.init(.{
        .in = &stdin_reader.interface,
        .out = &stdout_writer.interface,
        .zig_version = builtin.zig_version_string,
    });

    while (true) {
        const hdr = try server.receiveMessage();
        switch (hdr.tag) {
            .exit => std.process.exit(0),
            .query_test_metadata => {
                testing.allocator_instance = .{};
                defer if (testing.allocator_instance.deinit() == .leak) @panic("metadata leak");

                var string_bytes: std.ArrayList(u8) = .empty;
                defer string_bytes.deinit(testing.allocator);
                try string_bytes.append(testing.allocator, 0);

                const names = try testing.allocator.alloc(u32, selected.len);
                defer testing.allocator.free(names);
                const expected_panic_msgs = try testing.allocator.alloc(u32, selected.len);
                defer testing.allocator.free(expected_panic_msgs);

                for (selected, names, expected_panic_msgs) |real_idx, *name, *ep| {
                    const tf = builtin.test_functions[real_idx];
                    name.* = @intCast(string_bytes.items.len);
                    try string_bytes.ensureUnusedCapacity(testing.allocator, tf.name.len + 1);
                    string_bytes.appendSliceAssumeCapacity(tf.name);
                    string_bytes.appendAssumeCapacity(0);
                    ep.* = 0;
                }
                try server.serveTestMetadata(.{
                    .names = names,
                    .expected_panic_msgs = expected_panic_msgs,
                    .string_bytes = string_bytes.items,
                });
            },
            .run_test => {
                testing.environ = init.environ;
                testing.allocator_instance = .{};
                testing.io_instance = .init(testing.allocator, .{
                    .argv0 = .init(init.args),
                    .environ = init.environ,
                });
                log_err_count = 0;
                const local_idx = try server.receiveBody_u32();
                const test_fn = builtin.test_functions[selected[local_idx]];

                try server.serveStringMessage(.test_started, &.{});
                const TestResults = std.zig.Server.Message.TestResults;
                const status: TestResults.Status = if (test_fn.func()) |_|
                    .pass
                else |err| switch (err) {
                    error.SkipZigTest => .skip,
                    else => blk: {
                        if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
                        break :blk .fail;
                    },
                };
                testing.io_instance.deinit();
                const leak_count = testing.allocator_instance.detectLeaks();
                testing.allocator_instance.deinitWithoutLeakChecks();
                try server.serveTestResults(.{
                    .index = local_idx,
                    .flags = .{
                        .status = status,
                        .fuzz = false,
                        .log_err_count = std.math.lossyCast(@FieldType(TestResults.Flags, "log_err_count"), log_err_count),
                        .leak_count = std.math.lossyCast(@FieldType(TestResults.Flags, "leak_count"), leak_count),
                    },
                });
            },
            else => std.process.exit(1),
        }
    }
}

pub fn log(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    @disableInstrumentation();
    if (@intFromEnum(message_level) <= @intFromEnum(std.log.Level.err)) log_err_count +|= 1;
    if (@intFromEnum(message_level) <= @intFromEnum(testing.log_level)) {
        std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(message_level) ++ "): " ++ format ++ "\n", args);
    }
}
