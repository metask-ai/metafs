//! Layer A (`clone_nodes`), two-step ancestor-preserving tree query, Layer B1
//! (`node_policy_map`), Layer B2 (`node_seed_entries`), and seed fallback resolver.

const std = @import("std");
const core = @import("core");
const sqlite = @import("sqlite.zig");
const types = @import("types.zig");

pub const Error = sqlite.Error;
pub const Db = sqlite.Db;

const max_tree_depth: usize = 1024;

const node_select_cols =
    "node_id, repo_id, name, node_kind, parent_node_id, origin_checkpoint_id, " ++
    "depth, state, backend_used, work_path, ephemeral_root_path, index_path, " ++
    "base_commit_sha, host_head_sha, public_base_sha, host_dirty_state, " ++
    "active_checkpoint_id, last_export_ref, last_export_sha, last_export_tree_sha, " ++
    "build_generation, created_at_ms, updated_at_ms, pruned_at_ms, metadata_json, slot";

fn validateNodeInsert(input: types.CloneNodeInsert) Error!void {
    if (input.node_id.len == 0 or input.repo_id.len == 0 or input.name.len == 0 or input.work_path.len == 0) {
        return error.InvalidInput;
    }
    if (input.depth < 0 or input.build_generation < 0) return error.InvalidInput;
    switch (input.node_kind) {
        .host_root => {
            if (input.parent_node_id != null or input.depth != 0 or input.origin_checkpoint_id != null or input.slot != null) {
                return error.InvalidInput;
            }
        },
        .workspace => {
            if (input.parent_node_id == null or input.depth < 1) {
                return error.InvalidInput;
            }
            if (input.slot) |s| {
                if (s < 0) return error.InvalidInput;
            }
        },
    }
    if (input.state == .pruned and input.pruned_at_ms == null) return error.InvalidInput;
    if (input.state != .pruned and input.pruned_at_ms != null) return error.InvalidInput;
}

fn readNodeRow(allocator: std.mem.Allocator, stmt: *const sqlite.Stmt) Error!types.CloneNodeRecord {
    const node_id = try stmt.columnTextDupe(allocator, 0);
    errdefer allocator.free(node_id);
    const repo_id = try stmt.columnTextDupe(allocator, 1);
    errdefer allocator.free(repo_id);
    const name = try stmt.columnTextDupe(allocator, 2);
    errdefer allocator.free(name);
    const node_kind = try types.NodeKind.fromDbName(stmt.columnText(3));
    const parent_node_id = try stmt.columnOptTextDupe(allocator, 4);
    errdefer if (parent_node_id) |s| allocator.free(s);
    const origin_checkpoint_id = try stmt.columnOptTextDupe(allocator, 5);
    errdefer if (origin_checkpoint_id) |s| allocator.free(s);
    const depth = stmt.columnInt64(6);
    const state = try types.parseNodeState(stmt.columnText(7));
    const backend_used = try types.parseBackendUsed(stmt.columnText(8));
    const work_path = try stmt.columnTextDupe(allocator, 9);
    errdefer allocator.free(work_path);
    const ephemeral_root_path = try stmt.columnOptTextDupe(allocator, 10);
    errdefer if (ephemeral_root_path) |s| allocator.free(s);
    const index_path = try stmt.columnOptTextDupe(allocator, 11);
    errdefer if (index_path) |s| allocator.free(s);
    const base_commit_sha = try stmt.columnOptTextDupe(allocator, 12);
    errdefer if (base_commit_sha) |s| allocator.free(s);
    const host_head_sha = try stmt.columnOptTextDupe(allocator, 13);
    errdefer if (host_head_sha) |s| allocator.free(s);
    const public_base_sha = try stmt.columnOptTextDupe(allocator, 14);
    errdefer if (public_base_sha) |s| allocator.free(s);
    const host_dirty_state = try types.parseHostDirtyState(stmt.columnText(15));
    const active_checkpoint_id = try stmt.columnOptTextDupe(allocator, 16);
    errdefer if (active_checkpoint_id) |s| allocator.free(s);
    const last_export_ref = try stmt.columnOptTextDupe(allocator, 17);
    errdefer if (last_export_ref) |s| allocator.free(s);
    const last_export_sha = try stmt.columnOptTextDupe(allocator, 18);
    errdefer if (last_export_sha) |s| allocator.free(s);
    const last_export_tree_sha = try stmt.columnOptTextDupe(allocator, 19);
    errdefer if (last_export_tree_sha) |s| allocator.free(s);
    const metadata_json = try stmt.columnTextDupe(allocator, 24);
    errdefer allocator.free(metadata_json);

    return .{
        .node_id = node_id,
        .repo_id = repo_id,
        .name = name,
        .node_kind = node_kind,
        .parent_node_id = parent_node_id,
        .origin_checkpoint_id = origin_checkpoint_id,
        .depth = depth,
        .state = state,
        .backend_used = backend_used,
        .work_path = work_path,
        .ephemeral_root_path = ephemeral_root_path,
        .index_path = index_path,
        .base_commit_sha = base_commit_sha,
        .host_head_sha = host_head_sha,
        .public_base_sha = public_base_sha,
        .host_dirty_state = host_dirty_state,
        .active_checkpoint_id = active_checkpoint_id,
        .last_export_ref = last_export_ref,
        .last_export_sha = last_export_sha,
        .last_export_tree_sha = last_export_tree_sha,
        .build_generation = stmt.columnInt64(20),
        .created_at_ms = stmt.columnInt64(21),
        .updated_at_ms = stmt.columnInt64(22),
        .pruned_at_ms = stmt.columnOptInt64(23),
        .metadata_json = metadata_json,
        .slot = stmt.columnOptInt64(25),
    };
}

