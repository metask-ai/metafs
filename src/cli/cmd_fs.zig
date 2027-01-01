//! Shared CLI v2 policy composition, safe `O_NOFOLLOW` traversal, temp/workspace directory cleanup,
//! and artifact mtime helpers.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const json_mod = @import("json.zig");
const exec_env = @import("exec_env.zig");

const Io = std.Io;
const Dir = Io.Dir;
const cmd_ctx = @import("cmd_ctx.zig");

const ExecEnv = cmd_ctx.ExecEnv;
const RepoCtx = cmd_ctx.RepoCtx;
const makeGitEnv = cmd_ctx.makeGitEnv;
const realPathOwned = cmd_ctx.realPathOwned;

pub const LoadedPolicy = struct {
    parsed_cfg: ?std.json.Parsed(core.MetafsConfig),
    repo_excludes: [][]u8,
    rules: []core.PolicyRule,
    policy_entries: []store.PolicyEntryInput,
    ephemeral_patterns: [][]const u8,
    seed_include: []const []const u8,
    warnings: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *LoadedPolicy, allocator: std.mem.Allocator) void {
        cmd_ctx.freeOwnedStrs(allocator, &self.warnings);
        allocator.free(self.ephemeral_patterns);
        allocator.free(self.policy_entries);
        allocator.free(self.rules);
        freeResolvedDirs(allocator, self.repo_excludes);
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

fn upsertRuleCopy(allocator: std.mem.Allocator, list: *std.ArrayList(core.PolicyRule), rule: core.PolicyRule) !void {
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
        const kind: store.PolicyEntryKind = if (std.mem.indexOfAny(u8, norm, "*?") == null and std.mem.endsWith(u8, r.rel_pattern, "/")) .dir else .pattern;
        try entries.append(allocator, .{
            .rel_path = norm,
            .entry_kind = kind,
            .policy = r.policy,
            .placement = r.placement,
            .seed_mode = r.seed_mode,
            .source_rule = r.source_rule,
        });
        if (r.policy == .ephemeral) try eph_list.append(allocator, r.rel_pattern);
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
    _: []const u8,
    default_excludes_json: []const u8,
    explicit_config_opt: ?[]const u8,
    extra_excludes: []const []const u8,
) !LoadedPolicy {
    var parsed_cfg = try exec_env.loadMetafsConfig(allocator, io, host_root, explicit_config_opt);
    errdefer if (parsed_cfg) |*p| p.deinit();
    const cfg: core.MetafsConfig = if (parsed_cfg) |p| p.value else .{};

    const repo_excludes = try exec_env.decodeStringListJson(allocator, default_excludes_json);
    errdefer {
        for (repo_excludes) |s| allocator.free(s);
        allocator.free(repo_excludes);
    }

    var rules: std.ArrayList(core.PolicyRule) = .empty;
    errdefer rules.deinit(allocator);
    for (repo_excludes) |pat| try upsertRuleCopy(allocator, &rules, .{ .rel_pattern = pat, .policy = .ephemeral, .source_rule = "repo:default_exclude", .placement = .in_work_tree, .seed_mode = .empty });
    for (cfg.exclude_dirs) |pat| try upsertRuleCopy(allocator, &rules, .{ .rel_pattern = pat, .policy = .ephemeral, .source_rule = "config:exclude_dirs", .placement = .in_work_tree, .seed_mode = .empty });
    for (cfg.warm_dirs) |wd| try upsertRuleCopy(allocator, &rules, .{ .rel_pattern = wd.path, .policy = .ephemeral, .source_rule = "config:warm_dirs", .placement = .in_work_tree, .seed_mode = .empty });
    for (cfg.paths.seed_include) |pat| try upsertRuleCopy(allocator, &rules, .{ .rel_pattern = pat, .policy = .cow, .source_rule = "config:.metafs.json", .placement = .in_work_tree, .seed_mode = .cow_from_parent });
    for (cfg.paths.ephemeral_exclude) |pat| try upsertRuleCopy(allocator, &rules, .{ .rel_pattern = pat, .policy = .ephemeral, .source_rule = "config:.metafs.json", .placement = .in_work_tree, .seed_mode = .empty });
    for (extra_excludes) |pat| try upsertRuleCopy(allocator, &rules, .{ .rel_pattern = pat, .policy = .ephemeral, .source_rule = "cli:--exclude", .placement = .in_work_tree, .seed_mode = .empty });

    var lp: LoadedPolicy = .{
        .parsed_cfg = parsed_cfg,
        .repo_excludes = repo_excludes,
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
    for (lp.rules) |r| {
        if (r.policy != .ephemeral or r.seed_mode == .cow_from_parent) continue;
        const one = [_]core.PolicyRule{r};
        const one_pol: core.CompiledPolicy = .{ .rules = &one };
        for (tracked_files) |tp| {
            if (cow.policy.isExcluded(tp, &one_pol)) {
                conflict_msg_out.* = std.fmt.allocPrint(allocator, "explicit exclude rule '{s}' ({s}) collides with tracked file '{s}'", .{ r.rel_pattern, r.source_rule, tp }) catch null;
                return error.TrackedPathExcluded;
            }
        }
    }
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

pub fn validateSafeRelPath(raw_rel: []const u8) bool {
    if (raw_rel.len == 0 or raw_rel[0] == '/' or std.mem.indexOfScalar(u8, raw_rel, 0) != null) return false;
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
        } else return .{ .dir = cur, .owned = owned, .leaf = comp };
    }
    return error.InvalidPath;
}

pub fn ensureSafeSubdirParentNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) !struct { dir: Dir, owned: bool } {
    const res = try openOrCreateParentDirNoFollow(io, root_dir, rel_path);
    return .{ .dir = res.dir, .owned = res.owned };
}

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
        const next = try cur.openDir(io, comp, .{ .iterate = (idx + 1 == count), .follow_symlinks = false });
        if (owned) cur.close(io);
        cur = next;
        owned = true;
    }
    return if (owned) cur else error.InvalidPath;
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
    if (paths.len > shown) try aw.writer.print(" (+{d} more)", .{paths.len - shown});
    return aw.toOwnedSlice();
}

