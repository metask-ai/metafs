//! Self-updater (`metafs update [--version <ver>] [--check] [--binary-only] [--dry-run] [--json]`).
//! Pure-Zig SHA-256-verified archive installer with zero remote shell execution and zero Git/repo requirement.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const cow = @import("cow");
const store = @import("store");
const json_mod = @import("json.zig");
const commands = @import("commands.zig");
const args_mod = @import("args.zig");

const Io = std.Io;
const Dir = Io.Dir;

const default_base_url: []const u8 = "https://metafs.metask.ai";
const max_sums_bytes: usize = 1024 * 1024;
const max_version_bytes: usize = 256;

var stage_counter: std.atomic.Value(u64) = .init(0);

const UpdateData = struct {
    current_version: []const u8,
    target_version: []const u8,
    target_triple: []const u8,
    base_url: []const u8,
    install_path: []const u8,
    update_available: bool,
    updated: bool,
    already_latest: bool,
    binary_only: bool,
    sha256: ?[]const u8,
    verified_version: ?[]const u8,
    synced_components: []const []const u8,
};

pub fn detectReleaseTarget() ?[]const u8 {
    return switch (builtin.os.tag) {
        .macos => switch (builtin.cpu.arch) {
            .aarch64 => "aarch64-macos",
            else => null,
        },
        .linux => switch (builtin.cpu.arch) {
            .x86_64 => "x86_64-linux-musl",
            .aarch64 => "aarch64-linux-musl",
            else => null,
        },
        else => null,
    };
}

pub const normalizeVersion = args_mod.normalizeReleaseVersion;

const ParsedSemver = struct {
    major: u64,
    minor: u64,
    patch: u64,
    prerelease: []const u8,
};

fn parseSemver(raw: []const u8) ?ParsedSemver {
    const ver = normalizeVersion(raw) orelse return null;
    const no_build = if (std.mem.indexOfScalar(u8, ver, '+')) |idx| ver[0..idx] else ver;
    const core_part, const pre_part = if (std.mem.indexOfScalar(u8, no_build, '-')) |idx|
        .{ no_build[0..idx], no_build[idx + 1 ..] }
    else
        .{ no_build, "" };

    var it = std.mem.splitScalar(u8, core_part, '.');
    const maj_s = it.next() orelse return null;
    const min_s = it.next() orelse return null;
    const pat_s = it.next() orelse return null;
    if (it.next() != null) return null;
    if (maj_s.len == 0 or min_s.len == 0 or pat_s.len == 0) return null;

    const major = std.fmt.parseInt(u64, maj_s, 10) catch return null;
    const minor = std.fmt.parseInt(u64, min_s, 10) catch return null;
    const patch = std.fmt.parseInt(u64, pat_s, 10) catch return null;
    return .{
        .major = major,
        .minor = minor,
        .patch = patch,
        .prerelease = pre_part,
    };
}

pub fn compareSemver(a_raw: []const u8, b_raw: []const u8) ?std.math.Order {
    const a = parseSemver(a_raw) orelse return null;
    const b = parseSemver(b_raw) orelse return null;
    if (a.major != b.major) return std.math.order(a.major, b.major);
    if (a.minor != b.minor) return std.math.order(a.minor, b.minor);
    if (a.patch != b.patch) return std.math.order(a.patch, b.patch);
    if (a.prerelease.len == 0 and b.prerelease.len == 0) return .eq;
    if (a.prerelease.len == 0) return .gt;
    if (b.prerelease.len == 0) return .lt;
    return std.mem.order(u8, a.prerelease, b.prerelease);
}

fn isValidBaseUrl(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "https://") or
        std.mem.startsWith(u8, url, "http://") or
        std.mem.startsWith(u8, url, "file://");
}

fn isGithubReleasesBase(url: []const u8) bool {
    return std.mem.endsWith(u8, url, "/releases");
}

fn stripTrailingSlashes(url: []const u8) []const u8 {
    var end = url.len;
    while (end > 0 and url[end - 1] == '/') {
        if (std.mem.eql(u8, url[0..end], "file:///") or
            std.mem.eql(u8, url[0..end], "https://") or
            std.mem.eql(u8, url[0..end], "http://"))
        {
            break;
        }
        end -= 1;
    }
    return url[0..end];
}

const ShaLookupError = error{
    MissingChecksum,
    DuplicateChecksum,
    InvalidChecksum,
};

pub fn extractExpectedSha256(sums_bytes: []const u8, archive_name: []const u8) ShaLookupError![64]u8 {
    var count: usize = 0;
    var out: [64]u8 = undefined;

    var lines = std.mem.splitScalar(u8, sums_bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        var tok = std.mem.tokenizeAny(u8, line, " \t");
        const digest_raw = tok.next() orelse continue;
        const name_raw = tok.next() orelse continue;
        const name = if (name_raw.len > 0 and name_raw[0] == '*') name_raw[1..] else name_raw;
        if (!std.mem.eql(u8, name, archive_name)) continue;
        if (tok.next() != null) return error.InvalidChecksum;

        count += 1;
        if (count > 1) return error.DuplicateChecksum;
        if (digest_raw.len != 64) return error.InvalidChecksum;
        for (digest_raw, 0..) |ch, i| {
            const lower = std.ascii.toLower(ch);
            if (!std.ascii.isHex(lower)) return error.InvalidChecksum;
            out[i] = lower;
        }
    }

    if (count == 0) return error.MissingChecksum;
    return out;
}

pub fn computeFileSha256Hex(io: Io, abs_path: []const u8) ![64]u8 {
    const file = try Dir.cwd().openFile(io, abs_path, .{ .follow_symlinks = true });
    defer file.close(io);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var read_buf: [8192]u8 = undefined;
    var fr = file.reader(io, &read_buf);
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = try fr.interface.readSliceShort(&chunk);
        if (n == 0) break;
        hasher.update(chunk[0..n]);
    }

    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn fetchToFile(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    url: []const u8,
    dst_path: []const u8,
) !void {
    if (std.mem.startsWith(u8, url, "file://")) {
        const src_path = url["file://".len..];
        try Dir.copyFile(Dir.cwd(), src_path, Dir.cwd(), dst_path, io, .{ .replace = true });
        return;
    }

    const curl_argv = [_][]const u8{ "curl", "-fsSL", "--connect-timeout", "10", "--max-time", "120", "-o", dst_path, "--", url };
    if (std.process.run(allocator, io, .{
        .argv = &curl_argv,
        .environ_map = environ_map,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(8192),
    })) |res| {
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        if (res.term == .exited and res.term.exited == 0) return;
        return error.DownloadFailed;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return error.DownloadFailed,
    }

    const wget_argv = [_][]const u8{ "wget", "-q", "-T", "30", "-O", dst_path, "--", url };
    const res = std.process.run(allocator, io, .{
        .argv = &wget_argv,
        .environ_map = environ_map,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(8192),
    }) catch return error.DownloadFailed;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term == .exited and res.term.exited == 0) return;
    return error.DownloadFailed;
}

fn fetchText(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    url: []const u8,
    tmp_dir: []const u8,
    file_name: []const u8,
    max_bytes: usize,
) ![]u8 {
    const dst = try Dir.path.join(allocator, &.{ tmp_dir, file_name });
    defer allocator.free(dst);
    try fetchToFile(allocator, io, environ_map, url, dst);
    return try Dir.cwd().readFileAlloc(io, dst, allocator, .limited(max_bytes));
}

const max_symlink_hops: usize = 32;

