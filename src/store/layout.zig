//! Deterministic repo IDs, collision-safe entity IDs, and `~/.metafs` layout paths
//! per DESIGN.md §2.4 and RFC v2 §1.1.

const std = @import("std");
const sqlite = @import("sqlite.zig");

pub const Error = sqlite.Error;
pub const repo_id_hex_len: usize = 16;
pub const random_id_bytes: usize = 8;

/// Rejects path-traversal characters in ID segments before joining into filesystem paths.
pub fn validateIdSegment(segment: []const u8) Error!void {
    if (segment.len == 0) return error.InvalidInput;
    if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.InvalidInput;
    for (segment) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0) return error.InvalidInput;
    }
}

/// Computes the deterministic 16-char lowercase hex SHA-256 prefix for `host_root_path`.
/// Callers should pass a canonicalized path (e.g., from `realpath`).
pub fn computeRepoId(host_root_path: []const u8) [repo_id_hex_len]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(host_root_path, &digest, .{});
    return std.fmt.bytesToHex(digest[0 .. repo_id_hex_len / 2], .lower);
}

/// Generates `<prefix>_<16 lowercase hex>` using cryptographically random bytes from `io`.
pub fn generateId(allocator: std.mem.Allocator, prefix: []const u8, io: std.Io) Error![]u8 {
    try validateIdSegment(prefix);
    var raw: [random_id_bytes]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    return try std.fmt.allocPrint(allocator, "{s}_{s}", .{ prefix, &hex });
}

/// Pure resolver for unit testing and reuse: prefers non-empty `METAFS_HOME`, else `<HOME>/.metafs`.
pub fn resolveHomeFromEnv(
    allocator: std.mem.Allocator,
    metafs_home_env: ?[]const u8,
    home_env: ?[]const u8,
) Error![]u8 {
    if (metafs_home_env) |override| {
        if (override.len > 0) return try allocator.dupe(u8, override);
    }
    if (home_env) |home| {
        if (home.len > 0) return try std.Io.Dir.path.join(allocator, &.{ home, ".metafs" });
    }
    return error.InvalidInput;
}

/// Resolves `METAFS_HOME` from a Zig 0.16 `Environ.Map`, defaulting to `~/.metafs`.
pub fn resolveMetafsHome(
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
) Error![]u8 {
    return resolveHomeFromEnv(
        allocator,
        environ_map.get("METAFS_HOME"),
        environ_map.get("HOME"),
    );
}

pub fn stateDbPath(allocator: std.mem.Allocator, metafs_home: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "state.db" });
}

pub fn locksDir(allocator: std.mem.Allocator, metafs_home: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "locks" });
}

pub fn storeLockPath(allocator: std.mem.Allocator, metafs_home: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "locks", "store.lock" });
}

pub fn buildSlotsLockPath(allocator: std.mem.Allocator, metafs_home: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "locks", "build_slots.lock" });
}

pub fn nodeLocksDir(allocator: std.mem.Allocator, metafs_home: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "locks", "nodes" });
}

pub fn nodeLockPath(
    allocator: std.mem.Allocator,
    metafs_home: []const u8,
    node_id: []const u8,
) Error![]u8 {
    try validateIdSegment(node_id);
    const filename = try std.fmt.allocPrint(allocator, "{s}.lock", .{node_id});
    defer allocator.free(filename);
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "locks", "nodes", filename });
}

pub fn repoDir(
    allocator: std.mem.Allocator,
    metafs_home: []const u8,
    repo_id: []const u8,
) Error![]u8 {
    try validateIdSegment(repo_id);
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "repos", repo_id });
}

pub fn nodeDir(
    allocator: std.mem.Allocator,
    metafs_home: []const u8,
    repo_id: []const u8,
    node_id: []const u8,
) Error![]u8 {
    try validateIdSegment(repo_id);
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "repos", repo_id, "nodes", node_id });
}

pub fn nodeIndexPath(
    allocator: std.mem.Allocator,
    metafs_home: []const u8,
    repo_id: []const u8,
    node_id: []const u8,
) Error![]u8 {
    try validateIdSegment(repo_id);
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "repos", repo_id, "nodes", node_id, "index" });
}

pub fn nodeWorkPath(
    allocator: std.mem.Allocator,
    metafs_home: []const u8,
    repo_id: []const u8,
    node_id: []const u8,
) Error![]u8 {
    try validateIdSegment(repo_id);
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "repos", repo_id, "nodes", node_id, "work" });
}

pub fn nodeRoGitDirPath(
    allocator: std.mem.Allocator,
    metafs_home: []const u8,
    repo_id: []const u8,
    node_id: []const u8,
) Error![]u8 {
    try validateIdSegment(repo_id);
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "repos", repo_id, "nodes", node_id, "ro-gitdir" });
}

pub fn nodeRoGitHeadPath(
    allocator: std.mem.Allocator,
    metafs_home: []const u8,
    repo_id: []const u8,
    node_id: []const u8,
) Error![]u8 {
    try validateIdSegment(repo_id);
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "repos", repo_id, "nodes", node_id, "ro-gitdir", "HEAD" });
}

pub fn nodeRoGitCommonDirPath(
    allocator: std.mem.Allocator,
    metafs_home: []const u8,
    repo_id: []const u8,
    node_id: []const u8,
) Error![]u8 {
    try validateIdSegment(repo_id);
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "repos", repo_id, "nodes", node_id, "ro-gitdir", "commondir" });
}

pub fn nodeEphemeralPath(
    allocator: std.mem.Allocator,
    metafs_home: []const u8,
    repo_id: []const u8,
    node_id: []const u8,
) Error![]u8 {
    try validateIdSegment(repo_id);
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "repos", repo_id, "ephemeral", node_id });
}

