//! Shared CLI v2 policy composition, safe no-follow FS walk, directory cleanup, and artifact mtime helpers.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const adapter = @import("adapter");
const json_mod = @import("json.zig");
const exec_env = @import("exec_env.zig");

const Io = std.Io;
const Dir = Io.Dir;
const cmd_ctx = @import("cmd_ctx.zig");

const ExecEnv = cmd_ctx.ExecEnv;
const RepoCtx = cmd_ctx.RepoCtx;
const makeGitEnv = cmd_ctx.makeGitEnv;
const realPathOwned = cmd_ctx.realPathOwned;

pub fn hasActiveEphemeralRule(rules: []const core.PolicyRule, norm_target: []const u8) bool {
    for (rules) |r| {
        if (r.policy == .ephemeral and std.mem.eql(u8, normalizeRuleKey(r.rel_pattern), norm_target)) {
            return true;
        }
    }
    return false;
}

pub fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

pub const LoadedPolicy = struct {
    parsed_cfg: ?std.json.Parsed(core.MetafsConfig),
    enabled_adapters: [][]u8,
    repo_excludes: [][]u8,
    composed: adapter.OwnedCompiledPolicy,
    rules: []core.PolicyRule,
    policy_entries: []store.PolicyEntryInput,
    ephemeral_patterns: [][]const u8,
    seed_include: []const []const u8,
    warnings: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *LoadedPolicy, allocator: std.mem.Allocator) void {
        for (self.warnings.items) |w| allocator.free(w);
        self.warnings.deinit(allocator);
        allocator.free(self.ephemeral_patterns);
        allocator.free(self.policy_entries);
        allocator.free(self.rules);
        self.composed.deinit(allocator);
        adapter.deinitAdapterIds(allocator, self.repo_excludes);
        adapter.deinitAdapterIds(allocator, self.enabled_adapters);
        if (self.parsed_cfg) |*p| p.deinit();
    }

    pub fn cfgValue(self: *const LoadedPolicy) core.MetafsConfig {
        return if (self.parsed_cfg) |p| p.value else .{};
    }
};

