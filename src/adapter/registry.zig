//! Adapter registry, policy/env composition, formatting, and health aggregation.

const std = @import("std");
const core = @import("core");
const types = @import("env_types.zig");
const cpp = @import("cpp.zig");
const rust = @import("rust.zig");
const zig_lang = @import("zig_lang.zig");

/// Sorted canonical Phase-1 adapter identifiers.
pub const known_adapter_ids = [_][]const u8{ "cpp", "rust", "zig" };

pub const ResolveError = error{UnknownAdapter} || std.mem.Allocator.Error;
pub const FormatError = error{InvalidEnvKey} || std.mem.Allocator.Error;

pub fn isKnownAdapter(id: []const u8) bool {
    for (known_adapter_ids) |known| {
        if (std.mem.eql(u8, id, known)) return true;
    }
    return false;
}

/// Detect enabled adapters in sorted canonical order (`{"cpp", "rust", "zig"}`).
pub fn detectAdapters(
    allocator: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
) std.mem.Allocator.Error![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |id| allocator.free(id);
        list.deinit(allocator);
    }

    if (cpp.detect(io, repo_root)) {
        const s = try allocator.dupe(u8, cpp.adapter_id);
        errdefer allocator.free(s);
        try list.append(allocator, s);
    }
    if (rust.detect(io, repo_root)) {
        const s = try allocator.dupe(u8, rust.adapter_id);
        errdefer allocator.free(s);
        try list.append(allocator, s);
    }
    if (zig_lang.detect(io, repo_root)) {
        const s = try allocator.dupe(u8, zig_lang.adapter_id);
        errdefer allocator.free(s);
        try list.append(allocator, s);
    }

    return list.toOwnedSlice(allocator);
}

/// Resolve active adapters with precedence: CLI override > `.metafs.json` > auto-detect.
/// Rejects unknown ids with `error.UnknownAdapter`, deduplicates, and returns sorted ids.
pub fn resolveAdapters(
    allocator: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    config_enabled_opt: ?[]const []const u8,
    cli_override_opt: ?[]const []const u8,
) ResolveError![][]u8 {
    const raw_opt = cli_override_opt orelse config_enabled_opt;
    const raw = raw_opt orelse return detectAdapters(allocator, io, repo_root);

    var seen_cpp = false;
    var seen_rust = false;
    var seen_zig = false;
    for (raw) |id| {
        if (std.mem.eql(u8, id, cpp.adapter_id)) {
            seen_cpp = true;
        } else if (std.mem.eql(u8, id, rust.adapter_id)) {
            seen_rust = true;
        } else if (std.mem.eql(u8, id, zig_lang.adapter_id)) {
            seen_zig = true;
        } else {
            return error.UnknownAdapter;
        }
    }

    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |id| allocator.free(id);
        list.deinit(allocator);
    }
    if (seen_cpp) {
        const s = try allocator.dupe(u8, cpp.adapter_id);
        errdefer allocator.free(s);
        try list.append(allocator, s);
    }
    if (seen_rust) {
        const s = try allocator.dupe(u8, rust.adapter_id);
        errdefer allocator.free(s);
        try list.append(allocator, s);
    }
    if (seen_zig) {
        const s = try allocator.dupe(u8, zig_lang.adapter_id);
        errdefer allocator.free(s);
        try list.append(allocator, s);
    }
    return list.toOwnedSlice(allocator);
}

fn normalizePatternKey(raw: []const u8) []const u8 {
    var p = raw;
    while (std.mem.startsWith(u8, p, "./")) {
        p = p[2..];
    }
    while (p.len > 0 and p[0] == '/') {
        p = p[1..];
    }
    while (p.len > 0 and p[p.len - 1] == '/') {
        p = p[0 .. p.len - 1];
    }
    return p;
}