pub const PolicySkipCtx = struct { compiled: *const core.CompiledPolicy };

pub fn skipDirByPolicy(raw_ctx: *const anyopaque, rel_dir: []const u8) bool {
    const ctx: *const PolicySkipCtx = @ptrCast(@alignCast(raw_ctx));
    return cow.policy.isExcluded(rel_dir, ctx.compiled);
}

pub fn setPolicySeedMode(entries: []store.PolicyEntryInput, norm_path: []const u8, mode: core.SeedMode) void {
    for (entries) |*e| {
        if (std.mem.eql(u8, normalizeRuleKey(e.rel_path), norm_path)) e.seed_mode = mode;
    }
}

pub fn convertSeedInputs(allocator: std.mem.Allocator, entries: []const git.SeedEntry, origin: store.SeedOrigin) ![]store.SeedEntryInput {
    const out = try allocator.alloc(store.SeedEntryInput, entries.len);
    for (entries, 0..) |*e, i| {
        out[i] = .{
            .rel_path = e.rel_path,
            .origin = origin,
            .entry_kind = e.entry_kind,
            .size_bytes = if (e.size_bytes) |sz| @intCast(sz) else null,
            .mtime_ns = @intCast(std.math.clamp(e.mtime_ns, std.math.minInt(i64), std.math.maxInt(i64))),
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
    Dir.cwd().deleteFile(io, dst) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    if (Dir.path.dirname(dst)) |parent| if (parent.len > 0) try Dir.cwd().createDirPath(io, parent);
    try Dir.cwd().symLink(io, target_buf[0..n], dst, .{});
}

pub fn cleanupPartialNodeDir(allocator: std.mem.Allocator, ws_root: []const u8, node_id: []const u8) void {
    for ([_][]const u8{ "work", "index", "ro-gitdir" }) |leaf| {
        const rel = std.fmt.allocPrint(allocator, "{s}/{s}", .{ node_id, leaf }) catch continue;
        defer allocator.free(rel);
        cow.removeSubtree(ws_root, rel) catch {};
    }
    cow.removeSubtree(ws_root, node_id) catch {};
}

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

    for ([_][]const u8{ "work", "index", "ro-gitdir" }) |leaf| {
        const rel = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ node_id, leaf });
        defer allocator.free(rel);
        cow.removeSubtree(canon_ws_root, rel) catch |err| switch (err) {
            error.NotFound => {},
            else => return err,
        };
    }
    cow.removeSubtree(canon_ws_root, node_id) catch {};
    if (effects) |ef| if (owned_strings) |os| {
        const ndir = try Dir.path.join(allocator, &.{ canon_ws_root, node_id });
        os.append(allocator, ndir) catch allocator.free(ndir);
        ef.addRuntimePath(allocator, ndir) catch {};
    };

    const eph_root = try Dir.path.join(allocator, &.{ ctx.repo_store, "ephemeral" });
    defer allocator.free(eph_root);
    const rt_root = try store.projectRuntimeRoot(allocator, ctx.repo_store);
    defer allocator.free(rt_root);

    for ([_][]const u8{ eph_root, rt_root }) |root_cand| {
        const canon_opt: ?[]u8 = realPathOwned(allocator, io, root_cand) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        defer if (canon_opt) |p| allocator.free(p);
        if (canon_opt) |canon_dir| {
            cow.removeSubtree(canon_dir, node_id) catch |err| switch (err) {
                error.NotFound => {},
                else => return err,
            };
            if (effects) |ef| if (owned_strings) |os| {
                const sub_p = try Dir.path.join(allocator, &.{ canon_dir, node_id });
                os.append(allocator, sub_p) catch allocator.free(sub_p);
                ef.addRuntimePath(allocator, sub_p) catch {};
            };
        }
    }
}

