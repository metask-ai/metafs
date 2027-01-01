//! CRUD operations for `workspaces`, `deleted_workspaces`, Layer B1 (`node_policy_map`),
//! and Layer B2 (`node_seed_entries`) in schema v4.

const std = @import("std");
const core = @import("core");
const sqlite = @import("sqlite.zig");
const types = @import("types.zig");

pub const Error = sqlite.Error;
pub const Db = sqlite.Db;

const layout = @import("layout.zig");

const workspace_select_cols =
    "node_id, repo_id, name, state, backend_used, work_path, ephemeral_root_path, index_path, " ++
    "base_commit_sha, cursor_commit_sha, public_base_sha, next_seq, " ++
    "origin_commit_sha, origin_kind, origin_source_node_id, origin_source_name, " ++
    "born_dirty, host_dirty_state, last_export_ref, last_export_sha, last_export_tree_sha, " ++
    "build_generation, slot, host_alloc_token, slot_values_json, created_at_ms, updated_at_ms, metadata_json";

const deleted_workspace_select_cols =
    "node_id, repo_id, name, origin_commit_sha, origin_kind, origin_source_node_id, " ++
    "origin_source_name, base_commit_sha, last_cursor_commit_sha, last_export_ref, " ++
    "last_export_sha, born_dirty, discarded_unexported, slot_released, " ++
    "created_at_ms, deleted_at_ms, deleted_by_op_id";

fn validateWorkspaceInsert(input: types.WorkspaceInsert) Error!void {
    if (input.node_id.len == 0 or
        input.repo_id.len == 0 or
        input.name.len == 0 or
        input.work_path.len == 0 or
        input.index_path.len == 0)
    {
        return error.InvalidInput;
    }
    if (input.backend_used == .host_direct) return error.InvalidInput;
    if (input.next_seq < 1 or input.build_generation < 0) return error.InvalidInput;
    if (input.slot) |s| {
        if (s < 0) return error.InvalidInput;
    }
}

fn readWorkspaceRow(allocator: std.mem.Allocator, stmt: *const sqlite.Stmt) Error!types.WorkspaceRecord {
    const node_id = try stmt.columnTextDupe(allocator, 0);
    errdefer allocator.free(node_id);
    const repo_id = try stmt.columnTextDupe(allocator, 1);
    errdefer allocator.free(repo_id);
    const name = try stmt.columnTextDupe(allocator, 2);
    errdefer allocator.free(name);
    const state = try types.parseNodeState(stmt.columnText(3));
    const backend_used = try types.parseBackendUsed(stmt.columnText(4));
    const work_path = try stmt.columnTextDupe(allocator, 5);
    errdefer allocator.free(work_path);
    const ephemeral_root_path = try stmt.columnOptTextDupe(allocator, 6);
    errdefer if (ephemeral_root_path) |s| allocator.free(s);
    const index_path = try stmt.columnTextDupe(allocator, 7);
    errdefer allocator.free(index_path);
    const base_commit_sha = try stmt.columnTextDupe(allocator, 8);
    errdefer allocator.free(base_commit_sha);
    const cursor_commit_sha = try stmt.columnTextDupe(allocator, 9);
    errdefer allocator.free(cursor_commit_sha);
    const public_base_sha = try stmt.columnOptTextDupe(allocator, 10);
    errdefer if (public_base_sha) |s| allocator.free(s);
    const next_seq = stmt.columnInt64(11);
    const origin_commit_sha = try stmt.columnOptTextDupe(allocator, 12);
    errdefer if (origin_commit_sha) |s| allocator.free(s);
    const origin_kind = try types.parseOriginKind(stmt.columnText(13));
    const origin_source_node_id = try stmt.columnOptTextDupe(allocator, 14);
    errdefer if (origin_source_node_id) |s| allocator.free(s);
    const origin_source_name = try stmt.columnOptTextDupe(allocator, 15);
    errdefer if (origin_source_name) |s| allocator.free(s);
    const born_dirty = stmt.columnInt64(16) != 0;
    const host_dirty_state = try types.parseHostDirtyState(stmt.columnText(17));
    const last_export_ref = try stmt.columnOptTextDupe(allocator, 18);
    errdefer if (last_export_ref) |s| allocator.free(s);
    const last_export_sha = try stmt.columnOptTextDupe(allocator, 19);
    errdefer if (last_export_sha) |s| allocator.free(s);
    const last_export_tree_sha = try stmt.columnOptTextDupe(allocator, 20);
    errdefer if (last_export_tree_sha) |s| allocator.free(s);
    const host_alloc_token = try stmt.columnOptTextDupe(allocator, 23);
    errdefer if (host_alloc_token) |s| allocator.free(s);
    const slot_values_json = try stmt.columnTextDupe(allocator, 24);
    errdefer allocator.free(slot_values_json);
    const metadata_json = try stmt.columnTextDupe(allocator, 27);
    errdefer allocator.free(metadata_json);

    return .{
        .node_id = node_id,
        .repo_id = repo_id,
        .name = name,
        .state = state,
        .backend_used = backend_used,
        .work_path = work_path,
        .ephemeral_root_path = ephemeral_root_path,
        .index_path = index_path,
        .base_commit_sha = base_commit_sha,
        .cursor_commit_sha = cursor_commit_sha,
        .public_base_sha = public_base_sha,
        .next_seq = next_seq,
        .origin_commit_sha = origin_commit_sha,
        .origin_kind = origin_kind,
        .origin_source_node_id = origin_source_node_id,
        .origin_source_name = origin_source_name,
        .born_dirty = born_dirty,
        .host_dirty_state = host_dirty_state,
        .last_export_ref = last_export_ref,
        .last_export_sha = last_export_sha,
        .last_export_tree_sha = last_export_tree_sha,
        .build_generation = stmt.columnInt64(21),
        .slot = stmt.columnOptInt64(22),
        .host_alloc_token = host_alloc_token,
        .slot_values_json = slot_values_json,
        .created_at_ms = stmt.columnInt64(25),
        .updated_at_ms = stmt.columnInt64(26),
        .metadata_json = metadata_json,
    };
}