fn pushSegmentsReversed(
    allocator: std.mem.Allocator,
    pending: *std.ArrayList([]u8),
    rel_path: []const u8,
) !usize {
    var segs: std.ArrayList([]const u8) = .empty;
    defer segs.deinit(allocator);
    var it = std.mem.splitScalar(u8, rel_path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        try segs.append(allocator, seg);
    }
    var i: usize = segs.items.len;
    while (i > 0) {
        i -= 1;
        const dup = try allocator.dupe(u8, segs.items[i]);
        pending.append(allocator, dup) catch |err| {
            allocator.free(dup);
            return err;
        };
    }
    return segs.items.len;
}

/// Validates that `link_target` placed inside `rel_dir` (relative to `root_abs`) is a
/// non-empty relative path that never escapes above `root_abs`, either lexically or
/// through chained internal symlinks inside `root_abs`.
fn validateSymlinkTargetWithinTree(
    allocator: std.mem.Allocator,
    io: Io,
    root_abs: []const u8,
    rel_dir: []const u8,
    link_target: []const u8,
) !void {
    if (link_target.len == 0 or
        Dir.path.isAbsolute(link_target) or
        std.mem.indexOfScalar(u8, link_target, 0) != null)
    {
        return error.SymlinkEscape;
    }

    // Tree-rooted symlink-chain walk so chained relative symlinks (including `./`,
    // trailing slashes, non-existent forward targets, and intra-tree `deep -> a/b` + `..`
    // bounces) stay strictly inside `root_abs` while failing closed on I/O errors or loops.
    var stack: std.ArrayList([]u8) = .empty;
    defer {
        for (stack.items) |s| allocator.free(s);
        stack.deinit(allocator);
    }
    if (rel_dir.len > 0) {
        var dir_it = std.mem.splitScalar(u8, rel_dir, '/');
        while (dir_it.next()) |seg| {
            if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
            if (std.mem.eql(u8, seg, "..")) return error.SymlinkEscape;
            const dup = try allocator.dupe(u8, seg);
            stack.append(allocator, dup) catch |err| {
                allocator.free(dup);
                return err;
            };
        }
    }

    var pending: std.ArrayList([]u8) = .empty;
    defer {
        for (pending.items) |s| allocator.free(s);
        pending.deinit(allocator);
    }
    if ((try pushSegmentsReversed(allocator, &pending, link_target)) == 0) {
        return error.SymlinkEscape;
    }

    var hops: usize = 0;
    while (pending.pop()) |seg| {
        defer allocator.free(seg);
        if (std.mem.eql(u8, seg, "..")) {
            if (stack.items.len == 0) return error.SymlinkEscape;
            const popped = stack.pop().?;
            allocator.free(popped);
            continue;
        }
        const seg_dup = try allocator.dupe(u8, seg);
        stack.append(allocator, seg_dup) catch |err| {
            allocator.free(seg_dup);
            return err;
        };

        var parts = try allocator.alloc([]const u8, 1 + stack.items.len);
        defer allocator.free(parts);
        parts[0] = root_abs;
        for (stack.items, 0..) |item, idx| parts[1 + idx] = item;
        const cand_abs = try Dir.path.join(allocator, parts);
        defer allocator.free(cand_abs);

        const st = Dir.cwd().statFile(io, cand_abs, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return error.SymlinkEscape,
        };
        if (st.kind == .sym_link) {
            hops += 1;
            if (hops > max_symlink_hops) return error.SymlinkEscape;
            var sub_buf: [Dir.max_path_bytes]u8 = undefined;
            const sub_n = Dir.cwd().readLink(io, cand_abs, &sub_buf) catch return error.SymlinkEscape;
            const sub_target = sub_buf[0..sub_n];
            if (sub_target.len == 0 or
                Dir.path.isAbsolute(sub_target) or
                std.mem.indexOfScalar(u8, sub_target, 0) != null)
            {
                return error.SymlinkEscape;
            }
            const popped = stack.pop().?;
            allocator.free(popped);
            if ((try pushSegmentsReversed(allocator, &pending, sub_target)) == 0) {
                return error.SymlinkEscape;
            }
        }
    }
}

fn copyTreeRecursive(
    allocator: std.mem.Allocator,
    io: Io,
    src_abs: []const u8,
    dst_abs: []const u8,
) !void {
    try copyTreeRecursiveRel(allocator, io, src_abs, "", src_abs, dst_abs);
}

fn copyTreeRecursiveRel(
    allocator: std.mem.Allocator,
    io: Io,
    root_abs: []const u8,
    rel_dir: []const u8,
    src_abs: []const u8,
    dst_abs: []const u8,
) !void {
    try Dir.cwd().createDirPath(io, dst_abs);
    // `.iterate = true` avoids Zig 0.16 opening with O_PATH on Linux.
    var src_dir = try Dir.cwd().openDir(io, src_abs, .{ .iterate = true, .follow_symlinks = false });
    defer src_dir.close(io);

    var it = src_dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (std.mem.indexOfScalar(u8, entry.name, '/') != null) return error.InvalidPath;
        const src_child = try Dir.path.join(allocator, &.{ src_abs, entry.name });
        defer allocator.free(src_child);
        const dst_child = try Dir.path.join(allocator, &.{ dst_abs, entry.name });
        defer allocator.free(dst_child);
        const child_rel = if (rel_dir.len == 0)
            try allocator.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel_dir, entry.name });
        defer allocator.free(child_rel);

        switch (entry.kind) {
            .directory => try copyTreeRecursiveRel(allocator, io, root_abs, child_rel, src_child, dst_child),
            .file => {
                const st = try Dir.cwd().statFile(io, src_child, .{ .follow_symlinks = false });
                try Dir.copyFile(Dir.cwd(), src_child, Dir.cwd(), dst_child, io, .{
                    .replace = true,
                    .permissions = st.permissions,
                });
            },
            .sym_link => {
                var link_buf: [Dir.max_path_bytes]u8 = undefined;
                const n = try Dir.cwd().readLink(io, src_child, &link_buf);
                const target = link_buf[0..n];
                try validateSymlinkTargetWithinTree(allocator, io, root_abs, rel_dir, target);
                try Dir.cwd().symLink(io, target, dst_child, .{});
            },
            else => {},
        }
    }
}

fn atomicCopyFile(
    allocator: std.mem.Allocator,
    io: Io,
    src_abs: []const u8,
    dst_abs: []const u8,
    perms: Io.File.Permissions,
) !void {
    const parent = Dir.path.dirname(dst_abs) orelse return error.InvalidPath;
    const base = Dir.path.basename(dst_abs);
    try Dir.cwd().createDirPath(io, parent);
    const canon_parent = try commands.realPathOwned(allocator, io, parent);
    defer allocator.free(canon_parent);

    const seq = stage_counter.fetchAdd(1, .monotonic);
    const tmp_name = try std.fmt.allocPrint(allocator, ".{s}.tmp.{d}.{d}", .{ base, commands.currentPid(), seq });
    defer allocator.free(tmp_name);
    const tmp_abs = try Dir.path.join(allocator, &.{ canon_parent, tmp_name });
    defer allocator.free(tmp_abs);
    const final_abs = try Dir.path.join(allocator, &.{ canon_parent, base });
    defer allocator.free(final_abs);

    var renamed = false;
    defer if (!renamed) Dir.cwd().deleteFile(io, tmp_abs) catch {};

    try Dir.copyFile(Dir.cwd(), src_abs, Dir.cwd(), tmp_abs, io, .{
        .replace = true,
        .permissions = perms,
    });
    try Dir.renameAbsolute(tmp_abs, final_abs, io);
    renamed = true;
}