/// Shared `.work.tmp.*` orphan scanner/cleaner used by both `sys doctor` and `sys gc`.
pub fn scanOrCleanWorkTempDirs(
    allocator: std.mem.Allocator,
    io: Io,
    canon_ws_root: []const u8,
    locks_dir: []const u8,
    now_ms: i64,
    do_remove: bool,
    issues_opt: ?*std.ArrayList([]u8),
    warnings_opt: ?*std.ArrayList([]u8),
) struct { found: usize, removed: usize } {
    var found: usize = 0;
    var removed: usize = 0;
    const root_temp_min_age_ms: i64 = 3_600_000;

    var root_dir = Dir.cwd().openDir(io, canon_ws_root, .{ .iterate = true, .follow_symlinks = false }) catch return .{ .found = 0, .removed = 0 };
    defer root_dir.close(io);

    var root_it = root_dir.iterate();
    while (root_it.next(io) catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".work.tmp.")) {
            const st = root_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            const mtime_ms: i64 = st.mtime.toMilliseconds();
            if (mtime_ms > now_ms or (now_ms -| mtime_ms) < root_temp_min_age_ms) continue;
            found += 1;
            if (issues_opt) |issues| {
                if (std.fmt.allocPrint(allocator, "orphan temp dir: {s}", .{entry.name}) catch null) |m| issues.append(allocator, m) catch allocator.free(m);
            }
            if (do_remove) {
                cow.removeSubtree(canon_ws_root, entry.name) catch continue;
                removed += 1;
            }
            continue;
        }
        if (entry.kind != .directory) continue;
        var sub_dir = root_dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer sub_dir.close(io);

        var temp_names: std.ArrayList([]u8) = .empty;
        defer cmd_ctx.freeOwnedStrs(allocator, &temp_names);
        var sub_it = sub_dir.iterate();
        while (sub_it.next(io) catch null) |sub_entry| {
            if (!std.mem.startsWith(u8, sub_entry.name, ".work.tmp.")) continue;
            const dup = allocator.dupe(u8, sub_entry.name) catch continue;
            temp_names.append(allocator, dup) catch allocator.free(dup);
        }
        if (temp_names.items.len == 0) continue;

        var nlock_opt: ?store.NodeLock = null;
        defer if (nlock_opt) |*l| l.release();
        const locked_by_other = if (!do_remove)
            store.NodeLock.isLockedByAnotherReadOnly(io, locks_dir, entry.name)
        else blk: {
            nlock_opt = (store.NodeLock.tryAcquire(io, locks_dir, entry.name) catch break :blk true) orelse break :blk true;
            break :blk false;
        };
        if (locked_by_other) {
            if (warnings_opt) |warnings| {
                if (std.fmt.allocPrint(allocator, "skipped temp dir scan for locked workspace {s}", .{entry.name}) catch null) |m| warnings.append(allocator, m) catch allocator.free(m);
            }
            continue;
        }

        for (temp_names.items) |tname| {
            const rel = std.fmt.allocPrint(allocator, "{s}/{s}", .{ entry.name, tname }) catch continue;
            defer allocator.free(rel);
            found += 1;
            if (issues_opt) |issues| {
                if (std.fmt.allocPrint(allocator, "orphan temp dir: {s}", .{rel}) catch null) |m| issues.append(allocator, m) catch allocator.free(m);
            }
            if (do_remove) {
                cow.removeSubtree(canon_ws_root, rel) catch continue;
                removed += 1;
            }
        }
    }
    return .{ .found = found, .removed = removed };
}