fn normalizeRuleKey(raw: []const u8) []const u8 {
    var p = raw;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    while (p.len > 0 and p[0] == '/') p = p[1..];
    while (p.len > 0 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    return p;
}

fn upsertRuleCopy(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(core.PolicyRule),
    rule: core.PolicyRule,
) !void {
    const key = normalizeRuleKey(rule.rel_pattern);
    if (key.len == 0 or std.mem.eql(u8, key, ".")) return;
    if (std.mem.eql(u8, key, ".git") and list.items.len > 0) return;
    for (list.items) |*existing| {
        if (std.mem.eql(u8, normalizeRuleKey(existing.rel_pattern), key)) {
            existing.* = rule;
            return;
        }
    }
    try list.append(allocator, rule);
}

fn rebuildPolicyDerivedSlices(allocator: std.mem.Allocator, lp: *LoadedPolicy) !void {
    var entries: std.ArrayList(store.PolicyEntryInput) = .empty;
    errdefer entries.deinit(allocator);
    var eph_list: std.ArrayList([]const u8) = .empty;
    errdefer eph_list.deinit(allocator);

    for (lp.rules) |r| {
        const norm = normalizeRuleKey(r.rel_pattern);
        if (norm.len == 0) continue;
        const kind: store.PolicyEntryKind = if (std.mem.indexOfAny(u8, norm, "*?") != null)
            .pattern
        else if (std.mem.endsWith(u8, r.rel_pattern, "/"))
            .dir
        else
            .pattern;
        try entries.append(allocator, .{
            .rel_path = norm,
            .entry_kind = kind,
            .policy = r.policy,
            .placement = r.placement,
            .seed_mode = r.seed_mode,
            .source_rule = r.source_rule,
        });
        if (r.policy == .ephemeral) {
            try eph_list.append(allocator, r.rel_pattern);
        }
    }

    allocator.free(lp.policy_entries);
    allocator.free(lp.ephemeral_patterns);
    lp.policy_entries = try entries.toOwnedSlice(allocator);
    lp.ephemeral_patterns = try eph_list.toOwnedSlice(allocator);
}

pub fn loadComposedPolicy(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    default_adapters_json: []const u8,
    default_excludes_json: []const u8,
    explicit_config_opt: ?[]const u8,
    extra_excludes: []const []const u8,
) !LoadedPolicy {
    var parsed_cfg = try exec_env.loadMetafsConfig(allocator, io, host_root, explicit_config_opt);
    errdefer if (parsed_cfg) |*p| p.deinit();
    const cfg: core.MetafsConfig = if (parsed_cfg) |p| p.value else .{};

    const enabled_adapters = try exec_env.resolveAdaptersForRepo(allocator, io, host_root, default_adapters_json, &cfg);
    errdefer adapter.deinitAdapterIds(allocator, enabled_adapters);

    const repo_excludes = try exec_env.decodeStringListJson(allocator, default_excludes_json);
    errdefer adapter.deinitAdapterIds(allocator, repo_excludes);

    const empty_cfg: core.MetafsConfig = .{ .adapters = cfg.adapters };
    var composed = try adapter.composePolicyRules(allocator, enabled_adapters, &empty_cfg, &.{});
    errdefer composed.deinit(allocator);

    var rules: std.ArrayList(core.PolicyRule) = .empty;
    errdefer rules.deinit(allocator);
    for (composed.rules) |r| {
        try upsertRuleCopy(allocator, &rules, r);
    }
    for (repo_excludes) |pat| {
        try upsertRuleCopy(allocator, &rules, .{
            .rel_pattern = pat,
            .policy = .ephemeral,
            .source_rule = "repo:default_exclude",
            .placement = .in_work_tree,
            .seed_mode = .empty,
        });
    }
    for (cfg.paths.seed_include) |pat| {
        try upsertRuleCopy(allocator, &rules, .{
            .rel_pattern = pat,
            .policy = .cow,
            .source_rule = "config:.metafs.json",
            .placement = .in_work_tree,
            .seed_mode = .cow_from_parent,
        });
    }
    for (cfg.paths.ephemeral_exclude) |pat| {
        try upsertRuleCopy(allocator, &rules, .{
            .rel_pattern = pat,
            .policy = .ephemeral,
            .source_rule = "config:.metafs.json",
            .placement = .in_work_tree,
            .seed_mode = .empty,
        });
    }
    for (extra_excludes) |pat| {
        try upsertRuleCopy(allocator, &rules, .{
            .rel_pattern = pat,
            .policy = .ephemeral,
            .source_rule = "cli:--exclude",
            .placement = .in_work_tree,
            .seed_mode = .empty,
        });
    }

    var lp: LoadedPolicy = .{
        .parsed_cfg = parsed_cfg,
        .enabled_adapters = enabled_adapters,
        .repo_excludes = repo_excludes,
        .composed = composed,
        .rules = try rules.toOwnedSlice(allocator),
        .policy_entries = &.{},
        .ephemeral_patterns = &.{},
        .seed_include = cfg.paths.seed_include,
    };
    errdefer {
        allocator.free(lp.ephemeral_patterns);
        allocator.free(lp.policy_entries);
        allocator.free(lp.rules);
    }
    try rebuildPolicyDerivedSlices(allocator, &lp);
    return lp;
}

pub const ReconcileError = error{TrackedPathExcluded} || std.mem.Allocator.Error;

pub fn reconcilePolicyWithTrackedFiles(
    allocator: std.mem.Allocator,
    lp: *LoadedPolicy,
    tracked_files: []const []u8,
    conflict_msg_out: *?[]u8,
) ReconcileError!void {
    if (tracked_files.len == 0) return;

    var kept: std.ArrayList(core.PolicyRule) = .empty;
    errdefer kept.deinit(allocator);
    var changed = false;

    for (lp.rules) |r| {
        if (r.policy != .ephemeral or r.seed_mode == .cow_from_parent) {
            try kept.append(allocator, r);
            continue;
        }
        const one = [_]core.PolicyRule{r};
        const one_pol: core.CompiledPolicy = .{ .rules = &one };
        var hit: ?[]const u8 = null;
        for (tracked_files) |tp| {
            if (cow.policy.isExcluded(tp, &one_pol)) {
                hit = tp;
                break;
            }
        }
        if (hit) |tp| {
            if (std.mem.startsWith(u8, r.source_rule, "adapter:")) {
                changed = true;
                if (std.fmt.allocPrint(allocator, "dropped adapter ephemeral rule '{s}' ({s}) colliding with tracked file '{s}'", .{ r.rel_pattern, r.source_rule, tp })) |w| {
                    lp.warnings.append(allocator, w) catch allocator.free(w);
                } else |_| {}
                continue;
            }
            conflict_msg_out.* = std.fmt.allocPrint(allocator, "explicit exclude rule '{s}' ({s}) collides with tracked file '{s}'", .{ r.rel_pattern, r.source_rule, tp }) catch null;
            return error.TrackedPathExcluded;
        }
        try kept.append(allocator, r);
    }

    if (changed) {
        allocator.free(lp.rules);
        lp.rules = try kept.toOwnedSlice(allocator);
        try rebuildPolicyDerivedSlices(allocator, lp);
    } else {
        kept.deinit(allocator);
    }
}

pub fn validateSafeRelPath(raw_rel: []const u8) bool {
    if (raw_rel.len == 0 or raw_rel[0] == '/') return false;
    if (std.mem.indexOfScalar(u8, raw_rel, 0) != null) return false;
    var it = std.mem.splitScalar(u8, raw_rel, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return false;
    }
    return true;
}

pub fn openOrCreateParentDirNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) !struct { dir: Dir, owned: bool, leaf: []const u8 } {
    if (!validateSafeRelPath(rel_path)) return error.InvalidPath;
    var count: usize = 0;
    var cit = std.mem.splitScalar(u8, rel_path, '/');
    while (cit.next()) |_| count += 1;

    var cur = root_dir;
    var owned = false;
    errdefer if (owned) cur.close(io);

    var it = std.mem.splitScalar(u8, rel_path, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        if (idx + 1 < count) {
            cur.createDir(io, comp, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
            const next = try cur.openDir(io, comp, .{ .follow_symlinks = false });
            if (owned) cur.close(io);
            cur = next;
            owned = true;
        } else {
            return .{ .dir = cur, .owned = owned, .leaf = comp };
        }
    }
    return error.InvalidPath;
}

pub fn relPathMatchesAnyTreeFile(rel_dir: []const u8, tree_files: []const []u8) bool {
    const norm = normalizeRuleKey(rel_dir);
    if (norm.len == 0) return false;
    for (tree_files) |tf| {
        if (std.mem.eql(u8, tf, norm)) return true;
        if (tf.len > norm.len and std.mem.startsWith(u8, tf, norm) and tf[norm.len] == '/') return true;
        if (norm.len > tf.len and std.mem.startsWith(u8, norm, tf) and norm[tf.len] == '/') return true;
    }
    return false;
}

pub fn formatNestedGitHint(allocator: std.mem.Allocator, paths: [][]u8) ![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try aw.writer.writeAll("nested .git detected inside workspace: ");
    const shown = @min(paths.len, 5);
    for (paths[0..shown], 0..) |p, i| {
        if (i > 0) try aw.writer.writeAll(", ");
        try aw.writer.writeAll(p);
    }
    if (paths.len > shown) {
        try aw.writer.print(" (+{d} more)", .{paths.len - shown});
    }
    return aw.toOwnedSlice();
}

pub const PolicySkipCtx = struct {
    compiled: *const core.CompiledPolicy,
};

pub fn skipDirByPolicy(raw_ctx: *const anyopaque, rel_dir: []const u8) bool {
    const ctx: *const PolicySkipCtx = @ptrCast(@alignCast(raw_ctx));
    return cow.policy.isExcluded(rel_dir, ctx.compiled);
}

pub fn isAdapterEnabled(enabled: []const []u8, target: []const u8) bool {
    for (enabled) |id| {
        if (std.mem.eql(u8, id, target)) return true;
    }
    return false;
}

pub fn setPolicySeedMode(entries: []store.PolicyEntryInput, norm_path: []const u8, mode: core.SeedMode) void {
    for (entries) |*e| {
        if (std.mem.eql(u8, normalizeRuleKey(e.rel_path), norm_path)) {
            e.seed_mode = mode;
        }
    }
}

pub fn refreshFileMtimeNoFollow(io: Io, root_dir: Dir, rel_path: []const u8, mtime_ns: i128) void {
    if (rel_path.len == 0 or rel_path[0] == '/') return;
    if (std.mem.indexOfScalar(u8, rel_path, 0) != null) return;

    var comp_count: usize = 0;
    var cit = std.mem.splitScalar(u8, rel_path, '/');
    while (cit.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return;
        comp_count += 1;
    }
    if (comp_count == 0) return;

    var cur = root_dir;
    var cur_owned = false;
    defer if (cur_owned) cur.close(io);

    var it = std.mem.splitScalar(u8, rel_path, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        if (idx + 1 < comp_count) {
            const next = cur.openDir(io, comp, .{ .follow_symlinks = false }) catch return;
            if (cur_owned) cur.close(io);
            cur = next;
            cur_owned = true;
        } else {
            const f = cur.openFile(io, comp, .{
                .mode = .read_only,
                .follow_symlinks = false,
                .allow_directory = false,
            }) catch return;
            defer f.close(io);
            const st = f.stat(io) catch return;
            if (st.kind != .file) return;
            const ts: Io.Timestamp = .fromNanoseconds(@intCast(mtime_ns));
            f.setTimestamps(io, .{
                .access_timestamp = .unchanged,
                .modify_timestamp = .{ .new = ts },
            }) catch {};
        }
    }
}

const max_walk_depth: usize = 128;

const WalkFrame = struct {
    dir: Dir,
    owned: bool,
    rel: []u8,
    iter: Dir.Iterator,
    depth: usize,
};

pub fn walkDirNoFollow(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: Dir,
    ctx: anytype,
    comptime onEntry: fn (ctx: @TypeOf(ctx), parent_dir: Dir, name: []const u8, rel_path: []const u8, kind: Io.File.Kind) bool,
    warnings: ?*std.ArrayList([]u8),
    label: []const u8,
) void {
    var stack: std.ArrayList(WalkFrame) = .empty;
    defer {
        for (stack.items) |*f| {
            if (f.owned) f.dir.close(io);
            allocator.free(f.rel);
        }
        stack.deinit(allocator);
    }

    const root_rel = allocator.dupe(u8, "") catch return;
    stack.append(allocator, .{
        .dir = root_dir,
        .owned = false,
        .rel = root_rel,
        .iter = root_dir.iterate(),
        .depth = 0,
    }) catch {
        allocator.free(root_rel);
        return;
    };

    while (stack.items.len > 0) {
        const idx = stack.items.len - 1;
        const entry_opt = stack.items[idx].iter.next(io) catch |err| {
            if (warnings) |wl| {
                const msg = std.fmt.allocPrint(allocator, "traversal error under '{s}': {s}", .{ label, @errorName(err) }) catch null;
                if (msg) |m| wl.append(allocator, m) catch allocator.free(m);
            }
            var popped = stack.pop().?;
            if (popped.owned) popped.dir.close(io);
            allocator.free(popped.rel);
            continue;
        };
        const entry = entry_opt orelse {
            var popped = stack.pop().?;
            if (popped.owned) popped.dir.close(io);
            allocator.free(popped.rel);
            continue;
        };
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;

        const parent_dir = stack.items[idx].dir;
        const cur_depth = stack.items[idx].depth;
        const rel = if (stack.items[idx].rel.len == 0)
            allocator.dupe(u8, entry.name) catch continue
        else
            std.fmt.allocPrint(allocator, "{s}/{s}", .{ stack.items[idx].rel, entry.name }) catch continue;
        defer allocator.free(rel);

        var kind = entry.kind;
        if (kind == .unknown) {
            const st = parent_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            kind = st.kind;
        }
        if (kind == .sym_link) continue;

        const descend = onEntry(ctx, parent_dir, entry.name, rel, kind);
        if (kind != .directory or !descend) continue;

        if (cur_depth >= max_walk_depth) {
            if (warnings) |wl| {
                const msg = std.fmt.allocPrint(allocator, "max walk depth {d} reached under '{s}/{s}'", .{ max_walk_depth, label, rel }) catch null;
                if (msg) |m| wl.append(allocator, m) catch allocator.free(m);
            }
            continue;
        }
        const child_dir = parent_dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
            if (warnings) |wl| {
                if (err == error.SymLinkLoop or err == error.NotDir) {
                    const msg = std.fmt.allocPrint(allocator, "skipped non-directory or symlink '{s}/{s}': {s}", .{ label, rel, @errorName(err) }) catch null;
                    if (msg) |m| wl.append(allocator, m) catch allocator.free(m);
                }
            }
            continue;
        };
        const child_rel = allocator.dupe(u8, rel) catch {
            var cd = child_dir;
            cd.close(io);
            continue;
        };
        stack.append(allocator, .{
            .dir = child_dir,
            .owned = true,
            .rel = child_rel,
            .iter = child_dir.iterate(),
            .depth = cur_depth + 1,
        }) catch {
            var cd = child_dir;
            cd.close(io);
            allocator.free(child_rel);
            continue;
        };
    }
}

