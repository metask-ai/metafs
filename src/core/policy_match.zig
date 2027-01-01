//! Canonical relative POSIX path normalization, segment-accurate glob/policy matching,
//! O(1) directory short-circuit detection, and safe component validation.
//! Dependency rule (DESIGN.md §2.2): depends ONLY on Zig `std`.

const std = @import("std");

pub const max_inline_segments: usize = 64;

pub const AsciiIgnoreCaseContext = struct {
    pub fn hash(_: @This(), s: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        var buf: [64]u8 = undefined;
        var i: usize = 0;
        while (i < s.len) {
            const n = @min(buf.len, s.len - i);
            for (s[i .. i + n], 0..) |c, j| {
                buf[j] = std.ascii.toLower(c);
            }
            h.update(buf[0..n]);
            i += n;
        }
        return h.final();
    }

    pub fn eql(_: @This(), a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

pub fn sliceHasNonAscii(s: []const u8) bool {
    for (s) |b| {
        if (b >= 0x80) return true;
    }
    return false;
}

/// Normalizes a repo-relative POSIX path by stripping leading `./` and trailing `/`.
/// Preserves any leading `/` so security validators can still reject absolute paths.
pub fn normalizeRelPath(raw: []const u8) []const u8 {
    var p = raw;
    while (std.mem.startsWith(u8, p, "./")) {
        p = p[2..];
    }
    while (p.len > 0 and p[p.len - 1] == '/') {
        p = p[0 .. p.len - 1];
    }
    return p;
}

/// Normalizes a repo-root-anchored policy or exclude pattern by stripping any combination
/// of leading `./` or `/` as well as trailing `/`.
pub fn normalizePattern(raw: []const u8) []const u8 {
    var p = raw;
    while (true) {
        if (std.mem.startsWith(u8, p, "./")) {
            p = p[2..];
        } else if (p.len > 0 and p[0] == '/') {
            p = p[1..];
        } else {
            break;
        }
    }
    while (p.len > 0 and p[p.len - 1] == '/') {
        p = p[0 .. p.len - 1];
    }
    return p;
}

/// Validates that `raw_path` (after stripping leading `./` and trailing `/`) is a strict,
/// non-empty relative path with zero NUL bytes, zero leading `/`, zero empty `//` segments,
/// and zero `.` or `..` traversal components. Returns the normalized slice or `null`.
pub fn validateSafeRelPath(raw_path: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, raw_path, 0) != null) return null;
    const trimmed = normalizeRelPath(raw_path);
    if (trimmed.len == 0 or trimmed[0] == '/') return null;
    var it = std.mem.splitScalar(u8, trimmed, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) {
            return null;
        }
    }
    return trimmed;
}

/// Root-anchored `.git` and `.metafs` reserved metadata paths (case-insensitive for APFS/NTFS).
/// Nested `.git` entries (e.g. `sub/.git`) return `false` so `detectNestedGitDirs` still sees them.
pub fn isBuiltinReservedRootPath(raw_path: []const u8) bool {
    const norm = normalizePattern(raw_path);
    if (norm.len == 0) return false;
    const first = firstSegment(norm);
    return std.ascii.eqlIgnoreCase(first, ".git") or
        std.ascii.eqlIgnoreCase(first, ".metafs");
}

/// Iterative single-segment glob matcher supporting `*` (0+ bytes) and `?` (1 byte).
/// Zero allocations, zero recursion. Never treats `/` specially — callers use `matchesPattern`
/// for segment-aware path matching where `*` cannot cross `/`.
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

pub fn matchGlobAsciiIgnoreCase(pattern: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < text.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or std.ascii.toLower(pattern[pi]) == std.ascii.toLower(text[ti]))) {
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

pub fn hasGlobChars(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "*?") != null;
}

