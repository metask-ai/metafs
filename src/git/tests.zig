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

test "rollbackWorkspace 4-class disposition, dry_run, and future-dated artifact anti-stale mtime bump" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    try repo.copyHostToWs(gpa, io);

    const b0 = try git.freezeBase(gpa, io, repo.env, "n_rb", repo.host_path, head_sha, null);

    // Populate all 4 classes + ephemeral dir.
    try repo.writeWsFile(gpa, io, "README.md", "dirty tracked edit\n");
    try repo.writeWsFile(gpa, io, ".env.local", "SEED_KEEP=1\n");
    try repo.writeWsFile(gpa, io, "vendor_cache/dep.dat", "POST_CLONE_IGNORED\n");
    try repo.writeWsFile(gpa, io, "build/app.o", "ARTIFACT\n");
    try repo.writeWsFile(gpa, io, "scratch/untracked.txt", "DELETE_ME\n");

    const now_ns: i128 = @intCast(Io.Clock.real.now(io).toNanoseconds());
    const future_artifact_ns: i128 = now_ns + 10_000_000_000;

    // 1. dry_run reports exact classes with ZERO disk mutations.
    var dry = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{
            .target_commit_sha = &b0.base_commit_sha,
            .dry_run = true,
            .artifact_max_mtime_ns = future_artifact_ns,
        },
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
    try std.testing.expect(git.runner.pathExistsNoFollow(io, untracked_abs));

    // 2. Real rollback applies all rules.
    var real = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{
            .target_commit_sha = &b0.base_commit_sha,
            .dry_run = false,
            .artifact_max_mtime_ns = future_artifact_ns,
        },
        &.{".env.local"},
        git.default_ephemeral_patterns,
    );
    defer real.deinit(gpa);

    // Tracked file restored with mtime strictly > artifact_mtime.
    const readme_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "README.md" });
    defer gpa.free(readme_abs);
    const readme_bytes = try Dir.cwd().readFileAlloc(io, readme_abs, gpa, .limited(1024));
    defer gpa.free(readme_bytes);
    try std.testing.expectEqualStrings("hello\n", readme_bytes);
    const readme_st = try Dir.cwd().statFile(io, readme_abs, .{ .follow_symlinks = false });
    try std.testing.expect(@as(i128, @intCast(readme_st.mtime.toNanoseconds())) > future_artifact_ns);

    // Seed, post_clone_ignored, and ephemeral preserved; untracked deleted.
    const seed_abs = try Dir.path.join(gpa, &.{ repo.ws_path, ".env.local" });
    defer gpa.free(seed_abs);
    const ignored_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "vendor_cache", "dep.dat" });
    defer gpa.free(ignored_abs);
    const build_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "build", "app.o" });
    defer gpa.free(build_abs);

    try std.testing.expect(git.runner.pathExistsNoFollow(io, seed_abs));
    try std.testing.expect(git.runner.pathExistsNoFollow(io, ignored_abs));
    try std.testing.expect(git.runner.pathExistsNoFollow(io, build_abs));
    try std.testing.expect(!git.runner.pathExistsNoFollow(io, untracked_abs));
}

