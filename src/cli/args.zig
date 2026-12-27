//! Zero-allocation CLI argument parser for MetaFS M1/M2 commands (DESIGN.md §7.1).

const std = @import("std");
const core = @import("core");
const adapter = @import("adapter");

pub const max_cli_excludes: usize = 64;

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

pub const RefSelector = union(enum) {
    base,
    head,
    ckpt: u64,
};

pub const InitArgs = struct {
    ws_root: ?[]const u8 = null,
    adapters_csv: ?[]const u8 = null,
    excludes: ExcludeList = .{},
    allow_cross_fs_copy: bool = false,
};

pub const CreateArgs = struct {
    name: []const u8,
    from: ?[]const u8 = null,
    config_path: ?[]const u8 = null,
    excludes: ExcludeList = .{},
    allow_cross_fs_copy: bool = false,
};

pub const ForkArgs = struct {
    parent: []const u8,
    child: []const u8,
    at: ?RefSelector = null,
    copy_build_cache: bool = false,
};

pub const TreeArgs = struct {
    all: bool = false,
    detail: bool = false,
};

pub const ListArgs = struct {
    all: bool = false,
};

pub const StatusArgs = struct {
    ws: []const u8,
};

pub const DiffArgs = struct {
    ws: []const u8,
    against: RefSelector = .base,
    stat_only: bool = false,
};

pub const CheckpointArgs = struct {
    ws: []const u8,
    message: []const u8,
};

pub const RollbackArgs = struct {
    ws: []const u8,
    to: RefSelector,
    clean_build: bool = false,
};

pub const CommitArgs = struct {
    ws: []const u8,
    branch: []const u8,
    message: []const u8,
    onto: ?core.ExportOnto = null,
    force: bool = false,
    allow_non_metafs_branch: bool = false,
};

pub const RmArgs = struct {
    ws: []const u8,
    force: bool = false,
};

pub const GcArgs = struct {
    purge_tombstones: bool = false,
    purge_warm_cache: bool = false,
};

pub const LeasesArgs = struct {};

pub const DoctorArgs = struct {
    repair: bool = false,
    revoke_lease: ?i64 = null,
    ack_unsafe: bool = false,
};

pub const EnvArgs = struct {
    ws: []const u8,
    format: adapter.EnvFormat = .dotenv,
    jobs: ?u32 = null,
    strict_cache: bool = false,
    git_shim: ?core.GitShimMode = null,
};

pub const ExecArgs = struct {
    ws: []const u8,
    jobs: ?u32 = null,
    no_slot: bool = false,
    strict_cache: bool = false,
    slot_wait_timeout_s: u64 = 300,
    git_shim: ?core.GitShimMode = null,
    cmd: []const [:0]const u8,
};

