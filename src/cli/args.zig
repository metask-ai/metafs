//! Zero-allocation CLI v2 argument parser for MetaFS (`JSON_SCHEMA_V2`).
//! Hard cut: zero v1 command or flag aliases; removed forms return `CLI_V1_REMOVED`
//! or `FORCE_FLAG_REMOVED` with exact v2 replacement hints.

const std = @import("std");
const core = @import("core");

pub const max_cli_excludes: usize = 64;
pub const max_cli_locks: usize = 16;

pub const LockArg = struct {
    name: []const u8,
    count: u32 = 1,
};

pub const LockArgList = struct {
    items: [max_cli_locks]LockArg = undefined,
    len: usize = 0,

    pub fn append(self: *LockArgList, val: LockArg) bool {
        if (self.len >= max_cli_locks) return false;
        self.items[self.len] = val;
        self.len += 1;
        return true;
    }

    pub fn hasName(self: *const LockArgList, name: []const u8) bool {
        for (self.items[0..self.len]) |it| if (std.mem.eql(u8, it.name, name)) return true;
        return false;
    }

    pub fn slice(self: *const LockArgList) []const LockArg {
        return self.items[0..self.len];
    }
};

pub const ExcludeList = struct {
    items: [max_cli_excludes][]const u8 = undefined,
    len: usize = 0,

    pub fn append(self: *ExcludeList, val: []const u8) bool {
        if (self.len >= max_cli_excludes) return false;
        self.items[self.len] = val;
        self.len += 1;
        return true;
    }

    pub fn slice(self: *const ExcludeList) []const []const u8 {
        return self.items[0..self.len];
    }
};

// ---------------------------------------------------------------------------
// 26 canonical CLI v2 command argument structs
// ---------------------------------------------------------------------------

pub const CreateArgs = struct {
    name: []const u8,
    from: ?[]const u8 = null,
    seeds: ?[]const u8 = null,
    no_snap_source: bool = false,
    require_clean: bool = false,
    copy_build_cache: bool = false,
    config_path: ?[]const u8 = null,
    excludes: ExcludeList = .{},
    allow_cross_fs_copy: bool = false,
};

pub const SnapArgs = struct { ws: []const u8, message: []const u8 };

pub const RestoreArgs = struct {
    ws: []const u8,
    snapshot: []const u8,
    discard_changes: bool = false,
    snap_first: bool = false,
    clean_ignored: bool = false,
    clean_build: bool = false,
};

pub const ExportArgs = struct {
    target: []const u8,
    branch: []const u8,
    message: []const u8,
    onto: ?core.ExportOnto = null,
    overwrite_ref: bool = false,
    allow_branch_namespace: bool = false,
};

pub const RmArgs = struct { ws: []const u8, discard_unexported: bool = false };
pub const PinArgs = struct { snapshot: []const u8, name: []const u8, overwrite_ref: bool = false };
pub const UnpinArgs = struct { name: []const u8 };

pub const ExecArgs = struct {
    ws: []const u8,
    jobs: ?u32 = null,
    no_slot: bool = false,
    locks: LockArgList = .{},
    slot_wait_timeout_s: u64 = 300,
    lock_wait_timeout_s: u64 = 300,
    git_shim: ?core.GitShimMode = null,
    cmd: []const [:0]const u8,
};

pub const LsArgs = struct { deleted: bool = false };
pub const ShowArgs = struct { target: []const u8 };
pub const DiffArgs = struct { target: []const u8, stat_only: bool = false };
pub const RefsArgs = struct { node: ?[]const u8 = null, pins: bool = false };
pub const LeasesArgs = struct {};
pub const OpsArgs = struct { all: bool = false, node: ?[]const u8 = null };

pub const EnvArgs = struct {
    ws: []const u8,
    format: core.EnvFormat = .dotenv,
    jobs: ?u32 = null,
    git_shim: ?core.GitShimMode = null,
};

pub const LogArgs = struct { ws: []const u8, limit: u32 = 20 };

pub const ForkArgs = struct {
    src: []const u8,
    new_name: []const u8,
    seeds: ?[]const u8 = null,
    no_snap_source: bool = false,
    require_clean: bool = false,
    copy_build_cache: bool = false,
    config_path: ?[]const u8 = null,
    excludes: ExcludeList = .{},
    allow_cross_fs_copy: bool = false,
};

pub const TryArgs = struct {
    ws: []const u8,
    message: ?[]const u8 = null,
    jobs: ?u32 = null,
    no_slot: bool = false,
    locks: LockArgList = .{},
    slot_wait_timeout_s: u64 = 300,
    lock_wait_timeout_s: u64 = 300,
    git_shim: ?core.GitShimMode = null,
    cmd: []const [:0]const u8,
};

pub const StatusArgs = struct { ws: []const u8, git_shim: ?core.GitShimMode = null };

pub const InitArgs = struct {
    ws_root: ?[]const u8 = null,
    excludes: ExcludeList = .{},
    allow_cross_fs_copy: bool = false,
};

pub const DoctorArgs = struct { repair: bool = false, rebuild_cache: bool = false };
pub const GcArgs = struct { purge_warm_cache: bool = false };

pub const PoolFs = enum {
    btrfs,
    xfs,

    pub fn asString(self: PoolFs) []const u8 {
        return @tagName(self);
    }

    pub fn minSizeBytes(self: PoolFs) u64 {
        return switch (self) {
            .btrfs => 256 * 1024 * 1024,
            .xfs => 300 * 1024 * 1024,
        };
    }
};

pub const PoolInitArgs = struct {
    size_str: []const u8 = "40G",
    size_bytes: u64 = 40 * 1024 * 1024 * 1024,
    fs: PoolFs = .btrfs,
    path: ?[]const u8 = null,
};

pub const WarmArgs = struct {
    from: ?[]const u8 = null,
    jobs: ?u32 = null,
    no_slot: bool = false,
    locks: LockArgList = .{},
    lock_wait_timeout_s: u64 = 300,
    cmd: []const [:0]const u8 = &.{},
};

pub const LeaseRevokeArgs = struct { slot_id: i64, is_resource_lock: bool = false, ack_unsafe: bool };
pub const ResourcesReleaseArgs = struct { owner_token: []const u8 };
pub const HelpArgs = struct { topic: ?[]const u8 = null, usage: ?[]const u8 = null };
pub const UpdateArgs = struct { version: ?[]const u8 = null, check: bool = false, binary_only: bool = false };

pub const Command = union(enum) {
    version,
    help: HelpArgs,
    update: UpdateArgs,
    create: CreateArgs,
    snap: SnapArgs,
    restore: RestoreArgs,
    @"export": ExportArgs,
    rm: RmArgs,
    pin: PinArgs,
    unpin: UnpinArgs,
    exec: ExecArgs,
    ls: LsArgs,
    show: ShowArgs,
    diff: DiffArgs,
    refs: RefsArgs,
    leases: LeasesArgs,
    ops: OpsArgs,
    env: EnvArgs,
    log: LogArgs,
    fork: ForkArgs,
    @"try": TryArgs,
    status: StatusArgs,
    sys_init: InitArgs,
    sys_doctor: DoctorArgs,
    sys_gc: GcArgs,
    sys_pool_init: PoolInitArgs,
    sys_warm: WarmArgs,
    sys_lease_revoke: LeaseRevokeArgs,
    sys_resources_ls,
    sys_resources_release: ResourcesReleaseArgs,
};

pub fn commandName(cmd: Command) []const u8 {
    return switch (cmd) {
        .sys_init => "sys init",
        .sys_doctor => "sys doctor",
        .sys_gc => "sys gc",
        .sys_pool_init => "sys pool init",
        .sys_warm => "sys warm",
        .sys_lease_revoke => "sys lease revoke",
        .sys_resources_ls => "sys resources ls",
        .sys_resources_release => "sys resources release",
        else => @tagName(cmd),
    };
}

pub const ParsedCli = struct { command: Command, json: bool = false, dry_run: bool = false };

pub const ParseError = struct {
    command: []const u8,
    error_code: []const u8 = "INVALID_ARGUMENT",
    message: []const u8,
    hint: []const u8,
};

pub const ParseResult = union(enum) { ok: ParsedCli, err: ParseError };

