//! Runtime binding materialization, loopback port probing, shared path normalization,
//! env merging, and JSON serialization helpers for MetaFS workspaces.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const exec_env = @import("exec_env.zig");
const commands = @import("commands.zig");

const Io = std.Io;
const Dir = Io.Dir;

var tmp_file_counter: std.atomic.Value(u64) = .init(0);

pub const PortProbeStatus = enum {
    free,
    in_use,
    probe_error,

    pub fn asString(self: PortProbeStatus) []const u8 {
        return @tagName(self);
    }
};

/// Probes loopback TCP bind availability on BOTH IPv4 `127.0.0.1:<port>` AND IPv6 `[::1]:<port>`
/// with `reuse_address = false`. Treats IPv6-disabled kernels (`EAFNOSUPPORT`/`EADDRNOTAVAIL`)
/// as non-blocking when IPv4 succeeded.
pub fn probeLoopbackPort(io: Io, port: u16) PortProbeStatus {
    const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(port) };
    var server = addr.listen(io, .{ .reuse_address = false }) catch |err| switch (err) {
        error.AddressInUse => return .in_use,
        else => return .probe_error,
    };
    server.deinit(io);
    if (!store.isLoopbackPortFree(port)) return .in_use;
    return .free;
}

pub const ProbedPorts = struct {
    statuses: []PortProbeStatus,
    warnings: [][]u8,

    pub fn deinit(self: *ProbedPorts, allocator: std.mem.Allocator) void {
        allocator.free(self.statuses);
        for (self.warnings) |w| allocator.free(w);
        allocator.free(self.warnings);
        self.* = undefined;
    }
};

pub fn probePorts(
    allocator: std.mem.Allocator,
    io: Io,
    ports: []const core.FrozenPort,
) !ProbedPorts {
    const statuses = try allocator.alloc(PortProbeStatus, ports.len);
    errdefer allocator.free(statuses);
    var warnings: std.ArrayList([]u8) = .empty;
    errdefer {
        for (warnings.items) |w| allocator.free(w);
        warnings.deinit(allocator);
    }
    for (ports, 0..) |p, idx| {
        const st = probeLoopbackPort(io, p.value);
        statuses[idx] = st;
        switch (st) {
            .free => {},
            .in_use => {
                const msg = try std.fmt.allocPrint(allocator, "binding port '{s}' ({d}) is already in use", .{ p.name, p.value });
                errdefer allocator.free(msg);
                try warnings.append(allocator, msg);
            },
            .probe_error => {
                const msg = try std.fmt.allocPrint(allocator, "binding port '{s}' ({d}) loopback probe failed", .{ p.name, p.value });
                errdefer allocator.free(msg);
                try warnings.append(allocator, msg);
            },
        }
    }
    return .{
        .statuses = statuses,
        .warnings = try warnings.toOwnedSlice(allocator),
    };
}

pub const BindingsJsonView = struct {
    frozen: *const core.FrozenBindings,
    probes: []const PortProbeStatus,

    pub fn jsonStringify(self: BindingsJsonView, jws: anytype) !void {
        const f = self.frozen;
        try jws.beginObject();
        try jws.objectField("slot");
        try jws.write(f.slot);
        try jws.objectField("namespace");
        try jws.write(f.namespace);
        try jws.objectField("port_pool");
        try jws.write(f.port_pool);
        try jws.objectField("port_base");
        try jws.write(f.port_base);
        try jws.objectField("runtime_dir");
        try jws.write(f.runtime_dir);
        try jws.objectField("bindings_file");
        try jws.write(f.bindings_file);
        try jws.objectField("env_file");
        try jws.write(f.env_file);

        try jws.objectField("ports");
        try jws.beginObject();
        for (f.ports, 0..) |p, idx| {
            try jws.objectField(p.name);
            try jws.beginObject();
            try jws.objectField("value");
            try jws.write(p.value);
            try jws.objectField("probe");
            const st: PortProbeStatus = if (idx < self.probes.len) self.probes[idx] else .probe_error;
            try jws.write(st.asString());
            try jws.endObject();
        }
        try jws.endObject();

        try jws.objectField("dirs");
        try jws.beginObject();
        for (f.dirs) |d| {
            try jws.objectField(d.name);
            try jws.write(d.path);
        }
        try jws.endObject();

        try jws.objectField("shared");
        try jws.beginObject();
        for (f.shared) |s| {
            try jws.objectField(s.name);
            try jws.beginObject();
            try jws.objectField("path");
            try jws.write(s.path);
            try jws.objectField("mode");
            try jws.write(s.mode);
            try jws.endObject();
        }
        try jws.endObject();

        try jws.objectField("env");
        try jws.beginObject();
        for (f.env) |e| {
            try jws.objectField(e.key);
            try jws.write(e.value);
        }
        try jws.endObject();

        try jws.objectField("slots");
        try jws.beginObject();
        for (f.slots) |kv| {
            try jws.objectField(kv.key);
            try jws.write(kv.value);
        }
        try jws.endObject();

        try jws.endObject();
    }
};

pub const NormalizedShared = struct {
    items: []core.ResolvedSharedInput,
    warnings: [][]u8,

    pub fn deinit(self: *NormalizedShared, allocator: std.mem.Allocator) void {
        for (self.items) |it| {
            allocator.free(it.name);
            allocator.free(it.path);
            allocator.free(it.mode);
        }
        allocator.free(self.items);
        for (self.warnings) |w| allocator.free(w);
        allocator.free(self.warnings);
        self.* = undefined;
    }
};

/// Resolves relative shared paths against `host_root_path`, normalizes lexically via
/// `Dir.path.resolve`, and canonicalizes existing paths (warning if missing/unresolvable).
pub fn normalizeSharedBindings(
    allocator: std.mem.Allocator,
    io: Io,
    host_root_path: []const u8,
    spec: *const core.BindingsConfig,
) !NormalizedShared {
    const keys = spec.shared.map.keys();
    const vals = spec.shared.map.values();
    var items: std.ArrayList(core.ResolvedSharedInput) = .empty;
    errdefer {
        for (items.items) |it| {
            allocator.free(it.name);
            allocator.free(it.path);
            allocator.free(it.mode);
        }
        items.deinit(allocator);
    }
    var warnings: std.ArrayList([]u8) = .empty;
    errdefer {
        for (warnings.items) |w| allocator.free(w);
        warnings.deinit(allocator);
    }

    for (keys, vals) |name, scfg| {
        const resolved = if (Dir.path.isAbsolute(scfg.path))
            try Dir.path.resolve(allocator, &.{scfg.path})
        else
            try Dir.path.resolve(allocator, &.{ host_root_path, scfg.path });

        const final_path = commands.realPathOwned(allocator, io, resolved) catch |err| blk: {
            const msg = try std.fmt.allocPrint(
                allocator,
                "binding shared '{s}' path '{s}' could not be canonicalized ({s}); keeping resolved path",
                .{ name, resolved, @errorName(err) },
            );
            errdefer allocator.free(msg);
            warnings.append(allocator, msg) catch {
                allocator.free(resolved);
                return error.OutOfMemory;
            };
            break :blk resolved;
        };
        if (final_path.ptr != resolved.ptr) {
            allocator.free(resolved);
        }
        errdefer allocator.free(final_path);

        const name_dup = try allocator.dupe(u8, name);
        errdefer allocator.free(name_dup);
        const mode_dup = try allocator.dupe(u8, scfg.mode);
        errdefer allocator.free(mode_dup);
        try items.append(allocator, .{ .name = name_dup, .path = final_path, .mode = mode_dup });
    }

    const items_owned = try items.toOwnedSlice(allocator);
    errdefer {
        for (items_owned) |it| {
            allocator.free(it.name);
            allocator.free(it.path);
            allocator.free(it.mode);
        }
        allocator.free(items_owned);
    }
    return .{
        .items = items_owned,
        .warnings = try warnings.toOwnedSlice(allocator),
    };
}

