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
pub const policy_match = @import("policy_match.zig");
pub const rv = @import("rv.zig");
pub const normalizeRelPath = policy_match.normalizeRelPath;
pub const normalizePattern = policy_match.normalizePattern;
pub const validateSafeRelPath = policy_match.validateSafeRelPath;
pub const isBuiltinReservedRootPath = policy_match.isBuiltinReservedRootPath;
pub const matchGlob = policy_match.matchGlob;
pub const matchesPattern = policy_match.matchesPattern;
pub const matchesAnyPattern = policy_match.matchesAnyPattern;
pub const dirMayContainMatch = policy_match.dirMayContainMatch;
pub const dirMayContainAnyMatch = policy_match.dirMayContainAnyMatch;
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

pub const app_version: []const u8 = "2.1.2";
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

pub const EnvFormat = enum {
    dotenv,
    sh,
    json,
};

pub const OwnedCompiledPolicy = struct {
    rules: []PolicyRule = &.{},

    pub fn asCompiled(self: *const OwnedCompiledPolicy) CompiledPolicy {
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

pub const WarmDirConfig = struct {
    path: []const u8,
    exclude: []const []const u8 = &.{},
    max_mb: u64 = 0,
};

pub const ResourcesConfig = std.json.ArrayHashMap(u32);

pub const PathsConfig = struct {
    seed_include: []const []const u8 = &.{},
    ephemeral_exclude: []const []const u8 = &.{},
};

pub const BuildConfig = struct {
    mem_per_job_mb: u32 = 900,
    max_jobs_per_ws: u32 = 0,
    /// Total warm cache budget across `.metafs/warm/dirs/*` in MiB (`0` disables pruning/eviction).
    warm_max_mb: u64 = 4096,
};

/// Declarative `.metafs.json` / `.metafs/config.json` repository schema (zero executable shell commands).
pub const MetafsConfig = struct {
    version: u32 = 2,
    git_shim: []const u8 = "off",
    min_free_disk_mb: u64 = 512,
    paths: PathsConfig = .{},
    exclude_dirs: []const []const u8 = &.{},
    warm_dirs: []const WarmDirConfig = &.{},
    build: BuildConfig = .{},
    resources: ?ResourcesConfig = null,
    bindings: ?BindingsConfig = null,
    slots: ?SlotsConfig = null,
};

pub const EnvEntry = struct {
    key: []const u8,
    value: []const u8,
};

pub fn validateLockName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (name[0] == '-' or name[0] == '.') return false;
    for (name) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '.' or ch == '_' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

pub fn validateResourcesConfig(res: *const ResourcesConfig) bool {
    var it = res.map.iterator();
    while (it.next()) |kv| {
        if (!validateLockName(kv.key_ptr.*)) return false;
        if (kv.value_ptr.* < 1) return false;
    }
    return true;
}

/// Normalizes a config-relative POSIX path by stripping leading `./` and trailing `/`.
/// Does NOT strip leading `/` so absolute paths remain detectable during validation.
pub fn normalizeConfigRelPath(raw: []const u8) []const u8 {
    var p = raw;
    while (std.mem.startsWith(u8, p, "./")) {
        p = p[2..];
    }
    while (p.len > 0 and p[p.len - 1] == '/') {
        p = p[0 .. p.len - 1];
    }
    return p;
}

fn hasDotDotSegment(p: []const u8) bool {
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

fn isReservedRootPath(norm: []const u8) bool {
    return std.mem.eql(u8, norm, ".git") or
        std.mem.startsWith(u8, norm, ".git/") or
        std.mem.eql(u8, norm, ".metafs") or
        std.mem.startsWith(u8, norm, ".metafs/");
}

fn pathsOverlapOrEqual(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    if (a.len < b.len and b[a.len] == '/' and std.mem.startsWith(u8, b, a)) return true;
    if (b.len < a.len and a[b.len] == '/' and std.mem.startsWith(u8, a, b)) return true;
    return false;
}

pub const WarmDirValidationError = error{
    InvalidConfig,
    OutOfMemory,
};

pub fn validateWarmDirsConfig(
    allocator: std.mem.Allocator,
    warm_dirs: []const WarmDirConfig,
) WarmDirValidationError!void {
    if (warm_dirs.len == 0) return;
    var norm_paths = try allocator.alloc([]const u8, warm_dirs.len);
    defer allocator.free(norm_paths);

    for (warm_dirs, 0..) |wd, i| {
        const norm = normalizeConfigRelPath(wd.path);
        if (norm.len == 0 or
            norm[0] == '/' or
            std.mem.eql(u8, norm, ".") or
            std.mem.eql(u8, norm, "..") or
            hasDotDotSegment(norm) or
            isReservedRootPath(norm))
        {
            return error.InvalidConfig;
        }
        // Reject redundant internal empty segments ("a//b") or "." segments ("a/./b").
        var seg_it = std.mem.splitScalar(u8, norm, '/');
        while (seg_it.next()) |seg| {
            if (seg.len == 0 or std.mem.eql(u8, seg, ".")) return error.InvalidConfig;
        }
        for (wd.exclude) |ex| {
            const ex_norm = normalizeConfigRelPath(ex);
            if (ex_norm.len == 0 or ex_norm[0] == '/' or hasDotDotSegment(ex_norm)) {
                return error.InvalidConfig;
            }
        }
        for (norm_paths[0..i]) |prev| {
            if (pathsOverlapOrEqual(prev, norm)) return error.InvalidConfig;
        }
        norm_paths[i] = norm;
    }
}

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
        \\  "version": 2,
        \\  "paths": {
        \\    "seed_include": [".env.local", "config/local.yaml"],
        \\    "ephemeral_exclude": ["out/temp-bench"]
        \\  },
        \\  "exclude_dirs": ["node_modules", "dist/"],
        \\  "warm_dirs": [
        \\    { "path": ".zig-cache", "exclude": ["tmp/"], "max_mb": 1024 },
        \\    { "path": "apps/tui/target" }
        \\  ],
        \\  "resources": {
        \\    "gpu": 2,
        \\    "test-db": 4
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

    try std.testing.expectEqual(@as(u32, 2), parsed.value.version);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.exclude_dirs.len);
    try std.testing.expectEqualStrings("node_modules", parsed.value.exclude_dirs[0]);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.warm_dirs.len);
    try std.testing.expectEqualStrings(".zig-cache", parsed.value.warm_dirs[0].path);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.warm_dirs[0].exclude.len);
    try std.testing.expectEqual(@as(u64, 1024), parsed.value.warm_dirs[0].max_mb);
    try std.testing.expectEqualStrings("apps/tui/target", parsed.value.warm_dirs[1].path);
    try std.testing.expectEqual(@as(u64, 0), parsed.value.warm_dirs[1].max_mb);
    try validateWarmDirsConfig(gpa, parsed.value.warm_dirs);
    try std.testing.expect(parsed.value.resources != null);
    try std.testing.expect(validateResourcesConfig(&parsed.value.resources.?));
    try std.testing.expectEqual(@as(u32, 2), parsed.value.resources.?.map.get("gpu").?);
    try std.testing.expectEqual(@as(u32, 4), parsed.value.resources.?.map.get("test-db").?);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.paths.seed_include.len);
    try std.testing.expectEqual(@as(u32, 900), parsed.value.build.mem_per_job_mb);
    try std.testing.expectEqual(@as(u32, 8), parsed.value.build.max_jobs_per_ws);
    try std.testing.expectEqual(@as(u64, 2048), parsed.value.build.warm_max_mb);

    var defaults = try parseConfig(gpa, "{}");
    defer defaults.deinit();
    try std.testing.expectEqual(@as(u32, 2), defaults.value.version);
    try std.testing.expectEqual(@as(usize, 0), defaults.value.exclude_dirs.len);
    try std.testing.expectEqual(@as(usize, 0), defaults.value.warm_dirs.len);
    try std.testing.expect(defaults.value.resources == null);
    try std.testing.expectEqual(@as(u64, 4096), defaults.value.build.warm_max_mb);
    try std.testing.expectEqual(@as(u32, 0), defaults.value.build.max_jobs_per_ws);

    // Reject legacy adapters field cleanly via strict unknown-field check.
    try std.testing.expectError(error.UnknownField, parseConfig(gpa, "{\"adapters\":{\"enabled\":[\"zig\"]}}"));
}

