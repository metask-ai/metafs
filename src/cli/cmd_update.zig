//! Self-updater (`metafs update [--version <ver>] [--check] [--binary-only] [--dry-run] [--json]`).
//! Pure-Zig SHA-256-verified binary archive installer with zero remote shell execution and zero Git/repo requirement.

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
        .macos => if (builtin.cpu.arch == .aarch64) "aarch64-macos" else null,
        .linux => switch (builtin.cpu.arch) {
            .x86_64 => "x86_64-linux-musl",
            .aarch64 => "aarch64-linux-musl",
            else => null,
        },
        else => null,
    };
}

pub const normalizeVersion = args_mod.normalizeReleaseVersion;

const ParsedSemver = struct { major: u64, minor: u64, patch: u64, prerelease: []const u8 };

fn parseSemver(raw: []const u8) ?ParsedSemver {
    const ver = normalizeVersion(raw) orelse return null;
    const no_build = if (std.mem.indexOfScalar(u8, ver, '+')) |idx| ver[0..idx] else ver;
    const core_part, const pre_part = if (std.mem.indexOfScalar(u8, no_build, '-')) |idx| .{ no_build[0..idx], no_build[idx + 1 ..] } else .{ no_build, "" };

    var it = std.mem.splitScalar(u8, core_part, '.');
    const maj_s = it.next() orelse return null;
    const min_s = it.next() orelse return null;
    const pat_s = it.next() orelse return null;
    if (it.next() != null or maj_s.len == 0 or min_s.len == 0 or pat_s.len == 0) return null;

    return .{
        .major = std.fmt.parseInt(u64, maj_s, 10) catch return null,
        .minor = std.fmt.parseInt(u64, min_s, 10) catch return null,
        .patch = std.fmt.parseInt(u64, pat_s, 10) catch return null,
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
    return std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "file://");
}

fn stripTrailingSlashes(url: []const u8) []const u8 {
    var end = url.len;
    while (end > 0 and url[end - 1] == '/') {
        if (std.mem.eql(u8, url[0..end], "file:///") or std.mem.eql(u8, url[0..end], "https://") or std.mem.eql(u8, url[0..end], "http://")) break;
        end -= 1;
    }
    return url[0..end];
}

pub const ShaLookupError = error{ MissingChecksum, DuplicateChecksum, InvalidChecksum };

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
    return if (count == 0) error.MissingChecksum else out;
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

fn fetchToFile(allocator: std.mem.Allocator, io: Io, environ_map: *const std.process.Environ.Map, url: []const u8, dst_path: []const u8) !void {
    if (std.mem.startsWith(u8, url, "file://")) {
        try Dir.copyFile(Dir.cwd(), url["file://".len..], Dir.cwd(), dst_path, io, .{ .replace = true });
        return;
    }
    const curl_argv = [_][]const u8{ "curl", "-fsSL", "--connect-timeout", "10", "--max-time", "120", "-o", dst_path, "--", url };
    if (std.process.run(allocator, io, .{ .argv = &curl_argv, .environ_map = environ_map, .stdout_limit = .limited(4096), .stderr_limit = .limited(8192) })) |res| {
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        return if (res.term == .exited and res.term.exited == 0) {} else error.DownloadFailed;
    } else |err| if (err != error.FileNotFound) return error.DownloadFailed;

    const wget_argv = [_][]const u8{ "wget", "-q", "-T", "30", "-O", dst_path, "--", url };
    const res = std.process.run(allocator, io, .{ .argv = &wget_argv, .environ_map = environ_map, .stdout_limit = .limited(4096), .stderr_limit = .limited(8192) }) catch return error.DownloadFailed;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.DownloadFailed;
}

fn fetchText(allocator: std.mem.Allocator, io: Io, environ_map: *const std.process.Environ.Map, url: []const u8, tmp_dir: []const u8, file_name: []const u8, max_bytes: usize) ![]u8 {
    const dst = try Dir.path.join(allocator, &.{ tmp_dir, file_name });
    defer allocator.free(dst);
    try fetchToFile(allocator, io, environ_map, url, dst);
    return Dir.cwd().readFileAlloc(io, dst, allocator, .limited(max_bytes));
}