pub fn stripIncrementalDirsUnderAbsPath(
    allocator: std.mem.Allocator,
    io: Io,
    canon_root: []const u8,
    target_rel: []const u8,
) void {
    var root_dir = Dir.cwd().openDir(io, canon_root, .{ .follow_symlinks = false }) catch return;
    defer root_dir.close(io);
    var dir = openSubdirNoFollow(io, root_dir, target_rel) catch return;
    defer dir.close(io);

    var matches: std.ArrayList([]u8) = .empty;
    defer {
        for (matches.items) |m| allocator.free(m);
        matches.deinit(allocator);
    }

    const StripCtx = struct {
        allocator: std.mem.Allocator,
        matches: *std.ArrayList([]u8),

        fn visit(c: *@This(), _: Dir, name: []const u8, rel_path: []const u8, kind: Io.File.Kind) bool {
            if (kind != .directory) return false;
            if (!std.mem.eql(u8, name, "incremental")) return true;
            const dup = c.allocator.dupe(u8, rel_path) catch return false;
            c.matches.append(c.allocator, dup) catch c.allocator.free(dup);
            return false;
        }
    };
    var sctx: StripCtx = .{ .allocator = allocator, .matches = &matches };
    walkDirNoFollow(allocator, io, dir, &sctx, StripCtx.visit, null, target_rel);

    for (matches.items) |sub_rel| {
        const ws_rel = std.fmt.allocPrint(allocator, "{s}/{s}", .{ target_rel, sub_rel }) catch continue;
        defer allocator.free(ws_rel);
        cow.removeSubtree(canon_root, ws_rel) catch {};
    }
}

