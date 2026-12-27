//! Opt-in read-only `git` shim via multi-call `metafs` symlink (`$METAFS_HOME/shims/readonly/git`).
//! Keeps zero `.git` inside workspace `work/` trees, blocks mutating/escape git invocations with
//! exit code 126, scrubs ambient `GIT_*` / `METAFS_GIT_SHIM_*` vars before `execve`, and pins
//! read-only git config flags so node external `index` and host `.git` stay untouched.

const std = @import("std");
const core = @import("core");
const store = @import("store");
const git = @import("git");
const commands = @import("commands.zig");

const Io = std.Io;
const Dir = Io.Dir;

var shim_tmp_counter: std.atomic.Value(u64) = .init(0);

pub const ReadonlyEnvPlan = struct {
    entries: []core.EnvEntry,
    shim_dir: []u8,
    real_git: []u8,
    owned_values: [][]u8,

    pub fn deinit(self: *ReadonlyEnvPlan, allocator: std.mem.Allocator) void {
        for (self.owned_values) |v| allocator.free(v);
        allocator.free(self.owned_values);
        allocator.free(self.entries);
        allocator.free(self.shim_dir);
        allocator.free(self.real_git);
        self.* = undefined;
    }
};

pub const ValidationResult = union(enum) {
    allow,
    reject: []const u8,
};

fn isExecutableFile(io: Io, path_z: [:0]const u8) bool {
    const st = Dir.cwd().statFile(io, path_z, .{ .follow_symlinks = true }) catch return false;
    if (st.kind == .directory) return false;
    return std.c.access(path_z.ptr, std.c.X_OK) == 0;
}

fn resolveCanonSelfExe(allocator: std.mem.Allocator, io: Io) ![]u8 {
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    return commands.realPathOwned(allocator, io, self_exe);
}

/// Ensures `$METAFS_HOME/shims/readonly/git` exists as a symlink to the canonical
/// current `metafs` executable. Returns the allocated `shim_dir` path.
pub fn ensureReadonlyGitShim(
    allocator: std.mem.Allocator,
    io: Io,
    metafs_home: []const u8,
) ![]u8 {
    const canon_self_exe = try resolveCanonSelfExe(allocator, io);
    defer allocator.free(canon_self_exe);

    const shim_dir = try Dir.path.join(allocator, &.{ metafs_home, "shims", "readonly" });
    errdefer allocator.free(shim_dir);
    try Dir.cwd().createDirPath(io, shim_dir);

    const git_link = try Dir.path.join(allocator, &.{ shim_dir, "git" });
    defer allocator.free(git_link);

    var link_buf: [Dir.max_path_bytes]u8 = undefined;
    if (Dir.cwd().readLink(io, git_link, &link_buf)) |n| {
        if (std.mem.eql(u8, link_buf[0..n], canon_self_exe)) {
            return shim_dir;
        }
    } else |_| {}

    const pid = std.c.getpid();
    const seq = shim_tmp_counter.fetchAdd(1, .monotonic);
    const tmp_name = try std.fmt.allocPrint(allocator, ".git.tmp.{d}.{d}", .{ pid, seq });
    defer allocator.free(tmp_name);
    const tmp_link = try Dir.path.join(allocator, &.{ shim_dir, tmp_name });
    defer allocator.free(tmp_link);

    try Dir.cwd().symLink(io, canon_self_exe, tmp_link, .{});
    errdefer Dir.cwd().deleteFile(io, tmp_link) catch {};
    try Dir.rename(Dir.cwd(), tmp_link, Dir.cwd(), git_link, io);

    return shim_dir;
}

/// Finds the real `git` executable in `PATH`, skipping empty segments, `shim_dir`
/// (exact or canonical), non-absolute segments, and any binary resolving to `canon_self_exe`.
pub fn resolveRealGitPath(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    shim_dir: []const u8,
    canon_self_exe: []const u8,
) ![]u8 {
    const path_env = environ_map.get("PATH") orelse return error.GitNotFound;
    const canon_shim_dir: ?[]u8 = commands.realPathOwned(allocator, io, shim_dir) catch null;
    defer if (canon_shim_dir) |p| allocator.free(p);

    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        if (!Dir.path.isAbsolute(dir)) continue;
        if (std.mem.eql(u8, dir, shim_dir)) continue;

        if (canon_shim_dir) |cs| {
            const canon_dir_opt = commands.realPathOwned(allocator, io, dir) catch null;
            if (canon_dir_opt) |cd| {
                defer allocator.free(cd);
                if (std.mem.eql(u8, cd, cs)) continue;
            }
        }

        const cand = try Dir.path.join(allocator, &.{ dir, "git" });
        errdefer allocator.free(cand);
        const cand_z = try allocator.dupeZ(u8, cand);
        defer allocator.free(cand_z);
        if (!isExecutableFile(io, cand_z)) {
            allocator.free(cand);
            continue;
        }

        const cand_canon = commands.realPathOwned(allocator, io, cand) catch {
            allocator.free(cand);
            continue;
        };
        defer allocator.free(cand_canon);
        if (std.mem.eql(u8, cand_canon, canon_self_exe)) {
            allocator.free(cand);
            continue;
        }
        return cand;
    }
    return error.GitNotFound;
}

