//! Core domain model, error codes, configuration schema, and state machine rules.
//! Dependency rule (DESIGN.md §2.2): depends ONLY on Zig `std`.

const std = @import("std");
const build_options = @import("build_options");

pub const bindings = @import("bindings.zig");
pub const PortPoolConfig = bindings.PortPoolConfig;
pub const SharedBindingConfig = bindings.SharedBindingConfig;
pub const BindingsConfig = bindings.BindingsConfig;
pub const SlotScope = bindings.SlotScope;
pub const SlotKind = bindings.SlotKind;
pub const SlotKv = bindings.SlotKv;
pub const SlotPoolItem = bindings.SlotPoolItem;
pub const SlotDef = bindings.SlotDef;
pub const SlotsConfig = bindings.SlotsConfig;
pub const FrozenSlotKv = bindings.FrozenSlotKv;
pub const FrozenPort = bindings.FrozenPort;
pub const FrozenDir = bindings.FrozenDir;
pub const FrozenShared = bindings.FrozenShared;
pub const FrozenEnv = bindings.FrozenEnv;
pub const FrozenBindings = bindings.FrozenBindings;
pub const ResolvedSharedInput = bindings.ResolvedSharedInput;
pub const EvaluateInput = bindings.EvaluateInput;
pub const EvaluatedBindings = bindings.EvaluatedBindings;
pub const BindingsError = bindings.BindingsError;
pub const validateBindingsConfig = bindings.validateBindingsConfig;
pub const validateSlotsConfig = bindings.validateSlotsConfig;
pub const formatSlotEnvKey = bindings.formatSlotEnvKey;
pub const expandSlotTemplate = bindings.expandSlotTemplate;
pub const evaluateBindings = bindings.evaluateBindings;

pub const address = @import("address.zig");
pub const AddressError = address.AddressError;
pub const TreeRef = address.TreeRef;
pub const Selector = address.Selector;
pub const SnapshotRef = address.SnapshotRef;
pub const TargetRef = address.TargetRef;
pub const RangeRef = address.RangeRef;
pub const isFullHexSha = address.isFullHexSha;
pub const isHexShaPrefix = address.isHexShaPrefix;
pub const validateWorkspaceName = address.validateWorkspaceName;
pub const validatePinName = address.validatePinName;
pub const parseSelector = address.parseSelector;
pub const parseTree = address.parseTree;
pub const parseSnapshot = address.parseSnapshot;
pub const parseTarget = address.parseTarget;
pub const parseRange = address.parseRange;

pub const effects = @import("effects.zig");
pub const rv = @import("rv.zig");
pub const FacetKind = effects.FacetKind;
pub const SnapshotReason = effects.SnapshotReason;
pub const WorkspaceAction = effects.WorkspaceAction;
pub const SnapshotKind = effects.SnapshotKind;
pub const SnapshotCreated = effects.SnapshotCreated;
pub const RefWritten = effects.RefWritten;
pub const RefDeleted = effects.RefDeleted;
pub const WorkspaceMutated = effects.WorkspaceMutated;
pub const Degradation = effects.Degradation;
pub const Effects = effects.Effects;
pub const EffectsBuilder = effects.EffectsBuilder;

pub const app_version: []const u8 = "1.2.1";
pub const git_commit: []const u8 = build_options.git_commit;
pub const schema_version: u32 = 2;

/// 4-state active node lifecycle (v2): export freshness is derived from
/// `last_export_tree_sha == current_tree_sha`; deletion removes the row in
/// SQLite to logical `absent` (immutable audit retained in `deleted_workspaces`).
pub const NodeState = enum {
    creating,
    ready,
    deleting,
    corrupted,

    pub fn asString(self: NodeState) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(raw: []const u8) ?NodeState {
        return std.meta.stringToEnum(NodeState, raw);
    }

    pub fn canTransitionTo(self: NodeState, next: NodeState) bool {
        return switch (self) {
            .creating => next == .ready or next == .corrupted,
            .ready => next == .deleting or next == .corrupted,
            .deleting => next == .corrupted,
            .corrupted => next == .deleting,
        };
    }
};