const UpdateTmpDir = struct {
    canon_base: []u8,
    name: []u8,
    path: []u8,

    fn create(a: std.mem.Allocator, io: Io, environ_map: *const std.process.Environ.Map) !UpdateTmpDir {
        const tmp_raw = environ_map.get("TMPDIR") orelse "/tmp";
        const trimmed = if (tmp_raw.len > 1) std.mem.trimEnd(u8, tmp_raw, "/") else tmp_raw;
        const canon_base = commands.realPathOwned(a, io, trimmed) catch try a.dupe(u8, trimmed);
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
    const failDry = struct {
        fn call(e: commands.ExecEnv, ec: core.ExitCode, code: []const u8, msg: []const u8, retry: bool, hint: []const u8) core.ExitCode {
            return json_mod.emitErrorDry(e.stdout, e.stderr, e.json, ec, "update", e.dry_run, code, msg, retry, hint);
        }
    }.call;
    const failLive = struct {
        fn call(e: commands.ExecEnv, ec: core.ExitCode, code: []const u8, msg: []const u8, retry: bool, hint: []const u8, warns: []const []const u8) core.ExitCode {
            return json_mod.emitErrorWithOp(e.stdout, e.stderr, e.json, ec, "update", null, false, code, msg, retry, hint, warns);
        }
    }.call;

    const target_triple = detectReleaseTarget() orelse
        return failDry(env, .usage_or_config, "UNSUPPORTED_PLATFORM", "prebuilt MetaFS binaries are only published for aarch64-macos, x86_64-linux-musl, and aarch64-linux-musl", false, "build from source with Zig 0.16.0");

    const base_url = stripTrailingSlashes(env.environ_map.get("METAFS_BASE_URL") orelse default_base_url);
    if (!isValidBaseUrl(base_url)) return failDry(env, .usage_or_config, "INVALID_CONFIG", "METAFS_BASE_URL must start with https://, http://, or file://", false, "unset METAFS_BASE_URL or pass a valid https:// / http:// / file:// URL");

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
        const self_exe = std.process.executablePathAlloc(env.io, a) catch
            return failDry(env, .general_error, "INTERNAL_ERROR", "failed to resolve running metafs executable path", false, "set METAFS_INSTALL_DIR explicitly");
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

    const is_gh = std.mem.endsWith(u8, base_url, "/releases");
    const target_ver_owned: []u8 = if (args.version) |raw_ver| blk: {
        const norm = normalizeVersion(raw_ver) orelse return failDry(env, .usage_or_config, "INVALID_ARGUMENT", "invalid --version value", false, "pass a version like 1.1.6 or v1.1.6");
        break :blk a.dupe(u8, norm) catch return .general_error;
    } else blk: {
        tmp_opt = UpdateTmpDir.create(a, env.io, env.environ_map) catch return failDry(env, .general_error, "INTERNAL_ERROR", "failed to create temporary update directory", true, "check TMPDIR permissions and disk space");
        const ver_url = std.fmt.allocPrint(a, "{s}/latest/{s}VERSION", .{ base_url, if (is_gh) "download/" else "" }) catch return .general_error;
        defer a.free(ver_url);
        const raw_bytes = fetchText(a, env.io, env.environ_map, ver_url, tmp_opt.?.path, "VERSION", max_version_bytes) catch
            return failDry(env, .general_error, "DOWNLOAD_FAILED", "failed to fetch latest version metadata", true, "check network access or METAFS_BASE_URL");
        defer a.free(raw_bytes);
        const norm = normalizeVersion(raw_bytes) orelse return failDry(env, .general_error, "INVALID_VERSION", "remote VERSION file did not contain a valid version", false, "pass --version explicitly or check METAFS_BASE_URL");
        break :blk a.dupe(u8, norm) catch return .general_error;
    };
    defer a.free(target_ver_owned);

    const update_available: bool = if (args.version == null)
        (if (compareSemver(target_ver_owned, core.app_version)) |ord| ord == .gt else !std.mem.eql(u8, target_ver_owned, core.app_version))
    else
        !std.mem.eql(u8, target_ver_owned, core.app_version);
    const already_latest = (args.version == null and !update_available);

    var effects: core.EffectsBuilder = .empty;
    defer effects.deinit(a);
    effects.addFacet(a, .runtime) catch {};
    effects.addRuntimePath(a, install_path) catch {};

    if (is_dev_build) {
        if (args.check or env.dry_run or already_latest) {
            if (a.dupe(u8, "running from zig-out/bin/metafs; set METAFS_INSTALL_DIR to install elsewhere") catch null) |w| warnings.append(a, w) catch a.free(w);
        } else {
            return failDry(env, .state_conflict, "DEV_BUILD_SELF_UPDATE", "refusing to overwrite development build at zig-out/bin/metafs", false, "set METAFS_INSTALL_DIR=$HOME/.local/bin or run install.sh instead of self-updating zig-out/bin/metafs");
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
        if (env.json) return json_mod.emitSuccess(env.stdout, true, "update", null, env.dry_run, data, if (args.check) null else effects.build(), warnings.items);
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
        tmp_opt = UpdateTmpDir.create(a, env.io, env.environ_map) catch return failLive(env, .general_error, "INTERNAL_ERROR", "failed to create temporary update directory", true, "check TMPDIR permissions and disk space", warnings.items);
    }
    const tmp_dir = tmp_opt.?.path;

    const pkg_name = std.fmt.allocPrint(a, "metafs-{s}-{s}", .{ target_ver_owned, target_triple }) catch return .general_error;
    defer a.free(pkg_name);
    const archive_name = std.fmt.allocPrint(a, "{s}.tar.gz", .{pkg_name}) catch return .general_error;
    defer a.free(archive_name);

    const url_mid: []const u8 = if (is_gh) "download/" else "";
    const sums_url = std.fmt.allocPrint(a, "{s}/{s}v{s}/SHA256SUMS.txt", .{ base_url, url_mid, target_ver_owned }) catch return .general_error;
    defer a.free(sums_url);
    const archive_url = std.fmt.allocPrint(a, "{s}/{s}v{s}/{s}", .{ base_url, url_mid, target_ver_owned, archive_name }) catch return .general_error;
    defer a.free(archive_url);

    const sums_bytes = fetchText(a, env.io, env.environ_map, sums_url, tmp_dir, "SHA256SUMS.txt", max_sums_bytes) catch
        return failLive(env, .general_error, "DOWNLOAD_FAILED", "failed to download SHA256SUMS.txt", true, "check network access, --version, or METAFS_BASE_URL", warnings.items);
    defer a.free(sums_bytes);

    const expected_sha = extractExpectedSha256(sums_bytes, archive_name) catch
        return failLive(env, .general_error, "INVALID_CHECKSUM", "SHA256SUMS.txt missing, duplicated, or malformed entry for target archive", false, "verify release assets at METAFS_BASE_URL", warnings.items);

    const archive_path = Dir.path.join(a, &.{ tmp_dir, archive_name }) catch return .general_error;
    defer a.free(archive_path);
    fetchToFile(a, env.io, env.environ_map, archive_url, archive_path) catch
        return failLive(env, .general_error, "DOWNLOAD_FAILED", "failed to download release archive", true, "check network access, --version, or METAFS_BASE_URL", warnings.items);

    const actual_sha = computeFileSha256Hex(env.io, archive_path) catch
        return failLive(env, .general_error, "INTERNAL_ERROR", "failed to compute SHA-256 digest of downloaded archive", true, "retry update", warnings.items);
    if (!std.mem.eql(u8, &actual_sha, &expected_sha)) {
        return failLive(env, .general_error, "CHECKSUM_MISMATCH", "downloaded archive SHA-256 mismatch; aborting before extraction", false, "retry or inspect METAFS_BASE_URL", warnings.items);
    }

    {
        const tar_res = std.process.run(a, env.io, .{ .argv = &.{ "tar", "-xzf", archive_path, "-C", tmp_dir }, .environ_map = env.environ_map, .stdout_limit = .limited(4096), .stderr_limit = .limited(8192) }) catch
            return failLive(env, .general_error, "EXTRACT_FAILED", "failed to invoke tar to extract release archive", false, "ensure tar is installed in PATH", warnings.items);
        defer a.free(tar_res.stdout);
        defer a.free(tar_res.stderr);
        if (tar_res.term != .exited or tar_res.term.exited != 0) return failLive(env, .general_error, "EXTRACT_FAILED", "tar failed to extract verified release archive", false, "retry update", warnings.items);
    }

    const pkg_dir = Dir.path.join(a, &.{ tmp_dir, pkg_name }) catch return .general_error;
    defer a.free(pkg_dir);
    const pkg_st = Dir.cwd().statFile(env.io, pkg_dir, .{ .follow_symlinks = false }) catch
        return failLive(env, .general_error, "INVALID_ARCHIVE", "release archive package root is missing", false, "check release package integrity", warnings.items);
    if (pkg_st.kind != .directory) return failLive(env, .general_error, "INVALID_ARCHIVE", "release archive package root is not a directory", false, "check release package integrity", warnings.items);

    const extracted_bin = Dir.path.join(a, &.{ pkg_dir, "metafs" }) catch return .general_error;
    defer a.free(extracted_bin);
    const bin_st = Dir.cwd().statFile(env.io, extracted_bin, .{ .follow_symlinks = false }) catch
        return failLive(env, .general_error, "INVALID_ARCHIVE", "release archive did not contain metafs binary", false, "check release package integrity", warnings.items);
    if (bin_st.kind != .file) return failLive(env, .general_error, "INVALID_ARCHIVE", "extracted metafs entry is not a regular file", false, "check release package integrity", warnings.items);

    Dir.cwd().createDirPath(env.io, install_dir) catch return failLive(env, .general_error, "INTERNAL_ERROR", "failed to create install directory", false, "check permissions or set METAFS_INSTALL_DIR", warnings.items);
    const canon_install_dir = commands.realPathOwned(a, env.io, install_dir) catch
        return failLive(env, .general_error, "INTERNAL_ERROR", "failed to resolve install directory", false, "check permissions or set METAFS_INSTALL_DIR", warnings.items);
    defer a.free(canon_install_dir);

    const target_bin = Dir.path.join(a, &.{ canon_install_dir, "metafs" }) catch return .general_error;
    defer a.free(target_bin);
    const stage_name = std.fmt.allocPrint(a, ".metafs.update.{d}.{d}", .{ commands.currentPid(), stage_counter.fetchAdd(1, .monotonic) }) catch return .general_error;
    defer a.free(stage_name);
    const stage_bin = Dir.path.join(a, &.{ canon_install_dir, stage_name }) catch return .general_error;
    defer a.free(stage_bin);

    var bin_renamed = false;
    defer if (!bin_renamed) Dir.cwd().deleteFile(env.io, stage_bin) catch {};

    Dir.copyFile(Dir.cwd(), extracted_bin, Dir.cwd(), stage_bin, env.io, .{ .replace = true, .permissions = .fromMode(0o755) }) catch
        return failLive(env, .general_error, "INTERNAL_ERROR", "failed to stage updated metafs binary", false, "check install directory permissions", warnings.items);

    const verified_ver_owned: []u8 = blk: {
        const vr = std.process.run(a, env.io, .{ .argv = &.{ stage_bin, "--version" }, .environ_map = env.environ_map, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096) }) catch
            return failLive(env, .general_error, "VERIFY_FAILED", "staged binary failed to execute --version; keeping existing binary", false, "reinstall with install.sh", warnings.items);
        defer a.free(vr.stdout);
        defer a.free(vr.stderr);
        const trimmed = std.mem.trim(u8, vr.stdout, " \t\r\n");
        if (vr.term != .exited or vr.term.exited != 0 or trimmed.len == 0) {
            return failLive(env, .general_error, "VERIFY_FAILED", "staged binary failed --version verification; keeping existing binary", false, "reinstall with install.sh", warnings.items);
        }
        break :blk a.dupe(u8, trimmed) catch return .general_error;
    };
    defer a.free(verified_ver_owned);

    Dir.renameAbsolute(stage_bin, target_bin, env.io) catch
        return failLive(env, .general_error, "INTERNAL_ERROR", "failed to replace metafs binary atomically", false, "check install directory permissions", warnings.items);
    bin_renamed = true;

    var final_effects: core.EffectsBuilder = .empty;
    defer final_effects.deinit(a);
    final_effects.addFacet(a, .runtime) catch {};
    final_effects.addRuntimePath(a, target_bin) catch {};

    const synced_components = [_][]const u8{"binary"};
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
        .synced_components = &synced_components,
    };
    if (env.json) return json_mod.emitSuccess(env.stdout, true, "update", null, false, data, final_effects.build(), warnings.items);
    env.stdout.print("updated {s} -> {s} ({s})\nverified: {s}\n", .{ core.app_version, target_ver_owned, target_bin, verified_ver_owned }) catch return .general_error;
    for (warnings.items) |w| env.stderr.print("warning: {s}\n", .{w}) catch {};
    return .ok;
}