/// Returns `true` when `raw_pattern` uses Git glob syntax unsupported by the fast in-memory
/// matcher (character classes `[...]`, backslash escapes `\`, or partial `**` like `foo**bar`).
pub fn hasUnsupportedPatternSyntax(raw_pattern: []const u8) bool {
    const pat = normalizePattern(raw_pattern);
    if (pat.len == 0) return false;
    if (std.mem.indexOfAny(u8, pat, "[\\") != null) return true;
    var it = std.mem.splitScalar(u8, pat, '/');
    while (it.next()) |seg| {
        if (std.mem.indexOf(u8, seg, "**") != null and !std.mem.eql(u8, seg, "**")) {
            return true;
        }
    }
    return false;
}

pub fn hasUnsupportedPatterns(patterns: []const []const u8) bool {
    for (patterns) |pat| {
        if (hasUnsupportedPatternSyntax(pat)) return true;
    }
    return false;
}

fn firstSegment(norm_path: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, norm_path, '/')) |idx| norm_path[0..idx] else norm_path;
}

fn equalsOrInsidePrefix(path: []const u8, prefix: []const u8, ignore_case: bool) bool {
    if (prefix.len == 0 or path.len < prefix.len) return false;
    const head_eq = if (ignore_case)
        std.ascii.eqlIgnoreCase(path[0..prefix.len], prefix)
    else
        std.mem.eql(u8, path[0..prefix.len], prefix);
    if (!head_eq) return false;
    return path.len == prefix.len or path[prefix.len] == '/';
}

fn splitSegments(path: []const u8, buf: *[max_inline_segments][]const u8) ?[]const []const u8 {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (count >= max_inline_segments) return null;
        buf[count] = seg;
        count += 1;
    }
    return buf[0..count];
}

fn matchSeg(pat_seg: []const u8, text_seg: []const u8, ignore_case: bool) bool {
    return if (ignore_case)
        matchGlobAsciiIgnoreCase(pat_seg, text_seg)
    else
        matchGlob(pat_seg, text_seg);
}