fn upsertPolicyRule(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(core.PolicyRule),
    rel_pattern: []const u8,
    policy: core.PolicyKind,
    source_rule: []const u8,
    placement: core.Placement,
    seed_mode: core.SeedMode,
) std.mem.Allocator.Error!void {
    const key = normalizePatternKey(rel_pattern);
    if (key.len == 0 or std.mem.eql(u8, key, ".")) return;

    // Builtin `.git` exclusion is immutable and cannot be overridden by config or CLI.
    if (std.mem.eql(u8, key, ".git") and list.items.len > 0) return;

    for (list.items) |*existing| {
        if (std.mem.eql(u8, normalizePatternKey(existing.rel_pattern), key)) {
            const new_pat = try allocator.dupe(u8, rel_pattern);
            errdefer allocator.free(new_pat);
            const new_src = try allocator.dupe(u8, source_rule);
            allocator.free(existing.rel_pattern);
            allocator.free(existing.source_rule);
            existing.* = .{
                .rel_pattern = new_pat,
                .policy = policy,
                .source_rule = new_src,
                .placement = placement,
                .seed_mode = seed_mode,
            };
            return;
        }
    }

    const owned_pat = try allocator.dupe(u8, rel_pattern);
    errdefer allocator.free(owned_pat);
    const owned_src = try allocator.dupe(u8, source_rule);
    errdefer allocator.free(owned_src);
    try list.append(allocator, .{
        .rel_pattern = owned_pat,
        .policy = policy,
        .source_rule = owned_src,
        .placement = placement,
        .seed_mode = seed_mode,
    });
}

/// Merge policy rules in precedence order (later overrides matching normalized path except `.git`):
/// `builtin:git` (immutable) < adapter rules < `paths.seed_include` < `paths.ephemeral_exclude` < `cli:--exclude`.
pub fn composePolicyRules(
    allocator: std.mem.Allocator,
    enabled_ids: []const []const u8,
    config: *const core.MetafsConfig,
    extra_excludes: []const []const u8,
) ResolveError!types.OwnedCompiledPolicy {
    const flags = try validateAdapterSet(enabled_ids);

    var list: std.ArrayList(core.PolicyRule) = .empty;
    errdefer {
        for (list.items) |r| {
            allocator.free(r.rel_pattern);
            allocator.free(r.source_rule);
        }
        list.deinit(allocator);
    }

    // 1. Builtin immutable `.git` rule.
    try upsertPolicyRule(allocator, &list, ".git", .excluded_git, "builtin:git", .in_work_tree, .empty);

    // 2. Enabled language adapter rules (canonical order).
    if (flags.cpp) {
        for (cpp.policyRules()) |r| {
            try upsertPolicyRule(allocator, &list, r.rel_pattern, r.policy, r.source_rule, r.placement, r.seed_mode);
        }
    }
    if (flags.rust) {
        for (rust.policyRules(&config.adapters)) |r| {
            try upsertPolicyRule(allocator, &list, r.rel_pattern, r.policy, r.source_rule, r.placement, r.seed_mode);
        }
    }
    if (flags.zig) {
        for (zig_lang.policyRules(&config.adapters)) |r| {
            try upsertPolicyRule(allocator, &list, r.rel_pattern, r.policy, r.source_rule, r.placement, r.seed_mode);
        }
    }

    // 3. `.metafs.json` seed_include overrides.
    for (config.paths.seed_include) |pat| {
        try upsertPolicyRule(allocator, &list, pat, .cow, "config:.metafs.json", .in_work_tree, .cow_from_parent);
    }

    // 4. `.metafs.json` ephemeral_exclude overrides.
    for (config.paths.ephemeral_exclude) |pat| {
        try upsertPolicyRule(allocator, &list, pat, .ephemeral, "config:.metafs.json", .in_work_tree, .empty);
    }

    // 5. CLI `--exclude` overrides.
    for (extra_excludes) |pat| {
        try upsertPolicyRule(allocator, &list, pat, .ephemeral, "cli:--exclude", .in_work_tree, .empty);
    }

    return .{ .rules = try list.toOwnedSlice(allocator) };
}