fn isReservedBindingKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "METAFS_SLOT") or
        std.mem.eql(u8, key, "METAFS_NAMESPACE") or
        std.mem.eql(u8, key, "METAFS_PORT_BASE") or
        std.mem.eql(u8, key, "METAFS_PORT_STRIDE") or
        std.mem.eql(u8, key, "METAFS_BINDINGS_FILE") or
        std.mem.eql(u8, key, "METAFS_ENV_FILE");
}

pub fn isProtectedUserEnvKey(key: []const u8) bool {
    return std.mem.startsWith(u8, key, "METAFS_") or
        std.mem.startsWith(u8, key, "GIT_") or
        std.mem.eql(u8, key, "PATH");
}

fn containsEnvKey(entries: []const core.EnvEntry, key: []const u8) bool {
    for (entries) |e| {
        if (std.mem.eql(u8, e.key, key)) return true;
    }
    return false;
}

pub const MergedBindingsEnv = struct {
    entries: []core.EnvEntry,
    owned_values: [][]u8,
    warnings: [][]u8,

    pub fn deinit(self: *MergedBindingsEnv, allocator: std.mem.Allocator) void {
        for (self.owned_values) |v| allocator.free(v);
        allocator.free(self.owned_values);
        allocator.free(self.entries);
        for (self.warnings) |w| allocator.free(w);
        allocator.free(self.warnings);
        self.* = undefined;
    }
};

/// Injects the 6 `METAFS_*` binding vars (authoritative) and appends non-protected,
/// non-conflicting user `bindings.env` entries, emitting explicit warnings for any skipped key.
pub fn mergeBindingsEnv(
    allocator: std.mem.Allocator,
    base_entries: []const core.EnvEntry,
    frozen: *const core.FrozenBindings,
) !MergedBindingsEnv {
    var owned: std.ArrayList([]u8) = .empty;
    errdefer {
        for (owned.items) |v| allocator.free(v);
        owned.deinit(allocator);
    }
    var entries: std.ArrayList(core.EnvEntry) = .empty;
    errdefer entries.deinit(allocator);
    var warnings: std.ArrayList([]u8) = .empty;
    errdefer {
        for (warnings.items) |w| allocator.free(w);
        warnings.deinit(allocator);
    }

    for (base_entries) |e| {
        if (isReservedBindingKey(e.key)) continue;
        try entries.append(allocator, e);
    }

    const slot_s = try std.fmt.allocPrint(allocator, "{d}", .{frozen.slot});
    errdefer allocator.free(slot_s);
    try owned.append(allocator, slot_s);

    const base_s = try std.fmt.allocPrint(allocator, "{d}", .{frozen.port_base});
    errdefer allocator.free(base_s);
    try owned.append(allocator, base_s);

    const stride_s = try std.fmt.allocPrint(allocator, "{d}", .{frozen.port_pool.stride});
    errdefer allocator.free(stride_s);
    try owned.append(allocator, stride_s);

    try entries.append(allocator, .{ .key = "METAFS_SLOT", .value = slot_s });
    try entries.append(allocator, .{ .key = "METAFS_NAMESPACE", .value = frozen.namespace });
    try entries.append(allocator, .{ .key = "METAFS_PORT_BASE", .value = base_s });
    try entries.append(allocator, .{ .key = "METAFS_PORT_STRIDE", .value = stride_s });
    try entries.append(allocator, .{ .key = "METAFS_BINDINGS_FILE", .value = frozen.bindings_file });
    try entries.append(allocator, .{ .key = "METAFS_ENV_FILE", .value = frozen.env_file });

    for (frozen.slots) |kv| {
        const env_key = try core.formatSlotEnvKey(allocator, kv.key);
        errdefer allocator.free(env_key);
        try owned.append(allocator, env_key);
        if (!containsEnvKey(entries.items, env_key)) {
            try entries.append(allocator, .{ .key = env_key, .value = kv.value });
        }
    }

    for (frozen.env) |e| {
        if (!core.bindings.isValidEnvKey(e.key)) {
            const msg = try std.fmt.allocPrint(allocator, "skipped binding env '{s}': invalid POSIX key name", .{e.key});
            errdefer allocator.free(msg);
            try warnings.append(allocator, msg);
            continue;
        }
        if (isProtectedUserEnvKey(e.key)) {
            const msg = try std.fmt.allocPrint(allocator, "skipped binding env '{s}': protected key or prefix (METAFS_*/GIT_*/PATH)", .{e.key});
            errdefer allocator.free(msg);
            try warnings.append(allocator, msg);
            continue;
        }
        if (containsEnvKey(base_entries, e.key)) {
            const msg = try std.fmt.allocPrint(allocator, "skipped binding env '{s}': already set by metafs base env or git-shim", .{e.key});
            errdefer allocator.free(msg);
            try warnings.append(allocator, msg);
            continue;
        }
        try entries.append(allocator, .{ .key = e.key, .value = e.value });
    }

    const entries_owned = try entries.toOwnedSlice(allocator);
    errdefer allocator.free(entries_owned);
    const owned_vals = try owned.toOwnedSlice(allocator);
    errdefer {
        for (owned_vals) |v| allocator.free(v);
        allocator.free(owned_vals);
    }
    return .{
        .entries = entries_owned,
        .owned_values = owned_vals,
        .warnings = try warnings.toOwnedSlice(allocator),
    };
}

fn ensureDirMode0755(io: Io, path: []const u8) !void {
    try Dir.cwd().createDirPath(io, path);
    // `.iterate = true` avoids Zig 0.16 opening with O_PATH on Linux, which makes fchmod() fail with EBADF.
    var d = try Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
    defer d.close(io);
    d.setPermissions(io, .fromMode(0o755)) catch {};
}

fn writeMetadataNeverIndexBestEffort(allocator: std.mem.Allocator, io: Io, runtime_root: []const u8) void {
    if (builtin.os.tag != .macos) return;
    const p = Dir.path.join(allocator, &.{ runtime_root, ".metadata_never_index" }) catch return;
    defer allocator.free(p);
    var f = Dir.cwd().createFile(io, p, .{ .truncate = false }) catch return;
    f.close(io);
}