pub const usage = struct {
    pub const create = "usage: metafs create <name> [--from <tree|snapshot>] [--seeds <tree|none>] [--no-snap-source] [--require-clean] [--copy-build-cache] [--config <path>] [--exclude <pat>] [--allow-cross-fs-copy] [--dry-run] [--json]";
    pub const snap = "usage: metafs snap <ws> -m <msg> [--dry-run] [--json]";
    pub const restore = "usage: metafs restore <ws> <snapshot> [--discard-changes | --snap-first] [--clean-ignored] [--clean-build] [--dry-run] [--json]";
    pub const export_cmd = "usage: metafs export <ws|snapshot> --branch metafs/<name> -m <msg> [--onto head|base] [--overwrite-ref] [--allow-branch-namespace] [--dry-run] [--json]";
    pub const rm = "usage: metafs rm <ws> [--discard-unexported] [--dry-run] [--json]";
    pub const pin = "usage: metafs pin <snapshot> <name> [--overwrite-ref] [--dry-run] [--json]";
    pub const unpin = "usage: metafs unpin <name> [--dry-run] [--json]";
    pub const exec = "usage: metafs exec <ws> [--jobs N] [--no-slot] [--lock <name>[:count]] [--slot-wait-timeout S] [--lock-wait-timeout S] [--git-shim=readonly|off] [--dry-run] [--json] -- <cmd...>";
    pub const ls = "usage: metafs ls [--deleted] [--json]";
    pub const show = "usage: metafs show <target> [--json]";
    pub const diff = "usage: metafs diff <range|ws> [--stat] [--json]";
    pub const refs = "usage: metafs refs [--node <ws>] [--pins] [--json]";
    pub const leases = "usage: metafs leases [--json]";
    pub const ops = "usage: metafs ops [--all] [--node <ws>] [--json]";
    pub const env = "usage: metafs env <ws> [--format dotenv|sh|json] [--jobs N] [--git-shim=readonly|off] [--json]";
    pub const log = "usage: metafs log <ws> [--limit <N>] [--json]";
    pub const fork = "usage: metafs fork <src> <new> [--seeds <tree|none>] [--no-snap-source] [--require-clean] [--copy-build-cache] [--config <path>] [--exclude <pat>] [--allow-cross-fs-copy] [--dry-run] [--json]";
    pub const try_cmd = "usage: metafs try <ws> [-m <msg>] [--jobs N] [--no-slot] [--lock <name>[:count]] [--slot-wait-timeout S] [--lock-wait-timeout S] [--git-shim=readonly|off] [--dry-run] [--json] -- <cmd...>";
    pub const status = "usage: metafs status <ws> [--git-shim=readonly|off] [--json]";
    pub const sys = "usage: metafs sys <init|doctor|gc|pool init|warm|lease revoke|resources ls|resources release> [flags]";
    pub const sys_init = "usage: metafs sys init [--ws-root <path>] [--exclude pat] [--allow-cross-fs-copy] [--dry-run] [--json]";
    pub const sys_doctor = "usage: metafs sys doctor [--repair] [--rebuild-cache] [--dry-run] [--json]";
    pub const sys_gc = "usage: metafs sys gc [--purge-warm-cache] [--dry-run] [--json]";
    pub const sys_pool_init = "usage: metafs sys pool init [--size <N><M|G|T>] [--fs btrfs|xfs] [--path <dir>] [--dry-run] [--json]";
    pub const sys_warm = "usage: metafs sys warm [<ws>|--from host|<ws>] [--jobs N] [--no-slot] [--lock <name>[:count]] [--lock-wait-timeout S] [--dry-run] [--json] -- <cmd...>";
    pub const sys_lease_revoke = "usage: metafs sys lease revoke <slot_id|lock:<lock_id>> --ack-unsafe [--dry-run] [--json]";
    pub const sys_resources = "usage: metafs sys resources <ls|release <owner_token>> [--json]";
    pub const sys_resources_ls = "usage: metafs sys resources ls [--json]";
    pub const sys_resources_release = "usage: metafs sys resources release <owner_token> [--dry-run] [--json]";
    pub const update = "usage: metafs update [--version <ver>] [--check] [--binary-only] [--dry-run] [--json]";
    pub const help_config = "usage: metafs help config [--json]";
};

// ---------------------------------------------------------------------------
// Shared parsing primitives & error-union FlagCursor
// ---------------------------------------------------------------------------

const default_force_hint = "use --overwrite-ref (export/pin) or --discard-unexported (rm)";

fn fail(cmd: []const u8, msg: []const u8, hint: []const u8) ParseResult {
    return .{ .err = .{ .command = cmd, .message = msg, .hint = hint } };
}

fn failCode(cmd: []const u8, code: []const u8, msg: []const u8, hint: []const u8) ParseResult {
    return .{ .err = .{ .command = cmd, .error_code = code, .message = msg, .hint = hint } };
}

fn isHelpFlag(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "--help") or std.mem.eql(u8, tok, "-h");
}

fn hasJsonBeforeDoubleDash(rest: []const [:0]const u8) bool {
    for (rest) |tok| {
        if (std.mem.eql(u8, tok, "--")) break;
        if (std.mem.eql(u8, tok, "--json")) return true;
    }
    return false;
}

fn helpResult(topic: []const u8, usage_str: []const u8, json_in: bool, rest_after: []const [:0]const u8, dry_run: bool) ParseResult {
    return .{ .ok = .{
        .command = .{ .help = .{ .topic = topic, .usage = usage_str } },
        .json = json_in or hasJsonBeforeDoubleDash(rest_after),
        .dry_run = dry_run,
    } };
}

fn parsePositiveU32(raw: []const u8) ?u32 {
    if (raw.len == 0) return null;
    const n = std.fmt.parseInt(u32, raw, 10) catch return null;
    return if (n == 0) null else n;
}

fn parsePositiveSlotId(raw: []const u8) ?i64 {
    if (raw.len == 0) return null;
    for (raw) |ch| if (ch < '0' or ch > '9') return null;
    const id = std.fmt.parseInt(i64, raw, 10) catch return null;
    return if (id <= 0) null else id;
}

fn parseLockArg(raw: []const u8) ?LockArg {
    if (std.mem.indexOfScalar(u8, raw, ':')) |idx| {
        const name = raw[0..idx];
        if (!core.validateLockName(name)) return null;
        return .{ .name = name, .count = parsePositiveU32(raw[idx + 1 ..]) orelse return null };
    }
    return if (core.validateLockName(raw)) .{ .name = raw, .count = 1 } else null;
}

pub fn parsePoolSizeBytes(raw: []const u8) ?u64 {
    if (raw.len < 2) return null;
    const mult: u64 = switch (raw[raw.len - 1]) {
        'M', 'm' => 1024 * 1024,
        'G', 'g' => 1024 * 1024 * 1024,
        'T', 't' => 1024 * 1024 * 1024 * 1024,
        else => return null,
    };
    const digits = raw[0 .. raw.len - 1];
    for (digits) |ch| if (ch < '0' or ch > '9') return null;
    const count = std.fmt.parseInt(u64, digits, 10) catch return null;
    return if (count == 0) null else std.math.mul(u64, count, mult) catch null;
}

pub fn normalizeReleaseVersion(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const ver = if (trimmed.len > 0 and trimmed[0] == 'v') trimmed[1..] else trimmed;
    if (ver.len == 0 or ver.len > 64 or ver[0] == '.' or std.mem.indexOf(u8, ver, "..") != null) return null;
    for (ver) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '+' or ch == '-')) return null;
    }
    return ver;
}

const CursorDone = error{CursorDone};

const FlagCursor = struct {
    cmd: []const u8,
    topic: []const u8,
    usage_str: []const u8,
    rest: []const [:0]const u8,
    idx: usize = 0,
    json: bool,
    dry_run: bool,
    force_hint: []const u8 = default_force_hint,
    allow_force_err: bool = true,
    early_result: ?ParseResult = null,

    fn tail(self: *const FlagCursor) []const [:0]const u8 {
        return self.rest[self.idx..];
    }

    fn stop(self: *FlagCursor, res: ParseResult) CursorDone {
        self.early_result = res;
        return error.CursorDone;
    }

    fn stopErr(self: *FlagCursor, msg: []const u8, hint: []const u8) CursorDone {
        return self.stop(fail(self.cmd, msg, hint));
    }

    fn stopCode(self: *FlagCursor, code: []const u8, msg: []const u8, hint: []const u8) CursorDone {
        return self.stop(failCode(self.cmd, code, msg, hint));
    }

    /// Advances past `--json`/`--dry-run`, terminates on `-h`/`--help` (or `--force`),
    /// and returns the next command-specific token (stopping before `--` if `stop_at_dd`).
    fn nextArg(self: *FlagCursor, comptime stop_at_dd: bool) CursorDone!?[:0]const u8 {
        while (self.idx < self.rest.len) {
            const tok = self.rest[self.idx];
            self.idx += 1;
            if (stop_at_dd and std.mem.eql(u8, tok, "--")) return tok;
            if (isHelpFlag(tok)) return self.stop(helpResult(self.topic, self.usage_str, self.json, self.tail(), self.dry_run));
            if (std.mem.eql(u8, tok, "--json")) {
                self.json = true;
                continue;
            }
            if (std.mem.eql(u8, tok, "--dry-run")) {
                self.dry_run = true;
                continue;
            }
            if (self.allow_force_err and std.mem.eql(u8, tok, "--force")) {
                return self.stopCode("FORCE_FLAG_REMOVED", "--force was removed in CLI v2", self.force_hint);
            }
            return tok;
        }
        return null;
    }

    fn takeNonEmpty(self: *FlagCursor, missing_msg: []const u8, hint: []const u8) CursorDone![]const u8 {
        if (self.idx >= self.rest.len or self.rest[self.idx].len == 0) return self.stopErr(missing_msg, hint);
        const v = self.rest[self.idx];
        self.idx += 1;
        return v;
    }

    fn takeRaw(self: *FlagCursor, missing_msg: []const u8, hint: []const u8) CursorDone![]const u8 {
        if (self.idx >= self.rest.len) return self.stopErr(missing_msg, hint);
        const v = self.rest[self.idx];
        self.idx += 1;
        return v;
    }

    fn finish(self: *const FlagCursor, command: Command) ParseResult {
        return .{ .ok = .{ .command = command, .json = self.json, .dry_run = self.dry_run } };
    }
};