/// Merge `METAFS_*` common metadata env vars with all enabled adapters' env plans.
/// Duplicate keys (e.g. `SCCACHE_DIR` across `cpp` fallback and `rust`) are deduplicated in-place.
pub fn composeEnvPlan(
    allocator: std.mem.Allocator,
    io: std.Io,
    ctx: *const types.AdapterContext,
    enabled_ids: []const []const u8,
    base_environ_opt: ?*const std.process.Environ.Map,
    metafs_meta: types.MetafsMetaEnv,
) ResolveError!types.OwnedEnvPlan {
    const flags = try validateAdapterSet(enabled_ids);
    const eff_env = base_environ_opt orelse ctx.environ_map;

    var builder: types.EnvListBuilder = .{};
    errdefer builder.deinit(allocator);

    try builder.putDupe(allocator, "METAFS_NODE_ID", metafs_meta.node_id);
    try builder.putDupe(allocator, "METAFS_NODE_NAME", metafs_meta.node_name);
    try builder.putDupe(allocator, "METAFS_WORK_DIR", metafs_meta.work_dir);
    try builder.putDupe(allocator, "METAFS_BASE_COMMIT", metafs_meta.base_commit orelse "");
    try builder.putDupe(allocator, "METAFS_GIT_HEAD", metafs_meta.git_head orelse "");
    try builder.putDupe(allocator, "METAFS_EPHEMERAL_DIR", metafs_meta.ephemeral_dir);
    const meta_jobs = try std.fmt.allocPrint(allocator, "{d}", .{@max(1, metafs_meta.build_jobs)});
    try builder.putOwnedValue(allocator, "METAFS_BUILD_JOBS", meta_jobs);

    var missing_required = false;

    if (flags.cpp) {
        var plan = try cpp.buildEnv(allocator, io, ctx, eff_env);
        defer plan.deinit(allocator);
        try mergeAdapterEnvInto(&builder, allocator, &plan);
        missing_required = missing_required or plan.missing_cache_tool;
    }
    if (flags.rust) {
        var plan = try rust.buildEnv(allocator, io, ctx, eff_env);
        defer plan.deinit(allocator);
        try mergeAdapterEnvInto(&builder, allocator, &plan);
        missing_required = missing_required or plan.missing_cache_tool;
    }
    if (flags.zig) {
        var plan = try zig_lang.buildEnv(allocator, ctx);
        defer plan.deinit(allocator);
        try mergeAdapterEnvInto(&builder, allocator, &plan);
        missing_required = missing_required or plan.missing_cache_tool;
    }

    return builder.toOwnedEnvPlan(allocator, missing_required);
}

fn mergeAdapterEnvInto(
    dst: *types.EnvListBuilder,
    allocator: std.mem.Allocator,
    src: *const types.OwnedAdapterEnv,
) std.mem.Allocator.Error!void {
    for (src.entries) |entry| {
        try dst.putDupe(allocator, entry.key, entry.value);
    }
    for (src.warnings) |w| {
        try dst.addWarningDupe(allocator, w);
    }
}

pub fn checkAllHealth(
    allocator: std.mem.Allocator,
    io: std.Io,
    enabled_ids: []const []const u8,
    base_environ_opt: ?*const std.process.Environ.Map,
) ResolveError![]types.AdapterHealthReport {
    const flags = try validateAdapterSet(enabled_ids);

    var reports: std.ArrayList(types.AdapterHealthReport) = .empty;
    errdefer {
        for (reports.items) |*r| r.deinit(allocator);
        reports.deinit(allocator);
    }

    if (flags.cpp) {
        var r = try cpp.healthCheck(allocator, io, base_environ_opt);
        errdefer r.deinit(allocator);
        try reports.append(allocator, r);
    }
    if (flags.rust) {
        var r = try rust.healthCheck(allocator, io, base_environ_opt);
        errdefer r.deinit(allocator);
        try reports.append(allocator, r);
    }
    if (flags.zig) {
        var r = try zig_lang.healthCheck(allocator, io, base_environ_opt);
        errdefer r.deinit(allocator);
        try reports.append(allocator, r);
    }

    return reports.toOwnedSlice(allocator);
}

const AdapterFlags = struct {
    cpp: bool = false,
    rust: bool = false,
    zig: bool = false,
};

fn validateAdapterSet(ids: []const []const u8) error{UnknownAdapter}!AdapterFlags {
    var flags: AdapterFlags = .{};
    for (ids) |id| {
        if (std.mem.eql(u8, id, cpp.adapter_id)) {
            flags.cpp = true;
        } else if (std.mem.eql(u8, id, rust.adapter_id)) {
            flags.rust = true;
        } else if (std.mem.eql(u8, id, zig_lang.adapter_id)) {
            flags.zig = true;
        } else {
            return error.UnknownAdapter;
        }
    }
    return flags;
}

