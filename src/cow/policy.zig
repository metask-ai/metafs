//! Relative POSIX path policy matcher with directory short-circuit detection.
//! Enables APFS `clonefileat` to clone clean subtrees in a single O(1) syscall
//! whenever `dirMayContainExcluded(rel_dir, policy)` returns `false`.

const std = @import("std");
const core = @import("core");

pub const CompiledPolicy = core.CompiledPolicy;
pub const PolicyKind = core.PolicyKind;
pub const PolicyRule = core.PolicyRule;

/// Normalize a relative POSIX path by stripping leading `./`, leading `/`, and trailing `/`.
pub fn normalizeRelPath(raw: []const u8) []const u8 {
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

/// Iterative glob matcher supporting `*` (any sequence of bytes) and `?` (single byte).
/// Zero allocations and linear-ish backtracking without recursion.
pub fn matchGlob(pattern: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < text.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star_pi = pi;
            star_ti = ti;
            pi += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }

    while (pi < pattern.len and pattern[pi] == '*') {
        pi += 1;
    }
    return pi == pattern.len;
}

fn hasGlobChars(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "*?") != null;
}

fn isExcludedRule(rule: PolicyRule) bool {
    return switch (rule.policy) {
        .excluded_git => true,
        // `seed_mode == .cow_from_parent` opts an ephemeral dir into parent CoW seeding.
        .ephemeral => rule.seed_mode != .cow_from_parent,
        .cow, .fallback_copy, .shared_cache => false,
    };
}

/// Root-anchored `.git` and `.metafs` exclusions only: preserves O(1) directory short-circuiting
/// for clean subtrees, keeps nested `.git` files/dirs visible to `git.detectNestedGitDirs`, and
/// prevents recursive cloning into `<repo>/.metafs/`.
fn isBuiltinGit(norm_path: []const u8) bool {
    return std.mem.eql(u8, norm_path, ".git") or std.mem.startsWith(u8, norm_path, ".git/");
}

fn isBuiltinMetafs(norm_path: []const u8) bool {
    return std.mem.eql(u8, norm_path, ".metafs") or std.mem.startsWith(u8, norm_path, ".metafs/");
}

fn isBuiltinReserved(norm_path: []const u8) bool {
    return isBuiltinGit(norm_path) or isBuiltinMetafs(norm_path);
}

fn equalsOrInsidePrefix(path: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return false;
    return std.mem.eql(u8, path, prefix) or
        (path.len > prefix.len and path[prefix.len] == '/' and std.mem.startsWith(u8, path, prefix));
}

fn matchesSegments(pat_segs: []const []const u8, path_segs: []const []const u8) bool {
    return matchesSegmentsAt(pat_segs, 0, path_segs, 0);
}

fn matchesSegmentsAt(
    pat_segs: []const []const u8,
    pi: usize,
    path_segs: []const []const u8,
    ti: usize,
) bool {
    var p = pi;
    var t = ti;
    var star_p: ?usize = null;
    var star_t: usize = 0;

    while (t < path_segs.len) {
        if (p < pat_segs.len and std.mem.eql(u8, pat_segs[p], "**")) {
            star_p = p;
            star_t = t;
            p += 1;
        } else if (p < pat_segs.len and matchGlob(pat_segs[p], path_segs[t])) {
            p += 1;
            t += 1;
        } else if (star_p) |sp| {
            p = sp + 1;
            star_t += 1;
            t = star_t;
        } else {
            return false;
        }
    }
    while (p < pat_segs.len and std.mem.eql(u8, pat_segs[p], "**")) {
        p += 1;
    }
    return p == pat_segs.len;
}

const max_inline_segs = 64;

fn splitSegments(path: []const u8, buf: *[max_inline_segs][]const u8) ?[]const []const u8 {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (count >= max_inline_segs) return null;
        buf[count] = seg;
        count += 1;
    }
    return buf[0..count];
}

fn firstSegment(norm_path: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, norm_path, '/')) |idx| norm_path[0..idx] else norm_path;
}

fn pathMatchesRulePattern(norm_path: []const u8, raw_pattern: []const u8) bool {
    const pat = normalizeRelPath(raw_pattern);
    if (pat.len == 0 or norm_path.len == 0) return false;

    const has_slash = std.mem.indexOfScalar(u8, pat, '/') != null;
    const is_glob = hasGlobChars(pat);

    if (!has_slash) {
        if (!is_glob) {
            // Exact repo-root path or directory prefix (e.g. "build", "target").
            return equalsOrInsidePrefix(norm_path, pat);
        }
        // Root-anchored glob without slash (e.g. "cmake-build-*"): match only the
        // first path segment (and anything nested beneath that matched segment).
        // Patterns with leading "**/" remain recursive via the segment matcher below.
        return matchGlob(pat, firstSegment(norm_path));
    }

    if (!is_glob) {
        return equalsOrInsidePrefix(norm_path, pat);
    }

    var pat_buf: [max_inline_segs][]const u8 = undefined;
    var path_buf: [max_inline_segs][]const u8 = undefined;
    const pat_segs = splitSegments(pat, &pat_buf) orelse return true;
    const path_segs = splitSegments(norm_path, &path_buf) orelse return true;

    // Match either the full path or any directory prefix of `norm_path`.
    var end: usize = 1;
    while (end <= path_segs.len) : (end += 1) {
        if (matchesSegments(pat_segs, path_segs[0..end])) return true;
    }
    return false;
}