fn unwrapCursor(cur: *const FlagCursor, res: CursorDone!ParseResult) ParseResult {
    return res catch cur.early_result.?;
}

const CreateCommonOpts = struct {
    seeds: ?[]const u8 = null,
    no_snap_source: bool = false,
    require_clean: bool = false,
    copy_build_cache: bool = false,
    config_path: ?[]const u8 = null,
    excludes: ExcludeList = .{},
    allow_cross_fs_copy: bool = false,
};

fn stepExcludeOrCrossFs(excludes: *ExcludeList, allow_cross_fs: *bool, cur: *FlagCursor, tok: []const u8) CursorDone!bool {
    if (std.mem.eql(u8, tok, "--allow-cross-fs-copy")) {
        allow_cross_fs.* = true;
        return true;
    }
    if (std.mem.eql(u8, tok, "--exclude")) {
        const v = try cur.takeNonEmpty("missing value for --exclude", "pass --exclude <pattern>");
        if (!excludes.append(v)) return cur.stopErr("too many --exclude flags", "limit --exclude to 64 patterns");
        return true;
    }
    return false;
}

fn stepCreateCommon(opts: *CreateCommonOpts, cur: *FlagCursor, tok: []const u8) CursorDone!bool {
    if (try stepExcludeOrCrossFs(&opts.excludes, &opts.allow_cross_fs_copy, cur, tok)) return true;
    if (std.mem.eql(u8, tok, "--no-snap-source")) {
        opts.no_snap_source = true;
        return true;
    }
    if (std.mem.eql(u8, tok, "--require-clean")) {
        opts.require_clean = true;
        return true;
    }
    if (std.mem.eql(u8, tok, "--copy-build-cache")) {
        opts.copy_build_cache = true;
        return true;
    }
    if (std.mem.eql(u8, tok, "--seeds")) {
        opts.seeds = try cur.takeNonEmpty("missing value for --seeds", "pass --seeds <tree|none>");
        return true;
    }
    if (std.mem.eql(u8, tok, "--config")) {
        opts.config_path = try cur.takeNonEmpty("missing value for --config", "pass --config <path>");
        return true;
    }
    return false;
}

const ExecCommonOpts = struct {
    jobs: ?u32 = null,
    no_slot: bool = false,
    locks: LockArgList = .{},
    slot_wait_timeout_s: u64 = 300,
    lock_wait_timeout_s: u64 = 300,
    git_shim: ?core.GitShimMode = null,
};

fn stepJobsOrGitShim(jobs: ?*?u32, git_shim: *?core.GitShimMode, allow_git_shim: bool, cur: *FlagCursor, tok: []const u8) CursorDone!bool {
    if (jobs) |jp| if (std.mem.eql(u8, tok, "--jobs")) {
        const v = try cur.takeNonEmpty("missing value for --jobs", "pass --jobs <N>");
        jp.* = parsePositiveU32(v) orelse return cur.stopErr(v, "--jobs must be a positive integer >= 1");
        return true;
    };
    if (!allow_git_shim) return false;
    if (std.mem.startsWith(u8, tok, "--git-shim=") or std.mem.eql(u8, tok, "--git-shim")) {
        const raw = if (std.mem.startsWith(u8, tok, "--git-shim="))
            tok["--git-shim=".len..]
        else
            try cur.takeNonEmpty("missing value for --git-shim", "pass --git-shim=readonly|off");
        git_shim.* = core.GitShimMode.fromString(raw) orelse return cur.stopErr(raw, "expected --git-shim=readonly or --git-shim=off");
        return true;
    }
    return false;
}

fn stepExecCommon(opts: *ExecCommonOpts, allow_slot_and_shim: bool, cur: *FlagCursor, tok: []const u8) CursorDone!bool {
    if (try stepJobsOrGitShim(&opts.jobs, &opts.git_shim, allow_slot_and_shim, cur, tok)) return true;
    if (std.mem.eql(u8, tok, "--no-slot")) {
        opts.no_slot = true;
        return true;
    }
    if (std.mem.eql(u8, tok, "--lock")) {
        const v = try cur.takeNonEmpty("missing value for --lock", "pass --lock <name>[:count]");
        const pl = parseLockArg(v) orelse return cur.stopErr(v, "expected --lock <name>[:count] with valid name and count >= 1");
        if (opts.locks.hasName(pl.name)) return cur.stopErr(v, "duplicate --lock name");
        if (!opts.locks.append(pl)) return cur.stopErr(v, "too many --lock flags (max 16)");
        return true;
    }
    if (std.mem.eql(u8, tok, "--lock-wait-timeout")) {
        const v = try cur.takeNonEmpty("missing value for --lock-wait-timeout", "pass --lock-wait-timeout <seconds>");
        opts.lock_wait_timeout_s = std.fmt.parseInt(u64, v, 10) catch return cur.stopErr(v, "expected non-negative integer seconds");
        return true;
    }
    if (allow_slot_and_shim) {
        if (std.mem.eql(u8, tok, "--strict-cache")) return cur.stopErr("--strict-cache was removed in v2.0.0", "remove --strict-cache; configure declarative warm_dirs in .metafs.json");
        if (std.mem.eql(u8, tok, "--slot-wait-timeout")) {
            const v = try cur.takeNonEmpty("missing value for --slot-wait-timeout", "pass --slot-wait-timeout <seconds>");
            opts.slot_wait_timeout_s = std.fmt.parseInt(u64, v, 10) catch return cur.stopErr(v, "expected non-negative integer seconds");
            return true;
        }
    }
    return false;
}

// ---------------------------------------------------------------------------
// Top-level dispatch & compact v1 command lookup
// ---------------------------------------------------------------------------

fn removedTopLevelHint(cmd_name: []const u8) ?[]const u8 {
    const map = [_]struct { []const u8, []const u8 }{
        .{ "list", "use: ls [--deleted]" },
        .{ "checkpoint", "use: snap <ws> -m <msg>" },
        .{ "commit", "use: export <ws|snapshot> --branch metafs/<name> -m <msg> [--onto head|base] [--overwrite-ref]" },
        .{ "init", "use: sys init" },
        .{ "doctor", "use: sys doctor [--repair] [--rebuild-cache]" },
        .{ "gc", "use: sys gc [--purge-warm-cache]" },
        .{ "warm", "use: sys warm <ws>" },
        .{ "pool", "use: sys pool init" },
        .{ "rollback", "use: restore <ws> <snapshot> [--discard-changes|--snap-first]" },
        .{ "tree", "use: ls [--deleted] or refs" },
    };
    for (map) |m| if (std.mem.eql(u8, cmd_name, m[0])) return m[1];
    return null;
}