fn atomicSwapDir(
    allocator: std.mem.Allocator,
    io: Io,
    src_abs: []const u8,
    dst_abs: []const u8,
) !void {
    const parent = Dir.path.dirname(dst_abs) orelse return error.InvalidPath;
    const base = Dir.path.basename(dst_abs);
    try Dir.cwd().createDirPath(io, parent);
    const canon_parent = try commands.realPathOwned(allocator, io, parent);
    defer allocator.free(canon_parent);

    const pid = commands.currentPid();
    const seq = stage_counter.fetchAdd(1, .monotonic);
    const stage_name = try std.fmt.allocPrint(allocator, ".{s}.stage.{d}.{d}", .{ base, pid, seq });
    defer allocator.free(stage_name);
    const stage_abs = try Dir.path.join(allocator, &.{ canon_parent, stage_name });
    defer allocator.free(stage_abs);
    const old_name = try std.fmt.allocPrint(allocator, ".{s}.old.{d}.{d}", .{ base, pid, seq });
    defer allocator.free(old_name);
    const old_abs = try Dir.path.join(allocator, &.{ canon_parent, old_name });
    defer allocator.free(old_abs);
    const final_abs = try Dir.path.join(allocator, &.{ canon_parent, base });
    defer allocator.free(final_abs);

    var promoted = false;
    defer if (!promoted) cow.removeSubtree(canon_parent, stage_name) catch {};

    try copyTreeRecursive(allocator, io, src_abs, stage_abs);

    const had_existing = (Dir.cwd().statFile(io, final_abs, .{ .follow_symlinks = false }) catch null) != null;
    if (had_existing) {
        try Dir.renameAbsolute(final_abs, old_abs, io);
    }
    Dir.renameAbsolute(stage_abs, final_abs, io) catch |err| {
        if (had_existing) Dir.renameAbsolute(old_abs, final_abs, io) catch {};
        return err;
    };
    promoted = true;
    if (had_existing) cow.removeSubtree(canon_parent, old_name) catch {};
}

fn dirExists(io: Io, path: []const u8) bool {
    const st = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return st.kind == .directory;
}

/// Verifies `base_abs` and every intermediate component of `rel_sub` is a real non-symlink directory.
fn isRealDirSubpath(allocator: std.mem.Allocator, io: Io, base_abs: []const u8, rel_sub: []const u8) bool {
    if (!dirExists(io, base_abs)) return false;
    var cur = allocator.dupe(u8, base_abs) catch return false;
    defer allocator.free(cur);

    var it = std.mem.splitScalar(u8, rel_sub, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) return false;
        const next = Dir.path.join(allocator, &.{ cur, seg }) catch return false;
        allocator.free(cur);
        cur = next;
        if (!dirExists(io, cur)) return false;
    }
    return true;
}

fn fileExists(io: Io, path: []const u8) bool {
    const st = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return st.kind == .file;
}

fn hasToolInPath(allocator: std.mem.Allocator, io: Io, environ_map: *const std.process.Environ.Map, tool: []const u8) bool {
    const path_env = environ_map.get("PATH") orelse return false;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = Dir.path.join(allocator, &.{ dir, tool }) catch continue;
        defer allocator.free(candidate);
        const st = Dir.cwd().statFile(io, candidate, .{ .follow_symlinks = true }) catch continue;
        if (st.kind == .directory) continue;
        const cz = allocator.dupeZ(u8, candidate) catch continue;
        defer allocator.free(cz);
        if (std.c.access(cz.ptr, std.c.X_OK) == 0) return true;
    }
    return false;
}

fn runBestEffortCmd(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    argv: []const []const u8,
) bool {
    const res = std.process.run(allocator, io, .{
        .argv = argv,
        .environ_map = environ_map,
        .stdout_limit = .limited(8192),
        .stderr_limit = .limited(8192),
    }) catch return false;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    return res.term == .exited and res.term.exited == 0;
}

fn appendWarning(allocator: std.mem.Allocator, warnings: *std.ArrayList([]u8), comptime fmt: []const u8, fmt_args: anytype) void {
    const msg = std.fmt.allocPrint(allocator, fmt, fmt_args) catch return;
    warnings.append(allocator, msg) catch allocator.free(msg);
}