test "normalizeVersion, compareSemver, extractExpectedSha256, and computeFileSha256Hex" {
    try std.testing.expectEqualStrings("1.1.6", normalizeVersion("v1.1.6\n").?);
    try std.testing.expect(normalizeVersion("../1.0.0") == null);
    try std.testing.expectEqual(std.math.Order.gt, compareSemver("1.10.0", "1.2.9").?);
    try std.testing.expectEqual(std.math.Order.eq, compareSemver("1.1.6", "v1.1.6+build.1").?);
    try std.testing.expectEqual(std.math.Order.gt, compareSemver("1.2.0", "1.2.0-rc.1").?);

    const valid = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const upper = "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF";
    const got = try extractExpectedSha256(upper ++ "  *metafs-1.1.6-aarch64-macos.tar.gz\r\n", "metafs-1.1.6-aarch64-macos.tar.gz");
    try std.testing.expectEqualStrings(valid, &got);
    try std.testing.expectError(error.MissingChecksum, extractExpectedSha256(valid ++ "  other.tar.gz\n", "a.tar.gz"));
    try std.testing.expectError(error.DuplicateChecksum, extractExpectedSha256(valid ++ "  a.tar.gz\n" ++ valid ++ "  a.tar.gz\n", "a.tar.gz"));
    try std.testing.expectError(error.InvalidChecksum, extractExpectedSha256(valid ++ "  a.tar.gz extra\n", "a.tar.gz"));

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const fpath = try Dir.path.join(gpa, &.{ tmp_abs, "abc.bin" });
    defer gpa.free(fpath);
    try Dir.cwd().writeFile(io, .{ .sub_path = fpath, .data = "abc" });
    const abc_sha = try computeFileSha256Hex(io, fpath);
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &abc_sha);
}