fn fileMatchesContentAndMode0444(
    allocator: std.mem.Allocator,
    io: Io,
    path: []const u8,
    expected: []const u8,
) bool {
    const st = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    if (st.kind != .file) return false;
    if ((st.permissions.toMode() & 0o777) != 0o444) return false;
    if (st.size != expected.len) return false;
    const actual = Dir.cwd().readFileAlloc(io, path, allocator, .limited(expected.len + 1)) catch return false;
    defer allocator.free(actual);
    return std.mem.eql(u8, actual, expected);
}

fn writeAtomicReadOnlyFile(
    allocator: std.mem.Allocator,
    io: Io,
    dir_path: []const u8,
    file_name: []const u8,
    contents: []const u8,
) !void {
    const pid = std.c.getpid();
    const seq = tmp_file_counter.fetchAdd(1, .monotonic);
    const tmp_name = try std.fmt.allocPrint(allocator, ".{s}.tmp.{d}.{d}", .{ file_name, pid, seq });
    defer allocator.free(tmp_name);
    const tmp_path = try Dir.path.join(allocator, &.{ dir_path, tmp_name });
    defer allocator.free(tmp_path);
    const final_path = try Dir.path.join(allocator, &.{ dir_path, file_name });
    defer allocator.free(final_path);

    var f = try Dir.cwd().createFile(io, tmp_path, .{ .truncate = true, .permissions = .fromMode(0o600) });
    errdefer Dir.cwd().deleteFile(io, tmp_path) catch {};
    {
        defer f.close(io);
        try f.writeStreamingAll(io, contents);
        try f.setPermissions(io, .fromMode(0o444));
    }
    try Dir.renameAbsolute(tmp_path, final_path, io);
}

pub const MaterializedBindings = struct {
    probes: []PortProbeStatus,
    warnings: [][]u8,

    pub fn deinit(self: *MaterializedBindings, allocator: std.mem.Allocator) void {
        allocator.free(self.probes);
        for (self.warnings) |w| allocator.free(w);
        allocator.free(self.warnings);
        self.* = undefined;
    }
};

/// Creates `runtime_dir` (0o755) and declared `dirs[i]`, writes `.metadata_never_index`
/// in `runtime_root` on macOS, probes declared ports, and atomically writes read-only (0o444)
/// `bindings.json` and `bindings.env`.
pub fn materializeRuntimeBindings(
    allocator: std.mem.Allocator,
    io: Io,
    runtime_root: []const u8,
    frozen: *const core.FrozenBindings,
) !MaterializedBindings {
    try ensureDirMode0755(io, frozen.runtime_dir);
    writeMetadataNeverIndexBestEffort(allocator, io, runtime_root);

    for (frozen.dirs) |d| {
        try ensureDirMode0755(io, d.path);
    }

    var probed = try probePorts(allocator, io, frozen.ports);
    errdefer probed.deinit(allocator);

    var warnings: std.ArrayList([]u8) = .empty;
    errdefer {
        for (warnings.items) |w| allocator.free(w);
        warnings.deinit(allocator);
    }
    for (probed.warnings) |pw| {
        const dup = try allocator.dupe(u8, pw);
        errdefer allocator.free(dup);
        try warnings.append(allocator, dup);
    }

    const view: BindingsJsonView = .{ .frozen = frozen, .probes = probed.statuses };
    const json_bytes = try std.json.Stringify.valueAlloc(allocator, view, .{ .whitespace = .indent_2 });
    defer allocator.free(json_bytes);
    const json_with_nl = try std.fmt.allocPrint(allocator, "{s}\n", .{json_bytes});
    defer allocator.free(json_with_nl);

    var env_plan = try mergeBindingsEnv(allocator, &.{}, frozen);
    defer env_plan.deinit(allocator);
    for (env_plan.warnings) |ew| {
        const dup = try allocator.dupe(u8, ew);
        errdefer allocator.free(dup);
        try warnings.append(allocator, dup);
    }
    const env_bytes = try exec_env.formatEnv(allocator, env_plan.entries, .dotenv);
    defer allocator.free(env_bytes);

    try writeAtomicReadOnlyFile(allocator, io, frozen.runtime_dir, "bindings.json", json_with_nl);
    try writeAtomicReadOnlyFile(allocator, io, frozen.runtime_dir, "bindings.env", env_bytes);

    const probes_owned = try allocator.dupe(PortProbeStatus, probed.statuses);
    errdefer allocator.free(probes_owned);
    probed.deinit(allocator);

    return .{
        .probes = probes_owned,
        .warnings = try warnings.toOwnedSlice(allocator),
    };
}

pub fn cleanupRuntimeNodeDir(
    allocator: std.mem.Allocator,
    io: Io,
    repo_store: []const u8,
    node_id: []const u8,
) void {
    const rt_root = store.projectRuntimeRoot(allocator, repo_store) catch return;
    defer allocator.free(rt_root);
    const canon_rt_root = commands.realPathOwned(allocator, io, rt_root) catch return;
    defer allocator.free(canon_rt_root);
    cow.removeSubtree(canon_rt_root, node_id) catch {};
}

pub const ReboundFrozenBindings = struct {
    relocated: bool,
    frozen: core.FrozenBindings,
    owned_runtime_dir: ?[]u8 = null,
    owned_bindings_file: ?[]u8 = null,
    owned_env_file: ?[]u8 = null,
    owned_dirs: ?[]core.FrozenDir = null,
    owned_shared: ?[]core.FrozenShared = null,
    owned_env: ?[]core.FrozenEnv = null,
    owned_slots: ?[]core.FrozenSlotKv = null,

    pub fn deinit(self: *ReboundFrozenBindings, allocator: std.mem.Allocator) void {
        if (self.owned_runtime_dir) |p| allocator.free(p);
        if (self.owned_bindings_file) |p| allocator.free(p);
        if (self.owned_env_file) |p| allocator.free(p);
        if (self.owned_dirs) |dirs| {
            for (dirs) |d| allocator.free(d.path);
            allocator.free(dirs);
        }
        if (self.owned_shared) |shared| {
            for (shared) |s| allocator.free(s.path);
            allocator.free(shared);
        }
        if (self.owned_env) |entries| {
            for (entries) |e| allocator.free(e.value);
            allocator.free(entries);
        }
        if (self.owned_slots) |slots| {
            for (slots) |kv| allocator.free(kv.value);
            allocator.free(slots);
        }
        self.* = undefined;
    }
};

fn trimTrailingSlashesForPrefix(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') : (end -= 1) {}
    return p[0..end];
}

fn isValidPathPrefixLead(value: []const u8, pos: usize) bool {
    if (pos == 0) return true;
    return switch (value[pos - 1]) {
        '/', ' ', '\t', '\n', '\r', '"', '\'', '`', ',', ';', ':', '=', '(', '[', '{', '<', '|', '&', '?', '#', '@' => true,
        else => false,
    };
}

fn isValidPathPrefixTrail(value: []const u8, end: usize) bool {
    if (end >= value.len) return true;
    return switch (value[end]) {
        '/', ' ', '\t', '\n', '\r', '"', '\'', '`', ',', ';', ':', '?', '#', '&', '=', ')', ']', '}', '>', '|' => true,
        else => false,
    };
}

