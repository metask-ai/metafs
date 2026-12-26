//! Zero-allocation CLI argument parser for MetaFS M1 commands (DESIGN.md §7.1).

const std = @import("std");
const core = @import("core");

pub const RefSelector = union(enum) {
    base,
    head,
    ckpt: u64,
};

pub const InitArgs = struct {
    ws_root: ?[]const u8 = null,
};

pub const CreateArgs = struct {
    name: []const u8,
    from: ?[]const u8 = null,
};

pub const ForkArgs = struct {
    parent: []const u8,
    child: []const u8,
    at: ?RefSelector = null,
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
};

pub const DoctorArgs = struct {
    repair: bool = false,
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
        } else if (std.mem.eql(u8, a, "--ws-root")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("init", "missing value for --ws-root", "pass --ws-root <path>");
            }
            i += 1;
            out.ws_root = rest[i];
        } else {
            return fail("init", a, "usage: metafs init [--ws-root <path>] [--json]");
        }
    }
    return .{ .ok = .{ .command = .{ .init = out }, .json = json, .dry_run = dry_run } };
}

fn parseCreate(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var name: ?[]const u8 = null;
    var from: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--from")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("create", "missing value for --from", "pass --from <path>");
            }
            i += 1;
            from = rest[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("create", a, "usage: metafs create <name> [--from <path>] [--json]");
        } else if (name == null) {
            name = a;
        } else {
            return fail("create", a, "unexpected extra positional argument");
        }
    }
    const ws_name = name orelse return fail("create", "missing workspace <name>", "usage: metafs create <name> [--from <path>] [--json]");
    return .{ .ok = .{ .command = .{ .create = .{ .name = ws_name, .from = from } }, .json = json, .dry_run = dry_run } };
}

fn parseFork(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var parent: ?[]const u8 = null;
    var child: ?[]const u8 = null;
    var at: ?RefSelector = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--at")) {
            if (i + 1 >= rest.len or !isValidOptionValue(rest[i + 1])) {
                return fail("fork", "missing value for --at", "pass --at <base|ckpt-N>");
            }
            i += 1;
            at = parseRefSelector(rest[i], false) orelse return fail("fork", rest[i], "expected base or ckpt-N");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return fail("fork", a, "usage: metafs fork <parent> <child> [--at <base|ckpt-N>] [--json]");
        } else if (parent == null) {
            parent = a;
        } else if (child == null) {
            child = a;
        } else {
            return fail("fork", a, "unexpected extra positional argument");
        }
    }
    const p = parent orelse return fail("fork", "missing <parent> argument", "usage: metafs fork <parent> <child> [--at <base|ckpt-N>]");
    const c = child orelse return fail("fork", "missing <child> argument", "usage: metafs fork <parent> <child> [--at <base|ckpt-N>]");
    return .{ .ok = .{ .command = .{ .fork = .{ .parent = p, .child = c, .at = at } }, .json = json, .dry_run = dry_run } };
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
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--purge-tombstones")) {
            purge = true;
        } else {
            return fail("gc", a, "usage: metafs gc [--purge-tombstones] [--dry-run] [--json]");
        }
    }
    return .{ .ok = .{ .command = .{ .gc = .{ .purge_tombstones = purge } }, .json = json, .dry_run = dry_run } };
}

fn parseDoctor(rest: []const [:0]const u8, json_in: bool, dry_in: bool) ParseResult {
    var json = json_in;
    var dry_run = dry_in;
    var repair = false;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--repair")) {
            repair = true;
        } else {
            return fail("doctor", a, "usage: metafs doctor [--repair] [--dry-run] [--json]");
        }
    }
    return .{ .ok = .{ .command = .{ .doctor = .{ .repair = repair } }, .json = json, .dry_run = dry_run } };
}