pub const WarmArgs = struct {
    ws: []const u8,
    profile: ?[]const u8 = null,
    target_triple: ?[]const u8 = null,
    features_csv: ?[]const u8 = null,
    offline: bool = false,
    jobs: ?u32 = null,
    no_slot: bool = false,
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

pub const Command = union(enum) {
    version,
    help,
    init: InitArgs,
    create: CreateArgs,
    fork: ForkArgs,
    tree: TreeArgs,
    list: ListArgs,
    status: StatusArgs,
    diff: DiffArgs,
    checkpoint: CheckpointArgs,
    rollback: RollbackArgs,
    commit: CommitArgs,
    rm: RmArgs,
    gc: GcArgs,
    doctor: DoctorArgs,
    leases: LeasesArgs,
    env: EnvArgs,
    exec: ExecArgs,
    warm: WarmArgs,
    pool_init: PoolInitArgs,
};

pub const ParsedCli = struct {
    command: Command,
    json: bool = false,
    dry_run: bool = false,
};

pub const ParseError = struct {
    command: []const u8,
    message: []const u8,
    hint: []const u8,
};

pub const ParseResult = union(enum) {
    ok: ParsedCli,
    err: ParseError,
};

pub fn parseRefSelector(raw: []const u8, allow_head: bool) ?RefSelector {
    if (std.mem.eql(u8, raw, "base")) return .base;
    if (allow_head and (std.mem.eql(u8, raw, "head") or std.mem.eql(u8, raw, "HEAD"))) return .head;
    if (std.mem.startsWith(u8, raw, "ckpt-")) {
        const digits = raw["ckpt-".len..];
        if (digits.len == 0) return null;
        for (digits) |ch| {
            if (ch < '0' or ch > '9') return null;
        }
        const seq = std.fmt.parseInt(u64, digits, 10) catch return null;
        return .{ .ckpt = seq };
    }
    return null;
}

fn isValidOptionValue(val: []const u8) bool {
    return val.len > 0;
}

fn fail(cmd: []const u8, msg: []const u8, hint: []const u8) ParseResult {
    return .{ .err = .{ .command = cmd, .message = msg, .hint = hint } };
}

pub fn parse(args: []const [:0]const u8) ParseResult {
    if (args.len <= 1) return .{ .ok = .{ .command = .help } };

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
            return parseVersionOrHelp(args[i + 1 ..], .help, json, dry_run);
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("cli", a, "run `metafs --help` for supported commands and flags");
        } else {
            cmd_idx = i;
            break;
        }
    }

    const start = cmd_idx orelse return .{ .ok = .{ .command = .help, .json = json, .dry_run = dry_run } };
    const cmd_name = args[start];
    const rest = args[start + 1 ..];

    if (std.mem.eql(u8, cmd_name, "init")) return parseInit(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "create")) return parseCreate(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "fork")) return parseFork(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "tree")) return parseTree(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "list")) return parseList(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "status")) return parseStatus(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "diff")) return parseDiff(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "checkpoint")) return parseCheckpoint(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "rollback")) return parseRollback(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "commit")) return parseCommit(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "rm")) return parseRm(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "gc")) return parseGc(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "doctor")) return parseDoctor(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "leases")) return parseLeases(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "env")) return parseEnv(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "exec")) return parseExec(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "warm")) return parseWarm(rest, json, dry_run);
    if (std.mem.eql(u8, cmd_name, "pool")) return parsePool(rest, json, dry_run);

    return fail("cli", cmd_name, "run `metafs --help` for supported commands");
}

fn parseVersionOrHelp(rest: []const [:0]const u8, cmd: Command, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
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

fn parseInit(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var out: InitArgs = .{};
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--allow-cross-fs-copy")) {
            out.allow_cross_fs_copy = true;
        } else if (std.mem.eql(u8, a, "--ws-root")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("init", "missing value for --ws-root", "pass --ws-root <path>");
            }
            i += 1;
            out.ws_root = rest[i];
        } else if (std.mem.eql(u8, a, "--adapters")) {
            if (i + 1 >= rest.len) {
                return fail("init", "missing value for --adapters", "pass --adapters cpp,rust,zig");
            }
            i += 1;
            out.adapters_csv = rest[i];
        } else if (std.mem.eql(u8, a, "--exclude")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("init", "missing value for --exclude", "pass --exclude <pattern>");
            }
            i += 1;
            if (!out.excludes.append(rest[i])) {
                return fail("init", "too many --exclude flags", "limit --exclude to 64 patterns");
            }
        } else {
            return fail("init", a, "usage: metafs init [--ws-root <path>] [--adapters cpp,rust,zig] [--exclude <pattern>] [--allow-cross-fs-copy] [--json]");
        }
    }
    return .{ .ok = .{ .command = .{ .init = out }, .json = json, .dry_run = dry_run } };
}

