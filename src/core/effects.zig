//! MetaFS v2 structured side-effect types (`JSON_SCHEMA_V2` `effects` payload).
//! Pure domain module: depends ONLY on Zig `std` (zero libc, zero filesystem/Git/SQLite I/O).

const std = @import("std");

pub const FacetKind = enum {
    versioned,
    seed,
    local_ignored,
    ephemeral,
    runtime,
    binding_files,
    git_refs,

    pub fn asString(self: FacetKind) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(raw: []const u8) ?FacetKind {
        return std.meta.stringToEnum(FacetKind, raw);
    }
};

pub const SnapshotReason = enum {
    explicit,
    auto_snap_source,
    snap_first,
    try_pre_snap,
    dirty_host_base,

    pub fn asString(self: SnapshotReason) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(raw: []const u8) ?SnapshotReason {
        return std.meta.stringToEnum(SnapshotReason, raw);
    }
};

pub const WorkspaceAction = enum {
    created,
    snapped,
    restored,
    exported,
    deleted,
    state_changed,

    pub fn asString(self: WorkspaceAction) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(raw: []const u8) ?WorkspaceAction {
        return std.meta.stringToEnum(WorkspaceAction, raw);
    }
};

pub const SnapshotKind = enum {
    base,
    snap,

    pub fn asString(self: SnapshotKind) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(raw: []const u8) ?SnapshotKind {
        return std.meta.stringToEnum(SnapshotKind, raw);
    }
};

pub const SnapshotCreated = struct {
    sha: []const u8,
    node_id: []const u8,
    seq: u64,
    kind: SnapshotKind,
    reason: SnapshotReason,

    pub fn jsonStringify(self: SnapshotCreated, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("sha");
        try jws.write(self.sha);
        try jws.objectField("node_id");
        try jws.write(self.node_id);
        try jws.objectField("seq");
        try jws.write(self.seq);
        try jws.objectField("kind");
        try jws.write(self.kind.asString());
        try jws.objectField("reason");
        try jws.write(self.reason.asString());
        try jws.endObject();
    }
};

pub const RefWritten = struct {
    ref: []const u8,
    old_sha: ?[]const u8 = null,
    new_sha: []const u8,

    pub fn jsonStringify(self: RefWritten, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("ref");
        try jws.write(self.ref);
        try jws.objectField("old_sha");
        try jws.write(self.old_sha);
        try jws.objectField("new_sha");
        try jws.write(self.new_sha);
        try jws.endObject();
    }
};

pub const RefDeleted = struct {
    ref: []const u8,
    old_sha: []const u8,

    pub fn jsonStringify(self: RefDeleted, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("ref");
        try jws.write(self.ref);
        try jws.objectField("old_sha");
        try jws.write(self.old_sha);
        try jws.endObject();
    }
};

pub const WorkspaceMutated = struct {
    node_id: []const u8,
    name: []const u8,
    action: WorkspaceAction,

    pub fn jsonStringify(self: WorkspaceMutated, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("node_id");
        try jws.write(self.node_id);
        try jws.objectField("name");
        try jws.write(self.name);
        try jws.objectField("action");
        try jws.write(self.action.asString());
        try jws.endObject();
    }
};

pub const Degradation = struct {
    code: []const u8,
    message: []const u8,

    pub fn jsonStringify(self: Degradation, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("code");
        try jws.write(self.code);
        try jws.objectField("message");
        try jws.write(self.message);
        try jws.endObject();
    }
};

/// RFC_V2_DOMAIN_MODEL.md §5.3 structured side-effects envelope.
pub const Effects = struct {
    snapshots_created: []const SnapshotCreated = &.{},
    refs_written: []const RefWritten = &.{},
    refs_deleted: []const RefDeleted = &.{},
    workspaces_mutated: []const WorkspaceMutated = &.{},
    facets_touched: []const FacetKind = &.{},
    runtime_paths: []const []const u8 = &.{},
    degradations: []const Degradation = &.{},

    pub fn jsonStringify(self: Effects, jws: anytype) !void {
        try jws.beginObject();

        try jws.objectField("snapshots_created");
        try jws.beginArray();
        for (self.snapshots_created) |item| try jws.write(item);
        try jws.endArray();

        try jws.objectField("refs_written");
        try jws.beginArray();
        for (self.refs_written) |item| try jws.write(item);
        try jws.endArray();

        try jws.objectField("refs_deleted");
        try jws.beginArray();
        for (self.refs_deleted) |item| try jws.write(item);
        try jws.endArray();

        try jws.objectField("workspaces_mutated");
        try jws.beginArray();
        for (self.workspaces_mutated) |item| try jws.write(item);
        try jws.endArray();

        try jws.objectField("facets_touched");
        try jws.beginArray();
        for (self.facets_touched) |facet| try jws.write(facet.asString());
        try jws.endArray();

        try jws.objectField("runtime_paths");
        try jws.beginArray();
        for (self.runtime_paths) |path| try jws.write(path);
        try jws.endArray();

        try jws.objectField("degradations");
        try jws.beginArray();
        for (self.degradations) |deg| try jws.write(deg);
        try jws.endArray();

        try jws.endObject();
    }
};

