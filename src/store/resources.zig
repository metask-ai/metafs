//! Pure host-global resource ledger (`~/.metafs/resources.db`), optional host
//! pool config (`~/.metafs/resources.json`), `HostResourceLock`, and project-scoped
//! slot pool CRUD (`<repo>/.metafs/state.db`).
//!
//! Privacy invariant (`docs/RFC_LOCAL_STORAGE_AND_SLOTS.md` §1.2):
//! `resources.db` stores ONLY opaque `owner_token` strings and pure resource rows —
//! zero `repo_id`, `host_root_path`, repo name, or workspace `work_path`.

const std = @import("std");
const core = @import("core");
const sqlite = @import("sqlite.zig");

pub const Db = sqlite.Db;
pub const Error = sqlite.Error || error{SlotResourceExhausted};

pub const default_port_min: u16 = 20000;
pub const default_port_max: u16 = 29999;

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

fn serializePoolItem(allocator: std.mem.Allocator, item: core.SlotPoolItem) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, item, .{});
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

/// Claims `count` distinct TCP ports inside `[min_port, max_port]` from `host_resource_allocations`
/// under pool `"__ports__"` keyed by opaque `owner_token`. Call inside a `BEGIN IMMEDIATE` tx on `res_db`.
/// Idempotent if `owner_token` already holds ports for `slot_key` prefix.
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
    if (count == 0) return try allocator.alloc(u16, 0);
    if (owner_token.len == 0 or min_port > max_port) return error.InvalidInput;
    try validateOpaqueOwnerToken(owner_token);

    // 1. Check existing claims for idempotent retry.
    var existing: std.ArrayList(u16) = .empty;
    defer existing.deinit(allocator);
    {
        var stmt = try res_db.prepare(
            "SELECT item_key FROM host_resource_allocations WHERE pool_name = ? AND owner_token = ? ORDER BY CAST(item_key AS INTEGER) ASC;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, pool_name);
        try stmt.bindText(2, owner_token);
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

    var claimed: std.ArrayList(u16) = .empty;
    errdefer claimed.deinit(allocator);
    for (existing.items) |p| try claimed.append(allocator, p);

    var ins = try res_db.prepare(
        \\INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, allocated_at_ms)
        \\VALUES (?, ?, ?, ?, ?);
    );
    defer ins.deinit();

    var cur: u32 = min_port;
    while (claimed.items.len < count and cur <= max_port) : (cur += 1) {
        const port: u16 = @intCast(cur);
        if (used.contains(port)) continue;
        var key_buf: [16]u8 = undefined;
        const key_str = std.fmt.bufPrint(&key_buf, "{d}", .{port}) catch return error.InvalidInput;
        var val_buf: [128]u8 = undefined;
        const val_json = std.fmt.bufPrint(&val_buf, "{{\"port\":{d},\"key\":\"{s}\"}}", .{ port, slot_key }) catch return error.InvalidInput;

        try ins.reset();
        try ins.clearBindings();
        try ins.bindText(1, pool_name);
        try ins.bindText(2, key_str);
        try ins.bindText(3, val_json);
        try ins.bindText(4, owner_token);
        try ins.bindInt64(5, now_ms);
        try ins.execDone();

        try claimed.append(allocator, port);
        try used.put(port, {});
    }

    if (claimed.items.len < count) {
        return error.SlotResourceExhausted;
    }
    return try claimed.toOwnedSlice(allocator);
}