pub fn parse(args: []const [:0]const u8) ParseResult {
    if (args.len <= 1) return .{ .ok = .{ .command = .{ .help = .{} } } };

    var json = false;
    var dry_run = false;
    var cmd_idx: ?usize = null;

    for (args[1..], 1..) |a, i| {
        if (std.mem.eql(u8, a, "--json")) json = true else if (std.mem.eql(u8, a, "--dry-run")) dry_run = true else if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-V")) return parseVersionOrHelp(args[i + 1 ..], .version, json, dry_run) else if (isHelpFlag(a)) return parseVersionOrHelp(args[i + 1 ..], .{ .help = .{} }, json, dry_run) else if (std.mem.eql(u8, a, "--force")) return failCode("cli", "FORCE_FLAG_REMOVED", "--force was removed in CLI v2", "use --overwrite-ref (export/pin), --discard-unexported (rm), or --discard-changes/--snap-first (restore)") else if (std.mem.startsWith(u8, a, "-")) return fail("cli", a, "run `metafs --help` for supported commands and flags") else {
            cmd_idx = i;
            break;
        }
    }

    const start = cmd_idx orelse return .{ .ok = .{ .command = .{ .help = .{} }, .json = json, .dry_run = dry_run } };
    const cmd_name = args[start];
    const rest = args[start + 1 ..];

    if (removedTopLevelHint(cmd_name)) |hint| return failCode(cmd_name, "CLI_V1_REMOVED", "v1 command was removed in CLI v2", hint);
    if (std.mem.eql(u8, cmd_name, "help")) return parseHelpSubcommand(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "version")) return parseVersionOrHelp(rest, .version, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "create")) return parseCreateOrFork(false, rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "fork")) return parseCreateOrFork(true, rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "snap")) return runCur("snap", "snap", usage.snap, rest, json, dry_run, null, parseSnap);
    if (std.mem.eql(u8, cmd_name, "restore")) return runCur("restore", "restore", usage.restore, rest, json, dry_run, "use --discard-changes or --snap-first", parseRestore);
    if (std.mem.eql(u8, cmd_name, "export")) return runCur("export", "export", usage.export_cmd, rest, json, dry_run, "use --overwrite-ref instead of --force", parseExport);
    if (std.mem.eql(u8, cmd_name, "rm")) return runCur("rm", "rm", usage.rm, rest, json, dry_run, "use --discard-unexported instead of --force", parseRm);
    if (std.mem.eql(u8, cmd_name, "pin")) return runCur("pin", "pin", usage.pin, rest, json, dry_run, "use --overwrite-ref instead of --force", parsePin);
    if (std.mem.eql(u8, cmd_name, "unpin")) return parseSinglePosCmd("unpin", usage.unpin, "missing <name> argument", rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "show")) return parseSinglePosCmd("show", usage.show, "missing <target> argument", rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "status")) return parseSinglePosCmd("status", usage.status, "missing <ws> argument", rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "exec")) return parseExecOrTry(false, rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "try")) return parseExecOrTry(true, rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "ls")) return runCur("ls", "ls", usage.ls, rest, json, dry_run, null, parseLs);
    if (std.mem.eql(u8, cmd_name, "diff")) return runCur("diff", "diff", usage.diff, rest, json, dry_run, null, parseDiff);
    if (std.mem.eql(u8, cmd_name, "refs")) return parseRefsOrOps(false, rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "ops")) return parseRefsOrOps(true, rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "leases")) return runCur("leases", "leases", usage.leases, rest, json, dry_run, "use `metafs sys lease revoke <slot_id> --ack-unsafe`", parseLeases);
    if (std.mem.eql(u8, cmd_name, "env")) return runCur("env", "env", usage.env, rest, json, dry_run, null, parseEnv);
    if (std.mem.eql(u8, cmd_name, "log")) return runCur("log", "log", usage.log, rest, json, dry_run, null, parseLog);
    if (std.mem.eql(u8, cmd_name, "sys")) return runCur("sys", "sys", usage.sys, rest, json, dry_run, "use --overwrite-ref (export/pin), --discard-unexported (rm), or --ack-unsafe (sys lease revoke)", parseSys);
    if (std.mem.eql(u8, cmd_name, "update")) return runCur("update", "update", usage.update, rest, json, dry_run, "use --version <ver> to pin or reinstall a specific release", parseUpdate);
    return fail("cli", cmd_name, "run `metafs --help` for supported commands");
}

fn runCur(
    cmd: []const u8,
    topic: []const u8,
    usage_str: []const u8,
    rest: []const [:0]const u8,
    json_in: bool,
    dry_in: bool,
    force_hint: ?[]const u8,
    comptime body: fn (*FlagCursor) CursorDone!ParseResult,
) ParseResult {
    var cur: FlagCursor = .{
        .cmd = cmd,
        .topic = topic,
        .usage_str = usage_str,
        .rest = rest,
        .json = json_in,
        .dry_run = dry_in,
        .force_hint = force_hint orelse default_force_hint,
    };
    return unwrapCursor(&cur, body(&cur));
}

fn subcommandUsage(cmd_name: []const u8, rest: []const []const u8) ?HelpArgs {
    const top_topics = [_]struct { []const u8, []const u8 }{
        .{ "create", usage.create },     .{ "snap", usage.snap },     .{ "restore", usage.restore },
        .{ "export", usage.export_cmd }, .{ "rm", usage.rm },         .{ "pin", usage.pin },
        .{ "unpin", usage.unpin },       .{ "exec", usage.exec },     .{ "ls", usage.ls },
        .{ "show", usage.show },         .{ "diff", usage.diff },     .{ "refs", usage.refs },
        .{ "leases", usage.leases },     .{ "ops", usage.ops },       .{ "env", usage.env },
        .{ "log", usage.log },           .{ "fork", usage.fork },     .{ "try", usage.try_cmd },
        .{ "status", usage.status },     .{ "update", usage.update }, .{ "config", usage.help_config },
    };
    for (top_topics) |t| if (std.mem.eql(u8, cmd_name, t[0])) return if (rest.len == 0) .{ .topic = t[0], .usage = t[1] } else null;
    if (!std.mem.eql(u8, cmd_name, "sys")) return null;
    if (rest.len == 0) return .{ .topic = "sys", .usage = usage.sys };
    const sub = rest[0];
    const single_sys = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "init", "sys init", usage.sys_init },
        .{ "doctor", "sys doctor", usage.sys_doctor },
        .{ "gc", "sys gc", usage.sys_gc },
        .{ "warm", "sys warm", usage.sys_warm },
    };
    for (single_sys) |s| if (std.mem.eql(u8, sub, s[0])) return if (rest.len == 1) .{ .topic = s[1], .usage = s[2] } else null;
    if (std.mem.eql(u8, sub, "pool")) return if (rest.len == 1) .{ .topic = "sys pool", .usage = usage.sys_pool_init } else if (rest.len == 2 and std.mem.eql(u8, rest[1], "init")) .{ .topic = "sys pool init", .usage = usage.sys_pool_init } else null;
    if (std.mem.eql(u8, sub, "lease")) return if (rest.len == 1) .{ .topic = "sys lease", .usage = usage.sys_lease_revoke } else if (rest.len == 2 and std.mem.eql(u8, rest[1], "revoke")) .{ .topic = "sys lease revoke", .usage = usage.sys_lease_revoke } else null;
    if (std.mem.eql(u8, sub, "resources")) {
        if (rest.len == 1) return .{ .topic = "sys resources", .usage = usage.sys_resources };
        if (rest.len == 2 and std.mem.eql(u8, rest[1], "ls")) return .{ .topic = "sys resources ls", .usage = usage.sys_resources_ls };
        if (rest.len == 2 and std.mem.eql(u8, rest[1], "release")) return .{ .topic = "sys resources release", .usage = usage.sys_resources_release };
    }
    return null;
}

fn parseHelpSubcommand(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var topic_toks: [3][]const u8 = undefined;
    var topic_len: usize = 0;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--json")) json = true else if (std.mem.eql(u8, a, "--dry-run")) dry_run = true else if (isHelpFlag(a)) {} else if (std.mem.eql(u8, a, "--force")) return failCode("cli", "FORCE_FLAG_REMOVED", "--force was removed in CLI v2", default_force_hint) else if (std.mem.startsWith(u8, a, "-")) return fail("cli", a, "run `metafs --help` for supported flags") else if (topic_len < topic_toks.len) {
            topic_toks[topic_len] = a;
            topic_len += 1;
        } else return fail("cli", a, "run `metafs --help` for supported commands");
    }
    if (topic_len == 0) return .{ .ok = .{ .command = .{ .help = .{} }, .json = json, .dry_run = dry_run } };
    if (subcommandUsage(topic_toks[0], topic_toks[1..topic_len])) |h| return .{ .ok = .{ .command = .{ .help = h }, .json = json, .dry_run = dry_run } };
    return fail("cli", topic_toks[topic_len - 1], "run `metafs --help` for supported commands");
}

fn parseVersionOrHelp(rest: []const [:0]const u8, cmd: Command, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--json")) json = true else if (std.mem.eql(u8, a, "--dry-run")) dry_run = true else if (std.mem.eql(u8, a, "--force")) return failCode("cli", "FORCE_FLAG_REMOVED", "--force was removed in CLI v2", default_force_hint) else if (isHelpFlag(a) or std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-V")) {} else return fail("cli", a, "run `metafs --help` for supported flags");
    }
    return .{ .ok = .{ .command = cmd, .json = json, .dry_run = dry_run } };
}

// ---------------------------------------------------------------------------
// Subcommand parsers over FlagCursor
// ---------------------------------------------------------------------------

fn parseCreateOrFork(comptime is_fork: bool, rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const cmd = if (is_fork) "fork" else "create";
    const u = if (is_fork) usage.fork else usage.create;
    return runCur(cmd, cmd, u, rest, json_in, dry_in, "remove conflicting workspace with `metafs rm <ws> [--discard-unexported]` or choose a new name", struct {
        fn run(c: *FlagCursor) CursorDone!ParseResult {
            var p1: ?[]const u8 = null;
            var p2: ?[]const u8 = null;
            var from: ?[]const u8 = null;
            var common: CreateCommonOpts = .{};
            while (try c.nextArg(false)) |a| {
                if (is_fork and (std.mem.eql(u8, a, "--at") or std.mem.startsWith(u8, a, "--at="))) {
                    return c.stopCode("CLI_V1_REMOVED", "--at was removed in CLI v2", "use: create <child> --from <parent>@<sel> [--seeds <tree>|none]");
                }
                if (try stepCreateCommon(&common, c, a)) continue;
                if (!is_fork and std.mem.eql(u8, a, "--from")) from = try c.takeNonEmpty("missing value for --from", "pass --from <tree|snapshot>") else if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, u) else if (p1 == null) p1 = a else if (is_fork and p2 == null) p2 = a else return c.stopErr(a, "unexpected extra positional argument");
            }
            if (is_fork) {
                return c.finish(.{ .fork = .{ .src = p1 orelse return c.stopErr("missing <src> argument", u), .new_name = p2 orelse return c.stopErr("missing <new> argument", u), .seeds = common.seeds, .no_snap_source = common.no_snap_source, .require_clean = common.require_clean, .copy_build_cache = common.copy_build_cache, .config_path = common.config_path, .excludes = common.excludes, .allow_cross_fs_copy = common.allow_cross_fs_copy } });
            }
            return c.finish(.{ .create = .{ .name = p1 orelse return c.stopErr("missing workspace <name>", u), .from = from, .seeds = common.seeds, .no_snap_source = common.no_snap_source, .require_clean = common.require_clean, .copy_build_cache = common.copy_build_cache, .config_path = common.config_path, .excludes = common.excludes, .allow_cross_fs_copy = common.allow_cross_fs_copy } });
        }
    }.run);
}