fn syncSkillAndPlugins(
    a: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    pkg_dir: []const u8,
    synced: *std.ArrayList([]const u8),
    warnings: *std.ArrayList([]u8),
) void {
    const home = environ_map.get("HOME") orelse return;
    if (home.len == 0) return;

    if (!dirExists(io, pkg_dir)) return;

    const src_skill = Dir.path.join(a, &.{ pkg_dir, "skills", "metafs", "SKILL.md" }) catch return;
    defer a.free(src_skill);
    if (isRealDirSubpath(a, io, pkg_dir, "skills/metafs") and fileExists(io, src_skill)) {
        const dst_skill = Dir.path.join(a, &.{ home, ".agents", "skills", "metafs", "SKILL.md" }) catch null;
        defer if (dst_skill) |p| a.free(p);
        if (dst_skill) |ds| {
            if (atomicCopyFile(a, io, src_skill, ds, .fromMode(0o644))) {
                synced.append(a, "skill") catch {};
            } else |err| {
                appendWarning(a, warnings, "failed to sync standalone skill: {s}", .{@errorName(err)});
            }
        }
    }

    const src_plugin = Dir.path.join(a, &.{ pkg_dir, "plugins", "metafs" }) catch return;
    defer a.free(src_plugin);
    if (!isRealDirSubpath(a, io, pkg_dir, "plugins/metafs")) return;

    const plugin_override = environ_map.get("METAFS_PLUGIN_DIR");
    const gemini_dir = Dir.path.join(a, &.{ home, ".gemini" }) catch return;
    defer a.free(gemini_dir);
    if ((plugin_override != null and plugin_override.?.len > 0) or dirExists(io, gemini_dir)) {
        const dst_plugin = if (plugin_override != null and plugin_override.?.len > 0)
            a.dupe(u8, plugin_override.?) catch null
        else
            Dir.path.join(a, &.{ home, ".gemini", "config", "plugins", "metafs" }) catch null;
        defer if (dst_plugin) |p| a.free(p);
        if (dst_plugin) |dp| {
            if (atomicSwapDir(a, io, src_plugin, dp)) {
                synced.append(a, "antigravity") catch {};
            } else |err| {
                appendWarning(a, warnings, "failed to sync Antigravity plugin: {s}", .{@errorName(err)});
            }
        }
    }

    const claude_dir = Dir.path.join(a, &.{ home, ".claude" }) catch return;
    defer a.free(claude_dir);
    const codex_dir = Dir.path.join(a, &.{ home, ".codex" }) catch return;
    defer a.free(codex_dir);

    const has_claude_cli = hasToolInPath(a, io, environ_map, "claude");
    const has_codex_cli = hasToolInPath(a, io, environ_map, "codex");
    const want_claude = has_claude_cli or dirExists(io, claude_dir);
    const want_codex = has_codex_cli or dirExists(io, codex_dir);
    if (!want_claude and !want_codex) return;

    const share_override = environ_map.get("METAFS_SHARE_DIR");
    const share_dir = if (share_override != null and share_override.?.len > 0)
        a.dupe(u8, share_override.?) catch return
    else
        Dir.path.join(a, &.{ home, ".local", "share", "metafs" }) catch return;
    defer a.free(share_dir);

    const mp_dir_opt: ?[]u8 = blk: {
        Dir.cwd().createDirPath(io, share_dir) catch |err| {
            appendWarning(a, warnings, "failed to create share dir '{s}': {s}", .{ share_dir, @errorName(err) });
            break :blk null;
        };
        const canon_share = commands.realPathOwned(a, io, share_dir) catch |err| {
            appendWarning(a, warnings, "failed to resolve share dir '{s}': {s}", .{ share_dir, @errorName(err) });
            break :blk null;
        };
        defer a.free(canon_share);

        const pid = commands.currentPid();
        const seq = stage_counter.fetchAdd(1, .monotonic);
        const stage_name = std.fmt.allocPrint(a, ".marketplace.stage.{d}.{d}", .{ pid, seq }) catch break :blk null;
        defer a.free(stage_name);
        const stage_abs = Dir.path.join(a, &.{ canon_share, stage_name }) catch break :blk null;
        defer a.free(stage_abs);
        const old_name = std.fmt.allocPrint(a, ".marketplace.old.{d}.{d}", .{ pid, seq }) catch break :blk null;
        defer a.free(old_name);
        const old_abs = Dir.path.join(a, &.{ canon_share, old_name }) catch break :blk null;
        defer a.free(old_abs);
        const mp_abs = Dir.path.join(a, &.{ canon_share, "marketplace" }) catch break :blk null;
        errdefer a.free(mp_abs);

        var promoted = false;
        defer if (!promoted) cow.removeSubtree(canon_share, stage_name) catch {};

        const stage_plugins = Dir.path.join(a, &.{ stage_abs, "plugins", "metafs" }) catch {
            a.free(mp_abs);
            break :blk null;
        };
        defer a.free(stage_plugins);
        copyTreeRecursive(a, io, src_plugin, stage_plugins) catch |err| {
            appendWarning(a, warnings, "failed to stage offline plugin bundle: {s}", .{@errorName(err)});
            a.free(mp_abs);
            break :blk null;
        };

        for ([_][]const u8{ ".claude-plugin", ".agents" }) |sub| {
            const s = Dir.path.join(a, &.{ pkg_dir, sub }) catch continue;
            defer a.free(s);
            if (!dirExists(io, s)) continue;
            const d = Dir.path.join(a, &.{ stage_abs, sub }) catch continue;
            defer a.free(d);
            copyTreeRecursive(a, io, s, d) catch |err| {
                appendWarning(a, warnings, "failed to stage offline plugin metadata '{s}': {s}", .{ sub, @errorName(err) });
                a.free(mp_abs);
                break :blk null;
            };
        }

        const had_existing = (Dir.cwd().statFile(io, mp_abs, .{ .follow_symlinks = false }) catch null) != null;
        if (had_existing) {
            Dir.renameAbsolute(mp_abs, old_abs, io) catch |err| {
                appendWarning(a, warnings, "failed to rotate offline marketplace: {s}", .{@errorName(err)});
                a.free(mp_abs);
                break :blk null;
            };
        }
        Dir.renameAbsolute(stage_abs, mp_abs, io) catch |err| {
            if (had_existing) Dir.renameAbsolute(old_abs, mp_abs, io) catch {};
            appendWarning(a, warnings, "failed to promote offline marketplace: {s}", .{@errorName(err)});
            a.free(mp_abs);
            break :blk null;
        };
        promoted = true;
        if (had_existing) cow.removeSubtree(canon_share, old_name) catch {};

        const link_target = Dir.path.join(a, &.{ mp_abs, "plugins", "metafs" }) catch break :blk mp_abs;
        defer a.free(link_target);
        const link_tmp = std.fmt.allocPrint(a, "{s}/.plugin.tmp.{d}.{d}", .{ canon_share, pid, seq }) catch break :blk mp_abs;
        defer a.free(link_tmp);
        const link_dst = Dir.path.join(a, &.{ canon_share, "plugin" }) catch break :blk mp_abs;
        defer a.free(link_dst);
        if (Dir.cwd().symLink(io, link_target, link_tmp, .{})) |_| {
            Dir.renameAbsolute(link_tmp, link_dst, io) catch {
                Dir.cwd().deleteFile(io, link_tmp) catch {};
            };
        } else |_| {}
        break :blk mp_abs;
    };
    const mp_dir = mp_dir_opt orelse return;
    defer a.free(mp_dir);

    if (want_claude and has_claude_cli) {
        const added = runBestEffortCmd(a, io, environ_map, &.{ "claude", "plugin", "marketplace", "add", mp_dir });
        _ = runBestEffortCmd(a, io, environ_map, &.{ "claude", "plugin", "marketplace", "update", "metafs" });
        const installed = added and runBestEffortCmd(a, io, environ_map, &.{ "claude", "plugin", "install", "metafs@metafs" });
        const updated = if (added) runBestEffortCmd(a, io, environ_map, &.{ "claude", "plugin", "update", "metafs@metafs" }) else false;
        if (installed or updated) {
            synced.append(a, "claude") catch {};
        } else {
            appendWarning(a, warnings, "Claude CLI plugin sync did not complete; offline marketplace staged at {s}", .{mp_dir});
        }
    } else if (want_claude) {
        appendWarning(a, warnings, "claude CLI not in PATH; offline marketplace staged at {s}", .{mp_dir});
    }

    if (want_codex and has_codex_cli) {
        const ok = runBestEffortCmd(a, io, environ_map, &.{ "codex", "plugin", "marketplace", "add", mp_dir }) and
            runBestEffortCmd(a, io, environ_map, &.{ "codex", "plugin", "add", "metafs@metafs" });
        if (ok) {
            synced.append(a, "codex") catch {};
        } else {
            appendWarning(a, warnings, "Codex CLI plugin sync did not complete; offline marketplace staged at {s}", .{mp_dir});
        }
    } else if (want_codex) {
        appendWarning(a, warnings, "codex CLI not in PATH; offline marketplace staged at {s}", .{mp_dir});
    }
}

const UpdateTmpDir = struct {
    canon_base: []u8,
    name: []u8,
    path: []u8,

    fn create(a: std.mem.Allocator, io: Io, environ_map: *const std.process.Environ.Map) !UpdateTmpDir {
        const tmp_base_raw = environ_map.get("TMPDIR") orelse "/tmp";
        const tmp_base_trimmed = if (tmp_base_raw.len > 1) std.mem.trimEnd(u8, tmp_base_raw, "/") else tmp_base_raw;
        const canon_base = commands.realPathOwned(a, io, tmp_base_trimmed) catch try a.dupe(u8, tmp_base_trimmed);
        errdefer a.free(canon_base);
        const name = try store.generateId(a, "metafs-upd", io);
        errdefer a.free(name);
        const path = try Dir.path.join(a, &.{ canon_base, name });
        errdefer a.free(path);
        try Dir.cwd().createDir(io, path, .default_dir);
        return .{ .canon_base = canon_base, .name = name, .path = path };
    }

    fn deinit(self: *UpdateTmpDir, a: std.mem.Allocator) void {
        cow.removeSubtree(self.canon_base, self.name) catch {};
        a.free(self.path);
        a.free(self.name);
        a.free(self.canon_base);
        self.* = undefined;
    }
};