/// Unmanaged accumulator for constructing `Effects` values.
/// Owns only its backing `ArrayList` buffers; caller owns all referenced string slices.
pub const EffectsBuilder = struct {
    snapshots_created: std.ArrayList(SnapshotCreated) = .empty,
    refs_written: std.ArrayList(RefWritten) = .empty,
    refs_deleted: std.ArrayList(RefDeleted) = .empty,
    workspaces_mutated: std.ArrayList(WorkspaceMutated) = .empty,
    facets_touched: std.ArrayList(FacetKind) = .empty,
    runtime_paths: std.ArrayList([]const u8) = .empty,
    degradations: std.ArrayList(Degradation) = .empty,

    pub const empty: EffectsBuilder = .{};

    pub fn deinit(self: *EffectsBuilder, allocator: std.mem.Allocator) void {
        self.snapshots_created.deinit(allocator);
        self.refs_written.deinit(allocator);
        self.refs_deleted.deinit(allocator);
        self.workspaces_mutated.deinit(allocator);
        self.facets_touched.deinit(allocator);
        self.runtime_paths.deinit(allocator);
        self.degradations.deinit(allocator);
        self.* = undefined;
    }

    pub fn addSnapshotCreated(self: *EffectsBuilder, allocator: std.mem.Allocator, item: SnapshotCreated) !void {
        try self.snapshots_created.append(allocator, item);
    }

    pub fn addRefWritten(self: *EffectsBuilder, allocator: std.mem.Allocator, item: RefWritten) !void {
        try self.refs_written.append(allocator, item);
    }

    pub fn addRefDeleted(self: *EffectsBuilder, allocator: std.mem.Allocator, item: RefDeleted) !void {
        try self.refs_deleted.append(allocator, item);
    }

    pub fn addWorkspaceMutated(self: *EffectsBuilder, allocator: std.mem.Allocator, item: WorkspaceMutated) !void {
        try self.workspaces_mutated.append(allocator, item);
    }

    pub fn addFacet(self: *EffectsBuilder, allocator: std.mem.Allocator, facet: FacetKind) !void {
        for (self.facets_touched.items) |existing| {
            if (existing == facet) return;
        }
        try self.facets_touched.append(allocator, facet);
    }

    pub fn addRuntimePath(self: *EffectsBuilder, allocator: std.mem.Allocator, path: []const u8) !void {
        for (self.runtime_paths.items) |existing| {
            if (std.mem.eql(u8, existing, path)) return;
        }
        try self.runtime_paths.append(allocator, path);
    }

    pub fn addDegradation(self: *EffectsBuilder, allocator: std.mem.Allocator, item: Degradation) !void {
        try self.degradations.append(allocator, item);
    }

    pub fn build(self: *const EffectsBuilder) Effects {
        return .{
            .snapshots_created = self.snapshots_created.items,
            .refs_written = self.refs_written.items,
            .refs_deleted = self.refs_deleted.items,
            .workspaces_mutated = self.workspaces_mutated.items,
            .facets_touched = self.facets_touched.items,
            .runtime_paths = self.runtime_paths.items,
            .degradations = self.degradations.items,
        };
    }
};

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "effects enums round-trip via asString and fromString" {
    inline for (std.meta.tags(FacetKind)) |tag| {
        try std.testing.expectEqual(tag, FacetKind.fromString(tag.asString()).?);
    }
    try std.testing.expect(FacetKind.fromString("unknown") == null);

    inline for (std.meta.tags(SnapshotReason)) |tag| {
        try std.testing.expectEqual(tag, SnapshotReason.fromString(tag.asString()).?);
    }
    try std.testing.expect(SnapshotReason.fromString("implicit") == null);

    inline for (std.meta.tags(WorkspaceAction)) |tag| {
        try std.testing.expectEqual(tag, WorkspaceAction.fromString(tag.asString()).?);
    }
    try std.testing.expect(WorkspaceAction.fromString("pruned") == null);

    inline for (std.meta.tags(SnapshotKind)) |tag| {
        try std.testing.expectEqual(tag, SnapshotKind.fromString(tag.asString()).?);
    }
    try std.testing.expect(SnapshotKind.fromString("checkpoint") == null);
}

