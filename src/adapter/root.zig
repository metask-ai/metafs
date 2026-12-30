//! Phase-1 pluggable language adapters (C/C++, Rust, Zig) and composition APIs.
//! Dependency rule (DESIGN.md §2.2): depends ONLY on `core` (pure Zig, no libc).

const std = @import("std");
const core = @import("core");

pub const tool_discovery = @import("tool_discovery.zig");
pub const env_types = @import("env_types.zig");
pub const cpp = @import("cpp.zig");
pub const rust = @import("rust.zig");
pub const zig_lang = @import("zig_lang.zig");
pub const registry = @import("registry.zig");

pub const AdapterConfig = core.AdapterConfig;
pub const PolicyRule = core.PolicyRule;
pub const Placement = core.Placement;
pub const SeedMode = core.SeedMode;
pub const EnvEntry = core.EnvEntry;
pub const AdapterEnvPlan = core.AdapterEnvPlan;
pub const AdapterHealth = core.AdapterHealth;

pub const AdapterContext = env_types.AdapterContext;
pub const OwnedAdapterEnv = env_types.OwnedAdapterEnv;
pub const OwnedEnvPlan = env_types.OwnedEnvPlan;
pub const OwnedCompiledPolicy = env_types.OwnedCompiledPolicy;
pub const AdapterHealthReport = env_types.AdapterHealthReport;
pub const MetafsMetaEnv = env_types.MetafsMetaEnv;
pub const EnvFormat = env_types.EnvFormat;
pub const deinitHealthReports = env_types.deinitHealthReports;
pub const deinitAdapterIds = env_types.deinitAdapterIds;

pub const findToolInPath = tool_discovery.findToolInPath;
pub const computeRustWarmKey = rust.computeRustWarmKey;
pub const RustWarmKeyInput = rust.RustWarmKeyInput;
pub const computeRustWarmKeyV2 = rust.computeRustWarmKeyV2;
pub const RustWarmAbiKeyInput = rust.RustWarmAbiKeyInput;
pub const computeRustWarmKeyV3 = rust.computeRustWarmKeyV3;
pub const extractEffectiveRustflags = rust.extractEffectiveRustflags;
pub const ZigWarmKeyInput = zig_lang.ZigWarmKeyInput;
pub const computeZigWarmKeyV1 = zig_lang.computeZigWarmKeyV1;
pub const ZigWarmAbiKeyInput = zig_lang.ZigWarmAbiKeyInput;
pub const computeZigWarmKeyV2 = zig_lang.computeZigWarmKeyV2;

pub const known_adapter_ids = registry.known_adapter_ids;
pub const isKnownAdapter = registry.isKnownAdapter;
pub const detectAdapters = registry.detectAdapters;
pub const resolveAdapters = registry.resolveAdapters;
pub const composePolicyRules = registry.composePolicyRules;
pub const composeEnvPlan = registry.composeEnvPlan;
pub const formatEnv = registry.formatEnv;
pub const checkAllHealth = registry.checkAllHealth;
pub const ResolveError = registry.ResolveError;
pub const FormatError = registry.FormatError;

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

// Ensure all submodules' unit tests are discovered by `zig build test`.
comptime {
    _ = tool_discovery;
    _ = env_types;
    _ = cpp;
    _ = rust;
    _ = zig_lang;
    _ = registry;
}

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