const BoundedPrefixMatch = struct {
    old_len: usize,
    new_prefix: []const u8,
};

fn matchBoundedPrefixAt(
    value: []const u8,
    pos: usize,
    raw_old: []const u8,
    raw_new: []const u8,
) ?BoundedPrefixMatch {
    const old_p = trimTrailingSlashesForPrefix(raw_old);
    const new_p = trimTrailingSlashesForPrefix(raw_new);
    if (old_p.len <= 1 or new_p.len == 0) return null;
    if (std.mem.eql(u8, old_p, new_p)) return null;
    if (!isValidPathPrefixLead(value, pos)) return null;
    if (!std.mem.startsWith(u8, value[pos..], old_p)) return null;
    if (!isValidPathPrefixTrail(value, pos + old_p.len)) return null;
    return .{ .old_len = old_p.len, .new_prefix = new_p };
}

fn replacePrefixOwned(
    allocator: std.mem.Allocator,
    value: []const u8,
    old_prefix: []const u8,
    new_prefix: []const u8,
) !?[]u8 {
    var out: ?std.ArrayList(u8) = null;
    errdefer if (out) |*buf| buf.deinit(allocator);

    var last_emit: usize = 0;
    var pos: usize = 0;
    while (pos < value.len) {
        if (matchBoundedPrefixAt(value, pos, old_prefix, new_prefix)) |m| {
            if (out == null) out = .empty;
            try out.?.appendSlice(allocator, value[last_emit..pos]);
            try out.?.appendSlice(allocator, m.new_prefix);
            pos += m.old_len;
            last_emit = pos;
        } else {
            pos += 1;
        }
    }
    if (out) |*buf| {
        try buf.appendSlice(allocator, value[last_emit..]);
        return try buf.toOwnedSlice(allocator);
    }
    return null;
}

/// Replaces all path-bounded leading and embedded occurrences of `old_repo_store` and
/// `old_host_root` inside `value` (such as `unix://${work_dir}/app.sock` or `--flag=${work_dir}/x`)
/// without corrupting sibling prefixes like `/tmp/repo_orig_other`.
pub fn replaceRepoPrefixesOwned(
    allocator: std.mem.Allocator,
    value: []const u8,
    old_repo_store: []const u8,
    new_repo_store: []const u8,
    old_host_root: []const u8,
    new_host_root: []const u8,
) ![]u8 {
    const store_first = old_repo_store.len >= old_host_root.len;
    const first_old = if (store_first) old_repo_store else old_host_root;
    const first_new = if (store_first) new_repo_store else new_host_root;
    const second_old = if (store_first) old_host_root else old_repo_store;
    const second_new = if (store_first) new_host_root else new_repo_store;

    var out: ?std.ArrayList(u8) = null;
    errdefer if (out) |*buf| buf.deinit(allocator);

    var last_emit: usize = 0;
    var pos: usize = 0;
    while (pos < value.len) {
        const matched = matchBoundedPrefixAt(value, pos, first_old, first_new) orelse
            matchBoundedPrefixAt(value, pos, second_old, second_new);
        if (matched) |m| {
            if (out == null) out = .empty;
            try out.?.appendSlice(allocator, value[last_emit..pos]);
            try out.?.appendSlice(allocator, m.new_prefix);
            pos += m.old_len;
            last_emit = pos;
        } else {
            pos += 1;
        }
    }
    if (out) |*buf| {
        try buf.appendSlice(allocator, value[last_emit..]);
        return try buf.toOwnedSlice(allocator);
    }
    return allocator.dupe(u8, value);
}

pub const OldRepoPrefixes = struct {
    old_repo_store: []const u8,
    old_host_root: []const u8,
};

/// Derives `(old_repo_store, old_host_root)` slices (borrowed from `frozen_runtime_dir`)
/// for a workspace created before a repository move.
pub fn deriveOldRepoPrefixes(
    allocator: std.mem.Allocator,
    node_id: []const u8,
    frozen_runtime_dir: []const u8,
) !OldRepoPrefixes {
    const rt_suffix = try std.fmt.allocPrint(allocator, "/runtime/{s}", .{node_id});
    defer allocator.free(rt_suffix);
    const old_repo_store: []const u8 = if (std.mem.endsWith(u8, frozen_runtime_dir, rt_suffix))
        frozen_runtime_dir[0 .. frozen_runtime_dir.len - rt_suffix.len]
    else
        "";
    const metafs_suffix = "/.metafs";
    const old_host_root: []const u8 = if (std.mem.endsWith(u8, old_repo_store, metafs_suffix))
        old_repo_store[0 .. old_repo_store.len - metafs_suffix.len]
    else
        "";
    return .{
        .old_repo_store = old_repo_store,
        .old_host_root = old_host_root,
    };
}

/// Recursively relocates repo prefixes inside all string leaves of `val` using `allocator`.
/// Returns `true` iff at least one string leaf was updated.
pub fn relocateJsonValueStrings(
    allocator: std.mem.Allocator,
    val: *std.json.Value,
    old_repo_store: []const u8,
    new_repo_store: []const u8,
    old_host_root: []const u8,
    new_host_root: []const u8,
) !bool {
    switch (val.*) {
        .string => |s| {
            const replaced = try replaceRepoPrefixesOwned(
                allocator,
                s,
                old_repo_store,
                new_repo_store,
                old_host_root,
                new_host_root,
            );
            if (!std.mem.eql(u8, replaced, s)) {
                val.* = .{ .string = replaced };
                return true;
            }
            allocator.free(replaced);
            return false;
        },
        .array => |*arr| {
            var changed = false;
            for (arr.items) |*elem| {
                if (try relocateJsonValueStrings(allocator, elem, old_repo_store, new_repo_store, old_host_root, new_host_root)) {
                    changed = true;
                }
            }
            return changed;
        },
        .object => |*obj| {
            var changed = false;
            var it = obj.iterator();
            while (it.next()) |entry| {
                if (try relocateJsonValueStrings(allocator, entry.value_ptr, old_repo_store, new_repo_store, old_host_root, new_host_root)) {
                    changed = true;
                }
            }
            return changed;
        },
        else => return false,
    }
}