fn parseSnap(c: *FlagCursor) CursorDone!ParseResult {
    var ws: ?[]const u8 = null;
    var msg: ?[]const u8 = null;
    while (try c.nextArg(false)) |a| {
        if (std.mem.eql(u8, a, "-m") or std.mem.eql(u8, a, "--message")) msg = try c.takeRaw("missing value for -m", "pass -m <msg>") else if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, usage.snap) else if (ws == null) ws = a else return c.stopErr(a, "unexpected extra positional argument");
    }
    const target = ws orelse return c.stopErr("missing <ws> argument", usage.snap);
    const message = msg orelse return c.stopErr("missing -m <msg>", "pass -m <msg>");
    if (message.len == 0) return c.stopErr("snapshot message cannot be empty", "pass a non-empty -m <msg>");
    return c.finish(.{ .snap = .{ .ws = target, .message = message } });
}

fn parseRestore(c: *FlagCursor) CursorDone!ParseResult {
    var ws: ?[]const u8 = null;
    var snapshot: ?[]const u8 = null;
    var out: RestoreArgs = .{ .ws = "", .snapshot = "" };
    while (try c.nextArg(false)) |a| {
        if (std.mem.eql(u8, a, "--discard-changes")) out.discard_changes = true else if (std.mem.eql(u8, a, "--snap-first")) out.snap_first = true else if (std.mem.eql(u8, a, "--clean-ignored")) out.clean_ignored = true else if (std.mem.eql(u8, a, "--clean-build")) out.clean_build = true else if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, usage.restore) else if (ws == null) ws = a else if (snapshot == null) snapshot = a else return c.stopErr(a, "unexpected extra positional argument");
    }
    if (out.discard_changes and out.snap_first) return c.stopCode("MUTUALLY_EXCLUSIVE_FLAGS", "--discard-changes and --snap-first cannot be used together", "pass either --discard-changes or --snap-first, not both");
    out.ws = ws orelse return c.stopErr("missing <ws> argument", usage.restore);
    out.snapshot = snapshot orelse return c.stopErr("missing <snapshot> argument", usage.restore);
    return c.finish(.{ .restore = out });
}

fn parseExport(c: *FlagCursor) CursorDone!ParseResult {
    var target: ?[]const u8 = null;
    var branch: ?[]const u8 = null;
    var msg: ?[]const u8 = null;
    var onto: ?core.ExportOnto = null;
    var overwrite_ref = false;
    var allow_ns = false;
    while (try c.nextArg(false)) |a| {
        if (std.mem.eql(u8, a, "--overwrite-ref")) overwrite_ref = true else if (std.mem.eql(u8, a, "--allow-branch-namespace")) allow_ns = true else if (std.mem.eql(u8, a, "--branch")) branch = try c.takeNonEmpty("missing value for --branch", "pass --branch <name>") else if (std.mem.eql(u8, a, "-m") or std.mem.eql(u8, a, "--message")) msg = try c.takeRaw("missing value for -m", "pass -m <msg>") else if (std.mem.eql(u8, a, "--onto")) {
            const v = try c.takeNonEmpty("missing value for --onto", "pass --onto head or --onto base");
            onto = if (std.mem.eql(u8, v, "head")) .head else if (std.mem.eql(u8, v, "base")) .base else return c.stopErr(v, "expected --onto head or --onto base");
        } else if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, usage.export_cmd) else if (target == null) target = a else return c.stopErr(a, "unexpected extra positional argument");
    }
    const tgt = target orelse return c.stopErr("missing <ws|snapshot> argument", usage.export_cmd);
    const br = branch orelse return c.stopErr("missing --branch <name>", "pass --branch <name>");
    const message = msg orelse return c.stopErr("missing -m <msg>", "pass -m <msg>");
    if (message.len == 0) return c.stopErr("export message cannot be empty", "pass a non-empty -m <msg>");
    return c.finish(.{ .@"export" = .{ .target = tgt, .branch = br, .message = message, .onto = onto, .overwrite_ref = overwrite_ref, .allow_branch_namespace = allow_ns } });
}

fn parseSinglePosCmd(comptime cmd: []const u8, comptime u: []const u8, comptime missing_msg: []const u8, rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    return runCur(cmd, cmd, u, rest, json_in, dry_in, null, struct {
        fn run(c: *FlagCursor) CursorDone!ParseResult {
            var pos: ?[]const u8 = null;
            var git_shim: ?core.GitShimMode = null;
            while (try c.nextArg(false)) |a| {
                if (comptime std.mem.eql(u8, cmd, "status")) if (try stepJobsOrGitShim(null, &git_shim, true, c, a)) continue;
                if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, u);
                if (pos == null) pos = a else return c.stopErr(a, "unexpected extra positional argument");
            }
            const v = pos orelse return c.stopErr(missing_msg, u);
            if (comptime std.mem.eql(u8, cmd, "unpin")) return c.finish(.{ .unpin = .{ .name = v } });
            if (comptime std.mem.eql(u8, cmd, "show")) return c.finish(.{ .show = .{ .target = v } });
            return c.finish(.{ .status = .{ .ws = v, .git_shim = git_shim } });
        }
    }.run);
}

fn parseRm(c: *FlagCursor) CursorDone!ParseResult {
    var ws: ?[]const u8 = null;
    var discard = false;
    while (try c.nextArg(false)) |a| {
        if (std.mem.eql(u8, a, "--discard-unexported")) discard = true else if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, usage.rm) else if (ws == null) ws = a else return c.stopErr(a, "unexpected extra positional argument");
    }
    return c.finish(.{ .rm = .{ .ws = ws orelse return c.stopErr("missing <ws> argument", usage.rm), .discard_unexported = discard } });
}

fn parsePin(c: *FlagCursor) CursorDone!ParseResult {
    var snapshot: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var overwrite_ref = false;
    while (try c.nextArg(false)) |a| {
        if (std.mem.eql(u8, a, "--overwrite-ref")) overwrite_ref = true else if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, usage.pin) else if (snapshot == null) snapshot = a else if (name == null) name = a else return c.stopErr(a, "unexpected extra positional argument");
    }
    return c.finish(.{ .pin = .{ .snapshot = snapshot orelse return c.stopErr("missing <snapshot> argument", usage.pin), .name = name orelse return c.stopErr("missing <name> argument", usage.pin), .overwrite_ref = overwrite_ref } });
}

fn parseExecOrTry(comptime is_try: bool, rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const cmd = if (is_try) "try" else "exec";
    const u = if (is_try) usage.try_cmd else usage.exec;
    return runCur(cmd, cmd, u, rest, json_in, dry_in, "pass --force after `--` if it is meant for the child command", struct {
        fn run(c: *FlagCursor) CursorDone!ParseResult {
            var ws: ?[]const u8 = null;
            var message: ?[]const u8 = null;
            var common: ExecCommonOpts = .{};
            var cmd_slice: []const [:0]const u8 = &.{};
            while (try c.nextArg(true)) |a| {
                if (std.mem.eql(u8, a, "--")) {
                    cmd_slice = c.tail();
                    break;
                }
                if (is_try and (std.mem.eql(u8, a, "-m") or std.mem.eql(u8, a, "--message"))) {
                    const v = try c.takeRaw("missing value for -m", "pass -m <msg>");
                    if (v.len == 0) return c.stopErr("pre-snap message cannot be empty", "pass a non-empty -m <msg>");
                    message = v;
                    continue;
                }
                if (try stepExecCommon(&common, true, c, a)) continue;
                if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, u);
                if (ws == null) ws = a else return c.stopErr(a, "separate child command with `--`");
            }
            const target = ws orelse return c.stopErr("missing <ws> argument", u);
            if (cmd_slice.len == 0) return c.stopErr("missing command after `--`", u);
            if (is_try) {
                return c.finish(.{ .@"try" = .{ .ws = target, .message = message, .jobs = common.jobs, .no_slot = common.no_slot, .locks = common.locks, .slot_wait_timeout_s = common.slot_wait_timeout_s, .lock_wait_timeout_s = common.lock_wait_timeout_s, .git_shim = common.git_shim, .cmd = cmd_slice } });
            }
            return c.finish(.{ .exec = .{ .ws = target, .jobs = common.jobs, .no_slot = common.no_slot, .locks = common.locks, .slot_wait_timeout_s = common.slot_wait_timeout_s, .lock_wait_timeout_s = common.lock_wait_timeout_s, .git_shim = common.git_shim, .cmd = cmd_slice } });
        }
    }.run);
}

