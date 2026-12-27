//! Declarative workspace bindings schema, validator, and deterministic evaluator.
//! Pure domain module: depends ONLY on Zig `std` (zero libc, zero filesystem/network I/O).

const std = @import("std");

pub const linux_ephemeral_min: u16 = 32768;
pub const linux_ephemeral_max: u16 = 60999;
pub const macos_ephemeral_min: u16 = 49152;
pub const macos_ephemeral_max: u16 = 65535;

pub const BindingsError = error{
    InvalidConfig,
    OutOfMemory,
};

pub const PortPoolConfig = struct {
    base: u16 = 20000,
    stride: u16 = 16,
};

pub const SharedBindingConfig = struct {
    path: []const u8,
    mode: []const u8 = "ro",
};

pub const BindingsConfig = struct {
    port_pool: PortPoolConfig = .{},
    ports: []const []const u8 = &.{},
    dirs: []const []const u8 = &.{},
    shared: std.json.ArrayHashMap(SharedBindingConfig) = .{},
    env: std.json.ArrayHashMap([]const u8) = .{},
};

pub const FrozenPort = struct {
    name: []const u8,
    value: u16,
};

pub const FrozenDir = struct {
    name: []const u8,
    path: []const u8,
};

pub const FrozenShared = struct {
    name: []const u8,
    path: []const u8,
    mode: []const u8,
};

pub const FrozenEnv = struct {
    key: []const u8,
    value: []const u8,
};

/// Deterministic slice-based snapshot persisted inside `clone_nodes.metadata_json`.
pub const FrozenBindings = struct {
    slot: i64,
    namespace: []const u8,
    port_pool: PortPoolConfig,
    port_base: u16,
    runtime_dir: []const u8,
    bindings_file: []const u8,
    env_file: []const u8,
    ports: []const FrozenPort = &.{},
    dirs: []const FrozenDir = &.{},
    shared: []const FrozenShared = &.{},
    env: []const FrozenEnv = &.{},
};

pub const ResolvedSharedInput = struct {
    name: []const u8,
    path: []const u8,
    mode: []const u8,
};

pub const EvaluateInput = struct {
    slot: i64,
    ws_name: []const u8,
    node_id: []const u8,
    work_dir: []const u8,
    runtime_dir: []const u8,
    bindings_file: []const u8,
    env_file: []const u8,
    resolved_shared: ?[]const ResolvedSharedInput = null,
};

pub const EvaluatedBindings = struct {
    frozen: FrozenBindings,
    warnings: [][]u8,

    pub fn deinit(self: *EvaluatedBindings, allocator: std.mem.Allocator) void {
        allocator.free(self.frozen.namespace);
        allocator.free(self.frozen.runtime_dir);
        allocator.free(self.frozen.bindings_file);
        allocator.free(self.frozen.env_file);
        for (self.frozen.ports) |p| allocator.free(p.name);
        allocator.free(self.frozen.ports);
        for (self.frozen.dirs) |d| {
            allocator.free(d.name);
            allocator.free(d.path);
        }
        allocator.free(self.frozen.dirs);
        for (self.frozen.shared) |s| {
            allocator.free(s.name);
            allocator.free(s.path);
            allocator.free(s.mode);
        }
        allocator.free(self.frozen.shared);
        for (self.frozen.env) |e| {
            allocator.free(e.key);
            allocator.free(e.value);
        }
        allocator.free(self.frozen.env);
        for (self.warnings) |w| allocator.free(w);
        allocator.free(self.warnings);
        self.* = undefined;
    }
};

