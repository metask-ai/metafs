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
        for (self.items[0..self.len]) |it| {
            if (std.mem.eql(u8, it.name, name)) return true;
        }
        return false;
    }

    pub fn slice(self: *const LockArgList) []const LockArg {
        return self.items[0..self.len];
    }
};

fn parseLockArg(raw: []const u8) ?LockArg {
    if (std.mem.indexOfScalar(u8, raw, ':')) |idx| {
        const name = raw[0..idx];
        const cnt_raw = raw[idx + 1 ..];
        if (!core.validateLockName(name)) return null;
        const cnt = parsePositiveU32(cnt_raw) orelse return null;
        return .{ .name = name, .count = cnt };
    }
    if (!core.validateLockName(raw)) return null;
    return .{ .name = raw, .count = 1 };
}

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

// A. Mutating (8)

pub const CreateArgs = struct {
    name: []const u8,
    /// `null` means `host`.
    from: ?[]const u8 = null,
    seeds: ?[]const u8 = null,
    no_snap_source: bool = false,
    require_clean: bool = false,
    copy_build_cache: bool = false,
    config_path: ?[]const u8 = null,
    excludes: ExcludeList = .{},
    allow_cross_fs_copy: bool = false,
};

pub const SnapArgs = struct {
    ws: []const u8,
    message: []const u8,
};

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

pub const RmArgs = struct {
    ws: []const u8,
    discard_unexported: bool = false,
};

pub const PinArgs = struct {
    snapshot: []const u8,
    name: []const u8,
    overwrite_ref: bool = false,
};

pub const UnpinArgs = struct {
    name: []const u8,
};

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

// B. Read-only (8)

pub const LsArgs = struct {
    deleted: bool = false,
};

pub const ShowArgs = struct {
    target: []const u8,
};

pub const DiffArgs = struct {
    target: []const u8,
    stat_only: bool = false,
};

pub const RefsArgs = struct {
    node: ?[]const u8 = null,
    pins: bool = false,
};

pub const LeasesArgs = struct {};

pub const OpsArgs = struct {
    all: bool = false,
    node: ?[]const u8 = null,
};

pub const EnvArgs = struct {
    ws: []const u8,
    format: core.EnvFormat = .dotenv,
    jobs: ?u32 = null,
    git_shim: ?core.GitShimMode = null,
};

pub const LogArgs = struct {
    ws: []const u8,
    limit: u32 = 20,
};

// C. Sugar (3)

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

pub const StatusArgs = struct {
    ws: []const u8,
};

// D. Ops `sys` (8)

pub const InitArgs = struct {
    ws_root: ?[]const u8 = null,
    excludes: ExcludeList = .{},
    allow_cross_fs_copy: bool = false,
};

pub const DoctorArgs = struct {
    repair: bool = false,
    rebuild_cache: bool = false,
};

pub const GcArgs = struct {
    purge_warm_cache: bool = false,
};

pub const PoolFs = enum {
    btrfs,
    xfs,

    pub fn asString(self: PoolFs) []const u8 {
        return switch (self) {
            .btrfs => "btrfs",
            .xfs => "xfs",
        };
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

pub const LeaseRevokeArgs = struct {
    slot_id: i64,
    is_resource_lock: bool = false,
    ack_unsafe: bool,
};

pub const ResourcesReleaseArgs = struct {
    owner_token: []const u8,
};

pub const HelpArgs = struct {
    topic: ?[]const u8 = null,
    usage: ?[]const u8 = null,
};

pub const UpdateArgs = struct {
    version: ?[]const u8 = null,
    check: bool = false,
    binary_only: bool = false,
};

pub const Command = union(enum) {
    version,
    help: HelpArgs,
    update: UpdateArgs,
    // Mutating (8)
    create: CreateArgs,
    snap: SnapArgs,
    restore: RestoreArgs,
    @"export": ExportArgs,
    rm: RmArgs,
    pin: PinArgs,
    unpin: UnpinArgs,
    exec: ExecArgs,
    // Read-only (8)
    ls: LsArgs,
    show: ShowArgs,
    diff: DiffArgs,
    refs: RefsArgs,
    leases: LeasesArgs,
    ops: OpsArgs,
    env: EnvArgs,
    log: LogArgs,
    // Sugar (3)
    fork: ForkArgs,
    @"try": TryArgs,
    status: StatusArgs,
    // Ops `sys` (8)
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
        .version => "version",
        .help => "help",
        .update => "update",
        .create => "create",
        .snap => "snap",
        .restore => "restore",
        .@"export" => "export",
        .rm => "rm",
        .pin => "pin",
        .unpin => "unpin",
        .exec => "exec",
        .ls => "ls",
        .show => "show",
        .diff => "diff",
        .refs => "refs",
        .leases => "leases",
        .ops => "ops",
        .env => "env",
        .log => "log",
        .fork => "fork",
        .@"try" => "try",
        .status => "status",
        .sys_init => "sys init",
        .sys_doctor => "sys doctor",
        .sys_gc => "sys gc",
        .sys_pool_init => "sys pool init",
        .sys_warm => "sys warm",
        .sys_lease_revoke => "sys lease revoke",
        .sys_resources_ls => "sys resources ls",
        .sys_resources_release => "sys resources release",
    };
}

pub const ParsedCli = struct {
    command: Command,
    json: bool = false,
    dry_run: bool = false,
};

pub const ParseError = struct {
    command: []const u8,
    error_code: []const u8 = "INVALID_ARGUMENT",
    message: []const u8,
    hint: []const u8,
};

pub const ParseResult = union(enum) {
    ok: ParsedCli,
    err: ParseError,
};

fn isValidOptionValue(val: []const u8) bool {
    return val.len > 0;
}

fn fail(cmd: []const u8, msg: []const u8, hint: []const u8) ParseResult {
    return .{ .err = .{ .command = cmd, .message = msg, .hint = hint } };
}

fn failCode(cmd: []const u8, code: []const u8, msg: []const u8, hint: []const u8) ParseResult {
    return .{ .err = .{ .command = cmd, .error_code = code, .message = msg, .hint = hint } };
}

fn failForceRemoved(cmd: []const u8, hint: []const u8) ParseResult {
    return failCode(cmd, "FORCE_FLAG_REMOVED", "--force was removed in CLI v2", hint);
}

fn isForceFlag(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "--force");
}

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
    pub const status = "usage: metafs status <ws> [--json]";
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

fn isHelpFlag(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "--help") or std.mem.eql(u8, tok, "-h");
}

fn helpResult(topic: []const u8, usage_str: []const u8, json_in: bool, rest_after: []const [:0]const u8, dry_run: bool) ParseResult {
    return .{ .ok = .{
        .command = .{ .help = .{ .topic = topic, .usage = usage_str } },
        .json = json_in or hasFlagBeforeDoubleDash(rest_after, "--json", null),
        .dry_run = dry_run,
    } };
}

fn removedTopLevelHint(cmd_name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, cmd_name, "list")) return "use: ls [--deleted]";
    if (std.mem.eql(u8, cmd_name, "checkpoint")) return "use: snap <ws> -m <msg>";
    if (std.mem.eql(u8, cmd_name, "commit")) return "use: export <ws|snapshot> --branch metafs/<name> -m <msg> [--onto head|base] [--overwrite-ref]";
    if (std.mem.eql(u8, cmd_name, "init")) return "use: sys init";
    if (std.mem.eql(u8, cmd_name, "doctor")) return "use: sys doctor [--repair] [--rebuild-cache]";
    if (std.mem.eql(u8, cmd_name, "gc")) return "use: sys gc [--purge-warm-cache]";
    if (std.mem.eql(u8, cmd_name, "warm")) return "use: sys warm <ws>";
    if (std.mem.eql(u8, cmd_name, "pool")) return "use: sys pool init";
    if (std.mem.eql(u8, cmd_name, "rollback")) return "use: restore <ws> <snapshot> [--discard-changes|--snap-first]";
    if (std.mem.eql(u8, cmd_name, "tree")) return "use: ls [--deleted] or refs";
    return null;
}

pub fn parse(args: []const [:0]const u8) ParseResult {
    if (args.len <= 1) return .{ .ok = .{ .command = .{ .help = .{} } } };

    var json = false;
    var dry_run = false;
    var cmd_idx: ?usize = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-V")) {
            return parseVersionOrHelp(args[i + 1 ..], .version, json, dry_run);
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            return parseVersionOrHelp(args[i + 1 ..], .{ .help = .{} }, json, dry_run);
        } else if (isForceFlag(a)) {
            return failForceRemoved("cli", "use --overwrite-ref (export/pin), --discard-unexported (rm), or --discard-changes/--snap-first (restore)");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("cli", a, "run `metafs --help` for supported commands and flags");
        } else {
            cmd_idx = i;
            break;
        }
    }

    const start = cmd_idx orelse return .{ .ok = .{ .command = .{ .help = .{} }, .json = json, .dry_run = dry_run } };
    const cmd_name = args[start];
    const rest = args[start + 1 ..];

    if (removedTopLevelHint(cmd_name)) |hint| {
        return failCode(cmd_name, "CLI_V1_REMOVED", "v1 command was removed in CLI v2", hint);
    }

    if (std.mem.eql(u8, cmd_name, "help")) {
        return parseHelpSubcommand(rest, json, dry_run);
    }

    // Mutating (8)
    if (std.mem.eql(u8, cmd_name, "create")) return parseCreate(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "snap")) return parseSnap(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "restore")) return parseRestore(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "export")) return parseExport(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "rm")) return parseRm(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "pin")) return parsePin(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "unpin")) return parseUnpin(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "exec")) return parseExec(rest, json, dry_run);

    // Read-only (8)
    if (std.mem.eql(u8, cmd_name, "ls")) return parseLs(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "show")) return parseShow(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "diff")) return parseDiff(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "refs")) return parseRefs(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "leases")) return parseLeases(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "ops")) return parseOps(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "env")) return parseEnv(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "log")) return parseLog(rest, json, dry_run);

    // Sugar (3)
    if (std.mem.eql(u8, cmd_name, "fork")) return parseFork(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "try")) return parseTry(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "status")) return parseStatus(rest, json, dry_run);

    // Ops `sys` (8)
    if (std.mem.eql(u8, cmd_name, "sys")) return parseSys(rest, json, dry_run);

    // Self-update
    if (std.mem.eql(u8, cmd_name, "update")) return parseUpdate(rest, json, dry_run);

    // Explicit `version` subcommand
    if (std.mem.eql(u8, cmd_name, "version")) return parseVersionOrHelp(rest, .version, json, dry_run);

    return fail("cli", cmd_name, "run `metafs --help` for supported commands");
}

fn hasFlagBeforeDoubleDash(rest: []const [:0]const u8, a: []const u8, b: ?[]const u8) bool {
    for (rest) |tok| {
        if (std.mem.eql(u8, tok, "--")) break;
        if (std.mem.eql(u8, tok, a)) return true;
        if (b) |bv| if (std.mem.eql(u8, tok, bv)) return true;
    }
    return false;
}

