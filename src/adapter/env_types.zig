//! Shared owned env/health/policy result types for MetaFS language adapters.

const std = @import("std");
const core = @import("core");

pub const AdapterConfig = core.AdapterConfig;
pub const PolicyRule = core.PolicyRule;
pub const Placement = core.Placement;
pub const SeedMode = core.SeedMode;
pub const EnvEntry = core.EnvEntry;
pub const AdapterEnvPlan = core.AdapterEnvPlan;
pub const AdapterHealth = core.AdapterHealth;

pub const AdapterContext = struct {
    repo_root: []const u8,
    work_dir: []const u8,
    ephemeral_dir: []const u8,
    cache_root: []const u8,
    build_jobs: u32,
    config: *const AdapterConfig,
    /// Optional `std.Io` handle for vtable callers that want PATH tool discovery.
    io: ?std.Io = null,
    /// Optional caller environment map for PATH lookup and flag preservation.
    environ_map: ?*const std.process.Environ.Map = null,
};

pub const OwnedAdapterEnv = struct {
    entries: []EnvEntry = &.{},
    warnings: [][]u8 = &.{},
    missing_cache_tool: bool = false,

    pub fn get(self: *const OwnedAdapterEnv, key: []const u8) ?[]const u8 {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.value;
        }
        return null;
    }

    pub fn deinit(self: *OwnedAdapterEnv, allocator: std.mem.Allocator) void {
        for (self.entries) |entry| {
            allocator.free(entry.key);
            allocator.free(entry.value);
        }
        allocator.free(self.entries);
        for (self.warnings) |w| {
            allocator.free(w);
        }
        allocator.free(self.warnings);
        self.* = .{};
    }
};

pub const OwnedEnvPlan = struct {
    entries: []EnvEntry = &.{},
    warnings: [][]u8 = &.{},
    missing_required_tools: bool = false,

    pub fn get(self: *const OwnedEnvPlan, key: []const u8) ?[]const u8 {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.value;
        }
        return null;
    }

    pub fn deinit(self: *OwnedEnvPlan, allocator: std.mem.Allocator) void {
        for (self.entries) |entry| {
            allocator.free(entry.key);
            allocator.free(entry.value);
        }
        allocator.free(self.entries);
        for (self.warnings) |w| {
            allocator.free(w);
        }
        allocator.free(self.warnings);
        self.* = .{};
    }
};

pub const OwnedCompiledPolicy = struct {
    rules: []PolicyRule = &.{},

    pub fn asCompiled(self: *const OwnedCompiledPolicy) core.CompiledPolicy {
        return .{ .rules = self.rules };
    }

    pub fn deinit(self: *OwnedCompiledPolicy, allocator: std.mem.Allocator) void {
        for (self.rules) |rule| {
            allocator.free(rule.rel_pattern);
            allocator.free(rule.source_rule);
        }
        allocator.free(self.rules);
        self.* = .{};
    }
};

pub const AdapterHealthReport = struct {
    adapter_id: []u8,
    ok: bool,
    summary: []u8,
    missing_cache_tool: bool = false,

    pub fn deinit(self: *AdapterHealthReport, allocator: std.mem.Allocator) void {
        allocator.free(self.adapter_id);
        allocator.free(self.summary);
    }
};

pub fn deinitHealthReports(allocator: std.mem.Allocator, reports: []AdapterHealthReport) void {
    for (reports) |*r| {
        r.deinit(allocator);
    }
    allocator.free(reports);
}

pub fn deinitAdapterIds(allocator: std.mem.Allocator, ids: [][]u8) void {
    for (ids) |id| {
        allocator.free(id);
    }
    allocator.free(ids);
}

pub const MetafsMetaEnv = struct {
    node_id: []const u8,
    node_name: []const u8,
    work_dir: []const u8,
    base_commit: ?[]const u8 = null,
    git_head: ?[]const u8 = null,
    ephemeral_dir: []const u8,
    build_jobs: u32,
};

pub const EnvFormat = enum {
    dotenv,
    sh,
    json,
};