fn parseCreate(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var name: ?[]const u8 = null;
    var from: ?[]const u8 = null;
    var config_path: ?[]const u8 = null;
    var excludes: ExcludeList = .{};
    var allow_cross_fs_copy = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--allow-cross-fs-copy")) {
            allow_cross_fs_copy = true;
        } else if (std.mem.eql(u8, a, "--from")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("create", "missing value for --from", "pass --from <path>");
            }
            i += 1;
            from = rest[i];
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
            return fail("create", a, "usage: metafs create <name> [--from <path>] [--exclude <pattern>] [--config <path>] [--allow-cross-fs-copy] [--json]");
        } else if (name == null) {
            name = a;
        } else {
            return fail("create", a, "unexpected extra positional argument");
        }
    }
    const ws_name = name orelse return fail("create", "missing workspace <name>", "usage: metafs create <name> [--from <path>] [--exclude <pattern>] [--config <path>] [--allow-cross-fs-copy] [--json]");
    return .{ .ok = .{ .command = .{ .create = .{
        .name = ws_name,
        .from = from,
        .config_path = config_path,
        .excludes = excludes,
        .allow_cross_fs_copy = allow_cross_fs_copy,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseFork(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var parent: ?[]const u8 = null;
    var child: ?[]const u8 = null;
    var at: ?RefSelector = null;
    var copy_build_cache = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--copy-build-cache")) {
            copy_build_cache = true;
        } else if (std.mem.eql(u8, a, "--at")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("fork", "missing value for --at", "pass --at <base|ckpt-N>");
            }
            i += 1;
            at = parseRefSelector(rest[i], false) orelse return fail("fork", rest[i], "expected base or ckpt-N");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("fork", a, "usage: metafs fork <parent> <child> [--at <base|ckpt-N>] [--copy-build-cache] [--json]");
        } else if (parent == null) {
            parent = a;
        } else if (child == null) {
            child = a;
        } else {
            return fail("fork", a, "unexpected extra positional argument");
        }
    }
    const p = parent orelse return fail("fork", "missing <parent> argument", "usage: metafs fork <parent> <child> [--at <base|ckpt-N>] [--copy-build-cache]");
    const c = child orelse return fail("fork", "missing <child> argument", "usage: metafs fork <parent> <child> [--at <base|ckpt-N>] [--copy-build-cache]");
    return .{ .ok = .{ .command = .{ .fork = .{
        .parent = p,
        .child = c,
        .at = at,
        .copy_build_cache = copy_build_cache,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseTree(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var out: TreeArgs = .{};
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--all")) {
            out.all = true;
        } else if (std.mem.eql(u8, a, "--detail")) {
            out.detail = true;
        } else {
            return fail("tree", a, "usage: metafs tree [--all] [--detail] [--json]");
        }
    }
    return .{ .ok = .{ .command = .{ .tree = out }, .json = json, .dry_run = dry_run } };
}

fn parseList(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var out: ListArgs = .{};
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--all")) {
            out.all = true;
        } else {
            return fail("list", a, "usage: metafs list [--all] [--json]");
        }
    }
    return .{ .ok = .{ .command = .{ .list = out }, .json = json, .dry_run = dry_run } };
}

fn parseStatus(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("status", a, "usage: metafs status <ws> [--json]");
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("status", a, "unexpected extra positional argument");
        }
    }
    const target = ws orelse return fail("status", "missing <ws> argument", "usage: metafs status <ws> [--json]");
    return .{ .ok = .{ .command = .{ .status = .{ .ws = target } }, .json = json, .dry_run = dry_run } };
}

fn parseDiff(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var against: RefSelector = .base;
    var stat_only = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--stat")) {
            stat_only = true;
        } else if (std.mem.eql(u8, a, "--against")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("diff", "missing value for --against", "pass --against <base|head|ckpt-N>");
            }
            i += 1;
            against = parseRefSelector(rest[i], true) orelse return fail("diff", rest[i], "expected base, head, or ckpt-N");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("diff", a, "usage: metafs diff <ws> [--against base|head|ckpt-N] [--stat] [--json]");
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("diff", a, "unexpected extra positional argument");
        }
    }
    const target = ws orelse return fail("diff", "missing <ws> argument", "usage: metafs diff <ws> [--against base|head|ckpt-N] [--stat] [--json]");
    return .{ .ok = .{ .command = .{ .diff = .{ .ws = target, .against = against, .stat_only = stat_only } }, .json = json, .dry_run = dry_run } };
}

fn parseCheckpoint(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var msg: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "-m") or std.mem.eql(u8, a, "--message")) {
            if (i + 1 >= rest.len) {
                return fail("checkpoint", "missing value for -m", "pass -m <message>");
            }
            i += 1;
            msg = rest[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("checkpoint", a, "usage: metafs checkpoint <ws> -m <message> [--json]");
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("checkpoint", a, "unexpected extra positional argument");
        }
    }
    const target = ws orelse return fail("checkpoint", "missing <ws> argument", "usage: metafs checkpoint <ws> -m <message> [--json]");
    const message = msg orelse return fail("checkpoint", "missing -m <message>", "pass -m <message>");
    if (message.len == 0) return fail("checkpoint", "checkpoint message cannot be empty", "pass a non-empty -m <message>");
    return .{ .ok = .{ .command = .{ .checkpoint = .{ .ws = target, .message = message } }, .json = json, .dry_run = dry_run } };
}

