//! Pure host-global resource ledger (`~/.metafs/resources.db`), optional host
//! pool config (`~/.metafs/resources.json`), `HostResourceLock`, and project-scoped
//! slot pool CRUD (`<repo>/.metafs/state.db`).
//!
//! Privacy invariant (`docs/RFC_LOCAL_STORAGE_AND_SLOTS.md` §1.2):
//! `resources.db` stores ONLY opaque `owner_token` strings and pure resource rows —
//! zero `repo_id`, `host_root_path`, repo name, or workspace `work_path`.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const sqlite = @import("sqlite.zig");

pub const Db = sqlite.Db;
pub const Error = sqlite.Error || error{SlotResourceExhausted};

pub const default_port_min: u16 = 20000;
pub const default_port_max: u16 = 29999;

/// Reserved internal `slot_key` for `bindings.ports` claims in `host_resource_allocations`.
/// Contains `:` which is rejected in user-declared slot identifiers (`isValidBindingName`),
/// guaranteeing zero collision with a user slot named `"ports"`.
pub const bindings_ports_slot_key: []const u8 = "bindings:ports";

pub const PortRangeConfig = struct {
    min: u16 = default_port_min,
    max: u16 = default_port_max,
};

pub const HostResourcesConfig = struct {
    port_range: PortRangeConfig = .{},
    pools: std.json.ArrayHashMap([]const core.SlotPoolItem) = .{},
};

pub fn parseHostResourcesConfig(
    allocator: std.mem.Allocator,
    json_bytes: []const u8,
) !std.json.Parsed(HostResourcesConfig) {
    var parsed = try std.json.parseFromSlice(HostResourcesConfig, allocator, json_bytes, .{
        .ignore_unknown_fields = false,
        .allocate = .alloc_always,
    });
    errdefer parsed.deinit();
    if (parsed.value.port_range.min < 1024 or parsed.value.port_range.min > parsed.value.port_range.max) {
        return error.InvalidInput;
    }
    const keys = parsed.value.pools.map.keys();
    const vals = parsed.value.pools.map.values();
    for (keys, vals) |k, items| {
        if (!core.bindings.isValidBindingName(k) or items.len == 0) return error.InvalidInput;
        for (items) |it| {
            switch (it) {
                .scalar => |s| if (s.len == 0) return error.InvalidInput,
                .map => |kvs| if (kvs.len == 0) return error.InvalidInput,
            }
        }
    }
    return parsed;
}

/// Exclusive OS `flock(LOCK_EX)` guard on `<res_locks_dir>/resources.lock`.
/// Lock hierarchy: `RepoNodeLock` -> `HostResourceLock` -> single DB `BEGIN IMMEDIATE`.
pub const HostResourceLock = struct {
    file: std.Io.File,
    io: std.Io,
    locked: bool,

    pub fn acquire(io: std.Io, locks_dir: []const u8) sqlite.Error!HostResourceLock {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const lock_path = std.fmt.bufPrint(&path_buf, "{s}/resources.lock", .{locks_dir}) catch {
            return error.InvalidInput;
        };

        std.Io.Dir.cwd().createDirPath(io, locks_dir) catch return error.IoFailed;
        const file = std.Io.Dir.cwd().createFile(io, lock_path, .{
            .truncate = false,
            .read = true,
        }) catch return error.IoFailed;
        errdefer file.close(io);

        file.lock(io, .exclusive) catch return error.LockFailed;
        return .{ .file = file, .io = io, .locked = true };
    }

    pub fn release(self: *HostResourceLock) void {
        if (!self.locked) return;
        self.file.unlock(self.io);
        self.file.close(self.io);
        self.locked = false;
    }
};

pub const HostAllocationRecord = struct {
    pool_name: []u8,
    item_key: []u8,
    value_json: []u8,
    owner_token: []u8,
    allocated_at_ms: i64,

    pub fn deinit(self: *HostAllocationRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.pool_name);
        allocator.free(self.item_key);
        allocator.free(self.value_json);
        allocator.free(self.owner_token);
    }
};

pub const ProjectAllocationRecord = struct {
    pool_name: []u8,
    item_key: []u8,
    value_json: []u8,
    node_id: []u8,
    allocated_at_ms: i64,

    pub fn deinit(self: *ProjectAllocationRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.pool_name);
        allocator.free(self.item_key);
        allocator.free(self.value_json);
        allocator.free(self.node_id);
    }
};