/// Recomputes absolute paths in `FrozenBindings` when a repository has moved (`mv /a/repo /b/repo`).
/// When `runtime_dir` already matches `repo_store`, returns `relocated = false` with zero extra copies.
pub fn rebindFrozenBindingsForRepoStore(
    allocator: std.mem.Allocator,
    repo_store: []const u8,
    node_id: []const u8,
    frozen_in: *const core.FrozenBindings,
) !ReboundFrozenBindings {
    const new_rt = try store.projectNodeRuntimeDir(allocator, repo_store, node_id);
    if (std.mem.eql(u8, frozen_in.runtime_dir, new_rt)) {
        allocator.free(new_rt);
        return .{
            .relocated = false,
            .frozen = frozen_in.*,
        };
    }
    errdefer allocator.free(new_rt);

    const new_bf = try store.projectNodeBindingsJsonPath(allocator, repo_store, node_id);
    errdefer allocator.free(new_bf);
    const new_ef = try store.projectNodeBindingsEnvPath(allocator, repo_store, node_id);
    errdefer allocator.free(new_ef);

    var new_dirs = try allocator.alloc(core.FrozenDir, frozen_in.dirs.len);
    var dirs_built: usize = 0;
    errdefer {
        for (new_dirs[0..dirs_built]) |d| allocator.free(d.path);
        allocator.free(new_dirs);
    }
    for (frozen_in.dirs, 0..) |d, idx| {
        new_dirs[idx] = .{
            .name = d.name,
            .path = try Dir.path.join(allocator, &.{ new_rt, d.name }),
        };
        dirs_built += 1;
    }

    const derived = try deriveOldRepoPrefixes(allocator, node_id, frozen_in.runtime_dir);
    const old_repo_store = derived.old_repo_store;
    const old_host_root = derived.old_host_root;
    const metafs_suffix = "/.metafs";
    const new_host_root: []const u8 = if (std.mem.endsWith(u8, repo_store, metafs_suffix))
        repo_store[0 .. repo_store.len - metafs_suffix.len]
    else
        "";

    var new_shared = try allocator.alloc(core.FrozenShared, frozen_in.shared.len);
    var shared_built: usize = 0;
    errdefer {
        for (new_shared[0..shared_built]) |s| allocator.free(s.path);
        allocator.free(new_shared);
    }
    for (frozen_in.shared, 0..) |s, idx| {
        new_shared[idx] = .{
            .name = s.name,
            .path = try replaceRepoPrefixesOwned(allocator, s.path, old_repo_store, repo_store, old_host_root, new_host_root),
            .mode = s.mode,
        };
        shared_built += 1;
    }

    var new_env = try allocator.alloc(core.FrozenEnv, frozen_in.env.len);
    var env_built: usize = 0;
    errdefer {
        for (new_env[0..env_built]) |e| allocator.free(e.value);
        allocator.free(new_env);
    }
    for (frozen_in.env, 0..) |e, idx| {
        new_env[idx] = .{
            .key = e.key,
            .value = try replaceRepoPrefixesOwned(allocator, e.value, old_repo_store, repo_store, old_host_root, new_host_root),
        };
        env_built += 1;
    }

    var new_slots = try allocator.alloc(core.FrozenSlotKv, frozen_in.slots.len);
    var slots_built: usize = 0;
    errdefer {
        for (new_slots[0..slots_built]) |kv| allocator.free(kv.value);
        allocator.free(new_slots);
    }
    for (frozen_in.slots, 0..) |kv, idx| {
        new_slots[idx] = .{
            .key = kv.key,
            .value = try replaceRepoPrefixesOwned(allocator, kv.value, old_repo_store, repo_store, old_host_root, new_host_root),
        };
        slots_built += 1;
    }

    var updated = frozen_in.*;
    updated.runtime_dir = new_rt;
    updated.bindings_file = new_bf;
    updated.env_file = new_ef;
    updated.dirs = new_dirs;
    updated.shared = new_shared;
    updated.env = new_env;
    updated.slots = new_slots;

    if (old_repo_store.len > 0 and
        !std.mem.eql(u8, old_repo_store, repo_store) and
        !std.mem.startsWith(u8, repo_store, old_repo_store))
    {
        std.debug.assert(!std.mem.startsWith(u8, new_rt, old_repo_store));
        std.debug.assert(!std.mem.startsWith(u8, new_bf, old_repo_store));
        std.debug.assert(!std.mem.startsWith(u8, new_ef, old_repo_store));
        for (new_dirs) |d| std.debug.assert(!std.mem.startsWith(u8, d.path, old_repo_store));
        for (new_shared) |s| std.debug.assert(!std.mem.startsWith(u8, s.path, old_repo_store));
    }
    core.rv.hit(.bindings_relocate_mv);

    return .{
        .relocated = true,
        .frozen = updated,
        .owned_runtime_dir = new_rt,
        .owned_bindings_file = new_bf,
        .owned_env_file = new_ef,
        .owned_dirs = new_dirs,
        .owned_shared = new_shared,
        .owned_env = new_env,
        .owned_slots = new_slots,
    };
}

/// Refreshes materialized `runtime_dir` / `bindings_file` / `env_file` / `dirs` / `env` / `slots`
/// paths on disk and returns the rebound `FrozenBindings` when a repository has been moved (`mv /a/repo /b/repo`).
pub fn refreshBindingsForRelocatedRepo(
    allocator: std.mem.Allocator,
    io: Io,
    repo_store: []const u8,
    node_id: []const u8,
    frozen_in: *const core.FrozenBindings,
) !ReboundFrozenBindings {
    var rebound = try rebindFrozenBindingsForRepoStore(allocator, repo_store, node_id, frozen_in);
    errdefer rebound.deinit(allocator);
    if (!rebound.relocated) return rebound;

    const rt_root = try store.projectRuntimeRoot(allocator, repo_store);
    defer allocator.free(rt_root);
    var mat = try materializeRuntimeBindings(allocator, io, rt_root, &rebound.frozen);
    mat.deinit(allocator);
    return rebound;
}

/// Best-effort atomic rewrite of existing `0444` `bindings.json` and `bindings.env` files
/// inside `frozen.runtime_dir` when a relocated repository is observed by read-only queries.
/// Never creates missing runtime directories and never fails the caller.
pub fn refreshExistingReboundBindingsBestEffort(
    allocator: std.mem.Allocator,
    io: Io,
    frozen: *const core.FrozenBindings,
    probes: []const PortProbeStatus,
) void {
    const dir_st = Dir.cwd().statFile(io, frozen.runtime_dir, .{ .follow_symlinks = false }) catch return;
    if (dir_st.kind != .directory) return;
    const bj_st = Dir.cwd().statFile(io, frozen.bindings_file, .{ .follow_symlinks = false }) catch return;
    if (bj_st.kind != .file) return;
    const be_st = Dir.cwd().statFile(io, frozen.env_file, .{ .follow_symlinks = false }) catch return;
    if (be_st.kind != .file) return;

    const view: BindingsJsonView = .{ .frozen = frozen, .probes = probes };
    const json_bytes = std.json.Stringify.valueAlloc(allocator, view, .{ .whitespace = .indent_2 }) catch return;
    defer allocator.free(json_bytes);
    const json_with_nl = std.fmt.allocPrint(allocator, "{s}\n", .{json_bytes}) catch return;
    defer allocator.free(json_with_nl);

    var env_plan = mergeBindingsEnv(allocator, &.{}, frozen) catch return;
    defer env_plan.deinit(allocator);
    const env_bytes = exec_env.formatEnv(allocator, env_plan.entries, .dotenv) catch return;
    defer allocator.free(env_bytes);

    if (!fileMatchesContentAndMode0444(allocator, io, frozen.bindings_file, json_with_nl)) {
        writeAtomicReadOnlyFile(allocator, io, frozen.runtime_dir, "bindings.json", json_with_nl) catch {};
    }
    if (!fileMatchesContentAndMode0444(allocator, io, frozen.env_file, env_bytes)) {
        writeAtomicReadOnlyFile(allocator, io, frozen.runtime_dir, "bindings.env", env_bytes) catch {};
    }
}