// ---------------------------------------------------------------------------
// Bounded `O_NOFOLLOW` ephemeral artifact mtime scan & future-mtime clamping
// ---------------------------------------------------------------------------

pub const ArtifactScanResult = struct {
    max_mtime_ns: ?i128 = null,
    warnings: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *ArtifactScanResult, allocator: std.mem.Allocator) void {
        cmd_ctx.freeOwnedStrs(allocator, &self.warnings);
    }
};

pub const ClampArtifactsResult = struct {
    clamped: usize = 0,
    max_remaining_ns: ?i128 = null,
};

pub fn normalizeEphemeralPattern(raw_pat: []const u8) []const u8 {
    return normalizeRuleKey(raw_pat);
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
    if (clean.len == 0) return allocator.alloc([]u8, 0);

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |d| allocator.free(d);
        out.deinit(allocator);
    }
    if (std.mem.indexOfAny(u8, clean, "*?") == null) {
        const dup = try allocator.dupe(u8, clean);
        errdefer allocator.free(dup);
        try out.append(allocator, dup);
        return out.toOwnedSlice(allocator);
    }
    if (std.mem.indexOfScalar(u8, clean, '/') != null) {
        if (warnings) |wlist| {
            if (std.fmt.allocPrint(allocator, "skipped nested wildcard ephemeral pattern '{s}'", .{raw_pat}) catch null) |m| wlist.append(allocator, m) catch allocator.free(m);
        }
        return out.toOwnedSlice(allocator);
    }

    var it = work_root.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .directory and git.runner.matchGlob(clean, entry.name)) {
            const dup = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(dup);
            try out.append(allocator, dup);
        }
    }
    return out.toOwnedSlice(allocator);
}

const max_walk_depth: usize = 128;

fn walkRegularFilesNoFollow(
    allocator: std.mem.Allocator,
    io: Io,
    dir: Dir,
    depth: usize,
    label: []const u8,
    warnings: ?*std.ArrayList([]u8),
    ctx: anytype,
    comptime onFile: fn (ctx: @TypeOf(ctx), parent: Dir, name: []const u8) void,
) void {
    var it = dir.iterate();
    while (true) {
        const entry_opt = it.next(io) catch |err| {
            if (warnings) |wl| if (std.fmt.allocPrint(allocator, "traversal error under '{s}': {s}", .{ label, @errorName(err) }) catch null) |m| wl.append(allocator, m) catch allocator.free(m);
            return;
        };
        const entry = entry_opt orelse return;
        var kind = entry.kind;
        if (kind == .unknown) {
            const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            kind = st.kind;
        }
        if (kind == .sym_link) continue;
        if (kind == .file) {
            onFile(ctx, dir, entry.name);
            continue;
        }
        if (kind == .directory) {
            if (depth >= max_walk_depth) {
                if (warnings) |wl| if (std.fmt.allocPrint(allocator, "max walk depth {d} reached under '{s}/{s}'", .{ max_walk_depth, label, entry.name }) catch null) |m| wl.append(allocator, m) catch allocator.free(m);
                continue;
            }
            var child = dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
                if (warnings) |wl| if (err == error.SymLinkLoop or err == error.NotDir) {
                    if (std.fmt.allocPrint(allocator, "skipped non-directory or symlink '{s}/{s}': {s}", .{ label, entry.name, @errorName(err) }) catch null) |m| wl.append(allocator, m) catch allocator.free(m);
                };
                continue;
            };
            defer child.close(io);
            walkRegularFilesNoFollow(allocator, io, child, depth + 1, label, warnings, ctx, onFile);
        }
    }
}