fn isValidPosixEnvKey(key: []const u8) bool {
    if (key.len == 0) return false;
    const first = key[0];
    if (!((first >= 'A' and first <= 'Z') or (first >= 'a' and first <= 'z') or first == '_')) {
        return false;
    }
    for (key[1..]) |ch| {
        if (!((ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '_')) {
            return false;
        }
    }
    return true;
}

fn needsDotenvQuotes(value: []const u8) bool {
    for (value) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or
            ch == '"' or ch == '\'' or ch == '\\' or ch == '#' or
            ch == '$' or ch == '`')
        {
            return true;
        }
    }
    return false;
}

/// Format env entries as `.dotenv`, POSIX `.sh` (`export KEY='...'` with `'\''` escaping), or `.json`.
pub fn formatEnv(
    allocator: std.mem.Allocator,
    entries: []const core.EnvEntry,
    format: types.EnvFormat,
) FormatError![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;

    switch (format) {
        .dotenv => {
            for (entries) |entry| {
                if (!isValidPosixEnvKey(entry.key)) return error.InvalidEnvKey;
                w.writeAll(entry.key) catch return error.OutOfMemory;
                w.writeByte('=') catch return error.OutOfMemory;
                if (needsDotenvQuotes(entry.value)) {
                    w.writeByte('"') catch return error.OutOfMemory;
                    for (entry.value) |ch| {
                        switch (ch) {
                            '\\' => w.writeAll("\\\\") catch return error.OutOfMemory,
                            '"' => w.writeAll("\\\"") catch return error.OutOfMemory,
                            '\n' => w.writeAll("\\n") catch return error.OutOfMemory,
                            '\r' => w.writeAll("\\r") catch return error.OutOfMemory,
                            '$' => w.writeAll("\\$") catch return error.OutOfMemory,
                            '`' => w.writeAll("\\`") catch return error.OutOfMemory,
                            else => w.writeByte(ch) catch return error.OutOfMemory,
                        }
                    }
                    w.writeByte('"') catch return error.OutOfMemory;
                } else {
                    w.writeAll(entry.value) catch return error.OutOfMemory;
                }
                w.writeByte('\n') catch return error.OutOfMemory;
            }
        },
        .sh => {
            for (entries) |entry| {
                if (!isValidPosixEnvKey(entry.key)) return error.InvalidEnvKey;
                w.writeAll("export ") catch return error.OutOfMemory;
                w.writeAll(entry.key) catch return error.OutOfMemory;
                w.writeAll("='") catch return error.OutOfMemory;
                for (entry.value) |ch| {
                    if (ch == '\'') {
                        w.writeAll("'\\''") catch return error.OutOfMemory;
                    } else {
                        w.writeByte(ch) catch return error.OutOfMemory;
                    }
                }
                w.writeAll("'\n") catch return error.OutOfMemory;
            }
        },
        .json => {
            var jw: std.json.Stringify = .{ .writer = w, .options = .{} };
            jw.beginObject() catch return error.OutOfMemory;
            for (entries) |entry| {
                jw.objectField(entry.key) catch return error.OutOfMemory;
                jw.write(entry.value) catch return error.OutOfMemory;
            }
            jw.endObject() catch return error.OutOfMemory;
            w.writeByte('\n') catch return error.OutOfMemory;
        },
    }

    return aw.toOwnedSlice() catch return error.OutOfMemory;
}