fn readDeletedWorkspaceRow(
    allocator: std.mem.Allocator,
    stmt: *const sqlite.Stmt,
) Error!types.DeletedWorkspaceRecord {
    const node_id = try stmt.columnTextDupe(allocator, 0);
    errdefer allocator.free(node_id);
    const repo_id = try stmt.columnTextDupe(allocator, 1);
    errdefer allocator.free(repo_id);
    const name = try stmt.columnTextDupe(allocator, 2);
    errdefer allocator.free(name);
    const origin_commit_sha = try stmt.columnOptTextDupe(allocator, 3);
    errdefer if (origin_commit_sha) |s| allocator.free(s);
    const origin_kind = try types.parseOriginKind(stmt.columnText(4));
    const origin_source_node_id = try stmt.columnOptTextDupe(allocator, 5);
    errdefer if (origin_source_node_id) |s| allocator.free(s);
    const origin_source_name = try stmt.columnOptTextDupe(allocator, 6);
    errdefer if (origin_source_name) |s| allocator.free(s);
    const base_commit_sha = try stmt.columnTextDupe(allocator, 7);
    errdefer allocator.free(base_commit_sha);
    const last_cursor_commit_sha = try stmt.columnOptTextDupe(allocator, 8);
    errdefer if (last_cursor_commit_sha) |s| allocator.free(s);
    const last_export_ref = try stmt.columnOptTextDupe(allocator, 9);
    errdefer if (last_export_ref) |s| allocator.free(s);
    const last_export_sha = try stmt.columnOptTextDupe(allocator, 10);
    errdefer if (last_export_sha) |s| allocator.free(s);
    const deleted_by_op_id = try stmt.columnOptTextDupe(allocator, 16);
    errdefer if (deleted_by_op_id) |s| allocator.free(s);

    return .{
        .node_id = node_id,
        .repo_id = repo_id,
        .name = name,
        .origin_commit_sha = origin_commit_sha,
        .origin_kind = origin_kind,
        .origin_source_node_id = origin_source_node_id,
        .origin_source_name = origin_source_name,
        .base_commit_sha = base_commit_sha,
        .last_cursor_commit_sha = last_cursor_commit_sha,
        .last_export_ref = last_export_ref,
        .last_export_sha = last_export_sha,
        .born_dirty = stmt.columnInt64(11) != 0,
        .discarded_unexported = stmt.columnInt64(12) != 0,
        .slot_released = stmt.columnOptInt64(13),
        .created_at_ms = stmt.columnInt64(14),
        .deleted_at_ms = stmt.columnInt64(15),
        .deleted_by_op_id = deleted_by_op_id,
    };
}

