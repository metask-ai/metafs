//! M1 CLI command handlers integrating `core`, `store`, `cow`, and `git`.
//! Every allocation is explicitly freed via `defer`/`errdefer` so E2E tests pass
//! under `std.testing.allocator` with zero leaks.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("store");
const cow = @import("cow");
const git = @import("git");
const adapter = @import("adapter");
const args_mod = @import("args.zig");
const json_mod = @import("json.zig");
const exec_env = @import("exec_env.zig");
const bindings_cli = @import("bindings.zig");

const Io = std.Io;
const Dir = Io.Dir;

pub const ExecEnv = struct {
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cwd: []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    json: bool,
    dry_run: bool,
};

pub fn nowMs(io: Io) i64 {
    return @intCast(@divTrunc(Io.Clock.real.now(io).toNanoseconds(), 1_000_000));
}

fn currentPid() i64 {
    return @intCast(std.c.getpid());
}

fn copyIndexViaCow(_: Io, src: []const u8, dst: []const u8) anyerror!void {
    try cow.cloneFilePreserveMtime(src, dst);
}

fn fsTypeFromProbe(probe: cow.FsProbe) store.FsType {
    if (std.mem.eql(u8, probe.fs_type, "apfs")) return .apfs;
    if (std.mem.eql(u8, probe.fs_type, "btrfs")) return .btrfs;
    if (std.mem.eql(u8, probe.fs_type, "xfs")) return .xfs_reflink;
    if (std.mem.eql(u8, probe.fs_type, "bcachefs")) return .bcachefs;
    return .ext4_fallback;
}

fn validateWorkspaceName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0 or ch < 0x20) return false;
    }
    return true;
}

pub fn realPathOwned(allocator: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    const z = try Dir.cwd().realPathFileAlloc(io, path, allocator);
    defer allocator.free(z);
    return try allocator.dupe(u8, z);
}

pub const RepoCtx = struct {
    metafs_home: []u8,
    locks_dir: []u8,
    db_path: [:0]u8,
    db: store.Db,
    repo: store.RepoRecord,

    pub fn deinit(self: *RepoCtx, allocator: std.mem.Allocator) void {
        self.db.close();
        self.repo.deinit(allocator);
        allocator.free(self.db_path);
        allocator.free(self.locks_dir);
        allocator.free(self.metafs_home);
    }
};

pub const RepoCtxResult = union(enum) {
    ok: RepoCtx,
    exit_code: core.ExitCode,
};

const MutationOpPayload = struct {
    seq: ?i64 = null,
    git_ref: ?[]const u8 = null,
    expected_old_sha: ?[]const u8 = null,
    proposed_sha: ?[]const u8 = null,
    parent_checkpoint_id: ?[]const u8 = null,
    checkpoint_id: ?[]const u8 = null,
    pin_ref: ?[]const u8 = null,
    pin_sha: ?[]const u8 = null,
    pin_checkpoint_id: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

const PlannedHeadCheckpoint = struct {
    head_ref: []u8,
    expected_old_sha: [40]u8,
    pin_ref: ?[]u8 = null,
    pin_sha: ?[40]u8 = null,
    pin_checkpoint_id: ?[]u8 = null,

    fn deinit(self: *PlannedHeadCheckpoint, allocator: std.mem.Allocator) void {
        allocator.free(self.head_ref);
        if (self.pin_ref) |p| allocator.free(p);
        if (self.pin_checkpoint_id) |c| allocator.free(c);
    }

    fn gitTarget(self: *const PlannedHeadCheckpoint) git.CheckpointRefTarget {
        return .{
            .git_ref = self.head_ref,
            .expected_old_sha = self.expected_old_sha,
            .pin_ref = self.pin_ref,
            .pin_sha = self.pin_sha,
        };
    }
};

fn prepareHeadCheckpointTarget(
    allocator: std.mem.Allocator,
    db: *store.Db,
    node_id: []const u8,
    parent_ckpt_id_opt: ?[]const u8,
) !PlannedHeadCheckpoint {
    const head_ref = try git.formatHiddenHeadRef(allocator, node_id);
    errdefer allocator.free(head_ref);

    var head_opt = try store.getNodeHeadRef(allocator, db, node_id);
    defer if (head_opt) |*h| h.deinit(allocator);

    if (head_opt == null) {
        return .{
            .head_ref = head_ref,
            .expected_old_sha = git.zero_sha,
        };
    }

    const head = head_opt.?;
    const expected_old_sha = git.parseShaHex(head.tip_commit_sha) orelse return error.InvalidSha;

    const head_tip_id = head.tip_checkpoint_id orelse return error.InvalidInput;
    const is_linear = if (parent_ckpt_id_opt) |pid| std.mem.eql(u8, head_tip_id, pid) else false;
    if (is_linear) {
        return .{
            .head_ref = head_ref,
            .expected_old_sha = expected_old_sha,
        };
    }

    // Rollback divergence: pin the previous head commit before moving `head` onto the new branch.
    var old_head_ckpt = (try store.getCheckpointById(allocator, db, head_tip_id)) orelse return error.NotFound;
    defer old_head_ckpt.deinit(allocator);

    const pin_ref = try git.formatHiddenPinRef(allocator, node_id, @intCast(old_head_ckpt.seq));
    errdefer allocator.free(pin_ref);
    const pin_ckpt_id = try allocator.dupe(u8, old_head_ckpt.checkpoint_id);
    errdefer allocator.free(pin_ckpt_id);

    return .{
        .head_ref = head_ref,
        .expected_old_sha = expected_old_sha,
        .pin_ref = pin_ref,
        .pin_sha = expected_old_sha,
        .pin_checkpoint_id = pin_ckpt_id,
    };
}

fn serializeOpPayload(allocator: std.mem.Allocator, payload: MutationOpPayload) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, payload, .{ .emit_null_optional_fields = false });
}

fn openMetafsHomeAndDb(allocator: std.mem.Allocator, io: Io, environ_map: *const std.process.Environ.Map) !struct {
    home: []u8,
    locks: []u8,
    db_path: [:0]u8,
    db: store.Db,
} {
    const raw_home = try store.resolveMetafsHome(allocator, environ_map);
    defer allocator.free(raw_home);

    try Dir.cwd().createDirPath(io, raw_home);
    const home = try realPathOwned(allocator, io, raw_home);
    errdefer allocator.free(home);

    const locks = try store.locksDir(allocator, home);
    errdefer allocator.free(locks);
    try Dir.cwd().createDirPath(io, locks);

    const db_plain = try store.stateDbPath(allocator, home);
    defer allocator.free(db_plain);
    const db_path = try allocator.dupeZ(u8, db_plain);
    errdefer allocator.free(db_path);

    var db = try store.Db.openFile(db_path);
    errdefer db.close();
    try db.initSchemaV1();

    return .{ .home = home, .locks = locks, .db_path = db_path, .db = db };
}

pub fn openRepoContextOrErr(env: ExecEnv, cmd: []const u8) RepoCtxResult {
    const a = env.allocator;
    const discovered_root = git.discoverRepoRootWithEnv(a, env.io, env.cwd, env.environ_map) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, cmd, "NOT_A_GIT_REPO", "current directory is not inside a git repository", false, "cd into a git repository and retry") };
    };
    defer a.free(discovered_root);

    const canonical_root = realPathOwned(a, env.io, discovered_root) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd, "REALPATH_FAILED", "failed to resolve repository root path", false, "") };
    };
    defer a.free(canonical_root);

    var h = openMetafsHomeAndDb(a, env.io, env.environ_map) catch {
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd, "DB_OPEN_FAILED", "failed to open METAFS_HOME/state.db", false, "check METAFS_HOME permissions") };
    };

    const repo_opt = store.getRepoByRoot(a, &h.db, canonical_root) catch {
        h.db.close();
        a.free(h.db_path);
        a.free(h.locks);
        a.free(h.home);
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, cmd, "DB_QUERY_FAILED", "failed to query repository record", false, "") };
    };
    const repo = repo_opt orelse {
        h.db.close();
        a.free(h.db_path);
        a.free(h.locks);
        a.free(h.home);
        return .{ .exit_code = json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, cmd, "REPO_NOT_INITIALIZED", "repository has not been initialized with metafs", false, "run `metafs init` first") };
    };

    return .{ .ok = .{
        .metafs_home = h.home,
        .locks_dir = h.locks,
        .db_path = h.db_path,
        .db = h.db,
        .repo = repo,
    } };
}

pub fn findNodeByRefPub(
    allocator: std.mem.Allocator,
    db: *store.Db,
    repo_id: []const u8,
    ws_ref: []const u8,
    include_pruned: bool,
) !?store.CloneNodeRecord {
    return findNodeByRef(allocator, db, repo_id, ws_ref, include_pruned);
}

fn findNodeByRef(
    allocator: std.mem.Allocator,
    db: *store.Db,
    repo_id: []const u8,
    ws_ref: []const u8,
    include_pruned: bool,
) !?store.CloneNodeRecord {
    if (try store.getNodeByName(allocator, db, repo_id, ws_ref, include_pruned)) |rec| {
        return rec;
    }
    if (try store.getNodeById(allocator, db, ws_ref)) |rec| {
        if (std.mem.eql(u8, rec.repo_id, repo_id) and (include_pruned or rec.state != .pruned)) {
            return rec;
        }
        var mut = rec;
        mut.deinit(allocator);
    }
    return null;
}

fn resolveCheckpointSelector(
    allocator: std.mem.Allocator,
    db: *store.Db,
    node_id: []const u8,
    sel: args_mod.RefSelector,
) !?store.CheckpointRecord {
    const seq: i64 = switch (sel) {
        .base => 0,
        .ckpt => |s| @intCast(s),
        .head => return null,
    };
    return try store.getCheckpointBySeq(allocator, db, node_id, seq);
}

fn makeGitEnv(
    git_dir: []const u8,
    work_tree: []const u8,
    index_file: []const u8,
    base_env: *const std.process.Environ.Map,
    ephemeral_excludes: []const []const u8,
) git.GitEnv {
    return .{
        .git_dir = git_dir,
        .work_tree = work_tree,
        .index_file = index_file,
        .check_stat_minimal = true,
        .base_environ = base_env,
        .ephemeral_excludes = ephemeral_excludes,
    };
}

pub const NodeEphemeralExcludes = struct {
    rows: []store.PolicyEntryRecord,
    patterns: [][]const u8,

    pub fn deinit(self: *NodeEphemeralExcludes, allocator: std.mem.Allocator) void {
        allocator.free(self.patterns);
        store.freeRecords(store.PolicyEntryRecord, allocator, self.rows);
    }
};

pub fn loadNodeEphemeralExcludes(
    allocator: std.mem.Allocator,
    db: *store.Db,
    node_id: []const u8,
) !NodeEphemeralExcludes {
    const rows = try store.listPolicyEntries(allocator, db, node_id);
    errdefer store.freeRecords(store.PolicyEntryRecord, allocator, rows);

    var pats: std.ArrayList([]const u8) = .empty;
    errdefer pats.deinit(allocator);
    for (rows) |r| {
        if (r.policy == .ephemeral) {
            try pats.append(allocator, r.rel_path);
        }
    }
    return .{
        .rows = rows,
        .patterns = try pats.toOwnedSlice(allocator),
    };
}

fn hasActiveEphemeralRule(rules: []const core.PolicyRule, norm_target: []const u8) bool {
    for (rules) |r| {
        if (r.policy == .ephemeral and std.mem.eql(u8, normalizeRuleKey(r.rel_pattern), norm_target)) {
            return true;
        }
    }
    return false;
}

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