fn matchesSegments(pat_segs: []const []const u8, path_segs: []const []const u8, ignore_case: bool) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;

    while (t < path_segs.len) {
        if (p < pat_segs.len and std.mem.eql(u8, pat_segs[p], "**")) {
            star_p = p;
            star_t = t;
            p += 1;
        } else if (p < pat_segs.len and matchSeg(pat_segs[p], path_segs[t], ignore_case)) {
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

/// Canonical segment-accurate path matcher used across `cow` policy, `git` excludes,
/// `scanIgnoredSeeds`, `scanWorkTree`, and `rollback`:
/// - Patterns without `/` are repo-root anchored (`build` matches `build` and `build/x`, not `sub/build`;
///   `cmake-build-*` matches `cmake-build-debug` and `cmake-build-debug/x`, not `sub/cmake-build-debug`).
/// - Patterns with `/` match segment-by-segment from repo root (`*` NEVER crosses `/`);
///   `**` matches zero or more path segments (`**/target` matches `target` and `a/b/target/x`).
/// - Matching a directory pattern matches all descendants inside that directory.
/// - Conservatively returns `false` on unsupported Git glob syntax (`[...]`, `\`, `a**b`).
pub fn matchesPattern(raw_path: []const u8, raw_pattern: []const u8) bool {
    return matchesPatternMode(raw_path, raw_pattern, false);
}

pub fn matchesPatternMode(raw_path: []const u8, raw_pattern: []const u8, ignore_case: bool) bool {
    const path = normalizePattern(raw_path);
    const pat = normalizePattern(raw_pattern);
    if (pat.len == 0 or path.len == 0) return false;
    if (hasUnsupportedPatternSyntax(pat)) return false;

    const has_slash = std.mem.indexOfScalar(u8, pat, '/') != null;
    const is_glob = hasGlobChars(pat);

    if (!has_slash) {
        if (!is_glob) return equalsOrInsidePrefix(path, pat, ignore_case);
        if (std.mem.eql(u8, pat, "**")) return true;
        return matchSeg(pat, firstSegment(path), ignore_case);
    }

    if (!is_glob) return equalsOrInsidePrefix(path, pat, ignore_case);

    var pat_buf: [max_inline_segments][]const u8 = undefined;
    var path_buf: [max_inline_segments][]const u8 = undefined;
    const pat_segs = splitSegments(pat, &pat_buf) orelse return false;
    const path_segs = splitSegments(path, &path_buf) orelse return false;

    var end: usize = 1;
    while (end <= path_segs.len) : (end += 1) {
        if (matchesSegments(pat_segs, path_segs[0..end], ignore_case)) return true;
    }
    return false;
}

pub fn matchesAnyPattern(raw_path: []const u8, patterns: []const []const u8) bool {
    for (patterns) |pat| {
        if (matchesPattern(raw_path, pat)) return true;
    }
    return false;
}

pub fn matchesAnyPatternMode(raw_path: []const u8, patterns: []const []const u8, ignore_case: bool) bool {
    for (patterns) |pat| {
        if (matchesPatternMode(raw_path, pat, ignore_case)) return true;
    }
    return false;
}

/// Returns `true` if `raw_dir` itself matches `raw_pattern` OR is a concrete ancestor directory
/// of paths that can match `raw_pattern` (e.g. `"config"` for `"config/secrets.toml"`, or
/// `"packages/alpha"` for `"packages/*/target"`). Unlike `dirMayContainMatch`, a leading `**/`
/// pattern does NOT mark arbitrary non-matching directories as concrete parents.
pub fn isPathOrAncestorOfPattern(raw_dir: []const u8, raw_pattern: []const u8, ignore_case: bool) bool {
    const dir = normalizePattern(raw_dir);
    const pat = normalizePattern(raw_pattern);
    if (dir.len == 0 or pat.len == 0) return false;
    if (matchesPatternMode(dir, pat, ignore_case)) return true;
    if (hasUnsupportedPatternSyntax(pat)) return false;

    if (std.mem.indexOfScalar(u8, pat, '/') == null) return false;
    if (!hasGlobChars(pat)) {
        return equalsOrInsidePrefix(pat, dir, ignore_case);
    }

    var pat_buf: [max_inline_segments][]const u8 = undefined;
    var dir_buf: [max_inline_segments][]const u8 = undefined;
    const pat_segs = splitSegments(pat, &pat_buf) orelse return false;
    const dir_segs = splitSegments(dir, &dir_buf) orelse return false;

    if (pat_segs.len <= dir_segs.len) return false;
    for (dir_segs, 0..) |ds, i| {
        if (std.mem.eql(u8, pat_segs[i], "**")) return false;
        if (!matchSeg(pat_segs[i], ds, ignore_case)) return false;
    }
    return true;
}

pub fn isPathOrParentOfAnyMode(raw_dir: []const u8, patterns: []const []const u8, ignore_case: bool) bool {
    for (patterns) |pat| {
        if (isPathOrAncestorOfPattern(raw_dir, pat, ignore_case)) return true;
    }
    return false;
}

/// Sound directory short-circuit predicate for O(1) `clonefileat` subtree cloning:
/// Returns `true` if `raw_dir` itself or ANY possible descendant inside `raw_dir` could match
/// `raw_pattern`.
///
/// Soundness invariant: if `dirMayContainMatch(d, pat) == false`, then `matchesPattern(d, pat)`
/// is `false` AND `matchesPattern(d ++ "/" ++ child, pat)` is `false` for all `child`.
pub fn dirMayContainMatch(raw_dir: []const u8, raw_pattern: []const u8) bool {
    const pat = normalizePattern(raw_pattern);
    if (pat.len == 0) return false;
    const norm_dir = normalizePattern(raw_dir);
    if (norm_dir.len == 0) return true;
    if (hasUnsupportedPatternSyntax(pat)) return true;

    const has_slash = std.mem.indexOfScalar(u8, pat, '/') != null;
    const is_glob = hasGlobChars(pat);

    if (!has_slash) {
        if (!is_glob) return equalsOrInsidePrefix(norm_dir, pat, false);
        if (std.mem.eql(u8, pat, "**")) return true;
        return matchGlob(pat, firstSegment(norm_dir));
    }

    if (!is_glob) {
        return equalsOrInsidePrefix(norm_dir, pat, false) or equalsOrInsidePrefix(pat, norm_dir, false);
    }

    if (std.mem.startsWith(u8, pat, "**/")) return true;

    var pat_buf: [max_inline_segments][]const u8 = undefined;
    var dir_buf: [max_inline_segments][]const u8 = undefined;
    const pat_segs = splitSegments(pat, &pat_buf) orelse return true;
    const dir_segs = splitSegments(norm_dir, &dir_buf) orelse return true;

    var prefix_end: usize = 1;
    while (prefix_end <= dir_segs.len) : (prefix_end += 1) {
        if (matchesSegments(pat_segs, dir_segs[0..prefix_end], false)) return true;
    }

    for (pat_segs[0..@min(pat_segs.len, dir_segs.len)]) |ps| {
        if (std.mem.eql(u8, ps, "**")) return true;
    }

    if (pat_segs.len <= dir_segs.len) return false;
    for (dir_segs, 0..) |ds, i| {
        if (!matchGlob(pat_segs[i], ds)) return false;
    }
    return true;
}

pub fn dirMayContainAnyMatch(raw_dir: []const u8, patterns: []const []const u8) bool {
    for (patterns) |pat| {
        if (dirMayContainMatch(raw_dir, pat)) return true;
    }
    return false;
}

test "normalizeRelPath, normalizePattern, validateSafeRelPath, and isBuiltinReservedRootPath" {
    try std.testing.expectEqualStrings("a/b", normalizeRelPath("././a/b//"));
    try std.testing.expectEqualStrings("/abs/path", normalizeRelPath("/abs/path/"));
    try std.testing.expectEqualStrings("a/b", normalizePattern("///./a/b///"));
    try std.testing.expectEqualStrings("", normalizePattern("./"));

    try std.testing.expectEqualStrings("src/main.zig", validateSafeRelPath("./src/main.zig/").?);
    for ([_][]const u8{ "", "/", "/etc/passwd", "../x", "a/../b", "a/./b", "a//b", "a\x00b" }) |bad| {
        try std.testing.expect(validateSafeRelPath(bad) == null);
    }

    try std.testing.expect(isBuiltinReservedRootPath(".git"));
    try std.testing.expect(isBuiltinReservedRootPath(".GIT/HEAD"));
    try std.testing.expect(isBuiltinReservedRootPath("./.metafs/nodes/ws_1"));
    try std.testing.expect(!isBuiltinReservedRootPath("src/.git"));
    try std.testing.expect(!isBuiltinReservedRootPath("src/.metafs"));
}

test "matchesPattern enforces segment boundaries (* never crosses /) and ** recursion" {
    // Exact & directory prefix rules
    try std.testing.expect(matchesPattern("build", "build/"));
    try std.testing.expect(matchesPattern("build/out/a.o", "./build/"));
    try std.testing.expect(!matchesPattern("builder/a.o", "build/"));
    try std.testing.expect(!matchesPattern("src/build/a.o", "build/"));

    // Root-anchored single-segment glob
    try std.testing.expect(matchesPattern("cmake-build-debug", "cmake-build-*"));
    try std.testing.expect(matchesPattern("cmake-build-debug/CMakeCache.txt", "cmake-build-*"));
    try std.testing.expect(!matchesPattern("sub/cmake-build-debug", "cmake-build-*"));

    // Multi-segment single-star glob: `*` MUST NOT cross `/`!
    try std.testing.expect(matchesPattern("packages/alpha/target", "packages/*/target"));
    try std.testing.expect(matchesPattern("packages/alpha/target/debug/bin", "packages/*/target"));
    try std.testing.expect(!matchesPattern("packages/alpha/beta/target", "packages/*/target"));
    try std.testing.expect(!matchesPattern("packages/target", "packages/*/target"));

    // Recursive `**` globs (0, 1, or N segments)
    try std.testing.expect(matchesPattern("target", "**/target"));
    try std.testing.expect(matchesPattern("target/debug", "**/target/"));
    try std.testing.expect(matchesPattern("packages/alpha/beta/target/release/app", "**/target"));
    try std.testing.expect(matchesPattern("packages/target/app", "packages/**/target"));
    try std.testing.expect(matchesPattern("packages/a/b/c/target/app", "packages/**/target"));
    try std.testing.expect(!matchesPattern("other/a/target", "packages/**/target"));

    // Case-insensitive mode
    try std.testing.expect(matchesPatternMode("Packages/Alpha/TARGET/bin", "packages/*/target", true));
    try std.testing.expect(!matchesPatternMode("Packages/Alpha/Beta/TARGET", "packages/*/target", true));

    // Unsupported Git syntax (`[...]`, `\`, `a**b`)
    try std.testing.expect(hasUnsupportedPatternSyntax("tmp[0-9]"));
    try std.testing.expect(hasUnsupportedPatternSyntax("foo\\bar"));
    try std.testing.expect(hasUnsupportedPatternSyntax("a/foo**bar/c"));
    try std.testing.expect(!matchesPattern("tmp3", "tmp[0-9]"));
    try std.testing.expect(!matchesPattern("a/foobar/c", "a/foo**bar/c"));
}

test "dirMayContainMatch soundness and isPathOrAncestorOfPattern precision" {
    // Soundness check across representative patterns and candidate directory + child pairs.
    const patterns = [_][]const u8{
        "build/",
        "packages/app/target",
        "cmake-build-*",
        "packages/*/target",
        "**/cmake-build-*",
        "a/**/z/*.tmp",
    };
    const dirs = [_][]const u8{
        "",
        "src",
        "build",
        "packages",
        "packages/app",
        "packages/lib",
        "cmake-build-debug",
        "sub",
        "a",
        "a/mid",
    };
    const children = [_][]const u8{
        "file.zig",
        "target",
        "target/debug/bin",
        "app/target/bin",
        "cmake-build-rel/out",
        "z/foo.tmp",
        "b/z/foo.tmp",
    };

    for (patterns) |pat| {
        for (dirs) |d| {
            if (!dirMayContainMatch(d, pat)) {
                try std.testing.expect(!matchesPattern(d, pat));
                for (children) |c| {
                    var joined_buf: [256]u8 = undefined;
                    const joined = if (d.len == 0)
                        c
                    else
                        try std.fmt.bufPrint(&joined_buf, "{s}/{s}", .{ d, c });
                    try std.testing.expect(!matchesPattern(joined, pat));
                }
            }
        }
    }

    // Precision: clean top-level directories short-circuit to false!
    try std.testing.expect(!dirMayContainMatch("src", "build/"));
    try std.testing.expect(!dirMayContainMatch("src", "cmake-build-*"));
    try std.testing.expect(!dirMayContainMatch("src", "packages/*/target"));
    try std.testing.expect(!dirMayContainMatch("packages/lib", "packages/app/target"));
    try std.testing.expect(dirMayContainMatch("packages/lib", "packages/*/target"));
    try std.testing.expect(dirMayContainMatch("src", "**/cmake-build-*"));

    // Ancestor precision: `**/target` does NOT mark unrelated `"src"` as an ancestor.
    try std.testing.expect(isPathOrAncestorOfPattern("config", "config/secrets.toml", false));
    try std.testing.expect(isPathOrAncestorOfPattern("packages/alpha", "packages/*/target", false));
    try std.testing.expect(!isPathOrAncestorOfPattern("src", "**/target", false));
    try std.testing.expect(isPathOrAncestorOfPattern("src/target", "**/target", false));
}