pub fn insertWorkspace(db: *Db, input: types.WorkspaceInsert) Error!void {
    try validateWorkspaceInsert(input);
    var stmt = try db.prepare(
        \\INSERT INTO workspaces (
        \\    node_id, repo_id, name, state, backend_used, work_path, ephemeral_root_path, index_path,
        \\    base_commit_sha, cursor_commit_sha, public_base_sha, next_seq,
        \\    origin_commit_sha, origin_kind, origin_source_node_id, origin_source_name,
        \\    born_dirty, host_dirty_state, last_export_ref, last_export_sha, last_export_tree_sha,
        \\    build_generation, slot, host_alloc_token, slot_values_json, created_at_ms, updated_at_ms, metadata_json
        \\) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
    );
    defer stmt.deinit();

    try stmt.bindText(1, input.node_id);
    try stmt.bindText(2, input.repo_id);
    try stmt.bindText(3, input.name);
    try stmt.bindText(4, input.state.asString());
    try stmt.bindText(5, input.backend_used.dbName());
    try stmt.bindText(6, input.work_path);
    try stmt.bindOptText(7, input.ephemeral_root_path);
    try stmt.bindText(8, input.index_path);
    try stmt.bindText(9, input.base_commit_sha);
    try stmt.bindText(10, input.cursor_commit_sha);
    try stmt.bindOptText(11, input.public_base_sha);
    try stmt.bindInt64(12, input.next_seq);
    try stmt.bindOptText(13, input.origin_commit_sha);
    try stmt.bindText(14, input.origin_kind.asString());
    try stmt.bindOptText(15, input.origin_source_node_id);
    try stmt.bindOptText(16, input.origin_source_name);
    try stmt.bindInt64(17, if (input.born_dirty) 1 else 0);
    try stmt.bindText(18, input.host_dirty_state.asString());
    try stmt.bindOptText(19, input.last_export_ref);
    try stmt.bindOptText(20, input.last_export_sha);
    try stmt.bindOptText(21, input.last_export_tree_sha);
    try stmt.bindInt64(22, input.build_generation);
    try stmt.bindOptInt64(23, input.slot);
    try stmt.bindOptText(24, input.host_alloc_token);
    try stmt.bindText(25, if (input.slot_values_json.len == 0) "{}" else input.slot_values_json);
    try stmt.bindInt64(26, input.created_at_ms);
    try stmt.bindInt64(27, input.updated_at_ms);
    try stmt.bindText(28, input.metadata_json);
    try stmt.execDone();
}

fn isExactInStoreWorkspaceTail(tail: []const u8, node_id: []const u8) bool {
    if (node_id.len == 0) return false;
    if (std.mem.startsWith(u8, tail, "nodes/")) {
        const rest = tail["nodes/".len..];
        if (!std.mem.startsWith(u8, rest, node_id)) return false;
        const leaf = rest[node_id.len..];
        return std.mem.eql(u8, leaf, "/work") or std.mem.eql(u8, leaf, "/index");
    }
    if (std.mem.startsWith(u8, tail, "ephemeral/")) {
        const rest = tail["ephemeral/".len..];
        return std.mem.eql(u8, rest, node_id);
    }
    return false;
}

fn relocateInStorePathIfNeeded(
    allocator: std.mem.Allocator,
    repo_store: []const u8,
    node_id: []const u8,
    stored: []const u8,
) Error!?[]u8 {
    if (!std.Io.Dir.path.isAbsolute(stored)) {
        return try layout.resolveProjectPath(allocator, repo_store, stored);
    }
    const marker = "/.metafs/";
    if (std.mem.lastIndexOf(u8, stored, marker)) |idx| {
        const tail = stored[idx + marker.len ..];
        if (isExactInStoreWorkspaceTail(tail, node_id)) {
            const candidate = try layout.resolveProjectPath(allocator, repo_store, tail);
            if (!std.mem.eql(u8, candidate, stored)) return candidate;
            allocator.free(candidate);
        }
    }
    return null;
}

/// Resolves repo-relative (or relocated in-store `<old_repo>/.metafs/...`) `work_path`,
/// `index_path`, and `ephemeral_root_path` stored in `<repo>/.metafs/state.db` against
/// the live canonical `repo_store` directory while leaving external `--ws-root` paths intact.
pub fn hydrateWorkspacePaths(
    allocator: std.mem.Allocator,
    repo_store: []const u8,
    ws: *types.WorkspaceRecord,
) Error!void {
    if (try relocateInStorePathIfNeeded(allocator, repo_store, ws.node_id, ws.work_path)) |abs| {
        allocator.free(ws.work_path);
        ws.work_path = abs;
    }
    if (try relocateInStorePathIfNeeded(allocator, repo_store, ws.node_id, ws.index_path)) |abs| {
        allocator.free(ws.index_path);
        ws.index_path = abs;
    }
    if (ws.ephemeral_root_path) |ep| {
        if (try relocateInStorePathIfNeeded(allocator, repo_store, ws.node_id, ep)) |abs| {
            allocator.free(ep);
            ws.ephemeral_root_path = abs;
        }
    }
}