fn ruleMayMatchInsideDir(norm_dir: []const u8, raw_pattern: []const u8) bool {
    const pat = normalizeRelPath(raw_pattern);
    if (pat.len == 0) return false;
    if (norm_dir.len == 0) return true;

    const has_slash = std.mem.indexOfScalar(u8, pat, '/') != null;
    const is_glob = hasGlobChars(pat);

    if (!has_slash) {
        if (!is_glob) {
            // Repo-root exact/prefix rule: can only affect `norm_dir` if `norm_dir`
            // itself is `pat` or inside `pat`.
            return equalsOrInsidePrefix(norm_dir, pat);
        }
        // Root-anchored glob without slash (e.g. "cmake-build-*"): can only affect
        // `norm_dir` or its descendants when the first segment of `norm_dir` matches.
        return matchGlob(pat, firstSegment(norm_dir));
    }

    if (!is_glob) {
        // Either `norm_dir` is already inside `pat`, or `pat` sits beneath `norm_dir`.
        return equalsOrInsidePrefix(norm_dir, pat) or equalsOrInsidePrefix(pat, norm_dir);
    }

    if (std.mem.startsWith(u8, pat, "**/")) return true;

    var pat_buf: [max_inline_segs][]const u8 = undefined;
    var dir_buf: [max_inline_segs][]const u8 = undefined;
    const pat_segs = splitSegments(pat, &pat_buf) orelse return true;
    const dir_segs = splitSegments(norm_dir, &dir_buf) orelse return true;

    // If `norm_dir` itself (or an ancestor) already matches, it may contain excluded entries.
    var prefix_end: usize = 1;
    while (prefix_end <= dir_segs.len) : (prefix_end += 1) {
        if (matchesSegments(pat_segs, dir_segs[0..prefix_end])) return true;
    }

    // If any pattern segment before `dir_segs.len` is `**`, be conservative.
    for (pat_segs[0..@min(pat_segs.len, dir_segs.len)]) |ps| {
        if (std.mem.eql(u8, ps, "**")) return true;
    }

    // A descendant under `norm_dir` can match only if `pat` is longer than `norm_dir`
    // and every segment of `norm_dir` matches the corresponding segment of `pat`.
    if (pat_segs.len <= dir_segs.len) return false;
    for (dir_segs, 0..) |ds, i| {
        if (!matchGlob(pat_segs[i], ds)) return false;
    }
    return true;
}

/// Classify a relative POSIX path against builtin `.git`/`.metafs` and `policy.rules`.
pub fn classifyPath(rel_path: []const u8, policy: *const CompiledPolicy) PolicyKind {
    const norm = normalizeRelPath(rel_path);
    if (isBuiltinReserved(norm)) return .excluded_git;

    for (policy.rules) |rule| {
        if (pathMatchesRulePattern(norm, rule.rel_pattern)) {
            return rule.policy;
        }
    }
    return .cow;
}

/// Return true if `rel_path` must be skipped before cloning.
pub fn isExcluded(rel_path: []const u8, policy: *const CompiledPolicy) bool {
    const norm = normalizeRelPath(rel_path);
    if (isBuiltinReserved(norm)) return true;

    for (policy.rules) |rule| {
        if (!isExcludedRule(rule)) continue;
        if (pathMatchesRulePattern(norm, rule.rel_pattern)) return true;
    }
    return false;
}

/// Return true if `rel_dir` itself or any descendant path inside `rel_dir` could match
/// an exclusion rule. When `false`, the entire directory can be cloned in one O(1) syscall.
///
/// Soundness invariant: if this returns `false` for `d`, then `isExcluded(d)` is `false`
/// and `isExcluded(d + "/" + child)` is `false` for every possible `child`.
pub fn dirMayContainExcluded(rel_dir: []const u8, policy: *const CompiledPolicy) bool {
    const norm_dir = normalizeRelPath(rel_dir);
    // Root directory always contains the builtin `.git` and `.metafs` exclusion candidates.
    if (norm_dir.len == 0) return true;
    if (isBuiltinReserved(norm_dir)) return true;

    for (policy.rules) |rule| {
        if (!isExcludedRule(rule)) continue;
        if (ruleMayMatchInsideDir(norm_dir, rule.rel_pattern)) return true;
    }
    return false;
}