/// Builder helper for owned `EnvEntry` lists with automatic `errdefer` cleanup.
pub const EnvListBuilder = struct {
    entries: std.ArrayList(EnvEntry) = .empty,
    warnings: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *EnvListBuilder, allocator: std.mem.Allocator) void {
        for (self.entries.items) |entry| {
            allocator.free(entry.key);
            allocator.free(entry.value);
        }
        self.entries.deinit(allocator);
        for (self.warnings.items) |w| {
            allocator.free(w);
        }
        self.warnings.deinit(allocator);
    }

    pub fn putDupe(self: *EnvListBuilder, allocator: std.mem.Allocator, key: []const u8, value: []const u8) std.mem.Allocator.Error!void {
        const owned_value = try allocator.dupe(u8, value);
        try self.putOwnedValue(allocator, key, owned_value);
    }

    /// Upsert `key` with an already-allocated `owned_value` (takes ownership even on error).
    pub fn putOwnedValue(self: *EnvListBuilder, allocator: std.mem.Allocator, key: []const u8, owned_value: []u8) std.mem.Allocator.Error!void {
        for (self.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.key, key)) {
                allocator.free(entry.value);
                entry.value = owned_value;
                return;
            }
        }
        const owned_key = allocator.dupe(u8, key) catch |err| {
            allocator.free(owned_value);
            return err;
        };
        errdefer {
            allocator.free(owned_key);
            allocator.free(owned_value);
        }
        try self.entries.append(allocator, .{ .key = owned_key, .value = owned_value });
    }

    pub fn addWarningDupe(self: *EnvListBuilder, allocator: std.mem.Allocator, msg: []const u8) std.mem.Allocator.Error!void {
        const owned = try allocator.dupe(u8, msg);
        errdefer allocator.free(owned);
        try self.warnings.append(allocator, owned);
    }

    pub fn toOwnedAdapterEnv(self: *EnvListBuilder, allocator: std.mem.Allocator, missing_cache_tool: bool) std.mem.Allocator.Error!OwnedAdapterEnv {
        const entries = try self.entries.toOwnedSlice(allocator);
        errdefer {
            for (entries) |entry| {
                allocator.free(entry.key);
                allocator.free(entry.value);
            }
            allocator.free(entries);
        }
        const warnings = try self.warnings.toOwnedSlice(allocator);
        return .{
            .entries = entries,
            .warnings = warnings,
            .missing_cache_tool = missing_cache_tool,
        };
    }

    pub fn toOwnedEnvPlan(self: *EnvListBuilder, allocator: std.mem.Allocator, missing_required_tools: bool) std.mem.Allocator.Error!OwnedEnvPlan {
        const entries = try self.entries.toOwnedSlice(allocator);
        errdefer {
            for (entries) |entry| {
                allocator.free(entry.key);
                allocator.free(entry.value);
            }
            allocator.free(entries);
        }
        const warnings = try self.warnings.toOwnedSlice(allocator);
        return .{
            .entries = entries,
            .warnings = warnings,
            .missing_required_tools = missing_required_tools,
        };
    }
};

test "EnvListBuilder has no double-free or leak under OOM" {
    const impl = struct {
        fn run(allocator: std.mem.Allocator) !void {
            {
                var builder: EnvListBuilder = .{};
                defer builder.deinit(allocator);

                try builder.putDupe(allocator, "KEY_A", "val_a");
                // Upsert via putDupe (exercises existing-key path with ownership transfer).
                try builder.putDupe(allocator, "KEY_A", "val_a_v2");

                const owned_new = try allocator.dupe(u8, "val_b");
                try builder.putOwnedValue(allocator, "KEY_B", owned_new);

                const owned_upsert = try allocator.dupe(u8, "val_b_v2");
                try builder.putOwnedValue(allocator, "KEY_B", owned_upsert);

                try builder.addWarningDupe(allocator, "warn one");
                try builder.addWarningDupe(allocator, "warn two");

                var env = try builder.toOwnedAdapterEnv(allocator, true);
                defer env.deinit(allocator);
                try std.testing.expectEqual(@as(usize, 2), env.entries.len);
                try std.testing.expectEqualStrings("val_a_v2", env.get("KEY_A").?);
                try std.testing.expectEqualStrings("val_b_v2", env.get("KEY_B").?);
                try std.testing.expectEqual(@as(usize, 2), env.warnings.len);
                try std.testing.expect(env.missing_cache_tool);
            }

            {
                var builder: EnvListBuilder = .{};
                defer builder.deinit(allocator);

                try builder.putDupe(allocator, "PLAN_KEY", "plan_val");
                const owned_p = try allocator.dupe(u8, "plan_owned");
                try builder.putOwnedValue(allocator, "PLAN_OWNED", owned_p);
                try builder.addWarningDupe(allocator, "plan warn");

                var plan = try builder.toOwnedEnvPlan(allocator, true);
                defer plan.deinit(allocator);
                try std.testing.expectEqual(@as(usize, 2), plan.entries.len);
                try std.testing.expectEqualStrings("plan_val", plan.get("PLAN_KEY").?);
                try std.testing.expectEqualStrings("plan_owned", plan.get("PLAN_OWNED").?);
                try std.testing.expectEqual(@as(usize, 1), plan.warnings.len);
                try std.testing.expect(plan.missing_required_tools);
            }
        }
    }.run;

    try std.testing.checkAllAllocationFailures(std.testing.allocator, impl, .{});
}
