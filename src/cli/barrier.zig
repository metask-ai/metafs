//! Two-layer Git barrier and ecosystem hygiene for `<repo>/.metafs/`
//! (`docs/RFC_LOCAL_STORAGE_AND_SLOTS.md` §2).
//!
//! - Layer 1: `<repo>/.metafs/.git/` (0755 dir, 0444 non-bare `HEAD` + `config`)
//!   shields `.metafs/` from host `git clean -fdx` and prevents `libgit2`/Cargo
//!   (which ignore `GIT_CEILING_DIRECTORIES` and skip invalid gitfiles) from
//!   either failing on a bare repo or escaping upward into host `.git`.
//!   Legacy wildcard `.metafs/.gitignore` (`*`) is removed so non-bare `.metafs/.git`
//!   never marks `nodes/<ws>/work/**` files as gitignored during Cargo packaging.
//! - Layer 2: `<ws_root>/.git` (0444 invalid gitfile) hard-aborts raw `git`
//!   inside `<ws_root>/<id>/work/**` with exit 128 (`invalid gitfile format`)
//!   so detached commands never pierce upward into host `.git`.

const std = @import("std");
const cow = @import("cow");

const Io = std.Io;
const Dir = Io.Dir;

pub const barrier_head_content: []const u8 = "ref: refs/heads/metafs-clean-shield\n";
pub const barrier_config_content: []const u8 = "[core]\n\trepositoryformatversion = 0\n\tbare = false\n";
pub const barrier_gitfile_content: []const u8 = "not a git repository (MetaFS barrier: use metafs exec)\n";
pub const exclude_line: []const u8 = "/.metafs/";
pub const cachedir_tag_content: []const u8 =
    "Signature: 8a477f597d28d172789f06886806bc55\n" ++
    "# This file is a cache directory tag created by MetaFS.\n";

fn writeReadOnlyFileIfNeeded(
    io: Io,
    path: []const u8,
    content: []const u8,
) !void {
    if (Dir.cwd().readFileAlloc(io, path, std.heap.page_allocator, .limited(4096))) |existing| {
        defer std.heap.page_allocator.free(existing);
        if (std.mem.eql(u8, existing, content)) {
            if (@hasDecl(std.c, "chmod")) {
                var zbuf: [Dir.max_path_bytes]u8 = undefined;
                if (std.fmt.bufPrintZ(&zbuf, "{s}", .{path})) |pz| {
                    _ = std.c.chmod(pz.ptr, 0o444);
                } else |_| {}
            }
            return;
        }
    } else |_| {}

    // Make writable before replacing if a stale/corrupted barrier file exists.
    if (@hasDecl(std.c, "chmod")) {
        var zbuf: [Dir.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrintZ(&zbuf, "{s}", .{path})) |pz| {
            _ = std.c.chmod(pz.ptr, 0o644);
        } else |_| {}
    }

    const file = try Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, content);

    if (@hasDecl(std.c, "chmod")) {
        var zbuf: [Dir.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrintZ(&zbuf, "{s}", .{path})) |pz| {
            _ = std.c.chmod(pz.ptr, 0o444);
        } else |_| {}
    }
}

fn writeFileIfMissing(io: Io, path: []const u8, content: []const u8) void {
    if (Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |_| {
        return;
    } else |_| {}
    const file = Dir.cwd().createFile(io, path, .{ .truncate = true }) catch return;
    defer file.close(io);
    file.writeStreamingAll(io, content) catch {};
}

/// Idempotently appends `/.metafs/` to `<common_git_dir>/info/exclude` (works for main repos and linked worktrees).
pub fn ensureInfoExclude(allocator: std.mem.Allocator, io: Io, common_git_dir: []const u8) !void {
    const info_dir = try Dir.path.join(allocator, &.{ common_git_dir, "info" });
    defer allocator.free(info_dir);
    try Dir.cwd().createDirPath(io, info_dir);

    const exclude_path = try Dir.path.join(allocator, &.{ info_dir, "exclude" });
    defer allocator.free(exclude_path);

    const existing = Dir.cwd().readFileAlloc(io, exclude_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, ""),
        else => return err,
    };
    defer allocator.free(existing);

    var it = std.mem.splitScalar(u8, existing, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.eql(u8, line, exclude_line) or std.mem.eql(u8, line, ".metafs/") or std.mem.eql(u8, line, ".metafs")) {
            return;
        }
    }

    const needs_nl = existing.len > 0 and existing[existing.len - 1] != '\n';
    const updated = if (needs_nl)
        try std.fmt.allocPrint(allocator, "{s}\n{s}\n", .{ existing, exclude_line })
    else
        try std.fmt.allocPrint(allocator, "{s}{s}\n", .{ existing, exclude_line });
    defer allocator.free(updated);

    const file = try Dir.cwd().createFile(io, exclude_path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, updated);
}

fn hasLegacyWildcardGitignore(allocator: std.mem.Allocator, io: Io, repo_store: []const u8) bool {
    const gitignore_path = Dir.path.join(allocator, &.{ repo_store, ".gitignore" }) catch return false;
    defer allocator.free(gitignore_path);
    const bytes = Dir.cwd().readFileAlloc(io, gitignore_path, allocator, .limited(4096)) catch return false;
    defer allocator.free(bytes);
    return std.mem.eql(u8, std.mem.trim(u8, bytes, " \t\r\n"), "*");
}