pub fn refreshExistingBindingsBestEffort(
    allocator: std.mem.Allocator,
    io: Io,
    repo_store: []const u8,
    node_id: []const u8,
    frozen_in: *const core.FrozenBindings,
) void {
    var rebound = rebindFrozenBindingsForRepoStore(allocator, repo_store, node_id, frozen_in) catch return;
    defer rebound.deinit(allocator);
    if (!rebound.relocated) return;

    const dir_st = Dir.cwd().statFile(io, rebound.frozen.runtime_dir, .{ .follow_symlinks = false }) catch return;
    if (dir_st.kind != .directory) return;

    var probed = probePorts(allocator, io, rebound.frozen.ports) catch return;
    defer probed.deinit(allocator);
    refreshExistingReboundBindingsBestEffort(allocator, io, &rebound.frozen, probed.statuses);
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "probeLoopbackPort detects free and in_use ports" {
    const io = std.testing.io;
    const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var server = try addr.listen(io, .{ .reuse_address = false });
    const bound_port = server.socket.address.ip4.port;

    try std.testing.expectEqual(PortProbeStatus.in_use, probeLoopbackPort(io, bound_port));
    server.deinit(io);
    try std.testing.expectEqual(PortProbeStatus.free, probeLoopbackPort(io, bound_port));
}

test "mergeBindingsEnv injects 6 METAFS vars and skips protected/conflicting user keys" {
    const gpa = std.testing.allocator;
    const base = [_]core.EnvEntry{
        .{ .key = "CCACHE_DIR", .value = "/cache/ccache" },
        .{ .key = "APP_CUSTOM", .value = "from-adapter" },
        .{ .key = "METAFS_SLOT", .value = "stale-value" },
    };
    const frozen_env = [_]core.FrozenEnv{
        .{ .key = "SAFE_VAR", .value = "ok" },
        .{ .key = "METAFS_EVIL", .value = "bad" },
        .{ .key = "GIT_DIR", .value = "/evil" },
        .{ .key = "PATH", .value = "/evil/bin" },
        .{ .key = "APP_CUSTOM", .value = "override-attempt" },
    };
    const frozen: core.FrozenBindings = .{
        .slot = 3,
        .namespace = "ws_3",
        .port_pool = .{ .base = 20000, .stride = 16 },
        .port_base = 20048,
        .runtime_dir = "/rt/n3",
        .bindings_file = "/rt/n3/bindings.json",
        .env_file = "/rt/n3/bindings.env",
        .env = &frozen_env,
    };

    var merged = try mergeBindingsEnv(gpa, &base, &frozen);
    defer merged.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 4), merged.warnings.len);
    // 2 kept base (CCACHE_DIR, APP_CUSTOM) + 6 METAFS_* + 1 allowed user (SAFE_VAR) = 9
    try std.testing.expectEqual(@as(usize, 9), merged.entries.len);

    var found_slot = false;
    var found_safe = false;
    var slot_count: usize = 0;
    for (merged.entries) |e| {
        if (std.mem.eql(u8, e.key, "METAFS_SLOT")) {
            slot_count += 1;
            found_slot = std.mem.eql(u8, e.value, "3");
        }
        if (std.mem.eql(u8, e.key, "SAFE_VAR")) {
            found_safe = std.mem.eql(u8, e.value, "ok");
        }
        if (std.mem.eql(u8, e.key, "APP_CUSTOM")) {
            try std.testing.expectEqualStrings("from-adapter", e.value);
        }
        try std.testing.expect(!std.mem.eql(u8, e.key, "METAFS_EVIL"));
        try std.testing.expect(!std.mem.eql(u8, e.key, "GIT_DIR"));
        try std.testing.expect(!std.mem.eql(u8, e.key, "PATH"));
    }
    try std.testing.expectEqual(@as(usize, 1), slot_count);
    try std.testing.expect(found_slot);
    try std.testing.expect(found_safe);
}

test "materializeRuntimeBindings creates 0o444 files, subdirs, and cleans up via cow.removeSubtree" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    const rt_root = try Dir.path.join(gpa, &.{ root_path, "runtime" });
    defer gpa.free(rt_root);
    const rt_dir = try Dir.path.join(gpa, &.{ rt_root, "n_test" });
    defer gpa.free(rt_dir);
    const sub_pg = try Dir.path.join(gpa, &.{ rt_dir, "pg_data" });
    defer gpa.free(sub_pg);
    const bj = try Dir.path.join(gpa, &.{ rt_dir, "bindings.json" });
    defer gpa.free(bj);
    const be = try Dir.path.join(gpa, &.{ rt_dir, "bindings.env" });
    defer gpa.free(be);

    // Reserve an ephemeral port so materialize observes in_use without failing.
    const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var server = try addr.listen(io, .{ .reuse_address = false });
    defer server.deinit(io);
    const busy_port = server.socket.address.ip4.port;

    const ports = [_]core.FrozenPort{.{ .name = "http", .value = busy_port }};
    const dirs = [_]core.FrozenDir{.{ .name = "pg_data", .path = sub_pg }};
    const shared = [_]core.FrozenShared{.{ .name = "fixtures", .path = root_path, .mode = "ro" }};
    const env_entries = [_]core.FrozenEnv{
        .{ .key = "APP_URL", .value = "http://127.0.0.1:1234/ws_0" },
        .{ .key = "GIT_CONFIG_GLOBAL", .value = "/bad" },
    };
    const frozen: core.FrozenBindings = .{
        .slot = 0,
        .namespace = "ws_0",
        .port_pool = .{ .base = 20000, .stride = 16 },
        .port_base = 20000,
        .runtime_dir = rt_dir,
        .bindings_file = bj,
        .env_file = be,
        .ports = &ports,
        .dirs = &dirs,
        .shared = &shared,
        .env = &env_entries,
    };

    var mat = try materializeRuntimeBindings(gpa, io, rt_root, &frozen);
    defer mat.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), mat.probes.len);
    try std.testing.expectEqual(PortProbeStatus.in_use, mat.probes[0]);
    try std.testing.expectEqual(@as(usize, 2), mat.warnings.len);

    // Verify 0o444 file permissions and readable contents.
    const bj_stat = try Dir.cwd().statFile(io, bj, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), bj_stat.permissions.toMode() & 0o777);
    const be_stat = try Dir.cwd().statFile(io, be, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), be_stat.permissions.toMode() & 0o777);

    const bj_bytes = try Dir.cwd().readFileAlloc(io, bj, gpa, .limited(64 * 1024));
    defer gpa.free(bj_bytes);
    var parsed_bj = try std.json.parseFromSlice(std.json.Value, gpa, bj_bytes, .{});
    defer parsed_bj.deinit();
    try std.testing.expectEqualStrings("in_use", parsed_bj.value.object.get("ports").?.object.get("http").?.object.get("probe").?.string);

    const be_bytes = try Dir.cwd().readFileAlloc(io, be, gpa, .limited(64 * 1024));
    defer gpa.free(be_bytes);
    try std.testing.expect(std.mem.indexOf(u8, be_bytes, "METAFS_SLOT=0\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, be_bytes, "APP_URL=http://127.0.0.1:1234/ws_0\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, be_bytes, "GIT_CONFIG_GLOBAL") == null);

    // Verify FD-anchored removal cleans 0o444 files inside 0o755 runtime_dir.
    try cow.removeSubtree(rt_root, "n_test");
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, rt_dir, .{}));
}