test "cmdUpdate check, dry-run, SHA-256 verified binary install, already-latest, and checksum tamper rejection" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const target_triple = detectReleaseTarget() orelse return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const cdn = try Dir.path.join(gpa, &.{ root, "cdn" });
    defer gpa.free(cdn);
    const ver_dir = try Dir.path.join(gpa, &.{ cdn, "latest" });
    defer gpa.free(ver_dir);
    const rel_dir = try Dir.path.join(gpa, &.{ cdn, "v9.9.9" });
    defer gpa.free(rel_dir);
    const stage_root = try Dir.path.join(gpa, &.{ root, "stage" });
    defer gpa.free(stage_root);
    const pkg_name = try std.fmt.allocPrint(gpa, "metafs-9.9.9-{s}", .{target_triple});
    defer gpa.free(pkg_name);
    const pkg_dir = try Dir.path.join(gpa, &.{ stage_root, pkg_name });
    defer gpa.free(pkg_dir);
    const bin_dir = try Dir.path.join(gpa, &.{ root, "bin" });
    defer gpa.free(bin_dir);
    try Dir.cwd().createDirPath(io, ver_dir);
    try Dir.cwd().createDirPath(io, rel_dir);
    try Dir.cwd().createDirPath(io, pkg_dir);

    const ver_file = try Dir.path.join(gpa, &.{ ver_dir, "VERSION" });
    defer gpa.free(ver_file);
    try Dir.cwd().writeFile(io, .{ .sub_path = ver_file, .data = "9.9.9\n" });
    const fake_bin = try Dir.path.join(gpa, &.{ pkg_dir, "metafs" });
    defer gpa.free(fake_bin);
    try Dir.cwd().writeFile(io, .{ .sub_path = fake_bin, .data = "#!/bin/sh\necho 'metafs 9.9.9 (test)'\n" });
    const fake_bin_z = try gpa.dupeZ(u8, fake_bin);
    defer gpa.free(fake_bin_z);
    _ = std.c.chmod(fake_bin_z.ptr, 0o755);

    var emap = std.process.Environ.Map.init(gpa);
    defer emap.deinit();
    try emap.put("PATH", "/usr/bin:/bin");
    try emap.put("TMPDIR", root);
    const base_url = try std.fmt.allocPrint(gpa, "file://{s}", .{cdn});
    defer gpa.free(base_url);
    try emap.put("METAFS_BASE_URL", base_url);
    try emap.put("METAFS_INSTALL_DIR", bin_dir);

    const archive_name = try std.fmt.allocPrint(gpa, "{s}.tar.gz", .{pkg_name});
    defer gpa.free(archive_name);
    const archive_abs = try Dir.path.join(gpa, &.{ rel_dir, archive_name });
    defer gpa.free(archive_abs);
    const tar_res = try std.process.run(gpa, io, .{ .argv = &.{ "tar", "-czf", archive_abs, "-C", stage_root, pkg_name }, .environ_map = &emap });
    defer gpa.free(tar_res.stdout);
    defer gpa.free(tar_res.stderr);
    try std.testing.expect(tar_res.term == .exited and tar_res.term.exited == 0);

    const digest = try computeFileSha256Hex(io, archive_abs);
    const sums_path = try Dir.path.join(gpa, &.{ rel_dir, "SHA256SUMS.txt" });
    defer gpa.free(sums_path);
    const sums_txt = try std.fmt.allocPrint(gpa, "{s}  {s}\n", .{ &digest, archive_name });
    defer gpa.free(sums_txt);
    try Dir.cwd().writeFile(io, .{ .sub_path = sums_path, .data = sums_txt });

    const runUpd = struct {
        fn call(a: std.mem.Allocator, io_arg: Io, em: *const std.process.Environ.Map, cwd: []const u8, dry: bool, uargs: args_mod.UpdateArgs) !struct { code: core.ExitCode, out: []u8 } {
            var aw: Io.Writer.Allocating = .init(a);
            errdefer aw.deinit();
            var ew: Io.Writer.Allocating = .init(a);
            defer ew.deinit();
            const c = cmdUpdate(.{ .allocator = a, .io = io_arg, .environ_map = em, .cwd = cwd, .stdout = &aw.writer, .stderr = &ew.writer, .json = true, .dry_run = dry }, uargs);
            return .{ .code = c, .out = try aw.toOwnedSlice() };
        }
    }.call;

    const installed_exe = try Dir.path.join(gpa, &.{ bin_dir, "metafs" });
    defer gpa.free(installed_exe);

    const r_chk = try runUpd(gpa, io, &emap, root, false, .{ .check = true });
    defer gpa.free(r_chk.out);
    try std.testing.expectEqual(core.ExitCode.ok, r_chk.code);
    try std.testing.expect(std.mem.indexOf(u8, r_chk.out, "\"update_available\":true") != null);
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, installed_exe, .{}));

    const r_dry = try runUpd(gpa, io, &emap, root, true, .{});
    defer gpa.free(r_dry.out);
    try std.testing.expectEqual(core.ExitCode.ok, r_dry.code);
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, installed_exe, .{}));

    const r_live = try runUpd(gpa, io, &emap, root, false, .{});
    defer gpa.free(r_live.out);
    try std.testing.expectEqual(core.ExitCode.ok, r_live.code);
    try std.testing.expect(std.mem.indexOf(u8, r_live.out, "\"updated\":true") != null);
    try std.testing.expect((try Dir.cwd().statFile(io, installed_exe, .{})).kind == .file);

    const cur_line = try std.fmt.allocPrint(gpa, "{s}\n", .{core.app_version});
    defer gpa.free(cur_line);
    try Dir.cwd().writeFile(io, .{ .sub_path = ver_file, .data = cur_line });
    const r_cur = try runUpd(gpa, io, &emap, root, false, .{});
    defer gpa.free(r_cur.out);
    try std.testing.expectEqual(core.ExitCode.ok, r_cur.code);
    try std.testing.expect(std.mem.indexOf(u8, r_cur.out, "\"already_latest\":true") != null);

    try Dir.cwd().writeFile(io, .{ .sub_path = archive_abs, .data = "tampered-archive-bytes" });
    const r_bad = try runUpd(gpa, io, &emap, root, false, .{ .version = "9.9.9" });
    defer gpa.free(r_bad.out);
    try std.testing.expectEqual(core.ExitCode.general_error, r_bad.code);
    try std.testing.expect(std.mem.indexOf(u8, r_bad.out, "CHECKSUM_MISMATCH") != null);
}