pub fn insertNode(db: *Db, input: types.CloneNodeInsert) Error!void {
    try validateNodeInsert(input);
    var stmt = try db.prepare(
        \\INSERT INTO clone_nodes (
        \\    node_id, repo_id, name, node_kind, parent_node_id, origin_checkpoint_id,
        \\    depth, state, backend_used, work_path, ephemeral_root_path, index_path,
        \\    base_commit_sha, host_head_sha, public_base_sha, host_dirty_state,
        \\    active_checkpoint_id, last_export_ref, last_export_sha, last_export_tree_sha,
        \\    build_generation, created_at_ms, updated_at_ms, pruned_at_ms, metadata_json, slot
        \\) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
    );
    defer stmt.deinit();

    try stmt.bindText(1, input.node_id);
    try stmt.bindText(2, input.repo_id);
    try stmt.bindText(3, input.name);
    try stmt.bindText(4, input.node_kind.dbName());
    try stmt.bindOptText(5, input.parent_node_id);
    try stmt.bindOptText(6, input.origin_checkpoint_id);
    try stmt.bindInt64(7, input.depth);
    try stmt.bindText(8, input.state.asString());
    try stmt.bindText(9, input.backend_used.dbName());
    try stmt.bindText(10, input.work_path);
    try stmt.bindOptText(11, input.ephemeral_root_path);
    try stmt.bindOptText(12, input.index_path);
    try stmt.bindOptText(13, input.base_commit_sha);
    try stmt.bindOptText(14, input.host_head_sha);
    try stmt.bindOptText(15, input.public_base_sha);
    try stmt.bindText(16, input.host_dirty_state.asString());
    try stmt.bindOptText(17, input.active_checkpoint_id);
    try stmt.bindOptText(18, input.last_export_ref);
    try stmt.bindOptText(19, input.last_export_sha);
    try stmt.bindOptText(20, input.last_export_tree_sha);
    try stmt.bindInt64(21, input.build_generation);
    try stmt.bindInt64(22, input.created_at_ms);
    try stmt.bindInt64(23, input.updated_at_ms);
    try stmt.bindOptInt64(24, input.pruned_at_ms);
    try stmt.bindText(25, input.metadata_json);
    try stmt.bindOptInt64(26, input.slot);
    try stmt.execDone();
}