test "validateLockName, validateResourcesConfig, and validateWarmDirsConfig reject invalid inputs" {
    const gpa = std.testing.allocator;

    try std.testing.expect(validateLockName("gpu"));
    try std.testing.expect(validateLockName("test_db-1.2"));
    try std.testing.expect(!validateLockName(""));
    try std.testing.expect(!validateLockName("-bad"));
    try std.testing.expect(!validateLockName(".hidden"));
    try std.testing.expect(!validateLockName("has space"));
    try std.testing.expect(!validateLockName("a/b"));
    try std.testing.expect(!validateLockName("a:b"));

    const ok_dirs = [_]WarmDirConfig{
        .{ .path = "./.zig-cache/" },
        .{ .path = "apps/tui/target", .exclude = &.{"tmp/"} },
    };
    try validateWarmDirsConfig(gpa, &ok_dirs);

    const bad_cases = [_][]const WarmDirConfig{
        &.{.{ .path = "" }},
        &.{.{ .path = "." }},
        &.{.{ .path = ".." }},
        &.{.{ .path = "/abs/cache" }},
        &.{.{ .path = "a/../b" }},
        &.{.{ .path = ".git" }},
        &.{.{ .path = ".git/hooks" }},
        &.{.{ .path = ".metafs" }},
        &.{.{ .path = ".metafs/warm" }},
        &.{.{ .path = "a//b" }},
        &.{.{ .path = "a/./b" }},
        &.{ .{ .path = "target" }, .{ .path = "./target/" } },
        &.{ .{ .path = "target" }, .{ .path = "target/debug" } },
        &.{ .{ .path = "apps/tui/target" }, .{ .path = "apps/tui" } },
        &.{.{ .path = "cache", .exclude = &.{"/abs"} }},
        &.{.{ .path = "cache", .exclude = &.{"../escape"} }},
    };
    for (bad_cases) |case| {
        try std.testing.expectError(error.InvalidConfig, validateWarmDirsConfig(gpa, case));
    }

    var bad_res = try parseConfig(gpa, "{\"resources\":{\"gpu\":0}}");
    defer bad_res.deinit();
    try std.testing.expect(!validateResourcesConfig(&bad_res.value.resources.?));
}