pub fn serializePoolItem(allocator: std.mem.Allocator, item: core.SlotPoolItem) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, item, .{});
}

/// Computes a deterministic, content-addressed `item_key` for `val_json`:
/// returns `val_json` directly when `<= 128` bytes, or `"sha256:<64hex>"` (71 bytes)
/// when `> 128` bytes so prepending/reordering items never shifts active keys.
pub fn computePoolItemKey(val_json: []const u8, sha_buf: *[71]u8) []const u8 {
    if (val_json.len <= 128) return val_json;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(val_json, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    @memcpy(sha_buf[0..7], "sha256:");
    @memcpy(sha_buf[7..71], &hex);
    return sha_buf[0..71];
}

fn isIpv4LoopbackPortFree(port: u16) bool {
    const posix = std.posix;
    const fd: posix.fd_t = while (true) {
        const rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
        switch (posix.errno(rc)) {
            .SUCCESS => break @intCast(rc),
            .INTR => continue,
            else => return true,
        }
    };
    defer _ = posix.system.close(fd);

    const addr_in: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
    };
    while (true) {
        switch (posix.errno(posix.system.bind(fd, @ptrCast(&addr_in), @sizeOf(posix.sockaddr.in)))) {
            .SUCCESS => return true,
            .INTR => continue,
            .ADDRINUSE, .ACCES => return false,
            else => return true,
        }
    }
}

fn isIpv6LoopbackPortFree(port: u16) bool {
    const posix = std.posix;
    const fd: posix.fd_t = while (true) {
        const rc = posix.system.socket(posix.AF.INET6, posix.SOCK.STREAM, 0);
        switch (posix.errno(rc)) {
            .SUCCESS => break @intCast(rc),
            .INTR => continue,
            else => return true, // AFNOSUPPORT / PROTONOSUPPORT on IPv6-disabled kernels
        }
    };
    defer _ = posix.system.close(fd);

    const v6only_opt: ?u32 = if (builtin.os.tag.isDarwin())
        27 // Darwin IPV6_V6ONLY (<netinet6/in6.h>)
    else if (builtin.os.tag == .linux)
        26 // Linux IPV6_V6ONLY
    else
        null;
    if (v6only_opt) |opt_v6only| {
        const one: c_int = 1;
        _ = posix.system.setsockopt(fd, posix.IPPROTO.IPV6, opt_v6only, @ptrCast(&one), @sizeOf(c_int));
    }

    var in6_addr = [_]u8{0} ** 16;
    in6_addr[15] = 1;
    const addr_in6: posix.sockaddr.in6 = .{
        .port = std.mem.nativeToBig(u16, port),
        .flowinfo = 0,
        .addr = in6_addr,
        .scope_id = 0,
    };
    while (true) {
        switch (posix.errno(posix.system.bind(fd, @ptrCast(&addr_in6), @sizeOf(posix.sockaddr.in6)))) {
            .SUCCESS => return true,
            .INTR => continue,
            .ADDRINUSE, .ACCES => return false,
            else => return true, // ADDRNOTAVAIL / NETUNREACH when ::1 is unconfigured
        }
    }
}

/// Probes loopback TCP availability on BOTH IPv4 `127.0.0.1:<port>` AND IPv6 `[::1]:<port>`
/// (without `SO_REUSEADDR`). Treats `EAFNOSUPPORT`/`EADDRNOTAVAIL` on IPv6-disabled kernels
/// as non-blocking while returning `false` if either family reports `EADDRINUSE` or `EACCES`.
pub fn isLoopbackPortFree(port: u16) bool {
    return isIpv4LoopbackPortFree(port) and isIpv6LoopbackPortFree(port);
}