fn parseRollback(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var to: ?RefSelector = null;
    var clean_build = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--clean-build")) {
            clean_build = true;
        } else if (std.mem.eql(u8, a, "--to")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("rollback", "missing value for --to", "pass --to <base|ckpt-N>");
            }
            i += 1;
            to = parseRefSelector(rest[i], false) orelse return fail("rollback", rest[i], "expected base or ckpt-N");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("rollback", a, "usage: metafs rollback <ws> --to <base|ckpt-N> [--clean-build] [--dry-run] [--json]");
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("rollback", a, "unexpected extra positional argument");
        }
    }
    const target = ws orelse return fail("rollback", "missing <ws> argument", "usage: metafs rollback <ws> --to <base|ckpt-N> [--clean-build] [--dry-run]");
    const dest = to orelse return fail("rollback", "missing --to <base|ckpt-N>", "pass --to <base|ckpt-N>");
    return .{ .ok = .{ .command = .{ .rollback = .{ .ws = target, .to = dest, .clean_build = clean_build } }, .json = json, .dry_run = dry_run } };
}

fn parseCommit(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var branch: ?[]const u8 = null;
    var msg: ?[]const u8 = null;
    var onto: ?core.ExportOnto = null;
    var force = false;
    var allow_non_metafs = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--force")) {
            force = true;
        } else if (std.mem.eql(u8, a, "--allow-non-metafs-branch")) {
            allow_non_metafs = true;
        } else if (std.mem.eql(u8, a, "--branch")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("commit", "missing value for --branch", "pass --branch <name>");
            }
            i += 1;
            branch = rest[i];
        } else if (std.mem.eql(u8, a, "-m") or std.mem.eql(u8, a, "--message")) {
            if (i + 1 >= rest.len) {
                return fail("commit", "missing value for -m", "pass -m <message>");
            }
            i += 1;
            msg = rest[i];
        } else if (std.mem.eql(u8, a, "--onto")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("commit", "missing value for --onto", "pass --onto head or --onto base");
            }
            i += 1;
            if (std.mem.eql(u8, rest[i], "head")) {
                onto = .head;
            } else if (std.mem.eql(u8, rest[i], "base")) {
                onto = .base;
            } else {
                return fail("commit", rest[i], "expected --onto head or --onto base");
            }
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("commit", a, "usage: metafs commit <ws> --branch <name> -m <msg> [--onto head|base] [--force] [--allow-non-metafs-branch] [--dry-run] [--json]");
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("commit", a, "unexpected extra positional argument");
        }
    }
    const target = ws orelse return fail("commit", "missing <ws> argument", "usage: metafs commit <ws> --branch <name> -m <msg>");
    const br = branch orelse return fail("commit", "missing --branch <name>", "pass --branch <name>");
    const message = msg orelse return fail("commit", "missing -m <message>", "pass -m <message>");
    if (message.len == 0) return fail("commit", "commit message cannot be empty", "pass a non-empty -m <message>");
    return .{ .ok = .{ .command = .{ .commit = .{
        .ws = target,
        .branch = br,
        .message = message,
        .onto = onto,
        .force = force,
        .allow_non_metafs_branch = allow_non_metafs,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseRm(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var force = false;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--force")) {
            force = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("rm", a, "usage: metafs rm <ws> [--force] [--dry-run] [--json]");
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("rm", a, "unexpected extra positional argument");
        }
    }
    const target = ws orelse return fail("rm", "missing <ws> argument", "usage: metafs rm <ws> [--force] [--dry-run] [--json]");
    return .{ .ok = .{ .command = .{ .rm = .{ .ws = target, .force = force } }, .json = json, .dry_run = dry_run } };
}

fn parseGc(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var purge = false;
    var purge_warm = false;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--purge-tombstones")) {
            purge = true;
        } else if (std.mem.eql(u8, a, "--purge-warm-cache")) {
            purge_warm = true;
        } else {
            return fail("gc", a, "usage: metafs gc [--purge-tombstones] [--purge-warm-cache] [--dry-run] [--json]");
        }
    }
    return .{ .ok = .{ .command = .{ .gc = .{ .purge_tombstones = purge, .purge_warm_cache = purge_warm } }, .json = json, .dry_run = dry_run } };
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

fn parseDoctor(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const usage = "usage: metafs doctor [--repair] [--revoke-lease <slot_id> --ack-unsafe] [--dry-run] [--json]";
    var json = json_in;
    var dry_run = dry_in;
    var repair = false;
    var revoke_lease: ?i64 = null;
    var ack_unsafe = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--repair")) {
            repair = true;
        } else if (std.mem.eql(u8, a, "--ack-unsafe")) {
            ack_unsafe = true;
        } else if (std.mem.startsWith(u8, a, "--revoke-lease=")) {
            const raw = a["--revoke-lease=".len..];
            revoke_lease = parsePositiveSlotId(raw) orelse {
                return fail("doctor", raw, "expected positive integer slot_id for --revoke-lease");
            };
        } else if (std.mem.eql(u8, a, "--revoke-lease")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("doctor", "missing value for --revoke-lease", "pass --revoke-lease <slot_id>");
            }
            i += 1;
            revoke_lease = parsePositiveSlotId(rest[i]) orelse {
                return fail("doctor", rest[i], "expected positive integer slot_id for --revoke-lease");
            };
        } else {
            return fail("doctor", a, usage);
        }
    }
    if (ack_unsafe and revoke_lease == null) {
        return fail("doctor", "--ack-unsafe requires --revoke-lease <slot_id>", usage);
    }
    return .{ .ok = .{ .command = .{ .doctor = .{
        .repair = repair,
        .revoke_lease = revoke_lease,
        .ack_unsafe = ack_unsafe,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseLeases(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else {
            return fail("leases", a, "usage: metafs leases [--json]");
        }
    }
    return .{ .ok = .{ .command = .{ .leases = .{} }, .json = json, .dry_run = dry_run } };
}

fn parseEnv(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var format: adapter.EnvFormat = .dotenv;
    var jobs: ?u32 = null;
    var strict_cache = false;
    var git_shim_mode: ?core.GitShimMode = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--strict-cache")) {
            strict_cache = true;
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
            const n = std.fmt.parseInt(u32, rest[i], 10) catch return fail("env", rest[i], "expected positive integer for --jobs");
            if (n == 0) return fail("env", rest[i], "--jobs must be >= 1");
            jobs = n;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("env", a, "usage: metafs env <ws> [--format dotenv|sh|json] [--jobs N] [--strict-cache] [--git-shim=readonly|off]");
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("env", a, "unexpected extra positional argument");
        }
    }
    const target = ws orelse return fail("env", "missing <ws> argument", "usage: metafs env <ws> [--format dotenv|sh|json] [--jobs N] [--strict-cache] [--git-shim=readonly|off]");
    return .{ .ok = .{ .command = .{ .env = .{
        .ws = target,
        .format = format,
        .jobs = jobs,
        .strict_cache = strict_cache,
        .git_shim = git_shim_mode,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseExec(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var jobs: ?u32 = null;
    var no_slot = false;
    var strict_cache = false;
    var git_shim_mode: ?core.GitShimMode = null;
    var timeout_s: u64 = 300;
    var cmd_slice: []const [:0]const u8 = &.{};

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--")) {
            cmd_slice = rest[i + 1 ..];
            break;
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--no-slot")) {
            no_slot = true;
        } else if (std.mem.eql(u8, a, "--strict-cache")) {
            strict_cache = true;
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
            const n = std.fmt.parseInt(u32, rest[i], 10) catch return fail("exec", rest[i], "expected positive integer for --jobs");
            if (n == 0) return fail("exec", rest[i], "--jobs must be >= 1");
            jobs = n;
        } else if (std.mem.eql(u8, a, "--slot-wait-timeout")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("exec", "missing value for --slot-wait-timeout", "pass --slot-wait-timeout <seconds>");
            }
            i += 1;
            timeout_s = std.fmt.parseInt(u64, rest[i], 10) catch return fail("exec", rest[i], "expected non-negative integer seconds");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("exec", a, "usage: metafs exec <ws> [--jobs N] [--no-slot] [--strict-cache] [--slot-wait-timeout S] [--git-shim=readonly|off] -- <cmd...>");
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("exec", a, "separate child command with `--`");
        }
    }
    const target = ws orelse return fail("exec", "missing <ws> argument", "usage: metafs exec <ws> [flags] -- <cmd...>");
    if (cmd_slice.len == 0) return fail("exec", "missing command after `--`", "usage: metafs exec <ws> [flags] -- <cmd...>");
    return .{ .ok = .{ .command = .{ .exec = .{
        .ws = target,
        .jobs = jobs,
        .no_slot = no_slot,
        .strict_cache = strict_cache,
        .slot_wait_timeout_s = timeout_s,
        .git_shim = git_shim_mode,
        .cmd = cmd_slice,
    } }, .json = json, .dry_run = dry_run } };
}

fn parseWarm(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var ws: ?[]const u8 = null;
    var profile: ?[]const u8 = null;
    var target_triple: ?[]const u8 = null;
    var features_csv: ?[]const u8 = null;
    var offline = false;
    var jobs: ?u32 = null;
    var no_slot = false;

    const usage = "usage: metafs warm <ws> [--profile <dev|release>] [--target <triple>] [--features <csv>] [--offline] [--jobs N] [--no-slot] [--dry-run] [--json]";

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--offline")) {
            offline = true;
        } else if (std.mem.eql(u8, a, "--no-slot")) {
            no_slot = true;
        } else if (std.mem.eql(u8, a, "--jobs")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("warm", "missing value for --jobs", "pass --jobs <N>");
            }
            i += 1;
            const n = std.fmt.parseInt(u32, rest[i], 10) catch return fail("warm", rest[i], "expected positive integer for --jobs");
            if (n == 0) return fail("warm", rest[i], "--jobs must be >= 1");
            jobs = n;
        } else if (std.mem.eql(u8, a, "--profile")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("warm", "missing value for --profile", "pass --profile dev|release");
            }
            i += 1;
            if (!std.mem.eql(u8, rest[i], "dev") and !std.mem.eql(u8, rest[i], "release")) {
                return fail("warm", rest[i], "expected dev or release");
            }
            profile = rest[i];
        } else if (std.mem.eql(u8, a, "--target")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("warm", "missing value for --target", "pass --target <triple>");
            }
            i += 1;
            target_triple = rest[i];
        } else if (std.mem.eql(u8, a, "--features")) {
            if (i + 1 >= rest.len) {
                return fail("warm", "missing value for --features", "pass --features <csv>");
            }
            i += 1;
            features_csv = rest[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("warm", a, usage);
        } else if (ws == null) {
            ws = a;
        } else {
            return fail("warm", a, "unexpected extra positional argument");
        }
    }
    const target_ws = ws orelse return fail("warm", "missing <ws> argument", usage);
    return .{ .ok = .{ .command = .{ .warm = .{
        .ws = target_ws,
        .profile = profile,
        .target_triple = target_triple,
        .features_csv = features_csv,
        .offline = offline,
        .jobs = jobs,
        .no_slot = no_slot,
    } }, .json = json, .dry_run = dry_run } };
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

