//! Standard JSON Schema v2 response envelope helpers (`docs/JSON_SCHEMA_V2.md`).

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
        op_id: ?[]const u8 = null,
        dry_run: bool = false,
        data: Data,
        effects: ?core.Effects = null,
        warnings: []const []const u8 = &.{},
    };
}

pub const ErrorEnvelope = struct {
    ok: bool = false,
    schema_version: u32 = core.schema_version,
    command: []const u8,
    op_id: ?[]const u8 = null,
    dry_run: bool = false,
    @"error": ErrorPayload,
    effects: ?core.Effects = null,
    warnings: []const []const u8 = &.{},
};

/// Writes `s` as a JSON string, replacing any invalid UTF-8 byte sequence with U+FFFD
/// so invalid filesystem/git bytes never degrade into JSON integer arrays.
pub fn writeJsonStringSanitized(
    writer: *std.Io.Writer,
    s: []const u8,
    options: std.json.Stringify.Options,
) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    if (std.unicode.utf8ValidateSlice(s)) {
        try std.json.Stringify.encodeJsonStringChars(s, options, writer);
        try writer.writeByte('"');
        return;
    }

    const replacement = if (options.escape_unicode) "\\ufffd" else "\xef\xbf\xbd";
    var i: usize = 0;
    while (i < s.len) {
        const ascii_start = i;
        while (i < s.len and s[i] < 0x80) : (i += 1) {}
        if (i > ascii_start) {
            try std.json.Stringify.encodeJsonStringChars(s[ascii_start..i], options, writer);
        }
        if (i >= s.len) break;

        if (std.unicode.utf8ByteSequenceLength(s[i])) |seq_len| {
            if (i + seq_len <= s.len) {
                const seq = s[i .. i + seq_len];
                if (std.unicode.utf8Decode(seq)) |_| {
                    if (options.escape_unicode) {
                        try std.json.Stringify.encodeJsonStringChars(seq, options, writer);
                    } else {
                        try writer.writeAll(seq);
                    }
                    i += seq_len;
                    continue;
                } else |_| {}
            }
        } else |_| {}

        try writer.writeAll(replacement);
        i += 1;
    }
    try writer.writeByte('"');
}

const SanitizingStringify = struct {
    inner: *std.json.Stringify,

    pub fn beginArray(self: *SanitizingStringify) std.Io.Writer.Error!void {
        return self.inner.beginArray();
    }

    pub fn endArray(self: *SanitizingStringify) std.Io.Writer.Error!void {
        return self.inner.endArray();
    }

    pub fn beginObject(self: *SanitizingStringify) std.Io.Writer.Error!void {
        return self.inner.beginObject();
    }

    pub fn endObject(self: *SanitizingStringify) std.Io.Writer.Error!void {
        return self.inner.endObject();
    }

    pub fn objectField(self: *SanitizingStringify, key: []const u8) std.Io.Writer.Error!void {
        if (std.unicode.utf8ValidateSlice(key)) {
            return self.inner.objectField(key);
        }
        try self.inner.beginObjectFieldRaw();
        try writeJsonStringSanitized(self.inner.writer, key, self.inner.options);
        self.inner.endObjectFieldRaw();
    }

    pub fn write(self: *SanitizingStringify, v: anytype) std.Io.Writer.Error!void {
        return writeSanitizedValue(self, v);
    }

    pub fn print(self: *SanitizingStringify, comptime fmt: []const u8, args: anytype) std.Io.Writer.Error!void {
        return self.inner.print(fmt, args);
    }

    fn writeString(self: *SanitizingStringify, s: []const u8) std.Io.Writer.Error!void {
        try self.inner.beginWriteRaw();
        try writeJsonStringSanitized(self.inner.writer, s, self.inner.options);
        self.inner.endWriteRaw();
    }
};