pub fn cmdUpdate(env: commands.ExecEnv, args: args_mod.UpdateArgs) core.ExitCode {
    const a = env.allocator;
    const t_cmd = "update";

    const target_triple = detectReleaseTarget() orelse {
        return json_mod.emitErrorDry(
            env.stdout,
            env.stderr,
            env.json,
            .usage_or_config,
            t_cmd,
            env.dry_run,
            "UNSUPPORTED_PLATFORM",
            "prebuilt MetaFS binaries are only published for aarch64-macos, x86_64-linux-musl, and aarch64-linux-musl",
            false,
            "build from source with Zig 0.16.0",
        );
    };

    const raw_base = env.environ_map.get("METAFS_BASE_URL") orelse default_base_url;
    const base_url = stripTrailingSlashes(raw_base);
    if (!isValidBaseUrl(base_url)) {
        return json_mod.emitErrorDry(
            env.stdout,
            env.stderr,
            env.json,
            .usage_or_config,
            t_cmd,
            env.dry_run,
            "INVALID_CONFIG",
            "METAFS_BASE_URL must start with https://, http://, or file://",
            false,
            "unset METAFS_BASE_URL or pass a valid https:// / http:// / file:// URL",
        );
    }

    var warnings: std.ArrayList([]u8) = .empty;
    defer {
        for (warnings.items) |w| a.free(w);
        warnings.deinit(a);
    }

    const install_dir_override = env.environ_map.get("METAFS_INSTALL_DIR");
    var install_dir: []u8 = undefined;
    var install_path: []u8 = undefined;
    var is_dev_build = false;
    if (install_dir_override != null and install_dir_override.?.len > 0) {
        install_dir = a.dupe(u8, install_dir_override.?) catch return .general_error;
        install_path = Dir.path.join(a, &.{ install_dir, "metafs" }) catch {
            a.free(install_dir);
            return .general_error;
        };
    } else {
        const self_exe = std.process.executablePathAlloc(env.io, a) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "INTERNAL_ERROR", "failed to resolve running metafs executable path", false, "set METAFS_INSTALL_DIR explicitly");
        };
        defer a.free(self_exe);
        const canon_exe = commands.realPathOwned(a, env.io, self_exe) catch a.dupe(u8, self_exe) catch return .general_error;
        const parent = Dir.path.dirname(canon_exe) orelse {
            a.free(canon_exe);
            return .general_error;
        };
        install_dir = a.dupe(u8, parent) catch {
            a.free(canon_exe);
            return .general_error;
        };
        install_path = canon_exe;
        is_dev_build = std.mem.endsWith(u8, canon_exe, "/zig-out/bin/metafs");
    }
    defer a.free(install_dir);
    defer a.free(install_path);

    var tmp_opt: ?UpdateTmpDir = null;
    defer if (tmp_opt) |*t| t.deinit(a);

    const target_ver_owned: []u8 = if (args.version) |raw_ver| blk: {
        const norm = normalizeVersion(raw_ver) orelse {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .usage_or_config, t_cmd, env.dry_run, "INVALID_ARGUMENT", "invalid --version value", false, "pass a version like 1.1.6 or v1.1.6");
        };
        break :blk a.dupe(u8, norm) catch return .general_error;
    } else blk: {
        tmp_opt = UpdateTmpDir.create(a, env.io, env.environ_map) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "INTERNAL_ERROR", "failed to create temporary update directory", true, "check TMPDIR permissions and disk space");
        };
        const ver_url = if (isGithubReleasesBase(base_url))
            std.fmt.allocPrint(a, "{s}/latest/download/VERSION", .{base_url}) catch return .general_error
        else
            std.fmt.allocPrint(a, "{s}/latest/VERSION", .{base_url}) catch return .general_error;
        defer a.free(ver_url);

        const raw_bytes = fetchText(a, env.io, env.environ_map, ver_url, tmp_opt.?.path, "VERSION", max_version_bytes) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "DOWNLOAD_FAILED", "failed to fetch latest version metadata", true, "check network access or METAFS_BASE_URL");
        };
        defer a.free(raw_bytes);
        const norm = normalizeVersion(raw_bytes) orelse {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, env.dry_run, "INVALID_VERSION", "remote VERSION file did not contain a valid version", false, "pass --version explicitly or check METAFS_BASE_URL");
        };
        break :blk a.dupe(u8, norm) catch return .general_error;
    };
    defer a.free(target_ver_owned);

    const update_available: bool = if (args.version == null) blk: {
        if (compareSemver(target_ver_owned, core.app_version)) |ord| {
            break :blk ord == .gt;
        }
        break :blk !std.mem.eql(u8, target_ver_owned, core.app_version);
    } else !std.mem.eql(u8, target_ver_owned, core.app_version);
    const already_latest = (args.version == null and !update_available);

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    effects.addFacet(a, .runtime) catch {};
    effects.addRuntimePath(a, install_path) catch {};

    if (is_dev_build) {
        if (args.check or env.dry_run or already_latest) {
            appendWarning(a, &warnings, "running from zig-out/bin/metafs; set METAFS_INSTALL_DIR to install elsewhere", .{});
        } else {
            return json_mod.emitErrorDry(
                env.stdout,
                env.stderr,
                env.json,
                .state_conflict,
                t_cmd,
                env.dry_run,
                "DEV_BUILD_SELF_UPDATE",
                "refusing to overwrite development build at zig-out/bin/metafs",
                false,
                "set METAFS_INSTALL_DIR=$HOME/.local/bin or run install.sh instead of self-updating zig-out/bin/metafs",
            );
        }
    }

    if (args.check or env.dry_run or already_latest) {
        const data: UpdateData = .{
            .current_version = core.app_version,
            .target_version = target_ver_owned,
            .target_triple = target_triple,
            .base_url = base_url,
            .install_path = install_path,
            .update_available = update_available,
            .updated = false,
            .already_latest = already_latest,
            .binary_only = args.binary_only,
            .sha256 = null,
            .verified_version = null,
            .synced_components = &.{},
        };
        if (env.json) {
            return json_mod.emitSuccess(env.stdout, true, t_cmd, null, env.dry_run, data, if (args.check) null else effects.build(), warnings.items);
        }
        if (already_latest) {
            env.stdout.print("metafs {s} is already up to date (target {s})\n", .{ core.app_version, target_ver_owned }) catch return .general_error;
        } else if (args.check) {
            env.stdout.print("update available: {s} -> {s} ({s})\n", .{ core.app_version, target_ver_owned, target_triple }) catch return .general_error;
        } else {
            env.stdout.print("dry-run update {s} -> {s} ({s}) -> {s}\n", .{ core.app_version, target_ver_owned, target_triple, install_path }) catch return .general_error;
        }
        for (warnings.items) |w| env.stderr.print("warning: {s}\n", .{w}) catch {};
        return .ok;
    }

    if (tmp_opt == null) {
        tmp_opt = UpdateTmpDir.create(a, env.io, env.environ_map) catch {
            return json_mod.emitErrorDry(env.stdout, env.stderr, env.json, .general_error, t_cmd, false, "INTERNAL_ERROR", "failed to create temporary update directory", true, "check TMPDIR permissions and disk space");
        };
    }
    const tmp_dir = tmp_opt.?.path;

    const pkg_name = std.fmt.allocPrint(a, "metafs-{s}-{s}", .{ target_ver_owned, target_triple }) catch return .general_error;
    defer a.free(pkg_name);
    const archive_name = std.fmt.allocPrint(a, "{s}.tar.gz", .{pkg_name}) catch return .general_error;
    defer a.free(archive_name);

    const sums_url = if (isGithubReleasesBase(base_url))
        std.fmt.allocPrint(a, "{s}/download/v{s}/SHA256SUMS.txt", .{ base_url, target_ver_owned }) catch return .general_error
    else
        std.fmt.allocPrint(a, "{s}/v{s}/SHA256SUMS.txt", .{ base_url, target_ver_owned }) catch return .general_error;
    defer a.free(sums_url);

    const archive_url = if (isGithubReleasesBase(base_url))
        std.fmt.allocPrint(a, "{s}/download/v{s}/{s}", .{ base_url, target_ver_owned, archive_name }) catch return .general_error
    else
        std.fmt.allocPrint(a, "{s}/v{s}/{s}", .{ base_url, target_ver_owned, archive_name }) catch return .general_error;
    defer a.free(archive_url);

    const sums_bytes = fetchText(a, env.io, env.environ_map, sums_url, tmp_dir, "SHA256SUMS.txt", max_sums_bytes) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "DOWNLOAD_FAILED", "failed to download SHA256SUMS.txt", true, "check network access, --version, or METAFS_BASE_URL", warnings.items);
    };
    defer a.free(sums_bytes);

    const expected_sha = extractExpectedSha256(sums_bytes, archive_name) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "INVALID_CHECKSUM", "SHA256SUMS.txt missing, duplicated, or malformed entry for target archive", false, "verify release assets at METAFS_BASE_URL", warnings.items);
    };

    const archive_path = Dir.path.join(a, &.{ tmp_dir, archive_name }) catch return .general_error;
    defer a.free(archive_path);
    fetchToFile(a, env.io, env.environ_map, archive_url, archive_path) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "DOWNLOAD_FAILED", "failed to download release archive", true, "check network access, --version, or METAFS_BASE_URL", warnings.items);
    };

    const actual_sha = computeFileSha256Hex(env.io, archive_path) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "INTERNAL_ERROR", "failed to compute SHA-256 digest of downloaded archive", true, "retry update", warnings.items);
    };
    if (!std.mem.eql(u8, &actual_sha, &expected_sha)) {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "CHECKSUM_MISMATCH", "downloaded archive SHA-256 mismatch; aborting before extraction", false, "retry or inspect METAFS_BASE_URL", warnings.items);
    }

    {
        const tar_res = std.process.run(a, env.io, .{
            .argv = &.{ "tar", "-xzf", archive_path, "-C", tmp_dir },
            .environ_map = env.environ_map,
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(8192),
        }) catch {
            return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "EXTRACT_FAILED", "failed to invoke tar to extract release archive", false, "ensure tar is installed in PATH", warnings.items);
        };
        defer a.free(tar_res.stdout);
        defer a.free(tar_res.stderr);
        if (tar_res.term != .exited or tar_res.term.exited != 0) {
            return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "EXTRACT_FAILED", "tar failed to extract verified release archive", false, "retry update", warnings.items);
        }
    }

    const pkg_dir = Dir.path.join(a, &.{ tmp_dir, pkg_name }) catch return .general_error;
    defer a.free(pkg_dir);
    if (!dirExists(env.io, pkg_dir)) {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "INVALID_ARCHIVE", "release archive package root is missing or is a symlink", false, "check release package integrity", warnings.items);
    }
    const extracted_bin = Dir.path.join(a, &.{ pkg_dir, "metafs" }) catch return .general_error;
    defer a.free(extracted_bin);
    const bin_st = Dir.cwd().statFile(env.io, extracted_bin, .{ .follow_symlinks = false }) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "INVALID_ARCHIVE", "release archive did not contain metafs binary", false, "check release package integrity", warnings.items);
    };
    if (bin_st.kind != .file) {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "INVALID_ARCHIVE", "extracted metafs entry is not a regular file", false, "check release package integrity", warnings.items);
    }

    Dir.cwd().createDirPath(env.io, install_dir) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "INTERNAL_ERROR", "failed to create install directory", false, "check permissions or set METAFS_INSTALL_DIR", warnings.items);
    };
    const canon_install_dir = commands.realPathOwned(a, env.io, install_dir) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "INTERNAL_ERROR", "failed to resolve install directory", false, "check permissions or set METAFS_INSTALL_DIR", warnings.items);
    };
    defer a.free(canon_install_dir);

    const target_bin = Dir.path.join(a, &.{ canon_install_dir, "metafs" }) catch return .general_error;
    defer a.free(target_bin);
    const bin_seq = stage_counter.fetchAdd(1, .monotonic);
    const stage_name = std.fmt.allocPrint(a, ".metafs.update.{d}.{d}", .{ commands.currentPid(), bin_seq }) catch return .general_error;
    defer a.free(stage_name);
    const stage_bin = Dir.path.join(a, &.{ canon_install_dir, stage_name }) catch return .general_error;
    defer a.free(stage_bin);

    var bin_renamed = false;
    defer if (!bin_renamed) Dir.cwd().deleteFile(env.io, stage_bin) catch {};

    Dir.copyFile(Dir.cwd(), extracted_bin, Dir.cwd(), stage_bin, env.io, .{
        .replace = true,
        .permissions = .fromMode(0o755),
    }) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "INTERNAL_ERROR", "failed to stage updated metafs binary", false, "check install directory permissions", warnings.items);
    };

    // Verify staged binary executes cleanly BEFORE overwriting the live binary.
    const verified_ver_owned: []u8 = blk: {
        const vr = std.process.run(a, env.io, .{
            .argv = &.{ stage_bin, "--version" },
            .environ_map = env.environ_map,
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
        }) catch {
            return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "VERIFY_FAILED", "staged binary failed to execute --version; keeping existing binary", false, "reinstall with install.sh", warnings.items);
        };
        defer a.free(vr.stdout);
        defer a.free(vr.stderr);
        if (vr.term != .exited or vr.term.exited != 0) {
            return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "VERIFY_FAILED", "staged binary exited non-zero on --version; keeping existing binary", false, "reinstall with install.sh", warnings.items);
        }
        const trimmed = std.mem.trim(u8, vr.stdout, " \t\r\n");
        if (trimmed.len == 0) {
            return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "VERIFY_FAILED", "staged binary printed empty --version output; keeping existing binary", false, "reinstall with install.sh", warnings.items);
        }
        break :blk a.dupe(u8, trimmed) catch return .general_error;
    };
    defer a.free(verified_ver_owned);

    Dir.renameAbsolute(stage_bin, target_bin, env.io) catch {
        return json_mod.emitErrorWithOp(env.stdout, env.stderr, env.json, .general_error, t_cmd, null, false, "INTERNAL_ERROR", "failed to replace metafs binary atomically", false, "check install directory permissions", warnings.items);
    };
    bin_renamed = true;

    var synced: std.ArrayList([]const u8) = .empty;
    defer synced.deinit(a);
    synced.append(a, "binary") catch {};

    if (!args.binary_only) {
        syncSkillAndPlugins(a, env.io, env.environ_map, pkg_dir, &synced, &warnings);
    }

    var final_effects: core.EffectsBuilder = .empty;
    defer final_effects.deinit(a);
    final_effects.addFacet(a, .runtime) catch {};
    final_effects.addRuntimePath(a, target_bin) catch {};

    const data: UpdateData = .{
        .current_version = core.app_version,
        .target_version = target_ver_owned,
        .target_triple = target_triple,
        .base_url = base_url,
        .install_path = target_bin,
        .update_available = update_available,
        .updated = true,
        .already_latest = false,
        .binary_only = args.binary_only,
        .sha256 = &actual_sha,
        .verified_version = verified_ver_owned,
        .synced_components = synced.items,
    };
    if (env.json) {
        return json_mod.emitSuccess(env.stdout, true, t_cmd, null, false, data, final_effects.build(), warnings.items);
    }
    env.stdout.print("updated {s} -> {s} ({s})\n", .{ core.app_version, target_ver_owned, target_bin }) catch return .general_error;
    env.stdout.print("verified: {s}\n", .{verified_ver_owned}) catch return .general_error;
    env.stdout.print("synced:", .{}) catch return .general_error;
    for (synced.items) |comp| env.stdout.print(" {s}", .{comp}) catch return .general_error;
    env.stdout.print("\n", .{}) catch return .general_error;
    for (warnings.items) |w| env.stderr.print("warning: {s}\n", .{w}) catch {};
    return .ok;
}

