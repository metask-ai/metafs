//! Owned persistence record structs, input DTOs, migration plan structs,
//! and DB enum codecs for `store` (schema v4 / MetaFS v1.0.0).

const std = @import("std");
const core = @import("core");
const sqlite = @import("sqlite.zig");

pub const Error = sqlite.Error;

pub const FsType = enum {
    apfs,
    btrfs,
    xfs_reflink,
    bcachefs,
    ext4_fallback,
    loopback_btrfs,
    loopback_xfs,

    pub fn dbName(self: FsType) []const u8 {
        return @tagName(self);
    }

    pub fn fromDbName(raw: []const u8) Error!FsType {
        return std.meta.stringToEnum(FsType, raw) orelse error.InvalidEnum;
    }
};

pub const SnapshotKind = enum {
    base,
    snap,

    pub fn dbName(self: SnapshotKind) []const u8 {
        return @tagName(self);
    }

    pub fn fromDbName(raw: []const u8) Error!SnapshotKind {
        return std.meta.stringToEnum(SnapshotKind, raw) orelse error.InvalidEnum;
    }
};

pub const PolicyEntryKind = enum {
    dir,
    file,
    symlink,
    pattern,

    pub fn dbName(self: PolicyEntryKind) []const u8 {
        return @tagName(self);
    }

    pub fn fromDbName(raw: []const u8) Error!PolicyEntryKind {
        return std.meta.stringToEnum(PolicyEntryKind, raw) orelse error.InvalidEnum;
    }
};

pub const SeedOrigin = enum {
    host_ignored,
    parent_inherited,

    pub fn dbName(self: SeedOrigin) []const u8 {
        return @tagName(self);
    }

    pub fn fromDbName(raw: []const u8) Error!SeedOrigin {
        return std.meta.stringToEnum(SeedOrigin, raw) orelse error.InvalidEnum;
    }
};

pub const OpType = enum {
    init,
    create,
    snap,
    restore,
    @"export",
    rm,
    gc,
    warm,
    doctor,
    pool,

    pub fn dbName(self: OpType) []const u8 {
        return @tagName(self);
    }

    pub fn fromDbName(raw: []const u8) Error!OpType {
        return std.meta.stringToEnum(OpType, raw) orelse error.InvalidEnum;
    }
};

pub const OpStep = enum {
    register_repo,
    clone_tree,
    base_frozen,
    write_snap,
    ref_written,
    checkout,
    pin_cursor,
    cursor_pinned_direct,
    cursor_next_pinned,
    cursor_committed,
    export_snapshot,
    export_branch,
    deleting,
    hygiene,
    build_warm,
    reconcile,
    revoke_lease,
    pool_op,

    pub fn dbName(self: OpStep) []const u8 {
        return @tagName(self);
    }

    pub fn fromDbName(raw: []const u8) Error!OpStep {
        return std.meta.stringToEnum(OpStep, raw) orelse error.InvalidEnum;
    }

    pub fn isValidStartFor(self: OpStep, op_type: OpType) bool {
        return switch (op_type) {
            .init => self == .register_repo,
            .create => self == .clone_tree,
            .snap => self == .write_snap,
            .restore => self == .checkout or self == .pin_cursor,
            .@"export" => self == .export_snapshot or self == .export_branch,
            .rm => self == .deleting,
            .gc => self == .hygiene,
            .warm => self == .build_warm,
            .doctor => self == .reconcile or self == .revoke_lease,
            .pool => self == .pool_op,
        };
    }

    pub fn canTransitionTo(self: OpStep, op_type: OpType, next: OpStep) bool {
        return switch (op_type) {
            .create => self == .clone_tree and next == .base_frozen,
            .snap => self == .write_snap and next == .ref_written,
            .restore => switch (self) {
                .checkout => next == .cursor_committed,
                .pin_cursor => next == .cursor_pinned_direct or next == .cursor_next_pinned,
                .cursor_pinned_direct, .cursor_next_pinned => next == .cursor_committed,
                else => false,
            },
            else => false,
        };
    }
};