fn parseLs(c: *FlagCursor) CursorDone!ParseResult {
    var deleted = false;
    while (try c.nextArg(false)) |a| {
        if (std.mem.eql(u8, a, "--deleted")) deleted = true else return c.stopErr(a, usage.ls);
    }
    return c.finish(.{ .ls = .{ .deleted = deleted } });
}

fn parseDiff(c: *FlagCursor) CursorDone!ParseResult {
    var target: ?[]const u8 = null;
    var stat_only = false;
    while (try c.nextArg(false)) |a| {
        if (std.mem.eql(u8, a, "--against") or std.mem.startsWith(u8, a, "--against=")) {
            return c.stopCode("CLI_V1_REMOVED", "--against was removed in CLI v2", "use: diff <ws>@<sel>..<ws>");
        } else if (std.mem.eql(u8, a, "--stat")) stat_only = true else if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, usage.diff) else if (target == null) target = a else return c.stopErr(a, "unexpected extra positional argument");
    }
    return c.finish(.{ .diff = .{ .target = target orelse return c.stopErr("missing <range|ws> argument", usage.diff), .stat_only = stat_only } });
}

fn parseRefsOrOps(comptime is_ops: bool, rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const cmd = if (is_ops) "ops" else "refs";
    const u = if (is_ops) usage.ops else usage.refs;
    const bool_flag = if (is_ops) "--all" else "--pins";
    return runCur(cmd, cmd, u, rest, json_in, dry_in, null, struct {
        fn run(c: *FlagCursor) CursorDone!ParseResult {
            var node: ?[]const u8 = null;
            var flag = false;
            while (try c.nextArg(false)) |a| {
                if (std.mem.eql(u8, a, bool_flag)) flag = true else if (std.mem.eql(u8, a, "--node")) node = try c.takeNonEmpty("missing value for --node", "pass --node <ws>") else return c.stopErr(a, u);
            }
            return if (is_ops) c.finish(.{ .ops = .{ .all = flag, .node = node } }) else c.finish(.{ .refs = .{ .node = node, .pins = flag } });
        }
    }.run);
}

fn parseLeases(c: *FlagCursor) CursorDone!ParseResult {
    if (try c.nextArg(false)) |a| return c.stopErr(a, usage.leases);
    return c.finish(.{ .leases = .{} });
}

fn parseEnv(c: *FlagCursor) CursorDone!ParseResult {
    var ws: ?[]const u8 = null;
    var format: core.EnvFormat = .dotenv;
    var jobs: ?u32 = null;
    var git_shim: ?core.GitShimMode = null;
    while (try c.nextArg(false)) |a| {
        if (try stepJobsOrGitShim(&jobs, &git_shim, true, c, a)) continue;
        if (std.mem.eql(u8, a, "--strict-cache")) return c.stopErr("--strict-cache was removed in v2.0.0", "remove --strict-cache");
        if (std.mem.eql(u8, a, "--format")) {
            const v = try c.takeNonEmpty("missing value for --format", "pass --format dotenv|sh|json");
            format = if (std.mem.eql(u8, v, "dotenv")) .dotenv else if (std.mem.eql(u8, v, "sh")) .sh else if (std.mem.eql(u8, v, "json")) .json else return c.stopErr(v, "expected dotenv, sh, or json");
        } else if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, usage.env) else if (ws == null) ws = a else return c.stopErr(a, "unexpected extra positional argument");
    }
    return c.finish(.{ .env = .{ .ws = ws orelse return c.stopErr("missing <ws> argument", usage.env), .format = format, .jobs = jobs, .git_shim = git_shim } });
}

fn parseLog(c: *FlagCursor) CursorDone!ParseResult {
    var ws: ?[]const u8 = null;
    var limit: u32 = 20;
    while (try c.nextArg(false)) |a| {
        if (std.mem.startsWith(u8, a, "--limit=") or std.mem.eql(u8, a, "--limit")) {
            const raw = if (std.mem.startsWith(u8, a, "--limit=")) a["--limit=".len..] else try c.takeNonEmpty("missing value for --limit", "pass --limit <1..500>");
            const parsed_lim = parsePositiveU32(raw) orelse return c.stopErr(raw, "--limit must be an integer between 1 and 500");
            if (parsed_lim > 500) return c.stopErr(raw, "--limit must be an integer between 1 and 500");
            limit = parsed_lim;
        } else if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, usage.log) else if (ws == null) ws = a else return c.stopErr(a, "unexpected extra positional argument");
    }
    return c.finish(.{ .log = .{ .ws = ws orelse return c.stopErr("missing <ws> argument", usage.log), .limit = limit } });
}

fn parseSys(c: *FlagCursor) CursorDone!ParseResult {
    while (try c.nextArg(false)) |a| {
        if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, usage.sys);
        const sub_rest = c.tail();
        if (std.mem.eql(u8, a, "init")) return runCur("sys init", "sys init", usage.sys_init, sub_rest, c.json, c.dry_run, null, parseSysInit);
        if (std.mem.eql(u8, a, "doctor")) return runCur("sys doctor", "sys doctor", usage.sys_doctor, sub_rest, c.json, c.dry_run, "use `metafs sys lease revoke <slot_id> --ack-unsafe`", parseSysDoctor);
        if (std.mem.eql(u8, a, "gc")) return runCur("sys gc", "sys gc", usage.sys_gc, sub_rest, c.json, c.dry_run, null, parseSysGc);
        if (std.mem.eql(u8, a, "pool")) return runCur("sys pool init", "sys pool", usage.sys_pool_init, sub_rest, c.json, c.dry_run, null, parseSysPool);
        if (std.mem.eql(u8, a, "warm")) return runCur("sys warm", "sys warm", usage.sys_warm, sub_rest, c.json, c.dry_run, null, parseSysWarm);
        if (std.mem.eql(u8, a, "lease")) return runCur("sys lease revoke", "sys lease", usage.sys_lease_revoke, sub_rest, c.json, c.dry_run, "use --ack-unsafe instead of --force", parseSysLease);
        if (std.mem.eql(u8, a, "resources")) {
            var rcur: FlagCursor = .{ .cmd = "sys resources", .topic = "sys resources", .usage_str = usage.sys_resources, .rest = sub_rest, .json = c.json, .dry_run = c.dry_run, .allow_force_err = false };
            return unwrapCursor(&rcur, parseSysResources(&rcur));
        }
        return c.stopErr(a, usage.sys);
    }
    return c.stopErr("missing sys subcommand", usage.sys);
}

fn parseSysResources(c: *FlagCursor) CursorDone!ParseResult {
    while (try c.nextArg(false)) |a| {
        if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, usage.sys_resources);
        if (std.mem.eql(u8, a, "ls")) {
            var ls_cur: FlagCursor = .{ .cmd = "sys resources ls", .topic = "sys resources ls", .usage_str = usage.sys_resources_ls, .rest = c.tail(), .json = c.json, .dry_run = c.dry_run, .allow_force_err = false };
            if (ls_cur.nextArg(false) catch return ls_cur.early_result.?) |b| return fail("sys resources ls", b, usage.sys_resources_ls);
            return ls_cur.finish(.sys_resources_ls);
        }
        if (std.mem.eql(u8, a, "release")) {
            var rel_cur: FlagCursor = .{ .cmd = "sys resources release", .topic = "sys resources release", .usage_str = usage.sys_resources_release, .rest = c.tail(), .json = c.json, .dry_run = c.dry_run, .allow_force_err = false };
            var token: ?[]const u8 = null;
            while (rel_cur.nextArg(false) catch return rel_cur.early_result.?) |b| {
                if (std.mem.startsWith(u8, b, "-")) return fail("sys resources release", b, usage.sys_resources_release);
                if (token == null) token = b else return fail("sys resources release", b, "unexpected extra positional argument");
            }
            return rel_cur.finish(.{ .sys_resources_release = .{ .owner_token = token orelse return fail("sys resources release", "missing <owner_token>", usage.sys_resources_release) } });
        }
        return c.stopErr(a, usage.sys_resources);
    }
    return c.stopErr("missing resources subcommand", usage.sys_resources);
}

fn parseSysInit(c: *FlagCursor) CursorDone!ParseResult {
    var out: InitArgs = .{};
    while (try c.nextArg(false)) |a| {
        if (try stepExcludeOrCrossFs(&out.excludes, &out.allow_cross_fs_copy, c, a)) continue;
        if (std.mem.eql(u8, a, "--ws-root")) out.ws_root = try c.takeNonEmpty("missing value for --ws-root", "pass --ws-root <path>") else if (std.mem.eql(u8, a, "--adapters")) return c.stopErr("--adapters was removed in v2.0.0", "MetaFS is now language-agnostic; declare warm_dirs / exclude_dirs in .metafs.json") else return c.stopErr(a, usage.sys_init);
    }
    return c.finish(.{ .sys_init = out });
}