test "normalizeVersion and compareSemver handle release and edge cases" {
    try std.testing.expectEqualStrings("1.1.6", normalizeVersion("1.1.6").?);
    try std.testing.expectEqualStrings("1.1.6", normalizeVersion("v1.1.6\n").?);
    try std.testing.expect(normalizeVersion("") == null);
    try std.testing.expect(normalizeVersion("v") == null);
    try std.testing.expect(normalizeVersion("../1.0.0") == null);
    try std.testing.expect(normalizeVersion(".1.0.0") == null);
    try std.testing.expect(normalizeVersion("1.0.0/extra") == null);

    try std.testing.expectEqual(std.math.Order.gt, compareSemver("1.1.7", "1.1.6").?);
    try std.testing.expectEqual(std.math.Order.gt, compareSemver("1.10.0", "1.2.9").?);
    try std.testing.expectEqual(std.math.Order.lt, compareSemver("1.1.6", "1.1.7").?);
    try std.testing.expectEqual(std.math.Order.eq, compareSemver("1.1.6", "v1.1.6+build.1").?);
    try std.testing.expectEqual(std.math.Order.gt, compareSemver("1.2.0", "1.2.0-rc.1").?);
    try std.testing.expect(compareSemver("nightly", "1.1.6") == null);
}

test "extractExpectedSha256 enforces strict single valid digest" {
    const valid = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const upper = "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF";
    {
        const sums = upper ++ "  *metafs-1.1.6-aarch64-macos.tar.gz\r\n";
        const got = try extractExpectedSha256(sums, "metafs-1.1.6-aarch64-macos.tar.gz");
        try std.testing.expectEqualStrings(valid, &got);
    }
    try std.testing.expectError(error.MissingChecksum, extractExpectedSha256(valid ++ "  other.tar.gz\n", "metafs-1.1.6-aarch64-macos.tar.gz"));
    try std.testing.expectError(error.DuplicateChecksum, extractExpectedSha256(
        valid ++ "  a.tar.gz\n" ++ valid ++ "  a.tar.gz\n",
        "a.tar.gz",
    ));
    try std.testing.expectError(error.InvalidChecksum, extractExpectedSha256("abcd  a.tar.gz\n", "a.tar.gz"));
    try std.testing.expectError(error.InvalidChecksum, extractExpectedSha256(
        "zzzz456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  a.tar.gz\n",
        "a.tar.gz",
    ));
    try std.testing.expectError(error.InvalidChecksum, extractExpectedSha256(
        valid ++ "  a.tar.gz  extra\n",
        "a.tar.gz",
    ));
}