pub fn repoRuntimeRoot(
    allocator: std.mem.Allocator,
    metafs_home: []const u8,
    repo_id: []const u8,
) Error![]u8 {
    try validateIdSegment(repo_id);
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "repos", repo_id, "runtime" });
}

pub fn nodeRuntimeDir(
    allocator: std.mem.Allocator,
    metafs_home: []const u8,
    repo_id: []const u8,
    node_id: []const u8,
) Error![]u8 {
    try validateIdSegment(repo_id);
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "repos", repo_id, "runtime", node_id });
}

pub fn nodeBindingsJsonPath(
    allocator: std.mem.Allocator,
    metafs_home: []const u8,
    repo_id: []const u8,
    node_id: []const u8,
) Error![]u8 {
    try validateIdSegment(repo_id);
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "repos", repo_id, "runtime", node_id, "bindings.json" });
}

pub fn nodeBindingsEnvPath(
    allocator: std.mem.Allocator,
    metafs_home: []const u8,
    repo_id: []const u8,
    node_id: []const u8,
) Error![]u8 {
    try validateIdSegment(repo_id);
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ metafs_home, "repos", repo_id, "runtime", node_id, "bindings.env" });
}

// ---------------------------------------------------------------------------
// Project-local `<repo>/.metafs/` plane (RFC_LOCAL_STORAGE_AND_SLOTS.md §1)
// ---------------------------------------------------------------------------

pub fn projectStoreDir(allocator: std.mem.Allocator, host_root: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ host_root, ".metafs" });
}

pub fn projectStateDbPath(allocator: std.mem.Allocator, repo_store: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ repo_store, "state.db" });
}

pub fn projectLocksDir(allocator: std.mem.Allocator, repo_store: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ repo_store, "locks" });
}

pub fn projectNodesDir(allocator: std.mem.Allocator, repo_store: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ repo_store, "nodes" });
}

pub fn projectNodeDir(allocator: std.mem.Allocator, ws_root: []const u8, node_id: []const u8) Error![]u8 {
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ ws_root, node_id });
}

pub fn projectNodeWorkPath(allocator: std.mem.Allocator, ws_root: []const u8, node_id: []const u8) Error![]u8 {
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ ws_root, node_id, "work" });
}

pub fn projectNodeIndexPath(allocator: std.mem.Allocator, ws_root: []const u8, node_id: []const u8) Error![]u8 {
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ ws_root, node_id, "index" });
}

pub fn projectNodeRoGitDirPath(allocator: std.mem.Allocator, ws_root: []const u8, node_id: []const u8) Error![]u8 {
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ ws_root, node_id, "ro-gitdir" });
}

pub fn projectNodeEphemeralPath(allocator: std.mem.Allocator, repo_store: []const u8, node_id: []const u8) Error![]u8 {
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ repo_store, "ephemeral", node_id });
}

pub fn projectRuntimeRoot(allocator: std.mem.Allocator, repo_store: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ repo_store, "runtime" });
}

pub fn projectNodeRuntimeDir(allocator: std.mem.Allocator, repo_store: []const u8, node_id: []const u8) Error![]u8 {
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ repo_store, "runtime", node_id });
}

pub fn projectNodeBindingsJsonPath(allocator: std.mem.Allocator, repo_store: []const u8, node_id: []const u8) Error![]u8 {
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ repo_store, "runtime", node_id, "bindings.json" });
}

pub fn projectNodeBindingsEnvPath(allocator: std.mem.Allocator, repo_store: []const u8, node_id: []const u8) Error![]u8 {
    try validateIdSegment(node_id);
    return try std.Io.Dir.path.join(allocator, &.{ repo_store, "runtime", node_id, "bindings.env" });
}

pub fn projectShimsDir(allocator: std.mem.Allocator, repo_store: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ repo_store, "shims", "readonly" });
}

pub fn resolveProjectPath(allocator: std.mem.Allocator, repo_store: []const u8, stored: []const u8) Error![]u8 {
    if (std.Io.Dir.path.isAbsolute(stored)) return try allocator.dupe(u8, stored);
    return try std.Io.Dir.path.join(allocator, &.{ repo_store, stored });
}

pub fn toRelProjectPath(allocator: std.mem.Allocator, repo_store: []const u8, abs_path: []const u8) Error![]u8 {
    const base = if (repo_store.len > 1 and repo_store[repo_store.len - 1] == '/')
        repo_store[0 .. repo_store.len - 1]
    else
        repo_store;
    if (std.mem.eql(u8, abs_path, base)) return try allocator.dupe(u8, ".");
    if (abs_path.len > base.len and abs_path[base.len] == '/' and std.mem.startsWith(u8, abs_path, base)) {
        return try allocator.dupe(u8, abs_path[base.len + 1 ..]);
    }
    return try allocator.dupe(u8, abs_path);
}

// ---------------------------------------------------------------------------
// Pure host-global resource plane (`~/.metafs/resources.db`)
// ---------------------------------------------------------------------------

pub fn hostResourcesDbPath(allocator: std.mem.Allocator, host_home: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ host_home, "resources.db" });
}

pub fn hostResourcesConfigPath(allocator: std.mem.Allocator, host_home: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ host_home, "resources.json" });
}

pub fn hostResourcesLocksDir(allocator: std.mem.Allocator, host_home: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ host_home, "locks" });
}

pub fn hostResourcesLockPath(allocator: std.mem.Allocator, host_home: []const u8) Error![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ host_home, "locks", "resources.lock" });
}