test "exportBranch safety, non-FF guard, fork flattening, and host untouched" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    // Dirty host so B0 != HEAD (tests that hidden `metafs:base:*` is NOT leaked on fork export).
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
        git.exportBranch(gpa, io, repo.env, .{
            .onto = .head,
            .branch = "main",
            .message = "bad",
        }, 1, b0.public_base_sha, b0.base_commit_sha),
    );

    // 2. Make workspace checkpoint and export as forked child (depth = 2, even with onto = .base!).
    try repo.writeWsFile(gpa, io, "feat.txt", "forked feature\n");
    var ckpt = try git.createCheckpoint(gpa, io, repo.env, "n_exp", 1, &b0.base_commit_sha, "hidden ckpt");
    defer ckpt.deinit(gpa);

    var exp1 = try git.exportBranch(gpa, io, repo.env, .{
        .onto = .base,
        .branch = "metafs/fork-task",
        .message = "exported fork task",
    }, 2, b0.public_base_sha, b0.base_commit_sha);
    defer exp1.deinit(gpa);
    try std.testing.expect(exp1.flattened_fork);
    try std.testing.expectEqualSlices(u8, &head_sha, &exp1.parent_sha);
    try std.testing.expectEqualStrings("refs/heads/metafs/fork-task", exp1.branch_ref);

    // Verify ZERO hidden `metafs:base:` / `ckpt` commits appear in exported branch history.
    var log_res = try git.runBareGit(
        gpa,
        io,
        repo.git_dir,
        &.{ "rev-list", "--format=%s", &exp1.commit_sha },
        true,
        null,
    );
    defer log_res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), log_res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, log_res.stdout, "metafs:base:") == null);
    try std.testing.expect(std.mem.indexOf(u8, log_res.stdout, "hidden ckpt") == null);

    // 3. Re-export onto same divergent branch fails without force, succeeds with force.
    try repo.writeWsFile(gpa, io, "feat.txt", "updated feature\n");
    try std.testing.expectError(
        error.RefNotFastForward,
        git.exportBranch(gpa, io, repo.env, .{
            .onto = .head,
            .branch = "metafs/fork-task",
            .message = "second export",
        }, 2, b0.public_base_sha, b0.base_commit_sha),
    );
    var exp2 = try git.exportBranch(gpa, io, repo.env, .{
        .onto = .head,
        .branch = "metafs/fork-task",
        .message = "forced export",
        .force = true,
    }, 2, b0.public_base_sha, b0.base_commit_sha);
    defer exp2.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &exp1.commit_sha, &exp2.previous_sha.?);

    // 4. Verify host HEAD, index mtime, and working tree file are untouched.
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
        git.deleteRefCas(gpa, io, repo.git_dir, base_ref, wrong_sha),
    );
    try git.deleteRefCas(gpa, io, repo.git_dir, base_ref, b0.base_commit_sha);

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

test "rollbackWorkspace deletes removed tracked file and supports clean_build; export onto base for depth 1" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    try repo.copyHostToWs(gpa, io);

    const b0 = try git.freezeBase(gpa, io, repo.env, "n_rb2", repo.host_path, head_sha, null);

    // Add a new tracked file in checkpoint 1, plus ephemeral build output.
    try repo.writeWsFile(gpa, io, "added_in_c1.txt", "temp tracked\n");
    try repo.writeWsFile(gpa, io, "build/cache.o", "obj");
    var c1 = try git.createCheckpoint(gpa, io, repo.env, "n_rb2", 1, &b0.base_commit_sha, "add file");
    defer c1.deinit(gpa);

    // Roll back to b0 with clean_build = true: added_in_c1.txt AND build/ must be deleted.
    var rb = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{
            .target_commit_sha = &b0.base_commit_sha,
            .clean_build = true,
        },
        &.{},
        git.default_ephemeral_patterns,
    );
    defer rb.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), rb.tracked_deleted);
    try std.testing.expectEqual(@as(u64, 1), rb.ephemeral_deleted);

    const added_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "added_in_c1.txt" });
    defer gpa.free(added_abs);
    const build_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "build" });
    defer gpa.free(build_abs);
    try std.testing.expect(!git.runner.pathExistsNoFollow(io, added_abs));
    try std.testing.expect(!git.runner.pathExistsNoFollow(io, build_abs));

    // Verify depth 1 with onto = .base uses base_commit_sha (when dirty host != head).
    try repo.writeWsFile(gpa, io, "d1.txt", "depth 1\n");
    var exp_base = try git.exportBranch(gpa, io, repo.env, .{
        .onto = .base,
        .branch = "refs/heads/metafs/d1-base",
        .message = "d1 base",
    }, 1, head_sha, c1.commit_sha);
    defer exp_base.deinit(gpa);
    try std.testing.expect(!exp_base.flattened_fork);
    try std.testing.expectEqualSlices(u8, &c1.commit_sha, &exp_base.parent_sha);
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