test "computeFileSha256Hex matches SHA-256 vector for abc" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const fpath = try Dir.path.join(gpa, &.{ tmp_abs, "abc.bin" });
    defer gpa.free(fpath);
    try Dir.cwd().writeFile(io, .{ .sub_path = fpath, .data = "abc" });
    const got = try computeFileSha256Hex(io, fpath);
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &got);
}

test "copyTreeRecursive allows safe intra-tree relative symlinks and rejects absolute, .., and chained symlink escapes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    // 1. Valid intra-tree relative symlinks (sibling, parent within tree, deep within tree).
    {
        const src = try Dir.path.join(gpa, &.{ root, "valid_src" });
        defer gpa.free(src);
        const dst = try Dir.path.join(gpa, &.{ root, "valid_dst" });
        defer gpa.free(dst);
        const sub_ab = try Dir.path.join(gpa, &.{ src, "a", "b" });
        defer gpa.free(sub_ab);
        try Dir.cwd().createDirPath(io, sub_ab);

        const f_root = try Dir.path.join(gpa, &.{ src, "root.txt" });
        defer gpa.free(f_root);
        try Dir.cwd().writeFile(io, .{ .sub_path = f_root, .data = "ok\n" });

        const s_same = try Dir.path.join(gpa, &.{ src, "same_link" });
        defer gpa.free(s_same);
        try Dir.cwd().symLink(io, "root.txt", s_same, .{});

        const s_nested = try Dir.path.join(gpa, &.{ sub_ab, "up_to_root" });
        defer gpa.free(s_nested);
        try Dir.cwd().symLink(io, "../../root.txt", s_nested, .{});

        try copyTreeRecursive(gpa, io, src, dst);

        const copied_link = try Dir.path.join(gpa, &.{ dst, "a", "b", "up_to_root" });
        defer gpa.free(copied_link);
        var lbuf: [Dir.max_path_bytes]u8 = undefined;
        const ln = try Dir.cwd().readLink(io, copied_link, &lbuf);
        try std.testing.expectEqualStrings("../../root.txt", lbuf[0..ln]);
    }

    // 2. Root-level `../outside` escape rejected with error.SymlinkEscape.
    {
        const src = try Dir.path.join(gpa, &.{ root, "esc_root_src" });
        defer gpa.free(src);
        const dst = try Dir.path.join(gpa, &.{ root, "esc_root_dst" });
        defer gpa.free(dst);
        try Dir.cwd().createDirPath(io, src);
        const bad = try Dir.path.join(gpa, &.{ src, "escape" });
        defer gpa.free(bad);
        try Dir.cwd().symLink(io, "../outside", bad, .{});
        try std.testing.expectError(error.SymlinkEscape, copyTreeRecursive(gpa, io, src, dst));
    }

    // 3. Nested `a/../../outside` escape rejected with error.SymlinkEscape.
    {
        const src = try Dir.path.join(gpa, &.{ root, "esc_nested_src" });
        defer gpa.free(src);
        const dst = try Dir.path.join(gpa, &.{ root, "esc_nested_dst" });
        defer gpa.free(dst);
        const sub_a = try Dir.path.join(gpa, &.{ src, "a" });
        defer gpa.free(sub_a);
        try Dir.cwd().createDirPath(io, sub_a);
        const bad = try Dir.path.join(gpa, &.{ sub_a, "escape" });
        defer gpa.free(bad);
        try Dir.cwd().symLink(io, "../../outside", bad, .{});
        try std.testing.expectError(error.SymlinkEscape, copyTreeRecursive(gpa, io, src, dst));
    }

    // 4. Absolute symlink target `/etc/passwd` rejected with error.SymlinkEscape and atomicSwapDir preserves existing target.
    {
        const src = try Dir.path.join(gpa, &.{ root, "esc_abs_src" });
        defer gpa.free(src);
        const live = try Dir.path.join(gpa, &.{ root, "live_plugin" });
        defer gpa.free(live);
        try Dir.cwd().createDirPath(io, src);
        try Dir.cwd().createDirPath(io, live);
        const keep_f = try Dir.path.join(gpa, &.{ live, "keep.txt" });
        defer gpa.free(keep_f);
        try Dir.cwd().writeFile(io, .{ .sub_path = keep_f, .data = "untouched" });

        const bad = try Dir.path.join(gpa, &.{ src, "abs_link" });
        defer gpa.free(bad);
        try Dir.cwd().symLink(io, "/etc/passwd", bad, .{});
        try std.testing.expectError(error.SymlinkEscape, atomicSwapDir(gpa, io, src, live));

        const kept = try Dir.cwd().readFileAlloc(io, keep_f, gpa, .limited(64));
        defer gpa.free(kept);
        try std.testing.expectEqualStrings("untouched", kept);
    }

    // 5. Chained relative symlink bounce (`a/b/up -> ../..` + `a/b/evil -> up/../outside`) rejected with error.SymlinkEscape.
    {
        const src = try Dir.path.join(gpa, &.{ root, "esc_chain_src" });
        defer gpa.free(src);
        const dst = try Dir.path.join(gpa, &.{ root, "esc_chain_dst" });
        defer gpa.free(dst);
        const sub_ab = try Dir.path.join(gpa, &.{ src, "a", "b" });
        defer gpa.free(sub_ab);
        try Dir.cwd().createDirPath(io, sub_ab);
        const up = try Dir.path.join(gpa, &.{ sub_ab, "up" });
        defer gpa.free(up);
        try Dir.cwd().symLink(io, "../..", up, .{});
        const evil = try Dir.path.join(gpa, &.{ sub_ab, "evil" });
        defer gpa.free(evil);
        try Dir.cwd().symLink(io, "up/../outside", evil, .{});
        try std.testing.expectError(error.SymlinkEscape, copyTreeRecursive(gpa, io, src, dst));
    }

    // 6. `./`, trailing slashes, intra-tree chained `deep -> a/b/c` + `link -> deep/../../a/ok.txt`,
    //    and non-existent forward symlink targets inside the same archive are allowed; dot-only `"."`/`"./"` rejected;
    //    and `syncSkillAndPlugins` ignores symlinked `skills` / `plugins` directories outside `pkg_dir`.
    {
        const src = try Dir.path.join(gpa, &.{ root, "edge_valid_src" });
        defer gpa.free(src);
        const dst = try Dir.path.join(gpa, &.{ root, "edge_valid_dst" });
        defer gpa.free(dst);
        const sub_abc = try Dir.path.join(gpa, &.{ src, "a", "b", "c" });
        defer gpa.free(sub_abc);
        const late_dir = try Dir.path.join(gpa, &.{ src, "zz_late" });
        defer gpa.free(late_dir);
        try Dir.cwd().createDirPath(io, sub_abc);
        try Dir.cwd().createDirPath(io, late_dir);

        const ok_f = try Dir.path.join(gpa, &.{ src, "a", "ok.txt" });
        defer gpa.free(ok_f);
        try Dir.cwd().writeFile(io, .{ .sub_path = ok_f, .data = "ok\n" });
        const late_f = try Dir.path.join(gpa, &.{ late_dir, "future.txt" });
        defer gpa.free(late_f);
        try Dir.cwd().writeFile(io, .{ .sub_path = late_f, .data = "future\n" });

        const deep_link = try Dir.path.join(gpa, &.{ src, "deep" });
        defer gpa.free(deep_link);
        try Dir.cwd().symLink(io, "./a/b/c/", deep_link, .{});

        const bounce_ok = try Dir.path.join(gpa, &.{ src, "bounce_ok" });
        defer gpa.free(bounce_ok);
        try Dir.cwd().symLink(io, "./deep/../../ok.txt", bounce_ok, .{});

        const fwd_link = try Dir.path.join(gpa, &.{ src, "00_forward" });
        defer gpa.free(fwd_link);
        try Dir.cwd().symLink(io, "zz_late/nonexistent_forward_target", fwd_link, .{});

        try copyTreeRecursive(gpa, io, src, dst);

        const dot_src = try Dir.path.join(gpa, &.{ root, "dot_only_src" });
        defer gpa.free(dot_src);
        const dot_dst = try Dir.path.join(gpa, &.{ root, "dot_only_dst" });
        defer gpa.free(dot_dst);
        try Dir.cwd().createDirPath(io, dot_src);
        const self_dot = try Dir.path.join(gpa, &.{ dot_src, "self" });
        defer gpa.free(self_dot);
        try Dir.cwd().symLink(io, "./", self_dot, .{});
        try std.testing.expectError(error.SymlinkEscape, copyTreeRecursive(gpa, io, dot_src, dot_dst));

        const outside_skills = try Dir.path.join(gpa, &.{ root, "outside_skills", "metafs" });
        defer gpa.free(outside_skills);
        try Dir.cwd().createDirPath(io, outside_skills);
        const evil_skill = try Dir.path.join(gpa, &.{ outside_skills, "SKILL.md" });
        defer gpa.free(evil_skill);
        try Dir.cwd().writeFile(io, .{ .sub_path = evil_skill, .data = "pwned\n" });

        const pkg_sym = try Dir.path.join(gpa, &.{ root, "pkg_sym" });
        defer gpa.free(pkg_sym);
        try Dir.cwd().createDirPath(io, pkg_sym);
        const sym_skills = try Dir.path.join(gpa, &.{ pkg_sym, "skills" });
        defer gpa.free(sym_skills);
        try Dir.cwd().symLink(io, Dir.path.dirname(outside_skills).?, sym_skills, .{});
        try std.testing.expect(!isRealDirSubpath(gpa, io, pkg_sym, "skills/metafs"));
    }

    // 7. Self-referential and cyclic symlink loops + chained hop to absolute target reject with
    //    error.SymlinkEscape without double-freeing `stack` entries under `std.testing.allocator`.
    {
        const loop_src = try Dir.path.join(gpa, &.{ root, "loop_self_src" });
        defer gpa.free(loop_src);
        const loop_dst = try Dir.path.join(gpa, &.{ root, "loop_self_dst" });
        defer gpa.free(loop_dst);
        try Dir.cwd().createDirPath(io, loop_src);
        const self_link = try Dir.path.join(gpa, &.{ loop_src, "self_loop" });
        defer gpa.free(self_link);
        try Dir.cwd().symLink(io, "self_loop", self_link, .{});
        try std.testing.expectError(error.SymlinkEscape, copyTreeRecursive(gpa, io, loop_src, loop_dst));

        const cyc_src = try Dir.path.join(gpa, &.{ root, "loop_cycle_src" });
        defer gpa.free(cyc_src);
        const cyc_dst = try Dir.path.join(gpa, &.{ root, "loop_cycle_dst" });
        defer gpa.free(cyc_dst);
        const cyc_sub = try Dir.path.join(gpa, &.{ cyc_src, "sub" });
        defer gpa.free(cyc_sub);
        try Dir.cwd().createDirPath(io, cyc_sub);
        const c1 = try Dir.path.join(gpa, &.{ cyc_sub, "c1" });
        defer gpa.free(c1);
        const c2 = try Dir.path.join(gpa, &.{ cyc_sub, "c2" });
        defer gpa.free(c2);
        try Dir.cwd().symLink(io, "c2", c1, .{});
        try Dir.cwd().symLink(io, "c1", c2, .{});
        try std.testing.expectError(error.SymlinkEscape, copyTreeRecursive(gpa, io, cyc_src, cyc_dst));

        const hop_abs_src = try Dir.path.join(gpa, &.{ root, "hop_abs_src" });
        defer gpa.free(hop_abs_src);
        const hop_abs_dst = try Dir.path.join(gpa, &.{ root, "hop_abs_dst" });
        defer gpa.free(hop_abs_dst);
        try Dir.cwd().createDirPath(io, hop_abs_src);
        const hop1 = try Dir.path.join(gpa, &.{ hop_abs_src, "hop1" });
        defer gpa.free(hop1);
        const hop2 = try Dir.path.join(gpa, &.{ hop_abs_src, "hop2" });
        defer gpa.free(hop2);
        try Dir.cwd().symLink(io, "hop2", hop1, .{});
        try Dir.cwd().symLink(io, "/etc/passwd", hop2, .{});
        try std.testing.expectError(error.SymlinkEscape, copyTreeRecursive(gpa, io, hop_abs_src, hop_abs_dst));
    }
}