pub fn stripIncrementalDirsUnderTarget(
    allocator: std.mem.Allocator,
    io: Io,
    canon_ws_root: []const u8,
    node_id: []const u8,
    target_rel: []const u8,
) void {
    const ws_target_rel = std.fmt.allocPrint(allocator, "{s}/work/{s}", .{ node_id, target_rel }) catch return;
    defer allocator.free(ws_target_rel);
    stripIncrementalDirsUnderAbsPath(allocator, io, canon_ws_root, ws_target_rel);
}

pub fn convertSeedInputs(
    allocator: std.mem.Allocator,
    entries: []const git.SeedEntry,
    origin: store.SeedOrigin,
) ![]store.SeedEntryInput {
    const out = try allocator.alloc(store.SeedEntryInput, entries.len);
    for (entries, 0..) |*e, i| {
        const mtime_clamped: i64 = @intCast(std.math.clamp(e.mtime_ns, std.math.minInt(i64), std.math.maxInt(i64)));
        out[i] = .{
            .rel_path = e.rel_path,
            .origin = origin,
            .entry_kind = e.entry_kind,
            .size_bytes = if (e.size_bytes) |sz| @intCast(sz) else null,
            .mtime_ns = mtime_clamped,
            .mode = @intCast(e.mode),
            .sha256 = if (e.sha256) |*h| h[0..] else null,
        };
    }
    return out;
}

pub fn writeMetadataNeverIndex(allocator: std.mem.Allocator, io: Io, parent_dir: []const u8) void {
    if (builtin.os.tag != .macos) return;
    const p = Dir.path.join(allocator, &.{ parent_dir, ".metadata_never_index" }) catch return;
    defer allocator.free(p);
    var f = Dir.cwd().createFile(io, p, .{ .truncate = false }) catch return;
    f.close(io);
}