/// Ensures the readonly shim symlink exists, resolves real `git`, and returns the
/// env entries to inject into `metafs env` / `metafs exec`. Never emits `GIT_DIR`,
/// `GIT_WORK_TREE`, or `GIT_INDEX_FILE`.
pub fn prepareReadonlyEnv(
    allocator: std.mem.Allocator,
    io: Io,
    metafs_home: []const u8,
    environ_map: *const std.process.Environ.Map,
    repo: *const store.RepoRecord,
    node: *const store.CloneNodeRecord,
) !ReadonlyEnvPlan {
    const index_path = node.index_path orelse return error.MissingIndex;

    const shim_dir = try ensureReadonlyGitShim(allocator, io, metafs_home);
    errdefer allocator.free(shim_dir);

    const canon_self_exe = try resolveCanonSelfExe(allocator, io);
    defer allocator.free(canon_self_exe);

    const real_git = try resolveRealGitPath(allocator, io, environ_map, shim_dir, canon_self_exe);
    errdefer allocator.free(real_git);

    const existing_path = environ_map.get("PATH") orelse "";
    const cleaned_path = try git.runner.stripPathDir(allocator, existing_path, shim_dir);
    defer allocator.free(cleaned_path);

    const new_path = if (cleaned_path.len > 0)
        try std.fmt.allocPrint(allocator, "{s}:{s}", .{ shim_dir, cleaned_path })
    else
        try allocator.dupe(u8, shim_dir);
    errdefer allocator.free(new_path);

    const owned_values = try allocator.alloc([]u8, 9);
    var filled: usize = 0;
    errdefer {
        for (owned_values[0..filled]) |v| allocator.free(v);
        allocator.free(owned_values);
    }

    owned_values[0] = new_path;
    filled = 1;
    // ownership transferred into owned_values[0]
    owned_values[1] = try allocator.dupe(u8, "readonly");
    filled = 2;
    owned_values[2] = try allocator.dupe(u8, shim_dir);
    filled = 3;
    owned_values[3] = try allocator.dupe(u8, repo.git_dir_path);
    filled = 4;
    owned_values[4] = try allocator.dupe(u8, node.work_path);
    filled = 5;
    owned_values[5] = try allocator.dupe(u8, index_path);
    filled = 6;
    owned_values[6] = try allocator.dupe(u8, real_git);
    filled = 7;
    owned_values[7] = try allocator.dupe(u8, node.node_id);
    filled = 8;
    owned_values[8] = try allocator.dupe(u8, node.name);
    filled = 9;

    const entries = try allocator.alloc(core.EnvEntry, 9);
    entries[0] = .{ .key = "PATH", .value = owned_values[0] };
    entries[1] = .{ .key = "METAFS_GIT_SHIM_MODE", .value = owned_values[1] };
    entries[2] = .{ .key = "METAFS_GIT_SHIM_DIR", .value = owned_values[2] };
    entries[3] = .{ .key = "METAFS_GIT_SHIM_GIT_DIR", .value = owned_values[3] };
    entries[4] = .{ .key = "METAFS_GIT_SHIM_WORK_TREE", .value = owned_values[4] };
    entries[5] = .{ .key = "METAFS_GIT_SHIM_INDEX_FILE", .value = owned_values[5] };
    entries[6] = .{ .key = "METAFS_GIT_SHIM_REAL_GIT", .value = owned_values[6] };
    entries[7] = .{ .key = "METAFS_GIT_SHIM_NODE_ID", .value = owned_values[7] };
    entries[8] = .{ .key = "METAFS_GIT_SHIM_WS_NAME", .value = owned_values[8] };

    return .{
        .entries = entries,
        .shim_dir = shim_dir,
        .real_git = real_git,
        .owned_values = owned_values,
    };
}

fn trimTrailingSlashesExceptRoot(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') : (end -= 1) {}
    return p[0..end];
}

/// Returns true iff canonical `cwd_canon` equals `wt_canon` or sits strictly underneath it
/// on a `/` directory boundary (`/tmp/work-evil` does NOT match `/tmp/work`).
pub fn isPathInsideWorkTree(cwd_canon: []const u8, wt_canon: []const u8) bool {
    if (cwd_canon.len == 0 or wt_canon.len == 0) return false;
    const cwd_trim = trimTrailingSlashesExceptRoot(cwd_canon);
    const wt_trim = trimTrailingSlashesExceptRoot(wt_canon);
    if (std.mem.eql(u8, wt_trim, "/")) {
        return cwd_trim[0] == '/';
    }
    if (std.mem.eql(u8, cwd_trim, wt_trim)) return true;
    return cwd_trim.len > wt_trim.len and
        std.mem.startsWith(u8, cwd_trim, wt_trim) and
        cwd_trim[wt_trim.len] == '/';
}

fn isAllowedZeroArgGlobalFlag(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "--no-pager") or
        std.mem.eql(u8, tok, "-P") or
        std.mem.eql(u8, tok, "--no-optional-locks") or
        std.mem.eql(u8, tok, "--no-replace-objects") or
        std.mem.eql(u8, tok, "--literal-pathspecs") or
        std.mem.eql(u8, tok, "--glob-pathspecs") or
        std.mem.eql(u8, tok, "--noglob-pathspecs") or
        std.mem.eql(u8, tok, "--icase-pathspecs");
}

fn isInfoOnlyGlobalFlag(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "--version") or
        std.mem.eql(u8, tok, "-v") or
        std.mem.eql(u8, tok, "--help") or
        std.mem.eql(u8, tok, "-h");
}

fn isPureReadonlySubcommand(subcmd: []const u8) bool {
    return std.mem.eql(u8, subcmd, "rev-parse") or
        std.mem.eql(u8, subcmd, "ls-files") or
        std.mem.eql(u8, subcmd, "merge-base") or
        std.mem.eql(u8, subcmd, "ls-tree") or
        std.mem.eql(u8, subcmd, "show-ref") or
        std.mem.eql(u8, subcmd, "for-each-ref") or
        std.mem.eql(u8, subcmd, "check-ignore");
}

fn isAllowedBranchZeroArgFlag(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "--show-current") or
        std.mem.eql(u8, tok, "--list") or
        std.mem.eql(u8, tok, "-a") or
        std.mem.eql(u8, tok, "--all") or
        std.mem.eql(u8, tok, "-r") or
        std.mem.eql(u8, tok, "--remotes") or
        std.mem.eql(u8, tok, "-v") or
        std.mem.eql(u8, tok, "-vv") or
        std.mem.eql(u8, tok, "--verbose") or
        std.mem.eql(u8, tok, "--no-color") or
        std.mem.eql(u8, tok, "--color") or
        std.mem.eql(u8, tok, "--no-abbrev") or
        std.mem.eql(u8, tok, "--abbrev") or
        std.mem.eql(u8, tok, "--no-column") or
        std.mem.eql(u8, tok, "--column") or
        std.mem.eql(u8, tok, "-i") or
        std.mem.eql(u8, tok, "--ignore-case") or
        std.mem.eql(u8, tok, "-q") or
        std.mem.eql(u8, tok, "--quiet") or
        std.mem.eql(u8, tok, "--merged") or
        std.mem.eql(u8, tok, "--no-merged");
}

fn isAllowedBranchEqFlag(tok: []const u8) bool {
    return std.mem.startsWith(u8, tok, "--format=") or
        std.mem.startsWith(u8, tok, "--sort=") or
        std.mem.startsWith(u8, tok, "--color=") or
        std.mem.startsWith(u8, tok, "--abbrev=") or
        std.mem.startsWith(u8, tok, "--column=") or
        std.mem.startsWith(u8, tok, "--contains=") or
        std.mem.startsWith(u8, tok, "--no-contains=") or
        std.mem.startsWith(u8, tok, "--points-at=") or
        std.mem.startsWith(u8, tok, "--merged=") or
        std.mem.startsWith(u8, tok, "--no-merged=");
}

