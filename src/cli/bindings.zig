//! Runtime binding materialization, loopback port probing, shared path normalization,
//! live-`repo_store` relocation, env merging, and JSON serialization helpers for MetaFS workspaces.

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
/// with `reuse_address = false`.
pub fn probeLoopbackPort(io: Io, port: u16) PortProbeStatus {
    const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(port) };
    var server = addr.listen(io, .{ .reuse_address = false }) catch |err| switch (err) {
        error.AddressInUse => return .in_use,
        else => return .probe_error,
    };
    server.deinit(io);
    return if (store.isLoopbackPortFree(port)) .free else .in_use;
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
        if (st != .free) {
            const detail = if (st == .in_use) "is already in use" else "loopback probe failed";
            const msg = try std.fmt.allocPrint(allocator, "binding port '{s}' ({d}) {s}", .{ p.name, p.value, detail });
            errdefer allocator.free(msg);
            try warnings.append(allocator, msg);
        }
    }
    return .{ .statuses = statuses, .warnings = try warnings.toOwnedSlice(allocator) };
}

pub const BindingsJsonView = struct {
    frozen: *const core.FrozenBindings,
    probes: []const PortProbeStatus,

    pub fn jsonStringify(self: BindingsJsonView, jws: anytype) !void {
        const f = self.frozen;
        try jws.beginObject();
        inline for (.{
            .{ "slot", f.slot },
            .{ "namespace", f.namespace },
            .{ "port_pool", f.port_pool },
            .{ "port_base", f.port_base },
            .{ "runtime_dir", f.runtime_dir },
            .{ "bindings_file", f.bindings_file },
            .{ "env_file", f.env_file },
        }) |pair| {
            try jws.objectField(pair[0]);
            try jws.write(pair[1]);
        }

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

        inline for (.{ .{ "env", f.env }, .{ "slots", f.slots } }) |kv_sec| {
            try jws.objectField(kv_sec[0]);
            try jws.beginObject();
            for (kv_sec[1]) |kv| {
                try jws.objectField(kv.key);
                try jws.write(kv.value);
            }
            try jws.endObject();
        }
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

pub fn normalizeSharedBindings(
    allocator: std.mem.Allocator,
    io: Io,
    host_root_path: []const u8,
    spec: *const core.BindingsConfig,
) !NormalizedShared {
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

    for (spec.shared.map.keys(), spec.shared.map.values()) |name, scfg| {
        const resolved = if (Dir.path.isAbsolute(scfg.path))
            try Dir.path.resolve(allocator, &.{scfg.path})
        else
            try Dir.path.resolve(allocator, &.{ host_root_path, scfg.path });

        const final_path = commands.realPathOwned(allocator, io, resolved) catch |err| blk: {
            const msg = try std.fmt.allocPrint(allocator, "binding shared '{s}' path '{s}' could not be canonicalized ({s}); keeping resolved path", .{ name, resolved, @errorName(err) });
            errdefer allocator.free(msg);
            warnings.append(allocator, msg) catch {
                allocator.free(resolved);
                return error.OutOfMemory;
            };
            break :blk resolved;
        };
        if (final_path.ptr != resolved.ptr) allocator.free(resolved);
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
    return .{ .items = items_owned, .warnings = try warnings.toOwnedSlice(allocator) };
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
    for (entries) |e| if (std.mem.eql(u8, e.key, key)) return true;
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
        if (!isReservedBindingKey(e.key)) try entries.append(allocator, e);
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

    try entries.appendSlice(allocator, &.{
        .{ .key = "METAFS_SLOT", .value = slot_s },
        .{ .key = "METAFS_NAMESPACE", .value = frozen.namespace },
        .{ .key = "METAFS_PORT_BASE", .value = base_s },
        .{ .key = "METAFS_PORT_STRIDE", .value = stride_s },
        .{ .key = "METAFS_BINDINGS_FILE", .value = frozen.bindings_file },
        .{ .key = "METAFS_ENV_FILE", .value = frozen.env_file },
    });

    for (frozen.slots) |kv| {
        const env_key = try core.formatSlotEnvKey(allocator, kv.key);
        errdefer allocator.free(env_key);
        try owned.append(allocator, env_key);
        if (!containsEnvKey(entries.items, env_key)) {
            try entries.append(allocator, .{ .key = env_key, .value = kv.value });
        }
    }

    for (frozen.env) |e| {
        const skip_reason: ?[]const u8 = if (!core.bindings.isValidEnvKey(e.key))
            "invalid POSIX key name"
        else if (isProtectedUserEnvKey(e.key))
            "protected key or prefix (METAFS_*/GIT_*/PATH)"
        else if (containsEnvKey(base_entries, e.key))
            "already set by metafs base env or git-shim"
        else
            null;
        if (skip_reason) |reason| {
            const msg = try std.fmt.allocPrint(allocator, "skipped binding env '{s}': {s}", .{ e.key, reason });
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
    return .{ .entries = entries_owned, .owned_values = owned_vals, .warnings = try warnings.toOwnedSlice(allocator) };
}

fn ensureDirMode0755(io: Io, path: []const u8) !void {
    try Dir.cwd().createDirPath(io, path);
    var d = try Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
    defer d.close(io);
    d.setPermissions(io, .fromMode(0o755)) catch {};
}

fn writeAtomicReadOnlyFile(allocator: std.mem.Allocator, io: Io, dir_path: []const u8, file_name: []const u8, contents: []const u8) !void {
    const tmp_name = try std.fmt.allocPrint(allocator, ".{s}.tmp.{d}.{d}", .{ file_name, std.c.getpid(), tmp_file_counter.fetchAdd(1, .monotonic) });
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

pub fn materializeRuntimeBindings(
    allocator: std.mem.Allocator,
    io: Io,
    runtime_root: []const u8,
    frozen: *const core.FrozenBindings,
) !MaterializedBindings {
    try ensureDirMode0755(io, frozen.runtime_dir);
    commands.writeMetadataNeverIndex(allocator, io, runtime_root);
    for (frozen.dirs) |d| try ensureDirMode0755(io, d.path);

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
    return .{ .probes = probes_owned, .warnings = try warnings.toOwnedSlice(allocator) };
}

pub fn cleanupRuntimeNodeDir(allocator: std.mem.Allocator, io: Io, repo_store: []const u8, node_id: []const u8) void {
    const rt_root = store.projectRuntimeRoot(allocator, repo_store) catch return;
    defer allocator.free(rt_root);
    const canon_rt_root = commands.realPathOwned(allocator, io, rt_root) catch return;
    defer allocator.free(canon_rt_root);
    cow.removeSubtree(canon_rt_root, node_id) catch {};
}

// ---------------------------------------------------------------------------
// Live `repo_store` / `host_root` path derivation across `mv <repo>`
// ---------------------------------------------------------------------------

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

fn trimSlash(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') : (end -= 1) {}
    return p[0..end];
}

pub fn hostRootFromRepoStore(repo_store: []const u8) []const u8 {
    const trimmed = trimSlash(repo_store);
    return if (std.mem.eql(u8, Dir.path.basename(trimmed), ".metafs"))
        (Dir.path.dirname(trimmed) orelse "")
    else
        "";
}

pub fn repoStoreFromFrozenRuntimeDir(node_id: []const u8, runtime_dir: []const u8) []const u8 {
    const trimmed = trimSlash(runtime_dir);
    if (!std.mem.eql(u8, Dir.path.basename(trimmed), node_id)) return "";
    const rt_parent = Dir.path.dirname(trimmed) orelse return "";
    if (!std.mem.eql(u8, Dir.path.basename(rt_parent), "runtime")) return "";
    return Dir.path.dirname(rt_parent) orelse "";
}

fn isPathTokenBoundary(ch: u8, is_lead: bool) bool {
    return switch (ch) {
        '/', ' ', '\t', '\n', '\r', '"', '\'', '`', ',', ';', ':', '=', '|', '&', '?', '#' => true,
        '(', '[', '{', '<', '@' => is_lead,
        ')', ']', '}', '>' => !is_lead,
        else => false,
    };
}

fn matchPathRootAt(value: []const u8, pos: usize, raw_old: []const u8, raw_new: []const u8) ?struct { old_len: usize, new_p: []const u8 } {
    const old_p = trimSlash(raw_old);
    const new_p = trimSlash(raw_new);
    if (old_p.len <= 1 or new_p.len == 0 or std.mem.eql(u8, old_p, new_p)) return null;
    if (pos > 0 and !isPathTokenBoundary(value[pos - 1], true)) return null;
    if (!std.mem.startsWith(u8, value[pos..], old_p)) return null;
    if (pos + old_p.len < value.len and !isPathTokenBoundary(value[pos + old_p.len], false)) return null;
    return .{ .old_len = old_p.len, .new_p = new_p };
}

pub fn replaceRepoPrefixesOwned(
    allocator: std.mem.Allocator,
    value: []const u8,
    old_repo_store: []const u8,
    new_repo_store: []const u8,
    old_host_root: []const u8,
    new_host_root: []const u8,
) ![]u8 {
    const store_first = old_repo_store.len >= old_host_root.len;
    const p1 = if (store_first) .{ old_repo_store, new_repo_store } else .{ old_host_root, new_host_root };
    const p2 = if (store_first) .{ old_host_root, new_host_root } else .{ old_repo_store, new_repo_store };

    var out: ?std.ArrayList(u8) = null;
    errdefer if (out) |*buf| buf.deinit(allocator);
    var last_emit: usize = 0;
    var pos: usize = 0;
    while (pos < value.len) {
        if (matchPathRootAt(value, pos, p1[0], p1[1]) orelse matchPathRootAt(value, pos, p2[0], p2[1])) |m| {
            if (out == null) out = .empty;
            try out.?.appendSlice(allocator, value[last_emit..pos]);
            try out.?.appendSlice(allocator, m.new_p);
            pos += m.old_len;
            last_emit = pos;
        } else pos += 1;
    }
    if (out) |*buf| {
        try buf.appendSlice(allocator, value[last_emit..]);
        return buf.toOwnedSlice(allocator);
    }
    return allocator.dupe(u8, value);
}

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
            const replaced = try replaceRepoPrefixesOwned(allocator, s, old_repo_store, new_repo_store, old_host_root, new_host_root);
            if (!std.mem.eql(u8, replaced, s)) {
                val.* = .{ .string = replaced };
                return true;
            }
            allocator.free(replaced);
            return false;
        },
        .array => |*arr| {
            var changed = false;
            for (arr.items) |*elem| if (try relocateJsonValueStrings(allocator, elem, old_repo_store, new_repo_store, old_host_root, new_host_root)) {
                changed = true;
            };
            return changed;
        },
        .object => |*obj| {
            var changed = false;
            var it = obj.iterator();
            while (it.next()) |entry| if (try relocateJsonValueStrings(allocator, entry.value_ptr, old_repo_store, new_repo_store, old_host_root, new_host_root)) {
                changed = true;
            };
            return changed;
        },
        else => return false,
    }
}

pub fn rebindFrozenBindingsForRepoStore(
    allocator: std.mem.Allocator,
    repo_store: []const u8,
    node_id: []const u8,
    frozen_in: *const core.FrozenBindings,
) !ReboundFrozenBindings {
    const new_rt = try store.projectNodeRuntimeDir(allocator, repo_store, node_id);
    if (std.mem.eql(u8, frozen_in.runtime_dir, new_rt)) {
        allocator.free(new_rt);
        return .{ .relocated = false, .frozen = frozen_in.* };
    }
    errdefer allocator.free(new_rt);

    const new_bf = try store.projectNodeBindingsJsonPath(allocator, repo_store, node_id);
    errdefer allocator.free(new_bf);
    const new_ef = try store.projectNodeBindingsEnvPath(allocator, repo_store, node_id);
    errdefer allocator.free(new_ef);

    const old_store = repoStoreFromFrozenRuntimeDir(node_id, frozen_in.runtime_dir);
    const old_host = hostRootFromRepoStore(old_store);
    const new_host = hostRootFromRepoStore(repo_store);

    var new_dirs = try allocator.alloc(core.FrozenDir, frozen_in.dirs.len);
    var dirs_built: usize = 0;
    errdefer {
        for (new_dirs[0..dirs_built]) |d| allocator.free(d.path);
        allocator.free(new_dirs);
    }
    for (frozen_in.dirs, 0..) |d, idx| {
        new_dirs[idx] = .{ .name = d.name, .path = try Dir.path.join(allocator, &.{ new_rt, d.name }) };
        dirs_built += 1;
    }

    var new_shared = try allocator.alloc(core.FrozenShared, frozen_in.shared.len);
    var shared_built: usize = 0;
    errdefer {
        for (new_shared[0..shared_built]) |s| allocator.free(s.path);
        allocator.free(new_shared);
    }
    for (frozen_in.shared, 0..) |s, idx| {
        new_shared[idx] = .{ .name = s.name, .path = try replaceRepoPrefixesOwned(allocator, s.path, old_store, repo_store, old_host, new_host), .mode = s.mode };
        shared_built += 1;
    }

    const relocateKvSlice = struct {
        fn run(comptime T: type, alloc: std.mem.Allocator, src: []const T, o_st: []const u8, n_st: []const u8, o_ho: []const u8, n_ho: []const u8) ![]T {
            var out = try alloc.alloc(T, src.len);
            var built: usize = 0;
            errdefer {
                for (out[0..built]) |it| alloc.free(it.value);
                alloc.free(out);
            }
            for (src, 0..) |it, idx| {
                out[idx] = .{ .key = it.key, .value = try replaceRepoPrefixesOwned(alloc, it.value, o_st, n_st, o_ho, n_ho) };
                built += 1;
            }
            return out;
        }
    }.run;

    const new_env = try relocateKvSlice(core.FrozenEnv, allocator, frozen_in.env, old_store, repo_store, old_host, new_host);
    errdefer {
        for (new_env) |e| allocator.free(e.value);
        allocator.free(new_env);
    }
    const new_slots = try relocateKvSlice(core.FrozenSlotKv, allocator, frozen_in.slots, old_store, repo_store, old_host, new_host);

    var updated = frozen_in.*;
    updated.runtime_dir = new_rt;
    updated.bindings_file = new_bf;
    updated.env_file = new_ef;
    updated.dirs = new_dirs;
    updated.shared = new_shared;
    updated.env = new_env;
    updated.slots = new_slots;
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

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "probeLoopbackPort and probePorts detect IPv4 and IPv6 [::1] listeners" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var server = try addr.listen(io, .{ .reuse_address = false });
    const bound_port = server.socket.address.ip4.port;
    try std.testing.expectEqual(PortProbeStatus.in_use, probeLoopbackPort(io, bound_port));
    server.deinit(io);
    try std.testing.expectEqual(PortProbeStatus.free, probeLoopbackPort(io, bound_port));

    const posix = std.posix;
    const rc = posix.system.socket(posix.AF.INET6, posix.SOCK.STREAM, 0);
    if (posix.errno(rc) == .SUCCESS) {
        const fd: posix.fd_t = @intCast(rc);
        defer _ = posix.system.close(fd);
        const opt_v6only: ?u32 = if (builtin.os.tag.isDarwin()) 27 else if (builtin.os.tag == .linux) 26 else null;
        if (opt_v6only) |opt| {
            const one: c_int = 1;
            _ = posix.system.setsockopt(fd, posix.IPPROTO.IPV6, opt, @ptrCast(&one), @sizeOf(c_int));
        }
        var in6 = [_]u8{0} ** 16;
        in6[15] = 1;
        var a6: posix.sockaddr.in6 = .{ .port = 0, .flowinfo = 0, .addr = in6, .scope_id = 0 };
        if (posix.errno(posix.system.bind(fd, @ptrCast(&a6), @sizeOf(posix.sockaddr.in6))) == .SUCCESS and
            posix.errno(posix.system.listen(fd, 1)) == .SUCCESS)
        {
            var len: posix.socklen_t = @sizeOf(posix.sockaddr.in6);
            if (posix.errno(posix.system.getsockname(fd, @ptrCast(&a6), &len)) == .SUCCESS) {
                const ports = [_]core.FrozenPort{.{ .name = "web6", .value = std.mem.bigToNative(u16, a6.port) }};
                var probed = try probePorts(gpa, io, &ports);
                defer probed.deinit(gpa);
                try std.testing.expectEqual(PortProbeStatus.in_use, probed.statuses[0]);
            }
        }
    }
}

test "mergeBindingsEnv, materializeRuntimeBindings, and live mv relocation" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var path_arena = std.heap.ArenaAllocator.init(gpa);
    defer path_arena.deinit();
    const pa = path_arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", pa);
    const old_repo = try Dir.path.join(pa, &.{ root_path, "repo_orig" });
    const old_sibling = try std.fmt.allocPrint(pa, "{s}_other", .{old_repo});
    const new_repo = try Dir.path.join(pa, &.{ root_path, "repo_moved" });
    const old_store = try Dir.path.join(pa, &.{ old_repo, ".metafs" });
    const new_store = try Dir.path.join(pa, &.{ new_repo, ".metafs" });
    const old_rt_root = try Dir.path.join(pa, &.{ old_store, "runtime" });
    const old_rt_dir = try Dir.path.join(pa, &.{ old_rt_root, "ws_mv1" });
    const old_bj = try Dir.path.join(pa, &.{ old_rt_dir, "bindings.json" });
    const old_be = try Dir.path.join(pa, &.{ old_rt_dir, "bindings.env" });
    const old_work = try Dir.path.join(pa, &.{ old_store, "nodes", "ws_mv1", "work" });
    const new_work = try Dir.path.join(pa, &.{ new_store, "nodes", "ws_mv1", "work" });
    const sub_pg = try Dir.path.join(pa, &.{ old_rt_dir, "pg_data" });
    const old_sock = try std.fmt.allocPrint(pa, "unix://{s}/app.sock", .{old_work});
    const new_sock = try std.fmt.allocPrint(pa, "unix://{s}/app.sock", .{new_work});

    const dirs = [_]core.FrozenDir{.{ .name = "pg_data", .path = sub_pg }};
    const shared = [_]core.FrozenShared{
        .{ .name = "in_repo", .path = old_repo, .mode = "ro" },
        .{ .name = "external", .path = "/opt/shared_assets", .mode = "ro" },
    };
    const env_in = [_]core.FrozenEnv{
        .{ .key = "SOCK_URI", .value = old_sock },
        .{ .key = "GIT_DIR", .value = "/evil" },
    };
    const slots_in = [_]core.FrozenSlotKv{
        .{ .key = "sock", .value = old_sock },
        .{ .key = "sibling", .value = old_sibling },
    };
    const frozen_orig: core.FrozenBindings = .{
        .slot = 2,
        .namespace = "ws_2",
        .port_pool = .{ .base = 24000, .stride = 8 },
        .port_base = 24016,
        .runtime_dir = old_rt_dir,
        .bindings_file = old_bj,
        .env_file = old_be,
        .dirs = &dirs,
        .shared = &shared,
        .env = &env_in,
        .slots = &slots_in,
    };

    try Dir.cwd().createDirPath(io, old_work);
    var mat0 = try materializeRuntimeBindings(gpa, io, old_rt_root, &frozen_orig);
    defer mat0.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), mat0.warnings.len);

    try Dir.renameAbsolute(old_repo, new_repo, io);

    const rv_before = core.rv.snapshot();
    var rebound = try refreshBindingsForRelocatedRepo(gpa, io, new_store, "ws_mv1", &frozen_orig);
    defer rebound.deinit(gpa);
    try std.testing.expect(rebound.relocated);
    try core.rv.expectHitSince(rv_before, .bindings_relocate_mv);

    try std.testing.expectEqualStrings(new_sock, rebound.frozen.slots[0].value);
    try std.testing.expectEqualStrings(old_sibling, rebound.frozen.slots[1].value);
    try std.testing.expectEqualStrings(new_repo, rebound.frozen.shared[0].path);
    try std.testing.expectEqualStrings("/opt/shared_assets", rebound.frozen.shared[1].path);

    const bj_stat = try Dir.cwd().statFile(io, rebound.frozen.bindings_file, .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), bj_stat.permissions.toMode() & 0o777);
    const bj_bytes = try Dir.cwd().readFileAlloc(io, rebound.frozen.bindings_file, gpa, .limited(64 * 1024));
    defer gpa.free(bj_bytes);
    try std.testing.expect(std.mem.indexOf(u8, bj_bytes, new_sock) != null);
    try std.testing.expect(std.mem.indexOf(u8, bj_bytes, old_store) == null);
}