/// Installs/repairs the two-layer Git barrier and ecosystem hygiene markers under `<repo>/.metafs/`.
pub fn ensureLocalMetafsBarrierAndHygiene(
    allocator: std.mem.Allocator,
    io: Io,
    common_git_dir: []const u8,
    repo_store: []const u8,
    ws_root: []const u8,
) !void {
    try Dir.cwd().createDirPath(io, repo_store);
    try Dir.cwd().createDirPath(io, ws_root);

    // Layer 1: minimal non-bare dummy gitdir at `<repo_store>/.git/` (0755 dir, 0444 HEAD/config).
    const l1_dir = try Dir.path.join(allocator, &.{ repo_store, ".git" });
    defer allocator.free(l1_dir);
    const l1_objects = try Dir.path.join(allocator, &.{ l1_dir, "objects" });
    defer allocator.free(l1_objects);
    const l1_refs = try Dir.path.join(allocator, &.{ l1_dir, "refs" });
    defer allocator.free(l1_refs);
    try Dir.cwd().createDirPath(io, l1_objects);
    try Dir.cwd().createDirPath(io, l1_refs);

    const l1_head = try Dir.path.join(allocator, &.{ l1_dir, "HEAD" });
    defer allocator.free(l1_head);
    try writeReadOnlyFileIfNeeded(io, l1_head, barrier_head_content);

    const l1_config = try Dir.path.join(allocator, &.{ l1_dir, "config" });
    defer allocator.free(l1_config);
    try writeReadOnlyFileIfNeeded(io, l1_config, barrier_config_content);

    // Layer 2: invalid gitfile at `<ws_root>/.git` (hard-blocks raw `git` inside any `work/`).
    const l2_gitfile = try Dir.path.join(allocator, &.{ ws_root, ".git" });
    defer allocator.free(l2_gitfile);
    try writeReadOnlyFileIfNeeded(io, l2_gitfile, barrier_gitfile_content);

    // Ecosystem hygiene.
    try ensureInfoExclude(allocator, io, common_git_dir);

    // Remove legacy wildcard `.metafs/.gitignore` (`*`): with non-bare `.metafs/.git`,
    // libgit2/Cargo treats `.metafs/` as a worktree root and would mark all `work/**` ignored.
    // Host-side ignore is already guaranteed by `<common_git_dir>/info/exclude` (`/.metafs/`).
    if (hasLegacyWildcardGitignore(allocator, io, repo_store)) {
        const gitignore_path = try Dir.path.join(allocator, &.{ repo_store, ".gitignore" });
        defer allocator.free(gitignore_path);
        Dir.cwd().deleteFile(io, gitignore_path) catch {};
    }

    const spotlight_path = try Dir.path.join(allocator, &.{ repo_store, ".metadata_never_index" });
    defer allocator.free(spotlight_path);
    writeFileIfMissing(io, spotlight_path, "");

    const ws_spotlight_path = try Dir.path.join(allocator, &.{ ws_root, ".metadata_never_index" });
    defer allocator.free(ws_spotlight_path);
    writeFileIfMissing(io, ws_spotlight_path, "");

    const cachedir_path = try Dir.path.join(allocator, &.{ repo_store, "CACHEDIR.TAG" });
    defer allocator.free(cachedir_path);
    writeFileIfMissing(io, cachedir_path, cachedir_tag_content);

    cow.excludeFromTimeMachine(repo_store);
}

/// Checks whether the two-layer Git barrier and `<common_git_dir>/info/exclude` are intact.
pub fn verifyLocalMetafsBarrier(
    allocator: std.mem.Allocator,
    io: Io,
    common_git_dir: []const u8,
    repo_store: []const u8,
    ws_root: []const u8,
) bool {
    const l1_head = Dir.path.join(allocator, &.{ repo_store, ".git", "HEAD" }) catch return false;
    defer allocator.free(l1_head);
    const l1_cfg = Dir.path.join(allocator, &.{ repo_store, ".git", "config" }) catch return false;
    defer allocator.free(l1_cfg);
    const l2_file = Dir.path.join(allocator, &.{ ws_root, ".git" }) catch return false;
    defer allocator.free(l2_file);
    const excl = Dir.path.join(allocator, &.{ common_git_dir, "info", "exclude" }) catch return false;
    defer allocator.free(excl);

    const h = Dir.cwd().readFileAlloc(io, l1_head, allocator, .limited(256)) catch return false;
    defer allocator.free(h);
    if (!std.mem.eql(u8, h, barrier_head_content)) return false;

    const c = Dir.cwd().readFileAlloc(io, l1_cfg, allocator, .limited(256)) catch return false;
    defer allocator.free(c);
    if (!std.mem.eql(u8, c, barrier_config_content)) return false;

    if (hasLegacyWildcardGitignore(allocator, io, repo_store)) return false;

    const g = Dir.cwd().readFileAlloc(io, l2_file, allocator, .limited(256)) catch return false;
    defer allocator.free(g);
    if (!std.mem.eql(u8, g, barrier_gitfile_content)) return false;

    const ex = Dir.cwd().readFileAlloc(io, excl, allocator, .limited(1024 * 1024)) catch return false;
    defer allocator.free(ex);
    var it = std.mem.splitScalar(u8, ex, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.eql(u8, line, exclude_line) or std.mem.eql(u8, line, ".metafs/") or std.mem.eql(u8, line, ".metafs")) {
            return true;
        }
    }
    return false;
}