fn isAllowedBranchValueFlag(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "--format") or
        std.mem.eql(u8, tok, "--sort") or
        std.mem.eql(u8, tok, "--contains") or
        std.mem.eql(u8, tok, "--no-contains") or
        std.mem.eql(u8, tok, "--points-at");
}

fn validateBranchArgs(rest: []const []const u8) ValidationResult {
    var saw_list = false;
    var saw_positional_or_dd = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const tok = rest[i];
        if (std.mem.eql(u8, tok, "--")) {
            saw_positional_or_dd = true;
            break;
        }
        if (std.mem.startsWith(u8, tok, "-")) {
            if (isAllowedBranchZeroArgFlag(tok)) {
                if (std.mem.eql(u8, tok, "--list")) saw_list = true;
                continue;
            }
            if (isAllowedBranchEqFlag(tok)) continue;
            if (isAllowedBranchValueFlag(tok)) {
                if (i + 1 >= rest.len) {
                    return .{ .reject = "missing value for read-only git branch option" };
                }
                i += 1;
                continue;
            }
            return .{ .reject = "mutating or unsupported git branch flag is blocked in readonly mode" };
        }
        saw_positional_or_dd = true;
    }
    if (saw_positional_or_dd and !saw_list) {
        return .{ .reject = "positional arguments (and `--`) to `git branch` require `--list` in readonly mode" };
    }
    return .allow;
}

fn longOptName(tok: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, tok, "--") or tok.len <= 2) return null;
    return if (std.mem.indexOfScalar(u8, tok, '=')) |eq| tok[0..eq] else tok;
}

/// Returns true iff `tok` is a long option (`--...` or `--...=...`) whose option name
/// is a prefix of `full_opt` with length >= `min_prefix_len`. Defends against Git
/// `parse-options` unambiguous long-option abbreviation bypasses (e.g. `--op=sh`, `--t`).
fn isLongOptPrefix(tok: []const u8, full_opt: []const u8, min_prefix_len: usize) bool {
    const name = longOptName(tok) orelse return false;
    return name.len >= min_prefix_len and
        name.len <= full_opt.len and
        std.mem.startsWith(u8, full_opt, name);
}

fn isOutputFlag(tok: []const u8) bool {
    return isLongOptPrefix(tok, "--output", "--output".len);
}

fn isHelpLongFlag(tok: []const u8) bool {
    return isLongOptPrefix(tok, "--help", "--help".len);
}

fn isExtDiffFlag(tok: []const u8) bool {
    return isLongOptPrefix(tok, "--ext-diff", "--ext".len);
}

fn isTextconvFlag(tok: []const u8, min_prefix_len: usize) bool {
    return isLongOptPrefix(tok, "--textconv", min_prefix_len);
}

fn isNoIndexFlag(tok: []const u8) bool {
    return isLongOptPrefix(tok, "--no-index", "--no-ind".len);
}

fn isGrepValueShortFlag(ch: u8) bool {
    return ch == 'e' or ch == 'f' or ch == 'C' or ch == 'B' or ch == 'A' or ch == 'm';
}

fn validateStatusArgs(rest: []const []const u8) ValidationResult {
    for (rest) |tok| {
        if (isLongOptPrefix(tok, "--verbose", "--v".len)) {
            return .{ .reject = "`git status -v/--verbose` is blocked in readonly git shim mode (use `git status` and `git diff`)" };
        }
        if (tok.len >= 2 and tok[0] == '-' and tok[1] != '-') {
            var j: usize = 1;
            while (j < tok.len) : (j += 1) {
                const ch = tok[j];
                if (ch == 'v') {
                    return .{ .reject = "`git status -v/--verbose` is blocked in readonly git shim mode (use `git status` and `git diff`)" };
                }
                // `-u[<mode>]` consumes the remainder of the token as its optional mode value.
                if (ch == 'u') break;
            }
        }
    }
    return .allow;
}

fn validateGrepArgs(rest: []const []const u8) ValidationResult {
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const tok = rest[i];
        if (isLongOptPrefix(tok, "--open-files-in-pager", "--op".len)) {
            return .{ .reject = "`git grep -O/--open-files-in-pager` is blocked in readonly git shim mode (pass patterns via `git grep -e <pattern>`)" };
        }
        if (isNoIndexFlag(tok)) {
            return .{ .reject = "`git grep --no-index` is blocked in readonly git shim mode (pass patterns via `git grep -e <pattern>`)" };
        }
        if (isTextconvFlag(tok, "--textc".len)) {
            return .{ .reject = "`git grep --textconv` is blocked in readonly git shim mode (pass patterns via `git grep -e <pattern>`)" };
        }
        if (tok.len >= 2 and tok[0] == '-' and tok[1] != '-') {
            var j: usize = 1;
            while (j < tok.len) : (j += 1) {
                const ch = tok[j];
                if (ch == 'O') {
                    return .{ .reject = "`git grep -O/--open-files-in-pager` is blocked in readonly git shim mode (pass patterns via `git grep -e <pattern>`)" };
                }
                if (isGrepValueShortFlag(ch)) {
                    if (j + 1 == tok.len and i + 1 < rest.len) {
                        i += 1;
                    }
                    break;
                }
            }
        }
    }
    return .allow;
}