const LoadedPolicy = struct {
    parsed_cfg: ?std.json.Parsed(core.MetafsConfig),
    enabled_adapters: [][]u8,
    repo_excludes: [][]u8,
    composed: adapter.OwnedCompiledPolicy,
    rules: []core.PolicyRule,
    policy_entries: []store.PolicyEntryInput,
    ephemeral_patterns: [][]const u8,
    seed_include: []const []const u8,
    warnings: std.ArrayList([]u8) = .empty,

    fn deinit(self: *LoadedPolicy, allocator: std.mem.Allocator) void {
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

    fn cfgValue(self: *const LoadedPolicy) core.MetafsConfig {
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

fn loadComposedPolicy(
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

    // Ask adapter composer for builtin:git + adapter rules only, then layer repo:default_exclude,
    // config seed_include/ephemeral_exclude, and cli:--exclude with exact source_rule attribution.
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

const ReconcileError = error{TrackedPathExcluded} || std.mem.Allocator.Error;

fn reconcilePolicyWithTrackedFiles(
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

fn validateSafeRelPath(raw_rel: []const u8) bool {
    if (raw_rel.len == 0 or raw_rel[0] == '/') return false;
    if (std.mem.indexOfScalar(u8, raw_rel, 0) != null) return false;
    var it = std.mem.splitScalar(u8, raw_rel, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return false;
    }
    return true;
}

fn openOrCreateParentDirNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) !struct { dir: Dir, owned: bool, leaf: []const u8 } {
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

fn relPathMatchesAnyTreeFile(rel_dir: []const u8, tree_files: []const []u8) bool {
    const norm = normalizeRuleKey(rel_dir);
    if (norm.len == 0) return false;
    for (tree_files) |tf| {
        if (std.mem.eql(u8, tf, norm)) return true;
        if (tf.len > norm.len and std.mem.startsWith(u8, tf, norm) and tf[norm.len] == '/') return true;
        if (norm.len > tf.len and std.mem.startsWith(u8, norm, tf) and norm[tf.len] == '/') return true;
    }
    return false;
}

fn formatNestedGitHint(allocator: std.mem.Allocator, paths: [][]u8) ![]u8 {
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

const PolicySkipCtx = struct {
    compiled: *const core.CompiledPolicy,
};

fn skipDirByPolicy(raw_ctx: *const anyopaque, rel_dir: []const u8) bool {
    const ctx: *const PolicySkipCtx = @ptrCast(@alignCast(raw_ctx));
    return cow.policy.isExcluded(rel_dir, ctx.compiled);
}

fn isAdapterEnabled(enabled: []const []u8, target: []const u8) bool {
    for (enabled) |id| {
        if (std.mem.eql(u8, id, target)) return true;
    }
    return false;
}

fn setPolicySeedMode(entries: []store.PolicyEntryInput, norm_path: []const u8, mode: core.SeedMode) void {
    for (entries) |*e| {
        if (std.mem.eql(u8, normalizeRuleKey(e.rel_path), norm_path)) {
            e.seed_mode = mode;
        }
    }
}

fn refreshFileMtimeNoFollow(io: Io, root_dir: Dir, rel_path: []const u8, mtime_ns: i128) void {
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

fn walkDirNoFollow(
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
            return false; // do not descend into matched incremental/ dir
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

fn stripIncrementalDirsUnderTarget(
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

fn convertSeedInputs(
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

fn writeMetadataNeverIndex(allocator: std.mem.Allocator, io: Io, parent_dir: []const u8) void {
    // Place Spotlight marker in `<ws_root>/` or `<node_id>/` (above `work/`), never inside
    // the Git worktree where `git add -A` would commit it and falsely mark host dirty.
    if (builtin.os.tag != .macos) return;
    const p = Dir.path.join(allocator, &.{ parent_dir, ".metadata_never_index" }) catch return;
    defer allocator.free(p);
    var f = Dir.cwd().createFile(io, p, .{ .truncate = false }) catch return;
    f.close(io);
}

fn copySymlinkNoFollow(allocator: std.mem.Allocator, io: Io, src: []const u8, dst: []const u8) !void {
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
    _ = allocator;
}

fn ensureZeroRefCas(
    allocator: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    ref_name: []const u8,
    sha: []const u8,
    base_env: *const std.process.Environ.Map,
) !void {
    const new_sha = git.parseShaHex(sha) orelse return error.InvalidSha;
    try git.updateRefCas(allocator, io, git_dir, ref_name, new_sha, git.zero_sha, base_env);
}

fn cleanupPartialNodeDir(allocator: std.mem.Allocator, ws_root: []const u8, node_id: []const u8) void {
    const work_rel = std.fmt.allocPrint(allocator, "{s}/work", .{node_id}) catch return;
    defer allocator.free(work_rel);
    cow.removeSubtree(ws_root, work_rel) catch {};

    const idx_rel = std.fmt.allocPrint(allocator, "{s}/index", .{node_id}) catch return;
    defer allocator.free(idx_rel);
    cow.removeSubtree(ws_root, idx_rel) catch {};

    cow.removeSubtree(ws_root, node_id) catch {};
}

const ArtifactScanResult = struct {
    max_mtime_ns: ?i128 = null,
    warnings: std.ArrayList([]u8) = .empty,

    fn deinit(self: *ArtifactScanResult, allocator: std.mem.Allocator) void {
        for (self.warnings.items) |w| allocator.free(w);
        self.warnings.deinit(allocator);
    }
};

fn openSubdirNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) !Dir {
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

fn ensureSafeSubdirParentNoFollow(io: Io, root_dir: Dir, rel_path: []const u8) !struct { dir: Dir, owned: bool } {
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

fn normalizeEphemeralPattern(raw_pat: []const u8) []const u8 {
    var p = raw_pat;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    while (std.mem.startsWith(u8, p, "/")) p = p[1..];
    while (p.len > 0 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    return p;
}

fn freeResolvedDirs(allocator: std.mem.Allocator, dirs: [][]u8) void {
    for (dirs) |d| allocator.free(d);
    allocator.free(dirs);
}

fn resolveEphemeralDirs(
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

fn scanMaxArtifactMtimeNs(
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

const ClampArtifactsResult = struct {
    clamped: usize = 0,
    max_remaining_ns: ?i128 = null,
};

fn clampFutureArtifactMtimes(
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

// ---------------------------------------------------------------------------
// Command: init
// ---------------------------------------------------------------------------

const InitData = struct {
    repo_id: []const u8,
    host_root_path: []const u8,
    git_dir_path: []const u8,
    ws_root_path: []const u8,
    fs_type: []const u8,
    cow_capability: []const u8,
    default_adapters: []const []const u8,
    default_excludes: []const []const u8,
    already_initialized: bool,
};

fn trimTrailingSlashesExceptRoot(p: []const u8) []const u8 {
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

/// Resolves a proposed (possibly non-existent) path to its canonical equivalent by
/// lexically normalizing `.`/`..`, canonicalizing the deepest existing ancestor via
/// `realpath`, and re-appending remaining missing components without creating any dir.
fn resolveProposedPathCanonical(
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

pub fn cmdInit(env: ExecEnv, args: args_mod.InitArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "init";

    var info = git.discoverRepoWithEnv(a, env.io, env.cwd, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "NOT_A_GIT_REPO", "current directory is not inside a git repository", false, "run inside a git working tree");
    };
    defer info.deinit(a);

    const host_root = realPathOwned(a, env.io, info.host_root) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve host repo path", false, "");
    };
    defer a.free(host_root);

    const git_dir = realPathOwned(a, env.io, info.git_dir) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve git dir path", false, "");
    };
    defer a.free(git_dir);

    var h = openMetafsHomeAndDb(a, env.io, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_OPEN_FAILED", "failed to open METAFS_HOME/state.db", false, "check METAFS_HOME");
    };
    defer {
        h.db.close();
        a.free(h.db_path);
        a.free(h.locks);
        a.free(h.home);
    }

    if (store.getRepoByRoot(a, &h.db, host_root) catch null) |existing_val| {
        var existing = existing_val;
        defer existing.deinit(a);
        const stored_adapters = exec_env.decodeDefaultAdaptersJson(a, existing.default_adapters_json) catch return .general_error;
        defer adapter.deinitAdapterIds(a, stored_adapters);
        const stored_excludes = exec_env.decodeStringListJson(a, existing.default_excludes_json) catch return .general_error;
        defer adapter.deinitAdapterIds(a, stored_excludes);
        const data: InitData = .{
            .repo_id = existing.repo_id,
            .host_root_path = existing.host_root_path,
            .git_dir_path = existing.git_dir_path,
            .ws_root_path = existing.ws_root_path,
            .fs_type = existing.fs_type.dbName(),
            .cow_capability = existing.cow_capability.dbName(),
            .default_adapters = stored_adapters,
            .default_excludes = stored_excludes,
            .already_initialized = true,
        };
        if (env.json) {
            json_mod.writeOk(env.stdout, t_cmd, data, &.{}) catch return .general_error;
        } else {
            env.stdout.print("already initialized: repo_id={s} ws_root={s} backend={s}\n", .{
                data.repo_id, data.ws_root_path, data.cow_capability,
            }) catch return .general_error;
        }
        return .ok;
    }

    var parsed_cfg = exec_env.loadMetafsConfig(a, env.io, host_root, null) catch |err| switch (err) {
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json configuration", false, "fix syntax or unknown fields in .metafs.json"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CONFIG_READ_FAILED", "failed to read .metafs.json", false, ""),
    };
    defer if (parsed_cfg) |*p| p.deinit();
    const cfg_enabled: ?[]const []const u8 = if (parsed_cfg) |p| p.value.adapters.enabled else null;

    var cli_adapters_owned: ?[][]u8 = null;
    defer if (cli_adapters_owned) |list| adapter.deinitAdapterIds(a, list);
    const cli_adapters_opt: ?[]const []const u8 = if (args.adapters_csv) |csv| blk: {
        const parsed = exec_env.parseAdaptersCsv(a, csv) catch return .general_error;
        cli_adapters_owned = parsed;
        break :blk parsed;
    } else null;

    const resolved_adapters = adapter.resolveAdapters(a, env.io, host_root, cfg_enabled, cli_adapters_opt) catch |err| switch (err) {
        error.UnknownAdapter => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter id in --adapters or .metafs.json", false, "supported adapters: cpp, rust, zig"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to resolve adapters", false, ""),
    };
    defer adapter.deinitAdapterIds(a, resolved_adapters);

    const adapters_json = exec_env.encodeAdaptersJson(a, resolved_adapters) catch return .general_error;
    defer a.free(adapters_json);

    const excludes_json = exec_env.encodeStringListJson(a, args.excludes.slice()) catch return .general_error;
    defer a.free(excludes_json);

    const repo_id = store.computeRepoId(host_root);
    const raw_ws_root = if (args.ws_root) |ws|
        a.dupe(u8, ws) catch return .general_error
    else blk: {
        const rd = store.repoDir(a, h.home, &repo_id) catch return .general_error;
        defer a.free(rd);
        break :blk Dir.path.join(a, &.{ rd, "nodes" }) catch return .general_error;
    };
    defer a.free(raw_ws_root);

    const proposed_ws_root = resolveProposedPathCanonical(a, env.io, env.cwd, raw_ws_root) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_WS_ROOT", "failed to resolve --ws-root path", false, "check --ws-root path");
    };
    defer a.free(proposed_ws_root);
    if (isPathSameOrInside(proposed_ws_root, host_root)) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_WS_ROOT", "ws_root must not be equal to or inside the source repository", false, "choose a --ws-root outside the repository directory");
    }

    Dir.cwd().createDirPath(env.io, raw_ws_root) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create ws_root directory", false, "check permissions or --ws-root path");
    };
    const ws_root = realPathOwned(a, env.io, raw_ws_root) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve ws_root path", false, "");
    };
    defer a.free(ws_root);
    if (isPathSameOrInside(ws_root, host_root)) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_WS_ROOT", "ws_root must not be equal to or inside the source repository", false, "choose a --ws-root outside the repository directory");
    }
    writeMetadataNeverIndex(a, env.io, ws_root);

    const backend = cow.nativeBackend();
    const probe = backend.probeSameFs(host_root, ws_root) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "FS_PROBE_FAILED", "failed to probe filesystem capabilities", false, "");
    };
    var cross_fs_copy = false;
    if (!probe.same_fs) {
        if (!args.allow_cross_fs_copy) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "EXDEV_CROSS_FS", "METAFS_HOME/ws_root and repository are on different filesystems", false, "pass --ws-root <same-fs-dir> on the same volume as the repository, or --allow-cross-fs-copy to opt into full copy fallback");
        }
        cross_fs_copy = true;
    }

    const effective_cow_cap: core.CowCapability = if (cross_fs_copy) .copy_fallback else probe.cow_capability;
    const fs_type = fsTypeFromProbe(probe);
    const host_node_id = store.generateId(a, "n_host", env.io) catch return .general_error;
    defer a.free(host_node_id);
    const now = nowMs(env.io);

    h.db.beginImmediate() catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to start database transaction", true, "retry");
    };
    errdefer h.db.rollback();

    store.insertRepo(&h.db, .{
        .repo_id = &repo_id,
        .host_root_path = host_root,
        .git_dir_path = git_dir,
        .ws_root_path = ws_root,
        .fs_type = fs_type,
        .cow_capability = effective_cow_cap,
        .default_adapters_json = adapters_json,
        .default_excludes_json = excludes_json,
        .created_at_ms = now,
        .updated_at_ms = now,
    }) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_INSERT_FAILED", "failed to insert repo record", false, "");
    };

    store.insertNode(&h.db, .{
        .node_id = host_node_id,
        .repo_id = &repo_id,
        .name = "host_root",
        .node_kind = .host_root,
        .parent_node_id = null,
        .origin_checkpoint_id = null,
        .depth = 0,
        .state = .ready,
        .backend_used = .host_direct,
        .work_path = host_root,
        .ephemeral_root_path = null,
        .index_path = null,
        .base_commit_sha = null,
        .host_head_sha = if (info.head_sha) |*s| s[0..] else null,
        .public_base_sha = if (info.head_sha) |*s| s[0..] else null,
        .host_dirty_state = info.host_dirty_state,
        .active_checkpoint_id = null,
        .created_at_ms = now,
        .updated_at_ms = now,
        .pruned_at_ms = null,
    }) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_INSERT_FAILED", "failed to insert host_root node", false, "");
    };

    h.db.commit() catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit init transaction", true, "retry");
    };

    var warnings: std.ArrayList([]const u8) = .empty;
    defer warnings.deinit(a);
    if (cross_fs_copy) {
        warnings.append(a, "cross-fs copy fallback enabled: ws_root is on a different volume than repository; workspaces will use full copy instead of CoW") catch {};
    } else if (effective_cow_cap == .copy_fallback) {
        warnings.append(a, "copy_fallback active: filesystem does not support native block-level CoW") catch {};
    }

    const data: InitData = .{
        .repo_id = &repo_id,
        .host_root_path = host_root,
        .git_dir_path = git_dir,
        .ws_root_path = ws_root,
        .fs_type = fs_type.dbName(),
        .cow_capability = effective_cow_cap.dbName(),
        .default_adapters = resolved_adapters,
        .default_excludes = args.excludes.slice(),
        .already_initialized = false,
    };
    if (env.json) {
        json_mod.writeOk(env.stdout, t_cmd, data, warnings.items) catch return .general_error;
    } else {
        env.stdout.print("initialized: repo_id={s} ws_root={s} fs={s} cow={s} adapters={s}\n", .{
            data.repo_id, data.ws_root_path, data.fs_type, data.cow_capability, adapters_json,
        }) catch return .general_error;
        for (warnings.items) |w| {
            env.stderr.print("warning: {s}\n", .{w}) catch {};
        }
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: create
// ---------------------------------------------------------------------------

const CreateData = struct {
    node_id: []const u8,
    name: []const u8,
    parent_node_id: []const u8,
    depth: i64,
    state: []const u8,
    backend_used: []const u8,
    work_path: []const u8,
    base_commit_sha: []const u8,
    host_head_sha: ?[]const u8,
    public_base_sha: ?[]const u8,
    host_dirty_state: []const u8,
    used_method_b: bool,
    seed_files_count: usize,
    adapters: []const []const u8,
    rust_warm_seeded: bool,
    bindings: bindings_cli.BindingsJsonView,
    duration_ms: i64,
};

fn checkMinFreeDiskSpace(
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

pub fn cmdCreate(env: ExecEnv, args: args_mod.CreateArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "create";
    const t_start = nowMs(env.io);

    if (!validateWorkspaceName(args.name)) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_NAME", "workspace name must be 1-128 chars with no path separators", false, "choose a simple name like agent-1");
    }

    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    // Determine source directory.
    const src_path = if (args.from) |f|
        realPathOwned(a, env.io, f) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_FROM", "--from path does not exist", false, "");
        }
    else
        a.dupe(u8, ctx.repo.host_root_path) catch return .general_error;
    defer a.free(src_path);

    const canon_ws_root_check = realPathOwned(a, env.io, ctx.repo.ws_root_path) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve ws_root path", false, "");
    };
    defer a.free(canon_ws_root_check);
    if (isPathSameOrInside(canon_ws_root_check, src_path)) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_FROM", "--from source directory must not contain ws_root", false, "choose a --from directory outside ws_root");
    }

    const backend = cow.nativeBackend();
    const probe = backend.probeSameFs(src_path, ctx.repo.ws_root_path) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "FS_PROBE_FAILED", "failed to probe filesystem", false, "");
    };
    const cross_fs_copy = !probe.same_fs;
    if (cross_fs_copy and !args.allow_cross_fs_copy) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "EXDEV_CROSS_FS", "source and ws_root are on different filesystems", false, "pass --ws-root on the same volume during init, or --allow-cross-fs-copy to opt into full copy fallback");
    }
    const clone_backend = if (cross_fs_copy) cow.CopyFallbackBackend.backend() else backend;
    const initial_backend_used: core.BackendUsed = if (cross_fs_copy) .copy_fallback else switch (probe.cow_capability) {
        .apfs_clonefile => .apfs_clonefile,
        .linux_ficlone => .linux_ficlone,
        .linux_btrfs_subvol => .linux_btrfs_subvol,
        .copy_fallback => .copy_fallback,
    };

    var policy = loadComposedPolicy(a, env.io, ctx.repo.host_root_path, ctx.repo.default_adapters_json, ctx.repo.default_excludes_json, args.config_path, args.excludes.slice()) catch |err| switch (err) {
        error.FileNotFound => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "CONFIG_NOT_FOUND", "--config file does not exist", false, "pass a valid --config <path>"),
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json configuration", false, "fix syntax or unknown fields in config JSON"),
        error.UnknownAdapter => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter id configured for repository", false, "supported adapters: cpp, rust, zig"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "POLICY_LOAD_FAILED", "failed to load repository policy", false, ""),
    };
    defer policy.deinit(a);

    const cfg_val = policy.cfgValue();
    if (cfg_val.bindings) |*bcfg| {
        core.validateBindingsConfig(bcfg) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid bindings configuration in .metafs.json", false, "check bindings port_pool, ports, dirs, shared, and env templates");
        };
    }
    if (checkMinFreeDiskSpace(env, t_cmd, canon_ws_root_check, cfg_val.min_free_disk_mb)) |code| return code;

    const host_head_sha = git.readHeadSha(a, env.io, ctx.repo.host_root_path, ctx.repo.git_dir_path, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_DISCOVER_FAILED", "failed to inspect host git HEAD", false, "");
    };

    const use_custom_from = args.from != null and !std.mem.eql(u8, src_path, ctx.repo.host_root_path);

    // Reconcile ephemeral rules against tracked files BEFORE cloning or writing DB state.
    {
        var tracked_opt: ?[][]u8 = null;
        defer if (tracked_opt) |t| git.freeStringSlice(a, t);
        if (!use_custom_from) {
            tracked_opt = git.listTrackedFiles(a, env.io, src_path, ctx.repo.git_dir_path, env.environ_map) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to list tracked files", false, "");
            };
        } else if (host_head_sha) |hsha| {
            tracked_opt = git.listTreeFiles(a, env.io, ctx.repo.git_dir_path, &hsha, env.environ_map) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to list tracked tree files", false, "");
            };
        }
        if (tracked_opt) |tracked| {
            var conflict_msg: ?[]u8 = null;
            defer if (conflict_msg) |m| a.free(m);
            reconcilePolicyWithTrackedFiles(a, &policy, tracked, &conflict_msg) catch |err| switch (err) {
                error.TrackedPathExcluded => return json_mod.emitError(
                    env.stdout,
                    env.stderr,
                    env.json,
                    .usage_or_config,
                    t_cmd,
                    "TRACKED_PATH_EXCLUDED",
                    conflict_msg orelse "explicit exclude rule collides with a git-tracked file",
                    false,
                    "remove the conflicting exclude rule from init --exclude, config ephemeral_exclude, or create --exclude",
                ),
                else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to reconcile policy with tracked files", false, ""),
            };
        }
    }

    // Pre-clone nested `.git` check skipping policy-excluded and git-ignored directories.
    {
        var ignored_dirs_opt: ?[][]u8 = null;
        defer if (ignored_dirs_opt) |list| git.freeStringSlice(a, list);
        var skip_exact: std.ArrayList([]const u8) = .empty;
        defer skip_exact.deinit(a);
        if (!use_custom_from) {
            ignored_dirs_opt = git.listIgnoredDirs(a, env.io, src_path, ctx.repo.git_dir_path, env.environ_map) catch null;
            if (ignored_dirs_opt) |list| {
                for (list) |d| skip_exact.append(a, d) catch {};
            }
        }
        const pre_compiled: core.CompiledPolicy = .{ .rules = policy.rules };
        const skip_ctx: PolicySkipCtx = .{ .compiled = &pre_compiled };
        const nested_git = git.detectNestedGitDirsFiltered(a, env.io, src_path, skipDirByPolicy, &skip_ctx, skip_exact.items) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "NESTED_GIT_SCAN_FAILED", "failed to scan source directory for nested .git entries", false, "");
        };
        defer git.freeNestedGitDirs(a, nested_git);
        if (nested_git.len > 0) {
            const msg = formatNestedGitHint(a, nested_git) catch null;
            defer if (msg) |m| a.free(m);
            return json_mod.emitError(
                env.stdout,
                env.stderr,
                env.json,
                .git_conflict,
                t_cmd,
                "NESTED_GIT_UNSUPPORTED",
                msg orelse "nested .git directory detected inside workspace (submodules or embedded repos are unsupported)",
                false,
                "remove or pass --exclude <dir> for nested .git directories before creating a workspace",
            );
        }
    }

    const host_node_opt = store.getNodeByName(a, &ctx.db, ctx.repo.repo_id, "host_root", false) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to load host_root node", false, "");
    };
    var host_node = host_node_opt orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_HOST_ROOT", "host_root node missing", false, "re-initialize repository");
    };
    defer host_node.deinit(a);

    const node_id = store.generateId(a, "n", env.io) catch return .general_error;
    defer a.free(node_id);
    const op_id = store.generateId(a, "op", env.io) catch return .general_error;
    defer a.free(op_id);
    const ckpt_id = store.generateId(a, "ckpt", env.io) catch return .general_error;
    defer a.free(ckpt_id);

    const node_dir = Dir.path.join(a, &.{ ctx.repo.ws_root_path, node_id }) catch return .general_error;
    defer a.free(node_dir);
    const work_path = Dir.path.join(a, &.{ node_dir, "work" }) catch return .general_error;
    defer a.free(work_path);
    const index_path = Dir.path.join(a, &.{ node_dir, "index" }) catch return .general_error;
    defer a.free(index_path);

    var nlock = store.NodeLock.acquire(env.io, ctx.locks_dir, node_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire node lock", true, "retry");
    };
    defer nlock.release();

    const base_ref = git.formatHiddenBaseRef(a, node_id) catch return .general_error;
    defer a.free(base_ref);

    // Reserve node name + slot + pending journal entry (with full recovery payload) in a short BEGIN IMMEDIATE tx.
    var allocated_slot: i64 = 0;
    {
        ctx.db.beginImmediate() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin transaction", true, "retry");
        };
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        if (store.getNodeByName(a, &ctx.db, ctx.repo.repo_id, args.name, false) catch null) |dup_val| {
            var dup = dup_val;
            dup.deinit(a);
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NAME_CONFLICT", "an active workspace with this name already exists", false, "choose another name or remove the existing workspace");
        }

        allocated_slot = store.allocateSmallestFreeSlot(&ctx.db, ctx.repo.repo_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to allocate workspace slot", true, "retry");
        };

        const now = nowMs(env.io);
        store.insertNode(&ctx.db, .{
            .node_id = node_id,
            .repo_id = ctx.repo.repo_id,
            .name = args.name,
            .node_kind = .workspace,
            .parent_node_id = host_node.node_id,
            .origin_checkpoint_id = null,
            .depth = 1,
            .state = .creating,
            .backend_used = initial_backend_used,
            .work_path = work_path,
            .index_path = index_path,
            .created_at_ms = now,
            .updated_at_ms = now,
            .slot = allocated_slot,
        }) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NAME_CONFLICT", "failed to reserve workspace node", false, "retry with a unique name");
        };

        const op_payload = serializeOpPayload(a, .{
            .seq = 0,
            .git_ref = base_ref,
            .expected_old_sha = &git.zero_sha,
        }) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to serialize op payload", false, "");
        defer a.free(op_payload);

        store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, node_id, .create, "clone_tree", op_payload, currentPid(), now) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to record op_journal", true, "retry");
        };

        ctx.db.commit() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit create reservation", true, "retry");
        };
        committed = true;
    }

    // Track failure cleanup outside SQLite write lock (including orphan base ref deletion).
    var finalized = false;
    var base_ref_sha_written: ?[40]u8 = null;
    defer if (!finalized) {
        var ref_cleanup_failed = false;
        if (base_ref_sha_written) |bsha| {
            git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, base_ref, bsha, env.environ_map) catch {
                var check = git.runBareGit(a, env.io, ctx.repo.git_dir_path, &.{ "rev-parse", "--verify", "-q", base_ref }, true, env.environ_map) catch null;
                if (check) |*r| {
                    defer r.deinit(a);
                    if (r.exit_code != 1) ref_cleanup_failed = true;
                } else {
                    ref_cleanup_failed = true;
                }
            };
        }
        const fail_ts = nowMs(env.io);
        store.transitionNodeState(&ctx.db, node_id, .creating, .corrupted, null, fail_ts) catch {};
        store.finishOp(
            &ctx.db,
            op_id,
            if (ref_cleanup_failed) .needs_doctor else .aborted,
            if (ref_cleanup_failed) "create failed; orphan base ref cleanup failed" else "create failed",
            fail_ts,
        ) catch {};
        cleanupPartialNodeDir(a, ctx.repo.ws_root_path, node_id);
        bindings_cli.cleanupRuntimeNodeDir(a, env.io, ctx.metafs_home, ctx.repo.repo_id, node_id);
    };

    Dir.cwd().createDirPath(env.io, node_dir) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create node directory", false, "");
    };
    writeMetadataNeverIndex(a, env.io, node_dir);

    const compiled: core.CompiledPolicy = .{ .rules = policy.rules };
    const report = clone_backend.cloneTree(a, src_path, work_path, &compiled) catch |err| switch (err) {
        error.CrossDeviceExdev => return json_mod.emitError(env.stdout, env.stderr, env.json, .env_missing, t_cmd, "EXDEV_CROSS_FS", "cross-device clone failed (EXDEV)", false, "use --ws-root on the same volume or pass --allow-cross-fs-copy"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to clone workspace tree", false, ""),
    };

    const git_env = makeGitEnv(ctx.repo.git_dir_path, work_path, index_path, env.environ_map, policy.ephemeral_patterns);
    const freeze = git.freezeBaseWithOptions(
        a,
        env.io,
        git_env,
        node_id,
        src_path,
        host_head_sha,
        copyIndexViaCow,
        .{ .allow_method_b = !use_custom_from },
    ) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "FREEZE_BASE_FAILED", "failed to freeze baseline commit B0", false, "");
    };
    base_ref_sha_written = freeze.base_commit_sha;

    if (serializeOpPayload(a, .{
        .seq = 0,
        .git_ref = base_ref,
        .expected_old_sha = &git.zero_sha,
        .proposed_sha = &freeze.base_commit_sha,
    })) |frozen_payload| {
        defer a.free(frozen_payload);
        store.updateOpStep(&ctx.db, op_id, "base_frozen", frozen_payload, nowMs(env.io)) catch {};
    } else |_| {}

    if (freeze.has_gitlink) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "SUBMODULE_GITLINK_UNSUPPORTED", "gitlink (160000 submodule) detected in index; unsupported in M1", false, "use a repository without submodules in M1");
    }

    const seed_entries = git.scanIgnoredSeeds(a, env.io, git_env, policy.seed_include, policy.ephemeral_patterns) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "SEED_SCAN_FAILED", "failed to scan ignored seed entries", false, "");
    };
    defer git.freeSeedEntries(a, seed_entries);

    const seed_inputs = convertSeedInputs(a, seed_entries, .host_ignored) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to convert seed entries", false, "");
    defer a.free(seed_inputs);

    var create_warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (create_warnings.items) |w| a.free(w);
        create_warnings.deinit(a);
    }
    for (policy.warnings.items) |pw| {
        if (a.dupe(u8, pw)) |w| {
            create_warnings.append(a, w) catch a.free(w);
        } else |_| {}
    }
    if (cross_fs_copy) {
        if (a.dupe(u8, "cross-fs copy fallback used: source and ws_root are on different filesystems")) |w| {
            create_warnings.append(a, w) catch a.free(w);
        } else |_| {}
    } else if (report.backend == .copy_fallback) {
        if (a.dupe(u8, "copy_fallback used")) |w| {
            create_warnings.append(a, w) catch a.free(w);
        } else |_| {}
    }

    // Opt-in Rust warm_target_cow seeding keyed by v2 manifest (b0_tree_sha, Cargo.lock, rustc -vV, profile, target, features, rustflags).
    var rust_warm_seeded = false;
    if (isAdapterEnabled(policy.enabled_adapters, "rust") and cfg_val.adapters.rust.warm_target_cow) {
        if (!hasActiveEphemeralRule(policy.rules, "target")) {
            if (a.dupe(u8, "rust warm_target_cow skipped: target/ contains tracked files")) |w| {
                create_warnings.append(a, w) catch a.free(w);
            } else |_| {}
        } else if (git.resolveTreeSha(a, env.io, ctx.repo.git_dir_path, freeze.base_commit_sha, env.environ_map) catch null) |b0_tree_sha| {
            const cargo_lock_path = Dir.path.join(a, &.{ work_path, "Cargo.lock" }) catch null;
            defer if (cargo_lock_path) |p| a.free(p);
            const cargo_lock_bytes: ?[]u8 = if (cargo_lock_path) |p|
                Dir.cwd().readFileAlloc(env.io, p, a, .limited(16 * 1024 * 1024)) catch null
            else
                null;
            defer if (cargo_lock_bytes) |b| a.free(b);

            const rustc_vv_owned = exec_env.probeRustcVerboseVersion(a, env.io, env.environ_map);
            defer if (rustc_vv_owned) |v| a.free(v);
            const rustc_vv: []const u8 = rustc_vv_owned orelse "unknown";

            const effective_rustflags_owned = adapter.extractEffectiveRustflags(a, env.environ_map) catch null;
            defer if (effective_rustflags_owned) |rf| a.free(rf);
            const effective_rustflags: []const u8 = effective_rustflags_owned orelse "";

            const warm_profile = cfg_val.adapters.rust.warm_profile;
            const warm_target_triple = cfg_val.adapters.rust.warm_target;
            const warm_features = cfg_val.adapters.rust.warm_features;

            const warm_key = adapter.computeRustWarmKeyV2(.{
                .b0_tree_sha = &b0_tree_sha,
                .cargo_lock_bytes = cargo_lock_bytes,
                .rustc_vv = rustc_vv,
                .profile = warm_profile,
                .target_triple = warm_target_triple,
                .features = warm_features,
                .effective_rustflags = effective_rustflags,
            });
            const warm_dir = Dir.path.join(a, &.{ ctx.metafs_home, "cache", "rust-warm-target", &warm_key }) catch null;
            defer if (warm_dir) |p| a.free(p);
            const warm_target = if (warm_dir) |wd| Dir.path.join(a, &.{ wd, "target" }) catch null else null;
            defer if (warm_target) |p| a.free(p);
            const warm_manifest_path = if (warm_dir) |wd| Dir.path.join(a, &.{ wd, "manifest.json" }) catch null else null;
            defer if (warm_manifest_path) |p| a.free(p);

            const manifest_ok = blk: {
                const mp = warm_manifest_path orelse break :blk false;
                const mbytes = Dir.cwd().readFileAlloc(env.io, mp, a, .limited(1024 * 1024)) catch break :blk false;
                defer a.free(mbytes);
                var mparsed = std.json.parseFromSlice(exec_env.WarmManifest, a, mbytes, .{
                    .ignore_unknown_fields = true,
                    .allocate = .alloc_always,
                }) catch break :blk false;
                defer mparsed.deinit();
                const m = mparsed.value;
                break :blk m.schema_version == 2 and
                    std.mem.eql(u8, m.provenance, exec_env.warm_provenance) and
                    std.mem.eql(u8, m.warm_key, &warm_key) and
                    std.mem.eql(u8, m.b0_tree_sha, &b0_tree_sha) and
                    std.mem.eql(u8, m.profile, warm_profile) and
                    optStrEql(m.target_triple, warm_target_triple) and
                    std.mem.eql(u8, m.features, warm_features);
            };

            if (warm_target) |wt| {
                const st_opt = Dir.cwd().statFile(env.io, wt, .{ .follow_symlinks = false }) catch null;
                if (manifest_ok and st_opt != null and st_opt.?.kind == .directory) {
                    const dst_target = Dir.path.join(a, &.{ work_path, "target" }) catch null;
                    defer if (dst_target) |p| a.free(p);
                    if (dst_target) |dt| {
                        const empty_pol: core.CompiledPolicy = .{};
                        if (backend.cloneTree(a, wt, dt, &empty_pol)) |_| {
                            stripIncrementalDirsUnderAbsPath(a, env.io, work_path, "target");
                            rust_warm_seeded = true;
                            setPolicySeedMode(policy.policy_entries, "target", .cow_from_warm_base);
                            // Refresh mtimes of files differing from public_base_sha so Cargo never treats warm artifacts as newer.
                            const pub_opt: ?[]const u8 = if (git.isZeroSha(freeze.public_base_sha)) null else freeze.public_base_sha[0..];
                            if (pub_opt) |pub_sha| {
                                if (!std.mem.eql(u8, pub_sha, &freeze.base_commit_sha)) {
                                    var mtime_scan = scanMaxArtifactMtimeNs(a, env.io, work_path, &.{"target/"});
                                    defer mtime_scan.deinit(a);
                                    const now_ns: i128 = @as(i128, nowMs(env.io)) * 1_000_000;
                                    const bump_ns: i128 = if (mtime_scan.max_mtime_ns) |mx|
                                        @max(now_ns, mx + 1_000_000_000)
                                    else
                                        now_ns;
                                    var dt_res = git.runBareGit(a, env.io, ctx.repo.git_dir_path, &.{ "diff-tree", "-r", "--name-only", "-z", pub_sha, &b0_tree_sha }, true, env.environ_map) catch null;
                                    if (dt_res) |*dr| {
                                        defer dr.deinit(a);
                                        if (dr.exit_code == 0) {
                                            if (Dir.cwd().openDir(env.io, work_path, .{ .follow_symlinks = false })) |wdir_val| {
                                                var wdir = wdir_val;
                                                defer wdir.close(env.io);
                                                var it = std.mem.splitScalar(u8, dr.stdout, 0);
                                                while (it.next()) |rel| {
                                                    if (rel.len > 0) refreshFileMtimeNoFollow(env.io, wdir, rel, bump_ns);
                                                }
                                            } else |_| {}
                                        }
                                    }
                                }
                            }
                        } else |err| {
                            setPolicySeedMode(policy.policy_entries, "target", .empty);
                            if (std.fmt.allocPrint(a, "rust warm_target_cow clone failed: {s}", .{@errorName(err)})) |w| {
                                create_warnings.append(a, w) catch a.free(w);
                            } else |_| {}
                        }
                    }
                } else {
                    setPolicySeedMode(policy.policy_entries, "target", .empty);
                    const reason = if (!manifest_ok and st_opt != null) "manifest missing or mismatched" else "cache miss";
                    if (std.fmt.allocPrint(a, "rust warm_target_cow {s} for key {s}", .{ reason, warm_key[0..12] })) |w| {
                        create_warnings.append(a, w) catch a.free(w);
                    } else |_| {}
                }
            }
        } else {
            setPolicySeedMode(policy.policy_entries, "target", .empty);
            if (a.dupe(u8, "rust warm_target_cow skipped: failed to resolve B0 tree SHA")) |w| {
                create_warnings.append(a, w) catch a.free(w);
            } else |_| {}
        }
    }

    const runtime_root = store.repoRuntimeRoot(a, ctx.metafs_home, ctx.repo.repo_id) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to compute runtime root", false, "");
    defer a.free(runtime_root);
    const runtime_dir = store.nodeRuntimeDir(a, ctx.metafs_home, ctx.repo.repo_id, node_id) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to compute runtime dir", false, "");
    defer a.free(runtime_dir);
    const bindings_file = store.nodeBindingsJsonPath(a, ctx.metafs_home, ctx.repo.repo_id, node_id) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to compute bindings.json path", false, "");
    defer a.free(bindings_file);
    const env_file = store.nodeBindingsEnvPath(a, ctx.metafs_home, ctx.repo.repo_id, node_id) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to compute bindings.env path", false, "");
    defer a.free(env_file);

    const bindings_spec_eff: core.BindingsConfig = cfg_val.bindings orelse .{};
    var norm_shared = bindings_cli.normalizeSharedBindings(a, env.io, ctx.repo.host_root_path, &bindings_spec_eff) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "BINDINGS_FAILED", "failed to normalize shared binding paths", false, "");
    };
    defer norm_shared.deinit(a);
    for (norm_shared.warnings) |sw| {
        if (a.dupe(u8, sw)) |w| {
            create_warnings.append(a, w) catch a.free(w);
        } else |_| {}
    }

    var eval_bindings = core.evaluateBindings(a, &bindings_spec_eff, .{
        .slot = allocated_slot,
        .ws_name = args.name,
        .node_id = node_id,
        .work_dir = work_path,
        .runtime_dir = runtime_dir,
        .bindings_file = bindings_file,
        .env_file = env_file,
        .resolved_shared = norm_shared.items,
    }) catch |err| switch (err) {
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid bindings configuration for allocated slot", false, "adjust bindings port_pool base/stride"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to evaluate bindings", false, ""),
    };
    defer eval_bindings.deinit(a);
    for (eval_bindings.warnings) |bw| {
        if (a.dupe(u8, bw)) |w| {
            create_warnings.append(a, w) catch a.free(w);
        } else |_| {}
    }

    var mat_bindings = bindings_cli.materializeRuntimeBindings(a, env.io, runtime_root, &eval_bindings.frozen) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "BINDINGS_MATERIALIZE_FAILED", "failed to materialize runtime bindings", false, "");
    };
    defer mat_bindings.deinit(a);
    for (mat_bindings.warnings) |mw| {
        if (a.dupe(u8, mw)) |w| {
            create_warnings.append(a, w) catch a.free(w);
        } else |_| {}
    }

    const node_eff_cfg_json = exec_env.encodeNodeEffectiveConfig(a, .{
        .schema_version = 1,
        .git_shim = cfg_val.git_shim,
        .adapters = policy.enabled_adapters,
        .rust = cfg_val.adapters.rust,
        .build = cfg_val.build,
        .seed_include = cfg_val.paths.seed_include,
        .ephemeral_exclude = cfg_val.paths.ephemeral_exclude,
        .bindings_spec = cfg_val.bindings,
        .bindings_frozen = eval_bindings.frozen,
    }) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to serialize node effective config", false, "");
    defer a.free(node_eff_cfg_json);

    // Map zero_sha (unborn empty repo) to SQL NULL.
    const host_head_opt: ?[]const u8 = if (git.isZeroSha(freeze.host_head_sha)) null else freeze.host_head_sha[0..];
    const public_base_opt: ?[]const u8 = if (git.isZeroSha(freeze.public_base_sha)) null else freeze.public_base_sha[0..];

    {
        const now = nowMs(env.io);
        ctx.db.beginImmediate() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to commit ready state", true, "retry");
        };
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        store.insertCheckpoint(&ctx.db, .{
            .checkpoint_id = ckpt_id,
            .node_id = node_id,
            .seq = 0,
            .kind = .base,
            .git_commit_sha = &freeze.base_commit_sha,
            .git_ref = base_ref,
            .parent_checkpoint_id = null,
            .message = "base",
            .files_changed = 0,
            .pinned_for_fork = 0,
            .created_at_ms = now,
        }) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_INSERT_FAILED", "failed to insert base checkpoint", false, "");
        };
        store.upsertNodeGitRef(&ctx.db, .{
            .ref_name = base_ref,
            .node_id = node_id,
            .ref_kind = .base,
            .tip_checkpoint_id = ckpt_id,
            .tip_commit_sha = &freeze.base_commit_sha,
            .created_at_ms = now,
            .updated_at_ms = now,
        }) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_INSERT_FAILED", "failed to insert base node_git_ref", false, "");
        };
        store.putPolicyEntries(&ctx.db, node_id, policy.policy_entries) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_INSERT_FAILED", "failed to save policy map", false, "");
        };
        store.putSeedEntries(&ctx.db, node_id, seed_inputs) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_INSERT_FAILED", "failed to save seed entries", false, "");
        };
        store.updateNodeReady(
            &ctx.db,
            node_id,
            &freeze.base_commit_sha,
            host_head_opt,
            public_base_opt,
            freeze.host_dirty_state,
            ckpt_id,
            now,
        ) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "STATE_CONFLICT", "failed to transition node to ready", false, "");
        };
        if (report.backend != initial_backend_used) {
            store.updateNodeBackendUsed(&ctx.db, node_id, report.backend, now) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_UPDATE_FAILED", "failed to persist runtime backend_used", false, "");
            };
        }
        store.updateNodeMetadata(&ctx.db, node_id, node_eff_cfg_json, now) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_UPDATE_FAILED", "failed to persist node effective config", false, "");
        };
        store.finishOp(&ctx.db, op_id, .committed, null, now) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to finalize op_journal", false, "");
        };
        ctx.db.commit() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit create transaction", true, "retry");
        };
        committed = true;
    }
    finalized = true;

    const dur = nowMs(env.io) - t_start;
    const data: CreateData = .{
        .node_id = node_id,
        .name = args.name,
        .parent_node_id = host_node.node_id,
        .depth = 1,
        .state = "ready",
        .backend_used = report.backend.dbName(),
        .work_path = work_path,
        .base_commit_sha = &freeze.base_commit_sha,
        .host_head_sha = host_head_opt,
        .public_base_sha = public_base_opt,
        .host_dirty_state = freeze.host_dirty_state.asString(),
        .used_method_b = freeze.used_method_b,
        .seed_files_count = seed_entries.len,
        .adapters = policy.enabled_adapters,
        .rust_warm_seeded = rust_warm_seeded,
        .bindings = .{ .frozen = &eval_bindings.frozen, .probes = mat_bindings.probes },
        .duration_ms = dur,
    };
    if (env.json) {
        json_mod.writeOk(env.stdout, t_cmd, data, create_warnings.items) catch return .general_error;
    } else {
        env.stdout.print("created {s} ({s}) at {s} [backend={s}, method_b={}, seeds={d}, {d}ms]\n", .{
            data.name, data.node_id, data.work_path, data.backend_used, data.used_method_b, data.seed_files_count, data.duration_ms,
        }) catch return .general_error;
        for (create_warnings.items) |w| {
            env.stderr.print("warning: {s}\n", .{w}) catch {};
        }
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: fork
// ---------------------------------------------------------------------------

const ForkData = struct {
    node_id: []const u8,
    name: []const u8,
    parent_node_id: []const u8,
    origin_checkpoint_id: []const u8,
    depth: i64,
    state: []const u8,
    backend_used: []const u8,
    work_path: []const u8,
    base_commit_sha: []const u8,
    public_base_sha: ?[]const u8,
    seed_origin: []const u8,
    seed_files_count: usize,
    copied_build_dirs: []const []const u8,
    bindings: bindings_cli.BindingsJsonView,
    duration_ms: i64,
};

pub fn cmdFork(env: ExecEnv, args: args_mod.ForkArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "fork";
    const t_start = nowMs(env.io);

    if (!validateWorkspaceName(args.child)) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_NAME", "child workspace name is invalid", false, "");
    }

    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var parent = (findNodeByRef(a, &ctx.db, ctx.repo.repo_id, args.parent, true) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to query parent node", false, "");
    }) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "parent workspace not found", false, "check `metafs list --all`");
    };
    defer parent.deinit(a);

    if (parent.node_kind == .host_root) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_PARENT", "cannot fork host_root directly; use `metafs create`", false, "run `metafs create <name>`");
    }

    const is_historical = args.at != null;
    if (!is_historical and parent.state != .ready) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "live fork requires parent in ready state", false, "pass --at <base|ckpt-N> to fork a pruned parent");
    }
    if (is_historical and parent.state != .ready and parent.state != .pruned) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "cannot fork parent in current state", false, "");
    }

    var legacy_policy_opt: ?LoadedPolicy = null;
    defer if (legacy_policy_opt) |*lp| lp.deinit(a);
    var parent_pol_rows_opt: ?[]store.PolicyEntryRecord = null;
    defer if (parent_pol_rows_opt) |rows| store.freeRecords(store.PolicyEntryRecord, a, rows);
    var inherited_patterns: std.ArrayList([]u8) = .empty;
    defer {
        for (inherited_patterns.items) |p| a.free(p);
        inherited_patterns.deinit(a);
    }
    var inherited_rules: std.ArrayList(core.PolicyRule) = .empty;
    defer inherited_rules.deinit(a);
    var inherited_entries: std.ArrayList(store.PolicyEntryInput) = .empty;
    defer inherited_entries.deinit(a);

    const parsed_parent_meta = exec_env.decodeNodeEffectiveConfig(a, parent.metadata_json) catch null;
    defer if (parsed_parent_meta) |*pm| {
        var mut = pm.*;
        mut.deinit();
    };
    const active_rules: []const core.PolicyRule = if (parsed_parent_meta != null) blk: {
        const rows = store.listPolicyEntries(a, &ctx.db, parent.node_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to load parent policy entries", false, "");
        };
        parent_pol_rows_opt = rows;
        for (rows) |row| {
            const pat = if (row.entry_kind == .dir and !std.mem.endsWith(u8, row.rel_path, "/"))
                std.fmt.allocPrint(a, "{s}/", .{row.rel_path}) catch return .general_error
            else
                a.dupe(u8, row.rel_path) catch return .general_error;
            inherited_patterns.append(a, pat) catch {
                a.free(pat);
                return .general_error;
            };
            // Always reset `seed_mode = .empty` on ephemeral rules so `--copy-build-cache`
            // is never implicitly inherited by ordinary descendants.
            const eff_seed_mode: core.SeedMode = if (row.policy == .ephemeral) .empty else row.seed_mode;
            inherited_rules.append(a, .{
                .rel_pattern = pat,
                .policy = row.policy,
                .source_rule = row.source_rule,
                .placement = row.placement,
                .seed_mode = eff_seed_mode,
            }) catch return .general_error;
            inherited_entries.append(a, .{
                .rel_path = row.rel_path,
                .entry_kind = row.entry_kind,
                .policy = row.policy,
                .placement = row.placement,
                .seed_mode = eff_seed_mode,
                .source_rule = row.source_rule,
            }) catch return .general_error;
        }
        break :blk inherited_rules.items;
    } else blk: {
        const lp = loadComposedPolicy(a, env.io, ctx.repo.host_root_path, ctx.repo.default_adapters_json, ctx.repo.default_excludes_json, null, &.{}) catch |err| switch (err) {
            error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid .metafs.json configuration", false, ""),
            error.UnknownAdapter => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "UNKNOWN_ADAPTER", "unknown adapter id configured for repository", false, ""),
            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "POLICY_LOAD_FAILED", "failed to load repository policy", false, ""),
        };
        legacy_policy_opt = lp;
        break :blk legacy_policy_opt.?.rules;
    };
    const child_policy_entries_raw: []store.PolicyEntryInput = if (parsed_parent_meta != null)
        inherited_entries.items
    else
        legacy_policy_opt.?.policy_entries;

    const child_bindings_spec_opt: ?core.BindingsConfig = if (parsed_parent_meta) |pm|
        pm.value.bindings_spec
    else
        legacy_policy_opt.?.cfgValue().bindings;
    if (child_bindings_spec_opt) |*bcfg| {
        core.validateBindingsConfig(bcfg) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid bindings configuration", false, "check bindings port_pool, ports, dirs, shared, and env templates");
        };
    }

    var parent_eph_pats: std.ArrayList([]const u8) = .empty;
    defer parent_eph_pats.deinit(a);
    var needs_cow_from_parent_rule = false;
    for (active_rules) |r| {
        if (r.policy == .ephemeral) {
            parent_eph_pats.append(a, r.rel_pattern) catch return .general_error;
            if (r.seed_mode == .cow_from_parent) needs_cow_from_parent_rule = true;
        }
    }

    const canon_ws_root = realPathOwned(a, env.io, ctx.repo.ws_root_path) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve ws_root path", false, "");
    };
    defer a.free(canon_ws_root);
    const min_free_disk_mb: u64 = blk: {
        if (legacy_policy_opt) |lp| break :blk lp.cfgValue().min_free_disk_mb;
        var host_cfg_opt = exec_env.loadMetafsConfig(a, env.io, ctx.repo.host_root_path, null) catch null;
        defer if (host_cfg_opt) |*p| p.deinit();
        break :blk if (host_cfg_opt) |p| p.value.min_free_disk_mb else (core.MetafsConfig{}).min_free_disk_mb;
    };
    if (checkMinFreeDiskSpace(env, t_cmd, canon_ws_root, min_free_disk_mb)) |code| return code;

    const child_id = store.generateId(a, "n", env.io) catch return .general_error;
    defer a.free(child_id);
    const op_id = store.generateId(a, "op", env.io) catch return .general_error;
    defer a.free(op_id);
    const child_ckpt_id = store.generateId(a, "ckpt", env.io) catch return .general_error;
    defer a.free(child_ckpt_id);

    const child_dir = Dir.path.join(a, &.{ ctx.repo.ws_root_path, child_id }) catch return .general_error;
    defer a.free(child_dir);
    const child_work = Dir.path.join(a, &.{ child_dir, "work" }) catch return .general_error;
    defer a.free(child_work);
    const child_index = Dir.path.join(a, &.{ child_dir, "index" }) catch return .general_error;
    defer a.free(child_index);

    // Lock parent across live auto-checkpoint + clone (or historical seed resolution).
    var parent_lock = store.NodeLock.acquire(env.io, ctx.locks_dir, parent.node_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to lock parent node", true, "retry");
    };
    defer parent_lock.release();

    // Re-read parent inside lock so a concurrent prune cannot bypass state validation.
    {
        const reloaded = (store.getNodeById(a, &ctx.db, parent.node_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to reload parent node", false, "");
        }) orelse {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "parent workspace was removed concurrently", false, "");
        };
        parent.deinit(a);
        parent = reloaded;
        if (!is_historical and parent.state != .ready) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "live fork requires parent in ready state", false, "pass --at <base|ckpt-N> to fork a pruned parent");
        }
        if (is_historical and parent.state != .ready and parent.state != .pruned) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "cannot fork parent in current state", false, "");
        }
        const parent_busy = store.hasRecoverableOpForNode(&ctx.db, parent.node_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to check parent op_journal", false, "");
        };
        if (parent_busy) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "parent workspace has a pending or unreconciled operation; run metafs doctor --repair first", true, "run `metafs doctor --repair`");
        }
        // Live build-dir cloning requires exclusive access against active builds on parent (NodeLock -> BuildSlotsLock -> BEGIN IMMEDIATE).
        if (!is_historical and (args.copy_build_cache or needs_cow_from_parent_rule)) {
            var slock = store.BuildSlotsLock.acquire(env.io, ctx.locks_dir) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire build_slots lock", true, "retry");
            };
            defer slock.release();
            ctx.db.beginImmediate() catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin lease check transaction", true, "retry");
            };
            var tx_ok = false;
            defer if (!tx_ok) ctx.db.rollback();
            _ = store.reclaimDeadBuildSlots(a, &ctx.db) catch {};
            if (store.hasActiveBuildLeases(&ctx.db, parent.node_id) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to check parent build leases", false, "");
            }) {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_BUILD_LEASE", "parent workspace has active build slot leases; wait before live --copy-build-cache fork", true, "wait for running builds on parent to finish");
            }
            ctx.db.commit() catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to finalize lease check transaction", true, "retry");
            };
            tx_ok = true;
        }
    }

    // Determine origin checkpoint (live fork auto-checkpoints parent first).
    var origin_ckpt_id: []u8 = undefined;
    var origin_commit_sha: [40]u8 = undefined;
    if (is_historical) {
        const target = (resolveCheckpointSelector(a, &ctx.db, parent.node_id, args.at.?) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to query checkpoint", false, "");
        }) orelse {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "CHECKPOINT_NOT_FOUND", "requested checkpoint does not exist on parent", false, "");
        };
        var tgt = target;
        defer tgt.deinit(a);
        // Verify covering hidden Git ref AND commit object still exist so fork never pins a GC'd checkpoint.
        const covering_ref = (store.findCoveringRefForCheckpoint(a, &ctx.db, parent.node_id, tgt.checkpoint_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to resolve covering Git ref for checkpoint", false, "");
        }) orelse {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "CHECKPOINT_REF_MISSING", "target checkpoint has no covering Git ref; run metafs doctor --repair", false, "run `metafs doctor --repair`");
        };
        defer a.free(covering_ref);
        var ref_check = git.runBareGit(a, env.io, ctx.repo.git_dir_path, &.{ "rev-parse", "--verify", "-q", covering_ref }, true, env.environ_map) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to verify target checkpoint Git ref", false, "");
        };
        defer ref_check.deinit(a);
        if (ref_check.exit_code != 0) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "CHECKPOINT_REF_MISSING", "target checkpoint Git ref is missing; run metafs doctor --repair", false, "run `metafs doctor --repair`");
        }
        origin_commit_sha = git.parseShaHex(tgt.git_commit_sha) orelse {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "INVALID_SHA", "corrupt checkpoint SHA", false, "");
        };
        const commit_spec = std.fmt.allocPrint(a, "{s}^{{commit}}", .{origin_commit_sha}) catch return .general_error;
        defer a.free(commit_spec);
        var obj_check = git.runBareGit(a, env.io, ctx.repo.git_dir_path, &.{ "cat-file", "-e", commit_spec }, true, env.environ_map) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to verify target checkpoint commit object", false, "");
        };
        defer obj_check.deinit(a);
        if (obj_check.exit_code != 0) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "CHECKPOINT_REF_MISSING", "target checkpoint commit object is missing", false, "run `metafs doctor --repair`");
        }
        origin_ckpt_id = a.dupe(u8, tgt.checkpoint_id) catch return .general_error;
    } else {
        const parent_idx = parent.index_path orelse {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "parent node lacks external index", false, "");
        };
        const parent_env = makeGitEnv(ctx.repo.git_dir_path, parent.work_path, parent_idx, env.environ_map, parent_eph_pats.items);
        const active_opt = if (parent.active_checkpoint_id) |cid|
            store.getCheckpointById(a, &ctx.db, cid) catch null
        else
            store.getLatestCheckpoint(a, &ctx.db, parent.node_id) catch null;
        var active_ckpt = active_opt orelse {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "CHECKPOINT_NOT_FOUND", "parent has no active/base checkpoint", false, "");
        };
        defer active_ckpt.deinit(a);

        const next_seq = store.nextCheckpointSeq(&ctx.db, parent.node_id) catch return .general_error;
        const auto_msg = std.fmt.allocPrint(a, "metafs:auto-fork:{s}", .{args.child}) catch return .general_error;
        defer a.free(auto_msg);

        const parent_op_id = store.generateId(a, "op", env.io) catch return .general_error;
        defer a.free(parent_op_id);
        var plan = prepareHeadCheckpointTarget(a, &ctx.db, parent.node_id, active_ckpt.checkpoint_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to plan auto-checkpoint head ref", false, "");
        };
        defer plan.deinit(a);
        const pin_sha_slice: ?[]const u8 = if (plan.pin_sha) |*ps| ps[0..] else null;
        const parent_ckpt_payload = serializeOpPayload(a, .{
            .seq = next_seq,
            .git_ref = plan.head_ref,
            .expected_old_sha = &plan.expected_old_sha,
            .parent_checkpoint_id = active_ckpt.checkpoint_id,
            .pin_ref = plan.pin_ref,
            .pin_sha = pin_sha_slice,
            .pin_checkpoint_id = plan.pin_checkpoint_id,
            .message = auto_msg,
        }) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to serialize auto-checkpoint op payload", false, "");
        defer a.free(parent_ckpt_payload);

        store.beginOp(&ctx.db, parent_op_id, ctx.repo.repo_id, parent.node_id, .checkpoint, "write_ckpt", parent_ckpt_payload, currentPid(), nowMs(env.io)) catch |err| switch (err) {
            error.PendingOpExists => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "parent workspace has a pending operation; run metafs doctor --repair first", true, "retry shortly"),
            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to record parent auto-checkpoint op", true, "retry"),
        };
        var parent_op_done = false;
        var parent_ref_published = false;
        defer if (!parent_op_done) {
            const fail_status: store.OpStatus = if (parent_ref_published) .needs_doctor else .aborted;
            const fail_msg: []const u8 = if (parent_ref_published) "auto-checkpoint ref published but DB finalize failed; run doctor --repair" else "auto-checkpoint failed";
            store.finishOp(&ctx.db, parent_op_id, fail_status, fail_msg, nowMs(env.io)) catch {};
        };

        var parent_git_target = plan.gitTarget();
        parent_git_target.out_ref_published = &parent_ref_published;
        var ckpt_res = git.createCheckpointAtRef(a, env.io, parent_env, parent.node_id, parent_git_target, active_ckpt.git_commit_sha, auto_msg) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "AUTO_CHECKPOINT_FAILED", "failed to auto-checkpoint parent before fork", false, "");
        };
        defer ckpt_res.deinit(a);

        if (ckpt_res.unchanged) {
            store.finishOp(&ctx.db, parent_op_id, .committed, null, nowMs(env.io)) catch {};
            parent_op_done = true;
            origin_ckpt_id = a.dupe(u8, active_ckpt.checkpoint_id) catch return .general_error;
            origin_commit_sha = git.parseShaHex(active_ckpt.git_commit_sha) orelse {
                a.free(origin_ckpt_id);
                return .general_error;
            };
        } else {
            parent_ref_published = true;
            const now = nowMs(env.io);
            if (serializeOpPayload(a, .{
                .seq = next_seq,
                .git_ref = ckpt_res.git_ref,
                .expected_old_sha = &plan.expected_old_sha,
                .proposed_sha = &ckpt_res.commit_sha,
                .parent_checkpoint_id = active_ckpt.checkpoint_id,
                .pin_ref = plan.pin_ref,
                .pin_sha = pin_sha_slice,
                .pin_checkpoint_id = plan.pin_checkpoint_id,
                .message = auto_msg,
            })) |ref_payload| {
                defer a.free(ref_payload);
                store.updateOpStep(&ctx.db, parent_op_id, "ref_written", ref_payload, now) catch {};
            } else |_| {}

            const auto_id = store.generateId(a, "ckpt", env.io) catch return .general_error;
            errdefer a.free(auto_id);
            ctx.db.beginImmediate() catch {
                a.free(auto_id);
                return .general_error;
            };
            var committed = false;
            defer if (!committed) ctx.db.rollback();

            if (plan.pin_ref) |pref| {
                store.upsertNodeGitRef(&ctx.db, .{
                    .ref_name = pref,
                    .node_id = parent.node_id,
                    .ref_kind = .pin,
                    .tip_checkpoint_id = plan.pin_checkpoint_id,
                    .tip_commit_sha = pin_sha_slice.?,
                    .created_at_ms = now,
                    .updated_at_ms = now,
                }) catch {
                    a.free(auto_id);
                    return .general_error;
                };
            }
            store.insertCheckpoint(&ctx.db, .{
                .checkpoint_id = auto_id,
                .node_id = parent.node_id,
                .seq = next_seq,
                .kind = .checkpoint,
                .git_commit_sha = &ckpt_res.commit_sha,
                .git_ref = ckpt_res.git_ref,
                .parent_checkpoint_id = active_ckpt.checkpoint_id,
                .message = auto_msg,
                .files_changed = @intCast(ckpt_res.files_changed),
                .created_at_ms = now,
            }) catch {
                a.free(auto_id);
                return .general_error;
            };
            store.upsertNodeGitRef(&ctx.db, .{
                .ref_name = ckpt_res.git_ref,
                .node_id = parent.node_id,
                .ref_kind = .head,
                .tip_checkpoint_id = auto_id,
                .tip_commit_sha = &ckpt_res.commit_sha,
                .created_at_ms = now,
                .updated_at_ms = now,
            }) catch {
                a.free(auto_id);
                return .general_error;
            };
            store.updateNodeActiveCheckpoint(&ctx.db, parent.node_id, auto_id, false, now) catch {
                a.free(auto_id);
                return .general_error;
            };
            store.finishOp(&ctx.db, parent_op_id, .committed, null, now) catch {
                a.free(auto_id);
                return .general_error;
            };
            ctx.db.commit() catch {
                a.free(auto_id);
                return .general_error;
            };
            committed = true;
            parent_op_done = true;
            origin_ckpt_id = auto_id;
            origin_commit_sha = ckpt_res.commit_sha;
        }
    }
    defer a.free(origin_ckpt_id);

    // Reconcile child policy rules against `origin_commit_sha` tree files (fail closed on Git error).
    var warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (warnings.items) |w| a.free(w);
        warnings.deinit(a);
    }
    var reconciled_rules: std.ArrayList(core.PolicyRule) = .empty;
    defer reconciled_rules.deinit(a);
    var reconciled_entries: std.ArrayList(store.PolicyEntryInput) = .empty;
    defer reconciled_entries.deinit(a);
    {
        const origin_tree_files = git.listTreeFiles(a, env.io, ctx.repo.git_dir_path, &origin_commit_sha, env.environ_map) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to list tracked files at fork origin commit", false, "");
        };
        defer git.freeStringSlice(a, origin_tree_files);

        for (active_rules, 0..) |r, idx| {
            if (r.policy != .ephemeral or r.seed_mode == .cow_from_parent) {
                reconciled_rules.append(a, r) catch return .general_error;
                if (idx < child_policy_entries_raw.len) {
                    reconciled_entries.append(a, child_policy_entries_raw[idx]) catch return .general_error;
                }
                continue;
            }
            const one = [_]core.PolicyRule{r};
            const one_pol: core.CompiledPolicy = .{ .rules = &one };
            var hit: ?[]const u8 = null;
            for (origin_tree_files) |tp| {
                if (cow.policy.isExcluded(tp, &one_pol)) {
                    hit = tp;
                    break;
                }
            }
            if (hit) |tp| {
                if (std.mem.startsWith(u8, r.source_rule, "adapter:")) {
                    if (std.fmt.allocPrint(a, "dropped adapter ephemeral rule '{s}' ({s}) colliding with tracked file '{s}' at fork origin", .{ r.rel_pattern, r.source_rule, tp })) |w| {
                        warnings.append(a, w) catch a.free(w);
                    } else |_| {}
                    continue;
                }
                const cmsg = std.fmt.allocPrint(a, "explicit exclude rule '{s}' ({s}) collides with tracked file '{s}' at fork origin", .{ r.rel_pattern, r.source_rule, tp }) catch null;
                defer if (cmsg) |m| a.free(m);
                return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "TRACKED_PATH_EXCLUDED", cmsg orelse "explicit exclude rule collides with a git-tracked file at fork origin", false, "remove the conflicting exclude rule before forking");
            }
            reconciled_rules.append(a, r) catch return .general_error;
            if (idx < child_policy_entries_raw.len) {
                reconciled_entries.append(a, child_policy_entries_raw[idx]) catch return .general_error;
            }
        }
    }
    const child_policy_entries: []store.PolicyEntryInput = reconciled_entries.items;

    // Reserve child node row.
    const backend = cow.nativeBackend();
    const child_depth = parent.depth + 1;
    const probe_src = if (is_historical) ctx.repo.ws_root_path else parent.work_path;
    const probe_cap: core.CowCapability = if (backend.probeSameFs(probe_src, ctx.repo.ws_root_path)) |p|
        p.cow_capability
    else |_|
        backend.capability();
    const child_backend_used: core.BackendUsed = switch (probe_cap) {
        .apfs_clonefile => .apfs_clonefile,
        .linux_ficlone => .linux_ficlone,
        .linux_btrfs_subvol => .linux_btrfs_subvol,
        .copy_fallback => .copy_fallback,
    };
    var actual_backend_used: core.BackendUsed = child_backend_used;

    var child_lock = store.NodeLock.acquire(env.io, ctx.locks_dir, child_id) catch return .general_error;
    defer child_lock.release();

    const child_base_ref = git.formatHiddenBaseRef(a, child_id) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to format child base ref", false, "");
    defer a.free(child_base_ref);

    var child_slot: i64 = 0;
    {
        ctx.db.beginImmediate() catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin fork reservation", true, "retry");
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        if (store.getNodeByName(a, &ctx.db, ctx.repo.repo_id, args.child, false) catch null) |dup_val| {
            var dup = dup_val;
            dup.deinit(a);
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NAME_CONFLICT", "an active workspace with this child name already exists", false, "");
        }

        const parent_busy_tx = store.hasRecoverableOpForNode(&ctx.db, parent.node_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to re-check parent op_journal", false, "");
        };
        if (parent_busy_tx) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "parent workspace became busy concurrently; run metafs doctor --repair or retry", true, "run `metafs doctor --repair`");
        }

        child_slot = store.allocateSmallestFreeSlot(&ctx.db, ctx.repo.repo_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to allocate child workspace slot", true, "retry");
        };

        const now = nowMs(env.io);
        store.insertNode(&ctx.db, .{
            .node_id = child_id,
            .repo_id = ctx.repo.repo_id,
            .name = args.child,
            .node_kind = .workspace,
            .parent_node_id = parent.node_id,
            .origin_checkpoint_id = origin_ckpt_id,
            .depth = child_depth,
            .state = .creating,
            .backend_used = child_backend_used,
            .work_path = child_work,
            .index_path = child_index,
            .created_at_ms = now,
            .updated_at_ms = now,
            .slot = child_slot,
        }) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NAME_CONFLICT", "failed to reserve child node", false, "");
        };
        const op_payload = serializeOpPayload(a, .{
            .seq = 0,
            .git_ref = child_base_ref,
            .expected_old_sha = &git.zero_sha,
            .proposed_sha = &origin_commit_sha,
            .parent_checkpoint_id = origin_ckpt_id,
        }) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to serialize fork op payload", false, "");
        defer a.free(op_payload);
        store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, child_id, .fork, "materialize", op_payload, currentPid(), now) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to record op_journal", true, "retry");
        ctx.db.commit() catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit fork reservation", true, "retry");
        committed = true;
    }

    var finalized = false;
    var child_base_ref_written = false;
    defer if (!finalized) {
        var ref_cleanup_failed = false;
        if (child_base_ref_written) {
            git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, child_base_ref, origin_commit_sha, env.environ_map) catch {
                var check = git.runBareGit(a, env.io, ctx.repo.git_dir_path, &.{ "rev-parse", "--verify", "-q", child_base_ref }, true, env.environ_map) catch null;
                if (check) |*r| {
                    defer r.deinit(a);
                    if (r.exit_code != 1) ref_cleanup_failed = true;
                } else {
                    ref_cleanup_failed = true;
                }
            };
        }
        const fail_ts = nowMs(env.io);
        store.transitionNodeState(&ctx.db, child_id, .creating, .corrupted, null, fail_ts) catch {};
        store.finishOp(
            &ctx.db,
            op_id,
            if (ref_cleanup_failed) .needs_doctor else .aborted,
            if (ref_cleanup_failed) "fork failed; orphan base ref cleanup failed" else "fork failed",
            fail_ts,
        ) catch {};
        cleanupPartialNodeDir(a, ctx.repo.ws_root_path, child_id);
        bindings_cli.cleanupRuntimeNodeDir(a, env.io, ctx.metafs_home, ctx.repo.repo_id, child_id);
    };

    Dir.cwd().createDirPath(env.io, child_dir) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create child directory", false, "");
    writeMetadataNeverIndex(a, env.io, child_dir);

    const child_env = makeGitEnv(ctx.repo.git_dir_path, child_work, child_index, env.environ_map, &.{});
    var seed_origin_str: []const u8 = "parent_inherited";
    var seed_count: usize = 0;
    var seed_records_to_save: std.ArrayList(store.SeedEntryInput) = .empty;
    defer seed_records_to_save.deinit(a);
    var copied_build_dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (copied_build_dirs.items) |d| a.free(d);
        copied_build_dirs.deinit(a);
    }
    const parent_seeds = store.listSeedEntries(a, &ctx.db, parent.node_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to load parent seed entries", false, "");
    };
    defer store.freeRecords(store.SeedEntryRecord, a, parent_seeds);

    if (!is_historical) {
        const compiled: core.CompiledPolicy = .{ .rules = reconciled_rules.items };
        const clone_report = backend.cloneTree(a, parent.work_path, child_work, &compiled) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "CLONE_FAILED", "failed to clone parent workspace", false, "");
        };
        if (clone_report.backend == .copy_fallback) {
            actual_backend_used = .copy_fallback;
        }
        if (args.copy_build_cache) {
            const empty_pol: core.CompiledPolicy = .{};
            const canon_ws_opt = realPathOwned(a, env.io, ctx.repo.ws_root_path) catch null;
            defer if (canon_ws_opt) |p| a.free(p);
            const parent_work_dir_opt = Dir.cwd().openDir(env.io, parent.work_path, .{ .iterate = true, .follow_symlinks = false }) catch null;
            defer if (parent_work_dir_opt) |d_val| {
                var d = d_val;
                d.close(env.io);
            };
            const child_work_dir_opt = Dir.cwd().openDir(env.io, child_work, .{ .iterate = true, .follow_symlinks = false }) catch null;
            defer if (child_work_dir_opt) |d_val| {
                var d = d_val;
                d.close(env.io);
            };
            if (parent_work_dir_opt) |parent_work_dir| {
                if (child_work_dir_opt) |child_work_dir| {
                    for (child_policy_entries) |*pe| {
                        if (pe.policy != .ephemeral or pe.placement != .in_work_tree) continue;
                        const resolved = resolveEphemeralDirs(a, env.io, parent_work_dir, pe.rel_path, &warnings) catch continue;
                        defer freeResolvedDirs(a, resolved);
                        var cloned_any = false;
                        for (resolved) |rel| {
                            var src_dir_handle = openSubdirNoFollow(env.io, parent_work_dir, rel) catch |err| switch (err) {
                                error.FileNotFound => continue,
                                else => {
                                    const msg = std.fmt.allocPrint(a, "copy-build-cache skipped '{s}': {s}", .{ rel, @errorName(err) }) catch continue;
                                    warnings.append(a, msg) catch a.free(msg);
                                    continue;
                                },
                            };
                            defer src_dir_handle.close(env.io);
                            var dst_parent_h = ensureSafeSubdirParentNoFollow(env.io, child_work_dir, rel) catch |err| {
                                const msg = std.fmt.allocPrint(a, "copy-build-cache skipped '{s}': unsafe target parent ({s})", .{ rel, @errorName(err) }) catch continue;
                                warnings.append(a, msg) catch a.free(msg);
                                continue;
                            };
                            defer if (dst_parent_h.owned) dst_parent_h.dir.close(env.io);
                            const cache_report = backend.cloneTreeAt(a, src_dir_handle.handle, dst_parent_h.dir.handle, Dir.path.basename(rel), &empty_pol) catch |err| {
                                const msg = std.fmt.allocPrint(a, "copy-build-cache skipped '{s}': {s}", .{ rel, @errorName(err) }) catch continue;
                                warnings.append(a, msg) catch a.free(msg);
                                continue;
                            };
                            if (cache_report.backend == .copy_fallback) {
                                actual_backend_used = .copy_fallback;
                            }
                            if (std.mem.eql(u8, Dir.path.basename(rel), "target")) {
                                if (canon_ws_opt) |canon_ws| {
                                    stripIncrementalDirsUnderTarget(a, env.io, canon_ws, child_id, rel);
                                }
                            }
                            cloned_any = true;
                            if (a.dupe(u8, rel)) |d| {
                                copied_build_dirs.append(a, d) catch a.free(d);
                            } else |_| {}
                        }
                        if (cloned_any) pe.seed_mode = .cow_from_parent;
                    }
                }
            }
        }
        const parent_idx = parent.index_path orelse return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "parent workspace lacks external index_path", false, "");
        cow.cloneFilePreserveMtime(parent_idx, child_index) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "INDEX_COPY_FAILED", "failed to copy parent index", false, "");
        };
        for (parent_seeds) |ps| {
            seed_records_to_save.append(a, .{
                .rel_path = ps.rel_path,
                .origin = .parent_inherited,
                .entry_kind = ps.entry_kind,
                .size_bytes = ps.size_bytes,
                .mtime_ns = ps.mtime_ns,
                .mode = ps.mode,
                .sha256 = ps.sha256,
            }) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to record inherited seed entry", false, "");
            };
        }
        seed_count = seed_records_to_save.items.len;
    } else {
        Dir.cwd().createDirPath(env.io, child_work) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "MKDIR_FAILED", "failed to create child work directory", false, "");

        git.checkoutCommitToWorkTree(a, env.io, child_env, &origin_commit_sha) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "CHECKOUT_FAILED", "failed to checkout target checkpoint into child", false, "");
        };

        // Seed replenishment via nearest living ancestor / host fallback.
        var seed_src = store.resolveSeedSourceNode(a, &ctx.db, child_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SEED_SOURCE_MISSING", "could not find living seed source ancestor", false, "");
        };
        defer seed_src.deinit(a);
        seed_origin_str = @tagName(seed_src.seed_origin);

        const compiled: core.CompiledPolicy = .{ .rules = reconciled_rules.items };
        var child_work_dir = Dir.cwd().openDir(env.io, child_work, .{ .follow_symlinks = false }) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OPEN_DIR_FAILED", "failed to open child work directory", false, "");
        };
        defer child_work_dir.close(env.io);
        for (parent_seeds) |ps| {
            if (!validateSafeRelPath(ps.rel_path)) {
                const msg = std.fmt.allocPrint(a, "seed copy skipped unsafe rel_path '{s}'", .{ps.rel_path}) catch continue;
                warnings.append(a, msg) catch a.free(msg);
                continue;
            }
            const src_item = Dir.path.join(a, &.{ seed_src.work_path, ps.rel_path }) catch {
                const msg = std.fmt.allocPrint(a, "seed copy skipped '{s}': OOM", .{ps.rel_path}) catch continue;
                warnings.append(a, msg) catch a.free(msg);
                continue;
            };
            defer a.free(src_item);
            const dst_item = Dir.path.join(a, &.{ child_work, ps.rel_path }) catch {
                const msg = std.fmt.allocPrint(a, "seed copy skipped '{s}': OOM", .{ps.rel_path}) catch continue;
                warnings.append(a, msg) catch a.free(msg);
                continue;
            };
            defer a.free(dst_item);

            const st = Dir.cwd().statFile(env.io, src_item, .{ .follow_symlinks = false }) catch |err| {
                const msg = std.fmt.allocPrint(a, "seed '{s}' unavailable in {s}: {s}", .{ ps.rel_path, seed_origin_str, @errorName(err) }) catch continue;
                warnings.append(a, msg) catch a.free(msg);
                continue;
            };
            var dparent_h = openOrCreateParentDirNoFollow(env.io, child_work_dir, ps.rel_path) catch |err| {
                const msg = std.fmt.allocPrint(a, "seed parent dir unsafe/failed for '{s}': {s}", .{ ps.rel_path, @errorName(err) }) catch continue;
                warnings.append(a, msg) catch a.free(msg);
                continue;
            };
            defer if (dparent_h.owned) dparent_h.dir.close(env.io);
            const copy_res: anyerror!void = switch (st.kind) {
                .file => cow.cloneFilePreserveMtime(src_item, dst_item),
                .sym_link => copySymlinkNoFollow(a, env.io, src_item, dst_item),
                .directory => blk: {
                    const seed_report = backend.cloneTree(a, src_item, dst_item, &compiled) catch |e| break :blk e;
                    if (seed_report.backend == .copy_fallback) {
                        actual_backend_used = .copy_fallback;
                    }
                    break :blk {};
                },
                else => error.UnsupportedSeedKind,
            };
            copy_res catch |err| {
                const msg = std.fmt.allocPrint(a, "seed copy failed for '{s}': {s}", .{ ps.rel_path, @errorName(err) }) catch continue;
                warnings.append(a, msg) catch a.free(msg);
                continue;
            };
            seed_records_to_save.append(a, .{
                .rel_path = ps.rel_path,
                .origin = .parent_inherited,
                .entry_kind = ps.entry_kind,
                .size_bytes = ps.size_bytes,
                .mtime_ns = ps.mtime_ns,
                .mode = ps.mode,
                .sha256 = ps.sha256,
            }) catch {
                const msg = std.fmt.allocPrint(a, "seed metadata record failed for '{s}': OOM", .{ps.rel_path}) catch continue;
                warnings.append(a, msg) catch a.free(msg);
                continue;
            };
        }
        seed_count = seed_records_to_save.items.len;
    }

    if (actual_backend_used == .copy_fallback) {
        if (a.dupe(u8, "copy_fallback used")) |w| {
            warnings.append(a, w) catch a.free(w);
        } else |_| {}
    }

    const child_rt_root = store.repoRuntimeRoot(a, ctx.metafs_home, ctx.repo.repo_id) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to compute runtime root", false, "");
    defer a.free(child_rt_root);
    const child_rt_dir = store.nodeRuntimeDir(a, ctx.metafs_home, ctx.repo.repo_id, child_id) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to compute child runtime dir", false, "");
    defer a.free(child_rt_dir);
    const child_bindings_file = store.nodeBindingsJsonPath(a, ctx.metafs_home, ctx.repo.repo_id, child_id) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to compute child bindings.json path", false, "");
    defer a.free(child_bindings_file);
    const child_env_file = store.nodeBindingsEnvPath(a, ctx.metafs_home, ctx.repo.repo_id, child_id) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to compute child bindings.env path", false, "");
    defer a.free(child_env_file);

    const child_bindings_spec_eff: core.BindingsConfig = child_bindings_spec_opt orelse .{};
    var child_norm_shared = bindings_cli.normalizeSharedBindings(a, env.io, ctx.repo.host_root_path, &child_bindings_spec_eff) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "BINDINGS_FAILED", "failed to normalize shared binding paths", false, "");
    };
    defer child_norm_shared.deinit(a);
    for (child_norm_shared.warnings) |sw| {
        if (a.dupe(u8, sw)) |w| {
            warnings.append(a, w) catch a.free(w);
        } else |_| {}
    }

    var child_eval_bindings = core.evaluateBindings(a, &child_bindings_spec_eff, .{
        .slot = child_slot,
        .ws_name = args.child,
        .node_id = child_id,
        .work_dir = child_work,
        .runtime_dir = child_rt_dir,
        .bindings_file = child_bindings_file,
        .env_file = child_env_file,
        .resolved_shared = child_norm_shared.items,
    }) catch |err| switch (err) {
        error.InvalidConfig => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_CONFIG", "invalid bindings configuration for allocated child slot", false, "adjust bindings port_pool base/stride"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to evaluate child bindings", false, ""),
    };
    defer child_eval_bindings.deinit(a);
    for (child_eval_bindings.warnings) |bw| {
        if (a.dupe(u8, bw)) |w| {
            warnings.append(a, w) catch a.free(w);
        } else |_| {}
    }

    var child_mat_bindings = bindings_cli.materializeRuntimeBindings(a, env.io, child_rt_root, &child_eval_bindings.frozen) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "BINDINGS_MATERIALIZE_FAILED", "failed to materialize child runtime bindings", false, "");
    };
    defer child_mat_bindings.deinit(a);
    for (child_mat_bindings.warnings) |mw| {
        if (a.dupe(u8, mw)) |w| {
            warnings.append(a, w) catch a.free(w);
        } else |_| {}
    }

    const child_eff_cfg: exec_env.NodeEffectiveConfig = if (parsed_parent_meta) |pm| .{
        .schema_version = pm.value.schema_version,
        .git_shim = pm.value.git_shim,
        .adapters = pm.value.adapters,
        .rust = pm.value.rust,
        .build = pm.value.build,
        .seed_include = pm.value.seed_include,
        .ephemeral_exclude = pm.value.ephemeral_exclude,
        .bindings_spec = child_bindings_spec_opt,
        .bindings_frozen = child_eval_bindings.frozen,
    } else blk: {
        const lcfg = legacy_policy_opt.?.cfgValue();
        break :blk .{
            .schema_version = 1,
            .git_shim = lcfg.git_shim,
            .adapters = legacy_policy_opt.?.enabled_adapters,
            .rust = lcfg.adapters.rust,
            .build = lcfg.build,
            .seed_include = lcfg.paths.seed_include,
            .ephemeral_exclude = lcfg.paths.ephemeral_exclude,
            .bindings_spec = child_bindings_spec_opt,
            .bindings_frozen = child_eval_bindings.frozen,
        };
    };
    const child_eff_cfg_json = exec_env.encodeNodeEffectiveConfig(a, child_eff_cfg) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to serialize child effective config", false, "");
    };
    defer a.free(child_eff_cfg_json);

    ensureZeroRefCas(a, env.io, ctx.repo.git_dir_path, child_base_ref, &origin_commit_sha, env.environ_map) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "REF_UPDATE_FAILED", "failed to create child base ref", false, "");
    };
    child_base_ref_written = true;

    {
        const now = nowMs(env.io);
        ctx.db.beginImmediate() catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin child ready tx", true, "retry");
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        store.insertCheckpoint(&ctx.db, .{
            .checkpoint_id = child_ckpt_id,
            .node_id = child_id,
            .seq = 0,
            .kind = .base,
            .git_commit_sha = &origin_commit_sha,
            .git_ref = child_base_ref,
            .parent_checkpoint_id = origin_ckpt_id,
            .message = "base",
            .files_changed = 0,
            .pinned_for_fork = 0,
            .created_at_ms = now,
        }) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_INSERT_FAILED", "failed to insert child base checkpoint", false, "");
        store.upsertNodeGitRef(&ctx.db, .{
            .ref_name = child_base_ref,
            .node_id = child_id,
            .ref_kind = .base,
            .tip_checkpoint_id = child_ckpt_id,
            .tip_commit_sha = &origin_commit_sha,
            .created_at_ms = now,
            .updated_at_ms = now,
        }) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_INSERT_FAILED", "failed to insert child base node_git_ref", false, "");
        store.putPolicyEntries(&ctx.db, child_id, child_policy_entries) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_INSERT_FAILED", "failed to persist child policy", false, "");
        store.putSeedEntries(&ctx.db, child_id, seed_records_to_save.items) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_INSERT_FAILED", "failed to persist child seeds", false, "");
        store.updateNodeReady(
            &ctx.db,
            child_id,
            &origin_commit_sha,
            parent.host_head_sha,
            parent.public_base_sha,
            parent.host_dirty_state,
            child_ckpt_id,
            now,
        ) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "STATE_CONFLICT", "failed to mark child ready", false, "");
        if (actual_backend_used != child_backend_used) {
            store.updateNodeBackendUsed(&ctx.db, child_id, actual_backend_used, now) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_UPDATE_FAILED", "failed to persist runtime fork backend_used", false, "");
        }
        store.updateNodeMetadata(&ctx.db, child_id, child_eff_cfg_json, now) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_UPDATE_FAILED", "failed to persist child effective config", false, "");
        store.finishOp(&ctx.db, op_id, .committed, null, now) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to finalize fork op", false, "");
        ctx.db.commit() catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit fork tx", true, "retry");
        committed = true;
    }
    finalized = true;

    const dur = nowMs(env.io) - t_start;
    const data: ForkData = .{
        .node_id = child_id,
        .name = args.child,
        .parent_node_id = parent.node_id,
        .origin_checkpoint_id = origin_ckpt_id,
        .depth = child_depth,
        .state = "ready",
        .backend_used = actual_backend_used.dbName(),
        .work_path = child_work,
        .base_commit_sha = &origin_commit_sha,
        .public_base_sha = parent.public_base_sha,
        .seed_origin = seed_origin_str,
        .seed_files_count = seed_count,
        .copied_build_dirs = copied_build_dirs.items,
        .bindings = .{ .frozen = &child_eval_bindings.frozen, .probes = child_mat_bindings.probes },
        .duration_ms = dur,
    };
    if (env.json) {
        json_mod.writeOk(env.stdout, t_cmd, data, warnings.items) catch return .general_error;
    } else {
        env.stdout.print("forked {s} -> {s} ({s}) [depth={d}, seed_origin={s}, {d}ms]\n", .{
            parent.name, data.name, data.node_id, data.depth, data.seed_origin, data.duration_ms,
        }) catch return .general_error;
        for (warnings.items) |w| {
            env.stderr.print("warning: {s}\n", .{w}) catch {};
        }
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: tree & list
// ---------------------------------------------------------------------------

const TreeItemJson = struct {
    node_id: []const u8,
    name: []const u8,
    node_kind: []const u8,
    parent_node_id: ?[]const u8,
    origin_checkpoint_id: ?[]const u8,
    depth: i64,
    state: []const u8,
    backend_used: []const u8,
    base_commit_sha: ?[]const u8,
    public_base_sha: ?[]const u8,
    last_export_ref: ?[]const u8,
    build_generation: i64,
    is_tombstone_placeholder: bool,
};

fn renderTreeBranch(
    writer: *Io.Writer,
    nodes: []const store.TreeNodeRecord,
    parent_id: ?[]const u8,
    prefix: []const u8,
    detail: bool,
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
) !void {
    var count: usize = 0;
    for (nodes) |n| {
        const match = if (parent_id == null)
            n.parent_node_id == null
        else
            (n.parent_node_id != null and std.mem.eql(u8, n.parent_node_id.?, parent_id.?));
        if (match) count += 1;
    }

    var seen: usize = 0;
    for (nodes) |n| {
        const match = if (parent_id == null)
            n.parent_node_id == null
        else
            (n.parent_node_id != null and std.mem.eql(u8, n.parent_node_id.?, parent_id.?));
        if (!match) continue;
        seen += 1;
        const is_last = seen == count;

        if (parent_id == null) {
            try writer.print("{s} [{s}]", .{ n.name, n.state.asString() });
        } else {
            const connector = if (is_last) "└── " else "├── ";
            if (n.is_tombstone_placeholder) {
                try writer.print("{s}{s}({s}) [pruned]", .{ prefix, connector, n.name });
            } else {
                try writer.print("{s}{s}{s} [{s}]", .{ prefix, connector, n.name, n.state.asString() });
            }
        }
        if (detail) {
            try writer.print(" id={s} depth={d} backend={s}", .{ n.node_id, n.depth, n.backend_used.dbName() });
        }
        try writer.writeByte('\n');

        const base_len = buf.items.len;
        if (parent_id != null) {
            try buf.appendSlice(allocator, if (is_last) "    " else "│   ");
        }
        defer buf.shrinkRetainingCapacity(base_len);
        try renderTreeBranch(writer, nodes, n.node_id, buf.items, detail, buf, allocator);
    }
}

pub fn cmdTree(env: ExecEnv, args: args_mod.TreeArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "tree";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const nodes = store.listTreeNodes(a, &ctx.db, ctx.repo.repo_id, args.all) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to load clone tree", false, "");
    };
    defer store.freeRecords(store.TreeNodeRecord, a, nodes);

    if (env.json) {
        const items = a.alloc(TreeItemJson, nodes.len) catch return .general_error;
        defer a.free(items);
        for (nodes, 0..) |n, i| {
            items[i] = .{
                .node_id = n.node_id,
                .name = n.name,
                .node_kind = n.node_kind.dbName(),
                .parent_node_id = n.parent_node_id,
                .origin_checkpoint_id = n.origin_checkpoint_id,
                .depth = n.depth,
                .state = n.state.asString(),
                .backend_used = n.backend_used.dbName(),
                .base_commit_sha = n.base_commit_sha,
                .public_base_sha = n.public_base_sha,
                .last_export_ref = n.last_export_ref,
                .build_generation = n.build_generation,
                .is_tombstone_placeholder = n.is_tombstone_placeholder,
            };
        }
        json_mod.writeOk(env.stdout, t_cmd, .{ .repo_id = ctx.repo.repo_id, .nodes = items }, &.{}) catch return .general_error;
    } else {
        var prefix_buf: std.ArrayList(u8) = .empty;
        defer prefix_buf.deinit(a);
        renderTreeBranch(env.stdout, nodes, null, "", args.detail, &prefix_buf, a) catch return .general_error;
    }
    return .ok;
}