/// Claims a single exclusive item from `items` in `host_resource_allocations` for `owner_token`.
/// Idempotent if `owner_token` already owns an entry in `pool_name`. Call inside a `BEGIN IMMEDIATE` tx.
pub fn claimHostPoolItem(
    allocator: std.mem.Allocator,
    res_db: *Db,
    pool_name: []const u8,
    items: []const core.SlotPoolItem,
    owner_token: []const u8,
    now_ms: i64,
) Error!core.SlotPoolItem {
    if (pool_name.len == 0 or owner_token.len == 0 or items.len == 0) return error.InvalidInput;
    try validateOpaqueOwnerToken(owner_token);

    // Idempotent retry check.
    {
        var sel = try res_db.prepare(
            "SELECT value_json FROM host_resource_allocations WHERE pool_name = ? AND owner_token = ? LIMIT 1;",
        );
        defer sel.deinit();
        try sel.bindText(1, pool_name);
        try sel.bindText(2, owner_token);
        if (try sel.step()) {
            return parseStoredPoolItem(allocator, sel.columnText(0)) catch return error.InvalidInput;
        }
    }

    var used = std.StringHashMap(void).init(allocator);
    defer {
        var it = used.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        used.deinit();
    }
    {
        var stmt = try res_db.prepare(
            "SELECT item_key FROM host_resource_allocations WHERE pool_name = ?;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, pool_name);
        while (try stmt.step()) {
            const k = try stmt.columnTextDupe(allocator, 0);
            errdefer allocator.free(k);
            try used.put(k, {});
        }
    }

    for (items, 0..) |item, idx| {
        const val_json = serializePoolItem(allocator, item) catch return error.OutOfMemory;
        defer allocator.free(val_json);
        // Key by canonical item JSON so pool reordering never collides with live claims.
        var key_buf: [32]u8 = undefined;
        const item_key = if (val_json.len <= 128) val_json else std.fmt.bufPrint(&key_buf, "idx_{d}", .{idx}) catch return error.InvalidInput;
        if (used.contains(item_key)) continue;

        var ins = try res_db.prepare(
            \\INSERT INTO host_resource_allocations (pool_name, item_key, value_json, owner_token, allocated_at_ms)
            \\VALUES (?, ?, ?, ?, ?);
        );
        defer ins.deinit();
        try ins.bindText(1, pool_name);
        try ins.bindText(2, item_key);
        try ins.bindText(3, val_json);
        try ins.bindText(4, owner_token);
        try ins.bindInt64(5, now_ms);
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
    node_id: []const u8,
    min_port: u16,
    max_port: u16,
    now_ms: i64,
) Error!u16 {
    if (pool_name.len == 0 or node_id.len == 0 or min_port > max_port) return error.InvalidInput;

    var used = std.AutoHashMap(u16, void).init(allocator);
    defer used.deinit();
    {
        var stmt = try db.prepare(
            "SELECT item_key, node_id FROM project_slot_allocations WHERE pool_name = ?;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, pool_name);
        while (try stmt.step()) {
            const p = std.fmt.parseInt(u16, stmt.columnText(0), 10) catch continue;
            if (std.mem.eql(u8, stmt.columnText(1), node_id)) return p;
            try used.put(p, {});
        }
    }

    var cur: u32 = min_port;
    while (cur <= max_port) : (cur += 1) {
        const port: u16 = @intCast(cur);
        if (used.contains(port)) continue;
        var key_buf: [16]u8 = undefined;
        const key_str = std.fmt.bufPrint(&key_buf, "{d}", .{port}) catch return error.InvalidInput;
        var val_buf: [64]u8 = undefined;
        const val_json = std.fmt.bufPrint(&val_buf, "\"{d}\"", .{port}) catch return error.InvalidInput;

        var ins = try db.prepare(
            \\INSERT INTO project_slot_allocations (pool_name, item_key, value_json, node_id, allocated_at_ms)
            \\VALUES (?, ?, ?, ?, ?);
        );
        defer ins.deinit();
        try ins.bindText(1, pool_name);
        try ins.bindText(2, key_str);
        try ins.bindText(3, val_json);
        try ins.bindText(4, node_id);
        try ins.bindInt64(5, now_ms);
        try ins.execDone();
        return port;
    }

    return error.SlotResourceExhausted;
}

pub fn claimProjectPoolItem(
    allocator: std.mem.Allocator,
    db: *Db,
    pool_name: []const u8,
    items: []const core.SlotPoolItem,
    node_id: []const u8,
    now_ms: i64,
) Error!core.SlotPoolItem {
    if (pool_name.len == 0 or node_id.len == 0 or items.len == 0) return error.InvalidInput;

    // Idempotent retry check.
    {
        var sel = try db.prepare(
            "SELECT value_json FROM project_slot_allocations WHERE pool_name = ? AND node_id = ? LIMIT 1;",
        );
        defer sel.deinit();
        try sel.bindText(1, pool_name);
        try sel.bindText(2, node_id);
        if (try sel.step()) {
            return parseStoredPoolItem(allocator, sel.columnText(0)) catch return error.InvalidInput;
        }
    }

    var used = std.StringHashMap(void).init(allocator);
    defer {
        var it = used.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        used.deinit();
    }
    {
        var stmt = try db.prepare(
            "SELECT item_key FROM project_slot_allocations WHERE pool_name = ?;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, pool_name);
        while (try stmt.step()) {
            const k = try stmt.columnTextDupe(allocator, 0);
            errdefer allocator.free(k);
            try used.put(k, {});
        }
    }

    for (items, 0..) |item, idx| {
        const val_json = serializePoolItem(allocator, item) catch return error.OutOfMemory;
        defer allocator.free(val_json);
        var key_buf: [32]u8 = undefined;
        const item_key = if (val_json.len <= 128) val_json else std.fmt.bufPrint(&key_buf, "idx_{d}", .{idx}) catch return error.InvalidInput;
        if (used.contains(item_key)) continue;

        var ins = try db.prepare(
            \\INSERT INTO project_slot_allocations (pool_name, item_key, value_json, node_id, allocated_at_ms)
            \\VALUES (?, ?, ?, ?, ?);
        );
        defer ins.deinit();
        try ins.bindText(1, pool_name);
        try ins.bindText(2, item_key);
        try ins.bindText(3, val_json);
        try ins.bindText(4, node_id);
        try ins.bindInt64(5, now_ms);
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
