//! Language adapter vtable interface (DESIGN.md §6.1, Gate 0 v1.1).
//! Dependency rule (DESIGN.md §2.2): depends ONLY on `core`.

const std = @import("std");
const core = @import("core");

pub const AdapterConfig = core.AdapterConfig;
pub const PolicyRule = core.PolicyRule;
pub const Placement = core.Placement;
pub const SeedMode = core.SeedMode;
pub const AdapterEnvPlan = core.AdapterEnvPlan;
pub const AdapterHealth = core.AdapterHealth;

pub const AdapterContext = struct {
    repo_root: []const u8,
    work_dir: []const u8,
    ephemeral_dir: []const u8,
    cache_root: []const u8,
    build_jobs: u32,
    config: *const AdapterConfig,
};

pub const LanguageAdapter = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        id: *const fn (ptr: *anyopaque) []const u8,
        detect: *const fn (ptr: *anyopaque, repo_root: []const u8) bool,
        policyRules: *const fn (ptr: *anyopaque) []const PolicyRule,
        buildEnv: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, ctx: *const AdapterContext) anyerror!AdapterEnvPlan,
        healthCheck: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator) AdapterHealth,
    };

    pub fn id(self: LanguageAdapter) []const u8 {
        return self.vtable.id(self.ptr);
    }

    pub fn detect(self: LanguageAdapter, repo_root: []const u8) bool {
        return self.vtable.detect(self.ptr, repo_root);
    }

    pub fn policyRules(self: LanguageAdapter) []const PolicyRule {
        return self.vtable.policyRules(self.ptr);
    }

    pub fn buildEnv(
        self: LanguageAdapter,
        allocator: std.mem.Allocator,
        ctx: *const AdapterContext,
    ) anyerror!AdapterEnvPlan {
        return self.vtable.buildEnv(self.ptr, allocator, ctx);
    }

    pub fn healthCheck(self: LanguageAdapter, allocator: std.mem.Allocator) AdapterHealth {
        return self.vtable.healthCheck(self.ptr, allocator);
    }
};

test "LanguageAdapter vtable dispatch with orthogonal placement and seed_mode" {
    const Dummy = struct {
        const rules = [_]PolicyRule{
            .{
                .rel_pattern = "zig-out/",
                .policy = .ephemeral,
                .source_rule = "adapter:zig",
                .placement = .in_work_tree,
                .seed_mode = .empty,
            },
        };

        fn id(_: *anyopaque) []const u8 {
            return "zig";
        }
        fn detect(_: *anyopaque, _: []const u8) bool {
            return true;
        }
        fn policyRules(_: *anyopaque) []const PolicyRule {
            return &rules;
        }
        fn buildEnv(_: *anyopaque, _: std.mem.Allocator, _: *const AdapterContext) anyerror!AdapterEnvPlan {
            return .{};
        }
        fn healthCheck(_: *anyopaque, _: std.mem.Allocator) AdapterHealth {
            return .{ .ok = true, .summary = "ok" };
        }

        const vtable: LanguageAdapter.VTable = .{
            .id = id,
            .detect = detect,
            .policyRules = policyRules,
            .buildEnv = buildEnv,
            .healthCheck = healthCheck,
        };
    };

    var dummy: u8 = 0;
    const adapter: LanguageAdapter = .{ .ptr = @ptrCast(&dummy), .vtable = &Dummy.vtable };
    const cfg: AdapterConfig = .{};
    const ctx: AdapterContext = .{
        .repo_root = "/repo",
        .work_dir = "/ws/work",
        .ephemeral_dir = "/ws/ephemeral",
        .cache_root = "/cache",
        .build_jobs = 4,
        .config = &cfg,
    };

    try std.testing.expectEqualStrings("zig", adapter.id());
    try std.testing.expect(adapter.detect("/repo"));
    const rules = adapter.policyRules();
    try std.testing.expectEqual(@as(usize, 1), rules.len);
    try std.testing.expectEqual(Placement.in_work_tree, rules[0].placement);
    try std.testing.expectEqual(SeedMode.empty, rules[0].seed_mode);
    const plan = try adapter.buildEnv(std.testing.allocator, &ctx);
    try std.testing.expectEqual(@as(usize, 0), plan.entries.len);
    try std.testing.expect(adapter.healthCheck(std.testing.allocator).ok);
}