pub fn copySymlinkNoFollow(_: std.mem.Allocator, io: Io, src: []const u8, dst: []const u8) !void {
    var target_buf: [Dir.max_path_bytes]u8 = undefined;
    const n = try Dir.cwd().readLink(io, src, &target_buf);
    const target = target_buf[0..n];
    Dir.cwd().deleteFile(io, dst) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    if (Dir.path.dirname(dst)) |parent| {
        if (parent.len > 0) try Dir.cwd().createDirPath(io, parent);
    }
    try Dir.cwd().symLink(io, target, dst, .{});
}

pub fn cleanupPartialNodeDir(allocator: std.mem.Allocator, ws_root: []const u8, node_id: []const u8) void {
    const work_rel = std.fmt.allocPrint(allocator, "{s}/work", .{node_id}) catch return;
    defer allocator.free(work_rel);
    cow.removeSubtree(ws_root, work_rel) catch {};

    const idx_rel = std.fmt.allocPrint(allocator, "{s}/index", .{node_id}) catch return;
    defer allocator.free(idx_rel);
    cow.removeSubtree(ws_root, idx_rel) catch {};

    const ro_rel = std.fmt.allocPrint(allocator, "{s}/ro-gitdir", .{node_id}) catch return;
    defer allocator.free(ro_rel);
    cow.removeSubtree(ws_root, ro_rel) catch {};

    cow.removeSubtree(ws_root, node_id) catch {};
}

/// Removes `work/`, `index`, `ro-gitdir/`, entire `nodes/<id>/`, `ephemeral/<id>/`, and `runtime/<id>/`.
pub fn removeWorkspaceDirs(
    allocator: std.mem.Allocator,
    io: Io,
    ctx: *const RepoCtx,
    node_id: []const u8,
    effects: ?*core.EffectsBuilder,
    owned_strings: ?*std.ArrayList([]u8),
) !void {
    const canon_ws_root = try realPathOwned(allocator, io, ctx.repo.ws_root_path);
    defer allocator.free(canon_ws_root);

    const work_rel = try std.fmt.allocPrint(allocator, "{s}/work", .{node_id});
    defer allocator.free(work_rel);
    cow.removeSubtree(canon_ws_root, work_rel) catch |err| switch (err) {
        error.NotFound => {},
        else => return err,
    };

    const idx_rel = try std.fmt.allocPrint(allocator, "{s}/index", .{node_id});
    defer allocator.free(idx_rel);
    cow.removeSubtree(canon_ws_root, idx_rel) catch |err| switch (err) {
        error.NotFound => {},
        else => return err,
    };

    const ro_rel = try std.fmt.allocPrint(allocator, "{s}/ro-gitdir", .{node_id});
    defer allocator.free(ro_rel);
    cow.removeSubtree(canon_ws_root, ro_rel) catch |err| switch (err) {
        error.NotFound => {},
        else => return err,
    };

    cow.removeSubtree(canon_ws_root, node_id) catch |err| switch (err) {
        error.NotFound => {},
        else => {},
    };

    if (effects) |ef| {
        if (owned_strings) |os| {
            const ndir = try Dir.path.join(allocator, &.{ canon_ws_root, node_id });
            os.append(allocator, ndir) catch allocator.free(ndir);
            ef.addRuntimePath(allocator, ndir) catch {};
        }
    }

    // Ephemeral root (`<repo>/.metafs/ephemeral/<node_id>`).
    const eph_root = try Dir.path.join(allocator, &.{ ctx.repo_store, "ephemeral" });
    defer allocator.free(eph_root);
    const canon_eph_opt: ?[]u8 = realPathOwned(allocator, io, eph_root) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (canon_eph_opt) |p| allocator.free(p);
    if (canon_eph_opt) |canon_eph| {
        cow.removeSubtree(canon_eph, node_id) catch |err| switch (err) {
            error.NotFound => {},
            else => return err,
        };
        if (effects) |ef| {
            if (owned_strings) |os| {
                const ep = try Dir.path.join(allocator, &.{ canon_eph, node_id });
                os.append(allocator, ep) catch allocator.free(ep);
                ef.addRuntimePath(allocator, ep) catch {};
            }
        }
    }

    // Runtime root (`<repo>/.metafs/runtime/<node_id>`).
    const rt_root = try store.projectRuntimeRoot(allocator, ctx.repo_store);
    defer allocator.free(rt_root);
    const canon_rt_opt: ?[]u8 = realPathOwned(allocator, io, rt_root) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (canon_rt_opt) |p| allocator.free(p);
    if (canon_rt_opt) |canon_rt| {
        cow.removeSubtree(canon_rt, node_id) catch |err| switch (err) {
            error.NotFound => {},
            else => return err,
        };
        if (effects) |ef| {
            if (owned_strings) |os| {
                const rp = try Dir.path.join(allocator, &.{ canon_rt, node_id });
                os.append(allocator, rp) catch allocator.free(rp);
                ef.addRuntimePath(allocator, rp) catch {};
            }
        }
    }
}

pub const ArtifactScanResult = struct {
    max_mtime_ns: ?i128 = null,
    warnings: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *ArtifactScanResult, allocator: std.mem.Allocator) void {
        for (self.warnings.items) |w| allocator.free(w);
        self.warnings.deinit(allocator);
    }
};