pub const OpStatus = enum {
    pending,
    committed,
    aborted,
    needs_doctor,

    pub fn dbName(self: OpStatus) []const u8 {
        return @tagName(self);
    }

    pub fn fromDbName(raw: []const u8) Error!OpStatus {
        return std.meta.stringToEnum(OpStatus, raw) orelse error.InvalidEnum;
    }

    pub fn canTransitionTo(self: OpStatus, next: OpStatus) bool {
        return switch (self) {
            .pending => next == .committed or next == .aborted or next == .needs_doctor,
            .needs_doctor => next == .committed or next == .aborted or next == .needs_doctor,
            .committed, .aborted => false,
        };
    }
};

pub fn parseNodeState(raw: []const u8) Error!core.NodeState {
    return std.meta.stringToEnum(core.NodeState, raw) orelse error.InvalidEnum;
}

pub fn parseOriginKind(raw: []const u8) Error!core.OriginKind {
    return std.meta.stringToEnum(core.OriginKind, raw) orelse error.InvalidEnum;
}

pub fn parseCowCapability(raw: []const u8) Error!core.CowCapability {
    inline for (std.meta.fields(core.CowCapability)) |f| {
        const val: core.CowCapability = @enumFromInt(f.value);
        if (std.mem.eql(u8, raw, val.dbName())) return val;
    }
    return error.InvalidEnum;
}

pub fn parseBackendUsed(raw: []const u8) Error!core.BackendUsed {
    inline for (std.meta.fields(core.BackendUsed)) |f| {
        const val: core.BackendUsed = @enumFromInt(f.value);
        if (val != .host_direct and std.mem.eql(u8, raw, val.dbName())) return val;
    }
    return error.InvalidEnum;
}

pub fn parseHostDirtyState(raw: []const u8) Error!core.HostDirtyState {
    return std.meta.stringToEnum(core.HostDirtyState, raw) orelse error.InvalidEnum;
}

pub fn parsePlacement(raw: []const u8) Error!core.Placement {
    return std.meta.stringToEnum(core.Placement, raw) orelse error.InvalidEnum;
}

pub fn parseSeedMode(raw: []const u8) Error!core.SeedMode {
    return std.meta.stringToEnum(core.SeedMode, raw) orelse error.InvalidEnum;
}

pub fn parseSeedEntryKind(raw: []const u8) Error!core.SeedEntryKind {
    return std.meta.stringToEnum(core.SeedEntryKind, raw) orelse error.InvalidEnum;
}

pub fn parsePolicyKind(raw: []const u8) Error!core.PolicyKind {
    return std.meta.stringToEnum(core.PolicyKind, raw) orelse error.InvalidEnum;
}

pub fn freeRecords(comptime T: type, allocator: std.mem.Allocator, items: []T) void {
    for (items) |*item| item.deinit(allocator);
    allocator.free(items);
}

fn freeOpt(allocator: std.mem.Allocator, opt: ?[]u8) void {
    if (opt) |s| allocator.free(s);
}

pub const RepoInsert = struct {
    repo_id: []const u8,
    host_root_path: []const u8,
    git_dir_path: []const u8,
    ws_root_path: []const u8,
    fs_type: FsType,
    cow_capability: core.CowCapability,
    default_adapters_json: []const u8 = "[]",
    default_excludes_json: []const u8 = "[]",
    created_at_ms: i64,
    updated_at_ms: i64,
};

pub const RepoRecord = struct {
    repo_id: []u8,
    host_root_path: []u8,
    git_dir_path: []u8,
    ws_root_path: []u8,
    fs_type: FsType,
    cow_capability: core.CowCapability,
    default_adapters_json: []u8,
    default_excludes_json: []u8,
    created_at_ms: i64,
    updated_at_ms: i64,

    pub fn deinit(self: *RepoRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.repo_id);
        allocator.free(self.host_root_path);
        allocator.free(self.git_dir_path);
        allocator.free(self.ws_root_path);
        allocator.free(self.default_adapters_json);
        allocator.free(self.default_excludes_json);
    }
};