fn writeSanitizedValue(sjs: *SanitizingStringify, v: anytype) std.Io.Writer.Error!void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .int, .comptime_int, .float, .comptime_float, .bool, .null => {
            return sjs.inner.write(v);
        },
        .optional => {
            if (v) |payload| {
                return writeSanitizedValue(sjs, payload);
            }
            return sjs.inner.write(null);
        },
        .@"enum" => |enum_info| {
            if (std.meta.hasFn(T, "jsonStringify")) {
                return v.jsonStringify(sjs);
            }
            if (!enum_info.is_exhaustive) {
                inline for (enum_info.fields) |field| {
                    if (v == @field(T, field.name)) break;
                } else {
                    return sjs.inner.write(@intFromEnum(v));
                }
            }
            return sjs.writeString(@tagName(v));
        },
        .enum_literal => return sjs.writeString(@tagName(v)),
        .error_set => return sjs.writeString(@errorName(v)),
        .@"union" => {
            if (std.meta.hasFn(T, "jsonStringify")) {
                return v.jsonStringify(sjs);
            }
            const info = @typeInfo(T).@"union";
            if (info.tag_type) |UnionTagType| {
                try sjs.beginObject();
                inline for (info.fields) |u_field| {
                    if (v == @field(UnionTagType, u_field.name)) {
                        try sjs.objectField(u_field.name);
                        if (u_field.type == void) {
                            try sjs.beginObject();
                            try sjs.endObject();
                        } else {
                            try writeSanitizedValue(sjs, @field(v, u_field.name));
                        }
                        break;
                    }
                } else {
                    unreachable;
                }
                try sjs.endObject();
                return;
            } else {
                @compileError("Unable to stringify untagged union '" ++ @typeName(T) ++ "'");
            }
        },
        .@"struct" => |S| {
            if (std.meta.hasFn(T, "jsonStringify")) {
                return v.jsonStringify(sjs);
            }
            if (S.is_tuple) {
                try sjs.beginArray();
            } else {
                try sjs.beginObject();
            }
            inline for (S.fields) |Field| {
                if (Field.type == void) continue;
                var emit_field = true;
                if (@typeInfo(Field.type) == .optional) {
                    if (!sjs.inner.options.emit_null_optional_fields and @field(v, Field.name) == null) {
                        emit_field = false;
                    }
                }
                if (emit_field) {
                    if (!S.is_tuple) {
                        try sjs.objectField(Field.name);
                    }
                    try writeSanitizedValue(sjs, @field(v, Field.name));
                }
            }
            if (S.is_tuple) {
                try sjs.endArray();
            } else {
                try sjs.endObject();
            }
            return;
        },
        .pointer => |ptr_info| switch (ptr_info.size) {
            .one => switch (@typeInfo(ptr_info.child)) {
                .array => {
                    const Slice = []const std.meta.Elem(ptr_info.child);
                    return writeSanitizedValue(sjs, @as(Slice, v));
                },
                else => return writeSanitizedValue(sjs, v.*),
            },
            .many, .slice => {
                if (ptr_info.size == .many and ptr_info.sentinel() == null) {
                    @compileError("unable to stringify type '" ++ @typeName(T) ++ "' without sentinel");
                }
                const slice = if (ptr_info.size == .many) std.mem.span(v) else v;
                if (ptr_info.child == u8 and !sjs.inner.options.emit_strings_as_arrays) {
                    return sjs.writeString(slice);
                }
                try sjs.beginArray();
                for (slice) |x| {
                    try writeSanitizedValue(sjs, x);
                }
                try sjs.endArray();
                return;
            },
            else => @compileError("Unable to stringify type '" ++ @typeName(T) ++ "'"),
        },
        .array => return writeSanitizedValue(sjs, &v),
        .vector => |info| {
            const array: [info.len]info.child = v;
            return writeSanitizedValue(sjs, &array);
        },
        else => @compileError("Unable to stringify type '" ++ @typeName(T) ++ "'"),
    }
}

/// Writes a single minified JSON line terminated with `\n`.
/// Invalid UTF-8 bytes in string fields are replaced with U+FFFD.
pub fn emitJsonLine(stdout: *std.Io.Writer, value: anytype) std.Io.Writer.Error!void {
    var inner: std.json.Stringify = .{ .writer = stdout, .options = .{} };
    var sjs: SanitizingStringify = .{ .inner = &inner };
    try writeSanitizedValue(&sjs, value);
    try stdout.writeByte('\n');
}