test "empty Effects serializes exact RFC §5.3 JSON shape" {
    const gpa = std.testing.allocator;
    const empty_effects: Effects = .{};
    const json = try std.json.Stringify.valueAlloc(gpa, empty_effects, .{});
    defer gpa.free(json);

    try std.testing.expectEqualStrings(
        "{\"snapshots_created\":[],\"refs_written\":[],\"refs_deleted\":[],\"workspaces_mutated\":[],\"facets_touched\":[],\"runtime_paths\":[],\"degradations\":[]}",
        json,
    );
}

test "EffectsBuilder deduplicates facets/paths and serializes full Effects with old_sha null" {
    const gpa = std.testing.allocator;
    var builder: EffectsBuilder = .empty;
    defer builder.deinit(gpa);

    try builder.addSnapshotCreated(gpa, .{
        .sha = "1111111111111111111111111111111111111111",
        .node_id = "ws_fedcba9876543210",
        .seq = 3,
        .kind = .snap,
        .reason = .auto_snap_source,
    });
    try builder.addRefWritten(gpa, .{
        .ref = "refs/metafs/nodes/ws_fedcba9876543210/head",
        .old_sha = "0000000000000000000000000000000000000002",
        .new_sha = "1111111111111111111111111111111111111111",
    });
    try builder.addRefWritten(gpa, .{
        .ref = "refs/metafs/nodes/ws_0123456789abcdef/base",
        .old_sha = null,
        .new_sha = "1111111111111111111111111111111111111111",
    });
    try builder.addRefDeleted(gpa, .{
        .ref = "refs/metafs/nodes/ws_0123456789abcdef/cursor-next",
        .old_sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    });
    try builder.addWorkspaceMutated(gpa, .{
        .node_id = "ws_fedcba9876543210",
        .name = "parent",
        .action = .snapped,
    });
    try builder.addWorkspaceMutated(gpa, .{
        .node_id = "ws_0123456789abcdef",
        .name = "child",
        .action = .created,
    });
    try builder.addFacet(gpa, .versioned);
    try builder.addFacet(gpa, .versioned);
    try builder.addFacet(gpa, .git_refs);
    try builder.addRuntimePath(gpa, "/tmp/ws/work");
    try builder.addRuntimePath(gpa, "/tmp/ws/work");
    try builder.addRuntimePath(gpa, "/tmp/ws/ro-gitdir");
    try builder.addDegradation(gpa, .{
        .code = "BORN_DIRTY",
        .message = "source workspace mutated during clone window",
    });

    const json = try std.json.Stringify.valueAlloc(gpa, builder.build(), .{});
    defer gpa.free(json);

    const expected =
        \\{"snapshots_created":[{"sha":"1111111111111111111111111111111111111111","node_id":"ws_fedcba9876543210","seq":3,"kind":"snap","reason":"auto_snap_source"}],"refs_written":[{"ref":"refs/metafs/nodes/ws_fedcba9876543210/head","old_sha":"0000000000000000000000000000000000000002","new_sha":"1111111111111111111111111111111111111111"},{"ref":"refs/metafs/nodes/ws_0123456789abcdef/base","old_sha":null,"new_sha":"1111111111111111111111111111111111111111"}],"refs_deleted":[{"ref":"refs/metafs/nodes/ws_0123456789abcdef/cursor-next","old_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}],"workspaces_mutated":[{"node_id":"ws_fedcba9876543210","name":"parent","action":"snapped"},{"node_id":"ws_0123456789abcdef","name":"child","action":"created"}],"facets_touched":["versioned","git_refs"],"runtime_paths":["/tmp/ws/work","/tmp/ws/ro-gitdir"],"degradations":[{"code":"BORN_DIRTY","message":"source workspace mutated during clone window"}]}
    ;
    try std.testing.expectEqualStrings(expected, json);
}