fn parseSysDoctor(c: *FlagCursor) CursorDone!ParseResult {
    var out: DoctorArgs = .{};
    while (try c.nextArg(false)) |a| {
        if (std.mem.eql(u8, a, "--revoke-lease") or std.mem.startsWith(u8, a, "--revoke-lease=")) return c.stopCode("CLI_V1_REMOVED", "--revoke-lease was removed from sys doctor in CLI v2", "use: sys lease revoke <slot_id> --ack-unsafe") else if (std.mem.eql(u8, a, "--repair")) out.repair = true else if (std.mem.eql(u8, a, "--rebuild-cache")) out.rebuild_cache = true else return c.stopErr(a, usage.sys_doctor);
    }
    return c.finish(.{ .sys_doctor = out });
}

fn parseSysGc(c: *FlagCursor) CursorDone!ParseResult {
    var purge_warm_cache = false;
    while (try c.nextArg(false)) |a| {
        if (std.mem.eql(u8, a, "--purge-tombstones")) return c.stopCode("CLI_V1_REMOVED", "--purge-tombstones was removed in CLI v2", "tombstones were removed in v2; use `metafs rm` and `metafs sys gc [--purge-warm-cache]`") else if (std.mem.eql(u8, a, "--purge-warm-cache")) purge_warm_cache = true else return c.stopErr(a, usage.sys_gc);
    }
    return c.finish(.{ .sys_gc = .{ .purge_warm_cache = purge_warm_cache } });
}

fn parseSysPool(c: *FlagCursor) CursorDone!ParseResult {
    while (try c.nextArg(false)) |a| {
        if (std.mem.startsWith(u8, a, "-")) return fail("sys pool init", a, usage.sys_pool_init);
        if (!std.mem.eql(u8, a, "init")) return fail("sys pool", a, usage.sys_pool_init);
        return runCur("sys pool init", "sys pool init", usage.sys_pool_init, c.tail(), c.json, c.dry_run, null, parseSysPoolInit);
    }
    return fail("sys pool", "missing pool subcommand", usage.sys_pool_init);
}

fn parseSysPoolInit(c: *FlagCursor) CursorDone!ParseResult {
    var out: PoolInitArgs = .{};
    while (try c.nextArg(false)) |a| {
        if (std.mem.eql(u8, a, "--size")) {
            const v = try c.takeNonEmpty("missing value for --size", "pass --size <N><M|G|T>, e.g. 40G or 512M");
            out.size_bytes = parsePoolSizeBytes(v) orelse return c.stopErr(v, "size must be a positive integer with M, G, or T suffix (e.g. 512M, 40G, 1T)");
            out.size_str = v;
        } else if (std.mem.eql(u8, a, "--fs")) {
            const v = try c.takeNonEmpty("missing value for --fs", "pass --fs btrfs|xfs");
            out.fs = if (std.mem.eql(u8, v, "btrfs")) .btrfs else if (std.mem.eql(u8, v, "xfs")) .xfs else return c.stopErr(v, "expected btrfs or xfs");
        } else if (std.mem.eql(u8, a, "--path")) {
            out.path = try c.takeNonEmpty("missing value for --path", "pass --path <dir>");
        } else return c.stopErr(a, usage.sys_pool_init);
    }
    if (out.size_bytes < out.fs.minSizeBytes()) {
        return c.stopErr(out.size_str, if (out.fs == .btrfs) "btrfs loopback pool requires at least 256M" else "xfs loopback pool requires at least 300M");
    }
    return c.finish(.{ .sys_pool_init = out });
}

fn parseSysWarm(c: *FlagCursor) CursorDone!ParseResult {
    var ws: ?[]const u8 = null;
    var from_src: ?[]const u8 = null;
    var common: ExecCommonOpts = .{};
    var cmd_slice: []const [:0]const u8 = &.{};
    const removed_warm_flags = [_][]const u8{ "--adapter", "--profile", "--optimize", "--step", "--target", "--features", "--offline" };
    while (try c.nextArg(true)) |a| {
        if (std.mem.eql(u8, a, "--")) {
            cmd_slice = c.tail();
            break;
        }
        if (try stepExecCommon(&common, false, c, a)) continue;
        if (std.mem.eql(u8, a, "--from")) {
            const v = try c.takeNonEmpty("missing value for --from", "pass --from host|<ws>");
            if (from_src != null) return c.stopErr(a, "duplicate --from option");
            from_src = v;
            continue;
        }
        for (removed_warm_flags) |rf| if (std.mem.eql(u8, a, rf)) return c.stopErr(a, "language-specific warm flags were removed in v2.0.0; configure warm_dirs in .metafs.json and pass `-- <cmd...>`");
        if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, usage.sys_warm);
        if (ws == null) ws = a else return c.stopErr(a, "unexpected extra positional argument");
    }
    if (ws != null and from_src != null) return c.stopErr("conflicting positional <ws> and --from", usage.sys_warm);
    if (cmd_slice.len == 0) return c.stopErr("missing warm command after `--`", usage.sys_warm);
    return c.finish(.{ .sys_warm = .{ .from = from_src orelse ws, .jobs = common.jobs, .no_slot = common.no_slot, .locks = common.locks, .lock_wait_timeout_s = common.lock_wait_timeout_s, .cmd = cmd_slice } });
}

fn parseSysLease(c: *FlagCursor) CursorDone!ParseResult {
    while (try c.nextArg(false)) |a| {
        if (std.mem.startsWith(u8, a, "-") or !std.mem.eql(u8, a, "revoke")) return fail("sys lease", a, usage.sys_lease_revoke);
        return runCur("sys lease revoke", "sys lease revoke", usage.sys_lease_revoke, c.tail(), c.json, c.dry_run, "use --ack-unsafe instead of --force", parseSysLeaseRevoke);
    }
    return fail("sys lease", "missing lease subcommand", usage.sys_lease_revoke);
}

fn parseSysLeaseRevoke(c: *FlagCursor) CursorDone!ParseResult {
    var slot_id: ?i64 = null;
    var is_lock = false;
    var ack_unsafe = false;
    while (try c.nextArg(false)) |a| {
        if (std.mem.eql(u8, a, "--ack-unsafe")) ack_unsafe = true else if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, usage.sys_lease_revoke) else if (slot_id == null) {
            if (std.mem.startsWith(u8, a, "lock:")) {
                slot_id = parsePositiveSlotId(a["lock:".len..]) orelse return c.stopErr(a, "expected positive integer in lock:<lock_id>");
                is_lock = true;
            } else {
                slot_id = parsePositiveSlotId(a) orelse return c.stopErr(a, "expected positive integer <slot_id> or lock:<lock_id>");
            }
        } else return c.stopErr(a, "unexpected extra positional argument");
    }
    const id = slot_id orelse return c.stopErr("missing <slot_id|lock:<lock_id>> argument", usage.sys_lease_revoke);
    if (!ack_unsafe) return c.stopCode("ACK_UNSAFE_REQUIRED", "revoking a build lease or resource lock requires explicit --ack-unsafe confirmation", "re-run with: metafs sys lease revoke <slot_id|lock:<lock_id>> --ack-unsafe");
    return c.finish(.{ .sys_lease_revoke = .{ .slot_id = id, .is_resource_lock = is_lock, .ack_unsafe = ack_unsafe } });
}

fn parseUpdate(c: *FlagCursor) CursorDone!ParseResult {
    var out: UpdateArgs = .{};
    while (try c.nextArg(false)) |a| {
        if (std.mem.eql(u8, a, "--check")) out.check = true else if (std.mem.eql(u8, a, "--binary-only")) out.binary_only = true else if (std.mem.eql(u8, a, "--version")) {
            const v = try c.takeNonEmpty("missing value for --version", "pass --version <ver> (e.g. 1.1.6 or v1.1.6)");
            if (std.mem.startsWith(u8, v, "-")) return c.stopErr("missing value for --version", "pass --version <ver> (e.g. 1.1.6 or v1.1.6)");
            if (normalizeReleaseVersion(v) == null) return c.stopErr(v, "expected a version like 1.1.6 or v1.1.6");
            out.version = v;
        } else if (std.mem.startsWith(u8, a, "-")) return c.stopErr(a, usage.update) else return c.stopErr(a, "unexpected positional argument");
    }
    return c.finish(.{ .update = out });
}