pub fn writeOk(
    stdout: *std.Io.Writer,
    command: []const u8,
    op_id: ?[]const u8,
    dry_run: bool,
    data: anytype,
    effects: ?core.Effects,
    warnings: []const []const u8,
) std.Io.Writer.Error!void {
    const envelope: SuccessEnvelope(@TypeOf(data)) = .{
        .command = command,
        .op_id = op_id,
        .dry_run = dry_run,
        .data = data,
        .effects = effects,
        .warnings = warnings,
    };
    try emitJsonLine(stdout, envelope);
}

pub fn writeErr(
    stdout: *std.Io.Writer,
    command: []const u8,
    op_id: ?[]const u8,
    dry_run: bool,
    code: []const u8,
    message: []const u8,
    retryable: bool,
    hint: []const u8,
    warnings: []const []const u8,
) std.Io.Writer.Error!void {
    const envelope: ErrorEnvelope = .{
        .command = command,
        .op_id = op_id,
        .dry_run = dry_run,
        .@"error" = .{
            .code = code,
            .message = message,
            .retryable = retryable,
            .hint = hint,
        },
        .effects = null,
        .warnings = warnings,
    };
    try emitJsonLine(stdout, envelope);
}

pub fn emitSuccess(
    stdout: *std.Io.Writer,
    json_mode: bool,
    command: []const u8,
    op_id: ?[]const u8,
    dry_run: bool,
    data: anytype,
    effects: ?core.Effects,
    warnings: []const []const u8,
) core.ExitCode {
    if (json_mode) {
        writeOk(stdout, command, op_id, dry_run, data, effects, warnings) catch return .general_error;
    }
    return .ok;
}

pub fn emitReadOnly(
    stdout: *std.Io.Writer,
    json_mode: bool,
    command: []const u8,
    data: anytype,
    warnings: []const []const u8,
) core.ExitCode {
    return emitSuccess(stdout, json_mode, command, null, false, data, null, warnings);
}

pub fn emitErrorWithOp(
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    json_mode: bool,
    exit_code: core.ExitCode,
    command: []const u8,
    op_id: ?[]const u8,
    dry_run: bool,
    code: []const u8,
    message: []const u8,
    retryable: bool,
    hint: []const u8,
    warnings: []const []const u8,
) core.ExitCode {
    if (json_mode) {
        writeErr(stdout, command, op_id, dry_run, code, message, retryable, hint, warnings) catch return .general_error;
    } else {
        stderr.print("metafs {s}: [{s}] {s}\n", .{ command, code, message }) catch return .general_error;
        if (hint.len > 0) {
            stderr.print("hint: {s}\n", .{hint}) catch return .general_error;
        }
        for (warnings) |w| {
            stderr.print("warning: {s}\n", .{w}) catch return .general_error;
        }
    }
    return exit_code;
}

pub fn emitErrorDry(
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    json_mode: bool,
    exit_code: core.ExitCode,
    command: []const u8,
    dry_run: bool,
    code: []const u8,
    message: []const u8,
    retryable: bool,
    hint: []const u8,
) core.ExitCode {
    return emitErrorWithOp(stdout, stderr, json_mode, exit_code, command, null, dry_run, code, message, retryable, hint, &.{});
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
    return emitErrorWithOp(stdout, stderr, json_mode, exit_code, command, null, false, code, message, retryable, hint, &.{});
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "emitReadOnly outputs exact single-line JSON_SCHEMA_V2 envelope with null op_id and effects" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const Data = struct { count: u32 };
    const rc = emitReadOnly(&w, true, "ls", Data{ .count = 2 }, &.{});
    try std.testing.expectEqual(core.ExitCode.ok, rc);

    const out = w.buffered();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\n"));
    try std.testing.expectEqualStrings(
        "{\"ok\":true,\"schema_version\":2,\"command\":\"ls\",\"op_id\":null,\"dry_run\":false,\"data\":{\"count\":2},\"effects\":null,\"warnings\":[]}\n",
        out,
    );

    // Human mode writes nothing via emitReadOnly.
    var hbuf: [64]u8 = undefined;
    var hw: std.Io.Writer = .fixed(&hbuf);
    try std.testing.expectEqual(core.ExitCode.ok, emitReadOnly(&hw, false, "ls", Data{ .count = 2 }, &.{}));
    try std.testing.expectEqual(@as(usize, 0), hw.buffered().len);
}