const ListItemJson = struct {
    node_id: []const u8,
    name: []const u8,
    node_kind: []const u8,
    depth: i64,
    state: []const u8,
    backend_used: []const u8,
    work_path: []const u8,
    last_export_ref: ?[]const u8,
    host_dirty_state: []const u8,
};

pub fn cmdList(env: ExecEnv, args: args_mod.ListArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "list";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const nodes = store.listNodes(a, &ctx.db, ctx.repo.repo_id, args.all) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to list nodes", false, "");
    };
    defer store.freeRecords(store.CloneNodeRecord, a, nodes);

    if (env.json) {
        const items = a.alloc(ListItemJson, nodes.len) catch return .general_error;
        defer a.free(items);
        for (nodes, 0..) |n, i| {
            items[i] = .{
                .node_id = n.node_id,
                .name = n.name,
                .node_kind = n.node_kind.dbName(),
                .depth = n.depth,
                .state = n.state.asString(),
                .backend_used = n.backend_used.dbName(),
                .work_path = n.work_path,
                .last_export_ref = n.last_export_ref,
                .host_dirty_state = n.host_dirty_state.asString(),
            };
        }
        json_mod.writeOk(env.stdout, t_cmd, .{ .repo_id = ctx.repo.repo_id, .nodes = items }, &.{}) catch return .general_error;
    } else {
        for (nodes) |n| {
            env.stdout.print("{s}\t{s}\tdepth={d}\t{s}\t{s}\n", .{
                n.name, n.state.asString(), n.depth, n.backend_used.dbName(), n.last_export_ref orelse "-",
            }) catch return .general_error;
        }
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: status & diff
// ---------------------------------------------------------------------------

pub fn cmdStatus(env: ExecEnv, args: args_mod.StatusArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "status";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var node = (findNodeByRef(a, &ctx.db, ctx.repo.repo_id, args.ws, true) catch return .general_error) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "workspace not found", false, "");
    };
    defer node.deinit(a);

    if (node.state != .ready or node.node_kind == .host_root) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "status requires a ready workspace node", false, "");
    }

    const idx_path = node.index_path orelse return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "workspace node lacks external index_path", false, "");
    const base_sha = node.base_commit_sha orelse return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_BASE", "workspace node lacks base_commit_sha", false, "");
    var status_eph = loadNodeEphemeralExcludes(a, &ctx.db, node.node_id) catch return .general_error;
    defer status_eph.deinit(a);
    const g_env = makeGitEnv(ctx.repo.git_dir_path, node.work_path, idx_path, env.environ_map, status_eph.patterns);

    const cur_tree_sha = git.currentWorkTreeSha(a, env.io, g_env) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to inspect workspace tree", false, "");
    };
    var diff_res = git.diffWorkspace(a, env.io, g_env, base_sha, true) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "DIFF_FAILED", "failed to diff workspace against base", false, "");
    };
    defer diff_res.deinit(a);

    const seeds = store.listSeedEntries(a, &ctx.db, node.node_id) catch return .general_error;
    defer store.freeRecords(store.SeedEntryRecord, a, seeds);

    const export_fresh = if (node.last_export_tree_sha) |et|
        std.mem.eql(u8, et, &cur_tree_sha)
    else
        false;

    var parsed_meta = exec_env.decodeNodeEffectiveConfig(a, node.metadata_json) catch null;
    defer if (parsed_meta) |*pm| pm.deinit();

    var probed_opt: ?bindings_cli.ProbedPorts = null;
    defer if (probed_opt) |*p| p.deinit(a);
    var status_bindings: ?bindings_cli.BindingsJsonView = null;
    var status_warnings: []const []const u8 = &.{};
    if (node.slot != null) {
        if (parsed_meta) |*pm| {
            if (pm.value.bindings_frozen) |*frozen| {
                const probed = bindings_cli.probePorts(a, env.io, frozen.ports) catch return .general_error;
                probed_opt = probed;
                status_bindings = .{ .frozen = frozen, .probes = probed_opt.?.statuses };
                status_warnings = probed_opt.?.warnings;
            }
        }
    }

    if (env.json) {
        json_mod.writeOk(env.stdout, t_cmd, .{
            .node_id = node.node_id,
            .name = node.name,
            .state = node.state.asString(),
            .depth = node.depth,
            .backend_used = node.backend_used.dbName(),
            .work_path = node.work_path,
            .base_commit_sha = base_sha,
            .public_base_sha = node.public_base_sha,
            .host_dirty_state = node.host_dirty_state.asString(),
            .build_generation = node.build_generation,
            .current_tree_sha = cur_tree_sha[0..],
            .files_changed = diff_res.summary.files_changed,
            .additions = diff_res.summary.additions,
            .deletions = diff_res.summary.deletions,
            .export_fresh = export_fresh,
            .last_export_ref = node.last_export_ref,
            .seed_files_count = seeds.len,
            .bindings = status_bindings,
        }, status_warnings) catch return .general_error;
    } else {
        env.stdout.print("{s} [{s}] depth={d} changed={d} (+{d}/-{d}) export_fresh={} seeds={d}\n", .{
            node.name, node.state.asString(), node.depth, diff_res.summary.files_changed, diff_res.summary.additions, diff_res.summary.deletions, export_fresh, seeds.len,
        }) catch return .general_error;
        for (status_warnings) |w| {
            env.stderr.print("warning: {s}\n", .{w}) catch {};
        }
    }
    return .ok;
}

