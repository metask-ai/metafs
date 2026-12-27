//! Owned persistence record structs, input DTOs, and DB enum codecs for `store`.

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

pub const NodeKind = enum {
    host_root,
    workspace,

    pub fn dbName(self: NodeKind) []const u8 {
        return @tagName(self);
    }

    pub fn fromDbName(raw: []const u8) Error!NodeKind {
        return std.meta.stringToEnum(NodeKind, raw) orelse error.InvalidEnum;
    }
};

pub const CheckpointKind = enum {
    base,
    checkpoint,
    @"export",

    pub fn dbName(self: CheckpointKind) []const u8 {
        return @tagName(self);
    }

    pub fn fromDbName(raw: []const u8) Error!CheckpointKind {
        return std.meta.stringToEnum(CheckpointKind, raw) orelse error.InvalidEnum;
    }
};

pub const NodeGitRefKind = enum {
    base,
    head,
    pin,
    legacy_ckpt,

    pub fn dbName(self: NodeGitRefKind) []const u8 {
        return @tagName(self);
    }

    pub fn fromDbName(raw: []const u8) Error!NodeGitRefKind {
        return std.meta.stringToEnum(NodeGitRefKind, raw) orelse error.InvalidEnum;
    }
};

pub const GcRefActionKind = enum {
    delete_ref,
    rewind_ref,
    delete_orphan_ckpt,

    pub fn dbName(self: GcRefActionKind) []const u8 {
        return @tagName(self);
    }

    pub fn fromDbName(raw: []const u8) Error!GcRefActionKind {
        return std.meta.stringToEnum(GcRefActionKind, raw) orelse error.InvalidEnum;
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

pub const ResolvedSeedOrigin = enum {
    parent_inherited,
    ancestor_fallback,
    host_fallback,
};

pub const OpType = enum {
    init,
    create,
    fork,
    checkpoint,
    rollback,
    commit,
    rm,
    gc,

    pub fn dbName(self: OpType) []const u8 {
        return @tagName(self);
    }

    pub fn fromDbName(raw: []const u8) Error!OpType {
        return std.meta.stringToEnum(OpType, raw) orelse error.InvalidEnum;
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
};

pub fn parseNodeState(raw: []const u8) Error!core.NodeState {
    return std.meta.stringToEnum(core.NodeState, raw) orelse error.InvalidEnum;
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
        if (std.mem.eql(u8, raw, val.dbName())) return val;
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

pub const CloneNodeInsert = struct {
    node_id: []const u8,
    repo_id: []const u8,
    name: []const u8,
    node_kind: NodeKind,
    parent_node_id: ?[]const u8 = null,
    origin_checkpoint_id: ?[]const u8 = null,
    depth: i64,
    state: core.NodeState,
    backend_used: core.BackendUsed,
    work_path: []const u8,
    ephemeral_root_path: ?[]const u8 = null,
    index_path: ?[]const u8 = null,
    base_commit_sha: ?[]const u8 = null,
    host_head_sha: ?[]const u8 = null,
    public_base_sha: ?[]const u8 = null,
    host_dirty_state: core.HostDirtyState = .clean,
    active_checkpoint_id: ?[]const u8 = null,
    last_export_ref: ?[]const u8 = null,
    last_export_sha: ?[]const u8 = null,
    last_export_tree_sha: ?[]const u8 = null,
    build_generation: i64 = 0,
    created_at_ms: i64,
    updated_at_ms: i64,
    pruned_at_ms: ?i64 = null,
    metadata_json: []const u8 = "{}",
    slot: ?i64 = null,
};

pub const CloneNodeRecord = struct {
    node_id: []u8,
    repo_id: []u8,
    name: []u8,
    node_kind: NodeKind,
    parent_node_id: ?[]u8,
    origin_checkpoint_id: ?[]u8,
    depth: i64,
    state: core.NodeState,
    backend_used: core.BackendUsed,
    work_path: []u8,
    ephemeral_root_path: ?[]u8,
    index_path: ?[]u8,
    base_commit_sha: ?[]u8,
    host_head_sha: ?[]u8,
    public_base_sha: ?[]u8,
    host_dirty_state: core.HostDirtyState,
    active_checkpoint_id: ?[]u8,
    last_export_ref: ?[]u8,
    last_export_sha: ?[]u8,
    last_export_tree_sha: ?[]u8,
    build_generation: i64,
    created_at_ms: i64,
    updated_at_ms: i64,
    pruned_at_ms: ?i64,
    metadata_json: []u8,
    slot: ?i64,

    pub fn deinit(self: *CloneNodeRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.node_id);
        allocator.free(self.repo_id);
        allocator.free(self.name);
        freeOpt(allocator, self.parent_node_id);
        freeOpt(allocator, self.origin_checkpoint_id);
        allocator.free(self.work_path);
        freeOpt(allocator, self.ephemeral_root_path);
        freeOpt(allocator, self.index_path);
        freeOpt(allocator, self.base_commit_sha);
        freeOpt(allocator, self.host_head_sha);
        freeOpt(allocator, self.public_base_sha);
        freeOpt(allocator, self.active_checkpoint_id);
        freeOpt(allocator, self.last_export_ref);
        freeOpt(allocator, self.last_export_sha);
        freeOpt(allocator, self.last_export_tree_sha);
        allocator.free(self.metadata_json);
    }
};

pub const TreeNodeRecord = struct {
    node_id: []u8,
    name: []u8,
    node_kind: NodeKind,
    parent_node_id: ?[]u8,
    origin_checkpoint_id: ?[]u8,
    depth: i64,
    state: core.NodeState,
    backend_used: core.BackendUsed,
    base_commit_sha: ?[]u8,
    public_base_sha: ?[]u8,
    last_export_ref: ?[]u8,
    last_export_tree_sha: ?[]u8,
    build_generation: i64,
    is_tombstone_placeholder: bool,

    pub fn deinit(self: *TreeNodeRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.node_id);
        allocator.free(self.name);
        freeOpt(allocator, self.parent_node_id);
        freeOpt(allocator, self.origin_checkpoint_id);
        freeOpt(allocator, self.base_commit_sha);
        freeOpt(allocator, self.public_base_sha);
        freeOpt(allocator, self.last_export_ref);
        freeOpt(allocator, self.last_export_tree_sha);
    }
};

pub const CheckpointInsert = struct {
    checkpoint_id: []const u8,
    node_id: []const u8,
    seq: i64,
    kind: CheckpointKind,
    git_commit_sha: []const u8,
    git_ref: []const u8,
    parent_checkpoint_id: ?[]const u8 = null,
    message: []const u8 = "",
    files_changed: i64 = 0,
    pinned_for_fork: i64 = 0,
    created_at_ms: i64,
};

pub const CheckpointRecord = struct {
    checkpoint_id: []u8,
    node_id: []u8,
    seq: i64,
    kind: CheckpointKind,
    git_commit_sha: []u8,
    git_ref: []u8,
    parent_checkpoint_id: ?[]u8,
    message: []u8,
    files_changed: i64,
    pinned_for_fork: i64,
    created_at_ms: i64,

    pub fn deinit(self: *CheckpointRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.checkpoint_id);
        allocator.free(self.node_id);
        allocator.free(self.git_commit_sha);
        allocator.free(self.git_ref);
        freeOpt(allocator, self.parent_checkpoint_id);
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

pub const SeedSourceResolution = struct {
    source_node_id: []u8,
    work_path: []u8,
    seed_origin: ResolvedSeedOrigin,

    pub fn deinit(self: *SeedSourceResolution, allocator: std.mem.Allocator) void {
        allocator.free(self.source_node_id);
        allocator.free(self.work_path);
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

pub const GcCheckpointCandidate = struct {
    checkpoint_id: []u8,
    node_id: []u8,
    git_ref: []u8,
    git_commit_sha: []u8,

    pub fn deinit(self: *GcCheckpointCandidate, allocator: std.mem.Allocator) void {
        allocator.free(self.checkpoint_id);
        allocator.free(self.node_id);
        allocator.free(self.git_ref);
        allocator.free(self.git_commit_sha);
    }
};

pub const PurgeableTombstone = struct {
    node_id: []u8,
    repo_id: []u8,
    name: []u8,

    pub fn deinit(self: *PurgeableTombstone, allocator: std.mem.Allocator) void {
        allocator.free(self.node_id);
        allocator.free(self.repo_id);
        allocator.free(self.name);
    }
};

pub const NodeGitRefInsert = struct {
    ref_name: []const u8,
    node_id: []const u8,
    ref_kind: NodeGitRefKind,
    tip_checkpoint_id: ?[]const u8 = null,
    tip_commit_sha: []const u8,
    created_at_ms: i64,
    updated_at_ms: i64,
};

pub const NodeGitRefRecord = struct {
    ref_name: []u8,
    node_id: []u8,
    ref_kind: NodeGitRefKind,
    tip_checkpoint_id: ?[]u8,
    tip_commit_sha: []u8,
    created_at_ms: i64,
    updated_at_ms: i64,

    pub fn deinit(self: *NodeGitRefRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.ref_name);
        allocator.free(self.node_id);
        freeOpt(allocator, self.tip_checkpoint_id);
        allocator.free(self.tip_commit_sha);
    }
};

pub const GcRefAction = struct {
    node_id: []u8,
    action: GcRefActionKind,
    git_ref: ?[]u8,
    old_sha: ?[]u8,
    new_sha: ?[]u8,
    new_tip_checkpoint_id: ?[]u8,
    checkpoint_ids: [][]u8,

    pub fn deinit(self: *GcRefAction, allocator: std.mem.Allocator) void {
        allocator.free(self.node_id);
        freeOpt(allocator, self.git_ref);
        freeOpt(allocator, self.old_sha);
        freeOpt(allocator, self.new_sha);
        freeOpt(allocator, self.new_tip_checkpoint_id);
        for (self.checkpoint_ids) |cid| allocator.free(cid);
        allocator.free(self.checkpoint_ids);
    }
};