fn isAsciiAlpha(ch: u8) bool {
    return (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z');
}

fn isAsciiDigit(ch: u8) bool {
    return ch >= '0' and ch <= '9';
}

pub fn isValidBindingName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!(isAsciiAlpha(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |ch| {
        if (!(isAsciiAlpha(ch) or isAsciiDigit(ch) or ch == '_' or ch == '-')) return false;
    }
    return true;
}

pub fn isValidEnvKey(key: []const u8) bool {
    if (key.len == 0) return false;
    if (!(isAsciiAlpha(key[0]) or key[0] == '_')) return false;
    for (key[1..]) |ch| {
        if (!(isAsciiAlpha(ch) or isAsciiDigit(ch) or ch == '_')) return false;
    }
    return true;
}

fn sliceContains(items: []const []const u8, needle: []const u8) bool {
    for (items) |it| {
        if (std.mem.eql(u8, it, needle)) return true;
    }
    return false;
}

fn validateTemplateToken(cfg: *const BindingsConfig, token: []const u8) error{InvalidConfig}!void {
    if (token.len == 0) return error.InvalidConfig;
    if (std.mem.eql(u8, token, "slot") or
        std.mem.eql(u8, token, "namespace") or
        std.mem.eql(u8, token, "ws_name") or
        std.mem.eql(u8, token, "node_id") or
        std.mem.eql(u8, token, "work_dir"))
    {
        return;
    }
    if (std.mem.startsWith(u8, token, "ports.")) {
        const name = token["ports.".len..];
        if (name.len == 0 or !sliceContains(cfg.ports, name)) return error.InvalidConfig;
        return;
    }
    if (std.mem.startsWith(u8, token, "dirs.")) {
        const name = token["dirs.".len..];
        if (name.len == 0 or !sliceContains(cfg.dirs, name)) return error.InvalidConfig;
        return;
    }
    if (std.mem.startsWith(u8, token, "shared.")) {
        const name = token["shared.".len..];
        if (name.len == 0 or !cfg.shared.map.contains(name)) return error.InvalidConfig;
        return;
    }
    return error.InvalidConfig;
}

fn validateTemplate(cfg: *const BindingsConfig, template: []const u8) error{InvalidConfig}!void {
    var i: usize = 0;
    while (i < template.len) {
        const ch = template[i];
        if (ch == 0 or ch == '\r' or ch == '\n') return error.InvalidConfig;
        if (ch == '$' and i + 1 < template.len and template[i + 1] == '{') {
            const start = i + 2;
            var j = start;
            var closed = false;
            while (j < template.len) : (j += 1) {
                const inner = template[j];
                if (inner == 0 or inner == '\r' or inner == '\n') return error.InvalidConfig;
                if (inner == '$' and j + 1 < template.len and template[j + 1] == '{') {
                    // Nested `${` inside template expression is forbidden.
                    return error.InvalidConfig;
                }
                if (inner == '}') {
                    closed = true;
                    break;
                }
            }
            if (!closed) return error.InvalidConfig;
            try validateTemplateToken(cfg, template[start..j]);
            i = j + 1;
            continue;
        }
        i += 1;
    }
}

/// Validates a declarative `BindingsConfig`. Returns `error.InvalidConfig` on any violation.
pub fn validateBindingsConfig(cfg: *const BindingsConfig) error{InvalidConfig}!void {
    if (cfg.port_pool.base < 1024) return error.InvalidConfig;
    if (cfg.port_pool.stride < 1) return error.InvalidConfig;
    if (cfg.ports.len > cfg.port_pool.stride) return error.InvalidConfig;

    for (cfg.ports, 0..) |name, idx| {
        if (!isValidBindingName(name)) return error.InvalidConfig;
        for (cfg.ports[0..idx]) |prev| {
            if (std.mem.eql(u8, prev, name)) return error.InvalidConfig;
        }
    }

    for (cfg.dirs, 0..) |name, idx| {
        if (!isValidBindingName(name)) return error.InvalidConfig;
        if (std.mem.eql(u8, name, "bindings.json") or std.mem.eql(u8, name, "bindings.env")) {
            return error.InvalidConfig;
        }
        for (cfg.dirs[0..idx]) |prev| {
            if (std.mem.eql(u8, prev, name)) return error.InvalidConfig;
        }
    }

    const shared_keys = cfg.shared.map.keys();
    const shared_vals = cfg.shared.map.values();
    for (shared_keys, shared_vals, 0..) |name, scfg, idx| {
        if (!isValidBindingName(name)) return error.InvalidConfig;
        for (shared_keys[0..idx]) |prev| {
            if (std.mem.eql(u8, prev, name)) return error.InvalidConfig;
        }
        if (scfg.path.len == 0) return error.InvalidConfig;
        if (std.mem.indexOfScalar(u8, scfg.path, 0) != null) return error.InvalidConfig;
        if (!std.mem.eql(u8, scfg.mode, "ro") and !std.mem.eql(u8, scfg.mode, "rw")) {
            return error.InvalidConfig;
        }
    }

    const env_keys = cfg.env.map.keys();
    const env_vals = cfg.env.map.values();
    for (env_keys, env_vals, 0..) |key, tmpl, idx| {
        if (!isValidEnvKey(key)) return error.InvalidConfig;
        for (env_keys[0..idx]) |prev| {
            if (std.mem.eql(u8, prev, key)) return error.InvalidConfig;
        }
        try validateTemplate(cfg, tmpl);
    }
}

fn findResolvedSharedPath(resolved_opt: ?[]const ResolvedSharedInput, name: []const u8) ?[]const u8 {
    const items = resolved_opt orelse return null;
    for (items) |it| {
        if (std.mem.eql(u8, it.name, name)) return it.path;
    }
    return null;
}

fn findFrozenPort(ports: []const FrozenPort, name: []const u8) ?u16 {
    for (ports) |p| {
        if (std.mem.eql(u8, p.name, name)) return p.value;
    }
    return null;
}

fn findFrozenDir(dirs: []const FrozenDir, name: []const u8) ?[]const u8 {
    for (dirs) |d| {
        if (std.mem.eql(u8, d.name, name)) return d.path;
    }
    return null;
}

fn findFrozenShared(shared: []const FrozenShared, name: []const u8) ?[]const u8 {
    for (shared) |s| {
        if (std.mem.eql(u8, s.name, name)) return s.path;
    }
    return null;
}

fn ephemeralRangeLabel(port: u16) ?[]const u8 {
    const in_linux = port >= linux_ephemeral_min and port <= linux_ephemeral_max;
    const in_macos = port >= macos_ephemeral_min and port <= macos_ephemeral_max;
    if (in_linux and in_macos) return "Linux (32768-60999) and macOS (49152-65535) ephemeral ranges";
    if (in_linux) return "Linux ephemeral range (32768-60999)";
    if (in_macos) return "macOS ephemeral range (49152-65535)";
    return null;
}

fn expandTemplate(
    allocator: std.mem.Allocator,
    template: []const u8,
    slot_str: []const u8,
    namespace: []const u8,
    ws_name: []const u8,
    node_id: []const u8,
    work_dir: []const u8,
    ports: []const FrozenPort,
    dirs: []const FrozenDir,
    shared: []const FrozenShared,
) BindingsError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < template.len) {
        const ch = template[i];
        if (ch == '$' and i + 1 < template.len and template[i + 1] == '{') {
            const start = i + 2;
            const end = std.mem.indexOfScalarPos(u8, template, start, '}') orelse return error.InvalidConfig;
            const token = template[start..end];
            if (std.mem.eql(u8, token, "slot")) {
                try out.appendSlice(allocator, slot_str);
            } else if (std.mem.eql(u8, token, "namespace")) {
                try out.appendSlice(allocator, namespace);
            } else if (std.mem.eql(u8, token, "ws_name")) {
                try out.appendSlice(allocator, ws_name);
            } else if (std.mem.eql(u8, token, "node_id")) {
                try out.appendSlice(allocator, node_id);
            } else if (std.mem.eql(u8, token, "work_dir")) {
                try out.appendSlice(allocator, work_dir);
            } else if (std.mem.startsWith(u8, token, "ports.")) {
                const name = token["ports.".len..];
                const val = findFrozenPort(ports, name) orelse return error.InvalidConfig;
                var buf: [16]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "{d}", .{val}) catch return error.InvalidConfig;
                try out.appendSlice(allocator, s);
            } else if (std.mem.startsWith(u8, token, "dirs.")) {
                const name = token["dirs.".len..];
                const path = findFrozenDir(dirs, name) orelse return error.InvalidConfig;
                try out.appendSlice(allocator, path);
            } else if (std.mem.startsWith(u8, token, "shared.")) {
                const name = token["shared.".len..];
                const path = findFrozenShared(shared, name) orelse return error.InvalidConfig;
                try out.appendSlice(allocator, path);
            } else {
                return error.InvalidConfig;
            }
            i = end + 1;
            continue;
        }
        try out.append(allocator, ch);
        i += 1;
    }

    return try out.toOwnedSlice(allocator);
}