test "parseConfig allocates all string slices independently of input buffer (no UAF)" {
    const gpa = std.testing.allocator;

    const raw_json =
        \\{
        \\  "version": 2,
        \\  "exclude_dirs": ["build/"],
        \\  "warm_dirs": [
        \\    { "path": "target", "exclude": ["incremental/"], "max_mb": 512 }
        \\  ],
        \\  "resources": { "gpu": 1 },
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

    try std.testing.expectEqual(@as(u32, 2), parsed.value.version);
    try std.testing.expectEqualStrings("build/", parsed.value.exclude_dirs[0]);
    try std.testing.expectEqualStrings("target", parsed.value.warm_dirs[0].path);
    try std.testing.expectEqualStrings("incremental/", parsed.value.warm_dirs[0].exclude[0]);
    try std.testing.expectEqual(@as(u32, 1), parsed.value.resources.?.map.get("gpu").?);

    try std.testing.expectEqual(@as(usize, 2), parsed.value.paths.seed_include.len);
    try std.testing.expectEqualStrings(".env.local", parsed.value.paths.seed_include[0]);
    try std.testing.expectEqualStrings("config/secrets.toml", parsed.value.paths.seed_include[1]);

    try std.testing.expectEqual(@as(usize, 2), parsed.value.paths.ephemeral_exclude.len);
    try std.testing.expectEqualStrings("target/", parsed.value.paths.ephemeral_exclude[0]);
    try std.testing.expectEqualStrings("out/tmp-bench", parsed.value.paths.ephemeral_exclude[1]);
}

test "4-state NodeState transitions, v2 domain enums, and version constants" {
    try std.testing.expectEqualStrings("2.1.2", app_version);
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
    _ = policy_match;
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
