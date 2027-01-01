//! Relative POSIX path policy classifier with O(1) directory short-circuit detection,
//! delegating all path normalization and segment-glob semantics to `core.policy_match`.

const std = @import("std");
const core = @import("core");
const pm = core.policy_match;

pub const CompiledPolicy = core.CompiledPolicy;
pub const PolicyKind = core.PolicyKind;
pub const PolicyRule = core.PolicyRule;

pub const normalizeRelPath = pm.normalizePattern;
pub const matchGlob = pm.matchGlob;

fn isExcludedRule(rule: PolicyRule) bool {
    return switch (rule.policy) {
        .excluded_git => true,
        // `seed_mode == .cow_from_parent` opts an ephemeral dir into parent CoW seeding.
        .ephemeral => rule.seed_mode != .cow_from_parent,
        .cow, .fallback_copy, .shared_cache => false,
    };
}

/// Classify a relative POSIX path against builtin `.git`/`.metafs` and `policy.rules`.
pub fn classifyPath(rel_path: []const u8, policy: *const CompiledPolicy) PolicyKind {
    const norm = pm.normalizePattern(rel_path);
    if (pm.isBuiltinReservedRootPath(norm)) return .excluded_git;

    for (policy.rules) |rule| {
        if (pm.matchesPattern(norm, rule.rel_pattern)) {
            return rule.policy;
        }
    }
    return .cow;
}

/// Return true if `rel_path` must be skipped before cloning.
pub fn isExcluded(rel_path: []const u8, policy: *const CompiledPolicy) bool {
    const norm = pm.normalizePattern(rel_path);
    if (pm.isBuiltinReservedRootPath(norm)) return true;

    for (policy.rules) |rule| {
        if (!isExcludedRule(rule)) continue;
        if (pm.matchesPattern(norm, rule.rel_pattern)) return true;
    }
    return false;
}

/// Return true if `rel_dir` itself or any descendant path inside `rel_dir` could match
/// an exclusion rule. When `false`, the entire directory can be cloned in one O(1) syscall.
pub fn dirMayContainExcluded(rel_dir: []const u8, policy: *const CompiledPolicy) bool {
    const norm_dir = pm.normalizePattern(rel_dir);
    if (norm_dir.len == 0) return true;
    if (pm.isBuiltinReservedRootPath(norm_dir)) return true;

    for (policy.rules) |rule| {
        if (!isExcludedRule(rule)) continue;
        if (pm.dirMayContainMatch(norm_dir, rule.rel_pattern)) return true;
    }
    return false;
}

test "policy excludes builtin .git/.metafs, honors cow_from_parent, and short-circuits clean dirs" {
    const rules = [_]PolicyRule{
        .{ .rel_pattern = "build/", .policy = .ephemeral, .source_rule = "adapter:cpp" },
        .{ .rel_pattern = "packages/*/target", .policy = .ephemeral, .source_rule = "adapter:rust" },
        .{ .rel_pattern = "cmake-build-*", .policy = .ephemeral, .source_rule = "adapter:cpp" },
        .{ .rel_pattern = "seeded-cache/", .policy = .ephemeral, .seed_mode = .cow_from_parent, .source_rule = "warm" },
    };
    const policy: CompiledPolicy = .{ .rules = &rules };

    try std.testing.expect(isExcluded(".git", &policy));
    try std.testing.expect(isExcluded(".git/HEAD", &policy));
    try std.testing.expectEqual(PolicyKind.excluded_git, classifyPath(".git/index", &policy));
    try std.testing.expect(isExcluded(".metafs/nodes/ws_1/work/a", &policy));
    try std.testing.expect(!isExcluded("src/.metafs", &policy));

    try std.testing.expect(isExcluded("build/cache.txt", &policy));
    try std.testing.expect(!isExcluded("builder/main.c", &policy));
    try std.testing.expect(isExcluded("packages/alpha/target/debug/app", &policy));
    try std.testing.expect(!isExcluded("packages/alpha/beta/target", &policy));
    try std.testing.expect(isExcluded("cmake-build-debug/CMakeCache.txt", &policy));
    try std.testing.expect(!isExcluded("sub/cmake-build-rel", &policy));
    try std.testing.expect(!isExcluded("seeded-cache/obj.o", &policy));

    try std.testing.expect(dirMayContainExcluded("", &policy));
    try std.testing.expect(!dirMayContainExcluded("src", &policy));
    try std.testing.expect(!dirMayContainExcluded("sub", &policy));
    try std.testing.expect(dirMayContainExcluded("packages", &policy));
    try std.testing.expect(dirMayContainExcluded("packages/alpha", &policy));
    try std.testing.expect(dirMayContainExcluded("cmake-build-debug", &policy));

    const rec_rules = [_]PolicyRule{
        .{ .rel_pattern = "**/cmake-build-*", .policy = .ephemeral, .source_rule = "config" },
    };
    const rec_policy: CompiledPolicy = .{ .rules = &rec_rules };
    try std.testing.expect(isExcluded("a/b/cmake-build-rel/CMakeCache.txt", &rec_policy));
    try std.testing.expect(dirMayContainExcluded("src", &rec_policy));
}