test "detectAdapters and resolveAdapters cover multi-language and unknown adapter error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Cargo.toml", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "CMakeLists.txt", .data = "" });
    const root_abs = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(root_abs);

    // Sorted canonical order regardless of creation order.
    const detected = try detectAdapters(gpa, io, root_abs);
    defer types.deinitAdapterIds(gpa, detected);
    try std.testing.expectEqual(@as(usize, 3), detected.len);
    try std.testing.expectEqualStrings("cpp", detected[0]);
    try std.testing.expectEqualStrings("rust", detected[1]);
    try std.testing.expectEqualStrings("zig", detected[2]);

    // CLI override beats config, deduplicates, and sorts.
    const cfg_list = [_][]const u8{"cpp"};
    const cli_list = [_][]const u8{ "zig", "rust", "zig" };
    const resolved = try resolveAdapters(gpa, io, root_abs, &cfg_list, &cli_list);
    defer types.deinitAdapterIds(gpa, resolved);
    try std.testing.expectEqual(@as(usize, 2), resolved.len);
    try std.testing.expectEqualStrings("rust", resolved[0]);
    try std.testing.expectEqualStrings("zig", resolved[1]);

    // Explicit empty config slice disables auto-detect.
    const empty_list = [_][]const u8{};
    const resolved_empty = try resolveAdapters(gpa, io, root_abs, &empty_list, null);
    defer types.deinitAdapterIds(gpa, resolved_empty);
    try std.testing.expectEqual(@as(usize, 0), resolved_empty.len);

    // Unknown adapter id rejected cleanly.
    const bad = [_][]const u8{"python"};
    try std.testing.expectError(error.UnknownAdapter, resolveAdapters(gpa, io, root_abs, null, &bad));
    try std.testing.expectError(error.UnknownAdapter, resolveAdapters(gpa, io, root_abs, &bad, null));
}

test "composePolicyRules merges builtin .git, adapters, .metafs.json, and CLI --exclude" {
    const gpa = std.testing.allocator;
    const cfg: core.MetafsConfig = .{
        .adapters = .{ .rust = .{ .warm_target_cow = true }, .zig = .{ .warm_cache_cow = true } },
        .paths = .{
            .seed_include = &.{ ".env.local", "config/local.yaml" },
            .ephemeral_exclude = &.{ "out/temp-bench", ".git" }, // attempt to override .git must be ignored
        },
    };
    const enabled = [_][]const u8{ "cpp", "rust", "zig" };
    const extra_excludes = [_][]const u8{ ".claude", "out/temp-bench" };

    var composed = try composePolicyRules(gpa, &enabled, &cfg, &extra_excludes);
    defer composed.deinit(gpa);

    // Expected unique rules: .git + (build/, cmake-build-*, out/build/) + target/ + (.zig-cache/, zig-out/)
    // + (.env.local, config/local.yaml) + out/temp-bench + .claude = 11.
    try std.testing.expectEqual(@as(usize, 11), composed.rules.len);

    // Builtin .git must remain immutable at index 0.
    try std.testing.expectEqualStrings(".git", composed.rules[0].rel_pattern);
    try std.testing.expectEqual(core.PolicyKind.excluded_git, composed.rules[0].policy);
    try std.testing.expectEqualStrings("builtin:git", composed.rules[0].source_rule);

    var saw_target_warm = false;
    var saw_zig_warm = false;
    var saw_seed_env = false;
    var saw_claude = false;
    var saw_temp_bench_cli = false;
    for (composed.rules) |rule| {
        if (std.mem.eql(u8, rule.rel_pattern, "target/")) {
            saw_target_warm = (rule.seed_mode == .cow_from_warm_base and rule.placement == .in_work_tree);
        } else if (std.mem.eql(u8, rule.rel_pattern, ".zig-cache/")) {
            saw_zig_warm = (rule.seed_mode == .cow_from_warm_base and rule.placement == .in_work_tree);
        } else if (std.mem.eql(u8, rule.rel_pattern, ".env.local")) {
            saw_seed_env = (rule.policy == .cow and std.mem.eql(u8, rule.source_rule, "config:.metafs.json"));
        } else if (std.mem.eql(u8, rule.rel_pattern, ".claude")) {
            saw_claude = (rule.policy == .ephemeral and std.mem.eql(u8, rule.source_rule, "cli:--exclude"));
        } else if (std.mem.eql(u8, rule.rel_pattern, "out/temp-bench")) {
            saw_temp_bench_cli = (rule.policy == .ephemeral and std.mem.eql(u8, rule.source_rule, "cli:--exclude"));
        }
    }
    try std.testing.expect(saw_target_warm);
    try std.testing.expect(saw_zig_warm);
    try std.testing.expect(saw_seed_env);
    try std.testing.expect(saw_claude);
    try std.testing.expect(saw_temp_bench_cli);
}