test "policy excludes builtin .git, exact/prefix rules, and basename globs" {
    const rules = [_]PolicyRule{
        .{ .rel_pattern = "build/", .policy = .ephemeral, .source_rule = "adapter:cpp" },
        .{ .rel_pattern = "packages/app/target", .policy = .ephemeral, .source_rule = "adapter:rust" },
        .{ .rel_pattern = "docs/generated.md", .policy = .ephemeral, .source_rule = "config:.metafs.json" },
    };
    const policy: CompiledPolicy = .{ .rules = &rules };

    // Builtin .git and root .metafs
    try std.testing.expect(isExcluded(".git", &policy));
    try std.testing.expect(isExcluded(".git/HEAD", &policy));
    try std.testing.expectEqual(PolicyKind.excluded_git, classifyPath(".git/index", &policy));
    try std.testing.expect(isExcluded(".metafs", &policy));
    try std.testing.expect(isExcluded(".metafs/nodes/ws_1/work/a", &policy));
    try std.testing.expect(dirMayContainExcluded(".metafs", &policy));
    try std.testing.expect(!isExcluded("src/.metafs", &policy));

    // Exact / prefix rules
    try std.testing.expect(isExcluded("build", &policy));
    try std.testing.expect(isExcluded("build/cache.txt", &policy));
    try std.testing.expect(!isExcluded("builder/main.c", &policy));
    try std.testing.expect(!isExcluded("src/build/mod.zig", &policy));
    try std.testing.expect(isExcluded("packages/app/target", &policy));
    try std.testing.expect(isExcluded("packages/app/target/debug/app", &policy));
    try std.testing.expect(isExcluded("docs/generated.md", &policy));
    try std.testing.expect(!isExcluded("docs/readme.md", &policy));

    // Short-circuit detection
    try std.testing.expect(dirMayContainExcluded("", &policy));
    try std.testing.expect(!dirMayContainExcluded("src", &policy));
    try std.testing.expect(dirMayContainExcluded("packages", &policy));
    try std.testing.expect(dirMayContainExcluded("packages/app", &policy));
    try std.testing.expect(!dirMayContainExcluded("packages/lib", &policy));
    try std.testing.expect(dirMayContainExcluded("docs", &policy));
    try std.testing.expect(!dirMayContainExcluded("include", &policy));
}

test "policy root-anchored globs short-circuit and **/ globs stay recursive" {
    const glob_rules = [_]PolicyRule{
        .{ .rel_pattern = "cmake-build-*", .policy = .ephemeral, .source_rule = "adapter:cpp" },
    };
    const glob_policy: CompiledPolicy = .{ .rules = &glob_rules };

    try std.testing.expect(isExcluded("cmake-build-debug", &glob_policy));
    try std.testing.expect(isExcluded("cmake-build-debug/CMakeCache.txt", &glob_policy));
    try std.testing.expect(isExcluded("cmake-build-release/CMakeCache.txt", &glob_policy));
    try std.testing.expect(!isExcluded("sub/cmake-build-rel", &glob_policy));
    try std.testing.expect(!isExcluded("src/main.cpp", &glob_policy));
    // Root-anchored glob preserves O(1) directory short-circuit for clean top-level dirs.
    try std.testing.expect(dirMayContainExcluded("cmake-build-debug", &glob_policy));
    try std.testing.expect(dirMayContainExcluded("cmake-build-debug/nested", &glob_policy));
    try std.testing.expect(!dirMayContainExcluded("src", &glob_policy));
    try std.testing.expect(!dirMayContainExcluded("sub", &glob_policy));

    const recursive_rules = [_]PolicyRule{
        .{ .rel_pattern = "**/cmake-build-*", .policy = .ephemeral, .source_rule = "config:.metafs.json" },
    };
    const recursive_policy: CompiledPolicy = .{ .rules = &recursive_rules };

    try std.testing.expect(isExcluded("cmake-build-debug", &recursive_policy));
    try std.testing.expect(isExcluded("cmake-build-debug/CMakeCache.txt", &recursive_policy));
    try std.testing.expect(isExcluded("sub/cmake-build-rel", &recursive_policy));
    try std.testing.expect(isExcluded("a/b/cmake-build-rel/CMakeCache.txt", &recursive_policy));
    try std.testing.expect(!isExcluded("src/main.cpp", &recursive_policy));
    // Recursive **/ pattern disables directory short-circuiting so soundness holds.
    try std.testing.expect(dirMayContainExcluded("sub", &recursive_policy));
    try std.testing.expect(dirMayContainExcluded("src", &recursive_policy));

    const scoped_rules = [_]PolicyRule{
        .{ .rel_pattern = "packages/*/target", .policy = .ephemeral, .source_rule = "adapter:rust" },
    };
    const scoped_policy: CompiledPolicy = .{ .rules = &scoped_rules };

    try std.testing.expect(isExcluded("packages/alpha/target", &scoped_policy));
    try std.testing.expect(isExcluded("packages/alpha/target/debug/bin", &scoped_policy));
    try std.testing.expect(!isExcluded("src/main.rs", &scoped_policy));
    try std.testing.expect(!dirMayContainExcluded("src", &scoped_policy));
    try std.testing.expect(dirMayContainExcluded("packages", &scoped_policy));
    try std.testing.expect(dirMayContainExcluded("packages/alpha", &scoped_policy));
}
