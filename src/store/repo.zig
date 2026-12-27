//! CRUD operations for `repos`.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const types = @import("types.zig");

pub const Error = sqlite.Error;
pub const Db = sqlite.Db;

pub fn insertRepo(db: *Db, input: types.RepoInsert) Error!void {
    if (input.repo_id.len == 0 or input.host_root_path.len == 0 or input.git_dir_path.len == 0 or input.ws_root_path.len == 0) {
        return error.InvalidInput;
    }
    var stmt = try db.prepare(
        \\INSERT INTO repos (
        \\    repo_id, host_root_path, git_dir_path, ws_root_path,
        \\    fs_type, cow_capability, default_adapters, default_excludes, created_at_ms, updated_at_ms
        \\) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
    );
    defer stmt.deinit();

    try stmt.bindText(1, input.repo_id);
    try stmt.bindText(2, input.host_root_path);
    try stmt.bindText(3, input.git_dir_path);
    try stmt.bindText(4, input.ws_root_path);
    try stmt.bindText(5, input.fs_type.dbName());
    try stmt.bindText(6, input.cow_capability.dbName());
    try stmt.bindText(7, input.default_adapters_json);
    try stmt.bindText(8, input.default_excludes_json);
    try stmt.bindInt64(9, input.created_at_ms);
    try stmt.bindInt64(10, input.updated_at_ms);
    try stmt.execDone();
}

fn readRepoRow(allocator: std.mem.Allocator, stmt: *const sqlite.Stmt) Error!types.RepoRecord {
    const repo_id = try stmt.columnTextDupe(allocator, 0);
    errdefer allocator.free(repo_id);
    const host_root_path = try stmt.columnTextDupe(allocator, 1);
    errdefer allocator.free(host_root_path);
    const git_dir_path = try stmt.columnTextDupe(allocator, 2);
    errdefer allocator.free(git_dir_path);
    const ws_root_path = try stmt.columnTextDupe(allocator, 3);
    errdefer allocator.free(ws_root_path);
    const fs_type = try types.FsType.fromDbName(stmt.columnText(4));
    const cow_capability = try types.parseCowCapability(stmt.columnText(5));
    const default_adapters_json = try stmt.columnTextDupe(allocator, 6);
    errdefer allocator.free(default_adapters_json);
    const default_excludes_json = try stmt.columnTextDupe(allocator, 7);
    errdefer allocator.free(default_excludes_json);

    return .{
        .repo_id = repo_id,
        .host_root_path = host_root_path,
        .git_dir_path = git_dir_path,
        .ws_root_path = ws_root_path,
        .fs_type = fs_type,
        .cow_capability = cow_capability,
        .default_adapters_json = default_adapters_json,
        .default_excludes_json = default_excludes_json,
        .created_at_ms = stmt.columnInt64(8),
        .updated_at_ms = stmt.columnInt64(9),
    };
}

pub fn getRepoByRoot(
    allocator: std.mem.Allocator,
    db: *Db,
    host_root_path: []const u8,
) Error!?types.RepoRecord {
    var stmt = try db.prepare(
        \\SELECT repo_id, host_root_path, git_dir_path, ws_root_path,
        \\       fs_type, cow_capability, default_adapters, default_excludes, created_at_ms, updated_at_ms
        \\FROM repos
        \\WHERE host_root_path = ?;
    );
    defer stmt.deinit();
    try stmt.bindText(1, host_root_path);
    if (!try stmt.step()) return null;
    return try readRepoRow(allocator, &stmt);
}

pub fn getRepoById(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id: []const u8,
) Error!?types.RepoRecord {
    var stmt = try db.prepare(
        \\SELECT repo_id, host_root_path, git_dir_path, ws_root_path,
        \\       fs_type, cow_capability, default_adapters, default_excludes, created_at_ms, updated_at_ms
        \\FROM repos
        \\WHERE repo_id = ?;
    );
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);
    if (!try stmt.step()) return null;
    return try readRepoRow(allocator, &stmt);
}

/// Returns the single repository metadata row stored inside `<repo>/.metafs/state.db`
/// without matching `host_root_path`, enabling zero-migration `mv <repo>` relocation.
pub fn getPrimaryRepo(
    allocator: std.mem.Allocator,
    db: *Db,
) Error!?types.RepoRecord {
    var stmt = try db.prepare(
        \\SELECT repo_id, host_root_path, git_dir_path, ws_root_path,
        \\       fs_type, cow_capability, default_adapters, default_excludes, created_at_ms, updated_at_ms
        \\FROM repos
        \\ORDER BY created_at_ms ASC
        \\LIMIT 1;
    );
    defer stmt.deinit();
    if (!try stmt.step()) return null;
    return try readRepoRow(allocator, &stmt);
}