test "composeEnvPlan merges METAFS_* and deduplicates SCCACHE_DIR across adapters" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var f = try tmp.dir.createFile(io, "sccache", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/bin/sh\nexit 0\n");
        if (std.Io.File.Permissions.has_executable_bit) {
            try f.setPermissions(io, .fromMode(0o755));
        }
    }
    const bin_abs = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(bin_abs);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", bin_abs);

    const cfg: core.AdapterConfig = .{ .rust = .{ .warm_target_cow = false } };
    const ctx: types.AdapterContext = .{
        .repo_root = "/repo",
        .work_dir = "/ws/m1/work",
        .ephemeral_dir = "/ws/m1/eph",
        .cache_root = "/cache",
        .build_jobs = 5,
        .config = &cfg,
    };
    const meta: types.MetafsMetaEnv = .{
        .node_id = "n_123",
        .node_name = "agent-1",
        .work_dir = "/ws/m1/work",
        .base_commit = "abc123",
        .git_head = "def456",
        .ephemeral_dir = "/ws/m1/eph",
        .build_jobs = 5,
    };

    const enabled = [_][]const u8{ "cpp", "rust", "zig", "cpp" };
    var plan = try composeEnvPlan(gpa, io, &ctx, &enabled, &env, meta);
    defer plan.deinit(gpa);

    try std.testing.expect(!plan.missing_required_tools);
    try std.testing.expectEqualStrings("n_123", plan.get("METAFS_NODE_ID").?);
    try std.testing.expectEqualStrings("agent-1", plan.get("METAFS_NODE_NAME").?);
    try std.testing.expectEqualStrings("/ws/m1/work", plan.get("METAFS_WORK_DIR").?);
    try std.testing.expectEqualStrings("abc123", plan.get("METAFS_BASE_COMMIT").?);
    try std.testing.expectEqualStrings("def456", plan.get("METAFS_GIT_HEAD").?);
    try std.testing.expectEqualStrings("/ws/m1/eph", plan.get("METAFS_EPHEMERAL_DIR").?);
    try std.testing.expectEqualStrings("5", plan.get("METAFS_BUILD_JOBS").?);
    try std.testing.expectEqualStrings("false", plan.get("SCCACHE_DIRECT").?);
    try std.testing.expectEqualStrings("/cache/zig-global", plan.get("ZIG_GLOBAL_CACHE_DIR").?);

    // Ensure no duplicate keys (especially SCCACHE_DIR emitted by both cpp fallback and rust).
    var sccache_dir_count: usize = 0;
    for (plan.entries, 0..) |a, i| {
        if (std.mem.eql(u8, a.key, "SCCACHE_DIR")) sccache_dir_count += 1;
        for (plan.entries[i + 1 ..]) |b| {
            try std.testing.expect(!std.mem.eql(u8, a.key, b.key));
        }
    }
    try std.testing.expectEqual(@as(usize, 1), sccache_dir_count);
    // Warnings: 1 from cpp sccache fallback + 1 from rust warm_target_cow=false.
    try std.testing.expectEqual(@as(usize, 2), plan.warnings.len);
}

test "formatEnv handles sh single-quote escaping, dotenv quoting, and json output" {
    const gpa = std.testing.allocator;
    const entries = [_]core.EnvEntry{
        .{ .key = "PLAIN", .value = "ok_123" },
        .{ .key = "TRICKY", .value = "it's $HOME `id` with spaces" },
    };

    const sh_out = try formatEnv(gpa, &entries, .sh);
    defer gpa.free(sh_out);
    try std.testing.expectEqualStrings(
        "export PLAIN='ok_123'\nexport TRICKY='it'\\''s $HOME `id` with spaces'\n",
        sh_out,
    );

    const dotenv_out = try formatEnv(gpa, &entries, .dotenv);
    defer gpa.free(dotenv_out);
    try std.testing.expectEqualStrings(
        "PLAIN=ok_123\nTRICKY=\"it's \\$HOME \\`id\\` with spaces\"\n",
        dotenv_out,
    );

    const json_out = try formatEnv(gpa, &entries, .json);
    defer gpa.free(json_out);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, json_out, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ok_123", parsed.value.object.get("PLAIN").?.string);
    try std.testing.expectEqualStrings("it's $HOME `id` with spaces", parsed.value.object.get("TRICKY").?.string);

    const bad_entries = [_]core.EnvEntry{.{ .key = "BAD;KEY", .value = "v" }};
    try std.testing.expectError(error.InvalidEnvKey, formatEnv(gpa, &bad_entries, .sh));
}