pub fn openSubdirNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) !Dir {
    if (!validateSafeRelPath(rel_path)) return error.InvalidPath;
    var count: usize = 0;
    var cit = std.mem.splitScalar(u8, rel_path, '/');
    while (cit.next()) |_| count += 1;

    var cur = root_dir;
    var owned = false;
    errdefer if (owned) cur.close(io);

    var it = std.mem.splitScalar(u8, rel_path, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        const next = cur.openDir(io, comp, .{
            .iterate = (idx + 1 == count),
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.SymLinkLoop => return error.SymLinkLoop,
            else => return err,
        };
        if (owned) cur.close(io);
        cur = next;
        owned = true;
    }
    if (!owned) return error.InvalidPath;
    return cur;
}

pub fn ensureSafeSubdirParentNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) !struct { dir: Dir, owned: bool } {
    if (!validateSafeRelPath(rel_path)) return error.InvalidPath;
    var count: usize = 0;
    var cit = std.mem.splitScalar(u8, rel_path, '/');
    while (cit.next()) |_| count += 1;
    if (count <= 1) return .{ .dir = root_dir, .owned = false };

    var cur = root_dir;
    var owned = false;
    errdefer if (owned) cur.close(io);

    var it = std.mem.splitScalar(u8, rel_path, '/');
    var idx: usize = 0;
    while (it.next()) |comp| : (idx += 1) {
        if (idx + 1 >= count) break;
        cur.createDir(io, comp, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const next = try cur.openDir(io, comp, .{ .follow_symlinks = false });
        if (owned) cur.close(io);
        cur = next;
        owned = true;
    }
    return .{ .dir = cur, .owned = owned };
}

pub fn normalizeEphemeralPattern(raw_pat: []const u8) []const u8 {
    var p = raw_pat;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    while (std.mem.startsWith(u8, p, "/")) p = p[1..];
    while (p.len > 0 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    return p;
}

pub fn freeResolvedDirs(allocator: std.mem.Allocator, dirs: [][]u8) void {
    for (dirs) |d| allocator.free(d);
    allocator.free(dirs);
}

pub fn resolveEphemeralDirs(
    allocator: std.mem.Allocator,
    io: Io,
    work_root: Dir,
    raw_pat: []const u8,
    warnings: ?*std.ArrayList([]u8),
) ![][]u8 {
    const clean = normalizeEphemeralPattern(raw_pat);
    if (clean.len == 0) return try allocator.alloc([]u8, 0);

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |d| allocator.free(d);
        out.deinit(allocator);
    }

    if (std.mem.indexOfAny(u8, clean, "*?") == null) {
        const dup = try allocator.dupe(u8, clean);
        errdefer allocator.free(dup);
        try out.append(allocator, dup);
        return try out.toOwnedSlice(allocator);
    }

    if (std.mem.indexOfScalar(u8, clean, '/') != null) {
        if (warnings) |wlist| {
            const msg = std.fmt.allocPrint(allocator, "skipped nested wildcard ephemeral pattern '{s}'", .{raw_pat}) catch null;
            if (msg) |m| wlist.append(allocator, m) catch allocator.free(m);
        }
        return try out.toOwnedSlice(allocator);
    }

    var it = work_root.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (!git.runner.matchGlob(clean, entry.name)) continue;
        const dup = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(dup);
        try out.append(allocator, dup);
    }
    return try out.toOwnedSlice(allocator);
}

pub fn scanMaxArtifactMtimeNs(
    allocator: std.mem.Allocator,
    io: Io,
    work_dir: []const u8,
    eph_patterns: []const []const u8,
) ArtifactScanResult {
    var result: ArtifactScanResult = .{};
    var work_root = Dir.cwd().openDir(io, work_dir, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        const msg = std.fmt.allocPrint(allocator, "artifact mtime scan failed to open work_dir: {s}", .{@errorName(err)}) catch return result;
        result.warnings.append(allocator, msg) catch allocator.free(msg);
        return result;
    };
    defer work_root.close(io);

    const ScanCtx = struct {
        allocator: std.mem.Allocator,
        io: Io,
        label: []const u8,
        result: *ArtifactScanResult,

        fn visit(c: *@This(), parent_dir: Dir, name: []const u8, rel_path: []const u8, kind: Io.File.Kind) bool {
            if (kind == .directory) return true;
            if (kind != .file) return false;
            const st = parent_dir.statFile(c.io, name, .{ .follow_symlinks = false }) catch |err| {
                const msg = std.fmt.allocPrint(c.allocator, "artifact stat failed on '{s}/{s}': {s}", .{ c.label, rel_path, @errorName(err) }) catch return false;
                c.result.warnings.append(c.allocator, msg) catch c.allocator.free(msg);
                return false;
            };
            if (st.kind != .file) return false;
            const ns: i128 = @intCast(st.mtime.toNanoseconds());
            if (c.result.max_mtime_ns == null or ns > c.result.max_mtime_ns.?) c.result.max_mtime_ns = ns;
            return false;
        }
    };

    for (eph_patterns) |raw_pat| {
        const resolved = resolveEphemeralDirs(allocator, io, work_root, raw_pat, &result.warnings) catch continue;
        defer freeResolvedDirs(allocator, resolved);

        for (resolved) |clean| {
            var dir = openSubdirNoFollow(io, work_root, clean) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => {
                    const msg = std.fmt.allocPrint(allocator, "artifact mtime scan skipped '{s}': {s}", .{ clean, @errorName(err) }) catch continue;
                    result.warnings.append(allocator, msg) catch allocator.free(msg);
                    continue;
                },
            };
            defer dir.close(io);
            var sctx: ScanCtx = .{ .allocator = allocator, .io = io, .label = clean, .result = &result };
            walkDirNoFollow(allocator, io, dir, &sctx, ScanCtx.visit, &result.warnings, clean);
        }
    }
    return result;
}