pub fn cmdDiff(env: ExecEnv, args: args_mod.DiffArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "diff";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var node = (findNodeByRef(a, &ctx.db, ctx.repo.repo_id, args.ws, true) catch return .general_error) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "workspace not found", false, "");
    };
    defer node.deinit(a);

    if (node.state != .ready or node.node_kind == .host_root) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "diff requires a ready workspace node", false, "");
    }

    var target_sha_owned: ?[]u8 = null;
    defer if (target_sha_owned) |s| a.free(s);
    const target_sha: []const u8 = switch (args.against) {
        .base => node.base_commit_sha orelse return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_BASE", "workspace node lacks base_commit_sha", false, ""),
        .head => node.host_head_sha orelse return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "NO_HOST_HEAD", "repository has no HEAD commit", false, ""),
        .ckpt => |seq| blk: {
            var ck = (store.getCheckpointBySeq(a, &ctx.db, node.node_id, @intCast(seq)) catch return .general_error) orelse {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "CHECKPOINT_NOT_FOUND", "checkpoint not found", false, "");
            };
            target_sha_owned = a.dupe(u8, ck.git_commit_sha) catch {
                ck.deinit(a);
                return .general_error;
            };
            ck.deinit(a);
            break :blk target_sha_owned.?;
        },
    };

    const idx_path = node.index_path orelse return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "workspace node lacks external index_path", false, "");
    var diff_eph = loadNodeEphemeralExcludes(a, &ctx.db, node.node_id) catch return .general_error;
    defer diff_eph.deinit(a);
    const g_env = makeGitEnv(ctx.repo.git_dir_path, node.work_path, idx_path, env.environ_map, diff_eph.patterns);
    var res = git.diffWorkspace(a, env.io, g_env, target_sha, args.stat_only) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "DIFF_FAILED", "failed to compute diff", false, "");
    };
    defer res.deinit(a);

    if (env.json) {
        json_mod.writeOk(env.stdout, t_cmd, .{
            .node_id = node.node_id,
            .against_sha = target_sha,
            .files_changed = res.summary.files_changed,
            .additions = res.summary.additions,
            .deletions = res.summary.deletions,
            .has_unmerged = res.summary.has_unmerged,
            .patch = res.patch,
            .tier = @tagName(res.tier),
        }, &.{}) catch return .general_error;
    } else {
        env.stdout.writeAll(res.patch) catch return .general_error;
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: checkpoint
// ---------------------------------------------------------------------------

pub fn cmdCheckpoint(env: ExecEnv, args: args_mod.CheckpointArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "checkpoint";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var node = (findNodeByRef(a, &ctx.db, ctx.repo.repo_id, args.ws, true) catch return .general_error) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "workspace not found", false, "");
    };
    defer node.deinit(a);

    if (node.state != .ready or node.node_kind == .host_root) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "checkpoint requires a ready workspace node", false, "");
    }

    var nlock = store.NodeLock.acquire(env.io, ctx.locks_dir, node.node_id) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to lock node", true, "retry");
    };
    defer nlock.release();

    const op_id = store.generateId(a, "op", env.io) catch return .general_error;
    defer a.free(op_id);

    // Re-read inside lock for rollback lineage rule (F5): parent off `active_checkpoint_id`.
    var fresh = (store.getNodeById(a, &ctx.db, node.node_id) catch return .general_error) orelse return .state_conflict;
    defer fresh.deinit(a);

    if (fresh.state != .ready or fresh.node_kind == .host_root) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "checkpoint requires a ready workspace node", false, "");
    }

    const parent_ckpt_id_opt = fresh.active_checkpoint_id;
    var parent_ckpt_opt: ?store.CheckpointRecord = if (parent_ckpt_id_opt) |cid|
        store.getCheckpointById(a, &ctx.db, cid) catch null
    else
        null;
    defer if (parent_ckpt_opt) |*c| c.deinit(a);

    const parent_commit_sha: []const u8 = if (parent_ckpt_opt) |c|
        c.git_commit_sha
    else
        fresh.base_commit_sha orelse return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_BASE", "workspace node lacks base_commit_sha", false, "");

    const seq = store.nextCheckpointSeq(&ctx.db, fresh.node_id) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to allocate checkpoint seq", false, "");
    var plan = prepareHeadCheckpointTarget(a, &ctx.db, fresh.node_id, parent_ckpt_id_opt) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_QUERY_FAILED", "failed to plan checkpoint head ref", false, "");
    };
    defer plan.deinit(a);
    const pin_sha_slice: ?[]const u8 = if (plan.pin_sha) |*ps| ps[0..] else null;
    const ckpt_payload = serializeOpPayload(a, .{
        .seq = seq,
        .git_ref = plan.head_ref,
        .expected_old_sha = &plan.expected_old_sha,
        .parent_checkpoint_id = parent_ckpt_id_opt,
        .pin_ref = plan.pin_ref,
        .pin_sha = pin_sha_slice,
        .pin_checkpoint_id = plan.pin_checkpoint_id,
        .message = args.message,
    }) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to serialize checkpoint op payload", false, "");
    defer a.free(ckpt_payload);

    if (store.hasRecoverableOpForNode(&ctx.db, fresh.node_id) catch return .general_error) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "workspace has a pending or needs_doctor operation", true, "run metafs doctor --repair first");
    }
    store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, fresh.node_id, .checkpoint, "write_ckpt", ckpt_payload, currentPid(), nowMs(env.io)) catch |err| switch (err) {
        error.PendingOpExists => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "another operation is pending on this workspace", true, "retry shortly"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to record op_journal", true, "retry"),
    };
    var op_done = false;
    var ref_published = false;
    defer if (!op_done) {
        const fail_status: store.OpStatus = if (ref_published) .needs_doctor else .aborted;
        const fail_msg: []const u8 = if (ref_published) "checkpoint ref published but DB finalize failed; run doctor --repair" else "checkpoint failed";
        store.finishOp(&ctx.db, op_id, fail_status, fail_msg, nowMs(env.io)) catch {};
    };

    const idx_path = fresh.index_path orelse return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "workspace node lacks external index_path", false, "");
    var ckpt_eph = loadNodeEphemeralExcludes(a, &ctx.db, fresh.node_id) catch return .general_error;
    defer ckpt_eph.deinit(a);
    const g_env = makeGitEnv(ctx.repo.git_dir_path, fresh.work_path, idx_path, env.environ_map, ckpt_eph.patterns);
    var ckpt_target = plan.gitTarget();
    ckpt_target.out_ref_published = &ref_published;
    var res = git.createCheckpointAtRef(a, env.io, g_env, fresh.node_id, ckpt_target, parent_commit_sha, args.message) catch |err| {
        const err_msg = std.fmt.allocPrint(a, "failed to create git checkpoint ({s})", .{@errorName(err)}) catch "failed to create git checkpoint";
        defer if (err_msg.ptr != "failed to create git checkpoint".ptr) a.free(err_msg);
        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "CHECKPOINT_FAILED", err_msg, false, "");
    };
    defer res.deinit(a);
    if (!res.unchanged) ref_published = true;

    const now = nowMs(env.io);
    if (res.unchanged) {
        store.finishOp(&ctx.db, op_id, .committed, null, now) catch {};
        op_done = true;
        if (env.json) {
            json_mod.writeOk(env.stdout, t_cmd, .{
                .node_id = fresh.node_id,
                .checkpoint_id = parent_ckpt_id_opt,
                .seq = if (parent_ckpt_opt) |c| c.seq else @as(i64, 0),
                .git_commit_sha = res.commit_sha[0..],
                .git_ref = if (parent_ckpt_opt) |c| c.git_ref else "",
                .files_changed = @as(u64, 0),
                .unchanged = true,
                .tier = @tagName(res.tier),
            }, &.{}) catch return .general_error;
        } else {
            env.stdout.print("unchanged (active commit={s})\n", .{res.commit_sha[0..]}) catch return .general_error;
        }
        return .ok;
    }

    if (serializeOpPayload(a, .{
        .seq = seq,
        .git_ref = res.git_ref,
        .expected_old_sha = &plan.expected_old_sha,
        .proposed_sha = &res.commit_sha,
        .parent_checkpoint_id = parent_ckpt_id_opt,
        .pin_ref = plan.pin_ref,
        .pin_sha = pin_sha_slice,
        .pin_checkpoint_id = plan.pin_checkpoint_id,
        .message = args.message,
    })) |ref_payload| {
        defer a.free(ref_payload);
        store.updateOpStep(&ctx.db, op_id, "ref_written", ref_payload, now) catch {};
    } else |_| {}

    const ckpt_id = store.generateId(a, "ckpt", env.io) catch return .general_error;
    defer a.free(ckpt_id);

    ctx.db.beginImmediate() catch return .general_error;
    var committed = false;
    defer if (!committed) ctx.db.rollback();

    if (plan.pin_ref) |pref| {
        store.upsertNodeGitRef(&ctx.db, .{
            .ref_name = pref,
            .node_id = fresh.node_id,
            .ref_kind = .pin,
            .tip_checkpoint_id = plan.pin_checkpoint_id,
            .tip_commit_sha = pin_sha_slice.?,
            .created_at_ms = now,
            .updated_at_ms = now,
        }) catch return .general_error;
    }
    store.insertCheckpoint(&ctx.db, .{
        .checkpoint_id = ckpt_id,
        .node_id = fresh.node_id,
        .seq = seq,
        .kind = .checkpoint,
        .git_commit_sha = &res.commit_sha,
        .git_ref = res.git_ref,
        .parent_checkpoint_id = parent_ckpt_id_opt,
        .message = args.message,
        .files_changed = @intCast(res.files_changed),
        .created_at_ms = now,
    }) catch return .general_error;
    store.upsertNodeGitRef(&ctx.db, .{
        .ref_name = res.git_ref,
        .node_id = fresh.node_id,
        .ref_kind = .head,
        .tip_checkpoint_id = ckpt_id,
        .tip_commit_sha = &res.commit_sha,
        .created_at_ms = now,
        .updated_at_ms = now,
    }) catch return .general_error;
    store.updateNodeActiveCheckpoint(&ctx.db, fresh.node_id, ckpt_id, false, now) catch return .general_error;
    store.finishOp(&ctx.db, op_id, .committed, null, now) catch return .general_error;
    ctx.db.commit() catch return .general_error;
    committed = true;
    op_done = true;

    if (env.json) {
        json_mod.writeOk(env.stdout, t_cmd, .{
            .node_id = fresh.node_id,
            .checkpoint_id = ckpt_id,
            .seq = seq,
            .git_commit_sha = res.commit_sha[0..],
            .git_ref = res.git_ref,
            .files_changed = res.files_changed,
            .unchanged = false,
            .tier = @tagName(res.tier),
        }, &.{}) catch return .general_error;
    } else {
        env.stdout.print("checkpoint ckpt-{d} ({s}) files_changed={d}\n", .{ seq, res.commit_sha[0..], res.files_changed }) catch return .general_error;
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: rollback
// ---------------------------------------------------------------------------

pub fn cmdRollback(env: ExecEnv, args: args_mod.RollbackArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "rollback";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var node = (findNodeByRef(a, &ctx.db, ctx.repo.repo_id, args.ws, true) catch return .general_error) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "workspace not found", false, "");
    };
    defer node.deinit(a);

    if (node.state != .ready or node.node_kind == .host_root) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "rollback requires a ready workspace node", false, "");
    }

    var target = (resolveCheckpointSelector(a, &ctx.db, node.node_id, args.to) catch return .general_error) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "CHECKPOINT_NOT_FOUND", "rollback target checkpoint not found", false, "");
    };
    defer target.deinit(a);

    var nlock_opt: ?store.NodeLock = null;
    defer if (nlock_opt) |*l| l.release();
    var op_id_opt: ?[]u8 = null;
    defer if (op_id_opt) |id| a.free(id);
    var op_done = false;
    defer if (!op_done and op_id_opt != null) {
        store.finishOp(&ctx.db, op_id_opt.?, .aborted, "rollback failed", nowMs(env.io)) catch {};
    };

    if (!env.dry_run) {
        nlock_opt = store.NodeLock.acquire(env.io, ctx.locks_dir, node.node_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to lock node", true, "retry");
        };
        const reloaded = (store.getNodeById(a, &ctx.db, node.node_id) catch return .general_error) orelse {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "workspace not found", false, "");
        };
        node.deinit(a);
        node = reloaded;
        if (node.state != .ready or node.node_kind == .host_root) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "rollback requires a ready workspace node", false, "");
        }
        const oid = store.generateId(a, "op", env.io) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to generate op id", false, "");
        op_id_opt = oid;
        const rb_payload = serializeOpPayload(a, .{
            .checkpoint_id = target.checkpoint_id,
            .proposed_sha = target.git_commit_sha,
        }) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to serialize rollback payload", false, "");
        defer a.free(rb_payload);

        // Lock hierarchy: NodeLock -> BuildSlotsLock -> BEGIN IMMEDIATE -> reclaim -> lease check -> beginOp.
        var slock = store.BuildSlotsLock.acquire(env.io, ctx.locks_dir) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire build_slots lock", true, "retry");
        };
        defer slock.release();
        ctx.db.beginImmediate() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin rollback tx", true, "retry");
        };
        var tx_ok = false;
        defer if (!tx_ok) ctx.db.rollback();

        _ = store.reclaimDeadBuildSlots(a, &ctx.db) catch {};
        if (store.hasActiveBuildLeases(&ctx.db, node.node_id) catch return .general_error) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_BUILD_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before rolling back");
        }
        if (store.hasRecoverableOpForNode(&ctx.db, node.node_id) catch return .general_error) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "workspace has a pending or needs_doctor operation", true, "run metafs doctor --repair first");
        }
        store.beginOp(&ctx.db, oid, ctx.repo.repo_id, node.node_id, .rollback, "restore", rb_payload, currentPid(), nowMs(env.io)) catch |err| switch (err) {
            error.PendingOpExists => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "another operation is pending on this workspace", true, "retry"),
            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to record rollback op", true, "retry"),
        };
        ctx.db.commit() catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit rollback reservation", true, "retry");
        };
        tx_ok = true;
    } else if (store.hasActiveBuildLeases(&ctx.db, node.node_id) catch return .general_error) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_BUILD_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before rolling back");
    }

    const dry_run = env.dry_run;
    const seeds = store.listSeedEntries(a, &ctx.db, node.node_id) catch return .general_error;
    defer store.freeRecords(store.SeedEntryRecord, a, seeds);
    const pols = store.listPolicyEntries(a, &ctx.db, node.node_id) catch return .general_error;
    defer store.freeRecords(store.PolicyEntryRecord, a, pols);

    const seed_paths = a.alloc([]const u8, seeds.len) catch return .general_error;
    defer a.free(seed_paths);
    for (seeds, 0..) |s, i| seed_paths[i] = s.rel_path;

    var eph_list: std.ArrayList([]const u8) = .empty;
    defer eph_list.deinit(a);
    for (pols) |p| {
        if (p.policy == .ephemeral) eph_list.append(a, p.rel_path) catch return .general_error;
    }

    var scan_res = scanMaxArtifactMtimeNs(a, env.io, node.work_path, eph_list.items);
    defer scan_res.deinit(a);

    var cleanable_eph_list: std.ArrayList([]const u8) = .empty;
    defer cleanable_eph_list.deinit(a);
    if (args.clean_build) {
        // Fail closed BEFORE rollbackWorkspace so tracked files under ephemeral dirs are never deleted.
        const target_tree_files = git.listTreeFiles(a, env.io, ctx.repo.git_dir_path, target.git_commit_sha, env.environ_map) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to list tracked files in rollback target checkpoint for --clean-build", false, "");
        };
        defer git.freeStringSlice(a, target_tree_files);
        for (eph_list.items) |rel| {
            if (relPathMatchesAnyTreeFile(rel, target_tree_files)) {
                const msg = std.fmt.allocPrint(a, "clean-build skipped '{s}' because it contains tracked files in target checkpoint", .{rel}) catch continue;
                scan_res.warnings.append(a, msg) catch a.free(msg);
                continue;
            }
            cleanable_eph_list.append(a, rel) catch return .general_error;
        }
    } else {
        for (eph_list.items) |rel| {
            cleanable_eph_list.append(a, rel) catch return .general_error;
        }
    }

    var effective_artifact_max_mtime_ns = scan_res.max_mtime_ns;
    if (!dry_run and !args.clean_build) {
        const now_ns: i128 = @intCast(Io.Clock.real.now(env.io).toNanoseconds());
        if (scan_res.max_mtime_ns) |max_ns| {
            if (max_ns > now_ns + 1_000_000_000) {
                const clamp_target_ns = now_ns - 2_000_000_000;
                const clamp_res = clampFutureArtifactMtimes(
                    a,
                    env.io,
                    node.work_path,
                    eph_list.items,
                    now_ns,
                    clamp_target_ns,
                    &scan_res.warnings,
                );
                if (clamp_res.clamped > 0) {
                    const msg = std.fmt.allocPrint(a, "clamped {d} future-dated ephemeral artifact(s) to wall clock - 2s to avoid build tool clock-skew loops", .{clamp_res.clamped}) catch null;
                    if (msg) |m| scan_res.warnings.append(a, m) catch a.free(m);
                }
                effective_artifact_max_mtime_ns = if (clamp_res.max_remaining_ns) |rem|
                    @max(clamp_target_ns, rem)
                else
                    clamp_target_ns;
            }
        }
    }

    // Do NOT pass ephemeral_excludes into rollbackWorkspace; rollback classifies ephemeral paths directly.
    const idx_path = node.index_path orelse return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "workspace node lacks external index_path", false, "");
    const g_env = makeGitEnv(ctx.repo.git_dir_path, node.work_path, idx_path, env.environ_map, &.{});
    var rb_report = git.rollbackWorkspace(
        a,
        env.io,
        g_env,
        .{
            .target_commit_sha = target.git_commit_sha,
            .clean_build = args.clean_build,
            .dry_run = dry_run,
            .artifact_max_mtime_ns = effective_artifact_max_mtime_ns,
        },
        seed_paths,
        cleanable_eph_list.items,
    ) catch |err| switch (err) {
        error.SymlinkEscape => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "SYMLINK_ESCAPE", "rollback aborted due to symlink replacement inside workspace", false, "inspect workspace symlinks before retrying"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "ROLLBACK_FAILED", "failed to rollback workspace", false, ""),
    };
    defer rb_report.deinit(a);

    var new_gen = node.build_generation;
    if (!dry_run) {
        if (args.clean_build) {
            // Anchor --clean-build strictly on canonical repo.ws_root_path, never replaced work_dir.
            const canon_ws_root = realPathOwned(a, env.io, ctx.repo.ws_root_path) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve canonical ws_root_path for --clean-build", false, "");
            };
            defer a.free(canon_ws_root);
            for (cleanable_eph_list.items) |rel| {
                const full_rel = std.fmt.allocPrint(a, "{s}/work/{s}", .{ node.node_id, std.mem.trimEnd(u8, rel, "/") }) catch continue;
                defer a.free(full_rel);
                cow.removeSubtree(canon_ws_root, full_rel) catch |err| switch (err) {
                    error.NotFound => {},
                    else => {
                        const msg = std.fmt.allocPrint(a, "clean-build failed for '{s}': {s}", .{ rel, @errorName(err) }) catch continue;
                        scan_res.warnings.append(a, msg) catch a.free(msg);
                    },
                };
            }
        }
        const now = nowMs(env.io);
        ctx.db.beginImmediate() catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to commit rollback state", true, "retry");
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        store.updateNodeActiveCheckpoint(&ctx.db, node.node_id, target.checkpoint_id, true, now) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "STATE_CONFLICT", "failed to update active checkpoint", false, "");
        store.finishOp(&ctx.db, op_id_opt.?, .committed, null, now) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to finalize rollback op", false, "");
        ctx.db.commit() catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit rollback tx", true, "retry");
        committed = true;
        op_done = true;
        new_gen += 1;
    }

    if (env.json) {
        json_mod.writeOk(env.stdout, t_cmd, .{
            .node_id = node.node_id,
            .target_checkpoint_id = target.checkpoint_id,
            .target_commit_sha = rb_report.target_commit_sha[0..],
            .dry_run = dry_run,
            .build_generation = new_gen,
            .tracked_restored = rb_report.tracked_restored,
            .tracked_deleted = rb_report.tracked_deleted,
            .seeds_preserved = rb_report.seeds_preserved,
            .post_clone_ignored_preserved = rb_report.post_clone_ignored_preserved,
            .ephemeral_preserved = rb_report.ephemeral_preserved,
            .ephemeral_deleted = rb_report.ephemeral_deleted,
            .untracked_deleted = rb_report.untracked_deleted,
            .bumped_mtime_ns = rb_report.bumped_mtime_ns,
        }, scan_res.warnings.items) catch return .general_error;
    } else {
        env.stdout.print("rollback {s} -> seq={d} (dry_run={}, gen={d}, restored={d}, deleted={d}, seeds_kept={d})\n", .{
            node.name, target.seq, dry_run, new_gen, rb_report.tracked_restored, rb_report.untracked_deleted, rb_report.seeds_preserved,
        }) catch return .general_error;
        for (scan_res.warnings.items) |w| {
            env.stderr.print("warning: {s}\n", .{w}) catch {};
        }
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: commit
// ---------------------------------------------------------------------------

pub fn cmdCommit(env: ExecEnv, args: args_mod.CommitArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "commit";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var node = (findNodeByRef(a, &ctx.db, ctx.repo.repo_id, args.ws, true) catch return .general_error) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "workspace not found", false, "");
    };
    defer node.deinit(a);

    if (node.state != .ready or node.node_kind == .host_root) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "commit requires a ready workspace node", false, "");
    }

    var nlock_opt: ?store.NodeLock = null;
    defer if (nlock_opt) |*l| l.release();
    if (!env.dry_run) {
        nlock_opt = store.NodeLock.acquire(env.io, ctx.locks_dir, node.node_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to lock node", true, "retry");
        };
        const reloaded = (store.getNodeById(a, &ctx.db, node.node_id) catch return .general_error) orelse {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "workspace not found", false, "");
        };
        node.deinit(a);
        node = reloaded;
        if (node.state != .ready or node.node_kind == .host_root) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "commit requires a ready workspace node", false, "");
        }
    }

    // Dirty host requires explicit --onto head|base.
    if (node.host_dirty_state != .clean and args.onto == null) {
        return json_mod.emitError(
            env.stdout,
            env.stderr,
            env.json,
            .git_conflict,
            t_cmd,
            "DIRTY_HOST_ONTO_REQUIRED",
            "workspace was created from a dirty host; pass --onto head or --onto base explicitly",
            false,
            "pass --onto head (squash onto host HEAD incl. dirty changes) or --onto base (parent on B0)",
        );
    }

    // Reject forked child --onto base explicitly before dry-run or export.
    if (node.depth >= 2 and args.onto == .base) {
        return json_mod.emitError(
            env.stdout,
            env.stderr,
            env.json,
            .usage_or_config,
            t_cmd,
            "FORK_ONTO_BASE_FORBIDDEN",
            "forked workspaces (depth >= 2) must flatten onto public_base_sha; --onto base is forbidden",
            false,
            "pass --onto head instead",
        );
    }

    const effective_onto: core.ExportOnto = args.onto orelse .head;
    const flattened_fork = node.depth >= 2;
    const includes_host_dirty = node.host_dirty_state != .clean and (flattened_fork or effective_onto == .head);

    const public_base_sha: [40]u8 = if (node.public_base_sha) |s|
        git.parseShaHex(s) orelse return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "INVALID_SHA", "invalid public_base_sha", false, "")
    else
        git.zero_sha;
    const base_commit_sha: [40]u8 = if (node.base_commit_sha) |s|
        git.parseShaHex(s) orelse return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "INVALID_SHA", "invalid base_commit_sha", false, "")
    else
        git.zero_sha;

    const norm_branch_ref = if (std.mem.startsWith(u8, args.branch, "refs/heads/"))
        a.dupe(u8, args.branch) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "out of memory", false, "")
    else
        std.fmt.allocPrint(a, "refs/heads/{s}", .{args.branch}) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "out of memory", false, "");
    defer a.free(norm_branch_ref);

    if (env.dry_run) {
        if (env.json) {
            json_mod.writeOk(env.stdout, t_cmd, .{
                .node_id = node.node_id,
                .branch_ref = norm_branch_ref,
                .dry_run = true,
                .onto = effective_onto.asString(),
                .flattened_fork = flattened_fork,
                .includes_host_dirty = includes_host_dirty,
            }, &.{}) catch return .general_error;
        } else {
            env.stdout.print("dry-run commit {s} -> {s} (onto={s}, flattened_fork={}, includes_host_dirty={})\n", .{
                node.name, norm_branch_ref, effective_onto.asString(), flattened_fork, includes_host_dirty,
            }) catch return .general_error;
        }
        return .ok;
    }

    const op_id = store.generateId(a, "op", env.io) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "out of memory", false, "");
    defer a.free(op_id);
    const commit_payload = serializeOpPayload(a, .{
        .git_ref = norm_branch_ref,
        .expected_old_sha = node.last_export_sha orelse &git.zero_sha,
        .message = args.message,
    }) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to serialize commit op payload", false, "");
    defer a.free(commit_payload);
    if (store.hasRecoverableOpForNode(&ctx.db, node.node_id) catch return .general_error) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "workspace has a pending or needs_doctor operation", true, "run metafs doctor --repair first");
    }
    store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, node.node_id, .commit, "export_branch", commit_payload, currentPid(), nowMs(env.io)) catch |err| switch (err) {
        error.PendingOpExists => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "another operation is pending on this workspace", true, "retry"),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to record commit op", true, "retry"),
    };
    var op_done = false;
    var ref_published = false;
    defer if (!op_done) {
        const fail_status: store.OpStatus = if (ref_published) .needs_doctor else .aborted;
        const fail_msg: []const u8 = if (ref_published) "export branch ref published but DB finalize failed; run doctor --repair" else "commit failed";
        store.finishOp(&ctx.db, op_id, fail_status, fail_msg, nowMs(env.io)) catch {};
    };

    const idx_path = node.index_path orelse return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "MISSING_INDEX", "workspace node lacks external index_path", false, "");
    var commit_eph = loadNodeEphemeralExcludes(a, &ctx.db, node.node_id) catch return .general_error;
    defer commit_eph.deinit(a);
    const g_env = makeGitEnv(ctx.repo.git_dir_path, node.work_path, idx_path, env.environ_map, commit_eph.patterns);
    var res = git.exportBranch(
        a,
        env.io,
        g_env,
        .{
            .onto = effective_onto,
            .branch = args.branch,
            .message = args.message,
            .force = args.force,
            .allow_non_metafs_branch = args.allow_non_metafs_branch,
            .expected_last_export_sha = node.last_export_sha,
        },
        @intCast(node.depth),
        public_base_sha,
        base_commit_sha,
    ) catch |err| switch (err) {
        error.ForkOntoBaseForbidden => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "FORK_ONTO_BASE_FORBIDDEN", "forked workspaces must flatten onto public_base_sha", false, "pass --onto head"),
        error.InvalidExportNamespace => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_EXPORT_NAMESPACE", "export branch must be under refs/heads/metafs/*", false, "use metafs/<task> or pass --allow-non-metafs-branch"),
        error.SymbolicRefForbidden => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "SYMBOLIC_REF_FORBIDDEN", "target ref is a symbolic ref and cannot be overwritten", false, "choose a regular branch name"),
        error.CannotOverwriteCheckedOutBranch => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "CHECKED_OUT_BRANCH_CONFLICT", "target branch is checked out in a linked git worktree", false, "choose a different branch name"),
        error.CannotOverwriteHostHead => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "CANNOT_OVERWRITE_HOST_HEAD", "cannot export onto the host repository's checked-out branch", false, "choose a different branch name"),
        error.RefNotFastForward => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "REF_NOT_FAST_FORWARD", "target branch already exists with divergent history", false, "choose a new branch name or pass --force"),
        error.CasMismatch => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "REF_CAS_CONFLICT", "target branch moved concurrently during export; retry or pass --force", true, "retry"),
        error.InvalidRef => return json_mod.emitError(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, "INVALID_REF", "invalid branch ref name", false, ""),
        else => return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "EXPORT_FAILED", "failed to export branch", false, ""),
    };
    defer res.deinit(a);
    ref_published = true;

    const now = nowMs(env.io);
    store.updateNodeExport(&ctx.db, node.node_id, res.branch_ref, &res.commit_sha, &res.tree_sha, now) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_UPDATE_FAILED", "failed to update export metadata", false, "");
    store.finishOp(&ctx.db, op_id, .committed, null, now) catch {};
    op_done = true;

    if (env.json) {
        json_mod.writeOk(env.stdout, t_cmd, .{
            .node_id = node.node_id,
            .branch_ref = res.branch_ref,
            .commit_sha = res.commit_sha[0..],
            .tree_sha = res.tree_sha[0..],
            .parent_sha = res.parent_sha[0..],
            .flattened_fork = res.flattened_fork,
            .includes_host_dirty = includes_host_dirty,
        }, &.{}) catch return .general_error;
    } else {
        env.stdout.print("exported {s} -> {s} ({s}) [flattened_fork={}, includes_host_dirty={}]\n", .{
            node.name, res.branch_ref, res.commit_sha[0..], res.flattened_fork, includes_host_dirty,
        }) catch return .general_error;
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Crash-safe GC helper (shared by `rm` and `gc`)
// ---------------------------------------------------------------------------

const GcStats = struct {
    checkpoints_deleted: usize = 0,
    checkpoints_skipped: usize = 0,
    tombstones_purged: usize = 0,
};

const GcOpPayload = struct {
    checkpoint_id: ?[]const u8 = null,
    checkpoint_ids: ?[]const []const u8 = null,
    git_ref: ?[]const u8 = null,
    old_sha: ?[]const u8 = null,
    new_sha: ?[]const u8 = null,
    new_tip_checkpoint_id: ?[]const u8 = null,
    action: []const u8,
};

fn dupeGcRefAction(allocator: std.mem.Allocator, src: store.GcRefAction) !store.GcRefAction {
    const nid = try allocator.dupe(u8, src.node_id);
    errdefer allocator.free(nid);
    const g_ref: ?[]u8 = if (src.git_ref) |s| try allocator.dupe(u8, s) else null;
    errdefer if (g_ref) |s| allocator.free(s);
    const o_sha: ?[]u8 = if (src.old_sha) |s| try allocator.dupe(u8, s) else null;
    errdefer if (o_sha) |s| allocator.free(s);
    const n_sha: ?[]u8 = if (src.new_sha) |s| try allocator.dupe(u8, s) else null;
    errdefer if (n_sha) |s| allocator.free(s);
    const n_tip: ?[]u8 = if (src.new_tip_checkpoint_id) |s| try allocator.dupe(u8, s) else null;
    errdefer if (n_tip) |s| allocator.free(s);
    const ids = try allocator.alloc([]u8, src.checkpoint_ids.len);
    var initialized: usize = 0;
    errdefer {
        for (ids[0..initialized]) |id| allocator.free(id);
        allocator.free(ids);
    }
    for (src.checkpoint_ids, 0..) |id, idx| {
        ids[idx] = try allocator.dupe(u8, id);
        initialized += 1;
    }
    return .{
        .node_id = nid,
        .action = src.action,
        .git_ref = g_ref,
        .old_sha = o_sha,
        .new_sha = n_sha,
        .new_tip_checkpoint_id = n_tip,
        .checkpoint_ids = ids,
    };
}

fn runGcPass(
    allocator: std.mem.Allocator,
    io: Io,
    db: *store.Db,
    repo: *const store.RepoRecord,
    locks_dir: []const u8,
    base_environ: *const std.process.Environ.Map,
    filter_node_id: ?[]const u8,
    lock_nodes: bool,
    purge_tombstones: bool,
    dry_run: bool,
) !GcStats {
    var stats: GcStats = .{};

    // Outer fixed-point loop ensures deleting leaf tombstones unblocks parent checkpoints
    // and parent tombstones within a single `gc --purge-tombstones` call.
    const Claimed = struct {
        op_id: []u8,
        act: store.GcRefAction,
        node_lock: ?store.NodeLock,
    };
    var outer_pass: usize = 0;
    while (outer_pass < 1024) : (outer_pass += 1) {
        var iter_ckpts_deleted: usize = 0;
        var iter_tombs_purged: usize = 0;

        while (true) {
            var claimed: std.ArrayList(Claimed) = .empty;
            defer {
                for (claimed.items) |*c| {
                    if (c.node_lock) |*l| l.release();
                    allocator.free(c.op_id);
                    c.act.deinit(allocator);
                }
                claimed.deinit(allocator);
            }

            try db.beginImmediate();
            {
                var committed = false;
                defer if (!committed) db.rollback();

                const actions = try store.findGcRefActions(allocator, db, repo.repo_id);
                defer store.freeRecords(store.GcRefAction, allocator, actions);

                const now = nowMs(io);
                for (actions) |act| {
                    if (filter_node_id) |nid| {
                        if (!std.mem.eql(u8, act.node_id, nid)) continue;
                    }
                    if (dry_run) {
                        stats.checkpoints_deleted += act.checkpoint_ids.len;
                        iter_ckpts_deleted += act.checkpoint_ids.len;
                        continue;
                    }

                    var node_lock_opt: ?store.NodeLock = null;
                    if (lock_nodes) {
                        // Non-blocking per-node lock prevents racing with `fork --at` between ref lookup and insert.
                        node_lock_opt = (store.NodeLock.tryAcquire(io, locks_dir, act.node_id) catch null) orelse {
                            stats.checkpoints_skipped += act.checkpoint_ids.len;
                            continue;
                        };
                    }
                    errdefer if (node_lock_opt) |*l| l.release();

                    const oid = try store.generateId(allocator, "op", io);
                    errdefer allocator.free(oid);

                    const cids_const = try allocator.alloc([]const u8, act.checkpoint_ids.len);
                    defer allocator.free(cids_const);
                    for (act.checkpoint_ids, 0..) |id, idx| cids_const[idx] = id;

                    const payload_json = try std.json.Stringify.valueAlloc(allocator, GcOpPayload{
                        .checkpoint_id = if (act.checkpoint_ids.len > 0) act.checkpoint_ids[0] else null,
                        .checkpoint_ids = if (act.checkpoint_ids.len > 0) cids_const else null,
                        .git_ref = act.git_ref,
                        .old_sha = act.old_sha,
                        .new_sha = act.new_sha,
                        .new_tip_checkpoint_id = act.new_tip_checkpoint_id,
                        .action = act.action.dbName(),
                    }, .{ .emit_null_optional_fields = false });
                    defer allocator.free(payload_json);

                    const step_name: []const u8 = switch (act.action) {
                        .delete_ref => "delete_ref_pending",
                        .rewind_ref => "rewind_ref_pending",
                        .delete_orphan_ckpt => "delete_orphan_pending",
                    };
                    store.beginOp(db, oid, repo.repo_id, act.node_id, .gc, step_name, payload_json, currentPid(), now) catch |err| switch (err) {
                        error.PendingOpExists => {
                            if (node_lock_opt) |*l| l.release();
                            allocator.free(oid);
                            continue;
                        },
                        else => return err,
                    };
                    const dup_act = try dupeGcRefAction(allocator, act);
                    try claimed.append(allocator, .{ .op_id = oid, .act = dup_act, .node_lock = node_lock_opt });
                }

                try db.commit();
                committed = true;
            }

            if (dry_run or claimed.items.len == 0) break;

            var pass_progressed: usize = 0;
            for (claimed.items) |*item| {
                const ref_ok = switch (item.act.action) {
                    .delete_orphan_ckpt => true,
                    .delete_ref => blk: {
                        const g_ref = item.act.git_ref orelse break :blk false;
                        const old_s = item.act.old_sha orelse break :blk false;
                        const expected_sha = git.parseShaHex(old_s) orelse break :blk false;
                        git.deleteRefCas(allocator, io, repo.git_dir_path, g_ref, expected_sha, base_environ) catch |err| switch (err) {
                            error.CasMismatch => {
                                var check = git.runBareGit(allocator, io, repo.git_dir_path, &.{ "rev-parse", "--verify", "-q", g_ref }, true, base_environ) catch break :blk false;
                                defer check.deinit(allocator);
                                break :blk check.exit_code == 1;
                            },
                            else => break :blk false,
                        };
                        break :blk true;
                    },
                    .rewind_ref => blk: {
                        const g_ref = item.act.git_ref orelse break :blk false;
                        const old_s = item.act.old_sha orelse break :blk false;
                        const new_s = item.act.new_sha orelse break :blk false;
                        const old_sha = git.parseShaHex(old_s) orelse break :blk false;
                        const new_sha = git.parseShaHex(new_s) orelse break :blk false;
                        git.updateRefCas(allocator, io, repo.git_dir_path, g_ref, new_sha, old_sha, base_environ) catch |err| switch (err) {
                            error.CasMismatch => {
                                var check = git.runBareGit(allocator, io, repo.git_dir_path, &.{ "rev-parse", "--verify", "-q", g_ref }, true, base_environ) catch break :blk false;
                                defer check.deinit(allocator);
                                if (check.exit_code != 0) break :blk false;
                                const cur = git.parseShaHex(check.stdout) orelse break :blk false;
                                break :blk std.mem.eql(u8, &cur, &new_sha);
                            },
                            else => break :blk false,
                        };
                        break :blk true;
                    },
                };

                const cids_const = try allocator.alloc([]const u8, item.act.checkpoint_ids.len);
                defer allocator.free(cids_const);
                for (item.act.checkpoint_ids, 0..) |id, idx| cids_const[idx] = id;

                try db.beginImmediate();
                var committed = false;
                defer if (!committed) db.rollback();
                const now = nowMs(io);
                if (ref_ok) {
                    if (store.finalizeGcRefAction(
                        db,
                        item.act.action,
                        item.act.git_ref,
                        item.act.new_tip_checkpoint_id,
                        item.act.new_sha,
                        cids_const,
                        now,
                    )) |_| {
                        store.finishOp(db, item.op_id, .committed, null, now) catch {};
                        stats.checkpoints_deleted += item.act.checkpoint_ids.len;
                        iter_ckpts_deleted += item.act.checkpoint_ids.len;
                        pass_progressed += 1;
                    } else |_| {
                        store.finishOp(db, item.op_id, .needs_doctor, "gc db finalize failed", now) catch {};
                        stats.checkpoints_skipped += item.act.checkpoint_ids.len;
                    }
                } else {
                    const fail_msg = if (item.act.action == .rewind_ref) "CAS ref rewind failed" else "CAS ref deletion failed";
                    store.finishOp(db, item.op_id, .needs_doctor, fail_msg, now) catch {};
                    stats.checkpoints_skipped += item.act.checkpoint_ids.len;
                }
                try db.commit();
                committed = true;
            }

            if (pass_progressed == 0) break;
        }

        // Purge unreferenced leaf tombstones when requested.
        if (purge_tombstones) {
            try db.beginImmediate();
            var committed = false;
            defer if (!committed) db.rollback();

            const tombs = try store.findPurgeableTombstones(allocator, db, repo.repo_id);
            defer store.freeRecords(store.PurgeableTombstone, allocator, tombs);

            for (tombs) |t| {
                if (filter_node_id) |nid| {
                    if (!std.mem.eql(u8, t.node_id, nid)) continue;
                }
                if (dry_run) {
                    stats.tombstones_purged += 1;
                    iter_tombs_purged += 1;
                } else {
                    var tlock_opt: ?store.NodeLock = null;
                    if (lock_nodes) {
                        tlock_opt = (store.NodeLock.tryAcquire(io, locks_dir, t.node_id) catch null) orelse continue;
                    }
                    defer if (tlock_opt) |*l| l.release();
                    if (store.deleteTombstoneNodeRow(db, t.node_id)) |_| {
                        stats.tombstones_purged += 1;
                        iter_tombs_purged += 1;
                    } else |_| {}
                }
            }
            try db.commit();
            committed = true;
        }

        if (dry_run or iter_ckpts_deleted + iter_tombs_purged == 0) break;
    }

    return stats;
}

// ---------------------------------------------------------------------------
// Command: rm
// ---------------------------------------------------------------------------

pub fn cmdRm(env: ExecEnv, args: args_mod.RmArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "rm";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    var node = (findNodeByRef(a, &ctx.db, ctx.repo.repo_id, args.ws, true) catch return .general_error) orelse {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "workspace not found", false, "");
    };
    defer node.deinit(a);

    if (node.node_kind == .host_root) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "CANNOT_REMOVE_HOST_ROOT", "cannot remove host_root node", false, "");
    }

    var nlock_opt: ?store.NodeLock = null;
    defer if (nlock_opt) |*l| l.release();
    if (!env.dry_run) {
        nlock_opt = store.NodeLock.acquire(env.io, ctx.locks_dir, node.node_id) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to lock node", true, "retry");
        };
        const reloaded = (store.getNodeById(a, &ctx.db, node.node_id) catch return .general_error) orelse {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_NOT_FOUND", "workspace not found", false, "");
        };
        node.deinit(a);
        node = reloaded;
    }

    if (node.state == .pruned) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ALREADY_PRUNED", "workspace is already pruned", false, "run `metafs gc --purge-tombstones` to purge eligible tombstones");
    }

    if (env.dry_run) {
        const has_leases = store.hasActiveBuildLeases(&ctx.db, node.node_id) catch return .general_error;
        if (has_leases) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_BUILD_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before removing");
        }
    }

    if (!args.force and node.state == .ready) {
        if (node.index_path) |idx_path| {
            if (node.base_commit_sha) |base_sha| {
                var rm_eph = loadNodeEphemeralExcludes(a, &ctx.db, node.node_id) catch return .general_error;
                defer rm_eph.deinit(a);
                const g_env = makeGitEnv(ctx.repo.git_dir_path, node.work_path, idx_path, env.environ_map, rm_eph.patterns);
                const matches_base = git.isWorkTreeCleanAgainst(a, env.io, g_env, base_sha) catch {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to check workspace cleanliness", false, "pass --force to remove anyway");
                };
                const matches_export = if (!matches_base) blk: {
                    const et = node.last_export_tree_sha orelse break :blk false;
                    break :blk git.isWorkTreeCleanAgainst(a, env.io, g_env, et) catch {
                        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "GIT_FAILED", "failed to check workspace cleanliness", false, "pass --force to remove anyway");
                    };
                } else false;
                if (!matches_base and !matches_export) {
                    return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "UNEXPORTED_CHANGES", "workspace has unexported changes", false, "export with `metafs commit` or pass --force");
                }
            }
        }
    }

    if (env.dry_run) {
        if (env.json) {
            json_mod.writeOk(env.stdout, t_cmd, .{
                .node_id = node.node_id,
                .name = node.name,
                .dry_run = true,
                .would_prune = true,
            }, &.{}) catch return .general_error;
        } else {
            env.stdout.print("dry-run rm {s} ({s})\n", .{ node.name, node.node_id }) catch return .general_error;
        }
        return .ok;
    }

    const op_id = store.generateId(a, "op", env.io) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "out of memory", false, "");
    defer a.free(op_id);

    const start_state = node.state;
    const allowed_stuck = args.force and (start_state == .creating or start_state == .pruning);
    if (start_state != .ready and start_state != .corrupted and !allowed_stuck) {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "INVALID_STATE", "cannot remove node in current state without --force", false, "run `metafs doctor --repair` or pass --force");
    }

    // Reclaim any dead-PID pending op when forcibly cleaning a stuck `creating`/`pruning` node.
    if (allowed_stuck) {
        if (store.reclaimDeadPendingOp(a, &ctx.db, node.node_id, nowMs(env.io)) catch null) |rec_val| {
            var rec = rec_val;
            rec.deinit(a);
        }
    }

    const base_ref_rm = git.formatHiddenBaseRef(a, node.node_id) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "out of memory", false, "");
    defer a.free(base_ref_rm);
    const rm_payload = serializeOpPayload(a, .{
        .git_ref = base_ref_rm,
    }) catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "OOM", "failed to serialize rm payload", false, "");
    defer a.free(rm_payload);

    {
        const now = nowMs(env.io);
        // Lock hierarchy: NodeLock -> BuildSlotsLock -> BEGIN IMMEDIATE -> reclaim -> lease check -> beginOp + state transition.
        var slock = store.BuildSlotsLock.acquire(env.io, ctx.locks_dir) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "LOCK_FAILED", "failed to acquire build_slots lock", true, "retry");
        };
        defer slock.release();
        ctx.db.beginImmediate() catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_TX_FAILED", "failed to begin rm tx", true, "retry");
        var committed = false;
        defer if (!committed) ctx.db.rollback();

        _ = store.reclaimDeadBuildSlots(a, &ctx.db) catch {};
        if (store.hasActiveBuildLeases(&ctx.db, node.node_id) catch return .general_error) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "ACTIVE_BUILD_LEASE", "workspace has active build slot leases", true, "wait for running builds to exit before removing");
        }
        if (!allowed_stuck and (store.hasRecoverableOpForNode(&ctx.db, node.node_id) catch return .general_error)) {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "workspace has a pending or needs_doctor operation", true, "run metafs doctor --repair first");
        }
        store.beginOp(&ctx.db, op_id, ctx.repo.repo_id, node.node_id, .rm, "pruning", rm_payload, currentPid(), now) catch |err| switch (err) {
            error.PendingOpExists => return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "NODE_BUSY", "another operation is pending on this workspace", true, "retry or run `metafs doctor --repair`"),
            else => return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "JOURNAL_FAILED", "failed to record rm op", true, "retry"),
        };
        if (start_state == .creating) {
            // 2-step CAS transition: creating -> corrupted -> pruning (strict state machine).
            store.transitionNodeState(&ctx.db, node.node_id, .creating, .corrupted, null, now) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "STATE_CONFLICT", "node state changed concurrently", true, "retry");
            };
            store.transitionNodeState(&ctx.db, node.node_id, .corrupted, .pruning, null, now) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "STATE_CONFLICT", "node state changed concurrently", true, "retry");
            };
        } else if (start_state != .pruning) {
            store.transitionNodeState(&ctx.db, node.node_id, start_state, .pruning, null, now) catch {
                return json_mod.emitError(env.stdout, env.stderr, env.json, .state_conflict, t_cmd, "STATE_CONFLICT", "node state changed concurrently", true, "retry");
            };
        }
        ctx.db.commit() catch return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "DB_COMMIT_FAILED", "failed to commit rm transition", true, "retry");
        committed = true;
    }

    // If forcibly removing a stuck `creating` node, clean any orphaned base ref not registered in checkpoints.
    if (allowed_stuck) {
        const ckpts = store.listCheckpoints(a, &ctx.db, node.node_id) catch null;
        defer if (ckpts) |list| store.freeRecords(store.CheckpointRecord, a, list);
        var has_base_row = false;
        if (ckpts) |list| {
            for (list) |c| {
                if (std.mem.eql(u8, c.git_ref, base_ref_rm)) {
                    has_base_row = true;
                    break;
                }
            }
        }
        if (!has_base_row) {
            var rev = git.runBareGit(a, env.io, ctx.repo.git_dir_path, &.{ "rev-parse", "--verify", "-q", base_ref_rm }, true, env.environ_map) catch {
                store.transitionNodeState(&ctx.db, node.node_id, .pruning, .corrupted, null, nowMs(env.io)) catch {};
                store.finishOp(&ctx.db, op_id, .needs_doctor, "orphan base ref check failed", nowMs(env.io)) catch {};
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "REF_CLEANUP_FAILED", "failed to inspect orphan base ref", true, "run `metafs doctor --repair`");
            };
            defer rev.deinit(a);
            if (rev.exit_code == 0) {
                if (git.parseShaHex(rev.stdout)) |sha| {
                    var del_ok = true;
                    git.deleteRefCas(a, env.io, ctx.repo.git_dir_path, base_ref_rm, sha, env.environ_map) catch {
                        var check = git.runBareGit(a, env.io, ctx.repo.git_dir_path, &.{ "rev-parse", "--verify", "-q", base_ref_rm }, true, env.environ_map) catch null;
                        if (check) |*cr| {
                            defer cr.deinit(a);
                            del_ok = (cr.exit_code == 1);
                        } else {
                            del_ok = false;
                        }
                    };
                    if (!del_ok) {
                        store.transitionNodeState(&ctx.db, node.node_id, .pruning, .corrupted, null, nowMs(env.io)) catch {};
                        store.finishOp(&ctx.db, op_id, .needs_doctor, "orphan base ref cleanup failed", nowMs(env.io)) catch {};
                        return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "REF_CLEANUP_FAILED", "failed to delete orphan base ref", true, "remove stale ref lock or run `metafs doctor --repair`");
                    }
                }
            } else if (rev.exit_code != 1) {
                store.transitionNodeState(&ctx.db, node.node_id, .pruning, .corrupted, null, nowMs(env.io)) catch {};
                store.finishOp(&ctx.db, op_id, .needs_doctor, "orphan base ref check failed", nowMs(env.io)) catch {};
                return json_mod.emitError(env.stdout, env.stderr, env.json, .git_conflict, t_cmd, "REF_CLEANUP_FAILED", "failed to inspect orphan base ref", true, "run `metafs doctor --repair`");
            }
        }
    }

    // FD-anchored subtree deletion on canonical ws_root.
    const canon_ws_root = realPathOwned(a, env.io, ctx.repo.ws_root_path) catch {
        store.transitionNodeState(&ctx.db, node.node_id, .pruning, .corrupted, null, nowMs(env.io)) catch {};
        store.finishOp(&ctx.db, op_id, .needs_doctor, "failed to resolve ws_root", nowMs(env.io)) catch {};
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve ws_root", false, "");
    };
    defer a.free(canon_ws_root);

    const work_rel = std.fmt.allocPrint(a, "{s}/work", .{node.node_id}) catch return .general_error;
    defer a.free(work_rel);
    cow.removeSubtree(canon_ws_root, work_rel) catch |err| switch (err) {
        error.NotFound => {},
        else => {
            store.transitionNodeState(&ctx.db, node.node_id, .pruning, .corrupted, null, nowMs(env.io)) catch {};
            store.finishOp(&ctx.db, op_id, .needs_doctor, "failed to remove work dir", nowMs(env.io)) catch {};
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REMOVE_FAILED", "failed to safely delete workspace work directory", false, "");
        },
    };

    const idx_rel = std.fmt.allocPrint(a, "{s}/index", .{node.node_id}) catch return .general_error;
    defer a.free(idx_rel);
    cow.removeSubtree(canon_ws_root, idx_rel) catch |err| switch (err) {
        error.NotFound => {},
        else => {
            store.transitionNodeState(&ctx.db, node.node_id, .pruning, .corrupted, null, nowMs(env.io)) catch {};
            store.finishOp(&ctx.db, op_id, .needs_doctor, "failed to remove index file", nowMs(env.io)) catch {};
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REMOVE_FAILED", "failed to safely delete workspace index", false, "");
        },
    };

    cow.removeSubtree(canon_ws_root, node.node_id) catch {};

    const rt_root = store.repoRuntimeRoot(a, ctx.metafs_home, ctx.repo.repo_id) catch return .general_error;
    defer a.free(rt_root);
    const canon_rt_root_opt: ?[]u8 = realPathOwned(a, env.io, rt_root) catch |err| switch (err) {
        error.FileNotFound => null,
        else => {
            store.transitionNodeState(&ctx.db, node.node_id, .pruning, .corrupted, null, nowMs(env.io)) catch {};
            store.finishOp(&ctx.db, op_id, .needs_doctor, "failed to resolve runtime_root", nowMs(env.io)) catch {};
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REALPATH_FAILED", "failed to resolve runtime_root", false, "");
        },
    };
    defer if (canon_rt_root_opt) |p| a.free(p);
    if (canon_rt_root_opt) |canon_rt_root| {
        cow.removeSubtree(canon_rt_root, node.node_id) catch |err| switch (err) {
            error.NotFound => {},
            else => {
                store.transitionNodeState(&ctx.db, node.node_id, .pruning, .corrupted, null, nowMs(env.io)) catch {};
                store.finishOp(&ctx.db, op_id, .needs_doctor, "failed to remove runtime dir", nowMs(env.io)) catch {};
                return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "REMOVE_FAILED", "failed to safely delete workspace runtime directory", false, "");
            },
        };
    }

    {
        const now = nowMs(env.io);
        ctx.db.beginImmediate() catch return .general_error;
        var committed = false;
        defer if (!committed) ctx.db.rollback();
        // Clear the pruned node's own active_checkpoint_id so it doesn't self-pin
        // its history forever during GC (while keeping external fork pins intact).
        store.updateNodeActiveCheckpoint(&ctx.db, node.node_id, null, false, now) catch return .general_error;
        store.transitionNodeState(&ctx.db, node.node_id, .pruning, .pruned, now, now) catch return .general_error;
        store.finishOp(&ctx.db, op_id, .committed, null, now) catch return .general_error;
        ctx.db.commit() catch return .general_error;
        committed = true;
    }

    const gc_stats = runGcPass(a, env.io, &ctx.db, &ctx.repo, ctx.locks_dir, env.environ_map, node.node_id, false, false, false) catch GcStats{};

    if (env.json) {
        json_mod.writeOk(env.stdout, t_cmd, .{
            .node_id = node.node_id,
            .name = node.name,
            .state = "pruned",
            .checkpoints_deleted = gc_stats.checkpoints_deleted,
        }, &.{}) catch return .general_error;
    } else {
        env.stdout.print("pruned {s} ({s}) [checkpoints_deleted={d}]\n", .{ node.name, node.node_id, gc_stats.checkpoints_deleted }) catch return .general_error;
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Command: gc
// ---------------------------------------------------------------------------

fn purgeWarmCaches(
    allocator: std.mem.Allocator,
    io: Io,
    db: *store.Db,
    metafs_home: []const u8,
    locks_dir: []const u8,
    dry_run: bool,
    warnings: *std.ArrayList([]u8),
) !usize {
    const warm_root = try Dir.path.join(allocator, &.{ metafs_home, "cache", "rust-warm-target" });
    defer allocator.free(warm_root);

    var warm_dir = Dir.cwd().openDir(io, warm_root, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer warm_dir.close(io);

    const canon_warm_root = try realPathOwned(allocator, io, warm_root);
    defer allocator.free(canon_warm_root);

    var slock = try store.BuildSlotsLock.acquire(io, locks_dir);
    defer slock.release();

    var has_active_lease = false;
    {
        try db.beginImmediate();
        var tx_done = false;
        defer if (!tx_done) db.rollback();
        _ = store.reclaimDeadBuildSlots(allocator, db) catch {};
        const leases = try store.listActiveBuildSlots(allocator, db);
        defer store.freeRecords(store.BuildSlotLeaseRecord, allocator, leases);
        has_active_lease = leases.len > 0;
        try db.commit();
        tx_done = true;
    }

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    var it = warm_dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (has_active_lease and (std.mem.startsWith(u8, entry.name, ".tmp-") or std.mem.startsWith(u8, entry.name, ".old-"))) {
            const msg = std.fmt.allocPrint(allocator, "skipped warm cache staging entry '{s}' while build lease is active", .{entry.name}) catch continue;
            warnings.append(allocator, msg) catch allocator.free(msg);
            continue;
        }
        const dup = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(dup);
        try names.append(allocator, dup);
    }

    var purged: usize = 0;
    for (names.items) |name| {
        if (!dry_run) {
            cow.removeSubtree(canon_warm_root, name) catch |err| {
                const msg = std.fmt.allocPrint(allocator, "failed to purge warm cache entry '{s}': {s}", .{ name, @errorName(err) }) catch continue;
                warnings.append(allocator, msg) catch allocator.free(msg);
                continue;
            };
        }
        purged += 1;
    }
    return purged;
}

pub fn cmdGc(env: ExecEnv, args: args_mod.GcArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "gc";
    var ctx = switch (openRepoContextOrErr(env, t_cmd)) {
        .ok => |c| c,
        .exit_code => |code| return code,
    };
    defer ctx.deinit(a);

    const stats = runGcPass(a, env.io, &ctx.db, &ctx.repo, ctx.locks_dir, env.environ_map, null, true, args.purge_tombstones, env.dry_run) catch {
        return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "GC_FAILED", "garbage collection pass failed", false, "");
    };

    var gc_warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (gc_warnings.items) |w| a.free(w);
        gc_warnings.deinit(a);
    }
    var warm_caches_purged: usize = 0;
    if (args.purge_warm_cache) {
        warm_caches_purged = purgeWarmCaches(a, env.io, &ctx.db, ctx.metafs_home, ctx.locks_dir, env.dry_run, &gc_warnings) catch {
            return json_mod.emitError(env.stdout, env.stderr, env.json, .general_error, t_cmd, "WARM_GC_FAILED", "failed to purge warm build caches", false, "");
        };
    }

    if (env.json) {
        json_mod.writeOk(env.stdout, t_cmd, .{
            .dry_run = env.dry_run,
            .purge_tombstones = args.purge_tombstones,
            .purge_warm_cache = args.purge_warm_cache,
            .checkpoints_deleted = stats.checkpoints_deleted,
            .checkpoints_skipped = stats.checkpoints_skipped,
            .tombstones_purged = stats.tombstones_purged,
            .warm_caches_purged = warm_caches_purged,
        }, gc_warnings.items) catch return .general_error;
    } else {
        env.stdout.print("gc (dry_run={}): checkpoints_deleted={d} skipped={d} tombstones_purged={d} warm_caches_purged={d}\n", .{
            env.dry_run, stats.checkpoints_deleted, stats.checkpoints_skipped, stats.tombstones_purged, warm_caches_purged,
        }) catch return .general_error;
        for (gc_warnings.items) |w| {
            env.stderr.print("warning: {s}\n", .{w}) catch {};
        }
    }
    return .ok;
}
