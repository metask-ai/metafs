//! Core domain model, error codes, configuration schema, and state machine rules.
//! Dependency rule (DESIGN.md §2.2): depends ONLY on Zig `std`.

const std = @import("std");

pub const app_version: []const u8 = "0.1.0";
pub const schema_version: u32 = 1;

pub const NodeState = enum {
    creating,
    ready,
    committed,
    pruning,
    pruned,
    corrupted,

    pub fn asString(self: NodeState) []const u8 {
        return @tagName(self);
    }

    pub fn canTransitionTo(self: NodeState, next: NodeState) bool {
        // Matches DESIGN.md §3.2 legal transition table verbatim.
        return switch (self) {
            .creating => next == .ready or next == .corrupted,
            .ready => next == .committed or next == .pruning,
            .committed => next == .ready or next == .pruning,
            .pruning => next == .pruned,
            .pruned => false,
            .corrupted => next == .pruning,
        };
    }
};

pub const BackendKind = enum {
    apfs_clonefile,
    linux_ficlone,
    linux_btrfs_subvol,
    copy_fallback,

    pub fn dbName(self: BackendKind) []const u8 {
        return switch (self) {
            .apfs_clonefile => "clonefile",
            .linux_ficlone => "ficlone",
            .linux_btrfs_subvol => "btrfs_subvol",
            .copy_fallback => "copy_fallback",
        };
    }
};

pub const PolicyKind = enum {
    cow,
    excluded_git,
    ephemeral,
    fallback_copy,
    shared_cache,

    pub fn asString(self: PolicyKind) []const u8 {
        return @tagName(self);
    }
};

/// Standard CLI exit codes per DESIGN.md §7.2.
pub const ExitCode = enum(u8) {
    ok = 0,
    general_error = 1,
    usage_or_config = 2,
    state_conflict = 3,
    git_conflict = 4,
    env_missing = 5,
    slot_timeout = 6,
};

pub const PolicyRule = struct {
    rel_pattern: []const u8,
    policy: PolicyKind,
    source_rule: []const u8,
};

pub const CompiledPolicy = struct {
    rules: []const PolicyRule = &.{},
};

pub const RustAdapterConfig = struct {
    warm_target_cow: bool = false,
};

pub const AdapterConfig = struct {
    enabled: ?[]const []const u8 = null,
    rust: RustAdapterConfig = .{},
};

pub const PathsConfig = struct {
    seed_include: []const []const u8 = &.{},
    ephemeral_exclude: []const []const u8 = &.{},
};

pub const BuildConfig = struct {
    mem_per_job_mb: u32 = 900,
    max_jobs_per_ws: u32 = 0,
};

/// Declarative `.metafs.json` repository override schema (DESIGN.md §6.1).
pub const MetafsConfig = struct {
    version: u32 = 1,
    adapters: AdapterConfig = .{},
    paths: PathsConfig = .{},
    build: BuildConfig = .{},
};

pub const EnvEntry = struct {
    key: []const u8,
    value: []const u8,
};

pub const AdapterEnvPlan = struct {
    entries: []const EnvEntry = &.{},
    warnings: []const []const u8 = &.{},
};

pub const AdapterHealth = struct {
    ok: bool,
    summary: []const u8,
};

pub fn parseConfig(
    allocator: std.mem.Allocator,
    json_bytes: []const u8,
) std.json.ParseError(std.json.Scanner)!std.json.Parsed(MetafsConfig) {
    return std.json.parseFromSlice(MetafsConfig, allocator, json_bytes, .{
        .ignore_unknown_fields = false,
    });
}

test "parse minimal and full MetafsConfig" {
    const gpa = std.testing.allocator;

    const full_json =
        \\{
        \\  "version": 1,
        \\  "adapters": {
        \\    "enabled": ["rust", "cpp", "zig"],
        \\    "rust": { "warm_target_cow": false }
        \\  },
        \\  "paths": {
        \\    "seed_include": [".env.local", "config/local.yaml"],
        \\    "ephemeral_exclude": ["out/temp-bench"]
        \\  },
        \\  "build": {
        \\    "mem_per_job_mb": 900,
        \\    "max_jobs_per_ws": 8
        \\  }
        \\}
    ;
    var parsed = try parseConfig(gpa, full_json);
    defer parsed.deinit();

    try std.testing.expectEqual(@as(u32, 1), parsed.value.version);
    try std.testing.expect(parsed.value.adapters.enabled != null);
    try std.testing.expectEqual(@as(usize, 3), parsed.value.adapters.enabled.?.len);
    try std.testing.expectEqualStrings("rust", parsed.value.adapters.enabled.?[0]);
    try std.testing.expect(!parsed.value.adapters.rust.warm_target_cow);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.paths.seed_include.len);
    try std.testing.expectEqual(@as(u32, 900), parsed.value.build.mem_per_job_mb);
    try std.testing.expectEqual(@as(u32, 8), parsed.value.build.max_jobs_per_ws);

    var defaults = try parseConfig(gpa, "{}");
    defer defaults.deinit();
    try std.testing.expectEqual(@as(u32, 1), defaults.value.version);
    try std.testing.expect(defaults.value.adapters.enabled == null);
    try std.testing.expect(!defaults.value.adapters.rust.warm_target_cow);
    try std.testing.expectEqual(@as(u32, 0), defaults.value.build.max_jobs_per_ws);
}

test "NodeState transitions and ExitCode values" {
    try std.testing.expect(NodeState.creating.canTransitionTo(.ready));
    try std.testing.expect(NodeState.ready.canTransitionTo(.committed));
    try std.testing.expect(NodeState.committed.canTransitionTo(.ready));
    try std.testing.expect(!NodeState.pruned.canTransitionTo(.ready));
    try std.testing.expect(NodeState.corrupted.canTransitionTo(.pruning));

    try std.testing.expectEqual(@as(u8, 0), @intFromEnum(ExitCode.ok));
    try std.testing.expectEqual(@as(u8, 2), @intFromEnum(ExitCode.usage_or_config));
    try std.testing.expectEqual(@as(u8, 6), @intFromEnum(ExitCode.slot_timeout));
    try std.testing.expectEqualStrings("clonefile", BackendKind.apfs_clonefile.dbName());
}