fn subcommandUsage(cmd_name: []const u8, rest: []const []const u8) ?HelpArgs {
    if (std.mem.eql(u8, cmd_name, "create")) return if (rest.len == 0) .{ .topic = "create", .usage = usage.create } else null;
    if (std.mem.eql(u8, cmd_name, "snap")) return if (rest.len == 0) .{ .topic = "snap", .usage = usage.snap } else null;
    if (std.mem.eql(u8, cmd_name, "restore")) return if (rest.len == 0) .{ .topic = "restore", .usage = usage.restore } else null;
    if (std.mem.eql(u8, cmd_name, "export")) return if (rest.len == 0) .{ .topic = "export", .usage = usage.export_cmd } else null;
    if (std.mem.eql(u8, cmd_name, "rm")) return if (rest.len == 0) .{ .topic = "rm", .usage = usage.rm } else null;
    if (std.mem.eql(u8, cmd_name, "pin")) return if (rest.len == 0) .{ .topic = "pin", .usage = usage.pin } else null;
    if (std.mem.eql(u8, cmd_name, "unpin")) return if (rest.len == 0) .{ .topic = "unpin", .usage = usage.unpin } else null;
    if (std.mem.eql(u8, cmd_name, "exec")) return if (rest.len == 0) .{ .topic = "exec", .usage = usage.exec } else null;
    if (std.mem.eql(u8, cmd_name, "ls")) return if (rest.len == 0) .{ .topic = "ls", .usage = usage.ls } else null;
    if (std.mem.eql(u8, cmd_name, "show")) return if (rest.len == 0) .{ .topic = "show", .usage = usage.show } else null;
    if (std.mem.eql(u8, cmd_name, "diff")) return if (rest.len == 0) .{ .topic = "diff", .usage = usage.diff } else null;
    if (std.mem.eql(u8, cmd_name, "refs")) return if (rest.len == 0) .{ .topic = "refs", .usage = usage.refs } else null;
    if (std.mem.eql(u8, cmd_name, "leases")) return if (rest.len == 0) .{ .topic = "leases", .usage = usage.leases } else null;
    if (std.mem.eql(u8, cmd_name, "ops")) return if (rest.len == 0) .{ .topic = "ops", .usage = usage.ops } else null;
    if (std.mem.eql(u8, cmd_name, "env")) return if (rest.len == 0) .{ .topic = "env", .usage = usage.env } else null;
    if (std.mem.eql(u8, cmd_name, "log")) return if (rest.len == 0) .{ .topic = "log", .usage = usage.log } else null;
    if (std.mem.eql(u8, cmd_name, "fork")) return if (rest.len == 0) .{ .topic = "fork", .usage = usage.fork } else null;
    if (std.mem.eql(u8, cmd_name, "try")) return if (rest.len == 0) .{ .topic = "try", .usage = usage.try_cmd } else null;
    if (std.mem.eql(u8, cmd_name, "status")) return if (rest.len == 0) .{ .topic = "status", .usage = usage.status } else null;
    if (std.mem.eql(u8, cmd_name, "update")) return if (rest.len == 0) .{ .topic = "update", .usage = usage.update } else null;
    if (std.mem.eql(u8, cmd_name, "config")) return if (rest.len == 0) .{ .topic = "config", .usage = usage.help_config } else null;
    if (std.mem.eql(u8, cmd_name, "sys")) {
        if (rest.len == 0) return .{ .topic = "sys", .usage = usage.sys };
        const sub = rest[0];
        if (std.mem.eql(u8, sub, "init")) return if (rest.len == 1) .{ .topic = "sys init", .usage = usage.sys_init } else null;
        if (std.mem.eql(u8, sub, "doctor")) return if (rest.len == 1) .{ .topic = "sys doctor", .usage = usage.sys_doctor } else null;
        if (std.mem.eql(u8, sub, "gc")) return if (rest.len == 1) .{ .topic = "sys gc", .usage = usage.sys_gc } else null;
        if (std.mem.eql(u8, sub, "warm")) return if (rest.len == 1) .{ .topic = "sys warm", .usage = usage.sys_warm } else null;
        if (std.mem.eql(u8, sub, "pool")) {
            if (rest.len == 1) return .{ .topic = "sys pool", .usage = usage.sys_pool_init };
            if (rest.len == 2 and std.mem.eql(u8, rest[1], "init")) return .{ .topic = "sys pool init", .usage = usage.sys_pool_init };
            return null;
        }
        if (std.mem.eql(u8, sub, "lease")) {
            if (rest.len == 1) return .{ .topic = "sys lease", .usage = usage.sys_lease_revoke };
            if (rest.len == 2 and std.mem.eql(u8, rest[1], "revoke")) return .{ .topic = "sys lease revoke", .usage = usage.sys_lease_revoke };
            return null;
        }
        if (std.mem.eql(u8, sub, "resources")) {
            if (rest.len == 1) return .{ .topic = "sys resources", .usage = usage.sys_resources };
            if (rest.len == 2 and std.mem.eql(u8, rest[1], "ls")) return .{ .topic = "sys resources ls", .usage = usage.sys_resources_ls };
            if (rest.len == 2 and std.mem.eql(u8, rest[1], "release")) return .{ .topic = "sys resources release", .usage = usage.sys_resources_release };
            return null;
        }
        return null;
    }
    return null;
}

fn parseHelpSubcommand(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var topic_toks: [3][]const u8 = undefined;
    var topic_len: usize = 0;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            // allow trailing help
        } else if (isForceFlag(a)) {
            return failForceRemoved("cli", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("cli", a, "run `metafs --help` for supported flags");
        } else if (topic_len < topic_toks.len) {
            topic_toks[topic_len] = a;
            topic_len += 1;
        } else {
            return fail("cli", a, "run `metafs --help` for supported commands");
        }
    }
    if (topic_len == 0) return .{ .ok = .{ .command = .{ .help = .{} }, .json = json, .dry_run = dry_run } };
    if (subcommandUsage(topic_toks[0], topic_toks[1..topic_len])) |h| {
        return .{ .ok = .{ .command = .{ .help = h }, .json = json, .dry_run = dry_run } };
    }
    return fail("cli", topic_toks[topic_len - 1], "run `metafs --help` for supported commands");
}

fn parseVersionOrHelp(rest: []const [:0]const u8, cmd: Command, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("cli", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            // allow trailing help
        } else if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-V")) {
            // allow duplicate version
        } else {
            return fail("cli", a, "run `metafs --help` for supported flags");
        }
    }
    return .{ .ok = .{ .command = cmd, .json = json, .dry_run = dry_run } };
}

fn parsePositiveU32(raw: []const u8) ?u32 {
    if (raw.len == 0) return null;
    const n = std.fmt.parseInt(u32, raw, 10) catch return null;
    if (n == 0) return null;
    return n;
}

fn parsePositiveSlotId(raw: []const u8) ?i64 {
    if (raw.len == 0) return null;
    for (raw) |ch| {
        if (ch < '0' or ch > '9') return null;
    }
    const id = std.fmt.parseInt(i64, raw, 10) catch return null;
    if (id <= 0) return null;
    return id;
}