/// Returns the smallest free non-negative workspace slot (`0, 1, 2, ...`) for `repo_id`.
/// Call inside a `BEGIN IMMEDIATE` transaction before `insertNode`.
pub fn allocateSmallestFreeSlot(db: *Db, repo_id: []const u8) Error!i64 {
    if (repo_id.len == 0) return error.InvalidInput;
    var stmt = try db.prepare(
        "SELECT slot FROM clone_nodes " ++
            "WHERE repo_id = ? AND state != 'pruned' AND slot IS NOT NULL " ++
            "ORDER BY slot ASC;",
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

pub fn getNodeById(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
) Error!?types.CloneNodeRecord {
    var stmt = try db.prepare("SELECT " ++ node_select_cols ++ " FROM clone_nodes WHERE node_id = ?;");
    defer stmt.deinit();
    try stmt.bindText(1, node_id);
    if (!try stmt.step()) return null;
    return try readNodeRow(allocator, &stmt);
}

pub fn getNodeByName(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id: []const u8,
    name: []const u8,
    include_pruned: bool,
) Error!?types.CloneNodeRecord {
    const sql: [:0]const u8 = if (include_pruned)
        "SELECT " ++ node_select_cols ++
            " FROM clone_nodes WHERE repo_id = ? AND name = ? " ++
            "ORDER BY CASE WHEN state != 'pruned' THEN 0 ELSE 1 END, updated_at_ms DESC LIMIT 1;"
    else
        "SELECT " ++ node_select_cols ++
            " FROM clone_nodes WHERE repo_id = ? AND name = ? AND state != 'pruned' LIMIT 1;";

    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);
    try stmt.bindText(2, name);
    if (!try stmt.step()) return null;
    return try readNodeRow(allocator, &stmt);
}

pub fn listNodes(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id: []const u8,
    include_pruned: bool,
) Error![]types.CloneNodeRecord {
    const sql: [:0]const u8 = if (include_pruned)
        "SELECT " ++ node_select_cols ++ " FROM clone_nodes WHERE repo_id = ? ORDER BY depth ASC, name ASC;"
    else
        "SELECT " ++ node_select_cols ++ " FROM clone_nodes WHERE repo_id = ? AND state != 'pruned' ORDER BY depth ASC, name ASC;";

    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);

    var out: std.ArrayList(types.CloneNodeRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        var rec = try readNodeRow(allocator, &stmt);
        errdefer rec.deinit(allocator);
        try out.append(allocator, rec);
    }
    return try out.toOwnedSlice(allocator);
}