pub fn updateWorkspaceSlotValues(
    db: *Db,
    node_id: []const u8,
    slot_values_json: []const u8,
    updated_at_ms: i64,
) Error!void {
    var stmt = try db.prepare(
        "UPDATE workspaces SET slot_values_json = ?, updated_at_ms = ? WHERE node_id = ?;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, if (slot_values_json.len == 0) "{}" else slot_values_json);
    try stmt.bindInt64(2, updated_at_ms);
    try stmt.bindText(3, node_id);
    try stmt.execDone();
    if (db.changes() != 1) return error.NotFound;
}

/// Returns the smallest free non-negative workspace slot (`0, 1, 2, ...`) for `repo_id`.
/// Call inside a `BEGIN IMMEDIATE` transaction before `insertWorkspace`.
pub fn allocateSmallestFreeSlot(db: *Db, repo_id: []const u8) Error!i64 {
    if (repo_id.len == 0) return error.InvalidInput;
    var stmt = try db.prepare(
        "SELECT slot FROM workspaces WHERE repo_id = ? AND slot IS NOT NULL ORDER BY slot ASC;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);

    var candidate: i64 = 0;
    while (try stmt.step()) {
        const used = stmt.columnInt64(0);
        if (used < candidate) continue;
        if (used == candidate) {
            candidate = std.math.add(i64, candidate, 1) catch return error.StateConflict;
        } else {
            break;
        }
    }
    return candidate;
}

pub fn getWorkspaceById(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
) Error!?types.WorkspaceRecord {
    var stmt = try db.prepare("SELECT " ++ workspace_select_cols ++ " FROM workspaces WHERE node_id = ?;");
    defer stmt.deinit();
    try stmt.bindText(1, node_id);
    if (!try stmt.step()) return null;
    return try readWorkspaceRow(allocator, &stmt);
}

pub fn getWorkspaceByName(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id: []const u8,
    name: []const u8,
) Error!?types.WorkspaceRecord {
    var stmt = try db.prepare(
        "SELECT " ++ workspace_select_cols ++ " FROM workspaces WHERE repo_id = ? AND name = ? LIMIT 1;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);
    try stmt.bindText(2, name);
    if (!try stmt.step()) return null;
    return try readWorkspaceRow(allocator, &stmt);
}

pub fn getWorkspaceByWorkPath(
    allocator: std.mem.Allocator,
    db: *Db,
    work_path: []const u8,
) Error!?types.WorkspaceRecord {
    if (work_path.len == 0) return error.InvalidInput;
    var stmt = try db.prepare(
        "SELECT " ++ workspace_select_cols ++ " FROM workspaces WHERE work_path = ? LIMIT 1;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, work_path);
    if (!try stmt.step()) return null;
    return try readWorkspaceRow(allocator, &stmt);
}

pub fn listWorkspaces(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id: []const u8,
) Error![]types.WorkspaceRecord {
    var stmt = try db.prepare(
        "SELECT " ++ workspace_select_cols ++ " FROM workspaces WHERE repo_id = ? ORDER BY name ASC;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);

    var out: std.ArrayList(types.WorkspaceRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        var rec = try readWorkspaceRow(allocator, &stmt);
        errdefer rec.deinit(allocator);
        try out.append(allocator, rec);
    }
    return try out.toOwnedSlice(allocator);
}

/// Returns workspaces stuck in transient states (`'creating'` or `'deleting'`) for `doctor --repair`.
pub fn listStuckWorkspaces(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id: []const u8,
) Error![]types.WorkspaceRecord {
    if (repo_id.len == 0) return error.InvalidInput;
    var stmt = try db.prepare(
        "SELECT " ++ workspace_select_cols ++
            " FROM workspaces WHERE repo_id = ? AND state IN ('creating', 'deleting') " ++
            "ORDER BY updated_at_ms ASC, node_id ASC;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);

    var out: std.ArrayList(types.WorkspaceRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        var rec = try readWorkspaceRow(allocator, &stmt);
        errdefer rec.deinit(allocator);
        try out.append(allocator, rec);
    }
    return try out.toOwnedSlice(allocator);
}

/// Compare-and-swap state transition guarded by `core.NodeState.canTransitionTo`
/// and `WHERE node_id = ? AND state = ?` (`sqlite3_changes() == 1`).
/// For `doctor --repair` cleanup on a stuck `creating` node, perform the 2-step sequence
/// `creating -> corrupted -> deleting` inside a single `BEGIN IMMEDIATE` transaction.
pub fn transitionWorkspaceState(
    db: *Db,
    node_id: []const u8,
    from_state: core.NodeState,
    to_state: core.NodeState,
    updated_at_ms: i64,
) Error!void {
    if (!from_state.canTransitionTo(to_state)) return error.InvalidStateTransition;

    var stmt = try db.prepare(
        \\UPDATE workspaces
        \\SET state = ?, updated_at_ms = ?
        \\WHERE node_id = ? AND state = ?;
    );
    defer stmt.deinit();

    try stmt.bindText(1, to_state.asString());
    try stmt.bindInt64(2, updated_at_ms);
    try stmt.bindText(3, node_id);
    try stmt.bindText(4, from_state.asString());
    try stmt.execDone();

    if (db.changes() != 1) return error.StateConflict;
}

/// Atomically marks a `creating` workspace as `ready` and records its baseline metadata.
pub fn updateWorkspaceReady(
    db: *Db,
    node_id: []const u8,
    base_commit_sha: []const u8,
    cursor_commit_sha: []const u8,
    public_base_sha: ?[]const u8,
    origin_commit_sha: ?[]const u8,
    born_dirty: bool,
    host_dirty_state: core.HostDirtyState,
    updated_at_ms: i64,
) Error!void {
    try core.rv.require(
        core.isFullHexSha(base_commit_sha) and core.isFullHexSha(cursor_commit_sha),
        "ws_ready_requires_40hex_shas",
    );
    if (public_base_sha) |p| {
        try core.rv.require(core.isFullHexSha(p), "ws_ready_public_base_40hex");
    }
    var stmt = try db.prepare(
        \\UPDATE workspaces
        \\SET state = 'ready',
        \\    base_commit_sha = ?,
        \\    cursor_commit_sha = ?,
        \\    public_base_sha = ?,
        \\    origin_commit_sha = ?,
        \\    born_dirty = ?,
        \\    host_dirty_state = ?,
        \\    updated_at_ms = ?
        \\WHERE node_id = ? AND state = 'creating';
    );
    defer stmt.deinit();

    try stmt.bindText(1, base_commit_sha);
    try stmt.bindText(2, cursor_commit_sha);
    try stmt.bindOptText(3, public_base_sha);
    try stmt.bindOptText(4, origin_commit_sha);
    try stmt.bindInt64(5, if (born_dirty) 1 else 0);
    try stmt.bindText(6, host_dirty_state.asString());
    try stmt.bindInt64(7, updated_at_ms);
    try stmt.bindText(8, node_id);
    try stmt.execDone();

    if (db.changes() != 1) return error.StateConflict;
}

/// Updates `backend_used` when runtime cloning falls back (e.g., copy fallback).
pub fn updateWorkspaceBackendUsed(
    db: *Db,
    node_id: []const u8,
    backend_used: core.BackendUsed,
    updated_at_ms: i64,
) Error!void {
    if (backend_used == .host_direct) return error.InvalidInput;
    var stmt = try db.prepare(
        \\UPDATE workspaces
        \\SET backend_used = ?, updated_at_ms = ?
        \\WHERE node_id = ?;
    );
    defer stmt.deinit();

    try stmt.bindText(1, backend_used.dbName());
    try stmt.bindInt64(2, updated_at_ms);
    try stmt.bindText(3, node_id);
    try stmt.execDone();

    if (db.changes() != 1) return error.NotFound;
}

pub fn updateWorkspaceCursor(
    db: *Db,
    node_id: []const u8,
    cursor_commit_sha: []const u8,
    bump_build_generation: bool,
    updated_at_ms: i64,
) Error!void {
    try core.rv.require(core.isFullHexSha(cursor_commit_sha), "ws_cursor_requires_40hex_sha");
    const sql: [:0]const u8 = if (bump_build_generation)
        \\UPDATE workspaces
        \\SET cursor_commit_sha = ?,
        \\    build_generation = build_generation + 1,
        \\    updated_at_ms = ?
        \\WHERE node_id = ?;
    else
        \\UPDATE workspaces
        \\SET cursor_commit_sha = ?,
        \\    updated_at_ms = ?
        \\WHERE node_id = ?;
    ;

    var stmt = try db.prepare(sql);
    defer stmt.deinit();

    try stmt.bindText(1, cursor_commit_sha);
    try stmt.bindInt64(2, updated_at_ms);
    try stmt.bindText(3, node_id);
    try stmt.execDone();

    if (db.changes() != 1) return error.NotFound;
}

pub fn updateWorkspaceExport(
    db: *Db,
    node_id: []const u8,
    export_ref: []const u8,
    export_sha: []const u8,
    export_tree_sha: []const u8,
    updated_at_ms: i64,
) Error!void {
    var stmt = try db.prepare(
        \\UPDATE workspaces
        \\SET last_export_ref = ?,
        \\    last_export_sha = ?,
        \\    last_export_tree_sha = ?,
        \\    updated_at_ms = ?
        \\WHERE node_id = ?;
    );
    defer stmt.deinit();

    try stmt.bindText(1, export_ref);
    try stmt.bindText(2, export_sha);
    try stmt.bindText(3, export_tree_sha);
    try stmt.bindInt64(4, updated_at_ms);
    try stmt.bindText(5, node_id);
    try stmt.execDone();

    if (db.changes() != 1) return error.NotFound;
}

/// Atomically reserves the current monotonic `next_seq` (`1, 2, ...`), increments
/// `workspaces.next_seq` by 1, and returns the reserved `seq`.
pub fn incrementWorkspaceNextSeq(
    db: *Db,
    node_id: []const u8,
    updated_at_ms: i64,
) Error!i64 {
    if (node_id.len == 0) return error.InvalidInput;
    var stmt = try db.prepare(
        \\UPDATE workspaces
        \\SET next_seq = next_seq + 1,
        \\    updated_at_ms = ?
        \\WHERE node_id = ?
        \\RETURNING next_seq - 1;
    );
    defer stmt.deinit();

    try stmt.bindInt64(1, updated_at_ms);
    try stmt.bindText(2, node_id);
    if (!try stmt.step()) return error.NotFound;
    return stmt.columnInt64(0);
}

/// Replaces `metadata_json` and `updated_at_ms` for `node_id`.
/// Returns `error.NotFound` if no matching row exists.
pub fn updateWorkspaceMetadata(
    db: *Db,
    node_id: []const u8,
    metadata_json: []const u8,
    updated_at_ms: i64,
) Error!void {
    var stmt = try db.prepare(
        \\UPDATE workspaces
        \\SET metadata_json = ?,
        \\    updated_at_ms = ?
        \\WHERE node_id = ?;
    );
    defer stmt.deinit();

    try stmt.bindText(1, metadata_json);
    try stmt.bindInt64(2, updated_at_ms);
    try stmt.bindText(3, node_id);
    try stmt.execDone();

    if (db.changes() != 1) return error.NotFound;
}

/// Completes O(1) workspace deletion in a single atomic savepoint/transaction:
/// deletes the `workspaces` row (requiring `state = 'deleting'`; `ON DELETE CASCADE`
/// wipes `snapshot_cache`, `node_policy_map`, and `node_seed_entries`), immediately
/// freeing `name` and `slot`, and inserts the immutable audit row in `deleted_workspaces`.
/// `op_journal` rows carry no FK on `node_id` and survive intact.
pub fn completeWorkspaceDeletion(
    db: *Db,
    audit: types.DeletedWorkspaceInsert,
) Error!void {
    if (audit.node_id.len == 0 or audit.repo_id.len == 0 or audit.name.len == 0) {
        return error.InvalidInput;
    }

    try db.savepoint("SAVEPOINT metafs_complete_delete;");
    errdefer db.rollbackSavepoint(
        "ROLLBACK TO SAVEPOINT metafs_complete_delete;",
        "RELEASE SAVEPOINT metafs_complete_delete;",
    );

    {
        var del = try db.prepare("DELETE FROM workspaces WHERE node_id = ? AND state = 'deleting';");
        defer del.deinit();
        try del.bindText(1, audit.node_id);
        try del.execDone();
        if (db.changes() != 1) return error.StateConflict;
    }

    {
        var ins = try db.prepare(
            \\INSERT INTO deleted_workspaces (
            \\    node_id, repo_id, name, origin_commit_sha, origin_kind,
            \\    origin_source_node_id, origin_source_name, base_commit_sha,
            \\    last_cursor_commit_sha, last_export_ref, last_export_sha,
            \\    born_dirty, discarded_unexported, slot_released,
            \\    created_at_ms, deleted_at_ms, deleted_by_op_id
            \\) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        );
        defer ins.deinit();
        try ins.bindText(1, audit.node_id);
        try ins.bindText(2, audit.repo_id);
        try ins.bindText(3, audit.name);
        try ins.bindOptText(4, audit.origin_commit_sha);
        try ins.bindText(5, audit.origin_kind.asString());
        try ins.bindOptText(6, audit.origin_source_node_id);
        try ins.bindOptText(7, audit.origin_source_name);
        try ins.bindText(8, audit.base_commit_sha);
        try ins.bindOptText(9, audit.last_cursor_commit_sha);
        try ins.bindOptText(10, audit.last_export_ref);
        try ins.bindOptText(11, audit.last_export_sha);
        try ins.bindInt64(12, if (audit.born_dirty) 1 else 0);
        try ins.bindInt64(13, if (audit.discarded_unexported) 1 else 0);
        try ins.bindOptInt64(14, audit.slot_released);
        try ins.bindInt64(15, audit.created_at_ms);
        try ins.bindInt64(16, audit.deleted_at_ms);
        try ins.bindOptText(17, audit.deleted_by_op_id);
        try ins.execDone();
    }

    try db.releaseSavepoint("RELEASE SAVEPOINT metafs_complete_delete;");
}

/// Deletes an embryonic `creating` workspace row that failed synchronously before
/// any `work/` tree or uncleaned Git ref existed (`ON DELETE CASCADE` cleans any
/// child rows without inserting a bogus `deleted_workspaces` audit entry).
pub fn deleteAbortedCreatingWorkspace(db: *Db, node_id: []const u8) Error!void {
    if (node_id.len == 0) return error.InvalidInput;
    var del = try db.prepare("DELETE FROM workspaces WHERE node_id = ? AND state = 'creating';");
    defer del.deinit();
    try del.bindText(1, node_id);
    try del.execDone();
    if (db.changes() != 1) return error.StateConflict;
}

/// Deletes a `.corrupted` ghost workspace row (verified by caller to have no on-disk
/// `work/` directory and no live Git refs) without inserting a bogus `deleted_workspaces` entry.
pub fn deleteCorruptedGhostWorkspace(db: *Db, node_id: []const u8) Error!void {
    if (node_id.len == 0) return error.InvalidInput;
    var del = try db.prepare("DELETE FROM workspaces WHERE node_id = ? AND state = 'corrupted';");
    defer del.deinit();
    try del.bindText(1, node_id);
    try del.execDone();
    if (db.changes() != 1) return error.StateConflict;
}

pub fn listDeletedWorkspaces(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id: []const u8,
) Error![]types.DeletedWorkspaceRecord {
    var stmt = try db.prepare(
        "SELECT " ++ deleted_workspace_select_cols ++
            " FROM deleted_workspaces WHERE repo_id = ? ORDER BY deleted_at_ms DESC, node_id ASC;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);

    var out: std.ArrayList(types.DeletedWorkspaceRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        var rec = try readDeletedWorkspaceRow(allocator, &stmt);
        errdefer rec.deinit(allocator);
        try out.append(allocator, rec);
    }
    return try out.toOwnedSlice(allocator);
}

pub fn findLatestDeletedByName(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id: []const u8,
    name: []const u8,
) Error!?types.DeletedWorkspaceRecord {
    var stmt = try db.prepare(
        "SELECT " ++ deleted_workspace_select_cols ++
            " FROM deleted_workspaces WHERE repo_id = ? AND name = ? " ++
            "ORDER BY deleted_at_ms DESC, node_id DESC LIMIT 1;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);
    try stmt.bindText(2, name);
    if (!try stmt.step()) return null;
    return try readDeletedWorkspaceRow(allocator, &stmt);
}

/// Upserts Layer B1 materialization policy rows atomically (safe standalone or inside caller tx).
pub fn putPolicyEntries(
    db: *Db,
    node_id: []const u8,
    entries: []const types.PolicyEntryInput,
) Error!void {
    if (entries.len == 0) return;

    try db.savepoint("SAVEPOINT metafs_put_policy;");
    errdefer db.rollbackSavepoint(
        "ROLLBACK TO SAVEPOINT metafs_put_policy;",
        "RELEASE SAVEPOINT metafs_put_policy;",
    );

    var stmt = try db.prepare(
        \\INSERT INTO node_policy_map (
        \\    node_id, rel_path, entry_kind, policy, placement, seed_mode, source_rule, bytes_hint
        \\) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        \\ON CONFLICT(node_id, rel_path) DO UPDATE SET
        \\    entry_kind = excluded.entry_kind,
        \\    policy = excluded.policy,
        \\    placement = excluded.placement,
        \\    seed_mode = excluded.seed_mode,
        \\    source_rule = excluded.source_rule,
        \\    bytes_hint = excluded.bytes_hint;
    );
    defer stmt.deinit();

    for (entries) |entry| {
        if (entry.bytes_hint < 0) return error.InvalidInput;
        try stmt.reset();
        try stmt.clearBindings();
        try stmt.bindText(1, node_id);
        try stmt.bindText(2, entry.rel_path);
        try stmt.bindText(3, entry.entry_kind.dbName());
        try stmt.bindText(4, entry.policy.asString());
        try stmt.bindText(5, entry.placement.asString());
        try stmt.bindText(6, entry.seed_mode.asString());
        try stmt.bindText(7, entry.source_rule);
        try stmt.bindInt64(8, entry.bytes_hint);
        try stmt.execDone();
    }

    try db.releaseSavepoint("RELEASE SAVEPOINT metafs_put_policy;");
}

pub fn listPolicyEntries(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
) Error![]types.PolicyEntryRecord {
    var stmt = try db.prepare(
        \\SELECT node_id, rel_path, entry_kind, policy, placement, seed_mode, source_rule, bytes_hint
        \\FROM node_policy_map
        \\WHERE node_id = ?
        \\ORDER BY rel_path ASC;
    );
    defer stmt.deinit();
    try stmt.bindText(1, node_id);

    var out: std.ArrayList(types.PolicyEntryRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        const nid = try stmt.columnTextDupe(allocator, 0);
        errdefer allocator.free(nid);
        const rel_path = try stmt.columnTextDupe(allocator, 1);
        errdefer allocator.free(rel_path);
        const entry_kind = try types.PolicyEntryKind.fromDbName(stmt.columnText(2));
        const policy = try types.parsePolicyKind(stmt.columnText(3));
        const placement = try types.parsePlacement(stmt.columnText(4));
        const seed_mode = try types.parseSeedMode(stmt.columnText(5));
        const source_rule = try stmt.columnTextDupe(allocator, 6);
        errdefer allocator.free(source_rule);

        try out.append(allocator, .{
            .node_id = nid,
            .rel_path = rel_path,
            .entry_kind = entry_kind,
            .policy = policy,
            .placement = placement,
            .seed_mode = seed_mode,
            .source_rule = source_rule,
            .bytes_hint = stmt.columnInt64(7),
        });
    }
    return try out.toOwnedSlice(allocator);
}

/// Upserts Layer B2 seed manifest entries atomically (safe standalone or inside caller tx).
pub fn putSeedEntries(
    db: *Db,
    node_id: []const u8,
    entries: []const types.SeedEntryInput,
) Error!void {
    if (entries.len == 0) return;

    try db.savepoint("SAVEPOINT metafs_put_seeds;");
    errdefer db.rollbackSavepoint(
        "ROLLBACK TO SAVEPOINT metafs_put_seeds;",
        "RELEASE SAVEPOINT metafs_put_seeds;",
    );

    var stmt = try db.prepare(
        \\INSERT INTO node_seed_entries (
        \\    node_id, rel_path, origin, entry_kind, size_bytes, mtime_ns, mode, sha256
        \\) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        \\ON CONFLICT(node_id, rel_path) DO UPDATE SET
        \\    origin = excluded.origin,
        \\    entry_kind = excluded.entry_kind,
        \\    size_bytes = excluded.size_bytes,
        \\    mtime_ns = excluded.mtime_ns,
        \\    mode = excluded.mode,
        \\    sha256 = excluded.sha256;
    );
    defer stmt.deinit();

    for (entries) |entry| {
        if (entry.size_bytes) |sz| {
            if (sz < 0) return error.InvalidInput;
        }
        try stmt.reset();
        try stmt.clearBindings();
        try stmt.bindText(1, node_id);
        try stmt.bindText(2, entry.rel_path);
        try stmt.bindText(3, entry.origin.dbName());
        try stmt.bindText(4, entry.entry_kind.asString());
        try stmt.bindOptInt64(5, entry.size_bytes);
        try stmt.bindInt64(6, entry.mtime_ns);
        try stmt.bindInt64(7, entry.mode);
        try stmt.bindOptText(8, entry.sha256);
        try stmt.execDone();
    }

    try db.releaseSavepoint("RELEASE SAVEPOINT metafs_put_seeds;");
}

pub fn listSeedEntries(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
) Error![]types.SeedEntryRecord {
    var stmt = try db.prepare(
        \\SELECT node_id, rel_path, origin, entry_kind, size_bytes, mtime_ns, mode, sha256
        \\FROM node_seed_entries
        \\WHERE node_id = ?
        \\ORDER BY rel_path ASC;
    );
    defer stmt.deinit();
    try stmt.bindText(1, node_id);

    var out: std.ArrayList(types.SeedEntryRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        const nid = try stmt.columnTextDupe(allocator, 0);
        errdefer allocator.free(nid);
        const rel_path = try stmt.columnTextDupe(allocator, 1);
        errdefer allocator.free(rel_path);
        const origin = try types.SeedOrigin.fromDbName(stmt.columnText(2));
        const entry_kind = try types.parseSeedEntryKind(stmt.columnText(3));
        const size_bytes = stmt.columnOptInt64(4);
        const mtime_ns = stmt.columnInt64(5);
        const mode = stmt.columnInt64(6);
        const sha256 = try stmt.columnOptTextDupe(allocator, 7);
        errdefer if (sha256) |s| allocator.free(s);

        try out.append(allocator, .{
            .node_id = nid,
            .rel_path = rel_path,
            .origin = origin,
            .entry_kind = entry_kind,
            .size_bytes = size_bytes,
            .mtime_ns = mtime_ns,
            .mode = mode,
            .sha256 = sha256,
        });
    }
    return try out.toOwnedSlice(allocator);
}

test "hydrateWorkspacePaths relocates in-store paths while keeping external --ws-root paths intact" {
    const gpa = std.testing.allocator;
    var ws_in: types.WorkspaceRecord = .{
        .node_id = try gpa.dupe(u8, "ws_inner01"),
        .repo_id = try gpa.dupe(u8, "repo_1"),
        .name = try gpa.dupe(u8, "w1"),
        .state = .ready,
        .backend_used = .apfs_clonefile,
        .work_path = try gpa.dupe(u8, "/old/repo/.metafs/nodes/ws_inner01/work"),
        .ephemeral_root_path = try gpa.dupe(u8, "/old/repo/.metafs/ephemeral/ws_inner01"),
        .index_path = try gpa.dupe(u8, "/old/repo/.metafs/nodes/ws_inner01/index"),
        .base_commit_sha = try gpa.dupe(u8, ""),
        .cursor_commit_sha = try gpa.dupe(u8, ""),
        .public_base_sha = null,
        .next_seq = 1,
        .origin_commit_sha = null,
        .origin_kind = .host,
        .origin_source_node_id = null,
        .origin_source_name = null,
        .born_dirty = false,
        .host_dirty_state = .clean,
        .last_export_ref = null,
        .last_export_sha = null,
        .last_export_tree_sha = null,
        .build_generation = 0,
        .slot = 0,
        .host_alloc_token = null,
        .slot_values_json = try gpa.dupe(u8, "{}"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .metadata_json = try gpa.dupe(u8, "{}"),
    };
    defer ws_in.deinit(gpa);
    try hydrateWorkspacePaths(gpa, "/new/repo/.metafs", &ws_in);
    try std.testing.expectEqualStrings("/new/repo/.metafs/nodes/ws_inner01/work", ws_in.work_path);
    try std.testing.expectEqualStrings("/new/repo/.metafs/nodes/ws_inner01/index", ws_in.index_path);
    try std.testing.expectEqualStrings("/new/repo/.metafs/ephemeral/ws_inner01", ws_in.ephemeral_root_path.?);

    const ext_nested = "/outer/.metafs/nodes/ws_outer99/work/.zig-cache/tmp/ext_ws/ws_inner01/work";
    gpa.free(ws_in.work_path);
    ws_in.work_path = try gpa.dupe(u8, ext_nested);
    try hydrateWorkspacePaths(gpa, "/new/repo/.metafs", &ws_in);
    try std.testing.expectEqualStrings(ext_nested, ws_in.work_path);
}