pub const ClampArtifactsResult = struct {
    clamped: usize = 0,
    max_remaining_ns: ?i128 = null,
};

pub fn clampFutureArtifactMtimes(
    allocator: std.mem.Allocator,
    io: Io,
    work_dir: []const u8,
    eph_patterns: []const []const u8,
    now_ns: i128,
    clamp_target_ns: i128,
    warnings: *std.ArrayList([]u8),
) ClampArtifactsResult {
    var result: ClampArtifactsResult = .{};
    const ts: Io.Timestamp = .fromNanoseconds(@intCast(clamp_target_ns));
    var work_root = Dir.cwd().openDir(io, work_dir, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        const msg = std.fmt.allocPrint(allocator, "artifact mtime clamp failed to open work_dir: {s}", .{@errorName(err)}) catch return result;
        warnings.append(allocator, msg) catch allocator.free(msg);
        return result;
    };
    defer work_root.close(io);

    const ClampCtx = struct {
        allocator: std.mem.Allocator,
        io: Io,
        label: []const u8,
        now_ns: i128,
        ts: Io.Timestamp,
        warnings: *std.ArrayList([]u8),
        result: *ClampArtifactsResult,

        fn visit(c: *@This(), parent_dir: Dir, name: []const u8, rel_path: []const u8, kind: Io.File.Kind) bool {
            if (kind == .directory) return true;
            if (kind != .file) return false;
            const st = parent_dir.statFile(c.io, name, .{ .follow_symlinks = false }) catch return false;
            if (st.kind != .file) return false;
            const ns: i128 = @intCast(st.mtime.toNanoseconds());
            if (ns <= c.now_ns) return false;

            const f = parent_dir.openFile(c.io, name, .{
                .mode = .read_only,
                .follow_symlinks = false,
                .allow_directory = false,
            }) catch |err| {
                if (c.result.max_remaining_ns == null or ns > c.result.max_remaining_ns.?) c.result.max_remaining_ns = ns;
                const msg = std.fmt.allocPrint(c.allocator, "artifact mtime clamp failed to open '{s}/{s}': {s}", .{ c.label, rel_path, @errorName(err) }) catch return false;
                c.warnings.append(c.allocator, msg) catch c.allocator.free(msg);
                return false;
            };
            defer f.close(c.io);
            const fst = f.stat(c.io) catch return false;
            if (fst.kind != .file) return false;
            f.setTimestamps(c.io, .{
                .access_timestamp = .unchanged,
                .modify_timestamp = .{ .new = c.ts },
            }) catch |err| {
                if (c.result.max_remaining_ns == null or ns > c.result.max_remaining_ns.?) c.result.max_remaining_ns = ns;
                const msg = std.fmt.allocPrint(c.allocator, "artifact mtime clamp failed on '{s}/{s}': {s}", .{ c.label, rel_path, @errorName(err) }) catch return false;
                c.warnings.append(c.allocator, msg) catch c.allocator.free(msg);
                return false;
            };
            c.result.clamped += 1;
            return false;
        }
    };

    for (eph_patterns) |raw_pat| {
        const resolved = resolveEphemeralDirs(allocator, io, work_root, raw_pat, null) catch continue;
        defer freeResolvedDirs(allocator, resolved);

        for (resolved) |clean| {
            var dir = openSubdirNoFollow(io, work_root, clean) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => {
                    const msg = std.fmt.allocPrint(allocator, "artifact mtime clamp skipped '{s}': {s}", .{ clean, @errorName(err) }) catch continue;
                    warnings.append(allocator, msg) catch allocator.free(msg);
                    continue;
                },
            };
            defer dir.close(io);
            var cctx: ClampCtx = .{
                .allocator = allocator,
                .io = io,
                .label = clean,
                .now_ns = now_ns,
                .ts = ts,
                .warnings = warnings,
                .result = &result,
            };
            walkDirNoFollow(allocator, io, dir, &cctx, ClampCtx.visit, warnings, clean);
        }
    }
    return result;
}

pub fn trimTrailingSlashesExceptRoot(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') : (end -= 1) {}
    return p[0..end];
}

pub fn isPathSameOrInside(candidate_canon: []const u8, container_canon: []const u8) bool {
    if (candidate_canon.len == 0 or container_canon.len == 0) return false;
    const cand = trimTrailingSlashesExceptRoot(candidate_canon);
    const cont = trimTrailingSlashesExceptRoot(container_canon);
    if (std.mem.eql(u8, cont, "/")) return cand[0] == '/';
    if (std.mem.eql(u8, cand, cont)) return true;
    return cand.len > cont.len and std.mem.startsWith(u8, cand, cont) and cand[cont.len] == '/';
}