pub const WorkspaceInsert = struct {
    node_id: []const u8,
    repo_id: []const u8,
    name: []const u8,
    state: core.NodeState,
    backend_used: core.BackendUsed,
    work_path: []const u8,
    ephemeral_root_path: ?[]const u8 = null,
    index_path: []const u8,
    /// Placeholder `""` allowed during `creating` or un-frozen migrated `corrupted` rows.
    base_commit_sha: []const u8 = "",
    /// Placeholder `""` allowed during `creating` or un-frozen migrated `corrupted` rows.
    cursor_commit_sha: []const u8 = "",
    public_base_sha: ?[]const u8 = null,
    next_seq: i64 = 1,
    origin_commit_sha: ?[]const u8 = null,
    origin_kind: core.OriginKind,
    origin_source_node_id: ?[]const u8 = null,
    origin_source_name: ?[]const u8 = null,
    born_dirty: bool = false,
    host_dirty_state: core.HostDirtyState = .clean,
    last_export_ref: ?[]const u8 = null,
    last_export_sha: ?[]const u8 = null,
    last_export_tree_sha: ?[]const u8 = null,
    build_generation: i64 = 0,
    slot: ?i64 = null,
    host_alloc_token: ?[]const u8 = null,
    slot_values_json: []const u8 = "{}",
    created_at_ms: i64,
    updated_at_ms: i64,
    metadata_json: []const u8 = "{}",
};

pub const WorkspaceRecord = struct {
    node_id: []u8,
    repo_id: []u8,
    name: []u8,
    state: core.NodeState,
    backend_used: core.BackendUsed,
    work_path: []u8,
    ephemeral_root_path: ?[]u8,
    index_path: []u8,
    base_commit_sha: []u8,
    cursor_commit_sha: []u8,
    public_base_sha: ?[]u8,
    next_seq: i64,
    origin_commit_sha: ?[]u8,
    origin_kind: core.OriginKind,
    origin_source_node_id: ?[]u8,
    origin_source_name: ?[]u8,
    born_dirty: bool,
    host_dirty_state: core.HostDirtyState,
    last_export_ref: ?[]u8,
    last_export_sha: ?[]u8,
    last_export_tree_sha: ?[]u8,
    build_generation: i64,
    slot: ?i64,
    host_alloc_token: ?[]u8 = null,
    slot_values_json: []u8 = &.{},
    created_at_ms: i64,
    updated_at_ms: i64,
    metadata_json: []u8,

    pub fn deinit(self: *WorkspaceRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.node_id);
        allocator.free(self.repo_id);
        allocator.free(self.name);
        allocator.free(self.work_path);
        freeOpt(allocator, self.ephemeral_root_path);
        allocator.free(self.index_path);
        allocator.free(self.base_commit_sha);
        allocator.free(self.cursor_commit_sha);
        freeOpt(allocator, self.public_base_sha);
        freeOpt(allocator, self.origin_commit_sha);
        freeOpt(allocator, self.origin_source_node_id);
        freeOpt(allocator, self.origin_source_name);
        freeOpt(allocator, self.last_export_ref);
        freeOpt(allocator, self.last_export_sha);
        freeOpt(allocator, self.last_export_tree_sha);
        freeOpt(allocator, self.host_alloc_token);
        if (self.slot_values_json.len > 0) allocator.free(self.slot_values_json);
        allocator.free(self.metadata_json);
    }
};

pub const DeletedWorkspaceInsert = struct {
    node_id: []const u8,
    repo_id: []const u8,
    name: []const u8,
    origin_commit_sha: ?[]const u8 = null,
    origin_kind: core.OriginKind,
    origin_source_node_id: ?[]const u8 = null,
    origin_source_name: ?[]const u8 = null,
    base_commit_sha: []const u8 = "",
    last_cursor_commit_sha: ?[]const u8 = null,
    last_export_ref: ?[]const u8 = null,
    last_export_sha: ?[]const u8 = null,
    born_dirty: bool = false,
    discarded_unexported: bool = false,
    slot_released: ?i64 = null,
    created_at_ms: i64,
    deleted_at_ms: i64,
    deleted_by_op_id: ?[]const u8 = null,
};