/// Pure fail-closed allowlist validator for git arguments under `--git-shim=readonly`.
pub fn validateArgs(user_args: []const []const u8) ValidationResult {
    var idx: usize = 0;
    var saw_info_flag = false;
    while (idx < user_args.len) : (idx += 1) {
        const tok = user_args[idx];
        if (isAllowedZeroArgGlobalFlag(tok)) continue;
        if (isInfoOnlyGlobalFlag(tok)) {
            saw_info_flag = true;
            continue;
        }
        if (std.mem.startsWith(u8, tok, "-")) {
            return .{ .reject = "global git option is blocked in readonly mode (use workspace cwd without -C/-c/--git-dir/--work-tree)" };
        }
        break;
    }

    if (idx >= user_args.len) {
        return .allow;
    }
    if (saw_info_flag) {
        return .{ .reject = "info flags (--version/-v/--help/-h) are only allowed without a subcommand" };
    }

    const subcmd = user_args[idx];
    const rest = user_args[idx + 1 ..];

    // Defense-in-depth across ALL subcommands: block `--help` (which spawns `man`/`MANPAGER`/`web.browser`;
    // `-h` remains allowed for inline usage) and `--output` (which writes files via revision/diff parsers,
    // including `rev-list` and `shortlog`). Do not break on `--` because value-taking options can swallow it.
    for (rest) |tok| {
        if (isHelpLongFlag(tok)) {
            return .{ .reject = "`--help` on git subcommands is blocked in readonly mode (use `-h` for inline usage)" };
        }
        if (isOutputFlag(tok)) {
            return .{ .reject = "`--output` is blocked in readonly git shim mode" };
        }
    }

    if (isPureReadonlySubcommand(subcmd)) {
        return .allow;
    }

    if (std.mem.eql(u8, subcmd, "describe")) {
        for (rest) |tok| {
            if (isLongOptPrefix(tok, "--dirty", "--di".len)) {
                return .{ .reject = "`git describe --dirty` is blocked in readonly git shim mode" };
            }
            if (isLongOptPrefix(tok, "--broken", "--b".len)) {
                return .{ .reject = "`git describe --broken` is blocked in readonly git shim mode" };
            }
        }
        return .allow;
    }

    if (std.mem.eql(u8, subcmd, "rev-list") or std.mem.eql(u8, subcmd, "shortlog")) {
        for (rest) |tok| {
            if (isExtDiffFlag(tok)) {
                return .{ .reject = "`--ext-diff` is blocked in readonly git shim mode" };
            }
            if (isTextconvFlag(tok, "--textc".len)) {
                return .{ .reject = "`--textconv` is blocked in readonly git shim mode" };
            }
        }
        return .allow;
    }

    if (std.mem.eql(u8, subcmd, "status")) {
        return validateStatusArgs(rest);
    }

    if (std.mem.eql(u8, subcmd, "diff") or
        std.mem.eql(u8, subcmd, "log") or
        std.mem.eql(u8, subcmd, "show") or
        std.mem.eql(u8, subcmd, "diff-tree"))
    {
        const is_diff = std.mem.eql(u8, subcmd, "diff");
        for (rest) |tok| {
            if (isExtDiffFlag(tok)) {
                return .{ .reject = "`--ext-diff` is blocked in readonly git shim mode" };
            }
            if (isTextconvFlag(tok, "--textc".len)) {
                return .{ .reject = "`--textconv` is blocked in readonly git shim mode" };
            }
            if (is_diff and isNoIndexFlag(tok)) {
                return .{ .reject = "`git diff --no-index` is blocked in readonly git shim mode" };
            }
        }
        return .allow;
    }

    if (std.mem.eql(u8, subcmd, "blame")) {
        for (rest) |tok| {
            if (isTextconvFlag(tok, "--textc".len)) {
                return .{ .reject = "`git blame --textconv` is blocked in readonly git shim mode" };
            }
        }
        return .allow;
    }

    if (std.mem.eql(u8, subcmd, "grep")) {
        return validateGrepArgs(rest);
    }

    if (std.mem.eql(u8, subcmd, "cat-file")) {
        for (rest) |tok| {
            if (isTextconvFlag(tok, "--t".len)) {
                return .{ .reject = "`git cat-file --textconv` is blocked in readonly git shim mode" };
            }
            if (isLongOptPrefix(tok, "--filters", "--filters".len)) {
                return .{ .reject = "`git cat-file --filters` is blocked in readonly git shim mode" };
            }
        }
        return .allow;
    }

    if (std.mem.eql(u8, subcmd, "branch")) {
        return validateBranchArgs(rest);
    }

    return .{ .reject = "git subcommand is not allowed in readonly git shim mode" };
}

fn writeBlocked(stderr: *Io.Writer, reason: []const u8) u8 {
    stderr.print(
        "metafs git-shim (readonly): blocked: {s}\nUse MetaFS commands instead: metafs checkpoint | metafs rollback | metafs fork | metafs commit\n",
        .{reason},
    ) catch {};
    return 126;
}

const pinned_readonly_args: []const []const u8 = &.{
    "--no-pager",
    "-c", "core.pager=cat",
    "-c", "core.checkStat=minimal",
    "-c", "core.fileMode=true",
    "-c", "core.quotepath=false",
    "-c", "core.fsmonitor=false",
    "-c", "core.splitIndex=false",
    "-c", "core.hooksPath=/dev/null",
    "-c", "gc.auto=0",
    "-c", "maintenance.auto=false",
    "-c", "core.writeCommitGraph=false",
    "-c", "diff.autoRefreshIndex=false",
};

fn isScrubbedExternalExecEnv(key: []const u8) bool {
    return std.mem.eql(u8, key, "PAGER") or
        std.mem.eql(u8, key, "MANPAGER") or
        std.mem.eql(u8, key, "BROWSER") or
        std.mem.eql(u8, key, "LESSOPEN") or
        std.mem.eql(u8, key, "LESSCLOSE");
}

fn isDiffFamilySubcommand(subcmd: []const u8) bool {
    return std.mem.eql(u8, subcmd, "diff") or
        std.mem.eql(u8, subcmd, "log") or
        std.mem.eql(u8, subcmd, "show") or
        std.mem.eql(u8, subcmd, "diff-tree");
}

const InjectedFlags = struct {
    subcmd_idx: usize,
    flags: []const [:0]const u8,
};

const diff_family_injected_flags: []const [:0]const u8 = &.{ "--no-ext-diff", "--no-textconv" };
const blame_injected_flags: []const [:0]const u8 = &.{"--no-textconv"};

/// Returns the subcommand index and neutralizing flags to inject immediately after it.
/// Note: `-c diff.external=` cannot be used because Git treats empty string as an executable
/// path and errors out with `error: cannot run : No such file or directory`.
fn injectedFlagsForSubcommand(user_args: []const []const u8) ?InjectedFlags {
    var idx: usize = 0;
    while (idx < user_args.len) : (idx += 1) {
        const tok = user_args[idx];
        if (isAllowedZeroArgGlobalFlag(tok)) continue;
        if (isInfoOnlyGlobalFlag(tok)) return null;
        if (std.mem.startsWith(u8, tok, "-")) return null;
        if (isDiffFamilySubcommand(tok)) {
            return .{ .subcmd_idx = idx, .flags = diff_family_injected_flags };
        }
        if (std.mem.eql(u8, tok, "blame")) {
            return .{ .subcmd_idx = idx, .flags = blame_injected_flags };
        }
        return null;
    }
    return null;
}