fn parsePool(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    const usage = "usage: metafs pool init [--size <40G|512M|...>] [--fs <btrfs|xfs>] [--path <dir>] [--dry-run] [--json]";
    if (rest.len == 0) return fail("pool", "missing pool subcommand", usage);
    if (!std.mem.eql(u8, rest[0], "init")) return fail("pool", rest[0], usage);

    var json = json_in;
    var dry_run = dry_in;
    var out: PoolInitArgs = .{};
    var i: usize = 1;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--size")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("pool", "missing value for --size", "pass --size <N><M|G|T>, e.g. 40G or 512M");
            }
            i += 1;
            const parsed_bytes = parsePoolSizeBytes(rest[i]) orelse {
                return fail("pool", rest[i], "size must be a positive integer with M, G, or T suffix (e.g. 512M, 40G, 1T)");
            };
            out.size_str = rest[i];
            out.size_bytes = parsed_bytes;
        } else if (std.mem.eql(u8, a, "--fs")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("pool", "missing value for --fs", "pass --fs btrfs|xfs");
            }
            i += 1;
            if (std.mem.eql(u8, rest[i], "btrfs")) {
                out.fs = .btrfs;
            } else if (std.mem.eql(u8, rest[i], "xfs")) {
                out.fs = .xfs;
            } else {
                return fail("pool", rest[i], "expected btrfs or xfs");
            }
        } else if (std.mem.eql(u8, a, "--path")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("pool", "missing value for --path", "pass --path <dir>");
            }
            i += 1;
            out.path = rest[i];
        } else {
            return fail("pool", a, usage);
        }
    }

    if (out.size_bytes < out.fs.minSizeBytes()) {
        const hint = switch (out.fs) {
            .btrfs => "btrfs loopback pool requires at least 256M",
            .xfs => "xfs loopback pool requires at least 300M",
        };
        return fail("pool", out.size_str, hint);
    }

    return .{ .ok = .{ .command = .{ .pool_init = out }, .json = json, .dry_run = dry_run } };
}