fn walkEphemeralRegularFiles(
    allocator: std.mem.Allocator,
    io: Io,
    work_dir: []const u8,
    eph_patterns: []const []const u8,
    op_name: []const u8,
    resolve_warns: bool,
    warnings: *std.ArrayList([]u8),
    ctx: anytype,
    comptime onFile: fn (ctx: @TypeOf(ctx), label: []const u8, parent: Dir, name: []const u8) void,
) void {
    var work_root = Dir.cwd().openDir(io, work_dir, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        if (std.fmt.allocPrint(allocator, "artifact mtime {s} failed to open work_dir: {s}", .{ op_name, @errorName(err) }) catch null) |m| warnings.append(allocator, m) catch allocator.free(m);
        return;
    };
    defer work_root.close(io);

    for (eph_patterns) |raw_pat| {
        const resolved = resolveEphemeralDirs(allocator, io, work_root, raw_pat, if (resolve_warns) warnings else null) catch continue;
        defer freeResolvedDirs(allocator, resolved);
        for (resolved) |clean| {
            var dir = openSubdirNoFollow(io, work_root, clean) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => {
                    if (std.fmt.allocPrint(allocator, "artifact mtime {s} skipped '{s}': {s}", .{ op_name, clean, @errorName(err) }) catch null) |m| warnings.append(allocator, m) catch allocator.free(m);
                    continue;
                },
            };
            defer dir.close(io);
            const Wrap = struct {
                inner: @TypeOf(ctx),
                label: []const u8,
                fn call(w: *@This(), parent: Dir, name: []const u8) void {
                    onFile(w.inner, w.label, parent, name);
                }
            };
            var wrap: Wrap = .{ .inner = ctx, .label = clean };
            walkRegularFilesNoFollow(allocator, io, dir, 0, clean, warnings, &wrap, Wrap.call);
        }
    }
}