test "checkAllHealth reports missing and present tools cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var f = try tmp.dir.createFile(io, "zig", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/bin/sh\nexit 0\n");
        if (std.Io.File.Permissions.has_executable_bit) {
            try f.setPermissions(io, .fromMode(0o755));
        }
    }
    const bin_abs = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(bin_abs);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", bin_abs);

    const enabled = [_][]const u8{ "cpp", "rust", "zig" };
    const reports = try checkAllHealth(gpa, io, &enabled, &env);
    defer types.deinitHealthReports(gpa, reports);

    try std.testing.expectEqual(@as(usize, 3), reports.len);
    try std.testing.expectEqualStrings("cpp", reports[0].adapter_id);
    try std.testing.expect(!reports[0].ok);
    try std.testing.expect(reports[0].missing_cache_tool);
    try std.testing.expectEqualStrings("rust", reports[1].adapter_id);
    try std.testing.expect(!reports[1].ok);
    try std.testing.expectEqualStrings("zig", reports[2].adapter_id);
    try std.testing.expect(reports[2].ok);
}

test "composePolicyRules, composeEnvPlan, and formatEnv have no double-free or leak under OOM" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var f = try tmp.dir.createFile(io, "sccache", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/bin/sh\nexit 0\n");
        if (std.Io.File.Permissions.has_executable_bit) {
            try f.setPermissions(io, .fromMode(0o755));
        }
    }
    const bin_abs = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(bin_abs);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", bin_abs);

    const policy_fn = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const cfg: core.MetafsConfig = .{
                .adapters = .{ .rust = .{ .warm_target_cow = true } },
                .paths = .{
                    .seed_include = &.{ ".env.local", "config/local.yaml" },
                    .ephemeral_exclude = &.{ "out/temp-bench", ".git" },
                },
            };
            const enabled = [_][]const u8{ "cpp", "rust", "zig" };
            const extra_excludes = [_][]const u8{ ".claude", "out/temp-bench" };
            var composed = try composePolicyRules(allocator, &enabled, &cfg, &extra_excludes);
            defer composed.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 11), composed.rules.len);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(gpa, policy_fn, .{});

    const env_fn = struct {
        fn run(allocator: std.mem.Allocator, io_arg: std.Io, env_arg: *const std.process.Environ.Map) !void {
            const cfg: core.AdapterConfig = .{ .rust = .{ .warm_target_cow = false } };
            const ctx: types.AdapterContext = .{
                .repo_root = "/repo",
                .work_dir = "/ws/oom/work",
                .ephemeral_dir = "/ws/oom/eph",
                .cache_root = "/cache",
                .build_jobs = 4,
                .config = &cfg,
            };
            const meta: types.MetafsMetaEnv = .{
                .node_id = "n_oom",
                .node_name = "agent-oom",
                .work_dir = "/ws/oom/work",
                .base_commit = "abc123",
                .git_head = "def456",
                .ephemeral_dir = "/ws/oom/eph",
                .build_jobs = 4,
            };
            const enabled = [_][]const u8{ "cpp", "rust", "zig" };
            var plan = try composeEnvPlan(allocator, io_arg, &ctx, &enabled, env_arg, meta);
            defer plan.deinit(allocator);
            try std.testing.expect(plan.get("SCCACHE_DIR") != null);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(gpa, env_fn, .{ io, &env });

    const format_fn = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const entries = [_]core.EnvEntry{
                .{ .key = "PLAIN", .value = "ok_123" },
                .{ .key = "TRICKY", .value = "it's $HOME `id` \"quoted\" \\\n line2" },
            };
            const formats = [_]types.EnvFormat{ .dotenv, .sh, .json };
            for (formats) |fmt| {
                const out = try formatEnv(allocator, &entries, fmt);
                defer allocator.free(out);
                try std.testing.expect(out.len > 0);
            }
        }
    }.run;
    try std.testing.checkAllAllocationFailures(gpa, format_fn, .{});
}