pub fn resolveProposedPathCanonical(
    allocator: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    raw_path: []const u8,
) ![]u8 {
    const joined = if (Dir.path.isAbsolute(raw_path))
        try allocator.dupe(u8, raw_path)
    else
        try Dir.path.join(allocator, &.{ cwd, raw_path });
    defer allocator.free(joined);

    var comps: std.ArrayList([]const u8) = .empty;
    defer comps.deinit(allocator);
    var it = std.mem.splitScalar(u8, joined, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (comps.items.len > 0) _ = comps.pop();
            continue;
        }
        try comps.append(allocator, seg);
    }

    var split: usize = comps.items.len;
    while (true) {
        const prefix = if (split == 0)
            try allocator.dupe(u8, "/")
        else blk: {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(allocator);
            for (comps.items[0..split]) |c| {
                try buf.append(allocator, '/');
                try buf.appendSlice(allocator, c);
            }
            break :blk try buf.toOwnedSlice(allocator);
        };
        defer allocator.free(prefix);

        if (realPathOwned(allocator, io, prefix)) |canon_anc| {
            defer allocator.free(canon_anc);
            if (split == comps.items.len) return allocator.dupe(u8, canon_anc);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.appendSlice(allocator, trimTrailingSlashesExceptRoot(canon_anc));
            for (comps.items[split..]) |c| {
                if (out.items.len == 0 or out.items[out.items.len - 1] != '/') {
                    try out.append(allocator, '/');
                }
                try out.appendSlice(allocator, c);
            }
            return out.toOwnedSlice(allocator);
        } else |_| {}

        if (split == 0) return error.FileNotFound;
        split -= 1;
    }
}

pub fn checkMinFreeDiskSpace(
    env: ExecEnv,
    t_cmd: []const u8,
    canon_ws_root: []const u8,
    min_free_disk_mb: u64,
) ?core.ExitCode {
    if (min_free_disk_mb == 0) return null;
    const mib: u64 = 1024 * 1024;
    const required_bytes: u64 = min_free_disk_mb *| mib;
    const avail_bytes = cow.availableDiskBytes(canon_ws_root) catch return null;
    if (avail_bytes < required_bytes) {
        var msg_buf: [160]u8 = undefined;
        const avail_mb = avail_bytes / mib;
        const msg = std.fmt.bufPrint(
            &msg_buf,
            "insufficient free disk space on ws_root volume: {d} MiB available, {d} MiB required",
            .{ avail_mb, min_free_disk_mb },
        ) catch "insufficient free disk space on ws_root volume";
        return json_mod.emitError(
            env.stdout,
            env.stderr,
            env.json,
            .env_missing,
            t_cmd,
            "DISK_SPACE_LOW",
            msg,
            false,
            "free disk space on ws_root volume or lower min_free_disk_mb in .metafs.json",
        );
    }
    return null;
}

pub fn probeHostDirtyViaStatus(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    git_dir: []const u8,
    ephemeral_excludes: []const []const u8,
    base_env: *const std.process.Environ.Map,
) !bool {
    var res = try git.runner.runHostGitWithEnv(
        allocator,
        io,
        host_root,
        git_dir,
        &.{ "-c", "diff.autoRefreshIndex=false", "status", "--porcelain", "-z", "--untracked-files=normal" },
        true,
        base_env,
    );
    defer res.deinit(allocator);
    if (res.exit_code != 0) return error.GitFailed;
    var it = std.mem.splitScalar(u8, res.stdout, 0);
    while (it.next()) |rec| {
        if (rec.len < 4) continue;
        const rel = rec[3..];
        if (!git.runner.matchesAnyExcludePattern(rel, ephemeral_excludes)) return true;
    }
    return false;
}

pub fn computeTempTreeShaOfHost(
    allocator: std.mem.Allocator,
    io: Io,
    host_root: []const u8,
    git_dir: []const u8,
    tmp_idx_path: []const u8,
    head_sha_opt: ?[40]u8,
    ephemeral_excludes: []const []const u8,
    base_env: *const std.process.Environ.Map,
) ?[40]u8 {
    defer Dir.cwd().deleteFile(io, tmp_idx_path) catch {};
    const g_env = makeGitEnv(git_dir, host_root, tmp_idx_path, base_env, ephemeral_excludes);
    if (head_sha_opt) |hsha| {
        var rt = git.runExtGit(allocator, io, g_env, &.{ "read-tree", &hsha }, false) catch return null;
        defer rt.deinit(allocator);
        if (rt.exit_code != 0) return null;
    }
    var add = git.runGitAddAll(allocator, io, g_env) catch return null;
    defer add.deinit(allocator);
    if (add.exit_code != 0) return null;
    var wt = git.runExtGit(allocator, io, g_env, &.{"write-tree"}, false) catch return null;
    defer wt.deinit(allocator);
    if (wt.exit_code != 0) return null;
    return git.parseShaHex(wt.stdout);
}

pub fn reconcilePolicyRulesForOrigin(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    env_map: *const std.process.Environ.Map,
    lp: *LoadedPolicy,
    origin_sha: [40]u8,
    conflict_msg_out: *?[]u8,
) !void {
    const tracked = try git.listTreeFiles(allocator, io, git_dir, &origin_sha, env_map);
    defer git.freeStringSlice(allocator, tracked);
    try reconcilePolicyWithTrackedFiles(allocator, lp, tracked, conflict_msg_out);
}

// ---------------------------------------------------------------------------
// Command: sys init
// ---------------------------------------------------------------------------