pub const DeletedWorkspaceRecord = struct {
    node_id: []u8,
    repo_id: []u8,
    name: []u8,
    origin_commit_sha: ?[]u8,
    origin_kind: core.OriginKind,
    origin_source_node_id: ?[]u8,
    origin_source_name: ?[]u8,
    base_commit_sha: []u8,
    last_cursor_commit_sha: ?[]u8,
    last_export_ref: ?[]u8,
    last_export_sha: ?[]u8,
    born_dirty: bool,
    discarded_unexported: bool,
    slot_released: ?i64,
    created_at_ms: i64,
    deleted_at_ms: i64,
    deleted_by_op_id: ?[]u8,

    pub fn deinit(self: *DeletedWorkspaceRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.node_id);
        allocator.free(self.repo_id);
        allocator.free(self.name);
        freeOpt(allocator, self.origin_commit_sha);
        freeOpt(allocator, self.origin_source_node_id);
        freeOpt(allocator, self.origin_source_name);
        allocator.free(self.base_commit_sha);
        freeOpt(allocator, self.last_cursor_commit_sha);
        freeOpt(allocator, self.last_export_ref);
        freeOpt(allocator, self.last_export_sha);
        freeOpt(allocator, self.deleted_by_op_id);
    }
};

pub const SnapshotCacheInsert = struct {
    node_id: []const u8,
    seq: i64,
    git_commit_sha: []const u8,
    kind: SnapshotKind,
    parent_commit_sha: ?[]const u8 = null,
    message: []const u8 = "",
    files_changed: i64 = 0,
    born_dirty: bool = false,
    created_at_ms: i64,
};

pub const SnapshotCacheRecord = struct {
    node_id: []u8,
    seq: i64,
    git_commit_sha: []u8,
    kind: SnapshotKind,
    parent_commit_sha: ?[]u8,
    message: []u8,
    files_changed: i64,
    born_dirty: bool,
    created_at_ms: i64,

    pub fn deinit(self: *SnapshotCacheRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.node_id);
        allocator.free(self.git_commit_sha);
        freeOpt(allocator, self.parent_commit_sha);
        allocator.free(self.message);
    }
};

pub const PolicyEntryInput = struct {
    rel_path: []const u8,
    entry_kind: PolicyEntryKind,
    policy: core.PolicyKind,
    placement: core.Placement = .in_work_tree,
    seed_mode: core.SeedMode = .empty,
    source_rule: []const u8,
    bytes_hint: i64 = 0,
};

pub const PolicyEntryRecord = struct {
    node_id: []u8,
    rel_path: []u8,
    entry_kind: PolicyEntryKind,
    policy: core.PolicyKind,
    placement: core.Placement,
    seed_mode: core.SeedMode,
    source_rule: []u8,
    bytes_hint: i64,

    pub fn deinit(self: *PolicyEntryRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.node_id);
        allocator.free(self.rel_path);
        allocator.free(self.source_rule);
    }
};

pub const SeedEntryInput = struct {
    rel_path: []const u8,
    origin: SeedOrigin,
    entry_kind: core.SeedEntryKind,
    size_bytes: ?i64 = null,
    mtime_ns: i64,
    mode: i64,
    sha256: ?[]const u8 = null,
};

pub const SeedEntryRecord = struct {
    node_id: []u8,
    rel_path: []u8,
    origin: SeedOrigin,
    entry_kind: core.SeedEntryKind,
    size_bytes: ?i64,
    mtime_ns: i64,
    mode: i64,
    sha256: ?[]u8,

    pub fn deinit(self: *SeedEntryRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.node_id);
        allocator.free(self.rel_path);
        freeOpt(allocator, self.sha256);
    }
};

pub const OpJournalRecord = struct {
    op_id: []u8,
    repo_id: []u8,
    node_id: ?[]u8,
    op_type: OpType,
    step: []u8,
    status: OpStatus,
    payload_json: []u8,
    pid: i64,
    pid_start_time_ms: i64 = 0,
    started_at_ms: i64,
    updated_at_ms: i64,
    error_message: ?[]u8,

    pub fn deinit(self: *OpJournalRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.op_id);
        allocator.free(self.repo_id);
        freeOpt(allocator, self.node_id);
        allocator.free(self.step);
        allocator.free(self.payload_json);
        freeOpt(allocator, self.error_message);
    }
};