/// Returns nodes stuck in transient states (`'creating'` or `'pruning'`) for `doctor --repair`.
pub fn listStuckNodes(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id: []const u8,
) Error![]types.CloneNodeRecord {
    if (repo_id.len == 0) return error.InvalidInput;
    var stmt = try db.prepare(
        "SELECT " ++ node_select_cols ++
            " FROM clone_nodes WHERE repo_id = ? AND state IN ('creating', 'pruning') " ++
            "ORDER BY updated_at_ms ASC, node_id ASC;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);

    var out: std.ArrayList(types.CloneNodeRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        var rec = try readNodeRow(allocator, &stmt);
        errdefer rec.deinit(allocator);
        try out.append(allocator, rec);
    }
    return try out.toOwnedSlice(allocator);
}

/// Compare-and-swap state transition guarded by `core.NodeState.canTransitionTo`
/// and `WHERE node_id = ? AND state = ?` (`sqlite3_changes() == 1`).
/// For `rm --force` recovery on a stuck `creating` node, perform the 2-step sequence
/// `creating -> corrupted -> pruning` inside a single `BEGIN IMMEDIATE` transaction.
pub fn transitionNodeState(
    db: *Db,
    node_id: []const u8,
    from_state: core.NodeState,
    to_state: core.NodeState,
    pruned_at_ms_opt: ?i64,
    updated_at_ms: i64,
) Error!void {
    if (!from_state.canTransitionTo(to_state)) return error.InvalidStateTransition;
    if (to_state == .pruned and pruned_at_ms_opt == null) return error.InvalidInput;
    if (to_state != .pruned and pruned_at_ms_opt != null) return error.InvalidInput;

    var stmt = try db.prepare(
        \\UPDATE clone_nodes
        \\SET state = ?, pruned_at_ms = ?, updated_at_ms = ?
        \\WHERE node_id = ? AND state = ?;
    );
    defer stmt.deinit();

    try stmt.bindText(1, to_state.asString());
    try stmt.bindOptInt64(2, pruned_at_ms_opt);
    try stmt.bindInt64(3, updated_at_ms);
    try stmt.bindText(4, node_id);
    try stmt.bindText(5, from_state.asString());
    try stmt.execDone();

    if (db.changes() != 1) return error.StateConflict;
}

/// Atomically marks a `creating` node as `ready` and records its baseline metadata.
pub fn updateNodeReady(
    db: *Db,
    node_id: []const u8,
    base_commit_sha: ?[]const u8,
    host_head_sha: ?[]const u8,
    public_base_sha: ?[]const u8,
    host_dirty_state: core.HostDirtyState,
    active_checkpoint_id: ?[]const u8,
    updated_at_ms: i64,
) Error!void {
    var stmt = try db.prepare(
        \\UPDATE clone_nodes
        \\SET state = 'ready',
        \\    base_commit_sha = ?,
        \\    host_head_sha = ?,
        \\    public_base_sha = ?,
        \\    host_dirty_state = ?,
        \\    active_checkpoint_id = ?,
        \\    updated_at_ms = ?
        \\WHERE node_id = ? AND state = 'creating';
    );
    defer stmt.deinit();

    try stmt.bindOptText(1, base_commit_sha);
    try stmt.bindOptText(2, host_head_sha);
    try stmt.bindOptText(3, public_base_sha);
    try stmt.bindText(4, host_dirty_state.asString());
    try stmt.bindOptText(5, active_checkpoint_id);
    try stmt.bindInt64(6, updated_at_ms);
    try stmt.bindText(7, node_id);
    try stmt.execDone();

    if (db.changes() != 1) return error.StateConflict;
}

/// Updates `backend_used` when runtime cloning falls back (e.g., Linux overlay/ext4 copy fallback).
pub fn updateNodeBackendUsed(
    db: *Db,
    node_id: []const u8,
    backend_used: core.BackendUsed,
    updated_at_ms: i64,
) Error!void {
    var stmt = try db.prepare(
        \\UPDATE clone_nodes
        \\SET backend_used = ?, updated_at_ms = ?
        \\WHERE node_id = ? AND state != 'pruned';
    );
    defer stmt.deinit();

    try stmt.bindText(1, backend_used.dbName());
    try stmt.bindInt64(2, updated_at_ms);
    try stmt.bindText(3, node_id);
    try stmt.execDone();

    if (db.changes() != 1) return error.StateConflict;
}

pub fn updateNodeExport(
    db: *Db,
    node_id: []const u8,
    export_ref: []const u8,
    export_sha: []const u8,
    export_tree_sha: []const u8,
    updated_at_ms: i64,
) Error!void {
    var stmt = try db.prepare(
        \\UPDATE clone_nodes
        \\SET last_export_ref = ?,
        \\    last_export_sha = ?,
        \\    last_export_tree_sha = ?,
        \\    updated_at_ms = ?
        \\WHERE node_id = ? AND state != 'pruned';
    );
    defer stmt.deinit();

    try stmt.bindText(1, export_ref);
    try stmt.bindText(2, export_sha);
    try stmt.bindText(3, export_tree_sha);
    try stmt.bindInt64(4, updated_at_ms);
    try stmt.bindText(5, node_id);
    try stmt.execDone();

    if (db.changes() != 1) return error.StateConflict;
}

pub fn updateNodeActiveCheckpoint(
    db: *Db,
    node_id: []const u8,
    checkpoint_id: ?[]const u8,
    bump_build_generation: bool,
    updated_at_ms: i64,
) Error!void {
    const sql: [:0]const u8 = if (bump_build_generation)
        \\UPDATE clone_nodes
        \\SET active_checkpoint_id = ?,
        \\    build_generation = build_generation + 1,
        \\    updated_at_ms = ?
        \\WHERE node_id = ? AND state != 'pruned';
    else
        \\UPDATE clone_nodes
        \\SET active_checkpoint_id = ?,
        \\    updated_at_ms = ?
        \\WHERE node_id = ? AND state != 'pruned';
    ;

    var stmt = try db.prepare(sql);
    defer stmt.deinit();

    try stmt.bindOptText(1, checkpoint_id);
    try stmt.bindInt64(2, updated_at_ms);
    try stmt.bindText(3, node_id);
    try stmt.execDone();

    if (db.changes() != 1) return error.StateConflict;
}

/// Replaces `metadata_json` and `updated_at_ms` for `node_id`.
/// Returns `error.NotFound` if no matching row exists.
pub fn updateNodeMetadata(
    db: *Db,
    node_id: []const u8,
    metadata_json: []const u8,
    updated_at_ms: i64,
) Error!void {
    var stmt = try db.prepare(
        \\UPDATE clone_nodes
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

fn readTreeNodeRow(allocator: std.mem.Allocator, stmt: *const sqlite.Stmt) Error!types.TreeNodeRecord {
    const node_id = try stmt.columnTextDupe(allocator, 0);
    errdefer allocator.free(node_id);
    const name = try stmt.columnTextDupe(allocator, 1);
    errdefer allocator.free(name);
    const node_kind = try types.NodeKind.fromDbName(stmt.columnText(2));
    const parent_node_id = try stmt.columnOptTextDupe(allocator, 3);
    errdefer if (parent_node_id) |s| allocator.free(s);
    const origin_checkpoint_id = try stmt.columnOptTextDupe(allocator, 4);
    errdefer if (origin_checkpoint_id) |s| allocator.free(s);
    const depth = stmt.columnInt64(5);
    const state = try types.parseNodeState(stmt.columnText(6));
    const backend_used = try types.parseBackendUsed(stmt.columnText(7));
    const base_commit_sha = try stmt.columnOptTextDupe(allocator, 8);
    errdefer if (base_commit_sha) |s| allocator.free(s);
    const public_base_sha = try stmt.columnOptTextDupe(allocator, 9);
    errdefer if (public_base_sha) |s| allocator.free(s);
    const last_export_ref = try stmt.columnOptTextDupe(allocator, 10);
    errdefer if (last_export_ref) |s| allocator.free(s);
    const last_export_tree_sha = try stmt.columnOptTextDupe(allocator, 11);
    errdefer if (last_export_tree_sha) |s| allocator.free(s);

    return .{
        .node_id = node_id,
        .name = name,
        .node_kind = node_kind,
        .parent_node_id = parent_node_id,
        .origin_checkpoint_id = origin_checkpoint_id,
        .depth = depth,
        .state = state,
        .backend_used = backend_used,
        .base_commit_sha = base_commit_sha,
        .public_base_sha = public_base_sha,
        .last_export_ref = last_export_ref,
        .last_export_tree_sha = last_export_tree_sha,
        .build_generation = stmt.columnInt64(12),
        .is_tombstone_placeholder = stmt.columnInt64(13) != 0,
    };
}

/// Two-step ancestor-preserving tree query per DESIGN.md §3.4 / F4.
/// When `include_pruned == false`, retains pruned ancestors that still have
/// living descendants (`is_tombstone_placeholder = true`) and omits dead leaf tombstones.
pub fn listTreeNodes(
    allocator: std.mem.Allocator,
    db: *Db,
    repo_id: []const u8,
    include_pruned: bool,
) Error![]types.TreeNodeRecord {
    const sql: [:0]const u8 = if (include_pruned)
        \\SELECT node_id, name, node_kind, parent_node_id, origin_checkpoint_id,
        \\       depth, state, backend_used, base_commit_sha, public_base_sha,
        \\       last_export_ref, last_export_tree_sha, build_generation,
        \\       CASE WHEN state = 'pruned' THEN 1 ELSE 0 END AS is_placeholder
        \\FROM clone_nodes
        \\WHERE repo_id = ?
        \\ORDER BY depth, name;
    else
        \\WITH RECURSIVE live AS (
        \\    SELECT node_id
        \\    FROM clone_nodes
        \\    WHERE repo_id = ? AND state != 'pruned'
        \\),
        \\kept(node_id) AS (
        \\    SELECT node_id FROM live
        \\    UNION
        \\    SELECT c.parent_node_id
        \\    FROM clone_nodes c
        \\    JOIN kept k ON c.node_id = k.node_id
        \\    WHERE c.parent_node_id IS NOT NULL
        \\)
        \\SELECT c.node_id, c.name, c.node_kind, c.parent_node_id, c.origin_checkpoint_id,
        \\       c.depth, c.state, c.backend_used, c.base_commit_sha, c.public_base_sha,
        \\       c.last_export_ref, c.last_export_tree_sha, c.build_generation,
        \\       CASE WHEN c.state = 'pruned' THEN 1 ELSE 0 END AS is_placeholder
        \\FROM clone_nodes c
        \\JOIN kept k ON c.node_id = k.node_id
        \\ORDER BY c.depth, c.name;
    ;

    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindText(1, repo_id);

    var out: std.ArrayList(types.TreeNodeRecord) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    while (try stmt.step()) {
        var rec = try readTreeNodeRow(allocator, &stmt);
        errdefer rec.deinit(allocator);
        try out.append(allocator, rec);
    }
    return try out.toOwnedSlice(allocator);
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

/// Seed fallback resolver: walks `parent_node_id` up until finding a
/// living `ready` ancestor or `host_root`.
pub fn resolveSeedSourceNode(
    allocator: std.mem.Allocator,
    db: *Db,
    node_id: []const u8,
) Error!types.SeedSourceResolution {
    var stmt = try db.prepare(
        \\SELECT node_id, node_kind, state, parent_node_id, work_path
        \\FROM clone_nodes
        \\WHERE node_id = ?;
    );
    defer stmt.deinit();

    try stmt.bindText(1, node_id);
    if (!try stmt.step()) return error.NotFound;

    const start_kind = try types.NodeKind.fromDbName(stmt.columnText(1));
    if (start_kind == .host_root) {
        const src_id = try stmt.columnTextDupe(allocator, 0);
        errdefer allocator.free(src_id);
        const work_path = try stmt.columnTextDupe(allocator, 4);
        return .{
            .source_node_id = src_id,
            .work_path = work_path,
            .seed_origin = .host_fallback,
        };
    }

    var next_id: []u8 = try stmt.columnOptTextDupe(allocator, 3) orelse return error.NotFound;
    var hops: usize = 1;
    while (hops <= max_tree_depth) : (hops += 1) {
        const curr_id = next_id;
        defer allocator.free(curr_id);

        try stmt.reset();
        try stmt.clearBindings();
        try stmt.bindText(1, curr_id);
        if (!try stmt.step()) return error.NotFound;

        const kind = try types.NodeKind.fromDbName(stmt.columnText(1));
        const state = try types.parseNodeState(stmt.columnText(2));

        if (kind == .host_root) {
            const src_id = try stmt.columnTextDupe(allocator, 0);
            errdefer allocator.free(src_id);
            const work_path = try stmt.columnTextDupe(allocator, 4);
            return .{
                .source_node_id = src_id,
                .work_path = work_path,
                .seed_origin = .host_fallback,
            };
        }
        if (state == .ready) {
            const src_id = try stmt.columnTextDupe(allocator, 0);
            errdefer allocator.free(src_id);
            const work_path = try stmt.columnTextDupe(allocator, 4);
            return .{
                .source_node_id = src_id,
                .work_path = work_path,
                .seed_origin = if (hops == 1) .parent_inherited else .ancestor_fallback,
            };
        }

        next_id = try stmt.columnOptTextDupe(allocator, 3) orelse return error.NotFound;
    }

    allocator.free(next_id);
    return error.StateConflict;
}