test "all 26 canonical CLI v2 commands, shared flag cursors, and help passthrough" {
    {
        const r = parse(&.{ "metafs", "--json", "create", "w2", "--from", "pin:good", "--seeds", "host", "--no-snap-source", "--require-clean", "--copy-build-cache", "--config", "/tmp/c.json", "--exclude", "*.log", "--allow-cross-fs-copy", "--dry-run" });
        try std.testing.expect(r == .ok and r.ok.json and r.ok.dry_run);
        const c = r.ok.command.create;
        try std.testing.expectEqualStrings("w2", c.name);
        try std.testing.expectEqualStrings("pin:good", c.from.?);
        try std.testing.expectEqualStrings("host", c.seeds.?);
        try std.testing.expect(c.no_snap_source and c.require_clean and c.copy_build_cache and c.allow_cross_fs_copy);
        try std.testing.expectEqualStrings("*.log", c.excludes.slice()[0]);

        const rf = parse(&.{ "metafs", "fork", "w2", "w3", "--seeds", "none", "--exclude", "dist" });
        try std.testing.expect(rf == .ok and std.mem.eql(u8, commandName(rf.ok.command), "fork"));
        try std.testing.expectEqualStrings("w2", rf.ok.command.fork.src);
        try std.testing.expectEqualStrings("w3", rf.ok.command.fork.new_name);
        try std.testing.expectEqualStrings("none", rf.ok.command.fork.seeds.?);
    }

    {
        const rx = parse(&.{ "metafs", "exec", "w1", "--jobs", "4", "--no-slot", "--lock", "gpu:2", "--lock", "db", "--slot-wait-timeout", "10", "--lock-wait-timeout", "15", "--git-shim=readonly", "--", "zig", "build", "--json", "--dry-run", "--force", "--help" });
        try std.testing.expect(rx == .ok and !rx.ok.json and !rx.ok.dry_run);
        const x = rx.ok.command.exec;
        try std.testing.expectEqual(@as(?u32, 4), x.jobs);
        try std.testing.expect(x.no_slot and x.locks.len == 2 and x.locks.slice()[0].count == 2);
        try std.testing.expectEqual(core.GitShimMode.readonly, x.git_shim.?);
        try std.testing.expectEqual(@as(usize, 6), x.cmd.len);

        const rt = parse(&.{ "metafs", "try", "w1", "-m", "try msg", "--git-shim", "off", "--", "make" });
        try std.testing.expect(rt == .ok and std.mem.eql(u8, rt.ok.command.@"try".message.?, "try msg"));
        try std.testing.expectEqual(core.GitShimMode.off, rt.ok.command.@"try".git_shim.?);

        const rw = parse(&.{ "metafs", "sys", "warm", "--from", "host", "--jobs", "2", "--lock", "db", "--", "cargo", "check" });
        try std.testing.expect(rw == .ok and std.mem.eql(u8, rw.ok.command.sys_warm.from.?, "host"));
        try std.testing.expect(parse(&.{ "metafs", "sys", "warm", "w1", "--from", "host", "--", "true" }) == .err);
        try std.testing.expect(parse(&.{ "metafs", "exec", "w1", "--lock", "gpu", "--lock", "gpu:2", "--", "true" }) == .err);
    }

    const ok_cases = [_]struct { argv: []const [:0]const u8, name: []const u8 }{
        .{ .argv = &.{ "metafs", "snap", "w1", "-m", "-h" }, .name = "snap" },
        .{ .argv = &.{ "metafs", "restore", "w1", "w1@ckpt-1", "--snap-first", "--clean-ignored", "--clean-build" }, .name = "restore" },
        .{ .argv = &.{ "metafs", "export", "w1", "--branch", "metafs/x", "-m", "ship", "--onto", "head", "--overwrite-ref", "--allow-branch-namespace" }, .name = "export" },
        .{ .argv = &.{ "metafs", "rm", "w1", "--discard-unexported" }, .name = "rm" },
        .{ .argv = &.{ "metafs", "pin", "w1@ckpt-1", "rc1", "--overwrite-ref" }, .name = "pin" },
        .{ .argv = &.{ "metafs", "unpin", "rc1" }, .name = "unpin" },
        .{ .argv = &.{ "metafs", "ls", "--deleted" }, .name = "ls" },
        .{ .argv = &.{ "metafs", "show", "pin:rc1" }, .name = "show" },
        .{ .argv = &.{ "metafs", "diff", "w1", "--stat" }, .name = "diff" },
        .{ .argv = &.{ "metafs", "refs", "--node", "w1", "--pins" }, .name = "refs" },
        .{ .argv = &.{ "metafs", "leases" }, .name = "leases" },
        .{ .argv = &.{ "metafs", "ops", "--all", "--node", "w1" }, .name = "ops" },
        .{ .argv = &.{ "metafs", "env", "w1", "--format", "sh", "--jobs", "3", "--git-shim=off" }, .name = "env" },
        .{ .argv = &.{ "metafs", "log", "w1", "--limit=500" }, .name = "log" },
        .{ .argv = &.{ "metafs", "status", "w1" }, .name = "status" },
        .{ .argv = &.{ "metafs", "sys", "init", "--ws-root", "/tmp/p", "--exclude", "a" }, .name = "sys init" },
        .{ .argv = &.{ "metafs", "sys", "doctor", "--repair", "--rebuild-cache" }, .name = "sys doctor" },
        .{ .argv = &.{ "metafs", "sys", "gc", "--purge-warm-cache" }, .name = "sys gc" },
        .{ .argv = &.{ "metafs", "sys", "pool", "init", "--fs", "xfs", "--size", "300M", "--path", "/tmp/pool" }, .name = "sys pool init" },
        .{ .argv = &.{ "metafs", "sys", "lease", "revoke", "lock:7", "--ack-unsafe" }, .name = "sys lease revoke" },
        .{ .argv = &.{ "metafs", "sys", "resources", "ls" }, .name = "sys resources ls" },
        .{ .argv = &.{ "metafs", "sys", "resources", "release", "tok_1" }, .name = "sys resources release" },
        .{ .argv = &.{ "metafs", "update", "--version", "v1.2.3", "--check", "--binary-only" }, .name = "update" },
        .{ .argv = &.{ "metafs", "version" }, .name = "version" },
    };
    for (ok_cases) |tc| {
        const r = parse(tc.argv);
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings(tc.name, commandName(r.ok.command));
    }
    try std.testing.expectEqualStrings("-h", parse(&.{ "metafs", "snap", "w1", "-m", "-h" }).ok.command.snap.message);
    try std.testing.expectEqual(@as(?core.GitShimMode, null), parse(&.{ "metafs", "status", "w1" }).ok.command.status.git_shim);
    try std.testing.expectEqual(core.GitShimMode.readonly, parse(&.{ "metafs", "status", "w1", "--git-shim=readonly" }).ok.command.status.git_shim.?);
    try std.testing.expectEqual(core.GitShimMode.off, parse(&.{ "metafs", "status", "w1", "--git-shim", "off" }).ok.command.status.git_shim.?);
    try std.testing.expect(parse(&.{ "metafs", "status", "w1", "--git-shim=bogus" }) == .err);

    const help_r = parse(&.{ "metafs", "sys", "init", "--help", "--json" });
    try std.testing.expect(help_r == .ok and help_r.ok.json and std.mem.eql(u8, help_r.ok.command.help.topic.?, "sys init"));
    try std.testing.expect(std.mem.eql(u8, parse(&.{ "metafs", "help", "config" }).ok.command.help.topic.?, "config"));

    const err_cases = [_]struct { argv: []const [:0]const u8, code: []const u8 }{
        .{ .argv = &.{ "metafs", "rollback" }, .code = "CLI_V1_REMOVED" },
        .{ .argv = &.{ "metafs", "list" }, .code = "CLI_V1_REMOVED" },
        .{ .argv = &.{ "metafs", "checkpoint" }, .code = "CLI_V1_REMOVED" },
        .{ .argv = &.{ "metafs", "commit" }, .code = "CLI_V1_REMOVED" },
        .{ .argv = &.{ "metafs", "diff", "w1", "--against", "base" }, .code = "CLI_V1_REMOVED" },
        .{ .argv = &.{ "metafs", "fork", "a", "b", "--at", "ckpt-1" }, .code = "CLI_V1_REMOVED" },
        .{ .argv = &.{ "metafs", "sys", "gc", "--purge-tombstones" }, .code = "CLI_V1_REMOVED" },
        .{ .argv = &.{ "metafs", "sys", "doctor", "--revoke-lease=3" }, .code = "CLI_V1_REMOVED" },
        .{ .argv = &.{ "metafs", "rm", "w1", "--force" }, .code = "FORCE_FLAG_REMOVED" },
        .{ .argv = &.{ "metafs", "restore", "w1", "w1@base", "--discard-changes", "--snap-first" }, .code = "MUTUALLY_EXCLUSIVE_FLAGS" },
        .{ .argv = &.{ "metafs", "sys", "lease", "revoke", "5" }, .code = "ACK_UNSAFE_REQUIRED" },
        .{ .argv = &.{ "metafs", "log", "w1", "--limit", "501" }, .code = "INVALID_ARGUMENT" },
        .{ .argv = &.{ "metafs", "update", "--version", "../bad" }, .code = "INVALID_ARGUMENT" },
        .{ .argv = &.{ "metafs", "sys", "bogus", "--help" }, .code = "INVALID_ARGUMENT" },
        .{ .argv = &.{ "metafs", "help", "config", "bogus" }, .code = "INVALID_ARGUMENT" },
    };
    for (err_cases) |tc| {
        const r = parse(tc.argv);
        try std.testing.expect(r == .err);
        try std.testing.expectEqualStrings(tc.code, r.err.error_code);
    }
}