fn parseCreate(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.create;
    var json = json_in;
    var dry_run = dry_in;
    var name: ?[]const u8 = null;
    var from: ?[]const u8 = null;
    var seeds: ?[]const u8 = null;
    var no_snap_source = false;
    var require_clean = false;
    var copy_build_cache = false;
    var config_path: ?[]const u8 = null;
    var excludes: ExcludeList = .{};
    var allow_cross_fs_copy = false;

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("create", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("create", "remove conflicting workspace with `metafs rm <ws> [--discard-unexported]` or choose a new name");
        } else if (std.mem.eql(u8, a, "--no-snap-source")) {
            no_snap_source = true;
        } else if (std.mem.eql(u8, a, "--require-clean")) {
            require_clean = true;
        } else if (std.mem.eql(u8, a, "--copy-build-cache")) {
            copy_build_cache = true;
        } else if (std.mem.eql(u8, a, "--allow-cross-fs-copy")) {
            allow_cross_fs_copy = true;
        } else if (std.mem.eql(u8, a, "--from")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("create", "missing value for --from", "pass --from <tree|snapshot>");
            }
            i += 1;
            from = rest[i];
        } else if (std.mem.eql(u8, a, "--seeds")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("create", "missing value for --seeds", "pass --seeds <tree|none>");
            }
            i += 1;
            seeds = rest[i];
        } else if (std.mem.eql(u8, a, "--config")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("create", "missing value for --config", "pass --config <path>");
            }
            i += 1;
            config_path = rest[i];
        } else if (std.mem.eql(u8, a, "--exclude")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("create", "missing value for --exclude", "pass --exclude <pattern>");
            }
            i += 1;
            if (!excludes.append(rest[i])) {
                return fail("create", "too many --exclude flags", "limit --exclude to 64 patterns");
            }
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("create", a, u);
        } else if (name == null) {
            name = a;
        } else {
            return fail("create", a, "unexpected extra positional argument");
        }
    }
    const ws_name = name orelse return fail("create", "missing workspace <name>", u);
    return .{ .ok = .{ .command = .{ .create = .{
        .name = ws_name,
        .from = from,
        .seeds = seeds,
        .no_snap_source = no_snap_source,
        .require_clean = require_clean,
        .copy_build_cache = copy_build_cache,
        .config_path = config_path,
        .excludes = excludes,
        .allow_cross_fs_copy = allow_cross_fs_copy,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseSnap(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.snap;
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var msg: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("snap", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("snap", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.eql(u8, a, "-m") or std.mem.eql(u8, a, "--message")) {
            if (i + 1 >= rest.len) {
                return fail("snap", "missing value for -m", "pass -m <msg>");
            }
            i += 1;
            msg = rest[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("snap", a, u);
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("snap", a, "unexpected extra positional argument");
        }
    }
    const target = ws orelse return fail("snap", "missing <ws> argument", u);
    const message = msg orelse return fail("snap", "missing -m <msg>", "pass -m <msg>");
    if (message.len == 0) return fail("snap", "snapshot message cannot be empty", "pass a non-empty -m <msg>");
    return .{ .ok = .{ .command = .{ .snap = .{ .ws = target, .message = message } }, .json = json, .dry_run = dry_run } };
}

fn parseRestore(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.restore;
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var snapshot: ?[]const u8 = null;
    var discard_changes = false;
    var snap_first = false;
    var clean_ignored = false;
    var clean_build = false;
    for (rest, 0..) |a, idx| {
        if (isHelpFlag(a)) {
            return helpResult("restore", u, json, rest[idx + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("restore", "use --discard-changes or --snap-first");
        } else if (std.mem.eql(u8, a, "--discard-changes")) {
            discard_changes = true;
        } else if (std.mem.eql(u8, a, "--snap-first")) {
            snap_first = true;
        } else if (std.mem.eql(u8, a, "--clean-ignored")) {
            clean_ignored = true;
        } else if (std.mem.eql(u8, a, "--clean-build")) {
            clean_build = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("restore", a, u);
        } else if (ws == null) {
            ws = a;
        } else if (snapshot == null) {
            snapshot = a;
        } else {
            return fail("restore", a, "unexpected extra positional argument");
        }
    }
    if (discard_changes and snap_first) {
        return failCode(
            "restore",
            "MUTUALLY_EXCLUSIVE_FLAGS",
            "--discard-changes and --snap-first cannot be used together",
            "pass either --discard-changes or --snap-first, not both",
        );
    }
    const target = ws orelse return fail("restore", "missing <ws> argument", u);
    const snap = snapshot orelse return fail("restore", "missing <snapshot> argument", u);
    return .{ .ok = .{ .command = .{ .restore = .{
        .ws = target,
        .snapshot = snap,
        .discard_changes = discard_changes,
        .snap_first = snap_first,
        .clean_ignored = clean_ignored,
        .clean_build = clean_build,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseExport(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.export_cmd;
    var json = json_in;
    var dry_run = dry_in;
    var target: ?[]const u8 = null;
    var branch: ?[]const u8 = null;
    var msg: ?[]const u8 = null;
    var onto: ?core.ExportOnto = null;
    var overwrite_ref = false;
    var allow_branch_namespace = false;

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("export", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("export", "use --overwrite-ref instead of --force");
        } else if (std.mem.eql(u8, a, "--overwrite-ref")) {
            overwrite_ref = true;
        } else if (std.mem.eql(u8, a, "--allow-branch-namespace")) {
            allow_branch_namespace = true;
        } else if (std.mem.eql(u8, a, "--branch")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("export", "missing value for --branch", "pass --branch <name>");
            }
            i += 1;
            branch = rest[i];
        } else if (std.mem.eql(u8, a, "-m") or std.mem.eql(u8, a, "--message")) {
            if (i + 1 >= rest.len) {
                return fail("export", "missing value for -m", "pass -m <msg>");
            }
            i += 1;
            msg = rest[i];
        } else if (std.mem.eql(u8, a, "--onto")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("export", "missing value for --onto", "pass --onto head or --onto base");
            }
            i += 1;
            if (std.mem.eql(u8, rest[i], "head")) {
                onto = .head;
            } else if (std.mem.eql(u8, rest[i], "base")) {
                onto = .base;
            } else {
                return fail("export", rest[i], "expected --onto head or --onto base");
            }
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("export", a, u);
        } else if (target == null) {
            target = a;
        } else {
            return fail("export", a, "unexpected extra positional argument");
        }
    }
    const tgt = target orelse return fail("export", "missing <ws|snapshot> argument", u);
    const br = branch orelse return fail("export", "missing --branch <name>", "pass --branch <name>");
    const message = msg orelse return fail("export", "missing -m <msg>", "pass -m <msg>");
    if (message.len == 0) return fail("export", "export message cannot be empty", "pass a non-empty -m <msg>");
    return .{ .ok = .{ .command = .{ .@"export" = .{
        .target = tgt,
        .branch = br,
        .message = message,
        .onto = onto,
        .overwrite_ref = overwrite_ref,
        .allow_branch_namespace = allow_branch_namespace,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseRm(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.rm;
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var discard_unexported = false;
    for (rest, 0..) |a, idx| {
        if (isHelpFlag(a)) {
            return helpResult("rm", u, json, rest[idx + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("rm", "use --discard-unexported instead of --force");
        } else if (std.mem.eql(u8, a, "--discard-unexported")) {
            discard_unexported = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("rm", a, u);
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("rm", a, "unexpected extra positional argument");
        }
    }
    const target = ws orelse return fail("rm", "missing <ws> argument", u);
    return .{ .ok = .{ .command = .{ .rm = .{ .ws = target, .discard_unexported = discard_unexported } }, .json = json, .dry_run = dry_run } };
}

fn parsePin(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.pin;
    var json = json_in;
    var dry_run = dry_in;
    var snapshot: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var overwrite_ref = false;
    for (rest, 0..) |a, idx| {
        if (isHelpFlag(a)) {
            return helpResult("pin", u, json, rest[idx + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("pin", "use --overwrite-ref instead of --force");
        } else if (std.mem.eql(u8, a, "--overwrite-ref")) {
            overwrite_ref = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("pin", a, u);
        } else if (snapshot == null) {
            snapshot = a;
        } else if (name == null) {
            name = a;
        } else {
            return fail("pin", a, "unexpected extra positional argument");
        }
    }
    const snap = snapshot orelse return fail("pin", "missing <snapshot> argument", u);
    const pin_name = name orelse return fail("pin", "missing <name> argument", u);
    return .{ .ok = .{ .command = .{ .pin = .{
        .snapshot = snap,
        .name = pin_name,
        .overwrite_ref = overwrite_ref,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseUnpin(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.unpin;
    var json = json_in;
    var dry_run = dry_in;
    var name: ?[]const u8 = null;
    for (rest, 0..) |a, idx| {
        if (isHelpFlag(a)) {
            return helpResult("unpin", u, json, rest[idx + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("unpin", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("unpin", a, u);
        } else if (name == null) {
            name = a;
        } else {
            return fail("unpin", a, "unexpected extra positional argument");
        }
    }
    const pin_name = name orelse return fail("unpin", "missing <name> argument", u);
    return .{ .ok = .{ .command = .{ .unpin = .{ .name = pin_name } }, .json = json, .dry_run = dry_run } };
}

fn parseExec(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.exec;
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var jobs: ?u32 = null;
    var no_slot = false;
    var locks: LockArgList = .{};
    var git_shim_mode: ?core.GitShimMode = null;
    var timeout_s: u64 = 300;
    var lock_timeout_s: u64 = 300;
    var cmd_slice: []const [:0]const u8 = &.{};

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--")) {
            cmd_slice = rest[i + 1 ..];
            break;
        } else if (isHelpFlag(a)) {
            return helpResult("exec", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("exec", "pass --force after `--` if it is meant for the child command");
        } else if (std.mem.eql(u8, a, "--no-slot")) {
            no_slot = true;
        } else if (std.mem.eql(u8, a, "--strict-cache")) {
            return fail("exec", "--strict-cache was removed in v2.0.0", "remove --strict-cache; configure declarative warm_dirs in .metafs.json");
        } else if (std.mem.eql(u8, a, "--lock")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("exec", "missing value for --lock", "pass --lock <name>[:count]");
            }
            i += 1;
            const parsed_lock = parseLockArg(rest[i]) orelse return fail("exec", rest[i], "expected --lock <name>[:count] with valid name and count >= 1");
            if (locks.hasName(parsed_lock.name)) return fail("exec", rest[i], "duplicate --lock name");
            if (!locks.append(parsed_lock)) return fail("exec", rest[i], "too many --lock flags (max 16)");
        } else if (std.mem.eql(u8, a, "--lock-wait-timeout")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("exec", "missing value for --lock-wait-timeout", "pass --lock-wait-timeout <seconds>");
            }
            i += 1;
            lock_timeout_s = std.fmt.parseInt(u64, rest[i], 10) catch return fail("exec", rest[i], "expected non-negative integer seconds");
        } else if (std.mem.startsWith(u8, a, "--git-shim=")) {
            const raw = a["--git-shim=".len..];
            git_shim_mode = core.GitShimMode.fromString(raw) orelse {
                return fail("exec", raw, "expected --git-shim=readonly or --git-shim=off");
            };
        } else if (std.mem.eql(u8, a, "--git-shim")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("exec", "missing value for --git-shim", "pass --git-shim=readonly|off");
            }
            i += 1;
            git_shim_mode = core.GitShimMode.fromString(rest[i]) orelse {
                return fail("exec", rest[i], "expected --git-shim=readonly or --git-shim=off");
            };
        } else if (std.mem.eql(u8, a, "--jobs")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("exec", "missing value for --jobs", "pass --jobs <N>");
            }
            i += 1;
            jobs = parsePositiveU32(rest[i]) orelse return fail("exec", rest[i], "--jobs must be a positive integer >= 1");
        } else if (std.mem.eql(u8, a, "--slot-wait-timeout")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("exec", "missing value for --slot-wait-timeout", "pass --slot-wait-timeout <seconds>");
            }
            i += 1;
            timeout_s = std.fmt.parseInt(u64, rest[i], 10) catch return fail("exec", rest[i], "expected non-negative integer seconds");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("exec", a, u);
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("exec", a, "separate child command with `--`");
        }
    }
    const target = ws orelse return fail("exec", "missing <ws> argument", u);
    if (cmd_slice.len == 0) return fail("exec", "missing command after `--`", u);
    return .{ .ok = .{ .command = .{ .exec = .{
        .ws = target,
        .jobs = jobs,
        .no_slot = no_slot,
        .locks = locks,
        .slot_wait_timeout_s = timeout_s,
        .lock_wait_timeout_s = lock_timeout_s,
        .git_shim = git_shim_mode,
        .cmd = cmd_slice,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseLs(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.ls;
    var json = json_in;
    var dry_run = dry_in;
    var deleted = false;
    for (rest, 0..) |a, idx| {
        if (isHelpFlag(a)) {
            return helpResult("ls", u, json, rest[idx + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("ls", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.eql(u8, a, "--deleted")) {
            deleted = true;
        } else {
            return fail("ls", a, u);
        }
    }
    return .{ .ok = .{ .command = .{ .ls = .{ .deleted = deleted } }, .json = json, .dry_run = dry_run } };
}

fn parseShow(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.show;
    var json = json_in;
    var dry_run = dry_in;
    var target: ?[]const u8 = null;
    for (rest, 0..) |a, idx| {
        if (isHelpFlag(a)) {
            return helpResult("show", u, json, rest[idx + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("show", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("show", a, u);
        } else if (target == null) {
            target = a;
        } else {
            return fail("show", a, "unexpected extra positional argument");
        }
    }
    const tgt = target orelse return fail("show", "missing <target> argument", u);
    return .{ .ok = .{ .command = .{ .show = .{ .target = tgt } }, .json = json, .dry_run = dry_run } };
}

fn parseDiff(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.diff;
    var json = json_in;
    var dry_run = dry_in;
    var target: ?[]const u8 = null;
    var stat_only = false;
    for (rest, 0..) |a, idx| {
        if (isHelpFlag(a)) {
            return helpResult("diff", u, json, rest[idx + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("diff", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.eql(u8, a, "--against") or std.mem.startsWith(u8, a, "--against=")) {
            return failCode("diff", "CLI_V1_REMOVED", "--against was removed in CLI v2", "use: diff <ws>@<sel>..<ws>");
        } else if (std.mem.eql(u8, a, "--stat")) {
            stat_only = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("diff", a, u);
        } else if (target == null) {
            target = a;
        } else {
            return fail("diff", a, "unexpected extra positional argument");
        }
    }
    const tgt = target orelse return fail("diff", "missing <range|ws> argument", u);
    return .{ .ok = .{ .command = .{ .diff = .{ .target = tgt, .stat_only = stat_only } }, .json = json, .dry_run = dry_run } };
}

fn parseRefs(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.refs;
    var json = json_in;
    var dry_run = dry_in;
    var node: ?[]const u8 = null;
    var pins = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("refs", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("refs", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.eql(u8, a, "--pins")) {
            pins = true;
        } else if (std.mem.eql(u8, a, "--node")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("refs", "missing value for --node", "pass --node <ws>");
            }
            i += 1;
            node = rest[i];
        } else {
            return fail("refs", a, u);
        }
    }
    return .{ .ok = .{ .command = .{ .refs = .{ .node = node, .pins = pins } }, .json = json, .dry_run = dry_run } };
}

fn parseLeases(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.leases;
    var json = json_in;
    var dry_run = dry_in;
    for (rest, 0..) |a, idx| {
        if (isHelpFlag(a)) {
            return helpResult("leases", u, json, rest[idx + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("leases", "use `metafs sys lease revoke <slot_id> --ack-unsafe`");
        } else {
            return fail("leases", a, u);
        }
    }
    return .{ .ok = .{ .command = .{ .leases = .{} }, .json = json, .dry_run = dry_run } };
}

fn parseOps(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.ops;
    var json = json_in;
    var dry_run = dry_in;
    var all = false;
    var node: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("ops", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("ops", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.eql(u8, a, "--all")) {
            all = true;
        } else if (std.mem.eql(u8, a, "--node")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("ops", "missing value for --node", "pass --node <ws>");
            }
            i += 1;
            node = rest[i];
        } else {
            return fail("ops", a, u);
        }
    }
    return .{ .ok = .{ .command = .{ .ops = .{ .all = all, .node = node } }, .json = json, .dry_run = dry_run } };
}

fn parseEnv(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.env;
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var format: core.EnvFormat = .dotenv;
    var jobs: ?u32 = null;
    var git_shim_mode: ?core.GitShimMode = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("env", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("env", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.eql(u8, a, "--strict-cache")) {
            return fail("env", "--strict-cache was removed in v2.0.0", "remove --strict-cache");
        } else if (std.mem.startsWith(u8, a, "--git-shim=")) {
            const raw = a["--git-shim=".len..];
            git_shim_mode = core.GitShimMode.fromString(raw) orelse {
                return fail("env", raw, "expected --git-shim=readonly or --git-shim=off");
            };
        } else if (std.mem.eql(u8, a, "--git-shim")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("env", "missing value for --git-shim", "pass --git-shim=readonly|off");
            }
            i += 1;
            git_shim_mode = core.GitShimMode.fromString(rest[i]) orelse {
                return fail("env", rest[i], "expected --git-shim=readonly or --git-shim=off");
            };
        } else if (std.mem.eql(u8, a, "--format")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("env", "missing value for --format", "pass --format dotenv|sh|json");
            }
            i += 1;
            if (std.mem.eql(u8, rest[i], "dotenv")) {
                format = .dotenv;
            } else if (std.mem.eql(u8, rest[i], "sh")) {
                format = .sh;
            } else if (std.mem.eql(u8, rest[i], "json")) {
                format = .json;
            } else {
                return fail("env", rest[i], "expected dotenv, sh, or json");
            }
        } else if (std.mem.eql(u8, a, "--jobs")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("env", "missing value for --jobs", "pass --jobs <N>");
            }
            i += 1;
            jobs = parsePositiveU32(rest[i]) orelse return fail("env", rest[i], "--jobs must be a positive integer >= 1");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("env", a, u);
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("env", a, "unexpected extra positional argument");
        }
    }
    const target = ws orelse return fail("env", "missing <ws> argument", u);
    return .{ .ok = .{ .command = .{ .env = .{
        .ws = target,
        .format = format,
        .jobs = jobs,
        .git_shim = git_shim_mode,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseFork(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.fork;
    var json = json_in;
    var dry_run = dry_in;
    var src: ?[]const u8 = null;
    var new_name: ?[]const u8 = null;
    var seeds: ?[]const u8 = null;
    var no_snap_source = false;
    var require_clean = false;
    var copy_build_cache = false;
    var config_path: ?[]const u8 = null;
    var excludes: ExcludeList = .{};
    var allow_cross_fs_copy = false;

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("fork", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("fork", "remove conflicting workspace with `metafs rm <ws> [--discard-unexported]` or choose a new name");
        } else if (std.mem.eql(u8, a, "--at") or std.mem.startsWith(u8, a, "--at=")) {
            return failCode("fork", "CLI_V1_REMOVED", "--at was removed in CLI v2", "use: create <child> --from <parent>@<sel> [--seeds <tree>|none]");
        } else if (std.mem.eql(u8, a, "--no-snap-source")) {
            no_snap_source = true;
        } else if (std.mem.eql(u8, a, "--require-clean")) {
            require_clean = true;
        } else if (std.mem.eql(u8, a, "--copy-build-cache")) {
            copy_build_cache = true;
        } else if (std.mem.eql(u8, a, "--allow-cross-fs-copy")) {
            allow_cross_fs_copy = true;
        } else if (std.mem.eql(u8, a, "--seeds")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("fork", "missing value for --seeds", "pass --seeds <tree|none>");
            }
            i += 1;
            seeds = rest[i];
        } else if (std.mem.eql(u8, a, "--config")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("fork", "missing value for --config", "pass --config <path>");
            }
            i += 1;
            config_path = rest[i];
        } else if (std.mem.eql(u8, a, "--exclude")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("fork", "missing value for --exclude", "pass --exclude <pattern>");
            }
            i += 1;
            if (!excludes.append(rest[i])) {
                return fail("fork", "too many --exclude flags", "limit --exclude to 64 patterns");
            }
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("fork", a, u);
        } else if (src == null) {
            src = a;
        } else if (new_name == null) {
            new_name = a;
        } else {
            return fail("fork", a, "unexpected extra positional argument");
        }
    }
    const s = src orelse return fail("fork", "missing <src> argument", u);
    const n = new_name orelse return fail("fork", "missing <new> argument", u);
    return .{ .ok = .{ .command = .{ .fork = .{
        .src = s,
        .new_name = n,
        .seeds = seeds,
        .no_snap_source = no_snap_source,
        .require_clean = require_clean,
        .copy_build_cache = copy_build_cache,
        .config_path = config_path,
        .excludes = excludes,
        .allow_cross_fs_copy = allow_cross_fs_copy,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseTry(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.try_cmd;
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var message: ?[]const u8 = null;
    var jobs: ?u32 = null;
    var no_slot = false;
    var locks: LockArgList = .{};
    var git_shim_mode: ?core.GitShimMode = null;
    var timeout_s: u64 = 300;
    var lock_timeout_s: u64 = 300;
    var cmd_slice: []const [:0]const u8 = &.{};

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--")) {
            cmd_slice = rest[i + 1 ..];
            break;
        } else if (isHelpFlag(a)) {
            return helpResult("try", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("try", "pass --force after `--` if it is meant for the child command");
        } else if (std.mem.eql(u8, a, "-m") or std.mem.eql(u8, a, "--message")) {
            if (i + 1 >= rest.len) {
                return fail("try", "missing value for -m", "pass -m <msg>");
            }
            i += 1;
            if (rest[i].len == 0) {
                return fail("try", "pre-snap message cannot be empty", "pass a non-empty -m <msg>");
            }
            message = rest[i];
        } else if (std.mem.eql(u8, a, "--no-slot")) {
            no_slot = true;
        } else if (std.mem.eql(u8, a, "--strict-cache")) {
            return fail("try", "--strict-cache was removed in v2.0.0", "remove --strict-cache; configure declarative warm_dirs in .metafs.json");
        } else if (std.mem.eql(u8, a, "--lock")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("try", "missing value for --lock", "pass --lock <name>[:count]");
            }
            i += 1;
            const parsed_lock = parseLockArg(rest[i]) orelse return fail("try", rest[i], "expected --lock <name>[:count] with valid name and count >= 1");
            if (locks.hasName(parsed_lock.name)) return fail("try", rest[i], "duplicate --lock name");
            if (!locks.append(parsed_lock)) return fail("try", rest[i], "too many --lock flags (max 16)");
        } else if (std.mem.eql(u8, a, "--lock-wait-timeout")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("try", "missing value for --lock-wait-timeout", "pass --lock-wait-timeout <seconds>");
            }
            i += 1;
            lock_timeout_s = std.fmt.parseInt(u64, rest[i], 10) catch return fail("try", rest[i], "expected non-negative integer seconds");
        } else if (std.mem.startsWith(u8, a, "--git-shim=")) {
            const raw = a["--git-shim=".len..];
            git_shim_mode = core.GitShimMode.fromString(raw) orelse {
                return fail("try", raw, "expected --git-shim=readonly or --git-shim=off");
            };
        } else if (std.mem.eql(u8, a, "--git-shim")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("try", "missing value for --git-shim", "pass --git-shim=readonly|off");
            }
            i += 1;
            git_shim_mode = core.GitShimMode.fromString(rest[i]) orelse {
                return fail("try", rest[i], "expected --git-shim=readonly or --git-shim=off");
            };
        } else if (std.mem.eql(u8, a, "--jobs")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("try", "missing value for --jobs", "pass --jobs <N>");
            }
            i += 1;
            jobs = parsePositiveU32(rest[i]) orelse return fail("try", rest[i], "--jobs must be a positive integer >= 1");
        } else if (std.mem.eql(u8, a, "--slot-wait-timeout")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("try", "missing value for --slot-wait-timeout", "pass --slot-wait-timeout <seconds>");
            }
            i += 1;
            timeout_s = std.fmt.parseInt(u64, rest[i], 10) catch return fail("try", rest[i], "expected non-negative integer seconds");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("try", a, u);
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("try", a, "separate child command with `--`");
        }
    }
    const target = ws orelse return fail("try", "missing <ws> argument", u);
    if (cmd_slice.len == 0) return fail("try", "missing command after `--`", u);
    return .{ .ok = .{ .command = .{ .@"try" = .{
        .ws = target,
        .message = message,
        .jobs = jobs,
        .no_slot = no_slot,
        .locks = locks,
        .slot_wait_timeout_s = timeout_s,
        .lock_wait_timeout_s = lock_timeout_s,
        .git_shim = git_shim_mode,
        .cmd = cmd_slice,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseStatus(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.status;
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    for (rest, 0..) |a, idx| {
        if (isHelpFlag(a)) {
            return helpResult("status", u, json, rest[idx + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("status", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("status", a, u);
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("status", a, "unexpected extra positional argument");
        }
    }
    const target = ws orelse return fail("status", "missing <ws> argument", u);
    return .{ .ok = .{ .command = .{ .status = .{ .ws = target } }, .json = json, .dry_run = dry_run } };
}

fn parseLog(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.log;
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var limit: u32 = 20;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("log", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("log", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.startsWith(u8, a, "--limit=")) {
            const raw = a["--limit=".len..];
            const parsed_lim = parsePositiveU32(raw) orelse return fail("log", raw, "--limit must be an integer between 1 and 500");
            if (parsed_lim > 500) return fail("log", raw, "--limit must be an integer between 1 and 500");
            limit = parsed_lim;
        } else if (std.mem.eql(u8, a, "--limit")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("log", "missing value for --limit", "pass --limit <1..500>");
            }
            i += 1;
            const parsed_lim = parsePositiveU32(rest[i]) orelse return fail("log", rest[i], "--limit must be an integer between 1 and 500");
            if (parsed_lim > 500) return fail("log", rest[i], "--limit must be an integer between 1 and 500");
            limit = parsed_lim;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("log", a, u);
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("log", a, "unexpected extra positional argument");
        }
    }
    const target = ws orelse return fail("log", "missing <ws> argument", u);
    return .{ .ok = .{ .command = .{ .log = .{ .ws = target, .limit = limit } }, .json = json, .dry_run = dry_run } };
}

fn parseSys(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.sys;
    var json = json_in;
    var dry_run = dry_in;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("sys", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("sys", "use --overwrite-ref (export/pin), --discard-unexported (rm), or --ack-unsafe (sys lease revoke)");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("sys", a, u);
        } else {
            const sub = a;
            const sub_rest = rest[i + 1 ..];
            if (std.mem.eql(u8, sub, "init")) return parseSysInit(sub_rest, json, dry_run);
            if (std.mem.eql(u8, sub, "doctor")) return parseSysDoctor(sub_rest, json, dry_run);
            if (std.mem.eql(u8, sub, "gc")) return parseSysGc(sub_rest, json, dry_run);
            if (std.mem.eql(u8, sub, "pool")) return parseSysPool(sub_rest, json, dry_run);
            if (std.mem.eql(u8, sub, "warm")) return parseSysWarm(sub_rest, json, dry_run);
            if (std.mem.eql(u8, sub, "lease")) return parseSysLease(sub_rest, json, dry_run);
            if (std.mem.eql(u8, sub, "resources")) return parseSysResources(sub_rest, json, dry_run);
            return fail("sys", sub, u);
        }
    }
    return fail("sys", "missing sys subcommand", u);
}

fn parseSysResources(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.sys_resources;
    var json = json_in;
    var dry_run = dry_in;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("sys resources", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("sys resources", a, u);
        } else if (std.mem.eql(u8, a, "ls")) {
            for (rest[i + 1 ..], 0..) |b, j| {
                if (isHelpFlag(b)) return helpResult("sys resources ls", usage.sys_resources_ls, json, rest[i + 1 + j + 1 ..], dry_run) else if (std.mem.eql(u8, b, "--json")) json = true else if (std.mem.eql(u8, b, "--dry-run")) dry_run = true else return fail("sys resources ls", b, usage.sys_resources_ls);
            }
            return .{ .ok = .{ .command = .sys_resources_ls, .json = json, .dry_run = dry_run } };
        } else if (std.mem.eql(u8, a, "release")) {
            var token: ?[]const u8 = null;
            for (rest[i + 1 ..], 0..) |b, j| {
                if (isHelpFlag(b)) return helpResult("sys resources release", usage.sys_resources_release, json, rest[i + 1 + j + 1 ..], dry_run) else if (std.mem.eql(u8, b, "--json")) json = true else if (std.mem.eql(u8, b, "--dry-run")) dry_run = true else if (std.mem.startsWith(u8, b, "-")) return fail("sys resources release", b, usage.sys_resources_release) else if (token == null) token = b else return fail("sys resources release", b, "unexpected extra positional argument");
            }
            const tok = token orelse return fail("sys resources release", "missing <owner_token>", usage.sys_resources_release);
            return .{ .ok = .{ .command = .{ .sys_resources_release = .{ .owner_token = tok } }, .json = json, .dry_run = dry_run } };
        } else {
            return fail("sys resources", a, u);
        }
    }
    return fail("sys resources", "missing resources subcommand", u);
}

fn parseSysInit(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.sys_init;
    var json = json_in;
    var dry_run = dry_in;
    var out: InitArgs = .{};
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("sys init", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("sys init", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.eql(u8, a, "--allow-cross-fs-copy")) {
            out.allow_cross_fs_copy = true;
        } else if (std.mem.eql(u8, a, "--ws-root")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("sys init", "missing value for --ws-root", "pass --ws-root <path>");
            }
            i += 1;
            out.ws_root = rest[i];
        } else if (std.mem.eql(u8, a, "--adapters")) {
            return fail("sys init", "--adapters was removed in v2.0.0", "MetaFS is now language-agnostic; declare warm_dirs / exclude_dirs in .metafs.json");
        } else if (std.mem.eql(u8, a, "--exclude")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("sys init", "missing value for --exclude", "pass --exclude <pattern>");
            }
            i += 1;
            if (!out.excludes.append(rest[i])) {
                return fail("sys init", "too many --exclude flags", "limit --exclude to 64 patterns");
            }
        } else {
            return fail("sys init", a, u);
        }
    }
    return .{ .ok = .{ .command = .{ .sys_init = out }, .json = json, .dry_run = dry_run } };
}

fn parseSysDoctor(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.sys_doctor;
    var json = json_in;
    var dry_run = dry_in;
    var repair = false;
    var rebuild_cache = false;
    for (rest, 0..) |a, idx| {
        if (isHelpFlag(a)) {
            return helpResult("sys doctor", u, json, rest[idx + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("sys doctor", "use `metafs sys lease revoke <slot_id> --ack-unsafe`");
        } else if (std.mem.eql(u8, a, "--revoke-lease") or std.mem.startsWith(u8, a, "--revoke-lease=")) {
            return failCode("sys doctor", "CLI_V1_REMOVED", "--revoke-lease was removed from sys doctor in CLI v2", "use: sys lease revoke <slot_id> --ack-unsafe");
        } else if (std.mem.eql(u8, a, "--repair")) {
            repair = true;
        } else if (std.mem.eql(u8, a, "--rebuild-cache")) {
            rebuild_cache = true;
        } else {
            return fail("sys doctor", a, u);
        }
    }
    return .{ .ok = .{ .command = .{ .sys_doctor = .{
        .repair = repair,
        .rebuild_cache = rebuild_cache,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseSysGc(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.sys_gc;
    var json = json_in;
    var dry_run = dry_in;
    var purge_warm_cache = false;
    for (rest, 0..) |a, idx| {
        if (isHelpFlag(a)) {
            return helpResult("sys gc", u, json, rest[idx + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("sys gc", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.eql(u8, a, "--purge-tombstones")) {
            return failCode("sys gc", "CLI_V1_REMOVED", "--purge-tombstones was removed in CLI v2", "tombstones were removed in v2; use `metafs rm` and `metafs sys gc [--purge-warm-cache]`");
        } else if (std.mem.eql(u8, a, "--purge-warm-cache")) {
            purge_warm_cache = true;
        } else {
            return fail("sys gc", a, u);
        }
    }
    return .{ .ok = .{ .command = .{ .sys_gc = .{ .purge_warm_cache = purge_warm_cache } }, .json = json, .dry_run = dry_run } };
}

pub fn parsePoolSizeBytes(raw: []const u8) ?u64 {
    if (raw.len < 2) return null;
    const unit = raw[raw.len - 1];
    const mult: u64 = switch (unit) {
        'M', 'm' => 1024 * 1024,
        'G', 'g' => 1024 * 1024 * 1024,
        'T', 't' => 1024 * 1024 * 1024 * 1024,
        else => return null,
    };
    const digits = raw[0 .. raw.len - 1];
    if (digits.len == 0) return null;
    for (digits) |ch| {
        if (ch < '0' or ch > '9') return null;
    }
    const count = std.fmt.parseInt(u64, digits, 10) catch return null;
    if (count == 0) return null;
    return std.math.mul(u64, count, mult) catch null;
}

fn parseSysPool(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.sys_pool_init;
    var json = json_in;
    var dry_run = dry_in;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("sys pool", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("sys pool init", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("sys pool init", a, u);
        } else {
            if (!std.mem.eql(u8, a, "init")) return fail("sys pool", a, u);
            return parseSysPoolInit(rest[i + 1 ..], json, dry_run);
        }
    }
    return fail("sys pool", "missing pool subcommand", u);
}

fn parseSysPoolInit(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.sys_pool_init;
    var json = json_in;
    var dry_run = dry_in;
    var out: PoolInitArgs = .{};
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("sys pool init", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("sys pool init", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.eql(u8, a, "--size")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("sys pool init", "missing value for --size", "pass --size <N><M|G|T>, e.g. 40G or 512M");
            }
            i += 1;
            const parsed_bytes = parsePoolSizeBytes(rest[i]) orelse {
                return fail("sys pool init", rest[i], "size must be a positive integer with M, G, or T suffix (e.g. 512M, 40G, 1T)");
            };
            out.size_str = rest[i];
            out.size_bytes = parsed_bytes;
        } else if (std.mem.eql(u8, a, "--fs")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("sys pool init", "missing value for --fs", "pass --fs btrfs|xfs");
            }
            i += 1;
            if (std.mem.eql(u8, rest[i], "btrfs")) {
                out.fs = .btrfs;
            } else if (std.mem.eql(u8, rest[i], "xfs")) {
                out.fs = .xfs;
            } else {
                return fail("sys pool init", rest[i], "expected btrfs or xfs");
            }
        } else if (std.mem.eql(u8, a, "--path")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("sys pool init", "missing value for --path", "pass --path <dir>");
            }
            i += 1;
            out.path = rest[i];
        } else {
            return fail("sys pool init", a, u);
        }
    }

    if (out.size_bytes < out.fs.minSizeBytes()) {
        const hint = switch (out.fs) {
            .btrfs => "btrfs loopback pool requires at least 256M",
            .xfs => "xfs loopback pool requires at least 300M",
        };
        return fail("sys pool init", out.size_str, hint);
    }

    return .{ .ok = .{ .command = .{ .sys_pool_init = out }, .json = json, .dry_run = dry_run } };
}

fn parseSysWarm(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.sys_warm;
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var from_src: ?[]const u8 = null;
    var jobs: ?u32 = null;
    var no_slot = false;
    var locks: LockArgList = .{};
    var lock_timeout_s: u64 = 300;
    var cmd_slice: []const [:0]const u8 = &.{};

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--")) {
            cmd_slice = rest[i + 1 ..];
            break;
        } else if (isHelpFlag(a)) {
            return helpResult("sys warm", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("sys warm", "use --overwrite-ref (export/pin) or --discard-unexported (rm)");
        } else if (std.mem.eql(u8, a, "--no-slot")) {
            no_slot = true;
        } else if (std.mem.eql(u8, a, "--jobs")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("sys warm", "missing value for --jobs", "pass --jobs <N>");
            }
            i += 1;
            jobs = parsePositiveU32(rest[i]) orelse return fail("sys warm", rest[i], "--jobs must be a positive integer >= 1");
        } else if (std.mem.eql(u8, a, "--lock")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("sys warm", "missing value for --lock", "pass --lock <name>[:count]");
            }
            i += 1;
            const parsed_lock = parseLockArg(rest[i]) orelse return fail("sys warm", rest[i], "expected --lock <name>[:count] with valid name and count >= 1");
            if (locks.hasName(parsed_lock.name)) return fail("sys warm", rest[i], "duplicate --lock name");
            if (!locks.append(parsed_lock)) return fail("sys warm", rest[i], "too many --lock flags (max 16)");
        } else if (std.mem.eql(u8, a, "--lock-wait-timeout")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("sys warm", "missing value for --lock-wait-timeout", "pass --lock-wait-timeout <seconds>");
            }
            i += 1;
            lock_timeout_s = std.fmt.parseInt(u64, rest[i], 10) catch return fail("sys warm", rest[i], "expected non-negative integer seconds");
        } else if (std.mem.eql(u8, a, "--from")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("sys warm", "missing value for --from", "pass --from host|<ws>");
            }
            i += 1;
            if (from_src != null) {
                return fail("sys warm", a, "duplicate --from option");
            }
            from_src = rest[i];
        } else if (std.mem.eql(u8, a, "--adapter") or
            std.mem.eql(u8, a, "--profile") or
            std.mem.eql(u8, a, "--optimize") or
            std.mem.eql(u8, a, "--step") or
            std.mem.eql(u8, a, "--target") or
            std.mem.eql(u8, a, "--features") or
            std.mem.eql(u8, a, "--offline"))
        {
            return fail("sys warm", a, "language-specific warm flags were removed in v2.0.0; configure warm_dirs in .metafs.json and pass `-- <cmd...>`");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("sys warm", a, u);
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("sys warm", a, "unexpected extra positional argument");
        }
    }
    if (ws != null and from_src != null) {
        return fail("sys warm", "conflicting positional <ws> and --from", u);
    }
    if (cmd_slice.len == 0) {
        return fail("sys warm", "missing warm command after `--`", u);
    }
    return .{ .ok = .{ .command = .{ .sys_warm = .{
        .from = from_src orelse ws,
        .jobs = jobs,
        .no_slot = no_slot,
        .locks = locks,
        .lock_wait_timeout_s = lock_timeout_s,
        .cmd = cmd_slice,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseSysLease(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.sys_lease_revoke;
    var json = json_in;
    var dry_run = dry_in;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("sys lease", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("sys lease revoke", "use --ack-unsafe instead of --force");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("sys lease", a, u);
        } else {
            if (!std.mem.eql(u8, a, "revoke")) return fail("sys lease", a, u);
            return parseSysLeaseRevoke(rest[i + 1 ..], json, dry_run);
        }
    }
    return fail("sys lease", "missing lease subcommand", u);
}

fn parseSysLeaseRevoke(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.sys_lease_revoke;
    var json = json_in;
    var dry_run = dry_in;
    var slot_id: ?i64 = null;
    var is_resource_lock = false;
    var ack_unsafe = false;
    for (rest, 0..) |a, idx| {
        if (isHelpFlag(a)) {
            return helpResult("sys lease revoke", u, json, rest[idx + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("sys lease revoke", "use --ack-unsafe instead of --force");
        } else if (std.mem.eql(u8, a, "--ack-unsafe")) {
            ack_unsafe = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("sys lease revoke", a, u);
        } else if (slot_id == null) {
            if (std.mem.startsWith(u8, a, "lock:")) {
                const raw_id = a["lock:".len..];
                slot_id = parsePositiveSlotId(raw_id) orelse {
                    return fail("sys lease revoke", a, "expected positive integer in lock:<lock_id>");
                };
                is_resource_lock = true;
            } else {
                slot_id = parsePositiveSlotId(a) orelse {
                    return fail("sys lease revoke", a, "expected positive integer <slot_id> or lock:<lock_id>");
                };
            }
        } else {
            return fail("sys lease revoke", a, "unexpected extra positional argument");
        }
    }
    const id = slot_id orelse return fail("sys lease revoke", "missing <slot_id|lock:<lock_id>> argument", u);
    if (!ack_unsafe) {
        return failCode(
            "sys lease revoke",
            "ACK_UNSAFE_REQUIRED",
            "revoking a build lease or resource lock requires explicit --ack-unsafe confirmation",
            "re-run with: metafs sys lease revoke <slot_id|lock:<lock_id>> --ack-unsafe",
        );
    }
    return .{ .ok = .{ .command = .{ .sys_lease_revoke = .{
        .slot_id = id,
        .is_resource_lock = is_resource_lock,
        .ack_unsafe = ack_unsafe,
    } }, .json = json, .dry_run = dry_run } };
}

pub fn normalizeReleaseVersion(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const ver = if (trimmed.len > 0 and trimmed[0] == 'v') trimmed[1..] else trimmed;
    if (ver.len == 0 or ver.len > 64) return null;
    if (ver[0] == '.') return null;
    if (std.mem.indexOf(u8, ver, "..") != null) return null;
    for (ver) |ch| {
        const ok = (ch >= '0' and ch <= '9') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= 'a' and ch <= 'z') or
            ch == '.' or ch == '_' or ch == '+' or ch == '-';
        if (!ok) return null;
    }
    return ver;
}

fn parseUpdate(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const u = usage.update;
    var json = json_in;
    var dry_run = dry_in;
    var version: ?[]const u8 = null;
    var check = false;
    var binary_only = false;

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (isHelpFlag(a)) {
            return helpResult("update", u, json, rest[i + 1 ..], dry_run);
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (isForceFlag(a)) {
            return failForceRemoved("update", "use --version <ver> to pin or reinstall a specific release");
        } else if (std.mem.eql(u8, a, "--check")) {
            check = true;
        } else if (std.mem.eql(u8, a, "--binary-only")) {
            binary_only = true;
        } else if (std.mem.eql(u8, a, "--version")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1]) or std.mem.startsWith(u8, rest[i + 1], "-")) {
                return fail("update", "missing value for --version", "pass --version <ver> (e.g. 1.1.6 or v1.1.6)");
            }
            i += 1;
            if (normalizeReleaseVersion(rest[i]) == null) {
                return fail("update", rest[i], "expected a version like 1.1.6 or v1.1.6");
            }
            version = rest[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("update", a, u);
        } else {
            return fail("update", a, "unexpected positional argument");
        }
    }

    return .{ .ok = .{ .command = .{ .update = .{
        .version = version,
        .check = check,
        .binary_only = binary_only,
    } }, .json = json, .dry_run = dry_run } };
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "all 26 canonical CLI v2 commands parse accurately" {
    // 1. create (default from = null -> host)
    {
        const r = parse(&.{ "metafs", "create", "w1" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("create", commandName(r.ok.command));
        try std.testing.expectEqualStrings("w1", r.ok.command.create.name);
        try std.testing.expect(r.ok.command.create.from == null);
        try std.testing.expect(r.ok.command.create.seeds == null);

        const r2 = parse(&.{
            "metafs",           "--json",          "create",             "w2",       "--from",      "pin:good",  "--seeds", "host",
            "--no-snap-source", "--require-clean", "--copy-build-cache", "--config", "/tmp/c.json", "--exclude", "*.log",   "--allow-cross-fs-copy",
            "--dry-run",
        });
        try std.testing.expect(r2 == .ok);
        try std.testing.expect(r2.ok.json);
        try std.testing.expect(r2.ok.dry_run);
        const c = r2.ok.command.create;
        try std.testing.expectEqualStrings("pin:good", c.from.?);
        try std.testing.expectEqualStrings("host", c.seeds.?);
        try std.testing.expect(c.no_snap_source);
        try std.testing.expect(c.require_clean);
        try std.testing.expect(c.copy_build_cache);
        try std.testing.expectEqualStrings("/tmp/c.json", c.config_path.?);
        try std.testing.expectEqual(@as(usize, 1), c.excludes.len);
        try std.testing.expectEqualStrings("*.log", c.excludes.slice()[0]);
        try std.testing.expect(c.allow_cross_fs_copy);
    }

    // 2. snap
    {
        const r = parse(&.{ "metafs", "snap", "w1", "-m", "before refactor" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("snap", commandName(r.ok.command));
        try std.testing.expectEqualStrings("w1", r.ok.command.snap.ws);
        try std.testing.expectEqualStrings("before refactor", r.ok.command.snap.message);
    }

    // 3. restore
    {
        const r = parse(&.{ "metafs", "restore", "w1", "w1@ckpt-1", "--snap-first", "--clean-ignored", "--clean-build" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("restore", commandName(r.ok.command));
        try std.testing.expectEqualStrings("w1", r.ok.command.restore.ws);
        try std.testing.expectEqualStrings("w1@ckpt-1", r.ok.command.restore.snapshot);
        try std.testing.expect(r.ok.command.restore.snap_first);
        try std.testing.expect(!r.ok.command.restore.discard_changes);
        try std.testing.expect(r.ok.command.restore.clean_ignored);
        try std.testing.expect(r.ok.command.restore.clean_build);
    }

    // 4. export
    {
        const r = parse(&.{ "metafs", "export", "w1@ckpt-2", "--branch", "feat/x", "-m", "ship", "--onto", "base", "--overwrite-ref", "--allow-branch-namespace" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("export", commandName(r.ok.command));
        const e = r.ok.command.@"export";
        try std.testing.expectEqualStrings("w1@ckpt-2", e.target);
        try std.testing.expectEqualStrings("feat/x", e.branch);
        try std.testing.expectEqualStrings("ship", e.message);
        try std.testing.expectEqual(core.ExportOnto.base, e.onto.?);
        try std.testing.expect(e.overwrite_ref);
        try std.testing.expect(e.allow_branch_namespace);
    }

    // 5. rm
    {
        const r = parse(&.{ "metafs", "rm", "w1", "--discard-unexported" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("rm", commandName(r.ok.command));
        try std.testing.expectEqualStrings("w1", r.ok.command.rm.ws);
        try std.testing.expect(r.ok.command.rm.discard_unexported);
    }

    // 6. pin
    {
        const r = parse(&.{ "metafs", "pin", "w1@ckpt-1", "release-rc1", "--overwrite-ref" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("pin", commandName(r.ok.command));
        try std.testing.expectEqualStrings("w1@ckpt-1", r.ok.command.pin.snapshot);
        try std.testing.expectEqualStrings("release-rc1", r.ok.command.pin.name);
        try std.testing.expect(r.ok.command.pin.overwrite_ref);
    }

    // 7. unpin
    {
        const r = parse(&.{ "metafs", "unpin", "release-rc1" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("unpin", commandName(r.ok.command));
        try std.testing.expectEqualStrings("release-rc1", r.ok.command.unpin.name);
    }

    // 8. exec
    {
        const r = parse(&.{ "metafs", "exec", "w1", "--jobs", "4", "--no-slot", "--lock", "gpu:2", "--lock", "db", "--slot-wait-timeout", "10", "--lock-wait-timeout", "15", "--git-shim=readonly", "--", "zig", "build", "--json", "--dry-run", "--force" });
        try std.testing.expect(r == .ok);
        try std.testing.expect(!r.ok.json);
        try std.testing.expect(!r.ok.dry_run);
        try std.testing.expectEqualStrings("exec", commandName(r.ok.command));
        const x = r.ok.command.exec;
        try std.testing.expectEqualStrings("w1", x.ws);
        try std.testing.expectEqual(@as(?u32, 4), x.jobs);
        try std.testing.expect(x.no_slot);
        try std.testing.expectEqual(@as(usize, 2), x.locks.len);
        try std.testing.expectEqualStrings("gpu", x.locks.slice()[0].name);
        try std.testing.expectEqual(@as(u32, 2), x.locks.slice()[0].count);
        try std.testing.expectEqualStrings("db", x.locks.slice()[1].name);
        try std.testing.expectEqual(@as(u32, 1), x.locks.slice()[1].count);
        try std.testing.expectEqual(@as(u64, 10), x.slot_wait_timeout_s);
        try std.testing.expectEqual(@as(u64, 15), x.lock_wait_timeout_s);
        try std.testing.expectEqual(core.GitShimMode.readonly, x.git_shim.?);
        try std.testing.expectEqual(@as(usize, 5), x.cmd.len);
        try std.testing.expectEqualStrings("--force", x.cmd[4]);
        try std.testing.expect(parse(&.{ "metafs", "exec", "w1", "--strict-cache", "--", "true" }) == .err);
        try std.testing.expect(parse(&.{ "metafs", "exec", "w1", "--lock", "gpu:0", "--", "true" }) == .err);
        try std.testing.expect(parse(&.{ "metafs", "exec", "w1", "--lock", "gpu", "--lock", "gpu:2", "--", "true" }) == .err);
    }

    // 9. ls
    {
        const r = parse(&.{ "metafs", "ls", "--deleted", "--json" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("ls", commandName(r.ok.command));
        try std.testing.expect(r.ok.command.ls.deleted);
        try std.testing.expect(r.ok.json);
    }

    // 10. show
    {
        const r = parse(&.{ "metafs", "show", "pin:good" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("show", commandName(r.ok.command));
        try std.testing.expectEqualStrings("pin:good", r.ok.command.show.target);
    }

    // 11. diff
    {
        const r = parse(&.{ "metafs", "diff", "w1@base..w1", "--stat" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("diff", commandName(r.ok.command));
        try std.testing.expectEqualStrings("w1@base..w1", r.ok.command.diff.target);
        try std.testing.expect(r.ok.command.diff.stat_only);
    }

    // 12. refs
    {
        const r = parse(&.{ "metafs", "refs", "--node", "w1", "--pins" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("refs", commandName(r.ok.command));
        try std.testing.expectEqualStrings("w1", r.ok.command.refs.node.?);
        try std.testing.expect(r.ok.command.refs.pins);
    }

    // 13. leases
    {
        const r = parse(&.{ "metafs", "leases", "--json" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("leases", commandName(r.ok.command));
    }

    // 14. ops
    {
        const r = parse(&.{ "metafs", "ops", "--all", "--node", "w1" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("ops", commandName(r.ok.command));
        try std.testing.expect(r.ok.command.ops.all);
        try std.testing.expectEqualStrings("w1", r.ok.command.ops.node.?);
    }

    // 15. env
    {
        const r = parse(&.{ "metafs", "env", "w1", "--format", "json", "--jobs", "2", "--git-shim=off" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("env", commandName(r.ok.command));
        try std.testing.expectEqual(core.EnvFormat.json, r.ok.command.env.format);
        try std.testing.expectEqual(@as(?u32, 2), r.ok.command.env.jobs);
        try std.testing.expectEqual(core.GitShimMode.off, r.ok.command.env.git_shim.?);
        try std.testing.expect(parse(&.{ "metafs", "env", "w1", "--strict-cache" }) == .err);
    }

    // 16. fork
    {
        const r = parse(&.{ "metafs", "fork", "w1", "w2", "--seeds", "none", "--no-snap-source", "--require-clean", "--copy-build-cache", "--config", "c.json", "--exclude", "dist/", "--allow-cross-fs-copy" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("fork", commandName(r.ok.command));
        const f = r.ok.command.fork;
        try std.testing.expectEqualStrings("w1", f.src);
        try std.testing.expectEqualStrings("w2", f.new_name);
        try std.testing.expectEqualStrings("none", f.seeds.?);
        try std.testing.expect(f.no_snap_source);
        try std.testing.expect(f.require_clean);
        try std.testing.expect(f.copy_build_cache);
        try std.testing.expectEqualStrings("c.json", f.config_path.?);
        try std.testing.expectEqual(@as(usize, 1), f.excludes.len);
        try std.testing.expect(f.allow_cross_fs_copy);
    }

    // 17. try (passthrough flags after -- untouched)
    {
        const r = parse(&.{ "metafs", "--dry-run", "try", "w1", "-m", "exp", "--jobs", "3", "--no-slot", "--lock", "db", "--slot-wait-timeout", "5", "--git-shim=readonly", "--", "cargo", "test", "--json", "--force" });
        try std.testing.expect(r == .ok);
        try std.testing.expect(r.ok.dry_run);
        try std.testing.expect(!r.ok.json);
        try std.testing.expectEqualStrings("try", commandName(r.ok.command));
        const t = r.ok.command.@"try";
        try std.testing.expectEqualStrings("w1", t.ws);
        try std.testing.expectEqualStrings("exp", t.message.?);
        try std.testing.expectEqual(@as(?u32, 3), t.jobs);
        try std.testing.expect(t.no_slot);
        try std.testing.expectEqual(@as(usize, 1), t.locks.len);
        try std.testing.expectEqual(@as(u64, 5), t.slot_wait_timeout_s);
        try std.testing.expectEqual(core.GitShimMode.readonly, t.git_shim.?);
        try std.testing.expectEqual(@as(usize, 4), t.cmd.len);
        try std.testing.expectEqualStrings("--json", t.cmd[2]);
        try std.testing.expectEqualStrings("--force", t.cmd[3]);
    }

    // 18. status
    {
        const r = parse(&.{ "metafs", "status", "w1" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("status", commandName(r.ok.command));
        try std.testing.expectEqualStrings("w1", r.ok.command.status.ws);
    }

    // 19. sys init
    {
        const r = parse(&.{ "metafs", "sys", "--json", "init", "--ws-root", "/pool", "--exclude", "tmp/", "--allow-cross-fs-copy" });
        try std.testing.expect(r == .ok);
        try std.testing.expect(r.ok.json);
        try std.testing.expectEqualStrings("sys init", commandName(r.ok.command));
        try std.testing.expectEqualStrings("/pool", r.ok.command.sys_init.ws_root.?);
        try std.testing.expectEqual(@as(usize, 1), r.ok.command.sys_init.excludes.len);
        try std.testing.expect(r.ok.command.sys_init.allow_cross_fs_copy);
        try std.testing.expect(parse(&.{ "metafs", "sys", "init", "--adapters", "rust,zig" }) == .err);
    }

    // 20. sys doctor
    {
        const r = parse(&.{ "metafs", "sys", "doctor", "--repair", "--rebuild-cache" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("sys doctor", commandName(r.ok.command));
        try std.testing.expect(r.ok.command.sys_doctor.repair);
        try std.testing.expect(r.ok.command.sys_doctor.rebuild_cache);
    }

    // 21. sys gc
    {
        const r = parse(&.{ "metafs", "sys", "gc", "--purge-warm-cache", "--dry-run" });
        try std.testing.expect(r == .ok);
        try std.testing.expect(r.ok.dry_run);
        try std.testing.expectEqualStrings("sys gc", commandName(r.ok.command));
        try std.testing.expect(r.ok.command.sys_gc.purge_warm_cache);
    }

    // 22. sys pool init
    {
        const r = parse(&.{ "metafs", "sys", "pool", "init", "--size", "1T", "--fs", "xfs", "--path", "/mnt/p" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("sys pool init", commandName(r.ok.command));
        try std.testing.expectEqual(PoolFs.xfs, r.ok.command.sys_pool_init.fs);
        try std.testing.expectEqualStrings("1T", r.ok.command.sys_pool_init.size_str);
        try std.testing.expectEqualStrings("/mnt/p", r.ok.command.sys_pool_init.path.?);
    }

    // 23. sys warm (language-agnostic `-- <cmd...>`)
    {
        const r_host_default = parse(&.{ "metafs", "sys", "warm", "--", "zig", "build" });
        try std.testing.expect(r_host_default == .ok);
        try std.testing.expect(r_host_default.ok.command.sys_warm.from == null);
        try std.testing.expectEqual(@as(usize, 2), r_host_default.ok.command.sys_warm.cmd.len);

        const r_from_host = parse(&.{ "metafs", "sys", "warm", "--from", "host", "--jobs", "4", "--lock", "gpu", "--", "cargo", "build" });
        try std.testing.expect(r_from_host == .ok);
        try std.testing.expectEqualStrings("host", r_from_host.ok.command.sys_warm.from.?);
        try std.testing.expectEqual(@as(?u32, 4), r_from_host.ok.command.sys_warm.jobs);
        try std.testing.expectEqual(@as(usize, 1), r_from_host.ok.command.sys_warm.locks.len);

        const r_from_ws = parse(&.{ "metafs", "sys", "warm", "w1", "--no-slot", "--", "make", "all" });
        try std.testing.expect(r_from_ws == .ok);
        try std.testing.expectEqualStrings("w1", r_from_ws.ok.command.sys_warm.from.?);
        try std.testing.expect(r_from_ws.ok.command.sys_warm.no_slot);

        try std.testing.expect(parse(&.{ "metafs", "sys", "warm" }) == .err);
        try std.testing.expect(parse(&.{ "metafs", "sys", "warm", "w1", "--from", "host", "--", "true" }) == .err);
        try std.testing.expect(parse(&.{ "metafs", "sys", "warm", "--adapter", "zig", "--", "true" }) == .err);
        try std.testing.expect(parse(&.{ "metafs", "sys", "warm", "--profile", "release", "--", "true" }) == .err);
        try std.testing.expect(parse(&.{ "metafs", "sys", "warm", "--optimize", "ReleaseSafe", "--", "true" }) == .err);
        try std.testing.expect(parse(&.{ "metafs", "sys", "warm", "--offline", "--", "true" }) == .err);
    }

    // 24. sys lease revoke
    {
        const r = parse(&.{ "metafs", "sys", "lease", "revoke", "7", "--ack-unsafe" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("sys lease revoke", commandName(r.ok.command));
        try std.testing.expectEqual(@as(i64, 7), r.ok.command.sys_lease_revoke.slot_id);
        try std.testing.expect(!r.ok.command.sys_lease_revoke.is_resource_lock);
        try std.testing.expect(r.ok.command.sys_lease_revoke.ack_unsafe);

        const rl = parse(&.{ "metafs", "sys", "lease", "revoke", "lock:12", "--ack-unsafe", "--dry-run" });
        try std.testing.expect(rl == .ok);
        try std.testing.expectEqual(@as(i64, 12), rl.ok.command.sys_lease_revoke.slot_id);
        try std.testing.expect(rl.ok.command.sys_lease_revoke.is_resource_lock);
        try std.testing.expect(rl.ok.dry_run);

        try std.testing.expect(parse(&.{ "metafs", "sys", "lease", "revoke", "lock:0", "--ack-unsafe" }) == .err);
        try std.testing.expect(parse(&.{ "metafs", "sys", "lease", "revoke", "lock:abc", "--ack-unsafe" }) == .err);
    }

    // 25. sys resources ls
    {
        const r = parse(&.{ "metafs", "sys", "resources", "ls", "--json" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("sys resources ls", commandName(r.ok.command));
        try std.testing.expect(r.ok.json);
    }

    // 26. sys resources release
    {
        const r = parse(&.{ "metafs", "sys", "resources", "release", "tok_deadbeef", "--dry-run" });
        try std.testing.expect(r == .ok);
        try std.testing.expectEqualStrings("sys resources release", commandName(r.ok.command));
        try std.testing.expectEqualStrings("tok_deadbeef", r.ok.command.sys_resources_release.owner_token);
        try std.testing.expect(r.ok.dry_run);
    }

    // version and help
    try std.testing.expectEqualStrings("version", commandName(parse(&.{ "metafs", "--version", "--json" }).ok.command));
    try std.testing.expectEqualStrings("help", commandName(parse(&.{ "metafs", "--help" }).ok.command));
}

test "all 10 removed v1 commands return CLI_V1_REMOVED with exact v2 hint" {
    const Case = struct {
        cmd: [:0]const u8,
        hint_substr: []const u8,
    };
    const cases = [_]Case{
        .{ .cmd = "list", .hint_substr = "ls [--deleted]" },
        .{ .cmd = "checkpoint", .hint_substr = "snap <ws> -m <msg>" },
        .{ .cmd = "commit", .hint_substr = "export <ws|snapshot> --branch metafs/<name> -m <msg>" },
        .{ .cmd = "init", .hint_substr = "sys init" },
        .{ .cmd = "doctor", .hint_substr = "sys doctor" },
        .{ .cmd = "gc", .hint_substr = "sys gc" },
        .{ .cmd = "warm", .hint_substr = "sys warm <ws>" },
        .{ .cmd = "pool", .hint_substr = "sys pool init" },
        .{ .cmd = "rollback", .hint_substr = "restore <ws> <snapshot>" },
        .{ .cmd = "tree", .hint_substr = "refs" },
    };
    for (cases) |c| {
        const r = parse(&.{ "metafs", c.cmd });
        try std.testing.expect(r == .err);
        try std.testing.expectEqualStrings("CLI_V1_REMOVED", r.err.error_code);
        try std.testing.expect(std.mem.indexOf(u8, r.err.hint, c.hint_substr) != null);
    }
}

test "FORCE_FLAG_REMOVED on commands and top-level" {
    const cases = [_]struct { argv: []const [:0]const u8, hint_substr: []const u8 }{
        .{ .argv = &.{ "metafs", "--force", "ls" }, .hint_substr = "--overwrite-ref" },
        .{ .argv = &.{ "metafs", "export", "w1", "--branch", "b", "-m", "m", "--force" }, .hint_substr = "--overwrite-ref" },
        .{ .argv = &.{ "metafs", "pin", "w1@base", "p", "--force" }, .hint_substr = "--overwrite-ref" },
        .{ .argv = &.{ "metafs", "rm", "w1", "--force" }, .hint_substr = "--discard-unexported" },
        .{ .argv = &.{ "metafs", "create", "w1", "--force" }, .hint_substr = "metafs rm" },
        .{ .argv = &.{ "metafs", "restore", "w1", "w1@base", "--force" }, .hint_substr = "--discard-changes" },
        .{ .argv = &.{ "metafs", "exec", "w1", "--force", "--", "true" }, .hint_substr = "after `--`" },
        .{ .argv = &.{ "metafs", "try", "w1", "--force", "--", "true" }, .hint_substr = "after `--`" },
    };
    for (cases) |c| {
        const r = parse(c.argv);
        try std.testing.expect(r == .err);
        try std.testing.expectEqualStrings("FORCE_FLAG_REMOVED", r.err.error_code);
        try std.testing.expect(std.mem.indexOf(u8, r.err.hint, c.hint_substr) != null);
    }
}

test "removed v1 flags, mutual exclusion, and ACK_UNSAFE_REQUIRED" {
    const fork_at = parse(&.{ "metafs", "fork", "w1", "w2", "--at", "base" });
    try std.testing.expectEqualStrings("CLI_V1_REMOVED", fork_at.err.error_code);
    try std.testing.expect(std.mem.indexOf(u8, fork_at.err.hint, "create <child> --from <parent>@<sel>") != null);

    const diff_against = parse(&.{ "metafs", "diff", "w1", "--against", "base" });
    try std.testing.expectEqualStrings("CLI_V1_REMOVED", diff_against.err.error_code);
    try std.testing.expect(std.mem.indexOf(u8, diff_against.err.hint, "diff <ws>@<sel>..<ws>") != null);

    const gc_tomb = parse(&.{ "metafs", "sys", "gc", "--purge-tombstones" });
    try std.testing.expectEqualStrings("CLI_V1_REMOVED", gc_tomb.err.error_code);

    const doc_revoke = parse(&.{ "metafs", "sys", "doctor", "--revoke-lease", "3" });
    try std.testing.expectEqualStrings("CLI_V1_REMOVED", doc_revoke.err.error_code);
    try std.testing.expect(std.mem.indexOf(u8, doc_revoke.err.hint, "sys lease revoke <slot_id> --ack-unsafe") != null);

    const doc_revoke_eq = parse(&.{ "metafs", "sys", "doctor", "--revoke-lease=3" });
    try std.testing.expectEqualStrings("CLI_V1_REMOVED", doc_revoke_eq.err.error_code);

    const mutex1 = parse(&.{ "metafs", "restore", "w1", "w1@base", "--discard-changes", "--snap-first" });
    try std.testing.expectEqualStrings("MUTUALLY_EXCLUSIVE_FLAGS", mutex1.err.error_code);
    const mutex2 = parse(&.{ "metafs", "restore", "w1", "w1@base", "--snap-first", "--discard-changes" });
    try std.testing.expectEqualStrings("MUTUALLY_EXCLUSIVE_FLAGS", mutex2.err.error_code);

    const no_ack = parse(&.{ "metafs", "sys", "lease", "revoke", "5" });
    try std.testing.expectEqualStrings("ACK_UNSAFE_REQUIRED", no_ack.err.error_code);
    const no_ack_dry = parse(&.{ "metafs", "sys", "lease", "revoke", "5", "--dry-run" });
    try std.testing.expectEqualStrings("ACK_UNSAFE_REQUIRED", no_ack_dry.err.error_code);
}

test "subcommand --help/-h and help <topic> return .help while exec -- --help passes through" {
    {
        const r = parse(&.{ "metafs", "create", "--help" });
        try std.testing.expect(r == .ok and r.ok.command == .help);
        try std.testing.expectEqualStrings("create", r.ok.command.help.topic.?);
        try std.testing.expect(!r.ok.json);
    }
    {
        const r = parse(&.{ "metafs", "create", "--help", "--json" });
        try std.testing.expect(r == .ok and r.ok.command == .help and r.ok.json);
        try std.testing.expectEqualStrings("create", r.ok.command.help.topic.?);
    }
    {
        const r = parse(&.{ "metafs", "sys", "--help", "--json" });
        try std.testing.expect(r == .ok and r.ok.command == .help and r.ok.json);
        try std.testing.expectEqualStrings("sys", r.ok.command.help.topic.?);
    }
    {
        const r = parse(&.{ "metafs", "sys", "init", "-h" });
        try std.testing.expect(r == .ok and r.ok.command == .help);
        try std.testing.expectEqualStrings("sys init", r.ok.command.help.topic.?);
    }
    {
        const r = parse(&.{ "metafs", "sys", "resources", "ls", "--help" });
        try std.testing.expect(r == .ok and r.ok.command == .help);
        try std.testing.expectEqualStrings("sys resources ls", r.ok.command.help.topic.?);
    }
    {
        const r = parse(&.{ "metafs", "help", "create", "--json" });
        try std.testing.expect(r == .ok and r.ok.command == .help and r.ok.json);
        try std.testing.expectEqualStrings("create", r.ok.command.help.topic.?);
    }
    {
        const r = parse(&.{ "metafs", "exec", "ws", "--", "ls", "--help" });
        try std.testing.expect(r == .ok and r.ok.command == .exec);
        try std.testing.expectEqualStrings("--help", r.ok.command.exec.cmd[1]);
    }
    {
        const r = parse(&.{ "metafs", "exec", "--help", "--json" });
        try std.testing.expect(r == .ok and r.ok.command == .help and r.ok.json);
        try std.testing.expectEqualStrings("exec", r.ok.command.help.topic.?);
    }
    {
        const r = parse(&.{ "metafs", "snap", "ws", "-m", "-h" });
        try std.testing.expect(r == .ok and r.ok.command == .snap);
        try std.testing.expectEqualStrings("-h", r.ok.command.snap.message);
    }
    {
        const r = parse(&.{ "metafs", "snap", "ws", "-m", "--help" });
        try std.testing.expect(r == .ok and r.ok.command == .snap);
        try std.testing.expectEqualStrings("--help", r.ok.command.snap.message);
    }
    {
        const r = parse(&.{ "metafs", "export", "ws", "--branch", "metafs/x", "-m", "-h" });
        try std.testing.expect(r == .ok and r.ok.command == .@"export");
        try std.testing.expectEqualStrings("-h", r.ok.command.@"export".message);
    }
    {
        const r = parse(&.{ "metafs", "sys", "bogus", "--help" });
        try std.testing.expect(r == .err);
        try std.testing.expectEqualStrings("INVALID_ARGUMENT", r.err.error_code);
    }
    {
        const r = parse(&.{ "metafs", "help", "sys", "bogus" });
        try std.testing.expect(r == .err);
        try std.testing.expectEqualStrings("INVALID_ARGUMENT", r.err.error_code);
    }
    {
        const r = parse(&.{ "metafs", "sys", "pool", "bogus", "--help" });
        try std.testing.expect(r == .err);
        try std.testing.expectEqualStrings("INVALID_ARGUMENT", r.err.error_code);
    }
    {
        const r = parse(&.{ "metafs", "sys", "lease", "bogus", "--help" });
        try std.testing.expect(r == .err);
        try std.testing.expectEqualStrings("INVALID_ARGUMENT", r.err.error_code);
    }
    {
        const r = parse(&.{ "metafs", "sys", "resources", "bogus", "--help" });
        try std.testing.expect(r == .err);
        try std.testing.expectEqualStrings("INVALID_ARGUMENT", r.err.error_code);
    }
    {
        const r = parse(&.{ "metafs", "sys", "init", "--help", "--json" });
        try std.testing.expect(r == .ok and r.ok.command == .help and r.ok.json);
        try std.testing.expectEqualStrings("sys init", r.ok.command.help.topic.?);
    }
}

test "update command parses flags, validates --version, and supports help" {
    {
        const r = parse(&.{ "metafs", "update" });
        try std.testing.expect(r == .ok and r.ok.command == .update);
        try std.testing.expectEqualStrings("update", commandName(r.ok.command));
        try std.testing.expect(r.ok.command.update.version == null);
        try std.testing.expect(!r.ok.command.update.check);
        try std.testing.expect(!r.ok.command.update.binary_only);
    }
    {
        const r = parse(&.{ "metafs", "update", "--check", "--json" });
        try std.testing.expect(r == .ok and r.ok.command == .update and r.ok.json);
        try std.testing.expect(r.ok.command.update.check);
    }
    {
        const r = parse(&.{ "metafs", "update", "--version", "v1.2.3", "--binary-only", "--dry-run" });
        try std.testing.expect(r == .ok and r.ok.command == .update and r.ok.dry_run);
        try std.testing.expectEqualStrings("v1.2.3", r.ok.command.update.version.?);
        try std.testing.expect(r.ok.command.update.binary_only);
    }
    {
        const r = parse(&.{ "metafs", "update", "--version", "../bad" });
        try std.testing.expect(r == .err);
        try std.testing.expectEqualStrings("INVALID_ARGUMENT", r.err.error_code);
    }
    {
        const r = parse(&.{ "metafs", "update", "--force" });
        try std.testing.expect(r == .err);
        try std.testing.expectEqualStrings("FORCE_FLAG_REMOVED", r.err.error_code);
    }
    {
        const r = parse(&.{ "metafs", "update", "--help", "--json" });
        try std.testing.expect(r == .ok and r.ok.command == .help and r.ok.json);
        try std.testing.expectEqualStrings("update", r.ok.command.help.topic.?);
    }
    {
        const r = parse(&.{ "metafs", "help", "update" });
        try std.testing.expect(r == .ok and r.ok.command == .help);
        try std.testing.expectEqualStrings("update", r.ok.command.help.topic.?);
    }
    {
        const r = parse(&.{ "metafs", "help", "config" });
        try std.testing.expect(r == .ok and r.ok.command == .help);
        try std.testing.expectEqualStrings("config", r.ok.command.help.topic.?);
        try std.testing.expect(!r.ok.json);
    }
    {
        const r = parse(&.{ "metafs", "help", "config", "--json" });
        try std.testing.expect(r == .ok and r.ok.command == .help and r.ok.json);
        try std.testing.expectEqualStrings("config", r.ok.command.help.topic.?);
    }
    {
        const r = parse(&.{ "metafs", "help", "config", "bogus" });
        try std.testing.expect(r == .err);
        try std.testing.expectEqualStrings("INVALID_ARGUMENT", r.err.error_code);
    }
    {
        const r0 = parse(&.{ "metafs", "log", "ws-a" });
        try std.testing.expect(r0 == .ok and r0.ok.command == .log);
        try std.testing.expectEqualStrings("log", commandName(r0.ok.command));
        try std.testing.expectEqualStrings("ws-a", r0.ok.command.log.ws);
        try std.testing.expectEqual(@as(u32, 20), r0.ok.command.log.limit);

        const r1 = parse(&.{ "metafs", "log", "ws-a", "--limit", "50", "--json" });
        try std.testing.expect(r1 == .ok and r1.ok.command == .log and r1.ok.json);
        try std.testing.expectEqual(@as(u32, 50), r1.ok.command.log.limit);

        const r2 = parse(&.{ "metafs", "log", "ws-a", "--limit=500" });
        try std.testing.expect(r2 == .ok and r2.ok.command == .log);
        try std.testing.expectEqual(@as(u32, 500), r2.ok.command.log.limit);

        try std.testing.expect(parse(&.{ "metafs", "log", "ws-a", "--limit", "0" }) == .err);
        try std.testing.expect(parse(&.{ "metafs", "log", "ws-a", "--limit", "501" }) == .err);

        const rh = parse(&.{ "metafs", "log", "--help", "--json" });
        try std.testing.expect(rh == .ok and rh.ok.command == .help and rh.ok.json);
        try std.testing.expectEqualStrings("log", rh.ok.command.help.topic.?);
    }
}