test "NodeEffectiveConfig ArrayHashMap round-trip encode/decode preserves bindings_spec and bindings_frozen" {
    const gpa = std.testing.allocator;

    const cfg_json =
        \\{
        \\  "version": 1,
        \\  "bindings": {
        \\    "port_pool": { "base": 22000, "stride": 8 },
        \\    "ports": ["api"],
        \\    "dirs": ["data"],
        \\    "shared": { "seed": { "path": "seed_dir", "mode": "rw" } },
        \\    "env": { "API_PORT": "${ports.api}" }
        \\  }
        \\}
    ;
    var parsed_cfg = try core.parseConfig(gpa, cfg_json);
    defer parsed_cfg.deinit();

    var eval = try core.evaluateBindings(gpa, &parsed_cfg.value.bindings.?, .{
        .slot = 1,
        .ws_name = "w1",
        .node_id = "n1",
        .work_dir = "/w1",
        .runtime_dir = "/rt/n1",
        .bindings_file = "/rt/n1/bindings.json",
        .env_file = "/rt/n1/bindings.env",
    });
    defer eval.deinit(gpa);

    const encoded = try exec_env.encodeNodeEffectiveConfig(gpa, .{
        .schema_version = 1,
        .git_shim = "off",
        .bindings_spec = parsed_cfg.value.bindings,
        .bindings_frozen = eval.frozen,
    });
    defer gpa.free(encoded);

    var decoded = (try exec_env.decodeNodeEffectiveConfig(gpa, encoded)).?;
    defer decoded.deinit();

    try std.testing.expect(decoded.value.bindings_spec != null);
    try std.testing.expect(decoded.value.bindings_frozen != null);
    const spec = decoded.value.bindings_spec.?;
    try std.testing.expectEqual(@as(u16, 22000), spec.port_pool.base);
    try std.testing.expectEqual(@as(u16, 8), spec.port_pool.stride);
    try std.testing.expectEqualStrings("api", spec.ports[0]);
    try std.testing.expectEqualStrings("rw", spec.shared.map.get("seed").?.mode);
    try std.testing.expectEqualStrings("${ports.api}", spec.env.map.get("API_PORT").?);

    const fr = decoded.value.bindings_frozen.?;
    try std.testing.expectEqual(@as(i64, 1), fr.slot);
    try std.testing.expectEqual(@as(u16, 22008), fr.port_base);
    try std.testing.expectEqualStrings("22008", fr.env[0].value);
}

test "rebindFrozenBindingsForRepoStore rewrites runtime_dir, dirs, in-repo shared, env, and slots while keeping external shared paths" {
    const gpa = std.testing.allocator;
    const dirs = [_]core.FrozenDir{.{ .name = "pg_data", .path = "/old/repo/.metafs/runtime/ws_1/pg_data" }};
    const shared = [_]core.FrozenShared{
        .{ .name = "in_repo", .path = "/old/repo/shared_fix", .mode = "ro" },
        .{ .name = "external", .path = "/opt/shared_assets", .mode = "ro" },
    };
    const env = [_]core.FrozenEnv{
        .{ .key = "RT_DIR", .value = "/old/repo/.metafs/runtime/ws_1" },
        .{ .key = "FIX_DIR", .value = "/old/repo/shared_fix" },
        .{ .key = "EXT_DIR", .value = "/opt/shared_assets" },
        .{ .key = "SIBLING", .value = "/old/repo2/keep" },
    };
    const slots = [_]core.FrozenSlotKv{
        .{ .key = "cache", .value = "/old/repo/cache_dir" },
    };
    const frozen_in: core.FrozenBindings = .{
        .slot = 0,
        .namespace = "ws_0",
        .port_pool = .{ .base = 24000, .stride = 8 },
        .port_base = 24000,
        .runtime_dir = "/old/repo/.metafs/runtime/ws_1",
        .bindings_file = "/old/repo/.metafs/runtime/ws_1/bindings.json",
        .env_file = "/old/repo/.metafs/runtime/ws_1/bindings.env",
        .ports = &.{},
        .dirs = &dirs,
        .shared = &shared,
        .env = &env,
        .slots = &slots,
    };

    var rebound = try rebindFrozenBindingsForRepoStore(gpa, "/new/moved/.metafs", "ws_1", &frozen_in);
    defer rebound.deinit(gpa);

    try std.testing.expect(rebound.relocated);
    try std.testing.expectEqualStrings("/new/moved/.metafs/runtime/ws_1", rebound.frozen.runtime_dir);
    try std.testing.expectEqualStrings("/new/moved/.metafs/runtime/ws_1/pg_data", rebound.frozen.dirs[0].path);
    try std.testing.expectEqualStrings("/new/moved/shared_fix", rebound.frozen.shared[0].path);
    try std.testing.expectEqualStrings("/opt/shared_assets", rebound.frozen.shared[1].path);
    try std.testing.expectEqualStrings("/new/moved/.metafs/runtime/ws_1", rebound.frozen.env[0].value);
    try std.testing.expectEqualStrings("/new/moved/shared_fix", rebound.frozen.env[1].value);
    try std.testing.expectEqualStrings("/opt/shared_assets", rebound.frozen.env[2].value);
    try std.testing.expectEqualStrings("/old/repo2/keep", rebound.frozen.env[3].value);
    try std.testing.expectEqualStrings("/new/moved/cache_dir", rebound.frozen.slots[0].value);
}