fn parseStoredPoolItem(allocator: std.mem.Allocator, value_json: []const u8) !core.SlotPoolItem {
    var parsed = try std.json.parseFromSlice(core.SlotPoolItem, allocator, value_json, .{
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    switch (parsed.value) {
        .scalar => |s| return .{ .scalar = try allocator.dupe(u8, s) },
        .map => |kvs| {
            const out = try allocator.alloc(core.SlotKv, kvs.len);
            var initialized: usize = 0;
            errdefer {
                for (out[0..initialized]) |kv| {
                    allocator.free(kv.key);
                    allocator.free(kv.value);
                }
                allocator.free(out);
            }
            for (kvs, 0..) |kv, idx| {
                const k = try allocator.dupe(u8, kv.key);
                errdefer allocator.free(k);
                const v = try allocator.dupe(u8, kv.value);
                out[idx] = .{ .key = k, .value = v };
                initialized += 1;
            }
            return .{ .map = out };
        },
    }
}

pub fn freePoolItem(allocator: std.mem.Allocator, item: core.SlotPoolItem) void {
    switch (item) {
        .scalar => |s| allocator.free(s),
        .map => |kvs| {
            for (kvs) |kv| {
                allocator.free(kv.key);
                allocator.free(kv.value);
            }
            allocator.free(kvs);
        },
    }
}

fn validateOpaqueOwnerToken(owner_token: []const u8) Error!void {
    try core.rv.require(
        std.mem.indexOfScalar(u8, owner_token, '/') == null and
            std.mem.indexOfScalar(u8, owner_token, '\\') == null,
        "host_ledger_opaque_owner_token",
    );
}

fn validateOpaqueSlotKey(slot_key: []const u8) Error!void {
    try core.rv.require(
        std.mem.indexOfScalar(u8, slot_key, '/') == null and
            std.mem.indexOfScalar(u8, slot_key, '\\') == null,
        "host_ledger_opaque_slot_key",
    );
}

/// Claims `count` distinct TCP ports inside `[min_port, max_port]` from `host_resource_allocations`
/// under pool `"__ports__"` keyed by opaque `(owner_token, slot_key)`, skipping ports currently
/// bound on `127.0.0.1`. Call inside a `BEGIN IMMEDIATE` tx on `res_db`.
pub fn claimHostPorts(
    allocator: std.mem.Allocator,
    res_db: *Db,
    owner_token: []const u8,
    pool_name: []const u8,
    slot_key: []const u8,
    count: usize,
    min_port: u16,
    max_port: u16,
    now_ms: i64,
) Error![]u16 {
    return claimHostPortsWithOptions(allocator, res_db, owner_token, pool_name, slot_key, count, min_port, max_port, now_ms, true, &.{});
}

/// Claims `count` distinct TCP ports skipping both `host_resource_allocations`, OS-bound loopback
/// ports, and `exclude_ports` (e.g. project-scoped ports already assigned in `<repo>/.metafs/state.db`)
/// without recording any project metadata in `resources.db`.
pub fn claimHostPortsExcluding(
    allocator: std.mem.Allocator,
    res_db: *Db,
    owner_token: []const u8,
    pool_name: []const u8,
    slot_key: []const u8,
    count: usize,
    min_port: u16,
    max_port: u16,
    now_ms: i64,
    exclude_ports: []const u16,
) Error![]u16 {
    return claimHostPortsWithOptions(allocator, res_db, owner_token, pool_name, slot_key, count, min_port, max_port, now_ms, true, exclude_ports);
}

/// Claims `count` distinct TCP ports for deterministic `bindings.ports` (`port_pool`) where
/// loopback in-use conflicts are surfaced via post-allocation `probe: "in_use"` warnings.
pub fn claimHostPortsUnprobed(
    allocator: std.mem.Allocator,
    res_db: *Db,
    owner_token: []const u8,
    pool_name: []const u8,
    slot_key: []const u8,
    count: usize,
    min_port: u16,
    max_port: u16,
    now_ms: i64,
) Error![]u16 {
    return claimHostPortsWithOptions(allocator, res_db, owner_token, pool_name, slot_key, count, min_port, max_port, now_ms, false, &.{});
}

/// Claims `count` distinct TCP ports for deterministic `bindings.ports` (`port_pool`) without
/// loopback probing while excluding `exclude_ports` (e.g. project-scoped `kind: "port"` slots
/// already allocated in `<repo>/.metafs/state.db`).
pub fn claimHostPortsUnprobedExcluding(
    allocator: std.mem.Allocator,
    res_db: *Db,
    owner_token: []const u8,
    pool_name: []const u8,
    slot_key: []const u8,
    count: usize,
    min_port: u16,
    max_port: u16,
    now_ms: i64,
    exclude_ports: []const u16,
) Error![]u16 {
    return claimHostPortsWithOptions(allocator, res_db, owner_token, pool_name, slot_key, count, min_port, max_port, now_ms, false, exclude_ports);
}

fn claimHostPortsWithOptions(
    allocator: std.mem.Allocator,
    res_db: *Db,
    owner_token: []const u8,
    pool_name: []const u8,
    slot_key: []const u8,
    count: usize,
    min_port: u16,
    max_port: u16,
    now_ms: i64,
    probe_loopback: bool,
    exclude_ports: []const u16,
) Error![]u16 {
    if (count == 0) return try allocator.alloc(u16, 0);
    if (owner_token.len == 0 or slot_key.len == 0 or min_port > max_port) return error.InvalidInput;
    try validateOpaqueOwnerToken(owner_token);
    try validateOpaqueSlotKey(slot_key);

    // 1. Check existing claims for idempotent retry scoped to (pool_name, owner_token, slot_key).
    var existing: std.ArrayList(u16) = .empty;
    defer existing.deinit(allocator);
    {
        var stmt = try res_db.prepare(
            "SELECT item_key FROM host_resource_allocations WHERE pool_name = ? AND owner_token = ? AND slot_key = ? ORDER BY CAST(item_key AS INTEGER) ASC;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, pool_name);
        try stmt.bindText(2, owner_token);
        try stmt.bindText(3, slot_key);
        while (try stmt.step()) {
            const p = std.fmt.parseInt(u16, stmt.columnText(0), 10) catch continue;
            try existing.append(allocator, p);
        }
    }
    if (existing.items.len >= count) {
        return try allocator.dupe(u16, existing.items[0..count]);
    }

    // 2. Collect all currently allocated ports in `pool_name`.
    var used = std.AutoHashMap(u16, void).init(allocator);
    defer used.deinit();
    {
        var stmt = try res_db.prepare(
            "SELECT item_key FROM host_resource_allocations WHERE pool_name = ?;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, pool_name);
        while (try stmt.step()) {
            const p = std.fmt.parseInt(u16, stmt.columnText(0), 10) catch continue;
            try used.put(p, {});
        }
    }
    for (exclude_ports) |ep| {
        try used.put(ep, {});
    }

    var claimed: std.ArrayList(u16) = .empty;
    errdefer claimed.deinit(allocator);
    for (existing.items) |p| try claimed.append(allocator, p);

    var ins = try res_db.prepare(
        \\INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, slot_key, allocated_at_ms)
        \\VALUES (?, ?, ?, ?, ?, ?);
    );
    defer ins.deinit();

    var cur: u32 = min_port;
    while (claimed.items.len < count and cur <= max_port) : (cur += 1) {
        const port: u16 = @intCast(cur);
        if (used.contains(port)) continue;
        if (probe_loopback and !isLoopbackPortFree(port)) continue;
        var key_buf: [16]u8 = undefined;
        const key_str = std.fmt.bufPrint(&key_buf, "{d}", .{port}) catch return error.InvalidInput;
        var val_buf: [64]u8 = undefined;
        const val_json = std.fmt.bufPrint(&val_buf, "{{\"port\":{d}}}", .{port}) catch return error.InvalidInput;

        try ins.reset();
        try ins.clearBindings();
        try ins.bindText(1, pool_name);
        try ins.bindText(2, key_str);
        try ins.bindText(3, val_json);
        try ins.bindText(4, owner_token);
        try ins.bindText(5, slot_key);
        try ins.bindInt64(6, now_ms);
        try ins.execDone();

        try claimed.append(allocator, port);
        try used.put(port, {});
    }

    if (claimed.items.len < count) {
        return error.SlotResourceExhausted;
    }
    return try claimed.toOwnedSlice(allocator);
}

/// Claims a single exclusive item from `items` in `host_resource_allocations` for `(owner_token, slot_key)`.
/// Idempotent if `(owner_token, slot_key)` already owns an entry in `pool_name`. Call inside a `BEGIN IMMEDIATE` tx.
pub fn claimHostPoolItem(
    allocator: std.mem.Allocator,
    res_db: *Db,
    pool_name: []const u8,
    slot_key: []const u8,
    items: []const core.SlotPoolItem,
    owner_token: []const u8,
    now_ms: i64,
) Error!core.SlotPoolItem {
    if (pool_name.len == 0 or slot_key.len == 0 or owner_token.len == 0 or items.len == 0) return error.InvalidInput;
    try validateOpaqueOwnerToken(owner_token);
    try validateOpaqueSlotKey(slot_key);

    // Idempotent retry check scoped by (pool_name, owner_token, slot_key).
    {
        var sel = try res_db.prepare(
            "SELECT value_json FROM host_resource_allocations WHERE pool_name = ? AND owner_token = ? AND slot_key = ? LIMIT 1;",
        );
        defer sel.deinit();
        try sel.bindText(1, pool_name);
        try sel.bindText(2, owner_token);
        try sel.bindText(3, slot_key);
        if (try sel.step()) {
            return parseStoredPoolItem(allocator, sel.columnText(0)) catch return error.InvalidInput;
        }
    }

    var used_keys = std.StringHashMap(void).init(allocator);
    defer {
        var it = used_keys.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        used_keys.deinit();
    }
    var used_vals = std.StringHashMap(void).init(allocator);
    defer {
        var it = used_vals.keyIterator();
        while (it.next()) |v| allocator.free(v.*);
        used_vals.deinit();
    }
    {
        var stmt = try res_db.prepare(
            "SELECT item_key, value_json FROM host_resource_allocations WHERE pool_name = ?;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, pool_name);
        while (try stmt.step()) {
            if (!used_keys.contains(stmt.columnText(0))) {
                const k = try stmt.columnTextDupe(allocator, 0);
                errdefer allocator.free(k);
                try used_keys.put(k, {});
            }
            if (!used_vals.contains(stmt.columnText(1))) {
                const v = try stmt.columnTextDupe(allocator, 1);
                errdefer allocator.free(v);
                try used_vals.put(v, {});
            }
        }
    }

    for (items) |item| {
        const val_json = serializePoolItem(allocator, item) catch return error.OutOfMemory;
        defer allocator.free(val_json);
        var sha_buf: [71]u8 = undefined;
        const item_key = computePoolItemKey(val_json, &sha_buf);
        if (used_keys.contains(item_key) or used_vals.contains(val_json)) continue;

        var ins = try res_db.prepare(
            \\INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, slot_key, allocated_at_ms)
            \\VALUES (?, ?, ?, ?, ?, ?);
        );
        defer ins.deinit();
        try ins.bindText(1, pool_name);
        try ins.bindText(2, item_key);
        try ins.bindText(3, val_json);
        try ins.bindText(4, owner_token);
        try ins.bindText(5, slot_key);
        try ins.bindInt64(6, now_ms);
        try ins.execDone();

        return parseStoredPoolItem(allocator, val_json) catch return error.InvalidInput;
    }

    return error.SlotResourceExhausted;
}

/// Idempotently releases every host resource allocation owned by `owner_token`.
pub fn releaseAllHostAllocations(res_db: *Db, owner_token: []const u8) Error!u64 {
    if (owner_token.len == 0) return 0;
    try validateOpaqueOwnerToken(owner_token);
    var del = try res_db.prepare("DELETE FROM host_resource_allocations WHERE owner_token = ?;");
    defer del.deinit();
    try del.bindText(1, owner_token);
    try del.execDone();
    const ch = res_db.changes();
    return if (ch > 0) @intCast(ch) else 0;
}

pub fn listHostAllocations(
    allocator: std.mem.Allocator,
    res_db: *Db,
) Error![]HostAllocationRecord {
    if (!try res_db.hasTable("host_resource_allocations")) {
        return try allocator.alloc(HostAllocationRecord, 0);
    }
    var stmt = try res_db.prepare(
        \\SELECT pool_name, item_key, value_json, owner_token, allocated_at_ms
        \\FROM host_resource_allocations
        \\ORDER BY pool_name ASC, item_key ASC;
    );
    defer stmt.deinit();

    var out: std.ArrayList(HostAllocationRecord) = .empty;
    errdefer {
        for (out.items) |*r| r.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        const pool_name = try stmt.columnTextDupe(allocator, 0);
        errdefer allocator.free(pool_name);
        const item_key = try stmt.columnTextDupe(allocator, 1);
        errdefer allocator.free(item_key);
        const value_json = try stmt.columnTextDupe(allocator, 2);
        errdefer allocator.free(value_json);
        const owner_token = try stmt.columnTextDupe(allocator, 3);
        errdefer allocator.free(owner_token);
        try out.append(allocator, .{
            .pool_name = pool_name,
            .item_key = item_key,
            .value_json = value_json,
            .owner_token = owner_token,
            .allocated_at_ms = stmt.columnInt64(4),
        });
    }
    return try out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Project-scoped slot allocations (`<repo>/.metafs/state.db`)
// ---------------------------------------------------------------------------

pub fn claimProjectPort(
    allocator: std.mem.Allocator,
    db: *Db,
    pool_name: []const u8,
    slot_key: []const u8,
    node_id: []const u8,
    min_port: u16,
    max_port: u16,
    now_ms: i64,
) Error!u16 {
    return claimProjectPortExcluding(allocator, db, pool_name, slot_key, node_id, min_port, max_port, now_ms, &.{});
}

pub fn claimProjectPortExcluding(
    allocator: std.mem.Allocator,
    db: *Db,
    pool_name: []const u8,
    slot_key: []const u8,
    node_id: []const u8,
    min_port: u16,
    max_port: u16,
    now_ms: i64,
    exclude_ports: []const u16,
) Error!u16 {
    if (pool_name.len == 0 or slot_key.len == 0 or node_id.len == 0 or min_port > max_port) return error.InvalidInput;

    var used = std.AutoHashMap(u16, void).init(allocator);
    defer used.deinit();
    {
        var stmt = try db.prepare(
            "SELECT item_key, node_id, slot_key FROM project_slot_allocations WHERE pool_name = ?;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, pool_name);
        while (try stmt.step()) {
            const p = std.fmt.parseInt(u16, stmt.columnText(0), 10) catch continue;
            if (std.mem.eql(u8, stmt.columnText(1), node_id) and std.mem.eql(u8, stmt.columnText(2), slot_key)) return p;
            try used.put(p, {});
        }
    }
    for (exclude_ports) |ep| {
        try used.put(ep, {});
    }

    var cur: u32 = min_port;
    while (cur <= max_port) : (cur += 1) {
        const port: u16 = @intCast(cur);
        if (used.contains(port)) continue;
        if (!isLoopbackPortFree(port)) continue;
        var key_buf: [16]u8 = undefined;
        const key_str = std.fmt.bufPrint(&key_buf, "{d}", .{port}) catch return error.InvalidInput;
        var val_buf: [64]u8 = undefined;
        const val_json = std.fmt.bufPrint(&val_buf, "\"{d}\"", .{port}) catch return error.InvalidInput;

        var ins = try db.prepare(
            \\INSERT INTO project_slot_allocations (pool_name, item_key, value_json, node_id, slot_key, allocated_at_ms)
            \\VALUES (?, ?, ?, ?, ?, ?);
        );
        defer ins.deinit();
        try ins.bindText(1, pool_name);
        try ins.bindText(2, key_str);
        try ins.bindText(3, val_json);
        try ins.bindText(4, node_id);
        try ins.bindText(5, slot_key);
        try ins.bindInt64(6, now_ms);
        try ins.execDone();
        return port;
    }

    return error.SlotResourceExhausted;
}

pub fn claimProjectPoolItem(
    allocator: std.mem.Allocator,
    db: *Db,
    pool_name: []const u8,
    slot_key: []const u8,
    items: []const core.SlotPoolItem,
    node_id: []const u8,
    now_ms: i64,
) Error!core.SlotPoolItem {
    if (pool_name.len == 0 or slot_key.len == 0 or node_id.len == 0 or items.len == 0) return error.InvalidInput;

    // Idempotent retry check scoped by (pool_name, node_id, slot_key).
    {
        var sel = try db.prepare(
            "SELECT value_json FROM project_slot_allocations WHERE pool_name = ? AND node_id = ? AND slot_key = ? LIMIT 1;",
        );
        defer sel.deinit();
        try sel.bindText(1, pool_name);
        try sel.bindText(2, node_id);
        try sel.bindText(3, slot_key);
        if (try sel.step()) {
            return parseStoredPoolItem(allocator, sel.columnText(0)) catch return error.InvalidInput;
        }
    }

    var used_keys = std.StringHashMap(void).init(allocator);
    defer {
        var it = used_keys.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        used_keys.deinit();
    }
    var used_vals = std.StringHashMap(void).init(allocator);
    defer {
        var it = used_vals.keyIterator();
        while (it.next()) |v| allocator.free(v.*);
        used_vals.deinit();
    }
    {
        var stmt = try db.prepare(
            "SELECT item_key, value_json FROM project_slot_allocations WHERE pool_name = ?;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, pool_name);
        while (try stmt.step()) {
            if (!used_keys.contains(stmt.columnText(0))) {
                const k = try stmt.columnTextDupe(allocator, 0);
                errdefer allocator.free(k);
                try used_keys.put(k, {});
            }
            if (!used_vals.contains(stmt.columnText(1))) {
                const v = try stmt.columnTextDupe(allocator, 1);
                errdefer allocator.free(v);
                try used_vals.put(v, {});
            }
        }
    }

    for (items) |item| {
        const val_json = serializePoolItem(allocator, item) catch return error.OutOfMemory;
        defer allocator.free(val_json);
        var sha_buf: [71]u8 = undefined;
        const item_key = computePoolItemKey(val_json, &sha_buf);
        if (used_keys.contains(item_key) or used_vals.contains(val_json)) continue;

        var ins = try db.prepare(
            \\INSERT INTO project_slot_allocations (pool_name, item_key, value_json, node_id, slot_key, allocated_at_ms)
            \\VALUES (?, ?, ?, ?, ?, ?);
        );
        defer ins.deinit();
        try ins.bindText(1, pool_name);
        try ins.bindText(2, item_key);
        try ins.bindText(3, val_json);
        try ins.bindText(4, node_id);
        try ins.bindText(5, slot_key);
        try ins.bindInt64(6, now_ms);
        try ins.execDone();

        return parseStoredPoolItem(allocator, val_json) catch return error.InvalidInput;
    }

    return error.SlotResourceExhausted;
}

pub fn releaseProjectAllocationsForNode(db: *Db, node_id: []const u8) Error!u64 {
    if (node_id.len == 0) return 0;
    var del = try db.prepare("DELETE FROM project_slot_allocations WHERE node_id = ?;");
    defer del.deinit();
    try del.bindText(1, node_id);
    try del.execDone();
    const ch = db.changes();
    return if (ch > 0) @intCast(ch) else 0;
}

pub fn listProjectAllocationsForNode(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
) Error![]ProjectAllocationRecord {
    var stmt = try db.prepare(
        \\SELECT pool_name, item_key, value_json, node_id, allocated_at_ms
        \\FROM project_slot_allocations
        \\WHERE node_id = ?
        \\ORDER BY pool_name ASC, item_key ASC;
    );
    defer stmt.deinit();
    try stmt.bindText(1, node_id);

    var out: std.ArrayList(ProjectAllocationRecord) = .empty;
    errdefer {
        for (out.items) |*r| r.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        const pool_name = try stmt.columnTextDupe(allocator, 0);
        errdefer allocator.free(pool_name);
        const item_key = try stmt.columnTextDupe(allocator, 1);
        errdefer allocator.free(item_key);
        const value_json = try stmt.columnTextDupe(allocator, 2);
        errdefer allocator.free(value_json);
        const nid = try stmt.columnTextDupe(allocator, 3);
        errdefer allocator.free(nid);
        try out.append(allocator, .{
            .pool_name = pool_name,
            .item_key = item_key,
            .value_json = value_json,
            .node_id = nid,
            .allocated_at_ms = stmt.columnInt64(4),
        });
    }
    return try out.toOwnedSlice(allocator);
}

test "bindings_ports_slot_key and claimHostPortsUnprobedExcluding isolate bindings.ports from project ports and user slot 'ports'" {
    const gpa = std.testing.allocator;
    var rdb = try Db.openMemory();
    defer rdb.close();
    try rdb.initHostResourcesSchema();

    // `bindings.ports` under `bindings_ports_slot_key` skips project-excluded port 20000 and does not collide with user slot `"ports"`.
    const bports = try claimHostPortsUnprobedExcluding(gpa, &rdb, "tok_a", "__ports__", bindings_ports_slot_key, 1, 20000, 20010, 10, &.{20000});
    defer gpa.free(bports);
    try std.testing.expectEqual(@as(u16, 20001), bports[0]);

    const user_ports_slot = try claimHostPortsUnprobedExcluding(gpa, &rdb, "tok_a", "__ports__", "ports", 1, 20000, 20010, 10, &.{20000});
    defer gpa.free(user_ports_slot);
    try std.testing.expectEqual(@as(u16, 20002), user_ports_slot[0]);
}