pub const OriginKind = enum {
    host,
    workspace,
    snapshot,
    pin,

    pub fn asString(self: OriginKind) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(raw: []const u8) ?OriginKind {
        return std.meta.stringToEnum(OriginKind, raw);
    }
};

/// Filesystem CoW capability detected during `init` / probing (excludes `host_direct`).
pub const CowCapability = enum {
    apfs_clonefile,
    linux_ficlone,
    linux_btrfs_subvol,
    copy_fallback,

    pub fn dbName(self: CowCapability) []const u8 {
        return switch (self) {
            .apfs_clonefile => "clonefile",
            .linux_ficlone => "ficlone",
            .linux_btrfs_subvol => "btrfs_subvol",
            .copy_fallback => "copy_fallback",
        };
    }
};

/// Actual backend recorded for a `workspaces` row (includes `host_direct` for host representations).
pub const BackendUsed = enum {
    host_direct,
    apfs_clonefile,
    linux_ficlone,
    linux_btrfs_subvol,
    copy_fallback,

    pub fn dbName(self: BackendUsed) []const u8 {
        return switch (self) {
            .host_direct => "host_direct",
            .apfs_clonefile => "clonefile",
            .linux_ficlone => "ficlone",
            .linux_btrfs_subvol => "btrfs_subvol",
            .copy_fallback => "copy_fallback",
        };
    }
};

pub const HostDirtyState = enum {
    clean,
    dirty,
    merging,
    rebasing,

    pub fn asString(self: HostDirtyState) []const u8 {
        return @tagName(self);
    }
};

pub const Placement = enum {
    in_work_tree,
    external_dir,

    pub fn asString(self: Placement) []const u8 {
        return @tagName(self);
    }
};

pub const SeedMode = enum {
    empty,
    cow_from_parent,
    cow_from_warm_base,

    pub fn asString(self: SeedMode) []const u8 {
        return @tagName(self);
    }
};

pub const SeedEntryKind = enum {
    file,
    symlink,
    dir,

    pub fn asString(self: SeedEntryKind) []const u8 {
        return @tagName(self);
    }
};

pub const ExportOnto = enum {
    head,
    base,

    pub fn asString(self: ExportOnto) []const u8 {
        return @tagName(self);
    }
};