/// Multi-call entrypoint executed when invoked via `.../shims/readonly/git` or
/// `metafs __git-shim ...`. Replaces the current process with real `git` on allow,
/// or prints guidance to `stderr` and returns exit code `126` on deny.
pub fn runExec(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cwd: []const u8,
    user_args: []const [:0]const u8,
    stderr: *Io.Writer,
) u8 {
    const mode = environ_map.get("METAFS_GIT_SHIM_MODE") orelse return writeBlocked(stderr, "missing METAFS_GIT_SHIM_MODE");
    if (!std.mem.eql(u8, mode, "readonly")) {
        return writeBlocked(stderr, "unsupported METAFS_GIT_SHIM_MODE");
    }
    const git_dir = environ_map.get("METAFS_GIT_SHIM_GIT_DIR") orelse "";
    const work_tree = environ_map.get("METAFS_GIT_SHIM_WORK_TREE") orelse "";
    const index_file = environ_map.get("METAFS_GIT_SHIM_INDEX_FILE") orelse "";
    const real_git = environ_map.get("METAFS_GIT_SHIM_REAL_GIT") orelse "";
    const shim_dir = environ_map.get("METAFS_GIT_SHIM_DIR") orelse "";

    if (git_dir.len == 0 or work_tree.len == 0 or index_file.len == 0 or real_git.len == 0) {
        return writeBlocked(stderr, "incomplete METAFS_GIT_SHIM_* environment");
    }

    const cwd_canon = commands.realPathOwned(allocator, io, cwd) catch {
        return writeBlocked(stderr, "failed to canonicalize current working directory");
    };
    defer allocator.free(cwd_canon);

    const wt_canon = commands.realPathOwned(allocator, io, work_tree) catch {
        return writeBlocked(stderr, "failed to canonicalize workspace work tree");
    };
    defer allocator.free(wt_canon);

    if (!isPathInsideWorkTree(cwd_canon, wt_canon)) {
        return writeBlocked(stderr, "current working directory is outside the active MetaFS workspace work tree");
    }

    const canon_self_exe = resolveCanonSelfExe(allocator, io) catch {
        return writeBlocked(stderr, "failed to resolve current metafs executable path");
    };
    defer allocator.free(canon_self_exe);

    const canon_real_git = commands.realPathOwned(allocator, io, real_git) catch {
        return writeBlocked(stderr, "failed to resolve METAFS_GIT_SHIM_REAL_GIT");
    };
    defer allocator.free(canon_real_git);

    if (std.mem.eql(u8, canon_real_git, canon_self_exe)) {
        return writeBlocked(stderr, "METAFS_GIT_SHIM_REAL_GIT resolves to metafs itself");
    }

    const slice_args = allocator.alloc([]const u8, user_args.len) catch {
        stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
        return 127;
    };
    defer allocator.free(slice_args);
    for (user_args, 0..) |a, i| slice_args[i] = a;

    switch (validateArgs(slice_args)) {
        .allow => {},
        .reject => |reason| return writeBlocked(stderr, reason),
    }

    // Build scrubbed environment: drop EVERY GIT_* and METAFS_GIT_SHIM_* key, strip shim_dir from PATH.
    var envp_z: std.ArrayList([:0]u8) = .empty;
    defer {
        for (envp_z.items) |item| allocator.free(item);
        envp_z.deinit(allocator);
    }

    var it = environ_map.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        if (std.mem.startsWith(u8, key, "GIT_") or
            std.mem.startsWith(u8, key, "METAFS_GIT_SHIM_") or
            isScrubbedExternalExecEnv(key))
        {
            continue;
        }
        if (std.mem.eql(u8, key, "PATH") and shim_dir.len > 0) {
            const stripped = git.runner.stripPathDir(allocator, kv.value_ptr.*, shim_dir) catch {
                stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
                return 127;
            };
            defer allocator.free(stripped);
            const pair = std.fmt.allocPrintSentinel(allocator, "PATH={s}", .{stripped}, 0) catch {
                stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
                return 127;
            };
            envp_z.append(allocator, pair) catch {
                allocator.free(pair);
                stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
                return 127;
            };
            continue;
        }
        const pair = std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ key, kv.value_ptr.* }, 0) catch {
            stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
            return 127;
        };
        envp_z.append(allocator, pair) catch {
            allocator.free(pair);
            stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
            return 127;
        };
    }

    const injected = [_]core.EnvEntry{
        .{ .key = "GIT_DIR", .value = git_dir },
        .{ .key = "GIT_WORK_TREE", .value = work_tree },
        .{ .key = "GIT_INDEX_FILE", .value = index_file },
        .{ .key = "GIT_OPTIONAL_LOCKS", .value = "0" },
    };
    for (injected) |e| {
        const pair = std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ e.key, e.value }, 0) catch {
            stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
            return 127;
        };
        envp_z.append(allocator, pair) catch {
            allocator.free(pair);
            stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
            return 127;
        };
    }

    const envp_ptrs = allocator.allocSentinel(?[*:0]const u8, envp_z.items.len, null) catch {
        stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
        return 127;
    };
    defer allocator.free(envp_ptrs);
    for (envp_z.items, 0..) |entry, i| envp_ptrs[i] = entry.ptr;

    const real_git_z = allocator.dupeZ(u8, real_git) catch {
        stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
        return 127;
    };
    defer allocator.free(real_git_z);

    var pinned_z: [pinned_readonly_args.len][:0]u8 = undefined;
    var pinned_built: usize = 0;
    defer {
        for (pinned_z[0..pinned_built]) |s| allocator.free(s);
    }
    for (pinned_readonly_args, 0..) |arg, i| {
        pinned_z[i] = allocator.dupeZ(u8, arg) catch {
            stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
            return 127;
        };
        pinned_built += 1;
    }

    const injected_plan = injectedFlagsForSubcommand(slice_args);
    const extra_flag_count: usize = if (injected_plan) |p| p.flags.len else 0;
    const total_argv = 1 + pinned_readonly_args.len + user_args.len + extra_flag_count;
    const argv_ptrs = allocator.allocSentinel(?[*:0]const u8, total_argv, null) catch {
        stderr.writeAll("metafs git-shim (readonly): out of memory\n") catch {};
        return 127;
    };
    defer allocator.free(argv_ptrs);

    var out_i: usize = 0;
    argv_ptrs[out_i] = real_git_z.ptr;
    out_i += 1;
    for (pinned_z) |s| {
        argv_ptrs[out_i] = s.ptr;
        out_i += 1;
    }
    if (injected_plan) |plan| {
        for (user_args[0 .. plan.subcmd_idx + 1]) |s| {
            argv_ptrs[out_i] = s.ptr;
            out_i += 1;
        }
        for (plan.flags) |flag| {
            argv_ptrs[out_i] = flag.ptr;
            out_i += 1;
        }
        for (user_args[plan.subcmd_idx + 1 ..]) |s| {
            argv_ptrs[out_i] = s.ptr;
            out_i += 1;
        }
    } else {
        for (user_args) |s| {
            argv_ptrs[out_i] = s.ptr;
            out_i += 1;
        }
    }

    const rc = std.c.execve(real_git_z.ptr, argv_ptrs.ptr, envp_ptrs.ptr);
    const err_name = @tagName(std.c.errno(rc));
    stderr.print("metafs git-shim (readonly): failed to exec '{s}': {s}\n", .{ real_git, err_name }) catch {};
    return 127;
}

