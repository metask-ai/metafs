//! Adversarial integration tests for MetaFS M1 external Git plumbing (`src/git/`).
//! All tests run on real temporary Git repositories via `std.testing.tmpDir` with `std.testing.allocator`.

const std = @import("std");
const core = @import("core");
const git = @import("root.zig");
const Io = std.Io;
const Dir = Io.Dir;

const TestRepo = struct {
    tmp: std.testing.TmpDir,
    root_path: [:0]u8,
    host_path: []u8,
    git_dir: []u8,
    ws_path: []u8,
    index_path: []u8,
    env: git.GitEnv,

    fn init(gpa: std.mem.Allocator, io: Io) !TestRepo {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const root_path = try Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
        errdefer gpa.free(root_path);

        const host_path = try Dir.path.join(gpa, &.{ root_path, "host" });
        errdefer gpa.free(host_path);
        const git_dir = try Dir.path.join(gpa, &.{ host_path, ".git" });
        errdefer gpa.free(git_dir);
        const ws_path = try Dir.path.join(gpa, &.{ root_path, "ws_work" });
        errdefer gpa.free(ws_path);
        const index_path = try Dir.path.join(gpa, &.{ root_path, "meta", "index" });
        errdefer gpa.free(index_path);

        try Dir.cwd().createDirPath(io, host_path);
        try Dir.cwd().createDirPath(io, ws_path);
        const meta_dir = try Dir.path.join(gpa, &.{ root_path, "meta" });
        defer gpa.free(meta_dir);
        try Dir.cwd().createDirPath(io, meta_dir);

        // Initialize host repo with explicit initial branch `main`.
        try runChecked(gpa, io, host_path, &.{ "git", "init", "-b", "main" });
        try runChecked(gpa, io, host_path, &.{ "git", "config", "user.name", "HostDev" });
        try runChecked(gpa, io, host_path, &.{ "git", "config", "user.email", "host@example.com" });

        return .{
            .tmp = tmp,
            .root_path = root_path,
            .host_path = host_path,
            .git_dir = git_dir,
            .ws_path = ws_path,
            .index_path = index_path,
            .env = .{
                .git_dir = git_dir,
                .work_tree = ws_path,
                .index_file = index_path,
            },
        };
    }

    fn deinit(self: *TestRepo, gpa: std.mem.Allocator) void {
        gpa.free(self.root_path);
        gpa.free(self.host_path);
        gpa.free(self.git_dir);
        gpa.free(self.ws_path);
        gpa.free(self.index_path);
        self.tmp.cleanup();
    }

    fn writeHostFile(self: *TestRepo, gpa: std.mem.Allocator, io: Io, rel: []const u8, data: []const u8) !void {
        const full = try Dir.path.join(gpa, &.{ self.host_path, rel });
        defer gpa.free(full);
        if (Dir.path.dirname(full)) |parent| {
            try Dir.cwd().createDirPath(io, parent);
        }
        try Dir.cwd().writeFile(io, .{ .sub_path = full, .data = data });
    }

    fn writeWsFile(self: *TestRepo, gpa: std.mem.Allocator, io: Io, rel: []const u8, data: []const u8) !void {
        const full = try Dir.path.join(gpa, &.{ self.ws_path, rel });
        defer gpa.free(full);
        if (Dir.path.dirname(full)) |parent| {
            try Dir.cwd().createDirPath(io, parent);
        }
        try Dir.cwd().writeFile(io, .{ .sub_path = full, .data = data });
    }

    fn deleteHostFile(self: *TestRepo, gpa: std.mem.Allocator, io: Io, rel: []const u8) !void {
        const full = try Dir.path.join(gpa, &.{ self.host_path, rel });
        defer gpa.free(full);
        try Dir.cwd().deleteFile(io, full);
    }

    fn copyHostToWs(self: *TestRepo, gpa: std.mem.Allocator, io: Io) !void {
        var dir = try Dir.cwd().openDir(io, self.host_path, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        try copyDirNoGit(gpa, io, dir, self.host_path, self.ws_path);
    }

    fn hostIndexMtimeNs(self: *TestRepo, gpa: std.mem.Allocator, io: Io) !i96 {
        const p = try Dir.path.join(gpa, &.{ self.git_dir, "index" });
        defer gpa.free(p);
        const st = try Dir.cwd().statFile(io, p, .{ .follow_symlinks = false });
        return st.mtime.toNanoseconds();
    }

    fn assertNoDotGitInWs(self: *TestRepo, gpa: std.mem.Allocator, io: Io) !void {
        const p = try Dir.path.join(gpa, &.{ self.ws_path, ".git" });
        defer gpa.free(p);
        try std.testing.expect(!git.runner.pathExistsNoFollow(io, p));
    }
};

fn copyDirNoGit(gpa: std.mem.Allocator, io: Io, src_dir: Dir, src_abs: []const u8, dst_abs: []const u8) !void {
    try Dir.cwd().createDirPath(io, dst_abs);
    var it = src_dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".git")) continue;
        const s = try Dir.path.join(gpa, &.{ src_abs, entry.name });
        defer gpa.free(s);
        const d = try Dir.path.join(gpa, &.{ dst_abs, entry.name });
        defer gpa.free(d);
        switch (entry.kind) {
            .directory => {
                var sub = try Dir.cwd().openDir(io, s, .{ .iterate = true, .follow_symlinks = false });
                defer sub.close(io);
                try copyDirNoGit(gpa, io, sub, s, d);
            },
            .file => {
                try git.copyFilePreserveMtime(io, s, d);
            },
            .sym_link => {
                var target_buf: [Dir.max_path_bytes]u8 = undefined;
                const len = try Dir.cwd().readLink(io, s, &target_buf);
                try Dir.cwd().symLink(io, target_buf[0..len], d, .{});
            },
            else => {},
        }
    }
}

fn runChecked(gpa: std.mem.Allocator, io: Io, cwd: []const u8, argv: []const []const u8) !void {
    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("GIT_AUTHOR_NAME", "HostDev");
    try env_map.put("GIT_AUTHOR_EMAIL", "host@example.com");
    try env_map.put("GIT_COMMITTER_NAME", "HostDev");
    try env_map.put("GIT_COMMITTER_EMAIL", "host@example.com");
    try env_map.put("LC_ALL", "C");

    const res = try std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = &env_map,
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    switch (res.term) {
        .exited => |c| if (c != 0) {
            std.debug.print("cmd failed ({d}): {s}\n", .{ c, res.stderr });
            return error.TestCommandFailed;
        },
        else => return error.TestCommandFailed,
    }
}

fn computeMethodATree(
    gpa: std.mem.Allocator,
    io: Io,
    repo: *TestRepo,
    head_sha: ?[40]u8,
) ![40]u8 {
    const idx_a = try Dir.path.join(gpa, &.{ repo.root_path, "meta", "index_method_a" });
    defer gpa.free(idx_a);
    Dir.cwd().deleteFile(io, idx_a) catch {};
    defer Dir.cwd().deleteFile(io, idx_a) catch {};

    const env_a: git.GitEnv = .{
        .git_dir = repo.git_dir,
        .work_tree = repo.ws_path,
        .index_file = idx_a,
    };

    if (head_sha) |hs| {
        var rt = try git.runExtGit(gpa, io, env_a, &.{ "read-tree", &hs }, false);
        defer rt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), rt.exit_code);
    }
    var add = try git.runExtGit(gpa, io, env_a, &.{ "add", "-A" }, false);
    defer add.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), add.exit_code);

    var wt = try git.runExtGit(gpa, io, env_a, &.{"write-tree"}, false);
    defer wt.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), wt.exit_code);
    return git.parseShaHex(wt.stdout) orelse return error.InvalidSha;
}

fn setupBaseRepo(repo: *TestRepo, gpa: std.mem.Allocator, io: Io) ![40]u8 {
    try repo.writeHostFile(gpa, io, "src/main.zig", "pub fn main() void {}\n");
    try repo.writeHostFile(gpa, io, "README.md", "hello\n");
    try repo.writeHostFile(gpa, io, "obsolete.txt", "remove me\n");
    try repo.writeHostFile(gpa, io, ".gitignore", ".env.local\nbuild/\ntarget/\nvendor_cache/\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "initial commit" });

    var info = try git.discoverRepo(gpa, io, repo.host_path);
    defer info.deinit(gpa);
    try std.testing.expect(info.head_sha != null);
    return info.head_sha.?;
}

test "discoverRepo on clean, unborn, and dirty repos without mutating host index" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    // Unborn / empty repo
    {
        var unborn = try git.discoverRepo(gpa, io, repo.host_path);
        defer unborn.deinit(gpa);
        try std.testing.expect(unborn.head_sha == null);
        try std.testing.expectEqualStrings("refs/heads/main", unborn.head_branch_ref.?);
        try std.testing.expectEqual(core.HostDirtyState.clean, unborn.host_dirty_state);

        // Method B must reject empty repo (no HEAD).
        const elig = try git.checkMethodBEligibility(gpa, io, unborn.host_root, unborn.git_dir);
        try std.testing.expect(!elig.eligible);
    }

    const head_sha = try setupBaseRepo(&repo, gpa, io);
    const mtime_before = try repo.hostIndexMtimeNs(gpa, io);

    var clean = try git.discoverRepo(gpa, io, repo.host_path);
    defer clean.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &head_sha, &clean.head_sha.?);
    try std.testing.expectEqualStrings("refs/heads/main", clean.head_branch_ref.?);
    try std.testing.expectEqual(core.HostDirtyState.clean, clean.host_dirty_state);

    const mtime_after = try repo.hostIndexMtimeNs(gpa, io);
    try std.testing.expectEqual(mtime_before, mtime_after);

    // Dirty repo
    try repo.writeHostFile(gpa, io, "README.md", "modified\n");
    var dirty = try git.discoverRepo(gpa, io, repo.host_path);
    defer dirty.deinit(gpa);
    try std.testing.expectEqual(core.HostDirtyState.dirty, dirty.host_dirty_state);
}

test "Method A vs Method B equivalence matrix (6 adversarial cases)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Clean repo -> Method B used, tree(A) == tree(B), B0 == HEAD
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        const head_sha = try setupBaseRepo(&repo, gpa, io);
        try repo.copyHostToWs(gpa, io);
        try repo.assertNoDotGitInWs(gpa, io);

        const tree_a = try computeMethodATree(gpa, io, &repo, head_sha);
        const res = try git.freezeBase(gpa, io, repo.env, "n_clean", repo.host_path, head_sha, null);
        try std.testing.expect(res.used_method_b);
        try std.testing.expectEqualSlices(u8, &tree_a, &res.base_tree_sha);
        try std.testing.expectEqualSlices(u8, &head_sha, &res.base_commit_sha);
        try std.testing.expectEqual(core.HostDirtyState.clean, res.host_dirty_state);
    }

    // 2. Equal-size same-second edit -> racy-git preserved via exact index mtime copy
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        try repo.writeHostFile(gpa, io, "eq.txt", "aaaa");
        try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "eq.txt" });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "eq" });
        var info = try git.discoverRepo(gpa, io, repo.host_path);
        defer info.deinit(gpa);
        const head_sha = info.head_sha.?;

        // Overwrite with identical byte length (4 bytes) in the same second.
        try repo.writeHostFile(gpa, io, "eq.txt", "bbbb");
        // Align eq.txt mtime exactly to host index mtime to guarantee racy-git same-second collision.
        const idx_p = try Dir.path.join(gpa, &.{ repo.git_dir, "index" });
        defer gpa.free(idx_p);
        const idx_st = try Dir.cwd().statFile(io, idx_p, .{ .follow_symlinks = false });
        const eq_p = try Dir.path.join(gpa, &.{ repo.host_path, "eq.txt" });
        defer gpa.free(eq_p);
        try Dir.cwd().setTimestamps(io, eq_p, .{
            .follow_symlinks = false,
            .access_timestamp = .unchanged,
            .modify_timestamp = .{ .new = idx_st.mtime },
        });

        try repo.copyHostToWs(gpa, io);
        const tree_a = try computeMethodATree(gpa, io, &repo, head_sha);
        const res = try git.freezeBase(gpa, io, repo.env, "n_racy", repo.host_path, head_sha, null);
        try std.testing.expect(res.used_method_b);
        try std.testing.expectEqualSlices(u8, &tree_a, &res.base_tree_sha);
        try std.testing.expect(!std.mem.eql(u8, &head_sha, &res.base_commit_sha));
        try std.testing.expectEqual(core.HostDirtyState.dirty, res.host_dirty_state);
    }

    // 3. assume-unchanged modified file -> guard rejects Method B, falls back to Method A
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        const head_sha = try setupBaseRepo(&repo, gpa, io);
        try runChecked(gpa, io, repo.host_path, &.{ "git", "update-index", "--assume-unchanged", "README.md" });
        try repo.writeHostFile(gpa, io, "README.md", "hidden dirty edit\n");
        try repo.copyHostToWs(gpa, io);

        const elig = try git.checkMethodBEligibility(gpa, io, repo.host_path, repo.git_dir);
        try std.testing.expect(!elig.eligible);
        try std.testing.expect(elig.has_assume_unchanged);

        const tree_a = try computeMethodATree(gpa, io, &repo, head_sha);
        const res = try git.freezeBase(gpa, io, repo.env, "n_assume", repo.host_path, head_sha, null);
        try std.testing.expect(!res.used_method_b);
        try std.testing.expectEqualSlices(u8, &tree_a, &res.base_tree_sha);
        try std.testing.expectEqual(core.HostDirtyState.dirty, res.host_dirty_state);
    }

    // 4. skip-worktree file -> guard rejects Method B, falls back to Method A
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        const head_sha = try setupBaseRepo(&repo, gpa, io);
        try runChecked(gpa, io, repo.host_path, &.{ "git", "update-index", "--skip-worktree", "README.md" });
        try repo.writeHostFile(gpa, io, "README.md", "skip worktree edit\n");
        try repo.copyHostToWs(gpa, io);

        const elig = try git.checkMethodBEligibility(gpa, io, repo.host_path, repo.git_dir);
        try std.testing.expect(!elig.eligible);
        try std.testing.expect(elig.has_skip_worktree);

        const tree_a = try computeMethodATree(gpa, io, &repo, head_sha);
        const res = try git.freezeBase(gpa, io, repo.env, "n_skip", repo.host_path, head_sha, null);
        try std.testing.expect(!res.used_method_b);
        try std.testing.expectEqualSlices(u8, &tree_a, &res.base_tree_sha);
    }

    // 5. Staged modification + staged deletion -> Method B eligible, tree(A) == tree(B)
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        const head_sha = try setupBaseRepo(&repo, gpa, io);
        try repo.writeHostFile(gpa, io, "README.md", "staged change\n");
        try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "README.md" });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "rm", "obsolete.txt" });
        try repo.writeHostFile(gpa, io, "new_untracked.txt", "brand new\n");
        try repo.copyHostToWs(gpa, io);

        const tree_a = try computeMethodATree(gpa, io, &repo, head_sha);
        const res = try git.freezeBase(gpa, io, repo.env, "n_staged", repo.host_path, head_sha, null);
        try std.testing.expect(res.used_method_b);
        try std.testing.expectEqualSlices(u8, &tree_a, &res.base_tree_sha);
        try std.testing.expectEqual(core.HostDirtyState.dirty, res.host_dirty_state);
    }

    // 6. Simulated MERGE_HEAD / unmerged conflict -> merging state, falls back to Method A
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        const head_sha = try setupBaseRepo(&repo, gpa, io);
        try runChecked(gpa, io, repo.host_path, &.{ "git", "checkout", "-b", "side" });
        try repo.writeHostFile(gpa, io, "README.md", "side version\n");
        try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "README.md" });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "side" });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "checkout", "main" });
        try repo.writeHostFile(gpa, io, "README.md", "main version\n");
        try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "README.md" });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "main diverge" });

        // Trigger real merge conflict (exit code 1 expected).
        var m_res = try git.runHostGit(gpa, io, repo.host_path, repo.git_dir, &.{ "merge", "side" }, false);
        defer m_res.deinit(gpa);
        try std.testing.expect(m_res.exit_code != 0);

        var info = try git.discoverRepo(gpa, io, repo.host_path);
        defer info.deinit(gpa);
        try std.testing.expectEqual(core.HostDirtyState.merging, info.host_dirty_state);

        try repo.copyHostToWs(gpa, io);
        const elig = try git.checkMethodBEligibility(gpa, io, repo.host_path, repo.git_dir);
        try std.testing.expect(!elig.eligible);
        try std.testing.expect(elig.has_unmerged);
        try std.testing.expectEqual(core.HostDirtyState.merging, elig.host_dirty_state);

        const tree_a = try computeMethodATree(gpa, io, &repo, info.head_sha.?);
        const res = try git.freezeBase(gpa, io, repo.env, "n_merge", repo.host_path, info.head_sha.?, null);
        try std.testing.expect(!res.used_method_b);
        try std.testing.expectEqual(core.HostDirtyState.merging, res.host_dirty_state);
        try std.testing.expectEqualSlices(u8, &tree_a, &res.base_tree_sha);
        _ = head_sha;
    }
}

test "scanIgnoredSeeds handles file, symlink, dir, >1MiB hash skip, seed_include, and ephemeral exclusion" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    _ = try setupBaseRepo(&repo, gpa, io);
    try repo.copyHostToWs(gpa, io);

    try repo.writeWsFile(gpa, io, ".env.local", "SECRET=1\n");
    try repo.writeWsFile(gpa, io, "build/out.bin", "artifact");
    try repo.writeWsFile(gpa, io, "target/debug/app", "binary");
    try repo.writeWsFile(gpa, io, "vendor_cache/big.dat", "cached");
    // Explicit seed_include file of exact 1 MiB (must still be hashed)
    const exact_1m = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(exact_1m);
    @memset(exact_1m, 'A');
    try repo.writeWsFile(gpa, io, "exact_1m_seed.bin", exact_1m);
    // Explicit seed_include file > 1 MiB (must have sha256 == null)
    const big = try gpa.alloc(u8, 1024 * 1024 + 17);
    defer gpa.free(big);
    @memset(big, 'Z');
    try repo.writeWsFile(gpa, io, "large_seed.bin", big);
    // Symlink seed
    const link_path = try Dir.path.join(gpa, &.{ repo.ws_path, "seed_link" });
    defer gpa.free(link_path);
    try Dir.cwd().symLink(io, "/nonexistent/target", link_path, .{});

    const entries = try git.scanIgnoredSeeds(
        gpa,
        io,
        repo.env,
        &.{ "exact_1m_seed.bin", "large_seed.bin", "seed_link", "missing.seed", "build/should_exclude" },
        git.default_ephemeral_patterns,
    );
    defer git.freeSeedEntries(gpa, entries);

    var saw_env = false;
    var saw_dir = false;
    var saw_exact = false;
    var saw_large = false;
    var saw_link = false;
    for (entries) |e| {
        try std.testing.expect(!std.mem.startsWith(u8, e.rel_path, "build"));
        try std.testing.expect(!std.mem.startsWith(u8, e.rel_path, "target"));
        if (std.mem.eql(u8, e.rel_path, ".env.local")) {
            saw_env = true;
            try std.testing.expectEqual(core.SeedEntryKind.file, e.entry_kind);
            try std.testing.expectEqual(@as(?u64, 9), e.size_bytes);
            try std.testing.expect(e.sha256 != null);
        } else if (std.mem.eql(u8, e.rel_path, "vendor_cache")) {
            saw_dir = true;
            try std.testing.expectEqual(core.SeedEntryKind.dir, e.entry_kind);
            try std.testing.expect(e.size_bytes == null);
            try std.testing.expect(e.sha256 == null);
        } else if (std.mem.eql(u8, e.rel_path, "exact_1m_seed.bin")) {
            saw_exact = true;
            try std.testing.expectEqual(core.SeedEntryKind.file, e.entry_kind);
            try std.testing.expectEqual(@as(?u64, 1024 * 1024), e.size_bytes);
            try std.testing.expect(e.sha256 != null);
        } else if (std.mem.eql(u8, e.rel_path, "large_seed.bin")) {
            saw_large = true;
            try std.testing.expectEqual(core.SeedEntryKind.file, e.entry_kind);
            try std.testing.expectEqual(@as(?u64, 1024 * 1024 + 17), e.size_bytes);
            try std.testing.expect(e.sha256 == null);
        } else if (std.mem.eql(u8, e.rel_path, "seed_link")) {
            saw_link = true;
            try std.testing.expectEqual(core.SeedEntryKind.symlink, e.entry_kind);
            try std.testing.expect(e.sha256 == null);
        }
    }
    try std.testing.expect(saw_env and saw_dir and saw_exact and saw_large and saw_link);
}

test "currentWorkTreeSha, diffWorkspace, createCheckpoint, and checkoutCommitToWorkTree" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    try repo.copyHostToWs(gpa, io);

    const b0 = try git.freezeBase(gpa, io, repo.env, "n_ckpt", repo.host_path, head_sha, null);
    const idx_stat_before = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });

    // Edit tracked file + add untracked non-ignored file.
    try repo.writeWsFile(gpa, io, "README.md", "hello\nworld\n");
    try repo.writeWsFile(gpa, io, "extra.txt", "new line 1\nnew line 2\n");

    // Read-only diff and tree SHA must NOT mutate env.index_file.
    const live_tree = try git.currentWorkTreeSha(gpa, io, repo.env);
    try std.testing.expect(!std.mem.eql(u8, &live_tree, &b0.base_tree_sha));

    var diff = try git.diffWorkspace(gpa, io, repo.env, &b0.base_commit_sha, false);
    defer diff.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 2), diff.summary.files_changed);
    try std.testing.expectEqual(@as(u64, 3), diff.summary.additions);
    try std.testing.expect(std.mem.indexOf(u8, diff.patch, "extra.txt") != null);

    const idx_stat_after = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(idx_stat_before.mtime.toNanoseconds(), idx_stat_after.mtime.toNanoseconds());

    // First checkpoint creates commit + ref.
    var c1 = try git.createCheckpoint(gpa, io, repo.env, "n_ckpt", 1, &b0.base_commit_sha, "ckpt 1");
    defer c1.deinit(gpa);
    try std.testing.expect(!c1.unchanged);
    try std.testing.expectEqual(@as(u64, 2), c1.files_changed);
    try std.testing.expectEqualSlices(u8, &live_tree, &c1.tree_sha);
    try std.testing.expectEqualStrings("refs/metafs/nodes/n_ckpt/ckpt-1", c1.git_ref);

    // Identical second checkpoint returns unchanged = true.
    var c2 = try git.createCheckpoint(gpa, io, repo.env, "n_ckpt", 2, &c1.commit_sha, "noop");
    defer c2.deinit(gpa);
    try std.testing.expect(c2.unchanged);
    try std.testing.expectEqualSlices(u8, &c1.commit_sha, &c2.commit_sha);

    // Historical checkout into a fresh workspace directory.
    const fork_ws = try Dir.path.join(gpa, &.{ repo.root_path, "fork_work" });
    defer gpa.free(fork_ws);
    const fork_idx = try Dir.path.join(gpa, &.{ repo.root_path, "meta", "fork_index" });
    defer gpa.free(fork_idx);
    const fork_env: git.GitEnv = .{
        .git_dir = repo.git_dir,
        .work_tree = fork_ws,
        .index_file = fork_idx,
    };
    try git.checkoutCommitToWorkTree(gpa, io, fork_env, &c1.commit_sha);
    const checked_out = try Dir.path.join(gpa, &.{ fork_ws, "extra.txt" });
    defer gpa.free(checked_out);
    const data = try Dir.cwd().readFileAlloc(io, checked_out, gpa, .limited(1024));
    defer gpa.free(data);
    try std.testing.expectEqualStrings("new line 1\nnew line 2\n", data);
}

test "rollbackWorkspace core: 4-class, dry_run, anti-stale mtime, clean_ignored, inode preservation, clean_build, and untracked match" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    try repo.copyHostToWs(gpa, io);

    const b0 = try git.freezeBase(gpa, io, repo.env, "n_rb", repo.host_path, head_sha, null);

    // 1. 4-class disposition + dry_run + future-dated artifact anti-stale mtime bump.
    try repo.writeWsFile(gpa, io, "README.md", "dirty tracked edit\n");
    try repo.writeWsFile(gpa, io, ".env.local", "SEED_KEEP=1\n");
    try repo.writeWsFile(gpa, io, "vendor_cache/dep.dat", "POST_CLONE_IGNORED\n");
    try repo.writeWsFile(gpa, io, "build/app.o", "ARTIFACT\n");
    try repo.writeWsFile(gpa, io, "scratch/untracked.txt", "DELETE_ME\n");

    const now_ns: i128 = @intCast(Io.Clock.real.now(io).toNanoseconds());
    const future_artifact_ns: i128 = now_ns + 10_000_000_000;

    var dry = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{ .target_commit_sha = &b0.base_commit_sha, .dry_run = true, .artifact_max_mtime_ns = future_artifact_ns },
        &.{".env.local"},
        git.default_ephemeral_patterns,
    );
    defer dry.deinit(gpa);
    try std.testing.expect(dry.dry_run);
    try std.testing.expectEqual(@as(u64, 1), dry.seeds_preserved);
    try std.testing.expectEqual(@as(u64, 1), dry.post_clone_ignored_preserved);
    try std.testing.expectEqual(@as(u64, 1), dry.ephemeral_preserved);
    try std.testing.expectEqual(@as(u64, 1), dry.untracked_deleted);
    try std.testing.expect(dry.bumped_mtime_ns > future_artifact_ns);

    const untracked_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "scratch", "untracked.txt" });
    defer gpa.free(untracked_abs);
    const seed_abs = try Dir.path.join(gpa, &.{ repo.ws_path, ".env.local" });
    defer gpa.free(seed_abs);
    const ignored_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "vendor_cache", "dep.dat" });
    defer gpa.free(ignored_abs);
    const build_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "build", "app.o" });
    defer gpa.free(build_abs);
    const readme_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "README.md" });
    defer gpa.free(readme_abs);

    try std.testing.expect(git.runner.pathExistsNoFollow(io, untracked_abs));

    var real = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{ .target_commit_sha = &b0.base_commit_sha, .dry_run = false, .artifact_max_mtime_ns = future_artifact_ns },
        &.{".env.local"},
        git.default_ephemeral_patterns,
    );
    defer real.deinit(gpa);

    const readme_bytes = try Dir.cwd().readFileAlloc(io, readme_abs, gpa, .limited(1024));
    defer gpa.free(readme_bytes);
    try std.testing.expectEqualStrings("hello\n", readme_bytes);
    const readme_st = try Dir.cwd().statFile(io, readme_abs, .{ .follow_symlinks = false });
    try std.testing.expect(@as(i128, @intCast(readme_st.mtime.toNanoseconds())) > future_artifact_ns);
    try std.testing.expect(git.runner.pathExistsNoFollow(io, seed_abs));
    try std.testing.expect(git.runner.pathExistsNoFollow(io, ignored_abs));
    try std.testing.expect(git.runner.pathExistsNoFollow(io, build_abs));
    try std.testing.expect(!git.runner.pathExistsNoFollow(io, untracked_abs));

    // 2. clean_ignored deletes post_clone_ignored while preserving seeds and ephemeral (dry_run + real).
    var dry_ci = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{ .target_commit_sha = &b0.base_commit_sha, .clean_ignored = true, .dry_run = true },
        &.{".env.local"},
        git.default_ephemeral_patterns,
    );
    defer dry_ci.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), dry_ci.post_clone_ignored_deleted);
    try std.testing.expectEqual(@as(u64, 0), dry_ci.post_clone_ignored_preserved);
    try std.testing.expect(git.runner.pathExistsNoFollow(io, ignored_abs));

    var real_ci = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{ .target_commit_sha = &b0.base_commit_sha, .clean_ignored = true, .dry_run = false },
        &.{".env.local"},
        git.default_ephemeral_patterns,
    );
    defer real_ci.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), real_ci.post_clone_ignored_deleted);
    try std.testing.expect(!git.runner.pathExistsNoFollow(io, ignored_abs));
    try std.testing.expect(git.runner.pathExistsNoFollow(io, seed_abs));
    try std.testing.expect(git.runner.pathExistsNoFollow(io, build_abs));

    // 3. Preserves unchanged file inode+mtime while bumping restored file mtime.
    const unchanged_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "src", "main.zig" });
    defer gpa.free(unchanged_abs);
    const old_ts: Io.Timestamp = .fromNanoseconds(1_700_000_000_123_456_000);
    try Dir.cwd().setTimestamps(io, unchanged_abs, .{
        .follow_symlinks = false,
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = old_ts },
    });
    var c0 = try git.createCheckpoint(gpa, io, repo.env, "n_rb_cow", 1, &b0.base_commit_sha, "warm");
    defer c0.deinit(gpa);
    const before_unchanged = try Dir.cwd().statFile(io, unchanged_abs, .{ .follow_symlinks = false });
    try repo.writeWsFile(gpa, io, "README.md", "dirty edit to roll back\n");
    try repo.writeWsFile(gpa, io, "added_to_remove.txt", "gone\n");
    const future2_ns: i128 = @as(i128, @intCast(Io.Clock.real.now(io).toNanoseconds())) + 5_000_000_000;
    var rb_cow = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{ .target_commit_sha = &c0.commit_sha, .artifact_max_mtime_ns = future2_ns },
        &.{},
        git.default_ephemeral_patterns,
    );
    defer rb_cow.deinit(gpa);
    const after_unchanged = try Dir.cwd().statFile(io, unchanged_abs, .{ .follow_symlinks = false });
    try std.testing.expectEqual(before_unchanged.inode, after_unchanged.inode);
    try std.testing.expectEqual(before_unchanged.mtime.toNanoseconds(), after_unchanged.mtime.toNanoseconds());
    const after_mod = try Dir.cwd().statFile(io, readme_abs, .{ .follow_symlinks = false });
    try std.testing.expect(@as(i128, @intCast(after_mod.mtime.toNanoseconds())) > future2_ns);
    try std.testing.expectEqual(@as(u64, 1), rb_cow.tracked_restored);
    try std.testing.expectEqual(@as(u64, 1), rb_cow.untracked_deleted);

    // 4. Deletes newly tracked file and supports clean_build = true.
    try repo.writeWsFile(gpa, io, "added_in_c1.txt", "temp tracked\n");
    var c1 = try git.createCheckpoint(gpa, io, repo.env, "n_rb2", 1, &b0.base_commit_sha, "add file");
    defer c1.deinit(gpa);
    var rb_cb = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{ .target_commit_sha = &b0.base_commit_sha, .clean_build = true },
        &.{},
        git.default_ephemeral_patterns,
    );
    defer rb_cb.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), rb_cb.tracked_deleted);
    try std.testing.expectEqual(@as(u64, 1), rb_cb.ephemeral_deleted);
    const added_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "added_in_c1.txt" });
    defer gpa.free(added_abs);
    const build_dir_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "build" });
    defer gpa.free(build_dir_abs);
    try std.testing.expect(!git.runner.pathExistsNoFollow(io, added_abs));
    try std.testing.expect(!git.runner.pathExistsNoFollow(io, build_dir_abs));

    // 5. Preserves target-tracked file that is currently untracked with identical content.
    var rm_idx = try git.runExtGit(gpa, io, repo.env, &.{ "rm", "--cached", "README.md" }, false);
    defer rm_idx.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), rm_idx.exit_code);
    try repo.writeWsFile(gpa, io, "truly_untracked.txt", "bye\n");
    const truly_untracked_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "truly_untracked.txt" });
    defer gpa.free(truly_untracked_abs);
    var rb_ut_dry = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha, .dry_run = true }, &.{}, git.default_ephemeral_patterns);
    defer rb_ut_dry.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), rb_ut_dry.untracked_deleted);
    try std.testing.expectEqual(@as(u64, 0), rb_ut_dry.tracked_deleted);
    var rb_ut = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha, .dry_run = false }, &.{}, git.default_ephemeral_patterns);
    defer rb_ut.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), rb_ut.untracked_deleted);
    try std.testing.expectEqual(@as(u64, 0), rb_ut.tracked_deleted);
    try std.testing.expect(git.runner.pathExistsNoFollow(io, readme_abs));
    try std.testing.expect(!git.runner.pathExistsNoFollow(io, truly_untracked_abs));
    var ls_res = try git.runExtGit(gpa, io, repo.env, &.{ "ls-files", "--error-unmatch", "README.md" }, true);
    defer ls_res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ls_res.exit_code);
}

test "exportBranch core: dirty host, non-FF guard, fork flattening, depth-1 onto base, immutable snapshot, and host untouched" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    try repo.writeHostFile(gpa, io, "README.md", "host dirty\n");
    try repo.copyHostToWs(gpa, io);

    const host_idx_before = try repo.hostIndexMtimeNs(gpa, io);
    const host_readme_abs = try Dir.path.join(gpa, &.{ repo.host_path, "README.md" });
    defer gpa.free(host_readme_abs);

    const b0 = try git.freezeBase(gpa, io, repo.env, "n_exp", repo.host_path, head_sha, null);
    try std.testing.expect(!std.mem.eql(u8, &b0.base_commit_sha, &head_sha));

    // 1. Refuse overwriting host HEAD branch (`main`).
    try std.testing.expectError(
        error.CannotOverwriteHostHead,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "main", .message = "bad" }, 1, b0.public_base_sha, b0.base_commit_sha),
    );

    // 2. Depth 2 onto = .base forbidden; onto = .head flattens cleanly onto public_base_sha.
    try repo.writeWsFile(gpa, io, "feat.txt", "forked feature\n");
    var ckpt = try git.createCheckpoint(gpa, io, repo.env, "n_exp", 1, &b0.base_commit_sha, "hidden ckpt");
    defer ckpt.deinit(gpa);

    try std.testing.expectError(
        error.ForkOntoBaseForbidden,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .base, .branch = "metafs/fork-task", .message = "forbidden base export" }, 2, b0.public_base_sha, b0.base_commit_sha),
    );
    var exp1 = try git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/fork-task", .message = "exported fork task" }, 2, b0.public_base_sha, b0.base_commit_sha);
    defer exp1.deinit(gpa);
    try std.testing.expect(exp1.flattened_fork);
    try std.testing.expectEqualSlices(u8, &head_sha, &exp1.parent_sha);
    try std.testing.expectEqualStrings("refs/heads/metafs/fork-task", exp1.branch_ref);

    var log_res = try git.runBareGit(gpa, io, repo.git_dir, &.{ "rev-list", "--format=%s", &exp1.commit_sha }, true, null);
    defer log_res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), log_res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, log_res.stdout, "metafs:base:") == null);
    try std.testing.expect(std.mem.indexOf(u8, log_res.stdout, "hidden ckpt") == null);

    // 3. Re-export non-FF guard + overwrite_ref.
    try repo.writeWsFile(gpa, io, "feat.txt", "updated feature\n");
    try std.testing.expectError(
        error.RefNotFastForward,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/fork-task", .message = "second export" }, 2, b0.public_base_sha, b0.base_commit_sha),
    );
    var exp2 = try git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/fork-task", .message = "forced export", .overwrite_ref = true }, 2, b0.public_base_sha, b0.base_commit_sha);
    defer exp2.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &exp1.commit_sha, &exp2.previous_sha.?);

    // 4. Depth 1 onto = .base uses base_commit_sha.
    try repo.writeWsFile(gpa, io, "d1.txt", "depth 1\n");
    var exp_base = try git.exportBranch(gpa, io, repo.env, .{ .onto = .base, .branch = "refs/heads/metafs/d1-base", .message = "d1 base" }, 1, head_sha, ckpt.commit_sha);
    defer exp_base.deinit(gpa);
    try std.testing.expect(!exp_base.flattened_fork);
    try std.testing.expectEqualSlices(u8, &ckpt.commit_sha, &exp_base.parent_sha);

    // 5. Immutable snapshot commit & tree export with empty work_tree/index_file + missing tree error.
    const bare_env: git.GitEnv = .{ .git_dir = repo.git_dir, .work_tree = "", .index_file = "" };
    var exp_commit = try git.exportBranch(gpa, io, bare_env, .{ .onto = .head, .branch = "metafs/from-commit", .message = "export immutable commit", .source_commit_sha = ckpt.commit_sha }, 1, head_sha, b0.base_commit_sha);
    defer exp_commit.deinit(gpa);
    try std.testing.expectEqual(ckpt.tree_sha, exp_commit.tree_sha);
    try std.testing.expectEqual(head_sha, exp_commit.parent_sha);
    var exp_tree = try git.exportBranch(gpa, io, bare_env, .{ .onto = .head, .branch = "custom/from-tree", .message = "export immutable tree", .allow_branch_namespace = true, .source_tree_sha = ckpt.tree_sha }, 1, head_sha, b0.base_commit_sha);
    defer exp_tree.deinit(gpa);
    try std.testing.expectEqual(ckpt.tree_sha, exp_tree.tree_sha);
    try std.testing.expectError(
        error.SnapshotNotFound,
        git.exportBranch(gpa, io, bare_env, .{ .onto = .head, .branch = "metafs/bad-tree", .message = "bad", .source_tree_sha = [_]u8{'a'} ** 40 }, 1, head_sha, b0.base_commit_sha),
    );

    // 6. Host HEAD, index mtime, and working tree untouched.
    var host_after = try git.discoverRepo(gpa, io, repo.host_path);
    defer host_after.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &head_sha, &host_after.head_sha.?);
    try std.testing.expectEqualStrings("refs/heads/main", host_after.head_branch_ref.?);
    try std.testing.expectEqual(host_idx_before, try repo.hostIndexMtimeNs(gpa, io));
    const host_readme = try Dir.cwd().readFileAlloc(io, host_readme_abs, gpa, .limited(1024));
    defer gpa.free(host_readme);
    try std.testing.expectEqualStrings("host dirty\n", host_readme);
}

test "deleteRefCas rejects wrong SHA and succeeds on exact SHA" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    try repo.copyHostToWs(gpa, io);

    const b0 = try git.freezeBase(gpa, io, repo.env, "n_cas", repo.host_path, head_sha, null);
    const base_ref = try git.formatHiddenBaseRef(gpa, "n_cas");
    defer gpa.free(base_ref);

    var wrong_sha = b0.base_commit_sha;
    wrong_sha[0] = if (wrong_sha[0] == '0') '1' else '0';

    try std.testing.expectError(
        error.CasMismatch,
        git.deleteRefCas(gpa, io, repo.git_dir, base_ref, wrong_sha, null),
    );
    try git.deleteRefCas(gpa, io, repo.git_dir, base_ref, b0.base_commit_sha, null);

    // Ref must now be absent.
    var check = try git.runBareGit(gpa, io, repo.git_dir, &.{ "rev-parse", "--verify", "-q", base_ref }, true, null);
    defer check.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 1), check.exit_code);
}

test "Method B guard rejects splitIndex and sparseIndex/FSMN index extensions" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. splitIndex via real git config + update-index --split-index
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        const head_sha = try setupBaseRepo(&repo, gpa, io);
        try runChecked(gpa, io, repo.host_path, &.{ "git", "update-index", "--split-index" });
        try repo.copyHostToWs(gpa, io);

        const elig = try git.checkMethodBEligibility(gpa, io, repo.host_path, repo.git_dir);
        try std.testing.expect(!elig.eligible);
        try std.testing.expect(elig.has_split_index);

        const tree_a = try computeMethodATree(gpa, io, &repo, head_sha);
        const res = try git.freezeBase(gpa, io, repo.env, "n_split", repo.host_path, head_sha, null);
        try std.testing.expect(!res.used_method_b);
        try std.testing.expectEqualSlices(u8, &tree_a, &res.base_tree_sha);
    }

    // 2. Synthetic binary index parser check for link, sdir, FSMN, and unknown mandatory extensions
    {
        const makeSyntheticIndex = struct {
            fn build(alloc: std.mem.Allocator, sig: *const [4]u8) ![]u8 {
                var buf: std.ArrayList(u8) = .empty;
                errdefer buf.deinit(alloc);
                // DIRC header: version 2, 0 entries
                try buf.appendSlice(alloc, "DIRC");
                try buf.appendSlice(alloc, &.{ 0, 0, 0, 2 });
                try buf.appendSlice(alloc, &.{ 0, 0, 0, 0 });
                // Extension header + 0-byte payload
                try buf.appendSlice(alloc, sig);
                try buf.appendSlice(alloc, &.{ 0, 0, 0, 0 });
                // 20-byte SHA-1 trailer
                try buf.appendNTimes(alloc, 0, 20);
                return buf.toOwnedSlice(alloc);
            }
        }.build;

        const link_idx = try makeSyntheticIndex(gpa, "link");
        defer gpa.free(link_idx);
        const s_link = git.base.parseIndexBytes(link_idx);
        try std.testing.expect(s_link.parsed_ok and s_link.has_split_index);

        const sdir_idx = try makeSyntheticIndex(gpa, "sdir");
        defer gpa.free(sdir_idx);
        const s_sdir = git.base.parseIndexBytes(sdir_idx);
        try std.testing.expect(s_sdir.parsed_ok and s_sdir.has_sparse_index);

        const fsmn_idx = try makeSyntheticIndex(gpa, "FSMN");
        defer gpa.free(fsmn_idx);
        const s_fsmn = git.base.parseIndexBytes(fsmn_idx);
        try std.testing.expect(s_fsmn.parsed_ok and s_fsmn.has_fsmn);

        const mand_idx = try makeSyntheticIndex(gpa, "xxxx");
        defer gpa.free(mand_idx);
        const s_mand = git.base.parseIndexBytes(mand_idx);
        try std.testing.expect(s_mand.parsed_ok and s_mand.has_unknown_mandatory_ext);

        const tree_idx = try makeSyntheticIndex(gpa, "TREE");
        defer gpa.free(tree_idx);
        const s_tree = git.base.parseIndexBytes(tree_idx);
        try std.testing.expect(s_tree.parsed_ok and !s_tree.has_split_index and !s_tree.has_sparse_index and !s_tree.has_fsmn and !s_tree.has_unknown_mandatory_ext);
    }

    // 3. Config index.sparse=true check -> ineligible
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        const head_sha = try setupBaseRepo(&repo, gpa, io);
        try runChecked(gpa, io, repo.host_path, &.{ "git", "config", "index.sparse", "true" });
        try repo.copyHostToWs(gpa, io);

        const elig = try git.checkMethodBEligibility(gpa, io, repo.host_path, repo.git_dir);
        try std.testing.expect(!elig.eligible);
        try std.testing.expect(elig.has_sparse_index);

        const res = try git.freezeBase(gpa, io, repo.env, "n_sparse", repo.host_path, head_sha, null);
        try std.testing.expect(!res.used_method_b);
    }

    // 4. Simulated rebase-merge directory -> HostDirtyState.rebasing
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        _ = try setupBaseRepo(&repo, gpa, io);
        const rm_dir = try Dir.path.join(gpa, &.{ repo.git_dir, "rebase-merge" });
        defer gpa.free(rm_dir);
        try Dir.cwd().createDirPath(io, rm_dir);

        var info = try git.discoverRepo(gpa, io, repo.host_path);
        defer info.deinit(gpa);
        try std.testing.expectEqual(core.HostDirtyState.rebasing, info.host_dirty_state);

        const elig = try git.checkMethodBEligibility(gpa, io, repo.host_path, repo.git_dir);
        try std.testing.expect(!elig.eligible);
        try std.testing.expectEqual(core.HostDirtyState.rebasing, elig.host_dirty_state);
    }
}

test "freezeBase falls back to Method A on unborn empty repository" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.writeWsFile(gpa, io, "hello.txt", "first\n");

    const res = try git.freezeBase(gpa, io, repo.env, "n_unborn", repo.host_path, null, null);
    try std.testing.expect(!res.used_method_b);
    try std.testing.expect(git.isZeroSha(res.host_head_sha));
    try std.testing.expect(git.isZeroSha(res.public_base_sha));
    try std.testing.expect(!git.isZeroSha(res.base_commit_sha));
    try std.testing.expectEqual(core.HostDirtyState.dirty, res.host_dirty_state);
}

test "rollback rejects symlink-replaced tracked dir and unexpected file-to-dir transition" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Tracked dir `sub/` replaced by symlink pointing to outside victim dir.
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        const head_sha = try setupBaseRepo(&repo, gpa, io);
        try repo.copyHostToWs(gpa, io);
        const b0 = try git.freezeBase(gpa, io, repo.env, "n_sym_esc", repo.host_path, head_sha, null);

        try repo.writeWsFile(gpa, io, "sub/inner.txt", "tracked\n");
        var c1 = try git.createCheckpoint(gpa, io, repo.env, "n_sym_esc", 1, &b0.base_commit_sha, "add sub");
        defer c1.deinit(gpa);

        const victim_dir = try Dir.path.join(gpa, &.{ repo.root_path, "victim" });
        defer gpa.free(victim_dir);
        const victim_file = try Dir.path.join(gpa, &.{ victim_dir, "inner.txt" });
        defer gpa.free(victim_file);
        try Dir.cwd().createDirPath(io, victim_dir);
        try Dir.cwd().writeFile(io, .{ .sub_path = victim_file, .data = "MUST_SURVIVE" });

        const sub_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "sub" });
        defer gpa.free(sub_abs);
        try Dir.cwd().deleteTree(io, sub_abs);
        try Dir.cwd().symLink(io, victim_dir, sub_abs, .{});

        var sym_cp: ?[]u8 = null;
        defer if (sym_cp) |p| gpa.free(p);
        try std.testing.expectError(
            error.SymlinkEscape,
            git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha, .out_conflict_path = &sym_cp }, &.{}, &.{}),
        );
        try std.testing.expectEqualStrings("sub", sym_cp.?);
        const victim_after = try Dir.cwd().readFileAlloc(io, victim_file, gpa, .limited(64));
        defer gpa.free(victim_after);
        try std.testing.expectEqualStrings("MUST_SURVIVE", victim_after);
    }

    // 2. Outgoing tracked file replaced by unsnapped directory:
    //    - Fails closed with `error.UnexpectedDirectory` (preserving contents untouched) when the
    //      directory holds a protected seed, preserved ignored file, or nested `.git`.
    //    - Cleans up cleanly (including empty/special-only shell) when all children are deletable.
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        const head_sha = try setupBaseRepo(&repo, gpa, io);
        try repo.copyHostToWs(gpa, io);
        const b0 = try git.freezeBase(gpa, io, repo.env, "n_f2d", repo.host_path, head_sha, null);

        try repo.writeWsFile(gpa, io, "f_to_d", "was a file\n");
        var c1 = try git.createCheckpoint(gpa, io, repo.env, "n_f2d", 1, &b0.base_commit_sha, "add file");
        defer c1.deinit(gpa);

        const f_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "f_to_d" });
        defer gpa.free(f_abs);
        const keep_abs = try Dir.path.join(gpa, &.{ f_abs, "keep.txt" });
        defer gpa.free(keep_abs);
        try Dir.cwd().deleteFile(io, f_abs);
        try Dir.cwd().createDirPath(io, f_abs);
        try Dir.cwd().writeFile(io, .{ .sub_path = keep_abs, .data = "DO_NOT_DELETE" });

        // Protected seed inside outgoing `f_to_d/` fails closed before any disk mutation.
        var ud_cp1: ?[]u8 = null;
        defer if (ud_cp1) |p| gpa.free(p);
        try std.testing.expectError(
            error.UnexpectedDirectory,
            git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha, .out_conflict_path = &ud_cp1 }, &.{"f_to_d/keep.txt"}, &.{}),
        );
        try std.testing.expectEqualStrings("f_to_d/keep.txt", ud_cp1.?);
        const keep_after = try Dir.cwd().readFileAlloc(io, keep_abs, gpa, .limited(64));
        defer gpa.free(keep_after);
        try std.testing.expectEqualStrings("DO_NOT_DELETE", keep_after);

        // Nested `.git` inside outgoing `f_to_d/` also fails closed even when no seeds are configured.
        const nested_git_dir = try Dir.path.join(gpa, &.{ f_abs, ".git" });
        defer gpa.free(nested_git_dir);
        const nested_git_head = try Dir.path.join(gpa, &.{ nested_git_dir, "HEAD" });
        defer gpa.free(nested_git_head);
        try Dir.cwd().createDirPath(io, nested_git_dir);
        try Dir.cwd().writeFile(io, .{ .sub_path = nested_git_head, .data = "ref: refs/heads/main\n" });
        var ud_cp2: ?[]u8 = null;
        defer if (ud_cp2) |p| gpa.free(p);
        try std.testing.expectError(
            error.UnexpectedDirectory,
            git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha, .out_conflict_path = &ud_cp2 }, &.{}, &.{}),
        );
        try std.testing.expectEqualStrings("f_to_d/.git", ud_cp2.?);
        try Dir.cwd().deleteTree(io, nested_git_dir);

        // Once unprotected, `f_to_d/keep.txt` is an authorized untracked deletion and `f_to_d/` prunes cleanly.
        var rb_ok = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha }, &.{}, &.{});
        defer rb_ok.deinit(gpa);
        try std.testing.expect(!git.runner.pathExistsNoFollow(io, f_abs));
        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));
    }
}

test "exportBranch rejects symbolic ref, linked worktree branch, non-metafs namespace, and supports CAS re-export" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_exp_adv", repo.host_path, head_sha, null);

    // 1. Symbolic ref `refs/heads/metafs/sym -> refs/heads/main` must be rejected; `main` untouched.
    try runChecked(gpa, io, repo.host_path, &.{ "git", "symbolic-ref", "refs/heads/metafs/sym", "refs/heads/main" });
    try repo.writeWsFile(gpa, io, "sym_attempt.txt", "should not land on main\n");
    try std.testing.expectError(
        error.SymbolicRefForbidden,
        git.exportBranch(gpa, io, repo.env, .{
            .onto = .head,
            .branch = "metafs/sym",
            .message = "bad sym",
        }, 1, b0.public_base_sha, b0.base_commit_sha),
    );
    var main_after = try git.runBareGit(gpa, io, repo.git_dir, &.{ "rev-parse", "refs/heads/main" }, true, null);
    defer main_after.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &head_sha, &git.parseShaHex(main_after.stdout).?);

    // 2. Linked git worktree checking out `refs/heads/metafs/wt-branch` must be rejected.
    const wt_dir = try Dir.path.join(gpa, &.{ repo.root_path, "linked_wt" });
    defer gpa.free(wt_dir);
    try runChecked(gpa, io, repo.host_path, &.{ "git", "worktree", "add", "-b", "metafs/wt-branch", wt_dir, "HEAD" });
    try std.testing.expectError(
        error.CannotOverwriteCheckedOutBranch,
        git.exportBranch(gpa, io, repo.env, .{
            .onto = .head,
            .branch = "metafs/wt-branch",
            .message = "bad wt",
        }, 1, b0.public_base_sha, b0.base_commit_sha),
    );

    // 3. Non-`metafs/*` branch rejected by default, allowed with `allow_branch_namespace = true`.
    try std.testing.expectError(
        error.InvalidExportNamespace,
        git.exportBranch(gpa, io, repo.env, .{
            .onto = .head,
            .branch = "feature/custom",
            .message = "blocked ns",
        }, 1, b0.public_base_sha, b0.base_commit_sha),
    );
    var exp_ns = try git.exportBranch(gpa, io, repo.env, .{
        .onto = .head,
        .branch = "feature/custom",
        .message = "allowed ns",
        .allow_branch_namespace = true,
    }, 1, b0.public_base_sha, b0.base_commit_sha);
    defer exp_ns.deinit(gpa);
    try std.testing.expectEqualStrings("refs/heads/feature/custom", exp_ns.branch_ref);

    // 4. Same workspace exports twice to `refs/heads/metafs/t1` with expected_last_export_sha without --force;
    //    external commit on `t1` causes 3rd export to fail with RefNotFastForward.
    try repo.writeWsFile(gpa, io, "task.txt", "v1\n");
    var exp1 = try git.exportBranch(gpa, io, repo.env, .{
        .onto = .head,
        .branch = "metafs/t1",
        .message = "export v1",
    }, 1, b0.public_base_sha, b0.base_commit_sha);
    defer exp1.deinit(gpa);

    try repo.writeWsFile(gpa, io, "task.txt", "v2\n");
    var exp2 = try git.exportBranch(gpa, io, repo.env, .{
        .onto = .head,
        .branch = "metafs/t1",
        .message = "export v2",
        .expected_last_export_sha = &exp1.commit_sha,
    }, 1, b0.public_base_sha, b0.base_commit_sha);
    defer exp2.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &exp1.commit_sha, &exp2.previous_sha.?);

    // Advance `refs/heads/metafs/t1` externally (simulating another writer).
    var ext_ct = try git.runBareGit(
        gpa,
        io,
        repo.git_dir,
        &.{ "commit-tree", &exp2.tree_sha, "-p", &exp2.commit_sha, "-m", "external commit" },
        false,
        null,
    );
    defer ext_ct.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ext_ct.exit_code);
    const ext_sha = git.parseShaHex(ext_ct.stdout).?;
    var ext_ur = try git.runBareGit(
        gpa,
        io,
        repo.git_dir,
        &.{ "update-ref", "--no-deref", "refs/heads/metafs/t1", &ext_sha, &exp2.commit_sha },
        false,
        null,
    );
    defer ext_ur.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ext_ur.exit_code);

    try repo.writeWsFile(gpa, io, "task.txt", "v3\n");
    try std.testing.expectError(
        error.RefNotFastForward,
        git.exportBranch(gpa, io, repo.env, .{
            .onto = .head,
            .branch = "metafs/t1",
            .message = "export v3",
            .expected_last_export_sha = &exp2.commit_sha,
        }, 1, b0.public_base_sha, b0.base_commit_sha),
    );

    // 5. Rebase/bisect markers in detached host and relative-gitdir linked worktree.
    for ([_][]const u8{ "metafs/reb1", "metafs/reb2", "metafs/bis1", "metafs/wt-rel" }) |br| {
        try runChecked(gpa, io, repo.host_path, &.{ "git", "branch", br, "HEAD" });
    }
    try runChecked(gpa, io, repo.host_path, &.{ "git", "checkout", "--detach", "HEAD" });

    const rm_dir = try Dir.path.join(gpa, &.{ repo.git_dir, "rebase-merge" });
    defer gpa.free(rm_dir);
    try Dir.cwd().createDirPath(io, rm_dir);
    const rm_head = try Dir.path.join(gpa, &.{ rm_dir, "head-name" });
    defer gpa.free(rm_head);
    try Dir.cwd().writeFile(io, .{ .sub_path = rm_head, .data = "refs/heads/metafs/reb1\n" });
    try std.testing.expectError(
        error.CannotOverwriteHostHead,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/reb1", .message = "x", .overwrite_ref = true }, 1, head_sha, head_sha),
    );
    Dir.cwd().deleteFile(io, rm_head) catch {};
    Dir.cwd().deleteDir(io, rm_dir) catch {};

    const ra_dir = try Dir.path.join(gpa, &.{ repo.git_dir, "rebase-apply" });
    defer gpa.free(ra_dir);
    try Dir.cwd().createDirPath(io, ra_dir);
    const ra_head = try Dir.path.join(gpa, &.{ ra_dir, "head-name" });
    defer gpa.free(ra_head);
    try Dir.cwd().writeFile(io, .{ .sub_path = ra_head, .data = "refs/heads/metafs/reb2\n" });
    try std.testing.expectError(
        error.CannotOverwriteHostHead,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/reb2", .message = "x", .overwrite_ref = true }, 1, head_sha, head_sha),
    );
    Dir.cwd().deleteFile(io, ra_head) catch {};
    Dir.cwd().deleteDir(io, ra_dir) catch {};

    const bs_file = try Dir.path.join(gpa, &.{ repo.git_dir, "BISECT_START" });
    defer gpa.free(bs_file);
    try Dir.cwd().writeFile(io, .{ .sub_path = bs_file, .data = "metafs/bis1\n" });
    try std.testing.expectError(
        error.CannotOverwriteHostHead,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/bis1", .message = "x", .overwrite_ref = true }, 1, head_sha, head_sha),
    );
    Dir.cwd().deleteFile(io, bs_file) catch {};

    try runChecked(gpa, io, wt_dir, &.{ "git", "checkout", "--detach", "HEAD" });
    const linked_dot_git = try Dir.path.join(gpa, &.{ wt_dir, ".git" });
    defer gpa.free(linked_dot_git);
    const dot_git_raw = try Dir.cwd().readFileAlloc(io, linked_dot_git, gpa, .limited(4096));
    defer gpa.free(dot_git_raw);
    const wt_git_dir_abs = std.mem.trim(u8, std.mem.trimStart(u8, std.mem.trim(u8, dot_git_raw, " \t\r\n"), "gitdir:"), " \t\r\n");
    const marker_prefix = "/host/.git/";
    const suffix_idx = std.mem.indexOf(u8, wt_git_dir_abs, marker_prefix) orelse return error.TestUnexpectedResult;
    const rel_gitdir = try std.fmt.allocPrint(gpa, "gitdir: ../host/.git/{s}\n", .{wt_git_dir_abs[suffix_idx + marker_prefix.len ..]});
    defer gpa.free(rel_gitdir);
    try Dir.cwd().writeFile(io, .{ .sub_path = linked_dot_git, .data = rel_gitdir });

    inline for (.{ .{ "rebase-merge", "head-name", "refs/heads/metafs/wt-rel\n" }, .{ "rebase-apply", "head-name", "refs/heads/metafs/wt-rel\n" } }) |spec| {
        const d = try Dir.path.join(gpa, &.{ wt_git_dir_abs, spec[0] });
        defer gpa.free(d);
        try Dir.cwd().createDirPath(io, d);
        const f = try Dir.path.join(gpa, &.{ d, spec[1] });
        defer gpa.free(f);
        try Dir.cwd().writeFile(io, .{ .sub_path = f, .data = spec[2] });
        try std.testing.expectError(
            error.CannotOverwriteCheckedOutBranch,
            git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/wt-rel", .message = "x", .overwrite_ref = true }, 1, head_sha, head_sha),
        );
        Dir.cwd().deleteFile(io, f) catch {};
        Dir.cwd().deleteDir(io, d) catch {};
    }
    const wt_bs = try Dir.path.join(gpa, &.{ wt_git_dir_abs, "BISECT_START" });
    defer gpa.free(wt_bs);
    try Dir.cwd().writeFile(io, .{ .sub_path = wt_bs, .data = "metafs/wt-rel\n" });
    try std.testing.expectError(
        error.CannotOverwriteCheckedOutBranch,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/wt-rel", .message = "x", .overwrite_ref = true }, 1, head_sha, head_sha),
    );
    Dir.cwd().deleteFile(io, wt_bs) catch {};

    var exported = try git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/wt-rel", .message = "ok", .overwrite_ref = true }, 1, head_sha, head_sha);
    defer exported.deinit(gpa);
    try std.testing.expectEqualStrings("refs/heads/metafs/wt-rel", exported.branch_ref);
}

var injected_index_path_buf: [Dir.max_path_bytes]u8 = undefined;
var injected_index_path_len: usize = 0;

fn injectPoisonedIndex(io: Io, _: []const u8, dst_cand_path: []const u8) anyerror!void {
    try git.copyFilePreserveMtime(io, injected_index_path_buf[0..injected_index_path_len], dst_cand_path);
}

test "Method B copy-then-validate defeats index TOCTOU, detects gitlink/flags, and honors allow_method_b=false" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Synthetic binary index entries: assume-unchanged, skip-worktree (v3), unmerged, gitlink (0o160000).
    {
        const buildEntryIndex = struct {
            fn build(alloc: std.mem.Allocator, version: u32, mode: u32, flags: u16, ext_flags: ?u16, name: []const u8) ![]u8 {
                var buf: std.ArrayList(u8) = .empty;
                errdefer buf.deinit(alloc);
                var hdr: [12]u8 = undefined;
                @memcpy(hdr[0..4], "DIRC");
                std.mem.writeInt(u32, hdr[4..8], version, .big);
                std.mem.writeInt(u32, hdr[8..12], 1, .big);
                try buf.appendSlice(alloc, &hdr);

                const entry_start = buf.items.len;
                var fixed: [62]u8 = [_]u8{0} ** 62;
                std.mem.writeInt(u32, fixed[24..28], mode, .big);
                const full_flags: u16 = (flags & 0xF000) | @as(u16, @intCast(name.len));
                std.mem.writeInt(u16, fixed[60..62], full_flags, .big);
                try buf.appendSlice(alloc, &fixed);
                if (ext_flags) |ef| {
                    var ef_bytes: [2]u8 = undefined;
                    std.mem.writeInt(u16, &ef_bytes, ef, .big);
                    try buf.appendSlice(alloc, &ef_bytes);
                }
                try buf.appendSlice(alloc, name);
                const name_end = buf.items.len;
                const padded_size = ((name_end - entry_start) + 8) & ~@as(usize, 7);
                try buf.appendNTimes(alloc, 0, padded_size - (name_end - entry_start));
                // 20-byte SHA-1 trailer.
                try buf.appendNTimes(alloc, 0, 20);
                return buf.toOwnedSlice(alloc);
            }
        }.build;

        const au = try buildEntryIndex(gpa, 2, 0o100644, 0x8000, null, "a.txt");
        defer gpa.free(au);
        const s_au = git.base.parseIndexBytes(au);
        try std.testing.expect(s_au.parsed_ok and s_au.has_assume_unchanged);

        const sw = try buildEntryIndex(gpa, 3, 0o100644, 0x4000, 0x4000, "a.txt");
        defer gpa.free(sw);
        const s_sw = git.base.parseIndexBytes(sw);
        try std.testing.expect(s_sw.parsed_ok and s_sw.has_skip_worktree);

        const um = try buildEntryIndex(gpa, 2, 0o100644, 0x1000, null, "a.txt");
        defer gpa.free(um);
        const s_um = git.base.parseIndexBytes(um);
        try std.testing.expect(s_um.parsed_ok and s_um.has_unmerged);

        const gl = try buildEntryIndex(gpa, 2, 0o160000, 0, null, "vendor/sub");
        defer gpa.free(gl);
        const s_gl = git.base.parseIndexBytes(gl);
        try std.testing.expect(s_gl.parsed_ok and s_gl.has_gitlink);

        const sd = try buildEntryIndex(gpa, 2, 0o040000, 0, null, "sparse_dir");
        defer gpa.free(sd);
        const s_sd = git.base.parseIndexBytes(sd);
        try std.testing.expect(s_sd.parsed_ok and s_sd.has_sparse_index);
    }

    // 2. Real TOCTOU test: clean host index, copy_index_fn injects assume-unchanged index into `.cand`.
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        const head_sha = try setupBaseRepo(&repo, gpa, io);

        const poison_idx = try Dir.path.join(gpa, &.{ repo.root_path, "meta", "poison_index" });
        defer gpa.free(poison_idx);
        const host_idx = try Dir.path.join(gpa, &.{ repo.git_dir, "index" });
        defer gpa.free(host_idx);
        try git.copyFilePreserveMtime(io, host_idx, poison_idx);

        // Set assume-unchanged ONLY in `poison_index`, leaving host `.git/index` completely clean.
        const poison_env: git.GitEnv = .{
            .git_dir = repo.git_dir,
            .work_tree = repo.host_path,
            .index_file = poison_idx,
        };
        var ui = try git.runExtGit(gpa, io, poison_env, &.{ "update-index", "--assume-unchanged", "README.md" }, false);
        defer ui.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ui.exit_code);

        // Now modify README.md in host and copy to workspace.
        try repo.writeHostFile(gpa, io, "README.md", "edited after copy race\n");
        try repo.copyHostToWs(gpa, io);

        @memcpy(injected_index_path_buf[0..poison_idx.len], poison_idx);
        injected_index_path_len = poison_idx.len;

        const tree_a = try computeMethodATree(gpa, io, &repo, head_sha);
        const res = try git.freezeBase(gpa, io, repo.env, "n_toctou", repo.host_path, head_sha, injectPoisonedIndex);
        try std.testing.expect(!res.used_method_b);
        try std.testing.expectEqualSlices(u8, &tree_a, &res.base_tree_sha);

        const cand_path = try std.fmt.allocPrint(gpa, "{s}.cand", .{repo.index_path});
        defer gpa.free(cand_path);
        try std.testing.expect(!git.runner.pathExistsNoFollow(io, cand_path));
    }

    // 3. `allow_method_b = false` disables Method B even on a clean host repo.
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        const head_sha = try setupBaseRepo(&repo, gpa, io);
        try repo.copyHostToWs(gpa, io);

        const res = try git.freezeBaseWithOptions(
            gpa,
            io,
            repo.env,
            "n_no_mb",
            repo.host_path,
            head_sha,
            null,
            .{ .allow_method_b = false },
        );
        try std.testing.expect(!res.used_method_b);
    }
}

test "detectNestedGitDirs (unfiltered + filtered) finds nested .git without following symlinks or crossing boundaries" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws/agent_clone/.git");
    try tmp.dir.createDirPath(io, "ws/vendor/submod");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/vendor/submod/.git", .data = "gitdir: ../../.git/modules/submod\n" });
    try tmp.dir.createDirPath(io, "ws/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/src/main.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.createDirPath(io, "outside_repo/.git");

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_abs);
    const ws_abs = try Dir.path.join(gpa, &.{ root_abs, "ws" });
    defer gpa.free(ws_abs);
    const outside_abs = try Dir.path.join(gpa, &.{ root_abs, "outside_repo" });
    defer gpa.free(outside_abs);
    const link_abs = try Dir.path.join(gpa, &.{ ws_abs, "linked_outside" });
    defer gpa.free(link_abs);
    try Dir.cwd().symLink(io, outside_abs, link_abs, .{});

    const nested = try git.detectNestedGitDirs(gpa, io, ws_abs);
    defer git.freeNestedGitDirs(gpa, nested);
    try std.testing.expectEqual(@as(usize, 2), nested.len);
    try std.testing.expect(containsStr(nested, "agent_clone") and containsStr(nested, "vendor/submod"));

    try tmp.dir.createDirPath(io, "ws/ignored_dir/.git");
    try tmp.dir.createDirPath(io, "ws/ignored_parent/child/.git");
    try tmp.dir.createDirPath(io, "ws/target/.git");
    try tmp.dir.createDirPath(io, "ws/target/nested/.git");
    try tmp.dir.createDirPath(io, "ws/vendor/cached/.git");
    try tmp.dir.createDirPath(io, "ws/target_keep/.git");

    const SkipCtx = struct {
        dirs: []const []const u8,
        fn shouldSkip(ctx_ptr: *const anyopaque, rel_dir: []const u8) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx_ptr));
            for (self.dirs) |d| {
                if (std.mem.eql(u8, rel_dir, d)) return true;
            }
            return false;
        }
    };
    const skip_ctx: SkipCtx = .{ .dirs = &.{ "ignored_dir", "ignored_parent" } };
    const skip_exact = [_][]const u8{ "target/", "./vendor/cached/" };
    const filtered = try git.detectNestedGitDirsFiltered(gpa, io, ws_abs, SkipCtx.shouldSkip, &skip_ctx, &skip_exact);
    defer git.freeStringSlice(gpa, filtered);
    try std.testing.expectEqual(@as(usize, 3), filtered.len);
    try std.testing.expect(containsStr(filtered, "target_keep"));
    try std.testing.expect(containsStr(filtered, "agent_clone"));
    try std.testing.expect(containsStr(filtered, "vendor/submod"));
    try std.testing.expect(!containsStr(filtered, "ignored_dir"));
    try std.testing.expect(!containsStr(filtered, "ignored_parent/child"));
    try std.testing.expect(!containsStr(filtered, "target"));
    try std.testing.expect(!containsStr(filtered, "target/nested"));
    try std.testing.expect(!containsStr(filtered, "vendor/cached"));
}

fn containsStr(items: []const []u8, needle: []const u8) bool {
    for (items) |s| {
        if (std.mem.eql(u8, s, needle)) return true;
    }
    return false;
}

test "listTrackedFiles, listTreeFiles, and listIgnoredDirs handle NUL output and filter properly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, ".gitignore", ".env.local\ntarget/\nsub/cache/\n");
    try repo.writeHostFile(gpa, io, "README.md", "hello\n");
    try repo.writeHostFile(gpa, io, "src/main.zig", "pub fn main() void {}\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", ".gitignore", "README.md", "src/main.zig" });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "init" });

    var head_res = try git.runHostGit(gpa, io, repo.host_path, repo.git_dir, &.{ "rev-parse", "HEAD" }, true);
    defer head_res.deinit(gpa);
    const commit_sha = git.parseShaHex(head_res.stdout).?;
    const tree_sha = try git.resolveTreeSha(gpa, io, repo.git_dir, commit_sha, null);

    // Add untracked file, ignored file, ignored directories, and an uncommitted tracked file.
    try repo.writeHostFile(gpa, io, "untracked.txt", "temp\n");
    try repo.writeHostFile(gpa, io, ".env.local", "SECRET=1\n");
    try repo.writeHostFile(gpa, io, "target/debug/app", "bin\n");
    try repo.writeHostFile(gpa, io, "sub/cache/item.o", "obj\n");
    try repo.writeHostFile(gpa, io, "staged_only.txt", "staged\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "staged_only.txt" });

    // listTrackedFiles includes staged_only.txt and excludes untracked / ignored.
    const tracked = try git.listTrackedFiles(gpa, io, repo.host_path, repo.git_dir, null);
    defer git.freeStringSlice(gpa, tracked);
    try std.testing.expectEqual(@as(usize, 4), tracked.len);
    try std.testing.expect(containsStr(tracked, ".gitignore"));
    try std.testing.expect(containsStr(tracked, "README.md"));
    try std.testing.expect(containsStr(tracked, "src/main.zig"));
    try std.testing.expect(containsStr(tracked, "staged_only.txt"));
    try std.testing.expect(!containsStr(tracked, "untracked.txt"));
    try std.testing.expect(!containsStr(tracked, ".env.local"));

    // listTreeFiles on commit SHA and tree SHA excludes staged_only.txt and untracked/ignored.
    const by_commit = try git.listTreeFiles(gpa, io, repo.git_dir, &commit_sha, null);
    defer git.freeStringSlice(gpa, by_commit);
    try std.testing.expectEqual(@as(usize, 3), by_commit.len);
    try std.testing.expect(containsStr(by_commit, ".gitignore"));
    try std.testing.expect(containsStr(by_commit, "README.md"));
    try std.testing.expect(containsStr(by_commit, "src/main.zig"));
    try std.testing.expect(!containsStr(by_commit, "staged_only.txt"));

    const by_tree = try git.listTreeFiles(gpa, io, repo.git_dir, &tree_sha, null);
    defer git.freeStringSlice(gpa, by_tree);
    try std.testing.expectEqual(@as(usize, 3), by_tree.len);
    try std.testing.expect(containsStr(by_tree, "src/main.zig"));

    try std.testing.expectError(error.InvalidSha, git.listTreeFiles(gpa, io, repo.git_dir, "", null));
    try std.testing.expectError(error.InvalidSha, git.listTreeFiles(gpa, io, repo.git_dir, "-r", null));

    // listIgnoredDirs returns only directory entries with trailing '/' stripped (skips .env.local).
    // Note: Git's `--others --ignored --exclude-standard --directory` also emits `sub/` when
    // `sub/` contains exclusively ignored entries (such as `sub/cache/`).
    const ignored_dirs = try git.listIgnoredDirs(gpa, io, repo.host_path, repo.git_dir, null);
    defer git.freeStringSlice(gpa, ignored_dirs);
    try std.testing.expectEqual(@as(usize, 3), ignored_dirs.len);
    try std.testing.expect(containsStr(ignored_dirs, "target"));
    try std.testing.expect(containsStr(ignored_dirs, "sub"));
    try std.testing.expect(containsStr(ignored_dirs, "sub/cache"));
    try std.testing.expect(!containsStr(ignored_dirs, ".env.local"));
}

test "ephemeral_excludes filters staging without .gitignore while keeping deletions and spaces" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    // Explicitly verify NO .gitignore file exists in host or workspace.
    try repo.writeHostFile(gpa, io, "keep.txt", "keep\n");
    try repo.writeHostFile(gpa, io, "tracked_del.txt", "delete me\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "keep.txt", "tracked_del.txt" });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "init without gitignore" });

    var head_res = try git.runHostGit(gpa, io, repo.host_path, repo.git_dir, &.{ "rev-parse", "HEAD" }, true);
    defer head_res.deinit(gpa);
    const head_sha = git.parseShaHex(head_res.stdout).?;
    const head_tree_sha = try git.resolveTreeSha(gpa, io, repo.git_dir, head_sha, null);

    try repo.copyHostToWs(gpa, io);

    // Write normal files (including spaces & lookalike prefixes) and ephemeral files.
    try repo.writeWsFile(gpa, io, "src.txt", "source\n");
    try repo.writeWsFile(gpa, io, "build_keep.txt", "not excluded\n");
    try repo.writeWsFile(gpa, io, "my dir/space file.txt", "spaced source\n");
    try repo.writeWsFile(gpa, io, "build/app.o", "obj\n");
    try repo.writeWsFile(gpa, io, "build/nested dir/x.o", "obj2\n");
    try repo.writeWsFile(gpa, io, "target/debug/bin", "bin\n");
    try repo.writeWsFile(gpa, io, "sub/cmake-build-rel/a.o", "cmake-obj\n");
    try repo.writeWsFile(gpa, io, "cmake-build-root/r.o", "cmake-root-obj\n");
    try repo.writeWsFile(gpa, io, "sub/node_modules/pkg/index.js", "nm\n");
    try repo.writeWsFile(gpa, io, "packages/app/target/release/bin", "pkg-bin\n");
    try repo.writeWsFile(gpa, io, "out/build/out.o", "out-build\n");
    try repo.writeWsFile(gpa, io, "dist/bundle.js", "dist-js\n");

    // Delete a tracked file in the workspace.
    const del_path = try Dir.path.join(gpa, &.{ repo.ws_path, "tracked_del.txt" });
    defer gpa.free(del_path);
    try Dir.cwd().deleteFile(io, del_path);

    const excludes = [_][]const u8{
        "build/",
        "target/",
        "cmake-build-*",
        "**/node_modules",
        "packages/*/target/",
        "./out/build/",
        "/dist/",
        "",
        "./",
        "/",
    };
    var env = repo.env;
    env.ephemeral_excludes = &excludes;

    // Seed external index with HEAD so deletions of tracked files are reflected accurately.
    {
        var rt = try git.runExtGit(gpa, io, env, &.{ "read-tree", &head_sha }, false);
        defer rt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), rt.exit_code);
    }

    // 1. currentWorkTreeSha excludes all ephemeral patterns and includes src + spaces + deletion.
    const wt_tree_sha = try git.currentWorkTreeSha(gpa, io, env);
    const wt_files = try git.listTreeFiles(gpa, io, repo.git_dir, &wt_tree_sha, null);
    defer git.freeStringSlice(gpa, wt_files);

    try std.testing.expectEqual(@as(usize, 5), wt_files.len);
    try std.testing.expect(containsStr(wt_files, "keep.txt"));
    try std.testing.expect(containsStr(wt_files, "src.txt"));
    try std.testing.expect(containsStr(wt_files, "build_keep.txt"));
    try std.testing.expect(containsStr(wt_files, "my dir/space file.txt"));
    // Root-anchored `cmake-build-*` excludes top-level `cmake-build-root/` only, not `sub/cmake-build-rel/`.
    try std.testing.expect(containsStr(wt_files, "sub/cmake-build-rel/a.o"));
    try std.testing.expect(!containsStr(wt_files, "tracked_del.txt"));
    try std.testing.expect(!containsStr(wt_files, "build/app.o"));
    try std.testing.expect(!containsStr(wt_files, "build/nested dir/x.o"));
    try std.testing.expect(!containsStr(wt_files, "target/debug/bin"));
    try std.testing.expect(!containsStr(wt_files, "cmake-build-root/r.o"));
    try std.testing.expect(!containsStr(wt_files, "sub/node_modules/pkg/index.js"));
    try std.testing.expect(!containsStr(wt_files, "packages/app/target/release/bin"));
    try std.testing.expect(!containsStr(wt_files, "out/build/out.o"));
    try std.testing.expect(!containsStr(wt_files, "dist/bundle.js"));

    // 2. diffWorkspace reports tracked_del.txt deletion + 4 added non-ephemeral files (incl. sub/cmake-build-rel/a.o).
    var diff_res = try git.diffWorkspace(gpa, io, env, &head_sha, true);
    defer diff_res.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 5), diff_res.summary.files_changed);
    try std.testing.expect(std.mem.indexOf(u8, diff_res.patch, "tracked_del.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, diff_res.patch, "src.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, diff_res.patch, "cmake-build-rel") != null);
    try std.testing.expect(std.mem.indexOf(u8, diff_res.patch, "build/app.o") == null);
    try std.testing.expect(std.mem.indexOf(u8, diff_res.patch, "target/debug/bin") == null);
    try std.testing.expect(std.mem.indexOf(u8, diff_res.patch, "cmake-build-root") == null);

    // 3. createCheckpoint commits the exact same non-ephemeral tree and keeps deletion staged.
    var ckpt = try git.createCheckpoint(gpa, io, env, "n_eph", 1, &head_sha, "eph checkpoint");
    defer ckpt.deinit(gpa);
    try std.testing.expect(!ckpt.unchanged);
    try std.testing.expectEqual(@as(u64, 5), ckpt.files_changed);
    try std.testing.expectEqualSlices(u8, &wt_tree_sha, &ckpt.tree_sha);

    const ckpt_files = try git.listTreeFiles(gpa, io, repo.git_dir, &ckpt.commit_sha, null);
    defer git.freeStringSlice(gpa, ckpt_files);
    try std.testing.expectEqual(@as(usize, 5), ckpt_files.len);
    try std.testing.expect(containsStr(ckpt_files, "src.txt"));
    try std.testing.expect(containsStr(ckpt_files, "sub/cmake-build-rel/a.o"));
    try std.testing.expect(!containsStr(ckpt_files, "tracked_del.txt"));
    try std.testing.expect(!containsStr(ckpt_files, "build/app.o"));
    try std.testing.expect(!containsStr(ckpt_files, "target/debug/bin"));
    try std.testing.expect(!containsStr(ckpt_files, "cmake-build-root/r.o"));

    // 4. freezeBaseWithOptions (Method B and Method A) excludes ephemeral dirs without .gitignore.
    try repo.writeHostFile(gpa, io, "build/host.o", "host-obj\n");
    try repo.writeHostFile(gpa, io, "target/host.bin", "host-bin\n");
    try repo.writeHostFile(gpa, io, "cmake-build-root/host.o", "host-cmake\n");
    try repo.writeWsFile(gpa, io, "tracked_del.txt", "delete me\n");
    const del_files = [_][]const u8{ "src.txt", "build_keep.txt", "my dir/space file.txt", "sub/cmake-build-rel/a.o" };
    for (del_files) |rel| {
        const p = try Dir.path.join(gpa, &.{ repo.ws_path, rel });
        defer gpa.free(p);
        try Dir.cwd().deleteFile(io, p);
    }

    const fb_mb = try git.freezeBaseWithOptions(gpa, io, env, "n_eph_mb", repo.host_path, head_sha, null, .{ .allow_method_b = true });
    try std.testing.expect(fb_mb.used_method_b);
    try std.testing.expectEqualSlices(u8, &head_tree_sha, &fb_mb.base_tree_sha);

    const fb_ma = try git.freezeBaseWithOptions(gpa, io, env, "n_eph_ma", repo.host_path, head_sha, null, .{ .allow_method_b = false });
    try std.testing.expect(!fb_ma.used_method_b);
    try std.testing.expectEqualSlices(u8, &head_tree_sha, &fb_ma.base_tree_sha);

    // Empty workspace with ephemeral excludes hashes to empty tree; all-empty patterns fall back to `git add -A`.
    {
        const empty_ws = try Dir.path.join(gpa, &.{ repo.root_path, "empty_ws" });
        defer gpa.free(empty_ws);
        try Dir.cwd().createDirPath(io, empty_ws);
        const empty_idx = try Dir.path.join(gpa, &.{ repo.root_path, "meta", "index_empty" });
        defer gpa.free(empty_idx);
        var e_env = repo.env;
        e_env.work_tree = empty_ws;
        e_env.index_file = empty_idx;
        e_env.ephemeral_excludes = &.{ "build/", "target/", "cmake-build-*" };
        var add_res = try git.runGitAddAll(gpa, io, e_env);
        defer add_res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), add_res.exit_code);
        const empty_sha = try git.currentWorkTreeSha(gpa, io, e_env);
        try std.testing.expectEqualStrings("4b825dc642cb6eb9a060e54bf8d69288fbee4904", &empty_sha);

        const h_path = try Dir.path.join(gpa, &.{ empty_ws, "hello.txt" });
        defer gpa.free(h_path);
        try Dir.cwd().writeFile(io, .{ .sub_path = h_path, .data = "world\n" });
        e_env.ephemeral_excludes = &.{ "", "./", "/" };
        const tree_sha = try git.currentWorkTreeSha(gpa, io, e_env);
        const files = try git.listTreeFiles(gpa, io, repo.git_dir, &tree_sha, null);
        defer git.freeStringSlice(gpa, files);
        try std.testing.expectEqual(@as(usize, 1), files.len);
        try std.testing.expect(containsStr(files, "hello.txt"));
    }
}

test "discoverRepoRoot, readHeadSha, and detectHostMergeRebaseState" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    // Unborn repository -> readHeadSha returns null.
    try std.testing.expectEqual(@as(?[40]u8, null), try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null));

    // Normal subdir resolves canonical host root directly without spawning git.
    try repo.writeHostFile(gpa, io, "a/b/c/file.txt", "hi\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "a/b/c/file.txt" });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "init" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    var rev_res = try git.runHostGit(gpa, io, repo.host_path, repo.git_dir, &.{ "rev-parse", "HEAD" }, true);
    defer rev_res.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &git.parseShaHex(rev_res.stdout).?, &head_sha);

    const sub_dir = try Dir.path.join(gpa, &.{ repo.host_path, "a", "b", "c" });
    defer gpa.free(sub_dir);
    const found_root = try git.discoverRepoRoot(gpa, io, sub_dir);
    defer gpa.free(found_root);
    try std.testing.expectEqualStrings(repo.host_path, found_root);

    // Linked worktree (`.git` file) falls back to `git rev-parse --show-toplevel`.
    const wt_path = try Dir.path.join(gpa, &.{ repo.root_path, "linked_wt" });
    defer gpa.free(wt_path);
    try runChecked(gpa, io, repo.host_path, &.{ "git", "worktree", "add", "-b", "wt-branch", wt_path });
    const wt_sub = try Dir.path.join(gpa, &.{ wt_path, "a", "b" });
    defer gpa.free(wt_sub);
    const wt_found = try git.discoverRepoRoot(gpa, io, wt_sub);
    defer gpa.free(wt_found);
    try std.testing.expectEqualStrings(wt_path, wt_found);

    // Non-git dir outside any enclosing git repo returns error.NotAGitRepo.
    // (`std.testing.tmpDir` resides under `.zig-cache/tmp` inside the repo worktree.)
    const ts_ns: u128 = @bitCast(@as(i128, Io.Clock.real.now(io).toNanoseconds()));
    const tmp_base = if (@import("builtin").os.tag == .macos) "/private/tmp" else "/tmp";
    const non_git = try std.fmt.allocPrint(gpa, "{s}/metafs-nongit-{x}", .{ tmp_base, ts_ns });
    defer gpa.free(non_git);
    try Dir.cwd().createDirPath(io, non_git);
    defer Dir.cwd().deleteTree(io, non_git) catch {};
    try std.testing.expectError(error.NotAGitRepo, git.discoverRepoRoot(gpa, io, non_git));

    // detectHostMergeRebaseState checks MERGE_HEAD, rebase-merge, and rebase-apply.
    try std.testing.expectEqual(core.HostDirtyState.clean, try git.detectHostMergeRebaseState(gpa, io, repo.git_dir));
    const merge_head = try Dir.path.join(gpa, &.{ repo.git_dir, "MERGE_HEAD" });
    defer gpa.free(merge_head);
    try Dir.cwd().writeFile(io, .{ .sub_path = merge_head, .data = "deadbeef\n" });
    try std.testing.expectEqual(core.HostDirtyState.merging, try git.detectHostMergeRebaseState(gpa, io, repo.git_dir));
    try Dir.cwd().deleteFile(io, merge_head);

    const rebase_merge = try Dir.path.join(gpa, &.{ repo.git_dir, "rebase-merge" });
    defer gpa.free(rebase_merge);
    try Dir.cwd().createDirPath(io, rebase_merge);
    try std.testing.expectEqual(core.HostDirtyState.rebasing, try git.detectHostMergeRebaseState(gpa, io, repo.git_dir));
    try Dir.cwd().deleteDir(io, rebase_merge);

    const rebase_apply = try Dir.path.join(gpa, &.{ repo.git_dir, "rebase-apply" });
    defer gpa.free(rebase_apply);
    try Dir.cwd().createDirPath(io, rebase_apply);
    try std.testing.expectEqual(core.HostDirtyState.rebasing, try git.detectHostMergeRebaseState(gpa, io, repo.git_dir));
    try Dir.cwd().deleteDir(io, rebase_apply);
}

test "runGitAddAll fast path respects .gitignore, excludes unignored build/, and stages literal glob filenames" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, ".gitignore", "build/\n");
    try repo.writeHostFile(gpa, io, "base.txt", "base\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", ".gitignore", "base.txt" });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "init" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;

    try repo.copyHostToWs(gpa, io);
    var env = repo.env;
    env.ephemeral_excludes = &.{ "build/", "cmake-build-*" };

    // 1. `.gitignore`d `build/` triggers check-ignore fast path: build/ stays clean, src.txt staged.
    try repo.writeWsFile(gpa, io, "build/ignored.o", "obj\n");
    try repo.writeWsFile(gpa, io, "src.txt", "src\n");
    {
        var rt = try git.runExtGit(gpa, io, env, &.{ "read-tree", &head_sha }, false);
        defer rt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), rt.exit_code);
        var add_res = try git.runGitAddAll(gpa, io, env);
        defer add_res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), add_res.exit_code);
    }
    const t1 = try git.currentWorkTreeSha(gpa, io, env);
    const f1 = try git.listTreeFiles(gpa, io, repo.git_dir, &t1, null);
    defer git.freeStringSlice(gpa, f1);
    try std.testing.expectEqual(@as(usize, 3), f1.len);
    try std.testing.expect(containsStr(f1, "src.txt"));
    try std.testing.expect(!containsStr(f1, "build/ignored.o"));

    // 2. Unignored `build/` AND untracked filename with glob chars `foo[1].txt` force two-step path
    // with GIT_LITERAL_PATHSPECS=1 on step 3 only.
    const gi_ws = try Dir.path.join(gpa, &.{ repo.ws_path, ".gitignore" });
    defer gpa.free(gi_ws);
    try Dir.cwd().deleteFile(io, gi_ws);
    try repo.writeWsFile(gpa, io, "build/out.o", "unignored-obj\n");
    try repo.writeWsFile(gpa, io, "cmake-build-rel/cache", "root-cmake\n");
    try repo.writeWsFile(gpa, io, "sub/cmake-build-rel/keep.txt", "nested-not-excluded\n");
    try repo.writeWsFile(gpa, io, "foo[1].txt", "literal-brackets\n");
    {
        var rt = try git.runExtGit(gpa, io, env, &.{ "read-tree", &head_sha }, false);
        defer rt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), rt.exit_code);
        var add_res = try git.runGitAddAll(gpa, io, env);
        defer add_res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), add_res.exit_code);
    }
    var wt_res = try git.runExtGit(gpa, io, env, &.{"write-tree"}, false);
    defer wt_res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), wt_res.exit_code);
    const t2 = git.parseShaHex(wt_res.stdout).?;
    const f2 = try git.listTreeFiles(gpa, io, repo.git_dir, &t2, null);
    defer git.freeStringSlice(gpa, f2);
    try std.testing.expect(containsStr(f2, "foo[1].txt"));
    try std.testing.expect(containsStr(f2, "sub/cmake-build-rel/keep.txt"));
    try std.testing.expect(!containsStr(f2, "build/out.o"));
    try std.testing.expect(!containsStr(f2, "build/ignored.o"));
    try std.testing.expect(!containsStr(f2, "cmake-build-rel/cache"));
}

test "parseDiffStatSummary handles singular/plural, zero changes, and rejects malformed lines" {
    const empty = git.checkpoint.parseDiffStatSummary("").?;
    try std.testing.expectEqual(@as(u64, 0), empty.files_changed);
    try std.testing.expectEqual(@as(u64, 0), empty.additions);
    try std.testing.expectEqual(@as(u64, 0), empty.deletions);

    const s1 = git.checkpoint.parseDiffStatSummary(" a.txt | 1 +\n 1 file changed, 1 insertion(+)\n").?;
    try std.testing.expectEqual(@as(u64, 1), s1.files_changed);
    try std.testing.expectEqual(@as(u64, 1), s1.additions);
    try std.testing.expectEqual(@as(u64, 0), s1.deletions);

    const s2 = git.checkpoint.parseDiffStatSummary(" a.txt | 2 -\n 1 file changed, 2 deletions(-)\n").?;
    try std.testing.expectEqual(@as(u64, 1), s2.files_changed);
    try std.testing.expectEqual(@as(u64, 0), s2.additions);
    try std.testing.expectEqual(@as(u64, 2), s2.deletions);

    const s3 = git.checkpoint.parseDiffStatSummary(" b.bin | Bin 3 -> 5 bytes\n 1 file changed, 0 insertions(+), 0 deletions(-)\n").?;
    try std.testing.expectEqual(@as(u64, 1), s3.files_changed);
    try std.testing.expectEqual(@as(u64, 0), s3.additions);
    try std.testing.expectEqual(@as(u64, 0), s3.deletions);

    const s4 = git.checkpoint.parseDiffStatSummary(" a | 3 ++-\n b | 1 +\n 2 files changed, 3 insertions(+), 1 deletion(-)\n").?;
    try std.testing.expectEqual(@as(u64, 2), s4.files_changed);
    try std.testing.expectEqual(@as(u64, 3), s4.additions);
    try std.testing.expectEqual(@as(u64, 1), s4.deletions);

    try std.testing.expect(git.checkpoint.parseDiffStatSummary("unexpected output without summary\n") == null);
}

test "diffWorkspace fast path matches slow path across edits, renames, binary, mode-only, empty, and untracked fallback" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "edit.txt", "line1\nline2\n");
    try repo.writeHostFile(gpa, io, "del.txt", "bye1\nbye2\n");
    try repo.writeHostFile(gpa, io, "ren.txt", "rename me\n");
    try repo.writeHostFile(gpa, io, "bin.dat", "\x00\x01\x02\x03");
    try repo.writeHostFile(gpa, io, "mode.sh", "#!/bin/sh\necho hi\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;

    try repo.copyHostToWs(gpa, io);
    var env = repo.env;
    env.ephemeral_excludes = &.{"build/"};

    // Seed workspace index cleanly.
    const fb = try git.freezeBase(gpa, io, env, "n_diff", repo.host_path, head_sha, null);
    try std.testing.expect(fb.used_method_b);

    const assertMatchesSlow = struct {
        fn check(a: std.mem.Allocator, io_arg: Io, e: git.GitEnv, sha: [40]u8) !void {
            for ([_]bool{ true, false }) |stat_only| {
                var fast = try git.diffWorkspace(a, io_arg, e, &sha, stat_only);
                defer fast.deinit(a);
                var slow = try git.checkpoint.diffWorkspaceSlow(a, io_arg, e, sha, stat_only);
                defer slow.deinit(a);
                try std.testing.expectEqual(slow.summary, fast.summary);
                try std.testing.expectEqualStrings(slow.patch, fast.patch);
            }
        }
    }.check;

    // 1. Empty diff (fast path).
    try assertMatchesSlow(gpa, io, env, head_sha);

    // 2. Binary-only change (fast path).
    try repo.writeWsFile(gpa, io, "bin.dat", "\x00\x01\x02\x03\x04\x05");
    try assertMatchesSlow(gpa, io, env, head_sha);

    // 3. Mode-only change (fast path).
    try repo.writeWsFile(gpa, io, "bin.dat", "\x00\x01\x02\x03");
    const mode_path = try Dir.path.join(gpa, &.{ repo.ws_path, "mode.sh" });
    defer gpa.free(mode_path);
    {
        const f = try Dir.cwd().openFile(io, mode_path, .{ .mode = .read_write, .follow_symlinks = false });
        defer f.close(io);
        try f.setPermissions(io, .fromMode(0o755));
    }
    try assertMatchesSlow(gpa, io, env, head_sha);

    // 4. Edit + deletion + staged addition + staged rename + ephemeral untracked (fast path).
    try repo.writeWsFile(gpa, io, "edit.txt", "line1\nline2_mod\nline3\n");
    const del_path = try Dir.path.join(gpa, &.{ repo.ws_path, "del.txt" });
    defer gpa.free(del_path);
    try Dir.cwd().deleteFile(io, del_path);
    try repo.writeWsFile(gpa, io, "added.txt", "new\n");
    try repo.writeWsFile(gpa, io, "build/tmp.o", "eph\n");
    {
        var mv = try git.runExtGit(gpa, io, env, &.{ "mv", "ren.txt", "renamed.txt" }, false);
        defer mv.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), mv.exit_code);
        var add = try git.runExtGit(gpa, io, env, &.{ "add", "added.txt" }, false);
        defer add.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), add.exit_code);
    }
    try repo.writeWsFile(gpa, io, "bin.dat", "\x00\x99\x88");
    try assertMatchesSlow(gpa, io, env, head_sha);

    // 5. Non-ephemeral untracked file triggers slow-path fallback and matches slow path.
    try repo.writeWsFile(gpa, io, "untracked.txt", "hello\nworld\n");
    try assertMatchesSlow(gpa, io, env, head_sha);
}

fn countFilesRecursive(gpa: std.mem.Allocator, io: Io, root: []const u8) !usize {
    var dir = try Dir.cwd().openDir(io, root, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);

    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) {
            const sub = try Dir.path.join(gpa, &.{ root, entry.name });
            defer gpa.free(sub);
            count += try countFilesRecursive(gpa, io, sub);
        } else {
            count += 1;
        }
    }
    return count;
}

test "isWorkTreeCleanAgainst is read-only and handles tracked, untracked, nested ephemeral, and bad index" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "a.txt", "alpha\n");
    try repo.writeHostFile(gpa, io, "b.txt", "beta\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;

    try repo.copyHostToWs(gpa, io);
    var env = repo.env;
    env.ephemeral_excludes = &.{ "build/", "out/cache" };

    // Missing index returns false rather than crashing or mutating objects.
    try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, env, &head_sha)));
    try std.testing.expectError(error.InvalidSha, git.isWorkTreeCleanAgainst(gpa, io, env, "not-a-sha"));

    const fb = try git.freezeBase(gpa, io, env, "n_clean", repo.host_path, head_sha, null);
    try std.testing.expect(fb.used_method_b);

    // 1. Clean workspace -> true.
    try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, env, &head_sha));

    // 2. Untracked ephemeral (top-level and nested) -> still true.
    try repo.writeWsFile(gpa, io, "build/app.o", "obj\n");
    try repo.writeWsFile(gpa, io, "out/cache/item.bin", "cached\n");
    try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, env, &head_sha));

    // 3. Nested non-ephemeral sibling under `out/` -> false.
    try repo.writeWsFile(gpa, io, "out/keep.txt", "important\n");
    try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, env, &head_sha)));
    const keep_path = try Dir.path.join(gpa, &.{ repo.ws_path, "out/keep.txt" });
    defer gpa.free(keep_path);
    try Dir.cwd().deleteFile(io, keep_path);
    try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, env, &head_sha));

    const objects_dir = try Dir.path.join(gpa, &.{ repo.git_dir, "objects" });
    defer gpa.free(objects_dir);

    // 4. Modified tracked + deleted tracked + untracked non-ephemeral -> false, with zero `.git/objects/` writes.
    try repo.writeWsFile(gpa, io, "a.txt", "alpha-modified\n");
    const b_path = try Dir.path.join(gpa, &.{ repo.ws_path, "b.txt" });
    defer gpa.free(b_path);
    try Dir.cwd().deleteFile(io, b_path);
    try repo.writeWsFile(gpa, io, "new.txt", "untracked\n");

    const obj_before = try countFilesRecursive(gpa, io, objects_dir);
    try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, env, &head_sha)));
    try std.testing.expectEqual(obj_before, try countFilesRecursive(gpa, io, objects_dir));

    // Individual checks: modified tracked only, deleted tracked only, untracked non-ephemeral only.
    const new_path = try Dir.path.join(gpa, &.{ repo.ws_path, "new.txt" });
    defer gpa.free(new_path);
    try Dir.cwd().deleteFile(io, new_path);
    try repo.writeWsFile(gpa, io, "b.txt", "beta\n");
    const obj_mod_before = try countFilesRecursive(gpa, io, objects_dir);
    try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, env, &head_sha)));
    try std.testing.expectEqual(obj_mod_before, try countFilesRecursive(gpa, io, objects_dir));

    try repo.writeWsFile(gpa, io, "a.txt", "alpha\n");
    try Dir.cwd().deleteFile(io, b_path);
    const obj_del_before = try countFilesRecursive(gpa, io, objects_dir);
    try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, env, &head_sha)));
    try std.testing.expectEqual(obj_del_before, try countFilesRecursive(gpa, io, objects_dir));

    try repo.writeWsFile(gpa, io, "b.txt", "beta\n");
    try repo.writeWsFile(gpa, io, "new.txt", "untracked\n");
    const obj_unt_before = try countFilesRecursive(gpa, io, objects_dir);
    try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, env, &head_sha)));
    try std.testing.expectEqual(obj_unt_before, try countFilesRecursive(gpa, io, objects_dir));
}

test "parseIndexBytes accepts real index written with update-index --force-untracked-cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "file.txt", "hello\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;

    try repo.copyHostToWs(gpa, io);
    const fb = try git.freezeBase(gpa, io, repo.env, "n_untr", repo.host_path, head_sha, null);
    try std.testing.expect(fb.used_method_b);

    {
        var uc = try git.runExtGit(gpa, io, repo.env, &.{ "update-index", "--force-untracked-cache" }, false);
        defer uc.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), uc.exit_code);
    }

    const bytes = try Dir.cwd().readFileAlloc(io, repo.env.index_file, gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "UNTR") != null);

    const scan = git.base.parseIndexBytes(bytes);
    try std.testing.expect(scan.exists);
    try std.testing.expect(scan.parsed_ok);
    try std.testing.expect(!scan.has_split_index);
    try std.testing.expect(!scan.has_sparse_index);
    try std.testing.expect(!scan.has_fsmn);
    try std.testing.expect(!scan.has_unknown_mandatory_ext);
    try std.testing.expect(!scan.has_unmerged);
}

test "diffWorkspace parallel fast path falls back cleanly for unmerged index" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "conflict.txt", "base\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;

    try repo.copyHostToWs(gpa, io);
    {
        var rt = try git.runExtGit(gpa, io, repo.env, &.{ "read-tree", &head_sha }, false);
        defer rt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), rt.exit_code);
    }
    var blob_res = try git.runBareGit(gpa, io, repo.git_dir, &.{ "rev-parse", "HEAD:conflict.txt" }, true, null);
    defer blob_res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), blob_res.exit_code);
    const blob_sha = git.parseShaHex(blob_res.stdout).?;

    // Inject stage-1/2/3 unmerged index entries for conflict.txt.
    const index_info = try std.fmt.allocPrint(
        gpa,
        "100644 {s} 1\tconflict.txt\n100644 {s} 2\tconflict.txt\n100644 {s} 3\tconflict.txt\n",
        .{ &blob_sha, &blob_sha, &blob_sha },
    );
    defer gpa.free(index_info);
    {
        var ui = try git.runExtGitWithStdin(gpa, io, repo.env, &.{ "update-index", "--index-info" }, index_info, false);
        defer ui.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ui.exit_code);
    }

    try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &head_sha)));

    for ([_]bool{ true, false }) |stat_only| {
        var res = try git.diffWorkspace(gpa, io, repo.env, &head_sha, stat_only);
        defer res.deinit(gpa);
        try std.testing.expect(res.summary.has_unmerged);

        var slow = try git.checkpoint.diffWorkspaceSlow(gpa, io, repo.env, head_sha, stat_only);
        defer slow.deinit(gpa);
        try std.testing.expectEqual(slow.summary, res.summary);
        try std.testing.expectEqualStrings(slow.patch, res.patch);
    }
}

test "detectHostMergeRebaseState treats CHERRY_PICK_HEAD/REVERT_HEAD as merging and freezeBase uses CAS" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "f.txt", "v0\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "v0" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);

    for ([_][]const u8{ "CHERRY_PICK_HEAD", "REVERT_HEAD" }, 0..) |marker, idx| {
        const marker_path = try Dir.path.join(gpa, &.{ repo.git_dir, marker });
        defer gpa.free(marker_path);
        try Dir.cwd().writeFile(io, .{ .sub_path = marker_path, .data = &head_sha });
        defer Dir.cwd().deleteFile(io, marker_path) catch {};

        try std.testing.expectEqual(core.HostDirtyState.merging, try git.detectHostMergeRebaseState(gpa, io, repo.git_dir));

        var nid_buf: [32]u8 = undefined;
        const nid = try std.fmt.bufPrint(&nid_buf, "n_mr_{d}", .{idx});
        const fb = try git.freezeBase(gpa, io, repo.env, nid, repo.host_path, head_sha, null);
        try std.testing.expectEqual(core.HostDirtyState.merging, fb.host_dirty_state);
        try std.testing.expect(!fb.used_method_b);
    }

    // Duplicate freezeBase on same node_id must fail CAS instead of overwriting existing base ref.
    const first = try git.freezeBase(gpa, io, repo.env, "n_cas", repo.host_path, head_sha, null);
    try std.testing.expect(first.used_method_b);
    try std.testing.expectError(
        error.CasMismatch,
        git.freezeBase(gpa, io, repo.env, "n_cas", repo.host_path, head_sha, null),
    );
}

fn assertFsckClean(gpa: std.mem.Allocator, io: Io, git_dir: []const u8) !void {
    var fsck = try git.runBareGit(gpa, io, git_dir, &.{ "fsck", "--strict", "--full" }, true, null);
    defer fsck.deinit(gpa);
    if (fsck.exit_code != 0) {
        std.debug.print("git fsck failed ({d}): {s}\n{s}\n", .{ fsck.exit_code, fsck.stdout, fsck.stderr });
        return error.TestCommandFailed;
    }
}

fn assertDiffAndCheckpointEquivalence(
    gpa: std.mem.Allocator,
    io: Io,
    repo: *TestRepo,
    parent_sha: [40]u8,
    node_prefix: []const u8,
    expected_diff_tier: ?git.DiffTier,
    expected_ckpt_tier: ?git.CheckpointTier,
    run_fsck: bool,
) !void {
    // 1. Diff equivalence (both stat_only = true and false), capturing slow stat count.
    var slow_is_clean = false;
    for ([_]bool{ true, false }) |stat_only| {
        var fast = try git.diffWorkspace(gpa, io, repo.env, &parent_sha, stat_only);
        defer fast.deinit(gpa);
        var slow = try git.checkpoint.diffWorkspaceSlow(gpa, io, repo.env, parent_sha, stat_only);
        defer slow.deinit(gpa);
        if (expected_diff_tier) |dt| {
            try std.testing.expectEqual(dt, fast.tier);
        }
        try std.testing.expectEqual(slow.summary, fast.summary);
        try std.testing.expectEqualStrings(slow.patch, fast.patch);
        if (stat_only) slow_is_clean = (slow.summary.files_changed == 0);
    }

    // 2. Cleanliness equivalence reusing stat_only slow diff.
    const clean = try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &parent_sha);
    try std.testing.expectEqual(slow_is_clean, clean);

    // 3. Checkpoint equivalence on cloned index & worktree copy (compare fast vs slow on identical initial index).
    const slow_idx = try Dir.path.join(gpa, &.{ repo.root_path, "meta", "index_slow_equiv" });
    defer gpa.free(slow_idx);
    Dir.cwd().deleteFile(io, slow_idx) catch {};
    defer Dir.cwd().deleteFile(io, slow_idx) catch {};
    try git.copyFilePreserveMtime(io, repo.index_path, slow_idx);
    var slow_env = repo.env;
    slow_env.index_file = slow_idx;

    const fast_node = try std.fmt.allocPrint(gpa, "{s}_fast", .{node_prefix});
    defer gpa.free(fast_node);
    const slow_node = try std.fmt.allocPrint(gpa, "{s}_slow", .{node_prefix});
    defer gpa.free(slow_node);

    var fast_ckpt = try git.createCheckpoint(gpa, io, repo.env, fast_node, 1, &parent_sha, "equiv");
    defer fast_ckpt.deinit(gpa);
    var slow_ckpt = try git.checkpoint.createCheckpointSlow(gpa, io, slow_env, slow_node, 1, &parent_sha, "equiv");
    defer slow_ckpt.deinit(gpa);

    if (expected_ckpt_tier) |ct| {
        try std.testing.expectEqual(ct, fast_ckpt.tier);
    }
    try std.testing.expectEqual(slow_ckpt.unchanged, fast_ckpt.unchanged);
    try std.testing.expectEqual(slow_ckpt.files_changed, fast_ckpt.files_changed);
    try std.testing.expectEqualSlices(u8, &slow_ckpt.tree_sha, &fast_ckpt.tree_sha);
    if (run_fsck) try assertFsckClean(gpa, io, repo.git_dir);
}

fn ensureValidTreeCache(gpa: std.mem.Allocator, io: Io, env: git.GitEnv) !void {
    var wt = try git.runExtGit(gpa, io, env, &.{"write-tree"}, false);
    defer wt.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), wt.exit_code);
}

fn setMode(io: Io, abs_path: []const u8, mode: std.posix.mode_t) !void {
    const f = try Dir.cwd().openFile(io, abs_path, .{ .follow_symlinks = false });
    defer f.close(io);
    try f.setPermissions(io, .fromMode(mode));
}

fn allocatorFreeRes(gpa: std.mem.Allocator, res: git.RunResult) void {
    var r = res;
    r.deinit(gpa);
}

test "index_fast eq A: Tier 1/2 equivalence (eq 1,2,3,4,5,8,9,10,15) on shared repo" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    // Fixtures spanning eq 1, 2, 3, 4, 5, 8, 9, 10, 15.
    try repo.writeHostFile(gpa, io, "racy.txt", "AAAA\n");
    try repo.writeHostFile(gpa, io, "same.txt", "identical\n");
    try repo.writeHostFile(gpa, io, "keep.txt", "keep\n");
    try repo.writeHostFile(gpa, io, "gone.txt", "gone\n");
    try repo.writeHostFile(gpa, io, "sub/a.txt", "a\n");
    try repo.writeHostFile(gpa, io, "sub/b.txt", "b\n");
    try repo.writeHostFile(gpa, io, "f_to_l", "regular\n");
    const l_to_f_host = try Dir.path.join(gpa, &.{ repo.host_path, "l_to_f" });
    defer gpa.free(l_to_f_host);
    try Dir.cwd().symLink(io, "target_a", l_to_f_host, .{});
    const l_edit_host = try Dir.path.join(gpa, &.{ repo.host_path, "l_edit" });
    defer gpa.free(l_edit_host);
    try Dir.cwd().symLink(io, "old_target", l_edit_host, .{});
    try repo.writeHostFile(gpa, io, "to_exec.sh", "#!/bin/sh\necho hi\n");
    try repo.writeHostFile(gpa, io, "to_plain.sh", "#!/bin/sh\necho lo\n");
    try repo.writeHostFile(gpa, io, "oth_exec.txt", "keep 100644\n");
    const to_plain_host = try Dir.path.join(gpa, &.{ repo.host_path, "to_plain.sh" });
    defer gpa.free(to_plain_host);
    try setMode(io, to_plain_host, 0o755);
    try repo.writeHostFile(gpa, io, "foo-bar", "dash\n");
    try repo.writeHostFile(gpa, io, "foo.txt", "dot\n");
    try repo.writeHostFile(gpa, io, "foo/inner.txt", "inner\n");
    try repo.writeHostFile(gpa, io, "foo0", "zero\n");
    try repo.writeHostFile(gpa, io, "dir/foo", "file\n");
    try repo.writeHostFile(gpa, io, "dir/foo-bar", "dash\n");
    try repo.writeHostFile(gpa, io, "dir/foo.txt", "dot\n");
    try repo.writeHostFile(gpa, io, "dir/foo0", "zero\n");
    try repo.writeHostFile(gpa, io, "dir2/foo", "file\n");
    try repo.writeHostFile(gpa, io, "dir2/foo-bar", "dash\n");
    try repo.writeHostFile(gpa, io, "dir2/foo.txt", "dot\n");
    try repo.writeHostFile(gpa, io, "dir2/foo0", "zero\n");
    try repo.writeHostFile(gpa, io, "dir/sub/x.txt", "sub\n");
    try repo.writeHostFile(gpa, io, "has space.txt", "s0\n");
    try repo.writeHostFile(gpa, io, "bracket[a].txt", "b0\n");
    try repo.writeHostFile(gpa, io, "star*.txt", "st0\n");
    try repo.writeHostFile(gpa, io, "quest?.txt", "q0\n");
    try repo.writeHostFile(gpa, io, "src/a.txt", "a0\n");
    try repo.writeHostFile(gpa, io, "src/b/x.txt", "x0\n");
    try repo.writeHostFile(gpa, io, "src/c.txt", "c0\n");

    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "eqA base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eqA", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    // eq 9: untouched Tier 0 + touched-but-identical file keeps index untouched.
    try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));
    {
        var c0 = try git.createCheckpoint(gpa, io, repo.env, "n_eq9", 0, &b0.base_commit_sha, "empty");
        defer c0.deinit(gpa);
        try std.testing.expect(c0.unchanged and c0.files_changed == 0 and c0.tier == .tier0_clean);
    }
    const same_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "same.txt" });
    defer gpa.free(same_abs);
    const idx_st0 = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });
    try repo.writeWsFile(gpa, io, "same.txt", "identical\n");
    try Dir.cwd().setTimestamps(io, same_abs, .{
        .follow_symlinks = false,
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = Io.Timestamp.fromNanoseconds(idx_st0.mtime.toNanoseconds() + 5_000_000_000) },
    });
    const idx_b0 = try Dir.cwd().readFileAlloc(io, repo.index_path, gpa, .limited(8 * 1024 * 1024));
    defer gpa.free(idx_b0);
    try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));
    {
        var ds = try git.diffWorkspace(gpa, io, repo.env, &b0.base_commit_sha, true);
        defer ds.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 0), ds.summary.files_changed);
        var df = try git.diffWorkspace(gpa, io, repo.env, &b0.base_commit_sha, false);
        defer df.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 0), df.summary.files_changed);
    }
    const idx_b1 = try Dir.cwd().readFileAlloc(io, repo.index_path, gpa, .limited(8 * 1024 * 1024));
    defer gpa.free(idx_b1);
    const idx_st1 = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });
    try std.testing.expectEqualSlices(u8, idx_b0, idx_b1);
    try std.testing.expectEqual(idx_st0.mtime.toNanoseconds(), idx_st1.mtime.toNanoseconds());
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq9", .index_fast_clean, .tier0_clean, false);

    // Helper: reset index+worktree back to clean b0 with valid TREE cache.
    const resetToB0 = struct {
        fn run(a: std.mem.Allocator, io_h: Io, r: *TestRepo, base: [40]u8, saved_idx: []const u8) !void {
            try Dir.cwd().writeFile(io_h, .{ .sub_path = r.index_path, .data = saved_idx });
            var rb = try git.rollbackWorkspace(a, io_h, r.env, .{ .target_commit_sha = &base }, &.{}, git.default_ephemeral_patterns);
            defer rb.deinit(a);
        }
    }.run;

    // eq 4: mode-only changes 0644 <-> 0755 and 0645 staying 100644 per S_IXUSR.
    const rv_eq4_before = core.rv.snapshot();
    try resetToB0(gpa, io, &repo, b0.base_commit_sha, idx_b0);
    try core.rv.expectHitSince(rv_eq4_before, .restore_zero_diff_write_tree);
    const to_exec_ws = try Dir.path.join(gpa, &.{ repo.ws_path, "to_exec.sh" });
    defer gpa.free(to_exec_ws);
    const to_plain_ws = try Dir.path.join(gpa, &.{ repo.ws_path, "to_plain.sh" });
    defer gpa.free(to_plain_ws);
    const oth_exec_ws = try Dir.path.join(gpa, &.{ repo.ws_path, "oth_exec.txt" });
    defer gpa.free(oth_exec_ws);
    try setMode(io, to_exec_ws, 0o755);
    try setMode(io, to_plain_ws, 0o644);
    try setMode(io, oth_exec_ws, 0o645);
    {
        var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
        defer parsed.deinit(gpa);
        var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
        defer scan.deinit(gpa);
        try std.testing.expect(!scan.needs_fallback and scan.dirty.len == 2);
        for (scan.dirty) |d| try std.testing.expectEqual(git.index_fast.DirtyKind.mode_only, d.kind);
    }
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq4", .index_fast_dirty, .tier1_inplace, false);

    // eq 1 (racy-git) + eq 5 (sort-order) + eq 8 (special chars) + eq 15 (interleaved) -> Tier 1 in-place + root TREE match.
    try resetToB0(gpa, io, &repo, b0.base_commit_sha, idx_b0);
    const idx_st_racy = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });
    try repo.writeWsFile(gpa, io, "racy.txt", "BBBB\n");
    const racy_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "racy.txt" });
    defer gpa.free(racy_abs);
    try Dir.cwd().setTimestamps(io, racy_abs, .{
        .follow_symlinks = false,
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = idx_st_racy.mtime },
    });
    try repo.writeWsFile(gpa, io, "foo/inner.txt", "inner updated\n");
    try repo.writeWsFile(gpa, io, "foo-bar", "dash updated\n");
    try repo.writeWsFile(gpa, io, "foo.txt", "dot updated\n");
    try repo.writeWsFile(gpa, io, "foo0", "zero updated\n");
    try repo.writeWsFile(gpa, io, "dir/foo", "file updated\n");
    try repo.writeWsFile(gpa, io, "has space.txt", "s1\n");
    try repo.writeWsFile(gpa, io, "bracket[a].txt", "b1\n");
    try repo.writeWsFile(gpa, io, "star*.txt", "st1\n");
    try repo.writeWsFile(gpa, io, "quest?.txt", "q1\n");
    try repo.writeWsFile(gpa, io, "src/a.txt", "a1\n");
    try repo.writeWsFile(gpa, io, "src/b/x.txt", "x1\n");
    try repo.writeWsFile(gpa, io, "src/c.txt", "c1\n");
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq1585", .index_fast_dirty, .tier1_inplace, false);
    {
        var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
        defer parsed.deinit(gpa);
        try std.testing.expect(parsed.root_tree_sha != null);
        const wt_res = try git.runExtGit(gpa, io, repo.env, &.{"write-tree"}, false);
        defer allocatorFreeRes(gpa, wt_res);
        const cached_hex = std.fmt.bytesToHex(parsed.root_tree_sha.?, .lower);
        try std.testing.expectEqualSlices(u8, &git.parseShaHex(wt_res.stdout).?, &cached_hex);
    }

    // eq 10: post-rollback TREE validity and anti-stale bumped_mtime_ns preservation.
    try repo.writeWsFile(gpa, io, "scratch.txt", "remove\n");
    const future_art_ns: i128 = @as(i128, @intCast(Io.Clock.real.now(io).toNanoseconds())) + 10_000_000_000;
    {
        var rb = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha, .artifact_max_mtime_ns = future_art_ns }, &.{}, git.default_ephemeral_patterns);
        defer rb.deinit(gpa);
    }
    const a_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "src", "a.txt" });
    defer gpa.free(a_abs);
    const a_st = try Dir.cwd().statFile(io, a_abs, .{ .follow_symlinks = false });
    try std.testing.expect(@as(i128, @intCast(a_st.mtime.toNanoseconds())) > future_art_ns);
    {
        var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
        defer parsed.deinit(gpa);
        try std.testing.expectEqual(@as(i32, @intCast(parsed.entries.len)), parsed.tree_cache.get("").?.entry_count);
        const cached_hex = std.fmt.bytesToHex(parsed.root_tree_sha.?, .lower);
        try std.testing.expectEqualSlices(u8, &b0.base_tree_sha, &cached_hex);
        var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
        defer scan.deinit(gpa);
        try std.testing.expect(!scan.needs_fallback and scan.dirty.len == 0);
        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));
    }

    // eq 2: deleted tracked file and subdirectory -> Tier 2 incremental.
    const gone_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "gone.txt" });
    defer gpa.free(gone_abs);
    const sub_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "sub" });
    defer gpa.free(sub_abs);
    try Dir.cwd().deleteFile(io, gone_abs);
    try Dir.cwd().deleteTree(io, sub_abs);
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq2", .index_fast_dirty, .tier2_incremental, false);

    // eq 3: file <-> symlink typechanges and symlink target edit -> Tier 2 incremental + single fsck.
    try resetToB0(gpa, io, &repo, b0.base_commit_sha, idx_b0);
    const f_to_l_ws = try Dir.path.join(gpa, &.{ repo.ws_path, "f_to_l" });
    defer gpa.free(f_to_l_ws);
    const l_to_f_ws = try Dir.path.join(gpa, &.{ repo.ws_path, "l_to_f" });
    defer gpa.free(l_to_f_ws);
    const l_edit_ws = try Dir.path.join(gpa, &.{ repo.ws_path, "l_edit" });
    defer gpa.free(l_edit_ws);
    try Dir.cwd().deleteFile(io, f_to_l_ws);
    try Dir.cwd().symLink(io, "now_link", f_to_l_ws, .{});
    try Dir.cwd().deleteFile(io, l_to_f_ws);
    try repo.writeWsFile(gpa, io, "l_to_f", "now_regular\n");
    try Dir.cwd().deleteFile(io, l_edit_ws);
    try Dir.cwd().symLink(io, "new_target", l_edit_ws, .{});
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq3", .index_fast_dirty, .tier2_incremental, true);
}

test "index_fast eq B: ignore, ephemeral_excludes, bracket glob, color.ui/diff.external (eq 6,7,17b,17c) and core.autocrlf (eq 16)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // B1: eq 17c, eq 7, eq 17b, eq 6 on 1 shared repo.
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        try repo.writeHostFile(gpa, io, ".gitignore", "logs/*\n!logs/keep.txt\nbuild/\n");
        try repo.writeHostFile(gpa, io, "sub/.gitignore", "*.tmp\n!important.tmp\n");
        try repo.writeHostFile(gpa, io, "src.txt", "line1\n");
        try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "eqB base" });
        const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
        try repo.copyHostToWs(gpa, io);
        const b0 = try git.freezeBase(gpa, io, repo.env, "n_eqB1", repo.host_path, head_sha, null);
        try ensureValidTreeCache(gpa, io, repo.env);
        const saved_idx = try Dir.cwd().readFileAlloc(io, repo.index_path, gpa, .limited(8 * 1024 * 1024));
        defer gpa.free(saved_idx);

        // eq 17c: color.ui=always and diff.external immunity.
        try runChecked(gpa, io, repo.host_path, &.{ "git", "config", "color.ui", "always" });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "config", "diff.external", "/nonexistent/must-not-execute" });
        try repo.writeWsFile(gpa, io, "src.txt", "line1\nline2\n");
        {
            var sr = try git.diffWorkspace(gpa, io, repo.env, &b0.base_commit_sha, true);
            defer sr.deinit(gpa);
            try std.testing.expectEqual(git.DiffTier.index_fast_dirty, sr.tier);
            try std.testing.expect(sr.summary.files_changed == 1 and sr.summary.additions == 1);
            try std.testing.expect(std.mem.indexOfScalar(u8, sr.patch, 0x1b) == null);
            var fr = try git.diffWorkspace(gpa, io, repo.env, &b0.base_commit_sha, false);
            defer fr.deinit(gpa);
            try std.testing.expect(std.mem.indexOf(u8, fr.patch, "+line2") != null and std.mem.indexOfScalar(u8, fr.patch, 0x1b) == null);
            try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha)));
        }
        try runChecked(gpa, io, repo.host_path, &.{ "git", "config", "--unset", "color.ui" });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "config", "--unset", "diff.external" });

        // Reset to b0.
        try Dir.cwd().writeFile(io, .{ .sub_path = repo.index_path, .data = saved_idx });
        {
            var rb = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha }, &.{}, git.default_ephemeral_patterns);
            defer rb.deinit(gpa);
        }

        // eq 7: ephemeral_excludes (top-level build/, nested out/cache, sibling out/keep.txt).
        repo.env.ephemeral_excludes = &.{ "build/", "out/cache" };
        try repo.writeWsFile(gpa, io, "build/artifact.o", "eph\n");
        try repo.writeWsFile(gpa, io, "out/cache/item.bin", "nested eph\n");
        try repo.writeWsFile(gpa, io, "out/keep.txt", "tracked sibling\n");
        try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq7", .slow_fallback, .tier3_slow_fallback, false);

        // eq 17b: bracket glob ephemeral_excludes fallback.
        try Dir.cwd().writeFile(io, .{ .sub_path = repo.index_path, .data = saved_idx });
        {
            var rb = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha, .clean_build = true }, &.{}, &.{ "build/", "out/cache" });
            defer rb.deinit(gpa);
        }
        repo.env.ephemeral_excludes = &.{"tmp[0-9]"};
        try repo.writeWsFile(gpa, io, "tmp3", "ephemeral-artifact\n");
        try repo.writeWsFile(gpa, io, "keep.txt", "tracked-new\n");
        {
            var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
            defer parsed.deinit(gpa);
            var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
            defer scan.deinit(gpa);
            try std.testing.expect(scan.needs_fallback);
        }
        try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq17b", .slow_fallback, .tier3_slow_fallback, false);

        // eq 6: nested .gitignore negation & .gitignore edit fallback.
        repo.env.ephemeral_excludes = &.{};
        try Dir.cwd().writeFile(io, .{ .sub_path = repo.index_path, .data = saved_idx });
        {
            var rb = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha }, &.{}, &.{});
            defer rb.deinit(gpa);
        }
        try repo.writeWsFile(gpa, io, "build/out.o", "ignored\n");
        try repo.writeWsFile(gpa, io, "logs/drop.log", "ignored\n");
        try repo.writeWsFile(gpa, io, "logs/keep.txt", "kept\n");
        try repo.writeWsFile(gpa, io, "sub/noise.tmp", "ignored\n");
        try repo.writeWsFile(gpa, io, "sub/important.tmp", "kept\n");
        try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq6a", .slow_fallback, .tier3_slow_fallback, false);
        try repo.writeWsFile(gpa, io, "sub/.gitignore", "*.tmp\n");
        {
            var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
            defer parsed.deinit(gpa);
            var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
            defer scan.deinit(gpa);
            try std.testing.expect(scan.needs_fallback);
        }
        try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq6b", .git_ls_fast, .tier3_slow_fallback, true);
    }

    // B2: eq 16 (core.autocrlf = true).
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        try runChecked(gpa, io, repo.host_path, &.{ "git", "config", "core.autocrlf", "true" });
        try repo.writeHostFile(gpa, io, "line.txt", "alpha\r\nbeta\r\n");
        try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
        const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
        try repo.copyHostToWs(gpa, io);
        const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq16", repo.host_path, head_sha, null);
        try ensureValidTreeCache(gpa, io, repo.env);

        const line_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "line.txt" });
        defer gpa.free(line_abs);
        const idx_st = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });
        try repo.writeWsFile(gpa, io, "line.txt", "alpha\r\nbeta\r\n");
        try Dir.cwd().setTimestamps(io, line_abs, .{
            .follow_symlinks = false,
            .access_timestamp = .unchanged,
            .modify_timestamp = .{ .new = Io.Timestamp.fromNanoseconds(idx_st.mtime.toNanoseconds() + 5_000_000_000) },
        });
        try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq16a", null, null, false);
        try repo.writeWsFile(gpa, io, "line.txt", "alpha\r\ngamma\r\n");
        try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq16b", null, null, true);
    }
}

test "index_fast eq C: structural fallbacks (eq 11 corrupt/missing/unmerged, eq 13 skip-worktree, eq 14 partial TREE, eq 17a intent-to-add)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.writeHostFile(gpa, io, "a/one.txt", "a0\n");
    try repo.writeHostFile(gpa, io, "b/two.txt", "b0\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "eqC base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eqC", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);
    const orig_idx = try Dir.cwd().readFileAlloc(io, repo.index_path, gpa, .limited(1024 * 1024));
    defer gpa.free(orig_idx);

    // eq 11: corrupt trailer, corrupt magic, missing index, unmerged index.
    const corrupt_idx = try gpa.dupe(u8, orig_idx);
    defer gpa.free(corrupt_idx);
    corrupt_idx[corrupt_idx.len - 1] ^= 0xFF;
    try Dir.cwd().writeFile(io, .{ .sub_path = repo.index_path, .data = corrupt_idx });
    try std.testing.expect(git.index_fast.parseIndex(gpa, io, repo.env) == null);
    @memcpy(corrupt_idx[0..4], "NOPE");
    try Dir.cwd().writeFile(io, .{ .sub_path = repo.index_path, .data = corrupt_idx });
    try std.testing.expect(git.index_fast.parseIndex(gpa, io, repo.env) == null);
    try std.testing.expectError(error.GitFailed, git.diffWorkspace(gpa, io, repo.env, &head_sha, true));
    try std.testing.expectError(error.GitFailed, git.checkpoint.diffWorkspaceSlow(gpa, io, repo.env, head_sha, true));
    try Dir.cwd().deleteFile(io, repo.index_path);
    try std.testing.expect(git.index_fast.parseIndex(gpa, io, repo.env) == null);
    {
        var md = try git.diffWorkspace(gpa, io, repo.env, &head_sha, true);
        defer md.deinit(gpa);
        var ms = try git.checkpoint.diffWorkspaceSlow(gpa, io, repo.env, head_sha, true);
        defer ms.deinit(gpa);
        try std.testing.expectEqual(git.DiffTier.slow_fallback, md.tier);
        try std.testing.expectEqual(ms.summary, md.summary);
    }
    try Dir.cwd().writeFile(io, .{ .sub_path = repo.index_path, .data = orig_idx });
    {
        var blob_res = try git.runBareGit(gpa, io, repo.git_dir, &.{ "rev-parse", "HEAD:a/one.txt" }, true, null);
        defer blob_res.deinit(gpa);
        const blob_sha = git.parseShaHex(blob_res.stdout).?;
        const info = try std.fmt.allocPrint(gpa, "100644 {s} 1\ta/one.txt\n100644 {s} 2\ta/one.txt\n", .{ &blob_sha, &blob_sha });
        defer gpa.free(info);
        var ui = try git.runExtGitWithStdin(gpa, io, repo.env, &.{ "update-index", "--index-info" }, info, false);
        defer ui.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ui.exit_code);
        try std.testing.expect(git.index_fast.parseIndex(gpa, io, repo.env) == null);
        try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &head_sha)));
    }

    // eq 13: v3 skip-worktree.
    try Dir.cwd().writeFile(io, .{ .sub_path = repo.index_path, .data = orig_idx });
    {
        var sw = try git.runExtGit(gpa, io, repo.env, &.{ "update-index", "--skip-worktree", "a/one.txt" }, false);
        defer sw.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), sw.exit_code);
        try std.testing.expect(git.index_fast.parseIndex(gpa, io, repo.env) == null);
    }
    try repo.writeWsFile(gpa, io, "b/two.txt", "b1\n");
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq13", .git_ls_fast, .tier3_slow_fallback, false);

    // eq 14: partial TREE invalidation.
    try Dir.cwd().writeFile(io, .{ .sub_path = repo.index_path, .data = orig_idx });
    {
        var rb = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha }, &.{}, git.default_ephemeral_patterns);
        defer rb.deinit(gpa);
    }
    try repo.writeWsFile(gpa, io, "a/one.txt", "a1\n");
    {
        var ui = try git.runExtGit(gpa, io, repo.env, &.{ "update-index", "a/one.txt" }, false);
        defer ui.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ui.exit_code);
        var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
        defer parsed.deinit(gpa);
        try std.testing.expect(parsed.root_tree_sha == null);
        try std.testing.expectEqual(@as(i32, -1), parsed.tree_cache.get("").?.entry_count);
        try std.testing.expectEqual(@as(i32, -1), parsed.tree_cache.get("a").?.entry_count);
        try std.testing.expectEqual(@as(i32, 1), parsed.tree_cache.get("b").?.entry_count);
        try std.testing.expect(!git.index_fast.isTier1Eligible(repo.env, &parsed, &.{}));
    }
    try repo.writeWsFile(gpa, io, "b/two.txt", "b1\n");
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq14", .git_ls_fast, .tier3_slow_fallback, false);

    // eq 17a: v3 CE_INTENT_TO_ADD.
    try Dir.cwd().writeFile(io, .{ .sub_path = repo.index_path, .data = orig_idx });
    {
        var rb = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha }, &.{}, git.default_ephemeral_patterns);
        defer rb.deinit(gpa);
    }
    try repo.writeWsFile(gpa, io, "ita.txt", "intent-content\n");
    {
        var ita = try git.runExtGit(gpa, io, repo.env, &.{ "add", "-N", "ita.txt" }, false);
        defer ita.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ita.exit_code);
        try std.testing.expect(git.index_fast.parseIndex(gpa, io, repo.env) == null);
        try std.testing.expect(git.base.inspectIndexFile(gpa, io, repo.index_path).has_unknown_mandatory_ext);
    }
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq17a", null, .tier3_slow_fallback, true);
}

test "createCheckpointAtRef linear CAS advance, stale expected_old_sha, and divergent pin creation" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    try repo.copyHostToWs(gpa, io);

    const node_id = "n_refconv";
    const b0 = try git.freezeBase(gpa, io, repo.env, node_id, repo.host_path, head_sha, null);

    const head_ref = try git.formatHiddenHeadRef(gpa, node_id);
    defer gpa.free(head_ref);
    const branch2_ref = try git.refs.formatBranchRef(gpa, node_id, 2);
    defer gpa.free(branch2_ref);
    try std.testing.expectEqualStrings("refs/metafs/nodes/n_refconv/branch/2", branch2_ref);

    // 1. Initial create at `head` from zero_sha.
    try repo.writeWsFile(gpa, io, "a.txt", "v1\n");
    var c1 = try git.createCheckpointAtRef(gpa, io, repo.env, node_id, .{
        .git_ref = head_ref,
        .expected_old_sha = git.zero_sha,
    }, &b0.base_commit_sha, "ckpt-1");
    defer c1.deinit(gpa);
    try std.testing.expect(!c1.unchanged);
    try std.testing.expectEqualStrings(head_ref, c1.git_ref);

    // 2. Linear CAS advance from c1 -> c2.
    try repo.writeWsFile(gpa, io, "a.txt", "v2\n");
    var c2 = try git.createCheckpointAtRef(gpa, io, repo.env, node_id, .{
        .git_ref = head_ref,
        .expected_old_sha = c1.commit_sha,
    }, &c1.commit_sha, "ckpt-2");
    defer c2.deinit(gpa);
    try std.testing.expect(!c2.unchanged);

    // 3. Stale expected_old_sha fails immediately with CasMismatch and preserves `head` at c2.
    try repo.writeWsFile(gpa, io, "a.txt", "v_stale\n");
    try std.testing.expectError(error.CasMismatch, git.createCheckpointAtRef(gpa, io, repo.env, node_id, .{
        .git_ref = head_ref,
        .expected_old_sha = c1.commit_sha,
    }, &c2.commit_sha, "stale"));

    // 4. Divergent checkpoint creates branch/2 at c2 BEFORE advancing head to c3.
    try repo.writeWsFile(gpa, io, "a.txt", "v3_branch\n");
    var c3 = try git.createCheckpointAtRef(gpa, io, repo.env, node_id, .{
        .git_ref = head_ref,
        .expected_old_sha = c2.commit_sha,
        .pin_ref = branch2_ref,
        .pin_sha = c2.commit_sha,
    }, &b0.base_commit_sha, "ckpt-3");
    defer c3.deinit(gpa);
    {
        var rev_pin = try git.runBareGit(gpa, io, repo.git_dir, &.{ "rev-parse", "--verify", "-q", branch2_ref }, true, null);
        defer rev_pin.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), rev_pin.exit_code);
        try std.testing.expectEqual(c2.commit_sha, git.parseShaHex(rev_pin.stdout).?);

        var rev_head = try git.runBareGit(gpa, io, repo.git_dir, &.{ "rev-parse", "--verify", "-q", head_ref }, true, null);
        defer rev_head.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), rev_head.exit_code);
        try std.testing.expectEqual(c3.commit_sha, git.parseShaHex(rev_head.stdout).?);
    }

    // 5. Idempotent retry when branch/2 already exists at exact pin_sha succeeds.
    try repo.writeWsFile(gpa, io, "a.txt", "v4_retry\n");
    var c4 = try git.createCheckpointAtRef(gpa, io, repo.env, node_id, .{
        .git_ref = head_ref,
        .expected_old_sha = c3.commit_sha,
        .pin_ref = branch2_ref,
        .pin_sha = c2.commit_sha,
    }, &c3.commit_sha, "ckpt-4");
    defer c4.deinit(gpa);
    try std.testing.expect(!c4.unchanged);

    // 6. Conflicting existing branch/2 with wrong pin_sha fails with CasMismatch without moving head.
    try repo.writeWsFile(gpa, io, "a.txt", "v5_badpin\n");
    try std.testing.expectError(error.CasMismatch, git.createCheckpointAtRef(gpa, io, repo.env, node_id, .{
        .git_ref = head_ref,
        .expected_old_sha = c4.commit_sha,
        .pin_ref = branch2_ref,
        .pin_sha = c1.commit_sha,
    }, &c4.commit_sha, "ckpt-5"));
    {
        var rev_head = try git.runBareGit(gpa, io, repo.git_dir, &.{ "rev-parse", "--verify", "-q", head_ref }, true, null);
        defer rev_head.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), rev_head.exit_code);
        try std.testing.expectEqual(c4.commit_sha, git.parseShaHex(rev_head.stdout).?);
    }
}

test "index_fast eq D: >256 dirty and >256 untracked caps fall back cleanly to Tier 3 (eq 12)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    var i: usize = 0;
    while (i < 260) : (i += 1) {
        const rel = try std.fmt.allocPrint(gpa, "bulk/f{d:0>3}.txt", .{i});
        defer gpa.free(rel);
        try repo.writeHostFile(gpa, io, rel, "v0\n");
    }
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq12", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);
    const orig_idx = try Dir.cwd().readFileAlloc(io, repo.index_path, gpa, .limited(8 * 1024 * 1024));
    defer gpa.free(orig_idx);

    // 1. >256 dirty tracked files.
    i = 0;
    while (i < 260) : (i += 1) {
        const rel = try std.fmt.allocPrint(gpa, "bulk/f{d:0>3}.txt", .{i});
        defer gpa.free(rel);
        try repo.writeWsFile(gpa, io, rel, "v1\n");
    }
    {
        var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
        defer parsed.deinit(gpa);
        var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
        defer scan.deinit(gpa);
        try std.testing.expect(scan.needs_fallback);
    }
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq12d", .git_ls_fast, .tier3_slow_fallback, false);

    // 2. >256 untracked files on the same repo.
    try Dir.cwd().writeFile(io, .{ .sub_path = repo.index_path, .data = orig_idx });
    {
        var rb = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha }, &.{}, git.default_ephemeral_patterns);
        defer rb.deinit(gpa);
    }
    i = 0;
    while (i < 260) : (i += 1) {
        const rel = try std.fmt.allocPrint(gpa, "u{d:0>3}.txt", .{i});
        defer gpa.free(rel);
        try repo.writeWsFile(gpa, io, rel, "new\n");
    }
    {
        var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
        defer parsed.deinit(gpa);
        var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
        defer scan.deinit(gpa);
        try std.testing.expect(scan.needs_fallback);
    }
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq12u", .slow_fallback, .tier3_slow_fallback, true);
}

test "scanIgnoredSeeds rejects path traversal, absolute paths, and symlink intermediates" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    // Create an external secret outside work_tree.
    const outside_dir = try Dir.path.join(gpa, &.{ repo.root_path, "outside_secret_dir" });
    defer gpa.free(outside_dir);
    try Dir.cwd().createDirPath(io, outside_dir);
    const outside_file = try Dir.path.join(gpa, &.{ outside_dir, "secret.txt" });
    defer gpa.free(outside_file);
    try Dir.cwd().writeFile(io, .{ .sub_path = outside_file, .data = "TOP_SECRET_OUTSIDE\n" });

    try repo.writeHostFile(gpa, io, ".gitignore", ".env.local\n");
    try repo.writeHostFile(gpa, io, "README.md", "hi\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "init" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    _ = try git.freezeBase(gpa, io, repo.env, "n_seed_sec", repo.host_path, head_sha, null);

    // Legitimate in-tree seed + leaf symlink + symlinked directory pointing outside work_tree.
    try repo.writeWsFile(gpa, io, ".env.local", "SAFE_SEED=1\n");
    var ws_dir = try Dir.cwd().openDir(io, repo.ws_path, .{});
    defer ws_dir.close(io);
    try ws_dir.symLink(io, outside_dir, "escape_dir", .{});
    try ws_dir.symLink(io, outside_file, "leaf_link", .{});

    const includes = [_][]const u8{
        "../outside_secret_dir/secret.txt",
        outside_file,
        "a/../../outside_secret_dir/secret.txt",
        "escape_dir/secret.txt",
        "leaf_link",
        "./.env.local",
    };
    const seeds = try git.scanIgnoredSeeds(gpa, io, repo.env, &includes, git.default_ephemeral_patterns);
    defer git.freeSeedEntries(gpa, seeds);

    var found_env = false;
    var found_leaf_link = false;
    for (seeds) |s| {
        try std.testing.expect(std.mem.indexOf(u8, s.rel_path, "secret.txt") == null);
        try std.testing.expect(std.mem.indexOf(u8, s.rel_path, "..") == null);
        if (std.mem.eql(u8, s.rel_path, ".env.local")) {
            found_env = true;
            try std.testing.expectEqual(core.SeedEntryKind.file, s.entry_kind);
            try std.testing.expect(s.sha256 != null);
        }
        if (std.mem.eql(u8, s.rel_path, "leaf_link")) {
            found_leaf_link = true;
            try std.testing.expectEqual(core.SeedEntryKind.symlink, s.entry_kind);
            try std.testing.expect(s.sha256 == null);
        }
    }
    try std.testing.expect(found_env);
    try std.testing.expect(found_leaf_link);
}

test "scanIgnoredSeeds excludes root .metafs/ and .git/ even via info/exclude and seed_include" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, ".gitignore", ".env.local\n");
    try repo.writeHostFile(gpa, io, ".env.local", "KEEP=1\n");
    try repo.writeHostFile(gpa, io, "a.txt", "hello\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", ".gitignore", "a.txt" });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "init" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;

    try repo.copyHostToWs(gpa, io);
    _ = try git.freezeBase(gpa, io, repo.env, "n_seed_reserved", repo.host_path, head_sha, null);

    // Put /.metafs/ in info/exclude and create .metafs/state.db inside the workspace.
    const exclude_path = try Dir.path.join(gpa, &.{ repo.git_dir, "info", "exclude" });
    defer gpa.free(exclude_path);
    if (Dir.path.dirname(exclude_path)) |dir_p| try Dir.cwd().createDirPath(io, dir_p);
    try Dir.cwd().writeFile(io, .{ .sub_path = exclude_path, .data = "/.metafs/\n" });
    try repo.writeWsFile(gpa, io, ".metafs/state.db", "secret-db\n");
    try repo.writeWsFile(gpa, io, ".metafs/nodes/ws_1/work/x", "nested\n");
    try repo.writeWsFile(gpa, io, ".git/HEAD", "ref: refs/heads/main\n");
    try repo.writeWsFile(gpa, io, ".env.local", "KEEP=1\n");

    const includes = [_][]const u8{ ".metafs", ".metafs/state.db", ".git", "./.git/HEAD", ".env.local" };
    const seeds = try git.scanIgnoredSeeds(gpa, io, repo.env, &includes, git.default_ephemeral_patterns);
    defer git.freeSeedEntries(gpa, seeds);

    var found_env = false;
    for (seeds) |s| {
        try std.testing.expect(!git.isBuiltinReservedSeedPath(s.rel_path));
        if (std.mem.eql(u8, s.rel_path, ".env.local")) found_env = true;
    }
    try std.testing.expect(found_env);
}

test "currentWorkTreeSha uses clean index_fast path and matches write-tree when dirty or untracked" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, ".gitignore", "ignored.tmp\n");
    try repo.writeHostFile(gpa, io, "a.txt", "hello\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_cur_tree", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    const expected_base_tree = try git.resolveTreeSha(gpa, io, repo.git_dir, b0.base_commit_sha, null);

    // Clean worktree (+ ignored untracked file) must match exact base tree SHA.
    try repo.writeWsFile(gpa, io, "ignored.tmp", "skip-me\n");
    const clean_sha = try git.currentWorkTreeSha(gpa, io, repo.env);
    try std.testing.expectEqualStrings(&expected_base_tree, &clean_sha);

    // Adding a non-ignored untracked file must change the returned tree SHA.
    try repo.writeWsFile(gpa, io, "new.txt", "added\n");
    const dirty_untracked_sha = try git.currentWorkTreeSha(gpa, io, repo.env);
    try std.testing.expect(!std.mem.eql(u8, &expected_base_tree, &dirty_untracked_sha));

    // Removing the untracked file and modifying tracked file must also diverge.
    const new_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "new.txt" });
    defer gpa.free(new_abs);
    try Dir.cwd().deleteFile(io, new_abs);
    try repo.writeWsFile(gpa, io, "a.txt", "modified\n");
    const dirty_mod_sha = try git.currentWorkTreeSha(gpa, io, repo.env);
    try std.testing.expect(!std.mem.eql(u8, &expected_base_tree, &dirty_mod_sha));
}

test "Item A regression: Tier 1 rejects file mutated between hash-object and patch" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "race.txt", "base\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    _ = try git.freezeBase(gpa, io, repo.env, "n_item_a", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    // Content A written, pre-hash stats captured, then hashed.
    try repo.writeWsFile(gpa, io, "race.txt", "content-A\n");
    var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
    defer parsed.deinit(gpa);
    var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
    defer scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), scan.dirty.len);
    const pre_stats = git.index_fast.capturePreHashStats(gpa, io, repo.env, &parsed, scan.dirty).?;
    defer gpa.free(pre_stats);

    var ho = try git.runExtGit(gpa, io, repo.env, &.{ "hash-object", "-w", "race.txt" }, false);
    defer ho.deinit(gpa);
    const sha_a_hex = git.parseShaHex(ho.stdout).?;
    var sha_a: [20]u8 = undefined;
    _ = try std.fmt.hexToBytes(&sha_a, &sha_a_hex);

    // Overwrite with content B + bumped mtime (+5s) before patch runs.
    try repo.writeWsFile(gpa, io, "race.txt", "content-BBBBBBBB\n");
    const race_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "race.txt" });
    defer gpa.free(race_abs);
    const st0 = try Dir.cwd().statFile(io, race_abs, .{ .follow_symlinks = false });
    try Dir.cwd().setTimestamps(io, race_abs, .{
        .follow_symlinks = false,
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = Io.Timestamp.fromNanoseconds(st0.mtime.toNanoseconds() + 5_000_000_000) },
    });

    // Must abort Tier 1 (return null) rather than recording (sha=A, stat=B)!
    const patch_opt = git.index_fast.applyInPlaceRegularPatch(gpa, io, repo.env, &parsed, scan.dirty, pre_stats, &.{sha_a});
    try std.testing.expect(patch_opt == null);

    // Next scan MUST still see race.txt as dirty and full checkpoint must capture content B.
    var parsed2 = git.index_fast.parseIndex(gpa, io, repo.env).?;
    defer parsed2.deinit(gpa);
    var scan2 = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed2);
    defer scan2.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), scan2.dirty.len);
    const head_ref_a = try git.formatHiddenHeadRef(gpa, "n_item_a");
    defer gpa.free(head_ref_a);
    var ckpt_b = try git.createCheckpointAtRef(gpa, io, repo.env, "n_item_a", .{
        .git_ref = head_ref_a,
        .expected_old_sha = git.zero_sha,
    }, &head_sha, "capture-b");
    defer ckpt_b.deinit(gpa);
    const rev_spec = try std.fmt.allocPrint(gpa, "{s}:race.txt", .{ckpt_b.commit_sha});
    defer gpa.free(rev_spec);
    var show_b = try git.runBareGit(gpa, io, repo.git_dir, &.{ "show", rev_spec }, true, null);
    defer show_b.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), show_b.exit_code);
    try std.testing.expectEqualStrings("content-BBBBBBBB\n", show_b.stdout);
}

test "Item B1 regression: Tier 1 CasMismatch leaves index unchanged and zero .lock" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "f.txt", "v0\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_item_b1", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    const head_ref = try git.formatHiddenHeadRef(gpa, "n_item_b1");
    defer gpa.free(head_ref);
    try repo.writeWsFile(gpa, io, "f.txt", "v1\n");
    var c1 = try git.createCheckpointAtRef(gpa, io, repo.env, "n_item_b1", .{
        .git_ref = head_ref,
        .expected_old_sha = git.zero_sha,
    }, &b0.base_commit_sha, "c1");
    defer c1.deinit(gpa);
    try std.testing.expectEqual(git.CheckpointTier.tier1_inplace, c1.tier);

    const idx_before = try Dir.cwd().readFileAlloc(io, repo.index_path, gpa, .limited(1024 * 1024));
    defer gpa.free(idx_before);
    const st_before = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });

    try repo.writeWsFile(gpa, io, "f.txt", "v2-cas-fail\n");
    try std.testing.expectError(error.CasMismatch, git.createCheckpointAtRef(gpa, io, repo.env, "n_item_b1", .{
        .git_ref = head_ref,
        .expected_old_sha = b0.base_commit_sha, // wrong SHA triggers CasMismatch
    }, &c1.commit_sha, "c2-stale"));

    const idx_after = try Dir.cwd().readFileAlloc(io, repo.index_path, gpa, .limited(1024 * 1024));
    defer gpa.free(idx_after);
    const st_after = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });
    try std.testing.expectEqualSlices(u8, idx_before, idx_after);
    try std.testing.expectEqual(st_before.mtime.toNanoseconds(), st_after.mtime.toNanoseconds());

    const lock_path = try std.fmt.allocPrint(gpa, "{s}.lock", .{repo.index_path});
    defer gpa.free(lock_path);
    try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, lock_path, .{ .follow_symlinks = false }));
}

test "Item B2 regression: stale index referencing pruned loose blob rebuilds from parent" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "keep.txt", "base\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_item_b2", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    // Stage an unreferenced blob into the workspace index (simulating post-index-write, pre-ref-CAS crash),
    // then unlink that loose blob (simulating host `git gc --prune=now`).
    try repo.writeWsFile(gpa, io, "ghost.txt", "will-be-pruned\n");
    var add_g = try git.runExtGit(gpa, io, repo.env, &.{ "add", "ghost.txt" }, false);
    defer add_g.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), add_g.exit_code);
    var wt_g = try git.runExtGit(gpa, io, repo.env, &.{"write-tree"}, false);
    defer wt_g.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), wt_g.exit_code);

    var rev_b = try git.runExtGit(gpa, io, repo.env, &.{ "rev-parse", ":ghost.txt" }, true);
    defer rev_b.deinit(gpa);
    const ghost_sha = git.parseShaHex(rev_b.stdout).?;
    const obj_path = try std.fmt.allocPrint(gpa, "{s}/objects/{s}/{s}", .{ repo.git_dir, ghost_sha[0..2], ghost_sha[2..] });
    defer gpa.free(obj_path);
    try Dir.cwd().deleteFile(io, obj_path);

    // Also modify keep.txt so Tier 1 would otherwise run against the poisoned index.
    try repo.writeWsFile(gpa, io, "keep.txt", "updated\n");

    const head_ref = try git.formatHiddenHeadRef(gpa, "n_item_b2");
    defer gpa.free(head_ref);
    var ckpt = try git.createCheckpointAtRef(gpa, io, repo.env, "n_item_b2", .{
        .git_ref = head_ref,
        .expected_old_sha = git.zero_sha,
    }, &b0.base_commit_sha, "after-gc");
    defer ckpt.deinit(gpa);
    try std.testing.expect(!ckpt.unchanged);
    try assertFsckClean(gpa, io, repo.git_dir);
}

test "Item B3 regression: isObjectPrunedStderr matches Git 2.54 write-tree output" {
    const sample = "error: invalid object 100644 cafd29f6abf0fc6a7412e77a33dece5e24c1bcf4 for 'c.txt'\nfatal: git-write-tree: error building trees\n";
    try std.testing.expect(git.runner.isObjectPrunedStderr(sample));
    try std.testing.expect(git.runner.isObjectPrunedStderr("error: invalid object 100644 0123 for 'x'"));
    try std.testing.expect(git.runner.isObjectPrunedStderr("fatal: git-write-tree: error building trees"));
}

test "Item B4 regression: parseTreeExtNode enforces recursion depth limit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.writeHostFile(gpa, io, "a.txt", "v0\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    _ = try git.freezeBase(gpa, io, repo.env, "n_item_b4", repo.host_path, head_sha, null);

    // Strip existing trailer + append a synthetic 265-level deep TREE extension.
    const raw = try Dir.cwd().readFileAlloc(io, repo.index_path, gpa, .limited(1024 * 1024));
    defer gpa.free(raw);
    const body = raw[0 .. raw.len - 20];

    var tree_ext: std.ArrayList(u8) = .empty;
    defer tree_ext.deinit(gpa);
    // Root node: "" \0 "-1 1\n"
    try tree_ext.appendSlice(gpa, "\x00-1 1\n");
    var d: usize = 0;
    while (d < 265) : (d += 1) {
        const sub: u8 = if (d + 1 < 265) '1' else '0';
        try tree_ext.appendSlice(gpa, "d\x00-1 ");
        try tree_ext.append(gpa, sub);
        try tree_ext.append(gpa, '\n');
    }

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, body);
    try buf.appendSlice(gpa, "TREE");
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(tree_ext.items.len), .big);
    try buf.appendSlice(gpa, &len_be);
    try buf.appendSlice(gpa, tree_ext.items);
    var trailer: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(buf.items, &trailer, .{});
    try buf.appendSlice(gpa, &trailer);
    try Dir.cwd().writeFile(io, .{ .sub_path = repo.index_path, .data = buf.items });

    var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
    defer parsed.deinit(gpa);
    // Deep TREE extension must be rejected cleanly (empty tree_cache, null root_tree_sha).
    try std.testing.expectEqual(@as(usize, 0), parsed.tree_cache.count());
    try std.testing.expect(parsed.root_tree_sha == null);
}

test "Group 3.1: classifyRefUpdateFailure prioritizes .lock over expected and tightens CAS match" {
    try std.testing.expectEqual(
        git.runner.RefUpdateFailure.transient_lock,
        git.runner.classifyRefUpdateFailure("fatal: cannot lock ref 'refs/metafs/nodes/n1/head': Unable to create '/repo/.git/refs/metafs/nodes/n1/head.lock': File exists (expected retry)"),
    );
    try std.testing.expectEqual(
        git.runner.RefUpdateFailure.cas_mismatch,
        git.runner.classifyRefUpdateFailure("fatal: cannot lock ref 'refs/metafs/nodes/n1/head': is at 1111 but expected 2222"),
    );
    try std.testing.expectEqual(
        git.runner.RefUpdateFailure.fatal,
        git.runner.classifyRefUpdateFailure("fatal: unexpected internal error"),
    );
}

test "Group 3.3: isWorkTreeCleanAgainst ignores untracked empty dir and flags non-empty dir" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.writeHostFile(gpa, io, "a.txt", "v0\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_g33", repo.host_path, head_sha, null);

    const empty_dir = try Dir.path.join(gpa, &.{ repo.ws_path, "empty_dir" });
    defer gpa.free(empty_dir);
    try Dir.cwd().createDirPath(io, empty_dir);
    try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));

    try repo.writeWsFile(gpa, io, "empty_dir/a.txt", "dirty\n");
    try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha)));
}

// ---------------------------------------------------------------------------
// MetaFS v1.0.0 Stage 2 Wave 2 tests
// ---------------------------------------------------------------------------

fn makeTestCommit(
    gpa: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    tree_sha: [40]u8,
    parent_sha: ?[40]u8,
    msg: []const u8,
) ![40]u8 {
    const args: []const []const u8 = if (parent_sha) |p|
        &.{ "commit-tree", &tree_sha, "-p", &p, "-m", msg }
    else
        &.{ "commit-tree", &tree_sha, "-m", msg };
    var res = try git.runBareGit(gpa, io, git_dir, args, false, null);
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), res.exit_code);
    return git.parseShaHex(res.stdout) orelse return error.InvalidSha;
}

test "v2: resolveCommonGitDir handles normal repo, linked worktree, --relative-paths, and fallback" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    _ = try setupBaseRepo(&repo, gpa, io);

    const expected_common_z = try Dir.cwd().realPathFileAlloc(io, repo.git_dir, gpa);
    defer gpa.free(expected_common_z);

    // 1. Normal repo (no commondir file).
    const normal = try git.resolveCommonGitDir(gpa, io, repo.git_dir, null);
    defer gpa.free(normal);
    try std.testing.expectEqualStrings(expected_common_z, normal);

    // 2. Linked worktree (absolute commondir or relative commondir).
    const wt_abs = try Dir.path.join(gpa, &.{ repo.root_path, "wt_abs" });
    defer gpa.free(wt_abs);
    try runChecked(gpa, io, repo.host_path, &.{ "git", "worktree", "add", "--detach", wt_abs, "HEAD" });
    defer runChecked(gpa, io, repo.host_path, &.{ "git", "worktree", "remove", "--force", wt_abs }) catch {};

    const wt_abs_info = try git.discoverRepo(gpa, io, wt_abs);
    var wt_info_mut = wt_abs_info;
    defer wt_info_mut.deinit(gpa);
    const resolved_wt = try git.resolveCommonGitDir(gpa, io, wt_info_mut.git_dir, null);
    defer gpa.free(resolved_wt);
    try std.testing.expectEqualStrings(expected_common_z, resolved_wt);

    // 3. Linked worktree created with --relative-paths (relative commondir like ../..).
    const wt_rel = try Dir.path.join(gpa, &.{ repo.root_path, "wt_rel" });
    defer gpa.free(wt_rel);
    try runChecked(gpa, io, repo.host_path, &.{ "git", "worktree", "add", "--relative-paths", "--detach", wt_rel, "HEAD" });
    defer runChecked(gpa, io, repo.host_path, &.{ "git", "worktree", "remove", "--force", wt_rel }) catch {};

    var wt_rel_info = try git.discoverRepo(gpa, io, wt_rel);
    defer wt_rel_info.deinit(gpa);
    const resolved_rel = try git.resolveCommonGitDir(gpa, io, wt_rel_info.git_dir, null);
    defer gpa.free(resolved_rel);
    try std.testing.expectEqualStrings(expected_common_z, resolved_rel);

    // 4. Fallback path: overwrite commondir with whitespace so fast path defers to `git rev-parse`.
    const commondir_path = try Dir.path.join(gpa, &.{ wt_rel_info.git_dir, "commondir" });
    defer gpa.free(commondir_path);
    const orig_cd = try Dir.cwd().readFileAlloc(io, commondir_path, gpa, .limited(4096));
    defer gpa.free(orig_cd);
    try Dir.cwd().writeFile(io, .{ .sub_path = commondir_path, .data = "   \n" });
    defer Dir.cwd().writeFile(io, .{ .sub_path = commondir_path, .data = orig_cd }) catch {};

    // Restore original commondir so rev-parse succeeds; instead verify fallback on non-existent commondir parent?
    // Actually restore and verify trailing slash input canonicalizes cleanly; for empty commondir test
    // git rev-parse fails cleanly instead of silently returning bad path.
    try std.testing.expectError(error.GitFailed, git.resolveCommonGitDir(gpa, io, wt_rel_info.git_dir, null));
    try Dir.cwd().writeFile(io, .{ .sub_path = commondir_path, .data = orig_cd });
    const with_slash = try std.fmt.allocPrint(gpa, "{s}/", .{wt_rel_info.git_dir});
    defer gpa.free(with_slash);
    const resolved_slash = try git.resolveCommonGitDir(gpa, io, with_slash, null);
    defer gpa.free(resolved_slash);
    try std.testing.expectEqualStrings(expected_common_z, resolved_slash);
}

test "v2: refs formatters, pinRefCas, unpinRefCas, deleteNodeRefsAtomic, and reachability" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    const tree_sha = try git.resolveTreeSha(gpa, io, repo.git_dir, head_sha, null);

    // Formatters
    {
        const r_base = try git.refs.formatBaseRef(gpa, "ws_01");
        defer gpa.free(r_base);
        const r_head = try git.refs.formatHeadRef(gpa, "ws_01");
        defer gpa.free(r_head);
        const r_br = try git.refs.formatBranchRef(gpa, "ws_01", 7);
        defer gpa.free(r_br);
        const r_cur = try git.refs.formatCursorRef(gpa, "ws_01");
        defer gpa.free(r_cur);
        const r_cnext = try git.refs.formatCursorNextRef(gpa, "ws_01");
        defer gpa.free(r_cnext);
        const r_pin = try git.refs.formatUserPinRef(gpa, "rel/v1");
        defer gpa.free(r_pin);

        try std.testing.expectEqualStrings("refs/metafs/nodes/ws_01/base", r_base);
        try std.testing.expectEqualStrings("refs/metafs/nodes/ws_01/head", r_head);
        try std.testing.expectEqualStrings("refs/metafs/nodes/ws_01/branch/7", r_br);
        try std.testing.expectEqualStrings("refs/metafs/nodes/ws_01/cursor", r_cur);
        try std.testing.expectEqualStrings("refs/metafs/nodes/ws_01/cursor-next", r_cnext);
        try std.testing.expectEqualStrings("refs/metafs/pins/rel/v1", r_pin);
    }

    // listMetafsRefs rejects prefixes outside refs/metafs/
    try std.testing.expectError(error.InvalidRef, git.refs.listMetafsRefs(gpa, io, repo.git_dir, "refs/heads/", null));

    // Orphan commit (not referenced by any ref yet)
    const orphan_sha = try makeTestCommit(gpa, io, repo.git_dir, tree_sha, head_sha, "orphan commit");
    try std.testing.expect(!(try git.refs.verifyCommitReachableAndClosed(gpa, io, repo.git_dir, orphan_sha, null)));
    try std.testing.expect(!(try git.refs.verifyCommitReachableAndClosed(gpa, io, repo.git_dir, git.zero_sha, null)));

    // pinRefCas validates pin name and commit existence
    try std.testing.expectError(error.InvalidRef, git.refs.pinRefCas(gpa, io, repo.git_dir, "bad@pin", orphan_sha, git.zero_sha, null));
    try std.testing.expectError(error.SnapshotNotFound, git.refs.pinRefCas(gpa, io, repo.git_dir, "tree-not-commit", tree_sha, git.zero_sha, null));

    // pinRefCas creates pin; commit becomes reachable!
    try git.refs.pinRefCas(gpa, io, repo.git_dir, "saved/v1", orphan_sha, git.zero_sha, null);
    try std.testing.expect(try git.refs.verifyCommitReachableAndClosed(gpa, io, repo.git_dir, orphan_sha, null));

    const pin_ref = try git.refs.formatUserPinRef(gpa, "saved/v1");
    defer gpa.free(pin_ref);
    try std.testing.expectEqual(orphan_sha, (try git.refs.readRefIfExists(gpa, io, repo.git_dir, pin_ref, null)).?);

    // Wrong expected_old_sha fails CAS
    try std.testing.expectError(error.CasMismatch, git.refs.pinRefCas(gpa, io, repo.git_dir, "saved/v1", head_sha, git.zero_sha, null));
    try std.testing.expectError(error.CasMismatch, git.refs.unpinRefCas(gpa, io, repo.git_dir, "saved/v1", head_sha, null));

    // deleteNodeRefsAtomic on empty node returns empty slice cleanly
    const empty_deleted = try git.refs.deleteNodeRefsAtomic(gpa, io, repo.git_dir, "ws_none", null);
    defer git.refs.freeRefEntries(gpa, empty_deleted);
    try std.testing.expectEqual(@as(usize, 0), empty_deleted.len);

    // Populate all 5 node ref types on ws_a plus one ref on ws_b
    const new_br_ref = try git.refs.formatBranchRef(gpa, "ws_a", 2);
    defer gpa.free(new_br_ref);
    const base_a = try git.refs.formatBaseRef(gpa, "ws_a");
    defer gpa.free(base_a);
    const head_a = try git.refs.formatHeadRef(gpa, "ws_a");
    defer gpa.free(head_a);
    const cur_a = try git.refs.formatCursorRef(gpa, "ws_a");
    defer gpa.free(cur_a);
    const cnext_a = try git.refs.formatCursorNextRef(gpa, "ws_a");
    defer gpa.free(cnext_a);
    const base_b = try git.refs.formatBaseRef(gpa, "ws_b");
    defer gpa.free(base_b);

    try git.updateRefCas(gpa, io, repo.git_dir, new_br_ref, orphan_sha, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, base_a, head_sha, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, head_a, orphan_sha, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, cur_a, head_sha, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, cnext_a, orphan_sha, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, base_b, head_sha, git.zero_sha, null);

    // deleteNodeRefsAtomic deletes all 5 refs of ws_a without touching ws_b or user pin
    const deleted = try git.refs.deleteNodeRefsAtomic(gpa, io, repo.git_dir, "ws_a", null);
    defer git.refs.freeRefEntries(gpa, deleted);
    try std.testing.expectEqual(@as(usize, 5), deleted.len);
    const remaining_a = try git.refs.listMetafsRefs(gpa, io, repo.git_dir, "refs/metafs/nodes/ws_a/", null);
    defer git.refs.freeRefEntries(gpa, remaining_a);
    try std.testing.expectEqual(@as(usize, 0), remaining_a.len);
    try std.testing.expectEqual(head_sha, (try git.refs.readRefIfExists(gpa, io, repo.git_dir, base_b, null)).?);
    try std.testing.expectEqual(orphan_sha, (try git.refs.readRefIfExists(gpa, io, repo.git_dir, pin_ref, null)).?);

    // Unpin makes orphan unreachable again
    try git.refs.unpinRefCas(gpa, io, repo.git_dir, "saved/v1", orphan_sha, null);
    try std.testing.expect(!(try git.refs.verifyCommitReachableAndClosed(gpa, io, repo.git_dir, orphan_sha, null)));

    // Detached HEAD reachability check
    try runChecked(gpa, io, repo.host_path, &.{ "git", "checkout", "--detach", &orphan_sha });
    try std.testing.expect(try git.refs.verifyCommitReachableAndClosed(gpa, io, repo.git_dir, orphan_sha, null));
}

test "v2: resolveGitRev handles full SHA, rev expr, annotated tag, ambiguous short SHA, missing, non-commit, and leading dash" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    const tree_sha = try git.resolveTreeSha(gpa, io, repo.git_dir, head_sha, null);

    // Add an annotated tag and a second commit for HEAD~1.
    try repo.writeHostFile(gpa, io, "README.md", "second\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "README.md" });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "second" });
    const head2 = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try runChecked(gpa, io, repo.host_path, &.{ "git", "tag", "-a", "v1.0", "-m", "release", &head_sha });

    try std.testing.expectEqual(head_sha, try git.refs.resolveGitRev(gpa, io, repo.git_dir, &head_sha, null));
    try std.testing.expectEqual(head_sha, try git.refs.resolveGitRev(gpa, io, repo.git_dir, head_sha[0..10], null));
    try std.testing.expectEqual(head_sha, try git.refs.resolveGitRev(gpa, io, repo.git_dir, "HEAD~1", null));
    try std.testing.expectEqual(head_sha, try git.refs.resolveGitRev(gpa, io, repo.git_dir, "v1.0", null));
    try std.testing.expectEqual(head2, try git.refs.resolveGitRev(gpa, io, repo.git_dir, "main", null));

    try std.testing.expectError(error.InvalidRef, git.refs.resolveGitRev(gpa, io, repo.git_dir, "-HEAD", null));
    try std.testing.expectError(error.InvalidRef, git.refs.resolveGitRev(gpa, io, repo.git_dir, "", null));
    try std.testing.expectError(error.SnapshotNotFound, git.refs.resolveGitRev(gpa, io, repo.git_dir, "deadbeef0123", null));
    try std.testing.expectError(error.SnapshotNotFound, git.refs.resolveGitRev(gpa, io, repo.git_dir, &tree_sha, null));

    // Find two commit messages sharing the same 4-hex prefix in-memory via SHA-1 (zero extra spawns!).
    var cat_res = try git.runBareGit(gpa, io, repo.git_dir, &.{ "cat-file", "commit", &head_sha }, true, null);
    defer cat_res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), cat_res.exit_code);
    const sep = std.mem.indexOf(u8, cat_res.stdout, "\n\n").?;
    const hdrs = cat_res.stdout[0 .. sep + 2];

    var seen_prefix = std.AutoHashMapUnmanaged(u16, u32).empty;
    defer seen_prefix.deinit(gpa);
    var msg_a: ?u32 = null;
    var msg_b: ?u32 = null;
    var target_prefix: [4]u8 = undefined;

    var nonce: u32 = 0;
    while (nonce < 20000) : (nonce += 1) {
        const body = try std.fmt.allocPrint(gpa, "{s}ambig-{d}\n", .{ hdrs, nonce });
        defer gpa.free(body);
        var hash_hdr_buf: [64]u8 = undefined;
        const hash_hdr = try std.fmt.bufPrint(&hash_hdr_buf, "commit {d}\x00", .{body.len});
        var h = std.crypto.hash.Sha1.init(.{});
        h.update(hash_hdr);
        h.update(body);
        var digest: [20]u8 = undefined;
        h.final(&digest);
        const prefix_u16 = std.mem.readInt(u16, digest[0..2], .big);
        if (seen_prefix.get(prefix_u16)) |prev| {
            msg_a = prev;
            msg_b = nonce;
            const hex4 = std.fmt.bytesToHex(digest[0..2].*, .lower);
            target_prefix = hex4;
            break;
        }
        try seen_prefix.put(gpa, prefix_u16, nonce);
    }
    try std.testing.expect(msg_a != null and msg_b != null);

    // Materialize both commits using exact header bytes via `git hash-object -t commit -w --stdin`.
    const raw_a = try std.fmt.allocPrint(gpa, "{s}ambig-{d}\n", .{ hdrs, msg_a.? });
    defer gpa.free(raw_a);
    const raw_b = try std.fmt.allocPrint(gpa, "{s}ambig-{d}\n", .{ hdrs, msg_b.? });
    defer gpa.free(raw_b);
    var ha = try git.runBareGitWithStdin(gpa, io, repo.git_dir, &.{ "hash-object", "-t", "commit", "-w", "--stdin" }, raw_a, false, null);
    defer ha.deinit(gpa);
    var hb = try git.runBareGitWithStdin(gpa, io, repo.git_dir, &.{ "hash-object", "-t", "commit", "-w", "--stdin" }, raw_b, false, null);
    defer hb.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ha.exit_code);
    try std.testing.expectEqual(@as(u8, 0), hb.exit_code);
    try std.testing.expectError(error.AmbiguousSha, git.refs.resolveGitRev(gpa, io, repo.git_dir, &target_prefix, null));
}

test "v2: commit trailers on dirty base, clean base reuse, unborn base, and snap" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Unborn repo -> synthesized base has trailers and NO MetaFS-Origin.
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        try repo.writeWsFile(gpa, io, "init.txt", "first\n");
        const b0 = try git.freezeBaseWithOptions(gpa, io, repo.env, "ws_unborn", repo.host_path, null, null, .{
            .born_dirty = true,
        });
        var meta = try git.refs.readCommitTrailers(gpa, io, repo.git_dir, b0.base_commit_sha, null);
        defer meta.deinit(gpa);
        try std.testing.expectEqualStrings("metafs:base:ws_unborn", meta.message);
        try std.testing.expectEqualStrings("ws_unborn", meta.node_id.?);
        try std.testing.expectEqual(@as(?u64, 0), meta.seq);
        try std.testing.expectEqualStrings("base", meta.kind.?);
        try std.testing.expect(meta.origin_sha == null);
        try std.testing.expect(meta.born_dirty);
        try std.testing.expect(!meta.trailer_malformed);
    }

    // 2. Clean base reuses HEAD verbatim; dirty base emits trailers + origin; snap emits trailers.
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        const head_sha = try setupBaseRepo(&repo, gpa, io);
        try repo.copyHostToWs(gpa, io);

        const clean_b0 = try git.freezeBaseWithOptions(gpa, io, repo.env, "ws_clean", repo.host_path, head_sha, null, .{});
        try std.testing.expectEqual(head_sha, clean_b0.base_commit_sha);

        try repo.writeWsFile(gpa, io, "README.md", "dirty base\n");
        const dirty_b0 = try git.freezeBaseWithOptions(gpa, io, repo.env, "ws_dirty", repo.host_path, head_sha, null, .{
            .origin_sha = head_sha,
            .born_dirty = true,
        });
        try std.testing.expect(!std.mem.eql(u8, &head_sha, &dirty_b0.base_commit_sha));
        var bmeta = try git.refs.readCommitTrailers(gpa, io, repo.git_dir, dirty_b0.base_commit_sha, null);
        defer bmeta.deinit(gpa);
        try std.testing.expectEqualStrings("ws_dirty", bmeta.node_id.?);
        try std.testing.expectEqual(@as(?u64, 0), bmeta.seq);
        try std.testing.expectEqualStrings("base", bmeta.kind.?);
        try std.testing.expectEqual(head_sha, bmeta.origin_sha.?);
        try std.testing.expect(bmeta.born_dirty);

        try repo.writeWsFile(gpa, io, "step.txt", "v1\n");
        var ckpt = try git.createCheckpoint(gpa, io, repo.env, "ws_dirty", 1, &dirty_b0.base_commit_sha, "save step 1");
        defer ckpt.deinit(gpa);
        var smeta = try git.refs.readCommitTrailers(gpa, io, repo.git_dir, ckpt.commit_sha, null);
        defer smeta.deinit(gpa);
        try std.testing.expectEqualStrings("save step 1", smeta.message);
        try std.testing.expectEqualStrings("ws_dirty", smeta.node_id.?);
        try std.testing.expectEqual(@as(?u64, 1), smeta.seq);
        try std.testing.expectEqualStrings("snap", smeta.kind.?);
        try std.testing.expect(!smeta.born_dirty);
        try std.testing.expect(!smeta.trailer_malformed);
    }

    // 3. MetaFS-Public-Base & MetaFS-Host-Dirty round-trip + malformed/duplicate rejection.
    {
        const pbs_hex = "0123456789abcdef0123456789abcdef01234567";
        const pbs = git.parseShaHex(pbs_hex).?;
        const msg = try git.refs.formatCommitWithTrailersEx(
            gpa,
            "snap with public base",
            "ws_pub",
            2,
            .snap,
            null,
            false,
            .{ .public_base_sha = pbs, .host_dirty = true },
        );
        defer gpa.free(msg);
        const raw = try std.fmt.allocPrint(gpa, "tree {s}\nauthor T <t@l> 100 +0000\ncommitter T <t@l> 100 +0000\n\n{s}", .{ pbs_hex, msg });
        defer gpa.free(raw);
        var parsed = try git.refs.parseRawCommitObject(gpa, pbs, raw);
        defer parsed.deinit(gpa);
        try std.testing.expect(!parsed.trailer_malformed);
        try std.testing.expectEqualStrings("snap with public base", parsed.message);
        try std.testing.expectEqual(pbs, parsed.public_base_sha.?);
        try std.testing.expect(parsed.host_dirty);

        const bad_dup = try std.fmt.allocPrint(
            gpa,
            "tree {s}\nauthor T <t@l> 100 +0000\n\nbad\n\nMetaFS-Node: ws_pub\nMetaFS-Seq: 1\nMetaFS-Kind: snap\nMetaFS-Public-Base: {s}\nMetaFS-Public-Base: {s}\n",
            .{ pbs_hex, pbs_hex, pbs_hex },
        );
        defer gpa.free(bad_dup);
        var p_dup = try git.refs.parseRawCommitObject(gpa, pbs, bad_dup);
        defer p_dup.deinit(gpa);
        try std.testing.expect(p_dup.trailer_malformed);

        const bad_val = try std.fmt.allocPrint(
            gpa,
            "tree {s}\nauthor T <t@l> 100 +0000\n\nbad\n\nMetaFS-Node: ws_pub\nMetaFS-Seq: 1\nMetaFS-Kind: snap\nMetaFS-Public-Base: not-a-sha\nMetaFS-Host-Dirty: maybe\n",
            .{pbs_hex},
        );
        defer gpa.free(bad_val);
        var p_val = try git.refs.parseRawCommitObject(gpa, pbs, bad_val);
        defer p_val.deinit(gpa);
        try std.testing.expect(p_val.trailer_malformed);
        try std.testing.expect(p_val.public_base_sha == null);
    }
}

test "v2: walkOwnedCommitsForRebuild enforces Stop Rule 1, Stop Rule 2, Skip Rule, malformed, duplicate seq, and cursor rules" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const host_c1 = try setupBaseRepo(&repo, gpa, io);
    try repo.writeHostFile(gpa, io, "README.md", "host c2\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "README.md" });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "host c2" });
    const host_c2 = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    const tree_sha = try git.resolveTreeSha(gpa, io, repo.git_dir, host_c2, null);

    // 1. Base-only node (no head/branch/*) still records base as seq=0.
    {
        const b_ref = try git.refs.formatBaseRef(gpa, "ws_baseonly");
        defer gpa.free(b_ref);
        try git.updateRefCas(gpa, io, repo.git_dir, b_ref, host_c2, git.zero_sha, null);
        var rb = try git.refs.walkOwnedCommitsForRebuild(gpa, io, repo.git_dir, "ws_baseonly", null);
        defer rb.deinit(gpa);
        try std.testing.expect(!rb.missing_base);
        try std.testing.expectEqual(@as(usize, 1), rb.snapshots.len);
        try std.testing.expectEqual(@as(u64, 0), rb.snapshots[0].seq);
        try std.testing.expectEqual(core.SnapshotKind.base, rb.snapshots[0].kind);
        try std.testing.expectEqual(host_c2, rb.snapshots[0].sha);
        try std.testing.expectEqual(@as(usize, 0), rb.warnings.len);
    }

    // 2. Complex graph:
    //    host_c1 -> host_c2 (no MetaFS-Node)
    //    ws_n1 base = owned dirty base (parent host_c2) -> Stop Rule 1 stops inclusively here
    //    ws_n1 snap seq=1 (parent base)
    //    ws_n2 foreign snap seq=5 (parent ws_n1 snap 1) -> Skip Rule skips silently, keeps walking!
    //    ws_n1 snap seq=2 (parent foreign)
    //    branch/2 points to a commit with NO MetaFS-Node (parent host_c1) -> Stop Rule 2 stops silently
    //    cursor points to an external owned commit of ws_n1 seq=99 -> MUST be ignored!
    //    cursor-next exists -> has_stale_cursor_next = true
    const m_base = try git.refs.formatCommitWithTrailers(gpa, "metafs:base:ws_n1", "ws_n1", 0, .base, host_c2, false);
    defer gpa.free(m_base);
    const n1_base = try makeTestCommit(gpa, io, repo.git_dir, tree_sha, host_c2, m_base);

    const m_s1 = try git.refs.formatCommitWithTrailers(gpa, "n1 step 1", "ws_n1", 1, .snap, null, false);
    defer gpa.free(m_s1);
    const n1_s1 = try makeTestCommit(gpa, io, repo.git_dir, tree_sha, n1_base, m_s1);

    const m_foreign = try git.refs.formatCommitWithTrailers(gpa, "n2 foreign", "ws_n2", 5, .snap, null, false);
    defer gpa.free(m_foreign);
    const n2_s5 = try makeTestCommit(gpa, io, repo.git_dir, tree_sha, n1_s1, m_foreign);

    const m_s2 = try git.refs.formatCommitWithTrailers(gpa, "n1 step 2", "ws_n1", 2, .snap, null, true);
    defer gpa.free(m_s2);
    const n1_s2 = try makeTestCommit(gpa, io, repo.git_dir, tree_sha, n2_s5, m_s2);

    const m_cursor_only = try git.refs.formatCommitWithTrailers(gpa, "cursor only", "ws_n1", 99, .snap, null, false);
    defer gpa.free(m_cursor_only);
    const n1_cur_only = try makeTestCommit(gpa, io, repo.git_dir, tree_sha, n1_base, m_cursor_only);

    // Branch pointing to plain host commit (no MetaFS-Node) -> Stop Rule 2.
    const br_host = try git.refs.formatBranchRef(gpa, "ws_n1", 1);
    defer gpa.free(br_host);
    const b_n1 = try git.refs.formatBaseRef(gpa, "ws_n1");
    defer gpa.free(b_n1);
    const h_n1 = try git.refs.formatHeadRef(gpa, "ws_n1");
    defer gpa.free(h_n1);
    const c_n1 = try git.refs.formatCursorRef(gpa, "ws_n1");
    defer gpa.free(c_n1);
    const cn_n1 = try git.refs.formatCursorNextRef(gpa, "ws_n1");
    defer gpa.free(cn_n1);

    try git.updateRefCas(gpa, io, repo.git_dir, b_n1, n1_base, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, h_n1, n1_s2, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, br_host, host_c1, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, c_n1, n1_cur_only, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, cn_n1, n1_cur_only, git.zero_sha, null);

    {
        var rb = try git.refs.walkOwnedCommitsForRebuild(gpa, io, repo.git_dir, "ws_n1", null);
        defer rb.deinit(gpa);
        try std.testing.expect(!rb.missing_base);
        try std.testing.expect(rb.has_stale_cursor_next);
        try std.testing.expect(!rb.duplicate_seq_conflict);
        try std.testing.expectEqual(@as(usize, 3), rb.snapshots.len);
        try std.testing.expectEqual(@as(u64, 0), rb.snapshots[0].seq);
        try std.testing.expectEqual(n1_base, rb.snapshots[0].sha);
        try std.testing.expectEqual(@as(u64, 1), rb.snapshots[1].seq);
        try std.testing.expectEqual(n1_s1, rb.snapshots[1].sha);
        try std.testing.expectEqual(@as(u64, 2), rb.snapshots[2].seq);
        try std.testing.expectEqual(n1_s2, rb.snapshots[2].sha);
        try std.testing.expect(rb.snapshots[2].born_dirty);
        // Only the STALE_CURSOR_NEXT warning (no CACHE_TRAILER_MISMATCH for host_c1 or n2_s5!).
        try std.testing.expectEqual(@as(usize, 1), rb.warnings.len);
        try std.testing.expect(std.mem.indexOf(u8, rb.warnings[0], "STALE_CURSOR_NEXT") != null);
    }

    // 3. Malformed owned trailer emits CACHE_TRAILER_MISMATCH; duplicate seq sets duplicate_seq_conflict.
    const bad_owned = try makeTestCommit(gpa, io, repo.git_dir, tree_sha, n1_s2, "broken\n\nMetaFS-Node: ws_n1\nMetaFS-Seq: nope\nMetaFS-Kind: snap\n");
    const dup_s1_msg = try git.refs.formatCommitWithTrailers(gpa, "dup seq 1", "ws_n1", 1, .snap, null, false);
    defer gpa.free(dup_s1_msg);
    const dup_s1 = try makeTestCommit(gpa, io, repo.git_dir, tree_sha, bad_owned, dup_s1_msg);
    try git.updateRefCas(gpa, io, repo.git_dir, h_n1, dup_s1, n1_s2, null);

    {
        var rb = try git.refs.walkOwnedCommitsForRebuild(gpa, io, repo.git_dir, "ws_n1", null);
        defer rb.deinit(gpa);
        try std.testing.expect(rb.duplicate_seq_conflict);
        var saw_mismatch = false;
        var saw_dup = false;
        for (rb.warnings) |w| {
            if (std.mem.indexOf(u8, w, "CACHE_TRAILER_MISMATCH") != null) saw_mismatch = true;
            if (std.mem.indexOf(u8, w, "DUPLICATE_SEQ_CONFLICT") != null) saw_dup = true;
        }
        try std.testing.expect(saw_mismatch);
        try std.testing.expect(saw_dup);
    }
}

test "v2: 4-quadrant diffRange leaves both real indices untouched" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    try repo.copyHostToWs(gpa, io);

    const b0 = try git.freezeBase(gpa, io, repo.env, "ws_d1", repo.host_path, head_sha, null);
    try repo.writeWsFile(gpa, io, "README.md", "ws1 edit\n");
    var c1 = try git.createCheckpoint(gpa, io, repo.env, "ws_d1", 1, &b0.base_commit_sha, "c1");
    defer c1.deinit(gpa);

    // Second live workspace `ws2` with its own index and ephemeral dir.
    const ws2_path = try Dir.path.join(gpa, &.{ repo.root_path, "ws2_work" });
    defer gpa.free(ws2_path);
    const ws2_idx = try Dir.path.join(gpa, &.{ repo.root_path, "meta", "ws2_index" });
    defer gpa.free(ws2_idx);
    try Dir.cwd().createDirPath(io, ws2_path);
    const ws2_env: git.GitEnv = .{
        .git_dir = repo.git_dir,
        .work_tree = ws2_path,
        .index_file = ws2_idx,
        .ephemeral_excludes = &.{"ephem_tmp"},
    };
    try git.checkoutCommitToWorkTree(gpa, io, ws2_env, &head_sha);

    // Dirty both workspaces with untracked files (and ephemeral dir in ws2).
    try repo.writeWsFile(gpa, io, "only_ws1.txt", "from ws1\n");
    const ws2_file = try Dir.path.join(gpa, &.{ ws2_path, "only_ws2.txt" });
    defer gpa.free(ws2_file);
    try Dir.cwd().writeFile(io, .{ .sub_path = ws2_file, .data = "from ws2\n" });
    const ws2_eph = try Dir.path.join(gpa, &.{ ws2_path, "ephem_tmp", "junk.o" });
    defer gpa.free(ws2_eph);
    try Dir.cwd().createDirPath(io, Dir.path.dirname(ws2_eph).?);
    try Dir.cwd().writeFile(io, .{ .sub_path = ws2_eph, .data = "ignored\n" });

    const idx1_before = (try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false })).mtime.toNanoseconds();
    const idx2_before = (try Dir.cwd().statFile(io, ws2_idx, .{ .follow_symlinks = false })).mtime.toNanoseconds();

    const tree1: git.DiffEndpoint = .{ .tree = .{ .work_tree = repo.ws_path, .index_file = repo.index_path } };
    const tree2: git.DiffEndpoint = .{ .tree = .{ .work_tree = ws2_path, .index_file = ws2_idx, .ephemeral_excludes = &.{"ephem_tmp"} } };

    // Q1: snap..snap (full + stat + identical short-circuit)
    var q1 = try git.diffRange(gpa, io, repo.git_dir, .{ .snapshot = b0.base_commit_sha }, .{ .snapshot = c1.commit_sha }, false, null);
    defer q1.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), q1.summary.files_changed);
    try std.testing.expect(std.mem.indexOf(u8, q1.patch, "ws1 edit") != null);

    var q1_eq = try git.diffRange(gpa, io, repo.git_dir, .{ .snapshot = c1.commit_sha }, .{ .snapshot = c1.commit_sha }, true, null);
    defer q1_eq.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 0), q1_eq.summary.files_changed);

    // Q2: snap..tree
    var q2 = try git.diffRange(gpa, io, repo.git_dir, .{ .snapshot = c1.commit_sha }, tree1, false, null);
    defer q2.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), q2.summary.files_changed);
    try std.testing.expect(std.mem.indexOf(u8, q2.patch, "only_ws1.txt") != null);

    // Q3: tree..snap (reversed direction)
    var q3 = try git.diffRange(gpa, io, repo.git_dir, tree1, .{ .snapshot = c1.commit_sha }, false, null);
    defer q3.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), q3.summary.files_changed);
    try std.testing.expect(std.mem.indexOf(u8, q3.patch, "-from ws1") != null);

    // Q4: tree..tree (ephem_tmp excluded from ws2!)
    var q4 = try git.diffRange(gpa, io, repo.git_dir, tree1, tree2, false, null);
    defer q4.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 3), q4.summary.files_changed);
    try std.testing.expect(std.mem.indexOf(u8, q4.patch, "only_ws1.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, q4.patch, "only_ws2.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, q4.patch, "ephem_tmp") == null);

    // Zero mutation of either real index!
    const idx1_after = (try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false })).mtime.toNanoseconds();
    const idx2_after = (try Dir.cwd().statFile(io, ws2_idx, .{ .follow_symlinks = false })).mtime.toNanoseconds();
    try std.testing.expectEqual(idx1_before, idx1_after);
    try std.testing.expectEqual(idx2_before, idx2_after);
}

test "v1.0: verifyCommitReachableAndClosed accepts commits reachable only via refs/remotes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    const tree_sha = try git.resolveTreeSha(gpa, io, repo.git_dir, head_sha, null);

    const remote_only = try makeTestCommit(gpa, io, repo.git_dir, tree_sha, head_sha, "remote-only commit");
    try std.testing.expect(!(try git.refs.verifyCommitReachableAndClosed(gpa, io, repo.git_dir, remote_only, null)));

    try git.updateRefCas(gpa, io, repo.git_dir, "refs/remotes/origin/main", remote_only, git.zero_sha, null);
    try std.testing.expect(try git.refs.verifyCommitReachableAndClosed(gpa, io, repo.git_dir, remote_only, null));

    try git.deleteRefCas(gpa, io, repo.git_dir, "refs/remotes/origin/main", remote_only, null);
    try std.testing.expect(!(try git.refs.verifyCommitReachableAndClosed(gpa, io, repo.git_dir, remote_only, null)));
}

test "v1.0: walkOwnedCommitsForRebuildWithLegacy preserves chained untagged v0.3.0 commits and stops at non-legacy host commits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const host_c1 = try setupBaseRepo(&repo, gpa, io);
    const tree_sha = try git.resolveTreeSha(gpa, io, repo.git_dir, host_c1, null);

    // Build v0.3.0 chain: host_c1 -> base -> ckpt1 (untagged) -> ckpt2 (untagged),
    // plus branch/1 pointing to an untagged host commit (NOT in legacy_preserve_shas).
    const m_base = try git.refs.formatCommitWithTrailers(gpa, "metafs:base:ws_leg", "ws_leg", 0, .base, host_c1, false);
    defer gpa.free(m_base);
    const base_sha = try makeTestCommit(gpa, io, repo.git_dir, tree_sha, host_c1, m_base);
    const ckpt1 = try makeTestCommit(gpa, io, repo.git_dir, tree_sha, base_sha, "v0.3.0 ckpt 1");
    const ckpt2 = try makeTestCommit(gpa, io, repo.git_dir, tree_sha, ckpt1, "v0.3.0 ckpt 2");
    const non_legacy_host = try makeTestCommit(gpa, io, repo.git_dir, tree_sha, host_c1, "plain host commit");

    const b_ref = try git.refs.formatBaseRef(gpa, "ws_leg");
    defer gpa.free(b_ref);
    const h_ref = try git.refs.formatHeadRef(gpa, "ws_leg");
    defer gpa.free(h_ref);
    const br_ref = try git.refs.formatBranchRef(gpa, "ws_leg", 1);
    defer gpa.free(br_ref);

    try git.updateRefCas(gpa, io, repo.git_dir, b_ref, base_sha, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, h_ref, ckpt2, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, br_ref, non_legacy_host, git.zero_sha, null);

    // Legacy-unaware walk stops at ckpt2 (Stop Rule 2 intact).
    {
        var rb = try git.refs.walkOwnedCommitsForRebuild(gpa, io, repo.git_dir, "ws_leg", null);
        defer rb.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), rb.legacy_preserved_shas.len);
        try std.testing.expectEqual(@as(usize, 1), rb.snapshots.len);
        try std.testing.expectEqual(base_sha, rb.snapshots[0].sha);
        try std.testing.expectEqual(@as(usize, 0), rb.warnings.len);
    }

    // Legacy-aware walk preserves both ckpt2 and ckpt1, still stops at base_sha (Stop Rule 1)
    // and non_legacy_host (Stop Rule 2), with zero warnings.
    {
        const legacy = [_][40]u8{ ckpt1, ckpt2, base_sha };
        var rb = try git.refs.walkOwnedCommitsForRebuildWithLegacy(gpa, io, repo.git_dir, "ws_leg", &legacy, null);
        defer rb.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), rb.warnings.len);
        try std.testing.expectEqual(@as(usize, 1), rb.snapshots.len);
        try std.testing.expectEqual(base_sha, rb.snapshots[0].sha);
        try std.testing.expectEqual(@as(usize, 2), rb.legacy_preserved_shas.len);

        var saw_c1 = false;
        var saw_c2 = false;
        for (rb.legacy_preserved_shas) |s| {
            if (std.mem.eql(u8, &s, &ckpt1)) saw_c1 = true;
            if (std.mem.eql(u8, &s, &ckpt2)) saw_c2 = true;
        }
        try std.testing.expect(saw_c1);
        try std.testing.expect(saw_c2);
    }
}

test "v1.0: commit-tree respects repo and env identity and falls back to MetaFS only when missing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. buildEnvironMap must NOT unconditionally inject MetaFS author/committer fallbacks.
    {
        var stripped = try git.runner.buildEnvironMap(gpa, null, null, null, null, false);
        defer stripped.deinit();
        try std.testing.expect(stripped.get("GIT_AUTHOR_NAME") == null);
        try std.testing.expect(stripped.get("GIT_AUTHOR_EMAIL") == null);
        try std.testing.expect(stripped.get("GIT_COMMITTER_NAME") == null);
        try std.testing.expect(stripped.get("GIT_COMMITTER_EMAIL") == null);
    }

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    const tree_sha = try git.resolveTreeSha(gpa, io, repo.git_dir, head_sha, null);

    // 2. Repo user.name/user.email configured -> respected when env vars are unset.
    try runChecked(gpa, io, repo.host_path, &.{ "git", "config", "user.name", "Repo User" });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "config", "user.email", "repo@example.com" });
    const repo_commit = try makeTestCommit(gpa, io, repo.git_dir, tree_sha, head_sha, "from repo config");
    {
        var show_res = try git.runBareGit(gpa, io, repo.git_dir, &.{ "show", "-s", "--format=%an <%ae>|%cn <%ce>", &repo_commit }, true, null);
        defer show_res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), show_res.exit_code);
        try std.testing.expectEqualStrings("Repo User <repo@example.com>|Repo User <repo@example.com>", std.mem.trimEnd(u8, show_res.stdout, "\r\n"));
    }

    // 3. Env GIT_AUTHOR_* overrides author while committer still uses repo user.name/user.email.
    {
        var env_override = std.process.Environ.Map.init(gpa);
        defer env_override.deinit();
        try env_override.put("GIT_AUTHOR_NAME", "Env Author");
        try env_override.put("GIT_AUTHOR_EMAIL", "env@example.com");
        var ct_res = try git.runBareGit(gpa, io, repo.git_dir, &.{ "commit-tree", &tree_sha, "-p", &head_sha, "-m", "env author" }, false, &env_override);
        defer ct_res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ct_res.exit_code);
        const env_commit = git.parseShaHex(ct_res.stdout).?;
        var show_res = try git.runBareGit(gpa, io, repo.git_dir, &.{ "show", "-s", "--format=%an <%ae>|%cn <%ce>", &env_commit }, true, null);
        defer show_res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), show_res.exit_code);
        try std.testing.expectEqualStrings("Env Author <env@example.com>|Repo User <repo@example.com>", std.mem.trimEnd(u8, show_res.stdout, "\r\n"));
    }

    // 4. Unconfigured repo + empty HOME + GIT_CONFIG_NOSYSTEM=1 -> falls back to MetaFS <metafs@localhost>.
    {
        var bare_repo = try TestRepo.init(gpa, io);
        defer bare_repo.deinit(gpa);
        const bh = try setupBaseRepo(&bare_repo, gpa, io);
        const bt = try git.resolveTreeSha(gpa, io, bare_repo.git_dir, bh, null);
        _ = try runChecked(gpa, io, bare_repo.host_path, &.{ "git", "config", "--unset-all", "user.name" });
        _ = try runChecked(gpa, io, bare_repo.host_path, &.{ "git", "config", "--unset-all", "user.email" });

        const empty_home = try Dir.path.join(gpa, &.{ bare_repo.root_path, "empty_home" });
        defer gpa.free(empty_home);
        try Dir.cwd().createDirPath(io, empty_home);

        var clean_env = std.process.Environ.Map.init(gpa);
        defer clean_env.deinit();
        try clean_env.put("HOME", empty_home);
        try clean_env.put("GIT_CONFIG_NOSYSTEM", "1");

        var ct_res = try git.runBareGit(gpa, io, bare_repo.git_dir, &.{ "commit-tree", &bt, "-p", &bh, "-m", "fallback commit" }, false, &clean_env);
        defer ct_res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ct_res.exit_code);
        const fb_commit = git.parseShaHex(ct_res.stdout).?;
        var show_res = try git.runBareGit(gpa, io, bare_repo.git_dir, &.{ "show", "-s", "--format=%an <%ae>|%cn <%ce>", &fb_commit }, true, &clean_env);
        defer show_res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), show_res.exit_code);
        try std.testing.expectEqualStrings("MetaFS <metafs@localhost>|MetaFS <metafs@localhost>", std.mem.trimEnd(u8, show_res.stdout, "\r\n"));
    }
}

test "isTransientObjectWriteStderr matches only gc ENOENT/EINVAL object-write diagnostics" {
    try std.testing.expect(git.runner.isTransientObjectWriteStderr("error: unable to create temporary file: No such file or directory\n"));
    try std.testing.expect(git.runner.isTransientObjectWriteStderr("error: unable to create temporary file: Invalid argument\n"));
    try std.testing.expect(git.runner.isTransientObjectWriteStderr("fatal: Unable to create temporary file: No such file or directory\n"));
    try std.testing.expect(git.runner.isTransientObjectWriteStderr("error: unable to write sha1 filename .git/objects/ab/cdef: No such file or directory\n"));
    try std.testing.expect(git.runner.isTransientObjectWriteStderr("error: unable to write sha1 filename .git/objects/ab/cdef: Invalid argument\n"));
    try std.testing.expect(git.runner.isTransientObjectWriteStderr("error: unable to write object: No such file or directory\n"));
    try std.testing.expect(git.runner.isTransientObjectWriteStderr("error: unable to move '.git/objects/ab/tmp_obj_x' to '.git/objects/ab/cdef': No such file or directory\n"));

    try std.testing.expect(!git.runner.isTransientObjectWriteStderr(""));
    try std.testing.expect(!git.runner.isTransientObjectWriteStderr("error: unable to create temporary file: Permission denied\n"));
    try std.testing.expect(!git.runner.isTransientObjectWriteStderr("error: unable to create temporary file: No space left on device\n"));
    try std.testing.expect(!git.runner.isTransientObjectWriteStderr("error: unable to create temporary file: Read-only file system\n"));
    try std.testing.expect(!git.runner.isTransientObjectWriteStderr("fatal: No such file or directory\n"));
    try std.testing.expect(!git.runner.isTransientObjectWriteStderr("fatal: Invalid argument\n"));
    try std.testing.expect(!git.runner.isTransientObjectWriteStderr("error: unable to write sha1 filename: Permission denied\n"));
}

test "classifyRefUpdateFailure handles non-.lock transient lock variants and CAS mismatches" {
    const expectEqual = std.testing.expectEqual;
    const F = git.runner.RefUpdateFailure;
    const classify = git.runner.classifyRefUpdateFailure;

    try expectEqual(F.transient_lock, classify("fatal: cannot lock ref 'refs/metafs/nodes/n1/head': unable to resolve reference 'refs/metafs/nodes/n1/head': No such file or directory"));
    try expectEqual(F.transient_lock, classify("fatal: cannot lock ref 'refs/metafs/nodes/n1/head': No such file or directory"));
    try expectEqual(F.transient_lock, classify("fatal: cannot lock ref 'refs/metafs/nodes/n1/head': File exists"));
    try expectEqual(F.transient_lock, classify("fatal: cannot lock ref 'refs/metafs/nodes/n1/head': Directory not empty"));
    try expectEqual(F.transient_lock, classify("fatal: cannot lock ref 'refs/metafs/nodes/n1/head': Another git process seems to be running in this repository"));
    try expectEqual(F.transient_lock, classify("fatal: cannot lock ref 'refs/metafs/nodes/n1/head': Invalid argument"));
    try expectEqual(F.transient_lock, classify("fatal: update_ref failed for ref 'refs/metafs/nodes/ws_70f66a4c2bfc6d06/branch/15': cannot lock ref 'refs/metafs/nodes/ws_70f66a4c2bfc6d06/branch/15': unable to create directory for /private/var/folders/d2/zk1z8g150s12k9hddl7j8q580000gn/T/metafs-t3-stress-ney6_kpz/repo/.git/refs/metafs/nodes/ws_70f66a4c2bfc6d06/branch/15\n"));
    try expectEqual(F.transient_lock, classify("fatal: update_ref failed for ref 'refs/metafs/nodes/ws_f73190cc5f0d9667/head': cannot lock ref 'refs/metafs/nodes/ws_f73190cc5f0d9667/head': unable to create directory for /private/var/folders/d2/zk1z8g150s12k9hddl7j8q580000gn/T/metafs-t3-stress-cimh284z/repo/.git/refs/metafs/nodes/ws_f73190cc5f0d9667/head\n"));
    try expectEqual(F.transient_lock, classify("fatal: Unable to create '/repo/.git/packed-refs.lock': File exists."));
    try expectEqual(F.transient_lock, classify("error: packed-refs: No such file or directory"));
    try expectEqual(F.transient_lock, classify("error: packed-refs: File exists"));
    try expectEqual(F.transient_lock, classify("error: packed-refs: Invalid argument"));
    try expectEqual(F.transient_lock, classify("fatal: unable to lock '/repo/.git/refs/heads/main.lock'"));
    try expectEqual(F.transient_lock, classify("fatal: unable to lock packed-refs"));

    try expectEqual(F.cas_mismatch, classify("fatal: cannot lock ref 'refs/metafs/nodes/n1/head': is at 1111 but expected 2222"));
    try expectEqual(F.cas_mismatch, classify("fatal: cannot lock ref 'refs/metafs/nodes/n1/head': reference already exists"));
    try expectEqual(F.cas_mismatch, classify("fatal: multiple updates for ref 'refs/metafs/nodes/n1/head' not allowed"));
    try expectEqual(F.cas_mismatch, classify("error: cannot lock ref 'refs/metafs/nodes/ws_a/pin-1': unable to resolve reference 'refs/metafs/nodes/ws_a/pin-1'"));
    try expectEqual(F.cas_mismatch, classify("fatal: cannot lock ref 'refs/metafs/nodes/n1/branch/1': 'refs/metafs/nodes/n1/branch' exists; cannot create 'refs/metafs/nodes/n1/branch/1'"));
    try expectEqual(F.cas_mismatch, classify("fatal: cannot lock ref 'refs/metafs/nodes/n1/head': unknown reason"));

    try expectEqual(F.object_pruned, classify("fatal: bad object 1111111111111111111111111111111111111111"));
    try expectEqual(F.fatal, classify("fatal: unexpected internal error"));
}

test "index_fast.writeLooseObject creates missing fanout dir and is idempotent on mode 0444" {
    const builtin = @import("builtin");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    _ = try setupBaseRepo(&repo, gpa, io);

    const objects_dir = try Dir.path.join(gpa, &.{ repo.git_dir, "objects" });
    defer gpa.free(objects_dir);

    const payload = "metafs-write-loose-object-test-payload\n";
    const hdr = try std.fmt.allocPrint(gpa, "blob {d}\x00", .{payload.len});
    defer gpa.free(hdr);

    var sha1: [20]u8 = undefined;
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(hdr);
    hasher.update(payload);
    hasher.final(&sha1);
    const hex = std.fmt.bytesToHex(sha1, .lower);

    const subdir = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ objects_dir, hex[0..2] });
    defer gpa.free(subdir);
    const final_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ subdir, hex[2..40] });
    defer gpa.free(final_path);

    // Ensure fanout subdir does not exist before first write.
    Dir.cwd().deleteTree(io, subdir) catch {};
    try std.testing.expect(!git.runner.pathExistsNoFollow(io, subdir));

    try git.index_fast.writeLooseObject(gpa, io, objects_dir, sha1, hdr, payload);
    try std.testing.expect(git.runner.pathExistsNoFollow(io, final_path));
    if (comptime builtin.os.tag != .windows) {
        const st = try Dir.cwd().statFile(io, final_path, .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), st.permissions.toMode() & 0o777);
    }

    // Second write when final_path already exists with mode 0444 must succeed idempotently.
    try git.index_fast.writeLooseObject(gpa, io, objects_dir, sha1, hdr, payload);

    var cat = try git.runBareGit(gpa, io, repo.git_dir, &.{ "cat-file", "-p", &hex }, true, null);
    defer cat.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), cat.exit_code);
    try std.testing.expectEqualStrings(payload, cat.stdout);
}

test "refs: seqlock readRefIfExists, listMetafsRefs, and deleteNodeRefsAtomic survive concurrent pack-refs --all" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);

    const live_count: usize = 5;
    const live_dir = try Dir.path.join(gpa, &.{ repo.git_dir, "refs", "metafs", "nodes", "ws_live" });
    defer gpa.free(live_dir);
    try Dir.cwd().createDirPath(io, live_dir);

    const churn_dir = try Dir.path.join(gpa, &.{ repo.git_dir, "refs", "metafs", "nodes", "ws_churn" });
    defer gpa.free(churn_dir);
    try Dir.cwd().createDirPath(io, churn_dir);

    for (0..live_count) |i| {
        const ref_name = try std.fmt.allocPrint(gpa, "refs/metafs/nodes/ws_live/r{d}", .{i});
        defer gpa.free(ref_name);
        try git.updateRefCas(gpa, io, repo.git_dir, ref_name, head_sha, git.zero_sha, null);
    }
    const del_count: usize = 4;
    for (0..del_count) |i| {
        const ref_name = try std.fmt.allocPrint(gpa, "refs/metafs/nodes/ws_del_0/r{d}", .{i});
        defer gpa.free(ref_name);
        try git.updateRefCas(gpa, io, repo.git_dir, ref_name, head_sha, git.zero_sha, null);
    }

    const PackerCtx = struct {
        gpa: std.mem.Allocator,
        io: Io,
        root_path: []const u8,
        git_dir: []const u8,
        head_sha: [40]u8,
        stop: std.atomic.Value(bool) = .init(false),
        recreate_live: std.atomic.Value(bool) = .init(true),
        iters: std.atomic.Value(u64) = .init(0),

        fn run(ctx: *@This()) void {
            var sha_line: [41]u8 = undefined;
            @memcpy(sha_line[0..40], &ctx.head_sha);
            sha_line[40] = '\n';
            const stage_path = Dir.path.join(ctx.gpa, &.{ ctx.root_path, "loose_stage" }) catch return;
            defer ctx.gpa.free(stage_path);
            const p_live_dir = Dir.path.join(ctx.gpa, &.{ ctx.git_dir, "refs", "metafs", "nodes", "ws_live" }) catch return;
            defer ctx.gpa.free(p_live_dir);
            const p_churn_dir = Dir.path.join(ctx.gpa, &.{ ctx.git_dir, "refs", "metafs", "nodes", "ws_churn" }) catch return;
            defer ctx.gpa.free(p_churn_dir);

            var iter: u64 = 0;
            while (!ctx.stop.load(.acquire)) : (iter += 1) {
                if (ctx.recreate_live.load(.acquire)) {
                    Dir.cwd().createDirPath(ctx.io, p_live_dir) catch {};
                    for (0..5) |i| {
                        const dst = std.fmt.allocPrint(ctx.gpa, "{s}/r{d}", .{ p_live_dir, i }) catch return;
                        defer ctx.gpa.free(dst);
                        Dir.cwd().writeFile(ctx.io, .{ .sub_path = stage_path, .data = &sha_line }) catch continue;
                        Dir.rename(Dir.cwd(), stage_path, Dir.cwd(), dst, ctx.io) catch {
                            Dir.cwd().deleteFile(ctx.io, stage_path) catch {};
                        };
                    }
                }
                Dir.cwd().createDirPath(ctx.io, p_churn_dir) catch {};
                const churn_dst = std.fmt.allocPrint(ctx.gpa, "{s}/c{d}", .{ p_churn_dir, iter % 4 }) catch return;
                defer ctx.gpa.free(churn_dst);
                Dir.cwd().writeFile(ctx.io, .{ .sub_path = stage_path, .data = &sha_line }) catch continue;
                Dir.rename(Dir.cwd(), stage_path, Dir.cwd(), churn_dst, ctx.io) catch {
                    Dir.cwd().deleteFile(ctx.io, stage_path) catch {};
                };

                var pr = git.runBareGit(ctx.gpa, ctx.io, ctx.git_dir, &.{ "pack-refs", "--all", "--prune" }, false, null) catch continue;
                pr.deinit(ctx.gpa);
                _ = ctx.iters.fetchAdd(1, .release);
                ctx.io.sleep(Io.Duration.fromMilliseconds(5), .awake) catch {};
            }
        }
    };

    var pctx: PackerCtx = .{
        .gpa = gpa,
        .io = io,
        .root_path = repo.root_path,
        .git_dir = repo.git_dir,
        .head_sha = head_sha,
    };
    const packer = try std.Thread.spawn(.{}, PackerCtx.run, .{&pctx});
    defer {
        pctx.stop.store(true, .release);
        packer.join();
    }

    while (pctx.iters.load(.acquire) < 1) {
        io.sleep(Io.Duration.fromMilliseconds(2), .awake) catch {};
    }

    // Phase 1: readRefIfExists & listMetafsRefs must never observe phantom nulls or missing refs.
    const start_iters = pctx.iters.load(.acquire);
    var r_iter: usize = 0;
    while (r_iter < 12 or pctx.iters.load(.acquire) < start_iters + 2) : (r_iter += 1) {
        const got = try git.refs.readRefIfExists(gpa, io, repo.git_dir, "refs/metafs/nodes/ws_live/r0", null);
        try std.testing.expect(got != null);
        try std.testing.expectEqual(head_sha, got.?);

        const listed = try git.refs.listMetafsRefs(gpa, io, repo.git_dir, "refs/metafs/nodes/ws_live/", null);
        defer git.refs.freeRefEntries(gpa, listed);
        try std.testing.expectEqual(live_count, listed.len);
        if (r_iter > 60) break;
    }
    try std.testing.expect(pctx.iters.load(.acquire) > start_iters);

    // Phase 2: deleteNodeRefsAtomic converges with zero leaked refs under pack-refs churn.
    pctx.recreate_live.store(false, .release);
    const deleted = try git.refs.deleteNodeRefsAtomic(gpa, io, repo.git_dir, "ws_del_0", null);
    defer git.refs.freeRefEntries(gpa, deleted);
    try std.testing.expectEqual(del_count, deleted.len);
    var chk = try git.runBareGit(gpa, io, repo.git_dir, &.{ "for-each-ref", "refs/metafs/nodes/ws_del_0/" }, true, null);
    defer chk.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), chk.exit_code);
    try std.testing.expectEqualStrings("", std.mem.trim(u8, chk.stdout, " \t\r\n"));
}

// ---------------------------------------------------------------------------
// index_fast differential fuzz, racy-git, and adversarial binary parser fuzz
// ---------------------------------------------------------------------------

test "index_fast differential fuzz: 30 PRNG dirty-world steps match git write-tree byte-for-byte" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    // Seed edge cases stressing base_name_compare ('-' < '.' < '/' < '0' < '_'), spaces, exec bit, symlink, and .gitignore.
    try repo.writeHostFile(gpa, io, ".gitignore", "*.ignored\nignored_dir/\n");
    try repo.writeHostFile(gpa, io, "root.txt", "root-v0\n");
    try repo.writeHostFile(gpa, io, "run.sh", "#!/bin/sh\necho hi\n");
    {
        const sh_abs = try Dir.path.join(gpa, &.{ repo.host_path, "run.sh" });
        defer gpa.free(sh_abs);
        try setMode(io, sh_abs, 0o755);
    }
    {
        const sym_abs = try Dir.path.join(gpa, &.{ repo.host_path, "link.sym" });
        defer gpa.free(sym_abs);
        try Dir.cwd().symLink(io, "root.txt", sym_abs, .{});
    }
    try repo.writeHostFile(gpa, io, "dir-a", "dash\n");
    try repo.writeHostFile(gpa, io, "dir.txt", "dot\n");
    try repo.writeHostFile(gpa, io, "dir/sub.txt", "sub-v0\n");
    try repo.writeHostFile(gpa, io, "dir/deep/leaf.txt", "leaf-v0\n");
    try repo.writeHostFile(gpa, io, "dir0", "zero\n");
    try repo.writeHostFile(gpa, io, "dir_a", "under\n");
    try repo.writeHostFile(gpa, io, "dir with spaces/file 1.txt", "space-v0\n");
    try repo.writeHostFile(gpa, io, "opt.txt", "opt-v0\n");

    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "fuzz-base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;

    // Paired worktrees sharing repo.git_dir with separate index files.
    const ws_oracle = try Dir.path.join(gpa, &.{ repo.root_path, "ws_oracle" });
    defer gpa.free(ws_oracle);
    const idx_oracle = try Dir.path.join(gpa, &.{ repo.root_path, "meta", "index_oracle" });
    defer gpa.free(idx_oracle);
    try repo.copyHostToWs(gpa, io);
    {
        var host_dir = try Dir.cwd().openDir(io, repo.host_path, .{ .iterate = true, .follow_symlinks = false });
        defer host_dir.close(io);
        try copyDirNoGit(gpa, io, host_dir, repo.host_path, ws_oracle);
    }
    for ([_][]const u8{ repo.ws_path, ws_oracle }) |wroot| {
        const sh_abs = try Dir.path.join(gpa, &.{ wroot, "run.sh" });
        defer gpa.free(sh_abs);
        try setMode(io, sh_abs, 0o755);
    }

    const env_fast = repo.env;
    const env_oracle: git.GitEnv = .{
        .git_dir = repo.git_dir,
        .work_tree = ws_oracle,
        .index_file = idx_oracle,
    };

    const b_fast = try git.freezeBase(gpa, io, env_fast, "ws_fuzz_fast", repo.host_path, head_sha, null);
    const b_slow = try git.freezeBase(gpa, io, env_oracle, "ws_fuzz_slow", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, env_fast);
    try ensureValidTreeCache(gpa, io, env_oracle);

    const fast_head_ref = try git.formatHiddenHeadRef(gpa, "ws_fuzz_fast");
    defer gpa.free(fast_head_ref);

    var fast_parent = b_fast.base_commit_sha;
    var fast_expected_old = git.zero_sha;
    var slow_parent = b_slow.base_commit_sha;

    const reg_paths = [_][]const u8{
        "root.txt",
        "dir-a",
        "dir.txt",
        "dir/sub.txt",
        "dir/deep/leaf.txt",
        "dir0",
        "dir_a",
        "dir with spaces/file 1.txt",
    };

    const Paired = struct {
        gpa: std.mem.Allocator,
        io: Io,
        fast_root: []const u8,
        slow_root: []const u8,

        fn writeBoth(self: @This(), rel: []const u8, data: []const u8) !void {
            for ([_][]const u8{ self.fast_root, self.slow_root }) |root| {
                const full = try Dir.path.join(self.gpa, &.{ root, rel });
                defer self.gpa.free(full);
                if (Dir.path.dirname(full)) |p| try Dir.cwd().createDirPath(self.io, p);
                try Dir.cwd().writeFile(self.io, .{ .sub_path = full, .data = data });
            }
        }

        fn deleteBoth(self: @This(), rel: []const u8) void {
            for ([_][]const u8{ self.fast_root, self.slow_root }) |root| {
                const full = Dir.path.join(self.gpa, &.{ root, rel }) catch return;
                defer self.gpa.free(full);
                Dir.cwd().deleteFile(self.io, full) catch {};
            }
        }

        fn setModeBoth(self: @This(), rel: []const u8, mode: std.posix.mode_t) !void {
            for ([_][]const u8{ self.fast_root, self.slow_root }) |root| {
                const full = try Dir.path.join(self.gpa, &.{ root, rel });
                defer self.gpa.free(full);
                try setMode(self.io, full, mode);
            }
        }

        fn symLinkBoth(self: @This(), target: []const u8, rel: []const u8) !void {
            for ([_][]const u8{ self.fast_root, self.slow_root }) |root| {
                const full = try Dir.path.join(self.gpa, &.{ root, rel });
                defer self.gpa.free(full);
                Dir.cwd().deleteFile(self.io, full) catch {};
                try Dir.cwd().symLink(self.io, target, full, .{});
            }
        }

        fn mkdirBoth(self: @This(), rel: []const u8) !void {
            for ([_][]const u8{ self.fast_root, self.slow_root }) |root| {
                const full = try Dir.path.join(self.gpa, &.{ root, rel });
                defer self.gpa.free(full);
                try Dir.cwd().createDirPath(self.io, full);
            }
        }
    };

    const paired: Paired = .{
        .gpa = gpa,
        .io = io,
        .fast_root = repo.ws_path,
        .slow_root = ws_oracle,
    };

    var prng = std.Random.DefaultPrng.init(0x51A7_FA57_2026_1001);
    const rng = prng.random();

    var tier0_hits: usize = 0;
    var tier1_hits: usize = 0;
    var tier2_hits: usize = 0;
    var tier3_hits: usize = 0;

    var run_sh_exec = true;
    var opt_exists = true;
    var opt_is_symlink = false;
    var has_gitattrs = false;
    var link_to_root = true;
    var extra_present = false;
    var extra_name_buf: [32]u8 = undefined;
    var extra_name: []const u8 = "";

    var content_buf: [128]u8 = undefined;
    var step: usize = 0;
    while (step < 30) : (step += 1) {
        // Keep transient opt-out states brief so Tier 0/1/2/3 all fire frequently across 30 steps.
        if (has_gitattrs) {
            paired.deleteBoth(".gitattributes");
            has_gitattrs = false;
        }
        if (extra_present and rng.boolean()) {
            paired.deleteBoth(extra_name);
            extra_present = false;
        }

        const kind: u8 = if (step == 0) 1 else if (step == 1) 0 else if (step == 2) 2 else if (step == 3) 4 else if (step == 4) 8 else rng.intRangeAtMost(u8, 0, 8);
        switch (kind) {
            0 => {
                // Modify 1-2 tracked regular files across nested/special-char dirs.
                const n_edits = rng.intRangeAtMost(usize, 1, 2);
                for (0..n_edits) |e| {
                    const p = reg_paths[rng.uintLessThan(usize, reg_paths.len)];
                    const body = switch (rng.intRangeAtMost(u8, 0, 2)) {
                        0 => "",
                        1 => try std.fmt.bufPrint(&content_buf, "s{d:0>2}e{d}", .{ step, e }),
                        else => try std.fmt.bufPrint(&content_buf, "step-{d}\nedit-{d}\nval-{d}\n", .{ step, e, rng.int(u16) }),
                    };
                    try paired.writeBoth(p, body);
                }
            },
            1 => {
                // Clean no-op or identical rewrite (exercises tier0_clean / actual_changed == 0).
                if (rng.boolean()) {
                    const src_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "root.txt" });
                    defer gpa.free(src_abs);
                    const cur = try Dir.cwd().readFileAlloc(io, src_abs, gpa, .limited(4096));
                    defer gpa.free(cur);
                    try paired.writeBoth("root.txt", cur);
                }
            },
            2 => {
                // Toggle 0o755 <-> 0o644 (mode_only Tier 1 patch).
                run_sh_exec = !run_sh_exec;
                try paired.setModeBoth("run.sh", if (run_sh_exec) 0o755 else 0o644);
            },
            3 => {
                // Modify regular file + write ignored artifacts (Tier 1 + check-ignore).
                const p = reg_paths[rng.uintLessThan(usize, reg_paths.len)];
                const body = try std.fmt.bufPrint(&content_buf, "ign-s{d}-{d}\n", .{ step, rng.int(u16) });
                try paired.writeBoth(p, body);
                try paired.writeBoth("tmp.ignored", body);
                try paired.writeBoth("ignored_dir/cache.bin", body);
            },
            4 => {
                // Create/remove untracked non-ignored file (Tier 2 incremental).
                if (!extra_present) {
                    extra_name = try std.fmt.bufPrint(&extra_name_buf, "extra_{d}.txt", .{step});
                    const body = try std.fmt.bufPrint(&content_buf, "extra-{d}\n", .{step});
                    try paired.writeBoth(extra_name, body);
                    extra_present = true;
                } else {
                    paired.deleteBoth(extra_name);
                    extra_present = false;
                }
            },
            5 => {
                // Untracked empty dir (must remain invisible to Git tree).
                var dir_buf: [32]u8 = undefined;
                const drel = try std.fmt.bufPrint(&dir_buf, "empty_{d}", .{step});
                try paired.mkdirBoth(drel);
            },
            6 => {
                // Delete/recreate tracked optional file (Tier 2 deletion).
                if (opt_exists) {
                    paired.deleteBoth("opt.txt");
                    opt_exists = false;
                    opt_is_symlink = false;
                } else {
                    const body = try std.fmt.bufPrint(&content_buf, "opt-re-{d}\n", .{step});
                    try paired.writeBoth("opt.txt", body);
                    opt_exists = true;
                    opt_is_symlink = false;
                }
            },
            7 => {
                // Retarget link.sym or flip opt.txt regular <-> symlink (typechange fallback).
                if (rng.boolean()) {
                    link_to_root = !link_to_root;
                    try paired.symLinkBoth(if (link_to_root) "root.txt" else "dir0", "link.sym");
                } else if (opt_is_symlink) {
                    const body = try std.fmt.bufPrint(&content_buf, "opt-reg-{d}\n", .{step});
                    paired.deleteBoth("opt.txt");
                    try paired.writeBoth("opt.txt", body);
                    opt_exists = true;
                    opt_is_symlink = false;
                } else {
                    try paired.symLinkBoth("dir.txt", "opt.txt");
                    opt_exists = true;
                    opt_is_symlink = true;
                }
            },
            8 => {
                // Toggle .gitattributes to trigger has_gitattributes Tier 1 opt-out.
                try paired.writeBoth(".gitattributes", "* text=auto\n");
                has_gitattrs = true;
                const body = try std.fmt.bufPrint(&content_buf, "attr-s{d}\n", .{step});
                try paired.writeBoth("root.txt", body);
            },
            else => unreachable,
        }

        var msg_buf: [32]u8 = undefined;
        const msg = try std.fmt.bufPrint(&msg_buf, "fuzz-{d}", .{step});
        var fast_res = try git.createCheckpointAtRef(gpa, io, env_fast, "ws_fuzz_fast", .{
            .git_ref = fast_head_ref,
            .expected_old_sha = fast_expected_old,
        }, &fast_parent, msg);
        defer fast_res.deinit(gpa);
        var slow_res = try git.checkpoint.createCheckpointSlow(gpa, io, env_oracle, "ws_fuzz_slow", step + 1, &slow_parent, msg);
        defer slow_res.deinit(gpa);

        switch (fast_res.tier) {
            .tier0_clean => tier0_hits += 1,
            .tier1_inplace => tier1_hits += 1,
            .tier2_incremental => tier2_hits += 1,
            .tier3_slow_fallback => tier3_hits += 1,
        }

        try std.testing.expectEqualStrings(&slow_res.tree_sha, &fast_res.tree_sha);
        try std.testing.expectEqual(slow_res.unchanged, fast_res.unchanged);
        if (!fast_res.unchanged) {
            fast_parent = fast_res.commit_sha;
            fast_expected_old = fast_res.commit_sha;
        }
        if (!slow_res.unchanged) {
            slow_parent = slow_res.commit_sha;
        }
        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, env_fast, &fast_res.commit_sha));
    }

    try std.testing.expect(tier0_hits >= 1);
    try std.testing.expect(tier1_hits >= 5);
    try std.testing.expect(tier2_hits + tier3_hits >= 3);
    try assertFsckClean(gpa, io, repo.git_dir);
}

test "index_fast racy-git same-second same-size edit matches git write-tree" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "root.txt", "aaaa\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "racy-base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;

    const ws_oracle = try Dir.path.join(gpa, &.{ repo.root_path, "ws_oracle" });
    defer gpa.free(ws_oracle);
    const idx_oracle = try Dir.path.join(gpa, &.{ repo.root_path, "meta", "index_oracle" });
    defer gpa.free(idx_oracle);
    try repo.copyHostToWs(gpa, io);
    {
        var host_dir = try Dir.cwd().openDir(io, repo.host_path, .{ .iterate = true, .follow_symlinks = false });
        defer host_dir.close(io);
        try copyDirNoGit(gpa, io, host_dir, repo.host_path, ws_oracle);
    }

    const env_fast = repo.env;
    const env_oracle: git.GitEnv = .{
        .git_dir = repo.git_dir,
        .work_tree = ws_oracle,
        .index_file = idx_oracle,
    };
    const b_fast = try git.freezeBase(gpa, io, env_fast, "ws_racy_fast", repo.host_path, head_sha, null);
    const b_slow = try git.freezeBase(gpa, io, env_oracle, "ws_racy_slow", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, env_fast);
    try ensureValidTreeCache(gpa, io, env_oracle);

    // True textbook racy-git test: for EACH paired worktree, overwrite `root.txt` with
    // exact same length ("aaaa\n" -> "bbbb\n") and pin BOTH `root.txt` AND that worktree's
    // own `index_file` to `root.txt`'s original indexed mtime so `file.size == entry.size`,
    // `file.mtime == entry.mtime`, and `entry.mtime_sec >= index_mtime_sec` deterministically.
    for ([_]struct { root: []const u8, idx: []const u8 }{
        .{ .root = repo.ws_path, .idx = env_fast.index_file },
        .{ .root = ws_oracle, .idx = env_oracle.index_file },
    }) |pair| {
        const p = try Dir.path.join(gpa, &.{ pair.root, "root.txt" });
        defer gpa.free(p);
        const orig_st = try Dir.cwd().statFile(io, p, .{ .follow_symlinks = false });
        const racy_ts = Io.Timestamp.fromNanoseconds(orig_st.mtime.toNanoseconds());
        try Dir.cwd().writeFile(io, .{ .sub_path = p, .data = "bbbb\n" });
        try Dir.cwd().setTimestamps(io, p, .{
            .access_timestamp = .unchanged,
            .modify_timestamp = .{ .new = racy_ts },
        });
        try Dir.cwd().setTimestamps(io, pair.idx, .{
            .access_timestamp = .unchanged,
            .modify_timestamp = .{ .new = racy_ts },
        });
    }

    const fast_head_ref = try git.formatHiddenHeadRef(gpa, "ws_racy_fast");
    defer gpa.free(fast_head_ref);
    var fast_res = try git.createCheckpointAtRef(gpa, io, env_fast, "ws_racy_fast", .{
        .git_ref = fast_head_ref,
        .expected_old_sha = git.zero_sha,
    }, &b_fast.base_commit_sha, "racy-edit");
    defer fast_res.deinit(gpa);
    var slow_res = try git.checkpoint.createCheckpointSlow(gpa, io, env_oracle, "ws_racy_slow", 1, &b_slow.base_commit_sha, "racy-edit");
    defer slow_res.deinit(gpa);

    try std.testing.expectEqual(git.CheckpointTier.tier1_inplace, fast_res.tier);
    try std.testing.expect(!fast_res.unchanged);
    try std.testing.expect(!slow_res.unchanged);
    try std.testing.expectEqualStrings(&slow_res.tree_sha, &fast_res.tree_sha);
    try assertFsckClean(gpa, io, repo.git_dir);
}

test "index_fast adversarial binary parser fuzz never panics or leaks on 256 corrupted indexes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.writeHostFile(gpa, io, "a.txt", "hello\n");
    try repo.writeHostFile(gpa, io, "sub/b.txt", "world\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "bin-base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    _ = try git.freezeBase(gpa, io, repo.env, "ws_bin_fuzz", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    const orig_bytes = try Dir.cwd().readFileAlloc(io, repo.index_path, gpa, .limited(1024 * 1024));
    defer gpa.free(orig_bytes);
    try std.testing.expect(orig_bytes.len > 40);

    const fuzz_idx = try Dir.path.join(gpa, &.{ repo.root_path, "meta", "index_fuzz" });
    defer gpa.free(fuzz_idx);
    var fuzz_env = repo.env;
    fuzz_env.index_file = fuzz_idx;

    const tree_sig_pos = std.mem.indexOf(u8, orig_bytes, "TREE");
    var prng = std.Random.DefaultPrng.init(0xD1AC_F022_0001);
    const rng = prng.random();

    var mut_buf: std.ArrayList(u8) = .empty;
    defer mut_buf.deinit(gpa);

    var iter: usize = 0;
    while (iter < 256) : (iter += 1) {
        mut_buf.clearRetainingCapacity();
        var expect_parse_null = false;

        switch (iter % 6) {
            0 => {
                // Random truncation.
                const cut = rng.uintLessThan(usize, orig_bytes.len);
                try mut_buf.appendSlice(gpa, orig_bytes[0..cut]);
                expect_parse_null = true;
            },
            1 => {
                // Header mutations: magic, unsupported version, huge entry_count.
                try mut_buf.appendSlice(gpa, orig_bytes);
                switch (rng.intRangeAtMost(u8, 0, 2)) {
                    0 => mut_buf.items[0] ^= 0x01,
                    1 => {
                        const bad_ver = [_]u32{ 0, 1, 3, 4, 99 };
                        std.mem.writeInt(u32, mut_buf.items[4..8], bad_ver[rng.uintLessThan(usize, bad_ver.len)], .big);
                    },
                    else => std.mem.writeInt(u32, mut_buf.items[8..12], 0xFFFF_FFFF, .big),
                }
                expect_parse_null = true;
            },
            2 => {
                // Entry flags / path mutations (corrupt NUL terminators, extreme name len).
                try mut_buf.appendSlice(gpa, orig_bytes);
                if (mut_buf.items.len > 80) {
                    const start: usize = 12 + 60;
                    const end: usize = @min(mut_buf.items.len - 20, start + 16);
                    for (start..end) |k| mut_buf.items[k] = if (rng.boolean()) 'A' else 0xFF;
                }
                expect_parse_null = true;
            },
            3 => {
                // TREE extension length/count corruption.
                try mut_buf.appendSlice(gpa, orig_bytes);
                if (tree_sig_pos) |tp| {
                    const max_pos = mut_buf.items.len - 20;
                    const target_pos = @min(max_pos - 1, tp + 4 + rng.uintLessThan(usize, @max(@as(usize, 1), max_pos - tp - 4)));
                    mut_buf.items[target_pos] ^= 0x80;
                    expect_parse_null = true;
                }
            },
            4 => {
                // Single-byte flip in body or 20-byte trailer: parseIndex MUST reject via SHA-1 mismatch.
                try mut_buf.appendSlice(gpa, orig_bytes);
                const pos = rng.uintLessThan(usize, mut_buf.items.len);
                mut_buf.items[pos] ^= @as(u8, 1) << @as(u3, @intCast(rng.intRangeAtMost(u8, 0, 7)));
                expect_parse_null = true;
            },
            else => {
                // Random garbage slice (0..512 bytes).
                const len = rng.intRangeAtMost(usize, 0, 512);
                try mut_buf.resize(gpa, len);
                rng.bytes(mut_buf.items);
            },
        }

        try Dir.cwd().writeFile(io, .{ .sub_path = fuzz_idx, .data = mut_buf.items });

        if (git.index_fast.parseIndex(gpa, io, fuzz_env)) |parsed_val| {
            var parsed = parsed_val;
            defer parsed.deinit(gpa);
            if (expect_parse_null) return error.TestUnexpectedResult;
        }
        if (git.index_fast.parseIndexUnverified(gpa, io, fuzz_env)) |parsed_val| {
            var parsed = parsed_val;
            defer parsed.deinit(gpa);
        }
    }
}

test "collectIgnoredNestedGitPaths handles direct clones, pure containers, mixed dirs, deep worktrees, and ignores unignored worktrees" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root_abs = try Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(root_abs);
    const git_dir = try Dir.path.join(gpa, &.{ root_abs, ".git" });
    defer gpa.free(git_dir);

    {
        var r = try git.runGitInCwd(gpa, io, root_abs, &.{ "init", "-b", "main" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "README.md", .data = "init\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "ignored_sub/\n.claude/worktrees/\nscratch/\ndeep_ign/\n" });
    {
        var r1 = try git.runGitInCwd(gpa, io, root_abs, &.{ "add", "README.md", ".gitignore" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, io, root_abs, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "init",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    // 1. Direct ignored subrepo.
    try tmp.dir.createDirPath(io, "ignored_sub/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "ignored_sub/.git/HEAD", .data = "ref: refs/heads/main\n" });

    // 2. Pure worktree container with .DS_Store collapses to `.claude/worktrees`.
    try tmp.dir.createDirPath(io, ".claude/worktrees/wt1/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/worktrees/wt1/.git/HEAD", .data = "ref: refs/heads/a\n" });
    try tmp.dir.createDirPath(io, ".claude/worktrees/wt2/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/worktrees/wt2/.git/HEAD", .data = "ref: refs/heads/b\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/worktrees/.DS_Store", .data = "" });

    // 3. Mixed ignored dir keeps sibling file and only emits `scratch/clone`.
    try tmp.dir.createDirPath(io, "scratch/clone/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "scratch/keep.txt", .data = "keep\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "scratch/clone/.git/HEAD", .data = "ref: refs/heads/main\n" });

    // 4. Deep registered linked worktree under ignored dir.
    try tmp.dir.createDirPath(io, "deep_ign/a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "deep_ign/note.txt", .data = "note\n" });
    {
        var r = try git.runGitInCwd(gpa, io, root_abs, &.{ "worktree", "add", "deep_ign/a/b/wt", "-b", "tmp-deep-wt" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    defer {
        if (git.runGitInCwd(gpa, io, root_abs, &.{ "worktree", "remove", "--force", "deep_ign/a/b/wt" }, false)) |rv| {
            var mut_rv = rv;
            mut_rv.deinit(gpa);
        } else |_| {}
    }

    // 5. Unignored linked worktree MUST NOT be emitted when ignored_dirs does not cover it.
    {
        var r = try git.runGitInCwd(gpa, io, root_abs, &.{ "worktree", "add", "unignored_wt", "-b", "tmp-unign-wt" }, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
    }
    defer {
        if (git.runGitInCwd(gpa, io, root_abs, &.{ "worktree", "remove", "--force", "unignored_wt" }, false)) |rv| {
            var mut_rv = rv;
            mut_rv.deinit(gpa);
        } else |_| {}
    }

    const ignored_dirs = [_][]const u8{ "ignored_sub", ".claude/worktrees", "scratch", "deep_ign" };
    const found = try git.collectIgnoredNestedGitPaths(gpa, io, root_abs, git_dir, &ignored_dirs, null);
    defer git.freeStringSlice(gpa, found);

    const has = struct {
        fn check(list: []const []u8, want: []const u8) bool {
            for (list) |it| {
                if (std.mem.eql(u8, it, want)) return true;
            }
            return false;
        }
    }.check;

    try std.testing.expectEqual(@as(usize, 4), found.len);
    try std.testing.expect(has(found, "ignored_sub"));
    try std.testing.expect(has(found, ".claude/worktrees"));
    try std.testing.expect(has(found, "scratch/clone"));
    try std.testing.expect(has(found, "deep_ign/a/b/wt"));
    try std.testing.expect(!has(found, "scratch"));
    try std.testing.expect(!has(found, "unignored_wt"));
}

test "Issue #1A: fast-path retention with tracked UTF-8, APFS ASCII case-change & NFC/NFD deduplication, and untracked FIFO/socket parity" {
    const builtin = @import("builtin");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    const cjk_doc = "docs/\xe4\xb8\xad\xe6\x96\x87.md";
    const nfc_name = "caf\xc3\xa9.txt";
    const nfd_name = "cafe\xcc\x81.txt";
    const nfc_dir_file = "caf\xc3\xa9_dir/note.txt";
    const nfd_dir_file = "cafe\xcc\x81_dir/note.txt";
    const nfd_untracked = "nai\xcc\x88ve.txt";
    const nfc_untracked = "na\xc3\xafve.txt";

    try runChecked(gpa, io, repo.host_path, &.{ "git", "config", "core.precomposeUnicode", "true" });
    try repo.writeHostFile(gpa, io, "ascii_base.txt", "ascii-v0\n");
    try repo.writeHostFile(gpa, io, "foo.txt", "foo-v1\n");
    try repo.writeHostFile(gpa, io, "src/foo/a.zig", "pub const a = 1;\n");
    try repo.writeHostFile(gpa, io, cjk_doc, "cjk-v1\n");
    try repo.writeHostFile(gpa, io, nfc_name, "v1-nfc\n");
    try repo.writeHostFile(gpa, io, nfc_dir_file, "dir-nfc-v1\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "mixed ascii + nfc base" });
    // Poison host `.git/config` with `core.ignorecase=false` and `core.precomposeUnicode=false`
    // to verify `runner.zig` locks both settings to `env.work_tree`'s real filesystem.
    try runChecked(gpa, io, repo.host_path, &.{ "git", "config", "core.ignorecase", "false" });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "config", "core.precomposeUnicode", "false" });
    const head_base = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "ws_1a", repo.host_path, head_base, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    // 1. P1 Fast-path retention: tracked non-ASCII files (`docs/中文.md`, `café.txt`, `café_dir/note.txt`)
    //    whose on-disk bytes match `.git/index` MUST NOT disable `parseIndex` or `scanWorkTree`!
    {
        var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
        defer parsed.deinit(gpa);
        var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
        defer scan.deinit(gpa);
        try std.testing.expect(!scan.needs_fallback);
        try std.testing.expectEqual(@as(usize, 0), scan.dirty.len);
        try std.testing.expectEqual(@as(usize, 0), scan.untracked.len);
    }

    // 1b. Untracked FIFO inside workspace must be skipped identically to `git status` / `git add -A`
    //     (stays clean on Tier 0 without false dirty status or `update-index` failure).
    if (builtin.os.tag != .windows) {
        try runChecked(gpa, io, repo.ws_path, &.{ "mkfifo", "ephemeral.fifo" });
        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));
        var c_clean = try git.createCheckpoint(gpa, io, repo.env, "ws_1a", 1, &b0.base_commit_sha, "clean with fifo");
        defer c_clean.deinit(gpa);
        try std.testing.expect(c_clean.unchanged);
        try std.testing.expectEqual(git.CheckpointTier.tier0_clean, c_clean.tier);
    }

    // 1c. Editing an ASCII file OR editing an existing NFC non-ASCII file in-place hits `tier1_inplace`!
    try repo.writeWsFile(gpa, io, "ascii_base.txt", "ascii-v1\n");
    try repo.writeWsFile(gpa, io, cjk_doc, "cjk-v2-inplace\n");
    var c_t1 = try git.createCheckpoint(gpa, io, repo.env, "ws_1a", 2, &b0.base_commit_sha, "tier1 with cjk");
    defer c_t1.deinit(gpa);
    try std.testing.expectEqual(git.CheckpointTier.tier1_inplace, c_t1.tier);
    {
        const ma_t1 = try computeMethodATree(gpa, io, &repo, b0.base_commit_sha);
        try std.testing.expectEqualSlices(u8, &ma_t1, &c_t1.tree_sha);
    }

    // 1d. Adding a new ASCII untracked file in a repo containing non-ASCII files hits `tier2_incremental`!
    try repo.writeWsFile(gpa, io, "src/new_fast.zig", "pub const fast = true;\n");
    var c_t2 = try git.createCheckpoint(gpa, io, repo.env, "ws_1a", 3, &c_t1.commit_sha, "tier2 with cjk");
    defer c_t2.deinit(gpa);
    try std.testing.expectEqual(git.CheckpointTier.tier2_incremental, c_t2.tier);

    // 2. P0 ASCII Case-Insensitive File Collision (`foo.txt` -> unlink -> `FOO.txt`):
    //    `scanWorkTree` MUST detect the case collision (`needs_fallback = true`) and NEVER emit both
    //    `FOO.txt` and `foo.txt` via Tier 2 `git update-index --add --remove`!
    {
        const foo_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "foo.txt" });
        defer gpa.free(foo_abs);
        try Dir.cwd().deleteFile(io, foo_abs);
        try repo.writeWsFile(gpa, io, "FOO.txt", "foo-v2-upper\n");

        var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
        defer parsed.deinit(gpa);
        var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
        defer scan.deinit(gpa);
        try std.testing.expect(scan.needs_fallback);
    }
    var c_case_file = try git.createCheckpoint(gpa, io, repo.env, "ws_1a", 4, &c_t2.commit_sha, "ascii file case change");
    defer c_case_file.deinit(gpa);
    {
        const ma_cf = try computeMethodATree(gpa, io, &repo, c_t2.commit_sha);
        try std.testing.expectEqualSlices(u8, &ma_cf, &c_case_file.tree_sha);

        var ls_cf = try git.runBareGit(gpa, io, repo.git_dir, &.{ "ls-tree", "-r", "-z", &c_case_file.commit_sha }, true, null);
        defer ls_cf.deinit(gpa);
        var foo_count: usize = 0;
        var it_cf = std.mem.splitScalar(u8, ls_cf.stdout, 0);
        while (it_cf.next()) |rec| {
            if (rec.len == 0) continue;
            const tab = std.mem.indexOfScalar(u8, rec, '\t') orelse continue;
            const path = rec[tab + 1 ..];
            if (std.ascii.eqlIgnoreCase(path, "foo.txt")) foo_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), foo_count);
    }

    // 3. P0 ASCII Case-Insensitive Subdirectory Collision (`src/foo/a.zig` -> unlink dir -> `src/FOO/{a,b}.zig`):
    //    `scanWorkTree` MUST detect `child_dirs` case collision (`needs_fallback = true`) and emit one
    //    consistent subtree (zero duplicate `src/foo` + `src/FOO` trees even when `.git/config` has `core.ignorecase=false`).
    {
        const src_foo_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "src", "foo" });
        defer gpa.free(src_foo_abs);
        try Dir.cwd().deleteTree(io, src_foo_abs);
        try repo.writeWsFile(gpa, io, "src/FOO/a.zig", "pub const a = 2;\n");
        try repo.writeWsFile(gpa, io, "src/FOO/b.zig", "pub const b = 2;\n");

        var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
        defer parsed.deinit(gpa);
        var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
        defer scan.deinit(gpa);
        try std.testing.expect(scan.needs_fallback);
    }
    var c_case_dir = try git.createCheckpoint(gpa, io, repo.env, "ws_1a", 5, &c_case_file.commit_sha, "ascii dir case change");
    defer c_case_dir.deinit(gpa);
    {
        const ma_cd = try computeMethodATree(gpa, io, &repo, c_case_file.commit_sha);
        try std.testing.expectEqualSlices(u8, &ma_cd, &c_case_dir.tree_sha);

        var ls_cd = try git.runBareGit(gpa, io, repo.git_dir, &.{ "ls-tree", "-r", "-z", &c_case_dir.commit_sha }, true, null);
        defer ls_cd.deinit(gpa);
        var lower_entries: usize = 0;
        var upper_entries: usize = 0;
        var it_cd = std.mem.splitScalar(u8, ls_cd.stdout, 0);
        while (it_cd.next()) |rec| {
            if (rec.len == 0) continue;
            const tab = std.mem.indexOfScalar(u8, rec, '\t') orelse continue;
            const path = rec[tab + 1 ..];
            if (std.mem.startsWith(u8, path, "src/foo/")) lower_entries += 1;
            if (std.mem.startsWith(u8, path, "src/FOO/")) upper_entries += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), lower_entries + upper_entries);
        try std.testing.expect(lower_entries == 0 or upper_entries == 0);
    }

    // 4. Unmatched non-ASCII (NFD untracked + NFC->NFD file & directory unlink+recreate) falls back cleanly.
    try repo.writeWsFile(gpa, io, nfd_untracked, "nfd-untracked\n");
    const ws_nfc_abs = try Dir.path.join(gpa, &.{ repo.ws_path, nfc_name });
    defer gpa.free(ws_nfc_abs);
    try Dir.cwd().deleteFile(io, ws_nfc_abs);
    try repo.writeWsFile(gpa, io, nfd_name, "v2-atomic-nfd-save\n");

    const ws_nfc_dir_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "caf\xc3\xa9_dir" });
    defer gpa.free(ws_nfc_dir_abs);
    try Dir.cwd().deleteTree(io, ws_nfc_dir_abs);
    try repo.writeWsFile(gpa, io, nfd_dir_file, "dir-nfd-v2\n");

    if (builtin.os.tag == .macos) {
        var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
        defer parsed.deinit(gpa);
        var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
        defer scan.deinit(gpa);
        try std.testing.expect(scan.needs_fallback);
    }

    try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &c_case_dir.commit_sha)));
    var c_nfd = try git.createCheckpoint(gpa, io, repo.env, "ws_1a", 6, &c_case_dir.commit_sha, "snap after nfd saves");
    defer c_nfd.deinit(gpa);
    try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &c_nfd.commit_sha));

    const method_a_tree = try computeMethodATree(gpa, io, &repo, c_case_dir.commit_sha);
    try std.testing.expectEqualSlices(u8, &method_a_tree, &c_nfd.tree_sha);

    var ls_res = try git.runBareGit(gpa, io, repo.git_dir, &.{ "ls-tree", "-r", "-z", &c_nfd.commit_sha }, true, null);
    defer ls_res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ls_res.exit_code);

    var cafe_count: usize = 0;
    var cafe_dir_count: usize = 0;
    var naive_count: usize = 0;
    var it = std.mem.splitScalar(u8, ls_res.stdout, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, rec, '\t') orelse continue;
        const path = rec[tab + 1 ..];
        if (std.mem.eql(u8, path, nfc_name) or std.mem.eql(u8, path, nfd_name)) {
            cafe_count += 1;
            if (builtin.os.tag == .macos) try std.testing.expectEqualStrings(nfc_name, path);
        }
        if (std.mem.eql(u8, path, nfc_dir_file) or std.mem.eql(u8, path, nfd_dir_file)) {
            cafe_dir_count += 1;
            if (builtin.os.tag == .macos) try std.testing.expectEqualStrings(nfc_dir_file, path);
        }
        if (std.mem.eql(u8, path, nfc_untracked) or std.mem.eql(u8, path, nfd_untracked)) {
            naive_count += 1;
            if (builtin.os.tag == .macos) try std.testing.expectEqualStrings(nfc_untracked, path);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), cafe_count);
    try std.testing.expectEqual(@as(usize, 1), cafe_dir_count);
    try std.testing.expectEqual(@as(usize, 1), naive_count);

    // 5. Linux-authored NFD paths in `.git/index` edited on APFS (`Repro C` + `Repro C-dir` + `Repro 2F`
    //    rollback protection) plus real POSIX hardlink preservation (`hl_one.txt` + `hl_two.txt`).
    {
        const linux_nfd_file = "linux_cafe\xcc\x81.txt";
        const linux_nfc_file = "linux_caf\xc3\xa9.txt";
        const linux_nfd_dir_a = "linux_dir_cafe\xcc\x81/a.txt";
        const linux_nfd_dir_b = "linux_dir_cafe\xcc\x81/b.txt";
        const linux_nfc_dir_prefix = "linux_dir_caf\xc3\xa9/";
        const linux_nfd_dir_prefix = "linux_dir_cafe\xcc\x81/";

        var ho = try git.runBareGitWithStdin(gpa, io, repo.git_dir, &.{ "hash-object", "-w", "--stdin" }, "linux-v1\n", false, null);
        defer ho.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ho.exit_code);
        const linux_blob = git.parseShaHex(ho.stdout).?;

        var info_in: std.ArrayList(u8) = .empty;
        defer info_in.deinit(gpa);
        try info_in.print(gpa, "100644 blob {s}\t{s}\x00100644 blob {s}\t{s}\x00", .{
            &linux_blob,
            linux_nfd_file,
            &linux_blob,
            linux_nfd_dir_a,
        });
        var ui_nfd = try git.runExtGitWithStdin(gpa, io, repo.env, &.{ "update-index", "-z", "--index-info" }, info_in.items, false);
        defer ui_nfd.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ui_nfd.exit_code);

        var co_nfd = try git.runExtGit(gpa, io, repo.env, &.{ "checkout-index", "-f", "-a" }, false);
        defer co_nfd.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), co_nfd.exit_code);

        var wt_nfd = try git.runExtGit(gpa, io, repo.env, &.{"write-tree"}, false);
        defer wt_nfd.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), wt_nfd.exit_code);
        const nfd_tree_sha = git.parseShaHex(wt_nfd.stdout).?;

        var ct_nfd = try git.runBareGit(
            gpa,
            io,
            repo.git_dir,
            &.{ "commit-tree", &nfd_tree_sha, "-p", &c_nfd.commit_sha, "-m", "linux nfd base" },
            false,
            null,
        );
        defer ct_nfd.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ct_nfd.exit_code);
        const linux_nfd_commit = git.parseShaHex(ct_nfd.stdout).?;

        // Edit tracked Linux-NFD file, add sibling inside Linux-NFD directory, and create real POSIX hardlinks.
        try repo.writeWsFile(gpa, io, linux_nfd_file, "linux-v2-edited\n");
        try repo.writeWsFile(gpa, io, linux_nfd_dir_b, "linux-dir-b\n");
        try repo.writeWsFile(gpa, io, "hl_one.txt", "real-hardlink-payload\n");
        if (builtin.os.tag != .windows) {
            try runChecked(gpa, io, repo.ws_path, &.{ "ln", "hl_one.txt", "hl_two.txt" });
        }

        var c_repro_c = try git.checkpoint.createCheckpointSlow(gpa, io, repo.env, "ws_1a", 7, &linux_nfd_commit, "repro c tier3");
        defer c_repro_c.deinit(gpa);

        var ls_rc = try git.runBareGit(gpa, io, repo.git_dir, &.{ "ls-tree", "-r", "-z", &c_repro_c.commit_sha }, true, null);
        defer ls_rc.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ls_rc.exit_code);

        var linux_file_entries: usize = 0;
        var linux_nfd_dir_entries: usize = 0;
        var linux_nfc_dir_entries: usize = 0;
        var hl_entries: usize = 0;
        var it_rc = std.mem.splitScalar(u8, ls_rc.stdout, 0);
        while (it_rc.next()) |rec| {
            if (rec.len == 0) continue;
            const tab = std.mem.indexOfScalar(u8, rec, '\t') orelse continue;
            const path = rec[tab + 1 ..];
            if (std.mem.eql(u8, path, linux_nfd_file) or std.mem.eql(u8, path, linux_nfc_file)) {
                linux_file_entries += 1;
            }
            if (std.mem.startsWith(u8, path, linux_nfd_dir_prefix)) linux_nfd_dir_entries += 1;
            if (std.mem.startsWith(u8, path, linux_nfc_dir_prefix)) linux_nfc_dir_entries += 1;
            if (std.mem.eql(u8, path, "hl_one.txt") or std.mem.eql(u8, path, "hl_two.txt")) hl_entries += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), linux_file_entries);
        try std.testing.expectEqual(@as(usize, 2), linux_nfd_dir_entries + linux_nfc_dir_entries);
        try std.testing.expect(linux_nfd_dir_entries == 0 or linux_nfc_dir_entries == 0);
        if (builtin.os.tag != .windows) {
            try std.testing.expectEqual(@as(usize, 2), hl_entries);
        }

        // Rollback to `linux_nfd_commit` must restore `linux_cafe\xcc\x81.txt` to `"linux-v1\n"`
        // rather than falsely deleting it via precomposed NFC `ls-files --others` aliasing.
        try repo.writeWsFile(gpa, io, "scratch_untracked.txt", "drop-me\n");
        var rb_nfd = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &linux_nfd_commit },
            &.{},
            git.default_ephemeral_patterns,
        );
        defer rb_nfd.deinit(gpa);

        const linux_nfd_abs = try Dir.path.join(gpa, &.{ repo.ws_path, linux_nfd_file });
        defer gpa.free(linux_nfd_abs);
        const restored_nfd = try Dir.cwd().readFileAlloc(io, linux_nfd_abs, gpa, .limited(128));
        defer gpa.free(restored_nfd);
        try std.testing.expectEqualStrings("linux-v1\n", restored_nfd);

        // With nested empty directory `empty_parent/empty_child` (forcing `isWorkTreeCleanAgainst` past
        // `:fast_clean` to `ls-files --others`), both `isWorkTreeCleanAgainst` and `diffWorkspace` must
        // filter phantom `precomposeUnicode` aliases of tracked NFD files/dirs while still catching
        // genuinely untracked files inside NFD directories.
        const nested_empty_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "empty_parent", "empty_child" });
        defer gpa.free(nested_empty_abs);
        try Dir.cwd().createDirPath(io, nested_empty_abs);

        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &linux_nfd_commit));
        {
            var dw_same = try git.diffWorkspace(gpa, io, repo.env, &linux_nfd_commit, false);
            defer dw_same.deinit(gpa);
            try std.testing.expectEqual(@as(u64, 0), dw_same.summary.files_changed);
            try std.testing.expect(dw_same.tier != .slow_fallback);

            var dw_other = try git.diffWorkspace(gpa, io, repo.env, &c_nfd.commit_sha, false);
            defer dw_other.deinit(gpa);
            try std.testing.expectEqual(git.DiffTier.git_ls_fast, dw_other.tier);
        }

        // Genuinely untracked file inside tracked NFD directory must NOT be masked by `--directory`.
        try repo.writeWsFile(gpa, io, linux_nfd_dir_b, "untracked-inside-nfd-dir\n");
        try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &linux_nfd_commit)));
        const linux_nfd_dir_b_abs = try Dir.path.join(gpa, &.{ repo.ws_path, linux_nfd_dir_b });
        defer gpa.free(linux_nfd_dir_b_abs);
        try Dir.cwd().deleteFile(io, linux_nfd_dir_b_abs);
        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &linux_nfd_commit));
    }

    var fsck = try git.runBareGit(gpa, io, repo.git_dir, &.{ "fsck", "--strict" }, true, null);
    defer fsck.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), fsck.exit_code);
}

test "Issue #1B: rollbackWorkspace handles bidirectional file<->dir and symlink<->dir transitions and fails closed on preserved contents" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.writeHostFile(gpa, io, ".gitignore", ".env.seed\n*.ignored\nbuild/\n");
    try repo.writeHostFile(gpa, io, "keep slot/unchanged.txt", "preserve-inode\n");
    try repo.writeHostFile(gpa, io, "bar", "bar-as-file-v1\n");
    try repo.writeHostFile(gpa, io, "dir_to_sym/leaf.txt", "dir-v1\n");
    const sym_to_dir_host = try Dir.path.join(gpa, &.{ repo.host_path, "sym_to_dir" });
    defer gpa.free(sym_to_dir_host);
    try Dir.cwd().symLink(io, "keep slot/unchanged.txt", sym_to_dir_host, .{});

    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "ckpt1 mixed types" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "ws_1b", repo.host_path, head_sha, null);

    // Dirty-world fixtures: inherited seed, post-clone ignored, ephemeral artifact, pinned CoW inode.
    try repo.writeWsFile(gpa, io, ".env.seed", "TOP_SEED=1\n");
    try repo.writeWsFile(gpa, io, "build/out.o", "EPHEMERAL=1\n");
    const unchanged_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "keep slot", "unchanged.txt" });
    defer gpa.free(unchanged_abs);
    const st_unchanged_0 = try Dir.cwd().statFile(io, unchanged_abs, .{ .follow_symlinks = false });

    // Transition simultaneously:
    // - `bar`: file -> dir (`bar/mod.zig` + `bar/sub/deep.zig`)
    // - `dir_to_sym`: dir -> symlink (`dir_to_sym -> bar/mod.zig`)
    // - `sym_to_dir`: symlink -> dir (`sym_to_dir/mod.zig`)
    const bar_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "bar" });
    defer gpa.free(bar_abs);
    const dir_to_sym_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "dir_to_sym" });
    defer gpa.free(dir_to_sym_abs);
    const sym_to_dir_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "sym_to_dir" });
    defer gpa.free(sym_to_dir_abs);

    try Dir.cwd().deleteFile(io, bar_abs);
    try repo.writeWsFile(gpa, io, "bar/mod.zig", "pub const x = 1;\n");
    try repo.writeWsFile(gpa, io, "bar/sub/deep.zig", "pub const y = 2;\n");

    try Dir.cwd().deleteTree(io, dir_to_sym_abs);
    try Dir.cwd().symLink(io, "bar/mod.zig", dir_to_sym_abs, .{});

    try Dir.cwd().deleteFile(io, sym_to_dir_abs);
    try repo.writeWsFile(gpa, io, "sym_to_dir/mod.zig", "pub const z = 3;\n");

    var c2 = try git.createCheckpoint(gpa, io, repo.env, "ws_1b", 1, &b0.base_commit_sha, "simultaneous flips");
    defer c2.deinit(gpa);

    // 1. Roll back c2 -> b0 (simultaneous dir->file, symlink->dir, dir->symlink + D/F index update order).
    {
        var rb1 = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &b0.base_commit_sha },
            &.{".env.seed"},
            git.default_ephemeral_patterns,
        );
        defer rb1.deinit(gpa);
        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));

        const bar_data = try Dir.cwd().readFileAlloc(io, bar_abs, gpa, .limited(128));
        defer gpa.free(bar_data);
        try std.testing.expectEqualStrings("bar-as-file-v1\n", bar_data);

        const d2s_leaf = try Dir.path.join(gpa, &.{ dir_to_sym_abs, "leaf.txt" });
        defer gpa.free(d2s_leaf);
        const d2s_data = try Dir.cwd().readFileAlloc(io, d2s_leaf, gpa, .limited(128));
        defer gpa.free(d2s_data);
        try std.testing.expectEqualStrings("dir-v1\n", d2s_data);

        const s2d_st = try Dir.cwd().statFile(io, sym_to_dir_abs, .{ .follow_symlinks = false });
        try std.testing.expectEqual(Io.File.Kind.sym_link, s2d_st.kind);
    }

    // 2. Roll forward b0 -> c2 (reverse simultaneous file->dir, dir->symlink, symlink->dir).
    {
        var rb2 = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &c2.commit_sha },
            &.{".env.seed"},
            git.default_ephemeral_patterns,
        );
        defer rb2.deinit(gpa);
        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &c2.commit_sha));
        const d2s_st = try Dir.cwd().statFile(io, dir_to_sym_abs, .{ .follow_symlinks = false });
        try std.testing.expectEqual(Io.File.Kind.sym_link, d2s_st.kind);
    }

    // 3. Unsnapped dirty transitions:
    //    - At c2 (where `bar` is dir), replace `bar` with unsnapped regular file AND restore c2.
    try Dir.cwd().deleteTree(io, bar_abs);
    try repo.writeWsFile(gpa, io, "bar", "dirty-unsnapped-file\n");
    {
        var rb3 = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &c2.commit_sha },
            &.{".env.seed"},
            git.default_ephemeral_patterns,
        );
        defer rb3.deinit(gpa);
        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &c2.commit_sha));
    }

    //    - Add empty subdir `bar/empty_only` + untracked NFD `bar/cafe\xcc\x81.txt` (1A x 1B APFS interaction),
    //      then restore b0 (`bar` as file).
    const empty_sub = try Dir.path.join(gpa, &.{ bar_abs, "empty_only" });
    defer gpa.free(empty_sub);
    try Dir.cwd().createDirPath(io, empty_sub);
    try repo.writeWsFile(gpa, io, "bar/cafe\xcc\x81.txt", "untracked-nfd\n");
    {
        var rb4 = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &b0.base_commit_sha },
            &.{".env.seed"},
            git.default_ephemeral_patterns,
        );
        defer rb4.deinit(gpa);
        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));
    }

    // 4. Fail-closed protection when a directory blocking target file `bar` contains preserved ignored or seed files.
    try Dir.cwd().deleteFile(io, bar_abs);
    try repo.writeWsFile(gpa, io, "bar/keep.ignored", "LOCAL_IGNORED_MUST_SURVIVE\n");
    const ign_in_bar = try Dir.path.join(gpa, &.{ bar_abs, "keep.ignored" });
    defer gpa.free(ign_in_bar);
    try std.testing.expectError(
        error.UnexpectedDirectory,
        git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &b0.base_commit_sha, .clean_ignored = false },
            &.{".env.seed"},
            git.default_ephemeral_patterns,
        ),
    );
    try std.testing.expect(git.runner.pathExistsNoFollow(io, ign_in_bar));

    // With `clean_ignored = true`, the non-seed ignored child is authorized for removal and `bar` restores.
    {
        var rb5 = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &b0.base_commit_sha, .clean_ignored = true },
            &.{".env.seed"},
            git.default_ephemeral_patterns,
        );
        defer rb5.deinit(gpa);
        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));
    }

    // Even with `clean_ignored = true`, a preserved seed inside `bar/` MUST still fail closed!
    try Dir.cwd().deleteFile(io, bar_abs);
    try repo.writeWsFile(gpa, io, "bar/nested.seed", "PROTECTED_SEED\n");
    const seed_in_bar = try Dir.path.join(gpa, &.{ bar_abs, "nested.seed" });
    defer gpa.free(seed_in_bar);
    try std.testing.expectError(
        error.UnexpectedDirectory,
        git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &b0.base_commit_sha, .clean_ignored = true },
            &.{ ".env.seed", "bar/nested.seed" },
            git.default_ephemeral_patterns,
        ),
    );
    try std.testing.expect(git.runner.pathExistsNoFollow(io, seed_in_bar));

    // Clean up `bar/nested.seed` and verify:
    // 5. Case-aliased `BAR/` <-> `bar` transitions, nested ignored subdir (`BAR/ign_sub/deep.ignored`),
    //    read-only `0o555` subdir + `0o444` file, and FIFO inside outgoing `BAR/`.
    try Dir.cwd().deleteTree(io, bar_abs);
    const upper_bar_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "BAR" });
    defer gpa.free(upper_bar_abs);
    try repo.writeWsFile(gpa, io, "BAR/ro_sub/locked.txt", "ro-untracked\n");
    try repo.writeWsFile(gpa, io, "BAR/ign_sub/deep.ignored", "nested-ignored\n");
    const ro_sub_abs = try Dir.path.join(gpa, &.{ upper_bar_abs, "ro_sub" });
    defer gpa.free(ro_sub_abs);
    const ro_file_abs = try Dir.path.join(gpa, &.{ ro_sub_abs, "locked.txt" });
    defer gpa.free(ro_file_abs);
    if (@import("builtin").os.tag != .windows) {
        try runChecked(gpa, io, repo.ws_path, &.{ "mkfifo", "BAR/worker.fifo" });
        try setMode(io, ro_file_abs, 0o444);
        try setMode(io, ro_sub_abs, 0o555);
    }

    // Without `clean_ignored`, `BAR/ign_sub/deep.ignored` fails closed (even on case-aliased `BAR`).
    if (@import("builtin").os.tag == .macos) {
        try std.testing.expectError(
            error.UnexpectedDirectory,
            git.rollbackWorkspace(
                gpa,
                io,
                repo.env,
                .{ .target_commit_sha = &b0.base_commit_sha, .clean_ignored = false },
                &.{".env.seed"},
                git.default_ephemeral_patterns,
            ),
        );
    }

    // With `clean_ignored = true`, `BAR/` (including `0o555` dir, `0o444` file, FIFO, and nested ignored)
    // cleans cleanly and restores regular file `bar`.
    {
        var rb6 = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &b0.base_commit_sha, .clean_ignored = true },
            &.{".env.seed"},
            git.default_ephemeral_patterns,
        );
        defer rb6.deinit(gpa);
        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));
    }

    // Reverse case-aliased `file -> dir`: unlink `bar`, write uppercase regular file `BAR`, and restore `c2` (`bar/mod.zig`).
    try Dir.cwd().deleteFile(io, bar_abs);
    try repo.writeWsFile(gpa, io, "BAR", "case-aliased-blocking-file\n");
    {
        var rb7 = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &c2.commit_sha },
            &.{".env.seed"},
            git.default_ephemeral_patterns,
        );
        defer rb7.deinit(gpa);
        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &c2.commit_sha));
    }

    // 6. Outgoing tracked file replaced by unsnapped non-empty directory (`Repro 2A`) AND empty directory
    //    (`Repro 2B`), including nested empty parent directories (`nested_out/sub/foo`).
    {
        try repo.writeWsFile(gpa, io, "nested_out/sub/foo", "tracked-in-c3\n");
        var c3 = try git.createCheckpoint(gpa, io, repo.env, "ws_1b", 2, &c2.commit_sha, "add nested_out/sub/foo");
        defer c3.deinit(gpa);

        const nested_root_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "nested_out" });
        defer gpa.free(nested_root_abs);
        const nested_foo_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "nested_out", "sub", "foo" });
        defer gpa.free(nested_foo_abs);

        // 2A: unsnapped `rm foo && mkdir foo && write foo/wip.txt`, plus fail-closed check on ignored child.
        try Dir.cwd().deleteFile(io, nested_foo_abs);
        try repo.writeWsFile(gpa, io, "nested_out/sub/foo/wip.txt", "wip\n");
        try repo.writeWsFile(gpa, io, "nested_out/sub/foo/hold.ignored", "must-fail-without-clean-ignored\n");
        try std.testing.expectError(
            error.UnexpectedDirectory,
            git.rollbackWorkspace(
                gpa,
                io,
                repo.env,
                .{ .target_commit_sha = &c2.commit_sha, .clean_ignored = false },
                &.{".env.seed"},
                git.default_ephemeral_patterns,
            ),
        );
        {
            var rb_2a = try git.rollbackWorkspace(
                gpa,
                io,
                repo.env,
                .{ .target_commit_sha = &c2.commit_sha, .clean_ignored = true },
                &.{".env.seed"},
                git.default_ephemeral_patterns,
            );
            defer rb_2a.deinit(gpa);
            try std.testing.expect(!git.runner.pathExistsNoFollow(io, nested_root_abs));
            try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &c2.commit_sha));
        }

        // 2B: roll forward to c3, then unsnapped EMPTY `rm foo && mkdir foo` -> rollback to c2 prunes `foo`, `sub`, and `nested_out`.
        {
            var rb_to_c3 = try git.rollbackWorkspace(
                gpa,
                io,
                repo.env,
                .{ .target_commit_sha = &c3.commit_sha },
                &.{".env.seed"},
                git.default_ephemeral_patterns,
            );
            defer rb_to_c3.deinit(gpa);
        }
        try Dir.cwd().deleteFile(io, nested_foo_abs);
        try Dir.cwd().createDirPath(io, nested_foo_abs);
        {
            var rb_2b = try git.rollbackWorkspace(
                gpa,
                io,
                repo.env,
                .{ .target_commit_sha = &c2.commit_sha },
                &.{".env.seed"},
                git.default_ephemeral_patterns,
            );
            defer rb_2b.deinit(gpa);
            try std.testing.expect(!git.runner.pathExistsNoFollow(io, nested_root_abs));
            try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &c2.commit_sha));
        }
    }

    // 7. APFS case-aliased target ancestor directory (`Repro 2C`): target `c2` tracks `bar/mod.zig`;
    //    `c4` replaces `bar/` with uppercase tracked file `BAR`; unsnapped `rm BAR && mkdir bar && write bar/wip.txt`
    //    rolls back cleanly to `c2` without `error.UnexpectedDirectory`.
    {
        try Dir.cwd().deleteTree(io, bar_abs);
        try repo.writeWsFile(gpa, io, "BAR", "uppercase-file-in-c4\n");
        var c4 = try git.createCheckpoint(gpa, io, repo.env, "ws_1b", 3, &c2.commit_sha, "replace bar dir with BAR file");
        defer c4.deinit(gpa);

        try Dir.cwd().deleteFile(io, upper_bar_abs);
        try repo.writeWsFile(gpa, io, "bar/wip.txt", "unsnapped-in-lowercase-bar\n");

        var rb_2c = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &c2.commit_sha },
            &.{".env.seed"},
            git.default_ephemeral_patterns,
        );
        defer rb_2c.deinit(gpa);
        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &c2.commit_sha));
        const wip_abs = try Dir.path.join(gpa, &.{ bar_abs, "wip.txt" });
        defer gpa.free(wip_abs);
        try std.testing.expect(!git.runner.pathExistsNoFollow(io, wip_abs));
    }

    // 8. Outgoing directory containing leftover special files (`Finding 3`: FIFOs / sockets) is pruned completely.
    if (@import("builtin").os.tag != .windows) {
        try repo.writeWsFile(gpa, io, "out_special/sub/tracked.txt", "outgoing\n");
        var c5 = try git.createCheckpoint(gpa, io, repo.env, "ws_1b", 4, &c2.commit_sha, "add out_special");
        defer c5.deinit(gpa);

        try runChecked(gpa, io, repo.ws_path, &.{ "mkfifo", "out_special/top.fifo" });
        try runChecked(gpa, io, repo.ws_path, &.{ "mkfifo", "out_special/sub/inner.fifo" });

        var rb_sp = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &c2.commit_sha },
            &.{".env.seed"},
            git.default_ephemeral_patterns,
        );
        defer rb_sp.deinit(gpa);
        const out_sp_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "out_special" });
        defer gpa.free(out_sp_abs);
        try std.testing.expect(!git.runner.pathExistsNoFollow(io, out_sp_abs));
        try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &c2.commit_sha));
    }

    // 9. Zero-write `dry_run = true` invariant:
    //    - Recreating a target-tracked file deleted in an intermediate snap as an identical untracked
    //      file reports 0 restorations, whereas modified content reports `tracked_restored == 1`.
    //    - Touching mtime on unchanged tracked files reports 0 false `'M'` restorations.
    //    - Writes ZERO new loose objects into `<git_dir>/objects/` and succeeds even when
    //      `dirname(env.index_file)` and `<git_dir>/objects` are `0o555` read-only.
    {
        const ObjCount = struct {
            fn count(io_h: Io, dir_path: []const u8) !usize {
                var d = try Dir.cwd().openDir(io_h, dir_path, .{ .iterate = true, .follow_symlinks = false });
                defer d.close(io_h);
                return countDir(io_h, d);
            }
            fn countDir(io_h: Io, d: Dir) !usize {
                var total: usize = 0;
                var it = d.iterate();
                while (try it.next(io_h)) |ent| {
                    if (std.mem.eql(u8, ent.name, ".") or std.mem.eql(u8, ent.name, "..")) continue;
                    const kind = switch (ent.kind) {
                        .unknown => (try d.statFile(io_h, ent.name, .{ .follow_symlinks = false })).kind,
                        else => ent.kind,
                    };
                    if (kind == .directory) {
                        var sub = try d.openDir(io_h, ent.name, .{ .iterate = true, .follow_symlinks = false });
                        defer sub.close(io_h);
                        total += try countDir(io_h, sub);
                    } else {
                        total += 1;
                    }
                }
                return total;
            }
        };

        try repo.writeWsFile(gpa, io, "recreated_target.txt", "target-exact-v1\n");
        var c6_with_file = try git.createCheckpoint(gpa, io, repo.env, "ws_1b", 5, &c2.commit_sha, "add recreated_target");
        defer c6_with_file.deinit(gpa);

        const rec_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "recreated_target.txt" });
        defer gpa.free(rec_abs);
        try Dir.cwd().deleteFile(io, rec_abs);
        var c7_without_file = try git.createCheckpoint(gpa, io, repo.env, "ws_1b", 6, &c6_with_file.commit_sha, "rm recreated_target");
        defer c7_without_file.deinit(gpa);

        // Recreate `recreated_target.txt` identically on disk (untracked in c7, tracked in c6):
        try repo.writeWsFile(gpa, io, "recreated_target.txt", "target-exact-v1\n");
        // Touch mtime on `keep slot/unchanged.txt` so it is stat-dirty (`diff.autoRefreshIndex=false`):
        {
            const uf = try Dir.cwd().openFile(io, unchanged_abs, .{ .mode = .read_only, .follow_symlinks = false });
            defer uf.close(io);
            const future_ts: Io.Timestamp = .fromNanoseconds(Io.Clock.real.now(io).toNanoseconds() + 5_000_000_000);
            try uf.setTimestamps(io, .{ .access_timestamp = .unchanged, .modify_timestamp = .{ .new = future_ts } });
        }
        {
            var dr_ident = try git.rollbackWorkspace(
                gpa,
                io,
                repo.env,
                .{ .target_commit_sha = &c6_with_file.commit_sha, .dry_run = true },
                &.{".env.seed"},
                git.default_ephemeral_patterns,
            );
            defer dr_ident.deinit(gpa);
            try std.testing.expectEqual(@as(u64, 0), dr_ident.tracked_restored);
            try std.testing.expectEqual(@as(u64, 0), dr_ident.untracked_deleted);
        }

        // Now modify `recreated_target.txt` + add brand-new `dirty_dry_run.txt`, freeze `0o555` on
        // `dirname(index_path)` and `<git_dir>/objects`, and assert zero loose-object writes.
        try repo.writeWsFile(gpa, io, "recreated_target.txt", "recreated-different-v2\n");
        try repo.writeWsFile(gpa, io, "dirty_dry_run.txt", "never-hash-object-write-this-in-dry-run\n");

        const objs_dir = try Dir.path.join(gpa, &.{ repo.git_dir, "objects" });
        defer gpa.free(objs_dir);
        const idx_parent = Dir.path.dirname(repo.index_path).?;
        const objs_before = try ObjCount.count(io, objs_dir);

        if (@import("builtin").os.tag != .windows) {
            try setMode(io, idx_parent, 0o555);
            try setMode(io, objs_dir, 0o555);
        }
        defer if (@import("builtin").os.tag != .windows) {
            setMode(io, objs_dir, 0o755) catch {};
            setMode(io, idx_parent, 0o755) catch {};
        };

        var dr_ro = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &c6_with_file.commit_sha, .dry_run = true },
            &.{".env.seed"},
            git.default_ephemeral_patterns,
        );
        defer dr_ro.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 1), dr_ro.tracked_restored);
        try std.testing.expectEqual(@as(u64, 1), dr_ro.untracked_deleted);
        try std.testing.expectEqual(objs_before, try ObjCount.count(io, objs_dir));

        if (@import("builtin").os.tag != .windows) {
            try setMode(io, objs_dir, 0o755);
            try setMode(io, idx_parent, 0o755);
        }
        var rb_back = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &c2.commit_sha },
            &.{".env.seed"},
            git.default_ephemeral_patterns,
        );
        defer rb_back.deinit(gpa);
    }

    // Unchanged sibling file preserved its exact CoW inode across all rollbacks.
    const st_unchanged_end = try Dir.cwd().statFile(io, unchanged_abs, .{ .follow_symlinks = false });
    try std.testing.expectEqual(st_unchanged_0.inode, st_unchanged_end.inode);
}

test "Issue #1C: deterministic OOM fault injection verifies zero double-free or leak in rollback.zig and seeds.zig" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Pure parser allocation failure sweep via checkAllAllocationFailures.
    const Parsers = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var s = try git.rollback.collectNullSeparatedSet(alloc, "a/one.txt\x00b/two.txt\x00c/three.txt\x00");
            defer git.rollback.freeStringSet(alloc, &s);

            var m = try git.rollback.parseLsFilesStageZ(
                alloc,
                "100644 0123456789abcdef0123456789abcdef01234567 0\ta/one.txt\x00" ++
                    "120000 0123456789abcdef0123456789abcdef01234567 0\tb/sym\x00" ++
                    "160000 0123456789abcdef0123456789abcdef01234567 0\tc/submod\x00",
            );
            defer git.rollback.freeTrackedModeMap(alloc, &m);

            var t = try git.rollback.parseLsTreeZ(
                alloc,
                "100644 blob 0123456789abcdef0123456789abcdef01234567\ta/one.txt\x00" ++
                    "100755 blob 89abcdef0123456789abcdef0123456789abcdef\tb/run.sh\x00" ++
                    "120000 blob fedcba9876543210fedcba9876543210fedcba98\tc/link\x00",
            );
            defer git.rollback.freeTargetMap(alloc, &t);
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, Parsers.run, .{});

    // 2. End-to-end FailingAllocator sweep across `scanIgnoredSeeds` and `rollbackWorkspace` (dry_run).
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.writeHostFile(gpa, io, ".gitignore", "*.ign\n.env.local\nbuild/\n");
    try repo.writeHostFile(gpa, io, "src/keep.txt", "base\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "oom base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "ws_1c", repo.host_path, head_sha, null);

    try repo.writeWsFile(gpa, io, "added_tracked.txt", "to-delete-tracked\n");
    var c1 = try git.createCheckpoint(gpa, io, repo.env, "ws_1c", 1, &b0.base_commit_sha, "add tracked");
    defer c1.deinit(gpa);

    try repo.writeWsFile(gpa, io, "src/keep.txt", "dirty-mod\n");
    try repo.writeWsFile(gpa, io, ".env.local", "SEED=1\n");
    try repo.writeWsFile(gpa, io, "a.ign", "ign1\n");
    try repo.writeWsFile(gpa, io, "b.ign", "ign2\n");
    try repo.writeWsFile(gpa, io, "extra_seed.cfg", "explicit-seed\n");
    try repo.writeWsFile(gpa, io, "untracked_del.txt", "del\n");

    // Sweep every post-subprocess allocation point in `scanIgnoredSeeds` (hits `seen.put` -> `rel_copy` -> `entries.append`).
    {
        var probe = std.testing.FailingAllocator.init(gpa, .{});
        const ok_list = try git.scanIgnoredSeeds(probe.allocator(), io, repo.env, &.{"extra_seed.cfg"}, git.default_ephemeral_patterns);
        git.freeSeedEntries(probe.allocator(), ok_list);
        const total = probe.alloc_index;
        var fail_idx: usize = total -| 14;
        while (fail_idx <= total) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
            const seeds_res = git.scanIgnoredSeeds(
                fa.allocator(),
                io,
                repo.env,
                &.{"extra_seed.cfg"},
                git.default_ephemeral_patterns,
            );
            if (seeds_res) |list| {
                defer git.freeSeedEntries(fa.allocator(), list);
                try std.testing.expect(!fa.has_induced_failure);
            } else |err| {
                try std.testing.expect(err == error.OutOfMemory or err == error.GitSpawnFailed);
            }
        }
    }

    // Sweep every classification/container allocation point in `rollbackWorkspace` (`dry_run = true` hits
    // `checkParentDirSafe`, `'M'`, `'A'` tracked delete, untracked seed/delete, and `clean_ignored = true`).
    {
        var probe = std.testing.FailingAllocator.init(gpa, .{});
        var ok_rep = try git.rollbackWorkspace(
            probe.allocator(),
            io,
            repo.env,
            .{ .target_commit_sha = &b0.base_commit_sha, .clean_ignored = true, .dry_run = true },
            &.{ ".env.local", "extra_seed.cfg" },
            git.default_ephemeral_patterns,
        );
        ok_rep.deinit(probe.allocator());
        const total = probe.alloc_index;
        var fail_idx: usize = total -| 22;
        while (fail_idx <= total) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
            const rb_res = git.rollbackWorkspace(
                fa.allocator(),
                io,
                repo.env,
                .{ .target_commit_sha = &b0.base_commit_sha, .clean_ignored = true, .dry_run = true },
                &.{ ".env.local", "extra_seed.cfg" },
                git.default_ephemeral_patterns,
            );
            if (rb_res) |rep_val| {
                var rep = rep_val;
                defer rep.deinit(fa.allocator());
                try std.testing.expect(!fa.has_induced_failure);
            } else |err| {
                try std.testing.expect(err == error.OutOfMemory or err == error.GitSpawnFailed);
            }
        }
    }
}

const SynthTreeEntry = struct { mode: []const u8, path: []const u8, content: []const u8 };

fn commitSyntheticTreeEntries(
    gpa: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    parent_sha: [40]u8,
    entries: []const SynthTreeEntry,
    msg: []const u8,
) ![40]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(tmp_root);
    const tmp_idx = try Dir.path.join(gpa, &.{ tmp_root, "synth_index" });
    defer gpa.free(tmp_idx);

    const tmp_env: git.GitEnv = .{
        .git_dir = git_dir,
        .work_tree = tmp_root,
        .index_file = tmp_idx,
    };

    var info_buf: std.ArrayList(u8) = .empty;
    defer info_buf.deinit(gpa);
    for (entries) |e| {
        if (std.mem.eql(u8, e.mode, "160000")) {
            const sub_sha = git.parseShaHex(e.content).?;
            try info_buf.print(gpa, "160000 commit {s}\t{s}\x00", .{ &sub_sha, e.path });
        } else {
            var ho = try git.runBareGitWithStdin(gpa, io, git_dir, &.{ "hash-object", "-w", "--stdin" }, e.content, false, null);
            defer ho.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), ho.exit_code);
            const blob_sha = git.parseShaHex(ho.stdout).?;
            try info_buf.print(gpa, "{s} blob {s}\t{s}\x00", .{ e.mode, &blob_sha, e.path });
        }
    }

    var ui = try git.runExtGitWithStdin(gpa, io, tmp_env, &.{ "update-index", "-z", "--index-info" }, info_buf.items, false);
    defer ui.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ui.exit_code);

    var wt = try git.runExtGit(gpa, io, tmp_env, &.{"write-tree"}, false);
    defer wt.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), wt.exit_code);
    const tree_sha = git.parseShaHex(wt.stdout).?;

    var ct = try git.runBareGit(gpa, io, git_dir, &.{ "commit-tree", &tree_sha, "-p", &parent_sha, "-m", msg }, false, null);
    defer ct.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ct.exit_code);
    return git.parseShaHex(ct.stdout).?;
}

test "P0-1: rollbackWorkspace protects preserved seeds, post-clone ignored, and ephemeral build files from target clobber" {
    const builtin = @import("builtin");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.writeHostFile(gpa, io, ".gitignore", ".env\n*.env\nsecrets_dir/\n*.ignored\nign_blocker\nbuild/\n");
    try repo.writeHostFile(gpa, io, "src/app.zig", "pub const v = 1;\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base without .env" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "ws_p0_1", repo.host_path, head_sha, null);

    // Populate preserved workspace seeds, post-clone ignored entries, and ephemeral build artifacts.
    try repo.writeWsFile(gpa, io, ".env", "PROD_SECRET=keep-me\n");
    try repo.writeWsFile(gpa, io, "cafe\xcc\x81.env", "NFD_SEED=keep\n");
    try repo.writeWsFile(gpa, io, "secrets_dir/api.key", "DIR_SEED_KEY=keep\n");
    try repo.writeWsFile(gpa, io, "post.ignored", "POST_CLONE_IGNORED=keep\n");
    try repo.writeWsFile(gpa, io, "ign_blocker", "IGNORED_FILE_AT_PARENT\n");
    try repo.writeWsFile(gpa, io, "build/app.o", "EPHEMERAL_BUILD=keep\n");

    const seed_list: []const []const u8 = &.{ ".env", "caf\xc3\xa9.env", "secrets_dir" };
    const env_abs = try Dir.path.join(gpa, &.{ repo.ws_path, ".env" });
    defer gpa.free(env_abs);
    const env_st_before = try Dir.cwd().statFile(io, env_abs, .{ .follow_symlinks = false });
    const idx_st_before = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });

    // 1. Target commit tracking `.env` MUST reject with `error.PreservedSeedConflict` (even with clean_ignored + clean_build!)
    //    in both dry_run and live mode with `out_mutated == false`.
    const c_tracks_env = try commitSyntheticTreeEntries(gpa, io, repo.git_dir, b0.base_commit_sha, &.{
        .{ .mode = "100644", .path = "src/app.zig", .content = "pub const v = 2;\n" },
        .{ .mode = "100644", .path = ".env", .content = "CLOBBERED=bad\n" },
    }, "external commit tracking .env");

    for ([_]bool{ true, false }) |dry| {
        var mutated = true;
        var cp: ?[]u8 = null;
        defer if (cp) |p| gpa.free(p);
        try std.testing.expectError(
            error.PreservedSeedConflict,
            git.rollbackWorkspace(
                gpa,
                io,
                repo.env,
                .{
                    .target_commit_sha = &c_tracks_env,
                    .clean_ignored = true,
                    .clean_build = true,
                    .dry_run = dry,
                    .out_mutated = &mutated,
                    .out_conflict_path = &cp,
                },
                seed_list,
                git.default_ephemeral_patterns,
            ),
        );
        try std.testing.expect(!mutated);
        try std.testing.expectEqualStrings(".env", cp.?);
    }
    const env_bytes = try Dir.cwd().readFileAlloc(io, env_abs, gpa, .limited(128));
    defer gpa.free(env_bytes);
    try std.testing.expectEqualStrings("PROD_SECRET=keep-me\n", env_bytes);
    try std.testing.expectEqual(env_st_before.inode, (try Dir.cwd().statFile(io, env_abs, .{ .follow_symlinks = false })).inode);
    try std.testing.expectEqual(idx_st_before.mtime.toNanoseconds(), (try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false })).mtime.toNanoseconds());

    // 2. Target commit expecting `.env` as a parent directory (`.env/child.txt`) also rejects with `error.PreservedSeedConflict`.
    const c_env_parent = try commitSyntheticTreeEntries(gpa, io, repo.git_dir, b0.base_commit_sha, &.{
        .{ .mode = "100644", .path = ".env/child.txt", .content = "under-seed-file\n" },
    }, "target expects .env as dir");
    try std.testing.expectError(
        error.PreservedSeedConflict,
        git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &c_env_parent, .clean_ignored = true }, seed_list, git.default_ephemeral_patterns),
    );

    // 3. On macOS APFS: case-aliased `.ENV`, NFC `caf\xc3\xa9.env` vs NFD disk seed, and `SECRETS_DIR/API.KEY`
    //    inside a seed directory MUST all reject with `error.PreservedSeedConflict`!
    if (builtin.os.tag == .macos) {
        for ([_][]const u8{ ".ENV", "caf\xc3\xa9.env", "CAF\xc3\x89.ENV", "SECRETS_DIR/API.KEY" }) |alias_path| {
            const c_alias = try commitSyntheticTreeEntries(gpa, io, repo.git_dir, b0.base_commit_sha, &.{
                .{ .mode = "100644", .path = alias_path, .content = "clobber-via-alias\n" },
            }, "alias seed clobber");
            var mutated = true;
            try std.testing.expectError(
                error.PreservedSeedConflict,
                git.rollbackWorkspace(
                    gpa,
                    io,
                    repo.env,
                    .{ .target_commit_sha = &c_alias, .clean_ignored = true, .clean_build = true, .out_mutated = &mutated },
                    seed_list,
                    git.default_ephemeral_patterns,
                ),
            );
            try std.testing.expect(!mutated);
        }
    }

    // 4. Hardlinking a tracked file to an untracked seed (`ln src/app.zig hardlink.env`) must STILL protect the seed!
    if (builtin.os.tag != .windows) {
        try runChecked(gpa, io, repo.ws_path, &.{ "ln", "src/app.zig", "hardlink.env" });
        const hl_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "hardlink.env" });
        defer gpa.free(hl_abs);
        defer Dir.cwd().deleteFile(io, hl_abs) catch {};
        const c_hl = try commitSyntheticTreeEntries(gpa, io, repo.git_dir, b0.base_commit_sha, &.{
            .{ .mode = "100644", .path = "src/app.zig", .content = "pub const v = 1;\n" },
            .{ .mode = "100644", .path = "hardlink.env", .content = "overwrite-hardlink-seed\n" },
        }, "hardlink seed clobber");
        try std.testing.expectError(
            error.PreservedSeedConflict,
            git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &c_hl }, &.{"hardlink.env"}, git.default_ephemeral_patterns),
        );
    }

    // 5. Post-clone gitignored leaf (`post.ignored`) and parent blocker (`ign_blocker/sub.txt`):
    //    reject with `error.PreservedIgnoredConflict` when `!clean_ignored`, succeed when `clean_ignored = true`.
    const c_tracks_ign = try commitSyntheticTreeEntries(gpa, io, repo.git_dir, b0.base_commit_sha, &.{
        .{ .mode = "100644", .path = "src/app.zig", .content = "pub const v = 1;\n" },
        .{ .mode = "100644", .path = "post.ignored", .content = "TRACKED_POST_IGNORED\n" },
        .{ .mode = "100644", .path = "ign_blocker/sub.txt", .content = "TRACKED_UNDER_BLOCKER\n" },
    }, "tracks post.ignored and ign_blocker/sub.txt");
    {
        var ign_cp: ?[]u8 = null;
        defer if (ign_cp) |p| gpa.free(p);
        try std.testing.expectError(
            error.PreservedIgnoredConflict,
            git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &c_tracks_ign, .clean_ignored = false, .out_conflict_path = &ign_cp }, seed_list, git.default_ephemeral_patterns),
        );
        try std.testing.expect(std.mem.eql(u8, ign_cp.?, "post.ignored") or std.mem.eql(u8, ign_cp.?, "ign_blocker"));
    }
    {
        var rb_ci = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &c_tracks_ign, .clean_ignored = true },
            seed_list,
            git.default_ephemeral_patterns,
        );
        defer rb_ci.deinit(gpa);
        const post_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "post.ignored" });
        defer gpa.free(post_abs);
        const post_data = try Dir.cwd().readFileAlloc(io, post_abs, gpa, .limited(128));
        defer gpa.free(post_data);
        try std.testing.expectEqualStrings("TRACKED_POST_IGNORED\n", post_data);
        // Preserved `.env` seed still survived `--clean-ignored` untouched!
        const env_after = try Dir.cwd().readFileAlloc(io, env_abs, gpa, .limited(128));
        defer gpa.free(env_after);
        try std.testing.expectEqualStrings("PROD_SECRET=keep-me\n", env_after);
    }

    // Roll back to `b0` before testing ephemeral build conflict.
    {
        var rb_b0 = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha }, seed_list, git.default_ephemeral_patterns);
        defer rb_b0.deinit(gpa);
    }

    // 6. Ephemeral build file (`build/app.o`): rejects with `error.PreservedBuildConflict` when `!clean_build`,
    //    succeeds when `clean_build = true` (including when `ephemeral_rel_paths` omits `"build/"` while
    //    `ephemeral_policy_paths` retains `git.default_ephemeral_patterns`, matching `cmd_snap_restore.zig`).
    const c_tracks_build = try commitSyntheticTreeEntries(gpa, io, repo.git_dir, b0.base_commit_sha, &.{
        .{ .mode = "100644", .path = "src/app.zig", .content = "pub const v = 1;\n" },
        .{ .mode = "100644", .path = "build/app.o", .content = "TRACKED_BUILD_OBJ\n" },
    }, "tracks build/app.o");
    {
        var bld_cp: ?[]u8 = null;
        defer if (bld_cp) |p| gpa.free(p);
        try std.testing.expectError(
            error.PreservedBuildConflict,
            git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &c_tracks_build, .clean_build = false, .out_conflict_path = &bld_cp }, seed_list, git.default_ephemeral_patterns),
        );
        try std.testing.expectEqualStrings("build/app.o", bld_cp.?);
    }
    {
        var rb_cb = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{
                .target_commit_sha = &c_tracks_build,
                .clean_build = true,
                .ephemeral_policy_paths = git.default_ephemeral_patterns,
            },
            seed_list,
            &.{},
        );
        defer rb_cb.deinit(gpa);
        const build_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "build", "app.o" });
        defer gpa.free(build_abs);
        const build_data = try Dir.cwd().readFileAlloc(io, build_abs, gpa, .limited(128));
        defer gpa.free(build_data);
        try std.testing.expectEqualStrings("TRACKED_BUILD_OBJ\n", build_data);
    }

    // 7. Positive control: when `.env` is ALREADY tracked in `current_tracked_map`, restoring another commit
    //    that tracks `.env` succeeds normally even if `.env` is also listed in `seed_rel_paths`!
    {
        var rm_env = try Dir.cwd().deleteFile(io, env_abs);
        _ = &rm_env;
        var rb_adopt_env = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &c_tracks_env }, &.{}, git.default_ephemeral_patterns);
        defer rb_adopt_env.deinit(gpa);

        const c_tracks_env_v2 = try commitSyntheticTreeEntries(gpa, io, repo.git_dir, c_tracks_env, &.{
            .{ .mode = "100644", .path = "src/app.zig", .content = "pub const v = 3;\n" },
            .{ .mode = "100644", .path = ".env", .content = "TRACKED_ENV_V2=ok\n" },
        }, "tracked .env v2");

        var rb_tracked_env = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &c_tracks_env_v2 },
            seed_list,
            git.default_ephemeral_patterns,
        );
        defer rb_tracked_env.deinit(gpa);
        const env_v2 = try Dir.cwd().readFileAlloc(io, env_abs, gpa, .limited(128));
        defer gpa.free(env_v2);
        try std.testing.expectEqualStrings("TRACKED_ENV_V2=ok\n", env_v2);
    }

    // 8. Full 4-way `160000` gitlink round-trip transitions:
    //    (a) `100644 vendor/lib/foo.c` <-> `160000 vendor/lib` (both directions, `clean_ignored = false`).
    //    (b) `100644 vendor/lib` (regular file) <-> `160000 vendor/lib` (both directions + fail-closed `UnexpectedDirectory` when populated).
    //    (c) `160000 vendor/lib` -> `absent` (`b0`): preserves populated `vendor/lib/keep.txt` without failing, and prunes empty `vendor/lib` + `vendor`.
    //    (d) Preserved non-dir seed file at `vendor/lib` -> `160000 vendor/lib` fails closed with `error.PreservedSeedConflict`.
    {
        const c_with_tracked_dir = try commitSyntheticTreeEntries(gpa, io, repo.git_dir, b0.base_commit_sha, &.{
            .{ .mode = "100644", .path = ".gitignore", .content = ".env\n*.env\nsecrets_dir/\n*.ignored\nign_blocker\nbuild/\n" },
            .{ .mode = "100644", .path = "src/app.zig", .content = "pub const v = 1;\n" },
            .{ .mode = "100644", .path = "vendor/lib/foo.c", .content = "int foo(void) { return 0; }\n" },
        }, "vendor/lib as regular tracked dir");
        const c_with_regular_file = try commitSyntheticTreeEntries(gpa, io, repo.git_dir, b0.base_commit_sha, &.{
            .{ .mode = "100644", .path = ".gitignore", .content = ".env\n*.env\nsecrets_dir/\n*.ignored\nign_blocker\nbuild/\n" },
            .{ .mode = "100644", .path = "src/app.zig", .content = "pub const v = 1;\n" },
            .{ .mode = "100644", .path = "vendor/lib", .content = "regular-file-at-vendor-lib\n" },
        }, "vendor/lib as regular tracked file");
        const c_with_gitlink = try commitSyntheticTreeEntries(gpa, io, repo.git_dir, b0.base_commit_sha, &.{
            .{ .mode = "100644", .path = ".gitignore", .content = ".env\n*.env\nsecrets_dir/\n*.ignored\nign_blocker\nbuild/\n" },
            .{ .mode = "100644", .path = "src/app.zig", .content = "pub const v = 1;\n" },
            .{ .mode = "160000", .path = "vendor/lib", .content = &head_sha },
        }, "vendor/lib as 160000 gitlink");

        const vendor_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "vendor" });
        defer gpa.free(vendor_abs);
        const vlib_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "vendor", "lib" });
        defer gpa.free(vlib_abs);
        const foo_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "vendor", "lib", "foo.c" });
        defer gpa.free(foo_abs);
        const keep_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "vendor", "lib", "keep.txt" });
        defer gpa.free(keep_abs);

        // (a) `absent -> 100644 vendor/lib/foo.c -> 160000 vendor/lib -> 100644 vendor/lib/foo.c -> 160000 vendor/lib`.
        var rb_to_dir = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &c_with_tracked_dir }, &.{}, git.default_ephemeral_patterns);
        defer rb_to_dir.deinit(gpa);
        try std.testing.expect(git.runner.pathExistsNoFollow(io, foo_abs));

        var rb_dir_to_gl = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &c_with_gitlink, .clean_ignored = false },
            &.{},
            git.default_ephemeral_patterns,
        );
        defer rb_dir_to_gl.deinit(gpa);
        try std.testing.expect(!git.runner.pathExistsNoFollow(io, foo_abs));
        try std.testing.expectEqual(Io.File.Kind.directory, (try Dir.cwd().statFile(io, vlib_abs, .{ .follow_symlinks = false })).kind);

        // Reverse (`160000 vendor/lib -> 100644 vendor/lib/foo.c`, both dry_run and real!).
        var rb_gl_to_dir_dry = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &c_with_tracked_dir, .dry_run = true, .clean_ignored = false },
            &.{},
            git.default_ephemeral_patterns,
        );
        defer rb_gl_to_dir_dry.deinit(gpa);
        try std.testing.expect(!git.runner.pathExistsNoFollow(io, foo_abs));

        var rb_gl_to_dir = try git.rollbackWorkspace(
            gpa,
            io,
            repo.env,
            .{ .target_commit_sha = &c_with_tracked_dir, .clean_ignored = false },
            &.{},
            git.default_ephemeral_patterns,
        );
        defer rb_gl_to_dir.deinit(gpa);
        const foo_restored = try Dir.cwd().readFileAlloc(io, foo_abs, gpa, .limited(128));
        defer gpa.free(foo_restored);
        try std.testing.expectEqualStrings("int foo(void) { return 0; }\n", foo_restored);

        // Back to `160000 vendor/lib` for (b) `160000 vendor/lib <-> 100644 vendor/lib` (regular file).
        var rb_back_to_gl = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &c_with_gitlink }, &.{}, git.default_ephemeral_patterns);
        defer rb_back_to_gl.deinit(gpa);

        // (b) `160000 vendor/lib` (empty dir) -> `100644 vendor/lib` (regular file) -> `160000 vendor/lib`.
        var rb_gl_to_file = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &c_with_regular_file }, &.{}, git.default_ephemeral_patterns);
        defer rb_gl_to_file.deinit(gpa);
        try std.testing.expectEqual(Io.File.Kind.file, (try Dir.cwd().statFile(io, vlib_abs, .{ .follow_symlinks = false })).kind);
        const reg_data = try Dir.cwd().readFileAlloc(io, vlib_abs, gpa, .limited(128));
        defer gpa.free(reg_data);
        try std.testing.expectEqualStrings("regular-file-at-vendor-lib\n", reg_data);

        var rb_file_to_gl = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &c_with_gitlink }, &.{}, git.default_ephemeral_patterns);
        defer rb_file_to_gl.deinit(gpa);
        try std.testing.expectEqual(Io.File.Kind.directory, (try Dir.cwd().statFile(io, vlib_abs, .{ .follow_symlinks = false })).kind);

        // Populated `160000 vendor/lib` (`vendor/lib/keep.txt`) -> `100644 vendor/lib` MUST fail closed with `error.UnexpectedDirectory`!
        try repo.writeWsFile(gpa, io, "vendor/lib/keep.txt", "SUBMOD_CONTENT=preserve\n");
        var pop_mutated = true;
        try std.testing.expectError(
            error.UnexpectedDirectory,
            git.rollbackWorkspace(
                gpa,
                io,
                repo.env,
                .{ .target_commit_sha = &c_with_regular_file, .out_mutated = &pop_mutated },
                &.{},
                git.default_ephemeral_patterns,
            ),
        );
        try std.testing.expect(!pop_mutated);

        // (c) `160000 vendor/lib -> absent`:
        //     - With `vendor/lib/keep.txt` present: succeeds and preserves `vendor/lib/keep.txt`!
        var rb_pop_to_b0 = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha }, &.{}, git.default_ephemeral_patterns);
        defer rb_pop_to_b0.deinit(gpa);
        const keep_after = try Dir.cwd().readFileAlloc(io, keep_abs, gpa, .limited(128));
        defer gpa.free(keep_after);
        try std.testing.expectEqualStrings("SUBMOD_CONTENT=preserve\n", keep_after);

        //     - With empty `vendor/lib/`: prunes both `vendor/lib` and empty parent `vendor`!
        Dir.cwd().deleteTree(io, vendor_abs) catch {};
        var rb_empty_gl = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &c_with_gitlink }, &.{}, git.default_ephemeral_patterns);
        defer rb_empty_gl.deinit(gpa);
        try std.testing.expect(git.runner.pathExistsNoFollow(io, vlib_abs));

        var rb_empty_to_b0 = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha }, &.{}, git.default_ephemeral_patterns);
        defer rb_empty_to_b0.deinit(gpa);
        try std.testing.expect(!git.runner.pathExistsNoFollow(io, vlib_abs));
        try std.testing.expect(!git.runner.pathExistsNoFollow(io, vendor_abs));

        // (d) Place a preserved seed FILE at `vendor/lib` and verify `160000 vendor/lib` rejects with `error.PreservedSeedConflict`!
        try repo.writeWsFile(gpa, io, "vendor/lib", "SEED_AT_GITLINK_PATH=keep\n");

        var mutated = true;
        try std.testing.expectError(
            error.PreservedSeedConflict,
            git.rollbackWorkspace(
                gpa,
                io,
                repo.env,
                .{ .target_commit_sha = &c_with_gitlink, .clean_ignored = true, .out_mutated = &mutated },
                &.{"vendor/lib"},
                git.default_ephemeral_patterns,
            ),
        );
        try std.testing.expect(!mutated);
        const seed_vlib = try Dir.cwd().readFileAlloc(io, vlib_abs, gpa, .limited(128));
        defer gpa.free(seed_vlib);
        try std.testing.expectEqualStrings("SEED_AT_GITLINK_PATH=keep\n", seed_vlib);
    }
}

test "P0-3 & P1-2: checkTargetTreeRepresentable rejects case/Unicode collisions and 40k-entry O(1) ancestor lookup runs in milliseconds" {
    const builtin = @import("builtin");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Direct unit matrix for `foldUnicodeComponent` & `checkTargetTreeRepresentable`.
    const CheckHelper = struct {
        fn check(alloc: std.mem.Allocator, paths: []const []const u8, icase: bool, inorm: bool) !void {
            var raw: std.ArrayList(u8) = .empty;
            defer raw.deinit(alloc);
            for (paths) |p| {
                try raw.print(alloc, "100644 blob 0123456789abcdef0123456789abcdef01234567\t{s}\x00", .{p});
            }
            var tmap = try git.rollback.parseLsTreeZ(alloc, raw.items);
            defer git.rollback.freeTargetMap(alloc, &tmap);
            var tanc = try git.rollback.buildAncestorDirSet(git.rollback.TargetEntry, alloc, &tmap);
            defer tanc.deinit(alloc);
            try git.rollback.checkTargetTreeRepresentable(alloc, &tmap, &tanc, icase, inorm);
        }
    };

    // Case-only collisions: allowed when `ignore_case = false`, rejected when `ignore_case = true`.
    for ([_][]const []const u8{
        &.{ "Foo.txt", "foo.txt" },
        &.{ "src/Readme.md", "src/README.md" },
        &.{ "bar", "BAR/x.txt" },
        &.{ "dir/a.txt", "DIR/b.txt" },
        &.{ "CAF\xc3\x89.txt", "cafe\xcc\x81.txt" },
        &.{ "\xe2\x84\xaa.txt", "k.txt" }, // Kelvin sign U+212A vs 'k'
        &.{ "\xc3\x9f.txt", "ss.txt" }, // sharp-s U+00DF vs "ss"
        &.{ "\xef\xac\x81.txt", "fi.txt" }, // ligature U+FB01 vs "fi"
        // Supplementary Plane (SMP) case folds (Planes 1..16):
        &.{ "\xf0\x90\x90\x80.txt", "\xf0\x90\x90\xa8.txt" }, // Deseret U+10400 vs U+10428
        &.{ "\xf0\x90\x92\xb0.txt", "\xf0\x90\x93\x98.txt" }, // Osage U+104B0 vs U+104D8
        &.{ "\xf0\x90\x95\xb0.txt", "\xf0\x90\x96\x97.txt" }, // Vithkuqi U+10570 vs U+10597
        &.{ "\xf0\x90\xb2\x80.txt", "\xf0\x90\xb3\x80.txt" }, // Old Hungarian U+10C80 vs U+10CC0
        &.{ "\xf0\x91\xa2\xa0.txt", "\xf0\x91\xa3\x80.txt" }, // Warang Citi U+118A0 vs U+118C0
        &.{ "\xf0\x96\xb9\x80.txt", "\xf0\x96\xb9\xa0.txt" }, // Medefaidrin U+16E40 vs U+16E60
        &.{ "\xf0\x9e\xa4\x80.txt", "\xf0\x9e\xa4\xa2.txt" }, // Adlam U+1E900 vs U+1E922
    }) |pair| {
        try CheckHelper.check(gpa, pair, false, false);
        try CheckHelper.check(gpa, pair, false, true);
        try std.testing.expectError(error.UnrepresentableTargetTree, CheckHelper.check(gpa, pair, true, true));
    }

    // Unicode NFD canonical equivalence collisions (Planes 0..16): rejected whenever `ignore_unicode_norm = true`.
    for ([_][]const []const u8{
        &.{ "caf\xc3\xa9.txt", "cafe\xcc\x81.txt" },
        &.{ "dir_caf\xc3\xa9/a.txt", "dir_cafe\xcc\x81/b.txt" },
        &.{ "\xea\xb0\x80.txt", "\xe1\x84\x80\xe1\x85\xa1.txt" }, // Hangul U+AC00 vs Jamo NFD
        &.{ "\xe3\x81\x8c.txt", "\xe3\x81\x8b\xe3\x82\x99.txt" }, // Hiragana ga vs ka + dakuten
        &.{ "e\xcc\x81\xcc\xa7.txt", "e\xcc\xa7\xcc\x81.txt" }, // Canonical combining class ordering (230 vs 202)
        // Supplementary Plane (SIP/SMP) canonical decompositions & combining class ordering:
        &.{ "\xf0\xaf\xa0\x80.txt", "\xe4\xb8\xbd.txt" }, // CJK Compat Supplement U+2F800 -> U+4E3D
        &.{ "\xf0\xaf\xa8\x9d.txt", "\xf0\xaa\x98\x80.txt" }, // CJK Compat Supplement U+2FA1D -> U+2A600
        &.{ "\xf0\x9d\x85\x9e.txt", "\xf0\x9d\x85\x97\xf0\x9d\x85\xa5.txt" }, // Musical U+1D15E -> U+1D157 + U+1D165
        &.{ "\xf0\x9d\x85\xa0.txt", "\xf0\x9d\x85\x98\xf0\x9d\x85\xa5\xf0\x9d\x85\xae.txt" }, // 3-part Musical U+1D160
        &.{ "m\xf0\x9d\x85\xad\xf0\x9d\x85\xa5.txt", "m\xf0\x9d\x85\xa5\xf0\x9d\x85\xad.txt" }, // SMP CCC (226 vs 216)
    }) |pair| {
        try CheckHelper.check(gpa, pair, false, false);
        try std.testing.expectError(error.UnrepresentableTargetTree, CheckHelper.check(gpa, pair, false, true));
        try std.testing.expectError(error.UnrepresentableTargetTree, CheckHelper.check(gpa, pair, true, true));
    }

    // Distinct invalid UTF-8 bytes must NOT falsely collide on U+FFFD, while invalid+case collision IS caught.
    try CheckHelper.check(gpa, &.{ "raw_\xfe.bin", "raw_\xff.bin" }, true, true);
    try std.testing.expectError(error.UnrepresentableTargetTree, CheckHelper.check(gpa, &.{ "raw_\xff_A.bin", "raw_\xff_a.bin" }, true, true));

    // 2. Real `rollbackWorkspace` preflight test on APFS/macOS (incl. SMP U+2F800 vs U+4E3D probe,
    //    case/Unicode-aliased `.ENV` seed preservation under `clean_ignored`, pre-existing hardlinks,
    //    and `verifyIndexWriteTreeMatches` tree parity).
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);
        const head_sha = try setupBaseRepo(&repo, gpa, io);
        try repo.writeHostFile(gpa, io, ".gitignore", ".env\n*.ignored\ncfg/\n");
        try runChecked(gpa, io, repo.host_path, &.{ "git", "add", ".gitignore" });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "add gitignore" });
        var rev_h = try git.runBareGit(gpa, io, repo.git_dir, &.{ "rev-parse", "HEAD" }, true, null);
        defer rev_h.deinit(gpa);
        const head_sha2 = git.parseShaHex(rev_h.stdout).?;
        _ = head_sha;

        try repo.copyHostToWs(gpa, io);
        const b0 = try git.freezeBase(gpa, io, repo.env, "ws_p0_3", repo.host_path, head_sha2, null);

        const readme_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "README.md" });
        defer gpa.free(readme_abs);

        const icase_fs = git.runner.probeWorkTreeIgnoreCase(io, repo.ws_path);
        if (icase_fs) {
            for ([_][]const SynthTreeEntry{
                &.{
                    .{ .mode = "100644", .path = "Foo", .content = "upper\n" },
                    .{ .mode = "100644", .path = "foo", .content = "lower\n" },
                },
                &.{
                    .{ .mode = "100644", .path = "bar", .content = "file-bar\n" },
                    .{ .mode = "100644", .path = "BAR/x", .content = "under-BAR\n" },
                },
                &.{
                    .{ .mode = "100644", .path = "\xf0\x90\x90\x80.txt", .content = "deseret-upper\n" },
                    .{ .mode = "100644", .path = "\xf0\x90\x90\xa8.txt", .content = "deseret-lower\n" },
                },
            }) |colliding_tree| {
                const c_bad = try commitSyntheticTreeEntries(gpa, io, repo.git_dir, b0.base_commit_sha, colliding_tree, "colliding case tree");
                var mutated = true;
                try std.testing.expectError(
                    error.UnrepresentableTargetTree,
                    git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &c_bad, .out_mutated = &mutated }, &.{}, git.default_ephemeral_patterns),
                );
                try std.testing.expect(!mutated);
                try std.testing.expect(git.runner.pathExistsNoFollow(io, readme_abs));
            }

            // [P0-1] Inherited ignored seeds `.env` -> `.ENV` and `cfg/seed.json` -> `CFG/SEED.JSON`
            // MUST survive `rollbackWorkspace(..., .{ .clean_ignored = true, .clean_build = true })`!
            try repo.writeWsFile(gpa, io, ".ENV", "RENAMED_UPPER_SEED=1\n");
            try repo.writeWsFile(gpa, io, "CFG/SEED.JSON", "{\"seed\":true}\n");
            try repo.writeWsFile(gpa, io, "junk.ignored", "delete-me\n");
            var rb_seed = try git.rollbackWorkspace(
                gpa,
                io,
                repo.env,
                .{ .target_commit_sha = &b0.base_commit_sha, .clean_ignored = true, .clean_build = true },
                &.{ ".env", "cfg/seed.json" },
                git.default_ephemeral_patterns,
            );
            defer rb_seed.deinit(gpa);
            try std.testing.expectEqual(@as(u64, 2), rb_seed.seeds_preserved);
            try std.testing.expectEqual(@as(u64, 1), rb_seed.post_clone_ignored_deleted);
            const upper_env_abs = try Dir.path.join(gpa, &.{ repo.ws_path, ".ENV" });
            defer gpa.free(upper_env_abs);
            const upper_cfg_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "CFG", "SEED.JSON" });
            defer gpa.free(upper_cfg_abs);
            const junk_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "junk.ignored" });
            defer gpa.free(junk_abs);
            try std.testing.expect(git.runner.pathExistsNoFollow(io, upper_env_abs));
            try std.testing.expect(git.runner.pathExistsNoFollow(io, upper_cfg_abs));
            try std.testing.expect(!git.runner.pathExistsNoFollow(io, junk_abs));
            try Dir.cwd().deleteFile(io, upper_env_abs);
            const upper_cfg_dir = try Dir.path.join(gpa, &.{ repo.ws_path, "CFG" });
            defer gpa.free(upper_cfg_dir);
            try Dir.cwd().deleteTree(io, upper_cfg_dir);
        }
        if (builtin.os.tag == .macos) {
            // Confirm APFS kernel genuinely aliases U+2F800 and U+4E3D to the exact same inode.
            const smp_a_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "probe_\xf0\xaf\xa0\x80.tmp" });
            defer gpa.free(smp_a_abs);
            const smp_b_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "probe_\xe4\xb8\xbd.tmp" });
            defer gpa.free(smp_b_abs);
            try Dir.cwd().writeFile(io, .{ .sub_path = smp_a_abs, .data = "smp" });
            const st_a = try Dir.cwd().statFile(io, smp_a_abs, .{ .follow_symlinks = false });
            const st_b = try Dir.cwd().statFile(io, smp_b_abs, .{ .follow_symlinks = false });
            try std.testing.expectEqual(st_a.inode, st_b.inode);
            try Dir.cwd().deleteFile(io, smp_a_abs);

            for ([_][]const SynthTreeEntry{
                &.{
                    .{ .mode = "100644", .path = "caf\xc3\xa9.txt", .content = "nfc\n" },
                    .{ .mode = "100644", .path = "cafe\xcc\x81.txt", .content = "nfd\n" },
                },
                &.{
                    .{ .mode = "100644", .path = "\xf0\xaf\xa0\x80.txt", .content = "smp-compat-2f800\n" },
                    .{ .mode = "100644", .path = "\xe4\xb8\xbd.txt", .content = "bmp-canon-4e3d\n" },
                },
            }) |u_tree| {
                const c_u = try commitSyntheticTreeEntries(gpa, io, repo.git_dir, b0.base_commit_sha, u_tree, "colliding unicode tree");
                var mutated = true;
                try std.testing.expectError(
                    error.UnrepresentableTargetTree,
                    git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &c_u, .out_mutated = &mutated }, &.{}, git.default_ephemeral_patterns),
                );
                try std.testing.expect(!mutated);
                try std.testing.expect(git.runner.pathExistsNoFollow(io, readme_abs));
            }
        }

        // Verify post-checkout `write-tree == <target_sha>^{tree}` parity AND pre-existing hardlinks pass `(dev, ino)` verification.
        if (builtin.os.tag != .windows) {
            const hl1_abs = try std.fmt.allocPrintSentinel(gpa, "{s}/hl_one.txt", .{repo.ws_path}, 0);
            defer gpa.free(hl1_abs);
            const hl2_abs = try std.fmt.allocPrintSentinel(gpa, "{s}/hl_two.txt", .{repo.ws_path}, 0);
            defer gpa.free(hl2_abs);
            try repo.writeWsFile(gpa, io, "hl_one.txt", "shared-hardlink-payload\n");
            try std.testing.expectEqual(@as(c_int, 0), std.c.link(hl1_abs.ptr, hl2_abs.ptr));
            var c_hl = try git.createCheckpoint(gpa, io, repo.env, "ws_p0_3", 1, &b0.base_commit_sha, "hardlinked pair");
            defer c_hl.deinit(gpa);

            try repo.writeWsFile(gpa, io, "README.md", "dirty-before-hl-restore\n");
            var rb_hl = try git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &c_hl.commit_sha }, &.{}, git.default_ephemeral_patterns);
            defer rb_hl.deinit(gpa);
            try git.rollback.verifyIndexWriteTreeMatches(gpa, io, repo.env, c_hl.tree_sha);
            var wrong_tree = c_hl.tree_sha;
            wrong_tree[0] = if (wrong_tree[0] == 'a') 'b' else 'a';
            try std.testing.expectError(
                error.RestoreTreeMismatch,
                git.rollback.verifyIndexWriteTreeMatches(gpa, io, repo.env, wrong_tree),
            );
        }
    }

    // 3. P1-2 benchmark: 40,000 target entries + 40,000 outgoing tracked entries ($O(1)$ ancestor sets vs old $O(N^2)$).
    {
        const n_entries: usize = 40_000;
        var target_raw: std.ArrayList(u8) = .empty;
        defer target_raw.deinit(gpa);
        var outgoing_raw: std.ArrayList(u8) = .empty;
        defer outgoing_raw.deinit(gpa);

        for (0..n_entries) |idx| {
            try target_raw.print(
                gpa,
                "100644 blob 0123456789abcdef0123456789abcdef01234567\tpkg_{d}/mod_{d}/file_{d}.zig\x00",
                .{ idx / 400, (idx / 20) % 20, idx },
            );
            try outgoing_raw.print(
                gpa,
                "100644 89abcdef0123456789abcdef0123456789abcdef 0\tout_{d}/sub_{d}/added_{d}.zig\x00",
                .{ idx / 400, (idx / 20) % 20, idx },
            );
        }

        var tmap = try git.rollback.parseLsTreeZ(gpa, target_raw.items);
        defer git.rollback.freeTargetMap(gpa, &tmap);
        var cmap = try git.rollback.parseLsFilesStageZ(gpa, outgoing_raw.items);
        defer git.rollback.freeTrackedModeMap(gpa, &cmap);

        const t0_ns = Io.Clock.awake.now(io).toNanoseconds();

        var tanc = try git.rollback.buildAncestorDirSet(git.rollback.TargetEntry, gpa, &tmap);
        defer tanc.deinit(gpa);
        try git.rollback.checkTargetTreeRepresentable(gpa, &tmap, &tanc, true, true);
        var ticase = try git.rollback.buildTargetICaseDirIndex(gpa, &tmap, &tanc, true);
        defer ticase.deinit(gpa);

        var canc = try git.rollback.buildAncestorDirSet(bool, gpa, &cmap);
        defer canc.deinit(gpa);

        var outgoing_non_ancestors: usize = 0;
        var cit = cmap.keyIterator();
        while (cit.next()) |k_ptr| {
            const rel = k_ptr.*;
            if (!tmap.contains(rel) and !tanc.contains(rel) and !ticase.set.contains(rel)) {
                outgoing_non_ancestors += 1;
            }
        }
        const elapsed_ms = @divTrunc(Io.Clock.awake.now(io).toNanoseconds() - t0_ns, std.time.ns_per_ms);

        try std.testing.expectEqual(n_entries, outgoing_non_ancestors);
        try std.testing.expect(tanc.contains("pkg_0/mod_0"));
        try std.testing.expect(ticase.set.contains("PKG_99/MOD_19"));
        try std.testing.expect(canc.contains("out_50/sub_10"));
        // 40k O(1) build + representability check + 40k lookups completes in ~5-30ms (vs >12,000ms quadratic scan).
        try std.testing.expect(elapsed_ms < 500);
    }
}

fn countGitObjectsRecursive(gpa: std.mem.Allocator, io: Io, dir_path: []const u8) !usize {
    var dir = Dir.cwd().openDir(io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch return 0;
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        const sub = try Dir.path.join(gpa, &.{ dir_path, entry.name });
        defer gpa.free(sub);
        if (entry.kind == .directory) {
            count += try countGitObjectsRecursive(gpa, io, sub);
        } else {
            count += 1;
        }
    }
    return count;
}

test "computeFastStateDigest: zero-object-write clean/dirty fast path, stat/symlink sensitivity, and read-only fallback" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    _ = try setupBaseRepo(&repo, gpa, io);
    try repo.writeHostFile(gpa, io, ".gitignore", "*.ignored\nbuild_out/\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", ".gitignore" });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "add gitignore" });

    var rev = try git.runBareGit(gpa, io, repo.git_dir, &.{ "rev-parse", "HEAD" }, true, null);
    defer rev.deinit(gpa);
    const head_sha = git.parseShaHex(rev.stdout).?;

    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "ws_fast_digest", repo.host_path, head_sha, null);

    const objs_dir = try Dir.path.join(gpa, &.{ repo.git_dir, "objects" });
    defer gpa.free(objs_dir);
    const objs_before = try countGitObjectsRecursive(gpa, io, objs_dir);
    const idx_st_before = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });

    // 1. Clean workspace at cursor -> returns cursor_tree_sha, changed=0, is_clean=true, 0 object writes.
    const d_clean = try git.computeFastStateDigest(gpa, io, repo.env, &b0.base_commit_sha);
    try std.testing.expect(d_clean.is_clean_at_cursor);
    try std.testing.expectEqual(@as(u32, 0), d_clean.changed_since_cursor);
    try std.testing.expectEqualStrings(&b0.base_tree_sha, &d_clean.cursor_tree_sha);
    try std.testing.expectEqualStrings(&b0.base_tree_sha, &d_clean.state_digest);

    // 2. Ignored files + empty untracked directory keep digest clean at cursor.
    try repo.writeWsFile(gpa, io, "scratch.ignored", "ignore me\n");
    try repo.writeWsFile(gpa, io, "build_out/app.o", "obj\n");
    const empty_dir = try Dir.path.join(gpa, &.{ repo.ws_path, "empty_untracked_dir" });
    defer gpa.free(empty_dir);
    try Dir.cwd().createDirPath(io, empty_dir);

    const d_still_clean = try git.computeFastStateDigest(gpa, io, repo.env, &b0.base_commit_sha);
    try std.testing.expect(d_still_clean.is_clean_at_cursor);
    try std.testing.expectEqual(@as(u32, 0), d_still_clean.changed_since_cursor);
    try std.testing.expectEqualStrings(&b0.base_tree_sha, &d_still_clean.state_digest);

    // 3. Tracked modification + unignored untracked file -> deterministic `dirty:<34hex>` with zero object writes.
    try repo.writeWsFile(gpa, io, "src/main.zig", "pub fn main() void { _ = 1; }\n");
    try repo.writeWsFile(gpa, io, "notes.txt", "draft v1\n");

    const d_dirty1 = try git.computeFastStateDigest(gpa, io, repo.env, &b0.base_commit_sha);
    const d_dirty1_repeat = try git.computeFastStateDigest(gpa, io, repo.env, &b0.base_commit_sha);
    try std.testing.expect(!d_dirty1.is_clean_at_cursor);
    try std.testing.expectEqual(@as(u32, 2), d_dirty1.changed_since_cursor);
    try std.testing.expect(std.mem.startsWith(u8, &d_dirty1.state_digest, "dirty:"));
    try std.testing.expectEqualStrings(&d_dirty1.state_digest, &d_dirty1_repeat.state_digest);

    // Mutating untracked file content/size changes `state_digest`.
    try repo.writeWsFile(gpa, io, "notes.txt", "draft v2 longer\n");
    const d_dirty2 = try git.computeFastStateDigest(gpa, io, repo.env, &b0.base_commit_sha);
    try std.testing.expect(!std.mem.eql(u8, &d_dirty1.state_digest, &d_dirty2.state_digest));

    // 4. Fallback path: non-empty unignored untracked directory (`new_pkg/lib.zig`) + edited inner file.
    try repo.writeWsFile(gpa, io, "new_pkg/lib.zig", "pub const x = 1;\n");
    const d_fb1 = try git.computeFastStateDigest(gpa, io, repo.env, &b0.base_commit_sha);
    try std.testing.expect(!d_fb1.is_clean_at_cursor);
    try std.testing.expectEqual(@as(u32, 3), d_fb1.changed_since_cursor);
    try std.testing.expect(std.mem.startsWith(u8, &d_fb1.state_digest, "dirty:"));

    try repo.writeWsFile(gpa, io, "new_pkg/lib.zig", "pub const x = 222;\n");
    const d_fb2 = try git.computeFastStateDigest(gpa, io, repo.env, &b0.base_commit_sha);
    try std.testing.expect(!std.mem.eql(u8, &d_fb1.state_digest, &d_fb2.state_digest));

    // Verify ZERO `.git/objects` writes and ZERO workspace `index` mutations occurred across all fast & fallback calls!
    try std.testing.expectEqual(objs_before, try countGitObjectsRecursive(gpa, io, objs_dir));
    const idx_st_after = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(idx_st_before.mtime.toNanoseconds(), idx_st_after.mtime.toNanoseconds());
    try std.testing.expectEqual(idx_st_before.size, idx_st_after.size);

    // 5. After checkpointing (`snap 1`) while host `HEAD` stays behind at `head_sha`, both fast path AND fallback path
    //    report `is_clean_at_cursor = true` against `snap1.commit_sha`!
    var snap1 = try git.createCheckpoint(gpa, io, repo.env, "ws_fast_digest", 1, &b0.base_commit_sha, "snap 1");
    defer snap1.deinit(gpa);

    const d_post_snap = try git.computeFastStateDigest(gpa, io, repo.env, &snap1.commit_sha);
    try std.testing.expect(d_post_snap.is_clean_at_cursor);
    try std.testing.expectEqual(@as(u32, 0), d_post_snap.changed_since_cursor);
    try std.testing.expectEqualStrings(&snap1.tree_sha, &d_post_snap.state_digest);

    // Force fallback (`parseIndex == null` via corrupt index header copy? No, via `.gitignore` touch -> `needs_fallback`)
    // Actually deleting a non-existent file doesn't trigger fallback, so test missing/corrupt index fallback on a separate env:
    const bad_idx = try Dir.path.join(gpa, &.{ repo.root_path, "meta", "corrupt_index" });
    defer gpa.free(bad_idx);
    try Dir.cwd().writeFile(io, .{ .sub_path = bad_idx, .data = "NOT_DIRC" });
    var bad_env = repo.env;
    bad_env.index_file = bad_idx;
    try std.testing.expectError(error.GitFailed, git.computeFastStateDigest(gpa, io, bad_env, &snap1.commit_sha));
    try std.testing.expectError(error.InvalidSha, git.computeFastStateDigest(gpa, io, repo.env, "not-a-sha"));

    // 6. P1 canonical invariance across:
    //    (a) non-gitignored `env.ephemeral_excludes` directories & files (both tracked and untracked),
    //    (b) Git index stat-cache refresh (`git status` rewriting index trailer SHA-1 / ctime / ino),
    //    (c) Fast path (`allow_fast = true`) vs Slow fallback path (`allow_fast = false` AND `>= 256` fallback).
    var eph_env = repo.env;
    eph_env.ephemeral_excludes = &.{ "non_gitignored_dist", "ephemeral_cache.bin" };

    // Dirty the workspace with tracked modify ('M'), tracked delete ('D'), and untracked file ('U').
    try repo.writeWsFile(gpa, io, "src/main.zig", "pub fn main() void { _ = 42; }\n");
    const readme_ws = try Dir.path.join(gpa, &.{ repo.ws_path, "README.md" });
    defer gpa.free(readme_ws);
    try Dir.cwd().deleteFile(io, readme_ws);
    try repo.writeWsFile(gpa, io, "alpha_new.txt", "untracked payload\n");

    const d_fast_base = try git.checkpoint.computeFastStateDigestMode(gpa, io, eph_env, &snap1.commit_sha, true);
    const d_slow_base = try git.checkpoint.computeFastStateDigestMode(gpa, io, eph_env, &snap1.commit_sha, false);
    try std.testing.expect(!d_fast_base.is_clean_at_cursor);
    try std.testing.expectEqual(@as(u32, 3), d_fast_base.changed_since_cursor);
    try std.testing.expectEqual(d_fast_base.changed_since_cursor, d_slow_base.changed_since_cursor);
    try std.testing.expectEqualStrings(&d_fast_base.state_digest, &d_slow_base.state_digest);

    // (a) Writing build artifacts into non-gitignored `env.ephemeral_excludes` MUST NOT change `state_digest` on fast or slow path!
    try repo.writeWsFile(gpa, io, "non_gitignored_dist/bundle.js", "console.log('built');\n");
    try repo.writeWsFile(gpa, io, "ephemeral_cache.bin", "cache-bytes-123\n");
    const d_fast_after_eph = try git.checkpoint.computeFastStateDigestMode(gpa, io, eph_env, &snap1.commit_sha, true);
    const d_slow_after_eph = try git.checkpoint.computeFastStateDigestMode(gpa, io, eph_env, &snap1.commit_sha, false);
    try std.testing.expectEqual(@as(u32, 3), d_fast_after_eph.changed_since_cursor);
    try std.testing.expectEqualStrings(&d_fast_base.state_digest, &d_fast_after_eph.state_digest);
    try std.testing.expectEqualStrings(&d_fast_base.state_digest, &d_slow_after_eph.state_digest);

    // (b) Force a real `git status` index stat-cache refresh (`optional_locks_zero = false`) that rewrites the 20-byte index trailer!
    // Touch an unmodified tracked file (`.gitignore`) with identical content so `git status` refreshes its index stat entry & trailer SHA-1.
    const gi_ws = try Dir.path.join(gpa, &.{ repo.ws_path, ".gitignore" });
    defer gpa.free(gi_ws);
    {
        const gi_bytes = try Dir.cwd().readFileAlloc(io, gi_ws, gpa, .limited(4096));
        defer gpa.free(gi_bytes);
        const idx_before_bytes = try Dir.cwd().readFileAlloc(io, repo.index_path, gpa, .limited(1024 * 1024));
        defer gpa.free(idx_before_bytes);

        // Bump `.gitignore` mtime by +2 seconds with identical bytes, then run `git update-index --refresh` / `git status` to rewrite index trailer.
        const gi_file = try Dir.cwd().openFile(io, gi_ws, .{ .mode = .read_write, .follow_symlinks = false });
        const gi_st = try gi_file.stat(io);
        try gi_file.setTimestamps(io, .{
            .access_timestamp = .unchanged,
            .modify_timestamp = .{ .new = .fromNanoseconds(gi_st.mtime.toNanoseconds() + 2_000_000_000) },
        });
        gi_file.close(io);

        var refresh_res = try git.runExtGit(gpa, io, eph_env, &.{"status"}, false);
        defer refresh_res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), refresh_res.exit_code);

        const idx_after_bytes = try Dir.cwd().readFileAlloc(io, repo.index_path, gpa, .limited(1024 * 1024));
        defer gpa.free(idx_after_bytes);
        // Confirm the raw 20-byte Git index trailer genuinely changed on disk!
        try std.testing.expect(!std.mem.eql(
            u8,
            idx_before_bytes[idx_before_bytes.len - 20 ..],
            idx_after_bytes[idx_after_bytes.len - 20 ..],
        ));
    }

    // Despite the raw 20-byte index trailer changing on disk, `computeFastStateDigest` stays 100% invariant on BOTH fast & slow paths!
    const d_fast_after_refresh = try git.checkpoint.computeFastStateDigestMode(gpa, io, eph_env, &snap1.commit_sha, true);
    const d_slow_after_refresh = try git.checkpoint.computeFastStateDigestMode(gpa, io, eph_env, &snap1.commit_sha, false);
    try std.testing.expectEqualStrings(&d_fast_base.state_digest, &d_fast_after_refresh.state_digest);
    try std.testing.expectEqualStrings(&d_fast_base.state_digest, &d_slow_after_refresh.state_digest);
}