test "replaceRepoPrefixesOwned, relocateJsonValueStrings, and refreshBindingsForRelocatedRepo relocate URI substrings, preserve sibling paths, and rewrite 0444 bindings files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    const old_repo = try Dir.path.join(gpa, &.{ root_path, "repo_orig" });
    defer gpa.free(old_repo);
    const old_sibling = try std.fmt.allocPrint(gpa, "{s}_other", .{old_repo});
    defer gpa.free(old_sibling);
    const new_repo = try Dir.path.join(gpa, &.{ root_path, "repo_moved" });
    defer gpa.free(new_repo);

    const old_store = try Dir.path.join(gpa, &.{ old_repo, ".metafs" });
    defer gpa.free(old_store);
    const new_store = try Dir.path.join(gpa, &.{ new_repo, ".metafs" });
    defer gpa.free(new_store);

    const old_rt_root = try Dir.path.join(gpa, &.{ old_store, "runtime" });
    defer gpa.free(old_rt_root);
    const old_rt_dir = try Dir.path.join(gpa, &.{ old_rt_root, "ws_mv1" });
    defer gpa.free(old_rt_dir);
    const old_bj = try Dir.path.join(gpa, &.{ old_rt_dir, "bindings.json" });
    defer gpa.free(old_bj);
    const old_be = try Dir.path.join(gpa, &.{ old_rt_dir, "bindings.env" });
    defer gpa.free(old_be);
    const old_work = try Dir.path.join(gpa, &.{ old_store, "nodes", "ws_mv1", "work" });
    defer gpa.free(old_work);
    const new_work = try Dir.path.join(gpa, &.{ new_store, "nodes", "ws_mv1", "work" });
    defer gpa.free(new_work);

    const old_sock = try std.fmt.allocPrint(gpa, "unix://{s}/app.sock", .{old_work});
    defer gpa.free(old_sock);
    const new_sock = try std.fmt.allocPrint(gpa, "unix://{s}/app.sock", .{new_work});
    defer gpa.free(new_sock);
    const old_flags = try std.fmt.allocPrint(gpa, "--sock={s}/app.sock --keep={s}/x --root=\"{s}\"", .{ old_work, old_sibling, old_repo });
    defer gpa.free(old_flags);
    const new_flags = try std.fmt.allocPrint(gpa, "--sock={s}/app.sock --keep={s}/x --root=\"{s}\"", .{ new_work, old_sibling, new_repo });
    defer gpa.free(new_flags);

    const env_in = [_]core.FrozenEnv{
        .{ .key = "SOCK_URI", .value = old_sock },
        .{ .key = "APP_FLAGS", .value = old_flags },
    };
    const slots_in = [_]core.FrozenSlotKv{
        .{ .key = "sock", .value = old_sock },
        .{ .key = "sibling", .value = old_sibling },
    };
    const frozen_orig: core.FrozenBindings = .{
        .slot = 0,
        .namespace = "ws_0",
        .port_pool = .{ .base = 24000, .stride = 8 },
        .port_base = 24000,
        .runtime_dir = old_rt_dir,
        .bindings_file = old_bj,
        .env_file = old_be,
        .env = &env_in,
        .slots = &slots_in,
    };

    try Dir.cwd().createDirPath(io, old_work);
    var mat0 = try materializeRuntimeBindings(gpa, io, old_rt_root, &frozen_orig);
    mat0.deinit(gpa);

    // Move repo_orig -> repo_moved on disk (keeping 0444 bindings.json & bindings.env in place).
    try Dir.renameAbsolute(old_repo, new_repo, io);

    const rv_before = core.rv.snapshot();
    var rebound = try refreshBindingsForRelocatedRepo(gpa, io, new_store, "ws_mv1", &frozen_orig);
    defer rebound.deinit(gpa);
    try std.testing.expect(rebound.relocated);
    try core.rv.expectHitSince(rv_before, .bindings_relocate_mv);

    try std.testing.expectEqualStrings(new_sock, rebound.frozen.slots[0].value);
    try std.testing.expectEqualStrings(old_sibling, rebound.frozen.slots[1].value);
    try std.testing.expectEqualStrings(new_sock, rebound.frozen.env[0].value);
    try std.testing.expectEqualStrings(new_flags, rebound.frozen.env[1].value);

    // Verify 0444 bindings.json ($METAFS_BINDINGS_FILE) and bindings.env on disk contain relocated paths and zero old_repo occurrences.
    const bj_stat = try Dir.cwd().statFile(io, rebound.frozen.bindings_file, .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), bj_stat.permissions.toMode() & 0o777);
    const be_stat = try Dir.cwd().statFile(io, rebound.frozen.env_file, .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), be_stat.permissions.toMode() & 0o777);

    const bj_bytes = try Dir.cwd().readFileAlloc(io, rebound.frozen.bindings_file, gpa, .limited(64 * 1024));
    defer gpa.free(bj_bytes);
    try std.testing.expect(std.mem.indexOf(u8, bj_bytes, new_sock) != null);
    try std.testing.expect(std.mem.indexOf(u8, bj_bytes, old_sibling) != null);
    try std.testing.expect(std.mem.indexOf(u8, bj_bytes, old_store) == null);

    const be_bytes = try Dir.cwd().readFileAlloc(io, rebound.frozen.env_file, gpa, .limited(64 * 1024));
    defer gpa.free(be_bytes);
    try std.testing.expect(std.mem.indexOf(u8, be_bytes, new_sock) != null);
    try std.testing.expect(std.mem.indexOf(u8, be_bytes, old_store) == null);

    // Verify JSON slot_values_json relocation helper preserves sibling paths while rewriting URI substrings.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const raw_slots_json = try std.fmt.allocPrint(
        gpa,
        "{{\"sock\":\"{s}\",\"sibling\":\"{s}/keep\"}}",
        .{ old_sock, old_sibling },
    );
    defer gpa.free(raw_slots_json);
    var parsed_slots = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), raw_slots_json, .{});
    const changed = try relocateJsonValueStrings(arena.allocator(), &parsed_slots, old_store, new_store, old_repo, new_repo);
    try std.testing.expect(changed);
    try std.testing.expectEqualStrings(new_sock, parsed_slots.object.get("sock").?.string);
    const want_sib = try std.fmt.allocPrint(gpa, "{s}/keep", .{old_sibling});
    defer gpa.free(want_sib);
    try std.testing.expectEqualStrings(want_sib, parsed_slots.object.get("sibling").?.string);
}

test "probePorts detects IPv6 [::1] IPV6_V6ONLY listener as in_use" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const posix = std.posix;

    const rc = posix.system.socket(posix.AF.INET6, posix.SOCK.STREAM, 0);
    if (posix.errno(rc) != .SUCCESS) return;
    const fd: posix.fd_t = @intCast(rc);
    defer _ = posix.system.close(fd);

    const opt_v6only: ?u32 = if (builtin.os.tag.isDarwin()) 27 else if (builtin.os.tag == .linux) 26 else null;
    if (opt_v6only) |opt| {
        const one: c_int = 1;
        _ = posix.system.setsockopt(fd, posix.IPPROTO.IPV6, opt, @ptrCast(&one), @sizeOf(c_int));
    }
    var in6 = [_]u8{0} ** 16;
    in6[15] = 1;
    var addr: posix.sockaddr.in6 = .{ .port = 0, .flowinfo = 0, .addr = in6, .scope_id = 0 };
    if (posix.errno(posix.system.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in6))) != .SUCCESS) return;
    if (posix.errno(posix.system.listen(fd, 1)) != .SUCCESS) return;
    var len: posix.socklen_t = @sizeOf(posix.sockaddr.in6);
    if (posix.errno(posix.system.getsockname(fd, @ptrCast(&addr), &len)) != .SUCCESS) return;
    const v6_port = std.mem.bigToNative(u16, addr.port);

    const ports = [_]core.FrozenPort{.{ .name = "web6", .value = v6_port }};
    var probed = try probePorts(gpa, io, &ports);
    defer probed.deinit(gpa);
    try std.testing.expectEqual(PortProbeStatus.in_use, probed.statuses[0]);
    try std.testing.expectEqual(@as(usize, 1), probed.warnings.len);
}