test "emitSuccess outputs full Effects object, op_id, dry_run, and warnings on one line" {
    const gpa = std.testing.allocator;
    var builder: core.EffectsBuilder = .empty;
    defer builder.deinit(gpa);
    try builder.addSnapshotCreated(gpa, .{
        .sha = "1111111111111111111111111111111111111111",
        .node_id = "ws_0123456789abcdef",
        .seq = 1,
        .kind = .snap,
        .reason = .explicit,
    });
    try builder.addFacet(gpa, .git_refs);
    try builder.addRuntimePath(gpa, "/tmp/ws/ro-gitdir");

    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const warnings = [_][]const u8{"port busy"};
    const rc = emitSuccess(&w, true, "snap", "op_abc", true, .{ .seq = @as(u64, 1) }, builder.build(), &warnings);
    try std.testing.expectEqual(core.ExitCode.ok, rc);

    const out = w.buffered();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\n"));
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(true, obj.get("ok").?.bool);
    try std.testing.expectEqual(@as(i64, 2), obj.get("schema_version").?.integer);
    try std.testing.expectEqualStrings("snap", obj.get("command").?.string);
    try std.testing.expectEqualStrings("op_abc", obj.get("op_id").?.string);
    try std.testing.expectEqual(true, obj.get("dry_run").?.bool);
    try std.testing.expectEqual(@as(usize, 1), obj.get("effects").?.object.get("snapshots_created").?.array.items.len);
    try std.testing.expectEqualStrings("git_refs", obj.get("effects").?.object.get("facets_touched").?.array.items[0].string);
    try std.testing.expectEqualStrings("port busy", obj.get("warnings").?.array.items[0].string);
}

test "emitError and emitErrorWithOp emit single-line v2 error envelope" {
    var out_buf: [1024]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&out_buf);
    var err_w: std.Io.Writer = .fixed(&err_buf);

    const rc = emitError(&out_w, &err_w, true, .usage_or_config, "export", "FORCE_FLAG_REMOVED", "bad\nflag", false, "use --overwrite-ref");
    try std.testing.expectEqual(core.ExitCode.usage_or_config, rc);
    try std.testing.expectEqual(@as(usize, 0), err_w.buffered().len);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out_w.buffered(), "\n"));
    try std.testing.expectEqualStrings(
        "{\"ok\":false,\"schema_version\":2,\"command\":\"export\",\"op_id\":null,\"dry_run\":false,\"error\":{\"code\":\"FORCE_FLAG_REMOVED\",\"message\":\"bad\\nflag\",\"retryable\":false,\"hint\":\"use --overwrite-ref\"},\"effects\":null,\"warnings\":[]}\n",
        out_w.buffered(),
    );

    out_w = .fixed(&out_buf);
    const warnings = [_][]const u8{"audit"};
    const rc2 = emitErrorWithOp(&out_w, &err_w, true, .state_conflict, "restore", "op_999", true, "DIRTY_WORKTREE", "dirty", false, "pass --snap-first", &warnings);
    try std.testing.expectEqual(core.ExitCode.state_conflict, rc2);
    try std.testing.expectEqualStrings(
        "{\"ok\":false,\"schema_version\":2,\"command\":\"restore\",\"op_id\":\"op_999\",\"dry_run\":true,\"error\":{\"code\":\"DIRTY_WORKTREE\",\"message\":\"dirty\",\"retryable\":false,\"hint\":\"pass --snap-first\"},\"effects\":null,\"warnings\":[\"audit\"]}\n",
        out_w.buffered(),
    );

    out_w = .fixed(&out_buf);
    const rc3 = emitError(&out_w, &err_w, false, .usage_or_config, "rm", "FORCE_FLAG_REMOVED", "removed", false, "use --discard-unexported");
    try std.testing.expectEqual(core.ExitCode.usage_or_config, rc3);
    try std.testing.expectEqual(@as(usize, 0), out_w.buffered().len);
    try std.testing.expect(std.mem.indexOf(u8, err_w.buffered(), "FORCE_FLAG_REMOVED") != null);
    try std.testing.expect(std.mem.indexOf(u8, err_w.buffered(), "hint: use --discard-unexported") != null);

    out_w = .fixed(&out_buf);
    const rc4 = emitErrorDry(&out_w, &err_w, true, .state_conflict, "restore", true, "DIRTY_WORKTREE", "dirty", false, "pass --snap-first");
    try std.testing.expectEqual(core.ExitCode.state_conflict, rc4);
    try std.testing.expectEqualStrings(
        "{\"ok\":false,\"schema_version\":2,\"command\":\"restore\",\"op_id\":null,\"dry_run\":true,\"error\":{\"code\":\"DIRTY_WORKTREE\",\"message\":\"dirty\",\"retryable\":false,\"hint\":\"pass --snap-first\"},\"effects\":null,\"warnings\":[]}\n",
        out_w.buffered(),
    );
}