pub const RollbackFileClass = enum {
    tracked,
    inherited_seed,
    post_clone_ignored,
    untracked,

    pub fn asString(self: RollbackFileClass) []const u8 {
        return @tagName(self);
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

pub const GitShimMode = enum {
    off,
    readonly,

    pub fn asString(self: GitShimMode) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(raw: []const u8) ?GitShimMode {
        if (std.mem.eql(u8, raw, "off")) return .off;
        if (std.mem.eql(u8, raw, "readonly")) return .readonly;
        return null;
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
    placement: Placement = .in_work_tree,
    seed_mode: SeedMode = .empty,
};

pub const CompiledPolicy = struct {
    rules: []const PolicyRule = &.{},
};

pub const RustAdapterConfig = struct {
    warm_target_cow: bool = false,
    warm_profile: []const u8 = "dev",
    warm_target: ?[]const u8 = null,
    warm_features: []const u8 = "",
};

pub const ZigAdapterConfig = struct {
    warm_cache_cow: bool = true,
    warm_step: []const u8 = "",
    warm_optimize: []const u8 = "",
    warm_target: ?[]const u8 = null,
};

pub fn effectiveZigOptimize(opt: []const u8) []const u8 {
    return if (opt.len == 0) "Debug" else opt;
}

pub fn isValidZigOptimize(opt: []const u8) bool {
    return opt.len == 0 or
        std.mem.eql(u8, opt, "Debug") or
        std.mem.eql(u8, opt, "ReleaseSafe") or
        std.mem.eql(u8, opt, "ReleaseFast") or
        std.mem.eql(u8, opt, "ReleaseSmall");
}

pub const AdapterConfig = struct {
    enabled: ?[]const []const u8 = null,
    rust: RustAdapterConfig = .{},
    zig: ZigAdapterConfig = .{},
};

pub const PathsConfig = struct {
    seed_include: []const []const u8 = &.{},
    ephemeral_exclude: []const []const u8 = &.{},
};

pub const BuildConfig = struct {
    mem_per_job_mb: u32 = 900,
    max_jobs_per_ws: u32 = 0,
    /// Total warm cache budget across `.metafs/warm/*` in MiB (`0` disables pruning/eviction).
    warm_max_mb: u64 = 4096,
};

/// Declarative `.metafs.json` repository override schema (DESIGN.md §6.1).
pub const MetafsConfig = struct {
    version: u32 = 1,
    git_shim: []const u8 = "off",
    min_free_disk_mb: u64 = 512,
    adapters: AdapterConfig = .{},
    paths: PathsConfig = .{},
    build: BuildConfig = .{},
    bindings: ?BindingsConfig = null,
    slots: ?SlotsConfig = null,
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
        .allocate = .alloc_always,
    });
}

test "parse minimal and full MetafsConfig" {
    const gpa = std.testing.allocator;

    const full_json =
        \\{
        \\  "version": 1,
        \\  "adapters": {
        \\    "enabled": ["rust", "cpp", "zig"],
        \\    "rust": { "warm_target_cow": false },
        \\    "zig": {
        \\      "warm_cache_cow": true,
        \\      "warm_step": "check",
        \\      "warm_optimize": "ReleaseSafe",
        \\      "warm_target": "x86_64-linux-musl"
        \\    }
        \\  },
        \\  "paths": {
        \\    "seed_include": [".env.local", "config/local.yaml"],
        \\    "ephemeral_exclude": ["out/temp-bench"]
        \\  },
        \\  "build": {
        \\    "mem_per_job_mb": 900,
        \\    "max_jobs_per_ws": 8,
        \\    "warm_max_mb": 2048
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
    try std.testing.expect(parsed.value.adapters.zig.warm_cache_cow);
    try std.testing.expectEqualStrings("check", parsed.value.adapters.zig.warm_step);
    try std.testing.expectEqualStrings("ReleaseSafe", parsed.value.adapters.zig.warm_optimize);
    try std.testing.expectEqualStrings("x86_64-linux-musl", parsed.value.adapters.zig.warm_target.?);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.paths.seed_include.len);
    try std.testing.expectEqual(@as(u32, 900), parsed.value.build.mem_per_job_mb);
    try std.testing.expectEqual(@as(u32, 8), parsed.value.build.max_jobs_per_ws);
    try std.testing.expectEqual(@as(u64, 2048), parsed.value.build.warm_max_mb);

    var defaults = try parseConfig(gpa, "{}");
    defer defaults.deinit();
    try std.testing.expectEqual(@as(u32, 1), defaults.value.version);
    try std.testing.expect(defaults.value.adapters.enabled == null);
    try std.testing.expect(!defaults.value.adapters.rust.warm_target_cow);
    try std.testing.expectEqualStrings("dev", defaults.value.adapters.rust.warm_profile);
    try std.testing.expect(defaults.value.adapters.rust.warm_target == null);
    try std.testing.expectEqualStrings("", defaults.value.adapters.rust.warm_features);
    try std.testing.expect(defaults.value.adapters.zig.warm_cache_cow);
    try std.testing.expectEqualStrings("Debug", effectiveZigOptimize(""));
    try std.testing.expectEqualStrings("ReleaseSafe", effectiveZigOptimize("ReleaseSafe"));
    try std.testing.expectEqualStrings("", defaults.value.adapters.zig.warm_step);
    try std.testing.expectEqualStrings("", defaults.value.adapters.zig.warm_optimize);
    try std.testing.expect(defaults.value.adapters.zig.warm_target == null);
    try std.testing.expectEqual(@as(u64, 4096), defaults.value.build.warm_max_mb);
    try std.testing.expect(isValidZigOptimize(""));
    try std.testing.expect(isValidZigOptimize("Debug"));
    try std.testing.expect(isValidZigOptimize("ReleaseSafe"));
    try std.testing.expect(isValidZigOptimize("ReleaseFast"));
    try std.testing.expect(isValidZigOptimize("ReleaseSmall"));
    try std.testing.expect(!isValidZigOptimize("Fast"));
    try std.testing.expectEqual(@as(u32, 0), defaults.value.build.max_jobs_per_ws);
}

test "parseConfig allocates all string slices independently of input buffer (no UAF)" {
    const gpa = std.testing.allocator;

    const raw_json =
        \\{
        \\  "version": 1,
        \\  "adapters": {
        \\    "enabled": ["rust", "zig", "cpp"],
        \\    "rust": {
        \\      "warm_target_cow": true,
        \\      "warm_profile": "release",
        \\      "warm_target": "aarch64-unknown-linux-musl",
        \\      "warm_features": "serde,tls"
        \\    }
        \\  },
        \\  "paths": {
        \\    "seed_include": [".env.local", "config/secrets.toml"],
        \\    "ephemeral_exclude": ["target/", "out/tmp-bench"]
        \\  },
        \\  "build": {
        \\    "mem_per_job_mb": 1024,
        \\    "max_jobs_per_ws": 4
        \\  }
        \\}
    ;

    const input_buf = try gpa.dupe(u8, raw_json);
    var parsed = try parseConfig(gpa, input_buf);
    defer parsed.deinit();

    // Poison and free the input buffer before reading any parsed string slices.
    @memset(input_buf, 0xAA);
    gpa.free(input_buf);

    try std.testing.expectEqual(@as(u32, 1), parsed.value.version);
    const enabled = parsed.value.adapters.enabled.?;
    try std.testing.expectEqual(@as(usize, 3), enabled.len);
    try std.testing.expectEqualStrings("rust", enabled[0]);
    try std.testing.expectEqualStrings("zig", enabled[1]);
    try std.testing.expectEqualStrings("cpp", enabled[2]);
    try std.testing.expect(parsed.value.adapters.rust.warm_target_cow);
    try std.testing.expectEqualStrings("release", parsed.value.adapters.rust.warm_profile);
    try std.testing.expect(parsed.value.adapters.rust.warm_target != null);
    try std.testing.expectEqualStrings("aarch64-unknown-linux-musl", parsed.value.adapters.rust.warm_target.?);
    try std.testing.expectEqualStrings("serde,tls", parsed.value.adapters.rust.warm_features);

    try std.testing.expectEqual(@as(usize, 2), parsed.value.paths.seed_include.len);
    try std.testing.expectEqualStrings(".env.local", parsed.value.paths.seed_include[0]);
    try std.testing.expectEqualStrings("config/secrets.toml", parsed.value.paths.seed_include[1]);

    try std.testing.expectEqual(@as(usize, 2), parsed.value.paths.ephemeral_exclude.len);
    try std.testing.expectEqualStrings("target/", parsed.value.paths.ephemeral_exclude[0]);
    try std.testing.expectEqualStrings("out/tmp-bench", parsed.value.paths.ephemeral_exclude[1]);
}

test "4-state NodeState transitions, v2 domain enums, and version constants" {
    try std.testing.expectEqualStrings("1.2.1", app_version);
    try std.testing.expectEqual(@as(u32, 2), schema_version);

    const all_states = std.meta.tags(NodeState);
    try std.testing.expectEqual(@as(usize, 4), all_states.len);

    // Exhaustively assert all 16 (from, to) pairs: exactly 6 legal, 10 illegal.
    var legal_count: usize = 0;
    var illegal_count: usize = 0;
    for (all_states) |from| {
        try std.testing.expectEqual(from, NodeState.fromString(from.asString()).?);
        for (all_states) |to| {
            const expected_legal = switch (from) {
                .creating => to == .ready or to == .corrupted,
                .ready => to == .deleting or to == .corrupted,
                .deleting => to == .corrupted,
                .corrupted => to == .deleting,
            };
            try std.testing.expectEqual(expected_legal, from.canTransitionTo(to));
            if (expected_legal) legal_count += 1 else illegal_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 6), legal_count);
    try std.testing.expectEqual(@as(usize, 10), illegal_count);
    try std.testing.expect(NodeState.fromString("pruned") == null);
    try std.testing.expect(NodeState.fromString("pruning") == null);

    inline for (std.meta.tags(OriginKind)) |tag| {
        try std.testing.expectEqual(tag, OriginKind.fromString(tag.asString()).?);
    }
    try std.testing.expect(OriginKind.fromString("host_root") == null);

    try std.testing.expectEqual(@as(u8, 0), @intFromEnum(ExitCode.ok));
    try std.testing.expectEqual(@as(u8, 2), @intFromEnum(ExitCode.usage_or_config));
    try std.testing.expectEqual(@as(u8, 6), @intFromEnum(ExitCode.slot_timeout));

    try std.testing.expectEqualStrings("clonefile", CowCapability.apfs_clonefile.dbName());
    try std.testing.expectEqualStrings("host_direct", BackendUsed.host_direct.dbName());
    try std.testing.expectEqualStrings("merging", HostDirtyState.merging.asString());
    try std.testing.expectEqualStrings("in_work_tree", Placement.in_work_tree.asString());
    try std.testing.expectEqualStrings("cow_from_warm_base", SeedMode.cow_from_warm_base.asString());
    try std.testing.expectEqualStrings("dir", SeedEntryKind.dir.asString());
    try std.testing.expectEqualStrings("head", ExportOnto.head.asString());
    try std.testing.expectEqualStrings("post_clone_ignored", RollbackFileClass.post_clone_ignored.asString());
    try std.testing.expectEqualStrings("binding_files", FacetKind.binding_files.asString());
    try std.testing.expectEqualStrings("dirty_host_base", SnapshotReason.dirty_host_base.asString());
    try std.testing.expectEqualStrings("state_changed", WorkspaceAction.state_changed.asString());
}

test "GitShimMode enum and MetafsConfig git_shim default and explicit readonly" {
    const gpa = std.testing.allocator;

    try std.testing.expectEqualStrings("off", GitShimMode.off.asString());
    try std.testing.expectEqualStrings("readonly", GitShimMode.readonly.asString());
    try std.testing.expectEqual(GitShimMode.off, GitShimMode.fromString("off").?);
    try std.testing.expectEqual(GitShimMode.readonly, GitShimMode.fromString("readonly").?);
    try std.testing.expect(GitShimMode.fromString("rw") == null);
    try std.testing.expect(GitShimMode.fromString("") == null);
    try std.testing.expect(GitShimMode.fromString("READONLY") == null);

    var defaults = try parseConfig(gpa, "{}");
    defer defaults.deinit();
    try std.testing.expectEqualStrings("off", defaults.value.git_shim);

    var explicit = try parseConfig(gpa, "{\"git_shim\":\"readonly\"}");
    defer explicit.deinit();
    try std.testing.expectEqualStrings("readonly", explicit.value.git_shim);
}

test {
    _ = bindings;
    _ = address;
    _ = effects;
    _ = rv;
}

test "MetafsConfig min_free_disk_mb defaults to 512 and parses custom values" {
    const gpa = std.testing.allocator;

    var defaults = try parseConfig(gpa, "{}");
    defer defaults.deinit();
    try std.testing.expectEqual(@as(u64, 512), defaults.value.min_free_disk_mb);

    var custom = try parseConfig(gpa, "{\"min_free_disk_mb\":1024}");
    defer custom.deinit();
    try std.testing.expectEqual(@as(u64, 1024), custom.value.min_free_disk_mb);

    var disabled = try parseConfig(gpa, "{\"min_free_disk_mb\":0}");
    defer disabled.deinit();
    try std.testing.expectEqual(@as(u64, 0), disabled.value.min_free_disk_mb);
}