/// Deterministically evaluates `cfg` for a specific workspace slot and runtime layout.
/// Always validates `cfg` first and allocates all returned strings using `allocator`.
pub fn evaluateBindings(
    allocator: std.mem.Allocator,
    cfg: *const BindingsConfig,
    input: EvaluateInput,
) BindingsError!EvaluatedBindings {
    try validateBindingsConfig(cfg);
    if (input.slot < 0) return error.InvalidConfig;

    const slot_u64: u64 = @intCast(input.slot);
    const offset = std.math.mul(u64, slot_u64, @as(u64, cfg.port_pool.stride)) catch return error.InvalidConfig;
    const port_base_u64 = std.math.add(u64, @as(u64, cfg.port_pool.base), offset) catch return error.InvalidConfig;
    if (port_base_u64 > 65535) return error.InvalidConfig;
    const port_base: u16 = @intCast(port_base_u64);

    if (cfg.ports.len > 0) {
        const last_offset: u64 = @intCast(cfg.ports.len - 1);
        const max_port_u64 = std.math.add(u64, port_base_u64, last_offset) catch return error.InvalidConfig;
        if (max_port_u64 > 65535) return error.InvalidConfig;
    }

    const slot_str = try std.fmt.allocPrint(allocator, "{d}", .{input.slot});
    defer allocator.free(slot_str);

    const namespace = try std.fmt.allocPrint(allocator, "ws_{d}", .{input.slot});
    errdefer allocator.free(namespace);
    const runtime_dir = try allocator.dupe(u8, input.runtime_dir);
    errdefer allocator.free(runtime_dir);
    const bindings_file = try allocator.dupe(u8, input.bindings_file);
    errdefer allocator.free(bindings_file);
    const env_file = try allocator.dupe(u8, input.env_file);
    errdefer allocator.free(env_file);

    var warnings: std.ArrayList([]u8) = .empty;
    errdefer {
        for (warnings.items) |w| allocator.free(w);
        warnings.deinit(allocator);
    }

    var ports_list: std.ArrayList(FrozenPort) = .empty;
    errdefer {
        for (ports_list.items) |p| allocator.free(p.name);
        ports_list.deinit(allocator);
    }
    for (cfg.ports, 0..) |name, idx| {
        const pval: u16 = @intCast(port_base_u64 + idx);
        const name_dup = try allocator.dupe(u8, name);
        errdefer allocator.free(name_dup);
        try ports_list.append(allocator, .{ .name = name_dup, .value = pval });
        if (ephemeralRangeLabel(pval)) |label| {
            const msg = try std.fmt.allocPrint(
                allocator,
                "binding port '{s}' ({d}) falls inside {s}",
                .{ name, pval, label },
            );
            errdefer allocator.free(msg);
            try warnings.append(allocator, msg);
        }
    }
    if (cfg.ports.len == 0) {
        if (ephemeralRangeLabel(port_base)) |label| {
            const msg = try std.fmt.allocPrint(
                allocator,
                "binding port_base ({d}) falls inside {s}",
                .{ port_base, label },
            );
            errdefer allocator.free(msg);
            try warnings.append(allocator, msg);
        }
    }

    var dirs_list: std.ArrayList(FrozenDir) = .empty;
    errdefer {
        for (dirs_list.items) |d| {
            allocator.free(d.name);
            allocator.free(d.path);
        }
        dirs_list.deinit(allocator);
    }
    for (cfg.dirs) |name| {
        const name_dup = try allocator.dupe(u8, name);
        errdefer allocator.free(name_dup);
        const path = try std.Io.Dir.path.join(allocator, &.{ input.runtime_dir, name });
        errdefer allocator.free(path);
        try dirs_list.append(allocator, .{ .name = name_dup, .path = path });
    }

    var shared_list: std.ArrayList(FrozenShared) = .empty;
    errdefer {
        for (shared_list.items) |s| {
            allocator.free(s.name);
            allocator.free(s.path);
            allocator.free(s.mode);
        }
        shared_list.deinit(allocator);
    }
    const shared_keys = cfg.shared.map.keys();
    const shared_vals = cfg.shared.map.values();
    for (shared_keys, shared_vals) |name, scfg| {
        const raw_path = findResolvedSharedPath(input.resolved_shared, name) orelse scfg.path;
        const name_dup = try allocator.dupe(u8, name);
        errdefer allocator.free(name_dup);
        const path_dup = try allocator.dupe(u8, raw_path);
        errdefer allocator.free(path_dup);
        const mode_dup = try allocator.dupe(u8, scfg.mode);
        errdefer allocator.free(mode_dup);
        try shared_list.append(allocator, .{ .name = name_dup, .path = path_dup, .mode = mode_dup });
    }

    var env_list: std.ArrayList(FrozenEnv) = .empty;
    errdefer {
        for (env_list.items) |e| {
            allocator.free(e.key);
            allocator.free(e.value);
        }
        env_list.deinit(allocator);
    }
    const env_keys = cfg.env.map.keys();
    const env_vals = cfg.env.map.values();
    for (env_keys, env_vals) |key, tmpl| {
        const key_dup = try allocator.dupe(u8, key);
        errdefer allocator.free(key_dup);
        const val = try expandTemplate(
            allocator,
            tmpl,
            slot_str,
            namespace,
            input.ws_name,
            input.node_id,
            input.work_dir,
            ports_list.items,
            dirs_list.items,
            shared_list.items,
        );
        errdefer allocator.free(val);
        try env_list.append(allocator, .{ .key = key_dup, .value = val });
    }

    const ports_owned = try ports_list.toOwnedSlice(allocator);
    errdefer {
        for (ports_owned) |p| allocator.free(p.name);
        allocator.free(ports_owned);
    }
    const dirs_owned = try dirs_list.toOwnedSlice(allocator);
    errdefer {
        for (dirs_owned) |d| {
            allocator.free(d.name);
            allocator.free(d.path);
        }
        allocator.free(dirs_owned);
    }
    const shared_owned = try shared_list.toOwnedSlice(allocator);
    errdefer {
        for (shared_owned) |s| {
            allocator.free(s.name);
            allocator.free(s.path);
            allocator.free(s.mode);
        }
        allocator.free(shared_owned);
    }
    const env_owned = try env_list.toOwnedSlice(allocator);
    errdefer {
        for (env_owned) |e| {
            allocator.free(e.key);
            allocator.free(e.value);
        }
        allocator.free(env_owned);
    }
    const warnings_owned = try warnings.toOwnedSlice(allocator);

    return .{
        .frozen = .{
            .slot = input.slot,
            .namespace = namespace,
            .port_pool = cfg.port_pool,
            .port_base = port_base,
            .runtime_dir = runtime_dir,
            .bindings_file = bindings_file,
            .env_file = env_file,
            .ports = ports_owned,
            .dirs = dirs_owned,
            .shared = shared_owned,
            .env = env_owned,
        },
        .warnings = warnings_owned,
    };
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "validateBindingsConfig accepts valid config and rejects malformed entries" {
    const gpa = std.testing.allocator;

    const valid_json =
        \\{
        \\  "port_pool": { "base": 21000, "stride": 8 },
        \\  "ports": ["http", "grpc-admin", "_metrics"],
        \\  "dirs": ["pg_data", "redis-run"],
        \\  "shared": {
        \\    "fixtures": { "path": "testdata/fixtures", "mode": "ro" },
        \\    "models": { "path": "/opt/models", "mode": "rw" }
        \\  },
        \\  "env": {
        \\    "APP_PORT": "${ports.http}",
        \\    "APP_URL": "http://127.0.0.1:${ports.http}/${namespace}/${ws_name}/${node_id}",
        \\    "DATA_DIR": "${dirs.pg_data}",
        \\    "FIXTURES": "${shared.fixtures}",
        \\    "WORK": "${work_dir}",
        \\    "SLOT_NUM": "${slot}",
        \\    "PRICE": "$100"
        \\  }
        \\}
    ;
    var parsed = try std.json.parseFromSlice(BindingsConfig, gpa, valid_json, .{
        .ignore_unknown_fields = false,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    try validateBindingsConfig(&parsed.value);

    const invalid_cases = [_][]const u8{
        // base < 1024
        \\{ "port_pool": { "base": 1023, "stride": 4 } }
        ,
        // stride < 1
        \\{ "port_pool": { "base": 20000, "stride": 0 } }
        ,
        // ports.len > stride
        \\{ "port_pool": { "base": 20000, "stride": 1 }, "ports": ["a", "b"] }
        ,
        // duplicate port name
        \\{ "ports": ["http", "http"] }
        ,
        // invalid port name (starts with digit)
        \\{ "ports": ["1http"] }
        ,
        // reserved dir name (also fails regex due to dot)
        \\{ "dirs": ["bindings.json"] }
        ,
        // duplicate dir name
        \\{ "dirs": ["tmp", "tmp"] }
        ,
        // empty shared path
        \\{ "shared": { "s": { "path": "" } } }
        ,
        // invalid shared mode
        \\{ "shared": { "s": { "path": "/tmp/x", "mode": "rx" } } }
        ,
        // invalid env key (contains dash)
        \\{ "env": { "BAD-KEY": "1" } }
        ,
        // newline in env template
        \\{ "env": { "A": "line1\nline2" } }
        ,
        // CR in env template
        \\{ "env": { "A": "line1\rline2" } }
        ,
        // unclosed ${
        \\{ "env": { "A": "${slot" } }
        ,
        // empty ${}
        \\{ "env": { "A": "${}" } }
        ,
        // nested ${
        \\{ "env": { "A": "${ports.${slot}}" } }
        ,
        // undeclared port
        \\{ "ports": ["http"], "env": { "A": "${ports.grpc}" } }
        ,
        // unknown variable
        \\{ "env": { "A": "${HOME}" } }
        ,
        // undeclared dir
        \\{ "env": { "A": "${dirs.missing}" } }
        ,
        // undeclared shared
        \\{ "env": { "A": "${shared.missing}" } }
        ,
    };
    for (invalid_cases) |raw| {
        var bad = try std.json.parseFromSlice(BindingsConfig, gpa, raw, .{
            .ignore_unknown_fields = false,
            .allocate = .alloc_always,
        });
        defer bad.deinit();
        try std.testing.expectError(error.InvalidConfig, validateBindingsConfig(&bad.value));
    }

    // Explicitly verify NUL in shared path and env template is rejected.
    var nul_shared: BindingsConfig = .{};
    defer nul_shared.shared.deinit(gpa);
    try nul_shared.shared.map.put(gpa, "s", .{ .path = "a\x00b", .mode = "ro" });
    try std.testing.expectError(error.InvalidConfig, validateBindingsConfig(&nul_shared));

    var nul_env: BindingsConfig = .{};
    defer nul_env.env.deinit(gpa);
    try nul_env.env.map.put(gpa, "K", "v\x00x");
    try std.testing.expectError(error.InvalidConfig, validateBindingsConfig(&nul_env));

    // Explicitly verify dir name check rejects both bindings.json and bindings.env.
    const reserved_json: BindingsConfig = .{ .dirs = &.{"bindings.json"} };
    try std.testing.expectError(error.InvalidConfig, validateBindingsConfig(&reserved_json));
    const reserved_env: BindingsConfig = .{ .dirs = &.{"bindings.env"} };
    try std.testing.expectError(error.InvalidConfig, validateBindingsConfig(&reserved_env));
}

test "evaluateBindings computes deterministic slot values, overflows, and ephemeral warnings" {
    const gpa = std.testing.allocator;

    const raw =
        \\{
        \\  "port_pool": { "base": 20000, "stride": 16 },
        \\  "ports": ["http", "db"],
        \\  "dirs": ["pg", "cache"],
        \\  "shared": { "seed": { "path": "data/seed", "mode": "ro" } },
        \\  "env": {
        \\    "DATABASE_URL": "postgres://127.0.0.1:${ports.db}/${namespace}",
        \\    "SEED_PATH": "${shared.seed}",
        \\    "PGDATA": "${dirs.pg}"
        \\  }
        \\}
    ;
    var parsed = try std.json.parseFromSlice(BindingsConfig, gpa, raw, .{
        .ignore_unknown_fields = false,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();

    const resolved = [_]ResolvedSharedInput{
        .{ .name = "seed", .path = "/repo/data/seed", .mode = "ro" },
    };
    var eval = try evaluateBindings(gpa, &parsed.value, .{
        .slot = 2,
        .ws_name = "agent-2",
        .node_id = "n_abc",
        .work_dir = "/ws/n_abc/work",
        .runtime_dir = "/mh/repos/r1/runtime/n_abc",
        .bindings_file = "/mh/repos/r1/runtime/n_abc/bindings.json",
        .env_file = "/mh/repos/r1/runtime/n_abc/bindings.env",
        .resolved_shared = &resolved,
    });
    defer eval.deinit(gpa);

    try std.testing.expectEqual(@as(i64, 2), eval.frozen.slot);
    try std.testing.expectEqualStrings("ws_2", eval.frozen.namespace);
    try std.testing.expectEqual(@as(u16, 20032), eval.frozen.port_base);
    try std.testing.expectEqual(@as(usize, 2), eval.frozen.ports.len);
    try std.testing.expectEqual(@as(u16, 20032), eval.frozen.ports[0].value);
    try std.testing.expectEqual(@as(u16, 20033), eval.frozen.ports[1].value);
    try std.testing.expectEqualStrings("/mh/repos/r1/runtime/n_abc/pg", eval.frozen.dirs[0].path);
    try std.testing.expectEqualStrings("/repo/data/seed", eval.frozen.shared[0].path);
    try std.testing.expectEqualStrings("postgres://127.0.0.1:20033/ws_2", eval.frozen.env[0].value);
    try std.testing.expectEqualStrings("/repo/data/seed", eval.frozen.env[1].value);
    try std.testing.expectEqualStrings("/mh/repos/r1/runtime/n_abc/pg", eval.frozen.env[2].value);
    try std.testing.expectEqual(@as(usize, 0), eval.warnings.len);

    // Ephemeral range warning (Linux + macOS overlap at 50000).
    const eph_cfg: BindingsConfig = .{
        .port_pool = .{ .base = 50000, .stride = 4 },
        .ports = &.{"api"},
    };
    var eph_eval = try evaluateBindings(gpa, &eph_cfg, .{
        .slot = 0,
        .ws_name = "w0",
        .node_id = "n0",
        .work_dir = "/w0",
        .runtime_dir = "/rt/n0",
        .bindings_file = "/rt/n0/bindings.json",
        .env_file = "/rt/n0/bindings.env",
    });
    defer eph_eval.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), eph_eval.warnings.len);
    try std.testing.expect(std.mem.indexOf(u8, eph_eval.warnings[0], "Linux") != null);
    try std.testing.expect(std.mem.indexOf(u8, eph_eval.warnings[0], "macOS") != null);

    // Ephemeral range warning when ports is empty and port_base is in Linux ephemeral range.
    const eph_base_cfg: BindingsConfig = .{
        .port_pool = .{ .base = 40000, .stride = 4 },
    };
    var eph_base_eval = try evaluateBindings(gpa, &eph_base_cfg, .{
        .slot = 0,
        .ws_name = "w0",
        .node_id = "n0",
        .work_dir = "/w0",
        .runtime_dir = "/rt/n0",
        .bindings_file = "/rt/n0/bindings.json",
        .env_file = "/rt/n0/bindings.env",
    });
    defer eph_base_eval.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), eph_base_eval.warnings.len);
    try std.testing.expect(std.mem.indexOf(u8, eph_base_eval.warnings[0], "port_base") != null);

    // Overflow past 65535 returns error.InvalidConfig.
    const overflow_cfg: BindingsConfig = .{
        .port_pool = .{ .base = 65530, .stride = 10 },
        .ports = &.{"a"},
    };
    try std.testing.expectError(error.InvalidConfig, evaluateBindings(gpa, &overflow_cfg, .{
        .slot = 1,
        .ws_name = "w1",
        .node_id = "n1",
        .work_dir = "/w1",
        .runtime_dir = "/rt/n1",
        .bindings_file = "/rt/n1/bindings.json",
        .env_file = "/rt/n1/bindings.env",
    }));

    // Round-trip FrozenBindings via std.json.
    const encoded = try std.json.Stringify.valueAlloc(gpa, eval.frozen, .{});
    defer gpa.free(encoded);
    var round_trip = try std.json.parseFromSlice(FrozenBindings, gpa, encoded, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
    });
    defer round_trip.deinit();
    try std.testing.expectEqual(eval.frozen.slot, round_trip.value.slot);
    try std.testing.expectEqualStrings(eval.frozen.namespace, round_trip.value.namespace);
    try std.testing.expectEqual(eval.frozen.ports[0].value, round_trip.value.ports[0].value);
    try std.testing.expectEqualStrings(eval.frozen.env[0].value, round_trip.value.env[0].value);
}