pub fn scanMaxArtifactMtimeNs(
    allocator: std.mem.Allocator,
    io: Io,
    work_dir: []const u8,
    eph_patterns: []const []const u8,
) ArtifactScanResult {
    var result: ArtifactScanResult = .{};
    const ScanCtx = struct {
        io: Io,
        result: *ArtifactScanResult,
        fn onFile(c: *@This(), _: []const u8, parent: Dir, name: []const u8) void {
            const st = parent.statFile(c.io, name, .{ .follow_symlinks = false }) catch return;
            if (st.kind != .file) return;
            const ns: i128 = @intCast(st.mtime.toNanoseconds());
            if (c.result.max_mtime_ns == null or ns > c.result.max_mtime_ns.?) c.result.max_mtime_ns = ns;
        }
    };
    var sctx: ScanCtx = .{ .io = io, .result = &result };
    walkEphemeralRegularFiles(allocator, io, work_dir, eph_patterns, "scan", true, &result.warnings, &sctx, ScanCtx.onFile);
    return result;
}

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
    const ClampCtx = struct {
        allocator: std.mem.Allocator,
        io: Io,
        now_ns: i128,
        ts: Io.Timestamp,
        warnings: *std.ArrayList([]u8),
        result: *ClampArtifactsResult,

        fn onFile(c: *@This(), label: []const u8, parent: Dir, name: []const u8) void {
            const st = parent.statFile(c.io, name, .{ .follow_symlinks = false }) catch return;
            if (st.kind != .file) return;
            const ns: i128 = @intCast(st.mtime.toNanoseconds());
            if (ns <= c.now_ns) return;

            const f = parent.openFile(c.io, name, .{ .mode = .read_only, .follow_symlinks = false, .allow_directory = false }) catch |err| {
                if (c.result.max_remaining_ns == null or ns > c.result.max_remaining_ns.?) c.result.max_remaining_ns = ns;
                if (std.fmt.allocPrint(c.allocator, "artifact mtime clamp failed to open '{s}/{s}': {s}", .{ label, name, @errorName(err) }) catch null) |m| c.warnings.append(c.allocator, m) catch c.allocator.free(m);
                return;
            };
            defer f.close(c.io);
            if ((f.stat(c.io) catch return).kind != .file) return;
            f.setTimestamps(c.io, .{ .access_timestamp = .unchanged, .modify_timestamp = .{ .new = c.ts } }) catch |err| {
                if (c.result.max_remaining_ns == null or ns > c.result.max_remaining_ns.?) c.result.max_remaining_ns = ns;
                if (std.fmt.allocPrint(c.allocator, "artifact mtime clamp failed on '{s}/{s}': {s}", .{ label, name, @errorName(err) }) catch null) |m| c.warnings.append(c.allocator, m) catch c.allocator.free(m);
                return;
            };
            c.result.clamped += 1;
        }
    };
    var cctx: ClampCtx = .{ .allocator = allocator, .io = io, .now_ns = now_ns, .ts = .fromNanoseconds(@intCast(clamp_target_ns)), .warnings = warnings, .result = &result };
    walkEphemeralRegularFiles(allocator, io, work_dir, eph_patterns, "clamp", false, warnings, &cctx, ClampCtx.onFile);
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

pub fn resolveProposedPathCanonical(allocator: std.mem.Allocator, io: Io, cwd: []const u8, raw_path: []const u8) ![]u8 {
    const joined = if (Dir.path.isAbsolute(raw_path)) try allocator.dupe(u8, raw_path) else try Dir.path.join(allocator, &.{ cwd, raw_path });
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
        const prefix = if (split == 0) try allocator.dupe(u8, "/") else blk: {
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
                if (out.items.len == 0 or out.items[out.items.len - 1] != '/') try out.append(allocator, '/');
                try out.appendSlice(allocator, c);
            }
            return out.toOwnedSlice(allocator);
        } else |_| {}
        if (split == 0) return error.FileNotFound;
        split -= 1;
    }
}

pub fn checkMinFreeDiskSpace(env: ExecEnv, t_cmd: []const u8, canon_ws_root: []const u8, min_free_disk_mb: u64) ?core.ExitCode {
    if (min_free_disk_mb == 0) return null;
    const mib: u64 = 1024 * 1024;
    const avail_bytes = cow.availableDiskBytes(canon_ws_root) catch return null;
    if (avail_bytes < min_free_disk_mb *| mib) {
        var msg_buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "insufficient free disk space on ws_root volume: {d} MiB available, {d} MiB required", .{ avail_bytes / mib, min_free_disk_mb }) catch "insufficient free disk space on ws_root volume";
        return json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "DISK_SPACE_LOW", msg, false, "free disk space on ws_root volume or lower min_free_disk_mb in .metafs.json");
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
    var res = try git.runner.runHostGitWithEnv(allocator, io, host_root, git_dir, &.{ "-c", "diff.autoRefreshIndex=false", "status", "--porcelain", "-z", "--untracked-files=normal" }, true, base_env);
    defer res.deinit(allocator);
    if (res.exit_code != 0) return error.GitFailed;
    var it = std.mem.splitScalar(u8, res.stdout, 0);
    while (it.next()) |rec| {
        if (rec.len >= 4 and !git.runner.matchesAnyExcludePattern(rec[3..], ephemeral_excludes)) return true;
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
    return if (wt.exit_code == 0) git.parseShaHex(wt.stdout) else null;
}