test "isPathInsideWorkTree enforces directory boundary" {
    try std.testing.expect(isPathInsideWorkTree("/tmp/work", "/tmp/work"));
    try std.testing.expect(isPathInsideWorkTree("/tmp/work/", "/tmp/work"));
    try std.testing.expect(isPathInsideWorkTree("/tmp/work", "/tmp/work/"));
    try std.testing.expect(isPathInsideWorkTree("/tmp/work/sub/dir", "/tmp/work"));
    try std.testing.expect(!isPathInsideWorkTree("/tmp/work-evil", "/tmp/work"));
    try std.testing.expect(!isPathInsideWorkTree("/tmp/work2/sub", "/tmp/work"));
    try std.testing.expect(!isPathInsideWorkTree("/tmp", "/tmp/work"));
    try std.testing.expect(!isPathInsideWorkTree("", "/tmp/work"));
    try std.testing.expect(!isPathInsideWorkTree("/tmp/work", ""));
    try std.testing.expect(isPathInsideWorkTree("/anything", "/"));
}

test "validateArgs enforces strict fail-closed allowlist" {
    const expectAllow = struct {
        fn call(args: []const []const u8) !void {
            switch (validateArgs(args)) {
                .allow => {},
                .reject => |r| {
                    std.debug.print("unexpected reject for {any}: {s}\n", .{ args, r });
                    return error.TestUnexpectedResult;
                },
            }
        }
    }.call;

    const expectReject = struct {
        fn call(args: []const []const u8) !void {
            switch (validateArgs(args)) {
                .allow => {
                    std.debug.print("unexpected allow for {any}\n", .{args});
                    return error.TestUnexpectedResult;
                },
                .reject => {},
            }
        }
    }.call;

    // Zero args and info flags without subcommand.
    try expectAllow(&.{});
    try expectAllow(&.{"--version"});
    try expectAllow(&.{"-v"});
    try expectAllow(&.{"--help"});
    try expectAllow(&.{"-h"});
    try expectAllow(&.{ "--no-pager", "--version" });
    try expectReject(&.{ "--help", "commit" });
    try expectReject(&.{ "--version", "status" });

    // Allowed zero-arg global flags + read-only subcommands.
    try expectAllow(&.{ "--no-pager", "log", "-n", "5", "--oneline" });
    try expectAllow(&.{ "-P", "status", "--short" });
    try expectAllow(&.{ "--no-optional-locks", "diff", "HEAD" });
    try expectAllow(&.{ "--no-replace-objects", "show", "--stat", "HEAD" });
    try expectAllow(&.{ "--literal-pathspecs", "ls-files" });
    try expectAllow(&.{ "--glob-pathspecs", "status" });
    try expectAllow(&.{ "--noglob-pathspecs", "status" });
    try expectAllow(&.{ "--icase-pathspecs", "grep", "foo" });
    try expectAllow(&.{ "rev-parse", "--show-toplevel" });
    try expectAllow(&.{ "rev-list", "--count", "HEAD" });
    try expectAllow(&.{ "merge-base", "HEAD", "HEAD" });
    try expectAllow(&.{ "describe", "--always" });
    try expectAllow(&.{ "shortlog", "-sn" });
    try expectAllow(&.{ "ls-tree", "HEAD" });
    try expectAllow(&.{ "cat-file", "-p", "HEAD" });
    try expectAllow(&.{ "cat-file", "-t", "HEAD" });
    try expectAllow(&.{ "cat-file", "--follow-symlinks", "-p", "HEAD:a" });
    try expectAllow(&.{ "cat-file", "--filter=blob:none", "--batch-check" });
    try expectAllow(&.{ "describe", "--tags", "--always" });
    try expectAllow(&.{ "grep", "--text", "foo" });
    try expectAllow(&.{ "grep", "--or", "-e", "a", "-e", "b" });
    try expectAllow(&.{ "diff", "--exit-code", "HEAD" });
    try expectAllow(&.{ "diff", "--text", "HEAD" });
    try expectAllow(&.{ "status", "-s", "-b", "-uall" });
    try expectAllow(&.{ "status", "-h" });
    try expectAllow(&.{ "diff", "-h" });
    try expectAllow(&.{ "grep", "-eFOO", "a" });
    try expectAllow(&.{ "grep", "-neFOO", "a" });
    try expectAllow(&.{ "grep", "-e", "-O", "a" });
    try expectAllow(&.{ "grep", "-e", "-O", "foo" });
    try expectAllow(&.{ "grep", "--regexp=-O", "foo" });
    try expectAllow(&.{ "grep", "-f", "/tmp/pats", "a" });
    try expectAllow(&.{ "grep", "-f/tmp/patsO", "a" });
    try expectAllow(&.{ "grep", "-C2", "a" });
    try expectAllow(&.{ "grep", "-m", "5", "a" });
    try expectAllow(&.{"show-ref"});
    try expectAllow(&.{"for-each-ref"});
    try expectAllow(&.{ "check-ignore", "foo" });
    try expectAllow(&.{ "diff-tree", "HEAD" });
    try expectAllow(&.{ "blame", "src.txt" });

    // Blocked global bypass flags.
    try expectReject(&.{ "-C", "/tmp/host", "status" });
    try expectReject(&.{ "-C/tmp/host", "status" });
    try expectReject(&.{ "--git-dir=/tmp/host/.git", "status" });
    try expectReject(&.{ "--git-dir", "/tmp/host/.git", "status" });
    try expectReject(&.{ "--work-tree=/tmp/host", "status" });
    try expectReject(&.{ "--work-tree", "/tmp/host", "status" });
    try expectReject(&.{ "-c", "core.hooksPath=/tmp", "status" });
    try expectReject(&.{ "-ccore.hooksPath=/tmp", "status" });
    try expectReject(&.{ "--config-env=foo=BAR", "status" });
    try expectReject(&.{ "--config-env", "foo=BAR", "status" });
    try expectReject(&.{ "--bare", "status" });
    try expectReject(&.{ "--namespace=ns", "status" });
    try expectReject(&.{ "--exec-path=/tmp", "status" });
    try expectReject(&.{ "--super-prefix=x", "status" });
    try expectReject(&.{ "--optional-locks", "status" });
    try expectReject(&.{ "--unknown-flag", "status" });
    try expectReject(&.{ "--", "status" });
    try expectReject(&.{ "--no-pager", "reset", "--hard" });

    // Dangerous subcommand flags.
    try expectReject(&.{ "diff", "--output=/tmp/x" });
    try expectReject(&.{ "diff", "--output", "/tmp/x" });
    try expectReject(&.{ "diff", "--ext-diff" });
    try expectReject(&.{ "diff", "--no-index", "a", "b" });
    try expectReject(&.{ "log", "--output=/tmp/x" });
    try expectReject(&.{ "log", "--ext-diff" });
    try expectReject(&.{ "show", "--output", "/tmp/x" });
    try expectReject(&.{ "show", "--ext-diff" });
    try expectReject(&.{ "diff-tree", "--output=/tmp/x" });
    try expectReject(&.{ "diff-tree", "--ext-diff" });
    try expectReject(&.{ "blame", "--output=/tmp/x", "a" });
    try expectReject(&.{ "blame", "--output", "/tmp/x", "a" });
    try expectReject(&.{ "grep", "-O", "sh", "a" });
    try expectReject(&.{ "grep", "-Osh", "a" });
    try expectReject(&.{ "grep", "-nOsh", "a" });
    try expectReject(&.{ "grep", "-iOsh -c x", "a" });
    try expectReject(&.{ "grep", "-lO", "a" });
    try expectReject(&.{ "grep", "-e", "foo", "-nOsh", "a" });
    try expectReject(&.{ "grep", "--open-files-in-pager", "sh", "a" });
    try expectReject(&.{ "grep", "--open-files-in-pager=sh", "a" });
    try expectReject(&.{ "grep", "--no-index", "a" });
    try expectReject(&.{ "grep", "--textconv", "a" });
    try expectReject(&.{ "diff", "--textconv" });
    try expectReject(&.{ "log", "--textconv" });
    try expectReject(&.{ "show", "--textconv", "HEAD" });
    try expectReject(&.{ "diff-tree", "--textconv", "HEAD" });
    try expectReject(&.{ "blame", "--textconv", "a" });
    try expectReject(&.{ "cat-file", "--textconv", "HEAD:a" });
    try expectReject(&.{ "cat-file", "--text", "HEAD:a" });
    try expectReject(&.{ "cat-file", "--textc", "HEAD:a" });
    try expectReject(&.{ "cat-file", "--t", "HEAD:a" });
    try expectReject(&.{ "cat-file", "--filters", "HEAD:a" });
    try expectReject(&.{ "cat-file", "--batch", "--filters" });
    try expectReject(&.{ "grep", "--op=sh", "a" });
    try expectReject(&.{ "grep", "--open-files=sh", "a" });
    try expectReject(&.{ "grep", "--open-files-in-p", "sh", "a" });
    try expectReject(&.{ "grep", "--no-ind", "a" });
    try expectReject(&.{ "grep", "--textc", "a" });
    try expectReject(&.{ "diff", "--ext" });
    try expectReject(&.{ "diff", "--textc" });
    try expectReject(&.{ "diff", "--no-ind", "a", "b" });
    try expectReject(&.{ "rev-list", "--output=/tmp/x", "HEAD" });
    try expectReject(&.{ "rev-list", "--output", "/tmp/x", "HEAD" });
    try expectReject(&.{ "shortlog", "--output=/tmp/x", "HEAD" });
    try expectReject(&.{ "shortlog", "--output", "/tmp/x", "HEAD" });
    try expectReject(&.{ "status", "-v" });
    try expectReject(&.{ "status", "-vv" });
    try expectReject(&.{ "status", "-sv" });
    try expectReject(&.{ "status", "--verbose" });
    try expectReject(&.{ "status", "--verb" });
    try expectReject(&.{ "status", "--help" });
    try expectReject(&.{ "diff", "--help" });
    try expectReject(&.{ "log", "--help" });

    // Item E: full-token dangerous-option scan (no `--` break) + describe/rev-list/shortlog.
    try expectReject(&.{ "diff", "--", "--output=/tmp/pwn" });
    try expectReject(&.{ "diff", "-S", "--", "--output=/tmp/pwn" });
    try expectReject(&.{ "log", "--", "--ext-diff" });
    try expectReject(&.{ "show", "--", "--textconv" });
    try expectReject(&.{ "blame", "--", "--textconv" });
    try expectReject(&.{ "cat-file", "--", "--filters" });
    try expectReject(&.{ "cat-file", "--", "--t" });
    try expectReject(&.{ "status", "--", "-v" });
    try expectReject(&.{ "status", "--", "--verbose" });
    try expectReject(&.{ "grep", "foo", "--", "-O" });
    try expectReject(&.{ "grep", "-e", "--", "-Osh" });
    try expectReject(&.{ "grep", "-e", "--", "--open-files-in-pager=sh" });
    try expectReject(&.{ "rev-list", "--", "--output=/tmp/pwn" });
    try expectReject(&.{ "rev-list", "-p", "--ext-diff" });
    try expectReject(&.{ "shortlog", "--", "--output=/tmp/pwn" });
    try expectReject(&.{ "describe", "--dirty" });
    try expectReject(&.{ "describe", "--dir" });
    try expectReject(&.{ "describe", "--di" });
    try expectReject(&.{ "describe", "--broken" });
    try expectReject(&.{ "describe", "--b" });
    try expectReject(&.{ "describe", "--", "--dirty" });

    // Branch strict read-only allowlist vs mutating / positional creates.
    try expectAllow(&.{"branch"});
    try expectAllow(&.{ "branch", "--show-current" });
    try expectAllow(&.{ "branch", "--list" });
    try expectAllow(&.{ "branch", "--list", "main*" });
    try expectAllow(&.{ "branch", "--list", "--", "main*" });
    try expectAllow(&.{ "branch", "-a", "-vv", "--no-color", "--no-abbrev", "--no-column", "-i", "-q" });
    try expectAllow(&.{ "branch", "--all", "--remotes", "--verbose", "--color=always", "--abbrev=8", "--column=auto", "--ignore-case", "--quiet" });
    try expectAllow(&.{ "branch", "--merged", "--no-merged" });
    try expectAllow(&.{ "branch", "--merged=HEAD", "--no-merged=HEAD" });
    try expectAllow(&.{ "branch", "--format=%(refname:short)", "--sort=-committerdate" });
    try expectAllow(&.{ "branch", "--format", "%(refname:short)", "--sort", "refname" });
    try expectAllow(&.{ "branch", "--contains", "HEAD", "--no-contains", "HEAD", "--points-at", "HEAD" });
    try expectAllow(&.{ "branch", "--contains=HEAD", "--no-contains=HEAD", "--points-at=HEAD" });
    try expectReject(&.{ "branch", "new-name" });
    try expectReject(&.{ "branch", "--" });
    try expectReject(&.{ "branch", "--merged=HEAD", "new-name" });
    try expectReject(&.{ "branch", "-d", "main" });
    try expectReject(&.{ "branch", "-D", "main" });
    try expectReject(&.{ "branch", "--delete", "main" });
    try expectReject(&.{ "branch", "-f", "main" });
    try expectReject(&.{ "branch", "--force" });
    try expectReject(&.{ "branch", "-m", "a", "b" });
    try expectReject(&.{ "branch", "-M", "a", "b" });
    try expectReject(&.{ "branch", "-c", "a", "b" });
    try expectReject(&.{ "branch", "-C", "a", "b" });
    try expectReject(&.{ "branch", "-u", "origin/main" });
    try expectReject(&.{ "branch", "--set-upstream-to=origin/main" });
    try expectReject(&.{ "branch", "--unset-upstream" });
    try expectReject(&.{ "branch", "--edit-description" });
    try expectReject(&.{ "branch", "--create-reflog" });
    try expectReject(&.{ "branch", "-t" });
    try expectReject(&.{ "branch", "--track" });
    try expectReject(&.{ "branch", "--no-track" });
    try expectReject(&.{ "branch", "-l" });
    try expectReject(&.{ "branch", "--contains" });

    // All mutating / unsafe / unknown subcommands rejected.
    const blocked = [_][]const u8{
        "commit",       "checkout",     "switch",     "reset",      "clean",
        "push",         "pull",         "fetch",      "merge",      "rebase",
        "cherry-pick",  "revert",       "stash",      "add",        "rm",
        "mv",           "restore",      "tag",        "gc",         "prune",
        "repack",       "pack-refs",    "worktree",   "config",     "remote",
        "submodule",    "init",         "clone",      "update-ref", "update-index",
        "write-tree",   "commit-tree",  "hash-object", "mktree",    "symbolic-ref",
        "notes",        "replace",      "bisect",     "am",         "apply",
        "format-patch", "maintenance",  "fsck",       "reflog",     "my-alias",
    };
    for (blocked) |cmd| {
        try expectReject(&.{cmd});
    }
}