test "invalid UTF-8 in data, error.message, warnings, and effects serializes as JSON strings with U+FFFD" {
    const gpa = std.testing.allocator;
    const bad = "\xff\xfeok";
    const bad_mixed = "a\xe2\x82\"b\n\xed\xa0\x80🚀";
    const expected_bad = "\xef\xbf\xbd\xef\xbf\xbdok";
    const expected_mixed = "a\xef\xbf\xbd\xef\xbf\xbd\"b\n\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd🚀";

    var builder: core.EffectsBuilder = .empty;
    defer builder.deinit(gpa);
    try builder.addRuntimePath(gpa, bad);
    try builder.addDegradation(gpa, .{ .code = "BAD", .message = bad });

    const Nested = struct {
        label: []const u8,
        mixed: []const u8,
        opt: ?[]const u8 = bad,
    };
    const warnings = [_][]const u8{bad};
    var out_buf: [2048]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&out_buf);
    const rc = emitSuccess(&out_w, true, "ls", "op_1", false, Nested{ .label = bad, .mixed = bad_mixed }, builder.build(), &warnings);
    try std.testing.expectEqual(core.ExitCode.ok, rc);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out_w.buffered(), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    const data_obj = obj.get("data").?.object;
    try std.testing.expectEqualStrings(expected_bad, data_obj.get("label").?.string);
    try std.testing.expectEqualStrings(expected_mixed, data_obj.get("mixed").?.string);
    try std.testing.expectEqualStrings(expected_bad, data_obj.get("opt").?.string);
    try std.testing.expectEqualStrings(expected_bad, obj.get("warnings").?.array.items[0].string);
    const eff_obj = obj.get("effects").?.object;
    try std.testing.expectEqualStrings(expected_bad, eff_obj.get("runtime_paths").?.array.items[0].string);
    try std.testing.expectEqualStrings(expected_bad, eff_obj.get("degradations").?.array.items[0].object.get("message").?.string);

    // Also verify error.message + warnings + hint on error envelope.
    var err_buf: [256]u8 = undefined;
    var err_w: std.Io.Writer = .fixed(&err_buf);
    out_w = .fixed(&out_buf);
    const rc_err = emitErrorWithOp(&out_w, &err_w, true, .general_error, "snap", null, true, "BAD_UTF8", bad, false, bad, &warnings);
    try std.testing.expectEqual(core.ExitCode.general_error, rc_err);

    var parsed_err = try std.json.parseFromSlice(std.json.Value, gpa, out_w.buffered(), .{});
    defer parsed_err.deinit();
    const err_root = parsed_err.value.object;
    try std.testing.expectEqual(true, err_root.get("dry_run").?.bool);
    try std.testing.expectEqualStrings(expected_bad, err_root.get("error").?.object.get("message").?.string);
    try std.testing.expectEqualStrings(expected_bad, err_root.get("error").?.object.get("hint").?.string);
    try std.testing.expectEqualStrings(expected_bad, err_root.get("warnings").?.array.items[0].string);
}