test "resolveRealGitPath skips shim dir and self-referencing symlinks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const shim_dir = try Dir.path.join(gpa, &.{ root, "shim" });
    defer gpa.free(shim_dir);
    const loop_dir = try Dir.path.join(gpa, &.{ root, "loop" });
    defer gpa.free(loop_dir);
    const real_dir = try Dir.path.join(gpa, &.{ root, "real" });
    defer gpa.free(real_dir);
    try Dir.cwd().createDirPath(io, shim_dir);
    try Dir.cwd().createDirPath(io, loop_dir);
    try Dir.cwd().createDirPath(io, real_dir);

    const canon_self = try resolveCanonSelfExe(gpa, io);
    defer gpa.free(canon_self);

    const shim_git = try Dir.path.join(gpa, &.{ shim_dir, "git" });
    defer gpa.free(shim_git);
    try Dir.cwd().symLink(io, canon_self, shim_git, .{});

    const loop_git = try Dir.path.join(gpa, &.{ loop_dir, "git" });
    defer gpa.free(loop_git);
    try Dir.cwd().symLink(io, canon_self, loop_git, .{});

    const fake_real = try Dir.path.join(gpa, &.{ real_dir, "git" });
    defer gpa.free(fake_real);
    try Dir.cwd().writeFile(io, .{ .sub_path = fake_real, .data = "#!/bin/sh\nexit 0\n" });
    const fake_real_z = try gpa.dupeZ(u8, fake_real);
    defer gpa.free(fake_real_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(fake_real_z.ptr, 0o755));

    const path_val = try std.fmt.allocPrint(gpa, "relative/dir:{s}:{s}:{s}", .{ shim_dir, loop_dir, real_dir });
    defer gpa.free(path_val);
    var emap = std.process.Environ.Map.init(gpa);
    defer emap.deinit();
    try emap.put("PATH", path_val);

    const found = try resolveRealGitPath(gpa, io, &emap, shim_dir, canon_self);
    defer gpa.free(found);
    try std.testing.expectEqualStrings(fake_real, found);

    // Without real_dir, must return error.GitNotFound instead of looping back to self.
    const loop_only = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ shim_dir, loop_dir });
    defer gpa.free(loop_only);
    try emap.put("PATH", loop_only);
    try std.testing.expectError(error.GitNotFound, resolveRealGitPath(gpa, io, &emap, shim_dir, canon_self));
}

test "ensureReadonlyGitShim atomically replaces stale symlink with zero leftover tmp" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const metafs_home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(metafs_home);

    const shim_dir = try Dir.path.join(gpa, &.{ metafs_home, "shims", "readonly" });
    defer gpa.free(shim_dir);
    try Dir.cwd().createDirPath(io, shim_dir);

    const git_link = try Dir.path.join(gpa, &.{ shim_dir, "git" });
    defer gpa.free(git_link);
    try Dir.cwd().symLink(io, "/nonexistent/stale/metafs", git_link, .{});

    const returned_dir = try ensureReadonlyGitShim(gpa, io, metafs_home);
    defer gpa.free(returned_dir);
    try std.testing.expectEqualStrings(shim_dir, returned_dir);

    const canon_self = try resolveCanonSelfExe(gpa, io);
    defer gpa.free(canon_self);
    var link_buf: [Dir.max_path_bytes]u8 = undefined;
    const n = try Dir.cwd().readLink(io, git_link, &link_buf);
    try std.testing.expectEqualStrings(canon_self, link_buf[0..n]);

    // Verify no leftover `.git.tmp.*` entries in shim_dir.
    var d = try Dir.cwd().openDir(io, shim_dir, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".git.tmp."));
    }
}
